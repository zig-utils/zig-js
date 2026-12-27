//! Dominator-based Loop-Invariant Code Motion (LICM), invariant guard hoisting,
//! and affine induction-variable strength reduction over verified
//! `optimizer.Plan` SSA graphs (#469 / #461 / #472 / #1240).
//!
//! No-workaround soundness guarantees:
//! - Every natural loop must have a unique dominating preheader (no multi-entry
//!   headers and no exceptional-target entries into the header); otherwise the
//!   loop fails closed and nothing is hoisted out of it.
//! - Natural loops are processed innermost-to-outermost so nested loop
//!   invariants hoist cleanly across multiple loop levels when sound.
//! - Pure (`may_have_effect == false`) binary arithmetic/comparison nodes hoist
//!   via monotone fixed-point propagation in exact topological order whenever
//!   all operands are leaves or available at the preheader.
//! - Potentially trapping / effectful invariant guards (such as `arr.length`)
//!   hoist ONLY when (a) the loop contains no memory-write/call/unknown effect
//!   barrier, AND (b) the guard's block dominates EVERY loop exit (so it is
//!   guaranteed to execute on every loop entry — never speculatively).
//! - Affine induction-variable strength reduction (`iv * stride (+ base)`)
//!   requires a verified counted IV from `bounds_check`, a pure `mul`, a
//!   non-zero exact-integer `stride`, and checked overflow-free `step * stride`
//!   within IEEE-754 exact safe integers (`±(2^53 - 1)`).
//! - `LicmPlan.verify(plan, chunk)` independently re-checks dominance,
//!   preheaders, topological operand availability, effect barriers, exit
//!   dominance, and affine strength-reduction invariants.

const std = @import("std");
const optimizer = @import("optimizer.zig");
const bounds_check = @import("bounds_check.zig");
const representation = @import("representation.zig");
const bc = @import("../bytecode.zig");
const RuntimeValue = @import("../value.zig").Value;

pub const max_safe_int: i64 = (1 << 53) - 1;
pub const max_strength_reduction_stride: i64 = 1 << 20;

pub const HoistKind = enum(u8) {
    /// Pure `may_have_effect == false` binary operation whose operands are all
    /// loop-invariant and available at the preheader.
    pure_op = 0,
    /// Loop-invariant `.length` load proven safe by clean loop effect summary
    /// and exit-dominance (requires preheader clean-prototype / no-detach guard).
    invariant_length_guard = 1,
};

pub const HoistGuardFlags = packed struct(u8) {
    clean_prototype: bool = false,
    no_detach_or_resize: bool = false,
    is_array_or_typed_array: bool = false,
    packed_elements_or_typed: bool = false,
    _reserved: u4 = 0,
};

pub const HoistedNode = struct {
    node_id: optimizer.ValueId,
    kind: HoistKind,
    /// Original block containing `node_id` in `plan.graph.nodes`.
    original_block: u32,
    /// Outermost loop header from which this node was hoisted.
    loop_header: u32,
    /// Unique dominating preheader block to which this node hoists.
    target_preheader: u32,
    /// Number of nested loop levels this node was hoisted across (>= 1).
    hoist_depth: u16 = 1,
    guards: HoistGuardFlags = .{},
};

pub const AffineStrengthReduction = struct {
    /// Final reduced node (`add`/`sub` if fused with invariant `base`, else `mul_node`).
    target_node: optimizer.ValueId,
    /// Underlying pure `mul` node (`iv * stride` or `stride * iv`).
    mul_node: optimizer.ValueId,
    /// Optional invariant base operand (`ValueNode.none` when pure `iv * stride`).
    base_node: optimizer.ValueId = optimizer.ValueNode.none,
    /// True when `target_node` is `base - (iv * stride)`; false for `base + (iv * stride)`, `(iv * stride) - base`, or pure `mul`.
    negated_mul: bool = false,
    /// True when `target_node` is `(iv * stride) - base` (initial accumulator subtracts `base`).
    negated_base: bool = false,
    loop_header: u32,
    target_preheader: u32,
    iv_phi: optimizer.ValueId,
    iv_step: i32,
    stride: i64,
    /// Per-iteration accumulator delta (`iv_step * stride`, or `-iv_step * stride` when `negated_mul`).
    delta_per_iter: i64,
    /// Preheader initial accumulator value (`init_const * stride`) when IV starts at a constant.
    init_mul_const: ?i64 = null,
    /// True when `base_node` is not statically proven to be an exact safe integer;
    /// codegen must emit a preheader safe-integer range guard on `base_node` before
    /// using the additive recurrence so IEEE-754 rounding (`1e16 + 1`) is preserved.
    requires_safe_int_base_guard: bool = false,
    /// True when the loop's trip count / IV range is not statically proven to keep
    /// `|iv * stride|` (and `|base + iv * stride|`) within IEEE-754 exact safe
    /// integer bounds, so codegen must guard `|iv| <= max_safe_iv_magnitude` (#165).
    requires_trip_count_safe_int_guard: bool = false,
    /// Maximum exact safe magnitude of `iv` for this affine recurrence (#165).
    max_safe_iv_magnitude: i64 = 0,
};

pub const Stats = struct {
    loops_analyzed: u32 = 0,
    loops_with_preheader: u32 = 0,
    loops_without_preheader: u32 = 0,
    loops_tainted: u32 = 0,
    pure_ops_hoisted: u32 = 0,
    invariant_guards_hoisted: u32 = 0,
    multi_level_hoists: u32 = 0,
    affine_strength_reductions: u32 = 0,

    pub fn totalHoisted(self: Stats) u32 {
        return self.pure_ops_hoisted + self.invariant_guards_hoisted;
    }
};

pub const VerifyError = error{
    InvalidNodeId,
    PreheaderNotDominatingOrigin,
    OperandNotAvailableAtPreheader,
    HoistedAcrossEffectBarrier,
    SpeculativeGuardWithoutExitDominance,
    InvalidStrengthReduction,
};

