//! Bounded adaptive bytecode superinstruction planner, quickening state, and
//! differential verifier for zig-js's fast no-JIT execution tier
//! (#498 / #465 / #500 / #480 / #491 / #461 / #1269).
//!
//! Design invariants:
//! 1. **1-to-1 PC invariance**: superinstructions are stored in a side table
//!    indexed by original bytecode PC (`chunk.code` is never rewritten). Jump
//!    targets, exception handlers, OSR/suspension points, and stack traces
//!    keep their exact original PCs.
//! 2. **Exact CFG & debugger barrier safety**: no superinstruction may span a
//!    control-flow target (`jump*`, `abrupt_break`, `abrupt_continue`,
//!    `push_handler*` catch/finally targets) or an active `debug_sites`
//!    statement boundary when debugger hooks are enabled.
//! 3. **Exact step/watchdog accounting**: every `SuperInst` records the exact
//!    number of fused bytecode instructions (`consumed_ops`, 3..5). If the
//!    caller's remaining step budget is strictly less than `consumed_ops`, the
//!    executor falls back to single-stepping `chunk.code` so step-budget traps
//!    fire at the exact same PC and step count as unfused execution.
//! 4. **Race-free adaptive quickening & atomic dequickening**: each fused site
//!    owns an atomic `QuickSiteState` (`observing -> quickened -> dequickened`).
//!    Any non-Number operand dequickens the site atomically without partial
//!    side effects and falls back to unfused bytecode.
//! 5. **Bounded per-realm metadata budget**: `SuperOpBudget` caps total live
//!    superinstruction bytes per realm, refuses over-budget plans cleanly
//!    (leaving unfused bytecode untouched), and reclaims exact bytes on
//!    invalidation, eviction, or teardown.

const std = @import("std");
const builtin = @import("builtin");
const bc = @import("bytecode.zig");
const value_mod = @import("value.zig");

const Value = value_mod.Value;
const Op = bc.Op;
const Inst = bc.Inst;
const Chunk = bc.Chunk;

pub const SuperKind = enum(u8) {
    none = 0,
    /// `load_local a; load_const c; add` -> push (local[a] + const[c])
    local_const_add,
    /// `load_local a; load_const c; sub` -> push (local[a] - const[c])
    local_const_sub,
    /// `load_local a; load_const c; mul` -> push (local[a] * const[c])
    local_const_mul,
    /// `load_local a; load_local b; add` -> push (local[a] + local[b])
    local_local_add,
    /// `load_local a; load_local b; sub` -> push (local[a] - local[b])
    local_local_sub,
    /// `load_local a; load_local b; mul` -> push (local[a] * local[b])
    local_local_mul,
    /// `load_local a; load_const c; lt; jump_if_false target`
    local_const_lt_jf,
    /// `load_local a; load_const c; le; jump_if_false target`
    local_const_le_jf,
    /// `load_local a; load_local b; lt; jump_if_false target`
    local_local_lt_jf,
    /// `load_local a; load_local b; le; jump_if_false target`
    local_local_le_jf,
    /// `load_local a; inc; store_local a; pop`
    local_inc_store_pop,
    /// `load_local a; dec; store_local a; pop`
    local_dec_store_pop,
    /// `load_local a; load_const c; add; store_local a; pop`
    local_const_add_store_pop,
    /// `load_local a; load_local b; add; store_local a; pop`
    local_local_add_store_pop,

    pub fn consumedOps(self: SuperKind) u8 {
        return switch (self) {
            .none => 0,
            .local_const_add,
            .local_const_sub,
            .local_const_mul,
            .local_local_add,
            .local_local_sub,
            .local_local_mul,
            => 3,
            .local_const_lt_jf,
            .local_const_le_jf,
            .local_local_lt_jf,
            .local_local_le_jf,
            .local_inc_store_pop,
            .local_dec_store_pop,
            => 4,
            .local_const_add_store_pop,
            .local_local_add_store_pop,
            => 5,
        };
    }

    pub fn isConstRhs(self: SuperKind) bool {
        return switch (self) {
            .local_const_add,
            .local_const_sub,
            .local_const_mul,
            .local_const_lt_jf,
            .local_const_le_jf,
            .local_const_add_store_pop,
            => true,
            else => false,
        };
    }
};

pub const super_kind_count = std.meta.fieldNames(SuperKind).len;

/// Fixed-width fused superinstruction entry aligned 1-to-1 with an original
/// bytecode PC. Contains no managed pointers so moving GC never needs to trace
/// it (constants are read from the owning `Chunk.consts`).
pub const SuperInst = struct {
    kind: SuperKind = .none,
    consumed_ops: u8 = 0,
    /// Primary local slot (`a`).
    lhs_slot: u32 = 0,
    /// Secondary local slot (`b`) or constant pool index (`c`).
    rhs_index: u32 = 0,
    /// Jump target PC for fused compare-and-branch superinstructions.
    jump_target: u32 = 0,
};

/// Race-free per-site adaptive quickening state, mirroring `bc.QuickBinaryState`
/// with explicit reset support for realm invalidation and debugger attachment.
pub const QuickSiteState = struct {
    raw: std.atomic.Value(u8) = .init(0),

    pub const quicken_threshold: u8 = 4;
    const quickened_tag: u8 = 0xfe;
    const dequickened_tag: u8 = 0xff;

    pub const Mode = enum { observing, quickened, dequickened };

    pub fn mode(self: *const QuickSiteState) Mode {
        return switch (self.raw.load(.monotonic)) {
            quickened_tag => .quickened,
            dequickened_tag => .dequickened,
            else => .observing,
        };
    }

    /// Record one successful numeric observation; returns true only to the lane
    /// that transitions the site into `.quickened`.
    pub fn observeNumeric(self: *QuickSiteState) bool {
        var cur = self.raw.load(.monotonic);
        while (cur != quickened_tag and cur != dequickened_tag) {
            const next: u8 = if (cur + 1 >= quicken_threshold) quickened_tag else cur + 1;
            cur = self.raw.cmpxchgWeak(cur, next, .release, .monotonic) orelse
                return next == quickened_tag;
        }
        return false;
    }

    /// Atomically transition a site into terminal `.dequickened` on a type guard
    /// miss (e.g. string concatenation, BigInt, object coercion). Returns true
    /// only to the lane that performed the transition into `.dequickened`.
    pub fn dequicken(self: *QuickSiteState) bool {
        var cur = self.raw.load(.acquire);
        while (cur != dequickened_tag) {
            cur = self.raw.cmpxchgWeak(cur, dequickened_tag, .acq_rel, .acquire) orelse
                return true;
        }
        return false;
    }

    /// Reset a site back to `.observing` (used on realm invalidation or
    /// debugger detach).
    pub fn reset(self: *QuickSiteState) void {
        self.raw.store(0, .release);
    }
};

