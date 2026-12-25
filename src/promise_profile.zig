const std = @import("std");

pub const PromiseStats = struct {
    microtask_enqueues: u64 = 0,
    microtask_pops: u64 = 0,
    microtask_lock_acquires: u64 = 0,
    microtask_lock_yields: u64 = 0,
    promise_lock_acquires: u64 = 0,
    promise_lock_yields: u64 = 0,
    reaction_jobs_enqueued: u64 = 0,
    thenable_jobs_enqueued: u64 = 0,
    reaction_jobs_run: u64 = 0,
    thenable_jobs_run: u64 = 0,
    resolving_function_pairs: u64 = 0,
    capability_executors: u64 = 0,
    promises_created: u64 = 0,
    promise_state_cells: u64 = 0,
    promise_wrapper_objects: u64 = 0,
    resolving_function_objects: u64 = 0,
    reaction_list_grows: u64 = 0,
    microtask_queue_grows: u64 = 0,
    microtask_batch_grows: u64 = 0,

    pub fn jobsEnqueued(self: PromiseStats) u64 {
        return self.reaction_jobs_enqueued + self.thenable_jobs_enqueued;
    }

    pub fn jobsRun(self: PromiseStats) u64 {
        return self.reaction_jobs_run + self.thenable_jobs_run;
    }
};

const PromiseCounters = struct {
    microtask_enqueues: std.atomic.Value(u64) = .init(0),
    microtask_pops: std.atomic.Value(u64) = .init(0),
    microtask_lock_acquires: std.atomic.Value(u64) = .init(0),
    microtask_lock_yields: std.atomic.Value(u64) = .init(0),
    promise_lock_acquires: std.atomic.Value(u64) = .init(0),
    promise_lock_yields: std.atomic.Value(u64) = .init(0),
    reaction_jobs_enqueued: std.atomic.Value(u64) = .init(0),
    thenable_jobs_enqueued: std.atomic.Value(u64) = .init(0),
    reaction_jobs_run: std.atomic.Value(u64) = .init(0),
    thenable_jobs_run: std.atomic.Value(u64) = .init(0),
    resolving_function_pairs: std.atomic.Value(u64) = .init(0),
    capability_executors: std.atomic.Value(u64) = .init(0),
    promises_created: std.atomic.Value(u64) = .init(0),
    promise_state_cells: std.atomic.Value(u64) = .init(0),
    promise_wrapper_objects: std.atomic.Value(u64) = .init(0),
    resolving_function_objects: std.atomic.Value(u64) = .init(0),
    reaction_list_grows: std.atomic.Value(u64) = .init(0),
    microtask_queue_grows: std.atomic.Value(u64) = .init(0),
    microtask_batch_grows: std.atomic.Value(u64) = .init(0),
};

const counter_stripes = 16;

const PaddedPromiseCounters = struct {
    counters: PromiseCounters align(std.atomic.cache_line) = .{},
};

var stripes: [counter_stripes]PaddedPromiseCounters = @splat(.{});
var enabled: std.atomic.Value(bool) = .init(false);
var next_stripe: std.atomic.Value(u32) = .init(0);
threadlocal var tls_stripe: u8 = 0xff;

inline fn currentStripe() *PromiseCounters {
    const cached = tls_stripe;
    if (cached < counter_stripes) return &stripes[cached].counters;
    const assigned: u8 = @intCast(next_stripe.fetchAdd(1, .monotonic) & (counter_stripes - 1));
    tls_stripe = assigned;
    return &stripes[assigned].counters;
}

pub fn resetPromiseStats() void {
    enabled.store(false, .release);
    for (&stripes) |*slot| {
        const c = &slot.counters;
        c.microtask_enqueues.store(0, .release);
        c.microtask_pops.store(0, .release);
        c.microtask_lock_acquires.store(0, .release);
        c.microtask_lock_yields.store(0, .release);
        c.promise_lock_acquires.store(0, .release);
        c.promise_lock_yields.store(0, .release);
        c.reaction_jobs_enqueued.store(0, .release);
        c.thenable_jobs_enqueued.store(0, .release);
        c.reaction_jobs_run.store(0, .release);
        c.thenable_jobs_run.store(0, .release);
        c.resolving_function_pairs.store(0, .release);
        c.capability_executors.store(0, .release);
        c.promises_created.store(0, .release);
        c.promise_state_cells.store(0, .release);
        c.promise_wrapper_objects.store(0, .release);
        c.resolving_function_objects.store(0, .release);
        c.reaction_list_grows.store(0, .release);
        c.microtask_queue_grows.store(0, .release);
        c.microtask_batch_grows.store(0, .release);
    }
    enabled.store(true, .release);
}

