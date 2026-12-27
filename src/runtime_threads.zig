//! Typed creation boundary for every OS thread the production engine owns.
//!
//! The boundary owns admission, lifecycle telemetry, and runnable/blocked
//! state. A process-wide slot budget bounds how many typed threads may be
//! runnable at once; blocked threads release their slot and reacquire one
//! before resuming.

const std = @import("std");
const engine_io = @import("engine_io.zig");

pub const Kind = enum {
    test262_agent,
    concurrent_gc_marker,
    javascript_thread,
    script_worker,
    module_worker,
    execution_watchdog,
};

pub const kind_count = std.meta.fieldNames(Kind).len;

pub const Priority = enum {
    safety,
    foreground,
    background,
};

pub const priority_count = std.meta.fieldNames(Priority).len;
pub const priority_weights: [priority_count]u64 = .{ 4, 2, 1 };

pub const InternalWorkKind = enum {
    native_compilation,
    wasm_compilation,
};

pub const internal_work_kind_count = std.meta.fieldNames(InternalWorkKind).len;

/// Temporary runtime allocation domains that may overlap across independent
/// Contexts and host threads. Long-lived heap cells, decoded Wasm modules, and
/// published native artifacts retain their existing owners and never enter
/// this budget.
pub const ScratchKind = enum {
    gc_auxiliary,
    native_compilation,
    wasm_compilation,
};

pub const scratch_kind_count = std.meta.fieldNames(ScratchKind).len;

const priority_schedule = [_]Priority{
    .safety,
    .safety,
    .safety,
    .safety,
    .foreground,
    .foreground,
    .background,
};

fn priorityFor(kind: Kind) Priority {
    return switch (kind) {
        .concurrent_gc_marker, .execution_watchdog => .safety,
        .javascript_thread, .test262_agent => .foreground,
        .script_worker, .module_worker => .background,
    };
}

const Counters = struct {
    admission_lock: std.atomic.Mutex = .unlocked,
    attempts: std.atomic.Value(u64) = .init(0),
    starts: std.atomic.Value(u64) = .init(0),
    completions: std.atomic.Value(u64) = .init(0),
    spawn_failures: std.atomic.Value(u64) = .init(0),
    admission_rejections: std.atomic.Value(u64) = .init(0),
    in_flight_attempts: std.atomic.Value(u64) = .init(0),
    admitted_threads: std.atomic.Value(u64) = .init(0),
    admitted_stack_bytes: std.atomic.Value(u64) = .init(0),
    max_threads: std.atomic.Value(u64) = .init(std.math.maxInt(u64)),
    max_configured_stack_bytes: std.atomic.Value(u64) = .init(std.math.maxInt(u64)),
    live: std.atomic.Value(u64) = .init(0),
    peak_live: std.atomic.Value(u64) = .init(0),
    runnable: std.atomic.Value(u64) = .init(0),
    peak_runnable: std.atomic.Value(u64) = .init(0),
    blocked: std.atomic.Value(u64) = .init(0),
    peak_blocked: std.atomic.Value(u64) = .init(0),
    block_transitions: std.atomic.Value(u64) = .init(0),
    runnable_transitions: std.atomic.Value(u64) = .init(0),
    start_cancellations: std.atomic.Value(u64) = .init(0),
    configured_stack_bytes: std.atomic.Value(u64) = .init(0),
    peak_configured_stack_bytes: std.atomic.Value(u64) = .init(0),
};

var counters: [kind_count]Counters align(std.atomic.cache_line) = @splat(.{});
var mutation_writers: std.atomic.Value(u64) align(std.atomic.cache_line) = .init(0);
var mutation_generation: std.atomic.Value(u64) align(std.atomic.cache_line) = .init(0);

const SlotWaiter = struct {
    kind: Kind,
    priority: Priority,
    stack_bytes: usize = 0,
    ticket: u64,
    cond: std.Io.Condition = .init,
    previous: ?*SlotWaiter = null,
    next: ?*SlotWaiter = null,
    cancellation: ?*StartCancellation = null,
    disposition: enum { pending, granted, canceled } = .pending,
};

/// Caller-owned cancellation edge for a typed thread that may still be
/// waiting to enter the runnable scheduler. The handle must outlive the joined
/// OS thread and may be canceled repeatedly.
pub const StartCancellation = struct {
    canceled: bool = false,
    waiter: ?*SlotWaiter = null,

    /// Cancel a pre-entry waiter. Returns true only when this call removed the
    /// thread from the scheduler queue; a concurrently granted/running thread
    /// observes its owner's ordinary stop signal instead.
    pub fn cancel(self: *StartCancellation) bool {
        const io = engine_io.get();
        coordinator.mutex.lockUncancelable(io);
        defer coordinator.mutex.unlock(io);
        self.canceled = true;
        const waiter = self.waiter orelse return false;
        cancelSlotWaiterLocked(waiter, io);
        return true;
    }
};

const WorkAdmission = enum {
    typed_slot_reuse,
    nested_reuse,
    host_reserved,
    general_slot,
};

const WorkWaiter = struct {
    kind: InternalWorkKind,
    ticket: u64,
    wait_started_ns: i96,
    cond: std.Io.Condition = .init,
    next: ?*WorkWaiter = null,
    granted: ?WorkAdmission = null,
};

const WorkCounters = struct {
    requests: std.atomic.Value(u64) = .init(0),
    starts: std.atomic.Value(u64) = .init(0),
    completions: std.atomic.Value(u64) = .init(0),
    active: std.atomic.Value(u64) = .init(0),
    peak_active: std.atomic.Value(u64) = .init(0),
    typed_slot_reuses: std.atomic.Value(u64) = .init(0),
    nested_reuses: std.atomic.Value(u64) = .init(0),
    host_reserved_admissions: std.atomic.Value(u64) = .init(0),
    general_slot_admissions: std.atomic.Value(u64) = .init(0),
    waiters: std.atomic.Value(u64) = .init(0),
    peak_waiters: std.atomic.Value(u64) = .init(0),
    waits: std.atomic.Value(u64) = .init(0),
    wait_ns: std.atomic.Value(u64) = .init(0),
    wait_ns_max: std.atomic.Value(u64) = .init(0),
    last_grant_ticket: std.atomic.Value(u64) = .init(0),
};

var work_counters: [internal_work_kind_count]WorkCounters = @splat(.{});

const ScratchCounters = struct {
    requests: std.atomic.Value(u64) = .init(0),
    requested_bytes: std.atomic.Value(u64) = .init(0),
    admissions: std.atomic.Value(u64) = .init(0),
    admitted_bytes: std.atomic.Value(u64) = .init(0),
    policy_rejections: std.atomic.Value(u64) = .init(0),
    rejected_bytes: std.atomic.Value(u64) = .init(0),
    allocator_failures: std.atomic.Value(u64) = .init(0),
    rollback_bytes: std.atomic.Value(u64) = .init(0),
    releases: std.atomic.Value(u64) = .init(0),
    released_bytes: std.atomic.Value(u64) = .init(0),
    current_bytes: std.atomic.Value(u64) = .init(0),
    peak_bytes: std.atomic.Value(u64) = .init(0),
    max_bytes: std.atomic.Value(u64) = .init(std.math.maxInt(u64)),
};

const ScratchCoordinator = struct {
    admission_lock: std.atomic.Mutex = .unlocked,
    max_total_bytes: std.atomic.Value(u64) = .init(std.math.maxInt(u64)),
    current_bytes: std.atomic.Value(u64) = .init(0),
    peak_bytes: std.atomic.Value(u64) = .init(0),
};

var scratch_counters: [scratch_kind_count]ScratchCounters = @splat(.{});
var scratch_coordinator: ScratchCoordinator = .{};

const PriorityCounters = struct {
    waiters: std.atomic.Value(u64) = .init(0),
    peak_waiters: std.atomic.Value(u64) = .init(0),
    grants: std.atomic.Value(u64) = .init(0),
    cancellations: std.atomic.Value(u64) = .init(0),
    last_grant_ticket: std.atomic.Value(u64) = .init(0),
};

const Coordinator = struct {
    mutex: std.Io.Mutex = .init,
    initialized: std.atomic.Value(bool) = .init(false),
    automatic: std.atomic.Value(bool) = .init(true),
    host_logical_cpus: std.atomic.Value(u64) = .init(1),
    automatic_host_reservation: std.atomic.Value(u64) = .init(0),
    configured_max_runnable_threads: std.atomic.Value(u64) = .init(0),
    effective_max_runnable_threads: std.atomic.Value(u64) = .init(1),
    active_slots: std.atomic.Value(u64) = .init(0),
    peak_active_slots: std.atomic.Value(u64) = .init(0),
    internal_work_general_active: std.atomic.Value(u64) = .init(0),
    peak_internal_work_general_active: std.atomic.Value(u64) = .init(0),
    host_work_reserved_active: std.atomic.Value(u64) = .init(0),
    peak_host_work_reserved_active: std.atomic.Value(u64) = .init(0),
    slot_waiters: std.atomic.Value(u64) = .init(0),
    peak_slot_waiters: std.atomic.Value(u64) = .init(0),
    slot_waits: std.atomic.Value(u64) = .init(0),
    priority: [priority_count]PriorityCounters = @splat(.{}),
    wait_heads: [priority_count]?*SlotWaiter = @splat(null),
    wait_tails: [priority_count]?*SlotWaiter = @splat(null),
    work_head: ?*WorkWaiter = null,
    work_tail: ?*WorkWaiter = null,
    next_ticket: u64 = 0,
    schedule_cursor: usize = 0,
};

var coordinator: Coordinator = .{};

pub const ResourceSnapshot = struct {
    attempts: u64,
    starts: u64,
    completions: u64,
    spawn_failures: u64,
    admission_rejections: u64,
    in_flight_attempts: u64,
    admitted_threads: u64,
    admitted_stack_bytes: u64,
    max_threads: u64,
    max_configured_stack_bytes: u64,
    live: u64,
    peak_live: u64,
    runnable: u64,
    peak_runnable: u64,
    blocked: u64,
    peak_blocked: u64,
    block_transitions: u64,
    runnable_transitions: u64,
    start_cancellations: u64,
    configured_stack_bytes: u64,
    peak_configured_stack_bytes: u64,
};

pub const Limits = struct {
    max_threads: u64 = std.math.maxInt(u64),
    max_configured_stack_bytes: u64 = std.math.maxInt(u64),
};

pub const SchedulerLimits = struct {
    /// `null` derives a finite limit from host capacity. Numeric values are
    /// exact: zero pauses entry/resume and `maxInt(u64)` is explicit unlimited.
    max_runnable_threads: ?u64 = null,
};

pub const SchedulerPolicy = enum { automatic, fixed };

pub const PrioritySnapshot = struct {
    weight: u64,
    waiters: u64,
    peak_waiters: u64,
    grants: u64,
    cancellations: u64,
    last_grant_ticket: u64,
};

pub const InternalWorkSnapshot = struct {
    priority: Priority,
    requests: u64,
    starts: u64,
    completions: u64,
    active: u64,
    peak_active: u64,
    typed_slot_reuses: u64,
    nested_reuses: u64,
    host_reserved_admissions: u64,
    general_slot_admissions: u64,
    waiters: u64,
    peak_waiters: u64,
    waits: u64,
    wait_ns: u64,
    wait_ns_max: u64,
    last_grant_ticket: u64,
};

pub const ScratchDomainSnapshot = struct {
    requests: u64,
    requested_bytes: u64,
    admissions: u64,
    admitted_bytes: u64,
    policy_rejections: u64,
    rejected_bytes: u64,
    allocator_failures: u64,
    rollback_bytes: u64,
    releases: u64,
    released_bytes: u64,
    current_bytes: u64,
    peak_bytes: u64,
    max_bytes: u64,
};

pub const ScratchSnapshot = struct {
    max_total_bytes: u64,
    current_bytes: u64,
    peak_bytes: u64,
    domains: [scratch_kind_count]ScratchDomainSnapshot,

    pub fn domain(self: *const ScratchSnapshot, kind: ScratchKind) ScratchDomainSnapshot {
        return self.domains[@backingInt(kind)];
    }

    pub fn domainCurrentTotal(self: *const ScratchSnapshot) u64 {
        var total: u64 = 0;
        for (self.domains) |domain_state| total += domain_state.current_bytes;
        return total;
    }
};

pub const ScratchLimits = struct {
    max_total_bytes: u64 = std.math.maxInt(u64),
    max_domain_bytes: [scratch_kind_count]u64 = @splat(std.math.maxInt(u64)),
};

pub const SchedulerSnapshot = struct {
    policy: SchedulerPolicy,
    host_logical_cpus: u64,
    automatic_host_reservation: u64,
    configured_max_runnable_threads: ?u64,
    effective_max_runnable_threads: u64,
    active_slots: u64,
    peak_active_slots: u64,
    internal_work_general_active: u64,
    peak_internal_work_general_active: u64,
    host_work_reserved_active: u64,
    peak_host_work_reserved_active: u64,
    slot_waiters: u64,
    peak_slot_waiters: u64,
    slot_waits: u64,
    priorities: [priority_count]PrioritySnapshot,

    pub fn priority(self: *const SchedulerSnapshot, value: Priority) PrioritySnapshot {
        return self.priorities[@backingInt(value)];
    }
};

pub const Snapshot = struct {
    schema_version: u32 = 9,
    generation: u64,
    scheduler: SchedulerSnapshot,
    resources: [kind_count]ResourceSnapshot,
    internal_work: [internal_work_kind_count]InternalWorkSnapshot,
    scratch: ScratchSnapshot,

    pub fn resource(self: *const Snapshot, kind: Kind) ResourceSnapshot {
        return self.resources[@backingInt(kind)];
    }

    pub fn runnableTotal(self: *const Snapshot) u64 {
        var total: u64 = 0;
        for (self.resources) |resource_state| total += resource_state.runnable;
        return total;
    }

    pub fn work(self: *const Snapshot, kind: InternalWorkKind) InternalWorkSnapshot {
        return self.internal_work[@backingInt(kind)];
    }

    pub fn scheduledGeneralTotal(self: *const Snapshot) u64 {
        return self.runnableTotal() + self.scheduler.internal_work_general_active;
    }

    pub fn scheduledCpuTotal(self: *const Snapshot) u64 {
        return self.scheduledGeneralTotal() + self.scheduler.host_work_reserved_active;
    }
};

const ThreadState = struct {
    kind: Kind,
    blocking_depth: usize = 0,
};

threadlocal var current_thread: ?ThreadState = null;
threadlocal var internal_work_depth: usize = 0;

var scratch_generation = std.atomic.Value(u64).init(0);
var scratch_writers = std.atomic.Value(u32).init(0);

fn beginMutation() void {
    _ = mutation_writers.fetchAdd(1, .seq_cst);
}

fn finishMutation() void {
    _ = mutation_generation.fetchAdd(1, .seq_cst);
    const previous = mutation_writers.fetchSub(1, .seq_cst);
    std.debug.assert(previous > 0);
}

fn beginScratchMutation() void {
    _ = scratch_writers.fetchAdd(1, .seq_cst);
}

fn finishScratchMutation() void {
    _ = scratch_generation.fetchAdd(1, .seq_cst);
    const previous = scratch_writers.fetchSub(1, .seq_cst);
    std.debug.assert(previous > 0);
}

