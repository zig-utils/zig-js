//! Backend-neutral block layout, branch probability, register-pressure,
//! code-size cost model, and unified pass-level attribution report over
//! verified `optimizer.Plan` SSA graphs (#469 / #461 / #468 / #470 / #481 / #1243).
//!
//! Connects `optimizer.Plan` with all five verified optimizer analyses
//! (`representation`, `escape_analysis`, `scalar_replacement`, `bounds_check`,
//! and `licm`) to provide:
//! 1. Static/loop-nest branch probability and block execution frequency estimates
//!    (loop backedges weighted hot, throw/exceptional blocks weighted cold).
//! 2. Trace-based hot/cold basic-block layout ordering (entry block 0 fixed at
//!    position 0; hot loop/fallthrough traces placed contiguously; cold throw
//!    and catch/finally blocks sunk to the tail).
//! 3. Exact backward-dataflow SSA liveness partitioned by `representation.RegisterClass`
//!    (`.gpr` vs `.fpr`) and GC-root requirement, computing peak live GPRs,
//!    peak live FPRs, peak live GC roots, and target-aware estimated spill counts.
//! 4. Code-size & compile-budget gating (`CostBudget`) plus a structured
//!    `PassAttributionReport` summarizing every optimization pass's exact counts.
//! 5. Independent `CostLayoutPlan.verify(plan)` proving layout permutation,
//!    probability normalization, finite frequencies, and bounded liveness.

const std = @import("std");
const optimizer = @import("optimizer.zig");
const representation = @import("representation.zig");
const escape_analysis = @import("escape_analysis.zig");
const scalar_replacement = @import("scalar_replacement.zig");
const bounds_check = @import("bounds_check.zig");
const licm = @import("licm.zig");
const bc = @import("../bytecode.zig");
const RuntimeValue = @import("../value.zig").Value;

pub const TargetRegisterBudget = struct {
    name: []const u8,
    allocatable_gprs: u16,
    allocatable_fprs: u16,
    avg_bytes_per_pure_op: u16,
    avg_bytes_per_effect_op: u16,
    avg_bytes_per_branch: u16,
    avg_bytes_per_spill: u16,

    pub const aarch64: TargetRegisterBudget = .{
        .name = "aarch64",
        .allocatable_gprs = 18,
        .allocatable_fprs = 24,
        .avg_bytes_per_pure_op = 8,
        .avg_bytes_per_effect_op = 32,
        .avg_bytes_per_branch = 8,
        .avg_bytes_per_spill = 8,
    };

    pub const x86_64: TargetRegisterBudget = .{
        .name = "x86_64",
        .allocatable_gprs = 11,
        .allocatable_fprs = 14,
        .avg_bytes_per_pure_op = 7,
        .avg_bytes_per_effect_op = 28,
        .avg_bytes_per_branch = 6,
        .avg_bytes_per_spill = 8,
    };
};

pub const CostBudget = struct {
    max_estimated_code_bytes: u32 = 256 * 1024,
    max_blocks: u32 = 4096,
    max_estimated_spills: u32 = 256,
};

pub const BudgetDecision = enum(u8) {
    admitted = 0,
    rejected_block_limit = 1,
    rejected_code_size = 2,
    rejected_spill_pressure = 3,
};

pub const BranchProbability = struct {
    block: u32,
    true_block: u32,
    false_block: u32,
    /// Probability in `[0.0, 1.0]` of taking `true_block`; `false_prob = 1.0 - true_prob`.
    true_prob: f64,
    false_prob: f64,
};

pub const BlockMetrics = struct {
    block: u32,
    loop_depth: u16,
    is_cold: bool,
    frequency: f64,
    live_in_gprs: u32,
    live_in_fprs: u32,
    live_in_gc_roots: u32,
    peak_gprs: u32,
    peak_fprs: u32,
    peak_gc_roots: u32,
    estimated_code_bytes: u32,
};

pub const PassAttributionReport = struct {
    // Core optimizer.Plan stats (#469)
    constants_folded: u32 = 0,
    identities_simplified: u32 = 0,
    range_comparisons_folded: u32 = 0,
    gvn_eliminated: u32 = 0,
    phi_aliases_resolved: u32 = 0,
    // Representation selection stats (#470)
    unboxed_values: u32 = 0,
    gc_roots_elided: u32 = 0,
    // Escape & scalar replacement stats (#468)
    allocations_eliminated: u32 = 0,
    loads_forwarded: u32 = 0,
    deopt_snapshots_planned: u32 = 0,
    // Bounds-check elimination stats (#472)
    bounds_checks_eliminated: u32 = 0,
    unit_stride_vectorizable: u32 = 0,
    // LICM & strength-reduction stats (#469)
    licm_ops_hoisted: u32 = 0,
    licm_guards_hoisted: u32 = 0,
    affine_strength_reductions: u32 = 0,
    // Layout & code-size cost model (#469 / #461)
    baseline_code_bytes: u32 = 0,
    estimated_code_bytes: u32 = 0,
    naive_fallthrough_edges: u32 = 0,
    layout_fallthrough_edges: u32 = 0,
    peak_live_gprs: u32 = 0,
    peak_live_fprs: u32 = 0,
    peak_live_gc_roots: u32 = 0,
    estimated_gpr_spills: u32 = 0,
    estimated_fpr_spills: u32 = 0,
    decision: BudgetDecision = .admitted,

    pub fn totalEstimatedSpills(self: PassAttributionReport) u32 {
        return self.estimated_gpr_spills + self.estimated_fpr_spills;
    }

    pub fn totalEliminatedOps(self: PassAttributionReport) u32 {
        return self.constants_folded +
            self.identities_simplified +
            self.range_comparisons_folded +
            self.gvn_eliminated +
            self.allocations_eliminated +
            self.loads_forwarded +
            self.bounds_checks_eliminated +
            self.licm_ops_hoisted +
            self.licm_guards_hoisted +
            self.affine_strength_reductions;
    }
};

pub const VerifyError = error{
    LengthMismatch,
    InvalidLayoutOrder,
    EntryBlockNotFirst,
    InvalidBranchProbability,
    InvalidBlockFrequency,
    InvalidPressureBound,
};

