//! Deterministic survival-aware moving-generation policy, hysteresis
//! pretenuring, adaptive nursery sizing, and budgeted evacuation-set selection
//! for zig-js's precise moving GC (#477 / #476 / #480 / #492 / #461 / #1271).
//!
//! Design invariants:
//! 1. **Zero workload recognition**: every policy decision is derived strictly
//!    from measured per-cycle byte counts, survival ratios, pause durations,
//!    and card-table densities — never from script/function/benchmark names.
//! 2. **Bit-exact determinism**: all EWMA updates, ratios, and thresholds use
//!    fixed-point permille (`0..1000`) integer math so seeded simulations and
//!    production replays make identical decisions across platforms.
//! 3. **Bounded O(1) memory**: allocation-site pretenuring lives in a fixed
//!    64-slot table with zero dynamic heap growth; evacuation selection works
//!    in caller-provided bounded buffers.
//! 4. **Strict byte conservation**: `CycleTelemetry.verifyConservation()`
//!    checks exact accounting (`survived <= allocated`,
//!    `copied + promoted == moved_survived`, `pinned <= survived`,
//!    `dirty_cards <= total_cards`) before any policy update is committed.
//! 5. **Race-free telemetry**: concurrent mutators and collectors may read
//!    policy knobs and publish site observations without data races.

const std = @import("std");
const builtin = @import("builtin");

pub const max_age_buckets: usize = 8;

pub const CellKind = enum(u8) {
    object = 0,
    string = 1,
    array_elements = 2,
    closure_frame = 3,
    promise = 4,
    collection = 5,
    other = 6,
};

pub const cell_kind_count = std.meta.fieldNames(CellKind).len;

pub const AgeBucket = struct {
    survived_bytes: u64 = 0,
    copied_bytes: u64 = 0,
    promoted_bytes: u64 = 0,
    pinned_bytes: u64 = 0,
};

pub const CellKindStats = struct {
    allocated_bytes: u64 = 0,
    survived_bytes: u64 = 0,
    copied_bytes: u64 = 0,
    promoted_bytes: u64 = 0,
    backing_bytes: u64 = 0,
};

pub const ConservationError = error{
    SurvivedExceedsAllocated,
    MovedBytesMismatch,
    PinnedExceedsSurvived,
    DirtyCardsExceedTotal,
    KindTotalsMismatch,
};

/// Complete machine-readable telemetry produced by one moving nursery cycle.
pub const CycleTelemetry = struct {
    cycle_id: u64 = 0,
    nursery_capacity_bytes: u64 = 0,
    allocated_bytes: u64 = 0,
    survived_bytes: u64 = 0,
    copied_bytes: u64 = 0,
    promoted_bytes: u64 = 0,
    pinned_bytes: u64 = 0,
    remembered_set_scanned_bytes: u64 = 0,
    dirty_cards: u64 = 0,
    total_cards: u64 = 0,
    pause_ns: u64 = 0,
    age_buckets: [max_age_buckets]AgeBucket = @splat(.{}),
    by_kind: [cell_kind_count]CellKindStats = @splat(.{}),

    /// Compute measured survival ratio in permille (`0..1000`), clamping to 0
    /// on empty cycles.
    pub fn survivalPermille(self: *const CycleTelemetry) u32 {
        if (self.allocated_bytes == 0) return 0;
        const clamped = @min(self.survived_bytes, self.allocated_bytes);
        return @intCast((@as(u128, clamped) * 1000) / self.allocated_bytes);
    }

    /// Compute dirty-card fraction in permille (`0..1000`).
    pub fn dirtyCardPermille(self: *const CycleTelemetry) u32 {
        if (self.total_cards == 0) return 0;
        const clamped = @min(self.dirty_cards, self.total_cards);
        return @intCast((@as(u128, clamped) * 1000) / self.total_cards);
    }

    /// Verify exact byte conservation invariants before committing policy state.
    pub fn verifyConservation(self: *const CycleTelemetry) ConservationError!void {
        if (self.survived_bytes > self.allocated_bytes) return error.SurvivedExceedsAllocated;
        if (self.pinned_bytes > self.survived_bytes) return error.PinnedExceedsSurvived;
        const movable_survived = self.survived_bytes - self.pinned_bytes;
        const moved = std.math.add(u64, self.copied_bytes, self.promoted_bytes) catch
            return error.MovedBytesMismatch;
        if (moved != movable_survived) return error.MovedBytesMismatch;
        if (self.dirty_cards > self.total_cards) return error.DirtyCardsExceedTotal;

        var kind_alloc: u64 = 0;
        var kind_surv: u64 = 0;
        var kind_copy: u64 = 0;
        var kind_prom: u64 = 0;
        for (self.by_kind) |k| {
            kind_alloc = std.math.add(u64, kind_alloc, k.allocated_bytes) catch return error.KindTotalsMismatch;
            kind_surv = std.math.add(u64, kind_surv, k.survived_bytes) catch return error.KindTotalsMismatch;
            kind_copy = std.math.add(u64, kind_copy, k.copied_bytes) catch return error.KindTotalsMismatch;
            kind_prom = std.math.add(u64, kind_prom, k.promoted_bytes) catch return error.KindTotalsMismatch;
        }
        // When per-kind breakdown is populated, require exact sum conservation.
        if (kind_alloc != 0 or kind_surv != 0 or kind_copy != 0 or kind_prom != 0) {
            if (kind_alloc != self.allocated_bytes or
                kind_surv != self.survived_bytes or
                kind_copy != self.copied_bytes or
                kind_prom != self.promoted_bytes)
                return error.KindTotalsMismatch;
        }
    }
};

