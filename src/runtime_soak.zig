//! Multi-subsystem runtime soak, causal attribution, and early-vs-late memory
//! plateau gate (#492 / #461 / #480 / #474 / #475 / #476 / #477 / #479 / #482 /
//! #498 / #499 / #1279).
//!
//! Complements `src/wasm/soak.zig` (#1170) and `src/jit/soak.zig` (#1262) by
//! exercising all bounded runtime subsystems together across rotating phases:
//! - Phase 0 (`cold_realm_bootstrap`): `RealmSnapshotCache` hits/evictions +
//!   zero-scratch `materializeIntoRealm()` + `bytecode_superops` bounded plans.
//! - Phase 1 (`module_graph_tla`): `ModuleGraphCache` + cyclic/diamond linking
//!   + TLA `EvaluationDriver` fulfill/reject cycles.
//! - Phase 2 (`worker_channel_burst`): `BoundedChannel` sustained wrap-around
//!   FIFO + burst growth + drain hysteresis shrink + lock-free empty polls.
//! - Phase 3 (`intl_date_gc_churn`): `TimeZoneWindowCache` + `LocaleLikelyCache`
//!   + `DateIsoCodec` across DST shifts, interleaved with `gc_survival_policy`
//!   phase shifts (ephemeral -> high-survival -> ephemeral) and
//!   `gc_parallel_sweep` exact-visit sweeps.
//!
//! Tracks exact live/peak heap bytes via a thread-safe `CountingAllocator` and
//! exact sorted latency percentiles (p50/p95/p99/max) per window, failing
//! closed on monotonic leaks, cache-budget overshoot, conservation errors,
//! missed/duplicate slab visits, or non-zero final teardown residue.

const std = @import("std");
const engine_options = @import("engine_options");
const engine_io = @import("engine_io.zig");
const bc = @import("bytecode.zig");
const value = @import("value.zig");
const realm_snapshot = @import("realm_snapshot.zig");
const module_graph = @import("module_graph.zig");
const worker_channel = @import("worker_channel.zig");
const intl_tz_cache = if (engine_options.enable_intl) @import("intl_tz_cache.zig") else struct {};
const iana_offsets = if (engine_options.enable_intl) @import("iana_offsets.zig") else struct {};
const gc_survival_policy = @import("gc_survival_policy.zig");
const gc_parallel_sweep = @import("gc_parallel_sweep.zig");
const bytecode_superops = @import("bytecode_superops.zig");

