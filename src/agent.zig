//! Real OS-thread agents for `$262.agent`, plus the blocking `Atomics.wait` /
//! `Atomics.notify` waiter table. Design: docs/threads/P2-agents.md (Phase 2
//! of https://github.com/zig-utils/zig-js/issues/1).
//!
//! Ownership rules (the Phase-2 lifetime contract):
//! - Everything here lives in the process-wide allocator, never in a realm
//!   arena: agent records, source copies, report strings, waiter lists.
//! - The only values that cross an agent boundary are SharedArrayBuffer
//!   storage references (retained per crossing) and report strings (copied
//!   in on `report`, copied out on `takeReport`).
//! - The group mutex guards all Group fields; the waiter mutex guards the
//!   waiter table; neither is ever held while running JS.

const std = @import("std");
const builtin = @import("builtin");
const engine_io = @import("engine_io.zig");
const runtime_threads = @import("runtime_threads.zig");
const io_compat = @import("io_compat.zig");
const shared_buffer = @import("shared_buffer.zig");
const SharedBufferStorage = shared_buffer.SharedBufferStorage;

const alloc = if (builtin.link_libc) std.heap.c_allocator else std.heap.smp_allocator;
const report_queue_reserve_granularity = 64;
const waiter_ticket_reserve_granularity = 16;

pub fn engineIo() std.Io {
    return engine_io.get();
}

// ---- agent group ------------------------------------------------------------

pub const RunFn = *const fn (src: []const u8) void;

pub const Agent = struct {
    thread: ?std.Thread = null,
    start_cancellation: runtime_threads.StartCancellation = .{},
    /// Group-owned copy of the agent script.
    src: []const u8,
    /// Below: guarded by the group mutex.
    done: bool = false,
    acked_gen: u64 = 0,
};

const Group = struct {
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    agents: std.ArrayListUnmanaged(*Agent) = .empty,
    reports: std.ArrayListUnmanaged([]const u8) = .empty,
    reports_head: usize = 0,
    bcast: ?*SharedBufferStorage = null, // holds its own reference while set
    bcast_gen: u64 = 0,
    stopping: std.atomic.Value(bool) = .init(false),
};

var group: Group = .{};
/// Set by start/broadcast/report on the main thread; lets `reset` skip all
/// locking (and the Io bootstrap) for the overwhelmingly common test that
/// never touches agents.
var group_used = std.atomic.Value(bool).init(false);

threadlocal var t_agent: ?*Agent = null;

/// Non-null while the calling thread is a spawned agent.
pub fn currentAgent() ?*Agent {
    return t_agent;
}

/// Whether the calling agent may block in `Atomics.wait`. Spawned `$262.agent`
/// threads always may block; conformance runners set the main realm policy via
/// `Context.TestingOptions.main_can_block`.
pub fn canBlock(main_can_block: bool) bool {
    return t_agent != null or main_can_block;
}

fn nextBroadcastGeneration(current: u64) u64 {
    return if (current == std.math.maxInt(u64)) 1 else current + 1;
}

fn agentNeedsBroadcastAck(a: *const Agent, generation: u64) bool {
    return !a.done and a.acked_gen != generation;
}

/// `$262.agent.start(src)`: spawn the agent thread NOW (it runs `src` in a
/// fresh realm via `run` and typically parks in `receiveBroadcast`). This is
/// the ordering the blocking-wait corpus requires — agents make progress
/// while the main agent blocks or spins.
pub fn start(src: []const u8, run: RunFn) error{OutOfMemory}!void {
    const io = engineIo();
    const a = try alloc.create(Agent);
    errdefer alloc.destroy(a);
    a.* = .{ .src = try alloc.dupe(u8, src) };
    errdefer alloc.free(a.src);
    group.mutex.lockUncancelable(io);
    if (group.stopping.load(.acquire)) {
        group.mutex.unlock(io);
        return error.OutOfMemory;
    }
    group_used.store(true, .release);
    group.agents.append(alloc, a) catch {
        group.mutex.unlock(io);
        return error.OutOfMemory;
    };
    group.mutex.unlock(io);
    // Increment live_agents BEFORE spawning so harvestAsyncInterruptible cannot
    // observe 0 live agents and prematurely abandon Atomics.waitAsync promises
    // while the OS thread is still starting up.
    _ = live_agents.fetchAdd(1, .acq_rel);
    const spawned = runtime_threads.spawnCancelable(
        .test262_agent,
        .{},
        &a.start_cancellation,
        agentMain,
        .{ a, run },
        agentStartCanceled,
        .{a},
    ) catch {
        // Spawn failure: record the agent as already done so broadcast never
        // waits on it (the record stays in the list for reset to free).
        _ = live_agents.fetchSub(1, .acq_rel);
        group.mutex.lockUncancelable(io);
        a.done = true;
        group.cond.broadcast(io);
        group.mutex.unlock(io);
        signalAsyncHarvesters(io);
        return error.OutOfMemory;
    };
    // Publish `a.thread` under `group.mutex` so `reset()` observes the handle
    // without a data race or prematurely freeing `a` (#277).
    group.mutex.lockUncancelable(io);
    a.thread = spawned;
    const cancel_now = group.stopping.load(.acquire);
    group.mutex.unlock(io);
    if (cancel_now) _ = a.start_cancellation.cancel();
}

fn agentMain(a: *Agent, run: RunFn) void {
    t_agent = a;
    run(a.src);
    finishAgent(a);
}

fn agentStartCanceled(a: *Agent) void {
    finishAgent(a);
}

fn finishAgent(a: *Agent) void {
    const io = engineIo();
    _ = live_agents.fetchSub(1, .acq_rel);
    group.mutex.lockUncancelable(io);
    a.done = true;
    group.cond.broadcast(io); // a broadcast rendezvous may be waiting on us
    group.mutex.unlock(io);
    // An async harvester waiting on "some agent might still notify me" must
    // re-evaluate now that this agent is gone.
    signalAsyncHarvesters(io);
}

/// Agent side of `receiveBroadcast`: park until a broadcast generation this
/// agent hasn't seen, then return the storage with one reference for the
/// caller (null when the group is tearing down, or on the main agent).
pub fn parkUntilBroadcast() ?*SharedBufferStorage {
    const a = t_agent orelse return null;
    const io = engineIo();
    group.mutex.lockUncancelable(io);
    defer group.mutex.unlock(io);
    while (group.bcast_gen == a.acked_gen and !group.stopping.load(.acquire)) {
        var blocking = runtime_threads.beginBlocking();
        defer blocking.endWithMutex(&group.mutex, io);
        group.cond.waitUncancelable(io, &group.mutex);
    }
    if (group.stopping.load(.acquire)) return null;
    const s = group.bcast orelse return null;
    a.acked_gen = group.bcast_gen;
    group.cond.broadcast(io); // wake the rendezvous in `broadcast`
    return s.retain();
}

/// Main side of `broadcast(sab)`: publish the storage, wake every parked
/// agent, and block until each live agent has acked this generation (per
/// test262 INTERPRETING.md). A generous cap keeps a wedged agent from
/// hanging the parent forever — the per-test runner timeout is the backstop.
pub fn broadcast(storage: *SharedBufferStorage) void {
    const io = engineIo();
    group.mutex.lockUncancelable(io);
    defer group.mutex.unlock(io);
    group_used.store(true, .release);
    if (group.bcast) |old| old.release();
    group.bcast = storage.retain();
    group.bcast_gen = nextBroadcastGeneration(group.bcast_gen);
    group.cond.broadcast(io);
    var rounds: usize = 0;
    while (!group.stopping.load(.acquire)) {
        var pending: usize = 0;
        for (group.agents.items) |a| {
            if (agentNeedsBroadcastAck(a, group.bcast_gen)) pending += 1;
        }
        if (pending == 0) break;
        {
            var blocking = runtime_threads.beginBlocking();
            defer blocking.endWithMutex(&group.mutex, io);
            io_compat.conditionWaitTimeout(&group.cond, io, &group.mutex, .{ .duration = .{
                .raw = .fromSeconds(10),
                .clock = .awake,
            } }) catch {
                rounds += 1;
                if (rounds >= 2) break; // ~20s of silence: proceed without the ack
            };
        }
    }
}

/// Agent side of `report(msg)`: copy into the group (the agent's arena dies
/// with the agent).
pub fn report(msg: []const u8) void {
    const io = engineIo();
    const copy = alloc.dupe(u8, msg) catch return;
    group.mutex.lockUncancelable(io);
    group_used.store(true, .release);
    const needed = group.reports.items.len + 1;
    if (needed > group.reports.capacity) {
        const extra = report_queue_reserve_granularity;
        group.reports.ensureTotalCapacity(alloc, group.reports.items.len + extra) catch {
            alloc.free(copy);
            group.mutex.unlock(io);
            return;
        };
    }
    group.reports.appendAssumeCapacity(copy);
    group.mutex.unlock(io);
}

/// Main side of `getReport()`: pop the oldest report into `into` (the
/// caller's arena), or null when none is pending.
pub fn takeReport(into: std.mem.Allocator) ?[]const u8 {
    if (!group_used.load(.acquire)) return null;
    const io = engineIo();
    group.mutex.lockUncancelable(io);
    defer group.mutex.unlock(io);
    if (group.reports_head >= group.reports.items.len) {
        compactReportsLocked();
        return null;
    }
    const r = group.reports.items[group.reports_head];
    group.reports_head += 1;
    defer alloc.free(r);
    compactReportsLocked();
    return into.dupe(u8, r) catch null;
}

fn compactReportsLocked() void {
    if (group.reports_head == 0) return;
    if (group.reports_head >= group.reports.items.len) {
        group.reports.clearRetainingCapacity();
        group.reports_head = 0;
        return;
    }
    if (group.reports_head < 32 or group.reports_head * 2 < group.reports.items.len) return;
    const remaining = group.reports.items[group.reports_head..];
    std.mem.copyForwards([]const u8, group.reports.items[0..remaining.len], remaining);
    group.reports.shrinkRetainingCapacity(remaining.len);
    group.reports_head = 0;
}

