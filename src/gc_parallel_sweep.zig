//! Range-partitioned parallel GC sweep coordinator with bounded lock-free tail
//! work-stealing and deterministic lane merge (#476 / #477 / #480 / #502 / #1272).
//!
//! Design invariants:
//! 1. **Small-heap serial bypass**: heaps below `min_slabs_for_parallel` or
//!    `min_bytes_for_parallel` run strictly inline on the caller thread with
//!    zero helper thread creation or synchronization overhead.
//! 2. **Disjoint slab-range ownership (no shared hot cursor)**: slabs are
//!    partitioned into contiguous non-overlapping `[start, end)` intervals —
//!    one cache-line-aligned `LaneRange` per lane. During balanced work, no
//!    peer touches another lane's cache line.
//! 3. **Linearizable single-word `(head, tail)` CAS stealing**: owner lanes
//!    claim from `head` (`head += 1`) while idle peers steal from the busiest
//!    peer's `tail` (`tail -= 1`). Because both operations CAS one 64-bit word
//!    and `head` strictly increases while `tail` strictly decreases, ABA is
//!    impossible and every slab index in `0..slabs.len` is swept **exactly once**.
//! 4. **Deterministic merge & exact conservation**: each lane accumulates into
//!    its own cache-line-aligned `LaneSweepStats` and merges strictly in lane
//!    order `0..lane_count`, guaranteeing bit-exact totals independent of
//!    thread scheduling.

const std = @import("std");
const runtime_threads = @import("runtime_threads.zig");
const builtin = @import("builtin");

pub const max_lanes: usize = 16;

pub const SweepConfig = struct {
    /// Upper bound on total parallel sweep lanes (caller + helpers), clamped
    /// to `[1, max_lanes]`.
    max_lanes: usize = 4,
    /// Minimum slab count required before spawning parallel helper threads.
    min_slabs_for_parallel: usize = 16,
    /// Minimum total slab bytes required before spawning parallel helpers.
    min_bytes_for_parallel: u64 = 512 * 1024,
    /// Enable tail work-stealing when a lane exhausts its owned range early.
    enable_work_stealing: bool = true,
};

/// Result returned by a caller-supplied slab sweep callback for a single slab.
pub const SlabSweepResult = struct {
    live_cells: u64 = 0,
    dead_cells: u64 = 0,
    retained_bytes: u64 = 0,
    reclaimed_bytes: u64 = 0,
    backing_reclaimed_bytes: u64 = 0,
};

pub const LaneSweepStats = struct {
    slabs_swept: u64 = 0,
    owned_slabs: u64 = 0,
    stolen_slabs: u64 = 0,
    live_cells: u64 = 0,
    dead_cells: u64 = 0,
    retained_bytes: u64 = 0,
    reclaimed_bytes: u64 = 0,
    backing_reclaimed_bytes: u64 = 0,

    pub fn addSlab(self: *LaneSweepStats, res: SlabSweepResult, stolen: bool) void {
        self.slabs_swept += 1;
        if (stolen) self.stolen_slabs += 1 else self.owned_slabs += 1;
        self.live_cells += res.live_cells;
        self.dead_cells += res.dead_cells;
        self.retained_bytes += res.retained_bytes;
        self.reclaimed_bytes += res.reclaimed_bytes;
        self.backing_reclaimed_bytes += res.backing_reclaimed_bytes;
    }
};

pub const MergedSweepSummary = struct {
    lanes_used: usize = 0,
    used_parallel: bool = false,
    slabs_swept: u64 = 0,
    owned_slabs: u64 = 0,
    stolen_slabs: u64 = 0,
    live_cells: u64 = 0,
    dead_cells: u64 = 0,
    retained_bytes: u64 = 0,
    reclaimed_bytes: u64 = 0,
    backing_reclaimed_bytes: u64 = 0,

    pub fn mergeLane(self: *MergedSweepSummary, lane: LaneSweepStats) void {
        self.slabs_swept += lane.slabs_swept;
        self.owned_slabs += lane.owned_slabs;
        self.stolen_slabs += lane.stolen_slabs;
        self.live_cells += lane.live_cells;
        self.dead_cells += lane.dead_cells;
        self.retained_bytes += lane.retained_bytes;
        self.reclaimed_bytes += lane.reclaimed_bytes;
        self.backing_reclaimed_bytes += lane.backing_reclaimed_bytes;
    }
};

