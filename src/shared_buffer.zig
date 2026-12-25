//! Process-wide backing storage for `SharedArrayBuffer`.
//!
//! A SharedArrayBuffer's bytes must outlive any single realm/agent and be
//! visible to all of them, so they cannot live in a `Context` arena (which is
//! single-thread-affine and freed wholesale on context destroy). Instead each
//! SAB owns a `SharedBufferStorage`: refcounted, allocated from a stable
//! process-wide allocator, with a slab that **never moves** — a growable SAB
//! reserves `maxByteLength` up front and grows in place by publishing a new
//! length, which is what makes concurrent length-tracking views sound without
//! locking every access (see https://github.com/zig-utils/zig-js/issues/1,
//! Phase 1).
//!
//! Thread-safety contract:
//! - `retain`/`release` are atomic; any thread may call them. Retain is checked
//!   and refuses to wrap the storage refcount.
//! - `len()` / `slice()` are lock-free (acquire load of the published length).
//! - `grow` may race with other growers (CAS loop) and with readers (they see
//!   either the old or the new length, never a torn one).
//! - Element data races are the *JS program's* problem (per the memory model).
//!   Access helpers use monotonic host atomics: one naturally aligned event for
//!   ECMAScript's no-tear integer TypedArrays, and byte events for ordinary
//!   DataView, float/BigInt, bulk, and Wasm operations that may tear.

const std = @import("std");
const gc_runtime = @import("gc_runtime.zig");

/// Stable allocator for slabs and headers. `page_allocator` needs no libc, is
/// thread-safe, and page-aligns slabs (so every typed-array element offset is
/// naturally aligned for its size).
const global_alloc = std.heap.page_allocator;
const retain_list_reserve_granularity: usize = 64;
const retain_list_index_threshold: usize = 32;