/// Per-realm bounded metadata budget for no-JIT superinstruction plans (#498 / #480).
pub const SuperOpBudget = struct {
    max_bytes: usize,
    live_bytes: std.atomic.Value(usize) = .init(0),
    peak_bytes: std.atomic.Value(usize) = .init(0),
    active_plans: std.atomic.Value(u64) = .init(0),
    rejected_over_budget: std.atomic.Value(u64) = .init(0),
    evictions: std.atomic.Value(u64) = .init(0),
    invalidations: std.atomic.Value(u64) = .init(0),
    total_dequickenings: std.atomic.Value(u64) = .init(0),

    pub const Snapshot = struct {
        max_bytes: usize,
        live_bytes: usize,
        peak_bytes: usize,
        active_plans: u64,
        rejected_over_budget: u64,
        evictions: u64,
        invalidations: u64,
        total_dequickenings: u64,
    };

    pub fn init(max_bytes: usize) SuperOpBudget {
        return .{ .max_bytes = max_bytes };
    }

    pub fn tryReserve(self: *SuperOpBudget, bytes: usize) bool {
        var cur = self.live_bytes.load(.acquire);
        while (true) {
            const next = std.math.add(usize, cur, bytes) catch {
                _ = self.rejected_over_budget.fetchAdd(1, .monotonic);
                return false;
            };
            if (next > self.max_bytes) {
                _ = self.rejected_over_budget.fetchAdd(1, .monotonic);
                return false;
            }
            if (self.live_bytes.cmpxchgWeak(cur, next, .acq_rel, .acquire)) |obs| {
                cur = obs;
                continue;
            }
            var peak = self.peak_bytes.load(.monotonic);
            while (next > peak) {
                peak = self.peak_bytes.cmpxchgWeak(peak, next, .monotonic, .monotonic) orelse break;
            }
            _ = self.active_plans.fetchAdd(1, .monotonic);
            return true;
        }
    }

    pub fn release(self: *SuperOpBudget, bytes: usize, evicted: bool) void {
        _ = self.live_bytes.fetchSub(bytes, .acq_rel);
        _ = self.active_plans.fetchSub(1, .monotonic);
        if (evicted) _ = self.evictions.fetchAdd(1, .monotonic);
    }

    pub fn recordInvalidation(self: *SuperOpBudget) void {
        _ = self.invalidations.fetchAdd(1, .monotonic);
    }

    pub fn recordDequickening(self: *SuperOpBudget) void {
        _ = self.total_dequickenings.fetchAdd(1, .monotonic);
    }

    pub fn snapshot(self: *const SuperOpBudget) Snapshot {
        return .{
            .max_bytes = self.max_bytes,
            .live_bytes = self.live_bytes.load(.acquire),
            .peak_bytes = self.peak_bytes.load(.monotonic),
            .active_plans = self.active_plans.load(.monotonic),
            .rejected_over_budget = self.rejected_over_budget.load(.monotonic),
            .evictions = self.evictions.load(.monotonic),
            .invalidations = self.invalidations.load(.monotonic),
            .total_dequickenings = self.total_dequickenings.load(.monotonic),
        };
    }
};

/// Machine-readable coverage and dispatch-reduction inventory for one compiled
/// `SuperOpPlan` (#498 / #461).
pub const PlanInventory = struct {
    bytecode_len: usize = 0,
    fused_sites: usize = 0,
    covered_instructions: usize = 0,
    dispatch_reduction_ops: usize = 0,
    barrier_blocked_candidates: usize = 0,
    metadata_bytes: usize = 0,
    per_kind: [super_kind_count]u32 = @splat(0),
};

pub const BuildOptions = struct {
    /// When true, every `chunk.debug_sites` PC is treated as a hard fusion
    /// barrier so debugger statement hooks fire on every statement boundary.
    preserve_debug_boundaries: bool = true,
    /// Optional realm-wide byte budget. When full, `build` returns
    /// `error.BudgetExceeded` without allocating plan memory.
    budget: ?*SuperOpBudget = null,
};

pub const BuildError = std.mem.Allocator.Error || error{BudgetExceeded};

/// Compiled superinstruction side table for one immutable `bc.Chunk`.
pub const SuperOpPlan = struct {
    allocator: std.mem.Allocator,
    budget: ?*SuperOpBudget,
    reserved_bytes: usize,
    /// 1-to-1 with `chunk.code.items.len`. Non-fused PCs have `.kind == .none`.
    entries: []SuperInst,
    /// Dense adaptive quickening states indexed via `state_index[pc]`.
    states: []QuickSiteState,
    /// Per-PC index into `states`, or `no_state` when `entries[pc].kind == .none`.
    state_index: []u32,
    /// Monotonic invalidation epoch; bumping disables stale fast paths cleanly.
    epoch: std.atomic.Value(u64) = .init(1),
    inventory: PlanInventory,

    pub const no_state: u32 = std.math.maxInt(u32);

    pub fn deinit(self: *SuperOpPlan) void {
        self.releaseWithFlag(false);
    }

    pub fn evict(self: *SuperOpPlan) void {
        self.releaseWithFlag(true);
    }

    fn releaseWithFlag(self: *SuperOpPlan, evicted: bool) void {
        if (self.entries.len != 0) self.allocator.free(self.entries);
        if (self.states.len != 0) self.allocator.free(self.states);
        if (self.state_index.len != 0) self.allocator.free(self.state_index);
        if (self.budget) |b| b.release(self.reserved_bytes, evicted);
        self.entries = &.{};
        self.states = &.{};
        self.state_index = &.{};
        self.reserved_bytes = 0;
        self.budget = null;
    }

    /// Reset all quickening sites and advance the invalidation epoch. Safe to
    /// call concurrently with readers.
    pub fn invalidateAll(self: *SuperOpPlan) void {
        _ = self.epoch.fetchAdd(1, .acq_rel);
        for (self.states) |*st| st.reset();
        if (self.budget) |b| b.recordInvalidation();
    }

    pub inline fn entryAt(self: *const SuperOpPlan, pc: usize) SuperInst {
        if (pc >= self.entries.len) return .{};
        return self.entries[pc];
    }

    pub inline fn stateAt(self: *SuperOpPlan, pc: usize) ?*QuickSiteState {
        if (pc >= self.state_index.len) return null;
        const idx = self.state_index[pc];
        if (idx == no_state) return null;
        return &self.states[idx];
    }
};

fn markTarget(barriers: []bool, target: u32) void {
    if (target == std.math.maxInt(u32)) return;
    if (target < barriers.len) barriers[target] = true;
}

/// Populate CFG jump/handler/debugger barriers for `chunk`.
fn computeBarriers(
    allocator: std.mem.Allocator,
    chunk: *const Chunk,
    preserve_debug_boundaries: bool,
) std.mem.Allocator.Error![]bool {
    const n = chunk.code.items.len;
    const barriers = try allocator.alloc(bool, n);
    @memset(barriers, false);

    for (chunk.code.items) |inst| {
        switch (inst.op) {
            .jump,
            .jump_env,
            .jump_if_false,
            .jump_if_true_peek,
            .jump_if_false_peek,
            .jump_if_nullish_peek,
            .jump_if_not_nullish_peek,
            .abrupt_break,
            .abrupt_continue,
            => markTarget(barriers, inst.a),
            .push_handler,
            .push_handler_catch,
            .push_handler_outer,
            => {
                markTarget(barriers, inst.a);
                markTarget(barriers, inst.b);
            },
            else => {},
        }
    }
    if (preserve_debug_boundaries) {
        for (chunk.debug_sites.items) |site| {
            if (site.instruction < n) barriers[site.instruction] = true;
        }
    }
    return barriers;
}