pub const LicmPlan = struct {
    allocator: std.mem.Allocator,
    hoisted_nodes: []HoistedNode,
    strength_reductions: []AffineStrengthReduction,
    stats: Stats,

    pub fn deinit(self: *LicmPlan) void {
        self.allocator.free(self.hoisted_nodes);
        self.allocator.free(self.strength_reductions);
        self.* = undefined;
    }

    pub fn hoistedFor(self: *const LicmPlan, node_id: optimizer.ValueId) ?HoistedNode {
        for (self.hoisted_nodes) |entry| {
            if (entry.node_id == node_id) return entry;
        }
        return null;
    }

    pub fn strengthReductionFor(self: *const LicmPlan, target_node: optimizer.ValueId) ?AffineStrengthReduction {
        for (self.strength_reductions) |sr| {
            if (sr.target_node == target_node) return sr;
        }
        return null;
    }

    /// Independently verify every hoisting and strength-reduction decision
    /// against `plan` and `chunk`.
    pub fn verify(self: *const LicmPlan, plan: *const optimizer.Plan, chunk: *const bc.Chunk) (VerifyError || std.mem.Allocator.Error)!void {
        const nodes = plan.graph.nodes;
        const n_blocks = plan.blocks.len;
        if (n_blocks == 0) {
            if (self.hoisted_nodes.len != 0 or self.strength_reductions.len != 0)
                return error.InvalidNodeId;
            return;
        }

        var cfg = try CfgAnalysis.init(plan, self.allocator);
        defer cfg.deinit();

        var rep = try representation.analyze(plan, self.allocator);
        defer rep.deinit();

        var bce = try bounds_check.analyze(plan, chunk, self.allocator);
        defer bce.deinit();

        const effective_block = try self.allocator.alloc(u32, nodes.len);
        defer self.allocator.free(effective_block);
        for (nodes, 0..) |n, i| effective_block[i] = n.block;

        const seen_hoist = try self.allocator.alloc(bool, nodes.len);
        defer self.allocator.free(seen_hoist);
        @memset(seen_hoist, false);

        for (self.hoisted_nodes) |h| {
            if (h.node_id >= nodes.len) return error.InvalidNodeId;
            if (seen_hoist[h.node_id]) return error.InvalidNodeId;
            seen_hoist[h.node_id] = true;

            if (h.original_block >= n_blocks or h.loop_header >= n_blocks or h.target_preheader >= n_blocks)
                return error.InvalidNodeId;
            if (h.hoist_depth == 0) return error.InvalidNodeId;

            const node = nodes[h.node_id];
            if (node.block != h.original_block) return error.InvalidNodeId;

            const loop = cfg.findLoop(h.loop_header) orelse return error.PreheaderNotDominatingOrigin;
            if (loop.preheader != h.target_preheader) return error.PreheaderNotDominatingOrigin;
            if (loop.contains(h.target_preheader)) return error.PreheaderNotDominatingOrigin;
            if (!loop.contains(h.original_block)) return error.PreheaderNotDominatingOrigin;
            if (!cfg.dominates(h.target_preheader, h.original_block))
                return error.PreheaderNotDominatingOrigin;

            switch (h.kind) {
                .pure_op => {
                    if (!isPureHoistableBinary(node.kind))
                        return error.HoistedAcrossEffectBarrier;
                    if (!isNodeProvenPureBinary(&rep, &bce, plan, node))
                        return error.HoistedAcrossEffectBarrier;
                },
                .invariant_length_guard => {
                    if (!isLengthPropertyRead(node, chunk))
                        return error.HoistedAcrossEffectBarrier;
                    if (plan.blocks[h.target_preheader].successor_count != 1)
                        return error.PreheaderNotDominatingOrigin;
                    if (!h.guards.clean_prototype or !h.guards.no_detach_or_resize or !h.guards.is_array_or_typed_array)
                        return error.HoistedAcrossEffectBarrier;
                    if (loopHasReceiverIndexRead(plan, loop, node.lhs) and !h.guards.packed_elements_or_typed)
                        return error.HoistedAcrossEffectBarrier;
                    if (loopHasEffectBarrier(plan, chunk, &rep, &bce, loop, node.lhs))
                        return error.HoistedAcrossEffectBarrier;
                    if (blockHasEarlierEffect(plan, chunk, &cfg, loop, node, h.original_block))
                        return error.HoistedAcrossEffectBarrier;
                    if (!blockDominatesAllLoopExits(&cfg, plan, loop, h.original_block))
                        return error.SpeculativeGuardWithoutExitDominance;
                },
            }

            // Every operand must be a leaf or resolve (via trivial single-pred
            // or loop-invariant header phis) to a value available at `target_preheader`.
            for ([_]optimizer.ValueId{ node.lhs, node.rhs, node.third }) |op| {
                if (!isAvailableAtBlock(plan, &cfg, nodes, effective_block, loop, op, h.target_preheader))
                    return error.OperandNotAvailableAtPreheader;
            }

            effective_block[h.node_id] = h.target_preheader;
        }

        for (self.strength_reductions) |sr| {
            if (sr.target_node >= nodes.len or sr.mul_node >= nodes.len or sr.iv_phi >= nodes.len)
                return error.InvalidStrengthReduction;
            if (sr.loop_header >= n_blocks or sr.target_preheader >= n_blocks)
                return error.InvalidStrengthReduction;
            if (sr.stride == 0 or sr.iv_step == 0) return error.InvalidStrengthReduction;
            if (sr.stride > max_strength_reduction_stride or sr.stride < -max_strength_reduction_stride)
                return error.InvalidStrengthReduction;

            const loop = cfg.findLoop(sr.loop_header) orelse return error.InvalidStrengthReduction;
            if (loop.preheader != sr.target_preheader) return error.InvalidStrengthReduction;
            if (loop.contains(sr.target_preheader)) return error.InvalidStrengthReduction;

            const mul_node = nodes[sr.mul_node];
            if (mul_node.kind != .mul or !isNodeProvenPureBinary(&rep, &bce, plan, mul_node))
                return error.InvalidStrengthReduction;
            if (mul_node.block >= n_blocks or !loop.contains(mul_node.block))
                return error.InvalidStrengthReduction;

            // Confirm `iv_phi` is a verified counted IV of `sr.loop_header`.
            var found_iv: ?bounds_check.InductionVar = null;
            for (bce.induction_vars) |iv| {
                if (iv.header == sr.loop_header and iv.phi_id == sr.iv_phi) {
                    found_iv = iv;
                    break;
                }
            }
            const iv = found_iv orelse return error.InvalidStrengthReduction;
            if (iv.step != sr.iv_step) return error.InvalidStrengthReduction;

            const raw_delta = std.math.mul(i64, @as(i64, iv.step), sr.stride) catch return error.InvalidStrengthReduction;
            const expected_delta = if (sr.negated_mul) -raw_delta else raw_delta;
            if (expected_delta != sr.delta_per_iter) return error.InvalidStrengthReduction;
            if (expected_delta > max_safe_int or expected_delta < -max_safe_int)
                return error.InvalidStrengthReduction;

            // Check mul operands match `(iv_phi, stride_const)` (unwrapping trivial pass-through phis).
            const mul_lhs = resolveSinglePredChain(&plan.graph, mul_node.lhs);
            const mul_rhs = resolveSinglePredChain(&plan.graph, mul_node.rhs);
            const lhs_is_iv = mul_lhs == sr.iv_phi;
            const rhs_is_iv = mul_rhs == sr.iv_phi;
            if (!lhs_is_iv and !rhs_is_iv) return error.InvalidStrengthReduction;
            const stride_id = if (lhs_is_iv) mul_rhs else mul_lhs;
            const stride_val = constantSafeInt(nodes, stride_id) orelse return error.InvalidStrengthReduction;
            if (stride_val != sr.stride) return error.InvalidStrengthReduction;

            if (sr.stride < 0 and ivMayHitZero(iv)) return error.InvalidStrengthReduction;
            if (!ivHasLoopExitBound(&cfg, plan, chunk, loop, iv)) return error.InvalidStrengthReduction;

            const abs_stride: i64 = if (sr.stride < 0) -sr.stride else sr.stride;
            const expected_max_iv: i64 = if (sr.target_node == sr.mul_node)
                @divTrunc(max_safe_int, abs_stride)
            else
                @divTrunc(@divTrunc(max_safe_int, 2), abs_stride);
            if (sr.max_safe_iv_magnitude != expected_max_iv or expected_max_iv <= 0)
                return error.InvalidStrengthReduction;
            if (ivConstantBoundMagnitude(&cfg, plan, chunk, loop, iv)) |const_mag| {
                if (const_mag > expected_max_iv) return error.InvalidStrengthReduction;
            } else if (!sr.requires_trip_count_safe_int_guard) {
                return error.InvalidStrengthReduction;
            }

            if (sr.target_node == sr.mul_node) {
                if (sr.base_node != optimizer.ValueNode.none or sr.negated_mul or sr.negated_base or sr.requires_safe_int_base_guard)
                    return error.InvalidStrengthReduction;
            } else {
                const target = nodes[sr.target_node];
                if (!isNodeProvenPureBinary(&rep, &bce, plan, target) or target.block >= n_blocks or !loop.contains(target.block))
                    return error.InvalidStrengthReduction;
                if (sr.base_node == optimizer.ValueNode.none or sr.base_node >= nodes.len)
                    return error.InvalidStrengthReduction;
                if (!isAvailableAtBlock(plan, &cfg, nodes, effective_block, loop, sr.base_node, sr.target_preheader))
                    return error.InvalidStrengthReduction;
                const base_is_safe_int = isSafeHalfIntBase(rep.entryAt(sr.base_node));
                if (!base_is_safe_int and !sr.requires_safe_int_base_guard)
                    return error.InvalidStrengthReduction;
                const t_lhs = resolveSinglePredChain(&plan.graph, target.lhs);
                const t_rhs = resolveSinglePredChain(&plan.graph, target.rhs);
                const resolved_base = resolveSinglePredChain(&plan.graph, sr.base_node);
                switch (target.kind) {
                    .add => {
                        if (sr.negated_mul or sr.negated_base) return error.InvalidStrengthReduction;
                        const matches = (t_lhs == sr.mul_node and t_rhs == resolved_base) or
                            (t_rhs == sr.mul_node and t_lhs == resolved_base);
                        if (!matches) return error.InvalidStrengthReduction;
                    },
                    .sub => {
                        if (sr.negated_mul and sr.negated_base) return error.InvalidStrengthReduction;
                        if (sr.negated_mul) {
                            if (t_lhs != resolved_base or t_rhs != sr.mul_node)
                                return error.InvalidStrengthReduction;
                        } else if (sr.negated_base) {
                            if (t_lhs != sr.mul_node or t_rhs != resolved_base)
                                return error.InvalidStrengthReduction;
                        } else {
                            return error.InvalidStrengthReduction;
                        }
                    },
                    else => return error.InvalidStrengthReduction,
                }
            }
        }
    }
};

const NaturalLoop = struct {
    header: u32,
    preheader: u32,
    body_mask: []bool,
    body_count: u32,

    fn contains(self: *const NaturalLoop, block: u32) bool {
        return block < self.body_mask.len and self.body_mask[block];
    }
};