fn recordPeak(value: *std.atomic.Value(u64), candidate: u64) void {
    var peak = value.load(.monotonic);
    while (candidate > peak) {
        if (value.cmpxchgWeak(peak, candidate, .monotonic, .monotonic)) |observed| {
            peak = observed;
        } else break;
    }
}

fn lockScratchAdmission() void {
    var spins: usize = 0;
    while (!scratch_coordinator.admission_lock.tryLock()) : (spins += 1) {
        if ((spins & 0x3f) == 0x3f) std.Thread.yield() catch {} else std.atomic.spinLoopHint();
    }
}

fn scratchState(kind: ScratchKind) *ScratchCounters {
    return &scratch_counters[@backingInt(kind)];
}

fn tryReserveScratch(kind: ScratchKind, bytes: usize) bool {
    const amount = std.math.cast(u64, bytes) orelse return false;
    lockScratchAdmission();
    defer scratch_coordinator.admission_lock.unlock();
    beginScratchMutation();
    defer finishScratchMutation();

    const state = scratchState(kind);
    _ = state.requests.fetchAdd(1, .monotonic);
    _ = state.requested_bytes.fetchAdd(amount, .monotonic);
    const domain_current = state.current_bytes.load(.monotonic);
    const total_current = scratch_coordinator.current_bytes.load(.monotonic);
    const domain_max = state.max_bytes.load(.monotonic);
    const total_max = scratch_coordinator.max_total_bytes.load(.monotonic);
    if (domain_current > domain_max or amount > domain_max - domain_current or
        total_current > total_max or amount > total_max - total_current)
    {
        _ = state.policy_rejections.fetchAdd(1, .monotonic);
        _ = state.rejected_bytes.fetchAdd(amount, .monotonic);
        return false;
    }

    _ = state.admissions.fetchAdd(1, .monotonic);
    _ = state.admitted_bytes.fetchAdd(amount, .monotonic);
    const domain_after = state.current_bytes.fetchAdd(amount, .monotonic) + amount;
    const total_after = scratch_coordinator.current_bytes.fetchAdd(amount, .monotonic) + amount;
    recordPeak(&state.peak_bytes, domain_after);
    recordPeak(&scratch_coordinator.peak_bytes, total_after);
    return true;
}

fn rollbackScratch(kind: ScratchKind, bytes: usize) void {
    const amount: u64 = @intCast(bytes);
    lockScratchAdmission();
    defer scratch_coordinator.admission_lock.unlock();
    beginScratchMutation();
    defer finishScratchMutation();
    const state = scratchState(kind);
    const domain_before = state.current_bytes.fetchSub(amount, .monotonic);
    const total_before = scratch_coordinator.current_bytes.fetchSub(amount, .monotonic);
    std.debug.assert(domain_before >= amount and total_before >= amount);
    _ = state.allocator_failures.fetchAdd(1, .monotonic);
    _ = state.rollback_bytes.fetchAdd(amount, .monotonic);
}

fn releaseScratch(kind: ScratchKind, bytes: usize) void {
    const amount: u64 = @intCast(bytes);
    lockScratchAdmission();
    defer scratch_coordinator.admission_lock.unlock();
    beginScratchMutation();
    defer finishScratchMutation();
    const state = scratchState(kind);
    const domain_before = state.current_bytes.fetchSub(amount, .monotonic);
    const total_before = scratch_coordinator.current_bytes.fetchSub(amount, .monotonic);
    std.debug.assert(domain_before >= amount and total_before >= amount);
    _ = state.releases.fetchAdd(1, .monotonic);
    _ = state.released_bytes.fetchAdd(amount, .monotonic);
}

/// Allocator wrapper for one temporary runtime domain. The wrapper itself is
/// caller-owned and must stay at a stable address until every returned byte is
/// freed. `deinit` asserts the exact zero-balance lifetime contract.
pub const ScratchAllocator = struct {
    inner: std.mem.Allocator,
    kind: ScratchKind,
    owned_bytes: std.atomic.Value(u64) = .init(0),

    pub fn init(kind: ScratchKind, inner: std.mem.Allocator) ScratchAllocator {
        return .{ .inner = inner, .kind = kind };
    }

    pub fn allocator(self: *ScratchAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    pub fn currentBytes(self: *const ScratchAllocator) u64 {
        return self.owned_bytes.load(.acquire);
    }

    pub fn deinit(self: *ScratchAllocator) void {
        std.debug.assert(self.currentBytes() == 0);
    }

    fn admit(self: *ScratchAllocator, bytes: usize) bool {
        if (!tryReserveScratch(self.kind, bytes)) return false;
        _ = self.owned_bytes.fetchAdd(@intCast(bytes), .monotonic);
        return true;
    }

    fn rollback(self: *ScratchAllocator, bytes: usize) void {
        const amount: u64 = @intCast(bytes);
        const before = self.owned_bytes.fetchSub(amount, .monotonic);
        std.debug.assert(before >= amount);
        rollbackScratch(self.kind, bytes);
    }

    fn release(self: *ScratchAllocator, bytes: usize) void {
        const amount: u64 = @intCast(bytes);
        const before = self.owned_bytes.fetchSub(amount, .monotonic);
        std.debug.assert(before >= amount);
        releaseScratch(self.kind, bytes);
    }

    fn allocFn(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *ScratchAllocator = @ptrCast(@alignCast(ctx));
        if (!self.admit(len)) return null;
        return self.inner.rawAlloc(len, alignment, ret_addr) orelse {
            self.rollback(len);
            return null;
        };
    }

    fn resizeFn(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *ScratchAllocator = @ptrCast(@alignCast(ctx));
        if (new_len > mem.len) {
            const growth = new_len - mem.len;
            if (!self.admit(growth)) return false;
            if (!self.inner.rawResize(mem, alignment, new_len, ret_addr)) {
                self.rollback(growth);
                return false;
            }
        } else {
            if (!self.inner.rawResize(mem, alignment, new_len, ret_addr)) return false;
            if (new_len < mem.len) self.release(mem.len - new_len);
        }
        return true;
    }

    fn remapFn(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *ScratchAllocator = @ptrCast(@alignCast(ctx));
        if (new_len > mem.len) {
            const growth = new_len - mem.len;
            if (!self.admit(growth)) return null;
            return self.inner.rawRemap(mem, alignment, new_len, ret_addr) orelse {
                self.rollback(growth);
                return null;
            };
        }
        const result = self.inner.rawRemap(mem, alignment, new_len, ret_addr) orelse return null;
        if (new_len < mem.len) self.release(mem.len - new_len);
        return result;
    }

    fn freeFn(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *ScratchAllocator = @ptrCast(@alignCast(ctx));
        self.inner.rawFree(mem, alignment, ret_addr);
        self.release(mem.len);
    }

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = allocFn,
        .resize = resizeFn,
        .remap = remapFn,
        .free = freeFn,
    };
};

fn workState(kind: InternalWorkKind) *WorkCounters {
    return &work_counters[@backingInt(kind)];
}

fn recordWorkRequest(kind: InternalWorkKind) void {
    _ = workState(kind).requests.fetchAdd(1, .monotonic);
}

fn recordWorkStart(kind: InternalWorkKind, admission: WorkAdmission) void {
    const state = workState(kind);
    _ = state.starts.fetchAdd(1, .monotonic);
    const active = state.active.fetchAdd(1, .monotonic) + 1;
    recordPeak(&state.peak_active, active);
    switch (admission) {
        .typed_slot_reuse => _ = state.typed_slot_reuses.fetchAdd(1, .monotonic),
        .nested_reuse => _ = state.nested_reuses.fetchAdd(1, .monotonic),
        .host_reserved => _ = state.host_reserved_admissions.fetchAdd(1, .monotonic),
        .general_slot => _ = state.general_slot_admissions.fetchAdd(1, .monotonic),
    }
}

fn recordWorkCompletion(kind: InternalWorkKind) void {
    const state = workState(kind);
    _ = state.completions.fetchAdd(1, .monotonic);
    const active = state.active.fetchSub(1, .monotonic);
    std.debug.assert(active > 0);
}

fn beginWorkWaitState(kind: InternalWorkKind) void {
    const state = workState(kind);
    const waiters = state.waiters.fetchAdd(1, .monotonic) + 1;
    recordPeak(&state.peak_waiters, waiters);
    _ = state.waits.fetchAdd(1, .monotonic);
}

fn finishWorkWaitState(kind: InternalWorkKind, ticket: u64, elapsed_ns: u64, admission: WorkAdmission) void {
    const state = workState(kind);
    const waiters = state.waiters.fetchSub(1, .monotonic);
    std.debug.assert(waiters > 0);
    _ = state.wait_ns.fetchAdd(elapsed_ns, .monotonic);
    recordPeak(&state.wait_ns_max, elapsed_ns);
    const previous_ticket = state.last_grant_ticket.swap(ticket, .monotonic);
    std.debug.assert(ticket > previous_ticket);
    recordWorkStart(kind, admission);
}

fn lockAdmission(state: *Counters) void {
    var spins: usize = 0;
    while (!state.admission_lock.tryLock()) : (spins += 1) {
        if ((spins & 0x3f) == 0x3f) std.Thread.yield() catch {} else std.atomic.spinLoopHint();
    }
}

fn tryAdmit(kind: Kind, stack_bytes: usize) bool {
    const state = &counters[@backingInt(kind)];
    lockAdmission(state);
    defer state.admission_lock.unlock();
    beginMutation();
    defer finishMutation();
    _ = state.attempts.fetchAdd(1, .monotonic);
    const admitted_threads = state.admitted_threads.load(.monotonic);
    const admitted_stack = state.admitted_stack_bytes.load(.monotonic);
    const max_threads = state.max_threads.load(.monotonic);
    const max_stack = state.max_configured_stack_bytes.load(.monotonic);
    const stack: u64 = @intCast(stack_bytes);
    if (admitted_threads >= max_threads or admitted_stack > max_stack or stack > max_stack - admitted_stack) {
        _ = state.admission_rejections.fetchAdd(1, .monotonic);
        return false;
    }
    _ = state.admitted_threads.fetchAdd(1, .monotonic);
    _ = state.admitted_stack_bytes.fetchAdd(stack, .monotonic);
    _ = state.in_flight_attempts.fetchAdd(1, .monotonic);
    return true;
}

fn recordStartState(kind: Kind, stack_bytes: usize, runnable_state: bool) void {
    const state = &counters[@backingInt(kind)];
    const pending = state.in_flight_attempts.fetchSub(1, .monotonic);
    std.debug.assert(pending > 0);
    _ = state.starts.fetchAdd(1, .monotonic);
    const live = state.live.fetchAdd(1, .monotonic) + 1;
    recordPeak(&state.peak_live, live);
    if (runnable_state) {
        const runnable = state.runnable.fetchAdd(1, .monotonic) + 1;
        recordPeak(&state.peak_runnable, runnable);
    } else {
        const blocked = state.blocked.fetchAdd(1, .monotonic) + 1;
        recordPeak(&state.peak_blocked, blocked);
        _ = state.block_transitions.fetchAdd(1, .monotonic);
    }
    const stack = state.configured_stack_bytes.fetchAdd(stack_bytes, .monotonic) + stack_bytes;
    recordPeak(&state.peak_configured_stack_bytes, stack);
}

fn releaseAdmission(state: *Counters, stack_bytes: usize) void {
    const admitted = state.admitted_threads.fetchSub(1, .monotonic);
    const stack = state.admitted_stack_bytes.fetchSub(stack_bytes, .monotonic);
    std.debug.assert(admitted > 0 and stack >= stack_bytes);
}

fn recordFailure(kind: Kind, stack_bytes: usize) void {
    beginMutation();
    defer finishMutation();
    const state = &counters[@backingInt(kind)];
    const pending = state.in_flight_attempts.fetchSub(1, .monotonic);
    std.debug.assert(pending > 0);
    _ = state.spawn_failures.fetchAdd(1, .monotonic);
    releaseAdmission(state, stack_bytes);
}

fn recordCompletionState(kind: Kind, stack_bytes: usize) void {
    const state = &counters[@backingInt(kind)];
    _ = state.completions.fetchAdd(1, .monotonic);
    const live = state.live.fetchSub(1, .monotonic);
    const runnable = state.runnable.fetchSub(1, .monotonic);
    const stack = state.configured_stack_bytes.fetchSub(stack_bytes, .monotonic);
    std.debug.assert(live > 0 and runnable > 0 and stack >= stack_bytes);
    releaseAdmission(state, stack_bytes);
}

fn recordBlockedState(kind: Kind) void {
    const state = &counters[@backingInt(kind)];
    const runnable = state.runnable.fetchSub(1, .monotonic);
    std.debug.assert(runnable > 0);
    const blocked = state.blocked.fetchAdd(1, .monotonic) + 1;
    recordPeak(&state.peak_blocked, blocked);
    _ = state.block_transitions.fetchAdd(1, .monotonic);
}

fn recordRunnableState(kind: Kind) void {
    const state = &counters[@backingInt(kind)];
    const blocked = state.blocked.fetchSub(1, .monotonic);
    std.debug.assert(blocked > 0);
    const runnable = state.runnable.fetchAdd(1, .monotonic) + 1;
    recordPeak(&state.peak_runnable, runnable);
    _ = state.runnable_transitions.fetchAdd(1, .monotonic);
}

fn recordStartCancellationState(kind: Kind, stack_bytes: usize) void {
    const state = &counters[@backingInt(kind)];
    _ = state.completions.fetchAdd(1, .monotonic);
    _ = state.start_cancellations.fetchAdd(1, .monotonic);
    const live = state.live.fetchSub(1, .monotonic);
    const blocked = state.blocked.fetchSub(1, .monotonic);
    const stack = state.configured_stack_bytes.fetchSub(stack_bytes, .monotonic);
    std.debug.assert(live > 0 and blocked > 0 and stack >= stack_bytes);
    releaseAdmission(state, stack_bytes);
}

const AutomaticPolicy = struct {
    host_logical_cpus: u64,
    host_reservation: u64,
    effective_max_runnable_threads: u64,
};

fn automaticPolicy(host_logical_cpus: u64) AutomaticPolicy {
    std.debug.assert(host_logical_cpus >= 1);
    const reservation: u64 = if (host_logical_cpus > 1) 1 else 0;
    return .{
        .host_logical_cpus = host_logical_cpus,
        .host_reservation = reservation,
        .effective_max_runnable_threads = host_logical_cpus - reservation,
    };
}

fn detectAutomaticPolicy() AutomaticPolicy {
    const detected: u64 = @intCast(std.Thread.getCpuCount() catch 1);
    return automaticPolicy(detected);
}

fn storeAutomaticPolicyState(policy: AutomaticPolicy) void {
    coordinator.automatic.store(true, .monotonic);
    coordinator.host_logical_cpus.store(policy.host_logical_cpus, .monotonic);
    coordinator.automatic_host_reservation.store(policy.host_reservation, .monotonic);
    coordinator.configured_max_runnable_threads.store(0, .monotonic);
    coordinator.effective_max_runnable_threads.store(policy.effective_max_runnable_threads, .monotonic);
}

fn ensureCoordinatorInitializedLocked() void {
    if (coordinator.initialized.load(.monotonic)) return;
    beginMutation();
    storeAutomaticPolicyState(detectAutomaticPolicy());
    finishMutation();
    coordinator.initialized.store(true, .release);
}

