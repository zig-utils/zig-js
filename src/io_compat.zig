//! Compatibility shims for `std.Io` primitives that this engine's threading
//! code targets but that are absent from the pinned Zig 0.18-dev std on some
//! checkouts.
//!
//! `std.Io.Condition.waitTimeout` — a timed condition wait — is the one the
//! engine relies on (property/typed-array `Atomics.wait` deadlines, `Thread`
//! join timeouts, worker channel receives, the parallel `Lock` park). The
//! installed std ships `wait`/`waitUncancelable`/`signal`/`broadcast` on
//! `Condition` and a `waitTimeout` on `Io.Event`, but not on `Condition`.
//!
//! `conditionWaitTimeout` reproduces std's own `Condition.waitInner` exactly —
//! it registers in the condition's waiter count so `signal`/`broadcast` will
//! wake it, and consumes a pending signal on wake so a signal can't be stranded
//! — but blocks with `io.futexWaitTimeout` against an absolute deadline and
//! returns `error.Timeout` once that deadline has passed. Spurious futex
//! wakeups re-arm against the same (absolute) deadline rather than being
//! mistaken for a timeout; cancelation surfaces as `error.Canceled`. The mutex
//! is reacquired before returning on every path, matching `Condition.wait`.
//!
//! Swap every `cond.waitTimeout(io, &mutex, timeout)` call site to
//! `io_compat.conditionWaitTimeout(cond, io, &mutex, timeout)`. When a future
//! std restores `Condition.waitTimeout`, this file (and those call sites) can be
//! reverted mechanically.

const std = @import("std");

const Io = std.Io;
const Condition = std.Io.Condition;
const Mutex = std.Io.Mutex;

/// Error set matching what a real `Condition.waitTimeout` returns and what every
/// call site already switches on.
pub const WaitTimeoutError = error{ Timeout, Canceled };

/// Timed `Condition.wait`. See the file header for the rationale.
pub fn conditionWaitTimeout(
    cond: *Condition,
    io: Io,
    mutex: *Mutex,
    timeout: Io.Timeout,
) WaitTimeoutError!void {
    // Resolve to an absolute deadline once, so re-arming after a spurious
    // wakeup never extends the wait. `null` means no deadline (`.none`).
    const deadline: ?Io.Clock.Timestamp = timeout.toTimestamp(io);

    var epoch = cond.epoch.load(.acquire); // ordered before the state load below
    _ = cond.state.fetchAdd(.{ .waiters = 1, .signals = 0 }, .monotonic);

    mutex.unlock(io);
    defer mutex.lockUncancelable(io);

    while (true) {
        const iter_timeout: Io.Timeout = if (deadline) |ts| .{ .deadline = ts } else .none;
        const wait_result = io.futexWaitTimeout(u32, &cond.epoch.raw, epoch, iter_timeout);

        epoch = cond.epoch.load(.acquire);

        // Consume a pending signal first — even on a timed-out/spurious/canceled
        // wake — so a concurrent `signal`/`broadcast` can't strand a signal in
        // the state with no waiter to take it (this also deregisters us).
        {
            var prev_state = cond.state.load(.monotonic);
            while (prev_state.signals > 0) {
                prev_state = cond.state.cmpxchgWeak(prev_state, .{
                    .waiters = prev_state.waiters - 1,
                    .signals = prev_state.signals - 1,
                }, .acquire, .monotonic) orelse return; // took a signal: a real wakeup
            }
        }

        // No signal available: cancelation, deadline, or a spurious wakeup.
        wait_result catch {
            if (deregisterOrConsumeSignal(cond)) return;
            return error.Canceled;
        };

        if (deadline) |ts| {
            const now_ts = Io.Clock.Timestamp.now(io, ts.clock);
            if (ts.compare(.lte, now_ts)) {
                if (deregisterOrConsumeSignal(cond)) return;
                return error.Timeout;
            }
        }
        // Spurious wakeup with time still remaining: loop and re-wait.
    }
}

/// Atomically deregister one waiter from `cond.state`, or consume a racing
/// pending signal so `signals <= waiters` is never violated. Returns `true`
/// when a real signal was consumed (caller should return normally instead of
/// `Timeout`/`Canceled`).
fn deregisterOrConsumeSignal(cond: *Condition) bool {
    var prev_state = cond.state.load(.monotonic);
    while (true) {
        if (prev_state.signals > 0) {
            prev_state = cond.state.cmpxchgWeak(prev_state, .{
                .waiters = prev_state.waiters - 1,
                .signals = prev_state.signals - 1,
            }, .acquire, .monotonic) orelse return true;
        } else {
            prev_state = cond.state.cmpxchgWeak(prev_state, .{
                .waiters = prev_state.waiters - 1,
                .signals = 0,
            }, .monotonic, .monotonic) orelse return false;
        }
    }
}

test "conditionWaitTimeout preserves signals <= waiters across concurrent signal and timeout" {
    const io = std.Io.Threaded.global_single_threaded.io();
    var mutex: Mutex = .init;
    var cond: Condition = .init;

    const State = struct {
        mutex: *Mutex,
        cond: *Condition,
        io: Io,
        ready: std.atomic.Value(bool) = .init(false),
    };
    var shared: State = .{ .mutex = &mutex, .cond = &cond, .io = io };

    // Repeatedly race short timeouts against signals and confirm `signals <= waiters`
    // holds afterward and a subsequent waiter wakes promptly.
    var i: usize = 0;
    while (i < 64) : (i += 1) {
        shared.ready.store(false, .release);
        const notifier = try std.Thread.spawn(.{}, struct {
            fn run(s: *State) void {
                while (!s.ready.load(.acquire)) std.atomic.spinLoopHint();
                s.cond.signal(s.io);
            }
        }.run, .{&shared});
        mutex.lockUncancelable(io);
        shared.ready.store(true, .release);
        _ = conditionWaitTimeout(&cond, io, &mutex, .{ .duration = .{
            .raw = .fromNanoseconds(1_000),
            .clock = .awake,
        } }) catch {};
        mutex.unlock(io);
        notifier.join();
        const st = cond.state.load(.acquire);
        try std.testing.expect(st.signals <= st.waiters);
    }

    // A fresh waiter must still wake on a normal signal (no stranded signal deadlock).
    // Reset `shared.ready` BEFORE spawning `waiter` so `waiter` cannot store
    // `true` before main clears it back to `false` and spins forever.
    shared.ready.store(false, .release);
    var woken = std.atomic.Value(bool).init(false);
    const waiter = try std.Thread.spawn(.{}, struct {
        fn run(s: *State, flag: *std.atomic.Value(bool)) void {
            s.mutex.lockUncancelable(s.io);
            s.ready.store(true, .release);
            conditionWaitTimeout(s.cond, s.io, s.mutex, .{ .duration = .{
                .raw = .fromMilliseconds(2_000),
                .clock = .awake,
            } }) catch {
                s.mutex.unlock(s.io);
                return;
            };
            flag.store(true, .release);
            s.mutex.unlock(s.io);
        }
    }.run, .{ &shared, &woken });
    while (!shared.ready.load(.acquire)) std.atomic.spinLoopHint();
    mutex.lockUncancelable(io);
    cond.signal(io);
    mutex.unlock(io);
    waiter.join();
    try std.testing.expect(woken.load(.acquire));
}
