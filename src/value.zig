const std = @import("std");
const agent = @import("agent.zig");
const Shape = @import("shape.zig").Shape;
const SharedBufferStorage = @import("shared_buffer.zig").SharedBufferStorage;
const gc_runtime = @import("gc_runtime.zig");
const object_profile = @import("object_profile.zig");
const strcell = @import("strcell.zig");
const StringCell = strcell.StringCell;

/// GC insertion barrier for a `Value` stored into a live cell. It records an
/// old-to-young edge for minor collection and shades the child during an active
/// incremental/full mark. Runtime strings may also carry a GC-managed cell;
/// static, arena, and interned strings explicitly remain outside the heap.
inline fn gcBarrier(owner: *Object, v: Value) void {
    if (v.isObject()) {
        // With a managed heap active, every Object participating in a Value
        // store was allocated through gc.allocObj/allocObject. The tag also
        // proves the child is an exact Object payload; arena mode has no strict
        // hook and retains the tolerant no-op fallback.
        const owner_cell: *anyopaque = @ptrCast(owner);
        const child_cell: *anyopaque = @ptrCast(v.asObj());
        if (!gc_runtime.barrierFromManaged(owner_cell, child_cell))
            gc_runtime.barrierFrom(owner_cell, child_cell);
    } else if (v.isString()) {
        const cell = v.asStringCell();
        if (cell.isGcManaged()) {
            const owner_cell: *anyopaque = @ptrCast(owner);
            const child_cell: *anyopaque = @ptrCast(@constCast(cell));
            if (!gc_runtime.barrierFromManaged(owner_cell, child_cell))
                gc_runtime.barrierFrom(owner_cell, child_cell);
        }
    }
}

/// The C-ABI shape of a host (Zig/C) function exposed to JS via
/// `JSObjectMakeFunctionWithCallback`. Kept here so both the interpreter and
/// the C-API layer agree on the type. All ref args are word-sized opaque
/// pointers (JSValueRef / JSObjectRef / JSContextRef in JSC terms).
pub const HostCallback = *const fn (
    ctx: ?*anyopaque,
    function: ?*anyopaque,
    this_object: ?*anyopaque,
    argument_count: usize,
    arguments: [*c]const ?*anyopaque,
    exception: [*c]?*anyopaque,
) callconv(.c) ?*anyopaque;

/// Error set a native builtin may return (mirrors the interpreter's EvalError;
/// error values are global by name, so they coerce). `OptShortCircuit` is an
/// internal control-flow signal natives never actually produce, included only
/// so the sets unify.
pub const HostError = error{ OutOfMemory, Throw, OptShortCircuit };

/// A Zig-native function exposed to JS. Unlike `HostCallback` (the C-ABI JSC
/// shape used across the FFI boundary), this is the in-process hook the
/// interpreter calls directly: `ctx` is the `*Interpreter` (type-erased to
/// avoid an import cycle; cast it back), `this` is the receiver, and the native
/// may allocate via the interpreter's arena and raise JS exceptions. Used for
/// engine builtins and the conformance harness's `assert`.
pub const NativeFn = *const fn (ctx: *anyopaque, this: Value, args: []const Value) HostError!Value;

/// Live JavaScript references held only by an active WebAssembly invocation.
/// The Wasm executor refreshes this stable descriptor before every GC
/// checkpoint; the active Interpreter then publishes it through the same
/// precise-root path as VM operand stacks and frame locals.
pub const WasmException = struct {
    tag: *anyopaque,
    payload: []const WasmSlot,
    externrefs: []const Value,
    owner: *anyopaque,
    /// Stable JS identity for a WebAssembly.Exception. Native exceptions fill
    /// this lazily when they cross into JS; JS-constructed exceptions set it
    /// immediately. The owning exception root list traces the object.
    wrapper: std.atomic.Value(?*Object) = .init(null),
    /// Payload for the built-in JSTag transport. Such exceptions escape back
    /// to JavaScript as the original thrown value, not a wrapper.
    js_exception: Value = Value.undef(),
    is_js_exception: bool = false,
    next: ?*WasmException = null,
    published: std.atomic.Value(bool) = .init(false),
    host_trace_epoch: u64 = 0,
    gc_relocate_epoch: u64 = 0,
    host_trace_next: ?*WasmException = null,
};

/// Active host moving-GC relocation pass epoch mirrored from `gc.zig` so
/// `wasm/exec.zig` deduplicates `GcObject` and `WasmException` relocations
/// across the entire host GC pass rather than per-root (#259).
pub var wasm_relocate_epoch: std.atomic.Value(u64) = .init(0);

pub const WasmGcMarkValueFn = *const fn (*anyopaque, Value) void;
pub const WasmGcRewriteValueFn = *const fn (*anyopaque, *Value) void;
pub const WasmGcReleaseFn = *const fn (*anyopaque, *Object) void;
pub const WasmGcTraceRootsFn = *const fn (*anyopaque, *anyopaque, WasmGcMarkValueFn) void;
pub const WasmGcRelocateRootsFn = *const fn (*anyopaque, *anyopaque, WasmGcRewriteValueFn) void;

/// Type-erased tracing header embedded in every runtime-owned Wasm GC
/// aggregate. Core GC can precisely visit nested JavaScript references
/// without importing the WebAssembly executor (or knowing its object layout).
pub const WasmGcRef = struct {
    context: *anyopaque,
    trace: *const fn (*WasmGcRef, *anyopaque, WasmGcMarkValueFn) void,
    relocate: *const fn (*WasmGcRef, *anyopaque, WasmGcRewriteValueFn) void,
    gc_relocate_epoch: u64 = 0,
};

pub const WasmGlobalRefCell = struct {
    bits: std.atomic.Value(u64) = .init(Value.undef().bits),
    gc_relocate_epoch: u64 = 0,

    pub inline fn load(self: *const WasmGlobalRefCell, comptime order: std.builtin.AtomicOrder) u64 {
        return self.bits.load(order);
    }

    pub inline fn store(self: *WasmGlobalRefCell, raw: u64, comptime order: std.builtin.AtomicOrder) void {
        self.bits.store(raw, order);
    }
};

pub const WasmSlot = union(enum) {
    numeric: u64,
    vector: u128,
    funcref: ?*anyopaque,
    exnref: ?*WasmException,
    externref: Value,
    /// Host reference after `any.convert_extern` removes the external wrapper.
    hostref: Value,
    /// Unboxed low 31 bits for the Wasm GC i31 hierarchy.
    i31ref: u32,
    /// Struct/array identity. The concrete aggregate remains runtime-owned;
    /// this header exposes only precise host-GC tracing.
    gcref: ?*WasmGcRef,
    /// Internal references wrapped by `extern.convert_any`.
    externalized_gcref: *WasmGcRef,
    externalized_i31: u32,

    pub fn numericBits(self: WasmSlot) u64 {
        return switch (self) {
            .numeric => |bits| bits,
            else => unreachable,
        };
    }

    pub fn vectorBits(self: WasmSlot) u128 {
        return switch (self) {
            .vector => |bits| bits,
            else => unreachable,
        };
    }
};

pub const WasmExecutionRoots = struct {
    stack: []const WasmSlot = &.{},
    locals: []const WasmSlot = &.{},
    exceptions: []const *WasmException = &.{},
};

pub const HostClassGetResult = union(enum) {
    unhandled,
    value: Value,
};

pub const HostClassSetResult = union(enum) {
    unhandled,
    declined,
    accepted: bool,
};

pub const HostClassDeleteResult = union(enum) {
    unhandled,
    accepted: bool,
};

pub const HostClassConvertHint = enum { number, string };

/// Type-erased essential-internal-method bridge for embedding-defined classes.
/// The Interpreter pointer is opaque here to avoid a value/interpreter import
/// cycle; C-API implementations cast it back at the boundary.
pub const HostClassHooks = struct {
    get: ?*const fn (*anyopaque, *Object, []const u8) HostError!HostClassGetResult = null,
    set: ?*const fn (*anyopaque, *Object, []const u8, Value) HostError!HostClassSetResult = null,
    has: ?*const fn (*anyopaque, *Object, []const u8) HostError!bool = null,
    delete: ?*const fn (*anyopaque, *Object, []const u8) HostError!HostClassDeleteResult = null,
    attributes: ?*const fn (*anyopaque, *Object, []const u8) HostError!?PropAttr = null,
    /// Use the supplied operation allocator for returned key buffers.
    own_keys: ?*const fn (*anyopaque, *Object, std.mem.Allocator) HostError![]const []const u8 = null,
    is_callable: ?*const fn (*const Object) bool = null,
    is_constructor: ?*const fn (*const Object) bool = null,
    call: ?*const fn (*anyopaque, *Object, Value, []const Value) HostError!Value = null,
    construct: ?*const fn (*anyopaque, *Object, []const Value) HostError!Value = null,
    has_instance: ?*const fn (*anyopaque, *Object, Value) HostError!bool = null,
    convert: ?*const fn (*anyopaque, *Object, HostClassConvertHint) HostError!Value = null,
    /// A moving collection relocated the object. Native handles that name it
    /// by address (its `object_ref`) are pointed at `Object` here; without it a
    /// host callback received the vacated address.
    relocated: ?*const fn (*CApiObjectOwner, *Object) void = null,
};

/// The element type of a typed array (no BigInt variants — those need a BigInt
/// value type). Each carries its byte width and how to read/write a value.
pub const TAKind = enum {
    i8,
    u8,
    u8c, // Uint8ClampedArray
    i16,
    u16,
    i32,
    u32,
    f16,
    f32,
    f64,
    i64, // BigInt64Array  (elements are BigInt)
    u64, // BigUint64Array (elements are BigInt)

    pub fn byteSize(self: TAKind) usize {
        return switch (self) {
            .i8, .u8, .u8c => 1,
            .i16, .u16, .f16 => 2,
            .i32, .u32, .f32 => 4,
            .f64, .i64, .u64 => 8,
        };
    }

    /// The constructor/`Symbol.toStringTag` name (`"Int8Array"`, …).
    pub fn ctorName(self: TAKind) []const u8 {
        return switch (self) {
            .i8 => "Int8Array",
            .u8 => "Uint8Array",
            .u8c => "Uint8ClampedArray",
            .i16 => "Int16Array",
            .u16 => "Uint16Array",
            .i32 => "Int32Array",
            .u32 => "Uint32Array",
            .f16 => "Float16Array",
            .f32 => "Float32Array",
            .f64 => "Float64Array",
            .i64 => "BigInt64Array",
            .u64 => "BigUint64Array",
        };
    }

    /// Whether the element type is BigInt (BigInt64Array / BigUint64Array): such
    /// arrays read/write BigInt values rather than Numbers.
    pub fn isBigInt(self: TAKind) bool {
        return self == .i64 or self == .u64;
    }

    pub fn fromName(name: []const u8) ?TAKind {
        inline for (.{ .i8, .u8, .u8c, .i16, .u16, .i32, .u32, .f16, .f32, .f64, .i64, .u64 }) |k| {
            if (std.mem.eql(u8, name, (@as(TAKind, k)).ctorName())) return k;
        }
        return null;
    }
};

/// Ownership record for an embedder-supplied ArrayBuffer backing store. The
/// record is context-owned (not cell-owned) so arena contexts can release it at
/// teardown while GC contexts may release it earlier from the object finalizer.
/// `release` is idempotent because both paths can observe the same record.
pub const ExternalBufferDeallocator = *const fn (bytes: ?*anyopaque, deallocator_context: ?*anyopaque) callconv(.c) void;

pub const ExternalBufferLease = struct {
    bytes: ?*anyopaque,
    deallocator: ?ExternalBufferDeallocator,
    deallocator_context: ?*anyopaque,
};

pub const ExternalBufferOwner = struct {
    bytes: ?*anyopaque,
    deallocator: ?ExternalBufferDeallocator,
    deallocator_context: ?*anyopaque,
    released: std.atomic.Value(bool) = .init(false),
    release_queued: std.atomic.Value(bool) = .init(false),
    pending_next: ?*ExternalBufferOwner = null,
    owner_list_index: usize = std.math.maxInt(usize),

    pub fn release(self: *ExternalBufferOwner) bool {
        if (self.released.swap(true, .acq_rel)) return false;
        if (self.deallocator) |deallocator| deallocator(self.bytes, self.deallocator_context);
        return true;
    }

    /// Transfer the callback obligation into a backing handle without running
    /// it. Context teardown then sees an already-released owner while the
    /// independently refcounted handle may outlive the VM.
    pub fn take(self: *ExternalBufferOwner) ?ExternalBufferLease {
        if (self.released.swap(true, .acq_rel)) return null;
        return .{
            .bytes = self.bytes,
            .deallocator = self.deallocator,
            .deallocator_context = self.deallocator_context,
        };
    }
};

/// Opaque native equivalent of JSC's independently refcounted ArrayBuffer
/// backing object. It has three ownership domains: the JS wrapper, the owning
/// Context's tracking list, and the generated binding's transferred +1. Native
/// ref/deref operations touch only `external_refs`, so an imbalanced consumer
/// cannot steal the wrapper/tracker references before an underflow is detected.
pub const NativeArrayBufferHandle = struct {
    const global_allocator = if (@import("builtin").link_libc) std.heap.c_allocator else std.heap.smp_allocator;

    const Storage = union(enum) {
        owned: struct {
            buf: []align(8) u8,
            len: usize,
        },
        external: struct {
            lease: ExternalBufferLease,
            len: usize,
        },
        shared: *SharedBufferStorage,
    };

    refcount: std.atomic.Value(usize) = .init(3),
    external_refs: std.atomic.Value(usize) = .init(1),
    wrapper_released: std.atomic.Value(bool) = .init(false),
    tracking_released: std.atomic.Value(bool) = .init(false),
    /// Set once `snapshotBytes()` has exposed a raw slice so subsequent
    /// `.owned` resizes retire the previous slab until `destroy()` (#173).
    snapshot_exposed: std.atomic.Value(bool) = .init(false),
    lock: std.atomic.Mutex = .unlocked,
    storage: Storage,
    /// Previous owned backing slabs retained after growth when concurrent
    /// readers or native handles may still reference an earlier snapshot.
    /// Geometric doubling bounds total retired memory to < max_byte_length,
    /// and all retired slabs are freed together in `destroy()`.
    retired_owned: std.ArrayListUnmanaged([]align(8) u8) = .empty,
    max_byte_length: ?usize,
    shared: bool = false,

    pub fn createOwned(bytes: []const u8, max_byte_length: ?usize) error{OutOfMemory}!*NativeArrayBufferHandle {
        const self = try global_allocator.create(NativeArrayBufferHandle);
        errdefer global_allocator.destroy(self);
        const copy = try global_allocator.alignedAlloc(u8, .@"8", bytes.len);
        errdefer global_allocator.free(copy);
        @memcpy(copy, bytes);
        self.* = .{
            .storage = .{ .owned = .{ .buf = copy, .len = bytes.len } },
            .max_byte_length = max_byte_length,
        };
        return self;
    }

    pub fn createExternal(bytes: []u8, max_byte_length: ?usize) error{OutOfMemory}!*NativeArrayBufferHandle {
        const self = try global_allocator.create(NativeArrayBufferHandle);
        self.* = .{
            .storage = .{ .external = .{
                .lease = .{
                    .bytes = if (bytes.len == 0) null else bytes.ptr,
                    .deallocator = null,
                    .deallocator_context = null,
                },
                .len = bytes.len,
            } },
            .max_byte_length = max_byte_length,
        };
        return self;
    }

    pub fn createShared(storage: *SharedBufferStorage) error{OutOfMemory}!*NativeArrayBufferHandle {
        const retained = storage.tryRetain() orelse return error.OutOfMemory;
        errdefer retained.release();
        const self = try global_allocator.create(NativeArrayBufferHandle);
        self.* = .{
            .storage = .{ .shared = retained },
            .max_byte_length = if (storage.growable) storage.capacity else null,
            .shared = true,
        };
        return self;
    }

    pub fn armExternal(self: *NativeArrayBufferHandle, lease: ExternalBufferLease) void {
        self.lockHandle();
        defer self.lock.unlock();
        std.debug.assert(self.storage == .external);
        self.storage.external.lease = lease;
    }

    pub fn tryRetainExternal(self: *NativeArrayBufferHandle) bool {
        var total = self.refcount.load(.acquire);
        while (true) {
            if (total == 0 or total == std.math.maxInt(usize)) return false;
            if (self.refcount.cmpxchgWeak(total, total + 1, .acq_rel, .acquire)) |observed| {
                total = observed;
                continue;
            }
            break;
        }
        var external = self.external_refs.load(.acquire);
        while (true) {
            if (external == std.math.maxInt(usize)) {
                self.releaseTotal();
                return false;
            }
            if (self.external_refs.cmpxchgWeak(external, external + 1, .acq_rel, .acquire)) |observed| {
                external = observed;
                continue;
            }
            return true;
        }
    }

    pub fn releaseExternal(self: *NativeArrayBufferHandle) bool {
        var current = self.external_refs.load(.acquire);
        while (true) {
            if (current == 0) return false;
            if (self.external_refs.cmpxchgWeak(current, current - 1, .acq_rel, .acquire)) |observed| {
                current = observed;
                continue;
            }
            self.releaseTotal();
            return true;
        }
    }

    pub fn releaseWrapper(self: *NativeArrayBufferHandle) void {
        if (!self.wrapper_released.swap(true, .acq_rel)) self.releaseTotal();
    }

    pub fn releaseTracking(self: *NativeArrayBufferHandle) void {
        if (!self.tracking_released.swap(true, .acq_rel)) self.releaseTotal();
    }

    fn releaseTotal(self: *NativeArrayBufferHandle) void {
        if (self.refcount.fetchSub(1, .release) != 1) return;
        _ = self.refcount.load(.acquire);
        self.destroy();
    }

    fn destroy(self: *NativeArrayBufferHandle) void {
        switch (self.storage) {
            .owned => |owned| global_allocator.free(owned.buf),
            .external => |entry| if (entry.lease.deallocator) |deallocator|
                deallocator(entry.lease.bytes, entry.lease.deallocator_context),
            .shared => |storage| storage.release(),
        }
        for (self.retired_owned.items) |old| global_allocator.free(old);
        self.retired_owned.deinit(global_allocator);
        global_allocator.destroy(self);
    }

    fn lockHandle(self: *NativeArrayBufferHandle) void {
        var spins: usize = 0;
        while (!self.lock.tryLock()) : (spins += 1) {
            if ((spins & 0x3f) == 0x3f) {
                std.Thread.yield() catch {};
            } else {
                std.atomic.spinLoopHint();
            }
        }
    }

    pub fn snapshotBytes(self: *NativeArrayBufferHandle) []u8 {
        self.lockHandle();
        defer self.lock.unlock();
        self.snapshot_exposed.store(true, .release);
        return switch (self.storage) {
            .owned => |owned| owned.buf[0..owned.len],
            .external => |entry| if (entry.lease.bytes) |ptr| @as([*]u8, @ptrCast(ptr))[0..entry.len] else &.{},
            .shared => |storage| storage.slice(),
        };
    }

    pub fn isShared(self: *const NativeArrayBufferHandle) bool {
        return self.shared;
    }

    pub fn isResizable(self: *const NativeArrayBufferHandle) bool {
        return self.max_byte_length != null;
    }

    pub fn resize(self: *NativeArrayBufferHandle, new_len: usize) error{ OutOfMemory, NotResizable, OutOfRange }!void {
        const max = self.max_byte_length orelse return error.NotResizable;
        if (new_len > max) return error.OutOfRange;
        self.lockHandle();
        defer self.lock.unlock();
        switch (self.storage) {
            .owned => |*owned| {
                if (new_len <= owned.buf.len) {
                    if (new_len > owned.len) @memset(owned.buf[owned.len..new_len], 0);
                    owned.len = new_len;
                    return;
                }
                const new_cap = @min(max, @max(new_len, owned.buf.len *| 2));
                const retain_old = owned.buf.len > 0 and (Object.element_locks_enabled.load(.acquire) or self.external_refs.load(.acquire) > 0 or self.snapshot_exposed.load(.acquire));
                if (retain_old) try self.retired_owned.ensureUnusedCapacity(global_allocator, 1);
                const fresh = try global_allocator.alignedAlloc(u8, .@"8", new_cap);
                @memcpy(fresh[0..owned.len], owned.buf[0..owned.len]);
                @memset(fresh[owned.len..new_len], 0);
                const old = owned.buf;
                owned.* = .{ .buf = fresh, .len = new_len };
                if (retain_old) {
                    self.retired_owned.appendAssumeCapacity(old);
                } else {
                    global_allocator.free(old);
                }
            },
            .shared => |storage| {
                storage.grow(new_len) catch |err| switch (err) {
                    error.NotGrowable => return error.NotResizable,
                    error.OutOfRange => return error.OutOfRange,
                };
            },
            else => return error.NotResizable,
        }
    }
};

/// An `ArrayBuffer`'s backing bytes. `detached` is set by `$262.detachArrayBuffer`
/// / transfer; a detached buffer's views read undefined / throw on length checks.
pub const large_array_buffer_mmap_threshold: usize = 64 * 1024 * 1024;

pub fn freeArrayBufferSlab(gpa: std.mem.Allocator, bytes: []u8, mmap_backed: bool) void {
    if (bytes.len == 0) return;
    if (mmap_backed) {
        if (comptime @import("builtin").os.tag == .linux or @import("builtin").os.tag == .macos) {
            const page_size = std.heap.pageSize();
            const aligned_len = std.mem.alignForward(usize, bytes.len, page_size);
            const aligned_ptr: [*]align(std.heap.page_size_min) u8 = @alignCast(bytes.ptr);
            std.posix.munmap(aligned_ptr[0..aligned_len]);
            return;
        }
    }
    gpa.rawFree(bytes, .@"8", @returnAddress());
}

pub const ArrayBufferData = struct {
    lock: std.atomic.Mutex = .unlocked,
    /// Seqlock counter for `local_data` swaps in `resize` (see `bytes`). Even =
    /// stable, odd = swap in progress.
    resize_seq: std.atomic.Value(u32) = .init(0),
    /// Backing bytes of a NON-shared buffer. Arena contexts keep these in the
    /// realm arena; GC contexts allocate them from the context backing
    /// allocator so object finalization can release them on collection. Empty
    /// and unused when `shared` is set — a SharedArrayBuffer's bytes live in
    /// process-wide refcounted storage so they can outlive this realm and be
    /// seen by other agents. Always read the live bytes through `bytes()`,
    /// never this field directly.
    local_data: []u8,
    /// Non-null iff `is_shared`: the cross-agent backing storage. The wrapper
    /// holds one reference, tracked in the owning realm's `RetainList`.
    shared: ?*SharedBufferStorage = null,
    /// Fixed byte length for a SharedArrayBuffer view over a larger shared
    /// slab. WebAssembly.Memory replaces its buffer on grow without detaching
    /// the old one, so every historical wrapper retains its creation length.
    /// Null is the normal growable-SAB behavior: read the storage's live size.
    shared_fixed_byte_length: ?usize = null,
    /// Metadata and `local_data` are owned by the GC finalizer rather than the
    /// arena. Shared buffers set this for the metadata only; their bytes are
    /// owned by `SharedBufferStorage`.
    gc_owned: bool = false,
    /// Non-null for C-API no-copy buffers. The owner record outlives this
    /// metadata and invokes the embedder deallocator exactly once, either from
    /// the GC finalizer or from Context teardown in arena mode.
    external_owner: ?*ExternalBufferOwner = null,
    /// Lazily installed when a generated IDLArrayBufferRef binding transfers a
    /// native +1. The handle owns a backing that can outlive this wrapper/VM.
    native_handle: std.atomic.Value(?*NativeArrayBufferHandle) = .init(null),
    detached_flag: std.atomic.Value(bool) = .init(false),
    /// For a resizable ArrayBuffer (or growable SharedArrayBuffer), the maximum
    /// byte length; null means fixed-length (not resizable/growable).
    max_byte_length: ?usize = null,
    /// A SharedArrayBuffer (never detaches; `grow` only increases length).
    is_shared: bool = false,
    /// An immutable ArrayBuffer (from `transferToImmutable`/`sliceToImmutable`):
    /// fixed-length, never detaches, and rejects every write.
    immutable: bool = false,
    /// The live buffer exposed by a WebAssembly.Memory. Ordinary JS transfer
    /// operations must not detach it; only Memory.grow may replace/detach it.
    is_wasm_memory: bool = false,
    /// Under parallel mode (`Object.element_locks_enabled`), lock-free `bytes()`
    /// seqlock readers may briefly observe the previous `local_data` slice across
    /// `ArrayBuffer.prototype.resize`. Retain replaced slabs here until GC
    /// finalization instead of freeing them immediately (#147).
    retired_local_data: std.ArrayListUnmanaged(RetiredLocalData) = .empty,
    /// True when `local_data` is backed by a lazy anonymous `mmap` mapping
    /// (for large ArrayBuffers >= `large_array_buffer_mmap_threshold`) and
    /// must be released via `munmap` rather than `gpa.rawFree`.
    mmap_backed: bool = false,

    pub const RetiredLocalData = struct {
        bytes: []u8,
        mmap_backed: bool = false,
    };

    /// The buffer's live bytes: the shared storage's published slice for a
    /// SharedArrayBuffer (always current, even after another realm grows it),
    /// the arena bytes otherwise.
    /// A resize swaps `local_data` (ptr+len) under `lockBuffer`; an unlocked
    /// reader here could otherwise read a torn ptr/len (→ OOB). Under parallel
    /// mode, read it through a seqlock against `resize_seq` (bumped odd→even
    /// around the swap in `arrayBufferResize`). Default engine: the gate is off,
    /// so this stays a single field load. Callers that already hold `lockBuffer`
    /// (the Atomics paths) see a stable `resize_seq` and return on the first try —
    /// no re-entrancy, no deadlock.
    pub inline fn bytes(self: *const ArrayBufferData) []u8 {
        if (self.shared) |s| return if (self.shared_fixed_byte_length) |len| s.fixedSlice(len) else s.slice();
        if (@constCast(&self.native_handle).load(.acquire)) |handle| return handle.snapshotBytes();
        if (!Object.element_locks_enabled.load(.monotonic)) return self.local_data;
        // Seqlock read: ptr+len accessed with relaxed atomics (a plain mov each,
        // so even a retried read is a non-racing atomic access — TSan-clean), and
        // the seqcount makes the pair consistent across a concurrent resize swap.
        const ld = &@constCast(self).local_data;
        const sc = &@constCast(self).resize_seq;
        while (true) {
            const s1 = sc.load(.acquire);
            if ((s1 & 1) != 0) { // writer mid-swap
                std.atomic.spinLoopHint();
                continue;
            }
            const p = @atomicLoad([*]u8, &ld.ptr, .monotonic);
            const l = @atomicLoad(usize, &ld.len, .monotonic);
            // Re-read the seqcount with a no-op acq_rel RMW (Zig has no standalone
            // fence): its release ordering keeps the ptr/len loads from being
            // reordered past it, so a torn pair can't slip through the check.
            if (sc.fetchAdd(0, .acq_rel) == s1) return p[0..l];
            std.atomic.spinLoopHint();
        }
    }

    /// Swap `local_data` to `fresh` as a seqlock writer: odd during the swap,
    /// even after; ptr/len stored with relaxed atomics to pair with `bytes()`.
    /// Caller holds `lockBuffer` (writers serialized).
    pub fn swapLocalData(self: *ArrayBufferData, fresh: []u8) void {
        _ = self.resize_seq.fetchAdd(1, .acq_rel); // → odd
        @atomicStore([*]u8, &self.local_data.ptr, fresh.ptr, .monotonic);
        @atomicStore(usize, &self.local_data.len, fresh.len, .monotonic);
        _ = self.resize_seq.fetchAdd(1, .release); // → even
    }

    /// The detach flag, accessed atomically: a peer thread can `transfer`/detach
    /// a (non-shared) buffer while another reads it (no-GIL). A single bool is one
    /// byte, so `.monotonic` is a plain load/store — it just marks the access
    /// synchronized for ThreadSanitizer.
    pub inline fn isDetached(self: *const ArrayBufferData) bool {
        return @constCast(self).detached_flag.load(.monotonic);
    }
    pub inline fn setDetached(self: *ArrayBufferData, v: bool) void {
        self.detached_flag.store(v, .monotonic);
    }

    pub fn lockBuffer(self: *const ArrayBufferData) void {
        var spins: usize = 0;
        const mutex = &@constCast(self).lock;
        while (!mutex.tryLock()) : (spins += 1) {
            if ((spins & 0x3f) == 0x3f) {
                std.Thread.yield() catch {};
            } else {
                std.atomic.spinLoopHint();
            }
        }
    }

    pub fn unlockBuffer(self: *const ArrayBufferData) void {
        @constCast(self).lock.unlock();
    }

    /// Whether a bulk-byte op (a `copyWithin` memmove, etc.) must hold
    /// `lockBuffer` across pointer resolution through `bytes()` and the copy.
    ///
    /// A non-shared buffer's `resize` swaps `local_data` and then FREES the old
    /// backing (interpreter `arrayBufferResizeFn`), so under no-GIL a peer
    /// resizing mid-copy can pull the base out from under an in-flight memmove —
    /// a use-after-free / torn copy. Locking serializes against the swap+free
    /// exactly as `taRead`/`taWrite` do. Shared buffers never take it (storage is
    /// page-reserved to the max and never freed on grow; the per-wrapper mutex
    /// gives no cross-agent exclusion regardless), and the gate stays off in the
    /// default single-threaded engine, where there is no concurrent resizer.
    pub inline fn needsElementLock(self: *const ArrayBufferData) bool {
        return !self.is_shared and Object.element_locks_enabled.load(.monotonic);
    }

    /// Read ordinary (non-`Atomics`) bytes from a buffer. Shared bytes use
    /// monotonic byte atomics so overlapping ordinary/atomic accesses are a
    /// defined host operation and remain visible to ThreadSanitizer. Reading
    /// one byte at a time deliberately preserves JavaScript's permitted
    /// tearing for multi-byte ordinary accesses.
    pub fn readUnordered(self: *const ArrayBufferData, bytes_: []const u8, offset: usize, len: usize, endian: std.builtin.Endian) u64 {
        var raw: u64 = 0;
        for (0..len) |i| {
            const source = if (endian == .little) i else len - 1 - i;
            const byte = if (self.is_shared)
                @atomicLoad(u8, @constCast(&bytes_[offset + source]), .monotonic)
            else
                bytes_[offset + source];
            raw |= @as(u64, byte) << @intCast(i * 8);
        }
        return raw;
    }

    /// Write ordinary bytes, paired with `readUnordered`. Each shared byte is
    /// independently atomic; the complete multi-byte value is not.
    pub fn writeUnordered(self: *const ArrayBufferData, bytes_: []u8, offset: usize, len: usize, endian: std.builtin.Endian, raw: u64) void {
        for (0..len) |i| {
            const dest = if (endian == .little) i else len - 1 - i;
            const byte: u8 = @truncate(raw >> @intCast(i * 8));
            if (self.is_shared)
                @atomicStore(u8, &bytes_[offset + dest], byte, .monotonic)
            else
                bytes_[offset + dest] = byte;
        }
    }
};

/// Memmove between ArrayBuffer byte ranges without introducing host data races
/// when either backing is shared. Pointer ordering also handles two distinct
/// SharedArrayBuffer wrappers over the same storage.
pub fn copyArrayBufferBytes(dest_buf: *ArrayBufferData, dest_bytes: []u8, dest_offset: usize, source_buf: *const ArrayBufferData, source_bytes: []const u8, source_offset: usize, len: usize) void {
    if (!dest_buf.is_shared and !source_buf.is_shared) {
        const to = dest_bytes[dest_offset..][0..len];
        const from = source_bytes[source_offset..][0..len];
        if (@intFromPtr(to.ptr) <= @intFromPtr(from.ptr))
            std.mem.copyForwards(u8, to, from)
        else
            std.mem.copyBackwards(u8, to, from);
        return;
    }

    const dest_address = @intFromPtr(dest_bytes.ptr + dest_offset);
    const source_address = @intFromPtr(source_bytes.ptr + source_offset);
    if (dest_address > source_address and dest_address < source_address + len) {
        var i = len;
        while (i > 0) {
            i -= 1;
            dest_buf.writeUnordered(dest_bytes, dest_offset + i, 1, .little, source_buf.readUnordered(source_bytes, source_offset + i, 1, .little));
        }
    } else {
        for (0..len) |i|
            dest_buf.writeUnordered(dest_bytes, dest_offset + i, 1, .little, source_buf.readUnordered(source_bytes, source_offset + i, 1, .little));
    }
}

pub fn writeArrayBufferBytes(dest_buf: *ArrayBufferData, dest_bytes: []u8, dest_offset: usize, source: []const u8) void {
    if (!dest_buf.is_shared) {
        @memcpy(dest_bytes[dest_offset..][0..source.len], source);
        return;
    }
    for (source, 0..) |byte, i| dest_buf.writeUnordered(dest_bytes, dest_offset + i, 1, .little, byte);
}

fn taOrdinaryReadRaw(buf: *const ArrayBufferData, bytes_: []u8, offset: usize, kind: TAKind) u64 {
    if (!buf.is_shared) {
        const p = bytes_.ptr + offset;
        return switch (kind) {
            .i8, .u8, .u8c => p[0],
            .i16, .u16, .f16 => std.mem.readInt(u16, p[0..2], .little),
            .i32, .u32, .f32 => std.mem.readInt(u32, p[0..4], .little),
            .f64, .i64, .u64 => std.mem.readInt(u64, p[0..8], .little),
        };
    }
    const p = bytes_.ptr + offset;
    // ECMAScript IsNoTearConfiguration requires unordered integer TypedArray
    // elements (other than the one-byte clamped distinction) to be read as one
    // no-tear event. Float and BigInt unordered reads may tear byte-by-byte.
    // Guard `@alignCast` against unaligned external buffers (#172).
    return switch (kind) {
        .i8, .u8, .u8c => @atomicLoad(u8, @as(*u8, @ptrCast(p)), .monotonic),
        .i16, .u16 => if (isElemAligned(p, 2)) @atomicLoad(u16, @as(*u16, @ptrCast(@alignCast(p))), .monotonic) else buf.readUnordered(bytes_, offset, 2, .little),
        .i32, .u32 => if (isElemAligned(p, 4)) @atomicLoad(u32, @as(*u32, @ptrCast(@alignCast(p))), .monotonic) else buf.readUnordered(bytes_, offset, 4, .little),
        else => buf.readUnordered(bytes_, offset, kind.byteSize(), .little),
    };
}

fn taOrdinaryWriteRaw(buf: *const ArrayBufferData, bytes_: []u8, offset: usize, kind: TAKind, raw: u64) void {
    if (!buf.is_shared) {
        const p = bytes_.ptr + offset;
        switch (kind) {
            .i8, .u8, .u8c => p[0] = @truncate(raw),
            .i16, .u16, .f16 => std.mem.writeInt(u16, p[0..2], @truncate(raw), .little),
            .i32, .u32, .f32 => std.mem.writeInt(u32, p[0..4], @truncate(raw), .little),
            .f64, .i64, .u64 => std.mem.writeInt(u64, p[0..8], raw, .little),
        }
        return;
    }
    const p = bytes_.ptr + offset;
    switch (kind) {
        .i8, .u8, .u8c => @atomicStore(u8, @as(*u8, @ptrCast(p)), @truncate(raw), .monotonic),
        .i16, .u16 => if (isElemAligned(p, 2)) @atomicStore(u16, @as(*u16, @ptrCast(@alignCast(p))), @truncate(raw), .monotonic) else buf.writeUnordered(bytes_, offset, 2, .little, raw),
        .i32, .u32 => if (isElemAligned(p, 4)) @atomicStore(u32, @as(*u32, @ptrCast(@alignCast(p))), @truncate(raw), .monotonic) else buf.writeUnordered(bytes_, offset, 4, .little, raw),
        else => buf.writeUnordered(bytes_, offset, kind.byteSize(), .little, raw),
    }
}

test "ArrayBuffer ordinary shared accesses are host-race-free" {
    const storage = try SharedBufferStorage.create(64, null);
    defer storage.release();
    var buffer = ArrayBufferData{
        .local_data = &.{},
        .shared = storage,
        .is_shared = true,
    };
    var start = std.atomic.Value(bool).init(false);

    const AtomicSide = struct {
        fn run(shared: *SharedBufferStorage, ready: *std.atomic.Value(bool)) void {
            const words: [*]u32 = @ptrCast(@alignCast(shared.slice().ptr));
            while (!ready.load(.acquire)) std.atomic.spinLoopHint();
            for (0..20_000) |i| {
                @atomicStore(u32, &words[0], @truncate(i), .seq_cst);
                _ = @atomicLoad(u32, &words[2], .seq_cst);
            }
        }
    };
    const thread = try std.Thread.spawn(.{}, AtomicSide.run, .{ storage, &start });
    start.store(true, .release);
    const bytes_ = buffer.bytes();
    for (0..20_000) |i| {
        _ = taOrdinaryReadRaw(&buffer, bytes_, 0, .u32);
        taOrdinaryWriteRaw(&buffer, bytes_, 8, .u32, i);
        writeArrayBufferBytes(&buffer, bytes_, 16, &[_]u8{ 1, 2, 3, 4, 5, 6, 7, 8 });
        copyArrayBufferBytes(&buffer, bytes_, 17, &buffer, bytes_, 16, 7);
    }
    thread.join();

    try std.testing.expect(buffer.readUnordered(bytes_, 0, 4, .little) < 20_000);
}

/// Read typed-array element `i` (within bounds, buffer attached) as a Number.
pub fn taRead(ta: *const TypedArrayData, i: usize) Value {
    const buf = ta.buffer.arrayBuffer().?;
    const locked = buf.needsElementLock();
    if (locked) buf.lockBuffer();
    defer if (locked) buf.unlockBuffer();
    const bytes = buf.bytes();
    const off = ta.byte_offset + i * ta.kind.byteSize();
    // A resizable buffer may have shrunk below the view's cached length; reading
    // out of bounds returns 0 rather than a panic.
    if (off + ta.kind.byteSize() > bytes.len) return Value.num(0);
    return Value.num(taNumberFromRaw(ta.kind, taOrdinaryReadRaw(buf, bytes, off, ta.kind)));
}

/// The Number that an element's little-endian bytes stand for.
inline fn taNumberFromRaw(kind: TAKind, raw: u64) f64 {
    return switch (kind) {
        .i8 => @floatFromInt(@as(i8, @bitCast(@as(u8, @truncate(raw))))),
        .u8, .u8c => @floatFromInt(@as(u8, @truncate(raw))),
        .i16 => @floatFromInt(@as(i16, @bitCast(@as(u16, @truncate(raw))))),
        .u16 => @floatFromInt(@as(u16, @truncate(raw))),
        .i32 => @floatFromInt(@as(i32, @bitCast(@as(u32, @truncate(raw))))),
        .u32 => @floatFromInt(@as(u32, @truncate(raw))),
        .f16 => @floatCast(@as(f16, @bitCast(@as(u16, @truncate(raw))))),
        .f32 => @floatCast(@as(f32, @bitCast(@as(u32, @truncate(raw))))),
        .f64 => @bitCast(raw),
        // A BigInt element read as a Number is lossy, but keeps the Number-typed
        // method paths crash-free; the interpreter's index get uses `taReadBig`.
        .i64 => @floatFromInt(@as(i64, @bitCast(raw))),
        .u64 => @floatFromInt(raw),
    };
}

/// Read a BigInt typed-array element `i` as an `i128` (the raw 64-bit value,
/// sign-extended for BigInt64Array).
pub fn taReadBig(ta: *const TypedArrayData, i: usize) i128 {
    const buf = ta.buffer.arrayBuffer().?;
    const locked = buf.needsElementLock();
    if (locked) buf.lockBuffer();
    defer if (locked) buf.unlockBuffer();
    const bytes = buf.bytes();
    const off = ta.byte_offset + i * ta.kind.byteSize();
    if (off + 8 > bytes.len) return 0;
    const raw = taOrdinaryReadRaw(buf, bytes, off, ta.kind);
    return switch (ta.kind) {
        .i64 => @as(i64, @bitCast(raw)),
        .u64 => @as(i128, raw),
        else => 0,
    };
}

/// Write a BigInt typed-array element `i` from an `i128` (the low 64 bits).
pub fn taWriteBig(ta: *const TypedArrayData, i: usize, val: i128) void {
    const buf = ta.buffer.arrayBuffer().?;
    const locked = buf.needsElementLock();
    if (locked) buf.lockBuffer();
    defer if (locked) buf.unlockBuffer();
    const bytes = buf.bytes();
    const off = ta.byte_offset + i * ta.kind.byteSize();
    if (off + 8 > bytes.len) return;
    const low: u64 = @truncate(@as(u128, @bitCast(val)));
    taOrdinaryWriteRaw(buf, bytes, off, ta.kind, low);
}

/// Fold a BigInt (either inline i128 or arbitrary-precision decimal `bigIntText`)
/// modulo 2^64 into an unsigned 64-bit two's-complement bit pattern.
pub fn bigIntLow64(o: *const Object) u64 {
    if (o.bigIntText()) |text| {
        const neg = text.len > 0 and text[0] == '-';
        const digits = if (neg) text[1..] else text;
        var acc: u64 = 0;
        for (digits) |c| {
            if (c < '0' or c > '9') continue;
            acc = acc *% 10 +% @as(u64, c - '0');
        }
        return if (neg) 0 -% acc else acc;
    }
    return @truncate(@as(u128, @bitCast(o.bigIntValue())));
}

/// ToInt of `num` truncated to a wrapping integer width (NaN/±Inf → 0).
fn taToInt(comptime T: type, num: f64) T {
    if (std.math.isNan(num) or std.math.isInf(num)) return 0;
    const bits = @bitSizeOf(T);
    if (bits == 64) {
        const raw = Value.uint64FromF64(num);
        return if (@typeInfo(T).int.signedness == .signed) @bitCast(raw) else raw;
    }
    if (bits <= 32) {
        const min_v: f64 = @floatFromInt(std.math.minInt(T));
        const max_v: f64 = @floatFromInt(std.math.maxInt(T));
        if (num >= min_v and num <= max_v) return @intFromFloat(@trunc(num));
    }
    const two_pow: f64 = comptime std.math.pow(f64, 2, @floatFromInt(bits));
    var m = @mod(@trunc(num), two_pow); // wrap into [0, 2^bits)
    if (m < 0) m += two_pow;
    // For a signed target, map the upper half [2^(bits-1), 2^bits) to negatives.
    if (@typeInfo(T).int.signedness == .signed and m >= two_pow / 2) m -= two_pow;
    return @intFromFloat(m);
}

/// Write Number `num` into typed-array element `i`, coercing to the element type
/// (integer wrap, Uint8Clamped rounding/clamping, float narrowing).
pub fn taWrite(ta: *const TypedArrayData, i: usize, num: f64) void {
    const buf = ta.buffer.arrayBuffer().?;
    const locked = buf.needsElementLock();
    if (locked) buf.lockBuffer();
    defer if (locked) buf.unlockBuffer();
    const bytes = buf.bytes();
    const off = ta.byte_offset + i * ta.kind.byteSize();
    if (off + ta.kind.byteSize() > bytes.len) return; // shrunk resizable buffer
    taOrdinaryWriteRaw(buf, bytes, off, ta.kind, taRawFromNumber(ta.kind, num));
}

/// The little-endian bytes of the element that `num` converts to.
inline fn taRawFromNumber(kind: TAKind, num: f64) u64 {
    return switch (kind) {
        .i8 => @as(u8, @bitCast(taToInt(i8, num))),
        .u8 => taToInt(u8, num),
        .u8c => blk: {
            // ToUint8Clamp: NaN→0, round-half-to-even, clamp [0,255].
            if (std.math.isNan(num) or num <= 0) {
                break :blk 0;
            } else if (num >= 255) {
                break :blk 255;
            } else {
                const f = @floor(num);
                const rounded: f64 = if (num - f == 0.5)
                    (if (@mod(f, 2) == 0) f else f + 1)
                else
                    @round(num);
                break :blk @as(u8, @intFromFloat(rounded));
            }
        },
        .i16 => @as(u16, @bitCast(taToInt(i16, num))),
        .u16 => taToInt(u16, num),
        .i32 => @as(u32, @bitCast(taToInt(i32, num))),
        .u32 => taToInt(u32, num),
        .f16 => @as(u16, @bitCast(@as(f16, @floatCast(num)))),
        .f32 => @as(u32, @bitCast(@as(f32, @floatCast(num)))),
        .f64 => @bitCast(num),
        // A Number written to a BigInt array is only reached via the lossy
        // Number-typed method paths; the index set uses `taWriteBig`.
        .i64 => @as(u64, @bitCast(taToInt(i64, num))),
        .u64 => taToInt(u64, num),
    };
}

/// Read element `index` if that takes no coordination and yields a Number, or
/// null for the general path (which also tells an index that is out of range).
/// Runs no user code and allocates nothing.
pub inline fn taReadPlain(ta: *const TypedArrayData, index: usize) ?Value {
    if (ta.kind.isBigInt()) return null;
    const p = ta.plainElement(index, false) orelse return null;
    const raw: u64 = switch (ta.kind.byteSize()) {
        1 => p[0],
        2 => std.mem.readInt(u16, p[0..2], .little),
        4 => std.mem.readInt(u32, p[0..4], .little),
        else => std.mem.readInt(u64, p[0..8], .little),
    };
    return Value.num(taNumberFromRaw(ta.kind, raw));
}

/// Store a Number in element `index` if that takes no coordination; false
/// sends the caller to the general path. Runs no user code.
pub inline fn taWritePlain(ta: *const TypedArrayData, index: usize, num: f64) bool {
    if (ta.kind.isBigInt()) return false;
    const p = ta.plainElement(index, true) orelse return false;
    const raw = taRawFromNumber(ta.kind, num);
    switch (ta.kind.byteSize()) {
        1 => p[0] = @truncate(raw),
        2 => std.mem.writeInt(u16, p[0..2], @truncate(raw), .little),
        4 => std.mem.writeInt(u32, p[0..4], @truncate(raw), .little),
        else => std.mem.writeInt(u64, p[0..8], raw, .little),
    }
    return true;
}

// ---- Atomic element access (the `Atomics.*` fast paths) -------------------
//
// Each helper performs ONE SeqCst hardware atomic on the element's bytes, so
// racing agents over a SharedArrayBuffer can never tear an element or lose an
// update. Raw bits travel as zero-extended u64 (preserving full 64-bit
// precision for BigInt views, which the f64 route cannot). Alignment is
// guaranteed: element offsets are spec-forced multiples of the element size,
// and buffer allocations are at least 8-byte aligned (shared slabs are
// page-aligned; `makeArrayBuffer` aligns its arena bytes). The byte order
// matches the non-atomic paths' explicit little-endian on every supported
// target. Out-of-bounds (a shrunk resizable buffer) mirrors `taRead`/`taWrite`:
// loads read 0, stores no-op.

/// The element's byte address, or null when the view is out of bounds.
fn taElemPtr(ta: *const TypedArrayData, i: usize) ?[*]u8 {
    const b = ta.buffer.arrayBuffer().?.bytes();
    const off = ta.byte_offset + i * ta.kind.byteSize();
    if (off + ta.kind.byteSize() > b.len) return null;
    return b.ptr + off;
}

/// Whether an atomic op on `buf` must hold `lockBuffer` around the WHOLE op
/// (element-pointer resolution through `bytes()` plus the hardware atomic).
///
/// A non-shared ArrayBuffer's `resize` swaps `local_data` and then FREES the old
/// backing (interpreter `arrayBufferResizeFn`), so a peer thread resizing under
/// no-GIL can otherwise pull the base out from under an atomic that already
/// resolved its element pointer — a use-after-free that reads a stale/foreign
/// value. Serializing against the swap+free (exactly as `taRead`/`taWrite` do)
/// closes the window: an atomic holding the lock blocks the resize's swap, and
/// once the resize has swapped every later atomic resolves the fresh base.
///
/// Shared buffers never take this lock: their storage is page-reserved to the
/// maximum and never freed on grow, and each agent holds a distinct wrapper (so
/// this per-wrapper mutex gives no cross-agent exclusion regardless) — the
/// hardware atomic alone orders concurrent agents. The gate also stays off in
/// the default single-threaded engine, where there is no concurrent resizer.
inline fn atomicNeedsLock(buf: *const ArrayBufferData) bool {
    return buf.needsElementLock();
}

/// The element address as a typed pointer (alignment guaranteed, see above).
fn elemAs(comptime T: type, p: [*]u8) *T {
    return @ptrCast(@alignCast(p));
}

/// Sign-aware conversion of raw element bits to a Number (integer kinds only;
/// BigInt/float kinds never take this path).
pub fn taRawToF64(kind: TAKind, raw: u64) f64 {
    return switch (kind) {
        .i8 => @floatFromInt(@as(i8, @bitCast(@as(u8, @truncate(raw))))),
        .u8, .u8c => @floatFromInt(@as(u8, @truncate(raw))),
        .i16 => @floatFromInt(@as(i16, @bitCast(@as(u16, @truncate(raw))))),
        .u16 => @floatFromInt(@as(u16, @truncate(raw))),
        .i32 => @floatFromInt(@as(i32, @bitCast(@as(u32, @truncate(raw))))),
        .u32 => @floatFromInt(@as(u32, @truncate(raw))),
        else => 0,
    };
}

/// Wrap an integer Number into the element type, as zero-extended raw bits
/// (the atomic-path counterpart of `taToInt` + write).
pub fn taNumToRaw(kind: TAKind, num: f64) u64 {
    return switch (kind) {
        .i8 => @as(u8, @bitCast(taToInt(i8, num))),
        .u8, .u8c => taToInt(u8, num),
        .i16 => @as(u16, @bitCast(taToInt(i16, num))),
        .u16 => taToInt(u16, num),
        .i32 => @as(u32, @bitCast(taToInt(i32, num))),
        .u32 => taToInt(u32, num),
        .i64 => @as(u64, @bitCast(taToInt(i64, num))),
        .u64 => taToInt(u64, num),
        else => 0,
    };
}

inline fn isElemAligned(p: [*]const u8, size: usize) bool {
    return (@intFromPtr(p) & (size - 1)) == 0;
}

fn readUnalignedLittle(p: [*]const u8, size: usize) u64 {
    return switch (size) {
        1 => p[0],
        2 => std.mem.readInt(u16, p[0..2], .little),
        4 => std.mem.readInt(u32, p[0..4], .little),
        else => std.mem.readInt(u64, p[0..8], .little),
    };
}

fn writeUnalignedLittle(p: [*]u8, size: usize, raw: u64) void {
    switch (size) {
        1 => p[0] = @truncate(raw),
        2 => std.mem.writeInt(u16, p[0..2], @truncate(raw), .little),
        4 => std.mem.writeInt(u32, p[0..4], @truncate(raw), .little),
        else => std.mem.writeInt(u64, p[0..8], raw, .little),
    }
}

fn applyUnalignedRmw(comptime op: std.builtin.AtomicRmwOp, old: u64, raw: u64, size: usize) u64 {
    const mask: u64 = switch (size) {
        1 => 0xff,
        2 => 0xffff,
        4 => 0xffff_ffff,
        else => std.math.maxInt(u64),
    };
    const next: u64 = switch (op) {
        .Add => old +% raw,
        .Sub => old -% raw,
        .And => old & raw,
        .Or => old | raw,
        .Xor => old ^ raw,
        .Xchg => raw,
        else => unreachable,
    };
    return next & mask;
}

pub fn taAtomicLoadRaw(ta: *const TypedArrayData, i: usize) u64 {
    return taAtomicLoadRawWithLock(ta, i, false);
}

pub fn taAtomicLoadRawWithLock(ta: *const TypedArrayData, i: usize, already_locked: bool) u64 {
    const buf = ta.buffer.arrayBuffer().?;
    const locked = !already_locked and atomicNeedsLock(buf);
    if (locked) buf.lockBuffer();
    defer {
        if (locked) buf.unlockBuffer();
    }
    const p = taElemPtr(ta, i) orelse return 0;
    const sz = ta.kind.byteSize();
    if (!isElemAligned(p, sz)) {
        const need_unaligned_lock = !already_locked and !locked;
        if (need_unaligned_lock) buf.lockBuffer();
        defer if (need_unaligned_lock) buf.unlockBuffer();
        const lp = taElemPtr(ta, i) orelse return 0;
        return readUnalignedLittle(lp, sz);
    }
    return switch (sz) {
        1 => @atomicLoad(u8, elemAs(u8, p), .seq_cst),
        2 => @atomicLoad(u16, elemAs(u16, p), .seq_cst),
        4 => @atomicLoad(u32, elemAs(u32, p), .seq_cst),
        else => @atomicLoad(u64, elemAs(u64, p), .seq_cst),
    };
}

pub fn taAtomicStoreRaw(ta: *const TypedArrayData, i: usize, raw: u64) void {
    taAtomicStoreRawWithLock(ta, i, raw, false);
}

pub fn taAtomicStoreRawWithLock(ta: *const TypedArrayData, i: usize, raw: u64, already_locked: bool) void {
    const buf = ta.buffer.arrayBuffer().?;
    const locked = !already_locked and atomicNeedsLock(buf);
    if (locked) buf.lockBuffer();
    defer {
        if (locked) buf.unlockBuffer();
    }
    const p = taElemPtr(ta, i) orelse return;
    const sz = ta.kind.byteSize();
    if (!isElemAligned(p, sz)) {
        const need_unaligned_lock = !already_locked and !locked;
        if (need_unaligned_lock) buf.lockBuffer();
        defer if (need_unaligned_lock) buf.unlockBuffer();
        const lp = taElemPtr(ta, i) orelse return;
        writeUnalignedLittle(lp, sz, raw);
        return;
    }
    switch (sz) {
        1 => @atomicStore(u8, elemAs(u8, p), @truncate(raw), .seq_cst),
        2 => @atomicStore(u16, elemAs(u16, p), @truncate(raw), .seq_cst),
        4 => @atomicStore(u32, elemAs(u32, p), @truncate(raw), .seq_cst),
        else => @atomicStore(u64, elemAs(u64, p), raw, .seq_cst),
    }
}

/// One atomic read-modify-write; returns the previous raw bits. Integer ops
/// wrap modulo the element width, matching the spec's modular arithmetic.
pub fn taAtomicRmwRaw(comptime op: std.builtin.AtomicRmwOp, ta: *const TypedArrayData, i: usize, raw: u64) u64 {
    return taAtomicRmwRawWithLock(op, ta, i, raw, false);
}

pub fn taAtomicRmwRawWithLock(comptime op: std.builtin.AtomicRmwOp, ta: *const TypedArrayData, i: usize, raw: u64, already_locked: bool) u64 {
    const buf = ta.buffer.arrayBuffer().?;
    const locked = !already_locked and atomicNeedsLock(buf);
    if (locked) buf.lockBuffer();
    defer {
        if (locked) buf.unlockBuffer();
    }
    const p = taElemPtr(ta, i) orelse return 0;
    const sz = ta.kind.byteSize();
    if (!isElemAligned(p, sz)) {
        const need_unaligned_lock = !already_locked and !locked;
        if (need_unaligned_lock) buf.lockBuffer();
        defer if (need_unaligned_lock) buf.unlockBuffer();
        const lp = taElemPtr(ta, i) orelse return 0;
        const old = readUnalignedLittle(lp, sz);
        writeUnalignedLittle(lp, sz, applyUnalignedRmw(op, old, raw, sz));
        return old;
    }
    return switch (sz) {
        1 => @atomicRmw(u8, elemAs(u8, p), op, @truncate(raw), .seq_cst),
        2 => @atomicRmw(u16, elemAs(u16, p), op, @truncate(raw), .seq_cst),
        4 => @atomicRmw(u32, elemAs(u32, p), op, @truncate(raw), .seq_cst),
        else => @atomicRmw(u64, elemAs(u64, p), op, raw, .seq_cst),
    };
}

/// One atomic compare-exchange; returns the previous raw bits (== `expected`
/// when the swap happened, per `Atomics.compareExchange` semantics).
pub fn taAtomicCasRaw(ta: *const TypedArrayData, i: usize, expected: u64, replacement: u64) u64 {
    return taAtomicCasRawWithLock(ta, i, expected, replacement, false);
}

pub fn taAtomicCasRawWithLock(ta: *const TypedArrayData, i: usize, expected: u64, replacement: u64, already_locked: bool) u64 {
    const buf = ta.buffer.arrayBuffer().?;
    const locked = !already_locked and atomicNeedsLock(buf);
    if (locked) buf.lockBuffer();
    defer {
        if (locked) buf.unlockBuffer();
    }
    const p = taElemPtr(ta, i) orelse return 0;
    const sz = ta.kind.byteSize();
    if (!isElemAligned(p, sz)) {
        const need_unaligned_lock = !already_locked and !locked;
        if (need_unaligned_lock) buf.lockBuffer();
        defer if (need_unaligned_lock) buf.unlockBuffer();
        const lp = taElemPtr(ta, i) orelse return 0;
        const mask: u64 = switch (sz) {
            1 => 0xff,
            2 => 0xffff,
            4 => 0xffff_ffff,
            else => std.math.maxInt(u64),
        };
        const old = readUnalignedLittle(lp, sz);
        if (old == (expected & mask)) writeUnalignedLittle(lp, sz, replacement);
        return old;
    }
    switch (sz) {
        1 => {
            const e: u8 = @truncate(expected);
            return @cmpxchgStrong(u8, elemAs(u8, p), e, @truncate(replacement), .seq_cst, .seq_cst) orelse e;
        },
        2 => {
            const e: u16 = @truncate(expected);
            return @cmpxchgStrong(u16, elemAs(u16, p), e, @truncate(replacement), .seq_cst, .seq_cst) orelse e;
        },
        4 => {
            const e: u32 = @truncate(expected);
            return @cmpxchgStrong(u32, elemAs(u32, p), e, @truncate(replacement), .seq_cst, .seq_cst) orelse e;
        },
        else => return @cmpxchgStrong(u64, elemAs(u64, p), expected, replacement, .seq_cst, .seq_cst) orelse expected,
    }
}

/// A typed-array view: `length` elements of `kind`, starting at `byte_offset`
/// into `buffer`'s bytes.
pub const TypedArrayData = struct {
    buffer: *Object,
    byte_offset: usize,
    length: usize,
    kind: TAKind,
    /// Bun's `Buffer` is a Uint8Array subclass. Keep that identity on the live
    /// view even before the rest of the Buffer private ABI is installed so
    /// native constructors and the later `JSBuffer__isBuffer` boundary agree.
    is_buffer: bool = false,
    /// A length-tracking view (created without an explicit length on a resizable
    /// ArrayBuffer): its length follows the buffer's current size rather than the
    /// cached `length`.
    track_length: bool = false,

    /// The view's current element length, or null if it is out of bounds (the
    /// backing resizable buffer shrank below it) or detached. A length-tracking
    /// view recomputes from the live buffer size; a fixed view keeps `length`
    /// unless its range no longer fits.
    pub fn currentLength(self: *const TypedArrayData) ?usize {
        const buf = self.buffer.arrayBuffer() orelse return null;
        if (buf.isDetached()) return null;
        const byte_len = buf.bytes().len;
        const esz = self.kind.byteSize();
        if (self.byte_offset > byte_len) return null;
        const avail = byte_len - self.byte_offset;
        if (self.track_length) return avail / esz;
        if (self.length > avail / esz) return null;
        return self.length;
    }

    /// The address of element `index` of a fixed-length view on a buffer that
    /// only this thread uses, or null: for a shared or detached buffer, one
    /// whose bytes a native handle holds, a view that follows its buffer's
    /// size or no longer fits in it, and an index that is out of range.
    pub inline fn plainElement(self: *const TypedArrayData, index: usize, write: bool) ?[*]u8 {
        const buf = self.buffer.arrayBuffer() orelse return null;
        if (self.track_length or buf.shared != null or buf.isDetached() or (write and buf.immutable)) return null;
        if (@constCast(&buf.native_handle).load(.acquire) != null) return null;
        if (Object.element_locks_enabled.load(.monotonic)) return null;
        const bytes = buf.local_data;
        const size = self.kind.byteSize();
        if (self.byte_offset > bytes.len or self.length > (bytes.len - self.byte_offset) / size or index >= self.length) return null;
        return bytes.ptr + self.byte_offset + index * size;
    }
};

/// A `DataView`: a typed read/write window of `byte_length` bytes starting at
/// `byte_offset` into `buffer`'s bytes, with per-access endianness.
pub const DataViewData = struct {
    buffer: *Object,
    byte_offset: usize,
    byte_length: usize,
    /// A length-tracking DataView (no explicit byteLength on a resizable buffer).
    track_length: bool = false,

    /// The view's current byte length, or null if it is out of bounds (the
    /// resizable buffer shrank below it) or detached.
    pub fn currentByteLength(self: *const DataViewData) ?usize {
        const buf = self.buffer.arrayBuffer() orelse return null;
        if (buf.isDetached()) return null;
        const byte_len = buf.bytes().len;
        if (self.byte_offset > byte_len) return null;
        const avail = byte_len - self.byte_offset;
        if (self.track_length) return avail;
        if (self.byte_length > avail) return null;
        return self.byte_length;
    }
};

/// Internal slots for the `Temporal.*` types. One flat record covers every
/// kind (the `kind` tag selects which fields are meaningful), keeping the
/// `Object` footprint to a single pointer.
pub const TemporalData = struct {
    pub const Kind = enum { instant, plain_date, plain_time, plain_date_time, plain_year_month, plain_month_day, duration, zoned_date_time };
    kind: Kind,
    // ISO date components (PlainDate/DateTime/YearMonth/MonthDay/ZonedDateTime).
    year: i32 = 0,
    month: u8 = 1,
    day: u8 = 1,
    // ISO time components (PlainTime/DateTime/ZonedDateTime).
    hour: u8 = 0,
    minute: u8 = 0,
    second: u8 = 0,
    millisecond: u16 = 0,
    microsecond: u16 = 0,
    nanosecond: u16 = 0,
    // Instant / ZonedDateTime: nanoseconds since the Unix epoch.
    epoch_ns: i128 = 0,
    // ZonedDateTime time zone: its identifier and (for fixed-offset zones) the
    // UTC offset in nanoseconds. IANA-named zones without DST data use offset 0.
    tz_name: []const u8 = "UTC",
    tz_offset_ns: i64 = 0,
    // Duration components (signed, may be fractional only for the smallest set).
    dur: [10]f64 = .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }, // years,months,weeks,days,hours,minutes,seconds,ms,us,ns
    // The calendar identifier for a date-bearing value. "iso8601" is the default
    // and the only one whose date arithmetic is the engine's native (proleptic
    // Gregorian) math; other ids (e.g. "gregory") share that math but differ in
    // era/eraYear reflection and the toString `[u-ca=…]` annotation.
    calendar: []const u8 = "iso8601",
};

/// Immutable ECMA-402 Intl.Locale internal slots. The canonical string is a
/// strong GC edge retained by the branded object; byte ranges point into that
/// string and make reflection a bounds check instead of reparsing BCP 47.
pub const IntlLocaleData = struct {
    pub const Range = struct {
        start: usize,
        end: usize,

        pub fn bytes(self: Range, tag: []const u8) []const u8 {
            std.debug.assert(self.start <= self.end and self.end <= tag.len);
            return tag[self.start..self.end];
        }

        pub fn fromSlice(tag: []const u8, part: []const u8) Range {
            const start = @intFromPtr(part.ptr) - @intFromPtr(tag.ptr);
            std.debug.assert(start <= tag.len and part.len <= tag.len - start);
            return .{ .start = start, .end = start + part.len };
        }
    };

    locale: Value = Value.undef(),
    base_name: Range = .{ .start = 0, .end = 0 },
    language: Range = .{ .start = 0, .end = 0 },
    script: ?Range = null,
    region: ?Range = null,
    variants: ?Range = null,
    calendar: ?Range = null,
    case_first: ?Range = null,
    collation: ?Range = null,
    first_day_of_week: ?Range = null,
    hour_cycle: ?Range = null,
    numbering_system: ?Range = null,
    numeric: bool = false,
};

/// Fully resolved, immutable Intl.NumberFormat state. User option getters and
/// coercions run before this record is published; steady formatting can then
/// read native fields without re-entering ordinary JavaScript property lookup.
pub const IntlNumberFormatData = struct {
    pub const Grouping = enum(u8) { off, min2, auto, always };

    locale: []const u8 = "en",
    resolved_locale: []const u8 = "en",
    numbering_system: []const u8 = "latn",
    style: []const u8 = "decimal",
    currency: ?[]const u8 = null,
    currency_display: []const u8 = "symbol",
    currency_sign: []const u8 = "standard",
    unit: ?[]const u8 = null,
    unit_display: []const u8 = "short",
    notation: []const u8 = "standard",
    compact_display: []const u8 = "short",
    sign_display: []const u8 = "auto",
    rounding_mode: []const u8 = "halfExpand",
    rounding_priority: []const u8 = "auto",
    trailing_zero_display: []const u8 = "auto",
    minimum_integer_digits: u8 = 1,
    minimum_fraction_digits: u8 = 0,
    maximum_fraction_digits: u8 = 3,
    minimum_significant_digits: ?u8 = null,
    maximum_significant_digits: ?u8 = null,
    rounding_increment: u16 = 1,
    grouping: Grouping = .auto,
    fraction_digits_explicit: bool = false,
    owned_strings: [5]?[]u8 = .{ null, null, null, null, null },

    pub fn deinit(self: *IntlNumberFormatData, allocator: std.mem.Allocator) void {
        for (self.owned_strings) |bytes| if (bytes) |owned| allocator.free(owned);
        self.owned_strings = .{ null, null, null, null, null };
    }
};

/// Fully resolved, immutable Intl.DateTimeFormat state. Constructor option
/// observation completes before publication; every slice which can originate
/// in movable JavaScript or arena storage is copied into object-owned backing.
pub const IntlDateTimeFormatData = struct {
    pub const HourCycle = enum(u8) {
        none,
        h11,
        h12,
        h23,
        h24,

        pub fn fromString(bytes: []const u8) HourCycle {
            const pairs = [_]struct { []const u8, HourCycle }{
                .{ "h11", .h11 },
                .{ "h12", .h12 },
                .{ "h23", .h23 },
                .{ "h24", .h24 },
            };
            for (pairs) |pair| if (std.mem.eql(u8, bytes, pair[0])) return pair[1];
            return .none;
        }

        pub fn string(self: HourCycle) []const u8 {
            return switch (self) {
                .none => "",
                .h11 => "h11",
                .h12 => "h12",
                .h23 => "h23",
                .h24 => "h24",
            };
        }

        /// ECMA-402 limits [[HourCycle]] to this closed set. Static cells keep
        /// resolvedOptions reflection allocation-free without interning or a
        /// mutable cache shared by realms.
        pub fn value(self: HourCycle) ?Value {
            return switch (self) {
                .none => null,
                .h11 => Value.str("h11"),
                .h12 => Value.str("h12"),
                .h23 => Value.str("h23"),
                .h24 => Value.str("h24"),
            };
        }
    };

    pub const Field = enum(u8) {
        none,
        numeric,
        two_digit,
        long,
        short,
        narrow,
        full,
        medium,
        short_offset,
        long_offset,
        short_generic,
        long_generic,

        pub fn fromString(bytes: []const u8) Field {
            const pairs = [_]struct { []const u8, Field }{
                .{ "numeric", .numeric },
                .{ "2-digit", .two_digit },
                .{ "long", .long },
                .{ "short", .short },
                .{ "narrow", .narrow },
                .{ "full", .full },
                .{ "medium", .medium },
                .{ "shortOffset", .short_offset },
                .{ "longOffset", .long_offset },
                .{ "shortGeneric", .short_generic },
                .{ "longGeneric", .long_generic },
            };
            for (pairs) |pair| if (std.mem.eql(u8, bytes, pair[0])) return pair[1];
            return .none;
        }

        pub fn string(self: Field) []const u8 {
            return switch (self) {
                .none => "",
                .numeric => "numeric",
                .two_digit => "2-digit",
                .long => "long",
                .short => "short",
                .narrow => "narrow",
                .full => "full",
                .medium => "medium",
                .short_offset => "shortOffset",
                .long_offset => "longOffset",
                .short_generic => "shortGeneric",
                .long_generic => "longGeneric",
            };
        }

        /// ECMA-402 resolved component/style names are a closed set. Project
        /// them through immutable cells so reflection does not manufacture a
        /// managed copy of native enum state on every resolvedOptions call.
        pub fn value(self: Field) ?Value {
            return switch (self) {
                .none => null,
                .numeric => Value.str("numeric"),
                .two_digit => Value.str("2-digit"),
                .long => Value.str("long"),
                .short => Value.str("short"),
                .narrow => Value.str("narrow"),
                .full => Value.str("full"),
                .medium => Value.str("medium"),
                .short_offset => Value.str("shortOffset"),
                .long_offset => Value.str("longOffset"),
                .short_generic => Value.str("shortGeneric"),
                .long_generic => Value.str("longGeneric"),
            };
        }
    };

    /// The selected DateTime Format Record distinguishes a pattern's ordinary
    /// AM/PM marker from a requested flexible day-period field. Both reflect a
    /// closed ECMA-402 width, but formatting must not turn AM/PM into a flexible
    /// phrase merely because resolvedOptions reports "short".
    pub const DayPeriod = enum(u8) {
        none,
        am_pm_narrow,
        am_pm_short,
        am_pm_long,
        flexible_narrow,
        flexible_short,
        flexible_long,

        pub fn fromRequested(bytes: []const u8) DayPeriod {
            if (std.mem.eql(u8, bytes, "narrow")) return .flexible_narrow;
            if (std.mem.eql(u8, bytes, "short")) return .flexible_short;
            if (std.mem.eql(u8, bytes, "long")) return .flexible_long;
            return .none;
        }

        pub fn field(self: DayPeriod) Field {
            return switch (self) {
                .none => .none,
                .am_pm_narrow, .flexible_narrow => .narrow,
                .am_pm_short, .flexible_short => .short,
                .am_pm_long, .flexible_long => .long,
            };
        }

        pub fn isFlexible(self: DayPeriod) bool {
            return switch (self) {
                .flexible_narrow, .flexible_short, .flexible_long => true,
                .none, .am_pm_narrow, .am_pm_short, .am_pm_long => false,
            };
        }
    };

    locale: []const u8 = "en",
    resolved_locale: []const u8 = "en",
    calendar: []const u8 = "gregory",
    numbering_system: []const u8 = "latn",
    hour_cycle: HourCycle = .none,
    time_zone: []const u8 = "UTC",

    // Effective fields consumed by format/formatToParts. Date/time styles are
    // expanded once when this record is installed.
    weekday: Field = .none,
    era: Field = .none,
    year: Field = .none,
    month: Field = .none,
    day: Field = .none,
    day_period: DayPeriod = .none,
    hour: Field = .none,
    minute: Field = .none,
    second: Field = .none,
    time_zone_name: Field = .none,
    fractional_second_digits: u8 = 0,

    // Styles still select the effective fields above, but resolvedOptions
    // projects only dateStyle/timeStyle for a style record.
    date_style: Field = .none,
    time_style: Field = .none,

    hour12: bool = true,
    defaults_applied: bool = false,
    allow_temporal_zoned_date_time: bool = false,
    owned_bytes: ?[]u8 = null,

    pub fn deinit(self: *IntlDateTimeFormatData, allocator: std.mem.Allocator) void {
        if (self.owned_bytes) |owned| allocator.free(owned);
        self.owned_bytes = null;
    }
};

/// Fully resolved, immutable Intl.Collator state. Constructor option
/// observation completes before publication; the locale is copied into
/// object-owned backing while every other field is a closed native enum.
pub const IntlCollatorData = struct {
    pub const Usage = enum(u8) {
        sort,
        search,

        pub fn fromString(name: []const u8) Usage {
            return if (std.mem.eql(u8, name, "search")) .search else .sort;
        }

        pub fn string(self: Usage) []const u8 {
            return @tagName(self);
        }

        pub fn value(self: Usage) Value {
            return switch (self) {
                .sort => Value.str("sort"),
                .search => Value.str("search"),
            };
        }
    };

    pub const Collation = enum(u8) {
        default,
        emoji,
        eor,
        phonebk,

        pub fn fromString(name: []const u8) Collation {
            if (std.mem.eql(u8, name, "emoji")) return .emoji;
            if (std.mem.eql(u8, name, "eor")) return .eor;
            if (std.mem.eql(u8, name, "phonebk")) return .phonebk;
            return .default;
        }

        pub fn string(self: Collation) []const u8 {
            return @tagName(self);
        }

        pub fn value(self: Collation) Value {
            return switch (self) {
                .default => Value.str("default"),
                .emoji => Value.str("emoji"),
                .eor => Value.str("eor"),
                .phonebk => Value.str("phonebk"),
            };
        }
    };

    pub const Sensitivity = enum(u8) {
        base,
        accent,
        case,
        variant,

        pub fn fromString(name: []const u8) Sensitivity {
            if (std.mem.eql(u8, name, "base")) return .base;
            if (std.mem.eql(u8, name, "accent")) return .accent;
            if (std.mem.eql(u8, name, "case")) return .case;
            return .variant;
        }

        pub fn string(self: Sensitivity) []const u8 {
            return @tagName(self);
        }

        pub fn value(self: Sensitivity) Value {
            return switch (self) {
                .base => Value.str("base"),
                .accent => Value.str("accent"),
                .case => Value.str("case"),
                .variant => Value.str("variant"),
            };
        }
    };

    pub const CaseFirst = enum(u8) {
        upper,
        lower,
        off,

        pub fn fromString(name: []const u8) CaseFirst {
            if (std.mem.eql(u8, name, "upper")) return .upper;
            if (std.mem.eql(u8, name, "lower")) return .lower;
            return .off;
        }

        pub fn string(self: CaseFirst) []const u8 {
            return if (self == .off) "false" else @tagName(self);
        }

        pub fn value(self: CaseFirst) Value {
            return switch (self) {
                .upper => Value.str("upper"),
                .lower => Value.str("lower"),
                .off => Value.str("false"),
            };
        }
    };

    locale: []const u8 = "en",
    usage: Usage = .sort,
    collation: Collation = .default,
    sensitivity: Sensitivity = .variant,
    case_first: CaseFirst = .off,
    ignore_punctuation: bool = false,
    numeric: bool = false,
    owned_locale: ?[]u8 = null,

    pub fn deinit(self: *IntlCollatorData, allocator: std.mem.Allocator) void {
        if (self.owned_locale) |owned| allocator.free(owned);
        self.owned_locale = null;
    }
};

/// Fully resolved, immutable Intl.DisplayNames state. All observable option
/// reads complete before publication; steady `of` and `resolvedOptions` calls
/// use closed enums plus one object-owned locale copy.
pub const IntlDisplayNamesData = struct {
    pub const Style = enum(u8) {
        narrow,
        short,
        long,

        pub fn fromString(name: []const u8) Style {
            if (std.mem.eql(u8, name, "narrow")) return .narrow;
            if (std.mem.eql(u8, name, "short")) return .short;
            return .long;
        }

        pub fn string(self: Style) []const u8 {
            return @tagName(self);
        }

        pub fn value(self: Style) Value {
            return switch (self) {
                .narrow => Value.str("narrow"),
                .short => Value.str("short"),
                .long => Value.str("long"),
            };
        }
    };

    pub const Kind = enum(u8) {
        language,
        region,
        script,
        currency,
        calendar,
        date_time_field,

        pub fn fromString(name: []const u8) Kind {
            if (std.mem.eql(u8, name, "region")) return .region;
            if (std.mem.eql(u8, name, "script")) return .script;
            if (std.mem.eql(u8, name, "currency")) return .currency;
            if (std.mem.eql(u8, name, "calendar")) return .calendar;
            if (std.mem.eql(u8, name, "dateTimeField")) return .date_time_field;
            return .language;
        }

        pub fn string(self: Kind) []const u8 {
            return switch (self) {
                .date_time_field => "dateTimeField",
                else => @tagName(self),
            };
        }

        pub fn value(self: Kind) Value {
            return switch (self) {
                .language => Value.str("language"),
                .region => Value.str("region"),
                .script => Value.str("script"),
                .currency => Value.str("currency"),
                .calendar => Value.str("calendar"),
                .date_time_field => Value.str("dateTimeField"),
            };
        }
    };

    pub const Fallback = enum(u8) {
        code,
        none,

        pub fn fromString(name: []const u8) Fallback {
            return if (std.mem.eql(u8, name, "none")) .none else .code;
        }

        pub fn string(self: Fallback) []const u8 {
            return @tagName(self);
        }

        pub fn value(self: Fallback) Value {
            return switch (self) {
                .code => Value.str("code"),
                .none => Value.str("none"),
            };
        }
    };

    pub const LanguageDisplay = enum(u8) {
        dialect,
        standard,

        pub fn fromString(name: []const u8) LanguageDisplay {
            return if (std.mem.eql(u8, name, "standard")) .standard else .dialect;
        }

        pub fn string(self: LanguageDisplay) []const u8 {
            return @tagName(self);
        }

        pub fn value(self: LanguageDisplay) Value {
            return switch (self) {
                .dialect => Value.str("dialect"),
                .standard => Value.str("standard"),
            };
        }
    };

    locale: []const u8 = "en",
    /// Index into the generated immutable DisplayNames locale table. Public
    /// construction resolves unsupported locale families to the English bundle.
    locale_data_index: ?u8 = null,
    style: Style = .long,
    kind: Kind = .language,
    fallback: Fallback = .code,
    language_display: LanguageDisplay = .dialect,
    owned_locale: ?[]u8 = null,

    pub fn deinit(self: *IntlDisplayNamesData, allocator: std.mem.Allocator) void {
        if (self.owned_locale) |owned| allocator.free(owned);
        self.owned_locale = null;
    }
};

/// Fully resolved, immutable Intl.RelativeTimeFormat state. Constructor option
/// observation finishes before this record is published; formatting threads
/// subsequently read only owned strings and closed enums.
pub const IntlRelativeTimeFormatData = struct {
    pub const Style = enum(u8) {
        long,
        short,
        narrow,

        pub fn fromString(name: []const u8) Style {
            if (std.mem.eql(u8, name, "short")) return .short;
            if (std.mem.eql(u8, name, "narrow")) return .narrow;
            return .long;
        }

        pub fn string(self: Style) []const u8 {
            return @tagName(self);
        }

        pub fn value(self: Style) Value {
            return switch (self) {
                .long => Value.str("long"),
                .short => Value.str("short"),
                .narrow => Value.str("narrow"),
            };
        }
    };

    pub const Numeric = enum(u8) {
        always,
        auto,

        pub fn fromString(name: []const u8) Numeric {
            return if (std.mem.eql(u8, name, "auto")) .auto else .always;
        }

        pub fn string(self: Numeric) []const u8 {
            return @tagName(self);
        }

        pub fn value(self: Numeric) Value {
            return switch (self) {
                .always => Value.str("always"),
                .auto => Value.str("auto"),
            };
        }
    };

    locale: []const u8 = "en",
    numbering_system: []const u8 = "latn",
    style: Style = .long,
    numeric: Numeric = .always,
    owned_locale: ?[]u8 = null,
    owned_numbering_system: ?[]u8 = null,

    pub fn deinit(self: *IntlRelativeTimeFormatData, allocator: std.mem.Allocator) void {
        if (self.owned_locale) |owned| allocator.free(owned);
        if (self.owned_numbering_system) |owned| allocator.free(owned);
        self.owned_locale = null;
        self.owned_numbering_system = null;
    }
};

/// Fully resolved, immutable Intl.ListFormat state. Locale/type/style are
/// observed and normalized once, then published as owned native data for all
/// steady formatting and reflection calls.
pub const IntlListFormatData = struct {
    pub const Kind = enum(u8) {
        conjunction,
        disjunction,
        unit,

        pub fn fromString(name: []const u8) Kind {
            if (std.mem.eql(u8, name, "disjunction")) return .disjunction;
            if (std.mem.eql(u8, name, "unit")) return .unit;
            return .conjunction;
        }

        pub fn string(self: Kind) []const u8 {
            return @tagName(self);
        }

        pub fn value(self: Kind) Value {
            return switch (self) {
                .conjunction => Value.str("conjunction"),
                .disjunction => Value.str("disjunction"),
                .unit => Value.str("unit"),
            };
        }
    };

    pub const Style = enum(u8) {
        long,
        short,
        narrow,

        pub fn fromString(name: []const u8) Style {
            if (std.mem.eql(u8, name, "short")) return .short;
            if (std.mem.eql(u8, name, "narrow")) return .narrow;
            return .long;
        }

        pub fn string(self: Style) []const u8 {
            return @tagName(self);
        }

        pub fn value(self: Style) Value {
            return switch (self) {
                .long => Value.str("long"),
                .short => Value.str("short"),
                .narrow => Value.str("narrow"),
            };
        }
    };

    locale: []const u8 = "en",
    kind: Kind = .conjunction,
    style: Style = .long,
    owned_locale: ?[]u8 = null,

    pub fn deinit(self: *IntlListFormatData, allocator: std.mem.Allocator) void {
        if (self.owned_locale) |owned| allocator.free(owned);
        self.owned_locale = null;
    }
};

/// Fully resolved, immutable Intl.Segmenter formatter state. Per-input segment
/// data and mutable iterator cursors remain separate object-owned records.
pub const IntlSegmenterData = struct {
    pub const Granularity = enum(u8) {
        grapheme,
        word,
        sentence,

        pub fn fromString(name: []const u8) Granularity {
            if (std.mem.eql(u8, name, "word")) return .word;
            if (std.mem.eql(u8, name, "sentence")) return .sentence;
            return .grapheme;
        }

        pub fn string(self: Granularity) []const u8 {
            return @tagName(self);
        }

        pub fn value(self: Granularity) Value {
            return switch (self) {
                .grapheme => Value.str("grapheme"),
                .word => Value.str("word"),
                .sentence => Value.str("sentence"),
            };
        }
    };

    locale: []const u8 = "en",
    granularity: Granularity = .grapheme,
    owned_locale: ?[]u8 = null,

    pub fn deinit(self: *IntlSegmenterData, allocator: std.mem.Allocator) void {
        if (self.owned_locale) |owned| allocator.free(owned);
        self.owned_locale = null;
    }
};

pub const IntlPluralRulesData = struct {
    pub const Kind = enum(u8) {
        cardinal,
        ordinal,
        pub fn fromString(s: []const u8) Kind {
            return if (std.mem.eql(u8, s, "ordinal")) .ordinal else .cardinal;
        }
        pub fn string(self: Kind) []const u8 {
            return @tagName(self);
        }
        pub fn value(self: Kind) Value {
            return switch (self) {
                .cardinal => Value.str("cardinal"),
                .ordinal => Value.str("ordinal"),
            };
        }
    };
    pub const Notation = enum(u8) {
        standard,
        scientific,
        engineering,
        compact,
        pub fn fromString(s: []const u8) Notation {
            if (std.mem.eql(u8, s, "scientific")) return .scientific;
            if (std.mem.eql(u8, s, "engineering")) return .engineering;
            if (std.mem.eql(u8, s, "compact")) return .compact;
            return .standard;
        }
        pub fn string(self: Notation) []const u8 {
            return @tagName(self);
        }
        pub fn value(self: Notation) Value {
            return switch (self) {
                .standard => Value.str("standard"),
                .scientific => Value.str("scientific"),
                .engineering => Value.str("engineering"),
                .compact => Value.str("compact"),
            };
        }
    };
    pub const CompactDisplay = enum(u8) {
        short,
        long,
        pub fn fromString(s: []const u8) CompactDisplay {
            return if (std.mem.eql(u8, s, "long")) .long else .short;
        }
        pub fn string(self: CompactDisplay) []const u8 {
            return @tagName(self);
        }
        pub fn value(self: CompactDisplay) Value {
            return switch (self) {
                .short => Value.str("short"),
                .long => Value.str("long"),
            };
        }
    };
    pub const RoundingMode = enum(u8) {
        ceil,
        floor,
        expand,
        trunc,
        half_ceil,
        half_floor,
        half_expand,
        half_trunc,
        half_even,
        pub fn fromString(s: []const u8) RoundingMode {
            if (std.mem.eql(u8, s, "ceil")) return .ceil;
            if (std.mem.eql(u8, s, "floor")) return .floor;
            if (std.mem.eql(u8, s, "expand")) return .expand;
            if (std.mem.eql(u8, s, "trunc")) return .trunc;
            if (std.mem.eql(u8, s, "halfCeil")) return .half_ceil;
            if (std.mem.eql(u8, s, "halfFloor")) return .half_floor;
            if (std.mem.eql(u8, s, "halfTrunc")) return .half_trunc;
            if (std.mem.eql(u8, s, "halfEven")) return .half_even;
            return .half_expand;
        }
        pub fn string(self: RoundingMode) []const u8 {
            return switch (self) {
                .half_ceil => "halfCeil",
                .half_floor => "halfFloor",
                .half_expand => "halfExpand",
                .half_trunc => "halfTrunc",
                .half_even => "halfEven",
                else => @tagName(self),
            };
        }
        pub fn value(self: RoundingMode) Value {
            return switch (self) {
                .ceil => Value.str("ceil"),
                .floor => Value.str("floor"),
                .expand => Value.str("expand"),
                .trunc => Value.str("trunc"),
                .half_ceil => Value.str("halfCeil"),
                .half_floor => Value.str("halfFloor"),
                .half_expand => Value.str("halfExpand"),
                .half_trunc => Value.str("halfTrunc"),
                .half_even => Value.str("halfEven"),
            };
        }
    };
    pub const RoundingPriority = enum(u8) {
        auto,
        more_precision,
        less_precision,
        pub fn fromString(s: []const u8) RoundingPriority {
            if (std.mem.eql(u8, s, "morePrecision")) return .more_precision;
            if (std.mem.eql(u8, s, "lessPrecision")) return .less_precision;
            return .auto;
        }
        pub fn string(self: RoundingPriority) []const u8 {
            return switch (self) {
                .more_precision => "morePrecision",
                .less_precision => "lessPrecision",
                .auto => "auto",
            };
        }
        pub fn value(self: RoundingPriority) Value {
            return switch (self) {
                .more_precision => Value.str("morePrecision"),
                .less_precision => Value.str("lessPrecision"),
                .auto => Value.str("auto"),
            };
        }
    };
    pub const TrailingZeroDisplay = enum(u8) {
        auto,
        strip_if_integer,
        pub fn fromString(s: []const u8) TrailingZeroDisplay {
            return if (std.mem.eql(u8, s, "stripIfInteger")) .strip_if_integer else .auto;
        }
        pub fn string(self: TrailingZeroDisplay) []const u8 {
            return if (self == .strip_if_integer) "stripIfInteger" else "auto";
        }
        pub fn value(self: TrailingZeroDisplay) Value {
            return if (self == .strip_if_integer) Value.str("stripIfInteger") else Value.str("auto");
        }
    };

    locale: []const u8 = "en",
    kind: Kind = .cardinal,
    notation: Notation = .standard,
    compact_display: CompactDisplay = .short,
    minimum_integer_digits: u8 = 1,
    minimum_fraction_digits: u8 = 0,
    maximum_fraction_digits: u8 = 3,
    fraction_digits_explicit: bool = false,
    minimum_significant_digits: ?u8 = null,
    maximum_significant_digits: ?u8 = null,
    rounding_increment: u16 = 1,
    rounding_mode: RoundingMode = .half_expand,
    rounding_priority: RoundingPriority = .auto,
    trailing_zero_display: TrailingZeroDisplay = .auto,
    owned_locale: ?[]u8 = null,

    pub fn deinit(self: *IntlPluralRulesData, allocator: std.mem.Allocator) void {
        if (self.owned_locale) |owned| allocator.free(owned);
        self.owned_locale = null;
    }
};

/// Fully resolved, immutable Intl.DurationFormat state. Constructor option
/// observation and the ten-unit style cascade finish before publication, so
/// formatting and reflection read only owned strings and closed native fields.
pub const IntlDurationFormatData = struct {
    pub const Style = enum(u8) {
        long,
        short,
        narrow,
        digital,

        pub fn fromString(name: []const u8) Style {
            if (std.mem.eql(u8, name, "long")) return .long;
            if (std.mem.eql(u8, name, "narrow")) return .narrow;
            if (std.mem.eql(u8, name, "digital")) return .digital;
            return .short;
        }

        pub fn string(self: Style) []const u8 {
            return @tagName(self);
        }

        pub fn value(self: Style) Value {
            return switch (self) {
                .long => Value.str("long"),
                .short => Value.str("short"),
                .narrow => Value.str("narrow"),
                .digital => Value.str("digital"),
            };
        }
    };

    pub const UnitStyle = enum(u8) {
        long,
        short,
        narrow,
        numeric,
        two_digit,

        pub fn fromString(name: []const u8) UnitStyle {
            if (std.mem.eql(u8, name, "long")) return .long;
            if (std.mem.eql(u8, name, "narrow")) return .narrow;
            if (std.mem.eql(u8, name, "numeric")) return .numeric;
            if (std.mem.eql(u8, name, "2-digit")) return .two_digit;
            return .short;
        }

        pub fn string(self: UnitStyle) []const u8 {
            return if (self == .two_digit) "2-digit" else @tagName(self);
        }

        pub fn value(self: UnitStyle) Value {
            return switch (self) {
                .long => Value.str("long"),
                .short => Value.str("short"),
                .narrow => Value.str("narrow"),
                .numeric => Value.str("numeric"),
                .two_digit => Value.str("2-digit"),
            };
        }

        pub fn isNumeric(self: UnitStyle) bool {
            return self == .numeric or self == .two_digit;
        }
    };

    pub const Display = enum(u8) {
        always,
        auto,

        pub fn fromString(name: []const u8) Display {
            return if (std.mem.eql(u8, name, "auto")) .auto else .always;
        }

        pub fn string(self: Display) []const u8 {
            return @tagName(self);
        }

        pub fn value(self: Display) Value {
            return if (self == .auto) Value.str("auto") else Value.str("always");
        }
    };

    locale: []const u8 = "en",
    numbering_system: []const u8 = "latn",
    style: Style = .short,
    unit_styles: [10]UnitStyle = @splat(.short),
    unit_displays: [10]Display = @splat(.auto),
    fractional_digits: ?u8 = null,
    owned_locale: ?[]u8 = null,
    owned_numbering_system: ?[]u8 = null,

    pub fn deinit(self: *IntlDurationFormatData, allocator: std.mem.Allocator) void {
        if (self.owned_locale) |owned| allocator.free(owned);
        if (self.owned_numbering_system) |owned| allocator.free(owned);
        self.owned_locale = null;
        self.owned_numbering_system = null;
    }
};

/// State for a lazy Iterator Helper (the object returned by `map`/`filter`/…).
pub const IterHelper = struct {
    pub const Kind = enum(u8) { map, filter, take, drop, flat_map, wrap, concat, zip, zip_keyed };
    lock: std.atomic.Mutex = .unlocked,
    src: Value, // the underlying iterator (its `.next()` is pulled)
    next_method: Value = Value.undef(), // captured once (GetIteratorDirect); called per step
    kind: Kind,
    func: Value = Value.undef(), // mapper/filterer/flatMapper; or zip_keyed's key array
    counter: f64 = 0, // index argument to the callback
    limit: f64 = 0, // take/drop count; or zip mode (0 shortest, 1 longest, 2 strict)
    inner: ?Value = null, // flat_map's current inner iterator; or zip's per-source done-flag array
    inner_next: Value = Value.undef(), // flat_map/concat inner `next`; or zip's per-source `next` array
    padding: Value = Value.undef(), // zip(longest)'s per-source padding values
    done: bool = false,
    started: bool = false, // drop: the initial skip has run
    is_async: bool = false, // AsyncIterator helper: `next` returns a promise
    running: bool = false, // GeneratorValidate: a re-entrant next() is a TypeError

    pub fn lockState(self: *IterHelper) void {
        var spins: usize = 0;
        while (!self.lock.tryLock()) : (spins += 1) {
            if ((spins & 0x3f) == 0x3f) std.Thread.yield() catch {} else std.atomic.spinLoopHint();
        }
        gc_runtime.enterTraceSensitiveLock();
    }

    pub fn unlockState(self: *IterHelper) void {
        gc_runtime.leaveTraceSensitiveLock();
        self.lock.unlock();
    }
};

pub const WeakCollectionEntry = struct {
    key: ?*anyopaque = null,
    value: Value = Value.undef(),
    /// Tagged identity: zig-gc stable cell id (`.managed`), or lifetime-stable
    /// raw address (`.address`). Tagging keeps the two domains strictly
    /// disjoint even if numeric values coincide, and remains unchanged across
    /// moving collection.
    identity: RuntimeObjectIdentity = .{ .storage = .address, .value = 0 },
};

pub const WeakIdentityHashContext = struct {
    seed: u64,

    pub fn hash(self: @This(), identity: RuntimeObjectIdentity) u64 {
        // Keyed SplitMix64 finalization is a full-width permutation: distinct
        // stable identities remain distinct before the table truncates bucket
        // bits, while the secure per-collection seed hides placement.
        const tag_mix: u64 = if (identity.storage == .managed) 0x9e3779b97f4a7c15 else 0x517cc1b727220a95;
        var mixed = identity.value +% self.seed +% tag_mix;
        mixed = (mixed ^ (mixed >> 30)) *% 0xbf58476d1ce4e5b9;
        mixed = (mixed ^ (mixed >> 27)) *% 0x94d049bb133111eb;
        return mixed ^ (mixed >> 31);
    }

    pub fn eql(_: @This(), a: RuntimeObjectIdentity, b: RuntimeObjectIdentity) bool {
        return a.eql(b);
    }
};

pub const WeakIdentityIndex = std.HashMapUnmanaged(
    RuntimeObjectIdentity,
    usize,
    WeakIdentityHashContext,
    std.hash_map.default_max_load_percentage,
);

/// Exact object identity for invocation-local indexes that may outlive a
/// moving-collection checkpoint. Managed objects use zig-gc's relocation-
/// stable cell id; arena/static objects retain their lifetime-stable address.
/// The storage tag keeps the two identity domains disjoint even when their
/// numeric payloads coincide.
pub const RuntimeObjectIdentity = struct {
    pub const Storage = enum(u8) { managed, address };

    storage: Storage,
    value: u64,

    pub fn init(object: *Object) @This() {
        if (gc_runtime.stableCellIdentity(@ptrCast(object))) |identity|
            return .{ .storage = .managed, .value = identity };
        return .{ .storage = .address, .value = @intCast(@intFromPtr(object)) };
    }

    pub fn eql(a: @This(), b: @This()) bool {
        return a.storage == b.storage and a.value == b.value;
    }
};

pub const RuntimeObjectIdentityHashContext = struct {
    seed: u64,

    pub fn hash(context: @This(), identity: RuntimeObjectIdentity) u64 {
        const encoded = [2]u64{ @backingInt(identity.storage), identity.value };
        return std.hash.Wyhash.hash(context.seed, std.mem.asBytes(&encoded));
    }

    pub fn eql(_: @This(), left: RuntimeObjectIdentity, right: RuntimeObjectIdentity) bool {
        return left.eql(right);
    }
};

pub fn RuntimeObjectIdentityMapUnmanaged(comptime MapValue: type) type {
    return std.HashMapUnmanaged(
        RuntimeObjectIdentity,
        MapValue,
        RuntimeObjectIdentityHashContext,
        std.hash_map.default_max_load_percentage,
    );
}

pub const FinalizationRecord = struct {
    target: ?*anyopaque = null,
    held: Value = Value.undef(),
    token: ?*anyopaque = null,
    ready: bool = false,
    /// A cell already handed to a cleanup callback, left in place until the
    /// drain reaches the end of the list so taking a cell never shifts the
    /// rest. It holds no target, held value or token.
    taken: bool = false,
};

/// A FinalizationRegistry's [[Cells]], in registration order. Cleanup takes
/// ready cells in that order (#13; threadfuzz lifecycle checks it): ECMA-262
/// CleanupFinalizationRegistry allows any ready cell, and the engine commits
/// to registration order so hosts and gates see a deterministic sequence.
///
/// Taking a cell turns its slot into a `taken` tombstone and advances
/// `take_cursor`, so a drain of R cells out of N costs O(N), not the O(N*R)
/// of removing each from the front. The drain compacts tombstones once the
/// cursor finds no further ready cell. Invariant: no untaken ready cell sits
/// below `take_cursor`; the collector lowers the cursor whenever it marks a
/// cell ready.
pub const FinalizationRecordList = struct {
    list: std.ArrayListUnmanaged(FinalizationRecord) = .empty,
    take_cursor: usize = 0,
    taken: usize = 0,

    /// Called by the collector after marking `index` ready.
    pub fn noteReady(self: *FinalizationRecordList, index: usize) void {
        if (index < self.take_cursor) self.take_cursor = index;
    }
};

pub const ObjectNameHashContext = struct {
    seed: u64,

    pub fn hash(context: @This(), key: []const u8) u64 {
        return std.hash.Wyhash.hash(context.seed, key);
    }

    pub fn eql(_: @This(), left: []const u8, right: []const u8) bool {
        return std.mem.eql(u8, left, right);
    }
};

/// Shared attribute presets hold only fixed engine-chosen keys and are never
/// written after construction, so no attacker-controlled insertion can reach
/// them and a fixed seed is as safe as a per-Object one.
const shared_prop_attr_context: ObjectNameHashContext = .{ .seed = 0x6a09_e667_f3bc_c908 };

/// The `{ writable: false, enumerable: false, configurable: true }` attributes
/// every function object gives its own `length` and `name`.
pub const function_prop_attr: PropAttr = .{ .writable = false, .enumerable = false, .configurable = true };

/// Which of a function's `length` / `name` attribute entries a shared preset
/// still carries. Deleting one of the properties moves the Object to the
/// preset without it, so no deletion ever needs to allocate.
const SharedPropAttrs = enum(u2) { none = 0, length = 1, name = 2, length_name = 3 };

var shared_prop_attr_maps: [4]ObjectNameMapUnmanaged(PropAttr) = .{ .{}, .{}, .{}, .{} };
var shared_prop_attr_storage: [2048]u8 align(16) = undefined;
var shared_prop_attr_state: std.atomic.Value(u8) = .init(0);

fn sharedPropAttrs(which: SharedPropAttrs) *ObjectNameMapUnmanaged(PropAttr) {
    std.debug.assert(which != .none);
    if (shared_prop_attr_state.load(.acquire) != 2) initSharedPropAttrs();
    return &shared_prop_attr_maps[@intFromEnum(which)];
}

fn initSharedPropAttrs() void {
    if (shared_prop_attr_state.cmpxchgStrong(0, 1, .acquire, .monotonic) == null) {
        var fixed = std.heap.FixedBufferAllocator.init(&shared_prop_attr_storage);
        const allocator = fixed.allocator();
        for (1..4) |bits| {
            const map = &shared_prop_attr_maps[bits];
            // The buffer is sized for all three two-entry tables.
            if (bits & 1 != 0) map.put(allocator, "length", function_prop_attr, shared_prop_attr_context) catch unreachable;
            if (bits & 2 != 0) map.put(allocator, "name", function_prop_attr, shared_prop_attr_context) catch unreachable;
            map.shared = true;
        }
        shared_prop_attr_state.store(2, .release);
        return;
    }
    while (shared_prop_attr_state.load(.acquire) != 2) std.atomic.spinLoopHint();
}

/// The preset `map` is, or `.none` for an Object's own private table.
fn sharedPropAttrsKind(map: *const ObjectNameMapUnmanaged(PropAttr)) SharedPropAttrs {
    if (!map.isShared()) return .none;
    for (1..4) |bits| if (map == &shared_prop_attr_maps[bits]) return @enumFromInt(bits);
    unreachable;
}

/// Object metadata tables borrow one context from their cold sidecar instead
/// of storing six predictable or independently seeded map headers. Iteration
/// and finalization do not hash, so those paths remain context-free.
/// Two bits of an unseeded hash summarize one property name for the
/// `ObjectNameMapUnmanaged.bloom` filter. The filter only ever answers
/// "definitely absent"; colliding names cost an exact probe, never a wrong
/// answer, so attacker-chosen names can degrade it but not break it.
pub fn nameBloomBits(name: []const u8) u64 {
    const hash = std.hash.Wyhash.hash(0x51ed_270b_27a1_9d43, name);
    return (@as(u64, 1) << @intCast(hash & 63)) | (@as(u64, 1) << @intCast((hash >> 6) & 63));
}

pub fn ObjectNameMapUnmanaged(comptime MapValue: type) type {
    const Index = std.HashMapUnmanaged(
        []const u8,
        MapValue,
        ObjectNameHashContext,
        std.hash_map.default_max_load_percentage,
    );

    // Accessor and attribute tables are the ones inline caches must rule a
    // name out of; every other table keeps the plain map header.
    const tracks_bloom = MapValue == Accessor or MapValue == PropAttr;
    // Only attribute tables can be the process-wide immutable presets
    // (`sharedPropAttrs`) that many objects point at.
    const can_share = MapValue == PropAttr;

    return struct {
        index: Index = .empty,
        /// Conservative membership summary over every key ever inserted (see
        /// `nameBloomBits`). Removal never clears bits, so a clear test proves
        /// the key absent without hashing it with the per-object seed; inline
        /// caches use that proof to keep serving other names of an object that
        /// has accessors or attribute overrides.
        bloom: if (tracks_bloom) u64 else void = if (tracks_bloom) 0 else {},
        /// A shared preset is immutable, is never freed, and hashes with its
        /// own fixed context instead of the borrowing Object's seed. Writers
        /// replace an Object's pointer to it rather than mutating it.
        shared: if (can_share) bool else void = if (can_share) false else {},

        pub inline fn isShared(self: *const @This()) bool {
            return can_share and self.shared;
        }

        inline fn lookupContext(self: *const @This(), context: ?ObjectNameHashContext) ?ObjectNameHashContext {
            if (can_share and self.shared) return shared_prop_attr_context;
            return context;
        }

        /// False proves `key` was never inserted; true means probe exactly.
        pub inline fn mayContain(self: *const @This(), bits: u64) bool {
            if (!tracks_bloom) return true;
            return self.bloom & bits == bits;
        }

        pub fn get(self: *const @This(), context: ?ObjectNameHashContext, key: []const u8) ?MapValue {
            return self.index.getContext(key, self.lookupContext(context) orelse return null);
        }

        pub fn getPtr(self: *@This(), context: ?ObjectNameHashContext, key: []const u8) ?*MapValue {
            std.debug.assert(!self.isShared());
            return self.index.getPtrContext(key, context orelse return null);
        }

        pub fn contains(self: *const @This(), context: ?ObjectNameHashContext, key: []const u8) bool {
            return self.index.containsContext(key, self.lookupContext(context) orelse return false);
        }

        pub fn getOrPut(
            self: *@This(),
            allocator: std.mem.Allocator,
            key: []const u8,
            context: ObjectNameHashContext,
        ) std.mem.Allocator.Error!Index.GetOrPutResult {
            std.debug.assert(!self.isShared());
            const result = try self.index.getOrPutContext(allocator, key, context);
            if (tracks_bloom) self.bloom |= nameBloomBits(key);
            return result;
        }

        pub fn put(
            self: *@This(),
            allocator: std.mem.Allocator,
            key: []const u8,
            map_value: MapValue,
            context: ObjectNameHashContext,
        ) std.mem.Allocator.Error!void {
            try self.index.putContext(allocator, key, map_value, context);
            if (tracks_bloom) self.bloom |= nameBloomBits(key);
        }

        pub fn ensureUnusedCapacity(
            self: *@This(),
            allocator: std.mem.Allocator,
            additional: u32,
            context: ObjectNameHashContext,
        ) std.mem.Allocator.Error!void {
            std.debug.assert(!self.isShared());
            try self.index.ensureUnusedCapacityContext(allocator, additional, context);
        }

        pub fn putAssumeCapacity(
            self: *@This(),
            key: []const u8,
            map_value: MapValue,
            context: ObjectNameHashContext,
        ) void {
            std.debug.assert(!self.isShared());
            self.index.putAssumeCapacityContext(key, map_value, context);
            if (tracks_bloom) self.bloom |= nameBloomBits(key);
        }

        pub fn fetchRemove(self: *@This(), context: ?ObjectNameHashContext, key: []const u8) ?Index.KV {
            std.debug.assert(!self.isShared());
            return self.index.fetchRemoveContext(key, context orelse return null);
        }

        pub fn count(self: *const @This()) usize {
            return self.index.count();
        }

        pub fn iterator(self: *const @This()) Index.Iterator {
            return self.index.iterator();
        }

        pub fn keyIterator(self: *const @This()) Index.KeyIterator {
            return self.index.keyIterator();
        }

        pub fn valueIterator(self: *const @This()) Index.ValueIterator {
            return self.index.valueIterator();
        }

        pub fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
            self.index.deinit(allocator);
        }

        pub fn capacity(self: *const @This()) u32 {
            return self.index.capacity();
        }
    };
}

/// Context-owned lifetime record for a C-API class instance. The concrete
/// class definition stays private to `c_api.zig`; core GC and Context teardown
/// only need one idempotent callback that runs class finalizers and releases
/// the instance's retained JSClassRef.
pub const CApiObjectOwner = struct {
    finalized: std.atomic.Value(bool) = .init(false),
    finish_queued: std.atomic.Value(bool) = .init(false),
    pending_next: ?*CApiObjectOwner = null,
    owner_list_index: usize = std.math.maxInt(usize),
    allocator: std.mem.Allocator,
    object_ref: ?*anyopaque = null,
    class_ref: ?*anyopaque,
    payload: ?*anyopaque = null,
    hooks: ?*const HostClassHooks = null,
    custom_accessor_cells: ObjectNameMapUnmanaged(*Object) = .{},
    finish_fn: *const fn (*CApiObjectOwner) void,

    pub fn finishOnce(self: *CApiObjectOwner) void {
        if (self.finalized.cmpxchgStrong(false, true, .acq_rel, .acquire) == null) {
            var keys = self.custom_accessor_cells.keyIterator();
            while (keys.next()) |key| self.allocator.free(key.*);
            self.custom_accessor_cells.deinit(self.allocator);
            self.finish_fn(self);
        }
    }
};

/// A shared automatic prototype created for one JSClassRef in one Context.
/// Context root tracing keeps `object` alive; the opaque finish callback drops
/// the cache's class retain during teardown without importing `c_api.zig`.
pub const CApiClassPrototypeOwner = struct {
    class_ref: *anyopaque,
    object: *Object,
    finish_fn: *const fn (*CApiClassPrototypeOwner) void,

    pub fn finish(self: *CApiClassPrototypeOwner) void {
        self.finish_fn(self);
    }
};

/// Rare internal slots kept out of every ordinary object. These states belong
/// to disjoint exotic object kinds, but a single sidecar keeps access simple
/// while removing enough default-initialized payload to place Object cells in
/// zig-js's existing 512-byte GC slab. The sidecar is allocated lazily through
/// the same budgeted allocator and ownership accounting as other Object backing
/// stores.
pub const ObjectRareTag = enum(u8) {
    none,
    primitive,
    error_state,
    date,
    module_ns,
    weak_ref,
    host_callback,
    boxed_primitive,
    generator,
    iter_helper,
    collection_iterator,
    bound_function,
    async_context_frame,
    proxy,
    buffer_view,
    intl_locale,
    intl_number_format,
    intl_date_time_format,
    intl_collator,
    intl_display_names,
    intl_relative_time_format,
    intl_list_format,
    intl_segmenter,
    intl_plural_rules,
    intl_duration_format,
    temporal,
    promise,
    constructor,
    sparse_array,
    js_function,
    regex,
    wasm_module,
    wasm_instance,
    wasm_memory,
    wasm_table,
    wasm_global,
    wasm_function,
    wasm_tag,
    wasm_exception,
    wasm_gc_ref,
};

/// Structured JavaScript stack metadata retained when an Error is created.
/// The numeric code values intentionally match Bun's `ZigStackFrameCode` ABI.
pub const ErrorStackFrameCode = enum(u8) {
    none = 0,
    eval = 1,
    module = 2,
    function = 3,
    global = 4,
    wasm = 5,
    constructor = 6,
    _,
};

pub const ErrorStackFrame = struct {
    function_name: []const u8 = "",
    source_url: []const u8 = "",
    script_id: u64 = 0,
    line_zero_based: i32 = -1,
    column_zero_based: i32 = -1,
    line_start_byte: i32 = -1,
    code_type: ErrorStackFrameCode = .none,
    is_async: bool = false,
    jsc_stack_frame_index: i32 = -1,
};

pub const PackedDenseStorageSnapshot = struct {
    values: []Value,
    source_address: usize,
};

const ErrorStack = struct {
    frames: []const ErrorStackFrame,
    text_storage: []u8 = &.{},
    retired_next: ?*ErrorStack = null,
};

pub const RetiredErrorName = struct {
    bytes: []const u8,
    next: ?*RetiredErrorName = null,
};

pub const ErrorRetired = struct {
    names: ?*RetiredErrorName = null,
    stacks: ?*ErrorStack = null,
};

pub const SparseArrayIndexHashContext = struct {
    seed: u64,

    pub fn hash(context: @This(), index: usize) u64 {
        return std.hash.Wyhash.hash(context.seed, std.mem.asBytes(&index));
    }

    pub fn eql(_: @This(), left: usize, right: usize) bool {
        return left == right;
    }
};

pub const SparseArrayHoleIndex = std.HashMapUnmanaged(
    usize,
    void,
    SparseArrayIndexHashContext,
    std.hash_map.default_max_load_percentage,
);

/// Hole membership and its unpredictable bucket-placement context share the
/// already-cold per-Array allocation. The exact integer key remains the
/// equality authority; the seed only makes script-selected probe chains
/// unpredictable.
pub const SparseArrayHoleState = struct {
    index: SparseArrayHoleIndex = .empty,
    hash_context: SparseArrayIndexHashContext,
};

pub const ObjectRareState = union(ObjectRareTag) {
    none: void,
    primitive: ObjectPrimitiveState,
    error_state: struct {
        name: []const u8 = "",
        name_owned: bool = false,
        ctor: ObjectOptionalBytes = .{},
        stack: ?*ErrorStack = null,
        /// The stack record and its frame slice belong to the object's own
        /// backing and are released with it (see `setErrorStackFrames`).
        stack_owned: bool = false,
        /// Under `parallel_js`, replaced error names and stacks stay alive
        /// until GC finalization so concurrent lock-free readers of borrowed
        /// slices from `errorName()` / `errorStackFrames()` cannot UAF (#98).
        /// Boxed behind a single pointer so `ObjectColdState` stays <= 256 bytes.
        retired: ?*ErrorRetired = null,
        stack_materialized: bool = false,
        wasm_uncatchable: bool = false,
    },
    date: struct {},
    module_ns: struct { ptr: ?*anyopaque = null },
    weak_ref: struct { target: std.atomic.Value(?*anyopaque) = .init(null) },
    host_callback: struct {
        callback: ?HostCallback = null,
        context: ?*anyopaque = null,
    },
    boxed_primitive: struct { value: Value = Value.undef() },
    generator: struct { ptr: ?*anyopaque = null },
    iter_helper: struct { ptr: ?*IterHelper = null },
    collection_iterator: struct {
        /// Strong [[IteratedMap]] / [[IteratedSet]] edge. The logical cursor is
        /// an insertion serial rather than an ordered-storage position so the
        /// collection may compact tombstones without invalidating iterators.
        source: Value = Value.undef(),
        next_serial: u64 = 0,
        next_pos: usize = 0,
        layout_generation: u64 = 0,
        layout_hint_valid: bool = false,
        kind: u8 = 0,
        done: bool = false,
    },
    bound_function: struct { ptr: ?*anyopaque = null },
    async_context_frame: struct {
        callback: Value = Value.undef(),
        context: Value = Value.undef(),
    },
    proxy: struct {
        target: std.atomic.Value(?*Object) = .init(null),
        handler: std.atomic.Value(?*Object) = .init(null),
        /// ProxyCreate (10.5.14) gives the proxy a [[Construct]] exactly when
        /// its target is a constructor. Fixed at creation and kept after
        /// revocation, like `ObjectBehaviorFlags.proxy_callable`.
        constructor: bool = false,
    },
    buffer_view: struct {
        array_buffer: ?*ArrayBufferData = null,
        typed_array: ?*TypedArrayData = null,
        data_view: ?*DataViewData = null,
    },
    intl_locale: struct { ptr: ?*IntlLocaleData = null },
    intl_number_format: struct { ptr: ?*IntlNumberFormatData = null },
    intl_date_time_format: struct { ptr: ?*IntlDateTimeFormatData = null },
    intl_collator: struct { ptr: ?*IntlCollatorData = null },
    intl_display_names: struct { ptr: ?*IntlDisplayNamesData = null },
    intl_relative_time_format: struct { ptr: ?*IntlRelativeTimeFormatData = null },
    intl_list_format: struct { ptr: ?*IntlListFormatData = null },
    intl_segmenter: struct { ptr: ?*IntlSegmenterData = null },
    intl_plural_rules: struct { ptr: ?*IntlPluralRulesData = null },
    intl_duration_format: struct { ptr: ?*IntlDurationFormatData = null },
    temporal: struct { ptr: ?*TemporalData = null },
    promise: struct { ptr: ?*anyopaque = null },
    constructor: struct { ptr: ?*Object = null },
    sparse_array: struct { holes: ?*SparseArrayHoleState = null },
    js_function: struct { ptr: ?*anyopaque = null },
    regex: ObjectRegexState,
    // WebAssembly JS API (issue #141). Native payloads are type-erased module,
    // instance, store-object owner, or function records. A context-level
    // registry owns their memory, so these slots are weak views — only the
    // Object edges below participate in GC tracing.
    wasm_module: struct { mod: ?*anyopaque = null }, // *wasm/types.Module
    wasm_instance: struct { inst: ?*anyopaque = null, module_obj: ?*Object = null, import_vals: []const Value = &.{}, exports_obj: ?*Object = null, gc_state: ?*WasmInstanceGcState = null },
    wasm_memory: struct { mem: ?*anyopaque = null, buffer_obj: ?*Object = null, owner_obj: ?*Object = null, gc_state: ?*WasmOwnerGcState = null }, // *wasm/api.MemoryOwner
    wasm_table: struct {
        table: ?*anyopaque = null,
        refs: []const std.atomic.Value(u64) = &.{},
        owner_obj: ?*Object = null,
        gc_state: ?*WasmOwnerGcState = null,
    }, // *wasm/api.TableOwner
    wasm_global: struct {
        glob: ?*anyopaque = null,
        ref: ?*WasmGlobalRefCell = null,
        owner_obj: ?*Object = null,
        gc_state: ?*WasmOwnerGcState = null,
    }, // *wasm/api.GlobalOwner
    wasm_function: struct { func: ?*anyopaque = null, owner_obj: ?*Object = null }, // *wasm/api.FunctionOwner
    wasm_tag: struct { tag: ?*anyopaque = null, store: ?*anyopaque = null, owner_obj: ?*Object = null }, // *wasm/exec.TagInst
    wasm_exception: struct { exception: ?*WasmException = null, payload_values: []const Value = &.{}, owner_obj: ?*Object = null },
    wasm_gc_ref: struct {
        reference: ?*WasmGcRef = null,
        root: ?*anyopaque = null,
        release: ?WasmGcReleaseFn = null,
    },
};

/// Exact payload for JSC's internal GetterSetter / CustomGetterSetter cells.
/// Ordinary accessor cells retain JavaScript callable values; custom cells
/// retain only native callback addresses. The latter are owned by the class or
/// binding definition and use nullness only at this private ABI boundary.
pub const GetterSetterCellData = struct {
    first: u64 = 0,
    second: u64 = 0,
    custom: bool = false,

    pub fn ordinary(getter: ?Value, setter: ?Value) GetterSetterCellData {
        return .{
            .first = if (getter) |entry| entry.bits else Value.undef().bits,
            .second = if (setter) |entry| entry.bits else Value.undef().bits,
        };
    }

    pub fn native(getter: ?*const anyopaque, setter: ?*const anyopaque) GetterSetterCellData {
        return .{
            .first = if (getter) |entry| @intFromPtr(entry) else 0,
            .second = if (setter) |entry| @intFromPtr(entry) else 0,
            .custom = true,
        };
    }

    pub inline fn isCustom(self: GetterSetterCellData) bool {
        return self.custom;
    }

    pub inline fn getterValue(self: GetterSetterCellData) ?Value {
        if (self.isCustom() or self.first == Value.undef().bits) return null;
        return .{ .bits = self.first };
    }

    pub inline fn setterValue(self: GetterSetterCellData) ?Value {
        if (self.isCustom() or self.second == Value.undef().bits) return null;
        return .{ .bits = self.second };
    }

    pub inline fn customGetter(self: GetterSetterCellData) ?*const anyopaque {
        return if (self.isCustom() and self.first != 0) @ptrFromInt(@as(usize, @intCast(self.first))) else null;
    }

    pub inline fn customSetter(self: GetterSetterCellData) ?*const anyopaque {
        return if (self.isCustom() and self.second != 0) @ptrFromInt(@as(usize, @intCast(self.second))) else null;
    }
};

/// Collection-only indexes and entry storage live behind one allocation. Maps,
/// Sets, WeakMaps, and WeakSets already require a cold sidecar, but ordinary
/// objects must not pay for three growable container headers. The pointer is
/// published under `backing_lock`; all contents remain guarded by
/// `elements_lock`.
pub const ObjectCollectionState = struct {
    weak_entries: std.ArrayListUnmanaged(WeakCollectionEntry) = .empty,
    /// Relocation-stable weak identity → exact entry position. The custom
    /// context securely seeds bucket placement; stored identities remain the
    /// equality authority when different hashes share a probe sequence.
    weak_index: WeakIdentityIndex = .empty,
    /// Strong Map/Set acceleration index: seeded content/identity hash → head
    /// position in the ordered `elements` list. `coll_next` links exact-equality
    /// collision buckets by position. Neither structure contains managed
    /// pointers, so both survive moving collection without tracing/relocation.
    coll_index: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    coll_next: std.ArrayListUnmanaged(u32) = .empty,
    /// Monotonic insertion serials aligned one-for-one with the ordered
    /// `elements` list. Unlike physical positions, these remain stable across
    /// tombstone compaction and are never reset by `clear()`.
    coll_serials: std.ArrayListUnmanaged(u64) = .empty,
    coll_next_serial: u64 = 0,
    /// Physical cursor hints are valid only within one layout generation.
    /// Saturation disables hints permanently rather than permitting wraparound
    /// to make a stale cursor appear current.
    coll_layout_generation: u64 = 0,
    coll_layout_hints_disabled: bool = false,
    /// Per-collection secure hash seed shared by strong and weak indexes (a
    /// collection is exactly one of those kinds).
    coll_hash_seed: u64 = 0,
    coll_hash_seeded: bool = false,
    /// Exact live Map/Set entry count. Guarded by the owning object's
    /// `elements_lock`, alongside the ordered list and acceleration index.
    coll_live_count: usize = 0,
    coll_unindexed: bool = false,
};

pub const KeyOrderEntry = struct {
    key: []const u8,
    deleted: bool = false,
    /// Shape names live in the Context arena and can be borrowed until Context
    /// teardown. Accessor/native names may not, so those entries retain the
    /// historical self-owned copy and release it with the side store.
    owned: bool = true,
};

pub const ObjectColdState = struct {
    /// Built-in [[Realm]], separate from opaque host/native private_data.
    /// Published once before exposing the function; only the stopped collector
    /// rewrites it afterwards. Non-functions do not allocate a sidecar for it.
    native_realm: std.atomic.Value(?*anyopaque) = .init(null),
    /// One-time publication tag for `rare`. Exotic state is initialized while
    /// `Object.backing_lock` is held, then this tag is released. Unlocked
    /// no-GIL probes acquire it before touching the stable union payload, so a
    /// probe for one exotic kind cannot race another kind's `none` transition.
    rare_tag: std.atomic.Value(ObjectRareTag) = .init(.none),
    rare: ObjectRareState = .{ .none = {} },
    /// Kept outside the tagged union because Zig dev.1413 materializes even an
    /// explicitly addressed union payload through `__tsan_memcpy` before an
    /// atomic RMW. Date is the only rare payload mutated after publication.
    date_ms_bits: std.atomic.Value(u64) = .init(0),
    private_brands: ?*ObjectNameMapUnmanaged(void) = null,
    private_elements: ?*ObjectNameMapUnmanaged(Object.PrivateElement) = null,
    /// Accessor-property writers remain behind `property_lock`; exact read
    /// snapshots additionally enter `accessor_gate`, which lets
    /// unrelated-name prototype probes run together while map grow/delete and
    /// descriptor-cell publication wait for every reader to drain.
    accessors: std.atomic.Value(?*ObjectNameMapUnmanaged(Accessor)) = .init(null),
    accessor_gate: std.atomic.Value(u32) = .init(0),
    /// `Thread.restrict` is opt-in. Its owner id belongs with the other rare
    /// cross-thread behavior instead of taxing every unrestricted object.
    restricted_to: std.atomic.Value(u64) = .init(0),
    /// Mixed data/accessor insertion order is needed only after an accessor or
    /// dictionary-style rebuild. Ordinary shape-only objects stay sidecar-free.
    key_order: std.atomic.Value(?*std.ArrayListUnmanaged(KeyOrderEntry)) = .init(null),
    /// Per-property attribute overrides are rare on ordinary objects. Keep the
    /// atomically published map pointer off the common allocation payload.
    attrs: ?*ObjectNameMapUnmanaged(PropAttr) = null,
    /// Logical Array length only when it exceeds the dense element count.
    /// Packed dense arrays derive their length directly and leave this zero.
    array_len: u32 = 0,
    /// True once a data↔accessor conversion deleted a property while preserving
    /// its key_order slot; when false, live membership in `key_order` is simply
    /// `shape ∪ accessors`, avoiding an O(N) linear scan per property insertion.
    key_order_pending_conversions: u32 = 0,
    /// True when each non-empty slice in `arg_map_names` was duplicated into
    /// the object's backing allocator (dynamic-code functions, #1143).
    arg_map_names_owned_strings: bool = false,
    arg_map_env: ?*anyopaque = null,
    arg_map_names: [][]const u8 = &.{},
    /// Sloppy VM-frame parameter cells. The owning arguments object and any
    /// live/captured frame both address these atomic Value words; severing an
    /// arguments index removes only the object's [[ParameterMap]] edge.
    arg_map_values: []std.atomic.Value(u64) = &.{},
    arg_map_severed: []std.atomic.Value(bool) = &.{},
    collection_state: std.atomic.Value(?*ObjectCollectionState) = .init(null),
    finalization_callback: Value = Value.undef(),
    /// FinalizationRegistry is uncommon, so keep its 24-byte list header behind
    /// the backing flag instead of charging every cold object for it.
    finalization_records: ?*FinalizationRecordList = null,
    pub inline fn hasRare(self: *const ObjectColdState, tag: ObjectRareTag) bool {
        return @constCast(&self.rare_tag).load(.acquire) == tag;
    }
};

/// Symbol and BigInt are mutually exclusive primitive-tagged Object variants.
/// Their equal-size payloads overlap without a redundant runtime tag because
/// `is_symbol` / `is_bigint` already select the active interpretation.
pub const ObjectOptionalBytes = extern struct {
    ptr: ?[*]const u8 = null,
    len: usize = 0,

    pub inline fn init(bytes: ?[]const u8) ObjectOptionalBytes {
        return if (bytes) |s| .{ .ptr = s.ptr, .len = s.len } else .{};
    }

    pub inline fn get(self: ObjectOptionalBytes) ?[]const u8 {
        return if (self.ptr) |ptr| ptr[0..self.len] else null;
    }
};

/// `"\x00s"` followed by the decimal digits of a 64-bit serial.
pub const symbol_key_capacity = 2 + 20;

pub const ObjectPrimitiveState = extern union {
    symbol: extern struct {
        /// Encoded property key (`"\x00s<serial>"`), stored inline so a symbol
        /// that is never used as a property key owns no storage outside its
        /// own sidecar (#1139). The slice `symbolKey` returns points here.
        key_bytes: [symbol_key_capacity]u8 = @splat(0),
        key_len: u8 = 0,
        /// `description` was copied into the object's own backing and is
        /// released with it (see `setSymbolDescription`).
        description_owned: bool = false,
        description: ObjectOptionalBytes = .{},
    },
    bigint: extern struct {
        value: i128 = 0,
        /// `text` was copied into the object's own backing and is released
        /// with it on GC finalization (see `setBigIntText`).
        text_owned: bool = false,
        text: ObjectOptionalBytes = .{},
    },
};

pub const ObjectRegexState = struct {
    source: []const u8 = "",
    flags: []const u8 = "",
    owned: bool = false,
};

/// Instance-only tracing metadata lives behind one arena-owned pointer so the
/// largest WebAssembly rare state does not widen every Object cold sidecar.
pub const WasmInstanceGcState = struct {
    global_refs: []const *WasmGlobalRefCell = &.{},
    context: ?*anyopaque = null,
    trace: ?WasmGcTraceRootsFn = null,
    relocate: ?WasmGcRelocateRootsFn = null,
    gc_relocate_epoch: u64 = 0,
};

/// Table/Global owner tracing callbacks are uncommon and owner-lifetime data.
/// Keeping their triplet behind the existing native owner prevents either rare
/// variant from widening every Object cold sidecar.
pub const WasmOwnerGcState = struct {
    context: ?*anyopaque = null,
    trace: ?WasmGcTraceRootsFn = null,
    verify: ?WasmGcTraceRootsFn = null,
    relocate: ?WasmGcRelocateRootsFn = null,
    gc_relocate_epoch: u64 = 0,
};

pub const ObjectBackingFlags = packed struct(u32) {
    allocator_active: bool = false,
    storage_state: bool = false,
    cold: bool = false,
    slots: bool = false,
    elements_state: bool = false,
    elements: bool = false,
    accessors: bool = false,
    key_order: bool = false,
    attrs: bool = false,
    holes: bool = false,
    collection_state: bool = false,
    weak_entries: bool = false,
    coll_index: bool = false,
    finalization_records: bool = false,
    typed_array: bool = false,
    data_view: bool = false,
    temporal: bool = false,
    intl_locale: bool = false,
    intl_number_format: bool = false,
    intl_date_time_format: bool = false,
    intl_collator: bool = false,
    intl_display_names: bool = false,
    intl_relative_time_format: bool = false,
    intl_list_format: bool = false,
    intl_segmenter: bool = false,
    intl_plural_rules: bool = false,
    intl_duration_format: bool = false,
    arg_map_names: bool = false,
    arg_map_values: bool = false,
    arg_map_severed: bool = false,
    _pad: u2 = 0,
};

/// Infrequent object behavior tags share two bytes instead of reserving one
/// byte apiece in every ordinary object. High-traffic primitive/array/proxy
/// tags remain direct fields until their larger migration can be benchmarked
/// independently.
pub const ObjectBehaviorFlags = packed struct(u16) {
    is_htmldda: bool = false,
    is_raw_json: bool = false,
    is_date: bool = false,
    is_error: bool = false,
    is_regex: bool = false,
    is_set_deleted: bool = false,
    proxy_callable: bool = false,
    is_weak_ref: bool = false,
    is_finalization_registry: bool = false,
    is_shadow_realm: bool = false,
    is_getter_setter: bool = false,
    is_custom_getter_setter: bool = false,
    is_abort_signal: bool = false,
    is_form_data: bool = false,
    is_blob: bool = false,
    is_file: bool = false,
};

pub const ObjectPrivateDataTag = enum(u8) {
    none,
    host,
    /// Promise wrappers use the otherwise-idle hot private-data word for their
    /// state-cell edge. If a C-API client attaches host data, the Promise edge
    /// is first spilled to ordinary rare state so both identities survive.
    promise,
    /// Temporal wrappers likewise publish their typed native record through the
    /// hot word. C-API host attachment spills it to the rare-state fallback.
    temporal,
    jsthread_thread,
    jsthread_lock,
    jsthread_condition,
    jsthread_thread_local,
    jsthread_unlock_token,
    jsthread_release_state,
    abort_signal,
    /// Foreign `BlobImpl*` carried by a File wrapper created at the private
    /// DOMFormData boundary. The pointer is an opaque identity token: GC must
    /// neither trace nor dereference it.
    form_data_native_blob,
    /// Independently ref-counted FetchHeaders record. It contains only native
    /// byte storage, so GC tracing and relocation deliberately ignore it.
    fetch_headers,
    /// A built-in closure's defining Environment. Unlike arbitrary host data,
    /// this is a strong GC edge and must be rewritten by moving collections.
    native_realm,
    /// GC-owned arena holding per-evaluation class desugaring or dynamic code
    /// (`OwnedCodeArena`). Finalized when the last referencing function dies.
    owned_code_arena,
    /// Auto-accessor getter/setter storage key (`*StringCell`). Strong GC edge
    /// traced and relocated through `interp.{trace,relocate}NativePrivateData`.
    auto_accessor_key,
    /// GC-owned native closure payload (`FinallyData`, `CapCapture`,
    /// `SrWrappedData`, `DynamicImportJob`, `AsyncFromSyncData`, `promise.Elem`)
    /// allocated from the Context backing allocator and finalized in
    /// `interp.finalizeNativePrivateData` (#1147).
    owned_native_payload,
    /// Unsettled `ReadableStreamByteSink` attached to a `consumeToSink` state
    /// object; finalized via `sink.abort` if collected before settlement (#301).
    readable_stream_sink,
};

/// Type-erased bridge installed only on genuine engine-created AbortSignals.
/// The private ABI owns the record; the interpreter calls the hook after the
/// exact-once aborted/reason transition and before JavaScript abort steps.
pub const AbortSignalNativeState = struct {
    owner: ?*anyopaque = null,
    run_abort_steps: ?*const fn (?*anyopaque, Value) void = null,
    finish_owner: ?*const fn (?*anyopaque) void = null,
    timeout_handle: ?*anyopaque = null,
    cancel_timeout: ?*const fn (*AbortSignalNativeState) void = null,
    set_js_observed: ?*const fn (*AbortSignalNativeState, bool) bool = null,
    set_native_observed: ?*const fn (*AbortSignalNativeState, bool) bool = null,
};

pub const PreparedInlineLiteralShape = struct {
    final_shape: *Shape,
    slot_count: u8,
};

pub const ObjectElementsState = struct {
    list: std.ArrayListUnmanaged(Value) = .empty,
};

pub const ObjectSlotsState = struct {
    list: std.ArrayListUnmanaged(Value) = .empty,
};

pub const ObjectStorageState = struct {
    /// Allocator that owns this wrapper itself. It can differ from
    /// `backing_allocator` when an arena object first gains storage before its
    /// subsequently migrated buffers become individually GC-owned.
    owner_allocator: std.mem.Allocator,
    backing_allocator: std.mem.Allocator = undefined,
    /// Owning realm's live backing-store counter captured when GC backing
    /// accounting activates on this storage wrapper. Debiting through this
    /// pointer prevents cross-realm counter underflow/leaks in shared heaps.
    stores_live: ?*usize = null,
    /// Atomic packed `ObjectBackingFlags` word. Writers hold `backing_lock` and
    /// release-store updates so concurrent lock-free readers (`backingFlagsSnapshot`,
    /// `backingAllocatorIfActive`) observe consistent flags without data races.
    backing_flags_bits: std.atomic.Value(u32) = .init(0),
    cold: std.atomic.Value(?*ObjectColdState) = .init(null),
    slots: std.atomic.Value(?*ObjectSlotsState) = .init(null),
    elements: std.atomic.Value(?*ObjectElementsState) = .init(null),
    /// One lazy exact-byte context covers every named metadata table owned by
    /// this Object. Atomic seed + release/acquire installation flag prevents
    /// data races between `property_lock` writers and lock-free / accessor-gate
    /// readers.
    named_hash_seed: std.atomic.Value(u64) = .init(0),
    named_hash_installed: std.atomic.Value(bool) = .init(false),
    /// Context-owned C-class metadata. It belongs in the wrapper already
    /// required by a host-class object, keeping the cold sidecar inside its
    /// 256-byte GC allocation class.
    c_api_object_owner: std.atomic.Value(?*CApiObjectOwner) = .init(null),

    pub inline fn namedHashContext(self: *const ObjectStorageState) ?ObjectNameHashContext {
        if (!@constCast(&self.named_hash_installed).load(.acquire)) return null;
        return .{ .seed = @constCast(&self.named_hash_seed).load(.monotonic) };
    }

    pub inline fn setNamedHashContext(self: *ObjectStorageState, context: ObjectNameHashContext) void {
        self.named_hash_seed.store(context.seed, .monotonic);
        self.named_hash_installed.store(true, .release);
    }

    pub inline fn clearNamedHashContext(self: *ObjectStorageState) void {
        self.named_hash_installed.store(false, .release);
    }

    pub inline fn loadBackingFlags(self: *const ObjectStorageState) ObjectBackingFlags {
        if (!Object.element_locks_enabled.load(.monotonic)) {
            return @bitCast(@constCast(&self.backing_flags_bits).load(.monotonic));
        }
        return @bitCast(@constCast(&self.backing_flags_bits).load(.acquire));
    }

    pub inline fn loadBackingFlagsLocked(self: *const ObjectStorageState) ObjectBackingFlags {
        return @bitCast(@constCast(&self.backing_flags_bits).load(.monotonic));
    }

    pub inline fn storeBackingFlags(self: *ObjectStorageState, flags: ObjectBackingFlags) void {
        if (!Object.element_locks_enabled.load(.monotonic)) {
            self.backing_flags_bits.store(@bitCast(flags), .monotonic);
            return;
        }
        self.backing_flags_bits.store(@bitCast(flags), .release);
    }

    pub inline fn setBackingFlagLocked(self: *ObjectStorageState, comptime field: []const u8, val: bool) void {
        var flags: ObjectBackingFlags = @bitCast(self.backing_flags_bits.load(.monotonic));
        @field(flags, field) = val;
        self.storeBackingFlags(flags);
    }
};

/// A JavaScript object. v1 keeps this deliberately small: a string-keyed
/// property map, an optional dense array part, and three flavors of callable:
/// a JS-defined function (`js_func`, type-erased `*Function` to avoid an
/// import cycle with the interpreter), a Zig-native builtin (`native`), and a
/// C-ABI host callback (`callback`). In arena mode, backing stores still share
/// the owning Context's arena; in GC mode, migrated backing stores record their
/// allocator so object finalization can reclaim them before Context teardown.
pub const Object = struct {
    pub const inline_slot_capacity: usize = 4;

    /// One lazily installed wrapper owns all optional object storage metadata:
    /// cold/exotic state, external named slots, dense/internal elements, and
    /// GC backing allocator bookkeeping. A plain inline object pays for only
    /// this nullable pointer. The backing lock keeps first installation unique;
    /// release/acquire publication supports already-shared objects.
    storage: std.atomic.Value(?*ObjectStorageState) = .init(null),
    /// `backingFor`/`(de)activateBacking` touch storage-state allocator flags
    /// while the caller holds *whichever* structure lock matches the field
    /// (elements_lock for elements, property_lock for slots/attrs/accessors), so
    /// those don't mutually exclude on the shared packed `backing_flags` word —
    /// under `parallel_js` an elements-grow on one thread races an attrs-grow on
    /// another. This dedicated lock serializes backing activation across them.
    /// Gated on `element_locks_enabled` so the default engine pays nothing.
    backing_lock: std.atomic.Mutex = .unlocked,
    /// Serializes one observable indexed-property mutation across the separate
    /// descriptor (`property_lock`) and dense-value (`elements_lock`) stores.
    /// Property-mode Atomics, [[DefineOwnProperty]], and delete take this outer
    /// transaction only after all user-code coercion/traps have completed, so a
    /// missing-element store cannot race an accessor/non-writable definition
    /// into a state no sequential ordering can produce.
    indexed_property_lock: std.atomic.Mutex = .unlocked,
    /// Coarse synchronization for ordinary named-property metadata: shape
    /// publication, slots, accessors, attributes, and key order. The Layer-B GIL
    /// still serializes JS execution today; this lock is the Layer-C object-side
    /// convergence point for paths that already flow through Object helpers.
    property_lock: std.atomic.Mutex = .unlocked,
    /// Coarse synchronization for the dense/indexed element store. Arrays,
    /// Map/Set data, iterator cursor cells, and many small engine tuples use
    /// `elements`; Layer-C work must move each direct access behind this lock or
    /// a narrower equivalent before the GIL can go away.
    elements_lock: std.atomic.Mutex = .unlocked,
    /// Named properties live behind a shared `Shape` (null = no own properties).
    /// Objects with more than four properties publish their external slot-list
    /// metadata here; smaller objects derive their live slice from `shape.count`
    /// and keep every value in `inline_slots` without a side allocation.
    shape: ?*Shape = null,
    /// Most ordinary objects never grow beyond a handful of named properties.
    /// Keep those values in the GC cell itself so object literals avoid a
    /// second allocator round trip.
    inline_slots: [inline_slot_capacity]Value = undefined,
    /// Prototype link ([[Prototype]]): property lookup walks this chain. An
    /// instance's proto is its constructor's `.prototype`; a class's `.prototype`
    /// protos to its superclass's `.prototype`.
    proto: ?*Object = null,
    /// Callable built-ins may leave `proto` null and inherit %Function.prototype%
    /// implicitly. Once [[SetPrototypeOf]] explicitly sets null, that null must be
    /// observable through [[GetPrototypeOf]] instead of falling back again.
    proto_explicit_null: bool = false,
    /// Immutable prototype exotic objects (ECMA-262 10.4.7, e.g. %Object.prototype%
    /// of every realm) reject [[SetPrototypeOf]] to any value other than their
    /// current prototype even when inspected from another realm.
    is_immutable_proto: bool = false,
    behavior: ObjectBehaviorFlags = .{},
    /// Accessor metadata lives in the cold sidecar.
    /// The set of private names this object was *branded* with at construction
    /// (its class's private fields/methods/accessors). PrivateGet/PrivateSet check
    /// brand membership here rather than via prototype inheritance, so an object
    /// missing the brand (a non-instance, a derived `this` before `super()`
    /// returns, an instance of a different evaluation of the class) is rejected.
    /// Lazily allocated. Keyed by the (evaluation-unique) private storage name.
    // Private brand metadata lives in the cold sidecar.
    /// Mixed data/accessor insertion order lives in the cold sidecar.
    /// Dense/indexed and internal tuple storage is absent on ordinary named
    /// objects. The backing lock serializes first installation; release/acquire
    /// publication lets shared readers observe the stable list state.
    /// Per-property attribute overrides live in the cold sidecar.
    /// When false (set by `Object.preventExtensions`/`seal`/`freeze`), new own
    /// properties can't be added. Accessed atomically via `isExtensible`/
    /// `setExtensible`: under `parallel_js` a peer can seal/freeze a shared object
    /// while another thread reads extensibility to add a property, which on a
    /// plain bool is a data race. `.monotonic` is a plain byte load/store that
    /// just marks the access synchronized for ThreadSanitizer (the freeze-vs-add
    /// outcome is racy-by-spec regardless of who wins).
    extensible_flag: std.atomic.Value(bool) = .init(true),
    /// A Symbol (a tagged object so identity `===` and storage reuse the object
    /// machinery; `typeof` reports "symbol"). The primitive union's symbol key
    /// is its unique property-key encoding.
    is_symbol: bool = false,
    /// A BigInt primitive (`typeof` reports "bigint"; treated as a primitive in
    /// equality/arithmetic). Small values use the `i128` fast path; oversized
    /// literals/decimal strings keep a canonical decimal identity in
    /// canonical decimal text until full arbitrary-precision arithmetic lands.
    is_bigint: bool = false,
    // Symbol key/description and BigInt value/text overlap in the cold sidecar.
    /// An `[[IsHTMLDDA]]` exotic object (e.g. `document.all`): `typeof` reports
    /// "undefined", ToBoolean is false, and it is loosely-equal to null/undefined.
    /// A `JSON.rawJSON(...)` result (carries `[[IsRawJSON]]`): a frozen null-proto
    /// object with an own "rawJSON" string property emitted verbatim by stringify.
    /// A `Date` instance — its [[DateValue]] (ms since the Unix epoch, or NaN
    /// for an invalid date) is the internal-slot field `date_ms`, invisible to
    /// reflection/enumeration; methods are dispatched in `dateMethod`.
    is_array: bool = false,
    // (atomic accessors for `date_ms` are defined as methods below)
    /// Test-shell `$vm.ensureArrayStorage(array)` marker. zig-js uses one
    /// generic array element backing rather than JSC's multiple butterfly
    /// regimes; this bit records the requested ArrayStorage witness mode so
    /// `$vm.indexingMode` can report the effective stress precondition without
    /// changing ordinary ECMAScript array semantics.
    forced_array_storage: bool = false,
    /// Conservative guard for fast indexed writes: once an object has ever had an
    /// array-index data/accessor property, prototype-chain writes must use the
    /// ordinary path so inherited setters/non-writable data stay observable.
    /// Atomic: read on the indexed-write fast path while a peer can set it when a
    /// proto-chain object gains an array-index property (no-GIL). One byte → a
    /// plain load/store. Mirrors `indexed_own_seen`.
    has_indexed_property: std.atomic.Value(bool) = .init(false),
    /// Conservative cross-thread guard for prototype-chain indexed writes. Unlike
    /// `has_indexed_property`, this also records dense element creation and is
    /// used only when another object is consulting this object as a prototype.
    indexed_own_seen: std.atomic.Value(bool) = .init(false),
    /// Sparse/oversized Array length lives in the cold sidecar. Packed dense
    /// arrays derive it from `elements.items.len` and remain sidecar-free.
    // C-API callback and owning Context live in the cold sidecar.
    native: ?NativeFn = null,
    /// For a `native` function, whether it implements [[Construct]] — i.e. is
    /// `new`-able. Most built-ins are *not* constructors (methods, `Math.*`,
    /// `parseInt`, `Symbol`, …); only the handful that the spec defines as
    /// constructors (`Array`, `Object`, `Map`, `RegExp`, …) set this, so
    /// `new Object.keys()` / `new Symbol()` throw a TypeError as required.
    native_ctor: bool = false,
    // The type-erased `*Interpreter.Function` pointer lives in rare state.
    /// `*vm.Generator`, type-erased (same cycle break as `js_func`). Non-null
    /// marks a generator *object* — the iterator returned by calling a
    /// `function*`; its `.next()`/`.return()`/`.throw()` drive the suspendable VM.
    // Generator-object and iterator-helper side cells live in the cold sidecar.
    /// `*Interpreter.BoundFn`, type-erased. Non-null marks a bound function
    /// (`fn.bind(this, ...args)`): calling it invokes the target with the bound
    /// `this` and the bound args prepended.
    // Bound-function side cells live in the cold sidecar.
    /// Opaque `data` pointer carried for `JSObjectMake(ctx, class, data)` and
    /// surfaced to host callbacks via private-data accessors later.
    private_data: ?*anyopaque = null,
    /// Internal owner tag for engine-managed `private_data` roots. Untagged
    /// host data stays opaque; tracers must not inspect it speculatively.
    private_data_tag: ObjectPrivateDataTag = .none,
    /// Promise resolving functions carry one shared, spec-observable
    /// [[AlreadyResolved]] record per resolve/reject pair. The resolve function
    /// object owns that tiny record directly; the reject function points at the
    /// resolve object through `private_data`.
    promise_resolving_already: std.atomic.Value(bool) = .init(false),
    /// `Thread.restrict` ownership lives in the cold sidecar.
    /// True for `Error`-family instances; drives `toString` and `instanceof`.
    /// True for `RegExp` instances (carries `source`/`flags` properties; matching
    /// is backed by zig-regex).
    // RegExp source, flags, and compiled cache live in `cold`.
    /// True for function `arguments` objects; they are array-like internally but
    /// carry the Arguments brand for Object.prototype.toString.
    is_arguments: bool = false,
    // Mapped-arguments environment, names, and severed bits live in `cold`.
    /// `Map`/`Set` instances. A Map keeps `[key,value]` pair-arrays in
    /// `elements`; a Set keeps values directly. `size` is a maintained property.
    is_map: bool = false,
    is_set: bool = false,
    /// Internal tombstone for SetData slots deleted during observable iteration.
    /// User code can never obtain one; Set/iterator helpers skip these slots.
    /// A WeakMap/WeakSet reuses the `is_map`/`is_set` storage but carries this
    /// flag so the brand checks can tell a Map from a WeakMap (and Set/WeakSet).
    is_weak: bool = false,
    // Weak entries and their lookup index live in `cold`.
    // Error instance/constructor class names live in the cold sidecar.
    // `new F()` construction links live in the disjoint rare-state sidecar.
    // The type-erased Promise state-cell pointer lives in rare state.
    // Primitive-wrapper [[NumberData]]/[[StringData]]/[[BooleanData]] lives cold.
    /// `Proxy` target and handler live in the disjoint rare-state sidecar.
    /// A revoked proxy retains only these hot behavior flags.
    proxy_revoked: bool = false,
    /// Proxies keep their [[Call]] exotic behavior even after revocation. Once
    /// revoked, the target slot is gone, so cache the callable bit at creation.
    /// Module Namespace exotic object: points to an `interpreter.ModuleNs`
    /// (its sorted export names + live bindings). When set, this object is a
    /// `[[Module]]` namespace and the engine intercepts its essential internal
    /// methods (live [[Get]], [[HasProperty]], sorted [[OwnPropertyKeys]],
    /// frozen/non-extensible, throwing [[Set]]/[[Delete]]/[[DefineOwnProperty]]).
    // Sparse-array holes live in the disjoint rare-state sidecar.

    // ArrayBuffer, TypedArray, and DataView are mutually exclusive exotic
    // object kinds; their backing pointer lives in the rare-state sidecar.
    /// Marks a `WeakRef` instance. The target is a weak GC edge, so collection
    /// may clear it while the WeakRef object itself remains branded.
    /// Marks a `FinalizationRegistry`. Dead targets make records ready for
    /// automatic host cleanup delivery at quiescent collection points.
    // Cleanup callback and records live in `cold`.
    /// Lazy Iterator-Helper state (`map`/`filter`/`take`/`drop`/`flatMap`/wrap),
    /// non-null on a helper iterator returned by those methods.
    /// Marks a `ShadowRealm` instance (its child realm's Environment is in
    /// `private_data`).
    // Temporal internal slots live in the disjoint rare-state sidecar.

    fn lockBacking(self: *Object) bool {
        if (!element_locks_enabled.load(.acquire)) return false;
        var spins: usize = 0;
        while (!self.backing_lock.tryLock()) : (spins += 1) {
            if ((spins & 0x3f) == 0x3f) std.Thread.yield() catch {} else std.atomic.spinLoopHint();
        }
        object_profile.recordBackingLockAcquire(spins);
        // Concurrent tracing snapshots the cold pointer and its rare GC edges
        // under this lock. Treat it like the property/element locks so allocator
        // recovery cannot recursively enter the tracer while it is held.
        gc_runtime.enterTraceSensitiveLock();
        return true;
    }
    fn unlockBacking(self: *Object, held: bool) void {
        if (held) {
            gc_runtime.leaveTraceSensitiveLock();
            self.backing_lock.unlock();
        }
    }

    pub inline fn storageState(self: *const Object) ?*ObjectStorageState {
        return @constCast(&self.storage).load(.acquire);
    }

    const StorageSelection = struct {
        state: *ObjectStorageState,
        created: bool,
    };

    // Assumes `backing_lock` held when object-side locks are enabled.
    fn ensureStorageLocked(self: *Object, fallback: std.mem.Allocator) std.mem.Allocator.Error!StorageSelection {
        if (self.storage.load(.acquire)) |state| return .{ .state = state, .created = false };
        const active = gc_runtime.activeObjectBacking();
        const allocator = if (active) |state| state.allocator else fallback;
        const state = try allocator.create(ObjectStorageState);
        state.* = .{ .owner_allocator = allocator };
        if (active) |tracking| {
            state.backing_allocator = tracking.allocator;
            state.stores_live = tracking.stores_live;
            state.backing_flags_bits.store(@bitCast(ObjectBackingFlags{ .allocator_active = true, .storage_state = true }), .monotonic);
            if (tracking.stores_live) |live| _ = @atomicRmw(usize, live, .Add, 1, .monotonic);
        }
        self.storage.store(state, .release);
        return .{ .state = state, .created = true };
    }

    // Roll back a failed first child allocation so OOM never leaves an empty
    // wrapper or a live-store accounting delta behind.
    fn rollbackStorageLocked(self: *Object, selection: StorageSelection) void {
        if (!selection.created) return;
        const state = selection.state;
        std.debug.assert(state.cold.load(.monotonic) == null);
        std.debug.assert(state.slots.load(.monotonic) == null);
        std.debug.assert(state.elements.load(.monotonic) == null);
        std.debug.assert(state.c_api_object_owner.load(.monotonic) == null);
        if (state.loadBackingFlagsLocked().storage_state) {
            if (state.stores_live) |live| _ = @atomicRmw(usize, live, .Sub, 1, .monotonic);
        }
        self.storage.store(null, .release);
        state.owner_allocator.destroy(state);
    }

    pub inline fn storageStoresLive(self: *const Object) ?*usize {
        const state = self.storageState() orelse return null;
        return state.stores_live;
    }

    pub inline fn backingFlagsSnapshot(self: *const Object) ObjectBackingFlags {
        return if (self.storageState()) |state| state.loadBackingFlags() else .{};
    }

    pub inline fn backingAllocatorIfActive(self: *const Object) ?std.mem.Allocator {
        const state = self.storageState() orelse return null;
        return if (state.loadBackingFlags().allocator_active) state.backing_allocator else null;
    }

    // Assumes `backing_lock` held (called only from `backingFor`).
    fn activateBacking(self: *Object, comptime field: []const u8) ?std.mem.Allocator {
        const tracking = gc_runtime.activeObjectBacking() orelse return null;
        const storage = self.storageState().?;
        var flags = storage.loadBackingFlagsLocked();
        if (!flags.allocator_active) {
            storage.backing_allocator = tracking.allocator;
            storage.stores_live = tracking.stores_live;
            flags.allocator_active = true;
        }
        if (!@field(flags, field)) {
            @field(flags, field) = true;
            storage.storeBackingFlags(flags);
            // Atomic: parallel mutators (post-GIL) bump this shared accounting
            // counter concurrently. Identical result single-threaded.
            const live_ptr = storage.stores_live orelse tracking.stores_live;
            if (live_ptr) |live| _ = @atomicRmw(usize, live, .Add, 1, .monotonic);
        } else {
            storage.storeBackingFlags(flags);
        }
        return storage.backing_allocator;
    }

    // Assumes `backing_lock` held when object-side locks are enabled.
    fn deactivateBackingLocked(self: *Object, comptime field: []const u8) void {
        const storage = self.storageState() orelse return;
        var flags = storage.loadBackingFlagsLocked();
        if (!@field(flags, field)) return;
        @field(flags, field) = false;
        storage.storeBackingFlags(flags);
        const live_ptr = storage.stores_live orelse if (gc_runtime.activeObjectBacking()) |state| state.stores_live else null;
        if (live_ptr) |live| {
            _ = @atomicRmw(usize, live, .Sub, 1, .monotonic);
        }
    }

    fn deactivateBacking(self: *Object, comptime field: []const u8) void {
        const backing_locked = self.lockBacking();
        defer self.unlockBacking(backing_locked);
        self.deactivateBackingLocked(field);
    }

    fn backingFor(self: *Object, fallback: std.mem.Allocator, comptime field: []const u8) std.mem.Allocator {
        return self.backingForTracked(fallback, field).allocator;
    }

    fn ensureBackingFor(self: *Object, fallback: std.mem.Allocator, comptime field: []const u8) std.mem.Allocator.Error!std.mem.Allocator {
        const backing_locked = self.lockBacking();
        defer self.unlockBacking(backing_locked);
        _ = try self.ensureStorageLocked(fallback);
        return self.backingForTrackedLocked(fallback, field).allocator;
    }

    const BackingSelection = struct {
        allocator: std.mem.Allocator,
        activated: bool,
    };

    fn backingForTracked(self: *Object, fallback: std.mem.Allocator, comptime field: []const u8) BackingSelection {
        const backing_locked = self.lockBacking();
        defer self.unlockBacking(backing_locked);
        return self.backingForTrackedLocked(fallback, field);
    }

    // Assumes `backing_lock` held when object-side locks are enabled.
    fn backingForTrackedLocked(self: *Object, fallback: std.mem.Allocator, comptime field: []const u8) BackingSelection {
        const storage = self.storageState().?;
        const flags = storage.loadBackingFlagsLocked();
        if (flags.allocator_active) {
            const a = storage.backing_allocator;
            if (!@field(flags, field)) {
                if (self.activateBacking(field)) |active| return .{ .allocator = active, .activated = true };
            }
            return .{ .allocator = a, .activated = false };
        }
        if (self.activateBacking(field)) |active| return .{ .allocator = active, .activated = true };
        return .{ .allocator = fallback, .activated = false };
    }

    fn activeBackingAllocator(self: *Object, comptime field: []const u8) ?std.mem.Allocator {
        const backing_locked = self.lockBacking();
        defer self.unlockBacking(backing_locked);
        const storage = self.storageState() orelse return null;
        const flags = storage.loadBackingFlagsLocked();
        if (!@field(flags, field)) return null;
        if (!flags.allocator_active) return null;
        return storage.backing_allocator;
    }

    /// Allocate the cold internal-slot sidecar on first use. Exotic objects
    /// pay this cost; ordinary objects retain only the nullable pointer.
    pub fn ensureCold(self: *Object, fallback: std.mem.Allocator) std.mem.Allocator.Error!*ObjectColdState {
        // The sidecar may be installed on an already-published object (for
        // example, the first WeakMap.set). Serialize both the null check and
        // publication with the concurrent tracer's cold-edge snapshot.
        const backing_locked = self.lockBacking();
        defer self.unlockBacking(backing_locked);
        const storage = try self.ensureStorageLocked(fallback);
        if (storage.state.cold.load(.acquire)) |cold| return cold;
        const backing = self.backingForTrackedLocked(fallback, "cold");
        const cold = backing.allocator.create(ObjectColdState) catch |err| {
            if (backing.activated) self.deactivateBackingLocked("cold");
            self.rollbackStorageLocked(storage);
            return err;
        };
        cold.* = .{};
        storage.state.cold.store(cold, .release);
        return cold;
    }

    pub inline fn coldState(self: *const Object) ?*ObjectColdState {
        const storage = self.storageState() orelse return null;
        return storage.cold.load(.acquire);
    }

    pub inline fn nativeRealm(self: *const Object) ?*anyopaque {
        const cold = self.coldState() orelse return null;
        return cold.native_realm.load(.acquire);
    }

    pub fn setNativeRealm(self: *Object, fallback: std.mem.Allocator, realm: *anyopaque) std.mem.Allocator.Error!void {
        const cold = try self.ensureCold(fallback);
        gc_runtime.barrierFrom(@ptrCast(self), realm);
        std.debug.assert(cold.native_realm.load(.acquire) == null);
        cold.native_realm.store(realm, .release);
    }

    /// Install the collection-only state under the same publication lock as the
    /// cold sidecar. Callers already hold `elements_lock`, which continues to
    /// guard every map and list inside the state.
    pub fn ensureCollectionState(self: *Object, fallback: std.mem.Allocator) std.mem.Allocator.Error!*ObjectCollectionState {
        const cold = try self.ensureCold(fallback);
        if (cold.collection_state.load(.acquire)) |state| return state;
        const backing_locked = self.lockBacking();
        defer self.unlockBacking(backing_locked);
        if (cold.collection_state.load(.monotonic)) |state| return state;
        const backing = self.backingForTrackedLocked(fallback, "collection_state");
        const state = backing.allocator.create(ObjectCollectionState) catch |err| {
            if (backing.activated) self.deactivateBackingLocked("collection_state");
            return err;
        };
        state.* = .{};
        cold.collection_state.store(state, .release);
        return state;
    }

    fn ensureHashedCollectionState(self: *Object, fallback: std.mem.Allocator, hash_seed: u64, comptime backing_field: []const u8) std.mem.Allocator.Error!*ObjectCollectionState {
        const cold = try self.ensureCold(fallback);
        const backing_locked = self.lockBacking();
        defer self.unlockBacking(backing_locked);
        const coll_backing = self.backingForTrackedLocked(fallback, backing_field);
        if (cold.collection_state.load(.monotonic)) |existing| {
            if (!existing.coll_hash_seeded) {
                existing.coll_hash_seed = hash_seed;
                existing.coll_hash_seeded = true;
            }
            return existing;
        }
        const backing = self.backingForTrackedLocked(fallback, "collection_state");
        const state = backing.allocator.create(ObjectCollectionState) catch |err| {
            if (backing.activated) self.deactivateBackingLocked("collection_state");
            if (coll_backing.activated) self.deactivateBackingLocked(backing_field);
            return err;
        };
        state.* = .{
            .coll_hash_seed = hash_seed,
            .coll_hash_seeded = true,
        };
        cold.collection_state.store(state, .release);
        return state;
    }

    pub fn ensureStrongCollectionState(self: *Object, fallback: std.mem.Allocator, hash_seed: u64) std.mem.Allocator.Error!*ObjectCollectionState {
        return self.ensureHashedCollectionState(fallback, hash_seed, "coll_index");
    }

    pub fn ensureWeakCollectionState(self: *Object, fallback: std.mem.Allocator, hash_seed: u64) std.mem.Allocator.Error!*ObjectCollectionState {
        return self.ensureHashedCollectionState(fallback, hash_seed, "weak_entries");
    }

    /// Allocator for strong collection position/serial storage. Construction
    /// activates this backing category before publication; the slow path keeps
    /// direct test/embedding-created collection cells ownership-correct.
    fn collAllocator(self: *Object, fallback: std.mem.Allocator) std.mem.Allocator.Error!std.mem.Allocator {
        if (self.backingFlagsSnapshot().coll_index)
            return self.backingAllocatorIfActive() orelse fallback;
        return self.ensureBackingFor(fallback, "coll_index");
    }

    pub inline fn collectionState(self: *const Object) ?*ObjectCollectionState {
        const cold = self.coldState() orelse return null;
        return cold.collection_state.load(.acquire);
    }

    pub inline fn cApiObjectOwner(self: *const Object) ?*CApiObjectOwner {
        const storage = self.storageState() orelse return null;
        return storage.c_api_object_owner.load(.acquire);
    }

    pub fn setCApiObjectClass(
        self: *Object,
        fallback: std.mem.Allocator,
        owner: *CApiObjectOwner,
        hooks: *const HostClassHooks,
    ) std.mem.Allocator.Error!void {
        try self.setCApiObjectOwner(fallback, owner);
        owner.hooks = hooks;
    }

    /// Attach a context-owned finalization record without changing the
    /// object's property behavior. Native wrappers such as AbortSignal need
    /// deterministic teardown but are not C-API host classes.
    pub fn setCApiObjectOwner(
        self: *Object,
        fallback: std.mem.Allocator,
        owner: *CApiObjectOwner,
    ) std.mem.Allocator.Error!void {
        const backing_locked = self.lockBacking();
        defer self.unlockBacking(backing_locked);
        const storage = (try self.ensureStorageLocked(fallback)).state;
        std.debug.assert(storage.c_api_object_owner.load(.monotonic) == null);
        storage.c_api_object_owner.store(owner, .release);
    }

    pub inline fn hostClassHooks(self: *const Object) ?*const HostClassHooks {
        const owner = self.cApiObjectOwner() orelse return null;
        return owner.hooks;
    }

    /// Atomic view of the cold key-order pointer. Contents remain protected by
    /// `property_lock`; null is the shape-chain-only common case.
    pub inline fn keyOrder(self: *const Object) ?*std.ArrayListUnmanaged(KeyOrderEntry) {
        const cold = self.coldState() orelse return null;
        return cold.key_order.load(.acquire);
    }

    const accessor_writer_bit: u32 = 1 << 31;
    const accessor_reader_mask: u32 = accessor_writer_bit - 1;

    /// Atomic view of the cold accessor-map pointer. Writers remain serialized
    /// by `property_lock`; exact off-lock snapshots additionally enter the
    /// per-sidecar reader gate before touching map contents.
    pub inline fn accessorsMap(self: *const Object) ?*ObjectNameMapUnmanaged(Accessor) {
        const cold = self.coldState() orelse return null;
        return cold.accessors.load(.acquire);
    }

    fn installedNameHashContext(self: *const Object) ?ObjectNameHashContext {
        const storage = self.storageState() orelse return null;
        return storage.namedHashContext();
    }

    /// Context for callers already holding the Object's named-property lock.
    /// Exposing the value separately keeps the shared map header seed-free.
    pub inline fn nameHashContextUnlocked(self: *const Object) ?ObjectNameHashContext {
        return self.installedNameHashContext();
    }

    fn deriveNameHashContext(self: *const Object) std.mem.Allocator.Error!ObjectNameHashContext {
        if (self.shape) |shape| return .{ .seed = try shape.deriveSecureHashSeed() };
        var bytes: [@sizeOf(u64)]u8 = undefined;
        agent.engineIo().randomSecure(&bytes) catch return error.OutOfMemory;
        return .{ .seed = std.mem.readInt(u64, &bytes, .little) };
    }

    /// Prepare a seed without making it observable. The caller publishes it
    /// only after the first semantic map insertion succeeds, so allocation or
    /// entropy failure leaves the Object with neither an entry nor a context.
    fn candidateNameHashContext(self: *const Object) std.mem.Allocator.Error!ObjectNameHashContext {
        return self.installedNameHashContext() orelse try self.deriveNameHashContext();
    }

    fn publishNameHashContext(self: *Object, context: ObjectNameHashContext) void {
        const storage = self.storageState().?;
        if (storage.namedHashContext()) |installed| {
            std.debug.assert(installed.seed == context.seed);
        } else {
            storage.setNamedHashContext(context);
        }
    }

    fn scratchNameHashContext(self: *const Object, scratch_context: *?ObjectNameHashContext) std.mem.Allocator.Error!ObjectNameHashContext {
        if (scratch_context.*) |context| return context;
        const context = self.installedNameHashContext() orelse try self.deriveNameHashContext();
        scratch_context.* = context;
        return context;
    }

    fn beginAccessorRead(cold: *ObjectColdState) void {
        var observed = cold.accessor_gate.load(.acquire);
        var spins: usize = 0;
        while (true) : (spins += 1) {
            if (observed & accessor_writer_bit != 0 or observed & accessor_reader_mask == accessor_reader_mask) {
                if ((spins & 0x3f) == 0x3f) std.Thread.yield() catch {} else std.atomic.spinLoopHint();
                observed = cold.accessor_gate.load(.acquire);
                continue;
            }
            if (cold.accessor_gate.cmpxchgWeak(observed, observed + 1, .acquire, .acquire)) |changed| {
                observed = changed;
                continue;
            }
            return;
        }
    }

    fn endAccessorRead(cold: *ObjectColdState) void {
        const previous = cold.accessor_gate.fetchSub(1, .release);
        std.debug.assert(previous & accessor_reader_mask != 0);
        // A writer may have raised the high bit after this reader entered; the
        // decrement leaves that ownership bit intact and lets its drain loop
        // observe the final reader departure.
    }

    /// `property_lock` serializes writers; setting the high bit prevents new
    /// lock-free readers from entering, and the existing reader count drains
    /// before grow/mutation can invalidate a map probe. One atomic word avoids
    /// the two-variable missed-observation race of a separate flag and count.
    fn beginAccessorWrite(cold: *ObjectColdState) void {
        const previous = cold.accessor_gate.fetchOr(accessor_writer_bit, .acq_rel);
        std.debug.assert(previous & accessor_writer_bit == 0);
        var spins: usize = 0;
        while (cold.accessor_gate.load(.acquire) != accessor_writer_bit) : (spins += 1) {
            if ((spins & 0x3f) == 0x3f) std.Thread.yield() catch {} else std.atomic.spinLoopHint();
        }
    }

    fn endAccessorWrite(cold: *ObjectColdState) void {
        std.debug.assert(cold.accessor_gate.load(.monotonic) == accessor_writer_bit);
        cold.accessor_gate.store(0, .release);
    }

    /// Exact accessor snapshot whose linearization point is inside the reader
    /// gate. Map mutation waits for this copy to finish; a concurrent later
    /// insert/delete may therefore linearize on either side without exposing a
    /// reallocating `StringHashMap` to the reader.
    fn accessorSnapshot(self: *const Object, name: []const u8) ?Accessor {
        var name_bits: u64 = 0;
        return self.accessorSnapshotWithBloom(name, &name_bits);
    }

    /// Bloom-filtered variant of `accessorSnapshot`: rejects names absent from
    /// the accessor map's bloom summary inside the reader gate without running
    /// a seeded hash lookup, reusing `name_bits` across a prototype walk.
    fn accessorSnapshotWithBloom(self: *const Object, name: []const u8, name_bits: *u64) ?Accessor {
        const cold = self.coldState() orelse return null;
        const accessors = cold.accessors.load(.acquire) orelse return null;
        if (name_bits.* == 0) name_bits.* = nameBloomBits(name);
        beginAccessorRead(cold);
        defer endAccessorRead(cold);
        if (!accessors.mayContain(name_bits.*)) return null;
        return accessors.get(self.installedNameHashContext(), name);
    }

    /// Whether `name` is an own accessor, using the accessor map's bloom
    /// summary (`name_bits` = `nameBloomBits(name)`) to skip the seeded probe
    /// for every other name. Isolated realms or a held `property_lock` only:
    /// the probe does not enter the shared-realm accessor reader gate.
    pub inline fn hasOwnAccessorNamedUnlocked(self: *const Object, name: []const u8, name_bits: u64) bool {
        const accessors = self.accessorsMap() orelse return false;
        if (!accessors.mayContain(name_bits)) return false;
        return accessors.contains(self.installedNameHashContext(), name);
    }

    /// Whether `name` has an own accessor or an attribute override; false
    /// proves an own data slot for `name` is plain writable data. Same
    /// locking contract as `hasOwnAccessorNamedUnlocked`.
    pub inline fn hasOwnAccessorOrAttrNamedUnlocked(self: *const Object, name: []const u8, name_bits: u64) bool {
        if (self.hasOwnAccessorNamedUnlocked(name, name_bits)) return true;
        const attrs = self.attrsMap() orelse return false;
        if (!attrs.mayContain(name_bits)) return false;
        return attrs.contains(self.installedNameHashContext(), name);
    }

    /// Guard for one object on a cached named [[Get]] path: ordinary
    /// [[GetOwnProperty]] semantics for `name` (no Proxy, module namespace,
    /// buffer view, primitive cell, host get hook or Thread.restrict owner)
    /// and no own accessor `name`, so the object's Shape alone decides whether
    /// `name` is an own data slot or absent. Callers exclude the names that
    /// arrays, functions and String wrappers resolve exotically (`length`,
    /// `caller`, `arguments`, `prototype`, numeric keys). Isolated realms only.
    pub inline fn namedGetPathPlain(self: *const Object, name: []const u8, name_bits: u64) bool {
        if (self.is_symbol or self.is_bigint or self.proxy_revoked) return false;
        const storage = self.storageState() orelse return true;
        if (storage.c_api_object_owner.load(.monotonic) != null) return false;
        const cold = storage.cold.load(.acquire) orelse return true;
        switch (cold.rare_tag.load(.monotonic)) {
            .proxy, .module_ns, .buffer_view, .primitive => return false,
            else => {},
        }
        if (cold.restricted_to.load(.monotonic) != 0) return false;
        const accessors = cold.accessors.load(.acquire) orelse return true;
        if (!accessors.mayContain(name_bits)) return true;
        return !accessors.contains(storage.namedHashContext(), name);
    }

    /// A callable with no explicit [[Prototype]] inherits %Function.prototype%
    /// implicitly (see `Interpreter.effectiveProto`); cached paths stop there.
    pub inline fn hasImplicitFunctionProto(self: *const Object) bool {
        return self.protoAtomic() == null and !self.protoExplicitNull() and
            (self.native != null or self.hostCallback() != null or self.jsFunction() != null or self.boundFunction() != null);
    }

    /// The owning thread id for `Thread.restrict`, or zero for the overwhelmingly
    /// common unrestricted object. The cold pointer publication orders the
    /// subsequent atomic owner claim.
    pub inline fn restrictionOwner(self: *const Object) u64 {
        const cold = self.coldState() orelse return 0;
        return cold.restricted_to.load(.acquire);
    }

    pub fn claimRestriction(self: *Object, fallback: std.mem.Allocator, tid: u64) std.mem.Allocator.Error!?u64 {
        std.debug.assert(tid != 0);
        const cold = try self.ensureCold(fallback);
        // Property/packed-array kernels hold these locks across their bounded
        // batch. Publish ownership after that batch, never in its middle. Cold
        // allocation finishes before taking structure locks (property then
        // elements, matching indexed-property mutation ordering).
        self.lockProperties();
        defer self.unlockProperties();
        const elements_locked = if (self.is_array) self.lockElements() else false;
        defer self.unlockElements(elements_locked);
        return cold.restricted_to.cmpxchgStrong(0, tid, .acq_rel, .acquire);
    }

    inline fn setKeyOrder(self: *Object, order: ?*std.ArrayListUnmanaged(KeyOrderEntry)) void {
        const cold = self.coldState() orelse {
            std.debug.assert(order == null);
            return;
        };
        cold.key_order.store(order, .release);
    }

    fn ensureRare(
        self: *Object,
        fallback: std.mem.Allocator,
        comptime tag: ObjectRareTag,
        initial: @FieldType(ObjectRareState, @tagName(tag)),
    ) std.mem.Allocator.Error!*@FieldType(ObjectRareState, @tagName(tag)) {
        const cold = try self.ensureCold(fallback);
        const backing_locked = self.lockBacking();
        defer self.unlockBacking(backing_locked);
        const active = cold.rare_tag.load(.acquire);
        if (active == .none) {
            cold.rare = @unionInit(ObjectRareState, @tagName(tag), initial);
            cold.rare_tag.store(tag, .release);
        } else {
            std.debug.assert(active == tag);
        }
        return &@field(cold.rare, @tagName(tag));
    }

    pub fn initCollectionIterator(self: *Object, fallback: std.mem.Allocator, source: Value, kind: u8) std.mem.Allocator.Error!void {
        _ = try self.ensureCold(fallback);
        gcBarrier(self, source);
        _ = self.ensureRare(fallback, .collection_iterator, .{
            .source = source,
            .kind = kind,
        }) catch unreachable;
    }

    pub inline fn collectionIteratorState(self: *Object) ?*@FieldType(ObjectRareState, "collection_iterator") {
        const cold = self.coldState() orelse return null;
        if (!cold.hasRare(.collection_iterator)) return null;
        return &cold.rare.collection_iterator;
    }

    /// Content-free cursor presence probe (#643). Reads only the atomically
    /// published cold pointer and the immutable rare tag — never the cursor
    /// fields themselves — so dispatch can skip the property-lock transaction
    /// for non-collection iterators without re-introducing an unlocked read of
    /// state that peer threads mutate behind that lock.
    pub inline fn hasCollectionIterator(self: *const Object) bool {
        const cold = self.coldState() orelse return false;
        return cold.hasRare(.collection_iterator);
    }

    /// GC-visible Object edges out of the WebAssembly rare states (issue #141).
    /// At most one wasm rare tag is active per object, so a single flat
    /// snapshot covers all of them; null/empty fields mark nothing.
    pub const WasmTraceSnapshot = struct {
        module_obj: ?*Object = null,
        import_vals: []const Value = &.{},
        table_refs: []const std.atomic.Value(u64) = &.{},
        global_refs: []const *WasmGlobalRefCell = &.{},
        global_ref: ?*WasmGlobalRefCell = null,
        exception: ?*WasmException = null,
        exports_obj: ?*Object = null,
        buffer_obj: ?*Object = null,
        owner_obj: ?*Object = null,
        gc_ref: ?*WasmGcRef = null,
        gc_trace_context: ?*anyopaque = null,
        gc_trace: ?WasmGcTraceRootsFn = null,
    };

    /// Stable snapshot of every GC-visible cold/rare edge. The concurrent
    /// marker uses one backing-lock section and releases it before acquiring
    /// property or element locks, preserving the mutator's lock order.
    pub const TraceColdSnapshot = struct {
        cold: ?*ObjectColdState,
        ctor_ref: ?*Object,
        proxy_target: ?*Object,
        proxy_handler: ?*Object,
        boxed_primitive: ?Value,
        async_context_callback: ?Value,
        async_context: ?Value,
        weak_ref_target_slot: ?*std.atomic.Value(?*anyopaque),
        js_function: ?*anyopaque,
        bound_function: ?*anyopaque,
        promise_data: ?*anyopaque,
        generator: ?*anyopaque,
        iterator_helper: ?*IterHelper,
        collection_iterator_source: ?Value,
        module_ns: ?*anyopaque,
        arg_map_env: ?*anyopaque,
        typed_array: ?*TypedArrayData,
        data_view: ?*DataViewData,
        intl_locale_value: ?Value,
        getter_setter_getter: ?Value,
        getter_setter_setter: ?Value,
        wasm: WasmTraceSnapshot,
    };

    pub fn traceColdSnapshot(self: *Object, concurrent: bool) TraceColdSnapshot {
        const backing_locked = if (concurrent) self.lockBacking() else false;
        defer self.unlockBacking(backing_locked);
        const cold = self.coldState();
        return .{
            .cold = cold,
            .ctor_ref = self.ctorRef(),
            .proxy_target = self.proxyTarget(),
            .proxy_handler = self.proxyHandler(),
            .boxed_primitive = self.boxedPrimitive(),
            .async_context_callback = if (self.asyncContextFrame()) |frame| frame.callback else null,
            .async_context = if (self.asyncContextFrame()) |frame| frame.context else null,
            .weak_ref_target_slot = if (self.behavior.is_weak_ref and cold != null and cold.?.hasRare(.weak_ref))
                &cold.?.rare.weak_ref.target
            else
                null,
            .js_function = self.jsFunction(),
            .bound_function = self.boundFunction(),
            .promise_data = self.promiseData(),
            .generator = self.generator(),
            .iterator_helper = self.iteratorHelper(),
            .collection_iterator_source = if (self.collectionIteratorState()) |state| state.source else null,
            .module_ns = self.moduleNs(),
            .arg_map_env = if (cold) |state| state.arg_map_env else null,
            .typed_array = self.typedArray(),
            .data_view = self.dataView(),
            .intl_locale_value = if (self.intlLocaleData()) |data| data.locale else null,
            .getter_setter_getter = if (self.getterSetterCellData()) |cell| cell.getterValue() else null,
            .getter_setter_setter = if (self.getterSetterCellData()) |cell| cell.setterValue() else null,
            .wasm = if (cold) |state| wasmTraceSnapshot(state) else .{},
        };
    }

    /// Copy the active wasm rare state's Object edges into a flat snapshot.
    /// Called under the backing lock (concurrent mark) or in a quiescent world.
    fn wasmTraceSnapshot(cold: *ObjectColdState) WasmTraceSnapshot {
        return switch (cold.rare_tag.load(.acquire)) {
            .wasm_instance => instance: {
                const state = cold.rare.wasm_instance;
                const gc_state = state.gc_state;
                break :instance .{
                    .module_obj = state.module_obj,
                    .import_vals = state.import_vals,
                    .global_refs = if (gc_state) |trace| trace.global_refs else &.{},
                    .exports_obj = state.exports_obj,
                    .gc_trace_context = if (gc_state) |trace| trace.context else null,
                    .gc_trace = if (gc_state) |trace| trace.trace else null,
                };
            },
            .wasm_memory => memory: {
                const state = cold.rare.wasm_memory;
                const gc_state = state.gc_state;
                break :memory .{
                    .buffer_obj = state.buffer_obj,
                    .owner_obj = state.owner_obj,
                    .gc_trace_context = if (gc_state) |trace| trace.context else null,
                    .gc_trace = if (gc_state) |trace| trace.trace orelse trace.verify else null,
                };
            },
            .wasm_table => table: {
                const state = cold.rare.wasm_table;
                const gc_state = state.gc_state;
                break :table .{
                    .table_refs = state.refs,
                    .owner_obj = state.owner_obj,
                    .gc_trace_context = if (gc_state) |trace| trace.context else null,
                    .gc_trace = if (gc_state) |trace| trace.trace orelse trace.verify else null,
                };
            },
            .wasm_global => global: {
                const state = cold.rare.wasm_global;
                const gc_state = state.gc_state;
                break :global .{
                    .global_ref = state.ref,
                    .owner_obj = state.owner_obj,
                    .gc_trace_context = if (gc_state) |trace| trace.context else null,
                    .gc_trace = if (gc_state) |trace| trace.trace orelse trace.verify else null,
                };
            },
            .wasm_function => .{ .owner_obj = cold.rare.wasm_function.owner_obj },
            .wasm_tag => .{ .owner_obj = cold.rare.wasm_tag.owner_obj },
            .wasm_exception => .{
                .import_vals = cold.rare.wasm_exception.payload_values,
                .owner_obj = cold.rare.wasm_exception.owner_obj,
                .exception = cold.rare.wasm_exception.exception,
            },
            .wasm_gc_ref => .{ .gc_ref = cold.rare.wasm_gc_ref.reference },
            else => .{},
        };
    }

    pub inline fn getterSetterCellData(self: *const Object) ?GetterSetterCellData {
        if (!self.behavior.is_getter_setter) return null;
        return .{
            .first = self.inline_slots[0].bits,
            .second = self.inline_slots[1].bits,
            .custom = self.behavior.is_custom_getter_setter,
        };
    }

    pub fn setGetterSetterCellData(self: *Object, data: GetterSetterCellData) void {
        std.debug.assert(self.shape == null);
        if (!data.custom) {
            gcBarrier(self, .{ .bits = data.first });
            gcBarrier(self, .{ .bits = data.second });
        }
        self.inline_slots[0] = .{ .bits = data.first };
        self.inline_slots[1] = .{ .bits = data.second };
        self.behavior.is_getter_setter = true;
        self.behavior.is_custom_getter_setter = data.custom;
    }

    /// The symbol's encoded property key. The bytes live in the symbol's own
    /// sidecar and are released with it. Objects copy a key they install, but
    /// recovering the Symbol from that key later (`getOwnPropertySymbols`,
    /// Proxy traps) needs the symbol to still exist: install the key of a
    /// symbol that is not a rooted intrinsic only through
    /// `Interpreter.keyOf` / `registerSymbol`, which keep it alive.
    pub inline fn symbolKey(self: *const Object) []const u8 {
        const cold = self.coldState() orelse return "";
        if (!cold.hasRare(.primitive)) return "";
        const symbol = &cold.rare.primitive.symbol;
        return symbol.key_bytes[0..symbol.key_len];
    }

    pub inline fn symbolDescription(self: *const Object) ?[]const u8 {
        const cold = self.coldState() orelse return null;
        if (!cold.hasRare(.primitive)) return null;
        return cold.rare.primitive.symbol.description.get();
    }

    pub inline fn bigIntValue(self: *const Object) i128 {
        const cold = self.coldState() orelse return 0;
        if (!cold.hasRare(.primitive)) return 0;
        return cold.rare.primitive.bigint.value;
    }

    pub inline fn bigIntText(self: *const Object) ?[]const u8 {
        const cold = self.coldState() orelse return null;
        if (!cold.hasRare(.primitive)) return null;
        return cold.rare.primitive.bigint.text.get();
    }

    pub fn setBigIntText(self: *Object, fallback: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error!void {
        _ = try self.ensureCold(fallback);
        const backing = self.backingFor(fallback, "cold");
        const duped = try backing.dupe(u8, text);
        const owned = self.backingAllocatorIfActive() != null;
        errdefer if (owned) backing.free(duped);
        const state = try self.ensureRare(fallback, .primitive, .{ .bigint = .{
            .text = .init(duped),
            .text_owned = owned,
        } });
        const backing_locked = self.lockBacking();
        defer self.unlockBacking(backing_locked);
        const bigint = &state.bigint;
        if (bigint.text.ptr != duped.ptr) {
            if (bigint.text_owned) if (bigint.text.get()) |old| {
                if (self.backingAllocatorIfActive()) |old_alloc| old_alloc.free(old);
            };
            bigint.text = .init(duped);
            bigint.text_owned = owned;
        }
    }

    pub fn setPrimitiveState(self: *Object, fallback: std.mem.Allocator, primitive: ObjectPrimitiveState) std.mem.Allocator.Error!void {
        const state = try self.ensureRare(fallback, .primitive, primitive);
        state.* = primitive;
    }

    pub fn setSymbolKey(self: *Object, key: []const u8) void {
        const symbol = &self.coldState().?.rare.primitive.symbol;
        std.debug.assert(key.len <= symbol_key_capacity);
        @memcpy(symbol.key_bytes[0..key.len], key);
        symbol.key_len = @intCast(key.len);
    }

    /// Give an unpublished symbol its [[Description]]. The bytes are copied
    /// into the object's own backing, which the collector releases with the
    /// object; the caller keeps ownership of `description`. The sidecar holds
    /// unmanaged bytes, so they cannot borrow a moving String cell (#816),
    /// and in the execution arena they outlived every collected symbol (#1139).
    pub fn setSymbolDescription(self: *Object, fallback: std.mem.Allocator, description: ?[]const u8) std.mem.Allocator.Error!void {
        const symbol = &self.coldState().?.rare.primitive.symbol;
        std.debug.assert(symbol.description.ptr == null);
        const bytes = description orelse return;
        const backing = self.backingFor(fallback, "cold");
        symbol.description = .init(try backing.dupe(u8, bytes));
        symbol.description_owned = self.backingAllocatorIfActive() != null;
    }

    pub inline fn errorName(self: *const Object) []const u8 {
        const backing_locked = @constCast(self).lockBacking();
        defer @constCast(self).unlockBacking(backing_locked);
        const cold = self.coldState() orelse return "";
        if (!cold.hasRare(.error_state)) return "";
        return cold.rare.error_state.name;
    }

    pub inline fn errorCtor(self: *const Object) ?[]const u8 {
        const backing_locked = @constCast(self).lockBacking();
        defer @constCast(self).unlockBacking(backing_locked);
        const cold = self.coldState() orelse return null;
        if (!cold.hasRare(.error_state)) return null;
        return cold.rare.error_state.ctor.get();
    }

    pub inline fn errorStackFrames(self: *const Object) []const ErrorStackFrame {
        const backing_locked = @constCast(self).lockBacking();
        defer @constCast(self).unlockBacking(backing_locked);
        const cold = self.coldState() orelse return &.{};
        if (!cold.hasRare(.error_state)) return &.{};
        const stack = cold.rare.error_state.stack orelse return &.{};
        return stack.frames;
    }

    pub inline fn hasMaterializedErrorInfo(self: *const Object) bool {
        const cold = self.coldState() orelse return false;
        return cold.hasRare(.error_state) and cold.rare.error_state.stack_materialized;
    }

    pub inline fn markErrorInfoMaterialized(self: *Object) void {
        const cold = self.coldState() orelse return;
        if (cold.hasRare(.error_state)) cold.rare.error_state.stack_materialized = true;
    }

    pub inline fn isWasmUncatchableException(self: *const Object) bool {
        const cold = self.coldState() orelse return false;
        return cold.hasRare(.error_state) and cold.rare.error_state.wasm_uncatchable;
    }

    pub inline fn markWasmUncatchableException(self: *Object) void {
        const cold = self.coldState() orelse return;
        if (cold.hasRare(.error_state)) cold.rare.error_state.wasm_uncatchable = true;
    }

    pub inline fn moduleNs(self: *const Object) ?*anyopaque {
        const cold = self.coldState() orelse return null;
        if (!cold.hasRare(.module_ns)) return null;
        return cold.rare.module_ns.ptr;
    }

    pub fn setModuleNs(self: *Object, fallback: std.mem.Allocator, module_ns: *anyopaque) std.mem.Allocator.Error!void {
        _ = try self.ensureCold(fallback);
        gc_runtime.barrierFrom(@ptrCast(self), module_ns);
        const state = self.ensureRare(fallback, .module_ns, .{ .ptr = module_ns }) catch unreachable;
        if (state.ptr != module_ns) {
            const backing_locked = self.lockBacking();
            defer self.unlockBacking(backing_locked);
            state.ptr = module_ns;
        }
    }

    pub inline fn weakRefTarget(self: *const Object) ?*Object {
        const cold = self.coldState() orelse return null;
        if (!cold.hasRare(.weak_ref)) return null;
        const raw = cold.rare.weak_ref.target.load(.acquire) orelse return null;
        return @ptrCast(@alignCast(raw));
    }

    pub fn setWeakRefTarget(self: *Object, fallback: std.mem.Allocator, target: *Object) std.mem.Allocator.Error!void {
        const state = try self.ensureRare(fallback, .weak_ref, .{ .target = .init(@ptrCast(target)) });
        // Old-generation WeakRef must be remembered for minor GC pruning (#141).
        gc_runtime.barrierWeak(@ptrCast(self));
        state.target.store(@ptrCast(target), .release);
    }

    pub inline fn weakRefTargetSlot(self: *Object) *std.atomic.Value(?*anyopaque) {
        return &self.coldState().?.rare.weak_ref.target;
    }

    pub inline fn hostCallback(self: *const Object) ?HostCallback {
        const cold = self.coldState() orelse return null;
        if (!cold.hasRare(.host_callback)) return null;
        return cold.rare.host_callback.callback;
    }

    pub inline fn hostCallbackContext(self: *const Object) ?*anyopaque {
        const cold = self.coldState() orelse return null;
        if (!cold.hasRare(.host_callback)) return null;
        return cold.rare.host_callback.context;
    }

    pub fn setHostCallback(
        self: *Object,
        fallback: std.mem.Allocator,
        callback: HostCallback,
        context: *anyopaque,
    ) std.mem.Allocator.Error!void {
        const state = try self.ensureRare(fallback, .host_callback, .{
            .callback = callback,
            .context = context,
        });
        if (state.callback != callback or state.context != context) {
            const backing_locked = self.lockBacking();
            defer self.unlockBacking(backing_locked);
            state.callback = callback;
            state.context = context;
        }
    }

    pub inline fn boxedPrimitive(self: *const Object) ?Value {
        const cold = self.coldState() orelse return null;
        if (!cold.hasRare(.boxed_primitive)) return null;
        return cold.rare.boxed_primitive.value;
    }

    pub fn setBoxedPrimitive(self: *Object, fallback: std.mem.Allocator, primitive: Value) std.mem.Allocator.Error!void {
        _ = try self.ensureCold(fallback);
        gcBarrier(self, primitive);
        const state = self.ensureRare(fallback, .boxed_primitive, .{ .value = primitive }) catch unreachable;
        if (state.value.bits != primitive.bits) {
            const backing_locked = self.lockBacking();
            defer self.unlockBacking(backing_locked);
            state.value = primitive;
        }
    }

    pub inline fn generator(self: *const Object) ?*anyopaque {
        const cold = self.coldState() orelse return null;
        if (!cold.hasRare(.generator)) return null;
        return cold.rare.generator.ptr;
    }

    pub fn setGenerator(self: *Object, fallback: std.mem.Allocator, raw_generator: *anyopaque) std.mem.Allocator.Error!void {
        _ = try self.ensureCold(fallback);
        gc_runtime.barrierFrom(@ptrCast(self), raw_generator);
        const state = self.ensureRare(fallback, .generator, .{ .ptr = raw_generator }) catch unreachable;
        if (state.ptr != raw_generator) {
            const backing_locked = self.lockBacking();
            defer self.unlockBacking(backing_locked);
            state.ptr = raw_generator;
        }
    }

    pub inline fn iteratorHelper(self: *const Object) ?*IterHelper {
        const cold = self.coldState() orelse return null;
        if (!cold.hasRare(.iter_helper)) return null;
        return cold.rare.iter_helper.ptr;
    }

    pub fn setIteratorHelper(self: *Object, fallback: std.mem.Allocator, helper: *IterHelper) std.mem.Allocator.Error!void {
        _ = try self.ensureCold(fallback);
        gc_runtime.barrierFrom(@ptrCast(self), helper);
        const state = self.ensureRare(fallback, .iter_helper, .{ .ptr = helper }) catch unreachable;
        if (state.ptr != helper) {
            const backing_locked = self.lockBacking();
            defer self.unlockBacking(backing_locked);
            state.ptr = helper;
        }
    }

    pub inline fn boundFunction(self: *const Object) ?*anyopaque {
        const cold = self.coldState() orelse return null;
        if (!cold.hasRare(.bound_function)) return null;
        return cold.rare.bound_function.ptr;
    }

    pub fn setBoundFunction(self: *Object, fallback: std.mem.Allocator, bound_function: *anyopaque) std.mem.Allocator.Error!void {
        _ = try self.ensureCold(fallback);
        gc_runtime.barrierFrom(@ptrCast(self), bound_function);
        const state = self.ensureRare(fallback, .bound_function, .{ .ptr = bound_function }) catch unreachable;
        if (state.ptr != bound_function) {
            const backing_locked = self.lockBacking();
            defer self.unlockBacking(backing_locked);
            state.ptr = bound_function;
        }
    }

    pub inline fn asyncContextFrame(self: *const Object) ?*@FieldType(ObjectRareState, "async_context_frame") {
        const cold = self.coldState() orelse return null;
        if (!cold.hasRare(.async_context_frame)) return null;
        return @constCast(&cold.rare.async_context_frame);
    }

    pub fn setAsyncContextFrame(
        self: *Object,
        fallback: std.mem.Allocator,
        callback: Value,
        context: Value,
    ) std.mem.Allocator.Error!void {
        _ = try self.ensureCold(fallback);
        gcBarrier(self, callback);
        gcBarrier(self, context);
        const state = self.ensureRare(fallback, .async_context_frame, .{
            .callback = callback,
            .context = context,
        }) catch unreachable;
        if (state.callback.bits != callback.bits or state.context.bits != context.bits) {
            const backing_locked = self.lockBacking();
            defer self.unlockBacking(backing_locked);
            state.callback = callback;
            state.context = context;
        }
    }

    pub inline fn proxyTarget(self: *const Object) ?*Object {
        const cold = self.coldState() orelse return null;
        if (!cold.hasRare(.proxy)) return null;
        return cold.rare.proxy.target.load(.acquire);
    }

    pub inline fn proxyHandler(self: *const Object) ?*Object {
        const cold = self.coldState() orelse return null;
        if (!cold.hasRare(.proxy)) return null;
        return cold.rare.proxy.handler.load(.acquire);
    }

    pub fn setProxyState(
        self: *Object,
        fallback: std.mem.Allocator,
        target: *Object,
        handler: *Object,
        constructor: bool,
    ) std.mem.Allocator.Error!void {
        _ = try self.ensureCold(fallback);
        gcBarrier(self, Value.obj(target));
        gcBarrier(self, Value.obj(handler));
        const state = self.ensureRare(fallback, .proxy, .{
            .target = .init(target),
            .handler = .init(handler),
            .constructor = constructor,
        }) catch unreachable;
        state.target.store(target, .release);
        state.handler.store(handler, .release);
        state.constructor = constructor;
    }

    /// Whether this proxy has a [[Construct]] internal method.
    pub inline fn proxyIsConstructor(self: *const Object) bool {
        const cold = self.coldState() orelse return false;
        if (!cold.hasRare(.proxy)) return false;
        return cold.rare.proxy.constructor;
    }

    pub fn clearProxyState(self: *Object) void {
        const cold = self.coldState() orelse return;
        if (!cold.hasRare(.proxy)) return;
        cold.rare.proxy.target.store(null, .release);
        cold.rare.proxy.handler.store(null, .release);
    }

    pub inline fn arrayBuffer(self: *const Object) ?*ArrayBufferData {
        const cold = self.coldState() orelse return null;
        if (!cold.hasRare(.buffer_view)) return null;
        return cold.rare.buffer_view.array_buffer;
    }

    pub inline fn typedArray(self: *const Object) ?*TypedArrayData {
        const cold = self.coldState() orelse return null;
        if (!cold.hasRare(.buffer_view)) return null;
        return cold.rare.buffer_view.typed_array;
    }

    pub inline fn dataView(self: *const Object) ?*DataViewData {
        const cold = self.coldState() orelse return null;
        if (!cold.hasRare(.buffer_view)) return null;
        return cold.rare.buffer_view.data_view;
    }

    fn bufferViewState(self: *Object, fallback: std.mem.Allocator) std.mem.Allocator.Error!*@FieldType(ObjectRareState, "buffer_view") {
        return self.ensureRare(fallback, .buffer_view, .{});
    }

    pub fn setArrayBuffer(self: *Object, fallback: std.mem.Allocator, data: *ArrayBufferData) std.mem.Allocator.Error!void {
        const state = try self.ensureRare(fallback, .buffer_view, .{ .array_buffer = data });
        if (state.array_buffer != data) {
            const backing_locked = self.lockBacking();
            defer self.unlockBacking(backing_locked);
            state.array_buffer = data;
        }
    }

    pub fn setTypedArray(self: *Object, fallback: std.mem.Allocator, data: *TypedArrayData) std.mem.Allocator.Error!void {
        _ = try self.ensureCold(fallback);
        gcBarrier(self, Value.obj(data.buffer));
        const state = self.ensureRare(fallback, .buffer_view, .{ .typed_array = data }) catch unreachable;
        if (state.typed_array != data) {
            const backing_locked = self.lockBacking();
            defer self.unlockBacking(backing_locked);
            state.typed_array = data;
        }
    }

    pub fn setDataView(self: *Object, fallback: std.mem.Allocator, data: *DataViewData) std.mem.Allocator.Error!void {
        _ = try self.ensureCold(fallback);
        gcBarrier(self, Value.obj(data.buffer));
        const state = self.ensureRare(fallback, .buffer_view, .{ .data_view = data }) catch unreachable;
        if (state.data_view != data) {
            const backing_locked = self.lockBacking();
            defer self.unlockBacking(backing_locked);
            state.data_view = data;
        }
    }

    pub fn clearArrayBuffer(self: *Object) void {
        const cold = self.coldState() orelse return;
        if (cold.hasRare(.buffer_view)) cold.rare.buffer_view.array_buffer = null;
    }

    pub fn clearTypedArray(self: *Object) void {
        const cold = self.coldState() orelse return;
        if (cold.hasRare(.buffer_view)) cold.rare.buffer_view.typed_array = null;
    }

    pub fn clearDataView(self: *Object) void {
        const cold = self.coldState() orelse return;
        if (cold.hasRare(.buffer_view)) cold.rare.buffer_view.data_view = null;
    }

    // ---- WebAssembly JS API rare-state accessors (issue #141) ----------------
    // Getter/setter pairs mirror the buffer_view pattern above: the getter
    // probes the published tag, the setter ensures the sidecar payload. For
    // payloads with Object edges the state accessor hands out the mutable
    // payload struct so the wasm API can fill several fields in one ensure.

    pub inline fn wasmModule(self: *const Object) ?*anyopaque {
        const cold = self.coldState() orelse return null;
        if (!cold.hasRare(.wasm_module)) return null;
        return cold.rare.wasm_module.mod;
    }

    pub fn setWasmModule(self: *Object, fallback: std.mem.Allocator, mod: *anyopaque) std.mem.Allocator.Error!void {
        const state = try self.ensureRare(fallback, .wasm_module, .{ .mod = mod });
        if (state.mod != mod) {
            const backing_locked = self.lockBacking();
            defer self.unlockBacking(backing_locked);
            state.mod = mod;
        }
    }

    pub inline fn wasmInstance(self: *const Object) ?*@FieldType(ObjectRareState, "wasm_instance") {
        const cold = self.coldState() orelse return null;
        if (!cold.hasRare(.wasm_instance)) return null;
        return &cold.rare.wasm_instance;
    }

    pub fn wasmInstanceState(self: *Object, fallback: std.mem.Allocator) std.mem.Allocator.Error!*@FieldType(ObjectRareState, "wasm_instance") {
        return self.ensureRare(fallback, .wasm_instance, .{});
    }

    /// Copy the complete Memory wrapper record while it is stable. Shared
    /// memory growth replaces `buffer_obj` after the wrapper has already been
    /// published to other no-GIL mutators, so callers must not retain a raw
    /// pointer into the rare-state union across that replacement.
    pub fn wasmMemorySnapshot(self: *Object) ?@FieldType(ObjectRareState, "wasm_memory") {
        const backing_locked = self.lockBacking();
        defer self.unlockBacking(backing_locked);
        const cold = self.coldState() orelse return null;
        if (!cold.hasRare(.wasm_memory)) return null;
        return cold.rare.wasm_memory;
    }

    /// Atomically replace a Memory wrapper's current buffer. For unshared
    /// memory, detaching the historical ArrayBuffer and publishing its
    /// replacement occur under the same wrapper lock, so a concurrent getter
    /// observes either the complete old record or the complete new record.
    pub fn replaceWasmMemoryBuffer(self: *Object, fresh: *Object, detach_old: bool) bool {
        return self.replaceWasmMemoryBufferLocked(fresh, detach_old, null);
    }

    pub fn replaceWasmMemoryBufferLocked(
        self: *Object,
        fresh: *Object,
        detach_old: bool,
        already_locked_buffer: ?*ArrayBufferData,
    ) bool {
        const backing_locked = self.lockBacking();
        defer self.unlockBacking(backing_locked);
        const cold = self.coldState() orelse return false;
        if (!cold.hasRare(.wasm_memory)) return false;
        const state = &cold.rare.wasm_memory;
        const old_object = state.buffer_obj orelse return false;
        if (detach_old) {
            const old = old_object.arrayBuffer() orelse return false;
            // Generated native handles promise stable backing ownership.
            if (old.native_handle.load(.acquire) != null) return false;
            const need_lock = already_locked_buffer != old;
            if (need_lock) old.lockBuffer();
            old.swapLocalData(&.{});
            old.setDetached(true);
            if (need_lock) old.unlockBuffer();
        }
        gcBarrier(self, Value.obj(fresh));
        state.buffer_obj = fresh;
        return true;
    }

    pub fn wasmMemoryState(self: *Object, fallback: std.mem.Allocator) std.mem.Allocator.Error!*@FieldType(ObjectRareState, "wasm_memory") {
        return self.ensureRare(fallback, .wasm_memory, .{});
    }

    pub inline fn wasmTable(self: *const Object) ?*@FieldType(ObjectRareState, "wasm_table") {
        const cold = self.coldState() orelse return null;
        if (!cold.hasRare(.wasm_table)) return null;
        return &cold.rare.wasm_table;
    }

    pub fn wasmTableState(self: *Object, fallback: std.mem.Allocator) std.mem.Allocator.Error!*@FieldType(ObjectRareState, "wasm_table") {
        return self.ensureRare(fallback, .wasm_table, .{});
    }

    pub fn setWasmTableRefs(self: *Object, fallback: std.mem.Allocator, refs: []const std.atomic.Value(u64)) std.mem.Allocator.Error!void {
        _ = try self.ensureRare(fallback, .wasm_table, .{});
        self.replaceWasmTableRefs(refs);
    }

    pub fn replaceWasmTableRefs(self: *Object, refs: []const std.atomic.Value(u64)) void {
        for (refs) |*ref| {
            gcBarrier(self, .{ .bits = ref.load(.acquire) });
        }
        const backing_locked = self.lockBacking();
        defer self.unlockBacking(backing_locked);
        self.coldState().?.rare.wasm_table.refs = refs;
    }

    pub inline fn wasmGlobal(self: *const Object) ?*@FieldType(ObjectRareState, "wasm_global") {
        const cold = self.coldState() orelse return null;
        if (!cold.hasRare(.wasm_global)) return null;
        return &cold.rare.wasm_global;
    }

    pub fn wasmGlobalState(self: *Object, fallback: std.mem.Allocator) std.mem.Allocator.Error!*@FieldType(ObjectRareState, "wasm_global") {
        return self.ensureRare(fallback, .wasm_global, .{});
    }

    pub inline fn wasmFunction(self: *const Object) ?*@FieldType(ObjectRareState, "wasm_function") {
        const cold = self.coldState() orelse return null;
        if (!cold.hasRare(.wasm_function)) return null;
        return &cold.rare.wasm_function;
    }

    pub fn wasmFunctionState(self: *Object, fallback: std.mem.Allocator) std.mem.Allocator.Error!*@FieldType(ObjectRareState, "wasm_function") {
        return self.ensureRare(fallback, .wasm_function, .{});
    }

    pub inline fn wasmTag(self: *const Object) ?*@FieldType(ObjectRareState, "wasm_tag") {
        const cold = self.coldState() orelse return null;
        if (!cold.hasRare(.wasm_tag)) return null;
        return &cold.rare.wasm_tag;
    }

    pub fn wasmTagState(self: *Object, fallback: std.mem.Allocator) std.mem.Allocator.Error!*@FieldType(ObjectRareState, "wasm_tag") {
        return self.ensureRare(fallback, .wasm_tag, .{});
    }

    pub inline fn wasmException(self: *const Object) ?*@FieldType(ObjectRareState, "wasm_exception") {
        const cold = self.coldState() orelse return null;
        if (!cold.hasRare(.wasm_exception)) return null;
        return &cold.rare.wasm_exception;
    }

    pub fn wasmExceptionState(self: *Object, fallback: std.mem.Allocator) std.mem.Allocator.Error!*@FieldType(ObjectRareState, "wasm_exception") {
        return self.ensureRare(fallback, .wasm_exception, .{});
    }

    pub fn publishWasmException(self: *Object, fallback: std.mem.Allocator, exception: *WasmException) std.mem.Allocator.Error!void {
        _ = try self.ensureCold(fallback);
        if (exception.is_js_exception) gcBarrier(self, exception.js_exception);
        for (exception.externrefs) |v| gcBarrier(self, v);
        for (exception.payload) |slot| switch (slot) {
            .externref, .hostref => |v| gcBarrier(self, v),
            else => {},
        };
        const state = self.ensureRare(fallback, .wasm_exception, .{ .exception = exception }) catch unreachable;
        if (state.exception != exception) {
            const backing_locked = self.lockBacking();
            defer self.unlockBacking(backing_locked);
            state.exception = exception;
        }
    }

    pub inline fn wasmGcReference(self: *const Object) ?*@FieldType(ObjectRareState, "wasm_gc_ref") {
        const cold = self.coldState() orelse return null;
        if (!cold.hasRare(.wasm_gc_ref)) return null;
        return &cold.rare.wasm_gc_ref;
    }

    pub fn wasmGcReferenceState(self: *Object, fallback: std.mem.Allocator) std.mem.Allocator.Error!*@FieldType(ObjectRareState, "wasm_gc_ref") {
        return self.ensureRare(fallback, .wasm_gc_ref, .{});
    }

    pub fn publishWasmGcReference(
        self: *Object,
        fallback: std.mem.Allocator,
        reference: *WasmGcRef,
        root: *anyopaque,
        release: WasmGcReleaseFn,
    ) std.mem.Allocator.Error!void {
        _ = try self.ensureCold(fallback);
        const BarrierMarker = struct {
            fn mark(raw: *anyopaque, child: Value) void {
                const owner: *Object = @ptrCast(@alignCast(raw));
                gcBarrier(owner, child);
            }
        };
        reference.trace(reference, @ptrCast(self), BarrierMarker.mark);
        const state = self.ensureRare(fallback, .wasm_gc_ref, .{
            .reference = reference,
            .root = root,
            .release = release,
        }) catch unreachable;
        if (state.reference != reference or state.root != root or state.release != release) {
            const backing_locked = self.lockBacking();
            defer self.unlockBacking(backing_locked);
            state.reference = reference;
            state.root = root;
            state.release = release;
        }
    }

    pub inline fn temporalData(self: *const Object) ?*TemporalData {
        if (@atomicLoad(ObjectPrivateDataTag, &self.private_data_tag, .acquire) == .temporal) return @ptrCast(@alignCast(self.private_data));
        const cold = self.coldState() orelse return null;
        if (!cold.hasRare(.temporal)) return null;
        return cold.rare.temporal.ptr;
    }

    pub inline fn intlNumberFormatData(self: *const Object) ?*IntlNumberFormatData {
        const cold = self.coldState() orelse return null;
        if (!cold.hasRare(.intl_number_format)) return null;
        return cold.rare.intl_number_format.ptr;
    }

    pub inline fn intlLocaleData(self: *const Object) ?*IntlLocaleData {
        const cold = self.coldState() orelse return null;
        if (!cold.hasRare(.intl_locale)) return null;
        return cold.rare.intl_locale.ptr;
    }

    pub fn setIntlLocaleData(self: *Object, fallback: std.mem.Allocator, data: *IntlLocaleData) std.mem.Allocator.Error!void {
        // Reserve cold sidecar first so no allocation/GC can occur between the
        // write barrier and sidecar publication.
        _ = try self.ensureCold(fallback);
        gcBarrier(self, data.locale);
        const state = self.ensureRare(fallback, .intl_locale, .{ .ptr = data }) catch unreachable;
        if (state.ptr != data) {
            const backing_locked = self.lockBacking();
            defer self.unlockBacking(backing_locked);
            state.ptr = data;
        }
    }

    pub fn clearIntlLocaleData(self: *Object) void {
        const cold = self.coldState() orelse return;
        if (cold.hasRare(.intl_locale)) cold.rare.intl_locale.ptr = null;
    }

    pub fn setIntlNumberFormatData(self: *Object, fallback: std.mem.Allocator, data: *IntlNumberFormatData) std.mem.Allocator.Error!void {
        const state = try self.ensureRare(fallback, .intl_number_format, .{ .ptr = data });
        if (state.ptr != data) {
            const backing_locked = self.lockBacking();
            defer self.unlockBacking(backing_locked);
            state.ptr = data;
        }
    }

    pub fn clearIntlNumberFormatData(self: *Object) void {
        const cold = self.coldState() orelse return;
        if (cold.hasRare(.intl_number_format)) cold.rare.intl_number_format.ptr = null;
    }

    pub inline fn intlDateTimeFormatData(self: *const Object) ?*IntlDateTimeFormatData {
        const cold = self.coldState() orelse return null;
        if (!cold.hasRare(.intl_date_time_format)) return null;
        return cold.rare.intl_date_time_format.ptr;
    }

    pub fn setIntlDateTimeFormatData(self: *Object, fallback: std.mem.Allocator, data: *IntlDateTimeFormatData) std.mem.Allocator.Error!void {
        const state = try self.ensureRare(fallback, .intl_date_time_format, .{ .ptr = data });
        if (state.ptr != data) {
            const backing_locked = self.lockBacking();
            defer self.unlockBacking(backing_locked);
            state.ptr = data;
        }
    }

    pub fn clearIntlDateTimeFormatData(self: *Object) void {
        const cold = self.coldState() orelse return;
        if (cold.hasRare(.intl_date_time_format)) cold.rare.intl_date_time_format.ptr = null;
    }

    pub inline fn intlCollatorData(self: *const Object) ?*IntlCollatorData {
        const cold = self.coldState() orelse return null;
        if (!cold.hasRare(.intl_collator)) return null;
        return cold.rare.intl_collator.ptr;
    }

    pub fn setIntlCollatorData(self: *Object, fallback: std.mem.Allocator, data: *IntlCollatorData) std.mem.Allocator.Error!void {
        const state = try self.ensureRare(fallback, .intl_collator, .{ .ptr = data });
        if (state.ptr != data) {
            const backing_locked = self.lockBacking();
            defer self.unlockBacking(backing_locked);
            state.ptr = data;
        }
    }

    pub fn clearIntlCollatorData(self: *Object) void {
        const cold = self.coldState() orelse return;
        if (cold.hasRare(.intl_collator)) cold.rare.intl_collator.ptr = null;
    }

    pub inline fn intlDisplayNamesData(self: *const Object) ?*IntlDisplayNamesData {
        const cold = self.coldState() orelse return null;
        if (!cold.hasRare(.intl_display_names)) return null;
        return cold.rare.intl_display_names.ptr;
    }

    pub fn setIntlDisplayNamesData(self: *Object, fallback: std.mem.Allocator, data: *IntlDisplayNamesData) std.mem.Allocator.Error!void {
        const state = try self.ensureRare(fallback, .intl_display_names, .{ .ptr = data });
        if (state.ptr != data) {
            const backing_locked = self.lockBacking();
            defer self.unlockBacking(backing_locked);
            state.ptr = data;
        }
    }

    pub fn clearIntlDisplayNamesData(self: *Object) void {
        const cold = self.coldState() orelse return;
        if (cold.hasRare(.intl_display_names)) cold.rare.intl_display_names.ptr = null;
    }

    pub inline fn intlRelativeTimeFormatData(self: *const Object) ?*IntlRelativeTimeFormatData {
        const cold = self.coldState() orelse return null;
        if (!cold.hasRare(.intl_relative_time_format)) return null;
        return cold.rare.intl_relative_time_format.ptr;
    }

    pub fn setIntlRelativeTimeFormatData(self: *Object, fallback: std.mem.Allocator, data: *IntlRelativeTimeFormatData) std.mem.Allocator.Error!void {
        const state = try self.ensureRare(fallback, .intl_relative_time_format, .{ .ptr = data });
        if (state.ptr != data) {
            const backing_locked = self.lockBacking();
            defer self.unlockBacking(backing_locked);
            state.ptr = data;
        }
    }

    pub fn clearIntlRelativeTimeFormatData(self: *Object) void {
        const cold = self.coldState() orelse return;
        if (cold.hasRare(.intl_relative_time_format)) cold.rare.intl_relative_time_format.ptr = null;
    }

    pub inline fn intlListFormatData(self: *const Object) ?*IntlListFormatData {
        const cold = self.coldState() orelse return null;
        if (!cold.hasRare(.intl_list_format)) return null;
        return cold.rare.intl_list_format.ptr;
    }

    pub fn setIntlListFormatData(self: *Object, fallback: std.mem.Allocator, data: *IntlListFormatData) std.mem.Allocator.Error!void {
        const state = try self.ensureRare(fallback, .intl_list_format, .{ .ptr = data });
        if (state.ptr != data) {
            const backing_locked = self.lockBacking();
            defer self.unlockBacking(backing_locked);
            state.ptr = data;
        }
    }

    pub fn clearIntlListFormatData(self: *Object) void {
        const cold = self.coldState() orelse return;
        if (cold.hasRare(.intl_list_format)) cold.rare.intl_list_format.ptr = null;
    }

    pub inline fn intlSegmenterData(self: *const Object) ?*IntlSegmenterData {
        const cold = self.coldState() orelse return null;
        if (!cold.hasRare(.intl_segmenter)) return null;
        return cold.rare.intl_segmenter.ptr;
    }

    pub fn setIntlSegmenterData(self: *Object, fallback: std.mem.Allocator, data: *IntlSegmenterData) std.mem.Allocator.Error!void {
        const state = try self.ensureRare(fallback, .intl_segmenter, .{ .ptr = data });
        if (state.ptr != data) {
            const backing_locked = self.lockBacking();
            defer self.unlockBacking(backing_locked);
            state.ptr = data;
        }
    }

    pub fn clearIntlSegmenterData(self: *Object) void {
        const cold = self.coldState() orelse return;
        if (cold.hasRare(.intl_segmenter)) cold.rare.intl_segmenter.ptr = null;
    }

    pub inline fn intlPluralRulesData(self: *const Object) ?*IntlPluralRulesData {
        const cold = self.coldState() orelse return null;
        if (!cold.hasRare(.intl_plural_rules)) return null;
        return cold.rare.intl_plural_rules.ptr;
    }
    pub fn setIntlPluralRulesData(self: *Object, fallback: std.mem.Allocator, data: *IntlPluralRulesData) std.mem.Allocator.Error!void {
        const state = try self.ensureRare(fallback, .intl_plural_rules, .{ .ptr = data });
        if (state.ptr != data) {
            const backing_locked = self.lockBacking();
            defer self.unlockBacking(backing_locked);
            state.ptr = data;
        }
    }
    pub fn clearIntlPluralRulesData(self: *Object) void {
        const cold = self.coldState() orelse return;
        if (cold.hasRare(.intl_plural_rules)) cold.rare.intl_plural_rules.ptr = null;
    }

    pub inline fn intlDurationFormatData(self: *const Object) ?*IntlDurationFormatData {
        const cold = self.coldState() orelse return null;
        if (!cold.hasRare(.intl_duration_format)) return null;
        return cold.rare.intl_duration_format.ptr;
    }

    pub fn setIntlDurationFormatData(self: *Object, fallback: std.mem.Allocator, data: *IntlDurationFormatData) std.mem.Allocator.Error!void {
        const state = try self.ensureRare(fallback, .intl_duration_format, .{ .ptr = data });
        if (state.ptr != data) {
            const backing_locked = self.lockBacking();
            defer self.unlockBacking(backing_locked);
            state.ptr = data;
        }
    }

    pub fn clearIntlDurationFormatData(self: *Object) void {
        const cold = self.coldState() orelse return;
        if (cold.hasRare(.intl_duration_format)) cold.rare.intl_duration_format.ptr = null;
    }

    pub fn setTemporalData(self: *Object, fallback: std.mem.Allocator, data: *TemporalData) std.mem.Allocator.Error!void {
        // Fresh Temporal wrappers own no native/host payload. Keep their one
        // typed edge in the hot word instead of allocating ObjectColdState only
        // to store another pointer to the same record.
        if (self.private_data_tag == .none and self.private_data == null) {
            self.private_data = @ptrCast(data);
            @atomicStore(ObjectPrivateDataTag, &self.private_data_tag, .temporal, .release);
            return;
        }
        const state = try self.ensureRare(fallback, .temporal, .{ .ptr = data });
        if (state.ptr != data) {
            const backing_locked = self.lockBacking();
            defer self.unlockBacking(backing_locked);
            state.ptr = data;
        }
    }

    pub fn clearTemporalData(self: *Object) void {
        if (self.private_data_tag == .temporal) {
            @atomicStore(ObjectPrivateDataTag, &self.private_data_tag, .none, .release);
            self.private_data = null;
            return;
        }
        const cold = self.coldState() orelse return;
        if (cold.hasRare(.temporal)) cold.rare.temporal.ptr = null;
    }

    /// Preserve the immutable Temporal edge before `private_data` is
    /// transferred to a C-API host. Ordinary JavaScript never allocates this
    /// fallback sidecar.
    pub fn spillTemporalData(self: *Object, fallback: std.mem.Allocator) std.mem.Allocator.Error!void {
        if (self.private_data_tag != .temporal) return;
        const data: *TemporalData = @ptrCast(@alignCast(self.private_data orelse return));
        const state = try self.ensureRare(fallback, .temporal, .{ .ptr = data });
        if (state.ptr != data) {
            const backing_locked = self.lockBacking();
            defer self.unlockBacking(backing_locked);
            state.ptr = data;
        }
        // Release-store `.none` BEFORE clearing `private_data` so a concurrent
        // reader/marker cannot observe `.temporal` paired with a null pointer.
        @atomicStore(ObjectPrivateDataTag, &self.private_data_tag, .none, .release);
        self.private_data = null;
    }

    pub inline fn promiseData(self: *const Object) ?*anyopaque {
        if (@atomicLoad(ObjectPrivateDataTag, &self.private_data_tag, .acquire) == .promise) return self.private_data;
        const cold = self.coldState() orelse return null;
        if (!cold.hasRare(.promise)) return null;
        return cold.rare.promise.ptr;
    }

    pub fn setPromiseData(self: *Object, fallback: std.mem.Allocator, data: *anyopaque) std.mem.Allocator.Error!void {
        // A Promise wrapper is created unpublished with no native/host payload.
        // Reuse that hot word instead of allocating ObjectStorageState plus the
        // full exotic sidecar for one pointer on every Promise allocation.
        if (self.private_data_tag == .none and self.private_data == null) {
            gc_runtime.barrierFrom(@ptrCast(self), data);
            self.private_data = data;
            @atomicStore(ObjectPrivateDataTag, &self.private_data_tag, .promise, .release);
            return;
        }
        _ = try self.ensureCold(fallback);
        gc_runtime.barrierFrom(@ptrCast(self), data);
        const state = self.ensureRare(fallback, .promise, .{ .ptr = data }) catch unreachable;
        if (state.ptr != data) {
            const backing_locked = self.lockBacking();
            defer self.unlockBacking(backing_locked);
            state.ptr = data;
        }
    }

    /// Preserve the intrinsic Promise edge before `private_data` is transferred
    /// to a C-API host. Ordinary JavaScript never pays for this cold allocation.
    pub fn spillPromiseData(self: *Object, fallback: std.mem.Allocator) std.mem.Allocator.Error!void {
        if (self.private_data_tag != .promise) return;
        const data = self.private_data orelse return;
        _ = try self.ensureCold(fallback);
        gc_runtime.barrierFrom(@ptrCast(self), data);
        const state = self.ensureRare(fallback, .promise, .{ .ptr = data }) catch unreachable;
        if (state.ptr != data) {
            const backing_locked = self.lockBacking();
            defer self.unlockBacking(backing_locked);
            state.ptr = data;
        }
        // Release-store `.none` BEFORE clearing `private_data` so a concurrent
        // marker never sees `.promise` + `null` and skips the cold fallback.
        @atomicStore(ObjectPrivateDataTag, &self.private_data_tag, .none, .release);
        self.private_data = null;
    }

    pub inline fn ctorRef(self: *const Object) ?*Object {
        const cold = self.coldState() orelse return null;
        if (!cold.hasRare(.constructor)) return null;
        return cold.rare.constructor.ptr;
    }

    pub fn setCtorRef(self: *Object, fallback: std.mem.Allocator, ctor: *Object) std.mem.Allocator.Error!void {
        _ = try self.ensureCold(fallback);
        gcBarrier(self, Value.obj(ctor));
        const state = self.ensureRare(fallback, .constructor, .{ .ptr = ctor }) catch unreachable;
        if (state.ptr != ctor) {
            const backing_locked = self.lockBacking();
            defer self.unlockBacking(backing_locked);
            state.ptr = ctor;
        }
    }

    pub inline fn holesMap(self: *const Object) ?*SparseArrayHoleState {
        const cold = self.coldState() orelse return null;
        if (!cold.hasRare(.sparse_array)) return null;
        return cold.rare.sparse_array.holes;
    }

    fn sparseArrayState(self: *Object, fallback: std.mem.Allocator) std.mem.Allocator.Error!*@FieldType(ObjectRareState, "sparse_array") {
        return self.ensureRare(fallback, .sparse_array, .{});
    }

    fn deriveSparseArrayHashContext(self: *const Object) std.mem.Allocator.Error!SparseArrayIndexHashContext {
        // The shape pointer is release-published and every Shape is immutable.
        // Hole mutation holds elements_lock, not property_lock, so use an
        // atomic snapshot rather than introducing the reverse lock order.
        if (@atomicLoad(?*Shape, &self.shape, .acquire)) |shape|
            return .{ .seed = try shape.deriveSecureHashSeed() };
        var bytes: [@sizeOf(u64)]u8 = undefined;
        agent.engineIo().randomSecure(&bytes) catch return error.OutOfMemory;
        return .{ .seed = std.mem.readInt(u64, &bytes, .little) };
    }

    pub fn clearHolesMap(self: *Object) void {
        const cold = self.coldState() orelse return;
        if (cold.hasRare(.sparse_array)) cold.rare.sparse_array.holes = null;
    }

    pub inline fn jsFunction(self: *const Object) ?*anyopaque {
        const cold = self.coldState() orelse return null;
        if (!cold.hasRare(.js_function)) return null;
        return cold.rare.js_function.ptr;
    }

    pub fn setJsFunction(self: *Object, fallback: std.mem.Allocator, function: *anyopaque) std.mem.Allocator.Error!void {
        // `Function` lives inline inside the same `ClosureCell` as `self`, so
        // linking `self` to `function` does not create a cross-cell GC edge.
        _ = try self.ensureCold(fallback);
        const state = self.ensureRare(fallback, .js_function, .{ .ptr = function }) catch unreachable;
        if (state.ptr != function) {
            const backing_locked = self.lockBacking();
            defer self.unlockBacking(backing_locked);
            state.ptr = function;
        }
    }

    pub const PrivateElement = union(enum) {
        field: Value,
        method: Value,
        accessor: Accessor,
    };

    pub inline fn privateBrands(self: *const Object) ?*ObjectNameMapUnmanaged(void) {
        const cold = self.coldState() orelse return null;
        return cold.private_brands;
    }

    pub fn clearPrivateBrands(self: *Object) void {
        if (self.coldState()) |cold| cold.private_brands = null;
    }

    pub inline fn privateElements(self: *const Object) ?*ObjectNameMapUnmanaged(PrivateElement) {
        const cold = self.coldState() orelse return null;
        return cold.private_elements;
    }

    pub fn clearPrivateElements(self: *Object) void {
        if (self.coldState()) |cold| cold.private_elements = null;
    }

    pub fn setErrorName(self: *Object, fallback: std.mem.Allocator, name: []const u8) std.mem.Allocator.Error!void {
        const state = try self.ensureRare(fallback, .error_state, .{});
        const backing = self.backingFor(fallback, "cold");
        const defer_free = element_locks_enabled.load(.acquire);
        var retired_node: ?*RetiredErrorName = if (defer_free) try backing.create(RetiredErrorName) else null;
        errdefer if (retired_node) |unused| backing.destroy(unused);
        var retired_box: ?*ErrorRetired = if (defer_free) try backing.create(ErrorRetired) else null;
        var prev_name: []const u8 = "";
        var prev_owned = false;
        {
            const backing_locked = self.lockBacking();
            defer self.unlockBacking(backing_locked);
            prev_name = state.name;
            prev_owned = state.name_owned;
            if (defer_free and prev_owned and prev_name.len != 0) {
                const box = state.retired orelse blk: {
                    const fresh = retired_box.?;
                    retired_box = null;
                    fresh.* = .{};
                    state.retired = fresh;
                    break :blk fresh;
                };
                const node = retired_node.?;
                retired_node = null;
                node.* = .{ .bytes = prev_name, .next = box.names };
                box.names = node;
                prev_owned = false;
            }
            state.name = name;
            state.name_owned = false;
        }
        if (retired_box) |unused| backing.destroy(unused);
        if (retired_node) |unused| backing.destroy(unused);
        if (prev_owned and prev_name.len != 0) backing.free(prev_name);
    }

    pub fn setErrorNameOwned(self: *Object, fallback: std.mem.Allocator, name: []const u8) std.mem.Allocator.Error!void {
        const state = try self.ensureRare(fallback, .error_state, .{});
        const backing = self.backingFor(fallback, "cold");
        const owned = self.backingAllocatorIfActive() != null;
        const copy = if (name.len == 0) "" else try backing.dupe(u8, name);
        errdefer if (owned and copy.len != 0) backing.free(copy);
        const defer_free = element_locks_enabled.load(.acquire);
        var retired_node: ?*RetiredErrorName = if (defer_free) try backing.create(RetiredErrorName) else null;
        errdefer if (retired_node) |unused| backing.destroy(unused);
        var retired_box: ?*ErrorRetired = if (defer_free) try backing.create(ErrorRetired) else null;
        var prev_name: []const u8 = "";
        var prev_owned = false;
        {
            const backing_locked = self.lockBacking();
            defer self.unlockBacking(backing_locked);
            prev_name = state.name;
            prev_owned = state.name_owned;
            if (defer_free and prev_owned and prev_name.len != 0) {
                const box = state.retired orelse blk: {
                    const fresh = retired_box.?;
                    retired_box = null;
                    fresh.* = .{};
                    state.retired = fresh;
                    break :blk fresh;
                };
                const node = retired_node.?;
                retired_node = null;
                node.* = .{ .bytes = prev_name, .next = box.names };
                box.names = node;
                prev_owned = false;
            }
            state.name = copy;
            state.name_owned = owned and copy.len != 0;
        }
        if (retired_box) |unused| backing.destroy(unused);
        if (retired_node) |unused| backing.destroy(unused);
        if (prev_owned and prev_name.len != 0) backing.free(prev_name);
    }

    pub fn setErrorCtor(self: *Object, fallback: std.mem.Allocator, name: []const u8) std.mem.Allocator.Error!void {
        const state = try self.ensureRare(fallback, .error_state, .{});
        const backing_locked = self.lockBacking();
        defer self.unlockBacking(backing_locked);
        state.ctor = .init(name);
    }

    /// Record an error object's structured stack. The frames and their frame
    /// strings are copied into the object's own backing, which the collector
    /// releases with the object; the caller keeps ownership of `frames` and any
    /// source/function slices they point to (#1135, #1143).
    pub fn setErrorStackFrames(self: *Object, fallback: std.mem.Allocator, frames: []const ErrorStackFrame) std.mem.Allocator.Error!void {
        const state = try self.ensureRare(fallback, .error_state, .{});
        const backing = self.backingFor(fallback, "cold");
        const defer_free = element_locks_enabled.load(.acquire);
        if (frames.len == 0) {
            var retired_box: ?*ErrorRetired = if (defer_free) try backing.create(ErrorRetired) else null;
            var previous: ?*ErrorStack = null;
            var previous_owned = false;
            {
                const backing_locked = self.lockBacking();
                defer self.unlockBacking(backing_locked);
                previous = state.stack;
                previous_owned = state.stack_owned;
                if (defer_free and previous_owned) if (previous) |old| {
                    const box = state.retired orelse blk: {
                        const fresh = retired_box.?;
                        retired_box = null;
                        fresh.* = .{};
                        state.retired = fresh;
                        break :blk fresh;
                    };
                    old.retired_next = box.stacks;
                    box.stacks = old;
                    previous_owned = false;
                };
                state.stack = null;
                state.stack_owned = false;
            }
            if (retired_box) |unused| backing.destroy(unused);
            if (previous_owned) if (previous) |old| {
                if (old.text_storage.len != 0) backing.free(old.text_storage);
                if (old.frames.len != 0) backing.free(old.frames);
                backing.destroy(old);
            };
            return;
        }
        const owned = self.backingAllocatorIfActive() != null;
        const stack = try backing.create(ErrorStack);
        errdefer if (owned) backing.destroy(stack);
        const copied_frames: []ErrorStackFrame = try backing.dupe(ErrorStackFrame, frames);
        errdefer if (owned) backing.free(copied_frames);
        var total_text: usize = 0;
        for (frames) |frame| {
            total_text += frame.function_name.len + frame.source_url.len;
        }
        const text_storage: []u8 = if (total_text == 0) &.{} else try backing.alloc(u8, total_text);
        errdefer if (owned and text_storage.len != 0) backing.free(text_storage);
        var retired_box: ?*ErrorRetired = if (defer_free) try backing.create(ErrorRetired) else null;
        var cursor: usize = 0;
        for (copied_frames) |*frame| {
            if (frame.function_name.len != 0) {
                const dst = text_storage[cursor .. cursor + frame.function_name.len];
                @memcpy(dst, frame.function_name);
                frame.function_name = dst;
                cursor += frame.function_name.len;
            }
            if (frame.source_url.len != 0) {
                const dst = text_storage[cursor .. cursor + frame.source_url.len];
                @memcpy(dst, frame.source_url);
                frame.source_url = dst;
                cursor += frame.source_url.len;
            }
        }
        stack.* = .{ .frames = copied_frames, .text_storage = text_storage };
        var previous: ?*ErrorStack = null;
        var previous_owned = false;
        {
            const backing_locked = self.lockBacking();
            defer self.unlockBacking(backing_locked);
            previous = state.stack;
            previous_owned = state.stack_owned;
            if (defer_free and previous_owned) if (previous) |old| {
                const box = state.retired orelse blk: {
                    const fresh = retired_box.?;
                    retired_box = null;
                    fresh.* = .{};
                    state.retired = fresh;
                    break :blk fresh;
                };
                old.retired_next = box.stacks;
                box.stacks = old;
                previous_owned = false;
            };
            state.stack = stack;
            state.stack_owned = owned;
        }
        if (retired_box) |unused| backing.destroy(unused);
        if (previous_owned) if (previous) |old| {
            if (old.text_storage.len != 0) backing.free(old.text_storage);
            if (old.frames.len != 0) backing.free(old.frames);
            backing.destroy(old);
        };
    }

    pub inline fn regexSource(self: *const Object) []const u8 {
        const cold = self.coldState() orelse return "";
        if (!cold.hasRare(.regex)) return "";
        return cold.rare.regex.source;
    }

    pub inline fn regexFlags(self: *const Object) []const u8 {
        const cold = self.coldState() orelse return "";
        if (!cold.hasRare(.regex)) return "";
        return cold.rare.regex.flags;
    }

    pub fn ensureRegexState(self: *Object, fallback: std.mem.Allocator) std.mem.Allocator.Error!*ObjectRegexState {
        return self.ensureRare(fallback, .regex, .{});
    }

    pub fn regexBackingAllocator(self: *Object, fallback: std.mem.Allocator) std.mem.Allocator {
        return self.backingFor(fallback, "cold");
    }

    pub inline fn finalizationCallback(self: *const Object) Value {
        return if (self.coldState()) |cold| cold.finalization_callback else Value.undef();
    }

    /// Whether new own properties may be added (see `extensible_flag`).
    pub inline fn isExtensible(self: *const Object) bool {
        return @constCast(self).extensible_flag.load(.monotonic);
    }
    /// Set by `Object.preventExtensions`/`seal`/`freeze`.
    pub inline fn setExtensible(self: *Object, v: bool) void {
        self.extensible_flag.store(v, .monotonic);
    }

    pub fn slotsAllocator(self: *Object, fallback: std.mem.Allocator) std.mem.Allocator {
        return self.backingFor(fallback, "slots");
    }

    pub fn initInlineSlots(self: *Object) void {
        if (self.storageState()) |storage| storage.slots.store(null, .monotonic);
    }

    pub inline fn slotsState(self: *const Object) ?*ObjectSlotsState {
        const storage = self.storageState() orelse return null;
        return storage.slots.load(.acquire);
    }

    /// Representation boundary for named-property values. Callers retain their
    /// existing `property_lock` discipline; keeping the slice behind this
    /// helper lets external slot metadata move out of the common Object cell.
    pub inline fn slotsItems(self: *const Object) []Value {
        if (self.slotsState()) |state| return state.list.items;
        const len: usize = if (self.shape) |shape| @intCast(shape.count) else 0;
        std.debug.assert(len <= inline_slot_capacity);
        return @constCast(self).inline_slots[0..len];
    }

    /// Validate an immutable root-to-final shape chain once before a hot
    /// allocation site publishes it repeatedly. The prepared descriptor is
    /// valid for the lifetime of the owning Context because Shapes never
    /// mutate their parent/name/slot metadata after publication.
    pub fn prepareInlineLiteralShape(
        root: *Shape,
        final_shape: *Shape,
        slot_count: usize,
    ) ?PreparedInlineLiteralShape {
        if (slot_count == 0 or slot_count > inline_slot_capacity)
            return null;

        var chain: [inline_slot_capacity]*Shape = undefined;
        var cursor: ?*Shape = final_shape;
        var remaining = slot_count;
        while (remaining > 0) {
            const child = cursor orelse return null;
            const name = child.name orelse return null;
            const index = remaining - 1;
            if (child.deleted or child.slot != index or child.count != remaining or child.live_count != remaining or canonicalIndex(name) != null)
                return null;
            chain[index] = child;
            cursor = child.parent;
            remaining = index;
        }
        if (cursor != root) return null;
        for (chain[0..slot_count], 0..) |child, left| {
            const name = child.name.?;
            for (chain[left + 1 .. slot_count]) |other|
                if (std.mem.eql(u8, name, other.name.?)) return null;
        }
        return .{ .final_shape = final_shape, .slot_count = @intCast(slot_count) };
    }

    /// Initialize an exclusively-owned fresh object using a descriptor prepared
    /// by `prepareInlineLiteralShape`, without replaying generic property
    /// transitions or re-walking immutable shape metadata. Values stay in the
    /// cell's inline storage and retain owner-aware insertion barriers.
    pub inline fn initializePreparedInlineLiteralShape(
        self: *Object,
        prepared: PreparedInlineLiteralShape,
        values: []const Value,
    ) bool {
        if (values.len != prepared.slot_count or
            self.shape != null or self.slotsItems().len != 0 or !self.slotsAreInline() or
            self.backingFlagsSnapshot().slots or self.accessorsMap() != null or
            self.keyOrder() != null or self.attrsMap() != null or !self.isExtensible())
            return false;

        for (values, 0..) |value_, index| {
            gcBarrier(self, value_);
            self.inline_slots[index] = value_;
        }
        self.publishShapeUnlocked(prepared.final_shape);
        return true;
    }

    fn slotsAreInline(self: *const Object) bool {
        return self.slotsState() == null;
    }

    fn appendSlot(self: *Object, fallback: std.mem.Allocator, value_: Value) std.mem.Allocator.Error!void {
        if (self.slotsState()) |state| {
            try state.list.append(self.slotsAllocator(fallback), value_);
            return;
        }

        const old_slots = self.slotsItems();
        if (old_slots.len < inline_slot_capacity) {
            self.inline_slots[old_slots.len] = value_;
            return;
        }

        const backing_locked = self.lockBacking();
        defer self.unlockBacking(backing_locked);
        const storage = try self.ensureStorageLocked(fallback);
        const backing = self.backingForTrackedLocked(fallback, "slots");
        const state = backing.allocator.create(ObjectSlotsState) catch |err| {
            if (backing.activated) self.deactivateBackingLocked("slots");
            self.rollbackStorageLocked(storage);
            return err;
        };
        const values = backing.allocator.alloc(Value, inline_slot_capacity * 2) catch |err| {
            backing.allocator.destroy(state);
            if (backing.activated) self.deactivateBackingLocked("slots");
            self.rollbackStorageLocked(storage);
            return err;
        };
        @memcpy(values[0..old_slots.len], old_slots);
        // `initBuffer`, not a literal: 0.17.0-dev.1963 added a field to the
        // list, and a literal that names the old fields no longer compiles.
        state.* = .{ .list = .initBuffer(values) };
        state.list.items.len = old_slots.len;
        state.list.appendAssumeCapacity(value_);
        storage.state.slots.store(state, .release);
    }

    pub fn elementsAllocator(self: *Object, fallback: std.mem.Allocator) std.mem.Allocator {
        return self.backingFor(fallback, "elements");
    }

    pub inline fn elementsState(self: *const Object) ?*ObjectElementsState {
        const storage = self.storageState() orelse return null;
        return storage.elements.load(.acquire);
    }

    pub fn ensureElementsList(self: *Object, fallback: std.mem.Allocator) std.mem.Allocator.Error!*std.ArrayListUnmanaged(Value) {
        const backing_locked = self.lockBacking();
        defer self.unlockBacking(backing_locked);
        const storage = try self.ensureStorageLocked(fallback);
        if (storage.state.elements.load(.acquire)) |state| return &state.list;
        const backing = self.backingForTrackedLocked(fallback, "elements_state");
        const state = backing.allocator.create(ObjectElementsState) catch |err| {
            if (backing.activated) self.deactivateBackingLocked("elements_state");
            self.rollbackStorageLocked(storage);
            return err;
        };
        state.* = .{};
        storage.state.elements.store(state, .release);
        return &state.list;
    }

    pub fn accessorsAllocator(self: *Object, fallback: std.mem.Allocator) std.mem.Allocator.Error!std.mem.Allocator {
        return self.ensureBackingFor(fallback, "accessors");
    }

    pub fn keyOrderAllocator(self: *Object, fallback: std.mem.Allocator) std.mem.Allocator.Error!std.mem.Allocator {
        return self.ensureBackingFor(fallback, "key_order");
    }

    pub fn attrsAllocator(self: *Object, fallback: std.mem.Allocator) std.mem.Allocator.Error!std.mem.Allocator {
        return self.ensureBackingFor(fallback, "attrs");
    }

    pub fn holesAllocator(self: *Object, fallback: std.mem.Allocator) std.mem.Allocator.Error!std.mem.Allocator {
        return self.ensureBackingFor(fallback, "holes");
    }

    pub fn weakEntriesAllocator(self: *Object, fallback: std.mem.Allocator) std.mem.Allocator.Error!std.mem.Allocator {
        return self.ensureBackingFor(fallback, "weak_entries");
    }

    pub fn finalizationRecordsAllocator(self: *Object, fallback: std.mem.Allocator) std.mem.Allocator.Error!std.mem.Allocator {
        return self.ensureBackingFor(fallback, "finalization_records");
    }

    pub fn typedArrayAllocator(self: *Object, fallback: std.mem.Allocator) std.mem.Allocator.Error!std.mem.Allocator {
        return self.ensureBackingFor(fallback, "typed_array");
    }

    pub fn destroyUninstalledTypedArray(self: *Object, fallback: std.mem.Allocator, ta: *TypedArrayData) void {
        const a = self.backingAllocatorIfActive() orelse fallback;
        a.destroy(ta);
        self.deactivateBacking("typed_array");
    }

    pub fn dataViewAllocator(self: *Object, fallback: std.mem.Allocator) std.mem.Allocator.Error!std.mem.Allocator {
        return self.ensureBackingFor(fallback, "data_view");
    }

    pub fn temporalAllocator(self: *Object, fallback: std.mem.Allocator) std.mem.Allocator.Error!std.mem.Allocator {
        return self.ensureBackingFor(fallback, "temporal");
    }

    pub fn intlNumberFormatAllocator(self: *Object, fallback: std.mem.Allocator) std.mem.Allocator.Error!std.mem.Allocator {
        return self.ensureBackingFor(fallback, "intl_number_format");
    }

    pub fn intlLocaleAllocator(self: *Object, fallback: std.mem.Allocator) std.mem.Allocator.Error!std.mem.Allocator {
        return self.ensureBackingFor(fallback, "intl_locale");
    }

    pub fn destroyUninstalledIntlLocale(self: *Object, fallback: std.mem.Allocator, data: *IntlLocaleData) void {
        const a = self.backingAllocatorIfActive() orelse fallback;
        a.destroy(data);
        self.deactivateBacking("intl_locale");
    }

    pub fn destroyUninstalledIntlNumberFormat(self: *Object, fallback: std.mem.Allocator, data: *IntlNumberFormatData) void {
        const a = self.backingAllocatorIfActive() orelse fallback;
        data.deinit(a);
        a.destroy(data);
        self.deactivateBacking("intl_number_format");
    }

    pub fn intlDateTimeFormatAllocator(self: *Object, fallback: std.mem.Allocator) std.mem.Allocator.Error!std.mem.Allocator {
        return self.ensureBackingFor(fallback, "intl_date_time_format");
    }

    pub fn destroyUninstalledIntlDateTimeFormat(self: *Object, fallback: std.mem.Allocator, data: *IntlDateTimeFormatData) void {
        const a = self.backingAllocatorIfActive() orelse fallback;
        data.deinit(a);
        a.destroy(data);
        self.deactivateBacking("intl_date_time_format");
    }

    pub fn intlCollatorAllocator(self: *Object, fallback: std.mem.Allocator) std.mem.Allocator.Error!std.mem.Allocator {
        return self.ensureBackingFor(fallback, "intl_collator");
    }

    pub fn destroyUninstalledIntlCollator(self: *Object, fallback: std.mem.Allocator, data: *IntlCollatorData) void {
        const a = self.backingAllocatorIfActive() orelse fallback;
        data.deinit(a);
        a.destroy(data);
        self.deactivateBacking("intl_collator");
    }

    pub fn intlDisplayNamesAllocator(self: *Object, fallback: std.mem.Allocator) std.mem.Allocator.Error!std.mem.Allocator {
        return self.ensureBackingFor(fallback, "intl_display_names");
    }

    pub fn destroyUninstalledIntlDisplayNames(self: *Object, fallback: std.mem.Allocator, data: *IntlDisplayNamesData) void {
        const a = self.backingAllocatorIfActive() orelse fallback;
        data.deinit(a);
        a.destroy(data);
        self.deactivateBacking("intl_display_names");
    }

    pub fn intlRelativeTimeFormatAllocator(self: *Object, fallback: std.mem.Allocator) std.mem.Allocator.Error!std.mem.Allocator {
        return self.ensureBackingFor(fallback, "intl_relative_time_format");
    }

    pub fn destroyUninstalledIntlRelativeTimeFormat(self: *Object, fallback: std.mem.Allocator, data: *IntlRelativeTimeFormatData) void {
        const a = self.backingAllocatorIfActive() orelse fallback;
        data.deinit(a);
        a.destroy(data);
        self.deactivateBacking("intl_relative_time_format");
    }

    pub fn intlListFormatAllocator(self: *Object, fallback: std.mem.Allocator) std.mem.Allocator.Error!std.mem.Allocator {
        return self.ensureBackingFor(fallback, "intl_list_format");
    }

    pub fn destroyUninstalledIntlListFormat(self: *Object, fallback: std.mem.Allocator, data: *IntlListFormatData) void {
        const a = self.backingAllocatorIfActive() orelse fallback;
        data.deinit(a);
        a.destroy(data);
        self.deactivateBacking("intl_list_format");
    }

    pub fn intlSegmenterAllocator(self: *Object, fallback: std.mem.Allocator) std.mem.Allocator.Error!std.mem.Allocator {
        return self.ensureBackingFor(fallback, "intl_segmenter");
    }

    pub fn destroyUninstalledIntlSegmenter(self: *Object, fallback: std.mem.Allocator, data: *IntlSegmenterData) void {
        const a = self.backingAllocatorIfActive() orelse fallback;
        data.deinit(a);
        a.destroy(data);
        self.deactivateBacking("intl_segmenter");
    }

    pub fn intlPluralRulesAllocator(self: *Object, fallback: std.mem.Allocator) std.mem.Allocator.Error!std.mem.Allocator {
        return self.ensureBackingFor(fallback, "intl_plural_rules");
    }
    pub fn destroyUninstalledIntlPluralRules(self: *Object, fallback: std.mem.Allocator, data: *IntlPluralRulesData) void {
        const a = self.backingAllocatorIfActive() orelse fallback;
        data.deinit(a);
        a.destroy(data);
        self.deactivateBacking("intl_plural_rules");
    }

    pub fn intlDurationFormatAllocator(self: *Object, fallback: std.mem.Allocator) std.mem.Allocator.Error!std.mem.Allocator {
        return self.ensureBackingFor(fallback, "intl_duration_format");
    }

    pub fn destroyUninstalledIntlDurationFormat(self: *Object, fallback: std.mem.Allocator, data: *IntlDurationFormatData) void {
        const a = self.backingAllocatorIfActive() orelse fallback;
        data.deinit(a);
        a.destroy(data);
        self.deactivateBacking("intl_duration_format");
    }

    pub fn destroyUninstalledTemporal(self: *Object, fallback: std.mem.Allocator, data: *TemporalData) void {
        const a = self.backingAllocatorIfActive() orelse fallback;
        a.destroy(data);
        self.deactivateBacking("temporal");
    }

    pub fn argMapNamesAllocator(self: *Object, fallback: std.mem.Allocator) std.mem.Allocator.Error!std.mem.Allocator {
        return self.ensureBackingFor(fallback, "arg_map_names");
    }

    pub fn argMapValuesAllocator(self: *Object, fallback: std.mem.Allocator) std.mem.Allocator.Error!std.mem.Allocator {
        return self.ensureBackingFor(fallback, "arg_map_values");
    }

    pub fn argMapSeveredAllocator(self: *Object, fallback: std.mem.Allocator) std.mem.Allocator.Error!std.mem.Allocator {
        return self.ensureBackingFor(fallback, "arg_map_severed");
    }

    /// Enable-only process gate for read snapshots of published named data.
    /// Context construction raises it before concurrent GC or parallel JS can
    /// observe any object. Single-owner realms can otherwise read their own
    /// immutable Shape plus mutable slots without paying a mutex round trip.
    pub var property_snapshot_locks_enabled: std.atomic.Value(bool) = .init(false);

    fn lockPropertySnapshot(self: *const Object) bool {
        if (!property_snapshot_locks_enabled.load(.acquire)) return false;
        @constCast(self).lockPropertiesFor(.named_snapshot);
        return true;
    }

    fn unlockPropertySnapshot(self: *const Object, held: bool) void {
        if (held) @constCast(self).unlockProperties();
    }

    // The lock helpers mutate the object, so they take `*Object`. With a
    // `*const Object` the compiler may assume no write happens through the
    // pointer and hand the helper a read-only copy: a stack `Object{}` that is
    // only ever read became the constant default-initializer template, and the
    // lock's compare-and-swap faulted on that read-only page (Bus error).
    pub fn lockProperties(self: *Object) void {
        self.lockPropertiesFor(.other);
    }

    pub fn lockPropertiesFor(self: *Object, reason: object_profile.PropertyLockReason) void {
        var spins: usize = 0;
        const mutex = &self.property_lock;
        while (!mutex.tryLock()) : (spins += 1) {
            if ((spins & 0x3f) == 0x3f) {
                std.Thread.yield() catch {};
            } else {
                std.atomic.spinLoopHint();
            }
        }
        object_profile.recordPropertyLockAcquire(spins, reason);
        gc_runtime.enterTraceSensitiveLock();
    }

    pub fn unlockProperties(self: *Object) void {
        gc_runtime.leaveTraceSensitiveLock();
        self.property_lock.unlock();
    }

    pub fn lockIndexedProperty(self: *Object) void {
        var spins: usize = 0;
        const mutex = &self.indexed_property_lock;
        while (!mutex.tryLock()) : (spins += 1) {
            if ((spins & 0x3f) == 0x3f) {
                std.Thread.yield() catch {};
            } else {
                std.atomic.spinLoopHint();
            }
        }
        gc_runtime.enterTraceSensitiveLock();
    }

    pub fn unlockIndexedProperty(self: *Object) void {
        gc_runtime.leaveTraceSensitiveLock();
        self.indexed_property_lock.unlock();
    }

    /// [[Prototype]], read/written atomically: `setPrototypeOf` (and internal
    /// reparenting) writes `proto` on a shared object while peers walk its
    /// prototype chain (no-GIL). Acquire/release also publishes the accompanying
    /// explicit-null discriminator without requiring readers to lock the graph.
    /// Object-creation struct-inits write the raw field directly (the object
    /// isn't published yet → no race).
    pub inline fn protoAtomic(self: *const Object) ?*Object {
        return @atomicLoad(?*Object, &@constCast(self).proto, .acquire);
    }
    pub inline fn setProtoAtomic(self: *Object, p: ?*Object) void {
        gc_runtime.barrierFrom(@ptrCast(self), if (p) |proto| @ptrCast(proto) else null);
        @atomicStore(?*Object, &self.proto, p, .release);
    }

    pub inline fn protoExplicitNull(self: *const Object) bool {
        return @atomicLoad(bool, &@constCast(self).proto_explicit_null, .monotonic);
    }

    pub inline fn setProtoExplicitNull(self: *Object, value_: bool) void {
        @atomicStore(bool, &self.proto_explicit_null, value_, .monotonic);
    }

    pub inline fn setPrototypeStateAtomic(self: *Object, p: ?*Object) void {
        // Publish the explicit-null discriminator before the release-store of a
        // null link. A reader that acquires that null therefore cannot revive
        // the implicit Function.prototype fallback. For a non-null link the
        // pointer itself determines the result, so clear the discriminator only
        // after publishing the link.
        if (p == null) self.setProtoExplicitNull(true);
        self.setProtoAtomic(p);
        if (p != null) self.setProtoExplicitNull(false);
    }

    /// Gate for the per-object `elements_lock`, enabled by the
    /// parallel/concurrent synchronization protocol (mutators in parallel or a
    /// concurrent marker). The single-threaded and `.gil = true` engines leave
    /// `lockElements`/`unlockElements` as a single relaxed-ish load and return —
    /// the hot dense-element read/write paths stay lock-free and full-speed. The
    /// acquisition token must be passed to `unlockElements`: the process-wide
    /// gate is enable-only and may change while a new threaded Context starts.
    pub var element_locks_enabled: std.atomic.Value(bool) = .init(false);

    pub fn lockElements(self: *Object) bool {
        if (!element_locks_enabled.load(.acquire)) return false;
        var spins: usize = 0;
        const mutex = &self.elements_lock;
        while (!mutex.tryLock()) : (spins += 1) {
            if ((spins & 0x3f) == 0x3f) {
                std.Thread.yield() catch {};
            } else {
                std.atomic.spinLoopHint();
            }
        }
        object_profile.recordElementLockAcquire(spins);
        gc_runtime.enterTraceSensitiveLock();
        if (self.is_weak or self.behavior.is_finalization_registry)
            gc_runtime.enterAllocationRecoveryBlocked();
        return true;
    }

    pub fn unlockElements(self: *Object, held: bool) void {
        if (!held) return;
        if (self.is_weak or self.behavior.is_finalization_registry)
            gc_runtime.leaveAllocationRecoveryBlocked();
        gc_runtime.leaveTraceSensitiveLock();
        self.elements_lock.unlock();
    }

    /// `Date`'s [[DateValue]] slot, read/written atomically: a shared Date can be
    /// `setTime`'d on one thread while another reads it (no-GIL). A single f64 is
    /// one word, so `.monotonic` is a plain load/store (no perf cost) and just
    /// tells ThreadSanitizer the access is synchronized.
    pub fn dateMs(self: *const Object) f64 {
        const cold = self.coldState() orelse return 0;
        if (!cold.hasRare(.date)) return 0;
        // A zero-effect RMW forces atomic TSan instrumentation on every Zig
        // revision while preserving every IEEE-754 payload bit exactly.
        return @bitCast(@constCast(&cold.date_ms_bits).fetchOr(0, .monotonic));
    }
    pub fn initDateMs(self: *Object, fallback: std.mem.Allocator, v: f64) std.mem.Allocator.Error!void {
        const cold = try self.ensureCold(fallback);
        cold.date_ms_bits.store(@bitCast(v), .monotonic);
        // `ensureRare` release-publishes the Date tag after the initial bits.
        _ = try self.ensureRare(fallback, .date, .{});
    }
    pub fn setDateMs(self: *Object, v: f64) void {
        self.coldState().?.date_ms_bits.store(@bitCast(v), .monotonic);
    }

    /// Central slice view for indexed/internal element storage. Callers retain
    /// their existing element-lock discipline; keeping the representation
    /// behind this helper lets the common Object move the list into lazy side
    /// state without exposing that layout throughout the engine.
    pub inline fn elementsItems(self: *const Object) []Value {
        const state = self.elementsState() orelse return &.{};
        return state.list.items;
    }

    pub fn elementsLen(self: *const Object) usize {
        const elements_locked_1 = @constCast(self).lockElements();
        defer @constCast(self).unlockElements(elements_locked_1);
        return self.elementsItems().len;
    }

    pub inline fn arrayLengthFloor(self: *const Object) usize {
        const cold = self.coldState() orelse return 0;
        return cold.array_len;
    }

    fn setArrayLengthFloorUnlocked(self: *Object, fallback: std.mem.Allocator, new_len: usize) std.mem.Allocator.Error!void {
        std.debug.assert(new_len <= std.math.maxInt(u32));
        if (new_len <= self.elementsItems().len) {
            if (self.coldState()) |cold| cold.array_len = 0;
            return;
        }
        const cold = try self.ensureCold(fallback);
        cold.array_len = @intCast(new_len);
    }

    pub fn arrayLength(self: *const Object) usize {
        const elements_locked_2 = @constCast(self).lockElements();
        defer @constCast(self).unlockElements(elements_locked_2);
        return @max(self.elementsItems().len, self.arrayLengthFloor());
    }

    pub fn elementAt(self: *const Object, i: usize) ?Value {
        const elements_locked_3 = @constCast(self).lockElements();
        defer @constCast(self).unlockElements(elements_locked_3);
        if (i >= self.elementsItems().len) return null;
        return self.elementsItems()[i];
    }

    pub fn setElementAt(self: *Object, i: usize, v: Value) bool {
        const elements_locked_4 = self.lockElements();
        defer self.unlockElements(elements_locked_4);
        if (i >= self.elementsItems().len) return false;
        gcBarrier(self, v);
        self.elementsItems()[i] = v;
        return true;
    }

    inline fn markIndexedOwnSeen(self: *Object) void {
        if (!self.indexed_own_seen.load(.monotonic)) {
            if (element_locks_enabled.load(.monotonic)) {
                self.indexed_own_seen.store(true, .release);
            } else {
                self.indexed_own_seen.store(true, .monotonic);
            }
        }
    }

    pub fn appendElement(self: *Object, arena: std.mem.Allocator, v: Value) std.mem.Allocator.Error!void {
        const elements_locked_5 = self.lockElements();
        defer self.unlockElements(elements_locked_5);
        const elements = try self.ensureElementsList(arena);
        try elements.ensureUnusedCapacity(self.elementsAllocator(arena), 1);
        const idx = elements.items.len;
        gcBarrier(self, v);
        self.markIndexedOwnSeen();
        elements.appendAssumeCapacity(v);
        self.clearHoleUnlocked(idx);
    }

    /// Prepared append state for an object that is still unreachable from
    /// JavaScript or another worker. Storage installation and allocator
    /// selection happen once; every append retains the ordinary GC barrier and
    /// indexed-own publication bit without re-entering published-object locks.
    /// The caller must discard this handle before publishing any path to the
    /// object.
    pub const UnpublishedElementAppender = struct {
        owner: *Object,
        elements: *std.ArrayListUnmanaged(Value),
        allocator: std.mem.Allocator,

        pub fn append(appender: *@This(), v: Value) std.mem.Allocator.Error!void {
            try appender.elements.ensureUnusedCapacity(appender.allocator, 1);
            gcBarrier(appender.owner, v);
            // `beginUnpublishedElementAppend` already marked `indexed_own_seen`.
            appender.elements.appendAssumeCapacity(v);
        }
    };

    /// Append `first` with capacity reserved before barriers, then return a
    /// private handle for the remaining values.
    pub fn beginUnpublishedElementAppend(self: *Object, arena: std.mem.Allocator, first: Value) std.mem.Allocator.Error!UnpublishedElementAppender {
        const elements = try self.ensureElementsList(arena);
        var appender = UnpublishedElementAppender{
            .owner = self,
            .elements = elements,
            .allocator = self.elementsAllocator(arena),
        };
        try appender.elements.ensureUnusedCapacity(appender.allocator, 1);
        gcBarrier(self, first);
        self.markIndexedOwnSeen();
        appender.elements.appendAssumeCapacity(first);
        return appender;
    }

    pub fn appendElementIfLen(self: *Object, arena: std.mem.Allocator, expected_len: usize, v: Value) std.mem.Allocator.Error!bool {
        const elements_locked_6 = self.lockElements();
        defer self.unlockElements(elements_locked_6);
        if (self.elementsItems().len != expected_len) return false;
        const elements = try self.ensureElementsList(arena);
        try elements.ensureUnusedCapacity(self.elementsAllocator(arena), 1);
        gcBarrier(self, v);
        self.markIndexedOwnSeen();
        elements.appendAssumeCapacity(v);
        self.clearHoleUnlocked(expected_len);
        return true;
    }

    /// Append to `elements` when it is used as engine/private side storage
    /// rather than observable indexed properties (for example Map/Set backing
    /// entries). This keeps the same lock + GC barrier discipline as
    /// `appendElement` without changing `indexed_own_seen`.
    pub fn appendInternalElement(self: *Object, arena: std.mem.Allocator, v: Value) std.mem.Allocator.Error!void {
        const elements_locked_7 = self.lockElements();
        defer self.unlockElements(elements_locked_7);
        const elements = try self.ensureElementsList(arena);
        try elements.ensureUnusedCapacity(self.elementsAllocator(arena), 1);
        gcBarrier(self, v);
        elements.appendAssumeCapacity(v);
    }

    /// Append an array-literal elision at the current dense end. The slot
    /// contributes to array length but remains an absent indexed property.
    pub fn appendArrayHole(self: *Object, arena: std.mem.Allocator) std.mem.Allocator.Error!void {
        const elements_locked_8 = self.lockElements();
        defer self.unlockElements(elements_locked_8);
        const elements = try self.ensureElementsList(arena);
        try elements.ensureUnusedCapacity(self.elementsAllocator(arena), 1);
        try self.markHoleUnlocked(arena, elements.items.len);
        elements.appendAssumeCapacity(Value.undef());
    }

    /// Atomic fast path for `Array.prototype.push` on a packed dense Array.
    /// Returns the new logical length, or null when holes/sparse tail require
    /// the full observable `[[Set]]` path.
    pub fn appendPackedDenseElements(self: *Object, arena: std.mem.Allocator, values: []const Value) std.mem.Allocator.Error!?usize {
        const elements_locked_9 = self.lockElements();
        defer self.unlockElements(elements_locked_9);
        if (self.holesMap() != null or self.arrayLengthFloor() > self.elementsItems().len) return null;
        const new_len = std.math.add(usize, self.elementsItems().len, values.len) catch return null;
        if (new_len > 4294967295) return null;
        const elements = try self.ensureElementsList(arena);
        // Capacity is the only fallible step. Reserve it before barriers,
        // indexed publication, or the observable length changes so OOM leaves
        // the packed array logically untouched.
        try elements.ensureTotalCapacity(self.elementsAllocator(arena), new_len);
        for (values) |v| gcBarrier(self, v);
        elements.appendSliceAssumeCapacity(values);
        if (values.len != 0) self.indexed_own_seen.store(true, .release);
        return new_len;
    }

    /// Fast path for CreateDataPropertyOrThrow on a plain dense Array when the
    /// requested index is exactly the current logical end. The check and append
    /// are one element-lock critical section so a peer grow cannot race the
    /// `items.len` observation.
    pub fn appendDataIndexIfDense(self: *Object, arena: std.mem.Allocator, i: usize, v: Value) std.mem.Allocator.Error!bool {
        const elements_locked_10 = self.lockElements();
        defer self.unlockElements(elements_locked_10);
        if (self.holesMap() != null or i != self.elementsItems().len or self.arrayLengthFloor() > i) return false;
        if (i >= 4294967295) return false;
        const elements = try self.ensureElementsList(arena);
        try elements.ensureUnusedCapacity(self.elementsAllocator(arena), 1);
        gcBarrier(self, v);
        self.indexed_own_seen.store(true, .release);
        elements.appendAssumeCapacity(v);
        return true;
    }

    pub fn atomicDenseElementLoad(self: *Object, i: usize) ?Value {
        const elements_locked_11 = self.lockElements();
        defer self.unlockElements(elements_locked_11);
        if (i >= self.elementsItems().len or self.isHoleUnlocked(i)) return null;
        return self.elementsItems()[i];
    }

    pub fn atomicDenseElementStore(self: *Object, i: usize, v: Value) ?Value {
        const elements_locked_12 = self.lockElements();
        defer self.unlockElements(elements_locked_12);
        if (i >= self.elementsItems().len or self.isHoleUnlocked(i)) return null;
        gcBarrier(self, v);
        self.elementsItems()[i] = v;
        return v;
    }

    pub fn atomicDenseElementExchange(self: *Object, i: usize, v: Value) ?Value {
        const elements_locked_13 = self.lockElements();
        defer self.unlockElements(elements_locked_13);
        if (i >= self.elementsItems().len or self.isHoleUnlocked(i)) return null;
        const old = self.elementsItems()[i];
        gcBarrier(self, v);
        self.elementsItems()[i] = v;
        return old;
    }

    pub fn atomicDenseElementCompareExchange(self: *Object, i: usize, expected: Value, replacement: Value) ?Value {
        const elements_locked_14 = self.lockElements();
        defer self.unlockElements(elements_locked_14);
        if (i >= self.elementsItems().len or self.isHoleUnlocked(i)) return null;
        const old = self.elementsItems()[i];
        if (sameValueZero(old, expected)) {
            gcBarrier(self, replacement);
            self.elementsItems()[i] = replacement;
        }
        return old;
    }

    pub const DenseElementRmwOp = enum { add, sub, and_, or_, xor };

    pub fn atomicDenseElementRmwNumber(self: *Object, i: usize, operand: f64, op: DenseElementRmwOp) ?Value {
        const elements_locked_15 = self.lockElements();
        defer self.unlockElements(elements_locked_15);
        if (i >= self.elementsItems().len or self.isHoleUnlocked(i)) return null;
        const old = self.elementsItems()[i];
        if (!old.isNumber()) return null;
        const result: f64 = switch (op) {
            .add => old.asNum() + operand,
            .sub => old.asNum() - operand,
            .and_ => @floatFromInt(jsInt32(old.asNum()) & jsInt32(operand)),
            .or_ => @floatFromInt(jsInt32(old.asNum()) | jsInt32(operand)),
            .xor => @floatFromInt(jsInt32(old.asNum()) ^ jsInt32(operand)),
        };
        self.elementsItems()[i] = Value.num(result);
        return old;
    }

    fn jsInt32(n: f64) i32 {
        if (std.math.isNan(n) or std.math.isInf(n)) return 0;
        const wrapped = @mod(@trunc(n), 4294967296.0);
        const u: u32 = @intFromFloat(if (wrapped < 0) wrapped + 4294967296.0 else wrapped);
        return @bitCast(u);
    }

    pub fn clearElementsRetainingCapacity(self: *Object) void {
        const elements_locked_16 = self.lockElements();
        defer self.unlockElements(elements_locked_16);
        if (self.elementsState()) |state| state.list.clearRetainingCapacity();
    }

    // --- WeakMap/WeakSet entry storage + FinalizationRegistry records --------
    // All guarded by `elements_lock` (the object's collection/side-storage lock)
    // so a *concurrent* GC marker reading `weak_entries`/`finalization_records`
    // (gc.zig `traceObject`) races neither an append nor a remove. Each helper is
    // self-contained — the lock is never held across a JS callback, so WeakMap
    // `getOrInsertComputed` and `FinalizationRegistry` cleanup callbacks (which
    // may re-enter the same collection) are safe. Keys/tokens compare by
    // identity, so no callback runs inside the locked region.

    /// WeakMap `[[Get]]`: the value stored under `key`, or null if absent.
    pub fn weakEntryGet(self: *Object, key: ?*anyopaque) ?Value {
        const elements_locked_17 = self.lockElements();
        defer self.unlockElements(elements_locked_17);
        const i = self.weakEntryIndexUnlocked(key) orelse return null;
        return self.collectionState().?.weak_entries.items[i].value;
    }

    /// WeakMap/WeakSet `[[Has]]`.
    pub fn weakEntryHas(self: *Object, key: ?*anyopaque) bool {
        const elements_locked_18 = self.lockElements();
        defer self.unlockElements(elements_locked_18);
        return self.weakEntryIndexUnlocked(key) != null;
    }

    pub fn weakEntryCount(self: *Object) usize {
        const elements_locked_19 = self.lockElements();
        defer self.unlockElements(elements_locked_19);
        const state = self.collectionState() orelse return 0;
        return state.weak_entries.items.len;
    }

    /// WeakMap `[[Set]]` upsert: update the entry for `key` or append a new one.
    pub fn weakEntrySet(self: *Object, fallback: std.mem.Allocator, key: ?*anyopaque, v: Value) std.mem.Allocator.Error!void {
        const elements_locked_20 = self.lockElements();
        defer self.unlockElements(elements_locked_20);
        const state = try self.ensureCollectionState(fallback);
        const alloc = try self.weakEntriesAllocator(fallback);
        const identity = weakEntryIdentity(key);
        if (weakEntryIndexWithIdentityUnlocked(state, key, identity)) |i| {
            gc_runtime.barrierWeak(@ptrCast(self));
            gcBarrier(self, v);
            state.weak_entries.items[i].value = v;
            return;
        }

        // ECMA-262 WeakMap.prototype.set publishes the entry only after both
        // owned containers can accept it. Reserve all memory before barriers
        // so single-threaded allocation-failure GC cannot promote `self`
        // between the barrier and the write.
        try state.weak_entries.ensureUnusedCapacity(alloc, 1);
        try state.weak_index.ensureUnusedCapacityContext(alloc, 1, weakIdentityHashContext(state));
        gc_runtime.barrierWeak(@ptrCast(self));
        gcBarrier(self, v);
        const i = state.weak_entries.items.len;
        state.weak_entries.appendAssumeCapacity(.{ .key = key, .value = v, .identity = identity });
        state.weak_index.putAssumeCapacityNoClobberContext(identity, i, weakIdentityHashContext(state));
    }

    /// WeakSet `add`: append `key` if it is not already present.
    pub fn weakEntryAdd(self: *Object, fallback: std.mem.Allocator, key: ?*anyopaque) std.mem.Allocator.Error!void {
        const elements_locked_21 = self.lockElements();
        defer self.unlockElements(elements_locked_21);
        const state = try self.ensureCollectionState(fallback);
        const alloc = try self.weakEntriesAllocator(fallback);
        const identity = weakEntryIdentity(key);
        if (weakEntryIndexWithIdentityUnlocked(state, key, identity) != null) return;
        try state.weak_entries.ensureUnusedCapacity(alloc, 1);
        try state.weak_index.ensureUnusedCapacityContext(alloc, 1, weakIdentityHashContext(state));
        gc_runtime.barrierWeak(@ptrCast(self));
        const i = state.weak_entries.items.len;
        state.weak_entries.appendAssumeCapacity(.{ .key = key, .identity = identity });
        state.weak_index.putAssumeCapacityNoClobberContext(identity, i, weakIdentityHashContext(state));
    }

    /// WeakMap/WeakSet `delete`: remove the entry for `key`; returns whether one
    /// was found. Reclaims high-water GC-owned backing under 4x hysteresis when
    /// keys are explicitly deleted while still alive (#1270).
    pub fn weakEntryDelete(self: *Object, key: ?*anyopaque) bool {
        const elements_locked_22 = self.lockElements();
        defer self.unlockElements(elements_locked_22);
        const i = self.weakEntryIndexUnlocked(key) orelse return false;
        self.weakEntrySwapRemoveAtUnlocked(i);
        self.maybeCompactWeakEntriesAfterDelete();
        return true;
    }

    // ---- Strong Map/Set acceleration index ---------------------------------
    // All of these assume the caller holds `lockElements()` (the index is
    // logically part of the ordered `elements` list it accelerates).
    pub fn collHashSeed(self: *const Object) ?u64 {
        const state = self.collectionState() orelse return null;
        return if (state.coll_hash_seeded) state.coll_hash_seed else null;
    }
    /// Head position for `hash`, or null. Null is authoritative ("absent")
    /// only while `collUnindexed()` is false and a collection state exists.
    pub fn collIndexHead(self: *Object, hash: u64) ?u32 {
        const state = self.collectionState() orelse return null;
        return state.coll_index.get(hash);
    }
    pub fn collIndexNext(self: *Object, pos: u32) ?u32 {
        const state = self.collectionState() orelse return null;
        if (pos >= state.coll_next.items.len) return null;
        const next = state.coll_next.items[pos];
        return if (next == std.math.maxInt(u32)) null else next;
    }
    /// Add `pos` to this hash bucket. Positions are appended in lock-step with
    /// the ordered elements list; reserving both containers before either is
    /// mutated prevents a partially authoritative index on OOM. Uses a single
    /// `getOrPutAssumeCapacity` probe instead of `get` + `put` (#1270).
    pub fn collIndexPut(self: *Object, fallback: std.mem.Allocator, hash: u64, pos: u32) bool {
        const state = self.collectionState() orelse self.ensureCollectionState(fallback) catch return false;
        const alloc = self.collAllocator(fallback) catch return false;
        if (pos != state.coll_next.items.len) return false;
        state.coll_next.ensureUnusedCapacity(alloc, 1) catch return false;
        state.coll_index.ensureUnusedCapacity(alloc, 1) catch return false;
        const gop = state.coll_index.getOrPutAssumeCapacity(hash);
        const previous = if (gop.found_existing) gop.value_ptr.* else std.math.maxInt(u32);
        state.coll_next.appendAssumeCapacity(previous);
        gop.value_ptr.* = pos;
        return true;
    }
    /// Unlink one exact ordered position without disturbing other colliding
    /// entries. The ordered element itself remains a tombstone per Map/Set.
    /// Uses a single `getPtr` probe when updating a collision-chain head (#1270).
    pub fn collIndexRemove(self: *Object, hash: u64, pos: u32) void {
        const state = self.collectionState() orelse return;
        const end = std.math.maxInt(u32);
        const head_ptr = state.coll_index.getPtr(hash) orelse return;
        const head = head_ptr.*;
        const removed_next = if (pos < state.coll_next.items.len) state.coll_next.items[pos] else end;
        if (head == pos) {
            if (removed_next == end)
                _ = state.coll_index.remove(hash)
            else
                head_ptr.* = removed_next;
            if (pos < state.coll_next.items.len) state.coll_next.items[pos] = end;
            return;
        }
        var current = head;
        while (current < state.coll_next.items.len) {
            const next = state.coll_next.items[current];
            if (next == pos) {
                state.coll_next.items[current] = removed_next;
                if (pos < state.coll_next.items.len) state.coll_next.items[pos] = end;
                return;
            }
            if (next == end) return;
            current = next;
        }
    }
    pub fn collUnindexed(self: *Object) bool {
        return if (self.collectionState()) |state| state.coll_unindexed else false;
    }
    pub fn strongCollectionLiveCount(self: *Object) usize {
        const elements_locked = self.lockElements();
        defer self.unlockElements(elements_locked);
        return self.collectionState().?.coll_live_count;
    }
    /// Reserve the logical serial before publishing an ordered entry. The
    /// serial list and elements list are then committed together without an
    /// allocation point between them, preserving their one-for-one invariant.
    /// Caller holds `elements_lock`.
    pub fn collPrepareInsert(self: *Object, fallback: std.mem.Allocator) std.mem.Allocator.Error!u64 {
        const state = self.collectionState() orelse try self.ensureCollectionState(fallback);
        if (state.coll_next_serial == std.math.maxInt(u64)) return error.OutOfMemory;
        const alloc = try self.collAllocator(fallback);
        try state.coll_serials.ensureUnusedCapacity(alloc, 1);
        return state.coll_next_serial;
    }
    /// Caller holds `elements_lock`; the ordered entry has been published.
    pub fn collCommitInsert(self: *Object, serial: u64) void {
        const state = self.collectionState().?;
        std.debug.assert(serial == state.coll_next_serial);
        state.coll_serials.appendAssumeCapacity(serial);
        state.coll_next_serial += 1;
        state.coll_live_count += 1;
    }
    /// Caller holds `elements_lock`; the ordered entry is still live.
    pub fn collRecordDelete(self: *Object) void {
        const state = self.collectionState().?;
        std.debug.assert(state.coll_live_count > 0);
        state.coll_live_count -= 1;
    }
    /// First ordered position whose insertion serial is at least `serial`.
    /// Caller holds `elements_lock`; serials are strictly increasing.
    pub fn collCursorPosition(self: *Object, serial: u64) ?usize {
        const state = self.collectionState() orelse return null;
        var lo: usize = 0;
        var hi = state.coll_serials.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (state.coll_serials.items[mid] < serial)
                lo = mid + 1
            else
                hi = mid;
        }
        return if (lo < state.coll_serials.items.len) lo else null;
    }
    /// Starting physical position for a logical cursor. Sequential iteration
    /// reuses its O(1) hint while the layout is unchanged; clear/compaction
    /// invalidates the hint and pays one O(log n) serial lookup.
    pub fn collCursorStart(self: *Object, serial: u64, hint: usize, known_generation: ?u64) usize {
        const state = self.collectionState().?;
        if (!state.coll_layout_hints_disabled and known_generation != null and
            known_generation.? == state.coll_layout_generation)
            return @min(hint, state.coll_serials.items.len);
        return self.collCursorPosition(serial) orelse state.coll_serials.items.len;
    }
    /// Current layout generation, or null after impossible-in-practice counter
    /// saturation forces conservative logical lookups forever.
    pub fn collLayoutGeneration(self: *Object) ?u64 {
        const state = self.collectionState().?;
        return if (state.coll_layout_hints_disabled) null else state.coll_layout_generation;
    }
    /// Caller holds `elements_lock` and has completed a physical layout change.
    pub fn collRecordLayoutChange(self: *Object) void {
        const state = self.collectionState().?;
        if (state.coll_layout_generation == std.math.maxInt(u64)) {
            state.coll_layout_hints_disabled = true;
        } else {
            state.coll_layout_generation += 1;
        }
    }
    /// Serial at an ordered position returned by `collCursorPosition`.
    /// Caller holds `elements_lock`.
    pub fn collSerialAt(self: *Object, pos: usize) u64 {
        return self.collectionState().?.coll_serials.items[pos];
    }
    /// Permanently drop to linear scanning after index allocation failure or a
    /// structural invariant failure. Needs cold state so the flag persists.
    pub fn collDisableIndex(self: *Object, fallback: std.mem.Allocator) void {
        const state = self.ensureCollectionState(fallback) catch return;
        state.coll_unindexed = true;
        state.coll_index.clearRetainingCapacity();
        state.coll_next.clearRetainingCapacity();
    }
    /// `clear()` empties the collection: wipe the index and re-enable it.
    pub fn collIndexReset(self: *Object) void {
        if (self.collectionState()) |state| {
            state.coll_index.clearRetainingCapacity();
            state.coll_next.clearRetainingCapacity();
            state.coll_serials.clearRetainingCapacity();
            state.coll_live_count = 0;
            state.coll_unindexed = false;
        }
    }
    /// Clear ordered collection data and release its high-water backing as one
    /// elements-lock transaction. `clear()` is an explicit memory boundary:
    /// retaining adversarial peak capacity would make repeated fill/clear
    /// cycles permanently grow the realm even though no entries stay live.
    pub fn clearStrongCollection(self: *Object, fallback: std.mem.Allocator) void {
        const elements_locked = self.lockElements();
        defer self.unlockElements(elements_locked);
        // Do not activate a new backing category when clear() is called on a
        // never-populated collection. Existing collection buffers, when any,
        // use the object's published backing allocator.
        const alloc = self.backingAllocatorIfActive() orelse fallback;
        if (self.elementsState()) |state| state.list.clearAndFree(alloc);
        if (self.collectionState()) |state| {
            state.coll_index.clearAndFree(alloc);
            state.coll_next.clearAndFree(alloc);
            state.coll_serials.clearAndFree(alloc);
            state.coll_live_count = 0;
            state.coll_unindexed = false;
            self.collRecordLayoutChange();
            // Do not reset coll_next_serial: an iterator that has not yet
            // become done must observe entries appended after clear().
        }
    }

    fn weakEntryIdentity(key: ?*anyopaque) RuntimeObjectIdentity {
        if (gc_runtime.stableCellIdentity(key)) |identity|
            return .{ .storage = .managed, .value = identity };
        return .{ .storage = .address, .value = if (key) |ptr| @intCast(@intFromPtr(ptr)) else 0 };
    }

    fn weakIdentityHashContext(state: *const ObjectCollectionState) WeakIdentityHashContext {
        // Runtime WeakMap/WeakSet insertions initialize this from secure host
        // entropy before the first entry. Zero is retained only for direct
        // arena-backed structural tests, where pointer identity is not exposed.
        return .{ .seed = if (state.coll_hash_seeded) state.coll_hash_seed else 0 };
    }

    fn weakEntryIndexWithIdentityUnlocked(state: *const ObjectCollectionState, key: ?*anyopaque, identity: RuntimeObjectIdentity) ?usize {
        const i = state.weak_index.getContext(identity, weakIdentityHashContext(state)) orelse return null;
        if (i >= state.weak_entries.items.len) return null;
        const entry = state.weak_entries.items[i];
        return if (entry.identity.eql(identity) and entry.key == key) i else null;
    }

    fn weakEntryIndexUnlocked(self: *Object, key: ?*anyopaque) ?usize {
        const state = self.collectionState() orelse return null;
        return weakEntryIndexWithIdentityUnlocked(state, key, weakEntryIdentity(key));
    }

    pub fn weakEntrySwapRemoveAtUnlocked(self: *Object, i: usize) void {
        const state = self.collectionState().?;
        const removed_identity = state.weak_entries.items[i].identity;
        const last_i = state.weak_entries.items.len - 1;
        const moved_identity = state.weak_entries.items[last_i].identity;
        _ = state.weak_entries.swapRemove(i);
        const hash_context = weakIdentityHashContext(state);
        _ = state.weak_index.removeContext(removed_identity, hash_context);
        if (i != last_i) {
            if (state.weak_index.getPtrContext(moved_identity, hash_context)) |slot| slot.* = i;
        }
    }

    fn compactWeakEntriesWithAllocatorUnlocked(
        state: *ObjectCollectionState,
        alloc: std.mem.Allocator,
        comptime shrink_divisor: usize,
    ) void {
        const len = state.weak_entries.items.len;
        std.debug.assert(state.weak_index.count() == len);
        if (len == 0) {
            state.weak_entries.clearAndFree(alloc);
            state.weak_index.clearAndFree(alloc);
            return;
        }

        const list_oversized = state.weak_entries.capacity >= 64 and state.weak_entries.capacity / shrink_divisor >= len;
        const index_oversized = state.weak_index.capacity() >= 64 and state.weak_index.capacity() / shrink_divisor >= len;
        if (!list_oversized and !index_oversized) return;

        var entries: std.ArrayListUnmanaged(WeakCollectionEntry) = .empty;
        entries.ensureTotalCapacityPrecise(alloc, len) catch return;
        var index: WeakIdentityIndex = .empty;
        const hash_context = weakIdentityHashContext(state);
        index.ensureTotalCapacityContext(alloc, @intCast(len), hash_context) catch {
            entries.deinit(alloc);
            return;
        };
        for (state.weak_entries.items, 0..) |entry, position| {
            entries.appendAssumeCapacity(entry);
            index.putAssumeCapacityNoClobberContext(entry.identity, position, hash_context);
        }

        var old_entries = state.weak_entries;
        var old_index = state.weak_index;
        state.weak_entries = entries;
        state.weak_index = index;
        old_entries.deinit(alloc);
        old_index.deinit(alloc);
    }

    /// Reclaim high-water GC-owned backing after explicit `WeakMap`/`WeakSet`
    /// deletes under 4x hysteresis (preventing thrashing while bounding peak
    /// retained memory when keys remain alive). Caller holds `elements_lock`.
    fn maybeCompactWeakEntriesAfterDelete(self: *Object) void {
        const state = self.collectionState() orelse return;
        const alloc = self.activeBackingAllocator("weak_entries") orelse return;
        compactWeakEntriesWithAllocatorUnlocked(state, alloc, 4);
    }

    /// Release dead-key high-water backing after the collector has pruned the
    /// entry set. The replacement is built completely before publication;
    /// allocation failure retains the old exact index and retries next cycle.
    /// Caller holds `elements_lock` at a world-stopped weak finish.
    pub fn maybeCompactWeakEntriesAfterPrune(self: *Object) void {
        const state = self.collectionState() orelse return;
        const alloc = self.activeBackingAllocator("weak_entries") orelse return;
        compactWeakEntriesWithAllocatorUnlocked(state, alloc, 2);
    }

    /// FinalizationRegistry `register`: append a record (the strong `held` value
    /// is barriered by the caller before this store into the live registry cell).
    pub fn finRecordAppend(self: *Object, fallback: std.mem.Allocator, record: FinalizationRecord) std.mem.Allocator.Error!void {
        const elements_locked_23 = self.lockElements();
        defer self.unlockElements(elements_locked_23);
        const cold = try self.ensureCold(fallback);
        const allocator = try self.finalizationRecordsAllocator(fallback);
        var created = false;
        if (cold.finalization_records == null) {
            const records = try allocator.create(FinalizationRecordList);
            records.* = .{};
            cold.finalization_records = records;
            created = true;
        }
        const records = cold.finalization_records.?;
        errdefer if (created) {
            records.list.deinit(allocator);
            allocator.destroy(records);
            cold.finalization_records = null;
        };
        // Reserve capacity BEFORE firing GC barriers so a collection triggered
        // by growth cannot promote `self` after barriers ran as no-ops (#140).
        try records.list.ensureUnusedCapacity(allocator, 1);
        gcBarrier(self, record.held);
        gc_runtime.barrierWeak(@ptrCast(self));
        records.list.appendAssumeCapacity(record);
    }

    fn maybeShrinkFinalizationRecords(self: *Object, records: *FinalizationRecordList) void {
        if (records.list.capacity < 32 or records.list.items.len * 4 > records.list.capacity) return;
        const alloc = self.activeBackingAllocator("finalization_records") orelse return;
        records.list.shrinkAndFree(alloc, records.list.items.len);
    }

    /// Drop `taken` tombstones, keeping registration order. The caller holds
    /// the elements lock.
    fn compactTakenFinalizationRecords(records: *FinalizationRecordList) void {
        if (records.taken == 0) return;
        var write: usize = 0;
        for (records.list.items) |record| {
            if (record.taken) continue;
            records.list.items[write] = record;
            write += 1;
        }
        records.list.shrinkRetainingCapacity(write);
        records.taken = 0;
    }

    /// FinalizationRegistry `unregister`: remove every record whose token matches
    /// `token`; returns whether any were removed.
    pub fn finRecordUnregister(self: *Object, token: ?*anyopaque) bool {
        const elements_locked_24 = self.lockElements();
        defer self.unlockElements(elements_locked_24);
        const cold = self.coldState() orelse return false;
        const records = cold.finalization_records orelse return false;
        var removed = false;
        var write: usize = 0;
        for (records.list.items, 0..) |record, read| {
            if (record.taken) continue;
            if (record.token == token) {
                removed = true;
                continue;
            }
            if (write != read) records.list.items[write] = record;
            write += 1;
        }
        if (removed or records.taken != 0) {
            records.list.shrinkRetainingCapacity(write);
            records.taken = 0;
            // Indices moved; rescan from the start, which is O(N) like this
            // pass and keeps the no-ready-cell-below-cursor invariant.
            records.take_cursor = 0;
            self.maybeShrinkFinalizationRecords(records);
        }
        return removed;
    }

    /// Pop the next `ready` finalization record (its target died), or null. The
    /// caller runs the cleanup callback *after* this returns — never under the
    /// lock — so the callback may re-enter the registry.
    ///
    /// ECMAScript 9.13 CleanupFinalizationRegistry permits choosing any ready
    /// cell; this takes them in registration order (see
    /// `FinalizationRecordList`) at O(1) amortized per cell.
    pub fn finRecordTakeReady(self: *Object) ?FinalizationRecord {
        const elements_locked_25 = self.lockElements();
        defer self.unlockElements(elements_locked_25);
        const cold = self.coldState() orelse return null;
        const records = cold.finalization_records orelse return null;
        var i = records.take_cursor;
        while (i < records.list.items.len) : (i += 1) {
            const slot = &records.list.items[i];
            if (slot.ready and !slot.taken) {
                const record = slot.*;
                slot.* = .{ .taken = true };
                records.taken += 1;
                records.take_cursor = i + 1;
                return record;
            }
        }
        // Nothing ready at or above the cursor, and by the invariant nothing
        // below it: the drain is over, so reclaim its tombstones.
        compactTakenFinalizationRecords(records);
        records.take_cursor = records.list.items.len;
        self.maybeShrinkFinalizationRecords(records);
        return null;
    }

    pub fn packedDenseElementsCoverLength(self: *const Object) bool {
        const elements_locked_26 = @constCast(self).lockElements();
        defer @constCast(self).unlockElements(elements_locked_26);
        return self.holesMap() == null and self.arrayLengthFloor() <= self.elementsItems().len;
    }

    /// Snapshot a plain packed dense Array's iteration values under
    /// `elements_lock`. Returns null when Array iteration must fall back to
    /// observable `[[Get]]` (holes, sparse logical tail, or index accessors).
    pub fn packedDenseElementsSnapshot(self: *const Object, arena: std.mem.Allocator) std.mem.Allocator.Error!?[]Value {
        const snapshot = try self.packedDenseStorageSnapshot(arena) orelse return null;
        return snapshot.values;
    }

    /// Copy a packed dense Array while also retaining the identity of its
    /// current element backing. Private contiguous-vector consumers compare
    /// both the encoded snapshot and this address before every direct read.
    pub fn packedDenseStorageSnapshot(self: *const Object, arena: std.mem.Allocator) std.mem.Allocator.Error!?PackedDenseStorageSnapshot {
        const elements_locked_27 = @constCast(self).lockElements();
        defer @constCast(self).unlockElements(elements_locked_27);
        if (self.is_arguments or self.holesMap() != null or self.arrayLengthFloor() > self.elementsItems().len or self.accessorsMap() != null) return null;
        const out = try arena.alloc(Value, self.elementsItems().len);
        @memcpy(out, self.elementsItems());
        return .{ .values = out, .source_address = @intFromPtr(self.elementsItems().ptr) };
    }

    /// Snapshot internal element-backed tuples/lists under `elements_lock`.
    /// Unlike `packedDenseElementsSnapshot`, this does not apply Array iteration
    /// semantics; callers use it only for engine-owned element lists such as
    /// iterator-helper source arrays.
    pub fn internalElementsSnapshot(self: *const Object, arena: std.mem.Allocator) std.mem.Allocator.Error![]Value {
        const elements_locked_28 = @constCast(self).lockElements();
        defer @constCast(self).unlockElements(elements_locked_28);
        const out = try arena.alloc(Value, self.elementsItems().len);
        @memcpy(out, self.elementsItems());
        return out;
    }

    pub fn denseElementLimit(self: *const Object, logical_len: usize) usize {
        const elements_locked_29 = @constCast(self).lockElements();
        defer @constCast(self).unlockElements(elements_locked_29);
        return @min(self.elementsItems().len, logical_len);
    }

    fn isHoleUnlocked(self: *const Object, i: usize) bool {
        const h = self.holesMap() orelse return false;
        return h.index.containsContext(i, h.hash_context);
    }

    fn markHoleUnlocked(self: *Object, arena: std.mem.Allocator, i: usize) std.mem.Allocator.Error!void {
        const state = try self.sparseArrayState(arena);
        const a = try self.holesAllocator(arena);
        if (state.holes == null) {
            const hash_context = try self.deriveSparseArrayHashContext();
            const holes = try a.create(SparseArrayHoleState);
            holes.* = .{ .hash_context = hash_context };
            errdefer a.destroy(holes);
            try holes.index.putContext(a, i, {}, hash_context);
            state.holes = holes;
            return;
        }
        const holes = state.holes.?;
        try holes.index.putContext(a, i, {}, holes.hash_context);
    }

    pub fn reserveElements(self: *Object, arena: std.mem.Allocator, cap: usize) std.mem.Allocator.Error!void {
        if (cap == 0) return;
        const elements_locked = self.lockElements();
        defer self.unlockElements(elements_locked);
        const elements = try self.ensureElementsList(arena);
        try elements.ensureTotalCapacity(self.elementsAllocator(arena), cap);
    }

    fn ensureHolesCapacityUnlocked(self: *Object, arena: std.mem.Allocator, additional: usize) std.mem.Allocator.Error!*SparseArrayHoleState {
        if (additional > std.math.maxInt(u32)) return error.OutOfMemory;
        const state = try self.sparseArrayState(arena);
        const a = try self.holesAllocator(arena);
        if (state.holes == null) {
            const hash_context = try self.deriveSparseArrayHashContext();
            const holes = try a.create(SparseArrayHoleState);
            holes.* = .{ .hash_context = hash_context };
            errdefer {
                holes.index.deinit(a);
                a.destroy(holes);
            }
            if (additional > 0) try holes.index.ensureUnusedCapacityContext(a, @intCast(additional), hash_context);
            state.holes = holes;
            return holes;
        }
        const holes = state.holes.?;
        if (additional > 0) try holes.index.ensureUnusedCapacityContext(a, @intCast(additional), holes.hash_context);
        return holes;
    }

    fn releaseHolesUnlocked(self: *Object) void {
        const cold = self.coldState() orelse return;
        if (!cold.hasRare(.sparse_array)) return;
        const h = cold.rare.sparse_array.holes orelse return;
        cold.rare.sparse_array.holes = null;
        if (self.activeBackingAllocator("holes")) |a| {
            h.index.deinit(a);
            a.destroy(h);
            self.deactivateBacking("holes");
        }
    }

    fn pruneHolesAtOrAboveUnlocked(self: *Object, new_len: usize) void {
        const h = self.holesMap() orelse return;
        var it = h.index.keyIterator();
        while (it.next()) |key_ptr| {
            if (key_ptr.* >= new_len) h.index.removeByPtr(key_ptr);
        }
        if (h.index.count() == 0) self.releaseHolesUnlocked();
    }

    fn clearHoleUnlocked(self: *Object, i: usize) void {
        const cold = self.coldState() orelse return;
        if (!cold.hasRare(.sparse_array)) return;
        const h = cold.rare.sparse_array.holes orelse return;
        if (h.index.removeContext(i, h.hash_context) and h.index.count() == 0) {
            self.releaseHolesUnlocked();
        }
    }

    pub fn denseElementInBounds(self: *const Object, i: usize) bool {
        const elements_locked_30 = @constCast(self).lockElements();
        defer @constCast(self).unlockElements(elements_locked_30);
        return i < self.elementsItems().len;
    }

    pub fn denseElementPresent(self: *const Object, i: usize) bool {
        const elements_locked_31 = @constCast(self).lockElements();
        defer @constCast(self).unlockElements(elements_locked_31);
        return i < self.elementsItems().len and !self.isHoleUnlocked(i);
    }

    pub fn denseElement(self: *const Object, i: usize) ?Value {
        const elements_locked_32 = @constCast(self).lockElements();
        defer @constCast(self).unlockElements(elements_locked_32);
        if (i >= self.elementsItems().len or self.isHoleUnlocked(i)) return null;
        return self.elementsItems()[i];
    }

    /// Read one present dense own element only when the same index has no own
    /// accessor. JSON serialization already knows the numeric index and can use
    /// this exact ordinary-Array case without repeating generic string lookup.
    /// Shared realms take the indexed transaction around both backing stores so
    /// an accessor/data conversion cannot expose an impossible mixed state.
    pub fn denseElementWithoutAccessor(self: *const Object, key: []const u8, i: usize) ?Value {
        const indexed_locked = element_locks_enabled.load(.acquire);
        if (indexed_locked) @constCast(self).lockIndexedProperty();
        defer if (indexed_locked) @constCast(self).unlockIndexedProperty();
        if (self.getAccessor(key) != null) return null;
        return self.denseElement(i);
    }

    pub fn denseElementIndices(self: *const Object, arena: std.mem.Allocator) std.mem.Allocator.Error![]usize {
        const elements_locked_33 = @constCast(self).lockElements();
        defer @constCast(self).unlockElements(elements_locked_33);
        var list: std.ArrayListUnmanaged(usize) = .empty;
        errdefer list.deinit(arena);
        for (self.elementsItems(), 0..) |_, i| {
            if (self.isHoleUnlocked(i)) continue;
            try list.append(arena, i);
        }
        return list.items;
    }

    pub fn setDenseElement(self: *Object, i: usize, v: Value) bool {
        const elements_locked_34 = self.lockElements();
        defer self.unlockElements(elements_locked_34);
        if (i >= self.elementsItems().len) return false;
        gcBarrier(self, v);
        self.indexed_own_seen.store(true, .release);
        self.elementsItems()[i] = v;
        self.clearHoleUnlocked(i);
        return true;
    }

    /// Replace one existing, present dense element without changing Array
    /// length or filling a hole. The presence check and write share one element
    /// lock so a parallel delete/truncate cannot race between them.
    pub fn replaceDenseElement(self: *Object, i: usize, v: Value) bool {
        const elements_locked_35 = self.lockElements();
        defer self.unlockElements(elements_locked_35);
        if (i >= self.elementsItems().len or self.isHoleUnlocked(i)) return false;
        gcBarrier(self, v);
        self.elementsItems()[i] = v;
        return true;
    }

    /// Replace one existing, present dense element after the caller has fired
    /// an exact managed-cell barrier. Unlike the exclusive variant below, this
    /// retains the element lock and presence check required by shared-realm
    /// quick paths racing delete/truncate operations.
    pub fn replaceDenseElementPresentAfterBarrier(self: *Object, i: usize, v: Value) bool {
        const elements_locked_36 = self.lockElements();
        defer self.unlockElements(elements_locked_36);
        if (i >= self.elementsItems().len or self.isHoleUnlocked(i)) return false;
        self.elementsItems()[i] = v;
        return true;
    }

    /// Replace a prevalidated present dense element after the caller has fired
    /// the appropriate GC barrier. Only isolated quick paths that already proved
    /// exclusive access, bounds, and a hole-free dense store may use this.
    pub inline fn replaceDenseElementExclusivePresentAfterBarrier(self: *Object, i: usize, v: Value) void {
        std.debug.assert(i < self.elementsItems().len);
        std.debug.assert(self.holesMap() == null);
        self.elementsItems()[i] = v;
    }

    pub fn growDenseElement(self: *Object, arena: std.mem.Allocator, i: usize, v: Value) std.mem.Allocator.Error!usize {
        const elements_locked_37 = self.lockElements();
        defer self.unlockElements(elements_locked_37);
        const gap_start = self.elementsItems().len;
        const elements = try self.ensureElementsList(arena);
        if (i >= gap_start) {
            try elements.ensureTotalCapacity(self.elementsAllocator(arena), i + 1);
        }
        const holes_opt: ?*SparseArrayHoleState = if (i > gap_start)
            try self.ensureHolesCapacityUnlocked(arena, i - gap_start)
        else
            null;
        gcBarrier(self, v);
        self.indexed_own_seen.store(true, .release);
        while (elements.items.len <= i) elements.appendAssumeCapacity(Value.undef());
        elements.items[i] = v;
        self.clearHoleUnlocked(i);
        if (holes_opt) |holes| {
            var g = gap_start;
            while (g < i) : (g += 1) holes.index.putAssumeCapacityContext(g, {}, holes.hash_context);
        }
        return gap_start;
    }

    pub fn setOrGrowDenseElement(
        self: *Object,
        arena: std.mem.Allocator,
        i: usize,
        v: Value,
        dense_cap: usize,
    ) std.mem.Allocator.Error!bool {
        const elements_locked_38 = self.lockElements();
        defer self.unlockElements(elements_locked_38);
        if (i < self.elementsItems().len) {
            gcBarrier(self, v);
            self.indexed_own_seen.store(true, .release);
            self.elementsItems()[i] = v;
            self.clearHoleUnlocked(i);
            return true;
        }
        if (i >= dense_cap or i > self.elementsItems().len + 1024) return false;
        const gap_start = self.elementsItems().len;
        const elements = try self.ensureElementsList(arena);
        try elements.ensureTotalCapacity(self.elementsAllocator(arena), i + 1);
        const holes_opt: ?*SparseArrayHoleState = if (i > gap_start)
            try self.ensureHolesCapacityUnlocked(arena, i - gap_start)
        else
            null;
        gcBarrier(self, v);
        self.indexed_own_seen.store(true, .release);
        while (elements.items.len <= i) elements.appendAssumeCapacity(Value.undef());
        elements.items[i] = v;
        self.clearHoleUnlocked(i);
        if (holes_opt) |holes| {
            var g = gap_start;
            while (g < i) : (g += 1) holes.index.putAssumeCapacityContext(g, {}, holes.hash_context);
        }
        return true;
    }

    pub fn deleteDenseElement(self: *Object, arena: std.mem.Allocator, i: usize) std.mem.Allocator.Error!bool {
        const elements_locked_39 = self.lockElements();
        defer self.unlockElements(elements_locked_39);
        if (i >= self.elementsItems().len) return false;
        self.elementsItems()[i] = Value.undef();
        try self.markHoleUnlocked(arena, i);
        return true;
    }

    pub fn truncateDenseElementsAndSetLength(self: *Object, fallback: std.mem.Allocator, new_len: usize) std.mem.Allocator.Error!void {
        const elements_locked_40 = self.lockElements();
        defer self.unlockElements(elements_locked_40);
        if (new_len < self.elementsItems().len) self.elementsState().?.list.shrinkRetainingCapacity(new_len);
        self.pruneHolesAtOrAboveUnlocked(new_len);
        try self.setArrayLengthFloorUnlocked(fallback, new_len);
    }

    pub fn extendArrayLengthFloor(self: *Object, fallback: std.mem.Allocator, new_len: usize) std.mem.Allocator.Error!void {
        const elements_locked_41 = self.lockElements();
        defer self.unlockElements(elements_locked_41);
        try self.setArrayLengthFloorUnlocked(fallback, @max(self.arrayLengthFloor(), new_len));
    }

    pub fn reversePackedDenseElements(self: *Object) bool {
        const elements_locked_42 = self.lockElements();
        defer self.unlockElements(elements_locked_42);
        if (self.holesMap() != null or self.arrayLengthFloor() > self.elementsItems().len) return false;
        std.mem.reverse(Value, self.elementsItems());
        return true;
    }

    pub fn replaceDenseElementsAndSetLength(
        self: *Object,
        arena: std.mem.Allocator,
        values: []const Value,
        new_len: usize,
    ) std.mem.Allocator.Error!void {
        const elements_locked_43 = self.lockElements();
        defer self.unlockElements(elements_locked_43);
        // Reserve all fallible storage (cold sidecar for sparse tail and dense
        // element capacity) before clearing or publishing so OOM leaves the
        // array completely intact.
        if (new_len > values.len and self.coldState() == null) _ = try self.ensureCold(arena);
        const elements = try self.ensureElementsList(arena);
        try elements.ensureTotalCapacity(self.elementsAllocator(arena), values.len);
        self.indexed_own_seen.store(true, .release);
        for (values) |v| gcBarrier(self, v);
        elements.clearRetainingCapacity();
        elements.appendSliceAssumeCapacity(values);
        self.releaseHolesUnlocked();
        try self.setArrayLengthFloorUnlocked(arena, new_len);
    }

    pub fn splicePackedDenseElements(
        self: *Object,
        arena: std.mem.Allocator,
        start: usize,
        delete_count: usize,
        inserts: []const Value,
    ) std.mem.Allocator.Error!bool {
        return try self.editPackedDenseElements(arena, null, start, delete_count, inserts) != null;
    }

    /// Null requests the observable algorithm. On success return the first
    /// removed value (undefined for insertion) so shift reads and removes the
    /// same slot under one element lock.
    pub fn editPackedDenseElements(
        self: *Object,
        arena: std.mem.Allocator,
        expected_len: ?usize,
        requested_start: usize,
        requested_delete: usize,
        inserts: []const Value,
    ) std.mem.Allocator.Error!?Value {
        const elements_locked_44 = self.lockElements();
        defer self.unlockElements(elements_locked_44);
        const cur_len = self.elementsItems().len;
        // Argument coercion, species construction or a peer may have resized
        // the receiver since LengthOfArrayLike. Never clamp to a different tail.
        if (expected_len) |len| if (len != cur_len) return null;
        if (self.holesMap() != null or self.arrayLengthFloor() > cur_len) return null;
        const start = @min(requested_start, cur_len);
        const delete_count = @min(requested_delete, cur_len - start);
        // Array.prototype.splice must perform each Set in order. An overwrite
        // can succeed before adding the first new index throws.
        if (inserts.len > delete_count and !self.isExtensible()) return null;
        const new_len = std.math.add(usize, cur_len - delete_count, inserts.len) catch return null;
        if (new_len > std.math.maxInt(u32)) return null;
        if (delete_count == 0 and inserts.len == 0) return Value.undef();

        const elements = try self.ensureElementsList(arena);
        try elements.ensureTotalCapacity(self.elementsAllocator(arena), new_len);
        const first = if (delete_count != 0) elements.items[start] else Value.undef();
        for (inserts) |v| gcBarrier(self, v);
        elements.replaceRangeAssumeCapacity(start, delete_count, inserts);
        if (inserts.len != 0) self.indexed_own_seen.store(true, .release);
        if (self.coldState()) |cold| cold.array_len = 0;
        return first;
    }

    pub fn resetSlotsForRebuild(self: *Object) void {
        self.lockProperties();
        defer self.unlockProperties();
        self.resetSlotsForRebuildUnlocked();
    }

    fn resetSlotsForRebuildUnlocked(self: *Object) void {
        if (self.slotsState()) |state| {
            if (self.activeBackingAllocator("slots")) |allocator| {
                state.list.deinit(allocator);
                allocator.destroy(state);
                self.deactivateBacking("slots");
            }
        }
        self.initInlineSlots();
    }

    pub fn deinitKeyOrder(self: *Object) void {
        self.lockProperties();
        defer self.unlockProperties();
        self.deinitKeyOrderUnlocked();
    }

    fn deinitKeyOrderUnlocked(self: *Object) void {
        if (self.keyOrder()) |ord| {
            if (self.activeBackingAllocator("key_order")) |a| {
                for (ord.items) |entry| if (entry.owned) a.free(entry.key);
                ord.deinit(a);
                a.destroy(ord);
                self.deactivateBacking("key_order");
            }
        }
        self.setKeyOrder(null);
    }

    pub fn replaceKeyOrder(self: *Object, arena: std.mem.Allocator, names: []const []const u8) std.mem.Allocator.Error!void {
        self.lockProperties();
        defer self.unlockProperties();
        try self.replaceKeyOrderUnlocked(arena, names);
    }

    fn replaceKeyOrderUnlocked(self: *Object, arena: std.mem.Allocator, names: []const []const u8) std.mem.Allocator.Error!void {
        // Build the replacement list FIRST, then free the old one: `names` may
        // alias the current `key_order`'s key strings (history compaction passes
        // its live keys, which point into this very table), so deiniting before
        // copying frees the bytes `dupe` then reads - a use-after-free. Copying
        // first makes the new list self-owned. Do not
        // call `deinitKeyOrderUnlocked` for the swap: it deactivates the backing
        // flag, but the replacement list uses that same backing store and still
        // needs to be visible to the GC finalizer.
        const cold = try self.ensureCold(arena);
        const old_key_order = self.keyOrder();
        const old_backing_allocator = self.activeBackingAllocator("key_order");
        const old_uses_backing = old_backing_allocator != null;
        const backing = self.backingForTracked(arena, "key_order");
        const alloc = backing.allocator;
        errdefer if (backing.activated) self.deactivateBacking("key_order");
        const ko = try alloc.create(std.ArrayListUnmanaged(KeyOrderEntry));
        ko.* = .empty;
        errdefer {
            for (ko.items) |entry| if (entry.owned) alloc.free(entry.key);
            ko.deinit(alloc);
            alloc.destroy(ko);
        }
        for (names) |name| try appendOwnedKeyOrder(ko, alloc, name, false);
        // Publish replacement with release ordering BEFORE freeing the previous
        // list so concurrent readers never observe freed memory (#169).
        cold.key_order.store(ko, .release);
        if (old_key_order) |ord| {
            if (old_uses_backing) {
                const a = old_backing_allocator.?;
                for (ord.items) |entry| if (entry.owned) a.free(entry.key);
                ord.deinit(a);
                a.destroy(ord);
            }
        }
    }

    /// Whether dense array index `i` is a hole (absent).
    pub fn isHole(self: *const Object, i: usize) bool {
        const elements_locked_45 = @constCast(self).lockElements();
        defer @constCast(self).unlockElements(elements_locked_45);
        return self.isHoleUnlocked(i);
    }

    /// Mark dense index `i` as a hole.
    pub fn markHole(self: *Object, arena: std.mem.Allocator, i: usize) std.mem.Allocator.Error!void {
        const elements_locked_46 = self.lockElements();
        defer self.unlockElements(elements_locked_46);
        try self.markHoleUnlocked(arena, i);
    }

    /// Clear the hole at index `i` (an assignment fills it).
    pub fn clearHole(self: *Object, i: usize) void {
        const elements_locked_47 = self.lockElements();
        defer self.unlockElements(elements_locked_47);
        self.clearHoleUnlocked(i);
    }

    pub fn isCallableObject(self: *const Object) bool {
        // ProxyCreate fixes a proxy's [[Call]] from IsCallable(target) when the
        // proxy is made, and `proxy_callable` records it, so a chain of any
        // depth answers in O(1). Walking the chain instead gave up after
        // 10,000 links and made every `new Proxy` cost its target's depth (#968).
        if (self.proxyHandler() != null or self.proxy_revoked) return self.behavior.proxy_callable;
        const o = self;
        return o.hostCallback() != null or o.native != null or
            (if (o.hostClassHooks()) |hooks| if (hooks.is_callable) |is_callable| is_callable(o) else false else false) or
            o.jsFunction() != null or o.errorCtor() != null or o.boundFunction() != null;
    }

    /// Own named property keys in insertion order (for `for-in` / enumeration).
    pub fn ownKeys(self: *const Object, arena: std.mem.Allocator) std.mem.Allocator.Error![]const []const u8 {
        return self.ownKeysWithScratch(arena, arena);
    }

    /// Own keys retain arena-backed result slices while transient membership
    /// indexes use separately freeable scratch backing.
    pub fn ownKeysWithScratch(self: *const Object, arena: std.mem.Allocator, scratch: std.mem.Allocator) std.mem.Allocator.Error![]const []const u8 {
        @constCast(self).lockProperties();
        defer @constCast(self).unlockProperties();
        return self.ownKeysUnlockedWithScratch(arena, scratch);
    }

    fn ownKeysUnlocked(self: *const Object, arena: std.mem.Allocator) std.mem.Allocator.Error![]const []const u8 {
        return self.ownKeysUnlockedWithScratch(arena, arena);
    }

    fn ownKeysUnlockedWithScratch(self: *const Object, arena: std.mem.Allocator, scratch: std.mem.Allocator) std.mem.Allocator.Error![]const []const u8 {
        return self.ownKeysUnlockedInto(arena, arena, scratch);
    }

    fn ownKeysUnlockedInto(
        self: *const Object,
        key_arena: std.mem.Allocator,
        result_alloc: std.mem.Allocator,
        scratch: std.mem.Allocator,
    ) std.mem.Allocator.Error![]const []const u8 {
        var insertion: std.ArrayListUnmanaged([]const u8) = .empty;
        defer insertion.deinit(scratch);
        const key_order = self.keyOrder();
        if (key_order) |ord| {
            // Creation order across data + accessor keys. Keep each present key's
            // LAST occurrence (a deleted-then-re-added key sorts to its new spot).
            // Index current liveness from the shape/accessor stores once. Walking
            // key_order backward then transitions each live spelling from pending
            // to emitted without a linear shape lookup per historical entry.
            const Membership = enum { absent, pending, emitted };
            var membership: ObjectNameMapUnmanaged(Membership) = .{};
            defer membership.deinit(scratch);
            var hash_context = self.installedNameHashContext();
            var shape = self.shape;
            while (shape) |sh| {
                if (sh.name) |name| {
                    const context = try self.scratchNameHashContext(&hash_context);
                    const entry = try membership.getOrPut(scratch, name, context);
                    if (!entry.found_existing) entry.value_ptr.* = if (sh.deleted) .absent else .pending;
                }
                shape = sh.parent;
            }
            if (self.accessorsMap()) |accessors| {
                var it = accessors.iterator();
                while (it.next()) |entry| {
                    const context = try self.scratchNameHashContext(&hash_context);
                    try membership.put(scratch, entry.key_ptr.*, .pending, context);
                }
            }
            var index = ord.items.len;
            while (index > 0) {
                index -= 1;
                const operation = ord.items[index];
                if (operation.deleted) continue;
                const k = operation.key;
                const state = membership.getPtr(hash_context, k) orelse continue;
                if (state.* != .pending) continue;
                state.* = .emitted;
                try insertion.append(scratch, k);
            }
            std.mem.reverse([]const u8, insertion.items);
            // Safety net: surface any current data slot or accessor that somehow
            // bypassed key_order, so no key is ever dropped (order best-effort).
            var s2 = self.shape;
            while (s2) |sh| {
                if (sh.name) |n| {
                    const state = membership.getPtr(hash_context, n).?;
                    if (state.* == .pending) {
                        state.* = .emitted;
                        try insertion.append(scratch, n);
                    }
                }
                s2 = sh.parent;
            }
            if (self.accessorsMap()) |m| {
                var it = m.iterator();
                while (it.next()) |entry| {
                    const k = entry.key_ptr.*;
                    const state = membership.getPtr(hash_context, k).?;
                    if (state.* == .pending) {
                        state.* = .emitted;
                        try insertion.append(scratch, k);
                    }
                }
            }
        } else {
            // No accessors ever added: the newest operation for each spelling
            // decides liveness; reversing the surviving additions restores the
            // creation order of the last add after any delete/re-add sequence.
            var seen: ObjectNameMapUnmanaged(void) = .{};
            defer seen.deinit(scratch);
            var hash_context = self.installedNameHashContext();
            var s = self.shape;
            while (s) |sh| {
                if (sh.name) |n| {
                    const context = try self.scratchNameHashContext(&hash_context);
                    const entry = try seen.getOrPut(scratch, n, context);
                    if (!entry.found_existing and !sh.deleted) try insertion.append(scratch, n);
                }
                s = sh.parent;
            }
            std.mem.reverse([]const u8, insertion.items); // chain is newest-first → insertion order
        }
        // OrdinaryOwnPropertyKeys order: canonical array-index keys ascending
        // first, then string keys in insertion order, then Symbol keys in
        // insertion order. Keep internal/private keys in the string bucket here:
        // public reflection filters them at the interpreter boundary, while
        // engine algorithms that call this low-level helper still need them.
        var indices: std.ArrayListUnmanaged([]const u8) = .empty;
        defer indices.deinit(scratch);
        var strings: std.ArrayListUnmanaged([]const u8) = .empty;
        defer strings.deinit(scratch);
        var symbols: std.ArrayListUnmanaged([]const u8) = .empty;
        defer symbols.deinit(scratch);
        for (insertion.items) |k| {
            // Shape names are Context-arena immutable, but key_order/accessor
            // names use individually reclaimable backing. A writer may compact
            // that history immediately after property_lock is released, so an
            // externally returned snapshot must own those bytes. This is the
            // same lock-scoped copy required by EnumerateObjectProperties; keep
            // the ordinary shape-only path zero-copy.
            const snapshot_key = if (key_order != null) try key_arena.dupe(u8, k) else k;
            if (canonicalIndex(snapshot_key) != null) {
                try indices.append(scratch, snapshot_key);
            } else if (isRealSymbolKey(snapshot_key)) {
                try symbols.append(scratch, snapshot_key);
            } else {
                try strings.append(scratch, snapshot_key);
            }
        }
        std.mem.sort([]const u8, indices.items, {}, struct {
            fn lt(_: void, x: []const u8, y: []const u8) bool {
                return canonicalIndex(x).? < canonicalIndex(y).?;
            }
        }.lt);
        const total = indices.items.len + strings.items.len + symbols.items.len;
        const out = try result_alloc.alloc([]const u8, total);
        var cursor: usize = 0;
        @memcpy(out[cursor..][0..indices.items.len], indices.items);
        cursor += indices.items.len;
        @memcpy(out[cursor..][0..strings.items.len], strings.items);
        cursor += strings.items.len;
        @memcpy(out[cursor..][0..symbols.items.len], symbols.items);
        return out;
    }

    /// Atomic view of the `attrs` map pointer. Hot fast-path guards read
    /// `attrs != null` off-lock while `setAttr` publishes the map under
    /// `lockProperties`; a peer thread's defineProperty then races those raw
    /// reads (Linux tsan-nogil-corpus). A monotonic atomic load is a plain `mov`
    /// (perf-neutral) that gives those unlocked readers a defined synchronization
    /// with the atomic publish in `setAttrUnlocked`. Map *contents* stay guarded
    /// by `lockProperties`.
    pub inline fn attrsMap(self: *const Object) ?*ObjectNameMapUnmanaged(PropAttr) {
        const cold = self.coldState() orelse return null;
        return @atomicLoad(?*ObjectNameMapUnmanaged(PropAttr), &cold.attrs, .acquire);
    }

    /// The attributes of own property `name` (all-true default if no override).
    pub fn getAttr(self: *const Object, name: []const u8) PropAttr {
        // Null is an atomically published complete state: no name can carry an
        // override before the map pointer is installed. A racing first
        // defineProperty may linearize on either side of this read, as allowed
        // for a JavaScript program race, without exposing mutable map storage.
        if (self.attrsMap() == null) return .{};
        @constCast(self).lockProperties();
        defer @constCast(self).unlockProperties();
        return self.getAttrUnlocked(name);
    }

    fn getAttrUnlocked(self: *const Object, name: []const u8) PropAttr {
        if (self.attrsMap()) |m| {
            if (m.get(self.installedNameHashContext(), name)) |a| return a;
        }
        return .{};
    }

    /// Record an attribute override for `name`.
    pub fn setAttr(self: *Object, arena: std.mem.Allocator, name: []const u8, a: PropAttr) std.mem.Allocator.Error!void {
        self.lockProperties();
        defer self.unlockProperties();
        try self.setAttrUnlocked(arena, name, a);
    }

    fn setAttrUnlocked(self: *Object, arena: std.mem.Allocator, name: []const u8, a: PropAttr) std.mem.Allocator.Error!void {
        _ = try self.setAttrUnlockedTracked(arena, name, a);
    }

    /// Install an attribute entry and return its previous value from the same
    /// exact hash lookup. Transactional descriptor publication uses this to
    /// restore OOM state without paying a second membership probe on every
    /// successful built-in installation.
    fn setAttrUnlockedTracked(self: *Object, arena: std.mem.Allocator, name: []const u8, a: PropAttr) std.mem.Allocator.Error!?PropAttr {
        const cold = try self.ensureCold(arena);
        if (self.attrsMap()) |current| if (current.isShared()) {
            // Leave the preset's existing value in place when it already
            // matches, so redefining a function's `length` keeps sharing it.
            if (current.get(null, name)) |existing| if (std.meta.eql(existing, a)) return existing;
            try self.unshareAttrsUnlocked(arena, cold, current);
        };
        const alloc = try self.attrsAllocator(arena);
        var created_map = false;
        if (self.attrsMap() == null) {
            const m = try alloc.create(ObjectNameMapUnmanaged(PropAttr));
            m.* = .{};
            // Publish the map pointer atomically so off-lock `attrsMap()` readers
            // (fast-path guards) synchronize with it; content stays under the lock.
            @atomicStore(?*ObjectNameMapUnmanaged(PropAttr), &cold.attrs, m, .release);
            created_map = true;
        }
        const attrs = self.attrsMap().?;
        errdefer if (created_map) {
            @atomicStore(?*ObjectNameMapUnmanaged(PropAttr), &cold.attrs, null, .release);
            attrs.deinit(alloc);
            alloc.destroy(attrs);
        };
        if (attrs.getPtr(self.installedNameHashContext(), name)) |value_ptr| {
            const previous = value_ptr.*;
            value_ptr.* = a;
            return previous;
        }
        const hash_context = try self.candidateNameHashContext();
        const owned_name = try alloc.dupe(u8, name);
        errdefer alloc.free(owned_name);
        const gop = try attrs.getOrPut(alloc, owned_name, hash_context);
        std.debug.assert(!gop.found_existing); // property_lock excludes a competing insert
        gop.key_ptr.* = owned_name;
        gop.value_ptr.* = a;
        self.publishNameHashContext(hash_context);
        return null;
    }

    fn deleteAttrUnlocked(self: *Object, name: []const u8) void {
        const m = self.attrsMap() orelse return;
        if (m.isShared()) {
            // Step to the preset without `name`; a shared table is never
            // written, and this path must not allocate.
            var bits: u2 = @intFromEnum(sharedPropAttrsKind(m));
            if (std.mem.eql(u8, name, "length")) bits &= ~@as(u2, 1) else if (std.mem.eql(u8, name, "name")) bits &= ~@as(u2, 2) else return;
            const next: ?*ObjectNameMapUnmanaged(PropAttr) = if (bits == 0) null else sharedPropAttrs(@enumFromInt(bits));
            @atomicStore(?*ObjectNameMapUnmanaged(PropAttr), &self.coldState().?.attrs, next, .release);
            return;
        }
        if (m.fetchRemove(self.installedNameHashContext(), name)) |removed| {
            if (self.activeBackingAllocator("attrs")) |allocator| allocator.free(removed.key);
        }
    }

    /// Replace a shared attribute preset with a private copy the Object owns,
    /// before the first write that differs from it. The copy is complete
    /// before its pointer is published, so OOM leaves the preset in place.
    fn unshareAttrsUnlocked(self: *Object, arena: std.mem.Allocator, cold: *ObjectColdState, shared: *ObjectNameMapUnmanaged(PropAttr)) std.mem.Allocator.Error!void {
        const alloc = try self.attrsAllocator(arena);
        const hash_context = try self.candidateNameHashContext();
        const copy = try alloc.create(ObjectNameMapUnmanaged(PropAttr));
        copy.* = .{};
        errdefer {
            var keys = copy.keyIterator();
            while (keys.next()) |key| alloc.free(key.*);
            copy.deinit(alloc);
            alloc.destroy(copy);
        }
        var entries = shared.iterator();
        while (entries.next()) |entry| {
            const owned_name = try alloc.dupe(u8, entry.key_ptr.*);
            copy.put(alloc, owned_name, entry.value_ptr.*, hash_context) catch |err| {
                alloc.free(owned_name);
                return err;
            };
        }
        self.publishNameHashContext(hash_context);
        @atomicStore(?*ObjectNameMapUnmanaged(PropAttr), &cold.attrs, copy, .release);
    }

    /// Give a fresh function object the shared `length`/`name` attribute
    /// preset instead of building its own table. False means the Object
    /// already has attribute storage and the caller must use `setOwnWithAttr`.
    pub fn adoptSharedFunctionAttrs(self: *Object, arena: std.mem.Allocator) std.mem.Allocator.Error!bool {
        self.lockProperties();
        defer self.unlockProperties();
        const cold = try self.ensureCold(arena);
        if (self.attrsMap() != null) return false;
        @atomicStore(?*ObjectNameMapUnmanaged(PropAttr), &cold.attrs, sharedPropAttrs(.length_name), .release);
        return true;
    }

    /// Undo `adoptSharedFunctionAttrs` when installing the properties failed.
    pub fn dropSharedFunctionAttrs(self: *Object) void {
        self.lockProperties();
        defer self.unlockProperties();
        const map = self.attrsMap() orelse return;
        if (map.isShared()) @atomicStore(?*ObjectNameMapUnmanaged(PropAttr), &self.coldState().?.attrs, null, .release);
    }

    /// Own named data + accessor keys whose [[Enumerable]] is true, in insertion
    /// order (for `Object.keys`/`values`/`entries`, `for-in`, JSON).
    pub fn enumerableKeys(self: *const Object, arena: std.mem.Allocator) std.mem.Allocator.Error![]const []const u8 {
        const scratch = if (gc_runtime.activeObjectBacking()) |state| state.allocator else arena;
        return self.enumerableKeysWithScratch(arena, scratch);
    }

    pub fn enumerableKeysWithScratch(
        self: *const Object,
        arena: std.mem.Allocator,
        scratch: std.mem.Allocator,
    ) std.mem.Allocator.Error![]const []const u8 {
        @constCast(self).lockProperties();
        defer @constCast(self).unlockProperties();
        const all_keys = try self.ownKeysUnlockedInto(arena, scratch, scratch);
        defer scratch.free(all_keys);
        var filtered: std.ArrayListUnmanaged([]const u8) = .empty;
        defer filtered.deinit(scratch);
        try filtered.ensureTotalCapacity(scratch, all_keys.len);
        for (all_keys) |k| {
            if (isRealSymbolKey(k) or isHiddenInternalKey(k) or isPrivateKey(k)) continue;
            if (self.getAttrUnlocked(k).enumerable) filtered.appendAssumeCapacity(k);
        }
        const out = try arena.alloc([]const u8, filtered.items.len);
        @memcpy(out, filtered.items);
        return out;
    }

    /// Whether this object carries the private brand `name`. Guarded by
    /// `property_lock` like every other named-metadata map: under `parallel_js`
    /// the same shared object can be branded (e.g. a class object's static
    /// brand, or `this` during construction) on one thread while another reads
    /// the brand set — an unsynchronized `StringHashMap` grow vs lookup corrupts
    /// the table (observed as an infinite grow-recursion). Uncontended in GIL
    /// mode (one tryLock, like `getOwn`).
    pub fn hasPrivateBrand(self: *const Object, name: []const u8) bool {
        @constCast(self).lockProperties();
        defer @constCast(self).unlockProperties();
        const m = self.privateBrands() orelse return false;
        return m.contains(self.installedNameHashContext(), name);
    }

    /// Brand this object with the private name `name` (PrivateFieldAdd /
    /// PrivateMethodOrAccessorAdd record-keeping). Funneled through
    /// `property_lock` (see `hasPrivateBrand`) so concurrent brand-adds on a
    /// shared object can't race the lazy-init or the `StringHashMap` grow.
    /// Copies `name` into the object's backing allocator so a branded instance
    /// remains valid after its declaring class's code arena is collected.
    pub fn addPrivateBrand(self: *Object, arena: std.mem.Allocator, name: []const u8) std.mem.Allocator.Error!void {
        self.lockProperties();
        defer self.unlockProperties();
        const cold = try self.ensureCold(arena);
        const alloc = try self.accessorsAllocator(arena);
        if (cold.private_brands == null) {
            cold.private_brands = try alloc.create(ObjectNameMapUnmanaged(void));
            cold.private_brands.?.* = .{};
        }
        if (cold.private_brands.?.contains(self.installedNameHashContext(), name)) return;
        const hash_context = try self.candidateNameHashContext();
        const owned_name = try alloc.dupe(u8, name);
        errdefer alloc.free(owned_name);
        try cold.private_brands.?.put(alloc, owned_name, {}, hash_context);
        self.publishNameHashContext(hash_context);
    }

    pub fn getPrivateElement(self: *const Object, name: []const u8) ?PrivateElement {
        @constCast(self).lockProperties();
        defer @constCast(self).unlockProperties();
        const m = self.privateElements() orelse return null;
        return m.get(self.installedNameHashContext(), name);
    }

    pub fn setPrivateField(self: *Object, arena: std.mem.Allocator, name: []const u8, v: Value) std.mem.Allocator.Error!void {
        self.lockProperties();
        defer self.unlockProperties();
        try self.putPrivateElementUnlocked(arena, name, .{ .field = v });
    }

    pub fn setPrivateMethod(self: *Object, arena: std.mem.Allocator, name: []const u8, v: Value) std.mem.Allocator.Error!void {
        self.lockProperties();
        defer self.unlockProperties();
        try self.putPrivateElementUnlocked(arena, name, .{ .method = v });
    }

    pub fn setPrivateAccessor(self: *Object, arena: std.mem.Allocator, name: []const u8, get: ?Value, set: ?Value) std.mem.Allocator.Error!void {
        self.lockProperties();
        defer self.unlockProperties();
        const cold = try self.ensureCold(arena);
        const alloc = try self.accessorsAllocator(arena);
        if (cold.private_elements == null) {
            cold.private_elements = try alloc.create(ObjectNameMapUnmanaged(PrivateElement));
            cold.private_elements.?.* = .{};
        }
        const elements = cold.private_elements.?;
        if (elements.getPtr(self.installedNameHashContext(), name)) |existing| {
            switch (existing.*) {
                .accessor => |*acc| {
                    if (get) |g| {
                        gcBarrier(self, g);
                        acc.get = g;
                    }
                    if (set) |s| {
                        gcBarrier(self, s);
                        acc.set = s;
                    }
                    return;
                },
                else => {},
            }
            if (get) |g| gcBarrier(self, g);
            if (set) |s| gcBarrier(self, s);
            existing.* = .{ .accessor = .{ .get = get, .set = set } };
            return;
        }
        const hash_context = try self.candidateNameHashContext();
        const owned_name = try alloc.dupe(u8, name);
        errdefer alloc.free(owned_name);
        try elements.ensureUnusedCapacity(alloc, 1, hash_context);
        if (get) |g| gcBarrier(self, g);
        if (set) |s| gcBarrier(self, s);
        elements.putAssumeCapacity(owned_name, .{ .accessor = .{ .get = get, .set = set } }, hash_context);
        self.publishNameHashContext(hash_context);
    }

    fn putPrivateElementUnlocked(self: *Object, arena: std.mem.Allocator, name: []const u8, elem: PrivateElement) std.mem.Allocator.Error!void {
        const cold = try self.ensureCold(arena);
        const alloc = try self.accessorsAllocator(arena);
        if (cold.private_elements == null) {
            cold.private_elements = try alloc.create(ObjectNameMapUnmanaged(PrivateElement));
            cold.private_elements.?.* = .{};
        }
        const elements = cold.private_elements.?;
        if (elements.getPtr(self.installedNameHashContext(), name)) |existing| {
            switch (elem) {
                .field => |v| gcBarrier(self, v),
                .method => |v| gcBarrier(self, v),
                .accessor => |acc| {
                    if (acc.get) |g| gcBarrier(self, g);
                    if (acc.set) |s| gcBarrier(self, s);
                },
            }
            existing.* = elem;
            return;
        }
        const hash_context = try self.candidateNameHashContext();
        const owned_name = try alloc.dupe(u8, name);
        errdefer alloc.free(owned_name);
        try elements.ensureUnusedCapacity(alloc, 1, hash_context);
        switch (elem) {
            .field => |v| gcBarrier(self, v),
            .method => |v| gcBarrier(self, v),
            .accessor => |acc| {
                if (acc.get) |g| gcBarrier(self, g);
                if (acc.set) |s| gcBarrier(self, s);
            },
        }
        elements.putAssumeCapacity(owned_name, elem, hash_context);
        self.publishNameHashContext(hash_context);
    }

    /// An own accessor (get/set) property, if present.
    pub fn getAccessor(self: *const Object, name: []const u8) ?Accessor {
        return self.accessorSnapshot(name);
    }

    fn getAccessorUnlocked(self: *const Object, name: []const u8) ?Accessor {
        const m = self.accessorsMap() orelse return null;
        return m.get(self.installedNameHashContext(), name);
    }

    /// Publish a lazily allocated descriptor cell only if the accessor still
    /// has the getter/setter snapshot used to build it. Repeated traversals then
    /// observe JSC's stable GetterSetter cell identity.
    pub fn installAccessorDescriptorCell(
        self: *Object,
        name: []const u8,
        getter: ?Value,
        setter: ?Value,
        candidate: *Object,
    ) ?*Object {
        self.lockProperties();
        defer self.unlockProperties();
        const cold = self.coldState() orelse return null;
        const accessors = cold.accessors.load(.acquire) orelse return null;
        beginAccessorWrite(cold);
        defer endAccessorWrite(cold);
        const accessor = accessors.getPtr(self.installedNameHashContext(), name) orelse return null;
        const same_optional = struct {
            fn f(left: ?Value, right: ?Value) bool {
                if (left == null or right == null) return left == null and right == null;
                return left.?.bits == right.?.bits;
            }
        }.f;
        if (!same_optional(accessor.get, getter) or !same_optional(accessor.set, setter)) return null;
        if (accessor.descriptor_cell) |existing| return existing;
        gcBarrier(self, Value.obj(candidate));
        accessor.descriptor_cell = candidate;
        return candidate;
    }

    pub fn customAccessorDescriptorCell(self: *const Object, name: []const u8) ?*Object {
        @constCast(self).lockProperties();
        defer @constCast(self).unlockProperties();
        const owner = self.cApiObjectOwner() orelse return null;
        return owner.custom_accessor_cells.get(self.installedNameHashContext(), name);
    }

    pub fn installCustomAccessorDescriptorCell(
        self: *Object,
        name: []const u8,
        candidate: *Object,
    ) std.mem.Allocator.Error!*Object {
        self.lockProperties();
        defer self.unlockProperties();
        const owner = self.cApiObjectOwner() orelse return error.OutOfMemory;
        if (owner.custom_accessor_cells.get(self.installedNameHashContext(), name)) |existing| return existing;
        const hash_context = try self.candidateNameHashContext();
        const owned_name = try owner.allocator.dupe(u8, name);
        errdefer owner.allocator.free(owned_name);
        // Reserve capacity BEFORE firing `gcBarrier` so an OOM-triggered GC
        // during map growth cannot promote `self` after the barrier ran (#143).
        try owner.custom_accessor_cells.ensureUnusedCapacity(owner.allocator, 1, hash_context);
        gcBarrier(self, Value.obj(candidate));
        owner.custom_accessor_cells.putAssumeCapacity(owned_name, candidate, hash_context);
        self.publishNameHashContext(hash_context);
        return candidate;
    }

    /// Snapshot this object's own accessor keys (dup'd into `arena`) under
    /// `property_lock`. Callers that need to iterate accessor keys while also
    /// mutating the object (e.g. `seal`/`freeze`, which `setAttr` each key) must
    /// use this rather than iterating the live `accessors` map: under
    /// `parallel_js` a peer's concurrent `setAccessor` can grow (reallocate) the
    /// `StringHashMap` mid-iteration, corrupting it (the "grow vs lookup" panic).
    /// The snapshot is stable; the subsequent per-key work re-locks via the
    /// `getAttr`/`setAttr` accessors.
    pub fn accessorKeysSnapshot(self: *const Object, arena: std.mem.Allocator) std.mem.Allocator.Error![]const []const u8 {
        @constCast(self).lockProperties();
        defer @constCast(self).unlockProperties();
        const m = self.accessorsMap() orelse return &.{};
        var list: std.ArrayListUnmanaged([]const u8) = .empty;
        try list.ensureTotalCapacityPrecise(arena, m.count());
        var it = m.iterator();
        while (it.next()) |e| list.appendAssumeCapacity(try arena.dupe(u8, e.key_ptr.*));
        return list.items;
    }

    /// Define/merge an own accessor (get and/or set). Promotes the name to an
    /// accessor property.
    pub fn setAccessor(self: *Object, arena: std.mem.Allocator, name: []const u8, get: ?Value, set: ?Value) std.mem.Allocator.Error!void {
        self.lockProperties();
        defer self.unlockProperties();
        const cold = try self.ensureCold(arena);
        beginAccessorWrite(cold);
        defer endAccessorWrite(cold);
        const alloc = try self.accessorsAllocator(arena);
        var created_map = false;
        if (self.accessorsMap() == null) {
            const nm = try alloc.create(ObjectNameMapUnmanaged(Accessor));
            nm.* = .{};
            cold.accessors.store(nm, .release);
            created_map = true;
        }
        const accessors = self.accessorsMap().?;
        errdefer if (created_map) {
            cold.accessors.store(null, .release);
            accessors.deinit(alloc);
            alloc.destroy(accessors);
        };
        var inserted = false;
        const value_ptr = if (accessors.getPtr(self.installedNameHashContext(), name)) |existing_ptr| blk: {
            if (cold.key_order_pending_conversions > 0) {
                if (self.keyOrder()) |order| {
                    if (!keyOrderNeedsAdd(order, name)) cold.key_order_pending_conversions -= 1;
                }
            }
            break :blk existing_ptr;
        } else entry: {
            // Prepare every fallible creation-order write before publishing the
            // accessor entry. A failed multi-store insertion therefore leaves
            // neither semantic metadata nor the Object's shared hash context.
            try self.ensureKeyOrderUnlocked(arena);
            const order = self.keyOrder().?;
            const cold_state = self.coldState().?;
            const consumed_conversion = cold_state.key_order_pending_conversions > 0;
            const needs_add = if (consumed_conversion)
                keyOrderNeedsAdd(order, name)
            else
                self.shape == null or self.shape.?.lookup(name) == null;
            var pending_order_key: ?[]u8 = null;
            var pending_order_allocator: ?std.mem.Allocator = null;
            defer if (pending_order_key) |owned| pending_order_allocator.?.free(owned);
            if (needs_add) {
                const order_alloc = try self.keyOrderAllocator(arena);
                const owned = try order_alloc.dupe(u8, name);
                order.ensureUnusedCapacity(order_alloc, 1) catch |err| {
                    order_alloc.free(owned);
                    return err;
                };
                pending_order_key = owned;
                pending_order_allocator = order_alloc;
            }
            const hash_context = try self.candidateNameHashContext();
            const owned_name = try alloc.dupe(u8, name);
            errdefer alloc.free(owned_name);
            const gop = try accessors.getOrPut(alloc, owned_name, hash_context);
            std.debug.assert(!gop.found_existing); // property_lock excludes a competing insert
            gop.key_ptr.* = owned_name;
            gop.value_ptr.* = .{};
            self.publishNameHashContext(hash_context);
            if (pending_order_key) |owned| {
                order.appendAssumeCapacity(.{ .key = owned });
                pending_order_key = null;
            } else if (consumed_conversion and cold_state.key_order_pending_conversions > 0) {
                cold_state.key_order_pending_conversions -= 1;
            }
            inserted = true;
            break :entry gop.value_ptr;
        };
        if (inserted) {
            if (canonicalIndex(name) != null) {
                self.has_indexed_property.store(true, .monotonic);
                self.indexed_own_seen.store(true, .release);
            }
        }
        if (get) |g| {
            gcBarrier(self, g);
            value_ptr.get = g;
            value_ptr.descriptor_cell = null;
        }
        if (set) |s| {
            gcBarrier(self, s);
            value_ptr.set = s;
            value_ptr.descriptor_cell = null;
        }
    }

    /// Append `name` to `key_order` unless it's already recorded — so converting
    /// a property between data and accessor keeps its original creation position
    /// (only a brand-new key extends the order).
    fn recordKeyOrder(self: *Object, arena: std.mem.Allocator, name: []const u8) std.mem.Allocator.Error!void {
        self.lockProperties();
        defer self.unlockProperties();
        try self.recordKeyOrderUnlocked(arena, name);
    }

    fn recordKeyOrderUnlocked(self: *Object, arena: std.mem.Allocator, name: []const u8) std.mem.Allocator.Error!void {
        const ko = self.keyOrder() orelse return;
        if (!keyOrderNeedsAdd(ko, name)) return;
        const alloc = try self.keyOrderAllocator(arena);
        try appendOwnedKeyOrder(ko, alloc, name, false);
    }

    /// Lazily build `key_order`, seeding it with the current data keys in
    /// insertion order (the order the shape chain already encodes).
    fn ensureKeyOrder(self: *Object, arena: std.mem.Allocator) std.mem.Allocator.Error!void {
        self.lockProperties();
        defer self.unlockProperties();
        try self.ensureKeyOrderUnlocked(arena);
    }

    fn ensureKeyOrderUnlocked(self: *Object, arena: std.mem.Allocator) std.mem.Allocator.Error!void {
        if (self.keyOrder() != null) return;
        const cold = try self.ensureCold(arena);
        const backing = self.backingForTracked(arena, "key_order");
        const alloc = backing.allocator;
        errdefer if (backing.activated) self.deactivateBacking("key_order");
        const ko = try alloc.create(std.ArrayListUnmanaged(KeyOrderEntry));
        ko.* = .empty;
        errdefer {
            for (ko.items) |entry| if (entry.owned) alloc.free(entry.key);
            ko.deinit(alloc);
            alloc.destroy(ko);
        }
        // A chain without delete operations names each key exactly once, so
        // its additions, oldest first, are already the insertion order. Only a
        // chain that deleted (and possibly re-added) a key needs the
        // newest-wins dedup below; seeding every accessor-bearing object
        // through a hash set made the first accessor cost a hash insertion per
        // existing property. A tombstone or re-add counts toward `depth` but
        // not `live_count`, so equality proves the chain never deleted.
        if (self.shape) |head| if (head.depth == head.live_count) {
            try ko.ensureTotalCapacityPrecise(alloc, head.live_count);
            ko.items.len = head.live_count;
            var index: usize = head.live_count;
            var cursor: ?*Shape = head;
            while (cursor) |sh| : (cursor = sh.parent) {
                const n = sh.name orelse continue;
                index -= 1;
                ko.items[index] = .{ .key = n, .deleted = false, .owned = false };
            }
            std.debug.assert(index == 0);
            cold.key_order.store(ko, .release);
            return;
        };
        var seed: std.ArrayListUnmanaged([]const u8) = .empty;
        defer seed.deinit(alloc);
        var seen: ObjectNameMapUnmanaged(void) = .{};
        defer seen.deinit(alloc);
        var hash_context = self.installedNameHashContext();
        var s = self.shape;
        while (s) |sh| {
            if (sh.name) |n| {
                const context = try self.scratchNameHashContext(&hash_context);
                const entry = try seen.getOrPut(alloc, n, context);
                if (!entry.found_existing and !sh.deleted) try seed.append(alloc, n);
            }
            s = sh.parent;
        }
        std.mem.reverse([]const u8, seed.items); // newest-first → insertion order
        for (seed.items) |n| try appendBorrowedKeyOrder(ko, alloc, n, false);
        cold.key_order.store(ko, .release);
    }

    /// Read an own named property, or null if absent. No allocation.
    pub fn getOwn(self: *const Object, name: []const u8) ?Value {
        const snapshot = self.getOwnSnapshot(name) orelse return null;
        return snapshot.value;
    }

    pub const OwnPropertySnapshot = struct {
        value: Value,
        shape: *Shape,
        slot: u32,
    };

    /// One coherent snapshot of an ordinary named descriptor. Interpreter
    /// [[Get]]/[[Set]] paths need accessor/data/attribute state from the same
    /// object; probing each map separately can combine states from different
    /// concurrent mutations. Shared realms serialize the mutable data state;
    /// single-owner realms use the same representation checks without a mutex.
    pub const NamedOwnPropertySnapshot = union(enum) {
        absent,
        data: struct {
            value: Value,
            shape: *Shape,
            slot: u32,
            attr: PropAttr,
        },
        accessor: Accessor,
    };

    pub const IndexedOwnPropertySnapshot = union(enum) {
        absent,
        data: Value,
        accessor,
    };

    /// Snapshot one indexed own property across the named and dense Array
    /// representations. The indexed transaction prevents an accessor/data
    /// conversion from exposing a mixed result to shared-realm fast paths.
    pub fn indexedOwnPropertySnapshot(self: *const Object, name: []const u8, index: usize) IndexedOwnPropertySnapshot {
        const indexed_locked = element_locks_enabled.load(.acquire);
        if (indexed_locked) @constCast(self).lockIndexedProperty();
        defer if (indexed_locked) @constCast(self).unlockIndexedProperty();
        switch (self.namedOwnPropertySnapshot(name)) {
            .data => |own| return .{ .data = own.value },
            .accessor => return .accessor,
            .absent => {},
        }
        // Ordinary objects may use elements for collection backing storage;
        // only Array exotic [[GetOwnProperty]] exposes it as indexed data.
        if (self.is_array) if (self.denseElement(index)) |element| return .{ .data = element };
        return .absent;
    }

    /// null means absent; true means writable data; false leaves an accessor
    /// or readonly descriptor on canonical Set. Keep attributes and presence
    /// in the indexed -> property -> element lock order used for publication.
    pub fn indexedOwnDataWritableSnapshot(self: *const Object, name: []const u8, index: usize) ?bool {
        const indexed_locked = element_locks_enabled.load(.acquire);
        if (indexed_locked) @constCast(self).lockIndexedProperty();
        defer if (indexed_locked) @constCast(self).unlockIndexedProperty();
        @constCast(self).lockPropertiesFor(.named_snapshot);
        defer @constCast(self).unlockProperties();
        if (self.getAccessorUnlocked(name) != null) return false;
        if (self.shape) |shape| if ((@constCast(shape)).lookup(name) != null)
            return self.getAttrUnlocked(name).writable;
        if (self.is_array and self.denseElementPresent(index))
            return self.getAttrUnlocked(name).writable;
        return null;
    }

    /// One insertion-ordered key from an all-data Shape, carrying the exact
    /// slot that Shape assigned it. The Shape is immutable; callers must still
    /// revalidate that the Object publishes this same Shape before loading the
    /// mutable slot value.
    pub const StableOwnDataKey = struct {
        name: []const u8,
        shape: *Shape,
        slot: u32,
    };

    /// Whether this object can reuse an insertion-ordered stable-key snapshot
    /// previously built for `expected_shape`. Shape transitions are immutable,
    /// but accessor/attribute/delete-order metadata belongs to each Object and
    /// must be rejected under the same property lock as a fresh snapshot.
    pub fn hasStableOwnDataKeysShape(self: *const Object, expected_shape: *Shape) bool {
        const properties_locked = self.lockPropertySnapshot();
        defer self.unlockPropertySnapshot(properties_locked);
        if (self.accessorsMap() != null or self.attrsMap() != null or self.keyOrder() != null) return false;
        const shape = self.shape orelse return false;
        return shape == expected_shape and shape.depth == shape.count and shape.live_count == shape.count;
    }

    /// Snapshot the simple ordinary-own-key case without rebuilding a name
    /// index. A null result asks the caller to use full OrdinaryOwnPropertyKeys:
    /// accessors, descriptor attributes, delete/re-add history, and canonical
    /// indices all need its richer ordering/filtering machinery.
    pub fn stableOwnDataKeysSnapshot(
        self: *const Object,
        allocator: std.mem.Allocator,
    ) std.mem.Allocator.Error!?[]const StableOwnDataKey {
        const properties_locked = self.lockPropertySnapshot();
        defer self.unlockPropertySnapshot(properties_locked);
        if (self.accessorsMap() != null or self.attrsMap() != null or self.keyOrder() != null) return null;
        const shape = self.shape orelse return &.{};
        if (shape.depth != shape.count or shape.live_count != shape.count) return null;

        // Validate before allocating: a late canonical index must not spill a
        // large rejected snapshot from the Stringifier's stack-first arena.
        var cursor: ?*Shape = shape;
        var key_count: usize = 0;
        while (cursor) |operation| : (cursor = operation.parent) {
            const name = operation.name orelse continue;
            if (operation.deleted or canonicalIndex(name) != null) return null;
            key_count += 1;
        }
        if (key_count != @as(usize, shape.live_count)) return null;

        var keys: std.ArrayListUnmanaged(StableOwnDataKey) = .empty;
        try keys.ensureTotalCapacityPrecise(allocator, key_count);
        cursor = shape;
        while (cursor) |operation| : (cursor = operation.parent) {
            const name = operation.name orelse continue;
            keys.appendAssumeCapacity(.{ .name = name, .shape = shape, .slot = operation.slot });
        }
        std.mem.reverse(StableOwnDataKey, keys.items);
        return keys.items;
    }

    /// Read the current value at a previously snapshotted Shape/slot. A null
    /// result is not a missing JavaScript value; it means representation changed
    /// and the caller must perform ordinary [[Get]]. Value.undef remains a
    /// present optional payload.
    pub fn valueAtStableOwnDataKey(self: *const Object, key: StableOwnDataKey) ?Value {
        const properties_locked = self.lockPropertySnapshot();
        defer self.unlockPropertySnapshot(properties_locked);
        if (self.shape != key.shape or self.getAccessorUnlocked(key.name) != null) return null;
        const slots = self.slotsItems();
        const slot: usize = key.slot;
        if (slot >= slots.len) return null;
        return slots[slot];
    }

    pub fn namedOwnPropertySnapshot(self: *const Object, name: []const u8) NamedOwnPropertySnapshot {
        // An exact accessor-map snapshot and a miss in the acquire-published
        // immutable Shape are a complete absent descriptor even when this
        // object has unrelated accessors. A concurrent insertion may linearize
        // after either observation. Once an object can be observed concurrently,
        // present data state still takes `property_lock` before touching mutable
        // storage; single-owner realms need only the same representation checks.
        if (self.accessorSnapshot(name)) |accessor| return .{ .accessor = accessor };
        var observed_shape: ?*Shape = null;
        var observed_slot: ?u32 = null;
        const published = @atomicLoad(?*Shape, &self.shape, .acquire) orelse return .absent;
        const published_slot = (@constCast(published)).lookup(name) orelse return .absent;
        observed_shape = published;
        observed_slot = published_slot;
        const properties_locked = self.lockPropertySnapshot();
        defer self.unlockPropertySnapshot(properties_locked);
        if (self.getAccessorUnlocked(name)) |accessor| {
            return .{ .accessor = accessor };
        }
        const shape = self.shape orelse return .absent;
        const slot = if (shape == observed_shape)
            observed_slot.?
        else
            (@constCast(shape)).lookup(name) orelse return .absent;
        return .{ .data = .{
            .value = self.slotsItems()[slot],
            .shape = shape,
            .slot = slot,
            .attr = self.getAttrUnlocked(name),
        } };
    }

    pub const NamedOwnGetSnapshot = union(enum) {
        absent,
        data: struct {
            value: Value,
            shape: *Shape,
            slot: u32,
        },
        accessor: Accessor,
    };

    /// The own-property step of ordinary [[Get]]. An isolated realm reads the
    /// accessor map and Shape directly (its only writer is the running
    /// mutator), skips the attribute map [[Get]] never consults, and probes
    /// accessors only when the map's bloom admits `name`. `name_bits` caches
    /// `nameBloomBits(name)` across one prototype walk (0 = not yet computed).
    /// Shared realms use the bloom-gated accessor reader and skip `getAttrUnlocked`.
    pub fn namedOwnGetSnapshot(self: *const Object, name: []const u8, name_bits: *u64) NamedOwnGetSnapshot {
        if (property_snapshot_locks_enabled.load(.monotonic)) {
            if (self.accessorSnapshotWithBloom(name, name_bits)) |accessor| return .{ .accessor = accessor };
            const published = @atomicLoad(?*Shape, &self.shape, .acquire) orelse return .absent;
            const published_slot = (@constCast(published)).lookup(name) orelse return .absent;
            @constCast(self).lockPropertiesFor(.named_snapshot);
            defer @constCast(self).unlockProperties();
            if (self.accessorsMap()) |accessors| {
                if (name_bits.* == 0) name_bits.* = nameBloomBits(name);
                if (accessors.mayContain(name_bits.*)) {
                    if (accessors.get(self.installedNameHashContext(), name)) |accessor| return .{ .accessor = accessor };
                }
            }
            const shape = self.shape orelse return .absent;
            const slot = if (shape == published)
                published_slot
            else
                (@constCast(shape)).lookup(name) orelse return .absent;
            return .{ .data = .{
                .value = self.slotsItems()[slot],
                .shape = shape,
                .slot = slot,
            } };
        }
        if (self.accessorsMap()) |accessors| {
            if (name_bits.* == 0) name_bits.* = nameBloomBits(name);
            if (accessors.mayContain(name_bits.*)) {
                if (accessors.get(self.installedNameHashContext(), name)) |accessor| return .{ .accessor = accessor };
            }
        }
        const shape = self.shape orelse return .absent;
        const slot = shape.lookup(name) orelse return .absent;
        return .{ .data = .{ .value = self.slotsItems()[slot], .shape = shape, .slot = slot } };
    }

    /// Snapshot a compile-time-classified set of ordinary named data properties
    /// as one logical read. `false` means either a requested name is an accessor
    /// or the Shape is too deep for the bounded scan, so a caller that must
    /// preserve getter ordering has to use ordinary [[Get]].
    ///
    /// The all-absent path remains lock-free: immutable Shape publication and
    /// the accessor reader gate give it a valid linearization point. Once any
    /// data slot is present, one property-lock transaction revalidates the
    /// Shape before copying values, avoiding a torn multi-name snapshot and one
    /// lock acquisition per present field in shared realms.
    pub fn classifiedOwnDataValuesSnapshot(
        self: *const Object,
        comptime field_count: usize,
        comptime classify: anytype,
        out: *[field_count]?Value,
    ) bool {
        @memset(out, null);

        if (self.coldState()) |cold| if (cold.accessors.load(.acquire)) |accessors| {
            beginAccessorRead(cold);
            defer endAccessorRead(cold);
            var iterator = accessors.iterator();
            while (iterator.next()) |entry| if (classify(entry.key_ptr.*) != null) return false;
        };

        const published = @atomicLoad(?*Shape, &self.shape, .acquire) orelse return true;
        var states: [field_count]Shape.LookupState = undefined;
        if (!published.classifiedLookupStatesShallow(field_count, classify, &states)) return false;
        var any_data = false;
        for (states) |state| {
            if (state == .present) any_data = true;
        }
        if (!any_data) return true;

        @constCast(self).lockPropertiesFor(.named_snapshot);
        defer @constCast(self).unlockProperties();
        if (self.accessorsMap()) |accessors| {
            var iterator = accessors.iterator();
            while (iterator.next()) |entry| if (classify(entry.key_ptr.*) != null) return false;
        }
        const shape = self.shape orelse return true;
        if (!shape.classifiedLookupStatesShallow(field_count, classify, &states)) return false;
        const slots = self.slotsItems();
        for (states, out) |state, *slot_value| switch (state) {
            .present => |slot| slot_value.* = slots[slot],
            .absent, .deleted => {},
        };
        return true;
    }

    /// Read an own named property together with the immutable shape/slot pair
    /// that located it. In shared realms the whole observation belongs to one
    /// `property_lock` snapshot; rereading `shape` after `getOwn` returns would
    /// race a peer's transition and could publish a torn inherited IC record.
    pub fn getOwnSnapshot(self: *const Object, name: []const u8) ?OwnPropertySnapshot {
        @constCast(self).lockProperties();
        defer @constCast(self).unlockProperties();
        const shape = self.shape orelse return null;
        const slot = (@constCast(shape)).lookup(name) orelse return null;
        return .{ .value = self.slotsItems()[slot], .shape = shape, .slot = slot };
    }

    /// Snapshot the named-property shape under its publication lock. Shapes are
    /// immutable once installed, but the Object's pointer changes on every
    /// transition and therefore cannot be sampled concurrently as a plain read.
    pub fn shapeSnapshot(self: *const Object) ?*Shape {
        @constCast(self).lockProperties();
        defer @constCast(self).unlockProperties();
        return self.shape;
    }

    /// Publish a fully initialized immutable Shape pointer. The caller owns the
    /// fresh object exclusively or holds `property_lock`; slot/accessor writes
    /// that make a descriptor present must precede this release store.
    pub fn publishShapeUnlocked(self: *Object, shape: ?*Shape) void {
        @atomicStore(?*Shape, &self.shape, shape, .release);
    }

    pub fn getOwnUnlocked(self: *const Object, name: []const u8) ?Value {
        const sh = self.shape orelse return null;
        // `lookup` doesn't mutate; the const-cast keeps Object read-only here.
        const slot = (@constCast(sh)).lookup(name) orelse return null;
        return self.slotsItems()[slot];
    }

    /// Set an own named property, transitioning the shape and growing `slots`
    /// when the name is new. `root` is the Context's empty shape; `arena` backs
    /// the slot storage and shape tree.
    pub fn setOwn(self: *Object, arena: std.mem.Allocator, root: *Shape, name: []const u8, v: Value) std.mem.Allocator.Error!void {
        self.lockProperties();
        defer self.unlockProperties();
        try self.setOwnUnlocked(arena, root, name, v);
    }

    /// Set a data property while `self` is still unreachable from JavaScript or
    /// another worker. Shape transitions retain their own synchronization and
    /// `setOwnUnlocked` still performs the GC barrier plus release publication;
    /// only the unnecessary per-object mutex is omitted. The caller must stop
    /// using this entry point before publishing any path to the object.
    pub fn setOwnUnpublished(self: *Object, arena: std.mem.Allocator, root: *Shape, name: []const u8, v: Value) std.mem.Allocator.Error!void {
        try self.setOwnUnpublishedUnlocked(arena, root, name, v);
    }

    /// Publish one low-level data value and its final attributes as a single
    /// named-property transaction. This deliberately mirrors `setOwn` followed
    /// by `setAttr`; it is not OrdinarySet or DefineOwnProperty and therefore
    /// preserves the existing accessor/data coexistence behavior of those
    /// primitives. Attribute metadata is complete before the Shape release
    /// store makes a new data property visible. If Shape/slot preparation fails,
    /// restore the exact previous attribute entry before releasing the lock.
    pub fn setOwnWithAttr(
        self: *Object,
        arena: std.mem.Allocator,
        root: *Shape,
        name: []const u8,
        v: Value,
        attr: PropAttr,
    ) std.mem.Allocator.Error!void {
        self.lockProperties();
        defer self.unlockProperties();

        const had_hash_context = self.installedNameHashContext() != null;
        const previous_attr = try self.setAttrUnlockedTracked(arena, name, attr);
        errdefer {
            if (previous_attr) |previous| {
                // A shared preset was left untouched by an equal write.
                const attrs = self.attrsMap().?;
                if (!attrs.isShared()) attrs.getPtr(self.installedNameHashContext(), name).?.* = previous;
            } else {
                self.deleteAttrUnlocked(name);
            }
            // A copied shared preset keeps entries hashed with the new context.
            if (!had_hash_context and self.attrsMap().?.count() == 0) self.storageState().?.clearNamedHashContext();
        }
        try self.setOwnUnlocked(arena, root, name, v);
    }

    /// Publish one lazily-created internal data property, including its final
    /// attributes, under a single property snapshot. A racing creator receives
    /// the already-published value instead of replacing it. Attribute storage
    /// is prepared before the shape makes the property visible; OOM restores
    /// the exact prior attribute entry and first-context state.
    pub fn setOwnIfAbsentWithAttr(
        self: *Object,
        arena: std.mem.Allocator,
        root: *Shape,
        name: []const u8,
        v: Value,
        attr: PropAttr,
    ) std.mem.Allocator.Error!?Value {
        self.lockProperties();
        defer self.unlockProperties();
        if (self.getOwnUnlocked(name)) |existing| return existing;
        const had_hash_context = self.installedNameHashContext() != null;
        const previous_attr = try self.setAttrUnlockedTracked(arena, name, attr);
        errdefer {
            if (previous_attr) |previous| {
                // A shared preset was left untouched by an equal write.
                const attrs = self.attrsMap().?;
                if (!attrs.isShared()) attrs.getPtr(self.installedNameHashContext(), name).?.* = previous;
            } else {
                self.deleteAttrUnlocked(name);
            }
            // A copied shared preset keeps entries hashed with the new context.
            if (!had_hash_context and self.attrsMap().?.count() == 0) self.storageState().?.clearNamedHashContext();
        }
        try self.setOwnUnlocked(arena, root, name, v);
        return null;
    }

    pub fn setOwnUnlocked(self: *Object, arena: std.mem.Allocator, root: *Shape, name: []const u8, v: Value) std.mem.Allocator.Error!void {
        const base = self.shape orelse root;
        // A cached transition edge proves the name absent (or names the slot a
        // cached deletion removed) without walking the parent chain.
        const transition = switch (try base.planDataWrite(name)) {
            .present => |slot| {
                gcBarrier(self, v);
                self.slotsItems()[slot] = v;
                if (self.coldState()) |cold_state| {
                    if (cold_state.key_order_pending_conversions > 0) {
                        if (self.keyOrder()) |order| {
                            if (!keyOrderNeedsAdd(order, name)) {
                                cold_state.key_order_pending_conversions -= 1;
                                self.maybeCompactKeyOrderUnlocked(arena);
                            }
                        }
                    }
                }
                return;
            },
            .transition => |planned| planned,
        };
        const child = transition.shape;
        var pending_order_key: ?[]const u8 = null;
        var consumed_conversion = false;
        if (self.keyOrder()) |order| {
            const cold_state = self.coldState().?;
            const has_pending_conversion = cold_state.key_order_pending_conversions > 0;
            const should_append = if (has_pending_conversion)
                keyOrderNeedsAdd(order, name)
            else if (self.accessorsMap()) |acc|
                !acc.contains(self.installedNameHashContext(), name)
            else
                true;
            if (has_pending_conversion and !should_append) consumed_conversion = true;
            if (should_append) {
                const alloc = try self.keyOrderAllocator(arena);
                try order.ensureUnusedCapacity(alloc, 1);
                // `planDataWrite` either returns a child whose immutable
                // arena-owned operation name is `name`, or undoes an immediate
                // delete and returns its parent. In that undo case `base` is
                // the matching delete operation. Either slice outlives Object.
                pending_order_key = if (child.name) |stable|
                    if (std.mem.eql(u8, stable, name)) stable else base.name.?
                else
                    base.name.?;
                std.debug.assert(std.mem.eql(u8, pending_order_key.?, name));
            }
        }
        const target_slot = transition.slot;
        if (target_slot < self.slotsItems().len) {
            gcBarrier(self, v);
            self.slotsItems()[target_slot] = v;
        } else {
            try self.appendSlot(arena, v);
            gcBarrier(self, v);
        }
        self.publishShapeUnlocked(child);
        if (consumed_conversion) {
            if (self.coldState()) |cold_state| {
                if (cold_state.key_order_pending_conversions > 0)
                    cold_state.key_order_pending_conversions -= 1;
            }
        }
        if (canonicalIndex(name) != null) {
            self.has_indexed_property.store(true, .monotonic);
            self.indexed_own_seen.store(true, .release);
        }
        // A new data key on an accessor-bearing object records its creation order
        // (a data↔accessor conversion keeps its position; an explicit delete
        // operation makes a genuinely re-added key land at the end).
        if (pending_order_key) |stable| {
            self.keyOrder().?.appendAssumeCapacity(.{ .key = stable, .owned = false });
            pending_order_key = null;
        }
        self.maybeCompactKeyOrderUnlocked(arena);
    }

    fn setOwnUnpublishedUnlocked(self: *Object, arena: std.mem.Allocator, root: *Shape, name: []const u8, v: Value) std.mem.Allocator.Error!void {
        return self.setOwnUnlocked(arena, root, name, v);
    }

    pub const OrdinaryOwnDataSetResult = enum {
        blocked,
        created,
        updated,
    };

    /// Replace one existing writable named data property under a coherent
    /// descriptor snapshot. This never creates a property and never consumes
    /// an accessor, so callers can fall back to full OrdinarySet on `false`
    /// without having performed a partial mutation.
    pub fn replaceNamedOwnData(self: *Object, name: []const u8, v: Value) bool {
        self.lockPropertiesFor(.receiver_set);
        defer self.unlockProperties();
        if (self.getAccessorUnlocked(name) != null) return false;
        const shape = self.shape orelse return false;
        const slot = (@constCast(shape)).lookup(name) orelse return false;
        if (!self.getAttrUnlocked(name).writable) return false;
        gcBarrier(self, v);
        self.slotsItems()[slot] = v;
        return true;
    }

    /// Complete the receiver half of OrdinarySet under one property snapshot.
    /// The caller has already walked the prototype chain and proved that no
    /// inherited setter or non-writable descriptor intercepts the operation.
    /// Re-check the receiver because another mutator may have changed it during
    /// that walk, then validate and publish the data write without reopening the
    /// lock between [[GetOwnProperty]] and [[DefineOwnProperty]]. Shape-changing
    /// callers may use this only when no native artifact needs invalidation.
    /// Update an already-resolved writable own data slot while holding `property_lock`.
    /// Avoids repeating `shape.lookup` after the caller has already verified slot presence.
    pub inline fn writeExistingSlotUnlocked(self: *Object, slot: u32, v: Value) void {
        gcBarrier(self, v);
        self.slotsItems()[slot] = v;
    }

    pub fn setOrdinaryOwnData(
        self: *Object,
        arena: std.mem.Allocator,
        root: *Shape,
        name: []const u8,
        v: Value,
    ) std.mem.Allocator.Error!OrdinaryOwnDataSetResult {
        self.lockPropertiesFor(.receiver_set);
        defer self.unlockProperties();
        if (self.getAccessorUnlocked(name) != null) return .blocked;
        const state = (self.shape orelse root).lookupState(name);
        switch (state) {
            .present => |slot| {
                if (!self.getAttrUnlocked(name).writable) return .blocked;
                self.writeExistingSlotUnlocked(slot, v);
                return .updated;
            },
            .absent, .deleted => {
                if (!self.isExtensible()) return .blocked;
                try self.setOwnUnlocked(arena, root, name, v);
                return .created;
            },
        }
    }

    /// Create one distant Array index as a named own data property while the
    /// indexed, descriptor, and length representations form one transaction.
    /// Existing data/accessor properties, descriptor maps, nearby dense slots,
    /// and non-extensible receivers are refused without mutation.
    pub fn createSparseArrayOwnData(
        self: *Object,
        arena: std.mem.Allocator,
        root: *Shape,
        name: []const u8,
        index: usize,
        v: Value,
    ) std.mem.Allocator.Error!bool {
        const indexed_locked = element_locks_enabled.load(.acquire);
        if (indexed_locked) self.lockIndexedProperty();
        defer if (indexed_locked) self.unlockIndexedProperty();
        self.lockPropertiesFor(.receiver_set);
        defer self.unlockProperties();

        if (!self.is_array or self.is_arguments or self.accessorsMap() != null or
            self.attrsMap() != null or !self.isExtensible()) return false;
        const base = self.shape orelse root;
        switch (base.lookupState(name)) {
            .present => return false,
            .absent, .deleted => {},
        }

        const elements_locked_42 = self.lockElements();
        defer self.unlockElements(elements_locked_42);
        const dense_cap: usize = 1 << 24;
        if (index < dense_cap and index <= self.elementsItems().len + 1024) return false;

        // Array exotic [[DefineOwnProperty]] raises length only when the new
        // index reaches the old length. A descending sparse insertion must not
        // truncate the logical length published by an earlier insertion.
        try self.setArrayLengthFloorUnlocked(arena, @max(self.arrayLengthFloor(), index + 1));
        try self.setOwnUnlocked(arena, root, name, v);
        return true;
    }

    /// JSC's `putDirectOffset`: replace an existing shape slot without a
    /// property lookup or transition. The caller supplies a proven offset; an
    /// invalid offset is rejected instead of indexing uninitialized storage.
    pub fn putDirectOffset(self: *Object, offset: u32, v: Value) bool {
        self.lockProperties();
        defer self.unlockProperties();
        const slots = self.slotsItems();
        if (offset >= slots.len) return false;
        gcBarrier(self, v);
        @constCast(slots)[offset] = v;
        return true;
    }

    pub const AccessorDeleteResult = enum {
        absent,
        blocked,
        removed_continue,
        deleted,
    };

    pub fn deleteAccessorOwn(self: *Object, arena: std.mem.Allocator, key: []const u8) std.mem.Allocator.Error!AccessorDeleteResult {
        self.lockProperties();
        defer self.unlockProperties();
        return self.deleteAccessorOwnUnlocked(arena, key, false);
    }

    pub fn deleteAccessorOwnPreserveOrder(self: *Object, arena: std.mem.Allocator, key: []const u8) std.mem.Allocator.Error!AccessorDeleteResult {
        self.lockProperties();
        defer self.unlockProperties();
        return self.deleteAccessorOwnUnlocked(arena, key, true);
    }

    fn deleteAccessorOwnUnlocked(self: *Object, arena: std.mem.Allocator, key: []const u8, preserve_order: bool) std.mem.Allocator.Error!AccessorDeleteResult {
        const m = self.accessorsMap() orelse return .absent;
        const hash_context = self.installedNameHashContext();
        if (m.getPtr(hash_context, key) == null) return .absent;
        if (!self.getAttrUnlocked(key).configurable) return .blocked;
        var pending_order_key: ?[]u8 = null;
        var pending_order_allocator: ?std.mem.Allocator = null;
        errdefer if (pending_order_key) |owned| pending_order_allocator.?.free(owned);
        if (!preserve_order) {
            try self.ensureKeyOrderUnlocked(arena);
            const order = self.keyOrder().?;
            const alloc = try self.keyOrderAllocator(arena);
            const owned = try alloc.dupe(u8, key);
            order.ensureUnusedCapacity(alloc, 1) catch |err| {
                alloc.free(owned);
                return err;
            };
            pending_order_key = owned;
            pending_order_allocator = alloc;
        }
        // Finish the only remaining fallible indexed mutation before removing
        // the accessor. Once this succeeds, publication below cannot expose a
        // half-deleted property on allocation failure.
        if (self.is_array) {
            if (canonicalIndex(key)) |i| {
                const elements_locked_48 = self.lockElements();
                defer self.unlockElements(elements_locked_48);
                if (i < self.elementsItems().len) try self.markHoleUnlocked(arena, i);
            }
        }
        if (preserve_order) {
            if (self.coldState()) |cold| cold.key_order_pending_conversions +|= 1;
        }
        {
            const cold = self.coldState().?;
            beginAccessorWrite(cold);
            defer endAccessorWrite(cold);
            if (m.fetchRemove(hash_context, key)) |removed| {
                if (self.activeBackingAllocator("accessors")) |allocator| allocator.free(removed.key);
            }
        }
        if (pending_order_key) |owned| {
            self.keyOrder().?.appendAssumeCapacity(.{ .key = owned, .deleted = true });
            pending_order_key = null;
        }
        const result: AccessorDeleteResult = if (self.getOwnUnlocked(key) == null) .deleted else .removed_continue;
        // Ordinary [[Delete]] (ECMA-262 10.1.10) removes the complete
        // descriptor. Representation conversion retains its attributes until
        // the replacement is defined; a surviving data slot retains them too.
        if (!preserve_order and result == .deleted) self.deleteAttrUnlocked(key);
        if (!preserve_order) self.maybeCompactKeyOrderUnlocked(arena);
        return result;
    }

    /// Object-literal data initialization is CreateDataProperty: replace any
    /// existing own accessor with a data property, or overwrite/create the data
    /// property directly. Do the accessor probe/delete and data slot write under
    /// one property lock; the older two-call path took the same lock twice per
    /// ordinary literal property, which shows up directly in no-GIL allocation
    /// profiles even though there is no semantic need to drop the lock between
    /// the two operations.
    pub fn defineLiteralDataOwn(self: *Object, arena: std.mem.Allocator, root: *Shape, key: []const u8, v: Value) std.mem.Allocator.Error!AccessorDeleteResult {
        self.lockProperties();
        defer self.unlockProperties();
        const deleted = try self.deleteAccessorOwnUnlocked(arena, key, true);
        if (deleted == .blocked) return .blocked;
        errdefer if (deleted == .deleted or deleted == .removed_continue) {
            if (self.coldState()) |cold| if (cold.key_order_pending_conversions > 0) {
                cold.key_order_pending_conversions -= 1;
            };
        };
        try self.setOwnUnlocked(arena, root, key, v);
        return deleted;
    }

    /// Apply an already-proven fixed-name object-literal shape transition. The
    /// bytecode caller owns the fresh, not-yet-published literal exclusively.
    /// Isolated execution can avoid `property_lock`; concurrent tracing/shared
    /// execution still takes it before revalidating every piece of object-local
    /// state that would make CreateDataProperty observable.
    pub fn applyLiteralTransition(self: *Object, arena: std.mem.Allocator, root: *Shape, child: *Shape, slot: u32, v: Value, synchronized: bool) std.mem.Allocator.Error!bool {
        if (synchronized) self.lockProperties();
        defer if (synchronized) self.unlockProperties();
        const parent = child.parent orelse return false;
        if ((self.shape orelse root) != parent or child.slot != slot) return false;
        if (self.slotsItems().len != @as(usize, slot) or child.count != slot + 1) return false;
        if (child.name == null or self.accessorsMap() != null or
            self.keyOrder() != null or self.attrsMap() != null or !self.isExtensible()) return false;

        try self.appendSlot(arena, v);
        gcBarrier(self, v);
        self.publishShapeUnlocked(child);
        if (canonicalIndex(child.name.?) != null) {
            self.has_indexed_property.store(true, .monotonic);
            self.indexed_own_seen.store(true, .release);
        }
        return true;
    }

    pub fn deleteNamedDataOwn(self: *Object, arena: std.mem.Allocator, root: *Shape, key: []const u8) std.mem.Allocator.Error!bool {
        return self.deleteNamedDataOwnInternal(arena, root, key, false);
    }

    pub fn deleteNamedDataOwnPreserveOrder(self: *Object, arena: std.mem.Allocator, root: *Shape, key: []const u8) std.mem.Allocator.Error!bool {
        return self.deleteNamedDataOwnInternal(arena, root, key, true);
    }

    fn deleteNamedDataOwnInternal(self: *Object, arena: std.mem.Allocator, root: *Shape, key: []const u8, preserve_order: bool) std.mem.Allocator.Error!bool {
        self.lockProperties();
        defer self.unlockProperties();
        return self.deleteNamedDataOwnUnlocked(arena, root, key, preserve_order);
    }

    fn deleteNamedDataOwnUnlocked(self: *Object, arena: std.mem.Allocator, root: *Shape, key: []const u8, preserve_order: bool) std.mem.Allocator.Error!bool {
        const current = self.shape orelse return true;
        const slot = switch (current.lookupState(key)) {
            .present => |present_slot| present_slot,
            .absent, .deleted => return true,
        };
        if (!self.getAttrUnlocked(key).configurable) return false;
        // Deletion followed by re-add creates a new order position even when no
        // accessor has ever existed. Snapshot once before mutation; later
        // deletes retain historical entries and ownKeys selects the last live
        // occurrence without rebuilding the list per deletion.
        try self.ensureKeyOrderUnlocked(arena);
        var pending_order_key: ?[]const u8 = null;
        const next = (try current.deleteTransition(key)) orelse return true;
        if (preserve_order) {
            if (self.coldState()) |cold| cold.key_order_pending_conversions +|= 1;
        } else {
            const order = self.keyOrder().?;
            const alloc = try self.keyOrderAllocator(arena);
            try order.ensureUnusedCapacity(alloc, 1);
            // Deleting the latest operation returns its parent, so borrow the
            // current add name. Other deletes create/cache an immutable delete
            // child whose operation name is the requested key.
            pending_order_key = if (current.name) |stable|
                if (std.mem.eql(u8, stable, key)) stable else next.name.?
            else
                next.name.?;
            std.debug.assert(std.mem.eql(u8, pending_order_key.?, key));
        }

        self.slotsItems()[slot] = Value.undef();
        if (next.count < current.count) {
            if (self.slotsState()) |slots| slots.list.shrinkRetainingCapacity(next.count);
        }
        self.publishShapeUnlocked(next);
        if (!preserve_order) self.deleteAttrUnlocked(key);
        if (pending_order_key) |stable| {
            self.keyOrder().?.appendAssumeCapacity(.{ .key = stable, .deleted = true, .owned = false });
            pending_order_key = null;
        }
        self.maybeCompactNamedDataUnlocked(arena, root);
        if (!preserve_order) self.maybeCompactKeyOrderUnlocked(arena);
        return true;
    }

    /// Delete the accessor and data representations of one ordinary named own
    /// property in a single transaction. Interpreter callers use this only when
    /// no published native artifact can depend on the pre-delete shape; the JIT
    /// path retains its explicit pre-mutation invalidation protocol.
    pub fn deleteOrdinaryNamedOwn(self: *Object, arena: std.mem.Allocator, root: *Shape, key: []const u8) std.mem.Allocator.Error!bool {
        self.lockPropertiesFor(.named_delete);
        defer self.unlockProperties();
        switch (try self.deleteAccessorOwnUnlocked(arena, key, false)) {
            .blocked => return false,
            .deleted => return true,
            .absent, .removed_continue => {},
        }
        return self.deleteNamedDataOwnUnlocked(arena, root, key, false);
    }

    fn maybeCompactKeyOrderUnlocked(self: *Object, arena: std.mem.Allocator) void {
        if (self.coldState()) |cold| if (cold.key_order_pending_conversions > 0) return;
        const order = self.keyOrder() orelse return;
        const data_count: usize = if (self.shape) |shape| @intCast(shape.live_count) else 0;
        const accessor_count = if (self.accessorsMap()) |accessors| accessors.count() else 0;
        const live_count = data_count + accessor_count;
        const threshold = @max(@as(usize, 64), live_count *| 2 +| 8);
        if (order.items.len <= threshold) return;

        const alloc = self.keyOrderAllocator(arena) catch return;
        var scratch_state = std.heap.ArenaAllocator.init(alloc);
        defer scratch_state.deinit();
        const scratch = scratch_state.allocator();
        const live = self.ownKeysUnlockedWithScratch(scratch, scratch) catch return;
        self.replaceKeyOrderUnlocked(arena, live) catch return;
        if (self.coldState()) |cold| cold.key_order_pending_conversions = 0;
    }

    fn maybeCompactNamedDataUnlocked(self: *Object, arena: std.mem.Allocator, root: *Shape) void {
        const current = self.shape orelse return;
        const slot_pressure = current.count >= 64 and current.live_count * 2 < current.count;
        const history_threshold = @max(@as(u32, 64), current.live_count *| 2 +| 8);
        const history_pressure = current.depth > history_threshold;
        if (!slot_pressure and !history_pressure) return;
        self.compactNamedDataUnlocked(arena, root) catch return;
    }

    /// Build a packed shape/slot representation off to the side, then publish
    /// it in one property-lock transaction. Shape transitions created before an
    /// OOM are immutable Context cache entries; the Object itself is unchanged
    /// until every fallible allocation has succeeded.
    fn compactNamedDataUnlocked(self: *Object, arena: std.mem.Allocator, root: *Shape) std.mem.Allocator.Error!void {
        const current = self.shape orelse return;
        const scratch_backing = self.backingAllocatorIfActive() orelse arena;
        var scratch_state = std.heap.ArenaAllocator.init(scratch_backing);
        defer scratch_state.deinit();
        const scratch = scratch_state.allocator();
        const Entry = struct { name: []const u8, value: Value };
        var entries: std.ArrayListUnmanaged(Entry) = .empty;
        var seen: ObjectNameMapUnmanaged(void) = .{};
        var hash_context = self.installedNameHashContext();
        var shape: ?*Shape = current;
        while (shape) |operation| {
            if (operation.name) |name| {
                const context = try self.scratchNameHashContext(&hash_context);
                const membership = try seen.getOrPut(scratch, name, context);
                if (!membership.found_existing and !operation.deleted)
                    try entries.append(scratch, .{ .name = name, .value = self.slotsItems()[operation.slot] });
            }
            shape = operation.parent;
        }
        std.mem.reverse(Entry, entries.items);
        std.debug.assert(entries.items.len == current.live_count);

        var compact_shape = root;
        for (entries.items) |entry|
            compact_shape = try compact_shape.transitionFromState(entry.name, .absent);

        const old_slots = self.slotsState();
        const old_slots_free_alloc = self.activeBackingAllocator("slots");
        var replacement: ?*ObjectSlotsState = null;
        var slots_backing_activated = false;
        var slot_alloc: std.mem.Allocator = scratch_backing;
        if (entries.items.len > inline_slot_capacity) {
            const backing = self.backingForTracked(arena, "slots");
            slots_backing_activated = backing.activated;
            slot_alloc = backing.allocator;
            errdefer if (slots_backing_activated) self.deactivateBacking("slots");
            const state = try slot_alloc.create(ObjectSlotsState);
            state.* = .{};
            errdefer slot_alloc.destroy(state);
            try state.list.ensureTotalCapacityPrecise(slot_alloc, entries.items.len);
            errdefer state.list.deinit(slot_alloc);
            for (entries.items) |entry| state.list.appendAssumeCapacity(entry.value);
            replacement = state;
        }

        for (entries.items) |entry| gcBarrier(self, entry.value);
        if (replacement) |state| {
            self.storageState().?.slots.store(state, .release);
        } else {
            for (entries.items, 0..) |entry, index| self.inline_slots[index] = entry.value;
            if (self.storageState()) |storage| storage.slots.store(null, .release);
        }
        self.publishShapeUnlocked(compact_shape);
        if (old_slots) |state| {
            if (old_slots_free_alloc) |free_alloc| {
                state.list.deinit(free_alloc);
                free_alloc.destroy(state);
            }
        }
        if (replacement == null) self.deactivateBacking("slots");
    }
};

/// Append a self-owned property name without leaking the duplicate when list
/// growth fails. Callers that build an unpublished list still own rollback for
/// entries appended by earlier iterations.
fn keyOrderNeedsAdd(list: *const std.ArrayListUnmanaged(KeyOrderEntry), name: []const u8) bool {
    var index = list.items.len;
    while (index > 0) {
        index -= 1;
        const entry = list.items[index];
        // Length and first byte inline; the full comparison is out of line.
        if (entry.key.len == name.len and (name.len == 0 or entry.key[0] == name[0]) and
            std.mem.eql(u8, entry.key, name)) return entry.deleted;
    }
    return true;
}

fn appendOwnedKeyOrder(
    list: *std.ArrayListUnmanaged(KeyOrderEntry),
    allocator: std.mem.Allocator,
    name: []const u8,
    deleted: bool,
) std.mem.Allocator.Error!void {
    const owned = try allocator.dupe(u8, name);
    list.append(allocator, .{ .key = owned, .deleted = deleted }) catch |err| {
        allocator.free(owned);
        return err;
    };
}

fn appendBorrowedKeyOrder(
    list: *std.ArrayListUnmanaged(KeyOrderEntry),
    allocator: std.mem.Allocator,
    name: []const u8,
    deleted: bool,
) std.mem.Allocator.Error!void {
    try list.append(allocator, .{ .key = name, .deleted = deleted, .owned = false });
}

/// An accessor property: getter and/or setter functions. The private JSC ABI
/// lazily caches the internal descriptor cell without affecting ordinary
/// property reads.
pub const Accessor = struct {
    get: ?Value = null,
    set: ?Value = null,
    descriptor_cell: ?*Object = null,
};

/// A symbol's internal property-key encoding is a NUL-led string. User strings
/// that start with NUL are storage-escaped by the interpreter before insertion,
/// so public string keys do not collide with these engine encodings.
pub fn isSymbolKey(k: []const u8) bool {
    return k.len > 0 and k[0] == 0;
}

pub fn isEscapedStringKey(k: []const u8) bool {
    return k.len >= 2 and k[0] == 0 and k[1] == 0;
}

pub fn encodeStringKey(arena: std.mem.Allocator, k: []const u8) std.mem.Allocator.Error![]const u8 {
    if (k.len == 0 or k[0] != 0) return k;
    return std.mem.concat(arena, u8, &.{ "\x00\x00", k });
}

pub fn decodeStringKey(k: []const u8) []const u8 {
    return if (isEscapedStringKey(k)) k[2..] else k;
}

/// A key for an actual JS Symbol ("\x00s" + digits), as minted by makeSymbolObj
/// — distinct from the engine's hidden internal slots ("\x00intl", "\x00opts",
/// …), which are also NUL-prefixed but must not surface as symbols.
pub fn isRealSymbolKey(k: []const u8) bool {
    if (k.len < 3 or k[0] != 0 or k[1] != 's') return false;
    for (k[2..]) |c| if (c < '0' or c > '9') return false;
    return true;
}

/// Engine-owned internal slots are NUL-led names such as "\x00intl" or
/// "\x00__none". A user string may contain NUL too; only the engine naming
/// pattern is hidden from public own-key enumeration.
pub fn isHiddenInternalKey(k: []const u8) bool {
    return k.len > 1 and k[0] == 0 and !isRealSymbolKey(k) and !isEscapedStringKey(k) and
        (std.ascii.isAlphabetic(k[1]) or k[1] == '_');
}

/// If `k` is a canonical array-index string — a non-negative integer below
/// 2**32-1 with no leading zeros or sign — return its numeric value, for the
/// spec's integer-keys-ascending property ordering. Otherwise null.
pub fn canonicalIndex(k: []const u8) ?u32 {
    if (k.len == 0) return null;
    if (k.len > 1 and k[0] == '0') return null; // leading zero → not canonical
    for (k) |c| if (c < '0' or c > '9') return null;
    const n = std.fmt.parseInt(u64, k, 10) catch return null;
    if (n >= 0xFFFFFFFF) return null; // not an array index
    return @intCast(n);
}

/// A class private member (`#x`). Stored under `"\x00#name\x00<serial>"`,
/// disjoint from all user string keys (leading `\x00` is escaped to `\x00\x00`
/// by `encodeStringKey`), symbols (`\x00s<digits>`), and engine internal slots
/// (`\x00<alpha|_>...`), and hidden from all reflection (#170).
pub fn isPrivateKey(k: []const u8) bool {
    return k.len >= 3 and k[0] == 0 and k[1] == '#' and std.mem.indexOfScalarPos(u8, k, 2, 0) != null;
}

/// Recover the source-level display name (`"#x"`) from a rewritten private
/// storage key (`"\x00#x\x00<serial>"`), or return `k` unchanged.
pub fn privateDisplayName(k: []const u8) []const u8 {
    if (isPrivateKey(k)) return std.mem.sliceTo(k[1..], 0);
    return k;
}

/// A *source-level* private name (`#x`), before the per-class rewrite assigns it
/// a unique storage key. Used only by the private-name rewriting machinery, which
/// operates on raw parser keys/identifiers; everything at runtime uses
/// `isPrivateKey` (which requires the rewritten NUL marker).
pub fn isRawPrivateName(k: []const u8) bool {
    return k.len > 0 and k[0] == '#';
}

/// A property's [[Writable]]/[[Enumerable]]/[[Configurable]] attributes. The
/// default (all true) matches a property created by plain assignment, so only
/// `Object.defineProperty`/`freeze`/etc. allocate an override entry.
pub const PropAttr = struct {
    writable: bool = true,
    enumerable: bool = true,
    configurable: bool = true,
};

/// A JavaScript value. Strings and objects point into the Context arena.
/// A JavaScript value — an 8-byte NaN-boxed word (issue #1 Phase 7, blocker #7).
/// A number is any non-boxed word; non-number values live in the negative
/// quiet-NaN region with a 3-bit tag in bits 50..48 and a 48-bit payload in bits
/// 47..0 (a pointer, or a boolean bit). Strings point at a `StringCell`. This
/// encoding is the one proven in `nanbox.zig` / `value_nb.zig`; every call site
/// reaches the value only through the API below (`kind`/`num`/`str`/`obj`/
/// `boolVal`/`undef`/`nul`/`asNum`/`asStr`/`asObj`/`asBool`/`isX`).
pub const Value = extern struct {
    bits: u64,

    const box_mask: u64 = 0xFFF8_0000_0000_0000;
    const canon_nan: u64 = 0x7FF8_0000_0000_0000;
    const tag_shift: u6 = 48;
    const payload_mask: u64 = 0x0000_FFFF_FFFF_FFFF;
    const tag_object: u3 = 1;
    const tag_string: u3 = 2;
    const tag_boolean: u3 = 3;
    const tag_undefined: u3 = 4;
    const tag_null: u3 = 5;

    pub const boxed_kind_mask: u64 = box_mask | (@as(u64, 0b111) << tag_shift);
    pub const number_box_mask: u64 = box_mask;
    pub const object_kind_bits: u64 = box_mask | (@as(u64, tag_object) << tag_shift);
    pub const string_kind_bits: u64 = box_mask | (@as(u64, tag_string) << tag_shift);
    pub const boxed_payload_mask: u64 = payload_mask;

    pub const Kind = enum { undefined, null, boolean, number, string, object };

    inline fn boxed(tag: u3, payload: u64) Value {
        std.debug.assert(payload & ~payload_mask == 0);
        return .{ .bits = box_mask | (@as(u64, tag) << tag_shift) | payload };
    }
    inline fn boxedTag(self: Value) u3 {
        return @truncate(self.bits >> tag_shift);
    }

    pub inline fn kind(self: Value) Kind {
        if ((self.bits & box_mask) != box_mask) return .number;
        return switch (self.boxedTag()) {
            tag_object => .object,
            tag_string => .string,
            tag_boolean => .boolean,
            tag_undefined => .undefined,
            tag_null => .null,
            else => .number,
        };
    }

    // Constructors.
    pub inline fn num(n: f64) Value {
        return .{ .bits = if (std.math.isNan(n)) canon_nan else @bitCast(n) };
    }
    pub inline fn str(comptime s: []const u8) Value {
        return staticStr(s);
    }
    pub inline fn strAlloc(allocator: std.mem.Allocator, s: []const u8) std.mem.Allocator.Error!Value {
        return boxed(tag_string, @intFromPtr(try strcell.createCell(allocator, s)));
    }
    pub inline fn strOwned(allocator: std.mem.Allocator, s: []u8) std.mem.Allocator.Error!Value {
        return boxed(tag_string, @intFromPtr(try strcell.createCellOwned(allocator, s)));
    }
    /// `left + right` in storage the next append can extend, or null when the
    /// caller should build an exact copy.
    pub fn strJoined(left: Value, right: Value) std.mem.Allocator.Error!?Value {
        const cell = try strcell.createJoinedCell(left.asStringCell(), right.asStringCell()) orelse return null;
        return boxed(tag_string, @intFromPtr(cell));
    }
    pub inline fn boundName(allocator: std.mem.Allocator, source: Value) std.mem.Allocator.Error!Value {
        std.debug.assert(source.isString());
        return boxed(tag_string, @intFromPtr(try strcell.createBoundNameCell(allocator, source.asStringCell())));
    }
    pub inline fn strCell(cell: *const StringCell) Value {
        return boxed(tag_string, @intFromPtr(cell));
    }
    pub inline fn staticStr(comptime s: []const u8) Value {
        return boxed(tag_string, @intFromPtr(strcell.staticCell(s)));
    }
    pub inline fn obj(o: *Object) Value {
        return boxed(tag_object, @intFromPtr(o));
    }
    pub inline fn boolVal(b: bool) Value {
        return boxed(tag_boolean, @intFromBool(b));
    }
    pub inline fn undef() Value {
        return boxed(tag_undefined, 0);
    }
    pub inline fn nul() Value {
        return boxed(tag_null, 0);
    }

    /// Exact NaN-box word used by the baseline native-code ABI. Engine code
    /// must preserve this word unchanged unless it is constructing a Number,
    /// in which case `num` remains responsible for canonicalizing NaN.
    pub inline fn rawBits(self: Value) u64 {
        return self.bits;
    }

    pub inline fn fromRawBits(bits: u64) Value {
        return .{ .bits = bits };
    }

    // Accessors (caller has checked `kind()` first).
    pub inline fn asNum(self: Value) f64 {
        return @bitCast(self.bits);
    }
    pub inline fn asStr(self: Value) []const u8 {
        return self.asStringCell().bytes;
    }
    pub inline fn asStringCell(self: Value) *const StringCell {
        return @ptrFromInt(self.bits & payload_mask);
    }
    /// O(1) ASCII classification (every code unit < 0x80), cached on the cell.
    /// For ASCII the WTF-8 bytes are a flat 1-byte-per-unit image, so byte
    /// offsets and UTF-16 indices coincide and offset conversions are O(1).
    /// Caller has checked `isString()`.
    pub inline fn strIsAscii(self: Value) bool {
        return self.asStringCell().isAscii();
    }
    /// O(1) latin1 / is8Bit classification (every code unit ≤ 0xFF), cached on
    /// the cell. Superset of `strIsAscii()`; this is the representation flat
    /// storage and the JSC `is8Bit` ABI predicate key on.
    /// Caller has checked `isString()`.
    pub inline fn strIsLatin1(self: Value) bool {
        return self.asStringCell().isLatin1();
    }
    /// The string's bytes as canonical **WTF-8**, regardless of how the cell
    /// physically stores them. ASCII and canonical cells borrow `.bytes` with
    /// no allocation; flat Latin-1 cells re-encode their 1-byte-per-unit image
    /// into `arena`. Every reader
    /// that interprets the bytes as WTF-8 — decoders, code-unit iteration, UTF-8
    /// egress, or copying into a WTF-8-expecting string constructor (incl.
    /// slice/substring re-wrap) — must obtain its bytes through this rather than
    /// `asStr()`. Byte-canonical readers (equality via the content hash, length,
    /// hashing) keep using `asStr()`. Caller has checked `isString()`.
    pub fn asWtf8(self: Value, arena: std.mem.Allocator) std.mem.Allocator.Error![]const u8 {
        const cell = self.asStringCell();
        if (strcell.isFlatLatin1(cell.hashState())) return strcell.latin1FlatToWtf8(arena, cell.bytes);
        return cell.bytes;
    }
    /// True when this string is *stored* as a flat latin1 image (1 byte/unit).
    /// Lets a reader take a representation-native shortcut (e.g. UTF-16 length ==
    /// byte length) instead of re-encoding to WTF-8. Caller has checked
    /// `isString()`.
    pub inline fn strIsFlatLatin1(self: Value) bool {
        return strcell.isFlatLatin1(self.asStringCell().hashState());
    }
    /// Like `asWtf8` but ALWAYS returns a freshly-allocated buffer the caller
    /// owns and must free. For ABI-boundary converters (c_api) whose ownership
    /// is uniform: they read the WTF-8 only during the call (producing their own
    /// owned UTF-16/latin1 copy, or a content-keyed intern), so the returned
    /// bytes need only outlive that call. Caller has checked `isString()`.
    pub fn asWtf8Owned(self: Value, allocator: std.mem.Allocator) std.mem.Allocator.Error![]u8 {
        const cell = self.asStringCell();
        if (strcell.isFlatLatin1(cell.hashState())) return strcell.latin1FlatToWtf8(allocator, cell.bytes);
        return allocator.dupe(u8, cell.bytes);
    }
    pub inline fn asObj(self: Value) *Object {
        return @ptrFromInt(self.bits & payload_mask);
    }
    pub inline fn asBool(self: Value) bool {
        return (self.bits & payload_mask) != 0;
    }

    // Kind predicates.
    pub inline fn isNumber(self: Value) bool {
        return self.kind() == .number;
    }
    pub inline fn isString(self: Value) bool {
        return self.kind() == .string;
    }
    pub inline fn isObject(self: Value) bool {
        return self.kind() == .object;
    }
    pub inline fn isBoolean(self: Value) bool {
        return self.kind() == .boolean;
    }
    pub inline fn isUndefined(self: Value) bool {
        return self.kind() == .undefined;
    }
    pub inline fn isNull(self: Value) bool {
        return self.kind() == .null;
    }

    pub fn isCallable(self: Value) bool {
        return switch (self.kind()) {
            .object => self.asObj().isCallableObject(),
            else => false,
        };
    }

    /// ECMAScript ToBoolean.
    pub fn toBoolean(self: Value) bool {
        return switch (self.kind()) {
            .undefined, .null => false,
            .boolean => self.asBool(),
            .number => self.asNum() != 0 and !std.math.isNan(self.asNum()),
            .string => self.asStr().len != 0,
            .object => if (self.asObj().behavior.is_htmldda) false else if (self.asObj().is_bigint) !bigIntIsZero(self.asObj()) else true,
        };
    }

    /// ECMAScript ToNumber (subset: objects coerce to NaN for now).
    pub fn toNumber(self: Value) f64 {
        return switch (self.kind()) {
            .undefined => std.math.nan(f64),
            .null => 0,
            .boolean => if (self.asBool()) 1 else 0,
            .number => self.asNum(),
            .string => stringToNumber(self.asStr(), self.strIsFlatLatin1()),
            // A BigInt's mathematical value (explicit `Number(1n) === 1`); other
            // objects coerce to NaN here (proper ToPrimitive is `Interpreter`-level).
            .object => if (self.asObj().is_bigint) bigIntToNumber(self.asObj()) else std.math.nan(f64),
        };
    }

    /// ECMAScript ToInt32 — used by the bitwise/shift operators. NaN/±Inf → 0,
    /// otherwise truncate toward zero and reduce modulo 2^32 into a signed int.
    pub fn toInt32(self: Value) i32 {
        const n = self.toNumber();
        if (std.math.isNan(n) or std.math.isInf(n)) return 0;
        const t = @trunc(n);
        const m = t - @floor(t / 4294967296.0) * 4294967296.0; // t mod 2^32, in [0, 2^32)
        return @bitCast(@as(u32, @intFromFloat(m)));
    }

    /// ECMAScript ToUint32 (the same bit pattern, read unsigned).
    pub fn toUint32(self: Value) u32 {
        return @bitCast(self.toInt32());
    }

    /// ECMAScript ToUint32 over an already-coerced Number (so a value object's
    /// valueOf/toString is run once by the caller via ToNumber, not again here).
    pub fn uint32FromF64(n: f64) u32 {
        if (std.math.isNan(n) or std.math.isInf(n)) return 0;
        const t = @trunc(n);
        const m = t - @floor(t / 4294967296.0) * 4294967296.0; // t mod 2^32
        return @intFromFloat(m);
    }

    /// ToUint64 over an already-coerced Number. Decode the IEEE-754 integer
    /// bits directly so modulo 2^64 remains exact even when the input is far
    /// outside the range of an integer cast.
    pub fn uint64FromF64(n: f64) u64 {
        const bits: u64 = @bitCast(n);
        const exponent_bits: u11 = @truncate(bits >> 52);
        if (exponent_bits == 0 or exponent_bits == 0x7ff) return 0;

        const significand = (bits & ((@as(u64, 1) << 52) - 1)) | (@as(u64, 1) << 52);
        const shift: i32 = @as(i32, exponent_bits) - 1023 - 52;
        const magnitude: u64 = if (shift >= 64)
            0
        else if (shift >= 0)
            significand << @intCast(shift)
        else if (shift <= -53)
            0
        else
            significand >> @intCast(-shift);
        return if (bits >> 63 != 0) 0 -% magnitude else magnitude;
    }

    /// The `typeof` operator result as one of ECMA-262's eight fixed strings.
    /// Returning static cells keeps resolved operands on the same immutable,
    /// allocation-free path as the unresolved-identifier special case.
    pub fn typeOfValue(self: Value) Value {
        return switch (self.kind()) {
            .undefined => Value.str("undefined"),
            .null => Value.str("object"),
            .boolean => Value.str("boolean"),
            .number => Value.str("number"),
            .string => Value.str("string"),
            .object => if (self.asObj().behavior.is_htmldda)
                Value.str("undefined")
            else if (self.asObj().is_symbol)
                Value.str("symbol")
            else if (self.asObj().is_bigint)
                Value.str("bigint")
            else if (self.asObj().isCallableObject())
                Value.str("function")
            else
                Value.str("object"),
        };
    }

    /// Byte view retained for embedding and introspection consumers.
    pub fn typeOf(self: Value) []const u8 {
        return self.typeOfValue().asStr();
    }

    /// ECMAScript ToString, allocating in `arena`.
    pub fn toString(self: Value, arena: std.mem.Allocator) error{OutOfMemory}![]const u8 {
        return switch (self.kind()) {
            .undefined => "undefined",
            .null => "null",
            .boolean => if (self.asBool()) "true" else "false",
            .number => try numberToString(arena, self.asNum()),
            .string => try self.asWtf8(arena),
            .object => if (self.asObj().is_bigint) try bigIntToString(self.asObj(), arena) else try objectToString(self.asObj(), arena),
        };
    }
};

test "Value.toString canonicalizes StringData bytes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const previous = strcell.setActiveArena(allocator);
    defer _ = strcell.setActiveArena(previous);

    const canonical = "caf\xc3\xa9";
    const string = try Value.strAlloc(allocator, canonical);
    try std.testing.expectEqualStrings(canonical, try string.toString(allocator));

    var unavailable: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = 0 });
    if (strcell.flat_storage_active) {
        try std.testing.expectError(error.OutOfMemory, string.toString(unavailable.allocator()));
    } else {
        try std.testing.expectEqualStrings(canonical, try string.toString(unavailable.allocator()));
        try std.testing.expectEqual(@as(usize, 0), unavailable.allocations);
    }
}

test "Value is an engine-wide 8-byte NaN-boxed word" {
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(Value));
    try std.testing.expectEqual(@as(usize, 64), @sizeOf(Value) * 8);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const prev_arena = strcell.setActiveArena(arena_state.allocator());
    defer _ = strcell.setActiveArena(prev_arena);

    var object = Object{};
    const cases = [_]Value{
        Value.undef(),
        Value.nul(),
        Value.boolVal(true),
        Value.boolVal(false),
        Value.num(123.5),
        Value.num(std.math.nan(f64)),
        Value.str("nan-boxed"),
        Value.obj(&object),
    };

    try std.testing.expect(cases[0].isUndefined());
    try std.testing.expect(cases[1].isNull());
    try std.testing.expect(cases[2].isBoolean() and cases[2].asBool());
    try std.testing.expect(cases[3].isBoolean() and !cases[3].asBool());
    try std.testing.expect(cases[4].isNumber());
    try std.testing.expectEqual(@as(f64, 123.5), cases[4].asNum());
    try std.testing.expect(cases[5].isNumber());
    try std.testing.expect(std.math.isNan(cases[5].asNum()));
    try std.testing.expect(cases[6].isString());
    try std.testing.expectEqualStrings("nan-boxed", cases[6].asStr());
    try std.testing.expect(cases[7].isObject());
    try std.testing.expectEqual(&object, cases[7].asObj());
}

test "uint64FromF64 performs exact modulo conversion" {
    try std.testing.expectEqual(@as(u64, 0), Value.uint64FromF64(std.math.nan(f64)));
    try std.testing.expectEqual(@as(u64, 0), Value.uint64FromF64(std.math.inf(f64)));
    try std.testing.expectEqual(@as(u64, 1), Value.uint64FromF64(1.5));
    try std.testing.expectEqual(std.math.maxInt(u64), Value.uint64FromF64(-1.5));
    try std.testing.expectEqual(@as(u64, 1) << 63, Value.uint64FromF64(9223372036854775808.0));
    try std.testing.expectEqual(@as(u64, 0), Value.uint64FromF64(18446744073709551616.0));
    try std.testing.expectEqual(@as(u64, 4096), Value.uint64FromF64(18446744073709555712.0));
    try std.testing.expectEqual(@as(u64, 0), Value.uint64FromF64(1.0e300));
}

pub fn bigIntIsZero(o: *Object) bool {
    if (o.bigIntText()) |s| return std.mem.eql(u8, s, "0");
    return o.bigIntValue() == 0;
}

pub fn bigIntToNumber(o: *Object) f64 {
    if (o.bigIntText()) |s| return std.fmt.parseFloat(f64, s) catch if (s.len > 0 and s[0] == '-') -std.math.inf(f64) else std.math.inf(f64);
    return @floatFromInt(o.bigIntValue());
}

pub fn bigIntToString(o: *Object, arena: std.mem.Allocator) error{OutOfMemory}![]const u8 {
    // Duplicate into `arena` so callers never hold a slice backed by a
    // GC-finalizable Object sidecar (#168).
    if (o.bigIntText()) |s| return arena.dupe(u8, s);
    return std.fmt.allocPrint(arena, "{d}", .{o.bigIntValue()});
}

fn bigIntEquals(a: *Object, b: *Object) bool {
    if (a.bigIntText()) |as| {
        if (b.bigIntText()) |bs| return std.mem.eql(u8, as, bs);
        const parsed = std.fmt.parseInt(i128, as, 10) catch return false;
        return parsed == b.bigIntValue();
    }
    if (b.bigIntText()) |bs| {
        const parsed = std.fmt.parseInt(i128, bs, 10) catch return false;
        return a.bigIntValue() == parsed;
    }
    return a.bigIntValue() == b.bigIntValue();
}

/// ECMAScript-ish ToString for objects: errors render `Name: message`, arrays
/// join their elements with commas (Array.prototype.toString), everything else
/// is `[object Object]`.
fn objectToString(o: *Object, arena: std.mem.Allocator) error{OutOfMemory}![]const u8 {
    var visited: std.ArrayListUnmanaged(*Object) = .empty;
    defer visited.deinit(arena);
    return objectToStringWithVisited(o, arena, &visited);
}

fn objectToStringWithVisited(o: *Object, arena: std.mem.Allocator, visited: *std.ArrayListUnmanaged(*Object)) error{OutOfMemory}![]const u8 {
    // A primitive-wrapper object stringifies as its boxed primitive.
    if (o.boxedPrimitive()) |p| return p.toString(arena);
    if (o.behavior.is_error) {
        const name = if (o.getOwn("name")) |v|
            (if (v.isString()) try v.asWtf8(arena) else try arena.dupe(u8, o.errorName()))
        else
            try arena.dupe(u8, o.errorName());
        const msg = if (o.getOwn("message")) |v|
            (if (v.isString()) try v.asWtf8(arena) else "")
        else
            "";
        if (msg.len == 0) return name;
        return std.mem.concat(arena, u8, &.{ name, ": ", msg });
    }
    if (o.is_array) {
        for (visited.items) |seen| if (seen == o) return "";
        try visited.append(arena, o);
        defer _ = visited.pop();

        // Cap serialized length up front so a sparse `new Array(2**32 - 1)`
        // fails immediately instead of attempting a 4 GiB comma storm (#100).
        const max_object_string_bytes: usize = 0x1fffffe8;
        var snapshot: []Value = &.{};
        defer if (snapshot.len > 0) arena.free(snapshot);
        var holes_mask: []bool = &.{};
        defer if (holes_mask.len > 0) arena.free(holes_mask);
        var logical_len: usize = 0;
        {
            const elements_locked = o.lockElements();
            defer o.unlockElements(elements_locked);
            const items = o.elementsItems();
            logical_len = @max(items.len, o.arrayLengthFloor());
            if (logical_len > 1 and (logical_len - 1) > max_object_string_bytes)
                return error.OutOfMemory;
            if (items.len > 0) {
                snapshot = try arena.dupe(Value, items);
                if (o.holesMap() != null) {
                    holes_mask = try arena.alloc(bool, items.len);
                    for (0..items.len) |idx| holes_mask[idx] = o.isHoleUnlocked(idx);
                }
            }
        }
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        errdefer buf.deinit(arena);
        for (0..logical_len) |i| {
            if (i != 0) {
                if (buf.items.len >= max_object_string_bytes) return error.OutOfMemory;
                try buf.append(arena, ',');
            }
            if (i >= snapshot.len or (holes_mask.len > 0 and holes_mask[i])) continue;
            const el = snapshot[i];
            // null/undefined render as empty per Array.prototype.join.
            const part = switch (el.kind()) {
                .undefined, .null => "",
                .object => if (el.asObj().is_array)
                    try objectToStringWithVisited(el.asObj(), arena, visited)
                else
                    try el.toString(arena),
                else => try el.toString(arena),
            };
            if (part.len > max_object_string_bytes or buf.items.len > max_object_string_bytes - part.len)
                return error.OutOfMemory;
            try buf.appendSlice(arena, part);
        }
        return buf.toOwnedSlice(arena);
    }
    return "[object Object]";
}

/// ECMAScript ToString for numbers (best-effort; full Number::toString comes
/// with the test262 number slice). Integer-valued numbers print without a
/// trailing ".0" to match JS.
/// ToString(number) per ECMAScript Number::toString (radix 10): the shortest
/// decimal that round-trips, formatted with the spec's fixed/exponential
/// thresholds (n > 21 or n <= -6 use `e` notation). `1e21` → "1e+21",
/// `1e-7` → "1e-7", `0.001` → "0.001".
pub fn numberToString(arena: std.mem.Allocator, n: f64) ![]const u8 {
    if (std.math.isNan(n)) return "NaN";
    if (std.math.isInf(n)) return if (n < 0) "-Infinity" else "Infinity";
    if (n == 0) return "0";
    // Fast path: an exactly-representable integer always renders without
    // exponent (its `n` is <= 21), so plain decimal output matches the spec.
    if (@floor(n) == n and @abs(n) < 9.007199254740992e15) {
        return std.fmt.allocPrint(arena, "{d}", .{@as(i64, @intFromFloat(n))});
    }

    const negative = n < 0;
    // Shortest round-tripping scientific form "d.ddde±X" / "deX".
    var sbuf: [512]u8 = undefined;
    const sci = std.fmt.float.render(&sbuf, @abs(n), .{ .mode = .scientific, .precision = null }) catch return error.OutOfMemory;
    const e_idx = std.mem.indexOfScalar(u8, sci, 'e') orelse return std.fmt.allocPrint(arena, "{d}", .{n});
    const exp = std.fmt.parseInt(i32, sci[e_idx + 1 ..], 10) catch return error.OutOfMemory;

    // Mantissa significant digits (drop the '.'), with trailing zeros trimmed.
    var digbuf: [64]u8 = undefined;
    var k: usize = 0;
    for (sci[0..e_idx]) |c| {
        if (c == '.') continue;
        digbuf[k] = c;
        k += 1;
    }
    while (k > 1 and digbuf[k - 1] == '0') k -= 1;
    const digits = digbuf[0..k];
    const ki: i32 = @intCast(k);
    const np: i32 = exp + 1; // the spec's `n`: value = digits × 10^(n-k)

    var out: std.ArrayListUnmanaged(u8) = .empty;
    if (negative) try out.append(arena, '-');
    if (np >= ki and np <= 21) {
        // Integer: all k digits, then (n-k) trailing zeros.
        try out.appendSlice(arena, digits);
        try out.appendNTimes(arena, '0', @intCast(np - ki));
    } else if (np > 0 and np <= 21) {
        // Decimal point inside the digit run.
        try out.appendSlice(arena, digits[0..@intCast(np)]);
        try out.append(arena, '.');
        try out.appendSlice(arena, digits[@intCast(np)..]);
    } else if (np > -6 and np <= 0) {
        // Leading "0.000…" then all the digits.
        try out.appendSlice(arena, "0.");
        try out.appendNTimes(arena, '0', @intCast(-np));
        try out.appendSlice(arena, digits);
    } else {
        // Exponential: first digit, optional fraction, then `e±(n-1)`.
        try out.append(arena, digits[0]);
        if (k > 1) {
            try out.append(arena, '.');
            try out.appendSlice(arena, digits[1..]);
        }
        try out.append(arena, 'e');
        const e2 = np - 1;
        try out.append(arena, if (e2 >= 0) '+' else '-');
        var ebuf: [12]u8 = undefined;
        try out.appendSlice(arena, std.fmt.bufPrint(&ebuf, "{d}", .{@abs(e2)}) catch unreachable);
    }
    return out.toOwnedSlice(arena);
}

fn isStringNumberWhitespace(cp: u21) bool {
    return switch (cp) {
        0x0009, 0x000A, 0x000B, 0x000C, 0x000D, 0x0020, 0x00A0, 0x1680, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF => true,
        0x2000...0x200A => true,
        else => false,
    };
}

fn trimStringNumberWhitespace(s: []const u8, flat: bool) []const u8 {
    if (flat) {
        // Flat latin1 storage: 1 raw byte per code unit, and the bytes are not
        // valid UTF-8 (a 0xA0 NBSP byte is a bare continuation), so trim the
        // StrWhiteSpace code points directly by byte. Only U+00A0 (NBSP) fits in
        // latin1 beyond ASCII whitespace — every other StrWhiteSpace code point
        // is > 0xFF and therefore never present in a latin1 image.
        var start: usize = 0;
        var end: usize = s.len;
        while (start < end and isStringNumberWhitespace(s[start])) start += 1;
        while (end > start and isStringNumberWhitespace(s[end - 1])) end -= 1;
        return s[start..end];
    }
    // Scan from the front until the first non-whitespace code point, then from
    // the back: O(1) on strings without leading/trailing whitespace.
    var start: usize = 0;
    while (start < s.len) {
        const b = s[start];
        if (b < 0x80) {
            if (!isStringNumberWhitespace(b)) break;
            start += 1;
            continue;
        }
        const seq_len = std.unicode.utf8ByteSequenceLength(b) catch return std.mem.trim(u8, s, " \t\n\r\x0b\x0c");
        if (start + seq_len > s.len) return std.mem.trim(u8, s, " \t\n\r\x0b\x0c");
        const cp = std.unicode.utf8Decode(s[start .. start + seq_len]) catch return std.mem.trim(u8, s, " \t\n\r\x0b\x0c");
        if (!isStringNumberWhitespace(cp)) break;
        start += seq_len;
    }
    if (start >= s.len) return s[0..0];

    var end: usize = s.len;
    while (end > start) {
        const last = s[end - 1];
        if (last < 0x80) {
            if (!isStringNumberWhitespace(last)) break;
            end -= 1;
            continue;
        }
        // Walk back over UTF-8 continuation bytes (10xxxxxx) to the lead byte.
        var lead = end - 1;
        var cont: usize = 0;
        while (lead > start and (s[lead] & 0xC0) == 0x80 and cont < 3) : (cont += 1) {
            lead -= 1;
        }
        const seq_len = std.unicode.utf8ByteSequenceLength(s[lead]) catch return std.mem.trim(u8, s, " \t\n\r\x0b\x0c");
        if (lead + seq_len != end) return std.mem.trim(u8, s, " \t\n\r\x0b\x0c");
        const cp = std.unicode.utf8Decode(s[lead..end]) catch return std.mem.trim(u8, s, " \t\n\r\x0b\x0c");
        if (!isStringNumberWhitespace(cp)) break;
        end = lead;
    }
    return s[start..end];
}

/// Parse a string to a number per ToNumber(string): trims ECMAScript
/// StrWhiteSpace, empty string is 0, otherwise float parse or NaN.
pub fn stringToNumber(s: []const u8, flat: bool) f64 {
    const nan = std.math.nan(f64);
    const trimmed = trimStringNumberWhitespace(s, flat);
    if (trimmed.len == 0) return 0;
    // Numeric separators (`_`) are a *source* lexical feature and never valid in
    // a runtime ToNumber(String) — `Number("1_0")` is NaN, not 10. (Zig's
    // parseFloat would otherwise accept them.)
    if (std.mem.indexOfScalar(u8, trimmed, '_') != null) return nan;
    // `Infinity` with an optional sign and exact casing (Zig also accepts
    // "inf"/"infinity"/"nan", which JS does not).
    if (std.mem.eql(u8, trimmed, "Infinity") or std.mem.eql(u8, trimmed, "+Infinity")) return std.math.inf(f64);
    if (std.mem.eql(u8, trimmed, "-Infinity")) return -std.math.inf(f64);
    // Non-decimal integer literals: `0x`/`0o`/`0b` (unsigned, no sign, no '.').
    if (trimmed.len > 2 and trimmed[0] == '0') {
        const radix: ?u8 = switch (trimmed[1]) {
            'x', 'X' => 16,
            'o', 'O' => 8,
            'b', 'B' => 2,
            else => null,
        };
        if (radix) |r| {
            // Exact single-rounding IEEE-754 conversion for power-of-two radix
            // literals (0x/0o/0b) using 53-bit significand + guard/sticky bits,
            // avoiding iterative f64 double-rounding above 2^53.
            const bits_per_digit: u3 = switch (r) {
                16 => 4,
                8 => 3,
                else => 1,
            };
            var sig: u64 = 0;
            var sig_bits: u32 = 0;
            var guard = false;
            var sticky = false;
            var extra_bits: i32 = 0;
            for (trimmed[2..]) |c| {
                const d = std.fmt.charToDigit(c, r) catch return nan;
                var shift: u3 = bits_per_digit;
                while (shift > 0) {
                    shift -= 1;
                    const bit: u64 = (@as(u64, d) >> shift) & 1;
                    if (sig_bits == 0) {
                        if (bit == 0) continue;
                        sig = 1;
                        sig_bits = 1;
                    } else if (sig_bits < 53) {
                        sig = (sig << 1) | bit;
                        sig_bits += 1;
                    } else if (sig_bits == 53) {
                        guard = bit != 0;
                        sig_bits = 54;
                        if (extra_bits <= 2048) extra_bits += 1;
                    } else {
                        if (bit != 0) sticky = true;
                        if (extra_bits <= 2048) extra_bits += 1;
                    }
                }
            }
            if (sig_bits == 0) return 0.0;
            if (guard and (sticky or (sig & 1) != 0)) {
                sig += 1;
                if (sig == (@as(u64, 1) << 53)) {
                    sig >>= 1;
                    if (extra_bits <= 2048) extra_bits += 1;
                }
            }
            if (extra_bits > 1024) return std.math.inf(f64);
            return std.math.ldexp(@as(f64, @floatFromInt(sig)), extra_bits);
        }
    }
    // A decimal literal: restrict to the StrDecimalLiteral character set so Zig's
    // parseFloat can't accept its extensions (hex floats, "inf"/"nan"); the parse
    // still rejects malformed combinations (e.g. "1e", "1.2.3") as NaN.
    for (trimmed) |c| switch (c) {
        '0'...'9', '.', 'e', 'E', '+', '-' => {},
        else => return nan,
    };
    return std.fmt.parseFloat(f64, trimmed) catch nan;
}

/// Strict equality (===).
pub fn strictEquals(a: Value, b: Value) bool {
    return switch (a.kind()) {
        .undefined => b.isUndefined(),
        .null => b.isNull(),
        .boolean => b.isBoolean() and b.asBool() == a.asBool(),
        .number => b.isNumber() and b.asNum() == a.asNum(),
        .string => b.isString() and a.asStringCell().eql(b.asStringCell()),
        // BigInt is a primitive: `===` compares its value, not object identity.
        .object => if (a.asObj().is_bigint)
            (b.isObject() and b.asObj().is_bigint and bigIntEquals(a.asObj(), b.asObj()))
        else
            (b.isObject() and b.asObj() == a.asObj() and !b.asObj().is_bigint),
    };
}

/// SameValueZero: strict equality except NaN equals NaN (and +0 equals -0).
/// Used by `Array.prototype.includes` and Map/Set key comparison.
pub fn sameValueZero(a: Value, b: Value) bool {
    if (a.isNumber() and b.isNumber()) {
        if (std.math.isNan(a.asNum()) and std.math.isNan(b.asNum())) return true;
        return a.asNum() == b.asNum();
    }
    return strictEquals(a, b);
}

/// SameValue(x, y) (ECMA-262 7.2.11): like SameValueZero, but distinguishes
/// +0 from -0 — SameValue(+0, -0) is false, while SameValue(NaN, NaN) is true.
/// Used by the Proxy [[Get]]/[[Set]] invariants and Object.is.
pub fn sameValue(a: Value, b: Value) bool {
    if (a.isNumber() and b.isNumber()) {
        const x = a.asNum();
        const y = b.asNum();
        if (std.math.isNan(x) and std.math.isNan(y)) return true;
        // Zeros compare equal only when their sign bits agree (+0 vs -0 differ).
        if (x == 0 and y == 0) return std.math.signbit(x) == std.math.signbit(y);
        return x == y;
    }
    return strictEquals(a, b);
}

fn bigIntEqualsF64(big_obj: *const Object, num: f64) bool {
    if (!std.math.isFinite(num) or @trunc(num) != num) return false;
    if (num == 0) return big_obj.bigIntText() == null and big_obj.bigIntValue() == 0;
    const bits: u64 = @bitCast(num);
    const neg = (bits >> 63) != 0;
    const exp: i32 = @as(i32, @intCast((bits >> 52) & 0x7FF)) - 1023;
    const mant: u64 = (bits & ((@as(u64, 1) << 52) - 1)) | (@as(u64, 1) << 52);
    if (big_obj.bigIntText()) |text| {
        if (exp < 127) return false; // fits in i128, while bigIntText() is strictly outside i128
        const text_neg = text.len > 0 and text[0] == '-';
        if (text_neg != neg) return false;
        const expected = if (text_neg) text[1..] else text;
        // Exact decimal expansion of mant * 2^(exp - 52) in base 10^9 limbs
        // (max 2^1024 < 10^309 → at most 36 limbs, stack-only).
        var limbs: [40]u32 = @splat(0);
        const base: u64 = 1_000_000_000;
        limbs[0] = @intCast(mant % base);
        limbs[1] = @intCast(mant / base);
        var len: usize = if (limbs[1] != 0) 2 else 1;
        var rem_shift: u32 = @intCast(exp - 52);
        while (rem_shift > 0) {
            const step: u5 = @intCast(@min(rem_shift, 29));
            var carry: u64 = 0;
            for (0..len) |i| {
                const v = (@as(u64, limbs[i]) << step) + carry;
                limbs[i] = @intCast(v % base);
                carry = v / base;
            }
            if (carry != 0) {
                limbs[len] = @intCast(carry);
                len += 1;
            }
            rem_shift -= step;
        }
        var dec_buf: [360]u8 = undefined;
        var pos: usize = 0;
        const head = std.fmt.bufPrint(dec_buf[pos..], "{d}", .{limbs[len - 1]}) catch return false;
        pos += head.len;
        var idx = len - 1;
        while (idx > 0) {
            idx -= 1;
            const part = std.fmt.bufPrint(dec_buf[pos..], "{d:0>9}", .{limbs[idx]}) catch return false;
            pos += part.len;
        }
        return std.mem.eql(u8, dec_buf[0..pos], expected);
    }
    const big: i128 = big_obj.bigIntValue();
    if (exp >= 127) {
        return exp == 127 and neg and mant == (@as(u64, 1) << 52) and big == std.math.minInt(i128);
    }
    const mag: u128 = if (exp < 52)
        @as(u128, mant >> @intCast(52 - exp))
    else
        @as(u128, mant) << @intCast(exp - 52);
    if (neg) return big < 0 and @abs(big) == mag;
    return big >= 0 and @as(u128, @intCast(big)) == mag;
}

/// ECMA-262 7.1.14 `StringToBigInt` equality against an existing BigInt cell.
/// Handles full ECMAScript `StrWhiteSpace`, empty string → `0n`, non-decimal
/// `0x`/`0o`/`0b` prefixes, optional `+`/`-` decimal signs, rejects numeric
/// separators `_`, and supports arbitrary-precision `bigIntText()`.
fn stringToBigIntEquals(big_obj: *const Object, cell: *const StringCell) bool {
    const trimmed = trimStringNumberWhitespace(cell.bytes, strcell.isFlatLatin1(cell.hashState()));
    if (trimmed.len == 0) {
        return big_obj.bigIntText() == null and big_obj.bigIntValue() == 0;
    }
    if (std.mem.indexOfScalar(u8, trimmed, '_') != null) return false;

    // Non-decimal unsigned integer literals (`0x`/`0o`/`0b`).
    if (trimmed.len >= 2 and trimmed[0] == '0' and (trimmed[1] == 'x' or trimmed[1] == 'X' or trimmed[1] == 'o' or trimmed[1] == 'O' or trimmed[1] == 'b' or trimmed[1] == 'B')) {
        const digits = trimmed[2..];
        if (digits.len == 0) return false;
        const radix: u8 = switch (trimmed[1]) {
            'x', 'X' => 16,
            'o', 'O' => 8,
            else => 2,
        };
        for (digits) |c| {
            _ = std.fmt.charToDigit(c, radix) catch return false;
        }
        if (big_obj.bigIntText()) |text| {
            if (text.len > 0 and text[0] == '-') return false;
            // Strip leading zeros and reject impossible bit-lengths in O(1)
            // before allocating any conversion buffers (#101).
            var nz: usize = 0;
            while (nz + 1 < digits.len and digits[nz] == '0') nz += 1;
            const canon_digits = digits[nz..];
            if (canon_digits.len == 1 and canon_digits[0] == '0') return std.mem.eql(u8, text, "0");
            const bits_per_digit: usize = switch (radix) {
                16 => 4,
                8 => 3,
                else => 1,
            };
            // `text.len` decimal digits represent values in [10^(L-1), 10^L - 1].
            // Since 2^10 = 1024 > 10^3 = 1000, bit_len <= text.len * 4 and
            // bit_len >= (text.len - 1) * 3. Reject out-of-range strings immediately.
            const min_bits: usize = (canon_digits.len - 1) *| bits_per_digit + 1;
            const max_bits: usize = canon_digits.len *| bits_per_digit;
            if (min_bits > text.len *| 4) return false;
            if (text.len > 1 and max_bits < (text.len - 1) *| 3) return false;
            // Convert non-decimal digits to canonical base-10 string in base-10^9 limbs;
            // use the object's accounted backing allocator when the stack buffer
            // overflows rather than bypassing BudgetAllocator (#101).
            const base: u64 = 1_000_000_000;
            var stack_limbs: [256]u32 = @splat(0);
            var limb_len: usize = 1;
            var heap_limbs: std.ArrayListUnmanaged(u32) = .empty;
            const heap_alloc = big_obj.backingAllocatorIfActive() orelse
                (if (gc_runtime.activeObjectBacking()) |b| b.allocator else NativeArrayBufferHandle.global_allocator);
            defer heap_limbs.deinit(heap_alloc);
            var use_heap = false;
            for (canon_digits) |c| {
                var carry: u64 = std.fmt.charToDigit(c, radix) catch return false;
                if (!use_heap) {
                    for (0..limb_len) |idx| {
                        const v = @as(u64, stack_limbs[idx]) * radix + carry;
                        stack_limbs[idx] = @intCast(v % base);
                        carry = v / base;
                    }
                    if (carry != 0) {
                        if (limb_len < stack_limbs.len) {
                            stack_limbs[limb_len] = @intCast(carry);
                            limb_len += 1;
                        } else {
                            heap_limbs.ensureTotalCapacity(heap_alloc, limb_len + 16) catch return false;
                            heap_limbs.appendSliceAssumeCapacity(stack_limbs[0..limb_len]);
                            heap_limbs.appendAssumeCapacity(@intCast(carry));
                            use_heap = true;
                        }
                    }
                } else {
                    for (heap_limbs.items) |*limb| {
                        const v = @as(u64, limb.*) * radix + carry;
                        limb.* = @intCast(v % base);
                        carry = v / base;
                    }
                    if (carry != 0) {
                        heap_limbs.append(heap_alloc, @intCast(carry)) catch return false;
                    }
                }
            }
            const active_limbs: []const u32 = if (use_heap) heap_limbs.items else stack_limbs[0..limb_len];
            if (!use_heap and active_limbs.len * 9 + 16 <= 2400) {
                var dec_buf: [2400]u8 = undefined;
                var pos: usize = 0;
                const head = std.fmt.bufPrint(dec_buf[pos..], "{d}", .{active_limbs[active_limbs.len - 1]}) catch return false;
                pos += head.len;
                var li = active_limbs.len - 1;
                while (li > 0) {
                    li -= 1;
                    const part = std.fmt.bufPrint(dec_buf[pos..], "{d:0>9}", .{active_limbs[li]}) catch return false;
                    pos += part.len;
                }
                return std.mem.eql(u8, dec_buf[0..pos], text);
            }
            var dec_list: std.ArrayListUnmanaged(u8) = .empty;
            defer dec_list.deinit(heap_alloc);
            dec_list.ensureTotalCapacity(heap_alloc, active_limbs.len * 9 + 16) catch return false;
            var tmp_part: [16]u8 = undefined;
            const head = std.fmt.bufPrint(&tmp_part, "{d}", .{active_limbs[active_limbs.len - 1]}) catch return false;
            dec_list.appendSlice(heap_alloc, head) catch return false;
            var li = active_limbs.len - 1;
            while (li > 0) {
                li -= 1;
                const part = std.fmt.bufPrint(&tmp_part, "{d:0>9}", .{active_limbs[li]}) catch return false;
                dec_list.appendSlice(heap_alloc, part) catch return false;
            }
            return std.mem.eql(u8, dec_list.items, text);
        }
        const big = big_obj.bigIntValue();
        if (big < 0) return false;
        const parsed = std.fmt.parseUnsigned(u128, digits, radix) catch return false;
        return parsed == @as(u128, @intCast(big));
    }

    // Signed decimal integer literal.
    var neg = false;
    var digits = trimmed;
    if (digits[0] == '+' or digits[0] == '-') {
        neg = digits[0] == '-';
        digits = digits[1..];
    }
    if (digits.len == 0) return false;
    for (digits) |c| if (c < '0' or c > '9') return false;
    // Strip leading zeros for canonical decimal comparison.
    var nz: usize = 0;
    while (nz + 1 < digits.len and digits[nz] == '0') nz += 1;
    const canon_digits = digits[nz..];
    if (canon_digits.len == 1 and canon_digits[0] == '0') {
        return big_obj.bigIntText() == null and big_obj.bigIntValue() == 0;
    }

    if (big_obj.bigIntText()) |text| {
        const text_neg = text.len > 0 and text[0] == '-';
        if (text_neg != neg) return false;
        const expected = if (text_neg) text[1..] else text;
        return std.mem.eql(u8, canon_digits, expected);
    }

    const big = big_obj.bigIntValue();
    if (neg) {
        if (big >= 0) return false;
        const mag = std.fmt.parseUnsigned(u128, canon_digits, 10) catch return false;
        return mag == @abs(big);
    }
    if (big < 0) return false;
    const mag = std.fmt.parseUnsigned(u128, canon_digits, 10) catch return false;
    return mag == @as(u128, @intCast(big));
}

/// Abstract Equality Comparison (==), simplified for the v1 value set.
pub fn looseEquals(a: Value, b: Value) bool {
    if (a.kind() == b.kind()) {
        return strictEquals(a, b);
    }
    if ((a.isNull() and b.isUndefined()) or (a.isUndefined() and b.isNull())) return true;
    // An [[IsHTMLDDA]] object is loosely equal to null and undefined.
    if ((a.isObject() and a.asObj().behavior.is_htmldda) and (b.isNull() or b.isUndefined())) return true;
    if ((b.isObject() and b.asObj().behavior.is_htmldda) and (a.isNull() or a.isUndefined())) return true;
    // BigInt == Number/Boolean/String: compare mathematically (exact against f64,
    // including BigInts > i128).
    const a_big = a.isObject() and a.asObj().is_bigint;
    const b_big = b.isObject() and b.asObj().is_bigint;
    if (a_big != b_big) {
        const big_obj = if (a_big) a.asObj() else b.asObj();
        const other = if (a_big) b else a;
        return switch (other.kind()) {
            .number => bigIntEqualsF64(big_obj, other.asNum()),
            .boolean => big_obj.bigIntText() == null and big_obj.bigIntValue() == @as(i128, if (other.asBool()) 1 else 0),
            .string => stringToBigIntEquals(big_obj, other.asStringCell()),
            else => false,
        };
    }
    switch (a.kind()) {
        .number, .string, .boolean => switch (b.kind()) {
            .number, .string, .boolean => return a.toNumber() == b.toNumber(),
            else => {},
        },
        else => {},
    }
    return false;
}

test "Object named metadata keyed context disperses default collisions exactly" {
    const family_len = 24;
    var storage: [family_len][32]u8 = undefined;
    var lengths: [family_len]usize = undefined;
    const default_context = ObjectNameHashContext{ .seed = 0 };
    const keyed_context = ObjectNameHashContext{ .seed = 0xd23b_6491_a7ce_580f };
    var found: usize = 0;
    var candidate: usize = 0;
    while (found < family_len) : (candidate += 1) {
        const key = try std.fmt.bufPrint(&storage[found], "metadata-collision-{d}", .{candidate});
        if (default_context.hash(key) & 0xff != 0) continue;
        lengths[found] = key.len;
        found += 1;
    }

    var keyed_buckets: [4]u64 = @splat(0);
    for (storage, lengths) |bytes, len| {
        const bucket: u8 = @truncate(keyed_context.hash(bytes[0..len]));
        keyed_buckets[bucket / 64] |= @as(u64, 1) << @intCast(bucket % 64);
    }
    var dispersed: usize = 0;
    for (keyed_buckets) |bits| dispersed += @popCount(bits);
    try std.testing.expect(dispersed > family_len / 2);

    var map: ObjectNameMapUnmanaged(u8) = .{};
    defer map.deinit(std.testing.allocator);
    try map.put(std.testing.allocator, "name\x00left", 1, keyed_context);
    try map.put(std.testing.allocator, "name\x00right", 2, keyed_context);
    try std.testing.expectEqual(@as(?u8, 1), map.get(keyed_context, "name\x00left"));
    try std.testing.expectEqual(@as(?u8, 2), map.get(keyed_context, "name\x00right"));
    try std.testing.expect(map.get(keyed_context, "name\x00missing") == null);
    try std.testing.expectEqual(
        @sizeOf(std.StringHashMapUnmanaged(u8)),
        @sizeOf(ObjectNameMapUnmanaged(u8)),
    );
}

test "Object named metadata competing first writers share one context" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    var gpa: std.heap.DebugAllocator(.{ .thread_safe = true }) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    const Owner = CApiObjectOwner;
    const finishOwner = struct {
        fn finish(_: *Owner) void {}
    }.finish;
    var owner = Owner{
        .allocator = allocator,
        .class_ref = null,
        .finish_fn = finishOwner,
    };
    var object = Object{};
    var descriptor_cell = Object{};
    try object.setCApiObjectOwner(allocator, &owner);
    defer {
        owner.finishOnce();
        const storage_state = object.storageState().?;
        const cold = object.coldState().?;
        if (object.accessorsMap()) |accessors| {
            var keys = accessors.keyIterator();
            while (keys.next()) |key| allocator.free(key.*);
            accessors.deinit(allocator);
            allocator.destroy(accessors);
        }
        if (object.attrsMap()) |attrs| {
            var keys = attrs.keyIterator();
            while (keys.next()) |key| allocator.free(key.*);
            attrs.deinit(allocator);
            allocator.destroy(attrs);
        }
        if (object.privateBrands()) |brands| {
            var keys = brands.keyIterator();
            while (keys.next()) |key| allocator.free(key.*);
            brands.deinit(allocator);
            allocator.destroy(brands);
        }
        if (object.keyOrder()) |order| {
            for (order.items) |entry| if (entry.owned) allocator.free(entry.key);
            order.deinit(allocator);
            allocator.destroy(order);
        }
        allocator.destroy(cold);
        allocator.destroy(storage_state);
    }

    var start = std.atomic.Value(bool).init(false);
    const Worker = struct {
        fn run(target: *Object, alloc: std.mem.Allocator, cell: *Object, start_flag: *std.atomic.Value(bool), operation: u8) void {
            while (!start_flag.load(.acquire)) std.atomic.spinLoopHint();
            switch (operation) {
                0 => target.setAttr(alloc, "attr\x00name", .{ .writable = false }) catch @panic("setAttr failed"),
                1 => target.setAccessor(alloc, "accessor\x00name", Value.num(7), null) catch @panic("setAccessor failed"),
                2 => target.addPrivateBrand(alloc, "brand\x00name") catch @panic("addPrivateBrand failed"),
                3 => _ = target.installCustomAccessorDescriptorCell("custom\x00name", cell) catch @panic("custom descriptor failed"),
                else => unreachable,
            }
        }
    };
    var threads: [4]std.Thread = undefined;
    for (&threads, 0..) |*thread, operation|
        thread.* = try std.Thread.spawn(.{}, Worker.run, .{ &object, allocator, &descriptor_cell, &start, @as(u8, @intCast(operation)) });
    start.store(true, .release);
    for (threads) |thread| thread.join();

    const hash_context = object.storageState().?.namedHashContext() orelse return error.TestUnexpectedResult;
    try std.testing.expect(!object.getAttr("attr\x00name").writable);
    try std.testing.expectEqual(@as(f64, 7), object.getAccessor("accessor\x00name").?.get.?.asNum());
    try std.testing.expect(object.hasPrivateBrand("brand\x00name"));
    try std.testing.expectEqual(&descriptor_cell, object.customAccessorDescriptorCell("custom\x00name").?);
    try std.testing.expect(object.attrsMap().?.contains(hash_context, "attr\x00name"));
    try std.testing.expect(object.accessorsMap().?.contains(hash_context, "accessor\x00name"));
    try std.testing.expect(object.privateBrands().?.contains(hash_context, "brand\x00name"));
    try std.testing.expect(owner.custom_accessor_cells.contains(hash_context, "custom\x00name"));
}

test "Object named metadata first accessor insertion is failure atomic" {
    var shape_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer shape_arena.deinit();
    const root = try Shape.createRoot(shape_arena.allocator());
    const occupied = try root.transition("existing");
    var observed_failure = false;
    var observed_success = false;

    for (0..16) |fail_index| {
        var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer backing.deinit();
        var failing: std.testing.FailingAllocator = .init(backing.allocator(), .{ .fail_index = fail_index });
        var object = Object{ .shape = occupied };
        object.inline_slots[0] = Value.num(1);

        if (object.setAccessor(failing.allocator(), "accessor\x00oom", Value.num(7), null)) |_| {
            observed_success = true;
            try std.testing.expect(object.storageState().?.namedHashContext() != null);
            try std.testing.expectEqual(@as(f64, 7), object.getAccessor("accessor\x00oom").?.get.?.asNum());
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            observed_failure = true;
            try std.testing.expect(object.getAccessor("accessor\x00oom") == null);
            if (object.storageState()) |storage_state| try std.testing.expect(storage_state.namedHashContext() == null);
            var snapshot = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer snapshot.deinit();
            const keys = try object.ownKeys(snapshot.allocator());
            try std.testing.expectEqual(@as(usize, 1), keys.len);
            try std.testing.expectEqualStrings("existing", keys[0]);
        }
    }
    try std.testing.expect(observed_failure);
    try std.testing.expect(observed_success);
}

test "Object named metadata data descriptor rollback removes first context" {
    var shape_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer shape_arena.deinit();
    const root = try Shape.createRoot(shape_arena.allocator());
    var no_memory: [0]u8 = .{};
    var failing = std.heap.FixedBufferAllocator.init(&no_memory);
    root.owner.arena = failing.allocator();

    var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer backing.deinit();
    var object = Object{};
    try std.testing.expectError(
        error.OutOfMemory,
        object.setOwnWithAttr(
            backing.allocator(),
            root,
            "descriptor\x00oom",
            Value.num(1),
            .{ .writable = false },
        ),
    );
    try std.testing.expect(object.getOwn("descriptor\x00oom") == null);
    try std.testing.expectEqual(PropAttr{}, object.getAttr("descriptor\x00oom"));
    try std.testing.expect(object.storageState().?.namedHashContext() == null);
    try std.testing.expectEqual(@as(usize, 0), object.attrsMap().?.count());
}

test "Object named metadata singleton allocation failures do not publish context" {
    var backing = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer backing.deinit();
    const allocator = backing.allocator();

    var attr_object = Object{};
    const attr_cold = try attr_object.ensureCold(allocator);
    const attrs = try allocator.create(ObjectNameMapUnmanaged(PropAttr));
    attrs.* = .{};
    attr_cold.attrs = attrs;
    var attr_failure: std.testing.FailingAllocator = .init(allocator, .{ .fail_index = 0 });
    try std.testing.expectError(
        error.OutOfMemory,
        attr_object.setAttr(attr_failure.allocator(), "attr\x00oom", .{ .writable = false }),
    );
    try std.testing.expectEqual(@as(usize, 0), attrs.count());
    try std.testing.expect(attr_object.storageState().?.namedHashContext() == null);

    var brand_object = Object{};
    const brand_cold = try brand_object.ensureCold(allocator);
    const brands = try allocator.create(ObjectNameMapUnmanaged(void));
    brands.* = .{};
    brand_cold.private_brands = brands;
    var brand_failure: std.testing.FailingAllocator = .init(allocator, .{ .fail_index = 0 });
    try std.testing.expectError(
        error.OutOfMemory,
        brand_object.addPrivateBrand(brand_failure.allocator(), "brand\x00oom"),
    );
    try std.testing.expectEqual(@as(usize, 0), brands.count());
    try std.testing.expect(brand_object.storageState().?.namedHashContext() == null);

    const Owner = CApiObjectOwner;
    const finishOwner = struct {
        fn finish(_: *Owner) void {}
    }.finish;
    var owner = Owner{
        .allocator = allocator,
        .class_ref = null,
        .finish_fn = finishOwner,
    };
    var custom_object = Object{};
    var descriptor_cell = Object{};
    try custom_object.setCApiObjectOwner(allocator, &owner);
    var custom_failure: std.testing.FailingAllocator = .init(allocator, .{ .fail_index = 0 });
    owner.allocator = custom_failure.allocator();
    try std.testing.expectError(
        error.OutOfMemory,
        custom_object.installCustomAccessorDescriptorCell("custom\x00oom", &descriptor_cell),
    );
    try std.testing.expectEqual(@as(usize, 0), owner.custom_accessor_cells.count());
    try std.testing.expect(custom_object.storageState().?.namedHashContext() == null);
}

test "Object named metadata shape scratch indexes do not persist a context" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const allocator = arena_state.allocator();

    const root = try Shape.createRoot(allocator);
    const occupied = try root.transition("shape\x00name");
    var shaped = Object{ .shape = occupied };
    shaped.inline_slots[0] = Value.num(1);
    const keys = try shaped.ownKeys(allocator);
    try std.testing.expectEqual(@as(usize, 1), keys.len);
    try std.testing.expectEqualStrings("shape\x00name", keys[0]);
    try std.testing.expect(shaped.storageState() == null);

    try shaped.ensureKeyOrder(allocator);
    try std.testing.expect(shaped.storageState().?.namedHashContext() == null);
    try std.testing.expectEqual(@as(usize, 1), shaped.keyOrder().?.items.len);
}

test "object named properties serialize concurrent same-name writes" {
    const root = try Shape.createRoot(std.heap.page_allocator);
    var object = Object{};

    const Worker = struct {
        fn run(o: *Object, root_shape: *Shape, n: usize) void {
            o.setOwn(std.heap.page_allocator, root_shape, "shared", Value.num(@floatFromInt(n))) catch @panic("setOwn failed");
            _ = o.getOwn("shared") orelse @panic("missing shared property");
        }
    };

    var threads: [8]std.Thread = undefined;
    for (&threads, 0..) |*thread, i| {
        thread.* = try std.Thread.spawn(.{}, Worker.run, .{ &object, root, i });
    }
    for (threads) |thread| thread.join();

    const value = object.getOwn("shared") orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(usize, 1), object.slotsItems().len);
    try std.testing.expectEqual(@as(?u32, 0), object.shape.?.lookup("shared"));
    try std.testing.expect(value.isNumber());
}

test "ordinary named descriptor snapshots are coherent across representations" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try Shape.createRoot(arena);
    var object = Object{};
    try object.setOwn(arena, root, "field", Value.num(17));
    try object.setAttr(arena, "field", .{ .writable = false, .enumerable = true, .configurable = false });

    const previous = Object.property_snapshot_locks_enabled.swap(false, .acq_rel);
    defer Object.property_snapshot_locks_enabled.store(previous, .release);
    object_profile.reset();
    defer object_profile.disable();
    switch (object.namedOwnPropertySnapshot("field")) {
        .data => |own| {
            try std.testing.expectEqual(@as(f64, 17), own.value.asNum());
            try std.testing.expectEqual(object.shape.?, own.shape);
            try std.testing.expectEqual(@as(u32, 0), own.slot);
            try std.testing.expect(!own.attr.writable);
            try std.testing.expect(own.attr.enumerable);
            try std.testing.expect(!own.attr.configurable);
        },
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expectEqual(@as(u64, 0), object_profile.snapshot().object_property_lock_acquires);

    Object.property_snapshot_locks_enabled.store(true, .release);
    object_profile.reset();
    switch (object.namedOwnPropertySnapshot("field")) {
        .data => |own| {
            try std.testing.expectEqual(@as(f64, 17), own.value.asNum());
            try std.testing.expectEqual(object.shape.?, own.shape);
            try std.testing.expectEqual(@as(u32, 0), own.slot);
            try std.testing.expect(!own.attr.writable);
            try std.testing.expect(own.attr.enumerable);
            try std.testing.expect(!own.attr.configurable);
        },
        else => return error.TestUnexpectedResult,
    }
    const locked_profile = object_profile.snapshot();
    try std.testing.expectEqual(@as(u64, 1), locked_profile.object_property_lock_acquires);
    try std.testing.expectEqual(@as(u64, 1), locked_profile.object_property_named_snapshot_acquires);

    try object.setAccessor(arena, "field", Value.num(3), Value.num(5));
    object_profile.reset();
    switch (object.namedOwnPropertySnapshot("field")) {
        .accessor => |own| {
            try std.testing.expectEqual(@as(f64, 3), own.get.?.asNum());
            try std.testing.expectEqual(@as(f64, 5), own.set.?.asNum());
        },
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expectEqual(@as(u64, 0), object_profile.snapshot().object_property_lock_acquires);
    try std.testing.expect(object.namedOwnPropertySnapshot("missing") == .absent);
}

test "cached deletion transitions preserve an existing data write" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try Shape.createRoot(arena);
    var keeper = Object{};
    var deleter = Object{};
    for ([_]*Object{ &keeper, &deleter }) |object| {
        try object.setOwn(arena, root, "a", Value.num(1));
        try object.setOwn(arena, root, "b", Value.num(2));
    }
    const shared_shape = keeper.shape.?;
    try std.testing.expectEqual(shared_shape, deleter.shape.?);

    try std.testing.expect(try deleter.deleteNamedDataOwn(arena, root, "a"));
    try keeper.setOwnUnpublished(arena, root, "a", Value.num(9));

    try std.testing.expectEqual(shared_shape, keeper.shape.?);
    try std.testing.expectEqual(@as(f64, 9), keeper.getOwn("a").?.asNum());
    try std.testing.expectEqual(@as(f64, 2), keeper.getOwn("b").?.asNum());
    try std.testing.expect(deleter.getOwn("a") == null);

    try deleter.setOwnUnpublished(arena, root, "a", Value.num(7));
    try std.testing.expectEqual(shared_shape, deleter.shape.?);
    try std.testing.expectEqual(@as(f64, 7), deleter.getOwn("a").?.asNum());
    try std.testing.expectEqual(@as(f64, 2), deleter.getOwn("b").?.asNum());
}

test "stable own data key snapshots preserve order and revalidate representation" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try Shape.createRoot(arena);
    var object = Object{};
    try object.setOwn(arena, root, "first", Value.num(1));
    try object.setOwn(arena, root, "later", Value.num(3));

    const keys = (try object.stableOwnDataKeysSnapshot(arena)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 2), keys.len);
    try std.testing.expectEqualStrings("first", keys[0].name);
    try std.testing.expectEqualStrings("later", keys[1].name);
    try std.testing.expectEqual(@as(f64, 1), object.valueAtStableOwnDataKey(keys[0]).?.asNum());
    try std.testing.expectEqual(@as(f64, 3), object.valueAtStableOwnDataKey(keys[1]).?.asNum());

    // A value update keeps the Shape and must be read live, not frozen with the
    // key snapshot. Deletion invalidates the slot; re-add may converge on the
    // same immutable Shape and is again safe to read at that Shape's slot.
    try object.setOwn(arena, root, "later", Value.num(9));
    try std.testing.expectEqual(@as(f64, 9), object.valueAtStableOwnDataKey(keys[1]).?.asNum());
    try std.testing.expect(try object.deleteNamedDataOwn(arena, root, "later"));
    try std.testing.expect(object.valueAtStableOwnDataKey(keys[1]) == null);
    try object.setOwn(arena, root, "later", Value.num(11));
    try std.testing.expectEqual(@as(f64, 11), object.valueAtStableOwnDataKey(keys[1]).?.asNum());
    try object.setAccessor(arena, "later", Value.num(17), null);
    try std.testing.expect(object.valueAtStableOwnDataKey(keys[1]) == null);

    var attributed = Object{};
    try attributed.setOwn(arena, root, "field", Value.num(1));
    try attributed.setAttr(arena, "field", .{ .enumerable = false });
    try std.testing.expect((try attributed.stableOwnDataKeysSnapshot(arena)) == null);
}

test "stable own data snapshots lock only after parallel publication" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try Shape.createRoot(arena);
    var object = Object{};
    try object.setOwn(arena, root, "field", Value.num(17));

    const previous = Object.property_snapshot_locks_enabled.swap(false, .acq_rel);
    defer Object.property_snapshot_locks_enabled.store(previous, .release);
    object_profile.reset();
    defer object_profile.disable();
    const unlocked_keys = (try object.stableOwnDataKeysSnapshot(arena)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(f64, 17), object.valueAtStableOwnDataKey(unlocked_keys[0]).?.asNum());
    try std.testing.expectEqual(@as(u64, 0), object_profile.snapshot().object_property_lock_acquires);

    Object.property_snapshot_locks_enabled.store(true, .release);
    object_profile.reset();
    const locked_keys = (try object.stableOwnDataKeysSnapshot(arena)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(f64, 17), object.valueAtStableOwnDataKey(locked_keys[0]).?.asNum());
    const profile = object_profile.snapshot();
    try std.testing.expectEqual(@as(u64, 2), profile.object_property_lock_acquires);
    try std.testing.expectEqual(@as(u64, 2), profile.object_property_named_snapshot_acquires);
}

test "sparse Array hole index disperses chosen default-seed collisions exactly" {
    const target_mask: usize = 1023;
    const collision_count: usize = 32;
    var indices: [collision_count]usize = undefined;
    var found: usize = 0;
    var candidate: usize = 0;
    while (found != indices.len) : (candidate += 1) {
        if ((std.hash.Wyhash.hash(0, std.mem.asBytes(&candidate)) & target_mask) != 0) continue;
        indices[found] = candidate;
        found += 1;
    }

    const keyed_context = SparseArrayIndexHashContext{ .seed = 0x4152_5241_595f_0001 };
    var occupied: [target_mask + 1]bool = @splat(false);
    var occupied_count: usize = 0;
    var index: SparseArrayHoleIndex = .empty;
    defer index.deinit(std.testing.allocator);
    for (indices) |chosen| {
        try std.testing.expectEqual(@as(u64, 0), std.hash.Wyhash.hash(0, std.mem.asBytes(&chosen)) & target_mask);
        const bucket: usize = @intCast(keyed_context.hash(chosen) & target_mask);
        if (!occupied[bucket]) {
            occupied[bucket] = true;
            occupied_count += 1;
        }
        try index.putContext(std.testing.allocator, chosen, {}, keyed_context);
    }
    try std.testing.expect(occupied_count > collision_count / 2);
    try std.testing.expectEqual(collision_count, index.count());
    for (indices) |chosen| try std.testing.expect(index.containsContext(chosen, keyed_context));
    try std.testing.expect(!index.containsContext(std.math.maxInt(usize), keyed_context));
}

test "sparse Array hole index publication is failure atomic and retryable" {
    var shape_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer shape_arena.deinit();
    const root = try Shape.createRoot(shape_arena.allocator());
    var observed_failures: usize = 0;
    var observed_success = false;

    for (0..16) |fail_index| {
        var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer scratch.deinit();
        var failing: std.testing.FailingAllocator = .init(scratch.allocator(), .{ .fail_index = fail_index });
        var object = Object{ .shape = root };
        object.markHole(failing.allocator(), 17) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expect(object.holesMap() == null);
            observed_failures += 1;

            failing.fail_index = std.math.maxInt(usize);
            try object.markHole(failing.allocator(), 17);
            try std.testing.expect(object.isHole(17));
            object.clearHole(17);
            try std.testing.expect(!object.isHole(17));
            continue;
        };
        try std.testing.expect(object.isHole(17));
        observed_success = true;
        break;
    }
    try std.testing.expect(observed_failures >= 4);
    try std.testing.expect(observed_success);
}

test "initialized data descriptors publish with one lock and preserve low-level state" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try Shape.createRoot(arena);
    var object = Object{};
    const frozen = PropAttr{ .writable = false, .enumerable = false, .configurable = true };

    object_profile.reset();
    defer object_profile.disable();
    try object.setOwnWithAttr(arena, root, "field", Value.num(17), frozen);
    try std.testing.expectEqual(@as(u64, 1), object_profile.snapshot().object_property_lock_acquires);
    switch (object.namedOwnPropertySnapshot("field")) {
        .data => |own| {
            try std.testing.expectEqual(@as(f64, 17), own.value.asNum());
            try std.testing.expectEqual(frozen, own.attr);
        },
        else => return error.TestUnexpectedResult,
    }

    const replacement = PropAttr{ .writable = true, .enumerable = false, .configurable = false };
    object_profile.reset();
    try object.setOwnWithAttr(arena, root, "field", Value.num(23), replacement);
    try std.testing.expectEqual(@as(u64, 1), object_profile.snapshot().object_property_lock_acquires);
    switch (object.namedOwnPropertySnapshot("field")) {
        .data => |own| {
            try std.testing.expectEqual(@as(f64, 23), own.value.asNum());
            try std.testing.expectEqual(replacement, own.attr);
        },
        else => return error.TestUnexpectedResult,
    }

    // This primitive intentionally mirrors low-level setOwn + setAttr: an
    // existing accessor remains authoritative while the data representation
    // coexists until the higher-level DefineOwnProperty path converts it.
    try object.setAccessor(arena, "field", Value.num(31), null);
    try object.setOwnWithAttr(arena, root, "field", Value.num(47), frozen);
    try std.testing.expectEqual(@as(f64, 47), object.getOwn("field").?.asNum());
    switch (object.namedOwnPropertySnapshot("field")) {
        .accessor => |own| try std.testing.expectEqual(@as(f64, 31), own.get.?.asNum()),
        else => return error.TestUnexpectedResult,
    }
    const keys = try object.ownKeys(arena);
    try std.testing.expectEqual(@as(usize, 1), keys.len);
    try std.testing.expectEqualStrings("field", keys[0]);
}

test "initialized data descriptor restores prior attributes on shape OOM" {
    var shape_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer shape_arena.deinit();
    const root = try Shape.createRoot(shape_arena.allocator());
    var no_memory: [0]u8 = .{};
    var failing = std.heap.FixedBufferAllocator.init(&no_memory);
    root.owner.arena = failing.allocator();

    const previous = PropAttr{ .writable = true, .enumerable = false, .configurable = true };
    const hash_context = ObjectNameHashContext{ .seed = 0x9a5b_47c3_2de1_806f };
    var attrs: ObjectNameMapUnmanaged(PropAttr) = .{};
    defer attrs.deinit(std.testing.allocator);
    try attrs.put(std.testing.allocator, "field", previous, hash_context);
    var cold = ObjectColdState{ .attrs = &attrs };
    var storage = ObjectStorageState{ .owner_allocator = std.testing.allocator };
    storage.setNamedHashContext(hash_context);
    storage.cold.store(&cold, .monotonic);
    var object = Object{};
    object.storage.store(&storage, .monotonic);

    const requested = PropAttr{ .writable = false, .enumerable = false, .configurable = false };
    try std.testing.expectError(
        error.OutOfMemory,
        object.setOwnWithAttr(std.testing.allocator, root, "field", Value.num(1), requested),
    );
    try std.testing.expect(object.namedOwnPropertySnapshot("field") == .absent);
    try std.testing.expectEqual(previous, object.getAttr("field"));
    try std.testing.expectEqual(@as(usize, 1), attrs.count());
}

test "initialized data descriptor publication is race safe" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const previous = Object.property_snapshot_locks_enabled.swap(true, .acq_rel);
    defer Object.property_snapshot_locks_enabled.store(previous, .release);
    const root = try Shape.createRoot(std.heap.page_allocator);
    var object = Object{};
    var start = std.atomic.Value(bool).init(false);
    var done = std.atomic.Value(bool).init(false);
    const final_attr = PropAttr{ .writable = false, .enumerable = false, .configurable = true };

    const Worker = struct {
        fn assertComplete(target: *Object, attr: PropAttr) void {
            switch (target.namedOwnPropertySnapshot("field")) {
                .data => |own| {
                    std.debug.assert(own.value.isNumber());
                    std.debug.assert(own.value.asNum() == 91);
                    std.debug.assert(std.meta.eql(own.attr, attr));
                },
                .absent => {},
                .accessor => @panic("unexpected accessor"),
            }
        }

        fn read(target: *Object, start_flag: *std.atomic.Value(bool), done_flag: *std.atomic.Value(bool), attr: PropAttr) void {
            while (!start_flag.load(.acquire)) std.atomic.spinLoopHint();
            while (!done_flag.load(.acquire)) assertComplete(target, attr);
            // Every reader observes the final published descriptor even if the
            // writer completed before its first loop iteration.
            switch (target.namedOwnPropertySnapshot("field")) {
                .data => |own| {
                    std.debug.assert(own.value.asNum() == 91);
                    std.debug.assert(std.meta.eql(own.attr, attr));
                },
                else => @panic("missing final descriptor"),
            }
        }

        fn write(target: *Object, root_shape: *Shape, start_flag: *std.atomic.Value(bool), done_flag: *std.atomic.Value(bool), attr: PropAttr) void {
            while (!start_flag.load(.acquire)) std.atomic.spinLoopHint();
            target.setOwnWithAttr(std.heap.page_allocator, root_shape, "field", Value.num(91), attr) catch @panic("descriptor publication failed");
            done_flag.store(true, .release);
        }
    };

    var readers: [4]std.Thread = undefined;
    for (&readers) |*thread|
        thread.* = try std.Thread.spawn(.{}, Worker.read, .{ &object, &start, &done, final_attr });
    const writer = try std.Thread.spawn(.{}, Worker.write, .{ &object, root, &start, &done, final_attr });
    start.store(true, .release);
    writer.join();
    for (readers) |thread| thread.join();
}

test "absent named descriptor snapshots use immutable shape publication" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try Shape.createRoot(arena);
    var object = Object{};
    try object.setOwn(arena, root, "present", Value.num(11));

    const previous = Object.property_snapshot_locks_enabled.swap(true, .acq_rel);
    defer Object.property_snapshot_locks_enabled.store(previous, .release);
    object_profile.reset();
    defer object_profile.disable();
    try std.testing.expect(object.namedOwnPropertySnapshot("missing") == .absent);
    try std.testing.expectEqual(@as(u64, 0), object_profile.snapshot().object_property_lock_acquires);

    switch (object.namedOwnPropertySnapshot("present")) {
        .data => |own| try std.testing.expectEqual(@as(f64, 11), own.value.asNum()),
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expectEqual(@as(u64, 1), object_profile.snapshot().object_property_lock_acquires);

    // The accessor reader gate makes an exact unrelated-name miss safe without
    // serializing on the object's broader property lock.
    try object.setAccessor(arena, "accessor", Value.num(3), null);
    object_profile.reset();
    try std.testing.expect(object.namedOwnPropertySnapshot("still-missing") == .absent);
    try std.testing.expectEqual(@as(u64, 0), object_profile.snapshot().object_property_lock_acquires);
}

test "named descriptor miss publication is race safe" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const previous = Object.property_snapshot_locks_enabled.swap(true, .acq_rel);
    defer Object.property_snapshot_locks_enabled.store(previous, .release);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try Shape.createRoot(arena);
    var object = Object{};
    var start = std.atomic.Value(bool).init(false);
    var done = std.atomic.Value(bool).init(false);
    const Worker = struct {
        fn read(target: *Object, start_flag: *std.atomic.Value(bool), done_flag: *std.atomic.Value(bool)) void {
            while (!start_flag.load(.acquire)) std.atomic.spinLoopHint();
            while (!done_flag.load(.acquire)) switch (target.namedOwnPropertySnapshot("field")) {
                .absent => {},
                .data => |own| std.debug.assert(own.value.isNumber()),
                .accessor => @panic("unexpected accessor"),
            };
        }

        fn mutate(target: *Object, allocator: std.mem.Allocator, root_shape: *Shape, start_flag: *std.atomic.Value(bool), done_flag: *std.atomic.Value(bool)) void {
            while (!start_flag.load(.acquire)) std.atomic.spinLoopHint();
            for (0..2_000) |index| {
                _ = target.setOrdinaryOwnData(allocator, root_shape, "field", Value.num(@floatFromInt(index))) catch @panic("set failed");
                if (!(target.deleteOrdinaryNamedOwn(allocator, root_shape, "field") catch @panic("delete failed")))
                    @panic("delete declined");
            }
            done_flag.store(true, .release);
        }
    };

    var readers: [4]std.Thread = undefined;
    for (&readers) |*thread|
        thread.* = try std.Thread.spawn(.{}, Worker.read, .{ &object, &start, &done });
    const writer = try std.Thread.spawn(.{}, Worker.mutate, .{ &object, arena, root, &start, &done });
    start.store(true, .release);
    writer.join();
    for (readers) |thread| thread.join();
    try std.testing.expect(object.namedOwnPropertySnapshot("field") == .absent);
}

test "exact descriptor sidecar snapshots avoid the broad property lock" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var object = Object{};

    object_profile.reset();
    defer object_profile.disable();
    try std.testing.expectEqual(PropAttr{}, object.getAttr("plain"));
    try std.testing.expect(object.getAccessor("plain") == null);
    try std.testing.expectEqual(@as(u64, 0), object_profile.snapshot().object_property_lock_acquires);

    try object.setAttr(arena, "fixed", .{ .writable = false, .enumerable = false, .configurable = false });
    try object.setAccessor(arena, "accessor", Value.num(1), null);
    object_profile.reset();
    try std.testing.expect(!object.getAttr("fixed").writable);
    try std.testing.expectEqual(@as(f64, 1), object.getAccessor("accessor").?.get.?.asNum());
    try std.testing.expectEqual(@as(u64, 1), object_profile.snapshot().object_property_lock_acquires);
}

test "accessor reader gate is race safe across grow update and delete" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    var object = Object{};
    try object.setAccessor(std.heap.page_allocator, "stable", Value.num(7), null);
    var start = std.atomic.Value(bool).init(false);
    var done = std.atomic.Value(bool).init(false);
    const Worker = struct {
        fn read(target: *Object, start_flag: *std.atomic.Value(bool), done_flag: *std.atomic.Value(bool)) void {
            while (!start_flag.load(.acquire)) std.atomic.spinLoopHint();
            while (!done_flag.load(.acquire)) {
                const stable = target.getAccessor("stable") orelse @panic("stable accessor disappeared");
                std.debug.assert(stable.get.?.asNum() == 7);
                std.debug.assert(target.getAccessor("never-created") == null);
                std.debug.assert(target.namedOwnPropertySnapshot("never-created") == .absent);
                if (target.getAccessor("churn")) |accessor|
                    std.debug.assert(accessor.get.?.isNumber());
            }
        }

        fn mutate(target: *Object, start_flag: *std.atomic.Value(bool), done_flag: *std.atomic.Value(bool)) void {
            while (!start_flag.load(.acquire)) std.atomic.spinLoopHint();
            for (0..2_000) |index| {
                target.setAccessor(std.heap.page_allocator, "churn", Value.num(@floatFromInt(index)), null) catch @panic("setAccessor failed");
                _ = target.deleteAccessorOwnPreserveOrder(std.heap.page_allocator, "churn") catch @panic("deleteAccessor failed");
            }
            done_flag.store(true, .release);
        }
    };

    var readers: [4]std.Thread = undefined;
    for (&readers) |*thread|
        thread.* = try std.Thread.spawn(.{}, Worker.read, .{ &object, &start, &done });
    const writer = try std.Thread.spawn(.{}, Worker.mutate, .{ &object, &start, &done });
    start.store(true, .release);
    writer.join();
    for (readers) |thread| thread.join();
    try std.testing.expect(object.getAccessor("churn") == null);
    try std.testing.expectEqual(@as(f64, 7), object.getAccessor("stable").?.get.?.asNum());
}

test "descriptor sidecar null publication is race safe" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    var object = Object{};
    var start = std.atomic.Value(bool).init(false);
    var done = std.atomic.Value(bool).init(false);
    const Reader = struct {
        fn run(target: *Object, start_flag: *std.atomic.Value(bool), done_flag: *std.atomic.Value(bool)) void {
            while (!start_flag.load(.acquire)) std.atomic.spinLoopHint();
            while (!done_flag.load(.acquire)) {
                const attr = target.getAttr("fixed");
                std.debug.assert((attr.writable and attr.enumerable and attr.configurable) or
                    (!attr.writable and !attr.enumerable and !attr.configurable));
                if (target.getAccessor("accessor")) |accessor|
                    std.debug.assert(accessor.get.?.asNum() == 7);
            }
        }
    };
    var readers: [4]std.Thread = undefined;
    for (&readers) |*thread|
        thread.* = try std.Thread.spawn(.{}, Reader.run, .{ &object, &start, &done });
    start.store(true, .release);
    try object.setAttr(std.heap.page_allocator, "fixed", .{ .writable = false, .enumerable = false, .configurable = false });
    try object.setAccessor(std.heap.page_allocator, "accessor", Value.num(7), null);
    done.store(true, .release);
    for (readers) |thread| thread.join();

    try std.testing.expect(!object.getAttr("fixed").writable);
    try std.testing.expectEqual(@as(f64, 7), object.getAccessor("accessor").?.get.?.asNum());
}

test "ordinary named mutation validates and publishes under one property lock" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try Shape.createRoot(arena);
    var object = Object{};

    object_profile.reset();
    defer object_profile.disable();
    try std.testing.expectEqual(
        Object.OrdinaryOwnDataSetResult.created,
        try object.setOrdinaryOwnData(arena, root, "field", Value.num(1)),
    );
    try std.testing.expectEqual(@as(u64, 1), object_profile.snapshot().object_property_lock_acquires);

    try object.setAttr(arena, "field", .{ .writable = false, .enumerable = true, .configurable = true });
    object_profile.reset();
    try std.testing.expectEqual(
        Object.OrdinaryOwnDataSetResult.blocked,
        try object.setOrdinaryOwnData(arena, root, "field", Value.num(2)),
    );
    try std.testing.expectEqual(@as(f64, 1), object.getOwn("field").?.asNum());

    // The accessor representation wins while both representations coexist
    // during a data-to-accessor conversion; ordinary delete removes both in
    // one transaction and records one deletion in creation order.
    try object.setAttr(arena, "field", .{ .writable = true, .enumerable = true, .configurable = true });
    try object.setAccessor(arena, "field", Value.num(3), null);
    object_profile.reset();
    try std.testing.expect(try object.deleteOrdinaryNamedOwn(arena, root, "field"));
    try std.testing.expectEqual(@as(u64, 1), object_profile.snapshot().object_property_lock_acquires);
    try std.testing.expect(object.getAccessor("field") == null);
    try std.testing.expect(object.getOwn("field") == null);

    object.setExtensible(false);
    try std.testing.expectEqual(
        Object.OrdinaryOwnDataSetResult.blocked,
        try object.setOrdinaryOwnData(arena, root, "missing", Value.num(4)),
    );
    try std.testing.expect(object.getOwn("missing") == null);
}

test "function objects share the length/name attribute preset until one differs" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try Shape.createRoot(arena);

    var first = Object{ .shape = root };
    var second = Object{ .shape = root };
    try std.testing.expect(try first.adoptSharedFunctionAttrs(arena));
    try std.testing.expect(try second.adoptSharedFunctionAttrs(arena));
    try std.testing.expect(!try first.adoptSharedFunctionAttrs(arena));
    try std.testing.expectEqual(first.attrsMap().?, second.attrsMap().?);
    try first.setOwn(arena, root, "length", Value.num(2));
    try first.setOwn(arena, root, "name", Value.str("f"));
    try std.testing.expectEqual(function_prop_attr, first.getAttr("length"));
    try std.testing.expectEqual(function_prop_attr, first.getAttr("name"));
    try std.testing.expectEqual(PropAttr{}, first.getAttr("other"));
    // No seed is installed: the preset hashes with its own context.
    try std.testing.expect(first.nameHashContextUnlocked() == null);
    try std.testing.expect(first.hasOwnAccessorOrAttrNamedUnlocked("name", nameBloomBits("name")));

    // An equal redefinition keeps sharing; a different one copies.
    try first.setAttr(arena, "length", function_prop_attr);
    try std.testing.expect(first.attrsMap().?.isShared());
    try first.setAttr(arena, "length", .{ .writable = true, .enumerable = false, .configurable = true });
    try std.testing.expect(!first.attrsMap().?.isShared());
    try std.testing.expect(first.getAttr("length").writable);
    try std.testing.expectEqual(function_prop_attr, first.getAttr("name"));
    try std.testing.expect(second.attrsMap().?.isShared());
    try std.testing.expectEqual(function_prop_attr, second.getAttr("length"));

    // Deleting steps through the presets without allocating, and a re-added
    // property gets ordinary attributes.
    try second.setOwn(arena, root, "length", Value.num(0));
    try second.setOwn(arena, root, "name", Value.str(""));
    try std.testing.expect(try second.deleteOrdinaryNamedOwn(arena, root, "name"));
    try std.testing.expect(second.attrsMap().?.isShared());
    try std.testing.expectEqual(PropAttr{}, second.getAttr("name"));
    try std.testing.expectEqual(function_prop_attr, second.getAttr("length"));
    try std.testing.expect(try second.deleteOrdinaryNamedOwn(arena, root, "length"));
    try std.testing.expect(second.attrsMap() == null);
    try second.setOwn(arena, root, "name", Value.str("again"));
    try std.testing.expectEqual(PropAttr{}, second.getAttr("name"));
}

test "copying a shared attribute preset is OOM-safe" {
    const root = try Shape.createRoot(std.heap.page_allocator);
    var fail_index: usize = 0;
    var succeeded = false;
    while (fail_index < 64 and !succeeded) : (fail_index += 1) {
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        var failing = std.testing.FailingAllocator.init(arena_state.allocator(), .{ .fail_index = fail_index });
        const allocator = failing.allocator();
        var object = Object{ .shape = root };
        _ = object.adoptSharedFunctionAttrs(allocator) catch continue;
        object.setOwnWithAttr(allocator, root, "length", Value.num(1), .{ .writable = true, .enumerable = false, .configurable = true }) catch {
            // Either untouched preset or a complete private copy.
            try std.testing.expectEqual(function_prop_attr, object.getAttr("name"));
            continue;
        };
        try std.testing.expect(object.getAttr("length").writable);
        try std.testing.expectEqual(function_prop_attr, object.getAttr("name"));
        succeeded = true;
    }
    try std.testing.expect(succeeded);
}

test "accessor-only deletion clears attributes before ordinary data recreation" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try Shape.createRoot(arena);
    var object = Object{ .shape = root };
    try object.setOwn(arena, root, "first", Value.num(1));
    try object.setAccessor(arena, "field", Value.num(7), Value.num(8));
    try object.setAttr(arena, "field", .{ .writable = false, .enumerable = false, .configurable = true });
    try object.setOwn(arena, root, "last", Value.num(2));
    try std.testing.expect(try object.deleteOrdinaryNamedOwn(arena, root, "field"));
    try std.testing.expect(object.getAccessor("field") == null);
    try std.testing.expect(object.getOwn("field") == null);
    try std.testing.expect(object.getAttr("field").writable);
    try std.testing.expect(object.getAttr("field").enumerable);
    try std.testing.expectEqual(Object.OrdinaryOwnDataSetResult.created, try object.setOrdinaryOwnData(arena, root, "field", Value.num(54)));
    try std.testing.expectEqual(Object.OrdinaryOwnDataSetResult.updated, try object.setOrdinaryOwnData(arena, root, "field", Value.num(59)));
    try std.testing.expectEqual(@as(f64, 59), object.getOwn("field").?.asNum());
    const keys = try object.ownKeys(arena);
    try std.testing.expectEqual(@as(usize, 3), keys.len);
    try std.testing.expectEqualStrings("first", keys[0]);
    try std.testing.expectEqualStrings("last", keys[1]);
    try std.testing.expectEqualStrings("field", keys[2]);

    var conversion = Object{ .shape = root };
    try conversion.setAccessor(arena, "field", Value.num(7), Value.num(8));
    try conversion.setAttr(arena, "field", .{ .writable = false, .enumerable = false, .configurable = true });
    try std.testing.expectEqual(Object.AccessorDeleteResult.deleted, try conversion.deleteAccessorOwnPreserveOrder(arena, "field"));
    try std.testing.expect(!conversion.getAttr("field").writable);
    try std.testing.expect(!conversion.getAttr("field").enumerable);
}

test "ordinary object keeps four named property values inline before migrating" {
    const root = try Shape.createRoot(std.heap.page_allocator);
    var object = Object{};
    object.initInlineSlots();

    const names = [_][]const u8{ "a", "b", "c", "d", "e" };
    for (names[0..4], 0..) |name, i| {
        try object.setOwn(std.testing.allocator, root, name, Value.num(@floatFromInt(i)));
    }
    try std.testing.expect(object.slotsAreInline());
    try std.testing.expect(object.slotsState() == null);
    try std.testing.expectEqual(@as(usize, 4), object.slotsItems().len);

    try object.setOwn(std.testing.allocator, root, names[4], Value.num(4));
    try std.testing.expect(!object.slotsAreInline());
    try std.testing.expect(object.slotsState() != null);
    try std.testing.expectEqual(@as(usize, 5), object.slotsItems().len);
    const state = object.slotsState().?;
    state.list.deinit(std.testing.allocator);
    std.testing.allocator.destroy(state);
    std.testing.allocator.destroy(object.storageState().?);
}

test "Temporal hot private spill preserves state on allocation failure" {
    var data = TemporalData{ .kind = .plain_date, .year = 2024, .month = 6, .day = 15 };
    var object = Object{};
    object.private_data = @ptrCast(&data);
    object.private_data_tag = .temporal;
    var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = 0 });

    try std.testing.expectError(error.OutOfMemory, object.spillTemporalData(failing.allocator()));
    try std.testing.expectEqual(ObjectPrivateDataTag.temporal, object.private_data_tag);
    try std.testing.expectEqual(@intFromPtr(&data), @intFromPtr(object.temporalData().?));
    try std.testing.expect(object.storageState() == null);
}

fn exerciseExternalSlotsOomRollback(allocator: std.mem.Allocator) !void {
    var shape_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer shape_arena.deinit();
    const shape_root = try Shape.createRoot(shape_arena.allocator());
    var four_slot_shape = Shape{
        .parent = null,
        .name = "d",
        .slot = 3,
        .deleted = false,
        .count = Object.inline_slot_capacity,
        .live_count = Object.inline_slot_capacity,
        .depth = Object.inline_slot_capacity,
        .owner = shape_root.owner,
    };
    var object = Object{ .shape = &four_slot_shape };
    for (&object.inline_slots, 0..) |*slot, i| slot.* = Value.num(@floatFromInt(i));

    object.appendSlot(allocator, Value.num(4)) catch |err| {
        try std.testing.expect(object.slotsState() == null);
        try std.testing.expectEqual(Object.inline_slot_capacity, object.slotsItems().len);
        try std.testing.expect(!object.backingFlagsSnapshot().slots);
        return err;
    };
    const state = object.slotsState().?;
    defer allocator.destroy(object.storageState().?);
    defer {
        state.list.deinit(allocator);
        allocator.destroy(state);
    }
    try std.testing.expectEqual(Object.inline_slot_capacity + 1, object.slotsItems().len);
}

test "external named slot state rolls back every allocation failure" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        exerciseExternalSlotsOomRollback,
        .{},
    );
}

test "external named slot state publishes once under concurrent growth" {
    const root = try Shape.createRoot(std.heap.page_allocator);
    var object = Object{};
    const names = [_][]const u8{ "a", "b", "c", "d", "e", "f", "g", "h" };

    const Worker = struct {
        fn run(o: *Object, root_shape: *Shape, name: []const u8, n: usize) void {
            o.setOwn(std.heap.page_allocator, root_shape, name, Value.num(@floatFromInt(n))) catch @panic("setOwn failed");
        }
    };
    var threads: [names.len]std.Thread = undefined;
    for (&threads, names, 0..) |*thread, name, i| {
        thread.* = try std.Thread.spawn(.{}, Worker.run, .{ &object, root, name, i });
    }
    for (threads) |thread| thread.join();

    try std.testing.expectEqual(names.len, object.slotsItems().len);
    const state = object.slotsState().?;
    state.list.deinit(std.heap.page_allocator);
    std.heap.page_allocator.destroy(state);
    std.heap.page_allocator.destroy(object.storageState().?);
}

test "Object storage wrapper converges across concurrent slot and element installation" {
    const root = try Shape.createRoot(std.heap.page_allocator);
    var object = Object{};
    for ([_][]const u8{ "a", "b", "c", "d" }, 0..) |name, i| {
        try object.setOwn(std.heap.page_allocator, root, name, Value.num(@floatFromInt(i)));
    }
    try std.testing.expect(object.storageState() == null);

    const previous_locks = Object.element_locks_enabled.swap(true, .acq_rel);
    defer Object.element_locks_enabled.store(previous_locks, .release);
    const Worker = struct {
        fn addSlot(o: *Object, root_shape: *Shape) void {
            o.setOwn(std.heap.page_allocator, root_shape, "e", Value.num(4)) catch @panic("setOwn failed");
        }
        fn addElement(o: *Object) void {
            o.appendElement(std.heap.page_allocator, Value.num(9)) catch @panic("appendElement failed");
        }
    };
    const slot_thread = try std.Thread.spawn(.{}, Worker.addSlot, .{ &object, root });
    const element_thread = try std.Thread.spawn(.{}, Worker.addElement, .{&object});
    slot_thread.join();
    element_thread.join();

    try std.testing.expectEqual(@as(usize, 5), object.slotsItems().len);
    try std.testing.expectEqual(@as(usize, 1), object.elementsItems().len);
    const storage = object.storageState().?;
    const slots = object.slotsState().?;
    const elements = object.elementsState().?;
    slots.list.deinit(std.heap.page_allocator);
    elements.list.deinit(std.heap.page_allocator);
    std.heap.page_allocator.destroy(slots);
    std.heap.page_allocator.destroy(elements);
    std.heap.page_allocator.destroy(storage);
}

fn exerciseKeyOrderOomRollback(allocator: std.mem.Allocator) !void {
    var shape_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer shape_arena.deinit();
    const root = try Shape.createRoot(shape_arena.allocator());
    var alpha = Shape{ .parent = root, .name = "alpha", .slot = 0, .deleted = false, .count = 1, .live_count = 1, .depth = 1, .owner = root.owner };
    var beta = Shape{ .parent = &alpha, .name = "beta", .slot = 1, .deleted = false, .count = 2, .live_count = 2, .depth = 2, .owner = root.owner };
    var gamma = Shape{ .parent = &beta, .name = "gamma", .slot = 2, .deleted = false, .count = 3, .live_count = 3, .depth = 3, .owner = root.owner };
    var object = Object{ .shape = &gamma };
    object.initInlineSlots();
    defer if (object.storageState()) |storage| allocator.destroy(storage);
    defer if (object.coldState()) |cold| allocator.destroy(cold);
    defer if (object.keyOrder()) |order| {
        for (order.items) |entry| if (entry.owned) allocator.free(entry.key);
        order.deinit(allocator);
        allocator.destroy(order);
    };

    try object.ensureKeyOrder(allocator);
    try object.recordKeyOrder(allocator, "delta");

    const order = object.keyOrder().?;
    try std.testing.expectEqual(@as(usize, 4), order.items.len);
    try std.testing.expectEqualStrings("alpha", order.items[0].key);
    try std.testing.expectEqualStrings("delta", order.items[3].key);
    try std.testing.expect(!order.items[0].owned);
    try std.testing.expect(!order.items[1].owned);
    try std.testing.expect(!order.items[2].owned);
    try std.testing.expect(order.items[3].owned);
}

test "object key-order construction rolls back every allocation failure" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        exerciseKeyOrderOomRollback,
        .{},
    );
}

test "ownKeys releases its membership index without changing result ownership" {
    var shape_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer shape_arena.deinit();
    const root = try Shape.createRoot(shape_arena.allocator());
    var alpha = Shape{ .parent = root, .name = "alpha", .slot = 0, .deleted = false, .count = 1, .live_count = 1, .depth = 1, .owner = root.owner };
    var beta = Shape{ .parent = &alpha, .name = "beta", .slot = 1, .deleted = false, .count = 2, .live_count = 2, .depth = 2, .owner = root.owner };
    var order = std.ArrayListUnmanaged(KeyOrderEntry).empty;
    defer {
        for (order.items) |entry| std.testing.allocator.free(entry.key);
        order.deinit(std.testing.allocator);
    }
    try appendOwnedKeyOrder(&order, std.testing.allocator, "alpha", false);
    try appendOwnedKeyOrder(&order, std.testing.allocator, "beta", false);
    try appendOwnedKeyOrder(&order, std.testing.allocator, "alpha", false);

    var cold = ObjectColdState{ .key_order = .init(&order) };
    var storage = ObjectStorageState{ .owner_allocator = std.testing.allocator };
    storage.cold.store(&cold, .monotonic);
    var object = Object{ .shape = &beta };
    object.storage.store(&storage, .monotonic);
    object.initInlineSlots();
    object.inline_slots[0] = Value.num(1);
    object.inline_slots[1] = Value.num(2);

    var result_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer result_arena.deinit();
    // Keep transient storage on the leak-checking test allocator, distinct from
    // the result arena. FixedBufferAllocator may retain alignment padding after
    // a correctly freed hash table, so its byte cursor is not a deallocation
    // oracle; the test allocator reports any live membership allocation at the
    // end of this test instead.
    const keys = try object.ownKeysWithScratch(result_arena.allocator(), std.testing.allocator);

    // A concurrent key-order compaction can reclaim every source spelling as
    // soon as ownKeys releases property_lock. Model that exact lifetime edge:
    // the returned snapshot must retain its own bytes, not merely its slice
    // headers.
    for (order.items) |entry| std.testing.allocator.free(entry.key);
    order.items.len = 0;

    // The last alpha occurrence defines its creation position, and result
    // storage remains live after the invocation-local index is released.
    try std.testing.expectEqual(@as(usize, 2), keys.len);
    try std.testing.expectEqualStrings("beta", keys[0]);
    try std.testing.expectEqualStrings("alpha", keys[1]);
}

test "fixed-shape object allocation publishes validated literal shape into inline slots" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const root = try Shape.createRoot(arena.allocator());
    const first = try root.transition("alpha");
    const second = try first.transition("beta");
    const final_shape = try second.transition("gamma");
    var referenced = Object{};
    referenced.initInlineSlots();

    var object = Object{};
    object.initInlineSlots();
    const values = [_]Value{ Value.num(11), Value.obj(&referenced), Value.num(33) };
    const prepared = Object.prepareInlineLiteralShape(root, final_shape, values.len) orelse return error.TestUnexpectedResult;
    try std.testing.expect(object.initializePreparedInlineLiteralShape(prepared, &values));
    try std.testing.expectEqual(final_shape, object.shape.?);
    try std.testing.expect(object.slotsAreInline());
    try std.testing.expectEqualSlices(Value, &values, object.slotsItems());

    try std.testing.expect(Object.prepareInlineLiteralShape(root, final_shape, 2) == null);
    const other_root = try Shape.createRoot(arena.allocator());
    try std.testing.expect(Object.prepareInlineLiteralShape(other_root, final_shape, values.len) == null);
    const duplicate = try first.transition("alpha");
    try std.testing.expect(Object.prepareInlineLiteralShape(root, duplicate, 2) == null);
    var wrong_count = Object{};
    wrong_count.initInlineSlots();
    try std.testing.expect(!wrong_count.initializePreparedInlineLiteralShape(prepared, values[0..2]));

    var occupied = Object{};
    occupied.initInlineSlots();
    try occupied.setOwn(arena.allocator(), root, "existing", Value.num(1));
    try std.testing.expect(!occupied.initializePreparedInlineLiteralShape(prepared, &values));
    try std.testing.expectEqual(@as(usize, 1), occupied.slotsItems().len);

    const indexed_shape = try root.transition("0");
    try std.testing.expect(Object.prepareInlineLiteralShape(root, indexed_shape, 1) == null);

    var accessor_map: ObjectNameMapUnmanaged(Accessor) = .{};
    var accessored = Object{};
    accessored.initInlineSlots();
    var accessored_cold = ObjectColdState{ .accessors = .init(&accessor_map) };
    var accessored_storage = ObjectStorageState{ .owner_allocator = arena.allocator() };
    accessored_storage.cold.store(&accessored_cold, .monotonic);
    accessored.storage.store(&accessored_storage, .monotonic);
    try std.testing.expect(!accessored.initializePreparedInlineLiteralShape(prepared, &values));

    var attrs_map: ObjectNameMapUnmanaged(PropAttr) = .{};
    var attributed_cold = ObjectColdState{ .attrs = &attrs_map };
    var attributed = Object{};
    var attributed_storage = ObjectStorageState{ .owner_allocator = arena.allocator() };
    attributed_storage.cold.store(&attributed_cold, .monotonic);
    attributed.storage.store(&attributed_storage, .monotonic);
    attributed.initInlineSlots();
    try std.testing.expect(!attributed.initializePreparedInlineLiteralShape(prepared, &values));

    var key_order: std.ArrayListUnmanaged(KeyOrderEntry) = .empty;
    var ordered = Object{};
    ordered.initInlineSlots();
    var ordered_cold = ObjectColdState{ .key_order = .init(&key_order) };
    var ordered_storage = ObjectStorageState{ .owner_allocator = arena.allocator() };
    ordered_storage.cold.store(&ordered_cold, .monotonic);
    ordered.storage.store(&ordered_storage, .monotonic);
    try std.testing.expect(!ordered.initializePreparedInlineLiteralShape(prepared, &values));

    var sealed = Object{};
    sealed.initInlineSlots();
    sealed.setExtensible(false);
    try std.testing.expect(!sealed.initializePreparedInlineLiteralShape(prepared, &values));
}

test "object named property deletion serializes tombstone transitions with writers" {
    const root = try Shape.createRoot(std.heap.page_allocator);
    var object = Object{};
    try object.setOwn(std.heap.page_allocator, root, "anchor", Value.num(1));

    const Worker = struct {
        fn run(o: *Object, root_shape: *Shape, n: usize) void {
            if ((n & 1) == 0) {
                o.setOwn(std.heap.page_allocator, root_shape, "shared", Value.num(@floatFromInt(n))) catch @panic("setOwn failed");
            } else {
                _ = o.deleteNamedDataOwn(std.heap.page_allocator, root_shape, "shared") catch @panic("deleteNamedDataOwn failed");
            }
        }
    };

    var threads: [16]std.Thread = undefined;
    for (&threads, 0..) |*thread, i| {
        thread.* = try std.Thread.spawn(.{}, Worker.run, .{ &object, root, i });
    }
    for (threads) |thread| thread.join();

    try std.testing.expect(object.getOwn("anchor") != null);
    var key_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer key_arena.deinit();
    try std.testing.expectEqual(@as(usize, object.shape.?.count), object.slotsItems().len);
    try std.testing.expectEqual(@as(usize, object.shape.?.live_count), (try object.ownKeys(key_arena.allocator())).len);
}

test "named deletion compacts tombstone slots and creation-order history" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try Shape.createRoot(arena);
    var object = Object{};
    var names: [128][]const u8 = undefined;
    for (&names, 0..) |*name, index| {
        name.* = try std.fmt.allocPrint(arena, "field-{d}", .{index});
        try object.setOwn(arena, root, name.*, Value.num(@floatFromInt(index)));
    }
    try object.setAttr(arena, names[127], .{ .writable = false, .enumerable = false, .configurable = true });
    for (names[0..100]) |name| try std.testing.expect(try object.deleteNamedDataOwn(arena, root, name));

    try std.testing.expect(object.shape.?.count < 64);
    try std.testing.expect(object.slotsItems().len < 64);
    try std.testing.expect(object.keyOrder().?.items.len <= 64);
    try std.testing.expectEqual(@as(f64, 127), object.getOwn(names[127]).?.asNum());
    try std.testing.expect(!object.getAttr(names[127]).writable);
    const keys = try object.ownKeys(arena);
    try std.testing.expectEqual(@as(usize, 28), keys.len);
    try std.testing.expectEqualStrings("field-100", keys[0]);
    try std.testing.expectEqualStrings("field-127", keys[27]);

    // Repeatedly toggling one stable slot must not grow either its shape chain
    // or its order history without bound.
    for (0..500) |index| {
        try std.testing.expect(try object.deleteNamedDataOwn(arena, root, names[110]));
        try object.setOwn(arena, root, names[110], Value.num(@floatFromInt(index)));
    }
    try std.testing.expect(object.keyOrder().?.items.len <= 64);
    try std.testing.expect(object.shape.?.depth <= 64);
    try std.testing.expectEqualStrings("field-110", (try object.ownKeys(arena))[27]);
}

test "named deletion OOM leaves shape slots and order exact" {
    var no_memory: [0]u8 = .{};
    var failing = std.heap.FixedBufferAllocator.init(&no_memory);
    const fail = failing.allocator();
    var shape_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer shape_arena.deinit();
    const root = try Shape.createRoot(shape_arena.allocator());
    root.owner.arena = fail;
    var alpha = Shape{ .parent = root, .name = "alpha", .slot = 0, .deleted = false, .count = 1, .live_count = 1, .depth = 1, .owner = root.owner };
    var beta = Shape{ .parent = &alpha, .name = "beta", .slot = 1, .deleted = false, .count = 2, .live_count = 2, .depth = 2, .owner = root.owner };
    var order = std.ArrayListUnmanaged(KeyOrderEntry).empty;
    try order.appendSlice(std.testing.allocator, &.{ .{ .key = "alpha" }, .{ .key = "beta" } });
    defer order.deinit(std.testing.allocator);
    var cold = ObjectColdState{ .key_order = .init(&order) };
    var storage = ObjectStorageState{ .owner_allocator = std.testing.allocator };
    storage.cold.store(&cold, .monotonic);
    var object = Object{ .shape = &beta };
    object.storage.store(&storage, .monotonic);
    object.inline_slots[0] = Value.num(1);
    object.inline_slots[1] = Value.num(2);

    try std.testing.expectError(error.OutOfMemory, object.deleteOrdinaryNamedOwn(std.testing.allocator, root, "alpha"));
    try std.testing.expectEqual(&beta, object.shape.?);
    try std.testing.expectEqual(@as(f64, 1), object.getOwn("alpha").?.asNum());
    try std.testing.expectEqual(@as(f64, 2), object.getOwn("beta").?.asNum());
    try std.testing.expectEqual(@as(usize, 2), object.keyOrder().?.items.len);
}

test "accessor deletion OOM preserves accessor and creation order" {
    const hash_context = ObjectNameHashContext{ .seed = 0x85bd_63a1_4ec7_209f };
    var accessors: ObjectNameMapUnmanaged(Accessor) = .{};
    defer accessors.deinit(std.testing.allocator);
    try accessors.put(std.testing.allocator, "accessor", .{ .get = Value.num(7) }, hash_context);
    var order = std.ArrayListUnmanaged(KeyOrderEntry).empty;
    defer order.deinit(std.testing.allocator);
    try order.append(std.testing.allocator, .{ .key = "accessor" });
    var cold = ObjectColdState{
        .accessors = .init(&accessors),
        .key_order = .init(&order),
    };
    var storage = ObjectStorageState{ .owner_allocator = std.testing.allocator };
    storage.setNamedHashContext(hash_context);
    storage.cold.store(&cold, .monotonic);
    var object = Object{};
    object.storage.store(&storage, .monotonic);

    var no_memory: [0]u8 = .{};
    var failing = std.heap.FixedBufferAllocator.init(&no_memory);
    try std.testing.expectError(error.OutOfMemory, object.deleteAccessorOwn(failing.allocator(), "accessor"));
    try std.testing.expectEqual(@as(f64, 7), object.getAccessor("accessor").?.get.?.asNum());
    try std.testing.expectEqual(@as(usize, 1), object.keyOrder().?.items.len);
    try std.testing.expect(!object.keyOrder().?.items[0].deleted);
}

// ---- no-GIL regression tests (issue #1): the atomic/seqlock primitives that
// keep the corpus TSan-clean. Run under `-Dtsan=true` to also catch data races;
// without TSan they still catch torn reads / crashes / corruption. ----

test "Object prototype state atomics survive concurrent setPrototypeOf" {
    var a = Object{};
    var b = Object{};
    var o = Object{ .proto = &a };
    const Worker = struct {
        fn reader(target: *Object, pa: *Object, pb: *Object, stop: *std.atomic.Value(bool)) void {
            while (!stop.load(.monotonic)) {
                const p = target.protoAtomic();
                // Must always be one of the two valid protos (never a torn ptr).
                if (p != pa and p != pb) @panic("proto torn read");
                _ = target.protoExplicitNull();
            }
        }
        fn writer(target: *Object, pa: *Object, pb: *Object, stop: *std.atomic.Value(bool)) void {
            var i: usize = 0;
            while (i < 200_000) : (i += 1) {
                target.setProtoAtomic(if ((i & 1) == 0) pa else pb);
                target.setProtoExplicitNull((i & 1) == 0);
            }
            stop.store(true, .release);
        }
    };
    var stop = std.atomic.Value(bool).init(false);
    var readers: [4]std.Thread = undefined;
    for (&readers) |*t| t.* = try std.Thread.spawn(.{}, Worker.reader, .{ &o, &a, &b, &stop });
    const w = try std.Thread.spawn(.{}, Worker.writer, .{ &o, &a, &b, &stop });
    w.join();
    for (readers) |t| t.join();
    const final = o.protoAtomic();
    try std.testing.expect(final == &a or final == &b);
}

test "ArrayBufferData.bytes seqlock stays consistent across concurrent resize swaps" {
    const prev = Object.element_locks_enabled.swap(true, .release);
    defer Object.element_locks_enabled.store(prev, .release);
    var sa: [16]u8 = undefined;
    @memset(&sa, 0xAA);
    var sb: [128]u8 = undefined;
    @memset(&sb, 0xBB);
    var ab = ArrayBufferData{ .local_data = sa[0..] };
    const Worker = struct {
        fn reader(buf: *ArrayBufferData, pa: [*]u8, pb: [*]u8, stop: *std.atomic.Value(bool)) void {
            while (!stop.load(.monotonic)) {
                const s = buf.bytes();
                // ptr and len must always agree (seqlock): A is 16 bytes, B is 128.
                const ok = (s.ptr == pa and s.len == 16) or (s.ptr == pb and s.len == 128);
                if (!ok) @panic("bytes() torn ptr/len");
            }
        }
        fn writer(buf: *ArrayBufferData, a: []u8, b: []u8, stop: *std.atomic.Value(bool)) void {
            var i: usize = 0;
            while (i < 200_000) : (i += 1) buf.swapLocalData(if ((i & 1) == 0) a else b);
            stop.store(true, .release);
        }
    };
    var stop = std.atomic.Value(bool).init(false);
    var readers: [4]std.Thread = undefined;
    for (&readers) |*t| t.* = try std.Thread.spawn(.{}, Worker.reader, .{ &ab, sa[0..].ptr, sb[0..].ptr, &stop });
    const w = try std.Thread.spawn(.{}, Worker.writer, .{ &ab, sa[0..], sb[0..], &stop });
    w.join();
    for (readers) |t| t.join();
}

test "Object backing lock pairs unlock with actual acquisition" {
    var o = Object{};

    const prev = Object.element_locks_enabled.swap(false, .release);
    const not_locked = o.lockBacking();
    try std.testing.expect(!gc_runtime.inTraceSensitiveLock());
    Object.element_locks_enabled.store(true, .release);
    o.unlockBacking(not_locked);

    const locked = o.lockBacking();
    try std.testing.expect(gc_runtime.inTraceSensitiveLock());
    Object.element_locks_enabled.store(false, .release);
    o.unlockBacking(locked);
    try std.testing.expect(!gc_runtime.inTraceSensitiveLock());
    defer Object.element_locks_enabled.store(prev, .release);

    try std.testing.expect(o.backing_lock.tryLock());
    o.backing_lock.unlock();
}

test "Object element lock pairs unlock with actual acquisition" {
    var o = Object{};

    const prev = Object.element_locks_enabled.swap(false, .release);
    const not_locked = o.lockElements();
    try std.testing.expect(!not_locked);
    try std.testing.expect(!gc_runtime.inTraceSensitiveLock());
    Object.element_locks_enabled.store(true, .release);
    o.unlockElements(not_locked);

    const locked = o.lockElements();
    try std.testing.expect(locked);
    try std.testing.expect(gc_runtime.inTraceSensitiveLock());
    Object.element_locks_enabled.store(false, .release);
    o.unlockElements(locked);
    try std.testing.expect(!gc_runtime.inTraceSensitiveLock());
    defer Object.element_locks_enabled.store(prev, .release);

    try std.testing.expect(o.elements_lock.tryLock());
    o.elements_lock.unlock();
}

test "unpublished element appends skip published synchronization" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var object = Object{ .is_array = true };

    const previous = Object.element_locks_enabled.swap(true, .acq_rel);
    defer Object.element_locks_enabled.store(previous, .release);
    object_profile.reset();
    defer object_profile.disable();

    var unpublished = try object.beginUnpublishedElementAppend(arena_state.allocator(), Value.num(3));
    try unpublished.append(Value.num(4));
    try std.testing.expectEqual(@as(u64, 0), object_profile.snapshot().object_element_lock_acquires);
    try std.testing.expectEqual(@as(usize, 2), object.elementsItems().len);
    try std.testing.expectEqual(@as(f64, 3), object.elementsItems()[0].asNum());
    try std.testing.expectEqual(@as(f64, 4), object.elementsItems()[1].asNum());
    try std.testing.expect(object.indexed_own_seen.load(.acquire));

    try object.appendElement(arena_state.allocator(), Value.num(5));
    try std.testing.expectEqual(@as(u64, 1), object_profile.snapshot().object_element_lock_acquires);
    try std.testing.expectEqual(@as(usize, 3), object.elementsItems().len);
    try std.testing.expectEqual(@as(f64, 5), object.elementsItems()[2].asNum());
}

test "Object.has_indexed_property atomic flag converges under concurrent set" {
    var o = Object{};
    const Worker = struct {
        fn run(target: *Object) void {
            var i: usize = 0;
            while (i < 100_000) : (i += 1) {
                if ((i & 1) == 0) target.has_indexed_property.store(true, .monotonic) else _ = target.has_indexed_property.load(.monotonic);
            }
        }
    };
    var threads: [8]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, Worker.run, .{&o});
    for (threads) |t| t.join();
    try std.testing.expect(o.has_indexed_property.load(.acquire));
}

test "Object.restricted_to CAS lets exactly one concurrent claimer win" {
    var o = Object{};
    var cold = ObjectColdState{};
    var storage = ObjectStorageState{ .owner_allocator = std.testing.allocator };
    storage.cold.store(&cold, .release);
    o.storage.store(&storage, .release);
    const Worker = struct {
        fn run(target: *Object, my_tid: u64, won: *std.atomic.Value(u32)) void {
            if ((target.claimRestriction(std.testing.allocator, my_tid) catch unreachable) == null)
                _ = won.fetchAdd(1, .acq_rel);
        }
    };
    var won = std.atomic.Value(u32).init(0);
    var threads: [16]std.Thread = undefined;
    for (&threads, 0..) |*t, i| t.* = try std.Thread.spawn(.{}, Worker.run, .{ &o, @as(u64, i) + 1, &won });
    for (threads) |t| t.join();
    try std.testing.expectEqual(@as(u32, 1), won.load(.acquire));
    try std.testing.expect(o.restrictionOwner() != 0);
}

test "WeakMap and WeakSet entry delete is unordered tail removal" {
    const a = std.testing.allocator;
    var o = Object{ .is_weak = true, .is_map = true };
    const cold = try o.ensureCold(a);
    const collection = try o.ensureCollectionState(a);
    defer a.destroy(o.storageState().?);
    defer a.destroy(cold);
    defer a.destroy(collection);
    defer collection.weak_entries.deinit(a);
    defer collection.weak_index.deinit(a);

    var key1: u8 = 1;
    var key2: u8 = 2;
    var key3: u8 = 3;
    try o.weakEntrySet(a, @ptrCast(&key1), Value.num(1));
    try o.weakEntrySet(a, @ptrCast(&key2), Value.num(2));
    try o.weakEntrySet(a, @ptrCast(&key3), Value.num(3));

    try std.testing.expect(o.weakEntryDelete(@ptrCast(&key1)));
    try std.testing.expectEqual(@as(usize, 2), collection.weak_entries.items.len);
    try std.testing.expect(!o.weakEntryHas(@ptrCast(&key1)));
    try std.testing.expect(o.weakEntryHas(@ptrCast(&key2)));
    try std.testing.expect(o.weakEntryHas(@ptrCast(&key3)));
    try std.testing.expectEqual(@intFromPtr(&key3), @intFromPtr(collection.weak_entries.items[0].key.?));
}

test "weak collection insertion reserves entry and authoritative index atomically" {
    const a = std.testing.allocator;
    for (0..2) |fail_index| {
        var o = Object{ .is_weak = true, .is_map = true };
        const cold = try o.ensureCold(a);
        const collection = try o.ensureWeakCollectionState(a, 0x523);
        defer a.destroy(o.storageState().?);
        defer a.destroy(cold);
        defer a.destroy(collection);
        defer collection.weak_entries.deinit(a);
        defer collection.weak_index.deinit(a);

        var key: u8 = 1;
        var failing: std.testing.FailingAllocator = .init(a, .{ .fail_index = fail_index });
        try std.testing.expectError(
            error.OutOfMemory,
            o.weakEntrySet(failing.allocator(), @ptrCast(&key), Value.num(7)),
        );
        try std.testing.expectEqual(@as(usize, 0), collection.weak_entries.items.len);
        try std.testing.expectEqual(@as(usize, 0), collection.weak_index.count());
        try std.testing.expect(!o.weakEntryHas(@ptrCast(&key)));

        try o.weakEntrySet(a, @ptrCast(&key), Value.num(9));
        try std.testing.expectEqual(@as(f64, 9), o.weakEntryGet(@ptrCast(&key)).?.asNum());
        try std.testing.expectEqual(@as(usize, 1), collection.weak_index.count());
    }
}

test "weak collection shrink failure retains the exact authoritative index" {
    const a = std.testing.allocator;
    var o = Object{ .is_weak = true, .is_map = true };
    var collection = ObjectCollectionState{
        .coll_hash_seed = 0x523,
        .coll_hash_seeded = true,
    };
    var cold = ObjectColdState{ .collection_state = .init(&collection) };
    var storage = ObjectStorageState{ .owner_allocator = a };
    storage.cold.store(&cold, .release);
    o.storage.store(&storage, .release);
    defer collection.weak_entries.deinit(a);
    defer collection.weak_index.deinit(a);

    var keys: [128]u8 = undefined;
    for (&keys, 0..) |*key, index| {
        key.* = @intCast(index);
        try o.weakEntrySet(a, @ptrCast(key), Value.num(@floatFromInt(index)));
    }
    for (keys[0 .. keys.len - 1]) |*key|
        try std.testing.expect(o.weakEntryDelete(@ptrCast(key)));
    try std.testing.expectEqual(@as(usize, 1), collection.weak_entries.items.len);
    const old_list_capacity = collection.weak_entries.capacity;
    const old_index_capacity = collection.weak_index.capacity();

    var failing: std.testing.FailingAllocator = .init(a, .{ .fail_index = 0 });
    storage.backing_allocator = failing.allocator();
    storage.storeBackingFlags(.{ .allocator_active = true, .weak_entries = true });
    o.maybeCompactWeakEntriesAfterPrune();
    storage.backing_allocator = a;

    try std.testing.expectEqual(old_list_capacity, collection.weak_entries.capacity);
    try std.testing.expectEqual(old_index_capacity, collection.weak_index.capacity());
    try std.testing.expectEqual(@as(f64, 127), o.weakEntryGet(@ptrCast(&keys[127])).?.asNum());
    try std.testing.expectEqual(@as(usize, 1), collection.weak_index.count());
}

test "strong collection index keeps exact collision chains through deletion" {
    const a = std.testing.allocator;
    var o = Object{ .is_map = true };
    const cold = try o.ensureCold(a);
    const collection = try o.ensureCollectionState(a);
    defer a.destroy(o.storageState().?);
    defer a.destroy(cold);
    defer a.destroy(collection);
    defer collection.coll_index.deinit(a);
    defer collection.coll_next.deinit(a);

    const hash: u64 = 0x513;
    try std.testing.expect(o.collIndexPut(a, hash, 0));
    try std.testing.expect(o.collIndexPut(a, hash, 1));
    try std.testing.expect(o.collIndexPut(a, hash, 2));
    try std.testing.expectEqual(@as(?u32, 2), o.collIndexHead(hash));
    try std.testing.expectEqual(@as(?u32, 1), o.collIndexNext(2));
    try std.testing.expectEqual(@as(?u32, 0), o.collIndexNext(1));
    try std.testing.expectEqual(@as(?u32, null), o.collIndexNext(0));

    o.collIndexRemove(hash, 1);
    try std.testing.expectEqual(@as(?u32, 2), o.collIndexHead(hash));
    try std.testing.expectEqual(@as(?u32, 0), o.collIndexNext(2));
    o.collIndexRemove(hash, 2);
    try std.testing.expectEqual(@as(?u32, 0), o.collIndexHead(hash));
    o.collIndexRemove(hash, 0);
    try std.testing.expectEqual(@as(?u32, null), o.collIndexHead(hash));

    o.collIndexReset();
    try std.testing.expectEqual(@as(usize, 0), collection.coll_next.items.len);
    try std.testing.expect(!collection.coll_unindexed);
}

test "strong collection index allocation failure never publishes a partial bucket" {
    const a = std.testing.allocator;
    // Exercise failure before either reserve and between the two reserves. The
    // latter may retain unused capacity, but neither path may publish a chain
    // element or a hash head that an absent lookup could trust.
    for (0..2) |fail_index| {
        var o = Object{ .is_set = true };
        const cold = try o.ensureCold(a);
        const collection = try o.ensureStrongCollectionState(a, 0x513);
        defer a.destroy(o.storageState().?);
        defer a.destroy(cold);
        defer a.destroy(collection);
        defer collection.coll_index.deinit(a);
        defer collection.coll_next.deinit(a);

        var failing: std.testing.FailingAllocator = .init(a, .{ .fail_index = fail_index });
        try std.testing.expect(!o.collIndexPut(failing.allocator(), 0xabc, 0));
        try std.testing.expectEqual(@as(usize, 0), collection.coll_index.count());
        try std.testing.expectEqual(@as(usize, 0), collection.coll_next.items.len);

        o.collDisableIndex(a);
        try std.testing.expect(o.collUnindexed());
        try std.testing.expectEqual(@as(?u32, null), o.collIndexHead(0xabc));
    }
}

test "weak collection explicit delete reclaims high-water backing with 4x hysteresis and survives OOM (#1270)" {
    const a = std.testing.allocator;
    var o = Object{ .is_weak = true, .is_map = true };
    var collection = ObjectCollectionState{
        .coll_hash_seed = 0x1270,
        .coll_hash_seeded = true,
    };
    var cold = ObjectColdState{ .collection_state = .init(&collection) };
    var storage = ObjectStorageState{
        .owner_allocator = a,
        .backing_allocator = a,
    };
    storage.storeBackingFlags(.{ .allocator_active = true, .weak_entries = true });
    storage.cold.store(&cold, .release);
    o.storage.store(&storage, .release);
    defer collection.weak_entries.deinit(a);
    defer collection.weak_index.deinit(a);

    var keys: [256]u8 = undefined;
    for (&keys, 0..) |*key, index| {
        key.* = @intCast(index);
        try o.weakEntrySet(a, @ptrCast(key), Value.num(@floatFromInt(index)));
    }
    const peak_list_cap = collection.weak_entries.capacity;
    const peak_index_cap = collection.weak_index.capacity();
    try std.testing.expect(peak_list_cap >= 256);

    // Delete 200 keys -> len=56 <= peak_list_cap/4 triggers compaction automatically.
    for (keys[0..200]) |*key| {
        try std.testing.expect(o.weakEntryDelete(@ptrCast(key)));
    }
    try std.testing.expectEqual(@as(usize, 56), collection.weak_entries.items.len);
    try std.testing.expect(collection.weak_entries.capacity < peak_list_cap);
    try std.testing.expect(collection.weak_index.capacity() <= peak_index_cap);
    for (keys[200..], 200..) |*key, idx| {
        try std.testing.expectEqual(@as(f64, @floatFromInt(idx)), o.weakEntryGet(@ptrCast(key)).?.asNum());
    }

    // Delete remaining keys -> reaches zero capacity (complete backing reclamation).
    for (keys[200..]) |*key| {
        try std.testing.expect(o.weakEntryDelete(@ptrCast(key)));
    }
    try std.testing.expectEqual(@as(usize, 0), collection.weak_entries.items.len);
    try std.testing.expectEqual(@as(usize, 0), collection.weak_entries.capacity);
    try std.testing.expectEqual(@as(usize, 0), collection.weak_index.capacity());

    // Refill, inject OOM during delete compaction -> retains exact remaining entries safely.
    for (&keys, 0..) |*key, index| {
        try o.weakEntrySet(a, @ptrCast(key), Value.num(@floatFromInt(index + 1000)));
    }
    var failing: std.testing.FailingAllocator = .init(a, .{ .fail_index = 0 });
    storage.backing_allocator = failing.allocator();
    for (keys[0..240]) |*key| {
        try std.testing.expect(o.weakEntryDelete(@ptrCast(key)));
    }
    storage.backing_allocator = a;
    try std.testing.expectEqual(@as(usize, 16), collection.weak_entries.items.len);
    for (keys[240..], 240..) |*key, idx| {
        try std.testing.expectEqual(@as(f64, @floatFromInt(idx + 1000)), o.weakEntryGet(@ptrCast(key)).?.asNum());
    }
}

test "weak collection concurrent set, get, and compacting delete are TSan-clean (#1270)" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const previous_locks = Object.element_locks_enabled.swap(true, .acq_rel);
    defer Object.element_locks_enabled.store(previous_locks, .release);
    const a = std.heap.smp_allocator;
    var o = Object{ .is_weak = true, .is_map = true };
    var collection = ObjectCollectionState{
        .coll_hash_seed = 0x7a51,
        .coll_hash_seeded = true,
    };
    var cold = ObjectColdState{ .collection_state = .init(&collection) };
    var storage = ObjectStorageState{
        .owner_allocator = a,
        .backing_allocator = a,
    };
    storage.storeBackingFlags(.{ .allocator_active = true, .weak_entries = true });
    storage.cold.store(&cold, .release);
    o.storage.store(&storage, .release);
    defer collection.weak_entries.deinit(a);
    defer collection.weak_index.deinit(a);

    var keys: [4][64]u8 = undefined;
    for (0..4) |lane| {
        for (0..64) |i| keys[lane][i] = @intCast(i);
    }

    const Worker = struct {
        obj: *Object,
        lane_keys: *[64]u8,
        alloc: std.mem.Allocator,
        fn run(self: @This()) void {
            for (0..4) |_| {
                for (self.lane_keys, 0..) |*k, idx| {
                    self.obj.weakEntrySet(self.alloc, @ptrCast(k), Value.num(@floatFromInt(idx))) catch unreachable;
                }
                for (self.lane_keys, 0..) |*k, idx| {
                    const got = self.obj.weakEntryGet(@ptrCast(k)).?;
                    std.debug.assert(got.asNum() == @as(f64, @floatFromInt(idx)));
                }
                for (self.lane_keys) |*k| {
                    std.debug.assert(self.obj.weakEntryDelete(@ptrCast(k)));
                }
            }
        }
    };

    var threads: [4]std.Thread = undefined;
    for (0..4) |lane| {
        threads[lane] = try std.Thread.spawn(.{}, Worker.run, .{Worker{
            .obj = &o,
            .lane_keys = &keys[lane],
            .alloc = a,
        }});
    }
    for (&threads) |*th| th.join();
    try std.testing.expectEqual(@as(usize, 0), o.weakEntryCount());
    try std.testing.expectEqual(@as(usize, 0), collection.weak_entries.capacity);
}

test "strong collection insertion serial reservation is atomic and clear is monotonic" {
    const a = std.testing.allocator;
    var o = Object{ .is_map = true };
    const cold = try o.ensureCold(a);
    const collection = try o.ensureStrongCollectionState(a, 0x514);
    defer a.destroy(o.storageState().?);
    defer a.destroy(cold);
    defer a.destroy(collection);
    defer collection.coll_index.deinit(a);
    defer collection.coll_next.deinit(a);
    defer collection.coll_serials.deinit(a);

    var failing: std.testing.FailingAllocator = .init(a, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, o.collPrepareInsert(failing.allocator()));
    try std.testing.expectEqual(@as(usize, 0), collection.coll_serials.items.len);
    try std.testing.expectEqual(@as(u64, 0), collection.coll_next_serial);
    try std.testing.expectEqual(@as(usize, 0), collection.coll_live_count);

    const first = try o.collPrepareInsert(a);
    o.collCommitInsert(first);
    try std.testing.expectEqual(@as(u64, 0), collection.coll_serials.items[0]);
    o.collIndexReset();
    try std.testing.expectEqual(@as(usize, 0), collection.coll_serials.items.len);
    try std.testing.expectEqual(@as(u64, 1), try o.collPrepareInsert(a));
}

test "FinalizationRegistry takes ready cells in registration order without shifting" {
    const a = std.testing.allocator;
    var o = Object{ .behavior = .{ .is_finalization_registry = true } };
    const cold = try o.ensureCold(a);
    defer a.destroy(o.storageState().?);
    defer a.destroy(cold);

    var token: u8 = 1;
    var targets: [6]u8 = .{ 0, 1, 2, 3, 4, 5 };
    for (&targets, 0..) |*target, i|
        try o.finRecordAppend(a, .{ .target = @ptrCast(target), .held = Value.num(@floatFromInt(i)), .token = if (i == 4) @ptrCast(&token) else null });
    const records = cold.finalization_records.?;
    defer a.destroy(records);
    defer records.list.deinit(a);

    // The collector found cells 1, 3, 4 and 5 dead.
    for ([_]usize{ 5, 1, 4, 3 }) |i| {
        records.list.items[i].ready = true;
        records.list.items[i].target = null;
        records.noteReady(i);
    }
    try std.testing.expectEqual(@as(f64, 1), o.finRecordTakeReady().?.held.asNum());
    try std.testing.expectEqual(@as(f64, 3), o.finRecordTakeReady().?.held.asNum());
    // Taking leaves tombstones rather than moving later cells.
    try std.testing.expectEqual(@as(usize, 6), records.list.items.len);
    try std.testing.expectEqual(@as(usize, 2), records.taken);

    // A cleanup callback unregisters cell 4 mid-drain, and a collection marks
    // cell 0 ready below the cursor: both must be honored, still in order.
    try std.testing.expect(o.finRecordUnregister(@ptrCast(&token)));
    records.list.items[0].ready = true;
    records.list.items[0].target = null;
    records.noteReady(0);
    try std.testing.expectEqual(@as(f64, 0), o.finRecordTakeReady().?.held.asNum());
    try std.testing.expectEqual(@as(f64, 5), o.finRecordTakeReady().?.held.asNum());
    try std.testing.expect(o.finRecordTakeReady() == null);

    // The finished drain compacted its tombstones; cell 2 remains, unready.
    try std.testing.expectEqual(@as(usize, 1), records.list.items.len);
    try std.testing.expectEqual(@as(usize, 0), records.taken);
    try std.testing.expectEqual(@as(f64, 2), records.list.items[0].held.asNum());
    try std.testing.expect(!records.list.items[0].ready);
}

test "FinalizationRegistry unregister stable-compacts matching records" {
    const a = std.testing.allocator;
    var o = Object{ .behavior = .{ .is_finalization_registry = true } };
    const cold = try o.ensureCold(a);
    defer a.destroy(o.storageState().?);
    defer a.destroy(cold);

    var token_a: u8 = 1;
    var token_b: u8 = 2;
    var token_c: u8 = 3;
    var target1: u8 = 11;
    var target2: u8 = 12;
    var target3: u8 = 13;
    var target4: u8 = 14;
    var target5: u8 = 15;
    try o.finRecordAppend(a, .{ .target = @ptrCast(&target1), .held = Value.num(1), .token = @ptrCast(&token_a) });
    const records = cold.finalization_records.?;
    defer a.destroy(records);
    defer records.list.deinit(a);
    try o.finRecordAppend(a, .{ .target = @ptrCast(&target2), .held = Value.num(2), .token = @ptrCast(&token_b) });
    try o.finRecordAppend(a, .{ .target = @ptrCast(&target3), .held = Value.num(3), .token = @ptrCast(&token_a) });
    try o.finRecordAppend(a, .{ .target = @ptrCast(&target4), .held = Value.num(4), .token = @ptrCast(&token_c) });
    try o.finRecordAppend(a, .{ .target = @ptrCast(&target5), .held = Value.num(5), .token = @ptrCast(&token_a) });

    try std.testing.expect(o.finRecordUnregister(@ptrCast(&token_a)));
    try std.testing.expectEqual(@as(usize, 2), records.list.items.len);
    try std.testing.expectEqual(@as(f64, 2), records.list.items[0].held.asNum());
    try std.testing.expectEqual(@as(f64, 4), records.list.items[1].held.asNum());
    try std.testing.expectEqual(@intFromPtr(&token_b), @intFromPtr(records.list.items[0].token.?));
    try std.testing.expectEqual(@intFromPtr(&token_c), @intFromPtr(records.list.items[1].token.?));

    var missing: u8 = 4;
    try std.testing.expect(!o.finRecordUnregister(@ptrCast(&missing)));
    try std.testing.expect(o.finRecordUnregister(@ptrCast(&token_b)));
    try std.testing.expectEqual(@as(usize, 1), records.list.items.len);
    try std.testing.expectEqual(@as(f64, 4), records.list.items[0].held.asNum());
}

test "stringToNumber flat-latin1 trims NBSP by byte, matching the WTF-8 path" {
    // "  5 " (NBSP, space, '5', space). Flat latin1 image is 1 byte/unit:
    // A0 20 35 20; the equivalent WTF-8 image encodes NBSP as C2 A0.
    try std.testing.expectEqual(@as(f64, 5), stringToNumber("\xa0\x20\x35\x20", true));
    try std.testing.expectEqual(@as(f64, 5), stringToNumber("\xc2\xa0\x20\x35\x20", false));
    // NBSP-wrapped decimal, flat.
    try std.testing.expectEqual(@as(f64, 0.5), stringToNumber("\xa00.5\xa0", true));
    // Pure ASCII is identical under either flag.
    try std.testing.expectEqual(@as(f64, 42), stringToNumber("  42  ", false));
    try std.testing.expectEqual(@as(f64, 42), stringToNumber("  42  ", true));
    // A non-numeric flat latin1 byte (é = 0xE9) is NaN, not a spurious parse.
    try std.testing.expect(std.math.isNan(stringToNumber("\xe9", true)));
}