fn ensureCoordinatorInitialized() void {
    if (coordinator.initialized.load(.acquire)) return;
    const io = engine_io.get();
    coordinator.mutex.lockUncancelable(io);
    ensureCoordinatorInitializedLocked();
    coordinator.mutex.unlock(io);
}

fn loadScheduler() SchedulerSnapshot {
    const automatic = coordinator.automatic.load(.acquire);
    var result = SchedulerSnapshot{
        .policy = if (automatic) .automatic else .fixed,
        .host_logical_cpus = coordinator.host_logical_cpus.load(.acquire),
        .automatic_host_reservation = coordinator.automatic_host_reservation.load(.acquire),
        .configured_max_runnable_threads = if (automatic) null else coordinator.configured_max_runnable_threads.load(.acquire),
        .effective_max_runnable_threads = coordinator.effective_max_runnable_threads.load(.acquire),
        .active_slots = coordinator.active_slots.load(.acquire),
        .peak_active_slots = coordinator.peak_active_slots.load(.acquire),
        .internal_work_general_active = coordinator.internal_work_general_active.load(.acquire),
        .peak_internal_work_general_active = coordinator.peak_internal_work_general_active.load(.acquire),
        .host_work_reserved_active = coordinator.host_work_reserved_active.load(.acquire),
        .peak_host_work_reserved_active = coordinator.peak_host_work_reserved_active.load(.acquire),
        .slot_waiters = coordinator.slot_waiters.load(.acquire),
        .peak_slot_waiters = coordinator.peak_slot_waiters.load(.acquire),
        .slot_waits = coordinator.slot_waits.load(.acquire),
        .priorities = undefined,
    };
    for (&coordinator.priority, 0..) |*state, index| {
        result.priorities[index] = .{
            .weight = priority_weights[index],
            .waiters = state.waiters.load(.acquire),
            .peak_waiters = state.peak_waiters.load(.acquire),
            .grants = state.grants.load(.acquire),
            .cancellations = state.cancellations.load(.acquire),
            .last_grant_ticket = state.last_grant_ticket.load(.acquire),
        };
    }
    return result;
}

fn slotAvailableLocked() bool {
    return coordinator.active_slots.load(.monotonic) < coordinator.effective_max_runnable_threads.load(.monotonic);
}

fn reserveSlotState() void {
    const active = coordinator.active_slots.fetchAdd(1, .monotonic) + 1;
    recordPeak(&coordinator.peak_active_slots, active);
}

fn releaseSlotState() void {
    const active = coordinator.active_slots.fetchSub(1, .monotonic);
    std.debug.assert(active > 0);
}

fn reserveGeneralWorkSlotState() void {
    reserveSlotState();
    const active = coordinator.internal_work_general_active.fetchAdd(1, .monotonic) + 1;
    recordPeak(&coordinator.peak_internal_work_general_active, active);
}

fn releaseGeneralWorkSlotState() void {
    const active = coordinator.internal_work_general_active.fetchSub(1, .monotonic);
    std.debug.assert(active > 0);
    releaseSlotState();
}

fn hostWorkReservationAvailableLocked() bool {
    if (!coordinator.automatic.load(.monotonic)) return false;
    return coordinator.host_work_reserved_active.load(.monotonic) <
        coordinator.automatic_host_reservation.load(.monotonic);
}

fn reserveHostWorkState() void {
    const active = coordinator.host_work_reserved_active.fetchAdd(1, .monotonic) + 1;
    recordPeak(&coordinator.peak_host_work_reserved_active, active);
}

fn releaseHostWorkState() void {
    const active = coordinator.host_work_reserved_active.fetchSub(1, .monotonic);
    std.debug.assert(active > 0);
}

fn beginSchedulerWaitState() void {
    const waiters = coordinator.slot_waiters.fetchAdd(1, .monotonic) + 1;
    recordPeak(&coordinator.peak_slot_waiters, waiters);
    _ = coordinator.slot_waits.fetchAdd(1, .monotonic);
}

fn beginSlotWaitState(priority: Priority) void {
    beginSchedulerWaitState();
    const priority_state = &coordinator.priority[@backingInt(priority)];
    const priority_waiters = priority_state.waiters.fetchAdd(1, .monotonic) + 1;
    recordPeak(&priority_state.peak_waiters, priority_waiters);
}

fn finishSchedulerWaitState() void {
    const waiters = coordinator.slot_waiters.fetchSub(1, .monotonic);
    std.debug.assert(waiters > 0);
}

fn finishSlotWaitState(priority: Priority, ticket: u64) void {
    finishSchedulerWaitState();
    const priority_state = &coordinator.priority[@backingInt(priority)];
    const priority_waiters = priority_state.waiters.fetchSub(1, .monotonic);
    std.debug.assert(priority_waiters > 0);
    _ = priority_state.grants.fetchAdd(1, .monotonic);
    const previous_ticket = priority_state.last_grant_ticket.swap(ticket, .monotonic);
    std.debug.assert(ticket > previous_ticket);
}

fn cancelSlotWaitState(priority: Priority) void {
    finishSchedulerWaitState();
    const priority_state = &coordinator.priority[@backingInt(priority)];
    const priority_waiters = priority_state.waiters.fetchSub(1, .monotonic);
    std.debug.assert(priority_waiters > 0);
    _ = priority_state.cancellations.fetchAdd(1, .monotonic);
}

fn hasQueuedWaitersLocked() bool {
    return coordinator.slot_waiters.load(.monotonic) != 0;
}

fn enqueueWaiterLocked(waiter: *SlotWaiter) void {
    coordinator.next_ticket += 1;
    waiter.ticket = coordinator.next_ticket;
    const index = @backingInt(waiter.priority);
    if (coordinator.wait_tails[index]) |tail| {
        waiter.previous = tail;
        tail.next = waiter;
    } else {
        coordinator.wait_heads[index] = waiter;
    }
    coordinator.wait_tails[index] = waiter;
    beginMutation();
    beginSlotWaitState(waiter.priority);
    finishMutation();
}

fn cancelSlotWaiterLocked(waiter: *SlotWaiter, io: std.Io) void {
    std.debug.assert(waiter.disposition == .pending);
    const index = @backingInt(waiter.priority);
    if (waiter.previous) |previous|
        previous.next = waiter.next
    else
        coordinator.wait_heads[index] = waiter.next;
    if (waiter.next) |next|
        next.previous = waiter.previous
    else
        coordinator.wait_tails[index] = waiter.previous;
    waiter.previous = null;
    waiter.next = null;
    waiter.cancellation.?.waiter = null;
    beginMutation();
    cancelSlotWaitState(waiter.priority);
    recordStartCancellationState(waiter.kind, waiter.stack_bytes);
    finishMutation();
    waiter.disposition = .canceled;
    waiter.cond.signal(io);
    dispatchSlotsLocked(io);
}

fn enqueueWorkWaiterLocked(waiter: *WorkWaiter) void {
    coordinator.next_ticket += 1;
    waiter.ticket = coordinator.next_ticket;
    waiter.wait_started_ns = std.Io.Timestamp.now(engine_io.get(), .awake).nanoseconds;
    if (coordinator.work_tail) |tail| {
        tail.next = waiter;
    } else {
        coordinator.work_head = waiter;
    }
    coordinator.work_tail = waiter;
    beginMutation();
    recordWorkRequest(waiter.kind);
    beginSchedulerWaitState();
    beginWorkWaitState(waiter.kind);
    finishMutation();
}

fn priorityQueuedLocked(priority: Priority) bool {
    if (coordinator.wait_heads[@backingInt(priority)] != null) return true;
    return priority == .background and coordinator.work_head != null;
}

fn choosePriorityLocked() ?Priority {
    for (0..priority_schedule.len) |_| {
        const priority = priority_schedule[coordinator.schedule_cursor];
        coordinator.schedule_cursor = (coordinator.schedule_cursor + 1) % priority_schedule.len;
        if (priorityQueuedLocked(priority)) return priority;
    }
    return null;
}

fn popWorkWaiterLocked() *WorkWaiter {
    const waiter = coordinator.work_head orelse unreachable;
    coordinator.work_head = waiter.next;
    if (waiter.next == null) coordinator.work_tail = null;
    waiter.next = null;
    return waiter;
}

fn grantWorkWaiterLocked(waiter: *WorkWaiter, admission: WorkAdmission, io: std.Io) void {
    const elapsed: u64 = @intCast(@max(std.Io.Timestamp.now(io, .awake).nanoseconds - waiter.wait_started_ns, 0));
    beginMutation();
    finishSchedulerWaitState();
    switch (admission) {
        .host_reserved => reserveHostWorkState(),
        .general_slot => reserveGeneralWorkSlotState(),
        else => unreachable,
    }
    finishWorkWaitState(waiter.kind, waiter.ticket, elapsed, admission);
    finishMutation();
    waiter.granted = admission;
    waiter.cond.signal(io);
}

fn dispatchReservedWorkLocked(io: std.Io) void {
    while (hostWorkReservationAvailableLocked() and coordinator.work_head != null)
        grantWorkWaiterLocked(popWorkWaiterLocked(), .host_reserved, io);
}

fn grantThreadWaiterLocked(priority: Priority, io: std.Io) void {
    const index = @backingInt(priority);
    const waiter = coordinator.wait_heads[index] orelse unreachable;
    coordinator.wait_heads[index] = waiter.next;
    if (waiter.next) |next|
        next.previous = null
    else
        coordinator.wait_tails[index] = null;
    waiter.previous = null;
    waiter.next = null;
    if (waiter.cancellation) |cancellation| cancellation.waiter = null;

    beginMutation();
    finishSlotWaitState(priority, waiter.ticket);
    reserveSlotState();
    recordRunnableState(waiter.kind);
    finishMutation();
    waiter.disposition = .granted;
    waiter.cond.signal(io);
}

fn dispatchSlotsLocked(io: std.Io) void {
    dispatchReservedWorkLocked(io);
    while (slotAvailableLocked() and hasQueuedWaitersLocked()) {
        const priority = choosePriorityLocked() orelse unreachable;
        const index = @backingInt(priority);
        const thread_waiter = coordinator.wait_heads[index];
        if (priority == .background) if (coordinator.work_head) |work_waiter| {
            if (thread_waiter == null or work_waiter.ticket < thread_waiter.?.ticket) {
                grantWorkWaiterLocked(popWorkWaiterLocked(), .general_slot, io);
                continue;
            }
        };
        grantThreadWaiterLocked(priority, io);
    }
}

fn waitForSlotLocked(kind: Kind, stack_bytes: usize, cancellation: ?*StartCancellation, io: std.Io) bool {
    var waiter = SlotWaiter{
        .kind = kind,
        .priority = priorityFor(kind),
        .stack_bytes = stack_bytes,
        .ticket = 0,
        .cancellation = cancellation,
    };
    enqueueWaiterLocked(&waiter);
    if (cancellation) |value| value.waiter = &waiter;
    dispatchSlotsLocked(io);
    while (waiter.disposition == .pending) waiter.cond.waitUncancelable(io, &coordinator.mutex);
    return waiter.disposition == .granted;
}

fn waitForWorkLocked(kind: InternalWorkKind, io: std.Io) WorkAdmission {
    var waiter = WorkWaiter{
        .kind = kind,
        .ticket = 0,
        .wait_started_ns = 0,
    };
    enqueueWorkWaiterLocked(&waiter);
    dispatchSlotsLocked(io);
    while (waiter.granted == null) waiter.cond.waitUncancelable(io, &coordinator.mutex);
    return waiter.granted.?;
}

fn admitHostWork(kind: InternalWorkKind) WorkAdmission {
    const io = engine_io.get();
    coordinator.mutex.lockUncancelable(io);
    defer coordinator.mutex.unlock(io);
    ensureCoordinatorInitializedLocked();
    if (hostWorkReservationAvailableLocked() and coordinator.work_head == null) {
        beginMutation();
        recordWorkRequest(kind);
        reserveHostWorkState();
        recordWorkStart(kind, .host_reserved);
        finishMutation();
        return .host_reserved;
    }
    if (slotAvailableLocked() and !hasQueuedWaitersLocked()) {
        beginMutation();
        recordWorkRequest(kind);
        reserveGeneralWorkSlotState();
        recordWorkStart(kind, .general_slot);
        finishMutation();
        return .general_slot;
    }
    return waitForWorkLocked(kind, io);
}

fn startThread(kind: Kind, stack_bytes: usize, cancellation: ?*StartCancellation) bool {
    const io = engine_io.get();
    coordinator.mutex.lockUncancelable(io);
    defer coordinator.mutex.unlock(io);
    ensureCoordinatorInitializedLocked();
    if (cancellation) |value| if (value.canceled) {
        beginMutation();
        recordStartState(kind, stack_bytes, false);
        recordStartCancellationState(kind, stack_bytes);
        finishMutation();
        return false;
    };
    if (slotAvailableLocked() and !hasQueuedWaitersLocked()) {
        beginMutation();
        reserveSlotState();
        recordStartState(kind, stack_bytes, true);
        finishMutation();
        return true;
    }

    beginMutation();
    recordStartState(kind, stack_bytes, false);
    finishMutation();
    return waitForSlotLocked(kind, stack_bytes, cancellation, io);
}

fn blockThread(kind: Kind) void {
    const io = engine_io.get();
    coordinator.mutex.lockUncancelable(io);
    beginMutation();
    recordBlockedState(kind);
    releaseSlotState();
    finishMutation();
    dispatchSlotsLocked(io);
    coordinator.mutex.unlock(io);
}

fn resumeThread(kind: Kind) void {
    const io = engine_io.get();
    coordinator.mutex.lockUncancelable(io);
    defer coordinator.mutex.unlock(io);
    if (!slotAvailableLocked() or hasQueuedWaitersLocked()) {
        std.debug.assert(waitForSlotLocked(kind, 0, null, io));
        return;
    }
    beginMutation();
    reserveSlotState();
    recordRunnableState(kind);
    finishMutation();
}

fn tryResumeThread(kind: Kind) bool {
    const io = engine_io.get();
    coordinator.mutex.lockUncancelable(io);
    defer coordinator.mutex.unlock(io);
    if (!slotAvailableLocked() or hasQueuedWaitersLocked()) return false;
    beginMutation();
    reserveSlotState();
    recordRunnableState(kind);
    finishMutation();
    return true;
}

fn completeThread(kind: Kind, stack_bytes: usize) void {
    const io = engine_io.get();
    coordinator.mutex.lockUncancelable(io);
    beginMutation();
    recordCompletionState(kind, stack_bytes);
    releaseSlotState();
    finishMutation();
    dispatchSlotsLocked(io);
    coordinator.mutex.unlock(io);
}

