//! Structured serialize/deserialize (Phase 4 of
//! https://github.com/zig-utils/zig-js/issues/1): the HTML structured-clone
//! algorithm subset for the engine's types, in two phases — serialize a value
//! graph into a context-independent byte stream, deserialize that stream into
//! a (possibly different) realm's arena. The byte form is deliberately the
//! contract: it is the `postMessage` wire format for Phase 5 workers, so it
//! must never contain pointers. Each frame owns a manifest of opaque,
//! unguessable, single-use SharedArrayBuffer tokens; payloads refer to the
//! manifest by canonical index. Deserialization or frame release atomically
//! consumes every retained process-wide storage reference. The manifest keeps
//! cleanup independent of payload parsing, including for rejected payloads.
//!
//! Supported: primitives, BigInt, plain objects (own enumerable props, read
//! through [[Get]] so getters run), Arrays (dense elements + holes + named
//! props), Date, RegExp, Map, Set, Error family, Boolean/Number/String
//! wrappers, ArrayBuffer (byte copy; resizability preserved), growable and
//! fixed SharedArrayBuffer (storage shared), every TypedArray kind, DataView.
//! Cycles and identity (`a.x === a.y`) are preserved via a memo table.
//! Rejected with a DataCloneError DOMException: functions, symbols,
//! proxies, promises, generators, WeakMap/WeakSet/WeakRef, module namespaces,
//! arguments objects, detached ArrayBuffers.

const std = @import("std");
const value = @import("value.zig");
const interpreter = @import("interpreter.zig");
const builtins = @import("builtins.zig");
const shared_buffer = @import("shared_buffer.zig");
const agent = @import("agent.zig");
const gc_mod = @import("gc.zig");

const Value = value.Value;
const Interpreter = interpreter.Interpreter;
const HostError = value.HostError;
pub const SerializeLimitError = HostError || error{MessageTooLarge};

/// Operation-local handles keep root indices authoritative when a getter or
/// allocation recovery relocates cells. Fallbacks are used only without GC.
const RootedValue = struct {
    slot: usize,
    fallback: Value,

    fn init(machine: *Interpreter, v: Value) HostError!RootedValue {
        return .{ .slot = try machine.pushTempRoot(v), .fallback = v };
    }

    fn get(root: RootedValue, machine: *Interpreter) Value {
        return machine.tempRoot(root.slot, root.fallback);
    }

    fn object(root: RootedValue, machine: *Interpreter) *value.Object {
        return root.get(machine).asObj();
    }
};

const SharedRefToken = [16]u8;
const wire_magic = "ZJSC".*;
const wire_version: u8 = 2;
const wire_header_len = wire_magic.len + @sizeOf(u8) + @sizeOf(u32) + @sizeOf(u64);
const shared_array_buffer_wire_len = 1 + @sizeOf(u32) + 2 * @sizeOf(u64);
/// Root is depth zero. A payload may nest this many child values while keeping
/// serializer, preflight, and deserializer recursion safely off the host stack
/// limit. This is a wire-format complexity contract, not a JS call-stack cap.
pub const max_nesting_depth: u16 = 256;

var shared_ref_lock: std.atomic.Mutex = .unlocked;
var shared_ref_map: std.AutoHashMapUnmanaged(SharedRefToken, *shared_buffer.SharedBufferStorage) = .empty;

fn lockSharedRefs() void {
    var spins: usize = 0;
    while (!shared_ref_lock.tryLock()) : (spins += 1) {
        if ((spins & 0x3f) == 0x3f) std.Thread.yield() catch {} else std.atomic.spinLoopHint();
    }
}

fn registerSharedRefToken(storage: *shared_buffer.SharedBufferStorage) error{OutOfMemory}!SharedRefToken {
    const retained = storage.tryRetain() orelse return error.OutOfMemory;
    errdefer retained.release();

    var token: SharedRefToken = undefined;
    while (true) {
        agent.engineIo().randomSecure(&token) catch return error.OutOfMemory;
        lockSharedRefs();
        const gop = shared_ref_map.getOrPut(std.heap.smp_allocator, token) catch |err| {
            shared_ref_lock.unlock();
            return err;
        };
        if (gop.found_existing) {
            shared_ref_lock.unlock();
            continue;
        }
        gop.value_ptr.* = retained;
        shared_ref_lock.unlock();
        return token;
    }
}

fn consumeSharedRefToken(token: SharedRefToken) ?*shared_buffer.SharedBufferStorage {
    lockSharedRefs();
    defer shared_ref_lock.unlock();
    const removed = shared_ref_map.fetchRemove(token) orelse return null;
    // Retain a small baseline capacity to avoid freeing and reallocating the
    // map on every single-SAB clone round trip (#310).
    if (shared_ref_map.count() == 0 and shared_ref_map.capacity() > 64) {
        shared_ref_map.deinit(std.heap.smp_allocator);
        shared_ref_map = .empty;
    }
    return removed.value;
}

fn releaseSharedRefToken(token: SharedRefToken) bool {
    const storage = consumeSharedRefToken(token) orelse return false;
    storage.release();
    return true;
}

fn sharedRefTokenExists(token: SharedRefToken) bool {
    lockSharedRefs();
    defer shared_ref_lock.unlock();
    return shared_ref_map.contains(token);
}

fn sharedRefTokenCount() usize {
    lockSharedRefs();
    defer shared_ref_lock.unlock();
    return shared_ref_map.count();
}

const Tag = enum(u8) {
    undef,
    null_v,
    bool_v,
    number,
    string,
    bigint,
    bigint_text,
    ref,
    object,
    array,
    date,
    regexp,
    map,
    set,
    error_obj,
    wrapper,
    array_buffer,
    shared_array_buffer,
    typed_array,
    data_view,
    blob,
    file,
};

// ---- writer -----------------------------------------------------------------

const Writer = struct {
    out: std.ArrayListUnmanaged(u8) = .empty,
    gpa: std.mem.Allocator,
    limit: usize = std.math.maxInt(usize),
    limit_exceeded: bool = false,

    fn reserve(w: *Writer, additional: usize) error{OutOfMemory}!void {
        if (additional > w.limit -| w.out.items.len) {
            w.limit_exceeded = true;
            return error.OutOfMemory;
        }
    }

    fn tag(w: *Writer, t: Tag) error{OutOfMemory}!void {
        try w.reserve(@sizeOf(u8));
        try w.out.append(w.gpa, @backingInt(t));
    }
    fn byte(w: *Writer, b: u8) error{OutOfMemory}!void {
        try w.reserve(@sizeOf(u8));
        try w.out.append(w.gpa, b);
    }
    fn int(w: *Writer, comptime T: type, v: T) error{OutOfMemory}!void {
        try w.reserve(@sizeOf(T));
        var buf: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &buf, v, .little);
        try w.out.appendSlice(w.gpa, &buf);
    }
    fn num(w: *Writer, v: f64) error{OutOfMemory}!void {
        try w.int(u64, @bitCast(v));
    }
    fn str(w: *Writer, s: []const u8) error{ OutOfMemory, Overflow }!void {
        const len = std.math.cast(u32, s.len) orelse return error.Overflow;
        const field_len = std.math.add(usize, @sizeOf(u32), s.len) catch return error.Overflow;
        try w.reserve(field_len);
        // Reserve the whole field atomically, then append without repeating
        // the budget check in `int`.
        var len_buf: [@sizeOf(u32)]u8 = undefined;
        std.mem.writeInt(u32, &len_buf, len, .little);
        try w.out.appendSlice(w.gpa, &len_buf);
        try w.out.appendSlice(w.gpa, s);
    }
    /// Write the canonical WTF-8 content of a String Value. Flat Latin-1 is a
    /// physical one-byte-per-code-unit image, so fill the final wire field
    /// directly instead of allocating a temporary transcode and copying it.
    fn valueStr(w: *Writer, v: Value) error{ OutOfMemory, Overflow }!void {
        std.debug.assert(v.isString());
        const bytes = v.asStr();
        if (!v.strIsFlatLatin1()) return w.str(bytes);

        return w.flatLatin1Str(bytes);
    }

    fn flatLatin1Str(w: *Writer, bytes: []const u8) error{ OutOfMemory, Overflow }!void {
        var extra: usize = 0;
        for (bytes) |byte_value| extra += @intFromBool(byte_value >= 0x80);
        const canonical_len = std.math.add(usize, bytes.len, extra) catch return error.Overflow;
        const wire_len = std.math.cast(u32, canonical_len) orelse return error.Overflow;
        const field_len = std.math.add(usize, @sizeOf(u32), canonical_len) catch return error.Overflow;
        try w.reserve(field_len);
        // Capacity is acquired before publishing the length, so OOM cannot
        // leave a partial field in an otherwise reusable serializer buffer.
        try w.out.ensureUnusedCapacity(w.gpa, field_len);
        var len_buf: [@sizeOf(u32)]u8 = undefined;
        std.mem.writeInt(u32, &len_buf, wire_len, .little);
        w.out.appendSliceAssumeCapacity(&len_buf);
        for (bytes) |byte_value| {
            if (byte_value < 0x80) {
                w.out.appendAssumeCapacity(byte_value);
            } else {
                w.out.appendAssumeCapacity(@intCast(0xC0 | (byte_value >> 6)));
                w.out.appendAssumeCapacity(@intCast(0x80 | (byte_value & 0x3F)));
            }
        }
    }
};

// ---- reader -----------------------------------------------------------------

const Reader = struct {
    bytes: []const u8,
    pos: usize = 0,

    const Error = error{Malformed};

    fn tag(r: *Reader) Error!Tag {
        const b = try r.byte();
        if (b > @backingInt(Tag.file)) return error.Malformed;
        return @fromBackingInt(@intCast(b));
    }
    fn byte(r: *Reader) Error!u8 {
        if (r.pos >= r.bytes.len) return error.Malformed;
        defer r.pos += 1;
        return r.bytes[r.pos];
    }
    fn flag(r: *Reader) Error!bool {
        const b = try r.byte();
        if (b > 1) return error.Malformed;
        return b == 1;
    }
    fn int(r: *Reader, comptime T: type) Error!T {
        const n = @sizeOf(T);
        if (n > r.bytes.len - r.pos) return error.Malformed;
        defer r.pos += n;
        return std.mem.readInt(T, r.bytes[r.pos..][0..n], .little);
    }
    fn num(r: *Reader) Error!f64 {
        return @bitCast(try r.int(u64));
    }
    fn str(r: *Reader) Error![]const u8 {
        const n = std.math.cast(usize, try r.int(u32)) orelse return error.Malformed;
        if (n > r.bytes.len - r.pos) return error.Malformed;
        defer r.pos += n;
        return r.bytes[r.pos..][0..n];
    }

    fn ensureCountFits(r: *Reader, count: u32, minimum_bytes_each: usize) Error!void {
        const n = std.math.cast(usize, count) orelse return error.Malformed;
        if (n > (r.bytes.len - r.pos) / minimum_bytes_each) return error.Malformed;
    }
};

// ---- serialize ----------------------------------------------------------------