/// Cache-line-isolated monotonic `[head, tail)` range supporting concurrent
/// owner `claimHead` and peer `stealTail` via a single 64-bit CAS word.
pub const LaneRange = struct {
    packed_bounds: std.atomic.Value(u64) align(std.atomic.cache_line) = .init(0),

    inline fn pack(head: u32, tail: u32) u64 {
        return @as(u64, head) | (@as(u64, tail) << 32);
    }

    inline fn unpackHead(v: u64) u32 {
        return @truncate(v);
    }

    inline fn unpackTail(v: u64) u32 {
        return @truncate(v >> 32);
    }

    pub fn init(start: u32, end: u32) LaneRange {
        std.debug.assert(start <= end);
        return .{ .packed_bounds = .init(pack(start, end)) };
    }

    pub fn remaining(self: *const LaneRange) u32 {
        const v = self.packed_bounds.load(.monotonic);
        const h = unpackHead(v);
        const t = unpackTail(v);
        return if (t > h) t - h else 0;
    }

    /// Owner claims the next slab from the front (`head`).
    pub fn claimHead(self: *LaneRange) ?u32 {
        var cur = self.packed_bounds.load(.acquire);
        while (true) {
            const h = unpackHead(cur);
            const t = unpackTail(cur);
            if (h >= t) return null;
            const next = pack(h + 1, t);
            cur = self.packed_bounds.cmpxchgWeak(cur, next, .acq_rel, .acquire) orelse return h;
        }
    }

    /// Idle peer steals one slab from the back (`tail - 1`).
    pub fn stealTail(self: *LaneRange) ?u32 {
        var cur = self.packed_bounds.load(.acquire);
        while (true) {
            const h = unpackHead(cur);
            const t = unpackTail(cur);
            if (h >= t) return null;
            const next = pack(h, t - 1);
            cur = self.packed_bounds.cmpxchgWeak(cur, next, .acq_rel, .acquire) orelse return t - 1;
        }
    }
};

const AlignedStats = struct {
    stats: LaneSweepStats align(std.atomic.cache_line) = .{},
};

/// Determine how many lanes should participate given slab count, byte volume,
/// and `SweepConfig`. Returns `1` for small heaps (serial bypass).
pub fn chooseLaneCount(slab_count: usize, total_bytes: u64, cfg: SweepConfig) usize {
    if (slab_count == 0) return 0;
    if (builtin.single_threaded) return 1;
    const bounded_max = std.math.clamp(cfg.max_lanes, 1, max_lanes);
    if (bounded_max <= 1) return 1;
    if (slab_count < cfg.min_slabs_for_parallel or total_bytes < cfg.min_bytes_for_parallel) return 1;
    return @min(bounded_max, slab_count);
}