pub fn disablePromiseStats() void {
    enabled.store(false, .release);
}

pub fn promiseStats() PromiseStats {
    var out: PromiseStats = .{};
    for (&stripes) |*slot| {
        const c = &slot.counters;
        out.microtask_enqueues += c.microtask_enqueues.load(.acquire);
        out.microtask_pops += c.microtask_pops.load(.acquire);
        out.microtask_lock_acquires += c.microtask_lock_acquires.load(.acquire);
        out.microtask_lock_yields += c.microtask_lock_yields.load(.acquire);
        out.promise_lock_acquires += c.promise_lock_acquires.load(.acquire);
        out.promise_lock_yields += c.promise_lock_yields.load(.acquire);
        out.reaction_jobs_enqueued += c.reaction_jobs_enqueued.load(.acquire);
        out.thenable_jobs_enqueued += c.thenable_jobs_enqueued.load(.acquire);
        out.reaction_jobs_run += c.reaction_jobs_run.load(.acquire);
        out.thenable_jobs_run += c.thenable_jobs_run.load(.acquire);
        out.resolving_function_pairs += c.resolving_function_pairs.load(.acquire);
        out.capability_executors += c.capability_executors.load(.acquire);
        out.promises_created += c.promises_created.load(.acquire);
        out.promise_state_cells += c.promise_state_cells.load(.acquire);
        out.promise_wrapper_objects += c.promise_wrapper_objects.load(.acquire);
        out.resolving_function_objects += c.resolving_function_objects.load(.acquire);
        out.reaction_list_grows += c.reaction_list_grows.load(.acquire);
        out.microtask_queue_grows += c.microtask_queue_grows.load(.acquire);
        out.microtask_batch_grows += c.microtask_batch_grows.load(.acquire);
    }
    return out;
}

inline fn bump(comptime field: []const u8) void {
    if (!enabled.load(.monotonic)) return;
    _ = @field(currentStripe(), field).fetchAdd(1, .monotonic);
}

pub inline fn recordMicrotaskEnqueue(thenable: bool) void {
    recordMicrotaskEnqueues(1, thenable);
}

pub inline fn recordMicrotaskEnqueues(count: usize, thenable: bool) void {
    if (count == 0 or !enabled.load(.monotonic)) return;
    const c = currentStripe();
    _ = c.microtask_enqueues.fetchAdd(@intCast(count), .monotonic);
    if (thenable) {
        _ = c.thenable_jobs_enqueued.fetchAdd(@intCast(count), .monotonic);
    } else {
        _ = c.reaction_jobs_enqueued.fetchAdd(@intCast(count), .monotonic);
    }
}

pub inline fn recordMicrotaskPop() void {
    bump("microtask_pops");
}

pub inline fn recordMicrotaskPops(count: usize) void {
    if (count == 0 or !enabled.load(.monotonic)) return;
    _ = currentStripe().microtask_pops.fetchAdd(@intCast(count), .monotonic);
}

pub inline fn recordMicrotaskLockAcquire() void {
    bump("microtask_lock_acquires");
}

pub inline fn recordMicrotaskLockYield() void {
    bump("microtask_lock_yields");
}

pub inline fn recordPromiseLockAcquire() void {
    bump("promise_lock_acquires");
}

pub inline fn recordPromiseLockYield() void {
    bump("promise_lock_yields");
}

pub inline fn recordMicrotaskRun(thenable: bool) void {
    if (thenable) bump("thenable_jobs_run") else bump("reaction_jobs_run");
}

pub inline fn recordResolvingFunctionPair() void {
    bump("resolving_function_pairs");
}

pub inline fn recordCapabilityExecutor() void {
    bump("capability_executors");
}

pub inline fn recordPromiseCreated() void {
    bump("promises_created");
}

pub inline fn recordPromiseStateCell() void {
    bump("promise_state_cells");
}