pub const CostLayoutPlan = struct {
    allocator: std.mem.Allocator,
    /// Ordered sequence of block IDs for code emission (exact permutation of `[0..blocks.len)`).
    layout_order: []u32,
    /// Inverse map: `layout_pos[block_id]` = index in `layout_order`.
    layout_pos: []u32,
    branch_probabilities: []BranchProbability,
    block_metrics: []BlockMetrics,
    report: PassAttributionReport,

    pub fn deinit(self: *CostLayoutPlan) void {
        self.allocator.free(self.layout_order);
        self.allocator.free(self.layout_pos);
        self.allocator.free(self.branch_probabilities);
        self.allocator.free(self.block_metrics);
        self.* = undefined;
    }

    pub fn positionOf(self: *const CostLayoutPlan, block_id: u32) u32 {
        return self.layout_pos[block_id];
    }

    /// Independently verify all structural, probability, frequency, layout, and
    /// register-pressure invariants against `plan`.
    pub fn verify(self: *const CostLayoutPlan, plan: *const optimizer.Plan) (VerifyError || std.mem.Allocator.Error)!void {
        const n_blocks = plan.blocks.len;
        const n_nodes = plan.graph.nodes.len;

        if (self.layout_order.len != n_blocks or self.layout_pos.len != n_blocks or self.block_metrics.len != n_blocks)
            return error.LengthMismatch;
        if (self.branch_probabilities.len != plan.graph.branches.len)
            return error.LengthMismatch;

        if (n_blocks == 0) return;

        // 1. Entry block 0 must be emitted first, and `layout_order` must be a
        //    strict bijection of `[0 .. n_blocks)` matching `layout_pos`.
        if (self.layout_order[0] != 0) return error.EntryBlockNotFirst;
        const seen = try self.allocator.alloc(bool, n_blocks);
        defer self.allocator.free(seen);
        @memset(seen, false);
        for (self.layout_order, 0..) |b, pos| {
            if (b >= n_blocks or seen[b]) return error.InvalidLayoutOrder;
            seen[b] = true;
            if (self.layout_pos[b] != pos) return error.InvalidLayoutOrder;
        }

        // 2. Branch probabilities must match `plan.graph.branches`, lie in [0, 1], and sum to 1.0.
        for (self.branch_probabilities, plan.graph.branches) |bp, br| {
            if (bp.block != br.block or bp.true_block != br.true_block or bp.false_block != br.false_block)
                return error.InvalidBranchProbability;
            if (!std.math.isFinite(bp.true_prob) or !std.math.isFinite(bp.false_prob))
                return error.InvalidBranchProbability;
            if (bp.true_prob < 0.0 or bp.true_prob > 1.0 or bp.false_prob < 0.0 or bp.false_prob > 1.0)
                return error.InvalidBranchProbability;
            if (@abs((bp.true_prob + bp.false_prob) - 1.0) > 1e-6)
                return error.InvalidBranchProbability;
        }

        // 3. Block metrics must have finite positive frequencies and bounded liveness.
        for (self.block_metrics, 0..) |bm, idx| {
            if (bm.block != idx) return error.LengthMismatch;
            if (!std.math.isFinite(bm.frequency) or bm.frequency <= 0.0)
                return error.InvalidBlockFrequency;
            if (bm.peak_gprs > n_nodes or bm.peak_fprs > n_nodes or bm.peak_gc_roots > n_nodes)
                return error.InvalidPressureBound;
            if (bm.live_in_gprs > bm.peak_gprs or bm.live_in_fprs > bm.peak_fprs or bm.live_in_gc_roots > bm.peak_gc_roots)
                return error.InvalidPressureBound;
        }
    }
};

fn isImmediateLeaf(kind: optimizer.ValueKind) bool {
    return switch (kind) {
        .constant, .undefined, .null, .true, .false => true,
        else => false,
    };
}

fn isLeaf(kind: optimizer.ValueKind) bool {
    return switch (kind) {
        .argument, .frame_slot, .constant, .undefined, .null, .true, .false => true,
        else => false,
    };
}

fn isColdBlock(plan: *const optimizer.Plan, block_id: u32, is_exceptional_target: []const bool) bool {
    if (is_exceptional_target[block_id]) return true;
    const blk = plan.blocks[block_id];
    if (blk.end > blk.start and blk.end <= plan.instructions.len) {
        if (plan.instructions[blk.end - 1].op == .throw_op) return true;
    }
    return false;
}

fn blockEndsInReturn(plan: *const optimizer.Plan, block_id: u32) bool {
    for (plan.graph.returns) |ret| {
        if (ret.block == block_id) return true;
    }
    return false;
}

fn countFallthroughEdges(
    plan: *const optimizer.Plan,
    layout_order: []const u32,
) u32 {
    if (layout_order.len <= 1) return 0;
    var count: u32 = 0;
    for (0..layout_order.len - 1) |pos| {
        const cur = layout_order[pos];
        const next = layout_order[pos + 1];
        const blk = plan.blocks[cur];
        for (blk.successors[0..blk.successor_count]) |succ| {
            if (succ == next) {
                count += 1;
                break;
            }
        }
    }
    return count;
}

