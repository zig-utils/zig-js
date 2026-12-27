//! Counted-loop induction variable analysis, loop-effect taint checks, and
//! bounds-check elimination planning over verified `optimizer.Plan` SSA graphs
//! (#472 / #469 / #461 / #1237).
//!
//! No-workaround soundness guarantees:
//! - Every eliminated `get_index` / `set_index` bounds check must be dominated
//!   by a natural loop header whose body contains NO user-observable side
//!   effects (calls, constructors, property stores, `in`/`instanceof`, global
//!   writes, iterators, etc.) that could mutate `.length` or detach/resize an
//!   underlying buffer.
//! - Every eliminated access carries explicit `GuardFlags` (`packed_elements_or_typed`,
//!   `clean_prototype`, `no_detach_or_resize`, and `hoisted_limit_le_length` when
//!   bounded by an invariant external limit or constant) so codegen must emit
//!   the exact versioned loop-preheader guards before skipping per-iteration checks.
//! - Countdown loops (`i = arr.length - 1; i >= 0; i--`), ascending loops
//!   (`i = 0; i < arr.length; i++`), invariant-limit loops (`i < n`), and
//!   unit-stride vectorization eligibility (`stride == +1` or `-1`) are all
//!   independently re-checked by `BoundsCheckPlan.verify(plan, chunk)`.

const std = @import("std");
const optimizer = @import("optimizer.zig");
const bc = @import("../bytecode.zig");
const RuntimeValue = @import("../value.zig").Value;

pub const EliminationStatus = enum(u8) {
    /// Bounds check could not be proven redundant; codegen must keep full check.
    unproven = 0,
    /// `0 <= iv < arr.length` proven directly from IV entry + step + header guard.
    eliminated_by_iv_length_guard = 1,
    /// `0 <= iv < limit` proven for loop-invariant `limit`; codegen hoists one
    /// preheader `limit <= arr.length` guard to remove N per-iteration checks.
    eliminated_by_hoisted_limit_guard = 2,
    /// `0 <= iv < K` proven for positive integer constant `K`; codegen hoists
    /// one preheader `K <= arr.length` guard.
    eliminated_by_constant_bound = 3,

    pub fn isEliminated(self: EliminationStatus) bool {
        return self != .unproven;
    }
};

pub const GuardFlags = packed struct(u8) {
    /// Receiver must be a dense packed Array (no holes) or a TypedArray.
    packed_elements_or_typed: bool = false,
    /// `Array.prototype` / `Object.prototype` indexed-element watchpoint must be clean.
    clean_prototype: bool = false,
    /// Backing buffer must not be detached or resizable/shrunk across the loop.
    no_detach_or_resize: bool = false,
    /// Preheader must check `hoisted_limit` is a primitive number with
    /// `0 <= hoisted_limit <= arr.length` (or `constant_limit <= arr.length`).
    hoisted_limit_le_length: bool = false,
    /// Elements read into arithmetic/coercion operations must be proven
    /// primitives (e.g., TypedArray or unboxed-number dense Array) so
    /// `valueOf()` cannot shrink `.length` mid-loop (#164).
    primitive_elements_or_typed: bool = false,
    _reserved: u3 = 0,
};

pub const AccessKind = enum(u8) {
    read = 0,
    write = 1,
};

pub const AccessPlan = struct {
    node_id: optimizer.ValueId,
    kind: AccessKind,
    receiver: optimizer.ValueId,
    index: optimizer.ValueId,
    status: EliminationStatus = .unproven,
    loop_header: u32 = optimizer.Block.none,
    iv_node: optimizer.ValueId = optimizer.ValueNode.none,
    hoisted_limit_node: optimizer.ValueId = optimizer.ValueNode.none,
    constant_upper_bound: i64 = 0,
    guards: GuardFlags = .{},
    /// Non-null (`+1` or `-1`) when the access is contiguous unit-stride and
    /// safe for backend SIMD vectorization under #472.
    vectorizable_stride: ?i32 = null,
};

pub const InductionVar = struct {
    header: u32,
    phi_id: optimizer.ValueId,
    step: i32,
    init_kind: InitKind,
    init_const: i64 = 0,
    /// When `init_kind == .length_minus_one`, identifies the canonical receiver `arr`.
    init_length_receiver: optimizer.ValueId = optimizer.ValueNode.none,

    pub const InitKind = enum(u8) {
        constant_int = 0,
        length_minus_one = 1,
    };
};

pub const Stats = struct {
    loops_analyzed: u32 = 0,
    loops_tainted: u32 = 0,
    induction_vars_found: u32 = 0,
    total_index_accesses: u32 = 0,
    eliminated_by_length_guard: u32 = 0,
    eliminated_by_hoisted_limit: u32 = 0,
    eliminated_by_constant_bound: u32 = 0,
    vectorizable_unit_stride_accesses: u32 = 0,

    pub fn totalEliminated(self: Stats) u32 {
        return self.eliminated_by_length_guard + self.eliminated_by_hoisted_limit + self.eliminated_by_constant_bound;
    }
};

pub const VerifyError = error{
    InvalidAccessNode,
    MissingLoopHeader,
    MissingIvNode,
    LoopNotDominatingAccess,
    EliminatedInTaintedLoop,
    MissingRequiredGuards,
    InvalidHoistedLimit,
    InvalidVectorStride,
};

pub const BoundsCheckPlan = struct {
    allocator: std.mem.Allocator,
    accesses: []AccessPlan,
    induction_vars: []InductionVar,
    stats: Stats,

    pub fn deinit(self: *BoundsCheckPlan) void {
        self.allocator.free(self.accesses);
        self.allocator.free(self.induction_vars);
        self.* = undefined;
    }

    pub fn accessFor(self: *const BoundsCheckPlan, node_id: optimizer.ValueId) ?AccessPlan {
        for (self.accesses) |a| {
            if (a.node_id == node_id) return a;
        }
        return null;
    }

    /// Independent fail-closed soundness verifier over `plan` and `chunk`.
    pub fn verify(self: *const BoundsCheckPlan, plan: *const optimizer.Plan, chunk: *const bc.Chunk) (VerifyError || std.mem.Allocator.Error)!void {
        const graph = &plan.graph;
        const n_blocks = plan.blocks.len;
        var dom_ctx = try DomContext.build(plan, self.allocator);
        defer dom_ctx.deinit(self.allocator);

        for (self.accesses) |acc| {
            if (acc.node_id >= graph.nodes.len) return error.InvalidAccessNode;
            const node = graph.nodes[acc.node_id];
            const expected_kind: optimizer.ValueKind = if (acc.kind == .read) .get_index else .set_index;
            if (node.kind != expected_kind) return error.InvalidAccessNode;

            if (!acc.status.isEliminated()) {
                if (acc.vectorizable_stride != null) return error.InvalidVectorStride;
                continue;
            }

            if (acc.loop_header >= n_blocks) return error.MissingLoopHeader;
            if (acc.iv_node >= graph.nodes.len or graph.nodes[acc.iv_node].kind != .block_argument or
                graph.nodes[acc.iv_node].block != acc.loop_header)
                return error.MissingIvNode;
            if (node.block >= n_blocks or !dom_ctx.dominates(acc.loop_header, node.block))
                return error.LoopNotDominatingAccess;

            // Every eliminated access MUST declare core array/typed-array guards.
            if (!acc.guards.packed_elements_or_typed or
                !acc.guards.clean_prototype or
                !acc.guards.no_detach_or_resize)
                return error.MissingRequiredGuards;

            switch (acc.status) {
                .unproven => unreachable,
                .eliminated_by_iv_length_guard => {},
                .eliminated_by_hoisted_limit_guard => {
                    if (!acc.guards.hoisted_limit_le_length or acc.hoisted_limit_node >= graph.nodes.len)
                        return error.InvalidHoistedLimit;
                },
                .eliminated_by_constant_bound => {
                    if (!acc.guards.hoisted_limit_le_length or acc.constant_upper_bound <= 0)
                        return error.InvalidHoistedLimit;
                },
            }

            if (acc.vectorizable_stride) |stride| {
                if (stride != 1 and stride != -1) return error.InvalidVectorStride;
            }

            // Reject loop headers that are also exception-handler targets (an
            // exceptional edge can enter the loop header with an unverified IV).
            if (isExceptionalTarget(graph, acc.loop_header)) return error.EliminatedInTaintedLoop;

            // Independently confirm the loop body contains no tainting or unsafe effect nodes
            // before checking discovered induction variables (tainted loops abort before IV discovery).
            const members = try collectLoopMembers(&dom_ctx, plan, acc.loop_header, self.allocator);
            defer self.allocator.free(members);
            if (!members[node.block]) return error.LoopNotDominatingAccess;
            const body_entry_block = headerBodyEntryBlock(plan, members, acc.loop_header) orelse
                return error.LoopNotDominatingAccess;
            if (!dom_ctx.dominates(body_entry_block, node.block))
                return error.LoopNotDominatingAccess;
            for (graph.nodes) |n| {
                if (n.block < n_blocks and members[n.block] and nodeTaintsLoop(n.kind)) {
                    return error.EliminatedInTaintedLoop;
                }
            }

            // Confirm `acc.iv_node` is a discovered induction variable of `acc.loop_header`.
            var found_iv: ?InductionVar = null;
            for (self.induction_vars) |iv| {
                if (iv.header == acc.loop_header and iv.phi_id == acc.iv_node) {
                    found_iv = iv;
                    break;
                }
            }
            const verified_iv = found_iv orelse return error.MissingIvNode;
            if (acc.vectorizable_stride) |stride| {
                if (verified_iv.step != stride) return error.InvalidVectorStride;
            }
            const recv_canon = resolveAlias(plan, members, acc.loop_header, acc.receiver);
            const hdr_guard = extractHeaderGuard(plan, members, acc.loop_header, &.{verified_iv});
            const guarded_limit: optimizer.ValueId = switch (acc.status) {
                .eliminated_by_hoisted_limit_guard => resolveAlias(plan, members, acc.loop_header, acc.hoisted_limit_node),
                .eliminated_by_constant_bound => if (hdr_guard) |g|
                    if (g.kind == .lt_limit) resolveAlias(plan, members, acc.loop_header, g.limit_node) else optimizer.ValueNode.none
                else
                    optimizer.ValueNode.none,
                .eliminated_by_iv_length_guard => blk: {
                    const g = hdr_guard orelse return error.EliminatedInTaintedLoop;
                    if (g.kind == .lt_limit) {
                        const len_recv = lengthReceiverOf(plan, chunk, members, acc.loop_header, g.limit_node) orelse
                            return error.EliminatedInTaintedLoop;
                        if (len_recv != recv_canon) return error.EliminatedInTaintedLoop;
                        const lim_canon = resolveAlias(plan, members, acc.loop_header, g.limit_node);
                        if (try hasPreLoopEffectBarrier(plan, chunk, &dom_ctx, members, acc.loop_header, recv_canon, lim_canon, self.allocator))
                            return error.EliminatedInTaintedLoop;
                    }
                    break :blk optimizer.ValueNode.none;
                },
                .unproven => unreachable,
            };
            if (loopHasUnsafeAccessEffects(plan, chunk, &dom_ctx, body_entry_block, members, acc.loop_header, recv_canon, acc.iv_node, guarded_limit)) {
                return error.EliminatedInTaintedLoop;
            }
        }
    }
};