pub const SharedBufferStorage = struct {
    /// The reserved slab: `capacity` bytes, zero-initialized, fixed address.
    slab: [*]u8,
    /// Reserved size. For a growable SAB this is `maxByteLength`; for a
    /// fixed-length SAB it equals the byte length.
    capacity: usize,
    /// Whether `grow` is allowed (the SAB was created with `maxByteLength`).
    growable: bool,
    /// Current published byte length (monotonically non-decreasing).
    byte_len: std.atomic.Value(usize),
    /// Live references: one per realm-level wrapper (`ArrayBufferData.shared`)
    /// plus one per host hold (e.g. the agent-broadcast slot).
    refcount: std.atomic.Value(usize),

    /// Allocate storage with an initial length, reserving `max_byte_len` when
    /// growable. Returned with refcount 1 (the caller's reference).
    pub fn create(byte_len: usize, max_byte_len: ?usize) error{OutOfMemory}!*SharedBufferStorage {
        const cap = max_byte_len orelse byte_len;
        std.debug.assert(cap >= byte_len);
        const self = try global_alloc.create(SharedBufferStorage);
        errdefer global_alloc.destroy(self);
        // `global_alloc` (`std.heap.page_allocator`) returns fresh anonymous
        // OS pages which are already zero-filled on demand. Using `rawAlloc`
        // bypasses both Debug-mode `0xaa` poisoning and an eager `@memset`,
        // avoiding faulting gigabytes of physical RAM on large growable SABs.
        const slab_len = @max(cap, 1);
        const slab_ptr = global_alloc.rawAlloc(slab_len, .fromByteUnits(1), @returnAddress()) orelse
            return error.OutOfMemory;
        self.* = .{
            .slab = slab_ptr,
            .capacity = cap,
            .growable = max_byte_len != null,
            .byte_len = .init(byte_len),
            .refcount = .init(1),
        };
        return self;
    }

    pub fn retain(self: *SharedBufferStorage) *SharedBufferStorage {
        return self.tryRetain() orelse @panic("SharedBufferStorage refcount overflow");
    }

    pub fn tryRetain(self: *SharedBufferStorage) ?*SharedBufferStorage {
        var current = self.refcount.load(.monotonic);
        while (true) {
            if (current == std.math.maxInt(usize)) return null;
            if (self.refcount.cmpxchgWeak(current, current + 1, .monotonic, .monotonic)) |observed| {
                current = observed;
                continue;
            }
            return self;
        }
    }

    /// Internal lifetime diagnostic used by focused ownership/security tests.
    pub fn retainCount(self: *const SharedBufferStorage) usize {
        return @constCast(self).refcount.load(.acquire);
    }

    pub fn release(self: *SharedBufferStorage) void {
        if (self.refcount.fetchSub(1, .release) == 1) {
            _ = self.refcount.load(.acquire);
            global_alloc.rawFree(self.slab[0..@max(self.capacity, 1)], .fromByteUnits(1), @returnAddress());
            global_alloc.destroy(self);
        }
    }

    /// The current published byte length.
    pub fn len(self: *const SharedBufferStorage) usize {
        return self.byte_len.load(.acquire);
    }

    /// The live bytes `[0..len())`. The slice is valid as long as the caller
    /// holds a reference; its length is a snapshot (the buffer may grow, never
    /// shrink, so the bytes themselves stay valid).
    pub fn slice(self: *const SharedBufferStorage) []u8 {
        return self.slab[0..self.len()];
    }

    /// A fixed-length view into the shared slab. WebAssembly.Memory uses this
    /// for buffers returned before a grow: the old SharedArrayBuffer keeps its
    /// original byte length while continuing to alias the same data block.
    pub fn fixedSlice(self: *const SharedBufferStorage, byte_len: usize) []u8 {
        std.debug.assert(byte_len <= self.capacity);
        return self.slab[0..byte_len];
    }

    /// Grow the published length in place (SABs only ever grow). Racing
    /// growers are serialized by the CAS; a request below the current length
    /// or above capacity is the caller's RangeError.
    pub fn grow(self: *SharedBufferStorage, new_len: usize) error{ NotGrowable, OutOfRange }!void {
        if (!self.growable) return error.NotGrowable;
        if (new_len > self.capacity) return error.OutOfRange;
        var cur = self.byte_len.load(.acquire);
        while (true) {
            if (new_len < cur) return error.OutOfRange;
            cur = self.byte_len.cmpxchgWeak(cur, new_len, .acq_rel, .acquire) orelse return;
        }
    }

    /// Atomically grow by a delta and return the previous byte length. This is
    /// the primitive needed by racing WebAssembly.Memory.grow operations: each
    /// successful caller observes a distinct previous size.
    pub fn growBy(self: *SharedBufferStorage, delta: usize) error{ NotGrowable, OutOfRange }!usize {
        if (!self.growable) return error.NotGrowable;
        var cur = self.byte_len.load(.acquire);
        while (true) {
            if (delta > self.capacity - cur) return error.OutOfRange;
            const next = cur + delta;
            if (self.byte_len.cmpxchgWeak(cur, next, .acq_rel, .acquire)) |observed| {
                cur = observed;
                continue;
            }
            return cur;
        }
    }

    /// Failure-atomic host glue for WebAssembly.Memory: undo a just-published
    /// growth when allocating its replacement JS wrapper fails. The caller
    /// serializes Wasm grows; a mismatch means another owner changed the slab.
    pub fn rollbackGrow(self: *SharedBufferStorage, expected_len: usize, old_len: usize) bool {
        return self.byte_len.cmpxchgStrong(expected_len, old_len, .acq_rel, .acquire) == null;
    }
};