/// Analyze `plan` + `chunk` under `target` register budget and `budget` caps,
/// producing verified branch probabilities, hot/cold trace layout, exact
/// GPR/FPR/GC-root register pressure, and unified `PassAttributionReport`.
pub fn analyze(
    plan: *const optimizer.Plan,
    chunk: *const bc.Chunk,
    target: TargetRegisterBudget,
    budget: CostBudget,
    allocator: std.mem.Allocator,
) std.mem.Allocator.Error!CostLayoutPlan {
    const graph = &plan.graph;
    const nodes = graph.nodes;
    const n_blocks = plan.blocks.len;
    const n_nodes = nodes.len;
    const none = optimizer.Block.none;

    if (n_blocks == 0) {
        return .{
            .allocator = allocator,
            .layout_order = try allocator.alloc(u32, 0),
            .layout_pos = try allocator.alloc(u32, 0),
            .branch_probabilities = try allocator.alloc(BranchProbability, 0),
            .block_metrics = try allocator.alloc(BlockMetrics, 0),
            .report = .{},
        };
    }

    // 1. Run all five verified analyses to populate exact pass attribution and
    //    exact GPR/FPR/GC-root classification.
    var rep = try representation.analyze(plan, allocator);
    defer rep.deinit();

    var esc = try escape_analysis.analyze(plan, allocator);
    defer esc.deinit();

    var sra = try scalar_replacement.analyze(plan, &esc, chunk, allocator);
    defer sra.deinit();

    var bce = try bounds_check.analyze(plan, chunk, allocator);
    defer bce.deinit();

    var licm_plan = try licm.analyze(plan, chunk, allocator);
    defer licm_plan.deinit();

    // 2. Build CFG + exact dominance + natural loop nesting depth per block.
    const root: u32 = @intCast(n_blocks);
    const vcount = n_blocks + 1;
    const Arc = struct { from: u32, to: u32 };
    var arcs: std.ArrayListUnmanaged(Arc) = .empty;
    defer arcs.deinit(allocator);

    const is_exc_target = try allocator.alloc(bool, n_blocks);
    defer allocator.free(is_exc_target);
    @memset(is_exc_target, false);

    for (graph.edges) |e| {
        const from = if (e.from == none) root else e.from;
        if (e.to < n_blocks and from < vcount) try arcs.append(allocator, .{ .from = from, .to = e.to });
    }
    for (graph.exceptional_targets) |t| {
        if (t.block < n_blocks and t.target < n_blocks) {
            is_exc_target[t.target] = true;
            try arcs.append(allocator, .{ .from = t.block, .to = t.target });
        }
    }

    const succ_off = try allocator.alloc(usize, vcount + 1);
    defer allocator.free(succ_off);
    @memset(succ_off, 0);
    const pred_off = try allocator.alloc(usize, vcount + 1);
    defer allocator.free(pred_off);
    @memset(pred_off, 0);
    for (arcs.items) |a| {
        succ_off[a.from + 1] += 1;
        pred_off[a.to + 1] += 1;
    }
    for (1..vcount + 1) |i| {
        succ_off[i] += succ_off[i - 1];
        pred_off[i] += pred_off[i - 1];
    }
    const succ_v = try allocator.alloc(u32, arcs.items.len);
    defer allocator.free(succ_v);
    const pred_v = try allocator.alloc(u32, arcs.items.len);
    defer allocator.free(pred_v);
    const sc = try allocator.dupe(usize, succ_off[0..vcount]);
    defer allocator.free(sc);
    const pc = try allocator.dupe(usize, pred_off[0..vcount]);
    defer allocator.free(pc);
    for (arcs.items) |a| {
        succ_v[sc[a.from]] = a.to;
        sc[a.from] += 1;
        pred_v[pc[a.to]] = a.from;
        pc[a.to] += 1;
    }

    // Iterative RPO + Cooper-Harvey-Kennedy dominance.
    const seen = try allocator.alloc(bool, vcount);
    defer allocator.free(seen);
    @memset(seen, false);
    const Visit = struct { v: u32, next: usize };
    var dfs: std.ArrayListUnmanaged(Visit) = .empty;
    defer dfs.deinit(allocator);
    var rpo: std.ArrayListUnmanaged(u32) = .empty;
    defer rpo.deinit(allocator);
    try dfs.ensureTotalCapacityPrecise(allocator, vcount);
    try rpo.ensureTotalCapacityPrecise(allocator, vcount);
    seen[root] = true;
    dfs.appendAssumeCapacity(.{ .v = root, .next = succ_off[root] });
    while (dfs.items.len != 0) {
        const top = &dfs.items[dfs.items.len - 1];
        if (top.next < succ_off[top.v + 1]) {
            const child = succ_v[top.next];
            top.next += 1;
            if (!seen[child]) {
                seen[child] = true;
                dfs.appendAssumeCapacity(.{ .v = child, .next = succ_off[child] });
            }
        } else {
            rpo.appendAssumeCapacity(top.v);
            _ = dfs.pop();
        }
    }
    std.mem.reverse(u32, rpo.items);

    const rank = try allocator.alloc(u32, vcount);
    defer allocator.free(rank);
    @memset(rank, none);
    for (rpo.items, 0..) |v, i| rank[v] = @intCast(i);

    const idom = try allocator.alloc(u32, vcount);
    defer allocator.free(idom);
    @memset(idom, none);
    idom[root] = root;
    var dom_changed = true;
    while (dom_changed) {
        dom_changed = false;
        for (rpo.items[1..]) |v| {
            var parent: u32 = none;
            for (pred_v[pred_off[v]..pred_off[v + 1]]) |p| {
                if (idom[p] == none) continue;
                if (parent == none) {
                    parent = p;
                } else {
                    var a = parent;
                    var b = p;
                    while (a != b) {
                        while (rank[a] > rank[b]) a = idom[a];
                        while (rank[b] > rank[a]) b = idom[b];
                    }
                    parent = a;
                }
            }
            if (parent != none and idom[v] != parent) {
                idom[v] = parent;
                dom_changed = true;
            }
        }
    }

    const domFn = struct {
        fn dominates(dom: []const u32, r: u32, a: u32, b: u32) bool {
            var cur = b;
            while (cur != r and cur != none) {
                if (cur == a) return true;
                cur = dom[cur];
            }
            return a == r and cur == r;
        }
    }.dominates;

    // Loop nesting depth per block (sum over distinct natural loop headers containing `b`).
    const loop_depth = try allocator.alloc(u16, n_blocks);
    defer allocator.free(loop_depth);
    @memset(loop_depth, 0);

    const header_seen = try allocator.alloc(bool, n_blocks);
    defer allocator.free(header_seen);
    @memset(header_seen, false);

    const in_cur_loop = try allocator.alloc(bool, n_blocks);
    defer allocator.free(in_cur_loop);
    var work: std.ArrayListUnmanaged(u32) = .empty;
    defer work.deinit(allocator);

    for (arcs.items) |a| {
        if (a.from >= n_blocks or a.to >= n_blocks) continue;
        if (!domFn(idom, root, a.to, a.from)) continue;
        if (header_seen[a.to]) continue;
        header_seen[a.to] = true;

        @memset(in_cur_loop, false);
        in_cur_loop[a.to] = true;
        work.clearRetainingCapacity();
        for (arcs.items) |be| {
            if (be.to == a.to and be.from < n_blocks and domFn(idom, root, a.to, be.from)) {
                if (!in_cur_loop[be.from]) {
                    in_cur_loop[be.from] = true;
                    try work.append(allocator, be.from);
                }
            }
        }
        while (work.items.len != 0) {
            const cur = work.pop().?;
            for (pred_v[pred_off[cur]..pred_off[cur + 1]]) |p| {
                if (p < n_blocks and !in_cur_loop[p] and domFn(idom, root, a.to, p)) {
                    in_cur_loop[p] = true;
                    try work.append(allocator, p);
                }
            }
        }
        for (in_cur_loop, 0..) |member, bi| {
            if (member) loop_depth[bi] +|= 1;
        }
    }

    const cold_flags = try allocator.alloc(bool, n_blocks);
    defer allocator.free(cold_flags);
    for (0..n_blocks) |bi| cold_flags[bi] = isColdBlock(plan, @intCast(bi), is_exc_target);

    // 3. Assign branch probabilities and compute block frequencies.
    const branch_probs = try allocator.alloc(BranchProbability, graph.branches.len);
    errdefer allocator.free(branch_probs);
    const branch_for_block = try allocator.alloc(u32, n_blocks);
    defer allocator.free(branch_for_block);
    @memset(branch_for_block, none);

    for (graph.branches, 0..) |br, bi| {
        if (br.block < n_blocks) branch_for_block[br.block] = @intCast(bi);
        const t_cold = br.true_block < n_blocks and cold_flags[br.true_block];
        const f_cold = br.false_block < n_blocks and cold_flags[br.false_block];
        const t_depth: u16 = if (br.true_block < n_blocks) loop_depth[br.true_block] else 0;
        const f_depth: u16 = if (br.false_block < n_blocks) loop_depth[br.false_block] else 0;
        const cur_depth: u16 = if (br.block < n_blocks) loop_depth[br.block] else 0;
        const t_back = br.block < n_blocks and br.true_block < n_blocks and domFn(idom, root, br.true_block, br.block);
        const f_back = br.block < n_blocks and br.false_block < n_blocks and domFn(idom, root, br.false_block, br.block);

        var true_prob: f64 = 0.5;
        if (t_cold and !f_cold) {
            true_prob = 0.01;
        } else if (f_cold and !t_cold) {
            true_prob = 0.99;
        } else if (t_back and !f_back) {
            true_prob = 0.90;
        } else if (f_back and !t_back) {
            true_prob = 0.10;
        } else if (t_depth > f_depth and f_depth < cur_depth) {
            // Stay-in-loop edge vs loop-exit edge
            true_prob = 0.90;
        } else if (f_depth > t_depth and t_depth < cur_depth) {
            true_prob = 0.10;
        } else if (br.true_block < n_blocks and br.false_block < n_blocks) {
            const t_ret = blockEndsInReturn(plan, br.true_block);
            const f_ret = blockEndsInReturn(plan, br.false_block);
            if (t_ret and !f_ret) {
                true_prob = 0.25;
            } else if (f_ret and !t_ret) {
                true_prob = 0.75;
            }
        }
        branch_probs[bi] = .{
            .block = br.block,
            .true_block = br.true_block,
            .false_block = br.false_block,
            .true_prob = true_prob,
            .false_prob = 1.0 - true_prob,
        };
    }

    const block_freq = try allocator.alloc(f64, n_blocks);
    defer allocator.free(block_freq);
    for (0..n_blocks) |bi| {
        const d: u16 = @min(loop_depth[bi], 6); // cap at 10^6 to stay finite and well-scaled
        var f: f64 = 1.0;
        for (0..d) |_| f *= 10.0;
        if (cold_flags[bi]) f *= 0.01;
        block_freq[bi] = f;
    }

    // 4. Trace-based hot/cold basic-block layout ordering:
    //    - Entry block 0 always placed first.
    //    - Greedily follow the hottest unplaced normal successor (skipping cold blocks
    //      until all hot blocks are placed) to maximize fallthrough edges.
    const layout_order = try allocator.alloc(u32, n_blocks);
    errdefer allocator.free(layout_order);
    const layout_pos = try allocator.alloc(u32, n_blocks);
    errdefer allocator.free(layout_pos);
    const placed = try allocator.alloc(bool, n_blocks);
    defer allocator.free(placed);
    @memset(placed, false);

    var out_idx: usize = 0;
    const placeTrace = struct {
        fn run(
            p: *const optimizer.Plan,
            b_probs: []const BranchProbability,
            br_for_blk: []const u32,
            freqs: []const f64,
            colds: []const bool,
            is_placed: []bool,
            order: []u32,
            pos_map: []u32,
            cursor: *usize,
            start_b: u32,
            allow_cold: bool,
        ) void {
            var cur = start_b;
            while (cur < p.blocks.len and !is_placed[cur]) {
                // Entry block 0 must always be placed at `layout_order[0]` even
                // when it terminates in `throw_op` (which marks `colds[0]`).
                if (cur != 0 and !allow_cold and colds[cur]) break;
                is_placed[cur] = true;
                order[cursor.*] = cur;
                pos_map[cur] = @intCast(cursor.*);
                cursor.* += 1;

                const blk = p.blocks[cur];
                var best_succ: u32 = optimizer.Block.none;
                var best_weight: f64 = -1.0;
                for (blk.successors[0..blk.successor_count]) |succ| {
                    if (succ >= p.blocks.len or is_placed[succ]) continue;
                    if (!allow_cold and colds[succ]) continue;
                    var prob: f64 = 1.0;
                    if (br_for_blk[cur] != optimizer.Block.none) {
                        const bp = b_probs[br_for_blk[cur]];
                        if (succ == bp.true_block) prob = bp.true_prob else if (succ == bp.false_block) prob = bp.false_prob;
                    }
                    const weight = freqs[cur] * prob;
                    if (weight > best_weight) {
                        best_weight = weight;
                        best_succ = succ;
                    }
                }
                cur = best_succ;
            }
        }
    }.run;

    // Start trace at block 0 (always entry).
    placeTrace(plan, branch_probs, branch_for_block, block_freq, cold_flags, placed, layout_order, layout_pos, &out_idx, 0, false);

    // Place remaining hot blocks in descending frequency order (tie-broken by RPO).
    while (out_idx < n_blocks) {
        var best_b: u32 = none;
        var best_f: f64 = -1.0;
        for (rpo.items[1..]) |b| {
            if (b >= n_blocks or placed[b] or cold_flags[b]) continue;
            if (block_freq[b] > best_f) {
                best_f = block_freq[b];
                best_b = b;
            }
        }
        if (best_b == none) break;
        placeTrace(plan, branch_probs, branch_for_block, block_freq, cold_flags, placed, layout_order, layout_pos, &out_idx, best_b, false);
    }

    // Place any remaining cold or unreachable blocks at the tail in RPO / block order.
    for (rpo.items[1..]) |b| {
        if (b < n_blocks and !placed[b]) {
            placeTrace(plan, branch_probs, branch_for_block, block_freq, cold_flags, placed, layout_order, layout_pos, &out_idx, b, true);
        }
    }
    for (0..n_blocks) |bi| {
        if (!placed[bi]) {
            placed[bi] = true;
            layout_order[out_idx] = @intCast(bi);
            layout_pos[bi] = @intCast(out_idx);
            out_idx += 1;
        }
    }

    // 5. Exact backward-dataflow SSA liveness for GPR, FPR, and GC-root pressure.
    //    Use dense bitsets (`words_per_block = ceil(n_nodes / 64)`).
    const words = (n_nodes + 63) / 64;
    const live_in = try allocator.alloc(u64, n_blocks * words);
    defer allocator.free(live_in);
    @memset(live_in, 0);
    const live_out = try allocator.alloc(u64, n_blocks * words);
    defer allocator.free(live_out);
    @memset(live_out, 0);
    const blk_def = try allocator.alloc(u64, n_blocks * words);
    defer allocator.free(blk_def);
    @memset(blk_def, 0);
    const blk_use = try allocator.alloc(u64, n_blocks * words);
    defer allocator.free(blk_use);
    @memset(blk_use, 0);

    const setBit = struct {
        inline fn run(buf: []u64, w: usize, blk: u32, id: optimizer.ValueId) void {
            if (w == 0) return;
            buf[@as(usize, blk) * w + (id >> 6)] |= @as(u64, 1) << @intCast(id & 63);
        }
        inline fn has(buf: []const u64, w: usize, blk: u32, id: optimizer.ValueId) bool {
            if (w == 0) return false;
            return (buf[@as(usize, blk) * w + (id >> 6)] & (@as(u64, 1) << @intCast(id & 63))) != 0;
        }
    };

    const noteUse = struct {
        fn run(def_buf: []const u64, use_buf: []u64, w: usize, blk: u32, op: optimizer.ValueId, ns: []const optimizer.ValueNode) void {
            if (op == optimizer.ValueNode.none or op >= ns.len) return;
            // Include `.argument` and `.frame_slot` leaves in live register/GC-root
            // pressure; only pure inline immediates take zero live registers.
            if (isImmediateLeaf(ns[op].kind)) return;
            if (!setBit.has(def_buf, w, blk, op)) setBit.run(use_buf, w, blk, op);
        }
    }.run;

    for (nodes, 0..) |n, idx| {
        const id: optimizer.ValueId = @intCast(idx);
        if (n.block >= n_blocks) continue;
        if (n.kind == .block_argument) {
            setBit.run(blk_def, words, n.block, id);
            continue;
        }
        noteUse(blk_def, blk_use, words, n.block, n.lhs, nodes);
        noteUse(blk_def, blk_use, words, n.block, n.rhs, nodes);
        noteUse(blk_def, blk_use, words, n.block, n.third, nodes);
        setBit.run(blk_def, words, n.block, id);
    }
    for (graph.branches) |br| {
        if (br.block < n_blocks) noteUse(blk_def, blk_use, words, br.block, br.condition, nodes);
    }
    for (graph.returns) |ret| {
        if (ret.block < n_blocks) noteUse(blk_def, blk_use, words, ret.block, ret.value, nodes);
    }
    for (graph.edges) |e| {
        if (e.from != none and e.from < n_blocks) {
            for (graph.edge_arguments[e.first_argument .. e.first_argument + e.argument_count]) |arg| {
                noteUse(blk_def, blk_use, words, e.from, arg, nodes);
            }
        }
    }
    // Values kept alive solely for deopt FrameStates contribute to live register
    // and GC-root pressure at their safepoint block.
    for (graph.frame_states) |fs| {
        if (fs.block >= n_blocks) continue;
        const total = @as(usize, fs.local_count) + fs.stack_count;
        if (fs.first_value + total > graph.frame_state_values.len) continue;
        for (graph.frame_state_values[fs.first_value .. fs.first_value + total]) |val| {
            noteUse(blk_def, blk_use, words, fs.block, val, nodes);
        }
    }

    // Iterative backward liveness fixed point in postorder (reverse RPO) to true convergence.
    var live_changed = true;
    while (live_changed) {
        live_changed = false;
        var ri = rpo.items.len;
        while (ri > 0) {
            ri -= 1;
            const b = rpo.items[ri];
            if (b >= n_blocks) continue;
            const row = @as(usize, b) * words;
            for (succ_v[succ_off[b]..succ_off[b + 1]]) |succ| {
                if (succ >= n_blocks) continue;
                const srow = @as(usize, succ) * words;
                for (0..words) |wi| {
                    const before = live_out[row + wi];
                    const merged = before | live_in[srow + wi];
                    if (merged != before) {
                        live_out[row + wi] = merged;
                        live_changed = true;
                    }
                }
            }
            for (0..words) |wi| {
                const before = live_in[row + wi];
                const next = blk_use[row + wi] | (live_out[row + wi] & ~blk_def[row + wi]);
                if (next != before) {
                    live_in[row + wi] = next;
                    live_changed = true;
                }
            }
        }
    }

    // Count GPR/FPR/GC-root pressure per block with instruction-by-instruction
    // backward liveness sweep (avoiding overcounting sequential temporaries via
    // a flat `live_in U blk_def U live_out` union) and estimate code bytes.
    const block_metrics = try allocator.alloc(BlockMetrics, n_blocks);
    errdefer allocator.free(block_metrics);

    var peak_gprs: u32 = 0;
    var peak_fprs: u32 = 0;
    var peak_gc_roots: u32 = 0;
    var baseline_code_bytes: u32 = 0;

    // Group non-leaf nodes by block once for O(N) per-block backward sweeps.
    const blk_node_off = try allocator.alloc(usize, n_blocks + 1);
    defer allocator.free(blk_node_off);
    @memset(blk_node_off, 0);
    for (nodes) |n| {
        if (n.block < n_blocks) blk_node_off[n.block + 1] += 1;
    }
    for (1..n_blocks + 1) |i| blk_node_off[i] += blk_node_off[i - 1];
    const blk_nodes = try allocator.alloc(u32, blk_node_off[n_blocks]);
    defer allocator.free(blk_nodes);
    const cur_bn = try allocator.dupe(usize, blk_node_off[0..n_blocks]);
    defer allocator.free(cur_bn);
    for (nodes, 0..) |n, ni| {
        if (n.block < n_blocks) {
            blk_nodes[cur_bn[n.block]] = @intCast(ni);
            cur_bn[n.block] += 1;
        }
    }

    const cur_live = try allocator.alloc(u64, words);
    defer allocator.free(cur_live);

    for (0..n_blocks) |bi| {
        const b: u32 = @intCast(bi);
        var in_gpr: u32 = 0;
        var in_fpr: u32 = 0;
        var in_gc: u32 = 0;

        for (0..n_nodes) |ni| {
            const id: optimizer.ValueId = @intCast(ni);
            if (!setBit.has(live_in, words, b, id)) continue;
            const entry = rep.entryAt(id);
            if (entry.reg_class == .fpr) in_fpr += 1 else in_gpr += 1;
            if (entry.needs_gc_root) in_gc += 1;
        }

        // Start from `live_out[b]` + block-exit uses (branches/returns/edge args/frame states).
        if (words > 0) @memcpy(cur_live, live_out[bi * words .. (bi + 1) * words]);
        var live_gpr: u32 = 0;
        var live_fpr: u32 = 0;
        var live_gc: u32 = 0;

        const addLive = struct {
            fn run(buf: []u64, r: *const representation.RepresentationPlan, ns: []const optimizer.ValueNode, op: optimizer.ValueId, gpr: *u32, fpr: *u32, gc: *u32) void {
                if (op == optimizer.ValueNode.none or op >= ns.len or isImmediateLeaf(ns[op].kind)) return;
                const wi = op >> 6;
                const bit = @as(u64, 1) << @intCast(op & 63);
                if ((buf[wi] & bit) == 0) {
                    buf[wi] |= bit;
                    const e = r.entryAt(op);
                    if (e.reg_class == .fpr) fpr.* += 1 else gpr.* += 1;
                    if (e.needs_gc_root) gc.* += 1;
                }
            }
            fn remove(buf: []u64, r: *const representation.RepresentationPlan, id: optimizer.ValueId, gpr: *u32, fpr: *u32, gc: *u32) void {
                const wi = id >> 6;
                const bit = @as(u64, 1) << @intCast(id & 63);
                if ((buf[wi] & bit) != 0) {
                    buf[wi] &= ~bit;
                    const e = r.entryAt(id);
                    if (e.reg_class == .fpr) fpr.* -= 1 else gpr.* -= 1;
                    if (e.needs_gc_root) gc.* -= 1;
                }
            }
        };

        for (0..n_nodes) |ni| {
            const id: optimizer.ValueId = @intCast(ni);
            if (words > 0 and (cur_live[id >> 6] & (@as(u64, 1) << @intCast(id & 63))) != 0) {
                const e = rep.entryAt(id);
                if (e.reg_class == .fpr) live_fpr += 1 else live_gpr += 1;
                if (e.needs_gc_root) live_gc += 1;
            }
        }
        if (branch_for_block[b] != none) {
            addLive.run(cur_live, &rep, nodes, graph.branches[branch_for_block[b]].condition, &live_gpr, &live_fpr, &live_gc);
        }
        for (graph.returns) |ret| {
            if (ret.block == b) addLive.run(cur_live, &rep, nodes, ret.value, &live_gpr, &live_fpr, &live_gc);
        }
        for (graph.edges) |e| {
            if (e.from == b) {
                for (graph.edge_arguments[e.first_argument .. e.first_argument + e.argument_count]) |arg| {
                    addLive.run(cur_live, &rep, nodes, arg, &live_gpr, &live_fpr, &live_gc);
                }
            }
        }
        for (graph.frame_states) |fs| {
            if (fs.block != b) continue;
            const total = @as(usize, fs.local_count) + fs.stack_count;
            if (fs.first_value + total > graph.frame_state_values.len) continue;
            for (graph.frame_state_values[fs.first_value .. fs.first_value + total]) |val| {
                addLive.run(cur_live, &rep, nodes, val, &live_gpr, &live_fpr, &live_gc);
            }
        }

        var blk_peak_gpr: u32 = @max(in_gpr, live_gpr);
        var blk_peak_fpr: u32 = @max(in_fpr, live_fpr);
        var blk_peak_gc: u32 = @max(in_gc, live_gc);

        const bnodes = blk_nodes[blk_node_off[bi]..blk_node_off[bi + 1]];
        var idx = bnodes.len;
        while (idx > 0) {
            idx -= 1;
            const id = bnodes[idx];
            const n = nodes[id];
            if (n.kind == .block_argument) continue;
            // Peak at `id` includes `id`'s destination plus live values before killing `id`.
            addLive.run(cur_live, &rep, nodes, id, &live_gpr, &live_fpr, &live_gc);
            blk_peak_gpr = @max(blk_peak_gpr, live_gpr);
            blk_peak_fpr = @max(blk_peak_fpr, live_fpr);
            blk_peak_gc = @max(blk_peak_gc, live_gc);
            addLive.remove(cur_live, &rep, id, &live_gpr, &live_fpr, &live_gc);
            addLive.run(cur_live, &rep, nodes, n.lhs, &live_gpr, &live_fpr, &live_gc);
            addLive.run(cur_live, &rep, nodes, n.rhs, &live_gpr, &live_fpr, &live_gc);
            addLive.run(cur_live, &rep, nodes, n.third, &live_gpr, &live_fpr, &live_gc);
            blk_peak_gpr = @max(blk_peak_gpr, live_gpr);
            blk_peak_fpr = @max(blk_peak_fpr, live_fpr);
            blk_peak_gc = @max(blk_peak_gc, live_gc);
        }

        // Estimate block code bytes before pass savings.
        var blk_bytes: u32 = 0;
        for (bnodes) |id| {
            const n = nodes[id];
            if (n.kind == .block_argument or isLeaf(n.kind)) continue;
            blk_bytes +|= if (n.may_have_effect) target.avg_bytes_per_effect_op else target.avg_bytes_per_pure_op;
        }
        if (branch_for_block[b] != none) blk_bytes +|= target.avg_bytes_per_branch;
        baseline_code_bytes +|= blk_bytes;

        peak_gprs = @max(peak_gprs, blk_peak_gpr);
        peak_fprs = @max(peak_fprs, blk_peak_fpr);
        peak_gc_roots = @max(peak_gc_roots, blk_peak_gc);

        block_metrics[bi] = .{
            .block = b,
            .loop_depth = loop_depth[bi],
            .is_cold = cold_flags[bi],
            .frequency = block_freq[bi],
            .live_in_gprs = in_gpr,
            .live_in_fprs = in_fpr,
            .live_in_gc_roots = in_gc,
            .peak_gprs = blk_peak_gpr,
            .peak_fprs = blk_peak_fpr,
            .peak_gc_roots = blk_peak_gc,
            .estimated_code_bytes = blk_bytes,
        };
    }

    const est_gpr_spills: u32 = if (peak_gprs > target.allocatable_gprs) peak_gprs - target.allocatable_gprs else 0;
    const est_fpr_spills: u32 = if (peak_fprs > target.allocatable_fprs) peak_fprs - target.allocatable_fprs else 0;

    // Estimate net code bytes after scalar replacement, bounds-check elimination,
    // and spill overhead.
    const saved_bytes: u32 =
        (sra.stats.allocations_eliminated *| target.avg_bytes_per_effect_op) +|
        (sra.stats.totalLoadsForwarded() *| (target.avg_bytes_per_effect_op / 2)) +|
        (bce.stats.totalEliminated() *| 12);
    const spill_bytes: u32 = (est_gpr_spills +| est_fpr_spills) *| target.avg_bytes_per_spill;
    const net_code_bytes: u32 = (if (baseline_code_bytes > saved_bytes) baseline_code_bytes - saved_bytes else 0) +| spill_bytes;

    // Compare fallthrough edges in naive `[0..n_blocks)` order vs trace `layout_order`.
    const naive_order = try allocator.alloc(u32, n_blocks);
    defer allocator.free(naive_order);
    for (0..n_blocks) |i| naive_order[i] = @intCast(i);
    const naive_ft = countFallthroughEdges(plan, naive_order);
    const layout_ft = countFallthroughEdges(plan, layout_order);

    const decision: BudgetDecision = if (n_blocks > budget.max_blocks)
        .rejected_block_limit
    else if (net_code_bytes > budget.max_estimated_code_bytes)
        .rejected_code_size
    else if (est_gpr_spills + est_fpr_spills > budget.max_estimated_spills)
        .rejected_spill_pressure
    else
        .admitted;

    const report = PassAttributionReport{
        .constants_folded = graph.optimization_stats.constants_folded,
        .identities_simplified = graph.optimization_stats.identities_simplified,
        .range_comparisons_folded = graph.optimization_stats.range_comparisons_folded,
        .gvn_eliminated = graph.optimization_stats.gvn_eliminated,
        .phi_aliases_resolved = graph.optimization_stats.phi_aliases_resolved,
        .unboxed_values = rep.stats.int32_values + rep.stats.uint32_values + rep.stats.float64_values + rep.stats.boolean_values,
        .gc_roots_elided = rep.stats.elided_gc_roots,
        .allocations_eliminated = sra.stats.allocations_eliminated,
        .loads_forwarded = sra.stats.totalLoadsForwarded(),
        .deopt_snapshots_planned = sra.stats.frame_state_materializations,
        .bounds_checks_eliminated = bce.stats.totalEliminated(),
        .unit_stride_vectorizable = bce.stats.vectorizable_unit_stride_accesses,
        .licm_ops_hoisted = licm_plan.stats.pure_ops_hoisted,
        .licm_guards_hoisted = licm_plan.stats.invariant_guards_hoisted,
        .affine_strength_reductions = licm_plan.stats.affine_strength_reductions,
        .baseline_code_bytes = baseline_code_bytes,
        .estimated_code_bytes = net_code_bytes,
        .naive_fallthrough_edges = naive_ft,
        .layout_fallthrough_edges = layout_ft,
        .peak_live_gprs = peak_gprs,
        .peak_live_fprs = peak_fprs,
        .peak_live_gc_roots = peak_gc_roots,
        .estimated_gpr_spills = est_gpr_spills,
        .estimated_fpr_spills = est_fpr_spills,
        .decision = decision,
    };

    return .{
        .allocator = allocator,
        .layout_order = layout_order,
        .layout_pos = layout_pos,
        .branch_probabilities = branch_probs,
        .block_metrics = block_metrics,
        .report = report,
    };
}