fn isExceptionalTarget(graph: *const optimizer.ValueGraph, block: u32) bool {
    for (graph.exceptional_targets) |et| {
        if (et.target == block) return true;
    }
    return false;
}

fn headerBodyEntryBlock(plan: *const optimizer.Plan, members: []const bool, header: u32) ?u32 {
    for (plan.graph.branches) |br| {
        if (br.block != header) continue;
        const t_in = br.true_block < members.len and members[br.true_block];
        const f_in = br.false_block < members.len and members[br.false_block];
        if (t_in and !f_in) return br.true_block;
        if (f_in and !t_in) return br.false_block;
    }
    return null;
}

/// Returns true if executing `kind` inside a loop could mutate an array's
/// `.length`, detach/resize a buffer, or invoke arbitrary JS getters/proxies.
fn nodeTaintsLoop(kind: optimizer.ValueKind) bool {
    return switch (kind) {
        .call,
        .call_eval,
        .call_method,
        .call_spread,
        .call_eval_spread,
        .call_with_this,
        .call_with_this_spread,
        .construct,
        .construct_spread,
        .set_prop,
        .store_var,
        .store_capture,
        .store_binding_ref,
        .load_var,
        .load_var_or_undef,
        .load_binding_ref,
        .array_append,
        .array_append_hole,
        .enum_keys,
        .enum_next,
        .def_var,
        .def_lex,
        .init_declarations,
        .copy_annex_b,
        .in_op,
        .instance_of,
        .private_in,
        .array_spread,
        .iter_of,
        .iter_of_record,
        .iter_step,
        .iter_close,
        .iter_close_completion,
        .eval_class,
        .prepare_class_heritage,
        .to_string,
        .to_property_key,
        .init_proto,
        .init_getter,
        .init_setter,
        .init_spread,
        .init_prop_computed,
        .interpreter_value,
        => true,
        else => false,
    };
}

fn isSafeLoopBinaryOperandDepth(
    plan: *const optimizer.Plan,
    chunk: *const bc.Chunk,
    dom: *const DomContext,
    body_entry_block: u32,
    members: []const bool,
    header: u32,
    recv_canon: optimizer.ValueId,
    iv_phi: optimizer.ValueId,
    guarded_limit: optimizer.ValueId,
    id: optimizer.ValueId,
    visiting_phis: []const optimizer.ValueId,
    depth: u8,
) bool {
    if (id == optimizer.ValueNode.none or id >= plan.graph.nodes.len) return true;
    const canon = resolveAlias(plan, members, header, id);
    if (canon == iv_phi) return true;
    if (guarded_limit != optimizer.ValueNode.none and canon == guarded_limit) return true;
    for (visiting_phis) |active_phi| {
        if (active_phi == canon) return true;
    }
    if (depth >= 8) return false;
    const n = plan.graph.nodes[canon];
    return switch (n.kind) {
        .constant, .undefined, .null, .true, .false => true,
        .block_argument => blk: {
            // Only accept a loop-internal phi when every non-self incoming edge
            // value is recursively proven primitive/safe (e.g. numeric accumulator
            // `sum = 0; sum = ((sum + arr[i]) + (i * stride + base)) + (base * inv)`).
            // Coinductively assume `canon` is safe while checking its incoming edges
            // so arbitrary-depth pure arithmetic backedges terminate cleanly.
            if (n.block >= members.len or !members[n.block]) break :blk false;
            if (visiting_phis.len >= 4) break :blk false;
            var next_visiting: [4]optimizer.ValueId = undefined;
            @memcpy(next_visiting[0..visiting_phis.len], visiting_phis);
            next_visiting[visiting_phis.len] = canon;
            const next_slice = next_visiting[0 .. visiting_phis.len + 1];
            const slot = plan.graph.blockArgumentOrdinal(canon) orelse break :blk false;
            var saw_edge = false;
            for (plan.graph.edges) |e| {
                if (e.to != n.block) continue;
                if (slot >= e.argument_count) break :blk false;
                saw_edge = true;
                const src = plan.graph.edge_arguments[e.first_argument + slot];
                const src_canon = resolveAlias(plan, members, header, src);
                if (src_canon == canon) continue;
                if (!isSafeLoopBinaryOperandDepth(plan, chunk, dom, body_entry_block, members, header, recv_canon, iv_phi, guarded_limit, src_canon, next_slice, depth + 1))
                    break :blk false;
            }
            break :blk saw_edge;
        },
        .get_prop => isLengthPropNode(chunk, n) and resolveAlias(plan, members, header, n.lhs) == recv_canon,
        .get_index => blk: {
            if (resolveAlias(plan, members, header, n.lhs) != recv_canon) break :blk false;
            const idx = resolveAlias(plan, members, header, n.rhs);
            if (idx == iv_phi) break :blk dom.dominates(body_entry_block, n.block);
            // Constant index `k` is only safe when proven `< guarded_limit` (#164).
            const k = exactSafeIntOfNode(plan.graph.nodes[idx]) orelse break :blk false;
            if (k < 0) break :blk false;
            if (guarded_limit >= plan.graph.nodes.len) break :blk false;
            const lim = exactSafeIntOfNode(plan.graph.nodes[guarded_limit]) orelse break :blk false;
            break :blk k < lim;
        },
        .add, .sub, .mul, .div, .mod, .pow, .lt, .le, .gt, .ge, .eq, .neq, .eq_strict, .neq_strict, .bit_and, .bit_or, .bit_xor, .shl, .shr, .ushr => if (n.block < members.len and !members[n.block])
            // Computed outside the loop: any ToPrimitive side effects on its
            // inputs happened before loop entry, and its result is a JS primitive
            // (Number/BigInt/String/Boolean) that cannot invoke `valueOf()` inside
            // the loop.
            true
        else
            isSafeLoopBinaryOperandDepth(plan, chunk, dom, body_entry_block, members, header, recv_canon, iv_phi, guarded_limit, n.lhs, visiting_phis, depth + 1) and
                isSafeLoopBinaryOperandDepth(plan, chunk, dom, body_entry_block, members, header, recv_canon, iv_phi, guarded_limit, n.rhs, visiting_phis, depth + 1),
        .not, .neg, .pos, .inc, .dec, .bit_not => if (n.block < members.len and !members[n.block])
            true
        else
            isSafeLoopBinaryOperandDepth(plan, chunk, dom, body_entry_block, members, header, recv_canon, iv_phi, guarded_limit, n.lhs, visiting_phis, depth + 1),
        else => false,
    };
}

