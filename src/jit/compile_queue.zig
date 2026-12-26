//! Bounded priority JIT/Wasm compilation queue with stale-epoch cancellation,
//! realm teardown fencing, and GC/memory/CPU backpressure (#481 / #502 / #480 /
//! #492 / #493 / #1257).
//!
//! Coordinates speculative background compilation against mutator progress,
//! precise GC pauses, executable-code footprint budgets, and compile-time CPU
//! budgets without unbounded queues, dropped cancellations, or partially
//! published stale artifacts.

const std = @import("std");
const tier_policy = @import("tier_policy.zig");
const executable_memory = @import("executable_memory.zig");

pub const Tier = tier_policy.Tier;
pub const BudgetState = tier_policy.BudgetState;

pub const Priority = enum(u8) {
    promote_baseline = 1,
    promote_optimizer = 2,
    osr_baseline = 3,
    osr_optimizer = 4,

    pub fn fromDecision(d: tier_policy.Decision) ?Priority {
        return switch (d) {
            .promote_baseline => .promote_baseline,
            .promote_optimizer => .promote_optimizer,
            .osr_baseline => .osr_baseline,
            .osr_optimizer => .osr_optimizer,
            else => null,
        };
    }
};

pub const Config = struct {
    /// Hard upper bound on pending compilation jobs (pre-allocated at `init`,
    /// zero per-enqueue heap allocation under OOM/memory pressure).
    max_pending: usize = 64,
    /// Hard upper bound on concurrently executing compilation jobs.
    max_in_flight: usize = 4,
    /// Executable-code budget pressure percentage [0..100] at or above which
    /// speculative dequeues pause until code cache reclamation lowers pressure.
    pause_code_pressure_pct: u8 = 95,
    /// Per-window background compile CPU budget in nanoseconds (0 = unlimited).
    max_compile_ns_per_window: u64 = 10_000_000, // 10 ms default window budget
};

pub const CompileRequest = struct {
    realm_id: u64,
    function_id: u64,
    target_tier: Tier,
    priority: Priority,
    epoch: u32,
    heat_score: u64,
    bytecode_size: u32,
};

pub const CompileJob = struct {
    job_id: u64,
    realm_id: u64,
    function_id: u64,
    target_tier: Tier,
    priority: Priority,
    epoch: u32,
    heat_score: u64,
    bytecode_size: u32,
};

pub const EnqueueResult = enum(u8) {
    enqueued,
    upgraded_existing,
    deduplicated,
    evicted_lower_priority,
    rejected_full,
    rejected_shutdown,
    rejected_pressure,
};

pub const DequeueResult = union(enum) {
    job: CompileJob,
    empty,
    paused_gc,
    paused_budget,
    paused_cpu_window,
    paused_in_flight_limit,
    shutdown,
};

pub const PublishCommitResult = enum(u8) {
    committed,
    rejected_canceled,
    rejected_stale_epoch,
    rejected_shutdown,
    rejected_unknown_job,
};

pub const Snapshot = struct {
    pending: usize,
    in_flight: usize,
    enqueued_total: u64,
    deduplicated_total: u64,
    upgraded_total: u64,
    evicted_total: u64,
    rejected_full_total: u64,
    rejected_pressure_total: u64,
    canceled_pending_total: u64,
    canceled_inflight_total: u64,
    committed_total: u64,
    rejected_stale_publish_total: u64,
    window_compile_ns: u64,
    gc_active: bool,
    shutting_down: bool,
};

const InFlightEntry = struct {
    active: bool = false,
    canceled: bool = false,
    job: CompileJob = undefined,
};

