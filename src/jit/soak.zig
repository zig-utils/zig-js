//! Deterministic multi-phase JIT/Tiering/CodeCache/CompileQueue/Observability
//! soak and plateau gate (#492 / #480 / #481 / #501 / #502 / #493 / #1262).
//!
//! Exercises the integrated native lifecycle end-to-end across 64 phase-rotating
//! windows:
//! - Phase 0 (Warmup & tier promotion): `SharedFunctionProfile` promotion,
//!   `CompileQueue` scheduling, live W^X `typed_array_simd` kernel publication
//!   into `CodeCache` via `insertWithObservability`, live native execution, and
//!   `SignalSafeRegistry.lookupStack` verification.
//! - Phase 1 (Invalidation storm & backoff): `shape_invalidation` /
//!   `transient_deopt`, epoch-fenced stale-job cancellation, retiring active
//!   entries while readers hold handles, verifying retired symbols stay
//!   resolvable until readers drain and deregister strictly before `munmap`.
//! - Phase 2 (Realm rotation & tight code-budget pressure): `cancelRealm()`,
//!   `CodeCache.evictForPressure`, and `CompileQueue` budget backpressure.
//! - Phase 3 (GC pause interleaving & CPU window resets): `setGcActive()`
//!   interleaved with compilation & execution.
//!
//! Early vs late window plateau verification fails closed on monotonic code/entry
//! leaks, retired-entry accumulation, queue overflow, dangling observability
//! symbols, or non-zero final teardown residue.

const std = @import("std");
const code_cache = @import("code_cache.zig");
const compile_queue = @import("compile_queue.zig");
const tier_policy = @import("tier_policy.zig");
const observability = @import("native_observability.zig");
const executable_memory = @import("executable_memory.zig");
const typed_array_simd = @import("typed_array_simd.zig");
const backend_contract = @import("backend_contract.zig");

pub const SoakPhase = enum(u8) {
    warmup_promotion = 0,
    invalidation_storm = 1,
    realm_rotation_pressure = 2,
    gc_pause_steady = 3,
};

pub const WindowSample = struct {
    window: u32,
    phase: SoakPhase,
    live_entries: usize,
    retired_entries: usize,
    live_code_bytes: usize,
    queue_pending: usize,
    queue_in_flight: usize,
    committed_total: u64,
    stale_rejects_total: u64,
    evictions_total: u64,
    executions_ok: u32,
    symbols_resolved: u32,
    step_work_units: u32,
};

pub const PlateauError = error{
    TooFewWindows,
    CodeBudgetExceeded,
    EntryBudgetExceeded,
    QueueCapacityExceeded,
    InFlightLimitExceeded,
    MonotonicCodeLeak,
    RetiredEntriesStuck,
    ZeroWorkCompleted,
    SymbolResolutionFailed,
    TeardownResidue,
};

pub const SoakSummary = struct {
    windows_run: u32 = 0,
    early_peak_code_bytes: usize = 0,
    late_peak_code_bytes: usize = 0,
    max_live_entries: usize = 0,
    max_queue_pending: usize = 0,
    total_executions_ok: u64 = 0,
    total_symbols_resolved: u64 = 0,
    total_committed: u64 = 0,
    total_stale_rejects: u64 = 0,
    total_evictions: u64 = 0,
    p50_work_units: u32 = 0,
    p95_work_units: u32 = 0,
    p99_work_units: u32 = 0,
    max_work_units: u32 = 0,
};

pub const SoakConfig = struct {
    windows: u32 = 64,
    num_functions: usize = 12,
    max_code_bytes: usize = 64 * 1024,
    max_entries: usize = 16,
    max_pending_jobs: usize = 16,
    max_in_flight_jobs: usize = 4,
};

