//! Owned x86-64 JavaScript optimizing-tier native compiler (#484 / #485 / #500 / #1214).
//!
//! Lowers the complete architecture-neutral `optimizer_compiler.Program` IR
//! (all 19 `OperationKind`s, straight-line, diamond `branch` with optional
//! `merge_block`, `side_exit`, `finally_dispatch`, `side_exit_branch`, OSR loop
//! topologies including `loop_region_blocks`, `loop_exit_guards`,
//! `loop_latch_guards`, `loop_branches`, moving safepoints, backedge observer,
//! invalidation polls, continuation checkpoints, and exception cleanup) across
//! all three x86-64 ABIs:
//! - `linux_x86_64` (SysV AMD64 + optional CET IBT `endbr64`)
//! - `darwin_x86_64` (SysV AMD64)
//! - `windows_x86_64` (Win64 ABI: `rcx`/`rdx` args, 32-byte shadow space, zero
//!   callee-saved `xmm6..xmm15`/`rdi`/`rsi` clobbers, and byte-exact Windows
//!   SEH `UNWIND_INFO`/`RUNTIME_FUNCTION` via `ArtifactEnvelope.publishVerified`)
//!
//! Register & frame contract (identical across SysV and Win64):
//!   rbx : `*jit.NativeFrame` (callee-saved)
//!   r12 : `frame.slots` pointer (callee-saved)
//!   r13 : `frame.scratch` pointer (callee-saved)
//!   r14 : `steps_until_checkpoint` (callee-saved, active in OSR loops)
//!   r15 : `steps_until_budget` (callee-saved, active in OSR loops)
//!   [rbp - 48]     : `moving_safepoint_countdown` (8B local slot)
//!   [rsp + 0 .. 31]: 32-byte Win64 shadow space (`sub rsp, 40`, 16B aligned)
//!   Volatile scratch: `rax, rcx, rdx, r8, r9, r10, r11` and `xmm0..xmm2`.

const std = @import("std");
const builtin = @import("builtin");

const bc = @import("../bytecode.zig");
const jit = @import("../jit.zig");
const optimizer = @import("optimizer.zig");
const ir = @import("optimizer_ir.zig");
const x86_64 = @import("x86_64.zig");
const backend_contract = @import("backend_contract.zig");
const observability = @import("native_observability.zig");
const value = @import("../value.zig");
const strcell = @import("../strcell.zig");

const Value = value.Value;
const Object = value.Object;
const ObjectStorageState = value.ObjectStorageState;
const ObjectSlotsState = value.ObjectSlotsState;
const ObjectElementsState = value.ObjectElementsState;
const ObjectColdState = value.ObjectColdState;
const StringCell = strcell.StringCell;
const DenseList = std.ArrayListUnmanaged(Value);
const Reg = x86_64.Reg;
const Xmm = x86_64.Xmm;
const Mem = x86_64.Mem;
const Condition = x86_64.Condition;
const TargetAbi = backend_contract.TargetAbi;
const MitigationPolicy = backend_contract.MitigationPolicy;
const Program = ir.Program;
const Operation = ir.Operation;
const LoopRegionTarget = ir.LoopRegionTarget;
const FinallyDispatch = ir.FinallyDispatch;

const moving_safepoint_backedge_interval: u32 = 32;

/// Frame bytes reserved after `push rbp` (8B) + 5 callee-saved GPRs (40B):
/// `sub rsp, 72` gives `rsp % 16 == 0` with 32B Win64 shadow space `[rsp+0..31]`,
/// 8B moving-safepoint counter at `[rbp - 48]`, and 4 fixed 8B spill slots at
/// `[rbp - 56 .. -80]` for preserving volatile state across C helper calls
/// (`property_write_barrier`, `array_append_guard`) without perturbing `rsp`
/// or Windows x64 SEH `UNWIND_INFO` (`UWOP_ALLOC_SMALL` supports <= 128B).
const frame_alloc_bytes: i32 = 72;

inline fn safepointCounterMem() Mem {
    return Mem.baseDisp(.rbp, -48);
}

inline fn spillMem(comptime index: u8) Mem {
    comptime std.debug.assert(index < 4);
    return Mem.baseDisp(.rbp, -56 - @as(i32, index) * 8);
}

inline fn frameMem(comptime field_name: []const u8) Mem {
    return Mem.baseDisp(.rbx, @intCast(@offsetOf(jit.NativeFrame, field_name)));
}

inline fn frameOffsetMem(byte_offset: usize) !Mem {
    const disp = std.math.cast(i32, byte_offset) orelse return error.UnsupportedChunk;
    return Mem.baseDisp(.rbx, disp);
}

inline fn slotMem(base: Reg, slot: u64) !Mem {
    const bytes = std.math.mul(u64, slot, @sizeOf(u64)) catch return error.UnsupportedChunk;
    const disp = std.math.cast(i32, bytes) orelse return error.UnsupportedChunk;
    return Mem.baseDisp(base, disp);
}

inline fn arg0Reg(abi: TargetAbi) Reg {
    return if (abi == .windows_x86_64) .rcx else .rdi;
}

inline fn arg1Reg(abi: TargetAbi) Reg {
    return if (abi == .windows_x86_64) .rdx else .rsi;
}

inline fn arg2Reg(abi: TargetAbi) Reg {
    return if (abi == .windows_x86_64) .r8 else .rdx;
}

inline fn arg3Reg(abi: TargetAbi) Reg {
    return if (abi == .windows_x86_64) .r9 else .rcx;
}

fn denseListWordOffset(comptime field: []const u8) usize {
    if (comptime std.mem.eql(u8, field, "items")) return @offsetOf(DenseList, "items");
    if (comptime std.mem.eql(u8, field, "len")) return @offsetOf(DenseList, "items") + @sizeOf([*]Value);
    if (comptime std.mem.eql(u8, field, "capacity")) return @offsetOf(DenseList, "capacity");
    @compileError("not a word the JIT reads: " ++ field);
}

inline fn objectMem(base: Reg, comptime field: []const u8) !Mem {
    return Mem.baseDisp(base, std.math.cast(i32, @offsetOf(Object, field)) orelse return error.UnsupportedChunk);
}

inline fn objectStorageMem(base: Reg, comptime field: []const u8) !Mem {
    return Mem.baseDisp(base, std.math.cast(i32, @offsetOf(ObjectStorageState, field)) orelse return error.UnsupportedChunk);
}

inline fn objectColdMem(base: Reg, comptime field: []const u8) !Mem {
    return Mem.baseDisp(base, std.math.cast(i32, @offsetOf(ObjectColdState, field)) orelse return error.UnsupportedChunk);
}

inline fn objectSlotsMem(base: Reg, comptime field: []const u8) !Mem {
    return Mem.baseDisp(base, std.math.cast(i32, @offsetOf(ObjectSlotsState, "list") + denseListWordOffset(field)) orelse return error.UnsupportedChunk);
}

inline fn objectElementsMem(base: Reg, comptime field: []const u8) !Mem {
    return Mem.baseDisp(base, std.math.cast(i32, @offsetOf(ObjectElementsState, "list") + denseListWordOffset(field)) orelse return error.UnsupportedChunk);
}

const LoopRegionPatch = struct {
    at: usize,
    target_block: u32,
};

const DirectAccess = struct {
    fallbacks: [48]usize = undefined,
    fallback_count: usize = 0,
    completions: [8]usize = undefined,
    completion_count: usize = 0,
    statuses: [4]usize = undefined,
    status_count: usize = 0,

    fn addFallback(self: *DirectAccess, br: usize) !void {
        if (self.fallback_count >= self.fallbacks.len) return error.UnsupportedChunk;
        self.fallbacks[self.fallback_count] = br;
        self.fallback_count += 1;
    }

    fn addCompletion(self: *DirectAccess, br: usize) !void {
        if (self.completion_count >= self.completions.len) return error.UnsupportedChunk;
        self.completions[self.completion_count] = br;
        self.completion_count += 1;
    }

    fn addStatus(self: *DirectAccess, br: usize) !void {
        if (self.status_count >= self.statuses.len) return error.UnsupportedChunk;
        self.statuses[self.status_count] = br;
        self.status_count += 1;
    }

    fn patchFallbacks(self: DirectAccess, asm_: *x86_64.Assembler, target: usize) !void {
        for (self.fallbacks[0..self.fallback_count]) |br| try asm_.patchRel32(br, target);
    }

    fn patchCompletions(self: DirectAccess, asm_: *x86_64.Assembler, target: usize) !void {
        for (self.completions[0..self.completion_count]) |br| try asm_.patchRel32(br, target);
    }

    fn patchStatuses(self: DirectAccess, asm_: *x86_64.Assembler, target: usize) !void {
        for (self.statuses[0..self.status_count]) |br| try asm_.patchRel32(br, target);
    }
};

/// Verified x86-64 optimizing-tier artifact prior to executable-memory publication.
pub const CompiledProgramBytes = struct {
    allocator: std.mem.Allocator,
    code: []u8,
    abi: TargetAbi,
    mitigations: MitigationPolicy,
    unwind: observability.UnwindPlan,
    native_pc_map: ?*jit.NativePcMapMetadata,
    unlowered_runtime_operations: u32,

    pub fn deinit(self: *CompiledProgramBytes) void {
        self.allocator.free(self.code);
        self.code = &.{};
        if (self.native_pc_map) |m| {
            m.destroy();
            self.native_pc_map = null;
        }
    }

    pub fn envelope(self: *const CompiledProgramBytes) backend_contract.ArtifactEnvelope {
        return .{
            .kind = .optimizer,
            .abi = self.abi,
            .mitigations = self.mitigations,
            .code = self.code,
            .unwind = self.unwind,
            .pc_locations = if (self.native_pc_map) |m| m.entries else &.{},
        };
    }
};

/// Canonicalize `f64` in `float_reg` into `dst`.
/// CRITICAL on x86-64: SSE2 arithmetic (`0.0 / 0.0`, `Inf - Inf`) produces
/// negative indefinite quiet NaN (`0xFFF8_0000_0000_0000`), which sets
/// `Value.number_box_mask` and would collide with NaN-boxed tags if stored raw!
fn emitCanonicalNumber(asm_: *x86_64.Assembler, dst: Reg, float_reg: Xmm) !void {
    try asm_.movqToGpr(dst, float_reg);
    try asm_.ucomisd(float_reg, float_reg);
    const ordered = try asm_.jccPlaceholder(.np);
    try asm_.movImm64(dst, Value.num(std.math.nan(f64)).rawBits());
    try asm_.patchRel32(ordered, asm_.position());
}

fn emitStepIncrement(asm_: *x86_64.Assembler, steps: u12) !void {
    if (steps == 0) return;
    try asm_.load64(.rax, frameMem("steps"));
    try asm_.load64(.rcx, Mem.baseDisp(.rax, 0));
    try asm_.aluImm64(.add, .rcx, @intCast(steps));
    try asm_.store64(Mem.baseDisp(.rax, 0), .rcx);
}

fn emitInvalidationPoll(asm_: *x86_64.Assembler, returns: *x86_64.ReturnBranches) !void {
    try asm_.load64(.rax, frameMem("invalidation_generation"));
    try asm_.testReg64(.rax, .rax);
    const no_owner = try asm_.jccPlaceholder(.e);
    try asm_.load64(.rcx, Mem.baseDisp(.rax, 0));
    try asm_.load64(.rdx, frameMem("expected_invalidation_generation"));
    try asm_.aluReg64(.cmp, .rcx, .rdx);
    const current = try asm_.jccPlaceholder(.e);
    try asm_.movImm32(.rax, @backingInt(jit.ExitStatus.invalidated));
    try returns.emit(asm_);
    const ok = asm_.position();
    try asm_.patchRel32(no_owner, ok);
    try asm_.patchRel32(current, ok);
}

fn emitInvalidationSideExitPoll(asm_: *x86_64.Assembler) !usize {
    try asm_.load64(.rax, frameMem("invalidation_generation"));
    try asm_.testReg64(.rax, .rax);
    const no_owner = try asm_.jccPlaceholder(.e);
    try asm_.load64(.rcx, Mem.baseDisp(.rax, 0));
    try asm_.load64(.rdx, frameMem("expected_invalidation_generation"));
    try asm_.aluReg64(.cmp, .rcx, .rdx);
    const invalidated = try asm_.jccPlaceholder(.ne);
    try asm_.patchRel32(no_owner, asm_.position());
    return invalidated;
}

fn emitMovingSafepointPoll(asm_: *x86_64.Assembler, abi: TargetAbi, deopt_index: u16, exit_ip: u32) !void {
    try asm_.load64(.rax, safepointCounterMem());
    try asm_.aluImm64(.sub, .rax, 1);
    try asm_.store64(safepointCounterMem(), .rax);
    const not_due = try asm_.jccPlaceholder(.ne);
    try asm_.movImm32(.rax, moving_safepoint_backedge_interval);
    try asm_.store64(safepointCounterMem(), .rax);
    try asm_.load64(.r10, frameMem("moving_safepoint"));
    try asm_.testReg64(.r10, .r10);
    const absent = try asm_.jccPlaceholder(.e);

    try asm_.movImm64(.rax, exit_ip);
    try asm_.store64(frameMem("exit_ip"), .rax);
    try asm_.movImm64(.rax, deopt_index);
    try asm_.store64(frameMem("deopt_index"), .rax);
    try asm_.movReg64(arg0Reg(abi), .rbx);
    try asm_.callReg(.r10);

    const done = asm_.position();
    try asm_.patchRel32(absent, done);
    try asm_.patchRel32(not_due, done);
}

fn emitBackedgeObserver(asm_: *x86_64.Assembler) !void {
    try asm_.load64(.rax, frameMem("loop_backedge_observer"));
    try asm_.testReg64(.rax, .rax);
    const absent = try asm_.jccPlaceholder(.e);
    try asm_.movImm32(.rcx, 1);
    // x86-64 TSO guarantees store-release ordering on ordinary aligned mov stores.
    try asm_.store64(Mem.baseDisp(.rax, 0), .rcx);
    try asm_.patchRel32(absent, asm_.position());
}

fn emitSideExit(
    asm_: *x86_64.Assembler,
    returns: *x86_64.ReturnBranches,
    deopt_index: u16,
    exit_ip: u32,
) !void {
    try asm_.movImm64(.rax, exit_ip);
    try asm_.store64(frameMem("exit_ip"), .rax);
    try asm_.movImm64(.rax, deopt_index);
    try asm_.store64(frameMem("deopt_index"), .rax);
    try asm_.movImm32(.rax, @backingInt(jit.ExitStatus.side_exit));
    try returns.emit(asm_);
}

fn emitFinallyDispatch(
    asm_: *x86_64.Assembler,
    returns: *x86_64.ReturnBranches,
    program: *const Program,
    dispatch: FinallyDispatch,
) !void {
    if (dispatch.deopt_index >= program.deopt_points.len or
        program.deopt_points[dispatch.deopt_index].kind != .finally_dispatch)
        return error.UnsupportedChunk;
    const point = program.deopt_points[dispatch.deopt_index];
    try asm_.movImm64(.rax, point.exit_ip);
    try asm_.store64(frameMem("exit_ip"), .rax);
    try asm_.movImm64(.rax, dispatch.deopt_index);
    try asm_.store64(frameMem("deopt_index"), .rax);
    try asm_.load64(.rax, try slotMem(.r13, dispatch.completion_value));
    try asm_.store64(frameMem("result_bits"), .rax);
    try asm_.load64(.rax, try slotMem(.r13, dispatch.completion_kind));

    const cases = [_]struct { kind: u8, status: jit.ExitStatus }{
        .{ .kind = 0, .status = .finally_normal },
        .{ .kind = 1, .status = .finally_throw },
        .{ .kind = 2, .status = .finally_return },
        .{ .kind = 3, .status = .finally_break },
        .{ .kind = 4, .status = .finally_continue },
    };
    for (cases) |case| {
        try asm_.movImm64(.rcx, Value.num(@floatFromInt(case.kind)).rawBits());
        try asm_.aluReg64(.cmp, .rax, .rcx);
        const next = try asm_.jccPlaceholder(.ne);
        try asm_.movImm32(.rax, @intCast(@backingInt(case.status)));
        try returns.emit(asm_);
        try asm_.patchRel32(next, asm_.position());
    }
    try asm_.movImm32(.rax, @backingInt(jit.ExitStatus.operation_trap));
    try returns.emit(asm_);
}

fn emitExactInt32Operand(
    asm_: *x86_64.Assembler,
    direct: *DirectAccess,
    slot: u16,
    dst: Reg,
) !void {
    try asm_.load64(.r8, try slotMem(.r13, slot));
    try asm_.movImm64(.r9, Value.number_box_mask);
    try asm_.movReg64(.r10, .r8);
    try asm_.aluReg64(.and_, .r10, .r9);
    try asm_.aluReg64(.cmp, .r10, .r9);
    try direct.addFallback(try asm_.jccPlaceholder(.e));
    try asm_.movqFromGpr(.xmm0, .r8);
    // Admit exact integers in [-2^31, 2^32-1] (union of signed i32 and unsigned u32)
    // and -0.0; low 32 bits of `dst` hold the exact JS ToInt32 bit pattern.
    try asm_.cvttsd2si64(dst, .xmm0);
    try asm_.cvtsi2sd64(.xmm1, dst);
    try asm_.ucomisd(.xmm0, .xmm1);
    try direct.addFallback(try asm_.jccPlaceholder(.p));
    try direct.addFallback(try asm_.jccPlaceholder(.ne));
    try asm_.movImm64(.r9, 0x8000_0000);
    try asm_.movReg64(.r10, dst);
    try asm_.aluReg64(.add, .r10, .r9);
    try asm_.movImm64(.r9, 0x1_7FFF_FFFF);
    try asm_.aluReg64(.cmp, .r10, .r9);
    try direct.addFallback(try asm_.jccPlaceholder(.a));
}

fn emitZeroByteObjectGuard(
    asm_: *x86_64.Assembler,
    direct: *DirectAccess,
    obj_reg: Reg,
    comptime field: []const u8,
) !void {
    try asm_.load8ZeroExt(.r10, try objectMem(obj_reg, field));
    try asm_.testReg32(.r10, .r10);
    try direct.addFallback(try asm_.jccPlaceholder(.ne));
}

fn emitDirectReadableStorageGuards(
    asm_: *x86_64.Assembler,
    direct: *DirectAccess,
    obj_reg: Reg,
) !void {
    try asm_.load64(.r10, try objectMem(obj_reg, "storage"));
    try asm_.testReg64(.r10, .r10);
    const no_storage = try asm_.jccPlaceholder(.e);

    try asm_.load64(.r11, try objectStorageMem(.r10, "c_api_object_owner"));
    try asm_.testReg64(.r11, .r11);
    try direct.addFallback(try asm_.jccPlaceholder(.ne));
    try asm_.load64(.r10, try objectStorageMem(.r10, "cold"));
    try asm_.testReg64(.r10, .r10);
    const no_cold = try asm_.jccPlaceholder(.e);

    try asm_.load8ZeroExt(.r11, try objectColdMem(.r10, "rare_tag"));
    try asm_.testReg32(.r11, .r11);
    try direct.addFallback(try asm_.jccPlaceholder(.ne));
    try asm_.load64(.r11, try objectColdMem(.r10, "accessors"));
    try asm_.testReg64(.r11, .r11);
    try direct.addFallback(try asm_.jccPlaceholder(.ne));
    try asm_.load64(.r11, try objectColdMem(.r10, "restricted_to"));
    try asm_.testReg64(.r11, .r11);
    try direct.addFallback(try asm_.jccPlaceholder(.ne));

    const done = asm_.position();
    try asm_.patchRel32(no_storage, done);
    try asm_.patchRel32(no_cold, done);
}