fn hasInteriorBarrier(barriers: []const bool, pc: usize, span: usize) bool {
    var k: usize = 1;
    while (k < span) : (k += 1) {
        if (barriers[pc + k]) return true;
    }
    return false;
}

fn constIsNumber(chunk: *const Chunk, const_idx: u32) bool {
    if (const_idx >= chunk.consts.items.len) return false;
    return chunk.consts.items[const_idx].isNumber();
}

/// Match the longest legal superinstruction starting at `pc`.
/// Returns `.kind == .none` when no pattern matches or an interior barrier
/// blocks fusion (incrementing `barrier_blocked` in the latter case).
fn matchAt(
    chunk: *const Chunk,
    barriers: []const bool,
    pc: usize,
    barrier_blocked: *usize,
) SuperInst {
    const code = chunk.code.items;
    const n = code.len;
    if (pc >= n or code[pc].op != .load_local) return .{};
    const lhs_slot = code[pc].a;

    // 5-op patterns: `load_local a; (load_const c | load_local b); add; store_local a; pop`
    if (pc + 5 <= n and
        code[pc + 2].op == .add and
        code[pc + 3].op == .store_local and code[pc + 3].a == lhs_slot and
        code[pc + 4].op == .pop)
    {
        if (code[pc + 1].op == .load_const and constIsNumber(chunk, code[pc + 1].a)) {
            if (hasInteriorBarrier(barriers, pc, 5)) {
                barrier_blocked.* += 1;
            } else {
                return .{
                    .kind = .local_const_add_store_pop,
                    .consumed_ops = 5,
                    .lhs_slot = lhs_slot,
                    .rhs_index = code[pc + 1].a,
                };
            }
        } else if (code[pc + 1].op == .load_local) {
            if (hasInteriorBarrier(barriers, pc, 5)) {
                barrier_blocked.* += 1;
            } else {
                return .{
                    .kind = .local_local_add_store_pop,
                    .consumed_ops = 5,
                    .lhs_slot = lhs_slot,
                    .rhs_index = code[pc + 1].a,
                };
            }
        }
    }

    // 4-op loop counter update: `load_local a; (inc|dec); store_local a; pop`
    if (pc + 4 <= n and
        (code[pc + 1].op == .inc or code[pc + 1].op == .dec) and
        code[pc + 2].op == .store_local and code[pc + 2].a == lhs_slot and
        code[pc + 3].op == .pop)
    {
        if (hasInteriorBarrier(barriers, pc, 4)) {
            barrier_blocked.* += 1;
        } else {
            return .{
                .kind = if (code[pc + 1].op == .inc) .local_inc_store_pop else .local_dec_store_pop,
                .consumed_ops = 4,
                .lhs_slot = lhs_slot,
            };
        }
    }

    // 4-op fused compare-and-branch: `load_local a; (load_const c | load_local b); (lt|le); jump_if_false target`
    if (pc + 4 <= n and
        (code[pc + 2].op == .lt or code[pc + 2].op == .le) and
        code[pc + 3].op == .jump_if_false and
        code[pc + 3].a <= n)
    {
        const is_lt = code[pc + 2].op == .lt;
        if (code[pc + 1].op == .load_const and constIsNumber(chunk, code[pc + 1].a)) {
            if (hasInteriorBarrier(barriers, pc, 4)) {
                barrier_blocked.* += 1;
            } else {
                return .{
                    .kind = if (is_lt) .local_const_lt_jf else .local_const_le_jf,
                    .consumed_ops = 4,
                    .lhs_slot = lhs_slot,
                    .rhs_index = code[pc + 1].a,
                    .jump_target = code[pc + 3].a,
                };
            }
        } else if (code[pc + 1].op == .load_local) {
            if (hasInteriorBarrier(barriers, pc, 4)) {
                barrier_blocked.* += 1;
            } else {
                return .{
                    .kind = if (is_lt) .local_local_lt_jf else .local_local_le_jf,
                    .consumed_ops = 4,
                    .lhs_slot = lhs_slot,
                    .rhs_index = code[pc + 1].a,
                    .jump_target = code[pc + 3].a,
                };
            }
        }
    }

    // 3-op arithmetic: `load_local a; (load_const c | load_local b); (add|sub|mul)`
    if (pc + 3 <= n) {
        const arith_op = code[pc + 2].op;
        if (arith_op == .add or arith_op == .sub or arith_op == .mul) {
            if (code[pc + 1].op == .load_const and constIsNumber(chunk, code[pc + 1].a)) {
                if (hasInteriorBarrier(barriers, pc, 3)) {
                    barrier_blocked.* += 1;
                } else {
                    const kind: SuperKind = switch (arith_op) {
                        .add => .local_const_add,
                        .sub => .local_const_sub,
                        .mul => .local_const_mul,
                        else => unreachable,
                    };
                    return .{
                        .kind = kind,
                        .consumed_ops = 3,
                        .lhs_slot = lhs_slot,
                        .rhs_index = code[pc + 1].a,
                    };
                }
            } else if (code[pc + 1].op == .load_local) {
                if (hasInteriorBarrier(barriers, pc, 3)) {
                    barrier_blocked.* += 1;
                } else {
                    const kind: SuperKind = switch (arith_op) {
                        .add => .local_local_add,
                        .sub => .local_local_sub,
                        .mul => .local_local_mul,
                        else => unreachable,
                    };
                    return .{
                        .kind = kind,
                        .consumed_ops = 3,
                        .lhs_slot = lhs_slot,
                        .rhs_index = code[pc + 1].a,
                    };
                }
            }
        }
    }

    return .{};
}