const Serializer = struct {
    self: *Interpreter,
    w: Writer,
    /// Object identity → pre-order id (the deserializer reconstructs the same
    /// numbering by creating object shells in read order).
    memo: value.RuntimeObjectIdentityMapUnmanaged(u32) = .empty,
    /// Memoized non-shared ArrayBuffer serialized byte lengths so views over a
    /// buffer resized by an intermediate getter validate against the serialized
    /// snapshot rather than the grown live buffer (#285).
    buffer_byte_lens: value.RuntimeObjectIdentityMapUnmanaged(usize) = .empty,
    memo_context: ?value.RuntimeObjectIdentityHashContext = null,
    next_id: u32 = 0,
    shared_tokens: std.ArrayListUnmanaged(SharedRefToken) = .empty,

    fn throwClone(s: *Serializer, what: []const u8) HostError {
        // A structured-clone failure is a DataCloneError DOMException (not a plain
        // TypeError). The call sites label their detail "DataCloneError: X"; the
        // name carries that now, so strip the redundant prefix for the message.
        const prefix = "DataCloneError: ";
        const detail = if (std.mem.startsWith(u8, what, prefix)) what[prefix.len..] else what;
        return s.self.throwDOMException("DataCloneError", detail);
    }

    fn writeStr(s: *Serializer, text: []const u8) HostError!void {
        return s.w.str(text) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Overflow => s.throwClone("DataCloneError: structured clone string is too large"),
        };
    }

    fn writeValueStr(s: *Serializer, v: Value) HostError!void {
        return s.w.valueStr(v) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Overflow => s.throwClone("DataCloneError: structured clone string is too large"),
        };
    }

    fn wireU32(s: *Serializer, n: usize, what: []const u8) HostError!u32 {
        return std.math.cast(u32, n) orelse return s.throwClone(what);
    }

    fn wireU64(s: *Serializer, n: usize, what: []const u8) HostError!u64 {
        return std.math.cast(u64, n) orelse return s.throwClone(what);
    }

    const MapEntrySnapshot = struct { key: Value, val: Value };
    const ArraySnapshot = struct { logical_len: usize, elements: []Value, holes: []bool };

    fn rootSnapshotValue(s: *Serializer, v: Value) HostError!void {
        _ = try s.self.pushTempRoot(v);
    }

    fn snapshotSetEntries(s: *Serializer, o: *value.Object) HostError![]Value {
        var list: std.ArrayListUnmanaged(Value) = .empty;
        errdefer list.deinit(s.w.gpa);
        const elements_locked_1 = o.lockElements();
        defer o.unlockElements(elements_locked_1);
        for (o.elementsItems()) |entry| {
            if (entry.isObject() and entry.asObj().behavior.is_set_deleted) continue;
            try s.rootSnapshotValue(entry);
            try list.append(s.w.gpa, entry);
        }
        return list.items;
    }

    fn snapshotMapEntries(s: *Serializer, o: *value.Object) HostError![]MapEntrySnapshot {
        var list: std.ArrayListUnmanaged(MapEntrySnapshot) = .empty;
        errdefer list.deinit(s.w.gpa);
        var malformed = false;
        {
            const elements_locked_2 = o.lockElements();
            defer o.unlockElements(elements_locked_2);
            for (o.elementsItems()) |entry_v| {
                if (!entry_v.isObject()) {
                    malformed = true;
                    break;
                }
                const entry = entry_v.asObj();
                const elements_locked_3 = entry.lockElements();
                defer entry.unlockElements(elements_locked_3);
                if (entry.elementsItems().len == 0) continue; // deleted MapData slot
                if (entry.elementsItems().len < 2) {
                    malformed = true;
                    break;
                }
                const k = entry.elementsItems()[0];
                const v = entry.elementsItems()[1];
                try s.rootSnapshotValue(k);
                try s.rootSnapshotValue(v);
                try list.append(s.w.gpa, .{ .key = k, .val = v });
            }
        }
        // Throw DOMException strictly outside element spinlocks (#284).
        if (malformed) return s.throwClone("DataCloneError: malformed Map entry");
        return list.items;
    }

    fn snapshotArrayElements(s: *Serializer, o: *value.Object) HostError!ArraySnapshot {
        const elements_locked_4 = o.lockElements();
        defer o.unlockElements(elements_locked_4);
        const n = o.elementsItems().len;
        const elements = try s.w.gpa.alloc(Value, n);
        errdefer s.w.gpa.free(elements);
        const holes = try s.w.gpa.alloc(bool, n);
        errdefer s.w.gpa.free(holes);
        @memcpy(elements, o.elementsItems());
        const hole_map = o.holesMap();
        const has_attrs = o.attrsMap() != null;
        var key_buf: [24]u8 = undefined;
        for (elements, 0..) |el, i| {
            var hole = if (hole_map) |h| h.index.containsContext(i, h.hash_context) else false;
            if (!hole and has_attrs) {
                const idx_key = std.fmt.bufPrint(&key_buf, "{d}", .{i}) catch unreachable;
                if (!o.getAttr(idx_key).enumerable) hole = true;
            }
            holes[i] = hole;
            try s.rootSnapshotValue(if (hole) Value.undef() else el);
        }
        return .{ .logical_len = @max(n, o.arrayLengthFloor()), .elements = elements, .holes = holes };
    }

    fn childDepth(s: *Serializer, depth: u16) HostError!u16 {
        if (depth >= max_nesting_depth)
            return s.throwClone("DataCloneError: structured clone nesting limit exceeded");
        return depth + 1;
    }

    fn memoizedId(s: *const Serializer, identity: value.RuntimeObjectIdentity) ?u32 {
        const context = s.memo_context orelse return null;
        return s.memo.getContext(identity, context);
    }

    fn rememberObject(s: *Serializer, identity: value.RuntimeObjectIdentity) HostError!void {
        const object_id = s.next_id;
        const next_id = std.math.add(u32, object_id, 1) catch
            return s.throwClone("DataCloneError: too many structured clone objects");
        const memo_context = s.memo_context orelse
            value.RuntimeObjectIdentityHashContext{ .seed = try s.self.newSecureHashSeed() };
        try s.memo.putContext(s.w.gpa, identity, object_id, memo_context);
        // Keep the context private until its first exact entry exists. An OOM
        // above therefore publishes neither a usable memo nor an object id and
        // a retry observes the same pre-order state.
        s.memo_context = memo_context;
        s.next_id = next_id;
    }

    fn ser(s: *Serializer, input: Value, depth: u16) HostError!void {
        const root = try RootedValue.init(s.self, input);
        defer s.self.restoreTempRoots(root.slot);
        const v = root.get(s.self);
        switch (v.kind()) {
            .undefined => try s.w.tag(.undef),
            .null => try s.w.tag(.null_v),
            .boolean => {
                try s.w.tag(.bool_v);
                try s.w.byte(@intFromBool(v.asBool()));
            },
            .number => {
                try s.w.tag(.number);
                try s.w.num(v.asNum());
            },
            .string => {
                try s.w.tag(.string);
                try s.writeValueStr(root.get(s.self));
            },
            .object => try s.serObject(root.object(s.self), depth),
        }
    }

    fn isNonCloneableHostObject(obj: *value.Object) bool {
        if (obj.behavior.is_finalization_registry or obj.behavior.is_shadow_realm or
            obj.behavior.is_abort_signal or obj.behavior.is_form_data)
            return true;
        if (obj.wasmModule() != null or obj.wasmInstance() != null or
            obj.wasmMemorySnapshot() != null or obj.wasmTable() != null or
            obj.wasmGlobal() != null or obj.wasmTag() != null or
            obj.wasmException() != null or obj.wasmFunction() != null or
            obj.wasmGcReference() != null)
            return true;
        if (obj.private_data_tag == .fetch_headers) return true;
        return obj.getOwn("\x00etBrand") != null or obj.getOwn("\x00Et") != null or
            obj.getOwn("\x00ACsig") != null or obj.getOwn("\x00Rstatus") != null or
            obj.getOwn("\x00Rbody") != null or obj.getOwn("\x00Qurl") != null or
            obj.getOwn("\x00Qbody") != null or obj.getOwn("\x00rsState") != null or
            obj.getOwn("\x00rrClosed") != null or obj.getOwn("\x00rcStream") != null or
            obj.getOwn("\x00Uhh") != null or obj.getOwn("\x00usp") != null or
            obj.getOwn("\x00tebrand") != null or obj.getOwn("\x00tdenc") != null or
            obj.getOwn("\x00#processBrand\x00runtime") != null or
            obj.getOwn("\x00cryptoBrand") != null;
    }

    fn serObject(s: *Serializer, input: *value.Object, depth: u16) HostError!void {
        const o = try RootedValue.init(s.self, Value.obj(input));
        defer s.self.restoreTempRoots(o.slot);
        // BigInts are JS *values*: no identity to preserve, no memo entry.
        if (o.object(s.self).is_bigint) {
            if (o.object(s.self).bigIntText()) |t| {
                try s.w.tag(.bigint_text);
                try s.writeStr(t);
            } else {
                try s.w.tag(.bigint);
                try s.w.int(i128, o.object(s.self).bigIntValue());
            }
            return;
        }
        const identity = value.RuntimeObjectIdentity.init(o.object(s.self));
        if (s.memoizedId(identity)) |id| {
            try s.w.tag(.ref);
            try s.w.int(u32, id);
            return;
        }
        // The DataCloneError set: values with behavior or identity that cannot
        // cross a serialization boundary (#304).
        if (o.object(s.self).jsFunction() != null or o.object(s.self).native != null or o.object(s.self).hostCallback() != null or o.object(s.self).boundFunction() != null)
            return s.throwClone("DataCloneError: function objects cannot be cloned");
        if (o.object(s.self).is_symbol) return s.throwClone("DataCloneError: Symbol values cannot be cloned");
        if (o.object(s.self).proxyTarget() != null or o.object(s.self).proxy_revoked)
            return s.throwClone("DataCloneError: Proxy objects cannot be cloned");
        if (o.object(s.self).promiseData() != null) return s.throwClone("DataCloneError: Promise objects cannot be cloned");
        if (o.object(s.self).generator() != null) return s.throwClone("DataCloneError: generator objects cannot be cloned");
        if (o.object(s.self).is_weak or o.object(s.self).weakRefTarget() != null)
            return s.throwClone("DataCloneError: weak collections cannot be cloned");
        if (o.object(s.self).moduleNs() != null) return s.throwClone("DataCloneError: module namespaces cannot be cloned");
        if (o.object(s.self).is_arguments) return s.throwClone("DataCloneError: arguments objects cannot be cloned");
        if (o.object(s.self).behavior.is_htmldda) return s.throwClone("DataCloneError: this object cannot be cloned");
        if (isNonCloneableHostObject(o.object(s.self)))
            return s.throwClone("DataCloneError: this object cannot be cloned");

        try s.rememberObject(identity);

        if (o.object(s.self).arrayBuffer()) |ab| {
            if (ab.is_shared) {
                const storage = ab.shared orelse return s.throwClone("DataCloneError: malformed SharedArrayBuffer");
                if (@sizeOf(SharedRefToken) > s.w.limit -| s.w.out.items.len) {
                    s.w.limit_exceeded = true;
                    return error.OutOfMemory;
                }
                const token = try registerSharedRefToken(storage);
                const token_index = std.math.cast(u32, s.shared_tokens.items.len) orelse {
                    _ = releaseSharedRefToken(token);
                    return s.throwClone("DataCloneError: too many SharedArrayBuffers");
                };
                s.shared_tokens.append(s.w.gpa, token) catch {
                    _ = releaseSharedRefToken(token);
                    return error.OutOfMemory;
                };
                // Debit message limit only after token registration succeeds (#310).
                s.w.limit -= @sizeOf(SharedRefToken);
                try s.w.tag(.shared_array_buffer);
                try s.w.int(u32, token_index);
                try s.w.int(u64, if (ab.shared_fixed_byte_length) |len|
                    try s.wireU64(len, "DataCloneError: SharedArrayBuffer length is too large")
                else
                    std.math.maxInt(u64));
                try s.w.int(u64, if (ab.max_byte_length) |max|
                    try s.wireU64(max, "DataCloneError: SharedArrayBuffer maximum is too large")
                else
                    std.math.maxInt(u64));
                return;
            }
            ab.lockBuffer();
            if (ab.isDetached()) {
                ab.unlockBuffer();
                return s.throwClone("DataCloneError: detached ArrayBuffer cannot be cloned");
            }
            const max_len = ab.max_byte_length;
            const is_immutable = ab.immutable;
            const live_bytes = ab.bytes();
            // Enforce message byte limit BEFORE duplicating arbitrarily large buffers (#255).
            const wire_needed = 1 + @sizeOf(u64) + 1 + @sizeOf(u32) + live_bytes.len;
            if (wire_needed > s.w.limit -| s.w.out.items.len) {
                ab.unlockBuffer();
                s.w.limit_exceeded = true;
                return error.OutOfMemory;
            }
            const copied = s.w.gpa.dupe(u8, live_bytes) catch {
                ab.unlockBuffer();
                return error.OutOfMemory;
            };
            ab.unlockBuffer();
            defer s.w.gpa.free(copied);
            if (s.memo_context) |ctx| {
                try s.buffer_byte_lens.putContext(s.w.gpa, identity, copied.len, ctx);
            }
            try s.w.tag(.array_buffer);
            try s.w.int(u64, if (max_len) |m|
                try s.wireU64(m, "DataCloneError: ArrayBuffer maximum is too large")
            else
                std.math.maxInt(u64));
            try s.w.byte(@intFromBool(is_immutable));
            try s.writeStr(copied);
            return;
        }
        if (o.object(s.self).typedArray()) |ta0| {
            // Serialize the backing buffer first so its exact serialized length
            // is recorded in `buffer_byte_lens`, then validate bounds against
            // `@min(live_len, serialized_len)` under `ab.lockBuffer()` (#306).
            try s.w.tag(.typed_array);
            try s.w.byte(@backingInt(ta0.kind));
            try s.serObject(ta0.buffer, try s.childDepth(depth));
            const ta = o.object(s.self).typedArray() orelse
                return s.throwClone("DataCloneError: TypedArray is out of bounds");
            if (ta.buffer.arrayBuffer()) |ab| {
                const buf_identity = value.RuntimeObjectIdentity.init(ta.buffer);
                const serialized_len: ?usize = if (!ab.is_shared)
                    if (s.memo_context) |ctx| s.buffer_byte_lens.getContext(buf_identity, ctx) else null
                else
                    null;
                ab.lockBuffer();
                const detached = ab.isDetached();
                const live_len = ab.bytes().len;
                ab.unlockBuffer();
                if (detached) return s.throwClone("DataCloneError: detached ArrayBuffer cannot be cloned");
                const byte_len = if (serialized_len) |sl| @min(live_len, sl) else live_len;
                const elem_bytes = ta.kind.byteSize();
                const view_end = if (ta.track_length)
                    ta.byte_offset
                else
                    std.math.add(usize, ta.byte_offset, std.math.mul(usize, ta.length, elem_bytes) catch
                        return s.throwClone("DataCloneError: TypedArray is out of bounds")) catch
                        return s.throwClone("DataCloneError: TypedArray is out of bounds");
                if (ta.byte_offset % elem_bytes != 0 or view_end > byte_len)
                    return s.throwClone("DataCloneError: TypedArray is out of bounds");
            }
            try s.w.int(u64, try s.wireU64(ta.byte_offset, "DataCloneError: TypedArray offset is too large"));
            try s.w.int(u64, if (ta.track_length) 0 else try s.wireU64(ta.length, "DataCloneError: TypedArray length is too large"));
            try s.w.byte(@intFromBool(ta.track_length));
            return;
        }
        if (o.object(s.self).dataView()) |dv0| {
            try s.w.tag(.data_view);
            try s.serObject(dv0.buffer, try s.childDepth(depth));
            const dv = o.object(s.self).dataView() orelse
                return s.throwClone("DataCloneError: DataView is out of bounds");
            if (dv.buffer.arrayBuffer()) |ab| {
                const buf_identity = value.RuntimeObjectIdentity.init(dv.buffer);
                const serialized_len: ?usize = if (!ab.is_shared)
                    if (s.memo_context) |ctx| s.buffer_byte_lens.getContext(buf_identity, ctx) else null
                else
                    null;
                ab.lockBuffer();
                const detached = ab.isDetached();
                const live_len = ab.bytes().len;
                ab.unlockBuffer();
                if (detached) return s.throwClone("DataCloneError: detached ArrayBuffer cannot be cloned");
                const byte_len = if (serialized_len) |sl| @min(live_len, sl) else live_len;
                const view_end = if (dv.track_length)
                    dv.byte_offset
                else
                    std.math.add(usize, dv.byte_offset, dv.byte_length) catch
                        return s.throwClone("DataCloneError: DataView is out of bounds");
                if (view_end > byte_len) return s.throwClone("DataCloneError: DataView is out of bounds");
            }
            try s.w.int(u64, try s.wireU64(dv.byte_offset, "DataCloneError: DataView offset is too large"));
            try s.w.int(u64, if (dv.track_length) 0 else try s.wireU64(dv.byte_length, "DataCloneError: DataView length is too large"));
            try s.w.byte(@intFromBool(dv.track_length));
            return;
        }
        if (o.object(s.self).behavior.is_date) {
            try s.w.tag(.date);
            try s.w.num(o.object(s.self).dateMs());
            return;
        }
        if (o.object(s.self).behavior.is_regex) {
            try s.w.tag(.regexp);
            try s.writeStr(o.object(s.self).regexSource());
            try s.writeStr(o.object(s.self).regexFlags());
            return;
        }
        if (o.object(s.self).is_map) {
            try s.w.tag(.map);
            const root_mark = s.self.gc_temp_roots.items.len;
            defer s.self.restoreTempRoots(root_mark);
            const entries = try s.snapshotMapEntries(o.object(s.self));
            defer s.w.gpa.free(entries);
            try s.w.int(u32, try s.wireU32(entries.len, "DataCloneError: too many Map entries"));
            if (entries.len == 0) return;
            const child_depth = try s.childDepth(depth);
            for (entries, 0..) |entry, index| {
                try s.ser(s.self.tempRoot(root_mark + index * 2, entry.key), child_depth);
                try s.ser(s.self.tempRoot(root_mark + index * 2 + 1, entry.val), child_depth);
            }
            return;
        }
        if (o.object(s.self).is_set) {
            try s.w.tag(.set);
            const root_mark = s.self.gc_temp_roots.items.len;
            defer s.self.restoreTempRoots(root_mark);
            const entries = try s.snapshotSetEntries(o.object(s.self));
            defer s.w.gpa.free(entries);
            try s.w.int(u32, try s.wireU32(entries.len, "DataCloneError: too many Set entries"));
            if (entries.len == 0) return;
            const child_depth = try s.childDepth(depth);
            for (entries, 0..) |entry, index| try s.ser(s.self.tempRoot(root_mark + index, entry), child_depth);
            return;
        }
        if (o.object(s.self).behavior.is_error) {
            try s.w.tag(.error_obj);
            const dom_proto = s.self.realmIntrinsicProto("DOMException");
            const is_dom_exception = o.object(s.self).getOwn("\x00dommsg") != null or
                (dom_proto != null and o.object(s.self).proto == dom_proto.?);
            // Serialize the intrinsic error brand (`errorName()`) rather than
            // mutable `e.name`, so mutating `e.name = "TypeError"` never changes
            // the cloned prototype (#305).
            const intrinsic_name = o.object(s.self).errorName();
            try s.writeStr(intrinsic_name);
            // HTML StructuredSerializeInternal: read own DATA property `message`
            // (never invoking an accessor getter); omit if `undefined` (#305).
            if (is_dom_exception) {
                if (o.object(s.self).getOwn("\x00dommsg")) |dom_msg| {
                    if (dom_msg.isString()) {
                        try s.w.byte(1);
                        try s.writeValueStr(dom_msg);
                    } else {
                        try s.w.byte(0);
                    }
                } else {
                    try s.w.byte(0);
                }
            } else if (o.object(s.self).getAccessor("message") == null) {
                if (o.object(s.self).getOwn("message")) |own_msg| {
                    if (!own_msg.isUndefined()) {
                        const msg_str = try s.self.toStringV(own_msg);
                        try s.w.byte(1);
                        try s.writeStr(msg_str);
                    } else {
                        try s.w.byte(0);
                    }
                } else {
                    try s.w.byte(0);
                }
            } else {
                try s.w.byte(0);
            }
            try s.w.byte(@intFromBool(is_dom_exception));
            // Preserve AggregateError.errors when present as an own data property.
            if (!is_dom_exception and std.mem.eql(u8, intrinsic_name, "AggregateError") and
                o.object(s.self).getAccessor("errors") == null)
            {
                if (o.object(s.self).getOwn("errors")) |own_errors| {
                    const rooted_errors = try RootedValue.init(s.self, own_errors);
                    try s.w.byte(1);
                    try s.ser(rooted_errors.get(s.self), try s.childDepth(depth));
                } else {
                    try s.w.byte(0);
                }
            } else {
                try s.w.byte(0);
            }
            // Preserve SuppressedError.error and SuppressedError.suppressed (#305).
            if (!is_dom_exception and std.mem.eql(u8, intrinsic_name, "SuppressedError")) {
                const has_err = o.object(s.self).getOwn("error") != null or o.object(s.self).getAccessor("error") != null;
                if (has_err) {
                    const rooted_err = try RootedValue.init(s.self, try s.self.getProperty(o.get(s.self), "error"));
                    try s.w.byte(1);
                    try s.ser(rooted_err.get(s.self), try s.childDepth(depth));
                } else {
                    try s.w.byte(0);
                }
                const has_sup = o.object(s.self).getOwn("suppressed") != null or o.object(s.self).getAccessor("suppressed") != null;
                if (has_sup) {
                    const rooted_sup = try RootedValue.init(s.self, try s.self.getProperty(o.get(s.self), "suppressed"));
                    try s.w.byte(1);
                    try s.ser(rooted_sup.get(s.self), try s.childDepth(depth));
                } else {
                    try s.w.byte(0);
                }
            } else {
                try s.w.byte(0);
                try s.w.byte(0);
            }
            // HTML structured clone copies an Error's own `cause` when present
            // (including own accessor `cause` or an own `cause` of `undefined`).
            const has_own_cause = o.object(s.self).getOwn("cause") != null or o.object(s.self).getAccessor("cause") != null;
            if (has_own_cause) {
                const rooted_cause = try RootedValue.init(s.self, try s.self.getProperty(o.get(s.self), "cause"));
                try s.w.byte(1);
                try s.ser(rooted_cause.get(s.self), try s.childDepth(depth));
            } else {
                try s.w.byte(0);
            }
            return;
        }
        if (o.object(s.self).behavior.is_blob) {
            // Blob/File: copy the byte payload, MIME type, and (File) name/mtime.
            const bufv = o.object(s.self).getOwn("\x00blobbuf") orelse Value.undef();
            const buffer = try RootedValue.init(s.self, bufv);
            const is_file = o.object(s.self).behavior.is_file;
            try s.w.tag(if (is_file) .file else .blob);
            const current_buffer = buffer.get(s.self);
            var copied_blob: ?[]u8 = null;
            defer if (copied_blob) |buf| s.w.gpa.free(buf);
            const bytes: []const u8 = if (current_buffer.isObject()) blk: {
                if (current_buffer.asObj().arrayBuffer()) |ab| {
                    ab.lockBuffer();
                    const slice = if (!ab.isDetached()) ab.bytes() else &.{};
                    const wire_needed = @sizeOf(u32) + slice.len;
                    if (wire_needed > s.w.limit -| s.w.out.items.len) {
                        ab.unlockBuffer();
                        s.w.limit_exceeded = true;
                        return error.OutOfMemory;
                    }
                    const duped = s.w.gpa.dupe(u8, slice) catch {
                        ab.unlockBuffer();
                        return error.OutOfMemory;
                    };
                    ab.unlockBuffer();
                    copied_blob = duped;
                    break :blk duped;
                }
                break :blk &.{};
            } else &.{};
            try s.writeStr(bytes);
            const tv = o.object(s.self).getOwn("\x00blobtype");
            if (tv != null and tv.?.isString())
                try s.writeValueStr(tv.?)
            else
                try s.writeStr("");
            if (is_file) {
                const nv = o.object(s.self).getOwn("\x00filename");
                if (nv != null and nv.?.isString())
                    try s.writeValueStr(nv.?)
                else
                    try s.writeStr("");
                const mv = o.object(s.self).getOwn("\x00filemod");
                try s.w.num(if (mv != null and mv.?.isNumber()) mv.?.asNum() else 0);
            }
            return;
        }
        if (o.object(s.self).boxedPrimitive()) |p| {
            const primitive = try RootedValue.init(s.self, p);
            // Boolean/Number/String wrapper: the boxed primitive only.
            try s.w.tag(.wrapper);
            try s.ser(primitive.get(s.self), try s.childDepth(depth));
            return;
        }
        if (o.object(s.self).is_array) {
            try s.w.tag(.array);
            // When an array defines accessor properties (e.g. a getter on index 0),
            // HTML StructuredSerializeInternal requires visiting own enumerable
            // indices in ascending order via [[Get]] so side effects of lower-index
            // getters are observed by higher indices (#286).
            if (o.object(s.self).accessorsMap() != null) {
                const logical_len = o.object(s.self).arrayLength();
                try s.w.int(u64, try s.wireU64(logical_len, "DataCloneError: Array length is too large"));
                try s.w.int(u32, 0);
                try s.serNamedProps(o.object(s.self), null, depth);
                return;
            }
            // Read elements live index-by-index instead of pre-snapshotting all
            // dense elements up front so mutations made by getters nested inside
            // earlier elements are observed at later indices (#307).
            const initial = blk: {
                const obj = o.object(s.self);
                const locked = obj.lockElements();
                defer obj.unlockElements(locked);
                const n = obj.elementsItems().len;
                break :blk .{ .logical_len = @max(n, obj.arrayLengthFloor()), .dense_n = n };
            };
            const holes = try s.w.gpa.alloc(bool, initial.dense_n);
            defer s.w.gpa.free(holes);
            try s.w.int(u64, try s.wireU64(initial.logical_len, "DataCloneError: Array length is too large"));
            try s.w.int(u32, try s.wireU32(initial.dense_n, "DataCloneError: too many Array elements"));
            const child_depth = if (initial.dense_n == 0) 0 else try s.childDepth(depth);
            var key_buf: [24]u8 = undefined;
            for (0..initial.dense_n) |index| {
                const live_o = o.object(s.self);
                const idx_key = std.fmt.bufPrint(&key_buf, "{d}", .{index}) catch unreachable;
                // Check if an earlier element's getter installed an accessor on this index.
                if (live_o.getAccessor(idx_key) != null) {
                    const enum_ok = live_o.getAttr(idx_key).enumerable;
                    if (!enum_ok) {
                        holes[index] = true;
                        try s.w.byte(1);
                    } else {
                        holes[index] = false;
                        try s.w.byte(0);
                        const val = try s.self.getProperty(o.get(s.self), idx_key);
                        try s.ser(val, child_depth);
                    }
                    continue;
                }
                const live_elem: ?Value = elem_blk: {
                    const locked = live_o.lockElements();
                    defer live_o.unlockElements(locked);
                    const items = live_o.elementsItems();
                    if (index >= items.len) break :elem_blk null;
                    if (live_o.holesMap()) |h| {
                        if (h.index.containsContext(index, h.hash_context)) break :elem_blk null;
                    }
                    if (live_o.attrsMap() != null and !live_o.getAttr(idx_key).enumerable) break :elem_blk null;
                    break :elem_blk items[index];
                };
                if (live_elem) |el| {
                    holes[index] = false;
                    try s.w.byte(0);
                    try s.ser(el, child_depth);
                } else {
                    holes[index] = true;
                    try s.w.byte(1);
                }
            }
            try s.serNamedProps(o.object(s.self), holes, depth);
            return;
        }
        // Reject unhandled host / thread / native-state objects instead of
        // silently cloning them as empty plain objects.
        if (o.object(s.self).private_data_tag != .none)
            return s.throwClone("DataCloneError: this object cannot be cloned");
        try s.w.tag(.object);
        try s.serNamedProps(o.object(s.self), null, depth);
    }

    /// Own enumerable named properties, read through [[Get]] (getters run),
    /// in creation order. For arrays, only indices already emitted as dense
    /// non-hole elements are skipped; sparse tail indices and hole-index
    /// properties are preserved.
    fn serNamedProps(s: *Serializer, input: *value.Object, dense_holes: ?[]const bool, depth: u16) HostError!void {
        const o = try RootedValue.init(s.self, Value.obj(input));
        defer s.self.restoreTempRoots(o.slot);
        var keys_snapshot = try builtins.ownEnumerableKeys(s.self, o.object(s.self));
        defer keys_snapshot.deinit();
        const keys = keys_snapshot.items;
        var count: u32 = 0;
        for (keys) |k| {
            if (isEmittedDenseIndex(k, dense_holes)) continue;
            count = std.math.add(u32, count, 1) catch
                return s.throwClone("DataCloneError: too many object properties");
        }
        const count_pos = s.w.out.items.len;
        try s.w.int(u32, 0);
        if (count == 0) return;
        const child_depth = try s.childDepth(depth);
        var written: u32 = 0;
        for (keys) |k| {
            if (isEmittedDenseIndex(k, dense_holes)) continue;
            // Re-check own-property presence in case an earlier getter deleted
            // a later property, so we never read inherited prototype properties (#257).
            if (!interpreter.objectHasOwn(o.object(s.self), k)) continue;
            try s.writeStr(k);
            try s.ser(try s.self.getProperty(o.get(s.self), k), child_depth);
            written += 1;
        }
        std.mem.writeInt(u32, s.w.out.items[count_pos..][0..@sizeOf(u32)], written, .little);
    }
};

