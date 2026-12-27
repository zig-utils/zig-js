//! Deterministic cost-benefit tiering, OSR eligibility, and reason-classified
//! exponential backoff policy (#481 / #480 / #500 / #1167).
//!
//! Governs interpreter -> VM -> baseline -> optimizer -> OSR promotion and
//! demotion decisions without benchmark/source-name heuristics, magic global
//! counters, or permanent JIT disablement on a single transient miss.

const std = @import("std");
const executable_memory = @import("executable_memory.zig");

pub const Tier = enum(u8) {
    interpreter = 0,
    vm = 1,
    baseline = 2,
    optimizer = 3,

    pub fn isNative(self: Tier) bool {
        return self == .baseline or self == .optimizer;
    }
};

pub const Decision = enum(u8) {
    stay,
    promote_vm,
    promote_baseline,
    promote_optimizer,
    osr_baseline,
    osr_optimizer,
    demote_to_baseline,
    demote_to_vm,
};

pub const BackoffReason = enum(u8) {
    transient_deopt,
    shape_invalidation,
    polymorphic_site,
    unsupported_feature,
    code_budget_pressure,
    policy_restricted,
    compile_oom,
};

pub const Config = struct {
    /// Heat weights per entry vs loop backedge.
    entry_weight: u64 = 16,
    backedge_weight: u64 = 4,

    /// Base heat thresholds for a small function (<= `size_unit_bytes`).
    vm_heat_threshold: u64 = 32,
    baseline_heat_threshold: u64 = 128,
    optimizer_heat_threshold: u64 = 1024,

    /// Loop backedge thresholds for mid-invocation OSR.
    osr_baseline_backedges: u32 = 64,
    osr_optimizer_backedges: u32 = 512,

    /// Functions larger than this scale compile thresholds linearly (clamped at 8x)
    /// so giant one-shot scripts do not spend compile CPU/code memory.
    size_unit_bytes: u32 = 256,
    max_size_multiplier: u64 = 8,

    /// Base cooldown in heat units on a transient deopt/invalidation (doubles per
    /// consecutive failure via `backoff_shift`, capped at `max_backoff_shift`).
    base_cooldown_heat: u64 = 128,
    max_backoff_shift: u5 = 6, // up to 64x base cooldown

    /// Consecutive optimizer deopts/invalidations before demoting & pinning to
    /// baseline until `noteEvidenceChange()` observes new profiling evidence.
    max_optimizer_deopts_before_pin: u16 = 4,
    /// Polymorphic site penalty factor added to optimizer threshold (per site).
    polymorphic_penalty_pct: u64 = 25,
};

pub const BudgetState = struct {
    live_code_bytes: usize = 0,
    max_code_bytes: usize = 32 * 1024 * 1024,
    policy: executable_memory.RuntimePolicy = .allow_native,

    pub fn fromProcess(max_code_bytes: usize) BudgetState {
        const snap = executable_memory.accountingSnapshot();
        return .{
            .live_code_bytes = snap.live_code_bytes,
            .max_code_bytes = max_code_bytes,
            .policy = executable_memory.runtimePolicy(),
        };
    }

    /// Integer percentage [0..100] of the native executable code budget consumed.
    pub fn pressurePercent(self: BudgetState) u8 {
        if (self.max_code_bytes == 0) return 100;
        if (self.live_code_bytes >= self.max_code_bytes) return 100;
        return @intCast((@as(u128, self.live_code_bytes) * 100) / self.max_code_bytes);
    }

    /// Threshold multiplier driven by executable-code memory pressure (#480):
    /// <75% => 1x, 75..89% => 2x, 90..99% => 4x, 100% => null (block new native compiles).
    pub fn nativeThresholdMultiplier(self: BudgetState) ?u64 {
        if (self.policy == .restricted_no_jit) return null;
        const pct = self.pressurePercent();
        if (pct >= 100) return null;
        if (pct >= 90) return 4;
        if (pct >= 75) return 2;
        return 1;
    }
};