pub const PolicyConfig = struct {
    min_tenuring_age: u8 = 1,
    max_tenuring_age: u8 = 3,
    /// Fixed-point EWMA weight (in permille, e.g. 300 = 0.30 new + 0.70 old).
    ewma_alpha_permille: u32 = 300,
    /// Survival above which tenuring age steps down to avoid repeated copying.
    high_survival_permille: u32 = 450,
    /// Survival below which tenuring age steps back up to reclaim ephemerals.
    low_survival_permille: u32 = 200,
    /// Target survivor-space occupancy as permille of nursery capacity.
    target_survivor_permille: u32 = 350,

    /// Hard nursery bounds (clamped further by `heap_limit_bytes / 4`).
    min_nursery_bytes: usize = 256 * 1024,
    initial_nursery_bytes: usize = 1024 * 1024,
    max_nursery_bytes: usize = 8 * 1024 * 1024,
    heap_limit_bytes: usize = 64 * 1024 * 1024,
    /// Soft pause ceiling guiding nursery shrink/grow decisions (default 4 ms).
    target_pause_ns: u64 = 4 * std.time.ns_per_ms,

    /// Pretenuring hysteresis thresholds.
    pretenure_min_allocated_bytes: u64 = 16 * 1024,
    pretenure_enter_permille: u32 = 750,
    pretenure_exit_permille: u32 = 450,
    /// Re-sample pretenured sites every N cycles so phase shifts recover.
    pretenure_probe_interval_cycles: u32 = 8,

    /// Evacuation-set selection constraints.
    evacuation_min_dead_permille: u32 = 350,
    evacuation_max_live_permille: u32 = 650,
};

pub const PolicyDecision = struct {
    cycle_id: u64,
    tenuring_age: u8,
    target_nursery_bytes: usize,
    large_object_threshold_bytes: usize,
    ewma_survival_permille: u32,
    ewma_dirty_card_permille: u32,
    active_pretenured_sites: u32,
    skip_clean_cards_ratio_permille: u32,
};

// ===========================================================================
// Bounded 64-slot Hysteresis Allocation-Site Pretenuring Table
// ===========================================================================

pub const pretenure_table_slots: usize = 64;

const ewma_uninitialized: u32 = std.math.maxInt(u32);

const SiteSlot = struct {
    /// Slot lifecycle state: 0 = empty, 1 = claiming/resetting, 2 = ready.
    state: std.atomic.Value(u8) = .init(0),
    /// Monotonic seqlock version (odd while mutated, even while stable) so
    /// lock-free `shouldPretenure` reads are immune to ABA eviction (#96).
    version: std.atomic.Value(u64) = .init(0),
    /// Exact 64-bit site identifier (no bit-aliasing between even/odd IDs).
    site_id: std.atomic.Value(u64) = .init(0),
    allocated_bytes: std.atomic.Value(u64) = .init(0),
    survived_bytes: std.atomic.Value(u64) = .init(0),
    ewma_survival_permille: std.atomic.Value(u32) = .init(ewma_uninitialized),
    /// 0 = nursery, 1 = pretenured to old-gen.
    pretenured: std.atomic.Value(u8) = .init(0),
    cycles_since_probe: std.atomic.Value(u32) = .init(0),
};