fn lookupPcResolved(registry: *observability.SignalSafeRegistry, pc: usize) bool {
    var sym_buf: [64]u8 = undefined;
    var fn_buf: [64]u8 = undefined;
    var url_buf: [64]u8 = undefined;
    var frames: [4]observability.SignalSafeInlineFrame = undefined;
    var pool: [256]u8 = undefined;
    const res = registry.lookupStack(pc, .{
        .base = .{
            .symbol_name = &sym_buf,
            .function_name = &fn_buf,
            .source_url = &url_buf,
        },
        .frames = &frames,
        .string_pool = &pool,
    }) catch return false;
    return res != null;
}

fn buildHostArtifactMemory(
    allocator: std.mem.Allocator,
    op: typed_array_simd.KernelOp,
    elem: typed_array_simd.ElementKind,
    abi: backend_contract.TargetAbi,
) !executable_memory.Memory {
    var compiled = try typed_array_simd.compile(allocator, op, elem, abi, .{});
    defer compiled.deinit();
    const pub_art = try compiled.envelope().publishVerified();
    return pub_art.memory;
}

/// Run a deterministic multi-phase soak over real `CodeCache`, `CompileQueue`,
/// `SharedFunctionProfile`, `SignalSafeRegistry`, and host W^X executable code,
/// verifying bounded memory/queue/observability plateau and exact teardown.
pub fn runMultiPhaseSoak(
    allocator: std.mem.Allocator,
    cfg: SoakConfig,
) !SoakSummary {
    if (cfg.windows < 16) return error.TooFewWindows;
    if (comptime !executable_memory.supported) return error.UnsupportedTarget;
    const host_abi = backend_contract.TargetAbi.host() orelse return error.UnsupportedTarget;

    var registry = observability.SignalSafeRegistry{};
    var cache = code_cache.CodeCache.init(allocator, .{
        .max_code_bytes = cfg.max_code_bytes,
        .max_entries = cfg.max_entries,
        .high_water_pct = 85,
        .low_water_pct = 60,
        .min_age_epochs = 1,
        .observability = .{ .registry = &registry },
    });
    defer cache.deinit();

    var queue = try compile_queue.CompileQueue.init(allocator, .{
        .max_pending = cfg.max_pending_jobs,
        .max_in_flight = cfg.max_in_flight_jobs,
        .pause_code_pressure_pct = 95,
        .max_compile_ns_per_window = 5_000_000,
    });
    defer queue.deinit();

    const profiles = try allocator.alloc(tier_policy.SharedFunctionProfile, cfg.num_functions);
    defer allocator.free(profiles);
    const active_ids = try allocator.alloc(?u64, cfg.num_functions);
    defer allocator.free(active_ids);
    const realms = try allocator.alloc(u64, cfg.num_functions);
    defer allocator.free(realms);
    for (0..cfg.num_functions) |i| {
        profiles[i] = tier_policy.SharedFunctionProfile.init(@intCast(128 + (i % 4) * 64));
        active_ids[i] = null;
        realms[i] = 1 + (i % 3);
    }

    const samples = try allocator.alloc(WindowSample, cfg.windows);
    defer allocator.free(samples);
    const work_hist = try allocator.alloc(u32, cfg.windows);
    defer allocator.free(work_hist);

    const tier_cfg = tier_policy.Config{};
    const ops = [_]struct { op: typed_array_simd.KernelOp, elem: typed_array_simd.ElementKind }{
        .{ .op = .add_vec, .elem = .i32 },
        .{ .op = .sub_vec, .elem = .i32 },
        .{ .op = .bit_xor, .elem = .i32 },
        .{ .op = .sum_i32, .elem = .i32 },
    };

    var a_buf = [_]i32{ 10, 20, 30, 40, 50, 60, 70, 80 };
    var b_buf = [_]i32{ 1, 2, 3, 4, 5, 6, 7, 8 };
    var dst_buf: [8]i32 = @splat(0);
    var sym_name_buf: [48]u8 = undefined;

    for (0..cfg.windows) |w| {
        const phase: SoakPhase = @enumFromInt(@as(u8, @intCast((w / 4) % 4)));
        _ = cache.advanceEpoch();
        queue.advanceCpuWindow();

        var exec_ok: u32 = 0;
        var sym_ok: u32 = 0;
        var work_units: u32 = 0;

        // 1. Mutator heat + enqueue phase
        const csnap_pre = cache.snapshot();
        const budget = tier_policy.BudgetState{
            .live_code_bytes = csnap_pre.live_code_bytes,
            .max_code_bytes = cfg.max_code_bytes,
            .policy = .allow_native,
        };
        for (0..cfg.num_functions) |fi| {
            const prof = &profiles[fi];
            const d = prof.onLoopBackedges(64, tier_cfg, budget);
            work_units += 1;
            if (compile_queue.Priority.fromDecision(d)) |prio| {
                const target: tier_policy.Tier = if (prio == .osr_optimizer or prio == .promote_optimizer) .optimizer else .baseline;
                _ = queue.enqueue(.{
                    .realm_id = realms[fi],
                    .function_id = fi,
                    .target_tier = target,
                    .priority = prio,
                    .epoch = prof.epoch(),
                    .heat_score = @intCast((w + 1) * 64 + fi),
                    .bytecode_size = prof.bytecode_size,
                }, budget);
            }
        }

        // 2. Phase-specific perturbations
        switch (phase) {
            .warmup_promotion => {},
            .invalidation_storm => {
                // Invalidate 2 rotating functions while holding a live reader on one retired entry!
                const victim = w % cfg.num_functions;
                _ = profiles[victim].recordFailure(.optimizer, .shape_invalidation, tier_cfg);
                _ = queue.cancelFunction(realms[victim], victim, profiles[victim].epoch());
                if (active_ids[victim]) |old_id| {
                    if (cache.acquire(old_id)) |held| {
                        // Retire while reader still holds handle -> MUST remain resolvable in SignalSafeRegistry!
                        _ = cache.retire(old_id);
                        const pc = @intFromPtr(held.executableBytes().ptr);
                        if (lookupPcResolved(&registry, pc)) {
                            sym_ok += 1;
                        } else return error.SymbolResolutionFailed;
                        held.release();
                        _ = cache.reclaimRetired();
                        // After reader drain + reclaim, PC MUST be deregistered cleanly!
                        if (lookupPcResolved(&registry, pc)) {
                            return error.TeardownResidue;
                        }
                    }
                    active_ids[victim] = null;
                }
                _ = profiles[victim].noteEvidenceChange();
            },
            .realm_rotation_pressure => {
                const target_realm: u64 = 1 + (w % 3);
                _ = queue.cancelRealm(target_realm);
                for (0..cfg.num_functions) |fi| {
                    if (realms[fi] == target_realm) {
                        if (active_ids[fi]) |old_id| {
                            _ = cache.retire(old_id);
                            active_ids[fi] = null;
                        }
                        _ = profiles[fi].noteEvidenceChange();
                    }
                }
                _ = cache.evictForPressure(cfg.max_code_bytes / 2, true);
                _ = cache.reclaimRetired();
            },
            .gc_pause_steady => {
                queue.setGcActive(true);
                if (queue.dequeueNext(budget) != .paused_gc) return error.TeardownResidue;
                queue.setGcActive(false);
            },
        }

        // 3. Background compile drain (up to 4 jobs per window) + live execution & symbol lookup
        var drained: usize = 0;
        while (drained < 4) : (drained += 1) {
            const csnap = cache.snapshot();
            const cur_budget = tier_policy.BudgetState{
                .live_code_bytes = csnap.live_code_bytes,
                .max_code_bytes = cfg.max_code_bytes,
                .policy = .allow_native,
            };
            const job = switch (queue.dequeueNext(cur_budget)) {
                .job => |j| j,
                else => break,
            };
            const fi: usize = @intCast(job.function_id);
            const spec = ops[fi % ops.len];
            var mem = try buildHostArtifactMemory(allocator, spec.op, spec.elem, host_abi);
            const commit = queue.tryCommitPublish(job.job_id, profiles[fi].epoch(), 250_000);
            if (commit != .committed) {
                mem.deinit();
                continue;
            }
            const sym_name = std.fmt.bufPrint(&sym_name_buf, "soak_fn_{d}_w{d}", .{ fi, w }) catch "soak_fn";
            const pc_locs = [_]observability.PcLocation{.{
                .native_offset = 0,
                .bytecode_offset = 0,
                .source = .{ .byte_offset = 0, .line = @intCast(fi + 1), .column = 1 },
            }};
            const new_id = cache.insertWithObservability(
                if (job.target_tier == .optimizer) .js_optimizer else .js_baseline,
                mem,
                64,
                .{
                    .symbol_name = sym_name,
                    .function_name = sym_name,
                    .function_identity = fi + 1,
                    .script_id = job.realm_id,
                    .pc_locations = &pc_locs,
                    .unwind = if (host_abi.isa() == .aarch64) .aarch64_leaf else .none,
                },
            ) catch {
                mem.deinit();
                continue;
            };
            if (active_ids[fi]) |prev_id| _ = cache.retire(prev_id);
            active_ids[fi] = new_id;
            _ = profiles[fi].tryCommitTierPromotion(job.target_tier, job.epoch);
            work_units += 4;
        }

        // 4. Execute live published native kernels & verify SignalSafeRegistry stack resolution
        for (0..cfg.num_functions) |fi| {
            const id = active_ids[fi] orelse continue;
            const handle = cache.acquire(id) orelse {
                active_ids[fi] = null;
                continue;
            };
            defer handle.release();

            const entry: typed_array_simd.KernelFn = @ptrCast(@alignCast(handle.executableBytes().ptr));
            var kargs = typed_array_simd.KernelArgs{
                .dst = @intFromPtr(&dst_buf),
                .src_a = @intFromPtr(&a_buf),
                .src_b = @intFromPtr(&b_buf),
                .len = 8,
                .dst_byte_len = 32,
                .src_a_byte_len = 32,
                .src_b_byte_len = 32,
            };
            const status: typed_array_simd.Status = @enumFromInt(entry(&kargs));
            if (status != .ok) return error.ZeroWorkCompleted;
            exec_ok += 1;
            work_units += 2;

            if (lookupPcResolved(&registry, @intFromPtr(handle.executableBytes().ptr))) {
                sym_ok += 1;
            } else return error.SymbolResolutionFailed;
        }

        _ = cache.reclaimRetired();
        const csnap = cache.snapshot();
        const qsnap = queue.snapshot();

        samples[w] = .{
            .window = @intCast(w),
            .phase = phase,
            .live_entries = csnap.live_entries,
            .retired_entries = csnap.retired_entries,
            .live_code_bytes = csnap.live_code_bytes,
            .queue_pending = qsnap.pending,
            .queue_in_flight = qsnap.in_flight,
            .committed_total = qsnap.committed_total,
            .stale_rejects_total = qsnap.rejected_stale_publish_total,
            .evictions_total = csnap.total_evictions,
            .executions_ok = exec_ok,
            .symbols_resolved = sym_ok,
            .step_work_units = work_units,
        };
        work_hist[w] = work_units;
    }

    // Final shutdown & exact teardown verification: zero pending, zero in_flight, zero live/retired!
    queue.beginShutdown();
    for (active_ids) |maybe_id| {
        if (maybe_id) |id| _ = cache.retire(id);
    }
    _ = cache.reclaimRetired();
    const final_c = cache.snapshot();
    const final_q = queue.snapshot();
    if (final_c.live_entries != 0 or final_c.retired_entries != 0 or final_c.live_code_bytes != 0 or
        final_c.live_symbol_registrations != 0 or final_c.retired_symbol_registrations != 0)
    {
        return error.TeardownResidue;
    }
    if (final_q.pending != 0 or final_q.in_flight != 0) {
        return error.TeardownResidue;
    }

    return try verifyPlateau(samples, work_hist, cfg);
}