/// Tear down the group between tests (called when a fresh main realm installs
/// `$262`): stop signal, wake every parked agent and Atomics waiter, join the
/// agent threads, release everything. Terminating joins rely on (a) every
/// blocking point polling `stopping` and (b) the interpreter's step budget;
/// the runner's per-worker timeout is the last line of defense.
pub fn reset() void {
    if (!group_used.load(.acquire)) return;
    const io = engineIo();
    group.mutex.lockUncancelable(io);
    group.stopping.store(true, .release);
    group.cond.broadcast(io);
    group.mutex.unlock(io);
    wakeAllWaiters();

    // Drain agents under `group.mutex` in a loop so any concurrent `start()`
    // that appended right before `stopping` was set finishes publishing
    // `a.thread` before we join and free (#277).
    while (true) {
        var batch: std.ArrayListUnmanaged(*Agent) = .empty;
        defer batch.deinit(alloc);
        group.mutex.lockUncancelable(io);
        var wait_pending_spawn = false;
        var i: usize = 0;
        while (i < group.agents.items.len) {
            const a = group.agents.items[i];
            if (a.thread != null or a.done) {
                batch.append(alloc, a) catch break;
                _ = group.agents.swapRemove(i);
            } else {
                wait_pending_spawn = true;
                i += 1;
            }
        }
        group.mutex.unlock(io);
        for (batch.items) |a| {
            if (a.thread != null) _ = a.start_cancellation.cancel();
        }
        for (batch.items) |a| {
            if (a.thread) |t| {
                var blocking = runtime_threads.beginBlocking();
                defer blocking.end();
                t.join();
            }
            alloc.free(a.src);
            alloc.destroy(a);
        }
        if (batch.items.len == 0 and !wait_pending_spawn) break;
        if (wait_pending_spawn) {
            std.Thread.yield() catch {};
        }
    }

    group.mutex.lockUncancelable(io);
    group.agents.clearAndFree(alloc);
    for (group.reports.items[group.reports_head..]) |r| alloc.free(r);
    group.reports.clearAndFree(alloc);
    group.reports_head = 0;
    if (group.bcast) |s| s.release();
    group.bcast = null;
    group.bcast_gen = 0;
    group.stopping.store(false, .release);
    group_used.store(false, .release);
    group.mutex.unlock(io);
}

// ---- host clock helpers ------------------------------------------------------

/// `$262.agent.sleep(ms)` — really sleep.
pub fn sleepMs(ms: f64) void {
    if (!(ms > 0)) return; // NaN/negative/zero: no wait
    const io = engineIo();
    const capped = @min(ms, 60_000.0); // one test must not outlive the runner watchdog
    var blocking = runtime_threads.beginBlocking();
    defer blocking.end();
    std.Io.sleep(io, .fromMilliseconds(@intFromFloat(capped)), .awake) catch {};
}

test "test262 agent broadcast park publishes blocked runtime state" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    reset();
    defer reset();
    const before = runtime_threads.snapshot().resource(.test262_agent);
    const Body = struct {
        fn run(_: []const u8) void {
            _ = parkUntilBroadcast();
        }
    };
    try start("", Body.run);
    const deadline = std.Io.Timestamp.now(engineIo(), .awake).nanoseconds + 5 * std.time.ns_per_s;
    var parked: ?runtime_threads.ResourceSnapshot = null;
    while (std.Io.Timestamp.now(engineIo(), .awake).nanoseconds < deadline) {
        const current = runtime_threads.snapshot().resource(.test262_agent);
        if (current.blocked == before.blocked + 1) {
            parked = current;
            break;
        }
        std.Thread.yield() catch {};
    }
    const observed = parked orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(before.live + 1, observed.live);
    try std.testing.expectEqual(observed.live, observed.runnable + observed.blocked);
    reset();
    const after = runtime_threads.snapshot().resource(.test262_agent);
    try std.testing.expectEqual(before.live, after.live);
    try std.testing.expectEqual(before.blocked, after.blocked);
    try std.testing.expect(after.block_transitions > before.block_transitions);
    try std.testing.expectEqual(
        after.block_transitions - before.block_transitions,
        after.runnable_transitions - before.runnable_transitions,
    );
}

test "test262 agent cancellation lets reset exit while a start is scheduler-paused" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    reset();
    const previous = runtime_threads.setSchedulerLimits(.{});
    var restored = false;
    defer if (!restored) {
        _ = runtime_threads.setSchedulerLimits(previous);
    };

    const before = runtime_threads.snapshot();
    var start_requested = std.atomic.Value(bool).init(false);
    var agent_created = std.atomic.Value(bool).init(false);
    var reset_requested = std.atomic.Value(bool).init(false);
    var reset_finished = std.atomic.Value(bool).init(false);
    const Owner = struct {
        fn body(_: []const u8) void {}
        fn run(
            start_flag: *std.atomic.Value(bool),
            created_flag: *std.atomic.Value(bool),
            reset_flag: *std.atomic.Value(bool),
            finished_flag: *std.atomic.Value(bool),
        ) void {
            while (!start_flag.load(.acquire)) std.Thread.yield() catch {};
            start("", body) catch return;
            created_flag.store(true, .release);
            while (!reset_flag.load(.acquire)) std.Thread.yield() catch {};
            reset();
            finished_flag.store(true, .release);
        }
    };
    const owner = try std.Thread.spawn(.{}, Owner.run, .{ &start_requested, &agent_created, &reset_requested, &reset_finished });
    var joined = false;
    defer if (!joined) {
        reset_requested.store(true, .release);
        _ = runtime_threads.setSchedulerLimits(previous);
        restored = true;
        owner.join();
        reset();
    };

    _ = runtime_threads.setSchedulerLimits(.{ .max_runnable_threads = 0 });
    start_requested.store(true, .release);
    const io = engineIo();
    const queued_deadline = std.Io.Timestamp.now(io, .awake).nanoseconds + 10 * std.time.ns_per_s;
    while ((!agent_created.load(.acquire) or runtime_threads.snapshot().scheduler.slot_waiters == before.scheduler.slot_waiters) and
        std.Io.Timestamp.now(io, .awake).nanoseconds < queued_deadline)
        std.Thread.yield() catch {};
    try std.testing.expect(agent_created.load(.acquire));
    try std.testing.expectEqual(before.scheduler.slot_waiters + 1, runtime_threads.snapshot().scheduler.slot_waiters);
    reset_requested.store(true, .release);

    const reset_deadline = std.Io.Timestamp.now(io, .awake).nanoseconds + 10 * std.time.ns_per_s;
    while (!reset_finished.load(.acquire) and std.Io.Timestamp.now(io, .awake).nanoseconds < reset_deadline)
        std.Thread.yield() catch {};
    const reset_while_paused = reset_finished.load(.acquire);
    _ = runtime_threads.setSchedulerLimits(previous);
    restored = true;
    owner.join();
    joined = true;
    try std.testing.expect(reset_while_paused);
}

var test_agent_body_runs = std.atomic.Value(u64).init(0);

test "test262 agent cancellation balances repeated queued and running agents" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    reset();
    defer reset();
    const previous = runtime_threads.setSchedulerLimits(.{});
    defer _ = runtime_threads.setSchedulerLimits(previous);
    const before = runtime_threads.snapshot();
    const resource_before = before.resource(.test262_agent);
    const io = engineIo();
    test_agent_body_runs.store(0, .release);
    const Body = struct {
        fn run(_: []const u8) void {
            _ = test_agent_body_runs.fetchAdd(1, .release);
        }
    };

    _ = runtime_threads.setSchedulerLimits(.{ .max_runnable_threads = 0 });
    for (0..8) |iteration| {
        try start("", Body.run);
        const queued_deadline = std.Io.Timestamp.now(io, .awake).nanoseconds + 10 * std.time.ns_per_s;
        while (runtime_threads.snapshot().scheduler.slot_waiters == before.scheduler.slot_waiters and
            std.Io.Timestamp.now(io, .awake).nanoseconds < queued_deadline)
            std.Thread.yield() catch {};
        try std.testing.expectEqual(before.scheduler.slot_waiters + 1, runtime_threads.snapshot().scheduler.slot_waiters);
        reset();

        const after = runtime_threads.snapshot();
        const resource_after = after.resource(.test262_agent);
        try std.testing.expectEqual(resource_before.live, resource_after.live);
        try std.testing.expectEqual(resource_before.runnable, resource_after.runnable);
        try std.testing.expectEqual(resource_before.blocked, resource_after.blocked);
        try std.testing.expectEqual(resource_before.configured_stack_bytes, resource_after.configured_stack_bytes);
        try std.testing.expectEqual(resource_before.start_cancellations + @as(u64, @intCast(iteration)) + 1, resource_after.start_cancellations);
        try std.testing.expectEqual(before.scheduler.slot_waiters, after.scheduler.slot_waiters);
        try std.testing.expectEqual(
            before.scheduler.priority(.foreground).cancellations + @as(u64, @intCast(iteration)) + 1,
            after.scheduler.priority(.foreground).cancellations,
        );
    }
    try std.testing.expectEqual(@as(u64, 0), test_agent_body_runs.load(.acquire));

    _ = runtime_threads.setSchedulerLimits(.{ .max_runnable_threads = 1 });
    const Parked = struct {
        fn run(_: []const u8) void {
            _ = test_agent_body_runs.fetchAdd(1, .release);
            _ = parkUntilBroadcast();
        }
    };
    try start("", Parked.run);
    const parked_deadline = std.Io.Timestamp.now(io, .awake).nanoseconds + 10 * std.time.ns_per_s;
    while (runtime_threads.snapshot().resource(.test262_agent).blocked == resource_before.blocked and
        std.Io.Timestamp.now(io, .awake).nanoseconds < parked_deadline)
        std.Thread.yield() catch {};
    try std.testing.expectEqual(resource_before.blocked + 1, runtime_threads.snapshot().resource(.test262_agent).blocked);
    reset();
    try std.testing.expectEqual(@as(u64, 1), test_agent_body_runs.load(.acquire));

    try start("", Body.run);
    const completed_deadline = std.Io.Timestamp.now(io, .awake).nanoseconds + 10 * std.time.ns_per_s;
    while ((test_agent_body_runs.load(.acquire) != 2 or
        runtime_threads.snapshot().resource(.test262_agent).live != resource_before.live) and
        std.Io.Timestamp.now(io, .awake).nanoseconds < completed_deadline)
        std.Thread.yield() catch {};
    try std.testing.expectEqual(@as(u64, 2), test_agent_body_runs.load(.acquire));
    try std.testing.expectEqual(resource_before.live, runtime_threads.snapshot().resource(.test262_agent).live);
    reset();

    const after_running = runtime_threads.snapshot();
    try std.testing.expectEqual(resource_before.live, after_running.resource(.test262_agent).live);
    try std.testing.expectEqual(resource_before.runnable, after_running.resource(.test262_agent).runnable);
    try std.testing.expectEqual(resource_before.blocked, after_running.resource(.test262_agent).blocked);
    try std.testing.expectEqual(resource_before.start_cancellations + 8, after_running.resource(.test262_agent).start_cancellations);
    try std.testing.expectEqual(before.scheduler.slot_waiters, after_running.scheduler.slot_waiters);
}

var mono_base = std.atomic.Value(i64).init(0);

/// `$262.agent.monotonicNow()` — a monotonic millisecond clock shared by all
/// agents (timeout tests measure spans across agents). Zero-based at first
/// use so values stay small and exact in an f64.
pub fn monotonicNowMs() f64 {
    const io = engineIo();
    const now: i64 = @intCast(std.Io.Timestamp.now(io, .awake).nanoseconds);
    var base = mono_base.load(.monotonic);
    if (base == 0) {
        _ = mono_base.cmpxchgStrong(0, now, .monotonic, .monotonic);
        base = mono_base.load(.monotonic);
    }
    return @floatFromInt(@divTrunc(@max(0, now - base), std.time.ns_per_ms));
}

