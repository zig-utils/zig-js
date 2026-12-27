//! Ragged (soft-handshake) root publication for parallel mid-script GC
//! (issue #1, Phase 7 / M3).
//!
//! Background — why not a stop-the-world barrier. The first attempt at
//! collecting mid-script while multiple mutators run *without* the GIL used a
//! global STW barrier: at a safepoint every mutator blocked until all had
//! arrived, then the collector ran. That deadlocked. A mutator spinning to
//! *acquire* a per-structure lock (e.g. `Object.property_lock`) cannot reach
//! its safepoint, and the thread holding that lock had already blocked at the
//! barrier — so the lock was never released and the barrier never completed
//! (`docs/threads/P7-gc-design.md`). The defect is fundamental to any protocol
//! that blocks a mutator at a point where it may transitively hold a lock.
//!
//! This primitive removes the blocking. The collector *requests* roots; each
//! mutator, at its own safepoint (between bytecodes, where it provably holds no
//! per-structure lock), scans its own native stack + precise VM roots, feeds
//! them to the marker, acknowledges, and **keeps running**. No mutator ever
//! waits for another, so a mutator can always make forward progress to release
//! any lock it holds. Only the collector waits — on a monotonically increasing
//! ack counter that running mutators are guaranteed to advance.
//!
//! Each mutator scans *its own* stack rather than having the collector scan a
//! foreign one: a running thread's stack changes underfoot, so only the owner
//! can scan it soundly without first freezing it (which is the blocking we are
//! avoiding). Threads are considered frozen only while they are actually inside
//! native park code; sync-wait and contended-lock loops still pump tasks and
//! service publication between bounded parks. Frozen peers are handled
//! separately via `Interpreter.gc_parked`, `gc_root_lock`, and `gil.zig`'s park
//! records.
//!
//! Single-collector assumption: cycle ids come from a process-global monotonic
//! counter, so a handshake never reuses an id even across multiple `Context`s
//! sharing this thread's `published` slot.

const std = @import("std");
const builtin = @import("builtin");
const runtime_threads = @import("runtime_threads.zig");

/// Process-global source of unique cycle ids. Starts at 1 so 0 means "no
/// request" / "never published".
var next_cycle: std.atomic.Value(u64) = .init(1);
/// Process-global source of unique RootHandshake instance ids so per-thread
/// publication caches never dereference potentially freed `*const RootHandshake`
/// pointers across sequential `Context` lifetimes (#152).
var next_handshake_id: std.atomic.Value(u64) = .init(1);

fn allocateCycleId() u64 {
    var current = next_cycle.load(.monotonic);
    while (true) {
        const cycle = if (current == 0) 1 else current;
        const next = if (cycle == std.math.maxInt(u64)) 1 else cycle + 1;
        if (next_cycle.cmpxchgWeak(current, next, .monotonic, .monotonic)) |observed| {
            current = observed;
            continue;
        }
        return cycle;
    }
}

fn allocateHandshakeId() u64 {
    var current = next_handshake_id.load(.monotonic);
    while (true) {
        const id = if (current == 0) 1 else current;
        const next = if (id == std.math.maxInt(u64)) 1 else id + 1;
        if (next_handshake_id.cmpxchgWeak(current, next, .monotonic, .monotonic)) |observed| {
            current = observed;
            continue;
        }
        return id;
    }
}