/// A realm's set of storage references, so a context/agent can release
/// everything it retained when it is destroyed (the arena itself runs no
/// per-object destructors). Owned by `Context` (and by each agent realm);
/// the interpreter reaches it the same way it reaches the microtask queue.
pub const RetainList = struct {
    const no_slot: u32 = std.math.maxInt(u32);
    const SlotLink = struct {
        prev: u32 = no_slot,
        next: u32 = no_slot,
    };

    gpa: std.mem.Allocator,
    lock: std.atomic.Mutex = .unlocked,
    items: std.ArrayListUnmanaged(*SharedBufferStorage) = .empty,
    /// Lazily promoted O(1) index (`storage -> head slot in items`) plus
    /// intrusive doubly-linked duplicate chains once `items.items.len >= 32`,
    /// keeping GC sweep `releaseTracked` O(1) instead of O(N) (#493 / #1236).
    indexed: bool = false,
    index: std.AutoHashMapUnmanaged(*SharedBufferStorage, u32) = .empty,
    links: std.ArrayListUnmanaged(SlotLink) = .empty,

    fn lockList(self: *RetainList) void {
        var spins: usize = 0;
        while (!self.lock.tryLock()) : (spins += 1) {
            if ((spins & 0x3f) == 0x3f) {
                std.Thread.yield() catch {};
            } else {
                std.atomic.spinLoopHint();
            }
        }
        gc_runtime.enterTraceSensitiveLock();
    }

    fn unlockList(self: *RetainList) void {
        gc_runtime.leaveTraceSensitiveLock();
        self.lock.unlock();
    }

    fn ensureCapacityLocked(self: *RetainList, additional: usize) error{OutOfMemory}!void {
        const spare = self.items.capacity - self.items.items.len;
        if (spare >= additional) return;
        const extra = @max(additional, retain_list_reserve_granularity);
        try self.items.ensureTotalCapacity(self.gpa, self.items.items.len + extra);
    }

    fn promoteIndexLocked(self: *RetainList) error{OutOfMemory}!void {
        if (self.indexed) return;
        const count = self.items.items.len;
        if (count >= no_slot) return;
        var map: std.AutoHashMapUnmanaged(*SharedBufferStorage, u32) = .empty;
        errdefer map.deinit(self.gpa);
        var links: std.ArrayListUnmanaged(SlotLink) = .empty;
        errdefer links.deinit(self.gpa);
        try map.ensureTotalCapacity(self.gpa, @intCast(count));
        try links.ensureTotalCapacity(self.gpa, self.items.capacity);
        links.items.len = count;
        for (self.items.items, 0..) |s, slot_usize| {
            const slot: u32 = @intCast(slot_usize);
            const gop = map.getOrPutAssumeCapacity(s);
            if (gop.found_existing) {
                const old_head = gop.value_ptr.*;
                links.items[slot] = .{ .prev = no_slot, .next = old_head };
                links.items[old_head].prev = slot;
                gop.value_ptr.* = slot;
            } else {
                links.items[slot] = .{};
                gop.value_ptr.* = slot;
            }
        }
        self.index = map;
        self.links = links;
        self.indexed = true;
    }

    fn linkNewSlotLocked(self: *RetainList, s: *SharedBufferStorage, slot: u32) void {
        const gop = self.index.getOrPutAssumeCapacity(s);
        if (gop.found_existing) {
            const old_head = gop.value_ptr.*;
            self.links.appendAssumeCapacity(.{ .prev = no_slot, .next = old_head });
            self.links.items[old_head].prev = slot;
            gop.value_ptr.* = slot;
        } else {
            self.links.appendAssumeCapacity(.{});
            gop.value_ptr.* = slot;
        }
    }

    /// Record a reference owned by this realm. On OOM the reference is
    /// released outside `self.lock` and the error propagated.
    pub fn track(self: *RetainList, s: *SharedBufferStorage) error{OutOfMemory}!void {
        self.lockList();
        var locked = true;
        defer if (locked) self.unlockList();
        if (self.indexed) {
            if (self.items.items.len >= no_slot) {
                self.unlockList();
                locked = false;
                s.release();
                return error.OutOfMemory;
            }
            const reserve_ok = blk: {
                self.ensureCapacityLocked(1) catch break :blk false;
                self.links.ensureUnusedCapacity(self.gpa, 1) catch break :blk false;
                self.index.ensureUnusedCapacity(self.gpa, 1) catch break :blk false;
                break :blk true;
            };
            if (!reserve_ok) {
                self.unlockList();
                locked = false;
                s.release();
                return error.OutOfMemory;
            }
            const slot: u32 = @intCast(self.items.items.len);
            self.items.appendAssumeCapacity(s);
            self.linkNewSlotLocked(s, slot);
            return;
        }
        self.ensureCapacityLocked(1) catch |err| {
            self.unlockList();
            locked = false;
            s.release();
            return err;
        };
        self.items.appendAssumeCapacity(s);
        if (self.items.items.len >= retain_list_index_threshold) {
            // Best-effort promotion: on transient OOM linear fallback stays exact.
            self.promoteIndexLocked() catch {};
        }
    }

    /// Release exactly one realm-owned reference. Multiple wrappers may point
    /// at the same storage, so removing one list entry mirrors one dying
    /// wrapper cell rather than dropping every reference for that backing slab.
    pub fn releaseTracked(self: *RetainList, s: *SharedBufferStorage) bool {
        var found = false;
        {
            self.lockList();
            defer self.unlockList();
            if (self.indexed) {
                const entry = self.index.getEntry(s) orelse return false;
                const slot: usize = entry.value_ptr.*;
                std.debug.assert(self.items.items[slot] == s);
                const next = self.links.items[slot].next;
                if (next == no_slot) {
                    self.index.removeByPtr(entry.key_ptr);
                } else {
                    self.links.items[next].prev = no_slot;
                    entry.value_ptr.* = next;
                }
                const last = self.items.items.len - 1;
                if (slot != last) {
                    const moved = self.items.items[last];
                    const moved_link = self.links.items[last];
                    self.items.items[slot] = moved;
                    self.links.items[slot] = moved_link;
                    if (moved_link.prev != no_slot) {
                        self.links.items[moved_link.prev].next = @intCast(slot);
                    } else {
                        self.index.getPtr(moved).?.* = @intCast(slot);
                    }
                    if (moved_link.next != no_slot) {
                        self.links.items[moved_link.next].prev = @intCast(slot);
                    }
                }
                self.items.items.len = last;
                self.links.items.len = last;
                found = true;
            } else {
                for (self.items.items, 0..) |tracked, i| {
                    if (tracked == s) {
                        _ = self.items.swapRemove(i);
                        found = true;
                        break;
                    }
                }
            }
        }
        if (found) s.release();
        return found;
    }

    pub fn deinit(self: *RetainList) void {
        var drained: std.ArrayListUnmanaged(*SharedBufferStorage) = .empty;
        {
            self.lockList();
            defer self.unlockList();
            if (self.indexed) {
                self.index.deinit(self.gpa);
                self.links.deinit(self.gpa);
                self.indexed = false;
            }
            drained = self.items;
            self.items = .empty;
        }
        for (drained.items) |s| s.release();
        drained.deinit(self.gpa);
    }
};