pub const FunctionProfile = struct {
    bytecode_size: u32,
    current_tier: Tier = .interpreter,
    pinned_max_tier: Tier = .optimizer,
    /// Permanent upper tier ceiling set only by `.unsupported_feature`;
    /// preserved across transient failures and `noteEvidenceChange()`.
    permanent_max_tier: Tier = .optimizer,
    entries: u64 = 0,
    backedges: u64 = 0,
    polymorphic_sites: u16 = 0,
    deopt_count: u16 = 0,
    invalidation_count: u16 = 0,
    reject_count: u16 = 0,
    consecutive_failures: u16 = 0,
    backoff_shift: u5 = 0,
    cooldown_until_heat: u64 = 0,
    evidence_epoch: u64 = 0,
    last_reason: ?BackoffReason = null,

    pub fn heat(self: *const FunctionProfile, cfg: Config) u64 {
        const e = std.math.mul(u64, self.entries, cfg.entry_weight) catch std.math.maxInt(u64);
        const b = std.math.mul(u64, self.backedges, cfg.backedge_weight) catch std.math.maxInt(u64);
        return std.math.add(u64, e, b) catch std.math.maxInt(u64);
    }

    fn sizeMultiplier(self: *const FunctionProfile, cfg: Config) u64 {
        if (cfg.size_unit_bytes == 0 or self.bytecode_size <= cfg.size_unit_bytes) return 1;
        const units = (@as(u64, self.bytecode_size) + cfg.size_unit_bytes - 1) / cfg.size_unit_bytes;
        return @min(units, cfg.max_size_multiplier);
    }

    fn effectiveThreshold(self: *const FunctionProfile, base: u64, cfg: Config, budget_mult: u64, apply_poly: bool) u64 {
        var t = std.math.mul(u64, base, self.sizeMultiplier(cfg)) catch return std.math.maxInt(u64);
        t = std.math.mul(u64, t, budget_mult) catch return std.math.maxInt(u64);
        if (apply_poly and self.polymorphic_sites > 0) {
            const pct = 100 + @as(u64, self.polymorphic_sites) * cfg.polymorphic_penalty_pct;
            t = std.math.mul(u64, t, pct) catch return std.math.maxInt(u64);
            t /= 100;
        }
        return t;
    }

    /// Record one function invocation and compute the next tiering decision.
    pub fn onEntry(self: *FunctionProfile, cfg: Config, budget: BudgetState) Decision {
        self.entries +|= 1;
        return self.evaluate(cfg, budget);
    }

    /// Record loop backedges inside an invocation and check OSR eligibility.
    pub fn onLoopBackedges(self: *FunctionProfile, delta: u32, cfg: Config, budget: BudgetState) Decision {
        self.backedges +|= delta;
        const h = self.heat(cfg);
        if (h < self.cooldown_until_heat) return .stay;

        const budget_mult = budget.nativeThresholdMultiplier() orelse {
            // Restricted-JIT or full native code budget: VM promotion is still allowed.
            if (self.current_tier == .interpreter and self.pinned_max_tier != .interpreter and
                h >= self.effectiveThreshold(cfg.vm_heat_threshold, cfg, 1, false))
            {
                return .promote_vm;
            }
            return .stay;
        };

        if (self.current_tier != .optimizer and self.pinned_max_tier == .optimizer) {
            const osr_opt_req = self.effectiveThreshold(cfg.osr_optimizer_backedges, cfg, budget_mult, true);
            if (self.backedges >= osr_opt_req) return .osr_optimizer;
        }
        if ((self.current_tier == .interpreter or self.current_tier == .vm) and
            @intFromEnum(self.pinned_max_tier) >= @intFromEnum(Tier.baseline))
        {
            const osr_base_req = self.effectiveThreshold(cfg.osr_baseline_backedges, cfg, budget_mult, false);
            if (self.backedges >= osr_base_req) return .osr_baseline;
        }
        return .stay;
    }

    /// Evaluate the current profile without advancing counters.
    pub fn evaluate(self: *const FunctionProfile, cfg: Config, budget: BudgetState) Decision {
        const h = self.heat(cfg);
        if (h < self.cooldown_until_heat) return .stay;

        const maybe_budget_mult = budget.nativeThresholdMultiplier();

        if (maybe_budget_mult) |budget_mult| {
            if (self.current_tier == .baseline and self.pinned_max_tier == .optimizer) {
                if (h >= self.effectiveThreshold(cfg.optimizer_heat_threshold, cfg, budget_mult, true)) {
                    return .promote_optimizer;
                }
            }
            if ((self.current_tier == .interpreter or self.current_tier == .vm) and
                @intFromEnum(self.pinned_max_tier) >= @intFromEnum(Tier.baseline))
            {
                if (h >= self.effectiveThreshold(cfg.baseline_heat_threshold, cfg, budget_mult, false)) {
                    return .promote_baseline;
                }
            }
        }

        if (self.current_tier == .interpreter and @intFromEnum(self.pinned_max_tier) >= @intFromEnum(Tier.vm)) {
            if (h >= self.effectiveThreshold(cfg.vm_heat_threshold, cfg, 1, false)) {
                return .promote_vm;
            }
        }
        return .stay;
    }

    /// Commit a successful tier transition, resetting consecutive failure backoff.
    pub fn noteTierPromoted(self: *FunctionProfile, new_tier: Tier) void {
        self.current_tier = new_tier;
        self.consecutive_failures = 0;
        self.backoff_shift = 0;
        self.cooldown_until_heat = 0;
    }

    /// Record a deoptimization, invalidation, or compilation rejection with
    /// reason-classified exponential backoff and optional demotion.
    pub fn recordFailure(self: *FunctionProfile, attempted_tier: Tier, reason: BackoffReason, cfg: Config) Decision {
        self.last_reason = reason;
        const h = self.heat(cfg);

        switch (reason) {
            .unsupported_feature => {
                self.reject_count +|= 1;
                // Do not retry an unsupported tier repeatedly; permanently cap max tier strictly below it.
                const cap: Tier = switch (attempted_tier) {
                    .optimizer => .baseline,
                    .baseline => .vm,
                    .vm, .interpreter => .interpreter,
                };
                if (@intFromEnum(cap) < @intFromEnum(self.permanent_max_tier)) {
                    self.permanent_max_tier = cap;
                }
                if (@intFromEnum(cap) < @intFromEnum(self.pinned_max_tier)) {
                    self.pinned_max_tier = cap;
                }
                if (@intFromEnum(self.current_tier) > @intFromEnum(cap)) {
                    self.current_tier = cap;
                    return if (cap == .baseline) .demote_to_baseline else .demote_to_vm;
                }
                return .stay;
            },
            .policy_restricted => {
                self.reject_count +|= 1;
                self.cooldown_until_heat = h +| cfg.base_cooldown_heat;
                if (self.current_tier.isNative()) {
                    self.current_tier = .vm;
                    return .demote_to_vm;
                }
                return .stay;
            },
            .code_budget_pressure, .compile_oom => {
                self.reject_count +|= 1;
                self.consecutive_failures +|= 1;
                const cooldown = cfg.base_cooldown_heat <<| @as(u6, self.backoff_shift);
                self.cooldown_until_heat = h +| cooldown;
                if (self.backoff_shift < cfg.max_backoff_shift) self.backoff_shift += 1;
                return .stay;
            },
            .polymorphic_site => {
                self.polymorphic_sites +|= 1;
                self.deopt_count +|= 1;
                self.consecutive_failures +|= 1;
                const cooldown = (cfg.base_cooldown_heat <<| @as(u6, self.backoff_shift)) *| 2;
                self.cooldown_until_heat = h +| cooldown;
                if (self.backoff_shift < cfg.max_backoff_shift) self.backoff_shift += 1;
                if (self.current_tier == .optimizer) {
                    self.current_tier = .baseline;
                    return .demote_to_baseline;
                }
                return .stay;
            },
            .transient_deopt, .shape_invalidation => {
                if (reason == .transient_deopt)
                    self.deopt_count +|= 1
                else
                    self.invalidation_count +|= 1;
                self.consecutive_failures +|= 1;
                const cooldown = cfg.base_cooldown_heat <<| @as(u6, self.backoff_shift);
                self.cooldown_until_heat = h +| cooldown;
                if (self.backoff_shift < cfg.max_backoff_shift) self.backoff_shift += 1;

                if (attempted_tier == .optimizer or self.current_tier == .optimizer) {
                    if (self.consecutive_failures >= cfg.max_optimizer_deopts_before_pin and
                        @intFromEnum(Tier.baseline) < @intFromEnum(self.pinned_max_tier))
                    {
                        self.pinned_max_tier = .baseline;
                    }
                    if (self.current_tier == .optimizer) {
                        self.current_tier = .baseline;
                        return .demote_to_baseline;
                    }
                }
                return .stay;
            },
        }
    }

    /// Signal that new profiling evidence has arrived (e.g. settled shape feedback
    /// or type profile stability), reopening eligibility up to `permanent_max_tier`
    /// without erasing `.unsupported_feature` caps.
    pub fn noteEvidenceChange(self: *FunctionProfile) void {
        self.evidence_epoch = if (self.evidence_epoch == std.math.maxInt(u64)) 1 else self.evidence_epoch + 1;
        self.pinned_max_tier = self.permanent_max_tier;
        if (self.permanent_max_tier != .interpreter) {
            self.consecutive_failures = 0;
            self.backoff_shift = 0;
            self.cooldown_until_heat = 0;
        }
    }
};