fn isSafeLoopBinaryOperand(
    plan: *const optimizer.Plan,
    chunk: *const bc.Chunk,
    dom: *const DomContext,
    body_entry_block: u32,
    members: []const bool,
    header: u32,
    recv_canon: optimizer.ValueId,
    iv_phi: optimizer.ValueId,
    guarded_limit: optimizer.ValueId,
    id: optimizer.ValueId,
) bool {
    return isSafeLoopBinaryOperandDepth(plan, chunk, dom, body_entry_block, members, header, recv_canon, iv_phi, guarded_limit, id, &.{}, 0);
}

fn isLengthPropNode(chunk: *const bc.Chunk, node: optimizer.ValueNode) bool {
    if (node.kind != .get_prop or node.immediate >= chunk.names.items.len) return false;
    return std.mem.eql(u8, chunk.names.items[@intCast(node.immediate)], "length");
}

fn loopHasUnsafeAccessEffects(
    plan: *const optimizer.Plan,
    chunk: *const bc.Chunk,
    dom: *const DomContext,
    body_entry_block: u32,
    members: []const bool,
    header: u32,
    recv_canon: optimizer.ValueId,
    iv_phi: optimizer.ValueId,
    guarded_limit: optimizer.ValueId,
) bool {
    const nodes = plan.graph.nodes;
    for (nodes) |node| {
        if (node.block >= members.len or !members[node.block]) continue;
        if (!node.may_have_effect) continue;
        switch (node.kind) {
            .get_prop => {
                if (!isLengthPropNode(chunk, node)) return true;
                if (resolveAlias(plan, members, header, node.lhs) != recv_canon) return true;
            },
            .get_index => {
                if (resolveAlias(plan, members, header, node.lhs) != recv_canon) return true;
                const idx = resolveAlias(plan, members, header, node.rhs);
                if (idx == iv_phi) {
                    // An `iv_phi`-indexed access in the header before the IV guard
                    // runs with out-of-bounds `i == arr.length` on the final iteration.
                    if (!dom.dominates(body_entry_block, node.block)) return true;
                } else {
                    const k = exactSafeIntOfNode(nodes[idx]) orelse return true;
                    if (k < 0) return true;
                    // Reject unbounded constant indices not proven `< guarded_limit` (#164).
                    if (guarded_limit >= nodes.len) return true;
                    const lim = exactSafeIntOfNode(nodes[guarded_limit]) orelse return true;
                    if (k >= lim) return true;
                }
            },
            .set_index => {
                // Only guarded `iv_phi` writes dominated by `body_entry_block` with
                // a proven primitive/safe RHS value are safe (header writes execute
                // with `i == arr.length`, arbitrary constants grow `.length`, and
                // an object RHS on a TypedArray can run `valueOf()` to detach!).
                if (resolveAlias(plan, members, header, node.lhs) != recv_canon) return true;
                const idx = resolveAlias(plan, members, header, node.rhs);
                if (idx != iv_phi) return true;
                if (!dom.dominates(body_entry_block, node.block)) return true;
                if (!isSafeLoopBinaryOperand(plan, chunk, dom, body_entry_block, members, header, recv_canon, iv_phi, guarded_limit, node.third)) return true;
            },
            .add, .sub, .mul, .div, .mod, .pow, .lt, .le, .gt, .ge, .eq, .neq, .neg, .pos, .inc, .dec, .bit_not, .bit_and, .bit_or, .bit_xor, .shl, .shr, .ushr => {
                if (!isSafeLoopBinaryOperand(plan, chunk, dom, body_entry_block, members, header, recv_canon, iv_phi, guarded_limit, node.lhs)) return true;
                if (!isSafeLoopBinaryOperand(plan, chunk, dom, body_entry_block, members, header, recv_canon, iv_phi, guarded_limit, node.rhs)) return true;
            },
            else => return true,
        }
    }
    return false;
}

/// Returns true when a `.length` snapshot loaded outside the loop may be
/// invalidated by an intervening effect barrier along ANY CFG path from
/// `len_node` to `header` (e.g. `const len = arr.length; if (c) shrink(arr); for (...)`).
fn hasPreLoopEffectBarrier(
    plan: *const optimizer.Plan,
    chunk: *const bc.Chunk,
    dom: *const DomContext,
    members: []const bool,
    header: u32,
    recv_canon: optimizer.ValueId,
    len_node_id: optimizer.ValueId,
    allocator: std.mem.Allocator,
) std.mem.Allocator.Error!bool {
    if (len_node_id >= plan.graph.nodes.len) return true;
    const len_node = plan.graph.nodes[len_node_id];
    const n_blocks = members.len;
    if (len_node.block >= n_blocks) return true;
    if (members[len_node.block]) return false;
    if (!dom.dominates(len_node.block, header)) return true;

    // Compute exact set of non-loop blocks lying on any path from `len_node.block`
    // to `header`: `fwd[b] and bwd[b]`.
    const fwd = try allocator.alloc(bool, n_blocks);
    defer allocator.free(fwd);
    @memset(fwd, false);
    const bwd = try allocator.alloc(bool, n_blocks);
    defer allocator.free(bwd);
    @memset(bwd, false);
    var work: std.ArrayListUnmanaged(u32) = .empty;
    defer work.deinit(allocator);

    fwd[len_node.block] = true;
    try work.append(allocator, len_node.block);
    while (work.pop()) |b| {
        if (b == header) continue;
        for (plan.graph.edges) |e| {
            if (e.from == b and e.to < n_blocks and !fwd[e.to] and (!members[e.to] or e.to == header)) {
                fwd[e.to] = true;
                try work.append(allocator, e.to);
            }
        }
        for (plan.graph.exceptional_targets) |et| {
            if (et.block == b and et.target < n_blocks and !fwd[et.target] and (!members[et.target] or et.target == header)) {
                fwd[et.target] = true;
                try work.append(allocator, et.target);
            }
        }
    }

    bwd[header] = true;
    try work.append(allocator, header);
    while (work.pop()) |b| {
        if (b == len_node.block) continue;
        for (plan.graph.edges) |e| {
            if (e.to == b and e.from < n_blocks and !bwd[e.from] and !members[e.from]) {
                bwd[e.from] = true;
                try work.append(allocator, e.from);
            }
        }
        for (plan.graph.exceptional_targets) |et| {
            if (et.target == b and et.block < n_blocks and !bwd[et.block] and !members[et.block]) {
                bwd[et.block] = true;
                try work.append(allocator, et.block);
            }
        }
    }

    for (plan.graph.nodes) |n| {
        if (n.block >= n_blocks or members[n.block] or n.block == header) continue;
        const on_path = if (n.block == len_node.block)
            n.id > len_node.id
        else
            fwd[n.block] and bwd[n.block];
        if (!on_path) continue;
        if (nodeTaintsLoop(n.kind)) return true;
        if (!n.may_have_effect) continue;
        if (isLengthPropNode(chunk, n) and resolveAlias(plan, members, header, n.lhs) == recv_canon) continue;
        if (n.kind == .dec) {
            if (resolveAlias(plan, members, header, n.lhs) == len_node_id) continue;
        } else if (n.kind == .sub) {
            if (resolveAlias(plan, members, header, n.lhs) == len_node_id) {
                const rhs_safe = n.rhs < plan.graph.nodes.len and switch (plan.graph.nodes[n.rhs].kind) {
                    .constant, .undefined, .null, .true, .false => true,
                    .get_prop => isLengthPropNode(chunk, plan.graph.nodes[n.rhs]) and
                        resolveAlias(plan, members, header, plan.graph.nodes[n.rhs].lhs) == recv_canon,
                    else => false,
                };
                if (rhs_safe) continue;
            }
        }
        return true;
    }
    return false;
}