fn emitDirectOrdinaryObjectReadGuards(
    asm_: *x86_64.Assembler,
    direct: *DirectAccess,
    obj_reg: Reg,
    shape_dst: Reg,
) !void {
    try emitDirectReadableStorageGuards(asm_, direct, obj_reg);
    try asm_.load16ZeroExt(.r10, try objectMem(obj_reg, "behavior"));
    try asm_.testReg32(.r10, .r10);
    try direct.addFallback(try asm_.jccPlaceholder(.ne));
    try emitZeroByteObjectGuard(asm_, direct, obj_reg, "is_symbol");
    try emitZeroByteObjectGuard(asm_, direct, obj_reg, "is_bigint");
    try emitZeroByteObjectGuard(asm_, direct, obj_reg, "is_array");
    try emitZeroByteObjectGuard(asm_, direct, obj_reg, "is_arguments");
    try emitZeroByteObjectGuard(asm_, direct, obj_reg, "proxy_revoked");
    try asm_.load64(.r10, try objectMem(obj_reg, "private_data"));
    try asm_.testReg64(.r10, .r10);
    try direct.addFallback(try asm_.jccPlaceholder(.ne));
    try asm_.load64(shape_dst, try objectMem(obj_reg, "shape"));
}

const DirectNamedPropertyAccess = enum { read, write };

/// Validates `bc.ic_seqlock_enabled == 0`, checks `slot[first_input]` is an
/// ordinary `Object`, unboxes it into `obj_reg` (`.r8`), verifies all read or
/// write invariants, and loads `obj.shape` into `shape_dst` (`.r9`).
fn emitDirectPropertyGuards(
    asm_: *x86_64.Assembler,
    direct: *DirectAccess,
    descriptor: jit.NativeOperationDescriptor,
    comptime access: DirectNamedPropertyAccess,
) !void {
    try asm_.load64(.r10, frameMem("ic_seqlock_enabled"));
    try asm_.load8ZeroExt(.r10, Mem.baseDisp(.r10, 0));
    try asm_.testReg32(.r10, .r10);
    try direct.addFallback(try asm_.jccPlaceholder(.ne));

    try asm_.load64(.r8, try slotMem(.r13, descriptor.first_input));
    try asm_.movImm64(.r10, Value.boxed_kind_mask);
    try asm_.movReg64(.r11, .r8);
    try asm_.aluReg64(.and_, .r11, .r10);
    try asm_.movImm64(.r10, Value.object_kind_bits);
    try asm_.aluReg64(.cmp, .r11, .r10);
    try direct.addFallback(try asm_.jccPlaceholder(.ne));
    try asm_.movImm64(.r10, Value.boxed_payload_mask);
    try asm_.aluReg64(.and_, .r8, .r10);

    if (access == .read) {
        try emitDirectOrdinaryObjectReadGuards(asm_, direct, .r8, .r9);
        return;
    }

    // Writes must consult attribute overrides (writable) and accessors in
    // `storage.cold` plus C-API hooks in `storage.c_api_object_owner`.
    try asm_.load64(.r10, try objectMem(.r8, "storage"));
    try asm_.testReg64(.r10, .r10);
    const no_storage = try asm_.jccPlaceholder(.e);
    try asm_.load64(.r11, try objectStorageMem(.r10, "c_api_object_owner"));
    try asm_.testReg64(.r11, .r11);
    try direct.addFallback(try asm_.jccPlaceholder(.ne));
    try asm_.load64(.r11, try objectStorageMem(.r10, "cold"));
    try asm_.testReg64(.r11, .r11);
    try direct.addFallback(try asm_.jccPlaceholder(.ne));
    try asm_.patchRel32(no_storage, asm_.position());

    try asm_.load16ZeroExt(.r10, try objectMem(.r8, "behavior"));
    try asm_.testReg32(.r10, .r10);
    try direct.addFallback(try asm_.jccPlaceholder(.ne));
    try emitZeroByteObjectGuard(asm_, direct, .r8, "is_symbol");
    try emitZeroByteObjectGuard(asm_, direct, .r8, "is_bigint");
    try emitZeroByteObjectGuard(asm_, direct, .r8, "is_array");
    try emitZeroByteObjectGuard(asm_, direct, .r8, "is_arguments");
    try emitZeroByteObjectGuard(asm_, direct, .r8, "proxy_revoked");
    try asm_.load64(.r10, try objectMem(.r8, "private_data"));
    try asm_.testReg64(.r10, .r10);
    try direct.addFallback(try asm_.jccPlaceholder(.ne));
    try asm_.load64(.r9, try objectMem(.r8, "shape"));
}

/// Loads `obj[slot]` (inline or external) into `.rax`.
fn emitDirectNamedPropertyValueLoad(
    asm_: *x86_64.Assembler,
    direct: *DirectAccess,
    obj_reg: Reg,
    slot: u32,
) !void {
    const byte_offset = @as(usize, slot) * @sizeOf(Value);
    if (slot < Object.inline_slot_capacity) {
        try asm_.load64(.r10, try objectMem(obj_reg, "storage"));
        try asm_.testReg64(.r10, .r10);
        const no_storage = try asm_.jccPlaceholder(.e);
        try asm_.load64(.r10, try objectStorageMem(.r10, "slots"));
        try asm_.testReg64(.r10, .r10);
        const no_slots = try asm_.jccPlaceholder(.e);
        try asm_.load64(.r11, try objectSlotsMem(.r10, "len"));
        try asm_.aluImm64(.cmp, .r11, @intCast(slot));
        try direct.addFallback(try asm_.jccPlaceholder(.be));
        try asm_.load64(.r10, try objectSlotsMem(.r10, "items"));
        try asm_.load64(.rax, Mem.baseDisp(.r10, @intCast(byte_offset)));
        const loaded = try asm_.jmpPlaceholder();

        const inline_path = asm_.position();
        try asm_.patchRel32(no_storage, inline_path);
        try asm_.patchRel32(no_slots, inline_path);
        const inline_off = std.math.cast(i32, @offsetOf(Object, "inline_slots") + byte_offset) orelse
            return error.UnsupportedChunk;
        try asm_.load64(.rax, Mem.baseDisp(obj_reg, inline_off));
        try asm_.patchRel32(loaded, asm_.position());
        return;
    }

    try asm_.load64(.r10, try objectMem(obj_reg, "storage"));
    try asm_.testReg64(.r10, .r10);
    try direct.addFallback(try asm_.jccPlaceholder(.e));
    try asm_.load64(.r10, try objectStorageMem(.r10, "slots"));
    try asm_.testReg64(.r10, .r10);
    try direct.addFallback(try asm_.jccPlaceholder(.e));
    try asm_.load64(.r11, try objectSlotsMem(.r10, "len"));
    if (std.math.cast(i32, slot)) |slot_imm| {
        try asm_.aluImm64(.cmp, .r11, slot_imm);
    } else {
        try asm_.movImm64(.rax, slot);
        try asm_.aluReg64(.cmp, .r11, .rax);
    }
    try direct.addFallback(try asm_.jccPlaceholder(.be));
    try asm_.load64(.r10, try objectSlotsMem(.r10, "items"));
    if (std.math.cast(i32, byte_offset)) |disp| {
        try asm_.load64(.rax, Mem.baseDisp(.r10, disp));
    } else {
        try asm_.movImm64(.r11, byte_offset);
        try asm_.aluReg64(.add, .r10, .r11);
        try asm_.load64(.rax, Mem.baseDisp(.r10, 0));
    }
}

/// Loads an external slot at dynamic byte offset `cache.slot_byte_offset` into `.rax`
/// with null and bounds guards (`(slot_byte_offset >> 3) < slots.len`).
fn emitDirectDynamicExternalPropertyValueLoad(
    asm_: *x86_64.Assembler,
    direct: *DirectAccess,
    obj_reg: Reg,
    cache_reg: Reg,
) !void {
    try asm_.load64(.r10, try objectMem(obj_reg, "storage"));
    try asm_.testReg64(.r10, .r10);
    try direct.addFallback(try asm_.jccPlaceholder(.e));
    try asm_.load64(.r10, try objectStorageMem(.r10, "slots"));
    try asm_.testReg64(.r10, .r10);
    try direct.addFallback(try asm_.jccPlaceholder(.e));
    const slot_off = std.math.cast(i32, @offsetOf(jit.NativeGlobalBindingCache, "slot_byte_offset")) orelse
        return error.UnsupportedChunk;
    try asm_.load64(.r11, Mem.baseDisp(cache_reg, slot_off));
    // Verify `(slot_byte_offset >> 3) < slots.len` before indexing `slots.items`.
    try asm_.movReg64(.rax, .r11);
    try asm_.shiftImm64(.shr, .rax, 3);
    try asm_.load64(.rcx, try objectSlotsMem(.r10, "len"));
    try asm_.aluReg64(.cmp, .rax, .rcx);
    try direct.addFallback(try asm_.jccPlaceholder(.ae));
    try asm_.load64(.r10, try objectSlotsMem(.r10, "items"));
    try asm_.aluReg64(.add, .r10, .r11);
    try asm_.load64(.rax, Mem.baseDisp(.r10, 0));
}

/// Direct root-global binding read (`bc.Op.load_var`) backed by
/// `NativeGlobalBindingCache`, matching AArch64 `emitDirectGlobalBindingRead`.
fn emitDirectGlobalBindingRead(
    asm_: *x86_64.Assembler,
    program: *const Program,
    operation: Operation,
    descriptor: jit.NativeOperationDescriptor,
) !?DirectAccess {
    if (descriptor.bytecode_op != @backingInt(bc.Op.load_var) or descriptor.input_count != 0)
        return null;
    const layout = program.global_binding_layout orelse return null;
    if (layout.interpreter_env_offset < 0 or
        layout.interpreter_global_object_offset < 0 or
        layout.environment_realm_global_offset < 0)
        return error.UnsupportedChunk;
    const cache_offset = std.math.mul(usize, operation.immediate, @sizeOf(jit.NativeGlobalBindingCache)) catch
        return error.UnsupportedChunk;

    var direct = DirectAccess{};
    // Shared-realm execution never warms this cache and must not consume an
    // isolated observation after the Context changes mode.
    try asm_.load64(.r10, frameMem("ic_seqlock_enabled"));
    try asm_.load8ZeroExt(.r10, Mem.baseDisp(.r10, 0));
    try asm_.testReg32(.r10, .r10);
    try direct.addFallback(try asm_.jccPlaceholder(.ne));

    try asm_.load64(.rdx, frameMem("global_binding_caches"));
    try asm_.testReg64(.rdx, .rdx);
    try direct.addFallback(try asm_.jccPlaceholder(.e));
    if (cache_offset != 0) {
        if (std.math.cast(i32, cache_offset)) |off32| {
            try asm_.aluImm64(.add, .rdx, off32);
        } else {
            try asm_.movImm64(.rax, cache_offset);
            try asm_.aluReg64(.add, .rdx, .rax);
        }
    }

    // x86-64 TSO guarantees acquire ordering on aligned 64-bit MOV loads.
    // Reject both empty (0) and in-flight publishing_token (1) before reading
    // non-atomic cache fields like `binding_cache_epoch`.
    const env_tok_off = std.math.cast(i32, @offsetOf(jit.NativeGlobalBindingCache, "environment_token")) orelse
        return error.UnsupportedChunk;
    try asm_.load64(.r11, Mem.baseDisp(.rdx, env_tok_off));
    try asm_.aluImm64(.cmp, .r11, 1);
    try direct.addFallback(try asm_.jccPlaceholder(.be));

    // Guard `binding_cache_epoch` so later global `let`/`const`/`class` lexical
    // declarations invalidate cached root-global reads (#175).
    try asm_.load64(.r10, frameMem("binding_cache_epoch"));
    try asm_.testReg64(.r10, .r10);
    try direct.addFallback(try asm_.jccPlaceholder(.e));
    try asm_.load64(.r10, Mem.baseDisp(.r10, 0));
    const epoch_off = std.math.cast(i32, @offsetOf(jit.NativeGlobalBindingCache, "binding_cache_epoch")) orelse
        return error.UnsupportedChunk;
    try asm_.load64(.rax, Mem.baseDisp(.rdx, epoch_off));
    try asm_.aluReg64(.cmp, .r10, .rax);
    try direct.addFallback(try asm_.jccPlaceholder(.ne));

    // Rejects uninitialized (0), in-flight `publishing_token` (1), and foreign environments.
    try asm_.load64(.r8, frameMem("runtime_context"));
    try asm_.testReg64(.r8, .r8);
    try direct.addFallback(try asm_.jccPlaceholder(.e));
    try asm_.load64(.r10, Mem.baseDisp(.r8, layout.interpreter_env_offset));
    try asm_.aluReg64(.cmp, .r10, .r11);
    try direct.addFallback(try asm_.jccPlaceholder(.ne));

    try asm_.load64(.r8, Mem.baseDisp(.r8, layout.interpreter_global_object_offset));
    try asm_.testReg64(.r8, .r8);
    try direct.addFallback(try asm_.jccPlaceholder(.e));
    try asm_.load64(.r10, Mem.baseDisp(.r11, layout.environment_realm_global_offset));
    try asm_.aluReg64(.cmp, .r8, .r10);
    try direct.addFallback(try asm_.jccPlaceholder(.ne));

    // Preserves `.rdx` (cache pointer); validates `.r8` (global_object) and sets `.r9` (shape).
    try emitDirectOrdinaryObjectReadGuards(asm_, &direct, .r8, .r9);
    const shape_tok_off = std.math.cast(i32, @offsetOf(jit.NativeGlobalBindingCache, "shape_token")) orelse
        return error.UnsupportedChunk;
    try asm_.load64(.r10, Mem.baseDisp(.rdx, shape_tok_off));
    try asm_.aluReg64(.cmp, .r9, .r10);
    try direct.addFallback(try asm_.jccPlaceholder(.ne));

    try emitDirectDynamicExternalPropertyValueLoad(asm_, &direct, .r8, .rdx);
    try asm_.store64(try slotMem(.r13, operation.destination), .rax);
    try direct.addCompletion(try asm_.jmpPlaceholder());
    return direct;
}

fn emitDirectNamedPropertyRead(
    asm_: *x86_64.Assembler,
    program: *const Program,
    operation: Operation,
    descriptor: jit.NativeOperationDescriptor,
) !?DirectAccess {
    if (descriptor.bytecode_op != @backingInt(bc.Op.get_prop) or descriptor.input_count != 1 or
        program.native_property_caches.len != program.native_operations.len)
        return null;
    const cache = program.native_property_caches[operation.immediate];
    var usable_entries: usize = 0;
    for (cache.shape_tokens) |shape_token| if (shape_token != 0) {
        usable_entries += 1;
    };
    const inherited_usable = cache.inherited_receiver_shape_token != 0 and
        cache.inherited_holder_shape_token != 0;
    if (usable_entries == 0 and !inherited_usable) return null;

    var direct = DirectAccess{};
    try emitDirectPropertyGuards(asm_, &direct, descriptor, .read);
    for (cache.shape_tokens, cache.slots) |shape_token, slot| {
        if (shape_token == 0) continue;
        try asm_.movImm64(.r10, shape_token);
        try asm_.aluReg64(.cmp, .r9, .r10);
        const next_shape = try asm_.jccPlaceholder(.ne);
        try emitDirectNamedPropertyValueLoad(asm_, &direct, .r8, slot);
        try asm_.store64(try slotMem(.r13, operation.destination), .rax);
        try direct.addCompletion(try asm_.jmpPlaceholder());
        try asm_.patchRel32(next_shape, asm_.position());
    }
    if (inherited_usable) {
        if (cache.inherited_receiver_shape_token == jit.NativePropertyCache.empty_receiver_shape_token) {
            try asm_.testReg64(.r9, .r9);
        } else {
            try asm_.movImm64(.r10, cache.inherited_receiver_shape_token);
            try asm_.aluReg64(.cmp, .r9, .r10);
        }
        try direct.addFallback(try asm_.jccPlaceholder(.ne));
        try asm_.load64(.r8, try objectMem(.r8, "proto"));
        try asm_.testReg64(.r8, .r8);
        try direct.addFallback(try asm_.jccPlaceholder(.e));
        try emitDirectOrdinaryObjectReadGuards(asm_, &direct, .r8, .r9);
        try asm_.movImm64(.r10, cache.inherited_holder_shape_token);
        try asm_.aluReg64(.cmp, .r9, .r10);
        try direct.addFallback(try asm_.jccPlaceholder(.ne));
        try emitDirectNamedPropertyValueLoad(asm_, &direct, .r8, cache.inherited_slot);
        try asm_.store64(try slotMem(.r13, operation.destination), .rax);
        try direct.addCompletion(try asm_.jmpPlaceholder());
    }
    return direct;
}

fn emitDirectNamedPropertyWrite(
    asm_: *x86_64.Assembler,
    abi: TargetAbi,
    program: *const Program,
    operation: Operation,
    descriptor: jit.NativeOperationDescriptor,
) !?DirectAccess {
    if (descriptor.bytecode_op != @backingInt(bc.Op.set_prop) or descriptor.input_count != 2 or
        program.native_property_caches.len != program.native_operations.len)
        return null;
    const cache = program.native_property_caches[operation.immediate];
    var usable_entries: usize = 0;
    for (cache.shape_tokens) |shape_token| if (shape_token != 0) {
        usable_entries += 1;
    };
    if (usable_entries == 0) return null;

    var direct = DirectAccess{};
    try emitDirectPropertyGuards(asm_, &direct, descriptor, .write);
    for (cache.shape_tokens, cache.slots) |shape_token, slot| {
        if (shape_token == 0) continue;
        try asm_.movImm64(.r10, shape_token);
        try asm_.aluReg64(.cmp, .r9, .r10);
        const next_shape = try asm_.jccPlaceholder(.ne);
        if (slot >= Object.inline_slot_capacity) {
            try asm_.load64(.r10, try objectMem(.r8, "storage"));
            try asm_.testReg64(.r10, .r10);
            try direct.addFallback(try asm_.jccPlaceholder(.e));
            try asm_.load64(.r10, try objectStorageMem(.r10, "slots"));
            try asm_.testReg64(.r10, .r10);
            try direct.addFallback(try asm_.jccPlaceholder(.e));
            try asm_.load64(.r11, try objectSlotsMem(.r10, "len"));
            if (std.math.cast(i32, slot)) |slot_imm| {
                try asm_.aluImm64(.cmp, .r11, slot_imm);
            } else {
                try asm_.movImm64(.rax, slot);
                try asm_.aluReg64(.cmp, .r11, .rax);
            }
            try direct.addFallback(try asm_.jccPlaceholder(.be));
        } else {
            // Even when `slot < Object.inline_slot_capacity`, if `storage.slots`
            // is allocated, verify `slot < slots.len` before invoking the write barrier.
            try asm_.load64(.r10, try objectMem(.r8, "storage"));
            try asm_.testReg64(.r10, .r10);
            const pre_no_storage = try asm_.jccPlaceholder(.e);
            try asm_.load64(.r10, try objectStorageMem(.r10, "slots"));
            try asm_.testReg64(.r10, .r10);
            const pre_no_slots = try asm_.jccPlaceholder(.e);
            try asm_.load64(.r11, try objectSlotsMem(.r10, "len"));
            try asm_.aluImm64(.cmp, .r11, @intCast(slot));
            try direct.addFallback(try asm_.jccPlaceholder(.be));
            const pre_ok = asm_.position();
            try asm_.patchRel32(pre_no_storage, pre_ok);
            try asm_.patchRel32(pre_no_slots, pre_ok);
        }
        try asm_.load64(.r10, frameMem("property_write_barrier"));
        try asm_.testReg64(.r10, .r10);
        try direct.addFallback(try asm_.jccPlaceholder(.e));

        // Elide the C write-barrier call when storing an unboxed IEEE-754 Number.
        try asm_.load64(.rax, try slotMem(.r13, descriptor.first_input + 1));
        try asm_.movImm64(.r11, Value.number_box_mask);
        try asm_.aluReg64(.and_, .rax, .r11);
        try asm_.aluReg64(.cmp, .rax, .r11);
        const skip_barrier = try asm_.jccPlaceholder(.ne);

        try asm_.load64(arg0Reg(abi), try slotMem(.r13, descriptor.first_input));
        try asm_.load64(arg1Reg(abi), try slotMem(.r13, descriptor.first_input + 1));
        try asm_.callReg(.r10);
        try asm_.patchRel32(skip_barrier, asm_.position());

        try asm_.load64(.r8, try slotMem(.r13, descriptor.first_input));
        try asm_.movImm64(.r10, Value.boxed_payload_mask);
        try asm_.aluReg64(.and_, .r8, .r10);
        try asm_.load64(.rax, try slotMem(.r13, descriptor.first_input + 1));
        const byte_offset = @as(usize, slot) * @sizeOf(Value);
        if (slot < Object.inline_slot_capacity) {
            try asm_.load64(.r10, try objectMem(.r8, "storage"));
            try asm_.testReg64(.r10, .r10);
            const no_storage = try asm_.jccPlaceholder(.e);
            try asm_.load64(.r10, try objectStorageMem(.r10, "slots"));
            try asm_.testReg64(.r10, .r10);
            const no_slots = try asm_.jccPlaceholder(.e);
            try asm_.load64(.r10, try objectSlotsMem(.r10, "items"));
            try asm_.store64(Mem.baseDisp(.r10, @intCast(byte_offset)), .rax);
            const stored = try asm_.jmpPlaceholder();

            const inline_path = asm_.position();
            try asm_.patchRel32(no_storage, inline_path);
            try asm_.patchRel32(no_slots, inline_path);
            const inline_off = std.math.cast(i32, @offsetOf(Object, "inline_slots") + byte_offset) orelse
                return error.UnsupportedChunk;
            try asm_.store64(Mem.baseDisp(.r8, inline_off), .rax);
            try asm_.patchRel32(stored, asm_.position());
        } else {
            try asm_.load64(.r10, try objectMem(.r8, "storage"));
            try asm_.load64(.r10, try objectStorageMem(.r10, "slots"));
            try asm_.load64(.r10, try objectSlotsMem(.r10, "items"));
            if (std.math.cast(i32, byte_offset)) |disp| {
                try asm_.store64(Mem.baseDisp(.r10, disp), .rax);
            } else {
                try asm_.movImm64(.r11, byte_offset);
                try asm_.aluReg64(.add, .r10, .r11);
                try asm_.store64(Mem.baseDisp(.r10, 0), .rax);
            }
        }
        try asm_.store64(try slotMem(.r13, operation.destination), .rax);
        try direct.addCompletion(try asm_.jmpPlaceholder());
        try asm_.patchRel32(next_shape, asm_.position());
    }
    return direct;
}