pub const CompileQueue = struct {
    allocator: std.mem.Allocator,
    config: Config,
    lock: std.atomic.Mutex = .unlocked,

    pending_storage: []CompileJob,
    pending_len: usize = 0,
    in_flight_storage: []InFlightEntry,
    in_flight_len: usize = 0,

    next_job_id: u64 = 1,
    gc_active: bool = false,
    shutting_down: bool = false,
    window_compile_ns: u64 = 0,

    enqueued_total: u64 = 0,
    deduplicated_total: u64 = 0,
    upgraded_total: u64 = 0,
    evicted_total: u64 = 0,
    rejected_full_total: u64 = 0,
    rejected_pressure_total: u64 = 0,
    canceled_pending_total: u64 = 0,
    canceled_inflight_total: u64 = 0,
    committed_total: u64 = 0,
    rejected_stale_publish_total: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, config: Config) std.mem.Allocator.Error!CompileQueue {
        const cap_pending = @max(config.max_pending, 1);
        const cap_inflight = @max(config.max_in_flight, 1);
        const pending_storage = try allocator.alloc(CompileJob, cap_pending);
        errdefer allocator.free(pending_storage);
        const in_flight_storage = try allocator.alloc(InFlightEntry, cap_inflight);
        @memset(in_flight_storage, .{});
        var eff_cfg = config;
        eff_cfg.max_pending = cap_pending;
        eff_cfg.max_in_flight = cap_inflight;
        return .{
            .allocator = allocator,
            .config = eff_cfg,
            .pending_storage = pending_storage,
            .in_flight_storage = in_flight_storage,
        };
    }

    pub fn deinit(self: *CompileQueue) void {
        self.allocator.free(self.pending_storage);
        self.allocator.free(self.in_flight_storage);
        self.* = undefined;
    }

    fn acquireLock(self: *CompileQueue) void {
        var spins: u32 = 0;
        while (!self.lock.tryLock()) {
            spins +|= 1;
            std.atomic.spinLoopHint();
            if ((spins & 0x3f) == 0x3f) std.Thread.yield() catch {};
        }
    }

    fn releaseLock(self: *CompileQueue) void {
        self.lock.unlock();
    }

    /// Higher return value = higher scheduling priority.
    fn jobRanksHigher(a: CompileJob, b: CompileJob) bool {
        if (@intFromEnum(a.priority) != @intFromEnum(b.priority)) {
            return @intFromEnum(a.priority) > @intFromEnum(b.priority);
        }
        if (a.heat_score != b.heat_score) return a.heat_score > b.heat_score;
        return a.job_id < b.job_id; // FIFO tie-breaker
    }

    /// Enqueue a speculative compilation request without heap allocation.
    /// Deduplicates by `(realm_id, function_id, target_tier)`, upgrades priority
    /// and heat in-place if a hotter/OSR request arrives, and evicts the lowest
    /// priority pending item if full and the new request outranks it.
    pub fn enqueue(self: *CompileQueue, req: CompileRequest, budget: BudgetState) EnqueueResult {
        self.acquireLock();
        defer self.releaseLock();

        if (self.shutting_down) return .rejected_shutdown;
        if (budget.policy == .restricted_no_jit or budget.pressurePercent() >= 100) {
            self.rejected_pressure_total += 1;
            return .rejected_pressure;
        }

        // Check if an identical or newer-epoch job is already in-flight; record
        // any older superseded in-flight slot so we only cancel it AFTER we know
        // the incoming request will actually be accepted (not rejected_full).
        var supersede_inflight: ?usize = null;
        for (self.in_flight_storage, 0..) |*slot, si| {
            if (!slot.active or slot.canceled) continue;
            if (slot.job.realm_id == req.realm_id and
                slot.job.function_id == req.function_id and
                slot.job.target_tier == req.target_tier)
            {
                if (slot.job.epoch >= req.epoch) {
                    self.deduplicated_total += 1;
                    return .deduplicated;
                }
                supersede_inflight = si;
            }
        }

        // Deduplicate / upgrade in pending queue.
        for (self.pending_storage[0..self.pending_len]) |*existing| {
            if (existing.realm_id == req.realm_id and
                existing.function_id == req.function_id and
                existing.target_tier == req.target_tier)
            {
                if (req.epoch < existing.epoch) {
                    self.deduplicated_total += 1;
                    return .deduplicated;
                }
                if (req.epoch > existing.epoch) {
                    // Newer epoch supersedes prior priority/heat rather than carrying stale maxima (#196).
                    if (supersede_inflight) |si| {
                        self.in_flight_storage[si].canceled = true;
                        self.canceled_inflight_total += 1;
                    }
                    existing.priority = req.priority;
                    existing.epoch = req.epoch;
                    existing.heat_score = req.heat_score;
                    existing.bytecode_size = req.bytecode_size;
                    self.upgraded_total += 1;
                    return .upgraded_existing;
                }
                const upgraded = (@intFromEnum(req.priority) > @intFromEnum(existing.priority)) or
                    (req.heat_score > existing.heat_score);
                if (upgraded) {
                    if (supersede_inflight) |si| {
                        self.in_flight_storage[si].canceled = true;
                        self.canceled_inflight_total += 1;
                    }
                    existing.priority = @enumFromInt(@max(@intFromEnum(existing.priority), @intFromEnum(req.priority)));
                    existing.heat_score = @max(existing.heat_score, req.heat_score);
                    existing.bytecode_size = req.bytecode_size;
                    self.upgraded_total += 1;
                    return .upgraded_existing;
                }
                self.deduplicated_total += 1;
                return .deduplicated;
            }
        }

        const new_job = CompileJob{
            .job_id = self.next_job_id,
            .realm_id = req.realm_id,
            .function_id = req.function_id,
            .target_tier = req.target_tier,
            .priority = req.priority,
            .epoch = req.epoch,
            .heat_score = req.heat_score,
            .bytecode_size = req.bytecode_size,
        };

        if (self.pending_len < self.pending_storage.len) {
            if (supersede_inflight) |si| {
                self.in_flight_storage[si].canceled = true;
                self.canceled_inflight_total += 1;
            }
            self.next_job_id += 1;
            self.pending_storage[self.pending_len] = new_job;
            self.pending_len += 1;
            self.enqueued_total += 1;
            return .enqueued;
        }

        // Bounded queue full: find lowest-priority victim and evict only if
        // the incoming request strictly outranks it.
        var worst_idx: usize = 0;
        for (1..self.pending_len) |i| {
            if (jobRanksHigher(self.pending_storage[worst_idx], self.pending_storage[i])) {
                worst_idx = i;
            }
        }
        if (jobRanksHigher(new_job, self.pending_storage[worst_idx])) {
            if (supersede_inflight) |si| {
                self.in_flight_storage[si].canceled = true;
                self.canceled_inflight_total += 1;
            }
            self.next_job_id += 1;
            self.pending_storage[worst_idx] = new_job;
            self.evicted_total += 1;
            self.enqueued_total += 1;
            return .evicted_lower_priority;
        }

        self.rejected_full_total += 1;
        return .rejected_full;
    }

    /// Pop the highest-priority pending job for compilation unless GC, code
    /// budget pressure, compile CPU window, in-flight limit, or shutdown pauses it.
    pub fn dequeueNext(self: *CompileQueue, budget: BudgetState) DequeueResult {
        self.acquireLock();
        defer self.releaseLock();

        if (self.shutting_down) return .shutdown;
        if (self.gc_active) return .paused_gc;
        if (budget.policy == .restricted_no_jit or budget.pressurePercent() >= self.config.pause_code_pressure_pct) {
            return .paused_budget;
        }
        if (self.config.max_compile_ns_per_window != 0 and
            self.window_compile_ns >= self.config.max_compile_ns_per_window)
        {
            return .paused_cpu_window;
        }
        if (self.in_flight_len >= self.in_flight_storage.len) return .paused_in_flight_limit;
        if (self.pending_len == 0) return .empty;

        var best_idx: usize = 0;
        for (1..self.pending_len) |i| {
            if (jobRanksHigher(self.pending_storage[i], self.pending_storage[best_idx])) {
                best_idx = i;
            }
        }

        const job = self.pending_storage[best_idx];
        self.pending_len -= 1;
        self.pending_storage[best_idx] = self.pending_storage[self.pending_len];

        for (self.in_flight_storage) |*slot| {
            if (!slot.active) {
                slot.* = .{ .active = true, .canceled = false, .job = job };
                self.in_flight_len += 1;
                return .{ .job = job };
            }
        }
        unreachable; // Guaranteed free slot by `in_flight_len < in_flight_storage.len`
    }

    /// Cooperative cancellation check polled by background compiler workers
    /// mid-compilation so stale/torn-down jobs abort early without wasting CPU.
    pub fn isJobCanceled(self: *CompileQueue, job_id: u64) bool {
        self.acquireLock();
        defer self.releaseLock();
        if (self.shutting_down) return true;
        for (self.in_flight_storage) |slot| {
            if (slot.active and slot.job.job_id == job_id) return slot.canceled;
        }
        return true;
    }

    /// Atomically finish an in-flight compilation job, charge its CPU time to
    /// the current window, and decide whether the compiled artifact is still
    /// valid to publish (`current_epoch == job.epoch` and not canceled/shutting down).
    pub fn tryCommitPublish(
        self: *CompileQueue,
        job_id: u64,
        current_epoch: u32,
        compile_elapsed_ns: u64,
    ) PublishCommitResult {
        self.acquireLock();
        defer self.releaseLock();

        self.window_compile_ns +|= compile_elapsed_ns;

        for (self.in_flight_storage) |*slot| {
            if (slot.active and slot.job.job_id == job_id) {
                const job = slot.job;
                const was_canceled = slot.canceled;
                slot.* = .{};
                self.in_flight_len -= 1;

                if (self.shutting_down) {
                    self.rejected_stale_publish_total += 1;
                    return .rejected_shutdown;
                }
                if (was_canceled) {
                    self.rejected_stale_publish_total += 1;
                    return .rejected_canceled;
                }
                if (current_epoch != job.epoch) {
                    self.rejected_stale_publish_total += 1;
                    return .rejected_stale_epoch;
                }
                self.committed_total += 1;
                return .committed;
            }
        }
        return .rejected_unknown_job;
    }

    /// Release an in-flight job that aborted early (e.g. OOM or cancellation)
    /// without attempting publication.
    pub fn abandonInFlight(self: *CompileQueue, job_id: u64, compile_elapsed_ns: u64) void {
        self.acquireLock();
        defer self.releaseLock();
        self.window_compile_ns +|= compile_elapsed_ns;
        for (self.in_flight_storage) |*slot| {
            if (slot.active and slot.job.job_id == job_id) {
                slot.* = .{};
                self.in_flight_len -= 1;
                return;
            }
        }
    }

    /// Cancel all pending and in-flight jobs for `(realm_id, function_id)` whose
    /// epoch is strictly older than `min_valid_epoch`.
    pub fn cancelFunction(self: *CompileQueue, realm_id: u64, function_id: u64, min_valid_epoch: u32) usize {
        self.acquireLock();
        defer self.releaseLock();

        var canceled: usize = 0;
        var i: usize = 0;
        while (i < self.pending_len) {
            const j = self.pending_storage[i];
            if (j.realm_id == realm_id and j.function_id == function_id and j.epoch < min_valid_epoch) {
                self.pending_len -= 1;
                self.pending_storage[i] = self.pending_storage[self.pending_len];
                self.canceled_pending_total += 1;
                canceled += 1;
            } else {
                i += 1;
            }
        }
        for (self.in_flight_storage) |*slot| {
            if (slot.active and !slot.canceled and
                slot.job.realm_id == realm_id and
                slot.job.function_id == function_id and
                slot.job.epoch < min_valid_epoch)
            {
                slot.canceled = true;
                self.canceled_inflight_total += 1;
                canceled += 1;
            }
        }
        return canceled;
    }

    /// Cancel all pending and in-flight jobs owned by a tearing-down realm.
    pub fn cancelRealm(self: *CompileQueue, realm_id: u64) usize {
        self.acquireLock();
        defer self.releaseLock();

        var canceled: usize = 0;
        var i: usize = 0;
        while (i < self.pending_len) {
            if (self.pending_storage[i].realm_id == realm_id) {
                self.pending_len -= 1;
                self.pending_storage[i] = self.pending_storage[self.pending_len];
                self.canceled_pending_total += 1;
                canceled += 1;
            } else {
                i += 1;
            }
        }
        for (self.in_flight_storage) |*slot| {
            if (slot.active and !slot.canceled and slot.job.realm_id == realm_id) {
                slot.canceled = true;
                self.canceled_inflight_total += 1;
                canceled += 1;
            }
        }
        return canceled;
    }

    /// Toggle GC-active pause gate: pauses new speculative background dequeues
    /// during precise GC without deadlocking mutators or GC helpers.
    pub fn setGcActive(self: *CompileQueue, active: bool) void {
        self.acquireLock();
        defer self.releaseLock();
        self.gc_active = active;
    }

    /// Reset the compile-time CPU budget window.
    pub fn advanceCpuWindow(self: *CompileQueue) void {
        self.acquireLock();
        defer self.releaseLock();
        self.window_compile_ns = 0;
    }

    /// Enter shutdown: drop all pending jobs, mark all in-flight jobs canceled,
    /// and refuse future enqueues/dequeues.
    pub fn beginShutdown(self: *CompileQueue) void {
        self.acquireLock();
        defer self.releaseLock();
        self.shutting_down = true;
        self.canceled_pending_total += self.pending_len;
        self.pending_len = 0;
        for (self.in_flight_storage) |*slot| {
            if (slot.active and !slot.canceled) {
                slot.canceled = true;
                self.canceled_inflight_total += 1;
            }
        }
    }

    pub fn snapshot(self: *CompileQueue) Snapshot {
        self.acquireLock();
        defer self.releaseLock();
        return .{
            .pending = self.pending_len,
            .in_flight = self.in_flight_len,
            .enqueued_total = self.enqueued_total,
            .deduplicated_total = self.deduplicated_total,
            .upgraded_total = self.upgraded_total,
            .evicted_total = self.evicted_total,
            .rejected_full_total = self.rejected_full_total,
            .rejected_pressure_total = self.rejected_pressure_total,
            .canceled_pending_total = self.canceled_pending_total,
            .canceled_inflight_total = self.canceled_inflight_total,
            .committed_total = self.committed_total,
            .rejected_stale_publish_total = self.rejected_stale_publish_total,
            .window_compile_ns = self.window_compile_ns,
            .gc_active = self.gc_active,
            .shutting_down = self.shutting_down,
        };
    }
};