fn loadResource(state: *const Counters) ResourceSnapshot {
    return .{
        .attempts = state.attempts.load(.acquire),
        .starts = state.starts.load(.acquire),
        .completions = state.completions.load(.acquire),
        .spawn_failures = state.spawn_failures.load(.acquire),
        .admission_rejections = state.admission_rejections.load(.acquire),
        .in_flight_attempts = state.in_flight_attempts.load(.acquire),
        .admitted_threads = state.admitted_threads.load(.acquire),
        .admitted_stack_bytes = state.admitted_stack_bytes.load(.acquire),
        .max_threads = state.max_threads.load(.acquire),
        .max_configured_stack_bytes = state.max_configured_stack_bytes.load(.acquire),
        .live = state.live.load(.acquire),
        .peak_live = state.peak_live.load(.acquire),
        .runnable = state.runnable.load(.acquire),
        .peak_runnable = state.peak_runnable.load(.acquire),
        .blocked = state.blocked.load(.acquire),
        .peak_blocked = state.peak_blocked.load(.acquire),
        .block_transitions = state.block_transitions.load(.acquire),
        .runnable_transitions = state.runnable_transitions.load(.acquire),
        .start_cancellations = state.start_cancellations.load(.acquire),
        .configured_stack_bytes = state.configured_stack_bytes.load(.acquire),
        .peak_configured_stack_bytes = state.peak_configured_stack_bytes.load(.acquire),
    };
}

fn loadInternalWork(state: *const WorkCounters) InternalWorkSnapshot {
    return .{
        .priority = .background,
        .requests = state.requests.load(.acquire),
        .starts = state.starts.load(.acquire),
        .completions = state.completions.load(.acquire),
        .active = state.active.load(.acquire),
        .peak_active = state.peak_active.load(.acquire),
        .typed_slot_reuses = state.typed_slot_reuses.load(.acquire),
        .nested_reuses = state.nested_reuses.load(.acquire),
        .host_reserved_admissions = state.host_reserved_admissions.load(.acquire),
        .general_slot_admissions = state.general_slot_admissions.load(.acquire),
        .waiters = state.waiters.load(.acquire),
        .peak_waiters = state.peak_waiters.load(.acquire),
        .waits = state.waits.load(.acquire),
        .wait_ns = state.wait_ns.load(.acquire),
        .wait_ns_max = state.wait_ns_max.load(.acquire),
        .last_grant_ticket = state.last_grant_ticket.load(.acquire),
    };
}

fn loadScratchDomain(state: *const ScratchCounters) ScratchDomainSnapshot {
    return .{
        .requests = state.requests.load(.acquire),
        .requested_bytes = state.requested_bytes.load(.acquire),
        .admissions = state.admissions.load(.acquire),
        .admitted_bytes = state.admitted_bytes.load(.acquire),
        .policy_rejections = state.policy_rejections.load(.acquire),
        .rejected_bytes = state.rejected_bytes.load(.acquire),
        .allocator_failures = state.allocator_failures.load(.acquire),
        .rollback_bytes = state.rollback_bytes.load(.acquire),
        .releases = state.releases.load(.acquire),
        .released_bytes = state.released_bytes.load(.acquire),
        .current_bytes = state.current_bytes.load(.acquire),
        .peak_bytes = state.peak_bytes.load(.acquire),
        .max_bytes = state.max_bytes.load(.acquire),
    };
}

fn loadScratch() ScratchSnapshot {
    var result = ScratchSnapshot{
        .max_total_bytes = scratch_coordinator.max_total_bytes.load(.acquire),
        .current_bytes = scratch_coordinator.current_bytes.load(.acquire),
        .peak_bytes = scratch_coordinator.peak_bytes.load(.acquire),
        .domains = undefined,
    };
    for (&scratch_counters, 0..) |*state, index| result.domains[index] = loadScratchDomain(state);
    return result;
}

fn loadScratchCoherent() ScratchSnapshot {
    var spins: usize = 0;
    while (true) : (spins += 1) {
        const gen = scratch_generation.load(.acquire);
        if (scratch_writers.load(.seq_cst) != 0) {
            if ((spins & 0x3f) == 0x3f) std.Thread.yield() catch {} else std.atomic.spinLoopHint();
            continue;
        }
        const snap = loadScratch();
        const after_gen = scratch_generation.load(.seq_cst);
        const after_writers = scratch_writers.load(.seq_cst);
        const final_gen = scratch_generation.load(.seq_cst);
        if (after_writers == 0 and gen == after_gen and after_gen == final_gen) return snap;
        if ((spins & 0x3f) == 0x3f) std.Thread.yield() catch {} else std.atomic.spinLoopHint();
    }
}

/// Coherent process-wide resource and runnable-slot state. Readers retry only
/// across short atomic mutation sections; JavaScript execution never holds a
/// telemetry or coordinator lock. Scratch telemetry uses a decoupled seqlock
/// so high-frequency `ScratchAllocator` traffic cannot starve `snapshot()` (#303).
pub fn snapshot() Snapshot {
    ensureCoordinatorInitialized();
    const scratch_snap = loadScratchCoherent();
    var spins: usize = 0;
    while (true) : (spins += 1) {
        const generation = mutation_generation.load(.acquire);
        if (mutation_writers.load(.seq_cst) != 0) {
            if ((spins & 0x3f) == 0x3f) std.Thread.yield() catch {} else std.atomic.spinLoopHint();
            continue;
        }
        var result = Snapshot{
            .generation = generation,
            .scheduler = loadScheduler(),
            .resources = undefined,
            .internal_work = undefined,
            .scratch = scratch_snap,
        };
        for (&counters, 0..) |*state, index| result.resources[index] = loadResource(state);
        for (&work_counters, 0..) |*state, index| result.internal_work[index] = loadInternalWork(state);
        const after_generation = mutation_generation.load(.seq_cst);
        const after_writers = mutation_writers.load(.seq_cst);
        const final_generation = mutation_generation.load(.seq_cst);
        if (after_writers == 0 and generation == after_generation and after_generation == final_generation)
            return result;
        if ((spins & 0x3f) == 0x3f) std.Thread.yield() catch {} else std.atomic.spinLoopHint();
    }
}

/// Atomically replace one resource class's process-wide admission policy.
/// Existing threads are never terminated; a limit below current reservations
/// simply refuses new admissions until exits bring usage back under it.
pub fn setLimits(kind: Kind, limits: Limits) Limits {
    const state = &counters[@backingInt(kind)];
    lockAdmission(state);
    defer state.admission_lock.unlock();
    beginMutation();
    defer finishMutation();
    const previous = Limits{
        .max_threads = state.max_threads.load(.monotonic),
        .max_configured_stack_bytes = state.max_configured_stack_bytes.load(.monotonic),
    };
    state.max_threads.store(limits.max_threads, .monotonic);
    state.max_configured_stack_bytes.store(limits.max_configured_stack_bytes, .monotonic);
    return previous;
}

/// Atomically replace the process-wide runnable-slot policy. Lowering the
/// limit never interrupts a running thread; entries and resumes wait until
/// active use falls below the new limit. Raising the limit dispatches exactly
/// the newly available slots through the weighted priority queues.
pub fn setSchedulerLimits(limits: SchedulerLimits) SchedulerLimits {
    const io = engine_io.get();
    coordinator.mutex.lockUncancelable(io);
    defer coordinator.mutex.unlock(io);
    ensureCoordinatorInitializedLocked();
    beginMutation();
    const was_automatic = coordinator.automatic.load(.monotonic);
    const previous = SchedulerLimits{
        .max_runnable_threads = if (was_automatic) null else coordinator.configured_max_runnable_threads.load(.monotonic),
    };
    if (limits.max_runnable_threads) |fixed| {
        coordinator.automatic.store(false, .monotonic);
        coordinator.configured_max_runnable_threads.store(fixed, .monotonic);
        coordinator.effective_max_runnable_threads.store(fixed, .monotonic);
    } else {
        storeAutomaticPolicyState(detectAutomaticPolicy());
    }
    finishMutation();
    dispatchSlotsLocked(io);
    return previous;
}

/// Atomically replace process-wide temporary-memory limits. Existing storage
/// remains valid when a limit is lowered below current use; subsequent growth
/// fails closed until releases bring both its domain and total below policy.
pub fn setScratchLimits(limits: ScratchLimits) ScratchLimits {
    lockScratchAdmission();
    defer scratch_coordinator.admission_lock.unlock();
    beginScratchMutation();
    defer finishScratchMutation();
    var previous = ScratchLimits{
        .max_total_bytes = scratch_coordinator.max_total_bytes.load(.monotonic),
    };
    for (&scratch_counters, 0..) |*state, index| {
        previous.max_domain_bytes[index] = state.max_bytes.load(.monotonic);
        state.max_bytes.store(limits.max_domain_bytes[index], .monotonic);
    }
    scratch_coordinator.max_total_bytes.store(limits.max_total_bytes, .monotonic);
    return previous;
}

/// Marks the current engine-owned thread blocked until `end` runs. Nested
/// scopes count as one outer transition. Calls from host and test threads that
/// did not enter through `spawn` are inert.
pub const BlockingScope = struct {
    active: bool,

    /// Resume without waiting for a slot. On failure the outer scope remains
    /// active, letting a condition waiter release its reacquired mutex before
    /// calling `end` and parking on the scheduler queue.
    pub fn tryEnd(scope: *BlockingScope) bool {
        if (!scope.active) return true;
        const state = if (current_thread) |*value| value else unreachable;
        std.debug.assert(state.blocking_depth > 0);
        if (state.blocking_depth > 1) {
            state.blocking_depth -= 1;
            scope.active = false;
            return true;
        }
        if (!tryResumeThread(state.kind)) return false;
        state.blocking_depth = 0;
        scope.active = false;
        return true;
    }

    pub fn end(scope: *BlockingScope) void {
        if (scope.tryEnd()) return;
        const state = if (current_thread) |*value| value else unreachable;
        std.debug.assert(state.blocking_depth == 1);
        resumeThread(state.kind);
        state.blocking_depth = 0;
        scope.active = false;
    }

    /// End a condition-wait scope while preserving the caller's mutex-held
    /// postcondition. If no slot is immediately available, release the mutex,
    /// park for a slot, then reacquire it. This prevents slot/mutex inversion.
    pub fn endWithMutex(scope: *BlockingScope, mutex: *std.Io.Mutex, io: std.Io) void {
        if (scope.tryEnd()) return;
        mutex.unlock(io);
        scope.end();
        mutex.lockUncancelable(io);
    }
};

pub fn beginBlocking() BlockingScope {
    const state = if (current_thread) |*value| value else return .{ .active = false };
    if (state.blocking_depth == 0) blockThread(state.kind);
    state.blocking_depth += 1;
    return .{ .active = true };
}

/// Give an older queued runnable waiter this typed thread's slot, then wait to
/// reacquire one. The acquire-only uncontended check keeps ordinary JavaScript
/// checkpoints out of the coordinator lock. Callers that own managed roots
/// must publish and freeze them around this function exactly as for any other
/// native blocking scope.
pub fn runnableSlotContended() bool {
    return current_thread != null and coordinator.slot_waiters.load(.acquire) != 0;
}

pub fn handoffRunnableSlotIfContended() bool {
    const state = current_thread orelse return false;
    std.debug.assert(state.blocking_depth == 0);
    if (!runnableSlotContended()) return false;
    var blocking = beginBlocking();
    blocking.end();
    return true;
}

/// Synchronous internal CPU work remains on its requesting thread. A typed
/// engine thread reuses its runnable slot; an untyped host request uses the
/// automatic host reservation or joins the background queue for a general
/// slot. Nested internal work reuses the outer admission.
pub const InternalWorkScope = struct {
    kind: InternalWorkKind,
    admission: WorkAdmission,
    active: bool = true,

    pub fn end(scope: *InternalWorkScope) void {
        if (!scope.active) return;
        std.debug.assert(internal_work_depth > 0);
        internal_work_depth -= 1;
        if (scope.admission == .host_reserved or scope.admission == .general_slot) {
            std.debug.assert(internal_work_depth == 0);
            const io = engine_io.get();
            coordinator.mutex.lockUncancelable(io);
            beginMutation();
            recordWorkCompletion(scope.kind);
            if (scope.admission == .host_reserved)
                releaseHostWorkState()
            else
                releaseGeneralWorkSlotState();
            finishMutation();
            dispatchSlotsLocked(io);
            coordinator.mutex.unlock(io);
        } else {
            beginMutation();
            recordWorkCompletion(scope.kind);
            finishMutation();
        }
        scope.active = false;
    }
};

pub fn beginInternalWork(kind: InternalWorkKind) InternalWorkScope {
    if (internal_work_depth != 0) {
        internal_work_depth += 1;
        beginMutation();
        recordWorkRequest(kind);
        recordWorkStart(kind, .nested_reuse);
        finishMutation();
        return .{ .kind = kind, .admission = .nested_reuse };
    }
    if (current_thread) |state| {
        std.debug.assert(state.blocking_depth == 0);
        internal_work_depth = 1;
        beginMutation();
        recordWorkRequest(kind);
        recordWorkStart(kind, .typed_slot_reuse);
        finishMutation();
        return .{ .kind = kind, .admission = .typed_slot_reuse };
    }
    const admission = admitHostWork(kind);
    internal_work_depth = 1;
    return .{ .kind = kind, .admission = admission };
}

fn ignoreStartCancellation() void {}

/// A constructor that must publish GC roots before starting a thread can
/// claim the runtime quota first. Preparation failure and OS spawn failure
/// both retire the same in-flight attempt, exactly once.
pub fn SpawnReservation(comptime kind: Kind) type {
    return struct {
        config: std.Thread.SpawnConfig,
        active: bool = true,

        pub fn reserve(config: std.Thread.SpawnConfig) error{ThreadQuotaExceeded}!@This() {
            if (!tryAdmit(kind, config.stack_size)) return error.ThreadQuotaExceeded;
            return .{ .config = config };
        }

        pub fn cancel(self: *@This()) void {
            std.debug.assert(self.active);
            self.active = false;
            recordFailure(kind, self.config.stack_size);
        }

        pub fn start(
            self: *@This(),
            cancellation: ?*StartCancellation,
            comptime function: anytype,
            args: anytype,
            comptime cancel_function: anytype,
            cancel_args: anytype,
        ) !std.Thread {
            std.debug.assert(self.active);
            self.active = false;
            return spawnAdmitted(kind, self.config, cancellation, function, args, cancel_function, cancel_args);
        }
    };
}

fn spawnAdmitted(
    comptime kind: Kind,
    config: std.Thread.SpawnConfig,
    cancellation: ?*StartCancellation,
    comptime function: anytype,
    args: anytype,
    comptime cancel_function: anytype,
    cancel_args: anytype,
) !std.Thread {
    const Runner = struct {
        fn run(
            call_args: @TypeOf(args),
            canceled_args: @TypeOf(cancel_args),
            start_cancellation: ?*StartCancellation,
            stack_bytes: usize,
        ) void {
            std.debug.assert(current_thread == null);
            current_thread = .{ .kind = kind };
            if (!startThread(kind, stack_bytes, start_cancellation)) {
                current_thread = null;
                @call(.auto, cancel_function, canceled_args);
                return;
            }
            defer {
                const state = current_thread orelse unreachable;
                std.debug.assert(state.kind == kind and state.blocking_depth == 0);
                completeThread(kind, stack_bytes);
                current_thread = null;
            }
            @call(.auto, function, call_args);
        }
    };
    return std.Thread.spawn(config, Runner.run, .{ args, cancel_args, cancellation, config.stack_size }) catch |err| {
        recordFailure(kind, config.stack_size);
        return err;
    };
}