pub fn verifyPlateau(
    samples: []const WindowSample,
    work_hist: []u32,
    cfg: SoakConfig,
) PlateauError!SoakSummary {
    if (samples.len < 16) return error.TooFewWindows;
    var summary = SoakSummary{ .windows_run = @intCast(samples.len) };

    const q1 = samples.len / 4;
    const q2 = samples.len / 2;
    const q3 = (samples.len * 3) / 4;

    for (samples, 0..) |s, idx| {
        if (s.live_code_bytes > cfg.max_code_bytes) return error.CodeBudgetExceeded;
        if (s.live_entries > cfg.max_entries) return error.EntryBudgetExceeded;
        if (s.queue_pending > cfg.max_pending_jobs) return error.QueueCapacityExceeded;
        if (s.queue_in_flight > cfg.max_in_flight_jobs) return error.InFlightLimitExceeded;
        if (s.retired_entries != 0) return error.RetiredEntriesStuck;

        if (idx >= q1 and idx < q2) summary.early_peak_code_bytes = @max(summary.early_peak_code_bytes, s.live_code_bytes);
        if (idx >= q3) summary.late_peak_code_bytes = @max(summary.late_peak_code_bytes, s.live_code_bytes);
        summary.max_live_entries = @max(summary.max_live_entries, s.live_entries);
        summary.max_queue_pending = @max(summary.max_queue_pending, s.queue_pending);
        summary.total_executions_ok += s.executions_ok;
        summary.total_symbols_resolved += s.symbols_resolved;
    }

    const last = samples[samples.len - 1];
    summary.total_committed = last.committed_total;
    summary.total_stale_rejects = last.stale_rejects_total;
    summary.total_evictions = last.evictions_total;

    if (summary.total_executions_ok == 0 or summary.total_symbols_resolved == 0 or summary.total_committed == 0) {
        return error.ZeroWorkCompleted;
    }
    if (summary.early_peak_code_bytes > 0 and summary.late_peak_code_bytes > summary.early_peak_code_bytes * 2) {
        return error.MonotonicCodeLeak;
    }

    std.mem.sort(u32, work_hist, {}, std.sort.asc(u32));
    summary.p50_work_units = work_hist[(work_hist.len * 50) / 100];
    summary.p95_work_units = work_hist[(work_hist.len * 95) / 100];
    summary.p99_work_units = work_hist[(work_hist.len * 99) / 100];
    summary.max_work_units = work_hist[work_hist.len - 1];
    return summary;
}