pub inline fn recordPromiseWrapperObject() void {
    bump("promise_wrapper_objects");
}

pub inline fn recordResolvingFunctionObject() void {
    bump("resolving_function_objects");
}

pub inline fn recordReactionListGrow() void {
    bump("reaction_list_grows");
}

pub inline fn recordMicrotaskQueueGrow() void {
    bump("microtask_queue_grows");
}

pub inline fn recordMicrotaskBatchGrow() void {
    bump("microtask_batch_grows");
}

test "promise profile stats reset and snapshot" {
    resetPromiseStats();
    defer disablePromiseStats();
    recordMicrotaskEnqueue(false);
    recordMicrotaskEnqueue(true);
    recordMicrotaskPop();
    recordMicrotaskLockAcquire();
    recordMicrotaskLockYield();
    recordPromiseLockAcquire();
    recordPromiseLockYield();
    recordMicrotaskRun(false);
    recordMicrotaskRun(true);
    recordResolvingFunctionPair();
    recordCapabilityExecutor();
    recordPromiseCreated();
    recordPromiseStateCell();
    recordPromiseWrapperObject();
    recordResolvingFunctionObject();
    recordReactionListGrow();
    recordMicrotaskQueueGrow();
    recordMicrotaskBatchGrow();

    const stats = promiseStats();
    try std.testing.expectEqual(@as(u64, 2), stats.microtask_enqueues);
    try std.testing.expectEqual(@as(u64, 1), stats.microtask_pops);
    try std.testing.expectEqual(@as(u64, 1), stats.microtask_lock_acquires);
    try std.testing.expectEqual(@as(u64, 1), stats.microtask_lock_yields);
    try std.testing.expectEqual(@as(u64, 1), stats.promise_lock_acquires);
    try std.testing.expectEqual(@as(u64, 1), stats.promise_lock_yields);
    try std.testing.expectEqual(@as(u64, 1), stats.reaction_jobs_enqueued);
    try std.testing.expectEqual(@as(u64, 1), stats.thenable_jobs_enqueued);
    try std.testing.expectEqual(@as(u64, 2), stats.jobsEnqueued());
    try std.testing.expectEqual(@as(u64, 1), stats.reaction_jobs_run);
    try std.testing.expectEqual(@as(u64, 1), stats.thenable_jobs_run);
    try std.testing.expectEqual(@as(u64, 2), stats.jobsRun());
    try std.testing.expectEqual(@as(u64, 1), stats.resolving_function_pairs);
    try std.testing.expectEqual(@as(u64, 1), stats.capability_executors);
    try std.testing.expectEqual(@as(u64, 1), stats.promises_created);
    try std.testing.expectEqual(@as(u64, 1), stats.promise_state_cells);
    try std.testing.expectEqual(@as(u64, 1), stats.promise_wrapper_objects);
    try std.testing.expectEqual(@as(u64, 1), stats.resolving_function_objects);
    try std.testing.expectEqual(@as(u64, 1), stats.reaction_list_grows);
    try std.testing.expectEqual(@as(u64, 1), stats.microtask_queue_grows);
    try std.testing.expectEqual(@as(u64, 1), stats.microtask_batch_grows);
}

test "promise_profile: 8-thread concurrent striped counters are exact and TSan-clean (#461 / #474 / #1260)" {
    resetPromiseStats();
    defer disablePromiseStats();

    const Worker = struct {
        fn run() void {
            for (0..150) |i| {
                recordMicrotaskEnqueue((i & 1) == 1);
                recordMicrotaskPops(2);
                recordPromiseCreated();
                recordPromiseLockAcquire();
            }
        }
    };
    var threads: [8]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, Worker.run, .{});
    for (threads) |t| t.join();

    const st = promiseStats();
    try std.testing.expectEqual(@as(u64, 8 * 150), st.microtask_enqueues);
    try std.testing.expectEqual(@as(u64, 8 * 75), st.reaction_jobs_enqueued);
    try std.testing.expectEqual(@as(u64, 8 * 75), st.thenable_jobs_enqueued);
    try std.testing.expectEqual(@as(u64, 8 * 300), st.microtask_pops);
    try std.testing.expectEqual(@as(u64, 8 * 150), st.promises_created);
    try std.testing.expectEqual(@as(u64, 8 * 150), st.promise_lock_acquires);
}