pub const RootHandshake = struct {
    /// Monotonic instance identity (lazily assigned on first use, never reused).
    id: std.atomic.Value(u64) = .init(0),
    /// Cycle id the collector currently wants roots for; 0 when idle.
    /// Kept on its own cache line so mutator ack traffic never invalidates the
    /// read-mostly `request` line polled at every safepoint.
    request: std.atomic.Value(u64) align(std.atomic.cache_line) = .init(0),
    /// Mutators the collector expects to publish for this request.
    expected: std.atomic.Value(u32) = .init(0),
    /// Monotonic per-handshake open sequence (low 32 bits packed into `ack_state`).
    open_seq: std.atomic.Value(u32) = .init(0),
    /// Packed `(open_seq << 32) | ack_count` so stale-cycle acks from a late
    /// mutator can never credit a newly opened cycle.
    ack_state: std.atomic.Value(u64) align(std.atomic.cache_line) = .init(0),
    /// Active mutators currently inside `serviceSafepoint`'s `publish` callback.
    /// `close()` waits for this to drain to 0 so collector state cannot be torn
    /// down while a late mutator is still executing `publish`.
    in_flight_publishers: std.atomic.Value(u32) = .init(0),

    const PublishedEntry = struct {
        handshake_id: u64 = 0,
        cycle: u64 = 0,
    };
    /// Per-thread table of last published cycle per handshake id. Stores only
    /// scalar ids (never raw `*const RootHandshake` pointers), preventing UAF
    /// when earlier `Context`s are destroyed (#152).
    threadlocal var published: [64]PublishedEntry = @splat(.{});

    fn ensureId(self: *RootHandshake) u64 {
        const existing = self.id.load(.acquire);
        if (existing != 0) return existing;
        const fresh = allocateHandshakeId();
        return self.id.cmpxchgStrong(0, fresh, .acq_rel, .acquire) orelse fresh;
    }

    fn hasPublished(self: *const RootHandshake, req: u64) bool {
        const hid = self.id.load(.acquire);
        if (hid == 0) return false;
        for (published) |entry| {
            if (entry.handshake_id == hid and entry.cycle == req) return true;
        }
        return false;
    }

    fn recordPublished(self: *RootHandshake, req: u64) void {
        const hid = self.ensureId();
        var free_slot: ?usize = null;
        for (&published, 0..) |*entry, idx| {
            if (entry.handshake_id == hid) {
                entry.cycle = req;
                return;
            }
            if (free_slot == null and entry.handshake_id == 0) {
                free_slot = idx;
            }
        }
        const slot = free_slot orelse blk: {
            // Evict the entry with the oldest (smallest) monotonic cycle id so
            // an active cycle can never be displaced by stale historical entries.
            var oldest_idx: usize = 0;
            var oldest_cycle: u64 = published[0].cycle;
            for (published[1..], 1..) |entry, idx| {
                if (entry.cycle < oldest_cycle) {
                    oldest_cycle = entry.cycle;
                    oldest_idx = idx;
                }
            }
            break :blk oldest_idx;
        };
        published[slot] = .{ .handshake_id = hid, .cycle = req };
    }

    /// Collector: open a request expecting `expected_mutators` running threads
    /// to publish. Returns the unique cycle id. The `request` store is `release`
    /// so a mutator that acquire-loads it also observes the reset ack_state/expected.
    pub fn open(self: *RootHandshake, expected_mutators: u32) u64 {
        _ = self.ensureId();
        const cycle = allocateCycleId();
        const seq = self.open_seq.fetchAdd(1, .monotonic) +% 1;
        self.ack_state.store(@as(u64, seq) << 32, .monotonic);
        self.expected.store(expected_mutators, .monotonic);
        self.request.store(cycle, .release);
        return cycle;
    }

    /// Mutator at a safepoint: if a fresh request is pending and this thread has
    /// not yet published for it, run `publish(arg)` then acknowledge. Bounded
    /// and non-blocking — returns at once when nothing is pending. The caller
    /// must hold no per-structure lock here (safepoints are between bytecodes).
    ///
    /// The ack CAS is `acq_rel` and `waitForRoots` acquire-loads `ack_state`,
    /// so the collector observes every write `publish` made (the marks) before
    /// it counts the ack, and stale-cycle acks are dropped atomically.
    pub fn serviceSafepoint(self: *RootHandshake, arg: anytype, comptime publish: fn (@TypeOf(arg)) void) void {
        const req = self.request.load(.acquire);
        if (req == 0 or self.hasPublished(req)) return;
        // Dekker StoreLoad pair with `close()` (.seq_cst on both sides): either
        // we observe `request == 0` below, or `close()` observes our increment
        // of `in_flight_publishers` and waits until our `publish` returns (#153).
        _ = self.in_flight_publishers.fetchAdd(1, .seq_cst);
        defer _ = self.in_flight_publishers.fetchSub(1, .release);
        const seq = self.open_seq.load(.acquire);
        if (self.request.load(.seq_cst) != req) return;
        publish(arg);
        self.recordPublished(req);
        var cur = self.ack_state.load(.acquire);
        while ((cur >> 32) == seq) {
            const count: u32 = @truncate(cur);
            const next = (@as(u64, seq) << 32) | @as(u64, count + 1);
            if (self.ack_state.cmpxchgWeak(cur, next, .acq_rel, .acquire)) |actual| {
                cur = actual;
            } else {
                break;
            }
        }
    }

    /// Number of acks recorded for the current open sequence.
    pub fn ackCount(self: *const RootHandshake) u32 {
        const seq = self.open_seq.load(.acquire);
        const state = self.ack_state.load(.acquire);
        if ((state >> 32) != seq) return 0;
        return @truncate(state);
    }

    /// Collector: spin until every expected mutator has published. Sound to spin
    /// because running mutators never block, so they reach their safepoints and
    /// ack; only already-parked mutators (counted out of `expected`) won't, and
    /// their roots are published via the park-record path instead.
    pub fn waitForRoots(self: *const RootHandshake) void {
        const expected_count = self.expected.load(.acquire);
        var blocking = runtime_threads.beginBlocking();
        defer blocking.end();
        var spins: usize = 0;
        while (self.ackCount() < expected_count) : (spins += 1) {
            if ((spins & 0x3f) == 0x3f) std.Thread.yield() catch {} else std.atomic.spinLoopHint();
        }
    }

    /// Whether all expected mutators have published (non-blocking poll).
    pub fn allPublished(self: *const RootHandshake) bool {
        return self.ackCount() >= self.expected.load(.acquire);
    }

    /// Collector: close the request once roots are gathered, waiting for any
    /// in-flight mutator `publish` call to finish before collector state tears down.
    pub fn close(self: *RootHandshake) void {
        // Dekker StoreLoad pair with `serviceSafepoint()` (.seq_cst on both sides).
        self.request.store(0, .seq_cst);
        var spins: usize = 0;
        while (self.in_flight_publishers.load(.seq_cst) != 0) : (spins += 1) {
            if ((spins & 0x3f) == 0x3f) std.Thread.yield() catch {} else std.atomic.spinLoopHint();
        }
    }
};

