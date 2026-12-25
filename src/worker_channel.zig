//! Ring-buffered, waiter-gated, hysteresis-shrinking bounded FIFO channel for
//! Worker and thread message passing (#482 / #480 / #492 / #502 / #1278).
//!
//! Improvements over a shifting ArrayList channel:
//! - O(1) power-of-two circular ring buffer: zero `copyForwards` shifts under
//!   sustained backlog.
//! - Lock-free empty non-blocking poll (`tryPop` / `timeout_ms == 0`): checks
//!   atomic `live_count` with `.acquire` before touching the mutex.
//! - Waiter-gated signaling: tracks parked consumers under lock and signals the
//!   condition variable only when `waiters > 0`, eliding wasted kernel/condvar
//!   syscalls on uncontended bursts.
//! - Hysteresis burst reclamation: when the channel drains to empty and
//!   `capacity > max_idle_capacity`, shrinks back to `initial_capacity` with an
//!   OOM-safe fallback so one-off bursts do not permanently pin heap memory.
//! - Cooperative runnable-slot release via `runtime_threads.beginBlocking()`
//!   during blocking waits (#502).
//! - Unconditional `release_frame` cleanup on every rejected or unconsumed
//!   frame (oversize, queue full, closed, OOM, or `deinit`).

const std = @import("std");
const engine_io = @import("engine_io.zig");
const runtime_threads = @import("runtime_threads.zig");
const io_compat = @import("io_compat.zig");

pub const ChannelLimits = struct {
    max_message_bytes: usize = 64 * 1024 * 1024,
    max_queued_bytes: usize = 256 * 1024 * 1024,
    max_queued_messages: usize = 1024,
    /// Initial power-of-two ring capacity allocated on first push.
    initial_capacity: usize = 64,
    /// Idle ring capacity above which draining to 0 shrinks back to `initial_capacity`.
    max_idle_capacity: usize = 256,
};

pub const PushError = error{
    Closed,
    MessageTooLarge,
    QueueFull,
    OutOfMemory,
};

pub const ChannelStats = struct {
    pushes: u64 = 0,
    pops: u64 = 0,
    empty_fast_polls: u64 = 0,
    signals_sent: u64 = 0,
    signals_elided: u64 = 0,
    waits: u64 = 0,
    rejects_full: u64 = 0,
    rejects_oversize: u64 = 0,
    rejects_closed: u64 = 0,
    shrinks: u64 = 0,
    peak_messages: usize = 0,
    peak_bytes: usize = 0,
    peak_capacity: usize = 0,
    current_messages: usize = 0,
    current_bytes: usize = 0,
    current_capacity: usize = 0,
};

fn boundedWaitDuration(milliseconds: u64) std.Io.Duration {
    const signed = std.math.cast(i64, milliseconds) orelse std.math.maxInt(i64);
    return .fromMilliseconds(signed);
}

fn nextPowerOfTwoClamped(n: usize) usize {
    if (n <= 4) return 4;
    return std.math.ceilPowerOfTwo(usize, n) catch (@as(usize, 1) << (@bitSizeOf(usize) - 1));
}