fn isEmittedDenseIndex(k: []const u8, dense_holes: ?[]const bool) bool {
    const holes = dense_holes orelse return false;
    const idx = value.canonicalIndex(k) orelse return false;
    return idx < holes.len and !holes[idx];
}

/// Serialize `v` into a self-contained byte stream allocated from `gpa`.
/// On error nothing is retained (SAB references taken for an earlier part of
/// a graph that later fails are released).
pub fn serialize(self: *Interpreter, gpa: std.mem.Allocator, v: Value) HostError![]u8 {
    return serializeWithLimit(self, gpa, v, std.math.maxInt(usize)) catch |err| switch (err) {
        error.MessageTooLarge => unreachable,
        error.OutOfMemory => error.OutOfMemory,
        error.Throw => error.Throw,
        error.OptShortCircuit => error.OptShortCircuit,
    };
}

/// Serialize while bounding the complete frame (header + SAB manifest +
/// payload). Limit rejection is a catchable clone error, and tokens retained
/// before a later rejection are released by the normal serializer unwind.
pub fn serializeWithLimit(
    self: *Interpreter,
    gpa: std.mem.Allocator,
    v: Value,
    max_frame_bytes: usize,
) SerializeLimitError![]u8 {
    const gc_saved = gc_mod.setActiveMachineContext(self);
    defer gc_mod.restoreActiveContext(gc_saved);
    const payload_limit = if (max_frame_bytes >= wire_header_len)
        max_frame_bytes - wire_header_len
    else
        0;
    var s = Serializer{ .self = self, .w = .{ .gpa = gpa, .limit = payload_limit } };
    defer s.memo.deinit(gpa);
    defer s.buffer_byte_lens.deinit(gpa);
    defer s.shared_tokens.deinit(gpa);
    defer s.w.out.deinit(gpa);
    errdefer {
        for (s.shared_tokens.items) |token| _ = releaseSharedRefToken(token);
    }
    s.ser(v, 0) catch |err| {
        if (err == error.OutOfMemory and s.w.limit_exceeded)
            return error.MessageTooLarge;
        return err;
    };
    const manifest_len = std.math.mul(usize, s.shared_tokens.items.len, @sizeOf(SharedRefToken)) catch
        return error.MessageTooLarge;
    const framed_len = std.math.add(usize, wire_header_len, manifest_len) catch
        return error.MessageTooLarge;
    const total_len = std.math.add(usize, framed_len, s.w.out.items.len) catch
        return error.MessageTooLarge;
    if (total_len > max_frame_bytes) return error.MessageTooLarge;
    return encodeFrame(gpa, s.shared_tokens.items, s.w.out.items) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Overflow => s.throwClone("DataCloneError: structured clone payload is too large"),
    };
}