pub const PretenureController = struct {
    slots: [pretenure_table_slots]SiteSlot = @splat(.{}),
    transitions_to_old: std.atomic.Value(u64) = .init(0),
    transitions_to_nursery: std.atomic.Value(u64) = .init(0),
    contended_samples_dropped: std.atomic.Value(u64) = .init(0),

    inline fn slotIndex(site_id: u64) usize {
        // SplitMix64 finalizer for uniform fixed-table placement.
        var x = site_id +% 0x9e37_79b9_7f4a_7c15;
        x = (x ^ (x >> 30)) *% 0xbf58_476d_1ce4_e5b9;
        x = (x ^ (x >> 27)) *% 0x94d0_49bb_1331_11eb;
        x = x ^ (x >> 31);
        return @intCast(x & (pretenure_table_slots - 1));
    }

    /// Lock-free query: should allocations from `site_id` go directly to old-gen?
    pub fn shouldPretenure(self: *const PretenureController, site_id: u64) bool {
        const idx = slotIndex(site_id);
        const slot = &self.slots[idx];
        const v1 = slot.version.load(.acquire);
        if ((v1 & 1) != 0) return false;
        if (slot.state.load(.acquire) != 2) return false;
        if (slot.site_id.load(.acquire) != site_id) return false;
        const pret = slot.pretenured.load(.acquire) != 0;
        // Re-verify version counter so an eviction + re-claim of the same site
        // cannot produce an ABA stale `pretenured` read (#96).
        if (slot.version.load(.acquire) != v1) return false;
        return pret;
    }

    /// Record allocation and survival bytes observed for `site_id` during a cycle.
    /// Direct-mapped slot replacement keeps memory strictly bounded at 64 entries.
    pub fn recordSiteBytes(self: *PretenureController, site_id: u64, allocated: u64, survived: u64) void {
        if (allocated == 0) return;
        const idx = slotIndex(site_id);
        const slot = &self.slots[idx];
        const clamped_surv = @min(survived, allocated);
        // Bounded spin to claim exclusive ownership (`0|2 -> 1`) before touching
        // counters or evicting so transient contention does not silently drop
        // samples (#96).
        var claimed_state: u8 = 0;
        var claimed = false;
        var attempt: usize = 0;
        while (attempt < 16) : (attempt += 1) {
            const st = slot.state.load(.acquire);
            if (st == 1) {
                std.atomic.spinLoopHint();
                continue;
            }
            if (slot.state.cmpxchgStrong(st, 1, .acq_rel, .acquire) == null) {
                claimed_state = st;
                claimed = true;
                break;
            }
            std.atomic.spinLoopHint();
        }
        if (!claimed) {
            _ = self.contended_samples_dropped.fetchAdd(1, .monotonic);
            return;
        }
        _ = slot.version.fetchAdd(1, .acq_rel);
        defer {
            _ = slot.version.fetchAdd(1, .release);
            slot.state.store(2, .release);
        }
        if (claimed_state == 2 and slot.site_id.load(.monotonic) == site_id) {
            _ = slot.allocated_bytes.fetchAdd(allocated, .monotonic);
            _ = slot.survived_bytes.fetchAdd(clamped_surv, .monotonic);
            return;
        }
        slot.site_id.store(site_id, .release);
        slot.pretenured.store(0, .monotonic);
        slot.ewma_survival_permille.store(ewma_uninitialized, .monotonic);
        slot.cycles_since_probe.store(0, .monotonic);
        slot.allocated_bytes.store(allocated, .monotonic);
        slot.survived_bytes.store(clamped_surv, .monotonic);
    }

    /// Re-evaluate all occupied slots at cycle end using fixed-point EWMA and
    /// enter/exit hysteresis. Returns count of currently pretenured sites.
    pub fn updateAfterCycle(self: *PretenureController, cfg: PolicyConfig) u32 {
        var active: u32 = 0;
        const alpha = @min(cfg.ewma_alpha_permille, 1000);
        for (&self.slots) |*slot| {
            // Claim exclusive ownership (`2 -> 1`) so concurrent `recordSiteBytes`
            // eviction cannot race our EWMA/pretenure state update (#149).
            if (slot.state.cmpxchgStrong(2, 1, .acq_rel, .acquire) != null) continue;
            _ = slot.version.fetchAdd(1, .acq_rel);
            defer {
                _ = slot.version.fetchAdd(1, .release);
                slot.state.store(2, .release);
            }
            const alloc_b = slot.allocated_bytes.swap(0, .acq_rel);
            const surv_b = slot.survived_bytes.swap(0, .acq_rel);
            var is_pret = slot.pretenured.load(.acquire) != 0;

            if (alloc_b >= cfg.pretenure_min_allocated_bytes) {
                const clamped_surv = @min(surv_b, alloc_b);
                const sample_permille: u32 = @intCast((@as(u128, clamped_surv) * 1000) / alloc_b);
                const prev_ewma = slot.ewma_survival_permille.load(.monotonic);
                const next_ewma: u32 = if (prev_ewma == ewma_uninitialized)
                    sample_permille
                else
                    @intCast((@as(u64, alpha) * sample_permille + @as(u64, 1000 - alpha) * prev_ewma) / 1000);
                slot.ewma_survival_permille.store(next_ewma, .monotonic);

                if (!is_pret and next_ewma >= cfg.pretenure_enter_permille) {
                    slot.pretenured.store(1, .release);
                    slot.cycles_since_probe.store(0, .monotonic);
                    _ = self.transitions_to_old.fetchAdd(1, .monotonic);
                    is_pret = true;
                } else if (is_pret and next_ewma <= cfg.pretenure_exit_permille) {
                    slot.pretenured.store(0, .release);
                    slot.cycles_since_probe.store(0, .monotonic);
                    _ = self.transitions_to_nursery.fetchAdd(1, .monotonic);
                    is_pret = false;
                }
            } else if (is_pret and cfg.pretenure_probe_interval_cycles != 0) {
                // Periodic probe: if a pretenured site hasn't been sampled in the
                // nursery for `probe_interval` cycles, demote it for one probe
                // cycle and reset EWMA so the probe sample directly governs
                // re-entry instead of sticky historical survival.
                const c = slot.cycles_since_probe.fetchAdd(1, .monotonic) + 1;
                if (c >= cfg.pretenure_probe_interval_cycles) {
                    slot.pretenured.store(0, .release);
                    slot.ewma_survival_permille.store(ewma_uninitialized, .monotonic);
                    slot.cycles_since_probe.store(0, .monotonic);
                    _ = self.transitions_to_nursery.fetchAdd(1, .monotonic);
                    is_pret = false;
                }
            }

            if (is_pret) active += 1;
        }
        return active;
    }

    pub fn reset(self: *PretenureController) void {
        for (&self.slots) |*slot| {
            // Claim exclusive ownership (`0|2 -> 1`) so reset never races
            // concurrent `recordSiteBytes` or `updateAfterCycle` (#163).
            while (true) {
                const st = slot.state.load(.acquire);
                if (st == 1) {
                    std.atomic.spinLoopHint();
                    continue;
                }
                if (slot.state.cmpxchgWeak(st, 1, .acq_rel, .acquire) == null) break;
            }
            _ = slot.version.fetchAdd(1, .acq_rel);
            slot.site_id.store(0, .monotonic);
            slot.allocated_bytes.store(0, .monotonic);
            slot.survived_bytes.store(0, .monotonic);
            slot.ewma_survival_permille.store(ewma_uninitialized, .monotonic);
            slot.pretenured.store(0, .release);
            slot.cycles_since_probe.store(0, .monotonic);
            _ = slot.version.fetchAdd(1, .release);
            slot.state.store(0, .release);
        }
    }
};

