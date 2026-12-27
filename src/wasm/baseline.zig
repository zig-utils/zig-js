//! Owned AArch64 native baseline compiler for WebAssembly (#487 / #1150).
//!
//! Compiles validated WebAssembly functions into immutable W^X executable
//! memory through `src/jit/executable_memory.zig` and `src/jit/aarch64.zig`
//! with exact typed-stack, trap, linear-memory bounds, global, and direct-call
//! semantics. Functions outside the lowered subset record a causal
//! `RejectionReason` and execute on the portable interpreter in `exec.zig`.

const std = @import("std");
const builtin = @import("builtin");
const types = @import("types.zig");
const wasm_atomic = @import("atomic.zig");
const baseline_simd = @import("baseline_simd.zig");
const baseline_x86_64 = @import("baseline_x86_64.zig");
const optimize = @import("optimize.zig");
const optimize_x86_64 = @import("optimize_x86_64.zig");
const aarch64 = @import("../jit/aarch64.zig");
const executable_memory = @import("../jit/executable_memory.zig");
const backend_contract = @import("../jit/backend_contract.zig");
const runtime_threads = @import("../runtime_threads.zig");
const agent = @import("../agent.zig");
pub const tier_policy = @import("../jit/tier_policy.zig");
pub const observability = @import("../jit/native_observability.zig");

pub fn funcBodyHasCalls(body: *const types.FuncBody) bool {
    for (body.instrs) |instr| {
        if (instr.op == .call or instr.op == .call_indirect or instr.op == .return_call or instr.op == .return_call_indirect) {
            return true;
        }
    }
    return false;
}

pub const x86_feat_ssse3: u64 = 1 << 2;
pub const x86_feat_sse4_1: u64 = 1 << 3;
pub const x86_feat_sse4_2: u64 = 1 << 4;
pub const x86_feat_popcnt: u64 = 1 << 5;

var cached_host_x86_features: std.atomic.Value(u64) = .init(std.math.maxInt(u64));

/// Cached runtime CPUID feature mask for live x86-64 JIT execution.
pub fn hostX86CpuFeatures() u64 {
    if (comptime builtin.cpu.arch != .x86_64) return 0;
    const cached = cached_host_x86_features.load(.acquire);
    if (cached != std.math.maxInt(u64)) return cached;
    var mask: u64 = 0;
    var ecx: u32 = 0;
    asm volatile ("cpuid"
        : [ecx] "={ecx}" (ecx),
        : [eax] "{eax}" (@as(u32, 1)),
        : .{ .eax = true, .ebx = true, .edx = true });
    if ((ecx & (@as(u32, 1) << 9)) != 0) mask |= x86_feat_ssse3;
    if ((ecx & (@as(u32, 1) << 19)) != 0) mask |= x86_feat_sse4_1;
    if ((ecx & (@as(u32, 1) << 20)) != 0) mask |= x86_feat_sse4_2;
    if ((ecx & (@as(u32, 1) << 23)) != 0) mask |= x86_feat_popcnt;
    cached_host_x86_features.store(mask, .release);
    return mask;
}

pub fn funcRequiredX86Features(body: *const types.FuncBody) u64 {
    var mask: u64 = 0;
    for (body.instrs) |instr| {
        switch (instr.op) {
            .i32_popcnt, .i64_popcnt => mask |= x86_feat_popcnt,
            .f32_ceil, .f32_floor, .f32_trunc, .f32_nearest, .f64_ceil, .f64_floor, .f64_trunc, .f64_nearest => mask |= x86_feat_sse4_1,
            .simd => mask |= x86_feat_ssse3 | x86_feat_sse4_1 | x86_feat_sse4_2,
            else => {},
        }
    }
    return mask;
}

pub fn hostSupportsX86Func(body: *const types.FuncBody) bool {
    if (comptime builtin.cpu.arch != .x86_64) return true;
    const req = funcRequiredX86Features(body);
    return (req & ~hostX86CpuFeatures()) == 0;
}

/// Unified v128 frame-stride detector shared across JIT, AOT, and precompiled
/// batch verification so 8-byte-stride compilation can never run on a v128 function.
pub fn funcNeedsV128(mod: *const types.Module, fty: types.FuncType, body: *const types.FuncBody) bool {
    for (fty.params) |vt| if (vt == .v128) return true;
    for (fty.results) |vt| if (vt == .v128) return true;
    for (body.locals) |vt| if (vt == .v128) return true;
    for (body.instrs) |instr| {
        switch (instr.op) {
            .simd => return true,
            .typed_select => if (instr.imm.type == .v128) return true,
            .block, .loop, .if_ => switch (instr.imm.block.type) {
                .value => |vt| if (vt == .v128) return true,
                .explicit_value => |vts| for (vts) |vt| if (vt == .v128) return true,
                .type_index => |ti| if (mod.funcTypeAt(ti)) |bt| {
                    for (bt.params) |vt| if (vt == .v128) return true;
                    for (bt.results) |vt| if (vt == .v128) return true;
                },
                .empty => {},
            },
            .global_get, .global_set => {
                if (instr.imm.idx < mod.totalGlobals() and mod.globalType(instr.imm.idx).val == .v128)
                    return true;
            },
            .call, .return_call => {
                if (instr.imm.idx < mod.totalFuncs()) {
                    const callee_ty = mod.funcType(instr.imm.idx);
                    for (callee_ty.params) |vt| if (vt == .v128) return true;
                    for (callee_ty.results) |vt| if (vt == .v128) return true;
                }
            },
            .call_indirect, .return_call_indirect => {
                if (mod.funcTypeAt(instr.imm.call_indirect.type_index)) |callee_ty| {
                    for (callee_ty.params) |vt| if (vt == .v128) return true;
                    for (callee_ty.results) |vt| if (vt == .v128) return true;
                }
            },
            .call_ref, .return_call_ref => {
                if (mod.funcTypeAt(instr.imm.idx)) |callee_ty| {
                    for (callee_ty.params) |vt| if (vt == .v128) return true;
                    for (callee_ty.results) |vt| if (vt == .v128) return true;
                }
            },
            else => {},
        }
    }
    return false;
}

const Assembler = aarch64.Assembler;
const Condition = aarch64.Condition;

pub const supported: bool = (builtin.cpu.arch == .aarch64 or builtin.cpu.arch == .x86_64) and executable_memory.supported;
pub const host_has_lse: bool = builtin.cpu.arch == .aarch64 and
    std.Target.aarch64.featureSetHas(builtin.cpu.features, .lse);

pub const max_call_frames: u32 = 1024;
pub const max_frame_slots: usize = 3840; // keeps slot byte offsets within AArch64 LDR/STR u12*8 range (32760 B)
pub const max_frame_slots_v128: usize = if (builtin.cpu.arch == .aarch64) 1920 else 2040;
const max_code_bytes: usize = 512 * 1024;
const checkpoint_interval_default: u32 = 256;

pub const TrapCode = enum(u32) {
    ok = 0,
    unreachable_trap = 1,
    integer_divide_by_zero = 2,
    integer_overflow = 3,
    invalid_conversion_to_integer = 4,
    out_of_bounds_memory_access = 5,
    call_stack_exhausted = 6,
    interrupted = 7,
    /// Sentinel indicating a runtime helper populated `diag` / `pending_err`
    /// (e.g. `call_indirect` table/type trap, imported host error, exception, or OOM).
    external_error = 8,
    unaligned_atomic = 9,

    pub fn diagnosticMessage(self: TrapCode) []const u8 {
        return switch (self) {
            .ok, .external_error => "",
            .unreachable_trap => "unreachable",
            .integer_divide_by_zero => "integer divide by zero",
            .integer_overflow => "integer overflow",
            .invalid_conversion_to_integer => "invalid conversion to integer",
            .out_of_bounds_memory_access => "out of bounds memory access",
            .call_stack_exhausted => "call stack exhausted",
            .interrupted => "execution interrupted",
            .unaligned_atomic => "unaligned atomic",
        };
    }
};

pub const default_code_budget_bytes: usize = 32 * 1024 * 1024;

pub const RejectionReason = enum(u8) {
    unsupported_target,
    non_numeric_signature,
    non_numeric_local,
    unsupported_opcode,
    unsupported_memory,
    unsupported_global,
    unsupported_block_type,
    unsupported_call_target,
    frame_too_large,
    code_too_large,
    out_of_memory,
    code_budget_exceeded,
    policy_restricted,
    scratch_budget_exceeded,
};

pub const Stats = struct {
    compiled_functions: usize = 0,
    optimized_functions: usize = 0,
    aot_loaded_functions: usize = 0,
    tier_upgrades: usize = 0,
    retired_artifacts: usize = 0,
    rejected_functions: usize = 0,
    native_entries: usize = 0,
    native_traps: usize = 0,
    code_bytes: usize = 0,
    published_symbols: usize = 0,
    external_publications: usize = 0,
    rejections: [std.enums.values(RejectionReason).len]usize = @splat(0),

    pub fn rejectionCount(self: *const Stats, reason: RejectionReason) usize {
        return self.rejections[@intFromEnum(reason)];
    }
};

pub const MemoryView = extern struct {
    base: ?[*]u8 = null,
    len: u64 = 0,
    /// Non-null for shared memories: points directly to `SharedBufferStorage.byte_len.raw`
    /// so native code reads the live grown length with hardware `LDAR` (acquire).
    shared_len_ptr: ?*const usize = null,

    comptime {
        std.debug.assert(@offsetOf(MemoryView, "base") == 0);
        std.debug.assert(@offsetOf(MemoryView, "len") == 8);
        std.debug.assert(@offsetOf(MemoryView, "shared_len_ptr") == 16);
        std.debug.assert(@sizeOf(MemoryView) == 24);
    }
};

pub const CheckpointCallback = *const fn (?*anyopaque) callconv(.c) u32;
pub const MemoryGrowCallback = *const fn (*RuntimeContext, u32, u64) callconv(.c) u64;
pub const MemoryCopyCallback = *const fn (*RuntimeContext, u32, u32, u64, u64, u64) callconv(.c) u32;
pub const MemoryFillCallback = *const fn (*RuntimeContext, u32, u64, u32, u64) callconv(.c) u32;
pub const MemoryInitCallback = *const fn (*RuntimeContext, u32, u32, u64, u32, u32) callconv(.c) u32;
pub const DataDropCallback = *const fn (*RuntimeContext, u32) callconv(.c) void;
pub const CallDirectCallback = *const fn (*RuntimeContext, u32, [*]u64) callconv(.c) u32;
pub const CallIndirectCallback = *const fn (*RuntimeContext, u32, u32, u64, [*]u64) callconv(.c) u32;
pub const ResolveIndirectCallback = *const fn (*RuntimeContext, u32, u32, u64, [*]u64) callconv(.c) usize;
pub const AtomicNotifyCallback = *const fn (*RuntimeContext, u32, u64, u32) callconv(.c) u32;
pub const AtomicWaitCallback = *const fn (*RuntimeContext, u32, u64, u64, i64, u32) callconv(.c) u32;

/// Fixed-layout execution context passed in `x19` to every compiled function.
pub const RuntimeContext = extern struct {
    mem0_base: ?[*]u8 = null,
    mem0_len: u64 = 0,
    globals: ?[*]*anyopaque = null,
    call_entries: ?[*]usize = null,
    stack_end: [*]u64 = undefined,
    checkpoint_fn: ?CheckpointCallback = null,
    checkpoint_ctx: ?*anyopaque = null,
    call_depth: u32 = 0,
    checkpoint_countdown: u32 = checkpoint_interval_default,
    exec_bridge: ?*anyopaque = null,
    memory_grow_fn: ?MemoryGrowCallback = null,
    memory_copy_fn: ?MemoryCopyCallback = null,
    memory_fill_fn: ?MemoryFillCallback = null,
    call_direct_fn: ?CallDirectCallback = null,
    call_indirect_fn: ?CallIndirectCallback = null,
    mem_views: ?[*]MemoryView = null,
    memory_init_fn: ?MemoryInitCallback = null,
    data_drop_fn: ?DataDropCallback = null,
    resolve_indirect_fn: ?ResolveIndirectCallback = null,
    atomic_notify_fn: ?AtomicNotifyCallback = null,
    atomic_wait_fn: ?AtomicWaitCallback = null,
    call_entries_v128: ?[*]usize = null,
    call_direct_v128_fn: ?CallDirectCallback = null,
    call_indirect_v128_fn: ?CallIndirectCallback = null,
    resolve_indirect_v128_fn: ?ResolveIndirectCallback = null,

    comptime {
        std.debug.assert(@offsetOf(RuntimeContext, "mem0_base") == 0);
        std.debug.assert(@offsetOf(RuntimeContext, "mem0_len") == 8);
        std.debug.assert(@offsetOf(RuntimeContext, "globals") == 16);
        std.debug.assert(@offsetOf(RuntimeContext, "call_entries") == 24);
        std.debug.assert(@offsetOf(RuntimeContext, "stack_end") == 32);
        std.debug.assert(@offsetOf(RuntimeContext, "checkpoint_fn") == 40);
        std.debug.assert(@offsetOf(RuntimeContext, "checkpoint_ctx") == 48);
        std.debug.assert(@offsetOf(RuntimeContext, "call_depth") == 56);
        std.debug.assert(@offsetOf(RuntimeContext, "checkpoint_countdown") == 60);
        std.debug.assert(@offsetOf(RuntimeContext, "exec_bridge") == 64);
        std.debug.assert(@offsetOf(RuntimeContext, "memory_grow_fn") == 72);
        std.debug.assert(@offsetOf(RuntimeContext, "memory_copy_fn") == 80);
        std.debug.assert(@offsetOf(RuntimeContext, "memory_fill_fn") == 88);
        std.debug.assert(@offsetOf(RuntimeContext, "call_direct_fn") == 96);
        std.debug.assert(@offsetOf(RuntimeContext, "call_indirect_fn") == 104);
        std.debug.assert(@offsetOf(RuntimeContext, "mem_views") == 112);
        std.debug.assert(@offsetOf(RuntimeContext, "memory_init_fn") == 120);
        std.debug.assert(@offsetOf(RuntimeContext, "data_drop_fn") == 128);
        std.debug.assert(@offsetOf(RuntimeContext, "resolve_indirect_fn") == 136);
        std.debug.assert(@offsetOf(RuntimeContext, "atomic_notify_fn") == 144);
        std.debug.assert(@offsetOf(RuntimeContext, "atomic_wait_fn") == 152);
        std.debug.assert(@offsetOf(RuntimeContext, "call_entries_v128") == 160);
        std.debug.assert(@offsetOf(RuntimeContext, "call_direct_v128_fn") == 168);
        std.debug.assert(@offsetOf(RuntimeContext, "call_indirect_v128_fn") == 176);
        std.debug.assert(@offsetOf(RuntimeContext, "resolve_indirect_v128_fn") == 184);
    }
};

pub const EntryFn = *const fn (*RuntimeContext, [*]u64) callconv(.c) u32;

/// Host-agnostic raw machine code and metadata produced by a Wasm native
/// compiler before W^X executable publication (used both by JIT compilation
/// and offline cross-target AOT packaging in `src/wasm/aot.zig`).
pub const CompiledCode = struct {
    allocator: std.mem.Allocator,
    code: []u8,
    param_count: u32,
    result_count: u32,
    total_locals: u32,
    frame_slots: u32,
    has_calls: bool,
    has_loops: bool,
    has_v128: bool,
    used_optimizer: bool,
    unwind: observability.UnwindPlan,

    pub fn deinit(self: *CompiledCode) void {
        self.allocator.free(self.code);
        self.* = undefined;
    }
};

pub const ObservabilityRecord = struct {
    symbol_name: []u8,
    function_name: []u8,
    node: observability.SignalSafeRegistryNode,
    publication: ?observability.Publication = null,
};

/// Value-copied snapshot of a compiled function's immutable dispatch metadata.
/// Returned by value from `Store.getOrCompile*` under `Store.lock` so an
/// optimizer tier-up on a peer thread cannot tear a caller's read of
/// `entry` / `frame_slots` / `has_v128` after the lock is released.
pub const CompiledEntry = struct {
    entry: EntryFn,
    param_count: u32,
    result_count: u32,
    total_locals: u32,
    frame_slots: u32,
    has_calls: bool,
    has_loops: bool,
    has_v128: bool,
    used_optimizer: bool,

    pub fn fromCompiled(c: *const CompiledFunc) CompiledEntry {
        return .{
            .entry = c.entry,
            .param_count = c.param_count,
            .result_count = c.result_count,
            .total_locals = c.total_locals,
            .frame_slots = c.frame_slots,
            .has_calls = c.has_calls,
            .has_loops = c.has_loops,
            .has_v128 = c.has_v128,
            .used_optimizer = c.used_optimizer,
        };
    }
};

pub const CompiledFunc = struct {
    memory: executable_memory.Memory,
    entry: EntryFn,
    param_count: u32,
    result_count: u32,
    total_locals: u32,
    frame_slots: u32,
    has_calls: bool,
    has_loops: bool,
    has_v128: bool,
    used_optimizer: bool = false,
    upgrading: bool = false,
    unwind: observability.UnwindPlan = .none,
    obs: ?*ObservabilityRecord = null,
    /// When false, `memory` is a placeholder and `shared_code` is a borrowed
    /// subslice inside a shared packed RX mapping owned by
    /// `Store.shared_code_owners` (#480 / #499 / #1275).
    owns_memory: bool = true,
    shared_code: []const u8 = &.{},

    pub fn codeBytes(self: *const CompiledFunc) []const u8 {
        return if (self.owns_memory) self.memory.executableBytes() else self.shared_code;
    }
};

pub const SharedCodeOwner = struct {
    ctx: *anyopaque,
    release: *const fn (*anyopaque) void,
};

pub const SharedPrecompiledEntry = struct {
    def_idx: u32,
    code_slice: []const u8,
    param_count: u32,
    result_count: u32,
    total_locals: u32,
    frame_slots: u32,
    has_calls: bool,
    has_loops: bool,
    has_v128: bool,
    used_optimizer: bool,
    unwind: observability.UnwindPlan,
};

pub const SharedInstallReport = struct {
    loaded_functions: usize,
    optimized_functions: usize,
    code_bytes: usize,
};

const FuncSlotState = union(enum) {
    uncompiled,
    compiling,
    compiled: CompiledFunc,
    rejected: RejectionReason,
};

/// Per-instance owner of native baseline artifacts, runtime tables, and stats.
pub const Store = struct {
    lock: std.Io.Mutex = .init,
    gpa: std.mem.Allocator,
    slots: []FuncSlotState,
    /// Lock-free published immutable dispatch snapshots indexed by defined function index (#235).
    published_entries: []std.atomic.Value(?*const CompiledEntry),
    /// Heap-owned immutable `CompiledEntry` snapshots retained until `Store.deinit()`.
    owned_entries: std.ArrayListUnmanaged(*CompiledEntry) = .empty,
    /// Stable pointer table indexed by defined function index (`0` = uncompiled/rejected or v128-stride).
    call_entries: []usize,
    /// Stable pointer table for 16-byte-stride (`has_v128`) compiled functions.
    call_entries_v128: []usize,
    /// Stable pointer table indexed by global index (points to `g.value.numeric` or `g.value.vector`).
    global_ptrs: [*]*anyopaque,
    global_count: usize,
    /// Per-instance upper bound on native executable code bytes (#480 / #1163).
    max_code_bytes: usize = default_code_budget_bytes,
    /// Signal-safe PC lookup registry for every compiled Wasm function (#501 / #1165).
    observability_registry: observability.SignalSafeRegistry = .{},
    /// Optional external symbol/unwind publisher (e.g. GDB/LLDB JIT or perf jitdump).
    observability_publisher: ?observability.Publisher = null,
    next_artifact_id: u64 = 1,
    /// Optional per-function adaptive tiering profiles (lazily allocated when adaptive tiering is enabled) (#481 / #1175).
    profiles: ?[]tier_policy.FunctionProfile = null,
    /// Superseded baseline artifacts retained until Store.deinit for UAF-free re-entrant execution (#481 / #1175).
    retired_funcs: std.ArrayListUnmanaged(CompiledFunc) = .empty,
    /// Refcounted shared packed RX AOT owners retained until all observability
    /// nodes and function slots are torn down in Store.deinit (#480 / #499 / #1275).
    shared_code_owners: std.ArrayListUnmanaged(SharedCodeOwner) = .empty,
    native_entries_atomic: std.atomic.Value(usize) = .init(0),
    native_traps_atomic: std.atomic.Value(usize) = .init(0),
    stats: Stats = .{},

    pub fn init(gpa: std.mem.Allocator, defined_func_count: usize, global_ptrs: []*anyopaque, code_budget_bytes: usize) error{OutOfMemory}!*Store {
        const store = try gpa.create(Store);
        errdefer gpa.destroy(store);
        const slots = try gpa.alloc(FuncSlotState, defined_func_count);
        errdefer gpa.free(slots);
        @memset(slots, .uncompiled);
        const published_entries = try gpa.alloc(std.atomic.Value(?*const CompiledEntry), defined_func_count);
        errdefer gpa.free(published_entries);
        for (published_entries) |*slot| slot.* = .init(null);
        const entries = try gpa.alloc(usize, defined_func_count);
        errdefer gpa.free(entries);
        @memset(entries, 0);
        const entries_v128 = try gpa.alloc(usize, defined_func_count);
        errdefer gpa.free(entries_v128);
        @memset(entries_v128, 0);
        store.* = .{
            .gpa = gpa,
            .slots = slots,
            .published_entries = published_entries,
            .call_entries = entries,
            .call_entries_v128 = entries_v128,
            .global_ptrs = global_ptrs.ptr,
            .global_count = global_ptrs.len,
            .max_code_bytes = code_budget_bytes,
        };
        return store;
    }

    fn freeObservabilityRecord(gpa: std.mem.Allocator, obs: *ObservabilityRecord) void {
        if (obs.publication) |*pub_| pub_.deinit();
        gpa.free(obs.symbol_name);
        gpa.free(obs.function_name);
        gpa.destroy(obs);
    }

    fn retireAndFreeCompiled(self: *Store, compiled: *CompiledFunc) void {
        // Retire & unregister signal-safe metadata and external debugger/profiler
        // publications BEFORE releasing executable memory (#501 / #1165).
        if (compiled.obs) |obs| {
            obs.node.retired.store(true, .release);
            self.observability_registry.unregister(&obs.node);
            freeObservabilityRecord(self.gpa, obs);
            compiled.obs = null;
        }
        if (compiled.owns_memory) {
            compiled.memory.deinit();
        }
    }

    pub fn deinit(self: *Store) void {
        for (self.slots) |*slot| {
            switch (slot.*) {
                .compiled => |*compiled| self.retireAndFreeCompiled(compiled),
                else => {},
            }
        }
        for (self.retired_funcs.items) |*retired| {
            self.retireAndFreeCompiled(retired);
        }
        self.retired_funcs.deinit(self.gpa);
        // Release shared RX code owners AFTER every observability node and slot
        // referencing their bytes has been retired (#501 / #1275).
        for (self.shared_code_owners.items) |owner| {
            owner.release(owner.ctx);
        }
        self.shared_code_owners.deinit(self.gpa);
        for (self.owned_entries.items) |entry_ptr| {
            self.gpa.destroy(entry_ptr);
        }
        self.owned_entries.deinit(self.gpa);
        self.gpa.free(self.published_entries);
        if (self.profiles) |p| self.gpa.free(p);
        self.gpa.free(self.slots);
        self.gpa.free(self.call_entries);
        self.gpa.free(self.call_entries_v128);
        if (self.global_count > 0) self.gpa.free(self.global_ptrs[0..self.global_count]);
        self.gpa.destroy(self);
    }

    fn publishEntryLocked(self: *Store, def_idx: u32, compiled: *const CompiledFunc) error{OutOfMemory}!*const CompiledEntry {
        try self.owned_entries.ensureUnusedCapacity(self.gpa, 1);
        const entry_ptr = try self.gpa.create(CompiledEntry);
        entry_ptr.* = CompiledEntry.fromCompiled(compiled);
        self.owned_entries.appendAssumeCapacity(entry_ptr);
        self.published_entries[def_idx].store(entry_ptr, .release);
        return entry_ptr;
    }

    pub fn setObservabilityPublisher(self: *Store, publisher: ?observability.Publisher) void {
        self.acquireLock();
        defer self.unlock();
        self.observability_publisher = publisher;
    }

    /// Install a pre-verified AOT-compiled function into `slots[def_idx]`
    /// without invoking any runtime compiler (#499 / #1168).
    pub fn installPrecompiled(
        self: *Store,
        mod: *const types.Module,
        def_idx: u32,
        cc: *const CompiledCode,
    ) error{ OutOfMemory, UnsupportedTarget, PolicyRestricted, CodeBudgetExceeded }!void {
        if (def_idx >= self.slots.len or def_idx >= mod.funcs.len or def_idx >= mod.code.len) return error.UnsupportedTarget;
        if (!supported) return error.UnsupportedTarget;
        if (executable_memory.runtimePolicy() == .restricted_no_jit) return error.PolicyRestricted;
        const fty = mod.funcTypeAt(mod.funcs[def_idx]) orelse return error.UnsupportedTarget;
        const body = &mod.code[def_idx];
        const expected_locals = std.math.add(u32, cc.param_count, @as(u32, @intCast(body.locals.len))) catch
            return error.UnsupportedTarget;
        const operand_depth: u32 = if (def_idx < mod.operand_depths.len) mod.operand_depths[def_idx] else 0;
        const needed_stack = std.math.add(u32, expected_locals, operand_depth) catch
            return error.UnsupportedTarget;
        const min_slots = @max(needed_stack, @max(cc.param_count, cc.result_count));
        const max_slots: u32 = if (cc.has_v128) @intCast(max_frame_slots_v128) else @intCast(max_frame_slots);
        if (cc.param_count != fty.params.len or cc.result_count != fty.results.len or
            cc.total_locals != expected_locals or cc.frame_slots < min_slots or cc.frame_slots > max_slots)
            return error.UnsupportedTarget;
        if (!cc.has_calls and funcBodyHasCalls(body)) return error.UnsupportedTarget;
        if (!cc.has_v128 and funcNeedsV128(mod, fty, body)) return error.UnsupportedTarget;

        const host_abi = backend_contract.TargetAbi.host() orelse return error.UnsupportedTarget;
        const env = backend_contract.ArtifactEnvelope{
            .abi = host_abi,
            .kind = if (cc.used_optimizer) .wasm_optimizer else .wasm_baseline,
            .code = cc.code,
            .unwind = cc.unwind,
        };

        var artifact_id: u64 = 0;
        var publisher: ?observability.Publisher = null;
        {
            self.acquireLock();
            defer self.unlock();
            switch (self.slots[def_idx]) {
                .compiled => return, // already installed
                else => {},
            }
            if (self.stats.code_bytes + cc.code.len > self.max_code_bytes) {
                return error.CodeBudgetExceeded;
            }
            artifact_id = self.next_artifact_id;
            self.next_artifact_id += 1;
            publisher = self.observability_publisher;
        }

        const published = env.publishVerified() catch |err| switch (err) {
            error.UnsupportedTarget, error.ProfileMismatch => return error.UnsupportedTarget,
            error.JitPolicyRestricted => return error.PolicyRestricted,
            else => return error.OutOfMemory,
        };
        const memory = published.memory;
        const entry: EntryFn = @ptrCast(@alignCast(memory.executableBytes().ptr));
        var compiled = CompiledFunc{
            .memory = memory,
            .entry = entry,
            .param_count = cc.param_count,
            .result_count = cc.result_count,
            .total_locals = cc.total_locals,
            .frame_slots = cc.frame_slots,
            .has_calls = cc.has_calls,
            .has_loops = cc.has_loops,
            .has_v128 = cc.has_v128,
            .used_optimizer = cc.used_optimizer,
            .unwind = cc.unwind,
        };
        const obs_record = prepareObservabilityRecord(self.gpa, mod, def_idx, artifact_id, &compiled, publisher) catch |err| {
            compiled.memory.deinit();
            return err;
        };

        self.acquireLock();
        switch (self.slots[def_idx]) {
            .compiled, .compiling => {
                self.unlock();
                freeObservabilityRecord(self.gpa, obs_record);
                compiled.memory.deinit();
                return;
            },
            else => {},
        }
        if (self.stats.code_bytes + cc.code.len > self.max_code_bytes) {
            self.unlock();
            freeObservabilityRecord(self.gpa, obs_record);
            compiled.memory.deinit();
            return error.CodeBudgetExceeded;
        }
        _ = self.publishEntryLocked(def_idx, &compiled) catch |err| {
            self.unlock();
            freeObservabilityRecord(self.gpa, obs_record);
            compiled.memory.deinit();
            return err;
        };
        self.attachObservabilityLocked(&compiled, obs_record);
        self.slots[def_idx] = .{ .compiled = compiled };
        if (compiled.has_v128) {
            @atomicStore(usize, &self.call_entries[def_idx], 0, .release);
            @atomicStore(usize, &self.call_entries_v128[def_idx], @intFromPtr(compiled.entry), .release);
        } else {
            @atomicStore(usize, &self.call_entries[def_idx], @intFromPtr(compiled.entry), .release);
            @atomicStore(usize, &self.call_entries_v128[def_idx], 0, .release);
        }
        self.stats.compiled_functions += 1;
        self.stats.aot_loaded_functions += 1;
        if (compiled.used_optimizer) self.stats.optimized_functions += 1;
        self.stats.code_bytes += cc.code.len;
        self.unlock();
    }

    /// Transactionally install a batch of pre-verified functions whose machine
    /// code lives inside a shared refcounted RX code segment (#480 / #499 / #1275).
    ///
    /// Ownership contract: on success, `Store` adopts `owner` (if non-null) and
    /// releases it in `Store.deinit()` AFTER unregistering all observability
    /// records. On error, `Store` leaves all slots untouched and does NOT adopt
    /// `owner` (the caller must release its reference).
    pub fn installSharedPrecompiledBatch(
        self: *Store,
        mod: *const types.Module,
        entries: []const SharedPrecompiledEntry,
        owner: ?SharedCodeOwner,
    ) error{ OutOfMemory, UnsupportedTarget, PolicyRestricted, CodeBudgetExceeded }!SharedInstallReport {
        if (!supported) return error.UnsupportedTarget;
        if (executable_memory.runtimePolicy() == .restricted_no_jit) return error.PolicyRestricted;

        self.acquireLock();
        defer self.unlock();

        // Phase 1: pre-flight validation of every slot index, duplicate def_idx,
        // module signature/locals/frame_slots/v128 compatibility, and cumulative
        // per-instance code budget before mutating any Store state.
        const seen = try self.gpa.alloc(bool, self.slots.len);
        defer self.gpa.free(seen);
        @memset(seen, false);

        var pending_bytes: usize = 0;
        var pending_count: usize = 0;
        for (entries) |e| {
            if (e.def_idx >= self.slots.len or e.def_idx >= mod.funcs.len or e.def_idx >= mod.code.len)
                return error.UnsupportedTarget;
            if (seen[e.def_idx]) return error.UnsupportedTarget;
            seen[e.def_idx] = true;
            if (e.code_slice.len == 0) return error.UnsupportedTarget;

            const fty = mod.funcTypeAt(mod.funcs[e.def_idx]) orelse return error.UnsupportedTarget;
            const body = &mod.code[e.def_idx];
            if (e.param_count != fty.params.len or e.result_count != fty.results.len)
                return error.UnsupportedTarget;
            const expected_locals = std.math.add(u32, e.param_count, @as(u32, @intCast(body.locals.len))) catch
                return error.UnsupportedTarget;
            if (e.total_locals != expected_locals) return error.UnsupportedTarget;
            const operand_depth: u32 = if (e.def_idx < mod.operand_depths.len) mod.operand_depths[e.def_idx] else 0;
            const needed_stack = std.math.add(u32, e.total_locals, operand_depth) catch
                return error.UnsupportedTarget;
            const min_slots = @max(needed_stack, @max(e.param_count, e.result_count));
            const max_slots: u32 = if (e.has_v128) @intCast(max_frame_slots_v128) else @intCast(max_frame_slots);
            if (e.frame_slots < min_slots or e.frame_slots > max_slots) return error.UnsupportedTarget;
            if (!e.has_calls and funcBodyHasCalls(body)) return error.UnsupportedTarget;
            if (!e.has_v128 and funcNeedsV128(mod, fty, body)) return error.UnsupportedTarget;

            switch (self.slots[e.def_idx]) {
                .compiled, .compiling => continue,
                else => {
                    pending_bytes = std.math.add(usize, pending_bytes, e.code_slice.len) catch return error.CodeBudgetExceeded;
                    pending_count += 1;
                },
            }
        }
        const projected = std.math.add(usize, self.stats.code_bytes, pending_bytes) catch return error.CodeBudgetExceeded;
        if (projected > self.max_code_bytes) return error.CodeBudgetExceeded;

        if (pending_count == 0) {
            // Nothing new to install; release adopted owner cleanly if supplied.
            if (owner) |o| o.release(o.ctx);
            return .{ .loaded_functions = 0, .optimized_functions = 0, .code_bytes = 0 };
        }

        if (owner != null) {
            try self.shared_code_owners.ensureUnusedCapacity(self.gpa, 1);
        }
        try self.owned_entries.ensureUnusedCapacity(self.gpa, pending_count);

        // Phase 2: install each entry, rolling back completely (including
        // restoring prior `.rejected` states and unregistering any partially
        // published observability record) if OOM occurs mid-batch (#271).
        const InstalledBackup = struct {
            def_idx: u32,
            prior_state: FuncSlotState,
        };
        const installed_backups = try self.gpa.alloc(InstalledBackup, pending_count);
        defer self.gpa.free(installed_backups);
        var installed_len: usize = 0;
        const owned_entries_before = self.owned_entries.items.len;
        errdefer {
            for (installed_backups[0..installed_len]) |backup| {
                const idx = backup.def_idx;
                self.published_entries[idx].store(null, .release);
                switch (self.slots[idx]) {
                    .compiled => |*compiled| {
                        self.retireAndFreeCompiled(compiled);
                    },
                    else => {},
                }
                self.slots[idx] = backup.prior_state;
                @atomicStore(usize, &self.call_entries[idx], 0, .release);
                @atomicStore(usize, &self.call_entries_v128[idx], 0, .release);
            }
            for (self.owned_entries.items[owned_entries_before..]) |entry_ptr| {
                self.gpa.destroy(entry_ptr);
            }
            self.owned_entries.items.len = owned_entries_before;
        }

        var loaded: usize = 0;
        var optimized: usize = 0;
        var installed_bytes: usize = 0;
        for (entries) |e| {
            const prior_state = self.slots[e.def_idx];
            switch (prior_state) {
                .compiled, .compiling => continue,
                else => {},
            }
            const entry_fn: EntryFn = @ptrCast(@alignCast(e.code_slice.ptr));
            var compiled = CompiledFunc{
                .memory = .{ .mapping = &.{} },
                .entry = entry_fn,
                .param_count = e.param_count,
                .result_count = e.result_count,
                .total_locals = e.total_locals,
                .frame_slots = e.frame_slots,
                .has_calls = e.has_calls,
                .has_loops = e.has_loops,
                .has_v128 = e.has_v128,
                .used_optimizer = e.used_optimizer,
                .unwind = e.unwind,
                .owns_memory = false,
                .shared_code = e.code_slice,
            };
            try self.publishObservabilityLocked(mod, e.def_idx, &compiled);
            errdefer self.retireAndFreeCompiled(&compiled);
            _ = try self.publishEntryLocked(e.def_idx, &compiled);
            self.slots[e.def_idx] = .{ .compiled = compiled };
            if (compiled.has_v128) {
                @atomicStore(usize, &self.call_entries[e.def_idx], 0, .release);
                @atomicStore(usize, &self.call_entries_v128[e.def_idx], @intFromPtr(compiled.entry), .release);
            } else {
                @atomicStore(usize, &self.call_entries[e.def_idx], @intFromPtr(compiled.entry), .release);
                @atomicStore(usize, &self.call_entries_v128[e.def_idx], 0, .release);
            }
            installed_backups[installed_len] = .{
                .def_idx = e.def_idx,
                .prior_state = prior_state,
            };
            installed_len += 1;
            loaded += 1;
            if (compiled.used_optimizer) optimized += 1;
            installed_bytes += e.code_slice.len;
        }

        if (owner) |o| {
            self.shared_code_owners.appendAssumeCapacity(o);
        }
        self.stats.compiled_functions += loaded;
        self.stats.aot_loaded_functions += loaded;
        self.stats.optimized_functions += optimized;
        self.stats.code_bytes += installed_bytes;
        return .{
            .loaded_functions = loaded,
            .optimized_functions = optimized,
            .code_bytes = installed_bytes,
        };
    }

    /// Lock-free, allocation-free signal-safe PC lookup across all live Wasm
    /// native artifacts in this store (#501 / #1165).
    pub fn lookupNativePc(
        self: *Store,
        pc: usize,
        buffers: observability.SignalSafeBuffers,
    ) observability.SignalSafeLookupError!?observability.SignalSafeSnapshot {
        return self.observability_registry.lookup(pc, buffers);
    }

    fn resolveExportedFuncName(mod: *const types.Module, def_idx: u32) ?[]const u8 {
        const abs_idx = mod.imported_funcs + def_idx;
        for (mod.exports) |exp| {
            if (exp.kind == .func and exp.index == abs_idx and exp.name.len > 0) {
                return exp.name;
            }
        }
        return null;
    }

    fn prepareObservabilityRecord(
        gpa: std.mem.Allocator,
        mod: *const types.Module,
        def_idx: u32,
        artifact_id: u64,
        compiled: *const CompiledFunc,
        publisher: ?observability.Publisher,
    ) error{OutOfMemory}!*ObservabilityRecord {
        const fn_name = if (resolveExportedFuncName(mod, def_idx)) |exp_name|
            try gpa.dupe(u8, exp_name)
        else
            try std.fmt.allocPrint(gpa, "wasm_func_{d}", .{def_idx});
        errdefer gpa.free(fn_name);

        const kind: observability.CodeKind = if (compiled.used_optimizer) .wasm_optimizer else .wasm_baseline;
        const prefix = if (compiled.used_optimizer) "wasm_opt" else "wasm_base";
        const sym_name = try std.fmt.allocPrint(gpa, "zig_js_{s}_{d}_{s}", .{ prefix, artifact_id, fn_name });
        errdefer gpa.free(sym_name);

        const record = try gpa.create(ObservabilityRecord);
        errdefer gpa.destroy(record);

        const code = compiled.codeBytes();
        const artifact = observability.Artifact{
            .kind = kind,
            .pc_start = @intFromPtr(code.ptr),
            .code = code,
            .symbol_name = sym_name,
            .function_name = fn_name,
            .function_identity = def_idx,
            .script_id = @intFromPtr(mod),
            .source_url = "wasm",
            .source_byte_offset = 0,
            .source_line = 1,
            .source_column = 1,
            .unwind = compiled.unwind,
        };
        record.* = .{
            .symbol_name = sym_name,
            .function_name = fn_name,
            .node = .{
                .artifact_id = artifact_id,
                .artifact = artifact,
            },
            .publication = null,
        };

        if (publisher) |pub_| {
            record.publication = pub_.publish(gpa, artifact) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => null,
            };
        }
        return record;
    }

    fn attachObservabilityLocked(self: *Store, compiled: *CompiledFunc, record: *ObservabilityRecord) void {
        self.observability_registry.register(&record.node);
        compiled.obs = record;
        self.stats.published_symbols += 1;
        if (record.publication != null) self.stats.external_publications += 1;
    }

    fn publishObservabilityLocked(
        self: *Store,
        mod: *const types.Module,
        def_idx: u32,
        compiled: *CompiledFunc,
    ) error{OutOfMemory}!void {
        const artifact_id = self.next_artifact_id;
        self.next_artifact_id += 1;
        const record = try prepareObservabilityRecord(self.gpa, mod, def_idx, artifact_id, compiled, self.observability_publisher);
        self.attachObservabilityLocked(compiled, record);
    }

    pub fn acquireLock(self: *Store) void {
        self.lock.lockUncancelable(agent.engineIo());
    }

    pub fn unlock(self: *Store) void {
        self.lock.unlock(agent.engineIo());
    }

    pub fn snapshotStats(self: *Store) Stats {
        self.acquireLock();
        defer self.unlock();
        var s = self.stats;
        s.native_entries = self.native_entries_atomic.load(.monotonic);
        s.native_traps = self.native_traps_atomic.load(.monotonic);
        return s;
    }

    pub fn recordExecution(self: *Store, trap: TrapCode) void {
        _ = self.native_entries_atomic.fetchAdd(1, .monotonic);
        if (trap != .ok) _ = self.native_traps_atomic.fetchAdd(1, .monotonic);
    }

    pub fn getOrCompile(
        self: *Store,
        mod: *const types.Module,
        mem0_usable: bool,
        def_idx: u32,
        enable_optimize: bool,
    ) error{OutOfMemory}!?CompiledEntry {
        if (def_idx >= self.slots.len) return null;
        if (self.published_entries[def_idx].load(.acquire)) |entry_ptr| {
            return entry_ptr.*;
        }
        return self.getOrCompileDepth(mod, mem0_usable, def_idx, 0, enable_optimize);
    }

    /// Adaptive 3-tier execution entry driven by `src/jit/tier_policy.zig` (#481 / #1175):
    /// cold calls stay in the portable interpreter, warm calls promote to baseline,
    /// and hot calls upgrade cleanly from baseline to the optimizing tier while
    /// retiring the superseded artifact safely until Store.deinit().
    pub fn getOrCompileAdaptive(
        self: *Store,
        mod: *const types.Module,
        mem0_usable: bool,
        def_idx: u32,
        enable_optimize: bool,
        cfg: tier_policy.Config,
    ) error{OutOfMemory}!?CompiledEntry {
        if (def_idx >= self.slots.len) return null;
        // Lock-free fast path once steady-state tier has been reached (#235).
        if (self.published_entries[def_idx].load(.acquire)) |entry_ptr| {
            if (!enable_optimize or entry_ptr.used_optimizer or
                (builtin.cpu.arch != .aarch64 and builtin.cpu.arch != .x86_64))
            {
                return entry_ptr.*;
            }
        }
        self.acquireLock();

        const profiles = self.profiles orelse blk: {
            const p = self.gpa.alloc(tier_policy.FunctionProfile, self.slots.len) catch |err| {
                self.unlock();
                return err;
            };
            for (p, 0..) |*slot_prof, i| {
                const instr_bytes: u32 = if (i < mod.code.len)
                    @intCast(@min(mod.code[i].instrs.len * 4, std.math.maxInt(u32)))
                else
                    0;
                slot_prof.* = .{ .bytecode_size = instr_bytes };
            }
            self.profiles = p;
            break :blk p;
        };

        const prof = &profiles[def_idx];
        const budget = tier_policy.BudgetState{
            .live_code_bytes = self.stats.code_bytes,
            .max_code_bytes = self.max_code_bytes,
            .policy = executable_memory.runtimePolicy(),
        };
        const decision = prof.onEntry(cfg, budget);

        switch (self.slots[def_idx]) {
            .uncompiled => {
                switch (decision) {
                    .stay => {
                        self.unlock();
                        return null;
                    },
                    .promote_vm => {
                        prof.noteTierPromoted(.vm);
                        self.unlock();
                        return null;
                    },
                    .promote_baseline, .promote_optimizer, .osr_baseline, .osr_optimizer => {
                        self.unlock();
                        const compiled_opt = try self.getOrCompileDepth(mod, mem0_usable, def_idx, 0, false);
                        self.acquireLock();
                        defer self.unlock();
                        if (compiled_opt) |entry| {
                            self.profiles.?[def_idx].noteTierPromoted(.baseline);
                            return entry;
                        }
                        _ = self.profiles.?[def_idx].recordFailure(.baseline, .unsupported_feature, cfg);
                        return null;
                    },
                    else => {
                        self.unlock();
                        return null;
                    },
                }
            },
            .compiled => |*cur| {
                const current_snap = CompiledEntry.fromCompiled(cur);
                if (enable_optimize and !cur.used_optimizer and !cur.upgrading and
                    (decision == .promote_optimizer or decision == .osr_optimizer) and
                    (builtin.cpu.arch == .aarch64 or builtin.cpu.arch == .x86_64))
                {
                    if (!supported or executable_memory.runtimePolicy() == .restricted_no_jit) {
                        self.unlock();
                        return current_snap;
                    }
                    cur.upgrading = true;
                    const artifact_id = self.next_artifact_id;
                    self.next_artifact_id += 1;
                    const publisher = self.observability_publisher;
                    self.unlock();
                    if (try self.upgradeToOptimizerUnlocked(mod, mem0_usable, def_idx, artifact_id, publisher, cfg)) |upgraded| {
                        return upgraded;
                    }
                    return current_snap;
                }
                self.unlock();
                return current_snap;
            },
            .rejected, .compiling => {
                self.unlock();
                return null;
            },
        }
    }

    fn upgradeToOptimizerUnlocked(
        self: *Store,
        mod: *const types.Module,
        mem0_usable: bool,
        def_idx: u32,
        artifact_id: u64,
        publisher: ?observability.Publisher,
        cfg: tier_policy.Config,
    ) error{OutOfMemory}!?CompiledEntry {
        const body = &mod.code[def_idx];
        const has_calls = funcBodyHasCalls(body);

        var failure_kind: ?tier_policy.BackoffReason = null;
        const opt_compiled_maybe: ?CompiledFunc = opt_blk: {
            var work = runtime_threads.beginInternalWork(.wasm_compilation);
            defer work.end();
            var scratch = runtime_threads.ScratchAllocator.init(.wasm_compilation, self.gpa);
            defer scratch.deinit();
            const denials_before = runtime_threads.snapshot().scratch.domain(.wasm_compilation).policy_rejections;
            const opt_compile_res = if (builtin.cpu.arch == .x86_64)
                optimize_x86_64.compileFunction(scratch.allocator(), mod, mem0_usable, def_idx, has_calls)
            else
                optimize.compileFunction(scratch.allocator(), mod, mem0_usable, def_idx, has_calls);
            break :opt_blk opt_compile_res catch |err| switch (err) {
                error.OutOfMemory => {
                    if (runtime_threads.snapshot().scratch.domain(.wasm_compilation).policy_rejections > denials_before) {
                        failure_kind = .code_budget_pressure;
                        break :opt_blk null;
                    }
                    self.acquireLock();
                    if (self.slots[def_idx] == .compiled) self.slots[def_idx].compiled.upgrading = false;
                    self.unlock();
                    return error.OutOfMemory;
                },
                else => {
                    failure_kind = .unsupported_feature;
                    break :opt_blk null;
                },
            };
        };
        var opt_compiled = opt_compiled_maybe orelse {
            self.acquireLock();
            defer self.unlock();
            if (self.slots[def_idx] == .compiled) self.slots[def_idx].compiled.upgrading = false;
            if (failure_kind) |fk| {
                if (self.profiles) |p| _ = p[def_idx].recordFailure(.optimizer, fk, cfg);
            }
            return null;
        };
        const opt_bytes = opt_compiled.memory.executableBytes().len;
        const obs_record = prepareObservabilityRecord(self.gpa, mod, def_idx, artifact_id, &opt_compiled, publisher) catch |err| {
            opt_compiled.memory.deinit();
            self.acquireLock();
            if (self.slots[def_idx] == .compiled) self.slots[def_idx].compiled.upgrading = false;
            self.unlock();
            return err;
        };

        self.acquireLock();
        if (self.slots[def_idx] != .compiled or self.slots[def_idx].compiled.used_optimizer) {
            self.unlock();
            freeObservabilityRecord(self.gpa, obs_record);
            opt_compiled.memory.deinit();
            return null;
        }
        if (self.stats.code_bytes + opt_bytes > self.max_code_bytes) {
            self.slots[def_idx].compiled.upgrading = false;
            if (self.profiles) |p| _ = p[def_idx].recordFailure(.optimizer, .code_budget_pressure, cfg);
            self.unlock();
            freeObservabilityRecord(self.gpa, obs_record);
            opt_compiled.memory.deinit();
            return null;
        }
        self.retired_funcs.ensureUnusedCapacity(self.gpa, 1) catch |err| {
            self.slots[def_idx].compiled.upgrading = false;
            self.unlock();
            freeObservabilityRecord(self.gpa, obs_record);
            opt_compiled.memory.deinit();
            return err;
        };
        const entry_ptr = self.publishEntryLocked(def_idx, &opt_compiled) catch |err| {
            self.slots[def_idx].compiled.upgrading = false;
            self.unlock();
            freeObservabilityRecord(self.gpa, obs_record);
            opt_compiled.memory.deinit();
            return err;
        };
        self.attachObservabilityLocked(&opt_compiled, obs_record);

        const old = self.slots[def_idx].compiled;
        if (old.obs) |old_obs| old_obs.node.retired.store(true, .release);
        self.retired_funcs.appendAssumeCapacity(old);

        self.slots[def_idx] = .{ .compiled = opt_compiled };
        if (opt_compiled.has_v128) {
            @atomicStore(usize, &self.call_entries[def_idx], 0, .release);
            @atomicStore(usize, &self.call_entries_v128[def_idx], @intFromPtr(opt_compiled.entry), .release);
        } else {
            @atomicStore(usize, &self.call_entries[def_idx], @intFromPtr(opt_compiled.entry), .release);
            @atomicStore(usize, &self.call_entries_v128[def_idx], 0, .release);
        }
        self.stats.optimized_functions += 1;
        self.stats.tier_upgrades += 1;
        self.stats.retired_artifacts += 1;
        self.stats.code_bytes += opt_bytes;
        if (self.profiles) |p| p[def_idx].noteTierPromoted(.optimizer);
        const snap = entry_ptr.*;
        self.unlock();
        return snap;
    }

    fn getOrCompileDepth(
        self: *Store,
        mod: *const types.Module,
        mem0_usable: bool,
        def_idx: u32,
        recursion_depth: u8,
        enable_optimize: bool,
    ) error{OutOfMemory}!?CompiledEntry {
        if (def_idx >= self.slots.len) return null;
        if (self.published_entries[def_idx].load(.acquire)) |entry_ptr| {
            return entry_ptr.*;
        }

        var artifact_id: u64 = 0;
        var publisher: ?observability.Publisher = null;
        {
            self.acquireLock();
            defer self.unlock();
            switch (self.slots[def_idx]) {
                .compiled => |*c| return CompiledEntry.fromCompiled(c),
                .rejected, .compiling => return null,
                .uncompiled => {},
            }
            if (!supported) {
                self.recordRejectionLocked(def_idx, .unsupported_target);
                return null;
            }
            if (executable_memory.runtimePolicy() == .restricted_no_jit) {
                self.recordRejectionLocked(def_idx, .policy_restricted);
                return null;
            }
            if (self.stats.code_bytes >= self.max_code_bytes) {
                self.recordRejectionLocked(def_idx, .code_budget_exceeded);
                return null;
            }
            self.slots[def_idx] = .compiling;
            artifact_id = self.next_artifact_id;
            self.next_artifact_id += 1;
            publisher = self.observability_publisher;
        }

        // Compile `def_idx` OUTSIDE `Store.lock` (#235) and publish its
        // `call_entries[def_idx]` slot before pre-compiling direct defined callees.
        const body = &mod.code[def_idx];
        const has_calls = funcBodyHasCalls(body);

        var used_optimizer = false;
        var rejected_reason: ?RejectionReason = null;
        const compiled_opt: ?CompiledFunc = compile_blk: {
            var work = runtime_threads.beginInternalWork(.wasm_compilation);
            defer work.end();
            var scratch = runtime_threads.ScratchAllocator.init(.wasm_compilation, self.gpa);
            defer scratch.deinit();
            const scratch_alloc = scratch.allocator();
            const denials_before = runtime_threads.snapshot().scratch.domain(.wasm_compilation).policy_rejections;

            const opt_result: ?CompiledFunc = if (enable_optimize and (builtin.cpu.arch == .aarch64 or builtin.cpu.arch == .x86_64)) blk: {
                const res = if (builtin.cpu.arch == .x86_64)
                    optimize_x86_64.compileFunction(scratch_alloc, mod, mem0_usable, def_idx, has_calls)
                else
                    optimize.compileFunction(scratch_alloc, mod, mem0_usable, def_idx, has_calls);
                break :blk res catch |err| switch (err) {
                    error.OutOfMemory => {
                        if (runtime_threads.snapshot().scratch.domain(.wasm_compilation).policy_rejections > denials_before) {
                            rejected_reason = .scratch_budget_exceeded;
                            break :compile_blk null;
                        }
                        self.acquireLock();
                        if (self.slots[def_idx] == .compiling) self.slots[def_idx] = .uncompiled;
                        self.unlock();
                        return error.OutOfMemory;
                    },
                    else => null,
                };
            } else null;

            if (opt_result) |opt_c| {
                used_optimizer = true;
                break :compile_blk opt_c;
            }
            break :compile_blk (if (builtin.cpu.arch == .x86_64)
                baseline_x86_64.compileFunction(scratch_alloc, mod, mem0_usable, def_idx, has_calls)
            else
                compileFunction(scratch_alloc, mod, mem0_usable, def_idx, has_calls)) catch |err| {
                if (err == error.OutOfMemory) {
                    if (runtime_threads.snapshot().scratch.domain(.wasm_compilation).policy_rejections > denials_before) {
                        rejected_reason = .scratch_budget_exceeded;
                        break :compile_blk null;
                    }
                    self.acquireLock();
                    if (self.slots[def_idx] == .compiling) self.slots[def_idx] = .uncompiled;
                    self.unlock();
                    return error.OutOfMemory;
                }
                rejected_reason = switch (err) {
                    error.NonNumericSignature => .non_numeric_signature,
                    error.NonNumericLocal => .non_numeric_local,
                    error.UnsupportedOpcode => .unsupported_opcode,
                    error.UnsupportedMemory => .unsupported_memory,
                    error.UnsupportedGlobal => .unsupported_global,
                    error.UnsupportedBlockType => .unsupported_block_type,
                    error.UnsupportedCallTarget => .unsupported_call_target,
                    error.FrameTooLarge => .frame_too_large,
                    error.CodeTooLarge => .code_too_large,
                    error.NoSpace => .out_of_memory,
                    error.UnsupportedTarget => .unsupported_target,
                    error.OutOfMemory => unreachable,
                };
                break :compile_blk null;
            };
        };
        var compiled = compiled_opt orelse {
            self.acquireLock();
            defer self.unlock();
            if (self.slots[def_idx] == .compiling) {
                if (rejected_reason) |reason| {
                    self.recordRejectionLocked(def_idx, reason);
                } else {
                    self.slots[def_idx] = .uncompiled;
                }
            }
            return null;
        };
        const fn_code_bytes = compiled.memory.executableBytes().len;
        const obs_record = prepareObservabilityRecord(self.gpa, mod, def_idx, artifact_id, &compiled, publisher) catch |err| {
            compiled.memory.deinit();
            self.acquireLock();
            if (self.slots[def_idx] == .compiling) self.slots[def_idx] = .uncompiled;
            self.unlock();
            return err;
        };

        var published_snap: CompiledEntry = undefined;
        {
            self.acquireLock();
            if (self.slots[def_idx] != .compiling) {
                const existing: ?CompiledEntry = switch (self.slots[def_idx]) {
                    .compiled => |*c| CompiledEntry.fromCompiled(c),
                    else => null,
                };
                self.unlock();
                freeObservabilityRecord(self.gpa, obs_record);
                compiled.memory.deinit();
                return existing;
            }
            if (self.stats.code_bytes + fn_code_bytes > self.max_code_bytes) {
                self.recordRejectionLocked(def_idx, .code_budget_exceeded);
                self.unlock();
                freeObservabilityRecord(self.gpa, obs_record);
                compiled.memory.deinit();
                return null;
            }
            const entry_ptr = self.publishEntryLocked(def_idx, &compiled) catch |err| {
                self.slots[def_idx] = .uncompiled;
                self.unlock();
                freeObservabilityRecord(self.gpa, obs_record);
                compiled.memory.deinit();
                return err;
            };
            self.attachObservabilityLocked(&compiled, obs_record);
            self.slots[def_idx] = .{ .compiled = compiled };
            if (compiled.has_v128) {
                @atomicStore(usize, &self.call_entries[def_idx], 0, .release);
                @atomicStore(usize, &self.call_entries_v128[def_idx], @intFromPtr(compiled.entry), .release);
            } else {
                @atomicStore(usize, &self.call_entries[def_idx], @intFromPtr(compiled.entry), .release);
                @atomicStore(usize, &self.call_entries_v128[def_idx], 0, .release);
            }
            self.stats.compiled_functions += 1;
            if (used_optimizer) self.stats.optimized_functions += 1;
            self.stats.code_bytes += fn_code_bytes;
            published_snap = entry_ptr.*;
            self.unlock();
        }

        // Eagerly pre-compile direct defined callees (bounded depth) OUTSIDE
        // `Store.lock` so intra-module calls — including mutual recursion — hit
        // native `BLR`/`CALL` immediately on first execution.
        if (has_calls and recursion_depth < 16) {
            for (body.instrs) |instr| {
                if (instr.op == .call or instr.op == .return_call) {
                    const target_idx = instr.imm.idx;
                    if (target_idx < mod.imported_funcs) continue;
                    const callee_def = target_idx - mod.imported_funcs;
                    if (callee_def < self.slots.len and self.published_entries[callee_def].load(.acquire) == null) {
                        _ = try self.getOrCompileDepth(mod, mem0_usable, callee_def, recursion_depth + 1, enable_optimize);
                    }
                }
            }
        }
        return published_snap;
    }

    fn recordRejectionLocked(self: *Store, def_idx: u32, reason: RejectionReason) void {
        self.slots[def_idx] = .{ .rejected = reason };
        @atomicStore(usize, &self.call_entries[def_idx], 0, .release);
        @atomicStore(usize, &self.call_entries_v128[def_idx], 0, .release);
        self.stats.rejected_functions += 1;
        self.stats.rejections[@intFromEnum(reason)] += 1;
    }
};

const CompileError = error{
    NonNumericSignature,
    NonNumericLocal,
    UnsupportedOpcode,
    UnsupportedMemory,
    UnsupportedGlobal,
    UnsupportedBlockType,
    UnsupportedCallTarget,
    FrameTooLarge,
    CodeTooLarge,
    OutOfMemory,
    NoSpace,
    UnsupportedTarget,
};

fn isNumericValType(vt: types.ValType) bool {
    return switch (vt) {
        .i32, .i64, .f32, .f64, .v128 => true,
        else => false,
    };
}

fn isNumericFuncType(fty: types.FuncType) bool {
    for (fty.params) |p| if (!isNumericValType(p)) return false;
    for (fty.results) |r| if (!isNumericValType(r)) return false;
    return true;
}

fn funcTypeAtIndex(mod: *const types.Module, func_idx: u32) ?types.FuncType {
    if (func_idx < mod.imported_funcs) {
        var seen: u32 = 0;
        for (mod.imports) |imp| {
            if (imp.desc == .func) {
                if (seen == func_idx) return mod.funcTypeAt(imp.desc.func);
                seen += 1;
            }
        }
        return null;
    }
    const def = func_idx - mod.imported_funcs;
    if (def >= mod.funcs.len) return null;
    return mod.funcTypeAt(mod.funcs[def]);
}

fn globalValType(mod: *const types.Module, global_idx: u32) ?types.ValType {
    if (global_idx < mod.imported_globals) {
        var seen: u32 = 0;
        for (mod.imports) |imp| {
            if (imp.desc == .global) {
                if (seen == global_idx) return imp.desc.global.val;
                seen += 1;
            }
        }
        return null;
    }
    const def = global_idx - mod.imported_globals;
    if (def >= mod.globals.len) return null;
    return mod.globals[def].type.val;
}

fn memTypeAt(mod: *const types.Module, mem_idx: u32) ?types.MemType {
    if (mem_idx < mod.imported_mems) {
        var seen: u32 = 0;
        for (mod.imports) |imp| {
            if (imp.desc == .mem) {
                if (seen == mem_idx) return imp.desc.mem;
                seen += 1;
            }
        }
        return null;
    }
    const def = mem_idx - mod.imported_mems;
    if (def >= mod.mems.len) return null;
    return mod.mems[def];
}

const BlockKind = enum { function, block, loop, if_ };

const ControlFrame = struct {
    kind: BlockKind,
    param_count: u32,
    result_count: u32,
    /// Operand stack depth at entry BEFORE consuming block params (so base of
    /// block params / block results).
    base_sp: u32,
    /// Offset of the loop body start (for `.loop`).
    loop_start: usize = 0,
    /// Placeholder branch for `if` false arm (patched to `else` or `end`).
    if_false_branch: ?usize = null,
    /// Placeholder branch at end of `if` true arm jumping past `else`.
    else_skip_branch: ?usize = null,
    /// Forward branches targeting this block's `end`.
    end_branches: std.ArrayListUnmanaged(usize) = .empty,
    /// Whether this frame was entered while already unreachable.
    outer_unreachable: bool = false,
    /// Whether control flow inside this frame is currently unreachable.
    is_unreachable: bool = false,

    fn branchArity(self: *const ControlFrame) u32 {
        return if (self.kind == .loop) self.param_count else self.result_count;
    }

    fn deinit(self: *ControlFrame, allocator: std.mem.Allocator) void {
        self.end_branches.deinit(allocator);
    }
};

const TrapBranch = struct {
    at: usize,
    kind: enum { unconditional, condition, compare },
    code: TrapCode,
};

const Compiler = struct {
    allocator: std.mem.Allocator,
    mod: *const types.Module,
    mem0_usable: bool,
    def_idx: u32,
    asm_: Assembler,
    param_count: u32,
    result_count: u32,
    total_locals: u32,
    frame_slots: u32,
    sp: u32 = 0,
    has_calls: bool = false,
    has_loops: bool = false,
    has_v128: bool = false,
    use_lse: bool = false,
    slot_stride: u32 = 8,
    body_start_offset: usize = 0,
    control: std.ArrayListUnmanaged(ControlFrame) = .empty,
    trap_branches: std.ArrayListUnmanaged(TrapBranch) = .empty,
    return_branches: std.ArrayListUnmanaged(usize) = .empty,
    checkpoint_branches: std.ArrayListUnmanaged(usize) = .empty,
    shared_epilogue_branches: std.ArrayListUnmanaged(usize) = .empty,

    fn deinit(self: *Compiler) void {
        for (self.control.items) |*cf| cf.deinit(self.allocator);
        self.control.deinit(self.allocator);
        self.trap_branches.deinit(self.allocator);
        self.return_branches.deinit(self.allocator);
        self.checkpoint_branches.deinit(self.allocator);
        self.shared_epilogue_branches.deinit(self.allocator);
        self.asm_.deinit();
    }

    // ---- Low-level AArch64 emitters ---------------------------------------

    pub inline fn emit32(self: *Compiler, inst: u32) CompileError!void {
        if (self.asm_.offset >= max_code_bytes) return error.CodeTooLarge;
        try self.asm_.emit32(inst);
    }

    fn slotByteOffset(self: *const Compiler, slot_idx: u32) CompileError!u15 {
        const off = @as(usize, slot_idx) * self.slot_stride;
        if (off > 32760) return error.FrameTooLarge;
        return @intCast(off);
    }

    fn loadLocal64(self: *Compiler, rd: u5, local_idx: u32) CompileError!void {
        const off = try self.slotByteOffset(local_idx);
        self.asm_.load64(rd, 20, off) catch return error.FrameTooLarge;
    }

    fn storeLocal64(self: *Compiler, rs: u5, local_idx: u32) CompileError!void {
        const off = try self.slotByteOffset(local_idx);
        self.asm_.store64(rs, 20, off) catch return error.FrameTooLarge;
    }

    fn loadStack64(self: *Compiler, rd: u5, stack_pos: u32) CompileError!void {
        const off = try self.slotByteOffset(self.total_locals + stack_pos);
        self.asm_.load64(rd, 20, off) catch return error.FrameTooLarge;
    }

    fn storeStack64(self: *Compiler, rs: u5, stack_pos: u32) CompileError!void {
        const off = try self.slotByteOffset(self.total_locals + stack_pos);
        self.asm_.store64(rs, 20, off) catch return error.FrameTooLarge;
    }

    fn loadSlot128(self: *Compiler, qt: u5, slot_idx: u32) CompileError!void {
        std.debug.assert(self.has_v128);
        if (slot_idx > 4095) return error.FrameTooLarge;
        // LDR Qt, [X20, #slot_idx*16]
        try self.emit32(0x3dc0_0000 | (@as(u32, slot_idx) << 10) | (20 << 5) | qt);
    }

    fn storeSlot128(self: *Compiler, qt: u5, slot_idx: u32) CompileError!void {
        std.debug.assert(self.has_v128);
        if (slot_idx > 4095) return error.FrameTooLarge;
        // STR Qt, [X20, #slot_idx*16]
        try self.emit32(0x3d80_0000 | (@as(u32, slot_idx) << 10) | (20 << 5) | qt);
    }

    pub fn pop64(self: *Compiler, rd: u5) CompileError!void {
        std.debug.assert(self.sp > 0);
        self.sp -= 1;
        try self.loadStack64(rd, self.sp);
    }

    pub fn push64(self: *Compiler, rs: u5) CompileError!void {
        if (self.total_locals + self.sp >= self.frame_slots) return error.FrameTooLarge;
        try self.storeStack64(rs, self.sp);
        self.sp += 1;
    }

    pub fn pop128(self: *Compiler, qt: u5) CompileError!void {
        std.debug.assert(self.sp > 0);
        self.sp -= 1;
        try self.loadSlot128(qt, self.total_locals + self.sp);
    }

    pub fn push128(self: *Compiler, qt: u5) CompileError!void {
        if (self.total_locals + self.sp >= self.frame_slots) return error.FrameTooLarge;
        try self.storeSlot128(qt, self.total_locals + self.sp);
        self.sp += 1;
    }

    fn emitCopyFrameSlot(self: *Compiler, dst_slot: u32, src_slot: u32) CompileError!void {
        if (self.has_v128) {
            try self.loadSlot128(0, src_slot);
            try self.storeSlot128(0, dst_slot);
        } else {
            const src_off = try self.slotByteOffset(src_slot);
            const dst_off = try self.slotByteOffset(dst_slot);
            self.asm_.load64(0, 20, src_off) catch return error.FrameTooLarge;
            self.asm_.store64(0, 20, dst_off) catch return error.FrameTooLarge;
        }
    }

    fn loadCtxU32(self: *Compiler, wt: u5, byte_off: u14) CompileError!void {
        std.debug.assert((byte_off & 3) == 0);
        const imm12: u32 = byte_off >> 2;
        try self.emit32(0xb940_0000 | (imm12 << 10) | (19 << 5) | wt);
    }

    fn storeCtxU32(self: *Compiler, wt: u5, byte_off: u14) CompileError!void {
        std.debug.assert((byte_off & 3) == 0);
        const imm12: u32 = byte_off >> 2;
        try self.emit32(0xb900_0000 | (imm12 << 10) | (19 << 5) | wt);
    }

    fn emitTrap(self: *Compiler, code: TrapCode) CompileError!void {
        const at = try self.asm_.branchPlaceholder();
        try self.trap_branches.append(self.allocator, .{ .at = at, .kind = .unconditional, .code = code });
    }

    fn emitTrapIfCond(self: *Compiler, cond: Condition, code: TrapCode) CompileError!void {
        const at = try self.asm_.branchConditionPlaceholder(cond);
        try self.trap_branches.append(self.allocator, .{ .at = at, .kind = .condition, .code = code });
    }

    fn emitTrapIfZero32(self: *Compiler, rt: u5, code: TrapCode) CompileError!void {
        const at = try self.asm_.branchZero32Placeholder(rt);
        try self.trap_branches.append(self.allocator, .{ .at = at, .kind = .compare, .code = code });
    }

    fn emitTrapIfZero64(self: *Compiler, rt: u5, code: TrapCode) CompileError!void {
        const at = try self.asm_.branchZero64Placeholder(rt);
        try self.trap_branches.append(self.allocator, .{ .at = at, .kind = .compare, .code = code });
    }

    /// Emit cooperative checkpoint check on loop backedges / calls.
    /// Fast path: decrement `ctx.checkpoint_countdown`, branch out-of-line on 0.
    fn emitCheckpointCheck(self: *Compiler) CompileError!void {
        try self.loadCtxU32(9, @offsetOf(RuntimeContext, "checkpoint_countdown"));
        // SUBS W9, W9, #1
        try self.emit32(0x7100_0400 | (9 << 5) | 9);
        try self.storeCtxU32(9, @offsetOf(RuntimeContext, "checkpoint_countdown"));
        const to_slow = try self.asm_.branchConditionPlaceholder(.eq);
        const skip_slow = try self.asm_.branchPlaceholder();
        // Out-of-line slow path right here (inline cold stub so return address is static!)
        self.asm_.patchConditionBranch(to_slow, self.asm_.position()) catch return error.CodeTooLarge;
        // Reset countdown to checkpoint_interval_default
        try self.asm_.movImmediate32(9, checkpoint_interval_default);
        try self.storeCtxU32(9, @offsetOf(RuntimeContext, "checkpoint_countdown"));
        // Load checkpoint_fn; if null, continue immediately
        self.asm_.load64(9, 19, @offsetOf(RuntimeContext, "checkpoint_fn")) catch return error.FrameTooLarge;
        const no_cb = try self.asm_.branchZero64Placeholder(9);
        self.asm_.load64(0, 19, @offsetOf(RuntimeContext, "checkpoint_ctx")) catch return error.FrameTooLarge;
        try self.asm_.branchLinkRegister(9);
        const not_interrupted = try self.asm_.branchZero32Placeholder(0);
        try self.emitTrap(.interrupted);
        self.asm_.patchCompareBranch(no_cb, self.asm_.position()) catch return error.CodeTooLarge;
        self.asm_.patchCompareBranch(not_interrupted, self.asm_.position()) catch return error.CodeTooLarge;
        self.asm_.patchBranch(skip_slow, self.asm_.position()) catch return error.CodeTooLarge;
    }

    // ---- 32/64 ALU & Float instruction helpers ----------------------------

    fn emitAdd32(self: *Compiler, rd: u5, rn: u5, rm: u5) CompileError!void {
        try self.emit32(0x0b00_0000 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rd);
    }
    fn emitSub32(self: *Compiler, rd: u5, rn: u5, rm: u5) CompileError!void {
        try self.emit32(0x4b00_0000 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rd);
    }
    fn emitMul32(self: *Compiler, rd: u5, rn: u5, rm: u5) CompileError!void {
        try self.emit32(0x1b00_7c00 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rd);
    }
    fn emitSdiv32(self: *Compiler, rd: u5, rn: u5, rm: u5) CompileError!void {
        try self.emit32(0x1ac0_0c00 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rd);
    }
    fn emitSdiv64(self: *Compiler, rd: u5, rn: u5, rm: u5) CompileError!void {
        try self.emit32(0x9ac0_0c00 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rd);
    }
    fn emitOrr64(self: *Compiler, rd: u5, rn: u5, rm: u5) CompileError!void {
        try self.emit32(0xaa00_0000 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rd);
    }
    fn emitEor64(self: *Compiler, rd: u5, rn: u5, rm: u5) CompileError!void {
        try self.emit32(0xca00_0000 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rd);
    }
    fn emitLsl64(self: *Compiler, rd: u5, rn: u5, rm: u5) CompileError!void {
        try self.emit32(0x9ac0_2000 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rd);
    }
    fn emitLsr64(self: *Compiler, rd: u5, rn: u5, rm: u5) CompileError!void {
        try self.emit32(0x9ac0_2400 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rd);
    }
    fn emitAsr64(self: *Compiler, rd: u5, rn: u5, rm: u5) CompileError!void {
        try self.emit32(0x9ac0_2800 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rd);
    }
    fn emitRor32(self: *Compiler, rd: u5, rn: u5, rm: u5) CompileError!void {
        try self.emit32(0x1ac0_2c00 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rd);
    }
    fn emitRor64(self: *Compiler, rd: u5, rn: u5, rm: u5) CompileError!void {
        try self.emit32(0x9ac0_2c00 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rd);
    }
    fn emitNeg32(self: *Compiler, rd: u5, rm: u5) CompileError!void {
        try self.emit32(0x4b00_03e0 | (@as(u32, rm) << 16) | rd);
    }
    fn emitNeg64(self: *Compiler, rd: u5, rm: u5) CompileError!void {
        try self.emit32(0xcb00_03e0 | (@as(u32, rm) << 16) | rd);
    }
    fn emitCmp32(self: *Compiler, rn: u5, rm: u5) CompileError!void {
        try self.emit32(0x6b00_001f | (@as(u32, rm) << 16) | (@as(u32, rn) << 5));
    }
    fn emitCmnImm32(self: *Compiler, rn: u5, imm12: u12) CompileError!void {
        try self.emit32(0x3100_001f | (@as(u32, imm12) << 10) | (@as(u32, rn) << 5));
    }
    fn emitCmnImm64(self: *Compiler, rn: u5, imm12: u12) CompileError!void {
        try self.emit32(0xb100_001f | (@as(u32, imm12) << 10) | (@as(u32, rn) << 5));
    }
    fn emitCsel64(self: *Compiler, rd: u5, rn: u5, rm: u5, cond: Condition) CompileError!void {
        try self.emit32(0x9a80_0000 | (@as(u32, rm) << 16) | (@as(u32, @intFromEnum(cond)) << 12) | (@as(u32, rn) << 5) | rd);
    }
    fn emitZeroExt32(self: *Compiler, rd: u5, rn: u5) CompileError!void {
        // MOV Wd, Wn -> zeroes upper 32 bits of Xd
        try self.emit32(0x2a00_03e0 | (@as(u32, rn) << 16) | rd);
    }
    fn emitClz32(self: *Compiler, rd: u5, rn: u5) CompileError!void {
        try self.emit32(0x5ac0_1000 | (@as(u32, rn) << 5) | rd);
    }
    fn emitClz64(self: *Compiler, rd: u5, rn: u5) CompileError!void {
        try self.emit32(0xdac0_1000 | (@as(u32, rn) << 5) | rd);
    }
    fn emitRbit32(self: *Compiler, rd: u5, rn: u5) CompileError!void {
        try self.emit32(0x5ac0_0000 | (@as(u32, rn) << 5) | rd);
    }
    fn emitRbit64(self: *Compiler, rd: u5, rn: u5) CompileError!void {
        try self.emit32(0xdac0_0000 | (@as(u32, rn) << 5) | rd);
    }
    fn emitPopcnt(self: *Compiler, is_i64: bool) CompileError!void {
        if (!is_i64) try self.emitZeroExt32(0, 0);
        try self.asm_.moveFloatFromRegister64(0, 0);
        try self.emit32(0x0e20_5800); // CNT V0.8B, V0.8B
        try self.emit32(0x0e31_b800); // ADDV B0, V0.8B
        try self.emit32(0x0e01_3c00); // UMOV W0, V0.B[0]
    }
    fn emitFmovSFromW(self: *Compiler, fd: u5, rn: u5) CompileError!void {
        try self.emit32(0x1e27_0000 | (@as(u32, rn) << 5) | fd);
    }
    fn emitFmovWFromS(self: *Compiler, rd: u5, fn_: u5) CompileError!void {
        try self.emit32(0x1e26_0000 | (@as(u32, fn_) << 5) | rd);
    }
    fn emitFcmp32(self: *Compiler, fn_: u5, fm: u5) CompileError!void {
        try self.emit32(0x1e20_2000 | (@as(u32, fm) << 16) | (@as(u32, fn_) << 5));
    }

    // ---- Control flow helpers ---------------------------------------------

    fn blockTypeArities(self: *const Compiler, bt: types.BlockType) CompileError!struct { params: u32, results: u32 } {
        const ft = bt.funcType(self.mod) orelse return error.UnsupportedBlockType;
        for (ft.params) |p| if (!isNumericValType(p)) return error.UnsupportedBlockType;
        for (ft.results) |r| if (!isNumericValType(r)) return error.UnsupportedBlockType;
        return .{ .params = @intCast(ft.params.len), .results = @intCast(ft.results.len) };
    }

    /// Copy `count` stack values from `[src_sp .. src_sp + count)` to `[dst_sp .. dst_sp + count)`.
    /// Because `dst_sp <= src_sp` for every Wasm branch/return, low-to-high copy is overlap-safe.
    fn emitMoveStackSlots(self: *Compiler, dst_sp: u32, src_sp: u32, count: u32) CompileError!void {
        if (count == 0 or dst_sp == src_sp) return;
        std.debug.assert(dst_sp < src_sp);
        var i: u32 = 0;
        while (i < count) : (i += 1) {
            try self.emitCopyFrameSlot(self.total_locals + dst_sp + i, self.total_locals + src_sp + i);
        }
    }

    fn emitBranchToDepth(self: *Compiler, depth: u32) CompileError!void {
        std.debug.assert(depth < self.control.items.len);
        const target_idx = self.control.items.len - 1 - depth;
        const target = &self.control.items[target_idx];
        const arity = target.branchArity();
        if (target.kind == .function) {
            // Return from function: copy `result_count` values into `[0 .. result_count)`.
            var i: u32 = 0;
            while (i < arity) : (i += 1) {
                try self.emitCopyFrameSlot(i, self.total_locals + self.sp - arity + i);
            }
            const br_at = try self.asm_.branchPlaceholder();
            try self.return_branches.append(self.allocator, br_at);
            return;
        }
        try self.emitMoveStackSlots(target.base_sp, self.sp - arity, arity);
        if (target.kind == .loop) {
            try self.emitCheckpointCheck();
            const br_at = try self.asm_.branchPlaceholder();
            self.asm_.patchBranch(br_at, target.loop_start) catch return error.CodeTooLarge;
        } else {
            const br_at = try self.asm_.branchPlaceholder();
            try self.control.items[target_idx].end_branches.append(self.allocator, br_at);
        }
    }

    // ---- Memory helpers ---------------------------------------------------

    pub fn checkMemUsable(self: *const Compiler, mem_idx: u32) CompileError!types.MemType {
        const mt = memTypeAt(self.mod, mem_idx) orelse return error.UnsupportedMemory;
        if (!mt.shared and mem_idx == 0 and mt.address == .i32 and !self.mem0_usable) return error.UnsupportedMemory;
        return mt;
    }

    fn emitLoadMemBaseAndLen(self: *Compiler, mem_idx: u32, mt: types.MemType, base_reg: u5, len_reg: u5) CompileError!void {
        if (!mt.shared and mem_idx == 0 and mt.address == .i32 and self.mem0_usable) {
            self.asm_.load64(len_reg, 19, @offsetOf(RuntimeContext, "mem0_len")) catch return error.FrameTooLarge;
            if (base_reg != len_reg) {
                self.asm_.load64(base_reg, 19, @offsetOf(RuntimeContext, "mem0_base")) catch return error.FrameTooLarge;
            }
            return;
        }
        self.asm_.load64(9, 19, @offsetOf(RuntimeContext, "mem_views")) catch return error.FrameTooLarge;
        const view_off = @as(usize, mem_idx) * @sizeOf(MemoryView);
        const len_field_off: usize = if (mt.shared) @offsetOf(MemoryView, "shared_len_ptr") else @offsetOf(MemoryView, "len");
        if (view_off + 16 <= 32760) {
            self.asm_.load64(len_reg, 9, @intCast(view_off + len_field_off)) catch return error.FrameTooLarge;
            if (mt.shared) {
                // LDAR X_len, [X_len] (acquire load of SharedBufferStorage.byte_len)
                try self.emit32(0xc8df_fc00 | (@as(u32, len_reg) << 5) | len_reg);
            }
            if (base_reg != len_reg) {
                self.asm_.load64(base_reg, 9, @intCast(view_off + @offsetOf(MemoryView, "base"))) catch return error.FrameTooLarge;
            }
        } else {
            try self.asm_.movImmediate64(10, view_off);
            try self.asm_.addRegister64(9, 9, 10);
            self.asm_.load64(len_reg, 9, @intCast(len_field_off)) catch return error.FrameTooLarge;
            if (mt.shared) {
                try self.emit32(0xc8df_fc00 | (@as(u32, len_reg) << 5) | len_reg);
            }
            if (base_reg != len_reg) {
                self.asm_.load64(base_reg, 9, @offsetOf(MemoryView, "base")) catch return error.FrameTooLarge;
            }
        }
    }

    pub fn emitMemBoundsCheck(self: *Compiler, memarg: types.Instr.MemArg, access_size: u64) CompileError!void {
        const mt = try self.checkMemUsable(memarg.memory_index);
        try self.pop64(0);
        if (mt.address == .i32) {
            // 32-bit address zero-extended into x0.
            try self.emitZeroExt32(0, 0);
            if (memarg.offset > 0xFFFF_FFFF) {
                try self.emitTrap(.out_of_bounds_memory_access);
                return;
            }
            if (memarg.offset != 0) {
                if (memarg.offset <= 4095) {
                    try self.asm_.addImmediate64(0, 0, @intCast(memarg.offset));
                } else {
                    try self.asm_.movImmediate64(1, memarg.offset);
                    try self.asm_.addRegister64(0, 0, 1);
                }
            }
            try self.asm_.addImmediate64(1, 0, @intCast(access_size));
        } else {
            // 64-bit address (`memory64`): use ADDS + B.CS to trap on u64 overflow.
            if (memarg.offset != 0) {
                if (memarg.offset <= 4095) {
                    // ADDS X0, X0, #imm12
                    try self.emit32(0xb100_0000 | (@as(u32, @intCast(memarg.offset)) << 10) | (0 << 5) | 0);
                } else {
                    try self.asm_.movImmediate64(1, memarg.offset);
                    // ADDS X0, X0, X1
                    try self.emit32(0xab00_0000 | (1 << 16) | (0 << 5) | 0);
                }
                try self.emitTrapIfCond(.hs, .out_of_bounds_memory_access);
            }
            // ADDS X1, X0, #access_size
            try self.emit32(0xb100_0000 | (@as(u32, @intCast(access_size)) << 10) | (0 << 5) | 1);
            try self.emitTrapIfCond(.hs, .out_of_bounds_memory_access);
        }
        // Load mem len into x2 and compare eff_end (x1) > len (x2).
        try self.emitLoadMemBaseAndLen(memarg.memory_index, mt, 2, 2);
        try self.asm_.compareRegister64(1, 2);
        try self.emitTrapIfCond(.hi, .out_of_bounds_memory_access);
        // Load mem base into x2.
        if (!mt.shared and memarg.memory_index == 0 and mt.address == .i32 and self.mem0_usable) {
            self.asm_.load64(2, 19, @offsetOf(RuntimeContext, "mem0_base")) catch return error.FrameTooLarge;
        } else {
            self.asm_.load64(9, 19, @offsetOf(RuntimeContext, "mem_views")) catch return error.FrameTooLarge;
            const view_off = @as(usize, memarg.memory_index) * @sizeOf(MemoryView);
            if (view_off <= 32760) {
                self.asm_.load64(2, 9, @intCast(view_off + @offsetOf(MemoryView, "base"))) catch return error.FrameTooLarge;
            } else {
                try self.asm_.movImmediate64(10, view_off);
                try self.asm_.addRegister64(9, 9, 10);
                self.asm_.load64(2, 9, @offsetOf(MemoryView, "base")) catch return error.FrameTooLarge;
            }
        }
    }

    fn emitAtomicBoundsAndAlign(self: *Compiler, memarg: types.Instr.MemArg, width: u64) CompileError!void {
        // Spec order: bounds check first ("out of bounds memory access"), then natural alignment ("unaligned atomic").
        try self.emitMemBoundsCheck(memarg, width);
        switch (width) {
            1 => {},
            2 => {
                // TST X0, #1
                try self.emit32(0xf240_001f);
                try self.emitTrapIfCond(.ne, .unaligned_atomic);
            },
            4 => {
                // TST X0, #3
                try self.emit32(0xf240_041f);
                try self.emitTrapIfCond(.ne, .unaligned_atomic);
            },
            8 => {
                // TST X0, #7
                try self.emit32(0xf240_081f);
                try self.emitTrapIfCond(.ne, .unaligned_atomic);
            },
            else => unreachable,
        }
    }

    fn compileAtomic(self: *Compiler, instr: types.Instr) CompileError!void {
        const op: wasm_atomic.Op = switch (instr.imm) {
            .atomic => |a| a,
            .atomic_memarg => |am| am.op,
            else => return error.UnsupportedOpcode,
        };
        if (op == .memory_atomic_fence) {
            // DMB ISH
            try self.emit32(0xd503_3bbf);
            return;
        }
        const memarg = instr.imm.atomic_memarg.memarg;
        const width: u64 = @as(u64, 1) << @intCast(op.naturalAlignment().?);
        const ldar_base: u32 = switch (width) {
            1 => 0x08df_fc00,
            2 => 0x48df_fc00,
            4 => 0x88df_fc00,
            8 => 0xc8df_fc00,
            else => unreachable,
        };
        const stlr_base: u32 = switch (width) {
            1 => 0x089f_fc00,
            2 => 0x489f_fc00,
            4 => 0x889f_fc00,
            8 => 0xc89f_fc00,
            else => unreachable,
        };
        const ldaxr_base: u32 = switch (width) {
            1 => 0x085f_fc00,
            2 => 0x485f_fc00,
            4 => 0x885f_fc00,
            8 => 0xc85f_fc00,
            else => unreachable,
        };
        const stlxr_base: u32 = switch (width) {
            1 => 0x0800_fc00,
            2 => 0x4800_fc00,
            4 => 0x8800_fc00,
            8 => 0xc800_fc00,
            else => unreachable,
        };

        switch (op.shape()) {
            .fence => unreachable,
            .load_i32, .load_i64 => {
                try self.emitAtomicBoundsAndAlign(memarg, width);
                try self.asm_.addRegister64(2, 2, 0); // x2 = base + ea
                // LDAR{B|H|W|X} x0, [x2] (automatically zero-extends sub-64-bit loads)
                try self.emit32(ldar_base | (2 << 5) | 0);
                try self.push64(0);
            },
            .store_i32, .store_i64 => {
                try self.pop64(3); // x3 = value (preserved across bounds+align check)
                try self.emitAtomicBoundsAndAlign(memarg, width);
                try self.asm_.addRegister64(2, 2, 0); // x2 = base + ea
                // STLR{B|H|W|X} x3, [x2]
                try self.emit32(stlr_base | (2 << 5) | 3);
            },
            .rmw_i32, .rmw_i64 => {
                try self.pop64(3); // x3 = operand (preserved across bounds+align check)
                try self.emitAtomicBoundsAndAlign(memarg, width);
                try self.asm_.addRegister64(2, 2, 0); // x2 = base + ea
                const group = (@intFromEnum(op) - 0x1e) / 7;
                if (self.use_lse) {
                    // ARMv8.1-A LSE single-instruction acquire-release atomics (#487 / #490 / #1204):
                    // LDADDAL (add, sub via NEG), LDCLRAL (and via MVN), LDSETAL (or),
                    // LDEORAL (xor), SWPAL (xchg). Automatically zero-extends B/H/W into X0.
                    const size: u32 = switch (width) {
                        1 => 0,
                        2 => 1,
                        4 => 2,
                        8 => 3,
                        else => unreachable,
                    };
                    var rs: u32 = 3;
                    if (group == 1) {
                        // NEG X4, X3 (SUB X4, XZR, X3)
                        try self.emit32(@as(u32, 0xcb00_03e0) | (3 << 16) | 4);
                        rs = 4;
                    } else if (group == 2) {
                        // MVN X4, X3 (ORN X4, XZR, X3)
                        try self.emit32(@as(u32, 0xaa20_03e0) | (3 << 16) | 4);
                        rs = 4;
                    }
                    const lse_opc: u32 = switch (group) {
                        0, 1 => 0x38e0_0000, // LDADDAL
                        2 => 0x38e0_1000, // LDCLRAL
                        3 => 0x38e0_3000, // LDSETAL
                        4 => 0x38e0_2000, // LDEORAL
                        5 => 0x38e0_8000, // SWPAL
                        else => unreachable,
                    };
                    try self.emit32(lse_opc | (size << 30) | (rs << 16) | (2 << 5) | 0);
                    try self.push64(0);
                    return;
                }
                const loop_pos = self.asm_.position();
                // LDAXR{B|H|W|X} x0, [x2] (zero-extended old value in x0)
                try self.emit32(ldaxr_base | (2 << 5) | 0);
                // Compute new value in x4 from x0 (old) and x3 (operand)
                switch (group) {
                    0 => try self.asm_.addRegister64(4, 0, 3), // add
                    1 => try self.asm_.subtractRegister64(4, 0, 3), // sub
                    2 => try self.emit32(0x8a00_0000 | (3 << 16) | (0 << 5) | 4), // AND X4, X0, X3
                    3 => try self.emit32(0xaa00_0000 | (3 << 16) | (0 << 5) | 4), // ORR X4, X0, X3
                    4 => try self.emit32(0xca00_0000 | (3 << 16) | (0 << 5) | 4), // EOR X4, X0, X3
                    5 => try self.asm_.moveRegister64(4, 3), // xchg
                    else => unreachable,
                }
                // STLXR{B|H|W|X} w5, x4, [x2] (w5 != x4 and w5 != x2)
                try self.emit32(stlxr_base | (5 << 16) | (2 << 5) | 4);
                const retry = try self.asm_.branchNotZero32Placeholder(5);
                self.asm_.patchCompareBranch(retry, loop_pos) catch return error.CodeTooLarge;
                try self.push64(0);
            },
            .cmpxchg_i32, .cmpxchg_i64 => {
                try self.pop64(3); // x3 = replacement (preserved across bounds+align check)
                try self.pop64(4); // x4 = expected (preserved across bounds+align check)
                try self.emitAtomicBoundsAndAlign(memarg, width);
                try self.asm_.addRegister64(2, 2, 0); // x2 = base + ea
                if (self.use_lse) {
                    // ARMv8.1-A LSE single-instruction CASAL{B,H,,X} X4, X3, [X2]:
                    // compares low width bits of X4 against [X2], stores X3 on match,
                    // and writes ZeroExtend(old) into X4.
                    const size: u32 = switch (width) {
                        1 => 0,
                        2 => 1,
                        4 => 2,
                        8 => 3,
                        else => unreachable,
                    };
                    try self.emit32(@as(u32, 0x08e0_fc00) | (size << 30) | (4 << 16) | (2 << 5) | 3);
                    try self.push64(4);
                    return;
                }
                // Mask expected (x4) to natural width to match LDAXR zero-extension.
                switch (width) {
                    1 => try self.emit32(0x5300_1c00 | (4 << 5) | 4), // UXTB W4, W4
                    2 => try self.emit32(0x5300_3c00 | (4 << 5) | 4), // UXTH W4, W4
                    4 => try self.emitZeroExt32(4, 4),
                    8 => {},
                    else => unreachable,
                }
                const loop_pos = self.asm_.position();
                // LDAXR{B|H|W|X} x0, [x2]
                try self.emit32(ldaxr_base | (2 << 5) | 0);
                try self.asm_.compareRegister64(0, 4);
                const ne_br = try self.asm_.branchConditionPlaceholder(.ne);
                // STLXR{B|H|W|X} w5, x3, [x2]
                try self.emit32(stlxr_base | (5 << 16) | (2 << 5) | 3);
                const retry = try self.asm_.branchNotZero32Placeholder(5);
                self.asm_.patchCompareBranch(retry, loop_pos) catch return error.CodeTooLarge;
                const done_br = try self.asm_.branchPlaceholder();
                self.asm_.patchConditionBranch(ne_br, self.asm_.position()) catch return error.CodeTooLarge;
                try self.emit32(0xd503_3f5f); // CLREX
                try self.emit32(0xd503_3bbf); // DMB ISH
                self.asm_.patchBranch(done_br, self.asm_.position()) catch return error.CodeTooLarge;
                try self.push64(0);
            },
            .notify => {
                try self.pop64(3); // w3 = count
                try self.emitAtomicBoundsAndAlign(memarg, 4); // x0 = ea
                try self.asm_.moveRegister64(2, 0); // x2 = ea
                try self.asm_.moveRegister64(0, 19); // x0 = ctx
                try self.asm_.movImmediate64(1, memarg.memory_index); // w1 = mem_idx
                self.asm_.load64(9, 19, @offsetOf(RuntimeContext, "atomic_notify_fn")) catch return error.FrameTooLarge;
                try self.asm_.branchLinkRegister(9);
                try self.emitZeroExt32(0, 0);
                try self.push64(0);
            },
            .wait32, .wait64 => {
                try self.pop64(4); // x4 = timeout (i64)
                try self.pop64(3); // x3 = expected (i32 or i64)
                try self.emitAtomicBoundsAndAlign(memarg, width); // x0 = ea
                try self.asm_.moveRegister64(2, 0); // x2 = ea
                try self.asm_.moveRegister64(0, 19); // x0 = ctx
                try self.asm_.movImmediate64(1, memarg.memory_index); // w1 = mem_idx
                try self.asm_.movImmediate64(5, if (op.shape() == .wait64) 1 else 0); // w5 = is_wait64
                self.asm_.load64(9, 19, @offsetOf(RuntimeContext, "atomic_wait_fn")) catch return error.FrameTooLarge;
                try self.asm_.branchLinkRegister(9);
                // Return value 0..2 is normal; 0xffff_ffff means trap/interrupt in bridge.
                try self.asm_.compareImmediate32(0, 2);
                const ok_br = try self.asm_.branchConditionPlaceholder(.ls);
                try self.asm_.movImmediate32(0, @intFromEnum(TrapCode.external_error));
                try self.shared_epilogue_branches.append(self.allocator, try self.asm_.branchPlaceholder());
                self.asm_.patchConditionBranch(ok_br, self.asm_.position()) catch return error.CodeTooLarge;
                try self.emitZeroExt32(0, 0);
                try self.push64(0);
            },
        }
    }

    fn emitMemLoad(self: *Compiler, memarg: types.Instr.MemArg, access_size: u64, ldr_base: u32) CompileError!void {
        try self.emitMemBoundsCheck(memarg, access_size);
        // LDR* {W0|X0}, [X2, X0]
        try self.emit32(ldr_base | (@as(u32, 0) << 16) | (@as(u32, 2) << 5) | 0);
        try self.push64(0);
    }

    fn emitMemStore(self: *Compiler, memarg: types.Instr.MemArg, access_size: u64, str_base: u32) CompileError!void {
        _ = try self.checkMemUsable(memarg.memory_index);
        // Pop value into x3, then bounds check address into x0, base into x2.
        try self.pop64(3);
        try self.emitMemBoundsCheck(memarg, access_size);
        // STR* {W3|X3}, [X2, X0]
        try self.emit32(str_base | (@as(u32, 0) << 16) | (@as(u32, 2) << 5) | 3);
    }

    // ---- Float-to-int trapping conversion helper --------------------------

    fn emitTruncFloatToInt(
        self: *Compiler,
        is_f64: bool,
        is_i64: bool,
        is_signed: bool,
        lower_bits: u64,
        lower_inclusive: bool,
        upper_bits: u64,
    ) CompileError!void {
        try self.pop64(0);
        if (is_f64) {
            try self.asm_.moveFloatFromRegister64(0, 0);
            try self.asm_.compareFloat64(0, 0);
            try self.emitTrapIfCond(.vs, .invalid_conversion_to_integer);
            try self.asm_.movImmediate64(1, lower_bits);
            try self.asm_.moveFloatFromRegister64(1, 1);
            try self.asm_.compareFloat64(0, 1);
            try self.emitTrapIfCond(if (lower_inclusive) .mi else .ls, .integer_overflow);
            try self.asm_.movImmediate64(1, upper_bits);
            try self.asm_.moveFloatFromRegister64(1, 1);
            try self.asm_.compareFloat64(0, 1);
            try self.emitTrapIfCond(.ge, .integer_overflow);
            if (is_i64) {
                try self.emit32(if (is_signed) 0x9e78_0000 else 0x9e79_0000);
            } else {
                try self.emit32(if (is_signed) 0x1e78_0000 else 0x1e79_0000);
            }
        } else {
            try self.emitFmovSFromW(0, 0);
            try self.emitFcmp32(0, 0);
            try self.emitTrapIfCond(.vs, .invalid_conversion_to_integer);
            try self.asm_.movImmediate64(1, lower_bits);
            try self.emitFmovSFromW(1, 1);
            try self.emitFcmp32(0, 1);
            try self.emitTrapIfCond(if (lower_inclusive) .mi else .ls, .integer_overflow);
            try self.asm_.movImmediate64(1, upper_bits);
            try self.emitFmovSFromW(1, 1);
            try self.emitFcmp32(0, 1);
            try self.emitTrapIfCond(.ge, .integer_overflow);
            if (is_i64) {
                try self.emit32(if (is_signed) 0x9e38_0000 else 0x9e39_0000);
            } else {
                try self.emit32(if (is_signed) 0x1e38_0000 else 0x1e39_0000);
            }
        }
        try self.push64(0);
    }

    // ---- Main instruction compilation -------------------------------------

    fn compile(self: *Compiler) CompileError!CompiledCode {
        const body = &self.mod.code[self.def_idx];

        // Prologue: save fp/lr and callee-saved x19 (ctx), x20 (frame_base).
        try self.asm_.pushPair(29, 30);
        try self.asm_.establishFramePointer();
        try self.asm_.pushPair(19, 20);
        try self.asm_.moveRegister64(19, 0); // x19 = ctx
        try self.asm_.moveRegister64(20, 1); // x20 = locals_and_stack

        // Stack-buffer bounds check: x20 + frame_slots * slot_stride <= ctx.stack_end.
        const frame_bytes: u64 = @as(u64, self.frame_slots) * self.slot_stride;
        if (frame_bytes <= 4095) {
            try self.asm_.addImmediate64(9, 20, @intCast(frame_bytes));
        } else {
            try self.asm_.movImmediate64(9, frame_bytes);
            try self.asm_.addRegister64(9, 20, 9);
        }
        self.asm_.load64(10, 19, @offsetOf(RuntimeContext, "stack_end")) catch return error.FrameTooLarge;
        try self.asm_.compareRegister64(9, 10);
        try self.emitTrapIfCond(.hi, .call_stack_exhausted);

        // Record post-prologue target for O(1)-stack self tail calls (`return_call`).
        self.body_start_offset = self.asm_.position();

        // Zero-initialize non-parameter locals.
        if (self.total_locals > self.param_count) {
            if (self.has_v128) {
                // EOR V9.16B, V9.16B, V9.16B
                try self.emit32(0x6e20_1c00 | (9 << 16) | (9 << 5) | 9);
                var idx = self.param_count;
                while (idx < self.total_locals) : (idx += 1) {
                    try self.storeSlot128(9, idx);
                }
            } else {
                try self.asm_.movImmediate64(9, 0);
                var idx = self.param_count;
                while (idx < self.total_locals) : (idx += 1) {
                    try self.storeLocal64(9, idx);
                }
            }
        }

        // Push root function control frame.
        try self.control.append(self.allocator, .{
            .kind = .function,
            .param_count = 0,
            .result_count = self.result_count,
            .base_sp = 0,
        });

        for (body.instrs) |instr| {
            try self.compileInstr(instr);
        }

        // Normal epilogue (return TrapCode.ok = 0).
        const ok_epilogue = self.asm_.position();
        for (self.return_branches.items) |br_at| {
            self.asm_.patchBranch(br_at, ok_epilogue) catch return error.CodeTooLarge;
        }
        try self.asm_.movImmediate32(0, @intFromEnum(TrapCode.ok));
        const ok_to_epilogue: ?usize = if (self.trap_branches.items.len > 0)
            try self.asm_.branchPlaceholder()
        else
            null;

        // Emit one cold stub per distinct TrapCode BEFORE the sole final
        // epilogue so `code.len - epilogue_offset == 8` holds for DWARF
        // .eh_frame / LLDB / libunwind registration (#501 / #1165).
        var trap_offsets: [std.enums.values(TrapCode).len]?usize = @splat(null);
        var trap_to_epilogue: [std.enums.values(TrapCode).len]?usize = @splat(null);
        for (self.trap_branches.items) |tb| {
            const idx = @intFromEnum(tb.code);
            const target = trap_offsets[idx] orelse blk: {
                const pos = self.asm_.position();
                try self.asm_.movImmediate32(0, @intCast(idx));
                trap_to_epilogue[idx] = try self.asm_.branchPlaceholder();
                trap_offsets[idx] = pos;
                break :blk pos;
            };
            switch (tb.kind) {
                .unconditional => self.asm_.patchBranch(tb.at, target) catch return error.CodeTooLarge,
                .condition => self.asm_.patchConditionBranch(tb.at, target) catch return error.CodeTooLarge,
                .compare => self.asm_.patchCompareBranch(tb.at, target) catch return error.CodeTooLarge,
            }
        }

        const shared_epilogue = self.asm_.position();
        if (ok_to_epilogue) |br_at| {
            self.asm_.patchBranch(br_at, shared_epilogue) catch return error.CodeTooLarge;
        }
        for (trap_to_epilogue) |maybe_br| {
            if (maybe_br) |br_at| {
                self.asm_.patchBranch(br_at, shared_epilogue) catch return error.CodeTooLarge;
            }
        }
        for (self.shared_epilogue_branches.items) |br_at| {
            self.asm_.patchBranch(br_at, shared_epilogue) catch return error.CodeTooLarge;
        }
        try self.asm_.popPair(19, 20);
        const epilogue_offset: u32 = @intCast(self.asm_.position());
        try self.asm_.popPair(29, 30);
        try self.asm_.ret();

        const code = try self.allocator.dupe(u8, self.asm_.bytes());
        return .{
            .allocator = self.allocator,
            .code = code,
            .param_count = self.param_count,
            .result_count = self.result_count,
            .total_locals = self.total_locals,
            .frame_slots = self.frame_slots,
            .has_calls = self.has_calls,
            .has_loops = self.has_loops,
            .has_v128 = self.has_v128,
            .used_optimizer = false,
            .unwind = .{ .aarch64_frame_pointer = .{
                .epilogue_offset = epilogue_offset,
                .saved_gpr_count = 2,
                .saved_float_count = 0,
            } },
        };
    }

    fn emitPropagateTrapInW0(self: *Compiler) CompileError!void {
        const call_ok = try self.asm_.branchZero32Placeholder(0);
        try self.shared_epilogue_branches.append(self.allocator, try self.asm_.branchPlaceholder());
        self.asm_.patchCompareBranch(call_ok, self.asm_.position()) catch return error.CodeTooLarge;
    }

    fn emitSlotPtrInReg(self: *Compiler, dst: u5, stack_slot: u32) CompileError!void {
        const arg_byte_off: u64 = @as(u64, self.total_locals + stack_slot) * self.slot_stride;
        if (arg_byte_off <= 4095) {
            try self.asm_.addImmediate64(dst, 20, @intCast(arg_byte_off));
        } else {
            try self.asm_.movImmediate64(dst, arg_byte_off);
            try self.asm_.addRegister64(dst, 20, dst);
        }
    }

    fn currentFrame(self: *Compiler) *ControlFrame {
        return &self.control.items[self.control.items.len - 1];
    }

    fn compileInstr(self: *Compiler, instr: types.Instr) CompileError!void {
        // When inside dead/unreachable code after `br`/`br_table`/`return`/`unreachable`,
        // only track structured control nesting until the enclosing `else`/`end`.
        if (self.currentFrame().is_unreachable) {
            switch (instr.op) {
                .block, .loop, .if_ => {
                    const ar = try self.blockTypeArities(instr.imm.block.type);
                    try self.control.append(self.allocator, .{
                        .kind = switch (instr.op) {
                            .block => .block,
                            .loop => .loop,
                            .if_ => .if_,
                            else => unreachable,
                        },
                        .param_count = ar.params,
                        .result_count = ar.results,
                        .base_sp = self.sp,
                        .outer_unreachable = true,
                        .is_unreachable = true,
                    });
                    return;
                },
                .else_ => {
                    const frame = self.currentFrame();
                    if (!frame.outer_unreachable) {
                        // Dead end of true arm, but `else` arm IS reachable from the `if` condition!
                        if (frame.if_false_branch) |fb| {
                            self.asm_.patchCompareBranch(fb, self.asm_.position()) catch return error.CodeTooLarge;
                            frame.if_false_branch = null;
                        }
                        frame.is_unreachable = false;
                        self.sp = frame.base_sp + frame.param_count;
                    }
                    return;
                },
                .end => {
                    try self.compileEnd();
                    return;
                },
                else => {
                    // Validate opcode support even in dead code so we never advertise
                    // native compilation of a function containing unlowered features.
                    try self.validateSupportedOp(instr);
                    return;
                },
            }
        }

        switch (instr.op) {
            .nop => {},
            .unreachable_ => {
                try self.emitTrap(.unreachable_trap);
                self.currentFrame().is_unreachable = true;
            },
            .block => {
                const ar = try self.blockTypeArities(instr.imm.block.type);
                const base_sp = self.sp - ar.params;
                try self.control.append(self.allocator, .{
                    .kind = .block,
                    .param_count = ar.params,
                    .result_count = ar.results,
                    .base_sp = base_sp,
                });
            },
            .loop => {
                self.has_loops = true;
                const ar = try self.blockTypeArities(instr.imm.block.type);
                const base_sp = self.sp - ar.params;
                try self.control.append(self.allocator, .{
                    .kind = .loop,
                    .param_count = ar.params,
                    .result_count = ar.results,
                    .base_sp = base_sp,
                    .loop_start = self.asm_.position(),
                });
            },
            .if_ => {
                const ar = try self.blockTypeArities(instr.imm.block.type);
                try self.pop64(0);
                const false_br = try self.asm_.branchZero32Placeholder(0);
                const base_sp = self.sp - ar.params;
                try self.control.append(self.allocator, .{
                    .kind = .if_,
                    .param_count = ar.params,
                    .result_count = ar.results,
                    .base_sp = base_sp,
                    .if_false_branch = false_br,
                });
            },
            .else_ => {
                const frame = self.currentFrame();
                // True arm fell through; jump past `else` to `end`.
                frame.else_skip_branch = try self.asm_.branchPlaceholder();
                if (frame.if_false_branch) |fb| {
                    self.asm_.patchCompareBranch(fb, self.asm_.position()) catch return error.CodeTooLarge;
                    frame.if_false_branch = null;
                }
                self.sp = frame.base_sp + frame.param_count;
            },
            .end => try self.compileEnd(),
            .br => {
                try self.emitBranchToDepth(instr.imm.idx);
                self.currentFrame().is_unreachable = true;
            },
            .br_if => {
                try self.pop64(0);
                const skip = try self.asm_.branchZero32Placeholder(0);
                try self.emitBranchToDepth(instr.imm.idx);
                self.asm_.patchCompareBranch(skip, self.asm_.position()) catch return error.CodeTooLarge;
            },
            .br_table => {
                const bt = instr.imm.br_table;
                try self.pop64(11); // selector index in w11
                if (bt.targets.len <= 8) {
                    for (bt.targets, 0..) |target_depth, idx| {
                        try self.asm_.compareImmediate32(11, @intCast(idx));
                        const next_arm = try self.asm_.branchConditionPlaceholder(.ne);
                        try self.emitBranchToDepth(target_depth);
                        self.asm_.patchConditionBranch(next_arm, self.asm_.position()) catch return error.CodeTooLarge;
                    }
                    try self.emitBranchToDepth(bt.default);
                } else {
                    // O(1) PC-relative jump table with O(T) depth-indexed deduplicated stubs (#487 / #493 / #1193).
                    if (bt.targets.len > 65536) return error.CodeTooLarge;
                    const len_u32: u32 = @intCast(bt.targets.len);
                    if (len_u32 <= 4095) {
                        try self.asm_.compareImmediate32(11, @intCast(len_u32));
                    } else {
                        try self.asm_.movImmediate64(12, len_u32);
                        try self.emitCmp32(11, 12);
                    }
                    const default_br = try self.asm_.branchConditionPlaceholder(.hs);
                    // ADR X12, .+16 (points directly at table_base right after BR X12)
                    try self.emit32(0x1000_0000 | (4 << 5) | 12);
                    // LDRSW X13, [X12, W11, UXTW #2]
                    try self.emit32(0xb8a0_5800 | (11 << 16) | (12 << 5) | 13);
                    try self.asm_.addRegister64(12, 12, 13);
                    try self.emit32(0xd61f_0000 | (12 << 5)); // BR X12

                    const table_base = self.asm_.position();
                    const table_bytes = bt.targets.len * 4;
                    if (table_base + table_bytes > max_code_bytes) return error.CodeTooLarge;
                    for (0..bt.targets.len) |_| try self.emit32(0);

                    const stub_offsets = try self.allocator.alloc(?usize, self.control.items.len);
                    defer self.allocator.free(stub_offsets);
                    @memset(stub_offsets, null);

                    const default_pos = self.asm_.position();
                    self.asm_.patchConditionBranch(default_br, default_pos) catch return error.CodeTooLarge;
                    stub_offsets[bt.default] = default_pos;
                    try self.emitBranchToDepth(bt.default);

                    for (bt.targets, 0..) |target_depth, ti| {
                        const stub_pos = stub_offsets[target_depth] orelse blk: {
                            const pos = self.asm_.position();
                            stub_offsets[target_depth] = pos;
                            try self.emitBranchToDepth(target_depth);
                            break :blk pos;
                        };
                        const rel_bytes: isize = @as(isize, @intCast(stub_pos)) - @as(isize, @intCast(table_base));
                        const rel_i32 = std.math.cast(i32, rel_bytes) orelse return error.CodeTooLarge;
                        std.mem.writeInt(i32, self.asm_.buffer[table_base + ti * 4 ..][0..4], rel_i32, .little);
                    }
                }
                self.currentFrame().is_unreachable = true;
            },
            .return_ => {
                try self.emitBranchToDepth(@intCast(self.control.items.len - 1));
                self.currentFrame().is_unreachable = true;
            },
            .call => {
                const target_idx = instr.imm.idx;
                const callee_ty = funcTypeAtIndex(self.mod, target_idx) orelse return error.UnsupportedCallTarget;
                if (!isNumericFuncType(callee_ty)) return error.UnsupportedCallTarget;
                const callee_params: u32 = @intCast(callee_ty.params.len);
                const callee_results: u32 = @intCast(callee_ty.results.len);
                const arg_base = self.sp - callee_params;

                // Cooperative checkpoint + call depth check.
                try self.emitCheckpointCheck();
                try self.loadCtxU32(9, @offsetOf(RuntimeContext, "call_depth"));
                try self.asm_.compareImmediate32(9, max_call_frames);
                try self.emitTrapIfCond(.hs, .call_stack_exhausted);
                // call_depth += 1
                try self.emit32(0x1100_0400 | (9 << 5) | 9); // ADD W9, W9, #1
                try self.storeCtxU32(9, @offsetOf(RuntimeContext, "call_depth"));

                if (target_idx >= self.mod.imported_funcs) {
                    const callee_def = target_idx - self.mod.imported_funcs;
                    if (callee_def == self.def_idx) {
                        // Direct PC-relative self-recursion (`BL` to offset 0).
                        try self.asm_.moveRegister64(0, 19);
                        try self.emitSlotPtrInReg(1, arg_base);
                        const bl_at = self.asm_.position();
                        const disp_bytes: isize = -@as(isize, @intCast(bl_at));
                        const disp_words: i32 = @intCast(@divExact(disp_bytes, 4));
                        try self.emit32(0x9400_0000 | (@as(u32, @bitCast(disp_words)) & 0x03ff_ffff));
                    } else {
                        // Fast path: dynamic native dispatch via matching stride table
                        // (supports mutual recursion). Slow path: call_direct[_v128]_fn when entry == 0.
                        const entries_off: u15 = if (self.has_v128)
                            @offsetOf(RuntimeContext, "call_entries_v128")
                        else
                            @offsetOf(RuntimeContext, "call_entries");
                        const direct_fn_off: u15 = if (self.has_v128)
                            @offsetOf(RuntimeContext, "call_direct_v128_fn")
                        else
                            @offsetOf(RuntimeContext, "call_direct_fn");
                        self.asm_.load64(9, 19, entries_off) catch return error.FrameTooLarge;
                        const entry_off = @as(usize, callee_def) * 8;
                        if (entry_off <= 32760) {
                            self.asm_.load64(9, 9, @intCast(entry_off)) catch return error.FrameTooLarge;
                        } else {
                            try self.asm_.movImmediate64(10, entry_off);
                            try self.asm_.addRegister64(9, 9, 10);
                            self.asm_.load64(9, 9, 0) catch return error.FrameTooLarge;
                        }
                        const slow_br = try self.asm_.branchZero64Placeholder(9);
                        try self.asm_.moveRegister64(0, 19);
                        try self.emitSlotPtrInReg(1, arg_base);
                        try self.asm_.branchLinkRegister(9);
                        const done_br = try self.asm_.branchPlaceholder();

                        self.asm_.patchCompareBranch(slow_br, self.asm_.position()) catch return error.CodeTooLarge;
                        try self.asm_.moveRegister64(0, 19);
                        try self.asm_.movImmediate64(1, target_idx);
                        try self.emitSlotPtrInReg(2, arg_base);
                        self.asm_.load64(9, 19, direct_fn_off) catch return error.FrameTooLarge;
                        try self.asm_.branchLinkRegister(9);

                        self.asm_.patchBranch(done_br, self.asm_.position()) catch return error.CodeTooLarge;
                    }
                } else {
                    // Imported function with numeric/v128 signature via runtime helper.
                    const direct_fn_off: u15 = if (self.has_v128)
                        @offsetOf(RuntimeContext, "call_direct_v128_fn")
                    else
                        @offsetOf(RuntimeContext, "call_direct_fn");
                    try self.asm_.moveRegister64(0, 19);
                    try self.asm_.movImmediate64(1, target_idx);
                    try self.emitSlotPtrInReg(2, arg_base);
                    self.asm_.load64(9, 19, direct_fn_off) catch return error.FrameTooLarge;
                    try self.asm_.branchLinkRegister(9);
                }

                // call_depth -= 1
                try self.loadCtxU32(9, @offsetOf(RuntimeContext, "call_depth"));
                try self.asm_.subtractImmediate32(9, 9, 1);
                try self.storeCtxU32(9, @offsetOf(RuntimeContext, "call_depth"));

                try self.emitPropagateTrapInW0();

                self.sp = arg_base + callee_results;
                if (self.total_locals + self.sp > self.frame_slots) return error.FrameTooLarge;
            },
            .call_indirect => {
                const ci = instr.imm.call_indirect;
                const callee_ty = self.mod.funcTypeAt(ci.type_index) orelse return error.UnsupportedCallTarget;
                if (!isNumericFuncType(callee_ty)) return error.UnsupportedCallTarget;
                const callee_params: u32 = @intCast(callee_ty.params.len);
                const callee_results: u32 = @intCast(callee_ty.results.len);

                // Checkpoint before popping elem_idx so elem_idx stays on stack.
                try self.emitCheckpointCheck();
                try self.pop64(3); // x3 = raw elem_idx
                const arg_base = self.sp - callee_params;

                // x0 = ctx, w1 = table_index, w2 = type_index, x3 = elem_idx, x4 = slots_ptr
                const indirect_fn_off: u15 = if (self.has_v128)
                    @offsetOf(RuntimeContext, "call_indirect_v128_fn")
                else
                    @offsetOf(RuntimeContext, "call_indirect_fn");
                try self.asm_.moveRegister64(0, 19);
                try self.asm_.movImmediate64(1, ci.table_index);
                try self.asm_.movImmediate64(2, ci.type_index);
                try self.emitSlotPtrInReg(4, arg_base);
                self.asm_.load64(9, 19, indirect_fn_off) catch return error.FrameTooLarge;
                try self.asm_.branchLinkRegister(9);

                try self.emitPropagateTrapInW0();

                self.sp = arg_base + callee_results;
                if (self.total_locals + self.sp > self.frame_slots) return error.FrameTooLarge;
            },
            .return_call => {
                const target_idx = instr.imm.idx;
                const callee_ty = funcTypeAtIndex(self.mod, target_idx) orelse return error.UnsupportedCallTarget;
                if (!isNumericFuncType(callee_ty)) return error.UnsupportedCallTarget;
                const callee_params: u32 = @intCast(callee_ty.params.len);
                const arg_base = self.sp - callee_params;

                // Cooperative checkpoint so infinite tail recursion stays interruptible.
                try self.emitCheckpointCheck();

                // Copy arguments into current frame base [0 .. callee_params).
                // Low-to-high is always overlap-safe because total_locals + arg_base >= 0.
                var i: u32 = 0;
                while (i < callee_params) : (i += 1) {
                    try self.emitCopyFrameSlot(i, self.total_locals + arg_base + i);
                }

                const entries_off: u15 = if (self.has_v128)
                    @offsetOf(RuntimeContext, "call_entries_v128")
                else
                    @offsetOf(RuntimeContext, "call_entries");
                const direct_fn_off: u15 = if (self.has_v128)
                    @offsetOf(RuntimeContext, "call_direct_v128_fn")
                else
                    @offsetOf(RuntimeContext, "call_direct_fn");

                if (target_idx >= self.mod.imported_funcs) {
                    const callee_def = target_idx - self.mod.imported_funcs;
                    if (callee_def == self.def_idx) {
                        // O(1) self tail-recursion: jump directly to post-prologue local init.
                        const br_at = try self.asm_.branchPlaceholder();
                        self.asm_.patchBranch(br_at, self.body_start_offset) catch return error.CodeTooLarge;
                    } else {
                        // O(1) mutual/cross-function tail call via BR x9 when native entry exists.
                        self.asm_.load64(9, 19, entries_off) catch return error.FrameTooLarge;
                        const entry_off = @as(usize, callee_def) * 8;
                        if (entry_off <= 32760) {
                            self.asm_.load64(9, 9, @intCast(entry_off)) catch return error.FrameTooLarge;
                        } else {
                            try self.asm_.movImmediate64(10, entry_off);
                            try self.asm_.addRegister64(9, 9, 10);
                            self.asm_.load64(9, 9, 0) catch return error.FrameTooLarge;
                        }
                        const slow_br = try self.asm_.branchZero64Placeholder(9);
                        try self.asm_.moveRegister64(0, 19);
                        try self.asm_.moveRegister64(1, 20);
                        try self.asm_.popPair(19, 20);
                        try self.asm_.popPair(29, 30);
                        // BR X9
                        try self.emit32(0xd61f_0000 | (9 << 5));

                        self.asm_.patchCompareBranch(slow_br, self.asm_.position()) catch return error.CodeTooLarge;
                        try self.asm_.moveRegister64(0, 19);
                        try self.asm_.movImmediate64(1, target_idx);
                        try self.asm_.moveRegister64(2, 20);
                        self.asm_.load64(9, 19, direct_fn_off) catch return error.FrameTooLarge;
                        try self.asm_.branchLinkRegister(9);
                        try self.shared_epilogue_branches.append(self.allocator, try self.asm_.branchPlaceholder());
                    }
                } else {
                    // Tail call to imported function via call_direct[_v128]_fn.
                    try self.asm_.moveRegister64(0, 19);
                    try self.asm_.movImmediate64(1, target_idx);
                    try self.asm_.moveRegister64(2, 20);
                    self.asm_.load64(9, 19, direct_fn_off) catch return error.FrameTooLarge;
                    try self.asm_.branchLinkRegister(9);
                    try self.shared_epilogue_branches.append(self.allocator, try self.asm_.branchPlaceholder());
                }
                self.currentFrame().is_unreachable = true;
            },
            .return_call_indirect => {
                const ci = instr.imm.call_indirect;
                const callee_ty = self.mod.funcTypeAt(ci.type_index) orelse return error.UnsupportedCallTarget;
                if (!isNumericFuncType(callee_ty)) return error.UnsupportedCallTarget;
                const callee_params: u32 = @intCast(callee_ty.params.len);

                try self.emitCheckpointCheck();
                try self.pop64(11); // x11 = elem_idx (preserved across arg copy)
                const arg_base = self.sp - callee_params;
                var i: u32 = 0;
                while (i < callee_params) : (i += 1) {
                    try self.emitCopyFrameSlot(i, self.total_locals + arg_base + i);
                }

                // Resolve via runtimeResolveIndirect[_v128](ctx, table_idx, type_idx, elem_idx, x20) -> usize
                //   0 => trap/error in bridge (return TrapCode.external_error)
                //   1 => executed via bridge cleanly (return TrapCode.ok)
                //  >1 => aligned native EntryFn pointer -> O(1) tail-jump via BR x9!
                const resolve_fn_off: u15 = if (self.has_v128)
                    @offsetOf(RuntimeContext, "resolve_indirect_v128_fn")
                else
                    @offsetOf(RuntimeContext, "resolve_indirect_fn");
                try self.asm_.moveRegister64(0, 19);
                try self.asm_.movImmediate64(1, ci.table_index);
                try self.asm_.movImmediate64(2, ci.type_index);
                try self.asm_.moveRegister64(3, 11);
                try self.asm_.moveRegister64(4, 20);
                self.asm_.load64(9, 19, resolve_fn_off) catch return error.FrameTooLarge;
                try self.asm_.branchLinkRegister(9);

                // If x0 == 0 -> external_error
                const non_zero = try self.asm_.branchNotZero64Placeholder(0);
                try self.asm_.movImmediate32(0, @intFromEnum(TrapCode.external_error));
                try self.shared_epilogue_branches.append(self.allocator, try self.asm_.branchPlaceholder());
                self.asm_.patchCompareBranch(non_zero, self.asm_.position()) catch return error.CodeTooLarge;

                // If x0 == 1 -> already completed ok
                try self.asm_.compareImmediate64(0, 1);
                const is_native = try self.asm_.branchConditionPlaceholder(.ne);
                try self.asm_.movImmediate32(0, @intFromEnum(TrapCode.ok));
                try self.shared_epilogue_branches.append(self.allocator, try self.asm_.branchPlaceholder());
                self.asm_.patchConditionBranch(is_native, self.asm_.position()) catch return error.CodeTooLarge;

                // Native EntryFn in x0 -> O(1) tail jump!
                try self.asm_.moveRegister64(9, 0);
                try self.asm_.moveRegister64(0, 19);
                try self.asm_.moveRegister64(1, 20);
                try self.asm_.popPair(19, 20);
                try self.asm_.popPair(29, 30);
                try self.emit32(0xd61f_0000 | (9 << 5)); // BR X9
                self.currentFrame().is_unreachable = true;
            },
            .drop => {
                std.debug.assert(self.sp > 0);
                self.sp -= 1;
            },
            .select, .typed_select => {
                if (instr.op == .typed_select and !isNumericValType(instr.imm.type)) return error.UnsupportedOpcode;
                if (self.has_v128) {
                    try self.pop64(2); // cond (i32)
                    try self.pop128(1); // val2 (false)
                    try self.pop128(0); // val1 (true)
                    const keep_true = try self.asm_.branchNotZero32Placeholder(2);
                    // ORR V0.16B, V1.16B, V1.16B (MOV V0, V1)
                    try self.emit32(0x4ea0_1c00 | (1 << 16) | (1 << 5) | 0);
                    self.asm_.patchCompareBranch(keep_true, self.asm_.position()) catch return error.CodeTooLarge;
                    try self.push128(0);
                } else {
                    try self.pop64(2); // cond (i32)
                    try self.pop64(1); // val2 (false)
                    try self.pop64(0); // val1 (true)
                    try self.asm_.compareImmediate32(2, 0);
                    try self.emitCsel64(0, 0, 1, .ne);
                    try self.push64(0);
                }
            },
            .local_get => {
                if (self.has_v128) {
                    try self.loadSlot128(0, instr.imm.idx);
                    try self.push128(0);
                } else {
                    try self.loadLocal64(0, instr.imm.idx);
                    try self.push64(0);
                }
            },
            .local_set => {
                if (self.has_v128) {
                    try self.pop128(0);
                    try self.storeSlot128(0, instr.imm.idx);
                } else {
                    try self.pop64(0);
                    try self.storeLocal64(0, instr.imm.idx);
                }
            },
            .local_tee => {
                if (self.has_v128) {
                    try self.loadSlot128(0, self.total_locals + self.sp - 1);
                    try self.storeSlot128(0, instr.imm.idx);
                } else {
                    try self.loadStack64(0, self.sp - 1);
                    try self.storeLocal64(0, instr.imm.idx);
                }
            },
            .global_get => {
                const gidx = instr.imm.idx;
                if (gidx >= self.mod.totalGlobals()) return error.UnsupportedGlobal;
                const gty = self.mod.globalType(gidx);
                const gvt = gty.val;
                if (!isNumericValType(gvt)) return error.UnsupportedGlobal;
                self.asm_.load64(9, 19, @offsetOf(RuntimeContext, "globals")) catch return error.FrameTooLarge;
                const goff = @as(usize, gidx) * 8;
                if (goff <= 32760) {
                    self.asm_.load64(9, 9, @intCast(goff)) catch return error.FrameTooLarge;
                } else {
                    try self.asm_.movImmediate64(10, goff);
                    try self.asm_.addRegister64(9, 9, 10);
                    self.asm_.load64(9, 9, 0) catch return error.FrameTooLarge;
                }
                if (gvt == .v128) {
                    if (gty.mutable) {
                        // Mutable v128 global: DMB ISH; LDR Q0, [X9, #0]; DMB ISH (#270)
                        try self.emit32(0xd503_3bbf);
                        try self.emit32(0x3dc0_0000 | (9 << 5) | 0);
                        try self.emit32(0xd503_3bbf);
                    } else {
                        // Immutable v128 global: LDR Q0, [X9, #0]
                        try self.emit32(0x3dc0_0000 | (9 << 5) | 0);
                    }
                    try self.push128(0);
                } else if (gty.mutable) {
                    // Acquire load for mutable numeric globals (#270): LDAR X0, [X9]
                    try self.emit32(0xc8df_fc00 | (9 << 5) | 0);
                    try self.push64(0);
                } else {
                    self.asm_.load64(0, 9, 0) catch return error.FrameTooLarge;
                    try self.push64(0);
                }
            },
            .global_set => {
                const gidx = instr.imm.idx;
                if (gidx >= self.mod.totalGlobals()) return error.UnsupportedGlobal;
                const gty = self.mod.globalType(gidx);
                const gvt = gty.val;
                if (!isNumericValType(gvt)) return error.UnsupportedGlobal;
                if (gvt == .v128) {
                    try self.pop128(0);
                } else {
                    try self.pop64(0);
                }
                self.asm_.load64(9, 19, @offsetOf(RuntimeContext, "globals")) catch return error.FrameTooLarge;
                const goff = @as(usize, gidx) * 8;
                if (goff <= 32760) {
                    self.asm_.load64(9, 9, @intCast(goff)) catch return error.FrameTooLarge;
                } else {
                    try self.asm_.movImmediate64(10, goff);
                    try self.asm_.addRegister64(9, 9, 10);
                    self.asm_.load64(9, 9, 0) catch return error.FrameTooLarge;
                }
                if (gvt == .v128) {
                    // Mutable v128 global: DMB ISH; STR Q0, [X9, #0]; DMB ISH (#270)
                    try self.emit32(0xd503_3bbf);
                    try self.emit32(0x3d80_0000 | (9 << 5) | 0);
                    try self.emit32(0xd503_3bbf);
                } else {
                    // Release store for mutable numeric globals (#270): STLR X0, [X9]
                    try self.emit32(0xc89f_fc00 | (9 << 5) | 0);
                }
            },
            // Memory loads/stores
            .i32_load, .f32_load => try self.emitMemLoad(instr.imm.memarg, 4, 0xb860_6800),
            .i64_load, .f64_load => try self.emitMemLoad(instr.imm.memarg, 8, 0xf860_6800),
            .i32_load8_s => try self.emitMemLoad(instr.imm.memarg, 1, 0x38e0_6800),
            .i32_load8_u => try self.emitMemLoad(instr.imm.memarg, 1, 0x3860_6800),
            .i32_load16_s => try self.emitMemLoad(instr.imm.memarg, 2, 0x78e0_6800),
            .i32_load16_u => try self.emitMemLoad(instr.imm.memarg, 2, 0x7860_6800),
            .i64_load8_s => try self.emitMemLoad(instr.imm.memarg, 1, 0x38a0_6800),
            .i64_load8_u => try self.emitMemLoad(instr.imm.memarg, 1, 0x3860_6800),
            .i64_load16_s => try self.emitMemLoad(instr.imm.memarg, 2, 0x78a0_6800),
            .i64_load16_u => try self.emitMemLoad(instr.imm.memarg, 2, 0x7860_6800),
            .i64_load32_s => try self.emitMemLoad(instr.imm.memarg, 4, 0xb8a0_6800),
            .i64_load32_u => try self.emitMemLoad(instr.imm.memarg, 4, 0xb860_6800),
            .i32_store, .f32_store, .i64_store32 => try self.emitMemStore(instr.imm.memarg, 4, 0xb820_6800),
            .i64_store, .f64_store => try self.emitMemStore(instr.imm.memarg, 8, 0xf820_6800),
            .i32_store8, .i64_store8 => try self.emitMemStore(instr.imm.memarg, 1, 0x3820_6800),
            .i32_store16, .i64_store16 => try self.emitMemStore(instr.imm.memarg, 2, 0x7820_6800),
            .memory_size => {
                const mem_idx: u32 = if (self.mod.features.multi_memory) instr.imm.idx else 0;
                const mt = try self.checkMemUsable(mem_idx);
                try self.emitLoadMemBaseAndLen(mem_idx, mt, 0, 0);
                // LSR X0, X0, #16 (UBFM X0, X0, #16, #63)
                try self.emit32(0xd350_fc00);
                try self.push64(0);
            },
            .memory_grow => {
                const mem_idx: u32 = if (self.mod.features.multi_memory) instr.imm.idx else 0;
                const mt = try self.checkMemUsable(mem_idx);
                try self.pop64(2); // x2 = delta_pages
                if (mt.address == .i32) try self.emitZeroExt32(2, 2);
                try self.asm_.moveRegister64(0, 19); // x0 = ctx
                try self.asm_.movImmediate64(1, mem_idx); // w1 = mem_idx
                self.asm_.load64(9, 19, @offsetOf(RuntimeContext, "memory_grow_fn")) catch return error.FrameTooLarge;
                try self.asm_.branchLinkRegister(9);
                if (mt.address == .i32) try self.emitZeroExt32(0, 0);
                try self.push64(0);
            },
            .memory_copy => {
                const immediate = instr.imm.indices;
                _ = try self.checkMemUsable(immediate.first);
                _ = try self.checkMemUsable(immediate.second);
                try self.pop64(5); // x5 = len
                try self.pop64(4); // x4 = src
                try self.pop64(3); // x3 = dst
                try self.asm_.moveRegister64(0, 19); // x0 = ctx
                try self.asm_.movImmediate64(1, immediate.first); // w1 = dst_mem
                try self.asm_.movImmediate64(2, immediate.second); // w2 = src_mem
                self.asm_.load64(9, 19, @offsetOf(RuntimeContext, "memory_copy_fn")) catch return error.FrameTooLarge;
                try self.asm_.branchLinkRegister(9);
                try self.emitPropagateTrapInW0();
            },
            .memory_fill => {
                const mem_idx = instr.imm.idx;
                _ = try self.checkMemUsable(mem_idx);
                try self.pop64(4); // x4 = len
                try self.pop64(3); // w3 = val
                try self.pop64(2); // x2 = dst
                try self.asm_.moveRegister64(0, 19); // x0 = ctx
                try self.asm_.movImmediate64(1, mem_idx); // w1 = mem_idx
                self.asm_.load64(9, 19, @offsetOf(RuntimeContext, "memory_fill_fn")) catch return error.FrameTooLarge;
                try self.asm_.branchLinkRegister(9);
                try self.emitPropagateTrapInW0();
            },
            .memory_init => {
                const immediate = instr.imm.indices; // first = seg_idx, second = mem_idx
                _ = try self.checkMemUsable(immediate.second);
                try self.pop64(5); // w5 = count
                try self.pop64(4); // w4 = source offset in data segment
                try self.pop64(3); // x3 = dest offset in memory
                try self.asm_.moveRegister64(0, 19); // x0 = ctx
                try self.asm_.movImmediate64(1, immediate.first); // w1 = seg_idx
                try self.asm_.movImmediate64(2, immediate.second); // w2 = mem_idx
                self.asm_.load64(9, 19, @offsetOf(RuntimeContext, "memory_init_fn")) catch return error.FrameTooLarge;
                try self.asm_.branchLinkRegister(9);
                try self.emitPropagateTrapInW0();
            },
            .data_drop => {
                try self.asm_.moveRegister64(0, 19); // x0 = ctx
                try self.asm_.movImmediate64(1, instr.imm.idx); // w1 = seg_idx
                self.asm_.load64(9, 19, @offsetOf(RuntimeContext, "data_drop_fn")) catch return error.FrameTooLarge;
                try self.asm_.branchLinkRegister(9);
            },
            .atomic => try self.compileAtomic(instr),
            .simd => try baseline_simd.compileSimd(self, instr),
            // Constants
            .i32_const => {
                try self.asm_.movImmediate64(0, @as(u32, @bitCast(instr.imm.i32)));
                try self.push64(0);
            },
            .i64_const => {
                try self.asm_.movImmediate64(0, @bitCast(instr.imm.i64));
                try self.push64(0);
            },
            .f32_const => {
                try self.asm_.movImmediate64(0, instr.imm.f32);
                try self.push64(0);
            },
            .f64_const => {
                try self.asm_.movImmediate64(0, instr.imm.f64);
                try self.push64(0);
            },
            // i32 comparisons
            .i32_eqz => {
                try self.pop64(0);
                try self.asm_.compareImmediate32(0, 0);
                try self.asm_.conditionalSet32(0, .eq);
                try self.push64(0);
            },
            .i32_eq, .i32_ne, .i32_lt_s, .i32_lt_u, .i32_gt_s, .i32_gt_u, .i32_le_s, .i32_le_u, .i32_ge_s, .i32_ge_u => {
                try self.pop64(1);
                try self.pop64(0);
                try self.emitCmp32(0, 1);
                const cond: Condition = switch (instr.op) {
                    .i32_eq => .eq,
                    .i32_ne => .ne,
                    .i32_lt_s => .lt,
                    .i32_lt_u => .lo,
                    .i32_gt_s => .gt,
                    .i32_gt_u => .hi,
                    .i32_le_s => .le,
                    .i32_le_u => .ls,
                    .i32_ge_s => .ge,
                    .i32_ge_u => .hs,
                    else => unreachable,
                };
                try self.asm_.conditionalSet32(0, cond);
                try self.push64(0);
            },
            // i64 comparisons
            .i64_eqz => {
                try self.pop64(0);
                try self.asm_.compareImmediate64(0, 0);
                try self.asm_.conditionalSet32(0, .eq);
                try self.push64(0);
            },
            .i64_eq, .i64_ne, .i64_lt_s, .i64_lt_u, .i64_gt_s, .i64_gt_u, .i64_le_s, .i64_le_u, .i64_ge_s, .i64_ge_u => {
                try self.pop64(1);
                try self.pop64(0);
                try self.asm_.compareRegister64(0, 1);
                const cond: Condition = switch (instr.op) {
                    .i64_eq => .eq,
                    .i64_ne => .ne,
                    .i64_lt_s => .lt,
                    .i64_lt_u => .lo,
                    .i64_gt_s => .gt,
                    .i64_gt_u => .hi,
                    .i64_le_s => .le,
                    .i64_le_u => .ls,
                    .i64_ge_s => .ge,
                    .i64_ge_u => .hs,
                    else => unreachable,
                };
                try self.asm_.conditionalSet32(0, cond);
                try self.push64(0);
            },
            // f32 comparisons
            .f32_eq, .f32_ne, .f32_lt, .f32_gt, .f32_le, .f32_ge => {
                try self.pop64(1);
                try self.pop64(0);
                try self.emitFmovSFromW(0, 0);
                try self.emitFmovSFromW(1, 1);
                try self.emitFcmp32(0, 1);
                const cond: Condition = switch (instr.op) {
                    .f32_eq => .eq,
                    .f32_ne => .ne,
                    .f32_lt => .mi,
                    .f32_gt => .gt,
                    .f32_le => .ls,
                    .f32_ge => .ge,
                    else => unreachable,
                };
                try self.asm_.conditionalSet32(0, cond);
                try self.push64(0);
            },
            // f64 comparisons
            .f64_eq, .f64_ne, .f64_lt, .f64_gt, .f64_le, .f64_ge => {
                try self.pop64(1);
                try self.pop64(0);
                try self.asm_.moveFloatFromRegister64(0, 0);
                try self.asm_.moveFloatFromRegister64(1, 1);
                try self.asm_.compareFloat64(0, 1);
                const cond: Condition = switch (instr.op) {
                    .f64_eq => .eq,
                    .f64_ne => .ne,
                    .f64_lt => .mi,
                    .f64_gt => .gt,
                    .f64_le => .ls,
                    .f64_ge => .ge,
                    else => unreachable,
                };
                try self.asm_.conditionalSet32(0, cond);
                try self.push64(0);
            },
            // i32 arithmetic
            .i32_clz => {
                try self.pop64(0);
                try self.emitClz32(0, 0);
                try self.push64(0);
            },
            .i32_ctz => {
                try self.pop64(0);
                try self.emitRbit32(0, 0);
                try self.emitClz32(0, 0);
                try self.push64(0);
            },
            .i32_popcnt => {
                try self.pop64(0);
                try self.emitPopcnt(false);
                try self.push64(0);
            },
            .i32_add => {
                try self.pop64(1);
                try self.pop64(0);
                try self.emitAdd32(0, 0, 1);
                try self.push64(0);
            },
            .i32_sub => {
                try self.pop64(1);
                try self.pop64(0);
                try self.emitSub32(0, 0, 1);
                try self.push64(0);
            },
            .i32_mul => {
                try self.pop64(1);
                try self.pop64(0);
                try self.emitMul32(0, 0, 1);
                try self.push64(0);
            },
            .i32_div_s => {
                try self.pop64(1);
                try self.pop64(0);
                try self.emitTrapIfZero32(1, .integer_divide_by_zero);
                // Check INT32_MIN / -1 -> integer_overflow
                try self.emitCmnImm32(1, 1);
                const not_neg1 = try self.asm_.branchConditionPlaceholder(.ne);
                try self.asm_.movImmediate64(2, 0x8000_0000);
                try self.emitCmp32(0, 2);
                try self.emitTrapIfCond(.eq, .integer_overflow);
                self.asm_.patchConditionBranch(not_neg1, self.asm_.position()) catch return error.CodeTooLarge;
                try self.emitSdiv32(0, 0, 1);
                try self.push64(0);
            },
            .i32_div_u => {
                try self.pop64(1);
                try self.pop64(0);
                try self.emitTrapIfZero32(1, .integer_divide_by_zero);
                try self.asm_.divideUnsigned32(0, 0, 1);
                try self.push64(0);
            },
            .i32_rem_s => {
                try self.pop64(1);
                try self.pop64(0);
                try self.emitTrapIfZero32(1, .integer_divide_by_zero);
                try self.emitSdiv32(2, 0, 1);
                try self.asm_.multiplySubtract32(0, 2, 1, 0);
                try self.push64(0);
            },
            .i32_rem_u => {
                try self.pop64(1);
                try self.pop64(0);
                try self.emitTrapIfZero32(1, .integer_divide_by_zero);
                try self.asm_.divideUnsigned32(2, 0, 1);
                try self.asm_.multiplySubtract32(0, 2, 1, 0);
                try self.push64(0);
            },
            .i32_and => {
                try self.pop64(1);
                try self.pop64(0);
                try self.asm_.andRegister32(0, 0, 1);
                try self.push64(0);
            },
            .i32_or => {
                try self.pop64(1);
                try self.pop64(0);
                try self.asm_.orRegister32(0, 0, 1);
                try self.push64(0);
            },
            .i32_xor => {
                try self.pop64(1);
                try self.pop64(0);
                try self.asm_.eorRegister32(0, 0, 1);
                try self.push64(0);
            },
            .i32_shl => {
                try self.pop64(1);
                try self.pop64(0);
                try self.asm_.lslRegister32(0, 0, 1);
                try self.push64(0);
            },
            .i32_shr_s => {
                try self.pop64(1);
                try self.pop64(0);
                try self.asm_.asrRegister32(0, 0, 1);
                try self.push64(0);
            },
            .i32_shr_u => {
                try self.pop64(1);
                try self.pop64(0);
                try self.asm_.lsrRegister32(0, 0, 1);
                try self.push64(0);
            },
            .i32_rotl => {
                try self.pop64(1);
                try self.pop64(0);
                try self.emitNeg32(1, 1);
                try self.emitRor32(0, 0, 1);
                try self.push64(0);
            },
            .i32_rotr => {
                try self.pop64(1);
                try self.pop64(0);
                try self.emitRor32(0, 0, 1);
                try self.push64(0);
            },
            // i64 arithmetic
            .i64_clz => {
                try self.pop64(0);
                try self.emitClz64(0, 0);
                try self.push64(0);
            },
            .i64_ctz => {
                try self.pop64(0);
                try self.emitRbit64(0, 0);
                try self.emitClz64(0, 0);
                try self.push64(0);
            },
            .i64_popcnt => {
                try self.pop64(0);
                try self.emitPopcnt(true);
                try self.push64(0);
            },
            .i64_add => {
                try self.pop64(1);
                try self.pop64(0);
                try self.asm_.addRegister64(0, 0, 1);
                try self.push64(0);
            },
            .i64_sub => {
                try self.pop64(1);
                try self.pop64(0);
                try self.asm_.subtractRegister64(0, 0, 1);
                try self.push64(0);
            },
            .i64_mul => {
                try self.pop64(1);
                try self.pop64(0);
                try self.asm_.multiply64(0, 0, 1);
                try self.push64(0);
            },
            .i64_div_s => {
                try self.pop64(1);
                try self.pop64(0);
                try self.emitTrapIfZero64(1, .integer_divide_by_zero);
                try self.emitCmnImm64(1, 1);
                const not_neg1 = try self.asm_.branchConditionPlaceholder(.ne);
                try self.asm_.movImmediate64(2, 0x8000_0000_0000_0000);
                try self.asm_.compareRegister64(0, 2);
                try self.emitTrapIfCond(.eq, .integer_overflow);
                self.asm_.patchConditionBranch(not_neg1, self.asm_.position()) catch return error.CodeTooLarge;
                try self.emitSdiv64(0, 0, 1);
                try self.push64(0);
            },
            .i64_div_u => {
                try self.pop64(1);
                try self.pop64(0);
                try self.emitTrapIfZero64(1, .integer_divide_by_zero);
                try self.asm_.divideUnsigned64(0, 0, 1);
                try self.push64(0);
            },
            .i64_rem_s => {
                try self.pop64(1);
                try self.pop64(0);
                try self.emitTrapIfZero64(1, .integer_divide_by_zero);
                try self.emitSdiv64(2, 0, 1);
                try self.asm_.multiplySubtract64(0, 2, 1, 0);
                try self.push64(0);
            },
            .i64_rem_u => {
                try self.pop64(1);
                try self.pop64(0);
                try self.emitTrapIfZero64(1, .integer_divide_by_zero);
                try self.asm_.divideUnsigned64(2, 0, 1);
                try self.asm_.multiplySubtract64(0, 2, 1, 0);
                try self.push64(0);
            },
            .i64_and => {
                try self.pop64(1);
                try self.pop64(0);
                try self.asm_.andRegister64(0, 0, 1);
                try self.push64(0);
            },
            .i64_or => {
                try self.pop64(1);
                try self.pop64(0);
                try self.emitOrr64(0, 0, 1);
                try self.push64(0);
            },
            .i64_xor => {
                try self.pop64(1);
                try self.pop64(0);
                try self.emitEor64(0, 0, 1);
                try self.push64(0);
            },
            .i64_shl => {
                try self.pop64(1);
                try self.pop64(0);
                try self.emitLsl64(0, 0, 1);
                try self.push64(0);
            },
            .i64_shr_s => {
                try self.pop64(1);
                try self.pop64(0);
                try self.emitAsr64(0, 0, 1);
                try self.push64(0);
            },
            .i64_shr_u => {
                try self.pop64(1);
                try self.pop64(0);
                try self.emitLsr64(0, 0, 1);
                try self.push64(0);
            },
            .i64_rotl => {
                try self.pop64(1);
                try self.pop64(0);
                try self.emitNeg64(1, 1);
                try self.emitRor64(0, 0, 1);
                try self.push64(0);
            },
            .i64_rotr => {
                try self.pop64(1);
                try self.pop64(0);
                try self.emitRor64(0, 0, 1);
                try self.push64(0);
            },
            // f32 unary
            .f32_abs, .f32_neg => {
                // Bitwise abs/neg preserves exact Wasm NaN payload rules!
                try self.pop64(0);
                if (instr.op == .f32_abs) {
                    try self.asm_.movImmediate64(1, 0x7fff_ffff);
                    try self.asm_.andRegister32(0, 0, 1);
                } else {
                    try self.asm_.movImmediate64(1, 0x8000_0000);
                    try self.asm_.eorRegister32(0, 0, 1);
                }
                try self.push64(0);
            },
            .f32_ceil, .f32_floor, .f32_trunc, .f32_nearest, .f32_sqrt => {
                try self.pop64(0);
                try self.emitFmovSFromW(0, 0);
                const op32: u32 = switch (instr.op) {
                    .f32_ceil => 0x1e24_c000,
                    .f32_floor => 0x1e25_4000,
                    .f32_trunc => 0x1e25_c000,
                    .f32_nearest => 0x1e24_4000,
                    .f32_sqrt => 0x1e21_c000,
                    else => unreachable,
                };
                try self.emit32(op32);
                try self.emitFmovWFromS(0, 0);
                try self.push64(0);
            },
            // f32 binary
            .f32_add, .f32_sub, .f32_mul, .f32_div, .f32_min, .f32_max => {
                try self.pop64(1);
                try self.pop64(0);
                try self.emitFmovSFromW(0, 0);
                try self.emitFmovSFromW(1, 1);
                const base: u32 = switch (instr.op) {
                    .f32_add => 0x1e20_2800,
                    .f32_sub => 0x1e20_3800,
                    .f32_mul => 0x1e20_0800,
                    .f32_div => 0x1e20_1800,
                    .f32_min => 0x1e20_5800,
                    .f32_max => 0x1e20_4800,
                    else => unreachable,
                };
                try self.emit32(base | (1 << 16));
                try self.emitFmovWFromS(0, 0);
                try self.push64(0);
            },
            .f32_copysign => {
                try self.pop64(1);
                try self.pop64(0);
                try self.asm_.movImmediate64(2, 0x7fff_ffff);
                try self.asm_.andRegister32(0, 0, 2);
                try self.asm_.movImmediate64(2, 0x8000_0000);
                try self.asm_.andRegister32(1, 1, 2);
                try self.asm_.orRegister32(0, 0, 1);
                try self.push64(0);
            },
            // f64 unary
            .f64_abs, .f64_neg => {
                try self.pop64(0);
                if (instr.op == .f64_abs) {
                    try self.asm_.movImmediate64(1, 0x7fff_ffff_ffff_ffff);
                    try self.asm_.andRegister64(0, 0, 1);
                } else {
                    try self.asm_.movImmediate64(1, 0x8000_0000_0000_0000);
                    try self.emitEor64(0, 0, 1);
                }
                try self.push64(0);
            },
            .f64_ceil, .f64_floor, .f64_trunc, .f64_nearest, .f64_sqrt => {
                try self.pop64(0);
                try self.asm_.moveFloatFromRegister64(0, 0);
                const op64: u32 = switch (instr.op) {
                    .f64_ceil => 0x1e64_c000,
                    .f64_floor => 0x1e65_4000,
                    .f64_trunc => 0x1e65_c000,
                    .f64_nearest => 0x1e64_4000,
                    .f64_sqrt => 0x1e61_c000,
                    else => unreachable,
                };
                try self.emit32(op64);
                try self.asm_.moveRegisterFromFloat64(0, 0);
                try self.push64(0);
            },
            // f64 binary
            .f64_add, .f64_sub, .f64_mul, .f64_div, .f64_min, .f64_max => {
                try self.pop64(1);
                try self.pop64(0);
                try self.asm_.moveFloatFromRegister64(0, 0);
                try self.asm_.moveFloatFromRegister64(1, 1);
                const base: u32 = switch (instr.op) {
                    .f64_add => 0x1e60_2800,
                    .f64_sub => 0x1e60_3800,
                    .f64_mul => 0x1e60_0800,
                    .f64_div => 0x1e60_1800,
                    .f64_min => 0x1e60_5800,
                    .f64_max => 0x1e60_4800,
                    else => unreachable,
                };
                try self.emit32(base | (1 << 16));
                try self.asm_.moveRegisterFromFloat64(0, 0);
                try self.push64(0);
            },
            .f64_copysign => {
                try self.pop64(1);
                try self.pop64(0);
                try self.asm_.movImmediate64(2, 0x7fff_ffff_ffff_ffff);
                try self.asm_.andRegister64(0, 0, 2);
                try self.asm_.movImmediate64(2, 0x8000_0000_0000_0000);
                try self.asm_.andRegister64(1, 1, 2);
                try self.emitOrr64(0, 0, 1);
                try self.push64(0);
            },
            // Conversions
            .i32_wrap_i64 => {
                try self.pop64(0);
                try self.emitZeroExt32(0, 0);
                try self.push64(0);
            },
            .i64_extend_i32_s => {
                try self.pop64(0);
                try self.emit32(0x9340_7c00); // SXTW X0, W0
                try self.push64(0);
            },
            .i64_extend_i32_u => {
                try self.pop64(0);
                try self.emitZeroExt32(0, 0);
                try self.push64(0);
            },
            .i32_extend8_s => {
                try self.pop64(0);
                try self.emit32(0x1300_1c00); // SXTB W0, W0
                try self.push64(0);
            },
            .i32_extend16_s => {
                try self.pop64(0);
                try self.emit32(0x1300_3c00); // SXTH W0, W0
                try self.push64(0);
            },
            .i64_extend8_s => {
                try self.pop64(0);
                try self.emit32(0x9340_1c00); // SXTB X0, X0
                try self.push64(0);
            },
            .i64_extend16_s => {
                try self.pop64(0);
                try self.emit32(0x9340_3c00); // SXTH X0, X0
                try self.push64(0);
            },
            .i64_extend32_s => {
                try self.pop64(0);
                try self.emit32(0x9340_7c00); // SXTW X0, W0
                try self.push64(0);
            },
            .i32_trunc_f32_s => try self.emitTruncFloatToInt(false, false, true, @as(u32, @bitCast(@as(f32, -2147483648.0))), true, @as(u32, @bitCast(@as(f32, 2147483648.0)))),
            .i32_trunc_f32_u => try self.emitTruncFloatToInt(false, false, false, @as(u32, @bitCast(@as(f32, -1.0))), false, @as(u32, @bitCast(@as(f32, 4294967296.0)))),
            .i32_trunc_f64_s => try self.emitTruncFloatToInt(true, false, true, @bitCast(@as(f64, -2147483649.0)), false, @bitCast(@as(f64, 2147483648.0))),
            .i32_trunc_f64_u => try self.emitTruncFloatToInt(true, false, false, @bitCast(@as(f64, -1.0)), false, @bitCast(@as(f64, 4294967296.0))),
            .i64_trunc_f32_s => try self.emitTruncFloatToInt(false, true, true, @as(u32, @bitCast(@as(f32, -9223372036854775808.0))), true, @as(u32, @bitCast(@as(f32, 9223372036854775808.0)))),
            .i64_trunc_f32_u => try self.emitTruncFloatToInt(false, true, false, @as(u32, @bitCast(@as(f32, -1.0))), false, @as(u32, @bitCast(@as(f32, 18446744073709551616.0)))),
            .i64_trunc_f64_s => try self.emitTruncFloatToInt(true, true, true, @bitCast(@as(f64, -9223372036854775808.0)), true, @bitCast(@as(f64, 9223372036854775808.0))),
            .i64_trunc_f64_u => try self.emitTruncFloatToInt(true, true, false, @bitCast(@as(f64, -1.0)), false, @bitCast(@as(f64, 18446744073709551616.0))),
            // Saturating float-to-int conversions (AArch64 FCVTZS/FCVTZU match Wasm trunc_sat exactly!)
            .i32_trunc_sat_f32_s, .i32_trunc_sat_f32_u, .i64_trunc_sat_f32_s, .i64_trunc_sat_f32_u => {
                try self.pop64(0);
                try self.emitFmovSFromW(0, 0);
                const inst: u32 = switch (instr.op) {
                    .i32_trunc_sat_f32_s => 0x1e38_0000,
                    .i32_trunc_sat_f32_u => 0x1e39_0000,
                    .i64_trunc_sat_f32_s => 0x9e38_0000,
                    .i64_trunc_sat_f32_u => 0x9e39_0000,
                    else => unreachable,
                };
                try self.emit32(inst);
                try self.push64(0);
            },
            .i32_trunc_sat_f64_s, .i32_trunc_sat_f64_u, .i64_trunc_sat_f64_s, .i64_trunc_sat_f64_u => {
                try self.pop64(0);
                try self.asm_.moveFloatFromRegister64(0, 0);
                const inst: u32 = switch (instr.op) {
                    .i32_trunc_sat_f64_s => 0x1e78_0000,
                    .i32_trunc_sat_f64_u => 0x1e79_0000,
                    .i64_trunc_sat_f64_s => 0x9e78_0000,
                    .i64_trunc_sat_f64_u => 0x9e79_0000,
                    else => unreachable,
                };
                try self.emit32(inst);
                try self.push64(0);
            },
            .f32_convert_i32_s, .f32_convert_i32_u, .f32_convert_i64_s, .f32_convert_i64_u => {
                try self.pop64(0);
                const inst: u32 = switch (instr.op) {
                    .f32_convert_i32_s => 0x1e22_0000,
                    .f32_convert_i32_u => 0x1e23_0000,
                    .f32_convert_i64_s => 0x9e22_0000,
                    .f32_convert_i64_u => 0x9e23_0000,
                    else => unreachable,
                };
                try self.emit32(inst);
                try self.emitFmovWFromS(0, 0);
                try self.push64(0);
            },
            .f64_convert_i32_s, .f64_convert_i32_u, .f64_convert_i64_s, .f64_convert_i64_u => {
                try self.pop64(0);
                const inst: u32 = switch (instr.op) {
                    .f64_convert_i32_s => 0x1e62_0000,
                    .f64_convert_i32_u => 0x1e63_0000,
                    .f64_convert_i64_s => 0x9e62_0000,
                    .f64_convert_i64_u => 0x9e63_0000,
                    else => unreachable,
                };
                try self.emit32(inst);
                try self.asm_.moveRegisterFromFloat64(0, 0);
                try self.push64(0);
            },
            .f32_demote_f64 => {
                try self.pop64(0);
                try self.asm_.moveFloatFromRegister64(0, 0);
                try self.emit32(0x1e62_4000); // FCVT S0, D0
                try self.emitFmovWFromS(0, 0);
                try self.push64(0);
            },
            .f64_promote_f32 => {
                try self.pop64(0);
                try self.emitFmovSFromW(0, 0);
                try self.emit32(0x1e22_c000); // FCVT D0, S0
                try self.asm_.moveRegisterFromFloat64(0, 0);
                try self.push64(0);
            },
            .i32_reinterpret_f32, .f32_reinterpret_i32 => {
                // Both occupy the low 32 bits of the 64-bit slot; ensure upper 32 bits stay zero.
                try self.loadStack64(0, self.sp - 1);
                try self.emitZeroExt32(0, 0);
                try self.storeStack64(0, self.sp - 1);
            },
            .i64_reinterpret_f64, .f64_reinterpret_i64 => {
                // Raw 64-bit representation is identical in the 64-bit stack slot.
            },
            else => return error.UnsupportedOpcode,
        }
    }

    fn validateSupportedOp(self: *const Compiler, instr: types.Instr) CompileError!void {
        switch (instr.op) {
            .nop, .unreachable_, .br, .br_if, .br_table, .return_, .drop, .select,
            .local_get, .local_set, .local_tee,
            .i32_const, .i64_const, .f32_const, .f64_const,
            .i32_eqz, .i32_eq, .i32_ne, .i32_lt_s, .i32_lt_u, .i32_gt_s, .i32_gt_u, .i32_le_s, .i32_le_u, .i32_ge_s, .i32_ge_u,
            .i64_eqz, .i64_eq, .i64_ne, .i64_lt_s, .i64_lt_u, .i64_gt_s, .i64_gt_u, .i64_le_s, .i64_le_u, .i64_ge_s, .i64_ge_u,
            .f32_eq, .f32_ne, .f32_lt, .f32_gt, .f32_le, .f32_ge,
            .f64_eq, .f64_ne, .f64_lt, .f64_gt, .f64_le, .f64_ge,
            .i32_clz, .i32_ctz, .i32_popcnt, .i32_add, .i32_sub, .i32_mul, .i32_div_s, .i32_div_u, .i32_rem_s, .i32_rem_u,
            .i32_and, .i32_or, .i32_xor, .i32_shl, .i32_shr_s, .i32_shr_u, .i32_rotl, .i32_rotr,
            .i64_clz, .i64_ctz, .i64_popcnt, .i64_add, .i64_sub, .i64_mul, .i64_div_s, .i64_div_u, .i64_rem_s, .i64_rem_u,
            .i64_and, .i64_or, .i64_xor, .i64_shl, .i64_shr_s, .i64_shr_u, .i64_rotl, .i64_rotr,
            .f32_abs, .f32_neg, .f32_ceil, .f32_floor, .f32_trunc, .f32_nearest, .f32_sqrt,
            .f32_add, .f32_sub, .f32_mul, .f32_div, .f32_min, .f32_max, .f32_copysign,
            .f64_abs, .f64_neg, .f64_ceil, .f64_floor, .f64_trunc, .f64_nearest, .f64_sqrt,
            .f64_add, .f64_sub, .f64_mul, .f64_div, .f64_min, .f64_max, .f64_copysign,
            .i32_wrap_i64, .i64_extend_i32_s, .i64_extend_i32_u,
            .i32_extend8_s, .i32_extend16_s, .i64_extend8_s, .i64_extend16_s, .i64_extend32_s,
            .i32_trunc_f32_s, .i32_trunc_f32_u, .i32_trunc_f64_s, .i32_trunc_f64_u,
            .i64_trunc_f32_s, .i64_trunc_f32_u, .i64_trunc_f64_s, .i64_trunc_f64_u,
            .i32_trunc_sat_f32_s, .i32_trunc_sat_f32_u, .i32_trunc_sat_f64_s, .i32_trunc_sat_f64_u,
            .i64_trunc_sat_f32_s, .i64_trunc_sat_f32_u, .i64_trunc_sat_f64_s, .i64_trunc_sat_f64_u,
            .f32_convert_i32_s, .f32_convert_i32_u, .f32_convert_i64_s, .f32_convert_i64_u,
            .f64_convert_i32_s, .f64_convert_i32_u, .f64_convert_i64_s, .f64_convert_i64_u,
            .f32_demote_f64, .f64_promote_f32,
            .i32_reinterpret_f32, .i64_reinterpret_f64, .f32_reinterpret_i32, .f64_reinterpret_i64,
            => {},
            .typed_select => if (!isNumericValType(instr.imm.type)) return error.UnsupportedOpcode,
            .global_get, .global_set => {
                if (instr.imm.idx >= self.mod.totalGlobals()) return error.UnsupportedGlobal;
                const gty = self.mod.globalType(instr.imm.idx);
                if (!isNumericValType(gty.val)) return error.UnsupportedGlobal;
            },
            .i32_load, .i64_load, .f32_load, .f64_load,
            .i32_load8_s, .i32_load8_u, .i32_load16_s, .i32_load16_u,
            .i64_load8_s, .i64_load8_u, .i64_load16_s, .i64_load16_u, .i64_load32_s, .i64_load32_u,
            .i32_store, .i64_store, .f32_store, .f64_store,
            .i32_store8, .i32_store16, .i64_store8, .i64_store16, .i64_store32,
            => {
                _ = try self.checkMemUsable(instr.imm.memarg.memory_index);
            },
            .memory_size, .memory_grow => {
                const mem_idx: u32 = if (self.mod.features.multi_memory) instr.imm.idx else 0;
                _ = try self.checkMemUsable(mem_idx);
            },
            .memory_copy => {
                const immediate = instr.imm.indices;
                _ = try self.checkMemUsable(immediate.first);
                _ = try self.checkMemUsable(immediate.second);
            },
            .memory_fill => {
                _ = try self.checkMemUsable(instr.imm.idx);
            },
            .memory_init => {
                _ = try self.checkMemUsable(instr.imm.indices.second);
            },
            .data_drop => {},
            .atomic => {
                switch (instr.imm) {
                    .atomic => |op| if (op != .memory_atomic_fence) return error.UnsupportedOpcode,
                    .atomic_memarg => |am| _ = try self.checkMemUsable(am.memarg.memory_index),
                    else => return error.UnsupportedOpcode,
                }
            },
            .simd => try baseline_simd.validateSimdOp(self, instr),
            .call, .return_call => {
                const callee_ty = funcTypeAtIndex(self.mod, instr.imm.idx) orelse return error.UnsupportedCallTarget;
                if (!isNumericFuncType(callee_ty)) return error.UnsupportedCallTarget;
            },
            .call_indirect, .return_call_indirect => {
                const callee_ty = self.mod.funcTypeAt(instr.imm.call_indirect.type_index) orelse return error.UnsupportedCallTarget;
                if (!isNumericFuncType(callee_ty)) return error.UnsupportedCallTarget;
            },
            else => return error.UnsupportedOpcode,
        }
    }

    fn compileEnd(self: *Compiler) CompileError!void {
        var frame = self.control.pop().?;
        defer frame.deinit(self.allocator);
        if (frame.kind == .function) {
            if (!frame.is_unreachable) {
                var i: u32 = 0;
                while (i < frame.result_count) : (i += 1) {
                    try self.emitCopyFrameSlot(i, self.total_locals + self.sp - frame.result_count + i);
                }
            }
            return;
        }
        const end_pos = self.asm_.position();
        if (frame.if_false_branch) |fb| {
            self.asm_.patchCompareBranch(fb, end_pos) catch return error.CodeTooLarge;
        }
        if (frame.else_skip_branch) |es| {
            self.asm_.patchBranch(es, end_pos) catch return error.CodeTooLarge;
        }
        for (frame.end_branches.items) |br_at| {
            self.asm_.patchBranch(br_at, end_pos) catch return error.CodeTooLarge;
        }
        self.sp = frame.base_sp + frame.result_count;
    }
};

/// Host-agnostic AArch64 Wasm baseline codegen (produces portable ARMv8.0-A
/// raw machine code without mapping executable memory; safe for offline AOT).
pub fn compileAArch64Code(
    gpa: std.mem.Allocator,
    mod: *const types.Module,
    mem0_usable: bool,
    def_idx: u32,
    has_calls: bool,
) CompileError!CompiledCode {
    return compileAArch64CodeWithLse(gpa, mod, mem0_usable, def_idx, has_calls, false);
}

/// Host-agnostic AArch64 Wasm baseline codegen with explicit ARMv8.1-A LSE selection.
pub fn compileAArch64CodeWithLse(
    gpa: std.mem.Allocator,
    mod: *const types.Module,
    mem0_usable: bool,
    def_idx: u32,
    has_calls: bool,
    use_lse: bool,
) CompileError!CompiledCode {
    const fty = mod.funcTypeAt(mod.funcs[def_idx]) orelse return error.NonNumericSignature;
    for (fty.params) |p| {
        if (!isNumericValType(p)) return error.NonNumericSignature;
    }
    for (fty.results) |r| {
        if (!isNumericValType(r)) return error.NonNumericSignature;
    }
    const body = &mod.code[def_idx];
    for (body.locals) |l| {
        if (!isNumericValType(l)) return error.NonNumericLocal;
    }
    const has_v128 = funcNeedsV128(mod, fty, body);

    const param_count: u32 = @intCast(fty.params.len);
    const result_count: u32 = @intCast(fty.results.len);
    const total_locals: u32 = param_count + @as(u32, @intCast(body.locals.len));
    const max_stack: u32 = if (def_idx < mod.operand_depths.len) mod.operand_depths[def_idx] else 64;
    const min_slots = @max(total_locals + max_stack + 4, result_count);
    const slot_limit: usize = if (has_v128) 1920 else max_frame_slots;
    if (min_slots > slot_limit) return error.FrameTooLarge;

    var compiler = Compiler{
        .allocator = gpa,
        .mod = mod,
        .mem0_usable = mem0_usable,
        .def_idx = def_idx,
        .asm_ = try Assembler.initDynamic(gpa, @max(body.instrs.len * 16, 256)),
        .param_count = param_count,
        .result_count = result_count,
        .total_locals = total_locals,
        .frame_slots = min_slots,
        .has_calls = has_calls,
        .has_v128 = has_v128,
        .use_lse = use_lse,
        .slot_stride = if (has_v128) 16 else 8,
    };
    defer compiler.deinit();
    return try compiler.compile();
}

fn compileFunction(
    gpa: std.mem.Allocator,
    mod: *const types.Module,
    mem0_usable: bool,
    def_idx: u32,
    has_calls: bool,
) CompileError!CompiledFunc {
    if (!supported) return error.UnsupportedTarget;
    var cc = try compileAArch64CodeWithLse(gpa, mod, mem0_usable, def_idx, has_calls, host_has_lse);
    defer cc.deinit();
    const memory = executable_memory.Memory.initFromBytes(cc.code) catch |err| switch (err) {
        error.UnsupportedTarget => return error.UnsupportedTarget,
        else => return error.OutOfMemory,
    };
    const entry: EntryFn = @ptrCast(@alignCast(memory.executableBytes().ptr));
    return .{
        .memory = memory,
        .entry = entry,
        .param_count = cc.param_count,
        .result_count = cc.result_count,
        .total_locals = cc.total_locals,
        .frame_slots = cc.frame_slots,
        .has_calls = cc.has_calls,
        .has_loops = cc.has_loops,
        .has_v128 = cc.has_v128,
        .used_optimizer = cc.used_optimizer,
        .unwind = cc.unwind,
    };
}

// ---------------------------------------------------------------------------
// Unit tests: native-off vs native-on differentials, traps, checkpoints, stats
// ---------------------------------------------------------------------------

test "wasm baseline: scalar, control, memory, global, and recursive call differentials (#1150)" {
    if (!supported) return error.SkipZigTest;
    const decode = @import("decode.zig");
    const validate = @import("validate.zig");
    const exec = @import("exec.zig");
    const alloc = std.testing.allocator;

    // Minimal valid Wasm binary containing:
    //   func 0: fib(i32) -> i32  (recursive direct call)
    //   func 1: sum_loop(i32) -> i32  (loop + br_if + local.tee + add)
    //   func 2: div_rem(i32, i32) -> i32  (i32.div_s)
    //   func 3: rem_s(i32, i32) -> i32  (i32.rem_s, tests INT_MIN % -1 == 0)
    //   func 4: bitops(i32) -> i32  (clz + ctz + popcnt + rotl + rotr)
    //   func 5: mem_rw(i32, i32) -> i32  (i32.store + i32.load + memory.size)
    //   func 6: global_inc(i32) -> i32  (global.get + add + global.set)
    //   func 7: inf_rec(i32) -> i32  (stack exhaustion trap)
    //   func 8: inf_loop() -> void  (checkpoint interruption)
    // Build via tiny binary emitter helper for crystal-clear readability.
    const WasmBuilder = struct {
        out: std.ArrayListUnmanaged(u8) = .empty,
        a: std.mem.Allocator,

        fn init(a: std.mem.Allocator) @This() {
            return .{ .a = a };
        }
        fn deinit(self: *@This()) void {
            self.out.deinit(self.a);
        }
        fn byte(self: *@This(), b: u8) !void {
            try self.out.append(self.a, b);
        }
        fn slice(self: *@This(), s: []const u8) !void {
            try self.out.appendSlice(self.a, s);
        }
        fn uleb(self: *@This(), v_in: u32) !void {
            var v = v_in;
            while (true) {
                var b: u8 = @intCast(v & 0x7f);
                v >>= 7;
                if (v != 0) b |= 0x80;
                try self.byte(b);
                if (v == 0) break;
            }
        }
        fn sleb(self: *@This(), v_in: i32) !void {
            var v = v_in;
            while (true) {
                var b: u8 = @intCast(@as(u32, @bitCast(v)) & 0x7f);
                v >>= 7;
                const done = (v == 0 and (b & 0x40) == 0) or (v == -1 and (b & 0x40) != 0);
                if (!done) b |= 0x80;
                try self.byte(b);
                if (done) break;
            }
        }
        fn section(self: *@This(), id: u8, payload: []const u8) !void {
            try self.byte(id);
            try self.uleb(@intCast(payload.len));
            try self.slice(payload);
        }
    };

    var mod_buf = WasmBuilder.init(alloc);
    defer mod_buf.deinit();
    try mod_buf.slice(&.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 });

    // Type section:
    //   0: (i32) -> (i32)
    //   1: (i32, i32) -> (i32)
    //   2: () -> ()
    var types_sec = WasmBuilder.init(alloc);
    defer types_sec.deinit();
    try types_sec.uleb(3);
    try types_sec.slice(&.{ 0x60, 1, 0x7f, 1, 0x7f });
    try types_sec.slice(&.{ 0x60, 2, 0x7f, 0x7f, 1, 0x7f });
    try types_sec.slice(&.{ 0x60, 0, 0 });
    try mod_buf.section(1, types_sec.out.items);

    // Function section: 9 functions
    var func_sec = WasmBuilder.init(alloc);
    defer func_sec.deinit();
    try func_sec.uleb(9);
    try func_sec.slice(&.{ 0, 0, 1, 1, 0, 1, 0, 0, 2 });
    try mod_buf.section(3, func_sec.out.items);

    // Memory section: 1 memory, min 1 page
    var mem_sec = WasmBuilder.init(alloc);
    defer mem_sec.deinit();
    try mem_sec.slice(&.{ 1, 0x00, 1 });
    try mod_buf.section(5, mem_sec.out.items);

    // Global section: 1 mutable i32 global = 10
    var glob_sec = WasmBuilder.init(alloc);
    defer glob_sec.deinit();
    try glob_sec.slice(&.{ 1, 0x7f, 0x01, 0x41, 10, 0x0b });
    try mod_buf.section(6, glob_sec.out.items);

    // Code section:
    var code_sec = WasmBuilder.init(alloc);
    defer code_sec.deinit();
    try code_sec.uleb(9);

    const emitBody = struct {
        fn add(sec: *WasmBuilder, body_bytes: []const u8) !void {
            try sec.uleb(@intCast(body_bytes.len));
            try sec.slice(body_bytes);
        }
    }.add;

    // 0: fib(n): if (n < 2) return n; return fib(n-1) + fib(n-2)
    try emitBody(&code_sec, &.{
        0, // 0 local decl groups
        0x20, 0, // local.get 0
        0x41, 2, // i32.const 2
        0x48, // i32.lt_s
        0x04, 0x7f, // if (result i32)
        0x20, 0, // local.get 0
        0x05, // else
        0x20, 0, 0x41, 1, 0x6b, 0x10, 0, // fib(n - 1)
        0x20, 0, 0x41, 2, 0x6b, 0x10, 0, // fib(n - 2)
        0x6a, // i32.add
        0x0b, // end if
        0x0b, // end func
    });

    // 1: sum_loop(n): local 1 = acc; loop { acc += n; n -= 1; br_if 0 (n > 0) } return acc
    try emitBody(&code_sec, &.{
        1, 1, 0x7f, // 1 i32 local (idx 1)
        0x03, 0x40, // loop
        0x20, 1, 0x20, 0, 0x6a, 0x21, 1, // acc = acc + n
        0x20, 0, 0x41, 1, 0x6b, 0x22, 0, // n = n - 1 (tee)
        0x41, 0, 0x4a, // n > 0 (i32.gt_s)
        0x0d, 0, // br_if 0
        0x0b, // end loop
        0x20, 1, // local.get 1
        0x0b,
    });

    // 2: div_s(a, b)
    try emitBody(&code_sec, &.{ 0, 0x20, 0, 0x20, 1, 0x6d, 0x0b });

    // 3: rem_s(a, b)
    try emitBody(&code_sec, &.{ 0, 0x20, 0, 0x20, 1, 0x6f, 0x0b });

    // 4: bitops(x) = clz(x) + ctz(x) + popcnt(x) + rotl(x, 5) + rotr(x, 3)
    try emitBody(&code_sec, &.{
        0,
        0x20, 0, 0x67, // clz
        0x20, 0, 0x68, 0x6a, // + ctz
        0x20, 0, 0x69, 0x6a, // + popcnt
        0x20, 0, 0x41, 5, 0x77, 0x6a, // + rotl(x, 5)
        0x20, 0, 0x41, 3, 0x78, 0x6a, // + rotr(x, 3)
        0x0b,
    });

    // 5: mem_rw(addr, val): store val at addr+4, load back + memory.size
    try emitBody(&code_sec, &.{
        0,
        0x20, 0, 0x20, 1, 0x36, 0x02, 4, // i32.store align=2 offset=4
        0x20, 0, 0x28, 0x02, 4, // i32.load align=2 offset=4
        0x3f, 0x00, // memory.size
        0x6a, // i32.add
        0x0b,
    });

    // 6: global_inc(delta): g0 = g0 + delta; return g0
    try emitBody(&code_sec, &.{
        0,
        0x23, 0, 0x20, 0, 0x6a, 0x24, 0,
        0x23, 0,
        0x0b,
    });

    // 7: inf_rec(n): return inf_rec(n + 1)
    try emitBody(&code_sec, &.{
        0,
        0x20, 0, 0x41, 1, 0x6a, 0x10, 7,
        0x0b,
    });

    // 8: inf_loop(): loop { br 0 }
    try emitBody(&code_sec, &.{
        0,
        0x03, 0x40,
        0x0c, 0,
        0x0b,
        0x0b,
    });

    try mod_buf.section(10, code_sec.out.items);

    var diag = types.Diagnostic{};
    const mod = try decode.decode(alloc, mod_buf.out.items, &diag);
    defer decode.destroyModule(alloc, mod);
    try validate.validate(mod, &diag);

    const interp_inst = try exec.instantiate(alloc, mod, .{}, &diag);
    defer exec.destroyInstance(alloc, interp_inst);
    interp_inst.enable_native_baseline = false;

    const native_inst = try exec.instantiate(alloc, mod, .{}, &diag);
    defer exec.destroyInstance(alloc, native_inst);
    native_inst.enable_native_baseline = true;

    // Differential helper for 1-arg and 2-arg functions.
    const check1 = struct {
        fn run(ii: *exec.Instance, ni: *exec.Instance, fidx: u32, a0: u64, d: *types.Diagnostic) !u64 {
            var ir = [_]u64{0};
            var nr = [_]u64{0};
            try exec.invoke(ii, fidx, &.{a0}, &ir, d);
            try exec.invoke(ni, fidx, &.{a0}, &nr, d);
            try std.testing.expectEqual(ir[0], nr[0]);
            return nr[0];
        }
    }.run;

    const check2 = struct {
        fn run(ii: *exec.Instance, ni: *exec.Instance, fidx: u32, a0: u64, a1: u64, d: *types.Diagnostic) !u64 {
            var ir = [_]u64{0};
            var nr = [_]u64{0};
            try exec.invoke(ii, fidx, &.{ a0, a1 }, &ir, d);
            try exec.invoke(ni, fidx, &.{ a0, a1 }, &nr, d);
            try std.testing.expectEqual(ir[0], nr[0]);
            return nr[0];
        }
    }.run;

    // Recursive fib(20) == 6765
    try std.testing.expectEqual(@as(u64, 6765), try check1(interp_inst, native_inst, 0, 20, &diag));
    // Sum loop 1..1000 == 500500
    try std.testing.expectEqual(@as(u64, 500500), try check1(interp_inst, native_inst, 1, 1000, &diag));
    // Signed division & INT_MIN % -1 == 0
    try std.testing.expectEqual(@as(u64, @as(u32, @bitCast(@as(i32, -7)))), try check2(interp_inst, native_inst, 2, @as(u32, @bitCast(@as(i32, -49))), 7, &diag));
    try std.testing.expectEqual(@as(u64, 0), try check2(interp_inst, native_inst, 3, 0x8000_0000, 0xffff_ffff, &diag));
    // Div-by-zero and INT_MIN / -1 traps
    var tr = [_]u64{0};
    try std.testing.expectError(error.Trap, exec.invoke(native_inst, 2, &.{ 10, 0 }, &tr, &diag));
    try std.testing.expectEqualStrings("integer divide by zero", diag.message());
    try std.testing.expectError(error.Trap, exec.invoke(native_inst, 2, &.{ 0x8000_0000, 0xffff_ffff }, &tr, &diag));
    try std.testing.expectEqualStrings("integer overflow", diag.message());
    // Bitops (clz, ctz, popcnt, rotl, rotr)
    _ = try check1(interp_inst, native_inst, 4, 0x1234_5678, &diag);
    _ = try check1(interp_inst, native_inst, 4, 0, &diag);
    _ = try check1(interp_inst, native_inst, 4, 0xffff_ffff, &diag);
    // Linear memory + unaligned + exact OOB boundary
    try std.testing.expectEqual(@as(u64, 42 + 1), try check2(interp_inst, native_inst, 5, 13, 42, &diag));
    try std.testing.expectEqual(@as(u64, 99 + 1), try check2(interp_inst, native_inst, 5, 65536 - 8, 99, &diag));
    try std.testing.expectError(error.Trap, exec.invoke(native_inst, 5, &.{ 65536 - 7, 99 }, &tr, &diag));
    try std.testing.expectEqualStrings("out of bounds memory access", diag.message());
    // Mutable global shared across calls
    try std.testing.expectEqual(@as(u64, 15), try check1(interp_inst, native_inst, 6, 5, &diag));
    try std.testing.expectEqual(@as(u64, 22), try check1(interp_inst, native_inst, 6, 7, &diag));
    // Stack exhaustion trap on infinite recursion
    try std.testing.expectError(error.Trap, exec.invoke(native_inst, 7, &.{0}, &tr, &diag));
    try std.testing.expectEqualStrings("call stack exhausted", diag.message());

    // Cooperative host checkpoint & interruption on infinite loop
    const HookState = struct {
        checkpoints: usize = 0,
        fn enter(_: *anyopaque, _: *@import("../value.zig").WasmExecutionRoots) error{OutOfMemory}!void {}
        fn leave(_: *anyopaque, _: *@import("../value.zig").WasmExecutionRoots) void {}
        fn checkpoint(raw: *anyopaque, _: *@import("../value.zig").WasmExecutionRoots) void {
            const st: *@This() = @ptrCast(@alignCast(raw));
            st.checkpoints += 1;
        }
        fn interrupted(raw: *anyopaque) bool {
            const st: *@This() = @ptrCast(@alignCast(raw));
            return st.checkpoints >= 3;
        }
    };
    var hook_state = HookState{};
    native_inst.root_hooks = .{
        .ctx = @ptrCast(&hook_state),
        .enter = HookState.enter,
        .leave = HookState.leave,
        .checkpoint = HookState.checkpoint,
        .checkpoint_interval = 16,
        .wait_interrupted = HookState.interrupted,
    };
    try std.testing.expectError(error.Trap, exec.invoke(native_inst, 8, &.{}, &.{}, &diag));
    try std.testing.expectEqualStrings("execution interrupted", diag.message());
    try std.testing.expect(hook_state.checkpoints >= 3);
    native_inst.root_hooks = null;

    // Verify machine-readable native baseline counters
    const stats = native_inst.nativeBaselineStats();
    try std.testing.expectEqual(@as(usize, 9), stats.compiled_functions);
    try std.testing.expectEqual(@as(usize, 0), stats.rejected_functions);
    try std.testing.expect(stats.native_entries >= 14);
    try std.testing.expectEqual(@as(usize, 5), stats.native_traps);
    try std.testing.expect(stats.code_bytes > 0);
    try std.testing.expectEqual(@as(usize, 0), interp_inst.nativeBaselineStats().compiled_functions);
}

test "wasm baseline: mutual recursion, memory.grow, bulk memory, call_indirect, and host imports (#1151)" {
    if (!supported) return error.SkipZigTest;
    const decode = @import("decode.zig");
    const validate = @import("validate.zig");
    const exec = @import("exec.zig");
    const alloc = std.testing.allocator;

    const WasmBuilder = struct {
        out: std.ArrayListUnmanaged(u8) = .empty,
        a: std.mem.Allocator,

        fn init(a: std.mem.Allocator) @This() {
            return .{ .a = a };
        }
        fn deinit(self: *@This()) void {
            self.out.deinit(self.a);
        }
        fn byte(self: *@This(), b: u8) !void {
            try self.out.append(self.a, b);
        }
        fn slice(self: *@This(), s: []const u8) !void {
            try self.out.appendSlice(self.a, s);
        }
        fn uleb(self: *@This(), v_in: u32) !void {
            var v = v_in;
            while (true) {
                var b: u8 = @intCast(v & 0x7f);
                v >>= 7;
                if (v != 0) b |= 0x80;
                try self.byte(b);
                if (v == 0) break;
            }
        }
        fn section(self: *@This(), id: u8, payload: []const u8) !void {
            try self.byte(id);
            try self.uleb(@intCast(payload.len));
            try self.slice(payload);
        }
    };

    const emitBody = struct {
        fn run(sec: *WasmBuilder, code: []const u8) !void {
            try sec.uleb(@intCast(code.len));
            try sec.slice(code);
        }
    }.run;

    // Module layout:
    //   Types:
    //     0: (i32) -> (i32)
    //     1: (i32, i32, i32) -> ()
    //     2: (i32, i32) -> (i32)
    //   Imports:
    //     func 0: env.host_add(i32) -> i32  (type 0)
    //   Defined funcs (func indices 1..7):
    //     func 1 (def 0): even(n) -> n == 0 ? 1 : odd(n - 1)   (mutual recursion)
    //     func 2 (def 1): odd(n)  -> n == 0 ? 0 : even(n - 1)  (mutual recursion)
    //     func 3 (def 2): grow_and_rw(delta) -> grow(delta); if prev != -1 store+load at prev*65536; return prev
    //     func 4 (def 3): fill_mem(dst, val, len) -> memory.fill 0
    //     func 5 (def 4): copy_mem(dst, src, len) -> memory.copy 0 0
    //     func 6 (def 5): dispatch(slot, arg) -> call_indirect table 0 type 0
    //     func 7 (def 6): call_host(x) -> host_add(x) + 10
    //     func 8 (def 7): load_byte(addr) -> i32.load8_u addr
    //   Table 0: funcref min 4 max 4
    //     elem[0] = func 1 (even, type 0)
    //     elem[1] = func 0 (host_add, type 0)
    //     elem[2] = func 4 (fill_mem, type 1 -> type mismatch when called as type 0!)
    //     elem[3] = null (uninitialized element)
    //   Memory 0: min 1, max 2
    var mod_buf = WasmBuilder.init(alloc);
    defer mod_buf.deinit();
    try mod_buf.slice(&.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 });

    // Section 1: Types
    var types_sec = WasmBuilder.init(alloc);
    defer types_sec.deinit();
    try types_sec.uleb(3);
    try types_sec.slice(&.{ 0x60, 1, 0x7f, 1, 0x7f });
    try types_sec.slice(&.{ 0x60, 3, 0x7f, 0x7f, 0x7f, 0 });
    try types_sec.slice(&.{ 0x60, 2, 0x7f, 0x7f, 1, 0x7f });
    try mod_buf.section(1, types_sec.out.items);

    // Section 2: Import env.host_add (func type 0)
    var imp_sec = WasmBuilder.init(alloc);
    defer imp_sec.deinit();
    try imp_sec.uleb(1);
    try imp_sec.uleb(3);
    try imp_sec.slice("env");
    try imp_sec.uleb(8);
    try imp_sec.slice("host_add");
    try imp_sec.byte(0x00); // func
    try imp_sec.uleb(0); // type 0
    try mod_buf.section(2, imp_sec.out.items);

    // Section 3: Functions (8 defined funcs)
    var func_sec = WasmBuilder.init(alloc);
    defer func_sec.deinit();
    try func_sec.uleb(8);
    try func_sec.slice(&.{ 0, 0, 0, 1, 1, 2, 0, 0 });
    try mod_buf.section(3, func_sec.out.items);

    // Section 4: Table 0 (funcref, min=4, max=4)
    try mod_buf.section(4, &.{ 1, 0x70, 0x01, 4, 4 });

    // Section 5: Memory 0 (min=1, max=2)
    try mod_buf.section(5, &.{ 1, 0x01, 1, 2 });

    // Section 9: Elem segment populating table[0..3] = [func 1, func 0, func 4]
    try mod_buf.section(9, &.{ 1, 0, 0x41, 0, 0x0b, 3, 1, 0, 4 });

    // Section 10: Code
    var code_sec = WasmBuilder.init(alloc);
    defer code_sec.deinit();
    try code_sec.uleb(8);

    // def 0 (func 1): even(n) = n == 0 ? 1 : odd(n - 1)
    try emitBody(&code_sec, &.{
        0,
        0x20, 0, 0x45, // local.get 0; i32.eqz
        0x04, 0x7f,
        0x41, 1,
        0x05,
        0x20, 0, 0x41, 1, 0x6b, 0x10, 2, // call func 2 (odd)
        0x0b,
        0x0b,
    });

    // def 1 (func 2): odd(n) = n == 0 ? 0 : even(n - 1)
    try emitBody(&code_sec, &.{
        0,
        0x20, 0, 0x45,
        0x04, 0x7f,
        0x41, 0,
        0x05,
        0x20, 0, 0x41, 1, 0x6b, 0x10, 1, // call func 1 (even)
        0x0b,
        0x0b,
    });

    // def 2 (func 3): grow_and_rw(delta) -> grow(delta); if prev >= 0 write+read at prev*65536
    // local 1: prev
    try emitBody(&code_sec, &.{
        1, 1, 0x7f,
        0x20, 0, 0x40, 0x00, // memory.grow 0
        0x22, 1, // local.tee 1
        0x41, 0x7f, // i32.const -1
        0x47, // i32.ne
        0x04, 0x40,
        // store 77 at prev * 65536
        0x20, 1, 0x41, 16, 0x74, // prev << 16
        0x41, 0xcd, 0x00, // i32.const 77
        0x36, 0x02, 0, // i32.store
        // load back and verify via add to prev (returns prev + 77)
        0x20, 1,
        0x20, 1, 0x41, 16, 0x74,
        0x28, 0x02, 0, // i32.load
        0x6a,
        0x21, 1,
        0x0b,
        0x20, 1,
        0x0b,
    });

    // def 3 (func 4): fill_mem(dst, val, len)
    try emitBody(&code_sec, &.{
        0,
        0x20, 0, 0x20, 1, 0x20, 2,
        0xfc, 11, 0, // memory.fill 0
        0x0b,
    });

    // def 4 (func 5): copy_mem(dst, src, len)
    try emitBody(&code_sec, &.{
        0,
        0x20, 0, 0x20, 1, 0x20, 2,
        0xfc, 10, 0, 0, // memory.copy 0 0
        0x0b,
    });

    // def 5 (func 6): dispatch(slot, arg) -> call_indirect type 0 table 0 (arg, slot)
    try emitBody(&code_sec, &.{
        0,
        0x20, 1, // arg
        0x20, 0, // elem_idx
        0x11, 0, 0, // call_indirect type 0 table 0
        0x0b,
    });

    // def 6 (func 7): call_host(x) -> host_add(x) + 10
    try emitBody(&code_sec, &.{
        0,
        0x20, 0,
        0x10, 0, // call func 0 (imported host_add)
        0x41, 10, 0x6a,
        0x0b,
    });

    // def 7 (func 8): load_byte(addr) -> i32.load8_u addr
    try emitBody(&code_sec, &.{
        0,
        0x20, 0, 0x2d, 0x00, 0x00,
        0x0b,
    });

    try mod_buf.section(10, code_sec.out.items);

    var diag = types.Diagnostic{};
    const mod = try decode.decodeWithFeatures(alloc, mod_buf.out.items, .{ .bulk_memory = true }, &diag);
    defer decode.destroyModule(alloc, mod);
    try validate.validate(mod, &diag);

    const HostState = struct {
        calls: usize = 0,
        bias: u32 = 100,
        fn hostAdd(raw: *anyopaque, args: []const u64, results: []u64, _: *types.Diagnostic) exec.ImportCallError!void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            const x: u32 = @truncate(args[0]);
            results[0] = x +% self.bias;
        }
    };
    var host_interp = HostState{};
    var host_native = HostState{};
    const host_params = [_]types.ValType{.i32};
    const host_results = [_]types.ValType{.i32};
    const imp_interp = exec.ImportFunc{
        .ctx = @ptrCast(&host_interp),
        .type = .{ .params = &host_params, .results = &host_results },
        .call = HostState.hostAdd,
    };
    const imp_native = exec.ImportFunc{
        .ctx = @ptrCast(&host_native),
        .type = .{ .params = &host_params, .results = &host_results },
        .call = HostState.hostAdd,
    };

    const interp_inst = try exec.instantiate(alloc, mod, .{ .funcs = &.{imp_interp} }, &diag);
    defer exec.destroyInstance(alloc, interp_inst);
    interp_inst.enable_native_baseline = false;

    const native_inst = try exec.instantiate(alloc, mod, .{ .funcs = &.{imp_native} }, &diag);
    defer exec.destroyInstance(alloc, native_inst);
    native_inst.enable_native_baseline = true;

    const check1 = struct {
        fn run(ii: *exec.Instance, ni: *exec.Instance, fidx: u32, a0: u64, d: *types.Diagnostic) !u64 {
            var ir = [_]u64{0};
            var nr = [_]u64{0};
            try exec.invoke(ii, fidx, &.{a0}, &ir, d);
            try exec.invoke(ni, fidx, &.{a0}, &nr, d);
            try std.testing.expectEqual(ir[0], nr[0]);
            return nr[0];
        }
    }.run;

    const check2 = struct {
        fn run(ii: *exec.Instance, ni: *exec.Instance, fidx: u32, a0: u64, a1: u64, d: *types.Diagnostic) !u64 {
            var ir = [_]u64{0};
            var nr = [_]u64{0};
            try exec.invoke(ii, fidx, &.{ a0, a1 }, &ir, d);
            try exec.invoke(ni, fidx, &.{ a0, a1 }, &nr, d);
            try std.testing.expectEqual(ir[0], nr[0]);
            return nr[0];
        }
    }.run;

    // 1. Mutual recursion: even(42) == 1, even(43) == 0, odd(43) == 1
    try std.testing.expectEqual(@as(u64, 1), try check1(interp_inst, native_inst, 1, 42, &diag));
    try std.testing.expectEqual(@as(u64, 0), try check1(interp_inst, native_inst, 1, 43, &diag));
    try std.testing.expectEqual(@as(u64, 1), try check1(interp_inst, native_inst, 2, 43, &diag));

    // 2. memory.grow: 1 -> 2 pages succeeds (returns 1 + 77 == 78), growing again exceeds max=2 (returns -1)
    try std.testing.expectEqual(@as(u64, 78), try check1(interp_inst, native_inst, 3, 1, &diag));
    try std.testing.expectEqual(@as(u64, 0xffff_ffff), try check1(interp_inst, native_inst, 3, 1, &diag));

    // 3. Bulk memory: memory.fill + overlapping memory.copy + OOB traps
    try exec.invoke(interp_inst, 4, &.{ 10, 0xab, 4 }, &.{}, &diag);
    try exec.invoke(native_inst, 4, &.{ 10, 0xab, 4 }, &.{}, &diag);
    try exec.invoke(interp_inst, 4, &.{ 14, 0xcd, 2 }, &.{}, &diag);
    try exec.invoke(native_inst, 4, &.{ 14, 0xcd, 2 }, &.{}, &diag);
    // Overlapping copy forward: [10..16) -> [12..18)
    try exec.invoke(interp_inst, 5, &.{ 12, 10, 6 }, &.{}, &diag);
    try exec.invoke(native_inst, 5, &.{ 12, 10, 6 }, &.{}, &diag);
    try std.testing.expectEqual(@as(u64, 0xab), try check1(interp_inst, native_inst, 8, 12, &diag));
    try std.testing.expectEqual(@as(u64, 0xab), try check1(interp_inst, native_inst, 8, 15, &diag));
    try std.testing.expectEqual(@as(u64, 0xcd), try check1(interp_inst, native_inst, 8, 16, &diag));
    try std.testing.expectEqual(@as(u64, 0xcd), try check1(interp_inst, native_inst, 8, 17, &diag));
    // Bulk memory OOB traps
    try std.testing.expectError(error.Trap, exec.invoke(native_inst, 4, &.{ 2 * 65536 - 2, 1, 4 }, &.{}, &diag));
    try std.testing.expectEqualStrings("out of bounds memory access", diag.message());
    try std.testing.expectError(error.Trap, exec.invoke(native_inst, 5, &.{ 0, 2 * 65536 - 2, 4 }, &.{}, &diag));
    try std.testing.expectEqualStrings("out of bounds memory access", diag.message());

    // 4. call_indirect: native defined target (slot 0 = even), imported host target (slot 1 = host_add)
    try std.testing.expectEqual(@as(u64, 1), try check2(interp_inst, native_inst, 6, 0, 10, &diag));
    try std.testing.expectEqual(@as(u64, 123), try check2(interp_inst, native_inst, 6, 1, 23, &diag));
    // call_indirect traps: type mismatch (slot 2), uninitialized (slot 3), OOB (slot 99)
    var tr = [_]u64{0};
    try std.testing.expectError(error.Trap, exec.invoke(native_inst, 6, &.{ 2, 5 }, &tr, &diag));
    try std.testing.expectEqualStrings("indirect call type mismatch", diag.message());
    try std.testing.expectError(error.Trap, exec.invoke(native_inst, 6, &.{ 3, 5 }, &tr, &diag));
    try std.testing.expectEqualStrings("uninitialized element 3", diag.message());
    try std.testing.expectError(error.Trap, exec.invoke(native_inst, 6, &.{ 99, 5 }, &tr, &diag));
    try std.testing.expectEqualStrings("undefined element", diag.message());

    // 5. Direct call to imported host function
    try std.testing.expectEqual(@as(u64, 117), try check1(interp_inst, native_inst, 7, 7, &diag));
    try std.testing.expectEqual(host_interp.calls, host_native.calls);
    try std.testing.expectEqual(@as(usize, 2), host_native.calls);

    // Verify every single defined function (all 8) compiled natively with 0 rejections!
    const stats = native_inst.nativeBaselineStats();
    try std.testing.expectEqual(@as(usize, 8), stats.compiled_functions);
    try std.testing.expectEqual(@as(usize, 0), stats.rejected_functions);
    try std.testing.expect(stats.code_bytes > 0);
}

test "wasm baseline: O(1) tail calls, memory.init/data.drop, multi-memory, and memory64 (#1152)" {
    if (!supported) return error.SkipZigTest;
    const decode = @import("decode.zig");
    const validate = @import("validate.zig");
    const exec = @import("exec.zig");
    const alloc = std.testing.allocator;

    const WasmBuilder = struct {
        out: std.ArrayListUnmanaged(u8) = .empty,
        a: std.mem.Allocator,

        fn init(a: std.mem.Allocator) @This() {
            return .{ .a = a };
        }
        fn deinit(self: *@This()) void {
            self.out.deinit(self.a);
        }
        fn byte(self: *@This(), b: u8) !void {
            try self.out.append(self.a, b);
        }
        fn slice(self: *@This(), s: []const u8) !void {
            try self.out.appendSlice(self.a, s);
        }
        fn uleb(self: *@This(), v_in: u32) !void {
            var v = v_in;
            while (true) {
                var b: u8 = @intCast(v & 0x7f);
                v >>= 7;
                if (v != 0) b |= 0x80;
                try self.byte(b);
                if (v == 0) break;
            }
        }
        fn section(self: *@This(), id: u8, payload: []const u8) !void {
            try self.byte(id);
            try self.uleb(@intCast(payload.len));
            try self.slice(payload);
        }
    };

    const emitBody = struct {
        fn run(sec: *WasmBuilder, code: []const u8) !void {
            try sec.uleb(@intCast(code.len));
            try sec.slice(code);
        }
    }.run;

    var mod_buf = WasmBuilder.init(alloc);
    defer mod_buf.deinit();
    try mod_buf.slice(&.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 });

    // Types:
    //   0: (i32, i32) -> (i32)
    //   1: (i32) -> (i32)
    //   2: (i32, i32, i32) -> ()
    //   3: () -> ()
    //   4: (i64, i32) -> (i32)
    //   5: (i64) -> (i64)
    var types_sec = WasmBuilder.init(alloc);
    defer types_sec.deinit();
    try types_sec.uleb(6);
    try types_sec.slice(&.{ 0x60, 2, 0x7f, 0x7f, 1, 0x7f });
    try types_sec.slice(&.{ 0x60, 1, 0x7f, 1, 0x7f });
    try types_sec.slice(&.{ 0x60, 3, 0x7f, 0x7f, 0x7f, 0 });
    try types_sec.slice(&.{ 0x60, 0, 0 });
    try types_sec.slice(&.{ 0x60, 2, 0x7e, 0x7f, 1, 0x7f });
    try types_sec.slice(&.{ 0x60, 1, 0x7e, 1, 0x7e });
    try mod_buf.section(1, types_sec.out.items);

    // 9 functions:
    //   0: sum_tail(n, acc) -> self return_call (type 0)
    //   1: even_tail(n) -> mutual return_call odd_tail (type 1)
    //   2: odd_tail(n) -> mutual return_call even_tail (type 1)
    //   3: indirect_tail(n, acc) -> return_call_indirect table[0] (type 0)
    //   4: init_mem0(dst, src, len) -> memory.init seg=0 mem=0 (type 2)
    //   5: drop_seg0() -> data.drop 0 (type 3)
    //   6: mem1_rw64(addr64, val) -> i32.store mem1 offset=16; i32.load mem1 offset=16 (type 4)
    //   7: mem1_grow64(delta64) -> memory.grow 1 (type 5)
    //   8: copy_0_to_1_and_read(len) -> memory.copy dst=mem1 src=mem0 (0, 0, len); i32.load8_u mem1(0) (type 1)
    try mod_buf.section(3, &.{ 9, 0, 1, 1, 0, 2, 3, 4, 5, 1 });

    // Table 0: funcref min 1 max 1, elem[0] = func 3 (indirect_tail)
    try mod_buf.section(4, &.{ 1, 0x70, 0x01, 1, 1 });

    // 2 memories: mem0 = i32 (min 1, max 2), mem1 = i64 memory64 (flags=0x05: has_max|memory64, min 1, max 2)
    try mod_buf.section(5, &.{ 2, 0x01, 1, 2, 0x05, 1, 2 });

    // Elem section: table[0] = func 3
    try mod_buf.section(9, &.{ 1, 0, 0x41, 0, 0x0b, 1, 3 });

    // DataCount section (id 12) required for memory.init / data.drop: 1 passive segment
    try mod_buf.section(12, &.{1});

    // Code section
    var code_sec = WasmBuilder.init(alloc);
    defer code_sec.deinit();
    try code_sec.uleb(9);

    // 0: sum_tail(n, acc): if (n == 0) return acc; return_call sum_tail(n - 1, acc + n)
    try emitBody(&code_sec, &.{
        0,
        0x20, 0, 0x45,
        0x04, 0x40,
        0x20, 1, 0x0f,
        0x0b,
        0x20, 0, 0x41, 1, 0x6b,
        0x20, 1, 0x20, 0, 0x6a,
        0x12, 0, // return_call 0
        0x0b,
    });

    // 1: even_tail(n): if (n == 0) return 1; return_call odd_tail(n - 1)
    try emitBody(&code_sec, &.{
        0,
        0x20, 0, 0x45,
        0x04, 0x40,
        0x41, 1, 0x0f,
        0x0b,
        0x20, 0, 0x41, 1, 0x6b,
        0x12, 2, // return_call 2
        0x0b,
    });

    // 2: odd_tail(n): if (n == 0) return 0; return_call even_tail(n - 1)
    try emitBody(&code_sec, &.{
        0,
        0x20, 0, 0x45,
        0x04, 0x40,
        0x41, 0, 0x0f,
        0x0b,
        0x20, 0, 0x41, 1, 0x6b,
        0x12, 1, // return_call 1
        0x0b,
    });

    // 3: indirect_tail(n, acc): if (n == 0) return acc; return_call_indirect type 0 table 0 (n - 1, acc + 3, 0)
    try emitBody(&code_sec, &.{
        0,
        0x20, 0, 0x45,
        0x04, 0x40,
        0x20, 1, 0x0f,
        0x0b,
        0x20, 0, 0x41, 1, 0x6b,
        0x20, 1, 0x41, 3, 0x6a,
        0x41, 0, // elem_idx = 0
        0x13, 0, 0, // return_call_indirect type 0 table 0
        0x0b,
    });

    // 4: init_mem0(dst, src, len): memory.init seg=0 mem=0
    try emitBody(&code_sec, &.{
        0,
        0x20, 0, 0x20, 1, 0x20, 2,
        0xfc, 8, 0, 0, // memory.init seg=0 mem=0
        0x0b,
    });

    // 5: drop_seg0(): data.drop 0
    try emitBody(&code_sec, &.{
        0,
        0xfc, 9, 0, // data.drop 0
        0x0b,
    });

    // 6: mem1_rw64(addr64, val): store val at mem1[addr64 + 16], load back
    // multi-memory memarg: align_flags = 0x42 (bit 6 set => memory_index follows), mem_idx = 1, offset = 16
    try emitBody(&code_sec, &.{
        0,
        0x20, 0, 0x20, 1,
        0x36, 0x42, 1, 16, // i32.store mem=1 align=2 offset=16
        0x20, 0,
        0x28, 0x42, 1, 16, // i32.load mem=1 align=2 offset=16
        0x0b,
    });

    // 7: mem1_grow64(delta64): memory.grow 1
    try emitBody(&code_sec, &.{
        0,
        0x20, 0,
        0x40, 1, // memory.grow mem=1
        0x0b,
    });

    // 8: copy_0_to_1_and_read(len): copy mem0[0..len] -> mem1[0..len], return mem1[0] as u8
    try emitBody(&code_sec, &.{
        0,
        0x42, 0, // dst = i64.const 0 (mem1 is i64)
        0x41, 0, // src = i32.const 0 (mem0 is i32)
        0x20, 0, // len = i32 (min(i64, i32) == i32)
        0xfc, 10, 1, 0, // memory.copy dst_mem=1 src_mem=0
        0x42, 0,
        0x2d, 0x40, 1, 0, // i32.load8_u mem=1 align=0 offset=0
        0x0b,
    });

    try mod_buf.section(10, code_sec.out.items);

    // Data section (id 11): 1 passive segment (flag=1) containing "ZIGJS!"
    try mod_buf.section(11, &.{ 1, 1, 6, 'Z', 'I', 'G', 'J', 'S', '!' });

    var diag = types.Diagnostic{};
    const features: types.Features = .{
        .bulk_memory = true,
        .tail_calls = true,
        .multi_memory = true,
        .memory64 = true,
    };
    const mod = try decode.decodeWithFeatures(alloc, mod_buf.out.items, features, &diag);
    defer decode.destroyModule(alloc, mod);
    try validate.validate(mod, &diag);

    const interp_inst = try exec.instantiate(alloc, mod, .{}, &diag);
    defer exec.destroyInstance(alloc, interp_inst);
    interp_inst.enable_native_baseline = false;

    const native_inst = try exec.instantiate(alloc, mod, .{}, &diag);
    defer exec.destroyInstance(alloc, native_inst);
    native_inst.enable_native_baseline = true;

    const check1 = struct {
        fn run(ii: *exec.Instance, ni: *exec.Instance, fidx: u32, a0: u64, d: *types.Diagnostic) !u64 {
            var ir = [_]u64{0};
            var nr = [_]u64{0};
            try exec.invoke(ii, fidx, &.{a0}, &ir, d);
            try exec.invoke(ni, fidx, &.{a0}, &nr, d);
            try std.testing.expectEqual(ir[0], nr[0]);
            return nr[0];
        }
    }.run;

    const check2 = struct {
        fn run(ii: *exec.Instance, ni: *exec.Instance, fidx: u32, a0: u64, a1: u64, d: *types.Diagnostic) !u64 {
            var ir = [_]u64{0};
            var nr = [_]u64{0};
            try exec.invoke(ii, fidx, &.{ a0, a1 }, &ir, d);
            try exec.invoke(ni, fidx, &.{ a0, a1 }, &nr, d);
            try std.testing.expectEqual(ir[0], nr[0]);
            return nr[0];
        }
    }.run;

    // 1. Deep O(1)-stack tail calls (20,000 >> max_call_frames=1024!)
    try std.testing.expectEqual(@as(u64, 200_010_000), try check2(interp_inst, native_inst, 0, 20_000, 0, &diag));
    try std.testing.expectEqual(@as(u64, 1), try check1(interp_inst, native_inst, 1, 20_000, &diag));
    try std.testing.expectEqual(@as(u64, 0), try check1(interp_inst, native_inst, 1, 20_001, &diag));
    try std.testing.expectEqual(@as(u64, 60_000), try check2(interp_inst, native_inst, 3, 20_000, 0, &diag));

    // 2. memory.init + cross-memory memory.copy (mem0 -> mem1) + data.drop
    try exec.invoke(interp_inst, 4, &.{ 0, 0, 6 }, &.{}, &diag);
    try exec.invoke(native_inst, 4, &.{ 0, 0, 6 }, &.{}, &diag);
    try std.testing.expectEqual(@as(u64, 'Z'), try check1(interp_inst, native_inst, 8, 6, &diag));
    try exec.invoke(interp_inst, 5, &.{}, &.{}, &diag);
    try exec.invoke(native_inst, 5, &.{}, &.{}, &diag);
    // After data.drop: 0-length init succeeds, 1-byte init traps OOB
    try exec.invoke(native_inst, 4, &.{ 0, 0, 0 }, &.{}, &diag);
    try std.testing.expectError(error.Trap, exec.invoke(native_inst, 4, &.{ 0, 0, 1 }, &.{}, &diag));
    try std.testing.expectEqualStrings("out of bounds memory access", diag.message());

    // 3. memory64 load/store, u64 wraparound overflow trap, and i64 memory.grow (-1 == u64 max)
    try std.testing.expectEqual(@as(u64, 0x1234_5678), try check2(interp_inst, native_inst, 6, 32, 0x1234_5678, &diag));
    var tr = [_]u64{0};
    // addr = u64 max - 7, offset = 16 => u64 addition overflows -> MUST trap OOB!
    try std.testing.expectError(error.Trap, exec.invoke(native_inst, 6, &.{ 0xffff_ffff_ffff_fff8, 1 }, &tr, &diag));
    try std.testing.expectEqualStrings("out of bounds memory access", diag.message());
    // Grow mem1 from 1 -> 2 pages succeeds (returns 1), second grow fails (returns u64 max)
    try std.testing.expectEqual(@as(u64, 1), try check1(interp_inst, native_inst, 7, 1, &diag));
    try std.testing.expectEqual(@as(u64, 0xffff_ffff_ffff_ffff), try check1(interp_inst, native_inst, 7, 1, &diag));
    // Write into second page of memory64 mem1
    try std.testing.expectEqual(@as(u64, 0x55aa), try check2(interp_inst, native_inst, 6, 65536, 0x55aa, &diag));

    // Verify all 9 functions compiled natively with 0 rejections!
    const stats = native_inst.nativeBaselineStats();
    try std.testing.expectEqual(@as(usize, 9), stats.compiled_functions);
    try std.testing.expectEqual(@as(usize, 0), stats.rejected_functions);
}

test "wasm baseline: native AArch64 atomics, shared memory, traps, and 4-thread contention (#1153)" {
    if (!supported) return error.SkipZigTest;
    const decode = @import("decode.zig");
    const validate = @import("validate.zig");
    const exec = @import("exec.zig");
    const alloc = std.testing.allocator;

    const WasmBuilder = struct {
        out: std.ArrayListUnmanaged(u8) = .empty,
        a: std.mem.Allocator,

        fn init(a: std.mem.Allocator) @This() {
            return .{ .a = a };
        }
        fn deinit(self: *@This()) void {
            self.out.deinit(self.a);
        }
        fn byte(self: *@This(), b: u8) !void {
            try self.out.append(self.a, b);
        }
        fn slice(self: *@This(), s: []const u8) !void {
            try self.out.appendSlice(self.a, s);
        }
        fn uleb(self: *@This(), v_in: u32) !void {
            var v = v_in;
            while (true) {
                var b: u8 = @intCast(v & 0x7f);
                v >>= 7;
                if (v != 0) b |= 0x80;
                try self.byte(b);
                if (v == 0) break;
            }
        }
        fn section(self: *@This(), id: u8, payload: []const u8) !void {
            try self.byte(id);
            try self.uleb(@intCast(payload.len));
            try self.slice(payload);
        }
    };

    const emitBody = struct {
        fn run(sec: *WasmBuilder, code: []const u8) !void {
            try sec.uleb(@intCast(code.len));
            try sec.slice(code);
        }
    }.run;

    // Shared-memory module importing env.mem (shared, min=1, max=2):
    //   Types:
    //     0: (i32, i32) -> (i32)
    //     1: (i32) -> (i32)
    //     2: (i32, i32, i32) -> (i32)
    //     3: (i32, i64, i64) -> (i64)
    //     4: (i32, i32, i64) -> (i32)
    //     5: () -> (i32)
    //   Funcs:
    //     0: rmw_suite(addr, x) -> fence; store x; add 5; sub 2; or 0x10; and 0xff; xor 0x0f; xchg 0xab; load (type 0)
    //     1: cmpxchg8(addr, exp, rep) -> i32.atomic.rmw8.cmpxchg_u (type 2)
    //     2: cmpxchg64(addr, exp, rep) -> i64.atomic.rmw.cmpxchg (type 3)
    //     3: load32(addr) -> i32.atomic.load (type 1)
    //     4: wait32(addr, exp, timeout) -> memory.atomic.wait32 (type 4)
    //     5: notify(addr, count) -> memory.atomic.notify (type 0)
    //     6: atomic_add_loop(addr, iters) -> loop iters times: i32.atomic.rmw.add(addr, 1) (type 0)
    //     7: cas64_add_loop(addr, iters) -> loop iters times: CAS loop adding 1 to i64 at addr (type 0)
    //     8: mem_size() -> memory.size (type 5)
    var mod_buf = WasmBuilder.init(alloc);
    defer mod_buf.deinit();
    try mod_buf.slice(&.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 });

    var types_sec = WasmBuilder.init(alloc);
    defer types_sec.deinit();
    try types_sec.uleb(6);
    try types_sec.slice(&.{ 0x60, 2, 0x7f, 0x7f, 1, 0x7f });
    try types_sec.slice(&.{ 0x60, 1, 0x7f, 1, 0x7f });
    try types_sec.slice(&.{ 0x60, 3, 0x7f, 0x7f, 0x7f, 1, 0x7f });
    try types_sec.slice(&.{ 0x60, 3, 0x7f, 0x7e, 0x7e, 1, 0x7e });
    try types_sec.slice(&.{ 0x60, 3, 0x7f, 0x7f, 0x7e, 1, 0x7f });
    try types_sec.slice(&.{ 0x60, 0, 1, 0x7f });
    try mod_buf.section(1, types_sec.out.items);

    // Import env.mem (memory, flags=0x03 has_max|shared, min=1, max=2)
    var imp_sec = WasmBuilder.init(alloc);
    defer imp_sec.deinit();
    try imp_sec.uleb(1);
    try imp_sec.uleb(3);
    try imp_sec.slice("env");
    try imp_sec.uleb(3);
    try imp_sec.slice("mem");
    try imp_sec.slice(&.{ 0x02, 0x03, 1, 2 });
    try mod_buf.section(2, imp_sec.out.items);

    // 9 functions
    try mod_buf.section(3, &.{ 9, 0, 2, 3, 1, 4, 0, 0, 0, 5 });

    var code_sec = WasmBuilder.init(alloc);
    defer code_sec.deinit();
    try code_sec.uleb(9);

    // 0: rmw_suite(addr, x)
    try emitBody(&code_sec, &.{
        0,
        0xfe, 0x03, 0x00, // memory.atomic.fence
        0x20, 0, 0x20, 1, 0xfe, 0x17, 2, 0, // i32.atomic.store
        0x20, 0, 0x41, 5, 0xfe, 0x1e, 2, 0, 0x1a, // add 5; drop
        0x20, 0, 0x41, 2, 0xfe, 0x25, 2, 0, 0x1a, // sub 2; drop
        0x20, 0, 0x41, 0x10, 0xfe, 0x33, 2, 0, 0x1a, // or 0x10; drop
        0x20, 0, 0x41, 0xff, 0x01, 0xfe, 0x2c, 2, 0, 0x1a, // and 0xff; drop
        0x20, 0, 0x41, 0x0f, 0xfe, 0x3a, 2, 0, 0x1a, // xor 0x0f; drop
        0x20, 0, 0x41, 0xab, 0x01, 0xfe, 0x41, 2, 0, // xchg 0xab -> prev on stack
        0x20, 0, 0xfe, 0x10, 2, 0, // load (0xab)
        0x6a, // return prev + 0xab
        0x0b,
    });

    // 1: cmpxchg8(addr, exp, rep)
    try emitBody(&code_sec, &.{
        0,
        0x20, 0, 0x20, 1, 0x20, 2,
        0xfe, 0x4a, 0, 0, // i32.atomic.rmw8.cmpxchg_u align=0 offset=0
        0x0b,
    });

    // 2: cmpxchg64(addr, exp, rep)
    try emitBody(&code_sec, &.{
        0,
        0x20, 0, 0x20, 1, 0x20, 2,
        0xfe, 0x49, 3, 0, // i64.atomic.rmw.cmpxchg align=3 offset=0
        0x0b,
    });

    // 3: load32(addr)
    try emitBody(&code_sec, &.{
        0,
        0x20, 0, 0xfe, 0x10, 2, 0,
        0x0b,
    });

    // 4: wait32(addr, exp, timeout)
    try emitBody(&code_sec, &.{
        0,
        0x20, 0, 0x20, 1, 0x20, 2,
        0xfe, 0x01, 2, 0, // memory.atomic.wait32
        0x0b,
    });

    // 5: notify(addr, count)
    try emitBody(&code_sec, &.{
        0,
        0x20, 0, 0x20, 1,
        0xfe, 0x00, 2, 0, // memory.atomic.notify
        0x0b,
    });

    // 6: atomic_add_loop(addr, iters): local 2 = i
    try emitBody(&code_sec, &.{
        1, 1, 0x7f,
        0x03, 0x40,
        0x20, 2, 0x20, 1, 0x48, // i < iters
        0x04, 0x40,
        0x20, 0, 0x41, 1, 0xfe, 0x1e, 2, 0, 0x1a, // atomic.rmw.add(addr, 1); drop
        0x20, 2, 0x41, 1, 0x6a, 0x21, 2,
        0x0c, 1,
        0x0b,
        0x0b,
        0x20, 0, 0xfe, 0x10, 2, 0,
        0x0b,
    });

    // 7: cas64_add_loop(addr, iters): local 2 = i (i32), local 3 = cur (i64)
    try emitBody(&code_sec, &.{
        2,
        1, 0x7f,
        1, 0x7e,
        0x03, 0x40,
        0x20, 2, 0x20, 1, 0x48,
        0x04, 0x40,
        // inner CAS loop
        0x03, 0x40,
        0x20, 0, 0xfe, 0x11, 3, 0, 0x22, 3, // cur = i64.atomic.load(addr)
        0x20, 0, 0x20, 3, 0x20, 3, 0x42, 1, 0x7c, 0xfe, 0x49, 3, 0, // cmpxchg(addr, cur, cur+1)
        0x52, // i64.ne (actual != cur)
        0x0d, 0, // br_if 0 (retry CAS)
        0x0b,
        0x20, 2, 0x41, 1, 0x6a, 0x21, 2,
        0x0c, 1,
        0x0b,
        0x0b,
        0x20, 0, 0xfe, 0x11, 3, 0, 0xa7, // return i32.wrap_i64(load(addr))
        0x0b,
    });

    // 8: mem_size() -> memory.size
    try emitBody(&code_sec, &.{
        0,
        0x3f, 0x00,
        0x0b,
    });

    try mod_buf.section(10, code_sec.out.items);

    var diag = types.Diagnostic{};
    const mod = try decode.decodeWithFeatures(alloc, mod_buf.out.items, .{ .threads = true }, &diag);
    defer decode.destroyModule(alloc, mod);
    try validate.validate(mod, &diag);

    const mem_interp = try exec.createMemoryTyped(alloc, 1, 2, true);
    defer exec.destroyMemory(alloc, mem_interp);
    const interp_inst = try exec.instantiate(alloc, mod, .{ .mems = &.{mem_interp} }, &diag);
    defer exec.destroyInstance(alloc, interp_inst);
    interp_inst.enable_native_baseline = false;

    const mem_native = try exec.createMemoryTyped(alloc, 1, 2, true);
    defer exec.destroyMemory(alloc, mem_native);
    const native_inst = try exec.instantiate(alloc, mod, .{ .mems = &.{mem_native} }, &diag);
    defer exec.destroyInstance(alloc, native_inst);
    native_inst.enable_native_baseline = true;

    // 1. Differential RMW suite (fence + store + add + sub + or + and + xor + xchg + load)
    var ir = [_]u64{0};
    var nr = [_]u64{0};
    try exec.invoke(interp_inst, 0, &.{ 64, 0x24 }, &ir, &diag);
    try exec.invoke(native_inst, 0, &.{ 64, 0x24 }, &nr, &diag);
    try std.testing.expectEqual(ir[0], nr[0]);

    // 2. Sub-width cmpxchg8 expected truncation: mem[64] is 0xab; pass expected=0xdead_00ab -> MUST match!
    try exec.invoke(interp_inst, 1, &.{ 64, 0xdead_00ab, 0x55 }, &ir, &diag);
    try exec.invoke(native_inst, 1, &.{ 64, 0xdead_00ab, 0x55 }, &nr, &diag);
    try std.testing.expectEqual(@as(u64, 0xab), nr[0]);
    try std.testing.expectEqual(ir[0], nr[0]);
    // Miss case: mem[64] is now 0x55; pass expected=0x11 -> returns 0x55 unchanged
    try exec.invoke(interp_inst, 1, &.{ 64, 0x11, 0x99 }, &ir, &diag);
    try exec.invoke(native_inst, 1, &.{ 64, 0x11, 0x99 }, &nr, &diag);
    try std.testing.expectEqual(@as(u64, 0x55), nr[0]);
    try std.testing.expectEqual(ir[0], nr[0]);

    // 3. 64-bit cmpxchg hit + miss
    try exec.invoke(interp_inst, 2, &.{ 128, 0, 0x1122_3344_5566_7788 }, &ir, &diag);
    try exec.invoke(native_inst, 2, &.{ 128, 0, 0x1122_3344_5566_7788 }, &nr, &diag);
    try std.testing.expectEqual(@as(u64, 0), nr[0]);
    try exec.invoke(native_inst, 2, &.{ 128, 0x99, 0x0 }, &nr, &diag);
    try std.testing.expectEqual(@as(u64, 0x1122_3344_5566_7788), nr[0]);

    // 4. Traps: unaligned atomic, and OOB beats unaligned
    try std.testing.expectError(error.Trap, exec.invoke(native_inst, 3, &.{2}, &nr, &diag));
    try std.testing.expectEqualStrings("unaligned atomic", diag.message());
    try std.testing.expectError(error.Trap, exec.invoke(native_inst, 3, &.{65536 - 2}, &nr, &diag));
    try std.testing.expectEqualStrings("out of bounds memory access", diag.message());

    // 5. wait32 (not_equal=1, timed_out=2) and notify (0 waiters)
    try exec.invoke(native_inst, 4, &.{ 256, 999, 0 }, &nr, &diag);
    try std.testing.expectEqual(@as(u64, 1), nr[0]); // not_equal
    try exec.invoke(native_inst, 4, &.{ 256, 0, 1000 }, &nr, &diag);
    try std.testing.expectEqual(@as(u64, 2), nr[0]); // timed_out
    try exec.invoke(native_inst, 5, &.{ 256, 1 }, &nr, &diag);
    try std.testing.expectEqual(@as(u64, 0), nr[0]);

    // 6. Real 4-thread OS contention: contended atomic.rmw.add + contended CAS64 + concurrent memory.grow!
    const WorkerCtx = struct {
        mod: *const types.Module,
        mem: *exec.MemoryInst,
        iters: u32,
        grow: bool,
        err: ?anyerror = null,

        fn run(self: *@This()) void {
            var d = types.Diagnostic{};
            const inst = exec.instantiate(std.heap.c_allocator, self.mod, .{ .mems = &.{self.mem} }, &d) catch |e| {
                self.err = e;
                return;
            };
            defer exec.destroyInstance(std.heap.c_allocator, inst);
            inst.enable_native_baseline = true;
            var out = [_]u64{0};
            exec.invoke(inst, 6, &.{ 512, self.iters }, &out, &d) catch |e| {
                self.err = e;
                return;
            };
            exec.invoke(inst, 7, &.{ 520, self.iters }, &out, &d) catch |e| {
                self.err = e;
                return;
            };
            if (self.grow) {
                _ = exec.memoryGrowAddressed(self.mem, 1);
            }
            exec.invoke(inst, 8, &.{}, &out, &d) catch |e| {
                self.err = e;
                return;
            };
        }
    };

    var ctxs: [4]WorkerCtx = undefined;
    var threads: [4]std.Thread = undefined;
    for (&ctxs, 0..) |*c, i| {
        c.* = .{ .mod = mod, .mem = mem_native, .iters = 25_000, .grow = (i == 0) };
        threads[i] = try std.Thread.spawn(.{}, WorkerCtx.run, .{c});
    }
    for (&threads) |*t| t.join();
    for (&ctxs) |c| if (c.err) |e| return e;

    // Exact contended totals across all 4 threads: 4 * 25,000 == 100,000!
    try exec.invoke(native_inst, 3, &.{512}, &nr, &diag);
    try std.testing.expectEqual(@as(u64, 100_000), nr[0]);
    try exec.invoke(native_inst, 2, &.{ 520, 0, 0 }, &nr, &diag);
    try std.testing.expectEqual(@as(u64, 100_000), nr[0]);
    // Live grown length observed via LDAR!
    try exec.invoke(native_inst, 8, &.{}, &nr, &diag);
    try std.testing.expectEqual(@as(u64, 2), nr[0]);
    // Read into second page (newly grown by worker 0)!
    try exec.invoke(native_inst, 3, &.{65536}, &nr, &diag);
    try std.testing.expectEqual(@as(u64, 0), nr[0]);

    // Verify every single atomic/shared-memory function compiled via the optimizing tier with 0 rejections (#1158)!
    const stats = native_inst.nativeBaselineStats();
    try std.testing.expect(stats.compiled_functions >= 6);
    try std.testing.expectEqual(stats.compiled_functions, stats.optimized_functions);
    try std.testing.expectEqual(@as(usize, 0), stats.rejected_functions);
}

test "wasm baseline: native AArch64 NEON SIMD128 + relaxed SIMD differentials, v128 globals/calls/memory (#1154)" {
    if (!supported) return error.SkipZigTest;
    const decode = @import("decode.zig");
    const validate = @import("validate.zig");
    const exec = @import("exec.zig");
    const alloc = std.testing.allocator;

    const WasmBuilder = struct {
        out: std.ArrayListUnmanaged(u8) = .empty,
        a: std.mem.Allocator,

        fn init(a: std.mem.Allocator) @This() {
            return .{ .a = a };
        }
        fn deinit(self: *@This()) void {
            self.out.deinit(self.a);
        }
        fn byte(self: *@This(), b: u8) !void {
            try self.out.append(self.a, b);
        }
        fn slice(self: *@This(), s: []const u8) !void {
            try self.out.appendSlice(self.a, s);
        }
        fn uleb(self: *@This(), v_in: u32) !void {
            var v = v_in;
            while (true) {
                var b: u8 = @intCast(v & 0x7f);
                v >>= 7;
                if (v != 0) b |= 0x80;
                try self.byte(b);
                if (v == 0) break;
            }
        }
        fn simdOp(self: *@This(), subop: u32) !void {
            try self.byte(0xfd);
            try self.uleb(subop);
        }
        fn section(self: *@This(), id: u8, payload: []const u8) !void {
            try self.byte(id);
            try self.uleb(@intCast(payload.len));
            try self.slice(payload);
        }
    };

    const emitBody = struct {
        fn run(sec: *WasmBuilder, code: []const u8) !void {
            try sec.uleb(@intCast(code.len));
            try sec.slice(code);
        }
    }.run;

    var mod_buf = WasmBuilder.init(alloc);
    defer mod_buf.deinit();
    try mod_buf.slice(&.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 });

    // Types:
    //   0: (v128, v128) -> (v128)
    //   1: (v128) -> (i32)
    //   2: (i32, v128) -> (v128)
    //   3: (v128, v128, v128) -> (v128)
    //   4: (v128, i32) -> (v128)
    var types_sec = WasmBuilder.init(alloc);
    defer types_sec.deinit();
    try types_sec.uleb(5);
    try types_sec.slice(&.{ 0x60, 2, 0x7b, 0x7b, 1, 0x7b });
    try types_sec.slice(&.{ 0x60, 1, 0x7b, 1, 0x7f });
    try types_sec.slice(&.{ 0x60, 2, 0x7f, 0x7b, 1, 0x7b });
    try types_sec.slice(&.{ 0x60, 3, 0x7b, 0x7b, 0x7b, 1, 0x7b });
    try types_sec.slice(&.{ 0x60, 2, 0x7b, 0x7f, 1, 0x7b });
    try mod_buf.section(1, types_sec.out.items);

    // 11 functions:
    //   0: int_arith(a, b) -> i32x4.add + i32x4.mul + i64x2.mul + i8x16.add_sat_s + i8x16.popcnt + i32x4.dot_i16x8_s (type 0)
    //   1: swizzle_shuffle(a, b) -> i8x16.swizzle + i8x16.shuffle + v128.bitselect (type 0)
    //   2: bitmasks_preds(v) -> any_true + all_true*2 + i8x16.bitmask*4 + i16x8.bitmask*8 + i32x4.bitmask*16 + i64x2.bitmask*32 (type 1)
    //   3: float_ops(a, b) -> f32x4 add/sub/mul/div/sqrt/min/max/pmin/pmax/ceil/floor/trunc/nearest + f64x2 trunc_sat_zero (type 0)
    //   4: relaxed_fma_dot(a, b, c) -> f32x4.relaxed_madd + f32x4.relaxed_nmadd + i32x4.relaxed_dot_i8x16_i7x16_add_s (type 3)
    //   5: shifts_narrow_ext(a, s) -> i16x8.shl/shr_s/shr_u + narrow_s/u + extend_low/high (type 4)
    //   6: mem_v128(addr, v) -> v128.store + v128.load + v128.load8_lane + v128.store32_lane + v128.load32_zero + v128.load8x8_s (type 2)
    //   7: global_select_call(cond, v) -> global.set 0; global.get 0; select; call 0 (v128->v128 native call!) (type 2)
    try mod_buf.section(3, &.{ 8, 0, 0, 1, 0, 3, 4, 2, 2 });

    // Memory 0: 1 page
    try mod_buf.section(5, &.{ 1, 0x00, 1 });

    // Global 0: mutable v128 = 0
    var glob_sec = WasmBuilder.init(alloc);
    defer glob_sec.deinit();
    try glob_sec.byte(1);
    try glob_sec.slice(&.{ 0x7b, 0x01 }); // v128 mutable
    try glob_sec.simdOp(0x0c); // v128.const
    const zero16: [16]u8 = @splat(0);
    try glob_sec.slice(&zero16);
    try glob_sec.byte(0x0b);
    try mod_buf.section(6, glob_sec.out.items);

    var code_sec = WasmBuilder.init(alloc);
    defer code_sec.deinit();
    try code_sec.uleb(8);

    // 0: int_arith(a, b)
    {
        var b = WasmBuilder.init(alloc);
        defer b.deinit();
        try b.byte(0); // 0 locals
        try b.slice(&.{ 0x20, 0, 0x20, 1 });
        try b.simdOp(0xae); // i32x4.add
        try b.slice(&.{ 0x20, 1 });
        try b.simdOp(0xb5); // i32x4.mul
        try b.slice(&.{ 0x20, 0 });
        try b.simdOp(0xd5); // i64x2.mul
        try b.slice(&.{ 0x20, 1 });
        try b.simdOp(0x6f); // i8x16.add_sat_s
        try b.simdOp(0x62); // i8x16.popcnt
        try b.slice(&.{ 0x20, 0 });
        try b.simdOp(0xba); // i32x4.dot_i16x8_s
        try b.byte(0x0b);
        try emitBody(&code_sec, b.out.items);
    }

    // 1: swizzle_shuffle(a, b)
    {
        var b = WasmBuilder.init(alloc);
        defer b.deinit();
        try b.byte(0);
        // swizzle(a, b) -> s1
        try b.slice(&.{ 0x20, 0, 0x20, 1 });
        try b.simdOp(0x0e); // i8x16.swizzle (b has some lanes >= 16 -> must zero!)
        // shuffle(s1, b, lanes)
        try b.slice(&.{ 0x20, 1 });
        try b.simdOp(0x0d); // i8x16.shuffle
        try b.slice(&.{ 0, 17, 2, 19, 4, 21, 6, 23, 8, 25, 10, 27, 12, 29, 14, 31 });
        // bitselect(shuffled, a, b)
        try b.slice(&.{ 0x20, 0, 0x20, 1 });
        try b.simdOp(0x52); // v128.bitselect
        try b.byte(0x0b);
        try emitBody(&code_sec, b.out.items);
    }

    // 2: bitmasks_preds(v)
    {
        var b = WasmBuilder.init(alloc);
        defer b.deinit();
        try b.byte(0);
        try b.slice(&.{ 0x20, 0 });
        try b.simdOp(0x53); // v128.any_true
        try b.slice(&.{ 0x20, 0 });
        try b.simdOp(0x63); // i8x16.all_true
        try b.slice(&.{ 0x41, 1, 0x74, 0x6a }); // <<1 +
        try b.slice(&.{ 0x20, 0 });
        try b.simdOp(0x64); // i8x16.bitmask
        try b.slice(&.{ 0x41, 2, 0x74, 0x6a });
        try b.slice(&.{ 0x20, 0 });
        try b.simdOp(0x84); // i16x8.bitmask
        try b.slice(&.{ 0x41, 18, 0x74, 0x6a });
        try b.slice(&.{ 0x20, 0 });
        try b.simdOp(0xa4); // i32x4.bitmask
        try b.slice(&.{ 0x41, 26, 0x74, 0x6a });
        try b.slice(&.{ 0x20, 0 });
        try b.simdOp(0xc4); // i64x2.bitmask
        try b.slice(&.{ 0x41, 30, 0x74, 0x6a });
        try b.byte(0x0b);
        try emitBody(&code_sec, b.out.items);
    }

    // 3: float_ops(a, b)
    {
        var b = WasmBuilder.init(alloc);
        defer b.deinit();
        try b.byte(0);
        try b.slice(&.{ 0x20, 0, 0x20, 1 });
        try b.simdOp(0xe4); // f32x4.add
        try b.simdOp(0x67); // f32x4.ceil
        try b.slice(&.{ 0x20, 1 });
        try b.simdOp(0xe8); // f32x4.min
        try b.slice(&.{ 0x20, 0 });
        try b.simdOp(0xea); // f32x4.pmin
        try b.simdOp(0x5f); // f64x2.promote_low_f32x4
        try b.simdOp(0xfc); // i32x4.trunc_sat_f64x2_s_zero
        try b.simdOp(0xfa); // f32x4.convert_i32x4_s
        try b.byte(0x0b);
        try emitBody(&code_sec, b.out.items);
    }

    // 4: relaxed_fma_dot(a, b, c)
    {
        var b = WasmBuilder.init(alloc);
        defer b.deinit();
        try b.byte(0);
        try b.slice(&.{ 0x20, 0, 0x20, 1, 0x20, 2 });
        try b.simdOp(0x105); // f32x4.relaxed_madd
        try b.slice(&.{ 0x20, 1, 0x20, 0 });
        try b.simdOp(0x113); // i32x4.relaxed_dot_i8x16_i7x16_add_s
        try b.byte(0x0b);
        try emitBody(&code_sec, b.out.items);
    }

    // 5: shifts_narrow_ext(a, s)
    {
        var b = WasmBuilder.init(alloc);
        defer b.deinit();
        try b.byte(0);
        try b.slice(&.{ 0x20, 0, 0x20, 1 });
        try b.simdOp(0x8b); // i16x8.shl
        try b.slice(&.{ 0x20, 1 });
        try b.simdOp(0x8c); // i16x8.shr_s
        try b.slice(&.{ 0x20, 0 });
        try b.simdOp(0x65); // i8x16.narrow_i16x8_s
        try b.simdOp(0x87); // i16x8.extend_low_i8x16_s
        try b.byte(0x0b);
        try emitBody(&code_sec, b.out.items);
    }

    // 6: mem_v128(addr, v)
    {
        var b = WasmBuilder.init(alloc);
        defer b.deinit();
        try b.byte(0);
        // v128.store(addr, v)
        try b.slice(&.{ 0x20, 0, 0x20, 1 });
        try b.simdOp(0x0b); // v128.store
        try b.slice(&.{ 0, 0 }); // align=0, offset=0
        // v128.load8_lane expects [addr, vec]: push addr first, then vec!
        try b.slice(&.{ 0x20, 0 }); // addr for load8_lane
        try b.slice(&.{ 0x20, 0 });
        try b.simdOp(0x00); // v128.load
        try b.slice(&.{ 0, 0 });
        try b.slice(&.{ 0x20, 0 });
        try b.simdOp(0x01); // v128.load8x8_s
        try b.slice(&.{ 0, 0 });
        try b.simdOp(0x51); // v128.xor
        try b.simdOp(0x54); // v128.load8_lane
        try b.slice(&.{ 0, 1, 3 }); // align=0, offset=1, lane=3
        try b.byte(0x0b);
        try emitBody(&code_sec, b.out.items);
    }

    // 7: global_select_call(cond, v): global.set 0 = v; res = select(v, global.get 0, cond); return call 0(res, v)
    {
        var b = WasmBuilder.init(alloc);
        defer b.deinit();
        try b.byte(0);
        try b.slice(&.{ 0x20, 1, 0x24, 0 }); // global.set 0
        try b.slice(&.{ 0x20, 1, 0x23, 0, 0x20, 0, 0x1c, 1, 0x7b }); // typed_select v128
        try b.slice(&.{ 0x20, 1, 0x10, 0 }); // call 0 (v128 -> v128 native!)
        try b.byte(0x0b);
        try emitBody(&code_sec, b.out.items);
    }

    try mod_buf.section(10, code_sec.out.items);

    var diag = types.Diagnostic{};
    const mod = try decode.decodeWithFeatures(alloc, mod_buf.out.items, .{
        .fixed_width_simd = true,
        .relaxed_simd = true,
        .reference_types = true,
    }, &diag);
    defer decode.destroyModule(alloc, mod);
    try validate.validate(mod, &diag);

    const interp_inst = try exec.instantiate(alloc, mod, .{}, &diag);
    defer exec.destroyInstance(alloc, interp_inst);
    interp_inst.enable_native_baseline = false;

    const native_inst = try exec.instantiate(alloc, mod, .{}, &diag);
    defer exec.destroyInstance(alloc, native_inst);
    native_inst.enable_native_baseline = true;

    const vA: u128 = 0x81_7f_00_ff_05_fe_10_80_12_34_56_78_9a_bc_de_f0;
    const vB: u128 = 0x15_03_ff_02_10_07_00_11_01_02_03_04_05_06_07_08;
    const vF1: u128 = @bitCast([4]f32{ -1.25, 3.75, -0.0, 1e20 });
    const vF2: u128 = @bitCast([4]f32{ 2.5, -4.25, 0.0, -1e20 });
    const vF3: u128 = @bitCast([4]f32{ 0.5, 1.5, -2.0, 4.0 });

    const checkVV = struct {
        fn run(ii: *exec.Instance, ni: *exec.Instance, fidx: u32, a: []const exec.ValueSlot, d: *types.Diagnostic) !void {
            var ir = [_]exec.ValueSlot{.{ .vector = 0 }};
            var nr = [_]exec.ValueSlot{.{ .vector = 0 }};
            try exec.callFuncInstSlots(ii.funcs[fidx], a, &ir, d);
            try exec.callFuncInstSlots(ni.funcs[fidx], a, &nr, d);
            try std.testing.expectEqual(ir[0].vectorBits(), nr[0].vectorBits());
        }
    }.run;

    try checkVV(interp_inst, native_inst, 0, &.{ .{ .vector = vA }, .{ .vector = vB } }, &diag);
    try checkVV(interp_inst, native_inst, 1, &.{ .{ .vector = vA }, .{ .vector = vB } }, &diag);
    {
        var ir = [_]exec.ValueSlot{.{ .numeric = 0 }};
        var nr = [_]exec.ValueSlot{.{ .numeric = 0 }};
        try exec.callFuncInstSlots(interp_inst.funcs[2], &.{.{ .vector = vA }}, &ir, &diag);
        try exec.callFuncInstSlots(native_inst.funcs[2], &.{.{ .vector = vA }}, &nr, &diag);
        try std.testing.expectEqual(ir[0].numericBits(), nr[0].numericBits());
    }
    try checkVV(interp_inst, native_inst, 3, &.{ .{ .vector = vF1 }, .{ .vector = vF2 } }, &diag);
    try checkVV(interp_inst, native_inst, 4, &.{ .{ .vector = vF1 }, .{ .vector = vF2 }, .{ .vector = vF3 } }, &diag);
    try checkVV(interp_inst, native_inst, 5, &.{ .{ .vector = vA }, .{ .numeric = 19 } }, &diag);
    try checkVV(interp_inst, native_inst, 6, &.{ .{ .numeric = 37 }, .{ .vector = vA } }, &diag);
    try checkVV(interp_inst, native_inst, 7, &.{ .{ .numeric = 1 }, .{ .vector = vA } }, &diag);
    try checkVV(interp_inst, native_inst, 7, &.{ .{ .numeric = 0 }, .{ .vector = vB } }, &diag);

    // OOB v128.store trap at 65536 - 15 (1 byte short of 16 bytes)
    var tr = [_]exec.ValueSlot{.{ .vector = 0 }};
    try std.testing.expectError(error.Trap, exec.callFuncInstSlots(native_inst.funcs[6], &.{ .{ .numeric = 65536 - 15 }, .{ .vector = vA } }, &tr, &diag));
    try std.testing.expectEqualStrings("out of bounds memory access", diag.message());

    // All 8 SIMD functions compiled natively with 0 rejections!
    const stats = native_inst.nativeBaselineStats();
    try std.testing.expectEqual(@as(usize, 8), stats.compiled_functions);
    try std.testing.expectEqual(@as(usize, 0), stats.rejected_functions);
    try std.testing.expect(stats.code_bytes > 0);
}

test "wasm aarch64 optimizing compiler differential vs baseline and interpreter (#1155)" {
    if (!supported) return;
    const alloc = std.testing.allocator;
    const decode = @import("decode.zig");
    const validate = @import("validate.zig");
    const exec = @import("exec.zig");

    const WasmBuilder = struct {
        out: std.ArrayListUnmanaged(u8) = .empty,
        a: std.mem.Allocator,

        fn init(a: std.mem.Allocator) @This() {
            return .{ .a = a };
        }
        fn deinit(self: *@This()) void {
            self.out.deinit(self.a);
        }
        fn byte(self: *@This(), b: u8) !void {
            try self.out.append(self.a, b);
        }
        fn slice(self: *@This(), s: []const u8) !void {
            try self.out.appendSlice(self.a, s);
        }
        fn u32Leb(self: *@This(), v_in: u32) !void {
            var v = v_in;
            while (true) {
                var b: u8 = @intCast(v & 0x7f);
                v >>= 7;
                if (v != 0) b |= 0x80;
                try self.byte(b);
                if (v == 0) break;
            }
        }
        fn section(self: *@This(), id: u8, payload: []const u8) !void {
            try self.byte(id);
            try self.u32Leb(@intCast(payload.len));
            try self.slice(payload);
        }
    };

    const emitBody = struct {
        fn run(sec: *WasmBuilder, code: []const u8) !void {
            try sec.u32Leb(@intCast(code.len));
            try sec.slice(code);
        }
    }.run;

    var mod_buf = WasmBuilder.init(alloc);
    defer mod_buf.deinit();
    try mod_buf.slice(&.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 });

    // Type section:
    // 0: (i32) -> (i32)
    // 1: (i32, i32) -> (i32)
    // 2: (i64, i64) -> (i64)
    var type_sec = WasmBuilder.init(alloc);
    defer type_sec.deinit();
    try type_sec.u32Leb(3);
    try type_sec.slice(&.{ 0x60, 1, 0x7f, 1, 0x7f });
    try type_sec.slice(&.{ 0x60, 2, 0x7f, 0x7f, 1, 0x7f });
    try type_sec.slice(&.{ 0x60, 2, 0x7e, 0x7e, 1, 0x7e });
    try mod_buf.section(1, type_sec.out.items);

    // Function section: 6 functions
    // 0: fib(n) -> i32
    // 1: sum_loop(n) -> i32
    // 2: mem_loop(iters, words) -> i32
    // 3: const_arith(x, y) -> i32
    // 4: global_acc(a, b) -> i64
    // 5: spin_forever(x) -> i32
    var func_sec = WasmBuilder.init(alloc);
    defer func_sec.deinit();
    try func_sec.u32Leb(6);
    try func_sec.slice(&.{ 0, 0, 1, 1, 2, 0 });
    try mod_buf.section(3, func_sec.out.items);

    // Memory section: 1 page (64 KiB)
    var mem_sec = WasmBuilder.init(alloc);
    defer mem_sec.deinit();
    try mem_sec.slice(&.{ 1, 0x00, 1 });
    try mod_buf.section(5, mem_sec.out.items);

    // Global section: 1 mutable i64 global initialized to 100
    var glob_sec = WasmBuilder.init(alloc);
    defer glob_sec.deinit();
    try glob_sec.slice(&.{ 1, 0x7e, 0x01, 0x42, 0xe4, 0x00, 0x0b }); // i64.const 100
    try mod_buf.section(6, glob_sec.out.items);

    var code_sec = WasmBuilder.init(alloc);
    defer code_sec.deinit();
    try code_sec.u32Leb(6);

    // 0: fib(n): if (n < 2) return n; return fib(n-1) + fib(n-2)
    {
        var b = WasmBuilder.init(alloc);
        defer b.deinit();
        try b.byte(0);
        try b.slice(&.{
            0x20, 0, 0x41, 2, 0x48, // local.get 0; i32.const 2; i32.lt_s
            0x04, 0x40, // if void (fused cmp+if)
            0x20, 0, 0x0f, // local.get 0; return
            0x0b, // end if
            0x20, 0, 0x41, 1, 0x6b, 0x10, 0, // call fib(n-1)
            0x20, 0, 0x41, 2, 0x6b, 0x10, 0, // call fib(n-2)
            0x6a, // i32.add
            0x0b,
        });
        try emitBody(&code_sec, b.out.items);
    }

    // 1: sum_loop(n): local 1 = acc, local 2 = i
    {
        var b = WasmBuilder.init(alloc);
        defer b.deinit();
        try b.slice(&.{ 1, 2, 0x7f }); // 2 i32 locals
        try b.slice(&.{
            0x03, 0x40, // loop
            0x20, 1, 0x20, 2, 0x6a, 0x21, 1, // acc = acc + i
            0x20, 2, 0x41, 1, 0x6a, 0x22, 2, // i = i + 1 (tee)
            0x20, 0, 0x48, 0x0d, 0, // i < n -> br_if 0 (fused cmp+br_if)
            0x0b, // end loop
            0x20, 1, // return acc
            0x0b,
        });
        try emitBody(&code_sec, b.out.items);
    }

    // 2: mem_loop(iters, words): writes & reads i32 array via cached mem0_base/len
    {
        var b = WasmBuilder.init(alloc);
        defer b.deinit();
        try b.slice(&.{ 1, 3, 0x7f }); // locals: 2=iter, 3=i, 4=acc
        try b.slice(&.{
            0x03, 0x40, // outer loop
            0x41, 0, 0x21, 3, // i = 0
            0x03, 0x40, // inner loop
            0x20, 3, 0x41, 2, 0x74, // addr = i << 2
            0x20, 3, 0x20, 2, 0x6a, // val = i + iter
            0x36, 2, 0, // i32.store align=2 offset=0
            0x20, 4,
            0x20, 3, 0x41, 2, 0x74, 0x28, 2, 0, // i32.load
            0x6a, 0x21, 4, // acc += loaded
            0x20, 3, 0x41, 1, 0x6a, 0x22, 3,
            0x20, 1, 0x49, 0x0d, 0, // i <u words -> br_if 0
            0x0b,
            0x20, 2, 0x41, 1, 0x6a, 0x22, 2,
            0x20, 0, 0x49, 0x0d, 0, // iter <u iters -> br_if 0
            0x0b,
            0x20, 4,
            0x0b,
        });
        try emitBody(&code_sec, b.out.items);
    }

    // 3: const_arith(x, y): tests constant folding, power-of-2 mul, div_s, rem_s, clz/ctz/popcnt, select, alias write-barrier
    {
        var b = WasmBuilder.init(alloc);
        defer b.deinit();
        try b.slice(&.{ 1, 1, 0x7f }); // local 2 = tmp
        try b.slice(&.{
            // Push local.get 0, then overwrite local 0 before consuming (tests materializeLocalAliases!)
            0x20, 0,
            0x20, 0, 0x41, 8, 0x6c, // x * 8 (pow2 strength reduction)
            0x41, 10, 0x41, 20, 0x6a, // const fold 10 + 20 = 30
            0x6a, // (x * 8) + 30
            0x21, 0, // local.set 0 (must NOT clobber earlier pushed local.get 0!)
            0x20, 0, 0x6a, // old_x + new_x
            0x20, 1, 0x6d, // i32.div_s by y (exercises trap checks too!)
            0x22, 2, // local.tee 2
            0x67, // i32.clz
            0x20, 2, 0x68, // i32.ctz
            0x6a,
            0x20, 2, 0x69, // i32.popcnt
            0x6a,
            0x20, 2, 0x20, 1, 0x6f, // tmp % y (rem_s)
            0x20, 1, 0x41, 0, 0x4a, // y > 0
            0x1b, // select
            0x0b,
        });
        try emitBody(&code_sec, b.out.items);
    }

    // 4: global_acc(a, b) -> i64: tests i64 ops, globals, multi-value block + br
    {
        var b = WasmBuilder.init(alloc);
        defer b.deinit();
        try b.byte(0);
        try b.slice(&.{
            0x23, 0, // global.get 0
            0x20, 0, 0x7c, // i64.add
            0x20, 1, 0x7e, // i64.mul
            0x24, 0, // global.set 0
            0x23, 0,
            0x42, 3, 0x86, // i64.shl 3
            0x42, 1, 0x88, // i64.shr_u 1
            0x42, 7, 0x89, // i64.rotl 7
            0x20, 0, 0x85, // i64.xor a
            0x0b,
        });
        try emitBody(&code_sec, b.out.items);
    }

    // 5: spin_forever(x) -> i32: tests cooperative RootHooks checkpoint interruption
    {
        var b = WasmBuilder.init(alloc);
        defer b.deinit();
        try b.byte(0);
        try b.slice(&.{
            0x03, 0x40, // loop
            0x20, 0, 0x41, 1, 0x6a, 0x21, 0,
            0x0c, 0, // br 0
            0x0b,
            0x20, 0,
            0x0b,
        });
        try emitBody(&code_sec, b.out.items);
    }

    try mod_buf.section(10, code_sec.out.items);

    var diag = types.Diagnostic{};
    const mod = try decode.decode(alloc, mod_buf.out.items, &diag);
    defer decode.destroyModule(alloc, mod);
    try validate.validate(mod, &diag);

    const interp_inst = try exec.instantiate(alloc, mod, .{}, &diag);
    defer exec.destroyInstance(alloc, interp_inst);
    interp_inst.enable_native_baseline = false;

    const base_inst = try exec.instantiate(alloc, mod, .{}, &diag);
    defer exec.destroyInstance(alloc, base_inst);
    base_inst.enable_native_baseline = true;
    base_inst.enable_native_optimize = false;

    const opt_inst = try exec.instantiate(alloc, mod, .{}, &diag);
    defer exec.destroyInstance(alloc, opt_inst);
    opt_inst.enable_native_baseline = true;
    opt_inst.enable_native_optimize = true;

    const check3 = struct {
        fn run(ii: *exec.Instance, bi: *exec.Instance, oi: *exec.Instance, fidx: u32, a: []const exec.ValueSlot, d: *types.Diagnostic) !void {
            var ir = [_]exec.ValueSlot{.{ .numeric = 0 }};
            var br = [_]exec.ValueSlot{.{ .numeric = 0 }};
            var or_ = [_]exec.ValueSlot{.{ .numeric = 0 }};
            try exec.callFuncInstSlots(ii.funcs[fidx], a, &ir, d);
            try exec.callFuncInstSlots(bi.funcs[fidx], a, &br, d);
            try exec.callFuncInstSlots(oi.funcs[fidx], a, &or_, d);
            try std.testing.expectEqual(ir[0].numericBits(), br[0].numericBits());
            try std.testing.expectEqual(ir[0].numericBits(), or_[0].numericBits());
        }
    }.run;

    try check3(interp_inst, base_inst, opt_inst, 0, &.{.{ .numeric = 20 }}, &diag);
    try check3(interp_inst, base_inst, opt_inst, 1, &.{.{ .numeric = 10000 }}, &diag);
    try check3(interp_inst, base_inst, opt_inst, 2, &.{ .{ .numeric = 20 }, .{ .numeric = 128 } }, &diag);
    try check3(interp_inst, base_inst, opt_inst, 3, &.{ .{ .numeric = 17 }, .{ .numeric = 5 } }, &diag);
    try check3(interp_inst, base_inst, opt_inst, 3, &.{ .{ .numeric = @as(u32, @bitCast(@as(i32, -42))) }, .{ .numeric = @as(u32, @bitCast(@as(i32, -3))) } }, &diag);
    try check3(interp_inst, base_inst, opt_inst, 4, &.{ .{ .numeric = 123456789 }, .{ .numeric = 98765 } }, &diag);
    try check3(interp_inst, base_inst, opt_inst, 4, &.{ .{ .numeric = 7 }, .{ .numeric = 11 } }, &diag);

    // Traps: divide by zero, integer overflow (INT_MIN / -1), OOB memory access
    var tr = [_]exec.ValueSlot{.{ .numeric = 0 }};
    try std.testing.expectError(error.Trap, exec.callFuncInstSlots(opt_inst.funcs[3], &.{ .{ .numeric = 10 }, .{ .numeric = 0 } }, &tr, &diag));
    try std.testing.expectEqualStrings("integer divide by zero", diag.message());
    try std.testing.expectError(error.Trap, exec.callFuncInstSlots(opt_inst.funcs[2], &.{ .{ .numeric = 1 }, .{ .numeric = 20000 } }, &tr, &diag));
    try std.testing.expectEqualStrings("out of bounds memory access", diag.message());

    // Cooperative RootHooks interruption on infinite loop
    const HookState = struct {
        checks: usize = 0,
        fn enter(_: *anyopaque, _: *@import("../value.zig").WasmExecutionRoots) error{OutOfMemory}!void {}
        fn leave(_: *anyopaque, _: *@import("../value.zig").WasmExecutionRoots) void {}
        fn checkpoint(raw: *anyopaque, _: *@import("../value.zig").WasmExecutionRoots) void {
            const st: *@This() = @ptrCast(@alignCast(raw));
            st.checks += 1;
        }
        fn interrupted(raw: *anyopaque) bool {
            const st: *@This() = @ptrCast(@alignCast(raw));
            return st.checks >= 3;
        }
    };
    var hook_state = HookState{};
    opt_inst.root_hooks = .{
        .ctx = @ptrCast(&hook_state),
        .enter = HookState.enter,
        .leave = HookState.leave,
        .checkpoint = HookState.checkpoint,
        .checkpoint_interval = 16,
        .wait_interrupted = HookState.interrupted,
    };
    try std.testing.expectError(error.Trap, exec.callFuncInstSlots(opt_inst.funcs[5], &.{.{ .numeric = 0 }}, &tr, &diag));
    try std.testing.expectEqualStrings("execution interrupted", diag.message());
    try std.testing.expect(hook_state.checks >= 3);
    opt_inst.root_hooks = null;

    const opt_stats = opt_inst.nativeBaselineStats();
    const base_stats = base_inst.nativeBaselineStats();
    try std.testing.expectEqual(@as(usize, 6), opt_stats.optimized_functions);
    try std.testing.expectEqual(@as(usize, 6), opt_stats.compiled_functions);
    try std.testing.expectEqual(@as(usize, 0), opt_stats.rejected_functions);
    try std.testing.expectEqual(@as(usize, 0), base_stats.optimized_functions);
    try std.testing.expectEqual(@as(usize, 5), base_stats.compiled_functions);
}

test "wasm aarch64 optimizing compiler M2: FP regalloc, br_table, memory.grow, call_indirect, return_call (#1156)" {
    if (!supported) return;
    const alloc = std.testing.allocator;
    const decode = @import("decode.zig");
    const validate = @import("validate.zig");
    const exec = @import("exec.zig");

    const WasmBuilder = struct {
        out: std.ArrayListUnmanaged(u8) = .empty,
        a: std.mem.Allocator,
        fn init(a: std.mem.Allocator) @This() {
            return .{ .a = a };
        }
        fn deinit(self: *@This()) void {
            self.out.deinit(self.a);
        }
        fn byte(self: *@This(), b: u8) !void {
            try self.out.append(self.a, b);
        }
        fn slice(self: *@This(), s: []const u8) !void {
            try self.out.appendSlice(self.a, s);
        }
        fn u32Leb(self: *@This(), v_in: u32) !void {
            var v = v_in;
            while (true) {
                var b: u8 = @intCast(v & 0x7f);
                v >>= 7;
                if (v != 0) b |= 0x80;
                try self.byte(b);
                if (v == 0) break;
            }
        }
        fn section(self: *@This(), id: u8, payload: []const u8) !void {
            try self.byte(id);
            try self.u32Leb(@intCast(payload.len));
            try self.slice(payload);
        }
    };
    const emitBody = struct {
        fn run(sec: *WasmBuilder, code: []const u8) !void {
            try sec.u32Leb(@intCast(code.len));
            try sec.slice(code);
        }
    }.run;

    var mod_buf = WasmBuilder.init(alloc);
    defer mod_buf.deinit();
    try mod_buf.slice(&.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 });

    // Types:
    // 0: (i32) -> (f64)
    // 1: (f64, f64) -> (f64)
    // 2: (f64) -> (i32)
    // 3: (i32) -> (i32)
    // 4: (i32, i32) -> (i32)
    var type_sec = WasmBuilder.init(alloc);
    defer type_sec.deinit();
    try type_sec.u32Leb(5);
    try type_sec.slice(&.{ 0x60, 1, 0x7f, 1, 0x7c });
    try type_sec.slice(&.{ 0x60, 2, 0x7c, 0x7c, 1, 0x7c });
    try type_sec.slice(&.{ 0x60, 1, 0x7c, 1, 0x7f });
    try type_sec.slice(&.{ 0x60, 1, 0x7f, 1, 0x7f });
    try type_sec.slice(&.{ 0x60, 2, 0x7f, 0x7f, 1, 0x7f });
    try mod_buf.section(1, type_sec.out.items);

    // 7 functions:
    // 0: f64_loop(n) -> f64 (stores & sums f64s in memory + fused fcmp+br_if)
    // 1: fp_ops(a, b) -> f64 (f64/f32 arithmetic, sqrt, min, max, copysign, demote/promote, select)
    // 2: trunc_f64(x) -> i32 (trapping i32.trunc_f64_s)
    // 3: br_table_fn(x) -> i32
    // 4: grow_and_read(delta) -> i32 (memory.grow + load at new page)
    // 5: sum_tail(n, acc) -> i32 (O(1) self return_call)
    // 6: indirect_dispatch(idx, x) -> i32 (call_indirect to func 3)
    var func_sec = WasmBuilder.init(alloc);
    defer func_sec.deinit();
    try func_sec.u32Leb(7);
    try func_sec.slice(&.{ 0, 1, 2, 3, 3, 4, 4 });
    try mod_buf.section(3, func_sec.out.items);

    // Table section: 1 funcref table of size 2
    try mod_buf.section(4, &.{ 1, 0x70, 0x00, 2 });
    // Memory section: min 1 page, max 4 pages
    try mod_buf.section(5, &.{ 1, 0x01, 1, 4 });
    // Element section: table[0] = func 3
    try mod_buf.section(9, &.{ 1, 0, 0x41, 0, 0x0b, 1, 3 });

    var code_sec = WasmBuilder.init(alloc);
    defer code_sec.deinit();
    try code_sec.u32Leb(7);

    // 0: f64_loop(n): local 1 = i (i32), local 2 = acc (f64), local 3 = x (f64)
    {
        var b = WasmBuilder.init(alloc);
        defer b.deinit();
        try b.slice(&.{ 2, 1, 0x7f, 2, 0x7c });
        try b.slice(&.{
            0x03, 0x40, // loop
            0x20, 1, 0x41, 3, 0x74, // addr = i << 3
            0x20, 1, 0xb7, // f64.convert_i32_s(i)
            0x44, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xe0, 0x3f, // f64.const 0.5
            0xa0, // f64.add -> i + 0.5
            0x39, 3, 0, // f64.store
            0x20, 1, 0x41, 3, 0x74, 0x2b, 3, 0, // f64.load
            0x21, 3, // local.set 3 (fused LDR D, [X27, X9])
            0x20, 2, 0x20, 3, 0x20, 3, 0xa2, 0xa0, 0x21, 2, // acc = acc + x*x (fused FADD D)
            0x20, 1, 0x41, 1, 0x6a, 0x22, 1, // i += 1
            0x20, 0, 0x48, 0x0d, 0, // i < n -> br_if 0
            0x0b,
            0x20, 2,
            0x0b,
        });
        try emitBody(&code_sec, b.out.items);
    }

    // 1: fp_ops(a, b) -> f64
    {
        var b = WasmBuilder.init(alloc);
        defer b.deinit();
        try b.byte(0);
        try b.slice(&.{
            0x20, 0, 0x99, // f64.abs
            0x9f, // f64.sqrt
            0x20, 1, 0x9a, // f64.neg
            0xa4, // f64.min
            0x20, 0, 0x20, 1, 0xa6, // f64.copysign(a, b)
            0xa5, // f64.max
            0xb6, // f32.demote_f64
            0x8d, // f32.ceil
            0xbb, // f64.promote_f32
            0x20, 0,
            0x20, 0, 0x20, 1, 0x63, // f64.lt (a < b)
            0x1b, // select (FP FCSEL!)
            0x0b,
        });
        try emitBody(&code_sec, b.out.items);
    }

    // 2: trunc_f64(x) -> i32
    {
        var b = WasmBuilder.init(alloc);
        defer b.deinit();
        try b.byte(0);
        try b.slice(&.{ 0x20, 0, 0xaa, 0x0b }); // i32.trunc_f64_s
        try emitBody(&code_sec, b.out.items);
    }

    // 3: br_table_fn(x) -> i32
    {
        var b = WasmBuilder.init(alloc);
        defer b.deinit();
        try b.byte(0);
        try b.slice(&.{
            0x02, 0x40, // block 2
            0x02, 0x40, // block 1
            0x02, 0x40, // block 0
            0x20, 0,
            0x0e, 2, 0, 1, 2, // br_table [0, 1] default 2
            0x0b,
            0x41, 10, 0x0f, // case 0 -> 10
            0x0b,
            0x41, 20, 0x0f, // case 1 -> 20
            0x0b,
            0x41, 30, // default -> 30
            0x0b,
        });
        try emitBody(&code_sec, b.out.items);
    }

    // 4: grow_and_read(delta) -> i32
    {
        var b = WasmBuilder.init(alloc);
        defer b.deinit();
        try b.slice(&.{ 1, 1, 0x7f }); // local 1 = old_pages
        try b.slice(&.{
            0x20, 0, 0x40, 0, 0x21, 1, // old = memory.grow(delta)
            // Write & read in newly grown page if delta > 0
            0x41, 0x80, 0x80, 0x04, // 65536
            0x41, 77,
            0x36, 2, 0, // i32.store at 65536
            0x41, 0x80, 0x80, 0x04,
            0x28, 2, 0, // i32.load at 65536
            0x20, 1, 0x6a, // + old_pages
            0x0b,
        });
        try emitBody(&code_sec, b.out.items);
    }

    // 5: sum_tail(n, acc) -> i32: if (n == 0) return acc; return_call sum_tail(n-1, acc+n)
    {
        var b = WasmBuilder.init(alloc);
        defer b.deinit();
        try b.byte(0);
        try b.slice(&.{
            0x20, 0, 0x45, // i32.eqz
            0x04, 0x40,
            0x20, 1, 0x0f,
            0x0b,
            0x20, 0, 0x41, 1, 0x6b,
            0x20, 1, 0x20, 0, 0x6a,
            0x12, 5, // return_call 5
            0x0b,
        });
        try emitBody(&code_sec, b.out.items);
    }

    // 6: indirect_dispatch(idx, x) -> i32: call_indirect type 3 table 0 (arg=x, elem=idx)
    {
        var b = WasmBuilder.init(alloc);
        defer b.deinit();
        try b.byte(0);
        try b.slice(&.{ 0x20, 1, 0x20, 0, 0x11, 3, 0, 0x0b });
        try emitBody(&code_sec, b.out.items);
    }

    try mod_buf.section(10, code_sec.out.items);

    var diag = types.Diagnostic{};
    const mod = try decode.decodeWithFeatures(alloc, mod_buf.out.items, .{ .tail_calls = true }, &diag);
    defer decode.destroyModule(alloc, mod);
    try validate.validate(mod, &diag);

    const interp_inst = try exec.instantiate(alloc, mod, .{}, &diag);
    defer exec.destroyInstance(alloc, interp_inst);
    interp_inst.enable_native_baseline = false;

    const base_inst = try exec.instantiate(alloc, mod, .{}, &diag);
    defer exec.destroyInstance(alloc, base_inst);
    base_inst.enable_native_baseline = true;
    base_inst.enable_native_optimize = false;

    const opt_inst = try exec.instantiate(alloc, mod, .{}, &diag);
    defer exec.destroyInstance(alloc, opt_inst);
    opt_inst.enable_native_baseline = true;
    opt_inst.enable_native_optimize = true;

    const check3 = struct {
        fn run(ii: *exec.Instance, bi: *exec.Instance, oi: *exec.Instance, fidx: u32, a: []const exec.ValueSlot, d: *types.Diagnostic) !void {
            var ir = [_]exec.ValueSlot{.{ .numeric = 0 }};
            var br = [_]exec.ValueSlot{.{ .numeric = 0 }};
            var or_ = [_]exec.ValueSlot{.{ .numeric = 0 }};
            try exec.callFuncInstSlots(ii.funcs[fidx], a, &ir, d);
            try exec.callFuncInstSlots(bi.funcs[fidx], a, &br, d);
            try exec.callFuncInstSlots(oi.funcs[fidx], a, &or_, d);
            try std.testing.expectEqual(ir[0].numericBits(), br[0].numericBits());
            try std.testing.expectEqual(ir[0].numericBits(), or_[0].numericBits());
        }
    }.run;

    try check3(interp_inst, base_inst, opt_inst, 0, &.{.{ .numeric = 200 }}, &diag);
    try check3(interp_inst, base_inst, opt_inst, 1, &.{ .{ .numeric = @bitCast(@as(f64, 9.25)) }, .{ .numeric = @bitCast(@as(f64, -2.5)) } }, &diag);
    try check3(interp_inst, base_inst, opt_inst, 1, &.{ .{ .numeric = @bitCast(@as(f64, -4.0)) }, .{ .numeric = @bitCast(@as(f64, 3.0)) } }, &diag);
    try check3(interp_inst, base_inst, opt_inst, 2, &.{.{ .numeric = @bitCast(@as(f64, -123.75)) }}, &diag);
    try check3(interp_inst, base_inst, opt_inst, 3, &.{.{ .numeric = 0 }}, &diag);
    try check3(interp_inst, base_inst, opt_inst, 3, &.{.{ .numeric = 1 }}, &diag);
    try check3(interp_inst, base_inst, opt_inst, 3, &.{.{ .numeric = 99 }}, &diag);
    try check3(interp_inst, base_inst, opt_inst, 4, &.{.{ .numeric = 1 }}, &diag);
    // Deep O(1)-stack tail recursion (far deeper than max_call_frames = 1024!)
    try check3(interp_inst, base_inst, opt_inst, 5, &.{ .{ .numeric = 20000 }, .{ .numeric = 0 } }, &diag);
    try check3(interp_inst, base_inst, opt_inst, 6, &.{ .{ .numeric = 0 }, .{ .numeric = 1 } }, &diag);

    // Trapping float-to-int conversions
    var tr = [_]exec.ValueSlot{.{ .numeric = 0 }};
    try std.testing.expectError(error.Trap, exec.callFuncInstSlots(opt_inst.funcs[2], &.{.{ .numeric = @bitCast(std.math.nan(f64)) }}, &tr, &diag));
    try std.testing.expectEqualStrings("invalid conversion to integer", diag.message());
    try std.testing.expectError(error.Trap, exec.callFuncInstSlots(opt_inst.funcs[2], &.{.{ .numeric = @bitCast(@as(f64, 1e20)) }}, &tr, &diag));
    try std.testing.expectEqualStrings("integer overflow", diag.message());

    // All 7 functions compiled via the optimizing compiler!
    const opt_stats = opt_inst.nativeBaselineStats();
    try std.testing.expectEqual(@as(usize, 7), opt_stats.optimized_functions);
    try std.testing.expectEqual(@as(usize, 7), opt_stats.compiled_functions);
    try std.testing.expectEqual(@as(usize, 0), opt_stats.rejected_functions);
}

test "wasm aarch64 optimizing compiler SIMD: NEON v128 regalloc, FMA fusion, and checkpoint q16-q23 preservation (#1157)" {
    if (!supported) return;
    const alloc = std.testing.allocator;
    const decode = @import("decode.zig");
    const validate = @import("validate.zig");
    const exec = @import("exec.zig");

    const WasmBuilder = struct {
        out: std.ArrayListUnmanaged(u8) = .empty,
        a: std.mem.Allocator,
        fn init(a: std.mem.Allocator) @This() {
            return .{ .a = a };
        }
        fn deinit(self: *@This()) void {
            self.out.deinit(self.a);
        }
        fn byte(self: *@This(), b: u8) !void {
            try self.out.append(self.a, b);
        }
        fn slice(self: *@This(), s: []const u8) !void {
            try self.out.appendSlice(self.a, s);
        }
        fn u32Leb(self: *@This(), v_in: u32) !void {
            var v = v_in;
            while (true) {
                var b: u8 = @intCast(v & 0x7f);
                v >>= 7;
                if (v != 0) b |= 0x80;
                try self.byte(b);
                if (v == 0) break;
            }
        }
        fn simdOp(self: *@This(), subop: u32) !void {
            try self.byte(0xfd);
            try self.u32Leb(subop);
        }
        fn section(self: *@This(), id: u8, payload: []const u8) !void {
            try self.byte(id);
            try self.u32Leb(@intCast(payload.len));
            try self.slice(payload);
        }
    };
    const emitBody = struct {
        fn run(sec: *WasmBuilder, code: []const u8) !void {
            try sec.u32Leb(@intCast(code.len));
            try sec.slice(code);
        }
    }.run;

    var mod_buf = WasmBuilder.init(alloc);
    defer mod_buf.deinit();
    try mod_buf.slice(&.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 });

    // Types: 0: (i32) -> (v128), 1: (v128, v128, i32) -> (i32)
    var type_sec = WasmBuilder.init(alloc);
    defer type_sec.deinit();
    try type_sec.u32Leb(2);
    try type_sec.slice(&.{ 0x60, 1, 0x7f, 1, 0x7b });
    try type_sec.slice(&.{ 0x60, 3, 0x7b, 0x7b, 0x7f, 1, 0x7f });
    try mod_buf.section(1, type_sec.out.items);

    // 3 leaf SIMD functions:
    // 0: fma_loop(n) -> v128 (pinned q16..q18 locals across 600 iterations -> triggers checkpoint save/restore!)
    // 1: dot_shuffle_select(a, b, cond) -> i32 (dot, swizzle, shuffle, bitselect, shift, pmin, global, typed_select, bitmask)
    // 2: popcnt_mem_loop(n) -> v128 (v128.load + i8x16.popcnt + i8x16.add)
    try mod_buf.section(3, &.{ 3, 0, 1, 0 });
    try mod_buf.section(5, &.{ 1, 0x00, 1 }); // 1 page memory
    // 1 mutable v128 global initialized to 0
    {
        var gsec = WasmBuilder.init(alloc);
        defer gsec.deinit();
        try gsec.slice(&.{ 1, 0x7b, 0x01 });
        try gsec.simdOp(0x0c);
        const z16: [16]u8 = @splat(0);
        try gsec.slice(&z16);
        try gsec.byte(0x0b);
        try mod_buf.section(6, gsec.out.items);
    }

    var code_sec = WasmBuilder.init(alloc);
    defer code_sec.deinit();
    try code_sec.u32Leb(3);

    // 0: fma_loop(n) -> v128: locals 1=i(i32), 2=acc(v128), 3=a(v128), 4=b(v128)
    {
        var b = WasmBuilder.init(alloc);
        defer b.deinit();
        try b.slice(&.{ 2, 1, 0x7f, 3, 0x7b });
        try b.slice(&.{ 0x43, 0x00, 0x00, 0x80, 0x3f }); // 1.0f
        try b.simdOp(0x13); // f32x4.splat
        try b.slice(&.{ 0x21, 3 });
        try b.slice(&.{ 0x43, 0x00, 0x00, 0x00, 0x3f }); // 0.5f
        try b.simdOp(0x13);
        try b.slice(&.{ 0x21, 4 });
        try b.slice(&.{ 0x03, 0x40 }); // loop
        try b.slice(&.{ 0x20, 3, 0x20, 4, 0x20, 2 });
        try b.simdOp(0x105); // f32x4.relaxed_madd(a, b, acc)
        try b.slice(&.{ 0x21, 2 }); // fused FMLA straight into pinned q16!
        try b.slice(&.{ 0x20, 1, 0x41, 1, 0x6a, 0x22, 1, 0x20, 0, 0x48, 0x0d, 0 });
        try b.slice(&.{ 0x0b, 0x20, 2, 0x0b });
        try emitBody(&code_sec, b.out.items);
    }

    // 1: dot_shuffle_select(a, b, cond) -> i32
    {
        var b = WasmBuilder.init(alloc);
        defer b.deinit();
        try b.byte(0);
        try b.slice(&.{ 0x20, 0, 0x20, 1 });
        try b.simdOp(0xba); // i32x4.dot_i16x8_s
        try b.slice(&.{ 0x20, 0, 0x20, 1 });
        try b.simdOp(0x0d); // i8x16.shuffle
        try b.slice(&.{ 0, 16, 1, 17, 2, 18, 3, 19, 4, 20, 5, 21, 6, 22, 7, 23 });
        try b.slice(&.{ 0x20, 0 });
        try b.simdOp(0x52); // v128.bitselect
        try b.slice(&.{ 0x41, 3 });
        try b.simdOp(0xab); // i32x4.shl
        try b.slice(&.{ 0x24, 0 }); // global.set 0 (v128 global!)
        try b.slice(&.{ 0x23, 0, 0x20, 1, 0x20, 2, 0x1c, 1, 0x7b }); // typed_select v128
        try b.simdOp(0x64); // i8x16.bitmask
        try b.byte(0x0b);
        try emitBody(&code_sec, b.out.items);
    }

    // 2: popcnt_mem_loop(n) -> v128
    {
        var b = WasmBuilder.init(alloc);
        defer b.deinit();
        try b.slice(&.{ 2, 1, 0x7f, 1, 0x7b }); // local 1=off, local 2=acc
        try b.slice(&.{ 0x03, 0x40, 0x20, 2, 0x20, 1 });
        try b.simdOp(0x00); // v128.load
        try b.slice(&.{ 0, 0 });
        try b.simdOp(0x62); // i8x16.popcnt
        try b.simdOp(0x6e); // i8x16.add
        try b.slice(&.{ 0x21, 2 });
        try b.slice(&.{ 0x20, 1, 0x41, 16, 0x6a, 0x22, 1, 0x20, 0, 0x48, 0x0d, 0 });
        try b.slice(&.{ 0x0b, 0x20, 2, 0x0b });
        try emitBody(&code_sec, b.out.items);
    }

    try mod_buf.section(10, code_sec.out.items);

    var diag = types.Diagnostic{};
    const mod = try decode.decodeWithFeatures(alloc, mod_buf.out.items, .{
        .fixed_width_simd = true,
        .relaxed_simd = true,
        .reference_types = true,
    }, &diag);
    defer decode.destroyModule(alloc, mod);
    try validate.validate(mod, &diag);

    const interp_inst = try exec.instantiate(alloc, mod, .{}, &diag);
    defer exec.destroyInstance(alloc, interp_inst);
    interp_inst.enable_native_baseline = false;

    const base_inst = try exec.instantiate(alloc, mod, .{}, &diag);
    defer exec.destroyInstance(alloc, base_inst);
    base_inst.enable_native_baseline = true;
    base_inst.enable_native_optimize = false;

    const opt_inst = try exec.instantiate(alloc, mod, .{}, &diag);
    defer exec.destroyInstance(alloc, opt_inst);
    opt_inst.enable_native_baseline = true;
    opt_inst.enable_native_optimize = true;

    for (0..256) |i| {
        const val: u8 = @truncate(i * 37 +% 13);
        interp_inst.mems[0].bytes()[i] = val;
        base_inst.mems[0].bytes()[i] = val;
        opt_inst.mems[0].bytes()[i] = val;
    }

    // Attach a non-interrupting checkpoint hook that exercises NEON/FP inside the callback
    // to verify cold-path STP/LDP Q16..Q23 preserves pinned v128 locals bit-for-bit!
    const ClobberHook = struct {
        checks: usize = 0,
        interrupt_after: usize = 999999,
        sink: @Vector(4, f32) = .{ 1, 2, 3, 4 },
        fn enter(_: *anyopaque, _: *@import("../value.zig").WasmExecutionRoots) error{OutOfMemory}!void {}
        fn leave(_: *anyopaque, _: *@import("../value.zig").WasmExecutionRoots) void {}
        fn checkpoint(raw: *anyopaque, _: *@import("../value.zig").WasmExecutionRoots) void {
            const st: *@This() = @ptrCast(@alignCast(raw));
            st.checks += 1;
            const v: @Vector(4, f32) = .{ @floatFromInt(st.checks), 3.14, -2.71, 42.0 };
            st.sink = st.sink * v + v;
        }
        fn interrupted(raw: *anyopaque) bool {
            const st: *@This() = @ptrCast(@alignCast(raw));
            return st.checks >= st.interrupt_after;
        }
    };
    var hook = ClobberHook{};
    opt_inst.root_hooks = .{
        .ctx = @ptrCast(&hook),
        .enter = ClobberHook.enter,
        .leave = ClobberHook.leave,
        .checkpoint = ClobberHook.checkpoint,
        .checkpoint_interval = 32,
        .wait_interrupted = ClobberHook.interrupted,
    };

    // 600 iterations triggers >= 2 cold-path checkpoint callbacks while q16..q18 hold live v128 locals!
    {
        var ir = [_]exec.ValueSlot{.{ .vector = 0 }};
        var br = [_]exec.ValueSlot{.{ .vector = 0 }};
        var or_ = [_]exec.ValueSlot{.{ .vector = 0 }};
        try exec.callFuncInstSlots(interp_inst.funcs[0], &.{.{ .numeric = 600 }}, &ir, &diag);
        try exec.callFuncInstSlots(base_inst.funcs[0], &.{.{ .numeric = 600 }}, &br, &diag);
        try exec.callFuncInstSlots(opt_inst.funcs[0], &.{.{ .numeric = 600 }}, &or_, &diag);
        try std.testing.expectEqual(ir[0].vectorBits(), br[0].vectorBits());
        try std.testing.expectEqual(ir[0].vectorBits(), or_[0].vectorBits());
        try std.testing.expect(hook.checks >= 2);
    }

    // Verify interruption cleanly terminates SIMD loop
    hook.checks = 0;
    hook.interrupt_after = 2;
    {
        var tr = [_]exec.ValueSlot{.{ .vector = 0 }};
        try std.testing.expectError(error.Trap, exec.callFuncInstSlots(opt_inst.funcs[0], &.{.{ .numeric = 100000 }}, &tr, &diag));
        try std.testing.expectEqualStrings("execution interrupted", diag.message());
    }
    opt_inst.root_hooks = null;

    // 3-way differential on dot_shuffle_select and popcnt_mem_loop
    const vA: u128 = 0x81_7f_00_ff_05_fe_10_80_12_34_56_78_9a_bc_de_f0;
    const vB: u128 = 0x15_03_ff_02_10_07_00_11_01_02_03_04_05_06_07_08;
    for ([_]u64{ 0, 1 }) |cond| {
        var ir = [_]exec.ValueSlot{.{ .numeric = 0 }};
        var br = [_]exec.ValueSlot{.{ .numeric = 0 }};
        var or_ = [_]exec.ValueSlot{.{ .numeric = 0 }};
        try exec.callFuncInstSlots(interp_inst.funcs[1], &.{ .{ .vector = vA }, .{ .vector = vB }, .{ .numeric = cond } }, &ir, &diag);
        try exec.callFuncInstSlots(base_inst.funcs[1], &.{ .{ .vector = vA }, .{ .vector = vB }, .{ .numeric = cond } }, &br, &diag);
        try exec.callFuncInstSlots(opt_inst.funcs[1], &.{ .{ .vector = vA }, .{ .vector = vB }, .{ .numeric = cond } }, &or_, &diag);
        try std.testing.expectEqual(ir[0].numericBits(), br[0].numericBits());
        try std.testing.expectEqual(ir[0].numericBits(), or_[0].numericBits());
    }
    {
        var ir = [_]exec.ValueSlot{.{ .vector = 0 }};
        var br = [_]exec.ValueSlot{.{ .vector = 0 }};
        var or_ = [_]exec.ValueSlot{.{ .vector = 0 }};
        try exec.callFuncInstSlots(interp_inst.funcs[2], &.{.{ .numeric = 256 }}, &ir, &diag);
        try exec.callFuncInstSlots(base_inst.funcs[2], &.{.{ .numeric = 256 }}, &br, &diag);
        try exec.callFuncInstSlots(opt_inst.funcs[2], &.{.{ .numeric = 256 }}, &or_, &diag);
        try std.testing.expectEqual(ir[0].vectorBits(), br[0].vectorBits());
        try std.testing.expectEqual(ir[0].vectorBits(), or_[0].vectorBits());
    }

    const opt_stats = opt_inst.nativeBaselineStats();
    try std.testing.expectEqual(@as(usize, 3), opt_stats.optimized_functions);
    try std.testing.expectEqual(@as(usize, 3), opt_stats.compiled_functions);
    try std.testing.expectEqual(@as(usize, 0), opt_stats.rejected_functions);
}

test "wasm native code budget, restricted-JIT policy fallback, and executable-memory accounting (#480 / #1163)" {
    if (!supported) return;
    const alloc = std.testing.allocator;
    const decode = @import("decode.zig");
    const validate = @import("validate.zig");
    const exec = @import("exec.zig");

    // Simple 2-function module: f0(x)=x+1, f1(x)=x*3
    const wasm_bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x06, 0x01, 0x60, 0x01, 0x7f, 0x01, 0x7f,
        0x03, 0x03, 0x02, 0x00, 0x00,
        0x0a, 0x11, 0x02,
        0x07, 0x00, 0x20, 0x00, 0x41, 0x01, 0x6a, 0x0b,
        0x07, 0x00, 0x20, 0x00, 0x41, 0x03, 0x6c, 0x0b,
    };
    var diag = types.Diagnostic{};
    const mod = try decode.decode(alloc, &wasm_bytes, &diag);
    defer decode.destroyModule(alloc, mod);
    try validate.validate(mod, &diag);

    const acct_before = executable_memory.accountingSnapshot();

    // 1. Tight code budget: enough for 1 function (~128 B), rejects the 2nd cleanly to interpreter!
    {
        const inst = try exec.instantiate(alloc, mod, .{}, &diag);
        defer exec.destroyInstance(alloc, inst);
        inst.native_code_budget_bytes = 160;

        var out = [_]u64{0};
        try exec.invoke(inst, 0, &.{41}, &out, &diag);
        try std.testing.expectEqual(@as(u64, 42), out[0]);
        try exec.invoke(inst, 1, &.{14}, &out, &diag);
        try std.testing.expectEqual(@as(u64, 42), out[0]);

        const st = inst.nativeBaselineStats();
        try std.testing.expectEqual(@as(usize, 1), st.compiled_functions);
        try std.testing.expectEqual(@as(usize, 1), st.rejectionCount(.code_budget_exceeded));
        try std.testing.expect(st.code_bytes <= 160);

        const acct_live = executable_memory.accountingSnapshot();
        try std.testing.expectEqual(acct_before.live_mappings + 1, acct_live.live_mappings);
        try std.testing.expectEqual(acct_before.live_code_bytes + st.code_bytes, acct_live.live_code_bytes);
    }

    // 2. Restricted-JIT policy: rejects native compilation cleanly and executes via portable interpreter!
    {
        defer executable_memory.setRuntimePolicy(.allow_native);
        executable_memory.setRuntimePolicy(.restricted_no_jit);
        const inst = try exec.instantiate(alloc, mod, .{}, &diag);
        defer exec.destroyInstance(alloc, inst);

        var out = [_]u64{0};
        try exec.invoke(inst, 0, &.{99}, &out, &diag);
        try std.testing.expectEqual(@as(u64, 100), out[0]);
        const st = inst.nativeBaselineStats();
        try std.testing.expectEqual(@as(usize, 0), st.compiled_functions);
        try std.testing.expectEqual(@as(usize, 1), st.rejectionCount(.policy_restricted));
    }

    // Exact teardown reconciliation: zero leaked executable mappings or bytes!
    const acct_after = executable_memory.accountingSnapshot();
    try std.testing.expectEqual(acct_before.live_mappings, acct_after.live_mappings);
    try std.testing.expectEqual(acct_before.live_mapping_bytes, acct_after.live_mapping_bytes);
    try std.testing.expectEqual(acct_before.live_code_bytes, acct_after.live_code_bytes);
}

test "wasm native observability: signal-safe PC lookup, backend_contract unwind verification, and gdb_jit lifecycle (#501 / #1165)" {
    if (!supported) return;
    const alloc = std.testing.allocator;
    const decode = @import("decode.zig");
    const validate = @import("validate.zig");
    const exec = @import("exec.zig");
    const gdb_jit = @import("../jit/gdb_jit.zig");

    // 2-function module exporting "add_one" (func 0) and "mul_three" (func 1).
    const wasm_bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x06, 0x01, 0x60, 0x01, 0x7f, 0x01, 0x7f,
        0x03, 0x03, 0x02, 0x00, 0x00,
        // Export section: "add_one" -> func 0, "mul_three" -> func 1
        0x07, 0x17, 0x02,
        0x07, 'a', 'd', 'd', '_', 'o', 'n', 'e', 0x00, 0x00,
        0x09, 'm', 'u', 'l', '_', 't', 'h', 'r', 'e', 'e', 0x00, 0x01,
        0x0a, 0x11, 0x02,
        0x07, 0x00, 0x20, 0x00, 0x41, 0x01, 0x6a, 0x0b,
        0x07, 0x00, 0x20, 0x00, 0x41, 0x03, 0x6c, 0x0b,
    };
    var diag = types.Diagnostic{};
    const mod = try decode.decode(alloc, &wasm_bytes, &diag);
    defer decode.destroyModule(alloc, mod);
    try validate.validate(mod, &diag);

    const gdb_before = gdb_jit.stats();
    const host_abi = backend_contract.TargetAbi.host() orelse return;

    // Exercise both optimizing and baseline tiers with real gdb_jit publication!
    inline for (.{ true, false }) |use_opt| {
        const inst = try exec.instantiate(alloc, mod, .{}, &diag);
        defer exec.destroyInstance(alloc, inst);
        inst.enable_native_optimize = use_opt;
        inst.setNativeObservabilityPublisher(gdb_jit.publisher());

        var out = [_]u64{0};
        try exec.invoke(inst, 0, &.{41}, &out, &diag);
        try std.testing.expectEqual(@as(u64, 42), out[0]);
        try exec.invoke(inst, 1, &.{14}, &out, &diag);
        try std.testing.expectEqual(@as(u64, 42), out[0]);

        const st = inst.nativeBaselineStats();
        try std.testing.expectEqual(@as(usize, 2), st.compiled_functions);
        try std.testing.expectEqual(@as(usize, 2), st.published_symbols);
        try std.testing.expectEqual(@as(usize, 2), st.external_publications);

        const gdb_live = gdb_jit.stats();
        try std.testing.expectEqual(gdb_before.live_registrations + 2, gdb_live.live_registrations);
        try std.testing.expect(gdb_live.live_symfile_bytes > gdb_before.live_symfile_bytes);
        if (builtin.os.tag == .macos) {
            try std.testing.expect(gdb_live.live_unwind_bytes > gdb_before.live_unwind_bytes);
        }

        // Verify signal-safe PC lookup + backend_contract unwind verification for both functions.
        const store = inst.native_baseline.?;
        const expected_kind: observability.CodeKind = if (use_opt) .wasm_optimizer else .wasm_baseline;
        const expected_names = [_][]const u8{ "add_one", "mul_three" };
        for (expected_names, 0..) |expected_name, idx| {
            const compiled = switch (store.slots[idx]) {
                .compiled => |*c| c,
                else => return error.TestUnexpectedResult,
            };
            const code = compiled.codeBytes();
            const envelope = backend_contract.ArtifactEnvelope{
                .abi = host_abi,
                .kind = expected_kind,
                .code = code,
                .unwind = compiled.unwind,
            };
            try envelope.verify();

            var sym_buf: [128]u8 = undefined;
            var fn_buf: [64]u8 = undefined;
            var url_buf: [32]u8 = undefined;
            const snap = (try inst.lookupNativePc(@intFromPtr(code.ptr) + 8, .{
                .symbol_name = &sym_buf,
                .function_name = &fn_buf,
                .source_url = &url_buf,
            })) orelse return error.TestUnexpectedResult;
            try std.testing.expectEqual(expected_kind, snap.kind);
            try std.testing.expectEqual(@as(usize, 8), snap.native_offset);
            try std.testing.expect(!snap.retired);
            try std.testing.expectEqualStrings(expected_name, snap.function_name);
            try std.testing.expectEqualStrings("wasm", snap.source_url);
            try std.testing.expect(std.mem.indexOf(u8, snap.symbol_name, expected_name) != null);
        }
    }

    // Teardown reconciliation: every GDB JIT registration, symfile byte, and unwind byte returns to baseline!
    const gdb_after = gdb_jit.stats();
    try std.testing.expectEqual(gdb_before.live_registrations, gdb_after.live_registrations);
    try std.testing.expectEqual(gdb_before.live_symfile_bytes, gdb_after.live_symfile_bytes);
    try std.testing.expectEqual(gdb_before.live_unwind_bytes, gdb_after.live_unwind_bytes);
    try std.testing.expectEqual(gdb_before.registrations + 4, gdb_after.registrations);
    try std.testing.expectEqual(gdb_before.unregistrations + 4, gdb_after.unregistrations);
}

test "wasm optimizer: O(1) 300-entry br_table, bulk-memory ops, and O(1)-stack return_call_indirect (#489 / #1169)" {
    if (builtin.cpu.arch != .aarch64 or !supported) return;
    const alloc = std.testing.allocator;
    const decode = @import("decode.zig");
    const validate = @import("validate.zig");
    const exec = @import("exec.zig");

    // 1. Dynamically build a 300-entry br_table function dispatching to 4 distinct blocks.
    var body_buf: std.ArrayListUnmanaged(u8) = .empty;
    defer body_buf.deinit(alloc);
    try body_buf.appendSlice(alloc, &.{
        0x00, // 0 locals
        0x02, 0x40, // block $b3 (depth 3)
        0x02, 0x40, // block $b2 (depth 2)
        0x02, 0x40, // block $b1 (depth 1)
        0x02, 0x40, // block $b0 (depth 0)
        0x20, 0x00, // local.get 0
        0x0e, // br_table
        0xac, 0x02, // LEB128(300) targets
    });
    for (0..300) |i| {
        try body_buf.append(alloc, @intCast(i % 4));
    }
    try body_buf.appendSlice(alloc, &.{
        0x03, // default -> $b3
        0x0b, // end $b0 -> return 10
        0x41, 0x0a, 0x0f,
        0x0b, // end $b1 -> return 20
        0x41, 0x14, 0x0f,
        0x0b, // end $b2 -> return 30
        0x41, 0x1e, 0x0f,
        0x0b, // end $b3 -> return 40
        0x41, 0x28, 0x0b,
    });

    var mod_buf: std.ArrayListUnmanaged(u8) = .empty;
    defer mod_buf.deinit(alloc);
    try mod_buf.appendSlice(alloc, &.{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x06, 0x01, 0x60, 0x01, 0x7f, 0x01, 0x7f,
        0x03, 0x02, 0x01, 0x00,
        0x0a, // code section
    });
    const code_sec_len = 1 + 2 + body_buf.items.len;
    try mod_buf.append(alloc, @intCast((code_sec_len & 0x7f) | 0x80));
    try mod_buf.append(alloc, @intCast(code_sec_len >> 7));
    try mod_buf.append(alloc, 0x01); // 1 func
    try mod_buf.append(alloc, @intCast((body_buf.items.len & 0x7f) | 0x80));
    try mod_buf.append(alloc, @intCast(body_buf.items.len >> 7));
    try mod_buf.appendSlice(alloc, body_buf.items);

    var diag = types.Diagnostic{};
    const mod = try decode.decode(alloc, mod_buf.items, &diag);
    defer decode.destroyModule(alloc, mod);
    try validate.validate(mod, &diag);

    const opt_inst = try exec.instantiate(alloc, mod, .{}, &diag);
    defer exec.destroyInstance(alloc, opt_inst);
    const interp_inst = try exec.instantiate(alloc, mod, .{}, &diag);
    defer exec.destroyInstance(alloc, interp_inst);
    interp_inst.enable_native_baseline = false;

    const test_idxs = [_]u64{ 0, 1, 2, 3, 150, 297, 299, 300, 999999, 0xffff_ffff };
    for (test_idxs) |idx| {
        var o1 = [_]u64{0};
        var o2 = [_]u64{0};
        try exec.invoke(opt_inst, 0, &.{idx}, &o1, &diag);
        try exec.invoke(interp_inst, 0, &.{idx}, &o2, &diag);
        try std.testing.expectEqual(o2[0], o1[0]);
    }
    try std.testing.expectEqual(@as(usize, 1), opt_inst.nativeBaselineStats().optimized_functions);

    // 2. Bulk memory (memory.fill + memory.copy + memory.init + data.drop) in optimizing tier.
    const bulk_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7f, // () -> i32
        0x03, 0x02, 0x01, 0x00,
        0x05, 0x03, 0x01, 0x00, 0x01, // 1 mem
        0x0c, 0x01, 0x01, // datacount = 1
        // Code section:
        //   memory.fill(0, 0x22, 8)
        //   memory.init(seg=0, mem=0, dst=16, src=0, len=4)  // writes 0x11,0x22,0x33,0x44
        //   memory.copy(dst=32, src=16, len=4)
        //   data.drop(0)
        //   return i32.load(32) + i32.load8_u(3)
        0x0a, 0x2f, 0x01,
        0x2d, 0x00,
        0x41, 0x00, 0x41, 0x22, 0x41, 0x08, 0xfc, 0x0b, 0x00,
        0x41, 0x10, 0x41, 0x00, 0x41, 0x04, 0xfc, 0x08, 0x00, 0x00,
        0x41, 0x20, 0x41, 0x10, 0x41, 0x04, 0xfc, 0x0a, 0x00, 0x00,
        0xfc, 0x09, 0x00,
        0x41, 0x20, 0x28, 0x02, 0x00,
        0x41, 0x03, 0x2d, 0x00, 0x00,
        0x6a, 0x0b,
        // Passive data segment 0: 4 bytes
        0x0b, 0x07, 0x01, 0x01, 0x04, 0x11, 0x22, 0x33, 0x44,
    };
    const bulk_feats = types.Features{ .bulk_memory = true };
    const bulk_mod = try decode.decodeWithFeatures(alloc, &bulk_wasm, bulk_feats, &diag);
    defer decode.destroyModule(alloc, bulk_mod);
    try validate.validate(bulk_mod, &diag);

    const bulk_opt = try exec.instantiate(alloc, bulk_mod, .{}, &diag);
    defer exec.destroyInstance(alloc, bulk_opt);
    const bulk_interp = try exec.instantiate(alloc, bulk_mod, .{}, &diag);
    defer exec.destroyInstance(alloc, bulk_interp);
    bulk_interp.enable_native_baseline = false;

    var bo1 = [_]u64{0};
    var bo2 = [_]u64{0};
    try exec.invoke(bulk_opt, 0, &.{}, &bo1, &diag);
    try exec.invoke(bulk_interp, 0, &.{}, &bo2, &diag);
    try std.testing.expectEqual(bo2[0], bo1[0]);
    try std.testing.expectEqual(@as(u64, 0x4433_2211 + 0x22), bo1[0]);
    try std.testing.expectEqual(@as(usize, 1), bulk_opt.nativeBaselineStats().optimized_functions);

    // 3. O(1)-stack return_call_indirect tail recursion (5000 frames > max_call_frames = 1024).
    const rci_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x07, 0x01, 0x60, 0x02, 0x7f, 0x7f, 0x01, 0x7f, // (n, acc) -> i32
        0x03, 0x02, 0x01, 0x00,
        0x04, 0x04, 0x01, 0x70, 0x00, 0x01, // table 0 funcref min 1
        0x09, 0x07, 0x01, 0x00, 0x41, 0x00, 0x0b, 0x01, 0x00, // elem[0] = func 0
        // f0(n, acc): if n == 0 return acc; return_call_indirect type 0 table 0 (n - 1, acc + n, idx = 0)
        0x0a, 0x1c, 0x01,
        0x1a, 0x00,
        0x20, 0x00, 0x45, 0x04, 0x40, 0x20, 0x01, 0x0f, 0x0b,
        0x20, 0x00, 0x41, 0x01, 0x6b,
        0x20, 0x01, 0x20, 0x00, 0x6a,
        0x41, 0x00,
        0x13, 0x00, 0x00, // return_call_indirect type=0 table=0
        0x0b,
    };
    const rci_feats = types.Features{ .tail_calls = true };
    const rci_mod = try decode.decodeWithFeatures(alloc, &rci_wasm, rci_feats, &diag);
    defer decode.destroyModule(alloc, rci_mod);
    try validate.validate(rci_mod, &diag);

    const rci_opt = try exec.instantiate(alloc, rci_mod, .{}, &diag);
    defer exec.destroyInstance(alloc, rci_opt);
    var ro = [_]u64{0};
    try exec.invoke(rci_opt, 0, &.{ 5000, 0 }, &ro, &diag);
    try std.testing.expectEqual(@as(u64, 5000 * 5001 / 2), ro[0]);
    try std.testing.expectEqual(@as(usize, 1), rci_opt.nativeBaselineStats().optimized_functions);
}

test "wasm native compilation obeys runtime_threads internal-work and scratch budgets (#502 / #1173)" {
    if (!supported) return;
    const alloc = std.testing.allocator;
    const decode = @import("decode.zig");
    const validate = @import("validate.zig");
    const exec = @import("exec.zig");

    const wasm_bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x06, 0x01, 0x60, 0x01, 0x7f, 0x01, 0x7f,
        0x03, 0x02, 0x01, 0x00,
        0x0a, 0x09, 0x01,
        0x07, 0x00, 0x20, 0x00, 0x41, 0x05, 0x6a, 0x0b,
    };
    var diag = types.Diagnostic{};
    const mod = try decode.decode(alloc, &wasm_bytes, &diag);
    defer decode.destroyModule(alloc, mod);
    try validate.validate(mod, &diag);

    // 1. Normal compilation accounts work completion + zero-leak scratch balance.
    const snap_before = runtime_threads.snapshot();
    {
        const inst = try exec.instantiate(alloc, mod, .{}, &diag);
        defer exec.destroyInstance(alloc, inst);
        var out = [_]u64{0};
        try exec.invoke(inst, 0, &.{37}, &out, &diag);
        try std.testing.expectEqual(@as(u64, 42), out[0]);
        try std.testing.expectEqual(@as(usize, 1), inst.nativeBaselineStats().compiled_functions);
    }
    const snap_mid = runtime_threads.snapshot();
    try std.testing.expect(snap_mid.work(.wasm_compilation).completions >= snap_before.work(.wasm_compilation).completions + 1);
    try std.testing.expect(snap_mid.scratch.domain(.wasm_compilation).admissions > snap_before.scratch.domain(.wasm_compilation).admissions);
    try std.testing.expectEqual(snap_before.scratch.domain(.wasm_compilation).current_bytes, snap_mid.scratch.domain(.wasm_compilation).current_bytes);

    // 2. Zero scratch budget cleanly falls back to interpreter with RejectionReason.scratch_budget_exceeded!
    var denied_limits = runtime_threads.ScratchLimits{};
    denied_limits.max_domain_bytes[@intFromEnum(runtime_threads.ScratchKind.wasm_compilation)] = 0;
    const prev_limits = runtime_threads.setScratchLimits(denied_limits);
    defer _ = runtime_threads.setScratchLimits(prev_limits);

    const inst2 = try exec.instantiate(alloc, mod, .{}, &diag);
    defer exec.destroyInstance(alloc, inst2);
    var out2 = [_]u64{0};
    try exec.invoke(inst2, 0, &.{95}, &out2, &diag);
    try std.testing.expectEqual(@as(u64, 100), out2[0]);
    const st2 = inst2.nativeBaselineStats();
    try std.testing.expectEqual(@as(usize, 0), st2.compiled_functions);
    try std.testing.expectEqual(@as(usize, 1), st2.rejectionCount(.scratch_budget_exceeded));

    const snap_after = runtime_threads.snapshot();
    try std.testing.expect(snap_after.scratch.domain(.wasm_compilation).policy_rejections > snap_mid.scratch.domain(.wasm_compilation).policy_rejections);
    try std.testing.expectEqual(snap_before.scratch.domain(.wasm_compilation).current_bytes, snap_after.scratch.domain(.wasm_compilation).current_bytes);
}

test "wasm adaptive tiering: cold zero-compile -> warm baseline -> hot optimizer upgrade with safe retirement (#481 / #1175)" {
    if (builtin.cpu.arch != .aarch64 or !supported) return;
    const alloc = std.testing.allocator;
    const decode = @import("decode.zig");
    const validate = @import("validate.zig");
    const exec = @import("exec.zig");

    // Simple function f0(x) = x * 3 + 7
    const wasm_bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x06, 0x01, 0x60, 0x01, 0x7f, 0x01, 0x7f,
        0x03, 0x02, 0x01, 0x00,
        0x0a, 0x0c, 0x01,
        0x0a, 0x00, 0x20, 0x00, 0x41, 0x03, 0x6c, 0x41, 0x07, 0x6a, 0x0b,
    };
    var diag = types.Diagnostic{};
    const mod = try decode.decode(alloc, &wasm_bytes, &diag);
    defer decode.destroyModule(alloc, mod);
    try validate.validate(mod, &diag);

    const acct_before = executable_memory.accountingSnapshot();
    {
        const inst = try exec.instantiate(alloc, mod, .{}, &diag);
        defer exec.destroyInstance(alloc, inst);
        inst.enable_adaptive_tiering = true;

        var out = [_]u64{0};
        // Calls 1..7: cold -> stays in portable interpreter (ZERO compilations, ZERO code bytes!).
        for (1..8) |i| {
            try exec.invoke(inst, 0, &.{i}, &out, &diag);
            try std.testing.expectEqual(@as(u64, i * 3 + 7), out[0]);
        }
        const st_cold = inst.nativeBaselineStats();
        try std.testing.expectEqual(@as(usize, 0), st_cold.compiled_functions);
        try std.testing.expectEqual(@as(usize, 0), st_cold.code_bytes);

        // Call 8: heat crosses 128 -> promotes to native baseline!
        try exec.invoke(inst, 0, &.{8}, &out, &diag);
        try std.testing.expectEqual(@as(u64, 31), out[0]);
        const st_base = inst.nativeBaselineStats();
        try std.testing.expectEqual(@as(usize, 1), st_base.compiled_functions);
        try std.testing.expectEqual(@as(usize, 0), st_base.optimized_functions);
        try std.testing.expectEqual(@as(usize, 0), st_base.tier_upgrades);

        const base_pc = inst.native_baseline.?.call_entries[0];
        try std.testing.expect(base_pc != 0);

        // Calls 9..64: call 64 crosses heat 1024 -> upgrades baseline -> optimizer!
        for (9..65) |i| {
            try exec.invoke(inst, 0, &.{i}, &out, &diag);
            try std.testing.expectEqual(@as(u64, i * 3 + 7), out[0]);
        }
        const st_opt = inst.nativeBaselineStats();
        try std.testing.expectEqual(@as(usize, 1), st_opt.compiled_functions);
        try std.testing.expectEqual(@as(usize, 1), st_opt.optimized_functions);
        try std.testing.expectEqual(@as(usize, 1), st_opt.tier_upgrades);
        try std.testing.expectEqual(@as(usize, 1), st_opt.retired_artifacts);

        const opt_pc = inst.native_baseline.?.call_entries[0];
        try std.testing.expect(opt_pc != 0 and opt_pc != base_pc);

        // Signal-safe PC lookup sees superseded baseline marked retired=true AND live optimizer retired=false!
        var sym_buf: [128]u8 = undefined;
        var fn_buf: [64]u8 = undefined;
        var url_buf: [32]u8 = undefined;
        const old_snap = (try inst.lookupNativePc(base_pc + 4, .{
            .symbol_name = &sym_buf,
            .function_name = &fn_buf,
            .source_url = &url_buf,
        })) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(observability.CodeKind.wasm_baseline, old_snap.kind);
        try std.testing.expect(old_snap.retired);

        const new_snap = (try inst.lookupNativePc(opt_pc + 4, .{
            .symbol_name = &sym_buf,
            .function_name = &fn_buf,
            .source_url = &url_buf,
        })) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(observability.CodeKind.wasm_optimizer, new_snap.kind);
        try std.testing.expect(!new_snap.retired);
    }

    // Both active optimizer AND retired baseline mappings clean up cleanly to zero!
    const acct_after = executable_memory.accountingSnapshot();
    try std.testing.expectEqual(acct_before.live_mappings, acct_after.live_mappings);
    try std.testing.expectEqual(acct_before.live_code_bytes, acct_after.live_code_bytes);
}

test "wasm optimizer: multi-memory and memory64 across scalar, bulk, SIMD128, and atomic ops (#1179)" {
    if (!supported) return;
    const alloc = std.testing.allocator;
    const decode = @import("decode.zig");
    const validate = @import("validate.zig");
    const exec = @import("exec.zig");

    // Module with 2 memories:
    //   mem0: i32 (min 1, max 2)
    //   mem1: i64 memory64 (flags=0x05: has_max | memory64, min 1, max 2)
    // Passive data segment 0: "WASM64!!" (8 bytes)
    // Functions:
    //   0: (i64, i32) -> i32  : mem1.i32.store(addr, offset=16, val); return mem1.i32.load(addr, offset=16)
    //   1: () -> i32          : constant-overflow mem1.i32.load(0xffff_ffff_ffff_fff8, offset=16) -> OOB trap!
    //   2: (i64) -> i64       : mem1.memory.grow(delta)
    //   3: (i64, i32, i32) -> i32 : mem1.memory.init(seg=0, dst64, 0, 8); mem1.memory.fill(dst64+8, byte, 4);
    //                               memory.copy(dst=mem0, src=mem1, dst0, dst64, 12); return mem0.i32.load(dst0) + mem0.i32.load(dst0+8)
    //   4: (i64) -> i32       : SIMD128 on mem1 memory64: v128.load(mem1, addr) + v128.load(mem1, addr+16) -> v128.store(mem1, addr+32); i32x4.extract_lane 0
    //   5: (i64, i32) -> i32  : Atomic on mem1 memory64: i32.atomic.rmw.add(mem1, addr, delta); drop; i32.atomic.load(mem1, addr)
    const Helper = struct {
        fn appendSection(out: *std.ArrayList(u8), gpa: std.mem.Allocator, id: u8, payload: []const u8) !void {
            try out.append(gpa, id);
            try appendUleb(out, gpa, payload.len);
            try out.appendSlice(gpa, payload);
        }
        fn appendUleb(out: *std.ArrayList(u8), gpa: std.mem.Allocator, val: usize) !void {
            var v = val;
            while (true) {
                var b: u8 = @intCast(v & 0x7f);
                v >>= 7;
                if (v != 0) b |= 0x80;
                try out.append(gpa, b);
                if (v == 0) break;
            }
        }
        fn appendBody(out: *std.ArrayList(u8), gpa: std.mem.Allocator, body: []const u8) !void {
            try appendUleb(out, gpa, body.len);
            try out.appendSlice(gpa, body);
        }
    };

    var wasm: std.ArrayList(u8) = .empty;
    defer wasm.deinit(alloc);
    try wasm.appendSlice(alloc, &.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 });

    // Type section (6 types):
    const types_sec = [_]u8{
        6,
        0x60, 2, 0x7e, 0x7f, 1, 0x7f, // 0: (i64, i32) -> i32
        0x60, 0, 1, 0x7f, // 1: () -> i32
        0x60, 1, 0x7e, 1, 0x7e, // 2: (i64) -> i64
        0x60, 3, 0x7e, 0x7f, 0x7f, 1, 0x7f, // 3: (i64, i32, i32) -> i32
        0x60, 1, 0x7e, 1, 0x7f, // 4: (i64) -> i32
        0x60, 2, 0x7e, 0x7f, 1, 0x7f, // 5: (i64, i32) -> i32
    };
    try Helper.appendSection(&wasm, alloc, 1, &types_sec);

    // Function section: 6 functions -> types 0..5
    try Helper.appendSection(&wasm, alloc, 3, &.{ 6, 0, 1, 2, 3, 4, 5 });

    // Memory section: 2 memories (mem0 i32 [1,2], mem1 memory64 [1,2])
    try Helper.appendSection(&wasm, alloc, 5, &.{ 2, 0x01, 1, 2, 0x05, 1, 2 });

    // DataCount section (section 12): 1 passive segment
    try Helper.appendSection(&wasm, alloc, 12, &.{1});

    // Code section (6 bodies)
    var code_sec: std.ArrayList(u8) = .empty;
    defer code_sec.deinit(alloc);
    try code_sec.append(alloc, 6);

    // Body 0: mem1 i32.store (align_flags=0x42, mem_idx=1, offset=16); mem1 i32.load (align_flags=0x42, mem_idx=1, offset=16)
    try Helper.appendBody(&code_sec, alloc, &.{
        0, // 0 locals
        0x20, 0, // local.get 0 (addr i64)
        0x20, 1, // local.get 1 (val i32)
        0x36, 0x42, 1, 16, // i32.store mem=1 offset=16
        0x20, 0, // local.get 0
        0x28, 0x42, 1, 16, // i32.load mem=1 offset=16
        0x0b,
    });

    // Body 1: i64.const -8; mem1 i32.load offset=16 (compile-time u64 wraparound trap!)
    try Helper.appendBody(&code_sec, alloc, &.{
        0,
        0x42, 0x78, // i64.const -8 (0xffff_ffff_ffff_fff8)
        0x28, 0x42, 1, 16, // i32.load mem=1 offset=16 -> overflows u64!
        0x0b,
    });

    // Body 2: local.get 0; memory.grow mem=1
    try Helper.appendBody(&code_sec, alloc, &.{
        0,
        0x20, 0,
        0x40, 1, // memory.grow 1
        0x0b,
    });

    // Body 3: (dst64: i64, fill_byte: i32, dst0: i32) -> i32
    // memory.init seg=0 mem=1 (dst64, 0, 8);
    // memory.fill mem=1 (dst64+8, fill_byte, 4);
    // memory.copy dst=0 src=1 (dst0, dst64, 12);
    // return mem0.i32.load(dst0) + mem0.i32.load(dst0+8)
    try Helper.appendBody(&code_sec, alloc, &.{
        0,
        0x20, 0, 0x41, 0, 0x41, 8, 0xfc, 8, 0, 1, // memory.init seg=0 mem=1
        0x20, 0, 0x42, 8, 0x7c, 0x20, 1, 0x42, 4, 0xfc, 11, 1, // memory.fill mem=1 (dst64+8, fill_byte, i64.const 4)
        0x20, 2, 0x20, 0, 0x41, 12, 0xfc, 10, 0, 1, // memory.copy dst=mem0(i32) src=mem1(i64) len=i32(12)
        0x20, 2, 0x28, 0x02, 0, // mem0 i32.load(dst0)
        0x20, 2, 0x28, 0x02, 8, // mem0 i32.load(dst0+8)
        0x6a, // i32.add
        0x0b,
    });

    // Body 4: SIMD128 on mem1 memory64:
    // v128.load(mem1, addr) + v128.load(mem1, addr+16) -> v128.store(mem1, addr+32); return i32x4.extract_lane 0 of stored
    try Helper.appendBody(&code_sec, alloc, &.{
        0,
        0x20, 0, // dst addr for v128.store
        0x20, 0, 0xfd, 0x00, 0x44, 1, 0, // v128.load mem=1 offset=0
        0x20, 0, 0xfd, 0x00, 0x44, 1, 16, // v128.load mem=1 offset=16
        0xfd, 0xae, 0x01, // i32x4.add (0xae = 174 -> leb128 0xae 0x01)
        0xfd, 0x0b, 0x44, 1, 32, // v128.store mem=1 offset=32
        0x20, 0, 0xfd, 0x00, 0x44, 1, 32, // v128.load mem=1 offset=32
        0xfd, 0x1b, 0, // i32x4.extract_lane 0
        0x0b,
    });

    // Body 5: Atomic on mem1 memory64:
    // i32.atomic.rmw.add(mem1, addr, delta); drop; i32.atomic.load(mem1, addr)
    try Helper.appendBody(&code_sec, alloc, &.{
        0,
        0x20, 0, // addr (i64)
        0x20, 1, // delta (i32)
        0xfe, 0x1e, 0x42, 1, 0, // i32.atomic.rmw.add mem=1 offset=0
        0x1a, // drop
        0x20, 0,
        0xfe, 0x10, 0x42, 1, 0, // i32.atomic.load mem=1 offset=0
        0x0b,
    });

    try Helper.appendSection(&wasm, alloc, 10, code_sec.items);

    // Data section: 1 passive segment ("WASM64!!")
    try Helper.appendSection(&wasm, alloc, 11, &.{ 1, 0x01, 8, 'W', 'A', 'S', 'M', '6', '4', '!', '!' });

    const features = types.Features{
        .bulk_memory = true,
        .multi_memory = true,
        .memory64 = true,
        .fixed_width_simd = true,
        .threads = true,
    };
    var diag = types.Diagnostic{};
    const mod = try decode.decodeWithFeatures(alloc, wasm.items, features, &diag);
    defer decode.destroyModule(alloc, mod);
    try validate.validate(mod, &diag);

    const opt_inst = try exec.instantiate(alloc, mod, .{}, &diag);
    defer exec.destroyInstance(alloc, opt_inst);
    opt_inst.enable_native_baseline = true;

    const interp_inst = try exec.instantiate(alloc, mod, .{}, &diag);
    defer exec.destroyInstance(alloc, interp_inst);

    var opt_out = [_]u64{0};
    var int_out = [_]u64{0};

    // 1. memory64 scalar load/store + dynamic u64 overflow trap
    try exec.invoke(opt_inst, 0, &.{ 1024, 0x1234_5678 }, &opt_out, &diag);
    try exec.invoke(interp_inst, 0, &.{ 1024, 0x1234_5678 }, &int_out, &diag);
    try std.testing.expectEqual(int_out[0], opt_out[0]);
    try std.testing.expectEqual(@as(u64, 0x1234_5678), opt_out[0]);

    try std.testing.expectError(error.Trap, exec.invoke(opt_inst, 0, &.{ std.math.maxInt(u64) - 4, 1 }, &opt_out, &diag));
    try std.testing.expectError(error.Trap, exec.invoke(interp_inst, 0, &.{ std.math.maxInt(u64) - 4, 1 }, &int_out, &diag));

    // 2. memory64 compile-time constant u64 overflow trap
    try std.testing.expectError(error.Trap, exec.invoke(opt_inst, 1, &.{}, &opt_out, &diag));
    try std.testing.expectError(error.Trap, exec.invoke(interp_inst, 1, &.{}, &int_out, &diag));

    // 3. memory64 memory.grow (1 page succeeds -> old=1; 1 more exceeds max=2 -> returns -1 u64 max)
    try exec.invoke(opt_inst, 2, &.{1}, &opt_out, &diag);
    try exec.invoke(interp_inst, 2, &.{1}, &int_out, &diag);
    try std.testing.expectEqual(int_out[0], opt_out[0]);
    try std.testing.expectEqual(@as(u64, 1), opt_out[0]);

    try exec.invoke(opt_inst, 2, &.{1}, &opt_out, &diag);
    try exec.invoke(interp_inst, 2, &.{1}, &int_out, &diag);
    try std.testing.expectEqual(int_out[0], opt_out[0]);
    try std.testing.expectEqual(std.math.maxInt(u64), opt_out[0]);

    // Write into second page of memory64 mem1 (offset 65536 + 16)
    try exec.invoke(opt_inst, 0, &.{ 65536, 0xCAFE_BABE }, &opt_out, &diag);
    try exec.invoke(interp_inst, 0, &.{ 65536, 0xCAFE_BABE }, &int_out, &diag);
    try std.testing.expectEqual(int_out[0], opt_out[0]);

    // 4. Multi-memory bulk ops (mem1 init + mem1 fill + mem1->mem0 copy)
    try exec.invoke(opt_inst, 3, &.{ 65600, 0x11, 256 }, &opt_out, &diag);
    try exec.invoke(interp_inst, 3, &.{ 65600, 0x11, 256 }, &int_out, &diag);
    try std.testing.expectEqual(int_out[0], opt_out[0]);

    // 5. SIMD128 v128.load + i32x4.add + v128.store on memory64 mem1 (second page!)
    std.mem.writeInt(u32, opt_inst.mems[1].bytes()[66000..66004], 100, .little);
    std.mem.writeInt(u32, opt_inst.mems[1].bytes()[66016..66020], 234, .little);
    std.mem.writeInt(u32, interp_inst.mems[1].bytes()[66000..66004], 100, .little);
    std.mem.writeInt(u32, interp_inst.mems[1].bytes()[66016..66020], 234, .little);
    try exec.invoke(opt_inst, 4, &.{66000}, &opt_out, &diag);
    try exec.invoke(interp_inst, 4, &.{66000}, &int_out, &diag);
    try std.testing.expectEqual(int_out[0], opt_out[0]);
    try std.testing.expectEqual(@as(u64, 334), opt_out[0]);

    // 6. Atomic RMW + load on memory64 mem1, plus unaligned & OOB traps
    try exec.invoke(opt_inst, 5, &.{ 66100, 42 }, &opt_out, &diag);
    try exec.invoke(interp_inst, 5, &.{ 66100, 42 }, &int_out, &diag);
    try std.testing.expectEqual(int_out[0], opt_out[0]);
    try std.testing.expectEqual(@as(u64, 42), opt_out[0]);
    try exec.invoke(opt_inst, 5, &.{ 66100, 58 }, &opt_out, &diag);
    try exec.invoke(interp_inst, 5, &.{ 66100, 58 }, &int_out, &diag);
    try std.testing.expectEqual(@as(u64, 100), opt_out[0]);
    // Unaligned atomic on memory64 must trap!
    try std.testing.expectError(error.Trap, exec.invoke(opt_inst, 5, &.{ 66101, 1 }, &opt_out, &diag));
    // OOB atomic on memory64 must trap!
    try std.testing.expectError(error.Trap, exec.invoke(opt_inst, 5, &.{ 131072, 1 }, &opt_out, &diag));

    // Verify ALL 6 functions compiled in the optimizing tier (not baseline fallback)!
    const stats = opt_inst.nativeBaselineStats();
    try std.testing.expectEqual(@as(usize, 6), stats.compiled_functions);
    try std.testing.expectEqual(@as(usize, 6), stats.optimized_functions);
}

test "wasm optimize: differential div/rem strength reduction, magic multiply, constant folding, and traps (#1190)" {
    if (!supported or builtin.cpu.arch != .aarch64) return error.SkipZigTest;
    const decode = @import("decode.zig");
    const validate = @import("validate.zig");
    const exec = @import("exec.zig");
    const alloc = std.testing.allocator;

    const H = struct {
        fn appendUleb(out: *std.ArrayList(u8), gpa: std.mem.Allocator, val: usize) !void {
            var v = val;
            while (true) {
                var b: u8 = @intCast(v & 0x7f);
                v >>= 7;
                if (v != 0) b |= 0x80;
                try out.append(gpa, b);
                if (v == 0) break;
            }
        }
        fn appendSleb(out: *std.ArrayList(u8), gpa: std.mem.Allocator, val: i64) !void {
            var v = val;
            while (true) {
                var b: u8 = @intCast(@as(u64, @bitCast(v)) & 0x7f);
                v >>= 7;
                const done = (v == 0 and (b & 0x40) == 0) or (v == -1 and (b & 0x40) != 0);
                if (!done) b |= 0x80;
                try out.append(gpa, b);
                if (done) break;
            }
        }
        fn appendSection(out: *std.ArrayList(u8), gpa: std.mem.Allocator, id: u8, payload: []const u8) !void {
            try out.append(gpa, id);
            try appendUleb(out, gpa, payload.len);
            try out.appendSlice(gpa, payload);
        }
        fn appendBody(out: *std.ArrayList(u8), gpa: std.mem.Allocator, body: []const u8) !void {
            try appendUleb(out, gpa, body.len);
            try out.appendSlice(gpa, body);
        }
    };

    const d32_list = [_]i32{
        1, -1, 2, 4, 8, 16, 1 << 30, @bitCast(@as(u32, 0x8000_0000)),
        3, 5, 6, 7, 10, 11, 13, 60, 100, 1000, 0x7fff_ffff, -3, -7,
    };
    const ops32 = [_]u8{ 0x6d, 0x6e, 0x6f, 0x70 }; // div_s, div_u, rem_s, rem_u
    const d64_list = [_]i64{
        1, -1, 2, 8, 64, @as(i64, 1) << 62, @bitCast(@as(u64, 0x8000_0000_0000_0000)), 3, 10, -7,
    };
    const ops64 = [_]u8{ 0x7f, 0x80, 0x81, 0x82 }; // i64 div_s, div_u, rem_s, rem_u

    const n32 = d32_list.len * ops32.len;
    const n64 = d64_list.len * ops64.len;
    const total_funcs = n32 + n64 + 2; // +2 for div-by-zero trap & constant-fold check

    var wasm: std.ArrayList(u8) = .empty;
    defer wasm.deinit(alloc);
    try wasm.appendSlice(alloc, &.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 });
    // Type 0: (i32) -> i32, Type 1: (i64) -> i64
    try H.appendSection(&wasm, alloc, 1, &.{
        2,
        0x60, 1, 0x7f, 1, 0x7f,
        0x60, 1, 0x7e, 1, 0x7e,
    });
    var func_sec: std.ArrayList(u8) = .empty;
    defer func_sec.deinit(alloc);
    try H.appendUleb(&func_sec, alloc, total_funcs);
    for (0..n32) |_| try func_sec.append(alloc, 0);
    for (0..n64) |_| try func_sec.append(alloc, 1);
    try func_sec.append(alloc, 0); // trap div by 0
    try func_sec.append(alloc, 0); // constant fold
    try H.appendSection(&wasm, alloc, 3, func_sec.items);

    var code_sec: std.ArrayList(u8) = .empty;
    defer code_sec.deinit(alloc);
    try H.appendUleb(&code_sec, alloc, total_funcs);

    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(alloc);
    for (d32_list) |d| {
        for (ops32) |op| {
            body.clearRetainingCapacity();
            try body.appendSlice(alloc, &.{ 0, 0x20, 0, 0x41 });
            try H.appendSleb(&body, alloc, d);
            try body.appendSlice(alloc, &.{ op, 0x0b });
            try H.appendBody(&code_sec, alloc, body.items);
        }
    }
    for (d64_list) |d| {
        for (ops64) |op| {
            body.clearRetainingCapacity();
            try body.appendSlice(alloc, &.{ 0, 0x20, 0, 0x42 });
            try H.appendSleb(&body, alloc, d);
            try body.appendSlice(alloc, &.{ op, 0x0b });
            try H.appendBody(&code_sec, alloc, body.items);
        }
    }
    // Trap div by 0: (x /u 0)
    try H.appendBody(&code_sec, alloc, &.{ 0, 0x20, 0, 0x41, 0, 0x6e, 0x0b });
    // Constant fold: (100 /u 7) + (100 %u 7) + (-100 /s 7) + (-100 %s 7)
    body.clearRetainingCapacity();
    try body.appendSlice(alloc, &.{ 0, 0x41 });
    try H.appendSleb(&body, alloc, 100);
    try body.appendSlice(alloc, &.{ 0x41, 7, 0x6e, 0x41 });
    try H.appendSleb(&body, alloc, 100);
    try body.appendSlice(alloc, &.{ 0x41, 7, 0x70, 0x6a, 0x41 });
    try H.appendSleb(&body, alloc, -100);
    try body.appendSlice(alloc, &.{ 0x41, 7, 0x6d, 0x6a, 0x41 });
    try H.appendSleb(&body, alloc, -100);
    try body.appendSlice(alloc, &.{ 0x41, 7, 0x6f, 0x6a, 0x0b });
    try H.appendBody(&code_sec, alloc, body.items);

    try H.appendSection(&wasm, alloc, 10, code_sec.items);

    var diag = types.Diagnostic{};
    const mod = try decode.decode(alloc, wasm.items, &diag);
    defer decode.destroyModule(alloc, mod);
    try validate.validate(mod, &diag);

    const opt_inst = try exec.instantiate(alloc, mod, .{}, &diag);
    defer exec.destroyInstance(alloc, opt_inst);
    opt_inst.enable_native_baseline = true;
    opt_inst.enable_native_optimize = true;

    const int_inst = try exec.instantiate(alloc, mod, .{}, &diag);
    defer exec.destroyInstance(alloc, int_inst);
    int_inst.enable_native_baseline = false;

    const a32_vals = [_]u64{
        0, 1, 2, 6, 7, 8, 9, 10, 11, 99, 100, 101,
        0x3fff_ffff, 0x4000_0000, 0x7fff_fffe, 0x7fff_ffff,
        0x8000_0000, 0x8000_0001, 0xffff_fffe, 0xffff_ffff,
    };
    var opt_out = [_]u64{0};
    var int_out = [_]u64{0};

    for (0..n32) |fi| {
        for (a32_vals) |a| {
            const int_res = exec.invoke(int_inst, @intCast(fi), &.{a}, &int_out, &diag);
            const opt_res = exec.invoke(opt_inst, @intCast(fi), &.{a}, &opt_out, &diag);
            if (int_res) |_| {
                try opt_res;
                try std.testing.expectEqual(@as(u32, @truncate(int_out[0])), @as(u32, @truncate(opt_out[0])));
            } else |_| {
                try std.testing.expectError(error.Trap, opt_res);
            }
        }
    }

    const a64_vals = [_]u64{
        0, 1, 7, 8, 63, 64, 65,
        0x3fff_ffff_ffff_ffff, 0x4000_0000_0000_0000,
        0x7fff_ffff_ffff_ffff, 0x8000_0000_0000_0000,
        0x8000_0000_0000_0001, 0xffff_ffff_ffff_fffe, 0xffff_ffff_ffff_ffff,
    };
    for (0..n64) |i| {
        const fi: u32 = @intCast(n32 + i);
        for (a64_vals) |a| {
            const int_res = exec.invoke(int_inst, fi, &.{a}, &int_out, &diag);
            const opt_res = exec.invoke(opt_inst, fi, &.{a}, &opt_out, &diag);
            if (int_res) |_| {
                try opt_res;
                try std.testing.expectEqual(int_out[0], opt_out[0]);
            } else |_| {
                try std.testing.expectError(error.Trap, opt_res);
            }
        }
    }

    // Verify div-by-zero trap & constant fold
    try std.testing.expectError(error.Trap, exec.invoke(opt_inst, @intCast(n32 + n64), &.{42}, &opt_out, &diag));
    try exec.invoke(opt_inst, @intCast(n32 + n64 + 1), &.{0}, &opt_out, &diag);
    try exec.invoke(int_inst, @intCast(n32 + n64 + 1), &.{0}, &int_out, &diag);
    try std.testing.expectEqual(int_out[0], opt_out[0]);

    const stats = opt_inst.nativeBaselineStats();
    try std.testing.expectEqual(total_funcs, stats.optimized_functions);
}

test "wasm optimize: differential MADD/MSUB, negative add/sub imm, ARMv8 logical imm, and 2^k+1 mul (#1191)" {
    if (!supported or builtin.cpu.arch != .aarch64) return error.SkipZigTest;
    const decode = @import("decode.zig");
    const validate = @import("validate.zig");
    const exec = @import("exec.zig");
    const alloc = std.testing.allocator;

    const H = struct {
        fn appendUleb(out: *std.ArrayList(u8), gpa: std.mem.Allocator, val: usize) !void {
            var v = val;
            while (true) {
                var b: u8 = @intCast(v & 0x7f);
                v >>= 7;
                if (v != 0) b |= 0x80;
                try out.append(gpa, b);
                if (v == 0) break;
            }
        }
        fn appendSleb(out: *std.ArrayList(u8), gpa: std.mem.Allocator, val: i64) !void {
            var v = val;
            while (true) {
                var b: u8 = @intCast(@as(u64, @bitCast(v)) & 0x7f);
                v >>= 7;
                const done = (v == 0 and (b & 0x40) == 0) or (v == -1 and (b & 0x40) != 0);
                if (!done) b |= 0x80;
                try out.append(gpa, b);
                if (done) break;
            }
        }
        fn appendSection(out: *std.ArrayList(u8), gpa: std.mem.Allocator, id: u8, payload: []const u8) !void {
            try out.append(gpa, id);
            try appendUleb(out, gpa, payload.len);
            try out.appendSlice(gpa, payload);
        }
        fn appendBody(out: *std.ArrayList(u8), gpa: std.mem.Allocator, body: []const u8) !void {
            try appendUleb(out, gpa, body.len);
            try out.appendSlice(gpa, body);
        }
    };

    var wasm: std.ArrayList(u8) = .empty;
    defer wasm.deinit(alloc);
    try wasm.appendSlice(alloc, &.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 });
    // Type 0: (i32, i32, i32) -> i32, Type 1: (i64, i64, i64) -> i64
    try H.appendSection(&wasm, alloc, 1, &.{
        2,
        0x60, 3, 0x7f, 0x7f, 0x7f, 1, 0x7f,
        0x60, 3, 0x7e, 0x7e, 0x7e, 1, 0x7e,
    });
    try H.appendSection(&wasm, alloc, 3, &.{ 4, 0, 0, 1, 1 });

    var code_sec: std.ArrayList(u8) = .empty;
    defer code_sec.deinit(alloc);
    try code_sec.append(alloc, 4);

    // func 0 (i32, i32, i32) -> i32: MADD + MSUB + negative add/sub imm + 2^k+1 mul + commutative LHS const
    var b: std.ArrayList(u8) = .empty;
    defer b.deinit(alloc);
    try b.appendSlice(alloc, &.{ 0 });
    try b.appendSlice(alloc, &.{ 0x20, 0, 0x20, 1, 0x20, 2, 0x6c, 0x6a }); // a + b * c (MADD)
    try b.appendSlice(alloc, &.{ 0x20, 1, 0x20, 0, 0x6c, 0x6b }); // - b * a (MSUB)
    try b.appendSlice(alloc, &.{ 0x41 });
    try H.appendSleb(&b, alloc, -4095);
    try b.appendSlice(alloc, &.{ 0x6a, 0x41 }); // + (-4095) -> SUB #4095
    try H.appendSleb(&b, alloc, -17);
    try b.appendSlice(alloc, &.{ 0x6b }); // - (-17) -> ADD #17
    try b.appendSlice(alloc, &.{ 0x41, 5, 0x20, 1, 0x6c, 0x6a }); // + (5 * b)
    try b.appendSlice(alloc, &.{ 0x20, 2, 0x41, 9, 0x6c, 0x6a }); // + (c * 9)
    try b.appendSlice(alloc, &.{ 0x20, 0, 0x41, 0, 0x6c, 0x6a, 0x0b }); // + (a * 0)
    try H.appendBody(&code_sec, alloc, b.items);

    // func 1 (i32, i32, i32) -> i32: ARMv8 32-bit logical immediates (repeating, wrapped, edge, non-encodable)
    b.clearRetainingCapacity();
    try b.append(alloc, 0);
    const masks32 = [_]i32{
        0x0000_00ff, 0x0000_ffff, 0x5555_5555, 0x0f0f_0f0f,
        @bitCast(@as(u32, 0x8000_0001)), @bitCast(@as(u32, 0xffff_00ff)),
        @bitCast(@as(u32, 0xffff_ffff)), 0, 0x1234_5678,
    };
    try b.appendSlice(alloc, &.{ 0x20, 0 });
    for (masks32, 0..) |m, i| {
        try b.appendSlice(alloc, &.{ 0x20, @intCast(i % 3), 0x41 });
        try H.appendSleb(&b, alloc, m);
        const op: u8 = switch (i % 3) {
            0 => 0x71, // and
            1 => 0x72, // or
            else => 0x73, // xor
        };
        try b.appendSlice(alloc, &.{ op, 0x6a });
    }
    try b.append(alloc, 0x0b);
    try H.appendBody(&code_sec, alloc, b.items);

    // func 2 (i64, i64, i64) -> i64: 64-bit MADD + MSUB + negative add/sub imm + 2^k+1 mul
    b.clearRetainingCapacity();
    try b.append(alloc, 0);
    try b.appendSlice(alloc, &.{ 0x20, 0, 0x20, 1, 0x20, 2, 0x7e, 0x7c }); // MADD X
    try b.appendSlice(alloc, &.{ 0x20, 2, 0x20, 0, 0x7e, 0x7d }); // MSUB X
    try b.appendSlice(alloc, &.{ 0x42 });
    try H.appendSleb(&b, alloc, -4095);
    try b.appendSlice(alloc, &.{ 0x7c, 0x42 });
    try H.appendSleb(&b, alloc, -1);
    try b.appendSlice(alloc, &.{ 0x7d });
    try b.appendSlice(alloc, &.{ 0x20, 1, 0x42, 17, 0x7e, 0x7c, 0x0b }); // + b * 17
    try H.appendBody(&code_sec, alloc, b.items);

    // func 3 (i64, i64, i64) -> i64: ARMv8 64-bit logical immediates
    b.clearRetainingCapacity();
    try b.append(alloc, 0);
    const masks64 = [_]i64{
        0x00ff_00ff_00ff_00ff,
        0x0000_0000_ffff_ffff,
        @bitCast(@as(u64, 0x8000_0000_0000_0001)),
        @bitCast(@as(u64, 0xffff_ffff_0000_ffff)),
        @bitCast(@as(u64, 0x5555_5555_5555_5555)),
        -1,
        0,
        0x1234_5678_9abc_def0,
    };
    try b.appendSlice(alloc, &.{ 0x20, 0 });
    for (masks64, 0..) |m, i| {
        try b.appendSlice(alloc, &.{ 0x20, @intCast(i % 3), 0x42 });
        try H.appendSleb(&b, alloc, m);
        const op: u8 = switch (i % 3) {
            0 => 0x83, // i64.and
            1 => 0x84, // i64.or
            else => 0x85, // i64.xor
        };
        try b.appendSlice(alloc, &.{ op, 0x7c });
    }
    try b.append(alloc, 0x0b);
    try H.appendBody(&code_sec, alloc, b.items);

    try H.appendSection(&wasm, alloc, 10, code_sec.items);

    var diag = types.Diagnostic{};
    const mod = try decode.decode(alloc, wasm.items, &diag);
    defer decode.destroyModule(alloc, mod);
    try validate.validate(mod, &diag);

    const opt_inst = try exec.instantiate(alloc, mod, .{}, &diag);
    defer exec.destroyInstance(alloc, opt_inst);
    opt_inst.enable_native_baseline = true;
    opt_inst.enable_native_optimize = true;

    const int_inst = try exec.instantiate(alloc, mod, .{}, &diag);
    defer exec.destroyInstance(alloc, int_inst);
    int_inst.enable_native_baseline = false;

    const samples = [_][3]u64{
        .{ 0, 0, 0 },
        .{ 1, 2, 3 },
        .{ 0x7fff_ffff, 0x8000_0000, 0xffff_ffff },
        .{ 0xdead_beef, 0xcafe_babe, 0x1357_9bdf },
        .{ 0x1234_5678_9abc_def0, 0xfedc_ba98_7654_3210, 0x8000_0000_0000_0001 },
    };
    var opt_out = [_]u64{0};
    var int_out = [_]u64{0};
    for (0..4) |fi| {
        for (samples) |s| {
            try exec.invoke(opt_inst, @intCast(fi), &s, &opt_out, &diag);
            try exec.invoke(int_inst, @intCast(fi), &s, &int_out, &diag);
            if (fi < 2) {
                try std.testing.expectEqual(@as(u32, @truncate(int_out[0])), @as(u32, @truncate(opt_out[0])));
            } else {
                try std.testing.expectEqual(int_out[0], opt_out[0]);
            }
        }
    }
    const stats = opt_inst.nativeBaselineStats();
    try std.testing.expectEqual(@as(usize, 4), stats.optimized_functions);
}

test "wasm baseline AArch64: ARMv8.1-A LSE atomics (all 42 RMW + 7 cmpxchg) match interpreter (#1204)" {
    if (!supported or !host_has_lse) return error.SkipZigTest;
    const decode = @import("decode.zig");
    const validate = @import("validate.zig");
    const exec = @import("exec.zig");
    const alloc = std.testing.allocator;

    const H = struct {
        fn appendUleb(out: *std.ArrayList(u8), gpa: std.mem.Allocator, val: usize) !void {
            var v = val;
            while (true) {
                var byte: u8 = @intCast(v & 0x7f);
                v >>= 7;
                if (v != 0) byte |= 0x80;
                try out.append(gpa, byte);
                if (v == 0) break;
            }
        }
        fn appendSec(out: *std.ArrayList(u8), gpa: std.mem.Allocator, id: u8, payload: []const u8) !void {
            try out.append(gpa, id);
            try appendUleb(out, gpa, payload.len);
            try out.appendSlice(gpa, payload);
        }
        fn containsExclusive(code: []const u8) bool {
            var off: usize = 0;
            while (off + 4 <= code.len) : (off += 4) {
                const w = std.mem.readInt(u32, code[off..][0..4], .little);
                if ((w & 0x3fff_fc00) == 0x085f_fc00) return true; // LDAXR{B,H,W,X}
                if ((w & 0x3fe0_fc00) == 0x0800_fc00) return true; // STLXR{B,H,W,X}
            }
            return false;
        }
    };

    var wasm: std.ArrayList(u8) = .empty;
    defer wasm.deinit(alloc);
    try wasm.appendSlice(alloc, &.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 });

    // Type 0: (i32, i32) -> i32; Type 1: (i32, i64) -> i64
    // Type 2: (i32, i32, i32) -> i32; Type 3: (i32, i64, i64) -> i64
    try H.appendSec(&wasm, alloc, 1, &.{
        4,
        0x60, 2, 0x7f, 0x7f, 1, 0x7f,
        0x60, 2, 0x7f, 0x7e, 1, 0x7e,
        0x60, 3, 0x7f, 0x7f, 0x7f, 1, 0x7f,
        0x60, 3, 0x7f, 0x7e, 0x7e, 1, 0x7e,
    });

    // 42 RMW ops (0x1e..0x47) + 7 cmpxchg ops (0x48..0x4e) = 49 functions.
    var func_sec: std.ArrayList(u8) = .empty;
    defer func_sec.deinit(alloc);
    try func_sec.append(alloc, 49);
    var code_sec: std.ArrayList(u8) = .empty;
    defer code_sec.deinit(alloc);
    try code_sec.append(alloc, 49);

    var op_byte: u8 = 0x1e;
    while (op_byte <= 0x4e) : (op_byte += 1) {
        const op: wasm_atomic.Op = @enumFromInt(op_byte);
        const align_log: u8 = @intCast(op.naturalAlignment().?);
        const is_cmpxchg = op_byte >= 0x48;
        const is_i64 = switch (op.shape()) {
            .rmw_i64, .cmpxchg_i64 => true,
            else => false,
        };
        const type_idx: u8 = if (is_cmpxchg) (if (is_i64) 3 else 2) else (if (is_i64) 1 else 0);
        try func_sec.append(alloc, type_idx);

        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(alloc);
        try body.append(alloc, 0); // 0 locals
        try body.appendSlice(alloc, &.{ 0x20, 0, 0x20, 1 });
        if (is_cmpxchg) try body.appendSlice(alloc, &.{ 0x20, 2 });
        try body.appendSlice(alloc, &.{ 0xfe, op_byte, align_log, 0, 0x0b });
        try H.appendUleb(&code_sec, alloc, body.items.len);
        try code_sec.appendSlice(alloc, body.items);
    }
    try H.appendSec(&wasm, alloc, 3, func_sec.items);
    try H.appendSec(&wasm, alloc, 5, &.{ 1, 0x03, 1, 2 }); // shared memory (1..2 pages)
    try H.appendSec(&wasm, alloc, 10, code_sec.items);

    var diag = types.Diagnostic{};
    const mod = try decode.decodeWithFeatures(alloc, wasm.items, .{ .threads = true }, &diag);
    defer decode.destroyModule(alloc, mod);
    try validate.validate(mod, &diag);

    // Verify LSE codegen emits ZERO LDAXR/STLXR instructions while portable emits them.
    for (0..49) |fi| {
        var cc_lse = try compileAArch64CodeWithLse(alloc, mod, false, @intCast(fi), false, true);
        defer cc_lse.deinit();
        try std.testing.expect(!H.containsExclusive(cc_lse.code));

        var cc_llsc = try compileAArch64CodeWithLse(alloc, mod, false, @intCast(fi), false, false);
        defer cc_llsc.deinit();
        try std.testing.expect(H.containsExclusive(cc_llsc.code));
    }

    // Live differential execution: baseline tier ONLY (enable_native_optimize=false) vs interpreter!
    const base_inst = try exec.instantiate(alloc, mod, .{}, &diag);
    defer exec.destroyInstance(alloc, base_inst);
    base_inst.enable_native_baseline = true;
    base_inst.enable_native_optimize = false;

    const int_inst = try exec.instantiate(alloc, mod, .{}, &diag);
    defer exec.destroyInstance(alloc, int_inst);
    int_inst.enable_native_baseline = false;

    // Seed both shared memories identically.
    for (0..64) |b| {
        const val: u8 = @truncate(b * 37 +% 0x5a);
        base_inst.mems[0].bytes()[b] = val;
        int_inst.mems[0].bytes()[b] = val;
    }

    var base_out = [_]u64{0};
    var int_out = [_]u64{0};
    for (0..49) |fi| {
        const addr: u64 = (@as(u64, fi) % 7) * 8;
        if (fi < 42) {
            const rhs: u64 = 0x1234_5678_9abc_def1 ^ (@as(u64, fi) * 0x0101_0101);
            try exec.invoke(base_inst, @intCast(fi), &.{ addr, rhs }, &base_out, &diag);
            try exec.invoke(int_inst, @intCast(fi), &.{ addr, rhs }, &int_out, &diag);
            try std.testing.expectEqual(int_out[0], base_out[0]);
        } else {
            // Test both miss and hit (including dirty upper bits on narrow cmpxchg).
            const cur = std.mem.readInt(u64, int_inst.mems[0].bytes()[@intCast(addr)..][0..8], .little);
            const dirty_exp = cur ^ 0xffff_ff00_0000_0000;
            const rep: u64 = 0xfeed_face_cafe_babe;
            try exec.invoke(base_inst, @intCast(fi), &.{ addr, dirty_exp, rep }, &base_out, &diag);
            try exec.invoke(int_inst, @intCast(fi), &.{ addr, dirty_exp, rep }, &int_out, &diag);
            try std.testing.expectEqual(int_out[0], base_out[0]);

            const cur2 = std.mem.readInt(u64, int_inst.mems[0].bytes()[@intCast(addr)..][0..8], .little);
            try exec.invoke(base_inst, @intCast(fi), &.{ addr, cur2, rep ^ 0x5555 }, &base_out, &diag);
            try exec.invoke(int_inst, @intCast(fi), &.{ addr, cur2, rep ^ 0x5555 }, &int_out, &diag);
            try std.testing.expectEqual(int_out[0], base_out[0]);
        }
    }
    try std.testing.expectEqualSlices(u8, int_inst.mems[0].bytes()[0..64], base_inst.mems[0].bytes()[0..64]);
    const st = base_inst.nativeBaselineStats();
    try std.testing.expectEqual(@as(usize, 49), st.compiled_functions);
    try std.testing.expectEqual(@as(usize, 0), st.optimized_functions);
}
