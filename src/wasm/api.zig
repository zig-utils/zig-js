//! JavaScript-facing WebAssembly MVP API (issue #141).
//!
//! The namespace includes synchronous constructors/reflection and Promise-based
//! compilation/instantiation over the same context-owned native store.

const std = @import("std");
const builtin = @import("builtin");
const value = @import("../value.zig");
const shape = @import("../shape.zig");
const gc = @import("../gc.zig");
const gc_relocation = @import("../gc_relocation.zig");
const interpreter = @import("../interpreter.zig");
const context = @import("../context.zig");
const promise = @import("../promise.zig");
const stack_scan = @import("../stack_scan.zig");
const agent = @import("../agent.zig");
const runtime_threads = @import("../runtime_threads.zig");
const types = @import("types.zig");
const decode = @import("decode.zig");
const validate_mod = @import("validate.zig");
const exec = @import("exec.zig");

const Value = value.Value;
const Object = value.Object;
const Interpreter = interpreter.Interpreter;
const Environment = interpreter.Environment;
const Shape = shape.Shape;

/// The active JavaScript interpreter is invocation-local, not Context-global:
/// shared-realm Threads may enter the same Wasm store concurrently. Keeping
/// this pointer in TLS also preserves the existing reentrant call stack by
/// saving/restoring the prior value around every boundary.
threadlocal var active_wasm_interp: ?*anyopaque = null;

pub const StreamingCompilerStatus = enum(c_uint) {
    ok = 0,
    invalid_handle = 1,
    foreign_vm = 2,
    invalid_bytes = 3,
    out_of_memory = 4,
    overflow = 5,
    buffer_too_small = 6,
    invalid_output = 7,
};

const StreamingCompilerEntry = struct {
    owner_context: usize,
    owner_vm: usize,
    bytes: std.ArrayListUnmanaged(u8) = .empty,
    failure: ?StreamingCompilerStatus = null,
    finalized: bool = false,
};

const StreamingCompilerHashContext = struct {
    seed: u64,

    pub fn hash(hash_context: @This(), token: usize) u64 {
        return std.hash.Wyhash.hash(hash_context.seed, std.mem.asBytes(&token));
    }

    pub fn eql(_: @This(), left: usize, right: usize) bool {
        return left == right;
    }
};

const StreamingCompilerContextProvider = *const fn () std.mem.Allocator.Error!StreamingCompilerHashContext;
const StreamingCompilerTokenProvider = *const fn () std.mem.Allocator.Error!usize;

fn newStreamingCompilerHashContext() std.mem.Allocator.Error!StreamingCompilerHashContext {
    var seed_bytes: [@sizeOf(u64)]u8 = undefined;
    agent.engineIo().randomSecure(&seed_bytes) catch return error.OutOfMemory;
    return .{ .seed = std.mem.readInt(u64, &seed_bytes, .little) };
}

fn newStreamingCompilerToken() std.mem.Allocator.Error!usize {
    var token_bytes: [@sizeOf(usize)]u8 = undefined;
    agent.engineIo().randomSecure(&token_bytes) catch return error.OutOfMemory;
    return std.mem.readInt(usize, &token_bytes, .little);
}

/// Process-global opaque capability registry. Every operation is performed
/// under `streaming_compiler_lock`. Token entropy is the authority boundary for
/// the pinned context-free `addBytes` ABI; the independent hash context only
/// controls bucket placement. A first insertion publishes the context after
/// its backing allocation succeeds, leaving entropy and allocation failures
/// empty and retryable.
const StreamingCompilerRegistry = struct {
    const Index = std.HashMapUnmanaged(
        usize,
        StreamingCompilerEntry,
        StreamingCompilerHashContext,
        std.hash_map.default_max_load_percentage,
    );

    index: Index = .empty,
    context: ?StreamingCompilerHashContext = null,

    fn putNoClobberWithContext(
        self: *@This(),
        allocator: std.mem.Allocator,
        token: usize,
        entry: StreamingCompilerEntry,
        hash_context: StreamingCompilerHashContext,
    ) std.mem.Allocator.Error!void {
        if (self.context) |installed| {
            std.debug.assert(installed.seed == hash_context.seed);
            try self.index.putNoClobberContext(allocator, token, entry, installed);
            return;
        }
        try self.index.putNoClobberContext(allocator, token, entry, hash_context);
        self.context = hash_context;
    }

    fn putNoClobberUsing(
        self: *@This(),
        allocator: std.mem.Allocator,
        token: usize,
        entry: StreamingCompilerEntry,
        context_provider: StreamingCompilerContextProvider,
    ) std.mem.Allocator.Error!void {
        const hash_context = self.context orelse try context_provider();
        try self.putNoClobberWithContext(allocator, token, entry, hash_context);
    }

    fn contains(self: *const @This(), token: usize) bool {
        const hash_context = self.context orelse return false;
        return self.index.containsContext(token, hash_context);
    }

    fn getPtr(self: *@This(), token: usize) ?*StreamingCompilerEntry {
        const hash_context = self.context orelse return null;
        return self.index.getPtrContext(token, hash_context);
    }

    fn get(self: *const @This(), token: usize) ?StreamingCompilerEntry {
        const hash_context = self.context orelse return null;
        return self.index.getContext(token, hash_context);
    }

    fn fetchRemove(self: *@This(), token: usize) ?Index.KV {
        const hash_context = self.context orelse return null;
        return self.index.fetchRemoveContext(token, hash_context);
    }

    fn iterator(self: *@This()) Index.Iterator {
        return self.index.iterator();
    }

    fn count(self: *const @This()) usize {
        return self.index.count();
    }

    fn capacity(self: *const @This()) usize {
        return self.index.capacity();
    }

    fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
        self.index.deinit(allocator);
    }
};

fn registerStreamingCompilerUsing(
    registry: *StreamingCompilerRegistry,
    allocator: std.mem.Allocator,
    entry: StreamingCompilerEntry,
    token_provider: StreamingCompilerTokenProvider,
    context_provider: StreamingCompilerContextProvider,
) std.mem.Allocator.Error!usize {
    while (true) {
        const token = try token_provider();
        if (token == 0 or registry.contains(token)) continue;
        try registry.putNoClobberUsing(allocator, token, entry, context_provider);
        return token;
    }
}

const streaming_compiler_allocator = std.heap.c_allocator;
var streaming_compiler_lock: std.atomic.Mutex = .unlocked;
var streaming_compilers: StreamingCompilerRegistry = .{};
var streaming_compiler_test_spans: if (builtin.is_test) std.atomic.Value(usize) else void = if (builtin.is_test) .init(0) else {};

fn lockStreamingCompilers() void {
    var spins: usize = 0;
    while (!streaming_compiler_lock.tryLock()) : (spins += 1) {
        if ((spins & 0x3f) == 0x3f) std.Thread.yield() catch {} else std.atomic.spinLoopHint();
    }
}

fn streamingCompilerVm(store: *context.Context) usize {
    return if (store.c_api_group) |group| @intFromPtr(group) else @intFromPtr(store);
}

pub fn createStreamingCompiler(store: *context.Context) ?*anyopaque {
    lockStreamingCompilers();
    defer streaming_compiler_lock.unlock();
    const token = registerStreamingCompilerUsing(
        &streaming_compilers,
        streaming_compiler_allocator,
        .{
            .owner_context = @intFromPtr(store),
            .owner_vm = streamingCompilerVm(store),
        },
        newStreamingCompilerToken,
        newStreamingCompilerHashContext,
    ) catch return null;
    return @ptrFromInt(token);
}

pub fn addStreamingCompilerBytes(raw: ?*anyopaque, bytes_ptr: ?[*]const u8, bytes_len: usize) StreamingCompilerStatus {
    const token = @intFromPtr(raw orelse return .invalid_handle);
    lockStreamingCompilers();
    defer streaming_compiler_lock.unlock();
    const entry = streaming_compilers.getPtr(token) orelse return .invalid_handle;
    if (entry.finalized) return .invalid_handle;
    if (entry.failure) |failure| return failure;
    if (bytes_len == 0) return .ok;
    const source = bytes_ptr orelse {
        entry.failure = .invalid_bytes;
        return .invalid_bytes;
    };
    const new_len = std.math.add(usize, entry.bytes.items.len, bytes_len) catch {
        entry.failure = .overflow;
        return .overflow;
    };
    entry.bytes.ensureTotalCapacity(streaming_compiler_allocator, new_len) catch {
        entry.failure = .out_of_memory;
        return .out_of_memory;
    };
    entry.bytes.appendSliceAssumeCapacity(source[0..bytes_len]);
    if (builtin.is_test) _ = streaming_compiler_test_spans.fetchAdd(1, .monotonic);
    return .ok;
}

pub fn finalizeStreamingCompiler(
    store: *context.Context,
    raw: ?*anyopaque,
    output: ?[*]u8,
    output_capacity: usize,
    output_len: ?*usize,
) StreamingCompilerStatus {
    if (output_len) |len| len.* = 0;
    const token = @intFromPtr(raw orelse return .invalid_handle);
    lockStreamingCompilers();
    defer streaming_compiler_lock.unlock();
    const entry = streaming_compilers.getPtr(token) orelse return .invalid_handle;
    if (entry.owner_vm != streamingCompilerVm(store)) return .foreign_vm;
    if (entry.failure) |failure| return failure;
    entry.finalized = true;
    if (output_len) |len| len.* = entry.bytes.items.len;
    if (output_capacity < entry.bytes.items.len) return .buffer_too_small;
    if (entry.bytes.items.len == 0) return .ok;
    const destination = output orelse return .invalid_output;
    @memcpy(destination[0..entry.bytes.items.len], entry.bytes.items);
    return .ok;
}

pub fn releaseStreamingCompiler(store: *context.Context, raw: ?*anyopaque) StreamingCompilerStatus {
    const token = @intFromPtr(raw orelse return .invalid_handle);
    lockStreamingCompilers();
    defer streaming_compiler_lock.unlock();
    const entry = streaming_compilers.get(token) orelse return .invalid_handle;
    if (entry.owner_vm != streamingCompilerVm(store)) return .foreign_vm;
    var removed = streaming_compilers.fetchRemove(token).?.value;
    removed.bytes.deinit(streaming_compiler_allocator);
    if (streaming_compilers.count() == 0) {
        streaming_compilers.deinit(streaming_compiler_allocator);
        streaming_compilers = .{};
    }
    return .ok;
}

fn retireStreamingCompilers(store: *context.Context) void {
    const owner_context = @intFromPtr(store);
    lockStreamingCompilers();
    defer streaming_compiler_lock.unlock();
    while (true) {
        var token: ?usize = null;
        var iterator = streaming_compilers.iterator();
        while (iterator.next()) |entry| {
            if (entry.value_ptr.owner_context == owner_context) {
                token = entry.key_ptr.*;
                break;
            }
        }
        const found = token orelse break;
        var removed = streaming_compilers.fetchRemove(found).?.value;
        removed.bytes.deinit(streaming_compiler_allocator);
    }
    if (streaming_compilers.count() == 0) {
        streaming_compilers.deinit(streaming_compiler_allocator);
        streaming_compilers = .{};
    }
}

fn enterExecutionRoots(raw: *anyopaque, roots: *value.WasmExecutionRoots) error{OutOfMemory}!void {
    _ = raw;
    const machine: *Interpreter = @ptrCast(@alignCast(active_wasm_interp orelse return));
    try machine.pushWasmRoots(roots);
}

fn leaveExecutionRoots(raw: *anyopaque, roots: *value.WasmExecutionRoots) void {
    _ = raw;
    const machine: *Interpreter = @ptrCast(@alignCast(active_wasm_interp orelse return));
    machine.popWasmRoots(roots);
}

fn checkpointExecutionRoots(raw: *anyopaque, _: *value.WasmExecutionRoots) void {
    _ = raw;
    const machine: *Interpreter = @ptrCast(@alignCast(active_wasm_interp orelse return));
    // The Wasm executor invokes this only between complete instructions with
    // its managed roots published, so an unshared-memory relocation may safely
    // freeze this mutator here as well as at a JavaScript statement boundary.
    machine.serviceMutatorStopSafepoint();
    machine.serviceGcSafepoint();
    if (machine.use_thread_gil) if (machine.gil) |g| g.yieldIfContended();
}

fn beginExecutionWait(raw: *anyopaque) void {
    const machine: *Interpreter = @ptrCast(@alignCast(active_wasm_interp orelse return));
    stack_scan.beginPark();
    if (machine.use_thread_gil and machine.gil != null) machine.gil.?.release();
    _ = raw;
}

fn endExecutionWait(raw: *anyopaque) void {
    const machine: *Interpreter = @ptrCast(@alignCast(active_wasm_interp orelse return));
    if (machine.use_thread_gil and machine.gil != null) machine.gil.?.acquire();
    stack_scan.endPark();
    _ = raw;
}

fn executionWaitInterrupted(raw: *anyopaque) bool {
    const store: *context.Context = @ptrCast(@alignCast(raw));
    return store.terminationRequested();
}

fn executionCanBlock(raw: *anyopaque) bool {
    const store: *context.Context = @ptrCast(@alignCast(raw));
    if (active_wasm_interp) |active_raw| {
        const machine: *Interpreter = @ptrCast(@alignCast(active_raw));
        return @import("../agent.zig").canBlock(machine.main_can_block);
    }
    return @import("../agent.zig").canBlock(store.main_can_block);
}

fn barrierInstanceOwnerSlot(raw: *anyopaque, slot: exec.ValueSlot) void {
    const owner: *InstanceOwner = @ptrCast(@alignCast(raw));
    barrierWasmReferenceFrom(owner.wrapper, slot);
}

fn barrierValueCallback(raw_owner: *anyopaque, val: Value) void {
    const owner: *Object = @ptrCast(@alignCast(raw_owner));
    gc.barrierValueFrom(owner, val);
}

fn barrierWasmReferenceFrom(owner: *Object, slot: exec.ValueSlot) void {
    switch (slot) {
        .externref, .hostref => |root| gc.barrierValueFrom(owner, root),
        .gcref, .externalized_gcref, .exnref => exec.traceGcRootSlot(slot, @ptrCast(owner), barrierValueCallback),
        else => {},
    }
}

fn barrierGlobalReference(raw: *anyopaque, slot: exec.ValueSlot) void {
    const owner: *Object = @ptrCast(@alignCast(raw));
    barrierWasmReferenceFrom(owner, slot);
}

const ErrorDescriptor = struct { name: []const u8, proto: *Object };
const ModuleDescriptor = struct { proto: *Object, compile_error_proto: *Object };
const MemoryDescriptor = struct { proto: *Object };
const TableDescriptor = struct { proto: *Object };
const GlobalDescriptor = struct { proto: *Object };
const TagDescriptor = struct { proto: *Object };
const ExceptionDescriptor = struct {
    proto: *Object,
    js_tag: *exec.TagInst,
};
const InstanceDescriptor = struct {
    proto: *Object,
    roots: *Object,
    function_proto: *Object,
    memory_proto: *Object,
    table_proto: *Object,
    global_proto: *Object,
    tag_proto: *Object,
    exception_proto: *Object,
    js_tag: *exec.TagInst,
    link_error_proto: *Object,
    runtime_error_proto: *Object,
};
const AsyncDescriptor = struct {
    module: *ModuleDescriptor,
    instance: *InstanceDescriptor,
};

fn exposeUncaughtException(raw: *anyopaque, exception: *value.WasmException) error{OutOfMemory}!void {
    const descriptor: *InstanceDescriptor = @ptrCast(@alignCast(raw));
    const self: *Interpreter = @ptrCast(@alignCast(active_wasm_interp orelse return error.OutOfMemory));
    if (exception.is_js_exception) {
        self.exception = exception.js_exception;
        return;
    }
    if (exception.wrapper.load(.acquire)) |wrapper| {
        self.exception = Value.obj(wrapper);
        return;
    }
    const root_mark = self.gc_temp_roots.items.len;
    defer self.restoreTempRoots(root_mark);
    const proto_root = self.pushTempRoot(Value.obj(descriptor.exception_proto)) catch return error.OutOfMemory;
    const candidate = gc.allocObj(self.arena) catch return error.OutOfMemory;
    candidate.* = .{ .proto = self.tempRoot(proto_root, Value.obj(descriptor.exception_proto)).asObj() };
    const cand_root = self.pushTempRoot(Value.obj(candidate)) catch return error.OutOfMemory;
    const pre_cand = self.tempRoot(cand_root, Value.obj(candidate)).asObj();
    pre_cand.publishWasmException(self.arena, exception) catch return error.OutOfMemory;
    const live_cand = self.tempRoot(cand_root, Value.obj(candidate)).asObj();
    const wrapper = if (exception.wrapper.cmpxchgStrong(null, live_cand, .acq_rel, .acquire)) |existing|
        existing orelse live_cand
    else
        live_cand;
    self.exception = Value.obj(wrapper);
}

const MemoryOwner = struct {
    store: *context.Context,
    mem: *exec.MemoryInst,
    wrapper: *Object,
    owns_native: bool = true,
    relocate_locked_ab: ?*value.ArrayBufferData = null,
    gc_state: value.WasmOwnerGcState = .{},

    fn deinit(self: *MemoryOwner) void {
        if (self.mem.on_grow_ctx == @as(?*anyopaque, @ptrCast(self))) {
            self.mem.on_grow = null;
            self.mem.on_grow_prepare = null;
            self.mem.on_grow_commit = null;
            self.mem.on_grow_finish = null;
            self.mem.on_relocate_lock = null;
            self.mem.on_relocate_unlock = null;
            self.mem.on_grow_stop_begin = null;
            self.mem.on_grow_stop_end = null;
            self.mem.on_grow_ctx = null;
        }
        if (self.owns_native) exec.destroyMemory(self.store.gpa, self.mem);
        self.store.gpa.destroy(self);
    }
};

fn relocateMemoryOwnerGcRoots(raw: *anyopaque, visitor: *anyopaque, rewrite_value: value.WasmGcRewriteValueFn) void {
    const owner: *MemoryOwner = @ptrCast(@alignCast(raw));
    var wrapped = Value.obj(owner.wrapper);
    rewrite_value(visitor, &wrapped);
    owner.wrapper = wrapped.asObj();
}

const GlobalOwner = struct {
    store: *context.Context,
    glob: *exec.GlobalInst,
    wrapper: *Object,
    owns_native: bool = true,
    gc_state: value.WasmOwnerGcState = .{},

    fn deinit(self: *GlobalOwner) void {
        if (self.owns_native) exec.destroyGlobal(self.store.gpa, self.glob);
        self.store.gpa.destroy(self);
    }
};

const TagOwner = struct {
    store: *context.Context,
    tag: *exec.TagInst,
    params: []types.ValType,

    fn deinit(self: *TagOwner) void {
        exec.destroyTag(self.store.gpa, self.tag);
        self.store.gpa.free(self.params);
        self.store.gpa.destroy(self);
    }
};

const TableOwner = struct {
    store: *context.Context,
    arena: std.mem.Allocator,
    table: *exec.TableInst,
    wrapper: *Object,
    owns_native: bool = true,
    lock: std.atomic.Mutex = .unlocked,
    refs: []std.atomic.Value(u64),
    retired_refs: std.ArrayListUnmanaged([]std.atomic.Value(u64)) = .empty,
    gc_state: value.WasmOwnerGcState = .{},

    fn lockOwner(self: *TableOwner) void {
        while (!self.lock.tryLock()) std.atomic.spinLoopHint();
    }

    fn unlockOwner(self: *TableOwner) void {
        self.lock.unlock();
    }

    fn deinit(self: *TableOwner) void {
        if (self.table.host) |host| {
            if (host.ctx == @as(*anyopaque, @ptrCast(self))) self.table.host = null;
        }
        for (self.retired_refs.items) |refs| self.store.gpa.free(refs);
        self.retired_refs.deinit(self.store.gpa);
        self.store.gpa.free(self.refs);
        if (self.owns_native) exec.destroyTable(self.store.gpa, self.table);
        self.store.gpa.destroy(self);
    }
};

fn traceGlobalOwnerGcRoots(raw: *anyopaque, visitor: *anyopaque, mark_value: value.WasmGcMarkValueFn) void {
    const owner: *GlobalOwner = @ptrCast(@alignCast(raw));
    exec.traceGcRootSlot(owner.glob.loadValue(), visitor, mark_value);
}

fn relocateGlobalOwnerGcRoots(raw: *anyopaque, visitor: *anyopaque, rewrite_value: value.WasmGcRewriteValueFn) void {
    const owner: *GlobalOwner = @ptrCast(@alignCast(raw));
    const old_wrapper = owner.wrapper;
    var wrapped = Value.obj(old_wrapper);
    rewrite_value(visitor, &wrapped);
    owner.wrapper = wrapped.asObj();
    if (owner.glob.barrier_ctx == @as(?*anyopaque, @ptrCast(old_wrapper))) {
        owner.glob.barrier_ctx = @ptrCast(owner.wrapper);
    }
    owner.glob.lockGlobal();
    defer owner.glob.unlockGlobal();
    exec.relocateGcRootSlot(&owner.glob.value, visitor, rewrite_value);
}

fn traceTableOwnerGcRoots(raw: *anyopaque, visitor: *anyopaque, mark_value: value.WasmGcMarkValueFn) void {
    const owner: *TableOwner = @ptrCast(@alignCast(raw));
    var index: usize = 0;
    while (true) : (index += 1) {
        owner.table.lockTable();
        if (index >= owner.table.elems.len) {
            owner.table.unlockTable();
            break;
        }
        const slot = owner.table.elems[index];
        owner.table.unlockTable();
        exec.traceGcRootSlot(slot, visitor, mark_value);
    }
}

fn relocateTableOwnerGcRoots(raw: *anyopaque, visitor: *anyopaque, rewrite_value: value.WasmGcRewriteValueFn) void {
    const owner: *TableOwner = @ptrCast(@alignCast(raw));
    var wrapped = Value.obj(owner.wrapper);
    rewrite_value(visitor, &wrapped);
    owner.wrapper = wrapped.asObj();
    owner.table.lockTable();
    defer owner.table.unlockTable();
    for (owner.table.elems) |*slot| exec.relocateGcRootSlot(slot, visitor, rewrite_value);
}

fn tableHostLock(raw: *anyopaque) void {
    const owner: *TableOwner = @ptrCast(@alignCast(raw));
    owner.lockOwner();
}

fn tableHostUnlock(raw: *anyopaque) void {
    const owner: *TableOwner = @ptrCast(@alignCast(raw));
    owner.unlockOwner();
}

fn tableHostEnsureLen(raw: *anyopaque, new_len: usize) bool {
    const owner: *TableOwner = @ptrCast(@alignCast(raw));
    if (new_len <= owner.refs.len) return true;
    const fresh = allocateTableRefs(owner.store, new_len, Value.nul()) catch return false;
    for (owner.refs, 0..) |*old, i| fresh[i].store(old.load(.acquire), .monotonic);
    owner.retired_refs.ensureUnusedCapacity(owner.store.gpa, 1) catch {
        owner.store.gpa.free(fresh);
        return false;
    };
    // Allocation-free swap: `wasmTableState` is pre-allocated before `installTableHost`,
    // avoiding GC allocation while holding `owner.lock` + `table.lock` (#276).
    owner.wrapper.replaceWasmTableRefs(fresh);
    owner.retired_refs.appendAssumeCapacity(owner.refs);
    owner.refs = fresh;
    return true;
}

fn mirroredFunctionMatches(value_: Value, raw_func: *anyopaque) bool {
    if (!value_.isObject()) return false;
    const state = value_.asObj().wasmFunction() orelse return false;
    const owner: *FunctionOwner = @ptrCast(@alignCast(state.func orelse return false));
    return owner.func == @as(*exec.FuncInst, @ptrCast(@alignCast(raw_func)));
}

fn tableHostSync(raw: *anyopaque, table: *exec.TableInst, start: usize, len: usize) void {
    const owner: *TableOwner = @ptrCast(@alignCast(raw));
    const end = @min(start + len, table.elems.len, owner.refs.len);
    for (table.elems[start..end], start..) |slot, index| switch (slot) {
        .externref => |ref| {
            owner.refs[index].store(ref.bits, .release);
            gc.barrierValueFrom(owner.wrapper, ref);
        },
        .funcref => |maybe_func| if (maybe_func) |func| {
            const current: Value = .{ .bits = owner.refs[index].load(.acquire) };
            if (!mirroredFunctionMatches(current, func))
                owner.refs[index].store(Value.nul().bits, .release);
        } else owner.refs[index].store(Value.nul().bits, .release),
        .i31ref, .externalized_i31 => owner.refs[index].store(Value.nul().bits, .release),
        .gcref, .externalized_gcref => {
            owner.refs[index].store(Value.nul().bits, .release);
            barrierWasmReferenceFrom(owner.wrapper, slot);
        },
        .hostref => |ref| {
            owner.refs[index].store(ref.bits, .release);
            gc.barrierValueFrom(owner.wrapper, ref);
        },
        .exnref => |maybe_exn| {
            if (maybe_exn) |exn| {
                if (exn.wrapper.load(.acquire)) |wrapper| {
                    const v = Value.obj(wrapper);
                    owner.refs[index].store(v.bits, .release);
                    gc.barrierValueFrom(owner.wrapper, v);
                } else {
                    owner.refs[index].store(Value.nul().bits, .release);
                }
                barrierWasmReferenceFrom(owner.wrapper, slot);
            } else {
                owner.refs[index].store(Value.nul().bits, .release);
            }
        },
        .numeric, .vector => unreachable,
    };
}

fn installTableHost(owner: *TableOwner) void {
    owner.table.host = .{
        .ctx = @ptrCast(owner),
        .lock = tableHostLock,
        .unlock = tableHostUnlock,
        .ensure_len = tableHostEnsureLen,
        .sync = tableHostSync,
    };
}

const FunctionOwner = struct {
    store: *context.Context,
    func: *exec.FuncInst,
    inst: *exec.Instance,
    function_type: types.FuncType,
    nominal_type_owner: *const types.Module,
    nominal_type_index: u32,
    runtime_error_proto: *Object,
};

const JsImportBridge = struct {
    store: *context.Context,
    callable: Value,
    function_type: types.FuncType,
    js_tag: *exec.TagInst,
    inst: ?*exec.Instance = null,
};

const FunctionHostContext = struct {
    store: *context.Context,
    descriptor: *InstanceDescriptor,
    instance_object: *Object,
    inst: *exec.Instance,
    cache: []Value,
};

const InstanceOwner = struct {
    store: *context.Context,
    inst: *exec.Instance,
    wrapper: *Object,
    bridges: []JsImportBridge,
    coerced_globals: []?*exec.GlobalInst,
    function_host: ?*FunctionHostContext = null,

    fn deinit(self: *InstanceOwner) void {
        exec.destroyInstance(self.store.gpa, self.inst);
        for (self.coerced_globals) |maybe_global|
            if (maybe_global) |global| exec.destroyGlobal(self.store.gpa, global);
        self.store.gpa.free(self.coerced_globals);
        self.store.gpa.free(self.bridges);
        self.store.gpa.destroy(self);
    }
};

fn traceInstanceDescriptorRoots(desc: *InstanceDescriptor, visitor: *anyopaque, mark_value: value.WasmGcMarkValueFn) void {
    mark_value(visitor, Value.obj(desc.proto));
    mark_value(visitor, Value.obj(desc.roots));
    mark_value(visitor, Value.obj(desc.function_proto));
    mark_value(visitor, Value.obj(desc.memory_proto));
    mark_value(visitor, Value.obj(desc.table_proto));
    mark_value(visitor, Value.obj(desc.global_proto));
    mark_value(visitor, Value.obj(desc.tag_proto));
    mark_value(visitor, Value.obj(desc.exception_proto));
    mark_value(visitor, Value.obj(desc.link_error_proto));
    mark_value(visitor, Value.obj(desc.runtime_error_proto));
}

fn rewriteObjSlot(slot: **Object, visitor: *anyopaque, rewrite_value: value.WasmGcRewriteValueFn) void {
    var v = Value.obj(slot.*);
    rewrite_value(visitor, &v);
    slot.* = v.asObj();
}

fn relocateInstanceDescriptorRoots(desc: *InstanceDescriptor, visitor: *anyopaque, rewrite_value: value.WasmGcRewriteValueFn) void {
    rewriteObjSlot(&desc.proto, visitor, rewrite_value);
    rewriteObjSlot(&desc.roots, visitor, rewrite_value);
    rewriteObjSlot(&desc.function_proto, visitor, rewrite_value);
    rewriteObjSlot(&desc.memory_proto, visitor, rewrite_value);
    rewriteObjSlot(&desc.table_proto, visitor, rewrite_value);
    rewriteObjSlot(&desc.global_proto, visitor, rewrite_value);
    rewriteObjSlot(&desc.tag_proto, visitor, rewrite_value);
    rewriteObjSlot(&desc.exception_proto, visitor, rewrite_value);
    rewriteObjSlot(&desc.link_error_proto, visitor, rewrite_value);
    rewriteObjSlot(&desc.runtime_error_proto, visitor, rewrite_value);
}

fn traceInstanceOwnerGcRoots(raw: *anyopaque, visitor: *anyopaque, mark_value: value.WasmGcMarkValueFn) void {
    const owner: *InstanceOwner = @ptrCast(@alignCast(raw));
    exec.traceInstanceGcRoots(@ptrCast(owner.inst), visitor, mark_value);
    for (owner.bridges) |bridge| mark_value(visitor, bridge.callable);
    var traced_desc: ?*InstanceDescriptor = null;
    if (owner.function_host) |fh| {
        mark_value(visitor, Value.obj(fh.instance_object));
        for (fh.cache) |entry| mark_value(visitor, entry);
        traceInstanceDescriptorRoots(fh.descriptor, visitor, mark_value);
        traced_desc = fh.descriptor;
    }
    if (owner.inst.root_hooks) |hooks| {
        if (hooks.uncaught_ctx) |uctx| {
            const desc: *InstanceDescriptor = @ptrCast(@alignCast(uctx));
            if (traced_desc != desc) traceInstanceDescriptorRoots(desc, visitor, mark_value);
        }
    }
}

fn relocateInstanceOwnerGcRoots(raw: *anyopaque, visitor: *anyopaque, rewrite_value: value.WasmGcRewriteValueFn) void {
    const owner: *InstanceOwner = @ptrCast(@alignCast(raw));
    exec.relocateInstanceGcRoots(@ptrCast(owner.inst), visitor, rewrite_value);
    for (owner.bridges) |*bridge| rewrite_value(visitor, &bridge.callable);
    const old_wrapper = owner.wrapper;
    var wrapped = Value.obj(old_wrapper);
    rewrite_value(visitor, &wrapped);
    owner.wrapper = wrapped.asObj();
    for (owner.inst.globals[owner.inst.module.imported_globals..]) |global| {
        if (global.barrier_ctx == @as(?*anyopaque, @ptrCast(old_wrapper))) {
            global.barrier_ctx = @ptrCast(owner.wrapper);
        }
    }
    for (owner.inst.tables[owner.inst.module.imported_tables..]) |table| {
        if (table.barrier_ctx == @as(?*anyopaque, @ptrCast(old_wrapper))) {
            table.barrier_ctx = @ptrCast(owner.wrapper);
        }
    }
    var relocated_desc: ?*InstanceDescriptor = null;
    if (owner.function_host) |fh| {
        var host_obj = Value.obj(fh.instance_object);
        rewrite_value(visitor, &host_obj);
        fh.instance_object = host_obj.asObj();
        for (fh.cache) |*entry| rewrite_value(visitor, entry);
        relocateInstanceDescriptorRoots(fh.descriptor, visitor, rewrite_value);
        relocated_desc = fh.descriptor;
    }
    if (owner.inst.root_hooks) |hooks| {
        if (hooks.uncaught_ctx) |uctx| {
            const desc: *InstanceDescriptor = @ptrCast(@alignCast(uctx));
            if (relocated_desc != desc) relocateInstanceDescriptorRoots(desc, visitor, rewrite_value);
        }
    }
}

fn setData(a: std.mem.Allocator, rs: *Shape, obj: *Object, name: []const u8, v: Value, attrs: value.PropAttr) !void {
    try obj.setOwn(a, rs, name, v);
    try obj.setAttr(a, name, attrs);
}

fn installMethod(a: std.mem.Allocator, rs: *Shape, obj: *Object, name: []const u8, arity: usize, native: value.NativeFn) !void {
    const method = try gc.allocObj(a);
    method.* = .{ .native = native };
    try interpreter.installNativeProps(a, rs, method, name, arity);
    try setData(a, rs, obj, name, Value.obj(method), .{ .writable = true, .enumerable = false, .configurable = true });
}

fn installMethodWithData(
    a: std.mem.Allocator,
    rs: *Shape,
    obj: *Object,
    name: []const u8,
    arity: usize,
    native: value.NativeFn,
    private_data: *anyopaque,
) !void {
    const method = try gc.allocObj(a);
    method.* = .{ .native = native, .private_data = private_data };
    try interpreter.installNativeProps(a, rs, method, name, arity);
    try setData(a, rs, obj, name, Value.obj(method), .{ .writable = true, .enumerable = false, .configurable = true });
}

fn installAccessor(a: std.mem.Allocator, rs: *Shape, obj: *Object, name: []const u8, getter: value.NativeFn, setter: ?value.NativeFn) !void {
    const get = try gc.allocObj(a);
    get.* = .{ .native = getter };
    try interpreter.installNativeProps(a, rs, get, try std.fmt.allocPrint(a, "get {s}", .{name}), 0);
    var set_value: ?Value = null;
    if (setter) |native| {
        const set = try gc.allocObj(a);
        set.* = .{ .native = native };
        try interpreter.installNativeProps(a, rs, set, try std.fmt.allocPrint(a, "set {s}", .{name}), 1);
        set_value = Value.obj(set);
    }
    try obj.setAccessor(a, name, Value.obj(get), set_value);
    try obj.setAttr(a, name, .{ .enumerable = false, .configurable = true });
}

fn constructorPair(
    env: *Environment,
    rs: *Shape,
    name: []const u8,
    arity: usize,
    native: value.NativeFn,
    parent_proto: *Object,
    function_proto: *Object,
) !struct { ctor: *Object, proto: *Object } {
    const proto = try gc.allocObj(env.arena);
    proto.* = .{ .proto = parent_proto };
    const ctor = try gc.allocObj(env.arena);
    ctor.* = .{ .native = native, .native_ctor = true, .proto = function_proto };
    try interpreter.installNativeProps(env.arena, rs, ctor, name, arity);
    try setData(env.arena, rs, ctor, "prototype", Value.obj(proto), .{ .writable = false, .enumerable = false, .configurable = false });
    try setData(env.arena, rs, proto, "constructor", Value.obj(ctor), .{ .writable = true, .enumerable = false, .configurable = true });
    return .{ .ctor = ctor, .proto = proto };
}

fn activeInterpreter(ctx: *anyopaque) *Interpreter {
    return @ptrCast(@alignCast(ctx));
}

fn storeFor(self: *Interpreter) value.HostError!*context.Context {
    const raw = self.wasm_store_ctx orelse return self.throwError("TypeError", "WebAssembly store is unavailable");
    return @ptrCast(@alignCast(raw));
}

fn languageObject(v: Value) ?*Object {
    if (!v.isObject()) return null;
    const object = v.asObj();
    return if (object.is_bigint or object.is_symbol) null else object;
}

fn constructedPrototype(self: *Interpreter, fallback: *Object) value.HostError!*Object {
    const target = languageObject(self.new_target) orelse return fallback;
    return languageObject(try self.getProperty(Value.obj(target), "prototype")) orelse fallback;
}

fn requireDescriptor(self: *Interpreter, args: []const Value, name: []const u8) value.HostError!*Object {
    if (args.len == 0) return self.throwError("TypeError", name);
    return languageObject(args[0]) orelse return self.throwError("TypeError", name);
}

fn toIndexU32Raw(self: *Interpreter, input: Value, what: []const u8) value.HostError!u32 {
    const number = try self.toNumberV(input);
    // WebIDL [EnforceRange] unsigned long: NaN, ±Infinity, and values outside
    // [0, 2^32 - 1] throw TypeError.
    if (!std.math.isFinite(number))
        return self.throwError("TypeError", what);
    const integer = if (number == 0) 0 else @trunc(number);
    if (integer < 0 or integer > @as(f64, @floatFromInt(std.math.maxInt(u32))))
        return self.throwError("TypeError", what);
    return @intFromFloat(integer);
}

fn toIndexU32(self: *Interpreter, input: Value, maximum: u32, what: []const u8) value.HostError!u32 {
    const value_ = try toIndexU32Raw(self, input, what);
    if (value_ > maximum)
        return self.throwError("RangeError", what);
    return value_;
}

fn addressTypeFromDescriptor(self: *Interpreter, store: *context.Context, descriptor: *Object, what: []const u8) value.HostError!types.AddressType {
    const raw = try self.getProperty(Value.obj(descriptor), "address");
    if (raw.isUndefined()) return .i32;
    const name = try self.toStringV(raw);
    if (std.mem.eql(u8, name, "i32")) return .i32;
    if (std.mem.eql(u8, name, "i64")) {
        if (!store.wasm_features.memory64)
            return self.throwError("TypeError", "WebAssembly memory64 is disabled");
        if (!exec.memory64HostSupported())
            return self.throwError("TypeError", "WebAssembly memory64 requires a 64-bit host");
        return .i64;
    }
    return self.throwError("TypeError", what);
}

fn addressValueToRawU64(self: *Interpreter, input: Value, address: types.AddressType, what: []const u8) value.HostError!u64 {
    if (address == .i32) return @as(u64, try toIndexU32Raw(self, input, what));
    const bigint = try self.toBigIntValue(input);
    const object = bigint.asObj();
    return if (object.bigIntText()) |text|
        std.fmt.parseInt(u64, text, 10) catch return self.throwError("TypeError", what)
    else blk: {
        const value_ = object.bigIntValue();
        if (value_ < 0 or value_ > std.math.maxInt(u64)) return self.throwError("TypeError", what);
        break :blk @as(u64, @intCast(value_));
    };
}

fn addressValueToU64(self: *Interpreter, input: Value, address: types.AddressType, maximum: u64, what: []const u8) value.HostError!u64 {
    const result = try addressValueToRawU64(self, input, address, what);
    if (result > maximum) return self.throwError("RangeError", what);
    return result;
}

fn optionalAddressMaximumRaw(self: *Interpreter, descriptor: *Object, address: types.AddressType, what: []const u8) value.HostError!?u64 {
    const raw = try self.getProperty(Value.obj(descriptor), "maximum");
    if (raw.isUndefined()) return null;
    return try addressValueToRawU64(self, raw, address, what);
}

fn addressValueFromU64(self: *Interpreter, address: types.AddressType, result: u64) value.HostError!Value {
    return switch (address) {
        .i32 => Value.num(@floatFromInt(result)),
        .i64 => try self.makeBigInt(@as(i128, result)),
    };
}

fn errorConstructor(ctx: *anyopaque, _: Value, args: []const Value) value.HostError!Value {
    const self = activeInterpreter(ctx);
    const descriptor: *ErrorDescriptor = @ptrCast(@alignCast(self.active_native.?.private_data.?));
    const root_mark = self.gc_temp_roots.items.len;
    defer self.restoreTempRoots(root_mark);
    const arg0_root = if (args.len > 0) try self.pushTempRoot(args[0]) else 0;
    const arg1_root = if (args.len > 1) try self.pushTempRoot(args[1]) else 0;
    const proto = try constructedPrototype(self, descriptor.proto);
    const proto_root = try self.pushTempRoot(Value.obj(proto));
    const raw_msg = if (args.len > 0) self.tempRoot(arg0_root, args[0]) else Value.undef();
    const message = if (raw_msg.isUndefined()) "" else try self.toStringV(raw_msg);
    const err = try self.makeErrorWithProto(descriptor.name, message, self.tempRoot(proto_root, Value.obj(proto)).asObj());
    const err_root = try self.pushTempRoot(err);
    if (args.len > 1) {
        const options = self.tempRoot(arg1_root, args[1]);
        if (languageObject(options) != null) {
            if (try self.inOperator(Value.str("cause"), options)) {
                const cause = try self.getProperty(self.tempRoot(arg1_root, args[1]), "cause");
                const cause_root = try self.pushTempRoot(cause);
                const live_err = self.tempRoot(err_root, err).asObj();
                const live_cause = self.tempRoot(cause_root, cause);
                // Define own non-enumerable `cause` directly without invoking
                // `Error.prototype.cause` setters (#291).
                try live_err.setOwnWithAttr(
                    self.arena,
                    self.root_shape,
                    "cause",
                    live_cause,
                    .{ .enumerable = false, .configurable = true, .writable = true },
                );
            }
        }
    }
    return self.tempRoot(err_root, err);
}

fn throwCompileError(self: *Interpreter, proto: *Object, diag: *const types.Diagnostic) value.HostError {
    const message = if (diag.offset == types.Diagnostic.no_offset)
        diag.message()
    else
        std.fmt.allocPrint(self.arena, "WebAssembly.Module(): {s} @+{d}", .{ diag.message(), diag.offset }) catch "WebAssembly.Module(): compilation failed";
    return self.throwErrorWithProto("CompileError", message, proto);
}

const BufferCopy = struct {
    bytes: []u8,
    allocator: std.mem.Allocator,
    fn deinit(copy: BufferCopy) void {
        copy.allocator.free(copy.bytes);
    }
};

fn copyBufferSource(self: *Interpreter, input: Value) value.HostError!BufferCopy {
    if (!input.isObject()) return self.throwError("TypeError", "WebAssembly BufferSource must be an ArrayBuffer or ArrayBufferView");
    const object = input.asObj();
    const Kind = union(enum) {
        typed_array: *value.TypedArrayData,
        data_view: *value.DataViewData,
        array_buffer: *value.ArrayBufferData,
    };
    const kind: Kind = if (object.typedArray()) |view|
        .{ .typed_array = view }
    else if (object.dataView()) |view|
        .{ .data_view = view }
    else if (object.arrayBuffer()) |array_buffer|
        .{ .array_buffer = array_buffer }
    else
        return self.throwError("TypeError", "WebAssembly BufferSource must be an ArrayBuffer or ArrayBufferView");

    const buffer: *value.ArrayBufferData = switch (kind) {
        .typed_array => |view| view.buffer.arrayBuffer() orelse return self.throwError("TypeError", "invalid WebAssembly BufferSource"),
        .data_view => |view| view.buffer.arrayBuffer() orelse return self.throwError("TypeError", "invalid WebAssembly BufferSource"),
        .array_buffer => |ab| ab,
    };
    if (buffer.is_shared)
        return self.throwError("TypeError", "WebAssembly BufferSource cannot be a SharedArrayBuffer");

    const allocator = if (self.wasm_store_ctx) |store_ptr|
        (@as(*context.Context, @ptrCast(@alignCast(store_ptr)))).gpa
    else
        self.arena;

    // Acquire `buffer.lockBuffer()` BEFORE checking `isDetached()` or computing
    // view bounds so detached 0-length views/buffers and concurrent resizes
    // cannot race or bypass validation (#285).
    buffer.lockBuffer();
    defer buffer.unlockBuffer();
    if (buffer.isDetached())
        return self.throwError("TypeError", "detached WebAssembly BufferSource");
    const live = buffer.bytes();
    var offset: usize = 0;
    var len: usize = 0;
    switch (kind) {
        .typed_array => |view| {
            const elem_size = view.kind.byteSize();
            if (view.byte_offset > live.len)
                return self.throwError("TypeError", "detached or out-of-bounds WebAssembly BufferSource");
            const elem_count = if (view.track_length)
                (live.len - view.byte_offset) / elem_size
            else blk: {
                const need = std.math.mul(usize, view.length, elem_size) catch
                    return self.throwError("TypeError", "detached or out-of-bounds WebAssembly BufferSource");
                if (need > live.len - view.byte_offset)
                    return self.throwError("TypeError", "detached or out-of-bounds WebAssembly BufferSource");
                break :blk view.length;
            };
            offset = view.byte_offset;
            len = elem_count * elem_size;
        },
        .data_view => |view| {
            if (view.byte_offset > live.len)
                return self.throwError("TypeError", "detached or out-of-bounds WebAssembly BufferSource");
            const byte_len = if (view.track_length)
                live.len - view.byte_offset
            else blk: {
                if (view.byte_length > live.len - view.byte_offset)
                    return self.throwError("TypeError", "detached or out-of-bounds WebAssembly BufferSource");
                break :blk view.byte_length;
            };
            offset = view.byte_offset;
            len = byte_len;
        },
        .array_buffer => {
            offset = 0;
            len = live.len;
        },
    }
    if (offset > live.len or len > live.len - offset)
        return self.throwError("TypeError", "detached or out-of-bounds WebAssembly BufferSource");
    return .{ .bytes = try allocator.dupe(u8, live[offset .. offset + len]), .allocator = allocator };
}

fn moduleFromValue(self: *Interpreter, input: Value) value.HostError!*types.Module {
    if (!input.isObject()) return self.throwError("TypeError", "WebAssembly.Module method requires a Module");
    const erased = input.asObj().wasmModule() orelse return self.throwError("TypeError", "WebAssembly.Module method requires a Module");
    return @ptrCast(@alignCast(erased));
}

fn compileModuleObject(
    self: *Interpreter,
    input: Value,
    descriptor: *ModuleDescriptor,
    prototype: *Object,
) value.HostError!Value {
    var work = runtime_threads.beginInternalWork(.wasm_compilation);
    defer work.end();
    const root_mark = self.gc_temp_roots.items.len;
    defer self.restoreTempRoots(root_mark);
    const proto_root = try self.pushTempRoot(Value.obj(prototype));
    const copy = try copyBufferSource(self, input);
    defer copy.deinit();
    const owner = self.wasm_store_ctx orelse return self.throwError("TypeError", "WebAssembly store is unavailable");
    const store: *context.Context = @ptrCast(@alignCast(owner));
    var scratch = runtime_threads.ScratchAllocator.init(.wasm_compilation, store.gpa);
    defer scratch.deinit();
    var diag: types.Diagnostic = .{};
    const module = decode.decodeWithFeatures(store.gpa, copy.bytes, store.wasm_features, &diag) catch |err| switch (err) {
        error.Malformed => return throwCompileError(self, descriptor.compile_error_proto, &diag),
        error.OutOfMemory => return error.OutOfMemory,
    };
    var module_owned = false;
    errdefer if (!module_owned) decode.destroyModule(store.gpa, module);
    validate_mod.validateWithAllocator(module, &diag, scratch.allocator()) catch {
        return throwCompileError(self, descriptor.compile_error_proto, &diag);
    };
    const object = try gc.allocObj(self.arena);
    object.* = .{ .proto = self.tempRoot(proto_root, Value.obj(prototype)).asObj() };
    const obj_root = try self.pushTempRoot(Value.obj(object));
    try store.appendWasmOwned(.{ .module = @ptrCast(module) });
    module_owned = true;
    try self.tempRoot(obj_root, Value.obj(object)).asObj().setWasmModule(self.arena, @ptrCast(module));
    return self.tempRoot(obj_root, Value.obj(object));
}

fn moduleConstructor(ctx: *anyopaque, _: Value, args: []const Value) value.HostError!Value {
    const self = activeInterpreter(ctx);
    const descriptor: *ModuleDescriptor = @ptrCast(@alignCast(self.active_native.?.private_data.?));
    if (self.new_target.isUndefined()) return self.throwError("TypeError", "WebAssembly.Module must be called with new");
    if (args.len == 0) return self.throwError("TypeError", "WebAssembly.Module requires a BufferSource");
    const root_mark = self.gc_temp_roots.items.len;
    defer self.restoreTempRoots(root_mark);
    const arg0_root = try self.pushTempRoot(args[0]);
    const proto = try constructedPrototype(self, descriptor.proto);
    return compileModuleObject(self, self.tempRoot(arg0_root, args[0]), descriptor, proto);
}

fn validate(ctx: *anyopaque, _: Value, args: []const Value) value.HostError!Value {
    const self = activeInterpreter(ctx);
    if (args.len == 0) return self.throwError("TypeError", "WebAssembly.validate requires a BufferSource");
    var work = runtime_threads.beginInternalWork(.wasm_compilation);
    defer work.end();
    const copy = try copyBufferSource(self, args[0]);
    defer copy.deinit();
    const store = if (self.wasm_store_ctx) |store_ptr| @as(?*context.Context, @ptrCast(@alignCast(store_ptr))) else null;
    const allocator = if (store) |owner| owner.gpa else self.arena;
    var scratch = runtime_threads.ScratchAllocator.init(.wasm_compilation, allocator);
    defer scratch.deinit();
    const scratch_allocator = scratch.allocator();
    var diag: types.Diagnostic = .{};
    const module = decode.decodeWithFeatures(scratch_allocator, copy.bytes, if (store) |owner| owner.wasm_features else .{}, &diag) catch |err| return switch (err) {
        error.Malformed => Value.boolVal(false),
        error.OutOfMemory => error.OutOfMemory,
    };
    defer decode.destroyModule(scratch_allocator, module);
    validate_mod.validateWithAllocator(module, &diag, scratch_allocator) catch {
        if (std.mem.eql(u8, diag.message(), "out of memory")) return error.OutOfMemory;
        return Value.boolVal(false);
    };
    return Value.boolVal(true);
}

fn appendDescriptor(self: *Interpreter, array: *Object, fields: []const struct { []const u8, []const u8 }) value.HostError!void {
    const root_mark = self.gc_temp_roots.items.len;
    defer self.restoreTempRoots(root_mark);
    const array_root = try self.pushTempRoot(Value.obj(array));
    const item = try self.newObject();
    const item_root = try self.pushTempRoot(item);
    for (fields) |field| {
        const str_val = try Value.strAlloc(self.arena, field[1]);
        try self.setProp(self.tempRoot(item_root, item).asObj(), field[0], str_val);
    }
    const live_array = self.tempRoot(array_root, Value.obj(array)).asObj();
    const live_item = self.tempRoot(item_root, item);
    try live_array.appendElement(self.arena, live_item);
    gc.barrierValueFrom(live_array, live_item);
}

fn moduleImports(ctx: *anyopaque, _: Value, args: []const Value) value.HostError!Value {
    const self = activeInterpreter(ctx);
    const module = try moduleFromValue(self, if (args.len > 0) args[0] else Value.undef());
    const root_mark = self.gc_temp_roots.items.len;
    defer self.restoreTempRoots(root_mark);
    const result = try self.newArray();
    const result_root = try self.pushTempRoot(result);
    for (module.imports) |entry| try appendDescriptor(self, self.tempRoot(result_root, result).asObj(), &.{ .{ "module", entry.module }, .{ "name", entry.name }, .{ "kind", entry.desc.kind().name() } });
    return self.tempRoot(result_root, result);
}

fn moduleExports(ctx: *anyopaque, _: Value, args: []const Value) value.HostError!Value {
    const self = activeInterpreter(ctx);
    const module = try moduleFromValue(self, if (args.len > 0) args[0] else Value.undef());
    const root_mark = self.gc_temp_roots.items.len;
    defer self.restoreTempRoots(root_mark);
    const result = try self.newArray();
    const result_root = try self.pushTempRoot(result);
    for (module.exports) |entry| try appendDescriptor(self, self.tempRoot(result_root, result).asObj(), &.{ .{ "name", entry.name }, .{ "kind", entry.kind.name() } });
    return self.tempRoot(result_root, result);
}

fn moduleCustomSections(ctx: *anyopaque, _: Value, args: []const Value) value.HostError!Value {
    const self = activeInterpreter(ctx);
    if (args.len < 2) return self.throwError("TypeError", "WebAssembly.Module.customSections requires 2 arguments");
    const module = try moduleFromValue(self, args[0]);
    const root_mark = self.gc_temp_roots.items.len;
    defer self.restoreTempRoots(root_mark);
    const requested_raw = try self.toStringV(args[1]);
    const store = if (self.wasm_store_ctx) |store_ptr| @as(?*context.Context, @ptrCast(@alignCast(store_ptr))) else null;
    const requested_alloc = if (store) |s| s.gpa else self.arena;
    const requested = try requested_alloc.dupe(u8, requested_raw);
    defer if (store != null) requested_alloc.free(requested);
    const result = try self.newArray();
    const result_root = try self.pushTempRoot(result);
    for (module.custom_sections) |section| {
        if (!std.mem.eql(u8, section.name, requested)) continue;
        const buffer = try self.makeArrayBuffer(section.bytes.len);
        const buf_root = try self.pushTempRoot(Value.obj(buffer));
        @memcpy(buffer.arrayBuffer().?.bytes(), section.bytes);
        const live_result = self.tempRoot(result_root, result).asObj();
        const live_buf = self.tempRoot(buf_root, Value.obj(buffer));
        try live_result.appendElement(self.arena, live_buf);
        gc.barrierValueFrom(live_result, live_buf);
        self.restoreTempRoots(buf_root);
    }
    return self.tempRoot(result_root, result);
}

fn makeMemoryBuffer(self: *Interpreter, store: *context.Context, mem: *exec.MemoryInst) value.HostError!*Object {
    if (mem.shared_storage) |storage| {
        const buffer = try interpreter.makeSharedArrayBufferWrapper(self, storage.retain());
        const data = buffer.arrayBuffer().?;
        // WebAssembly exposes a fixed-length SAB snapshot. A successful grow
        // installs a fresh wrapper over this same storage; this wrapper keeps
        // its present length forever and is never detached.
        data.shared_fixed_byte_length = mem.bytes().len;
        data.max_byte_length = null;
        data.is_wasm_memory = true;
        buffer.setExtensible(false);
        return buffer;
    }
    const bytes = mem.bytes();
    const owner = try store.createExternalBufferOwner(
        if (bytes.len == 0) null else @ptrCast(bytes.ptr),
        null,
        null,
    );
    const buffer = try self.makeExternalArrayBuffer(bytes, owner);
    buffer.arrayBuffer().?.is_wasm_memory = true;
    return buffer;
}

const PreparedMemoryGrow = struct {
    self: *Interpreter,
    saved_root_len: usize,
    root_idx: usize,
    fresh: *Object,
    ext_owner: ?*value.ExternalBufferOwner,
};

var deferred_shared_grow_sentinel: u8 = 0;

fn isDeferredSharedGrow(prepared: *anyopaque) bool {
    return prepared == @as(*anyopaque, @ptrCast(&deferred_shared_grow_sentinel));
}

fn memoryGrowPrepare(raw: *anyopaque, mem: *exec.MemoryInst) ?*anyopaque {
    const owner: *MemoryOwner = @ptrCast(@alignCast(raw));
    if (owner.mem != mem) return null;
    const active_raw = active_wasm_interp orelse {
        if (mem.isShared()) return @ptrCast(&deferred_shared_grow_sentinel);
        return null;
    };
    const self: *Interpreter = @ptrCast(@alignCast(active_raw));
    if (self.wasm_store_ctx != @as(?*anyopaque, @ptrCast(owner.store))) {
        // Shared memory growth from a sibling realm defers wrapper creation;
        // unshared memory growth from a sibling realm must fail closed rather
        // than allocating a replacement ArrayBuffer on a foreign GC heap (#284).
        if (mem.isShared()) return @ptrCast(&deferred_shared_grow_sentinel);
        return null;
    }
    const saved_exc = self.exception;
    const saved_root_len = self.gc_temp_roots.items.len;
    var ext_owner: ?*value.ExternalBufferOwner = null;
    const fresh: *Object = blk: {
        if (mem.shared_storage) |storage| {
            const buffer = interpreter.makeSharedArrayBufferWrapper(self, storage.retain()) catch {
                self.exception = saved_exc;
                return null;
            };
            const data = buffer.arrayBuffer().?;
            data.shared_fixed_byte_length = mem.bytes().len;
            data.max_byte_length = null;
            data.is_wasm_memory = true;
            buffer.setExtensible(false);
            break :blk buffer;
        }
        const eo = owner.store.createExternalBufferOwner(null, null, null) catch {
            self.exception = saved_exc;
            return null;
        };
        const buffer = self.makeExternalArrayBuffer(&.{}, eo) catch {
            self.exception = saved_exc;
            return null;
        };
        buffer.arrayBuffer().?.is_wasm_memory = true;
        ext_owner = eo;
        break :blk buffer;
    };
    const root_idx = self.pushTempRoot(Value.obj(fresh)) catch {
        self.exception = saved_exc;
        return null;
    };
    const prep = owner.store.gpa.create(PreparedMemoryGrow) catch {
        self.restoreTempRoots(saved_root_len);
        self.exception = saved_exc;
        return null;
    };
    prep.* = .{
        .self = self,
        .saved_root_len = saved_root_len,
        .root_idx = root_idx,
        .fresh = fresh,
        .ext_owner = ext_owner,
    };
    return @ptrCast(prep);
}

fn memoryGrowCommit(raw: *anyopaque, mem: *exec.MemoryInst, prepared: *anyopaque, new_bytes: []u8) bool {
    const owner: *MemoryOwner = @ptrCast(@alignCast(raw));
    if (owner.mem != mem) return false;
    if (isDeferredSharedGrow(prepared)) return true;
    const prep: *PreparedMemoryGrow = @ptrCast(@alignCast(prepared));
    const fresh = prep.self.tempRoot(prep.root_idx, Value.obj(prep.fresh)).asObj();
    const data = fresh.arrayBuffer() orelse return false;
    if (mem.isShared()) {
        // Shared memory growth never detaches the historical buffer. The new
        // fixed-length wrapper aliases the same Shared Data Block at the new
        // length, exactly as the Threads JS API requires.
        data.shared_fixed_byte_length = new_bytes.len;
        if (!owner.wrapper.replaceWasmMemoryBuffer(fresh, false)) return false;
        gc.barrierCellFrom(owner.wrapper, fresh);
        return true;
    }
    // The replacement object is already allocated before `grow_lock`; only
    // bind its backing pointer and publish it atomically here.
    data.swapLocalData(new_bytes);
    if (prep.ext_owner) |eo| {
        eo.bytes = if (new_bytes.len == 0) null else @ptrCast(new_bytes.ptr);
    }
    if (!owner.wrapper.replaceWasmMemoryBufferLocked(fresh, true, owner.relocate_locked_ab)) return false;
    gc.barrierCellFrom(owner.wrapper, fresh);
    return true;
}

fn memoryGrowFinish(raw: *anyopaque, mem: *exec.MemoryInst, prepared: *anyopaque) void {
    const owner: *MemoryOwner = @ptrCast(@alignCast(raw));
    std.debug.assert(owner.mem == mem);
    if (isDeferredSharedGrow(prepared)) return;
    const prep: *PreparedMemoryGrow = @ptrCast(@alignCast(prepared));
    prep.self.restoreTempRoots(prep.saved_root_len);
    owner.store.gpa.destroy(prep);
}

fn memoryDidGrow(raw: *anyopaque, mem: *exec.MemoryInst) bool {
    const owner: *MemoryOwner = @ptrCast(@alignCast(raw));
    if (owner.mem != mem) return false;
    const active_raw = active_wasm_interp orelse {
        if (mem.isShared()) return true;
        return false;
    };
    const self: *Interpreter = @ptrCast(@alignCast(active_raw));
    if (self.wasm_store_ctx != @as(?*anyopaque, @ptrCast(owner.store))) {
        if (mem.isShared()) return true;
        return false;
    }
    const saved_exc = self.exception;
    const fresh = makeMemoryBuffer(self, owner.store, mem) catch {
        self.exception = saved_exc;
        return false;
    };
    if (mem.isShared()) {
        if (!owner.wrapper.replaceWasmMemoryBuffer(fresh, false)) return false;
        gc.barrierCellFrom(owner.wrapper, fresh);
        return true;
    }
    if (!owner.wrapper.replaceWasmMemoryBufferLocked(fresh, true, owner.relocate_locked_ab)) return false;
    gc.barrierCellFrom(owner.wrapper, fresh);
    return true;
}

fn memoryRelocationLock(raw: *anyopaque, mem: *exec.MemoryInst) ?*anyopaque {
    const owner: *MemoryOwner = @ptrCast(@alignCast(raw));
    if (owner.mem != mem or mem.isShared()) return null;
    const state = owner.wrapper.wasmMemorySnapshot() orelse return null;
    const buffer = (state.buffer_obj orelse return null).arrayBuffer() orelse return null;
    buffer.lockBuffer();
    if (buffer.isDetached() or buffer.local_data.ptr != mem.local_bytes.ptr) {
        buffer.unlockBuffer();
        return null;
    }
    owner.relocate_locked_ab = buffer;
    return @ptrCast(buffer);
}

fn memoryRelocationUnlock(raw: *anyopaque, mem: *exec.MemoryInst, token: *anyopaque) void {
    const owner: *MemoryOwner = @ptrCast(@alignCast(raw));
    std.debug.assert(owner.mem == mem and !mem.isShared());
    const buffer: *value.ArrayBufferData = @ptrCast(@alignCast(token));
    if (owner.relocate_locked_ab == buffer) owner.relocate_locked_ab = null;
    buffer.unlockBuffer();
}

fn memoryGrowStopBegin(raw: *anyopaque, mem: *exec.MemoryInst) ?*anyopaque {
    const owner: *MemoryOwner = @ptrCast(@alignCast(raw));
    if (owner.mem != mem or mem.isShared()) return null;
    const self: *Interpreter = @ptrCast(@alignCast(active_wasm_interp orelse return null));
    if (self.mutator_stop_request == null) return null;
    if (self.mutator_stop_owner) |cur| if (cur.load(.acquire) == self) return null;
    _ = owner.store.beginMutatorStop(self);
    return @ptrCast(owner.store);
}

fn memoryGrowStopEnd(raw: *anyopaque, mem: *exec.MemoryInst, token: *anyopaque) void {
    const owner: *MemoryOwner = @ptrCast(@alignCast(raw));
    std.debug.assert(owner.mem == mem and !mem.isShared());
    const store: *context.Context = @ptrCast(@alignCast(token));
    var stop = context.Context.MutatorStop{ .context = store };
    stop.end();
}

fn memoryFromThis(self: *Interpreter, this: Value, operation: []const u8) value.HostError!*MemoryOwner {
    const object = languageObject(this) orelse return self.throwError("TypeError", operation);
    const state = object.wasmMemorySnapshot() orelse return self.throwError("TypeError", operation);
    return @ptrCast(@alignCast(state.mem orelse return self.throwError("TypeError", operation)));
}

fn memoryConstructor(ctx: *anyopaque, _: Value, args: []const Value) value.HostError!Value {
    const self = activeInterpreter(ctx);
    const native: *MemoryDescriptor = @ptrCast(@alignCast(self.active_native.?.private_data.?));
    if (self.new_target.isUndefined()) return self.throwError("TypeError", "WebAssembly.Memory must be called with new");
    const descriptor = try requireDescriptor(self, args, "WebAssembly.Memory requires a descriptor object");
    const root_mark = self.gc_temp_roots.items.len;
    defer self.restoreTempRoots(root_mark);
    const desc_root = try self.pushTempRoot(Value.obj(descriptor));
    const store = try storeFor(self);
    // WebIDL MemoryDescriptor members read and type-converted in
    // lexicographical order (address, initial, maximum, shared) before
    // semantic range checks.
    const address = try addressTypeFromDescriptor(self, store, self.tempRoot(desc_root, Value.obj(descriptor)).asObj(), "WebAssembly.Memory address must be i32 or i64");
    const raw_initial = try self.getProperty(self.tempRoot(desc_root, Value.obj(descriptor)), "initial");
    if (raw_initial.isUndefined()) return self.throwError("TypeError", "WebAssembly.Memory descriptor requires initial");
    const initial = try addressValueToRawU64(self, raw_initial, address, "WebAssembly.Memory initial is out of range");
    const maximum = try optionalAddressMaximumRaw(self, self.tempRoot(desc_root, Value.obj(descriptor)).asObj(), address, "WebAssembly.Memory maximum is out of range");
    const shared = (try self.getProperty(self.tempRoot(desc_root, Value.obj(descriptor)), "shared")).toBoolean();
    const max_pages = address.maxMemoryPages();
    if (initial > max_pages) return self.throwError("RangeError", "WebAssembly.Memory initial is out of range");
    if (maximum) |max_val| {
        if (max_val > max_pages or max_val < initial)
            return self.throwError("RangeError", "WebAssembly.Memory maximum is out of range");
    }
    if (shared and maximum == null)
        return self.throwError("TypeError", "shared WebAssembly.Memory requires a maximum");
    if (shared and !store.wasm_features.threads)
        return self.throwError("TypeError", "shared WebAssembly.Memory requires the threads feature");
    const proto = try constructedPrototype(self, native.proto);
    const proto_root = try self.pushTempRoot(Value.obj(proto));

    const mem = exec.createMemoryAddressed(store.gpa, address, initial, maximum, shared) catch
        return self.throwError("RangeError", "WebAssembly.Memory could not be allocated");
    errdefer exec.destroyMemory(store.gpa, mem);
    const object = try gc.allocObj(self.arena);
    object.* = .{ .proto = self.tempRoot(proto_root, Value.obj(proto)).asObj() };
    const obj_root = try self.pushTempRoot(Value.obj(object));
    const owner = try store.gpa.create(MemoryOwner);
    errdefer store.gpa.destroy(owner);
    owner.* = .{ .store = store, .mem = mem, .wrapper = object };
    owner.gc_state = .{
        .context = @ptrCast(owner),
        .relocate = relocateMemoryOwnerGcRoots,
    };
    const buffer = try makeMemoryBuffer(self, store, mem);
    const buf_root = try self.pushTempRoot(Value.obj(buffer));
    const pre_object = self.tempRoot(obj_root, Value.obj(object)).asObj();
    const state = try pre_object.wasmMemoryState(self.arena);
    const live_object = self.tempRoot(obj_root, Value.obj(object)).asObj();
    const live_buffer = self.tempRoot(buf_root, Value.obj(buffer)).asObj();
    owner.wrapper = live_object;
    try store.appendWasmOwned(.{ .memory = @ptrCast(owner) });
    state.mem = @ptrCast(owner);
    state.buffer_obj = live_buffer;
    state.gc_state = &owner.gc_state;
    gc.barrierCellFrom(live_object, live_buffer);
    mem.on_grow = memoryDidGrow;
    mem.on_grow_prepare = memoryGrowPrepare;
    mem.on_grow_commit = memoryGrowCommit;
    mem.on_grow_finish = memoryGrowFinish;
    mem.on_relocate_lock = memoryRelocationLock;
    mem.on_relocate_unlock = memoryRelocationUnlock;
    mem.on_grow_stop_begin = memoryGrowStopBegin;
    mem.on_grow_stop_end = memoryGrowStopEnd;
    mem.on_grow_ctx = @ptrCast(owner);
    return Value.obj(live_object);
}

fn memoryBufferGetter(ctx: *anyopaque, this: Value, _: []const Value) value.HostError!Value {
    const self = activeInterpreter(ctx);
    const object = languageObject(this) orelse return self.throwError("TypeError", "WebAssembly.Memory.prototype.buffer getter requires a Memory");
    const state = object.wasmMemorySnapshot() orelse return self.throwError("TypeError", "WebAssembly.Memory.prototype.buffer getter requires a Memory");
    const owner: *MemoryOwner = @ptrCast(@alignCast(state.mem orelse return self.throwError("TypeError", "WebAssembly.Memory.prototype.buffer getter requires a Memory")));
    if (owner.mem.isShared()) {
        const live_len = owner.mem.bytes().len;
        if (state.buffer_obj) |buf| {
            if (buf.arrayBuffer()) |ab| {
                if (ab.shared_fixed_byte_length == live_len) return Value.obj(buf);
            }
        }
        const root_mark = self.gc_temp_roots.items.len;
        defer self.restoreTempRoots(root_mark);
        const obj_root = try self.pushTempRoot(Value.obj(object));
        const fresh = try makeMemoryBuffer(self, owner.store, owner.mem);
        const live_object = self.tempRoot(obj_root, Value.obj(object)).asObj();
        if (self.wasm_store_ctx == @as(?*anyopaque, @ptrCast(owner.store))) {
            _ = live_object.replaceWasmMemoryBuffer(fresh, false);
            gc.barrierCellFrom(live_object, fresh);
        }
        return Value.obj(fresh);
    }
    return Value.obj(state.buffer_obj orelse return self.throwError("TypeError", "WebAssembly.Memory buffer is unavailable"));
}

fn memoryGrow(ctx: *anyopaque, this: Value, args: []const Value) value.HostError!Value {
    const self = activeInterpreter(ctx);
    const owner = try memoryFromThis(self, this, "WebAssembly.Memory.prototype.grow requires a Memory");
    const delta = try addressValueToU64(self, if (args.len > 0) args[0] else Value.undef(), owner.mem.address, owner.mem.address.maxMemoryPages(), "WebAssembly.Memory grow delta is out of range");
    const previous = active_wasm_interp;
    active_wasm_interp = @ptrCast(self);
    defer active_wasm_interp = previous;
    // Rely on `exec.memoryGrowAddressed`'s prepare-then-stop hooks so
    // `memoryGrowPrepare` allocates the fresh JS ArrayBuffer outside the
    // mutator stop and avoids lock-ordering inversion with OOM recovery GC (#222).
    const result = exec.memoryGrowAddressed(owner.mem, delta) orelse
        return self.throwError("RangeError", "WebAssembly.Memory could not grow");
    return addressValueFromU64(self, owner.mem.address, result);
}

const TableRef = struct {
    value: Value,
    slot: exec.ValueSlot,
};

fn tableRefFromValue(self: *Interpreter, store: *context.Context, inst: ?*exec.Instance, elem_type: types.ValType, input: Value) value.HostError!TableRef {
    return tableRefFromValueWithModule(self, store, if (inst) |i| i.module else null, elem_type, input);
}

fn tableRefFromValueWithModule(self: *Interpreter, store: *context.Context, target_mod: ?*const types.Module, elem_type: types.ValType, input: Value) value.HostError!TableRef {
    if (elem_type.refType()) |reference| {
        if (reference.heap == .extern_ or reference.heap == .noextern) {
            const slot = try jsToWasmExternReference(self, elem_type, input);
            return .{ .value = if (slot == .externref) input else Value.nul(), .slot = slot };
        }
        if (!isFunctionReferenceTypeForModule(target_mod, elem_type)) {
            const is_exception = reference.heap == .exn or reference.heap == .noexn;
            const slot = if (is_exception)
                try jsToWasmExceptionReference(self, elem_type, input)
            else
                try jsToWasmGcReferenceWithModule(self, target_mod, elem_type, input);
            const tracked_value = if (is_exception)
                input
            else switch (slot) {
                .hostref => |host| host,
                else => Value.nul(),
            };
            return .{ .value = tracked_value, .slot = slot };
        }
    }
    const ref_type = elem_type.refType();
    if (input.isNull()) {
        if (ref_type) |reference| {
            if (!reference.nullable)
                return self.throwError("TypeError", "WebAssembly non-nullable function reference cannot be null");
        }
        return .{ .value = Value.nul(), .slot = .{ .funcref = null } };
    }
    const object = languageObject(input) orelse return self.throwError("TypeError", "WebAssembly.Table value must be null or a WebAssembly function");
    const state = object.wasmFunction() orelse return self.throwError("TypeError", "WebAssembly.Table value must be null or a WebAssembly function");
    const owner: *FunctionOwner = @ptrCast(@alignCast(state.func orelse return self.throwError("TypeError", "WebAssembly function is unavailable")));
    if (owner.store != store) return self.throwError("TypeError", "WebAssembly function belongs to a different store");
    const slot: exec.ValueSlot = .{ .funcref = @ptrCast(owner.func) };
    if (ref_type) |reference| {
        if (reference.heap == .nofunc)
            return self.throwError("TypeError", "WebAssembly function does not match nofuncref");
        if (reference.heap.concreteIndex() != null) {
            if (!exec.gcReferenceSlotMatchesModule(target_mod, slot, elem_type))
                return self.throwError("TypeError", "WebAssembly function signature does not match reference type");
        }
    }
    return .{ .value = input, .slot = slot };
}

fn tableFromThis(self: *Interpreter, this: Value, operation: []const u8) value.HostError!*TableOwner {
    const object = languageObject(this) orelse return self.throwError("TypeError", operation);
    const state = object.wasmTable() orelse return self.throwError("TypeError", operation);
    return @ptrCast(@alignCast(state.table orelse return self.throwError("TypeError", operation)));
}

fn allocateTableRefs(store: *context.Context, len: usize, fill: Value) value.HostError![]std.atomic.Value(u64) {
    const refs = try store.gpa.alloc(std.atomic.Value(u64), len);
    for (refs) |*ref| ref.* = .init(fill.bits);
    return refs;
}

fn defaultWasmRefValue(self: *Interpreter, elem_type: types.ValType) value.HostError!Value {
    if (elem_type.refType()) |reference| {
        if (!reference.nullable)
            return self.throwError("TypeError", "non-nullable WebAssembly reference type has no default value");
        if (reference.heap == .extern_) return Value.undef();
        return Value.nul();
    }
    return Value.nul();
}

fn parseJsRefValType(store: *const context.Context, name: []const u8, allow_anyfunc_alias: bool) ?types.ValType {
    if ((allow_anyfunc_alias and std.mem.eql(u8, name, "anyfunc")) or std.mem.eql(u8, name, "funcref"))
        return .funcref;
    if (store.wasm_features.reference_types and std.mem.eql(u8, name, "externref"))
        return .externref;
    if (store.wasm_features.exception_handling and std.mem.eql(u8, name, "exnref"))
        return .exnref;
    if (store.wasm_features.gc) {
        if (std.mem.eql(u8, name, "anyref")) return .anyref;
        if (std.mem.eql(u8, name, "eqref")) return .eqref;
        if (std.mem.eql(u8, name, "i31ref")) return .i31ref;
        if (std.mem.eql(u8, name, "structref")) return .structref;
        if (std.mem.eql(u8, name, "arrayref")) return .arrayref;
        if (std.mem.eql(u8, name, "nullref")) return .nullref;
        if (std.mem.eql(u8, name, "nullfuncref")) return .nofuncref;
        if (std.mem.eql(u8, name, "nullexternref")) return .noexternref;
        if (store.wasm_features.exception_handling and std.mem.eql(u8, name, "nullexnref"))
            return .nullexnref;
    }
    return null;
}

fn tableConstructor(ctx: *anyopaque, _: Value, args: []const Value) value.HostError!Value {
    const self = activeInterpreter(ctx);
    const native: *TableDescriptor = @ptrCast(@alignCast(self.active_native.?.private_data.?));
    if (self.new_target.isUndefined()) return self.throwError("TypeError", "WebAssembly.Table must be called with new");
    const descriptor = try requireDescriptor(self, args, "WebAssembly.Table requires a descriptor object");
    const root_mark = self.gc_temp_roots.items.len;
    defer self.restoreTempRoots(root_mark);
    const desc_root = try self.pushTempRoot(Value.obj(descriptor));
    const arg1_root = if (args.len > 1) try self.pushTempRoot(args[1]) else 0;
    const store = try storeFor(self);
    // WebIDL TableDescriptor members read and type-converted in
    // lexicographical order (address, element, initial, maximum) before
    // semantic range checks.
    const address = try addressTypeFromDescriptor(self, store, self.tempRoot(desc_root, Value.obj(descriptor)).asObj(), "WebAssembly.Table address must be i32 or i64");
    const element = try self.toStringV(try self.getProperty(self.tempRoot(desc_root, Value.obj(descriptor)), "element"));
    const elem_type: types.ValType = parseJsRefValType(store, element, true) orelse
        return self.throwError("TypeError", "WebAssembly.Table descriptor has an unsupported element type");
    const raw_initial = try self.getProperty(self.tempRoot(desc_root, Value.obj(descriptor)), "initial");
    if (raw_initial.isUndefined()) return self.throwError("TypeError", "WebAssembly.Table descriptor requires initial");
    const initial = try addressValueToRawU64(self, raw_initial, address, "WebAssembly.Table initial is out of range");
    const maximum = try optionalAddressMaximumRaw(self, self.tempRoot(desc_root, Value.obj(descriptor)).asObj(), address, "WebAssembly.Table maximum is out of range");
    const max_elems = address.maxTableElements();
    if (initial > max_elems) return self.throwError("RangeError", "WebAssembly.Table initial is out of range");
    if (maximum) |max_val| {
        if (max_val > max_elems or max_val < initial)
            return self.throwError("RangeError", "WebAssembly.Table maximum is out of range");
    }
    const proto = try constructedPrototype(self, native.proto);
    const proto_root = try self.pushTempRoot(Value.obj(proto));
    const has_explicit_fill = args.len > 1 and !self.tempRoot(arg1_root, args[1]).isUndefined();
    const raw_fill = if (has_explicit_fill)
        self.tempRoot(arg1_root, args[1])
    else
        try defaultWasmRefValue(self, elem_type);
    const fill = try tableRefFromValue(self, store, null, elem_type, raw_fill);
    const fill_root = try self.pushTempRoot(fill.value);

    const object = try gc.allocObj(self.arena);
    object.* = .{ .proto = self.tempRoot(proto_root, Value.obj(proto)).asObj() };
    const obj_root = try self.pushTempRoot(Value.obj(object));
    const live_fill_val = self.tempRoot(fill_root, fill.value);
    var fill_slot = fill.slot;
    if (fill_slot == .externref) fill_slot = .{ .externref = live_fill_val };
    if (fill_slot == .hostref) fill_slot = .{ .hostref = live_fill_val };
    const table = exec.createTableAddressed(store.gpa, address, elem_type, initial, maximum) catch
        return self.throwError("RangeError", "WebAssembly.Table could not be allocated");
    errdefer exec.destroyTable(store.gpa, table);
    @memset(table.elems, fill_slot);
    const refs = try allocateTableRefs(store, @intCast(initial), live_fill_val);
    errdefer store.gpa.free(refs);
    const owner = try store.gpa.create(TableOwner);
    errdefer store.gpa.destroy(owner);
    const pre_object = self.tempRoot(obj_root, Value.obj(object)).asObj();
    const state = try pre_object.wasmTableState(self.arena);
    const live_object = self.tempRoot(obj_root, Value.obj(object)).asObj();
    owner.* = .{ .store = store, .arena = self.arena, .table = table, .wrapper = live_object, .refs = refs };
    owner.gc_state = .{
        .context = @ptrCast(owner),
        .trace = traceTableOwnerGcRoots,
        .verify = traceTableOwnerGcRoots,
        .relocate = relocateTableOwnerGcRoots,
    };
    try store.appendWasmOwned(.{ .table = @ptrCast(owner) });
    installTableHost(owner);
    state.table = @ptrCast(owner);
    state.refs = refs;
    state.gc_state = &owner.gc_state;
    const final_fill_val = self.tempRoot(fill_root, fill.value);
    gc.barrierValueFrom(live_object, final_fill_val);
    barrierWasmReferenceFrom(live_object, fill_slot);
    return Value.obj(live_object);
}

fn tableLengthGetter(ctx: *anyopaque, this: Value, _: []const Value) value.HostError!Value {
    const self = activeInterpreter(ctx);
    const owner = try tableFromThis(self, this, "WebAssembly.Table.prototype.length getter requires a Table");
    owner.lockOwner();
    defer owner.unlockOwner();
    return addressValueFromU64(self, owner.table.address, owner.refs.len);
}

fn tableGet(ctx: *anyopaque, this: Value, args: []const Value) value.HostError!Value {
    const self = activeInterpreter(ctx);
    const owner = try tableFromThis(self, this, "WebAssembly.Table.prototype.get requires a Table");
    const index = try addressValueToU64(self, if (args.len > 0) args[0] else Value.undef(), owner.table.address, owner.table.address.maxTableElements(), "WebAssembly.Table index is out of range");
    while (true) {
        owner.lockOwner();
        owner.table.lockTable();
        if (index >= owner.table.elems.len) {
            owner.table.unlockTable();
            owner.unlockOwner();
            return self.throwError("RangeError", "WebAssembly.Table index is out of bounds");
        }
        const slot = owner.table.elems[@intCast(index)];
        const mirrored: Value = .{ .bits = owner.refs[@intCast(index)].load(.acquire) };
        owner.table.unlockTable();
        owner.unlockOwner();
        switch (slot) {
            .externref, .hostref => |host| return host,
            .funcref => |maybe_func| {
                const func = maybe_func orelse return Value.nul();
                if (mirroredFunctionMatches(mirrored, func)) return mirrored;
                const previous = active_wasm_interp;
                active_wasm_interp = @ptrCast(self);
                const resolved = wasmSlotToJs(self, .funcref, slot, null) catch |err| {
                    active_wasm_interp = previous;
                    return err;
                };
                active_wasm_interp = previous;
                owner.lockOwner();
                owner.table.lockTable();
                const unchanged = index < owner.table.elems.len and
                    owner.table.elems[@intCast(index)] == .funcref and
                    owner.table.elems[@intCast(index)].funcref == func;
                if (unchanged) owner.refs[@intCast(index)].store(resolved.bits, .release);
                owner.table.unlockTable();
                owner.unlockOwner();
                if (unchanged) {
                    gc.barrierValueFrom(owner.wrapper, resolved);
                    return resolved;
                }
            },
            .exnref, .i31ref, .gcref, .externalized_gcref, .externalized_i31 => {
                const resolved = try wasmSlotToJs(self, owner.table.type, slot, owner.table.owner_instance);
                owner.lockOwner();
                owner.table.lockTable();
                const unchanged = index < owner.table.elems.len and std.meta.eql(owner.table.elems[@intCast(index)], slot);
                owner.table.unlockTable();
                owner.unlockOwner();
                if (unchanged) return resolved;
            },
            .numeric, .vector => unreachable,
        }
    }
}

fn tableSet(ctx: *anyopaque, this: Value, args: []const Value) value.HostError!Value {
    const self = activeInterpreter(ctx);
    const owner = try tableFromThis(self, this, "WebAssembly.Table.prototype.set requires a Table");
    const root_mark = self.gc_temp_roots.items.len;
    defer self.restoreTempRoots(root_mark);
    _ = try self.pushTempRoot(this);
    const arg1_root = if (args.len > 1) try self.pushTempRoot(args[1]) else 0;
    const index = try addressValueToU64(self, if (args.len > 0) args[0] else Value.undef(), owner.table.address, owner.table.address.maxTableElements(), "WebAssembly.Table index is out of range");
    // WebIDL converts optional `value` (treating `undefined` as omitted) before
    // running method bounds checks (#288, #289).
    const has_explicit = args.len > 1 and !self.tempRoot(arg1_root, args[1]).isUndefined();
    const raw_replacement = if (has_explicit)
        self.tempRoot(arg1_root, args[1])
    else
        try defaultWasmRefValue(self, owner.table.type);
    const replacement = try tableRefFromValue(self, owner.store, owner.table.owner_instance, owner.table.type, raw_replacement);
    owner.lockOwner();
    if (index >= owner.refs.len) {
        owner.unlockOwner();
        return self.throwError("RangeError", "WebAssembly.Table index is out of bounds");
    }
    owner.table.lockTable();
    owner.table.elems[@intCast(index)] = replacement.slot;
    owner.table.unlockTable();
    owner.refs[@intCast(index)].store(replacement.value.bits, .release);
    owner.unlockOwner();
    gc.barrierValueFrom(owner.wrapper, replacement.value);
    barrierWasmReferenceFrom(owner.wrapper, replacement.slot);
    return Value.undef();
}

fn tableGrow(ctx: *anyopaque, this: Value, args: []const Value) value.HostError!Value {
    const self = activeInterpreter(ctx);
    const owner = try tableFromThis(self, this, "WebAssembly.Table.prototype.grow requires a Table");
    const root_mark = self.gc_temp_roots.items.len;
    defer self.restoreTempRoots(root_mark);
    _ = try self.pushTempRoot(this);
    const arg1_root = if (args.len > 1) try self.pushTempRoot(args[1]) else 0;
    const delta = try addressValueToU64(self, if (args.len > 0) args[0] else Value.undef(), owner.table.address, owner.table.address.maxTableElements(), "WebAssembly.Table grow delta is out of range");
    const has_explicit_fill = args.len > 1 and !self.tempRoot(arg1_root, args[1]).isUndefined();
    const raw_fill = if (has_explicit_fill)
        self.tempRoot(arg1_root, args[1])
    else
        try defaultWasmRefValue(self, owner.table.type);
    const fill = try tableRefFromValue(self, owner.store, owner.table.owner_instance, owner.table.type, raw_fill);
    const fill_root = try self.pushTempRoot(fill.value);
    var fill_slot_buf = [1]exec.ValueSlot{fill.slot};
    var fill_roots: value.WasmExecutionRoots = .{ .stack = &fill_slot_buf };
    try self.pushWasmRoots(&fill_roots);
    defer self.popWasmRoots(&fill_roots);
    // Ensure rare wasm_table storage exists before committing growth so
    // replacing `refs` cannot fail after `tableGrowAddressed` commits (#224).
    _ = try owner.wrapper.wasmTableState(self.arena);
    const live_fill_val = self.tempRoot(fill_root, fill.value);
    const live_fill_slot = fill_slot_buf[0];

    // Release `owner.lockOwner()` BEFORE any GC allocation (`makeBigInt` /
    // `throwError`) so STW GC handshakes cannot deadlock (#283).
    var old_len: u64 = 0;
    var grow_failed = false;
    {
        owner.lockOwner();
        defer owner.unlockOwner();
        old_len = @intCast(owner.refs.len);
        if (delta != 0) {
            const limit = @min(owner.table.limits.max orelse owner.table.address.maxTableElements(), exec.MAX_HOST_TABLE_ELEMENTS);
            if (old_len >= limit or delta > limit - old_len) {
                grow_failed = true;
            } else {
                const new_len = old_len + delta;
                if (new_len > std.math.maxInt(usize)) {
                    grow_failed = true;
                } else {
                    const fresh = try allocateTableRefs(owner.store, @intCast(new_len), live_fill_val);
                    errdefer owner.store.gpa.free(fresh);
                    for (owner.refs, 0..) |*old, i| fresh[i].store(old.load(.acquire), .monotonic);
                    try owner.retired_refs.ensureUnusedCapacity(owner.store.gpa, 1);
                    if (exec.tableGrowAddressed(owner.table, delta, live_fill_slot) == null) {
                        owner.store.gpa.free(fresh);
                        grow_failed = true;
                    } else {
                        owner.retired_refs.appendAssumeCapacity(owner.refs);
                        owner.refs = fresh;
                        owner.wrapper.replaceWasmTableRefs(fresh);
                        gc.barrierValueFrom(owner.wrapper, live_fill_val);
                        barrierWasmReferenceFrom(owner.wrapper, live_fill_slot);
                    }
                }
            }
        }
    }
    if (grow_failed) return self.throwError("RangeError", "WebAssembly.Table could not grow");
    return addressValueFromU64(self, owner.table.address, old_len);
}

fn globalTypeFromDescriptor(self: *Interpreter, descriptor: *Object) value.HostError!types.ValType {
    const raw = try self.getProperty(Value.obj(descriptor), "value");
    const name = try self.toStringV(raw);
    inline for ([_]types.ValType{ .i32, .i64, .f32, .f64 }) |kind| {
        if (std.mem.eql(u8, name, kind.name())) return kind;
    }
    const store = try storeFor(self);
    if (store.wasm_features.reference_types or store.wasm_features.exception_handling or store.wasm_features.gc) {
        if (parseJsRefValType(store, name, false)) |ref_kind| {
            if (ref_kind != .funcref or store.wasm_features.reference_types) return ref_kind;
        }
    }
    return self.throwError("TypeError", "WebAssembly.Global descriptor has an unsupported value type");
}

fn coerceGlobalSlot(self: *Interpreter, inst: ?*exec.Instance, kind: types.ValType, input: Value) value.HostError!exec.ValueSlot {
    return coerceGlobalSlotWithModule(self, if (inst) |i| i.module else null, kind, input);
}

fn coerceGlobalSlotWithModule(self: *Interpreter, target_mod: ?*const types.Module, kind: types.ValType, input: Value) value.HostError!exec.ValueSlot {
    if (kind.refType()) |reference| {
        if (isFunctionReferenceTypeForModule(target_mod, kind))
            return (try tableRefFromValueWithModule(self, try storeFor(self), target_mod, kind, input)).slot;
        if (reference.heap == .exn or reference.heap == .noexn)
            return jsToWasmExceptionReference(self, kind, input);
        if (reference.heap == .extern_ or reference.heap == .noextern)
            return jsToWasmExternReference(self, kind, input);
        return jsToWasmGcReferenceWithModule(self, target_mod, kind, input);
    }
    return switch (kind) {
        .v128 => self.throwError("TypeError", "v128 value cannot cross the JavaScript Global boundary"),
        .i32, .i64, .f32, .f64 => .{ .numeric = try coerceGlobalBits(self, kind, input) },
        else => self.throwError("TypeError", "reference value cannot cross the JavaScript Global boundary"),
    };
}

/// WebAssembly JS API `ToBigInt64` (2's-complement wrap modulo 2^64) computed
/// directly from the BigInt representation without consulting mutable
/// `globalThis.BigInt.asIntN`.
fn bigIntToU64Bits(obj: *const value.Object) u64 {
    if (obj.bigIntText()) |text| {
        const neg = text.len > 0 and text[0] == '-';
        const digits = if (neg) text[1..] else text;
        var acc: u64 = 0;
        for (digits) |ch| {
            if (ch >= '0' and ch <= '9') acc = acc *% 10 +% @as(u64, ch - '0');
        }
        return if (neg) 0 -% acc else acc;
    }
    return @truncate(@as(u128, @bitCast(obj.bigIntValue())));
}

fn coerceGlobalBits(self: *Interpreter, kind: types.ValType, input: Value) value.HostError!u64 {
    return switch (kind) {
        .i32 => @as(u64, @as(u32, @bitCast(Value.num(try self.toNumberV(input)).toInt32()))),
        .i64 => blk: {
            const bigint = try self.toBigIntValue(input);
            break :blk bigIntToU64Bits(bigint.asObj());
        },
        .f32 => @as(u64, @as(u32, @bitCast(@as(f32, @floatCast(try self.toNumberV(input)))))),
        .f64 => @bitCast(try self.toNumberV(input)),
        .funcref, .exnref, .externref, .v128 => unreachable,
        else => unreachable,
    };
}

fn wasmBitsToJs(self: *Interpreter, kind: types.ValType, bits: u64) value.HostError!Value {
    return switch (kind) {
        .i32 => Value.num(@floatFromInt(@as(i32, @bitCast(@as(u32, @truncate(bits)))))),
        .i64 => try self.makeBigInt(@as(i64, @bitCast(bits))),
        .f32 => Value.num(@as(f32, @bitCast(@as(u32, @truncate(bits))))),
        .f64 => Value.num(@bitCast(bits)),
        .funcref, .exnref, .externref, .v128 => self.throwError("TypeError", "value type cannot cross this numeric function boundary"),
        else => self.throwError("TypeError", "GC reference value cannot cross this numeric function boundary"),
    };
}

fn functionInstance(func: *exec.FuncInst, fallback: ?*exec.Instance) ?*exec.Instance {
    return switch (func.*) {
        .defined => |defined| defined.inst,
        .imported => |imported| imported.owner_instance orelse fallback,
    };
}

fn isFunctionReferenceType(inst: ?*exec.Instance, kind: types.ValType) bool {
    return isFunctionReferenceTypeForModule(if (inst) |i| i.module else null, kind);
}

fn isFunctionReferenceTypeForModule(target_mod: ?*const types.Module, kind: types.ValType) bool {
    const reference = kind.refType() orelse return false;
    if (reference.heap == .func or reference.heap == .nofunc) return true;
    const type_index = reference.heap.concreteIndex() orelse return false;
    return target_mod != null and target_mod.?.funcTypeAt(type_index) != null;
}

fn wasmFunctionReferenceToJs(self: *Interpreter, slot: exec.ValueSlot, fallback: ?*exec.Instance) value.HostError!Value {
    const raw = switch (slot) {
        .funcref => |function| function orelse return Value.nul(),
        else => return self.throwError("TypeError", "value is not a WebAssembly function reference"),
    };
    const func: *exec.FuncInst = @ptrCast(@alignCast(raw));
    const inst = functionInstance(func, fallback) orelse
        return self.throwError("TypeError", "WebAssembly function reference has no owning instance");
    const host = inst.function_host orelse
        return self.throwError("TypeError", "WebAssembly function reference is unavailable");
    return host.resolve(host.ctx, func);
}

fn wasmExceptionReferenceToJs(self: *Interpreter, slot: exec.ValueSlot, fallback: ?*exec.Instance) value.HostError!Value {
    const exception = switch (slot) {
        .exnref => |reference| reference orelse return Value.nul(),
        else => return self.throwError("TypeError", "value is not a WebAssembly exception reference"),
    };
    if (exception.is_js_exception) return exception.js_exception;
    if (exception.wrapper.load(.acquire)) |wrapper| return Value.obj(wrapper);
    const exception_proto: *Object = blk: {
        if (fallback) |inst| {
            if (inst.root_hooks) |hooks| {
                if (hooks.uncaught_ctx) |uctx| {
                    const descriptor: *InstanceDescriptor = @ptrCast(@alignCast(uctx));
                    break :blk descriptor.exception_proto;
                }
            }
        }
        if (self.env.get("WebAssembly")) |wasm_ns| if (languageObject(wasm_ns)) |ns_obj| {
            if (ns_obj.getOwn("Exception")) |exc_ctor| if (languageObject(exc_ctor)) |ctor_obj| {
                if (ctor_obj.getOwn("prototype")) |proto_val| if (languageObject(proto_val)) |proto_obj| {
                    break :blk proto_obj;
                };
            };
        };
        return self.throwError("TypeError", "WebAssembly exception reference is unavailable");
    };
    const root_mark = self.gc_temp_roots.items.len;
    defer self.restoreTempRoots(root_mark);
    const proto_root = try self.pushTempRoot(Value.obj(exception_proto));
    const candidate = try gc.allocObj(self.arena);
    candidate.* = .{ .proto = self.tempRoot(proto_root, Value.obj(exception_proto)).asObj() };
    const cand_root = try self.pushTempRoot(Value.obj(candidate));
    const live_cand = self.tempRoot(cand_root, Value.obj(candidate)).asObj();
    try live_cand.publishWasmException(self.arena, exception);
    const wrapper = if (exception.wrapper.cmpxchgStrong(null, live_cand, .acq_rel, .acquire)) |existing|
        existing orelse live_cand
    else
        live_cand;
    return Value.obj(wrapper);
}

fn wasmGcReferenceToJs(self: *Interpreter, slot: exec.ValueSlot) value.HostError!Value {
    return switch (slot) {
        .i31ref => |bits| Value.num(@floatFromInt(@as(i32, @bitCast(bits << 1)) >> 1)),
        .hostref => |host| host,
        .externalized_gcref => |reference| wasmGcReferenceToJs(self, .{ .gcref = reference }),
        .externalized_i31 => |bits| wasmGcReferenceToJs(self, .{ .i31ref = bits }),
        .gcref => |reference| if (reference) |root| blk: {
            if (exec.existingGcWrapper(slot)) |existing| break :blk Value.obj(existing);
            const root_mark = self.gc_temp_roots.items.len;
            defer self.restoreTempRoots(root_mark);
            const wrapper = try gc.allocObj(self.arena);
            wrapper.* = .{};
            wrapper.setExtensible(false);
            const wrapper_root = try self.pushTempRoot(Value.obj(wrapper));
            const pre_wrapper = self.tempRoot(wrapper_root, Value.obj(wrapper)).asObj();
            switch (try exec.retainGcWrapper(slot, pre_wrapper)) {
                .existing => |existing| break :blk Value.obj(existing),
                .retained => |handle| {
                    try pre_wrapper.publishWasmGcReference(self.arena, root, @ptrCast(handle), exec.releaseGcWrapper);
                    break :blk self.tempRoot(wrapper_root, Value.obj(wrapper));
                },
            }
        } else Value.nul(),
        else => self.throwError("TypeError", "value is not a WebAssembly GC reference"),
    };
}

fn jsToWasmExternReference(self: *Interpreter, kind: types.ValType, input: Value) value.HostError!exec.ValueSlot {
    const target = kind.refType() orelse types.RefType{ .nullable = true, .heap = .extern_ };
    if (input.isNull()) {
        if (!target.nullable)
            return self.throwError("TypeError", "null does not match a non-nullable WebAssembly reference");
        return .{ .externref = Value.nul() };
    }
    if (target.heap == .noextern)
        return self.throwError("TypeError", "JavaScript value does not match noexternref");
    if (languageObject(input)) |object| if (object.wasmGcReference()) |state| if (state.reference) |reference|
        return .{ .externalized_gcref = reference };
    return .{ .externref = input };
}

fn wasmExternReferenceToJs(self: *Interpreter, slot: exec.ValueSlot) value.HostError!Value {
    return switch (slot) {
        .externref, .hostref => |host| host,
        .externalized_gcref, .externalized_i31 => wasmGcReferenceToJs(self, slot),
        else => self.throwError("TypeError", "value is not a WebAssembly external reference"),
    };
}

fn wasmSlotToJs(self: *Interpreter, kind: types.ValType, slot: exec.ValueSlot, fallback: ?*exec.Instance) value.HostError!Value {
    if (kind.refType()) |reference| {
        if (isFunctionReferenceType(fallback, kind)) return wasmFunctionReferenceToJs(self, slot, fallback);
        if (reference.heap == .exn or reference.heap == .noexn)
            return wasmExceptionReferenceToJs(self, slot, fallback);
        if (reference.heap == .extern_ or reference.heap == .noextern)
            return wasmExternReferenceToJs(self, slot);
        return wasmGcReferenceToJs(self, slot);
    }
    return switch (kind) {
        .i32, .i64, .f32, .f64 => wasmBitsToJs(self, kind, slot.numericBits()),
        .v128 => self.throwError("TypeError", "v128 value cannot cross the JavaScript function boundary"),
        else => self.throwError("TypeError", "reference value cannot cross the JavaScript function boundary"),
    };
}

fn jsToWasmExceptionReference(self: *Interpreter, kind: types.ValType, input: Value) value.HostError!exec.ValueSlot {
    const target = kind.refType().?;
    if (input.isNull()) {
        if (!target.nullable) return self.throwError("TypeError", "null does not match a non-nullable WebAssembly reference");
        return .{ .exnref = null };
    }
    if (target.heap == .noexn)
        return self.throwError("TypeError", "JavaScript value does not match nullexnref");
    const object = languageObject(input) orelse
        return self.throwError("TypeError", "JavaScript value is not a WebAssembly.Exception");
    const state = object.wasmException() orelse
        return self.throwError("TypeError", "JavaScript value is not a WebAssembly.Exception");
    return .{ .exnref = state.exception orelse
        return self.throwError("TypeError", "WebAssembly.Exception is unavailable") };
}

fn jsToWasmGcReference(self: *Interpreter, inst: ?*exec.Instance, kind: types.ValType, input: Value) value.HostError!exec.ValueSlot {
    return jsToWasmGcReferenceWithModule(self, if (inst) |i| i.module else null, kind, input);
}

fn jsToWasmGcReferenceWithModule(self: *Interpreter, target_mod: ?*const types.Module, kind: types.ValType, input: Value) value.HostError!exec.ValueSlot {
    const target = kind.refType() orelse return self.throwError("TypeError", "value type is not a WebAssembly reference");
    if (input.isNull()) {
        if (!target.nullable) return self.throwError("TypeError", "null does not match a non-nullable WebAssembly reference");
        return .{ .gcref = null };
    }
    if (input.isNumber()) {
        const number = input.asNum();
        // Exclude -0.0: it cannot round-trip through signed 31-bit i31ref.
        if (std.math.isFinite(number) and @trunc(number) == number and !(number == 0 and std.math.signbit(number)) and number >= -1073741824 and number <= 1073741823) {
            const signed: i32 = @intFromFloat(number);
            const slot: exec.ValueSlot = .{ .i31ref = @as(u32, @bitCast(signed)) & 0x7fff_ffff };
            if (exec.gcReferenceSlotMatchesModule(target_mod, slot, kind)) return slot;
        }
    }
    if (languageObject(input)) |object| if (object.wasmGcReference()) |state| if (state.reference) |reference| {
        const slot: exec.ValueSlot = .{ .gcref = reference };
        if (exec.gcReferenceSlotMatchesModule(target_mod, slot, kind)) return slot;
    };
    if (target.heap == .any) return .{ .hostref = input };
    return self.throwError("TypeError", "JavaScript value does not match the WebAssembly GC reference type");
}

fn jsToWasmSlot(self: *Interpreter, store: *context.Context, inst: ?*exec.Instance, kind: types.ValType, input: Value) value.HostError!exec.ValueSlot {
    if (kind.refType()) |reference| {
        if (isFunctionReferenceType(inst, kind)) return (try tableRefFromValue(self, store, inst, kind, input)).slot;
        if (reference.heap == .exn or reference.heap == .noexn)
            return jsToWasmExceptionReference(self, kind, input);
        if (reference.heap == .extern_ or reference.heap == .noextern)
            return jsToWasmExternReference(self, kind, input);
        return jsToWasmGcReference(self, inst, kind, input);
    }
    return switch (kind) {
        .i32, .i64, .f32, .f64 => .{ .numeric = try coerceGlobalBits(self, kind, input) },
        .v128 => return self.throwError("TypeError", "v128 value cannot cross the JavaScript function boundary"),
        else => return self.throwError("TypeError", "reference value cannot cross the JavaScript function boundary"),
    };
}

fn findInstanceFunctionIndex(inst: *const exec.Instance, func: *const exec.FuncInst) ?u32 {
    if (func.* == .defined and func.defined.inst == inst) {
        const index = inst.module.imported_funcs + func.defined.idx;
        if (index < inst.funcs.len and inst.funcs[index] == func) return index;
    }
    for (inst.funcs, 0..) |candidate, index| {
        if (candidate == func) return @intCast(index);
    }
    return null;
}

fn resolveFunctionReference(raw: *anyopaque, func: *exec.FuncInst) value.HostError!Value {
    const host: *FunctionHostContext = @ptrCast(@alignCast(raw));
    const self: *Interpreter = @ptrCast(@alignCast(active_wasm_interp orelse return error.OutOfMemory));
    if (findInstanceFunctionIndex(host.inst, func)) |index| {
        return functionValueFor(
            self,
            host.descriptor,
            host.store,
            host.instance_object,
            host.inst,
            host.cache,
            index,
            "wasm-function",
        );
    }
    return self.throwError("TypeError", "WebAssembly function reference is unavailable");
}

fn importCallError(err: value.HostError) exec.ImportCallError {
    return if (err == error.OutOfMemory) error.OutOfMemory else error.Host;
}

fn signatureHasV128(ft: types.FuncType) bool {
    for (ft.params) |p| if (p == .v128) return true;
    for (ft.results) |r| if (r == .v128) return true;
    return false;
}

fn jsImportCall(raw: *anyopaque, args: []const u64, results: []u64, _: *types.Diagnostic) exec.ImportCallError!void {
    const bridge: *JsImportBridge = @ptrCast(@alignCast(raw));
    const self: *Interpreter = @ptrCast(@alignCast(active_wasm_interp orelse return error.Host));
    if (signatureHasV128(bridge.function_type)) {
        _ = self.throwError("TypeError", "v128 value cannot cross the JavaScript function boundary") catch {};
        return error.Host;
    }
    var arg_buf: Interpreter.RootedArgBuffer = .{};
    defer arg_buf.deinit(self);
    const js_args = arg_buf.prepare(self, args.len) catch |err| return importCallError(err);
    for (args, bridge.function_type.params, 0..) |bits, kind, i| {
        js_args[i] = wasmBitsToJs(self, kind, bits) catch |err| return importCallError(err);
    }
    const root_mark = self.gc_temp_roots.items.len;
    defer self.restoreTempRoots(root_mark);
    const result = self.callValueWithThis(bridge.callable, arg_buf.slice(), Value.undef()) catch |err| return importCallError(err);
    if (bridge.function_type.results.len == 1) {
        results[0] = coerceGlobalBits(self, bridge.function_type.results[0], result) catch |err| return importCallError(err);
    } else if (bridge.function_type.results.len > 1) {
        const result_root = self.pushTempRoot(result) catch |err| return importCallError(err);
        var values_buf: Interpreter.RootedArgBuffer = .{};
        defer values_buf.deinit(self);
        self.spreadInto(&values_buf, self.tempRoot(result_root, result)) catch |err| return importCallError(err);
        const values = values_buf.slice();
        if (values.len != bridge.function_type.results.len) {
            _ = self.throwError("TypeError", "WebAssembly multi-value import returned the wrong number of values") catch {};
            return error.Host;
        }
        for (bridge.function_type.results, 0..) |kind, i| {
            results[i] = coerceGlobalBits(self, kind, values_buf.slice()[i]) catch |err| return importCallError(err);
        }
    }
}

fn jsImportCallSlots(raw: *anyopaque, args: []const exec.ValueSlot, results: []exec.ValueSlot, _: *types.Diagnostic) exec.ImportCallError!void {
    const bridge: *JsImportBridge = @ptrCast(@alignCast(raw));
    const self: *Interpreter = @ptrCast(@alignCast(active_wasm_interp orelse return error.Host));
    if (signatureHasV128(bridge.function_type)) {
        _ = self.throwError("TypeError", "v128 value cannot cross the JavaScript function boundary") catch {};
        return error.Host;
    }
    var arg_buf: Interpreter.RootedArgBuffer = .{};
    defer arg_buf.deinit(self);
    const js_args = arg_buf.prepare(self, args.len) catch |err| return importCallError(err);
    for (args, bridge.function_type.params, 0..) |slot, kind, i| {
        js_args[i] = wasmSlotToJs(self, kind, slot, bridge.inst) catch |err| return importCallError(err);
    }
    const root_mark = self.gc_temp_roots.items.len;
    defer self.restoreTempRoots(root_mark);

    const result = self.callValueWithThis(bridge.callable, arg_buf.slice(), Value.undef()) catch |err| return importCallError(err);
    if (bridge.function_type.results.len == 0) return;
    if (bridge.function_type.results.len == 1) {
        results[0] = jsToWasmSlot(self, bridge.store, bridge.inst, bridge.function_type.results[0], result) catch |err| return importCallError(err);
        return;
    }

    const result_root = self.pushTempRoot(result) catch |err| return importCallError(err);
    var values_buf: Interpreter.RootedArgBuffer = .{};
    defer values_buf.deinit(self);
    self.spreadInto(&values_buf, self.tempRoot(result_root, result)) catch |err| return importCallError(err);
    const values = values_buf.slice();
    if (values.len != bridge.function_type.results.len) {
        _ = self.throwError("TypeError", "WebAssembly multi-value import returned the wrong number of values") catch {};
        return error.Host;
    }
    var result_roots: value.WasmExecutionRoots = .{
        .stack = results[0..0],
        .locals = &.{},
        .exceptions = &.{},
    };
    self.pushWasmRoots(&result_roots) catch return error.OutOfMemory;
    defer self.popWasmRoots(&result_roots);
    for (bridge.function_type.results, 0..) |kind, i| {
        results[i] = jsToWasmSlot(self, bridge.store, bridge.inst, kind, values_buf.slice()[i]) catch |err| return importCallError(err);
        result_roots.stack = results[0 .. i + 1];
    }
}

fn takeJsImportException(raw: *anyopaque) ?exec.HostException {
    const bridge: *JsImportBridge = @ptrCast(@alignCast(raw));
    const self: *Interpreter = @ptrCast(@alignCast(active_wasm_interp orelse return null));
    const thrown = self.exception;
    if (languageObject(thrown)) |object| {
        if (object.isWasmUncatchableException()) return null;
        if (object.wasmException()) |state|
            if (state.exception) |exception| return .{ .wasm = exception };
    }
    return .{ .js = .{ .tag = bridge.js_tag, .value = thrown } };
}

fn clearJsImportException(raw: *anyopaque) void {
    _ = raw;
    const self: *Interpreter = @ptrCast(@alignCast(active_wasm_interp orelse return));
    self.exception = Value.undef();
}

fn wasmExportCall(ctx: *anyopaque, _: Value, args: []const Value) value.HostError!Value {
    const self = activeInterpreter(ctx);
    const function_state = self.active_native.?.wasmFunction() orelse return self.throwError("TypeError", "WebAssembly function is unavailable");
    const owner: *FunctionOwner = @ptrCast(@alignCast(function_state.func orelse return self.throwError("TypeError", "WebAssembly function is unavailable")));
    // Eagerly reject v128 signatures before coercing any JS arguments (#286).
    if (signatureHasV128(owner.function_type)) {
        return self.throwError("TypeError", "v128 value cannot cross the JavaScript function boundary");
    }
    const inline_slot_cap = 8;
    var stack_args: [inline_slot_cap]exec.ValueSlot = undefined;
    var stack_results: [inline_slot_cap]exec.ValueSlot = undefined;
    const param_count = owner.function_type.params.len;
    const result_count = owner.function_type.results.len;
    const slot_args: []exec.ValueSlot = if (param_count <= inline_slot_cap)
        stack_args[0..param_count]
    else
        try owner.store.gpa.alloc(exec.ValueSlot, param_count);
    defer if (param_count > inline_slot_cap) owner.store.gpa.free(slot_args);
    const slot_results: []exec.ValueSlot = if (result_count <= inline_slot_cap)
        stack_results[0..result_count]
    else
        try owner.store.gpa.alloc(exec.ValueSlot, result_count);
    defer if (result_count > inline_slot_cap) owner.store.gpa.free(slot_results);
    var slot_roots: value.WasmExecutionRoots = .{
        .stack = slot_args[0..0],
        .locals = &.{},
        .exceptions = &.{},
    };
    try self.pushWasmRoots(&slot_roots);
    defer self.popWasmRoots(&slot_roots);
    {
        const args_root_mark = self.gc_temp_roots.items.len;
        defer self.restoreTempRoots(args_root_mark);
        const rooted_count = @min(args.len, param_count);
        const args_mark = try self.pushTempRootSlice(args[0..rooted_count]);
        for (owner.function_type.params, 0..) |kind, i| {
            const arg_val = if (i < rooted_count) self.tempRoot(args_mark + i, args[i]) else Value.undef();
            slot_args[i] = try jsToWasmSlot(self, owner.store, owner.inst, kind, arg_val);
            slot_roots.stack = slot_args[0 .. i + 1];
        }
    }

    var diag: types.Diagnostic = .{};
    const previous = active_wasm_interp;
    active_wasm_interp = @ptrCast(self);
    defer active_wasm_interp = previous;
    self.recordExecutionTier(.wasm_dispatches);
    exec.callFuncInstSlots(owner.func, slot_args, slot_results, &diag) catch |err| switch (err) {
        error.Trap => return throwWasmTrap(self, diag.message(), owner.runtime_error_proto),
        error.Exception => return error.Throw,
        error.Host => return error.Throw,
        error.OutOfMemory => return error.OutOfMemory,
    };
    slot_roots.stack = slot_results;
    if (slot_results.len == 0) return Value.undef();
    if (slot_results.len == 1)
        return wasmSlotToJs(self, owner.function_type.results[0], slot_results[0], owner.inst);
    const root_mark = self.gc_temp_roots.items.len;
    defer self.restoreTempRoots(root_mark);
    const result_val = try self.newArray();
    const result_root = try self.pushTempRoot(result_val);
    for (owner.function_type.results, 0..) |kind, i| {
        const item = try wasmSlotToJs(self, kind, slot_results[i], owner.inst);
        const item_root = try self.pushTempRoot(item);
        const live_result = self.tempRoot(result_root, result_val).asObj();
        const live_item = self.tempRoot(item_root, item);
        try live_result.appendElement(self.arena, live_item);
        gc.barrierValueFrom(live_result, live_item);
        self.restoreTempRoots(item_root);
    }
    return self.tempRoot(result_root, result_val);
}

fn rawSlotString(self: *Interpreter, kind: types.ValType, slot: exec.ValueSlot) value.HostError!Value {
    const normalized: u128 = switch (kind) {
        .i32, .f32 => @as(u32, @truncate(slot.numericBits())),
        .i64, .f64 => slot.numericBits(),
        .v128 => slot.vectorBits(),
        .funcref, .exnref, .externref => return self.throwError("TypeError", "reference value has no raw bit encoding"),
        else => return self.throwError("TypeError", "reference value has no raw bit encoding"),
    };
    return Value.strOwned(self.arena, try std.fmt.allocPrint(self.arena, "{d}", .{normalized}));
}

fn rawSlotFromString(self: *Interpreter, kind: types.ValType, text: []const u8) value.HostError!exec.ValueSlot {
    return switch (kind) {
        .i32, .i64, .f32, .f64 => .{ .numeric = std.fmt.parseInt(u64, text, 10) catch
            return self.throwError("TypeError", "raw WebAssembly arguments must be unsigned decimal bits") },
        .v128 => .{ .vector = std.fmt.parseInt(u128, text, 10) catch
            return self.throwError("TypeError", "raw WebAssembly arguments must be unsigned decimal bits") },
        .funcref, .exnref, .externref => self.throwError("TypeError", "reference value has no raw bit encoding"),
        else => self.throwError("TypeError", "reference value has no raw bit encoding"),
    };
}

/// Test/conformance-only escape hatch installed by `Context.TestingOptions`.
/// The first argument is a WebAssembly exported function or Global; remaining
/// function arguments are unsigned decimal strings containing raw value
/// bits. Returning a decimal string avoids every JS floating-point conversion.
fn wasmSpecInvokeBits(ctx: *anyopaque, _: Value, args: []const Value) value.HostError!Value {
    const self = activeInterpreter(ctx);
    if (args.len == 0) return self.throwError("TypeError", "raw WebAssembly target is required");
    const target = languageObject(args[0]) orelse return self.throwError("TypeError", "raw WebAssembly target is invalid");

    if (target.wasmFunction()) |function_state| {
        const owner: *FunctionOwner = @ptrCast(@alignCast(function_state.func orelse return self.throwError("TypeError", "WebAssembly function is unavailable")));
        if (args.len - 1 != owner.function_type.params.len)
            return self.throwError("TypeError", "raw WebAssembly argument count mismatch");
        const raw_args = try owner.store.gpa.alloc(exec.ValueSlot, owner.function_type.params.len);
        defer owner.store.gpa.free(raw_args);
        const raw_results = try owner.store.gpa.alloc(exec.ValueSlot, owner.function_type.results.len);
        defer owner.store.gpa.free(raw_results);
        for (args[1..], 0..) |argument, i| {
            const text = try self.toStringV(argument);
            raw_args[i] = try rawSlotFromString(self, owner.function_type.params[i], text);
        }

        var diag: types.Diagnostic = .{};
        const previous = active_wasm_interp;
        active_wasm_interp = @ptrCast(self);
        defer active_wasm_interp = previous;
        self.recordExecutionTier(.wasm_dispatches);
        exec.callFuncInstSlots(owner.func, raw_args, raw_results, &diag) catch |err| switch (err) {
            error.Trap => return throwWasmTrap(self, diag.message(), owner.runtime_error_proto),
            error.Exception => return error.Throw,
            error.Host => return error.Throw,
            error.OutOfMemory => return error.OutOfMemory,
        };
        if (raw_results.len == 0) return Value.undef();
        if (raw_results.len == 1)
            return rawSlotString(self, owner.function_type.results[0], raw_results[0]);
        const root_mark = self.gc_temp_roots.items.len;
        defer self.restoreTempRoots(root_mark);
        const result = try self.newArray();
        const result_root = try self.pushTempRoot(result);
        for (owner.function_type.results, raw_results) |kind, slot| {
            const elem = try rawSlotString(self, kind, slot);
            const live_result = self.tempRoot(result_root, result).asObj();
            try live_result.appendElement(self.arena, elem);
            gc.barrierValueFrom(live_result, elem);
        }
        return self.tempRoot(result_root, result);
    }

    if (target.wasmGlobal()) |global_state| {
        if (args.len != 1) return self.throwError("TypeError", "raw WebAssembly Global takes no arguments");
        const owner: *GlobalOwner = @ptrCast(@alignCast(global_state.glob orelse return self.throwError("TypeError", "WebAssembly global is unavailable")));
        return rawSlotString(self, owner.glob.type.val, owner.glob.loadValue());
    }
    return self.throwError("TypeError", "raw WebAssembly target must be an exported function or Global");
}

fn globalValue(self: *Interpreter, glob: *exec.GlobalInst) value.HostError!Value {
    const slot = glob.loadValue();
    if (glob.type.val.refType() != null) {
        const previous = active_wasm_interp;
        active_wasm_interp = @ptrCast(self);
        defer active_wasm_interp = previous;
        return wasmSlotToJs(self, glob.type.val, slot, glob.owner_instance);
    }
    return switch (glob.type.val) {
        .i32 => Value.num(@floatFromInt(@as(i32, @bitCast(@as(u32, @truncate(slot.numericBits())))))),
        .i64 => try self.makeBigInt(@as(i64, @bitCast(slot.numericBits()))),
        .f32 => Value.num(@as(f32, @bitCast(@as(u32, @truncate(slot.numericBits()))))),
        .f64 => Value.num(@bitCast(slot.numericBits())),
        .v128 => self.throwError("TypeError", "v128 value cannot cross the JavaScript Global boundary"),
        else => self.throwError("TypeError", "reference value cannot cross the JavaScript Global boundary"),
    };
}

fn globalFromThis(self: *Interpreter, this: Value, operation: []const u8) value.HostError!*GlobalOwner {
    const object = languageObject(this) orelse return self.throwError("TypeError", operation);
    const state = object.wasmGlobal() orelse return self.throwError("TypeError", operation);
    return @ptrCast(@alignCast(state.glob orelse return self.throwError("TypeError", operation)));
}

fn globalConstructor(ctx: *anyopaque, _: Value, args: []const Value) value.HostError!Value {
    const self = activeInterpreter(ctx);
    const native: *GlobalDescriptor = @ptrCast(@alignCast(self.active_native.?.private_data.?));
    if (self.new_target.isUndefined()) return self.throwError("TypeError", "WebAssembly.Global must be called with new");
    const descriptor = try requireDescriptor(self, args, "WebAssembly.Global requires a descriptor object");
    const root_mark = self.gc_temp_roots.items.len;
    defer self.restoreTempRoots(root_mark);
    const desc_root = try self.pushTempRoot(Value.obj(descriptor));
    const arg1_root = if (args.len > 1) try self.pushTempRoot(args[1]) else 0;
    // WebIDL GlobalDescriptor members read in lexicographical order:
    // mutable, value.
    const mutable = (try self.getProperty(self.tempRoot(desc_root, Value.obj(descriptor)), "mutable")).toBoolean();
    const kind = try globalTypeFromDescriptor(self, self.tempRoot(desc_root, Value.obj(descriptor)).asObj());
    const has_explicit = args.len > 1 and !self.tempRoot(arg1_root, args[1]).isUndefined();
    const initial = if (has_explicit) self.tempRoot(arg1_root, args[1]) else if (kind.refType() != null)
        try defaultWasmRefValue(self, kind)
    else switch (kind) {
        .i64 => try self.makeBigInt(0),
        else => Value.num(0),
    };
    const init_root = try self.pushTempRoot(initial);
    const proto = try constructedPrototype(self, native.proto);
    const proto_root = try self.pushTempRoot(Value.obj(proto));
    const store = try storeFor(self);
    var slot_buf = [1]exec.ValueSlot{try coerceGlobalSlot(self, null, kind, self.tempRoot(init_root, initial))};
    var exec_roots: value.WasmExecutionRoots = .{ .stack = &slot_buf };
    try self.pushWasmRoots(&exec_roots);
    defer self.popWasmRoots(&exec_roots);

    const object = try gc.allocObj(self.arena);
    object.* = .{ .proto = self.tempRoot(proto_root, Value.obj(proto)).asObj() };
    const obj_root = try self.pushTempRoot(Value.obj(object));
    const glob = try exec.createGlobalSlot(store.gpa, .{ .val = kind, .mutable = mutable }, slot_buf[0]);
    errdefer exec.destroyGlobal(store.gpa, glob);
    const owner = try store.gpa.create(GlobalOwner);
    errdefer store.gpa.destroy(owner);
    const pre_object = self.tempRoot(obj_root, Value.obj(object)).asObj();
    const state = try pre_object.wasmGlobalState(self.arena);
    const live_object = self.tempRoot(obj_root, Value.obj(object)).asObj();
    owner.* = .{ .store = store, .glob = glob, .wrapper = live_object };
    owner.gc_state = .{
        .context = @ptrCast(owner),
        .trace = traceGlobalOwnerGcRoots,
        .verify = traceGlobalOwnerGcRoots,
        .relocate = relocateGlobalOwnerGcRoots,
    };
    try store.appendWasmOwned(.{ .global = @ptrCast(owner) });
    state.glob = @ptrCast(owner);
    state.ref = &glob.ref_root;
    state.gc_state = &owner.gc_state;
    glob.barrier_ctx = @ptrCast(live_object);
    glob.barrier = barrierGlobalReference;
    gc.barrierValueFrom(live_object, .{ .bits = glob.ref_root.load(.acquire) });
    barrierWasmReferenceFrom(live_object, slot_buf[0]);
    return Value.obj(live_object);
}

fn globalValueGetter(ctx: *anyopaque, this: Value, _: []const Value) value.HostError!Value {
    const self = activeInterpreter(ctx);
    return globalValue(self, (try globalFromThis(self, this, "WebAssembly.Global.prototype.value getter requires a Global")).glob);
}

fn globalValueSetter(ctx: *anyopaque, this: Value, args: []const Value) value.HostError!Value {
    const self = activeInterpreter(ctx);
    const owner = try globalFromThis(self, this, "WebAssembly.Global.prototype.value setter requires a Global");
    if (args.len == 0) return self.throwError("TypeError", "WebAssembly.Global.prototype.value setter requires a value");
    if (!owner.glob.type.mutable) return self.throwError("TypeError", "WebAssembly.Global is immutable");
    exec.setGlobalValue(owner.glob, try coerceGlobalSlot(self, owner.glob.owner_instance, owner.glob.type.val, args[0]));
    return Value.undef();
}

fn globalValueOf(ctx: *anyopaque, this: Value, _: []const Value) value.HostError!Value {
    const self = activeInterpreter(ctx);
    return globalValue(self, (try globalFromThis(self, this, "WebAssembly.Global.prototype.valueOf requires a Global")).glob);
}

fn tagValueType(self: *Interpreter, input: Value) value.HostError!types.ValType {
    const name = try self.toStringV(input);
    inline for ([_]types.ValType{ .i32, .i64, .f32, .f64 }) |kind|
        if (std.mem.eql(u8, name, kind.name())) return kind;
    const store = try storeFor(self);
    if (store.wasm_features.fixed_width_simd and std.mem.eql(u8, name, "v128")) return .v128;
    if (store.wasm_features.reference_types or store.wasm_features.exception_handling or store.wasm_features.gc) {
        if (parseJsRefValType(store, name, false)) |ref_kind| {
            if (ref_kind != .funcref or store.wasm_features.reference_types) return ref_kind;
        }
    }
    return self.throwError("TypeError", "WebAssembly.Tag descriptor has an unsupported parameter type");
}

fn sequenceValues(self: *Interpreter, input: Value) value.HostError![]const Value {
    const iterator_record = try self.getIteratorRecord(input);
    const root_mark = self.gc_temp_roots.items.len;
    defer self.restoreTempRoots(root_mark);
    const iter_root = try self.pushTempRoot(iterator_record.iterator);
    const next_root = try self.pushTempRoot(iterator_record.next_method);
    var done = false;
    errdefer if (!done) self.iteratorCloseKeepingThrow(self.tempRoot(iter_root, iterator_record.iterator));
    var values: std.ArrayListUnmanaged(Value) = .empty;
    var val_roots: std.ArrayListUnmanaged(usize) = .empty;
    while (true) {
        const result = try self.callValueWithThis(
            self.tempRoot(next_root, iterator_record.next_method),
            &.{},
            self.tempRoot(iter_root, iterator_record.iterator),
        );
        const object = languageObject(result) orelse return self.throwError("TypeError", "WebAssembly sequence iterator result is not an object");
        const res_root = try self.pushTempRoot(Value.obj(object));
        if ((try self.getProperty(self.tempRoot(res_root, Value.obj(object)), "done")).toBoolean()) {
            done = true;
            for (values.items, 0..) |*slot, i| {
                slot.* = self.tempRoot(val_roots.items[i], slot.*);
            }
            return values.items;
        }
        const elem = try self.getProperty(self.tempRoot(res_root, Value.obj(object)), "value");
        const elem_root = try self.pushTempRoot(elem);
        try values.append(self.arena, elem);
        try val_roots.append(self.arena, elem_root);
    }
}

fn tagParameterTypes(self: *Interpreter, input: Value) value.HostError![]const types.ValType {
    const iterator_record = try self.getIteratorRecord(input);
    const root_mark = self.gc_temp_roots.items.len;
    defer self.restoreTempRoots(root_mark);
    const iter_root = try self.pushTempRoot(iterator_record.iterator);
    const next_root = try self.pushTempRoot(iterator_record.next_method);
    var done = false;
    errdefer if (!done) self.iteratorCloseKeepingThrow(self.tempRoot(iter_root, iterator_record.iterator));
    var parameters: std.ArrayListUnmanaged(types.ValType) = .empty;
    while (true) {
        const result = try self.callValueWithThis(
            self.tempRoot(next_root, iterator_record.next_method),
            &.{},
            self.tempRoot(iter_root, iterator_record.iterator),
        );
        const object = languageObject(result) orelse return self.throwError("TypeError", "WebAssembly.Tag parameter iterator result is not an object");
        const res_root = try self.pushTempRoot(Value.obj(object));
        if ((try self.getProperty(self.tempRoot(res_root, Value.obj(object)), "done")).toBoolean()) {
            done = true;
            return parameters.items;
        }
        const entry = try self.getProperty(self.tempRoot(res_root, Value.obj(object)), "value");
        try parameters.append(self.arena, try tagValueType(self, entry));
    }
}

fn tagFromValue(self: *Interpreter, input: Value, store: ?*context.Context, what: []const u8) value.HostError!*exec.TagInst {
    const object = languageObject(input) orelse return self.throwError("TypeError", what);
    const state = object.wasmTag() orelse return self.throwError("TypeError", what);
    if (store) |expected| if (state.store) |raw_store|
        if (raw_store != @as(*anyopaque, @ptrCast(expected))) return self.throwError("TypeError", "WebAssembly.Tag belongs to another store");
    return @ptrCast(@alignCast(state.tag orelse return self.throwError("TypeError", what)));
}

fn tagConstructor(ctx: *anyopaque, _: Value, args: []const Value) value.HostError!Value {
    const self = activeInterpreter(ctx);
    const descriptor: *TagDescriptor = @ptrCast(@alignCast(self.active_native.?.private_data.?));
    if (self.new_target.isUndefined()) return self.throwError("TypeError", "WebAssembly.Tag must be called with new");
    const type_descriptor = try requireDescriptor(self, args, "WebAssembly.Tag requires a descriptor object");
    const raw_parameters = try self.getProperty(Value.obj(type_descriptor), "parameters");
    if (raw_parameters.isUndefined()) return self.throwError("TypeError", "WebAssembly.Tag descriptor requires parameters");
    const temporary = try tagParameterTypes(self, raw_parameters);
    const proto = try constructedPrototype(self, descriptor.proto);
    const root_mark = self.gc_temp_roots.items.len;
    defer self.restoreTempRoots(root_mark);
    const proto_root = try self.pushTempRoot(Value.obj(proto));

    const store = try storeFor(self);
    const params = try store.gpa.dupe(types.ValType, temporary);
    errdefer store.gpa.free(params);
    const tag = try exec.createTag(store.gpa, .{ .params = params, .results = &.{} });
    errdefer exec.destroyTag(store.gpa, tag);
    const owner = try store.gpa.create(TagOwner);
    errdefer store.gpa.destroy(owner);
    owner.* = .{ .store = store, .tag = tag, .params = params };
    const object = try gc.allocObj(self.arena);
    object.* = .{ .proto = self.tempRoot(proto_root, Value.obj(proto)).asObj() };
    const obj_root = try self.pushTempRoot(Value.obj(object));
    const pre_object = self.tempRoot(obj_root, Value.obj(object)).asObj();
    const state = try pre_object.wasmTagState(self.arena);
    try store.appendWasmOwned(.{ .tag = @ptrCast(owner) });
    state.tag = @ptrCast(tag);
    state.store = @ptrCast(store);
    return self.tempRoot(obj_root, Value.obj(object));
}

fn jsValTypeName(kind: types.ValType) ?[]const u8 {
    return switch (kind) {
        .i32 => "i32",
        .i64 => "i64",
        .f32 => "f32",
        .f64 => "f64",
        .v128 => "v128",
        .funcref => "funcref",
        .externref => "externref",
        .exnref => "exnref",
        .anyref => "anyref",
        .eqref => "eqref",
        .i31ref => "i31ref",
        .structref => "structref",
        .arrayref => "arrayref",
        .nullref => "nullref",
        .nofuncref => "nullfuncref",
        .noexternref => "nullexternref",
        .nullexnref => "nullexnref",
        else => null,
    };
}

fn tagType(ctx: *anyopaque, this: Value, _: []const Value) value.HostError!Value {
    const self = activeInterpreter(ctx);
    const tag = try tagFromValue(self, this, null, "WebAssembly.Tag.prototype.type requires a Tag");
    const root_mark = self.gc_temp_roots.items.len;
    defer self.restoreTempRoots(root_mark);
    const parameters = try self.newArray();
    const params_root = try self.pushTempRoot(parameters);
    for (tag.type.params) |kind| {
        const type_name = jsValTypeName(kind) orelse
            return self.throwError("TypeError", "WebAssembly.Tag parameter type cannot be represented in JavaScript");
        const name_val = try Value.strAlloc(self.arena, type_name);
        const live_params = self.tempRoot(params_root, parameters).asObj();
        try live_params.appendElement(self.arena, name_val);
        gc.barrierValueFrom(live_params, name_val);
    }
    const result = try self.newObject();
    const result_root = try self.pushTempRoot(result);
    try self.setProp(
        self.tempRoot(result_root, result).asObj(),
        "parameters",
        self.tempRoot(params_root, parameters),
    );
    return self.tempRoot(result_root, result);
}

fn jsTagGetter(ctx: *anyopaque, _: Value, _: []const Value) value.HostError!Value {
    const self = activeInterpreter(ctx);
    return Value.obj(@ptrCast(@alignCast(self.active_native.?.private_data.?)));
}

fn exceptionFromThis(self: *Interpreter, this: Value, what: []const u8) value.HostError!*value.WasmException {
    const object = languageObject(this) orelse return self.throwError("TypeError", what);
    const state = object.wasmException() orelse return self.throwError("TypeError", what);
    return state.exception orelse return self.throwError("TypeError", what);
}

fn exceptionConstructor(ctx: *anyopaque, _: Value, args: []const Value) value.HostError!Value {
    const self = activeInterpreter(ctx);
    const descriptor: *ExceptionDescriptor = @ptrCast(@alignCast(self.active_native.?.private_data.?));
    if (self.new_target.isUndefined()) return self.throwError("TypeError", "WebAssembly.Exception must be called with new");
    if (args.len == 0) return self.throwError("TypeError", "WebAssembly.Exception requires a Tag");
    const store = try storeFor(self);
    const tag = try tagFromValue(self, args[0], store, "WebAssembly.Exception requires a Tag");
    if (args.len < 2) return self.throwError("TypeError", "WebAssembly.Exception requires a payload sequence");
    const root_mark = self.gc_temp_roots.items.len;
    defer self.restoreTempRoots(root_mark);
    const opt_root = if (args.len > 2) try self.pushTempRoot(args[2]) else 0;
    // WebIDL converts `payload` sequence and `options` BEFORE semantic JSTag rejection (#289).
    const payload_values = try sequenceValues(self, args[1]);
    const payload_root_mark = try self.pushTempRootSlice(payload_values);
    if (args.len > 2) {
        const opt_val = self.tempRoot(opt_root, args[2]);
        if (!opt_val.isUndefined() and !opt_val.isNull()) {
            const options = languageObject(opt_val) orelse return self.throwError("TypeError", "WebAssembly.Exception options must be an object");
            _ = (try self.getProperty(Value.obj(options), "traceStack")).toBoolean();
        }
    }
    if (tag == descriptor.js_tag)
        return self.throwError("TypeError", "WebAssembly.Exception cannot be constructed with WebAssembly.JSTag");
    if (payload_values.len != tag.type.params.len)
        return self.throwError("TypeError", "WebAssembly.Exception payload length does not match its Tag");

    const temporary = try self.arena.alloc(exec.ValueSlot, tag.type.params.len);
    var exec_roots: value.WasmExecutionRoots = .{ .stack = temporary[0..0] };
    try self.pushWasmRoots(&exec_roots);
    defer self.popWasmRoots(&exec_roots);

    for (tag.type.params, 0..) |kind, index| {
        const entry = self.tempRoot(payload_root_mark + index, payload_values[index]);
        temporary[index] = try jsToWasmSlot(self, store, tag.owner_instance, kind, entry);
        exec_roots.stack = temporary[0 .. index + 1];
    }
    const proto = try constructedPrototype(self, descriptor.proto);
    const proto_root = try self.pushTempRoot(Value.obj(proto));
    const object = try gc.allocObj(self.arena);
    object.* = .{ .proto = self.tempRoot(proto_root, Value.obj(proto)).asObj() };
    const obj_root = try self.pushTempRoot(Value.obj(object));

    // Complete ALL GC-capable arena allocations (`wasmExceptionState` and
    // `arena.dupe`) BEFORE copying `temporary`/`externrefs` onto the C heap so
    // moving GC relocates `temporary` via `exec_roots` first (#279).
    const pre_object = self.tempRoot(obj_root, Value.obj(object)).asObj();
    const state = try pre_object.wasmExceptionState(self.arena);
    const rooted_payload = if (self.gc != null)
        self.gc_temp_roots.items[payload_root_mark .. payload_root_mark + payload_values.len]
    else
        payload_values;
    const duped_payload_values = try self.arena.dupe(Value, rooted_payload);
    const live_object = self.tempRoot(obj_root, Value.obj(object)).asObj();

    var externrefs_list: std.ArrayListUnmanaged(Value) = .empty;
    defer externrefs_list.deinit(store.gpa);
    for (temporary) |slot| {
        switch (slot) {
            .externref, .hostref => |v| try externrefs_list.append(store.gpa, v),
            .exnref => |maybe_exn| if (maybe_exn) |nested| {
                if (nested.wrapper.load(.acquire)) |w| try externrefs_list.append(store.gpa, Value.obj(w));
                for (nested.externrefs) |v| try externrefs_list.append(store.gpa, v);
            },
            else => {},
        }
    }
    const payload = try store.gpa.dupe(exec.ValueSlot, temporary);
    errdefer store.gpa.free(payload);
    const externrefs = try store.gpa.dupe(Value, externrefs_list.items);
    errdefer store.gpa.free(externrefs);
    const exception = try store.gpa.create(value.WasmException);
    errdefer store.gpa.destroy(exception);
    exception.* = .{
        .tag = @ptrCast(tag),
        .payload = payload,
        .externrefs = externrefs,
        // JS-created records are owned directly by the Context registry. Mark
        // them published so an exnref round-trip never links or frees them as
        // an instance-created record.
        .owner = @ptrCast(store),
        .published = .init(true),
    };
    state.exception = exception;
    state.payload_values = duped_payload_values;
    for (state.payload_values) |v| gc.barrierValueFrom(live_object, v);
    exception.wrapper.store(live_object, .release);
    store.appendWasmOwned(.{ .exception = @ptrCast(exception) }) catch |err| {
        state.exception = null;
        exception.wrapper.store(null, .release);
        return err;
    };
    return Value.obj(live_object);
}

fn exceptionIs(ctx: *anyopaque, this: Value, args: []const Value) value.HostError!Value {
    const self = activeInterpreter(ctx);
    const exception = try exceptionFromThis(self, this, "WebAssembly.Exception.prototype.is requires an Exception");
    if (args.len == 0) return self.throwError("TypeError", "WebAssembly.Exception.prototype.is requires a Tag");
    const tag = try tagFromValue(self, args[0], try storeFor(self), "WebAssembly.Exception.prototype.is requires a Tag");
    return Value.boolVal(exception.tag == @as(*anyopaque, @ptrCast(tag)));
}

fn exceptionIndex(self: *Interpreter, input: Value) value.HostError!u32 {
    const number = try self.toNumberV(input);
    // WebIDL [EnforceRange] unsigned long: truncate before range check so
    // values in (-1, 0) such as -0.5 convert to 0 (#228).
    if (!std.math.isFinite(number))
        return self.throwError("TypeError", "WebAssembly.Exception argument index is out of range");
    const integer = if (number == 0) 0 else @trunc(number);
    if (integer < 0 or integer > @as(f64, @floatFromInt(std.math.maxInt(u32))))
        return self.throwError("TypeError", "WebAssembly.Exception argument index is out of range");
    return @intFromFloat(integer);
}

fn exceptionGetArg(ctx: *anyopaque, this: Value, args: []const Value) value.HostError!Value {
    const self = activeInterpreter(ctx);
    const exception = try exceptionFromThis(self, this, "WebAssembly.Exception.prototype.getArg requires an Exception");
    if (args.len < 2) return self.throwError("TypeError", "WebAssembly.Exception.prototype.getArg requires a Tag and index");
    const tag = try tagFromValue(self, args[0], try storeFor(self), "WebAssembly.Exception.prototype.getArg requires a Tag");
    // WebIDL converts `index` before running method tag-match checks (#289).
    const index = try exceptionIndex(self, args[1]);
    if (exception.tag != @as(*anyopaque, @ptrCast(tag)))
        return self.throwError("TypeError", "WebAssembly.Exception Tag does not match");
    if (index >= exception.payload.len)
        return self.throwError("RangeError", "WebAssembly.Exception argument index is out of bounds");
    const previous = active_wasm_interp;
    active_wasm_interp = @ptrCast(self);
    defer active_wasm_interp = previous;
    return wasmSlotToJs(self, tag.type.params[index], exception.payload[index], tag.owner_instance);
}

fn exceptionStackGetter(ctx: *anyopaque, this: Value, _: []const Value) value.HostError!Value {
    const self = activeInterpreter(ctx);
    _ = try exceptionFromThis(self, this, "WebAssembly.Exception.prototype.stack getter requires an Exception");
    // The proposal explicitly permits engines to decline traceStack requests.
    return Value.undef();
}

const ResolvedImports = struct {
    store: *context.Context,
    funcs: []exec.ImportFunc,
    tables: []*exec.TableInst,
    mems: []*exec.MemoryInst,
    globals: []*exec.GlobalInst,
    tags: []*exec.TagInst,
    bridges: []JsImportBridge,
    coerced_globals: []?*exec.GlobalInst,
    values: []Value,
    table_values: []Value,
    mem_values: []Value,
    global_values: []Value,
    tag_values: []Value,

    fn deinitTemps(self: *ResolvedImports) void {
        self.store.gpa.free(self.funcs);
        self.store.gpa.free(self.tables);
        self.store.gpa.free(self.mems);
        self.store.gpa.free(self.globals);
        self.store.gpa.free(self.tags);
    }
};

fn throwWasmWithProto(self: *Interpreter, name: []const u8, message: []const u8, proto: *Object) value.HostError {
    return self.throwErrorWithProto(name, message, proto);
}

fn throwWasmTrap(self: *Interpreter, message: []const u8, proto: *Object) value.HostError {
    self.exception = try self.makeErrorWithProto("RuntimeError", message, proto);
    self.exception.asObj().markWasmUncatchableException();
    try self.notifyDebuggerException(false);
    return error.Throw;
}

/// A wasm import/export name becomes a JS property key, and the interpreter
/// storage-escapes any public key beginning with NUL so it cannot collide with
/// the engine's symbol and internal-slot encodings (`value.encodeStringKey`,
/// and see `value.isSymbolKey`). Wasm names are arbitrary UTF-8 and may
/// legitimately begin with NUL, so they must cross this boundary escaped:
/// stored raw, such an export lands under bytes no JS property read can
/// produce, and it also reads as a symbol key, hiding it from `Object.keys`.
/// Only KEYS are escaped -- a name used as a value (a function's `name`, the
/// `WebAssembly.Module.exports()` descriptors) stays raw.
fn wasmNameKey(self: *Interpreter, name: []const u8) std.mem.Allocator.Error![]const u8 {
    return value.encodeStringKey(self.arena, name);
}

fn resolveImports(self: *Interpreter, store: *context.Context, module: *types.Module, import_object: Value, descriptor: *InstanceDescriptor) value.HostError!ResolvedImports {
    if (!import_object.isUndefined() and languageObject(import_object) == null)
        return self.throwError("TypeError", "WebAssembly imports must be an object");
    if (module.imports.len > 0 and import_object.isUndefined())
        return self.throwError("TypeError", "WebAssembly.Instance requires an imports object");
    const funcs = try store.gpa.alloc(exec.ImportFunc, module.imported_funcs);
    errdefer store.gpa.free(funcs);
    const tables = try store.gpa.alloc(*exec.TableInst, module.imported_tables);
    errdefer store.gpa.free(tables);
    const mems = try store.gpa.alloc(*exec.MemoryInst, module.imported_mems);
    errdefer store.gpa.free(mems);
    const globals = try store.gpa.alloc(*exec.GlobalInst, module.imported_globals);
    errdefer store.gpa.free(globals);
    const tags = try store.gpa.alloc(*exec.TagInst, module.imported_tags);
    errdefer store.gpa.free(tags);
    const bridges = try store.gpa.alloc(JsImportBridge, module.imported_funcs);
    errdefer store.gpa.free(bridges);
    const coerced_globals = try store.gpa.alloc(?*exec.GlobalInst, module.imported_globals);
    @memset(coerced_globals, null);
    errdefer {
        for (coerced_globals) |maybe_global|
            if (maybe_global) |global| exec.destroyGlobal(store.gpa, global);
        store.gpa.free(coerced_globals);
    }
    const values = try self.arena.alloc(Value, module.imports.len);
    const table_values = try self.arena.alloc(Value, module.imported_tables);
    const mem_values = try self.arena.alloc(Value, module.imported_mems);
    const global_values = try self.arena.alloc(Value, module.imported_globals);
    const tag_values = try self.arena.alloc(Value, module.imported_tags);

    // Root import_object, intermediate namespace objects, and every collected
    // imported Value + coerced global slot across user getters and coercions so
    // a moving GC cannot invalidate native slices before resolveImports returns.
    const root_mark = self.gc_temp_roots.items.len;
    defer self.gc_temp_roots.items.len = root_mark;
    const import_obj_root = try self.pushTempRoot(import_object);
    const ns_root = try self.pushTempRoot(Value.undef());
    const values_root_mark = self.gc_temp_roots.items.len;
    if (self.gc != null and module.imports.len > 0) {
        try self.gc_temp_roots.appendNTimes(self.arena, Value.undef(), module.imports.len);
    }

    const func_import_indices = try store.gpa.alloc(usize, module.imported_funcs);
    defer store.gpa.free(func_import_indices);
    const table_import_indices = try store.gpa.alloc(usize, module.imported_tables);
    defer store.gpa.free(table_import_indices);
    const mem_import_indices = try store.gpa.alloc(usize, module.imported_mems);
    defer store.gpa.free(mem_import_indices);
    const global_import_indices = try store.gpa.alloc(?usize, module.imported_globals);
    defer store.gpa.free(global_import_indices);
    const tag_import_indices = try store.gpa.alloc(usize, module.imported_tags);
    defer store.gpa.free(tag_import_indices);

    const coerced_slots = try store.gpa.alloc(exec.ValueSlot, module.imported_globals);
    defer store.gpa.free(coerced_slots);
    const coerced_global_indices = try store.gpa.alloc(usize, module.imported_globals);
    defer store.gpa.free(coerced_global_indices);
    const coerced_global_types = try store.gpa.alloc(types.GlobalType, module.imported_globals);
    defer store.gpa.free(coerced_global_types);
    var coerced_count: usize = 0;
    var coerced_roots: value.WasmExecutionRoots = .{
        .stack = coerced_slots[0..0],
        .locals = &.{},
        .exceptions = &.{},
    };
    try self.pushWasmRoots(&coerced_roots);
    defer self.popWasmRoots(&coerced_roots);

    var fi: usize = 0;
    var ti: usize = 0;
    var mi: usize = 0;
    var gi: usize = 0;
    var tag_i: usize = 0;
    for (module.imports, 0..) |entry, import_index| {
        const current_import_object = self.tempRoot(import_obj_root, import_object);
        const namespace_value = try self.getProperty(current_import_object, try wasmNameKey(self, entry.module));
        if (self.gc != null) self.gc_temp_roots.items[ns_root] = namespace_value;
        const namespace_checked = self.tempRoot(ns_root, namespace_value);
        if (languageObject(namespace_checked) == null)
            return throwWasmWithProto(self, "LinkError", "WebAssembly import module is not an object", descriptor.link_error_proto);
        const imported_key = try wasmNameKey(self, entry.name);
        const imported = try self.getProperty(self.tempRoot(ns_root, namespace_value), imported_key);
        values[import_index] = imported;
        if (self.gc != null) self.gc_temp_roots.items[values_root_mark + import_index] = imported;
        switch (entry.desc) {
            .func => |type_index| {
                const function_type = module.funcTypeAt(type_index) orelse
                    return throwWasmWithProto(self, "LinkError", "WebAssembly function import references a non-function type", descriptor.link_error_proto);
                if (!imported.isCallable()) return throwWasmWithProto(self, "LinkError", "WebAssembly function import is not callable", descriptor.link_error_proto);
                // Validate plain JS host function imports against canonical
                // final singleton-rec-group function types before stamping
                // nominal identity (#215, #232).
                var nominal_type_owner: ?*const types.Module = null;
                var nominal_type_index: ?u32 = null;
                if (imported.isObject() and imported.asObj().wasmFunction() != null) {
                    const state = imported.asObj().wasmFunction().?;
                    const owner: *FunctionOwner = @ptrCast(@alignCast(state.func orelse return throwWasmWithProto(self, "LinkError", "WebAssembly function import is unavailable", descriptor.link_error_proto)));
                    if (owner.store != store or !validate_mod.heapTypeMatchesAcross(
                        owner.nominal_type_owner,
                        .concrete(owner.nominal_type_index),
                        module,
                        .concrete(type_index),
                    ))
                        return throwWasmWithProto(self, "LinkError", "incompatible WebAssembly function import type", descriptor.link_error_proto);
                    nominal_type_owner = owner.nominal_type_owner;
                    nominal_type_index = owner.nominal_type_index;
                } else {
                    if (!exec.hostFuncMatchesDeclaredType(function_type, module, type_index))
                        return throwWasmWithProto(self, "LinkError", "incompatible WebAssembly function import type", descriptor.link_error_proto);
                    nominal_type_owner = module;
                    nominal_type_index = type_index;
                }
                bridges[fi] = .{ .store = store, .callable = imported, .function_type = function_type, .js_tag = descriptor.js_tag };
                funcs[fi] = .{
                    .ctx = @ptrCast(&bridges[fi]),
                    .type = function_type,
                    .call = jsImportCall,
                    .call_slots = jsImportCallSlots,
                    .take_exception = takeJsImportException,
                    .clear_exception = clearJsImportException,
                    .nominal_type_owner = nominal_type_owner,
                    .nominal_type_index = nominal_type_index,
                };
                func_import_indices[fi] = import_index;
                fi += 1;
            },
            .table => {
                const object = languageObject(imported) orelse return throwWasmWithProto(self, "LinkError", "WebAssembly table import is not a Table", descriptor.link_error_proto);
                const state = object.wasmTable() orelse return throwWasmWithProto(self, "LinkError", "WebAssembly table import is not a Table", descriptor.link_error_proto);
                const owner: *TableOwner = @ptrCast(@alignCast(state.table orelse return throwWasmWithProto(self, "LinkError", "WebAssembly table import is unavailable", descriptor.link_error_proto)));
                if (owner.store != store) return throwWasmWithProto(self, "LinkError", "WebAssembly table import belongs to another store", descriptor.link_error_proto);
                tables[ti] = owner.table;
                table_values[ti] = imported;
                table_import_indices[ti] = import_index;
                ti += 1;
            },
            .mem => {
                const object = languageObject(imported) orelse return throwWasmWithProto(self, "LinkError", "WebAssembly memory import is not a Memory", descriptor.link_error_proto);
                const state = object.wasmMemorySnapshot() orelse return throwWasmWithProto(self, "LinkError", "WebAssembly memory import is not a Memory", descriptor.link_error_proto);
                const owner: *MemoryOwner = @ptrCast(@alignCast(state.mem orelse return throwWasmWithProto(self, "LinkError", "WebAssembly memory import is unavailable", descriptor.link_error_proto)));
                if (owner.store != store) return throwWasmWithProto(self, "LinkError", "WebAssembly memory import belongs to another store", descriptor.link_error_proto);
                mems[mi] = owner.mem;
                mem_values[mi] = imported;
                mem_import_indices[mi] = import_index;
                mi += 1;
            },
            .global => |global_type| {
                if (languageObject(imported)) |object| {
                    if (object.wasmGlobal()) |state| {
                        const owner: *GlobalOwner = @ptrCast(@alignCast(state.glob orelse return throwWasmWithProto(self, "LinkError", "WebAssembly global import is unavailable", descriptor.link_error_proto)));
                        if (owner.store != store) return throwWasmWithProto(self, "LinkError", "WebAssembly global import belongs to another store", descriptor.link_error_proto);
                        globals[gi] = owner.glob;
                        global_values[gi] = imported;
                        global_import_indices[gi] = import_index;
                        gi += 1;
                        continue;
                    }
                }
                if (global_type.mutable)
                    return throwWasmWithProto(self, "LinkError", "mutable WebAssembly global import requires a Global", descriptor.link_error_proto);
                const slot = if (global_type.val.refType() != null)
                    coerceGlobalSlotWithModule(self, module, global_type.val, imported) catch |err| switch (err) {
                        error.Throw => {
                            self.exception = Value.undef();
                            return throwWasmWithProto(self, "LinkError", "incompatible WebAssembly global import type", descriptor.link_error_proto);
                        },
                        else => return err,
                    }
                else blk: {
                    const primitive_matches = switch (global_type.val) {
                        .i32, .f32, .f64 => imported.isNumber(),
                        .i64 => imported.isObject() and imported.asObj().is_bigint,
                        .v128 => false,
                        else => false,
                    };
                    if (!primitive_matches)
                        return throwWasmWithProto(self, "LinkError", "incompatible WebAssembly global import type", descriptor.link_error_proto);
                    break :blk try coerceGlobalSlotWithModule(self, module, global_type.val, imported);
                };
                coerced_slots[coerced_count] = slot;
                coerced_global_indices[coerced_count] = gi;
                coerced_global_types[coerced_count] = global_type;
                coerced_count += 1;
                coerced_roots.stack = coerced_slots[0..coerced_count];
                global_values[gi] = Value.undef();
                global_import_indices[gi] = null;
                gi += 1;
            },
            .tag => {
                const tag = tagFromValue(self, imported, store, "WebAssembly tag import is not a Tag") catch
                    return throwWasmWithProto(self, "LinkError", "WebAssembly tag import is not a Tag", descriptor.link_error_proto);
                tags[tag_i] = tag;
                tag_values[tag_i] = imported;
                tag_import_indices[tag_i] = import_index;
                tag_i += 1;
            },
        }
    }

    // Materialize coerced GlobalInsts from GC-relocated coerced_slots after all
    // user getters/coercions have completed.
    for (0..coerced_count) |ci| {
        const global = try exec.createGlobalSlot(store.gpa, coerced_global_types[ci], coerced_slots[ci]);
        const target_gi = coerced_global_indices[ci];
        coerced_globals[target_gi] = global;
        globals[target_gi] = global;
    }

    // Reload relocated JS values from gc_temp_roots into the returned slices.
    if (self.gc != null) {
        for (0..module.imports.len) |idx| {
            values[idx] = self.gc_temp_roots.items[values_root_mark + idx];
        }
        for (0..fi) |idx| bridges[idx].callable = values[func_import_indices[idx]];
        for (0..ti) |idx| table_values[idx] = values[table_import_indices[idx]];
        for (0..mi) |idx| mem_values[idx] = values[mem_import_indices[idx]];
        for (0..gi) |idx| {
            if (global_import_indices[idx]) |imp_idx| global_values[idx] = values[imp_idx];
        }
        for (0..tag_i) |idx| tag_values[idx] = values[tag_import_indices[idx]];
    }
    return .{
        .store = store,
        .funcs = funcs,
        .tables = tables,
        .mems = mems,
        .globals = globals,
        .tags = tags,
        .bridges = bridges,
        .coerced_globals = coerced_globals,
        .values = values,
        .table_values = table_values,
        .mem_values = mem_values,
        .global_values = global_values,
        .tag_values = tag_values,
    };
}

fn functionValueFor(
    self: *Interpreter,
    descriptor: *InstanceDescriptor,
    store: *context.Context,
    instance_object: *Object,
    inst: *exec.Instance,
    cache: []Value,
    index: u32,
    display_name: []const u8,
) value.HostError!Value {
    if (!cache[index].isUndefined()) return cache[index];
    const function_type = inst.module.funcType(index);
    const nominal_type: struct { owner: *const types.Module, index: u32 } = switch (inst.funcs[index].*) {
        .defined => |defined| .{
            .owner = defined.inst.module,
            .index = defined.inst.module.funcTypeIndex(defined.inst.module.imported_funcs + defined.idx),
        },
        .imported => |imported| .{
            .owner = imported.nominal_type_owner orelse inst.module,
            .index = imported.nominal_type_index orelse inst.module.funcTypeIndex(index),
        },
    };
    var function_name = display_name;
    if (std.mem.eql(u8, display_name, "wasm-function")) for (inst.module.exports) |entry| {
        if (entry.kind == .func and entry.index == index) {
            function_name = entry.name;
            break;
        }
    };
    const root_mark = self.gc_temp_roots.items.len;
    defer self.restoreTempRoots(root_mark);
    const inst_root = try self.pushTempRoot(Value.obj(instance_object));
    const object = try gc.allocObj(self.arena);
    object.* = .{ .native = wasmExportCall, .proto = descriptor.function_proto };
    const obj_root = try self.pushTempRoot(Value.obj(object));
    try interpreter.installNativeProps(self.arena, self.root_shape, self.tempRoot(obj_root, Value.obj(object)).asObj(), function_name, function_type.params.len);
    const owner = try self.arena.create(FunctionOwner);
    owner.* = .{
        .store = store,
        .func = inst.funcs[index],
        .inst = inst,
        .function_type = function_type,
        .nominal_type_owner = nominal_type.owner,
        .nominal_type_index = nominal_type.index,
        .runtime_error_proto = descriptor.runtime_error_proto,
    };
    const pre_object = self.tempRoot(obj_root, Value.obj(object)).asObj();
    const state = try pre_object.wasmFunctionState(self.arena);
    const live_object = self.tempRoot(obj_root, Value.obj(object)).asObj();
    const live_inst = self.tempRoot(inst_root, Value.obj(instance_object)).asObj();
    state.func = @ptrCast(owner);
    state.owner_obj = live_inst;
    cache[index] = Value.obj(live_object);
    gc.barrierCellFrom(live_object, live_inst);
    gc.barrierCellFrom(live_inst, live_object);
    return cache[index];
}

fn wrapDefinedMemory(self: *Interpreter, descriptor: *InstanceDescriptor, store: *context.Context, instance_object: *Object, mem: *exec.MemoryInst) value.HostError!Value {
    const root_mark = self.gc_temp_roots.items.len;
    defer self.restoreTempRoots(root_mark);
    const inst_root = try self.pushTempRoot(Value.obj(instance_object));
    const object = try gc.allocObj(self.arena);
    object.* = .{ .proto = descriptor.memory_proto };
    const obj_root = try self.pushTempRoot(Value.obj(object));
    const owner = try store.gpa.create(MemoryOwner);
    errdefer store.gpa.destroy(owner);
    owner.* = .{ .store = store, .mem = mem, .wrapper = object, .owns_native = false };
    owner.gc_state = .{
        .context = @ptrCast(owner),
        .relocate = relocateMemoryOwnerGcRoots,
    };
    const buffer = try makeMemoryBuffer(self, store, mem);
    const buf_root = try self.pushTempRoot(Value.obj(buffer));
    const pre_object = self.tempRoot(obj_root, Value.obj(object)).asObj();
    const state = try pre_object.wasmMemoryState(self.arena);
    const live_object = self.tempRoot(obj_root, Value.obj(object)).asObj();
    const live_buffer = self.tempRoot(buf_root, Value.obj(buffer)).asObj();
    const live_inst = self.tempRoot(inst_root, Value.obj(instance_object)).asObj();
    owner.wrapper = live_object;
    try store.appendWasmOwned(.{ .memory = @ptrCast(owner) });
    state.mem = @ptrCast(owner);
    state.buffer_obj = live_buffer;
    state.owner_obj = live_inst;
    state.gc_state = &owner.gc_state;
    gc.barrierCellFrom(live_object, live_buffer);
    gc.barrierCellFrom(live_object, live_inst);
    mem.on_grow = memoryDidGrow;
    mem.on_grow_prepare = memoryGrowPrepare;
    mem.on_grow_commit = memoryGrowCommit;
    mem.on_grow_finish = memoryGrowFinish;
    mem.on_relocate_lock = memoryRelocationLock;
    mem.on_relocate_unlock = memoryRelocationUnlock;
    mem.on_grow_stop_begin = memoryGrowStopBegin;
    mem.on_grow_stop_end = memoryGrowStopEnd;
    mem.on_grow_ctx = @ptrCast(owner);
    return Value.obj(live_object);
}

fn wrapDefinedGlobal(self: *Interpreter, descriptor: *InstanceDescriptor, store: *context.Context, instance_object: *Object, glob: *exec.GlobalInst) value.HostError!Value {
    const root_mark = self.gc_temp_roots.items.len;
    defer self.restoreTempRoots(root_mark);
    const inst_root = try self.pushTempRoot(Value.obj(instance_object));
    const object = try gc.allocObj(self.arena);
    object.* = .{ .proto = descriptor.global_proto };
    const obj_root = try self.pushTempRoot(Value.obj(object));
    const owner = try store.gpa.create(GlobalOwner);
    errdefer store.gpa.destroy(owner);
    const pre_object = self.tempRoot(obj_root, Value.obj(object)).asObj();
    const state = try pre_object.wasmGlobalState(self.arena);
    const live_object = self.tempRoot(obj_root, Value.obj(object)).asObj();
    const live_inst = self.tempRoot(inst_root, Value.obj(instance_object)).asObj();
    owner.* = .{ .store = store, .glob = glob, .wrapper = live_object, .owns_native = false };
    owner.gc_state = .{
        .context = @ptrCast(owner),
        .trace = traceGlobalOwnerGcRoots,
        .verify = traceGlobalOwnerGcRoots,
        .relocate = relocateGlobalOwnerGcRoots,
    };
    try store.appendWasmOwned(.{ .global = @ptrCast(owner) });
    state.glob = @ptrCast(owner);
    state.ref = &glob.ref_root;
    state.owner_obj = live_inst;
    state.gc_state = &owner.gc_state;
    gc.barrierCellFrom(live_object, live_inst);
    return Value.obj(live_object);
}

fn wrapDefinedTag(self: *Interpreter, descriptor: *InstanceDescriptor, store: *context.Context, instance_object: *Object, tag: *exec.TagInst) value.HostError!Value {
    const root_mark = self.gc_temp_roots.items.len;
    defer self.restoreTempRoots(root_mark);
    const inst_root = try self.pushTempRoot(Value.obj(instance_object));
    const object = try gc.allocObj(self.arena);
    object.* = .{ .proto = descriptor.tag_proto };
    const obj_root = try self.pushTempRoot(Value.obj(object));
    const pre_object = self.tempRoot(obj_root, Value.obj(object)).asObj();
    const state = try pre_object.wasmTagState(self.arena);
    const live_object = self.tempRoot(obj_root, Value.obj(object)).asObj();
    const live_inst = self.tempRoot(inst_root, Value.obj(instance_object)).asObj();
    state.tag = @ptrCast(tag);
    state.store = @ptrCast(store);
    state.owner_obj = live_inst;
    gc.barrierCellFrom(live_object, live_inst);
    return Value.obj(live_object);
}

fn wrapDefinedTable(
    self: *Interpreter,
    descriptor: *InstanceDescriptor,
    store: *context.Context,
    instance_object: *Object,
    inst: *exec.Instance,
    table: *exec.TableInst,
    function_cache: []Value,
) value.HostError!Value {
    const root_mark = self.gc_temp_roots.items.len;
    defer self.restoreTempRoots(root_mark);
    const inst_root = try self.pushTempRoot(Value.obj(instance_object));
    const refs_root_mark = self.gc_temp_roots.items.len;
    const refs = try allocateTableRefs(store, table.elems.len, Value.nul());
    errdefer store.gpa.free(refs);
    for (0..table.elems.len) |_| _ = try self.pushTempRoot(Value.nul());
    for (table.elems, 0..) |slot, i| switch (slot) {
        .externref, .hostref => |ref| {
            refs[i].store(ref.bits, .monotonic);
            if (self.gc != null) self.gc_temp_roots.items[refs_root_mark + i] = ref;
        },
        .exnref => |maybe_exn| if (maybe_exn) |exn| {
            if (exn.wrapper.load(.acquire)) |wrapper| {
                const wval = Value.obj(wrapper);
                refs[i].store(wval.bits, .monotonic);
                if (self.gc != null) self.gc_temp_roots.items[refs_root_mark + i] = wval;
            }
        },
        .funcref => |raw_func| if (raw_func) |raw| {
            const entry: *exec.FuncInst = @ptrCast(@alignCast(raw));
            var func_index: ?u32 = null;
            for (inst.funcs, 0..) |candidate, index| if (candidate == entry) {
                func_index = @intCast(index);
                break;
            };
            if (func_index) |index| {
                const live_inst = self.tempRoot(inst_root, Value.obj(instance_object)).asObj();
                const exported = try functionValueFor(self, descriptor, store, live_inst, inst, function_cache, index, "wasm-function");
                refs[i].store(exported.bits, .monotonic);
                if (self.gc != null) self.gc_temp_roots.items[refs_root_mark + i] = exported;
            }
        },
        .i31ref, .gcref, .externalized_gcref, .externalized_i31 => {},
        .numeric, .vector => unreachable,
    };
    const object = try gc.allocObj(self.arena);
    object.* = .{ .proto = descriptor.table_proto };
    const obj_root = try self.pushTempRoot(Value.obj(object));
    const owner = try store.gpa.create(TableOwner);
    errdefer store.gpa.destroy(owner);
    const pre_object = self.tempRoot(obj_root, Value.obj(object)).asObj();
    const state = try pre_object.wasmTableState(self.arena);
    const live_object = self.tempRoot(obj_root, Value.obj(object)).asObj();
    const live_inst = self.tempRoot(inst_root, Value.obj(instance_object)).asObj();
    if (self.gc != null) {
        for (refs, 0..) |*ref, i| {
            const relocated = self.gc_temp_roots.items[refs_root_mark + i];
            ref.store(relocated.bits, .monotonic);
            gc.barrierValueFrom(live_object, relocated);
        }
    }
    owner.* = .{ .store = store, .arena = self.arena, .table = table, .wrapper = live_object, .owns_native = false, .refs = refs };
    owner.gc_state = .{
        .context = @ptrCast(owner),
        .trace = traceTableOwnerGcRoots,
        .verify = traceTableOwnerGcRoots,
        .relocate = relocateTableOwnerGcRoots,
    };
    try store.appendWasmOwned(.{ .table = @ptrCast(owner) });
    state.table = @ptrCast(owner);
    state.refs = refs;
    state.owner_obj = live_inst;
    state.gc_state = &owner.gc_state;
    gc.barrierCellFrom(live_object, live_inst);
    table.lockTable();
    for (table.elems) |slot| barrierWasmReferenceFrom(live_object, slot);
    table.unlockTable();
    installTableHost(owner);
    return Value.obj(live_object);
}

fn syncImportedTables(
    self: *Interpreter,
    descriptor: *InstanceDescriptor,
    store: *context.Context,
    instance_object: *Object,
    inst: *exec.Instance,
    resolved: *ResolvedImports,
    function_cache: []Value,
) value.HostError!void {
    const root_mark = self.gc_temp_roots.items.len;
    defer self.restoreTempRoots(root_mark);
    const inst_root = try self.pushTempRoot(Value.obj(instance_object));
    const tables_mark = try self.pushTempRootSlice(resolved.table_values);
    for (resolved.table_values, 0..) |orig_table_value, table_idx| {
        const table_value = self.tempRoot(tables_mark + table_idx, orig_table_value);
        const table_object = table_value.asObj();
        const owner: *TableOwner = @ptrCast(@alignCast(table_object.wasmTable().?.table.?));
        owner.lockOwner();
        const native_snapshot = store.gpa.alloc(exec.ValueSlot, owner.table.elems.len) catch {
            owner.unlockOwner();
            return error.OutOfMemory;
        };
        owner.table.lockTable();
        @memcpy(native_snapshot, owner.table.elems);
        owner.table.unlockTable();
        owner.unlockOwner();
        defer store.gpa.free(native_snapshot);
        var snap_roots: value.WasmExecutionRoots = .{ .stack = native_snapshot };
        try self.pushWasmRoots(&snap_roots);
        defer self.popWasmRoots(&snap_roots);
        for (0..native_snapshot.len) |element_index| {
            const slot = native_snapshot[element_index];
            switch (slot) {
                .externref, .hostref => |ref| {
                    const live_table = self.tempRoot(tables_mark + table_idx, orig_table_value).asObj();
                    owner.lockOwner();
                    if (element_index < owner.refs.len)
                        owner.refs[element_index].store(ref.bits, .release);
                    owner.unlockOwner();
                    gc.barrierValueFrom(live_table, ref);
                },
                .exnref => |maybe_exn| {
                    const live_table = self.tempRoot(tables_mark + table_idx, orig_table_value).asObj();
                    if (maybe_exn) |exn| {
                        if (exn.wrapper.load(.acquire)) |wrapper| {
                            const wval = Value.obj(wrapper);
                            owner.lockOwner();
                            if (element_index < owner.refs.len)
                                owner.refs[element_index].store(wval.bits, .release);
                            owner.unlockOwner();
                            gc.barrierValueFrom(live_table, wval);
                        } else {
                            owner.lockOwner();
                            if (element_index < owner.refs.len)
                                owner.refs[element_index].store(Value.nul().bits, .release);
                            owner.unlockOwner();
                        }
                        barrierWasmReferenceFrom(live_table, slot);
                    } else {
                        owner.lockOwner();
                        if (element_index < owner.refs.len)
                            owner.refs[element_index].store(Value.nul().bits, .release);
                        owner.unlockOwner();
                    }
                },
                .gcref, .externalized_gcref => {
                    const live_table = self.tempRoot(tables_mark + table_idx, orig_table_value).asObj();
                    owner.lockOwner();
                    if (element_index < owner.refs.len)
                        owner.refs[element_index].store(Value.nul().bits, .release);
                    owner.unlockOwner();
                    barrierWasmReferenceFrom(live_table, slot);
                },
                .funcref => |maybe_func| {
                    const raw_func = maybe_func orelse continue;
                    const func: *exec.FuncInst = @ptrCast(@alignCast(raw_func));
                    const index = findInstanceFunctionIndex(inst, func) orelse continue;
                    const live_inst = self.tempRoot(inst_root, Value.obj(instance_object)).asObj();
                    const function_value = try functionValueFor(self, descriptor, store, live_inst, inst, function_cache, index, "wasm-function");
                    const live_table = self.tempRoot(tables_mark + table_idx, orig_table_value).asObj();
                    owner.lockOwner();
                    owner.table.lockTable();
                    const still_current = element_index < owner.table.elems.len and
                        owner.table.elems[element_index] == .funcref and
                        owner.table.elems[element_index].funcref == raw_func;
                    owner.table.unlockTable();
                    if (still_current and element_index < owner.refs.len)
                        owner.refs[element_index].store(function_value.bits, .release);
                    owner.unlockOwner();
                    if (still_current) gc.barrierValueFrom(live_table, function_value);
                },
                .i31ref, .externalized_i31 => {
                    owner.lockOwner();
                    if (element_index < owner.refs.len)
                        owner.refs[element_index].store(Value.nul().bits, .release);
                    owner.unlockOwner();
                },
                .numeric, .vector => unreachable,
            }
        }
    }
}

fn instantiateModuleObject(
    self: *Interpreter,
    module_value: Value,
    import_object: Value,
    descriptor: *InstanceDescriptor,
    prototype: *Object,
) value.HostError!Value {
    const module_object = languageObject(module_value) orelse return self.throwError("TypeError", "WebAssembly.Instance requires a Module");
    const module: *types.Module = @ptrCast(@alignCast(module_object.wasmModule() orelse return self.throwError("TypeError", "WebAssembly.Instance requires a Module")));
    const root_mark = self.gc_temp_roots.items.len;
    defer self.restoreTempRoots(root_mark);
    const mod_root = try self.pushTempRoot(Value.obj(module_object));
    const proto_root = try self.pushTempRoot(Value.obj(prototype));
    const store = try storeFor(self);
    var resolved = try resolveImports(self, store, module, import_object, descriptor);
    defer resolved.deinitTemps();
    const resolved_vals_mark = try self.pushTempRootSlice(resolved.values);
    const resolved_tables_mark = try self.pushTempRootSlice(resolved.table_values);
    const resolved_mems_mark = try self.pushTempRootSlice(resolved.mem_values);
    const resolved_globals_mark = try self.pushTempRootSlice(resolved.global_values);
    const resolved_tags_mark = try self.pushTempRootSlice(resolved.tag_values);
    const bridge_callables_mark = self.gc_temp_roots.items.len;
    for (resolved.bridges) |bridge| _ = try self.pushTempRoot(bridge.callable);
    var bridges_owned = false;
    defer if (!bridges_owned) store.gpa.free(resolved.bridges);
    var coerced_globals_owned = false;
    defer if (!coerced_globals_owned) {
        for (resolved.coerced_globals) |maybe_global|
            if (maybe_global) |global| exec.destroyGlobal(store.gpa, global);
        store.gpa.free(resolved.coerced_globals);
    };

    // Pre-allocate the JS Instance wrapper, its rare state, and owner metadata
    // BEFORE `exec.instantiateStore` so no moving GC can run between
    // instantiation (which populates unrooted `inst` globals/tables) and
    // registering `InstanceOwner` with the GC (#219, #225).
    const owner = try store.gpa.create(InstanceOwner);
    var owner_registered = false;
    defer if (!owner_registered) store.gpa.destroy(owner);
    const object = try gc.allocObj(self.arena);
    object.* = .{ .proto = self.tempRoot(proto_root, Value.obj(prototype)).asObj() };
    const obj_root = try self.pushTempRoot(Value.obj(object));
    const live_pre_obj = self.tempRoot(obj_root, Value.obj(object)).asObj();
    const state = try live_pre_obj.wasmInstanceState(self.arena);
    const global_refs = try self.arena.alloc(*value.WasmGlobalRefCell, module.totalGlobals());
    const gc_state = try self.arena.create(value.WasmInstanceGcState);
    if (self.gc != null) {
        for (resolved.values, 0..) |*v, i| v.* = self.gc_temp_roots.items[resolved_vals_mark + i];
        for (resolved.table_values, 0..) |*v, i| v.* = self.gc_temp_roots.items[resolved_tables_mark + i];
        for (resolved.mem_values, 0..) |*v, i| v.* = self.gc_temp_roots.items[resolved_mems_mark + i];
        for (resolved.global_values, 0..) |*v, i| v.* = self.gc_temp_roots.items[resolved_globals_mark + i];
        for (resolved.tag_values, 0..) |*v, i| v.* = self.gc_temp_roots.items[resolved_tags_mark + i];
        for (resolved.bridges, 0..) |*bridge, i| bridge.callable = self.gc_temp_roots.items[bridge_callables_mark + i];
    }

    var diag: types.Diagnostic = .{};
    const previous = active_wasm_interp;
    active_wasm_interp = @ptrCast(self);
    defer active_wasm_interp = previous;
    const inst = exec.instantiateStore(store.gpa, module, .{
        .funcs = resolved.funcs,
        .tables = resolved.tables,
        .mems = resolved.mems,
        .globals = resolved.globals,
        .tags = resolved.tags,
    }, &diag) catch |err| {
        return switch (err) {
            error.Link => throwWasmWithProto(self, "LinkError", diag.message(), descriptor.link_error_proto),
            error.OutOfMemory => error.OutOfMemory,
        };
    };
    inst.root_hooks = .{
        .ctx = @ptrCast(store),
        .enter = enterExecutionRoots,
        .leave = leaveExecutionRoots,
        .checkpoint = checkpointExecutionRoots,
        .checkpoint_interval = 256,
        .begin_wait = beginExecutionWait,
        .end_wait = endExecutionWait,
        .wait_interrupted = executionWaitInterrupted,
        .can_block = executionCanBlock,
        .write_barrier_ctx = @ptrCast(owner),
        .write_barrier = barrierInstanceOwnerSlot,
        .uncaught_ctx = @ptrCast(descriptor),
        .uncaught_exception = exposeUncaughtException,
    };
    var inst_transferred = false;
    defer if (!inst_transferred) exec.destroyInstance(store.gpa, inst);

    const live_inst_object = self.tempRoot(obj_root, Value.obj(object)).asObj();
    owner.* = .{
        .store = store,
        .inst = inst,
        .wrapper = live_inst_object,
        .bridges = resolved.bridges,
        .coerced_globals = resolved.coerced_globals,
    };
    for (inst.globals, 0..) |global, i| global_refs[i] = &global.ref_root;
    gc_state.* = .{
        .global_refs = global_refs,
        .context = @ptrCast(owner),
        .trace = traceInstanceOwnerGcRoots,
        .relocate = relocateInstanceOwnerGcRoots,
    };
    try store.appendWasmOwned(.{ .instance = @ptrCast(owner) });
    owner_registered = true;
    inst_transferred = true;
    bridges_owned = true;
    coerced_globals_owned = true;
    state.inst = @ptrCast(owner);
    state.module_obj = self.tempRoot(mod_root, Value.obj(module_object)).asObj();
    state.import_vals = resolved.values;
    state.gc_state = gc_state;
    for (inst.globals[module.imported_globals..]) |global| {
        global.barrier_ctx = @ptrCast(live_inst_object);
        global.barrier = barrierGlobalReference;
    }
    for (inst.tables[module.imported_tables..]) |table| {
        table.barrier_ctx = @ptrCast(live_inst_object);
        table.barrier = barrierGlobalReference;
    }

    const function_cache = try self.arena.alloc(Value, module.totalFuncs());
    const table_cache = try self.arena.alloc(Value, module.totalTables());
    const memory_cache = try self.arena.alloc(Value, module.totalMems());
    const global_cache = try self.arena.alloc(Value, module.totalGlobals());
    const tag_cache = try self.arena.alloc(Value, module.totalTags());
    @memset(function_cache, Value.undef());
    @memset(table_cache, Value.undef());
    @memset(memory_cache, Value.undef());
    @memset(global_cache, Value.undef());
    @memset(tag_cache, Value.undef());
    const function_host = try self.arena.create(FunctionHostContext);
    function_host.* = .{
        .store = store,
        .descriptor = descriptor,
        .instance_object = self.tempRoot(obj_root, Value.obj(object)).asObj(),
        .inst = inst,
        .cache = function_cache,
    };
    owner.function_host = function_host;
    inst.function_host = .{ .ctx = @ptrCast(function_host), .resolve = resolveFunctionReference };
    for (resolved.bridges) |*bridge| bridge.inst = inst;
    // Reload import wrapper Values directly from `gc_temp_roots` after the 6
    // GC-capable arena allocations above (`function_cache`..`function_host`, #280).
    for (resolved.table_values, 0..) |entry, i| table_cache[i] = self.tempRoot(resolved_tables_mark + i, entry);
    for (resolved.mem_values, 0..) |entry, i| memory_cache[i] = self.tempRoot(resolved_mems_mark + i, entry);
    for (resolved.global_values, 0..) |entry, i| global_cache[i] = self.tempRoot(resolved_globals_mark + i, entry);
    for (resolved.tag_values, 0..) |entry, i| tag_cache[i] = self.tempRoot(resolved_tags_mark + i, entry);
    const table_cache_mark = try self.pushTempRootSlice(table_cache);
    const memory_cache_mark = try self.pushTempRootSlice(memory_cache);
    const global_cache_mark = try self.pushTempRootSlice(global_cache);
    const tag_cache_mark = try self.pushTempRootSlice(tag_cache);
    exec.applyActiveSegments(inst, &diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Trap => {
            // Core 2 store mutations from earlier active segments survive a later
            // instantiation trap. The already-registered hidden instance keeps any
            // functions written into imported tables callable.
            try syncImportedTables(self, descriptor, store, self.tempRoot(obj_root, Value.obj(object)).asObj(), inst, &resolved, function_cache);
            return throwWasmTrap(self, diag.message(), descriptor.runtime_error_proto);
        },
    };
    try syncImportedTables(self, descriptor, store, self.tempRoot(obj_root, Value.obj(object)).asObj(), inst, &resolved, function_cache);

    exec.runStart(inst, &diag) catch |err| return switch (err) {
        error.Trap => throwWasmTrap(self, diag.message(), descriptor.runtime_error_proto),
        error.Exception => error.Throw,
        error.Host => error.Throw,
        error.OutOfMemory => error.OutOfMemory,
    };

    const exports = try gc.allocObj(self.arena);
    exports.* = .{ .proto = null };
    const exports_root = try self.pushTempRoot(Value.obj(exports));
    const live_obj_pre = self.tempRoot(obj_root, Value.obj(object)).asObj();
    live_obj_pre.wasmInstance().?.exports_obj = exports;
    gc.barrierCellFrom(live_obj_pre, exports);
    for (module.exports) |entry| {
        const live_obj = self.tempRoot(obj_root, Value.obj(object)).asObj();
        const exported = switch (entry.kind) {
            .func => try functionValueFor(self, descriptor, store, live_obj, inst, function_cache, entry.index, entry.name),
            .table => blk: {
                const cached = self.tempRoot(table_cache_mark + entry.index, table_cache[entry.index]);
                if (cached.isUndefined()) {
                    const wrapped = try wrapDefinedTable(self, descriptor, store, live_obj, inst, inst.tables[entry.index], function_cache);
                    table_cache[entry.index] = wrapped;
                    if (self.gc != null) self.gc_temp_roots.items[table_cache_mark + entry.index] = wrapped;
                    break :blk wrapped;
                }
                break :blk cached;
            },
            .mem => blk: {
                const cached = self.tempRoot(memory_cache_mark + entry.index, memory_cache[entry.index]);
                if (cached.isUndefined()) {
                    const wrapped = try wrapDefinedMemory(self, descriptor, store, live_obj, inst.mems[entry.index]);
                    memory_cache[entry.index] = wrapped;
                    if (self.gc != null) self.gc_temp_roots.items[memory_cache_mark + entry.index] = wrapped;
                    break :blk wrapped;
                }
                break :blk cached;
            },
            .global => blk: {
                const cached = self.tempRoot(global_cache_mark + entry.index, global_cache[entry.index]);
                if (cached.isUndefined()) {
                    const wrapped = try wrapDefinedGlobal(self, descriptor, store, live_obj, inst.globals[entry.index]);
                    global_cache[entry.index] = wrapped;
                    if (self.gc != null) self.gc_temp_roots.items[global_cache_mark + entry.index] = wrapped;
                    break :blk wrapped;
                }
                break :blk cached;
            },
            .tag => blk: {
                const cached = self.tempRoot(tag_cache_mark + entry.index, tag_cache[entry.index]);
                if (cached.isUndefined()) {
                    const wrapped = try wrapDefinedTag(self, descriptor, store, live_obj, inst.tags[entry.index]);
                    tag_cache[entry.index] = wrapped;
                    if (self.gc != null) self.gc_temp_roots.items[tag_cache_mark + entry.index] = wrapped;
                    break :blk wrapped;
                }
                break :blk cached;
            },
        };
        const exp_val_root = try self.pushTempRoot(exported);
        const key = try wasmNameKey(self, entry.name);
        const live_exports = self.tempRoot(exports_root, Value.obj(exports)).asObj();
        const live_exported = self.tempRoot(exp_val_root, exported);
        try setData(self.arena, self.root_shape, live_exports, key, live_exported, .{ .writable = false, .enumerable = true, .configurable = false });
        gc.barrierValueFrom(live_exports, live_exported);
    }
    const final_exports = self.tempRoot(exports_root, Value.obj(exports)).asObj();
    final_exports.setExtensible(false);
    const final_object = self.tempRoot(obj_root, Value.obj(object)).asObj();
    final_object.wasmInstance().?.exports_obj = final_exports;
    gc.barrierCellFrom(final_object, final_exports);
    return Value.obj(final_object);
}

fn instanceConstructor(ctx: *anyopaque, _: Value, args: []const Value) value.HostError!Value {
    const self = activeInterpreter(ctx);
    const descriptor: *InstanceDescriptor = @ptrCast(@alignCast(self.active_native.?.private_data.?));
    if (self.new_target.isUndefined()) return self.throwError("TypeError", "WebAssembly.Instance must be called with new");
    if (args.len == 0) return self.throwError("TypeError", "WebAssembly.Instance requires a Module");
    const root_mark = self.gc_temp_roots.items.len;
    defer self.restoreTempRoots(root_mark);
    const arg0_root = try self.pushTempRoot(args[0]);
    const arg1_root = if (args.len > 1) try self.pushTempRoot(args[1]) else 0;
    const proto = try constructedPrototype(self, descriptor.proto);
    return instantiateModuleObject(
        self,
        self.tempRoot(arg0_root, args[0]),
        if (args.len > 1) self.tempRoot(arg1_root, args[1]) else Value.undef(),
        descriptor,
        proto,
    );
}

fn instanceExportsGetter(ctx: *anyopaque, this: Value, _: []const Value) value.HostError!Value {
    const self = activeInterpreter(ctx);
    const object = languageObject(this) orelse return self.throwError("TypeError", "WebAssembly.Instance.prototype.exports getter requires an Instance");
    const state = object.wasmInstance() orelse return self.throwError("TypeError", "WebAssembly.Instance.prototype.exports getter requires an Instance");
    _ = state.inst orelse return self.throwError("TypeError", "WebAssembly.Instance is unavailable");
    return Value.obj(state.exports_obj orelse return self.throwError("TypeError", "WebAssembly.Instance exports are unavailable"));
}

fn rejectAsyncFailure(self: *Interpreter, target: *promise.Promise, failure: value.HostError) value.HostError!void {
    if (failure != error.Throw) return failure;
    const reason = self.exception;
    self.exception = Value.undef();
    try promise.reject(self, target, reason);
}

fn stableBufferSource(self: *Interpreter, input: Value) value.HostError!Value {
    const copy = try copyBufferSource(self, input);
    defer copy.deinit();
    const stable = try self.makeArrayBuffer(copy.bytes.len);
    @memcpy(stable.arrayBuffer().?.bytes(), copy.bytes);
    return Value.obj(stable);
}

fn queueAsyncJob(
    self: *Interpreter,
    native: value.NativeFn,
    descriptor: *AsyncDescriptor,
    elements: []const Value,
) value.HostError!void {
    const root_mark = self.gc_temp_roots.items.len;
    defer self.restoreTempRoots(root_mark);
    const elems_mark = try self.pushTempRootSlice(elements);
    const job = try gc.allocObj(self.arena);
    job.* = .{ .native = native, .private_data = descriptor };
    const job_root = try self.pushTempRoot(Value.obj(job));
    for (elements, 0..) |element, i| {
        const live_job = self.tempRoot(job_root, Value.obj(job)).asObj();
        const live_elem = self.tempRoot(elems_mark + i, element);
        try live_job.appendInternalElement(self.arena, live_elem);
        gc.barrierValueFrom(live_job, live_elem);
    }
    try promise.enqueueCallback(self, self.tempRoot(job_root, Value.obj(job)));
}

fn asyncCompile(ctx: *anyopaque, _: Value, args: []const Value) value.HostError!Value {
    const self = activeInterpreter(ctx);
    const descriptor: *AsyncDescriptor = @ptrCast(@alignCast(self.active_native.?.private_data.?));
    const root_mark = self.gc_temp_roots.items.len;
    defer self.restoreTempRoots(root_mark);
    const input = if (args.len > 0) args[0] else Value.undef();
    const input_root = try self.pushTempRoot(input);
    const promise_object = try promise.newPromise(self);
    const promise_root = try self.pushTempRoot(Value.obj(promise_object));
    const stable = stableBufferSource(self, self.tempRoot(input_root, input)) catch |failure| {
        const live_promise = self.tempRoot(promise_root, Value.obj(promise_object));
        try rejectAsyncFailure(self, promise.promiseOf(live_promise).?, failure);
        return self.tempRoot(promise_root, Value.obj(promise_object));
    };
    const stable_root = try self.pushTempRoot(stable);
    try queueAsyncJob(self, asyncCompileJob, descriptor, &.{
        self.tempRoot(promise_root, Value.obj(promise_object)),
        self.tempRoot(stable_root, stable),
    });
    return self.tempRoot(promise_root, Value.obj(promise_object));
}

fn asyncCompileJob(ctx: *anyopaque, _: Value, _: []const Value) value.HostError!Value {
    const self = activeInterpreter(ctx);
    const job = self.active_native.?;
    const descriptor: *AsyncDescriptor = @ptrCast(@alignCast(job.private_data.?));
    const root_mark = self.gc_temp_roots.items.len;
    defer self.restoreTempRoots(root_mark);
    const target_val = job.elementAt(0).?;
    const target_root = try self.pushTempRoot(target_val);
    const result = compileModuleObject(self, job.elementAt(1).?, descriptor.module, descriptor.module.proto) catch |failure| {
        const target = promise.promiseOf(self.tempRoot(target_root, target_val)).?;
        try rejectAsyncFailure(self, target, failure);
        return Value.undef();
    };
    const target = promise.promiseOf(self.tempRoot(target_root, target_val)).?;
    try promise.resolve(self, target, result);
    return Value.undef();
}

fn asyncInstantiate(ctx: *anyopaque, _: Value, args: []const Value) value.HostError!Value {
    const self = activeInterpreter(ctx);
    const descriptor: *AsyncDescriptor = @ptrCast(@alignCast(self.active_native.?.private_data.?));
    const root_mark = self.gc_temp_roots.items.len;
    defer self.restoreTempRoots(root_mark);
    const source = if (args.len > 0) args[0] else Value.undef();
    const imports = if (args.len > 1) args[1] else Value.undef();
    const source_root = try self.pushTempRoot(source);
    const imports_root = try self.pushTempRoot(imports);
    const promise_object = try promise.newPromise(self);
    const promise_root = try self.pushTempRoot(Value.obj(promise_object));
    const live_source = self.tempRoot(source_root, source);
    const live_imports = self.tempRoot(imports_root, imports);
    if (live_source.isObject() and live_source.asObj().wasmModule() != null) {
        if (!live_imports.isUndefined() and languageObject(live_imports) == null) {
            const failure = self.throwError("TypeError", "WebAssembly imports must be an object");
            const live_promise = self.tempRoot(promise_root, Value.obj(promise_object));
            try rejectAsyncFailure(self, promise.promiseOf(live_promise).?, failure);
            return self.tempRoot(promise_root, Value.obj(promise_object));
        }
        try queueAsyncJob(self, asyncInstantiateModuleJob, descriptor, &.{
            self.tempRoot(promise_root, Value.obj(promise_object)),
            self.tempRoot(source_root, source),
            self.tempRoot(imports_root, imports),
        });
        return self.tempRoot(promise_root, Value.obj(promise_object));
    }
    const stable = stableBufferSource(self, live_source) catch |failure| {
        const live_promise = self.tempRoot(promise_root, Value.obj(promise_object));
        try rejectAsyncFailure(self, promise.promiseOf(live_promise).?, failure);
        return self.tempRoot(promise_root, Value.obj(promise_object));
    };
    const stable_root = try self.pushTempRoot(stable);
    const live_imports_after = self.tempRoot(imports_root, imports);
    if (!live_imports_after.isUndefined() and languageObject(live_imports_after) == null) {
        const failure = self.throwError("TypeError", "WebAssembly imports must be an object");
        const live_promise = self.tempRoot(promise_root, Value.obj(promise_object));
        try rejectAsyncFailure(self, promise.promiseOf(live_promise).?, failure);
        return self.tempRoot(promise_root, Value.obj(promise_object));
    }
    try queueAsyncJob(self, asyncInstantiateBytesJob, descriptor, &.{
        self.tempRoot(promise_root, Value.obj(promise_object)),
        self.tempRoot(stable_root, stable),
        self.tempRoot(imports_root, imports),
    });
    return self.tempRoot(promise_root, Value.obj(promise_object));
}

fn asyncInstantiateModuleJob(ctx: *anyopaque, _: Value, _: []const Value) value.HostError!Value {
    const self = activeInterpreter(ctx);
    const job = self.active_native.?;
    const descriptor: *AsyncDescriptor = @ptrCast(@alignCast(job.private_data.?));
    const root_mark = self.gc_temp_roots.items.len;
    defer self.restoreTempRoots(root_mark);
    const target_val = job.elementAt(0).?;
    const target_root = try self.pushTempRoot(target_val);
    const instance = instantiateModuleObject(
        self,
        job.elementAt(1).?,
        job.elementAt(2).?,
        descriptor.instance,
        descriptor.instance.proto,
    ) catch |failure| {
        const target = promise.promiseOf(self.tempRoot(target_root, target_val)).?;
        try rejectAsyncFailure(self, target, failure);
        return Value.undef();
    };
    const target = promise.promiseOf(self.tempRoot(target_root, target_val)).?;
    try promise.resolve(self, target, instance);
    return Value.undef();
}

fn asyncInstantiateBytesJob(ctx: *anyopaque, _: Value, _: []const Value) value.HostError!Value {
    const self = activeInterpreter(ctx);
    const job = self.active_native.?;
    const descriptor: *AsyncDescriptor = @ptrCast(@alignCast(job.private_data.?));
    const root_mark = self.gc_temp_roots.items.len;
    defer self.restoreTempRoots(root_mark);
    const job_root = try self.pushTempRoot(Value.obj(job));
    const target_val = job.elementAt(0).?;
    const target_root = try self.pushTempRoot(target_val);
    const module = compileModuleObject(self, job.elementAt(1).?, descriptor.module, descriptor.module.proto) catch |failure| {
        const target = promise.promiseOf(self.tempRoot(target_root, target_val)).?;
        try rejectAsyncFailure(self, target, failure);
        return Value.undef();
    };
    const module_root = try self.pushTempRoot(module);
    const live_job = self.tempRoot(job_root, Value.obj(job)).asObj();
    const instance = instantiateModuleObject(
        self,
        self.tempRoot(module_root, module),
        live_job.elementAt(2).?,
        descriptor.instance,
        descriptor.instance.proto,
    ) catch |failure| {
        const target = promise.promiseOf(self.tempRoot(target_root, target_val)).?;
        try rejectAsyncFailure(self, target, failure);
        return Value.undef();
    };
    const instance_root = try self.pushTempRoot(instance);
    const result = try self.newObject();
    const result_root = try self.pushTempRoot(result);
    try self.setProp(self.tempRoot(result_root, result).asObj(), "module", self.tempRoot(module_root, module));
    try self.setProp(self.tempRoot(result_root, result).asObj(), "instance", self.tempRoot(instance_root, instance));
    const target = promise.promiseOf(self.tempRoot(target_root, target_val)).?;
    try promise.resolve(self, target, self.tempRoot(result_root, result));
    return Value.undef();
}

const StreamingMode = enum { compile, instantiate };

const WasmStreamingSink = struct {
    store: *context.Context,
    handle: ?*anyopaque,
    callbacks: interpreter.ReadableStreamByteSink,
};

fn wasmStreamingSinkWrite(raw: *anyopaque, self: *Interpreter, bytes: []const u8) value.HostError!void {
    const sink: *WasmStreamingSink = @ptrCast(@alignCast(raw));
    switch (addStreamingCompilerBytes(sink.handle, bytes.ptr, bytes.len)) {
        .ok => {},
        .out_of_memory, .overflow => return error.OutOfMemory,
        else => return self.throwError("TypeError", "WebAssembly streaming compiler rejected a body chunk"),
    }
}

fn wasmStreamingSinkAbort(raw: *anyopaque) void {
    const sink: *WasmStreamingSink = @ptrCast(@alignCast(raw));
    const handle = sink.handle orelse return;
    sink.handle = null;
    _ = releaseStreamingCompiler(sink.store, handle);
}

fn wasmStreamingSinkFinish(raw: *anyopaque, self: *Interpreter) value.HostError!Value {
    const sink: *WasmStreamingSink = @ptrCast(@alignCast(raw));
    const handle = sink.handle orelse return self.throwError("TypeError", "WebAssembly streaming compiler is unavailable");
    defer {
        if (sink.handle != null) {
            sink.handle = null;
            _ = releaseStreamingCompiler(sink.store, handle);
        }
    }
    var required: usize = 0;
    const query = finalizeStreamingCompiler(sink.store, handle, null, 0, &required);
    if (query != .ok and query != .buffer_too_small)
        return self.throwError("TypeError", "WebAssembly streaming compiler failed to finalize");
    const stable = try self.makeArrayBuffer(required);
    const bytes = stable.arrayBuffer().?.bytes();
    var written: usize = 0;
    const status = finalizeStreamingCompiler(sink.store, handle, bytes.ptr, bytes.len, &written);
    if (status != .ok or written != bytes.len)
        return self.throwError("TypeError", "WebAssembly streaming compiler produced an invalid byte snapshot");
    return Value.obj(stable);
}

fn createWasmStreamingSink(self: *Interpreter) value.HostError!*WasmStreamingSink {
    const store = try storeFor(self);
    const handle = createStreamingCompiler(store) orelse return error.OutOfMemory;
    const sink = self.arena.create(WasmStreamingSink) catch {
        _ = releaseStreamingCompiler(store, handle);
        return error.OutOfMemory;
    };
    sink.* = .{
        .store = store,
        .handle = handle,
        .callbacks = undefined,
    };
    sink.callbacks = .{
        .context = sink,
        .write = wasmStreamingSinkWrite,
        .finish = wasmStreamingSinkFinish,
        .abort = wasmStreamingSinkAbort,
    };
    return sink;
}

fn streamingHandler(self: *Interpreter, native: value.NativeFn, descriptor: *AsyncDescriptor, name: []const u8) value.HostError!Value {
    const root_mark = self.gc_temp_roots.items.len;
    defer self.restoreTempRoots(root_mark);
    const handler = try gc.allocObj(self.arena);
    handler.* = .{ .native = native, .private_data = @ptrCast(descriptor) };
    const handler_root = try self.pushTempRoot(Value.obj(handler));
    try interpreter.installNativeProps(self.arena, self.root_shape, self.tempRoot(handler_root, Value.obj(handler)).asObj(), name, 2);
    return self.tempRoot(handler_root, Value.obj(handler));
}

fn streamingState(args: []const Value) ?*Object {
    if (args.len < 2 or !args[1].isObject()) return null;
    return args[1].asObj();
}

fn streamingOutput(state: *Object) ?*promise.Promise {
    const output = state.elementAt(0) orelse return null;
    return promise.promiseOf(output);
}

fn rejectStreamingState(self: *Interpreter, state: *Object, reason: Value) value.HostError!void {
    if (streamingOutput(state)) |output| try promise.reject(self, output, reason);
}

fn rejectStreamingFailure(self: *Interpreter, state: *Object, failure: value.HostError) value.HostError!void {
    if (failure != error.Throw) return failure;
    const reason = self.exception;
    self.exception = Value.undef();
    try rejectStreamingState(self, state, reason);
}

fn streamingRejected(ctx: *anyopaque, _: Value, args: []const Value) value.HostError!Value {
    const self = activeInterpreter(ctx);
    const state = streamingState(args) orelse return Value.undef();
    try rejectStreamingState(self, state, if (args.len > 0) args[0] else Value.undef());
    return Value.undef();
}

fn streamingBodyFulfilled(ctx: *anyopaque, _: Value, args: []const Value) value.HostError!Value {
    const self = activeInterpreter(ctx);
    const state = streamingState(args) orelse return Value.undef();
    const descriptor: *AsyncDescriptor = @ptrCast(@alignCast(self.active_native.?.private_data.?));
    const root_mark = self.gc_temp_roots.items.len;
    defer self.restoreTempRoots(root_mark);
    const state_root = try self.pushTempRoot(Value.obj(state));
    const stable = if (args.len > 0) args[0] else Value.undef();
    const stable_root = try self.pushTempRoot(stable);
    if (!stable.isObject() or stable.asObj().arrayBuffer() == null) {
        const reason = try self.makeError("TypeError", "WebAssembly streaming compiler did not produce an ArrayBuffer");
        try rejectStreamingState(self, self.tempRoot(state_root, Value.obj(state)).asObj(), reason);
        return Value.undef();
    }
    const live_state = self.tempRoot(state_root, Value.obj(state)).asObj();
    const output = live_state.elementAt(0) orelse return Value.undef();
    const mode_value = live_state.elementAt(2) orelse Value.undef();
    if (mode_value.toBoolean()) {
        const imports = live_state.elementAt(1) orelse Value.undef();
        try queueAsyncJob(self, asyncInstantiateBytesJob, descriptor, &.{ output, self.tempRoot(stable_root, stable), imports });
    } else {
        try queueAsyncJob(self, asyncCompileJob, descriptor, &.{ output, self.tempRoot(stable_root, stable) });
    }
    return Value.undef();
}

fn streamingSourceFulfilled(ctx: *anyopaque, _: Value, args: []const Value) value.HostError!Value {
    const self = activeInterpreter(ctx);
    const state = streamingState(args) orelse return Value.undef();
    const descriptor: *AsyncDescriptor = @ptrCast(@alignCast(self.active_native.?.private_data.?));
    const root_mark = self.gc_temp_roots.items.len;
    defer self.restoreTempRoots(root_mark);
    const state_root = try self.pushTempRoot(Value.obj(state));
    const arg0 = if (args.len > 0) args[0] else Value.undef();
    const arg0_root = try self.pushTempRoot(arg0);
    const sink = createWasmStreamingSink(self) catch |failure| {
        try rejectStreamingFailure(self, self.tempRoot(state_root, Value.obj(state)).asObj(), failure);
        return Value.undef();
    };
    var sink_adopted = false;
    errdefer if (!sink_adopted) wasmStreamingSinkAbort(sink);
    const body = interpreter.wasmStreamingResponseToSink(self, self.tempRoot(arg0_root, arg0), &sink.callbacks) catch |failure| {
        sink_adopted = true;
        wasmStreamingSinkAbort(sink);
        try rejectStreamingFailure(self, self.tempRoot(state_root, Value.obj(state)).asObj(), failure);
        return Value.undef();
    };
    const body_root = try self.pushTempRoot(body);
    if (promise.promiseOf(body) == null) {
        sink_adopted = true;
        wasmStreamingSinkAbort(sink);
        const reason = try self.makeError("TypeError", "WebAssembly streaming body conversion did not return a Promise");
        try rejectStreamingState(self, self.tempRoot(state_root, Value.obj(state)).asObj(), reason);
        return Value.undef();
    }
    const fulfilled = try streamingHandler(self, streamingBodyFulfilled, descriptor, "WebAssembly streaming body fulfilled");
    const fulfilled_root = try self.pushTempRoot(fulfilled);
    const rejected = try streamingHandler(self, streamingRejected, descriptor, "WebAssembly streaming body rejected");
    const rejected_root = try self.pushTempRoot(rejected);
    const body_promise = promise.promiseOf(self.tempRoot(body_root, body)).?;
    try promise.performThenDetached(
        self,
        body_promise,
        self.tempRoot(fulfilled_root, fulfilled),
        self.tempRoot(rejected_root, rejected),
        self.tempRoot(state_root, Value.obj(state)),
    );
    sink_adopted = true;
    return Value.undef();
}

fn asyncStreaming(self: *Interpreter, descriptor: *AsyncDescriptor, args: []const Value, mode: StreamingMode) value.HostError!Value {
    const root_mark = self.gc_temp_roots.items.len;
    defer self.restoreTempRoots(root_mark);
    const raw_source = if (args.len > 0) args[0] else Value.undef();
    const raw_imports = if (args.len > 1) args[1] else Value.undef();
    const raw_source_root = try self.pushTempRoot(raw_source);
    const raw_imports_root = try self.pushTempRoot(raw_imports);
    const output = try promise.newPromise(self);
    const output_root = try self.pushTempRoot(Value.obj(output));
    // WebAssembly Web API: `instantiateStreaming` validates `importObject`
    // eagerly before awaiting the response promise (#228).
    const live_imports = self.tempRoot(raw_imports_root, raw_imports);
    if (mode == .instantiate and !live_imports.isUndefined() and languageObject(live_imports) == null) {
        const failure = self.throwError("TypeError", "WebAssembly imports must be an object");
        const live_output = self.tempRoot(output_root, Value.obj(output));
        try rejectAsyncFailure(self, promise.promiseOf(live_output).?, failure);
        return self.tempRoot(output_root, Value.obj(output));
    }
    const state = try gc.allocObj(self.arena);
    state.* = .{ .proto = null, .proto_explicit_null = true };
    const state_root = try self.pushTempRoot(Value.obj(state));
    {
        const live_state = self.tempRoot(state_root, Value.obj(state)).asObj();
        const live_output = self.tempRoot(output_root, Value.obj(output));
        try live_state.appendInternalElement(self.arena, live_output);
        gc.barrierValueFrom(live_state, live_output);
    }
    {
        const live_state = self.tempRoot(state_root, Value.obj(state)).asObj();
        const live_imp = self.tempRoot(raw_imports_root, raw_imports);
        try live_state.appendInternalElement(self.arena, live_imp);
        gc.barrierValueFrom(live_state, live_imp);
    }
    try self.tempRoot(state_root, Value.obj(state)).asObj().appendInternalElement(self.arena, Value.boolVal(mode == .instantiate));
    const source = interpreter.promiseResolveValue(self, self.tempRoot(raw_source_root, raw_source)) catch |failure| {
        const live_output = self.tempRoot(output_root, Value.obj(output));
        try rejectAsyncFailure(self, promise.promiseOf(live_output).?, failure);
        return self.tempRoot(output_root, Value.obj(output));
    };
    const source_root = try self.pushTempRoot(source);
    const fulfilled = try streamingHandler(self, streamingSourceFulfilled, descriptor, "WebAssembly streaming source fulfilled");
    const fulfilled_root = try self.pushTempRoot(fulfilled);
    const rejected = try streamingHandler(self, streamingRejected, descriptor, "WebAssembly streaming source rejected");
    const rejected_root = try self.pushTempRoot(rejected);
    const source_promise = promise.promiseOf(self.tempRoot(source_root, source)).?;
    try promise.performThenDetached(
        self,
        source_promise,
        self.tempRoot(fulfilled_root, fulfilled),
        self.tempRoot(rejected_root, rejected),
        self.tempRoot(state_root, Value.obj(state)),
    );
    return self.tempRoot(output_root, Value.obj(output));
}

fn asyncCompileStreaming(ctx: *anyopaque, _: Value, args: []const Value) value.HostError!Value {
    const self = activeInterpreter(ctx);
    const descriptor: *AsyncDescriptor = @ptrCast(@alignCast(self.active_native.?.private_data.?));
    return asyncStreaming(self, descriptor, args, .compile);
}

fn asyncInstantiateStreaming(ctx: *anyopaque, _: Value, args: []const Value) value.HostError!Value {
    const self = activeInterpreter(ctx);
    const descriptor: *AsyncDescriptor = @ptrCast(@alignCast(self.active_native.?.private_data.?));
    return asyncStreaming(self, descriptor, args, .instantiate);
}

fn traceModuleDescriptor(desc: *ModuleDescriptor, v: anytype) void {
    v.mark(desc.proto);
    v.mark(desc.compile_error_proto);
}

fn relocateModuleDescriptor(desc: *ModuleDescriptor, v: anytype) void {
    gc_relocation.rewriteRequiredSlot(v, Object, &desc.proto);
    gc_relocation.rewriteRequiredSlot(v, Object, &desc.compile_error_proto);
}

fn traceInstanceDescriptor(desc: *InstanceDescriptor, v: anytype) void {
    v.mark(desc.proto);
    v.mark(desc.roots);
    v.mark(desc.function_proto);
    v.mark(desc.memory_proto);
    v.mark(desc.table_proto);
    v.mark(desc.global_proto);
    v.mark(desc.tag_proto);
    v.mark(desc.exception_proto);
    v.mark(desc.link_error_proto);
    v.mark(desc.runtime_error_proto);
}

fn relocateInstanceDescriptor(desc: *InstanceDescriptor, v: anytype) void {
    gc_relocation.rewriteRequiredSlot(v, Object, &desc.proto);
    gc_relocation.rewriteRequiredSlot(v, Object, &desc.roots);
    gc_relocation.rewriteRequiredSlot(v, Object, &desc.function_proto);
    gc_relocation.rewriteRequiredSlot(v, Object, &desc.memory_proto);
    gc_relocation.rewriteRequiredSlot(v, Object, &desc.table_proto);
    gc_relocation.rewriteRequiredSlot(v, Object, &desc.global_proto);
    gc_relocation.rewriteRequiredSlot(v, Object, &desc.tag_proto);
    gc_relocation.rewriteRequiredSlot(v, Object, &desc.exception_proto);
    gc_relocation.rewriteRequiredSlot(v, Object, &desc.link_error_proto);
    gc_relocation.rewriteRequiredSlot(v, Object, &desc.runtime_error_proto);
}

fn isAsyncDescriptorNative(nf: value.NativeFn) bool {
    return nf == asyncCompile or
        nf == asyncInstantiate or
        nf == asyncCompileStreaming or
        nf == asyncInstantiateStreaming or
        nf == asyncCompileJob or
        nf == asyncInstantiateModuleJob or
        nf == asyncInstantiateBytesJob or
        nf == streamingBodyFulfilled or
        nf == streamingSourceFulfilled or
        nf == streamingRejected;
}

pub fn traceNativePrivateData(o: *Object, v: anytype) void {
    const nf = o.native orelse return;
    if (nf == wasmExportCall) {
        if (o.wasmFunction()) |state| if (state.func) |raw| {
            const owner: *FunctionOwner = @ptrCast(@alignCast(raw));
            v.mark(owner.runtime_error_proto);
        };
        return;
    }
    const pd = o.private_data orelse return;
    if (nf == jsTagGetter) {
        v.mark(@as(*Object, @ptrCast(@alignCast(pd))));
        return;
    }
    if (nf == errorConstructor) {
        const desc: *ErrorDescriptor = @ptrCast(@alignCast(pd));
        v.mark(desc.proto);
        return;
    }
    if (nf == moduleConstructor) {
        traceModuleDescriptor(@ptrCast(@alignCast(pd)), v);
        return;
    }
    if (nf == memoryConstructor) {
        const desc: *MemoryDescriptor = @ptrCast(@alignCast(pd));
        v.mark(desc.proto);
        return;
    }
    if (nf == tableConstructor) {
        const desc: *TableDescriptor = @ptrCast(@alignCast(pd));
        v.mark(desc.proto);
        return;
    }
    if (nf == globalConstructor) {
        const desc: *GlobalDescriptor = @ptrCast(@alignCast(pd));
        v.mark(desc.proto);
        return;
    }
    if (nf == tagConstructor) {
        const desc: *TagDescriptor = @ptrCast(@alignCast(pd));
        v.mark(desc.proto);
        return;
    }
    if (nf == exceptionConstructor) {
        const desc: *ExceptionDescriptor = @ptrCast(@alignCast(pd));
        v.mark(desc.proto);
        return;
    }
    if (nf == instanceConstructor) {
        traceInstanceDescriptor(@ptrCast(@alignCast(pd)), v);
        return;
    }
    if (isAsyncDescriptorNative(nf)) {
        const desc: *AsyncDescriptor = @ptrCast(@alignCast(pd));
        traceModuleDescriptor(desc.module, v);
        traceInstanceDescriptor(desc.instance, v);
    }
}

pub fn relocateNativePrivateData(o: *Object, v: anytype) void {
    const nf = o.native orelse return;
    if (nf == wasmExportCall) {
        if (o.wasmFunction()) |state| if (state.func) |raw| {
            const owner: *FunctionOwner = @ptrCast(@alignCast(raw));
            gc_relocation.rewriteRequiredSlot(v, Object, &owner.runtime_error_proto);
        };
        return;
    }
    const pd = o.private_data orelse return;
    if (nf == jsTagGetter) {
        gc_relocation.rewriteOptionalSlot(v, anyopaque, &o.private_data);
        return;
    }
    if (nf == errorConstructor) {
        const desc: *ErrorDescriptor = @ptrCast(@alignCast(pd));
        gc_relocation.rewriteRequiredSlot(v, Object, &desc.proto);
        return;
    }
    if (nf == moduleConstructor) {
        relocateModuleDescriptor(@ptrCast(@alignCast(pd)), v);
        return;
    }
    if (nf == memoryConstructor) {
        const desc: *MemoryDescriptor = @ptrCast(@alignCast(pd));
        gc_relocation.rewriteRequiredSlot(v, Object, &desc.proto);
        return;
    }
    if (nf == tableConstructor) {
        const desc: *TableDescriptor = @ptrCast(@alignCast(pd));
        gc_relocation.rewriteRequiredSlot(v, Object, &desc.proto);
        return;
    }
    if (nf == globalConstructor) {
        const desc: *GlobalDescriptor = @ptrCast(@alignCast(pd));
        gc_relocation.rewriteRequiredSlot(v, Object, &desc.proto);
        return;
    }
    if (nf == tagConstructor) {
        const desc: *TagDescriptor = @ptrCast(@alignCast(pd));
        gc_relocation.rewriteRequiredSlot(v, Object, &desc.proto);
        return;
    }
    if (nf == exceptionConstructor) {
        const desc: *ExceptionDescriptor = @ptrCast(@alignCast(pd));
        gc_relocation.rewriteRequiredSlot(v, Object, &desc.proto);
        return;
    }
    if (nf == instanceConstructor) {
        relocateInstanceDescriptor(@ptrCast(@alignCast(pd)), v);
        return;
    }
    if (isAsyncDescriptorNative(nf)) {
        const desc: *AsyncDescriptor = @ptrCast(@alignCast(pd));
        relocateModuleDescriptor(desc.module, v);
        relocateInstanceDescriptor(desc.instance, v);
    }
}

pub fn installWebAssembly(env: *Environment, rs: *Shape) value.HostError!void {
    const object_ctor = env.get("Object").?.asObj();
    const object_proto = object_ctor.getOwn("prototype").?.asObj();
    const function_proto = env.get("Function").?.asObj().getOwn("prototype").?.asObj();
    const error_ctor = env.get("Error").?.asObj();
    const error_proto = error_ctor.getOwn("prototype").?.asObj();
    const namespace = try gc.allocObj(env.arena);
    namespace.* = .{ .proto = object_proto };

    var compile_error_proto: *Object = undefined;
    var link_error_proto: *Object = undefined;
    var runtime_error_proto: *Object = undefined;
    for ([_][]const u8{ "CompileError", "LinkError", "RuntimeError" }) |name| {
        // Wasm JS API §5.1.1: CompileError/LinkError/RuntimeError constructors
        // inherit from `%Error%` (not `%Function.prototype%`, #290).
        const pair = try constructorPair(env, rs, name, 1, errorConstructor, error_proto, error_ctor);
        try setData(env.arena, rs, pair.proto, "name", try Value.strAlloc(env.arena, name), .{ .writable = true, .enumerable = false, .configurable = true });
        try setData(env.arena, rs, pair.proto, "message", Value.str(""), .{ .writable = true, .enumerable = false, .configurable = true });
        const descriptor = try env.arena.create(ErrorDescriptor);
        descriptor.* = .{ .name = name, .proto = pair.proto };
        pair.ctor.private_data = descriptor;
        try setData(env.arena, rs, namespace, name, Value.obj(pair.ctor), .{ .writable = true, .enumerable = false, .configurable = true });
        if (std.mem.eql(u8, name, "CompileError")) compile_error_proto = pair.proto;
        if (std.mem.eql(u8, name, "LinkError")) link_error_proto = pair.proto;
        if (std.mem.eql(u8, name, "RuntimeError")) runtime_error_proto = pair.proto;
    }

    const module_pair = try constructorPair(env, rs, "Module", 1, moduleConstructor, object_proto, function_proto);
    const module_descriptor = try env.arena.create(ModuleDescriptor);
    module_descriptor.* = .{ .proto = module_pair.proto, .compile_error_proto = compile_error_proto };
    module_pair.ctor.private_data = module_descriptor;
    try installMethod(env.arena, rs, module_pair.ctor, "imports", 1, moduleImports);
    try installMethod(env.arena, rs, module_pair.ctor, "exports", 1, moduleExports);
    try installMethod(env.arena, rs, module_pair.ctor, "customSections", 2, moduleCustomSections);
    try setData(env.arena, rs, namespace, "Module", Value.obj(module_pair.ctor), .{ .writable = true, .enumerable = false, .configurable = true });

    const memory_pair = try constructorPair(env, rs, "Memory", 1, memoryConstructor, object_proto, function_proto);
    const memory_descriptor = try env.arena.create(MemoryDescriptor);
    memory_descriptor.* = .{ .proto = memory_pair.proto };
    memory_pair.ctor.private_data = memory_descriptor;
    try installAccessor(env.arena, rs, memory_pair.proto, "buffer", memoryBufferGetter, null);
    try installMethod(env.arena, rs, memory_pair.proto, "grow", 1, memoryGrow);
    try setData(env.arena, rs, namespace, "Memory", Value.obj(memory_pair.ctor), .{ .writable = true, .enumerable = false, .configurable = true });

    const table_pair = try constructorPair(env, rs, "Table", 1, tableConstructor, object_proto, function_proto);
    const table_descriptor = try env.arena.create(TableDescriptor);
    table_descriptor.* = .{ .proto = table_pair.proto };
    table_pair.ctor.private_data = table_descriptor;
    try installAccessor(env.arena, rs, table_pair.proto, "length", tableLengthGetter, null);
    try installMethod(env.arena, rs, table_pair.proto, "get", 1, tableGet);
    try installMethod(env.arena, rs, table_pair.proto, "set", 2, tableSet);
    try installMethod(env.arena, rs, table_pair.proto, "grow", 1, tableGrow);
    try setData(env.arena, rs, namespace, "Table", Value.obj(table_pair.ctor), .{ .writable = true, .enumerable = false, .configurable = true });

    const global_pair = try constructorPair(env, rs, "Global", 1, globalConstructor, object_proto, function_proto);
    const global_descriptor = try env.arena.create(GlobalDescriptor);
    global_descriptor.* = .{ .proto = global_pair.proto };
    global_pair.ctor.private_data = global_descriptor;
    try installAccessor(env.arena, rs, global_pair.proto, "value", globalValueGetter, globalValueSetter);
    try installMethod(env.arena, rs, global_pair.proto, "valueOf", 0, globalValueOf);
    try setData(env.arena, rs, namespace, "Global", Value.obj(global_pair.ctor), .{ .writable = true, .enumerable = false, .configurable = true });

    const tag_pair = try constructorPair(env, rs, "Tag", 1, tagConstructor, object_proto, function_proto);
    const tag_descriptor = try env.arena.create(TagDescriptor);
    tag_descriptor.* = .{ .proto = tag_pair.proto };
    tag_pair.ctor.private_data = tag_descriptor;
    try installMethod(env.arena, rs, tag_pair.proto, "type", 0, tagType);
    try tag_pair.proto.setAttr(env.arena, "type", .{ .writable = true, .enumerable = true, .configurable = true });
    try setData(env.arena, rs, namespace, "Tag", Value.obj(tag_pair.ctor), .{ .writable = true, .enumerable = false, .configurable = true });

    // The built-in JS-exception tag has the proposal-fixed `(externref) -> ()`
    // type. Its native identity lives in the realm arena and is never exposed
    // through the Tag constructor, so it cannot be confused with a fresh tag.
    const js_tag_native = try env.arena.create(exec.TagInst);
    js_tag_native.* = .{ .type = .{ .params = &.{.externref}, .results = &.{} } };
    const js_tag = try gc.allocObj(env.arena);
    js_tag.* = .{ .proto = tag_pair.proto };
    const js_tag_state = try js_tag.wasmTagState(env.arena);
    js_tag_state.tag = @ptrCast(js_tag_native);
    const js_tag_getter = try gc.allocObj(env.arena);
    js_tag_getter.* = .{ .native = jsTagGetter, .private_data = @ptrCast(js_tag) };
    try interpreter.installNativeProps(env.arena, rs, js_tag_getter, "get JSTag", 0);
    try namespace.setAccessor(env.arena, "JSTag", Value.obj(js_tag_getter), null);
    try namespace.setAttr(env.arena, "JSTag", .{ .enumerable = true, .configurable = true });

    const exception_pair = try constructorPair(env, rs, "Exception", 2, exceptionConstructor, object_proto, function_proto);
    const exception_descriptor = try env.arena.create(ExceptionDescriptor);
    exception_descriptor.* = .{ .proto = exception_pair.proto, .js_tag = js_tag_native };
    exception_pair.ctor.private_data = exception_descriptor;
    try installMethod(env.arena, rs, exception_pair.proto, "getArg", 2, exceptionGetArg);
    try installMethod(env.arena, rs, exception_pair.proto, "is", 1, exceptionIs);
    try installAccessor(env.arena, rs, exception_pair.proto, "stack", exceptionStackGetter, null);
    try exception_pair.proto.setAttr(env.arena, "getArg", .{ .writable = true, .enumerable = true, .configurable = true });
    try exception_pair.proto.setAttr(env.arena, "is", .{ .writable = true, .enumerable = true, .configurable = true });
    try exception_pair.proto.setAttr(env.arena, "stack", .{ .enumerable = true, .configurable = true });
    try setData(env.arena, rs, namespace, "Exception", Value.obj(exception_pair.ctor), .{ .writable = true, .enumerable = false, .configurable = true });

    const instance_pair = try constructorPair(env, rs, "Instance", 1, instanceConstructor, object_proto, function_proto);
    const instance_roots = try gc.allocObj(env.arena);
    instance_roots.* = .{};
    try namespace.appendInternalElement(env.arena, Value.obj(instance_roots));
    const instance_descriptor = try env.arena.create(InstanceDescriptor);
    instance_descriptor.* = .{
        .proto = instance_pair.proto,
        .roots = instance_roots,
        .function_proto = function_proto,
        .memory_proto = memory_pair.proto,
        .table_proto = table_pair.proto,
        .global_proto = global_pair.proto,
        .tag_proto = tag_pair.proto,
        .exception_proto = exception_pair.proto,
        .js_tag = js_tag_native,
        .link_error_proto = link_error_proto,
        .runtime_error_proto = runtime_error_proto,
    };
    instance_pair.ctor.private_data = instance_descriptor;
    try installAccessor(env.arena, rs, instance_pair.proto, "exports", instanceExportsGetter, null);
    try setData(env.arena, rs, namespace, "Instance", Value.obj(instance_pair.ctor), .{ .writable = true, .enumerable = false, .configurable = true });

    const async_descriptor = try env.arena.create(AsyncDescriptor);
    async_descriptor.* = .{ .module = module_descriptor, .instance = instance_descriptor };
    try installMethodWithData(env.arena, rs, namespace, "compile", 1, asyncCompile, async_descriptor);
    try installMethodWithData(env.arena, rs, namespace, "instantiate", 1, asyncInstantiate, async_descriptor);
    try installMethodWithData(env.arena, rs, namespace, "compileStreaming", 1, asyncCompileStreaming, async_descriptor);
    try installMethodWithData(env.arena, rs, namespace, "instantiateStreaming", 1, asyncInstantiateStreaming, async_descriptor);
    try installMethod(env.arena, rs, namespace, "validate", 1, validate);

    if (env.get("Symbol")) |symbol| if (symbol.isObject()) {
        if (symbol.asObj().getOwn("toStringTag")) |tag| if (tag.isObject()) {
            const key = tag.asObj().symbolKey();
            try setData(env.arena, rs, namespace, key, Value.str("WebAssembly"), .{ .writable = false, .enumerable = false, .configurable = true });
            try setData(env.arena, rs, module_pair.proto, key, Value.str("WebAssembly.Module"), .{ .writable = false, .enumerable = false, .configurable = true });
            try setData(env.arena, rs, memory_pair.proto, key, Value.str("WebAssembly.Memory"), .{ .writable = false, .enumerable = false, .configurable = true });
            try setData(env.arena, rs, table_pair.proto, key, Value.str("WebAssembly.Table"), .{ .writable = false, .enumerable = false, .configurable = true });
            try setData(env.arena, rs, global_pair.proto, key, Value.str("WebAssembly.Global"), .{ .writable = false, .enumerable = false, .configurable = true });
            try setData(env.arena, rs, tag_pair.proto, key, Value.str("WebAssembly.Tag"), .{ .writable = false, .enumerable = false, .configurable = true });
            try setData(env.arena, rs, exception_pair.proto, key, Value.str("WebAssembly.Exception"), .{ .writable = false, .enumerable = false, .configurable = true });
            try setData(env.arena, rs, instance_pair.proto, key, Value.str("WebAssembly.Instance"), .{ .writable = false, .enumerable = false, .configurable = true });
        };
    };
    try env.put("WebAssembly", Value.obj(namespace));
}

pub fn installSpecHarness(env: *Environment, rs: *Shape) value.HostError!void {
    const function = try gc.allocObj(env.arena);
    function.* = .{ .native = wasmSpecInvokeBits };
    try interpreter.installNativeProps(env.arena, rs, function, "__wasmSpecInvokeBits", 1);
    try env.put("__wasmSpecInvokeBits", Value.obj(function));
}

pub fn teardownWasmStore(store: *context.Context) void {
    retireStreamingCompilers(store);
    var index = store.wasm_registry.items.len;
    while (index > 0) {
        index -= 1;
        switch (store.wasm_registry.items[index]) {
            .module => |module_ptr| decode.destroyModule(store.gpa, @ptrCast(@alignCast(module_ptr))),
            .memory => |owner_ptr| {
                const owner: *MemoryOwner = @ptrCast(@alignCast(owner_ptr));
                owner.deinit();
            },
            .global => |owner_ptr| {
                const owner: *GlobalOwner = @ptrCast(@alignCast(owner_ptr));
                owner.deinit();
            },
            .tag => |owner_ptr| {
                const owner: *TagOwner = @ptrCast(@alignCast(owner_ptr));
                owner.deinit();
            },
            .exception => |exception_ptr| exec.destroyExceptionRecord(
                store.gpa,
                @ptrCast(@alignCast(exception_ptr)),
            ),
            .table => |owner_ptr| {
                const owner: *TableOwner = @ptrCast(@alignCast(owner_ptr));
                owner.deinit();
            },
            .instance => |owner_ptr| {
                const owner: *InstanceOwner = @ptrCast(@alignCast(owner_ptr));
                owner.deinit();
            },
        }
    }
    store.wasm_registry.clearRetainingCapacity();
}

/// Reclaim native Wasm GC graphs after the host collector has finalized dead
/// exported wrappers and released their external root handles.
pub fn collectWasmGarbage(store: *context.Context) void {
    while (!store.wasm_registry_lock.tryLock()) std.atomic.spinLoopHint();
    defer store.wasm_registry_lock.unlock();
    var insts: std.ArrayListUnmanaged(*exec.Instance) = .empty;
    defer insts.deinit(store.gpa);
    var extra_roots: std.ArrayListUnmanaged(exec.ValueSlot) = .empty;
    defer extra_roots.deinit(store.gpa);
    var inst_collect_oom = false;
    for (store.wasm_registry.items) |owned| switch (owned) {
        .instance => |owner_ptr| {
            const owner: *InstanceOwner = @ptrCast(@alignCast(owner_ptr));
            insts.append(store.gpa, owner.inst) catch {
                inst_collect_oom = true;
            };
        },
        .global => |owner_ptr| {
            // Standalone WebAssembly.Global wrappers may retain WasmGC aggregates
            // not referenced by any instance (#275).
            const owner: *GlobalOwner = @ptrCast(@alignCast(owner_ptr));
            extra_roots.append(store.gpa, owner.glob.loadValue()) catch {
                inst_collect_oom = true;
            };
        },
        .table => |owner_ptr| {
            const owner: *TableOwner = @ptrCast(@alignCast(owner_ptr));
            owner.lockOwner();
            defer owner.unlockOwner();
            for (owner.retired_refs.items) |refs| owner.store.gpa.free(refs);
            owner.retired_refs.items.len = 0;
            owner.table.lockTable();
            defer owner.table.unlockTable();
            extra_roots.appendSlice(store.gpa, owner.table.elems) catch {
                inst_collect_oom = true;
            };
        },
        .exception => |exception_ptr| {
            const exn: *value.WasmException = @ptrCast(@alignCast(exception_ptr));
            extra_roots.append(store.gpa, .{ .exnref = exn }) catch {
                inst_collect_oom = true;
            };
        },
        else => {},
    };
    // Skip sweeping altogether on OOM rather than falling back to unsound
    // per-instance sweeps that break cross-instance liveness (#275).
    if (!inst_collect_oom and insts.items.len > 0) {
        _ = exec.collectGcAggregatesQuiescentStore(store.gpa, insts.items, extra_roots.items) catch {};
    }
}

test "wasm api installs errors validates and reflects Module" {
    const store = try context.Context.create(std.testing.allocator);
    defer store.destroy();
    const result = try store.evaluate(
        \\const bytes = new Uint8Array([0,97,115,109,1,0,0,0]);
        \\const m = new WebAssembly.Module(bytes);
        \\WebAssembly.validate(bytes) && !WebAssembly.validate(new Uint8Array([0])) &&
        \\m instanceof WebAssembly.Module && WebAssembly.Module.imports(m).length === 0 &&
        \\WebAssembly.Module.exports(m).length === 0 && WebAssembly.Module.customSections(m, 'x').length === 0 &&
        \\new WebAssembly.CompileError('x') instanceof Error && String(new WebAssembly.CompileError('x')) === 'CompileError: x' &&
        \\Object.getPrototypeOf(WebAssembly.CompileError.prototype) === Error.prototype &&
        \\Object.prototype.toString.call(WebAssembly) === '[object WebAssembly]' &&
        \\Object.prototype.toString.call(m) === '[object WebAssembly.Module]';
    );
    try std.testing.expect(result.isBoolean() and result.asBool());

    const boundaries = try store.evaluate(
        \\let callType = false, compileType = false;
        \\const ok = new Uint8Array([0,97,115,109,1,0,0,0]);
        \\try { WebAssembly.Module(ok); } catch (e) { callType = e instanceof TypeError; }
        \\try { new WebAssembly.Module(new Uint8Array([0])); } catch (e) { compileType = e instanceof WebAssembly.CompileError && e.message.includes('@+0'); }
        \\const custom = new WebAssembly.Module(new Uint8Array([0,97,115,109,1,0,0,0,0,4,1,120,97,98]));
        \\const sections = WebAssembly.Module.customSections(custom, 'x');
        \\callType && compileType && sections.length === 1 && sections[0].byteLength === 2;
    );
    try std.testing.expect(boundaries.isBoolean() and boundaries.asBool());
}

test "wasm api bounds temporary compilation storage without retaining modules" {
    const store = try context.Context.create(std.testing.allocator);
    defer store.destroy();
    const before = runtime_threads.snapshot().scratch.domain(.wasm_compilation);

    var denied_limits = runtime_threads.ScratchLimits{};
    denied_limits.max_domain_bytes[@backingInt(runtime_threads.ScratchKind.wasm_compilation)] = 0;
    const previous_limits = runtime_threads.setScratchLimits(denied_limits);
    var restored = false;
    defer {
        if (!restored) _ = runtime_threads.setScratchLimits(previous_limits);
    }

    const denied_module = try store.evaluate(
        \\const bytes = new Uint8Array([0,97,115,109,1,0,0,0,1,5,1,96,0,1,127,3,2,1,0,7,10,1,6,97,110,115,119,101,114,0,0,10,6,1,4,0,65,42,11]);
        \\try { new WebAssembly.Module(bytes); false; }
        \\catch (e) { e instanceof WebAssembly.CompileError && e.message.includes('out of memory'); }
    );
    try std.testing.expect(denied_module.isBoolean() and denied_module.asBool());
    try std.testing.expectError(
        error.OutOfMemory,
        store.evaluate(
            \\const validateBytes = new Uint8Array([0,97,115,109,1,0,0,0]);
            \\WebAssembly.validate(validateBytes);
        ),
    );
    const denied = runtime_threads.snapshot().scratch.domain(.wasm_compilation);
    try std.testing.expectEqual(before.policy_rejections + 2, denied.policy_rejections);
    try std.testing.expectEqual(before.current_bytes, denied.current_bytes);

    _ = runtime_threads.setScratchLimits(previous_limits);
    restored = true;
    const recovered = try store.evaluate(
        \\const recoveredBytes = new Uint8Array([0,97,115,109,1,0,0,0,1,5,1,96,0,1,127,3,2,1,0,7,10,1,6,97,110,115,119,101,114,0,0,10,6,1,4,0,65,42,11]);
        \\const recoveredModule = new WebAssembly.Module(recoveredBytes);
        \\WebAssembly.validate(recoveredBytes) && new WebAssembly.Instance(recoveredModule).exports.answer() === 42;
    );
    try std.testing.expect(recovered.isBoolean() and recovered.asBool());
    const after = runtime_threads.snapshot().scratch.domain(.wasm_compilation);
    try std.testing.expect(after.admissions > denied.admissions);
    try std.testing.expectEqual(before.current_bytes, after.current_bytes);
}

test "wasm api corpus harness invokes float functions bit-exactly" {
    const ordinary = try context.Context.create(std.testing.allocator);
    defer ordinary.destroy();
    const hidden = try ordinary.evaluate("typeof __wasmSpecInvokeBits === 'undefined'");
    try std.testing.expect(hidden.isBoolean() and hidden.asBool());

    const executable_memory = @import("../jit/executable_memory.zig");
    const policy = executable_memory.runtimePolicy();
    const native = @import("baseline.zig").supported and policy == .allow_native;
    try expectBitExactFloatCalls(native);
    if (native) {
        defer executable_memory.setRuntimePolicy(policy);
        executable_memory.setRuntimePolicy(.restricted_no_jit);
        try expectBitExactFloatCalls(false);
    }
}

fn expectBitExactFloatCalls(native: bool) !void {
    const store = try context.Context.createWithTestingOptions(std.testing.allocator, .{
        .wasm_spec_bit_exact = true,
        .profile_execution_tiers = true,
    });
    defer store.destroy();
    const work_before = runtime_threads.snapshot().work(.wasm_compilation);
    _ = try store.evaluate(
        \\var bytes = new Uint8Array([
        \\  0,97,115,109,1,0,0,0,
        \\  1,11,2,96,1,125,1,125,96,1,124,1,124,
        \\  3,3,2,0,1,
        \\  7,13,2,3,102,51,50,0,0,3,102,54,52,0,1,
        \\  10,11,2,4,0,32,0,11,4,0,32,0,11
        \\]);
        \\var exports = new WebAssembly.Instance(new WebAssembly.Module(bytes)).exports;
    );
    try expectWasmCompilationWork(work_before, 1);

    // Adaptive tiering is opt-in. By default each native function compiles
    // on first entry (#1173, #1175), then reuses its code on the next call.
    const calls = [_][]const u8{
        "__wasmSpecInvokeBits(exports.f32, '2143289345') === '2143289345'",
        "__wasmSpecInvokeBits(exports.f64, '9221120237041090561') === '9221120237041090561'",
    };
    for (calls) |call| {
        for ([_]u64{ @intFromBool(native), 0 }) |expected| {
            const before = runtime_threads.snapshot().work(.wasm_compilation);
            const result = try store.evaluate(call);
            try std.testing.expect(result.isBoolean() and result.asBool());
            try expectWasmCompilationWork(before, expected);
        }
    }
    try std.testing.expectEqual(@as(u64, 4), store.tierAttributionSnapshot().execution.count(.wasm_dispatches));
}

fn expectWasmCompilationWork(work_before: runtime_threads.InternalWorkSnapshot, expected: u64) !void {
    const work_after = runtime_threads.snapshot().work(.wasm_compilation);
    try std.testing.expectEqual(work_before.starts + expected, work_after.starts);
    try std.testing.expectEqual(work_before.completions + expected, work_after.completions);
    try std.testing.expectEqual(work_before.active, work_after.active);
    try std.testing.expectEqual(
        expected,
        work_after.host_reserved_admissions - work_before.host_reserved_admissions +
            work_after.general_slot_admissions - work_before.general_slot_admissions,
    );
}

test "wasm api corpus harness preserves raw v128 functions and globals" {
    const store = try context.Context.createWithTestingOptions(std.testing.allocator, .{
        .wasm_spec_bit_exact = true,
        .wasm_features = .{ .fixed_width_simd = true },
    });
    defer store.destroy();
    const result = try store.evaluate(
        \\var bytes = new Uint8Array([
        \\  0,97,115,109,1,0,0,0,
        \\  1,6,1,96,1,123,1,123,
        \\  3,2,1,0,
        \\  6,22,1,123,0,253,12,255,255,255,255,255,255,255,255,255,255,255,255,255,255,255,255,11,
        \\  7,9,2,1,102,0,0,1,103,3,0,
        \\  10,6,1,4,0,32,0,11
        \\]);
        \\var exports = new WebAssembly.Instance(new WebAssembly.Module(bytes)).exports;
        \\var bits = '340282366920938463463374607431768211455';
        \\let opaqueFunction = false, opaqueGlobal = false;
        \\try { exports.f(); } catch (error) { opaqueFunction = error instanceof TypeError; }
        \\try { exports.g.value; } catch (error) { opaqueGlobal = error instanceof TypeError; }
        \\__wasmSpecInvokeBits(exports.f, bits) === bits &&
        \\__wasmSpecInvokeBits(exports.g) === bits && opaqueFunction && opaqueGlobal;
    );
    try std.testing.expect(result.isBoolean() and result.asBool());
}

test "wasm api GC references preserve identity and precise wrapper lifetime" {
    const store = try context.Context.createWith(std.testing.allocator, .{
        .enable_gc = true,
        .wasm_features = .{
            .reference_types = true,
            .typed_function_references = true,
            .gc = true,
            .exception_handling = true,
        },
    });
    defer store.destroy();
    const before = try store.evaluate(
        \\const gcBytes = new Uint8Array([
        \\  0,97,115,109,1,0,0,0,
        \\  1,32,6,95,1,111,0,96,1,111,1,100,0,96,1,100,0,1,100,0,96,0,1,108,96,1,111,1,111,96,1,100,0,0,
        \\  3,6,5,1,2,3,4,5,
        \\  4,5,1,99,0,0,1,
        \\  13,3,1,0,5,
        \\  6,7,1,99,0,1,208,0,11,
        \\  7,60,8,4,109,97,107,101,0,0,4,101,99,104,111,0,1,3,105,51,49,0,2,
        \\    5,116,97,98,108,101,1,0,6,103,108,111,98,97,108,3,0,5,114,111,117,110,100,0,3,
        \\    3,116,97,103,4,0,5,116,104,114,111,119,0,4,
        \\  10,37,5,7,0,32,0,251,0,0,11,4,0,32,0,11,6,0,65,127,251,28,11,
        \\    8,0,32,0,251,26,251,27,11,6,0,32,0,8,0,11
        \\]);
        \\globalThis.gcExports = new WebAssembly.Instance(new WebAssembly.Module(gcBytes)).exports;
        \\const linkedBytes = new Uint8Array([
        \\  0,97,115,109,1,0,0,0,
        \\  1,12,2,95,1,111,0,96,1,100,0,1,100,0,
        \\  2,36,3,
        \\    1,112,4,101,99,104,111,0,1,
        \\    1,112,5,116,97,98,108,101,1,99,0,0,1,
        \\    1,112,6,103,108,111,98,97,108,3,99,0,1,
        \\  7,25,3,4,101,99,104,111,0,0,5,116,97,98,108,101,1,0,6,103,108,111,98,97,108,3,0
        \\]);
        \\globalThis.gcLinked = new WebAssembly.Instance(new WebAssembly.Module(linkedBytes), { p: gcExports }).exports;
        \\globalThis.gcMarker = { issue: 299 };
        \\globalThis.gcMarkerWeak = new WeakRef(gcMarker);
        \\globalThis.gcKeep = gcExports.make(gcMarker);
        \\globalThis.gcWeak = new WeakRef(gcKeep);
        \\gcExports.table.set(0, gcKeep);
        \\gcExports.global.value = gcKeep;
        \\try { gcExports.throw(gcKeep); } catch (error) { globalThis.gcGcException = error; }
        \\Object.getPrototypeOf(gcKeep) === null && !Object.isExtensible(gcKeep) &&
        \\  gcExports.echo(gcKeep) === gcKeep && gcExports.table.get(0) === gcKeep &&
        \\  gcExports.global.value === gcKeep && gcLinked.echo(gcKeep) === gcKeep &&
        \\  gcGcException.getArg(gcExports.tag, 0) === gcKeep &&
        \\  gcExports.round(gcKeep) === gcKeep && gcExports.round(gcMarker) === gcMarker &&
        \\  gcLinked.table === gcExports.table && gcLinked.global === gcExports.global &&
        \\  gcExports.make() !== gcKeep && gcExports.i31() === -1;
    );
    try std.testing.expect(before.isBoolean() and before.asBool());
    store.collectGarbage();
    const retained = try store.evaluate("gcWeak.deref() === gcKeep && gcExports.echo(gcKeep) === gcKeep");
    try std.testing.expect(retained.isBoolean() and retained.asBool());
    _ = try store.evaluate("globalThis.gcMarker = undefined; globalThis.gcKeep = undefined");
    store.collectGarbage();
    const native_roots = try store.evaluate(
        "gcWeak.deref() === undefined && gcMarkerWeak.deref()?.issue === 299 && " ++
            "(globalThis.gcRevived = gcExports.global.value) === gcExports.table.get(0)",
    );
    try std.testing.expect(native_roots.isBoolean() and native_roots.asBool());
    _ = try store.evaluate("gcExports.table.set(0, null); gcExports.global.value = null; globalThis.gcRevived = undefined");
    store.collectGarbage();
    const exception_root = try store.evaluate(
        "gcWeak.deref() === undefined && gcMarkerWeak.deref()?.issue === 299 && " ++
            "(globalThis.gcExceptionRevived = gcGcException.getArg(gcExports.tag, 0)) !== undefined",
    );
    try std.testing.expect(exception_root.isBoolean() and exception_root.asBool());
    _ = try store.evaluate("globalThis.gcExceptionRevived = undefined; globalThis.gcGcException = undefined");
    store.collectGarbage();
    const reclaimed = try store.evaluate("gcWeak.deref() === undefined && gcMarkerWeak.deref() === undefined");
    try std.testing.expect(reclaimed.isBoolean() and reclaimed.asBool());
}

test "wasm api Context options gate post-MVP features explicitly" {
    try std.testing.expectError(
        error.InvalidWasmFeatures,
        context.Context.createWith(std.testing.allocator, .{ .wasm_features = .{ .gc = true } }),
    );

    const store = try context.Context.createWith(std.testing.allocator, .{
        .wasm_features = .{ .bulk_memory = true },
    });
    defer store.destroy();
    const result = try store.evaluate(
        \\var bytes = new Uint8Array([
        \\  0,97,115,109,1,0,0,0,
        \\  1,4,1,96,0,0,
        \\  3,2,1,0,
        \\  5,3,1,0,1,
        \\  7,16,2,3,114,117,110,0,0,6,109,101,109,111,114,121,2,0,
        \\  12,1,1,
        \\  10,17,1,15,0,65,0,65,0,65,3,252,8,0,0,252,9,0,11,
        \\  11,6,1,1,3,88,89,90
        \\]);
        \\const instance = new WebAssembly.Instance(new WebAssembly.Module(bytes));
        \\instance.exports.run();
        \\const view = new Uint8Array(instance.exports.memory.buffer);
        \\let dropped = false;
        \\try { instance.exports.run(); } catch (error) { dropped = error instanceof WebAssembly.RuntimeError; }
        \\view[0] === 88 && view[1] === 89 && view[2] === 90 && dropped;
    );
    try std.testing.expect(result.isBoolean() and result.asBool());
}

test "wasm api executes opted-in Core 2.0 numeric operations" {
    const bytes_source =
        \\var bytes = new Uint8Array([
        \\  0,97,115,109,1,0,0,0,
        \\  1,11,2,96,1,127,1,127,96,1,124,1,126,
        \\  3,3,2,0,1,
        \\  7,12,2,2,115,120,0,0,3,115,97,116,0,1,
        \\  10,14,2,5,0,32,0,192,11,6,0,32,0,252,6,11
        \\]);
    ;

    const ordinary = try context.Context.create(std.testing.allocator);
    defer ordinary.destroy();
    const disabled = try ordinary.evaluate(bytes_source ++
        \\WebAssembly.validate(bytes) === false && (() => {
        \\  try { new WebAssembly.Module(bytes); } catch (error) {
        \\    return error instanceof WebAssembly.CompileError && error.message.includes('sign-extension-ops is disabled');
        \\  }
        \\  return false;
        \\})();
    );
    try std.testing.expect(disabled.isBoolean() and disabled.asBool());

    const enabled = try context.Context.createWith(std.testing.allocator, .{
        .wasm_features = .{
            .sign_extension_ops = true,
            .nontrapping_float_to_int = true,
        },
    });
    defer enabled.destroy();
    const executed = try enabled.evaluate(bytes_source ++
        \\const exports = new WebAssembly.Instance(new WebAssembly.Module(bytes)).exports;
        \\WebAssembly.validate(bytes) && exports.sx(128) === -128 &&
        \\exports.sat(NaN) === 0n && exports.sat(Infinity) === 9223372036854775807n;
    );
    try std.testing.expect(executed.isBoolean() and executed.asBool());
}

test "wasm api executes opted-in bounded tail recursion" {
    const bytes_source =
        \\const bytes = new Uint8Array([
        \\  0,97,115,109,1,0,0,0,
        \\  1,6,1,96,1,127,1,127,
        \\  3,2,1,0,
        \\  7,7,1,3,114,117,110,0,0,
        \\  10,20,1,18,0,32,0,69,4,127,65,7,5,32,0,65,1,107,18,0,11,11
        \\]);
    ;

    const ordinary = try context.Context.create(std.testing.allocator);
    defer ordinary.destroy();
    const disabled = try ordinary.evaluate(bytes_source ++
        \\WebAssembly.validate(bytes) === false && (() => {
        \\  try { new WebAssembly.Module(bytes); } catch (error) {
        \\    return error instanceof WebAssembly.CompileError && error.message.includes('tail-calls is disabled');
        \\  }
        \\  return false;
        \\})();
    );
    try std.testing.expect(disabled.isBoolean() and disabled.asBool());

    const enabled = try context.Context.createWith(std.testing.allocator, .{
        .wasm_features = .{ .tail_calls = true },
    });
    defer enabled.destroy();
    const executed = try enabled.evaluate(bytes_source ++
        \\const run = new WebAssembly.Instance(new WebAssembly.Module(bytes)).exports.run;
        \\let stable = WebAssembly.validate(bytes) && run(100000) === 7;
        \\for (let round = 0; round < 32; round++)
        \\  stable = stable && run(4096 + round) === 7;
        \\stable;
    );
    try std.testing.expect(executed.isBoolean() and executed.asBool());
}

test "wasm api reflects opted-in exception tag imports and exports" {
    const store = try context.Context.createWith(std.testing.allocator, .{
        .wasm_features = .{
            .reference_types = true,
            .exception_handling = true,
        },
    });
    defer store.destroy();
    const result = try store.evaluate(
        \\const bytes = new Uint8Array([
        \\  0,97,115,109,1,0,0,0,
        \\  1,5,1,96,1,127,0,
        \\  2,8,1,1,109,1,116,4,0,0,
        \\  13,3,1,0,0,
        \\  7,9,2,1,105,4,0,1,100,4,1
        \\]);
        \\const module = new WebAssembly.Module(bytes);
        \\const imports = WebAssembly.Module.imports(module);
        \\const exports = WebAssembly.Module.exports(module);
        \\WebAssembly.validate(bytes) &&
        \\  imports.length === 1 && imports[0].module === 'm' &&
        \\  imports[0].name === 't' && imports[0].kind === 'tag' &&
        \\  exports.length === 2 && exports[0].kind === 'tag' &&
        \\  exports[1].kind === 'tag';
    );
    try std.testing.expect(result.isBoolean() and result.asBool());
}

test "wasm api constructs and links exception tags by identity" {
    const store = try context.Context.createWith(std.testing.allocator, .{
        .wasm_features = .{
            .reference_types = true,
            .exception_handling = true,
        },
    });
    defer store.destroy();
    const result = try store.evaluate(
        \\const bytes = new Uint8Array([
        \\  0,97,115,109,1,0,0,0,
        \\  1,5,1,96,1,127,0,
        \\  2,8,1,1,109,1,116,4,0,0,
        \\  13,3,1,0,0,
        \\  7,9,2,1,105,4,0,1,100,4,1
        \\]);
        \\let parameterGets = 0;
        \\const imported = new WebAssembly.Tag({ get parameters() { parameterGets++; return ['i32']; } });
        \\const instance = new WebAssembly.Instance(new WebAssembly.Module(bytes), { m: { t: imported } });
        \\const defined = instance.exports.d;
        \\const linked = new WebAssembly.Instance(new WebAssembly.Module(bytes), { m: { t: defined } });
        \\const reflected = defined.type();
        \\const jsTagDescriptor = Object.getOwnPropertyDescriptor(WebAssembly, 'JSTag');
        \\const typeDescriptor = Object.getOwnPropertyDescriptor(WebAssembly.Tag.prototype, 'type');
        \\let callError = false, brandError = false, linkError = false;
        \\try { WebAssembly.Tag({ parameters: [] }); } catch (error) { callError = error instanceof TypeError; }
        \\try { WebAssembly.Tag.prototype.type.call({}); } catch (error) { brandError = error instanceof TypeError; }
        \\try {
        \\  new WebAssembly.Instance(new WebAssembly.Module(bytes), { m: { t: new WebAssembly.Tag({ parameters: ['i64'] }) } });
        \\} catch (error) { linkError = error instanceof WebAssembly.LinkError; }
        \\parameterGets === 1 && instance.exports.i === imported && linked.exports.i === defined && defined !== imported &&
        \\  imported instanceof WebAssembly.Tag && defined instanceof WebAssembly.Tag &&
        \\  Object.prototype.toString.call(defined) === '[object WebAssembly.Tag]' &&
        \\  reflected.parameters.length === 1 && reflected.parameters[0] === 'i32' &&
        \\  WebAssembly.JSTag instanceof WebAssembly.Tag && WebAssembly.JSTag.type().parameters[0] === 'externref' &&
        \\  typeof jsTagDescriptor.get === 'function' && jsTagDescriptor.set === undefined && jsTagDescriptor.enumerable && jsTagDescriptor.configurable &&
        \\  typeDescriptor.writable && typeDescriptor.enumerable && typeDescriptor.configurable &&
        \\  callError && brandError && linkError;
    );
    try std.testing.expect(result.isBoolean() and result.asBool());
}

test "wasm api constructs branded typed exceptions" {
    const store = try context.Context.createWith(std.testing.allocator, .{
        .wasm_features = .{
            .reference_types = true,
            .exception_handling = true,
        },
    });
    defer store.destroy();
    const result = try store.evaluate(
        \\const marker = { value: 291 };
        \\const tag = new WebAssembly.Tag({ parameters: ['i32', 'i64', 'f32', 'f64', 'externref'] });
        \\const other = new WebAssembly.Tag({ parameters: ['i32', 'i64', 'f32', 'f64', 'externref'] });
        \\const exception = new WebAssembly.Exception(tag, [4294967295, -1n, 1.337, NaN, marker], { traceStack: true });
        \\const getArgDescriptor = Object.getOwnPropertyDescriptor(WebAssembly.Exception.prototype, 'getArg');
        \\const isDescriptor = Object.getOwnPropertyDescriptor(WebAssembly.Exception.prototype, 'is');
        \\let mismatch = false, bounds = false, invalidIndex = true, brand = false, jsTag = false, badPayload = false;
        \\try { exception.getArg(other, 0); } catch (error) { mismatch = error instanceof TypeError; }
        \\try { exception.getArg(tag, 5); } catch (error) { bounds = error instanceof RangeError; }
        \\for (const index of [undefined, NaN, Infinity, -1, 4294967296]) {
        \\  try { exception.getArg(tag, index); invalidIndex = false; } catch (error) { invalidIndex = invalidIndex && error instanceof TypeError; }
        \\}
        \\try { WebAssembly.Exception.prototype.is.call({}, tag); } catch (error) { brand = error instanceof TypeError; }
        \\try { new WebAssembly.Exception(WebAssembly.JSTag, [{}]); } catch (error) { jsTag = error instanceof TypeError; }
        \\try { new WebAssembly.Exception(tag, [1]); } catch (error) { badPayload = error instanceof TypeError; }
        \\exception instanceof WebAssembly.Exception && Object.prototype.toString.call(exception) === '[object WebAssembly.Exception]' &&
        \\  exception.is(tag) && !exception.is(other) && exception.getArg(tag, 0) === -1 &&
        \\  exception.getArg(tag, 1) === -1n && exception.getArg(tag, 2) === Math.fround(1.337) &&
        \\  Number.isNaN(exception.getArg(tag, 3)) && exception.getArg(tag, 4) === marker && exception.stack === undefined &&
        \\  WebAssembly.Exception.length === 2 && WebAssembly.Exception.prototype.getArg.length === 2 &&
        \\  WebAssembly.Exception.prototype.is.length === 1 && mismatch && bounds && invalidIndex && brand && jsTag && badPayload &&
        \\  getArgDescriptor.enumerable && isDescriptor.enumerable;
    );
    try std.testing.expect(result.isBoolean() and result.asBool());
}

test "wasm api exception descriptors preserve observable conversion order" {
    const store = try context.Context.createWith(std.testing.allocator, .{
        .wasm_features = .{
            .reference_types = true,
            .exception_handling = true,
        },
    });
    defer store.destroy();
    const result = try store.evaluate(
        \\const tagOrder = [];
        \\let step = 0;
        \\const parameters = {
        \\  [Symbol.iterator]() {
        \\    tagOrder.push('iterator');
        \\    return {
        \\      next() {
        \\        tagOrder.push('next');
        \\        if (step++ === 0) return { value: { toString() { tagOrder.push('convert'); return 'i32'; } }, done: false };
        \\        return { value: 'invalid', done: false };
        \\      },
        \\      return() { tagOrder.push('return'); return {}; },
        \\    };
        \\  },
        \\};
        \\try { new WebAssembly.Tag({ get parameters() { tagOrder.push('parameters'); return parameters; } }); } catch (_) {}
        \\const payloadOrder = [];
        \\const tag = new WebAssembly.Tag({ parameters: ['i32'] });
        \\const payload = {
        \\  [Symbol.iterator]() {
        \\    payloadOrder.push('iterator');
        \\    let done = false;
        \\    return { next() {
        \\      payloadOrder.push('next');
        \\      if (done) return { done: true };
        \\      done = true;
        \\      return { value: { valueOf() { payloadOrder.push('coerce'); return 7; } }, done: false };
        \\    } };
        \\  },
        \\};
        \\const exception = new WebAssembly.Exception(tag, payload, {
        \\  get traceStack() { payloadOrder.push('options'); return true; },
        \\});
        \\let payloadTouched = false;
        \\try { new WebAssembly.Exception({}, { [Symbol.iterator]() { payloadTouched = true; return [][Symbol.iterator](); } }); } catch (_) {}
        \\let indexTouched = false;
        \\try { exception.getArg(new WebAssembly.Tag({ parameters: ['i32'] }), { valueOf() { indexTouched = true; return 0; } }); } catch (_) {}
        \\tagOrder.join(',') === 'parameters,iterator,next,convert,next,return' &&
        \\  payloadOrder.join(',') === 'iterator,next,next,options,coerce' &&
        \\  exception.getArg(tag, 0) === 7 && !payloadTouched && !indexTouched;
    );
    try std.testing.expect(result.isBoolean() and result.asBool());
}

test "wasm api exception sequences use strict captured iterator records" {
    const store = try context.Context.createWith(std.testing.allocator, .{
        .wasm_features = .{
            .reference_types = true,
            .exception_handling = true,
        },
    });
    defer store.destroy();
    const result = try store.evaluate(
        \\let manualCalls = 0;
        \\let manualError = false;
        \\try {
        \\  new WebAssembly.Tag({ parameters: { next() { manualCalls += 1; return { done: true }; } } });
        \\} catch (error) { manualError = error instanceof TypeError; }
        \\let tagGets = 0;
        \\let tagCalls = 0;
        \\const tagIterator = {
        \\  get next() {
        \\    tagGets += 1;
        \\    return function () {
        \\      tagCalls += 1;
        \\      if (tagCalls === 1) {
        \\        Object.defineProperty(tagIterator, "next", {
        \\          value() { throw new Error("replacement must not run"); },
        \\          configurable: true,
        \\        });
        \\        return { value: "i32", done: false };
        \\      }
        \\      return { done: true };
        \\    };
        \\  },
        \\};
        \\const tag = new WebAssembly.Tag({
        \\  parameters: { [Symbol.iterator]() { return tagIterator; } },
        \\});
        \\let payloadGets = 0;
        \\let payloadCalls = 0;
        \\const payloadIterator = {
        \\  get next() {
        \\    payloadGets += 1;
        \\    return function () {
        \\      payloadCalls += 1;
        \\      return payloadCalls === 1 ? { value: 9, done: false } : { done: true };
        \\    };
        \\  },
        \\};
        \\const exception = new WebAssembly.Exception(tag, {
        \\  [Symbol.iterator]() { return payloadIterator; },
        \\});
        \\manualError && manualCalls === 0 && tagGets === 1 && tagCalls === 2 &&
        \\payloadGets === 1 && payloadCalls === 2 && exception.getArg(tag, 0) === 9;
    );
    try std.testing.expect(result.isBoolean() and result.asBool());
}

test "wasm api transports typed exceptions across JavaScript calls" {
    const store = try context.Context.createWith(std.testing.allocator, .{
        .wasm_features = .{
            .reference_types = true,
            .exception_handling = true,
        },
    });
    defer store.destroy();
    const result = try store.evaluate(
        \\const nativeBytes = new Uint8Array([
        \\  0,97,115,109,1,0,0,0,
        \\  1,8,2,96,1,127,0,96,0,0,
        \\  3,2,1,1,
        \\  13,3,1,0,0,
        \\  7,13,2,3,116,97,103,4,0,3,114,117,110,0,0,
        \\  10,8,1,6,0,65,7,8,0,11
        \\]);
        \\const native = new WebAssembly.Instance(new WebAssembly.Module(nativeBytes)).exports;
        \\let first, second;
        \\try { native.run(); } catch (error) { first = error; }
        \\try { native.run(); } catch (error) { second = error; }
        \\const importedTag = new WebAssembly.Tag({ parameters: ['i32'] });
        \\const importedException = new WebAssembly.Exception(importedTag, [42]);
        \\const catchBytes = new Uint8Array([
        \\  0,97,115,109,1,0,0,0,
        \\  1,12,3,96,1,127,0,96,0,0,96,0,1,127,
        \\  2,14,2,1,109,1,116,4,0,0,1,109,1,102,0,1,
        \\  3,2,1,2,
        \\  7,9,1,5,99,97,116,99,104,0,1,
        \\  10,15,1,13,0,31,64,1,0,0,0,16,0,11,65,9,11
        \\]);
        \\let callback = () => { throw importedException; };
        \\const catcher = new WebAssembly.Instance(new WebAssembly.Module(catchBytes), { m: { t: importedTag, f: () => callback() } }).exports;
        \\const marker = { host: 291 };
        \\let escaped;
        \\callback = () => { throw marker; };
        \\try { catcher.catch(); } catch (error) { escaped = error; }
        \\const rethrowBytes = new Uint8Array([
        \\  0,97,115,109,1,0,0,0,
        \\  1,4,1,96,0,0,
        \\  2,7,1,1,109,1,102,0,0,
        \\  3,2,1,0,
        \\  7,11,1,7,114,101,116,104,114,111,119,0,1,
        \\  10,21,1,19,0,2,64,2,105,31,64,1,3,0,16,0,11,12,1,11,10,11,11
        \\]);
        \\let rethrowValue;
        \\const rethrow = new WebAssembly.Instance(new WebAssembly.Module(rethrowBytes), { m: { f: () => { throw rethrowValue; } } }).exports.rethrow;
        \\let markerIdentity = false, undefinedIdentity = false, exceptionIdentity = false;
        \\rethrowValue = marker;
        \\try { rethrow(); } catch (error) { markerIdentity = error === marker; }
        \\rethrowValue = undefined;
        \\try { rethrow(); } catch (error) { undefinedIdentity = error === undefined; }
        \\rethrowValue = importedException;
        \\try { rethrow(); } catch (error) { exceptionIdentity = error === importedException; }
        \\const jsTagCatchBytes = new Uint8Array([
        \\  0,97,115,109,1,0,0,0,
        \\  1,12,3,96,1,111,0,96,0,0,96,0,1,111,
        \\  2,14,2,1,109,1,116,4,0,0,1,109,1,102,0,1,
        \\  3,2,1,2,
        \\  7,9,1,5,99,97,116,99,104,0,1,
        \\  10,15,1,13,0,31,64,1,0,0,0,16,0,11,208,111,11
        \\]);
        \\let jsTagValue = marker;
        \\const jsTagCatch = new WebAssembly.Instance(new WebAssembly.Module(jsTagCatchBytes), {
        \\  m: { t: WebAssembly.JSTag, f: () => { throw jsTagValue; } }
        \\}).exports.catch;
        \\const jsTagIdentity = jsTagCatch() === marker;
        \\let jsTagSkipsWasm = false;
        \\jsTagValue = importedException;
        \\try { jsTagCatch(); } catch (error) { jsTagSkipsWasm = error === importedException; }
        \\const trapBytes = new Uint8Array([
        \\  0,97,115,109,1,0,0,0,1,4,1,96,0,0,3,2,1,0,
        \\  7,7,1,3,114,117,110,0,0,10,5,1,3,0,0,11
        \\]);
        \\const trap = new WebAssembly.Instance(new WebAssembly.Module(trapBytes)).exports.run;
        \\const catchAllBytes = new Uint8Array([
        \\  0,97,115,109,1,0,0,0,1,4,1,96,0,0,
        \\  2,7,1,1,109,1,102,0,0,3,2,1,0,
        \\  7,7,1,3,114,117,110,0,1,
        \\  10,12,1,10,0,31,64,1,2,0,16,0,11,11
        \\]);
        \\let trapCallback = () => trap();
        \\const catchAll = new WebAssembly.Instance(new WebAssembly.Module(catchAllBytes), { m: { f: () => trapCallback() } }).exports.run;
        \\let trapBypassed = false;
        \\try { catchAll(); } catch (error) { trapBypassed = error instanceof WebAssembly.RuntimeError; }
        \\trapCallback = () => { throw new WebAssembly.RuntimeError('ordinary'); };
        \\let explicitRuntimeCaught = false;
        \\try { catchAll(); explicitRuntimeCaught = true; } catch (_) {}
        \\first instanceof WebAssembly.Exception && first.is(native.tag) && first.getArg(native.tag, 0) === 7 &&
        \\  second instanceof WebAssembly.Exception && second !== first && second.is(native.tag) &&
        \\  (() => { callback = () => { throw importedException; }; return catcher.catch() === 42; })() &&
        \\  escaped === marker && markerIdentity && undefinedIdentity && exceptionIdentity && jsTagIdentity && jsTagSkipsWasm &&
        \\  trapBypassed && explicitRuntimeCaught;
    );
    try std.testing.expect(result.isBoolean() and result.asBool());
}

test "wasm api rejects async instantiation with the typed start exception" {
    const store = try context.Context.createWith(std.testing.allocator, .{
        .wasm_features = .{
            .reference_types = true,
            .exception_handling = true,
        },
    });
    defer store.destroy();
    _ = try store.evaluate(
        \\globalThis.asyncException = { settled: false };
        \\const bytes = new Uint8Array([
        \\  0,97,115,109,1,0,0,0,
        \\  1,8,2,96,1,127,0,96,0,0,
        \\  2,8,1,1,109,1,116,4,0,0,
        \\  3,2,1,1,
        \\  8,1,0,
        \\  10,8,1,6,0,65,7,8,0,11
        \\]);
        \\const tag = new WebAssembly.Tag({ parameters: ['i32'] });
        \\WebAssembly.instantiate(bytes, { m: { t: tag } }).then(
        \\  () => { asyncException.fulfilled = true; asyncException.settled = true; },
        \\  error => {
        \\    asyncException.typed = error instanceof WebAssembly.Exception && error.is(tag) && error.getArg(tag, 0) === 7;
        \\    asyncException.settled = true;
        \\  },
        \\);
    );
    const result = try store.evaluate(
        \\asyncException.settled && asyncException.typed === true && asyncException.fulfilled !== true;
    );
    try std.testing.expect(result.isBoolean() and result.asBool());
}

test "wasm api exception payloads and wrappers survive precise GC" {
    const store = try context.Context.createWith(std.testing.allocator, .{
        .enable_gc = true,
        .wasm_features = .{
            .reference_types = true,
            .exception_handling = true,
        },
    });
    defer store.destroy();
    const before = try store.evaluate(
        \\const bytes = new Uint8Array([
        \\  0,97,115,109,1,0,0,0,
        \\  1,5,1,96,1,111,0,
        \\  3,2,1,0,
        \\  13,3,1,0,0,
        \\  7,13,2,3,116,97,103,4,0,3,114,117,110,0,0,
        \\  10,8,1,6,0,32,0,8,0,11
        \\]);
        \\globalThis.gcExceptionInstance = new WebAssembly.Instance(new WebAssembly.Module(bytes));
        \\globalThis.gcExceptionMarker = { issue: 291 };
        \\globalThis.gcExceptionWeak = new WeakRef(gcExceptionMarker);
        \\try { gcExceptionInstance.exports.run(gcExceptionMarker); } catch (error) { globalThis.gcNativeException = error; }
        \\globalThis.gcNativeExceptionWeak = new WeakRef(gcNativeException);
        \\globalThis.gcJsTag = new WebAssembly.Tag({ parameters: ['externref'] });
        \\globalThis.gcJsException = new WebAssembly.Exception(gcJsTag, [gcExceptionMarker]);
        \\globalThis.gcJsExceptionWeak = new WeakRef(gcJsException);
        \\gcNativeException.getArg(gcExceptionInstance.exports.tag, 0) === gcExceptionMarker &&
        \\  gcJsException.getArg(gcJsTag, 0) === gcExceptionMarker;
    );
    try std.testing.expect(before.isBoolean() and before.asBool());
    _ = try store.evaluate("globalThis.gcExceptionMarker = undefined");
    store.collectGarbage();
    const after = try store.evaluate(
        \\gcExceptionWeak.deref()?.issue === 291 &&
        \\  gcNativeException.getArg(gcExceptionInstance.exports.tag, 0) === gcExceptionWeak.deref() &&
        \\  gcJsException.getArg(gcJsTag, 0) === gcExceptionWeak.deref();
    );
    try std.testing.expect(after.isBoolean() and after.asBool());
    _ = try store.evaluate(
        \\globalThis.gcNativeException = undefined;
        \\globalThis.gcJsException = undefined;
        \\globalThis.gcJsTag = undefined;
    );
    store.collectGarbage();
    const reclaimed = try store.evaluate(
        \\gcNativeExceptionWeak.deref() === undefined &&
        \\  gcJsExceptionWeak.deref() === undefined && gcExceptionWeak.deref() === undefined;
    );
    try std.testing.expect(reclaimed.isBoolean() and reclaimed.asBool());
}

test "wasm api returns opted-in multi-value exports as arrays" {
    const store = try context.Context.createWith(std.testing.allocator, .{
        .wasm_features = .{ .multi_value = true },
    });
    defer store.destroy();
    const result = try store.evaluate(
        \\const bytes = new Uint8Array([
        \\  0,97,115,109,1,0,0,0,
        \\  1,6,1,96,0,2,127,126,
        \\  3,2,1,0,
        \\  7,8,1,4,112,97,105,114,0,0,
        \\  10,8,1,6,0,65,7,66,9,11
        \\]);
        \\const pair = new WebAssembly.Instance(new WebAssembly.Module(bytes)).exports.pair();
        \\Array.isArray(pair) && pair.length === 2 && pair[0] === 7 && pair[1] === 9n;
    );
    try std.testing.expect(result.isBoolean() and result.asBool());
}

test "wasm api converts iterable multi-value imports and checks arity" {
    const store = try context.Context.createWith(std.testing.allocator, .{
        .wasm_features = .{ .multi_value = true },
    });
    defer store.destroy();
    const result = try store.evaluate(
        \\const bytes = new Uint8Array([
        \\  0,97,115,109,1,0,0,0,
        \\  1,6,1,96,0,2,127,126,
        \\  2,12,1,3,101,110,118,4,112,97,105,114,0,0,
        \\  3,2,1,0,
        \\  7,8,1,4,112,97,105,114,0,1,
        \\  10,6,1,4,0,16,0,11
        \\]);
        \\const good = new WebAssembly.Instance(new WebAssembly.Module(bytes), {
        \\  env: { pair: () => new Set([3, 4n]) }
        \\}).exports.pair();
        \\const producerBytes = new Uint8Array([
        \\  0,97,115,109,1,0,0,0,
        \\  1,6,1,96,0,2,127,126,3,2,1,0,
        \\  7,8,1,4,112,97,105,114,0,0,
        \\  10,8,1,6,0,65,7,66,9,11
        \\]);
        \\const producer = new WebAssembly.Instance(new WebAssembly.Module(producerBytes));
        \\const linked = new WebAssembly.Instance(new WebAssembly.Module(bytes), {
        \\  env: { pair: producer.exports.pair }
        \\}).exports.pair();
        \\let arity = false;
        \\try {
        \\  new WebAssembly.Instance(new WebAssembly.Module(bytes), {
        \\    env: { pair: () => [1] }
        \\  }).exports.pair();
        \\} catch (error) {
        \\  arity = error instanceof TypeError && error.message.includes('wrong number of values');
        \\}
        \\Array.isArray(good) && good[0] === 3 && good[1] === 4n &&
        \\Array.isArray(linked) && linked[0] === 7 && linked[1] === 9n && arity;
    );
    try std.testing.expect(result.isBoolean() and result.asBool());
}

test "wasm api compile snapshots bytes and rejects asynchronously" {
    const store = try context.Context.create(std.testing.allocator);
    defer store.destroy();
    _ = try store.evaluate(
        \\globalThis.asyncCompile = { order: ['before'] };
        \\const source = new Uint8Array([0,97,115,109,1,0,0,0]);
        \\let validThrew = false, invalidThrew = false, typeThrew = false;
        \\try {
        \\  const pending = WebAssembly.compile(source);
        \\  asyncCompile.isPromise = pending instanceof Promise;
        \\  pending.then(module => {
        \\    asyncCompile.module = module instanceof WebAssembly.Module;
        \\    asyncCompile.order.push('fulfilled');
        \\  });
        \\} catch (_) { validThrew = true; }
        \\source[0] = 1;
        \\try {
        \\  const invalid = WebAssembly.compile(new Uint8Array([0]));
        \\  invalid.then(
        \\    () => { asyncCompile.invalid = false; },
        \\    error => { asyncCompile.invalid = error instanceof WebAssembly.CompileError; },
        \\  );
        \\} catch (_) { invalidThrew = true; }
        \\try {
        \\  const wrong = WebAssembly.compile(1);
        \\  wrong.then(
        \\    () => { asyncCompile.type = false; },
        \\    error => { asyncCompile.type = error instanceof TypeError; },
        \\  );
        \\} catch (_) { typeThrew = true; }
        \\asyncCompile.sync = !validThrew && !invalidThrew && !typeThrew;
        \\asyncCompile.order.push('after');
    );
    const result = try store.evaluate(
        \\asyncCompile.sync && asyncCompile.isPromise && asyncCompile.module &&
        \\asyncCompile.invalid && asyncCompile.type &&
        \\asyncCompile.order.join(',') === 'before,after,fulfilled';
    );
    try std.testing.expect(result.isBoolean() and result.asBool());
}

test "wasm api instantiate supports Module and byte Promise overloads" {
    const store = try context.Context.create(std.testing.allocator);
    defer store.destroy();
    _ = try store.evaluate(
        \\globalThis.asyncInstantiate = { order: ['before'] };
        \\const addBytes = new Uint8Array([0,97,115,109,1,0,0,0,1,7,1,96,2,127,127,1,127,3,2,1,0,7,7,1,3,97,100,100,0,0,10,9,1,7,0,32,0,32,1,106,11]);
        \\const addModule = new WebAssembly.Module(addBytes);
        \\const modulePromise = WebAssembly.instantiate(addModule);
        \\const bytesPromise = WebAssembly.instantiate(addBytes);
        \\asyncInstantiate.promises = modulePromise instanceof Promise && bytesPromise instanceof Promise;
        \\modulePromise.then(instance => {
        \\  asyncInstantiate.module = instance instanceof WebAssembly.Instance && instance.exports.add(20, 22) === 42;
        \\});
        \\bytesPromise.then(result => {
        \\  asyncInstantiate.bytes = result.module instanceof WebAssembly.Module &&
        \\    result.instance instanceof WebAssembly.Instance && result.instance.exports.add(19, 23) === 42;
        \\});
        \\let primitiveThrew = false;
        \\try {
        \\  WebAssembly.instantiate(addModule, null).then(
        \\    () => { asyncInstantiate.primitive = false; },
        \\    error => { asyncInstantiate.primitive = error instanceof TypeError; },
        \\  );
        \\} catch (_) { primitiveThrew = true; }
        \\const importBytes = new Uint8Array([0,97,115,109,1,0,0,0,1,5,1,96,0,1,127,2,14,1,3,101,110,118,6,97,110,115,119,101,114,0,0,7,10,1,6,97,110,115,119,101,114,0,0]);
        \\const importModule = new WebAssembly.Module(importBytes);
        \\const imports = { get env() {
        \\  asyncInstantiate.order.push('get');
        \\  return { answer() { return 42; } };
        \\} };
        \\WebAssembly.instantiate(importModule, imports).then(instance => {
        \\  asyncInstantiate.linked = instance.exports.answer() === 42;
        \\});
        \\WebAssembly.instantiate(new Uint8Array([0])).then(
        \\  () => { asyncInstantiate.compileError = false; },
        \\  error => { asyncInstantiate.compileError = error instanceof WebAssembly.CompileError; },
        \\);
        \\WebAssembly.instantiate(importModule).then(
        \\  () => { asyncInstantiate.missingImports = false; },
        \\  error => { asyncInstantiate.missingImports = error instanceof TypeError; },
        \\);
        \\WebAssembly.instantiate(importModule, { env: { answer: 1 } }).then(
        \\  () => { asyncInstantiate.linkError = false; },
        \\  error => { asyncInstantiate.linkError = error instanceof WebAssembly.LinkError; },
        \\);
        \\asyncInstantiate.primitiveThrew = primitiveThrew;
        \\asyncInstantiate.order.push('after');
    );
    const result = try store.evaluate(
        \\asyncInstantiate.promises && asyncInstantiate.module && asyncInstantiate.bytes &&
        \\asyncInstantiate.primitive && !asyncInstantiate.primitiveThrew && asyncInstantiate.linked &&
        \\asyncInstantiate.compileError && asyncInstantiate.missingImports && asyncInstantiate.linkError &&
        \\asyncInstantiate.order.join(',') === 'before,after,get';
    );
    try std.testing.expect(result.isBoolean() and result.asBool());

    const constructor_boundary = try store.evaluate(
        \\let primitive = false, missing = false;
        \\try { new WebAssembly.Instance(addModule, 1); } catch (error) { primitive = error instanceof TypeError; }
        \\try { new WebAssembly.Instance(importModule); } catch (error) { missing = error instanceof TypeError; }
        \\primitive && missing;
    );
    try std.testing.expect(constructor_boundary.isBoolean() and constructor_boundary.asBool());
}

test "wasm api streaming compilation consumes Response bodies and rejects boundaries" {
    const store = try context.Context.create(std.testing.allocator);
    defer store.destroy();
    _ = try store.evaluate(
        \\globalThis.streamingWasm408 = { order: ["before"] };
        \\const addBytes408 = new Uint8Array([0,97,115,109,1,0,0,0,1,7,1,96,2,127,127,1,127,3,2,1,0,7,7,1,3,97,100,100,0,0,10,9,1,7,0,32,0,32,1,106,11]);
        \\function response408(bytes, options) {
        \\  let sent = false;
        \\  return new Response(new ReadableStream({ pull(c) {
        \\    if (sent) return;
        \\    sent = true;
        \\    return Promise.resolve().then(function () {
        \\      const middle = Math.floor(bytes.length / 2);
        \\      c.enqueue(bytes.subarray(0, middle));
        \\      c.enqueue(bytes.subarray(middle));
        \\      c.close();
        \\    });
        \\  } }), Object.assign({ headers: { "content-type": "application/wasm" } }, options));
        \\}
        \\const compileResponse408 = response408(addBytes408);
        \\const compilePromise408 = WebAssembly.compileStreaming(Promise.resolve(compileResponse408));
        \\streamingWasm408.promise = compilePromise408 instanceof Promise;
        \\compilePromise408.then(function (module) {
        \\  const instance = new WebAssembly.Instance(module);
        \\  streamingWasm408.compile = module instanceof WebAssembly.Module && instance.exports.add(20, 22) === 42;
        \\  streamingWasm408.compileUsed = compileResponse408.bodyUsed;
        \\});
        \\WebAssembly.instantiateStreaming(response408(addBytes408)).then(function (result) {
        \\  streamingWasm408.instantiate = result.module instanceof WebAssembly.Module &&
        \\    result.instance instanceof WebAssembly.Instance && result.instance.exports.add(19, 23) === 42;
        \\});
        \\const importBytes408 = new Uint8Array([0,97,115,109,1,0,0,0,1,5,1,96,0,1,127,2,14,1,3,101,110,118,6,97,110,115,119,101,114,0,0,7,10,1,6,97,110,115,119,101,114,0,0]);
        \\WebAssembly.instantiateStreaming(response408(importBytes408), { env: { answer() { return 42; } } }).then(function (result) {
        \\  streamingWasm408.imports = result.instance.exports.answer() === 42;
        \\});
        \\WebAssembly.instantiateStreaming(response408(importBytes408)).then(
        \\  function () { streamingWasm408.missingImports = false; },
        \\  function (error) { streamingWasm408.missingImports = error instanceof TypeError; }
        \\);
        \\WebAssembly.instantiateStreaming(response408(importBytes408), { env: { answer: 1 } }).then(
        \\  function () { streamingWasm408.linkError = false; },
        \\  function (error) { streamingWasm408.linkError = error instanceof WebAssembly.LinkError; }
        \\);
        \\WebAssembly.compileStreaming(new Response(addBytes408, { headers: { "content-type": "text/plain" } })).then(
        \\  function () { streamingWasm408.mime = false; },
        \\  function (error) { streamingWasm408.mime = error instanceof TypeError; }
        \\);
        \\WebAssembly.compileStreaming(new Response(addBytes408, { headers: { "content-type": "application/wasm;" } })).then(
        \\  function () { streamingWasm408.parameters = false; },
        \\  function (error) { streamingWasm408.parameters = error instanceof TypeError; }
        \\);
        \\WebAssembly.compileStreaming(new Response(addBytes408, { headers: { "content-type": "APPLICATION/WASM" } })).then(
        \\  function (module) { streamingWasm408.mimeCase = module instanceof WebAssembly.Module; },
        \\  function () { streamingWasm408.mimeCase = false; }
        \\);
        \\WebAssembly.compileStreaming(response408(addBytes408, { status: 404 })).then(
        \\  function () { streamingWasm408.status = false; },
        \\  function (error) { streamingWasm408.status = error instanceof TypeError; }
        \\);
        \\WebAssembly.compileStreaming(408).then(
        \\  function () { streamingWasm408.brand = false; },
        \\  function (error) { streamingWasm408.brand = error instanceof TypeError; }
        \\);
        \\const lockedResponse408 = response408(addBytes408);
        \\lockedResponse408.body.getReader();
        \\WebAssembly.compileStreaming(lockedResponse408).then(
        \\  function () { streamingWasm408.locked = false; },
        \\  function (error) { streamingWasm408.locked = error instanceof TypeError && !lockedResponse408.bodyUsed; }
        \\);
        \\const usedResponse408 = response408(addBytes408);
        \\usedResponse408.bytes();
        \\WebAssembly.compileStreaming(usedResponse408).then(
        \\  function () { streamingWasm408.used = false; },
        \\  function (error) { streamingWasm408.used = error instanceof TypeError; }
        \\);
        \\WebAssembly.compileStreaming(response408(new Uint8Array([0]))).then(
        \\  function () { streamingWasm408.compileError = false; },
        \\  function (error) { streamingWasm408.compileError = error instanceof WebAssembly.CompileError; }
        \\);
        \\const detachedBuffer408 = new ArrayBuffer(1);
        \\const detachedChunk408 = new Uint8Array(detachedBuffer408);
        \\structuredClone(detachedBuffer408, { transfer: [detachedBuffer408] });
        \\WebAssembly.compileStreaming(response408(detachedChunk408)).then(
        \\  function () { streamingWasm408.detached = false; },
        \\  function (error) { streamingWasm408.detached = error instanceof TypeError; }
        \\);
        \\WebAssembly.compileStreaming(new Response(new ReadableStream({ start(c) {
        \\  c.enqueue({ invalid: true }); c.close();
        \\} }), { headers: { "content-type": "application/wasm" } })).then(
        \\  function () { streamingWasm408.invalidChunk = false; },
        \\  function (error) { streamingWasm408.invalidChunk = error instanceof TypeError; }
        \\);
        \\const pullMarker408 = { pull: 408 };
        \\const abruptResponse408 = new Response(new ReadableStream({ pull() { throw pullMarker408; } }),
        \\  { headers: { "content-type": "application/wasm" } });
        \\WebAssembly.compileStreaming(abruptResponse408).then(
        \\  function () { streamingWasm408.abruptBody = false; },
        \\  function (error) { streamingWasm408.abruptBody = error === pullMarker408 && abruptResponse408.bodyUsed; }
        \\);
        \\const sibling408 = $262.createRealm();
        \\sibling408.global.streamingBytes408 = addBytes408;
        \\sibling408.evalScript('globalThis.streamingResponse408 = new Response(streamingBytes408, { headers: { "content-type": "application/wasm" } })');
        \\WebAssembly.compileStreaming(sibling408.global.streamingResponse408).then(
        \\  function (module) { streamingWasm408.sibling = module instanceof WebAssembly.Module; },
        \\  function () { streamingWasm408.sibling = false; }
        \\);
        \\const thenMarker408 = { marker: 408 };
        \\WebAssembly.compileStreaming({ get then() { throw thenMarker408; } }).then(
        \\  function () { streamingWasm408.thenable = false; },
        \\  function (error) { streamingWasm408.thenable = error === thenMarker408; }
        \\);
        \\const rejection408 = { rejection: 408 };
        \\WebAssembly.compileStreaming(Promise.reject(rejection408)).then(
        \\  function () { streamingWasm408.rejection = false; },
        \\  function (error) { streamingWasm408.rejection = error === rejection408; }
        \\);
        \\streamingWasm408.shape = WebAssembly.compileStreaming.length === 1 &&
        \\  WebAssembly.instantiateStreaming.length === 1 &&
        \\  Object.getOwnPropertyDescriptor(WebAssembly, "compileStreaming").enumerable === false;
        \\streamingWasm408.order.push("after");
    );
    const result = try store.evaluate(
        \\Object.keys(streamingWasm408).length === 23 &&
        \\Object.values(streamingWasm408).every(Boolean) &&
        \\streamingWasm408.order.join(",") === "before,after";
    );
    try std.testing.expect(result.isBoolean() and result.asBool());
}

test "wasm api streaming capability registry rejects predictable handles and publishes atomically" {
    const Providers = struct {
        var token_calls: usize = 0;

        fn fixedContext() std.mem.Allocator.Error!StreamingCompilerHashContext {
            return .{ .seed = 0x5354_5245_414d_0001 };
        }

        fn unavailableContext() std.mem.Allocator.Error!StreamingCompilerHashContext {
            return error.OutOfMemory;
        }

        fn fixedToken() std.mem.Allocator.Error!usize {
            return 0x5354_524d_0000_0003;
        }

        fn unavailableToken() std.mem.Allocator.Error!usize {
            return error.OutOfMemory;
        }

        fn zeroCollisionUnique() std.mem.Allocator.Error!usize {
            defer token_calls += 1;
            return switch (token_calls) {
                0 => 0,
                1 => 0x5354_524d_0000_0001,
                else => 0x5354_524d_0000_0002,
            };
        }
    };
    const existing_token: usize = 0x5354_524d_0000_0001;
    const unique_token: usize = 0x5354_524d_0000_0002;
    const hash_context = try Providers.fixedContext();

    var registry: StreamingCompilerRegistry = .{};
    defer registry.deinit(std.testing.allocator);
    try registry.putNoClobberWithContext(std.testing.allocator, existing_token, .{
        .owner_context = 11,
        .owner_vm = 17,
    }, hash_context);

    Providers.token_calls = 0;
    try std.testing.expectEqual(
        unique_token,
        try registerStreamingCompilerUsing(
            &registry,
            std.testing.allocator,
            .{ .owner_context = 23, .owner_vm = 29 },
            Providers.zeroCollisionUnique,
            Providers.unavailableContext,
        ),
    );
    try std.testing.expectEqual(@as(usize, 3), Providers.token_calls);
    try std.testing.expectEqual(@as(usize, 2), registry.count());
    try std.testing.expectEqual(@as(usize, 17), registry.get(existing_token).?.owner_vm);
    try std.testing.expectEqual(@as(usize, 29), registry.get(unique_token).?.owner_vm);

    var token_failure: StreamingCompilerRegistry = .{};
    defer token_failure.deinit(std.testing.allocator);
    try std.testing.expectError(
        error.OutOfMemory,
        registerStreamingCompilerUsing(
            &token_failure,
            std.testing.allocator,
            .{ .owner_context = 31, .owner_vm = 37 },
            Providers.unavailableToken,
            Providers.fixedContext,
        ),
    );
    try std.testing.expect(token_failure.context == null);
    try std.testing.expectEqual(@as(usize, 0), token_failure.count());
    try std.testing.expectEqual(@as(usize, 0), token_failure.capacity());

    var context_failure: StreamingCompilerRegistry = .{};
    defer context_failure.deinit(std.testing.allocator);
    try std.testing.expectError(
        error.OutOfMemory,
        registerStreamingCompilerUsing(
            &context_failure,
            std.testing.allocator,
            .{ .owner_context = 41, .owner_vm = 43 },
            Providers.fixedToken,
            Providers.unavailableContext,
        ),
    );
    try std.testing.expect(context_failure.context == null);
    try std.testing.expectEqual(@as(usize, 0), context_failure.count());
    try std.testing.expectEqual(@as(usize, 0), context_failure.capacity());

    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var allocation_failure: StreamingCompilerRegistry = .{};
    defer allocation_failure.deinit(std.testing.allocator);
    try std.testing.expectError(
        error.OutOfMemory,
        registerStreamingCompilerUsing(
            &allocation_failure,
            failing.allocator(),
            .{ .owner_context = 47, .owner_vm = 53 },
            Providers.fixedToken,
            Providers.fixedContext,
        ),
    );
    try std.testing.expect(allocation_failure.context == null);
    try std.testing.expectEqual(@as(usize, 0), allocation_failure.count());
    try std.testing.expectEqual(@as(usize, 0), allocation_failure.capacity());
    try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    try std.testing.expectEqual(
        try Providers.fixedToken(),
        try registerStreamingCompilerUsing(
            &allocation_failure,
            std.testing.allocator,
            .{ .owner_context = 47, .owner_vm = 53 },
            Providers.fixedToken,
            Providers.fixedContext,
        ),
    );
}

test "wasm api streaming capability registry disperses legacy integer collisions" {
    const target_mask: u64 = 1023;
    const collision_count: usize = 32;
    const hash_context = StreamingCompilerHashContext{ .seed = 0x5354_5245_414d_0002 };
    const legacy_context = std.hash_map.AutoContext(usize){};
    var colliding: [collision_count]usize = undefined;
    var found: usize = 0;
    var candidate: usize = 1;
    while (found != colliding.len) : (candidate += 1) {
        if (legacy_context.hash(candidate) & target_mask != 0) continue;
        colliding[found] = candidate;
        found += 1;
    }

    var registry: StreamingCompilerRegistry = .{};
    defer registry.deinit(std.testing.allocator);
    var occupied: [target_mask + 1]bool = @splat(false);
    var occupied_count: usize = 0;
    for (colliding, 0..) |token, index| {
        try std.testing.expectEqual(@as(u64, 0), legacy_context.hash(token) & target_mask);
        const bucket = hash_context.hash(token) & target_mask;
        if (!occupied[bucket]) {
            occupied[bucket] = true;
            occupied_count += 1;
        }
        try registry.putNoClobberWithContext(std.testing.allocator, token, .{
            .owner_context = index + 1,
            .owner_vm = index + 101,
        }, hash_context);
        try std.testing.expectEqual(index + 101, registry.get(token).?.owner_vm);
    }
    try std.testing.expect(occupied_count >= 24);
    try std.testing.expectEqual(colliding.len, registry.count());
    for (colliding) |token| try std.testing.expect(registry.fetchRemove(token) != null);
    try std.testing.expectEqual(@as(usize, 0), registry.count());
}

test "wasm api streaming compilation feeds each Response chunk directly" {
    streaming_compiler_test_spans.store(0, .release);
    const store = try context.Context.create(std.testing.allocator);
    defer store.destroy();
    _ = try store.evaluate(
        \\globalThis.directChunks410 = false;
        \\const bytes410 = new Uint8Array([0,97,115,109,1,0,0,0,1,7,1,96,2,127,127,1,127,3,2,1,0,7,7,1,3,97,100,100,0,0,10,9,1,7,0,32,0,32,1,106,11]);
        \\const response410 = new Response(new ReadableStream({ start(c) {
        \\  c.enqueue(String.fromCharCode(0, 97, 115, 109, 1, 0, 0, 0));
        \\  c.enqueue(new Uint8Array(0));
        \\  c.enqueue(bytes410.subarray(8, 24));
        \\  c.enqueue(bytes410.subarray(24));
        \\  c.close();
        \\} }), { headers: { "content-type": "application/wasm" } });
        \\WebAssembly.compileStreaming(response410).then(function (module) {
        \\  directChunks410 = module instanceof WebAssembly.Module &&
        \\    new WebAssembly.Instance(module).exports.add(20, 22) === 42 && response410.bodyUsed;
        \\});
    );
    const result = try store.evaluate("directChunks410");
    try std.testing.expect(result.isBoolean() and result.asBool());
    try std.testing.expectEqual(@as(usize, 3), streaming_compiler_test_spans.load(.acquire));
}

test "wasm api streaming compilation spans representative feature profiles and precise GC" {
    const Case = struct {
        features: types.Features,
        enable_threads: bool = false,
        enable_gc: bool = false,
        bytes_source: []const u8,
    };
    const cases = [_]Case{
        .{
            .features = .{ .fixed_width_simd = true },
            .bytes_source =
            \\globalThis.profileBytes410 = new Uint8Array([
            \\  0,97,115,109,1,0,0,0,
            \\  1,6,1,96,1,123,1,123,
            \\  3,2,1,0,
            \\  6,22,1,123,0,253,12,255,255,255,255,255,255,255,255,255,255,255,255,255,255,255,255,11,
            \\  7,9,2,1,102,0,0,1,103,3,0,
            \\  10,6,1,4,0,32,0,11
            \\]);
            ,
        },
        .{
            .features = .{ .threads = true },
            .enable_threads = true,
            .bytes_source =
            \\globalThis.profileBytes410 = new Uint8Array([
            \\  0,97,115,109,1,0,0,0,
            \\  5,4,1,3,1,2,
            \\  7,10,1,6,109,101,109,111,114,121,2,0
            \\]);
            ,
        },
        .{
            .features = .{ .reference_types = true, .exception_handling = true },
            .bytes_source =
            \\globalThis.profileBytes410 = new Uint8Array([
            \\  0,97,115,109,1,0,0,0,
            \\  1,5,1,96,1,127,0,
            \\  2,8,1,1,109,1,116,4,0,0,
            \\  13,3,1,0,0,
            \\  7,9,2,1,105,4,0,1,100,4,1
            \\]);
            ,
        },
        .{
            .features = .{ .memory64 = true },
            .bytes_source =
            \\globalThis.profileBytes410 = new Uint8Array([
            \\  0,97,115,109,1,0,0,0,
            \\  5,4,1,5,1,2,
            \\  7,10,1,6,109,101,109,111,114,121,2,0
            \\]);
            ,
        },
        .{
            .features = .{
                .reference_types = true,
                .typed_function_references = true,
                .gc = true,
            },
            .enable_gc = true,
            .bytes_source =
            \\globalThis.profileBytes410 = new Uint8Array([
            \\  0,97,115,109,1,0,0,0,
            \\  1,7,2,94,127,1,96,0,0,
            \\  3,2,1,1,
            \\  10,12,1,10,0,65,1,251,7,0,251,15,26,11
            \\]);
            ,
        },
    };

    for (cases) |case| {
        streaming_compiler_test_spans.store(0, .release);
        const store = try context.Context.createWith(std.testing.allocator, .{
            .enable_threads = case.enable_threads,
            .enable_gc = case.enable_gc,
            .wasm_features = case.features,
        });
        defer store.destroy();
        _ = try store.evaluate(case.bytes_source);
        _ = try store.evaluate(
            \\globalThis.profileCompiled410 = false;
            \\let profileChunk410 = 0;
            \\const profileResponse410 = new Response(new ReadableStream({ pull(controller) {
            \\  if (profileChunk410 === 0) controller.enqueue(profileBytes410.subarray(0, 8));
            \\  else if (profileChunk410 === 1) controller.enqueue(profileBytes410.subarray(8));
            \\  else controller.close();
            \\  profileChunk410++;
            \\  if (typeof gc === 'function') gc();
            \\} }), { headers: { 'content-type': 'application/wasm' } });
            \\WebAssembly.compileStreaming(profileResponse410).then(function (module) {
            \\  profileCompiled410 = module instanceof WebAssembly.Module && profileResponse410.bodyUsed;
            \\});
        );
        const result = try store.evaluate("profileCompiled410");
        try std.testing.expect(result.isBoolean() and result.asBool());
        try std.testing.expectEqual(@as(usize, 2), streaming_compiler_test_spans.load(.acquire));
    }
}

test "wasm api streaming compilation retires an abandoned active feed at context teardown" {
    lockStreamingCompilers();
    const before = streaming_compilers.count();
    streaming_compiler_lock.unlock();

    const store = try context.Context.createWith(std.testing.allocator, .{ .enable_gc = true });
    var destroyed = false;
    defer if (!destroyed) store.destroy();
    _ = try store.evaluate(
        \\globalThis.abandonedStreaming410 = WebAssembly.compileStreaming(new Response(
        \\  new ReadableStream({ pull() { return new Promise(function () {}); } }),
        \\  { headers: { 'content-type': 'application/wasm' } },
        \\));
        \\globalThis.abandonedStreaming410 = undefined;
        \\gc();
    );

    lockStreamingCompilers();
    const active = streaming_compilers.count();
    streaming_compiler_lock.unlock();
    try std.testing.expectEqual(before + 1, active);

    store.destroy();
    destroyed = true;
    lockStreamingCompilers();
    const after = streaming_compilers.count();
    streaming_compiler_lock.unlock();
    try std.testing.expectEqual(before, after);
}

test "wasm api Memory grows failure-atomically and detaches the old buffer" {
    const store = try context.Context.create(std.testing.allocator);
    defer store.destroy();
    const result = try store.evaluate(
        \\const memory = new WebAssembly.Memory({ initial: 1, maximum: 2 });
        \\const old = memory.buffer;
        \\const bytes = new Uint8Array(old);
        \\bytes[0] = 0x2a; bytes[65535] = 0x7f;
        \\const previous = memory.grow(1);
        \\const grown = memory.buffer;
        \\let limit = false, transfer = false;
        \\try { memory.grow(1); } catch (e) { limit = e instanceof RangeError && memory.buffer === grown; }
        \\try { grown.transfer(); } catch (e) { transfer = e instanceof TypeError && !grown.detached; }
        \\let clone = false, hostDetach = false;
        \\try { structuredClone(grown, { transfer: [grown] }); } catch (e) { clone = e.name === 'DataCloneError' && !grown.detached; }
        \\try { $262.detachArrayBuffer(grown); } catch (e) { hostDetach = e instanceof TypeError && !grown.detached; }
        \\previous === 1 && old.detached && old.byteLength === 0 && grown !== old &&
        \\grown.byteLength === 131072 && new Uint8Array(grown)[0] === 0x2a &&
        \\new Uint8Array(grown)[65535] === 0x7f && limit && transfer && clone && hostDetach &&
        \\memory instanceof WebAssembly.Memory &&
        \\Object.prototype.toString.call(memory) === '[object WebAssembly.Memory]';
    );
    try std.testing.expect(result.isBoolean() and result.asBool());

    const boundaries = try store.evaluate(
        \\let missing = false, ordering = [];
        \\try { new WebAssembly.Memory({}); } catch (e) { missing = e instanceof TypeError; }
        \\try { new WebAssembly.Memory({ get initial() { ordering.push('i'); return 2; }, get maximum() { ordering.push('m'); return 1; } }); } catch (e) { ordering.push(e instanceof RangeError ? 'r' : 'x'); }
        \\class DerivedMemory extends WebAssembly.Memory {}
        \\const derived = new DerivedMemory({ initial: 0 });
        \\missing && ordering.join('') === 'imr' && derived instanceof DerivedMemory;
    );
    try std.testing.expect(boundaries.isBoolean() and boundaries.asBool());
}

test "wasm api memory64 constructors use BigInt addresses and host limits" {
    const disabled = try context.Context.create(std.testing.allocator);
    defer disabled.destroy();
    const rejected = try disabled.evaluate(
        \\let rejected = false;
        \\try { new WebAssembly.Memory({address: 'i64', initial: 1n}); }
        \\catch (error) { rejected = error instanceof TypeError && error.message.includes('memory64 is disabled'); }
        \\rejected;
    );
    try std.testing.expect(rejected.isBoolean() and rejected.asBool());

    const store = try context.Context.createWith(std.testing.allocator, .{
        .wasm_features = .{ .memory64 = true, .reference_types = true },
    });
    defer store.destroy();
    const result = try store.evaluate(
        \\const memory = new WebAssembly.Memory({address: 'i64', initial: 1n, maximum: 2n});
        \\const firstBuffer = memory.buffer;
        \\const zero = memory.grow(0n);
        \\const previous = memory.grow(1n);
        \\let memoryLimit = false, numberRejected = false, negativeRejected = false, hostMemoryLimit = false;
        \\try { memory.grow(1n); } catch (error) { memoryLimit = error instanceof RangeError; }
        \\try { new WebAssembly.Memory({address: 'i64', initial: 1}); } catch (error) { numberRejected = error instanceof TypeError; }
        \\try { new WebAssembly.Memory({address: 'i64', initial: -1n}); } catch (error) { negativeRejected = error instanceof TypeError; }
        \\try { new WebAssembly.Memory({address: 'i64', initial: 262145n}); } catch (error) { hostMemoryLimit = error instanceof RangeError; }
        \\const table = new WebAssembly.Table({element: 'externref', address: 'i64', initial: 1n, maximum: 2n});
        \\const marker = {memory64: 1};
        \\table.set(0n, marker);
        \\const tablePrevious = table.grow(1n);
        \\let tableNumberRejected = false, tableLimit = false, hostTableLimit = false;
        \\try { table.get(0); } catch (error) { tableNumberRejected = error instanceof TypeError; }
        \\try { table.grow(1n); } catch (error) { tableLimit = error instanceof RangeError; }
        \\try { new WebAssembly.Table({element: 'funcref', address: 'i64', initial: 10000001n}); } catch (error) { hostTableLimit = error instanceof RangeError; }
        \\zero === 1n && previous === 1n && firstBuffer.detached &&
        \\  memory.grow(0n) === 2n && memory.buffer.byteLength === 2 * 65536 &&
        \\  memoryLimit && numberRejected && negativeRejected && hostMemoryLimit &&
        \\  table.length === 2n && tablePrevious === 1n && table.get(0n) === marker && table.get(1n) === undefined &&
        \\  table.grow(0n) === 2n && tableNumberRejected && tableLimit && hostTableLimit;
    );
    try std.testing.expect(result.isBoolean() and result.asBool());
}

test "wasm api wraps defined memory64 and table64 with BigInt reflection" {
    const store = try context.Context.createWith(std.testing.allocator, .{
        .wasm_features = .{ .memory64 = true, .reference_types = true },
    });
    defer store.destroy();
    const result = try store.evaluate(
        \\const memoryBytes = new Uint8Array([
        \\  0,97,115,109,1,0,0,0,
        \\  5,4,1,5,1,2,
        \\  7,10,1,6,109,101,109,111,114,121,2,0
        \\]);
        \\const tableBytes = new Uint8Array([
        \\  0,97,115,109,1,0,0,0,
        \\  4,5,1,112,5,1,2,
        \\  7,5,1,1,116,1,0
        \\]);
        \\const memory = new WebAssembly.Instance(new WebAssembly.Module(memoryBytes)).exports.memory;
        \\const table = new WebAssembly.Instance(new WebAssembly.Module(tableBytes)).exports.t;
        \\memory instanceof WebAssembly.Memory && memory.grow(0n) === 1n &&
        \\  table instanceof WebAssembly.Table && table.length === 1n && table.get(0n) === null;
    );
    try std.testing.expect(result.isBoolean() and result.asBool());
}

test "wasm api memory64 imports require matching address types and preserve identity" {
    const store = try context.Context.createWith(std.testing.allocator, .{
        .wasm_features = .{ .memory64 = true, .reference_types = true },
    });
    defer store.destroy();
    const result = try store.evaluate(
        \\const memoryImportBytes = new Uint8Array([
        \\  0,97,115,109,1,0,0,0,
        \\  2,9,1,1,101,1,109,2,5,1,2,
        \\  7,5,1,1,120,2,0
        \\]);
        \\const tableImportBytes = new Uint8Array([
        \\  0,97,115,109,1,0,0,0,
        \\  2,10,1,1,101,1,116,1,112,5,1,2,
        \\  7,5,1,1,120,1,0
        \\]);
        \\const memoryModule = new WebAssembly.Module(memoryImportBytes);
        \\const tableModule = new WebAssembly.Module(tableImportBytes);
        \\const memory64 = new WebAssembly.Memory({address: 'i64', initial: 1n, maximum: 2n});
        \\const table64 = new WebAssembly.Table({element: 'funcref', address: 'i64', initial: 1n, maximum: 2n});
        \\const memory32 = new WebAssembly.Memory({initial: 1, maximum: 2});
        \\const table32 = new WebAssembly.Table({element: 'funcref', initial: 1, maximum: 2});
        \\const memoryIdentity = new WebAssembly.Instance(memoryModule, {e: {m: memory64}}).exports.x === memory64;
        \\const tableIdentity = new WebAssembly.Instance(tableModule, {e: {t: table64}}).exports.x === table64;
        \\let memoryMismatch = false, tableMismatch = false;
        \\try { new WebAssembly.Instance(memoryModule, {e: {m: memory32}}); }
        \\catch (error) { memoryMismatch = error instanceof WebAssembly.LinkError; }
        \\try { new WebAssembly.Instance(tableModule, {e: {t: table32}}); }
        \\catch (error) { tableMismatch = error instanceof WebAssembly.LinkError; }
        \\memoryIdentity && tableIdentity && memoryMismatch && tableMismatch;
    );
    try std.testing.expect(result.isBoolean() and result.asBool());
}

test "wasm api memory64 table roots retain and release externrefs" {
    const store = try context.Context.createWith(std.testing.allocator, .{
        .enable_gc = true,
        .wasm_features = .{ .memory64 = true, .reference_types = true },
    });
    defer store.destroy();
    const setup = try store.evaluate(
        \\globalThis.memory64Table = new WebAssembly.Table({
        \\  element: 'externref', address: 'i64', initial: 1n, maximum: 2n
        \\});
        \\let marker = {memory64Root: 77};
        \\globalThis.memory64Weak = new WeakRef(marker);
        \\memory64Table.set(0n, marker);
        \\marker = null;
        \\memory64Table.grow(1n) === 1n;
    );
    try std.testing.expect(setup.isBoolean() and setup.asBool());
    store.collectGarbage();
    const retained = try store.evaluate("memory64Weak.deref() !== undefined && memory64Table.get(0n) === memory64Weak.deref()");
    try std.testing.expect(retained.isBoolean() and retained.asBool());
    _ = try store.evaluate("memory64Table.set(0n, null)");
    store.collectGarbage();
    const reclaimed = try store.evaluate("memory64Weak.deref() === undefined && memory64Table.get(0n) === null");
    try std.testing.expect(reclaimed.isBoolean() and reclaimed.asBool());
}

test "wasm api shared memory64 preserves BigInt growth buffers and cross-instance identity" {
    const store = try context.Context.createWith(std.testing.allocator, .{
        .enable_threads = true,
        .wasm_features = .{ .memory64 = true, .threads = true },
    });
    defer store.destroy();
    const result = try store.evaluate(
        \\const memory = new WebAssembly.Memory({address: 'i64', initial: 1n, maximum: 3n, shared: true});
        \\const first = memory.buffer;
        \\const firstBytes = new Uint8Array(first);
        \\firstBytes[31] = 41;
        \\const firstPrevious = memory.grow(1n);
        \\const second = memory.buffer;
        \\const secondBytes = new Uint8Array(second);
        \\secondBytes[31] = 42;
        \\const secondPrevious = memory.grow(1n);
        \\const third = memory.buffer;
        \\const thirdBytes = new Uint8Array(third);
        \\thirdBytes[32] = 43;
        \\const importedBytes = new Uint8Array([
        \\  0,97,115,109,1,0,0,0,
        \\  2,16,1,3,101,110,118,6,109,101,109,111,114,121,2,7,1,3,
        \\  7,10,1,6,109,101,109,111,114,121,2,0,
        \\]);
        \\const linked = new WebAssembly.Instance(new WebAssembly.Module(importedBytes), {env: {memory}});
        \\const worker = new Thread(buffer => {
        \\  const bytes = new Uint8Array(buffer);
        \\  bytes[33] = 44;
        \\  return buffer.byteLength;
        \\}, first);
        \\let limit = false, hostLimit = false;
        \\try { memory.grow(1n); } catch (error) { limit = error instanceof RangeError && memory.buffer === third; }
        \\try { new WebAssembly.Memory({address: 'i64', initial: 1n, maximum: 262145n, shared: true}); }
        \\catch (error) { hostLimit = error instanceof RangeError; }
        \\firstPrevious === 1n && secondPrevious === 2n && memory.grow(0n) === 3n &&
        \\  first !== second && second !== third && first.byteLength === 65536 &&
        \\  second.byteLength === 131072 && third.byteLength === 196608 &&
        \\  firstBytes[31] === 42 && firstBytes[32] === 43 && worker.join() === 65536 &&
        \\  thirdBytes[33] === 44 && linked.exports.memory === memory && limit && hostLimit;
    );
    try std.testing.expect(result.isBoolean() and result.asBool());
}

test "wasm api shared Memory preserves fixed historical buffers and aliases backing" {
    const store = try context.Context.createWith(std.testing.allocator, .{
        .enable_threads = true,
        .wasm_features = .{ .threads = true },
    });
    defer store.destroy();
    const result = try store.evaluate(
        \\let missingMaximum = false, order = [];
        \\try { new WebAssembly.Memory({ initial: 1, shared: true }); }
        \\catch (e) { missingMaximum = e instanceof TypeError; }
        \\const memory = new WebAssembly.Memory({
        \\  get initial() { order.push('initial'); return 1; },
        \\  get maximum() { order.push('maximum'); return 2; },
        \\  get shared() { order.push('shared'); return {}; },
        \\});
        \\const oldBuffer = memory.buffer;
        \\const oldBytes = new Uint8Array(oldBuffer);
        \\oldBytes[19] = 73;
        \\const previous = memory.grow(1);
        \\const newBuffer = memory.buffer;
        \\const newBytes = new Uint8Array(newBuffer);
        \\const identity = oldBuffer !== newBuffer && oldBuffer.byteLength === 65536 &&
        \\  newBuffer.byteLength === 131072;
        \\newBytes[19] = 91;
        \\const oldClone = structuredClone(oldBuffer);
        \\const newClone = structuredClone(newBuffer);
        \\newBytes[20] = 37;
        \\const thread = new Thread(buffer => {
        \\  const bytes = new Uint8Array(buffer);
        \\  bytes[21] = 55;
        \\  return buffer.byteLength;
        \\}, oldBuffer);
        \\const threadVisible = thread.join() === 65536 && newBytes[21] === 55;
        \\let cloneFixed = oldClone.byteLength === 65536 && newClone.byteLength === 131072 &&
        \\  new Uint8Array(oldClone)[20] === 37;
        \\try { oldClone.grow(131072); cloneFixed = false; }
        \\catch (e) { cloneFixed = cloneFixed && e instanceof TypeError; }
        \\let limit = false;
        \\try { memory.grow(1); } catch (e) { limit = e instanceof RangeError; }
        \\Number(missingMaximum) +
        \\2 * Number(order.join(',') === 'initial,maximum,shared') +
        \\4 * Number(previous === 1 && identity) +
        \\8 * Number(oldBytes[19] === 91) +
        \\16 * Number(Object.prototype.toString.call(oldBuffer) === '[object SharedArrayBuffer]') +
        \\32 * Number(Object.isFrozen(oldBuffer) && Object.isFrozen(newBuffer)) +
        \\64 * Number(limit) +
        \\128 * Number(cloneFixed) +
        \\256 * Number(threadVisible);
    );
    try std.testing.expectEqual(@as(f64, 511), result.asNum());

    const defined_and_imported = try store.evaluate(
        \\const definedBytes = new Uint8Array([
        \\  0,97,115,109,1,0,0,0,
        \\  5,4,1,3,1,2,
        \\  7,10,1,6,109,101,109,111,114,121,2,0,
        \\]);
        \\const importedBytes = new Uint8Array([
        \\  0,97,115,109,1,0,0,0,
        \\  2,16,1,3,101,110,118,6,109,101,109,111,114,121,2,3,1,2,
        \\]);
        \\const defined = new WebAssembly.Instance(new WebAssembly.Module(definedBytes));
        \\const shared = defined.exports.memory;
        \\const linked = new WebAssembly.Instance(
        \\  new WebAssembly.Module(importedBytes), { env: { memory: shared } });
        \\let mismatch = false;
        \\try {
        \\  new WebAssembly.Instance(new WebAssembly.Module(importedBytes), {
        \\    env: { memory: new WebAssembly.Memory({ initial: 1, maximum: 2 }) },
        \\  });
        \\} catch (e) { mismatch = e instanceof WebAssembly.LinkError; }
        \\linked instanceof WebAssembly.Instance &&
        \\Object.prototype.toString.call(shared.buffer) === '[object SharedArrayBuffer]' && mismatch;
    );
    try std.testing.expect(defined_and_imported.isBoolean() and defined_and_imported.asBool());
}

test "wasm api shared Memory publishes grow buffers under no-GIL contention" {
    const store = try context.Context.createWith(std.testing.allocator, .{
        .enable_threads = true,
        .wasm_features = .{ .threads = true },
    });
    defer store.destroy();
    const result = try store.evaluate(
        \\if ($vm.useThreadGIL() !== false) throw new Error('expected no-GIL execution');
        \\const memory = new WebAssembly.Memory({ initial: 1, maximum: 65, shared: true });
        \\const gate = { ready: 0, go: 0, done: 0 };
        \\const readers = [];
        \\for (let lane = 0; lane < 8; lane++) readers.push(new Thread(() => {
        \\  Atomics.add(gate, 'ready', 1);
        \\  Atomics.notify(gate, 'ready');
        \\  while (Atomics.load(gate, 'go') === 0)
        \\    Atomics.wait(gate, 'go', 0, 100);
        \\  let observations = 0;
        \\  do {
        \\    const buffer = memory.buffer;
        \\    const length = buffer.byteLength;
        \\    const view = new Uint8Array(buffer);
        \\    if (length < 65536 || length > 65 * 65536 || length % 65536 !== 0 ||
        \\        view.byteLength !== length ||
        \\        Object.prototype.toString.call(buffer) !== '[object SharedArrayBuffer]')
        \\      return -1;
        \\    observations++;
        \\  } while (Atomics.load(gate, 'done') === 0);
        \\  return observations;
        \\}));
        \\while (Atomics.load(gate, 'ready') !== readers.length)
        \\  Atomics.wait(gate, 'ready', Atomics.load(gate, 'ready'), 100);
        \\Atomics.store(gate, 'go', 1);
        \\Atomics.notify(gate, 'go', readers.length);
        \\for (let page = 1; page < 65; page++) {
        \\  if (memory.grow(1) !== page) throw new Error('bad previous page count');
        \\  if ((page & 7) === 0) Atomics.wait(gate, 'go', 1, 1);
        \\}
        \\Atomics.store(gate, 'done', 1);
        \\Atomics.notify(gate, 'done', readers.length);
        \\memory.buffer.byteLength === 65 * 65536 && readers.every(reader => reader.join() > 0);
    );
    try std.testing.expect(result.isBoolean() and result.asBool());
}

test "wasm api unshared Memory relocation stops no-GIL readers at operation boundaries" {
    // Keep every reader and growth operation under automatic policy and under
    // budgets smaller than the reader group. Growth can belong to the host or
    // to a script worker that itself owns one of the bounded runnable slots.
    for ([_]?u64{ null, 1, 2, 3 }) |budget| {
        try testUnsharedMemoryRelocation(budget, false);
        try testUnsharedMemoryRelocation(budget, true);
    }
}

fn testUnsharedMemoryRelocation(budget: ?u64, comptime grow_in_worker: bool) !void {
    const previous = runtime_threads.setSchedulerLimits(.{ .max_runnable_threads = budget });
    defer _ = runtime_threads.setSchedulerLimits(previous);
    const store = try context.Context.createWith(std.testing.allocator, .{
        .enable_threads = true,
    });
    defer store.destroy();
    const setup =
        \\if ($vm.useThreadGIL() !== false) throw new Error('expected no-GIL execution');
        \\const memory = new WebAssembly.Memory({ initial: 1 });
        \\const sentinel = 0x5a5a5a5a;
        \\const gate = { ready: 0, go: 0, observed: 0, done: 0 };
        \\function stampedView() {
        \\  const view = new Int32Array(memory.buffer);
        \\  view.fill(sentinel);
        \\  return view;
        \\}
        \\let current = stampedView();
        \\const readers = [];
        \\for (let lane = 0; lane < 4; lane++) readers.push(new Thread(() => {
        \\  Atomics.add(gate, 'ready', 1);
        \\  Atomics.notify(gate, 'ready');
        \\  while (Atomics.load(gate, 'go') === 0)
        \\    Atomics.wait(gate, 'go', 0, 100);
        \\  let observations = 0;
        \\  while (Atomics.load(gate, 'done') === 0) {
        \\    const captured = current;
        \\    const length = captured.length;
        \\    for (let i = 0; i < length; i += 64) {
        \\      const word = captured[i];
        \\      if (word !== sentinel && word !== undefined) return -1;
        \\    }
        \\    // This single expression is the publication contract: relocation
        \\    // cannot detach the getter result before the constructor consumes it.
        \\    new Int32Array(memory.buffer);
        \\    observations++;
        \\    if (observations === 1) {
        \\      Atomics.add(gate, 'observed', 1);
        \\      Atomics.notify(gate, 'observed');
        \\    }
        \\  }
        \\  return observations;
        \\}));
        \\while (Atomics.load(gate, 'ready') !== readers.length)
        \\  Atomics.wait(gate, 'ready', Atomics.load(gate, 'ready'), 100);
        \\Atomics.store(gate, 'go', 1);
        \\Atomics.notify(gate, 'go', readers.length);
        \\while (Atomics.load(gate, 'observed') !== readers.length)
        \\  Atomics.wait(gate, 'observed', Atomics.load(gate, 'observed'), 100);
        \\function growMemory() {
        \\  for (let page = 1; page <= 12; page++) {
        \\    if (memory.grow(1) !== page) throw new Error('bad previous page count');
        \\    current = stampedView();
        \\  }
        \\}
    ;
    const grow = if (grow_in_worker)
        setup ++ "\nconst grower = new Thread(growMemory); grower.join();\n"
    else
        setup ++ "\ngrowMemory();\n";
    const result = try store.evaluate(grow ++
        \\Atomics.store(gate, 'done', 1);
        \\Atomics.notify(gate, 'done', readers.length);
        \\const joined = readers.map(reader => reader.join());
        \\if (memory.buffer.byteLength !== 13 * 65536) -9999;
        \\else joined.reduce((code, value, lane) =>
        \\  code + (typeof value === 'number' && Number.isInteger(value) && value > 0 ? 0 : (lane + 1) * 100), 0);
    );
    try std.testing.expectEqual(@as(f64, 0), result.asNum());
}

test "wasm api atomic exports scale across no-GIL Threads and wake waiters" {
    const store = try context.Context.createWith(std.testing.allocator, .{
        .enable_threads = true,
        .wasm_features = .{ .threads = true },
    });
    defer store.destroy();
    const result = try store.evaluate(
        \\const atomicModule = new WebAssembly.Module(new Uint8Array([
        \\  0,97,115,109,1,0,0,0,1,16,3,96,1,127,1,127,96,0,1,127,96,2,127,126,
        \\  1,127,3,5,4,0,1,2,0,5,4,1,3,1,2,7,39,5,6,109,101,109,111,114,121,
        \\  2,0,3,97,100,100,0,0,4,108,111,97,100,0,1,4,119,97,105,116,0,2,6,110,
        \\  111,116,105,102,121,0,3,10,45,4,10,0,65,0,32,0,254,30,2,0,11,8,0,65,
        \\  0,254,16,2,0,11,12,0,65,0,32,0,32,1,254,1,2,0,11,10,0,65,0,32,0,254,
        \\  0,2,0,11,
        \\]));
        \\const atomic = new WebAssembly.Instance(atomicModule).exports;
        \\const workers = [];
        \\for (let i = 0; i < 8; i++) workers.push(new Thread(() => {
        \\  for (let j = 0; j < 1000; j++) atomic.add(1);
        \\}));
        \\for (const worker of workers) worker.join();
        \\const count = atomic.load();
        \\const jsView = new Int32Array(atomic.memory.buffer);
        \\const differential = Atomics.load(jsView, 0) === count &&
        \\  Atomics.add(jsView, 0, 7) === count && atomic.load() === count + 7 &&
        \\  atomic.add(-7) === count + 7 && Atomics.load(jsView, 0) === count;
        \\const waiter = new Thread(() => atomic.wait(count, 1000000000n));
        \\let woke = 0;
        \\while (woke === 0) woke = atomic.notify(1);
        \\const waitResult = waiter.join();
        \\count === 8000 && differential && woke === 1 && waitResult === 0;
    );
    try std.testing.expect(result.isBoolean() and result.asBool());
}

test "wasm Threads benchmark kernels survive repeated no-GIL lifecycle stress" {
    const benchmark_source = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        "bench/wasm_threads_comparison.js",
        std.testing.allocator,
        .limited(1024 * 1024),
    );
    defer std.testing.allocator.free(benchmark_source);
    for (0..5) |_| {
        const store = try context.Context.createWith(std.testing.allocator, .{
            .enable_threads = true,
            .enable_gc = true,
            .wasm_features = .{ .threads = true },
        });
        defer store.destroy();
        _ = try store.evaluate(benchmark_source);
        const result = try store.evaluate(
            \\function runThreadsKernel(name, jobs, lanes) {
            \\  const selected = benchmarkFunction(name);
            \\  __benchmarkPrepare(jobs, lanes, 0, true);
            \\  const workers = [];
            \\  for (let lane = 0; lane < lanes; lane++)
            \\    workers.push(new Thread(selected, jobs, lane));
            \\  let checksum = 0;
            \\  for (const worker of workers) checksum += worker.join();
            \\  return __benchmarkFinish(jobs, lanes, 0, true) === jobs * lanes;
            \\}
            \\let valid = true;
            \\for (let round = 0; round < 4; round++) {
            \\  valid = valid && runThreadsKernel('wasm_threads_atomic_add', 2000, 4);
            \\  valid = valid && runThreadsKernel('wasm_threads_atomic_cas', 1000, 4);
            \\  valid = valid && runThreadsKernel('wasm_threads_atomic_disjoint', 2000, 4);
            \\  valid = valid && runThreadsKernel('wasm_threads_wait_notify', 200, 4);
            \\}
            \\valid;
        );
        try std.testing.expect(result.isBoolean() and result.asBool());
    }
}

test "wasm api Global converts numeric values and enforces mutability" {
    const store = try context.Context.create(std.testing.allocator);
    defer store.destroy();
    const result = try store.evaluate(
        \\const i32 = new WebAssembly.Global({ value: 'i32', mutable: true }, 4294967295);
        \\const i64 = new WebAssembly.Global({ value: 'i64', mutable: true }, 18446744073709551615n);
        \\const f32 = new WebAssembly.Global({ value: 'f32', mutable: true }, 1.337);
        \\const fixed = new WebAssembly.Global({ value: 'f64' }, 3.5);
        \\const rounded = Math.fround(1.337);
        \\const first = i32.value === -1 && i64.value === -1n && f32.value === rounded && +fixed === 3.5;
        \\i32.value = 4294967297; i64.value = 9223372036854775808n; f32.value = -0;
        \\let immutable = false, wrong = false;
        \\try { fixed.value = 4; } catch (e) { immutable = e instanceof TypeError && fixed.value === 3.5; }
        \\try { new WebAssembly.Global({ value: 'v128' }); } catch (e) { wrong = e instanceof TypeError; }
        \\class DerivedGlobal extends WebAssembly.Global {}
        \\const derived = new DerivedGlobal({ value: 'i32' }, 7);
        \\first && i32.value === 1 && i64.value === -9223372036854775808n && Object.is(f32.value, -0) &&
        \\immutable && wrong && derived instanceof DerivedGlobal && +derived === 7 && i32 instanceof WebAssembly.Global &&
        \\Object.prototype.toString.call(i32) === '[object WebAssembly.Global]';
    );
    try std.testing.expect(result.isBoolean() and result.asBool());
}

test "wasm api Global i64 wraps arbitrary-precision BigInt without BigInt.asIntN" {
    const store = try context.Context.create(std.testing.allocator);
    defer store.destroy();
    const result = try store.evaluate(
        \\delete BigInt.asIntN;
        \\const g = new WebAssembly.Global({ value: 'i64', mutable: true }, (1n << 200n) - 1n);
        \\const a = g.value === -1n;
        \\g.value = -(1n << 200n) - 5n;
        \\const b = g.value === -5n;
        \\g.value = (1n << 200n) + 42n;
        \\const c = g.value === 42n;
        \\a && b && c;
    );
    try std.testing.expect(result.isBoolean() and result.asBool());
}

test "wasm api Memory buffer survives precise GC and growth" {
    const store = try context.Context.createWith(std.testing.allocator, .{ .enable_gc = true });
    defer store.destroy();
    const before = try store.evaluate(
        \\globalThis.wasmMemoryRoot = new WebAssembly.Memory({ initial: 1, maximum: 3 });
        \\new Uint8Array(wasmMemoryRoot.buffer)[123] = 91;
        \\wasmMemoryRoot.buffer.byteLength;
    );
    try std.testing.expectEqual(@as(f64, 65536), before.asNum());
    store.collectGarbage();
    const after = try store.evaluate(
        \\const old = wasmMemoryRoot.buffer;
        \\wasmMemoryRoot.grow(1) === 1 && old.detached &&
        \\new Uint8Array(wasmMemoryRoot.buffer)[123] === 91;
    );
    try std.testing.expect(after.isBoolean() and after.asBool());
    store.collectGarbage();
}

test "wasm api Table preserves null references across set and grow" {
    const store = try context.Context.createWith(std.testing.allocator, .{ .enable_gc = true });
    defer store.destroy();
    const result = try store.evaluate(
        \\const table = new WebAssembly.Table({ element: 'anyfunc', initial: 2, maximum: 4 });
        \\const first = table.length === 2 && table.get(0) === null && table.get(1) === null;
        \\table.set(1, null);
        \\const previous = table.grow(2, null);
        \\let bounds = false, type = false, limit = false;
        \\try { table.get(4); } catch (e) { bounds = e instanceof RangeError; }
        \\try { table.set(0, function () {}); } catch (e) { type = e instanceof TypeError; }
        \\try { table.grow(1); } catch (e) { limit = e instanceof RangeError && table.length === 4; }
        \\class DerivedTable extends WebAssembly.Table {}
        \\const derived = new DerivedTable({ element: 'anyfunc', initial: 0 });
        \\first && previous === 2 && table.length === 4 && table.get(2) === null &&
        \\bounds && type && limit && derived instanceof DerivedTable &&
        \\Object.prototype.toString.call(table) === '[object WebAssembly.Table]';
    );
    try std.testing.expect(result.isBoolean() and result.asBool());
    store.collectGarbage();
}

test "wasm api externref Table and Global preserve identity and reclaim exactly" {
    const store = try context.Context.createWith(std.testing.allocator, .{
        .enable_gc = true,
        .wasm_features = .{ .reference_types = true },
    });
    defer store.destroy();
    const result = try store.evaluate(
        \\globalThis.externTarget = { tag: 73 };
        \\globalThis.externWeak = new WeakRef(externTarget);
        \\globalThis.externTable = new WebAssembly.Table(
        \\  { element: 'externref', initial: 2, maximum: 4 }, externTarget);
        \\globalThis.externGlobal = new WebAssembly.Global(
        \\  { value: 'externref', mutable: true }, externTarget);
        \\const previous = externTable.grow(1, externTarget);
        \\const same = previous === 2 && externTable.get(0) === externTarget &&
        \\  externTable.get(2) === externTarget && externGlobal.value === externTarget;
        \\externTable.set(1, 42);
        \\externTable.get(1) === 42 && same;
    );
    try std.testing.expect(result.isBoolean() and result.asBool());

    _ = try store.evaluate("globalThis.externTarget = undefined");
    store.collectGarbage();
    try std.testing.expect((try store.evaluate("externWeak.deref()?.tag === 73")).asBool());

    _ = try store.evaluate(
        \\externTable.set(0, undefined);
        \\externTable.set(2, undefined);
        \\externGlobal.value = undefined;
        \\0;
    );
    store.collectGarbage();
    try std.testing.expect((try store.evaluate("externWeak.deref() === undefined")).asBool());
}

test "wasm api reference-valued exports and imports preserve canonical identity" {
    const store = try context.Context.createWith(std.testing.allocator, .{
        .wasm_features = .{ .multi_value = true, .reference_types = true },
    });
    defer store.destroy();
    const result = try store.evaluate(
        \\const identityBytes = new Uint8Array([
        \\  0,97,115,109,1,0,0,0,
        \\  1,11,2,96,1,111,1,111,96,1,112,1,112,
        \\  3,3,2,0,1,
        \\  7,13,2,3,101,120,116,0,0,3,102,117,110,0,1,
        \\  10,11,2,4,0,32,0,11,4,0,32,0,11
        \\]);
        \\const identity = new WebAssembly.Instance(new WebAssembly.Module(identityBytes));
        \\const marker = { tag: 81 };
        \\const ext = identity.exports.ext;
        \\const fun = identity.exports.fun;
        \\let rejected = false;
        \\try { fun(function ordinary() {}); } catch (e) { rejected = e instanceof TypeError; }
        \\const importBytes = new Uint8Array([
        \\  0,97,115,109,1,0,0,0,
        \\  1,6,1,96,1,111,1,111,
        \\  2,12,1,3,101,110,118,4,101,99,104,111,0,0,
        \\  3,2,1,0,
        \\  7,7,1,3,114,117,110,0,1,
        \\  10,8,1,6,0,32,0,16,0,11
        \\]);
        \\let seen;
        \\const linked = new WebAssembly.Instance(new WebAssembly.Module(importBytes), {
        \\  env: { echo(value) { seen = value; return value; } }
        \\});
        \\const funImportBytes = new Uint8Array([
        \\  0,97,115,109,1,0,0,0,
        \\  1,6,1,96,1,112,1,112,
        \\  2,12,1,3,101,110,118,4,101,99,104,111,0,0,
        \\  3,2,1,0,
        \\  7,7,1,3,114,117,110,0,1,
        \\  10,8,1,6,0,32,0,16,0,11
        \\]);
        \\let seenFun;
        \\const funLinked = new WebAssembly.Instance(new WebAssembly.Module(funImportBytes), {
        \\  env: { echo(value) { seenFun = value; return value; } }
        \\});
        \\const mixedBytes = new Uint8Array([
        \\  0,97,115,109,1,0,0,0,
        \\  1,8,1,96,2,111,112,2,112,111,
        \\  3,2,1,0,
        \\  7,7,1,3,114,117,110,0,0,
        \\  10,8,1,6,0,32,1,32,0,11
        \\]);
        \\const mixed = new WebAssembly.Instance(new WebAssembly.Module(mixedBytes)).exports.run;
        \\const mixedResult = mixed(marker, ext);
        \\const mixedImportBytes = new Uint8Array([
        \\  0,97,115,109,1,0,0,0,
        \\  1,8,1,96,2,111,112,2,112,111,
        \\  2,12,1,3,101,110,118,4,115,119,97,112,0,0,
        \\  3,2,1,0,
        \\  7,7,1,3,114,117,110,0,1,
        \\  10,10,1,8,0,32,0,32,1,16,0,11
        \\]);
        \\const mixedLinked = new WebAssembly.Instance(new WebAssembly.Module(mixedImportBytes), {
        \\  env: { swap(object, fn) { return [fn, object]; } }
        \\});
        \\const mixedImportResult = mixedLinked.exports.run(marker, ext);
        \\ext(marker) === marker && fun(ext) === ext && fun(null) === null && rejected &&
        \\  linked.exports.run(marker) === marker && seen === marker &&
        \\  funLinked.exports.run(ext) === ext && seenFun === ext &&
        \\  mixedResult[0] === ext && mixedResult[1] === marker &&
        \\  mixedImportResult[0] === ext && mixedImportResult[1] === marker;
    );
    try std.testing.expect(result.isBoolean() and result.asBool());
}

test "wasm api bulk table mutations synchronize identity and precise roots" {
    const store = try context.Context.createWith(std.testing.allocator, .{
        .enable_gc = true,
        .wasm_features = .{ .bulk_memory = true, .reference_types = true },
    });
    defer store.destroy();
    const initial = try store.evaluate(
        \\const externBytes = new Uint8Array([
        \\  0,97,115,109,1,0,0,0,
        \\  1,4,1,96,0,0,
        \\  2,29,2,3,101,110,118,4,100,101,115,116,1,111,0,1,3,101,110,118,6,115,111,117,114,99,101,1,111,0,1,
        \\  3,4,3,0,0,0,
        \\  7,22,3,3,114,117,110,0,0,5,99,108,101,97,114,0,1,4,103,114,111,119,0,2,
        \\  10,37,3,12,0,65,0,65,0,65,1,252,14,0,1,11,11,0,65,0,208,111,65,1,252,17,0,11,10,0,208,111,65,1,252,15,0,26,11
        \\]);
        \\globalThis.bulkDest = new WebAssembly.Table({ element: 'externref', initial: 1 });
        \\globalThis.bulkSource = new WebAssembly.Table({ element: 'externref', initial: 1 });
        \\let marker = { bulk: 92 };
        \\globalThis.bulkWeak = new WeakRef(marker);
        \\bulkSource.set(0, marker);
        \\globalThis.bulkInstance = new WebAssembly.Instance(new WebAssembly.Module(externBytes), {
        \\  env: { dest: bulkDest, source: bulkSource }
        \\});
        \\bulkInstance.exports.run();
        \\bulkInstance.exports.grow();
        \\const copied = bulkDest.get(0) === marker && bulkDest.length === 2 && bulkDest.get(1) === null;
        \\bulkSource.set(0, null);
        \\marker = null;
        \\const funBytes = new Uint8Array([
        \\  0,97,115,109,1,0,0,0,
        \\  1,8,2,96,0,1,127,96,0,0,
        \\  2,11,1,3,101,110,118,1,116,1,112,0,1,
        \\  3,3,2,0,1,
        \\  7,12,2,1,102,0,0,4,105,110,105,116,0,1,
        \\  9,5,1,1,0,1,0,
        \\  10,19,2,4,0,65,42,11,12,0,65,0,65,0,65,1,252,12,0,0,11
        \\]);
        \\const funTable = new WebAssembly.Table({ element: 'funcref', initial: 1 });
        \\const funInstance = new WebAssembly.Instance(new WebAssembly.Module(funBytes), { env: { t: funTable } });
        \\funInstance.exports.init();
        \\const funCopyBytes = new Uint8Array([
        \\  0,97,115,109,1,0,0,0,
        \\  1,4,1,96,0,0,
        \\  2,29,2,3,101,110,118,4,100,101,115,116,1,112,0,1,3,101,110,118,6,115,111,117,114,99,101,1,112,0,1,
        \\  3,2,1,0,
        \\  7,7,1,3,114,117,110,0,0,
        \\  10,14,1,12,0,65,0,65,0,65,1,252,14,0,1,11
        \\]);
        \\const funDest = new WebAssembly.Table({ element: 'funcref', initial: 1 });
        \\const funSource = new WebAssembly.Table({ element: 'funcref', initial: 1 });
        \\funSource.set(0, funInstance.exports.f);
        \\const copyingInstance = new WebAssembly.Instance(new WebAssembly.Module(funCopyBytes), {
        \\  env: { dest: funDest, source: funSource }
        \\});
        \\copyingInstance.exports.run();
        \\copied && funTable.get(0) === funInstance.exports.f && funTable.get(0)() === 42 &&
        \\  funDest.get(0) === funInstance.exports.f;
    );
    try std.testing.expect(initial.isBoolean() and initial.asBool());
    store.collectGarbage();
    const retained = try store.evaluate("bulkWeak.deref() !== undefined && bulkDest.get(0) === bulkWeak.deref()");
    try std.testing.expect(retained.isBoolean() and retained.asBool());
    _ = try store.evaluate("bulkInstance.exports.clear()");
    store.collectGarbage();
    const reclaimed = try store.evaluate("bulkWeak.deref() === undefined && bulkDest.get(0) === null");
    try std.testing.expect(reclaimed.isBoolean() and reclaimed.asBool());
}

test "wasm api Instance exports callable functions and preserves Table identity" {
    const store = try context.Context.createWith(std.testing.allocator, .{ .enable_gc = true });
    defer store.destroy();
    const result = try store.evaluate(
        \\const addBytes = new Uint8Array([0,97,115,109,1,0,0,0,1,7,1,96,2,127,127,1,127,3,2,1,0,7,7,1,3,97,100,100,0,0,10,9,1,7,0,32,0,32,1,106,11]);
        \\const instance = new WebAssembly.Instance(new WebAssembly.Module(addBytes));
        \\const add = instance.exports.add;
        \\const table = new WebAssembly.Table({ element: 'anyfunc', initial: 1, maximum: 2 });
        \\table.set(0, add);
        \\const previous = table.grow(1, add);
        \\add(20, 22) === 42 && add.length === 2 && add.name === 'add' &&
        \\table.get(0) === add && table.get(1) === add && previous === 1 &&
        \\instance instanceof WebAssembly.Instance && Object.getPrototypeOf(instance.exports) === null &&
        \\!Object.isExtensible(instance.exports) &&
        \\Object.prototype.toString.call(instance) === '[object WebAssembly.Instance]';
    );
    try std.testing.expect(result.isBoolean() and result.asBool());
    store.collectGarbage();
    const after_gc = try store.evaluate("instance.exports.add(40, 2) === 42 && table.get(0) === instance.exports.add");
    try std.testing.expect(after_gc.isBoolean() and after_gc.asBool());
}

test "wasm api Instance links JS functions and preserves exceptions and import identity" {
    const store = try context.Context.create(std.testing.allocator);
    defer store.destroy();
    const result = try store.evaluate(
        \\const importExportBytes = new Uint8Array([0,97,115,109,1,0,0,0,1,5,1,96,0,1,127,2,14,1,3,101,110,118,6,97,110,115,119,101,114,0,0,7,10,1,6,97,110,115,119,101,114,0,0]);
        \\const imported = function answer() { return 41; };
        \\const linked = new WebAssembly.Instance(new WebAssembly.Module(importExportBytes), { env: { answer: imported } });
        \\const memoryImportBytes = new Uint8Array([0,97,115,109,1,0,0,0,2,13,1,3,101,110,118,3,109,101,109,2,1,1,2,7,7,1,3,109,101,109,2,0]);
        \\const memory = new WebAssembly.Memory({ initial: 1, maximum: 2 });
        \\const memoryLinked = new WebAssembly.Instance(new WebAssembly.Module(memoryImportBytes), { env: { mem: memory } });
        \\const tableElemBytes = new Uint8Array([0,97,115,109,1,0,0,0,1,5,1,96,0,1,127,2,14,1,3,101,110,118,3,116,97,98,1,112,1,1,1,3,2,1,0,7,5,1,1,102,0,0,9,7,1,0,65,0,11,1,0,10,6,1,4,0,65,42,11]);
        \\const importedTable = new WebAssembly.Table({ element: 'anyfunc', initial: 1, maximum: 1 });
        \\const tableLinked = new WebAssembly.Instance(new WebAssembly.Module(tableElemBytes), { env: { tab: importedTable } });
        \\const startBytes = new Uint8Array([0,97,115,109,1,0,0,0,1,4,1,96,0,0,2,12,1,3,101,110,118,4,98,111,111,109,0,0,8,1,0]);
        \\const marker = new Error('marker'); let same = false, link = false;
        \\try { new WebAssembly.Instance(new WebAssembly.Module(startBytes), { env: { boom() { throw marker; } } }); } catch (e) { same = e === marker; }
        \\try { new WebAssembly.Instance(new WebAssembly.Module(importExportBytes), { env: { answer: 1 } }); } catch (e) { link = e instanceof WebAssembly.LinkError; }
        \\linked.exports.answer() === 41 && linked.exports.answer !== imported &&
        \\memoryLinked.exports.mem === memory && importedTable.get(0) === tableLinked.exports.f &&
        \\importedTable.get(0)() === 42 && same && link;
    );
    try std.testing.expect(result.isBoolean() and result.asBool());
}

test "wasm api exported traps become RuntimeError" {
    const store = try context.Context.create(std.testing.allocator);
    defer store.destroy();
    const result = try store.evaluate(
        \\const trapBytes = new Uint8Array([0,97,115,109,1,0,0,0,1,4,1,96,0,0,3,2,1,0,7,8,1,4,116,114,97,112,0,0,10,5,1,3,0,0,11]);
        \\const trap = new WebAssembly.Instance(new WebAssembly.Module(trapBytes)).exports.trap;
        \\let runtime = false;
        \\try { trap(); } catch (e) { runtime = e instanceof WebAssembly.RuntimeError && e.message.includes('unreachable'); }
        \\runtime;
    );
    try std.testing.expect(result.isBoolean() and result.asBool());
}

test "wasm api trapping start retains applied store mutations" {
    const store = try context.Context.createWith(std.testing.allocator, .{ .enable_gc = true });
    defer store.destroy();
    const setup = try store.evaluate(
        \\const storeBytes = new Uint8Array([
        \\  0x00,0x61,0x73,0x6d,0x01,0x00,0x00,0x00,0x01,0x05,0x01,0x60,0x00,0x01,0x7f,0x03,
        \\  0x03,0x02,0x00,0x00,0x04,0x04,0x01,0x70,0x00,0x01,0x05,0x03,0x01,0x00,0x01,0x07,
        \\  0x31,0x04,0x06,0x6d,0x65,0x6d,0x6f,0x72,0x79,0x02,0x00,0x05,0x74,0x61,0x62,0x6c,
        \\  0x65,0x01,0x00,0x0d,0x67,0x65,0x74,0x20,0x6d,0x65,0x6d,0x6f,0x72,0x79,0x5b,0x30,
        \\  0x5d,0x00,0x00,0x0c,0x67,0x65,0x74,0x20,0x74,0x61,0x62,0x6c,0x65,0x5b,0x30,0x5d,
        \\  0x00,0x01,0x0a,0x11,0x02,0x07,0x00,0x41,0x00,0x2d,0x00,0x00,0x0b,0x07,0x00,0x41,
        \\  0x00,0x11,0x00,0x00,0x0b
        \\]);
        \\const failingBytes = new Uint8Array([
        \\  0x00,0x61,0x73,0x6d,0x01,0x00,0x00,0x00,0x01,0x08,0x02,0x60,0x00,0x01,0x7f,0x60,
        \\  0x00,0x00,0x02,0x1b,0x02,0x02,0x4d,0x73,0x06,0x6d,0x65,0x6d,0x6f,0x72,0x79,0x02,
        \\  0x00,0x01,0x02,0x4d,0x73,0x05,0x74,0x61,0x62,0x6c,0x65,0x01,0x70,0x00,0x01,0x03,
        \\  0x03,0x02,0x00,0x01,0x08,0x01,0x01,0x09,0x07,0x01,0x00,0x41,0x00,0x0b,0x01,0x00,
        \\  0x0a,0x0c,0x02,0x06,0x00,0x41,0xad,0xbd,0x03,0x0b,0x03,0x00,0x00,0x0b,0x0b,0x0b,
        \\  0x01,0x00,0x41,0x00,0x0b,0x05,0x68,0x65,0x6c,0x6c,0x6f
        \\]);
        \\globalThis.startTrapStore = new WebAssembly.Instance(new WebAssembly.Module(storeBytes));
        \\let trapped = false;
        \\try {
        \\  new WebAssembly.Instance(new WebAssembly.Module(failingBytes), { Ms: startTrapStore.exports });
        \\} catch (error) { trapped = error instanceof WebAssembly.RuntimeError; }
        \\trapped;
    );
    try std.testing.expect(setup.isBoolean() and setup.asBool());
    store.collectGarbage();
    const retained = try store.evaluate(
        \\startTrapStore.exports['get memory[0]']() === 104 &&
        \\startTrapStore.exports['get table[0]']() === 0xdead;
    );
    try std.testing.expect(retained.isBoolean() and retained.asBool());
}

test "wasm api Instance wraps defined Memory Table and Global stores" {
    const store = try context.Context.createWith(std.testing.allocator, .{ .enable_gc = true });
    defer store.destroy();
    const result = try store.evaluate(
        \\const memoryBytes = new Uint8Array([0,97,115,109,1,0,0,0,5,4,1,1,1,2,7,10,1,6,109,101,109,111,114,121,2,0]);
        \\const tableBytes = new Uint8Array([0,97,115,109,1,0,0,0,4,5,1,112,1,1,2,7,5,1,1,116,1,0]);
        \\const globalBytes = new Uint8Array([0,97,115,109,1,0,0,0,6,6,1,127,1,65,7,11,7,5,1,1,103,3,0]);
        \\const memory = new WebAssembly.Instance(new WebAssembly.Module(memoryBytes)).exports.memory;
        \\const table = new WebAssembly.Instance(new WebAssembly.Module(tableBytes)).exports.t;
        \\const global = new WebAssembly.Instance(new WebAssembly.Module(globalBytes)).exports.g;
        \\new Uint8Array(memory.buffer)[9] = 33;
        \\const old = memory.buffer;
        \\global.value = 9;
        \\memory instanceof WebAssembly.Memory && memory.grow(1) === 1 && old.detached &&
        \\new Uint8Array(memory.buffer)[9] === 33 && table instanceof WebAssembly.Table &&
        \\table.length === 1 && table.get(0) === null && global instanceof WebAssembly.Global && global.value === 9;
    );
    try std.testing.expect(result.isBoolean() and result.asBool());
    store.collectGarbage();
}