const DomContext = struct {
    n_blocks: usize,
    root: u32,
    idom: []u32,
    rank: []u32,
    pred_off: []usize,
    pred_v: []u32,
    is_loop_header: []bool,

    fn deinit(self: *DomContext, allocator: std.mem.Allocator) void {
        allocator.free(self.idom);
        allocator.free(self.rank);
        allocator.free(self.pred_off);
        allocator.free(self.pred_v);
        allocator.free(self.is_loop_header);
    }

    fn dominates(self: *const DomContext, a: u32, b: u32) bool {
        var cur = b;
        while (cur != self.root and cur != optimizer.Block.none) {
            if (cur == a) return true;
            cur = self.idom[cur];
        }
        return false;
    }

    fn build(plan: *const optimizer.Plan, allocator: std.mem.Allocator) std.mem.Allocator.Error!DomContext {
        const graph = &plan.graph;
        const n_blocks = plan.blocks.len;
        const none = optimizer.Block.none;
        const root: u32 = @intCast(n_blocks);
        const vcount = n_blocks + 1;

        const Arc = struct { from: u32, to: u32 };
        var arcs: std.ArrayListUnmanaged(Arc) = .empty;
        defer arcs.deinit(allocator);
        for (graph.edges) |edge| {
            const from = if (edge.from == none) root else edge.from;
            try arcs.append(allocator, .{ .from = from, .to = edge.to });
        }
        for (graph.exceptional_targets) |t| {
            try arcs.append(allocator, .{ .from = t.block, .to = t.target });
        }

        const succ_off = try allocator.alloc(usize, vcount + 1);
        defer allocator.free(succ_off);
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
        defer allocator.free(succ_v);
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
        errdefer allocator.free(rank);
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

        const is_loop_header = try allocator.alloc(bool, n_blocks);
        errdefer allocator.free(is_loop_header);
        @memset(is_loop_header, false);
        var ctx = DomContext{
            .n_blocks = n_blocks,
            .root = root,
            .idom = idom,
            .rank = rank,
            .pred_off = pred_off,
            .pred_v = pred_v,
            .is_loop_header = is_loop_header,
        };
        for (arcs.items) |a| {
            if (a.from < n_blocks and a.to < n_blocks and ctx.dominates(a.to, a.from)) {
                is_loop_header[a.to] = true;
            }
        }
        return ctx;
    }
};

fn collectLoopMembers(
    dom: *const DomContext,
    plan: *const optimizer.Plan,
    header: u32,
    allocator: std.mem.Allocator,
) std.mem.Allocator.Error![]bool {
    const members = try allocator.alloc(bool, dom.n_blocks);
    errdefer allocator.free(members);
    @memset(members, false);
    members[header] = true;

    var work: std.ArrayListUnmanaged(u32) = .empty;
    defer work.deinit(allocator);
    for (plan.graph.edges) |edge| {
        if (edge.to == header and edge.from < dom.n_blocks and dom.dominates(header, edge.from)) {
            if (!members[edge.from]) {
                members[edge.from] = true;
                try work.append(allocator, edge.from);
            }
        }
    }
    while (work.items.len > 0) {
        const cur = work.pop().?;
        for (dom.pred_v[dom.pred_off[cur]..dom.pred_off[cur + 1]]) |p| {
            if (p < dom.n_blocks and !members[p] and dom.dominates(header, p)) {
                members[p] = true;
                try work.append(allocator, p);
            }
        }
    }
    return members;
}

fn exactSafeIntOfNode(node: optimizer.ValueNode) ?i64 {
    if (node.kind != .constant) return null;
    const v = RuntimeValue.fromRawBits(node.immediate);
    if (v.kind() != .number) return null;
    const f = v.asNum();
    if (std.math.isNan(f) or std.math.isInf(f)) return null;
    if (f < @as(f64, @floatFromInt(optimizer.min_safe_int)) or f > @as(f64, @floatFromInt(optimizer.max_safe_int)))
        return null;
    const iv: i64 = @intFromFloat(f);
    if (@as(f64, @floatFromInt(iv)) != f) return null;
    return iv;
}

/// Resolve trivial single-predecessor and loop-invariant `block_argument` chains
/// back to their defining value (bounded hop count against pathological graphs).
fn resolveAlias(
    plan: *const optimizer.Plan,
    members: []const bool,
    header: u32,
    start: optimizer.ValueId,
) optimizer.ValueId {
    const graph = &plan.graph;
    var cur = start;
    var hops: usize = 0;
    while (hops < 32 and cur < graph.nodes.len) : (hops += 1) {
        const node = graph.nodes[cur];
        if (node.kind != .block_argument) break;
        const slot = graph.blockArgumentOrdinal(cur) orelse break;
        if (node.block == header) {
            // Header phi is invariant if every backedge passes `cur` itself and all entry edges agree.
            var invariant = true;
            var entry_val: ?optimizer.ValueId = null;
            var saw_backedge = false;
            for (graph.edges) |edge| {
                if (edge.to != header or slot >= edge.argument_count) continue;
                const arg = graph.edge_arguments[edge.first_argument + slot];
                if (edge.from < members.len and members[edge.from]) {
                    saw_backedge = true;
                    if (arg != cur) {
                        // Also allow single-hop pass-through inside the loop back to `cur`.
                        const an = graph.nodes[arg];
                        if (!(an.kind == .block_argument and singlePredArg(graph, arg) == cur)) {
                            invariant = false;
                            break;
                        }
                    }
                } else {
                    if (entry_val) |ev| {
                        if (ev != arg) {
                            invariant = false;
                            break;
                        }
                    } else entry_val = arg;
                }
            }
            if (invariant and saw_backedge) {
                if (entry_val) |ev| {
                    if (ev != cur) {
                        cur = ev;
                        continue;
                    }
                }
            }
            break;
        } else {
            if (singlePredArg(graph, cur)) |src| {
                if (src != cur) {
                    cur = src;
                    continue;
                }
            }
            break;
        }
    }
    return cur;
}

fn singlePredArg(graph: *const optimizer.ValueGraph, phi_id: optimizer.ValueId) ?optimizer.ValueId {
    const node = graph.nodes[phi_id];
    if (node.kind != .block_argument) return null;
    const slot = graph.blockArgumentOrdinal(phi_id) orelse return null;
    var found: ?optimizer.ValueId = null;
    for (graph.edges) |edge| {
        if (edge.to != node.block) continue;
        if (slot >= edge.argument_count) return null;
        if (found != null) return null;
        found = graph.edge_arguments[edge.first_argument + slot];
    }
    return found;
}

fn isLoopInvariant(
    dom: *const DomContext,
    plan: *const optimizer.Plan,
    members: []const bool,
    header: u32,
    id: optimizer.ValueId,
) bool {
    const canon = resolveAlias(plan, members, header, id);
    const node = plan.graph.nodes[canon];
    if (node.block == optimizer.Block.none) return true;
    if (node.block >= members.len) return false;
    return !members[node.block] and dom.dominates(node.block, header);
}

/// If `id` resolves to `get_prop(arr, "length")`, returns the canonical receiver `arr`.
fn lengthReceiverOf(
    plan: *const optimizer.Plan,
    chunk: *const bc.Chunk,
    members: []const bool,
    header: u32,
    id: optimizer.ValueId,
) ?optimizer.ValueId {
    const canon = resolveAlias(plan, members, header, id);
    const node = plan.graph.nodes[canon];
    if (node.kind != .get_prop) return null;
    const name_idx: usize = @intCast(node.immediate);
    if (name_idx >= chunk.names.items.len) return null;
    if (!std.mem.eql(u8, chunk.names.items[name_idx], "length")) return null;
    return resolveAlias(plan, members, header, node.lhs);
}