/// Validates dense-array invariants:
/// - Output `.r8` = unboxed `*Object`
/// - Output `.r9` = `*ObjectElementsState` (`storage.elements`)
/// - When `has_index`: Output `.rcx` = validated `u32` array index `< 2^32 - 1`.
fn emitDirectDenseArrayGuards(
    asm_: *x86_64.Assembler,
    direct: *DirectAccess,
    descriptor: jit.NativeOperationDescriptor,
    receiver_input: u16,
    comptime has_index: bool,
) !void {
    comptime {
        std.debug.assert(@sizeOf([]Value) == 2 * @sizeOf(usize));
        std.debug.assert(@sizeOf(Value) == 8);
        std.debug.assert(denseListWordOffset("capacity") + @sizeOf(usize) <= @sizeOf(DenseList));
    }

    try asm_.load64(.r10, frameMem("ic_seqlock_enabled"));
    try asm_.load8ZeroExt(.r10, Mem.baseDisp(.r10, 0));
    try asm_.testReg32(.r10, .r10);
    try direct.addFallback(try asm_.jccPlaceholder(.ne));

    if (has_index) {
        // Exact uint32 `< 2^32 - 1` round-trip check via signed 64-bit cvttsd2si:
        // unsigned `>= 0xFFFF_FFFF` rejects negatives, NaN (`INT64_MIN`), +/-Inf,
        // `2^32 - 1`, and >= `2^32` in one comparison.
        try asm_.load64(.rax, try slotMem(.r13, descriptor.first_input + 1));
        try asm_.movImm64(.r10, Value.number_box_mask);
        try asm_.movReg64(.r11, .rax);
        try asm_.aluReg64(.and_, .r11, .r10);
        try asm_.aluReg64(.cmp, .r11, .r10);
        try direct.addFallback(try asm_.jccPlaceholder(.e));
        try asm_.movqFromGpr(.xmm0, .rax);
        try asm_.cvttsd2si64(.rcx, .xmm0);
        try asm_.movImm64(.r10, std.math.maxInt(u32));
        try asm_.aluReg64(.cmp, .rcx, .r10);
        try direct.addFallback(try asm_.jccPlaceholder(.ae));
        try asm_.cvtsi2sd64(.xmm1, .rcx);
        try asm_.ucomisd(.xmm0, .xmm1);
        try direct.addFallback(try asm_.jccPlaceholder(.p));
        try direct.addFallback(try asm_.jccPlaceholder(.ne));
    }

    try asm_.load64(.r8, try slotMem(.r13, receiver_input));
    try asm_.movImm64(.r10, Value.boxed_kind_mask);
    try asm_.movReg64(.r11, .r8);
    try asm_.aluReg64(.and_, .r11, .r10);
    try asm_.movImm64(.r10, Value.object_kind_bits);
    try asm_.aluReg64(.cmp, .r11, .r10);
    try direct.addFallback(try asm_.jccPlaceholder(.ne));
    try asm_.movImm64(.r10, Value.boxed_payload_mask);
    try asm_.aluReg64(.and_, .r8, .r10);

    try asm_.load8ZeroExt(.r10, try objectMem(.r8, "is_array"));
    try asm_.testReg32(.r10, .r10);
    try direct.addFallback(try asm_.jccPlaceholder(.e));
    try asm_.load16ZeroExt(.r10, try objectMem(.r8, "behavior"));
    try asm_.testReg32(.r10, .r10);
    try direct.addFallback(try asm_.jccPlaceholder(.ne));
    try emitZeroByteObjectGuard(asm_, direct, .r8, "is_symbol");
    try emitZeroByteObjectGuard(asm_, direct, .r8, "is_bigint");
    try emitZeroByteObjectGuard(asm_, direct, .r8, "is_arguments");
    try emitZeroByteObjectGuard(asm_, direct, .r8, "proxy_revoked");
    try emitZeroByteObjectGuard(asm_, direct, .r8, "has_indexed_property");
    try asm_.load64(.r10, try objectMem(.r8, "private_data"));
    try asm_.testReg64(.r10, .r10);
    try direct.addFallback(try asm_.jccPlaceholder(.ne));

    try asm_.load64(.r10, try objectMem(.r8, "storage"));
    try asm_.testReg64(.r10, .r10);
    try direct.addFallback(try asm_.jccPlaceholder(.e));
    try asm_.load64(.r11, try objectStorageMem(.r10, "cold"));
    try asm_.testReg64(.r11, .r11);
    try direct.addFallback(try asm_.jccPlaceholder(.ne));
    try asm_.load64(.r11, try objectStorageMem(.r10, "c_api_object_owner"));
    try asm_.testReg64(.r11, .r11);
    try direct.addFallback(try asm_.jccPlaceholder(.ne));
    try asm_.load64(.r9, try objectStorageMem(.r10, "elements"));
    try asm_.testReg64(.r9, .r9);
    try direct.addFallback(try asm_.jccPlaceholder(.e));
}

fn emitDirectDenseArrayRead(
    asm_: *x86_64.Assembler,
    operation: Operation,
    descriptor: jit.NativeOperationDescriptor,
) !?DirectAccess {
    if (descriptor.bytecode_op != @backingInt(bc.Op.get_index) or descriptor.input_count != 2)
        return null;
    var direct = DirectAccess{};
    try emitDirectDenseArrayGuards(asm_, &direct, descriptor, descriptor.first_input, true);
    try asm_.load64(.r10, try objectElementsMem(.r9, "len"));
    try asm_.aluReg64(.cmp, .rcx, .r10);
    try direct.addFallback(try asm_.jccPlaceholder(.ae));
    try asm_.load64(.r10, try objectElementsMem(.r9, "items"));
    try asm_.load64(.rax, Mem.indexed(.r10, .rcx, .x8, 0));
    try asm_.store64(try slotMem(.r13, operation.destination), .rax);
    try direct.addCompletion(try asm_.jmpPlaceholder());
    return direct;
}

fn emitDirectStringOrDenseArrayLengthRead(
    asm_: *x86_64.Assembler,
    program: *const Program,
    operation: Operation,
    descriptor: jit.NativeOperationDescriptor,
) !?DirectAccess {
    comptime std.debug.assert(strcell.utf16_length_mask <= std.math.maxInt(i63));
    if (descriptor.bytecode_op != @backingInt(bc.Op.get_prop) or descriptor.input_count != 1 or
        operation.immediate >= program.native_operation_names.len)
        return null;
    const name = program.native_operation_names[operation.immediate] orelse return null;
    if (!std.mem.eql(u8, name, "length")) return null;

    var direct = DirectAccess{};
    try asm_.load64(.r8, try slotMem(.r13, descriptor.first_input));
    try asm_.movImm64(.r10, Value.boxed_kind_mask);
    try asm_.movReg64(.r11, .r8);
    try asm_.aluReg64(.and_, .r11, .r10);
    try asm_.movImm64(.r10, Value.string_kind_bits);
    try asm_.aluReg64(.cmp, .r11, .r10);
    const not_string = try asm_.jccPlaceholder(.ne);
    try asm_.movImm64(.r10, Value.boxed_payload_mask);
    try asm_.aluReg64(.and_, .r8, .r10);
    // x86-64 TSO: aligned 64-bit load of `StringCell.hash` provides acquire semantics.
    const hash_off = std.math.cast(i32, @offsetOf(StringCell, "hash")) orelse return error.UnsupportedChunk;
    try asm_.load64(.rax, Mem.baseDisp(.r8, hash_off));
    try asm_.movImm64(.r10, strcell.utf16_length_mask);
    try asm_.aluReg64(.and_, .rax, .r10);
    try asm_.movImm64(.r10, strcell.utf16_length_unknown);
    try asm_.aluReg64(.cmp, .rax, .r10);
    try direct.addFallback(try asm_.jccPlaceholder(.e));
    try asm_.cvtsi2sd64(.xmm0, .rax);
    try asm_.storeSd(try slotMem(.r13, operation.destination), .xmm0);
    try direct.addCompletion(try asm_.jmpPlaceholder());
    try asm_.patchRel32(not_string, asm_.position());

    try emitDirectDenseArrayGuards(asm_, &direct, descriptor, descriptor.first_input, false);
    try asm_.load64(.rax, try objectElementsMem(.r9, "len"));
    try asm_.cvtsi2sd64(.xmm0, .rax);
    try asm_.storeSd(try slotMem(.r13, operation.destination), .xmm0);
    try direct.addCompletion(try asm_.jmpPlaceholder());
    return direct;
}

/// Preserves `.r8` (`obj`), `.r9` (`elements`), and `preserve_reg` (`.rcx` or `.rdx`)
/// across `property_write_barrier` using fixed frame spill slots `[rbp - 56 .. -72]`.
fn emitDenseArrayWriteBarrier(
    asm_: *x86_64.Assembler,
    direct: *DirectAccess,
    abi: TargetAbi,
    object_input: u16,
    value_input: u16,
    preserve_reg: Reg,
) !void {
    try asm_.load64(.r10, frameMem("property_write_barrier"));
    try asm_.testReg64(.r10, .r10);
    try direct.addFallback(try asm_.jccPlaceholder(.e));

    // Elide the C write-barrier call when storing an unboxed IEEE-754 Number.
    try asm_.load64(.rax, try slotMem(.r13, value_input));
    try asm_.movImm64(.r11, Value.number_box_mask);
    try asm_.aluReg64(.and_, .rax, .r11);
    try asm_.aluReg64(.cmp, .rax, .r11);
    const skip_barrier = try asm_.jccPlaceholder(.ne);

    try asm_.store64(spillMem(0), .r8);
    try asm_.store64(spillMem(1), .r9);
    try asm_.store64(spillMem(2), preserve_reg);
    try asm_.load64(arg0Reg(abi), try slotMem(.r13, object_input));
    try asm_.load64(arg1Reg(abi), try slotMem(.r13, value_input));
    try asm_.callReg(.r10);
    try asm_.load64(preserve_reg, spillMem(2));
    try asm_.load64(.r9, spillMem(1));
    try asm_.load64(.r8, spillMem(0));
    try asm_.patchRel32(skip_barrier, asm_.position());
}

const DenseAppendResult = enum { target, value, length };

/// Invokes `array_append_guard(runtime_context, object_bits, callee_bits, value_count)`
/// preserving `.r8` (`obj`), `.r9` (`elements`), and `.rdx` (`len`) across the call.
fn emitDenseArrayAppendSemanticGuard(
    asm_: *x86_64.Assembler,
    direct: *DirectAccess,
    abi: TargetAbi,
    object_input: u16,
    callee_input: ?u16,
    value_count: u16,
    preserve_len: bool,
) !void {
    try asm_.load64(.r10, frameMem("array_append_guard"));
    try asm_.testReg64(.r10, .r10);
    try direct.addFallback(try asm_.jccPlaceholder(.e));
    // Prove the barrier exists before the semantic guard records a direct hit.
    try asm_.load64(.r11, frameMem("property_write_barrier"));
    try asm_.testReg64(.r11, .r11);
    try direct.addFallback(try asm_.jccPlaceholder(.e));

    try asm_.store64(spillMem(0), .r8);
    try asm_.store64(spillMem(1), .r9);
    if (preserve_len) try asm_.store64(spillMem(2), .rdx);

    try asm_.load64(arg0Reg(abi), frameMem("runtime_context"));
    try asm_.load64(arg1Reg(abi), try slotMem(.r13, object_input));
    if (callee_input) |input| {
        try asm_.load64(arg2Reg(abi), try slotMem(.r13, input));
    } else {
        try asm_.movImm64(arg2Reg(abi), Value.undef().rawBits());
    }
    try asm_.movImm64(arg3Reg(abi), value_count);
    try asm_.callReg(.r10);

    if (preserve_len) try asm_.load64(.rdx, spillMem(2));
    try asm_.load64(.r9, spillMem(1));
    try asm_.load64(.r8, spillMem(0));
    try asm_.testImm32(.rax, 0xff);
    try direct.addFallback(try asm_.jccPlaceholder(.e));
}

/// Appends `value_count` values starting at `value_first` using `.r8` (`obj`),
/// `.r9` (`elements`), and `.rdx` (`len`).
fn emitDenseArrayAppendValues(
    asm_: *x86_64.Assembler,
    direct: *DirectAccess,
    abi: TargetAbi,
    operation: Operation,
    object_input: u16,
    value_first: u16,
    value_count: u16,
    result_kind: DenseAppendResult,
) !void {
    for (0..value_count) |index|
        try emitDenseArrayWriteBarrier(asm_, direct, abi, object_input, value_first + @as(u16, @intCast(index)), .rdx);

    if (value_count != 0) {
        try asm_.load64(.r10, try objectElementsMem(.r9, "items"));
        for (0..value_count) |index| {
            try asm_.load64(.rax, try slotMem(.r13, value_first + @as(u16, @intCast(index))));
            const disp = std.math.cast(i32, index * @sizeOf(Value)) orelse return error.UnsupportedChunk;
            try asm_.store64(Mem.indexed(.r10, .rdx, .x8, disp), .rax);
        }
        try asm_.aluImm64(.add, .rdx, @intCast(value_count));
        try asm_.store64(try objectElementsMem(.r9, "len"), .rdx);
        // x86-64 TSO: plain byte store provides store-release semantics.
        try asm_.movImm32(.rax, 1);
        try asm_.store8(try objectMem(.r8, "indexed_own_seen"), .rax);
    }
    switch (result_kind) {
        .target => {
            try asm_.load64(.rax, try slotMem(.r13, object_input));
            try asm_.store64(try slotMem(.r13, operation.destination), .rax);
        },
        .value => {
            try asm_.load64(.rax, try slotMem(.r13, value_first));
            try asm_.store64(try slotMem(.r13, operation.destination), .rax);
        },
        .length => {
            try asm_.cvtsi2sd64(.xmm0, .rdx);
            try asm_.storeSd(try slotMem(.r13, operation.destination), .xmm0);
        },
    }
    try direct.addCompletion(try asm_.jmpPlaceholder());
}

fn emitDirectDenseArrayWrite(
    asm_: *x86_64.Assembler,
    abi: TargetAbi,
    operation: Operation,
    descriptor: jit.NativeOperationDescriptor,
) !?DirectAccess {
    if (descriptor.bytecode_op != @backingInt(bc.Op.set_index) or descriptor.input_count != 3)
        return null;
    var direct = DirectAccess{};
    try emitDirectDenseArrayGuards(asm_, &direct, descriptor, descriptor.first_input, true);
    try asm_.load64(.rdx, try objectElementsMem(.r9, "len"));
    try asm_.aluReg64(.cmp, .rcx, .rdx);
    const existing = try asm_.jccPlaceholder(.b);
    try direct.addFallback(try asm_.jccPlaceholder(.ne));
    try asm_.load64(.r10, try objectElementsMem(.r9, "capacity"));
    try asm_.aluReg64(.cmp, .rdx, .r10);
    try direct.addFallback(try asm_.jccPlaceholder(.ae));
    try emitDenseArrayAppendSemanticGuard(asm_, &direct, abi, descriptor.first_input, null, 1, true);
    try emitDenseArrayAppendValues(asm_, &direct, abi, operation, descriptor.first_input, descriptor.first_input + 2, 1, .value);

    try asm_.patchRel32(existing, asm_.position());
    try emitDenseArrayWriteBarrier(asm_, &direct, abi, descriptor.first_input, descriptor.first_input + 2, .rcx);
    try asm_.load64(.r10, try objectElementsMem(.r9, "items"));
    try asm_.load64(.rax, try slotMem(.r13, descriptor.first_input + 2));
    try asm_.store64(Mem.indexed(.r10, .rcx, .x8, 0), .rax);
    try asm_.store64(try slotMem(.r13, operation.destination), .rax);
    try direct.addCompletion(try asm_.jmpPlaceholder());
    return direct;
}

fn emitDirectDenseArrayAppend(
    asm_: *x86_64.Assembler,
    abi: TargetAbi,
    operation: Operation,
    descriptor: jit.NativeOperationDescriptor,
) !?DirectAccess {
    if (descriptor.bytecode_op != @backingInt(bc.Op.array_append) or descriptor.input_count != 2)
        return null;
    var direct = DirectAccess{};
    try emitDirectDenseArrayGuards(asm_, &direct, descriptor, descriptor.first_input, false);
    try asm_.load64(.rdx, try objectElementsMem(.r9, "len"));
    try asm_.load64(.r10, try objectElementsMem(.r9, "capacity"));
    try asm_.aluReg64(.cmp, .rdx, .r10);
    try direct.addFallback(try asm_.jccPlaceholder(.ae));
    try emitDenseArrayAppendSemanticGuard(asm_, &direct, abi, descriptor.first_input, null, 1, true);
    try emitDenseArrayAppendValues(asm_, &direct, abi, operation, descriptor.first_input, descriptor.first_input + 1, 1, .target);
    return direct;
}

fn emitDirectDenseArrayPush(
    asm_: *x86_64.Assembler,
    returns: *x86_64.ReturnBranches,
    abi: TargetAbi,
    operation: Operation,
    descriptor: jit.NativeOperationDescriptor,
) !?DirectAccess {
    if (descriptor.bytecode_op != @backingInt(bc.Op.call_with_this) or descriptor.input_count < 2)
        return null;
    const receiver_input = descriptor.first_input + 1;
    const value_count = descriptor.input_count - 2;
    var direct = DirectAccess{};
    try emitDirectDenseArrayGuards(asm_, &direct, descriptor, receiver_input, false);
    try emitDenseArrayAppendSemanticGuard(asm_, &direct, abi, receiver_input, descriptor.first_input, value_count, false);

    try asm_.load64(.rdx, try objectElementsMem(.r9, "len"));
    try asm_.lea64(.rax, Mem.baseDisp(.rdx, std.math.cast(i32, value_count) orelse return error.UnsupportedChunk));
    try asm_.movImm64(.r10, std.math.maxInt(u32));
    try asm_.aluReg64(.cmp, .rax, .r10);
    try direct.addFallback(try asm_.jccPlaceholder(.a));

    var needs_narrow: ?usize = null;
    if (value_count <= jit.native_direct_append_limit) {
        try asm_.load64(.r10, try objectElementsMem(.r9, "capacity"));
        try asm_.aluReg64(.cmp, .rax, .r10);
        needs_narrow = try asm_.jccPlaceholder(.a);
        try emitDenseArrayAppendValues(asm_, &direct, abi, operation, receiver_input, descriptor.first_input + 2, value_count, .length);
    }

    if (needs_narrow) |br| try asm_.patchRel32(br, asm_.position());
    try asm_.load64(.r10, frameMem("array_push_grow"));
    try asm_.testReg64(.r10, .r10);
    try direct.addFallback(try asm_.jccPlaceholder(.e));
    try asm_.movReg64(arg0Reg(abi), .rbx);
    try asm_.movImm32(arg1Reg(abi), @intCast(operation.immediate));
    try asm_.callReg(.r10);

    // Route `.fallback` from `array_push_grow` back to canonical `frame.operation` (#181).
    try asm_.aluImm32(.cmp, .rax, @backingInt(jit.NativeOperationStatus.fallback));
    try direct.addFallback(try asm_.jccPlaceholder(.e));

    _ = returns;
    try direct.addStatus(try asm_.jmpPlaceholder());
    return direct;
}