test "RootHandshake: collector gathers every running mutator's roots without blocking them" {
    // Reproduces the exact hazard the STW barrier deadlocked on: mutators
    // repeatedly take and release a contended structure lock while servicing
    // safepoints. With the ragged handshake the collector must still gather an
    // ack from every mutator — none can be stuck holding the lock, because
    // serviceSafepoint never blocks. TSan-clean proves the publish→ack→observe
    // ordering is race-free.
    if (builtin.single_threaded) return error.SkipZigTest;

    const nworkers = 4;
    const Shared = struct {
        hs: RootHandshake = .{},
        lock: std.atomic.Mutex = .unlocked, // the same spin-lock type as the per-structure locks
        guarded: u64 = 0, // mutated only under `lock`
        published_mask: std.atomic.Value(u32) = .init(0), // bit i set once worker i publishes
        go: std.atomic.Value(bool) = .init(false),
        stop: std.atomic.Value(bool) = .init(false),
    };
    const WorkerCtx = struct {
        s: *Shared,
        idx: usize,
        fn publish(wc: *@This()) void {
            // The mutator's own root-publication work for this cycle.
            _ = wc.s.published_mask.fetchOr(@as(u32, 1) << @intCast(wc.idx), .release);
        }
        fn run(wc: *@This()) void {
            while (!wc.s.go.load(.acquire)) std.atomic.spinLoopHint();
            // Loop until the collector says stop, so every worker is guaranteed
            // to reach safepoints *after* the request is opened.
            while (!wc.s.stop.load(.acquire)) {
                // Contended "mutation" under the structure lock (spin to acquire,
                // exactly as the per-structure locks do).
                while (!wc.s.lock.tryLock()) std.atomic.spinLoopHint();
                wc.s.guarded += 1;
                wc.s.lock.unlock();
                // Safepoint: between mutations, holding no lock.
                wc.s.hs.serviceSafepoint(wc, @This().publish);
            }
        }
    };

    var shared = Shared{};
    var ctxs: [nworkers]WorkerCtx = undefined;
    for (&ctxs, 0..) |*c, i| c.* = .{ .s = &shared, .idx = i };
    var pool: [nworkers]std.Thread = undefined;
    for (&pool, 0..) |*th, i| th.* = try std.Thread.spawn(.{}, WorkerCtx.run, .{&ctxs[i]});

    // Collector: let the workers spin up, open a request, gather all roots.
    shared.go.store(true, .release);
    const cycle = shared.hs.open(nworkers);
    try std.testing.expect(cycle != 0);
    shared.hs.waitForRoots(); // must return — no deadlock despite lock contention
    shared.hs.close();
    shared.stop.store(true, .release);
    for (&pool) |*th| th.join();

    // Every mutator published exactly its own roots; the collector saw them all.
    try std.testing.expectEqual(@as(u32, nworkers), shared.hs.ackCount());
    const all_bits: u32 = (@as(u32, 1) << nworkers) - 1;
    try std.testing.expectEqual(all_bits, shared.published_mask.load(.acquire));
    try std.testing.expect(shared.guarded > 0); // real contended work happened
}