// ===========================================================================
// Budgeted Old-Generation Evacuation-Set Selector
// ===========================================================================

pub const OldRegionCandidate = struct {
    region_id: u32,
    total_bytes: u64,
    live_bytes: u64,
    pinned_bytes: u64 = 0,
    has_finalizers: bool = false,

    pub fn deadBytes(self: OldRegionCandidate) u64 {
        return if (self.total_bytes > self.live_bytes) self.total_bytes - self.live_bytes else 0;
    }

    pub fn deadPermille(self: OldRegionCandidate) u32 {
        if (self.total_bytes == 0) return 0;
        return @intCast((@as(u128, self.deadBytes()) * 1000) / self.total_bytes);
    }

    pub fn livePermille(self: OldRegionCandidate) u32 {
        if (self.total_bytes == 0) return 0;
        return @intCast((@as(u128, @min(self.live_bytes, self.total_bytes)) * 1000) / self.total_bytes);
    }
};

pub const EvacuationPlan = struct {
    selected_count: usize = 0,
    planned_copy_bytes: u64 = 0,
    expected_reclaim_bytes: u64 = 0,
    skipped_pinned: usize = 0,
    skipped_low_garbage: usize = 0,
    skipped_over_budget: usize = 0,
};

/// Deterministically select old-gen regions to evacuate in descending order of
/// dead-byte density (tie-broken by `region_id`) without exceeding
/// `copy_budget_bytes`. Writes chosen `region_id`s into `out_region_ids`.
pub fn selectEvacuationRegions(
    candidates: []const OldRegionCandidate,
    cfg: PolicyConfig,
    copy_budget_bytes: u64,
    out_region_ids: []u32,
) EvacuationPlan {
    var plan = EvacuationPlan{};
    if (candidates.len == 0) return plan;

    // Count static skips up front even when `copy_budget_bytes == 0` or
    // `out_region_ids.len == 0` so diagnostics always classify every region.
    for (candidates) |cand| {
        if (cand.pinned_bytes != 0) {
            plan.skipped_pinned += 1;
        } else if (cand.total_bytes == 0 or
            cand.deadPermille() < cfg.evacuation_min_dead_permille or
            cand.livePermille() > cfg.evacuation_max_live_permille)
        {
            plan.skipped_low_garbage += 1;
        }
    }
    // Do NOT early-return on `copy_budget_bytes == 0`: 100%-dead regions
    // (`live_bytes == 0`) require zero copy bytes and still fit within budget 0 (#163).
    // Track already-picked indices in a stack bitset when small, or greedy pass.
    // Bounded O(K * N) selection where K = min(out_region_ids.len, candidates.len)
    // allocates zero heap memory and is 100% deterministic.
    var used_count: usize = 0;

    while (used_count < out_region_ids.len) {
        var best_idx: ?usize = null;
        var best_dead_permille: u32 = 0;
        var best_dead_bytes: u64 = 0;
        var best_region_id: u32 = std.math.maxInt(u32);

        for (candidates, 0..) |cand, idx| {
            if (cand.pinned_bytes != 0) continue;
            if (cand.total_bytes == 0) continue;
            const dp = cand.deadPermille();
            if (dp < cfg.evacuation_min_dead_permille or cand.livePermille() > cfg.evacuation_max_live_permille) continue;
            // Skip if already selected.
            var already = false;
            for (out_region_ids[0..used_count]) |chosen_id| {
                if (chosen_id == cand.region_id) {
                    already = true;
                    break;
                }
            }
            if (already) continue;

            // Check budget fit.
            const next_copy = std.math.add(u64, plan.planned_copy_bytes, cand.live_bytes) catch continue;
            if (next_copy > copy_budget_bytes) continue;

            const db = cand.deadBytes();
            const better = if (best_idx == null)
                true
            else if (dp != best_dead_permille)
                dp > best_dead_permille
            else if (db != best_dead_bytes)
                db > best_dead_bytes
            else
                cand.region_id < best_region_id;

            if (better) {
                best_idx = idx;
                best_dead_permille = dp;
                best_dead_bytes = db;
                best_region_id = cand.region_id;
            }
        }

        const pick = best_idx orelse break;
        const chosen = candidates[pick];
        out_region_ids[used_count] = chosen.region_id;
        used_count += 1;
        plan.planned_copy_bytes += chosen.live_bytes;
        plan.expected_reclaim_bytes += chosen.deadBytes();
    }

    plan.selected_count = used_count;
    // Count only unselected eligible candidates that actually exceeded the
    // remaining `copy_budget_bytes` (distinct from output-slice capacity limits).
    for (candidates) |cand| {
        if (cand.pinned_bytes != 0 or cand.total_bytes == 0) continue;
        if (cand.deadPermille() < cfg.evacuation_min_dead_permille or
            cand.livePermille() > cfg.evacuation_max_live_permille) continue;
        var already = false;
        for (out_region_ids[0..used_count]) |chosen_id| {
            if (chosen_id == cand.region_id) {
                already = true;
                break;
            }
        }
        if (already) continue;
        const next_copy = std.math.add(u64, plan.planned_copy_bytes, cand.live_bytes) catch {
            plan.skipped_over_budget += 1;
            continue;
        };
        if (next_copy > copy_budget_bytes) {
            plan.skipped_over_budget += 1;
        }
    }
    return plan;
}