/// Thread-safe allocator wrapper attributing exact live bytes, peak bytes,
/// allocation count, and free count (#461 / #480 / #492).
pub const CountingAllocator = struct {
    child: std.mem.Allocator,
    live_bytes: std.atomic.Value(usize) = .init(0),
    peak_bytes: std.atomic.Value(usize) = .init(0),
    alloc_count: std.atomic.Value(u64) = .init(0),
    free_count: std.atomic.Value(u64) = .init(0),
    total_allocated_bytes: std.atomic.Value(u64) = .init(0),

    pub const Snapshot = struct {
        live_bytes: usize,
        peak_bytes: usize,
        alloc_count: u64,
        free_count: u64,
        total_allocated_bytes: u64,
    };

    pub fn init(child: std.mem.Allocator) CountingAllocator {
        return .{ .child = child };
    }

    pub fn snapshot(self: *const CountingAllocator) Snapshot {
        return .{
            .live_bytes = self.live_bytes.load(.acquire),
            .peak_bytes = self.peak_bytes.load(.acquire),
            .alloc_count = self.alloc_count.load(.acquire),
            .free_count = self.free_count.load(.acquire),
            .total_allocated_bytes = self.total_allocated_bytes.load(.acquire),
        };
    }

    fn recordPeak(self: *CountingAllocator, next: usize) void {
        var cur = self.peak_bytes.load(.acquire);
        while (next > cur) {
            cur = self.peak_bytes.cmpxchgWeak(cur, next, .acq_rel, .acquire) orelse break;
        }
    }

    fn addLive(self: *CountingAllocator, delta: usize) void {
        const next = self.live_bytes.fetchAdd(delta, .acq_rel) + delta;
        self.recordPeak(next);
        _ = self.total_allocated_bytes.fetchAdd(delta, .monotonic);
    }

    fn subLive(self: *CountingAllocator, delta: usize) void {
        _ = self.live_bytes.fetchSub(delta, .acq_rel);
    }

    fn rawAlloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const ptr = self.child.rawAlloc(len, alignment, ret_addr) orelse return null;
        _ = self.alloc_count.fetchAdd(1, .monotonic);
        self.addLive(len);
        return ptr;
    }

    fn rawResize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        if (!self.child.rawResize(memory, alignment, new_len, ret_addr)) return false;
        if (new_len > memory.len) {
            self.addLive(new_len - memory.len);
        } else if (memory.len > new_len) {
            self.subLive(memory.len - new_len);
        }
        return true;
    }

    fn rawRemap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const ptr = self.child.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        if (new_len > memory.len) {
            self.addLive(new_len - memory.len);
        } else if (memory.len > new_len) {
            self.subLive(memory.len - new_len);
        }
        return ptr;
    }

    fn rawFree(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ret_addr);
        _ = self.free_count.fetchAdd(1, .monotonic);
        self.subLive(memory.len);
    }

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = rawAlloc,
        .resize = rawResize,
        .remap = rawRemap,
        .free = rawFree,
    };

    pub fn allocator(self: *CountingAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }
};

/// Exact sorted nanosecond latency percentiles (#461 / #492).
pub const LatencySummary = struct {
    sample_count: usize = 0,
    min_ns: u64 = 0,
    p50_ns: u64 = 0,
    p95_ns: u64 = 0,
    p99_ns: u64 = 0,
    max_ns: u64 = 0,

    pub fn computeFromSlice(samples_ns: []u64) LatencySummary {
        if (samples_ns.len == 0) return .{};
        std.mem.sort(u64, samples_ns, {}, std.sort.asc(u64));
        const n = samples_ns.len;
        return .{
            .sample_count = n,
            .min_ns = samples_ns[0],
            .p50_ns = samples_ns[(n - 1) * 50 / 100],
            .p95_ns = samples_ns[(n - 1) * 95 / 100],
            .p99_ns = samples_ns[(n - 1) * 99 / 100],
            .max_ns = samples_ns[n - 1],
        };
    }
};

pub const SoakPhase = enum(u8) {
    cold_realm_bootstrap = 0,
    module_graph_tla = 1,
    worker_channel_burst = 2,
    intl_date_gc_churn = 3,
};

pub const SoakConfig = struct {
    windows: usize = 24,
    ops_per_window: usize = 8,
    realm_cache_max_entries: usize = 2,
    realm_cache_max_bytes: usize = 2 * 1024 * 1024,
    module_cache_max_graphs: usize = 2,
    module_cache_max_bytes: usize = 2 * 1024 * 1024,
    superop_max_bytes: usize = 64 * 1024,
    sweep_lanes: usize = 2,
};

pub const WindowReport = struct {
    window_index: usize,
    phase: SoakPhase,
    live_bytes_end: usize,
    peak_bytes_so_far: usize,
    realm_cache_entries: usize,
    realm_cache_bytes: usize,
    module_cache_graphs: usize,
    module_cache_bytes: usize,
    channel_capacity_end: usize,
    channel_shrinks: u64,
    tenuring_age: u8,
    latency: LatencySummary,
};