test "RootHandshake: idle safepoints are no-ops and reopened cycles re-collect" {
    // With no open request, serviceSafepoint must do nothing (the common case —
    // a safepoint with no collection pending). After a cycle completes, opening
    // a fresh cycle re-collects from the same thread (distinct cycle id beats
    // the per-thread `published` guard).
    var hs = RootHandshake{};
    var calls: usize = 0;
    const Cb = struct {
        fn publish(p: *usize) void {
            p.* += 1;
        }
    };

    // Idle: no request → no publish.
    hs.serviceSafepoint(&calls, Cb.publish);
    try std.testing.expectEqual(@as(usize, 0), calls);

    // Cycle 1: one publish, idempotent within the cycle.
    _ = hs.open(1);
    hs.serviceSafepoint(&calls, Cb.publish);
    hs.serviceSafepoint(&calls, Cb.publish); // already published this cycle
    try std.testing.expectEqual(@as(usize, 1), calls);
    try std.testing.expect(hs.allPublished());
    hs.close();

    // Idle again.
    hs.serviceSafepoint(&calls, Cb.publish);
    try std.testing.expectEqual(@as(usize, 1), calls);

    // Cycle 2: fresh id → publishes again.
    _ = hs.open(1);
    hs.serviceSafepoint(&calls, Cb.publish);
    try std.testing.expectEqual(@as(usize, 2), calls);
    hs.close();
}

test "RootHandshake: cycle allocation never publishes idle zero" {
    const saved_cycle = next_cycle.load(.acquire);
    defer next_cycle.store(saved_cycle, .release);
    next_cycle.store(std.math.maxInt(u64), .release);

    var hs = RootHandshake{};
    const last = hs.open(0);
    try std.testing.expectEqual(std.math.maxInt(u64), last);
    try std.testing.expectEqual(std.math.maxInt(u64), hs.request.load(.acquire));
    hs.close();

    const wrapped = hs.open(0);
    try std.testing.expectEqual(@as(u64, 1), wrapped);
    try std.testing.expectEqual(@as(u64, 1), hs.request.load(.acquire));
    try std.testing.expect(wrapped != 0);
    hs.close();
}