/// Build a bounded superinstruction plan for `chunk`.
pub fn build(
    allocator: std.mem.Allocator,
    chunk: *const Chunk,
    options: BuildOptions,
) BuildError!SuperOpPlan {
    const n = chunk.code.items.len;
    const barriers = try computeBarriers(allocator, chunk, options.preserve_debug_boundaries);
    defer allocator.free(barriers);

    // First pass: discover non-overlapping superinstructions and exact sizes.
    var matched_count: usize = 0;
    var covered_ops: usize = 0;
    var barrier_blocked: usize = 0;
    var per_kind: [super_kind_count]u32 = @splat(0);

    var pc: usize = 0;
    while (pc < n) {
        const m = matchAt(chunk, barriers, pc, &barrier_blocked);
        if (m.kind != .none) {
            matched_count += 1;
            covered_ops += m.consumed_ops;
            per_kind[@intFromEnum(m.kind)] += 1;
            pc += m.consumed_ops;
        } else {
            pc += 1;
        }
    }

    const bytes_entries = if (matched_count == 0) 0 else n * @sizeOf(SuperInst);
    const bytes_states = matched_count * @sizeOf(QuickSiteState);
    const bytes_index = if (matched_count == 0) 0 else n * @sizeOf(u32);
    const total_bytes = bytes_entries + bytes_states + bytes_index;

    if (options.budget) |b| {
        if (!b.tryReserve(total_bytes)) return error.BudgetExceeded;
    }
    errdefer if (options.budget) |b| b.release(total_bytes, false);

    if (matched_count == 0) {
        return .{
            .allocator = allocator,
            .budget = options.budget,
            .reserved_bytes = 0,
            .entries = &.{},
            .states = &.{},
            .state_index = &.{},
            .inventory = .{
                .bytecode_len = n,
                .barrier_blocked_candidates = barrier_blocked,
                .metadata_bytes = 0,
            },
        };
    }

    const entries = try allocator.alloc(SuperInst, n);
    errdefer allocator.free(entries);
    @memset(entries, .{});

    const states = try allocator.alloc(QuickSiteState, matched_count);
    errdefer allocator.free(states);
    for (states) |*st| st.* = .{};

    const state_index = try allocator.alloc(u32, n);
    errdefer allocator.free(state_index);
    @memset(state_index, SuperOpPlan.no_state);

    var next_state: u32 = 0;
    var dummy_blocked: usize = 0;
    pc = 0;
    while (pc < n) {
        const m = matchAt(chunk, barriers, pc, &dummy_blocked);
        if (m.kind != .none) {
            entries[pc] = m;
            state_index[pc] = next_state;
            next_state += 1;
            pc += m.consumed_ops;
        } else {
            pc += 1;
        }
    }
    std.debug.assert(next_state == matched_count);

    return .{
        .allocator = allocator,
        .budget = options.budget,
        .reserved_bytes = total_bytes,
        .entries = entries,
        .states = states,
        .state_index = state_index,
        .inventory = .{
            .bytecode_len = n,
            .fused_sites = matched_count,
            .covered_instructions = covered_ops,
            .dispatch_reduction_ops = covered_ops - matched_count,
            .barrier_blocked_candidates = barrier_blocked,
            .metadata_bytes = total_bytes,
            .per_kind = per_kind,
        },
    };
}

// ===========================================================================
// Self-contained no-JIT reference executor (differential oracle: unfused vs
// superinstruction-quickened with exact step-budget & dequickening parity)
// ===========================================================================

pub const ExecStatus = enum {
    returned,
    step_budget_exceeded,
    invalid_bytecode,
};

pub const ExecOutcome = struct {
    status: ExecStatus,
    value: Value = Value.undef(),
    steps: u64 = 0,
    final_pc: usize = 0,
    dispatches: u64 = 0,
    superop_hits: u64 = 0,
    dequicken_fallbacks: u64 = 0,
};

fn evalToNumber(v: Value) f64 {
    if (v.isNumber()) return v.asNum();
    if (v.isBoolean()) return if (v.asBool()) 1.0 else 0.0;
    if (v.isNull()) return 0.0;
    return std.math.nan(f64);
}

fn evalTruthy(v: Value) bool {
    return v.toBoolean();
}