/// Race-safe atomic function tiering profile for shared-realm no-GIL execution
/// (#481 / #502 / #470 / #1257). Hot mutator paths (`onEntry`, `onLoopBackedges`)
/// perform only lock-free atomic updates; background compilation commits are
/// fenced by `evidence_epoch` so stale artifacts can never promote an invalidated
/// function.
pub const SharedFunctionProfile = struct {
    bytecode_size: u32,
    current_tier: std.atomic.Value(u8) = std.atomic.Value(u8).init(@intFromEnum(Tier.interpreter)),
    pinned_max_tier: std.atomic.Value(u8) = std.atomic.Value(u8).init(@intFromEnum(Tier.optimizer)),
    permanent_max_tier: std.atomic.Value(u8) = std.atomic.Value(u8).init(@intFromEnum(Tier.optimizer)),
    entries: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    backedges: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    polymorphic_sites: std.atomic.Value(u16) = std.atomic.Value(u16).init(0),
    deopt_count: std.atomic.Value(u16) = std.atomic.Value(u16).init(0),
    invalidation_count: std.atomic.Value(u16) = std.atomic.Value(u16).init(0),
    reject_count: std.atomic.Value(u16) = std.atomic.Value(u16).init(0),
    consecutive_failures: std.atomic.Value(u16) = std.atomic.Value(u16).init(0),
    backoff_shift: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
    cooldown_until_heat: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    evidence_epoch: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    last_reason: std.atomic.Value(u8) = std.atomic.Value(u8).init(0xff),
    snapshot_seq: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    transition_lock: std.atomic.Mutex = .unlocked,

    pub fn init(bytecode_size: u32) SharedFunctionProfile {
        return .{ .bytecode_size = bytecode_size };
    }

    pub fn epoch(self: *const SharedFunctionProfile) u64 {
        return self.evidence_epoch.load(.acquire);
    }

    pub fn currentTier(self: *const SharedFunctionProfile) Tier {
        return @enumFromInt(self.current_tier.load(.acquire));
    }

    pub fn snapshot(self: *const SharedFunctionProfile) FunctionProfile {
        // Lock-free seqlock retry loop ensures correlated tier/pin/cooldown/epoch
        // fields are never observed in a torn mid-transition state even on
        // weakly-ordered ARM64 hardware (#234): all payload loads use `.acquire`
        // and the closing `seq2` load uses `.seq_cst` so no payload read can
        // reorder past `seq2`.
        while (true) {
            const seq1 = self.snapshot_seq.load(.acquire);
            if ((seq1 & 1) != 0) {
                std.atomic.spinLoopHint();
                continue;
            }
            const raw_reason = self.last_reason.load(.acquire);
            const prof = FunctionProfile{
                .bytecode_size = self.bytecode_size,
                .current_tier = @enumFromInt(self.current_tier.load(.acquire)),
                .pinned_max_tier = @enumFromInt(self.pinned_max_tier.load(.acquire)),
                .permanent_max_tier = @enumFromInt(self.permanent_max_tier.load(.acquire)),
                .entries = self.entries.load(.acquire),
                .backedges = self.backedges.load(.acquire),
                .polymorphic_sites = self.polymorphic_sites.load(.acquire),
                .deopt_count = self.deopt_count.load(.acquire),
                .invalidation_count = self.invalidation_count.load(.acquire),
                .reject_count = self.reject_count.load(.acquire),
                .consecutive_failures = self.consecutive_failures.load(.acquire),
                .backoff_shift = @intCast(@min(self.backoff_shift.load(.acquire), 31)),
                .cooldown_until_heat = self.cooldown_until_heat.load(.acquire),
                .evidence_epoch = self.evidence_epoch.load(.acquire),
                .last_reason = if (raw_reason == 0xff) null else @enumFromInt(raw_reason),
            };
            const seq2 = self.snapshot_seq.load(.seq_cst);
            if (seq1 == seq2) return prof;
        }
    }

    /// Lock-free hot entry counter increment + tier decision.
    pub fn onEntry(self: *SharedFunctionProfile, cfg: Config, budget: BudgetState) Decision {
        _ = self.entries.fetchAdd(1, .monotonic);
        const snap = self.snapshot();
        return snap.evaluate(cfg, budget);
    }

    /// Lock-free hot loop backedge increment + OSR eligibility check.
    pub fn onLoopBackedges(self: *SharedFunctionProfile, delta: u32, cfg: Config, budget: BudgetState) Decision {
        _ = self.backedges.fetchAdd(delta, .monotonic);
        var snap = self.snapshot();
        // `onLoopBackedges` on `FunctionProfile` adds `delta` again, so pass 0
        // to evaluate with the already-updated atomic `backedges` snapshot.
        return snap.onLoopBackedges(0, cfg, budget);
    }

    /// Epoch-fenced promotion commit: returns `false` if `evidence_epoch` has
    /// changed since compilation started or if `new_tier` exceeds `pinned_max_tier`.
    /// Serialized under `transition_lock` so concurrent `recordFailure` /
    /// `noteEvidenceChange` calls cannot race or lose permanent tier caps.
    fn bumpEvidenceEpochLocked(self: *SharedFunctionProfile) u64 {
        const cur = self.evidence_epoch.load(.monotonic);
        const next: u64 = if (cur == std.math.maxInt(u64)) 1 else cur + 1;
        self.evidence_epoch.store(next, .release);
        return next;
    }

    pub fn tryCommitTierPromotion(self: *SharedFunctionProfile, new_tier: Tier, expected_epoch: u64) bool {
        self.lockTransition();
        defer self.transition_lock.unlock();
        if (self.evidence_epoch.load(.acquire) != expected_epoch) return false;
        const max_tier: Tier = @enumFromInt(self.pinned_max_tier.load(.acquire));
        if (@intFromEnum(new_tier) > @intFromEnum(max_tier)) return false;
        const cur = self.current_tier.load(.acquire);
        if (cur < @intFromEnum(new_tier)) {
            const seq = self.snapshot_seq.load(.monotonic);
            // `.seq_cst` odd store ensures subsequent payload writes cannot float
            // above the odd sequence transition on weakly-ordered ARM64 (#234).
            self.snapshot_seq.store(seq +% 1, .seq_cst);
            self.current_tier.store(@intFromEnum(new_tier), .release);
            self.consecutive_failures.store(0, .release);
            self.backoff_shift.store(0, .release);
            self.cooldown_until_heat.store(0, .release);
            self.snapshot_seq.store(seq +% 2, .release);
        }
        return true;
    }

    /// Record a deopt, invalidation, or compilation failure atomically, advancing
    /// `evidence_epoch` on deopts/invalidations so any in-flight compile for the
    /// prior epoch is rejected at commit time.
    pub fn recordFailure(self: *SharedFunctionProfile, attempted_tier: Tier, reason: BackoffReason, cfg: Config) Decision {
        self.lockTransition();
        defer self.transition_lock.unlock();
        var snap = self.snapshot();
        const decision = snap.recordFailure(attempted_tier, reason, cfg);
        const seq = self.snapshot_seq.load(.monotonic);
        self.snapshot_seq.store(seq +% 1, .seq_cst);
        if (reason == .transient_deopt or reason == .shape_invalidation or reason == .polymorphic_site or reason == .unsupported_feature) {
            _ = self.bumpEvidenceEpochLocked();
        }
        self.last_reason.store(@intFromEnum(reason), .release);
        self.pinned_max_tier.store(@intFromEnum(snap.pinned_max_tier), .release);
        self.permanent_max_tier.store(@intFromEnum(snap.permanent_max_tier), .release);
        self.current_tier.store(@intFromEnum(snap.current_tier), .release);
        self.polymorphic_sites.store(snap.polymorphic_sites, .release);
        self.deopt_count.store(snap.deopt_count, .release);
        self.invalidation_count.store(snap.invalidation_count, .release);
        self.reject_count.store(snap.reject_count, .release);
        self.consecutive_failures.store(snap.consecutive_failures, .release);
        self.backoff_shift.store(snap.backoff_shift, .release);
        self.cooldown_until_heat.store(snap.cooldown_until_heat, .release);
        self.snapshot_seq.store(seq +% 2, .release);
        return decision;
    }

    /// Advance evidence epoch and reopen eligibility up to `permanent_max_tier`
    /// without erasing `.unsupported_feature` caps.
    pub fn noteEvidenceChange(self: *SharedFunctionProfile) u64 {
        self.lockTransition();
        defer self.transition_lock.unlock();
        const seq = self.snapshot_seq.load(.monotonic);
        self.snapshot_seq.store(seq +% 1, .seq_cst);
        const next_epoch = self.bumpEvidenceEpochLocked();
        const perm = self.permanent_max_tier.load(.acquire);
        self.pinned_max_tier.store(perm, .release);
        if (perm != @intFromEnum(Tier.interpreter)) {
            self.consecutive_failures.store(0, .release);
            self.backoff_shift.store(0, .release);
            self.cooldown_until_heat.store(0, .release);
        }
        self.snapshot_seq.store(seq +% 2, .release);
        return next_epoch;
    }

    fn lockTransition(self: *SharedFunctionProfile) void {
        var spins: usize = 0;
        while (!self.transition_lock.tryLock()) : (spins += 1) {
            if ((spins & 0x3f) == 0x3f) std.Thread.yield() catch {} else std.atomic.spinLoopHint();
        }
    }
};