/// Release the SAB storage references a serialized stream holds (use when a
/// stream is dropped without being deserialized). Manifests are independent
/// of payload validation, so cleanup remains complete for rejected payloads.
pub fn releaseSerialized(bytes: []const u8) void {
    var remaining = bytes;
    while (remaining.len > 0) {
        const frame_len = releaseFrame(remaining) orelse return;
        remaining = remaining[frame_len..];
    }
}

/// Whether a valid serialized stream retains process-local SharedArrayBuffer
/// storage references. This is used by persistence/cross-process boundaries,
/// whose returned byte slice must not silently depend on this process's token
/// registry. Fresh serializer output is always valid; malformed input returns
/// false and remains the deserializer's responsibility to reject.
pub fn hasSharedReferences(bytes: []const u8) bool {
    var remaining = bytes;
    while (remaining.len > 0) {
        const frame = readFrame(remaining) catch return false;
        if (frame.tokenCount() != 0) return true;
        remaining = remaining[frame.frame_len..];
    }
    return false;
}

const Frame = struct {
    tokens: []const u8,
    payload: []const u8,
    frame_len: usize,

    fn tokenCount(frame: Frame) usize {
        return frame.tokens.len / @sizeOf(SharedRefToken);
    }

    fn token(frame: Frame, index: usize) SharedRefToken {
        const start = index * @sizeOf(SharedRefToken);
        return frame.tokens[start .. start + @sizeOf(SharedRefToken)][0..@sizeOf(SharedRefToken)].*;
    }
};

fn encodeFrame(
    gpa: std.mem.Allocator,
    tokens: []const SharedRefToken,
    payload: []const u8,
) error{ OutOfMemory, Overflow }![]u8 {
    const token_count = std.math.cast(u32, tokens.len) orelse return error.Overflow;
    const payload_len = std.math.cast(u64, payload.len) orelse return error.Overflow;
    const manifest_len = std.math.mul(usize, tokens.len, @sizeOf(SharedRefToken)) catch return error.Overflow;
    const prefix_len = std.math.add(usize, wire_header_len, manifest_len) catch return error.Overflow;
    const total_len = std.math.add(usize, prefix_len, payload.len) catch return error.Overflow;
    const framed = try gpa.alloc(u8, total_len);
    var pos: usize = 0;
    @memcpy(framed[pos .. pos + wire_magic.len], &wire_magic);
    pos += wire_magic.len;
    framed[pos] = wire_version;
    pos += @sizeOf(u8);
    std.mem.writeInt(u32, framed[pos..][0..@sizeOf(u32)], token_count, .little);
    pos += @sizeOf(u32);
    std.mem.writeInt(u64, framed[pos..][0..@sizeOf(u64)], payload_len, .little);
    pos += @sizeOf(u64);
    for (tokens) |token| {
        @memcpy(framed[pos .. pos + @sizeOf(SharedRefToken)], &token);
        pos += @sizeOf(SharedRefToken);
    }
    @memcpy(framed[pos..], payload);
    return framed;
}