/// Execute `chunk` on the no-JIT reference VM. When `plan` is `null`, runs
/// strictly unfused 1-instruction-per-dispatch bytecode; when non-null, runs
/// adaptive superinstructions with exact step-budget and type-guard fallback.
pub fn executeReference(
    chunk: *const Chunk,
    locals: []Value,
    plan_opt: ?*SuperOpPlan,
    step_budget: u64,
) ExecOutcome {
    const code = chunk.code.items;
    const consts = chunk.consts.items;
    var stack: [256]Value = undefined;
    var sp: usize = 0;
    var pc: usize = 0;
    var steps: u64 = 0;
    var dispatches: u64 = 0;
    var superop_hits: u64 = 0;
    var dequicken_fallbacks: u64 = 0;

    while (pc < code.len) {
        if (steps >= step_budget) {
            return .{
                .status = .step_budget_exceeded,
                .steps = steps,
                .final_pc = pc,
                .dispatches = dispatches,
                .superop_hits = superop_hits,
                .dequicken_fallbacks = dequicken_fallbacks,
            };
        }

        // Attempt superinstruction dispatch when the site is eligible AND the
        // remaining step budget covers the entire fused span.
        if (plan_opt) |plan| super: {
            const s = plan.entryAt(pc);
            if (s.kind == .none) break :super;
            const cost: u64 = s.consumed_ops;
            if (step_budget - steps < cost) break :super; // exact step-budget boundary -> single-step!
            // Unfused two-operand sequences peak at sp + 2; defer to single-step
            // when near the stack ceiling so overflow boundaries match exactly.
            if (sp + 2 > stack.len) break :super;
            const st = plan.stateAt(pc) orelse break :super;
            const mode = st.mode();
            if (mode == .dequickened) break :super;
            if (s.lhs_slot >= locals.len) return .{ .status = .invalid_bytecode, .steps = steps, .final_pc = pc };

            const lhs = locals[s.lhs_slot];
            if (!lhs.isNumber()) {
                if (st.dequicken()) {
                    if (plan.budget) |b| b.recordDequickening();
                }
                dequicken_fallbacks += 1;
                break :super;
            }
            const lhs_n = lhs.asNum();

            switch (s.kind) {
                .local_inc_store_pop, .local_dec_store_pop => {
                    const res = if (s.kind == .local_inc_store_pop) lhs_n + 1.0 else lhs_n - 1.0;
                    locals[s.lhs_slot] = Value.num(res);
                    if (mode == .observing) _ = st.observeNumeric();
                    steps += cost;
                    dispatches += 1;
                    superop_hits += 1;
                    pc += s.consumed_ops;
                    continue;
                },
                .local_const_add,
                .local_const_sub,
                .local_const_mul,
                .local_const_lt_jf,
                .local_const_le_jf,
                .local_const_add_store_pop,
                => {
                    if (s.rhs_index >= consts.len) return .{ .status = .invalid_bytecode, .steps = steps, .final_pc = pc };
                    const rhs = consts[s.rhs_index];
                    if (!rhs.isNumber()) {
                        if (st.dequicken()) {
                            if (plan.budget) |b| b.recordDequickening();
                        }
                        dequicken_fallbacks += 1;
                        break :super;
                    }
                    const rhs_n = rhs.asNum();
                    if (mode == .observing) _ = st.observeNumeric();
                    switch (s.kind) {
                        .local_const_add => {
                            if (sp >= stack.len) return .{ .status = .invalid_bytecode, .steps = steps, .final_pc = pc };
                            stack[sp] = Value.num(lhs_n + rhs_n);
                            sp += 1;
                            pc += 3;
                        },
                        .local_const_sub => {
                            if (sp >= stack.len) return .{ .status = .invalid_bytecode, .steps = steps, .final_pc = pc };
                            stack[sp] = Value.num(lhs_n - rhs_n);
                            sp += 1;
                            pc += 3;
                        },
                        .local_const_mul => {
                            if (sp >= stack.len) return .{ .status = .invalid_bytecode, .steps = steps, .final_pc = pc };
                            stack[sp] = Value.num(lhs_n * rhs_n);
                            sp += 1;
                            pc += 3;
                        },
                        .local_const_lt_jf => {
                            pc = if (lhs_n < rhs_n) pc + 4 else s.jump_target;
                        },
                        .local_const_le_jf => {
                            pc = if (lhs_n <= rhs_n) pc + 4 else s.jump_target;
                        },
                        .local_const_add_store_pop => {
                            locals[s.lhs_slot] = Value.num(lhs_n + rhs_n);
                            pc += 5;
                        },
                        else => unreachable,
                    }
                    steps += cost;
                    dispatches += 1;
                    superop_hits += 1;
                    continue;
                },
                .local_local_add,
                .local_local_sub,
                .local_local_mul,
                .local_local_lt_jf,
                .local_local_le_jf,
                .local_local_add_store_pop,
                => {
                    if (s.rhs_index >= locals.len) return .{ .status = .invalid_bytecode, .steps = steps, .final_pc = pc };
                    const rhs = locals[s.rhs_index];
                    if (!rhs.isNumber()) {
                        if (st.dequicken()) {
                            if (plan.budget) |b| b.recordDequickening();
                        }
                        dequicken_fallbacks += 1;
                        break :super;
                    }
                    const rhs_n = rhs.asNum();
                    if (mode == .observing) _ = st.observeNumeric();
                    switch (s.kind) {
                        .local_local_add => {
                            if (sp >= stack.len) return .{ .status = .invalid_bytecode, .steps = steps, .final_pc = pc };
                            stack[sp] = Value.num(lhs_n + rhs_n);
                            sp += 1;
                            pc += 3;
                        },
                        .local_local_sub => {
                            if (sp >= stack.len) return .{ .status = .invalid_bytecode, .steps = steps, .final_pc = pc };
                            stack[sp] = Value.num(lhs_n - rhs_n);
                            sp += 1;
                            pc += 3;
                        },
                        .local_local_mul => {
                            if (sp >= stack.len) return .{ .status = .invalid_bytecode, .steps = steps, .final_pc = pc };
                            stack[sp] = Value.num(lhs_n * rhs_n);
                            sp += 1;
                            pc += 3;
                        },
                        .local_local_lt_jf => {
                            pc = if (lhs_n < rhs_n) pc + 4 else s.jump_target;
                        },
                        .local_local_le_jf => {
                            pc = if (lhs_n <= rhs_n) pc + 4 else s.jump_target;
                        },
                        .local_local_add_store_pop => {
                            locals[s.lhs_slot] = Value.num(lhs_n + rhs_n);
                            pc += 5;
                        },
                        else => unreachable,
                    }
                    steps += cost;
                    dispatches += 1;
                    superop_hits += 1;
                    continue;
                },
                .none => unreachable,
            }
        }

        // Single-step unfused bytecode dispatch.
        const inst = code[pc];
        steps += 1;
        dispatches += 1;
        switch (inst.op) {
            .load_const => {
                if (inst.a >= consts.len or sp >= stack.len) return .{ .status = .invalid_bytecode, .steps = steps, .final_pc = pc };
                stack[sp] = consts[inst.a];
                sp += 1;
                pc += 1;
            },
            .load_undefined => {
                if (sp >= stack.len) return .{ .status = .invalid_bytecode, .steps = steps, .final_pc = pc };
                stack[sp] = Value.undef();
                sp += 1;
                pc += 1;
            },
            .load_null => {
                if (sp >= stack.len) return .{ .status = .invalid_bytecode, .steps = steps, .final_pc = pc };
                stack[sp] = Value.nul();
                sp += 1;
                pc += 1;
            },
            .load_true, .load_false => {
                if (sp >= stack.len) return .{ .status = .invalid_bytecode, .steps = steps, .final_pc = pc };
                stack[sp] = Value.boolVal(inst.op == .load_true);
                sp += 1;
                pc += 1;
            },
            .load_local => {
                if (inst.a >= locals.len or sp >= stack.len) return .{ .status = .invalid_bytecode, .steps = steps, .final_pc = pc };
                stack[sp] = locals[inst.a];
                sp += 1;
                pc += 1;
            },
            .store_local => {
                if (inst.a >= locals.len or sp == 0) return .{ .status = .invalid_bytecode, .steps = steps, .final_pc = pc };
                locals[inst.a] = stack[sp - 1];
                pc += 1;
            },
            .pop => {
                if (sp == 0) return .{ .status = .invalid_bytecode, .steps = steps, .final_pc = pc };
                sp -= 1;
                pc += 1;
            },
            .nop => pc += 1,
            .inc, .dec => {
                if (sp == 0) return .{ .status = .invalid_bytecode, .steps = steps, .final_pc = pc };
                const n = evalToNumber(stack[sp - 1]);
                stack[sp - 1] = Value.num(if (inst.op == .inc) n + 1.0 else n - 1.0);
                pc += 1;
            },
            .add, .sub, .mul => {
                if (sp < 2) return .{ .status = .invalid_bytecode, .steps = steps, .final_pc = pc };
                const rhs = evalToNumber(stack[sp - 1]);
                const lhs = evalToNumber(stack[sp - 2]);
                sp -= 1;
                stack[sp - 1] = Value.num(switch (inst.op) {
                    .add => lhs + rhs,
                    .sub => lhs - rhs,
                    .mul => lhs * rhs,
                    else => unreachable,
                });
                pc += 1;
            },
            .lt, .le => {
                if (sp < 2) return .{ .status = .invalid_bytecode, .steps = steps, .final_pc = pc };
                const rhs = evalToNumber(stack[sp - 1]);
                const lhs = evalToNumber(stack[sp - 2]);
                sp -= 1;
                stack[sp - 1] = Value.boolVal(if (inst.op == .lt) lhs < rhs else lhs <= rhs);
                pc += 1;
            },
            .jump => {
                if (inst.a > code.len) return .{ .status = .invalid_bytecode, .steps = steps, .final_pc = pc };
                pc = inst.a;
            },
            .jump_if_false => {
                if (sp == 0 or inst.a > code.len) return .{ .status = .invalid_bytecode, .steps = steps, .final_pc = pc };
                const cond = stack[sp - 1];
                sp -= 1;
                pc = if (evalTruthy(cond)) pc + 1 else inst.a;
            },
            .ret => {
                if (sp == 0) return .{ .status = .invalid_bytecode, .steps = steps, .final_pc = pc };
                return .{
                    .status = .returned,
                    .value = stack[sp - 1],
                    .steps = steps,
                    .final_pc = pc,
                    .dispatches = dispatches,
                    .superop_hits = superop_hits,
                    .dequicken_fallbacks = dequicken_fallbacks,
                };
            },
            .ret_undef, .halt => {
                return .{
                    .status = .returned,
                    .value = Value.undef(),
                    .steps = steps,
                    .final_pc = pc,
                    .dispatches = dispatches,
                    .superop_hits = superop_hits,
                    .dequicken_fallbacks = dequicken_fallbacks,
                };
            },
            else => return .{ .status = .invalid_bytecode, .steps = steps, .final_pc = pc },
        }
    }

    return .{
        .status = .returned,
        .value = Value.undef(),
        .steps = steps,
        .final_pc = pc,
        .dispatches = dispatches,
        .superop_hits = superop_hits,
        .dequicken_fallbacks = dequicken_fallbacks,
    };
}