fn emitDirectNativeBuiltinCall(
    asm_: *x86_64.Assembler,
    abi: TargetAbi,
    operation: Operation,
    descriptor: jit.NativeOperationDescriptor,
) !?DirectAccess {
    if (descriptor.bytecode_op != @backingInt(bc.Op.call_with_this) or descriptor.input_count < 2)
        return null;
    const link_offset = std.math.add(
        usize,
        std.math.mul(usize, operation.immediate, @sizeOf(jit.NativeCallLink)) catch
            return error.UnsupportedChunk,
        @offsetOf(jit.NativeCallLink, "native_target"),
    ) catch return error.UnsupportedChunk;

    var direct = DirectAccess{};
    try asm_.load64(.r10, frameMem("ic_seqlock_enabled"));
    try asm_.load8ZeroExt(.r10, Mem.baseDisp(.r10, 0));
    try asm_.testReg32(.r10, .r10);
    try direct.addFallback(try asm_.jccPlaceholder(.ne));

    try asm_.load64(.r10, frameMem("call_links"));
    try asm_.testReg64(.r10, .r10);
    try direct.addFallback(try asm_.jccPlaceholder(.e));
    if (std.math.cast(i32, link_offset)) |disp| {
        try asm_.load64(.r10, Mem.baseDisp(.r10, disp));
    } else {
        try asm_.movImm64(.r11, link_offset);
        try asm_.aluReg64(.add, .r10, .r11);
        try asm_.load64(.r10, Mem.baseDisp(.r10, 0));
    }
    try asm_.testReg64(.r10, .r10);
    try direct.addFallback(try asm_.jccPlaceholder(.e));

    try asm_.load64(.r10, frameMem("native_builtin_call"));
    try asm_.testReg64(.r10, .r10);
    try direct.addFallback(try asm_.jccPlaceholder(.e));
    try asm_.movReg64(arg0Reg(abi), .rbx);
    try asm_.movImm32(arg1Reg(abi), @intCast(operation.immediate));
    try asm_.callReg(.r10);

    try asm_.aluImm32(.cmp, .rax, @backingInt(jit.NativeOperationStatus.fallback));
    try direct.addFallback(try asm_.jccPlaceholder(.e));
    try direct.addStatus(try asm_.jmpPlaceholder());
    return direct;
}

fn emitDirectNumericDataAccess(
    asm_: *x86_64.Assembler,
    abi: TargetAbi,
    operation: Operation,
    descriptor: jit.NativeOperationDescriptor,
) !?DirectAccess {
    const op: bc.Op = @fromBackingInt(@intCast(descriptor.bytecode_op));
    if (op != .get_prop and op != .get_index and op != .load_binding_ref and op != .load_local and op != .load_local_mapped and
        op != .load_local_lexical and op != .store_local and op != .store_local_mapped and op != .store_local_lexical and
        op != .load_upval and op != .load_upval_mapped and op != .load_upval_lexical and
        op != .store_upval and op != .store_upval_mapped and op != .store_upval_lexical)
        return null;
    var direct = DirectAccess{};
    try asm_.load64(.r10, frameMem("numeric_data_access"));
    try asm_.testReg64(.r10, .r10);
    try direct.addFallback(try asm_.jccPlaceholder(.e));
    // Publish exact origin and deopt_index before invoking the callback (#1136).
    try asm_.movImm64(.rax, descriptor.origin);
    try asm_.store64(frameMem("exit_ip"), .rax);
    try asm_.movImm64(.rax, descriptor.deopt_index);
    try asm_.store64(frameMem("deopt_index"), .rax);
    try asm_.movReg64(arg0Reg(abi), .rbx);
    try asm_.movImm32(arg1Reg(abi), @intCast(operation.immediate));
    try asm_.callReg(.r10);
    try asm_.testImm32(.rax, 0xff);
    try direct.addFallback(try asm_.jccPlaceholder(.e));
    try asm_.load64(.rax, frameMem("operation_value_bits"));
    try asm_.store64(try slotMem(.r13, operation.destination), .rax);
    try direct.addCompletion(try asm_.jmpPlaceholder());
    return direct;
}

fn emitDirectNumberUnary(
    asm_: *x86_64.Assembler,
    operation: Operation,
    descriptor: jit.NativeOperationDescriptor,
) !?DirectAccess {
    if (descriptor.input_count != 1) return null;
    const op: bc.Op = @fromBackingInt(@intCast(descriptor.bytecode_op));
    switch (op) {
        .to_numeric, .pos => {
            var direct = DirectAccess{};
            try asm_.load64(.rax, try slotMem(.r13, descriptor.first_input));
            try asm_.movImm64(.rcx, Value.number_box_mask);
            try asm_.movReg64(.rdx, .rax);
            try asm_.aluReg64(.and_, .rdx, .rcx);
            try asm_.aluReg64(.cmp, .rdx, .rcx);
            try direct.addFallback(try asm_.jccPlaceholder(.e));
            try asm_.store64(try slotMem(.r13, operation.destination), .rax);
            try direct.addCompletion(try asm_.jmpPlaceholder());
            return direct;
        },
        .inc, .dec => {
            var direct = DirectAccess{};
            try asm_.load64(.rax, try slotMem(.r13, descriptor.first_input));
            try asm_.movImm64(.rcx, Value.number_box_mask);
            try asm_.movReg64(.rdx, .rax);
            try asm_.aluReg64(.and_, .rdx, .rcx);
            try asm_.aluReg64(.cmp, .rdx, .rcx);
            try direct.addFallback(try asm_.jccPlaceholder(.e));
            try asm_.movqFromGpr(.xmm0, .rax);
            try asm_.movImm64(.rcx, @bitCast(@as(f64, 1.0)));
            try asm_.movqFromGpr(.xmm1, .rcx);
            if (op == .inc) try asm_.addsd(.xmm0, .xmm1) else try asm_.subsd(.xmm0, .xmm1);
            try emitCanonicalNumber(asm_, .rax, .xmm0);
            try asm_.store64(try slotMem(.r13, operation.destination), .rax);
            try direct.addCompletion(try asm_.jmpPlaceholder());
            return direct;
        },
        .neg => {
            var direct = DirectAccess{};
            try asm_.load64(.rax, try slotMem(.r13, descriptor.first_input));
            try asm_.movImm64(.rcx, Value.number_box_mask);
            try asm_.movReg64(.rdx, .rax);
            try asm_.aluReg64(.and_, .rdx, .rcx);
            try asm_.aluReg64(.cmp, .rdx, .rcx);
            try direct.addFallback(try asm_.jccPlaceholder(.e));
            try asm_.movImm64(.rcx, 0x8000_0000_0000_0000);
            try asm_.aluReg64(.xor_, .rax, .rcx);
            try asm_.movqFromGpr(.xmm0, .rax);
            try emitCanonicalNumber(asm_, .rax, .xmm0);
            try asm_.store64(try slotMem(.r13, operation.destination), .rax);
            try direct.addCompletion(try asm_.jmpPlaceholder());
            return direct;
        },
        .bit_not => {
            var direct = DirectAccess{};
            try emitExactInt32Operand(asm_, &direct, descriptor.first_input, .rax);
            try asm_.not64(.rax);
            try asm_.cvtsi2sd32(.xmm0, .rax);
            try asm_.storeSd(try slotMem(.r13, operation.destination), .xmm0);
            try direct.addCompletion(try asm_.jmpPlaceholder());
            return direct;
        },
        .not => {
            if (descriptor.flags & jit.NativeOperationDescriptor.numeric_result != 0) return null;
            var direct = DirectAccess{};
            try asm_.load64(.rax, try slotMem(.r13, descriptor.first_input));
            try asm_.movImm64(.rcx, Value.number_box_mask);
            try asm_.movReg64(.rdx, .rax);
            try asm_.aluReg64(.and_, .rdx, .rcx);
            try asm_.aluReg64(.cmp, .rdx, .rcx);
            const not_number = try asm_.jccPlaceholder(.e);
            try asm_.movqFromGpr(.xmm0, .rax);
            try asm_.pxor(.xmm1, .xmm1);
            try asm_.ucomisd(.xmm0, .xmm1);
            const num_nan = try asm_.jccPlaceholder(.p);
            const num_zero = try asm_.jccPlaceholder(.e);
            try asm_.movImm64(.rax, Value.boolVal(false).rawBits());
            try asm_.store64(try slotMem(.r13, operation.destination), .rax);
            try direct.addCompletion(try asm_.jmpPlaceholder());

            try asm_.patchRel32(not_number, asm_.position());
            try asm_.movImm64(.rcx, Value.boolVal(false).rawBits());
            try asm_.aluReg64(.cmp, .rax, .rcx);
            const is_false = try asm_.jccPlaceholder(.e);
            try asm_.movImm64(.rcx, Value.boolVal(true).rawBits());
            try asm_.aluReg64(.cmp, .rax, .rcx);
            const is_true = try asm_.jccPlaceholder(.e);
            try asm_.movImm64(.rcx, Value.undef().rawBits());
            try asm_.aluReg64(.cmp, .rax, .rcx);
            const is_undef = try asm_.jccPlaceholder(.e);
            try asm_.movImm64(.rcx, Value.nul().rawBits());
            try asm_.aluReg64(.cmp, .rax, .rcx);
            try direct.addFallback(try asm_.jccPlaceholder(.ne));

            const emit_true = asm_.position();
            try asm_.patchRel32(num_nan, emit_true);
            try asm_.patchRel32(num_zero, emit_true);
            try asm_.patchRel32(is_false, emit_true);
            try asm_.patchRel32(is_undef, emit_true);
            try asm_.movImm64(.rax, Value.boolVal(true).rawBits());
            try asm_.store64(try slotMem(.r13, operation.destination), .rax);
            try direct.addCompletion(try asm_.jmpPlaceholder());

            try asm_.patchRel32(is_true, asm_.position());
            try asm_.movImm64(.rax, Value.boolVal(false).rawBits());
            try asm_.store64(try slotMem(.r13, operation.destination), .rax);
            try direct.addCompletion(try asm_.jmpPlaceholder());
            return direct;
        },
        else => return null,
    }
}

fn emitDirectBitwiseBinary(
    asm_: *x86_64.Assembler,
    operation: Operation,
    descriptor: jit.NativeOperationDescriptor,
) !?DirectAccess {
    if (descriptor.input_count != 2) return null;
    const op: bc.Op = @fromBackingInt(@intCast(descriptor.bytecode_op));
    switch (op) {
        .bit_and, .bit_or, .bit_xor, .shl, .shr, .ushr => {},
        else => return null,
    }
    var direct = DirectAccess{};
    try emitExactInt32Operand(asm_, &direct, descriptor.first_input, .rax);
    try emitExactInt32Operand(asm_, &direct, descriptor.first_input + 1, .rcx);
    switch (op) {
        .bit_and => {
            try asm_.aluReg32(.and_, .rax, .rcx);
            try asm_.cvtsi2sd32(.xmm0, .rax);
        },
        .bit_or => {
            try asm_.aluReg32(.or_, .rax, .rcx);
            try asm_.cvtsi2sd32(.xmm0, .rax);
        },
        .bit_xor => {
            try asm_.aluReg32(.xor_, .rax, .rcx);
            try asm_.cvtsi2sd32(.xmm0, .rax);
        },
        .shl => {
            try asm_.shiftCl32(.shl, .rax);
            try asm_.cvtsi2sd32(.xmm0, .rax);
        },
        .shr => {
            try asm_.shiftCl32(.sar, .rax);
            try asm_.cvtsi2sd32(.xmm0, .rax);
        },
        .ushr => {
            try asm_.shiftCl32(.shr, .rax);
            // Zero-extended 32-bit unsigned result fits positive signed 64-bit.
            try asm_.movReg32(.rax, .rax);
            try asm_.cvtsi2sd64(.xmm0, .rax);
        },
        else => unreachable,
    }
    try asm_.storeSd(try slotMem(.r13, operation.destination), .xmm0);
    try direct.addCompletion(try asm_.jmpPlaceholder());
    return direct;
}

fn emitContinuationCheckpoint(
    asm_: *x86_64.Assembler,
    returns: *x86_64.ReturnBranches,
    abi: TargetAbi,
    program: *const Program,
    operation: Operation,
    descriptor: jit.NativeOperationDescriptor,
) !void {
    if (descriptor.continuation_deopt_index == jit.NativeOperationDescriptor.none) return;
    if (descriptor.continuation_deopt_index >= program.deopt_points.len) return error.UnsupportedChunk;
    const point = program.deopt_points[descriptor.continuation_deopt_index];
    try asm_.load64(.rax, frameMem("steps"));
    try asm_.load64(.rcx, Mem.baseDisp(.rax, 0));
    try asm_.load64(.rdx, frameMem("operation_entry_steps"));
    try asm_.aluReg64(.cmp, .rcx, .rdx);
    const unchanged = try asm_.jccPlaceholder(.e);

    try asm_.movImm64(.rax, descriptor.continuation_deopt_index);
    try asm_.store64(frameMem("deopt_index"), .rax);
    try asm_.movImm64(.rax, point.exit_ip);
    try asm_.store64(frameMem("exit_ip"), .rax);
    try asm_.load64(.r10, frameMem("continuation_checkpoint"));
    try asm_.testReg64(.r10, .r10);
    const absent = try asm_.jccPlaceholder(.e);
    try asm_.movReg64(arg0Reg(abi), .rbx);
    try asm_.movImm32(arg1Reg(abi), @intCast(operation.immediate));
    try asm_.callReg(.r10);
    try asm_.testImm32(.rax, 0xff);
    const resume_branch = try asm_.jccPlaceholder(.e);
    if (program.osr != null) {
        try asm_.load64(.r14, frameMem("steps_until_checkpoint"));
        try asm_.load64(.r15, frameMem("steps_until_budget"));
    }
    const done = try asm_.jmpPlaceholder();
    try asm_.patchRel32(resume_branch, asm_.position());
    try asm_.movImm32(.rax, @backingInt(jit.ExitStatus.side_exit));
    try returns.emit(asm_);
    try asm_.patchRel32(absent, asm_.position());
    try asm_.movImm32(.rax, @backingInt(jit.ExitStatus.operation_trap));
    try returns.emit(asm_);
    const end_pos = asm_.position();
    try asm_.patchRel32(done, end_pos);
    try asm_.patchRel32(unchanged, end_pos);
}

fn emitRuntimeResult(
    asm_: *x86_64.Assembler,
    program: *const Program,
    operation: Operation,
) !void {
    if (operation.immediate >= program.native_operations.len or operation.lhs >= 4)
        return error.UnsupportedChunk;
    const descriptor = program.native_operations[operation.immediate];
    if (descriptor.result_count <= operation.lhs or descriptor.result_count > 4)
        return error.UnsupportedChunk;
    const offset = @offsetOf(jit.NativeFrame, "operation_result_bits") +
        @as(usize, operation.lhs) * @sizeOf(u64);
    try asm_.load64(.rax, try frameOffsetMem(offset));
    try asm_.store64(try slotMem(.r13, operation.destination), .rax);
}

