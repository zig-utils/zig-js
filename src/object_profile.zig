const std = @import("std");

/// Opt-in object-lock counters used by the local thread contention profiler.
/// Kept separate from `jsthread.zig` so `value.zig` can instrument Object lock
/// helpers without introducing an import cycle.
pub const ObjectLockStats = struct {
    object_backing_lock_acquires: u64 = 0,
    object_backing_lock_contentions: u64 = 0,
    object_backing_lock_spins: u64 = 0,
    object_property_lock_acquires: u64 = 0,
    object_property_lock_contentions: u64 = 0,
    object_property_lock_spins: u64 = 0,
    object_property_named_snapshot_acquires: u64 = 0,
    object_property_receiver_set_acquires: u64 = 0,
    object_property_named_delete_acquires: u64 = 0,
    object_property_other_acquires: u64 = 0,
    object_element_lock_acquires: u64 = 0,
    object_element_lock_contentions: u64 = 0,
    object_element_lock_spins: u64 = 0,
};

const ObjectLockCounters = struct {
    object_backing_lock_acquires: std.atomic.Value(u64) = .init(0),
    object_backing_lock_contentions: std.atomic.Value(u64) = .init(0),
    object_backing_lock_spins: std.atomic.Value(u64) = .init(0),
    object_property_lock_acquires: std.atomic.Value(u64) = .init(0),
    object_property_lock_contentions: std.atomic.Value(u64) = .init(0),
    object_property_lock_spins: std.atomic.Value(u64) = .init(0),
    object_property_named_snapshot_acquires: std.atomic.Value(u64) = .init(0),
    object_property_receiver_set_acquires: std.atomic.Value(u64) = .init(0),
    object_property_named_delete_acquires: std.atomic.Value(u64) = .init(0),
    object_property_other_acquires: std.atomic.Value(u64) = .init(0),
    object_element_lock_acquires: std.atomic.Value(u64) = .init(0),
    object_element_lock_contentions: std.atomic.Value(u64) = .init(0),
    object_element_lock_spins: std.atomic.Value(u64) = .init(0),
};

const counter_stripes = 16;

const PaddedObjectLockCounters = struct {
    counters: ObjectLockCounters align(std.atomic.cache_line) = .{},
};

var stripes: [counter_stripes]PaddedObjectLockCounters = @splat(.{});
var enabled: std.atomic.Value(bool) = .init(false);
var reset_lock: std.atomic.Mutex = .unlocked;
var next_stripe: std.atomic.Value(u32) = .init(0);
threadlocal var tls_stripe: u8 = 0xff;

inline fn currentStripe() *ObjectLockCounters {
    const cached = tls_stripe;
    if (cached < counter_stripes) return &stripes[cached].counters;
    const assigned: u8 = @intCast(next_stripe.fetchAdd(1, .monotonic) & (counter_stripes - 1));
    tls_stripe = assigned;
    return &stripes[assigned].counters;
}

/// Reset all stripes and enable profiling. Callers must invoke `reset()` at a
/// quiescent boundary (before spawning worker threads or after joining them);
/// `reset_lock` serializes concurrent `reset()`/`disable()` calls and `.release`
/// pairs with `.acquire` loads in `record*`.
pub fn reset() void {
    while (!reset_lock.tryLock()) std.atomic.spinLoopHint();
    defer reset_lock.unlock();
    enabled.store(false, .release);
    for (&stripes) |*slot| {
        const c = &slot.counters;
        c.object_backing_lock_acquires.store(0, .release);
        c.object_backing_lock_contentions.store(0, .release);
        c.object_backing_lock_spins.store(0, .release);
        c.object_property_lock_acquires.store(0, .release);
        c.object_property_lock_contentions.store(0, .release);
        c.object_property_lock_spins.store(0, .release);
        c.object_property_named_snapshot_acquires.store(0, .release);
        c.object_property_receiver_set_acquires.store(0, .release);
        c.object_property_named_delete_acquires.store(0, .release);
        c.object_property_other_acquires.store(0, .release);
        c.object_element_lock_acquires.store(0, .release);
        c.object_element_lock_contentions.store(0, .release);
        c.object_element_lock_spins.store(0, .release);
    }
    enabled.store(true, .release);
}

pub fn disable() void {
    while (!reset_lock.tryLock()) std.atomic.spinLoopHint();
    defer reset_lock.unlock();
    enabled.store(false, .release);
}

pub fn snapshot() ObjectLockStats {
    var out: ObjectLockStats = .{};
    for (&stripes) |*slot| {
        const c = &slot.counters;
        out.object_backing_lock_acquires += c.object_backing_lock_acquires.load(.acquire);
        out.object_backing_lock_contentions += c.object_backing_lock_contentions.load(.acquire);
        out.object_backing_lock_spins += c.object_backing_lock_spins.load(.acquire);
        out.object_property_lock_acquires += c.object_property_lock_acquires.load(.acquire);
        out.object_property_lock_contentions += c.object_property_lock_contentions.load(.acquire);
        out.object_property_lock_spins += c.object_property_lock_spins.load(.acquire);
        out.object_property_named_snapshot_acquires += c.object_property_named_snapshot_acquires.load(.acquire);
        out.object_property_receiver_set_acquires += c.object_property_receiver_set_acquires.load(.acquire);
        out.object_property_named_delete_acquires += c.object_property_named_delete_acquires.load(.acquire);
        out.object_property_other_acquires += c.object_property_other_acquires.load(.acquire);
        out.object_element_lock_acquires += c.object_element_lock_acquires.load(.acquire);
        out.object_element_lock_contentions += c.object_element_lock_contentions.load(.acquire);
        out.object_element_lock_spins += c.object_element_lock_spins.load(.acquire);
    }
    return out;
}