pub const SoakSummary = struct {
    windows_completed: usize,
    early_max_live_bytes: usize,
    late_max_live_bytes: usize,
    final_live_bytes_after_teardown: usize,
    total_alloc_count: u64,
    total_free_count: u64,
    realm_materializations: u64,
    realm_evictions: u64,
    module_hits: u64,
    module_evictions: u64,
    channel_pushes: u64,
    channel_shrinks: u64,
    channel_signals_elided: u64,
    tz_hits: u64,
    locale_hits: u64,
    gc_cycles_committed: u64,
    gc_slabs_swept: u64,
    superop_plans_built: u64,
    overall_latency: LatencySummary,

    /// Assert that late-window live memory stayed within a flat plateau relative
    /// to early warmup windows (zero monotonic leak) and final teardown freed
    /// 100% of tracked bytes.
    pub fn verifyPlateau(self: *const SoakSummary) error{ MemoryPlateauExceeded, TeardownLeak }!void {
        if (self.final_live_bytes_after_teardown != 0) return error.TeardownLeak;
        // Allow at most 15% slack (plus 8 KiB floor for small-window variance)
        // between early warmup plateau and late steady-state plateau.
        const allowed_late = self.early_max_live_bytes + (self.early_max_live_bytes * 15 / 100) + 8192;
        if (self.late_max_live_bytes > allowed_late) return error.MemoryPlateauExceeded;
    }
};

fn monotonicNowNs() u64 {
    const raw = std.Io.Timestamp.now(engine_io.get(), .awake).nanoseconds;
    return if (raw > 0) @intCast(raw) else 0;
}

const SoakFrame = struct {
    seq: u64,
    bytes: usize,
    fn sizeOf(f: SoakFrame) usize {
        return f.bytes;
    }
    fn release(_: SoakFrame) void {}
};
const SoakChannel = worker_channel.BoundedChannel(SoakFrame, SoakFrame.sizeOf, SoakFrame.release);