// ===========================================================================
// Tests: deterministic scheduling, cancellation, backpressure & TSan stress
// ===========================================================================

test "compile_queue: bounded priority scheduling, deduplication, upgrade, and eviction (#481 / #502 / #1257)" {
    var q = try CompileQueue.init(std.testing.allocator, .{
        .max_pending = 3,
        .max_in_flight = 2,
        .max_compile_ns_per_window = 5_000_000,
    });
    defer q.deinit();

    const budget = BudgetState{};
    // Fill bounded queue (cap = 3) with low/medium priorities.
    try std.testing.expectEqual(EnqueueResult.enqueued, q.enqueue(.{
        .realm_id = 1, .function_id = 10, .target_tier = .baseline, .priority = .promote_baseline, .epoch = 0, .heat_score = 128, .bytecode_size = 64,
    }, budget));
    try std.testing.expectEqual(EnqueueResult.enqueued, q.enqueue(.{
        .realm_id = 1, .function_id = 11, .target_tier = .optimizer, .priority = .promote_optimizer, .epoch = 0, .heat_score = 1024, .bytecode_size = 64,
    }, budget));
    try std.testing.expectEqual(EnqueueResult.enqueued, q.enqueue(.{
        .realm_id = 1, .function_id = 12, .target_tier = .baseline, .priority = .promote_baseline, .epoch = 0, .heat_score = 256, .bytecode_size = 64,
    }, budget));

    // Duplicate exact request deduplicates.
    try std.testing.expectEqual(EnqueueResult.deduplicated, q.enqueue(.{
        .realm_id = 1, .function_id = 11, .target_tier = .optimizer, .priority = .promote_optimizer, .epoch = 0, .heat_score = 1024, .bytecode_size = 64,
    }, budget));

    // Upgrade fn 11 from promote_optimizer -> osr_optimizer in place!
    try std.testing.expectEqual(EnqueueResult.upgraded_existing, q.enqueue(.{
        .realm_id = 1, .function_id = 11, .target_tier = .optimizer, .priority = .osr_optimizer, .epoch = 0, .heat_score = 4096, .bytecode_size = 64,
    }, budget));

    // Colder request when full is rejected; hotter OSR request evicts coldest fn 10!
    try std.testing.expectEqual(EnqueueResult.rejected_full, q.enqueue(.{
        .realm_id = 1, .function_id = 99, .target_tier = .baseline, .priority = .promote_baseline, .epoch = 0, .heat_score = 64, .bytecode_size = 64,
    }, budget));
    try std.testing.expectEqual(EnqueueResult.evicted_lower_priority, q.enqueue(.{
        .realm_id = 1, .function_id = 20, .target_tier = .baseline, .priority = .osr_baseline, .epoch = 0, .heat_score = 512, .bytecode_size = 64,
    }, budget));

    // Dequeue order MUST be: fn 11 (osr_optimizer) > fn 20 (osr_baseline) > fn 12 (promote_baseline).
    const j1 = q.dequeueNext(budget).job;
    try std.testing.expectEqual(@as(u64, 11), j1.function_id);
    try std.testing.expectEqual(Priority.osr_optimizer, j1.priority);

    const j2 = q.dequeueNext(budget).job;
    try std.testing.expectEqual(@as(u64, 20), j2.function_id);

    // max_in_flight = 2 reached -> pauses until one finishes!
    try std.testing.expectEqual(DequeueResult.paused_in_flight_limit, q.dequeueNext(budget));

    // Commit j1 with 6ms > 5ms CPU window -> next dequeue pauses on CPU window!
    try std.testing.expectEqual(PublishCommitResult.committed, q.tryCommitPublish(j1.job_id, 0, 6_000_000));
    try std.testing.expectEqual(DequeueResult.paused_cpu_window, q.dequeueNext(budget));

    // Advance CPU window -> fn 12 dequeues cleanly!
    q.advanceCpuWindow();
    const j3 = q.dequeueNext(budget).job;
    try std.testing.expectEqual(@as(u64, 12), j3.function_id);

    try std.testing.expectEqual(PublishCommitResult.committed, q.tryCommitPublish(j2.job_id, 0, 100_000));
    try std.testing.expectEqual(PublishCommitResult.committed, q.tryCommitPublish(j3.job_id, 0, 100_000));
    try std.testing.expectEqual(DequeueResult.empty, q.dequeueNext(budget));
}