const CfgAnalysis = struct {
    allocator: std.mem.Allocator,
    n_blocks: usize,
    root: u32,
    idom: []u32,
    succ_off: []usize,
    succ_v: []u32,
    pred_off: []usize,
    pred_v: []u32,
    loops: []NaturalLoop,
    inv_origin: []optimizer.ValueId,

    fn deinit(self: *CfgAnalysis) void {
        self.allocator.free(self.idom);
        self.allocator.free(self.succ_off);
        self.allocator.free(self.succ_v);
        self.allocator.free(self.pred_off);
        self.allocator.free(self.pred_v);
        for (self.loops) |l| self.allocator.free(l.body_mask);
        self.allocator.free(self.loops);
        self.allocator.free(self.inv_origin);
        self.* = undefined;
    }

    fn dominates(self: *const CfgAnalysis, a: u32, b: u32) bool {
        const none = optimizer.Block.none;
        var cur = b;
        while (cur != self.root and cur != none) {
            if (cur == a) return true;
            cur = self.idom[cur];
        }
        return a == self.root and cur == self.root;
    }

    fn domDepth(self: *const CfgAnalysis, b: u32) u32 {
        const none = optimizer.Block.none;
        var d: u32 = 0;
        var cur = b;
        while (cur != self.root and cur != none and d <= self.n_blocks) : (d += 1) {
            cur = self.idom[cur];
        }
        return d;
    }

    fn findLoop(self: *const CfgAnalysis, header: u32) ?*const NaturalLoop {
        for (self.loops) |*l| {
            if (l.header == header) return l;
        }
        return null;
    }

    fn init(plan: *const optimizer.Plan, allocator: std.mem.Allocator) std.mem.Allocator.Error!CfgAnalysis {
        const n_blocks = plan.blocks.len;
        const none = optimizer.Block.none;
        const root: u32 = @intCast(n_blocks);
        const vcount = n_blocks + 1;

        const Arc = struct { from: u32, to: u32, exceptional: bool };
        var arcs: std.ArrayListUnmanaged(Arc) = .empty;
        defer arcs.deinit(allocator);
        for (plan.graph.edges) |edge| {
            const from = if (edge.from == none) root else edge.from;
            if (edge.to < n_blocks and from < vcount) {
                try arcs.append(allocator, .{ .from = from, .to = edge.to, .exceptional = false });
            }
        }
        for (plan.graph.exceptional_targets) |t| {
            if (t.block < n_blocks and t.target < n_blocks) {
                try arcs.append(allocator, .{ .from = t.block, .to = t.target, .exceptional = true });
            }
        }

        const succ_off = try allocator.alloc(usize, vcount + 1);
        errdefer allocator.free(succ_off);
        @memset(succ_off, 0);
        const pred_off = try allocator.alloc(usize, vcount + 1);
        errdefer allocator.free(pred_off);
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
        errdefer allocator.free(succ_v);
        const pred_v = try allocator.alloc(u32, arcs.items.len);
        errdefer allocator.free(pred_v);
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

        // Iterative RPO DFS from `root`.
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
        errdefer allocator.free(idom);
        @memset(idom, none);
        idom[root] = root;
        var changed = true;
        while (changed) {
            changed = false;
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
                    changed = true;
                }
            }
        }

        // Identify all natural loops from backedges `from -> to` where `to` dominates `from`.
        var loops_list: std.ArrayListUnmanaged(NaturalLoop) = .empty;
        errdefer {
            for (loops_list.items) |l| allocator.free(l.body_mask);
            loops_list.deinit(allocator);
        }

        const has_exceptional_entry = try allocator.alloc(bool, n_blocks);
        defer allocator.free(has_exceptional_entry);
        @memset(has_exceptional_entry, false);
        for (arcs.items) |a| {
            if (a.exceptional and a.to < n_blocks) has_exceptional_entry[a.to] = true;
        }

        const header_to_loop = try allocator.alloc(u32, n_blocks);
        defer allocator.free(header_to_loop);
        @memset(header_to_loop, none);

        var worklist: std.ArrayListUnmanaged(u32) = .empty;
        defer worklist.deinit(allocator);

        var tmp_cfg = CfgAnalysis{
            .allocator = allocator,
            .n_blocks = n_blocks,
            .root = root,
            .idom = idom,
            .succ_off = succ_off,
            .succ_v = succ_v,
            .pred_off = pred_off,
            .pred_v = pred_v,
            .loops = &.{},
            .inv_origin = &.{},
        };

        for (arcs.items) |a| {
            if (a.from >= n_blocks or a.to >= n_blocks) continue;
            if (!tmp_cfg.dominates(a.to, a.from)) continue;
            const header = a.to;
            const loop_idx = blk: {
                if (header_to_loop[header] != none) break :blk header_to_loop[header];
                const mask = try allocator.alloc(bool, n_blocks);
                @memset(mask, false);
                mask[header] = true;
                const idx: u32 = @intCast(loops_list.items.len);
                try loops_list.append(allocator, .{
                    .header = header,
                    .preheader = none,
                    .body_mask = mask,
                    .body_count = 1,
                });
                header_to_loop[header] = idx;
                break :blk idx;
            };
            const loop = &loops_list.items[loop_idx];
            if (!loop.body_mask[a.from]) {
                loop.body_mask[a.from] = true;
                loop.body_count += 1;
                worklist.clearRetainingCapacity();
                try worklist.append(allocator, a.from);
                while (worklist.items.len != 0) {
                    const cur = worklist.pop().?;
                    for (pred_v[pred_off[cur]..pred_off[cur + 1]]) |p| {
                        if (p < n_blocks and !loop.body_mask[p]) {
                            loop.body_mask[p] = true;
                            loop.body_count += 1;
                            try worklist.append(allocator, p);
                        }
                    }
                }
            }
        }

        // Compute unique dominating preheader for each natural loop.
        for (loops_list.items) |*loop| {
            if (has_exceptional_entry[loop.header]) {
                loop.preheader = none;
                continue;
            }
            var outside_pred: u32 = none;
            var outside_count: u32 = 0;
            for (pred_v[pred_off[loop.header]..pred_off[loop.header + 1]]) |p| {
                if (p < n_blocks and loop.body_mask[p]) continue;
                if (outside_count == 0) {
                    outside_pred = p;
                    outside_count = 1;
                } else if (outside_pred != p) {
                    outside_count += 1;
                }
            }
            if (outside_count == 1 and outside_pred < n_blocks and tmp_cfg.dominates(outside_pred, loop.header)) {
                loop.preheader = outside_pred;
            } else {
                loop.preheader = none;
            }
        }

        // Sort loops innermost-to-outermost (smallest body first; ties broken by
        // deeper dominator depth, then deterministic header id).
        const SortCtx = struct {
            cfg: *const CfgAnalysis,
            fn lessThan(ctx: @This(), a: NaturalLoop, b: NaturalLoop) bool {
                if (a.body_count != b.body_count) return a.body_count < b.body_count;
                const da = ctx.cfg.domDepth(a.header);
                const db = ctx.cfg.domDepth(b.header);
                if (da != db) return da > db;
                return a.header < b.header;
            }
        };
        std.mem.sort(NaturalLoop, loops_list.items, SortCtx{ .cfg = &tmp_cfg }, SortCtx.lessThan);

        tmp_cfg.loops = try loops_list.toOwnedSlice(allocator);
        errdefer {
            for (tmp_cfg.loops) |l| allocator.free(l.body_mask);
            allocator.free(tmp_cfg.loops);
        }

        // Compute monotone fixed-point invariant-phi origins across arbitrary loop nests.
        const n_nodes = plan.graph.nodes.len;
        const inv_origin = try allocator.alloc(optimizer.ValueId, n_nodes);
        errdefer allocator.free(inv_origin);
        for (0..n_nodes) |i| inv_origin[i] = @intCast(i);

        const in_edge_off = try allocator.alloc(usize, n_blocks + 1);
        defer allocator.free(in_edge_off);
        @memset(in_edge_off, 0);
        for (plan.graph.edges) |e| {
            if (e.to < n_blocks) in_edge_off[e.to + 1] += 1;
        }
        for (1..n_blocks + 1) |i| in_edge_off[i] += in_edge_off[i - 1];
        const in_edges = try allocator.alloc(u32, in_edge_off[n_blocks]);
        defer allocator.free(in_edges);
        const cur_in = try allocator.dupe(usize, in_edge_off[0..n_blocks]);
        defer allocator.free(cur_in);
        for (plan.graph.edges, 0..) |e, ei| {
            if (e.to < n_blocks) {
                in_edges[cur_in[e.to]] = @intCast(ei);
                cur_in[e.to] += 1;
            }
        }

        const blk_node_off = try allocator.alloc(usize, n_blocks + 1);
        defer allocator.free(blk_node_off);
        @memset(blk_node_off, 0);
        for (plan.graph.nodes) |node| {
            if (node.kind == .block_argument and node.block < n_blocks) blk_node_off[node.block + 1] += 1;
        }
        for (1..n_blocks + 1) |i| blk_node_off[i] += blk_node_off[i - 1];
        const blk_phis = try allocator.alloc(optimizer.ValueId, blk_node_off[n_blocks]);
        defer allocator.free(blk_phis);
        const cur_bp = try allocator.dupe(usize, blk_node_off[0..n_blocks]);
        defer allocator.free(cur_bp);
        for (plan.graph.nodes) |node| {
            if (node.kind == .block_argument and node.block < n_blocks) {
                blk_phis[cur_bp[node.block]] = node.id;
                cur_bp[node.block] += 1;
            }
        }

        var origin_changed = true;
        var origin_iter: usize = 0;
        while (origin_changed and origin_iter < 16) : (origin_iter += 1) {
            origin_changed = false;
            for (rpo.items[1..]) |b| {
                if (b >= n_blocks or has_exceptional_entry[b]) continue;
                const edges_to_b = in_edges[in_edge_off[b]..in_edge_off[b + 1]];
                if (edges_to_b.len == 0) continue;
                for (blk_phis[blk_node_off[b]..blk_node_off[b + 1]], 0..) |id, slot| {
                    var entry_origin: ?optimizer.ValueId = null;
                    var ok = true;
                    for (edges_to_b) |ei| {
                        const e = plan.graph.edges[ei];
                        if (slot >= e.argument_count) {
                            ok = false;
                            break;
                        }
                        const src = plan.graph.edge_arguments[e.first_argument + slot];
                        const src_orig = inv_origin[src];
                        if (e.from != none and e.from < n_blocks and tmp_cfg.dominates(b, e.from)) {
                            if (src_orig != id and src_orig != inv_origin[id]) {
                                ok = false;
                                break;
                            }
                        } else {
                            if (entry_origin) |eo| {
                                if (eo != src_orig) {
                                    ok = false;
                                    break;
                                }
                            } else {
                                entry_origin = src_orig;
                            }
                        }
                    }
                    if (ok) {
                        if (entry_origin) |eo| {
                            if (inv_origin[id] != eo) {
                                inv_origin[id] = eo;
                                origin_changed = true;
                            }
                        }
                    }
                }
            }
        }

        tmp_cfg.inv_origin = inv_origin;
        return tmp_cfg;
    }
};

fn isLeaf(kind: optimizer.ValueKind) bool {
    return switch (kind) {
        .argument, .frame_slot, .constant, .undefined, .null, .true, .false => true,
        else => false,
    };
}

fn isPureHoistableBinary(kind: optimizer.ValueKind) bool {
    return switch (kind) {
        .add, .sub, .mul, .div, .mod, .lt, .le, .gt, .ge, .eq, .neq, .eq_strict, .neq_strict => true,
        else => false,
    };
}

fn isLengthPropertyRead(node: optimizer.ValueNode, chunk: *const bc.Chunk) bool {
    if (node.kind != .get_prop) return false;
    if (node.immediate >= chunk.names.items.len) return false;
    return std.mem.eql(u8, chunk.names.items[@intCast(node.immediate)], "length");
}

fn constantSafeInt(nodes: []const optimizer.ValueNode, id: optimizer.ValueId) ?i64 {
    if (id >= nodes.len) return null;
    const node = nodes[id];
    if (node.kind != .constant) return null;
    const rv = RuntimeValue.fromRawBits(node.immediate);
    if (rv.kind() != .number) return null;
    const f = rv.asNum();
    if (std.math.isNan(f) or std.math.isInf(f)) return null;
    if (@trunc(f) != f) return null;
    if (f < -@as(f64, @floatFromInt(max_safe_int)) or f > @as(f64, @floatFromInt(max_safe_int))) return null;
    return @intFromFloat(f);
}

