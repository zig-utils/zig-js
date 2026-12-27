//! The JS-visible `Thread` API (Phase 6 step 2 of
//! https://github.com/zig-utils/zig-js/issues/1; semantics copied from
//! oven-sh/WebKit#249, design in docs/threads/P6-thread-api.md).
//!
//! `new Thread(fn, ...args)` runs `fn` on another OS thread **in the same
//! realm** — same globalThis, same heap, same closures. `enable_threads` is
//! no-GIL/parallel by default; `.gil = true` opts into the legacy serialized
//! fallback. `t.join()` parks without holding that legacy GIL when the fallback
//! is enabled and returns fn's value or rethrows its actual exception object;
//! each thread drains its own microtask queue before publishing its result.
//! `Thread.current` is the calling thread's Thread object (main has id 0).
//! Installed only on `enable_threads` Contexts.

const std = @import("std");
const runtime_threads = @import("runtime_threads.zig");
const io_compat = @import("io_compat.zig");
const gc_mod = @import("gc.zig");
const gc_relocation = @import("gc_relocation.zig");
const stack_scan = @import("stack_scan.zig");
const value = @import("value.zig");
const strcell = @import("strcell.zig");
const gc_runtime = @import("gc_runtime.zig");
const interp = @import("interpreter.zig");
const ContextMod = @import("context.zig");
const gil_mod = @import("gil.zig");
const agent = @import("agent.zig");
const object_profile = @import("object_profile.zig");

const promise = @import("promise.zig");

const Context = ContextMod.Context;
const Value = value.Value;
const Interpreter = interp.Interpreter;

pub const PendingJoin = struct {
    promise: *value.Object,
    /// Final realm/host destination reserved before exposing the capability.
    /// A worker's local queue can close independently of this pending join.
    settlement: promise.PreparedSettlement = .{},
};

pub const ThreadRecord = struct {
    id: u32,
    gil: *gil_mod.Gil,
    ctx: *Context,
    thread: ?std.Thread = null,
    live_thread_counted: bool = false,
    start_cancellation: runtime_threads.StartCancellation = .{},
    interpreter_registration: ?Context.ActiveInterpreterReservation = null,
    /// Precisely rooted before spawn and through the body call. An OS thread
    /// waiting to register its interpreter has no scanned argument stack yet.
    entry_function: Value = Value.undef(),
    /// Owned by ctx.gpa until the first result replaces these startup roots.
    entry_args: []Value = &.{},
    /// Guards completion state independently from the context GIL. Shipping
    /// GIL-mode joiners still release the GIL while parked, but `parallel_js`
    /// joiners wait only on this mutex/condition pair.
    join_mutex: std.Io.Mutex = .init,
    /// Native ticket index under join_mutex, including tickets detached by a
    /// notifier. Their JS roots belong to the waiter table or completion batch.
    prop_async_head: ?*PropAsyncTicket = null,
    done: bool = false,
    /// True only after the OS thread has run all cleanup defers and is about
    /// to return. GC quiescence uses this, not `done`: `done` only means the JS
    /// result is published for joiners.
    exited: bool = false,
    threw: bool = false,
    result: Value = Value.undef(),
    done_cond: std.Io.Condition = .init,
    /// The realm's wrapper object (`Thread.current` returns it).
    js_obj: ?*value.Object = null,
    /// Promises handed out by `asyncJoin` before completion. The finishing
    /// thread initiates resolution; each prepared token owns publication into
    /// the realm/host queue until that resolution or exact rejection commits.
    pending_joins: std.ArrayListUnmanaged(PendingJoin) = .empty,
    /// Authoritative root for the snapshot being settled after `done`. The
    /// finisher borrows this same backing; collection and moving relocation
    /// visit its entries under `join_mutex` throughout settlement.
    settling_joins: std.ArrayListUnmanaged(PendingJoin) = .empty,
    /// True after every snapshot capability has committed resolution/rejection
    /// and required job publication. Adopted thenables may remain pending. A
    /// synchronous join waits for this and exit before its completion drain.
    joins_settled: bool = true,
    /// Arena-lived queue; `join_mutex` closes peer publication before transfer.
    microtasks: ?*promise.MicrotaskQueue = null,
    /// One reserved realm-queue descriptor, established before OS-thread spawn.
    /// On exit it takes ownership of the closed local queue's backing. State is
    /// protected by `ctx.microtasks.lock`; its storage lives with this record.
    microtask_transfer: promise.MicrotaskTransfer = .{},
    /// ThreadLocal records this thread has stored into. The records are
    /// arena-lived host data; this list lets thread exit remove the OS-thread
    /// keyed entries so ThreadLocal-only JS roots do not survive termination.
    touched_thread_locals: std.ArrayListUnmanaged(*TLRecord) = .empty,
};

const pending_join_reserve_granularity = 16;

// Only a live native worker borrows a ThreadRecord in TLS. Host identity comes
// from the entered interpreter's realm; Context creation/destruction must never
// leave an arena-owned main record in native TLS (#905).
threadlocal var t_current: ?*ThreadRecord = null;

/// Internal profiling counters for issue #1's long-tail contention work.
/// These are deliberately not part of the embedder API; local tools such as
/// `zig build threads-profile` snapshot them to attribute wall-clock scaling
/// regressions to synchronization paths.
pub const ContentionStats = struct {
    thread_join_parks: u64 = 0,
    lock_contentions: u64 = 0,
    lock_wait_parks: u64 = 0,
    async_hold_queued: u64 = 0,
    condition_async_waits: u64 = 0,
    condition_async_settled: u64 = 0,
    condition_waits: u64 = 0,
    condition_wait_parks: u64 = 0,
    property_waits: u64 = 0,
    property_wait_parks: u64 = 0,
    property_wait_async_enqueued: u64 = 0,
    property_wait_async_settled: u64 = 0,
    task_pump_empty: u64 = 0,
    task_pump_jobs: u64 = 0,
    task_pump_async_hold_jobs: u64 = 0,
    task_pump_condition_jobs: u64 = 0,
    condition_queue_grows: u64 = 0,
    condition_queue_compactions: u64 = 0,
    worker_channel_pushes: u64 = 0,
    worker_channel_pops: u64 = 0,
    worker_channel_empty_pops: u64 = 0,
    worker_channel_closes: u64 = 0,
    arena_lock_acquires: u64 = 0,
    arena_lock_contentions: u64 = 0,
    arena_lock_spins: u64 = 0,
    env_lock_acquires: u64 = 0,
    env_lock_contentions: u64 = 0,
    env_lock_spins: u64 = 0,
    env_read_lock_acquires: u64 = 0,
    env_read_root_lock_acquires: u64 = 0,
    env_read_captured_lock_acquires: u64 = 0,
    env_read_other_lock_acquires: u64 = 0,
    env_write_lock_acquires: u64 = 0,
    env_write_private_lock_acquires: u64 = 0,
    env_write_root_lock_acquires: u64 = 0,
    env_write_captured_lock_acquires: u64 = 0,
    env_write_other_lock_acquires: u64 = 0,
    env_write_private_elisions: u64 = 0,
    env_trace_lock_acquires: u64 = 0,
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
    worker_runs: u64 = 0,
    worker_run_ns: u64 = 0,
    worker_run_ns_max: u64 = 0,
    thread_join_wait_ns: u64 = 0,
    lock_wait_ns: u64 = 0,
    condition_wait_ns: u64 = 0,
    property_wait_ns: u64 = 0,

    pub fn events(self: ContentionStats) u64 {
        return self.lock_contentions + self.async_hold_queued +
            self.condition_waits + self.condition_async_waits +
            self.property_waits + self.property_wait_async_enqueued;
    }

    pub fn parks(self: ContentionStats) u64 {
        return self.thread_join_parks + self.lock_wait_parks +
            self.condition_wait_parks + self.property_wait_parks;
    }

    pub fn asyncWaits(self: ContentionStats) u64 {
        return self.condition_async_waits + self.property_wait_async_enqueued;
    }

    pub fn asyncSettled(self: ContentionStats) u64 {
        return self.condition_async_settled + self.property_wait_async_settled;
    }

    pub fn waitNs(self: ContentionStats) u64 {
        return self.thread_join_wait_ns + self.lock_wait_ns +
            self.condition_wait_ns + self.property_wait_ns;
    }
};

const ContentionCounters = struct {
    thread_join_parks: std.atomic.Value(u64) = .init(0),
    lock_contentions: std.atomic.Value(u64) = .init(0),
    lock_wait_parks: std.atomic.Value(u64) = .init(0),
    async_hold_queued: std.atomic.Value(u64) = .init(0),
    condition_async_waits: std.atomic.Value(u64) = .init(0),
    condition_async_settled: std.atomic.Value(u64) = .init(0),
    condition_waits: std.atomic.Value(u64) = .init(0),
    condition_wait_parks: std.atomic.Value(u64) = .init(0),
    property_waits: std.atomic.Value(u64) = .init(0),
    property_wait_parks: std.atomic.Value(u64) = .init(0),
    property_wait_async_enqueued: std.atomic.Value(u64) = .init(0),
    property_wait_async_settled: std.atomic.Value(u64) = .init(0),
    task_pump_empty: std.atomic.Value(u64) = .init(0),
    task_pump_jobs: std.atomic.Value(u64) = .init(0),
    task_pump_async_hold_jobs: std.atomic.Value(u64) = .init(0),
    task_pump_condition_jobs: std.atomic.Value(u64) = .init(0),
    condition_queue_grows: std.atomic.Value(u64) = .init(0),
    condition_queue_compactions: std.atomic.Value(u64) = .init(0),
    worker_channel_pushes: std.atomic.Value(u64) = .init(0),
    worker_channel_pops: std.atomic.Value(u64) = .init(0),
    worker_channel_empty_pops: std.atomic.Value(u64) = .init(0),
    worker_channel_closes: std.atomic.Value(u64) = .init(0),
    arena_lock_acquires: std.atomic.Value(u64) = .init(0),
    arena_lock_contentions: std.atomic.Value(u64) = .init(0),
    arena_lock_spins: std.atomic.Value(u64) = .init(0),
    env_lock_acquires: std.atomic.Value(u64) = .init(0),
    env_lock_contentions: std.atomic.Value(u64) = .init(0),
    env_lock_spins: std.atomic.Value(u64) = .init(0),
    env_read_lock_acquires: std.atomic.Value(u64) = .init(0),
    env_read_root_lock_acquires: std.atomic.Value(u64) = .init(0),
    env_read_captured_lock_acquires: std.atomic.Value(u64) = .init(0),
    env_read_other_lock_acquires: std.atomic.Value(u64) = .init(0),
    env_write_lock_acquires: std.atomic.Value(u64) = .init(0),
    env_write_private_lock_acquires: std.atomic.Value(u64) = .init(0),
    env_write_root_lock_acquires: std.atomic.Value(u64) = .init(0),
    env_write_captured_lock_acquires: std.atomic.Value(u64) = .init(0),
    env_write_other_lock_acquires: std.atomic.Value(u64) = .init(0),
    env_write_private_elisions: std.atomic.Value(u64) = .init(0),
    env_trace_lock_acquires: std.atomic.Value(u64) = .init(0),
    worker_runs: std.atomic.Value(u64) = .init(0),
    worker_run_ns: std.atomic.Value(u64) = .init(0),
    worker_run_ns_max: std.atomic.Value(u64) = .init(0),
    thread_join_wait_ns: std.atomic.Value(u64) = .init(0),
    lock_wait_ns: std.atomic.Value(u64) = .init(0),
    condition_wait_ns: std.atomic.Value(u64) = .init(0),
    property_wait_ns: std.atomic.Value(u64) = .init(0),
};

var contention_counters: ContentionCounters = .{};
var contention_stats_enabled: std.atomic.Value(bool) = .init(false);
var lifecycle_stats_enabled: std.atomic.Value(bool) = .init(false);

fn outOfMemoryCompletionValue(ctx: *Context) Value {
    return ctx.reserved_thread_oom_error orelse Value.staticStr("OutOfMemoryError");
}

pub fn resetContentionStats() void {
    contention_stats_enabled.store(false, .release);
    lifecycle_stats_enabled.store(false, .release);
    contention_counters.thread_join_parks.store(0, .release);
    contention_counters.lock_contentions.store(0, .release);
    contention_counters.lock_wait_parks.store(0, .release);
    contention_counters.async_hold_queued.store(0, .release);
    contention_counters.condition_async_waits.store(0, .release);
    contention_counters.condition_async_settled.store(0, .release);
    contention_counters.condition_waits.store(0, .release);
    contention_counters.condition_wait_parks.store(0, .release);
    contention_counters.property_waits.store(0, .release);
    contention_counters.property_wait_parks.store(0, .release);
    contention_counters.property_wait_async_enqueued.store(0, .release);
    contention_counters.property_wait_async_settled.store(0, .release);
    contention_counters.task_pump_empty.store(0, .release);
    contention_counters.task_pump_jobs.store(0, .release);
    contention_counters.task_pump_async_hold_jobs.store(0, .release);
    contention_counters.task_pump_condition_jobs.store(0, .release);
    contention_counters.condition_queue_grows.store(0, .release);
    contention_counters.condition_queue_compactions.store(0, .release);
    contention_counters.worker_channel_pushes.store(0, .release);
    contention_counters.worker_channel_pops.store(0, .release);
    contention_counters.worker_channel_empty_pops.store(0, .release);
    contention_counters.worker_channel_closes.store(0, .release);
    contention_counters.arena_lock_acquires.store(0, .release);
    contention_counters.arena_lock_contentions.store(0, .release);
    contention_counters.arena_lock_spins.store(0, .release);
    contention_counters.env_lock_acquires.store(0, .release);
    contention_counters.env_lock_contentions.store(0, .release);
    contention_counters.env_lock_spins.store(0, .release);
    contention_counters.env_read_lock_acquires.store(0, .release);
    contention_counters.env_read_root_lock_acquires.store(0, .release);
    contention_counters.env_read_captured_lock_acquires.store(0, .release);
    contention_counters.env_read_other_lock_acquires.store(0, .release);
    contention_counters.env_write_lock_acquires.store(0, .release);
    contention_counters.env_write_private_lock_acquires.store(0, .release);
    contention_counters.env_write_root_lock_acquires.store(0, .release);
    contention_counters.env_write_captured_lock_acquires.store(0, .release);
    contention_counters.env_write_other_lock_acquires.store(0, .release);
    contention_counters.env_write_private_elisions.store(0, .release);
    contention_counters.env_trace_lock_acquires.store(0, .release);
    contention_counters.worker_runs.store(0, .release);
    contention_counters.worker_run_ns.store(0, .release);
    contention_counters.worker_run_ns_max.store(0, .release);
    object_profile.reset();
    contention_counters.thread_join_wait_ns.store(0, .release);
    contention_counters.lock_wait_ns.store(0, .release);
    contention_counters.condition_wait_ns.store(0, .release);
    contention_counters.property_wait_ns.store(0, .release);
    contention_stats_enabled.store(true, .release);
}

/// Lightweight Thread lifetime/join timing for the exact comparison runner.
/// Unlike the full contention profiler this does not enable per-object,
/// allocator, queue, or synchronization-path counters inside the workload.
pub fn resetLifecycleStats() void {
    lifecycle_stats_enabled.store(false, .release);
    contention_counters.thread_join_parks.store(0, .release);
    contention_counters.thread_join_wait_ns.store(0, .release);
    contention_counters.worker_runs.store(0, .release);
    contention_counters.worker_run_ns.store(0, .release);
    contention_counters.worker_run_ns_max.store(0, .release);
    lifecycle_stats_enabled.store(true, .release);
}

pub fn disableLifecycleStats() void {
    lifecycle_stats_enabled.store(false, .release);
}

pub fn disableContentionStats() void {
    contention_stats_enabled.store(false, .release);
    object_profile.disable();
}

pub fn contentionStats() ContentionStats {
    const object = object_profile.snapshot();
    return .{
        .thread_join_parks = contention_counters.thread_join_parks.load(.acquire),
        .lock_contentions = contention_counters.lock_contentions.load(.acquire),
        .lock_wait_parks = contention_counters.lock_wait_parks.load(.acquire),
        .async_hold_queued = contention_counters.async_hold_queued.load(.acquire),
        .condition_async_waits = contention_counters.condition_async_waits.load(.acquire),
        .condition_async_settled = contention_counters.condition_async_settled.load(.acquire),
        .condition_waits = contention_counters.condition_waits.load(.acquire),
        .condition_wait_parks = contention_counters.condition_wait_parks.load(.acquire),
        .property_waits = contention_counters.property_waits.load(.acquire),
        .property_wait_parks = contention_counters.property_wait_parks.load(.acquire),
        .property_wait_async_enqueued = contention_counters.property_wait_async_enqueued.load(.acquire),
        .property_wait_async_settled = contention_counters.property_wait_async_settled.load(.acquire),
        .task_pump_empty = contention_counters.task_pump_empty.load(.acquire),
        .task_pump_jobs = contention_counters.task_pump_jobs.load(.acquire),
        .task_pump_async_hold_jobs = contention_counters.task_pump_async_hold_jobs.load(.acquire),
        .task_pump_condition_jobs = contention_counters.task_pump_condition_jobs.load(.acquire),
        .condition_queue_grows = contention_counters.condition_queue_grows.load(.acquire),
        .condition_queue_compactions = contention_counters.condition_queue_compactions.load(.acquire),
        .worker_channel_pushes = contention_counters.worker_channel_pushes.load(.acquire),
        .worker_channel_pops = contention_counters.worker_channel_pops.load(.acquire),
        .worker_channel_empty_pops = contention_counters.worker_channel_empty_pops.load(.acquire),
        .worker_channel_closes = contention_counters.worker_channel_closes.load(.acquire),
        .arena_lock_acquires = contention_counters.arena_lock_acquires.load(.acquire),
        .arena_lock_contentions = contention_counters.arena_lock_contentions.load(.acquire),
        .arena_lock_spins = contention_counters.arena_lock_spins.load(.acquire),
        .env_lock_acquires = contention_counters.env_lock_acquires.load(.acquire),
        .env_lock_contentions = contention_counters.env_lock_contentions.load(.acquire),
        .env_lock_spins = contention_counters.env_lock_spins.load(.acquire),
        .env_read_lock_acquires = contention_counters.env_read_lock_acquires.load(.acquire),
        .env_read_root_lock_acquires = contention_counters.env_read_root_lock_acquires.load(.acquire),
        .env_read_captured_lock_acquires = contention_counters.env_read_captured_lock_acquires.load(.acquire),
        .env_read_other_lock_acquires = contention_counters.env_read_other_lock_acquires.load(.acquire),
        .env_write_lock_acquires = contention_counters.env_write_lock_acquires.load(.acquire),
        .env_write_private_lock_acquires = contention_counters.env_write_private_lock_acquires.load(.acquire),
        .env_write_root_lock_acquires = contention_counters.env_write_root_lock_acquires.load(.acquire),
        .env_write_captured_lock_acquires = contention_counters.env_write_captured_lock_acquires.load(.acquire),
        .env_write_other_lock_acquires = contention_counters.env_write_other_lock_acquires.load(.acquire),
        .env_write_private_elisions = contention_counters.env_write_private_elisions.load(.acquire),
        .env_trace_lock_acquires = contention_counters.env_trace_lock_acquires.load(.acquire),
        .object_backing_lock_acquires = object.object_backing_lock_acquires,
        .object_backing_lock_contentions = object.object_backing_lock_contentions,
        .object_backing_lock_spins = object.object_backing_lock_spins,
        .object_property_lock_acquires = object.object_property_lock_acquires,
        .object_property_lock_contentions = object.object_property_lock_contentions,
        .object_property_lock_spins = object.object_property_lock_spins,
        .object_property_named_snapshot_acquires = object.object_property_named_snapshot_acquires,
        .object_property_receiver_set_acquires = object.object_property_receiver_set_acquires,
        .object_property_named_delete_acquires = object.object_property_named_delete_acquires,
        .object_property_other_acquires = object.object_property_other_acquires,
        .object_element_lock_acquires = object.object_element_lock_acquires,
        .object_element_lock_contentions = object.object_element_lock_contentions,
        .object_element_lock_spins = object.object_element_lock_spins,
        .worker_runs = contention_counters.worker_runs.load(.acquire),
        .worker_run_ns = contention_counters.worker_run_ns.load(.acquire),
        .worker_run_ns_max = contention_counters.worker_run_ns_max.load(.acquire),
        .thread_join_wait_ns = contention_counters.thread_join_wait_ns.load(.acquire),
        .lock_wait_ns = contention_counters.lock_wait_ns.load(.acquire),
        .condition_wait_ns = contention_counters.condition_wait_ns.load(.acquire),
        .property_wait_ns = contention_counters.property_wait_ns.load(.acquire),
    };
}

inline fn bumpContention(comptime field: []const u8) void {
    if (!contention_stats_enabled.load(.monotonic)) return;
    _ = @field(contention_counters, field).fetchAdd(1, .monotonic);
}

inline fn addContention(comptime field: []const u8, count: u64) void {
    if (count == 0 or !contention_stats_enabled.load(.monotonic)) return;
    _ = @field(contention_counters, field).fetchAdd(count, .monotonic);
}

pub inline fn recordArenaLockAcquire(spins: usize) void {
    bumpContention("arena_lock_acquires");
    if (spins > 0) {
        bumpContention("arena_lock_contentions");
        addContention("arena_lock_spins", @intCast(spins));
    }
}

pub inline fn recordEnvLockAcquire(spins: usize) void {
    bumpContention("env_lock_acquires");
    if (spins > 0) {
        bumpContention("env_lock_contentions");
        addContention("env_lock_spins", @intCast(spins));
    }
}

pub const EnvReadLockKind = enum {
    root,
    captured,
    other,
};

pub const EnvWriteLockKind = enum {
    private,
    root,
    captured,
    other,
};

/// Attribute Environment binding-table reads separately from writes and GC
/// marker synchronization. The category counters must sum to the read total;
/// the aggregate Environment acquire counter remains the source of truth for
/// all lock owners.
pub inline fn recordEnvReadLockAcquire(kind: EnvReadLockKind) void {
    bumpContention("env_read_lock_acquires");
    switch (kind) {
        .root => bumpContention("env_read_root_lock_acquires"),
        .captured => bumpContention("env_read_captured_lock_acquires"),
        .other => bumpContention("env_read_other_lock_acquires"),
    }
}

pub inline fn recordEnvWriteLockAcquire(kind: EnvWriteLockKind) void {
    bumpContention("env_write_lock_acquires");
    switch (kind) {
        .private => bumpContention("env_write_private_lock_acquires"),
        .root => bumpContention("env_write_root_lock_acquires"),
        .captured => bumpContention("env_write_captured_lock_acquires"),
        .other => bumpContention("env_write_other_lock_acquires"),
    }
}

pub inline fn recordEnvPrivateWriteElision() void {
    bumpContention("env_write_private_elisions");
}

pub inline fn recordEnvTraceLockAcquire() void {
    bumpContention("env_trace_lock_acquires");
}

pub inline fn recordWorkerChannelPush() void {
    bumpContention("worker_channel_pushes");
}

pub inline fn recordWorkerChannelPop() void {
    bumpContention("worker_channel_pops");
}

pub inline fn recordWorkerChannelEmptyPop() void {
    bumpContention("worker_channel_empty_pops");
}

pub inline fn recordWorkerChannelClose() void {
    bumpContention("worker_channel_closes");
}

inline fn startContentionWaitTimer() ?i96 {
    if (!contention_stats_enabled.load(.monotonic)) return null;
    return std.Io.Timestamp.now(agent.engineIo(), .awake).nanoseconds;
}

inline fn finishContentionWaitTimer(comptime field: []const u8, start_ns: ?i96) void {
    const start = start_ns orelse return;
    const elapsed = @as(u64, @intCast(@max(std.Io.Timestamp.now(agent.engineIo(), .awake).nanoseconds - start, 0)));
    _ = @field(contention_counters, field).fetchAdd(elapsed, .monotonic);
}

inline fn startLifecycleTimer() ?i96 {
    if (!lifecycle_stats_enabled.load(.monotonic) and !contention_stats_enabled.load(.monotonic)) return null;
    return std.Io.Timestamp.now(agent.engineIo(), .awake).nanoseconds;
}

inline fn finishLifecycleTimer(comptime field: []const u8, start_ns: ?i96) void {
    const start = start_ns orelse return;
    const elapsed = @as(u64, @intCast(@max(std.Io.Timestamp.now(agent.engineIo(), .awake).nanoseconds - start, 0)));
    _ = @field(contention_counters, field).fetchAdd(elapsed, .monotonic);
}

inline fn recordThreadJoinPark() void {
    if (!lifecycle_stats_enabled.load(.monotonic) and !contention_stats_enabled.load(.monotonic)) return;
    _ = contention_counters.thread_join_parks.fetchAdd(1, .monotonic);
}

inline fn finishWorkerRunTimer(start_ns: ?i96) void {
    const start = start_ns orelse return;
    const elapsed = @as(u64, @intCast(@max(std.Io.Timestamp.now(agent.engineIo(), .awake).nanoseconds - start, 0)));
    _ = contention_counters.worker_runs.fetchAdd(1, .monotonic);
    _ = contention_counters.worker_run_ns.fetchAdd(elapsed, .monotonic);
    var current = contention_counters.worker_run_ns_max.load(.monotonic);
    while (elapsed > current) {
        if (contention_counters.worker_run_ns_max.cmpxchgWeak(current, elapsed, .monotonic, .monotonic)) |observed| {
            current = observed;
            continue;
        }
        break;
    }
}

fn currentThreadRecord(self: *const Interpreter) ?*ThreadRecord {
    const raw = self.gc_realm_context orelse return null;
    const ctx: *Context = @ptrCast(@alignCast(raw));
    // A native callback may enter another Context and then return to this
    // worker. Keep its native identity alive, but use the nested realm's host
    // identity for the duration of that entry.
    if (t_current) |rec| if (rec.ctx == ctx) return rec;
    return ctx.main_js_thread;
}

pub fn currentThreadId(self: *const Interpreter) u64 {
    return if (currentThreadRecord(self)) |rec| rec.id else 0;
}

/// Only the realm host owns whole-run-loop quiescence and Context teardown.
/// A spawned Thread must publish its own completion without waiting for an
/// unrelated peer-owned task: that peer may be synchronously joining it.
pub fn isRealmHostThread(self: *const Interpreter) bool {
    return currentThreadId(self) == 0;
}

/// Resolving a pending asyncJoin runs the result's then getter on the
/// finishing Thread, but reserves jobs on the host queue. Its waitAsync
/// tickets must outlive this Thread and be harvested by that same host.
pub fn asyncWaiterDestination(self: *const Interpreter, queue: *promise.MicrotaskQueue) ?struct {
    entries: *std.ArrayListUnmanaged(interp.AsyncWaiterEntry),
    allocator: std.mem.Allocator,
} {
    const entries = self.async_waiters orelse return null;
    if (currentThreadRecord(self)) |rec| {
        if (rec.id != 0 and entries != &rec.ctx.async_waiters) {
            if (queue == &rec.ctx.microtasks)
                return .{ .entries = &rec.ctx.async_waiters, .allocator = self.arena };
            return .{ .entries = entries, .allocator = rec.ctx.gpa };
        }
    }
    return .{ .entries = entries, .allocator = self.arena };
}

test "jsthread contention stats reset and snapshot" {
    disableContentionStats();
    bumpContention("lock_contentions");
    finishContentionWaitTimer("lock_wait_ns", startContentionWaitTimer());
    try std.testing.expectEqual(@as(u64, 0), contentionStats().events());
    try std.testing.expectEqual(@as(u64, 0), contentionStats().waitNs());

    resetContentionStats();
    try std.testing.expectEqual(@as(u64, 0), contentionStats().events());
    try std.testing.expectEqual(@as(u64, 0), contentionStats().parks());
    try std.testing.expectEqual(@as(u64, 0), contentionStats().waitNs());

    bumpContention("lock_contentions");
    bumpContention("async_hold_queued");
    bumpContention("condition_async_waits");
    bumpContention("condition_async_settled");
    bumpContention("condition_waits");
    bumpContention("property_waits");
    bumpContention("property_wait_async_enqueued");
    bumpContention("property_wait_async_settled");
    bumpContention("thread_join_parks");
    bumpContention("lock_wait_parks");
    bumpContention("condition_wait_parks");
    bumpContention("property_wait_parks");
    bumpContention("task_pump_empty");
    bumpContention("task_pump_jobs");
    bumpContention("task_pump_async_hold_jobs");
    bumpContention("task_pump_condition_jobs");
    bumpContention("condition_queue_grows");
    bumpContention("condition_queue_compactions");
    recordWorkerChannelPush();
    recordWorkerChannelPop();
    recordWorkerChannelEmptyPop();
    recordWorkerChannelClose();
    recordArenaLockAcquire(3);
    recordEnvLockAcquire(5);
    object_profile.recordBackingLockAcquire(7);
    object_profile.recordPropertyLockAcquire(11, .other);
    object_profile.recordElementLockAcquire(13);
    finishContentionWaitTimer("thread_join_wait_ns", 0);
    finishContentionWaitTimer("lock_wait_ns", 0);
    finishContentionWaitTimer("condition_wait_ns", 0);
    finishContentionWaitTimer("property_wait_ns", 0);
    finishWorkerRunTimer(0);

    const stats = contentionStats();
    try std.testing.expectEqual(@as(u64, 6), stats.events());
    try std.testing.expectEqual(@as(u64, 4), stats.parks());
    try std.testing.expectEqual(@as(u64, 2), stats.asyncWaits());
    try std.testing.expectEqual(@as(u64, 2), stats.asyncSettled());
    try std.testing.expectEqual(@as(u64, 1), stats.task_pump_empty);
    try std.testing.expectEqual(@as(u64, 1), stats.task_pump_jobs);
    try std.testing.expectEqual(@as(u64, 1), stats.task_pump_async_hold_jobs);
    try std.testing.expectEqual(@as(u64, 1), stats.task_pump_condition_jobs);
    try std.testing.expectEqual(@as(u64, 1), stats.condition_queue_grows);
    try std.testing.expectEqual(@as(u64, 1), stats.condition_queue_compactions);
    try std.testing.expectEqual(@as(u64, 1), stats.worker_channel_pushes);
    try std.testing.expectEqual(@as(u64, 1), stats.worker_channel_pops);
    try std.testing.expectEqual(@as(u64, 1), stats.worker_channel_empty_pops);
    try std.testing.expectEqual(@as(u64, 1), stats.worker_channel_closes);
    try std.testing.expectEqual(@as(u64, 1), stats.arena_lock_acquires);
    try std.testing.expectEqual(@as(u64, 1), stats.arena_lock_contentions);
    try std.testing.expectEqual(@as(u64, 3), stats.arena_lock_spins);
    try std.testing.expectEqual(@as(u64, 1), stats.worker_runs);
    try std.testing.expect(stats.worker_run_ns > 0);
    try std.testing.expectEqual(stats.worker_run_ns, stats.worker_run_ns_max);
    try std.testing.expectEqual(@as(u64, 1), stats.env_lock_acquires);
    try std.testing.expectEqual(@as(u64, 1), stats.env_lock_contentions);
    try std.testing.expectEqual(@as(u64, 5), stats.env_lock_spins);
    try std.testing.expectEqual(@as(u64, 1), stats.object_backing_lock_acquires);
    try std.testing.expectEqual(@as(u64, 1), stats.object_backing_lock_contentions);
    try std.testing.expectEqual(@as(u64, 7), stats.object_backing_lock_spins);
    try std.testing.expectEqual(@as(u64, 1), stats.object_property_lock_acquires);
    try std.testing.expectEqual(@as(u64, 1), stats.object_property_lock_contentions);
    try std.testing.expectEqual(@as(u64, 11), stats.object_property_lock_spins);
    try std.testing.expectEqual(@as(u64, 1), stats.object_property_other_acquires);
    try std.testing.expectEqual(stats.object_property_lock_acquires, stats.object_property_named_snapshot_acquires + stats.object_property_receiver_set_acquires + stats.object_property_named_delete_acquires + stats.object_property_other_acquires);
    try std.testing.expectEqual(@as(u64, 1), stats.object_element_lock_acquires);
    try std.testing.expectEqual(@as(u64, 1), stats.object_element_lock_contentions);
    try std.testing.expectEqual(@as(u64, 13), stats.object_element_lock_spins);
    try std.testing.expect(stats.thread_join_wait_ns > 0);
    try std.testing.expect(stats.lock_wait_ns > 0);
    try std.testing.expect(stats.condition_wait_ns > 0);
    try std.testing.expect(stats.property_wait_ns > 0);
    try std.testing.expectEqual(stats.thread_join_wait_ns + stats.lock_wait_ns + stats.condition_wait_ns + stats.property_wait_ns, stats.waitNs());

    resetContentionStats();
    try std.testing.expectEqual(@as(u64, 0), contentionStats().events());
    try std.testing.expectEqual(@as(u64, 0), contentionStats().parks());
    try std.testing.expectEqual(@as(u64, 0), contentionStats().asyncWaits());
    try std.testing.expectEqual(@as(u64, 0), contentionStats().asyncSettled());
    try std.testing.expectEqual(@as(u64, 0), contentionStats().task_pump_empty);
    try std.testing.expectEqual(@as(u64, 0), contentionStats().task_pump_jobs);
    try std.testing.expectEqual(@as(u64, 0), contentionStats().task_pump_async_hold_jobs);
    try std.testing.expectEqual(@as(u64, 0), contentionStats().task_pump_condition_jobs);
    try std.testing.expectEqual(@as(u64, 0), contentionStats().condition_queue_grows);
    try std.testing.expectEqual(@as(u64, 0), contentionStats().condition_queue_compactions);
    try std.testing.expectEqual(@as(u64, 0), contentionStats().worker_channel_pushes);
    try std.testing.expectEqual(@as(u64, 0), contentionStats().worker_channel_pops);
    try std.testing.expectEqual(@as(u64, 0), contentionStats().worker_channel_empty_pops);
    try std.testing.expectEqual(@as(u64, 0), contentionStats().worker_channel_closes);
    try std.testing.expectEqual(@as(u64, 0), contentionStats().arena_lock_acquires);
    try std.testing.expectEqual(@as(u64, 0), contentionStats().arena_lock_contentions);
    try std.testing.expectEqual(@as(u64, 0), contentionStats().arena_lock_spins);
    try std.testing.expectEqual(@as(u64, 0), contentionStats().env_lock_acquires);
    try std.testing.expectEqual(@as(u64, 0), contentionStats().env_lock_contentions);
    try std.testing.expectEqual(@as(u64, 0), contentionStats().env_lock_spins);
    try std.testing.expectEqual(@as(u64, 0), contentionStats().env_read_lock_acquires);
    try std.testing.expectEqual(@as(u64, 0), contentionStats().env_read_root_lock_acquires);
    try std.testing.expectEqual(@as(u64, 0), contentionStats().env_read_captured_lock_acquires);
    try std.testing.expectEqual(@as(u64, 0), contentionStats().env_read_other_lock_acquires);
    try std.testing.expectEqual(@as(u64, 0), contentionStats().env_write_lock_acquires);
    try std.testing.expectEqual(@as(u64, 0), contentionStats().env_write_private_lock_acquires);
    try std.testing.expectEqual(@as(u64, 0), contentionStats().env_write_root_lock_acquires);
    try std.testing.expectEqual(@as(u64, 0), contentionStats().env_write_captured_lock_acquires);
    try std.testing.expectEqual(@as(u64, 0), contentionStats().env_write_other_lock_acquires);
    try std.testing.expectEqual(@as(u64, 0), contentionStats().env_write_private_elisions);
    try std.testing.expectEqual(@as(u64, 0), contentionStats().env_trace_lock_acquires);
    try std.testing.expectEqual(@as(u64, 0), contentionStats().object_backing_lock_acquires);
    try std.testing.expectEqual(@as(u64, 0), contentionStats().object_backing_lock_contentions);
    try std.testing.expectEqual(@as(u64, 0), contentionStats().object_backing_lock_spins);
    try std.testing.expectEqual(@as(u64, 0), contentionStats().object_property_lock_acquires);
    try std.testing.expectEqual(@as(u64, 0), contentionStats().object_property_lock_contentions);
    try std.testing.expectEqual(@as(u64, 0), contentionStats().object_property_lock_spins);
    try std.testing.expectEqual(@as(u64, 0), contentionStats().object_element_lock_acquires);
    try std.testing.expectEqual(@as(u64, 0), contentionStats().object_element_lock_contentions);
    try std.testing.expectEqual(@as(u64, 0), contentionStats().object_element_lock_spins);
    try std.testing.expectEqual(@as(u64, 0), contentionStats().waitNs());
    disableContentionStats();
}

test "jsthread lifecycle profile excludes full contention counters" {
    // Other sharded tests can leave a completed full-profile snapshot behind.
    // Establish a clean disabled baseline before proving that lifecycle-only
    // recording does not populate the full contention counters.
    resetContentionStats();
    disableContentionStats();
    resetLifecycleStats();
    recordThreadJoinPark();
    finishLifecycleTimer("thread_join_wait_ns", 0);
    finishWorkerRunTimer(0);
    const stats = contentionStats();
    try std.testing.expectEqual(@as(u64, 1), stats.thread_join_parks);
    try std.testing.expect(stats.thread_join_wait_ns > 0);
    try std.testing.expectEqual(@as(u64, 1), stats.worker_runs);
    try std.testing.expect(stats.worker_run_ns > 0);
    try std.testing.expectEqual(@as(u64, 0), stats.events());
    try std.testing.expectEqual(@as(u64, 0), stats.object_backing_lock_acquires);
    try std.testing.expectEqual(@as(u64, 0), stats.object_property_lock_acquires);
    try std.testing.expectEqual(@as(u64, 0), stats.object_element_lock_acquires);
    disableLifecycleStats();
}

fn realmObjectProto(ctx: *Context) ?*value.Object {
    const obj_ctor = ctx.env.get("Object") orelse return null;
    if (!obj_ctor.isObject()) return null;
    const p = obj_ctor.asObj().getOwn("prototype") orelse return null;
    return if (p.isObject()) p.asObj() else null;
}

fn realmFunctionProto(ctx: *Context) ?*value.Object {
    const fn_ctor = ctx.env.get("Function") orelse return null;
    if (!fn_ctor.isObject()) return null;
    const p = fn_ctor.asObj().getOwn("prototype") orelse return null;
    return if (p.isObject()) p.asObj() else null;
}

/// Install the `Thread` global into an `enable_threads` Context. Called by
/// `Context.createWith` while still single-threaded.
pub fn installThreadAPI(ctx: *Context) !void {
    const a = ctx.arena();
    const rs = ctx.root_shape;
    const obj_proto = realmObjectProto(ctx);
    const fn_proto = realmFunctionProto(ctx);

    const proto = try gc_mod.allocObj(a);
    proto.* = .{ .proto = obj_proto };
    try interp.setNative(a, rs, proto, "join", 0, threadJoinFn);
    try interp.setNative(a, rs, proto, "asyncJoin", 0, threadAsyncJoinFn);
    try interp.setNativeGetter(a, rs, proto, "id", threadIdGetter);
    try setTag(ctx, proto, "Thread");

    const ctor = try gc_mod.allocObj(a);
    ctor.* = .{ .native = threadCtorFn, .native_ctor = true, .private_data = ctx, .proto = fn_proto };
    try interp.installNativeProps(a, rs, ctor, "Thread", 1);
    try ctor.setOwn(a, rs, "prototype", Value.obj(proto));
    try ctor.setAttr(a, "prototype", .{ .writable = false, .enumerable = false, .configurable = false });
    try interp.setConstructor(a, rs, proto, ctor);
    try interp.setNativeGetter(a, rs, ctor, "current", threadCurrentGetter);
    try interp.setNative(a, rs, ctor, "restrict", 1, threadRestrictFn);

    try ctx.env.put("Thread", Value.obj(ctor));
    try ctx.global_object.setOwn(a, rs, "Thread", Value.obj(ctor));
    try ctx.global_object.setAttr(a, "Thread", .{ .writable = true, .enumerable = false, .configurable = true });

    // The main thread's record: id 0, never "joinable-blocking" (done from
    // birth, so a stray main.join() returns undefined instead of hanging).
    try ctx.reserveJsThreadsLocked(1);
    const main_rec = try a.create(ThreadRecord);
    main_rec.* = .{ .id = 0, .gil = ctx.gil.?, .ctx = ctx, .done = true, .exited = true, .microtasks = &ctx.microtasks };
    main_rec.js_obj = try makeWrapperWithProto(ctx, main_rec, proto);
    ctx.main_js_thread = main_rec;
    ctx.js_threads.appendAssumeCapacity(main_rec);

    try installSyncAPI(ctx);
    try installConcurrentAccessError(ctx);
}

/// The `ConcurrentAccessError` global error constructor (PR-249: thrown by
/// enforced access to a `Thread.restrict`ed object). Rides the engine's
/// realm-owned error machinery, chained under %Error%.
fn installConcurrentAccessError(ctx: *Context) !void {
    const a = ctx.arena();
    const rs = ctx.root_shape;
    const name = "ConcurrentAccessError";
    const base_v = ctx.env.get("Error") orelse return;
    if (!base_v.isObject()) return;
    const base_proto_v = base_v.asObj().getOwn("prototype") orelse return;
    if (!base_proto_v.isObject()) return;

    const ctor = try gc_mod.allocObj(a);
    ctor.* = .{ .private_data = @ptrCast(&ctx.env), .proto = base_v.asObj() };
    try ctor.setErrorCtor(a, name);
    try interp.installNativeProps(a, rs, ctor, name, 1);
    const proto = try gc_mod.allocObj(a);
    proto.* = .{ .proto = base_proto_v.asObj() };
    const ro = value.PropAttr{ .writable = true, .enumerable = false, .configurable = true };
    try proto.setOwn(a, rs, "name", Value.str("ConcurrentAccessError"));
    try proto.setAttr(a, "name", ro);
    try proto.setOwn(a, rs, "message", Value.str(""));
    try proto.setAttr(a, "message", ro);
    try proto.setOwn(a, rs, "constructor", Value.obj(ctor));
    try proto.setAttr(a, "constructor", ro);
    try ctor.setOwn(a, rs, "prototype", Value.obj(proto));
    try ctor.setAttr(a, "prototype", .{ .writable = false, .enumerable = false, .configurable = false });
    ctx.env.installErrorIntrinsic(interp.ErrorIntrinsics.index(name).?, ctor, proto);
    try ctx.env.put(name, Value.obj(ctor));
    try ctx.global_object.setOwn(a, rs, name, Value.obj(ctor));
    try ctx.global_object.setAttr(a, name, .{ .writable = true, .enumerable = false, .configurable = true });
}

fn makeWrapperWithProto(ctx: *Context, rec: *ThreadRecord, proto: ?*value.Object) !*value.Object {
    const a = ctx.arena();
    const o = try gc_mod.allocObj(a);
    o.* = .{ .private_data = rec, .private_data_tag = .jsthread_thread, .proto = proto };
    return o;
}

fn makeWrapper(ctx: *Context, rec: *ThreadRecord) !*value.Object {
    const proto: ?*value.Object = if (ctx.env.get("Thread")) |c|
        if (c.isObject())
            if (c.asObj().getOwn("prototype")) |p|
                if (p.isObject()) p.asObj() else null
            else
                null
        else
            null
    else
        null;
    return makeWrapperWithProto(ctx, rec, proto);
}

fn recordOf(self: *Interpreter, this: Value) ?*ThreadRecord {
    _ = self;
    if (!this.isObject()) return null;
    const obj = this.asObj();
    if (obj.private_data_tag != .jsthread_thread) return null;
    const pd = obj.private_data orelse return null;
    return @ptrCast(@alignCast(pd));
}

/// The registry is stable under api_lock; completion is independently guarded
/// by each record's join_mutex. Preserve the admission boundary at done even
/// when join settlement or native-thread exit is still in progress.
fn liveThreadCountLocked(records: []const *ThreadRecord) u32 {
    const io = agent.engineIo();
    var live: u32 = 0;
    for (records) |rec| {
        rec.join_mutex.lockUncancelable(io);
        const done = rec.done;
        rec.join_mutex.unlock(io);
        if (!done) live += 1;
    }
    return live;
}

/// `new Thread(fn, ...args)` — spawn fn on a new OS thread in this realm.
fn threadCtorFn(ctx_ptr: *anyopaque, this: Value, args: []const Value) value.HostError!Value {
    _ = this;
    const self: *Interpreter = @ptrCast(@alignCast(ctx_ptr));
    if (self.new_target.isUndefined()) return self.throwError("TypeError", "calling Thread constructor without new is invalid");
    const native = self.active_native orelse return self.throwError("TypeError", "Thread constructor lost its context");
    const ctx: *Context = @ptrCast(@alignCast(native.private_data.?));
    const g = ctx.gil orelse return self.throwError("TypeError", "Thread requires an enable_threads Context");

    const fn_v = if (args.len > 0) args[0] else Value.undef();
    if (!fn_v.isCallable())
        return self.throwError("TypeError", "Thread constructor requires a callable argument");
    // Read the immutable intrinsic `Thread.prototype` slot BEFORE acquiring
    // `g.api_lock` so user JS / getters never run under the spinlock and no
    // unregistered `Interpreter` is constructed.
    const thread_proto: ?*value.Object = if (native.getOwn("prototype")) |p|
        if (p.isObject()) p.asObj() else null
    else
        null;

    // Root all GC-managed inputs and newly allocated wrapper across allocations
    // before publishing to `ctx.js_threads` (#267).
    const root_mark = self.gc_temp_roots.items.len;
    defer self.restoreTempRoots(root_mark);
    const fn_root = try self.pushTempRoot(fn_v);
    const proto_root: ?usize = if (thread_proto) |p| try self.pushTempRoot(Value.obj(p)) else null;
    const args_root_mark = if (args.len > 1) try self.pushTempRootSlice(args[1..]) else 0;

    // Pre-reserve a park-record slot BEFORE spawning so `registerPark` inside
    // `threadMain` never silently fails on OOM.
    try g.reserveParkCapacity(1);

    const AdmissionErr = enum { none, terminated, capped };
    // Quick pre-check under `api_lock` before reserving OS thread quota so a
    // capped or closed realm never touches runtime thread quota or burns a TID.
    // Never call `self.throwError` while holding spinlock `g.api_lock` (#267).
    const pre_err: AdmissionErr = blk: {
        g.lockApi();
        defer g.unlockApi();
        if (g.thread_starts_closed) break :blk .terminated;
        if (ctx.max_js_threads) |cap| {
            if (g.live_thread_count.load(.acquire) >= cap) break :blk .capped;
        }
        if (g.next_thread_id > 0x7ffe) break :blk .capped;
        break :blk .none;
    };
    switch (pre_err) {
        .none => {},
        .terminated => return self.throwError("Error", "worker terminated"),
        .capped => return self.throwError("RangeError", "too many live Threads (or thread-ID space exhausted)"),
    }

    // Reserve runtime thread quota BEFORE pre-allocating `entry_args` so OOM
    // during startup argument copy cancels the reservation and accounts the
    // failure, while keeping all allocations outside spinlock `api_lock` (#244).
    var spawn = runtime_threads.SpawnReservation(.javascript_thread).reserve(.{ .stack_size = 64 << 20 }) catch
        return self.throwError("Error", "Thread: could not spawn OS thread");
    var spawn_started = false;
    errdefer if (!spawn_started) spawn.cancel();

    // Pre-allocate ThreadRecord, microtask queue, entry_args, and JS wrapper
    // BEFORE acquiring spinlock `g.api_lock` so no heap/GC allocation or
    // sleepable mutex occurs under `api_lock` (#244).
    const a = ctx.arena();
    const entry_args = try ctx.gpa.alloc(Value, if (args.len > 1) args.len - 1 else 0);
    var entry_args_owned = false;
    errdefer if (!entry_args_owned) ctx.gpa.free(entry_args);
    const r = try a.create(ThreadRecord);
    r.* = .{ .id = 0, .gil = g, .ctx = ctx };
    const live_proto = if (proto_root) |pr| self.tempRoot(pr, Value.obj(thread_proto.?)).asObj() else null;
    const js_obj = makeWrapperWithProto(ctx, r, live_proto) catch return error.OutOfMemory;
    const obj_root = try self.pushTempRoot(Value.obj(js_obj));
    r.js_obj = js_obj;
    r.entry_function = self.tempRoot(fn_root, fn_v);
    r.entry_args = entry_args;
    r.microtasks = try a.create(promise.MicrotaskQueue);
    r.microtasks.?.* = .{};
    r.interpreter_registration = try ctx.prepareActiveInterpreter();
    var reg_owned = false;
    errdefer if (!reg_owned) r.interpreter_registration.?.cancel();
    const queue_alloc = if (ctx.gc != null) ctx.gpa else a;
    if (ctx.parallel_js) ctx.microtasks.acquire();
    ctx.microtasks.prepareTransfer(queue_alloc, &r.microtask_transfer) catch |err| {
        if (ctx.parallel_js) ctx.microtasks.release();
        return err;
    };
    if (ctx.parallel_js) ctx.microtasks.release();
    var transfer_owned = false;
    errdefer if (!transfer_owned) cancelUnusedThreadTransfer(r);

    // Reload every rooted value right before publishing under `api_lock` so a
    // moving GC during pre-allocation leaves zero stale pointers in `r` (#267).
    r.js_obj = self.tempRoot(obj_root, Value.obj(js_obj)).asObj();
    r.entry_function = self.tempRoot(fn_root, fn_v);
    for (entry_args, 0..) |*slot, i| {
        slot.* = self.tempRoot(args_root_mark + i, args[1 + i]);
    }

    // The cap-check → id-claim → list-append must be one atomic transaction:
    // two concurrent constructions (once the GIL is dropped during bytecode)
    // must not both pass the live cap or claim the same `next_thread_id`. The
    // API lock serializes this independently of the execution GIL. No JS runs
    // inside, so there is no reentrancy back into the lock.
    // Release the spinlock `api_lock` BEFORE starting the OS thread
    // so no spinlock is ever held across OS thread creation.
    var commit_err: AdmissionErr = .none;
    const rec = blk: {
        g.lockApi();
        defer g.unlockApi();

        // Re-check live cap and id-space under `api_lock` after unlocked setup.
        if (g.thread_starts_closed) {
            commit_err = .terminated;
            break :blk r;
        }
        if (ctx.max_js_threads) |cap| {
            if (g.live_thread_count.load(.acquire) >= cap) {
                commit_err = .capped;
                break :blk r;
            }
        }
        if (g.next_thread_id > 0x7ffe) {
            commit_err = .capped;
            break :blk r;
        }

        try ctx.reserveJsThreadsLocked(1);
        r.id = g.next_thread_id;
        g.next_thread_id += 1;
        _ = g.live_thread_count.fetchAdd(1, .acq_rel);
        r.live_thread_counted = true;
        gc_mod.barrierValue(r.entry_function);
        for (r.entry_args) |arg| gc_mod.barrierValue(arg);
        if (r.js_obj) |o| gc_mod.barrierCell(o);
        ctx.js_threads.appendAssumeCapacity(r);
        entry_args_owned = true;
        reg_owned = true;
        transfer_owned = true;
        if (ctx.js_threads.items.len >= 3) ctx.enableCooperativeGcTracking();
        break :blk r;
    };
    switch (commit_err) {
        .none => {},
        .terminated => return self.throwError("Error", "worker terminated"),
        .capped => return self.throwError("RangeError", "too many live Threads (or thread-ID space exhausted)"),
    }

    spawn_started = true;
    const spawned = spawn.start(
        &rec.start_cancellation,
        threadMain,
        .{rec},
        threadStartCanceled,
        .{rec},
    ) catch {
        // A peer may already be waiting on this published record. Preserve
        // its position and signal exit through the normal join protocol.
        threadSpawnFailed(rec);
        return self.throwError("Error", "Thread: could not spawn OS thread");
    };
    g.lockApi();
    rec.thread = spawned;
    g.unlockApi();
    return self.tempRoot(obj_root, Value.obj(rec.js_obj.?));
}

/// Context teardown cancels only Threads that have not won their initial
/// runnable slot. Running Threads retain the ordinary stop/checkpoint path.
pub fn cancelQueuedThreadStarts(ctx: *Context) void {
    // Close admission in the constructor's critical section. The array is
    // now stable, but a parent may still be publishing a child's OS handle.
    // Cancel through the record's pre-spawn token without reading the handle
    // or taking the scheduler mutex under the API lock.
    const g = ctx.gil.?;
    g.lockApi();
    g.thread_starts_closed = true;
    g.unlockApi();
    for (ctx.js_threads.items) |rec| {
        if (rec.id != 0) _ = rec.start_cancellation.cancel();
    }
}

/// Acquire the realm GIL for a terminating thread's completion/settlement
/// section (`publishThreadCompletion` + asyncJoin reaction routing) without
/// stalling a mid-script parallel collector. `Gil.acquire` blocks in native
/// mutex code, publishing no roots; when several threads terminate together
/// (the termination-reaction profile) they serialize here, and a blocked one
/// that never republishes its precise roots for the collector's next
/// generation makes `driveParallelCollection` exhaust its budget and abort —
/// the low-frequency threadfuzz-midgc "did not finish a parallel collection"
/// flake. This thread's interpreter roots are stable at this point (it runs no
/// JS until the lock is held, and its live values — `result`/`exception`, and
/// `rec.pending_joins` traced via `ctx.js_threads` — are already in the
/// collector-visible precise set), so servicing the same root-publication hook
/// the sync-wait parkers use between short backoffs lets the collector count
/// this thread and converge, rather than blocking it out. Mirrors the
/// lock/property-wait pump loops.
fn acquireGilForTeardown(self: *Interpreter, g: *gil_mod.Gil) void {
    while (!g.tryAcquire()) {
        // No waiter/lock state held here, so publishing precise roots for any
        // open collector generation is safe. Back off briefly rather than
        // yield-spinning so the GIL holder and the collector keep a core under
        // the oversubscription that makes this path flake in CI.
        self.serviceMutatorStopSafepoint();
        self.serviceGcSafepoint();
        {
            var blocking = runtime_threads.beginBlocking();
            defer blocking.end();
            std.Io.sleep(agent.engineIo(), .fromMilliseconds(1), .awake) catch {};
        }
    }
}

fn threadMain(rec: *ThreadRecord) void {
    const profile_started = startLifecycleTimer();
    defer finishWorkerRunTimer(profile_started);
    const g = rec.gil;
    defer markThreadExited(rec);
    if (rec.ctx.parallel_js) _ = rec.ctx.parallel_worker_count.fetchAdd(1, .acq_rel);
    defer {
        if (rec.ctx.parallel_js) _ = rec.ctx.parallel_worker_count.fetchSub(1, .acq_rel);
    }
    if (!rec.ctx.parallel_js) g.acquire();
    defer if (!rec.ctx.parallel_js) g.release();
    // GIL-mode queue state must be inspected before releasing the GIL too.
    defer cancelUnusedThreadTransfer(rec);
    const gc_saved = gc_mod.setActiveContext(rec.ctx);
    defer gc_mod.restoreActiveContext(gc_saved);
    const sa_saved = strcell.setActiveArena(rec.ctx.arena());
    defer _ = strcell.setActiveArena(sa_saved);
    // Register this spawned thread's native-stack scan boundary. Mid-script
    // collection is gated off while any JS thread is running (a parked thread's
    // stack is not scanned yet — the M3 safepoint protocol), so this is hygiene
    // for the future, not yet load-bearing.
    const ss_saved = stack_scan.enter(@frameAddress());
    defer stack_scan.leave(ss_saved);
    // Publish this thread's park record so a mid-script collection on another
    // thread can root our native stack while we are parked. Registered/
    // unregistered under the GIL (held here); the defer runs before the final
    // `g.release()` above (LIFO), i.e. while we still hold the lock and before
    // our stack is torn down.
    if (rec.ctx.parallel_js) g.acquire();
    const park_registered = if (g.registerPark(stack_scan.parkRecord())) |_| true else |_| false;
    if (rec.ctx.parallel_js) g.release();
    if (!park_registered) {
        // In GIL mode we already hold `g`, and our outer defers already run
        // `cancelUnusedThreadTransfer(rec)` and `markThreadExited(rec)` (#258).
        threadStartCanceledLocked(rec, false);
        return;
    }
    defer {
        if (rec.ctx.parallel_js) g.acquire();
        g.unregisterPark(stack_scan.parkRecord());
        if (rec.ctx.parallel_js) g.release();
    }
    t_current = rec;
    defer t_current = null;
    defer clearThreadLocalValuesForCurrentThread(rec);
    // A per-thread interpreter over the SHARED realm: same arena, environment,
    // global object, and shapes (safe under the GIL), with its own job queues.
    // join() performs the joiner's completion checkpoint before observing the
    // result, which is the only cross-thread microtask drain point.
    // Both queue storage and registry capacity were prepared before spawn.
    // Entering the collector-visible registry cannot now lose pending joins to
    // startup OOM. The entry callable/arguments stay rooted in the ThreadRecord.
    const microtasks = rec.microtasks.?;
    var async_waiters: std.ArrayListUnmanaged(interp.AsyncWaiterEntry) = .empty;
    // The collector borrows this list until popActiveInterpreter completes.
    defer async_waiters.deinit(rec.ctx.gpa);
    var machine: Interpreter = undefined;
    rec.interpreter_registration.?.activate(&machine);
    defer rec.ctx.popActiveInterpreter(&machine);
    machine.microtasks = microtasks;
    machine.async_waiters = &async_waiters;
    const ai_saved = gc_mod.setActiveInterpreter(&machine);
    defer _ = gc_mod.setActiveInterpreter(ai_saved);
    // A spawned Thread gets no step ceiling. The count is a runaway proxy only
    // for work whose duration this interpreter controls, and a worker parked or
    // spinning on a peer's signal accumulates steps at a rate that peer sets —
    // so a lifetime cap fails correct programs for running too long, and
    // raising the constant only moves the failure. This thread is already
    // bounded by join, termination, and the wall-clock watchdog.
    machine.step_budget = std.math.maxInt(u64);
    defer machine.abandonTimers();
    var threw = false;
    var checkpoint_failed = false;
    if (machine.callValueWithThis(rec.entry_function, rec.entry_args, Value.undef())) |out| {
        // The running native stack is not a precise peer root. Publish into
        // the join-mutex-protected record before any GC-capable checkpoint,
        // while leaving `done` false so observers cannot see completion early.
        rootThreadResult(rec, out);
        // Thread-local async waiters are owned by this interpreter. If a thread
        // returns a pending Atomics.waitAsync promise, asyncJoin can assimilate
        // the promise object but cannot harvest this soon-to-be-destroyed
        // waiter list, so run the thread's final settlement checkpoint before
        // publishing completion.
        machine.drainAgentCheckpoint() catch |err| {
            checkpoint_failed = true;
            rootThreadResult(rec, joinSettlementFailure(rec.ctx, &machine, err));
            threw = true;
            machine.abandonAsyncWaiters();
            abandonPropAsyncQueue(&machine, microtasks);
        };
    } else |err| {
        // Preserve the body exception before a draining callback can overwrite
        // the interpreter exception slot or moving GC can rewrite the value.
        rootThreadResult(rec, switch (err) {
            error.OutOfMemory => outOfMemoryCompletionValue(rec.ctx),
            else => machine.exception,
        });
        checkpoint_failed = err != error.Throw;
        if (!checkpoint_failed) machine.drainHostMicrotasks() catch {
            checkpoint_failed = true;
        };
        if (async_waiters.items.len > 0) {
            machine.abandonAsyncWaiters();
        }
        abandonPropAsyncQueue(&machine, microtasks);
        threw = true;
    }
    // Settle asyncJoin promises on this (the settling) thread, then drain
    // the reactions it just queued. `publishThreadCompletion` snapshots the
    // pending join list under `join_mutex`; JS/promise work runs after release.
    if (rec.ctx.parallel_js) acquireGilForTeardown(&machine, g);
    defer if (rec.ctx.parallel_js) g.release();
    std.debug.assert(async_waiters.items.len == 0);
    machine.async_waiter_exit_queue = &rec.ctx.microtasks;
    var pending_joins = publishThreadCompletion(rec, threw, threadResult(rec));
    defer {
        finishThreadJoinSettlement(rec);
        pending_joins.deinit(rec.ctx.gpa);
    }
    // `rec.result` and `rec.settling_joins` remain the authoritative precise
    // roots. Reload each result after earlier settlements may have moved it.
    settleThreadJoins(rec, &machine, pending_joins.items, threw);
    if (!checkpoint_failed) machine.drainHostMicrotasks() catch |err| {
        // asyncJoin already owns the original completion. Publish this distinct
        // unowned checkpoint failure through the pre-reserved queue handoff;
        // the realm observes it before running the untouched local suffix.
        rec.microtask_transfer.failure = err;
    };
    transferPropAsyncQueue(&machine, rec, microtasks, &rec.ctx.microtasks);
    // Pending prop-async tickets now target the realm queue, but another peer
    // may already have removed one of this thread's tickets from the global
    // table and be about to settle it. Publish "local queue closed" before the
    // final flush, under the same mutex that late settlement checks, so such a
    // peer either appends before this flush or reroutes to the realm queue.
    {
        const io = agent.engineIo();
        rec.join_mutex.lockUncancelable(io);
        rec.microtasks = null;
        rec.join_mutex.unlock(io);
    }
    // Flush any reactions a peer routed into this thread's local queue after the
    // final drain above (e.g. a nested-asyncJoin or removed prop-async ticket
    // settling here in the teardown window) into the realm queue, which the host
    // keeps draining — otherwise they strand when this queue is abandoned below.
    // Serialized with peer enqueues by the source and destination queue locks
    // under no-GIL (a direct transfer in GIL mode).
    transferMicrotasks(rec.ctx, microtasks, &rec.ctx.microtasks, &rec.microtask_transfer);
    microtasks.deinit();
}

fn cancelStartupReservations(rec: *ThreadRecord) void {
    cancelUnusedThreadTransfer(rec);
    if (rec.interpreter_registration) |*reservation| {
        reservation.cancel();
        rec.interpreter_registration = null;
    }
    std.debug.assert(rec.microtasks.?.isEmpty());
    if (rec.microtasks) |q| q.deinit();
    rec.microtasks = null;
    rootThreadResult(rec, Value.undef());
}

fn threadSpawnFailed(rec: *ThreadRecord) void {
    cancelStartupReservations(rec);
    const io = agent.engineIo();
    rec.join_mutex.lockUncancelable(io);
    defer rec.join_mutex.unlock(io);
    // The constructor never returned the wrapper, so no join can be pending.
    std.debug.assert(rec.pending_joins.items.len == 0);
    rec.js_obj = null;
    rec.done = true;
    if (rec.live_thread_counted) {
        rec.live_thread_counted = false;
        _ = rec.gil.live_thread_count.fetchSub(1, .acq_rel);
    }
    rec.exited = true;
    rec.done_cond.broadcast(io);
}

fn threadStartCanceledLocked(rec: *ThreadRecord, mark_exited: bool) void {
    cancelStartupReservations(rec);
    var pending = publishThreadCompletion(rec, false, Value.undef());
    var machine = rec.ctx.interpreter();
    for (pending.items) |*join| join.settlement.cancel(&machine);
    machine.deinit();
    finishThreadJoinSettlement(rec);
    pending.deinit(rec.ctx.gpa);
    if (mark_exited) markThreadExited(rec);
}

fn threadStartCanceled(rec: *ThreadRecord) void {
    // The scheduler invokes this instead of threadMain. Serialized realms
    // rely on the GIL for queue reservations and completion notifications.
    if (!rec.ctx.parallel_js) rec.gil.acquire();
    defer if (!rec.ctx.parallel_js) rec.gil.release();
    threadStartCanceledLocked(rec, true);
}

fn transferMicrotasks(ctx: *Context, from: *promise.MicrotaskQueue, to: *promise.MicrotaskQueue, transfer: *promise.MicrotaskTransfer) void {
    if (from == to) return;
    if (ctx.parallel_js) {
        const from_addr = @intFromPtr(from);
        const to_addr = @intFromPtr(to);
        const source_first = from_addr < to_addr;
        if (source_first) {
            from.acquire();
            to.acquire();
        } else {
            to.acquire();
            from.acquire();
        }
        to.publishTransfer(from, transfer);
        if (source_first) {
            to.release();
            from.release();
        } else {
            from.release();
            to.release();
        }
        return;
    }
    to.publishTransfer(from, transfer);
}

fn cancelUnusedThreadTransfer(rec: *ThreadRecord) void {
    const queue = &rec.ctx.microtasks;
    if (rec.ctx.parallel_js) queue.acquire();
    defer if (rec.ctx.parallel_js) queue.release();
    // Startup failures have no committed local jobs, but must release their
    // constructor reservation. Successful transfer may already be consumed by
    // the host; neither queued nor consumed ownership belongs to this thread.
    if (rec.microtask_transfer.state == .reserved)
        queue.cancelTransfer(&rec.microtask_transfer);
}

fn rootThreadResult(rec: *ThreadRecord, result: Value) void {
    gc_mod.barrierValue(result);
    const io = agent.engineIo();
    rec.join_mutex.lockUncancelable(io);
    std.debug.assert(!rec.done);
    rec.result = result;
    rec.entry_function = Value.undef();
    // The parallel tracer borrows the slice under this same mutex. Detach
    // before freeing it, including when a checkpoint replaces a first result.
    const args = rec.entry_args;
    rec.entry_args = &.{};
    rec.join_mutex.unlock(io);
    rec.ctx.gpa.free(args);
}

fn threadResult(rec: *ThreadRecord) Value {
    const io = agent.engineIo();
    rec.join_mutex.lockUncancelable(io);
    defer rec.join_mutex.unlock(io);
    return rec.result;
}

fn publishThreadCompletion(rec: *ThreadRecord, threw: bool, result: Value) std.ArrayListUnmanaged(PendingJoin) {
    gc_mod.barrierValue(result);
    const io = agent.engineIo();
    rec.join_mutex.lockUncancelable(io);
    defer rec.join_mutex.unlock(io);
    rec.threw = threw;
    rec.result = result;
    const pending = rec.pending_joins;
    rec.pending_joins = .empty;
    rec.settling_joins = pending;
    rec.joins_settled = pending.items.len == 0;
    rec.done = true;
    if (rec.live_thread_counted) {
        rec.live_thread_counted = false;
        _ = rec.gil.live_thread_count.fetchSub(1, .acq_rel);
    }
    rec.done_cond.broadcast(io);
    return pending;
}

fn joinSettlementFailure(ctx: *Context, self: *Interpreter, err: interp.EvalError) Value {
    return switch (err) {
        error.OutOfMemory => outOfMemoryCompletionValue(ctx),
        error.Throw => self.exception,
        // Promise resolution performs a normal Get("then"), never an optional
        // chain expression; the short-circuit sentinel cannot escape that Get.
        error.OptShortCircuit => unreachable,
    };
}

fn settleThreadJoins(rec: *ThreadRecord, self: *Interpreter, pending_joins: []PendingJoin, threw: bool) void {
    for (pending_joins) |*pending| {
        const pp = promise.promiseOf(Value.obj(pending.promise)).?;
        if (threw) {
            pending.settlement.reject(self, pp, threadResult(rec));
        } else {
            pending.settlement.resolve(self, pp, threadResult(rec)) catch |err| {
                const reason = joinSettlementFailure(rec.ctx, self, err);
                // Resolution may have moved either object before failing. The
                // snapshot remains the authoritative traced/relocated owner.
                pending.settlement.reject(self, promise.promiseOf(Value.obj(pending.promise)).?, reason);
            };
        }
        std.debug.assert(!pending.settlement.slot.active);
    }
}

fn finishThreadJoinSettlement(rec: *ThreadRecord) void {
    const io = agent.engineIo();
    rec.join_mutex.lockUncancelable(io);
    for (rec.settling_joins.items) |pending| std.debug.assert(!pending.settlement.slot.active);
    rec.settling_joins = .empty;
    rec.joins_settled = true;
    rec.done_cond.broadcast(io);
    rec.join_mutex.unlock(io);
}

fn threadJoinReadyLocked(rec: *const ThreadRecord) bool {
    // Blocking join is a thread-lifetime boundary, not merely a result
    // publication boundary. In particular, Context collection must not run
    // while the worker still owns an active interpreter or native stack.
    return rec.done and rec.joins_settled and rec.exited;
}

fn appendPreparedJoinLocked(rec: *ThreadRecord, self: *Interpreter, wrapper: *value.Object, queue: *promise.MicrotaskQueue) !void {
    // Lock order is join -> queue, as for property-async publication. No JS or
    // collecting allocation may reenter the ThreadRecord root lock here.
    gc_runtime.enterTraceSensitiveLock();
    defer gc_runtime.leaveTraceSensitiveLock();
    var settlement = try promise.PreparedSettlement.prepare(self, queue);
    errdefer settlement.cancel(self);
    gc_mod.barrierValue(Value.obj(wrapper));
    // The joining interpreter can exit before this record settles. The
    // Context owns the backing until finishThreadJoinSettlement drops its root.
    try appendPendingJoinLocked(rec, rec.ctx.gpa, .{ .promise = wrapper, .settlement = settlement });
}

fn appendPendingJoinLocked(rec: *ThreadRecord, allocator: std.mem.Allocator, pending: PendingJoin) !void {
    const spare = rec.pending_joins.capacity - rec.pending_joins.items.len;
    if (spare == 0) {
        // The parallel tracer takes `join_mutex` to find pending promise roots.
        // Capacity growth runs with that mutex held, so recovery must not
        // collect back into it.
        gc_runtime.enterTraceSensitiveLock();
        defer gc_runtime.leaveTraceSensitiveLock();
        try rec.pending_joins.ensureTotalCapacity(allocator, rec.pending_joins.items.len + pending_join_reserve_granularity);
    }
    rec.pending_joins.appendAssumeCapacity(pending);
}

test "microtask concurrent closed queue transfers retain FIFO and single ownership" {
    const ctx = try Context.createWith(std.testing.allocator, .{ .enable_threads = true });
    defer ctx.destroy();
    const producers = 8;
    const per_producer = 32;
    const State = struct {
        ctx: *Context,
        source: promise.MicrotaskQueue = .{},
        transfer: promise.MicrotaskTransfer = .{},
        ready: *std.atomic.Value(bool),
        done: *std.atomic.Value(usize),
        fn run(self: *@This()) void {
            while (!self.ready.load(.acquire)) std.atomic.spinLoopHint();
            transferMicrotasks(self.ctx, &self.source, &self.ctx.microtasks, &self.transfer);
            _ = self.done.fetchAdd(1, .release);
        }
    };
    var ready = std.atomic.Value(bool).init(false);
    var done = std.atomic.Value(usize).init(0);
    var states: [producers]State = undefined;
    var threads: [producers]std.Thread = undefined;
    var spawned: usize = 0;
    defer {
        ready.store(true, .release);
        for (threads[0..spawned]) |thread| thread.join();
    }
    for (&states, 0..) |*state, i| {
        state.* = .{ .ctx = ctx, .ready = &ready, .done = &done };
        ctx.microtasks.acquire();
        ctx.microtasks.prepareTransfer(ctx.arena(), &state.transfer) catch |err| {
            ctx.microtasks.release();
            return err;
        };
        ctx.microtasks.release();
        for (0..per_producer) |j| {
            var task = promise.Microtask.initNativeCallback(null, null);
            task.async_context = Value.num(@floatFromInt(i * per_producer + j));
            try state.source.append(ctx.arena(), task);
        }
        threads[i] = try std.Thread.spawn(.{}, State.run, .{state});
        spawned += 1;
    }
    ready.store(true, .release);
    var expected: [producers]usize = @splat(0);
    var received: usize = 0;
    var machine = ctx.interpreter();
    while (true) {
        const producers_done = done.load(.acquire) == producers;
        ctx.microtasks.acquire();
        promise.materializeSettlementBatches(&machine, &ctx.microtasks) catch |err| {
            ctx.microtasks.release();
            return err;
        };
        const task = ctx.microtasks.pop();
        ctx.microtasks.release();
        if (task) |job| {
            const n: usize = @intFromFloat(job.async_context.asNum());
            const producer = n / per_producer;
            try std.testing.expect(producer < producers);
            try std.testing.expectEqual(expected[producer], n % per_producer);
            expected[producer] += 1;
            received += 1;
        } else if (producers_done) break else std.Thread.yield() catch {};
    }
    try std.testing.expectEqual(@as(usize, producers * per_producer), received);
    try std.testing.expectEqual(@as(usize, 0), ctx.microtasks.reservations);
    for (&states) |*state| {
        try std.testing.expect(state.source.isEmpty());
        try std.testing.expectEqual(.consumed, state.transfer.state);
    }
}

test "Thread completion result is precisely rooted before done despite exhausted temp roots" {
    const ctx = try Context.createWith(std.testing.allocator, .{ .enable_gc = true });
    defer ctx.destroy();
    ctx.gc_scan_native_stack = false;
    const saved = gc_mod.setActiveContext(ctx);
    defer gc_mod.restoreActiveContext(saved);
    const heap = ctx.gc.?;
    heap.collect();
    const baseline = heap.live_cells;
    var record = ThreadRecord{ .id = 1, .gil = undefined, .ctx = ctx };
    try ctx.js_threads.append(ctx.gpa, &record);
    defer _ = ctx.js_threads.pop();
    const result = try gc_mod.allocObj(ctx.arena());
    const child = try gc_mod.allocObj(ctx.arena());
    try result.setOwn(ctx.arena(), ctx.root_shape, "child", Value.obj(child));
    try child.setOwn(ctx.arena(), ctx.root_shape, "marker", Value.num(887));
    var unavailable = std.testing.FailingAllocator.init(ctx.arena(), .{ .fail_index = 0, .resize_fail_index = 0 });
    var machine = ctx.interpreter();
    machine.arena = unavailable.allocator();
    try std.testing.expectError(error.OutOfMemory, machine.pushTempRoot(Value.obj(result)));
    rootThreadResult(&record, Value.obj(result));
    try std.testing.expect(!record.done);
    try std.testing.expect(!threadJoinReadyLocked(&record));
    heap.collect();
    try std.testing.expectEqual(baseline + 2, heap.live_cells);
    try std.testing.expectEqual(@as(f64, 887), threadResult(&record).asObj().getOwn("child").?.asObj().getOwn("marker").?.asNum());
    var relocated = value.Object{};
    const Plan = struct {
        old: *value.Object,
        new: *value.Object,
        pub fn resolve(self: *const @This(), cell: *anyopaque) *anyopaque {
            return if (cell == @as(*anyopaque, @ptrCast(self.old))) self.new else cell;
        }
    };
    relocateThreadRecordRoots(&record, &Plan{ .old = result, .new = &relocated });
    try std.testing.expectEqual(&relocated, threadResult(&record).asObj());
    try std.testing.expect(!record.done);
    rootThreadResult(&record, Value.undef());
    heap.collect();
    try std.testing.expectEqual(baseline, heap.live_cells);
}

test "Thread completion root survives actual moving GC after temp-root OOM" {
    const ctx = try Context.createWith(std.testing.allocator, .{ .enable_gc = true, .enable_jit = false });
    defer ctx.destroy();
    ctx.gc_scan_native_stack = false;
    const saved = gc_mod.setActiveContext(ctx);
    defer gc_mod.restoreActiveContext(saved);
    const heap = ctx.gc.?;
    heap.collect();
    const baseline = heap.live_cells;

    // Fill multiple backing chunks with unreachable cells so the result graph
    // is allocated in a tail chunk that the real compactor can evacuate.
    for (0..4096) |_| _ = try gc_mod.allocObj(ctx.arena());

    var record = ThreadRecord{ .id = 1, .gil = undefined, .ctx = ctx };
    try ctx.js_threads.append(ctx.gpa, &record);
    defer _ = ctx.js_threads.pop();
    const result = try gc_mod.allocObj(ctx.arena());
    const child = try gc_mod.allocObj(ctx.arena());
    try result.setOwn(ctx.arena(), ctx.root_shape, "child", Value.obj(child));
    try child.setOwn(ctx.arena(), ctx.root_shape, "marker", Value.num(887));

    var unavailable = std.testing.FailingAllocator.init(ctx.arena(), .{ .fail_index = 0, .resize_fail_index = 0 });
    var machine = ctx.interpreter();
    machine.arena = unavailable.allocator();
    try std.testing.expectError(error.OutOfMemory, machine.pushTempRoot(Value.obj(result)));
    rootThreadResult(&record, Value.obj(result));
    try std.testing.expect(!record.done);

    const old_result = @intFromPtr(result);
    const old_child = @intFromPtr(child);
    // This synthetic record has no OS peer. Open the same planning/token pair
    // Context uses after stopping every mutator; the public quiescent entry
    // deliberately rejects the pre-`done` record as a running Thread.
    const backing = ctx.gc_cell_backing.?;
    ctx.gc_relocation_active.store(true, .release);
    defer ctx.gc_relocation_active.store(false, .release);
    backing.beginRelocationPlanning();
    defer backing.endRelocationPlanning();
    const compacted = heap.collectAndCompact();
    try std.testing.expectEqual(Context.GcHeap.CompactionStatus.compacted, compacted.status);
    try std.testing.expect(compacted.moved_cells > 0);

    const moved_result = threadResult(&record).asObj();
    const moved_child = moved_result.getOwn("child").?.asObj();
    try std.testing.expect(old_result != @intFromPtr(moved_result));
    try std.testing.expect(old_child != @intFromPtr(moved_child));
    try std.testing.expectEqual(@as(f64, 887), moved_child.getOwn("marker").?.asNum());
    try std.testing.expect(!record.done);

    rootThreadResult(&record, Value.undef());
    heap.collect();
    try std.testing.expectEqual(baseline, heap.live_cells);
}

test "Thread asyncJoin commits exact OOM for every pending capability before settlement completion" {
    for (0..4) |phase| {
        const ctx = try Context.createWith(std.testing.allocator, .{ .enable_gc = true, .enable_threads = true });
        defer ctx.destroy();
        ctx.gc_scan_native_stack = false;
        const saved_ctx = gc_mod.setActiveContext(ctx);
        defer gc_mod.restoreActiveContext(saved_ctx);
        var machine = ctx.interpreter();
        try ctx.pushActiveInterpreter(&machine);
        defer ctx.popActiveInterpreter(&machine);
        const saved_machine = gc_mod.setActiveInterpreter(&machine);
        defer _ = gc_mod.setActiveInterpreter(saved_machine);
        var record = ThreadRecord{ .id = 77, .gil = ctx.gil.?, .ctx = ctx };
        try ctx.js_threads.append(ctx.gpa, &record);
        defer _ = ctx.js_threads.pop();
        const Getter = struct {
            calls: usize = 0,
            ctx: *Context,
            fn get(raw: *anyopaque, this: Value, _: []const Value) value.HostError!Value {
                _ = raw;
                const state: *@This() = @ptrCast(@alignCast(this.asObj().private_data.?));
                state.calls += 1;
                // No native stack fallback: the completion snapshot and active
                // resolution roots must retain all capabilities during Get.
                state.ctx.gc.?.collect();
                return error.OutOfMemory;
            }
        };
        var getter = Getter{ .ctx = ctx };
        const result = try gc_mod.allocObj(ctx.arena());
        result.private_data = &getter;
        try interp.setNativeGetter(ctx.arena(), ctx.root_shape, result, "then", Getter.get);
        rootThreadResult(&record, Value.obj(result));
        const count = 17;
        for (0..count) |i| {
            const wrapper = try promise.newPromise(&machine);
            const pp = promise.promiseOf(Value.obj(wrapper)).?;
            var settlement = try promise.PreparedSettlement.prepare(&machine, &ctx.microtasks);
            errdefer settlement.cancel(&machine);
            try appendPendingJoinLocked(&record, ctx.arena(), .{ .promise = wrapper, .settlement = settlement });
            try promise.performThenDetached(&machine, pp, Value.undef(), Value.undef(), Value.num(@floatFromInt(i)));
        }
        var pending = publishThreadCompletion(&record, phase == 3, threadResult(&record));
        defer pending.deinit(ctx.arena());
        try std.testing.expect(!record.joins_settled and !threadJoinReadyLocked(&record));
        // Reset temp-root backing buffers accumulated during test setup (e.g.
        // `promise.newPromise`) so `root_exhausted` deterministically exercises
        // OOM on settlement's root-vector growth.
        machine.gc_temp_roots.shrinkAndFree(machine.gcRootAllocator(), 0);
        machine.gc_temp_promise_roots.shrinkAndFree(machine.gcRootAllocator(), 0);
        // Settlement allocates from the arena and, since #1148, its root
        // vectors from the interpreter's root allocator; exhaust both.
        const arena = machine.arena;
        const root_allocator = machine.gc_root_allocator;
        var exhausted = std.testing.FailingAllocator.init(arena, .{ .fail_index = if (phase == 1) 1 else 0, .resize_fail_index = 0 });
        var root_exhausted = std.testing.FailingAllocator.init(machine.gcRootAllocator(), .{ .fail_index = if (phase == 1) 1 else 0, .resize_fail_index = 0 });
        if (phase != 2) {
            machine.arena = exhausted.allocator();
            machine.gc_root_allocator = root_exhausted.allocator();
        }
        settleThreadJoins(&record, &machine, pending.items, phase == 3);
        machine.arena = arena;
        machine.gc_root_allocator = root_allocator;
        try std.testing.expect(!record.joins_settled);
        try std.testing.expectEqual(@as(usize, if (phase == 2) count else 0), getter.calls);
        if (phase < 2) try std.testing.expect(exhausted.has_induced_failure or root_exhausted.has_induced_failure);
        if (phase == 3) {
            try std.testing.expectEqual(@as(usize, 0), exhausted.alloc_index);
            try std.testing.expectEqual(@as(usize, 0), root_exhausted.alloc_index);
        }
        const reason = if (phase == 3) threadResult(&record) else outOfMemoryCompletionValue(ctx);
        for (pending.items) |item| {
            const pp = promise.promiseOf(Value.obj(item.promise)).?;
            try std.testing.expectEqual(promise.State.rejected, pp.state);
            try std.testing.expectEqual(reason.asObj(), pp.value.asObj());
            try std.testing.expect(!item.settlement.slot.active);
        }
        try std.testing.expectEqual(@as(usize, 0), ctx.microtasks.reservations);
        finishThreadJoinSettlement(&record);
        try std.testing.expect(record.joins_settled and !threadJoinReadyLocked(&record));
        try promise.materializeSettlementBatches(&machine, &ctx.microtasks);
        for (0..count) |i| {
            const job = ctx.microtasks.pop().?;
            try std.testing.expect(!job.fulfilled);
            try std.testing.expectEqual(@as(f64, @floatFromInt(i)), job.payload.reaction.reaction.extraArgument().?.asNum());
            try std.testing.expectEqual(reason.asObj(), job.payload.reaction.argument.asObj());
        }
        try std.testing.expect(ctx.microtasks.isEmpty());
    }
}

test "Thread startup entry roots retain and relocate the callable and arguments before registration" {
    const ctx = try Context.createWith(std.testing.allocator, .{ .enable_gc = true });
    defer ctx.destroy();
    ctx.gc_scan_native_stack = false;
    const saved = gc_mod.setActiveContext(ctx);
    defer gc_mod.restoreActiveContext(saved);
    const heap = ctx.gc.?;
    heap.collect();
    const baseline = heap.live_cells;
    var record = ThreadRecord{ .id = 1, .gil = undefined, .ctx = ctx };
    try ctx.js_threads.append(ctx.gpa, &record);
    defer _ = ctx.js_threads.pop();
    const function = try gc_mod.allocObj(ctx.arena());
    const captured = try gc_mod.allocObj(ctx.arena());
    const argument = try gc_mod.allocObj(ctx.arena());
    try function.setOwn(ctx.arena(), ctx.root_shape, "captured", Value.obj(captured));
    try argument.setOwn(ctx.arena(), ctx.root_shape, "marker", Value.num(887));
    record.entry_function = Value.obj(function);
    record.entry_args = try ctx.gpa.dupe(Value, &.{Value.obj(argument)});
    heap.collect();
    try std.testing.expectEqual(baseline + 3, heap.live_cells);
    try std.testing.expectEqual(@as(f64, 887), record.entry_args[0].asObj().getOwn("marker").?.asNum());
    var moved: [2]value.Object = @splat(.{});
    const Plan = struct {
        from: [2]*value.Object,
        to: *[2]value.Object,
        pub fn resolve(self: *const @This(), cell: *anyopaque) *anyopaque {
            for (self.from, 0..) |old, i| if (cell == @as(*anyopaque, @ptrCast(old))) return &self.to[i];
            return cell;
        }
    };
    relocateThreadRecordRoots(&record, &Plan{ .from = .{ function, argument }, .to = &moved });
    try std.testing.expectEqual(&moved[0], record.entry_function.asObj());
    try std.testing.expectEqual(&moved[1], record.entry_args[0].asObj());
    rootThreadResult(&record, Value.undef());
    try std.testing.expect(record.entry_function.isUndefined() and record.entry_args.len == 0);
    heap.collect();
    try std.testing.expectEqual(baseline, heap.live_cells);
}

test "Thread asyncJoin pending storage stays out of the shared execution arena" {
    const ctx = try Context.createWith(std.testing.allocator, .{ .enable_gc = true, .enable_threads = true });
    defer ctx.destroy();
    var machine = ctx.interpreter();
    defer machine.deinit();
    var record = ThreadRecord{ .id = 1, .gil = ctx.gil.?, .ctx = ctx };
    const wrapper = try promise.newPromise(&machine);
    const before = ctx.arena_state.queryUsed();
    // Cross the local chunk cutoff and several capacity boundaries. Pending
    // joins are read by the collector until the settlement snapshot retires.
    for (0..512) |_| try appendPreparedJoinLocked(&record, &machine, wrapper, &ctx.microtasks);
    var snapshot = publishThreadCompletion(&record, false, Value.undef());
    const added = ctx.arena_state.queryUsed() - before;
    for (snapshot.items) |*pending| pending.settlement.cancel(&machine);
    finishThreadJoinSettlement(&record);
    snapshot.deinit(ctx.gpa);
    try std.testing.expectEqual(@as(usize, 0), ctx.microtasks.reservations);
    try std.testing.expectEqual(@as(usize, 0), added);
}

test "Thread asyncJoin pending growth and synchronous join settlement gate" {
    var probe = TraceSensitiveAllocProbe{ .inner = std.testing.allocator };
    const a = probe.allocator();
    var rec = ThreadRecord{
        .id = 1,
        .gil = undefined,
        .ctx = undefined,
    };
    defer rec.pending_joins.deinit(a);

    var first_promise = value.Object{};
    try appendPendingJoinLocked(&rec, a, .{ .promise = &first_promise });
    try std.testing.expect(probe.saw_trace_sensitive_alloc);
    try std.testing.expect(rec.pending_joins.capacity >= pending_join_reserve_granularity);

    const first_capacity = rec.pending_joins.capacity;
    var promises = try a.alloc(value.Object, first_capacity + 1);
    defer a.free(promises);
    @memset(promises, .{});

    var i: usize = 0;
    while (rec.pending_joins.items.len < first_capacity) : (i += 1) {
        try appendPendingJoinLocked(&rec, a, .{ .promise = &promises[i] });
    }
    try std.testing.expectEqual(first_capacity, rec.pending_joins.items.len);
    try std.testing.expectEqual(first_capacity, rec.pending_joins.capacity);

    try appendPendingJoinLocked(&rec, a, .{ .promise = &promises[i] });
    try std.testing.expectEqual(first_capacity + 1, rec.pending_joins.items.len);
    try std.testing.expect(rec.pending_joins.capacity > first_capacity);

    var pending = publishThreadCompletion(&rec, false, Value.undef());
    defer pending.deinit(a);
    try std.testing.expect(rec.done);
    try std.testing.expect(!rec.joins_settled);
    try std.testing.expect(!threadJoinReadyLocked(&rec));
    try std.testing.expectEqual(first_capacity + 1, pending.items.len);
    try std.testing.expectEqual(@as(usize, 0), rec.pending_joins.items.len);
    finishThreadJoinSettlement(&rec);
    try std.testing.expect(rec.joins_settled);
    try std.testing.expect(!threadJoinReadyLocked(&rec));
    rec.exited = true;
    try std.testing.expect(threadJoinReadyLocked(&rec));
    try std.testing.expectEqual(@as(usize, 0), rec.settling_joins.items.len);
}

fn markThreadExited(rec: *ThreadRecord) void {
    const io = agent.engineIo();
    rec.join_mutex.lockUncancelable(io);
    rec.exited = true;
    rec.done_cond.broadcast(io);
    rec.join_mutex.unlock(io);
}

/// `Thread.prototype.join()` returns the published value or rethrows the
/// original exception. Blocking callers also wait for native cleanup (#839).
fn threadJoinFn(ctx_ptr: *anyopaque, this: Value, args: []const Value) value.HostError!Value {
    _ = args;
    const self: *Interpreter = @ptrCast(@alignCast(ctx_ptr));
    const rec = recordOf(self, this) orelse return self.throwError("TypeError", "Thread.prototype.join called on incompatible receiver");
    if (rec == currentThreadRecord(self)) return self.throwError("Error", "Thread cannot join itself");
    // PR-249 §5.1 F5 tests the published phase before the G11 blocking
    // gate. An asyncJoin reaction can already observe that result while
    // the finisher is still retiring its interpreter and native stack.
    const io = agent.engineIo();
    rec.join_mutex.lockUncancelable(io);
    if (!rec.done and !self.main_can_block) {
        rec.join_mutex.unlock(io);
        return self.throwError("TypeError", "Thread.prototype.join cannot block the current thread");
    }
    var join_mutex_locked = true;
    errdefer if (join_mutex_locked) rec.join_mutex.unlock(io);
    while (self.main_can_block and !threadJoinReadyLocked(rec)) try parkPumpThreadJoin(self, rec);
    const threw = rec.threw;
    rec.join_mutex.unlock(io);
    join_mutex_locked = false;
    // The worker result remains precisely rooted by its record across this
    // checkpoint. Its original throw wins; a successful result cannot hide
    // an unowned engine error from the joining thread's queue (#896).
    self.drainHostMicrotasks() catch |err| {
        self.host_checkpoint_error = err;
        if (!threw) return err;
    };
    const result = threadResult(rec);
    if (threw) {
        self.exception = result;
        return error.Throw;
    }
    return result;
}

test "Thread nonblocking join observes published results before native exit" {
    const ctx = try Context.createWithTestingOptions(std.testing.allocator, .{
        .enable_threads = true,
        .enable_gc = true,
        .parallel_gc = true,
        .parallel_js = true,
        .main_can_block = false,
    });
    defer ctx.destroy();
    var machine = ctx.interpreter();
    defer machine.deinit();
    const token = Value.obj(ctx.global_object);
    for ([_]bool{ false, true }) |threw| {
        var rec = ThreadRecord{ .id = 1, .gil = ctx.gil.?, .ctx = ctx };
        const wrapper = Value.obj(try makeWrapper(ctx, &rec));
        try std.testing.expectError(error.Throw, threadJoinFn(&machine, wrapper, &.{}));
        try std.testing.expectEqualStrings("TypeError", machine.exception.asObj().errorName());
        machine.exception = Value.undef();

        // Pin the gap between publication and markThreadExited without
        // racing a short-lived OS thread. A blocking join still cannot pass.
        const pending = publishThreadCompletion(&rec, threw, token);
        try std.testing.expectEqual(@as(usize, 0), pending.items.len);
        try std.testing.expect(!threadJoinReadyLocked(&rec));
        if (threw) {
            try std.testing.expectError(error.Throw, threadJoinFn(&machine, wrapper, &.{}));
            try std.testing.expectEqual(token.asObj(), machine.exception.asObj());
        } else {
            const result = try threadJoinFn(&machine, wrapper, &.{});
            try std.testing.expectEqual(token.asObj(), result.asObj());
        }
        try std.testing.expect(!rec.exited);
    }
}

fn threadIdGetter(ctx_ptr: *anyopaque, this: Value, args: []const Value) value.HostError!Value {
    _ = args;
    const self: *Interpreter = @ptrCast(@alignCast(ctx_ptr));
    const rec = recordOf(self, this) orelse return self.throwError("TypeError", "Thread.prototype.id called on incompatible receiver");
    return Value.num(@floatFromInt(rec.id));
}

fn threadCurrentGetter(ctx_ptr: *anyopaque, this: Value, args: []const Value) value.HostError!Value {
    _ = this;
    _ = args;
    const self: *Interpreter = @ptrCast(@alignCast(ctx_ptr));
    const rec = currentThreadRecord(self) orelse return Value.undef();
    return Value.obj(rec.js_obj.?);
}

// ---- Lock / Condition / ThreadLocal (Phase 6 step 3) -----------------------
// PR-249 semantics: Lock is non-recursive with a `hold(fn)` discipline
// (release is finally-equivalent); Condition.wait(lock) atomically releases
// the lock and parks (spurious wakeups allowed); ThreadLocal.value is
// per-thread storage for any JS value. In `.gil = true` mode, blocking paths
// release the legacy VM lock while parked; in the default no-GIL mode, the
// same operations use their per-structure mutexes and publish roots for GC.

const SyncBrand = usize;
const sync_brand_lock: SyncBrand = 0x6a73_7468_6c6f_636b;
const sync_brand_condition: SyncBrand = 0x6a73_7468_636f_6e64;
const sync_brand_thread_local: SyncBrand = 0x6a73_7468_746c_736c;
const sync_brand_unlock_token: SyncBrand = 0x6a73_7468_7574_6f6b;
const sync_brand_release_state: SyncBrand = 0x6a73_7468_7265_6c73;
const lock_pending_reserve_granularity = 16;
const condition_queue_reserve_granularity = 16;

const LockRecord = struct {
    brand: SyncBrand = sync_brand_lock,
    gil: *gil_mod.Gil,
    backing_allocator: ?std.mem.Allocator = null,
    gc_owned: bool = false,
    /// GC wrapper that owns this native side record. Used only as the owner of
    /// old-to-young barriers for pending jobs; the record itself is arena-lived.
    owner: ?*value.Object = null,
    mutex: std.Io.Mutex = .init,
    locked: bool = false,
    /// Holding thread (0 = unheld) — recursion detection: a nested hold on
    /// the same thread must throw, not self-deadlock.
    holder: u64 = 0,
    /// Monotonic per-acquisition identity bound to `UnlockTokenRecord` so a
    /// stale or concurrently-waiting token cannot unlock another holder's lock (#292).
    acquisition_id: u64 = 0,
    next_acquisition_id: u64 = 1,
    cond: std.Io.Condition = .init,
    /// Queued asyncHold jobs, granted FIFO at release time.
    pending: std.ArrayListUnmanaged(*HoldJob) = .empty,
    pending_head: usize = 0,
    /// Jobs that were already granted as realm tasks but could not run yet
    /// (for example because a sync waiter took the handoff first). They must be
    /// retried before ordinary pending jobs, but keeping them in a small front
    /// stack avoids shifting `pending` when `pending_head == 0`.
    pending_front: std.ArrayListUnmanaged(*HoldJob) = .empty,
    /// An async grant exists but its job hasn't run yet. The grant already
    /// excludes sync `hold`, but it is not delivered enough for
    /// `Condition.asyncWait` to consume.
    grant_pending: bool = false,
    /// A delivered no-fn grant's live release() state (4.3(b): asyncWait may
    /// consume it, poisoning the release function).
    active_release: ?*ReleaseState = null,
    /// Thread currently running a delivered asyncHold(fn) grant. It is allowed
    /// to consume the grant via cond.asyncWait(lock), but it is not a sync
    /// lock owner for cond.wait(lock).
    async_runner: u64 = 0,
    /// Threads currently parked acquiring this lock (hold contention or a
    /// Condition.wait reacquire). Release serves them before queued async
    /// jobs — a parked thread arrived first, and an async grant handed to a
    /// parker's own undrained queue would deadlock its join.
    sync_waiting: usize = 0,
    /// Release handoff generation for sync waiters. A waiter records the
    /// current value before parking and can acquire only after a release
    /// advances it, so a fresh barger cannot steal the signaled handoff.
    sync_generation: u64 = 0,

    fn hasPending(self: *const LockRecord) bool {
        return self.pending_front.items.len > 0 or self.pending_head < self.pending.items.len;
    }

    fn reservePending(arena: std.mem.Allocator, list: *std.ArrayListUnmanaged(*HoldJob), additional: usize) !void {
        const spare = list.capacity - list.items.len;
        if (spare >= additional) return;
        const extra = @max(additional, lock_pending_reserve_granularity);
        gc_runtime.enterTraceSensitiveLock();
        defer gc_runtime.leaveTraceSensitiveLock();
        try list.ensureTotalCapacity(arena, list.items.len + extra);
    }

    fn appendPending(self: *LockRecord, arena: std.mem.Allocator, job: *HoldJob) !void {
        if (self.pending.items.len == self.pending.capacity and self.pending_head > 0) {
            const remaining = self.pending.items.len - self.pending_head;
            if (remaining > 0) {
                std.mem.copyForwards(*HoldJob, self.pending.items[0..remaining], self.pending.items[self.pending_head..]);
            }
            self.pending.items.len = remaining;
            self.pending_head = 0;
        }
        try reservePending(self.backing_allocator orelse arena, &self.pending, 1);
        self.pending.appendAssumeCapacity(job);
    }

    fn pushFrontPending(self: *LockRecord, arena: std.mem.Allocator, job: *HoldJob) !void {
        if (self.pending_front.items.len == 0 and self.pending_head > 0) {
            self.pending_head -= 1;
            self.pending.items[self.pending_head] = job;
            return;
        }
        try reservePending(self.backing_allocator orelse arena, &self.pending_front, 1);
        self.pending_front.appendAssumeCapacity(job);
    }

    fn popPending(self: *LockRecord) ?*HoldJob {
        if (self.pending_front.pop()) |job| return job;
        if (!self.hasPending()) {
            self.pending.clearRetainingCapacity();
            self.pending_head = 0;
            return null;
        }
        const job = self.pending.items[self.pending_head];
        self.pending.items[self.pending_head] = undefined;
        self.pending_head += 1;
        if (self.pending_head == self.pending.items.len) {
            self.pending.clearRetainingCapacity();
            self.pending_head = 0;
        }
        return job;
    }
};

/// A parked sync waiter's ticket. Timed-out/terminated waiters are marked
/// canceled and skipped by the FIFO head cursor instead of being removed from
/// the middle of the condition queue.
const SyncCondTicket = struct {
    woken: bool = false,
    canceled: bool = false,
    /// Set once the woken waiter has re-registered on the lock — notifyAll's
    /// handoff loops until every wake is consumed.
    consumed: bool = false,
    /// Intrusive freelist link (owned by `CondRecord.free_tickets` under `rec.mutex`).
    next_free: ?*SyncCondTicket = null,
};

const CondEntry = union(enum) {
    sync: *SyncCondTicket,
    asynchronous: *AsyncCondWaiter,
};

const CondRecord = struct {
    brand: SyncBrand = sync_brand_condition,
    gil: *gil_mod.Gil,
    backing_allocator: ?std.mem.Allocator = null,
    gc_owned: bool = false,
    owner: ?*value.Object = null,
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    /// ONE FIFO domain for sync and async waiters (4.3: notify wakes them
    /// uniformly in arrival order — cross-kind).
    queue: std.ArrayListUnmanaged(CondEntry) = .empty,
    queue_head: usize = 0,
    /// Number of sync tickets from the current notify operation that still
    /// need to acknowledge re-registration on their lock. The notifier holds
    /// `mutex` across the handoff wait, so this is a single-operation counter
    /// rather than a durable queue field.
    sync_handoff_pending: usize = 0,
    /// Freelist of completed/canceled `SyncCondTicket` nodes protected by
    /// `mutex`, avoiding an unbounded arena allocation on every `Condition.wait`.
    free_tickets: ?*SyncCondTicket = null,

    fn takeFreeSyncTicketLocked(self: *CondRecord) ?*SyncCondTicket {
        const ticket = self.free_tickets orelse return null;
        self.free_tickets = ticket.next_free;
        ticket.next_free = null;
        return ticket;
    }

    fn recycleSyncTicketLocked(self: *CondRecord, ticket: *SyncCondTicket) void {
        ticket.next_free = self.free_tickets;
        self.free_tickets = ticket;
    }

    fn maybeCompactBeforeAppend(self: *CondRecord) void {
        if (self.queue_head == 0) return;
        if (self.queue.items.len < self.queue.capacity) return;
        const live_len = self.queue.items.len - self.queue_head;
        if (live_len == 0) {
            self.queue.clearRetainingCapacity();
            self.queue_head = 0;
            return;
        }
        // Keep the notify hot path cursor-based, but do not let steady
        // notify/re-wait churn grow the backing array forever. Compact only
        // when an append would otherwise allocate and the consumed prefix is
        // large enough to make the copy amortized.
        if (self.queue_head < condition_queue_reserve_granularity) return;
        if (self.queue_head < live_len) return;
        const live = self.queue.items[self.queue_head..];
        std.mem.copyForwards(CondEntry, self.queue.items[0..live.len], live);
        self.queue.shrinkRetainingCapacity(live.len);
        self.queue_head = 0;
        bumpContention("condition_queue_compactions");
    }

    fn appendWaiter(self: *CondRecord, arena: std.mem.Allocator, entry: CondEntry) !void {
        const alloc = self.backing_allocator orelse arena;
        self.maybeCompactBeforeAppend();
        const spare = self.queue.capacity - self.queue.items.len;
        if (spare == 0) {
            gc_runtime.enterTraceSensitiveLock();
            defer gc_runtime.leaveTraceSensitiveLock();
            try self.queue.ensureTotalCapacity(alloc, self.queue.items.len + condition_queue_reserve_granularity);
            bumpContention("condition_queue_grows");
        }
        self.queue.appendAssumeCapacity(entry);
    }

    fn popWaiter(self: *CondRecord) ?CondEntry {
        while (self.queue_head < self.queue.items.len) {
            const entry = self.queue.items[self.queue_head];
            self.queue.items[self.queue_head] = undefined;
            self.queue_head += 1;
            if (self.queue_head == self.queue.items.len) {
                self.queue.clearRetainingCapacity();
                self.queue_head = 0;
            }
            switch (entry) {
                .sync => |t| if (t.canceled) {
                    self.recycleSyncTicketLocked(t);
                    continue;
                },
                else => {},
            }
            return entry;
        }
        self.queue.clearRetainingCapacity();
        self.queue_head = 0;
        return null;
    }
};

fn createSyncCondTicketTraceSensitive(arena: std.mem.Allocator) std.mem.Allocator.Error!*SyncCondTicket {
    gc_runtime.enterTraceSensitiveLock();
    defer gc_runtime.leaveTraceSensitiveLock();
    return arena.create(SyncCondTicket);
}

const TraceSensitiveAllocProbe = struct {
    inner: std.mem.Allocator,
    saw_trace_sensitive_alloc: bool = false,

    fn allocator(self: *@This()) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn note(self: *@This()) void {
        self.saw_trace_sensitive_alloc = self.saw_trace_sensitive_alloc or gc_runtime.inTraceSensitiveLock();
    }

    fn allocFn(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.note();
        return self.inner.vtable.alloc(self.inner.ptr, len, alignment, ret_addr);
    }

    fn resizeFn(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.note();
        return self.inner.vtable.resize(self.inner.ptr, mem, alignment, new_len, ret_addr);
    }

    fn remapFn(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.note();
        return self.inner.vtable.remap(self.inner.ptr, mem, alignment, new_len, ret_addr);
    }

    fn freeFn(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.inner.vtable.free(self.inner.ptr, mem, alignment, ret_addr);
    }

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = allocFn,
        .resize = resizeFn,
        .remap = remapFn,
        .free = freeFn,
    };
};

test "condition queue head cursor skips canceled sync waiters" {
    var rec = CondRecord{ .gil = undefined };
    defer rec.queue.deinit(std.testing.allocator);

    var t0 = SyncCondTicket{};
    var t1 = SyncCondTicket{};
    var t2 = SyncCondTicket{};
    try rec.appendWaiter(std.testing.allocator, .{ .sync = &t0 });
    try rec.appendWaiter(std.testing.allocator, .{ .sync = &t1 });
    try rec.appendWaiter(std.testing.allocator, .{ .sync = &t2 });

    const first = rec.popWaiter() orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@intFromPtr(&t0), @intFromPtr(first.sync));
    removeSyncCondTicketLocked(&rec, &t1);
    try std.testing.expect(t1.canceled);
    const second = rec.popWaiter() orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@intFromPtr(&t2), @intFromPtr(second.sync));
    try std.testing.expectEqual(@as(?CondEntry, null), rec.popWaiter());
    try std.testing.expectEqual(@as(usize, 0), rec.queue_head);
    try std.testing.expectEqual(@as(usize, 0), rec.queue.items.len);
}

test "condition queue reserves capacity chunks" {
    var rec = CondRecord{ .gil = undefined };
    const a = std.testing.allocator;
    defer rec.queue.deinit(a);

    var first = SyncCondTicket{};
    try rec.appendWaiter(a, .{ .sync = &first });
    try std.testing.expect(rec.queue.capacity >= condition_queue_reserve_granularity);

    const first_capacity = rec.queue.capacity;
    var tickets = try a.alloc(SyncCondTicket, first_capacity + 1);
    defer a.free(tickets);
    @memset(tickets, .{});

    var appended: usize = 0;
    while (rec.queue.items.len < first_capacity) : (appended += 1) {
        try rec.appendWaiter(a, .{ .sync = &tickets[appended] });
    }
    try std.testing.expectEqual(first_capacity, rec.queue.capacity);

    try rec.appendWaiter(a, .{ .sync = &tickets[appended] });
    try std.testing.expect(rec.queue.capacity > first_capacity);

    while (rec.popWaiter()) |_| {}
    try std.testing.expectEqual(@as(usize, 0), rec.queue_head);
    try std.testing.expectEqual(@as(usize, 0), rec.queue.items.len);
}

test "condition queue growth is trace-sensitive" {
    var probe = TraceSensitiveAllocProbe{ .inner = std.testing.allocator };
    const a = probe.allocator();
    var rec = CondRecord{ .gil = undefined };
    defer rec.queue.deinit(a);

    var ticket = SyncCondTicket{};
    try std.testing.expect(!gc_runtime.inTraceSensitiveLock());
    try rec.appendWaiter(a, .{ .sync = &ticket });
    try std.testing.expect(probe.saw_trace_sensitive_alloc);
    try std.testing.expect(!gc_runtime.inTraceSensitiveLock());
}

test "sync condition ticket allocation is trace-sensitive" {
    var probe = TraceSensitiveAllocProbe{ .inner = std.testing.allocator };
    const a = probe.allocator();

    try std.testing.expect(!gc_runtime.inTraceSensitiveLock());
    const ticket = try createSyncCondTicketTraceSensitive(a);
    defer a.destroy(ticket);
    try std.testing.expect(probe.saw_trace_sensitive_alloc);
    try std.testing.expect(!gc_runtime.inTraceSensitiveLock());
}

test "condition queue compacts consumed head before growing" {
    resetContentionStats();
    defer disableContentionStats();

    var rec = CondRecord{ .gil = undefined };
    const a = std.testing.allocator;
    defer rec.queue.deinit(a);

    var tickets = try a.alloc(SyncCondTicket, condition_queue_reserve_granularity * 2 + 1);
    defer a.free(tickets);
    @memset(tickets, .{});

    var i: usize = 0;
    while (i < condition_queue_reserve_granularity * 2) : (i += 1) {
        try rec.appendWaiter(a, .{ .sync = &tickets[i] });
    }
    const full_capacity = rec.queue.capacity;
    try std.testing.expectEqual(full_capacity, rec.queue.items.len);
    var stats = contentionStats();
    try std.testing.expect(stats.condition_queue_grows > 0);
    try std.testing.expectEqual(@as(u64, 0), stats.condition_queue_compactions);
    const grows_before_compaction = stats.condition_queue_grows;

    i = 0;
    while (i < condition_queue_reserve_granularity) : (i += 1) {
        _ = rec.popWaiter() orelse return error.TestExpectedEqual;
    }
    try std.testing.expectEqual(condition_queue_reserve_granularity, rec.queue_head);

    try rec.appendWaiter(a, .{ .sync = &tickets[condition_queue_reserve_granularity * 2] });
    try std.testing.expectEqual(full_capacity, rec.queue.capacity);
    try std.testing.expectEqual(@as(usize, 0), rec.queue_head);
    try std.testing.expectEqual(condition_queue_reserve_granularity + 1, rec.queue.items.len);
    try std.testing.expectEqual(@intFromPtr(&tickets[condition_queue_reserve_granularity]), @intFromPtr(rec.queue.items[0].sync));
    try std.testing.expectEqual(@intFromPtr(&tickets[condition_queue_reserve_granularity * 2]), @intFromPtr(rec.queue.items[condition_queue_reserve_granularity].sync));
    stats = contentionStats();
    try std.testing.expectEqual(grows_before_compaction, stats.condition_queue_grows);
    try std.testing.expectEqual(@as(u64, 1), stats.condition_queue_compactions);
}

test "condition sync handoff countdown tracks acknowledged tickets" {
    var rec = CondRecord{ .gil = undefined, .sync_handoff_pending = 2 };
    var t0 = SyncCondTicket{};
    var t1 = SyncCondTicket{};

    ackSyncCondTicketLocked(&rec, &t0);
    try std.testing.expect(t0.consumed);
    try std.testing.expectEqual(@as(usize, 1), rec.sync_handoff_pending);

    ackSyncCondTicketLocked(&rec, &t1);
    try std.testing.expect(t1.consumed);
    try std.testing.expectEqual(@as(usize, 0), rec.sync_handoff_pending);

    ackSyncCondTicketLocked(&rec, &t1);
    try std.testing.expectEqual(@as(usize, 0), rec.sync_handoff_pending);
}

const ThreadLocalHashContext = struct {
    seed: u64,

    pub fn hash(context: @This(), key: u64) u64 {
        return std.hash.Wyhash.hash(context.seed, std.mem.asBytes(&key));
    }

    pub fn eql(_: @This(), left: u64, right: u64) bool {
        return left == right;
    }
};

const ThreadLocalHashContextProvider = *const fn () std.mem.Allocator.Error!ThreadLocalHashContext;

fn newThreadLocalHashContext() std.mem.Allocator.Error!ThreadLocalHashContext {
    var seed_bytes: [@sizeOf(u64)]u8 = undefined;
    agent.engineIo().randomSecure(&seed_bytes) catch return error.OutOfMemory;
    return .{ .seed = std.mem.readInt(u64, &seed_bytes, .little) };
}

const ThreadLocalValueMap = struct {
    const Index = std.HashMapUnmanaged(
        u64,
        Value,
        ThreadLocalHashContext,
        std.hash_map.default_max_load_percentage,
    );

    index: Index = .empty,
    context: ?ThreadLocalHashContext = null,
    seeded: std.atomic.Value(bool) = .init(false),

    fn get(self: *const @This(), tid: u64) ?Value {
        const context = self.context orelse return null;
        return self.index.getContext(tid, context);
    }

    fn remove(self: *@This(), tid: u64) bool {
        const context = self.context orelse return false;
        return self.index.removeContext(tid, context);
    }

    fn putUsing(
        self: *@This(),
        allocator: std.mem.Allocator,
        tid: u64,
        stored_value: Value,
        context_provider: ThreadLocalHashContextProvider,
    ) std.mem.Allocator.Error!void {
        if (self.context) |context|
            return self.index.putContext(allocator, tid, stored_value, context);
        const context = try context_provider();
        try self.index.putContext(allocator, tid, stored_value, context);
        self.context = context;
        self.seeded.store(true, .release);
    }

    fn putWithPreseeded(
        self: *@This(),
        allocator: std.mem.Allocator,
        tid: u64,
        stored_value: Value,
        preseeded: ?ThreadLocalHashContext,
    ) std.mem.Allocator.Error!void {
        if (self.context) |context|
            return self.index.putContext(allocator, tid, stored_value, context);
        const context = preseeded orelse try newThreadLocalHashContext();
        try self.index.putContext(allocator, tid, stored_value, context);
        self.context = context;
        self.seeded.store(true, .release);
    }

    fn put(self: *@This(), allocator: std.mem.Allocator, tid: u64, stored_value: Value) std.mem.Allocator.Error!void {
        return self.putUsing(allocator, tid, stored_value, newThreadLocalHashContext);
    }

    fn valueIterator(self: *@This()) Index.ValueIterator {
        return self.index.valueIterator();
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

const TLRecord = struct {
    brand: SyncBrand = sync_brand_thread_local,
    gil: *gil_mod.Gil,
    arena: std.mem.Allocator,
    gc_owned: bool = false,
    owner: ?*value.Object = null,
    /// OS thread IDs are exact equality keys, but their bucket placement is
    /// independently seeded on the first store. Entropy/allocation failure
    /// publishes neither a context nor a value, and empty reads stay free.
    map: ThreadLocalValueMap = .{},
    // Each thread keys `map` by its own tid, but they share the table: a peer's
    // `put` (which can rehash/grow) races another thread's `get`/`put` under
    // `parallel_js`. Always-lock (ThreadLocal is a niche API — uncontended in the
    // single-thread case), no gating needed.
    map_lock: std.atomic.Mutex = .unlocked,
    fn lockMap(self: *TLRecord) void {
        var spins: usize = 0;
        while (!self.map_lock.tryLock()) : (spins += 1) {
            if ((spins & 0x3f) == 0x3f) std.Thread.yield() catch {} else std.atomic.spinLoopHint();
        }
        gc_runtime.enterTraceSensitiveLock();
    }
    fn unlockMap(self: *TLRecord) void {
        gc_runtime.leaveTraceSensitiveLock();
        self.map_lock.unlock();
    }
};

test "ThreadLocal map lock is trace-sensitive" {
    var rec = TLRecord{ .gil = undefined, .arena = std.testing.allocator };

    try std.testing.expect(!gc_runtime.inTraceSensitiveLock());
    rec.lockMap();
    try std.testing.expect(gc_runtime.inTraceSensitiveLock());
    rec.unlockMap();
    try std.testing.expect(!gc_runtime.inTraceSensitiveLock());
}

test "ThreadLocal value index is secure lazy failure atomic and exact" {
    const Providers = struct {
        var calls: usize = 0;

        fn firstContext() std.mem.Allocator.Error!ThreadLocalHashContext {
            calls += 1;
            return .{ .seed = 0x544c_4f43_414c_0001 };
        }

        fn unavailableContext() std.mem.Allocator.Error!ThreadLocalHashContext {
            calls += 1;
            return error.OutOfMemory;
        }
    };

    var empty: ThreadLocalValueMap = .{};
    defer empty.deinit(std.testing.allocator);
    try std.testing.expect(empty.get(7) == null);
    try std.testing.expect(!empty.remove(7));
    try std.testing.expect(empty.context == null);
    try std.testing.expectEqual(@as(usize, 0), empty.capacity());

    Providers.calls = 0;
    try std.testing.expectError(
        error.OutOfMemory,
        empty.putUsing(
            std.testing.allocator,
            7,
            Value.num(7),
            Providers.unavailableContext,
        ),
    );
    try std.testing.expectEqual(@as(usize, 1), Providers.calls);
    try std.testing.expect(empty.context == null);
    try std.testing.expectEqual(@as(usize, 0), empty.count());
    try std.testing.expectEqual(@as(usize, 0), empty.capacity());

    var allocation_failure = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var failed: ThreadLocalValueMap = .{};
    defer failed.deinit(allocation_failure.allocator());
    Providers.calls = 0;
    try std.testing.expectError(
        error.OutOfMemory,
        failed.putUsing(
            allocation_failure.allocator(),
            7,
            Value.num(7),
            Providers.firstContext,
        ),
    );
    try std.testing.expectEqual(@as(usize, 1), Providers.calls);
    try std.testing.expect(failed.context == null);
    try std.testing.expectEqual(@as(usize, 0), failed.count());
    try std.testing.expectEqual(@as(usize, 0), failed.capacity());
    try std.testing.expectEqual(allocation_failure.allocated_bytes, allocation_failure.freed_bytes);

    const target_mask: u64 = 1023;
    const collision_count = 32;
    const legacy_context = std.hash_map.AutoContext(u64){};
    var tids: [collision_count]u64 = undefined;
    var candidate: u64 = 1;
    var found: usize = 0;
    while (found != tids.len) : (candidate += 1) {
        if (legacy_context.hash(candidate) & target_mask != 0) continue;
        tids[found] = candidate;
        found += 1;
    }

    var map: ThreadLocalValueMap = .{};
    defer map.deinit(std.testing.allocator);
    Providers.calls = 0;
    var secure_buckets: [target_mask + 1]bool = @splat(false);
    var secure_bucket_count: usize = 0;
    for (tids, 0..) |tid, index| {
        try std.testing.expectEqual(@as(u64, 0), legacy_context.hash(tid) & target_mask);
        try map.putUsing(
            std.testing.allocator,
            tid,
            Value.num(@floatFromInt(index)),
            if (index == 0) Providers.firstContext else Providers.unavailableContext,
        );
        const secure_bucket: usize = @intCast(map.context.?.hash(tid) & target_mask);
        if (!secure_buckets[secure_bucket]) {
            secure_buckets[secure_bucket] = true;
            secure_bucket_count += 1;
        }
        try std.testing.expectEqual(@as(f64, @floatFromInt(index)), map.get(tid).?.asNum());
    }
    try std.testing.expectEqual(@as(usize, 1), Providers.calls);
    try std.testing.expect(secure_bucket_count > tids.len / 2);
    try std.testing.expectEqual(tids.len, map.count());

    const installed_seed = map.context.?.seed;
    try map.putUsing(
        std.testing.allocator,
        tids[1],
        Value.num(870),
        Providers.unavailableContext,
    );
    try std.testing.expectEqual(@as(usize, 1), Providers.calls);
    try std.testing.expectEqual(installed_seed, map.context.?.seed);
    try std.testing.expectEqual(@as(f64, 870), map.get(tids[1]).?.asNum());
    try std.testing.expect(map.remove(tids[0]));
    try std.testing.expect(map.get(tids[0]) == null);
    try std.testing.expectEqual(@as(f64, 870), map.get(tids[1]).?.asNum());
    try std.testing.expectEqual(tids.len - 1, map.count());
}

fn rememberThreadLocalForCurrentThread(self: *Interpreter, rec: *TLRecord) !void {
    const thread_rec = currentThreadRecord(self) orelse return;
    if (thread_rec.id == 0) return;
    const io = agent.engineIo();
    if (rec.owner) |owner| gc_mod.barrierCell(owner);
    thread_rec.join_mutex.lockUncancelable(io);
    defer thread_rec.join_mutex.unlock(io);
    for (thread_rec.touched_thread_locals.items) |seen| {
        if (seen == rec) return;
    }
    gc_runtime.enterTraceSensitiveLock();
    defer gc_runtime.leaveTraceSensitiveLock();
    try thread_rec.touched_thread_locals.append(thread_rec.ctx.gpa, rec);
}

fn forgetThreadLocalForCurrentThread(self: *Interpreter, rec: *TLRecord) void {
    const thread_rec = currentThreadRecord(self) orelse return;
    if (thread_rec.id == 0) return;
    const io = agent.engineIo();
    thread_rec.join_mutex.lockUncancelable(io);
    defer thread_rec.join_mutex.unlock(io);
    for (thread_rec.touched_thread_locals.items, 0..) |seen, idx| {
        if (seen == rec) {
            gc_runtime.enterTraceSensitiveLock();
            _ = thread_rec.touched_thread_locals.swapRemove(idx);
            gc_runtime.leaveTraceSensitiveLock();
            return;
        }
    }
}

fn clearThreadLocalValuesForCurrentThread(thread_rec: *ThreadRecord) void {
    const io = agent.engineIo();
    thread_rec.join_mutex.lockUncancelable(io);
    defer thread_rec.join_mutex.unlock(io);
    if (thread_rec.touched_thread_locals.items.len == 0) return;
    const tid = currentTid();
    for (thread_rec.touched_thread_locals.items) |rec| {
        rec.lockMap();
        _ = rec.map.remove(tid);
        rec.unlockMap();
    }
    thread_rec.touched_thread_locals.deinit(thread_rec.ctx.gpa);
    thread_rec.touched_thread_locals = .empty;
}

const UnlockTokenRecord = struct {
    brand: SyncBrand = sync_brand_unlock_token,
    lock: std.atomic.Value(?*LockRecord) = .init(null),
    acquisition_id: std.atomic.Value(u64) = .init(0),
    gc_owned: bool = false,
};

inline fn traceThreadValue(v: anytype, val: Value) void {
    gc_mod.markValue(v, val);
}

fn traceHoldJob(job: *HoldJob, v: anytype) void {
    v.mark(job.lock.owner);
    v.mark(job.outer);
    if (job.cb) |cb| traceThreadValue(v, cb);
}

pub fn traceHoldJobRoot(raw: *anyopaque, v: anytype) void {
    const job: *HoldJob = @ptrCast(@alignCast(raw));
    traceHoldJob(job, v);
}

pub fn relocateHoldJobRoot(raw: *anyopaque, v: anytype) void {
    const job: *HoldJob = @ptrCast(@alignCast(raw));
    relocateHoldJob(job, v);
}

fn barrierHoldJob(job: *HoldJob) void {
    const owner: ?*anyopaque = if (job.lock.owner) |o| @ptrCast(o) else null;
    gc_mod.barrierCellFrom(owner, @ptrCast(job.outer));
    if (job.cb) |cb| gc_mod.barrierValueFrom(owner, cb);
}

fn traceLockRecordRoots(rec: *LockRecord, v: anytype) void {
    rec.mutex.lockUncancelable(agent.engineIo());
    defer rec.mutex.unlock(agent.engineIo());
    for (rec.pending_front.items) |job| traceHoldJob(job, v);
    for (rec.pending.items[rec.pending_head..]) |job| traceHoldJob(job, v);
}

fn traceCondRecordRoots(rec: *CondRecord, v: anytype) void {
    rec.mutex.lockUncancelable(agent.engineIo());
    defer rec.mutex.unlock(agent.engineIo());
    for (rec.queue.items[rec.queue_head..]) |entry| switch (entry) {
        .sync => {},
        .asynchronous => |w| {
            v.mark(w.lock.owner);
            v.mark(w.outer);
        },
    };
}

fn traceThreadLocalRoots(rec: *TLRecord, v: anytype) void {
    rec.lockMap();
    defer rec.unlockMap();
    var it = rec.map.valueIterator();
    while (it.next()) |val| traceThreadValue(v, val.*);
}

/// Trace JS roots hidden behind native `private_data` records owned by this
/// module. `gc.zig` calls this from the Object tracer after the object itself is
/// marked; this covers host-side queues that are not ordinary JS properties.
pub fn traceNativePrivateData(o: *value.Object, v: anytype) void {
    const pd = o.private_data orelse return;
    switch (o.private_data_tag) {
        .jsthread_lock => traceLockRecordRoots(@ptrCast(@alignCast(pd)), v),
        .jsthread_condition => traceCondRecordRoots(@ptrCast(@alignCast(pd)), v),
        .jsthread_thread_local => traceThreadLocalRoots(@ptrCast(@alignCast(pd)), v),
        .jsthread_release_state => {
            const st: *ReleaseState = @ptrCast(@alignCast(pd));
            v.mark(st.lock.owner);
            traceLockRecordRoots(st.lock, v);
        },
        .jsthread_unlock_token => {
            const tok: *UnlockTokenRecord = @ptrCast(@alignCast(pd));
            if (tok.lock.load(.acquire)) |lock| {
                v.mark(lock.owner);
                traceLockRecordRoots(lock, v);
            }
        },
        .jsthread_thread, .abort_signal, .form_data_native_blob, .fetch_headers, .promise, .temporal, .native_realm, .owned_code_arena, .auto_accessor_key, .owned_native_payload, .readable_stream_sink, .host, .none => {},
    }
}

pub fn finalizeNativePrivateData(o: *value.Object, gpa: std.mem.Allocator) void {
    const pd = o.private_data orelse return;
    switch (o.private_data_tag) {
        .jsthread_unlock_token => {
            const tok: *UnlockTokenRecord = @ptrCast(@alignCast(pd));
            o.private_data = null;
            o.private_data_tag = .none;
            if (tok.gc_owned) gpa.destroy(tok);
        },
        .jsthread_lock => {
            const lock: *LockRecord = @ptrCast(@alignCast(pd));
            o.private_data = null;
            o.private_data_tag = .none;
            if (lock.gc_owned) {
                if (lock.backing_allocator) |alloc| {
                    lock.pending.deinit(alloc);
                    lock.pending_front.deinit(alloc);
                }
                gpa.destroy(lock);
            }
        },
        .jsthread_condition => {
            const cond: *CondRecord = @ptrCast(@alignCast(pd));
            o.private_data = null;
            o.private_data_tag = .none;
            if (cond.gc_owned) {
                if (cond.backing_allocator) |alloc| {
                    for (cond.queue.items[cond.queue_head..]) |entry| {
                        switch (entry) {
                            .sync => |ticket| alloc.destroy(ticket),
                            .asynchronous => {},
                        }
                    }
                    cond.queue.deinit(alloc);
                    var cur = cond.free_tickets;
                    while (cur) |ticket| {
                        const next = ticket.next_free;
                        alloc.destroy(ticket);
                        cur = next;
                    }
                    cond.free_tickets = null;
                }
                gpa.destroy(cond);
            }
        },
        .jsthread_thread_local => {
            const tl: *TLRecord = @ptrCast(@alignCast(pd));
            o.private_data = null;
            o.private_data_tag = .none;
            if (tl.gc_owned) {
                tl.map.deinit(tl.arena);
                gpa.destroy(tl);
            }
        },
        else => {},
    }
}

fn relocateHoldJob(job: *HoldJob, v: anytype) void {
    gc_relocation.rewriteOptionalSlot(v, value.Object, &job.lock.owner);
    gc_relocation.rewriteRequiredSlot(v, value.Object, &job.outer);
    gc_relocation.rewriteOptionalValueSlot(v, &job.cb);
}

fn relocateLockRecordRoots(record: *LockRecord, v: anytype) void {
    gc_relocation.rewriteOptionalSlot(v, value.Object, &record.owner);
    for (record.pending_front.items) |job| relocateHoldJob(job, v);
    for (record.pending.items[record.pending_head..]) |job| relocateHoldJob(job, v);
}

fn relocateCondRecordRoots(record: *CondRecord, v: anytype) void {
    gc_relocation.rewriteOptionalSlot(v, value.Object, &record.owner);
    for (record.queue.items[record.queue_head..]) |entry| switch (entry) {
        .sync => {},
        .asynchronous => |waiter| {
            gc_relocation.rewriteOptionalSlot(v, value.Object, &waiter.lock.owner);
            gc_relocation.rewriteRequiredSlot(v, value.Object, &waiter.outer);
        },
    };
}

fn relocateThreadLocalRoots(record: *TLRecord, v: anytype) void {
    gc_relocation.rewriteOptionalSlot(v, value.Object, &record.owner);
    var it = record.map.valueIterator();
    while (it.next()) |slot| gc_relocation.rewriteValueSlot(v, slot);
}

pub fn relocateNativePrivateData(o: *value.Object, v: anytype) void {
    const pd = o.private_data orelse return;
    switch (o.private_data_tag) {
        .jsthread_lock => relocateLockRecordRoots(@ptrCast(@alignCast(pd)), v),
        .jsthread_condition => relocateCondRecordRoots(@ptrCast(@alignCast(pd)), v),
        .jsthread_thread_local => relocateThreadLocalRoots(@ptrCast(@alignCast(pd)), v),
        .jsthread_release_state => {
            const state: *ReleaseState = @ptrCast(@alignCast(pd));
            relocateLockRecordRoots(state.lock, v);
        },
        .jsthread_unlock_token => {
            const tok: *UnlockTokenRecord = @ptrCast(@alignCast(pd));
            if (tok.lock.load(.acquire)) |lock| relocateLockRecordRoots(lock, v);
        },
        .jsthread_thread, .abort_signal, .form_data_native_blob, .fetch_headers, .promise, .temporal, .native_realm, .owned_code_arena, .auto_accessor_key, .owned_native_payload, .readable_stream_sink, .host, .none => {},
    }
}

test "jsthread native private relocation mirrors every traced payload" {
    var old_objects: [9]value.Object = undefined;
    var new_objects: [9]value.Object = undefined;
    var lock = LockRecord{ .gil = undefined, .owner = &old_objects[0] };
    var hold = HoldJob{
        .lock = &lock,
        .outer = &old_objects[1],
        .cb = Value.obj(&old_objects[2]),
        .release_state = .{ .lock = &lock },
    };
    var pending = [_]*HoldJob{&hold};
    lock.pending = .fromOwnedSlice(&pending);

    var waiter_lock = LockRecord{ .gil = undefined, .owner = &old_objects[4] };
    var waiter = AsyncCondWaiter{
        .lock = &waiter_lock,
        .outer = &old_objects[5],
        .job = .{
            .lock = &waiter_lock,
            .outer = &old_objects[5],
            .cb = Value.undef(),
            .release_state = .{ .lock = &waiter_lock },
        },
    };
    var queue = [_]CondEntry{.{ .asynchronous = &waiter }};
    var condition = CondRecord{
        .gil = undefined,
        .owner = &old_objects[3],
        .queue = .fromOwnedSlice(&queue),
    };

    var thread_local = TLRecord{
        .gil = undefined,
        .arena = std.testing.allocator,
        .owner = &old_objects[6],
    };
    defer thread_local.map.deinit(std.testing.allocator);
    try thread_local.map.put(std.testing.allocator, 7, Value.obj(&old_objects[7]));
    var release_lock = LockRecord{ .gil = undefined, .owner = &old_objects[8] };
    var release = ReleaseState{ .lock = &release_lock };

    var lock_object = value.Object{ .private_data = &lock, .private_data_tag = .jsthread_lock };
    var condition_object = value.Object{ .private_data = &condition, .private_data_tag = .jsthread_condition };
    var local_object = value.Object{ .private_data = &thread_local, .private_data_tag = .jsthread_thread_local };
    var release_object = value.Object{ .private_data = &release, .private_data_tag = .jsthread_release_state };

    const Plan = struct {
        old_objects: *[9]value.Object,
        new_objects: *[9]value.Object,

        pub fn resolve(self: *const @This(), old: *anyopaque) *anyopaque {
            for (self.old_objects, 0..) |*object, index|
                if (old == @as(*anyopaque, @ptrCast(object)))
                    return @ptrCast(&self.new_objects[index]);
            return old;
        }
    };
    const plan = Plan{ .old_objects = &old_objects, .new_objects = &new_objects };
    relocateNativePrivateData(&lock_object, &plan);
    relocateNativePrivateData(&condition_object, &plan);
    relocateNativePrivateData(&local_object, &plan);
    relocateNativePrivateData(&release_object, &plan);

    try std.testing.expectEqual(&new_objects[0], lock.owner.?);
    try std.testing.expectEqual(&new_objects[1], hold.outer);
    try std.testing.expectEqual(&new_objects[2], hold.cb.?.asObj());
    try std.testing.expectEqual(&new_objects[3], condition.owner.?);
    try std.testing.expectEqual(&new_objects[4], waiter_lock.owner.?);
    try std.testing.expectEqual(&new_objects[5], waiter.outer);
    try std.testing.expectEqual(&new_objects[6], thread_local.owner.?);
    try std.testing.expectEqual(&new_objects[7], thread_local.map.get(7).?.asObj());
    try std.testing.expectEqual(&new_objects[8], release_lock.owner.?);
}

test "jsthread private-data tracer ignores unowned opaque data" {
    const FakePrivateData = struct {
        brand: SyncBrand = sync_brand_lock,
    };
    const Visitor = struct {
        marks: usize = 0,

        pub fn mark(self: *@This(), cell: ?*anyopaque) void {
            _ = cell;
            self.marks += 1;
        }
    };

    var fake = FakePrivateData{};
    var obj = value.Object{ .private_data = &fake };
    var visitor = Visitor{};
    traceNativePrivateData(&obj, &visitor);
    try std.testing.expectEqual(@as(usize, 0), visitor.marks);
}

/// Trace the realm run-loop task queue (`Gil.tasks`). Entries are pending
/// `HoldJob`s for `Lock.asyncHold` / async condition reacquire delivery; if a
/// mid-script GC runs while sync waiters pump this queue, the callback and outer
/// promise must stay live until the task executes.
pub fn traceGilTaskRoots(g: *gil_mod.Gil, v: anytype) void {
    g.lockApi();
    defer g.unlockApi();
    if (g.tasks_head >= g.tasks.items.len) return;
    for (g.tasks.items[g.tasks_head..]) |raw| {
        const job: *HoldJob = @ptrCast(@alignCast(raw));
        traceHoldJob(job, v);
    }
}

/// World-stopped companion to `traceGilTaskRoots`. The task queue and its
/// arena-owned job records stay in place; only their managed payloads move.
pub fn relocateGilTaskRoots(g: *gil_mod.Gil, v: anytype) void {
    if (g.tasks_head >= g.tasks.items.len) return;
    for (g.tasks.items[g.tasks_head..]) |raw| {
        const job: *HoldJob = @ptrCast(@alignCast(raw));
        relocateHoldJob(job, v);
    }
}

/// Rewrite the Context-owned completion and async-join roots for one stable
/// ThreadRecord. Its OS-thread, queue, mutex, and owner pointers are native
/// metadata and deliberately remain unchanged.
pub fn relocateThreadRecordRoots(record: *ThreadRecord, v: anytype) void {
    gc_relocation.rewriteValueSlot(v, &record.result);
    gc_relocation.rewriteValueSlot(v, &record.entry_function);
    for (record.entry_args) |*arg| gc_relocation.rewriteValueSlot(v, arg);
    gc_relocation.rewriteOptionalSlot(v, value.Object, &record.js_obj);
    for (record.pending_joins.items) |*pending|
        gc_relocation.rewriteRequiredSlot(v, value.Object, &pending.promise);
    for (record.settling_joins.items) |*pending|
        gc_relocation.rewriteRequiredSlot(v, value.Object, &pending.promise);
    for (record.touched_thread_locals.items) |tl|
        gc_relocation.rewriteOptionalSlot(v, value.Object, &tl.owner);
}

/// Trace the managed object root in a type-erased synchronous property waiter ticket.
pub fn tracePropTicketRoot(raw: *anyopaque, v: anytype) void {
    const ticket: *PropTicket = @ptrCast(@alignCast(raw));
    v.mark(ticket.obj);
}

/// Rewrite the managed object root in a type-erased synchronous property waiter ticket.
pub fn relocatePropTicketRoot(raw: *anyopaque, v: anytype) void {
    const ticket: *PropTicket = @ptrCast(@alignCast(raw));
    gc_relocation.rewriteRequiredSlot(v, value.Object, &ticket.obj);
}

/// Rewrite the managed fields in a type-erased property waitAsync ticket.
/// The ticket and its captured native queue/thread ownership stay stable.
pub fn relocatePropAsyncTicketRoot(raw: *anyopaque, v: anytype) void {
    const ticket: *PropAsyncTicket = @ptrCast(@alignCast(raw));
    gc_relocation.rewriteRequiredSlot(v, value.Object, &ticket.obj);
    gc_relocation.rewriteRequiredSlot(v, value.Object, &ticket.promise);
}

test "realm root relocation rewrites GIL tasks thread records and property waiters" {
    var old_objects: [9]value.Object = undefined;
    var new_objects: [9]value.Object = undefined;
    var g = gil_mod.Gil{};

    var lock = LockRecord{ .gil = &g, .owner = &old_objects[0] };
    var job = HoldJob{
        .lock = &lock,
        .outer = &old_objects[1],
        .cb = Value.obj(&old_objects[2]),
        .release_state = .{ .lock = &lock },
    };
    var task_items = [_]*anyopaque{@ptrCast(&job)};
    g.tasks = .fromOwnedSlice(&task_items);

    var queue = promise.MicrotaskQueue{};
    var pending_joins = [_]PendingJoin{.{ .promise = &old_objects[5] }};
    var settling_joins = [_]PendingJoin{.{ .promise = &old_objects[6] }};
    var record = ThreadRecord{
        .id = 7,
        .gil = &g,
        .ctx = undefined,
        .result = Value.obj(&old_objects[3]),
        .js_obj = &old_objects[4],
        .pending_joins = .fromOwnedSlice(&pending_joins),
        .settling_joins = .fromOwnedSlice(&settling_joins),
    };
    var ticket = PropAsyncTicket{
        .obj = &old_objects[7],
        .key = "root",
        .deadline_ns = null,
        .promise = &old_objects[8],
        .microtasks = &queue,
        .thread = &record,
        .owner = &g,
    };

    const Plan = struct {
        old_objects: *[9]value.Object,
        new_objects: *[9]value.Object,

        pub fn resolve(self: *const @This(), old: *anyopaque) *anyopaque {
            for (self.old_objects, 0..) |*object, index|
                if (old == @as(*anyopaque, @ptrCast(object)))
                    return @ptrCast(&self.new_objects[index]);
            return old;
        }
    };
    const plan = Plan{ .old_objects = &old_objects, .new_objects = &new_objects };
    relocateGilTaskRoots(&g, &plan);
    relocateThreadRecordRoots(&record, &plan);
    relocatePropAsyncTicketRoot(&ticket, &plan);

    try std.testing.expectEqual(&new_objects[0], lock.owner.?);
    try std.testing.expectEqual(&new_objects[1], job.outer);
    try std.testing.expectEqual(&new_objects[2], job.cb.?.asObj());
    try std.testing.expectEqual(&new_objects[3], record.result.asObj());
    try std.testing.expectEqual(&new_objects[4], record.js_obj.?);
    try std.testing.expectEqual(&new_objects[5], record.pending_joins.items[0].promise);
    try std.testing.expectEqual(&new_objects[6], record.settling_joins.items[0].promise);
    try std.testing.expectEqual(&new_objects[7], ticket.obj);
    try std.testing.expectEqual(&new_objects[8], ticket.promise);
}

fn currentTid() u64 {
    return @intCast(std.Thread.getCurrentId());
}

/// Install Lock/Condition/ThreadLocal alongside Thread (same Context).
fn installSyncAPI(ctx: *Context) !void {
    const a = ctx.arena();
    const rs = ctx.root_shape;
    const obj_proto = realmObjectProto(ctx);
    const fn_proto = realmFunctionProto(ctx);

    const lock_proto = try gc_mod.allocObj(a);
    lock_proto.* = .{ .proto = obj_proto };
    try interp.setNative(a, rs, lock_proto, "hold", 1, lockHoldFn);
    try interp.setNative(a, rs, lock_proto, "asyncHold", 1, lockAsyncHoldFn);
    try interp.setNativeGetter(a, rs, lock_proto, "locked", lockLockedGetter);
    try setTag(ctx, lock_proto, "Lock");
    const lock_ctor = try installCtor(ctx, "Lock", lockCtorFn, lock_proto);

    const cond_proto = try gc_mod.allocObj(a);
    cond_proto.* = .{ .proto = obj_proto };
    try interp.setNative(a, rs, cond_proto, "wait", 1, condWaitFn);
    try interp.setNative(a, rs, cond_proto, "notify", 0, condNotifyFn(false));
    try interp.setNative(a, rs, cond_proto, "notifyAll", 0, condNotifyFn(true));
    try interp.setNative(a, rs, cond_proto, "asyncWait", 1, condAsyncWaitFn);
    try setTag(ctx, cond_proto, "Condition");
    const cond_ctor = try installCtor(ctx, "Condition", condCtorFn, cond_proto);

    const tl_proto = try gc_mod.allocObj(a);
    tl_proto.* = .{ .proto = obj_proto };
    const getter = try gc_mod.allocObj(a);
    getter.* = .{ .native = tlValueGetFn, .proto = fn_proto };
    try interp.installNativeProps(a, rs, getter, "get value", 0);
    const setter = try gc_mod.allocObj(a);
    setter.* = .{ .native = tlValueSetFn, .proto = fn_proto };
    try interp.installNativeProps(a, rs, setter, "set value", 1);
    try tl_proto.setAccessor(a, "value", Value.obj(getter), Value.obj(setter));
    try tl_proto.setAttr(a, "value", .{ .enumerable = false, .configurable = true });
    try setTag(ctx, tl_proto, "ThreadLocal");
    _ = try installCtor(ctx, "ThreadLocal", tlCtorFn, tl_proto);

    // Phase 8 sync-primitive alignment: the current TC39 proposal names these
    // Atomics.Mutex/Atomics.Condition. They reuse our shipped Lock/Condition
    // records while exposing the draft's token-oriented static methods.
    try installMutexStaticAPI(ctx, lock_ctor);
    try installConditionStaticAPI(ctx, cond_ctor);
    if (ctx.env.get("Atomics")) |atomics_v| if (atomics_v.isObject()) {
        try atomics_v.asObj().setOwn(a, rs, "Mutex", Value.obj(lock_ctor));
        try atomics_v.asObj().setAttr(a, "Mutex", .{ .writable = true, .enumerable = false, .configurable = true });
        try atomics_v.asObj().setOwn(a, rs, "Condition", Value.obj(cond_ctor));
        try atomics_v.asObj().setAttr(a, "Condition", .{ .writable = true, .enumerable = false, .configurable = true });
    };
}

/// `Symbol.toStringTag` on a prototype (the corpus checks "[object Lock]").
fn setTag(ctx: *Context, proto: *value.Object, name: []const u8) !void {
    var machine = ctx.interpreter();
    const k = machine.wellKnownSymbolKey("toStringTag") orelse return;
    const a = ctx.arena();
    try proto.setOwn(a, ctx.root_shape, k, try Value.strAlloc(a, name));
    try proto.setAttr(a, k, .{ .writable = false, .enumerable = false, .configurable = true });
}

fn installCtor(ctx: *Context, name: []const u8, f: value.NativeFn, proto: *value.Object) !*value.Object {
    const a = ctx.arena();
    const rs = ctx.root_shape;
    const ctor = try gc_mod.allocObj(a);
    ctor.* = .{ .native = f, .native_ctor = true, .private_data = ctx, .proto = realmFunctionProto(ctx) };
    try ctor.setOwn(a, rs, "prototype", Value.obj(proto));
    try ctor.setAttr(a, "prototype", .{ .writable = false, .enumerable = false, .configurable = false });
    try interp.setConstructor(a, rs, proto, ctor);
    try ctx.env.put(name, Value.obj(ctor));
    try ctx.global_object.setOwn(a, rs, name, Value.obj(ctor));
    try ctx.global_object.setAttr(a, name, .{ .writable = true, .enumerable = false, .configurable = true });
    return ctor;
}

fn installMutexStaticAPI(ctx: *Context, lock_ctor: *value.Object) !void {
    const a = ctx.arena();
    const rs = ctx.root_shape;
    const obj_proto = realmObjectProto(ctx);
    const fn_proto = realmFunctionProto(ctx);

    const token_proto = try gc_mod.allocObj(a);
    token_proto.* = .{ .proto = obj_proto };
    try interp.setNativeGetter(a, rs, token_proto, "locked", unlockTokenLockedGetter);
    try interp.setNative(a, rs, token_proto, "unlock", 0, unlockTokenUnlockFn);
    var machine = ctx.interpreter();
    if (machine.wellKnownSymbolKey("dispose")) |dispose_key|
        try interp.setNative(a, rs, token_proto, dispose_key, 0, unlockTokenDisposeFn);
    try setTag(ctx, token_proto, "Atomics.Mutex.UnlockToken");

    const token_ctor = try gc_mod.allocObj(a);
    token_ctor.* = .{ .native = unlockTokenCtorFn, .native_ctor = true, .private_data = ctx, .proto = fn_proto };
    try interp.installNativeProps(a, rs, token_ctor, "UnlockToken", 0);
    try token_ctor.setOwn(a, rs, "prototype", Value.obj(token_proto));
    try token_ctor.setAttr(a, "prototype", .{ .writable = false, .enumerable = false, .configurable = false });
    try interp.setConstructor(a, rs, token_proto, token_ctor);

    try lock_ctor.setOwn(a, rs, "UnlockToken", Value.obj(token_ctor));
    try lock_ctor.setAttr(a, "UnlockToken", .{ .writable = true, .enumerable = false, .configurable = true });
    // Store immutable %Atomics.Mutex.UnlockToken.prototype% on each static lock
    // function's internal element 0 so GC traces/relocates it and `unlockTokenCreate`
    // never runs user-observable property lookups while holding a LockRecord (#247).
    const lock_fn = try gc_mod.allocObj(a);
    lock_fn.* = .{ .native = mutexStaticLockFn, .proto = fn_proto };
    try interp.installNativeProps(a, rs, lock_fn, "lock", 1);
    try lock_fn.appendInternalElement(a, Value.obj(token_proto));
    try lock_ctor.setOwn(a, rs, "lock", Value.obj(lock_fn));
    try lock_ctor.setAttr(a, "lock", .{ .writable = true, .enumerable = false, .configurable = true });

    const lock_if_fn = try gc_mod.allocObj(a);
    lock_if_fn.* = .{ .native = mutexStaticLockIfAvailableFn, .proto = fn_proto };
    try interp.installNativeProps(a, rs, lock_if_fn, "lockIfAvailable", 2);
    try lock_if_fn.appendInternalElement(a, Value.obj(token_proto));
    try lock_ctor.setOwn(a, rs, "lockIfAvailable", Value.obj(lock_if_fn));
    try lock_ctor.setAttr(a, "lockIfAvailable", .{ .writable = true, .enumerable = false, .configurable = true });
}

fn installConditionStaticAPI(ctx: *Context, cond_ctor: *value.Object) !void {
    const a = ctx.arena();
    const rs = ctx.root_shape;
    try interp.setNative(a, rs, cond_ctor, "wait", 2, conditionStaticWaitFn);
    try interp.setNative(a, rs, cond_ctor, "waitFor", 3, conditionStaticWaitForFn);
    try interp.setNative(a, rs, cond_ctor, "notify", 1, conditionStaticNotifyFn);
}

/// Shared ctor shape: a fresh instance whose private_data is a record of `T`.
fn syncCtor(comptime T: type, comptime ctor_name: []const u8) value.NativeFn {
    return struct {
        fn call(ctx_ptr: *anyopaque, this: Value, args: []const Value) value.HostError!Value {
            _ = this;
            _ = args;
            const self: *Interpreter = @ptrCast(@alignCast(ctx_ptr));
            if (self.new_target.isUndefined()) return self.throwError("TypeError", "calling " ++ ctor_name ++ " constructor without new is invalid");
            const native = self.active_native orelse return self.throwError("TypeError", "constructor lost its context");
            const ctx: *Context = @ptrCast(@alignCast(native.private_data.?));
            const g = ctx.gil orelse return self.throwError("TypeError", "requires an enable_threads Context");
            const a = ctx.arena();
            const gc_enabled = ctx.gc != null;
            const rec_alloc = if (gc_enabled) ctx.gpa else a;
            const rec = try rec_alloc.create(T);
            var rec_owned_by_obj = false;
            errdefer if (!rec_owned_by_obj and gc_enabled) rec_alloc.destroy(rec);
            rec.* = if (T == TLRecord)
                .{ .gil = g, .arena = rec_alloc, .gc_owned = gc_enabled }
            else
                .{ .gil = g, .backing_allocator = if (gc_enabled) ctx.gpa else null, .gc_owned = gc_enabled };
            const o = try gc_mod.allocObj(a);
            o.* = .{ .private_data = rec, .private_data_tag = privateDataTagOf(T) };
            rec.owner = o;
            rec_owned_by_obj = true;
            var obj_root = [1]Value{Value.obj(o)};
            var roots = interp.OperandRoots{ .previous = self.gc_operand_roots, .values = &obj_root };
            self.gc_operand_roots = &roots;
            defer self.gc_operand_roots = roots.previous;
            const p = try self.getProperty(Value.obj(native), "prototype");
            if (p.isObject()) obj_root[0].asObj().proto = p.asObj();
            return obj_root[0];
        }
    }.call;
}

const lockCtorFn = syncCtor(LockRecord, "Lock");
const condCtorFn = syncCtor(CondRecord, "Condition");
const tlCtorFn = syncCtor(TLRecord, "ThreadLocal");

fn brandOf(comptime T: type) SyncBrand {
    if (T == LockRecord) return sync_brand_lock;
    if (T == CondRecord) return sync_brand_condition;
    if (T == TLRecord) return sync_brand_thread_local;
    if (T == UnlockTokenRecord) return sync_brand_unlock_token;
    @compileError("unknown sync record type");
}

fn privateDataTagOf(comptime T: type) value.ObjectPrivateDataTag {
    if (T == LockRecord) return .jsthread_lock;
    if (T == CondRecord) return .jsthread_condition;
    if (T == TLRecord) return .jsthread_thread_local;
    if (T == UnlockTokenRecord) return .jsthread_unlock_token;
    @compileError("unknown sync record type");
}

fn recOf(comptime T: type, this: Value) ?*T {
    if (!this.isObject()) return null;
    const obj = this.asObj();
    if (obj.private_data_tag != privateDataTagOf(T)) return null;
    const pd = obj.private_data orelse return null;
    const tag: *SyncBrand = @ptrCast(@alignCast(pd));
    if (tag.* != brandOf(T)) return null;
    return @ptrCast(@alignCast(pd));
}

const AcquireResult = enum { acquired, timed_out };

fn timeoutMillisToNs(ms: f64) value.HostError!?u64 {
    if (std.math.isNan(ms) or ms == std.math.inf(f64)) return null;
    if (ms <= 0 or ms == -std.math.inf(f64)) return 0;
    const max_ms: f64 = @floatFromInt(std.math.maxInt(u64) / std.time.ns_per_ms);
    const clamped = @min(ms, max_ms);
    return @intFromFloat(@ceil(clamped * std.time.ns_per_ms));
}

fn waitOnLockCond(self: *Interpreter, rec: *LockRecord, timeout: std.Io.Timeout) void {
    const io = agent.engineIo();
    stack_scan.beginPark();
    self.gc_parked.store(true, .release);
    var blocking = runtime_threads.beginBlocking();
    if (self.use_thread_gil) {
        const g = rec.gil;
        g.release();
        io_compat.conditionWaitTimeout(&rec.cond, io, &rec.mutex, timeout) catch {};
        rec.mutex.unlock(io);
        blocking.end();
        g.acquire();
        self.leaveGcPark();
        stack_scan.endPark();
        rec.mutex.lockUncancelable(io);
    } else {
        io_compat.conditionWaitTimeout(&rec.cond, io, &rec.mutex, timeout) catch {};
        // Unlock `rec.mutex` BEFORE `leaveGcPark()` so a STW collector tracing
        // `LockRecord` under `rec.mutex` cannot AB-BA deadlock (#256).
        rec.mutex.unlock(io);
        blocking.end();
        self.leaveGcPark();
        stack_scan.endPark();
        rec.mutex.lockUncancelable(io);
    }
}

fn acquireLock(self: *Interpreter, rec: *LockRecord, timeout_ns: ?u64, err_name: []const u8) value.HostError!AcquireResult {
    const io = agent.engineIo();
    var job_to_enqueue: ?*HoldJob = null;
    defer if (job_to_enqueue) |job| enqueueHoldJobOrRollback(self, job);

    rec.mutex.lockUncancelable(io);
    var mutex_locked = true;
    defer if (mutex_locked) rec.mutex.unlock(io);

    if (rec.locked and (rec.holder == currentTid() or rec.async_runner == currentTid())) {
        if (timeout_ns != null and timeout_ns.? == 0) return .timed_out;
        rec.mutex.unlock(io);
        mutex_locked = false;
        return self.throwError("TypeError", err_name);
    }
    if (rec.locked or rec.sync_waiting > 0) {
        if (timeout_ns != null and timeout_ns.? == 0) return .timed_out;
        if (!self.main_can_block) {
            rec.mutex.unlock(io);
            mutex_locked = false;
            return self.throwError("TypeError", err_name);
        }
        bumpContention("lock_contentions");
        const deadline_ns: ?i96 = if (timeout_ns) |ns|
            std.Io.Timestamp.now(agent.engineIo(), .awake).nanoseconds + ns
        else
            null;
        const my_generation = rec.sync_generation;
        rec.sync_waiting += 1;
        var waiter_active = true;
        defer if (waiter_active) {
            rec.sync_waiting -= 1;
            // If this waiter aborted on timeout or termination while the lock
            // was unlocked (e.g. a release handed off to us), pass the baton to
            // the next queued sync waiter or pending asyncHold job so neither
            // hangs permanently.
            if (!rec.locked) {
                job_to_enqueue = lockReleaseLocked(rec);
            }
        };
        while (rec.locked or rec.sync_generation == my_generation) {
            if (deadline_ns) |d| {
                const now = std.Io.Timestamp.now(agent.engineIo(), .awake).nanoseconds;
                if (d <= now) return .timed_out;
            }
            const tick_ns: u64 = if (deadline_ns) |d| blk: {
                const now = std.Io.Timestamp.now(agent.engineIo(), .awake).nanoseconds;
                if (d <= now) return .timed_out;
                break :blk @min(@as(u64, @intCast(d - now)), 5 * std.time.ns_per_ms);
            } else 5 * std.time.ns_per_ms;
            rec.mutex.unlock(io);
            // No waiter/lock state is held here. Under the experimental
            // parallel mid-script collector, service any root-publication
            // request before this waiter re-enters its bounded native park.
            self.serviceMutatorStopSafepoint();
            self.serviceGcSafepoint();
            pumpTasks(self);
            const stopped = self.isTerminationRequested();
            rec.mutex.lockUncancelable(io);
            if (stopped) {
                waiter_active = false;
                rec.sync_waiting -= 1;
                if (!rec.locked) job_to_enqueue = lockReleaseLocked(rec);
                rec.mutex.unlock(io);
                mutex_locked = false;
                return self.throwError("Error", "worker terminated");
            }
            if (!rec.locked and rec.sync_generation != my_generation) break;
            bumpContention("lock_wait_parks");
            const wait_start = startContentionWaitTimer();
            waitOnLockCond(self, rec, .{ .duration = .{
                .raw = .fromNanoseconds(tick_ns),
                .clock = .awake,
            } });
            finishContentionWaitTimer("lock_wait_ns", wait_start);
        }
        waiter_active = false;
        rec.sync_waiting -= 1;
    }
    rec.locked = true;
    rec.holder = currentTid();
    rec.next_acquisition_id +%= 1;
    if (rec.next_acquisition_id == 0) rec.next_acquisition_id = 1;
    rec.acquisition_id = rec.next_acquisition_id;
    return .acquired;
}

fn acquireLockPreRegistered(self: *Interpreter, rec: *LockRecord, my_generation: u64) value.HostError!void {
    const io = agent.engineIo();
    var job_to_enqueue: ?*HoldJob = null;
    defer if (job_to_enqueue) |job| enqueueHoldJobOrRollback(self, job);

    rec.mutex.lockUncancelable(io);
    var mutex_locked = true;
    defer if (mutex_locked) rec.mutex.unlock(io);

    var waiter_active = true;
    defer if (waiter_active) {
        rec.sync_waiting -= 1;
        if (!rec.locked) {
            job_to_enqueue = lockReleaseLocked(rec);
        }
    };
    while (rec.locked or rec.sync_generation == my_generation) {
        rec.mutex.unlock(io);
        self.serviceMutatorStopSafepoint();
        self.serviceGcSafepoint();
        pumpTasks(self);
        const stopped = self.isTerminationRequested();
        rec.mutex.lockUncancelable(io);
        if (stopped) {
            waiter_active = false;
            rec.sync_waiting -= 1;
            if (!rec.locked) job_to_enqueue = lockReleaseLocked(rec);
            rec.mutex.unlock(io);
            mutex_locked = false;
            return self.throwError("Error", "worker terminated");
        }
        if (!rec.locked and rec.sync_generation != my_generation) break;
        bumpContention("lock_wait_parks");
        const wait_start = startContentionWaitTimer();
        waitOnLockCond(self, rec, .{ .duration = .{
            .raw = .fromNanoseconds(5 * std.time.ns_per_ms),
            .clock = .awake,
        } });
        finishContentionWaitTimer("lock_wait_ns", wait_start);
    }
    waiter_active = false;
    rec.sync_waiting -= 1;
    rec.locked = true;
    rec.holder = currentTid();
    rec.next_acquisition_id +%= 1;
    if (rec.next_acquisition_id == 0) rec.next_acquisition_id = 1;
    rec.acquisition_id = rec.next_acquisition_id;
}

fn validateUnlockTokenBeforeAcquire(self: *Interpreter, token_v: Value) value.HostError!void {
    if (token_v.isUndefined()) return;
    const rec = recOf(UnlockTokenRecord, token_v) orelse
        return self.throwError("TypeError", "Atomics.Mutex expected an UnlockToken");
    if (rec.lock.load(.acquire) != null)
        return self.throwError("TypeError", "Atomics.Mutex UnlockToken is already locked");
}

fn unlockTokenProtoFor(self: *Interpreter) ?*value.Object {
    if (self.active_native) |native| {
        if (native.elementAt(0)) |proto_v| {
            if (proto_v.isObject()) return proto_v.asObj();
        }
    }
    return null;
}

fn unlockTokenCreate(self: *Interpreter, token_v: Value, lock: *LockRecord, cached_proto: ?*value.Object) value.HostError!Value {
    const io = agent.engineIo();
    lock.mutex.lockUncancelable(io);
    const acq_id = lock.acquisition_id;
    lock.mutex.unlock(io);
    const token = if (token_v.isUndefined()) blk: {
        const rec_alloc = self.gc_side_storage orelse self.arena;
        const gc_owned = self.gc_side_storage != null;
        const rec = try rec_alloc.create(UnlockTokenRecord);
        var rec_owned_by_obj = false;
        errdefer if (!rec_owned_by_obj and gc_owned) rec_alloc.destroy(rec);
        rec.* = .{ .gc_owned = gc_owned };
        const obj = try gc_mod.allocObj(self.arena);
        obj.* = .{
            .proto = cached_proto,
            .private_data = rec,
            .private_data_tag = .jsthread_unlock_token,
        };
        rec_owned_by_obj = true;
        break :blk obj;
    } else blk: {
        const rec = recOf(UnlockTokenRecord, token_v) orelse
            return self.throwError("TypeError", "Atomics.Mutex expected an UnlockToken");
        if (rec.lock.cmpxchgStrong(null, lock, .acq_rel, .acquire) != null)
            return self.throwError("TypeError", "Atomics.Mutex UnlockToken is already locked");
        rec.acquisition_id.store(acq_id, .release);
        break :blk token_v.asObj();
    };
    if (token_v.isUndefined()) {
        const rec = recOf(UnlockTokenRecord, Value.obj(token)).?;
        rec.acquisition_id.store(acq_id, .release);
        rec.lock.store(lock, .release);
    }
    if (lock.owner) |lock_owner| {
        gc_mod.barrierCellFrom(@ptrCast(token), @ptrCast(lock_owner));
    } else {
        gc_mod.barrierCell(@ptrCast(token));
    }
    return Value.obj(token);
}

fn unlockTokenCtorFn(ctx_ptr: *anyopaque, this: Value, args: []const Value) value.HostError!Value {
    _ = this;
    _ = args;
    const self: *Interpreter = @ptrCast(@alignCast(ctx_ptr));
    if (self.new_target.isUndefined())
        return self.throwError("TypeError", "calling Atomics.Mutex.UnlockToken constructor without new is invalid");
    const native = self.active_native orelse return self.throwError("TypeError", "UnlockToken constructor lost its context");
    const ctx: *Context = @ptrCast(@alignCast(native.private_data.?));
    const gc_enabled = ctx.gc != null;
    const rec_alloc = if (gc_enabled) ctx.gpa else ctx.arena();
    const rec = try rec_alloc.create(UnlockTokenRecord);
    var rec_owned_by_obj = false;
    errdefer if (!rec_owned_by_obj and gc_enabled) rec_alloc.destroy(rec);
    rec.* = .{ .gc_owned = gc_enabled };
    const obj = try gc_mod.allocObj(ctx.arena());
    obj.* = .{ .private_data = rec, .private_data_tag = .jsthread_unlock_token };
    rec_owned_by_obj = true;
    var obj_root = [1]Value{Value.obj(obj)};
    var roots = interp.OperandRoots{ .previous = self.gc_operand_roots, .values = &obj_root };
    self.gc_operand_roots = &roots;
    defer self.gc_operand_roots = roots.previous;
    const proto = try self.getProperty(Value.obj(native), "prototype");
    if (proto.isObject()) obj_root[0].asObj().proto = proto.asObj();
    return obj_root[0];
}

fn unlockTokenLockedGetter(ctx_ptr: *anyopaque, this: Value, args: []const Value) value.HostError!Value {
    _ = args;
    const self: *Interpreter = @ptrCast(@alignCast(ctx_ptr));
    const rec = recOf(UnlockTokenRecord, this) orelse
        return self.throwError("TypeError", "Atomics.Mutex.UnlockToken.prototype.locked called on incompatible receiver");
    return Value.boolVal(rec.lock.load(.acquire) != null);
}

fn unlockTokenUnlock(self: *Interpreter, rec: *UnlockTokenRecord) value.HostError!bool {
    const lock = rec.lock.load(.acquire) orelse return false;
    var job_to_enqueue: ?*HoldJob = null;
    lock.mutex.lockUncancelable(agent.engineIo());
    if (rec.lock.load(.acquire) != lock) {
        lock.mutex.unlock(agent.engineIo());
        return false;
    }
    const expected_acq = rec.acquisition_id.load(.acquire);
    if (!lock.locked or lock.holder != currentTid() or expected_acq == 0 or lock.acquisition_id != expected_acq) {
        lock.mutex.unlock(agent.engineIo());
        return self.throwError("TypeError", "Atomics.Mutex.UnlockToken does not own the mutex");
    }
    rec.acquisition_id.store(0, .release);
    rec.lock.store(null, .release);
    job_to_enqueue = lockReleaseLocked(lock);
    lock.mutex.unlock(agent.engineIo());
    if (job_to_enqueue) |job| enqueueHoldJobOrRollback(self, job);
    return true;
}

fn unlockTokenUnlockFn(ctx_ptr: *anyopaque, this: Value, args: []const Value) value.HostError!Value {
    _ = args;
    const self: *Interpreter = @ptrCast(@alignCast(ctx_ptr));
    const rec = recOf(UnlockTokenRecord, this) orelse
        return self.throwError("TypeError", "Atomics.Mutex.UnlockToken.prototype.unlock called on incompatible receiver");
    return Value.boolVal(try unlockTokenUnlock(self, rec));
}

fn unlockTokenDisposeFn(ctx_ptr: *anyopaque, this: Value, args: []const Value) value.HostError!Value {
    _ = args;
    const self: *Interpreter = @ptrCast(@alignCast(ctx_ptr));
    const rec = recOf(UnlockTokenRecord, this) orelse
        return self.throwError("TypeError", "Atomics.Mutex.UnlockToken.prototype[Symbol.dispose] called on incompatible receiver");
    _ = try unlockTokenUnlock(self, rec);
    return Value.undef();
}

fn mutexStaticLockFn(ctx_ptr: *anyopaque, this: Value, args: []const Value) value.HostError!Value {
    _ = this;
    const self: *Interpreter = @ptrCast(@alignCast(ctx_ptr));
    const rec = recOf(LockRecord, if (args.len > 0) args[0] else Value.undef()) orelse
        return self.throwError("TypeError", "Atomics.Mutex.lock requires a Mutex argument");
    const token_v = if (args.len > 1) args[1] else Value.undef();
    try validateUnlockTokenBeforeAcquire(self, token_v);
    const root_mark = try self.pushTempRoot(token_v);
    defer self.restoreTempRoots(root_mark);
    _ = try acquireLock(self, rec, null, "Atomics.Mutex.lock cannot acquire the mutex");
    return unlockTokenCreate(self, self.tempRoot(root_mark, token_v), rec, unlockTokenProtoFor(self)) catch |err| {
        lockReleaseIfHeldByCurrent(self, rec);
        return err;
    };
}

fn mutexStaticLockIfAvailableFn(ctx_ptr: *anyopaque, this: Value, args: []const Value) value.HostError!Value {
    _ = this;
    const self: *Interpreter = @ptrCast(@alignCast(ctx_ptr));
    const rec = recOf(LockRecord, if (args.len > 0) args[0] else Value.undef()) orelse
        return self.throwError("TypeError", "Atomics.Mutex.lockIfAvailable requires a Mutex argument");
    const timeout_v = if (args.len > 1) args[1] else Value.undef();
    if (timeout_v.isUndefined())
        return self.throwError("TypeError", "Atomics.Mutex.lockIfAvailable requires a timeout");
    const token_v = if (args.len > 2) args[2] else Value.undef();
    const root_mark = try self.pushTempRoot(token_v);
    defer self.restoreTempRoots(root_mark);
    const timeout_ns = try timeoutMillisToNs(try self.toNumberV(timeout_v));
    const live_token = self.tempRoot(root_mark, token_v);
    // Validate the UnlockToken brand before acquiring (non-UnlockToken throws
    // TypeError without locking), while deferring the already-locked check
    // until acquisition succeeds so contended calls still return `null`.
    if (!live_token.isUndefined() and recOf(UnlockTokenRecord, live_token) == null)
        return self.throwError("TypeError", "Atomics.Mutex expected an UnlockToken");
    switch (try acquireLock(self, rec, timeout_ns, "Atomics.Mutex.lockIfAvailable cannot acquire the mutex")) {
        .acquired => return unlockTokenCreate(self, self.tempRoot(root_mark, token_v), rec, unlockTokenProtoFor(self)) catch |err| {
            lockReleaseIfHeldByCurrent(self, rec);
            return err;
        },
        .timed_out => return Value.nul(),
    }
}

/// `Lock.prototype.hold(fn)` — acquire (parking GIL-released while
/// contended), run fn, release even when fn throws.
fn lockHoldFn(ctx_ptr: *anyopaque, this: Value, args: []const Value) value.HostError!Value {
    const self: *Interpreter = @ptrCast(@alignCast(ctx_ptr));
    const rec = recOf(LockRecord, this) orelse return self.throwError("TypeError", "Lock.prototype.hold called on incompatible receiver");
    const cb = if (args.len > 0) args[0] else Value.undef();
    if (!cb.isCallable()) return self.throwError("TypeError", "Lock.prototype.hold requires a callable argument");
    const root_mark = try self.pushTempRoot(this);
    defer self.restoreTempRoots(root_mark);
    const cb_slot = try self.pushTempRoot(cb);
    rec.mutex.lockUncancelable(agent.engineIo());
    const recursive = rec.locked and (rec.holder == currentTid() or rec.async_runner == currentTid());
    rec.mutex.unlock(agent.engineIo());
    if (recursive) return self.throwError("Error", "Lock is not recursive");
    _ = try acquireLock(self, rec, null, "Lock.prototype.hold cannot block the current thread");
    const out = self.callValueWithThis(self.tempRoot(cb_slot, cb), &.{}, Value.undef());
    // Epilogue guard: a termination thrown from a cond.wait inside cb left
    // the lock unheld (D9) — releasing here would corrupt the lock state.
    lockReleaseIfHeldByCurrent(self, rec);
    return out;
}

fn lockLockedGetter(ctx_ptr: *anyopaque, this: Value, args: []const Value) value.HostError!Value {
    _ = args;
    const self: *Interpreter = @ptrCast(@alignCast(ctx_ptr));
    const rec = recOf(LockRecord, this) orelse return self.throwError("TypeError", "Lock.prototype.locked called on incompatible receiver");
    rec.mutex.lockUncancelable(agent.engineIo());
    defer rec.mutex.unlock(agent.engineIo());
    return Value.boolVal(rec.locked);
}

fn removeSyncCondTicket(rec: *CondRecord, ticket: *SyncCondTicket) void {
    rec.mutex.lockUncancelable(agent.engineIo());
    defer rec.mutex.unlock(agent.engineIo());
    removeSyncCondTicketLocked(rec, ticket);
}

fn removeSyncCondTicketLocked(rec: *CondRecord, ticket: *SyncCondTicket) void {
    _ = rec;
    ticket.canceled = true;
}

fn ackSyncCondTicketLocked(rec: *CondRecord, ticket: *SyncCondTicket) void {
    ticket.consumed = true;
    if (rec.sync_handoff_pending > 0)
        rec.sync_handoff_pending -= 1;
    // Both `rec.queue` and `condNotify` have already finished reading `ticket`
    // (`condNotify` only tracks `sync_handoff_pending`), so recycle it now.
    rec.recycleSyncTicketLocked(ticket);
}

fn waitOnCondRecord(self: *Interpreter, rec: *CondRecord, timeout: std.Io.Timeout) void {
    const io = agent.engineIo();
    stack_scan.beginPark();
    self.gc_parked.store(true, .release);
    var blocking = runtime_threads.beginBlocking();
    if (self.use_thread_gil) {
        const g = rec.gil;
        g.release();
        io_compat.conditionWaitTimeout(&rec.cond, io, &rec.mutex, timeout) catch {};
        rec.mutex.unlock(io);
        blocking.end();
        g.acquire();
        self.leaveGcPark();
        stack_scan.endPark();
        rec.mutex.lockUncancelable(io);
    } else {
        io_compat.conditionWaitTimeout(&rec.cond, io, &rec.mutex, timeout) catch {};
        // Unlock `rec.mutex` BEFORE `leaveGcPark()` to prevent AB-BA deadlock
        // with STW GC tracing `CondRecord` (#256).
        rec.mutex.unlock(io);
        blocking.end();
        self.leaveGcPark();
        stack_scan.endPark();
        rec.mutex.lockUncancelable(io);
    }
}

fn bindTokenAcquisitionLocked(token_rec: ?*UnlockTokenRecord, lock: *LockRecord) void {
    if (token_rec) |tok| {
        tok.acquisition_id.store(lock.acquisition_id, .release);
    }
}

fn condWaitCore(self: *Interpreter, rec: *CondRecord, lock: *LockRecord, timeout_ns: ?u64, token_rec: ?*UnlockTokenRecord) value.HostError!bool {
    const io = agent.engineIo();
    bumpContention("condition_waits");
    rec.mutex.lockUncancelable(io);
    lock.mutex.lockUncancelable(io);
    const token_matches = if (token_rec) |tok|
        (tok.lock.load(.acquire) == lock and lock.acquisition_id != 0 and tok.acquisition_id.load(.acquire) == lock.acquisition_id)
    else
        true;
    const held_by_me = lock.locked and lock.holder == currentTid() and token_matches;
    if (!held_by_me) {
        lock.mutex.unlock(io);
        rec.mutex.unlock(io);
        return self.throwError("TypeError", "Condition wait requires the lock to be held by the caller");
    }
    if (!self.main_can_block and
        (timeout_ns == null or timeout_ns.? != 0 or lock.sync_waiting > 0 or lock.hasPending()))
    {
        lock.mutex.unlock(io);
        rec.mutex.unlock(io);
        return self.throwError("TypeError", "Condition wait cannot block the current thread");
    }
    // Arena-allocated (pooled via `rec.free_tickets`), NOT stack: a canceled
    // ticket stays queued until `popWaiter` discards it, and recycling under
    // `rec.mutex` bounds memory to the peak concurrent waiter count.
    const ticket = rec.takeFreeSyncTicketLocked() orelse (createSyncCondTicketTraceSensitive(rec.backing_allocator orelse self.arena) catch |err| {
        lock.mutex.unlock(io);
        rec.mutex.unlock(io);
        return err;
    });
    ticket.* = .{};
    rec.appendWaiter(self.arena, .{ .sync = ticket }) catch |err| {
        rec.recycleSyncTicketLocked(ticket);
        lock.mutex.unlock(io);
        rec.mutex.unlock(io);
        return err;
    };
    const job_to_enqueue = lockReleaseLocked(lock);
    lock.mutex.unlock(io);
    rec.mutex.unlock(io);
    if (job_to_enqueue) |job| enqueueHoldJobOrRollback(self, job);
    rec.mutex.lockUncancelable(io);
    const deadline_ns: ?i96 = if (timeout_ns) |ns|
        std.Io.Timestamp.now(agent.engineIo(), .awake).nanoseconds + ns
    else
        null;
    // A termination observed here propagates WITHOUT reacquiring the lock
    // (the enclosing hold's epilogue guard skips its release — D9).
    while (!ticket.woken) {
        if (deadline_ns) |d| {
            const now = std.Io.Timestamp.now(agent.engineIo(), .awake).nanoseconds;
            if (d <= now) {
                removeSyncCondTicketLocked(rec, ticket);
                rec.mutex.unlock(io);
                switch (try acquireLock(self, lock, null, "Condition wait cannot reacquire the lock")) {
                    .acquired => {
                        lock.mutex.lockUncancelable(io);
                        bindTokenAcquisitionLocked(token_rec, lock);
                        lock.mutex.unlock(io);
                        return false;
                    },
                    .timed_out => unreachable,
                }
            }
        }
        rec.mutex.unlock(io);
        // Publish roots at the wait loop's lock-free pump point. The sync waiter
        // is not a frozen parked peer; it periodically runs tasks, so it must
        // cooperate with the parallel collector instead of being traced as
        // parked.
        self.serviceMutatorStopSafepoint();
        self.serviceGcSafepoint();
        pumpTasks(self);
        const stopped = self.isTerminationRequested();
        rec.mutex.lockUncancelable(io);
        if (stopped) {
            if (ticket.woken) {
                ackSyncCondTicketLocked(rec, ticket);
                if (rec.sync_handoff_pending == 0) rec.cond.broadcast(io) else rec.cond.signal(io);
            } else {
                removeSyncCondTicketLocked(rec, ticket);
            }
            rec.mutex.unlock(io);
            return self.throwError("Error", "worker terminated");
        }
        if (ticket.woken) break;
        var tick_ns: u64 = 5 * std.time.ns_per_ms;
        if (deadline_ns) |d| {
            const now = std.Io.Timestamp.now(agent.engineIo(), .awake).nanoseconds;
            if (d <= now) {
                removeSyncCondTicketLocked(rec, ticket);
                rec.mutex.unlock(io);
                switch (try acquireLock(self, lock, null, "Condition wait cannot reacquire the lock")) {
                    .acquired => {
                        lock.mutex.lockUncancelable(io);
                        bindTokenAcquisitionLocked(token_rec, lock);
                        lock.mutex.unlock(io);
                        return false;
                    },
                    .timed_out => unreachable,
                }
            }
            tick_ns = @min(tick_ns, @as(u64, @intCast(d - now)));
        }
        bumpContention("condition_wait_parks");
        const wait_start = startContentionWaitTimer();
        waitOnCondRecord(self, rec, .{ .duration = .{
            .raw = .fromNanoseconds(tick_ns),
            .clock = .awake,
        } });
        finishContentionWaitTimer("condition_wait_ns", wait_start);
    }
    // Re-register on `lock` BEFORE acking the condition wake (respecting the
    // global `CondRecord.mutex -> LockRecord.mutex` lock order) so notifyAll's
    // consume-loop guarantees FIFO against async regrants.
    var acquired_immediately = false;
    var my_gen: u64 = 0;
    lock.mutex.lockUncancelable(io);
    if (!lock.locked and lock.sync_waiting == 0) {
        lock.locked = true;
        lock.holder = currentTid();
        lock.next_acquisition_id +%= 1;
        if (lock.next_acquisition_id == 0) lock.next_acquisition_id = 1;
        lock.acquisition_id = lock.next_acquisition_id;
        bindTokenAcquisitionLocked(token_rec, lock);
        acquired_immediately = true;
    } else {
        my_gen = lock.sync_generation;
        lock.sync_waiting += 1;
    }
    lock.mutex.unlock(io);
    ackSyncCondTicketLocked(rec, ticket);
    if (rec.sync_handoff_pending == 0) rec.cond.broadcast(io) else rec.cond.signal(io);
    rec.mutex.unlock(io);
    if (acquired_immediately) return true;
    try acquireLockPreRegistered(self, lock, my_gen);
    lock.mutex.lockUncancelable(io);
    bindTokenAcquisitionLocked(token_rec, lock);
    lock.mutex.unlock(io);
    return true;
}

/// `Condition.prototype.wait(lock)` — atomically release the lock and park;
/// reacquire before returning. Spurious wakeups are permitted by spec, so
/// callers loop on their predicate.
fn condWaitFn(ctx_ptr: *anyopaque, this: Value, args: []const Value) value.HostError!Value {
    const self: *Interpreter = @ptrCast(@alignCast(ctx_ptr));
    const rec = recOf(CondRecord, this) orelse return self.throwError("TypeError", "Condition.prototype.wait called on incompatible receiver");
    const lock = recOf(LockRecord, if (args.len > 0) args[0] else Value.undef()) orelse
        return self.throwError("TypeError", "Condition.prototype.wait requires a Lock argument");
    lock.mutex.lockUncancelable(agent.engineIo());
    const held_by_me = lock.locked and lock.holder == currentTid();
    lock.mutex.unlock(agent.engineIo());
    if (!held_by_me)
        return self.throwError("TypeError", "Condition.prototype.wait requires the lock to be held by the caller");
    if (!self.main_can_block)
        return self.throwError("TypeError", "Condition.prototype.wait cannot block the current thread");
    _ = try condWaitCore(self, rec, lock, null, null);
    return Value.undef();
}

fn condNotify(self: *Interpreter, rec: *CondRecord, count: usize) value.HostError!usize {
    // ONE FIFO domain: wake in arrival order regardless of kind.
    const io = agent.engineIo();
    var n: usize = 0;
    var woken_stack: [64]CondEntry = undefined;
    var woken_stack_len: usize = 0;
    const woken_alloc = rec.backing_allocator orelse self.arena;
    var woken_heap: std.ArrayListUnmanaged(CondEntry) = .empty;
    defer woken_heap.deinit(woken_alloc);
    rec.mutex.lockUncancelable(io);
    var locked = true;
    defer if (locked) rec.mutex.unlock(io);
    const available = rec.queue.items.len - rec.queue_head;
    const wake_cap = @min(count, available);
    const use_heap_woken = wake_cap > woken_stack.len;
    if (use_heap_woken) {
        gc_runtime.enterTraceSensitiveLock();
        defer gc_runtime.leaveTraceSensitiveLock();
        try woken_heap.ensureTotalCapacity(woken_alloc, wake_cap);
    }
    if (self.gc != null and wake_cap > 0) {
        gc_runtime.enterTraceSensitiveLock();
        defer gc_runtime.leaveTraceSensitiveLock();
        try self.gc_temp_roots.ensureUnusedCapacity(self.gcRootAllocator(), wake_cap * 2);
    }
    const notify_root_mark = self.gc_temp_roots.items.len;
    defer self.restoreTempRoots(notify_root_mark);
    var sync_count: usize = 0;
    while (n < count) {
        const entry = rec.popWaiter() orelse break;
        switch (entry) {
            .sync => |t| {
                t.woken = true;
                sync_count += 1;
            },
            .asynchronous => |w| {
                // Root popped async waiters into the pre-reserved temp-root
                // slots BEFORE unlocking `rec.mutex` so moving/parallel GC
                // cannot sweep `w.outer` or `w.lock.owner` in transit (#264).
                if (self.gc != null) {
                    self.gc_temp_roots.appendAssumeCapacity(Value.obj(w.outer));
                    if (w.lock.owner) |lock_owner|
                        self.gc_temp_roots.appendAssumeCapacity(Value.obj(lock_owner));
                }
            },
        }
        if (use_heap_woken) {
            woken_heap.appendAssumeCapacity(entry);
        } else {
            woken_stack[woken_stack_len] = entry;
            woken_stack_len += 1;
        }
        n += 1;
    }
    const woken: []const CondEntry = if (use_heap_woken) woken_heap.items else woken_stack[0..woken_stack_len];

    if (sync_count == 0) {
        // Async-only notifications do not need the sync notifyAll handoff.
        // Deliver their lock regrants outside the condition queue mutex so
        // regrant bookkeeping and realm task enqueueing do not lengthen the
        // condition critical section.
        rec.mutex.unlock(io);
        locked = false;
        wakeAsyncCondWaiters(self, woken);
        return n;
    }
    rec.sync_handoff_pending += sync_count;

    // Mixed wakeups keep FIFO lock-regrant ordering against sync handoff while
    // never acquiring `gil.tasks` locks under `CondRecord.mutex` (#243): install
    // embedded HoldJobs onto `LockRecord` under `rec.mutex -> lock.mutex`, then
    // release `rec.mutex` before enqueueing ready jobs onto `gil.tasks`.
    var ready_stack: [64]*HoldJob = undefined;
    var ready_stack_len: usize = 0;
    var ready_heap: std.ArrayListUnmanaged(*HoldJob) = .empty;
    defer ready_heap.deinit(woken_alloc);
    {
        gc_runtime.enterTraceSensitiveLock();
        defer gc_runtime.leaveTraceSensitiveLock();
        collectAsyncCondRegrants(self, woken, woken_alloc, &ready_stack, &ready_stack_len, &ready_heap);
    }
    rec.cond.broadcast(io);
    if (ready_stack_len > 0 or ready_heap.items.len > 0) {
        rec.mutex.unlock(io);
        locked = false;
        if (ready_stack_len > 0) enqueueHoldJobsOrRollback(self, ready_stack[0..ready_stack_len]);
        if (ready_heap.items.len > 0) enqueueHoldJobsOrRollback(self, ready_heap.items);
        rec.mutex.lockUncancelable(io);
        locked = true;
    }
    // Depth-free handoff (notify-all-shared-lock) + FIFO against
    // async regrants (condition-async-wait): loop until every woken
    // sync waiter has re-registered on its lock.
    while (rec.sync_handoff_pending != 0) {
        if (self.isTerminationRequested()) break;
        // Release `rec.mutex` briefly to service mutator-stop and GC
        // safepoints so a woken waiter parked at a safepoint before
        // `ackSyncCondTicketLocked` cannot deadlock with this notifier.
        rec.mutex.unlock(io);
        locked = false;
        self.serviceMutatorStopSafepoint();
        self.serviceGcSafepoint();
        rec.mutex.lockUncancelable(io);
        locked = true;
        if (rec.sync_handoff_pending == 0) break;
        // Woken sync waiters signal this same condition after re-registering on
        // their lock. The timeout keeps spurious or missed wakes bounded without
        // paying the old fixed 1ms sleep when the waiter acks immediately.
        waitOnCondRecord(self, rec, .{ .duration = .{
            .raw = .fromMilliseconds(1),
            .clock = .awake,
        } });
    }
    return n;
}

fn condNotifyFn(comptime all: bool) value.NativeFn {
    return struct {
        fn call(ctx_ptr: *anyopaque, this: Value, args: []const Value) value.HostError!Value {
            _ = args;
            const self: *Interpreter = @ptrCast(@alignCast(ctx_ptr));
            const rec = recOf(CondRecord, this) orelse return self.throwError("TypeError", "Condition.prototype.notify called on incompatible receiver");
            const n = try condNotify(self, rec, if (all) std.math.maxInt(usize) else 1);
            return Value.num(@floatFromInt(n));
        }
    }.call;
}

fn lockFromToken(self: *Interpreter, token_v: Value, name: []const u8) value.HostError!*LockRecord {
    const token = recOf(UnlockTokenRecord, token_v) orelse
        return self.throwError("TypeError", name);
    return token.lock.load(.acquire) orelse self.throwError("TypeError", name);
}

fn syncTokenAfterWaitError(token_v: Value, lock: *LockRecord) void {
    const token = recOf(UnlockTokenRecord, token_v) orelse return;
    const io = agent.engineIo();
    lock.mutex.lockUncancelable(io);
    const expected_acq = token.acquisition_id.load(.acquire);
    const held_by_me = lock.locked and lock.holder == currentTid() and expected_acq != 0 and lock.acquisition_id == expected_acq;
    lock.mutex.unlock(io);
    if (!held_by_me) {
        token.acquisition_id.store(0, .release);
        _ = token.lock.cmpxchgStrong(lock, null, .acq_rel, .acquire);
    }
}

fn conditionStaticWaitFn(ctx_ptr: *anyopaque, this: Value, args: []const Value) value.HostError!Value {
    _ = this;
    const self: *Interpreter = @ptrCast(@alignCast(ctx_ptr));
    const cond_v = if (args.len > 0) args[0] else Value.undef();
    const token_v = if (args.len > 1) args[1] else Value.undef();
    const rec = recOf(CondRecord, cond_v) orelse
        return self.throwError("TypeError", "Atomics.Condition.wait requires a Condition argument");
    const token_rec = recOf(UnlockTokenRecord, token_v) orelse
        return self.throwError("TypeError", "Atomics.Condition.wait requires a locked UnlockToken");
    const lock = try lockFromToken(self, token_v, "Atomics.Condition.wait requires a locked UnlockToken");
    const root_mark = try self.pushTempRoot(cond_v);
    defer self.restoreTempRoots(root_mark);
    const token_slot = try self.pushTempRoot(token_v);
    _ = condWaitCore(self, rec, lock, null, token_rec) catch |err| {
        syncTokenAfterWaitError(self.tempRoot(token_slot, token_v), lock);
        return err;
    };
    return Value.undef();
}

fn conditionStaticWaitForFn(ctx_ptr: *anyopaque, this: Value, args: []const Value) value.HostError!Value {
    _ = this;
    const self: *Interpreter = @ptrCast(@alignCast(ctx_ptr));
    const cond_v = if (args.len > 0) args[0] else Value.undef();
    const token_v = if (args.len > 1) args[1] else Value.undef();
    const rec = recOf(CondRecord, cond_v) orelse
        return self.throwError("TypeError", "Atomics.Condition.waitFor requires a Condition argument");
    const token_rec = recOf(UnlockTokenRecord, token_v) orelse
        return self.throwError("TypeError", "Atomics.Condition.waitFor requires a locked UnlockToken");
    const lock = try lockFromToken(self, token_v, "Atomics.Condition.waitFor requires a locked UnlockToken");
    const timeout_v = if (args.len > 2) args[2] else Value.undef();
    if (timeout_v.isUndefined())
        return self.throwError("TypeError", "Atomics.Condition.waitFor requires a timeout");
    const timeout_ns = try timeoutMillisToNs(try self.toNumberV(timeout_v));
    const pred = if (args.len > 3) args[3] else Value.undef();
    if (!pred.isUndefined() and !pred.isCallable())
        return self.throwError("TypeError", "Atomics.Condition.waitFor predicate must be callable");
    const root_mark = try self.pushTempRoot(cond_v);
    defer self.restoreTempRoots(root_mark);
    const token_slot = try self.pushTempRoot(token_v);
    const pred_slot: ?usize = if (!pred.isUndefined()) try self.pushTempRoot(pred) else null;

    const start = std.Io.Timestamp.now(agent.engineIo(), .awake).nanoseconds;
    // Validate lock ownership, token identity, and blocking policy up front (#268, #292).
    {
        const io = agent.engineIo();
        lock.mutex.lockUncancelable(io);
        const expected_acq = token_rec.acquisition_id.load(.acquire);
        const held_by_me = lock.locked and lock.holder == currentTid() and
            token_rec.lock.load(.acquire) == lock and expected_acq != 0 and lock.acquisition_id == expected_acq;
        const lock_contended = lock.sync_waiting > 0 or lock.hasPending();
        lock.mutex.unlock(io);
        if (!held_by_me)
            return self.throwError("TypeError", "Atomics.Condition.waitFor requires the lock to be held by the caller");
        if (!self.main_can_block and (timeout_ns == null or timeout_ns.? != 0 or lock_contended))
            return self.throwError("TypeError", "Atomics.Condition.waitFor cannot block the current thread");
    }
    var waited_once = false;
    while (true) {
        if (pred_slot) |s| {
            // Re-verify token identity before predicate evaluation so
            // unlocking the token across predicate iterations is caught (#301).
            const io = agent.engineIo();
            lock.mutex.lockUncancelable(io);
            const expected_acq = token_rec.acquisition_id.load(.acquire);
            const still_valid = lock.locked and lock.holder == currentTid() and
                token_rec.lock.load(.acquire) == lock and expected_acq != 0 and lock.acquisition_id == expected_acq;
            lock.mutex.unlock(io);
            if (!still_valid)
                return self.throwError("TypeError", "Atomics.Condition.waitFor requires the lock to be held by the caller");
            const live_pred = self.tempRoot(s, pred);
            const ok = try self.callValueWithThis(live_pred, &.{}, Value.undef());
            if (ok.toBoolean()) return Value.boolVal(true);
        }
        const remaining: ?u64 = if (timeout_ns) |ns| blk: {
            const elapsed: u64 = @intCast(@max(std.Io.Timestamp.now(agent.engineIo(), .awake).nanoseconds - start, 0));
            if (elapsed >= ns) {
                // Route `timeout === 0` through `condWaitCore(..., 0)` at least
                // once so the lock is released/reacquired and tasks are pumped (#301).
                if (ns == 0 and !waited_once) break :blk 0;
                return Value.boolVal(false);
            }
            break :blk ns - elapsed;
        } else null;
        waited_once = true;
        const notified = condWaitCore(self, rec, lock, remaining, token_rec) catch |err| {
            syncTokenAfterWaitError(self.tempRoot(token_slot, token_v), lock);
            return err;
        };
        if (pred_slot == null) return Value.boolVal(notified);
        if (!notified and timeout_ns != null and timeout_ns.? == 0) return Value.boolVal(false);
    }
}

fn conditionNotifyCount(self: *Interpreter, v: Value) value.HostError!usize {
    if (v.isUndefined()) return std.math.maxInt(usize);
    const n = try self.toNumberV(v);
    if (n == std.math.inf(f64)) return std.math.maxInt(usize);
    if (std.math.isNan(n) or n < 0 or @trunc(n) != n)
        return self.throwError("TypeError", "Atomics.Condition.notify count must be a non-negative integer or Infinity");
    if (n > @as(f64, @floatFromInt(std.math.maxInt(usize)))) return std.math.maxInt(usize);
    return @intFromFloat(n);
}

fn conditionStaticNotifyFn(ctx_ptr: *anyopaque, this: Value, args: []const Value) value.HostError!Value {
    _ = this;
    const self: *Interpreter = @ptrCast(@alignCast(ctx_ptr));
    const rec = recOf(CondRecord, if (args.len > 0) args[0] else Value.undef()) orelse
        return self.throwError("TypeError", "Atomics.Condition.notify requires a Condition argument");
    const count = try conditionNotifyCount(self, if (args.len > 1) args[1] else Value.undef());
    return Value.num(@floatFromInt(try condNotify(self, rec, count)));
}

fn tlValueGetFn(ctx_ptr: *anyopaque, this: Value, args: []const Value) value.HostError!Value {
    _ = args;
    const self: *Interpreter = @ptrCast(@alignCast(ctx_ptr));
    const rec = recOf(TLRecord, this) orelse return self.throwError("TypeError", "ThreadLocal.prototype.value called on incompatible receiver");
    rec.lockMap();
    defer rec.unlockMap();
    return rec.map.get(currentTid()) orelse Value.undef();
}

fn tlValueSetFn(ctx_ptr: *anyopaque, this: Value, args: []const Value) value.HostError!Value {
    const self: *Interpreter = @ptrCast(@alignCast(ctx_ptr));
    const rec = recOf(TLRecord, this) orelse return self.throwError("TypeError", "ThreadLocal.prototype.value called on incompatible receiver");
    const v = if (args.len > 0) args[0] else Value.undef();
    const tid = currentTid();
    if (v.isUndefined()) {
        rec.lockMap();
        const removed = rec.map.remove(tid);
        rec.unlockMap();
        if (removed) forgetThreadLocalForCurrentThread(self, rec);
        return Value.undef();
    }
    // Skip O(N) `touched_thread_locals` scan/lock when this thread already has
    // an entry for `rec` (#299).
    rec.lockMap();
    const already_present = rec.map.get(tid) != null;
    rec.unlockMap();
    if (!already_present) try rememberThreadLocalForCurrentThread(self, rec);
    // Generate initial hash seed outside spinlock `rec.map_lock` (#248).
    const preseeded: ?ThreadLocalHashContext = if (!rec.map.seeded.load(.acquire))
        try newThreadLocalHashContext()
    else
        null;
    rec.lockMap();
    defer rec.unlockMap();
    try rec.map.putWithPreseeded(rec.arena, tid, v, preseeded);
    gc_mod.barrierValueFrom(if (rec.owner) |o| @ptrCast(o) else null, v);
    return Value.undef();
}

// ---- Atomics on plain object properties (Phase 6 step 4) -------------------
// PR-249 SPEC-api 4.5, spec'd line-by-line by
// reference/webkit-249/threads-tests/atomics/property-*.js: each op is one
// SeqCst step on an OWN DATA property. Values are NOT coerced (any JS value
// round-trips by identity); load and the RMW family require an existing own
// data property (absent/accessor/inherited throw); store writes through
// preserving attributes and may create a fresh default-attribute property on
// an extensible object; compareExchange is SameValueZero; wait/notify key on
// (object, property). Property mode only exists in enable_threads Contexts,
// so the test262-visible TypedArray path is untouched.

/// Whether an Atomics call should take the property path.
pub fn isPropertyMode(self: *Interpreter, v: Value) bool {
    return self.gil != null and
        v.isObject() and
        !v.asObj().is_symbol and
        !v.asObj().is_bigint and
        v.asObj().proxyTarget() == null and
        v.asObj().typedArray() == null and
        v.asObj().dataView() == null;
}

fn sameValueZero(a: Value, b: Value) bool {
    if (a.isNumber() and b.isNumber())
        return a.asNum() == b.asNum() or (std.math.isNan(a.asNum()) and std.math.isNan(b.asNum()));
    return value.strictEquals(a, b);
}

fn isAccessor(o: *value.Object, key: []const u8) bool {
    // Read via the property_lock-guarded accessor (not the live map): this runs
    // on the index-keyed property-mode Atomics fall-through where the caller does
    // NOT already hold the lock, so under parallel_js a concurrent
    // defineProperty-accessor could grow o.accessors mid-`get` (the same
    // "grow vs lookup" class fixed in seal/freeze).
    return o.getAccessor(key) != null;
}

fn isLockedNamedAtomicsKey(key: []const u8) bool {
    return value.canonicalIndex(key) == null;
}

fn denseAtomicsIndex(o: *value.Object, key: []const u8) ?usize {
    const i = value.canonicalIndex(key) orelse return null;
    if (!o.is_array or o.is_arguments) return null;
    o.lockProperties();
    const has_meta = o.accessorsMap() != null or o.attrsMap() != null;
    o.unlockProperties();
    if (has_meta) return null;
    return i;
}

fn attrUnlocked(o: *const value.Object, key: []const u8) value.PropAttr {
    if (o.attrsMap()) |m| {
        if (m.get(o.nameHashContextUnlocked(), key)) |a| return a;
    }
    return .{};
}

fn accessorUnlocked(o: *const value.Object, key: []const u8) bool {
    if (o.accessorsMap()) |m| return m.get(o.nameHashContextUnlocked(), key) != null;
    return false;
}

fn namedSlotUnlocked(o: *const value.Object, key: []const u8) ?usize {
    const sh = o.shape orelse return null;
    return @intCast(sh.lookup(key) orelse return null);
}

fn hasNamedSlotLocked(o: *value.Object, key: []const u8) bool {
    o.lockProperties();
    defer o.unlockProperties();
    return namedSlotUnlocked(o, key) != null;
}

fn lockIndexedAtomicsProperty(o: *value.Object, key: []const u8) bool {
    if (value.canonicalIndex(key) == null) return false;
    o.lockIndexedProperty();
    return true;
}

const PropAtomicErr = enum {
    none,
    no_own_prop,
    accessor,
    not_writable,
    non_extensible,
    array_len_not_writable,
    not_number,
};

fn throwPropAtomicErr(self: *Interpreter, op_prefix: []const u8, err: PropAtomicErr) value.HostError {
    var buf: [128]u8 = undefined;
    const suffix: []const u8 = switch (err) {
        .none => unreachable,
        .no_own_prop => "object has no own data property",
        .accessor => "property is an accessor",
        .not_writable => "property is not writable",
        .non_extensible => "cannot add a property to a non-extensible object",
        .array_len_not_writable => "array length is not writable",
        .not_number => "stored value is not a number",
    };
    const msg = std.fmt.bufPrint(&buf, "{s}: {s}", .{ op_prefix, suffix }) catch suffix;
    return self.throwError("TypeError", msg);
}

fn writeOwnDataAtomic(self: *Interpreter, o: *value.Object, key: []const u8, val: Value) value.HostError!void {
    if (value.canonicalIndex(key)) |idx| {
        if ((o.is_array or o.is_arguments) and o.denseElementPresent(idx) and !hasNamedSlotLocked(o, key)) {
            _ = o.atomicDenseElementStore(idx, val);
            if (o.is_arguments) interp.argMapSet(o, idx, val);
            return;
        }
    }
    // Direct own-property update without invoking inherited setters under
    // `indexed_property_lock` (#263).
    try o.setOwn(self.arena, self.root_shape, key, val);
}

const PropDataReadResult = union(enum) { val: Value, err: PropAtomicErr };

fn isExoticVirtualAtomicsKey(o: *const value.Object, key: []const u8) bool {
    // Reject exotic virtual properties (`Array` length, boxed String length and
    // character indices) so property-mode Atomics never creates diverging shadow
    // slots bypassing exotic invariants (#295).
    if (o.is_array and !o.is_arguments and std.mem.eql(u8, key, "length")) return true;
    if (o.boxedPrimitive()) |bp| {
        if (bp.isString()) {
            if (std.mem.eql(u8, key, "length")) return true;
            if (value.canonicalIndex(key)) |idx| {
                var utf16_units: usize = 0;
                for (bp.asStr()) |b| {
                    if (b >= 0xf0) {
                        utf16_units += 2;
                    } else if (b < 0x80 or b >= 0xc0) {
                        utf16_units += 1;
                    }
                }
                if (idx < utf16_units) return true;
            }
        }
    }
    return false;
}

fn ownDataReadLocked(o: *value.Object, key: []const u8) PropDataReadResult {
    if (isExoticVirtualAtomicsKey(o, key)) return .{ .err = .no_own_prop };
    {
        o.lockProperties();
        defer o.unlockProperties();
        if (accessorUnlocked(o, key)) return .{ .err = .no_own_prop };
        if (namedSlotUnlocked(o, key)) |slot| return .{ .val = o.slotsItems()[slot] };
    }
    if (value.canonicalIndex(key)) |idx| {
        if (o.is_array or o.is_arguments) {
            if (o.atomicDenseElementLoad(idx)) |v| return .{ .val = v };
        }
    }
    return .{ .err = .no_own_prop };
}

fn ownDataOrThrow(self: *Interpreter, o: *value.Object, key: []const u8, what: []const u8) value.HostError!Value {
    return switch (ownDataReadLocked(o, key)) {
        .val => |v| v,
        .err => self.throwError("TypeError", what),
    };
}

fn argAt(args: []const Value, i: usize) Value {
    return if (args.len > i) args[i] else Value.undef();
}

pub fn propLoad(self: *Interpreter, args: []const Value) value.HostError!Value {
    const roots = try self.pushTempRootSlice(&.{ args[0], Value.undef() });
    defer self.restoreTempRoots(roots);
    const key_value = try propertyKeyRootValue(self, argAt(args, 1));
    self.setTempRoot(roots + 1, key_value);
    const key = try self.keyOf(self.tempRoot(roots + 1, key_value));
    const o = self.tempRoot(roots, args[0]).asObj();
    const res: PropDataReadResult = blk: {
        const indexed_locked = lockIndexedAtomicsProperty(o, key);
        defer if (indexed_locked) o.unlockIndexedProperty();
        if (denseAtomicsIndex(o, key)) |i| {
            if (o.atomicDenseElementLoad(i)) |v| break :blk .{ .val = v };
        }
        break :blk ownDataReadLocked(o, key);
    };
    return switch (res) {
        .val => |v| v,
        .err => self.throwError("TypeError", "Atomics.load: object has no own property"),
    };
}

pub fn propStore(self: *Interpreter, args: []const Value) value.HostError!Value {
    const raw_v = argAt(args, 2);
    const roots = try self.pushTempRootSlice(&.{ args[0], raw_v, Value.undef() });
    defer self.restoreTempRoots(roots);
    const key_value = try propertyKeyRootValue(self, argAt(args, 1));
    self.setTempRoot(roots + 2, key_value);
    const key = try self.keyOf(self.tempRoot(roots + 2, key_value));
    const o = self.tempRoot(roots, args[0]).asObj();
    const v = self.tempRoot(roots + 1, raw_v);
    if (isExoticVirtualAtomicsKey(o, key))
        return self.throwError("TypeError", "Atomics.store: cannot access exotic virtual property");
    var err_tag: PropAtomicErr = .none;
    const stored_opt: ?Value = blk: {
        const indexed_locked = lockIndexedAtomicsProperty(o, key);
        defer if (indexed_locked) o.unlockIndexedProperty();
        if (denseAtomicsIndex(o, key)) |i| {
            if (o.atomicDenseElementStore(i, v)) |stored| break :blk stored;
        }
        if (isLockedNamedAtomicsKey(key)) {
            o.lockProperties();
            defer o.unlockProperties();
            if (accessorUnlocked(o, key)) {
                err_tag = .accessor;
                break :blk null;
            }
            if (namedSlotUnlocked(o, key)) |slot| {
                if (!attrUnlocked(o, key).writable) {
                    err_tag = .not_writable;
                    break :blk null;
                }
                o.writeExistingSlotUnlocked(@intCast(slot), v);
                break :blk v;
            } else if (!o.isExtensible()) {
                err_tag = .non_extensible;
                break :blk null;
            }
            try o.setOwnUnlocked(self.arena, self.root_shape, key, v);
            break :blk v;
        }
        if (isAccessor(o, key)) {
            err_tag = .accessor;
            break :blk null;
        }
        if (value.canonicalIndex(key)) |idx| {
            if ((o.is_array or o.is_arguments) and o.denseElementPresent(idx) and !hasNamedSlotLocked(o, key)) {
                if (!o.getAttr(key).writable) {
                    err_tag = .not_writable;
                    break :blk null;
                }
                _ = o.atomicDenseElementStore(idx, v);
                if (o.is_arguments) interp.argMapSet(o, idx, v);
                break :blk v;
            }
        }
        if (interp.objectHasOwn(o, key)) {
            if (!o.getAttr(key).writable) {
                err_tag = .not_writable;
                break :blk null;
            }
        } else if (!o.isExtensible()) {
            err_tag = .non_extensible;
            break :blk null;
        }
        if (o.is_array and !o.is_arguments) {
            if (value.canonicalIndex(key)) |i_u32| {
                const i: usize = i_u32;
                const old_len = o.arrayLength();
                if (i >= old_len and !o.getAttr("length").writable) {
                    err_tag = .array_len_not_writable;
                    break :blk null;
                }
                if (!o.getAttr(key).writable) {
                    err_tag = .not_writable;
                    break :blk null;
                }
                const dense_cap: usize = 1 << 24;
                const dense_len = o.elementsLen();
                if (i < dense_cap and i <= dense_len + 1024) {
                    _ = try o.growDenseElement(self.arena, i, v);
                    break :blk v;
                }
                try o.extendArrayLengthFloor(self.arena, i + 1);
            }
        }
        // Property-mode store is a direct own-property operation: an inherited
        // setter cannot intercept the Missing arm and must never run under
        // `indexed_property_lock` (#263).
        try o.setOwn(self.arena, self.root_shape, key, v);
        break :blk v;
    };
    if (stored_opt) |stored| return stored;
    return throwPropAtomicErr(self, "Atomics.store", err_tag);
}

pub fn propExchange(self: *Interpreter, args: []const Value) value.HostError!Value {
    const raw_v = argAt(args, 2);
    const roots = try self.pushTempRootSlice(&.{ args[0], raw_v, Value.undef() });
    defer self.restoreTempRoots(roots);
    const key_value = try propertyKeyRootValue(self, argAt(args, 1));
    self.setTempRoot(roots + 2, key_value);
    const key = try self.keyOf(self.tempRoot(roots + 2, key_value));
    const o = self.tempRoot(roots, args[0]).asObj();
    const v = self.tempRoot(roots + 1, raw_v);
    if (isExoticVirtualAtomicsKey(o, key))
        return self.throwError("TypeError", "Atomics.exchange: cannot access exotic virtual property");
    var err_tag: PropAtomicErr = .none;
    const old_opt: ?Value = blk: {
        const indexed_locked = lockIndexedAtomicsProperty(o, key);
        defer if (indexed_locked) o.unlockIndexedProperty();
        if (denseAtomicsIndex(o, key)) |i| {
            if (o.atomicDenseElementExchange(i, v)) |old| break :blk old;
        }
        if (isLockedNamedAtomicsKey(key)) {
            o.lockProperties();
            defer o.unlockProperties();
            if (accessorUnlocked(o, key)) {
                err_tag = .no_own_prop;
                break :blk null;
            }
            const slot = namedSlotUnlocked(o, key) orelse {
                err_tag = .no_own_prop;
                break :blk null;
            };
            const old = o.slotsItems()[slot];
            if (!attrUnlocked(o, key).writable) {
                err_tag = .not_writable;
                break :blk null;
            }
            o.writeExistingSlotUnlocked(@intCast(slot), v);
            break :blk old;
        }
        const old = switch (ownDataReadLocked(o, key)) {
            .val => |val| val,
            .err => |e| {
                err_tag = e;
                break :blk null;
            },
        };
        if (!o.getAttr(key).writable) {
            err_tag = .not_writable;
            break :blk null;
        }
        try writeOwnDataAtomic(self, o, key, v);
        break :blk old;
    };
    if (old_opt) |old| return old;
    return throwPropAtomicErr(self, "Atomics.exchange", err_tag);
}

pub fn propCompareExchange(self: *Interpreter, args: []const Value) value.HostError!Value {
    const raw_exp = argAt(args, 2);
    const raw_rep = argAt(args, 3);
    const roots = try self.pushTempRootSlice(&.{ args[0], raw_exp, raw_rep, Value.undef() });
    defer self.restoreTempRoots(roots);
    const key_value = try propertyKeyRootValue(self, argAt(args, 1));
    self.setTempRoot(roots + 3, key_value);
    const key = try self.keyOf(self.tempRoot(roots + 3, key_value));
    const o = self.tempRoot(roots, args[0]).asObj();
    const exp = self.tempRoot(roots + 1, raw_exp);
    const rep = self.tempRoot(roots + 2, raw_rep);
    if (isExoticVirtualAtomicsKey(o, key))
        return self.throwError("TypeError", "Atomics.compareExchange: cannot access exotic virtual property");
    var err_tag: PropAtomicErr = .none;
    const old_opt: ?Value = blk: {
        const indexed_locked = lockIndexedAtomicsProperty(o, key);
        defer if (indexed_locked) o.unlockIndexedProperty();
        if (denseAtomicsIndex(o, key)) |i| {
            if (o.atomicDenseElementCompareExchange(i, exp, rep)) |old| break :blk old;
        }
        if (isLockedNamedAtomicsKey(key)) {
            o.lockProperties();
            defer o.unlockProperties();
            if (accessorUnlocked(o, key)) {
                err_tag = .no_own_prop;
                break :blk null;
            }
            const slot = namedSlotUnlocked(o, key) orelse {
                err_tag = .no_own_prop;
                break :blk null;
            };
            const old = o.slotsItems()[slot];
            if (!attrUnlocked(o, key).writable) {
                err_tag = .not_writable;
                break :blk null;
            }
            if (sameValueZero(old, exp))
                o.writeExistingSlotUnlocked(@intCast(slot), rep);
            break :blk old;
        }
        const old = switch (ownDataReadLocked(o, key)) {
            .val => |val| val,
            .err => |e| {
                err_tag = e;
                break :blk null;
            },
        };
        if (!o.getAttr(key).writable) {
            err_tag = .not_writable;
            break :blk null;
        }
        if (sameValueZero(old, exp))
            try writeOwnDataAtomic(self, o, key, rep);
        break :blk old;
    };
    if (old_opt) |old| return old;
    return throwPropAtomicErr(self, "Atomics.compareExchange", err_tag);
}

pub const PropRmwOp = enum { add, sub, and_, or_, xor };

pub fn propRmw(self: *Interpreter, op: PropRmwOp, args: []const Value) value.HostError!Value {
    const raw_op = argAt(args, 2);
    const roots = try self.pushTempRootSlice(&.{ args[0], raw_op, Value.undef() });
    defer self.restoreTempRoots(roots);
    const key_value = try propertyKeyRootValue(self, argAt(args, 1));
    self.setTempRoot(roots + 2, key_value);
    const operand = try self.toNumberV(self.tempRoot(roots + 1, raw_op));
    // Re-derive key bytes from the rooted key value AFTER `toNumberV` so a
    // moving GC triggered by user `valueOf`/`toString` cannot dangle `key` (#240).
    const key = try self.keyOf(self.tempRoot(roots + 2, key_value));
    const o = self.tempRoot(roots, args[0]).asObj();
    if (isExoticVirtualAtomicsKey(o, key))
        return self.throwError("TypeError", "Atomics RMW: cannot access exotic virtual property");
    var err_tag: PropAtomicErr = .none;
    const old_opt: ?Value = blk: {
        const indexed_locked = lockIndexedAtomicsProperty(o, key);
        defer if (indexed_locked) o.unlockIndexedProperty();
        if (denseAtomicsIndex(o, key)) |i| {
            const dense_op: value.Object.DenseElementRmwOp = switch (op) {
                .add => .add,
                .sub => .sub,
                .and_ => .and_,
                .or_ => .or_,
                .xor => .xor,
            };
            if (o.atomicDenseElementRmwNumber(i, operand, dense_op)) |old| break :blk old;
        }
        if (isLockedNamedAtomicsKey(key)) {
            o.lockProperties();
            defer o.unlockProperties();
            if (accessorUnlocked(o, key)) {
                err_tag = .no_own_prop;
                break :blk null;
            }
            const slot = namedSlotUnlocked(o, key) orelse {
                err_tag = .no_own_prop;
                break :blk null;
            };
            const old = o.slotsItems()[slot];
            if (!attrUnlocked(o, key).writable) {
                err_tag = .not_writable;
                break :blk null;
            }
            if (!old.isNumber()) {
                err_tag = .not_number;
                break :blk null;
            }
            const result: f64 = switch (op) {
                .add => old.asNum() + operand,
                .sub => old.asNum() - operand,
                .and_ => @floatFromInt(jsInt32(old.asNum()) & jsInt32(operand)),
                .or_ => @floatFromInt(jsInt32(old.asNum()) | jsInt32(operand)),
                .xor => @floatFromInt(jsInt32(old.asNum()) ^ jsInt32(operand)),
            };
            o.writeExistingSlotUnlocked(@intCast(slot), Value.num(result));
            break :blk old;
        }
        const old = switch (ownDataReadLocked(o, key)) {
            .val => |val| val,
            .err => |e| {
                err_tag = e;
                break :blk null;
            },
        };
        if (!o.getAttr(key).writable) {
            err_tag = .not_writable;
            break :blk null;
        }
        if (!old.isNumber()) {
            err_tag = .not_number;
            break :blk null;
        }
        const result: f64 = switch (op) {
            .add => old.asNum() + operand,
            .sub => old.asNum() - operand,
            .and_ => @floatFromInt(jsInt32(old.asNum()) & jsInt32(operand)),
            .or_ => @floatFromInt(jsInt32(old.asNum()) | jsInt32(operand)),
            .xor => @floatFromInt(jsInt32(old.asNum()) ^ jsInt32(operand)),
        };
        try writeOwnDataAtomic(self, o, key, Value.num(result));
        break :blk old;
    };
    if (old_opt) |old| return old;
    return throwPropAtomicErr(self, "Atomics RMW", err_tag);
}

fn jsInt32(n: f64) i32 {
    if (std.math.isNan(n) or std.math.isInf(n)) return 0;
    const wrapped = @mod(@trunc(n), 4294967296.0);
    const u: u32 = @intFromFloat(if (wrapped < 0) wrapped + 4294967296.0 else wrapped);
    return @bitCast(u);
}

// One FIFO of property waiters per threaded realm, stored on `Gil`.
// `Gil.prop_mutex` serializes the lists independently from the context GIL;
// sync tickets are unlinked before wait returns, while async tickets are owned
// until settlement. Metadata allocation uses `Gil.prop_alloc`, which is the
// Context allocator in real threaded contexts so heap caps cover waiter
// pressure.
const PropTicket = struct {
    obj: *value.Object,
    key: []const u8,
    seq: u64 = 0,
    cond: std.Io.Condition = .init,
    woken: bool = false,
    /// True while `Gil.prop_waiters` owns a pointer to this sync ticket.
    /// Notify unlinks matching tickets before signaling them; timeout and
    /// termination paths unlink their own ticket before returning.
    queued: bool = false,
};
const prop_waiter_reserve_granularity = 16;
const prop_async_reserve_granularity = 16;

pub const PropAsyncTicket = struct {
    obj: *value.Object,
    key: []const u8,
    seq: u64 = 0,
    deadline_ns: ?i96,
    promise: *value.Object,
    microtasks: *promise.MicrotaskQueue,
    /// The JS thread whose local queue was captured at registration time. When
    /// a peer removes this ticket from the global table and settles it after the
    /// owner has begun teardown, settlement reroutes to the realm queue instead
    /// of appending to the owner's stack-local queue after its final flush.
    thread: ?*ThreadRecord,
    /// The realm's gil pointer — the abandon token at Context.destroy.
    owner: *const anyopaque,
    completion: promise.PreparedSettlement = .{},
    exit_completion: promise.PreparedSettlement = .{},
    thread_prev: ?*PropAsyncTicket = null,
    thread_next: ?*PropAsyncTicket = null,
    ready_next: ?*PropAsyncTicket = null,
};

/// Rooted before detaching any ticket. The native links keep bulk completion
/// allocation-free and preserve the table's FIFO order without front removal.
pub const PropAsyncRootFrame = struct {
    parent: ?*PropAsyncRootFrame = null,
    head: ?*PropAsyncTicket = null,
    tail: ?*PropAsyncTicket = null,
    len: usize = 0,

    fn append(self: *PropAsyncRootFrame, ticket: *PropAsyncTicket) void {
        std.debug.assert(ticket.ready_next == null);
        gc_mod.barrierCell(ticket.obj);
        gc_mod.barrierCell(ticket.promise);
        if (self.tail) |tail| tail.ready_next = ticket else self.head = ticket;
        self.tail = ticket;
        self.len += 1;
    }

    fn pop(self: *PropAsyncRootFrame) ?*PropAsyncTicket {
        const ticket = self.head orelse return null;
        self.head = ticket.ready_next;
        ticket.ready_next = null;
        self.len -= 1;
        if (self.head == null) {
            self.tail = null;
            std.debug.assert(self.len == 0);
        }
        return ticket;
    }
};

pub fn tracePropAsyncRoots(frame: ?*PropAsyncRootFrame, v: anytype) void {
    var current = frame;
    while (current) |roots| : (current = roots.parent) {
        var ticket = roots.head;
        var remaining = roots.len;
        while (ticket) |t| : (ticket = t.ready_next) {
            std.debug.assert(remaining != 0);
            remaining -= 1;
            v.mark(t.obj);
            v.mark(t.promise);
        }
        std.debug.assert(remaining == 0);
    }
}

pub fn relocatePropAsyncRoots(frame: ?*PropAsyncRootFrame, v: anytype) void {
    var current = frame;
    while (current) |roots| : (current = roots.parent) {
        var ticket = roots.head;
        var remaining = roots.len;
        while (ticket) |t| : (ticket = t.ready_next) {
            std.debug.assert(remaining != 0);
            remaining -= 1;
            relocatePropAsyncTicketRoot(t, v);
        }
        std.debug.assert(remaining == 0);
    }
}

fn linkPropAsyncOwnerLocked(ticket: *PropAsyncTicket) void {
    const rec = ticket.thread orelse return;
    ticket.thread_next = rec.prop_async_head;
    if (rec.prop_async_head) |head| head.thread_prev = ticket;
    rec.prop_async_head = ticket;
}

fn unlinkPropAsyncOwnerLocked(ticket: *PropAsyncTicket) void {
    const rec = ticket.thread orelse return;
    if (ticket.thread_prev) |previous| {
        previous.thread_next = ticket.thread_next;
    } else {
        std.debug.assert(rec.prop_async_head == ticket);
        rec.prop_async_head = ticket.thread_next;
    }
    if (ticket.thread_next) |next| next.thread_prev = ticket.thread_prev;
    ticket.thread_prev = null;
    ticket.thread_next = null;
}

fn propAsyncAllocator(t: *const PropAsyncTicket) std.mem.Allocator {
    const g: *const gil_mod.Gil = @ptrCast(@alignCast(t.owner));
    return g.prop_alloc;
}

fn reservePropQueueLocked(
    g: *gil_mod.Gil,
    queue: *std.ArrayListUnmanaged(*anyopaque),
    additional: usize,
    granularity: usize,
) !void {
    const spare = queue.capacity - queue.items.len;
    if (spare >= additional) return;
    const extra = @max(additional, granularity);
    gc_runtime.enterTraceSensitiveLock();
    defer gc_runtime.leaveTraceSensitiveLock();
    try queue.ensureTotalCapacity(g.prop_alloc, queue.items.len + extra);
}

fn appendPropTicketLocked(g: *gil_mod.Gil, ticket: *PropTicket) !void {
    try reservePropQueueLocked(g, &g.prop_waiters, 1, prop_waiter_reserve_granularity);
    g.prop_waiter_seq += 1;
    ticket.seq = g.prop_waiter_seq;
    g.prop_waiters.appendAssumeCapacity(@ptrCast(ticket));
    ticket.queued = true;
}

fn appendPropAsyncLocked(g: *gil_mod.Gil, ticket: *PropAsyncTicket) !void {
    try reservePropQueueLocked(g, &g.prop_async, 1, prop_async_reserve_granularity);
    g.prop_waiter_seq += 1;
    ticket.seq = g.prop_waiter_seq;
    g.prop_async.appendAssumeCapacity(@ptrCast(ticket));
    g.prop_async_count.store(g.prop_async.items.len, .release);
}

fn propertyKeyRootValue(self: *Interpreter, input: Value) value.HostError!Value {
    if (input.isString() or (input.isObject() and input.asObj().is_symbol)) return input;
    return self.toPropertyKeyValue(input);
}

fn coercePropWaitTimeout(self: *Interpreter, raw_timeout: Value) value.HostError!?u64 {
    if (raw_timeout.isUndefined()) return null;
    const t_ms = try self.toNumberV(raw_timeout);
    if (std.math.isNan(t_ms) or t_ms == std.math.inf(f64)) return null;
    if (t_ms <= 0) return 0;
    if (t_ms >= 1e12) return null;
    return @intFromFloat(t_ms * std.time.ns_per_ms);
}

/// Property-mode `Atomics.waitAsync(obj, key, expected, timeout)` entry point
/// from JS: roots all arguments first and coerces `timeout` AFTER `ToPropertyKey(key)` (#278).
pub fn propWaitAsyncFromArgs(self: *Interpreter, args: []const Value) value.HostError!Value {
    return propWaitAsyncImpl(self, args, null, true);
}

/// `Atomics.waitAsync(obj, key, expected, timeout)` — the property path.
/// Settlement: a notify resolves "ok" on the notifying thread; expiry
/// resolves "timed-out" from the awaiters' poll points.
pub fn propWaitAsync(self: *Interpreter, args: []const Value, timeout_ns: ?u64) value.HostError!Value {
    return propWaitAsyncImpl(self, args, timeout_ns, false);
}

fn propWaitAsyncImpl(self: *Interpreter, args: []const Value, explicit_timeout_ns: ?u64, coerce_timeout: bool) value.HostError!Value {
    const raw_timeout = if (coerce_timeout and args.len > 3) args[3] else Value.undef();
    const roots = try self.pushTempRootSlice(&.{ args[0], argAt(args, 2), Value.undef(), Value.undef(), Value.undef(), raw_timeout });
    defer self.restoreTempRoots(roots);
    const g = self.gil.?;
    const prop_alloc = g.prop_alloc;
    const key_value = try propertyKeyRootValue(self, argAt(args, 1));
    self.setTempRoot(roots + 4, key_value);
    const timeout_ns: ?u64 = if (coerce_timeout)
        try coercePropWaitTimeout(self, self.tempRoot(roots + 5, raw_timeout))
    else
        explicit_timeout_ns;
    const key_tmp = try self.keyOf(self.tempRoot(roots + 4, key_value));
    const cur_res = blk: {
        const target = self.tempRoot(roots, args[0]).asObj();
        const indexed_locked = lockIndexedAtomicsProperty(target, key_tmp);
        defer if (indexed_locked) target.unlockIndexedProperty();
        break :blk ownDataReadLocked(target, key_tmp);
    };
    const cur = switch (cur_res) {
        .val => |v| v,
        .err => return self.throwError("TypeError", "Atomics.waitAsync: object has no own data property"),
    };
    const unequal = !sameValueZero(cur, self.tempRoot(roots + 1, argAt(args, 2)));
    if (unequal or (timeout_ns != null and timeout_ns.? == 0)) {
        const res = try self.newObject();
        self.setTempRoot(roots + 3, res);
        try self.tempRoot(roots + 3, res).asObj().setOwn(self.arena, self.root_shape, "async", Value.boolVal(false));
        try self.tempRoot(roots + 3, res).asObj().setOwn(self.arena, self.root_shape, "value", if (unequal) Value.str("not-equal") else Value.str("timed-out"));
        return self.tempRoot(roots + 3, res);
    }
    const microtasks = self.microtasks orelse
        return self.throwError("Error", "Atomics.waitAsync requires a microtask queue");
    const key = try prop_alloc.dupe(u8, key_tmp);
    const t = prop_alloc.create(PropAsyncTicket) catch {
        prop_alloc.free(key);
        return error.OutOfMemory;
    };
    var queued = false;
    defer if (!queued) {
        prop_alloc.free(key);
        prop_alloc.destroy(t);
    };
    const promise_value = Value.obj(try promise.newPromise(self));
    self.setTempRoot(roots + 2, promise_value);
    const res = try self.newObject();
    self.setTempRoot(roots + 3, res);
    // Complete the intrinsic result before either native owner can observe it.
    // CreateDataProperty must not invoke setters inherited from Object.prototype.
    try self.tempRoot(roots + 3, res).asObj().setOwn(self.arena, self.root_shape, "async", Value.boolVal(true));
    try self.tempRoot(roots + 3, res).asObj().setOwn(self.arena, self.root_shape, "value", self.tempRoot(roots + 2, promise_value));
    var completion = try promise.PreparedSettlement.prepare(self, microtasks);
    defer completion.cancel(self);
    var exit_completion: promise.PreparedSettlement = .{};
    defer exit_completion.cancel(self);
    if (currentThreadRecord(self)) |rec| if (microtasks != &rec.ctx.microtasks) {
        // Notification may win before or after the owner closes its local
        // queue. Both possible destinations must already own publication space.
        exit_completion = try promise.PreparedSettlement.prepare(self, &rec.ctx.microtasks);
    };
    const io = agent.engineIo();
    const now = std.Io.Timestamp.now(io, .awake).nanoseconds;
    t.* = .{
        .obj = self.tempRoot(roots, args[0]).asObj(),
        .key = key,
        .deadline_ns = if (timeout_ns) |ns| now + ns else null,
        .promise = self.tempRoot(roots + 2, promise_value).asObj(),
        .microtasks = microtasks,
        .thread = currentThreadRecord(self),
        .owner = @ptrCast(g),
    };
    var owner_locked = t.thread != null;
    if (t.thread) |rec| rec.join_mutex.lockUncancelable(io);
    defer if (owner_locked) t.thread.?.join_mutex.unlock(io);
    g.lockPropWaiters();
    var locked = true;
    defer if (locked) g.unlockPropWaiters();
    const cur_locked_res = blk: {
        const indexed_locked = lockIndexedAtomicsProperty(t.obj, key);
        defer if (indexed_locked) t.obj.unlockIndexedProperty();
        break :blk ownDataReadLocked(t.obj, key);
    };
    const cur_locked = switch (cur_locked_res) {
        .val => |v| v,
        .err => {
            g.unlockPropWaiters();
            locked = false;
            if (t.thread) |rec| rec.join_mutex.unlock(io);
            owner_locked = false;
            return self.throwError("TypeError", "Atomics.waitAsync: object has no own data property");
        },
    };
    if (!sameValueZero(cur_locked, self.tempRoot(roots + 1, argAt(args, 2)))) {
        g.unlockPropWaiters();
        locked = false;
        if (t.thread) |rec| rec.join_mutex.unlock(io);
        owner_locked = false;
        try self.tempRoot(roots + 3, res).asObj().setOwn(self.arena, self.root_shape, "async", Value.boolVal(false));
        try self.tempRoot(roots + 3, res).asObj().setOwn(self.arena, self.root_shape, "value", Value.str("not-equal"));
        return self.tempRoot(roots + 3, res);
    }
    try appendPropAsyncLocked(g, t);
    t.completion = completion;
    completion = .{};
    t.exit_completion = exit_completion;
    exit_completion = .{};
    linkPropAsyncOwnerLocked(t);
    gc_mod.barrierCell(t.obj);
    gc_mod.barrierCell(t.promise);
    queued = true;
    bumpContention("property_wait_async_enqueued");
    return self.tempRoot(roots + 3, res);
}

/// The caller's detached batch roots this ticket until the infallible commit.
/// Its owner's mutex also excludes local-to-host reservation handoff.
fn settlePropAsync(self: *Interpreter, t: *PropAsyncTicket, outcome: ?Value) void {
    const io = agent.engineIo();
    if (t.thread) |rec| rec.join_mutex.lockUncancelable(io);
    defer if (t.thread) |rec| rec.join_mutex.unlock(io);
    if (outcome) |result| {
        bumpContention("property_wait_async_settled");
        const pp = promise.promiseOf(Value.obj(t.promise)).?;
        t.completion.fulfillPrimitive(self, pp, result);
    } else t.completion.cancel(self);
    t.exit_completion.cancel(self);
    unlinkPropAsyncOwnerLocked(t);
}

fn drainPropAsyncBatch(self: *Interpreter, batch: *PropAsyncRootFrame, outcome: ?Value) void {
    while (batch.head) |ticket| {
        settlePropAsync(self, ticket, outcome);
        // Publication now owns the Promise's outgoing graph. Remove the old
        // precise root before freeing its native ticket or key.
        _ = batch.pop();
        const prop_alloc = propAsyncAllocator(ticket);
        prop_alloc.free(ticket.key);
        prop_alloc.destroy(ticket);
    }
}

fn transferPropAsyncQueue(self: *Interpreter, rec: *ThreadRecord, from: *promise.MicrotaskQueue, to: *promise.MicrotaskQueue) void {
    if (from == to) return;
    const io = agent.engineIo();
    rec.join_mutex.lockUncancelable(io);
    defer rec.join_mutex.unlock(io);
    var ticket = rec.prop_async_head;
    var transferred = false;
    while (ticket) |t| : (ticket = t.thread_next) {
        std.debug.assert(t.thread == rec);
        if (t.microtasks != from) continue;
        std.debug.assert(t.completion.slot.active and t.completion.slot.queue == from);
        std.debug.assert(t.exit_completion.slot.active and t.exit_completion.slot.queue == to);
        // The owner list includes tickets already detached by a peer. Release
        // every local reservation before transferring the queue's backing.
        t.completion.cancel(self);
        rec.gil.lockPropWaiters();
        t.completion = t.exit_completion;
        t.exit_completion = .{};
        t.microtasks = to;
        rec.gil.unlockPropWaiters();
        transferred = true;
    }
    if (transferred) rec.gil.publishPropertyWaitStateChange();
}

fn abandonPropAsyncQueue(self: *Interpreter, queue: *promise.MicrotaskQueue) void {
    const g = self.gil.?;
    var abandoned = PropAsyncRootFrame{ .parent = self.current_prop_async_roots };
    self.current_prop_async_roots = &abandoned;
    defer self.current_prop_async_roots = abandoned.parent;
    g.lockPropWaiters();
    var write: usize = 0;
    for (g.prop_async.items, 0..) |raw, read| {
        const t: *PropAsyncTicket = @ptrCast(@alignCast(raw));
        if (t.microtasks == queue) {
            abandoned.append(t);
            continue;
        }
        if (write != read) g.prop_async.items[write] = raw;
        write += 1;
    }
    shrinkPropAsyncLocked(g, write);
    g.unlockPropWaiters();
    // Queue cancellation and owner unlinking happen after releasing prop_mutex.
    drainPropAsyncBatch(self, &abandoned, null);
}

/// Resolve expired property waitAsync tickets — called from the awaiters'
/// poll points (awaitValue's GIL-handover loop, the drain tail).
pub fn pollPropAsync(self: *Interpreter) void {
    const g = self.gil orelse return;
    if (g.prop_async_count.load(.acquire) == 0) return;
    const now = std.Io.Timestamp.now(agent.engineIo(), .awake).nanoseconds;
    var expired = PropAsyncRootFrame{ .parent = self.current_prop_async_roots };
    self.current_prop_async_roots = &expired;
    defer self.current_prop_async_roots = expired.parent;
    g.lockPropWaiters();
    collectPropAsyncExpiredLocked(g, now, &expired);
    g.unlockPropWaiters();
    drainPropAsyncBatch(self, &expired, Value.str("timed-out"));
}

/// Earliest finite property `Atomics.waitAsync` deadline owned by this
/// interpreter's microtask queue, or null when that queue has no finite timer.
pub fn nextPropAsyncDeadline(self: *Interpreter) ?i96 {
    const g = self.gil orelse return null;
    if (g.prop_async_count.load(.acquire) == 0) return null;
    const queue = self.microtasks orelse return null;
    var nearest: ?i96 = null;
    g.lockPropWaiters();
    defer g.unlockPropWaiters();
    for (g.prop_async.items) |raw| {
        const t: *PropAsyncTicket = @ptrCast(@alignCast(raw));
        if (t.microtasks != queue) continue;
        if (t.deadline_ns) |d| nearest = if (nearest) |m| @min(m, d) else d;
    }
    return nearest;
}

/// Park a finite property waitAsync owner on the realm progress edge. Promise
/// roots are frozen for a concurrent collector, and the runtime blocking scope
/// inside `Gil.waitForRunLoopStateChange` releases the typed thread's runnable
/// slot until a notify or deadline makes progress possible.
pub fn waitForPropAsyncStateChange(self: *Interpreter, observed: u64, deadline: i96) void {
    const g = self.gil orelse return;
    const now = std.Io.Timestamp.now(agent.engineIo(), .awake).nanoseconds;
    if (deadline <= now) return;
    self.serviceMutatorStopSafepoint();
    self.serviceGcSafepoint();
    stack_scan.beginPark();
    self.gc_parked.store(true, .release);
    defer {
        self.leaveGcPark();
        stack_scan.endPark();
    }
    const released_gil = self.use_thread_gil;
    if (released_gil) g.release();
    defer if (released_gil) g.acquire();
    g.waitForRunLoopStateChange(observed, .{ .duration = .{
        .raw = .fromNanoseconds(@intCast(deadline - now)),
        .clock = .awake,
    } });
}

/// Drop tickets of a dying realm (their promises die with the arena).
pub fn abandonPropAsync(self: *Interpreter) void {
    const g = self.gil.?;
    var abandoned = PropAsyncRootFrame{ .parent = self.current_prop_async_roots };
    self.current_prop_async_roots = &abandoned;
    defer self.current_prop_async_roots = abandoned.parent;
    g.lockPropWaiters();
    for (g.prop_async.items) |raw| {
        const t: *PropAsyncTicket = @ptrCast(@alignCast(raw));
        std.debug.assert(t.owner == @as(*const anyopaque, @ptrCast(g)));
        abandoned.append(t);
    }
    g.prop_async.deinit(g.prop_alloc);
    g.prop_async = .empty;
    g.prop_async_count.store(0, .release);
    g.prop_waiters.deinit(g.prop_alloc);
    g.prop_waiters = .empty;
    g.unlockPropWaiters();
    drainPropAsyncBatch(self, &abandoned, null);
}

fn removePropTicketLocked(g: *gil_mod.Gil, ticket: *PropTicket) void {
    if (!ticket.queued) return;
    var found = false;
    var write: usize = 0;
    var read: usize = 0;
    while (read < g.prop_waiters.items.len) : (read += 1) {
        const raw = g.prop_waiters.items[read];
        const t: *PropTicket = @ptrCast(@alignCast(raw));
        if (t == ticket) {
            ticket.queued = false;
            found = true;
            continue;
        }
        if (write != read) g.prop_waiters.items[write] = raw;
        write += 1;
    }
    shrinkPropWaitersLocked(g, write);
    if (!found) ticket.queued = false;
}

fn propTicketMatches(t: anytype, obj: *value.Object, key: []const u8) bool {
    return t.obj == obj and std.mem.eql(u8, t.key, key);
}

fn shrinkPropWaitersLocked(g: *gil_mod.Gil, len: usize) void {
    if (len == 0) {
        g.prop_waiters.clearRetainingCapacity();
    } else {
        g.prop_waiters.shrinkRetainingCapacity(len);
    }
}

fn shrinkPropAsyncLocked(g: *gil_mod.Gil, len: usize) void {
    if (len == 0) {
        g.prop_async.clearRetainingCapacity();
    } else {
        g.prop_async.shrinkRetainingCapacity(len);
    }
    g.prop_async_count.store(len, .release);
}

fn notifyPropWaitersLocked(g: *gil_mod.Gil, obj: *value.Object, key: []const u8, count: usize, io: std.Io) usize {
    var n: usize = 0;
    var write: usize = 0;
    var read: usize = 0;
    while (read < g.prop_waiters.items.len) : (read += 1) {
        const raw = g.prop_waiters.items[read];
        const t: *PropTicket = @ptrCast(@alignCast(raw));
        if (n < count and !t.woken and propTicketMatches(t, obj, key)) {
            t.woken = true;
            t.queued = false;
            t.cond.signal(io);
            n += 1;
            continue;
        }
        if (write != read) g.prop_waiters.items[write] = raw;
        write += 1;
    }
    shrinkPropWaitersLocked(g, write);
    return n;
}

fn collectPropAsyncNotifyLocked(
    g: *gil_mod.Gil,
    obj: *value.Object,
    key: []const u8,
    limit: usize,
    settle: *PropAsyncRootFrame,
) void {
    const now = std.Io.Timestamp.now(agent.engineIo(), .awake).nanoseconds;
    var n: usize = 0;
    var write: usize = 0;
    var read: usize = 0;
    while (read < g.prop_async.items.len) : (read += 1) {
        const raw = g.prop_async.items[read];
        const t: *PropAsyncTicket = @ptrCast(@alignCast(raw));
        // Skip already-expired async tickets so they neither consume `count`
        // nor spuriously resolve `"ok"` instead of `"timed-out"` (#269).
        const expired = t.deadline_ns != null and t.deadline_ns.? <= now;
        if (n < limit and !expired and propTicketMatches(t, obj, key)) {
            settle.append(t);
            n += 1;
            continue;
        }
        if (write != read) g.prop_async.items[write] = raw;
        write += 1;
    }
    shrinkPropAsyncLocked(g, write);
}

/// Unified FIFO wake across sync (`prop_waiters`) and async (`prop_async`)
/// property waiters ordered by arrival `seq`, skipping expired async tickets (#269).
fn notifyPropMergedLocked(
    g: *gil_mod.Gil,
    obj: *value.Object,
    key: []const u8,
    count: usize,
    now: i96,
    io: std.Io,
    settle: *PropAsyncRootFrame,
) usize {
    var woken: usize = 0;
    var sw: usize = 0;
    var sr: usize = 0;
    var aw: usize = 0;
    var ar: usize = 0;
    const slen = g.prop_waiters.items.len;
    const alen = g.prop_async.items.len;
    while (woken < count) {
        // Advance both cursors to their next matching, eligible waiter.
        while (sr < slen) : (sr += 1) {
            const raw = g.prop_waiters.items[sr];
            const t: *PropTicket = @ptrCast(@alignCast(raw));
            if (!t.woken and propTicketMatches(t, obj, key)) break;
            if (sw != sr) g.prop_waiters.items[sw] = raw;
            sw += 1;
        }
        while (ar < alen) : (ar += 1) {
            const raw = g.prop_async.items[ar];
            const t: *PropAsyncTicket = @ptrCast(@alignCast(raw));
            const expired = t.deadline_ns != null and t.deadline_ns.? <= now;
            if (!expired and propTicketMatches(t, obj, key)) break;
            if (aw != ar) g.prop_async.items[aw] = raw;
            aw += 1;
        }
        const have_sync = sr < slen;
        const have_async = ar < alen;
        if (!have_sync and !have_async) break;
        const pick_sync = if (!have_async) true else if (!have_sync) false else blk: {
            const st: *PropTicket = @ptrCast(@alignCast(g.prop_waiters.items[sr]));
            const at: *PropAsyncTicket = @ptrCast(@alignCast(g.prop_async.items[ar]));
            break :blk st.seq <= at.seq;
        };
        if (pick_sync) {
            const st: *PropTicket = @ptrCast(@alignCast(g.prop_waiters.items[sr]));
            st.woken = true;
            st.queued = false;
            st.cond.signal(io);
            sr += 1;
            woken += 1;
        } else {
            const at: *PropAsyncTicket = @ptrCast(@alignCast(g.prop_async.items[ar]));
            settle.append(at);
            ar += 1;
            woken += 1;
        }
    }
    while (sr < slen) : (sr += 1) {
        if (sw != sr) g.prop_waiters.items[sw] = g.prop_waiters.items[sr];
        sw += 1;
    }
    while (ar < alen) : (ar += 1) {
        if (aw != ar) g.prop_async.items[aw] = g.prop_async.items[ar];
        aw += 1;
    }
    shrinkPropWaitersLocked(g, sw);
    shrinkPropAsyncLocked(g, aw);
    return woken;
}

fn collectPropAsyncExpiredLocked(g: *gil_mod.Gil, now: i96, settle: *PropAsyncRootFrame) void {
    var write: usize = 0;
    var read: usize = 0;
    while (read < g.prop_async.items.len) : (read += 1) {
        const raw = g.prop_async.items[read];
        const t: *PropAsyncTicket = @ptrCast(@alignCast(raw));
        if (t.deadline_ns != null and t.deadline_ns.? <= now) {
            settle.append(t);
            continue;
        }
        if (write != read) g.prop_async.items[write] = raw;
        write += 1;
    }
    shrinkPropAsyncLocked(g, write);
}

test "property waiter notify stable-compacts matching sync tickets" {
    var g = gil_mod.Gil{};
    defer g.prop_waiters.deinit(std.testing.allocator);
    var obj_a: value.Object = undefined;
    var obj_b: value.Object = undefined;
    var t0 = PropTicket{ .obj = &obj_a, .key = "x", .queued = true };
    var t1 = PropTicket{ .obj = &obj_b, .key = "x", .queued = true };
    var t2 = PropTicket{ .obj = &obj_a, .key = "y", .queued = true };
    var t3 = PropTicket{ .obj = &obj_a, .key = "x", .queued = true };
    try g.prop_waiters.append(std.testing.allocator, @ptrCast(&t0));
    try g.prop_waiters.append(std.testing.allocator, @ptrCast(&t1));
    try g.prop_waiters.append(std.testing.allocator, @ptrCast(&t2));
    try g.prop_waiters.append(std.testing.allocator, @ptrCast(&t3));

    const woke = notifyPropWaitersLocked(&g, &obj_a, "x", 1, agent.engineIo());
    try std.testing.expectEqual(@as(usize, 1), woke);
    try std.testing.expect(t0.woken);
    try std.testing.expect(!t0.queued);
    try std.testing.expect(!t1.woken and t1.queued);
    try std.testing.expect(!t2.woken and t2.queued);
    try std.testing.expect(!t3.woken and t3.queued);
    try std.testing.expectEqual(@as(usize, 3), g.prop_waiters.items.len);
    try std.testing.expectEqual(@intFromPtr(&t1), @intFromPtr(@as(*PropTicket, @ptrCast(@alignCast(g.prop_waiters.items[0])))));
    try std.testing.expectEqual(@intFromPtr(&t2), @intFromPtr(@as(*PropTicket, @ptrCast(@alignCast(g.prop_waiters.items[1])))));
    try std.testing.expectEqual(@intFromPtr(&t3), @intFromPtr(@as(*PropTicket, @ptrCast(@alignCast(g.prop_waiters.items[2])))));

    const woke_rest = notifyPropWaitersLocked(&g, &obj_a, "x", std.math.maxInt(usize), agent.engineIo());
    try std.testing.expectEqual(@as(usize, 1), woke_rest);
    try std.testing.expect(t3.woken);
    try std.testing.expect(!t3.queued);
    try std.testing.expectEqual(@as(usize, 2), g.prop_waiters.items.len);
    try std.testing.expectEqual(@intFromPtr(&t1), @intFromPtr(@as(*PropTicket, @ptrCast(@alignCast(g.prop_waiters.items[0])))));
    try std.testing.expectEqual(@intFromPtr(&t2), @intFromPtr(@as(*PropTicket, @ptrCast(@alignCast(g.prop_waiters.items[1])))));
}

test "property waiter removal stable-compacts timed-out sync ticket" {
    var g = gil_mod.Gil{};
    defer g.prop_waiters.deinit(std.testing.allocator);
    var obj_a: value.Object = undefined;
    var obj_b: value.Object = undefined;
    var t0 = PropTicket{ .obj = &obj_a, .key = "x", .queued = true };
    var t1 = PropTicket{ .obj = &obj_b, .key = "x", .queued = true };
    var t2 = PropTicket{ .obj = &obj_a, .key = "y", .queued = true };
    var t3 = PropTicket{ .obj = &obj_a, .key = "x", .queued = true };
    try g.prop_waiters.append(std.testing.allocator, @ptrCast(&t0));
    try g.prop_waiters.append(std.testing.allocator, @ptrCast(&t1));
    try g.prop_waiters.append(std.testing.allocator, @ptrCast(&t2));
    try g.prop_waiters.append(std.testing.allocator, @ptrCast(&t3));

    removePropTicketLocked(&g, &t1);
    try std.testing.expect(!t1.queued);
    try std.testing.expect(t0.queued);
    try std.testing.expect(t2.queued);
    try std.testing.expect(t3.queued);
    try std.testing.expectEqual(@as(usize, 3), g.prop_waiters.items.len);
    try std.testing.expectEqual(@intFromPtr(&t0), @intFromPtr(@as(*PropTicket, @ptrCast(@alignCast(g.prop_waiters.items[0])))));
    try std.testing.expectEqual(@intFromPtr(&t2), @intFromPtr(@as(*PropTicket, @ptrCast(@alignCast(g.prop_waiters.items[1])))));
    try std.testing.expectEqual(@intFromPtr(&t3), @intFromPtr(@as(*PropTicket, @ptrCast(@alignCast(g.prop_waiters.items[2])))));

    removePropTicketLocked(&g, &t0);
    try std.testing.expect(!t0.queued);
    try std.testing.expectEqual(@as(usize, 2), g.prop_waiters.items.len);
    try std.testing.expectEqual(@intFromPtr(&t2), @intFromPtr(@as(*PropTicket, @ptrCast(@alignCast(g.prop_waiters.items[0])))));
    try std.testing.expectEqual(@intFromPtr(&t3), @intFromPtr(@as(*PropTicket, @ptrCast(@alignCast(g.prop_waiters.items[1])))));
}

test "property waitAsync expiry stable-compacts expired tickets" {
    var g = gil_mod.Gil{};
    const prop_alloc = g.prop_alloc;
    defer g.prop_async.deinit(prop_alloc);
    var expired = PropAsyncRootFrame{};
    var obj: value.Object = undefined;
    var t0 = PropAsyncTicket{ .obj = &obj, .key = "a", .deadline_ns = 10, .promise = undefined, .microtasks = undefined, .thread = null, .owner = undefined };
    var t1 = PropAsyncTicket{ .obj = &obj, .key = "b", .deadline_ns = 40, .promise = undefined, .microtasks = undefined, .thread = null, .owner = undefined };
    var t2 = PropAsyncTicket{ .obj = &obj, .key = "c", .deadline_ns = 20, .promise = undefined, .microtasks = undefined, .thread = null, .owner = undefined };
    var t3 = PropAsyncTicket{ .obj = &obj, .key = "d", .deadline_ns = null, .promise = undefined, .microtasks = undefined, .thread = null, .owner = undefined };
    var t4 = PropAsyncTicket{ .obj = &obj, .key = "e", .deadline_ns = 30, .promise = undefined, .microtasks = undefined, .thread = null, .owner = undefined };

    try g.prop_async.append(prop_alloc, @ptrCast(&t0));
    try g.prop_async.append(prop_alloc, @ptrCast(&t1));
    try g.prop_async.append(prop_alloc, @ptrCast(&t2));
    try g.prop_async.append(prop_alloc, @ptrCast(&t3));
    try g.prop_async.append(prop_alloc, @ptrCast(&t4));

    collectPropAsyncExpiredLocked(&g, 25, &expired);
    try std.testing.expectEqual(@as(usize, 2), expired.len);
    try std.testing.expectEqual(@intFromPtr(&t0), @intFromPtr(expired.head.?));
    try std.testing.expectEqual(@intFromPtr(&t2), @intFromPtr(t0.ready_next.?));
    try std.testing.expectEqual(@as(usize, 3), g.prop_async.items.len);
    try std.testing.expectEqual(@intFromPtr(&t1), @intFromPtr(@as(*PropAsyncTicket, @ptrCast(@alignCast(g.prop_async.items[0])))));
    try std.testing.expectEqual(@intFromPtr(&t3), @intFromPtr(@as(*PropAsyncTicket, @ptrCast(@alignCast(g.prop_async.items[1])))));
    try std.testing.expectEqual(@intFromPtr(&t4), @intFromPtr(@as(*PropAsyncTicket, @ptrCast(@alignCast(g.prop_async.items[2])))));

    collectPropAsyncExpiredLocked(&g, 40, &expired);
    try std.testing.expectEqual(@as(usize, 4), expired.len);
    try std.testing.expectEqual(@intFromPtr(&t1), @intFromPtr(t2.ready_next.?));
    try std.testing.expectEqual(@intFromPtr(&t4), @intFromPtr(t1.ready_next.?));
    try std.testing.expectEqual(@as(usize, 1), g.prop_async.items.len);
    try std.testing.expectEqual(@intFromPtr(&t3), @intFromPtr(@as(*PropAsyncTicket, @ptrCast(@alignCast(g.prop_async.items[0])))));
}

test "property waitAsync abandon removes one owner queue" {
    var g = gil_mod.Gil{};
    const prop_alloc = g.prop_alloc;
    defer g.prop_async.deinit(prop_alloc);
    var obj: value.Object = undefined;
    var promise_obj: value.Object = undefined;
    var q0 = promise.MicrotaskQueue{};
    var q1 = promise.MicrotaskQueue{};

    const t0 = try prop_alloc.create(PropAsyncTicket);
    t0.* = .{ .obj = &obj, .key = try prop_alloc.dupe(u8, "a"), .deadline_ns = null, .promise = &promise_obj, .microtasks = &q0, .thread = null, .owner = @ptrCast(&g) };
    const t1 = try prop_alloc.create(PropAsyncTicket);
    errdefer {
        prop_alloc.free(t1.key);
        prop_alloc.destroy(t1);
    }
    t1.* = .{ .obj = &obj, .key = try prop_alloc.dupe(u8, "b"), .deadline_ns = null, .promise = &promise_obj, .microtasks = &q1, .thread = null, .owner = @ptrCast(&g) };
    const t2 = try prop_alloc.create(PropAsyncTicket);
    t2.* = .{ .obj = &obj, .key = try prop_alloc.dupe(u8, "c"), .deadline_ns = null, .promise = &promise_obj, .microtasks = &q0, .thread = null, .owner = @ptrCast(&g) };

    try g.prop_async.append(prop_alloc, @ptrCast(t0));
    try g.prop_async.append(prop_alloc, @ptrCast(t1));
    try g.prop_async.append(prop_alloc, @ptrCast(t2));

    var machine = Interpreter{ .arena = prop_alloc, .env = undefined, .root_shape = undefined, .gil = &g };
    abandonPropAsyncQueue(&machine, &q0);
    try std.testing.expectEqual(@as(usize, 1), g.prop_async.items.len);
    try std.testing.expectEqual(@intFromPtr(t1), @intFromPtr(@as(*PropAsyncTicket, @ptrCast(@alignCast(g.prop_async.items[0])))));

    prop_alloc.free(t1.key);
    prop_alloc.destroy(t1);
    g.prop_async.clearRetainingCapacity();
}

test "property waiter queues reserve capacity chunks" {
    var g = gil_mod.Gil{};
    const prop_alloc = g.prop_alloc;
    defer g.prop_waiters.deinit(prop_alloc);
    defer g.prop_async.deinit(prop_alloc);
    var obj: value.Object = undefined;

    var first_waiter = PropTicket{ .obj = &obj, .key = "x" };
    try appendPropTicketLocked(&g, &first_waiter);
    try std.testing.expect(first_waiter.queued);
    try std.testing.expect(g.prop_waiters.capacity >= prop_waiter_reserve_granularity);

    const waiter_capacity = g.prop_waiters.capacity;
    var waiters = try prop_alloc.alloc(PropTicket, waiter_capacity + 1);
    defer prop_alloc.free(waiters);
    for (waiters) |*ticket| ticket.* = .{ .obj = &obj, .key = "x" };

    var waiter_i: usize = 0;
    while (g.prop_waiters.items.len < waiter_capacity) : (waiter_i += 1) {
        try appendPropTicketLocked(&g, &waiters[waiter_i]);
    }
    try std.testing.expectEqual(waiter_capacity, g.prop_waiters.capacity);

    try appendPropTicketLocked(&g, &waiters[waiter_i]);
    try std.testing.expect(waiters[waiter_i].queued);
    try std.testing.expect(g.prop_waiters.capacity > waiter_capacity);

    var first_async = PropAsyncTicket{ .obj = &obj, .key = "x", .deadline_ns = null, .promise = undefined, .microtasks = undefined, .thread = null, .owner = undefined };
    try appendPropAsyncLocked(&g, &first_async);
    try std.testing.expect(g.prop_async.capacity >= prop_async_reserve_granularity);

    const async_capacity = g.prop_async.capacity;
    var async = try prop_alloc.alloc(PropAsyncTicket, async_capacity + 1);
    defer prop_alloc.free(async);
    for (async) |*ticket| ticket.* = .{ .obj = &obj, .key = "x", .deadline_ns = null, .promise = undefined, .microtasks = undefined, .thread = null, .owner = undefined };

    var async_i: usize = 0;
    while (g.prop_async.items.len < async_capacity) : (async_i += 1) {
        try appendPropAsyncLocked(&g, &async[async_i]);
    }
    try std.testing.expectEqual(async_capacity, g.prop_async.capacity);

    try appendPropAsyncLocked(&g, &async[async_i]);
    try std.testing.expect(g.prop_async.capacity > async_capacity);
}

test "property waiter queue growth uses Gil allocator and is trace-sensitive" {
    var g = gil_mod.Gil{};
    var probe = TraceSensitiveAllocProbe{ .inner = std.testing.allocator };
    g.prop_alloc = probe.allocator();
    defer g.prop_waiters.deinit(g.prop_alloc);
    defer g.prop_async.deinit(g.prop_alloc);

    var obj: value.Object = undefined;
    var waiter = PropTicket{ .obj = &obj, .key = "x" };
    try std.testing.expect(!gc_runtime.inTraceSensitiveLock());
    try appendPropTicketLocked(&g, &waiter);
    try std.testing.expect(probe.saw_trace_sensitive_alloc);
    try std.testing.expect(!gc_runtime.inTraceSensitiveLock());

    probe.saw_trace_sensitive_alloc = false;
    var async = PropAsyncTicket{ .obj = &obj, .key = "x", .deadline_ns = null, .promise = undefined, .microtasks = undefined, .thread = null, .owner = @ptrCast(&g) };
    try appendPropAsyncLocked(&g, &async);
    try std.testing.expect(probe.saw_trace_sensitive_alloc);
    try std.testing.expect(!gc_runtime.inTraceSensitiveLock());
}

test "property waiter metadata counts against heap budget" {
    const ctx = try Context.createWith(std.testing.allocator, .{
        .enable_threads = true,
        .heap_limit_bytes = 8 * 1024 * 1024,
    });
    defer ctx.destroy();

    const g = ctx.gil.?;
    const before = ctx.heapBudgetStats().?.used_bytes;
    const key = try g.prop_alloc.dupe(u8, "budgeted-property-waiter");
    errdefer g.prop_alloc.free(key);
    const ticket = try g.prop_alloc.create(PropAsyncTicket);
    errdefer g.prop_alloc.destroy(ticket);
    ticket.* = .{
        .obj = ctx.global_object,
        .key = key,
        .deadline_ns = null,
        .promise = ctx.global_object,
        .microtasks = &ctx.microtasks,
        .thread = null,
        .owner = @ptrCast(g),
    };
    try appendPropAsyncLocked(g, ticket);

    const after = ctx.heapBudgetStats().?.used_bytes;
    try std.testing.expect(after > before);
}

fn waitPropTicketTimeout(self: *Interpreter, g: *gil_mod.Gil, ticket: *PropTicket, timeout: std.Io.Timeout) error{Timeout}!void {
    const io = agent.engineIo();
    stack_scan.beginPark();
    self.gc_parked.store(true, .release);
    var blocking = runtime_threads.beginBlocking();
    if (self.use_thread_gil) {
        var timed_out = false;
        g.release();
        io_compat.conditionWaitTimeout(&ticket.cond, io, &g.prop_mutex, timeout) catch |err| {
            switch (err) {
                error.Timeout => timed_out = true,
                error.Canceled => {},
            }
        };
        // Avoid lock-order inversion with notifiers: a woken/timed-out waiter
        // must not hold prop_mutex while trying to reacquire the GIL, because a
        // GIL holder may be entering Atomics.notify and need prop_mutex.
        g.unlockPropWaiters();
        blocking.end();
        g.acquire();
        self.leaveGcPark();
        stack_scan.endPark();
        g.lockPropWaiters();
        if (timed_out) return error.Timeout;
    } else {
        var timed_out = false;
        io_compat.conditionWaitTimeout(&ticket.cond, io, &g.prop_mutex, timeout) catch |err| switch (err) {
            error.Timeout => timed_out = true,
            error.Canceled => {},
        };
        // Unlock `g.prop_mutex` BEFORE `leaveGcPark()` so a STW collector
        // tracing `prop_waiters` under `prop_mutex` cannot AB-BA deadlock (#256).
        g.unlockPropWaiters();
        blocking.end();
        self.leaveGcPark();
        stack_scan.endPark();
        g.lockPropWaiters();
        if (timed_out) return error.Timeout;
    }
}

/// Property-mode `Atomics.wait(obj, key, expected, timeout)` entry point from
/// JS: roots all arguments first and coerces `timeout` AFTER `ToPropertyKey(key)` (#278).
pub fn propWaitFromArgs(self: *Interpreter, args: []const Value) value.HostError!Value {
    return propWaitImpl(self, args, null, true);
}

pub fn propWait(self: *Interpreter, args: []const Value, timeout_ns: ?u64) value.HostError!Value {
    return propWaitImpl(self, args, timeout_ns, false);
}

fn propWaitImpl(self: *Interpreter, args: []const Value, explicit_timeout_ns: ?u64, coerce_timeout: bool) value.HostError!Value {
    const raw_expected = argAt(args, 2);
    const raw_timeout = if (coerce_timeout and args.len > 3) args[3] else Value.undef();
    const roots = try self.pushTempRootSlice(&.{ args[0], raw_expected, Value.undef(), raw_timeout });
    defer self.restoreTempRoots(roots);
    const g = self.gil.?;
    const prop_alloc = g.prop_alloc;
    const key_value = try propertyKeyRootValue(self, argAt(args, 1));
    self.setTempRoot(roots + 2, key_value);
    const timeout_ns: ?u64 = if (coerce_timeout)
        try coercePropWaitTimeout(self, self.tempRoot(roots + 3, raw_timeout))
    else
        explicit_timeout_ns;
    const key_tmp = try self.keyOf(self.tempRoot(roots + 2, key_value));
    const o = self.tempRoot(roots, args[0]).asObj();
    const expected = self.tempRoot(roots + 1, raw_expected);
    const cur_res = blk: {
        const indexed_locked = lockIndexedAtomicsProperty(o, key_tmp);
        defer if (indexed_locked) o.unlockIndexedProperty();
        break :blk ownDataReadLocked(o, key_tmp);
    };
    const cur = switch (cur_res) {
        .val => |v| v,
        .err => return self.throwError("TypeError", "Atomics.wait: object has no own data property"),
    };
    if (!sameValueZero(cur, expected)) return Value.str("not-equal");
    if (timeout_ns != null and timeout_ns.? == 0) return Value.str("timed-out");
    if (!self.main_can_block)
        return self.throwError("TypeError", "Atomics.wait cannot be called from the current thread.");
    const key = prop_alloc.dupe(u8, key_tmp) catch return error.OutOfMemory;
    const ticket = prop_alloc.create(PropTicket) catch {
        prop_alloc.free(key);
        return error.OutOfMemory;
    };
    // Reload `live_o` and `live_expected` AFTER `prop_alloc.create(PropTicket)`
    // because budgeted allocation can trigger moving GC (#298).
    const live_o = self.tempRoot(roots, args[0]).asObj();
    const live_expected = self.tempRoot(roots + 1, raw_expected);
    ticket.* = .{ .obj = live_o, .key = key };
    defer {
        prop_alloc.destroy(ticket);
        prop_alloc.free(key);
    }
    g.lockPropWaiters();
    var prop_locked = true;
    var linked = false;
    defer {
        if (linked) removePropTicketLocked(g, ticket);
        if (prop_locked) g.unlockPropWaiters();
    }
    const cur_locked_res = blk: {
        const indexed_locked = lockIndexedAtomicsProperty(live_o, key);
        defer if (indexed_locked) live_o.unlockIndexedProperty();
        break :blk ownDataReadLocked(live_o, key);
    };
    const cur_locked = switch (cur_locked_res) {
        .val => |v| v,
        .err => {
            g.unlockPropWaiters();
            prop_locked = false;
            return self.throwError("TypeError", "Atomics.wait: object has no own data property");
        },
    };
    if (!sameValueZero(cur_locked, live_expected)) return Value.str("not-equal");
    appendPropTicketLocked(g, ticket) catch return error.OutOfMemory;
    gc_mod.barrierCell(ticket.obj);
    linked = true;
    bumpContention("property_waits");
    const deadline_ns: ?i96 = if (timeout_ns) |ns|
        std.Io.Timestamp.now(agent.engineIo(), .awake).nanoseconds + ns
    else
        null;
    while (!ticket.woken) {
        g.unlockPropWaiters();
        prop_locked = false;
        // Property waiters pump between short parks; service the safepoint hook
        // while the waiter table is unlocked so a concurrent collector can get
        // this interpreter's roots without racing the waiter table.
        self.serviceMutatorStopSafepoint();
        self.serviceGcSafepoint();
        pumpTasks(self);
        const stopped = self.isTerminationRequested();
        g.lockPropWaiters();
        prop_locked = true;
        if (stopped) {
            if (linked) {
                removePropTicketLocked(g, ticket);
                linked = false;
            }
            g.unlockPropWaiters();
            prop_locked = false;
            return self.throwError("Error", "worker terminated");
        }
        if (ticket.woken) break;
        var tick_ns: u64 = 5 * std.time.ns_per_ms;
        if (deadline_ns) |d| {
            const now = std.Io.Timestamp.now(agent.engineIo(), .awake).nanoseconds;
            if (d <= now) return Value.str("timed-out");
            tick_ns = @min(tick_ns, @as(u64, @intCast(d - now)));
        }
        bumpContention("property_wait_parks");
        const wait_start = startContentionWaitTimer();
        waitPropTicketTimeout(self, g, ticket, .{ .duration = .{
            .raw = .fromNanoseconds(tick_ns),
            .clock = .awake,
        } }) catch {};
        finishContentionWaitTimer("property_wait_ns", wait_start);
    }
    return Value.str("ok");
}

pub fn propNotify(self: *Interpreter, args: []const Value) value.HostError!Value {
    const roots = try self.pushTempRootSlice(&.{ args[0], Value.undef() });
    defer self.restoreTempRoots(roots);
    const key_value = try propertyKeyRootValue(self, argAt(args, 1));
    self.setTempRoot(roots + 1, key_value);
    var count: usize = std.math.maxInt(usize);
    if (args.len > 2 and !args[2].isUndefined()) {
        const n = try self.toNumberV(args[2]);
        if (std.math.isNan(n) or n <= 0) count = 0 else if (n != std.math.inf(f64) and n < 1e18) count = @intFromFloat(@trunc(n));
    }
    const key = try self.keyOf(self.tempRoot(roots + 1, key_value));
    const o = self.tempRoot(roots, args[0]).asObj();
    const g = self.gil.?;
    var settle = PropAsyncRootFrame{ .parent = self.current_prop_async_roots };
    self.current_prop_async_roots = &settle;
    defer self.current_prop_async_roots = settle.parent;
    const io = agent.engineIo();
    const now = std.Io.Timestamp.now(io, .awake).nanoseconds;
    g.lockPropWaiters();
    const n = notifyPropMergedLocked(g, o, key, count, now, io, &settle);
    g.unlockPropWaiters();
    const settled = settle.len != 0;
    drainPropAsyncBatch(self, &settle, Value.str("ok"));
    if (settled) g.publishPropertyWaitStateChange();
    return Value.num(@floatFromInt(n));
}

/// `Thread.prototype.asyncJoin()` — a promise for the thread's completion.
/// Settles immediately when already done; otherwise the finishing thread
/// settles it (reactions run there — the settling-thread rule; an `await`
/// on any other thread observes the shared state via the GIL-yield loop).
fn threadAsyncJoinFn(ctx_ptr: *anyopaque, this: Value, args: []const Value) value.HostError!Value {
    _ = args;
    const self: *Interpreter = @ptrCast(@alignCast(ctx_ptr));
    const rec = recordOf(self, this) orelse return self.throwError("TypeError", "Thread.prototype.asyncJoin called on incompatible receiver");
    const current_queue = self.microtasks orelse
        return self.throwError("Error", "Thread.prototype.asyncJoin requires a microtask queue");
    const p_obj = try promise.newPromise(self);
    const root = try self.pushTempRoot(Value.obj(p_obj));
    defer self.restoreTempRoots(root);
    const io = agent.engineIo();
    rec.join_mutex.lockUncancelable(io);
    if (rec.done) {
        const threw = rec.threw;
        rec.join_mutex.unlock(io);
        // An already-completed Thread resolves on the caller, preserving its
        // current queue/affinity. This token is consumed before returning.
        var settlement = try promise.PreparedSettlement.prepare(self, current_queue);
        defer settlement.cancel(self);
        const pp = promise.promiseOf(self.tempRoot(root, Value.obj(p_obj))).?;
        if (threw) {
            settlement.reject(self, pp, threadResult(rec));
        } else {
            settlement.resolve(self, pp, threadResult(rec)) catch |err| {
                const reason = joinSettlementFailure(rec.ctx, self, err);
                settlement.reject(self, promise.promiseOf(self.tempRoot(root, Value.obj(p_obj))).?, reason);
            };
        }
    } else {
        // The pending capability instead outlives its caller: reserve its final
        // realm/host destination while the same lock excludes completion.
        appendPreparedJoinLocked(rec, self, self.tempRoot(root, Value.obj(p_obj)).asObj(), &rec.ctx.microtasks) catch |err| {
            rec.join_mutex.unlock(io);
            return err;
        };
        rec.join_mutex.unlock(io);
    }
    return self.tempRoot(root, Value.obj(p_obj));
}

fn isBuiltinPrototype(self: *Interpreter, o: *value.Object) bool {
    // Check immutable realm intrinsic snapshot first so deleting or overwriting
    // global bindings cannot bypass `Thread.restrict` (#296).
    if (self.isRealmIntrinsicObject(o)) return true;
    const builtin_ctors = [_][]const u8{
        "Object",       "Function",   "Array",         "String",         "Number",
        "Boolean",      "Symbol",     "BigInt",        "Date",           "RegExp",
        "Error",        "TypeError",  "RangeError",    "ReferenceError", "SyntaxError",
        "URIError",     "EvalError",  "AggregateError", "SuppressedError", "ConcurrentAccessError",
        "DOMException", "Map",        "Set",           "WeakMap",        "WeakSet",
        "Promise",      "ArrayBuffer", "SharedArrayBuffer", "DataView",  "WeakRef",
        "FinalizationRegistry", "ShadowRealm", "Iterator",
        "Int8Array",    "Uint8Array", "Uint8ClampedArray", "Int16Array", "Uint16Array",
        "Int32Array",   "Uint32Array", "Float16Array", "Float32Array",   "Float64Array",
        "BigInt64Array", "BigUint64Array", "Thread",   "Lock",           "Condition",
        "ThreadLocal",  "Headers",    "Request",       "Response",       "FormData",
        "Blob",         "File",       "EventTarget",   "Event",          "CustomEvent",
        "AbortSignal",  "AbortController", "ReadableStream", "URL",      "URLSearchParams",
        "TextEncoder",  "TextDecoder", "Crypto",
    };
    for (builtin_ctors) |name| {
        const ctor_v = self.env.get(name) orelse continue;
        if (!ctor_v.isObject()) continue;
        const ctor_o = ctor_v.asObj();
        if (ctor_o == o) return true;
        if (ctor_o.getOwn("prototype")) |proto_v| {
            if (proto_v.isObject() and proto_v.asObj() == o) return true;
        }
    }
    const builtin_namespaces = [_][]const u8{
        "Math",    "JSON",   "Intl",    "WebAssembly", "Atomics",
        "Reflect", "console", "process", "crypto",     "Temporal",
        "performance",
    };
    for (builtin_namespaces) |name| {
        const ns_v = self.env.get(name) orelse continue;
        if (ns_v.isObject() and ns_v.asObj() == o) return true;
    }
    // Also exclude %TypedArray% and %TypedArray%.prototype without walking
    // arbitrary builtin prototype chains (which user code may re-parent via
    // Object.setPrototypeOf(Number.prototype, plainObj)).
    if (self.env.get("Int8Array")) |ta_v| {
        if (ta_v.isObject()) {
            const ta_ctor_o = ta_v.asObj();
            if (ta_ctor_o.protoAtomic()) |super_ctor| {
                if (super_ctor == o) return true;
                if (super_ctor.getOwn("prototype")) |ta_proto_v| {
                    if (ta_proto_v.isObject() and ta_proto_v.asObj() == o) return true;
                }
            }
            if (ta_ctor_o.getOwn("prototype")) |i8_proto_v| {
                if (i8_proto_v.isObject()) {
                    if (i8_proto_v.asObj().protoAtomic()) |ta_proto_o| {
                        if (ta_proto_o == o) return true;
                    }
                }
            }
        }
    }
    return false;
}

/// `Thread.restrict(obj)` — pin `obj` to the calling thread; any enforced
/// access from another thread throws ConcurrentAccessError. The restrictable
/// set is an allowlist: plain objects and plain arrays (everything exotic —
/// callables, proxies, the global, views/buffers, collections, dates,
/// regexps, errors, coordination/host objects, builtin prototypes — is refused).
fn threadRestrictFn(ctx_ptr: *anyopaque, this: Value, args: []const Value) value.HostError!Value {
    _ = this;
    const self: *Interpreter = @ptrCast(@alignCast(ctx_ptr));
    const v = if (args.len > 0) args[0] else Value.undef();
    if (!v.isObject()) return self.throwError("TypeError", "cannot restrict this object");
    const o = v.asObj();
    const is_global = if (self.global_object) |gobj| o == gobj else false;
    const is_wasm = o.wasmModule() != null or o.wasmInstance() != null or
        o.wasmMemorySnapshot() != null or o.wasmTable() != null or
        o.wasmGlobal() != null or o.wasmTag() != null or
        o.wasmException() != null or o.wasmFunction() != null or
        o.wasmGcReference() != null;
    const has_exotic_behavior = o.behavior.is_date or o.behavior.is_regex or o.behavior.is_error or
        o.behavior.is_htmldda or o.behavior.is_weak_ref or o.behavior.is_finalization_registry or
        o.behavior.is_shadow_realm or o.behavior.is_getter_setter or o.behavior.is_custom_getter_setter or
        o.behavior.is_abort_signal or o.behavior.is_form_data or o.behavior.is_blob or o.behavior.is_file;
    const has_hidden_host_brand = o.private_data_tag == .fetch_headers or
        o.getOwn("\x00etBrand") != null or o.getOwn("\x00Et") != null or
        o.getOwn("\x00ACsig") != null or o.getOwn("\x00Rstatus") != null or
        o.getOwn("\x00Rbody") != null or o.getOwn("\x00Qurl") != null or
        o.getOwn("\x00Qbody") != null or o.getOwn("\x00rsState") != null or
        o.getOwn("\x00rrClosed") != null or o.getOwn("\x00rcStream") != null or
        o.getOwn("\x00Uhh") != null or o.getOwn("\x00usp") != null or
        o.getOwn("\x00tebrand") != null or o.getOwn("\x00tdenc") != null or
        o.getOwn("\x00#processBrand\x00runtime") != null or o.getOwn("\x00cryptoBrand") != null;
    const plain = o.jsFunction() == null and o.native == null and o.hostCallback() == null and o.boundFunction() == null and
        o.generator() == null and o.proxyTarget() == null and !o.proxy_revoked and
        !is_global and !is_wasm and !has_exotic_behavior and !has_hidden_host_brand and o.private_data_tag == .none and
        o.typedArray() == null and o.dataView() == null and o.arrayBuffer() == null and
        !o.is_map and !o.is_set and !o.is_weak and
        o.promiseData() == null and !o.is_symbol and !o.is_bigint and o.moduleNs() == null and
        o.weakRefTarget() == null and !o.is_arguments and
        o.boxedPrimitive() == null and o.errorCtor() == null and !isBuiltinPrototype(self, o);
    if (!plain) return self.throwError("TypeError", "cannot restrict this object");
    const tid: u64 = @intCast(std.Thread.getCurrentId());
    // Claim via CAS 0→tid so two concurrent restricts can't both win.
    if (try o.claimRestriction(self.arena, tid)) |owner| {
        if (owner != tid)
            return self.throwError("ConcurrentAccessError", "Thread.restrict called from a non-owning thread");
        return v; // owner double-restrict is a no-op returning o
    }
    return v;
}

// ---- Lock.asyncHold / Condition.asyncWait ----------------------------------
// I12: neither settles synchronously — the GRANT can happen at registration
// (lock.locked reads true), but the fn / settlement runs on a run-loop turn.
// On this engine that means: take or queue the lock now, then push the
// completion through a real microtask (a reaction on an internally-resolved
// promise), so `.then` ordering and `await` behave like the corpus demands.
// Settlement runs on the granting thread (the registrant when uncontended,
// the releaser when contended) — the settling-thread rule.

const ReleaseState = struct {
    brand: SyncBrand = sync_brand_release_state,
    lock: *LockRecord,
    used: bool = false,
};

const HoldJob = struct {
    lock: *LockRecord,
    outer: *value.Object,
    /// User fn (with-fn arity), or null = resolve with a release() function.
    cb: ?Value,
    /// No-fn asyncHold grants need a once-only native release() state. The job is
    /// already one-per-grant and arena-lived, so embedding avoids a second small
    /// allocation in the release-function hot path.
    release_state: ReleaseState,
    /// True only for Condition.asyncWait reacquire grants; this keeps the local
    /// profile's async/done columns honest without exposing a public API knob.
    condition_async_reacquire: bool = false,
};

test "jsthread lock pending async jobs are cursor FIFO" {
    var rec = LockRecord{ .gil = undefined };
    const a = std.testing.allocator;
    defer rec.pending_front.deinit(a);
    defer rec.pending.deinit(a);

    var one = HoldJob{ .lock = &rec, .outer = undefined, .cb = null, .release_state = .{ .lock = &rec } };
    var two = HoldJob{ .lock = &rec, .outer = undefined, .cb = null, .release_state = .{ .lock = &rec } };
    var three = HoldJob{ .lock = &rec, .outer = undefined, .cb = null, .release_state = .{ .lock = &rec } };
    var front = HoldJob{ .lock = &rec, .outer = undefined, .cb = null, .release_state = .{ .lock = &rec } };
    var fallback_front = HoldJob{ .lock = &rec, .outer = undefined, .cb = null, .release_state = .{ .lock = &rec } };
    var fallback_front2 = HoldJob{ .lock = &rec, .outer = undefined, .cb = null, .release_state = .{ .lock = &rec } };

    try rec.appendPending(a, &one);
    try rec.appendPending(a, &two);
    try rec.appendPending(a, &three);

    try std.testing.expect(rec.hasPending());
    try std.testing.expectEqual(@as(usize, 0), rec.pending_head);
    try std.testing.expectEqual(@as(usize, 3), rec.pending.items.len);

    try std.testing.expectEqual(@intFromPtr(&one), @intFromPtr(rec.popPending().?));
    try std.testing.expectEqual(@as(usize, 1), rec.pending_head);
    try std.testing.expectEqual(@as(usize, 3), rec.pending.items.len);

    try rec.pushFrontPending(a, &front);
    try std.testing.expectEqual(@as(usize, 0), rec.pending_head);
    try std.testing.expectEqual(@intFromPtr(&front), @intFromPtr(rec.popPending().?));
    try std.testing.expectEqual(@intFromPtr(&two), @intFromPtr(rec.popPending().?));
    try std.testing.expectEqual(@intFromPtr(&three), @intFromPtr(rec.popPending().?));
    try std.testing.expect(!rec.hasPending());
    try std.testing.expectEqual(@as(usize, 0), rec.pending_head);
    try std.testing.expectEqual(@as(usize, 0), rec.pending.items.len);
    try std.testing.expectEqual(@as(?*HoldJob, null), rec.popPending());

    try rec.appendPending(a, &one);
    try rec.appendPending(a, &two);
    try rec.appendPending(a, &three);
    try rec.pushFrontPending(a, &fallback_front);
    try rec.pushFrontPending(a, &fallback_front2);
    try std.testing.expectEqual(@as(usize, 0), rec.pending_head);
    try std.testing.expectEqual(@as(usize, 3), rec.pending.items.len);
    try std.testing.expectEqual(@as(usize, 2), rec.pending_front.items.len);
    try std.testing.expectEqual(@intFromPtr(&fallback_front2), @intFromPtr(rec.popPending().?));
    try std.testing.expectEqual(@intFromPtr(&fallback_front), @intFromPtr(rec.popPending().?));
    try std.testing.expectEqual(@intFromPtr(&one), @intFromPtr(rec.popPending().?));
    try std.testing.expectEqual(@intFromPtr(&two), @intFromPtr(rec.popPending().?));
    try std.testing.expectEqual(@intFromPtr(&three), @intFromPtr(rec.popPending().?));
    try std.testing.expectEqual(@as(?*HoldJob, null), rec.popPending());
}

test "jsthread lock pending queues reserve capacity chunks" {
    const a = std.testing.allocator;
    var rec = LockRecord{ .gil = undefined };
    defer rec.pending_front.deinit(a);
    defer rec.pending.deinit(a);

    var first = HoldJob{ .lock = &rec, .outer = undefined, .cb = null, .release_state = .{ .lock = &rec } };
    try rec.appendPending(a, &first);
    try std.testing.expect(rec.pending.capacity >= lock_pending_reserve_granularity);

    const first_capacity = rec.pending.capacity;
    var jobs = try a.alloc(HoldJob, first_capacity + 1);
    defer a.free(jobs);
    for (jobs) |*job| job.* = .{ .lock = &rec, .outer = undefined, .cb = null, .release_state = .{ .lock = &rec } };

    var appended: usize = 0;
    while (rec.pending.items.len < first_capacity) : (appended += 1) {
        try rec.appendPending(a, &jobs[appended]);
    }
    try std.testing.expectEqual(first_capacity, rec.pending.capacity);

    try rec.appendPending(a, &jobs[appended]);
    try std.testing.expect(rec.pending.capacity > first_capacity);

    while (rec.popPending()) |_| {}
    try std.testing.expectEqual(@as(usize, 0), rec.pending_head);
    try std.testing.expectEqual(@as(usize, 0), rec.pending.items.len);
}

test "jsthread lock retry-front queue reserves capacity chunks" {
    const a = std.testing.allocator;
    var rec = LockRecord{ .gil = undefined };
    defer rec.pending_front.deinit(a);
    defer rec.pending.deinit(a);

    var first = HoldJob{ .lock = &rec, .outer = undefined, .cb = null, .release_state = .{ .lock = &rec } };
    try rec.pushFrontPending(a, &first);
    try std.testing.expect(rec.pending_front.capacity >= lock_pending_reserve_granularity);

    const first_capacity = rec.pending_front.capacity;
    var jobs = try a.alloc(HoldJob, first_capacity + 1);
    defer a.free(jobs);
    for (jobs) |*job| job.* = .{ .lock = &rec, .outer = undefined, .cb = null, .release_state = .{ .lock = &rec } };

    var appended: usize = 0;
    while (rec.pending_front.items.len < first_capacity) : (appended += 1) {
        try rec.pushFrontPending(a, &jobs[appended]);
    }
    try std.testing.expectEqual(first_capacity, rec.pending_front.capacity);

    try rec.pushFrontPending(a, &jobs[appended]);
    try std.testing.expect(rec.pending_front.capacity > first_capacity);

    while (rec.popPending()) |_| {}
    try std.testing.expectEqual(@as(usize, 0), rec.pending_front.items.len);
    try std.testing.expectEqual(@as(usize, 0), rec.pending_head);
}

test "jsthread lock pending queue growth is trace-sensitive" {
    var rec = LockRecord{ .gil = undefined };
    var probe = TraceSensitiveAllocProbe{ .inner = std.testing.allocator };
    const a = probe.allocator();
    defer rec.pending_front.deinit(a);
    defer rec.pending.deinit(a);

    var pending_job = HoldJob{ .lock = &rec, .outer = undefined, .cb = null, .release_state = .{ .lock = &rec } };
    try std.testing.expect(!gc_runtime.inTraceSensitiveLock());
    try rec.appendPending(a, &pending_job);
    try std.testing.expect(probe.saw_trace_sensitive_alloc);
    try std.testing.expect(!gc_runtime.inTraceSensitiveLock());

    probe.saw_trace_sensitive_alloc = false;
    var front_job = HoldJob{ .lock = &rec, .outer = undefined, .cb = null, .release_state = .{ .lock = &rec } };
    try rec.pushFrontPending(a, &front_job);
    try std.testing.expect(probe.saw_trace_sensitive_alloc);
    try std.testing.expect(!gc_runtime.inTraceSensitiveLock());
}

test "jsthread traces queued async hold task roots" {
    const Visitor = struct {
        outer: *value.Object,
        cb: *value.Object,
        saw_outer: bool = false,
        saw_cb: bool = false,

        pub fn mark(self: *@This(), cell: ?*anyopaque) void {
            const ptr = cell orelse return;
            if (ptr == @as(*anyopaque, @ptrCast(self.outer))) self.saw_outer = true;
            if (ptr == @as(*anyopaque, @ptrCast(self.cb))) self.saw_cb = true;
        }
    };

    var g = gil_mod.Gil{};
    defer g.tasks.deinit(std.testing.allocator);
    var rec = LockRecord{ .gil = &g };
    defer rec.pending_front.deinit(std.testing.allocator);
    defer rec.pending.deinit(std.testing.allocator);
    var outer = value.Object{};
    var cb = value.Object{};
    var job = HoldJob{ .lock = &rec, .outer = &outer, .cb = Value.obj(&cb), .release_state = .{ .lock = &rec } };

    try g.enqueueTask(std.testing.allocator, @ptrCast(&job));
    var visitor = Visitor{ .outer = &outer, .cb = &cb };
    traceGilTaskRoots(&g, &visitor);
    try std.testing.expect(visitor.saw_outer);
    try std.testing.expect(visitor.saw_cb);

    var front_job = HoldJob{ .lock = &rec, .outer = &outer, .cb = Value.obj(&cb), .release_state = .{ .lock = &rec } };
    try rec.pushFrontPending(std.testing.allocator, &front_job);
    visitor.saw_outer = false;
    visitor.saw_cb = false;
    traceLockRecordRoots(&rec, &visitor);
    try std.testing.expect(visitor.saw_outer);
    try std.testing.expect(visitor.saw_cb);
}

/// `holder` value for an asyncHold grant: the hold belongs to the JOB, not
/// to any thread — a same-thread sync `hold` must read as CONTENDED (block
/// or gate), never as recursive.
const async_holder: u64 = std.math.maxInt(u64);

/// Centralized release: hand the lock to the next queued asyncHold job
/// (granted on this, the releasing thread), else open it and wake a parked
/// hold.
fn lockRelease(self: *Interpreter, rec: *LockRecord) void {
    var job_to_enqueue: ?*HoldJob = null;
    rec.mutex.lockUncancelable(agent.engineIo());
    job_to_enqueue = lockReleaseLocked(rec);
    rec.mutex.unlock(agent.engineIo());
    if (job_to_enqueue) |job| enqueueHoldJobOrRollback(self, job);
}

fn lockReleaseIfHeldByCurrent(self: *Interpreter, rec: *LockRecord) void {
    var job_to_enqueue: ?*HoldJob = null;
    rec.mutex.lockUncancelable(agent.engineIo());
    if (rec.locked and rec.holder == currentTid()) job_to_enqueue = lockReleaseLocked(rec);
    rec.mutex.unlock(agent.engineIo());
    if (job_to_enqueue) |job| enqueueHoldJobOrRollback(self, job);
}

fn lockReleaseLocked(rec: *LockRecord) ?*HoldJob {
    rec.acquisition_id = 0;
    if (rec.sync_waiting > 0) {
        rec.locked = false;
        rec.holder = 0;
        rec.sync_generation +%= 1;
        rec.cond.signal(agent.engineIo());
        return null;
    }
    if (rec.grant_pending) {
        rec.locked = true;
        rec.holder = async_holder;
        return null;
    }
    if (rec.hasPending()) {
        const job = rec.popPending().?;
        rec.locked = false;
        rec.holder = 0;
        rec.grant_pending = false;
        return job;
    }
    rec.locked = false;
    rec.holder = 0;
    rec.cond.signal(agent.engineIo());
    return null;
}

/// Queue `job` on the realm's run-loop TASK queue (gil.tasks). Tasks are
/// pumped at the drain tail and at every park — a grant delivery must make
/// progress even while its granting thread is blocked (the corpus's
/// waitUntil/sleepMs rendezvous depend on it).
fn enqueueHoldJob(self: *Interpreter, job: *HoldJob) value.HostError!void {
    const g = self.gil orelse return;
    try g.enqueueTask(self.arena, @ptrCast(job));
}

/// Queue a released/reacquired `HoldJob`, rolling back lock state and
/// restoring `job` to the head of `job.lock.pending_front` on OOM so the lock
/// is never permanently deadlocked and pending promises are not dropped.
fn enqueueHoldJobOrRollback(self: *Interpreter, job: *HoldJob) void {
    // Keep `job` GC-rooted across the unlocked window between `lockReleaseLocked`
    // and `g.enqueueTask` (or rollback onto `pending_front`) (#265).
    const single = [1]*anyopaque{@ptrCast(job)};
    var roots = interp.HoldJobRootFrame{
        .jobs = &single,
        .parent = self.current_hold_job_roots,
    };
    self.current_hold_job_roots = &roots;
    defer self.current_hold_job_roots = roots.parent;

    enqueueHoldJob(self, job) catch {
        const io = agent.engineIo();
        const lock = job.lock;
        lock.mutex.lockUncancelable(io);
        if (lock.holder == async_holder and lock.grant_pending) {
            lock.locked = false;
            lock.holder = 0;
            lock.grant_pending = false;
        }
        lock.pushFrontPending(lock.backing_allocator orelse self.arena, job) catch {};
        lock.cond.signal(io);
        lock.mutex.unlock(io);
    };
}

fn enqueueHoldJobs(self: *Interpreter, jobs: []const *HoldJob) value.HostError!void {
    const g = self.gil orelse return;
    var erased: [256]*anyopaque = undefined;
    var i: usize = 0;
    while (i < jobs.len) {
        const n = @min(erased.len, jobs.len - i);
        for (jobs[i..][0..n], 0..) |job, j| erased[j] = @ptrCast(job);
        try g.enqueueTaskBurst(self.arena, erased[0..n]);
        i += n;
    }
}

fn enqueueHoldJobsOrRollback(self: *Interpreter, jobs: []const *HoldJob) void {
    var i: usize = 0;
    while (i < jobs.len) {
        var erased: [256]*anyopaque = undefined;
        const n = @min(erased.len, jobs.len - i);
        for (jobs[i..][0..n], 0..) |job, j| erased[j] = @ptrCast(job);
        var roots = interp.HoldJobRootFrame{
            .jobs = erased[0..n],
            .parent = self.current_hold_job_roots,
        };
        self.current_hold_job_roots = &roots;
        defer self.current_hold_job_roots = roots.parent;
        if (self.gil) |g| {
            g.enqueueTaskBurst(self.arena, erased[0..n]) catch {
                for (jobs[i..][0..n]) |job| enqueueHoldJobOrRollback(self, job);
            };
        }
        i += n;
    }
}

inline fn microtaskEnqueueGeneration(self: *Interpreter) u64 {
    return if (self.microtasks) |q| q.enqueueGeneration() else 0;
}

/// Pump the realm's run-loop tasks: run each pending grant delivery as its
/// own turn (draining the pumping thread's microtasks after each). Called
/// from the drain tail and from every parking point.
pub fn pumpTasks(self: *Interpreter) void {
    const g = self.gil orelse return;
    var burst: [256]*anyopaque = undefined;
    while (true) {
        if (g.tasks_queued.load(.acquire) == 0) {
            bumpContention("task_pump_empty");
            return;
        }
        // Copy a bounded FIFO burst under api_lock, but run every job OUTSIDE the
        // lock — runHoldJob executes JS and takes per-structure locks, so holding
        // api_lock across it would invert lock order. Batching keeps asyncHold
        // delivery from taking the shared API lock once per queued grant.
        const n = g.dequeueTaskBurst(&burst);
        if (n == 0) break;
        {
            const parent_roots = self.current_hold_job_roots;
            var roots = interp.HoldJobRootFrame{
                .jobs = burst[0..n],
                .parent = parent_roots,
            };
            self.current_hold_job_roots = &roots;
            // Finish the globally in-flight count before removing this frame's
            // ownership. A nested pump restores its parent in the same order.
            defer self.current_hold_job_roots = parent_roots;
            defer g.finishTaskBurst(n);
            for (burst[0..n]) |r| {
                bumpContention("task_pump_jobs");
                const job: *HoldJob = @ptrCast(@alignCast(r));
                if (job.condition_async_reacquire)
                    bumpContention("task_pump_condition_jobs")
                else
                    bumpContention("task_pump_async_hold_jobs");
                const microtask_gen = microtaskEnqueueGeneration(self);
                runHoldJob(self, job) catch |err| {
                    // Reject `job.outer` with the pre-allocated OOM completion
                    // value so `lock.asyncHold()` never hangs forever on OOM (#273).
                    if (err == error.OutOfMemory) {
                        if (promise.promiseOf(Value.obj(job.outer))) |outer_pp| {
                            const oom_val = if (self.gc_realm_context) |raw_ctx|
                                outOfMemoryCompletionValue(@ptrCast(@alignCast(raw_ctx)))
                            else
                                Value.staticStr("OutOfMemoryError");
                            promise.reject(self, outer_pp, oom_val) catch {};
                        }
                    }
                };
                if (microtaskEnqueueGeneration(self) != microtask_gen)
                    self.drainMicrotasks() catch {};
            }
        }
    }
}

/// Park until a peer-owned realm task completes or publishes follow-up work.
/// The active interpreter's roots are frozen for the collector across the
/// native condition wait, matching the join/lock park handshake without a
/// timeout-driven polling loop.
pub fn waitForTaskStateChange(self: *Interpreter) void {
    const g = self.gil orelse return;
    self.serviceMutatorStopSafepoint();
    self.serviceGcSafepoint();
    stack_scan.beginPark();
    self.gc_parked.store(true, .release);
    defer {
        self.leaveGcPark();
        stack_scan.endPark();
    }
    const released_gil = self.use_thread_gil;
    if (released_gil) g.release();
    defer if (released_gil) g.acquire();
    g.waitForTaskStateChange(self.ownedHoldJobCount());
}

/// Pump-then-park tick: serve pending run-loop tasks, poll the termination
/// request (D9: parked waiters cannot be woken by traps, so every park
/// quantum checks), then wait on `cond` briefly.
fn parkPump(self: *Interpreter, g: *gil_mod.Gil, cond: *std.Io.Condition) value.HostError!void {
    pumpTasks(self);
    if (self.isTerminationRequested())
        return self.throwError("Error", "worker terminated");
    g.waitTimeout(cond, .{ .duration = .{
        .raw = .fromMilliseconds(5),
        .clock = .awake,
    } }) catch {};
}

/// Like `parkPump`, but waits on a `ThreadRecord`'s completion mutex instead
/// of the context GIL. In shipped GIL mode the caller enters with the GIL held;
/// release it only for the actual park, and never wait for it again while still
/// holding `join_mutex` (that would invert against another thread entering
/// `asyncJoin` while it holds the GIL).
fn parkPumpThreadJoin(self: *Interpreter, rec: *ThreadRecord) value.HostError!void {
    const io = agent.engineIo();
    rec.join_mutex.unlock(io);
    pumpTasks(self);
    // A no-GIL join wait is an ordinary native park, not a cooperative-GC
    // publication. Service an open request while the record mutex is released:
    // the collector traces Thread records under this mutex, and the exact
    // generation handshake keeps the waiter frozen through sweep.
    self.serviceMutatorStopSafepoint();
    self.serviceGcSafepoint();
    const stopped = self.isTerminationRequested();
    if (stopped) {
        // Call `throwError` BEFORE re-acquiring `rec.join_mutex` so GC inside
        // Error allocation cannot self-deadlock on `rec.join_mutex` (#261),
        // then re-acquire to preserve the helper's "return locked" contract.
        const err = self.throwError("Error", "worker terminated");
        rec.join_mutex.lockUncancelable(io);
        return err;
    }
    rec.join_mutex.lockUncancelable(io);
    if (threadJoinReadyLocked(rec)) return;

    stack_scan.beginPark();
    self.gc_parked.store(true, .release);
    const released_gil = self.use_thread_gil;
    if (released_gil) rec.gil.release();
    recordThreadJoinPark();
    const wait_start = startLifecycleTimer();
    var blocking = runtime_threads.beginBlocking();
    io_compat.conditionWaitTimeout(&rec.done_cond, io, &rec.join_mutex, .{ .duration = .{
        .raw = .fromMilliseconds(5),
        .clock = .awake,
    } }) catch {};
    finishLifecycleTimer("thread_join_wait_ns", wait_start);
    // Always unlock `rec.join_mutex` BEFORE `leaveGcPark()` so a STW collector
    // tracing `ThreadRecord` under `join_mutex` cannot AB-BA deadlock (#256).
    rec.join_mutex.unlock(io);
    blocking.end();
    if (released_gil) rec.gil.acquire();
    self.leaveGcPark();
    stack_scan.endPark();
    rec.join_mutex.lockUncancelable(io);
}

test "jsthread join park termination leaves parked state and mutex balanced" {
    const ctx = try Context.createWith(std.testing.allocator, .{ .enable_threads = true });
    defer ctx.destroy();

    var machine = ctx.interpreter();
    var stop = std.atomic.Value(bool).init(true);
    machine.stop_flag = &stop;
    machine.gc_parked.store(false, .release);

    var rec = ThreadRecord{
        .id = 999,
        .gil = ctx.gil.?,
        .ctx = ctx,
    };
    const io = agent.engineIo();
    rec.join_mutex.lockUncancelable(io);
    try std.testing.expectError(error.Throw, parkPumpThreadJoin(&machine, &rec));

    // The helper contract is "return with join_mutex held", including error
    // unwinds. The caller can then perform its normal cleanup without racing a
    // finishing thread or double-unlocking.
    try std.testing.expect(!rec.join_mutex.tryLock());
    rec.join_mutex.unlock(io);
    try std.testing.expect(!machine.gc_parked.load(.acquire));
}

fn runHoldJob(self: *Interpreter, job: *HoldJob) value.HostError!void {
    var delivered = false;
    errdefer if (!delivered) {
        const io = agent.engineIo();
        var next_job: ?*HoldJob = null;
        job.lock.mutex.lockUncancelable(io);
        if (job.lock.locked and job.lock.grant_pending and job.lock.holder == async_holder) {
            job.lock.grant_pending = false;
            next_job = lockReleaseLocked(job.lock);
        }
        job.lock.mutex.unlock(io);
        if (next_job) |nj| enqueueHoldJobOrRollback(self, nj);
    };
    const roots = try self.pushTempRootSlice(&.{
        Value.obj(job.outer),
        job.cb orelse Value.undef(),
        Value.undef(),
    });
    defer self.restoreTempRoots(roots);
    var release_fn: ?*value.Object = null;
    if (job.cb == null) {
        job.release_state.used = false;
        job.release_state.lock = job.lock;
        const fn_proto: ?*value.Object = if (self.env.get("Function")) |fc|
            if (fc.isObject())
                if (fc.asObj().getOwn("prototype")) |fp|
                    if (fp.isObject()) fp.asObj() else null
                else
                    null
            else
                null
        else
            null;
        const rel = try gc_mod.allocObj(self.arena);
        rel.* = .{ .native = releaseFnNative, .private_data = &job.release_state, .private_data_tag = .jsthread_release_state, .proto = fn_proto };
        gc_mod.barrierValue(Value.obj(rel));
        self.setTempRoot(roots + 2, Value.obj(rel));
        release_fn = rel;
    }
    const tid = currentTid();
    job.lock.mutex.lockUncancelable(agent.engineIo());
    if (!job.lock.locked) {
        job.lock.locked = true;
        job.lock.holder = async_holder;
    } else if (!job.lock.grant_pending or job.lock.holder != async_holder) {
        job.lock.pushFrontPending(self.arena, job) catch |err| {
            job.lock.mutex.unlock(agent.engineIo());
            return err;
        };
        delivered = true;
        job.lock.mutex.unlock(agent.engineIo());
        return;
    }
    // The grant is now DELIVERED.
    job.lock.grant_pending = false;
    delivered = true;
    if (job.cb != null) {
        // A live with-fn grant is async-held by the thread running fn (D12):
        // cond.asyncWait may consume it, but sync cond.wait still requires a
        // genuine sync hold.
        job.lock.async_runner = tid;
        job.lock.mutex.unlock(agent.engineIo());
        const cb = self.tempRoot(roots + 1, job.cb.?);
        const out = self.callValueWithThis(cb, &.{}, Value.undef());
        if (out) |v| {
            self.setTempRoot(roots + 2, v);
        } else |err| if (err == error.Throw) {
            self.setTempRoot(roots + 2, self.exception);
        }
        // fn may itself have consumed the hold (same-thread asyncWait, I23);
        // only release when this grant still owns the lock.
        var job_to_enqueue: ?*HoldJob = null;
        job.lock.mutex.lockUncancelable(agent.engineIo());
        if (job.lock.locked and job.lock.async_runner == tid) {
            job.lock.async_runner = 0;
            job_to_enqueue = lockReleaseLocked(job.lock); // implicit release, throw or not
        }
        job.lock.mutex.unlock(agent.engineIo());
        if (job_to_enqueue) |next| enqueueHoldJobOrRollback(self, next);
        const outer_pp = promise.promiseOf(self.tempRoot(roots, Value.obj(job.outer))).?;
        if (out) |v| {
            try promise.resolve(self, outer_pp, self.tempRoot(roots + 2, v));
        } else |err| {
            if (err != error.Throw) return err;
            const reason = self.tempRoot(roots + 2, self.exception);
            self.exception = Value.undef();
            try promise.reject(self, outer_pp, reason);
        }
        return;
    }
    // no-fn arity: resolve with a once-only release() function.
    // Roll back `active_release` and hand off the lock on OOM so a failed
    // promise settlement never leaves the lock permanently deadlocked (#242).
    job.lock.active_release = &job.release_state;
    job.lock.mutex.unlock(agent.engineIo());
    const outer_pp = promise.promiseOf(self.tempRoot(roots, Value.obj(job.outer))).?;
    promise.resolve(self, outer_pp, self.tempRoot(roots + 2, Value.obj(release_fn.?))) catch |err| {
        var next_job: ?*HoldJob = null;
        job.lock.mutex.lockUncancelable(agent.engineIo());
        if (!job.release_state.used) {
            job.release_state.used = true;
            if (job.lock.active_release == &job.release_state) job.lock.active_release = null;
            next_job = lockReleaseLocked(job.lock);
        }
        job.lock.mutex.unlock(agent.engineIo());
        if (next_job) |nj| enqueueHoldJobOrRollback(self, nj);
        return err;
    };
    if (job.condition_async_reacquire) bumpContention("condition_async_settled");
}

fn releaseFnNative(ctx_ptr: *anyopaque, this: Value, args: []const Value) value.HostError!Value {
    _ = this;
    _ = args;
    const self: *Interpreter = @ptrCast(@alignCast(ctx_ptr));
    const native = self.active_native orelse return Value.undef();
    const st: *ReleaseState = @ptrCast(@alignCast(native.private_data.?));
    var already_used = false;
    var job_to_enqueue: ?*HoldJob = null;
    st.lock.mutex.lockUncancelable(agent.engineIo());
    if (st.used) {
        already_used = true;
    } else {
        st.used = true;
        if (st.lock.active_release == st) st.lock.active_release = null;
        job_to_enqueue = lockReleaseLocked(st.lock);
    }
    st.lock.mutex.unlock(agent.engineIo());
    if (already_used) return self.throwError("Error", "Lock release function called more than once");
    if (job_to_enqueue) |job| enqueueHoldJobOrRollback(self, job);
    return Value.undef();
}

/// `Lock.prototype.asyncHold(fn?)`.
fn lockAsyncHoldFn(ctx_ptr: *anyopaque, this: Value, args: []const Value) value.HostError!Value {
    const self: *Interpreter = @ptrCast(@alignCast(ctx_ptr));
    const rec = recOf(LockRecord, this) orelse return self.throwError("TypeError", "Lock.prototype.asyncHold called on incompatible receiver");
    const cb = if (args.len > 0) args[0] else Value.undef();
    if (!cb.isUndefined() and !cb.isCallable())
        return self.throwError("TypeError", "Lock.prototype.asyncHold requires a callable argument when one is provided");
    const roots = try self.pushTempRootSlice(&.{ this, cb, Value.undef() });
    defer self.restoreTempRoots(roots);
    const outer = try promise.newPromise(self);
    self.setTempRoot(roots + 2, Value.obj(outer));
    // Pre-reserve a task slot BEFORE committing `grant_pending` under `rec.mutex`.
    if (self.gil) |g| try g.reserveTasks(self.arena, 1);
    const job = try self.arena.create(HoldJob);
    const live_cb = self.tempRoot(roots + 1, cb);
    const live_outer = self.tempRoot(roots + 2, Value.obj(outer)).asObj();
    job.* = .{ .lock = rec, .outer = live_outer, .cb = if (live_cb.isUndefined()) null else live_cb, .release_state = .{ .lock = rec } };
    barrierHoldJob(job);
    var enqueue_now = false;
    rec.mutex.lockUncancelable(agent.engineIo());
    if (rec.locked and (rec.holder == currentTid() or rec.async_runner == currentTid())) {
        rec.mutex.unlock(agent.engineIo());
        return self.throwError("Error", "Lock is not recursive");
    }
    // Pre-reserve a retry slot in `pending_front` so `runHoldJob` can never
    // drop this job on OOM if it must defer (#242).
    LockRecord.reservePending(rec.backing_allocator orelse self.arena, &rec.pending_front, 1) catch |err| {
        rec.mutex.unlock(agent.engineIo());
        return err;
    };
    if (!rec.locked and rec.sync_waiting == 0) {
        rec.locked = true; // the grant happens at registration (5.5a)
        rec.holder = async_holder;
        rec.grant_pending = true;
        enqueue_now = true;
    } else {
        bumpContention("async_hold_queued");
        rec.appendPending(self.arena, job) catch |err| {
            rec.mutex.unlock(agent.engineIo());
            return err;
        };
    }
    rec.mutex.unlock(agent.engineIo());
    if (enqueue_now) {
        const single = [1]*anyopaque{@ptrCast(job)};
        var job_roots = interp.HoldJobRootFrame{
            .jobs = &single,
            .parent = self.current_hold_job_roots,
        };
        self.current_hold_job_roots = &job_roots;
        defer self.current_hold_job_roots = job_roots.parent;
        enqueueHoldJob(self, job) catch |err| {
            const io = agent.engineIo();
            var next_job: ?*HoldJob = null;
            rec.mutex.lockUncancelable(io);
            if (rec.holder == async_holder and rec.grant_pending) {
                rec.grant_pending = false;
                next_job = lockReleaseLocked(rec);
            }
            rec.mutex.unlock(io);
            if (next_job) |nj| enqueueHoldJobOrRollback(self, nj);
            return err;
        };
    }
    return self.tempRoot(roots + 2, Value.obj(live_outer));
}

const AsyncCondWaiter = struct {
    lock: *LockRecord,
    outer: *value.Object,
    /// Embedded reacquire HoldJob so `wakeAsyncCondWaiters` never allocates or
    /// drops a waiter on OOM (#243).
    job: HoldJob,
};

/// `Condition.prototype.asyncWait(lock)` — releases the lock, parks as an
/// async waiter; the promise resolves holding the lock again.
fn condAsyncWaitFn(ctx_ptr: *anyopaque, this: Value, args: []const Value) value.HostError!Value {
    const self: *Interpreter = @ptrCast(@alignCast(ctx_ptr));
    const rec = recOf(CondRecord, this) orelse return self.throwError("TypeError", "Condition.prototype.asyncWait called on incompatible receiver");
    const lock_v = if (args.len > 0) args[0] else Value.undef();
    const lock = recOf(LockRecord, lock_v) orelse
        return self.throwError("TypeError", "Condition.prototype.asyncWait requires a Lock argument");
    const roots = try self.pushTempRootSlice(&.{ this, lock_v, Value.undef() });
    defer self.restoreTempRoots(roots);
    // 4.3(b) hold-state rules: an UNDELIVERED grant is not held; a delivered
    // no-fn grant is consumable from anywhere (poisoning its release()); a
    // delivered with-fn grant or sync hold is held only for its own thread.
    lock.mutex.lockUncancelable(agent.engineIo());
    const held = lock.locked and !lock.grant_pending and
        (lock.active_release != null or lock.async_runner == currentTid() or lock.holder == currentTid());
    if (!held) {
        lock.mutex.unlock(agent.engineIo());
        return self.throwError("TypeError", "Condition.prototype.asyncWait requires the lock to be held");
    }
    lock.mutex.unlock(agent.engineIo());
    if (self.gil) |g| try g.reserveTasks(self.arena, 1);
    const outer = try promise.newPromise(self);
    self.setTempRoot(roots + 2, Value.obj(outer));
    const w = try self.arena.create(AsyncCondWaiter);
    const live_outer = self.tempRoot(roots + 2, Value.obj(outer)).asObj();
    w.* = .{
        .lock = lock,
        .outer = live_outer,
        .job = .{
            .lock = lock,
            .outer = live_outer,
            .cb = null,
            .release_state = .{ .lock = lock },
            .condition_async_reacquire = true,
        },
    };
    const cond_owner: ?*anyopaque = if (rec.owner) |o| @ptrCast(o) else null;
    gc_mod.barrierCellFrom(cond_owner, @ptrCast(live_outer));
    gc_mod.barrierCellFrom(cond_owner, if (lock.owner) |o| @ptrCast(o) else null);
    const io = agent.engineIo();
    rec.mutex.lockUncancelable(io);
    lock.mutex.lockUncancelable(io);
    var job_to_enqueue: ?*HoldJob = null;
    if (!lock.locked or lock.grant_pending) {
        lock.mutex.unlock(io);
        rec.mutex.unlock(io);
        return self.throwError("TypeError", "Condition.prototype.asyncWait requires the lock to be held");
    }
    const consume_release = lock.active_release;
    const consume_async_runner = consume_release == null and lock.async_runner == currentTid();
    if (consume_release == null and !consume_async_runner and lock.holder != currentTid()) {
        lock.mutex.unlock(io);
        rec.mutex.unlock(io);
        return self.throwError("TypeError", "Condition.prototype.asyncWait requires the lock to be held");
    }
    // Pre-reserve `lock.pending` and `lock.pending_front` BEFORE consuming
    // lock ownership so notify-side regrants and runHoldJob deferrals cannot
    // fail on OOM (#242, #243).
    const lock_alloc = lock.backing_allocator orelse self.arena;
    LockRecord.reservePending(lock_alloc, &lock.pending, 1) catch |err| {
        lock.mutex.unlock(io);
        rec.mutex.unlock(io);
        return err;
    };
    LockRecord.reservePending(lock_alloc, &lock.pending_front, 1) catch |err| {
        lock.mutex.unlock(io);
        rec.mutex.unlock(io);
        return err;
    };
    // Append waiter BEFORE consuming lock ownership so OOM never leaves the
    // lock permanently locked with no remaining owner able to release it.
    rec.appendWaiter(self.arena, .{ .asynchronous = w }) catch |err| {
        lock.mutex.unlock(io);
        rec.mutex.unlock(io);
        return err;
    };
    if (consume_release) |st| {
        st.used = true; // consume: the original release() now throws
        lock.active_release = null;
    } else if (consume_async_runner) {
        lock.async_runner = 0;
    }
    bumpContention("condition_async_waits");
    job_to_enqueue = lockReleaseLocked(lock);
    lock.mutex.unlock(io);
    rec.mutex.unlock(io);
    if (job_to_enqueue) |job| enqueueHoldJobOrRollback(self, job);
    return self.tempRoot(roots + 2, Value.obj(live_outer));
}

/// Prepare the waiter's embedded reacquire `HoldJob` with zero heap allocation
/// so an `AsyncCondWaiter` can never be silently dropped on OOM (#243).
fn prepareAsyncCondReacquireJob(w: *AsyncCondWaiter) *HoldJob {
    w.job = .{
        .lock = w.lock,
        .outer = w.outer,
        .cb = null,
        .release_state = .{ .lock = w.lock },
        .condition_async_reacquire = true,
    };
    barrierHoldJob(&w.job);
    return &w.job;
}

fn grantAsyncCondReacquireLocked(lock: *LockRecord, arena: std.mem.Allocator, job: *HoldJob) bool {
    if (!lock.locked and lock.sync_waiting == 0) {
        lock.locked = true;
        lock.holder = async_holder;
        lock.grant_pending = true;
        return true;
    }
    lock.appendPending(arena, job) catch return false;
    return false;
}

/// Install embedded reacquire jobs onto their `LockRecord`s and collect any
/// immediately granted jobs into `ready_stack`/`ready_heap` so the caller can
/// enqueue them onto `gil.tasks` AFTER releasing `CondRecord.mutex` (#243).
fn collectAsyncCondRegrants(
    self: *Interpreter,
    entries: []const CondEntry,
    ready_alloc: std.mem.Allocator,
    ready_stack: *[64]*HoldJob,
    ready_stack_len: *usize,
    ready_heap: *std.ArrayListUnmanaged(*HoldJob),
) void {
    const io = agent.engineIo();
    var i: usize = 0;
    while (i < entries.len) {
        const first = switch (entries[i]) {
            .sync => {
                i += 1;
                continue;
            },
            .asynchronous => |w| w,
        };
        const lock = first.lock;
        var batch: [256]*HoldJob = undefined;
        var batch_len: usize = 0;
        while (i < entries.len and batch_len < batch.len) {
            const w = switch (entries[i]) {
                .sync => break,
                .asynchronous => |w| w,
            };
            if (w.lock != lock) break;
            batch[batch_len] = prepareAsyncCondReacquireJob(w);
            batch_len += 1;
            i += 1;
        }
        if (batch_len == 0) continue;

        var ready: ?*HoldJob = null;
        lock.mutex.lockUncancelable(io);
        for (batch[0..batch_len]) |job| {
            if (grantAsyncCondReacquireLocked(lock, self.arena, job))
                ready = job;
        }
        lock.mutex.unlock(io);
        if (ready) |job| {
            if (ready_stack_len.* < ready_stack.len) {
                ready_stack[ready_stack_len.*] = job;
                ready_stack_len.* += 1;
            } else {
                ready_heap.append(ready_alloc, job) catch {
                    // Fallback: return job to `lock.pending_front` (pre-reserved)
                    // rather than dropping it.
                    lock.mutex.lockUncancelable(io);
                    var should_signal = false;
                    if (lock.holder == async_holder and lock.grant_pending) {
                        lock.grant_pending = false;
                        lock.locked = false;
                        lock.holder = 0;
                        lock.acquisition_id = 0;
                        should_signal = true;
                    }
                    lock.pushFrontPending(self.arena, job) catch {};
                    if (should_signal) lock.cond.signal(io);
                    lock.mutex.unlock(io);
                };
            }
        }
    }
}

fn wakeAsyncCondWaiters(self: *Interpreter, entries: []const CondEntry) void {
    var ready_stack: [64]*HoldJob = undefined;
    var ready_stack_len: usize = 0;
    const ready_alloc = self.gc_side_storage orelse self.arena;
    var ready_heap: std.ArrayListUnmanaged(*HoldJob) = .empty;
    defer ready_heap.deinit(ready_alloc);
    collectAsyncCondRegrants(self, entries, ready_alloc, &ready_stack, &ready_stack_len, &ready_heap);
    if (ready_stack_len > 0) enqueueHoldJobsOrRollback(self, ready_stack[0..ready_stack_len]);
    if (ready_heap.items.len > 0) enqueueHoldJobsOrRollback(self, ready_heap.items);
}

test "Thread capped admission counts completion under its publication mutex" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    var g = gil_mod.Gil{};
    var records: [256]ThreadRecord = undefined;
    var pointers: [records.len]*ThreadRecord = undefined;
    for (&records, &pointers, 0..) |*rec, *ptr, i| {
        rec.* = .{ .id = @intCast(i + 1), .gil = &g, .ctx = undefined };
        ptr.* = rec;
    }
    const Writer = struct {
        records: []ThreadRecord,
        start: std.atomic.Value(bool) = .init(false),
        finished: std.atomic.Value(bool) = .init(false),
        fn run(self: *@This()) void {
            while (!self.start.load(.acquire)) std.atomic.spinLoopHint();
            for (self.records) |*rec| {
                _ = publishThreadCompletion(rec, false, Value.num(895));
                std.Thread.yield() catch {};
            }
            self.finished.store(true, .release);
        }
    };
    var writer = Writer{ .records = &records };
    const thread = try std.Thread.spawn(.{}, Writer.run, .{&writer});
    var joined = false;
    defer {
        writer.start.store(true, .release);
        if (!joined) thread.join();
    }
    g.lockApi();
    const initial = liveThreadCountLocked(&pointers);
    g.unlockApi();
    try std.testing.expectEqual(@as(u32, records.len), initial);
    writer.start.store(true, .release);
    var previous = initial;
    var monotonic = true;
    while (true) {
        g.lockApi();
        const live = liveThreadCountLocked(&pointers);
        g.unlockApi();
        monotonic = monotonic and live <= previous;
        previous = live;
        if (writer.finished.load(.acquire)) break;
    }
    thread.join();
    joined = true;
    try std.testing.expect(monotonic);
    // Completed bodies leave the cap before native exit or join settlement.
    records[0].joins_settled = false;
    for (&records) |*rec| try std.testing.expect(!rec.exited);
    g.lockApi();
    const final = liveThreadCountLocked(&pointers);
    g.unlockApi();
    try std.testing.expectEqual(@as(u32, 0), final);
}

test "JavaScript Thread Atomics park publishes blocked runtime state" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const before = runtime_threads.snapshot().resource(.javascript_thread);
    var passed = std.atomic.Value(bool).init(false);
    var finished = std.atomic.Value(bool).init(false);
    var release = std.atomic.Value(bool).init(false);
    const Owner = struct {
        fn hold(raw: *anyopaque, _: Value, _: []const Value) value.HostError!Value {
            const machine: *Interpreter = @ptrCast(@alignCast(raw));
            const gate: *std.atomic.Value(bool) = @ptrCast(@alignCast(machine.active_native.?.private_data.?));
            while (!gate.load(.acquire))
                std.Io.sleep(agent.engineIo(), .fromMilliseconds(1), .awake) catch {};
            return Value.undef();
        }

        fn run(ok: *std.atomic.Value(bool), done: *std.atomic.Value(bool), release_gate: *std.atomic.Value(bool)) void {
            defer done.store(true, .release);
            const ctx = Context.createWithTestingOptions(std.testing.allocator, .{
                .enable_threads = true,
                .enable_gc = true,
                .parallel_gc = true,
            }) catch return;
            defer ctx.destroy();
            interp.setNative(ctx.arena(), ctx.root_shape, ctx.global_object, "__runtimeHold", 0, hold) catch return;
            ctx.global_object.getOwn("__runtimeHold").?.asObj().private_data = release_gate;
            const result = ctx.evaluate(
                \\const runtimeState = { ready: 0, lane: 0 };
                \\const runtimeWaiter = new Thread(function () {
                \\  Atomics.store(runtimeState, "ready", 1);
                \\  Atomics.notify(runtimeState, "ready", 1);
                \\  return Atomics.wait(runtimeState, "lane", 0);
                \\});
                \\while (Atomics.load(runtimeState, "ready") === 0)
                \\  Atomics.wait(runtimeState, "ready", 0, 100);
                \\__runtimeHold();
                \\Atomics.store(runtimeState, "lane", 1);
                \\Atomics.notify(runtimeState, "lane", 1);
                \\runtimeWaiter.join() === "ok";
            ) catch return;
            ok.store(result.isBoolean() and result.asBool(), .release);
        }
    };
    const owner = try std.Thread.spawn(.{}, Owner.run, .{ &passed, &finished, &release });
    var joined = false;
    defer if (!joined) {
        release.store(true, .release);
        owner.join();
    };
    const deadline = std.Io.Timestamp.now(agent.engineIo(), .awake).nanoseconds + 30 * std.time.ns_per_s;
    var parked: ?runtime_threads.ResourceSnapshot = null;
    while (!finished.load(.acquire) and std.Io.Timestamp.now(agent.engineIo(), .awake).nanoseconds < deadline) {
        const current = runtime_threads.snapshot().resource(.javascript_thread);
        if (current.blocked == before.blocked + 1) {
            parked = current;
            break;
        }
        std.Thread.yield() catch {};
    }
    const observed = parked orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(before.live + 1, observed.live);
    try std.testing.expectEqual(observed.live, observed.runnable + observed.blocked);
    release.store(true, .release);
    owner.join();
    joined = true;
    try std.testing.expect(passed.load(.acquire));
    const after = runtime_threads.snapshot().resource(.javascript_thread);
    try std.testing.expectEqual(before.live, after.live);
    try std.testing.expectEqual(before.blocked, after.blocked);
    try std.testing.expect(after.block_transitions > before.block_transitions);
    try std.testing.expectEqual(
        after.block_transitions - before.block_transitions,
        after.runnable_transitions - before.runnable_transitions,
    );
}

test "runtime scheduler one slot hands off across JavaScript Thread waits" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const previous = runtime_threads.setSchedulerLimits(.{ .max_runnable_threads = 1 });
    defer _ = runtime_threads.setSchedulerLimits(previous);
    for ([_]bool{ false, true }) |serialized| {
        const ctx = try Context.createWithTestingOptions(std.testing.allocator, .{
            .enable_threads = true,
            .enable_gc = true,
            .parallel_gc = true,
            .parallel_js = !serialized,
        });
        defer ctx.destroy();
        const result = try ctx.evaluate(
            \\const schedulerGate = { ready: 0, go: 0 };
            \\const schedulerWaiter = new Thread(function () {
            \\  Atomics.store(schedulerGate, "ready", 1);
            \\  Atomics.notify(schedulerGate, "ready", 1);
            \\  while (Atomics.load(schedulerGate, "go") === 0)
            \\    Atomics.wait(schedulerGate, "go", 0);
            \\  return 1;
            \\});
            \\const schedulerNotifier = new Thread(function () {
            \\  while (Atomics.load(schedulerGate, "ready") === 0)
            \\    Atomics.wait(schedulerGate, "ready", 0);
            \\  Atomics.store(schedulerGate, "go", 1);
            \\  Atomics.notify(schedulerGate, "go", 1);
            \\  return 2;
            \\});
            \\schedulerWaiter.join() + schedulerNotifier.join();
        );
        try std.testing.expectEqual(@as(f64, 3), result.asNum());
        const resources = runtime_threads.snapshot();
        try std.testing.expect(resources.scheduler.active_slots <= 1);
        try std.testing.expectEqual(resources.scheduler.active_slots, resources.runnableTotal());
    }
}

test "Context teardown exits while a JavaScript Thread start is scheduler-paused" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const previous = runtime_threads.setSchedulerLimits(.{});
    var restored = false;
    defer if (!restored) {
        _ = runtime_threads.setSchedulerLimits(previous);
    };

    const before = runtime_threads.snapshot();
    var context_ready = std.atomic.Value(bool).init(false);
    var start = std.atomic.Value(bool).init(false);
    var created = std.atomic.Value(bool).init(false);
    var destroy_start = std.atomic.Value(bool).init(false);
    var destroyed = std.atomic.Value(bool).init(false);
    var body_runs = std.atomic.Value(u64).init(0);
    const Owner = struct {
        fn run(
            ready_flag: *std.atomic.Value(bool),
            start_flag: *std.atomic.Value(bool),
            created_flag: *std.atomic.Value(bool),
            destroy_start_flag: *std.atomic.Value(bool),
            destroyed_flag: *std.atomic.Value(bool),
            body_run_count: *std.atomic.Value(u64),
        ) void {
            const ctx = Context.createWithTestingOptions(std.testing.allocator, .{
                .enable_threads = true,
                .enable_gc = true,
                .parallel_gc = true,
                .parallel_js = true,
                .enable_jit = false,
            }) catch return;
            ready_flag.store(true, .release);
            while (!start_flag.load(.acquire)) std.Thread.yield() catch {};
            const Callback = struct {
                fn run(raw: *anyopaque, _: Value, _: []const Value) value.HostError!Value {
                    const self: *Interpreter = @ptrCast(@alignCast(raw));
                    const count: *std.atomic.Value(u64) = @ptrCast(@alignCast(self.active_native.?.private_data.?));
                    _ = count.fetchAdd(1, .release);
                    return Value.undef();
                }
            };
            var callable = value.Object{ .native = Callback.run, .private_data = body_run_count };
            var machine = ctx.interpreter();
            machine.active_native = ctx.env.get("Thread").?.asObj();
            machine.new_target = Value.obj(machine.active_native.?);
            _ = threadCtorFn(&machine, Value.undef(), &.{Value.obj(&callable)}) catch {
                machine.deinit();
                ctx.destroy();
                return;
            };
            machine.deinit();
            created_flag.store(true, .release);
            while (!destroy_start_flag.load(.acquire)) std.Thread.yield() catch {};
            ctx.destroy();
            destroyed_flag.store(true, .release);
        }
    };
    const owner = try std.Thread.spawn(.{}, Owner.run, .{ &context_ready, &start, &created, &destroy_start, &destroyed, &body_runs });
    var joined = false;
    defer if (!joined) {
        destroy_start.store(true, .release);
        _ = runtime_threads.setSchedulerLimits(previous);
        restored = true;
        owner.join();
    };

    const io = agent.engineIo();
    const context_deadline = std.Io.Timestamp.now(io, .awake).nanoseconds + 10 * std.time.ns_per_s;
    while (!context_ready.load(.acquire) and std.Io.Timestamp.now(io, .awake).nanoseconds < context_deadline)
        std.Thread.yield() catch {};
    try std.testing.expect(context_ready.load(.acquire));
    _ = runtime_threads.setSchedulerLimits(.{ .max_runnable_threads = 0 });
    start.store(true, .release);
    const queued_deadline = std.Io.Timestamp.now(io, .awake).nanoseconds + 10 * std.time.ns_per_s;
    while ((!created.load(.acquire) or runtime_threads.snapshot().scheduler.slot_waiters == before.scheduler.slot_waiters) and
        std.Io.Timestamp.now(io, .awake).nanoseconds < queued_deadline)
        std.Thread.yield() catch {};
    try std.testing.expect(created.load(.acquire));
    try std.testing.expectEqual(before.scheduler.slot_waiters + 1, runtime_threads.snapshot().scheduler.slot_waiters);
    destroy_start.store(true, .release);

    const destroy_deadline = std.Io.Timestamp.now(io, .awake).nanoseconds + 10 * std.time.ns_per_s;
    while (!destroyed.load(.acquire) and std.Io.Timestamp.now(io, .awake).nanoseconds < destroy_deadline)
        std.Thread.yield() catch {};
    const destroyed_while_paused = destroyed.load(.acquire);
    _ = runtime_threads.setSchedulerLimits(previous);
    restored = true;
    owner.join();
    joined = true;
    try std.testing.expect(destroyed_while_paused);
    try std.testing.expectEqual(@as(u64, 0), body_runs.load(.acquire));
}

test "canceled JavaScript Thread start releases constructor reservations" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    try checkCanceledThreadStarts(false, 1);
    try checkCanceledThreadStarts(false, 16);
    try checkCanceledThreadStarts(true, 16);
}

fn checkCanceledThreadStarts(parallel: bool, count: usize) !void {
    const previous = runtime_threads.setSchedulerLimits(.{});
    var restored = false;
    defer if (!restored) {
        _ = runtime_threads.setSchedulerLimits(previous);
    };
    const ctx = try Context.createWithTestingOptions(std.testing.allocator, .{
        .enable_threads = true,
        .enable_gc = true,
        .parallel_gc = true,
        .parallel_js = parallel,
        .enable_jit = false,
    });
    defer ctx.destroy();

    const interpreter_reservations = ctx.active_interpreter_reservations;
    const microtask_reservations = ctx.microtasks.reservations;
    const before = runtime_threads.snapshot();
    _ = runtime_threads.setSchedulerLimits(.{ .max_runnable_threads = 0 });
    var body_runs = std.atomic.Value(u64).init(0);
    const Callback = struct {
        fn run(raw: *anyopaque, _: Value, _: []const Value) value.HostError!Value {
            const self: *Interpreter = @ptrCast(@alignCast(raw));
            const counter: *std.atomic.Value(u64) = @ptrCast(@alignCast(self.active_native.?.private_data.?));
            _ = counter.fetchAdd(1, .release);
            return Value.undef();
        }
    };
    var callable = value.Object{ .native = Callback.run, .private_data = &body_runs };
    var machine = ctx.interpreter();
    machine.active_native = ctx.env.get("Thread").?.asObj();
    machine.new_target = Value.obj(machine.active_native.?);
    const first = ctx.js_threads.items.len;
    for (0..count) |_| {
        _ = try threadCtorFn(&machine, Value.undef(), &.{ Value.obj(&callable), Value.num(42) });
    }
    machine.deinit();
    const records = ctx.js_threads.items[first..];
    try std.testing.expectEqual(count, records.len);

    const io = agent.engineIo();
    const queued_deadline = std.Io.Timestamp.now(io, .awake).nanoseconds + 10 * std.time.ns_per_s;
    while (runtime_threads.snapshot().scheduler.slot_waiters < before.scheduler.slot_waiters + count and
        std.Io.Timestamp.now(io, .awake).nanoseconds < queued_deadline)
        std.Thread.yield() catch {};
    try std.testing.expectEqual(before.scheduler.slot_waiters + count, runtime_threads.snapshot().scheduler.slot_waiters);
    try std.testing.expectEqual(interpreter_reservations + count, ctx.active_interpreter_reservations);
    try std.testing.expectEqual(microtask_reservations + count, ctx.microtasks.reservations);

    cancelQueuedThreadStarts(ctx);
    const exit_deadline = std.Io.Timestamp.now(io, .awake).nanoseconds + 10 * std.time.ns_per_s;
    for (records) |rec| {
        while (true) {
            rec.join_mutex.lockUncancelable(io);
            const exited = rec.exited;
            const complete = threadJoinReadyLocked(rec);
            rec.join_mutex.unlock(io);
            if (exited) {
                try std.testing.expect(complete);
                break;
            }
            if (std.Io.Timestamp.now(io, .awake).nanoseconds >= exit_deadline)
                return error.TestUnexpectedResult;
            std.Thread.yield() catch {};
        }
        try std.testing.expect(rec.interpreter_registration == null);
        try std.testing.expect(rec.microtasks == null);
        try std.testing.expect(rec.entry_function.isUndefined());
        try std.testing.expectEqual(@as(usize, 0), rec.entry_args.len);
    }
    try std.testing.expectEqual(@as(u64, 0), body_runs.load(.acquire));
    try std.testing.expectEqual(interpreter_reservations, ctx.active_interpreter_reservations);
    try std.testing.expectEqual(microtask_reservations, ctx.microtasks.reservations);
    const after = runtime_threads.snapshot();
    try std.testing.expectEqual(
        before.resource(.javascript_thread).start_cancellations + count,
        after.resource(.javascript_thread).start_cancellations,
    );
    try std.testing.expectEqual(before.scheduler.slot_waiters, after.scheduler.slot_waiters);

    _ = runtime_threads.setSchedulerLimits(previous);
    restored = true;
}

test "runtime scheduler one slot hands off finite property waitAsync notification" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const previous = runtime_threads.setSchedulerLimits(.{ .max_runnable_threads = 1 });
    defer _ = runtime_threads.setSchedulerLimits(previous);
    for ([_]bool{ false, true }) |serialized| {
        const ctx = try Context.createWithTestingOptions(std.testing.allocator, .{
            .enable_threads = true,
            .enable_gc = true,
            .parallel_gc = true,
            .parallel_js = !serialized,
        });
        defer ctx.destroy();
        const result = try ctx.evaluate(
            \\const propertyAsyncGate = { ready: 0, cell: 0, outcome: 0, notified: 0 };
            \\const propertyAsyncWaiter = new Thread(function () {
            \\  const pending = Atomics.waitAsync(propertyAsyncGate, "cell", 0, 5000);
            \\  Atomics.store(propertyAsyncGate, "ready", 1);
            \\  Atomics.notify(propertyAsyncGate, "ready", 1);
            \\  return pending.value.then(function (value) {
            \\    Atomics.store(propertyAsyncGate, "outcome", value === "ok" ? 1 : -1);
            \\    return value;
            \\  });
            \\});
            \\const propertyAsyncNotifier = new Thread(function () {
            \\  while (Atomics.load(propertyAsyncGate, "ready") === 0)
            \\    Atomics.wait(propertyAsyncGate, "ready", 0);
            \\  Atomics.store(propertyAsyncGate, "cell", 1);
            \\  const notified = Atomics.notify(propertyAsyncGate, "cell", 1);
            \\  Atomics.store(propertyAsyncGate, "notified", notified);
            \\  return notified;
            \\});
            \\const propertyAsyncJoined = propertyAsyncWaiter.join();
            \\const propertyAsyncNotifierResult = propertyAsyncNotifier.join();
            \\propertyAsyncJoined instanceof Promise &&
            \\  propertyAsyncNotifierResult === 1 &&
            \\  Atomics.load(propertyAsyncGate, "notified") === 1 &&
            \\  Atomics.load(propertyAsyncGate, "outcome") === 1;
        );
        try std.testing.expect(result.isBoolean() and result.asBool());
        const resources = runtime_threads.snapshot();
        try std.testing.expect(resources.scheduler.active_slots <= 1);
        try std.testing.expectEqual(resources.scheduler.active_slots, resources.runnableTotal());
    }
}

test "Thread startup argument copy OOM releases runtime quota before retry" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const ctx = try Context.createWith(std.testing.allocator, .{ .enable_threads = true, .enable_gc = true });
    defer ctx.destroy();
    const previous = runtime_threads.setLimits(.javascript_thread, .{ .max_threads = 1 });
    defer _ = runtime_threads.setLimits(.javascript_thread, previous);
    const before = runtime_threads.snapshot().resource(.javascript_thread);
    const id = ctx.gil.?.next_thread_id;
    const records = ctx.js_threads.items.len;
    // Ensure the first backing allocation is the argument copy.
    {
        ctx.gil.?.lockApi();
        defer ctx.gil.?.unlockApi();
        try ctx.reserveJsThreadsLocked(1);
    }
    {
        var machine = ctx.interpreter();
        defer machine.deinit();
        machine.active_native = ctx.env.get("Thread").?.asObj();
        machine.new_target = Value.obj(machine.active_native.?);
        const saved = ctx.gpa;
        var exhausted = std.testing.FailingAllocator.init(saved, .{ .fail_index = 0, .resize_fail_index = 0 });
        ctx.gpa = exhausted.allocator();
        defer ctx.gpa = saved;
        try std.testing.expectError(error.OutOfMemory, threadCtorFn(&machine, Value.undef(), &.{
            ctx.env.get("isFinite").?, Value.num(42),
        }));
        try std.testing.expect(exhausted.has_induced_failure);
    }
    const after = runtime_threads.snapshot().resource(.javascript_thread);
    try std.testing.expectEqual(before.spawn_failures + 1, after.spawn_failures);
    try std.testing.expectEqual(before.admitted_threads, after.admitted_threads);
    try std.testing.expectEqual(before.admitted_stack_bytes, after.admitted_stack_bytes);
    try std.testing.expectEqual(before.in_flight_attempts, after.in_flight_attempts);
    try std.testing.expectEqual(id, ctx.gil.?.next_thread_id);
    try std.testing.expectEqual(records, ctx.js_threads.items.len);
    const result = try ctx.evaluate(
        \\const token = { value: 42 };
        \\const savedArgs = new Thread(function () { return arguments; }, token, 9).join();
        \\savedArgs.length === 2 && savedArgs[0] === token && savedArgs[1] === 9;
    );
    try std.testing.expect(result.asBool());
}

test "Thread startup quota rejections leave IDs and constructor reservations untouched" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    for ([_]bool{ false, true }) |gil| {
        const ctx = try Context.createWith(std.testing.allocator, .{
            .enable_threads = true,
            .enable_gc = true,
            .gil = gil,
        });
        defer ctx.destroy();
        const id = ctx.gil.?.next_thread_id;
        const records = ctx.js_threads.items.len;
        const slots = ctx.microtasks.reservations;
        const registrations = ctx.active_interpreter_reservations;
        const before = runtime_threads.snapshot().resource(.javascript_thread);
        {
            const previous = runtime_threads.setLimits(.javascript_thread, .{ .max_threads = 0 });
            defer _ = runtime_threads.setLimits(.javascript_thread, previous);
            const refused = try ctx.evaluate(
                \\var runs = 0, refused = 0;
                \\for (let i = 0; i < 16; i++) {
                \\  try { new Thread(x => runs += x, 1); }
                \\  catch (e) { if (e.message === "Thread: could not spawn OS thread") refused++; }
                \\}
                \\refused;
            );
            try std.testing.expectEqual(@as(f64, 16), refused.asNum());
        }
        const after = runtime_threads.snapshot().resource(.javascript_thread);
        try std.testing.expectEqual(before.admission_rejections + 16, after.admission_rejections);
        try std.testing.expectEqual(before.in_flight_attempts, after.in_flight_attempts);
        try std.testing.expectEqual(before.admitted_threads, after.admitted_threads);
        try std.testing.expectEqual(before.admitted_stack_bytes, after.admitted_stack_bytes);
        try std.testing.expectEqual(slots, ctx.microtasks.reservations);
        try std.testing.expectEqual(registrations, ctx.active_interpreter_reservations);
        try std.testing.expectEqual(id, ctx.gil.?.next_thread_id);
        try std.testing.expectEqual(records, ctx.js_threads.items.len);
        try std.testing.expectEqual(@as(f64, 42), (try ctx.evaluate("new Thread(x => x + 1, 41).join() + runs")).asNum());
    }
}

test "Thread startup OS failure retires published roots and both reservations" {
    const ctx = try Context.createWith(std.testing.allocator, .{ .enable_threads = true, .enable_gc = true });
    defer ctx.destroy();
    const slots = ctx.microtasks.reservations;
    const registrations = ctx.active_interpreter_reservations;
    var queue: promise.MicrotaskQueue = .{};
    var rec = ThreadRecord{
        .id = 1,
        .gil = ctx.gil.?,
        .ctx = ctx,
        .microtasks = &queue,
        .js_obj = ctx.env.get("Thread").?.asObj(),
        .entry_function = ctx.env.get("Thread").?,
        .entry_args = try ctx.gpa.dupe(Value, &.{Value.num(42)}),
        .interpreter_registration = try ctx.prepareActiveInterpreter(),
    };
    try ctx.microtasks.prepareTransfer(ctx.gpa, &rec.microtask_transfer);
    try ctx.js_threads.append(ctx.gpa, &rec);
    defer _ = ctx.js_threads.pop();
    // Teardown can arrive between registry publication and OS handle return.
    cancelQueuedThreadStarts(ctx);
    try std.testing.expect(rec.start_cancellation.canceled);
    threadSpawnFailed(&rec);
    try std.testing.expect(threadJoinReadyLocked(&rec));
    try std.testing.expect(rec.microtasks == null and rec.interpreter_registration == null);
    try std.testing.expect(rec.js_obj == null and rec.entry_function.isUndefined() and rec.entry_args.len == 0);
    try std.testing.expectEqual(slots, ctx.microtasks.reservations);
    try std.testing.expectEqual(registrations, ctx.active_interpreter_reservations);
    var machine = ctx.interpreter();
    defer machine.deinit();
    machine.active_native = ctx.env.get("Thread").?.asObj();
    machine.new_target = Value.obj(machine.active_native.?);
    const count = ctx.js_threads.items.len;
    try std.testing.expectError(error.Throw, threadCtorFn(&machine, Value.undef(), &.{ctx.env.get("isFinite").?}));
    try std.testing.expectEqual(count, ctx.js_threads.items.len);
}

test "Thread capped admission refuses without consuming IDs and admits after completion" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    for ([_]bool{ false, true }) |serialized| {
        const ctx = try Context.createWithTestingOptions(std.testing.allocator, .{
            .enable_threads = true,
            .enable_gc = true,
            .parallel_gc = true,
            .parallel_js = !serialized,
            .max_js_threads = 1,
        });
        defer ctx.destroy();
        const before_id = ctx.gil.?.next_thread_id;
        const before_count = ctx.js_threads.items.len;
        const result = ctx.evaluate(
            \\var admissionLock = new Lock(), admitted, admissionRefused = false;
            \\admissionLock.hold(function () {
            \\  admitted = new Thread(function () {
            \\    return admissionLock.hold(function () { return 895; });
            \\  });
            \\  try { new Thread(function () { return 0; }); }
            \\  catch (error) { admissionRefused = error instanceof RangeError; }
            \\});
            \\admissionRefused && admitted.join() === 895;
        ) catch |err| {
            if (ctx.exception) |exception| if (exception.isObject()) {
                if (exception.asObj().getOwn("message")) |message|
                    std.debug.print("admission test serialized={}: {s}\n", .{ serialized, message.asStr() });
            };
            return err;
        };
        try std.testing.expect(result.asBool());
        try std.testing.expectEqual(before_id + 1, ctx.gil.?.next_thread_id);
        try std.testing.expectEqual(before_count + 1, ctx.js_threads.items.len);
        try std.testing.expectEqual(@as(f64, 896), (try ctx.evaluate("new Thread(function () { return 896; }).join();")).asNum());
        try std.testing.expectEqual(before_id + 2, ctx.gil.?.next_thread_id);
        try std.testing.expectEqual(before_count + 2, ctx.js_threads.items.len);
    }
}

test "Thread capped admission error OOM leaves IDs and startup reservations untouched" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    for ([_]bool{ false, true }) |serialized| {
        const ctx = try Context.createWithTestingOptions(std.testing.allocator, .{
            .enable_threads = true,
            .enable_gc = true,
            .parallel_gc = true,
            .parallel_js = !serialized,
            .max_js_threads = 0,
        });
        defer ctx.destroy();
        const Callback = struct {
            fn run(_: *anyopaque, _: Value, _: []const Value) value.HostError!Value {
                return Value.undef();
            }
        };
        var callable = value.Object{ .native = Callback.run };
        var machine = ctx.interpreter();
        machine.active_native = ctx.env.get("Thread").?.asObj();
        machine.new_target = Value.obj(machine.active_native.?);
        var exhausted = std.testing.FailingAllocator.init(ctx.arena(), .{ .fail_index = 0, .resize_fail_index = 0 });
        machine.arena = exhausted.allocator();
        const before_id = ctx.gil.?.next_thread_id;
        const before_count = ctx.js_threads.items.len;
        const before_slots = ctx.microtasks.reservations;
        const before_registrations = ctx.active_interpreter_reservations;
        try std.testing.expectError(error.OutOfMemory, threadCtorFn(&machine, Value.undef(), &.{Value.obj(&callable)}));
        try std.testing.expect(exhausted.has_induced_failure);
        try std.testing.expectEqual(before_id, ctx.gil.?.next_thread_id);
        try std.testing.expectEqual(before_count, ctx.js_threads.items.len);
        try std.testing.expectEqual(before_slots, ctx.microtasks.reservations);
        try std.testing.expectEqual(before_registrations, ctx.active_interpreter_reservations);
        try std.testing.expect(!gc_runtime.inTraceSensitiveLock());
    }
}

test "property waitAsync completion survives exhausted temporary-root storage" {
    const ctx = try Context.createWithTestingOptions(std.testing.allocator, .{
        .enable_threads = true,
        .enable_gc = true,
    });
    defer ctx.destroy();
    const saved_ctx = gc_mod.setActiveContext(ctx);
    defer gc_mod.restoreActiveContext(saved_ctx);
    var machine = ctx.interpreter();
    try ctx.pushActiveInterpreter(&machine);
    defer ctx.popActiveInterpreter(&machine);
    const saved_machine = gc_mod.setActiveInterpreter(&machine);
    defer _ = gc_mod.setActiveInterpreter(saved_machine);
    const object = try promise.newPromise(&machine);
    try ctx.env.put("waitAsyncCompletion", Value.obj(object));
    const dependent = try promise.newPromise(&machine);
    const pp = promise.promiseOf(Value.obj(object)).?;
    const dependent_pp = promise.promiseOf(Value.obj(dependent)).?;
    pp.reactions_inline = .{
        .fulfill = promise.Reaction.initPromise(null, dependent_pp),
        .reject = promise.Reaction.initPromise(null, dependent_pp),
    };
    try ctx.microtasks.items.ensureTotalCapacity(ctx.arena(), 1);
    const g = ctx.gil.?;
    const ticket = try g.prop_alloc.create(PropAsyncTicket);
    ticket.* = .{
        .obj = object,
        .key = try g.prop_alloc.dupe(u8, "state"),
        .deadline_ns = null,
        .promise = object,
        .microtasks = &ctx.microtasks,
        .thread = null,
        .owner = @ptrCast(g),
    };
    try g.prop_async.append(g.prop_alloc, @ptrCast(ticket));
    ticket.completion = try promise.PreparedSettlement.prepare(&machine, &ctx.microtasks);
    var detached = PropAsyncRootFrame{ .parent = machine.current_prop_async_roots };
    machine.current_prop_async_roots = &detached;
    defer machine.current_prop_async_roots = detached.parent;
    g.lockPropWaiters();
    collectPropAsyncNotifyLocked(g, object, "state", 1, &detached);
    g.unlockPropWaiters();
    try std.testing.expectEqual(@as(usize, 0), g.prop_async.items.len);
    try std.testing.expectEqual(@as(usize, 1), detached.len);

    var exhausted = std.testing.FailingAllocator.init(ctx.arena(), .{ .fail_index = 0, .resize_fail_index = 0 });
    const saved_roots = machine.gc_temp_roots;
    const saved_promise_roots = machine.gc_temp_promise_roots;
    machine.gc_temp_roots = .empty;
    machine.gc_temp_promise_roots = .empty;
    // Restore only if the explicit restore below did not run: restoring again
    // after `drainMicrotasks` would drop the vectors it grew, which since #1148
    // come from the interpreter's freeable root allocator, not the arena.
    var roots_restored = false;
    defer if (!roots_restored) {
        machine.gc_temp_roots.deinit(machine.gcRootAllocator());
        machine.gc_temp_promise_roots.deinit(machine.gcRootAllocator());
        machine.gc_temp_roots = saved_roots;
        machine.gc_temp_promise_roots = saved_promise_roots;
    };
    machine.arena = exhausted.allocator();
    drainPropAsyncBatch(&machine, &detached, Value.str("ok"));
    try std.testing.expectEqual(@as(usize, 0), detached.len);
    try std.testing.expectEqual(promise.State.fulfilled, pp.state);
    try std.testing.expectEqualStrings("ok", pp.value.asStr());
    try std.testing.expectEqual(promise.State.pending, dependent_pp.state);
    try std.testing.expectEqual(@as(usize, 1), ctx.microtasks.pendingLen());
    machine.arena = ctx.arena();
    machine.gc_temp_roots.deinit(machine.gcRootAllocator());
    machine.gc_temp_promise_roots.deinit(machine.gcRootAllocator());
    machine.gc_temp_roots = saved_roots;
    machine.gc_temp_promise_roots = saved_promise_roots;
    roots_restored = true;
    try machine.drainMicrotasks();
    try std.testing.expectEqual(promise.State.fulfilled, dependent_pp.state);
    try std.testing.expectEqualStrings("ok", dependent_pp.value.asStr());
    try std.testing.expect(ctx.microtasks.isEmpty());
    try std.testing.expectEqual(@as(usize, 0), ctx.microtasks.reservations);
}

test "property waitAsync detached completion transfers every local reservation at Thread exit" {
    const ctx = try Context.createWith(std.testing.allocator, .{ .enable_threads = true });
    defer ctx.destroy();
    var machine = ctx.interpreter();
    var local = promise.MicrotaskQueue{};
    defer local.deinit();
    var rec = ThreadRecord{ .id = 897, .ctx = ctx, .gil = ctx.gil.?, .microtasks = &local };
    const g = ctx.gil.?;
    var batch = PropAsyncRootFrame{};
    machine.current_prop_async_roots = &batch;
    defer machine.current_prop_async_roots = null;
    const count = 3;
    var targets: [count]*promise.Promise = undefined;
    var dependents: [count]*promise.Promise = undefined;
    for (&targets, 0..) |*target, i| {
        const object = try promise.newPromise(&machine);
        target.* = promise.promiseOf(Value.obj(object)).?;
        dependents[i] = promise.promiseOf(Value.obj(try promise.newPromise(&machine))).?;
        target.*.reactions_inline = .{
            .fulfill = promise.Reaction.initPromise(null, dependents[i]),
            .reject = promise.Reaction.initPromise(null, dependents[i]),
        };
        const ticket = try g.prop_alloc.create(PropAsyncTicket);
        ticket.* = .{
            .obj = object,
            .key = try g.prop_alloc.dupe(u8, "state"),
            .deadline_ns = null,
            .promise = object,
            .microtasks = &local,
            .thread = &rec,
            .owner = @ptrCast(g),
            .completion = try promise.PreparedSettlement.prepare(&machine, &local),
            .exit_completion = try promise.PreparedSettlement.prepare(&machine, &ctx.microtasks),
        };
        linkPropAsyncOwnerLocked(ticket);
        try appendPropAsyncLocked(g, ticket);
    }
    collectPropAsyncNotifyLocked(g, @as(*PropAsyncTicket, @ptrCast(@alignCast(g.prop_async.items[0]))).obj, "state", 1, &batch);
    try std.testing.expectEqual(@as(usize, 1), batch.len);
    try std.testing.expectEqual(@as(usize, count - 1), g.prop_async.items.len);
    var exhausted = std.testing.FailingAllocator.init(ctx.arena(), .{ .fail_index = 0, .resize_fail_index = 0 });
    machine.arena = exhausted.allocator();
    transferPropAsyncQueue(&machine, &rec, &local, &ctx.microtasks);
    try std.testing.expectEqual(@as(usize, 0), local.reservations);
    try std.testing.expectEqual(@as(usize, count), ctx.microtasks.reservations);
    try std.testing.expect(batch.head.?.microtasks == &ctx.microtasks);
    try std.testing.expect(!batch.head.?.exit_completion.slot.active);
    drainPropAsyncBatch(&machine, &batch, Value.str("ok"));
    // Unnotified tickets cancel their host slot; the detached ticket has already
    // committed one descriptor and must not be canceled or completed twice.
    abandonPropAsyncQueue(&machine, &ctx.microtasks);
    try std.testing.expect(rec.prop_async_head == null);
    try std.testing.expectEqual(@as(usize, 0), ctx.microtasks.reservations);
    try std.testing.expectEqual(@as(usize, 0), g.prop_async.items.len);
    try std.testing.expectEqual(@as(usize, 1), ctx.microtasks.pendingLen());
    try std.testing.expectEqual(promise.State.fulfilled, targets[0].state);
    for (targets[1..]) |target| try std.testing.expectEqual(promise.State.pending, target.state);
    try std.testing.expectEqual(@as(usize, 0), exhausted.alloc_index);
    machine.arena = ctx.arena();
    try machine.drainMicrotasks();
    try std.testing.expect(ctx.microtasks.isEmpty());
    try std.testing.expectEqual(promise.State.fulfilled, dependents[0].state);
    for (dependents[1..]) |dependent| try std.testing.expectEqual(promise.State.pending, dependent.state);
}

test "property waitAsync admission OOM preserves prior ticket and notification order" {
    const ctx = try Context.createWithTestingOptions(std.testing.allocator, .{ .enable_threads = true, .enable_gc = true });
    defer ctx.destroy();
    const saved_ctx = gc_mod.setActiveContext(ctx);
    defer gc_mod.restoreActiveContext(saved_ctx);
    var machine = ctx.interpreter();
    try ctx.pushActiveInterpreter(&machine);
    defer ctx.popActiveInterpreter(&machine);
    const saved_machine = gc_mod.setActiveInterpreter(&machine);
    defer _ = gc_mod.setActiveInterpreter(saved_machine);
    const g = ctx.gil.?;
    const cell = try machine.newObject();
    try cell.asObj().setOwn(ctx.arena(), ctx.root_shape, "state", Value.num(0));
    try ctx.env.put("admissionCell", cell);
    const args = [_]Value{ cell, Value.str("state"), Value.num(0) };
    for ([_]bool{ false, true }) |metadata| {
        const first = try propWaitAsync(&machine, &args, null);
        const first_promise = first.asObj().getOwn("value").?;
        try ctx.env.put("admissionFirst", first_promise);
        const before_roots = machine.gc_temp_roots.items.len;
        const native_alloc = g.prop_alloc;
        var failures: usize = 0;
        var admitted: ?Value = null;
        for (0..32) |fail_index| {
            var exhausted = std.testing.FailingAllocator.init(if (metadata) native_alloc else ctx.arena(), .{
                .fail_index = fail_index,
                .resize_fail_index = 0,
            });
            // The fresh root vector grows from the interpreter's root
            // allocator since #1148, so the managed sweep exhausts it too.
            var root_exhausted = std.testing.FailingAllocator.init(machine.gcRootAllocator(), .{
                .fail_index = fail_index,
                .resize_fail_index = 0,
            });
            const saved_root_allocator = machine.gc_root_allocator;
            const saved_roots = machine.gc_temp_roots;
            if (metadata) {
                g.prop_alloc = exhausted.allocator();
            } else {
                // Managed cells can use the heap directly and warmed shape or
                // queue storage need not allocate. Force a fresh root vector
                // so this sweep always reaches admission's first failure point.
                machine.gc_temp_roots = .empty;
                machine.arena = exhausted.allocator();
                machine.gc_root_allocator = root_exhausted.allocator();
            }
            const attempt = propWaitAsync(&machine, &args, null);
            machine.arena = ctx.arena();
            machine.gc_root_allocator = saved_root_allocator;
            g.prop_alloc = native_alloc;
            const remaining_roots = machine.gc_temp_roots.items.len;
            if (!metadata) {
                machine.gc_temp_roots.deinit(machine.gcRootAllocator());
                machine.gc_temp_roots = saved_roots;
            }
            try std.testing.expectEqual(before_roots, remaining_roots);
            if (attempt) |result| {
                try std.testing.expect(result.asObj().getOwn("async").?.asBool());
                admitted = result.asObj().getOwn("value").?;
                break;
            } else |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
                try std.testing.expect(exhausted.has_induced_failure or root_exhausted.has_induced_failure);
                failures += 1;
                try std.testing.expectEqual(@as(usize, 1), g.prop_async.items.len);
                try std.testing.expectEqual(@as(usize, 1), ctx.microtasks.reservations);
                try std.testing.expectEqual(promise.State.pending, promise.promiseOf(ctx.env.get("admissionFirst").?).?.state);
                try std.testing.expectEqual(before_roots, machine.gc_temp_roots.items.len);
                try std.testing.expect(!gc_runtime.inTraceSensitiveLock());
            }
        }
        try std.testing.expect(failures >= @as(usize, if (metadata) 2 else 1));
        try std.testing.expect(admitted != null);
        try ctx.env.put("admissionSecond", admitted.?);
        try std.testing.expectEqual(@as(usize, 2), g.prop_async.items.len);
        try std.testing.expectEqual(@as(usize, 2), ctx.microtasks.reservations);
        try std.testing.expectEqual(@as(f64, 1), (try propNotify(&machine, &.{ cell, Value.str("state"), Value.num(1) })).asNum());
        try std.testing.expectEqual(promise.State.fulfilled, promise.promiseOf(ctx.env.get("admissionFirst").?).?.state);
        try std.testing.expectEqual(promise.State.pending, promise.promiseOf(ctx.env.get("admissionSecond").?).?.state);
        try std.testing.expectEqual(@as(f64, 1), (try propNotify(&machine, &.{ cell, Value.str("state"), Value.num(1) })).asNum());
        try std.testing.expectEqual(promise.State.fulfilled, promise.promiseOf(ctx.env.get("admissionSecond").?).?.state);
        try std.testing.expectEqual(@as(usize, 0), g.prop_async.items.len);
        try std.testing.expectEqual(@as(usize, 0), ctx.microtasks.reservations);
        try std.testing.expect(g.prop_mutex.tryLock());
        g.prop_mutex.unlock(agent.engineIo());
    }
}

test "Thread identity preserves native workers across nested host entry and ThreadLocal cleanup" {
    const Probe = struct {
        gil_mode: bool,
        failure: ?anyerror = null,
        host_calls: usize = 0,
        worker_calls: usize = 0,
        fn hostIdentity(raw: *anyopaque, _: Value, _: []const Value) value.HostError!Value {
            const machine: *Interpreter = @ptrCast(@alignCast(raw));
            return Value.boolVal(isRealmHostThread(machine) and currentThreadId(machine) == 0);
        }
        fn nestedEntry(raw: *anyopaque, _: Value, _: []const Value) value.HostError!Value {
            const machine: *Interpreter = @ptrCast(@alignCast(raw));
            const probe: *@This() = @ptrCast(@alignCast(machine.active_native.?.private_data.?));
            const before = currentThreadRecord(machine);
            const was_host = isRealmHostThread(machine);
            if (was_host) probe.host_calls += 1 else probe.worker_calls += 1;
            const nested = Context.createWith(std.testing.allocator, .{ .enable_threads = true, .gil = probe.gil_mode }) catch |err| {
                probe.failure = err;
                return Value.boolVal(false);
            };
            var matches = false;
            {
                defer nested.destroy();
                const saved = gc_mod.setActiveContext(nested);
                defer gc_mod.restoreActiveContext(saved);
                interp.setNative(nested.arena(), nested.root_shape, nested.global_object, "nestedHostIdentity", 0, hostIdentity) catch |err| {
                    probe.failure = err;
                    return Value.boolVal(false);
                };
                const observed = nested.evaluate("Thread.current.id === 0 && nestedHostIdentity();") catch |err| {
                    probe.failure = err;
                    return Value.boolVal(false);
                };
                matches = observed.asBool();
            }
            return Value.boolVal(matches and before == currentThreadRecord(machine) and was_host == isRealmHostThread(machine));
        }
    };
    for ([_]bool{ false, true }) |gil_mode| {
        const ctx = try Context.createWith(std.testing.allocator, .{ .enable_threads = true, .gil = gil_mode });
        defer ctx.destroy();
        var probe = Probe{ .gil_mode = gil_mode };
        const saved = gc_mod.setActiveContext(ctx);
        defer gc_mod.restoreActiveContext(saved);
        try interp.setNative(ctx.arena(), ctx.root_shape, ctx.global_object, "nestedThreadEntry", 0, Probe.nestedEntry);
        ctx.global_object.getOwn("nestedThreadEntry").?.asObj().private_data = &probe;
        try std.testing.expect((try ctx.evaluate(
            \\globalThis.identityLocal = new ThreadLocal();
            \\identityLocal.value = 'main';
            \\globalThis.hostIdentity = Thread.current;
            \\nestedThreadEntry() && Thread.current === hostIdentity;
        )).asBool());
        try std.testing.expect((try ctx.evaluate(
            \\new Thread(function() {
            \\  const me = Thread.current;
            \\  if (!nestedThreadEntry()) throw new Error('nested identity');
            \\  identityLocal.value = { marker: 905 };
            \\  return Thread.current === me && me.id !== 0 && identityLocal.value.marker === 905;
            \\}).join();
        )).asBool());
        try std.testing.expect(probe.failure == null);
        try std.testing.expectEqual(@as(usize, 1), probe.host_calls);
        try std.testing.expectEqual(@as(usize, 1), probe.worker_calls);
        const local = recOf(TLRecord, ctx.global_object.getOwn("identityLocal").?).?;
        try std.testing.expectEqual(@as(usize, 1), local.map.count());
        try std.testing.expectEqualStrings("main", local.map.get(currentTid()).?.asStr());
        for (ctx.js_threads.items) |rec| try std.testing.expectEqual(@as(usize, 0), rec.touched_thread_locals.items.len);
        try std.testing.expect(t_current == null);
    }
}