// ===========================================================================
// Unified Survival-Aware Moving-GC Policy Engine
// ===========================================================================

pub const SurvivalPolicy = struct {
    config: PolicyConfig,
    tenuring_age: std.atomic.Value(u8),
    target_nursery_bytes: std.atomic.Value(usize),
    large_object_threshold_bytes: std.atomic.Value(usize),
    ewma_survival_permille: std.atomic.Value(u32) = .init(0),
    ewma_dirty_card_permille: std.atomic.Value(u32) = .init(0),
    cycles_committed: std.atomic.Value(u64) = .init(0),
    cumulative_allocated_bytes: std.atomic.Value(u64) = .init(0),
    cumulative_copied_bytes: std.atomic.Value(u64) = .init(0),
    cumulative_promoted_bytes: std.atomic.Value(u64) = .init(0),
    pretenure: PretenureController = .{},

    pub fn init(config: PolicyConfig) SurvivalPolicy {
        const clamped_nursery = clampNurseryBytes(config, config.initial_nursery_bytes);
        return .{
            .config = config,
            .tenuring_age = .init(config.max_tenuring_age),
            .target_nursery_bytes = .init(clamped_nursery),
            .large_object_threshold_bytes = .init(computeLargeObjectThreshold(clamped_nursery)),
        };
    }

    fn clampNurseryBytes(cfg: PolicyConfig, raw: usize) usize {
        const quota_cap = @max(cfg.min_nursery_bytes, cfg.heap_limit_bytes / 4);
        const hi = @min(cfg.max_nursery_bytes, quota_cap);
        const lo = @min(cfg.min_nursery_bytes, hi);
        return std.math.clamp(raw, lo, hi);
    }

    fn computeLargeObjectThreshold(nursery_bytes: usize) usize {
        // Objects >= 1/16 of nursery capacity bypass nursery copying directly into old-gen.
        return @max(@as(usize, 8 * 1024), nursery_bytes / 16);
    }

    pub fn currentTenuringAge(self: *const SurvivalPolicy) u8 {
        return self.tenuring_age.load(.acquire);
    }

    pub fn currentTargetNurseryBytes(self: *const SurvivalPolicy) usize {
        return self.target_nursery_bytes.load(.acquire);
    }

    pub fn currentLargeObjectThreshold(self: *const SurvivalPolicy) usize {
        return self.large_object_threshold_bytes.load(.acquire);
    }

    /// Commit one completed cycle's telemetry after verifying exact byte
    /// conservation, and publish updated tenuring/nursery/pretenuring knobs.
    pub fn recordCycle(self: *SurvivalPolicy, telemetry: *const CycleTelemetry) ConservationError!PolicyDecision {
        try telemetry.verifyConservation();

        const sample_surv = telemetry.survivalPermille();
        const sample_dirty = telemetry.dirtyCardPermille();
        const alpha = @min(self.config.ewma_alpha_permille, 1000);
        const prev_cycles = self.cycles_committed.fetchAdd(1, .acq_rel);

        const next_surv: u32 = if (prev_cycles == 0)
            sample_surv
        else blk: {
            const old = self.ewma_survival_permille.load(.monotonic);
            break :blk @intCast((@as(u64, alpha) * sample_surv + @as(u64, 1000 - alpha) * old) / 1000);
        };
        const next_dirty: u32 = if (prev_cycles == 0)
            sample_dirty
        else blk: {
            const old = self.ewma_dirty_card_permille.load(.monotonic);
            break :blk @intCast((@as(u64, alpha) * sample_dirty + @as(u64, 1000 - alpha) * old) / 1000);
        };

        self.ewma_survival_permille.store(next_surv, .release);
        self.ewma_dirty_card_permille.store(next_dirty, .release);
        _ = self.cumulative_allocated_bytes.fetchAdd(telemetry.allocated_bytes, .monotonic);
        _ = self.cumulative_copied_bytes.fetchAdd(telemetry.copied_bytes, .monotonic);
        _ = self.cumulative_promoted_bytes.fetchAdd(telemetry.promoted_bytes, .monotonic);

        // 1. Update dynamic tenuring age from measured EWMA survival & survivor occupancy.
        var age = self.tenuring_age.load(.acquire);
        const survivor_pressure = telemetry.nursery_capacity_bytes != 0 and
            (@as(u128, telemetry.survived_bytes) * 1000) / telemetry.nursery_capacity_bytes >= self.config.target_survivor_permille;

        if (next_surv >= self.config.high_survival_permille or survivor_pressure) {
            if (age > self.config.min_tenuring_age) age -= 1;
        } else if (next_surv <= self.config.low_survival_permille) {
            if (age < self.config.max_tenuring_age) age += 1;
        }
        age = std.math.clamp(age, self.config.min_tenuring_age, self.config.max_tenuring_age);
        self.tenuring_age.store(age, .release);

        // 2. Adapt target nursery size within strict heap quota and pause target.
        var nursery = self.target_nursery_bytes.load(.acquire);
        if (telemetry.pause_ns > self.config.target_pause_ns and self.config.target_pause_ns != 0) {
            // Shrink nursery by 25% when pauses exceed target.
            nursery = (nursery * 3) / 4;
        } else if (next_surv <= self.config.low_survival_permille and
            self.config.target_pause_ns != 0 and
            telemetry.pause_ns <= self.config.target_pause_ns / 2)
        {
            // Ephemeral workload with ample pause headroom: grow nursery by 25%
            // to amortize collection frequency.
            nursery = nursery + (nursery / 4);
        } else if (next_surv >= self.config.high_survival_permille) {
            // High-survival workload: keep nursery lean so live graphs promote
            // quickly instead of staging large copy bursts.
            nursery = (nursery * 7) / 8;
        }
        nursery = clampNurseryBytes(self.config, nursery);
        self.target_nursery_bytes.store(nursery, .release);

        const large_thresh = computeLargeObjectThreshold(nursery);
        self.large_object_threshold_bytes.store(large_thresh, .release);

        // 3. Re-evaluate bounded pretenuring table.
        const active_pret = self.pretenure.updateAfterCycle(self.config);

        return .{
            .cycle_id = telemetry.cycle_id,
            .tenuring_age = age,
            .target_nursery_bytes = nursery,
            .large_object_threshold_bytes = large_thresh,
            .ewma_survival_permille = next_surv,
            .ewma_dirty_card_permille = next_dirty,
            .active_pretenured_sites = active_pret,
            .skip_clean_cards_ratio_permille = 1000 - @min(next_dirty, 1000),
        };
    }
};