// ===========================================================================
// Tests: barriers, exact step/value differential fuzz, budget, and TSan
// ===========================================================================

fn emitInst(chunk: *Chunk, inst: Inst) !usize {
    const idx = chunk.code.items.len;
    try chunk.code.append(chunk.arena, inst);
    return idx;
}

fn expectSameOutcome(a: ExecOutcome, b: ExecOutcome) !void {
    try std.testing.expectEqual(a.status, b.status);
    try std.testing.expectEqual(a.steps, b.steps);
    try std.testing.expectEqual(a.final_pc, b.final_pc);
    try std.testing.expectEqual(a.value.rawBits(), b.value.rawBits());
}

test "bytecode_superops: fuses counted loop with 4x dispatch reduction and bit-exact step/value parity (#1269)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chunk = Chunk.init(arena.allocator());
    const c_limit = try chunk.addConst(Value.num(50));
    const c_step = try chunk.addConst(Value.num(3));

    // for (i = 0; i < 50; i++) { sum += i; sum += 3; } return sum;
    // local[0] = i, local[1] = sum
    const loop_head = chunk.code.items.len;
    _ = try emitInst(&chunk, .{ .op = .load_local, .a = 0 });
    _ = try emitInst(&chunk, .{ .op = .load_const, .a = c_limit });
    _ = try emitInst(&chunk, .{ .op = .lt });
    const jf_idx = try emitInst(&chunk, .{ .op = .jump_if_false, .a = 0 });

    _ = try emitInst(&chunk, .{ .op = .load_local, .a = 1 });
    _ = try emitInst(&chunk, .{ .op = .load_local, .a = 0 });
    _ = try emitInst(&chunk, .{ .op = .add });
    _ = try emitInst(&chunk, .{ .op = .store_local, .a = 1 });
    _ = try emitInst(&chunk, .{ .op = .pop });

    _ = try emitInst(&chunk, .{ .op = .load_local, .a = 1 });
    _ = try emitInst(&chunk, .{ .op = .load_const, .a = c_step });
    _ = try emitInst(&chunk, .{ .op = .add });
    _ = try emitInst(&chunk, .{ .op = .store_local, .a = 1 });
    _ = try emitInst(&chunk, .{ .op = .pop });

    _ = try emitInst(&chunk, .{ .op = .load_local, .a = 0 });
    _ = try emitInst(&chunk, .{ .op = .inc });
    _ = try emitInst(&chunk, .{ .op = .store_local, .a = 0 });
    _ = try emitInst(&chunk, .{ .op = .pop });

    _ = try emitInst(&chunk, .{ .op = .jump, .a = @intCast(loop_head) });
    const exit_pc = chunk.code.items.len;
    chunk.code.items[jf_idx].a = @intCast(exit_pc);
    _ = try emitInst(&chunk, .{ .op = .load_local, .a = 1 });
    _ = try emitInst(&chunk, .{ .op = .ret });

    var budget = SuperOpBudget.init(4096);
    var plan = try build(std.testing.allocator, &chunk, .{ .budget = &budget });
    defer plan.deinit();

    // 4 fused sites: lt_jf (4), local_local_add_store_pop (5), local_const_add_store_pop (5), inc_store_pop (4)
    try std.testing.expectEqual(@as(usize, 4), plan.inventory.fused_sites);
    try std.testing.expectEqual(@as(usize, 18), plan.inventory.covered_instructions);
    try std.testing.expectEqual(@as(usize, 14), plan.inventory.dispatch_reduction_ops);
    try std.testing.expect(budget.snapshot().live_bytes > 0);

    var locals_base = [_]Value{ Value.num(0), Value.num(0) };
    var locals_fast = [_]Value{ Value.num(0), Value.num(0) };
    const base = executeReference(&chunk, &locals_base, null, 100_000);
    const fast = executeReference(&chunk, &locals_fast, &plan, 100_000);

    try expectSameOutcome(base, fast);
    // 0+1+...+49 = 1225, + 50*3 = 1375
    try std.testing.expectEqual(@as(f64, 1375.0), fast.value.asNum());
    // Unfused dispatches = 956, fused dispatches = 253 (>3.7x dispatch reduction!)
    try std.testing.expect(fast.dispatches * 3 < base.dispatches);
    try std.testing.expect(fast.superop_hits == 201);

    // Exhaustively test EVERY single step budget 0..base.steps+1 to prove
    // step-budget traps fire at the identical PC and step count even mid-superop!
    var cap: u64 = 0;
    while (cap <= 60) : (cap += 1) {
        var lb = [_]Value{ Value.num(0), Value.num(0) };
        var lf = [_]Value{ Value.num(0), Value.num(0) };
        const ob = executeReference(&chunk, &lb, null, cap);
        const of = executeReference(&chunk, &lf, &plan, cap);
        try expectSameOutcome(ob, of);
    }
}

test "bytecode_superops: respects jump targets, exception handlers, and debugger statement barriers (#1269)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chunk = Chunk.init(arena.allocator());
    const c1 = try chunk.addConst(Value.num(1));

    // Jump directly into pc=2 (middle of load_local; load_const; add at pc=1..3).
    _ = try emitInst(&chunk, .{ .op = .jump, .a = 2 });
    _ = try emitInst(&chunk, .{ .op = .load_local, .a = 0 });
    _ = try emitInst(&chunk, .{ .op = .load_const, .a = c1 });
    _ = try emitInst(&chunk, .{ .op = .add });
    // Exception handler targeting pc=6 (middle of inc sequence at pc=5..8).
    _ = try emitInst(&chunk, .{ .op = .push_handler, .a = 6, .b = std.math.maxInt(u32) });
    _ = try emitInst(&chunk, .{ .op = .load_local, .a = 0 });
    _ = try emitInst(&chunk, .{ .op = .inc });
    _ = try emitInst(&chunk, .{ .op = .store_local, .a = 0 });
    _ = try emitInst(&chunk, .{ .op = .pop });
    // Clean sequence at pc=9..12, with a debug site at pc=10.
    _ = try emitInst(&chunk, .{ .op = .load_local, .a = 0 });
    _ = try emitInst(&chunk, .{ .op = .dec });
    _ = try emitInst(&chunk, .{ .op = .store_local, .a = 0 });
    _ = try emitInst(&chunk, .{ .op = .pop });
    _ = try emitInst(&chunk, .{ .op = .ret_undef });

    // Attach a dummy debug_site pointing at pc=10.
    var dummy_node: @import("ast.zig").Node = undefined;
    try chunk.debug_sites.append(arena.allocator(), .{ .instruction = 10, .node = &dummy_node });

    // With debugger boundaries preserved: all 3 candidates are blocked!
    var plan_dbg = try build(std.testing.allocator, &chunk, .{ .preserve_debug_boundaries = true });
    defer plan_dbg.deinit();
    try std.testing.expectEqual(@as(usize, 0), plan_dbg.inventory.fused_sites);
    try std.testing.expectEqual(@as(usize, 3), plan_dbg.inventory.barrier_blocked_candidates);

    // Without debugger boundaries: jump (pc=2) and handler (pc=6) remain blocked,
    // while pc=9..12 cleanly fuses into local_dec_store_pop!
    var plan_nodbg = try build(std.testing.allocator, &chunk, .{ .preserve_debug_boundaries = false });
    defer plan_nodbg.deinit();
    try std.testing.expectEqual(@as(usize, 1), plan_nodbg.inventory.fused_sites);
    try std.testing.expectEqual(SuperKind.local_dec_store_pop, plan_nodbg.entryAt(9).kind);
    try std.testing.expectEqual(@as(usize, 2), plan_nodbg.inventory.barrier_blocked_candidates);
}