/// If `id` resolves to `sub(lengthOf(arr), 1)`, returns canonical `arr`.
fn lengthMinusOneReceiverOf(
    plan: *const optimizer.Plan,
    chunk: *const bc.Chunk,
    members: []const bool,
    header: u32,
    id: optimizer.ValueId,
) ?optimizer.ValueId {
    const canon = resolveAlias(plan, members, header, id);
    const node = plan.graph.nodes[canon];
    if (node.kind == .sub) {
        const rhs_c = resolveAlias(plan, members, header, node.rhs);
        if (exactSafeIntOfNode(plan.graph.nodes[rhs_c]) == 1) {
            return lengthReceiverOf(plan, chunk, members, header, node.lhs);
        }
    } else if (node.kind == .dec) {
        return lengthReceiverOf(plan, chunk, members, header, node.lhs);
    }
    return null;
}

/// Extract constant integer step `k != 0` if `backedge_val` computes `iv + k` or `iv - k`.
fn extractIvStep(
    plan: *const optimizer.Plan,
    members: []const bool,
    header: u32,
    iv_phi: optimizer.ValueId,
    backedge_val: optimizer.ValueId,
) ?i32 {
    const v = resolveAlias(plan, members, header, backedge_val);
    const node = plan.graph.nodes[v];
    switch (node.kind) {
        .inc => {
            if (resolveAlias(plan, members, header, node.lhs) == iv_phi) return 1;
            return null;
        },
        .dec => {
            if (resolveAlias(plan, members, header, node.lhs) == iv_phi) return -1;
            return null;
        },
        .add => {
            const l = resolveAlias(plan, members, header, node.lhs);
            const r = resolveAlias(plan, members, header, node.rhs);
            if (l == iv_phi) {
                const k = exactSafeIntOfNode(plan.graph.nodes[r]) orelse return null;
                const step = std.math.cast(i32, k) orelse return null;
                return if (step != 0 and step != std.math.minInt(i32)) step else null;
            }
            if (r == iv_phi) {
                const k = exactSafeIntOfNode(plan.graph.nodes[l]) orelse return null;
                const step = std.math.cast(i32, k) orelse return null;
                return if (step != 0 and step != std.math.minInt(i32)) step else null;
            }
            return null;
        },
        .sub => {
            const l = resolveAlias(plan, members, header, node.lhs);
            const r = resolveAlias(plan, members, header, node.rhs);
            if (l == iv_phi) {
                const k = exactSafeIntOfNode(plan.graph.nodes[r]) orelse return null;
                const neg_k = std.math.negate(k) catch return null;
                const step = std.math.cast(i32, neg_k) orelse return null;
                return if (step != 0 and step != std.math.minInt(i32)) step else null;
            }
            return null;
        },
        else => return null,
    }
}

const HeaderGuard = struct {
    iv_phi: optimizer.ValueId,
    body_entry_block: u32,
    kind: Kind,
    limit_node: optimizer.ValueId = optimizer.ValueNode.none,

    const Kind = enum {
        /// `iv < limit_node` holds inside `body_entry_block`.
        lt_limit,
        /// `iv <= limit_node` holds inside `body_entry_block`.
        le_limit,
        /// `iv >= 0` holds inside `body_entry_block` (for countdown loops).
        ge_zero,
    };
};

fn extractHeaderGuard(
    plan: *const optimizer.Plan,
    members: []const bool,
    header: u32,
    ivs: []const InductionVar,
) ?HeaderGuard {
    const graph = &plan.graph;
    var header_br: ?optimizer.BranchValue = null;
    for (graph.branches) |br| {
        if (br.block == header) {
            header_br = br;
            break;
        }
    }
    const br = header_br orelse return null;

    // Only recognize guards where the true branch enters the loop body (strictly NaN-safe).
    if (br.true_block >= members.len or !members[br.true_block]) return null;
    if (br.false_block < members.len and members[br.false_block]) return null;

    const cond = graph.nodes[br.condition];
    const isHeaderIv = struct {
        fn check(list: []const InductionVar, hdr: u32, id: optimizer.ValueId) bool {
            for (list) |iv| {
                if (iv.header == hdr and iv.phi_id == id) return true;
            }
            return false;
        }
    }.check;

    const l = resolveAlias(plan, members, header, cond.lhs);
    const r = resolveAlias(plan, members, header, cond.rhs);

    switch (cond.kind) {
        .lt => {
            if (isHeaderIv(ivs, header, l)) {
                return .{ .iv_phi = l, .body_entry_block = br.true_block, .kind = .lt_limit, .limit_node = r };
            }
            if (isHeaderIv(ivs, header, r)) {
                if (exactSafeIntOfNode(graph.nodes[l]) == -1) {
                    return .{ .iv_phi = r, .body_entry_block = br.true_block, .kind = .ge_zero };
                }
            }
        },
        .gt => {
            if (isHeaderIv(ivs, header, r)) {
                return .{ .iv_phi = r, .body_entry_block = br.true_block, .kind = .lt_limit, .limit_node = l };
            }
            if (isHeaderIv(ivs, header, l)) {
                if (exactSafeIntOfNode(graph.nodes[r]) == -1) {
                    return .{ .iv_phi = l, .body_entry_block = br.true_block, .kind = .ge_zero };
                }
            }
        },
        .le => {
            if (isHeaderIv(ivs, header, l)) {
                return .{ .iv_phi = l, .body_entry_block = br.true_block, .kind = .le_limit, .limit_node = r };
            }
            if (isHeaderIv(ivs, header, r)) {
                if (exactSafeIntOfNode(graph.nodes[l]) == 0) {
                    return .{ .iv_phi = r, .body_entry_block = br.true_block, .kind = .ge_zero };
                }
            }
        },
        .ge => {
            if (isHeaderIv(ivs, header, r)) {
                return .{ .iv_phi = r, .body_entry_block = br.true_block, .kind = .le_limit, .limit_node = l };
            }
            if (isHeaderIv(ivs, header, l)) {
                if (exactSafeIntOfNode(graph.nodes[r]) == 0) {
                    return .{ .iv_phi = l, .body_entry_block = br.true_block, .kind = .ge_zero };
                }
            }
        },
        else => {},
    }
    return null;
}