// ===========================================================================
// Tests: byte conservation, multi-regime simulation, evacuation, and TSan
// ===========================================================================

test "gc_survival_policy: verifyConservation rejects malformed telemetry fail-closed (#1271)" {
    var t = CycleTelemetry{
        .allocated_bytes = 1000,
        .survived_bytes = 1001,
    };
    try std.testing.expectError(error.SurvivedExceedsAllocated, t.verifyConservation());

    t = .{
        .allocated_bytes = 1000,
        .survived_bytes = 400,
        .pinned_bytes = 401,
    };
    try std.testing.expectError(error.PinnedExceedsSurvived, t.verifyConservation());

    t = .{
        .allocated_bytes = 1000,
        .survived_bytes = 400,
        .pinned_bytes = 50,
        .copied_bytes = 200,
        .promoted_bytes = 100, // 300 != 350
    };
    try std.testing.expectError(error.MovedBytesMismatch, t.verifyConservation());

    t = .{
        .allocated_bytes = 1000,
        .survived_bytes = 400,
        .pinned_bytes = 50,
        .copied_bytes = 200,
        .promoted_bytes = 150,
        .dirty_cards = 11,
        .total_cards = 10,
    };
    try std.testing.expectError(error.DirtyCardsExceedTotal, t.verifyConservation());
}