/// Execute a range-partitioned parallel sweep across `slab_count` slabs,
/// invoking `sweepSlab(ctx, slab_index)` **exactly once** for every index
/// `0..slab_count` and returning a deterministically merged summary.
///
/// `sweepSlab` must be thread-safe across disjoint `slab_index` values.
pub fn runSweep(
    slab_count: usize,
    total_bytes: u64,
    cfg: SweepConfig,
    ctx: anytype,
    comptime sweepSlab: fn (@TypeOf(ctx), usize) SlabSweepResult,
) MergedSweepSummary {
    if (slab_count == 0) return .{};
    const lanes = chooseLaneCount(slab_count, total_bytes, cfg);

    // Small-heap (or >u32 slab count) serial fast path: zero atomic range ops,
    // zero helper spawns, and no `@intCast(u32)` overflow (#164).
    if (lanes <= 1 or slab_count > std.math.maxInt(u32)) {
        var lane_stats = LaneSweepStats{};
        for (0..slab_count) |idx| {
            lane_stats.addSlab(sweepSlab(ctx, idx), false);
        }
        var summary = MergedSweepSummary{
            .lanes_used = 1,
            .used_parallel = false,
        };
        summary.mergeLane(lane_stats);
        return summary;
    }

    const Shared = struct {
        ranges: [max_lanes]LaneRange = @splat(.{}),
        stats: [max_lanes]AlignedStats = @splat(.{}),
        lane_count: usize,
        enable_steal: bool,
        ctx: @TypeOf(ctx),

        fn runLane(self: *@This(), lane_id: usize) void {
            var local = LaneSweepStats{};
            // Phase 1: sweep own contiguous partition without touching peer lines.
            while (self.ranges[lane_id].claimHead()) |idx| {
                local.addSlab(sweepSlab(self.ctx, idx), false);
            }
            // Phase 2: bounded work-stealing from the busiest peer's tail.
            if (self.enable_steal) {
                while (true) {
                    var best_victim: ?usize = null;
                    var best_rem: u32 = 0;
                    for (0..self.lane_count) |peer| {
                        if (peer == lane_id) continue;
                        const rem = self.ranges[peer].remaining();
                        if (rem > best_rem) {
                            best_rem = rem;
                            best_victim = peer;
                        }
                    }
                    const victim = best_victim orelse break;
                    if (self.ranges[victim].stealTail()) |idx| {
                        local.addSlab(sweepSlab(self.ctx, idx), true);
                    }
                }
            }
            self.stats[lane_id].stats = local;
        }
    };

    var shared = Shared{
        .lane_count = lanes,
        .enable_steal = cfg.enable_work_stealing,
        .ctx = ctx,
    };

    // Contiguous balanced partitioning: first `rem` lanes receive `base + 1` slabs.
    const base: usize = slab_count / lanes;
    const rem: usize = slab_count % lanes;
    var cursor: usize = 0;
    for (0..lanes) |lane| {
        const count = base + @as(usize, if (lane < rem) 1 else 0);
        const start: u32 = @intCast(cursor);
        const end: u32 = @intCast(cursor + count);
        shared.ranges[lane] = LaneRange.init(start, end);
        cursor += count;
    }
    std.debug.assert(cursor == slab_count);

    // Spawn lanes 1..lanes-1; caller thread executes lane 0 directly.
    // On thread-spawn failure, remaining lanes fail closed cleanly onto the caller.
    var threads: [max_lanes]?std.Thread = @splat(null);
    var spawned: usize = 0;
    for (1..lanes) |lane| {
        if (runtime_threads.spawn(.concurrent_gc_marker, .{}, Shared.runLane, .{ &shared, lane })) |th| {
            threads[lane] = th;
            spawned += 1;
        } else |_| {
            threads[lane] = null;
        }
    }

    // If every helper failed to spawn, disable work stealing before lane 0 runs
    // so lane 0 does not record unspawned fallback lanes as stolen (#164).
    if (spawned == 0) shared.enable_steal = false;

    // Caller executes lane 0, plus any unspawned fallback lanes.
    shared.runLane(0);
    for (1..lanes) |lane| {
        if (threads[lane] == null) {
            shared.runLane(lane);
        }
    }

    // Join all spawned helpers before merging stats deterministically.
    // Publish a blocked transition so a typed caller does not hold a runnable
    // scheduler slot while waiting on helper sweep lanes.
    {
        var blocking = runtime_threads.beginBlocking();
        defer blocking.end();
        for (1..lanes) |lane| {
            if (threads[lane]) |*th| th.join();
        }
    }

    var summary = MergedSweepSummary{
        .lanes_used = 1 + spawned,
        .used_parallel = spawned > 0,
    };
    for (0..lanes) |lane| {
        summary.mergeLane(shared.stats[lane].stats);
    }
    std.debug.assert(summary.slabs_swept == slab_count);
    return summary;
}

// ===========================================================================
// Tests: serial bypass, exact single-visit invariant, skewed stealing & TSan
// ===========================================================================

test "gc_parallel_sweep: small heaps bypass helper threads completely (#1272)" {
    const MockSlab = struct {
        live: u64,
        dead: u64,
        visits: std.atomic.Value(u32) = .init(0),
    };
    var slabs: [8]MockSlab = undefined;
    for (&slabs, 0..) |*s, i| {
        s.* = .{ .live = (i + 1) * 10, .dead = (i + 1) * 30 };
    }
    const Ctx = struct { slabs: []MockSlab };
    const sweep = struct {
        fn f(c: Ctx, idx: usize) SlabSweepResult {
            _ = c.slabs[idx].visits.fetchAdd(1, .acq_rel);
            const s = &c.slabs[idx];
            return .{
                .live_cells = s.live,
                .dead_cells = s.dead,
                .retained_bytes = s.live * 64,
                .reclaimed_bytes = s.dead * 64,
            };
        }
    }.f;

    const summary = runSweep(slabs.len, 128 * 1024, .{ .max_lanes = 4 }, Ctx{ .slabs = &slabs }, sweep);
    try std.testing.expect(!summary.used_parallel);
    try std.testing.expectEqual(@as(usize, 1), summary.lanes_used);
    try std.testing.expectEqual(@as(u64, 8), summary.slabs_swept);
    try std.testing.expectEqual(@as(u64, 0), summary.stolen_slabs);
    for (&slabs) |*s| try std.testing.expectEqual(@as(u32, 1), s.visits.load(.acquire));

    // Empty heap returns zeroed summary safely.
    const empty = runSweep(0, 0, .{}, Ctx{ .slabs = slabs[0..0] }, sweep);
    try std.testing.expectEqual(@as(u64, 0), empty.slabs_swept);
}