// ---- Tests ------------------------------------------------------------------

fn emitStorePop(chunk: *bc.Chunk, slot: u32) !void {
    _ = try chunk.emit(.store_local, slot);
    _ = try chunk.emit(.pop, 0);
}

test "cost_model: sinks cold throw block to tail and boosts hot loop frequency (#1243)" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    // function(cond, n) {
    //   if (cond) { throw 1; } // cold block emitted early in bytecode!
    //   let i = 0, sum = 0;
    //   while (i < n) { sum = sum + i; i = i + 1; }
    //   return sum;
    // }
    var chunk = bc.Chunk.init(arena.allocator());
    chunk.param_count = 2; // 0: cond, 1: n
    chunk.local_count = 4; // 2: i, 3: sum
    const c0 = try chunk.addConst(RuntimeValue.num(0));
    const c1 = try chunk.addConst(RuntimeValue.num(1));

    // Entry: if (!cond) goto hot_init; else fallthrough to cold throw!
    _ = try chunk.emit(.load_local, 0);
    const to_hot = try chunk.emit(.jump_if_false, 0);

    // Cold throw block (block 1 in naive bytecode order!)
    _ = try chunk.emit(.load_const, c1);
    _ = try chunk.emit(.throw_op, 0);

    // Hot path (block 2)
    chunk.patchToHere(to_hot);
    _ = try chunk.emit(.load_const, c0);
    try emitStorePop(&chunk, 2); // i = 0
    _ = try chunk.emit(.load_const, c0);
    try emitStorePop(&chunk, 3); // sum = 0

    // Loop header
    const hdr = chunk.code.items.len;
    _ = try chunk.emit(.load_local, 2);
    _ = try chunk.emit(.load_local, 1);
    _ = try chunk.emit(.lt, 0);
    const exit_jmp = try chunk.emit(.jump_if_false, 0);

    // Loop body
    _ = try chunk.emit(.load_local, 3);
    _ = try chunk.emit(.load_local, 2);
    _ = try chunk.emit(.add, 0);
    try emitStorePop(&chunk, 3);
    _ = try chunk.emit(.load_local, 2);
    _ = try chunk.emit(.load_const, c1);
    _ = try chunk.emit(.add, 0);
    try emitStorePop(&chunk, 2);
    _ = try chunk.emit(.jump, @intCast(hdr));

    chunk.patchToHere(exit_jmp);
    _ = try chunk.emit(.load_local, 3);
    _ = try chunk.emit(.ret, 0);

    var plan = try optimizer.build(&chunk, allocator);
    defer plan.deinit();
    try plan.verifyForTesting(.function);

    var cm = try analyze(&plan, &chunk, .aarch64, .{}, allocator);
    defer cm.deinit();
    try cm.verify(&plan);

    // Entry block 0 MUST be first; cold throw block MUST be marked cold and sunk to the tail!
    try std.testing.expectEqual(@as(u32, 0), cm.layout_order[0]);
    var cold_block: ?u32 = null;
    var hot_loop_freq: f64 = 0.0;
    for (cm.block_metrics) |bm| {
        if (bm.is_cold) cold_block = bm.block;
        if (bm.loop_depth >= 1) hot_loop_freq = @max(hot_loop_freq, bm.frequency);
    }
    try std.testing.expect(cold_block != null);
    try std.testing.expect(cm.positionOf(cold_block.?) == plan.blocks.len - 1);
    try std.testing.expect(hot_loop_freq >= 10.0);
    try std.testing.expectEqual(BudgetDecision.admitted, cm.report.decision);
    try std.testing.expect(cm.report.gc_roots_elided > 0);
}