fn singlePredArg(graph: *const optimizer.ValueGraph, phi_id: optimizer.ValueId) ?optimizer.ValueId {
    const node = graph.nodes[phi_id];
    if (node.kind != .block_argument) return null;
    const slot = graph.blockArgumentOrdinal(phi_id) orelse return null;
    var src: ?optimizer.ValueId = null;
    for (graph.edges) |edge| {
        if (edge.to != node.block or slot >= edge.argument_count) continue;
        const arg = graph.edge_arguments[edge.first_argument + slot];
        if (src) |prev| {
            if (prev != arg) return null;
        } else {
            src = arg;
        }
    }
    return src;
}

fn resolveSinglePredChain(graph: *const optimizer.ValueGraph, start: optimizer.ValueId) optimizer.ValueId {
    var cur = start;
    var hops: usize = 0;
    while (hops < 32 and cur < graph.nodes.len) : (hops += 1) {
        if (graph.nodes[cur].kind != .block_argument) break;
        const next = singlePredArg(graph, cur) orelse break;
        if (next == cur) break;
        cur = next;
    }
    return cur;
}

fn isVerifiedCountedIv(bce: *const bounds_check.BoundsCheckPlan, graph: *const optimizer.ValueGraph, id: optimizer.ValueId) bool {
    const resolved = resolveSinglePredChain(graph, id);
    for (bce.induction_vars) |iv| {
        if (iv.phi_id == resolved) return true;
    }
    return false;
}

fn isProvenNonManagedOperand(
    rep: *const representation.RepresentationPlan,
    bce: *const bounds_check.BoundsCheckPlan,
    plan: *const optimizer.Plan,
    id: optimizer.ValueId,
) bool {
    if (id >= plan.graph.nodes.len) return false;
    if (!rep.entryAt(id).repr.needsGcRoot()) return true;
    return isVerifiedCountedIv(bce, &plan.graph, id);
}

/// True iff `node` is a binary arithmetic/comparison operation guaranteed not
/// to invoke user-observable `valueOf`/`toString`, throw, allocate, or mutate
/// heap state (either directly `!may_have_effect` or proven non-managed
/// primitive operands by `representation` / `bounds_check`).
fn isNodeProvenPureBinary(
    rep: *const representation.RepresentationPlan,
    bce: *const bounds_check.BoundsCheckPlan,
    plan: *const optimizer.Plan,
    node: optimizer.ValueNode,
) bool {
    if (!isPureHoistableBinary(node.kind)) return false;
    if (!node.may_have_effect) return true;
    return isProvenNonManagedOperand(rep, bce, plan, node.lhs) and
        isProvenNonManagedOperand(rep, bce, plan, node.rhs);
}

/// Fail-closed loop effect barrier check: any call, construct, store, property
/// mutation, unknown effect, non-`length` property read, or binary op with a
/// boxed/potentially-object operand taints the loop against hoisting effectful
/// invariant guards.
fn loopHasEffectBarrier(
    plan: *const optimizer.Plan,
    chunk: *const bc.Chunk,
    rep: *const representation.RepresentationPlan,
    bce: *const bounds_check.BoundsCheckPlan,
    loop: *const NaturalLoop,
    target_receiver: optimizer.ValueId,
) bool {
    for (plan.graph.exceptional_targets) |et| {
        if (loop.contains(et.block)) return true;
    }
    for (plan.graph.nodes) |node| {
        if (node.block >= plan.blocks.len or !loop.contains(node.block)) continue;
        if (!node.may_have_effect) continue;
        switch (node.kind) {
            .get_prop => {
                // Only `.length` on the exact guarded receiver is barrier-free;
                // `.length` on any other receiver may run an arbitrary getter.
                if (!isLengthPropertyRead(node, chunk) or node.lhs != target_receiver) return true;
            },
            .get_index => {
                // Only guarded index reads on the exact guarded receiver with a
                // proven non-managed index avoid Proxy/ToPropertyKey barriers.
                if (node.lhs != target_receiver or !isProvenNonManagedOperand(rep, bce, plan, node.rhs))
                    return true;
            },
            .add, .sub, .mul, .div, .mod, .lt, .le, .gt, .ge, .eq, .neq, .eq_strict, .neq_strict => {
                // Allow binary ops whose operands are proven non-managed primitives OR
                // guarded `.length` loads on `target_receiver`.
                const lhs_ok = isProvenNonManagedOperand(rep, bce, plan, node.lhs) or
                    (node.lhs < plan.graph.nodes.len and isLengthPropertyRead(plan.graph.nodes[node.lhs], chunk) and plan.graph.nodes[node.lhs].lhs == target_receiver);
                const rhs_ok = isProvenNonManagedOperand(rep, bce, plan, node.rhs) or
                    (node.rhs < plan.graph.nodes.len and isLengthPropertyRead(plan.graph.nodes[node.rhs], chunk) and plan.graph.nodes[node.rhs].lhs == target_receiver);
                if (!lhs_ok or !rhs_ok) return true;
            },
            .not => {},
            else => return true,
        }
    }
    return false;
}

fn loopHasReceiverIndexRead(plan: *const optimizer.Plan, loop: *const NaturalLoop, target_receiver: optimizer.ValueId) bool {
    for (plan.graph.nodes) |node| {
        if (node.block >= plan.blocks.len or !loop.contains(node.block)) continue;
        if (node.kind == .get_index and node.lhs == target_receiver) return true;
    }
    return false;
}

fn isSafeHalfIntBase(entry: representation.ValueEntry) bool {
    const half = @divTrunc(max_safe_int, 2);
    return switch (entry.fact) {
        .int_range => |r| !r.may_be_neg_zero and r.min >= -half and r.max <= half,
        else => false,
    };
}

fn ivMayHitZero(iv: bounds_check.InductionVar) bool {
    if (iv.init_kind != .constant_int) return true;
    if (iv.init_const == 0) return true;
    if (iv.init_const < 0 and iv.step > 0) return true;
    if (iv.init_const > 0 and iv.step < 0) return true;
    return false;
}

fn ivExitBranchCmp(
    cfg: *const CfgAnalysis,
    plan: *const optimizer.Plan,
    chunk: *const bc.Chunk,
    loop: *const NaturalLoop,
    iv: bounds_check.InductionVar,
) ?struct {
    cmp: optimizer.ValueNode,
    other_id: optimizer.ValueId,
} {
    const nodes = plan.graph.nodes;
    for (plan.graph.branches) |br| {
        if (br.block >= plan.blocks.len or !loop.contains(br.block)) continue;
        const t_in = br.true_block < plan.blocks.len and loop.contains(br.true_block);
        const f_in = br.false_block < plan.blocks.len and loop.contains(br.false_block);
        if (t_in == f_in) continue; // must have one in-loop branch and one exit branch
        // The exit guard must dominate every loop latch so the loop cannot
        // iterate indefinitely while bypassing the bound check.
        var dominates_all_latches = true;
        for (plan.graph.edges) |e| {
            if (e.to == loop.header and e.from < cfg.n_blocks and loop.contains(e.from)) {
                if (!cfg.dominates(br.block, e.from)) {
                    dominates_all_latches = false;
                    break;
                }
            }
        }
        if (!dominates_all_latches) continue;
        if (br.condition >= nodes.len) continue;
        var stays_on_true = t_in;
        var pred = nodes[br.condition];
        if (pred.kind == .branch_predicate and pred.lhs < nodes.len) pred = nodes[pred.lhs];
        if (pred.kind == .not and pred.lhs < nodes.len) {
            pred = nodes[pred.lhs];
            stays_on_true = !stays_on_true;
        }
        switch (pred.kind) {
            .lt, .le, .gt, .ge, .eq, .neq, .eq_strict, .neq_strict => {},
            else => continue,
        }
        const l = resolveSinglePredChain(&plan.graph, pred.lhs);
        const r = resolveSinglePredChain(&plan.graph, pred.rhs);
        const iv_on_lhs = (l == iv.phi_id);
        const iv_on_rhs = (r == iv.phi_id);
        if (iv_on_lhs == iv_on_rhs) continue;
        const other_id = if (iv_on_lhs) r else l;
        if (other_id >= nodes.len) continue;
        // Require `other_id` to resolve to a loop-invariant origin (outside the
        // loop, including invariant header phis, or an invariant `.length` read),
        // otherwise a moving limit can prevent termination.
        const other_origin = cfg.inv_origin[other_id];
        const other_node = nodes[other_origin];
        const other_is_invariant = if (other_node.block == optimizer.Block.none or other_node.block >= plan.blocks.len or !loop.contains(other_node.block))
            true
        else if (isLengthPropertyRead(other_node, chunk) and other_node.lhs < nodes.len) blk: {
            const recv_origin = cfg.inv_origin[other_node.lhs];
            const recv_node = nodes[recv_origin];
            break :blk recv_node.block == optimizer.Block.none or recv_node.block >= plan.blocks.len or !loop.contains(recv_node.block);
        } else false;
        if (!other_is_invariant) continue;

        // Normalize operator to `iv <op> other` for the STAY-IN-LOOP condition.
        var op = pred.kind;
        if (iv_on_rhs) {
            op = switch (op) {
                .lt => .gt,
                .le => .ge,
                .gt => .lt,
                .ge => .le,
                else => op,
            };
        }
        const bound_const = constantSafeInt(nodes, other_id);
        if (!stays_on_true) {
            // In IEEE-754, negating an ordered comparison (`!(iv >= limit)`) is
            // true when `limit` is `NaN` (turning `while (!(i >= NaN))` into an
            // infinite loop). Only invert ordered ops when `other_id` is proven
            // non-NaN (a constant safe integer).
            switch (op) {
                .lt, .le, .gt, .ge => if (bound_const == null) continue,
                else => {},
            }
            op = switch (op) {
                .lt => .ge,
                .le => .gt,
                .gt => .le,
                .ge => .lt,
                .eq => .neq,
                .neq => .eq,
                .eq_strict => .neq_strict,
                .neq_strict => .eq_strict,
                else => continue,
            };
        }

        // Verify the stay-in-loop condition actually bounds `iv` in its step direction.
        const bounded = if (iv.step > 0) switch (op) {
            .lt, .le => true,
            .neq, .neq_strict => iv.step == 1 and iv.init_kind == .constant_int and bound_const != null and iv.init_const <= bound_const.?,
            else => false,
        } else if (iv.step < 0) switch (op) {
            .gt, .ge => true,
            .neq, .neq_strict => iv.step == -1 and iv.init_kind == .constant_int and bound_const != null and iv.init_const >= bound_const.?,
            else => false,
        } else false;
        if (!bounded) continue;

        return .{ .cmp = pred, .other_id = other_id };
    }
    return null;
}