fn emitRuntimeOperation(
    asm_: *x86_64.Assembler,
    returns: *x86_64.ReturnBranches,
    abi: TargetAbi,
    program: *const Program,
    operation: Operation,
    unlowered_runtime_ops: *u32,
) !void {
    if (operation.immediate >= program.native_operations.len) return error.UnsupportedChunk;
    const descriptor = program.native_operations[operation.immediate];
    if (descriptor.first_input != operation.lhs or descriptor.step_delta == 0 or
        (descriptor.exceptional_target != jit.NativeOperationDescriptor.none and
            descriptor.exceptional_target >= program.native_exceptional_targets.len))
        return error.UnsupportedChunk;

    const numeric_result = descriptor.flags & jit.NativeOperationDescriptor.numeric_result != 0;
    if (numeric_result) {
        const fast = (try emitDirectGlobalBindingRead(asm_, program, operation, descriptor)) orelse
            (try emitDirectNamedPropertyRead(asm_, program, operation, descriptor)) orelse
            (try emitDirectStringOrDenseArrayLengthRead(asm_, program, operation, descriptor)) orelse
            (try emitDirectDenseArrayRead(asm_, operation, descriptor)) orelse
            (try emitDirectNumberUnary(asm_, operation, descriptor)) orelse
            try emitDirectBitwiseBinary(asm_, operation, descriptor);
        const synchronized_position = asm_.position();
        const synchronized = try emitDirectNumericDataAccess(asm_, abi, operation, descriptor);
        var direct_opt: ?DirectAccess = null;
        if (synchronized) |guarded| {
            var merged = guarded;
            if (fast) |specialized| {
                try specialized.patchFallbacks(asm_, synchronized_position);
                for (specialized.completions[0..specialized.completion_count]) |br| try merged.addCompletion(br);
            }
            direct_opt = merged;
        } else {
            direct_opt = fast;
        }
        if (direct_opt) |*direct| {
            try direct.patchCompletions(asm_, asm_.position());
            const guaranteed_number = switch (@as(bc.Op, @fromBackingInt(@intCast(descriptor.bytecode_op)))) {
                .to_numeric, .pos, .inc, .dec, .neg, .bit_not, .bit_and, .bit_or, .bit_xor, .shl, .shr, .ushr => true,
                else => false,
            };
            if (!guaranteed_number) {
                try asm_.load64(.rax, try slotMem(.r13, operation.destination));
                try asm_.movImm64(.rcx, Value.number_box_mask);
                try asm_.aluReg64(.and_, .rax, .rcx);
                try asm_.aluReg64(.cmp, .rax, .rcx);
                try direct.addFallback(try asm_.jccPlaceholder(.e));
            }
            try emitStepIncrement(asm_, std.math.cast(u12, descriptor.step_delta) orelse return error.UnsupportedChunk);
            const completed = try asm_.jmpPlaceholder();
            try direct.patchFallbacks(asm_, asm_.position());
            try asm_.movImm64(.rax, descriptor.origin);
            try asm_.store64(frameMem("exit_ip"), .rax);
            try asm_.movImm64(.rax, descriptor.deopt_index);
            try asm_.store64(frameMem("deopt_index"), .rax);
            try asm_.movImm64(.rax, operation.immediate);
            try asm_.store64(frameMem("operation_detail"), .rax);
            try asm_.movImm32(.rax, @backingInt(jit.ExitStatus.side_exit));
            try returns.emit(asm_);
            try asm_.patchRel32(completed, asm_.position());
            return;
        }
        // Never publish guaranteed-deopt OSR artifacts for unspecialized numeric_result ops (#180).
        if (program.osr != null) return error.UnsupportedChunk;
        // Unspecialized numeric_result op (e.g. root global binding read): fail closed to side-exit.
        unlowered_runtime_ops.* +|= 1;
        try asm_.movImm64(.rax, descriptor.origin);
        try asm_.store64(frameMem("exit_ip"), .rax);
        try asm_.movImm64(.rax, descriptor.deopt_index);
        try asm_.store64(frameMem("deopt_index"), .rax);
        try asm_.movImm64(.rax, operation.immediate);
        try asm_.store64(frameMem("operation_detail"), .rax);
        try asm_.movImm32(.rax, @backingInt(jit.ExitStatus.side_exit));
        try returns.emit(asm_);
        return;
    }

    try emitStepIncrement(asm_, std.math.cast(u12, descriptor.step_delta) orelse return error.UnsupportedChunk);

    // Pure leaf fast paths never invoke C callbacks or GC, so they run before
    // publishing NativeFrame exit/deopt/continuation metadata.
    var direct_runtime_access = (try emitDirectGlobalBindingRead(asm_, program, operation, descriptor)) orelse
        (try emitDirectNamedPropertyRead(asm_, program, operation, descriptor)) orelse
        (try emitDirectStringOrDenseArrayLengthRead(asm_, program, operation, descriptor)) orelse
        (try emitDirectDenseArrayRead(asm_, operation, descriptor)) orelse
        (try emitDirectNumberUnary(asm_, operation, descriptor)) orelse
        try emitDirectBitwiseBinary(asm_, operation, descriptor);
    const pure_leaf_fast_path = direct_runtime_access != null;
    if (pure_leaf_fast_path) {
        try direct_runtime_access.?.patchFallbacks(asm_, asm_.position());
    }

    if (descriptor.result_count > 1) {
        if (descriptor.result_count > 4) return error.UnsupportedChunk;
        try asm_.movImm64(.rax, Value.undef().rawBits());
        for (0..descriptor.result_count) |ordinal| {
            try asm_.store64(
                try frameOffsetMem(@offsetOf(jit.NativeFrame, "operation_result_bits") + ordinal * @sizeOf(u64)),
                .rax,
            );
        }
    }
    try asm_.movImm64(.rax, descriptor.origin);
    try asm_.store64(frameMem("exit_ip"), .rax);
    try asm_.movImm64(.rax, descriptor.deopt_index);
    try asm_.store64(frameMem("deopt_index"), .rax);
    try asm_.movImm64(.rax, operation.immediate);
    try asm_.store64(frameMem("operation_detail"), .rax);

    if (descriptor.continuation_deopt_index != jit.NativeOperationDescriptor.none) {
        try asm_.load64(.rax, frameMem("steps"));
        try asm_.load64(.rcx, Mem.baseDisp(.rax, 0));
        try asm_.store64(frameMem("operation_entry_steps"), .rcx);
    }

    var secondary_runtime_access: ?DirectAccess = null;
    if (!pure_leaf_fast_path) {
        direct_runtime_access = (try emitDirectNamedPropertyWrite(asm_, abi, program, operation, descriptor)) orelse
            (try emitDirectDenseArrayWrite(asm_, abi, operation, descriptor)) orelse
            try emitDirectDenseArrayAppend(asm_, abi, operation, descriptor);
        if (direct_runtime_access == null) {
            direct_runtime_access = try emitDirectDenseArrayPush(asm_, returns, abi, operation, descriptor);
            if (direct_runtime_access != null) {
                const secondary_position = asm_.position();
                try direct_runtime_access.?.patchFallbacks(asm_, secondary_position);
                secondary_runtime_access = try emitDirectNativeBuiltinCall(asm_, abi, operation, descriptor);
            } else {
                direct_runtime_access = try emitDirectNativeBuiltinCall(asm_, abi, operation, descriptor);
            }
        }
    }
    if (direct_runtime_access == null and secondary_runtime_access == null) {
        unlowered_runtime_ops.* +|= 1;
    }
    const callback_position = asm_.position();
    if (secondary_runtime_access) |direct|
        try direct.patchFallbacks(asm_, callback_position)
    else if (!pure_leaf_fast_path)
        if (direct_runtime_access) |direct|
            try direct.patchFallbacks(asm_, callback_position);

    try asm_.load64(.r10, frameMem("operation"));
    try asm_.testReg64(.r10, .r10);
    const absent = try asm_.jccPlaceholder(.e);
    try asm_.movReg64(arg0Reg(abi), .rbx);
    try asm_.movImm32(arg1Reg(abi), @intCast(operation.immediate));
    try asm_.callReg(.r10);

    const status_position = asm_.position();
    if (secondary_runtime_access) |direct| try direct.patchStatuses(asm_, status_position);
    if (direct_runtime_access) |direct| try direct.patchStatuses(asm_, status_position);

    try asm_.aluImm32(.cmp, .rax, @backingInt(jit.NativeOperationStatus.value));
    const non_value = try asm_.jccPlaceholder(.ne);
    if (descriptor.result_count != 0) {
        const res_off: usize = if (descriptor.result_count == 1)
            @offsetOf(jit.NativeFrame, "operation_value_bits")
        else
            @offsetOf(jit.NativeFrame, "operation_result_bits");
        try asm_.load64(.rax, try frameOffsetMem(res_off));
        try asm_.store64(try slotMem(.r13, operation.destination), .rax);
    }
    if (descriptor.result_count <= 1 and
        (descriptor.bytecode_op != @backingInt(bc.Op.load_binding_ref) or
            descriptor.operand_b & bc.binding_ref_load_with_base == 0))
    {
        try emitContinuationCheckpoint(asm_, returns, abi, program, operation, descriptor);
    }
    const done = try asm_.jmpPlaceholder();

    try asm_.patchRel32(non_value, asm_.position());
    try asm_.aluImm32(.cmp, .rax, @backingInt(jit.NativeOperationStatus.catchable_exception));
    const not_throw = try asm_.jccPlaceholder(.ne);

    if (descriptor.exception_cleanup_operation != jit.NativeOperationDescriptor.none) {
        const cleanup_index = descriptor.exception_cleanup_operation;
        if (cleanup_index >= program.native_operations.len or
            descriptor.exception_cleanup_deopt_index >= program.deopt_points.len)
            return error.UnsupportedChunk;
        const cleanup = program.native_operations[cleanup_index];
        if (cleanup.bytecode_op != @backingInt(bc.Op.enum_end_completion) or cleanup.input_count != 5 or
            cleanup.result_count != 0 or cleanup.first_input > program.scratch_slots or
            5 > program.scratch_slots - cleanup.first_input or cleanup.step_delta == 0)
            return error.UnsupportedChunk;

        try asm_.movImm64(.rax, cleanup.origin);
        try asm_.store64(frameMem("exit_ip"), .rax);
        try asm_.movImm64(.rax, cleanup.deopt_index);
        try asm_.store64(frameMem("deopt_index"), .rax);
        try asm_.movImm64(.rax, cleanup_index);
        try asm_.store64(frameMem("operation_detail"), .rax);
        for (0..3) |enum_slot| {
            const src_slot = std.math.add(u16, descriptor.first_input, @intCast(enum_slot)) catch return error.UnsupportedChunk;
            const dst_slot = std.math.add(u16, cleanup.first_input, @intCast(enum_slot)) catch return error.UnsupportedChunk;
            if (src_slot != dst_slot) {
                try asm_.load64(.rax, try slotMem(.r13, src_slot));
                try asm_.store64(try slotMem(.r13, dst_slot), .rax);
            }
        }
        const cleanup_value_slot = std.math.add(u16, cleanup.first_input, 3) catch return error.UnsupportedChunk;
        const cleanup_kind_slot = std.math.add(u16, cleanup.first_input, 4) catch return error.UnsupportedChunk;
        try asm_.load64(.rax, frameMem("operation_value_bits"));
        try asm_.store64(try slotMem(.r13, cleanup_value_slot), .rax);
        try asm_.movImm64(.rax, Value.num(1).rawBits());
        try asm_.store64(try slotMem(.r13, cleanup_kind_slot), .rax);

        try asm_.load64(.r10, frameMem("operation"));
        try asm_.testReg64(.r10, .r10);
        const cleanup_absent = try asm_.jccPlaceholder(.e);
        try asm_.movReg64(arg0Reg(abi), .rbx);
        try asm_.movImm32(arg1Reg(abi), cleanup_index);
        try asm_.callReg(.r10);
        try asm_.aluImm32(.cmp, .rax, @backingInt(jit.NativeOperationStatus.value));
        const cleanup_not_value = try asm_.jccPlaceholder(.ne);
        try emitStepIncrement(asm_, std.math.cast(u12, cleanup.step_delta) orelse return error.UnsupportedChunk);
        try asm_.movImm64(.rax, descriptor.exception_cleanup_exit_ip);
        try asm_.store64(frameMem("exit_ip"), .rax);
        try asm_.movImm64(.rax, descriptor.exception_cleanup_deopt_index);
        try asm_.store64(frameMem("deopt_index"), .rax);
        try asm_.movImm64(.rax, cleanup_index);
        try asm_.store64(frameMem("operation_detail"), .rax);
        try asm_.movImm32(.rax, @backingInt(jit.ExitStatus.side_exit));
        try returns.emit(asm_);
        const cleanup_trap = asm_.position();
        try asm_.patchRel32(cleanup_absent, cleanup_trap);
        try asm_.patchRel32(cleanup_not_value, cleanup_trap);
        try asm_.movImm32(.rax, @backingInt(jit.ExitStatus.operation_trap));
        try returns.emit(asm_);
    }

    try asm_.movImm32(
        .rax,
        @intCast(@backingInt(if (descriptor.exceptional_target == jit.NativeOperationDescriptor.none)
            jit.ExitStatus.throw
        else
            jit.ExitStatus.operation_exception)),
    );
    try returns.emit(asm_);

    try asm_.patchRel32(not_throw, asm_.position());
    try asm_.aluImm32(.cmp, .rax, @backingInt(jit.NativeOperationStatus.invalidated));
    const trap = try asm_.jccPlaceholder(.ne);
    try asm_.movImm32(.rax, @backingInt(jit.ExitStatus.invalidated));
    try returns.emit(asm_);

    try asm_.patchRel32(trap, asm_.position());
    try asm_.aluImm32(.cmp, .rax, @backingInt(jit.NativeOperationStatus.out_of_memory));
    const op_trap = try asm_.jccPlaceholder(.ne);
    try asm_.movImm32(.rax, @backingInt(jit.ExitStatus.stop));
    try returns.emit(asm_);

    const trap_pos = asm_.position();
    try asm_.patchRel32(absent, trap_pos);
    try asm_.patchRel32(op_trap, trap_pos);
    try asm_.movImm32(.rax, @backingInt(jit.ExitStatus.operation_trap));
    try returns.emit(asm_);

    const completion_pos = asm_.position();
    try asm_.patchRel32(done, completion_pos);
    if (direct_runtime_access) |direct| try direct.patchCompletions(asm_, completion_pos);
    if (secondary_runtime_access) |direct| try direct.patchCompletions(asm_, completion_pos);
}

fn emitOperation(
    asm_: *x86_64.Assembler,
    returns: *x86_64.ReturnBranches,
    abi: TargetAbi,
    program: *const Program,
    operation: Operation,
    unlowered_runtime_ops: *u32,
) !void {
    switch (operation.kind) {
        .copy => {
            if (operation.destination == operation.lhs) return;
            try asm_.load64(.rax, try slotMem(.r13, operation.lhs));
            try asm_.store64(try slotMem(.r13, operation.destination), .rax);
        },
        .argument => {
            try asm_.load64(.rax, try slotMem(.r12, operation.immediate));
            try asm_.store64(try slotMem(.r13, operation.destination), .rax);
        },
        .frame_slot, .constant => {
            try asm_.movImm64(.rax, operation.immediate);
            try asm_.store64(try slotMem(.r13, operation.destination), .rax);
        },
        .add, .sub, .mul, .div => {
            try asm_.loadSd(.xmm0, try slotMem(.r13, operation.lhs));
            try asm_.loadSd(.xmm1, try slotMem(.r13, operation.rhs));
            switch (operation.kind) {
                .add => try asm_.addsd(.xmm0, .xmm1),
                .sub => try asm_.subsd(.xmm0, .xmm1),
                .mul => try asm_.mulsd(.xmm0, .xmm1),
                .div => try asm_.divsd(.xmm0, .xmm1),
                else => unreachable,
            }
            // Canonicalize x86-64 negative qNaN (0xFFF8...) so it never collides with NaN-box tags.
            try emitCanonicalNumber(asm_, .rax, .xmm0);
            try asm_.store64(try slotMem(.r13, operation.destination), .rax);
        },
        .mod => {
            try asm_.loadSd(.xmm0, try slotMem(.r13, operation.lhs));
            try asm_.loadSd(.xmm1, try slotMem(.r13, operation.rhs));
            // Positive exact uint32 fast path matching AArch64.
            try asm_.cvttsd2si64(.rax, .xmm0);
            try asm_.movReg64(.r8, .rax);
            try asm_.aluImm64(.sub, .r8, 1);
            try asm_.movImm64(.r9, 0xffff_fffe);
            try asm_.aluReg64(.cmp, .r8, .r9);
            const lhs_range = try asm_.jccPlaceholder(.a);
            try asm_.cvtsi2sd64(.xmm2, .rax);
            try asm_.ucomisd(.xmm0, .xmm2);
            const lhs_nan = try asm_.jccPlaceholder(.p);
            const lhs_neq = try asm_.jccPlaceholder(.ne);

            try asm_.cvttsd2si64(.rcx, .xmm1);
            try asm_.movReg64(.r8, .rcx);
            try asm_.aluImm64(.sub, .r8, 1);
            try asm_.aluReg64(.cmp, .r8, .r9);
            const rhs_range = try asm_.jccPlaceholder(.a);
            try asm_.cvtsi2sd64(.xmm2, .rcx);
            try asm_.ucomisd(.xmm1, .xmm2);
            const rhs_nan = try asm_.jccPlaceholder(.p);
            const rhs_neq = try asm_.jccPlaceholder(.ne);

            try asm_.movImm32(.rdx, 0);
            try asm_.div32(.rcx);
            try asm_.cvtsi2sd64(.xmm0, .rdx);
            try asm_.storeSd(try slotMem(.r13, operation.destination), .xmm0);
            const fast_done = try asm_.jmpPlaceholder();

            const slow_mod = asm_.position();
            try asm_.patchRel32(lhs_range, slow_mod);
            try asm_.patchRel32(lhs_nan, slow_mod);
            try asm_.patchRel32(lhs_neq, slow_mod);
            try asm_.patchRel32(rhs_range, slow_mod);
            try asm_.patchRel32(rhs_nan, slow_mod);
            try asm_.patchRel32(rhs_neq, slow_mod);
            try asm_.load64(.r10, frameMem("remainder"));
            try asm_.testReg64(.r10, .r10);
            const absent = try asm_.jccPlaceholder(.e);
            try asm_.callReg(.r10);
            try emitCanonicalNumber(asm_, .rax, .xmm0);
            try asm_.store64(try slotMem(.r13, operation.destination), .rax);
            const done = try asm_.jmpPlaceholder();

            try asm_.patchRel32(absent, asm_.position());
            try asm_.movImm32(.rax, @backingInt(jit.ExitStatus.operation_trap));
            try returns.emit(asm_);
            const end_mod = asm_.position();
            try asm_.patchRel32(fast_done, end_mod);
            try asm_.patchRel32(done, end_mod);
        },
        .lt, .le, .gt, .ge, .eq, .neq => {
            try asm_.loadSd(.xmm0, try slotMem(.r13, operation.lhs));
            try asm_.loadSd(.xmm1, try slotMem(.r13, operation.rhs));
            switch (operation.kind) {
                .gt => {
                    try asm_.ucomisd(.xmm0, .xmm1);
                    try asm_.setcc(.a, .rax);
                    try asm_.movzxByteTo32(.rax, .rax);
                },
                .ge => {
                    try asm_.ucomisd(.xmm0, .xmm1);
                    try asm_.setcc(.ae, .rax);
                    try asm_.movzxByteTo32(.rax, .rax);
                },
                .lt => {
                    try asm_.ucomisd(.xmm1, .xmm0);
                    try asm_.setcc(.a, .rax);
                    try asm_.movzxByteTo32(.rax, .rax);
                },
                .le => {
                    try asm_.ucomisd(.xmm1, .xmm0);
                    try asm_.setcc(.ae, .rax);
                    try asm_.movzxByteTo32(.rax, .rax);
                },
                .eq => {
                    try asm_.ucomisd(.xmm0, .xmm1);
                    try asm_.setcc(.e, .rax);
                    try asm_.setcc(.np, .rcx);
                    try asm_.movzxByteTo32(.rax, .rax);
                    try asm_.movzxByteTo32(.rcx, .rcx);
                    try asm_.aluReg32(.and_, .rax, .rcx);
                },
                .neq => {
                    try asm_.ucomisd(.xmm0, .xmm1);
                    try asm_.setcc(.ne, .rax);
                    try asm_.setcc(.p, .rcx);
                    try asm_.movzxByteTo32(.rax, .rax);
                    try asm_.movzxByteTo32(.rcx, .rcx);
                    try asm_.aluReg32(.or_, .rax, .rcx);
                },
                else => unreachable,
            }
            try asm_.movImm64(.rcx, Value.boolVal(false).rawBits());
            try asm_.aluReg64(.add, .rax, .rcx);
            try asm_.store64(try slotMem(.r13, operation.destination), .rax);
        },
        .runtime_operation => try emitRuntimeOperation(asm_, returns, abi, program, operation, unlowered_runtime_ops),
        .runtime_result => try emitRuntimeResult(asm_, program, operation),
        .branch_predicate => {
            const op: bc.Op = @fromBackingInt(@intCast(operation.immediate));
            const nullish = op == .jump_if_nullish_peek or op == .jump_if_not_nullish_peek;
            try asm_.load64(.rax, try slotMem(.r13, operation.lhs));
            if (nullish) {
                try asm_.movImm64(.rcx, Value.undef().rawBits());
                try asm_.aluReg64(.cmp, .rax, .rcx);
                const is_undef = try asm_.jccPlaceholder(.e);
                try asm_.movImm64(.rcx, Value.nul().rawBits());
                try asm_.aluReg64(.cmp, .rax, .rcx);
                const is_null = try asm_.jccPlaceholder(.e);
                try asm_.movImm64(.rax, Value.boolVal(false).rawBits());
                const not_nullish_done = try asm_.jmpPlaceholder();
                const nullish_true = asm_.position();
                try asm_.patchRel32(is_undef, nullish_true);
                try asm_.patchRel32(is_null, nullish_true);
                try asm_.movImm64(.rax, Value.boolVal(true).rawBits());
                try asm_.patchRel32(not_nullish_done, asm_.position());
                try asm_.store64(try slotMem(.r13, operation.destination), .rax);
            } else {
                try asm_.movImm64(.rcx, Value.number_box_mask);
                try asm_.movReg64(.rdx, .rax);
                try asm_.aluReg64(.and_, .rdx, .rcx);
                try asm_.aluReg64(.cmp, .rdx, .rcx);
                const not_number = try asm_.jccPlaceholder(.e);
                try asm_.movqFromGpr(.xmm0, .rax);
                try asm_.pxor(.xmm1, .xmm1);
                try asm_.ucomisd(.xmm0, .xmm1);
                const num_nan = try asm_.jccPlaceholder(.p);
                const num_zero = try asm_.jccPlaceholder(.e);
                try asm_.movImm64(.rax, Value.boolVal(true).rawBits());
                const num_true_done = try asm_.jmpPlaceholder();

                try asm_.patchRel32(not_number, asm_.position());
                try asm_.movImm64(.rcx, Value.boolVal(false).rawBits());
                try asm_.aluReg64(.cmp, .rax, .rcx);
                const is_bool_false = try asm_.jccPlaceholder(.e);
                try asm_.movImm64(.rcx, Value.boolVal(true).rawBits());
                try asm_.aluReg64(.cmp, .rax, .rcx);
                const is_bool_true = try asm_.jccPlaceholder(.e);
                try asm_.movImm64(.rcx, Value.undef().rawBits());
                try asm_.aluReg64(.cmp, .rax, .rcx);
                const is_undef = try asm_.jccPlaceholder(.e);
                try asm_.movImm64(.rcx, Value.nul().rawBits());
                try asm_.aluReg64(.cmp, .rax, .rcx);
                const is_null = try asm_.jccPlaceholder(.e);

                try asm_.movReg64(arg0Reg(abi), .rax);
                try asm_.movImm32(arg1Reg(abi), 0);
                try asm_.load64(.r10, frameMem("evaluate_branch_predicate"));
                try asm_.testReg64(.r10, .r10);
                const eval_present = try asm_.jccPlaceholder(.ne);
                try asm_.movImm32(.rax, @backingInt(jit.ExitStatus.operation_trap));
                try returns.emit(asm_);
                try asm_.patchRel32(eval_present, asm_.position());
                try asm_.callReg(.r10);
                const slow_done = try asm_.jmpPlaceholder();

                const falsy_label = asm_.position();
                try asm_.patchRel32(num_zero, falsy_label);
                try asm_.patchRel32(num_nan, falsy_label);
                try asm_.patchRel32(is_undef, falsy_label);
                try asm_.patchRel32(is_null, falsy_label);
                try asm_.movImm64(.rax, Value.boolVal(false).rawBits());

                const end_pred = asm_.position();
                try asm_.patchRel32(num_true_done, end_pred);
                try asm_.patchRel32(is_bool_false, end_pred);
                try asm_.patchRel32(is_bool_true, end_pred);
                try asm_.patchRel32(slow_done, end_pred);
                try asm_.store64(try slotMem(.r13, operation.destination), .rax);
            }
        },
        .runtime_base => {
            try asm_.load64(.rax, frameMem("operation_base_bits"));
            try asm_.store64(try slotMem(.r13, operation.destination), .rax);
        },
    }
}