fn readFrame(bytes: []const u8) Reader.Error!Frame {
    if (bytes.len < wire_header_len) return error.Malformed;
    if (!std.mem.eql(u8, bytes[0..wire_magic.len], &wire_magic)) return error.Malformed;
    if (bytes[wire_magic.len] != wire_version) return error.Malformed;
    var pos: usize = wire_magic.len + @sizeOf(u8);
    const token_count = std.math.cast(usize, std.mem.readInt(u32, bytes[pos..][0..@sizeOf(u32)], .little)) orelse
        return error.Malformed;
    pos += @sizeOf(u32);
    const payload_len_raw = std.mem.readInt(u64, bytes[pos..][0..@sizeOf(u64)], .little);
    pos += @sizeOf(u64);
    const payload_len = std.math.cast(usize, payload_len_raw) orelse return error.Malformed;
    const manifest_len = std.math.mul(usize, token_count, @sizeOf(SharedRefToken)) catch return error.Malformed;
    if (manifest_len > bytes.len - pos) return error.Malformed;
    const payload_start = pos + manifest_len;
    if (payload_len > bytes.len - payload_start) return error.Malformed;
    const frame_len = std.math.add(usize, payload_start, payload_len) catch return error.Malformed;
    return .{
        .tokens = bytes[pos..payload_start],
        .payload = bytes[payload_start..frame_len],
        .frame_len = frame_len,
    };
}

/// Release a frame's manifest before inspecting its payload length. This is
/// deliberately separate from `readFrame`: a truncated or otherwise rejected
/// payload still owns every complete token named by its frame header.
fn releaseFrame(bytes: []const u8) ?usize {
    if (bytes.len < wire_header_len) return null;
    if (!std.mem.eql(u8, bytes[0..wire_magic.len], &wire_magic)) return null;
    if (bytes[wire_magic.len] != wire_version) return null;
    var pos: usize = wire_magic.len + @sizeOf(u8);
    const token_count = std.math.cast(usize, std.mem.readInt(u32, bytes[pos..][0..@sizeOf(u32)], .little)) orelse
        return null;
    pos += @sizeOf(u32);
    const payload_len_raw = std.mem.readInt(u64, bytes[pos..][0..@sizeOf(u64)], .little);
    pos += @sizeOf(u64);
    const manifest_len = std.math.mul(usize, token_count, @sizeOf(SharedRefToken)) catch return null;
    if (manifest_len > bytes.len - pos) return null;
    const tokens = bytes[pos .. pos + manifest_len];
    for (0..token_count) |i| {
        const start = i * @sizeOf(SharedRefToken);
        _ = releaseSharedRefToken(tokens[start .. start + @sizeOf(SharedRefToken)][0..@sizeOf(SharedRefToken)].*);
    }
    const payload_len = std.math.cast(usize, payload_len_raw) orelse return null;
    const payload_start = pos + manifest_len;
    if (payload_len > bytes.len - payload_start) return null;
    return std.math.add(usize, payload_start, payload_len) catch null;
}

const SkipState = struct {
    frame: Frame,
    next_shared: u32 = 0,
    next_object: u32 = 0,

    fn validateToken(state: *SkipState, index: u32) Reader.Error!void {
        if (index != state.next_shared) return error.Malformed;
        const token_index = std.math.cast(usize, index) orelse return error.Malformed;
        if (token_index >= state.frame.tokenCount()) return error.Malformed;
        if (!sharedRefTokenExists(state.frame.token(token_index))) return error.Malformed;
        state.next_shared = std.math.add(u32, state.next_shared, 1) catch return error.Malformed;
    }

    fn addObject(state: *SkipState) Reader.Error!void {
        state.next_object = std.math.add(u32, state.next_object, 1) catch return error.Malformed;
    }
};

fn wireChildDepth(depth: u16) Reader.Error!u16 {
    if (depth >= max_nesting_depth) return error.Malformed;
    return depth + 1;
}

fn wireUsize(raw: u64) Reader.Error!usize {
    return std.math.cast(usize, raw) orelse return error.Malformed;
}

fn tagCreatesObject(tag: Tag) bool {
    return switch (tag) {
        .object,
        .array,
        .date,
        .regexp,
        .map,
        .set,
        .error_obj,
        .wrapper,
        .array_buffer,
        .shared_array_buffer,
        .typed_array,
        .data_view,
        .blob,
        .file,
        => true,
        else => false,
    };
}

fn skipSerialized(r: *Reader, state: *SkipState, depth: u16) Reader.Error!void {
    const tag = try r.tag();
    if (tagCreatesObject(tag)) try state.addObject();
    switch (tag) {
        .undef, .null_v => {},
        .bool_v => _ = try r.flag(),
        .number, .date => _ = try r.num(),
        .string => _ = try r.str(),
        .bigint_text => {
            if (!isValidCanonicalBigIntText(try r.str())) return error.Malformed;
        },
        .bigint => _ = try r.int(i128),
        .ref => {
            const id = try r.int(u32);
            if (id >= state.next_object) return error.Malformed;
        },
        .shared_array_buffer => {
            try state.validateToken(try r.int(u32));
            _ = try r.int(u64); // fixed view length, or sentinel
            _ = try r.int(u64); // growable maximum, or sentinel
        },
        .array_buffer => {
            const max_raw = try r.int(u64);
            const is_immutable = try r.flag();
            const bytes = try r.str();
            if (is_immutable and max_raw != std.math.maxInt(u64)) return error.Malformed;
            if (max_raw != std.math.maxInt(u64)) {
                const max = try wireUsize(max_raw);
                if (max < bytes.len) return error.Malformed;
            }
        },
        .typed_array => {
            const kind = try r.byte();
            if (kind > @backingInt(value.TAKind.u64)) return error.Malformed;
            try skipSerialized(r, state, try wireChildDepth(depth));
            _ = try wireUsize(try r.int(u64));
            const len = try wireUsize(try r.int(u64));
            const track = try r.flag();
            if (track and len != 0) return error.Malformed;
        },
        .data_view => {
            try skipSerialized(r, state, try wireChildDepth(depth));
            _ = try wireUsize(try r.int(u64));
            const len = try wireUsize(try r.int(u64));
            const track = try r.flag();
            if (track and len != 0) return error.Malformed;
        },
        .regexp => {
            _ = try r.str();
            _ = try r.str();
        },
        .blob, .file => {
            _ = try r.str(); // bytes
            _ = try r.str(); // type
            if (tag == .file) {
                _ = try r.str(); // name
                _ = try r.num(); // lastModified
            }
        },
        .map => {
            const n = try r.int(u32);
            try r.ensureCountFits(n, 2);
            if (n == 0) return;
            const child_depth = try wireChildDepth(depth);
            var i: u32 = 0;
            while (i < n) : (i += 1) {
                try skipSerialized(r, state, child_depth);
                try skipSerialized(r, state, child_depth);
            }
        },
        .set => {
            const n = try r.int(u32);
            try r.ensureCountFits(n, 1);
            if (n == 0) return;
            const child_depth = try wireChildDepth(depth);
            var i: u32 = 0;
            while (i < n) : (i += 1) try skipSerialized(r, state, child_depth);
        },
        .error_obj => {
            _ = try r.str();
            if (try r.flag()) _ = try r.str();
            _ = try r.flag(); // is_dom_exception
            if (try r.flag()) try skipSerialized(r, state, try wireChildDepth(depth)); // errors
            if (try r.flag()) try skipSerialized(r, state, try wireChildDepth(depth)); // SuppressedError.error
            if (try r.flag()) try skipSerialized(r, state, try wireChildDepth(depth)); // SuppressedError.suppressed
            // A present `cause` is a full serialized value (matches serialize/deser).
            if (try r.flag()) try skipSerialized(r, state, try wireChildDepth(depth));
        },
        .wrapper => {
            _ = try wireChildDepth(depth);
            const inner_tag = try r.tag();
            switch (inner_tag) {
                .bool_v => _ = try r.flag(),
                .number => _ = try r.num(),
                .string => _ = try r.str(),
                .bigint_text => {
                    if (!isValidCanonicalBigIntText(try r.str())) return error.Malformed;
                },
                .bigint => _ = try r.int(i128),
                else => return error.Malformed,
            }
        },
        .array => {
            const logical_len = try wireUsize(try r.int(u64));
            const n = try r.int(u32);
            const element_count = std.math.cast(usize, n) orelse return error.Malformed;
            if (r.bytes.len - r.pos < @sizeOf(u32)) return error.Malformed;
            if (element_count > r.bytes.len - r.pos - @sizeOf(u32)) return error.Malformed;
            if (element_count > logical_len) return error.Malformed;
            var i: u32 = 0;
            while (i < n) : (i += 1) {
                if (!try r.flag())
                    try skipSerialized(r, state, try wireChildDepth(depth));
            }
            try skipNamed(r, state, depth);
        },
        .object => try skipNamed(r, state, depth),
    }
}

fn isValidCanonicalBigIntText(text: []const u8) bool {
    if (text.len == 0) return false;
    var digits = text;
    if (digits[0] == '-') {
        digits = digits[1..];
        if (digits.len == 0 or digits[0] == '0') return false;
    } else if (digits.len > 1 and digits[0] == '0') {
        return false;
    }
    for (digits) |c| {
        if (c < '0' or c > '9') return false;
    }
    return true;
}

fn skipNamed(r: *Reader, state: *SkipState, depth: u16) Reader.Error!void {
    const n = try r.int(u32);
    try r.ensureCountFits(n, @sizeOf(u32) + @sizeOf(u8));
    if (n == 0) return;
    const child_depth = try wireChildDepth(depth);
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        _ = try r.str();
        try skipSerialized(r, state, child_depth);
    }
}

// ---- deserialize ---------------------------------------------------------------