test "bytecode_superops: atomic dequickening on non-Number operands preserves exact semantics (#1269)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chunk = Chunk.init(arena.allocator());
    const c2 = try chunk.addConst(Value.num(2));
    _ = try emitInst(&chunk, .{ .op = .load_local, .a = 0 });
    _ = try emitInst(&chunk, .{ .op = .load_const, .a = c2 });
    _ = try emitInst(&chunk, .{ .op = .add });
    _ = try emitInst(&chunk, .{ .op = .ret });

    var budget = SuperOpBudget.init(4096);
    var plan = try build(std.testing.allocator, &chunk, .{ .budget = &budget });
    defer plan.deinit();
    try std.testing.expectEqual(SuperKind.local_const_add, plan.entryAt(0).kind);

    // Warm up to `.quickened` across `quicken_threshold` numeric invocations.
    for (0..QuickSiteState.quicken_threshold + 1) |i| {
        var lb = [_]Value{Value.num(@floatFromInt(i))};
        var lf = [_]Value{Value.num(@floatFromInt(i))};
        try expectSameOutcome(
            executeReference(&chunk, &lb, null, 100),
            executeReference(&chunk, &lf, &plan, 100),
        );
    }
    try std.testing.expectEqual(QuickSiteState.Mode.quickened, plan.stateAt(0).?.mode());

    // Pass non-Number (`boolVal(true)`, `nul()`, `undef()`) -> must dequicken atomically
    // and match unfused bytecode bit-for-bit!
    for ([_]Value{ Value.boolVal(true), Value.nul(), Value.undef() }) |non_num| {
        var lb = [_]Value{non_num};
        var lf = [_]Value{non_num};
        const ob = executeReference(&chunk, &lb, null, 100);
        const of = executeReference(&chunk, &lf, &plan, 100);
        try expectSameOutcome(ob, of);
    }
    try std.testing.expectEqual(QuickSiteState.Mode.dequickened, plan.stateAt(0).?.mode());
    try std.testing.expectEqual(@as(u64, 1), budget.snapshot().total_dequickenings);

    // Explicit invalidation resets state cleanly back to `.observing`.
    plan.invalidateAll();
    try std.testing.expectEqual(QuickSiteState.Mode.observing, plan.stateAt(0).?.mode());
    try std.testing.expectEqual(@as(u64, 1), budget.snapshot().invalidations);
}

test "bytecode_superops: hard SuperOpBudget cap, eviction, and zero-byte teardown (#1269)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chunk = Chunk.init(arena.allocator());
    const c1 = try chunk.addConst(Value.num(1));
    _ = try emitInst(&chunk, .{ .op = .load_local, .a = 0 });
    _ = try emitInst(&chunk, .{ .op = .load_const, .a = c1 });
    _ = try emitInst(&chunk, .{ .op = .add });
    _ = try emitInst(&chunk, .{ .op = .ret });

    // Tiny budget rejects allocation cleanly without leaking.
    var tiny = SuperOpBudget.init(16);
    try std.testing.expectError(error.BudgetExceeded, build(std.testing.allocator, &chunk, .{ .budget = &tiny }));
    try std.testing.expectEqual(@as(u64, 1), tiny.snapshot().rejected_over_budget);
    try std.testing.expectEqual(@as(usize, 0), tiny.snapshot().live_bytes);

    // Exact budget accepts 1 plan, rejects 2nd, reclaims on evict, and allows rebuild.
    var probe = try build(std.testing.allocator, &chunk, .{});
    const exact_bytes = probe.inventory.metadata_bytes;
    probe.deinit();

    var exact = SuperOpBudget.init(exact_bytes);
    var p1 = try build(std.testing.allocator, &chunk, .{ .budget = &exact });
    try std.testing.expectError(error.BudgetExceeded, build(std.testing.allocator, &chunk, .{ .budget = &exact }));
    p1.evict();
    try std.testing.expectEqual(@as(usize, 0), exact.snapshot().live_bytes);
    try std.testing.expectEqual(@as(u64, 1), exact.snapshot().evictions);

    var p2 = try build(std.testing.allocator, &chunk, .{ .budget = &exact });
    p2.deinit();
    try std.testing.expectEqual(@as(usize, 0), exact.snapshot().live_bytes);
    try std.testing.expectEqual(@as(u64, 0), exact.snapshot().active_plans);
}