fn emitMappedOperation(
    asm_: *x86_64.Assembler,
    returns: *x86_64.ReturnBranches,
    abi: TargetAbi,
    program: *const Program,
    operation: Operation,
    pc_map: *jit.NativePcMapBuilder,
    unlowered_runtime_ops: *u32,
) !void {
    try pc_map.mark(asm_.position(), if (operation.origin) |origin| @as(usize, origin) else null);
    try emitOperation(asm_, returns, abi, program, operation, unlowered_runtime_ops);
    var producer: ?Operation = null;
    if (operation.kind == .runtime_result) {
        if (operation.immediate >= program.native_operations.len) return error.UnsupportedChunk;
        const descriptor = program.native_operations[operation.immediate];
        if (operation.lhs + 1 == descriptor.result_count) {
            for (program.operations) |candidate| {
                if (candidate.kind != .runtime_operation or candidate.immediate != operation.immediate or candidate.origin != operation.origin) continue;
                if (producer != null) return error.UnsupportedChunk;
                producer = candidate;
            }
            if (producer == null) return error.UnsupportedChunk;
            try asm_.movImm64(.rax, Value.undef().rawBits());
            for (0..descriptor.result_count) |ordinal| {
                try asm_.store64(
                    try frameOffsetMem(@offsetOf(jit.NativeFrame, "operation_result_bits") + ordinal * @sizeOf(u64)),
                    .rax,
                );
            }
        }
    } else if (operation.kind == .runtime_base) {
        for (program.operations) |candidate| {
            if (candidate.kind != .runtime_operation or candidate.destination != operation.lhs or candidate.origin != operation.origin) continue;
            if (producer != null) return error.UnsupportedChunk;
            producer = candidate;
        }
        if (producer == null) return error.UnsupportedChunk;
    }
    if (producer) |completed| {
        const descriptor = program.native_operations[completed.immediate];
        if (descriptor.flags & jit.NativeOperationDescriptor.numeric_result == 0) {
            try emitContinuationCheckpoint(asm_, returns, abi, program, completed, descriptor);
        }
    }
}

fn emitBlockOperations(
    asm_: *x86_64.Assembler,
    returns: *x86_64.ReturnBranches,
    abi: TargetAbi,
    program: *const Program,
    block: u32,
    pc_map: *jit.NativePcMapBuilder,
    unlowered_runtime_ops: *u32,
) !void {
    for (program.operations) |operation| if (operation.block == block)
        try emitMappedOperation(asm_, returns, abi, program, operation, pc_map, unlowered_runtime_ops);
}

fn runtimeOperationSteps(program: *const Program) !u32 {
    var total: u32 = 0;
    for (program.operations) |operation| if (operation.kind == .runtime_operation) {
        if (operation.immediate >= program.native_operations.len) return error.UnsupportedChunk;
        total = std.math.add(u32, total, program.native_operations[operation.immediate].step_delta) catch
            return error.UnsupportedChunk;
    };
    return total;
}

fn emitBlockStepSuffix(asm_: *x86_64.Assembler, program: *const Program, block: u32, steps: u12) !void {
    var runtime_steps: u32 = 0;
    for (program.operations) |operation| if (operation.block == block and operation.kind == .runtime_operation) {
        if (operation.immediate >= program.native_operations.len) return error.UnsupportedChunk;
        runtime_steps = std.math.add(u32, runtime_steps, program.native_operations[operation.immediate].step_delta) catch
            return error.UnsupportedChunk;
    };
    if (runtime_steps > steps) return error.UnsupportedChunk;
    const suffix: u12 = @intCast(steps - runtime_steps);
    if (suffix != 0) try emitStepIncrement(asm_, suffix);
}

fn emitLoopRegionTarget(
    asm_: *x86_64.Assembler,
    returns: *x86_64.ReturnBranches,
    abi: TargetAbi,
    program: *const Program,
    target: LoopRegionTarget,
    loop_top: usize,
    entry_deopt_index: u16,
    patches: *std.ArrayListUnmanaged(LoopRegionPatch),
    pc_map: *jit.NativePcMapBuilder,
    unlowered_runtime_ops: *u32,
    scratch_allocator: std.mem.Allocator,
) !void {
    switch (target.kind) {
        .block => {
            try emitBlockOperations(asm_, returns, abi, program, target.operations_block, pc_map, unlowered_runtime_ops);
            if (target.moving_safepoint) {
                try pc_map.mark(asm_.position(), program.deopt_points[target.safepoint_deopt_index].exit_ip);
                try emitMovingSafepointPoll(
                    asm_,
                    abi,
                    target.safepoint_deopt_index,
                    program.deopt_points[target.safepoint_deopt_index].exit_ip,
                );
                if (program.observe_loop_backedges) try emitBackedgeObserver(asm_);
            }
            try patches.append(scratch_allocator, .{
                .at = try asm_.jmpPlaceholder(),
                .target_block = target.block,
            });
        },
        .header => {
            try emitBlockOperations(asm_, returns, abi, program, target.operations_block, pc_map, unlowered_runtime_ops);
            try pc_map.mark(asm_.position(), program.deopt_points[entry_deopt_index].exit_ip);
            try emitMovingSafepointPoll(
                asm_,
                abi,
                entry_deopt_index,
                program.deopt_points[entry_deopt_index].exit_ip,
            );
            if (program.observe_loop_backedges) try emitBackedgeObserver(asm_);
            const backedge = try asm_.jmpPlaceholder();
            try asm_.patchRel32(backedge, loop_top);
        },
        .exit => {
            try pc_map.mark(asm_.position(), program.deopt_points[target.deopt_index].exit_ip);
            try emitSideExit(
                asm_,
                returns,
                target.deopt_index,
                program.deopt_points[target.deopt_index].exit_ip,
            );
        },
    }
}

/// Compile a verified `optimizer_compiler.Program` to x86-64 machine code for `abi`.
pub fn compileProgramCode(
    allocator: std.mem.Allocator,
    program: *const Program,
    native_observability: bool,
    abi: TargetAbi,
    mitigations: MitigationPolicy,
) !CompiledProgramBytes {
    if (abi.isa() != .x86_64) return error.UnsupportedTarget;
    try program.verify();

    var asm_ = try x86_64.Assembler.initDynamic(
        allocator,
        @as(usize, program.operations.len) * 192 + @as(usize, program.loop_region_blocks.len) * 256 + 2048,
    );
    defer asm_.deinit();
    var returns = x86_64.ReturnBranches.init(allocator);
    defer returns.deinit();
    var pc_map = jit.NativePcMapBuilder.init(allocator, native_observability);
    defer pc_map.deinit();
    var unlowered_runtime_ops: u32 = 0;

    try pc_map.mark(0, null);
    if (mitigations.x86_cet_ibt) try asm_.endbr64();
    try asm_.pushReg(.rbp);
    try asm_.movReg64(.rbp, .rsp);
    try asm_.pushReg(.rbx);
    try asm_.pushReg(.r12);
    try asm_.pushReg(.r13);
    try asm_.pushReg(.r14);
    try asm_.pushReg(.r15);
    try asm_.aluImm64(.sub, .rsp, frame_alloc_bytes);

    try asm_.movReg64(.rbx, arg0Reg(abi));
    try asm_.load64(.r12, frameMem("slots"));
    try asm_.load64(.r13, frameMem("scratch"));
    try emitInvalidationPoll(&asm_, &returns);

    for (program.operations) |operation| if (operation.block == optimizer.Block.none)
        try emitMappedOperation(&asm_, &returns, abi, program, operation, &pc_map, &unlowered_runtime_ops);

    if (program.side_exit) |side_exit| {
        for (program.operations) |operation| if ((program.deterministic_path and operation.block != optimizer.Block.none) or
            (!program.deterministic_path and operation.block == program.execution_block))
            try emitMappedOperation(&asm_, &returns, abi, program, operation, &pc_map, &unlowered_runtime_ops);
        const runtime_steps = try runtimeOperationSteps(program);
        if (runtime_steps > side_exit.steps) return error.UnsupportedChunk;
        const remaining_steps: u12 = @intCast(side_exit.steps - runtime_steps);
        if (remaining_steps != 0) try emitStepIncrement(&asm_, remaining_steps);
        try pc_map.mark(asm_.position(), program.deopt_points[side_exit.deopt_index].exit_ip);
        try emitSideExit(&asm_, &returns, side_exit.deopt_index, program.deopt_points[side_exit.deopt_index].exit_ip);
    } else if (program.finally_dispatch) |dispatch| {
        for (program.operations) |operation| if ((program.deterministic_path and operation.block != optimizer.Block.none) or
            (!program.deterministic_path and operation.block == program.execution_block))
            try emitMappedOperation(&asm_, &returns, abi, program, operation, &pc_map, &unlowered_runtime_ops);
        const runtime_steps = try runtimeOperationSteps(program);
        if (runtime_steps > dispatch.steps) return error.UnsupportedChunk;
        const remaining_steps: u12 = @intCast(dispatch.steps - runtime_steps);
        if (remaining_steps != 0) try emitStepIncrement(&asm_, remaining_steps);
        try pc_map.mark(asm_.position(), program.deopt_points[dispatch.deopt_index].exit_ip);
        try emitFinallyDispatch(&asm_, &returns, program, dispatch);
    } else if (program.side_exit_branch) |branch| if (branch.entry_deopt_index) |entry_deopt_index| {
        try asm_.load64(.r14, frameMem("steps_until_checkpoint"));
        try asm_.load64(.r15, frameMem("steps_until_budget"));
        try asm_.movImm32(.rax, moving_safepoint_backedge_interval);
        try asm_.store64(safepointCounterMem(), .rax);

        const loop_top = asm_.position();
        try pc_map.mark(loop_top, program.deopt_points[entry_deopt_index].exit_ip);
        const invalidated = try emitInvalidationSideExitPoll(&asm_);
        try asm_.aluImm64(.cmp, .r14, @intCast(branch.true_steps));
        const checkpoint_exit = try asm_.jccPlaceholder(.be);
        try asm_.aluImm64(.cmp, .r15, @intCast(branch.true_steps));
        const budget_exit = try asm_.jccPlaceholder(.b);

        for (program.operations) |operation| if (operation.block == program.execution_block)
            try emitMappedOperation(&asm_, &returns, abi, program, operation, &pc_map, &unlowered_runtime_ops);
        if (program.loop_region_blocks.len != 0) {
            if (program.loop_region_header_runtime_steps > program.loop_region_header_steps) return error.UnsupportedChunk;
            const header_remaining = program.loop_region_header_steps - program.loop_region_header_runtime_steps;
            if (header_remaining != 0) try emitStepIncrement(&asm_, header_remaining);
            try asm_.aluImm64(.sub, .r14, @intCast(program.loop_region_header_steps));
            try asm_.aluImm64(.sub, .r15, @intCast(program.loop_region_header_steps));
        }
        try pc_map.mark(asm_.position(), branch.origin);
        try asm_.load64(.rax, try slotMem(.r13, branch.condition));
        try asm_.movImm64(.rcx, Value.boolVal(false).rawBits());
        try asm_.aluReg64(.cmp, .rax, .rcx);
        const false_jump = try asm_.jccPlaceholder(.e);

        if (program.loop_region_blocks.len != 0) {
            var patches: std.ArrayListUnmanaged(LoopRegionPatch) = .empty;
            defer patches.deinit(allocator);
            const block_positions = try allocator.alloc(usize, program.loop_region_blocks.len);
            defer allocator.free(block_positions);

            try emitBlockOperations(&asm_, &returns, abi, program, program.loop_region_entry_operations_block, &pc_map, &unlowered_runtime_ops);
            for (program.loop_region_blocks, 0..) |region, region_index| {
                block_positions[region_index] = asm_.position();
                try pc_map.mark(block_positions[region_index], program.deopt_points[region.entry_deopt_index].exit_ip);
                var region_invalidated: ?usize = null;
                var region_checkpoint: ?usize = null;
                var region_budget: ?usize = null;
                if (program.loop_region_dynamic_checks) {
                    region_invalidated = try emitInvalidationSideExitPoll(&asm_);
                    try asm_.aluImm64(.cmp, .r14, @intCast(region.steps));
                    region_checkpoint = try asm_.jccPlaceholder(.be);
                    try asm_.aluImm64(.cmp, .r15, @intCast(region.steps));
                    region_budget = try asm_.jccPlaceholder(.b);
                }
                try emitBlockOperations(&asm_, &returns, abi, program, region.block, &pc_map, &unlowered_runtime_ops);
                if (region.runtime_steps > region.steps) return error.UnsupportedChunk;
                const remaining_steps = region.steps - region.runtime_steps;
                if (remaining_steps != 0) try emitStepIncrement(&asm_, remaining_steps);
                if (region.steps != 0) {
                    try asm_.aluImm64(.sub, .r14, @intCast(region.steps));
                    try asm_.aluImm64(.sub, .r15, @intCast(region.steps));
                }
                if (region.successor_count == 1) {
                    try emitLoopRegionTarget(
                        &asm_,
                        &returns,
                        abi,
                        program,
                        region.successors[0],
                        loop_top,
                        entry_deopt_index,
                        &patches,
                        &pc_map,
                        &unlowered_runtime_ops,
                        allocator,
                    );
                } else {
                    try pc_map.mark(
                        asm_.position(),
                        if (region.condition_origin) |origin| @as(usize, origin) else null,
                    );
                    try asm_.load64(.rax, try slotMem(.r13, region.condition));
                    try asm_.movImm64(.rcx, Value.boolVal(false).rawBits());
                    try asm_.aluReg64(.cmp, .rax, .rcx);
                    const false_edge = try asm_.jccPlaceholder(.e);
                    try emitLoopRegionTarget(
                        &asm_,
                        &returns,
                        abi,
                        program,
                        region.successors[1],
                        loop_top,
                        entry_deopt_index,
                        &patches,
                        &pc_map,
                        &unlowered_runtime_ops,
                        allocator,
                    );
                    try asm_.patchRel32(false_edge, asm_.position());
                    try emitLoopRegionTarget(
                        &asm_,
                        &returns,
                        abi,
                        program,
                        region.successors[0],
                        loop_top,
                        entry_deopt_index,
                        &patches,
                        &pc_map,
                        &unlowered_runtime_ops,
                        allocator,
                    );
                }
                if (program.loop_region_dynamic_checks) {
                    const region_poll_exit = asm_.position();
                    try asm_.patchRel32(region_invalidated.?, region_poll_exit);
                    try asm_.patchRel32(region_checkpoint.?, region_poll_exit);
                    try asm_.patchRel32(region_budget.?, region_poll_exit);
                    try pc_map.mark(region_poll_exit, program.deopt_points[region.entry_deopt_index].exit_ip);
                    try emitSideExit(
                        &asm_,
                        &returns,
                        region.entry_deopt_index,
                        program.deopt_points[region.entry_deopt_index].exit_ip,
                    );
                }
            }
            for (patches.items) |patch| {
                var target_position: ?usize = null;
                for (program.loop_region_blocks, block_positions) |region, position| {
                    if (region.block != patch.target_block) continue;
                    if (target_position != null) return error.UnsupportedChunk;
                    target_position = position;
                }
                try asm_.patchRel32(patch.at, target_position orelse return error.UnsupportedChunk);
            }
        } else {
            for (program.loop_exit_guards) |guard| {
                try emitBlockOperations(&asm_, &returns, abi, program, guard.entry_block, &pc_map, &unlowered_runtime_ops);
                try pc_map.mark(asm_.position(), guard.origin);
                try asm_.load64(.rax, try slotMem(.r13, guard.condition));
                try asm_.movImm64(.rcx, Value.boolVal(false).rawBits());
                try asm_.aluReg64(.cmp, .rax, .rcx);
                const continue_jump = try asm_.jccPlaceholder(if (guard.exit_on_true) .e else .ne);
                if (guard.exit_from != guard.entry_block)
                    try emitBlockOperations(&asm_, &returns, abi, program, guard.exit_block, &pc_map, &unlowered_runtime_ops);
                try emitStepIncrement(&asm_, guard.exit_steps);
                try pc_map.mark(asm_.position(), program.deopt_points[guard.exit_deopt_index].exit_ip);
                try emitSideExit(&asm_, &returns, guard.exit_deopt_index, program.deopt_points[guard.exit_deopt_index].exit_ip);
                const continue_target = asm_.position();
                try asm_.patchRel32(continue_jump, continue_target);
                try pc_map.mark(continue_target, null);
            }
            for (program.loop_latch_guards) |guard| {
                try emitBlockOperations(&asm_, &returns, abi, program, guard.entry_block, &pc_map, &unlowered_runtime_ops);
                try pc_map.mark(asm_.position(), guard.origin);
                try asm_.load64(.rax, try slotMem(.r13, guard.condition));
                try asm_.movImm64(.rcx, Value.boolVal(false).rawBits());
                try asm_.aluReg64(.cmp, .rax, .rcx);
                const continue_jump = try asm_.jccPlaceholder(if (guard.backedge_on_true) .e else .ne);
                try emitBlockOperations(&asm_, &returns, abi, program, guard.operations_block, &pc_map, &unlowered_runtime_ops);
                try emitStepIncrement(&asm_, guard.backedge_steps);
                try asm_.aluImm64(.sub, .r14, @intCast(guard.backedge_steps));
                try asm_.aluImm64(.sub, .r15, @intCast(guard.backedge_steps));
                try pc_map.mark(asm_.position(), program.deopt_points[entry_deopt_index].exit_ip);
                try emitMovingSafepointPoll(&asm_, abi, entry_deopt_index, program.deopt_points[entry_deopt_index].exit_ip);
                if (program.observe_loop_backedges) try emitBackedgeObserver(&asm_);
                const guarded_backedge = try asm_.jmpPlaceholder();
                try asm_.patchRel32(guarded_backedge, loop_top);
                const continue_target = asm_.position();
                try asm_.patchRel32(continue_jump, continue_target);
                try pc_map.mark(continue_target, null);
            }
            if (program.loop_branches.len != 0) {
                try emitStepIncrement(&asm_, branch.loop_prefix_steps);
                try asm_.aluImm64(.sub, .r14, @intCast(branch.loop_prefix_steps));
                try asm_.aluImm64(.sub, .r15, @intCast(branch.loop_prefix_steps));
                for (program.loop_branches) |segment| {
                    try emitBlockOperations(&asm_, &returns, abi, program, segment.entry_block, &pc_map, &unlowered_runtime_ops);
                    try pc_map.mark(asm_.position(), segment.origin);
                    try asm_.load64(.rax, try slotMem(.r13, segment.condition));
                    try asm_.movImm64(.rcx, Value.boolVal(false).rawBits());
                    try asm_.aluReg64(.cmp, .rax, .rcx);
                    const segment_false_jump = try asm_.jccPlaceholder(.e);

                    try emitBlockOperations(&asm_, &returns, abi, program, segment.true_block, &pc_map, &unlowered_runtime_ops);
                    if (segment.emit_merge) if (segment.merge_block) |merge_block|
                        try emitBlockOperations(&asm_, &returns, abi, program, merge_block, &pc_map, &unlowered_runtime_ops);
                    try emitStepIncrement(&asm_, segment.true_steps);
                    try asm_.aluImm64(.sub, .r14, @intCast(segment.true_steps));
                    try asm_.aluImm64(.sub, .r15, @intCast(segment.true_steps));
                    const true_join = try asm_.jmpPlaceholder();

                    const false_target = asm_.position();
                    try asm_.patchRel32(segment_false_jump, false_target);
                    try pc_map.mark(false_target, null);
                    try emitBlockOperations(&asm_, &returns, abi, program, segment.false_block, &pc_map, &unlowered_runtime_ops);
                    if (segment.emit_merge) if (segment.merge_block) |merge_block|
                        try emitBlockOperations(&asm_, &returns, abi, program, merge_block, &pc_map, &unlowered_runtime_ops);
                    try emitStepIncrement(&asm_, segment.false_steps);
                    try asm_.aluImm64(.sub, .r14, @intCast(segment.false_steps));
                    try asm_.aluImm64(.sub, .r15, @intCast(segment.false_steps));
                    const join = asm_.position();
                    try asm_.patchRel32(true_join, join);
                    try pc_map.mark(join, null);
                }
                try pc_map.mark(asm_.position(), program.deopt_points[entry_deopt_index].exit_ip);
                try emitMovingSafepointPoll(&asm_, abi, entry_deopt_index, program.deopt_points[entry_deopt_index].exit_ip);
                if (program.observe_loop_backedges) try emitBackedgeObserver(&asm_);
                const backedge = try asm_.jmpPlaceholder();
                try asm_.patchRel32(backedge, loop_top);
            } else {
                try emitBlockOperations(&asm_, &returns, abi, program, branch.true_block.?, &pc_map, &unlowered_runtime_ops);
                try emitStepIncrement(&asm_, branch.backedge_steps);
                try asm_.aluImm64(.sub, .r14, @intCast(branch.backedge_steps));
                try asm_.aluImm64(.sub, .r15, @intCast(branch.backedge_steps));
                try pc_map.mark(asm_.position(), program.deopt_points[entry_deopt_index].exit_ip);
                try emitMovingSafepointPoll(&asm_, abi, entry_deopt_index, program.deopt_points[entry_deopt_index].exit_ip);
                if (program.observe_loop_backedges) try emitBackedgeObserver(&asm_);
                const backedge = try asm_.jmpPlaceholder();
                try asm_.patchRel32(backedge, loop_top);
            }
        }

        const false_target = asm_.position();
        try asm_.patchRel32(false_jump, false_target);
        try pc_map.mark(false_target, program.deopt_points[branch.false_deopt_index].exit_ip);
        if (program.loop_region_blocks.len == 0) try emitStepIncrement(&asm_, branch.false_steps);
        try emitSideExit(&asm_, &returns, branch.false_deopt_index, program.deopt_points[branch.false_deopt_index].exit_ip);

        const poll_exit = asm_.position();
        try asm_.patchRel32(invalidated, poll_exit);
        try asm_.patchRel32(checkpoint_exit, poll_exit);
        try asm_.patchRel32(budget_exit, poll_exit);
        try pc_map.mark(poll_exit, program.deopt_points[entry_deopt_index].exit_ip);
        try emitSideExit(&asm_, &returns, entry_deopt_index, program.deopt_points[entry_deopt_index].exit_ip);
    } else {
        for (program.operations) |operation| if (operation.block == program.execution_block)
            try emitMappedOperation(&asm_, &returns, abi, program, operation, &pc_map, &unlowered_runtime_ops);
        try pc_map.mark(asm_.position(), branch.origin);
        try asm_.load64(.rax, try slotMem(.r13, branch.condition));
        try asm_.movImm64(.rcx, Value.boolVal(false).rawBits());
        try asm_.aluReg64(.cmp, .rax, .rcx);
        const false_jump = try asm_.jccPlaceholder(.e);
        if (branch.true_block) |block| for (program.operations) |operation|
            if (operation.block == block) try emitMappedOperation(&asm_, &returns, abi, program, operation, &pc_map, &unlowered_runtime_ops);
        try pc_map.mark(asm_.position(), program.deopt_points[branch.true_deopt_index].exit_ip);
        try emitStepIncrement(&asm_, branch.true_steps);
        try emitSideExit(&asm_, &returns, branch.true_deopt_index, program.deopt_points[branch.true_deopt_index].exit_ip);
        const false_target = asm_.position();
        try asm_.patchRel32(false_jump, false_target);
        try pc_map.mark(false_target, program.deopt_points[branch.false_deopt_index].exit_ip);
        try emitStepIncrement(&asm_, branch.false_steps);
        try emitSideExit(&asm_, &returns, branch.false_deopt_index, program.deopt_points[branch.false_deopt_index].exit_ip);
    } else if (program.branch) |branch| {
        const tracks_arm_steps = branch.merge_block != null or branch.per_arm_steps;
        for (program.operations) |operation| if (operation.block == program.execution_block)
            try emitMappedOperation(&asm_, &returns, abi, program, operation, &pc_map, &unlowered_runtime_ops);
        if (tracks_arm_steps) try emitBlockStepSuffix(&asm_, program, program.execution_block, branch.entry_steps);
        try pc_map.mark(asm_.position(), branch.origin);
        try asm_.load64(.rax, try slotMem(.r13, branch.condition));
        try asm_.testImm32(.rax, 1);
        const false_jump = try asm_.jccPlaceholder(.e);
        try emitBlockOperations(&asm_, &returns, abi, program, branch.true_block, &pc_map, &unlowered_runtime_ops);
        if (tracks_arm_steps) try emitBlockStepSuffix(&asm_, program, branch.true_block, branch.true_steps);
        try pc_map.mark(asm_.position(), branch.true_return_origin);
        if (branch.merge_block == null) try asm_.load64(.rax, try slotMem(.r13, branch.true_result));
        const done = try asm_.jmpPlaceholder();
        try asm_.patchRel32(false_jump, asm_.position());
        try emitBlockOperations(&asm_, &returns, abi, program, branch.false_block, &pc_map, &unlowered_runtime_ops);
        if (tracks_arm_steps) try emitBlockStepSuffix(&asm_, program, branch.false_block, branch.false_steps);
        try pc_map.mark(asm_.position(), branch.false_return_origin);
        if (branch.merge_block == null) try asm_.load64(.rax, try slotMem(.r13, branch.false_result));
        try asm_.patchRel32(done, asm_.position());
        try pc_map.mark(asm_.position(), null);
        if (branch.merge_block) |merge| {
            try emitBlockOperations(&asm_, &returns, abi, program, merge, &pc_map, &unlowered_runtime_ops);
            try emitBlockStepSuffix(&asm_, program, merge, branch.merge_steps);
            try pc_map.mark(asm_.position(), branch.true_return_origin);
            try asm_.load64(.rax, try slotMem(.r13, program.result));
        }
    } else {
        for (program.operations) |operation| if ((program.deterministic_path and operation.block != optimizer.Block.none) or
            (!program.deterministic_path and operation.block == program.execution_block))
            try emitMappedOperation(&asm_, &returns, abi, program, operation, &pc_map, &unlowered_runtime_ops);
        try pc_map.mark(asm_.position(), if (program.completion_origin) |origin| @as(usize, origin) else null);
        try asm_.load64(.rax, try slotMem(.r13, program.result));
    }

    if (program.side_exit == null and program.side_exit_branch == null and program.finally_dispatch == null) {
        try asm_.store64(frameMem("result_bits"), .rax);
        const runtime_steps = if (program.branch != null and (program.branch.?.merge_block != null or program.branch.?.per_arm_steps))
            program.bytecode_steps
        else
            try runtimeOperationSteps(program);
        if (runtime_steps > program.bytecode_steps) return error.UnsupportedChunk;
        const suffix_steps = std.math.cast(u12, program.bytecode_steps - runtime_steps) orelse
            return error.UnsupportedChunk;
        if (program.native_operations.len != 0 and suffix_steps != 0)
            try emitStepIncrement(&asm_, suffix_steps);
        try asm_.movImm32(.rax, @backingInt(jit.ExitStatus.complete));
        try returns.emit(&asm_);
    }

    const return_target = asm_.position();
    try pc_map.mark(return_target, null);
    try returns.patchAll(&asm_, return_target);
    try asm_.aluImm64(.add, .rsp, frame_alloc_bytes);
    try asm_.popReg(.r15);
    try asm_.popReg(.r14);
    try asm_.popReg(.r13);
    try asm_.popReg(.r12);
    try asm_.popReg(.rbx);
    const epilogue_offset = asm_.position();
    try asm_.popReg(.rbp);
    try asm_.ret();

    const code = try allocator.dupe(u8, asm_.bytes());
    errdefer allocator.free(code);
    const native_pc_map = try pc_map.finishWithAllocator(std.heap.smp_allocator);
    errdefer if (native_pc_map) |m| m.destroy();

    const out: CompiledProgramBytes = .{
        .allocator = allocator,
        .code = code,
        .abi = abi,
        .mitigations = mitigations,
        .unwind = .{ .x86_64_frame_pointer = .{
            .epilogue_offset = std.math.cast(u32, epilogue_offset) orelse return error.UnsupportedChunk,
            .saved_gpr_count = 5,
        } },
        .native_pc_map = native_pc_map,
        .unlowered_runtime_operations = unlowered_runtime_ops,
    };
    try out.envelope().verify();
    return out;
}