/// Generic bounded FIFO message channel owning frames of type `Frame`.
///
/// - `frame_bytes_fn(frame)` reports the payload byte count charged against
///   `max_message_bytes` and `max_queued_bytes`.
/// - `release_frame_fn(frame)` destroys a rejected or unconsumed frame (e.g.
///   releasing structured-clone SAB manifests and freeing wire buffers).
pub fn BoundedChannel(
    comptime Frame: type,
    comptime frame_bytes_fn: fn (Frame) usize,
    comptime release_frame_fn: fn (Frame) void,
) type {
    return struct {
        const Self = @This();

        allocator: std.mem.Allocator,
        limits: ChannelLimits,
        initial_cap: usize,
        max_idle_cap: usize,

        mutex: std.Io.Mutex = .init,
        cond: std.Io.Condition = .init,

        ring: []Frame = &.{},
        head: usize = 0,
        len: usize = 0,
        queued_bytes: usize = 0,
        waiters: usize = 0,
        closed: bool = false,

        /// Atomic mirror of `len` updated under `mutex` (`.release`) so empty
        /// non-blocking polls (`tryPop` / `timeout_ms == 0`) avoid mutex
        /// acquisition completely.
        live_count: std.atomic.Value(usize) = .init(0),
        empty_fast_polls: std.atomic.Value(u64) = .init(0),

        // Telemetry guarded by `mutex`.
        pushes: u64 = 0,
        pops: u64 = 0,
        signals_sent: u64 = 0,
        signals_elided: u64 = 0,
        waits: u64 = 0,
        rejects_full: u64 = 0,
        rejects_oversize: u64 = 0,
        rejects_closed: u64 = 0,
        shrinks: u64 = 0,
        peak_messages: usize = 0,
        peak_bytes: usize = 0,
        peak_capacity: usize = 0,

        pub fn init(allocator: std.mem.Allocator, limits: ChannelLimits) Self {
            const init_cap = nextPowerOfTwoClamped(limits.initial_capacity);
            const idle_cap = @max(init_cap, nextPowerOfTwoClamped(limits.max_idle_capacity));
            return .{
                .allocator = allocator,
                .limits = limits,
                .initial_cap = init_cap,
                .max_idle_cap = idle_cap,
            };
        }

        pub fn deinit(self: *Self) void {
            if (self.ring.len != 0) {
                const mask = self.ring.len - 1;
                var i: usize = 0;
                while (i < self.len) : (i += 1) {
                    const idx = (self.head + i) & mask;
                    release_frame_fn(self.ring[idx]);
                }
                self.allocator.free(self.ring);
                self.ring = &.{};
            }
            self.head = 0;
            self.len = 0;
            self.queued_bytes = 0;
            self.live_count.store(0, .release);
        }

        pub fn stats(self: *Self) ChannelStats {
            const io = engine_io.get();
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            return .{
                .pushes = self.pushes,
                .pops = self.pops,
                .empty_fast_polls = self.empty_fast_polls.load(.monotonic),
                .signals_sent = self.signals_sent,
                .signals_elided = self.signals_elided,
                .waits = self.waits,
                .rejects_full = self.rejects_full,
                .rejects_oversize = self.rejects_oversize,
                .rejects_closed = self.rejects_closed,
                .shrinks = self.shrinks,
                .peak_messages = self.peak_messages,
                .peak_bytes = self.peak_bytes,
                .peak_capacity = self.peak_capacity,
                .current_messages = self.len,
                .current_bytes = self.queued_bytes,
                .current_capacity = self.ring.len,
            };
        }

        fn ensureSpaceLocked(self: *Self) error{OutOfMemory}!void {
            if (self.len < self.ring.len) return;
            const new_cap = if (self.ring.len == 0)
                self.initial_cap
            else
                std.math.mul(usize, self.ring.len, 2) catch return error.OutOfMemory;

            const new_ring = try self.allocator.alloc(Frame, new_cap);
            if (self.len != 0) {
                const first_len = @min(self.len, self.ring.len - self.head);
                @memcpy(new_ring[0..first_len], self.ring[self.head .. self.head + first_len]);
                const second_len = self.len - first_len;
                if (second_len != 0) {
                    @memcpy(new_ring[first_len .. first_len + second_len], self.ring[0..second_len]);
                }
            }
            if (self.ring.len != 0) self.allocator.free(self.ring);
            self.ring = new_ring;
            self.head = 0;
            if (new_cap > self.peak_capacity) self.peak_capacity = new_cap;
        }

        fn maybeShrinkOnEmptyLocked(self: *Self) void {
            std.debug.assert(self.len == 0);
            std.debug.assert(self.queued_bytes == 0);
            self.head = 0;
            if (self.ring.len <= self.max_idle_cap) return;
            const shrunk = self.allocator.alloc(Frame, self.initial_cap) catch return;
            self.allocator.free(self.ring);
            self.ring = shrunk;
            self.shrinks += 1;
        }

        /// Takes ownership of `frame` on both success and failure. Every error
        /// releases `frame` via `release_frame_fn` before returning.
        pub fn pushOwned(self: *Self, frame: Frame) PushError!void {
            const bytes = frame_bytes_fn(frame);
            const io = engine_io.get();
            self.mutex.lockUncancelable(io);

            if (bytes > self.limits.max_message_bytes) {
                self.rejects_oversize += 1;
                self.mutex.unlock(io);
                release_frame_fn(frame);
                return error.MessageTooLarge;
            }
            if (self.closed) {
                self.rejects_closed += 1;
                self.mutex.unlock(io);
                release_frame_fn(frame);
                return error.Closed;
            }
            if (self.len >= self.limits.max_queued_messages) {
                self.rejects_full += 1;
                self.mutex.unlock(io);
                release_frame_fn(frame);
                return error.QueueFull;
            }
            const next_bytes = std.math.add(usize, self.queued_bytes, bytes) catch {
                self.rejects_full += 1;
                self.mutex.unlock(io);
                release_frame_fn(frame);
                return error.QueueFull;
            };
            if (next_bytes > self.limits.max_queued_bytes) {
                self.rejects_full += 1;
                self.mutex.unlock(io);
                release_frame_fn(frame);
                return error.QueueFull;
            }
            self.ensureSpaceLocked() catch {
                self.mutex.unlock(io);
                release_frame_fn(frame);
                return error.OutOfMemory;
            };

            const tail = (self.head + self.len) & (self.ring.len - 1);
            self.ring[tail] = frame;
            self.len += 1;
            self.queued_bytes = next_bytes;
            self.live_count.store(self.len, .release);
            self.pushes += 1;
            if (self.len > self.peak_messages) self.peak_messages = self.len;
            if (next_bytes > self.peak_bytes) self.peak_bytes = next_bytes;

            // Waiter-gated signaling: avoid condvar/futex syscalls when no
            // consumer is currently parked.
            if (self.waiters > 0) {
                self.signals_sent += 1;
                self.cond.signal(io);
            } else {
                self.signals_elided += 1;
            }
            self.mutex.unlock(io);
        }

        /// Non-blocking pop using the lock-free empty fast path.
        pub fn tryPop(self: *Self) ?Frame {
            return self.popInterruptible(0, null);
        }

        /// Pop next FIFO frame, waiting up to `timeout_ms` (`null` = forever).
        pub fn pop(self: *Self, timeout_ms: ?u64) ?Frame {
            return self.popInterruptible(timeout_ms, null);
        }

        /// Pop next FIFO frame with optional atomic `interrupt` wake check and
        /// cooperative `runtime_threads.beginBlocking()` slot handoff.
        pub fn popInterruptible(
            self: *Self,
            timeout_ms: ?u64,
            interrupt: ?*const std.atomic.Value(u32),
        ) ?Frame {
            if (interrupt) |pending| if (pending.load(.acquire) != 0) return null;

            // Lock-free empty non-blocking poll fast path.
            if (timeout_ms) |ms| {
                if (ms == 0 and self.live_count.load(.acquire) == 0) {
                    _ = self.empty_fast_polls.fetchAdd(1, .monotonic);
                    return null;
                }
            }

            const io = engine_io.get();
            const deadline: std.Io.Timeout = if (timeout_ms) |ms|
                if (ms == 0) .none else (std.Io.Timeout{ .duration = .{
                    .raw = boundedWaitDuration(ms),
                    .clock = .awake,
                } }).toDeadline(io)
            else
                .none;
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);

            while (self.len == 0) {
                if (interrupt) |pending| if (pending.load(.acquire) != 0) return null;
                if (self.closed) return null;
                if (timeout_ms) |ms| if (ms == 0) {
                    _ = self.empty_fast_polls.fetchAdd(1, .monotonic);
                    return null;
                };

                self.maybeShrinkOnEmptyLocked();

                self.waiters += 1;
                defer self.waiters -= 1;
                self.waits += 1;

                var timed_out = false;
                {
                    var blocking = runtime_threads.beginBlocking();
                    defer blocking.endWithMutex(&self.mutex, io);
                    io_compat.conditionWaitTimeout(&self.cond, io, &self.mutex, deadline) catch |err| switch (err) {
                        error.Timeout => timed_out = true,
                        error.Canceled => {},
                    };
                }
                if (timed_out and self.len == 0) return null;
            }

            const frame = self.ring[self.head];
            self.ring[self.head] = undefined;
            self.head = (self.head + 1) & (self.ring.len - 1);
            self.len -= 1;
            const bytes = frame_bytes_fn(frame);
            std.debug.assert(bytes <= self.queued_bytes);
            self.queued_bytes -= bytes;
            self.live_count.store(self.len, .release);
            self.pops += 1;
            if (self.len == 0) self.maybeShrinkOnEmptyLocked();
            return frame;
        }

        pub fn wake(self: *Self) void {
            const io = engine_io.get();
            self.mutex.lockUncancelable(io);
            if (self.waiters > 0) self.cond.broadcast(io);
            self.mutex.unlock(io);
        }

        pub fn close(self: *Self) void {
            const io = engine_io.get();
            self.mutex.lockUncancelable(io);
            self.closed = true;
            if (self.waiters > 0) self.cond.broadcast(io);
            self.mutex.unlock(io);
        }

        pub fn isClosed(self: *Self) bool {
            const io = engine_io.get();
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            return self.closed;
        }
    };
}