pub fn spawn(
    comptime kind: Kind,
    config: std.Thread.SpawnConfig,
    comptime function: anytype,
    args: anytype,
) !std.Thread {
    var reservation = try SpawnReservation(kind).reserve(config);
    return reservation.start(null, function, args, ignoreStartCancellation, .{});
}

/// Spawn a typed thread whose owner can cancel it while it is queued for its
/// initial runnable slot. Cancellation runs `cancel_function` on the spawned
/// thread without entering `function`; neither callback runs on the canceling
/// owner thread.
pub fn spawnCancelable(
    comptime kind: Kind,
    config: std.Thread.SpawnConfig,
    cancellation: *StartCancellation,
    comptime function: anytype,
    args: anytype,
    comptime cancel_function: anytype,
    cancel_args: anytype,
) !std.Thread {
    var reservation = try SpawnReservation(kind).reserve(config);
    return reservation.start(cancellation, function, args, cancel_function, cancel_args);
}

test "runtime thread telemetry is coherent across concurrent starts and exits" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const before = snapshot().resource(.script_worker);
    var release = std.atomic.Value(bool).init(false);
    const Worker = struct {
        fn run(gate: *std.atomic.Value(bool)) void {
            while (!gate.load(.acquire)) std.atomic.spinLoopHint();
        }
    };
    var threads: [4]std.Thread = undefined;
    for (&threads) |*thread| thread.* = try spawn(.script_worker, .{}, Worker.run, .{&release});
    while (true) {
        const live = snapshot().resource(.script_worker);
        try std.testing.expectEqual(live.attempts, live.starts + live.spawn_failures + live.admission_rejections + live.in_flight_attempts);
        try std.testing.expectEqual(live.live, live.starts - live.completions);
        try std.testing.expectEqual(live.live, live.runnable + live.blocked);
        if (live.live - before.live == threads.len) {
            try std.testing.expectEqual(@as(u64, threads.len), live.starts - before.starts);
            try std.testing.expectEqual(@as(u64, threads.len * std.Thread.SpawnConfig.default_stack_size), live.configured_stack_bytes - before.configured_stack_bytes);
            try std.testing.expect(live.peak_live >= before.live + threads.len);
            break;
        }
        std.atomic.spinLoopHint();
    }
    release.store(true, .release);
    for (&threads) |*thread| thread.join();
    const after = snapshot().resource(.script_worker);
    try std.testing.expectEqual(@as(u64, threads.len), after.attempts - before.attempts);
    try std.testing.expectEqual(@as(u64, threads.len), after.starts - before.starts);
    try std.testing.expectEqual(@as(u64, threads.len), after.completions - before.completions);
    try std.testing.expectEqual(@as(u64, 0), after.spawn_failures - before.spawn_failures);
    try std.testing.expectEqual(@as(u64, 0), after.admission_rejections - before.admission_rejections);
    try std.testing.expectEqual(before.live, after.live);
    try std.testing.expectEqual(after.live, after.runnable + after.blocked);
    try std.testing.expectEqual(before.configured_stack_bytes, after.configured_stack_bytes);
}

test "runtime blocking scopes account nested and concurrent transitions once" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    // All workers must be runnable together while the fixture samples them.
    // Automatic policy reserves a host slot, so a low-core runner can otherwise
    // park a worker behind the finish gate that waits for every worker to resume.
    const worker_count = 4;
    const previous = setSchedulerLimits(.{ .max_runnable_threads = worker_count });
    defer _ = setSchedulerLimits(previous);
    try std.testing.expectEqual(@as(u32, 9), snapshot().schema_version);
    const before = snapshot().resource(.script_worker);
    var blocked = std.atomic.Value(u64).init(0);
    var release = std.atomic.Value(bool).init(false);
    var resumed = std.atomic.Value(u64).init(0);
    var finish = std.atomic.Value(bool).init(false);
    const Worker = struct {
        fn run(blocked_count: *std.atomic.Value(u64), release_gate: *std.atomic.Value(bool), resumed_count: *std.atomic.Value(u64), finish_gate: *std.atomic.Value(bool)) void {
            var outer = beginBlocking();
            var inner = beginBlocking();
            _ = blocked_count.fetchAdd(1, .release);
            while (!release_gate.load(.acquire)) std.atomic.spinLoopHint();
            inner.end();
            outer.end();
            _ = resumed_count.fetchAdd(1, .release);
            while (!finish_gate.load(.acquire)) std.atomic.spinLoopHint();
        }
    };
    var threads: [worker_count]std.Thread = undefined;
    for (&threads) |*thread| thread.* = try spawn(.script_worker, .{}, Worker.run, .{ &blocked, &release, &resumed, &finish });
    while (blocked.load(.acquire) != threads.len) std.atomic.spinLoopHint();
    const parked = snapshot().resource(.script_worker);
    try std.testing.expectEqual(before.live + threads.len, parked.live);
    try std.testing.expectEqual(before.blocked + threads.len, parked.blocked);
    try std.testing.expectEqual(before.runnable, parked.runnable);
    try std.testing.expectEqual(before.block_transitions + threads.len, parked.block_transitions);
    try std.testing.expectEqual(before.runnable_transitions, parked.runnable_transitions);
    try std.testing.expectEqual(parked.live, parked.runnable + parked.blocked);

    release.store(true, .release);
    while (resumed.load(.acquire) != threads.len) std.atomic.spinLoopHint();
    const running = snapshot().resource(.script_worker);
    try std.testing.expectEqual(before.live + threads.len, running.live);
    try std.testing.expectEqual(before.blocked, running.blocked);
    try std.testing.expectEqual(before.runnable + threads.len, running.runnable);
    try std.testing.expectEqual(before.runnable_transitions + threads.len, running.runnable_transitions);
    try std.testing.expectEqual(running.live, running.runnable + running.blocked);

    finish.store(true, .release);
    for (&threads) |*thread| thread.join();
    const after = snapshot().resource(.script_worker);
    try std.testing.expectEqual(before.live, after.live);
    try std.testing.expectEqual(before.runnable, after.runnable);
    try std.testing.expectEqual(before.blocked, after.blocked);
    try std.testing.expectEqual(after.live, after.runnable + after.blocked);
}

test "runtime runnable checkpoint hands one slot to an older waiter" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const previous = setSchedulerLimits(.{ .max_runnable_threads = 1 });
    defer _ = setSchedulerLimits(previous);
    const before = snapshot();
    var first_entered = std.atomic.Value(bool).init(false);
    var permit_handoff = std.atomic.Value(bool).init(false);
    var uncontended = std.atomic.Value(bool).init(true);
    var handed_off = std.atomic.Value(bool).init(false);
    var second_ran = std.atomic.Value(bool).init(false);
    const First = struct {
        fn run(entered: *std.atomic.Value(bool), permit: *std.atomic.Value(bool), empty_result: *std.atomic.Value(bool), handoff_result: *std.atomic.Value(bool)) void {
            empty_result.store(handoffRunnableSlotIfContended(), .release);
            entered.store(true, .release);
            while (!permit.load(.acquire)) std.atomic.spinLoopHint();
            handoff_result.store(handoffRunnableSlotIfContended(), .release);
        }
    };
    const Second = struct {
        fn run(ran: *std.atomic.Value(bool)) void {
            ran.store(true, .release);
        }
    };
    const first = try spawn(.script_worker, .{}, First.run, .{ &first_entered, &permit_handoff, &uncontended, &handed_off });
    while (!first_entered.load(.acquire)) std.atomic.spinLoopHint();
    const second = try spawn(.script_worker, .{}, Second.run, .{&second_ran});
    const deadline = std.Io.Timestamp.now(engine_io.get(), .awake).nanoseconds + 5 * std.time.ns_per_s;
    while (snapshot().scheduler.slot_waiters != before.scheduler.slot_waiters + 1 and
        std.Io.Timestamp.now(engine_io.get(), .awake).nanoseconds < deadline)
    {
        std.Thread.yield() catch {};
    }
    try std.testing.expectEqual(before.scheduler.slot_waiters + 1, snapshot().scheduler.slot_waiters);
    permit_handoff.store(true, .release);
    first.join();
    second.join();

    try std.testing.expect(!uncontended.load(.acquire));
    try std.testing.expect(handed_off.load(.acquire));
    try std.testing.expect(second_ran.load(.acquire));
    const after = snapshot();
    try std.testing.expectEqual(before.scheduler.active_slots, after.scheduler.active_slots);
    try std.testing.expectEqual(before.scheduler.slot_waiters, after.scheduler.slot_waiters);
    // The initially queued second start and the first thread's cooperative
    // handoff each contribute one blocked-to-runnable transition pair.
    try std.testing.expectEqual(before.resource(.script_worker).block_transitions + 2, after.resource(.script_worker).block_transitions);
    try std.testing.expectEqual(before.resource(.script_worker).runnable_transitions + 2, after.resource(.script_worker).runnable_transitions);
}

test "runtime scratch allocator enforces domain and total limits with exact rollback" {
    const previous = setScratchLimits(.{
        .max_total_bytes = 40,
        .max_domain_bytes = .{ 40, 32, 40 },
    });
    defer _ = setScratchLimits(previous);
    const before = snapshot();

    var native = ScratchAllocator.init(.native_compilation, std.testing.allocator);
    defer native.deinit();
    const native_allocator = native.allocator();
    var first = try native_allocator.alloc(u8, 24);
    var first_live = true;
    defer if (first_live) native_allocator.free(first);
    first = try native_allocator.realloc(first, 32);
    try std.testing.expectError(error.OutOfMemory, native_allocator.realloc(first, 33));

    var wasm = ScratchAllocator.init(.wasm_compilation, std.testing.allocator);
    defer wasm.deinit();
    const wasm_allocator = wasm.allocator();
    try std.testing.expectError(error.OutOfMemory, wasm_allocator.alloc(u8, 9));
    const second = try wasm_allocator.alloc(u8, 8);
    wasm_allocator.free(second);

    const live = snapshot();
    try std.testing.expectEqual(@as(u32, 9), live.schema_version);
    try std.testing.expectEqual(before.scratch.current_bytes + 32, live.scratch.current_bytes);
    try std.testing.expectEqual(live.scratch.current_bytes, live.scratch.domainCurrentTotal());
    const native_before = before.scratch.domain(.native_compilation);
    const native_live = live.scratch.domain(.native_compilation);
    try std.testing.expectEqual(native_before.current_bytes + 32, native_live.current_bytes);
    // `Allocator.realloc` tries remap and then allocate-copy-free, so a policy
    // rejection records both independently denied growth attempts.
    try std.testing.expectEqual(native_before.policy_rejections + 2, native_live.policy_rejections);
    try std.testing.expectEqual(native_before.rejected_bytes + 34, native_live.rejected_bytes);
    const wasm_before = before.scratch.domain(.wasm_compilation);
    const wasm_live = live.scratch.domain(.wasm_compilation);
    try std.testing.expectEqual(wasm_before.policy_rejections + 1, wasm_live.policy_rejections);
    try std.testing.expectEqual(wasm_before.rejected_bytes + 9, wasm_live.rejected_bytes);

    native_allocator.free(first);
    first_live = false;
    const after = snapshot();
    try std.testing.expectEqual(before.scratch.current_bytes, after.scratch.current_bytes);
    try std.testing.expectEqual(after.scratch.current_bytes, after.scratch.domainCurrentTotal());
    try std.testing.expectEqual(native_before.current_bytes, after.scratch.domain(.native_compilation).current_bytes);
    try std.testing.expectEqual(wasm_before.current_bytes, after.scratch.domain(.wasm_compilation).current_bytes);
}

test "runtime scratch allocator accounts resize remap nested release and readmission" {
    const bounded = ScratchLimits{
        .max_total_bytes = 96,
        .max_domain_bytes = @splat(96),
    };
    const previous = setScratchLimits(bounded);
    defer _ = setScratchLimits(previous);
    const before = snapshot();

    var storage: [256]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&storage);
    var scratch = ScratchAllocator.init(.gc_auxiliary, fixed.allocator());
    defer scratch.deinit();
    const allocator = scratch.allocator();

    var memory = try allocator.alloc(u8, 24);
    try std.testing.expectEqual(@as(u64, 24), scratch.currentBytes());
    try std.testing.expect(allocator.resize(memory, 48));
    memory = memory.ptr[0..48];
    try std.testing.expectEqual(@as(u64, 48), scratch.currentBytes());
    memory = allocator.remap(memory, 64) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u64, 64), scratch.currentBytes());
    try std.testing.expect(allocator.remap(memory, 97) == null);
    try std.testing.expectEqual(@as(u64, 64), scratch.currentBytes());

    // Lowering policy below existing ownership must reject growth without
    // underflowing either `max - current` check. Existing storage stays valid.
    _ = setScratchLimits(.{
        .max_total_bytes = 32,
        .max_domain_bytes = @splat(32),
    });
    try std.testing.expectError(error.OutOfMemory, allocator.alloc(u8, 1));
    try std.testing.expectEqual(@as(u64, 64), scratch.currentBytes());
    _ = setScratchLimits(bounded);

    memory = allocator.remap(memory, 8) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u64, 8), scratch.currentBytes());

    var outer = ScratchAllocator.init(.gc_auxiliary, fixed.allocator());
    defer outer.deinit();
    var inner = ScratchAllocator.init(.gc_auxiliary, fixed.allocator());
    defer inner.deinit();
    const outer_allocator = outer.allocator();
    const inner_allocator = inner.allocator();
    const outer_memory = try outer_allocator.alloc(u8, 40);
    const inner_memory = try inner_allocator.alloc(u8, 32);
    try std.testing.expectEqual(@as(u64, 80), snapshot().scratch.domain(.gc_auxiliary).current_bytes - before.scratch.domain(.gc_auxiliary).current_bytes);
    inner_allocator.free(inner_memory);
    outer_allocator.free(outer_memory);
    allocator.free(memory);

    // Released capacity is immediately admissible again; no waiter or hidden
    // reserve participates in the fail-closed allocation boundary.
    const readmitted = try allocator.alloc(u8, 96);
    allocator.free(readmitted);

    const after = snapshot();
    const domain_before = before.scratch.domain(.gc_auxiliary);
    const domain_after = after.scratch.domain(.gc_auxiliary);
    try std.testing.expectEqual(before.scratch.current_bytes, after.scratch.current_bytes);
    try std.testing.expectEqual(after.scratch.current_bytes, after.scratch.domainCurrentTotal());
    try std.testing.expectEqual(domain_before.current_bytes, domain_after.current_bytes);
    try std.testing.expectEqual(@as(u64, 8), domain_after.requests - domain_before.requests);
    try std.testing.expectEqual(@as(u64, 6), domain_after.admissions - domain_before.admissions);
    try std.testing.expectEqual(@as(u64, 2), domain_after.policy_rejections - domain_before.policy_rejections);
    try std.testing.expectEqual(@as(u64, 34), domain_after.rejected_bytes - domain_before.rejected_bytes);
    try std.testing.expectEqual(@as(u64, 232), domain_after.admitted_bytes - domain_before.admitted_bytes);
    try std.testing.expectEqual(@as(u64, 232), domain_after.released_bytes - domain_before.released_bytes);
}