// ===========================================================================
// Deterministic policy state-machine & backoff tests (#481 / #1167)
// ===========================================================================

test "tier_policy: cold functions stay uncompiled and warm functions promote cleanly across all tiers" {
    const cfg = Config{};
    const budget = BudgetState{};
    var prof = FunctionProfile{ .bytecode_size = 128 };

    // 1st call: cold -> stays interpreter!
    try std.testing.expectEqual(Decision.stay, prof.onEntry(cfg, budget));
    // 2nd call: heat = 32 -> promotes to VM
    try std.testing.expectEqual(Decision.promote_vm, prof.onEntry(cfg, budget));
    prof.noteTierPromoted(.vm);

    // Calls 3..7 stay in VM (heat 48..112 < 128)
    for (0..5) |_| {
        try std.testing.expectEqual(Decision.stay, prof.onEntry(cfg, budget));
    }
    // Call 8: heat = 128 -> promotes to baseline
    try std.testing.expectEqual(Decision.promote_baseline, prof.onEntry(cfg, budget));
    prof.noteTierPromoted(.baseline);

    // Calls 9..63 stay in baseline (heat 144..1008 < 1024)
    for (0..55) |_| {
        try std.testing.expectEqual(Decision.stay, prof.onEntry(cfg, budget));
    }
    // Call 64: heat = 1024 -> promotes to optimizer!
    try std.testing.expectEqual(Decision.promote_optimizer, prof.onEntry(cfg, budget));
    prof.noteTierPromoted(.optimizer);
    try std.testing.expectEqual(Decision.stay, prof.onEntry(cfg, budget));
}