/// Execute the deterministic 4-phase multi-subsystem runtime soak and return
/// causal attribution + early-vs-late memory plateau telemetry.
pub fn runRuntimeSoak(backing_allocator: std.mem.Allocator, config: SoakConfig) !SoakSummary {
    var counter = CountingAllocator.init(backing_allocator);
    const alloc = counter.allocator();

    var all_latencies: std.ArrayListUnmanaged(u64) = .empty;
    defer all_latencies.deinit(backing_allocator);
    try all_latencies.ensureTotalCapacity(backing_allocator, config.windows * config.ops_per_window);

    var early_max_live: usize = 0;
    var late_max_live: usize = 0;
    var realm_materializations: u64 = 0;
    var realm_evictions: u64 = 0;
    var module_hits: u64 = 0;
    var module_evictions: u64 = 0;
    var channel_pushes: u64 = 0;
    var channel_shrinks: u64 = 0;
    var channel_signals_elided: u64 = 0;
    var tz_hits: u64 = 0;
    var locale_hits: u64 = 0;
    var gc_cycles: u64 = 0;
    var gc_slabs_swept: u64 = 0;
    var superop_plans: u64 = 0;

    {
        // Build 3 deterministic realm snapshots (tight cap = 2 forces LRU churn).
        var fixture_arena = std.heap.ArenaAllocator.init(alloc);
        defer fixture_arena.deinit();
        const fa = fixture_arena.allocator();

        const snap_compat = realm_snapshot.defaultCompatibilityKey(0x5A);
        var snap_blobs: [3][]u8 = undefined;
        var built_snaps: usize = 0;
        defer for (snap_blobs[0..built_snaps]) |b| alloc.free(b);

        var superop_chunk = bc.Chunk.init(fa);
        superop_chunk.local_count = 3;
        const k1 = try superop_chunk.addConst(value.Value.num(1));
        _ = try superop_chunk.emit(.load_local, 0);
        _ = try superop_chunk.emit(.load_const, k1);
        _ = try superop_chunk.emit(.add, 0);
        _ = try superop_chunk.emit(.store_local, 1);
        _ = try superop_chunk.emit(.load_local, 1);
        _ = try superop_chunk.emit(.ret, 0);
        try superop_chunk.finalize();

        const snap_labels = [_][]const u8{ "realm_a", "realm_b", "realm_c" };
        for (snap_labels, 0..) |lbl, i| {
            var c = bc.Chunk.init(fa);
            c.local_count = 1;
            const n = try c.addName(lbl);
            _ = try c.emit(.load_local, 0);
            _ = try c.emit(.get_prop, n);
            _ = try c.emit(.ret, 0);
            try c.finalize();
            snap_blobs[i] = try realm_snapshot.encodeSnapshot(alloc, .{
                .atoms = &.{lbl},
                .shapes = &.{.{ .parent_shape_index = 0, .name = lbl, .op = .add }},
                .builtins = &.{.{ .name = lbl, .chunk = &c }},
            }, snap_compat, .{});
            built_snaps += 1;
        }

        // 3 distinct module graphs (including cyclic & TLA) for cache churn.
        const mod_graphs = [3][3]module_graph.ModuleInput{
            .{
                .{
                    .specifier = "g0_app.js",
                    .requested_modules = &.{ .{ .specifier = "g0_a.js" }, .{ .specifier = "g0_b.js" } },
                    .import_entries = &.{.{ .module_request_index = 0, .kind = .named, .import_name = "v", .local_name = "v" }},
                },
                .{ .specifier = "g0_a.js", .is_async = true, .local_exports = &.{.{ .export_name = "v", .local_name = "v" }} },
                .{ .specifier = "g0_b.js", .is_async = false },
            },
            .{
                .{
                    .specifier = "g1_app.js",
                    .requested_modules = &.{ .{ .specifier = "g1_a.js" }, .{ .specifier = "g1_b.js" } },
                },
                .{ .specifier = "g1_a.js", .is_async = true, .requested_modules = &.{.{ .specifier = "g1_b.js" }} },
                .{ .specifier = "g1_b.js", .is_async = false, .requested_modules = &.{.{ .specifier = "g1_a.js" }} },
            },
            .{
                .{
                    .specifier = "g2_app.js",
                    .requested_modules = &.{.{ .specifier = "g2_a.js" }},
                    .star_exports = &.{0},
                },
                .{
                    .specifier = "g2_a.js",
                    .is_async = true,
                    .requested_modules = &.{.{ .specifier = "g2_b.js" }},
                    .star_exports = &.{0},
                },
                .{ .specifier = "g2_b.js", .local_exports = &.{.{ .export_name = "k", .local_name = "k" }} },
            },
        };

        var snap_cache = realm_snapshot.RealmSnapshotCache.init(alloc, .{
            .max_entries = config.realm_cache_max_entries,
            .max_bytes = config.realm_cache_max_bytes,
        });
        defer snap_cache.deinit();

        var mod_cache = module_graph.ModuleGraphCache.init(alloc, .{
            .max_graphs = config.module_cache_max_graphs,
            .max_bytes = config.module_cache_max_bytes,
        });
        defer mod_cache.deinit();

        var ch = SoakChannel.init(alloc, .{
            .max_message_bytes = 1024,
            .max_queued_bytes = 1024 * 1024,
            .max_queued_messages = 512,
            .initial_capacity = 16,
            .max_idle_capacity = 64,
        });
        defer ch.deinit();

        const IntlSoakState = if (engine_options.enable_intl) struct {
            tz: intl_tz_cache.TimeZoneWindowCache,
            loc: intl_tz_cache.LocaleLikelyCache,
        } else struct {
            placeholder: u8 = 0,
        };
        var intl_state: IntlSoakState = if (comptime engine_options.enable_intl) .{
            .tz = intl_tz_cache.TimeZoneWindowCache.init(),
            .loc = intl_tz_cache.LocaleLikelyCache.init(),
        } else .{};
        if (comptime !engine_options.enable_intl) intl_state.placeholder = 1;
        var survival = gc_survival_policy.SurvivalPolicy.init(.{});
        var superop_budget = bytecode_superops.SuperOpBudget{ .max_bytes = config.superop_max_bytes };

        const early_cutoff = @max(@as(usize, 1), config.windows / 3);
        const late_start = (config.windows * 2) / 3;

        for (0..config.windows) |win| {
            const phase: SoakPhase = @enumFromInt(@as(u8, @intCast(win % 4)));

            for (0..config.ops_per_window) |op| {
                const t0 = monotonicNowNs();
                switch (phase) {
                    .cold_realm_bootstrap => {
                        const idx = (win + op) % snap_blobs.len;
                        const handle = try snap_cache.getOrDecode(snap_blobs[idx], snap_compat, .{});
                        defer handle.release();
                        var realm_arena = std.heap.ArenaAllocator.init(alloc);
                        defer realm_arena.deinit();
                        _ = try snap_cache.materializeHandle(handle, realm_arena.allocator(), .{}, null);

                        var plan = try bytecode_superops.build(alloc, &superop_chunk, .{ .budget = &superop_budget });
                        defer plan.deinit();
                        superop_plans += 1;
                    },
                    .module_graph_tla => {
                        const idx = (win + op) % mod_graphs.len;
                        const handle = try mod_cache.getOrLink(&mod_graphs[idx], 0, .{});
                        defer handle.release();
                        var drv = try module_graph.EvaluationDriver.init(alloc, handle.graph());
                        defer drv.deinit();
                        if ((op & 1) == 0) {
                            for (handle.graph().eval_sequence) |m_idx| {
                                _ = drv.markFulfilled(m_idx);
                            }
                            if (!drv.isComplete()) return error.SoakInvariantFailed;
                        } else {
                            const rej = try drv.markRejected(1);
                            if (rej == 0) return error.SoakInvariantFailed;
                        }
                    },
                    .worker_channel_burst => {
                        // Empty fast poll + burst above max_idle_capacity (64) + full drain -> shrink!
                        _ = ch.tryPop();
                        const burst_len: usize = 96;
                        for (0..burst_len) |i| {
                            try ch.pushOwned(.{ .seq = win * 1000 + op * 100 + i, .bytes = 16 });
                        }
                        for (0..burst_len) |i| {
                            const got = ch.tryPop() orelse return error.SoakInvariantFailed;
                            if (got.seq != win * 1000 + op * 100 + i) return error.SoakInvariantFailed;
                        }
                        if (ch.stats().current_capacity > 16) return error.SoakInvariantFailed;
                    },
                    .intl_date_gc_churn => {
                        // DST shift + ISO round-trip + locale cache (gated on enable_intl for -Dslim=true).
                        if (comptime engine_options.enable_intl) {
                            const z = if ((op & 1) == 0) "America/New_York" else "Europe/London";
                            const ts: i64 = if ((win & 4) == 0) 1_705_276_800 else 1_721_001_600;
                            if (intl_state.tz.offsetAt(z, ts) != iana_offsets.offsetAt(z, ts))
                                return error.SoakInvariantFailed;
                            var iso_buf: [32]u8 = undefined;
                            const iso = intl_tz_cache.DateIsoCodec.formatIsoUtc(ts * 1000, &iso_buf) orelse
                                return error.SoakInvariantFailed;
                            const parsed = intl_tz_cache.DateIsoCodec.parseIsoDateTime(iso) orelse
                                return error.SoakInvariantFailed;
                            if (parsed.epoch_ms != ts * 1000) return error.SoakInvariantFailed;
                            _ = intl_state.loc.lookup("en", "", "");
                            _ = intl_state.loc.lookup("zh", "", "tw");
                        }

                        // Moving GC survival-policy phase shift (high vs low survival).
                        const high_surv = (win % 8) >= 4;
                        var tel = gc_survival_policy.CycleTelemetry{
                            .cycle_id = gc_cycles + 1,
                            .nursery_capacity_bytes = 64 * 1024,
                            .allocated_bytes = 64 * 1024,
                        };
                        if (high_surv) {
                            tel.survived_bytes = 56 * 1024;
                            tel.copied_bytes = 32 * 1024;
                            tel.promoted_bytes = 24 * 1024;
                            tel.age_buckets[0] = .{ .survived_bytes = 56 * 1024, .copied_bytes = 32 * 1024, .promoted_bytes = 24 * 1024 };
                            tel.by_kind[@intFromEnum(gc_survival_policy.CellKind.object)] = .{
                                .allocated_bytes = 64 * 1024,
                                .survived_bytes = 56 * 1024,
                                .copied_bytes = 32 * 1024,
                                .promoted_bytes = 24 * 1024,
                            };
                        } else {
                            tel.survived_bytes = 4 * 1024;
                            tel.copied_bytes = 4 * 1024;
                            tel.promoted_bytes = 0;
                            tel.age_buckets[0] = .{ .survived_bytes = 4 * 1024, .copied_bytes = 4 * 1024 };
                            tel.by_kind[@intFromEnum(gc_survival_policy.CellKind.object)] = .{
                                .allocated_bytes = 64 * 1024,
                                .survived_bytes = 4 * 1024,
                                .copied_bytes = 4 * 1024,
                                .promoted_bytes = 0,
                            };
                        }
                        _ = try survival.recordCycle(&tel);
                        gc_cycles += 1;

                        // Parallel sweep exact-visit verification across 64 slabs.
                        var visits: [64]std.atomic.Value(u32) = @splat(.init(0));
                        const SweepCtx = struct {
                            v: *[64]std.atomic.Value(u32),
                            fn sweep(ctx: @This(), slab_idx: usize) gc_parallel_sweep.SlabSweepResult {
                                _ = ctx.v[slab_idx].fetchAdd(1, .acq_rel);
                                return .{ .live_cells = 8, .dead_cells = 24, .reclaimed_bytes = 1024 };
                            }
                        };
                        const sw = gc_parallel_sweep.runSweep(
                            visits.len,
                            1024 * 1024,
                            .{ .max_lanes = config.sweep_lanes, .min_slabs_for_parallel = 16, .min_bytes_for_parallel = 64 * 1024 },
                            SweepCtx{ .v = &visits },
                            SweepCtx.sweep,
                        );
                        for (&visits) |*v| {
                            if (v.load(.acquire) != 1) return error.SoakInvariantFailed;
                        }
                        gc_slabs_swept += sw.slabs_swept;
                    },
                }
                const t1 = monotonicNowNs();
                all_latencies.appendAssumeCapacity(if (t1 >= t0) t1 - t0 else 0);
            }

            // Enforce hard cache bounds on EVERY window.
            const rs = snap_cache.stats();
            const ms = mod_cache.stats();
            if (rs.current_entries > config.realm_cache_max_entries or rs.current_bytes > config.realm_cache_max_bytes)
                return error.SoakInvariantFailed;
            if (ms.current_graphs > config.module_cache_max_graphs or ms.current_bytes > config.module_cache_max_bytes)
                return error.SoakInvariantFailed;

            const cur_live = counter.snapshot().live_bytes;
            if (win < early_cutoff) {
                if (cur_live > early_max_live) early_max_live = cur_live;
            } else if (win >= late_start) {
                if (cur_live > late_max_live) late_max_live = cur_live;
            }
        }

        const rs_final = snap_cache.stats();
        const ms_final = mod_cache.stats();
        const cs_final = ch.stats();
        realm_materializations = rs_final.materializations;
        realm_evictions = rs_final.evictions;
        module_hits = ms_final.hits;
        module_evictions = ms_final.evictions;
        channel_pushes = cs_final.pushes;
        channel_shrinks = cs_final.shrinks;
        channel_signals_elided = cs_final.signals_elided;
        tz_hits = if (comptime engine_options.enable_intl) intl_state.tz.stats().hits else 0;
        locale_hits = if (comptime engine_options.enable_intl) intl_state.loc.stats().hits else 0;
    }

    const final_snap = counter.snapshot();
    return .{
        .windows_completed = config.windows,
        .early_max_live_bytes = early_max_live,
        .late_max_live_bytes = late_max_live,
        .final_live_bytes_after_teardown = final_snap.live_bytes,
        .total_alloc_count = final_snap.alloc_count,
        .total_free_count = final_snap.free_count,
        .realm_materializations = realm_materializations,
        .realm_evictions = realm_evictions,
        .module_hits = module_hits,
        .module_evictions = module_evictions,
        .channel_pushes = channel_pushes,
        .channel_shrinks = channel_shrinks,
        .channel_signals_elided = channel_signals_elided,
        .tz_hits = tz_hits,
        .locale_hits = locale_hits,
        .gc_cycles_committed = gc_cycles,
        .gc_slabs_swept = gc_slabs_swept,
        .superop_plans_built = superop_plans,
        .overall_latency = LatencySummary.computeFromSlice(all_latencies.items),
    };
}