/// Analyze `plan` and `chunk` to discover counted induction variables and
/// provably redundant array / TypedArray bounds checks.
pub fn analyze(
    plan: *const optimizer.Plan,
    chunk: *const bc.Chunk,
    allocator: std.mem.Allocator,
) std.mem.Allocator.Error!BoundsCheckPlan {
    const graph = &plan.graph;
    const n_blocks = plan.blocks.len;

    var accesses: std.ArrayListUnmanaged(AccessPlan) = .empty;
    errdefer accesses.deinit(allocator);
    var induction_vars: std.ArrayListUnmanaged(InductionVar) = .empty;
    errdefer induction_vars.deinit(allocator);
    var stats = Stats{};

    // Collect every get_index / set_index node first (initially unproven).
    for (graph.nodes) |node| {
        if (node.kind == .get_index or node.kind == .set_index) {
            try accesses.append(allocator, .{
                .node_id = node.id,
                .kind = if (node.kind == .get_index) .read else .write,
                .receiver = node.lhs,
                .index = node.rhs,
            });
            stats.total_index_accesses += 1;
        }
    }

    if (n_blocks == 0 or graph.nodes.len == 0) {
        return .{
            .allocator = allocator,
            .accesses = try accesses.toOwnedSlice(allocator),
            .induction_vars = try induction_vars.toOwnedSlice(allocator),
            .stats = stats,
        };
    }

    var dom = try DomContext.build(plan, allocator);
    defer dom.deinit(allocator);

    for (0..n_blocks) |hdr_usize| {
        if (!dom.is_loop_header[hdr_usize]) continue;
        const header: u32 = @intCast(hdr_usize);
        stats.loops_analyzed += 1;

        // Loop headers reachable via exception edges can enter with arbitrary
        // IV values, bypassing normal entry initialization.
        if (isExceptionalTarget(graph, header)) {
            stats.loops_tainted += 1;
            continue;
        }

        const members = try collectLoopMembers(&dom, plan, header, allocator);
        defer allocator.free(members);

        // 1. Fail-closed loop effect taint check.
        var tainted = false;
        for (graph.nodes) |node| {
            if (node.block < n_blocks and members[node.block] and nodeTaintsLoop(node.kind)) {
                tainted = true;
                break;
            }
        }
        if (tainted) {
            stats.loops_tainted += 1;
            continue;
        }

        // 2. Discover counted induction variables in `header`.
        const iv_start = induction_vars.items.len;
        var header_phi_ordinal: usize = 0;
        for (graph.nodes) |node| {
            if (node.block != header or node.kind != .block_argument) continue;
            const slot = header_phi_ordinal;
            header_phi_ordinal += 1;

            var entry_arg: ?optimizer.ValueId = null;
            var entry_ok = true;
            var common_step: ?i32 = null;
            var backedge_ok = true;
            var saw_backedge = false;

            for (graph.edges) |edge| {
                if (edge.to != header) continue;
                if (slot >= edge.argument_count) {
                    entry_ok = false;
                    backedge_ok = false;
                    break;
                }
                const arg = graph.edge_arguments[edge.first_argument + slot];
                if (edge.from < n_blocks and members[edge.from]) {
                    saw_backedge = true;
                    const step = extractIvStep(plan, members, header, node.id, arg) orelse {
                        backedge_ok = false;
                        break;
                    };
                    if (common_step) |cs| {
                        if (cs != step) {
                            backedge_ok = false;
                            break;
                        }
                    } else common_step = step;
                } else {
                    if (entry_arg) |ea| {
                        if (ea != arg) {
                            entry_ok = false;
                            break;
                        }
                    } else entry_arg = arg;
                }
            }

            if (!entry_ok or !backedge_ok or !saw_backedge) continue;
            const step = common_step orelse continue;
            const init_id = entry_arg orelse continue;
            const init_canon = resolveAlias(plan, members, header, init_id);

            if (exactSafeIntOfNode(graph.nodes[init_canon])) |init_const| {
                try induction_vars.append(allocator, .{
                    .header = header,
                    .phi_id = node.id,
                    .step = step,
                    .init_kind = .constant_int,
                    .init_const = init_const,
                });
                stats.induction_vars_found += 1;
            } else if (lengthMinusOneReceiverOf(plan, chunk, members, header, init_canon)) |arr_recv| {
                try induction_vars.append(allocator, .{
                    .header = header,
                    .phi_id = node.id,
                    .step = step,
                    .init_kind = .length_minus_one,
                    .init_length_receiver = arr_recv,
                });
                stats.induction_vars_found += 1;
            }
        }

        const loop_ivs = induction_vars.items[iv_start..];
        if (loop_ivs.len == 0) continue;

        // 3. Extract dominating header guard bound for one of `loop_ivs`.
        const guard = extractHeaderGuard(plan, members, header, loop_ivs) orelse continue;
        var matched_iv: ?InductionVar = null;
        for (loop_ivs) |iv| {
            if (iv.phi_id == guard.iv_phi) {
                matched_iv = iv;
                break;
            }
        }
        const iv = matched_iv orelse continue;

        // 4. Match every `get_index` / `set_index` inside this loop dominated by `guard.body_entry_block`.
        for (accesses.items) |*acc| {
            if (acc.status.isEliminated()) continue;
            const acc_node = graph.nodes[acc.node_id];
            if (acc_node.block >= n_blocks or !members[acc_node.block]) continue;
            if (!dom.dominates(guard.body_entry_block, acc_node.block)) continue;

            // Index must canonicalize directly to `iv.phi_id`.
            const idx_canon = resolveAlias(plan, members, header, acc.index);
            if (idx_canon != iv.phi_id) continue;

            // Receiver must be loop-invariant.
            if (!isLoopInvariant(&dom, plan, members, header, acc.receiver)) continue;
            const recv_canon = resolveAlias(plan, members, header, acc.receiver);

            // Determine whether the header limit will be guarded by a preheader
            // primitive-number `0 <= limit <= arr.length` check before running the
            // per-receiver loop effect filter.
            const limit_canon_pre = if (guard.limit_node != optimizer.ValueNode.none)
                resolveAlias(plan, members, header, guard.limit_node)
            else
                optimizer.ValueNode.none;
            const will_hoist_limit_guard = switch (guard.kind) {
                .lt_limit => blk: {
                    if (lengthReceiverOf(plan, chunk, members, header, guard.limit_node)) |len_recv| {
                        if (len_recv == recv_canon) {
                            break :blk try hasPreLoopEffectBarrier(plan, chunk, &dom, members, header, recv_canon, limit_canon_pre, allocator);
                        }
                    }
                    if (exactSafeIntOfNode(graph.nodes[limit_canon_pre]) != null) break :blk true;
                    break :blk isLoopInvariant(&dom, plan, members, header, guard.limit_node);
                },
                else => false,
            };
            const guarded_limit = if (will_hoist_limit_guard) limit_canon_pre else optimizer.ValueNode.none;

            // Fail-closed per-receiver effect check: reject if any node inside
            // the loop could invoke getters/proxies/valueOf/toString or mutate
            // `recv_canon.length` (e.g. arbitrary `.get_prop`, dynamic-key
            // `.set_index` / `.get_index`, or effectful ops with unknown object
            // operands).
            if (loopHasUnsafeAccessEffects(plan, chunk, &dom, guard.body_entry_block, members, header, recv_canon, iv.phi_id, guarded_limit)) continue;

            const base_guards = GuardFlags{
                .packed_elements_or_typed = true,
                .clean_prototype = true,
                .no_detach_or_resize = true,
                .primitive_elements_or_typed = true,
            };

            switch (guard.kind) {
                .lt_limit => {
                    if (iv.init_kind != .constant_int or iv.init_const < 0 or iv.step <= 0) continue;
                    // Case A: `limit` is `arr.length` for the exact same receiver.
                    if (lengthReceiverOf(plan, chunk, members, header, guard.limit_node)) |len_recv| {
                        if (len_recv == recv_canon) {
                            const limit_canon = resolveAlias(plan, members, header, guard.limit_node);
                            if (try hasPreLoopEffectBarrier(plan, chunk, &dom, members, header, recv_canon, limit_canon, allocator)) {
                                // An effect barrier ran between the pre-loop `arr.length`
                                // snapshot and loop entry; downgrade to a hoisted preheader
                                // `limit <= arr.length` guard.
                                acc.status = .eliminated_by_hoisted_limit_guard;
                                acc.loop_header = header;
                                acc.iv_node = iv.phi_id;
                                acc.hoisted_limit_node = limit_canon;
                                acc.guards = .{
                                    .packed_elements_or_typed = true,
                                    .clean_prototype = true,
                                    .no_detach_or_resize = true,
                                    .hoisted_limit_le_length = true,
                                    .primitive_elements_or_typed = true,
                                };
                                if (iv.step == 1) {
                                    acc.vectorizable_stride = 1;
                                    stats.vectorizable_unit_stride_accesses += 1;
                                }
                                stats.eliminated_by_hoisted_limit += 1;
                                continue;
                            }
                            acc.status = .eliminated_by_iv_length_guard;
                            acc.loop_header = header;
                            acc.iv_node = iv.phi_id;
                            acc.guards = base_guards;
                            if (iv.step == 1) {
                                acc.vectorizable_stride = 1;
                                stats.vectorizable_unit_stride_accesses += 1;
                            }
                            stats.eliminated_by_length_guard += 1;
                            continue;
                        }
                    }
                    // Case B: `limit` is a positive integer constant `K`.
                    const limit_canon = resolveAlias(plan, members, header, guard.limit_node);
                    if (exactSafeIntOfNode(graph.nodes[limit_canon])) |k| {
                        if (k > 0 and iv.init_const < k) {
                            acc.status = .eliminated_by_constant_bound;
                            acc.loop_header = header;
                            acc.iv_node = iv.phi_id;
                            acc.constant_upper_bound = k;
                            acc.guards = .{
                                .packed_elements_or_typed = true,
                                .clean_prototype = true,
                                .no_detach_or_resize = true,
                                .hoisted_limit_le_length = true,
                                .primitive_elements_or_typed = true,
                            };
                            if (iv.step == 1) {
                                acc.vectorizable_stride = 1;
                                stats.vectorizable_unit_stride_accesses += 1;
                            }
                            stats.eliminated_by_constant_bound += 1;
                            continue;
                        }
                    }
                    // Case C: `limit` is an arbitrary loop-invariant value (hoist one
                    // preheader primitive-number `0 <= limit <= arr.length` check).
                    if (isLoopInvariant(&dom, plan, members, header, guard.limit_node)) {
                        acc.status = .eliminated_by_hoisted_limit_guard;
                        acc.loop_header = header;
                        acc.iv_node = iv.phi_id;
                        acc.hoisted_limit_node = limit_canon;
                        acc.guards = .{
                            .packed_elements_or_typed = true,
                            .clean_prototype = true,
                            .no_detach_or_resize = true,
                            .hoisted_limit_le_length = true,
                            .primitive_elements_or_typed = true,
                        };
                        if (iv.step == 1) {
                            acc.vectorizable_stride = 1;
                            stats.vectorizable_unit_stride_accesses += 1;
                        }
                        stats.eliminated_by_hoisted_limit += 1;
                    }
                },
                .le_limit => {
                    if (iv.init_kind != .constant_int or iv.init_const < 0 or iv.step <= 0) continue;
                    // `i <= arr.length - 1` proves `0 <= i < arr.length`.
                    if (lengthMinusOneReceiverOf(plan, chunk, members, header, guard.limit_node)) |len_recv| {
                        if (len_recv == recv_canon) {
                            const lim_node = graph.nodes[resolveAlias(plan, members, header, guard.limit_node)];
                            const len_id = resolveAlias(plan, members, header, lim_node.lhs);
                            if (try hasPreLoopEffectBarrier(plan, chunk, &dom, members, header, recv_canon, len_id, allocator)) {
                                acc.status = .eliminated_by_hoisted_limit_guard;
                                acc.loop_header = header;
                                acc.iv_node = iv.phi_id;
                                acc.hoisted_limit_node = len_id;
                                acc.guards = .{
                                    .packed_elements_or_typed = true,
                                    .clean_prototype = true,
                                    .no_detach_or_resize = true,
                                    .hoisted_limit_le_length = true,
                                    .primitive_elements_or_typed = true,
                                };
                                if (iv.step == 1) {
                                    acc.vectorizable_stride = 1;
                                    stats.vectorizable_unit_stride_accesses += 1;
                                }
                                stats.eliminated_by_hoisted_limit += 1;
                                continue;
                            }
                            acc.status = .eliminated_by_iv_length_guard;
                            acc.loop_header = header;
                            acc.iv_node = iv.phi_id;
                            acc.guards = base_guards;
                            if (iv.step == 1) {
                                acc.vectorizable_stride = 1;
                                stats.vectorizable_unit_stride_accesses += 1;
                            }
                            stats.eliminated_by_length_guard += 1;
                        }
                    }
                },
                .ge_zero => {
                    // Countdown loop: `i = arr.length - 1; i >= 0; i += step` (step < 0).
                    if (iv.init_kind != .length_minus_one or iv.step >= 0) continue;
                    if (iv.init_length_receiver != recv_canon) continue;
                    // Verify no pre-loop effect barrier ran after `arr.length` was read.
                    var init_len_barrier = false;
                    if (graph.blockArgumentOrdinal(iv.phi_id)) |slot| {
                        for (graph.edges) |e| {
                            if (e.to != header or (e.from < n_blocks and members[e.from])) continue;
                            if (slot >= e.argument_count) continue;
                            const init_id = resolveAlias(plan, members, header, graph.edge_arguments[e.first_argument + slot]);
                            if (init_id < graph.nodes.len) {
                                const len_id = resolveAlias(plan, members, header, graph.nodes[init_id].lhs);
                                if (try hasPreLoopEffectBarrier(plan, chunk, &dom, members, header, recv_canon, len_id, allocator)) {
                                    init_len_barrier = true;
                                    break;
                                }
                            }
                        }
                    }
                    if (init_len_barrier) continue;
                    acc.status = .eliminated_by_iv_length_guard;
                    acc.loop_header = header;
                    acc.iv_node = iv.phi_id;
                    acc.guards = base_guards;
                    if (iv.step == -1) {
                        acc.vectorizable_stride = -1;
                        stats.vectorizable_unit_stride_accesses += 1;
                    }
                    stats.eliminated_by_length_guard += 1;
                },
            }
        }
    }

    return .{
        .allocator = allocator,
        .accesses = try accesses.toOwnedSlice(allocator),
        .induction_vars = try induction_vars.toOwnedSlice(allocator),
        .stats = stats,
    };
}