// ===========================================================================
// Tests (#482 / #480 / #492 / #1278)
// ===========================================================================

const TestFrame = struct {
    id: u64,
    bytes: usize,
    released_counter: *std.atomic.Value(usize),

    fn sizeOf(f: TestFrame) usize {
        return f.bytes;
    }

    fn release(f: TestFrame) void {
        _ = f.released_counter.fetchAdd(1, .acq_rel);
    }
};

const TestChannel = BoundedChannel(TestFrame, TestFrame.sizeOf, TestFrame.release);

test "worker_channel: ring wrap-around FIFO, waiter-gated signal elision, lock-free empty polls, and hysteresis shrink (#482 / #480 / #1278)" {
    const alloc = std.testing.allocator;
    var released: std.atomic.Value(usize) = .init(0);

    var ch = TestChannel.init(alloc, .{
        .max_message_bytes = 1024,
        .max_queued_bytes = 1024 * 1024,
        .max_queued_messages = 1024,
        .initial_capacity = 16,
        .max_idle_capacity = 64,
    });
    defer ch.deinit();

    // 1. Lock-free empty polls before any allocation.
    for (0..10) |_| {
        try std.testing.expectEqual(@as(?TestFrame, null), ch.tryPop());
    }
    try std.testing.expectEqual(@as(u64, 10), ch.stats().empty_fast_polls);
    try std.testing.expectEqual(@as(usize, 0), ch.stats().current_capacity);

    // 2. Sustained wrap-around backlog (10 items live across 200 cycles) never
    //    grows beyond initial_capacity=16 and elides 100% of signals.
    var next_push: u64 = 0;
    var next_pop: u64 = 0;
    for (0..10) |_| {
        try ch.pushOwned(.{ .id = next_push, .bytes = 16, .released_counter = &released });
        next_push += 1;
    }
    for (0..200) |_| {
        const f = ch.tryPop() orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(next_pop, f.id);
        next_pop += 1;
        try ch.pushOwned(.{ .id = next_push, .bytes = 16, .released_counter = &released });
        next_push += 1;
    }
    while (ch.tryPop()) |f| {
        try std.testing.expectEqual(next_pop, f.id);
        next_pop += 1;
    }
    try std.testing.expectEqual(next_push, next_pop);
    const st_steady = ch.stats();
    try std.testing.expectEqual(@as(usize, 16), st_steady.peak_capacity);
    try std.testing.expectEqual(@as(u64, 0), st_steady.signals_sent);
    try std.testing.expectEqual(@as(u64, 210), st_steady.signals_elided);

    // 3. Burst to 200 live messages (capacity grows to 256 > max_idle_capacity=64),
    //    then drain to 0 -> hysteresis shrink reclaims ring back to 16!
    for (0..200) |i| {
        try ch.pushOwned(.{ .id = 1000 + i, .bytes = 32, .released_counter = &released });
    }
    try std.testing.expectEqual(@as(usize, 256), ch.stats().current_capacity);
    for (0..200) |i| {
        const f = ch.tryPop() orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(u64, 1000 + i), f.id);
    }
    const st_shrunk = ch.stats();
    try std.testing.expectEqual(@as(usize, 16), st_shrunk.current_capacity);
    try std.testing.expectEqual(@as(u64, 1), st_shrunk.shrinks);
    try std.testing.expectEqual(@as(usize, 0), released.load(.acquire));
}