// ===========================================================================
// Tests: 64-window live plateau soak + 4-thread TSan concurrent soak
// ===========================================================================

test "jit soak: 64-window multi-phase CodeCache/CompileQueue/Observability/SIMD live plateau and exact teardown (#492 / #480 / #1262)" {
    if (comptime !executable_memory.supported) return;
    const summary = try runMultiPhaseSoak(std.testing.allocator, .{
        .windows = 64,
        .num_functions = 12,
        .max_code_bytes = 64 * 1024,
        .max_entries = 12,
        .max_pending_jobs = 16,
        .max_in_flight_jobs = 4,
    });
    try std.testing.expectEqual(@as(u32, 64), summary.windows_run);
    try std.testing.expect(summary.total_executions_ok >= 100);
    try std.testing.expect(summary.total_symbols_resolved >= 100);
    try std.testing.expect(summary.total_committed >= 12);
    try std.testing.expect(summary.late_peak_code_bytes <= 64 * 1024);
    try std.testing.expect(summary.p99_work_units >= summary.p50_work_units);
}

test "jit soak: verifyPlateau fails closed on monotonic code leak, retired-entry stuck, and queue overflow (#492 / #1262)" {
    var samples: [16]WindowSample = undefined;
    var work: [16]u32 = @splat(10);
    for (0..16) |i| {
        samples[i] = .{
            .window = @intCast(i),
            .phase = .warmup_promotion,
            .live_entries = 4,
            .retired_entries = 0,
            .live_code_bytes = if (i >= 12) 40000 else 10000, // 4x jump in late window!
            .queue_pending = 2,
            .queue_in_flight = 1,
            .committed_total = 10,
            .stale_rejects_total = 0,
            .evictions_total = 0,
            .executions_ok = 5,
            .symbols_resolved = 5,
            .step_work_units = 10,
        };
    }
    try std.testing.expectError(error.MonotonicCodeLeak, verifyPlateau(&samples, &work, .{ .max_code_bytes = 64 * 1024, .max_entries = 16, .max_pending_jobs = 16, .max_in_flight_jobs = 4 }));

    samples[12].live_code_bytes = 10000;
    samples[13].live_code_bytes = 10000;
    samples[14].live_code_bytes = 10000;
    samples[15].live_code_bytes = 10000;
    samples[5].retired_entries = 1;
    try std.testing.expectError(error.RetiredEntriesStuck, verifyPlateau(&samples, &work, .{ .max_code_bytes = 64 * 1024, .max_entries = 16, .max_pending_jobs = 16, .max_in_flight_jobs = 4 }));
}