/// Unix epoch milliseconds from the system wall clock. JavaScript Date uses
/// this clock; agent deadlines continue to use the monotonic clock above.
pub fn wallNowMs() f64 {
    const now: i64 = @intCast(std.Io.Timestamp.now(engineIo(), .real).nanoseconds);
    return @floatFromInt(@divTrunc(now, std.time.ns_per_ms));
}

// ---- Atomics waiter table ----------------------------------------------------
// One FIFO waiter list per (storage, byte offset); the table mutex is the
// spec's per-list "critical section" (re-validate the element under it, then
// park). Tickets live on the waiting thread's stack and are unlinked before
// `wait` returns, so no allocation outlives the waiter.

const WaitKey = struct { storage: *SharedBufferStorage, offset: usize };

const Ticket = struct {
    cond: std.Io.Condition = .init,
    woken: bool = false,
    linked: bool = false,
    /// Async (`Atomics.waitAsync`) tickets are heap-allocated, carry their
    /// owner realm and deadline, and are harvested by the owner's drain loop
    /// rather than parking a thread. Sync tickets live on the waiter's stack.
    is_async: bool = false,
    owner: ?*const anyopaque = null,
    async_id: u64 = 0,
    /// Absolute `.awake`-clock nanoseconds; null waits forever.
    deadline_ns: ?i96 = null,
    interrupt_ctx: ?*anyopaque = null,
    interrupted_fn: ?*const fn (*anyopaque) bool = null,
    interrupted: bool = false,
    stopped: bool = false,
};

const WaiterList = struct {
    tickets: std.ArrayListUnmanaged(*Ticket) = .empty,
};

const WaitKeyHashContext = struct {
    seed: u64,

    pub fn hash(context: @This(), key: WaitKey) u64 {
        var hasher = std.hash.Wyhash.init(context.seed);
        const storage_identity = @intFromPtr(key.storage);
        hasher.update(std.mem.asBytes(&storage_identity));
        hasher.update(std.mem.asBytes(&key.offset));
        return hasher.final();
    }

    pub fn eql(_: @This(), left: WaitKey, right: WaitKey) bool {
        return left.storage == right.storage and left.offset == right.offset;
    }
};

const WaiterIndex = std.HashMapUnmanaged(
    WaitKey,
    *WaiterList,
    WaitKeyHashContext,
    std.hash_map.default_max_load_percentage,
);

/// Per-shard waiter-domain index. Every method is called with its owning
/// `WaiterShard.mutex` held; the context is installed only after the first
/// backing allocation succeeds, and all later operations use that exact context.
const WaiterTable = struct {
    index: WaiterIndex = .empty,
    context: ?WaitKeyHashContext = null,

    fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
        self.index.deinit(allocator);
    }

    fn getOrPutWithContext(
        self: *@This(),
        allocator: std.mem.Allocator,
        key: WaitKey,
        context: WaitKeyHashContext,
    ) std.mem.Allocator.Error!WaiterIndex.GetOrPutResult {
        if (self.context) |installed| {
            std.debug.assert(installed.seed == context.seed);
            return self.index.getOrPutContext(allocator, key, installed);
        }
        const entry = try self.index.getOrPutContext(allocator, key, context);
        self.context = context;
        return entry;
    }

    fn getOrPut(self: *@This(), allocator: std.mem.Allocator, key: WaitKey) std.mem.Allocator.Error!WaiterIndex.GetOrPutResult {
        if (self.context) |context| return self.index.getOrPutContext(allocator, key, context);
        var bytes: [8]u8 = undefined;
        // Algorithmic-complexity resistance is a security boundary: entropy
        // failure follows the existing allocation-failure path, never a fixed
        // clock, address, or constant fallback.
        engineIo().randomSecure(&bytes) catch return error.OutOfMemory;
        return self.getOrPutWithContext(allocator, key, .{ .seed = std.mem.readInt(u64, &bytes, .little) });
    }

    fn get(self: *const @This(), key: WaitKey) ?*WaiterList {
        const context = self.context orelse return null;
        return self.index.getContext(key, context);
    }

    fn remove(self: *@This(), key: WaitKey) bool {
        const context = self.context orelse return false;
        return self.index.removeContext(key, context);
    }

    fn iterator(self: *@This()) WaiterIndex.Iterator {
        return self.index.iterator();
    }

    fn valueIterator(self: *@This()) WaiterIndex.ValueIterator {
        return self.index.valueIterator();
    }

    fn count(self: *const @This()) usize {
        return self.index.count();
    }

    fn capacity(self: *const @This()) usize {
        return self.index.capacity();
    }
};

const num_waiter_shards: usize = 64;

/// Cache-line-isolated shard of the process-wide Atomics/Wasm waiter table
/// (#490 / #482 / #1239). Disjoint `(storage, offset)` wait addresses hash to
/// independent shards and mutexes with zero cross-shard contention or false
/// sharing, while identical addresses always share one shard for exact FIFO
/// linearizability across `wait`, `waitAsync`, and `notify`.
const WaiterShard = struct {
    mutex: std.Io.Mutex align(std.atomic.cache_line) = .init,
    table: WaiterTable = .{},
    /// Recycled empty `WaiterList` (`capacity <= waiter_ticket_reserve_granularity`)
    /// eliminating per-handoff heap `create`/`destroy` churn on ping-pong loops.
    cached_list: ?*WaiterList = null,
    /// Active waiter-domain count currently in `table` (updated under `mutex`
    /// with `.seq_cst` to pair with `entering_waiters` in `notify()`).
    active_lists: std.atomic.Value(usize) = .init(0),
    /// Waiters currently between acquiring `shard.mutex` / reading the target
    /// atomic word and publishing `active_lists >= 1`. Enables the Dekker-fenced
    /// lock-free `notify()` fast path without lost wakeups (#482 / #490 / #1281).
    entering_waiters: std.atomic.Value(usize) = .init(0),
    /// Active async-ticket count currently in `table` (updated under `mutex`).
    async_tickets: std.atomic.Value(usize) = .init(0),
};

var waiter_shards: [num_waiter_shards]WaiterShard = @splat(.{});
/// Dedicated async-harvester wakeup lock & condition. Lock hierarchy: NEVER
/// hold two shard mutexes at once, and NEVER acquire a shard mutex while
/// holding `async_notify_mutex`.
var async_notify_mutex: std.Io.Mutex align(std.atomic.cache_line) = .init;
var async_notify_cond: std.Io.Condition = .init;
var async_epoch = std.atomic.Value(u64).init(0);
var waiters_used: std.atomic.Value(bool) align(std.atomic.cache_line) = .init(false);
/// Agents whose threads are still running — an infinite-deadline async ticket
/// can only ever settle if one of these (or a notify already in flight) exists.
var live_agents: std.atomic.Value(usize) align(std.atomic.cache_line) = .init(0);

fn shardIndex(key: WaitKey) usize {
    const s: u64 = @intFromPtr(key.storage);
    const o: u64 = @intCast(key.offset);
    var h: u64 = ((s >> 4) *% 0x9e37_79b9_7f4a_7c15) ^ (o *% 0xbf58_476d_1ce4_e5b9);
    h ^= h >> 27;
    h *%= 0x94d0_49bb_1331_11eb;
    h ^= h >> 31;
    return @intCast(h & (num_waiter_shards - 1));
}

fn shardForKey(key: WaitKey) *WaiterShard {
    return &waiter_shards[shardIndex(key)];
}

fn signalAsyncHarvesters(io: std.Io) void {
    async_notify_mutex.lockUncancelable(io);
    _ = async_epoch.fetchAdd(1, .release);
    async_notify_cond.broadcast(io);
    async_notify_mutex.unlock(io);
}

fn totalWaiterDomainCount(io: std.Io) usize {
    var total: usize = 0;
    for (&waiter_shards) |*shard| {
        if (shard.active_lists.load(.acquire) == 0) continue;
        shard.mutex.lockUncancelable(io);
        total += shard.table.count();
        shard.mutex.unlock(io);
    }
    return total;
}

/// The waiter list for (storage, offset), created on demand. Caller holds
/// `shard.mutex`. Null on allocation failure.
fn listFor(shard: *WaiterShard, key: WaitKey) ?*WaiterList {
    return listForWithAllocator(shard, key, alloc, false);
}

fn listForWithAllocator(
    shard: *WaiterShard,
    key: WaitKey,
    allocator: std.mem.Allocator,
    allow_cached: bool,
) ?*WaiterList {
    const gop = shard.table.getOrPut(allocator, key) catch return null;
    if (!gop.found_existing) {
        if (allow_cached and shard.cached_list != null) {
            const reused = shard.cached_list.?;
            shard.cached_list = null;
            std.debug.assert(reused.tickets.items.len == 0);
            gop.value_ptr.* = reused;
        } else {
            gop.value_ptr.* = allocator.create(WaiterList) catch {
                _ = shard.table.remove(key);
                return null;
            };
            gop.value_ptr.*.* = .{};
        }
        shard.active_lists.store(shard.table.count(), .seq_cst);
    }
    return gop.value_ptr.*;
}

fn removeListIfEmptyLocked(shard: *WaiterShard, key: WaitKey, list: *WaiterList) void {
    if (list.tickets.items.len != 0) return;
    if (shard.table.remove(key)) {
        shard.active_lists.store(shard.table.count(), .seq_cst);
        if (shard.cached_list == null and list.tickets.capacity <= waiter_ticket_reserve_granularity) {
            shard.cached_list = list;
        } else {
            list.tickets.deinit(alloc);
            alloc.destroy(list);
        }
    }
}

/// Allocation-free batched sweep used after operations that visit multiple
/// lists inside one shard. Collecting up to 32 empty keys per pass avoids
/// O(N^2) iterator restarts during bulk teardown while keeping the map
/// iterator valid.
fn removeEmptyListsLocked(shard: *WaiterShard) void {
    const EmptyEntry = struct { key: WaitKey, list: *WaiterList };
    var batch: [32]EmptyEntry = undefined;
    while (true) {
        var count: usize = 0;
        var it = shard.table.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.*.tickets.items.len == 0) {
                batch[count] = .{ .key = entry.key_ptr.*, .list = entry.value_ptr.* };
                count += 1;
                if (count == batch.len) break;
            }
        }
        if (count == 0) return;
        for (batch[0..count]) |item| removeListIfEmptyLocked(shard, item.key, item.list);
        if (count < batch.len) return;
    }
}

fn reserveTicketsLocked(list: *WaiterList, additional: usize) bool {
    return reserveTicketsWithAllocatorLocked(list, additional, alloc);
}

fn reserveTicketsWithAllocatorLocked(list: *WaiterList, additional: usize, allocator: std.mem.Allocator) bool {
    if (additional == 0) return true;
    const spare = list.tickets.capacity - list.tickets.items.len;
    if (spare >= additional) return true;
    const extra = @max(additional, waiter_ticket_reserve_granularity);
    list.tickets.ensureTotalCapacity(allocator, list.tickets.items.len + extra) catch return false;
    return true;
}

fn appendTicketLocked(shard: *WaiterShard, list: *WaiterList, ticket: *Ticket) bool {
    if (!reserveTicketsLocked(list, 1)) return false;
    list.tickets.appendAssumeCapacity(ticket);
    if (ticket.is_async) _ = shard.async_tickets.fetchAdd(1, .release);
    return true;
}