test "tier_policy: size scaling, OSR loop promotion, budget pressure, and restricted-JIT policy" {
    const cfg = Config{};

    // Large function (1024 B = 4x size_unit_bytes) requires 4x heat for baseline (512 vs 128).
    var large = FunctionProfile{ .bytecode_size = 1024, .current_tier = .vm };
    for (0..31) |_| try std.testing.expectEqual(Decision.stay, large.onEntry(cfg, .{}));
    try std.testing.expectEqual(Decision.promote_baseline, large.onEntry(cfg, .{}));

    // Hot single-entry loop triggers mid-invocation OSR directly from VM -> baseline -> optimizer.
    var loopy = FunctionProfile{ .bytecode_size = 128, .current_tier = .vm };
    try std.testing.expectEqual(Decision.stay, loopy.onLoopBackedges(32, cfg, .{}));
    try std.testing.expectEqual(Decision.osr_baseline, loopy.onLoopBackedges(32, cfg, .{}));
    loopy.noteTierPromoted(.baseline);
    try std.testing.expectEqual(Decision.osr_optimizer, loopy.onLoopBackedges(448, cfg, .{}));

    // High code budget pressure (92% full => 4x threshold) holds back promotion; 100% blocks native.
    var under_pressure = FunctionProfile{ .bytecode_size = 128, .current_tier = .vm, .entries = 8 };
    const tight_92 = BudgetState{ .live_code_bytes = 92, .max_code_bytes = 100 };
    try std.testing.expectEqual(Decision.stay, under_pressure.evaluate(cfg, tight_92));
    under_pressure.entries = 32; // heat = 512 == 128 * 4
    try std.testing.expectEqual(Decision.promote_baseline, under_pressure.evaluate(cfg, tight_92));

    const full_100 = BudgetState{ .live_code_bytes = 100, .max_code_bytes = 100 };
    try std.testing.expectEqual(Decision.stay, under_pressure.evaluate(cfg, full_100));

    // Restricted-JIT blocks native tiers while still permitting VM tier!
    var restricted_fn = FunctionProfile{ .bytecode_size = 128, .entries = 100 };
    const restricted_budget = BudgetState{ .policy = .restricted_no_jit };
    try std.testing.expectEqual(Decision.promote_vm, restricted_fn.evaluate(cfg, restricted_budget));
    restricted_fn.noteTierPromoted(.vm);
    try std.testing.expectEqual(Decision.stay, restricted_fn.evaluate(cfg, restricted_budget));
}