pub inline fn recordBackingLockAcquire(spins: usize) void {
    if (!enabled.load(.monotonic)) return;
    if (!enabled.load(.acquire)) return;
    const c = currentStripe();
    _ = c.object_backing_lock_acquires.fetchAdd(1, .monotonic);
    if (spins > 0) {
        _ = c.object_backing_lock_contentions.fetchAdd(1, .monotonic);
        _ = c.object_backing_lock_spins.fetchAdd(@intCast(spins), .monotonic);
    }
}

pub const PropertyLockReason = enum {
    named_snapshot,
    receiver_set,
    named_delete,
    other,
};

pub inline fn recordPropertyLockAcquire(spins: usize, reason: PropertyLockReason) void {
    if (!enabled.load(.monotonic)) return;
    if (!enabled.load(.acquire)) return;
    const c = currentStripe();
    _ = c.object_property_lock_acquires.fetchAdd(1, .monotonic);
    switch (reason) {
        .named_snapshot => _ = c.object_property_named_snapshot_acquires.fetchAdd(1, .monotonic),
        .receiver_set => _ = c.object_property_receiver_set_acquires.fetchAdd(1, .monotonic),
        .named_delete => _ = c.object_property_named_delete_acquires.fetchAdd(1, .monotonic),
        .other => _ = c.object_property_other_acquires.fetchAdd(1, .monotonic),
    }
    if (spins > 0) {
        _ = c.object_property_lock_contentions.fetchAdd(1, .monotonic);
        _ = c.object_property_lock_spins.fetchAdd(@intCast(spins), .monotonic);
    }
}

pub inline fn recordElementLockAcquire(spins: usize) void {
    if (!enabled.load(.monotonic)) return;
    if (!enabled.load(.acquire)) return;
    const c = currentStripe();
    _ = c.object_element_lock_acquires.fetchAdd(1, .monotonic);
    if (spins > 0) {
        _ = c.object_element_lock_contentions.fetchAdd(1, .monotonic);
        _ = c.object_element_lock_spins.fetchAdd(@intCast(spins), .monotonic);
    }
}

test "object_profile: 8-thread concurrent striped counters are exact and TSan-clean (#461 / #532 / #1260)" {
    disable();
    recordBackingLockAcquire(5);
    recordPropertyLockAcquire(3, .named_snapshot);
    recordElementLockAcquire(2);

    reset();
    defer disable();
    try std.testing.expectEqual(@as(u64, 0), snapshot().object_property_lock_acquires);

    const Worker = struct {
        fn run() void {
            for (0..200) |i| {
                recordBackingLockAcquire(if (i % 4 == 0) 2 else 0);
                recordPropertyLockAcquire(if (i % 5 == 0) 3 else 0, switch (i & 3) {
                    0 => .named_snapshot,
                    1 => .receiver_set,
                    2 => .named_delete,
                    else => .other,
                });
                recordElementLockAcquire(if (i % 10 == 0) 1 else 0);
            }
        }
    };
    var threads: [8]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, Worker.run, .{});
    for (threads) |t| t.join();

    const st = snapshot();
    try std.testing.expectEqual(@as(u64, 8 * 200), st.object_backing_lock_acquires);
    try std.testing.expectEqual(@as(u64, 8 * 50), st.object_backing_lock_contentions);
    try std.testing.expectEqual(@as(u64, 8 * 100), st.object_backing_lock_spins);
    try std.testing.expectEqual(@as(u64, 8 * 200), st.object_property_lock_acquires);
    try std.testing.expectEqual(@as(u64, 8 * 50), st.object_property_named_snapshot_acquires);
    try std.testing.expectEqual(@as(u64, 8 * 50), st.object_property_receiver_set_acquires);
    try std.testing.expectEqual(@as(u64, 8 * 50), st.object_property_named_delete_acquires);
    try std.testing.expectEqual(@as(u64, 8 * 50), st.object_property_other_acquires);
    try std.testing.expectEqual(@as(u64, 8 * 40), st.object_property_lock_contentions);
    try std.testing.expectEqual(@as(u64, 8 * 120), st.object_property_lock_spins);
    try std.testing.expectEqual(@as(u64, 8 * 200), st.object_element_lock_acquires);
    try std.testing.expectEqual(@as(u64, 8 * 20), st.object_element_lock_contentions);
    try std.testing.expectEqual(@as(u64, 8 * 20), st.object_element_lock_spins);
}