const Deserializer = struct {
    self: *Interpreter,
    scratch: std.mem.Allocator,
    r: Reader,
    /// Objects in creation order — mirrors the serializer's id numbering.
    objs: std.ArrayListUnmanaged(RootedValue) = .empty,
    frame: Frame,
    next_shared: u32 = 0,

    fn rememberObject(d: *Deserializer, object: *value.Object) HostError!RootedValue {
        const root = try RootedValue.init(d.self, Value.obj(object));
        try d.objs.append(d.scratch, root);
        return root;
    }

    fn fail(d: *Deserializer) HostError {
        return d.self.throwError("TypeError", "structured clone: malformed payload");
    }

    fn childDepth(d: *Deserializer, depth: u16) HostError!u16 {
        if (depth >= max_nesting_depth) return d.fail();
        return depth + 1;
    }

    fn readUsize(d: *Deserializer) HostError!usize {
        const raw = d.r.int(u64) catch return d.fail();
        return std.math.cast(usize, raw) orelse return d.fail();
    }

    fn readFlag(d: *Deserializer) HostError!bool {
        return d.r.flag() catch return d.fail();
    }

    fn protoFor(d: *Deserializer, name: []const u8) ?*value.Object {
        // Resolve standard built-in prototypes from immutable realm intrinsics
        // so user mutations to `globalThis` cannot hijack structured cloning (#258).
        return d.self.realmIntrinsicProto(name);
    }

    fn deser(d: *Deserializer, depth: u16) HostError!Value {
        const a = d.self.arena;
        const t = d.r.tag() catch return d.fail();
        switch (t) {
            .undef => return Value.undef(),
            .null_v => return Value.nul(),
            .bool_v => return Value.boolVal(try d.readFlag()),
            .number => return Value.num(d.r.num() catch return d.fail()),
            .string => return try Value.strAlloc(a, d.r.str() catch return d.fail()),
            .bigint => return d.self.makeBigInt(d.r.int(i128) catch return d.fail()),
            .bigint_text => {
                const text = d.r.str() catch return d.fail();
                if (!isValidCanonicalBigIntText(text)) return d.fail();
                return d.self.makeBigIntText(try a.dupe(u8, text));
            },
            .ref => {
                const id = d.r.int(u32) catch return d.fail();
                const object_index = std.math.cast(usize, id) orelse return d.fail();
                if (object_index >= d.objs.items.len) return d.fail();
                return d.objs.items[object_index].get(d.self);
            },
            .object => {
                const o = try d.rememberObject((try d.self.newObject()).asObj());
                try d.deserNamedProps(o, depth);
                return o.get(d.self);
            },
            .array => {
                const arr = try d.rememberObject((try d.self.newArray()).asObj());
                const len = try d.readUsize();
                if (len > 4294967295) return d.fail();
                const n = std.math.cast(usize, d.r.int(u32) catch return d.fail()) orelse return d.fail();
                var elem_frame: interpreter.OperandFrame(1) = .{};
                elem_frame.enter(d.self);
                defer elem_frame.leave(d.self);
                var i: usize = 0;
                while (i < n) : (i += 1) {
                    const hole = try d.readFlag();
                    if (hole) {
                        try arr.object(d.self).appendElement(a, Value.undef());
                        try arr.object(d.self).markHole(a, i);
                    } else {
                        elem_frame.slot(0).* = try d.deser(try d.childDepth(depth));
                        try arr.object(d.self).appendElement(a, elem_frame.slot(0).*);
                        elem_frame.slot(0).* = Value.undef();
                    }
                }
                try arr.object(d.self).extendArrayLengthFloor(a, len);
                try d.deserNamedProps(arr, depth);
                return arr.get(d.self);
            },
            .date => {
                const o = try d.rememberObject((try d.self.newObject()).asObj());
                o.object(d.self).behavior.is_date = true;
                try o.object(d.self).initDateMs(a, d.r.num() catch return d.fail());
                if (d.protoFor("Date")) |p| o.object(d.self).proto = p;
                return o.get(d.self);
            },
            .regexp => {
                const src = d.r.str() catch return d.fail();
                const flags = d.r.str() catch return d.fail();
                // Rebuild via the realm's intrinsic %RegExp% factory so user
                // mutations to `globalThis.RegExp` cannot hijack cloning.
                const re = try d.self.makeRegex(src, flags);
                if (!re.isObject()) return d.fail();
                const root = try d.rememberObject(re.asObj());
                return root.get(d.self);
            },
            .blob, .file => {
                const bytes = d.r.str() catch return d.fail();
                const blob_type = d.r.str() catch return d.fail();
                var name: []const u8 = "";
                var last_mod: f64 = 0;
                if (t == .file) {
                    name = d.r.str() catch return d.fail();
                    last_mod = d.r.num() catch return d.fail();
                }
                const blob = try d.self.makeClonedBlob(t == .file, bytes, blob_type, name, last_mod);
                if (!blob.isObject()) return d.fail();
                const root = try d.rememberObject(blob.asObj());
                return root.get(d.self);
            },
            .map => {
                const o = try d.rememberObject((try d.self.newObject()).asObj());
                o.object(d.self).is_map = true;
                if (d.protoFor("Map")) |p| o.object(d.self).proto = p;
                try d.self.prepareStrongCollection(o.object(d.self));
                const n = d.r.int(u32) catch return d.fail();
                const child_depth = if (n == 0) 0 else try d.childDepth(depth);
                var kv_frame: interpreter.OperandFrame(2) = .{};
                kv_frame.enter(d.self);
                defer kv_frame.leave(d.self);
                var i: u32 = 0;
                while (i < n) : (i += 1) {
                    kv_frame.slot(0).* = try d.deser(child_depth);
                    kv_frame.slot(1).* = try d.deser(child_depth);
                    try d.self.nativeMapSet(o.object(d.self), kv_frame.slot(0).*, kv_frame.slot(1).*);
                    kv_frame.slot(0).* = Value.undef();
                    kv_frame.slot(1).* = Value.undef();
                }
                return o.get(d.self);
            },
            .set => {
                const o = try d.rememberObject((try d.self.newObject()).asObj());
                o.object(d.self).is_set = true;
                if (d.protoFor("Set")) |p| o.object(d.self).proto = p;
                try d.self.prepareStrongCollection(o.object(d.self));
                const n = d.r.int(u32) catch return d.fail();
                const child_depth = if (n == 0) 0 else try d.childDepth(depth);
                var entry_frame: interpreter.OperandFrame(1) = .{};
                entry_frame.enter(d.self);
                defer entry_frame.leave(d.self);
                var i: u32 = 0;
                while (i < n) : (i += 1) {
                    entry_frame.slot(0).* = try d.deser(child_depth);
                    try d.self.nativeSetAdd(o.object(d.self), entry_frame.slot(0).*);
                    entry_frame.slot(0).* = Value.undef();
                }
                return o.get(d.self);
            },
            .error_obj => {
                const name = try a.dupe(u8, d.r.str() catch return d.fail());
                const has_message = try d.readFlag();
                const msg_bytes = if (has_message) d.r.str() catch return d.fail() else "";
                const is_dom_exception = try d.readFlag();
                const o = if (is_dom_exception) blk: {
                    const dom_val = try d.self.makeDOMException(name, msg_bytes);
                    break :blk try d.rememberObject(dom_val.asObj());
                } else blk: {
                    const obj = try d.rememberObject((try d.self.newObject()).asObj());
                    obj.object(d.self).behavior.is_error = true;
                    try obj.object(d.self).setErrorName(a, name);
                    const is_builtin_err = interpreter.ErrorIntrinsics.index(name) != null;
                    const prototype = if (is_builtin_err)
                        d.protoFor(name) orelse d.protoFor("Error")
                    else
                        d.protoFor("Error");
                    obj.object(d.self).proto = prototype;
                    if (!is_builtin_err and name.len > 0 and !std.mem.eql(u8, name, "Error")) {
                        const name_val = try RootedValue.init(d.self, try Value.strAlloc(a, name));
                        try obj.object(d.self).setOwn(a, d.self.root_shape, "name", name_val.get(d.self));
                        try obj.object(d.self).setAttr(a, "name", .{ .writable = true, .enumerable = false, .configurable = true });
                    }
                    if (has_message) {
                        const msg = try RootedValue.init(d.self, try Value.strAlloc(a, msg_bytes));
                        try obj.object(d.self).setOwn(a, d.self.root_shape, "message", msg.get(d.self));
                        try obj.object(d.self).setAttr(a, "message", .{ .writable = true, .enumerable = false, .configurable = true });
                    }
                    break :blk obj;
                };
                if (try d.readFlag()) {
                    const errors_v = try RootedValue.init(d.self, try d.deser(try d.childDepth(depth)));
                    try o.object(d.self).setOwn(a, d.self.root_shape, "errors", errors_v.get(d.self));
                    try o.object(d.self).setAttr(a, "errors", .{ .writable = true, .enumerable = false, .configurable = true });
                }
                if (try d.readFlag()) {
                    const err_v = try RootedValue.init(d.self, try d.deser(try d.childDepth(depth)));
                    try o.object(d.self).setOwn(a, d.self.root_shape, "error", err_v.get(d.self));
                    try o.object(d.self).setAttr(a, "error", .{ .writable = true, .enumerable = false, .configurable = true });
                }
                if (try d.readFlag()) {
                    const sup_v = try RootedValue.init(d.self, try d.deser(try d.childDepth(depth)));
                    try o.object(d.self).setOwn(a, d.self.root_shape, "suppressed", sup_v.get(d.self));
                    try o.object(d.self).setAttr(a, "suppressed", .{ .writable = true, .enumerable = false, .configurable = true });
                }
                if (try d.readFlag()) {
                    const cause = try RootedValue.init(d.self, try d.deser(try d.childDepth(depth)));
                    try o.object(d.self).setOwn(a, d.self.root_shape, "cause", cause.get(d.self));
                    try o.object(d.self).setAttr(a, "cause", .{ .writable = true, .enumerable = false, .configurable = true });
                }
                return o.get(d.self);
            },
            .wrapper => {
                // Allocate and remember the wrapper BEFORE deserializing its
                // inner primitive so object-ID numbering matches `Serializer`.
                const o = try d.rememberObject((try d.self.newObject()).asObj());
                var p_frame: interpreter.OperandFrame(1) = .{};
                p_frame.enter(d.self);
                defer p_frame.leave(d.self);
                p_frame.slot(0).* = try d.deser(try d.childDepth(depth));
                const ctor_name: []const u8 = switch (p_frame.slot(0).*.kind()) {
                    .number => "Number",
                    .string => "String",
                    .boolean => "Boolean",
                    .object => if (p_frame.slot(0).*.asObj().is_bigint) "BigInt" else return d.fail(),
                    else => return d.fail(),
                };
                try o.object(d.self).setBoxedPrimitive(a, p_frame.slot(0).*);
                if (d.protoFor(ctor_name)) |pr| o.object(d.self).proto = pr;
                return o.get(d.self);
            },
            .array_buffer => {
                const max_raw = d.r.int(u64) catch return d.fail();
                const is_immutable = try d.readFlag();
                const bytes = d.r.str() catch return d.fail();
                if (is_immutable and max_raw != std.math.maxInt(u64)) return d.fail();
                const o = try d.rememberObject(try d.self.makeArrayBuffer(bytes.len));
                @memcpy(o.object(d.self).arrayBuffer().?.bytes()[0..bytes.len], bytes);
                if (max_raw != std.math.maxInt(u64))
                    o.object(d.self).arrayBuffer().?.max_byte_length = std.math.cast(usize, max_raw) orelse return d.fail();
                if (is_immutable)
                    o.object(d.self).arrayBuffer().?.immutable = true;
                return o.get(d.self);
            },
            .shared_array_buffer => {
                const index = d.r.int(u32) catch return d.fail();
                const fixed_raw = d.r.int(u64) catch return d.fail();
                const max_raw = d.r.int(u64) catch return d.fail();
                const token_index = std.math.cast(usize, index) orelse return d.fail();
                if (index != d.next_shared or token_index >= d.frame.tokenCount()) return d.fail();
                d.next_shared = std.math.add(u32, d.next_shared, 1) catch return d.fail();
                const token = d.frame.token(token_index);
                const storage = consumeSharedRefToken(token) orelse return d.fail();
                // The consumed reference transfers to the wrapper. The wrapper
                // constructor owns failure cleanup as part of that contract.
                const o = try d.rememberObject(try interpreter.makeSharedArrayBufferWrapper(d.self, storage));
                const ab = o.object(d.self).arrayBuffer().?;
                if (fixed_raw != std.math.maxInt(u64)) {
                    const fixed = std.math.cast(usize, fixed_raw) orelse return d.fail();
                    if (fixed > storage.len() or max_raw != std.math.maxInt(u64)) return d.fail();
                    ab.shared_fixed_byte_length = fixed;
                }
                if (max_raw == std.math.maxInt(u64)) {
                    ab.max_byte_length = null;
                } else {
                    const max = std.math.cast(usize, max_raw) orelse return d.fail();
                    if (max != storage.capacity or !storage.growable) return d.fail();
                    ab.max_byte_length = max;
                }
                return o.get(d.self);
            },
            .typed_array => {
                const kind_b = d.r.byte() catch return d.fail();
                if (kind_b > @backingInt(value.TAKind.u64)) return d.fail();
                const kind: value.TAKind = @fromBackingInt(@intCast(kind_b));
                const o = try d.rememberObject((try d.self.newObject()).asObj());
                const buf = try RootedValue.init(d.self, try d.deser(try d.childDepth(depth)));
                if (!buf.get(d.self).isObject() or buf.object(d.self).arrayBuffer() == null) return d.fail();
                const byte_offset = try d.readUsize();
                const length = try d.readUsize();
                const track_length = try d.readFlag();
                const element_size = kind.byteSize();
                const ab = buf.object(d.self).arrayBuffer().?;
                ab.lockBuffer();
                const buffer_len = ab.bytes().len;
                const resizable = ab.max_byte_length != null;
                ab.unlockBuffer();
                if (byte_offset % element_size != 0 or byte_offset > buffer_len) return d.fail();
                if (track_length) {
                    if (!resizable or length != 0) return d.fail();
                } else {
                    const byte_length = std.math.mul(usize, length, element_size) catch return d.fail();
                    if (byte_length > buffer_len - byte_offset) return d.fail();
                }
                const ta_alloc = try o.object(d.self).typedArrayAllocator(a);
                const ta = try ta_alloc.create(value.TypedArrayData);
                errdefer ta_alloc.destroy(ta);
                ta.* = .{
                    .buffer = buf.object(d.self),
                    .byte_offset = byte_offset,
                    .length = length,
                    .kind = kind,
                    .track_length = track_length,
                };
                try o.object(d.self).setTypedArray(a, ta);
                if (d.protoFor(kind.ctorName())) |p| o.object(d.self).proto = p;
                return o.get(d.self);
            },
            .data_view => {
                const o = try d.rememberObject((try d.self.newObject()).asObj());
                const buf = try RootedValue.init(d.self, try d.deser(try d.childDepth(depth)));
                if (!buf.get(d.self).isObject() or buf.object(d.self).arrayBuffer() == null) return d.fail();
                const byte_offset = try d.readUsize();
                const byte_length = try d.readUsize();
                const track_length = try d.readFlag();
                const ab = buf.object(d.self).arrayBuffer().?;
                ab.lockBuffer();
                const buffer_len = ab.bytes().len;
                const resizable = ab.max_byte_length != null;
                ab.unlockBuffer();
                if (byte_offset > buffer_len) return d.fail();
                if (track_length) {
                    if (!resizable or byte_length != 0) return d.fail();
                } else if (byte_length > buffer_len - byte_offset) return d.fail();
                const dv_alloc = try o.object(d.self).dataViewAllocator(a);
                const dv = try dv_alloc.create(value.DataViewData);
                errdefer dv_alloc.destroy(dv);
                dv.* = .{
                    .buffer = buf.object(d.self),
                    .byte_offset = byte_offset,
                    .byte_length = byte_length,
                    .track_length = track_length,
                };
                try o.object(d.self).setDataView(a, dv);
                if (d.protoFor("DataView")) |p| o.object(d.self).proto = p;
                return o.get(d.self);
            },
        }
    }

    fn deserNamedProps(d: *Deserializer, o: RootedValue, depth: u16) HostError!void {
        const n = d.r.int(u32) catch return d.fail();
        if (n == 0) return;
        const child_depth = try d.childDepth(depth);
        const a = d.self.arena;
        var val_frame: interpreter.OperandFrame(1) = .{};
        val_frame.enter(d.self);
        defer val_frame.leave(d.self);
        var i: u32 = 0;
        while (i < n) : (i += 1) {
            // Shape transitions copy new names into their owned key storage;
            // existing transitions retain their original owned name.
            const k = d.r.str() catch return d.fail();
            val_frame.slot(0).* = try d.deser(child_depth);
            const target = o.object(d.self);
            const v = val_frame.slot(0).*;
            // HTML StructuredDeserialize uses CreateDataProperty (never [[Set]]),
            // preventing `__proto__` prototype pollution and inherited setter
            // execution (#283).
            if (target.is_array) {
                if (value.canonicalIndex(k)) |idx_u32| {
                    const idx: usize = idx_u32;
                    const dense_cap: usize = 1 << 24;
                    if (idx < target.elementsLen()) {
                        _ = target.setDenseElement(idx, v);
                        target.clearHole(idx);
                    } else if (idx < dense_cap and idx <= target.elementsLen() + 1024) {
                        _ = try target.growDenseElement(a, idx, v);
                    } else {
                        try target.setOwn(a, d.self.root_shape, k, v);
                        try target.setAttr(a, k, .{ .writable = true, .enumerable = true, .configurable = true });
                        try target.extendArrayLengthFloor(a, idx + 1);
                    }
                    val_frame.slot(0).* = Value.undef();
                    continue;
                }
            }
            try target.setOwn(a, d.self.root_shape, k, v);
            try target.setAttr(a, k, .{ .writable = true, .enumerable = true, .configurable = true });
            val_frame.slot(0).* = Value.undef();
        }
    }
};