pub const WaitOutcome = enum { ok, not_equal, timed_out, interrupted };

pub const WaitInterrupt = struct {
    ctx: *anyopaque,
    is_interrupted: *const fn (*anyopaque) bool,
};

/// Blocking `Atomics.wait` core. `T` is i32 or i64; `offset` is the element's
/// byte offset into the storage; `timeout_ns` null means wait forever.
pub fn wait(storage: *SharedBufferStorage, offset: usize, comptime T: type, expected: T, timeout_ns: ?u64) WaitOutcome {
    return waitInterruptible(storage, offset, T, expected, timeout_ns, null);
}

/// Blocking wait with an optional host-owned cancellation predicate. The host
/// calls `interruptWaiters` after publishing its stop word; no polling or
/// fixed wake interval is needed, and unrelated waiter domains stay asleep.
pub fn waitInterruptible(storage: *SharedBufferStorage, offset: usize, comptime T: type, expected: T, timeout_ns: ?u64, interrupt: ?WaitInterrupt) WaitOutcome {
    // Lock-free fast `.not_equal` check (#482 / #490 / #1281): if the target
    // cell already differs from `expected`, linearize immediately without
    // acquiring `shard.mutex`.
    const p: *T = @ptrCast(@alignCast(storage.slab + offset));
    if (@atomicLoad(T, p, .seq_cst) != expected) return .not_equal;

    const io = engineIo();
    if (!waiters_used.load(.seq_cst)) waiters_used.store(true, .seq_cst);
    const key = WaitKey{ .storage = storage, .offset = offset };
    const shard = shardForKey(key);
    shard.mutex.lockUncancelable(io);
    // Dekker Store-Load fence (#1281): publish `entering_waiters += 1`
    // (`.seq_cst`) BEFORE re-reading `p` (`.seq_cst`), and release it ONLY
    // AFTER `active_lists >= 1` is published (or on early return).
    _ = shard.entering_waiters.fetchAdd(1, .seq_cst);
    var entering = true;
    defer if (entering) {
        _ = shard.entering_waiters.fetchSub(1, .seq_cst);
    };
    // The spec's critical section: re-read the element after taking the shard
    // lock so a notify between the caller's load and our park can't be lost.
    if (@atomicLoad(T, p, .seq_cst) != expected) {
        shard.mutex.unlock(io);
        return .not_equal;
    }
    if (interrupt) |i| if (i.is_interrupted(i.ctx)) {
        shard.mutex.unlock(io);
        return .interrupted;
    };
    if (group.stopping.load(.seq_cst)) {
        shard.mutex.unlock(io);
        return .timed_out;
    }
    // ECMA-262 25.4.12 DoWait: timeout == 0 immediately returns "timed-out"
    // after verifying `*p == expected`, without enqueuing a waiter ticket (#275).
    if (timeout_ns) |ns| if (ns == 0) {
        shard.mutex.unlock(io);
        return .timed_out;
    };
    const list = listForWithAllocator(shard, key, alloc, true) orelse {
        shard.mutex.unlock(io);
        return .timed_out;
    };
    var ticket = Ticket{
        .interrupt_ctx = if (interrupt) |i| i.ctx else null,
        .interrupted_fn = if (interrupt) |i| i.is_interrupted else null,
    };
    if (!appendTicketLocked(shard, list, &ticket)) {
        removeListIfEmptyLocked(shard, key, list);
        shard.mutex.unlock(io);
        return .timed_out;
    }
    ticket.linked = true;
    // `active_lists` is now >= 1 (`.seq_cst` published by `listForWithAllocator`);
    // release `entering_waiters` before parking so empty-shard notifies remain fast.
    entering = false;
    _ = shard.entering_waiters.fetchSub(1, .seq_cst);
    const deadline: std.Io.Timeout = if (timeout_ns) |ns| (std.Io.Timeout{ .duration = .{
        .raw = .fromNanoseconds(ns),
        .clock = .awake,
    } }).toDeadline(io) else .none;
    var outcome: WaitOutcome = .ok;
    while (!ticket.woken) {
        if (interrupt) |i| if (i.is_interrupted(i.ctx)) {
            outcome = .interrupted;
            break;
        };
        if (group.stopping.load(.seq_cst)) {
            outcome = .timed_out;
            break;
        }
        {
            var blocking = runtime_threads.beginBlocking();
            defer blocking.endWithMutex(&shard.mutex, io);
            io_compat.conditionWaitTimeout(&ticket.cond, io, &shard.mutex, deadline) catch |err| switch (err) {
                error.Timeout => {
                    if (!ticket.woken) outcome = .timed_out;
                    break;
                },
                error.Canceled => continue,
            };
        }
    }
    // `blocking.endWithMutex` can release and reacquire `shard.mutex` after
    // `error.Timeout` sets `outcome = .timed_out`; if a racing `notify()`
    // consumed this ticket in that window (already counting it toward its
    // return value), observe the wakeup as `.ok` rather than `.timed_out`.
    // Teardown via `wakeAllWaiters()` marks `ticket.stopped = true` and must
    // still report `.timed_out`.
    if (ticket.stopped) {
        outcome = .timed_out;
    } else if (ticket.woken and !ticket.interrupted) {
        outcome = .ok;
    }
    // Unlink before returning — unless notify/teardown already unlinked the
    // stack ticket before signaling us.
    if (ticket.linked) {
        unlinkTicket(list, &ticket);
        removeListIfEmptyLocked(shard, key, list);
    }
    shard.mutex.unlock(io);
    return if (ticket.interrupted) .interrupted else outcome;
}

fn unlinkTicket(list: *WaiterList, ticket: *Ticket) void {
    var removed = false;
    var write: usize = 0;
    for (list.tickets.items, 0..) |t, read| {
        if (t == ticket) {
            removed = true;
            continue;
        }
        if (write != read) list.tickets.items[write] = t;
        write += 1;
    }
    if (removed) {
        ticket.linked = false;
        list.tickets.shrinkRetainingCapacity(write);
    }
}

/// `Atomics.notify` core: wake up to `count` FIFO waiters (sync and async
/// alike, in list order); returns the number actually woken.
pub fn notify(storage: *SharedBufferStorage, offset: usize, count: usize) usize {
    if (count == 0) return 0;
    if (!waiters_used.load(.seq_cst)) return 0;
    const key = WaitKey{ .storage = storage, .offset = offset };
    const shard = shardForKey(key);
    // Dekker-fenced lock-free fast path (#482 / #490 / #1281): when zero
    // waiters are entering this shard and zero waiter lists are active on it,
    // return 0 without acquiring `shard.mutex`.
    if (shard.entering_waiters.load(.seq_cst) == 0 and shard.active_lists.load(.seq_cst) == 0) return 0;
    const io = engineIo();
    const now = std.Io.Timestamp.now(io, .awake).nanoseconds;
    var n: usize = 0;
    var any_async = false;
    {
        shard.mutex.lockUncancelable(io);
        defer shard.mutex.unlock(io);
        const list = shard.table.get(key) orelse return 0;
        var write: usize = 0;
        for (list.tickets.items, 0..) |t, read| {
            var keep = true;
            // Skip already-expired async tickets so they neither consume `count`
            // nor resolve `"ok"` instead of `"timed-out"` (#276).
            const expired_async = t.is_async and t.deadline_ns != null and t.deadline_ns.? <= now;
            if (n < count and !t.woken and !expired_async) {
                t.woken = true;
                if (t.is_async) {
                    any_async = true;
                } else {
                    t.linked = false;
                    t.cond.signal(io);
                    keep = false;
                }
                n += 1;
            }
            if (keep) {
                if (write != read) list.tickets.items[write] = t;
                write += 1;
            }
        }
        if (write != list.tickets.items.len) list.tickets.shrinkRetainingCapacity(write);
        removeListIfEmptyLocked(shard, key, list);
    }
    if (any_async) signalAsyncHarvesters(io);
    return n;
}

/// Wake only waiters whose host-published interruption predicate is true.
/// Called after Worker/Context termination stores its stop word.
pub fn interruptWaiters() void {
    const io = engineIo();
    for (&waiter_shards) |*shard| {
        // A waiter can have read the old stop word under this mutex without
        // publishing its first list yet. Even on an empty shard, synchronize
        // with registration so either we see its ticket or it sees the stop.
        shard.mutex.lockUncancelable(io);
        defer shard.mutex.unlock(io);
        if (shard.table.count() == 0) continue;
        var it = shard.table.valueIterator();
        while (it.next()) |list_ptr| {
            const list = list_ptr.*;
            var write: usize = 0;
            for (list.tickets.items, 0..) |ticket, read| {
                var keep = true;
                if (!ticket.woken and ticket.interrupted_fn != null and
                    ticket.interrupted_fn.?(ticket.interrupt_ctx.?))
                {
                    ticket.interrupted = true;
                    ticket.woken = true;
                    if (!ticket.is_async) {
                        ticket.linked = false;
                        ticket.cond.signal(io);
                        keep = false;
                    }
                }
                if (keep) {
                    if (write != read) list.tickets.items[write] = ticket;
                    write += 1;
                }
            }
            if (write != list.tickets.items.len) list.tickets.shrinkRetainingCapacity(write);
        }
        removeEmptyListsLocked(shard);
    }
    // Async harvesters park on the table-wide condition rather than a ticket
    // condition. The caller has already release-published its stop word.
    signalAsyncHarvesters(io);
}

// ---- Atomics.waitAsync ------------------------------------------------------
// An async ticket parks no thread: it sits in the same FIFO list (so notify
// ordering across wait/waitAsync is the spec's), and the owning realm's drain
// loop harvests settlements (notify or deadline) and resolves the promises.

pub const AsyncEnqueue = union(enum) { not_equal, timed_out, enqueued: u64 };
pub const Settled = struct { id: u64, outcome: WaitOutcome };

var async_id_counter = std.atomic.Value(u64).init(1);
var async_id_wrapped = std.atomic.Value(bool).init(false);

fn asyncIdInUseOnShardLocked(shard: *WaiterShard, id: u64) bool {
    var it = shard.table.valueIterator();
    while (it.next()) |listp| {
        for (listp.*.tickets.items) |t| {
            if (t.is_async and t.async_id == id) return true;
        }
    }
    return false;
}

fn asyncIdInUseAnyShardUnlocked(io: std.Io, id: u64) bool {
    for (&waiter_shards) |*shard| {
        if (shard.async_tickets.load(.acquire) == 0) continue;
        shard.mutex.lockUncancelable(io);
        const used = asyncIdInUseOnShardLocked(shard, id);
        shard.mutex.unlock(io);
        if (used) return true;
    }
    return false;
}