fn ivHasLoopExitBound(cfg: *const CfgAnalysis, plan: *const optimizer.Plan, chunk: *const bc.Chunk, loop: *const NaturalLoop, iv: bounds_check.InductionVar) bool {
    return ivExitBranchCmp(cfg, plan, chunk, loop, iv) != null;
}

fn ivConstantBoundMagnitude(cfg: *const CfgAnalysis, plan: *const optimizer.Plan, chunk: *const bc.Chunk, loop: *const NaturalLoop, iv: bounds_check.InductionVar) ?i64 {
    if (iv.init_kind != .constant_int) return null;
    const hit = ivExitBranchCmp(cfg, plan, chunk, loop, iv) orelse return null;
    const bound = constantSafeInt(plan.graph.nodes, hit.other_id) orelse return null;
    const init_abs: i64 = if (iv.init_const < 0) -iv.init_const else iv.init_const;
    const bound_abs: i64 = if (bound < 0) -bound else bound;
    const step_abs: i64 = if (iv.step < 0) -@as(i64, iv.step) else @as(i64, iv.step);
    return std.math.add(i64, @max(init_abs, bound_abs), step_abs) catch null;
}

fn blockHasEarlierEffect(
    plan: *const optimizer.Plan,
    chunk: *const bc.Chunk,
    cfg: *const CfgAnalysis,
    loop: *const NaturalLoop,
    target_node: optimizer.ValueNode,
    cur_block: u32,
) bool {
    for (plan.graph.nodes) |earlier| {
        if (cur_block == target_node.block and earlier.id >= target_node.id) break;
        if (earlier.block != cur_block) continue;
        if (!earlier.may_have_effect) continue;
        if (isLengthPropertyRead(earlier, chunk) and earlier.lhs == target_node.lhs) continue;
        return true;
    }
    if (cur_block == loop.header) return false;
    // Also check any earlier loop block reachable from `loop.header` before `cur_block`
    // (on the first iteration, effects in those blocks execute before `cur_block`, #166).
    const n_blocks = cfg.n_blocks;
    for (plan.graph.nodes) |earlier| {
        if (earlier.block >= n_blocks or earlier.block == cur_block or !loop.contains(earlier.block)) continue;
        if (!earlier.may_have_effect) continue;
        if (isLengthPropertyRead(earlier, chunk) and earlier.lhs == target_node.lhs) continue;
        if (!cfg.dominates(cur_block, earlier.block)) return true;
    }
    return false;
}

/// Returns true iff `block` is inside `loop`, the loop has at least one exit
/// block, and `block` dominates EVERY exit block of `loop` (including blocks
/// with a `return`, uncaught `throw_op`, or an edge/exceptional-target leaving `loop`).
fn blockDominatesAllLoopExits(
    cfg: *const CfgAnalysis,
    plan: *const optimizer.Plan,
    loop: *const NaturalLoop,
    block: u32,
) bool {
    if (!loop.contains(block)) return false;
    var exit_count: u32 = 0;

    for (0..cfg.n_blocks) |bi| {
        const b: u32 = @intCast(bi);
        if (!loop.contains(b)) continue;
        var is_exit = false;
        for (cfg.succ_v[cfg.succ_off[b]..cfg.succ_off[b + 1]]) |succ| {
            if (!loop.contains(succ)) {
                is_exit = true;
                break;
            }
        }
        if (!is_exit) {
            for (plan.graph.returns) |ret| {
                if (ret.block == b) {
                    is_exit = true;
                    break;
                }
            }
        }
        if (!is_exit) {
            for (plan.graph.frame_states) |fs| {
                if (fs.block == b and fs.kind == .throw_) {
                    is_exit = true;
                    break;
                }
            }
        }
        if (is_exit) {
            exit_count += 1;
            if (!cfg.dominates(block, b)) return false;
        }
    }
    return exit_count > 0;
}

fn isAvailableAtBlock(
    plan: *const optimizer.Plan,
    cfg: *const CfgAnalysis,
    nodes: []const optimizer.ValueNode,
    effective_block: []const u32,
    loop: *const NaturalLoop,
    op: optimizer.ValueId,
    target_block: u32,
) bool {
    _ = plan;
    if (op == optimizer.ValueNode.none) return true;
    if (op >= nodes.len) return false;
    const resolved = cfg.inv_origin[op];
    if (resolved >= nodes.len) return false;
    if (isLeaf(nodes[resolved].kind)) return true;
    const op_block = effective_block[resolved];
    if (op_block >= cfg.n_blocks) return false;
    if (loop.contains(op_block)) return false;
    return cfg.dominates(op_block, target_block);
}