test "tier_policy: reason-classified exponential backoff, pin cap, and evidence-change recovery" {
    const cfg = Config{};
    const budget = BudgetState{};
    var prof = FunctionProfile{ .bytecode_size = 128, .current_tier = .optimizer, .entries = 100 };

    // Single transient deopt demotes to baseline and sets exponential cooldown (128 heat),
    // but does NOT permanently disable optimizer!
    try std.testing.expectEqual(Decision.demote_to_baseline, prof.recordFailure(.optimizer, .transient_deopt, cfg));
    try std.testing.expectEqual(Tier.baseline, prof.current_tier);
    try std.testing.expectEqual(Tier.optimizer, prof.pinned_max_tier);
    try std.testing.expectEqual(Decision.stay, prof.evaluate(cfg, budget));

    // After cooldown expires (8 more entries = 128 heat), optimizer retries cleanly!
    prof.entries += 8;
    try std.testing.expectEqual(Decision.promote_optimizer, prof.evaluate(cfg, budget));

    // Repeated invalidations escalate backoff exponentially and pin to baseline at threshold (4).
    for (0..3) |_| {
        _ = prof.recordFailure(.optimizer, .shape_invalidation, cfg);
    }
    try std.testing.expectEqual(Tier.baseline, prof.pinned_max_tier);
    prof.entries += 10_000;
    try std.testing.expectEqual(Decision.stay, prof.evaluate(cfg, budget));

    // New profiling evidence re-opens optimizer eligibility cleanly!
    prof.noteEvidenceChange();
    try std.testing.expectEqual(Tier.optimizer, prof.pinned_max_tier);
    try std.testing.expectEqual(Decision.promote_optimizer, prof.evaluate(cfg, budget));

    // Unsupported feature permanently pins below attempted tier even across evidence changes.
    _ = prof.recordFailure(.optimizer, .unsupported_feature, cfg);
    try std.testing.expectEqual(Tier.baseline, prof.pinned_max_tier);
    prof.noteEvidenceChange();
    try std.testing.expectEqual(Tier.baseline, prof.pinned_max_tier);
}

test "tier_policy: BudgetState.fromProcess tracks live executable memory and runtime policy" {
    const budget = BudgetState.fromProcess(1024 * 1024);
    try std.testing.expectEqual(@as(usize, 1024 * 1024), budget.max_code_bytes);
    try std.testing.expectEqual(executable_memory.runtimePolicy(), budget.policy);
    try std.testing.expectEqual(executable_memory.accountingSnapshot().live_code_bytes, budget.live_code_bytes);
}