// ===========================================================================
// Tests (#492 / #461 / #480 / #1279)
// ===========================================================================

test "runtime_soak: 24-window 4-phase runtime soak achieves flat memory plateau and zero-byte teardown (#492 / #461 / #1279)" {
    const summary = try runRuntimeSoak(std.testing.allocator, .{
        .windows = 24,
        .ops_per_window = 6,
        .sweep_lanes = 2,
    });
    try summary.verifyPlateau();
    try std.testing.expectEqual(@as(usize, 24), summary.windows_completed);
    try std.testing.expectEqual(@as(usize, 0), summary.final_live_bytes_after_teardown);
    try std.testing.expectEqual(summary.total_alloc_count, summary.total_free_count);
    try std.testing.expect(summary.realm_materializations >= 36);
    try std.testing.expect(summary.realm_evictions > 0);
    try std.testing.expect(summary.module_evictions > 0);
    try std.testing.expect(summary.channel_shrinks >= 36);
    try std.testing.expect(summary.channel_signals_elided == summary.channel_pushes);
    if (comptime engine_options.enable_intl) {
        try std.testing.expect(summary.tz_hits > 0);
        try std.testing.expect(summary.locale_hits > 0);
    }
    try std.testing.expectEqual(@as(u64, 36), summary.gc_cycles_committed);
    try std.testing.expectEqual(@as(u64, 36 * 64), summary.gc_slabs_swept);
    try std.testing.expectEqual(@as(u64, 36), summary.superop_plans_built);
    try std.testing.expectEqual(@as(usize, 24 * 6), summary.overall_latency.sample_count);
    try std.testing.expect(summary.overall_latency.p50_ns <= summary.overall_latency.p95_ns);
    try std.testing.expect(summary.overall_latency.p95_ns <= summary.overall_latency.max_ns);
}

test "runtime_soak: 4-thread concurrent multi-subsystem soak passes unsuppressed TSan (#492 / #480 / #1279)" {
    const Worker = struct {
        failed: std.atomic.Value(bool) = .init(false),
        fn run(self: *@This()) void {
            const summary = runRuntimeSoak(std.heap.page_allocator, .{
                .windows = 12,
                .ops_per_window = 3,
                .sweep_lanes = 2,
            }) catch {
                self.failed.store(true, .release);
                return;
            };
            summary.verifyPlateau() catch {
                self.failed.store(true, .release);
                return;
            };
        }
    };

    var workers: [4]Worker = @splat(.{});
    var threads: [4]std.Thread = undefined;
    for (0..4) |t| {
        threads[t] = try std.Thread.spawn(.{}, Worker.run, .{&workers[t]});
    }
    for (&threads) |t| t.join();
    for (&workers) |*w| try std.testing.expect(!w.failed.load(.acquire));
}