test "runtime scratch allocator rolls back an admitted backing failure" {
    const previous = setScratchLimits(.{});
    defer _ = setScratchLimits(previous);
    const before = snapshot().scratch.domain(.gc_auxiliary);
    var storage: [8]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&storage);
    var scratch = ScratchAllocator.init(.gc_auxiliary, fixed.allocator());
    defer scratch.deinit();
    try std.testing.expectError(error.OutOfMemory, scratch.allocator().alloc(u8, 16));
    const after = snapshot().scratch.domain(.gc_auxiliary);
    try std.testing.expectEqual(before.current_bytes, after.current_bytes);
    try std.testing.expectEqual(before.admissions + 1, after.admissions);
    try std.testing.expectEqual(before.allocator_failures + 1, after.allocator_failures);
    try std.testing.expectEqual(before.rollback_bytes + 16, after.rollback_bytes);
}

test "runtime scratch telemetry stays coherent under concurrent allocation" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const previous = setScratchLimits(.{});
    defer _ = setScratchLimits(previous);
    const before = snapshot();
    var ready = std.atomic.Value(u64).init(0);
    var start = std.atomic.Value(bool).init(false);
    var done = std.atomic.Value(u64).init(0);
    const Worker = struct {
        fn run(index: usize, ready_count: *std.atomic.Value(u64), start_gate: *std.atomic.Value(bool), done_count: *std.atomic.Value(u64)) void {
            var scratch = ScratchAllocator.init(
                if (index % 2 == 0) .native_compilation else .wasm_compilation,
                std.heap.page_allocator,
            );
            defer scratch.deinit();
            const allocator = scratch.allocator();
            _ = ready_count.fetchAdd(1, .release);
            while (!start_gate.load(.acquire)) std.atomic.spinLoopHint();
            for (0..200) |iteration| {
                const bytes = 17 + (iteration % 29);
                const storage = allocator.alloc(u8, bytes) catch unreachable;
                allocator.free(storage);
            }
            _ = done_count.fetchAdd(1, .release);
        }
    };
    var threads: [4]std.Thread = undefined;
    for (&threads, 0..) |*thread, index|
        thread.* = try std.Thread.spawn(.{}, Worker.run, .{ index, &ready, &start, &done });
    while (ready.load(.acquire) != threads.len) std.atomic.spinLoopHint();
    start.store(true, .release);
    while (done.load(.acquire) != threads.len) {
        const live = snapshot().scratch;
        try std.testing.expectEqual(live.current_bytes, live.domainCurrentTotal());
        for (live.domains) |domain_state| {
            try std.testing.expectEqual(
                domain_state.current_bytes,
                domain_state.admitted_bytes - domain_state.rollback_bytes - domain_state.released_bytes,
            );
        }
        std.Thread.yield() catch {};
    }
    for (threads) |thread| thread.join();
    const after = snapshot();
    try std.testing.expectEqual(before.scratch.current_bytes, after.scratch.current_bytes);
    try std.testing.expectEqual(after.scratch.current_bytes, after.scratch.domainCurrentTotal());
    try std.testing.expectEqual(
        @as(u64, 400),
        after.scratch.domain(.native_compilation).admissions - before.scratch.domain(.native_compilation).admissions,
    );
    try std.testing.expectEqual(
        @as(u64, 400),
        after.scratch.domain(.wasm_compilation).admissions - before.scratch.domain(.wasm_compilation).admissions,
    );
}

test "internal work reuses typed slots and nested admission" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const before = snapshot();
    var entered = std.atomic.Value(bool).init(false);
    var release = std.atomic.Value(bool).init(false);
    const Worker = struct {
        fn run(entered_gate: *std.atomic.Value(bool), release_gate: *std.atomic.Value(bool)) void {
            var native = beginInternalWork(.native_compilation);
            defer native.end();
            var wasm = beginInternalWork(.wasm_compilation);
            defer wasm.end();
            entered_gate.store(true, .release);
            while (!release_gate.load(.acquire)) std.atomic.spinLoopHint();
        }
    };
    const thread = try spawn(.script_worker, .{}, Worker.run, .{ &entered, &release });
    while (!entered.load(.acquire)) std.Thread.yield() catch {};
    const active = snapshot();
    const native_before = before.work(.native_compilation);
    const native_active = active.work(.native_compilation);
    const wasm_before = before.work(.wasm_compilation);
    const wasm_active = active.work(.wasm_compilation);
    try std.testing.expectEqual(native_before.requests + 1, native_active.requests);
    try std.testing.expectEqual(native_before.starts + 1, native_active.starts);
    try std.testing.expectEqual(native_before.active + 1, native_active.active);
    try std.testing.expectEqual(native_before.typed_slot_reuses + 1, native_active.typed_slot_reuses);
    try std.testing.expectEqual(wasm_before.requests + 1, wasm_active.requests);
    try std.testing.expectEqual(wasm_before.starts + 1, wasm_active.starts);
    try std.testing.expectEqual(wasm_before.active + 1, wasm_active.active);
    try std.testing.expectEqual(wasm_before.nested_reuses + 1, wasm_active.nested_reuses);
    try std.testing.expectEqual(before.scheduler.internal_work_general_active, active.scheduler.internal_work_general_active);
    try std.testing.expectEqual(before.scheduler.host_work_reserved_active, active.scheduler.host_work_reserved_active);
    try std.testing.expectEqual(active.scheduler.active_slots, active.scheduledGeneralTotal());

    release.store(true, .release);
    thread.join();
    const after = snapshot();
    try std.testing.expectEqual(native_before.active, after.work(.native_compilation).active);
    try std.testing.expectEqual(native_before.completions + 1, after.work(.native_compilation).completions);
    try std.testing.expectEqual(wasm_before.active, after.work(.wasm_compilation).active);
    try std.testing.expectEqual(wasm_before.completions + 1, after.work(.wasm_compilation).completions);
    try std.testing.expectEqual(before.scheduler.active_slots, after.scheduler.active_slots);
}

test "mixed resource pressure reconciles threads work scratch cancellation and blocking" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const before = snapshot();
    const previous_scheduler = setSchedulerLimits(.{ .max_runnable_threads = 2 });
    defer _ = setSchedulerLimits(previous_scheduler);
    var scratch_limits = ScratchLimits{};
    scratch_limits.max_total_bytes = before.scratch.current_bytes + 96;
    for (&scratch_limits.max_domain_bytes, before.scratch.domains) |*limit, domain|
        limit.* = domain.current_bytes + 96;
    const previous_scratch = setScratchLimits(scratch_limits);
    defer _ = setScratchLimits(previous_scratch);

    const WaitGate = struct {
        mutex: std.Io.Mutex = .init,
        cond: std.Io.Condition = .init,
        released: bool = false,

        fn wait(self: *@This()) void {
            const io = engine_io.get();
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            while (!self.released) {
                var blocking = beginBlocking();
                defer blocking.endWithMutex(&self.mutex, io);
                self.cond.waitUncancelable(io, &self.mutex);
            }
        }

        fn open(self: *@This()) void {
            const io = engine_io.get();
            self.mutex.lockUncancelable(io);
            self.released = true;
            self.cond.broadcast(io);
            self.mutex.unlock(io);
        }
    };
    var marker_entered = std.atomic.Value(bool).init(false);
    var marker_block = std.atomic.Value(bool).init(false);
    var marker_gate = WaitGate{};
    var thread_entered = std.atomic.Value(bool).init(false);
    var thread_release = std.atomic.Value(bool).init(false);
    var watchdog_runs = std.atomic.Value(u64).init(0);
    var watchdog_release = std.atomic.Value(bool).init(false);
    var script_runs = std.atomic.Value(u64).init(0);
    var script_release = std.atomic.Value(bool).init(false);
    var canceled_runs = std.atomic.Value(u64).init(0);
    var host_work_entered = std.atomic.Value(bool).init(false);
    var host_work_release = std.atomic.Value(bool).init(false);
    var agent_cancellation = StartCancellation{};
    var module_cancellation = StartCancellation{};
    var handles: [7]?std.Thread = @splat(null);
    defer {
        marker_block.store(true, .release);
        marker_gate.open();
        thread_release.store(true, .release);
        watchdog_release.store(true, .release);
        script_release.store(true, .release);
        host_work_release.store(true, .release);
        _ = agent_cancellation.cancel();
        _ = module_cancellation.cancel();
        _ = setSchedulerLimits(.{});
        for (&handles) |*handle| if (handle.*) |thread| {
            thread.join();
            handle.* = null;
        };
    }

    const Marker = struct {
        fn run(entered: *std.atomic.Value(bool), block: *std.atomic.Value(bool), gate: *WaitGate) void {
            var scratch = ScratchAllocator.init(.gc_auxiliary, std.heap.page_allocator);
            defer scratch.deinit();
            const memory = scratch.allocator().alloc(u8, 32) catch return;
            defer scratch.allocator().free(memory);
            var work = beginInternalWork(.native_compilation);
            defer work.end();
            entered.store(true, .release);
            while (!block.load(.acquire)) std.atomic.spinLoopHint();
            gate.wait();
        }
    };
    const JsThread = struct {
        fn run(entered: *std.atomic.Value(bool), release: *std.atomic.Value(bool)) void {
            var scratch = ScratchAllocator.init(.native_compilation, std.heap.page_allocator);
            defer scratch.deinit();
            const memory = scratch.allocator().alloc(u8, 32) catch return;
            defer scratch.allocator().free(memory);
            var work = beginInternalWork(.wasm_compilation);
            defer work.end();
            entered.store(true, .release);
            while (!release.load(.acquire)) std.atomic.spinLoopHint();
        }
    };
    const Queued = struct {
        fn run(runs: *std.atomic.Value(u64), release: *std.atomic.Value(bool)) void {
            _ = runs.fetchAdd(1, .release);
            while (!release.load(.acquire)) std.atomic.spinLoopHint();
        }
        fn canceled(runs: *std.atomic.Value(u64)) void {
            _ = runs.fetchAdd(1, .release);
        }
    };
    const HostWork = struct {
        fn run(entered: *std.atomic.Value(bool), release: *std.atomic.Value(bool)) void {
            var work = beginInternalWork(.native_compilation);
            defer work.end();
            entered.store(true, .release);
            while (!release.load(.acquire)) std.atomic.spinLoopHint();
        }
    };

    handles[0] = try spawn(.concurrent_gc_marker, .{}, Marker.run, .{ &marker_entered, &marker_block, &marker_gate });
    handles[1] = try spawn(.javascript_thread, .{}, JsThread.run, .{ &thread_entered, &thread_release });
    const io = engine_io.get();
    const holders_deadline = std.Io.Timestamp.now(io, .awake).nanoseconds + 10 * std.time.ns_per_s;
    while ((!marker_entered.load(.acquire) or !thread_entered.load(.acquire)) and
        std.Io.Timestamp.now(io, .awake).nanoseconds < holders_deadline)
        std.Thread.yield() catch {};
    try std.testing.expect(marker_entered.load(.acquire));
    try std.testing.expect(thread_entered.load(.acquire));

    var wasm_scratch = ScratchAllocator.init(.wasm_compilation, std.heap.page_allocator);
    defer wasm_scratch.deinit();
    const wasm_memory = try wasm_scratch.allocator().alloc(u8, 32);
    var wasm_memory_live = true;
    defer if (wasm_memory_live) wasm_scratch.allocator().free(wasm_memory);

    handles[2] = try std.Thread.spawn(.{}, HostWork.run, .{ &host_work_entered, &host_work_release });
    const host_queued_deadline = std.Io.Timestamp.now(io, .awake).nanoseconds + 10 * std.time.ns_per_s;
    while (snapshot().work(.native_compilation).waiters != before.work(.native_compilation).waiters + 1 and
        std.Io.Timestamp.now(io, .awake).nanoseconds < host_queued_deadline)
        std.Thread.yield() catch {};
    try std.testing.expectEqual(before.work(.native_compilation).waiters + 1, snapshot().work(.native_compilation).waiters);
    handles[3] = try spawn(.execution_watchdog, .{}, Queued.run, .{ &watchdog_runs, &watchdog_release });
    handles[4] = try spawnCancelable(.test262_agent, .{}, &agent_cancellation, Queued.run, .{ &canceled_runs, &watchdog_release }, Queued.canceled, .{&canceled_runs});
    handles[5] = try spawn(.script_worker, .{}, Queued.run, .{ &script_runs, &script_release });
    handles[6] = try spawnCancelable(.module_worker, .{}, &module_cancellation, Queued.run, .{ &canceled_runs, &script_release }, Queued.canceled, .{&canceled_runs});

    const pressure_deadline = std.Io.Timestamp.now(io, .awake).nanoseconds + 10 * std.time.ns_per_s;
    var pressured = snapshot();
    while ((pressured.scheduler.priority(.safety).waiters != before.scheduler.priority(.safety).waiters + 1 or
        pressured.scheduler.priority(.foreground).waiters != before.scheduler.priority(.foreground).waiters + 1 or
        pressured.scheduler.priority(.background).waiters != before.scheduler.priority(.background).waiters + 2 or
        pressured.work(.native_compilation).waiters != before.work(.native_compilation).waiters + 1) and
        std.Io.Timestamp.now(io, .awake).nanoseconds < pressure_deadline)
    {
        std.Thread.yield() catch {};
        pressured = snapshot();
    }
    try std.testing.expectEqual(before.scheduler.active_slots + 2, pressured.scheduler.active_slots);
    try std.testing.expectEqual(before.scheduler.slot_waiters + 5, pressured.scheduler.slot_waiters);
    try std.testing.expectEqual(before.scheduler.priority(.safety).waiters + 1, pressured.scheduler.priority(.safety).waiters);
    try std.testing.expectEqual(before.scheduler.priority(.foreground).waiters + 1, pressured.scheduler.priority(.foreground).waiters);
    try std.testing.expectEqual(before.scheduler.priority(.background).waiters + 2, pressured.scheduler.priority(.background).waiters);
    try std.testing.expectEqual(before.work(.native_compilation).active + 1, pressured.work(.native_compilation).active);
    try std.testing.expectEqual(before.work(.native_compilation).waiters + 1, pressured.work(.native_compilation).waiters);
    try std.testing.expectEqual(before.work(.wasm_compilation).active + 1, pressured.work(.wasm_compilation).active);
    for (before.scratch.domains, pressured.scratch.domains) |before_domain, pressured_domain|
        try std.testing.expectEqual(before_domain.current_bytes + 32, pressured_domain.current_bytes);
    try std.testing.expectEqual(before.scratch.current_bytes + 96, pressured.scratch.current_bytes);

    var denied = ScratchAllocator.init(.gc_auxiliary, std.heap.page_allocator);
    defer denied.deinit();
    try std.testing.expectError(error.OutOfMemory, denied.allocator().alloc(u8, 1));
    const denied_state = snapshot();
    try std.testing.expectEqual(
        before.scratch.domain(.gc_auxiliary).policy_rejections + 1,
        denied_state.scratch.domain(.gc_auxiliary).policy_rejections,
    );
    wasm_scratch.allocator().free(wasm_memory);
    wasm_memory_live = false;

    try std.testing.expect(agent_cancellation.cancel());
    try std.testing.expect(module_cancellation.cancel());
    handles[4].?.join();
    handles[4] = null;
    handles[6].?.join();
    handles[6] = null;
    try std.testing.expectEqual(@as(u64, 2), canceled_runs.load(.acquire));

    marker_block.store(true, .release);
    // The weighted cursor is process-wide, so the first released slot may
    // select safety or the older background host-work ticket. Drive either
    // legal choice; a background grant must still preserve ticket order and
    // the next grant must service the continuously queued watchdog.
    const first_grant_deadline = std.Io.Timestamp.now(io, .awake).nanoseconds + 10 * std.time.ns_per_s;
    while (watchdog_runs.load(.acquire) != 1 and !host_work_entered.load(.acquire) and
        std.Io.Timestamp.now(io, .awake).nanoseconds < first_grant_deadline)
        std.Thread.yield() catch {};
    try std.testing.expect(watchdog_runs.load(.acquire) == 1 or host_work_entered.load(.acquire));
    try std.testing.expectEqual(@as(u64, 0), script_runs.load(.acquire));
    if (host_work_entered.load(.acquire)) {
        host_work_release.store(true, .release);
        handles[2].?.join();
        handles[2] = null;
    }
    const watchdog_deadline = std.Io.Timestamp.now(io, .awake).nanoseconds + 10 * std.time.ns_per_s;
    while (watchdog_runs.load(.acquire) != 1 and std.Io.Timestamp.now(io, .awake).nanoseconds < watchdog_deadline)
        std.Thread.yield() catch {};
    try std.testing.expectEqual(@as(u64, 1), watchdog_runs.load(.acquire));
    try std.testing.expectEqual(before.resource(.concurrent_gc_marker).blocked + 1, snapshot().resource(.concurrent_gc_marker).blocked);

    watchdog_release.store(true, .release);
    handles[3].?.join();
    handles[3] = null;
    if (handles[2] != null) {
        const host_deadline = std.Io.Timestamp.now(io, .awake).nanoseconds + 10 * std.time.ns_per_s;
        while (!host_work_entered.load(.acquire) and std.Io.Timestamp.now(io, .awake).nanoseconds < host_deadline)
            std.Thread.yield() catch {};
        try std.testing.expect(host_work_entered.load(.acquire));
        try std.testing.expectEqual(before.scheduler.internal_work_general_active + 1, snapshot().scheduler.internal_work_general_active);

        host_work_release.store(true, .release);
        handles[2].?.join();
        handles[2] = null;
    }
    const script_deadline = std.Io.Timestamp.now(io, .awake).nanoseconds + 10 * std.time.ns_per_s;
    while (script_runs.load(.acquire) != 1 and std.Io.Timestamp.now(io, .awake).nanoseconds < script_deadline)
        std.Thread.yield() catch {};
    try std.testing.expectEqual(@as(u64, 1), script_runs.load(.acquire));
    script_release.store(true, .release);
    handles[5].?.join();
    handles[5] = null;

    marker_gate.open();
    handles[0].?.join();
    handles[0] = null;
    thread_release.store(true, .release);
    handles[1].?.join();
    handles[1] = null;

    const after = snapshot();
    for (std.meta.tags(Kind)) |kind| {
        try std.testing.expectEqual(before.resource(kind).live, after.resource(kind).live);
        try std.testing.expectEqual(before.resource(kind).runnable, after.resource(kind).runnable);
        try std.testing.expectEqual(before.resource(kind).blocked, after.resource(kind).blocked);
        try std.testing.expectEqual(before.resource(kind).configured_stack_bytes, after.resource(kind).configured_stack_bytes);
    }
    for (std.meta.tags(InternalWorkKind)) |kind| {
        try std.testing.expectEqual(before.work(kind).active, after.work(kind).active);
        try std.testing.expectEqual(before.work(kind).waiters, after.work(kind).waiters);
    }
    try std.testing.expectEqual(before.scheduler.active_slots, after.scheduler.active_slots);
    try std.testing.expectEqual(before.scheduler.slot_waiters, after.scheduler.slot_waiters);
    try std.testing.expectEqual(before.scheduler.internal_work_general_active, after.scheduler.internal_work_general_active);
    try std.testing.expectEqual(before.scheduler.host_work_reserved_active, after.scheduler.host_work_reserved_active);
    try std.testing.expectEqual(before.scratch.current_bytes, after.scratch.current_bytes);
    for (before.scratch.domains, after.scratch.domains) |before_domain, after_domain|
        try std.testing.expectEqual(before_domain.current_bytes, after_domain.current_bytes);
    try std.testing.expectEqual(before.resource(.test262_agent).start_cancellations + 1, after.resource(.test262_agent).start_cancellations);
    try std.testing.expectEqual(before.resource(.module_worker).start_cancellations + 1, after.resource(.module_worker).start_cancellations);

    const readmitted = try wasm_scratch.allocator().alloc(u8, 96);
    wasm_scratch.allocator().free(readmitted);
    try std.testing.expectEqual(before.scratch.current_bytes, snapshot().scratch.current_bytes);
}