// ===========================================================================
// Tests (#472 / #469 / #1237)
// ===========================================================================

fn initTestChunk(arena: std.mem.Allocator, param_count: u16, local_count: u16) bc.Chunk {
    var chunk = bc.Chunk.init(arena);
    chunk.param_count = param_count;
    chunk.local_count = local_count;
    return chunk;
}

test "bounds_check: eliminates bounds checks in ascending arr.length read/write loops and detects unit stride (#1237)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // function sumAndScale(arr) {
    //   let sum = 0;
    //   for (let i = 0; i < arr.length; i++) {
    //     const v = arr[i];
    //     sum = sum + v;
    //     arr[i] = v;
    //   }
    //   return sum;
    // }
    // Slots: 0 = arr, 1 = sum, 2 = i, 3 = v
    var chunk = initTestChunk(a, 1, 4);
    const c_zero = try chunk.addConst(RuntimeValue.num(0));
    const n_length = try chunk.addName("length");

    // Preheader: sum = 0; i = 0;
    _ = try chunk.emit(.load_const, c_zero);
    _ = try chunk.emit(.store_local, 1);
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.load_const, c_zero);
    _ = try chunk.emit(.store_local, 2);
    _ = try chunk.emit(.pop, 0);

    // Header: if (!(i < arr.length)) goto exit;
    const header_pc: u32 = @intCast(chunk.code.items.len);
    _ = try chunk.emit(.load_local, 2);
    _ = try chunk.emit(.load_local, 0);
    _ = try chunk.emit(.get_prop, n_length);
    _ = try chunk.emit(.lt, 0);
    const jmp_exit = try chunk.emit(.jump_if_false, 0);

    // Body: v = arr[i]; sum = sum + v; arr[i] = v; i++; goto header;
    _ = try chunk.emit(.load_local, 0);
    _ = try chunk.emit(.load_local, 2);
    _ = try chunk.emit(.get_index, 0);
    _ = try chunk.emit(.store_local, 3);
    _ = try chunk.emit(.pop, 0);

    _ = try chunk.emit(.load_local, 1);
    _ = try chunk.emit(.load_local, 3);
    _ = try chunk.emit(.add, 0);
    _ = try chunk.emit(.store_local, 1);
    _ = try chunk.emit(.pop, 0);

    _ = try chunk.emit(.load_local, 0);
    _ = try chunk.emit(.load_local, 2);
    _ = try chunk.emit(.load_local, 3);
    _ = try chunk.emit(.set_index, 0);
    _ = try chunk.emit(.pop, 0);

    _ = try chunk.emit(.load_local, 2);
    _ = try chunk.emit(.inc, 0);
    _ = try chunk.emit(.store_local, 2);
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.jump, header_pc);

    // Exit: return sum;
    chunk.patchToHere(jmp_exit);
    _ = try chunk.emit(.load_local, 1);
    _ = try chunk.emit(.ret, 0);

    var plan = try optimizer.build(&chunk, std.testing.allocator);
    defer plan.deinit();
    try plan.verify(.function);

    var bce = try analyze(&plan, &chunk, std.testing.allocator);
    defer bce.deinit();
    try bce.verify(&plan, &chunk);

    try std.testing.expectEqual(@as(u32, 1), bce.stats.loops_analyzed);
    try std.testing.expectEqual(@as(u32, 0), bce.stats.loops_tainted);
    try std.testing.expectEqual(@as(u32, 1), bce.stats.induction_vars_found);
    try std.testing.expectEqual(@as(u32, 2), bce.stats.total_index_accesses);
    try std.testing.expectEqual(@as(u32, 2), bce.stats.eliminated_by_length_guard);
    try std.testing.expectEqual(@as(u32, 2), bce.stats.vectorizable_unit_stride_accesses);
    for (bce.accesses) |acc| {
        try std.testing.expectEqual(EliminationStatus.eliminated_by_iv_length_guard, acc.status);
        try std.testing.expectEqual(@as(?i32, 1), acc.vectorizable_stride);
        try std.testing.expect(acc.guards.packed_elements_or_typed);
        try std.testing.expect(acc.guards.clean_prototype);
        try std.testing.expect(acc.guards.no_detach_or_resize);
        try std.testing.expect(!acc.guards.hoisted_limit_le_length);
    }
}