test "cost_model: reports unified PassAttributionReport and enforces code-size and spill budgets (#1243)" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    // Combines scalar-replaceable object + counted array loop + affine IV * 4 + invariant .length!
    var chunk = bc.Chunk.init(arena.allocator());
    chunk.param_count = 1; // 0: arr
    chunk.local_count = 5; // 1: i, 2: sum, 3: box, 4: bonus
    const c0 = try chunk.addConst(RuntimeValue.num(0));
    const c1 = try chunk.addConst(RuntimeValue.num(1));
    const c4 = try chunk.addConst(RuntimeValue.num(4));
    const nlen = try chunk.addName("length");
    const nx = try chunk.addName("x");

    _ = try chunk.emit(.new_object, 0);
    _ = try chunk.emit(.load_const, c4);
    _ = try chunk.emit(.init_prop, nx);
    try emitStorePop(&chunk, 3); // box = { x: 4 }

    _ = try chunk.emit(.load_local, 3);
    _ = try chunk.emit(.get_prop, nx);
    try emitStorePop(&chunk, 4); // bonus = box.x (forwarded to 4 by SRA!)
    _ = try chunk.emit(.load_const, c0);
    try emitStorePop(&chunk, 2); // sum = 0 (proven numeric!)
    _ = try chunk.emit(.load_const, c0);
    try emitStorePop(&chunk, 1); // i = 0

    const hdr = chunk.code.items.len;
    _ = try chunk.emit(.load_local, 1);
    _ = try chunk.emit(.load_local, 0);
    _ = try chunk.emit(.get_prop, nlen);
    _ = try chunk.emit(.lt, 0);
    const exit_jmp = try chunk.emit(.jump_if_false, 0);

    _ = try chunk.emit(.load_local, 2);
    _ = try chunk.emit(.load_local, 1);
    _ = try chunk.emit(.load_const, c4);
    _ = try chunk.emit(.mul, 0);
    _ = try chunk.emit(.add, 0);
    try emitStorePop(&chunk, 2);
    _ = try chunk.emit(.load_local, 1);
    _ = try chunk.emit(.load_const, c1);
    _ = try chunk.emit(.add, 0);
    try emitStorePop(&chunk, 1);
    _ = try chunk.emit(.jump, @intCast(hdr));

    chunk.patchToHere(exit_jmp);
    _ = try chunk.emit(.load_local, 2);
    _ = try chunk.emit(.load_local, 4);
    _ = try chunk.emit(.add, 0);
    _ = try chunk.emit(.ret, 0);

    var plan = try optimizer.build(&chunk, allocator);
    defer plan.deinit();
    try plan.verifyForTesting(.function);

    var cm_arm = try analyze(&plan, &chunk, .aarch64, .{}, allocator);
    defer cm_arm.deinit();
    try cm_arm.verify(&plan);

    try std.testing.expectEqual(@as(u32, 1), cm_arm.report.allocations_eliminated);
    try std.testing.expectEqual(@as(u32, 1), cm_arm.report.loads_forwarded);
    try std.testing.expectEqual(@as(u32, 1), cm_arm.report.licm_guards_hoisted);
    try std.testing.expectEqual(@as(u32, 1), cm_arm.report.affine_strength_reductions);
    try std.testing.expect(cm_arm.report.totalEliminatedOps() >= 4);
    try std.testing.expectEqual(BudgetDecision.admitted, cm_arm.report.decision);

    // Budget rejection check: tight code-size budget rejects cleanly.
    var cm_tight = try analyze(&plan, &chunk, .x86_64, .{ .max_estimated_code_bytes = 1 }, allocator);
    defer cm_tight.deinit();
    try cm_tight.verify(&plan);
    try std.testing.expectEqual(BudgetDecision.rejected_code_size, cm_tight.report.decision);
}