/// Host publication wrapper for JS optimizing-tier `Program`s on x86-64.
pub fn compileWithAllocator(
    program: *const Program,
    native_observability: bool,
    scratch_allocator: std.mem.Allocator,
) !jit.CompiledCode {
    // Production native publication is gated by `jit.optimizer_supported`
    // (see `src/jit.zig`); offline/unit cross-ABI tests invoke
    // `compileProgramCode` directly.
    if (!jit.optimizer_supported) return error.UnsupportedTarget;
    const host_abi = TargetAbi.host() orelse return error.UnsupportedTarget;
    if (host_abi.isa() != .x86_64) return error.UnsupportedTarget;

    var cc = try compileProgramCode(scratch_allocator, program, native_observability, host_abi, .{});
    defer cc.deinit();
    var published = try cc.envelope().publishVerified();
    errdefer published.memory.deinit();

    const metadata_alloc = std.heap.smp_allocator;
    const native_pc_map = cc.native_pc_map;
    cc.native_pc_map = null;
    errdefer if (native_pc_map) |m| m.destroy();

    const deopt = try jit.DeoptMetadata.create(
        metadata_alloc,
        program.deopt_points,
        program.deopt_values,
        program.deopt_handlers,
    );
    errdefer deopt.destroy();
    const stack_maps = try jit.StackMapMetadata.create(metadata_alloc, program.stack_maps);
    errdefer stack_maps.destroy();
    const native_operations = if (program.native_operations.len != 0) blk: {
        var needs_global_binding_caches = false;
        var needs_call_links = false;
        for (program.native_operations) |descriptor| {
            const op: bc.Op = @enumFromInt(descriptor.bytecode_op);
            switch (op) {
                .load_var, .load_var_or_undef, .store_var => needs_global_binding_caches = true,
                .call, .call_with_this, .call_method, .tail_call, .tail_call_method, .tail_call_with_this, .new_call => needs_call_links = true,
                else => {},
            }
        }
        break :blk try jit.NativeOperationMetadata.createWithSelectiveSideTables(
            metadata_alloc,
            program.native_operations,
            program.native_exceptional_targets,
            program.native_operation_names,
            program.native_property_caches,
            program.native_call_sites,
            program.native_evaluation_sites,
            needs_global_binding_caches,
            needs_call_links,
        );
    } else null;
    errdefer if (native_operations) |m| m.destroy();
    const osr = if (program.osr) |m|
        try jit.OsrMetadata.create(metadata_alloc, m.entries, m.imports)
    else
        null;
    errdefer if (osr) |m| m.destroy();

    var requires_activation_context = false;
    var requires_frame_context = false;
    var requires_execution_context = false;
    var has_exceptional_ops = false;
    var has_continuation_exits = false;
    for (program.native_operations) |descriptor| {
        if (descriptor.exceptional_target != jit.NativeOperationDescriptor.none) has_exceptional_ops = true;
        if (descriptor.continuation_deopt_index != jit.NativeOperationDescriptor.none and
            descriptor.flags & jit.NativeOperationDescriptor.numeric_result == 0)
        {
            has_continuation_exits = true;
        }
        const op: bc.Op = @fromBackingInt(@intCast(descriptor.bytecode_op));
        if (op == .load_const or op == .load_var_or_undef or op == .store_var or op == .def_var or op == .def_lex or
            op == .init_declarations or op == .copy_annex_b or op == .resolve_binding_ref or op == .load_binding_ref or
            op == .clear_binding_ref or op == .store_binding_ref)
        {
            requires_execution_context = true;
            requires_activation_context = true;
        }
        if (op == .load_upval or op == .load_upval_mapped or op == .load_upval_lexical or
            op == .store_upval or op == .store_upval_mapped or op == .store_upval_lexical)
        {
            requires_frame_context = true;
            requires_activation_context = true;
        }
        if (descriptor.bytecode_op == @backingInt(bc.Op.load_this) or
            descriptor.bytecode_op == @backingInt(bc.Op.load_new_target))
        {
            requires_activation_context = true;
        }
    }
    if (program.canonical_locals) {
        requires_activation_context = true;
        requires_frame_context = program.frame_slots != 0;
        requires_execution_context = true;
    }

    return .{
        .memory = published.memory,
        .entry = @ptrCast(@alignCast(published.memory.executableBytes().ptr)),
        .kind = .optimizer,
        .requires_activation_context = requires_activation_context,
        .requires_frame_context = requires_frame_context,
        .requires_execution_context = requires_execution_context,
        .canonical_locals = program.canonical_locals,
        .bytecode_steps = program.bytecode_steps,
        .enum_cleanup_steps = program.enum_cleanup_steps,
        .frame_slots = program.frame_slots,
        .required_numeric_slots = program.required_numeric_slots,
        .max_stack_depth = program.scratch_slots,
        .native_pc_map = native_pc_map,
        .deopt = deopt,
        .unlowered_runtime_operations = cc.unlowered_runtime_operations,
        .stack_maps = stack_maps,
        .native_operations = native_operations,
        .osr = osr,
        .entry_enabled = program.entry_enabled,
        .manages_steps = program.side_exit != null or program.side_exit_branch != null or
            program.finally_dispatch != null or program.native_operations.len != 0 or
            (program.branch != null and (program.branch.?.merge_block != null or program.branch.?.per_arm_steps)),
        .has_side_exits = program.side_exit != null or program.side_exit_branch != null or
            program.finally_dispatch != null or has_exceptional_ops or has_continuation_exits,
        .has_continuation_exits = has_continuation_exits,
        .continuation_only_exits = has_continuation_exits and program.entry_enabled and program.osr == null and
            program.side_exit == null and program.side_exit_branch == null and program.finally_dispatch == null and
            !has_exceptional_ops,
        .unwind = cc.unwind,
    };
}