/// Analyze `plan` and produce a verified LICM + affine IV strength-reduction plan.
pub fn analyze(plan: *const optimizer.Plan, chunk: *const bc.Chunk, allocator: std.mem.Allocator) std.mem.Allocator.Error!LicmPlan {
    const nodes = plan.graph.nodes;
    const n_blocks = plan.blocks.len;
    if (n_blocks == 0 or nodes.len == 0) {
        return .{
            .allocator = allocator,
            .hoisted_nodes = try allocator.alloc(HoistedNode, 0),
            .strength_reductions = try allocator.alloc(AffineStrengthReduction, 0),
            .stats = .{},
        };
    }

    var cfg = try CfgAnalysis.init(plan, allocator);
    defer cfg.deinit();

    var rep = try representation.analyze(plan, allocator);
    defer rep.deinit();

    var bce = try bounds_check.analyze(plan, chunk, allocator);
    defer bce.deinit();

    const effective_block = try allocator.alloc(u32, nodes.len);
    defer allocator.free(effective_block);
    for (nodes, 0..) |n, i| effective_block[i] = n.block;

    const hoist_slot = try allocator.alloc(u32, nodes.len);
    defer allocator.free(hoist_slot);
    @memset(hoist_slot, optimizer.ValueNode.none);

    var hoisted: std.ArrayListUnmanaged(HoistedNode) = .empty;
    errdefer hoisted.deinit(allocator);

    var stats: Stats = .{};
    stats.loops_analyzed = @intCast(cfg.loops.len);

    // Process loops innermost-to-outermost so inner invariants can hoist out of
    // enclosing outer loops too.
    for (cfg.loops) |*loop| {
        if (loop.preheader == optimizer.Block.none) {
            stats.loops_without_preheader += 1;
            continue;
        }
        stats.loops_with_preheader += 1;
        var loop_tainted = false;
        // Quick check whether the loop has an unconditional barrier (independent
        // of receiver) for accurate `loops_tainted` stats.
        if (loopHasEffectBarrier(plan, chunk, &rep, &bce, loop, optimizer.ValueNode.none)) {
            loop_tainted = true;
        }

        var changed = true;
        while (changed) {
            changed = false;
            for (nodes, 0..) |node, idx| {
                const id: optimizer.ValueId = @intCast(idx);
                const cur_block = effective_block[id];
                if (cur_block >= n_blocks or !loop.contains(cur_block)) continue;

                const hoist_kind: HoistKind = if (isPureHoistableBinary(node.kind) and
                    isNodeProvenPureBinary(&rep, &bce, plan, node))
                    .pure_op
                else if (isLengthPropertyRead(node, chunk) and
                    plan.blocks[loop.preheader].successor_count == 1 and
                    !loopHasEffectBarrier(plan, chunk, &rep, &bce, loop, node.lhs) and
                    blockDominatesAllLoopExits(&cfg, plan, loop, cur_block) and
                    !blockHasEarlierEffect(plan, chunk, &cfg, loop, node, cur_block))
                    .invariant_length_guard
                else
                    continue;

                if (hoist_kind == .invariant_length_guard) loop_tainted = false;

                // All operands must be leaves or available at `loop.preheader`.
                if (!isAvailableAtBlock(plan, &cfg, nodes, effective_block, loop, node.lhs, loop.preheader)) continue;
                if (!isAvailableAtBlock(plan, &cfg, nodes, effective_block, loop, node.rhs, loop.preheader)) continue;
                if (!isAvailableAtBlock(plan, &cfg, nodes, effective_block, loop, node.third, loop.preheader)) continue;

                effective_block[id] = loop.preheader;
                changed = true;

                if (hoist_slot[id] != optimizer.ValueNode.none) {
                    const entry = &hoisted.items[hoist_slot[id]];
                    entry.loop_header = loop.header;
                    entry.target_preheader = loop.preheader;
                    entry.hoist_depth +|= 1;
                    if (entry.hoist_depth == 2) stats.multi_level_hoists += 1;
                } else {
                    hoist_slot[id] = @intCast(hoisted.items.len);
                    try hoisted.append(allocator, .{
                        .node_id = id,
                        .kind = hoist_kind,
                        .original_block = node.block,
                        .loop_header = loop.header,
                        .target_preheader = loop.preheader,
                        .hoist_depth = 1,
                        .guards = if (hoist_kind == .invariant_length_guard) .{
                            .clean_prototype = true,
                            .no_detach_or_resize = true,
                            .is_array_or_typed_array = true,
                            .packed_elements_or_typed = loopHasReceiverIndexRead(plan, loop, node.lhs),
                        } else .{},
                    });
                    switch (hoist_kind) {
                        .pure_op => stats.pure_ops_hoisted += 1,
                        .invariant_length_guard => stats.invariant_guards_hoisted += 1,
                    }
                }
            }
        }
        if (loop_tainted) stats.loops_tainted += 1;
    }

    // Affine induction-variable strength reduction (`iv * stride (+ base)`).
    var reductions: std.ArrayListUnmanaged(AffineStrengthReduction) = .empty;
    errdefer reductions.deinit(allocator);

    for (bce.induction_vars) |iv| {
        if (iv.step == 0) continue;
        const loop = cfg.findLoop(iv.header) orelse continue;
        if (loop.preheader == optimizer.Block.none) continue;

        for (nodes, 0..) |mul_node, mul_idx| {
            const mul_id: optimizer.ValueId = @intCast(mul_idx);
            if (mul_node.kind != .mul or !isNodeProvenPureBinary(&rep, &bce, plan, mul_node)) continue;
            if (mul_node.block >= n_blocks or !loop.contains(mul_node.block)) continue;
            // Skip if `mul_node` was already hoisted out of the loop.
            if (!loop.contains(effective_block[mul_id])) continue;

            const mul_lhs = resolveSinglePredChain(&plan.graph, mul_node.lhs);
            const mul_rhs = resolveSinglePredChain(&plan.graph, mul_node.rhs);
            const lhs_is_iv = mul_lhs == iv.phi_id;
            const rhs_is_iv = mul_rhs == iv.phi_id;
            if (!lhs_is_iv and !rhs_is_iv) continue;
            if (lhs_is_iv and rhs_is_iv) continue; // `iv * iv` is quadratic, not affine

            const stride_id = if (lhs_is_iv) mul_rhs else mul_lhs;
            const stride = constantSafeInt(nodes, stride_id) orelse continue;
            if (stride == 0 or stride > max_strength_reduction_stride or stride < -max_strength_reduction_stride) continue;
            // Reject negative stride whenever `iv` can reach `0`, because `0 * negative_stride`
            // produces `-0.0` in IEEE-754 whereas an integer-stepped recurrence loses `-0.0`.
            if (stride < 0 and ivMayHitZero(iv)) continue;
            // Reject loops with no exit bound on `iv` to prevent IEEE-754 precision stall at 2^53 (#165).
            if (!ivHasLoopExitBound(&cfg, plan, chunk, loop, iv)) continue;

            const raw_delta = std.math.mul(i64, @as(i64, iv.step), stride) catch continue;
            if (raw_delta > max_safe_int or raw_delta < -max_safe_int) continue;
            const abs_stride: i64 = if (stride < 0) -stride else stride;
            const const_bound_mag = ivConstantBoundMagnitude(&cfg, plan, chunk, loop, iv);

            const init_mul_const: ?i64 = if (iv.init_kind == .constant_int) blk: {
                const prod = std.math.mul(i64, iv.init_const, stride) catch continue;
                if (prod > max_safe_int or prod < -max_safe_int) continue;
                break :blk prod;
            } else null;

            // Check if any pure `add`/`sub` inside `loop` fuses this `mul_id` with an invariant `base`.
            var fused_any = false;
            const fused_max_iv = @divTrunc(@divTrunc(max_safe_int, 2), abs_stride);
            for (nodes, 0..) |use_node, use_idx| {
                const use_id: optimizer.ValueId = @intCast(use_idx);
                if (!isNodeProvenPureBinary(&rep, &bce, plan, use_node)) continue;
                if (use_node.block >= n_blocks or !loop.contains(use_node.block)) continue;
                if (use_node.kind != .add and use_node.kind != .sub) continue;

                const u_lhs = resolveSinglePredChain(&plan.graph, use_node.lhs);
                const u_rhs = resolveSinglePredChain(&plan.graph, use_node.rhs);
                var base_id: optimizer.ValueId = optimizer.ValueNode.none;
                var negated_mul = false;
                var negated_base = false;
                if (use_node.kind == .add) {
                    if (u_lhs == mul_id and isAvailableAtBlock(plan, &cfg, nodes, effective_block, loop, u_rhs, loop.preheader)) {
                        base_id = u_rhs;
                    } else if (u_rhs == mul_id and isAvailableAtBlock(plan, &cfg, nodes, effective_block, loop, u_lhs, loop.preheader)) {
                        base_id = u_lhs;
                    }
                } else if (use_node.kind == .sub) {
                    if (u_lhs == mul_id and isAvailableAtBlock(plan, &cfg, nodes, effective_block, loop, u_rhs, loop.preheader)) {
                        base_id = u_rhs;
                        negated_base = true;
                    } else if (u_rhs == mul_id and isAvailableAtBlock(plan, &cfg, nodes, effective_block, loop, u_lhs, loop.preheader)) {
                        base_id = u_lhs;
                        negated_mul = true;
                    }
                }
                if (base_id == optimizer.ValueNode.none) continue;
                if (fused_max_iv <= 0) continue;
                if (const_bound_mag) |mag| {
                    if (mag > fused_max_iv) continue;
                }

                const delta = if (negated_mul) -raw_delta else raw_delta;
                const base_is_safe_int = isSafeHalfIntBase(rep.entryAt(base_id));
                try reductions.append(allocator, .{
                    .target_node = use_id,
                    .mul_node = mul_id,
                    .base_node = base_id,
                    .negated_mul = negated_mul,
                    .negated_base = negated_base,
                    .loop_header = loop.header,
                    .target_preheader = loop.preheader,
                    .iv_phi = iv.phi_id,
                    .iv_step = iv.step,
                    .stride = stride,
                    .delta_per_iter = delta,
                    .init_mul_const = init_mul_const,
                    .requires_safe_int_base_guard = !base_is_safe_int,
                    .requires_trip_count_safe_int_guard = const_bound_mag == null,
                    .max_safe_iv_magnitude = fused_max_iv,
                });
                stats.affine_strength_reductions += 1;
                fused_any = true;
            }

            if (!fused_any) {
                const mul_max_iv = @divTrunc(max_safe_int, abs_stride);
                if (mul_max_iv <= 0) continue;
                if (const_bound_mag) |mag| {
                    if (mag > mul_max_iv) continue;
                }
                try reductions.append(allocator, .{
                    .target_node = mul_id,
                    .mul_node = mul_id,
                    .base_node = optimizer.ValueNode.none,
                    .negated_mul = false,
                    .loop_header = loop.header,
                    .target_preheader = loop.preheader,
                    .iv_phi = iv.phi_id,
                    .iv_step = iv.step,
                    .stride = stride,
                    .delta_per_iter = raw_delta,
                    .init_mul_const = init_mul_const,
                    .requires_trip_count_safe_int_guard = const_bound_mag == null,
                    .max_safe_iv_magnitude = mul_max_iv,
                });
                stats.affine_strength_reductions += 1;
            }
        }
    }

    return .{
        .allocator = allocator,
        .hoisted_nodes = try hoisted.toOwnedSlice(allocator),
        .strength_reductions = try reductions.toOwnedSlice(allocator),
        .stats = stats,
    };
}

// ---- Tests ------------------------------------------------------------------

fn emitStorePop(chunk: *bc.Chunk, slot: u32) !void {
    _ = try chunk.emit(.store_local, slot);
    _ = try chunk.emit(.pop, 0);
}

test "licm: hoists multi-step pure loop-invariant chain to unique dominating preheader (#1240)" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var chunk = bc.Chunk.init(arena.allocator());
    chunk.param_count = 3; // 0: n, 1: a, 2: b
    chunk.local_count = 7; // 3: i, 4: sum, 5: pa, 6: pb
    const c0 = try chunk.addConst(RuntimeValue.num(0));
    const c1 = try chunk.addConst(RuntimeValue.num(1));
    const c2 = try chunk.addConst(RuntimeValue.num(2));
    const c7 = try chunk.addConst(RuntimeValue.num(7));

    // Preheader (block 0)
    _ = try chunk.emit(.load_const, c0);
    try emitStorePop(&chunk, 3); // i = 0
    _ = try chunk.emit(.load_const, c0);
    try emitStorePop(&chunk, 4); // sum = 0
    _ = try chunk.emit(.load_local, 1);
    _ = try chunk.emit(.load_const, c1);
    _ = try chunk.emit(.sub, 0); // pa = a - 1 (known numeric primitive!)
    try emitStorePop(&chunk, 5);
    _ = try chunk.emit(.load_local, 2);
    _ = try chunk.emit(.load_const, c2);
    _ = try chunk.emit(.sub, 0); // pb = b - 2 (known numeric primitive!)
    try emitStorePop(&chunk, 6);

    // Loop header
    const hdr_pc = chunk.code.items.len;
    _ = try chunk.emit(.load_local, 3);
    _ = try chunk.emit(.load_local, 0);
    _ = try chunk.emit(.lt, 0);
    const exit_jmp = try chunk.emit(.jump_if_false, 0);

    // Loop body: c = pa * pb; d = c + 7; sum = sum + d; i = i + 1;
    _ = try chunk.emit(.load_local, 4);
    _ = try chunk.emit(.load_local, 5);
    _ = try chunk.emit(.load_local, 6);
    _ = try chunk.emit(.mul, 0); // pure loop-invariant!
    _ = try chunk.emit(.load_const, c7);
    _ = try chunk.emit(.add, 0); // pure loop-invariant chain!
    _ = try chunk.emit(.add, 0); // sum + d
    try emitStorePop(&chunk, 4);
    _ = try chunk.emit(.load_local, 3);
    _ = try chunk.emit(.load_const, c1);
    _ = try chunk.emit(.add, 0);
    try emitStorePop(&chunk, 3);
    _ = try chunk.emit(.jump, @intCast(hdr_pc));

    chunk.patchToHere(exit_jmp);
    _ = try chunk.emit(.load_local, 4);
    _ = try chunk.emit(.ret, 0);

    var plan = try optimizer.build(&chunk, allocator);
    defer plan.deinit();
    try plan.verifyForTesting(.function);

    var licm = try analyze(&plan, &chunk, allocator);
    defer licm.deinit();
    try licm.verify(&plan, &chunk);

    try std.testing.expectEqual(@as(u32, 1), licm.stats.loops_analyzed);
    try std.testing.expectEqual(@as(u32, 1), licm.stats.loops_with_preheader);
    // Both `pa * pb` and `(pa * pb) + 7` must hoist out to block 0!
    try std.testing.expect(licm.stats.pure_ops_hoisted >= 2);
    for (licm.hoisted_nodes) |h| {
        try std.testing.expectEqual(@as(u32, 0), h.target_preheader);
    }
}