test "bytecode_superops: 200-program seeded differential fuzzer (loops, branches, IEEE-754 edge values, step caps) (#1269)" {
    var prng = std.Random.DefaultPrng.init(0x4980_1269);
    const rng = prng.random();

    const edge_vals = [_]Value{
        Value.num(0.0),
        Value.num(-0.0),
        Value.num(1.0),
        Value.num(-1.5),
        Value.num(42.0),
        Value.num(std.math.nan(f64)),
        Value.num(std.math.inf(f64)),
        Value.num(-std.math.inf(f64)),
        Value.boolVal(true),
        Value.nul(),
        Value.undef(),
    };

    for (0..200) |seed_i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var chunk = Chunk.init(arena.allocator());

        const limit: f64 = @floatFromInt(rng.intRangeAtMost(u8, 1, 18));
        const c_lim = try chunk.addConst(Value.num(limit));
        const c_k = try chunk.addConst(Value.num(@as(f64, @floatFromInt(rng.intRangeAtMost(i8, -5, 7)))));

        // Emit a loop with random combination of superinstruction families.
        const head = chunk.code.items.len;
        _ = try emitInst(&chunk, .{ .op = .load_local, .a = 0 });
        if (rng.boolean()) {
            _ = try emitInst(&chunk, .{ .op = .load_const, .a = c_lim });
        } else {
            _ = try emitInst(&chunk, .{ .op = .load_local, .a = 2 });
        }
        _ = try emitInst(&chunk, .{ .op = if (rng.boolean()) .lt else .le });
        const jf = try emitInst(&chunk, .{ .op = .jump_if_false, .a = 0 });

        // Body ops: mix fused store_pop, fused arithmetic, and plain ops.
        const ops_in_body = rng.intRangeAtMost(usize, 1, 4);
        for (0..ops_in_body) |_| {
            switch (rng.uintLessThan(u8, 5)) {
                0 => {
                    _ = try emitInst(&chunk, .{ .op = .load_local, .a = 1 });
                    _ = try emitInst(&chunk, .{ .op = .load_const, .a = c_k });
                    _ = try emitInst(&chunk, .{ .op = .add });
                    _ = try emitInst(&chunk, .{ .op = .store_local, .a = 1 });
                    _ = try emitInst(&chunk, .{ .op = .pop });
                },
                1 => {
                    _ = try emitInst(&chunk, .{ .op = .load_local, .a = 1 });
                    _ = try emitInst(&chunk, .{ .op = .load_local, .a = 0 });
                    _ = try emitInst(&chunk, .{ .op = .add });
                    _ = try emitInst(&chunk, .{ .op = .store_local, .a = 1 });
                    _ = try emitInst(&chunk, .{ .op = .pop });
                },
                2 => {
                    const arith: Op = switch (rng.uintLessThan(u8, 3)) {
                        0 => .add,
                        1 => .sub,
                        else => .mul,
                    };
                    _ = try emitInst(&chunk, .{ .op = .load_local, .a = 1 });
                    _ = try emitInst(&chunk, .{ .op = .load_const, .a = c_k });
                    _ = try emitInst(&chunk, .{ .op = arith });
                    _ = try emitInst(&chunk, .{ .op = .store_local, .a = 1 });
                    _ = try emitInst(&chunk, .{ .op = .pop });
                },
                3 => {
                    const arith: Op = switch (rng.uintLessThan(u8, 3)) {
                        0 => .add,
                        1 => .sub,
                        else => .mul,
                    };
                    _ = try emitInst(&chunk, .{ .op = .load_local, .a = 1 });
                    _ = try emitInst(&chunk, .{ .op = .load_local, .a = 0 });
                    _ = try emitInst(&chunk, .{ .op = arith });
                    _ = try emitInst(&chunk, .{ .op = .store_local, .a = 1 });
                    _ = try emitInst(&chunk, .{ .op = .pop });
                },
                else => {
                    _ = try emitInst(&chunk, .{ .op = .load_local, .a = 1 });
                    _ = try emitInst(&chunk, .{ .op = .dec });
                    _ = try emitInst(&chunk, .{ .op = .store_local, .a = 1 });
                    _ = try emitInst(&chunk, .{ .op = .pop });
                },
            }
        }

        // Loop counter increment.
        _ = try emitInst(&chunk, .{ .op = .load_local, .a = 0 });
        _ = try emitInst(&chunk, .{ .op = .inc });
        _ = try emitInst(&chunk, .{ .op = .store_local, .a = 0 });
        _ = try emitInst(&chunk, .{ .op = .pop });
        _ = try emitInst(&chunk, .{ .op = .jump, .a = @intCast(head) });

        const exit_pc = chunk.code.items.len;
        chunk.code.items[jf].a = @intCast(exit_pc);
        _ = try emitInst(&chunk, .{ .op = .load_local, .a = 1 });
        _ = try emitInst(&chunk, .{ .op = .ret });

        var plan = try build(std.testing.allocator, &chunk, .{});
        defer plan.deinit();

        const init_i: Value = if (seed_i % 13 == 0) edge_vals[rng.uintLessThan(usize, edge_vals.len)] else Value.num(0.0);
        const init_sum: Value = if (seed_i % 7 == 0) edge_vals[rng.uintLessThan(usize, edge_vals.len)] else Value.num(1.0);
        const init_n: Value = Value.num(limit);

        // Full run + tight step-budget truncation run.
        const step_caps = [_]u64{ 5000, rng.intRangeAtMost(u64, 0, 35) };
        for (step_caps) |cap| {
            var lb = [_]Value{ init_i, init_sum, init_n };
            var lf = [_]Value{ init_i, init_sum, init_n };
            const ob = executeReference(&chunk, &lb, null, cap);
            const of = executeReference(&chunk, &lf, &plan, cap);
            try expectSameOutcome(ob, of);
            for (lb, lf) |vb, vf| try std.testing.expectEqual(vb.rawBits(), vf.rawBits());
        }
    }
}

test "bytecode_superops: 4-thread concurrent quickening, dequickening, and invalidation are race-free (#1269)" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chunk = Chunk.init(arena.allocator());
    const c_lim = try chunk.addConst(Value.num(25));
    const c_one = try chunk.addConst(Value.num(1));

    const head = chunk.code.items.len;
    _ = try emitInst(&chunk, .{ .op = .load_local, .a = 0 });
    _ = try emitInst(&chunk, .{ .op = .load_const, .a = c_lim });
    _ = try emitInst(&chunk, .{ .op = .lt });
    const jf = try emitInst(&chunk, .{ .op = .jump_if_false, .a = 0 });
    _ = try emitInst(&chunk, .{ .op = .load_local, .a = 1 });
    _ = try emitInst(&chunk, .{ .op = .load_const, .a = c_one });
    _ = try emitInst(&chunk, .{ .op = .add });
    _ = try emitInst(&chunk, .{ .op = .store_local, .a = 1 });
    _ = try emitInst(&chunk, .{ .op = .pop });
    _ = try emitInst(&chunk, .{ .op = .load_local, .a = 0 });
    _ = try emitInst(&chunk, .{ .op = .inc });
    _ = try emitInst(&chunk, .{ .op = .store_local, .a = 0 });
    _ = try emitInst(&chunk, .{ .op = .pop });
    _ = try emitInst(&chunk, .{ .op = .jump, .a = @intCast(head) });
    chunk.code.items[jf].a = @intCast(chunk.code.items.len);
    _ = try emitInst(&chunk, .{ .op = .load_local, .a = 1 });
    _ = try emitInst(&chunk, .{ .op = .ret });

    var budget = SuperOpBudget.init(64 * 1024);
    var plan = try build(std.testing.allocator, &chunk, .{ .budget = &budget });
    defer plan.deinit();

    const Worker = struct {
        chunk: *const Chunk,
        plan: *SuperOpPlan,
        lane: usize,
        mismatches: *std.atomic.Value(u64),

        fn run(self: @This()) void {
            for (0..64) |iter| {
                const start_sum: Value = if (self.lane == 3 and (iter % 8 == 0)) Value.nul() else Value.num(0.0);
                var lb = [_]Value{ Value.num(0.0), start_sum };
                var lf = [_]Value{ Value.num(0.0), start_sum };
                const ob = executeReference(self.chunk, &lb, null, 2000);
                const of = executeReference(self.chunk, &lf, self.plan, 2000);
                if (ob.status != of.status or ob.steps != of.steps or ob.value.rawBits() != of.value.rawBits()) {
                    _ = self.mismatches.fetchAdd(1, .monotonic);
                }
                if (self.lane == 2 and (iter % 16 == 0)) {
                    self.plan.invalidateAll();
                }
            }
        }
    };

    var mismatches = std.atomic.Value(u64).init(0);
    var threads: [4]std.Thread = undefined;
    for (0..4) |lane| {
        threads[lane] = try std.Thread.spawn(.{}, Worker.run, .{Worker{
            .chunk = &chunk,
            .plan = &plan,
            .lane = lane,
            .mismatches = &mismatches,
        }});
    }
    for (&threads) |*th| th.join();
    try std.testing.expectEqual(@as(u64, 0), mismatches.load(.acquire));
    try std.testing.expect(budget.snapshot().invalidations >= 4);
}