test "create/retain/release lifecycle" {
    const s = try SharedBufferStorage.create(16, null);
    try std.testing.expectEqual(@as(usize, 16), s.len());
    try std.testing.expect(!s.growable);
    _ = s.retain();
    s.release();
    s.release(); // frees
}

test "grow publishes monotonically within capacity" {
    const s = try SharedBufferStorage.create(8, 64);
    defer s.release();
    try std.testing.expect(s.growable);
    try s.grow(32);
    try std.testing.expectEqual(@as(usize, 32), s.len());
    try std.testing.expectError(error.OutOfRange, s.grow(16)); // shrink refused
    try std.testing.expectError(error.OutOfRange, s.grow(128)); // beyond capacity
    const fixed = try SharedBufferStorage.create(8, null);
    defer fixed.release();
    try std.testing.expectError(error.NotGrowable, fixed.grow(16));
}

test "zero-length storage is valid" {
    const s = try SharedBufferStorage.create(0, null);
    defer s.release();
    try std.testing.expectEqual(@as(usize, 0), s.slice().len);
}

test "RetainList releases exactly one tracked reference" {
    const a = std.testing.allocator;
    const s = try SharedBufferStorage.create(4, null);
    var list = RetainList{ .gpa = a };
    defer list.deinit();

    try list.track(s);
    try list.track(s.retain());
    try std.testing.expectEqual(@as(usize, 2), list.items.items.len);

    try std.testing.expect(list.releaseTracked(s));
    try std.testing.expectEqual(@as(usize, 1), list.items.items.len);
    try std.testing.expect(list.releaseTracked(s));
    try std.testing.expectEqual(@as(usize, 0), list.items.items.len);
    try std.testing.expect(!list.releaseTracked(s));
}