test "compile_queue: stale-epoch cancellation, realm teardown, GC pause, and code-budget backpressure (#502 / #480 / #1257)" {
    var q = try CompileQueue.init(std.testing.allocator, .{ .max_pending = 16, .max_in_flight = 4, .pause_code_pressure_pct = 90 });
    defer q.deinit();
    const budget = BudgetState{};

    _ = q.enqueue(.{ .realm_id = 1, .function_id = 1, .target_tier = .optimizer, .priority = .osr_optimizer, .epoch = 1, .heat_score = 2000, .bytecode_size = 64 }, budget);
    _ = q.enqueue(.{ .realm_id = 1, .function_id = 2, .target_tier = .baseline, .priority = .promote_baseline, .epoch = 1, .heat_score = 200, .bytecode_size = 64 }, budget);
    _ = q.enqueue(.{ .realm_id = 2, .function_id = 3, .target_tier = .optimizer, .priority = .promote_optimizer, .epoch = 1, .heat_score = 1500, .bytecode_size = 64 }, budget);

    // GC active pauses dequeue cleanly without losing pending jobs!
    q.setGcActive(true);
    try std.testing.expectEqual(DequeueResult.paused_gc, q.dequeueNext(budget));
    q.setGcActive(false);

    // Code pressure >= 90% pauses dequeue cleanly!
    try std.testing.expectEqual(DequeueResult.paused_budget, q.dequeueNext(.{ .live_code_bytes = 92, .max_code_bytes = 100 }));
    try std.testing.expectEqual(DequeueResult.paused_budget, q.dequeueNext(.{ .policy = .restricted_no_jit }));

    // Pop fn 1 (in-flight), then invalidate its epoch -> isJobCanceled() turns true AND publish rejects!
    const j1 = q.dequeueNext(budget).job;
    try std.testing.expect(!q.isJobCanceled(j1.job_id));
    try std.testing.expectEqual(@as(usize, 1), q.cancelFunction(1, 1, 2));
    try std.testing.expect(q.isJobCanceled(j1.job_id));
    try std.testing.expectEqual(PublishCommitResult.rejected_canceled, q.tryCommitPublish(j1.job_id, 1, 50_000));

    // Pop realm 2's job and tear down realm 2 -> late publish rejected!
    const j3 = q.dequeueNext(budget).job;
    try std.testing.expectEqual(@as(usize, 1), q.cancelRealm(2));
    try std.testing.expectEqual(PublishCommitResult.rejected_canceled, q.tryCommitPublish(j3.job_id, 1, 50_000));

    // Pop fn 2, advance epoch externally without explicit cancel -> epoch fence still rejects publish!
    const j2 = q.dequeueNext(budget).job;
    try std.testing.expectEqual(PublishCommitResult.rejected_stale_epoch, q.tryCommitPublish(j2.job_id, 2, 50_000));

    // Shutdown cancels everything and rejects new enqueues.
    q.beginShutdown();
    try std.testing.expectEqual(EnqueueResult.rejected_shutdown, q.enqueue(.{
        .realm_id = 1, .function_id = 5, .target_tier = .baseline, .priority = .osr_baseline, .epoch = 0, .heat_score = 9999, .bytecode_size = 64,
    }, budget));
    try std.testing.expectEqual(DequeueResult.shutdown, q.dequeueNext(budget));
}