test "gc_parallel_sweep: 4-worker skewed-density parallel sweep visits all 512 slabs once with exact byte conservation (#1272)" {
    const slab_count = 512;
    const MockSlab = struct {
        live_cells: u64,
        dead_cells: u64,
        work_iters: u32,
        backing_reclaimed: u64,
        visits: std.atomic.Value(u32) = .init(0),
    };
    var slabs: [slab_count]MockSlab = undefined;
    var expected = MergedSweepSummary{};
    for (&slabs, 0..) |*s, i| {
        // Heavily skew work into lane 3 (last quarter of slabs) to trigger real work-stealing!
        const heavy = (i >= (slab_count * 3) / 4);
        const live: u64 = if (heavy) 200 else 10 + (i % 7);
        const dead: u64 = 256 - live;
        const backing: u64 = (dead / 4) * 128;
        s.* = .{
            .live_cells = live,
            .dead_cells = dead,
            .work_iters = if (heavy) 400 else 5,
            .backing_reclaimed = backing,
        };
        expected.slabs_swept += 1;
        expected.live_cells += live;
        expected.dead_cells += dead;
        expected.retained_bytes += live * 64;
        expected.reclaimed_bytes += dead * 64;
        expected.backing_reclaimed_bytes += backing;
    }

    const Ctx = struct { slabs: []MockSlab };
    const sweep = struct {
        fn f(c: Ctx, idx: usize) SlabSweepResult {
            const s = &c.slabs[idx];
            _ = s.visits.fetchAdd(1, .acq_rel);
            var spin: u32 = 0;
            while (spin < s.work_iters) : (spin += 1) {
                std.atomic.spinLoopHint();
            }
            return .{
                .live_cells = s.live_cells,
                .dead_cells = s.dead_cells,
                .retained_bytes = s.live_cells * 64,
                .reclaimed_bytes = s.dead_cells * 64,
                .backing_reclaimed_bytes = s.backing_reclaimed,
            };
        }
    }.f;

    // Run 4 consecutive sweeps to verify repeatability and exact conservation every cycle.
    for (0..4) |_| {
        for (&slabs) |*s| s.visits.store(0, .release);
        const summary = runSweep(
            slabs.len,
            slab_count * 256 * 64,
            .{ .max_lanes = 4, .min_slabs_for_parallel = 16, .min_bytes_for_parallel = 64 * 1024 },
            Ctx{ .slabs = &slabs },
            sweep,
        );
        if (!builtin.single_threaded) {
            try std.testing.expect(summary.used_parallel);
            try std.testing.expectEqual(@as(usize, 4), summary.lanes_used);
        }
        try std.testing.expectEqual(expected.slabs_swept, summary.slabs_swept);
        try std.testing.expectEqual(expected.slabs_swept, summary.owned_slabs + summary.stolen_slabs);
        try std.testing.expectEqual(expected.live_cells, summary.live_cells);
        try std.testing.expectEqual(expected.dead_cells, summary.dead_cells);
        try std.testing.expectEqual(expected.retained_bytes, summary.retained_bytes);
        try std.testing.expectEqual(expected.reclaimed_bytes, summary.reclaimed_bytes);
        try std.testing.expectEqual(expected.backing_reclaimed_bytes, summary.backing_reclaimed_bytes);
        for (&slabs) |*s| {
            try std.testing.expectEqual(@as(u32, 1), s.visits.load(.acquire));
        }
    }
}

test "gc_parallel_sweep: LaneRange concurrent owner/thief stress on boundary sizes is linearizable and TSan-clean (#1272)" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const total = 1024;
    var range = LaneRange.init(0, total);
    var seen: [total]std.atomic.Value(u32) = @splat(.init(0));

    const Worker = struct {
        range: *LaneRange,
        seen: *[total]std.atomic.Value(u32),
        is_owner: bool,
        fn run(self: @This()) void {
            while (if (self.is_owner) self.range.claimHead() else self.range.stealTail()) |idx| {
                _ = self.seen[idx].fetchAdd(1, .acq_rel);
            }
        }
    };

    var thieves: [3]std.Thread = undefined;
    for (0..3) |i| {
        thieves[i] = try std.Thread.spawn(.{}, Worker.run, .{Worker{
            .range = &range,
            .seen = &seen,
            .is_owner = false,
        }});
    }
    Worker.run(.{ .range = &range, .seen = &seen, .is_owner = true });
    for (&thieves) |*th| th.join();

    try std.testing.expectEqual(@as(u32, 0), range.remaining());
    for (&seen) |*slot| {
        try std.testing.expectEqual(@as(u32, 1), slot.load(.acquire));
    }
}