test "worker_channel: backpressure limits, close drain-then-stop, and guaranteed release_frame on rejection/deinit (#482 / #1278)" {
    const alloc = std.testing.allocator;
    var released: std.atomic.Value(usize) = .init(0);

    {
        var ch = TestChannel.init(alloc, .{
            .max_message_bytes = 64,
            .max_queued_bytes = 100,
            .max_queued_messages = 3,
            .initial_capacity = 4,
            .max_idle_capacity = 16,
        });
        defer ch.deinit();

        // Oversize rejected & released.
        try std.testing.expectError(error.MessageTooLarge, ch.pushOwned(.{ .id = 1, .bytes = 65, .released_counter = &released }));
        try std.testing.expectEqual(@as(usize, 1), released.load(.acquire));

        // Fill up to max_queued_bytes (40 + 40 = 80; third 40 exceeds 100).
        try ch.pushOwned(.{ .id = 10, .bytes = 40, .released_counter = &released });
        try ch.pushOwned(.{ .id = 11, .bytes = 40, .released_counter = &released });
        try std.testing.expectError(error.QueueFull, ch.pushOwned(.{ .id = 12, .bytes = 40, .released_counter = &released }));
        try std.testing.expectEqual(@as(usize, 2), released.load(.acquire));

        // 20-byte frame fits within both byte (100) and count (3) caps; 4th exceeds count cap.
        try ch.pushOwned(.{ .id = 13, .bytes = 20, .released_counter = &released });
        try std.testing.expectError(error.QueueFull, ch.pushOwned(.{ .id = 14, .bytes = 0, .released_counter = &released }));
        try std.testing.expectEqual(@as(usize, 3), released.load(.acquire));

        // Close: further pushes fail with error.Closed (and release), but queued
        // frames remain drainable; unconsumed frames release on deinit().
        ch.close();
        try std.testing.expectError(error.Closed, ch.pushOwned(.{ .id = 15, .bytes = 1, .released_counter = &released }));
        try std.testing.expectEqual(@as(usize, 4), released.load(.acquire));

        const first = ch.pop(null) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(u64, 10), first.id);
        // Leave frames 11 and 13 unconsumed -> `ch.deinit()` must release both!
    }
    try std.testing.expectEqual(@as(usize, 6), released.load(.acquire));
}