test "licm: hoists pure invariant across nested loops to outermost preheader (#1240)" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    // Outer loop i = 0..n, inner loop j = 0..m, inner body computes `pa * pb` (invariant in BOTH loops!).
    var chunk = bc.Chunk.init(arena.allocator());
    chunk.param_count = 4; // 0: n, 1: m, 2: a, 3: b
    chunk.local_count = 9; // 4: i, 5: j, 6: sum, 7: pa, 8: pb
    const c0 = try chunk.addConst(RuntimeValue.num(0));
    const c1 = try chunk.addConst(RuntimeValue.num(1));

    // Outer preheader (block 0)
    _ = try chunk.emit(.load_const, c0);
    try emitStorePop(&chunk, 4); // i = 0
    _ = try chunk.emit(.load_const, c0);
    try emitStorePop(&chunk, 6); // sum = 0
    _ = try chunk.emit(.load_local, 2);
    _ = try chunk.emit(.load_const, c1);
    _ = try chunk.emit(.sub, 0);
    try emitStorePop(&chunk, 7); // pa
    _ = try chunk.emit(.load_local, 3);
    _ = try chunk.emit(.load_const, c1);
    _ = try chunk.emit(.sub, 0);
    try emitStorePop(&chunk, 8); // pb

    // Outer header
    const outer_hdr = chunk.code.items.len;
    _ = try chunk.emit(.load_local, 4);
    _ = try chunk.emit(.load_local, 0);
    _ = try chunk.emit(.lt, 0);
    const outer_exit = try chunk.emit(.jump_if_false, 0);

    // Inner preheader: j = 0
    _ = try chunk.emit(.load_const, c0);
    try emitStorePop(&chunk, 5);

    // Inner header
    const inner_hdr = chunk.code.items.len;
    _ = try chunk.emit(.load_local, 5);
    _ = try chunk.emit(.load_local, 1);
    _ = try chunk.emit(.lt, 0);
    const inner_exit = try chunk.emit(.jump_if_false, 0);

    // Inner body: sum = sum + (pa * pb); j = j + 1;
    _ = try chunk.emit(.load_local, 6);
    _ = try chunk.emit(.load_local, 7);
    _ = try chunk.emit(.load_local, 8);
    _ = try chunk.emit(.mul, 0);
    _ = try chunk.emit(.add, 0);
    try emitStorePop(&chunk, 6);
    _ = try chunk.emit(.load_local, 5);
    _ = try chunk.emit(.load_const, c1);
    _ = try chunk.emit(.add, 0);
    try emitStorePop(&chunk, 5);
    _ = try chunk.emit(.jump, @intCast(inner_hdr));

    // Outer latch: i = i + 1;
    chunk.patchToHere(inner_exit);
    _ = try chunk.emit(.load_local, 4);
    _ = try chunk.emit(.load_const, c1);
    _ = try chunk.emit(.add, 0);
    try emitStorePop(&chunk, 4);
    _ = try chunk.emit(.jump, @intCast(outer_hdr));

    chunk.patchToHere(outer_exit);
    _ = try chunk.emit(.load_local, 6);
    _ = try chunk.emit(.ret, 0);

    var plan = try optimizer.build(&chunk, allocator);
    defer plan.deinit();
    try plan.verifyForTesting(.function);

    var licm = try analyze(&plan, &chunk, allocator);
    defer licm.deinit();
    try licm.verify(&plan, &chunk);

    try std.testing.expectEqual(@as(u32, 2), licm.stats.loops_analyzed);
    try std.testing.expectEqual(@as(u32, 2), licm.stats.loops_with_preheader);
    try std.testing.expect(licm.stats.multi_level_hoists >= 1);
    var found_depth_2 = false;
    for (licm.hoisted_nodes) |h| {
        if (h.hoist_depth >= 2 and h.target_preheader == 0) found_depth_2 = true;
    }
    try std.testing.expect(found_depth_2);
}

test "licm: hoists exit-dominating invariant .length guard in clean loop and rejects tainted or non-exit-dominating loops (#1240)" {
    const allocator = std.testing.allocator;

    // Case 1: Clean loop where `arr.length` is read in the loop header (dominates exit!).
    {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        var chunk = bc.Chunk.init(arena.allocator());
        chunk.param_count = 1; // 0: arr
        chunk.local_count = 3; // 1: i, 2: sum
        const c0 = try chunk.addConst(RuntimeValue.num(0));
        const c1 = try chunk.addConst(RuntimeValue.num(1));
        const length_name = try chunk.addName("length");

        _ = try chunk.emit(.load_const, c0);
        try emitStorePop(&chunk, 1);
        _ = try chunk.emit(.load_const, c0);
        try emitStorePop(&chunk, 2);

        const hdr = chunk.code.items.len;
        _ = try chunk.emit(.load_local, 1);
        _ = try chunk.emit(.load_local, 0);
        _ = try chunk.emit(.get_prop, length_name);
        _ = try chunk.emit(.lt, 0);
        const exit_jmp = try chunk.emit(.jump_if_false, 0);

        _ = try chunk.emit(.load_local, 2);
        _ = try chunk.emit(.load_local, 1);
        _ = try chunk.emit(.add, 0);
        try emitStorePop(&chunk, 2);
        _ = try chunk.emit(.load_local, 1);
        _ = try chunk.emit(.load_const, c1);
        _ = try chunk.emit(.add, 0);
        try emitStorePop(&chunk, 1);
        _ = try chunk.emit(.jump, @intCast(hdr));

        chunk.patchToHere(exit_jmp);
        _ = try chunk.emit(.load_local, 2);
        _ = try chunk.emit(.ret, 0);

        var plan = try optimizer.build(&chunk, allocator);
        defer plan.deinit();
        try plan.verifyForTesting(.function);

        var licm = try analyze(&plan, &chunk, allocator);
        defer licm.deinit();
        try licm.verify(&plan, &chunk);

        try std.testing.expectEqual(@as(u32, 0), licm.stats.loops_tainted);
        try std.testing.expectEqual(@as(u32, 1), licm.stats.invariant_guards_hoisted);
        try std.testing.expectEqual(HoistKind.invariant_length_guard, licm.hoisted_nodes[0].kind);
        try std.testing.expect(licm.hoisted_nodes[0].guards.clean_prototype);
        try std.testing.expect(licm.hoisted_nodes[0].guards.no_detach_or_resize);
    }

    // Case 2: Tainted loop (contains a `call`) MUST NOT hoist `arr.length`!
    {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        var chunk = bc.Chunk.init(arena.allocator());
        chunk.param_count = 2; // 0: arr, 1: fn
        chunk.local_count = 3; // 2: i
        const c0 = try chunk.addConst(RuntimeValue.num(0));
        const c1 = try chunk.addConst(RuntimeValue.num(1));
        const length_name = try chunk.addName("length");

        _ = try chunk.emit(.load_const, c0);
        try emitStorePop(&chunk, 2);

        const hdr = chunk.code.items.len;
        _ = try chunk.emit(.load_local, 2);
        _ = try chunk.emit(.load_local, 0);
        _ = try chunk.emit(.get_prop, length_name);
        _ = try chunk.emit(.lt, 0);
        const exit_jmp = try chunk.emit(.jump_if_false, 0);

        _ = try chunk.emit(.load_local, 1);
        _ = try chunk.emit(.call, 0); // effect barrier!
        _ = try chunk.emit(.pop, 0);
        _ = try chunk.emit(.load_local, 2);
        _ = try chunk.emit(.load_const, c1);
        _ = try chunk.emit(.add, 0);
        try emitStorePop(&chunk, 2);
        _ = try chunk.emit(.jump, @intCast(hdr));

        chunk.patchToHere(exit_jmp);
        _ = try chunk.emit(.load_local, 2);
        _ = try chunk.emit(.ret, 0);

        var plan = try optimizer.build(&chunk, allocator);
        defer plan.deinit();
        try plan.verifyForTesting(.function);

        var licm = try analyze(&plan, &chunk, allocator);
        defer licm.deinit();
        try licm.verify(&plan, &chunk);

        try std.testing.expectEqual(@as(u32, 1), licm.stats.loops_tainted);
        try std.testing.expectEqual(@as(u32, 0), licm.stats.invariant_guards_hoisted);
    }

    // Case 3: Non-exit-dominating `arr.length` inside conditional branch MUST NOT hoist speculatively!
    {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        var chunk = bc.Chunk.init(arena.allocator());
        chunk.param_count = 3; // 0: n, 1: cond, 2: arr
        chunk.local_count = 5; // 3: i, 4: acc
        const c0 = try chunk.addConst(RuntimeValue.num(0));
        const c1 = try chunk.addConst(RuntimeValue.num(1));
        const length_name = try chunk.addName("length");

        _ = try chunk.emit(.load_const, c0);
        try emitStorePop(&chunk, 3);
        _ = try chunk.emit(.load_const, c0);
        try emitStorePop(&chunk, 4);

        const hdr = chunk.code.items.len;
        _ = try chunk.emit(.load_local, 3);
        _ = try chunk.emit(.load_local, 0);
        _ = try chunk.emit(.lt, 0);
        const exit_jmp = try chunk.emit(.jump_if_false, 0);

        // Only read arr.length when cond is truthy (does NOT dominate header exit!).
        _ = try chunk.emit(.load_local, 1);
        const skip_len = try chunk.emit(.jump_if_false, 0);
        _ = try chunk.emit(.load_local, 2);
        _ = try chunk.emit(.get_prop, length_name);
        try emitStorePop(&chunk, 4);
        chunk.patchToHere(skip_len);

        _ = try chunk.emit(.load_local, 3);
        _ = try chunk.emit(.load_const, c1);
        _ = try chunk.emit(.add, 0);
        try emitStorePop(&chunk, 3);
        _ = try chunk.emit(.jump, @intCast(hdr));

        chunk.patchToHere(exit_jmp);
        _ = try chunk.emit(.load_local, 4);
        _ = try chunk.emit(.ret, 0);

        var plan = try optimizer.build(&chunk, allocator);
        defer plan.deinit();
        try plan.verifyForTesting(.function);

        var licm = try analyze(&plan, &chunk, allocator);
        defer licm.deinit();
        try licm.verify(&plan, &chunk);

        try std.testing.expectEqual(@as(u32, 0), licm.stats.invariant_guards_hoisted);
    }
}