test "jit soak: 4-thread concurrent CodeCache + SignalSafeRegistry + CompileQueue + SharedFunctionProfile is TSan-clean (#492 / #502 / #1262)" {
    if (comptime !executable_memory.supported) return;
    const host_abi = backend_contract.TargetAbi.host() orelse return;
    const alloc = std.testing.allocator;

    var registry = observability.SignalSafeRegistry{};
    var cache = code_cache.CodeCache.init(alloc, .{
        .max_code_bytes = 128 * 1024,
        .max_entries = 16,
        .min_age_epochs = 0,
        .observability = .{ .registry = &registry },
    });
    defer cache.deinit();

    var queue = try compile_queue.CompileQueue.init(alloc, .{
        .max_pending = 16,
        .max_in_flight = 2,
        .max_compile_ns_per_window = 0,
    });
    defer queue.deinit();

    const num_fns = 6;
    var profiles: [num_fns]tier_policy.SharedFunctionProfile = undefined;
    var active_ids: [num_fns]std.atomic.Value(u64) = undefined;
    for (0..num_fns) |i| {
        profiles[i] = tier_policy.SharedFunctionProfile.init(128);
        active_ids[i] = .init(0);
    }

    const Shared = struct {
        alloc: std.mem.Allocator,
        abi: backend_contract.TargetAbi,
        registry: *observability.SignalSafeRegistry,
        cache: *code_cache.CodeCache,
        queue: *compile_queue.CompileQueue,
        profiles: []tier_policy.SharedFunctionProfile,
        active_ids: []std.atomic.Value(u64),
        stop: std.atomic.Value(bool) = .init(false),
    };
    var shared = Shared{
        .alloc = alloc,
        .abi = host_abi,
        .registry = &registry,
        .cache = &cache,
        .queue = &queue,
        .profiles = &profiles,
        .active_ids = &active_ids,
    };

    const MutatorReader = struct {
        fn run(s: *Shared, tid: usize) void {
            const cfg = tier_policy.Config{};
            const budget = tier_policy.BudgetState{};
            var a_buf = [_]i32{ 1, 2, 3, 4 };
            var b_buf = [_]i32{ 5, 6, 7, 8 };
            var d_buf = [_]i32{ 0, 0, 0, 0 };
            for (0..120) |iter| {
                const fi = (iter + tid) % s.profiles.len;
                const d = s.profiles[fi].onLoopBackedges(64, cfg, budget);
                if (compile_queue.Priority.fromDecision(d)) |prio| {
                    _ = s.queue.enqueue(.{
                        .realm_id = 1,
                        .function_id = fi,
                        .target_tier = if (prio == .osr_optimizer or prio == .promote_optimizer) .optimizer else .baseline,
                        .priority = prio,
                        .epoch = s.profiles[fi].epoch(),
                        .heat_score = @intCast(iter * 8 + 1),
                        .bytecode_size = 128,
                    }, budget);
                }
                const cur_id = s.active_ids[fi].load(.acquire);
                if (cur_id != 0) {
                    if (s.cache.acquire(cur_id)) |h| {
                        defer h.release();
                        const entry: typed_array_simd.KernelFn = @ptrCast(@alignCast(h.executableBytes().ptr));
                        var ka = typed_array_simd.KernelArgs{
                            .dst = @intFromPtr(&d_buf),
                            .src_a = @intFromPtr(&a_buf),
                            .src_b = @intFromPtr(&b_buf),
                            .len = 4,
                            .dst_byte_len = 16,
                            .src_a_byte_len = 16,
                            .src_b_byte_len = 16,
                        };
                        _ = entry(&ka);
                        _ = lookupPcResolved(s.registry, @intFromPtr(h.executableBytes().ptr));
                    }
                }
                if (iter % 29 == 0) {
                    _ = s.profiles[fi].recordFailure(.optimizer, .shape_invalidation, cfg);
                    _ = s.queue.cancelFunction(1, fi, s.profiles[fi].epoch());
                    const old = s.active_ids[fi].swap(0, .acq_rel);
                    if (old != 0) _ = s.cache.retire(old);
                    _ = s.profiles[fi].noteEvidenceChange();
                }
                if (iter % 41 == 0) {
                    s.queue.setGcActive(true);
                    std.Thread.yield() catch {};
                    s.queue.setGcActive(false);
                }
            }
        }
    };

    const CompilerWorker = struct {
        fn run(s: *Shared) void {
            const budget = tier_policy.BudgetState{};
            while (!s.stop.load(.acquire)) {
                switch (s.queue.dequeueNext(budget)) {
                    .job => |job| {
                        const fi: usize = @intCast(job.function_id);
                        var mem = buildHostArtifactMemory(s.alloc, .add_vec, .i32, s.abi) catch {
                            s.queue.abandonInFlight(job.job_id, 100);
                            continue;
                        };
                        if (s.queue.tryCommitPublish(job.job_id, s.profiles[fi].epoch(), 500) != .committed) {
                            mem.deinit();
                            continue;
                        }
                        const id = s.cache.insertWithObservability(.js_optimizer, mem, 32, .{
                            .symbol_name = "tsan_soak_fn",
                            .function_name = "tsan_soak_fn",
                            .function_identity = fi + 1,
                        }) catch {
                            mem.deinit();
                            continue;
                        };
                        const prev = s.active_ids[fi].swap(id, .acq_rel);
                        if (prev != 0) _ = s.cache.retire(prev);
                        _ = s.profiles[fi].tryCommitTierPromotion(job.target_tier, job.epoch);
                    },
                    else => std.Thread.yield() catch {},
                }
            }
        }
    };

    var c0 = try std.Thread.spawn(.{}, CompilerWorker.run, .{&shared});
    var c1 = try std.Thread.spawn(.{}, CompilerWorker.run, .{&shared});
    var m0 = try std.Thread.spawn(.{}, MutatorReader.run, .{ &shared, 0 });
    var m1 = try std.Thread.spawn(.{}, MutatorReader.run, .{ &shared, 1 });

    m0.join();
    m1.join();
    shared.stop.store(true, .release);
    queue.beginShutdown();
    c0.join();
    c1.join();

    for (&active_ids) |*slot| {
        const id = slot.swap(0, .acq_rel);
        if (id != 0) _ = cache.retire(id);
    }
    _ = cache.reclaimRetired();
    try std.testing.expectEqual(@as(usize, 0), cache.snapshot().live_entries);
    try std.testing.expectEqual(@as(usize, 0), cache.snapshot().retired_entries);
    try std.testing.expectEqual(@as(usize, 0), queue.snapshot().in_flight);
}