test "worker_channel: multi-producer multi-consumer blocking park/wake, interrupt, and TSan stress (#482 / #502 / #1278)" {
    const alloc = std.testing.allocator;
    var released: std.atomic.Value(usize) = .init(0);

    var ch = TestChannel.init(alloc, .{
        .max_message_bytes = 1024,
        .max_queued_bytes = 1024 * 1024,
        .max_queued_messages = 512,
        .initial_capacity = 16,
        .max_idle_capacity = 64,
    });
    defer ch.deinit();

    // Verify interruptible pop returns immediately when interrupt flag is set.
    var interrupt_flag: std.atomic.Value(u32) = .init(1);
    try std.testing.expectEqual(@as(?TestFrame, null), ch.popInterruptible(5000, &interrupt_flag));
    interrupt_flag.store(0, .release);

    const producers = 2;
    const consumers = 2;
    const per_producer: usize = 200;
    const total_msgs: usize = producers * per_producer;

    var consumed_count: std.atomic.Value(usize) = .init(0);
    var consumed_sum: std.atomic.Value(u64) = .init(0);
    var failed: std.atomic.Value(bool) = .init(false);

    const ProducerCtx = struct {
        ch: *TestChannel,
        pid: usize,
        released: *std.atomic.Value(usize),
        failed: *std.atomic.Value(bool),

        fn run(ctx: *@This()) void {
            for (0..per_producer) |i| {
                const id: u64 = @intCast(ctx.pid * per_producer + i + 1);
                ctx.ch.pushOwned(.{ .id = id, .bytes = 8, .released_counter = ctx.released }) catch {
                    ctx.failed.store(true, .release);
                    return;
                };
                if ((i & 0x1f) == 0) std.Thread.yield() catch {};
            }
        }
    };

    const ConsumerCtx = struct {
        ch: *TestChannel,
        count: *std.atomic.Value(usize),
        sum: *std.atomic.Value(u64),

        fn run(ctx: *@This()) void {
            while (ctx.ch.pop(null)) |frame| {
                _ = ctx.count.fetchAdd(1, .acq_rel);
                _ = ctx.sum.fetchAdd(frame.id, .acq_rel);
            }
        }
    };

    var p_ctxs: [producers]ProducerCtx = undefined;
    var p_threads: [producers]std.Thread = undefined;
    var c_ctxs: [consumers]ConsumerCtx = undefined;
    var c_threads: [consumers]std.Thread = undefined;

    // Start consumers first so they park on the empty channel and exercise
    // waiter-gated condvar wakeups!
    for (0..consumers) |c| {
        c_ctxs[c] = .{ .ch = &ch, .count = &consumed_count, .sum = &consumed_sum };
        c_threads[c] = try std.Thread.spawn(.{}, ConsumerCtx.run, .{&c_ctxs[c]});
    }
    for (0..producers) |p| {
        p_ctxs[p] = .{ .ch = &ch, .pid = p, .released = &released, .failed = &failed };
        p_threads[p] = try std.Thread.spawn(.{}, ProducerCtx.run, .{&p_ctxs[p]});
    }

    for (&p_threads) |t| t.join();
    ch.close();
    for (&c_threads) |t| t.join();

    try std.testing.expect(!failed.load(.acquire));
    try std.testing.expectEqual(total_msgs, consumed_count.load(.acquire));
    const expected_sum: u64 = @as(u64, total_msgs) * (@as(u64, total_msgs) + 1) / 2;
    try std.testing.expectEqual(expected_sum, consumed_sum.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), released.load(.acquire));
}