test "compile_queue: 4-thread concurrent mutators, invalidators, GC pauses, and compilers are TSan-clean (#481 / #502 / #1257)" {
    const num_funcs = 8;
    var profiles: [num_funcs]tier_policy.SharedFunctionProfile = undefined;
    for (&profiles) |*p| p.* = tier_policy.SharedFunctionProfile.init(128);

    var queue = try CompileQueue.init(std.testing.allocator, .{
        .max_pending = 16,
        .max_in_flight = 2,
        .max_compile_ns_per_window = 0,
    });
    defer queue.deinit();

    const Shared = struct {
        profiles: []tier_policy.SharedFunctionProfile,
        queue: *CompileQueue,
        stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        commits: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
        stale_rejects: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    };
    var shared = Shared{ .profiles = &profiles, .queue = &queue };

    const Mutator = struct {
        fn run(s: *Shared, tid: usize) void {
            const cfg = tier_policy.Config{};
            const budget = BudgetState{};
            for (0..400) |iter| {
                const fn_idx = (iter + tid * 3) % s.profiles.len;
                const prof = &s.profiles[fn_idx];
                const d = if (iter % 4 == 0)
                    prof.onLoopBackedges(32, cfg, budget)
                else
                    prof.onEntry(cfg, budget);
                if (Priority.fromDecision(d)) |prio| {
                    const target: Tier = if (prio == .osr_optimizer or prio == .promote_optimizer) .optimizer else .baseline;
                    _ = s.queue.enqueue(.{
                        .realm_id = 1,
                        .function_id = fn_idx,
                        .target_tier = target,
                        .priority = prio,
                        .epoch = prof.epoch(),
                        .heat_score = @intCast(iter * 16 + 1),
                        .bytecode_size = 128,
                    }, budget);
                }
                if (iter % 37 == 0) {
                    _ = prof.recordFailure(.optimizer, .shape_invalidation, cfg);
                    _ = s.queue.cancelFunction(1, fn_idx, prof.epoch());
                    _ = prof.noteEvidenceChange();
                }
                if (iter % 53 == 0) {
                    s.queue.setGcActive(true);
                    std.Thread.yield() catch {};
                    s.queue.setGcActive(false);
                }
            }
        }
    };

    const Compiler = struct {
        fn run(s: *Shared) void {
            const budget = BudgetState{};
            while (!s.stop.load(.acquire)) {
                switch (s.queue.dequeueNext(budget)) {
                    .job => |job| {
                        const prof = &s.profiles[@intCast(job.function_id)];
                        if (s.queue.isJobCanceled(job.job_id)) {
                            s.queue.abandonInFlight(job.job_id, 1000);
                            continue;
                        }
                        const cur_ep = prof.epoch();
                        const res = s.queue.tryCommitPublish(job.job_id, cur_ep, 2000);
                        if (res == .committed) {
                            _ = prof.tryCommitTierPromotion(job.target_tier, job.epoch);
                            _ = s.commits.fetchAdd(1, .monotonic);
                        } else {
                            _ = s.stale_rejects.fetchAdd(1, .monotonic);
                        }
                    },
                    else => std.Thread.yield() catch {},
                }
            }
        }
    };

    var c0 = try std.Thread.spawn(.{}, Compiler.run, .{&shared});
    var c1 = try std.Thread.spawn(.{}, Compiler.run, .{&shared});
    var m0 = try std.Thread.spawn(.{}, Mutator.run, .{ &shared, 0 });
    var m1 = try std.Thread.spawn(.{}, Mutator.run, .{ &shared, 1 });

    m0.join();
    m1.join();
    shared.stop.store(true, .release);
    queue.beginShutdown();
    c0.join();
    c1.join();

    const snap = queue.snapshot();
    try std.testing.expectEqual(@as(usize, 0), snap.pending);
    try std.testing.expectEqual(@as(usize, 0), snap.in_flight);
    try std.testing.expect(snap.enqueued_total > 0);
}