test "licm: recognizes affine IV strength reduction (iv * 8 + base) and verifies delta (#1240)" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var chunk = bc.Chunk.init(arena.allocator());
    chunk.param_count = 2; // 0: n, 1: rawBase
    chunk.local_count = 5; // 2: base, 3: i, 4: sum
    const c0 = try chunk.addConst(RuntimeValue.num(0));
    const c2 = try chunk.addConst(RuntimeValue.num(2));
    const c8 = try chunk.addConst(RuntimeValue.num(8));

    _ = try chunk.emit(.load_local, 1);
    _ = try chunk.emit(.load_const, c0);
    _ = try chunk.emit(.sub, 0);
    try emitStorePop(&chunk, 2); // base
    _ = try chunk.emit(.load_const, c0);
    try emitStorePop(&chunk, 3); // i = 0
    _ = try chunk.emit(.load_const, c0);
    try emitStorePop(&chunk, 4); // sum = 0

    const hdr = chunk.code.items.len;
    _ = try chunk.emit(.load_local, 3);
    _ = try chunk.emit(.load_local, 0);
    _ = try chunk.emit(.lt, 0);
    const exit_jmp = try chunk.emit(.jump_if_false, 0);

    _ = try chunk.emit(.load_local, 4);
    _ = try chunk.emit(.load_local, 3);
    _ = try chunk.emit(.load_const, c8);
    _ = try chunk.emit(.mul, 0); // i * 8
    _ = try chunk.emit(.load_local, 2);
    _ = try chunk.emit(.add, 0); // (i * 8) + base
    _ = try chunk.emit(.add, 0); // sum + ...
    try emitStorePop(&chunk, 4);

    _ = try chunk.emit(.load_local, 3);
    _ = try chunk.emit(.load_const, c2);
    _ = try chunk.emit(.add, 0);
    try emitStorePop(&chunk, 3);
    _ = try chunk.emit(.jump, @intCast(hdr));

    chunk.patchToHere(exit_jmp);
    _ = try chunk.emit(.load_local, 4);
    _ = try chunk.emit(.ret, 0);

    var plan = try optimizer.build(&chunk, allocator);
    defer plan.deinit();
    try plan.verifyForTesting(.function);

    var licm = try analyze(&plan, &chunk, allocator);
    defer licm.deinit();
    try licm.verify(&plan, &chunk);

    try std.testing.expectEqual(@as(u32, 1), licm.stats.affine_strength_reductions);
    const sr = licm.strength_reductions[0];
    try std.testing.expectEqual(@as(i32, 2), sr.iv_step);
    try std.testing.expectEqual(@as(i64, 8), sr.stride);
    try std.testing.expectEqual(@as(i64, 16), sr.delta_per_iter);
    try std.testing.expectEqual(@as(?i64, 0), sr.init_mul_const);
    try std.testing.expect(sr.base_node != optimizer.ValueNode.none);
    try std.testing.expect(!sr.negated_mul);
    try std.testing.expectEqual(@as(u32, 0), sr.target_preheader);
}

test "licm: fails closed when loop header has multiple outside entries (no unique preheader) (#1240)" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    // if (cond) { i = 0; } else { i = 1; } while (i < n) { sum += pa * pb; i += 1; }
    // Loop header has TWO outside predecessors -> no unique preheader -> fails closed!
    var chunk = bc.Chunk.init(arena.allocator());
    chunk.param_count = 4; // 0: cond, 1: n, 2: a, 3: b
    chunk.local_count = 8; // 4: i, 5: sum, 6: pa, 7: pb
    const c0 = try chunk.addConst(RuntimeValue.num(0));
    const c1 = try chunk.addConst(RuntimeValue.num(1));

    _ = try chunk.emit(.load_const, c0);
    try emitStorePop(&chunk, 5);
    _ = try chunk.emit(.load_local, 2);
    _ = try chunk.emit(.load_const, c1);
    _ = try chunk.emit(.sub, 0);
    try emitStorePop(&chunk, 6);
    _ = try chunk.emit(.load_local, 3);
    _ = try chunk.emit(.load_const, c1);
    _ = try chunk.emit(.sub, 0);
    try emitStorePop(&chunk, 7);

    _ = try chunk.emit(.load_local, 0);
    const else_jmp = try chunk.emit(.jump_if_false, 0);
    _ = try chunk.emit(.load_const, c0);
    try emitStorePop(&chunk, 4);
    const to_hdr = try chunk.emit(.jump, 0);
    chunk.patchToHere(else_jmp);
    _ = try chunk.emit(.load_const, c1);
    try emitStorePop(&chunk, 4);

    chunk.patchToHere(to_hdr);
    const hdr = chunk.code.items.len;
    _ = try chunk.emit(.load_local, 4);
    _ = try chunk.emit(.load_local, 1);
    _ = try chunk.emit(.lt, 0);
    const exit_jmp = try chunk.emit(.jump_if_false, 0);

    _ = try chunk.emit(.load_local, 5);
    _ = try chunk.emit(.load_local, 6);
    _ = try chunk.emit(.load_local, 7);
    _ = try chunk.emit(.mul, 0);
    _ = try chunk.emit(.add, 0);
    try emitStorePop(&chunk, 5);
    _ = try chunk.emit(.load_local, 4);
    _ = try chunk.emit(.load_const, c1);
    _ = try chunk.emit(.add, 0);
    try emitStorePop(&chunk, 4);
    _ = try chunk.emit(.jump, @intCast(hdr));

    chunk.patchToHere(exit_jmp);
    _ = try chunk.emit(.load_local, 5);
    _ = try chunk.emit(.ret, 0);

    var plan = try optimizer.build(&chunk, allocator);
    defer plan.deinit();
    try plan.verifyForTesting(.function);

    var licm = try analyze(&plan, &chunk, allocator);
    defer licm.deinit();
    try licm.verify(&plan, &chunk);

    try std.testing.expectEqual(@as(u32, 1), licm.stats.loops_analyzed);
    try std.testing.expectEqual(@as(u32, 1), licm.stats.loops_without_preheader);
    try std.testing.expectEqual(@as(u32, 0), licm.stats.totalHoisted());
}

test "licm: verifier catches tampered preheader, tampered delta, and missing guards (#1240)" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var chunk = bc.Chunk.init(arena.allocator());
    chunk.param_count = 1; // 0: arr
    chunk.local_count = 3; // 1: i, 2: sum
    const c0 = try chunk.addConst(RuntimeValue.num(0));
    const c1 = try chunk.addConst(RuntimeValue.num(1));
    const c4 = try chunk.addConst(RuntimeValue.num(4));
    const length_name = try chunk.addName("length");

    _ = try chunk.emit(.load_const, c0);
    try emitStorePop(&chunk, 1);
    _ = try chunk.emit(.load_const, c0);
    try emitStorePop(&chunk, 2);

    const hdr = chunk.code.items.len;
    _ = try chunk.emit(.load_local, 1);
    _ = try chunk.emit(.load_local, 0);
    _ = try chunk.emit(.get_prop, length_name);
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
    _ = try chunk.emit(.ret, 0);

    var plan = try optimizer.build(&chunk, allocator);
    defer plan.deinit();
    var licm = try analyze(&plan, &chunk, allocator);
    defer licm.deinit();
    try licm.verify(&plan, &chunk);
    try std.testing.expect(licm.hoisted_nodes.len >= 1);
    try std.testing.expect(licm.strength_reductions.len >= 1);

    // Tamper 1: strip clean_prototype guard on hoisted length read.
    const saved_guards = licm.hoisted_nodes[0].guards;
    licm.hoisted_nodes[0].guards.clean_prototype = false;
    try std.testing.expectError(error.HoistedAcrossEffectBarrier, licm.verify(&plan, &chunk));
    licm.hoisted_nodes[0].guards = saved_guards;

    // Tamper 2: point target_preheader at the loop header itself.
    const saved_pre = licm.hoisted_nodes[0].target_preheader;
    licm.hoisted_nodes[0].target_preheader = licm.hoisted_nodes[0].loop_header;
    try std.testing.expectError(error.PreheaderNotDominatingOrigin, licm.verify(&plan, &chunk));
    licm.hoisted_nodes[0].target_preheader = saved_pre;

    // Tamper 3: corrupt affine strength-reduction delta.
    const saved_delta = licm.strength_reductions[0].delta_per_iter;
    licm.strength_reductions[0].delta_per_iter = saved_delta + 1;
    try std.testing.expectError(error.InvalidStrengthReduction, licm.verify(&plan, &chunk));
    licm.strength_reductions[0].delta_per_iter = saved_delta;

    // Clean again.
    try licm.verify(&plan, &chunk);
}