test "host internal work uses one reservation and queues excess background work" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const previous = setSchedulerLimits(.{ .max_runnable_threads = 1 });
    defer _ = setSchedulerLimits(previous);
    const io = engine_io.get();
    coordinator.mutex.lockUncancelable(io);
    std.debug.assert(coordinator.active_slots.load(.monotonic) == 0 and !hasQueuedWaitersLocked());
    beginMutation();
    storeAutomaticPolicyState(automaticPolicy(2));
    finishMutation();
    coordinator.mutex.unlock(io);

    const before = snapshot();
    var entered = std.atomic.Value(u64).init(0);
    var active = std.atomic.Value(u64).init(0);
    var peak = std.atomic.Value(u64).init(0);
    var phase = std.atomic.Value(u64).init(0);
    const Worker = struct {
        fn run(entered_count: *std.atomic.Value(u64), active_count: *std.atomic.Value(u64), peak_count: *std.atomic.Value(u64), phase_gate: *std.atomic.Value(u64)) void {
            var work = beginInternalWork(.native_compilation);
            defer work.end();
            const ordinal = entered_count.fetchAdd(1, .acq_rel);
            const now_active = active_count.fetchAdd(1, .acq_rel) + 1;
            recordPeak(peak_count, now_active);
            const required_phase: u64 = if (ordinal == 0) 1 else 2;
            while (phase_gate.load(.acquire) < required_phase) std.atomic.spinLoopHint();
            _ = active_count.fetchSub(1, .acq_rel);
        }
    };
    var threads: [3]std.Thread = undefined;
    var spawned: usize = 0;
    defer {
        phase.store(2, .release);
        for (threads[0..spawned]) |thread| thread.join();
    }
    for (&threads) |*thread| {
        thread.* = try std.Thread.spawn(.{}, Worker.run, .{ &entered, &active, &peak, &phase });
        spawned += 1;
    }

    const deadline = std.Io.Timestamp.now(io, .awake).nanoseconds + 5 * std.time.ns_per_s;
    var pressured = snapshot();
    while ((entered.load(.acquire) != 2 or pressured.work(.native_compilation).waiters != before.work(.native_compilation).waiters + 1) and
        std.Io.Timestamp.now(io, .awake).nanoseconds < deadline)
    {
        std.Thread.yield() catch {};
        pressured = snapshot();
    }
    const work_before = before.work(.native_compilation);
    const work_pressured = pressured.work(.native_compilation);
    try std.testing.expectEqual(@as(u64, 2), entered.load(.acquire));
    try std.testing.expectEqual(work_before.requests + 3, work_pressured.requests);
    try std.testing.expectEqual(work_before.starts + 2, work_pressured.starts);
    try std.testing.expectEqual(work_before.active + 2, work_pressured.active);
    try std.testing.expectEqual(work_before.waiters + 1, work_pressured.waiters);
    try std.testing.expectEqual(work_before.waits + 1, work_pressured.waits);
    try std.testing.expectEqual(before.scheduler.internal_work_general_active + 1, pressured.scheduler.internal_work_general_active);
    try std.testing.expectEqual(before.scheduler.host_work_reserved_active + 1, pressured.scheduler.host_work_reserved_active);
    try std.testing.expectEqual(before.scheduledCpuTotal() + 2, pressured.scheduledCpuTotal());

    phase.store(1, .release);
    const resume_deadline = std.Io.Timestamp.now(io, .awake).nanoseconds + 5 * std.time.ns_per_s;
    while (entered.load(.acquire) != 3 and std.Io.Timestamp.now(io, .awake).nanoseconds < resume_deadline)
        std.Thread.yield() catch {};
    try std.testing.expectEqual(@as(u64, 3), entered.load(.acquire));
    const resumed = snapshot().work(.native_compilation);
    try std.testing.expectEqual(work_before.starts + 3, resumed.starts);
    try std.testing.expectEqual(work_before.completions + 1, resumed.completions);
    try std.testing.expectEqual(work_before.active + 2, resumed.active);
    try std.testing.expectEqual(work_before.waiters, resumed.waiters);

    phase.store(2, .release);
    for (threads) |thread| thread.join();
    spawned = 0;
    const after = snapshot();
    const work_after = after.work(.native_compilation);
    try std.testing.expectEqual(@as(u64, 2), peak.load(.acquire));
    try std.testing.expectEqual(work_before.requests + 3, work_after.requests);
    try std.testing.expectEqual(work_before.starts + 3, work_after.starts);
    try std.testing.expectEqual(work_before.completions + 3, work_after.completions);
    try std.testing.expectEqual(work_before.active, work_after.active);
    try std.testing.expectEqual(work_before.waiters, work_after.waiters);
    try std.testing.expectEqual(work_before.waits + 1, work_after.waits);
    try std.testing.expect(work_after.wait_ns > work_before.wait_ns);
    try std.testing.expectEqual(@as(u64, 3), work_after.host_reserved_admissions - work_before.host_reserved_admissions +
        work_after.general_slot_admissions - work_before.general_slot_admissions);
    try std.testing.expect(work_after.host_reserved_admissions > work_before.host_reserved_admissions);
    try std.testing.expect(work_after.general_slot_admissions > work_before.general_slot_admissions);
    try std.testing.expectEqual(before.scheduler.active_slots, after.scheduler.active_slots);
    try std.testing.expectEqual(before.scheduler.internal_work_general_active, after.scheduler.internal_work_general_active);
    try std.testing.expectEqual(before.scheduler.host_work_reserved_active, after.scheduler.host_work_reserved_active);
}

test "runtime scheduler derives automatic capacity and exposes fixed overrides" {
    try std.testing.expectEqualDeep(AutomaticPolicy{
        .host_logical_cpus = 1,
        .host_reservation = 0,
        .effective_max_runnable_threads = 1,
    }, automaticPolicy(1));
    try std.testing.expectEqualDeep(AutomaticPolicy{
        .host_logical_cpus = 2,
        .host_reservation = 1,
        .effective_max_runnable_threads = 1,
    }, automaticPolicy(2));
    try std.testing.expectEqualDeep(AutomaticPolicy{
        .host_logical_cpus = 64,
        .host_reservation = 1,
        .effective_max_runnable_threads = 63,
    }, automaticPolicy(64));

    const previous = setSchedulerLimits(.{});
    defer _ = setSchedulerLimits(previous);
    const automatic = snapshot().scheduler;
    try std.testing.expectEqual(SchedulerPolicy.automatic, automatic.policy);
    try std.testing.expectEqual(@as(?u64, null), automatic.configured_max_runnable_threads);
    try std.testing.expect(automatic.host_logical_cpus >= 1);
    const expected = automaticPolicy(automatic.host_logical_cpus);
    try std.testing.expectEqual(expected.host_reservation, automatic.automatic_host_reservation);
    try std.testing.expectEqual(expected.effective_max_runnable_threads, automatic.effective_max_runnable_threads);

    const automatic_limits = setSchedulerLimits(.{ .max_runnable_threads = std.math.maxInt(u64) });
    try std.testing.expectEqual(@as(?u64, null), automatic_limits.max_runnable_threads);
    const unlimited = snapshot().scheduler;
    try std.testing.expectEqual(SchedulerPolicy.fixed, unlimited.policy);
    try std.testing.expectEqual(@as(?u64, std.math.maxInt(u64)), unlimited.configured_max_runnable_threads);
    try std.testing.expectEqual(std.math.maxInt(u64), unlimited.effective_max_runnable_threads);

    const unlimited_limits = setSchedulerLimits(automatic_limits);
    try std.testing.expectEqual(@as(?u64, std.math.maxInt(u64)), unlimited_limits.max_runnable_threads);
    const restored = snapshot().scheduler;
    try std.testing.expectEqual(SchedulerPolicy.automatic, restored.policy);
    try std.testing.expectEqual(@as(?u64, null), restored.configured_max_runnable_threads);
    try std.testing.expectEqual(restored.active_slots, snapshot().runnableTotal());
}

test "runtime scheduler grants weighted priorities with FIFO class order" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    try std.testing.expectEqual(Priority.safety, priorityFor(.concurrent_gc_marker));
    try std.testing.expectEqual(Priority.safety, priorityFor(.execution_watchdog));
    try std.testing.expectEqual(Priority.foreground, priorityFor(.javascript_thread));
    try std.testing.expectEqual(Priority.foreground, priorityFor(.test262_agent));
    try std.testing.expectEqual(Priority.background, priorityFor(.script_worker));
    try std.testing.expectEqual(Priority.background, priorityFor(.module_worker));

    const previous = setSchedulerLimits(.{ .max_runnable_threads = 0 });
    var threads: [14]std.Thread = undefined;
    var spawned: usize = 0;
    var output: [14]u64 = @splat(std.math.maxInt(u64));
    var output_count = std.atomic.Value(u64).init(0);
    defer {
        _ = setSchedulerLimits(.{});
        for (threads[0..spawned]) |thread| thread.join();
        _ = setSchedulerLimits(previous);
    }

    const io = engine_io.get();
    coordinator.mutex.lockUncancelable(io);
    std.debug.assert(!hasQueuedWaitersLocked() and coordinator.active_slots.load(.monotonic) == 0);
    coordinator.schedule_cursor = 0;
    coordinator.mutex.unlock(io);

    const Worker = struct {
        fn run(id: u64, count: *std.atomic.Value(u64), values: *[14]u64) void {
            const index: usize = @intCast(count.fetchAdd(1, .acq_rel));
            values[index] = id;
        }
    };
    const before = snapshot().scheduler;
    const deadline = std.Io.Timestamp.now(io, .awake).nanoseconds + 5 * std.time.ns_per_s;
    for (0..8) |index| {
        threads[spawned] = try spawn(.execution_watchdog, .{}, Worker.run, .{ 100 + index, &output_count, &output });
        spawned += 1;
        while (snapshot().scheduler.slot_waiters != before.slot_waiters + spawned and
            std.Io.Timestamp.now(io, .awake).nanoseconds < deadline)
            std.Thread.yield() catch {};
    }
    for (0..4) |index| {
        threads[spawned] = try spawn(.javascript_thread, .{}, Worker.run, .{ 200 + index, &output_count, &output });
        spawned += 1;
        while (snapshot().scheduler.slot_waiters != before.slot_waiters + spawned and
            std.Io.Timestamp.now(io, .awake).nanoseconds < deadline)
            std.Thread.yield() catch {};
    }
    for (0..2) |index| {
        threads[spawned] = try spawn(.script_worker, .{}, Worker.run, .{ 300 + index, &output_count, &output });
        spawned += 1;
        while (snapshot().scheduler.slot_waiters != before.slot_waiters + spawned and
            std.Io.Timestamp.now(io, .awake).nanoseconds < deadline)
            std.Thread.yield() catch {};
    }
    const queued = snapshot().scheduler;
    try std.testing.expectEqual(before.slot_waiters + threads.len, queued.slot_waiters);
    try std.testing.expectEqual(before.priority(.safety).waiters + 8, queued.priority(.safety).waiters);
    try std.testing.expectEqual(before.priority(.foreground).waiters + 4, queued.priority(.foreground).waiters);
    try std.testing.expectEqual(before.priority(.background).waiters + 2, queued.priority(.background).waiters);

    _ = setSchedulerLimits(.{ .max_runnable_threads = 1 });
    for (&threads) |*thread| thread.join();
    spawned = 0;
    try std.testing.expectEqual(@as(u64, output.len), output_count.load(.acquire));
    try std.testing.expectEqualSlices(u64, &.{ 100, 101, 102, 103, 200, 201, 300, 104, 105, 106, 107, 202, 203, 301 }, &output);

    const after = snapshot().scheduler;
    try std.testing.expectEqual(before.slot_waiters, after.slot_waiters);
    try std.testing.expectEqual(before.priority(.safety).grants + 8, after.priority(.safety).grants);
    try std.testing.expectEqual(before.priority(.foreground).grants + 4, after.priority(.foreground).grants);
    try std.testing.expectEqual(before.priority(.background).grants + 2, after.priority(.background).grants);
    try std.testing.expectEqual(after.active_slots, snapshot().runnableTotal());
}