test "cost_model: verifier rejects tampered layout order, non-normalized probability, and invalid frequency (#1243)" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var chunk = bc.Chunk.init(arena.allocator());
    chunk.param_count = 1;
    chunk.local_count = 1;
    const c1 = try chunk.addConst(RuntimeValue.num(1));
    const c2 = try chunk.addConst(RuntimeValue.num(2));
    _ = try chunk.emit(.load_local, 0);
    const else_jmp = try chunk.emit(.jump_if_false, 0);
    _ = try chunk.emit(.load_const, c1);
    _ = try chunk.emit(.ret, 0);
    chunk.patchToHere(else_jmp);
    _ = try chunk.emit(.load_const, c2);
    _ = try chunk.emit(.ret, 0);

    var plan = try optimizer.build(&chunk, allocator);
    defer plan.deinit();
    var cm = try analyze(&plan, &chunk, .x86_64, .{}, allocator);
    defer cm.deinit();
    try cm.verify(&plan);

    // Tamper 1: entry block not first.
    const orig0 = cm.layout_order[0];
    cm.layout_order[0] = cm.layout_order[1];
    try std.testing.expectError(error.EntryBlockNotFirst, cm.verify(&plan));
    cm.layout_order[0] = orig0;

    // Tamper 2: duplicate block in layout_order.
    const orig1 = cm.layout_order[1];
    cm.layout_order[1] = 0;
    try std.testing.expectError(error.InvalidLayoutOrder, cm.verify(&plan));
    cm.layout_order[1] = orig1;

    // Tamper 3: probabilities do not sum to 1.0.
    cm.branch_probabilities[0].true_prob = 0.8;
    cm.branch_probabilities[0].false_prob = 0.8;
    try std.testing.expectError(error.InvalidBranchProbability, cm.verify(&plan));
    cm.branch_probabilities[0].false_prob = 0.2;

    // Tamper 4: non-positive block frequency.
    const orig_f = cm.block_metrics[0].frequency;
    cm.block_metrics[0].frequency = 0.0;
    try std.testing.expectError(error.InvalidBlockFrequency, cm.verify(&plan));
    cm.block_metrics[0].frequency = orig_f;

    try cm.verify(&plan);
}