fn nextAsyncWaiterIdLocked(held_shard: *WaiterShard) u64 {
    while (true) {
        const id = async_id_counter.fetchAdd(1, .monotonic);
        if (id == std.math.maxInt(u64)) async_id_wrapped.store(true, .monotonic);
        if (id == 0) {
            async_id_wrapped.store(true, .monotonic);
            continue;
        }
        // Before 64-bit counter wraparound, every non-zero counter value is
        // globally unique without scanning the waiter table under lock.
        if (!async_id_wrapped.load(.monotonic) or !asyncIdInUseOnShardLocked(held_shard, id)) return id;
    }
}

fn nextAsyncWaiterIdUnlocked(io: std.Io) u64 {
    while (true) {
        const id = async_id_counter.fetchAdd(1, .monotonic);
        if (id == std.math.maxInt(u64)) async_id_wrapped.store(true, .monotonic);
        if (id == 0) {
            async_id_wrapped.store(true, .monotonic);
            continue;
        }
        if (!async_id_wrapped.load(.monotonic) or !asyncIdInUseAnyShardUnlocked(io, id)) return id;
    }
}

pub const AsyncWaitCheck = enum { not_equal, timed_out, pending };

fn asyncWaitCheckLocked(storage: *SharedBufferStorage, offset: usize, comptime T: type, expected: T, timeout_ns: ?u64) AsyncWaitCheck {
    const p: *T = @ptrCast(@alignCast(storage.slab + offset));
    if (@atomicLoad(T, p, .seq_cst) != expected) return .not_equal;
    if (timeout_ns) |ns| if (ns == 0) return .timed_out;
    if (group.stopping.load(.acquire)) return .timed_out;
    return .pending;
}

/// Avoid preparing an asynchronous capability for DoWait's synchronous exits.
/// A pending result is only a probe: enqueue rechecks inside the same critical
/// section that publishes the ticket, after the engine prepares its ownership.
pub fn checkAsyncWait(storage: *SharedBufferStorage, offset: usize, comptime T: type, expected: T, timeout_ns: ?u64) AsyncWaitCheck {
    return asyncWaitCheckLocked(storage, offset, T, expected, timeout_ns);
}

/// Register an async waiter. `owner` identifies the realm that will harvest
/// it (a stable pointer for the realm's lifetime). Returns `not_equal` /
/// `timed_out` for the spec's synchronous early-outs.
pub fn waitAsyncEnqueue(storage: *SharedBufferStorage, offset: usize, comptime T: type, expected: T, timeout_ns: ?u64, owner: *const anyopaque) error{OutOfMemory}!AsyncEnqueue {
    return waitAsyncEnqueueImpl(storage, offset, T, expected, timeout_ns, owner, alloc, true);
}

/// The allocator wraps `alloc`; admitted metadata is freed by its native owner.
fn waitAsyncEnqueueWithAllocator(storage: *SharedBufferStorage, offset: usize, comptime T: type, expected: T, timeout_ns: ?u64, owner: *const anyopaque, allocator: std.mem.Allocator) error{OutOfMemory}!AsyncEnqueue {
    return waitAsyncEnqueueImpl(storage, offset, T, expected, timeout_ns, owner, allocator, false);
}

fn waitAsyncEnqueueImpl(storage: *SharedBufferStorage, offset: usize, comptime T: type, expected: T, timeout_ns: ?u64, owner: *const anyopaque, allocator: std.mem.Allocator, use_cached: bool) error{OutOfMemory}!AsyncEnqueue {
    const io = engineIo();
    if (!waiters_used.load(.seq_cst)) waiters_used.store(true, .seq_cst);
    // If 64-bit wraparound ever occurred, resolve a globally unique ID before taking `shard.mutex`.
    const pre_id: ?u64 = if (async_id_wrapped.load(.monotonic)) nextAsyncWaiterIdUnlocked(io) else null;
    const key = WaitKey{ .storage = storage, .offset = offset };
    const shard = shardForKey(key);
    shard.mutex.lockUncancelable(io);
    defer shard.mutex.unlock(io);
    _ = shard.entering_waiters.fetchAdd(1, .seq_cst);
    defer _ = shard.entering_waiters.fetchSub(1, .seq_cst);
    switch (asyncWaitCheckLocked(storage, offset, T, expected, timeout_ns)) {
        .not_equal => return .not_equal,
        .timed_out => return .timed_out,
        .pending => {},
    }
    const list = listForWithAllocator(shard, key, allocator, use_cached) orelse return error.OutOfMemory;
    errdefer removeListIfEmptyLocked(shard, key, list);
    const t = try allocator.create(Ticket);
    errdefer allocator.destroy(t);
    const id = pre_id orelse nextAsyncWaiterIdLocked(shard);
    const now = std.Io.Timestamp.now(io, .awake).nanoseconds;
    t.* = .{
        .linked = true,
        .is_async = true,
        .owner = owner,
        .async_id = id,
        .deadline_ns = if (timeout_ns) |ns| now + ns else null,
    };
    if (!reserveTicketsWithAllocatorLocked(list, 1, allocator)) return error.OutOfMemory;
    list.tickets.appendAssumeCapacity(t);
    _ = shard.async_tickets.fetchAdd(1, .release);
    return .{ .enqueued = id };
}

/// Block until at least one of `owner`'s async tickets settles (woken by a
/// notify, deadline passed, or group teardown), collect all currently-settled
/// ones into `out`, and return the count. Returns 0 when the owner has no
/// outstanding tickets — or when none can ever settle (every remaining ticket
/// has an infinite deadline and no agent thread is alive to notify it; the
/// owner should then `abandonAsync` and leave those promises pending).
pub fn harvestAsync(owner: *const anyopaque, out: []Settled) usize {
    return harvestAsyncInterruptible(owner, out, false, null);
}

/// A spawned shared-realm Thread that returns a waitAsync-derived Promise must
/// keep its infinite native ticket live until a peer notifies it or the owning
/// Context requests termination. Ordinary host checkpoints pass false and keep
/// the existing host prerogative to abandon an otherwise unsettleable Promise.
pub fn harvestAsyncInterruptible(
    owner: *const anyopaque,
    out: []Settled,
    wait_for_infinite: bool,
    interrupt: ?WaitInterrupt,
) usize {
    if (!waiters_used.load(.acquire)) return 0;
    const io = engineIo();
    while (true) {
        // Snapshot the async epoch BEFORE scanning shards so any notify or
        // interruption that lands while we scan prevents a missed wakeup.
        const start_epoch = async_epoch.load(.acquire);
        const now = std.Io.Timestamp.now(io, .awake).nanoseconds;
        var n: usize = 0;
        var outstanding: usize = 0;
        var nearest: ?i96 = null;
        for (&waiter_shards) |*shard| {
            if (shard.async_tickets.load(.acquire) == 0) continue;
            shard.mutex.lockUncancelable(io);
            defer shard.mutex.unlock(io);
            var removed_async: usize = 0;
            var it = shard.table.valueIterator();
            while (it.next()) |listp| {
                const list = listp.*;
                var write: usize = 0;
                for (list.tickets.items, 0..) |t, read| {
                    var keep = true;
                    if (t.is_async and t.owner == owner) {
                        const expired = t.deadline_ns != null and t.deadline_ns.? <= now;
                        if ((t.woken or expired or group.stopping.load(.acquire)) and n < out.len) {
                            out[n] = .{ .id = t.async_id, .outcome = if (t.woken) .ok else .timed_out };
                            n += 1;
                            t.linked = false;
                            alloc.destroy(t);
                            removed_async += 1;
                            keep = false;
                        } else {
                            outstanding += 1;
                            if (t.deadline_ns) |d| nearest = if (nearest) |m| @min(m, d) else d;
                        }
                    }
                    if (keep) {
                        if (write != read) list.tickets.items[write] = t;
                        write += 1;
                    }
                }
                if (write != list.tickets.items.len) list.tickets.shrinkRetainingCapacity(write);
            }
            if (removed_async > 0) _ = shard.async_tickets.fetchSub(removed_async, .release);
            removeEmptyListsLocked(shard);
        }
        if (n > 0 or outstanding == 0) return n;
        if (interrupt) |i| if (i.is_interrupted(i.ctx)) return 0;
        if (!wait_for_infinite and !group.stopping.load(.acquire) and nearest == null and live_agents.load(.acquire) == 0) return 0;
        const wait_timeout: std.Io.Timeout = if (nearest) |d| .{ .duration = .{
            .raw = .fromNanoseconds(@intCast(@max(1, d - now))),
            .clock = .awake,
        } } else .none;
        async_notify_mutex.lockUncancelable(io);
        if (async_epoch.load(.acquire) == start_epoch and
            !group.stopping.load(.acquire) and
            (interrupt == null or !interrupt.?.is_interrupted(interrupt.?.ctx)))
        {
            var blocking = runtime_threads.beginBlocking();
            defer blocking.endWithMutex(&async_notify_mutex, io);
            io_compat.conditionWaitTimeout(&async_notify_cond, io, &async_notify_mutex, wait_timeout) catch {};
        }
        async_notify_mutex.unlock(io);
    }
}

/// Drop every async ticket belonging to `owner` (its realm is done; the
/// promises stay forever pending — the host's prerogative for unsettleable
/// waits).
pub fn abandonAsync(owner: *const anyopaque) void {
    if (!waiters_used.load(.acquire)) return;
    const io = engineIo();
    for (&waiter_shards) |*shard| {
        if (shard.async_tickets.load(.acquire) == 0) continue;
        shard.mutex.lockUncancelable(io);
        defer shard.mutex.unlock(io);
        var removed_async: usize = 0;
        var it = shard.table.valueIterator();
        while (it.next()) |listp| {
            const list = listp.*;
            var write: usize = 0;
            for (list.tickets.items, 0..) |t, read| {
                var keep = true;
                if (t.is_async and t.owner == owner) {
                    t.linked = false;
                    alloc.destroy(t);
                    removed_async += 1;
                    keep = false;
                }
                if (keep) {
                    if (write != read) list.tickets.items[write] = t;
                    write += 1;
                }
            }
            if (write != list.tickets.items.len) list.tickets.shrinkRetainingCapacity(write);
        }
        if (removed_async > 0) _ = shard.async_tickets.fetchSub(removed_async, .release);
        removeEmptyListsLocked(shard);
    }
}

/// Teardown helper: wake every parked sync waiter (they observe
/// `group.stopping`) and poke async harvesters (they collect under the same
/// flag).
fn wakeAllWaiters() void {
    const io = engineIo();
    for (&waiter_shards) |*shard| {
        // Pair group.stopping with registration just as in interruptWaiters.
        shard.mutex.lockUncancelable(io);
        defer shard.mutex.unlock(io);
        if (shard.table.count() == 0) continue;
        var it = shard.table.valueIterator();
        while (it.next()) |list| {
            var write: usize = 0;
            for (list.*.tickets.items, 0..) |t, read| {
                if (t.is_async) {
                    if (write != read) list.*.tickets.items[write] = t;
                    write += 1;
                    continue; // harvest sees group.stopping
                }
                t.woken = true;
                t.stopped = true;
                t.linked = false;
                t.cond.signal(io);
            }
            if (write != list.*.tickets.items.len) list.*.tickets.shrinkRetainingCapacity(write);
        }
        removeEmptyListsLocked(shard);
    }
    signalAsyncHarvesters(io);
}