test "RetainList reserves fixed-size capacity chunks" {
    const a = std.testing.allocator;
    const s = try SharedBufferStorage.create(4, null);
    var list = RetainList{ .gpa = a };
    defer list.deinit();

    try list.track(s);
    try std.testing.expectEqual(@as(usize, 1), list.items.items.len);
    try std.testing.expect(list.items.capacity >= retain_list_reserve_granularity);

    const capacity_after_first = list.items.capacity;
    try list.track(s.retain());
    try std.testing.expectEqual(capacity_after_first, list.items.capacity);
}

test "cross-thread atomic increments land; refcount survives churn" {
    const s = try SharedBufferStorage.create(8, null);
    defer s.release();
    const iters = 10_000;
    const Worker = struct {
        fn run(storage: *SharedBufferStorage) void {
            const held = storage.retain();
            defer held.release();
            const counter: *u64 = @ptrCast(@alignCast(held.slab));
            for (0..iters) |_| _ = @atomicRmw(u64, counter, .Add, 1, .seq_cst);
        }
    };
    var threads: [4]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, Worker.run, .{s});
    for (threads) |t| t.join();
    const counter: *u64 = @ptrCast(@alignCast(s.slab));
    try std.testing.expectEqual(@as(u64, 4 * iters), @atomicLoad(u64, counter, .seq_cst));
}

test "SharedBufferStorage retain refuses refcount overflow" {
    const s = try SharedBufferStorage.create(8, null);
    defer s.release();
    s.refcount.store(std.math.maxInt(usize), .release);
    try std.testing.expect(s.tryRetain() == null);
    try std.testing.expectEqual(std.math.maxInt(usize), s.refcount.load(.acquire));
    s.refcount.store(1, .release);
}