/// Deserialize a stream produced by `serialize` into `self`'s realm. The
/// stream's single-use SAB tokens transfer their retained references to the
/// wrappers they create. A successful root must consume the entire stream;
/// valid trailing token payloads are released before malformed input fails.
pub fn deserialize(self: *Interpreter, bytes: []const u8) HostError!Value {
    const gc_saved = gc_mod.setActiveMachineContext(self);
    defer gc_mod.restoreActiveContext(gc_saved);
    const frame = readFrame(bytes) catch {
        releaseSerialized(bytes);
        return self.throwError("TypeError", "structured clone: malformed payload");
    };
    if (frame.frame_len != bytes.len) {
        releaseSerialized(bytes);
        return self.throwError("TypeError", "structured clone: malformed payload");
    }
    var verify = Reader{ .bytes = frame.payload };
    var skip = SkipState{ .frame = frame };
    skipSerialized(&verify, &skip, 0) catch {
        releaseSerialized(bytes);
        return self.throwError("TypeError", "structured clone: malformed payload");
    };
    const frame_token_count = std.math.cast(u32, frame.tokenCount()) orelse {
        releaseSerialized(bytes);
        return self.throwError("TypeError", "structured clone: malformed payload");
    };
    if (verify.pos != frame.payload.len or skip.next_shared != frame_token_count) {
        releaseSerialized(bytes);
        return self.throwError("TypeError", "structured clone: malformed payload");
    }
    const scratch = self.scratch_allocator orelse gc_mod.temporaryAllocator(self.arena);
    const root_mark = self.gc_temp_roots.items.len;
    defer self.restoreTempRoots(root_mark);
    var d = Deserializer{ .self = self, .scratch = scratch, .r = .{ .bytes = frame.payload }, .frame = frame };
    defer d.objs.deinit(scratch);
    return d.deser(0) catch |err| {
        // Tokens already consumed by wrappers are absent from the registry;
        // manifest cleanup is idempotent and releases every later token.
        releaseSerialized(bytes);
        return err;
    };
}

test "structured clone SAB tokens are single-use and reject forgery" {
    const baseline = sharedRefTokenCount();
    const storage = try shared_buffer.SharedBufferStorage.create(8, null);
    defer storage.release();

    const token = try registerSharedRefToken(storage);
    try std.testing.expectEqual(baseline + 1, sharedRefTokenCount());
    const consumed = consumeSharedRefToken(token) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(storage, consumed);
    try std.testing.expect(consumeSharedRefToken(token) == null);
    consumed.release();
    try std.testing.expectEqual(baseline, sharedRefTokenCount());

    var forged = token;
    forged[0] ^= 0xff;
    try std.testing.expect(consumeSharedRefToken(forged) == null);

    const released = try registerSharedRefToken(storage);
    try std.testing.expect(releaseSharedRefToken(released));
    try std.testing.expect(!releaseSharedRefToken(released));
    try std.testing.expectEqual(baseline, sharedRefTokenCount());
}

test "structured clone flat Latin-1 writer is allocation-exact and atomic" {
    const flat = "caf\xE9\xFF";
    const expected = [_]u8{ 7, 0, 0, 0 } ++ "caf\xC3\xA9\xC3\xBF".*;
    var measured: std.testing.FailingAllocator = .init(std.testing.allocator, .{});
    var writer = Writer{ .gpa = measured.allocator() };
    defer writer.out.deinit(writer.gpa);
    try writer.flatLatin1Str(flat);
    try std.testing.expectEqual(@as(usize, 1), measured.allocations);
    try std.testing.expectEqualSlices(u8, &expected, writer.out.items);

    var unavailable: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = 0 });
    var failed_writer = Writer{ .gpa = unavailable.allocator() };
    defer failed_writer.out.deinit(failed_writer.gpa);
    try std.testing.expectError(error.OutOfMemory, failed_writer.flatLatin1Str(flat));
    try std.testing.expectEqual(@as(usize, 0), failed_writer.out.items.len);

    var limited_writer = Writer{ .gpa = std.testing.allocator, .limit = expected.len - 1 };
    defer limited_writer.out.deinit(limited_writer.gpa);
    try std.testing.expectError(error.OutOfMemory, limited_writer.flatLatin1Str(flat));
    try std.testing.expect(limited_writer.limit_exceeded);
    try std.testing.expectEqual(@as(usize, 0), limited_writer.out.items.len);
}

test "structured clone memo publishes atomically and disperses default collisions" {
    var machine = Interpreter{
        .arena = std.testing.allocator,
        .env = undefined,
        .root_shape = undefined,
        .secure_hash_prng_seeded = true,
        .secure_hash_prng = std.Random.DefaultPrng.init(0x5343_4c4f_4e45_4944),
    };

    var no_memory: [0]u8 = .{};
    var failing = std.heap.FixedBufferAllocator.init(&no_memory);
    var failed = Serializer{ .self = &machine, .w = .{ .gpa = failing.allocator() } };
    defer failed.memo.deinit(std.testing.allocator);
    const first = value.RuntimeObjectIdentity{ .storage = .managed, .value = 1 };
    try std.testing.expectError(error.OutOfMemory, failed.rememberObject(first));
    try std.testing.expectEqual(@as(usize, 0), failed.memo.count());
    try std.testing.expect(failed.memo_context == null);
    try std.testing.expectEqual(@as(u32, 0), failed.next_id);

    failed.w.gpa = std.testing.allocator;
    try failed.rememberObject(first);
    try std.testing.expect(failed.memo_context != null);
    try std.testing.expectEqual(@as(u32, 1), failed.next_id);
    try std.testing.expectEqual(@as(?u32, 0), failed.memoizedId(first));

    const target_mask: u64 = 1023;
    const collision_count = 32;
    var identities: [collision_count]value.RuntimeObjectIdentity = undefined;
    const legacy_context = std.hash_map.AutoContext(*value.Object){};
    var found: usize = 0;
    var candidate_address: usize = @alignOf(value.Object);
    while (found != identities.len) : (candidate_address += @alignOf(value.Object)) {
        const pointer: *value.Object = @ptrFromInt(candidate_address);
        if (legacy_context.hash(pointer) & target_mask != 0) continue;
        identities[found] = .{ .storage = .address, .value = @intCast(candidate_address) };
        found += 1;
    }

    const context = value.RuntimeObjectIdentityHashContext{ .seed = 0x5343_4c4f_4e45_4d45 };
    var memo = Serializer{
        .self = &machine,
        .w = .{ .gpa = std.testing.allocator },
        .memo_context = context,
    };
    defer memo.memo.deinit(std.testing.allocator);
    var occupied: [target_mask + 1]bool = @splat(false);
    var occupied_count: usize = 0;
    for (identities, 0..) |identity, id| {
        const legacy_pointer: *value.Object = @ptrFromInt(@as(usize, @intCast(identity.value)));
        try std.testing.expectEqual(@as(u64, 0), legacy_context.hash(legacy_pointer) & target_mask);
        const bucket = context.hash(identity) & target_mask;
        if (!occupied[bucket]) {
            occupied[bucket] = true;
            occupied_count += 1;
        }
        try memo.rememberObject(identity);
        try std.testing.expectEqual(@as(?u32, @intCast(id)), memo.memoizedId(identity));
    }
    try std.testing.expect(occupied_count >= 24);

    const separately_tagged = value.RuntimeObjectIdentity{ .storage = .managed, .value = identities[0].value };
    try std.testing.expect(memo.memoizedId(separately_tagged) == null);
    try memo.rememberObject(separately_tagged);
    try std.testing.expectEqual(@as(?u32, collision_count), memo.memoizedId(separately_tagged));
}