test "waiter table disperses legacy collisions and publishes context atomically" {
    const storage = try SharedBufferStorage.create(8, null);
    defer storage.release();
    const target_mask: u64 = 1023;
    const collision_count: usize = 32;
    const legacy_context = std.hash_map.AutoContext(WaitKey){};
    var keys: [collision_count]WaitKey = undefined;
    var found: usize = 0;
    var offset: usize = 0;
    while (found != keys.len) : (offset += @sizeOf(i64)) {
        const key = WaitKey{ .storage = storage, .offset = offset };
        if ((legacy_context.hash(key) & target_mask) != 0) continue;
        keys[found] = key;
        found += 1;
    }

    const keyed_context = WaitKeyHashContext{ .seed = 0x5741_4954_4552_0001 };
    var occupied: [target_mask + 1]bool = @splat(false);
    var occupied_count: usize = 0;
    var list = WaiterList{};
    var table = WaiterTable{};
    defer table.deinit(std.testing.allocator);
    for (keys) |key| {
        try std.testing.expectEqual(@as(u64, 0), legacy_context.hash(key) & target_mask);
        const bucket = keyed_context.hash(key) & target_mask;
        if (!occupied[bucket]) {
            occupied[bucket] = true;
            occupied_count += 1;
        }
        const entry = try table.getOrPutWithContext(std.testing.allocator, key, keyed_context);
        try std.testing.expect(!entry.found_existing);
        entry.value_ptr.* = &list;
    }
    try std.testing.expect(occupied_count > collision_count / 2);
    try std.testing.expectEqual(collision_count, table.count());
    for (keys) |key| try std.testing.expect(table.get(key) == &list);
    for (keys) |key| try std.testing.expect(table.remove(key));
    try std.testing.expectEqual(@as(usize, 0), table.count());
    try std.testing.expectEqual(keyed_context.seed, table.context.?.seed);

    var unavailable: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = 0 });
    var failed = WaiterTable{};
    defer failed.deinit(std.testing.allocator);
    try std.testing.expectError(
        error.OutOfMemory,
        failed.getOrPutWithContext(unavailable.allocator(), keys[0], keyed_context),
    );
    try std.testing.expect(failed.context == null);
    try std.testing.expectEqual(@as(usize, 0), failed.count());
    try std.testing.expectEqual(@as(usize, 0), failed.capacity());

    const retried = try failed.getOrPutWithContext(std.testing.allocator, keys[0], keyed_context);
    retried.value_ptr.* = &list;
    try std.testing.expect(failed.get(keys[0]) == &list);
    try std.testing.expectEqual(@as(usize, 1), failed.count());
}

test "waiter table: wait blocks until notify; not-equal early-out" {
    const s = try SharedBufferStorage.create(8, null);
    defer s.release();
    const p: *i32 = @ptrCast(@alignCast(s.slab));
    @atomicStore(i32, p, 7, .seq_cst);

    // Mismatch never blocks.
    try std.testing.expectEqual(WaitOutcome.not_equal, wait(s, 0, i32, 8, null));
    // Timeout path.
    try std.testing.expectEqual(WaitOutcome.timed_out, wait(s, 0, i32, 7, 5 * std.time.ns_per_ms));

    const Waker = struct {
        fn run(storage: *SharedBufferStorage) void {
            // Poll until the waiter is parked, then notify it.
            const io = engineIo();
            var woken: usize = 0;
            while (woken == 0) {
                std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
                woken = notify(storage, 0, 1);
            }
        }
    };
    const t = try std.Thread.spawn(.{}, Waker.run, .{s});
    try std.testing.expectEqual(WaitOutcome.ok, wait(s, 0, i32, 7, 2 * std.time.ns_per_s));
    t.join();
}

test "waiter table host interruption cannot pass a waiter entering an empty shard" {
    const storage = try SharedBufferStorage.create(8, null);
    defer storage.release();
    @atomicStore(i32, @as(*i32, @ptrCast(@alignCast(storage.slab))), 0, .seq_cst);
    const Race = struct {
        shard: *WaiterShard,
        checked: std.atomic.Value(bool) = .init(false),
        stop: std.atomic.Value(bool) = .init(false),
        finished: std.atomic.Value(bool) = .init(false),

        fn check(raw: *anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.stop.load(.acquire)) return true;
            // Freeze the first predicate read under the shard lock. Let the
            // stop scan either contend on that lock or miss the waiter.
            self.checked.store(true, .release);
            while (!self.finished.load(.acquire) and self.shard.mutex.state.load(.acquire) != .contended)
                std.Thread.yield() catch {};
            return false;
        }

        fn terminate(self: *@This()) void {
            while (!self.checked.load(.acquire)) std.Thread.yield() catch {};
            self.stop.store(true, .release);
            interruptWaiters();
            self.finished.store(true, .release);
        }
    };
    var race = Race{ .shard = shardForKey(.{ .storage = storage, .offset = 0 }) };
    try std.testing.expectEqual(@as(usize, 0), race.shard.active_lists.load(.acquire));
    const thread = try std.Thread.spawn(.{}, Race.terminate, .{&race});
    const outcome = waitInterruptible(storage, 0, i32, 0, std.time.ns_per_s, .{
        .ctx = &race,
        .is_interrupted = Race.check,
    });
    thread.join();
    try std.testing.expectEqual(WaitOutcome.interrupted, outcome);
    try std.testing.expectEqual(@as(usize, 0), race.shard.active_lists.load(.acquire));
}

test "waiter table host interruption unlinks a blocking ticket" {
    const storage = try SharedBufferStorage.create(8, null);
    defer storage.release();
    const word: *i32 = @ptrCast(@alignCast(storage.slab));
    @atomicStore(i32, word, 0, .seq_cst);
    var stop = std.atomic.Value(bool).init(false);
    var outcome: WaitOutcome = .timed_out;
    const interrupted = struct {
        fn check(raw: *anyopaque) bool {
            const flag: *std.atomic.Value(bool) = @ptrCast(@alignCast(raw));
            return flag.load(.acquire);
        }
    }.check;
    const Worker = struct {
        fn run(s: *SharedBufferStorage, flag: *std.atomic.Value(bool), result: *WaitOutcome, callback: *const fn (*anyopaque) bool) void {
            result.* = waitInterruptible(s, 0, i32, 0, std.time.ns_per_s, .{
                .ctx = @ptrCast(flag),
                .is_interrupted = callback,
            });
        }
    };
    const thread = try std.Thread.spawn(.{}, Worker.run, .{ storage, &stop, &outcome, interrupted });
    const key = WaitKey{ .storage = storage, .offset = 0 };
    const shard = shardForKey(key);
    var attempts: usize = 0;
    while (attempts < 100_000) : (attempts += 1) {
        shard.mutex.lockUncancelable(engineIo());
        const queued = if (shard.table.get(key)) |list| list.tickets.items.len == 1 else false;
        shard.mutex.unlock(engineIo());
        if (queued) break;
        std.Thread.yield() catch {};
    }
    stop.store(true, .release);
    interruptWaiters();
    thread.join();
    try std.testing.expectEqual(WaitOutcome.interrupted, outcome);
    shard.mutex.lockUncancelable(engineIo());
    defer shard.mutex.unlock(engineIo());
    if (shard.table.get(key)) |list|
        try std.testing.expectEqual(@as(usize, 0), list.tickets.items.len);
}

test "waiter table Thread harvest keeps an infinite async ticket until notify" {
    const storage = try SharedBufferStorage.create(8, null);
    defer storage.release();
    const word: *i32 = @ptrCast(@alignCast(storage.slab));
    @atomicStore(i32, word, 0, .seq_cst);
    var owner: u8 = 0;
    defer abandonAsync(&owner);
    const admitted = try waitAsyncEnqueue(storage, 0, i32, 0, null, &owner);
    try std.testing.expect(admitted == .enqueued);

    const Result = struct {
        count: usize = 0,
        settled: Settled = undefined,
    };
    var result: Result = .{};
    const Worker = struct {
        fn run(owner_token: *const anyopaque, out: *Result) void {
            var settled: [1]Settled = undefined;
            out.count = harvestAsyncInterruptible(owner_token, &settled, true, null);
            if (out.count == 1) out.settled = settled[0];
        }
    };
    const thread = try std.Thread.spawn(.{}, Worker.run, .{ &owner, &result });
    try std.testing.expectEqual(@as(usize, 1), notify(storage, 0, 1));
    thread.join();

    try std.testing.expectEqual(@as(usize, 1), result.count);
    try std.testing.expectEqual(admitted.enqueued, result.settled.id);
    try std.testing.expectEqual(WaitOutcome.ok, result.settled.outcome);
}

test "waiter table interruption wakes an infinite Thread harvester" {
    const storage = try SharedBufferStorage.create(8, null);
    defer storage.release();
    const word: *i32 = @ptrCast(@alignCast(storage.slab));
    @atomicStore(i32, word, 0, .seq_cst);
    var owner: u8 = 0;
    defer abandonAsync(&owner);
    const admitted = try waitAsyncEnqueue(storage, 0, i32, 0, null, &owner);
    try std.testing.expect(admitted == .enqueued);

    var stop = std.atomic.Value(bool).init(false);
    var count: usize = 1;
    const interrupted = struct {
        fn check(raw: *anyopaque) bool {
            const flag: *const std.atomic.Value(bool) = @ptrCast(@alignCast(raw));
            return flag.load(.acquire);
        }
    }.check;
    const Worker = struct {
        fn run(owner_token: *const anyopaque, flag: *std.atomic.Value(bool), result: *usize, callback: *const fn (*anyopaque) bool) void {
            var settled: [1]Settled = undefined;
            result.* = harvestAsyncInterruptible(owner_token, &settled, true, .{
                .ctx = @ptrCast(flag),
                .is_interrupted = callback,
            });
        }
    };
    const thread = try std.Thread.spawn(.{}, Worker.run, .{ &owner, &stop, &count, interrupted });
    stop.store(true, .release);
    interruptWaiters();
    thread.join();

    try std.testing.expectEqual(@as(usize, 0), count);
    abandonAsync(&owner);
    try std.testing.expectEqual(@as(usize, 0), notify(storage, 0, 1));
}

test "agent reports drain FIFO with a head cursor" {
    reset();
    defer reset();

    var buf: [32]u8 = undefined;
    for (0..40) |i| {
        const msg = try std.fmt.bufPrint(&buf, "report-{d}", .{i});
        report(msg);
    }

    for (0..32) |i| {
        const got = takeReport(std.testing.allocator) orelse return error.TestUnexpectedResult;
        defer std.testing.allocator.free(got);
        const expected = try std.fmt.bufPrint(&buf, "report-{d}", .{i});
        try std.testing.expectEqualStrings(expected, got);
    }

    const io = engineIo();
    group.mutex.lockUncancelable(io);
    const after_compact_head = group.reports_head;
    const after_compact_len = group.reports.items.len;
    group.mutex.unlock(io);
    try std.testing.expectEqual(@as(usize, 0), after_compact_head);
    try std.testing.expectEqual(@as(usize, 8), after_compact_len);

    for (32..40) |i| {
        const got = takeReport(std.testing.allocator) orelse return error.TestUnexpectedResult;
        defer std.testing.allocator.free(got);
        const expected = try std.fmt.bufPrint(&buf, "report-{d}", .{i});
        try std.testing.expectEqualStrings(expected, got);
    }
    try std.testing.expect(takeReport(std.testing.allocator) == null);

    group.mutex.lockUncancelable(io);
    const drained_head = group.reports_head;
    const drained_len = group.reports.items.len;
    group.mutex.unlock(io);
    try std.testing.expectEqual(@as(usize, 0), drained_head);
    try std.testing.expectEqual(@as(usize, 0), drained_len);
}