test "jit optimizer_x86_64: lowers straight-line, branch, side-exit, finally, and OSR loop Programs across all 3 x86-64 ABIs (#1214)" {
    const alloc = std.testing.allocator;
    const acc_undef: jit.RecoveryValue = .{ .source = .constant, .bits = Value.undef().rawBits() };
    var dv_2 = [_]jit.RecoveryValue{
        .{ .source = .frame_slot, .index = 0 },
        .{ .source = .frame_slot, .index = 1 },
    };
    var dv_1 = [_]jit.RecoveryValue{
        .{ .source = .frame_slot, .index = 0 },
    };

    // 1. Straight-line arithmetic + modulo (`((a + b) * 3) % b`)
    var ops_straight = [_]Operation{
        .{ .kind = .argument, .destination = 0, .block = 0, .immediate = 0, .origin = 0 },
        .{ .kind = .argument, .destination = 1, .block = 0, .immediate = 1, .origin = 1 },
        .{ .kind = .add, .destination = 2, .block = 0, .lhs = 0, .rhs = 1, .origin = 2 },
        .{ .kind = .constant, .destination = 3, .block = 0, .immediate = Value.num(3).rawBits(), .origin = 3 },
        .{ .kind = .mul, .destination = 4, .block = 0, .lhs = 2, .rhs = 3, .origin = 4 },
        .{ .kind = .mod, .destination = 5, .block = 0, .lhs = 4, .rhs = 1, .origin = 5 },
    };
    var dp_straight = [_]jit.DeoptPoint{
        .{ .kind = .block_entry, .exit_ip = 0, .first_value = 0, .local_count = 2, .stack_count = 0, .accumulator = acc_undef },
    };
    var sm_straight = [_]jit.StackMap{
        .{ .deopt_index = 0, .frame_pointer_slots = 0b11 },
    };
    const p_straight = Program{
        .allocator = alloc,
        .operations = &ops_straight,
        .result = 5,
        .completion_origin = 6,
        .branch = null,
        .side_exit = null,
        .side_exit_branch = null,
        .scratch_slots = 6,
        .frame_slots = 2,
        .required_numeric_slots = 0b11,
        .bytecode_steps = 7,
        .deopt_points = &dp_straight,
        .deopt_values = &dv_2,
        .deopt_handlers = &.{},
        .stack_maps = &sm_straight,
    };

    // 2. Diamond branch with merge block (`if (a < b) r = a - b; else r = a / b; return r + 1;`)
    var ops_branch = [_]Operation{
        .{ .kind = .argument, .destination = 0, .block = 0, .immediate = 0, .origin = 0 },
        .{ .kind = .argument, .destination = 1, .block = 0, .immediate = 1, .origin = 1 },
        .{ .kind = .lt, .destination = 2, .block = 0, .lhs = 0, .rhs = 1, .origin = 2 },
        .{ .kind = .branch_predicate, .destination = 3, .block = 0, .lhs = 2, .immediate = @intFromEnum(bc.Op.jump_if_true_peek), .origin = 3 },
        .{ .kind = .sub, .destination = 4, .block = 1, .lhs = 0, .rhs = 1, .origin = 4 },
        .{ .kind = .div, .destination = 4, .block = 2, .lhs = 0, .rhs = 1, .origin = 5 },
        .{ .kind = .constant, .destination = 6, .block = 3, .immediate = Value.num(1).rawBits(), .origin = 6 },
        .{ .kind = .add, .destination = 7, .block = 3, .lhs = 4, .rhs = 6, .origin = 7 },
    };
    var dp_branch = [_]jit.DeoptPoint{
        .{ .kind = .block_entry, .exit_ip = 0, .first_value = 0, .local_count = 2, .stack_count = 0, .accumulator = acc_undef },
    };
    var sm_branch = [_]jit.StackMap{
        .{ .deopt_index = 0, .frame_pointer_slots = 0b11 },
    };
    const p_branch = Program{
        .allocator = alloc,
        .operations = &ops_branch,
        .result = 7,
        .completion_origin = 8,
        .branch = .{
            .condition = 3,
            .false_result = 7,
            .true_result = 7,
            .false_block = 2,
            .true_block = 1,
            .merge_block = 3,
            .origin = 3,
            .false_return_origin = 8,
            .true_return_origin = 8,
            .entry_steps = 4,
            .false_steps = 2,
            .true_steps = 2,
            .merge_steps = 3,
            .per_arm_steps = true,
        },
        .side_exit = null,
        .side_exit_branch = null,
        .scratch_slots = 8,
        .frame_slots = 2,
        .required_numeric_slots = 0b11,
        .bytecode_steps = 9,
        .deopt_points = &dp_branch,
        .deopt_values = &dv_2,
        .deopt_handlers = &.{},
        .stack_maps = &sm_branch,
    };

    // 3. Side exit with inline bitwise/unary fast paths + generic runtime_operation
    var ops_side_exit = [_]Operation{
        .{ .kind = .argument, .destination = 0, .block = 0, .immediate = 0, .origin = 0 },
        .{ .kind = .argument, .destination = 1, .block = 0, .immediate = 1, .origin = 1 },
        .{ .kind = .runtime_operation, .destination = 2, .block = 0, .lhs = 0, .immediate = 0, .origin = 2 },
        .{ .kind = .runtime_operation, .destination = 3, .block = 0, .lhs = 2, .immediate = 1, .origin = 3 },
        .{ .kind = .runtime_operation, .destination = 4, .block = 0, .lhs = 3, .immediate = 2, .origin = 4 },
    };
    var nat_ops_side = [_]jit.NativeOperationDescriptor{
        .{ .bytecode_op = @intFromEnum(bc.Op.bit_and), .first_input = 0, .input_count = 2, .deopt_index = 0, .step_delta = 1, .origin = 2 },
        .{ .bytecode_op = @intFromEnum(bc.Op.neg), .first_input = 2, .input_count = 1, .deopt_index = 1, .step_delta = 1, .origin = 3 },
        .{ .bytecode_op = @intFromEnum(bc.Op.get_prop), .first_input = 3, .input_count = 1, .deopt_index = 2, .step_delta = 1, .origin = 4 },
    };
    var dp_side = [_]jit.DeoptPoint{
        .{ .kind = .effect, .exit_ip = 2, .first_value = 0, .local_count = 2, .stack_count = 0, .accumulator = acc_undef },
        .{ .kind = .effect, .exit_ip = 3, .first_value = 0, .local_count = 2, .stack_count = 0, .accumulator = acc_undef },
        .{ .kind = .effect, .exit_ip = 4, .first_value = 0, .local_count = 2, .stack_count = 0, .accumulator = acc_undef },
        .{ .kind = .edge, .exit_ip = 5, .first_value = 0, .local_count = 2, .stack_count = 0, .accumulator = acc_undef },
    };
    var sm_side = [_]jit.StackMap{
        .{ .deopt_index = 0, .frame_pointer_slots = 0b11, .scratch_pointer_slots = 0b11 },
        .{ .deopt_index = 1, .frame_pointer_slots = 0b11, .scratch_pointer_slots = 0b111 },
        .{ .deopt_index = 2, .frame_pointer_slots = 0b11, .scratch_pointer_slots = 0b1111 },
        .{ .deopt_index = 3, .frame_pointer_slots = 0b11, .scratch_pointer_slots = 0b11111 },
    };
    const p_side_exit = Program{
        .allocator = alloc,
        .operations = &ops_side_exit,
        .result = 4,
        .completion_origin = 5,
        .branch = null,
        .side_exit = .{ .deopt_index = 3, .steps = 5 },
        .side_exit_branch = null,
        .scratch_slots = 5,
        .frame_slots = 2,
        .required_numeric_slots = 0,
        .bytecode_steps = 5,
        .deopt_points = &dp_side,
        .deopt_values = &dv_2,
        .deopt_handlers = &.{},
        .stack_maps = &sm_side,
        .native_operations = &nat_ops_side,
    };

    // 4. Finally dispatch
    var ops_finally = [_]Operation{
        .{ .kind = .argument, .destination = 0, .block = 0, .immediate = 0, .origin = 0 },
        .{ .kind = .constant, .destination = 1, .block = 0, .immediate = Value.num(0).rawBits(), .origin = 1 },
    };
    var dp_finally = [_]jit.DeoptPoint{
        .{ .kind = .finally_dispatch, .exit_ip = 2, .first_value = 0, .local_count = 1, .stack_count = 0, .accumulator = acc_undef },
    };
    var sm_finally = [_]jit.StackMap{
        .{ .deopt_index = 0, .frame_pointer_slots = 0b1, .scratch_pointer_slots = 0b1 },
    };
    const p_finally = Program{
        .allocator = alloc,
        .operations = &ops_finally,
        .result = 0,
        .completion_origin = 2,
        .branch = null,
        .side_exit = null,
        .side_exit_branch = null,
        .finally_dispatch = .{
            .deopt_index = 0,
            .completion_value = 0,
            .completion_kind = 1,
            .steps = 3,
        },
        .scratch_slots = 2,
        .frame_slots = 1,
        .required_numeric_slots = 0,
        .bytecode_steps = 3,
        .deopt_points = &dp_finally,
        .deopt_values = &dv_1,
        .deopt_handlers = &.{},
        .stack_maps = &sm_finally,
    };

    // 5. OSR loop with `loop_region_blocks`, moving safepoint, backedge observer
    const osr_entries = [_]jit.OsrEntry{
        .{ .entry_ip = 4, .first_import = 0, .local_count = 2, .stack_count = 0, .accumulator_bits = Value.undef().rawBits() },
    };
    const osr_imports = [_]jit.OsrImport{
        .{ .source = .frame_slot, .source_index = 0, .destination = 0 },
        .{ .source = .frame_slot, .source_index = 1, .destination = 1 },
    };
    const osr_meta = try jit.OsrMetadata.create(alloc, &osr_entries, &osr_imports);
    defer osr_meta.destroy();
    var ops_osr = [_]Operation{
        .{ .kind = .argument, .destination = 0, .block = 0, .immediate = 0, .origin = 4 },
        .{ .kind = .argument, .destination = 1, .block = 0, .immediate = 1, .origin = 5 },
        .{ .kind = .lt, .destination = 2, .block = 0, .lhs = 0, .rhs = 1, .origin = 6 },
        .{ .kind = .constant, .destination = 3, .block = 1, .immediate = Value.num(1).rawBits(), .origin = 7 },
        .{ .kind = .add, .destination = 0, .block = 1, .lhs = 0, .rhs = 3, .origin = 8 },
    };
    var loop_blocks = [_]ir.LoopRegionBlock{
        .{
            .block = 1,
            .successor_count = 1,
            .steps = 3,
            .entry_deopt_index = 0,
            .successors = .{
                .{ .kind = .header, .block = 0, .moving_safepoint = true, .safepoint_deopt_index = 2 },
                .{ .kind = .block, .block = optimizer.Block.none },
            },
        },
    };
    var dp_osr = [_]jit.DeoptPoint{
        .{ .kind = .block_entry, .exit_ip = 4, .first_value = 0, .local_count = 2, .stack_count = 0, .accumulator = acc_undef },
        .{ .kind = .edge, .exit_ip = 10, .first_value = 0, .local_count = 2, .stack_count = 0, .accumulator = acc_undef },
        .{ .kind = .edge, .exit_ip = 4, .first_value = 0, .local_count = 2, .stack_count = 0, .accumulator = acc_undef },
    };
    var sm_osr = [_]jit.StackMap{
        .{ .deopt_index = 0, .frame_pointer_slots = 0b11 },
        .{ .deopt_index = 1, .frame_pointer_slots = 0b11 },
        .{ .deopt_index = 2, .frame_pointer_slots = 0b11 },
    };
    const p_osr = Program{
        .allocator = alloc,
        .operations = &ops_osr,
        .result = 0,
        .completion_origin = 10,
        .branch = null,
        .side_exit = null,
        .side_exit_branch = .{
            .condition = 2,
            .entry_deopt_index = 0,
            .false_deopt_index = 1,
            .true_deopt_index = 0,
            .false_steps = 1,
            .true_steps = 3,
            .backedge_steps = 1,
            .true_block = 1,
            .origin = 6,
        },
        .loop_region_blocks = &loop_blocks,
        .loop_region_header_steps = 2,
        .loop_region_dynamic_checks = true,
        .scratch_slots = 4,
        .frame_slots = 2,
        .required_numeric_slots = 0b11,
        .bytecode_steps = 6,
        .deopt_points = &dp_osr,
        .deopt_values = &dv_2,
        .deopt_handlers = &.{},
        .stack_maps = &sm_osr,
        .osr = osr_meta,
        .execution_block = 0,
        .observe_loop_backedges = true,
    };

    for ([_]*const Program{ &p_straight, &p_branch, &p_side_exit, &p_finally, &p_osr }) |program| {
        try program.verify();

        inline for (.{
            TargetAbi.linux_x86_64,
            TargetAbi.darwin_x86_64,
            TargetAbi.windows_x86_64,
        }) |abi| {
            const mits: MitigationPolicy = if (abi == .linux_x86_64) .{ .x86_cet_ibt = true } else .{};
            var o1 = try compileProgramCode(alloc, program, true, abi, mits);
            defer o1.deinit();
            var o2 = try compileProgramCode(alloc, program, true, abi, mits);
            defer o2.deinit();

            try std.testing.expectEqualSlices(u8, o1.code, o2.code);
            try std.testing.expectEqual(try o1.envelope().deterministicDigest(), try o2.envelope().deterministicDigest());
            try std.testing.expect(o1.native_pc_map != null and o1.native_pc_map.?.entries.len > 0);
            try std.testing.expectEqual(@as(u8, 5), o1.unwind.x86_64_frame_pointer.saved_gpr_count);

            const art: observability.Artifact = .{
                .kind = .optimizer,
                .pc_start = 0x2000_0000,
                .code = o1.code,
                .symbol_name = "js_opt_x86_64",
                .function_name = "opt",
                .function_identity = 1214,
                .script_id = 1,
                .source_url = "test.js",
                .source_byte_offset = 0,
                .source_line = 1,
                .source_column = 1,
                .pc_locations = o1.native_pc_map.?.entries,
                .unwind = o1.unwind,
            };
            const eh = (try observability.buildEhFrameForArch(alloc, .x86_64, art)).?;
            defer alloc.free(eh.bytes);
            try std.testing.expect(eh.bytes.len > eh.fde_offset);

            if (abi == .windows_x86_64) {
                var uw_buf: [24]u8 = undefined;
                const uw = (try observability.encodeWindowsX64UnwindInfoBuf(&uw_buf, o1.code, o1.unwind)).?;
                try std.testing.expect(uw.code_count >= 7);
            }
        }
    }
}

test "jit optimizer_x86_64: inline direct fast paths lower property IC, dense array, length, !, push/builtin, and numeric_data_access with 0 unlowered ops (#1216)" {
    const alloc = std.testing.allocator;
    const acc_undef: jit.RecoveryValue = .{ .source = .constant, .bits = Value.undef().rawBits() };
    var dv = [_]jit.RecoveryValue{
        .{ .source = .frame_slot, .index = 0 },
        .{ .source = .frame_slot, .index = 1 },
        .{ .source = .frame_slot, .index = 2 },
    };

    var ops = [_]Operation{
        .{ .kind = .argument, .destination = 0, .block = 0, .immediate = 0, .origin = 0 },
        .{ .kind = .argument, .destination = 1, .block = 0, .immediate = 1, .origin = 1 },
        .{ .kind = .argument, .destination = 2, .block = 0, .immediate = 2, .origin = 2 },
        // op 0: `!arg0`
        .{ .kind = .runtime_operation, .destination = 3, .block = 0, .lhs = 0, .immediate = 0, .origin = 3 },
        // op 1: polymorphic + inherited `get_prop` (inline slot 1, external slot 6, inherited slot 2)
        .{ .kind = .runtime_operation, .destination = 4, .block = 0, .lhs = 0, .immediate = 1, .origin = 4 },
        // op 2: `set_prop` (inline slot 0 + external slot 7)
        .{ .kind = .runtime_operation, .destination = 5, .block = 0, .lhs = 0, .immediate = 2, .origin = 5 },
        // op 3: `get_prop "length"` (StringCell + dense Array length)
        .{ .kind = .runtime_operation, .destination = 6, .block = 0, .lhs = 0, .immediate = 3, .origin = 6 },
        // op 4: dense `get_index`
        .{ .kind = .runtime_operation, .destination = 7, .block = 0, .lhs = 0, .immediate = 4, .origin = 7 },
        // op 5: dense `set_index`
        .{ .kind = .runtime_operation, .destination = 8, .block = 0, .lhs = 0, .immediate = 5, .origin = 8 },
        // op 6: dense `array_append`
        .{ .kind = .runtime_operation, .destination = 9, .block = 0, .lhs = 0, .immediate = 6, .origin = 9 },
        // op 7: `call_with_this` (dense array push + native builtin call fallback)
        .{ .kind = .runtime_operation, .destination = 10, .block = 0, .lhs = 0, .immediate = 7, .origin = 10 },
        // op 8: numeric_result `get_prop` (monomorphic IC + `numeric_data_access` synchronized fallback)
        .{ .kind = .runtime_operation, .destination = 11, .block = 0, .lhs = 0, .immediate = 8, .origin = 11 },
    };

    var nat_ops = [_]jit.NativeOperationDescriptor{
        .{ .bytecode_op = @intFromEnum(bc.Op.not), .first_input = 0, .input_count = 1, .deopt_index = 0, .step_delta = 1, .origin = 3 },
        .{ .bytecode_op = @intFromEnum(bc.Op.get_prop), .first_input = 0, .input_count = 1, .deopt_index = 1, .step_delta = 1, .origin = 4 },
        .{ .bytecode_op = @intFromEnum(bc.Op.set_prop), .first_input = 0, .input_count = 2, .deopt_index = 2, .step_delta = 1, .origin = 5 },
        .{ .bytecode_op = @intFromEnum(bc.Op.get_prop), .first_input = 0, .input_count = 1, .deopt_index = 3, .step_delta = 1, .origin = 6 },
        .{ .bytecode_op = @intFromEnum(bc.Op.get_index), .first_input = 0, .input_count = 2, .deopt_index = 4, .step_delta = 1, .origin = 7 },
        .{ .bytecode_op = @intFromEnum(bc.Op.set_index), .first_input = 0, .input_count = 3, .deopt_index = 5, .step_delta = 1, .origin = 8 },
        .{ .bytecode_op = @intFromEnum(bc.Op.array_append), .first_input = 0, .input_count = 2, .deopt_index = 6, .step_delta = 1, .origin = 9 },
        .{ .bytecode_op = @intFromEnum(bc.Op.call_with_this), .first_input = 0, .input_count = 3, .deopt_index = 7, .step_delta = 1, .origin = 10, .operand_a = 1 },
        .{
            .bytecode_op = @intFromEnum(bc.Op.get_prop),
            .first_input = 0,
            .input_count = 1,
            .deopt_index = 8,
            .step_delta = 1,
            .flags = jit.NativeOperationDescriptor.numeric_result,
            .origin = 11,
        },
    };
    var op_names = [_]?[]const u8{
        null,
        "x",
        "x",
        "length",
        null,
        null,
        null,
        null,
        "n",
    };
    var prop_caches = [_]jit.NativePropertyCache{
        .{},
        .{
            .shape_tokens = .{ 0x1001, 0x1002, 0, 0 },
            .slots = .{ 1, 6, 0, 0 },
            .inherited_receiver_shape_token = jit.NativePropertyCache.empty_receiver_shape_token,
            .inherited_holder_shape_token = 0x2001,
            .inherited_slot = 2,
        },
        .{
            .shape_tokens = .{ 0x1001, 0x1003, 0, 0 },
            .slots = .{ 0, 7, 0, 0 },
        },
        .{},
        .{},
        .{},
        .{},
        .{},
        .{
            .shape_tokens = .{ 0x3001, 0, 0, 0 },
            .slots = .{ 0, 0, 0, 0 },
        },
    };
    var dps: [10]jit.DeoptPoint = undefined;
    var sms: [10]jit.StackMap = undefined;
    for (0..10) |i| {
        dps[i] = .{
            .kind = if (i == 9) .edge else .effect,
            .exit_ip = @intCast(i + 3),
            .first_value = 0,
            .local_count = 3,
            .stack_count = 0,
            .accumulator = acc_undef,
        };
        sms[i] = .{
            .deopt_index = @intCast(i),
            .frame_pointer_slots = 0b111,
            .scratch_pointer_slots = 0b1111_1111_1111,
        };
    }

    const program = Program{
        .allocator = alloc,
        .operations = &ops,
        .result = 11,
        .completion_origin = 12,
        .branch = null,
        .side_exit = .{ .deopt_index = 9, .steps = 12 },
        .side_exit_branch = null,
        .scratch_slots = 12,
        .frame_slots = 3,
        .required_numeric_slots = 0,
        .bytecode_steps = 12,
        .deopt_points = &dps,
        .deopt_values = &dv,
        .deopt_handlers = &.{},
        .stack_maps = &sms,
        .native_operations = &nat_ops,
        .native_operation_names = &op_names,
        .native_property_caches = &prop_caches,
    };
    try program.verify();

    inline for (.{
        TargetAbi.linux_x86_64,
        TargetAbi.darwin_x86_64,
        TargetAbi.windows_x86_64,
    }) |abi| {
        const mits: MitigationPolicy = if (abi == .linux_x86_64) .{ .x86_cet_ibt = true } else .{};
        var o1 = try compileProgramCode(alloc, &program, true, abi, mits);
        defer o1.deinit();
        var o2 = try compileProgramCode(alloc, &program, true, abi, mits);
        defer o2.deinit();

        try std.testing.expectEqual(@as(u32, 0), o1.unlowered_runtime_operations);
        try std.testing.expectEqualSlices(u8, o1.code, o2.code);
        try std.testing.expectEqual(try o1.envelope().deterministicDigest(), try o2.envelope().deterministicDigest());

        if (abi == .windows_x86_64) {
            var uw_buf: [24]u8 = undefined;
            const uw = (try observability.encodeWindowsX64UnwindInfoBuf(&uw_buf, o1.code, o1.unwind)).?;
            try std.testing.expect(uw.code_count >= 7);
        }
    }
}

test "jit optimizer_x86_64: direct global binding reads (load_var) lower with 0 unlowered ops across all 3 ABIs (#1265)" {
    const alloc = std.testing.allocator;
    const acc_undef: jit.RecoveryValue = .{ .source = .constant, .bits = Value.undef().rawBits() };
    var dv = [_]jit.RecoveryValue{
        .{ .source = .frame_slot, .index = 0 },
    };
    var ops = [_]Operation{
        .{ .kind = .argument, .destination = 0, .block = 0, .immediate = 0, .origin = 0 },
        // op 0: general `load_var`
        .{ .kind = .runtime_operation, .destination = 1, .block = 0, .lhs = 0, .immediate = 0, .origin = 1 },
        // op 1: numeric_result `load_var`
        .{ .kind = .runtime_operation, .destination = 2, .block = 0, .lhs = 0, .immediate = 1, .origin = 2 },
    };
    var nat_ops = [_]jit.NativeOperationDescriptor{
        .{ .bytecode_op = @intFromEnum(bc.Op.load_var), .first_input = 0, .input_count = 0, .deopt_index = 0, .step_delta = 1, .origin = 1 },
        .{
            .bytecode_op = @intFromEnum(bc.Op.load_var),
            .first_input = 0,
            .input_count = 0,
            .deopt_index = 1,
            .step_delta = 1,
            .flags = jit.NativeOperationDescriptor.numeric_result,
            .origin = 2,
        },
    };
    var op_names = [_]?[]const u8{ "globalCounter", "globalNum" };
    var dps: [3]jit.DeoptPoint = undefined;
    var sms: [3]jit.StackMap = undefined;
    for (0..3) |i| {
        dps[i] = .{
            .kind = if (i == 2) .edge else .effect,
            .exit_ip = @intCast(i + 1),
            .first_value = 0,
            .local_count = 1,
            .stack_count = 0,
            .accumulator = acc_undef,
        };
        sms[i] = .{
            .deopt_index = @intCast(i),
            .frame_pointer_slots = 0b1,
            .scratch_pointer_slots = 0b111,
        };
    }

    var program = Program{
        .allocator = alloc,
        .operations = &ops,
        .result = 2,
        .completion_origin = 3,
        .branch = null,
        .side_exit = .{ .deopt_index = 2, .steps = 3 },
        .side_exit_branch = null,
        .global_binding_layout = .{
            .interpreter_env_offset = 64,
            .interpreter_global_object_offset = 128,
            .environment_realm_global_offset = 48,
        },
        .scratch_slots = 3,
        .frame_slots = 1,
        .required_numeric_slots = 0,
        .bytecode_steps = 3,
        .deopt_points = &dps,
        .deopt_values = &dv,
        .deopt_handlers = &.{},
        .stack_maps = &sms,
        .native_operations = &nat_ops,
        .native_operation_names = &op_names,
    };
    try program.verify();

    inline for (.{
        TargetAbi.linux_x86_64,
        TargetAbi.darwin_x86_64,
        TargetAbi.windows_x86_64,
    }) |abi| {
        const mits: MitigationPolicy = if (abi == .linux_x86_64) .{ .x86_cet_ibt = true } else .{};
        var o1 = try compileProgramCode(alloc, &program, true, abi, mits);
        defer o1.deinit();
        var o2 = try compileProgramCode(alloc, &program, true, abi, mits);
        defer o2.deinit();
        try std.testing.expectEqual(@as(u32, 0), o1.unlowered_runtime_operations);
        try std.testing.expectEqualSlices(u8, o1.code, o2.code);
        try std.testing.expectEqual(try o1.envelope().deterministicDigest(), try o2.envelope().deterministicDigest());
    }

    // Fail closed cleanly when global_binding_layout is absent (both ops fall back safely).
    program.global_binding_layout = null;
    var fallback = try compileProgramCode(alloc, &program, false, .linux_x86_64, .{});
    defer fallback.deinit();
    try std.testing.expectEqual(@as(u32, 2), fallback.unlowered_runtime_operations);
}