test "structured clone SAB token consumption is atomic" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const baseline = sharedRefTokenCount();
    const storage = try shared_buffer.SharedBufferStorage.create(8, null);
    defer storage.release();
    const token = try registerSharedRefToken(storage);

    var wins = std.atomic.Value(usize).init(0);
    const Consumer = struct {
        fn run(t: SharedRefToken, won: *std.atomic.Value(usize)) void {
            if (consumeSharedRefToken(t)) |held| {
                _ = won.fetchAdd(1, .monotonic);
                held.release();
            }
        }
    };
    var threads: [8]std.Thread = undefined;
    for (&threads) |*thread| thread.* = try std.Thread.spawn(.{}, Consumer.run, .{ token, &wins });
    for (&threads) |*thread| thread.join();

    try std.testing.expectEqual(@as(usize, 1), wins.load(.monotonic));
    try std.testing.expectEqual(baseline, sharedRefTokenCount());
}

test "structured clone consumed SAB token releases on wrapper allocation failure" {
    const baseline = sharedRefTokenCount();
    const storage = try shared_buffer.SharedBufferStorage.create(8, null);
    defer storage.release();
    try std.testing.expectEqual(@as(usize, 1), storage.retainCount());

    const token = try registerSharedRefToken(storage);
    try std.testing.expectEqual(@as(usize, 2), storage.retainCount());
    const held = consumeSharedRefToken(token) orelse return error.TestUnexpectedResult;

    var no_memory: [0]u8 = .{};
    var failing = std.heap.FixedBufferAllocator.init(&no_memory);
    var machine: Interpreter = undefined;
    machine.arena = failing.allocator();
    machine.gc = null;
    machine.sab_retains = null;
    try std.testing.expectError(error.OutOfMemory, interpreter.makeSharedArrayBufferWrapper(&machine, held));
    try std.testing.expectEqual(@as(usize, 1), storage.retainCount());
    try std.testing.expectEqual(baseline, sharedRefTokenCount());
}

test "structured clone SAB release rejects replay and cleans valid trailing token" {
    const baseline = sharedRefTokenCount();
    const storage = try shared_buffer.SharedBufferStorage.create(8, null);
    defer storage.release();
    const token = try registerSharedRefToken(storage);

    const undef_frame = try encodeFrame(std.testing.allocator, &.{}, &.{@backingInt(Tag.undef)});
    defer std.testing.allocator.free(undef_frame);
    var sab_payload: [shared_array_buffer_wire_len]u8 = undefined;
    sab_payload[0] = @backingInt(Tag.shared_array_buffer);
    std.mem.writeInt(u32, sab_payload[1..][0..@sizeOf(u32)], 0, .little);
    @memset(sab_payload[1 + @sizeOf(u32) ..], 0xff);
    const sab_frame = try encodeFrame(std.testing.allocator, &.{token}, &sab_payload);
    defer std.testing.allocator.free(sab_frame);

    const root = try readFrame(undef_frame);
    try std.testing.expectEqual(@as(usize, 1), root.payload.len);
    releaseSerialized(sab_frame);
    try std.testing.expectEqual(baseline, sharedRefTokenCount());
    releaseSerialized(sab_frame);
    try std.testing.expectEqual(baseline, sharedRefTokenCount());

    const already_consumed = try registerSharedRefToken(storage);
    const still_live = try registerSharedRefToken(storage);
    const held = consumeSharedRefToken(already_consumed) orelse return error.TestUnexpectedResult;
    held.release();
    var pair_payload: [2 * shared_array_buffer_wire_len]u8 = undefined;
    pair_payload[0] = @backingInt(Tag.shared_array_buffer);
    std.mem.writeInt(u32, pair_payload[1..][0..@sizeOf(u32)], 0, .little);
    @memset(pair_payload[1 + @sizeOf(u32) .. shared_array_buffer_wire_len], 0xff);
    const second_tag = shared_array_buffer_wire_len;
    pair_payload[second_tag] = @backingInt(Tag.shared_array_buffer);
    std.mem.writeInt(u32, pair_payload[second_tag + 1 ..][0..@sizeOf(u32)], 1, .little);
    @memset(pair_payload[second_tag + 1 + @sizeOf(u32) ..], 0xff);
    const pair = try encodeFrame(std.testing.allocator, &.{ already_consumed, still_live }, &pair_payload);
    defer std.testing.allocator.free(pair);
    releaseSerialized(pair);
    try std.testing.expectEqual(baseline, sharedRefTokenCount());

    const truncated_token = try registerSharedRefToken(storage);
    const truncated = try encodeFrame(std.testing.allocator, &.{truncated_token}, &.{
        @backingInt(Tag.shared_array_buffer), 0, 0, 0, 0,
    });
    defer std.testing.allocator.free(truncated);
    releaseSerialized(truncated[0 .. truncated.len - 1]);
    try std.testing.expectEqual(baseline, sharedRefTokenCount());
}

test "structured clone wire depth is bounded and rejected manifests clean up" {
    // Each error_obj cause layer is 11 wire bytes: tag + empty name (u32=0) +
    // has_message=0 + is_dom_exception=0 + has_errors=0 + has_suppressed_error=0 +
    // has_suppressed_suppressed=0 + has_cause=1.
    const err_layer = [_]u8{ @backingInt(Tag.error_obj), 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };
    const allowed_layers: usize = max_nesting_depth;
    const allowed_payload = try std.testing.allocator.alloc(u8, allowed_layers * err_layer.len + 1);
    defer std.testing.allocator.free(allowed_payload);
    for (0..allowed_layers) |i| @memcpy(allowed_payload[i * err_layer.len ..][0..err_layer.len], &err_layer);
    allowed_payload[allowed_layers * err_layer.len] = @backingInt(Tag.undef);
    const allowed_frame_bytes = try encodeFrame(std.testing.allocator, &.{}, allowed_payload);
    defer std.testing.allocator.free(allowed_frame_bytes);
    const allowed_frame = try readFrame(allowed_frame_bytes);
    var allowed_reader = Reader{ .bytes = allowed_frame.payload };
    var allowed_state = SkipState{ .frame = allowed_frame };
    try skipSerialized(&allowed_reader, &allowed_state, 0);
    try std.testing.expectEqual(allowed_frame.payload.len, allowed_reader.pos);

    // Non-primitive wrapper payloads (such as nested wrappers) must be rejected.
    const nested_wrapper_bytes = try encodeFrame(std.testing.allocator, &.{}, &.{
        @backingInt(Tag.wrapper), @backingInt(Tag.wrapper), @backingInt(Tag.undef),
    });
    defer std.testing.allocator.free(nested_wrapper_bytes);
    const nested_wrapper_frame = try readFrame(nested_wrapper_bytes);
    var nested_wrapper_reader = Reader{ .bytes = nested_wrapper_frame.payload };
    var nested_wrapper_state = SkipState{ .frame = nested_wrapper_frame };
    try std.testing.expectError(error.Malformed, skipSerialized(&nested_wrapper_reader, &nested_wrapper_state, 0));

    const baseline = sharedRefTokenCount();
    const storage = try shared_buffer.SharedBufferStorage.create(8, null);
    defer storage.release();
    const token = try registerSharedRefToken(storage);
    const rejected_layers = allowed_layers + 1;
    const rejected_payload = try std.testing.allocator.alloc(u8, rejected_layers * err_layer.len + shared_array_buffer_wire_len);
    defer std.testing.allocator.free(rejected_payload);
    for (0..rejected_layers) |i| @memcpy(rejected_payload[i * err_layer.len ..][0..err_layer.len], &err_layer);
    const sab_off = rejected_layers * err_layer.len;
    rejected_payload[sab_off] = @backingInt(Tag.shared_array_buffer);
    std.mem.writeInt(u32, rejected_payload[sab_off + 1 ..][0..@sizeOf(u32)], 0, .little);
    @memset(rejected_payload[sab_off + 1 + @sizeOf(u32) ..], 0xff);
    const rejected_frame_bytes = try encodeFrame(std.testing.allocator, &.{token}, rejected_payload);
    defer std.testing.allocator.free(rejected_frame_bytes);
    const rejected_frame = try readFrame(rejected_frame_bytes);
    var rejected_reader = Reader{ .bytes = rejected_frame.payload };
    var rejected_state = SkipState{ .frame = rejected_frame };
    try std.testing.expectError(error.Malformed, skipSerialized(&rejected_reader, &rejected_state, 0));
    releaseSerialized(rejected_frame_bytes);
    try std.testing.expectEqual(baseline, sharedRefTokenCount());
}

test "structured clone wire rejects impossible counts and noncanonical fields" {
    const Check = struct {
        fn malformed(payload: []const u8) !void {
            const frame_bytes = try encodeFrame(std.testing.allocator, &.{}, payload);
            defer std.testing.allocator.free(frame_bytes);
            const frame = try readFrame(frame_bytes);
            var reader = Reader{ .bytes = frame.payload };
            var state = SkipState{ .frame = frame };
            try std.testing.expectError(error.Malformed, skipSerialized(&reader, &state, 0));
        }
    };

    var collection: [1 + @sizeOf(u32)]u8 = undefined;
    inline for (.{ Tag.map, Tag.set, Tag.object }) |tag| {
        collection[0] = @backingInt(tag);
        std.mem.writeInt(u32, collection[1..][0..@sizeOf(u32)], std.math.maxInt(u32), .little);
        try Check.malformed(&collection);
    }

    var string: [1 + @sizeOf(u32)]u8 = undefined;
    string[0] = @backingInt(Tag.string);
    std.mem.writeInt(u32, string[1..][0..@sizeOf(u32)], std.math.maxInt(u32), .little);
    try Check.malformed(&string);

    var array: [1 + @sizeOf(u64) + @sizeOf(u32)]u8 = undefined;
    array[0] = @backingInt(Tag.array);
    std.mem.writeInt(u64, array[1..][0..@sizeOf(u64)], std.math.maxInt(u64), .little);
    std.mem.writeInt(u32, array[1 + @sizeOf(u64) ..][0..@sizeOf(u32)], std.math.maxInt(u32), .little);
    try Check.malformed(&array);

    var short_array: [1 + @sizeOf(u64) + @sizeOf(u32) + 1]u8 = undefined;
    short_array[0] = @backingInt(Tag.array);
    std.mem.writeInt(u64, short_array[1..][0..@sizeOf(u64)], 0, .little);
    std.mem.writeInt(u32, short_array[1 + @sizeOf(u64) ..][0..@sizeOf(u32)], 1, .little);
    short_array[short_array.len - 1] = 1;
    try Check.malformed(&short_array);

    try Check.malformed(&.{ @backingInt(Tag.bool_v), 2 });
    try Check.malformed(&.{ @backingInt(Tag.error_obj), 0, 0, 0, 0, 2 });
    try Check.malformed(&.{ @backingInt(Tag.typed_array), std.math.maxInt(u8) });
    try Check.malformed(&.{ @backingInt(Tag.ref), 0, 0, 0, 0 });
}