test "agent reports reserve fixed-size capacity chunks" {
    reset();
    defer reset();

    var buf: [32]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), group.reports.capacity);
    report("report-0");
    try std.testing.expect(group.reports.capacity >= report_queue_reserve_granularity);
    try std.testing.expectEqual(@as(usize, 1), group.reports.items.len);

    const first_capacity = group.reports.capacity;
    var i: usize = 1;
    while (i < first_capacity) : (i += 1) {
        const msg = try std.fmt.bufPrint(&buf, "report-{d}", .{i});
        report(msg);
    }
    try std.testing.expectEqual(first_capacity, group.reports.capacity);
    try std.testing.expectEqual(first_capacity, group.reports.items.len);

    const extra = try std.fmt.bufPrint(&buf, "report-{d}", .{first_capacity});
    report(extra);
    try std.testing.expect(group.reports.capacity > first_capacity);
}

test "agent broadcast generation never publishes idle zero and ack checks survive wrap" {
    try std.testing.expectEqual(@as(u64, 1), nextBroadcastGeneration(0));
    try std.testing.expectEqual(@as(u64, 1), nextBroadcastGeneration(std.math.maxInt(u64)));

    var active = Agent{ .src = "", .acked_gen = std.math.maxInt(u64) };
    var done = Agent{ .src = "", .done = true, .acked_gen = std.math.maxInt(u64) };
    const wrapped = nextBroadcastGeneration(std.math.maxInt(u64));

    try std.testing.expect(agentNeedsBroadcastAck(&active, wrapped));
    try std.testing.expect(!agentNeedsBroadcastAck(&done, wrapped));
    active.acked_gen = wrapped;
    try std.testing.expect(!agentNeedsBroadcastAck(&active, wrapped));
}

test "waitAsync ids skip zero and live collisions after wrap" {
    const s = try SharedBufferStorage.create(8, null);
    defer s.release();
    const key = WaitKey{ .storage = s, .offset = 0 };
    var owner: u8 = 0;
    var live_id_one = Ticket{ .linked = true, .is_async = true, .owner = &owner, .async_id = 1 };

    async_id_counter.store(std.math.maxInt(u64), .monotonic);
    defer {
        async_id_counter.store(1, .monotonic);
        async_id_wrapped.store(false, .monotonic);
    }

    const io = engineIo();
    waiters_used.store(true, .release);
    const shard = shardForKey(key);
    shard.mutex.lockUncancelable(io);
    const list = listFor(shard, key) orelse {
        shard.mutex.unlock(io);
        return error.TestUnexpectedResult;
    };
    defer {
        _ = shard.async_tickets.fetchSub(1, .release);
        list.tickets.deinit(alloc);
        _ = shard.table.remove(key);
        shard.active_lists.store(shard.table.count(), .release);
        alloc.destroy(list);
        shard.mutex.unlock(io);
    }
    try std.testing.expect(appendTicketLocked(shard, list, &live_id_one));

    try std.testing.expectEqual(std.math.maxInt(u64), nextAsyncWaiterIdLocked(shard));
    try std.testing.expectEqual(@as(u64, 2), nextAsyncWaiterIdLocked(shard));
}

test "waiter table notify unlinks sync tickets and preserves async FIFO tail" {
    const s = try SharedBufferStorage.create(8, null);
    defer s.release();
    const key = WaitKey{ .storage = s, .offset = 4 };
    const shard = shardForKey(key);
    var owner: u8 = 0;
    var sync1 = Ticket{ .linked = true };
    var async1 = Ticket{ .linked = true, .is_async = true, .owner = &owner, .async_id = 1 };
    var sync2 = Ticket{ .linked = true };

    const io = engineIo();
    waiters_used.store(true, .release);
    shard.mutex.lockUncancelable(io);
    const list = listFor(shard, key) orelse {
        shard.mutex.unlock(io);
        return error.TestUnexpectedResult;
    };
    if (!appendTicketLocked(shard, list, &sync1)) {
        shard.mutex.unlock(io);
        return error.OutOfMemory;
    }
    if (!appendTicketLocked(shard, list, &async1)) {
        shard.mutex.unlock(io);
        return error.OutOfMemory;
    }
    if (!appendTicketLocked(shard, list, &sync2)) {
        shard.mutex.unlock(io);
        return error.OutOfMemory;
    }
    shard.mutex.unlock(io);

    try std.testing.expectEqual(@as(usize, 2), notify(s, key.offset, 2));

    shard.mutex.lockUncancelable(io);
    defer shard.mutex.unlock(io);
    const kept = shard.table.get(key) orelse return error.TestUnexpectedResult;
    defer {
        _ = shard.async_tickets.fetchSub(1, .release);
        kept.tickets.deinit(alloc);
        _ = shard.table.remove(key);
        shard.active_lists.store(shard.table.count(), .release);
        alloc.destroy(kept);
    }
    try std.testing.expect(sync1.woken);
    try std.testing.expect(!sync1.linked);
    try std.testing.expect(async1.woken);
    try std.testing.expect(async1.linked);
    try std.testing.expect(!sync2.woken);
    try std.testing.expect(sync2.linked);
    try std.testing.expectEqual(@as(usize, 2), kept.tickets.items.len);
    try std.testing.expect(kept.tickets.items[0] == &async1);
    try std.testing.expect(kept.tickets.items[1] == &sync2);
}

test "waiter table harvestAsync stable-compacts settled owner tickets" {
    const s = try SharedBufferStorage.create(8, null);
    defer s.release();
    const key = WaitKey{ .storage = s, .offset = 8 };
    const shard = shardForKey(key);
    var owner: u8 = 0;
    var other_owner: u8 = 0;
    var sync_tail = Ticket{ .linked = true };

    const io = engineIo();
    const now = std.Io.Timestamp.now(io, .awake).nanoseconds;
    const settled = try alloc.create(Ticket);
    const other = try alloc.create(Ticket);
    const expired = try alloc.create(Ticket);
    const pending = try alloc.create(Ticket);
    settled.* = .{ .linked = true, .is_async = true, .owner = &owner, .async_id = 11, .woken = true };
    other.* = .{ .linked = true, .is_async = true, .owner = &other_owner, .async_id = 22, .woken = true };
    expired.* = .{ .linked = true, .is_async = true, .owner = &owner, .async_id = 33, .deadline_ns = now - 1 };
    pending.* = .{ .linked = true, .is_async = true, .owner = &owner, .async_id = 44, .deadline_ns = now + std.time.ns_per_s };

    waiters_used.store(true, .release);
    shard.mutex.lockUncancelable(io);
    const list = listFor(shard, key) orelse {
        shard.mutex.unlock(io);
        return error.TestUnexpectedResult;
    };
    if (!appendTicketLocked(shard, list, settled)) {
        shard.mutex.unlock(io);
        return error.OutOfMemory;
    }
    if (!appendTicketLocked(shard, list, other)) {
        shard.mutex.unlock(io);
        return error.OutOfMemory;
    }
    if (!appendTicketLocked(shard, list, expired)) {
        shard.mutex.unlock(io);
        return error.OutOfMemory;
    }
    if (!appendTicketLocked(shard, list, pending)) {
        shard.mutex.unlock(io);
        return error.OutOfMemory;
    }
    if (!appendTicketLocked(shard, list, &sync_tail)) {
        shard.mutex.unlock(io);
        return error.OutOfMemory;
    }
    shard.mutex.unlock(io);

    var out: [4]Settled = undefined;
    const n = harvestAsync(&owner, out[0..]);
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expectEqual(@as(u64, 11), out[0].id);
    try std.testing.expectEqual(WaitOutcome.ok, out[0].outcome);
    try std.testing.expectEqual(@as(u64, 33), out[1].id);
    try std.testing.expectEqual(WaitOutcome.timed_out, out[1].outcome);

    shard.mutex.lockUncancelable(io);
    defer shard.mutex.unlock(io);
    const kept = shard.table.get(key) orelse return error.TestUnexpectedResult;
    defer {
        _ = shard.async_tickets.fetchSub(2, .release);
        alloc.destroy(other);
        alloc.destroy(pending);
        kept.tickets.deinit(alloc);
        _ = shard.table.remove(key);
        shard.active_lists.store(shard.table.count(), .release);
        alloc.destroy(kept);
    }
    try std.testing.expectEqual(@as(usize, 3), kept.tickets.items.len);
    try std.testing.expect(kept.tickets.items[0] == other);
    try std.testing.expect(kept.tickets.items[1] == pending);
    try std.testing.expect(kept.tickets.items[2] == &sync_tail);
    try std.testing.expect(other.linked);
    try std.testing.expect(pending.linked);
}

test "waiter table tickets reserve fixed-size capacity chunks" {
    const s = try SharedBufferStorage.create(8, null);
    defer s.release();
    const key = WaitKey{ .storage = s, .offset = 12 };
    const shard = shardForKey(key);

    var first_ticket = Ticket{ .linked = true };

    const io = engineIo();
    waiters_used.store(true, .release);
    shard.mutex.lockUncancelable(io);
    const list = listFor(shard, key) orelse {
        shard.mutex.unlock(io);
        return error.TestUnexpectedResult;
    };
    defer {
        list.tickets.deinit(alloc);
        _ = shard.table.remove(key);
        shard.active_lists.store(shard.table.count(), .release);
        alloc.destroy(list);
        shard.mutex.unlock(io);
    }

    try std.testing.expectEqual(@as(usize, 0), list.tickets.capacity);
    try std.testing.expect(appendTicketLocked(shard, list, &first_ticket));
    try std.testing.expect(list.tickets.capacity >= waiter_ticket_reserve_granularity);
    try std.testing.expectEqual(@as(usize, 1), list.tickets.items.len);

    const first_capacity = list.tickets.capacity;
    var tickets = try std.testing.allocator.alloc(Ticket, first_capacity);
    defer std.testing.allocator.free(tickets);
    for (tickets) |*ticket| ticket.* = .{ .linked = true };

    var i: usize = 1;
    while (i < first_capacity) : (i += 1) {
        try std.testing.expect(appendTicketLocked(shard, list, &tickets[i - 1]));
        try std.testing.expectEqual(first_capacity, list.tickets.capacity);
    }
    try std.testing.expectEqual(first_capacity, list.tickets.items.len);

    try std.testing.expect(appendTicketLocked(shard, list, &tickets[first_capacity - 1]));
    try std.testing.expectEqual(first_capacity + 1, list.tickets.items.len);
    try std.testing.expect(list.tickets.capacity > first_capacity);
}