test "RetainList lazy O(1) index handles duplicates, swapRemove edge cases, and OOM (#1236)" {
    const a = std.testing.allocator;
    var storages: [40]*SharedBufferStorage = undefined;
    for (&storages) |*slot| slot.* = try SharedBufferStorage.create(16, null);
    defer for (storages) |s| s.release();

    var list = RetainList{ .gpa = a };
    defer list.deinit();

    // Below threshold (< 32): no hash index allocated.
    for (0..retain_list_index_threshold - 1) |i| {
        try list.track(storages[i].retain());
    }
    try std.testing.expect(!list.indexed);

    // Crossing threshold promotes lazily; also track duplicate references to storages[0] & storages[5].
    for (retain_list_index_threshold - 1..storages.len) |i| {
        try list.track(storages[i].retain());
    }
    try std.testing.expect(list.indexed);
    try list.track(storages[0].retain());
    try list.track(storages[0].retain());
    try list.track(storages[5].retain());
    try std.testing.expectEqual(@as(usize, 43), list.items.items.len);
    try std.testing.expectEqual(@as(usize, 4), storages[0].retainCount());
    try std.testing.expectEqual(@as(usize, 3), storages[5].retainCount());

    // Release storages[0] three times (including when its duplicate sits at `last`),
    // then verify a 4th release returns false and refcount returns to 1 (test owner).
    try std.testing.expect(list.releaseTracked(storages[0]));
    try std.testing.expect(list.releaseTracked(storages[0]));
    try std.testing.expect(list.releaseTracked(storages[0]));
    try std.testing.expect(!list.releaseTracked(storages[0]));
    try std.testing.expectEqual(@as(usize, 1), storages[0].retainCount());

    // Release remaining storages in alternating front/back order to hammer swapRemove link updates.
    for (1..storages.len) |i| {
        const idx = if ((i & 1) == 0) i else storages.len - i;
        _ = list.releaseTracked(storages[idx]);
    }
    // Release any remaining duplicates + odd-index misses cleanly.
    for (1..storages.len) |i| {
        while (list.releaseTracked(storages[i])) {}
        try std.testing.expectEqual(@as(usize, 1), storages[i].retainCount());
    }
    try std.testing.expectEqual(@as(usize, 0), list.items.items.len);
    try std.testing.expectEqual(@as(usize, 0), list.index.count());

    // Re-tracking after draining works cleanly.
    try list.track(storages[0].retain());
    try std.testing.expectEqual(@as(usize, 1), list.items.items.len);
    try std.testing.expect(list.releaseTracked(storages[0]));

    // OOM safety:
    // (a) OOM during best-effort promotion falls back cleanly to linear scan without leaking.
    {
        var failing = std.testing.FailingAllocator.init(a, .{});
        var rl = RetainList{ .gpa = failing.allocator() };
        defer rl.deinit();
        for (0..retain_list_index_threshold - 1) |i| try rl.track(storages[i].retain());
        failing.fail_index = failing.alloc_index; // fail first promotion alloc
        try rl.track(storages[retain_list_index_threshold - 1].retain());
        try std.testing.expect(!rl.indexed);
        try std.testing.expectEqual(retain_list_index_threshold, rl.items.items.len);
        for (0..retain_list_index_threshold) |i| try std.testing.expect(rl.releaseTracked(storages[i]));
    }
    // (b) OOM after promotion fails atomically: releases `s`, keeps state consistent, leaks 0 bytes.
    {
        var failing = std.testing.FailingAllocator.init(a, .{});
        var rl = RetainList{ .gpa = failing.allocator() };
        defer rl.deinit();
        for (storages) |s| try rl.track(s.retain());
        try std.testing.expect(rl.indexed);
        // Trigger index/items growth beyond current capacity with failing allocator.
        failing.fail_index = failing.alloc_index;
        var saw_oom = false;
        for (0..256) |k| {
            rl.track(storages[k % storages.len].retain()) catch |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
                saw_oom = true;
                break;
            };
        }
        try std.testing.expect(saw_oom);
    }
    for (storages) |s| try std.testing.expectEqual(@as(usize, 1), s.retainCount());
}

test "RetainList concurrent indexed track and releaseTracked are race-free (#1236)" {
    const a = std.testing.allocator;
    var storages: [48]*SharedBufferStorage = undefined;
    for (&storages) |*slot| slot.* = try SharedBufferStorage.create(16, null);
    defer for (storages) |s| s.release();

    var list = RetainList{ .gpa = a };
    defer list.deinit();

    const Worker = struct {
        fn run(rl: *RetainList, slice: []const *SharedBufferStorage) void {
            for (0..8) |_| {
                for (slice) |s| rl.track(s.retain()) catch return;
                var i: usize = slice.len;
                while (i > 0) {
                    i -= 1;
                    _ = rl.releaseTracked(slice[i]);
                }
            }
        }
    };
    var threads: [4]std.Thread = undefined;
    for (&threads, 0..) |*t, tid| {
        t.* = try std.Thread.spawn(.{}, Worker.run, .{ &list, storages[tid * 12 .. (tid + 1) * 12] });
    }
    for (&threads) |*t| t.join();
    try std.testing.expectEqual(@as(usize, 0), list.items.items.len);
    for (storages) |s| try std.testing.expectEqual(@as(usize, 1), s.retainCount());
}