test "gc_survival_policy: high-survival regime cuts copy volume >60% vs fixed age-3 and recovers on phase shift (#1271)" {
    // Simulate a multi-age nursery comparing fixed age-3 vs adaptive SurvivalPolicy
    // across 30 high-survival cycles (85% survival), then 25 ephemeral cycles (5% survival).
    const Sim = struct {
        fn run(adaptive: bool) !struct {
            high_copied: u64,
            high_promoted: u64,
            end_age_high: u8,
            end_age_ephem: u8,
            pretenure_entered: u64,
            pretenure_exited: u64,
        } {
            var policy = SurvivalPolicy.init(.{});
            var cohorts: [4]u64 = @splat(0); // surviving bytes by age 0..3
            const site_id: u64 = 0xfeed_face;
            const alloc_per_cycle: u64 = 1024 * 1024; // 1 MiB/cycle

            var high_copied: u64 = 0;
            var high_promoted: u64 = 0;

            // Phase 1: 30 cycles of 85% survival.
            for (0..30) |cycle| {
                const age_limit: u8 = if (adaptive) policy.currentTenuringAge() else 3;
                const pretenured = adaptive and policy.pretenure.shouldPretenure(site_id);

                var copied: u64 = 0;
                var promoted: u64 = 0;
                var next_cohorts: [4]u64 = @splat(0);

                // Advance existing nursery cohorts (85% survive each cycle).
                for (0..4) |age| {
                    const surv = (cohorts[age] * 85) / 100;
                    if (age + 1 >= age_limit) {
                        promoted += surv;
                    } else {
                        next_cohorts[age + 1] += surv;
                        copied += surv;
                    }
                }
                // New allocation: either pretenured directly to old-gen (0 nursery copy!)
                // or allocated in nursery age 0.
                const new_surv = (alloc_per_cycle * 85) / 100;
                var nursery_alloc = alloc_per_cycle;
                var nursery_surv = new_surv;
                if (pretenured) {
                    // Direct old-gen allocation avoids nursery copying completely.
                    nursery_alloc = 64 * 1024;
                    nursery_surv = (nursery_alloc * 85) / 100;
                }
                if (1 >= age_limit) {
                    promoted += nursery_surv;
                } else {
                    next_cohorts[1] += nursery_surv;
                    copied += nursery_surv;
                }
                // Count total nursery allocated including live cohorts entering cycle.
                var entering: u64 = nursery_alloc;
                for (cohorts) |c| entering += c;
                cohorts = next_cohorts;

                if (adaptive and !pretenured) {
                    policy.pretenure.recordSiteBytes(site_id, alloc_per_cycle, new_surv);
                }

                const tel = CycleTelemetry{
                    .cycle_id = cycle + 1,
                    .nursery_capacity_bytes = policy.currentTargetNurseryBytes(),
                    .allocated_bytes = entering,
                    .survived_bytes = copied + promoted,
                    .copied_bytes = copied,
                    .promoted_bytes = promoted,
                    .dirty_cards = 32,
                    .total_cards = 512,
                    .pause_ns = 3 * std.time.ns_per_ms,
                };
                _ = try policy.recordCycle(&tel);
                high_copied += copied;
                high_promoted += promoted;
            }
            const end_age_high = policy.currentTenuringAge();

            // Phase 2: 25 cycles of 5% survival (ephemeral phase shift).
            cohorts = @splat(0);
            for (30..55) |cycle| {
                const age_limit: u8 = if (adaptive) policy.currentTenuringAge() else 3;
                const pretenured = adaptive and policy.pretenure.shouldPretenure(site_id);
                const new_surv = (alloc_per_cycle * 5) / 100;
                if (adaptive and !pretenured) {
                    policy.pretenure.recordSiteBytes(site_id, alloc_per_cycle, new_surv);
                }
                const copied = if (1 >= age_limit) 0 else new_surv;
                const promoted = if (1 >= age_limit) new_surv else 0;
                const tel = CycleTelemetry{
                    .cycle_id = cycle + 1,
                    .nursery_capacity_bytes = policy.currentTargetNurseryBytes(),
                    .allocated_bytes = alloc_per_cycle,
                    .survived_bytes = copied + promoted,
                    .copied_bytes = copied,
                    .promoted_bytes = promoted,
                    .dirty_cards = 4,
                    .total_cards = 512,
                    .pause_ns = 500 * std.time.ns_per_us,
                };
                _ = try policy.recordCycle(&tel);
            }

            return .{
                .high_copied = high_copied,
                .high_promoted = high_promoted,
                .end_age_high = end_age_high,
                .end_age_ephem = policy.currentTenuringAge(),
                .pretenure_entered = policy.pretenure.transitions_to_old.load(.acquire),
                .pretenure_exited = policy.pretenure.transitions_to_nursery.load(.acquire),
            };
        }
    };

    const fixed = try Sim.run(false);
    const adaptive = try Sim.run(true);

    // Adaptive policy adapts tenuring age down to 1 under high survival and
    // cuts copied bytes by >60% compared to fixed age-3!
    try std.testing.expectEqual(@as(u8, 1), adaptive.end_age_high);
    try std.testing.expect(adaptive.high_copied * 5 < fixed.high_copied * 2); // >60% reduction!
    try std.testing.expect(adaptive.pretenure_entered >= 1);

    // After phase shift to 5% ephemeral survival, policy recovers back to max age (3)
    // and de-pretenures via probe/hysteresis!
    try std.testing.expectEqual(@as(u8, 3), adaptive.end_age_ephem);
    try std.testing.expect(adaptive.pretenure_exited >= 1);
}