test "bounds_check: handles countdown loops, hoisted invariant limits, and fails closed on tainted loops (#1237)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // 1. Countdown loop: for (let i = arr.length - 1; i >= 0; i--) acc += arr[i];
    {
        var chunk = initTestChunk(a, 1, 3);
        const c_zero = try chunk.addConst(RuntimeValue.num(0));
        const c_one = try chunk.addConst(RuntimeValue.num(1));
        const n_length = try chunk.addName("length");

        _ = try chunk.emit(.load_const, c_zero);
        _ = try chunk.emit(.store_local, 1);
        _ = try chunk.emit(.pop, 0);
        _ = try chunk.emit(.load_local, 0);
        _ = try chunk.emit(.get_prop, n_length);
        _ = try chunk.emit(.load_const, c_one);
        _ = try chunk.emit(.sub, 0);
        _ = try chunk.emit(.store_local, 2);
        _ = try chunk.emit(.pop, 0);

        const header_pc: u32 = @intCast(chunk.code.items.len);
        _ = try chunk.emit(.load_local, 2);
        _ = try chunk.emit(.load_const, c_zero);
        _ = try chunk.emit(.ge, 0);
        const jmp_exit = try chunk.emit(.jump_if_false, 0);

        _ = try chunk.emit(.load_local, 1);
        _ = try chunk.emit(.load_local, 0);
        _ = try chunk.emit(.load_local, 2);
        _ = try chunk.emit(.get_index, 0);
        _ = try chunk.emit(.add, 0);
        _ = try chunk.emit(.store_local, 1);
        _ = try chunk.emit(.pop, 0);

        _ = try chunk.emit(.load_local, 2);
        _ = try chunk.emit(.dec, 0);
        _ = try chunk.emit(.store_local, 2);
        _ = try chunk.emit(.pop, 0);
        _ = try chunk.emit(.jump, header_pc);

        chunk.patchToHere(jmp_exit);
        _ = try chunk.emit(.load_local, 1);
        _ = try chunk.emit(.ret, 0);

        var plan = try optimizer.build(&chunk, std.testing.allocator);
        defer plan.deinit();
        try plan.verify(.function);
        var bce = try analyze(&plan, &chunk, std.testing.allocator);
        defer bce.deinit();
        try bce.verify(&plan, &chunk);

        try std.testing.expectEqual(@as(u32, 1), bce.stats.eliminated_by_length_guard);
        try std.testing.expectEqual(@as(?i32, -1), bce.accesses[0].vectorizable_stride);
    }

    // 2. Hoisted invariant limit: function f(arr, n) { let s=0; for (let i=0; i<n; i++) s+=arr[i]; return s; }
    {
        var chunk = initTestChunk(a, 2, 4);
        const c_zero = try chunk.addConst(RuntimeValue.num(0));
        _ = try chunk.emit(.load_const, c_zero);
        _ = try chunk.emit(.store_local, 2);
        _ = try chunk.emit(.pop, 0);
        _ = try chunk.emit(.load_const, c_zero);
        _ = try chunk.emit(.store_local, 3);
        _ = try chunk.emit(.pop, 0);

        const header_pc: u32 = @intCast(chunk.code.items.len);
        _ = try chunk.emit(.load_local, 3);
        _ = try chunk.emit(.load_local, 1);
        _ = try chunk.emit(.lt, 0);
        const jmp_exit = try chunk.emit(.jump_if_false, 0);

        _ = try chunk.emit(.load_local, 2);
        _ = try chunk.emit(.load_local, 0);
        _ = try chunk.emit(.load_local, 3);
        _ = try chunk.emit(.get_index, 0);
        _ = try chunk.emit(.add, 0);
        _ = try chunk.emit(.store_local, 2);
        _ = try chunk.emit(.pop, 0);

        _ = try chunk.emit(.load_local, 3);
        _ = try chunk.emit(.inc, 0);
        _ = try chunk.emit(.store_local, 3);
        _ = try chunk.emit(.pop, 0);
        _ = try chunk.emit(.jump, header_pc);

        chunk.patchToHere(jmp_exit);
        _ = try chunk.emit(.load_local, 2);
        _ = try chunk.emit(.ret, 0);

        var plan = try optimizer.build(&chunk, std.testing.allocator);
        defer plan.deinit();
        try plan.verify(.function);
        var bce = try analyze(&plan, &chunk, std.testing.allocator);
        defer bce.deinit();
        try bce.verify(&plan, &chunk);

        try std.testing.expectEqual(@as(u32, 1), bce.stats.eliminated_by_hoisted_limit);
        try std.testing.expectEqual(EliminationStatus.eliminated_by_hoisted_limit_guard, bce.accesses[0].status);
        try std.testing.expect(bce.accesses[0].guards.hoisted_limit_le_length);
    }

    // 3. Effect-tainted loop with opaque call inside body must fail closed (0 eliminations)
    //    AND verifier must reject a tampered plan that claims elimination inside a tainted loop.
    {
        var chunk = initTestChunk(a, 2, 4); // 0=arr, 1=cb, 2=sum, 3=i
        const c_zero = try chunk.addConst(RuntimeValue.num(0));
        const n_length = try chunk.addName("length");

        _ = try chunk.emit(.load_const, c_zero);
        _ = try chunk.emit(.store_local, 2);
        _ = try chunk.emit(.pop, 0);
        _ = try chunk.emit(.load_const, c_zero);
        _ = try chunk.emit(.store_local, 3);
        _ = try chunk.emit(.pop, 0);

        const header_pc: u32 = @intCast(chunk.code.items.len);
        _ = try chunk.emit(.load_local, 3);
        _ = try chunk.emit(.load_local, 0);
        _ = try chunk.emit(.get_prop, n_length);
        _ = try chunk.emit(.lt, 0);
        const jmp_exit = try chunk.emit(.jump_if_false, 0);

        // cb(); could resize/detach arr!
        _ = try chunk.emit(.load_local, 1);
        _ = try chunk.emit(.call, 0);
        _ = try chunk.emit(.pop, 0);

        _ = try chunk.emit(.load_local, 2);
        _ = try chunk.emit(.load_local, 0);
        _ = try chunk.emit(.load_local, 3);
        _ = try chunk.emit(.get_index, 0);
        _ = try chunk.emit(.add, 0);
        _ = try chunk.emit(.store_local, 2);
        _ = try chunk.emit(.pop, 0);

        _ = try chunk.emit(.load_local, 3);
        _ = try chunk.emit(.inc, 0);
        _ = try chunk.emit(.store_local, 3);
        _ = try chunk.emit(.pop, 0);
        _ = try chunk.emit(.jump, header_pc);

        chunk.patchToHere(jmp_exit);
        _ = try chunk.emit(.load_local, 2);
        _ = try chunk.emit(.ret, 0);

        var plan = try optimizer.build(&chunk, std.testing.allocator);
        defer plan.deinit();
        try plan.verify(.function);
        var bce = try analyze(&plan, &chunk, std.testing.allocator);
        defer bce.deinit();
        try bce.verify(&plan, &chunk);

        try std.testing.expectEqual(@as(u32, 1), bce.stats.loops_tainted);
        try std.testing.expectEqual(@as(u32, 0), bce.stats.totalEliminated());
        try std.testing.expectEqual(EliminationStatus.unproven, bce.accesses[0].status);

        // Negative verifier check: tampering with the access status in a tainted loop must fail verify().
        var header_block: u32 = optimizer.Block.none;
        for (plan.graph.edges) |e| {
            if (e.from != optimizer.Block.none and e.from >= e.to) {
                header_block = e.to;
                break;
            }
        }
        var header_phi: optimizer.ValueId = optimizer.ValueNode.none;
        for (plan.graph.nodes) |n| {
            if (n.kind == .block_argument and n.block == header_block) {
                header_phi = n.id;
                break;
            }
        }
        try std.testing.expect(header_block != optimizer.Block.none and header_phi != optimizer.ValueNode.none);
        bce.accesses[0].status = .eliminated_by_iv_length_guard;
        bce.accesses[0].loop_header = header_block;
        bce.accesses[0].iv_node = header_phi;
        bce.accesses[0].guards = .{
            .packed_elements_or_typed = true,
            .clean_prototype = true,
            .no_detach_or_resize = true,
        };
        try std.testing.expectError(error.EliminatedInTaintedLoop, bce.verify(&plan, &chunk));
    }
}