test "waitAsync native admission OOM rolls back ticket publication without losing another domain" {
    const storage = try SharedBufferStorage.create(8, null);
    defer storage.release();
    var first_owner: u8 = 0;
    var fault_owner: u8 = 0;
    defer abandonAsync(&first_owner);
    defer abandonAsync(&fault_owner);
    const first = try waitAsyncEnqueue(storage, 0, i32, 0, null, &first_owner);
    try std.testing.expect(first == .enqueued);
    const io = engineIo();
    const before = totalWaiterDomainCount(io);
    var failures: usize = 0;
    var admitted: ?u64 = null;
    // This allocator forwards successful allocations to the waiter's actual
    // backing allocator, so production cleanup exercises the same native graph.
    for (0..8) |fail_index| {
        var exhausted = std.testing.FailingAllocator.init(alloc, .{ .fail_index = fail_index, .resize_fail_index = 0 });
        const result = waitAsyncEnqueueWithAllocator(storage, 4, i32, 0, null, &fault_owner, exhausted.allocator());
        if (result) |entry| {
            try std.testing.expect(entry == .enqueued);
            admitted = entry.enqueued;
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expect(exhausted.has_induced_failure);
            failures += 1;
            const after = totalWaiterDomainCount(io);
            try std.testing.expectEqual(before, after);
            try std.testing.expectEqual(@as(usize, 0), notify(storage, 4, 1));
        }
    }
    try std.testing.expect(failures >= 3);
    try std.testing.expect(admitted != null);
    try std.testing.expectEqual(@as(usize, 1), notify(storage, 0, 1));
    try std.testing.expectEqual(@as(usize, 1), notify(storage, 4, 1));
    var outcomes: [1]Settled = undefined;
    try std.testing.expectEqual(@as(usize, 1), harvestAsync(&first_owner, &outcomes));
    try std.testing.expectEqual(first.enqueued, outcomes[0].id);
    try std.testing.expectEqual(WaitOutcome.ok, outcomes[0].outcome);
    try std.testing.expectEqual(@as(usize, 1), harvestAsync(&fault_owner, &outcomes));
    try std.testing.expectEqual(admitted.?, outcomes[0].id);
    try std.testing.expectEqual(WaitOutcome.ok, outcomes[0].outcome);
    try std.testing.expectEqual(@as(usize, 0), notify(storage, 0, 1));
    try std.testing.expectEqual(@as(usize, 0), notify(storage, 4, 1));
}

test "sharded waiter table disperses disjoint addresses and completes concurrent multi-pair handoffs race-free (#490 / #1239)" {
    const storage = try SharedBufferStorage.create(4 * 128, null);
    defer storage.release();

    // 1. Verify disjoint offsets spread across multiple independent shards.
    var seen_shards: [num_waiter_shards]bool = @splat(false);
    var distinct: usize = 0;
    for (0..64) |k| {
        const s = shardIndex(.{ .storage = storage, .offset = k * 4 });
        if (!seen_shards[s]) {
            seen_shards[s] = true;
            distinct += 1;
        }
    }
    try std.testing.expect(distinct >= 32);

    // 2. Run 4 concurrent ping-pong wait/notify pairs (8 threads) on disjoint cache lines.
    const rounds: usize = 200;
    var gate = std.atomic.Value(bool).init(false);
    var total_sum = std.atomic.Value(u64).init(0);
    const Ctx = struct {
        storage: *SharedBufferStorage,
        offset: usize,
        gate: *std.atomic.Value(bool),
        sum: *std.atomic.Value(u64),

        fn sideA(c: @This()) void {
            const word: *i32 = @ptrCast(@alignCast(c.storage.slab + c.offset));
            while (!c.gate.load(.acquire)) std.atomic.spinLoopHint();
            var acc: u64 = 0;
            for (0..rounds) |r| {
                const exp: i32 = @intCast(r * 2);
                while (@atomicLoad(i32, word, .seq_cst) == exp) {
                    _ = wait(c.storage, c.offset, i32, exp, null);
                }
                acc += @intCast(@atomicLoad(i32, word, .seq_cst));
                @atomicStore(i32, word, @intCast(r * 2 + 2), .seq_cst);
                _ = notify(c.storage, c.offset, 1);
            }
            _ = c.sum.fetchAdd(acc, .monotonic);
        }

        fn sideB(c: @This()) void {
            const word: *i32 = @ptrCast(@alignCast(c.storage.slab + c.offset));
            while (!c.gate.load(.acquire)) std.atomic.spinLoopHint();
            for (0..rounds) |r| {
                const next: i32 = @intCast(r * 2 + 1);
                @atomicStore(i32, word, next, .seq_cst);
                _ = notify(c.storage, c.offset, 1);
                while (@atomicLoad(i32, word, .seq_cst) == next) {
                    _ = wait(c.storage, c.offset, i32, next, null);
                }
            }
        }
    };

    var threads: [8]std.Thread = undefined;
    for (0..4) |p| {
        const c = Ctx{ .storage = storage, .offset = p * 128, .gate = &gate, .sum = &total_sum };
        threads[p * 2] = try std.Thread.spawn(.{}, Ctx.sideA, .{c});
        threads[p * 2 + 1] = try std.Thread.spawn(.{}, Ctx.sideB, .{c});
    }
    gate.store(true, .release);
    for (&threads) |*t| t.join();

    // Each pair sums odd numbers 1, 3, ..., 2*rounds - 1 = rounds^2.
    try std.testing.expectEqual(@as(u64, 4 * rounds * rounds), total_sum.load(.acquire));
}

test "waiter table Dekker-fenced notify fast path and waitAsync zero-lost-wakeup stress (#482 / #490 / #1281)" {
    const storage = try SharedBufferStorage.create(512, null);
    defer storage.release();
    @memset(storage.slab[0..512], 0);

    // 1. Lock-free fast-path probes: count == 0, empty shard notify, fast not_equal, lock-free checkAsyncWait.
    const word0: *i32 = @ptrCast(@alignCast(storage.slab));
    @atomicStore(i32, word0, 7, .seq_cst);
    try std.testing.expectEqual(@as(usize, 0), notify(storage, 0, 0));
    try std.testing.expectEqual(@as(usize, 0), notify(storage, 0, 1));
    try std.testing.expectEqual(WaitOutcome.not_equal, wait(storage, 0, i32, 99, null));
    try std.testing.expectEqual(AsyncWaitCheck.not_equal, checkAsyncWait(storage, 0, i32, 99, null));
    try std.testing.expectEqual(AsyncWaitCheck.timed_out, checkAsyncWait(storage, 0, i32, 7, 0));
    try std.testing.expectEqual(AsyncWaitCheck.pending, checkAsyncWait(storage, 0, i32, 7, 1_000_000));

    // 2. Dekker race stress: notifier thread rapidly flips word + calls notify()
    //    (exercising empty-shard fast path vs entering_waiters slow path) while
    //    waiter thread races wait() + waitAsyncEnqueue() with ZERO lost wakeups!
    const rounds: usize = 400;
    const sync_off: usize = 64;
    const async_off: usize = 128;
    const sync_word: *i32 = @ptrCast(@alignCast(storage.slab + sync_off));
    const async_word: *i32 = @ptrCast(@alignCast(storage.slab + async_off));
    @atomicStore(i32, sync_word, 0, .seq_cst);
    @atomicStore(i32, async_word, 0, .seq_cst);

    var gate: std.atomic.Value(bool) = .init(false);
    var async_owner: u8 = 0;

    const AsyncRace = struct {
        storage: *SharedBufferStorage,
        gate: *std.atomic.Value(bool),
        owner: *const anyopaque,
        failed: std.atomic.Value(bool) = .init(false),

        fn notifier(self: *@This()) void {
            const sw: *i32 = @ptrCast(@alignCast(self.storage.slab + sync_off));
            const aw: *i32 = @ptrCast(@alignCast(self.storage.slab + async_off));
            while (!self.gate.load(.acquire)) std.atomic.spinLoopHint();
            for (0..rounds) |r| {
                const target: i32 = @intCast(r + 1);
                @atomicStore(i32, sw, target, .seq_cst);
                _ = notify(self.storage, sync_off, 1);
                @atomicStore(i32, aw, target, .seq_cst);
                _ = notify(self.storage, async_off, 1);
                // Wait for waiter to acknowledge round completion on sync_off.
                while (@atomicLoad(i32, sw, .seq_cst) == target) {
                    _ = wait(self.storage, sync_off, i32, target, null);
                }
            }
        }

        fn waiter(self: *@This()) void {
            const sw: *i32 = @ptrCast(@alignCast(self.storage.slab + sync_off));
            const aw: *i32 = @ptrCast(@alignCast(self.storage.slab + async_off));
            while (!self.gate.load(.acquire)) std.atomic.spinLoopHint();
            var settled: [4]Settled = undefined;
            for (0..rounds) |r| {
                const prev: i32 = @intCast(r);
                const target: i32 = @intCast(r + 1);
                while (@atomicLoad(i32, sw, .seq_cst) == prev) {
                    _ = wait(self.storage, sync_off, i32, prev, null);
                }
                const enq = waitAsyncEnqueue(self.storage, async_off, i32, prev, null, self.owner) catch {
                    self.failed.store(true, .release);
                    return;
                };
                switch (enq) {
                    .not_equal => {},
                    .timed_out => {
                        self.failed.store(true, .release);
                        return;
                    },
                    .enqueued => |id| {
                        var got_it = false;
                        while (!got_it) {
                            const n = harvestAsyncInterruptible(self.owner, &settled, true, null);
                            for (settled[0..n]) |item| {
                                if (item.id == id and item.outcome == .ok) got_it = true;
                            }
                        }
                    },
                }
                if (@atomicLoad(i32, aw, .seq_cst) != target) {
                    self.failed.store(true, .release);
                    return;
                }
                // Acknowledge round completion back to notifier.
                @atomicStore(i32, sw, -target, .seq_cst);
                _ = notify(self.storage, sync_off, 1);
            }
        }
    };

    var ctx = AsyncRace{ .storage = storage, .gate = &gate, .owner = &async_owner };
    const t_not = try std.Thread.spawn(.{}, AsyncRace.notifier, .{&ctx});
    const t_wai = try std.Thread.spawn(.{}, AsyncRace.waiter, .{&ctx});
    gate.store(true, .release);
    t_not.join();
    t_wai.join();

    try std.testing.expect(!ctx.failed.load(.acquire));
    // Verify shard entering_waiters and active_lists returned cleanly to 0!
    const sh_sync = shardForKey(.{ .storage = storage, .offset = sync_off });
    const sh_async = shardForKey(.{ .storage = storage, .offset = async_off });
    try std.testing.expectEqual(@as(usize, 0), sh_sync.entering_waiters.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 0), sh_sync.active_lists.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 0), sh_async.entering_waiters.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 0), sh_async.active_lists.load(.seq_cst));
}