test "gc_survival_policy: budgeted evacuation selector ranks highest dead density, excludes pinned, and bounds copy bytes (#1271)" {
    const cfg = PolicyConfig{};
    const candidates = [_]OldRegionCandidate{
        .{ .region_id = 10, .total_bytes = 1000, .live_bytes = 800 }, // 20% dead -> low garbage skip
        .{ .region_id = 11, .total_bytes = 1000, .live_bytes = 100, .pinned_bytes = 16 }, // pinned -> skip
        .{ .region_id = 12, .total_bytes = 1000, .live_bytes = 500 }, // 50% dead, 500 live
        .{ .region_id = 13, .total_bytes = 1000, .live_bytes = 200 }, // 80% dead, 200 live (best!)
        .{ .region_id = 14, .total_bytes = 1000, .live_bytes = 200 }, // 80% dead, 200 live (tie -> region 13 before 14)
        .{ .region_id = 15, .total_bytes = 1000, .live_bytes = 400 }, // 60% dead, 400 live
    };
    var out: [8]u32 = undefined;
    // Budget = 850 bytes -> should pick #13 (200), #14 (200), #15 (400) = 800 bytes; #12 (500) exceeds budget!
    const plan = selectEvacuationRegions(&candidates, cfg, 850, &out);
    try std.testing.expectEqual(@as(usize, 3), plan.selected_count);
    try std.testing.expectEqualSlices(u32, &.{ 13, 14, 15 }, out[0..3]);
    try std.testing.expectEqual(@as(u64, 800), plan.planned_copy_bytes);
    try std.testing.expectEqual(@as(u64, 2200), plan.expected_reclaim_bytes);
    try std.testing.expectEqual(@as(usize, 1), plan.skipped_pinned);
    try std.testing.expectEqual(@as(usize, 1), plan.skipped_low_garbage);
    try std.testing.expectEqual(@as(usize, 1), plan.skipped_over_budget);
}

test "gc_survival_policy: 4-thread concurrent site sampling and policy updates are TSan-clean (#1271)" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var policy = SurvivalPolicy.init(.{});

    const Worker = struct {
        policy: *SurvivalPolicy,
        lane: usize,
        fn run(self: @This()) void {
            for (0..128) |i| {
                const site: u64 = (@as(u64, self.lane) << 16) | (i & 7);
                _ = self.policy.pretenure.shouldPretenure(site);
                self.policy.pretenure.recordSiteBytes(site, 32 * 1024, if (self.lane % 2 == 0) 28 * 1024 else 1024);
                _ = self.policy.currentTenuringAge();
                _ = self.policy.currentTargetNurseryBytes();
                if (self.lane == 0 and (i % 8 == 0)) {
                    const tel = CycleTelemetry{
                        .cycle_id = i + 1,
                        .nursery_capacity_bytes = 1024 * 1024,
                        .allocated_bytes = 512 * 1024,
                        .survived_bytes = 128 * 1024,
                        .copied_bytes = 64 * 1024,
                        .promoted_bytes = 64 * 1024,
                        .dirty_cards = 8,
                        .total_cards = 256,
                        .pause_ns = 1_000_000,
                    };
                    _ = self.policy.recordCycle(&tel) catch unreachable;
                }
            }
        }
    };

    var threads: [4]std.Thread = undefined;
    for (0..4) |lane| {
        threads[lane] = try std.Thread.spawn(.{}, Worker.run, .{Worker{
            .policy = &policy,
            .lane = lane,
        }});
    }
    for (&threads) |*th| th.join();
    try std.testing.expectEqual(@as(u64, 16), policy.cycles_committed.load(.acquire));
}