test "runtime scheduler cancels typed starts at every queue position" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const previous = setSchedulerLimits(.{ .max_runnable_threads = 0 });
    var restored = false;
    defer if (!restored) {
        _ = setSchedulerLimits(previous);
    };

    const before = snapshot();
    var cancellations: [3]StartCancellation = @splat(.{});
    var ran = std.atomic.Value(u64).init(0);
    var canceled = std.atomic.Value(u64).init(0);
    const Entry = struct {
        fn run(count: *std.atomic.Value(u64)) void {
            _ = count.fetchAdd(1, .release);
        }
        fn cancel(count: *std.atomic.Value(u64)) void {
            _ = count.fetchAdd(1, .release);
        }
    };
    var threads: [3]std.Thread = undefined;
    for (&threads, 0..) |*thread, index| {
        thread.* = try spawnCancelable(
            .script_worker,
            .{},
            &cancellations[index],
            Entry.run,
            .{&ran},
            Entry.cancel,
            .{&canceled},
        );
        const deadline = std.Io.Timestamp.now(engine_io.get(), .awake).nanoseconds + std.time.ns_per_s;
        while (snapshot().scheduler.slot_waiters != before.scheduler.slot_waiters + index + 1 and
            std.Io.Timestamp.now(engine_io.get(), .awake).nanoseconds < deadline)
            std.Thread.yield() catch {};
        try std.testing.expectEqual(before.scheduler.slot_waiters + index + 1, snapshot().scheduler.slot_waiters);
    }

    // Remove the middle, then the head, then the tail. Each canceled OS
    // thread must finish while runnable capacity remains paused at zero.
    try std.testing.expect(cancellations[1].cancel());
    try std.testing.expect(cancellations[0].cancel());
    try std.testing.expect(cancellations[2].cancel());
    try std.testing.expect(!cancellations[1].cancel());
    for (threads) |thread| thread.join();

    const after = snapshot();
    const resource_before = before.resource(.script_worker);
    const resource_after = after.resource(.script_worker);
    const priority_before = before.scheduler.priority(.background);
    const priority_after = after.scheduler.priority(.background);
    try std.testing.expectEqual(@as(u64, 0), ran.load(.acquire));
    try std.testing.expectEqual(@as(u64, 3), canceled.load(.acquire));
    try std.testing.expectEqual(resource_before.starts + 3, resource_after.starts);
    try std.testing.expectEqual(resource_before.completions + 3, resource_after.completions);
    try std.testing.expectEqual(resource_before.start_cancellations + 3, resource_after.start_cancellations);
    try std.testing.expectEqual(resource_before.live, resource_after.live);
    try std.testing.expectEqual(resource_before.blocked, resource_after.blocked);
    try std.testing.expectEqual(resource_before.configured_stack_bytes, resource_after.configured_stack_bytes);
    try std.testing.expectEqual(before.scheduler.slot_waiters, after.scheduler.slot_waiters);
    try std.testing.expectEqual(priority_before.waiters, priority_after.waiters);
    try std.testing.expectEqual(priority_before.grants, priority_after.grants);
    try std.testing.expectEqual(priority_before.cancellations + 3, priority_after.cancellations);
    try std.testing.expectEqual(before.scheduler.active_slots, after.scheduler.active_slots);

    _ = setSchedulerLimits(previous);
    restored = true;
}

test "runtime scheduler grant and start cancellation have one winner" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const previous = setSchedulerLimits(.{ .max_runnable_threads = 0 });
    defer _ = setSchedulerLimits(previous);
    var ran = std.atomic.Value(u64).init(0);
    var canceled = std.atomic.Value(u64).init(0);
    const Entry = struct {
        fn run(count: *std.atomic.Value(u64)) void {
            _ = count.fetchAdd(1, .release);
        }
        fn cancel(count: *std.atomic.Value(u64)) void {
            _ = count.fetchAdd(1, .release);
        }
        fn grant() void {
            _ = setSchedulerLimits(.{ .max_runnable_threads = 1 });
        }
        fn cancelStart(value: *StartCancellation) void {
            _ = value.cancel();
        }
    };

    for (0..32) |_| {
        _ = setSchedulerLimits(.{ .max_runnable_threads = 0 });
        const before_waiters = snapshot().scheduler.slot_waiters;
        var cancellation = StartCancellation{};
        const thread = try spawnCancelable(
            .script_worker,
            .{},
            &cancellation,
            Entry.run,
            .{&ran},
            Entry.cancel,
            .{&canceled},
        );
        const deadline = std.Io.Timestamp.now(engine_io.get(), .awake).nanoseconds + std.time.ns_per_s;
        while (snapshot().scheduler.slot_waiters == before_waiters and
            std.Io.Timestamp.now(engine_io.get(), .awake).nanoseconds < deadline)
            std.Thread.yield() catch {};
        try std.testing.expectEqual(before_waiters + 1, snapshot().scheduler.slot_waiters);

        const grant = try std.Thread.spawn(.{}, Entry.grant, .{});
        const cancel = try std.Thread.spawn(.{}, Entry.cancelStart, .{&cancellation});
        grant.join();
        cancel.join();
        thread.join();
    }

    try std.testing.expectEqual(@as(u64, 32), ran.load(.acquire) + canceled.load(.acquire));
}

test "runtime scheduler bounds runnable slots and wakes policy waiters" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const before = snapshot();
    try std.testing.expectEqual(before.scheduler.active_slots, before.runnableTotal());
    const previous = setSchedulerLimits(.{ .max_runnable_threads = 2 });
    var phase = std.atomic.Value(u64).init(0);
    var entered = std.atomic.Value(u64).init(0);
    var active = std.atomic.Value(u64).init(0);
    var max_active = std.atomic.Value(u64).init(0);
    const Worker = struct {
        fn run(phase_gate: *std.atomic.Value(u64), entered_count: *std.atomic.Value(u64), active_count: *std.atomic.Value(u64), peak: *std.atomic.Value(u64)) void {
            const ordinal = entered_count.fetchAdd(1, .acq_rel);
            const now_active = active_count.fetchAdd(1, .acq_rel) + 1;
            recordPeak(peak, now_active);
            const required_phase: u64 = if (ordinal < 2) 1 else 2;
            while (phase_gate.load(.acquire) < required_phase) std.atomic.spinLoopHint();
            _ = active_count.fetchSub(1, .acq_rel);
        }
    };
    var threads: [4]std.Thread = undefined;
    var spawned: usize = 0;
    var paused_thread: ?std.Thread = null;
    defer {
        phase.store(2, .release);
        _ = setSchedulerLimits(.{});
        for (threads[0..spawned]) |thread| thread.join();
        if (paused_thread) |thread| thread.join();
        _ = setSchedulerLimits(previous);
    }
    for (&threads) |*thread| {
        thread.* = try spawn(.script_worker, .{}, Worker.run, .{ &phase, &entered, &active, &max_active });
        spawned += 1;
    }
    const first_deadline = std.Io.Timestamp.now(engine_io.get(), .awake).nanoseconds + 5 * std.time.ns_per_s;
    while (entered.load(.acquire) != 2 and std.Io.Timestamp.now(engine_io.get(), .awake).nanoseconds < first_deadline)
        std.Thread.yield() catch {};
    var pressured = snapshot();
    while (pressured.scheduler.slot_waiters != before.scheduler.slot_waiters + 2 and
        std.Io.Timestamp.now(engine_io.get(), .awake).nanoseconds < first_deadline)
    {
        std.Thread.yield() catch {};
        pressured = snapshot();
    }
    try std.testing.expectEqual(@as(u64, 2), entered.load(.acquire));
    try std.testing.expectEqual(before.scheduler.active_slots + 2, pressured.scheduler.active_slots);
    try std.testing.expectEqual(before.scheduler.slot_waiters + 2, pressured.scheduler.slot_waiters);
    try std.testing.expectEqual(pressured.scheduler.active_slots, pressured.runnableTotal());
    const pressured_workers = pressured.resource(.script_worker);
    const before_workers = before.resource(.script_worker);
    try std.testing.expectEqual(before_workers.runnable + 2, pressured_workers.runnable);
    try std.testing.expectEqual(before_workers.blocked + 2, pressured_workers.blocked);

    phase.store(1, .release);
    const second_deadline = std.Io.Timestamp.now(engine_io.get(), .awake).nanoseconds + 5 * std.time.ns_per_s;
    while (entered.load(.acquire) != 4 and std.Io.Timestamp.now(engine_io.get(), .awake).nanoseconds < second_deadline)
        std.Thread.yield() catch {};
    try std.testing.expectEqual(@as(u64, 4), entered.load(.acquire));
    const second = snapshot();
    try std.testing.expectEqual(before.scheduler.active_slots + 2, second.scheduler.active_slots);
    try std.testing.expectEqual(before.scheduler.slot_waiters, second.scheduler.slot_waiters);
    try std.testing.expectEqual(second.scheduler.active_slots, second.runnableTotal());
    try std.testing.expectEqual(@as(u64, 2), max_active.load(.acquire));
    phase.store(2, .release);
    for (&threads) |*thread| thread.join();
    spawned = 0;

    _ = setSchedulerLimits(.{ .max_runnable_threads = 0 });
    var ran = std.atomic.Value(bool).init(false);
    const Paused = struct {
        fn run(flag: *std.atomic.Value(bool)) void {
            flag.store(true, .release);
        }
    };
    paused_thread = try spawn(.module_worker, .{}, Paused.run, .{&ran});
    const zero_deadline = std.Io.Timestamp.now(engine_io.get(), .awake).nanoseconds + 5 * std.time.ns_per_s;
    var paused = snapshot();
    while (paused.scheduler.slot_waiters == before.scheduler.slot_waiters and
        std.Io.Timestamp.now(engine_io.get(), .awake).nanoseconds < zero_deadline)
    {
        std.Thread.yield() catch {};
        paused = snapshot();
    }
    try std.testing.expect(!ran.load(.acquire));
    try std.testing.expectEqual(before.scheduler.active_slots, paused.scheduler.active_slots);
    try std.testing.expectEqual(before.scheduler.slot_waiters + 1, paused.scheduler.slot_waiters);
    _ = setSchedulerLimits(.{});
    paused_thread.?.join();
    paused_thread = null;
    try std.testing.expect(ran.load(.acquire));
    const after = snapshot();
    try std.testing.expectEqual(before.scheduler.active_slots, after.scheduler.active_slots);
    try std.testing.expectEqual(before.scheduler.slot_waiters, after.scheduler.slot_waiters);
    try std.testing.expectEqual(before.scheduler.slot_waits + 3, after.scheduler.slot_waits);
    try std.testing.expectEqual(SchedulerPolicy.automatic, after.scheduler.policy);
    try std.testing.expect(after.scheduler.effective_max_runnable_threads >= 1);
    try std.testing.expectEqual(after.scheduler.active_slots, after.runnableTotal());
}

test "runtime thread telemetry distinguishes failed and in-flight attempts" {
    const before = snapshot().resource(.module_worker);
    var reservation = try SpawnReservation(.module_worker).reserve(.{});
    const pending = snapshot().resource(.module_worker);
    try std.testing.expectEqual(before.attempts + 1, pending.attempts);
    try std.testing.expectEqual(before.in_flight_attempts + 1, pending.in_flight_attempts);
    try std.testing.expectEqual(pending.attempts, pending.starts + pending.spawn_failures + pending.admission_rejections + pending.in_flight_attempts);
    reservation.cancel();
    const after = snapshot().resource(.module_worker);
    try std.testing.expectEqual(before.in_flight_attempts, after.in_flight_attempts);
    try std.testing.expectEqual(before.spawn_failures + 1, after.spawn_failures);
    try std.testing.expectEqual(after.attempts, after.starts + after.spawn_failures + after.admission_rejections + after.in_flight_attempts);
}

test "runtime thread admission enforces thread and configured-stack limits" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const stack = std.Thread.SpawnConfig.default_stack_size;
    const previous = setLimits(.module_worker, .{ .max_threads = 2, .max_configured_stack_bytes = stack * 2 });
    defer _ = setLimits(.module_worker, previous);
    const before = snapshot().resource(.module_worker);
    var release = std.atomic.Value(bool).init(false);
    const Worker = struct {
        fn run(gate: *std.atomic.Value(bool)) void {
            while (!gate.load(.acquire)) std.atomic.spinLoopHint();
        }
    };
    const first = try spawn(.module_worker, .{}, Worker.run, .{&release});
    const second = try spawn(.module_worker, .{}, Worker.run, .{&release});
    try std.testing.expectError(error.ThreadQuotaExceeded, spawn(.module_worker, .{}, Worker.run, .{&release}));
    const pressured = snapshot().resource(.module_worker);
    try std.testing.expectEqual(before.admitted_threads + 2, pressured.admitted_threads);
    try std.testing.expectEqual(before.admitted_stack_bytes + stack * 2, pressured.admitted_stack_bytes);
    try std.testing.expectEqual(before.admission_rejections + 1, pressured.admission_rejections);

    _ = setLimits(.module_worker, .{ .max_threads = 0, .max_configured_stack_bytes = 0 });
    try std.testing.expectError(error.ThreadQuotaExceeded, spawn(.module_worker, .{}, Worker.run, .{&release}));
    release.store(true, .release);
    first.join();
    second.join();
    const after = snapshot().resource(.module_worker);
    try std.testing.expectEqual(before.admitted_threads, after.admitted_threads);
    try std.testing.expectEqual(before.admitted_stack_bytes, after.admitted_stack_bytes);
    try std.testing.expectEqual(before.admission_rejections + 2, after.admission_rejections);

    _ = setLimits(.module_worker, .{ .max_threads = 1, .max_configured_stack_bytes = stack - 1 });
    try std.testing.expectError(error.ThreadQuotaExceeded, spawn(.module_worker, .{}, Worker.run, .{&release}));
}
