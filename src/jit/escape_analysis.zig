//! Sound escape analysis, scalar replacement / deopt materialization planning,
//! and bounded monomorphic/polymorphic call-site inlining policy over verified
//! `optimizer.Plan` SSA graphs (#468 / #469 / #461 / #1230).
//!
//! No-workaround soundness guarantees:
//! - Any allocation returned, passed to an opaque call/construct, thrown,
//!   stored to an escaping object/global/capture, initialized with prototype/
//!   spread/getter/setter/computed key, or compared for identity (`===`/`==`)
//!   is conservatively classified `.global_escape` and never scalar-replaced.
//! - Transitive points-to stores (`outer.prop = inner`) propagate escape via a
//!   monotone fixed point: if `outer` escapes, `inner` escapes too.
//! - Allocations referenced only by scalar-replaceable field ops and deopt
//!   `frame_states` receive an exact `MaterializationDescriptor` so side exits
//!   can reconstruct the exact heap object/array with every field rooted.

const std = @import("std");
const optimizer = @import("optimizer.zig");
const bc = @import("../bytecode.zig");
const RuntimeValue = @import("../value.zig").Value;

pub const EscapeState = enum(u8) {
    /// Allocation never escapes the function or any deopt frame state.
    no_escape = 0,
    /// Allocation escapes only into deopt/effect `frame_states` (eligible for
    /// allocation sinking / scalar replacement with exact deopt materialization).
    arg_escape = 1,
    /// Allocation may be observed outside its local scalar-replaceable uses
    /// (returned, stored to heap/global, passed to call, identity-compared, etc.).
    global_escape = 2,

    pub fn join(a: EscapeState, b: EscapeState) EscapeState {
        return @enumFromInt(@max(@intFromEnum(a), @intFromEnum(b)));
    }
};

pub const AllocKind = enum(u8) {
    object = 0,
    array = 1,
    closure = 2,
};

pub const ScalarField = struct {
    /// Property name index (`chunk.names`) for `.object`, or element index for `.array`.
    key_index: u32,
    /// Latest SSA value stored into this slot.
    value: optimizer.ValueId,
};

pub const MaterializationDescriptor = struct {
    alloc_id: optimizer.ValueId,
    kind: AllocKind,
    escape: EscapeState,
    scalar_replaceable: bool,
    first_field: u32,
    field_count: u32,
    deopt_frame_state_refs: u32,
};

pub const Stats = struct {
    total_allocations: u32 = 0,
    no_escape_allocations: u32 = 0,
    arg_escape_allocations: u32 = 0,
    global_escape_allocations: u32 = 0,
    scalar_replaceable_allocations: u32 = 0,
    scalar_fields_planned: u32 = 0,
    deopt_materializations_required: u32 = 0,
};

pub const VerifyError = error{
    LengthMismatch,
    InvalidDescriptor,
    EscapingReturnNotMarked,
    EscapingIdentityNotMarked,
    ScalarReplacingGlobalEscape,
};

pub const EscapePlan = struct {
    allocator: std.mem.Allocator,
    states: []EscapeState,
    descriptors: []MaterializationDescriptor,
    fields: []ScalarField,
    stats: Stats,

    pub fn deinit(self: *EscapePlan) void {
        self.allocator.free(self.states);
        self.allocator.free(self.descriptors);
        self.allocator.free(self.fields);
        self.* = undefined;
    }

    pub fn stateOf(self: *const EscapePlan, id: optimizer.ValueId) EscapeState {
        return self.states[id];
    }

    pub fn descriptorFor(self: *const EscapePlan, alloc_id: optimizer.ValueId) ?MaterializationDescriptor {
        for (self.descriptors) |d| {
            if (d.alloc_id == alloc_id) return d;
        }
        return null;
    }

    pub fn fieldsOf(self: *const EscapePlan, desc: MaterializationDescriptor) []const ScalarField {
        return self.fields[desc.first_field .. desc.first_field + desc.field_count];
    }

    /// Verify soundness invariants against `plan`.
    pub fn verify(self: *const EscapePlan, plan: *const optimizer.Plan) VerifyError!void {
        const graph = &plan.graph;
        if (self.states.len != graph.nodes.len) return error.LengthMismatch;

        // 1. Every returned allocation (including through `init_prop`/`array_append` chains
        //    or `block_argument` phis) MUST be `.global_escape`.
        for (graph.returns) |ret| {
            if (originAlloc(graph.nodes, ret.value)) |alloc_id| {
                if (self.states[alloc_id] != .global_escape) return error.EscapingReturnNotMarked;
            } else if (ret.value < graph.nodes.len and graph.nodes[ret.value].kind == .block_argument) {
                if (self.states[ret.value] != .global_escape) return error.EscapingReturnNotMarked;
            }
        }
        // 2. Every allocation participating in an equality/identity check MUST be `.global_escape`.
        for (graph.nodes) |node| {
            switch (node.kind) {
                .eq, .neq, .eq_strict, .neq_strict => {
                    for ([_]optimizer.ValueId{ node.lhs, node.rhs }) |op_id| {
                        if (originAlloc(graph.nodes, op_id)) |alloc_id| {
                            if (self.states[alloc_id] != .global_escape) return error.EscapingIdentityNotMarked;
                        } else if (op_id < graph.nodes.len and graph.nodes[op_id].kind == .block_argument) {
                            if (self.states[op_id] != .global_escape) return error.EscapingIdentityNotMarked;
                        }
                    }
                },
                else => {},
            }
        }
        // 3. Every descriptor must reference a valid allocation and never scalar-replace `.global_escape`.
        for (self.descriptors) |d| {
            if (d.alloc_id >= graph.nodes.len or allocKindFor(graph.nodes[d.alloc_id].kind) == null)
                return error.InvalidDescriptor;
            if (d.first_field > self.fields.len or d.field_count > self.fields.len - d.first_field)
                return error.InvalidDescriptor;
            if (d.escape != self.states[d.alloc_id]) return error.InvalidDescriptor;
            if (d.scalar_replaceable and d.escape == .global_escape)
                return error.ScalarReplacingGlobalEscape;
        }
    }
};

fn allocKindFor(kind: optimizer.ValueKind) ?AllocKind {
    return switch (kind) {
        .new_object => .object,
        .new_array => .array,
        .make_closure => .closure,
        else => null,
    };
}

/// Follow SSA initializer chains (`init_prop`, `array_append`) back to the
/// originating allocation node (`new_object`, `new_array`, `make_closure`).
pub fn originAlloc(nodes: []const optimizer.ValueNode, start_id: optimizer.ValueId) ?optimizer.ValueId {
    var cur = start_id;
    var steps: usize = 0;
    while (cur < nodes.len and steps < nodes.len) : (steps += 1) {
        const node = nodes[cur];
        if (allocKindFor(node.kind) != null) return cur;
        switch (node.kind) {
            .init_prop, .array_append => {
                if (node.lhs >= cur) return null;
                cur = node.lhs;
            },
            else => return null,
        }
    }
    return null;
}

fn constantArrayIndex(nodes: []const optimizer.ValueNode, id: optimizer.ValueId) ?u32 {
    if (id >= nodes.len) return null;
    const node = nodes[id];
    if (node.kind != .constant) return null;
    const v = RuntimeValue.fromRawBits(node.immediate);
    if (v.kind() != .number) return null;
    const f = v.asNum();
    if (!std.math.isFinite(f) or @trunc(f) != f or f < 0 or f >= @as(f64, @floatFromInt(std.math.maxInt(u32))))
        return null;
    return @intFromFloat(f);
}

fn computeEscapeIdoms(plan: *const optimizer.Plan, allocator: std.mem.Allocator) std.mem.Allocator.Error![]u32 {
    const n_blocks = plan.blocks.len;
    const none = optimizer.Block.none;
    const idom = try allocator.alloc(u32, n_blocks);
    errdefer allocator.free(idom);
    @memset(idom, none);
    if (n_blocks == 0) return idom;

    // Build forward adjacency and DFS RPO ranks (including exceptional targets)
    // so Cooper-Harvey-Kennedy intersect compares RPO ranks rather than raw block IDs.
    const succ_counts = try allocator.alloc(usize, n_blocks);
    defer allocator.free(succ_counts);
    @memset(succ_counts, 0);
    const pred_counts = try allocator.alloc(usize, n_blocks);
    defer allocator.free(pred_counts);
    @memset(pred_counts, 0);
    for (plan.graph.edges) |e| {
        if (e.from < n_blocks and e.to < n_blocks) {
            succ_counts[e.from] += 1;
            pred_counts[e.to] += 1;
        }
    }
    for (plan.graph.exceptional_targets) |et| {
        if (et.block < n_blocks and et.target < n_blocks) {
            succ_counts[et.block] += 1;
            pred_counts[et.target] += 1;
        }
    }
    const succ_off = try allocator.alloc(usize, n_blocks + 1);
    defer allocator.free(succ_off);
    succ_off[0] = 0;
    const pred_off = try allocator.alloc(usize, n_blocks + 1);
    defer allocator.free(pred_off);
    pred_off[0] = 0;
    for (0..n_blocks) |i| {
        succ_off[i + 1] = succ_off[i] + succ_counts[i];
        pred_off[i + 1] = pred_off[i] + pred_counts[i];
    }
    const succs = try allocator.alloc(u32, succ_off[n_blocks]);
    defer allocator.free(succs);
    const preds = try allocator.alloc(u32, pred_off[n_blocks]);
    defer allocator.free(preds);
    const cur_s = try allocator.dupe(usize, succ_off[0..n_blocks]);
    defer allocator.free(cur_s);
    const cur_p = try allocator.dupe(usize, pred_off[0..n_blocks]);
    defer allocator.free(cur_p);
    for (plan.graph.edges) |e| {
        if (e.from < n_blocks and e.to < n_blocks) {
            succs[cur_s[e.from]] = e.to;
            cur_s[e.from] += 1;
            preds[cur_p[e.to]] = e.from;
            cur_p[e.to] += 1;
        }
    }
    for (plan.graph.exceptional_targets) |et| {
        if (et.block < n_blocks and et.target < n_blocks) {
            succs[cur_s[et.block]] = et.target;
            cur_s[et.block] += 1;
            preds[cur_p[et.target]] = et.block;
            cur_p[et.target] += 1;
        }
    }

    const seen = try allocator.alloc(bool, n_blocks);
    defer allocator.free(seen);
    @memset(seen, false);
    const Visit = struct { b: u32, next: usize };
    var dfs: std.ArrayListUnmanaged(Visit) = .empty;
    defer dfs.deinit(allocator);
    var rpo: std.ArrayListUnmanaged(u32) = .empty;
    defer rpo.deinit(allocator);
    try dfs.ensureTotalCapacityPrecise(allocator, n_blocks);
    try rpo.ensureTotalCapacityPrecise(allocator, n_blocks);
    seen[0] = true;
    dfs.appendAssumeCapacity(.{ .b = 0, .next = succ_off[0] });
    while (dfs.items.len != 0) {
        const top = &dfs.items[dfs.items.len - 1];
        if (top.next < succ_off[top.b + 1]) {
            const child = succs[top.next];
            top.next += 1;
            if (!seen[child]) {
                seen[child] = true;
                dfs.appendAssumeCapacity(.{ .b = child, .next = succ_off[child] });
            }
        } else {
            rpo.appendAssumeCapacity(top.b);
            _ = dfs.pop();
        }
    }
    std.mem.reverse(u32, rpo.items);

    const rank = try allocator.alloc(u32, n_blocks);
    defer allocator.free(rank);
    @memset(rank, none);
    for (rpo.items, 0..) |b, ri| rank[b] = @intCast(ri);

    idom[0] = 0;
    var changed = true;
    var iter: usize = 0;
    while (changed and iter < n_blocks + 4) : (iter += 1) {
        changed = false;
        for (rpo.items[1..]) |bi| {
            var new_idom: u32 = none;
            for (preds[pred_off[bi]..pred_off[bi + 1]]) |p| {
                if (idom[p] == none) continue;
                if (new_idom == none) {
                    new_idom = p;
                } else {
                    var a = new_idom;
                    var b = p;
                    var guard: usize = 0;
                    while (a != b and a != none and b != none and guard < n_blocks * 2) : (guard += 1) {
                        while (a != none and b != none and rank[a] > rank[b]) a = idom[a];
                        while (a != none and b != none and rank[b] > rank[a]) b = idom[b];
                    }
                    new_idom = if (a == b and a != none) a else 0;
                }
            }
            if (new_idom != none and idom[bi] != new_idom) {
                idom[bi] = new_idom;
                changed = true;
            }
        }
    }
    return idom;
}

fn blockDominates(idom: []const u32, a: u32, b: u32) bool {
    if (a >= idom.len or b >= idom.len) return false;
    var cur = b;
    var steps: usize = 0;
    while (steps < idom.len) : (steps += 1) {
        if (cur == a) return true;
        const parent = idom[cur];
        if (parent == optimizer.Block.none or parent == cur) break;
        cur = parent;
    }
    return false;
}

/// Analyze a verified `optimizer.Plan` and compute per-node escape states,
/// scalar-replacement eligibility, and exact deopt materialization field tables.
pub fn analyze(plan: *const optimizer.Plan, allocator: std.mem.Allocator) std.mem.Allocator.Error!EscapePlan {
    const graph = &plan.graph;
    const nodes = graph.nodes;
    const n_nodes = nodes.len;

    const states = try allocator.alloc(EscapeState, n_nodes);
    errdefer allocator.free(states);
    @memset(states, .no_escape);

    // Resolve each node's canonical identity (`init_prop`/`array_append` chains
    // alias their originating `new_object`/`new_array` allocation).
    const canonical_id = try allocator.alloc(optimizer.ValueId, n_nodes);
    defer allocator.free(canonical_id);
    for (nodes, 0..) |node, i| {
        const id: optimizer.ValueId = @intCast(i);
        canonical_id[i] = originAlloc(nodes, id) orelse id;
        const is_tracked_load = switch (node.kind) {
            .get_prop => node.lhs < n_nodes and (nodes[canonical_id[node.lhs]].kind == .new_object or nodes[canonical_id[node.lhs]].kind == .new_array),
            .get_index => node.lhs < n_nodes and nodes[canonical_id[node.lhs]].kind == .new_array and constantArrayIndex(nodes, node.rhs) != null,
            else => false,
        };
        if (allocKindFor(node.kind) == null and node.kind != .block_argument and !is_tracked_load and canonical_id[i] == id) {
            states[i] = .global_escape;
        }
    }

    // Track `container -> stored_value` dependency edges so escaping containers
    // transitively mark stored allocations `.global_escape`.
    const DepEdge = struct { from: optimizer.ValueId, to: optimizer.ValueId };
    var dep_edges: std.ArrayListUnmanaged(DepEdge) = .empty;
    defer dep_edges.deinit(allocator);

    // Track whether an allocation is used in any operation that disqualifies
    // scalar replacement even if it does not globally escape.
    const scalar_ok = try allocator.alloc(bool, n_nodes);
    defer allocator.free(scalar_ok);
    for (nodes, 0..) |node, i| {
        scalar_ok[i] = (node.kind == .new_object or node.kind == .new_array);
    }

    // 1. Direct escape triggers from SSA operations.
    for (nodes) |node| {
        switch (node.kind) {
            .init_prop, .set_prop => {
                // `lhs` = target object (does NOT escape by itself);
                // `rhs` = stored value (escapes if `lhs` escapes!).
                if (node.lhs < n_nodes and node.rhs < n_nodes) {
                    try dep_edges.append(allocator, .{ .from = canonical_id[node.lhs], .to = canonical_id[node.rhs] });
                }
            },
            .get_prop => {
                // Reading a named property from `lhs` does not escape `lhs`,
                // but if the loaded value itself escapes (e.g. `return outer.p;`),
                // any allocation stored into `lhs[prop]` escapes transitively.
                if (node.lhs < n_nodes) {
                    const container = canonical_id[node.lhs];
                    if (nodes[container].kind == .new_object or nodes[container].kind == .new_array) {
                        for (nodes) |store_node| {
                            if ((store_node.kind == .init_prop or store_node.kind == .set_prop) and
                                store_node.lhs < n_nodes and canonical_id[store_node.lhs] == container and
                                store_node.immediate == node.immediate and store_node.rhs < n_nodes)
                            {
                                try dep_edges.append(allocator, .{ .from = node.id, .to = canonical_id[store_node.rhs] });
                            }
                        }
                    }
                }
            },
            .array_append => {
                // `lhs` = target array; `rhs` = appended element (escapes if `lhs` escapes!).
                if (node.lhs < n_nodes and node.rhs < n_nodes) {
                    try dep_edges.append(allocator, .{ .from = canonical_id[node.lhs], .to = canonical_id[node.rhs] });
                }
            },
            .get_index => {
                // Constant non-negative index read from a fresh `new_array` does not
                // escape the array; any dynamic index or non-array receiver fails closed.
                const recv_ok = node.lhs < n_nodes and nodes[canonical_id[node.lhs]].kind == .new_array;
                if (recv_ok and constantArrayIndex(nodes, node.rhs) != null) {
                    // Propagate escape from the loaded element value back to any
                    // element stored into this array container.
                    const container = canonical_id[node.lhs];
                    for (nodes) |store_node| {
                        if (store_node.kind == .array_append and store_node.lhs < n_nodes and
                            canonical_id[store_node.lhs] == container and store_node.rhs < n_nodes)
                        {
                            try dep_edges.append(allocator, .{ .from = node.id, .to = canonical_id[store_node.rhs] });
                        } else if (store_node.kind == .set_index and store_node.lhs < n_nodes and
                            canonical_id[store_node.lhs] == container and store_node.third < n_nodes)
                        {
                            try dep_edges.append(allocator, .{ .from = node.id, .to = canonical_id[store_node.third] });
                        }
                    }
                } else {
                    for ([_]optimizer.ValueId{ node.lhs, node.rhs }) |op_id| {
                        if (op_id != optimizer.ValueNode.none and op_id < n_nodes) {
                            const cid = canonical_id[op_id];
                            states[cid] = .global_escape;
                            scalar_ok[cid] = false;
                        }
                    }
                }
            },
            .set_index => {
                // Constant non-negative index write to a fresh `new_array` propagates
                // escape to the stored value without escaping the array itself.
                const recv_ok = node.lhs < n_nodes and nodes[canonical_id[node.lhs]].kind == .new_array;
                if (recv_ok and constantArrayIndex(nodes, node.rhs) != null and node.third < n_nodes) {
                    try dep_edges.append(allocator, .{ .from = canonical_id[node.lhs], .to = canonical_id[node.third] });
                } else {
                    for ([_]optimizer.ValueId{ node.lhs, node.rhs, node.third }) |op_id| {
                        if (op_id != optimizer.ValueNode.none and op_id < n_nodes) {
                            const cid = canonical_id[op_id];
                            states[cid] = .global_escape;
                            scalar_ok[cid] = false;
                        }
                    }
                }
            },
            .new_object, .new_array, .make_closure, .block_argument => {},
            .argument, .frame_slot, .constant, .undefined, .null, .true, .false => {},
            .branch_predicate => {
                // Truthiness of an object/array is always true, never leaks identity.
            },
            else => {
                // Conservative: any other consumer escapes all of its operands.
                for ([_]optimizer.ValueId{ node.lhs, node.rhs, node.third }) |op_id| {
                    if (op_id != optimizer.ValueNode.none and op_id < n_nodes) {
                        const cid = canonical_id[op_id];
                        states[cid] = .global_escape;
                        scalar_ok[cid] = false;
                    }
                }
            },
        }
    }

    // 2. Returns globally escape the returned value.
    for (graph.returns) |ret| {
        if (ret.value < n_nodes) {
            const cid = canonical_id[ret.value];
            states[cid] = .global_escape;
            scalar_ok[cid] = false;
        }
    }

    // 3. Block-argument edges propagate escape bidirectionally between incoming
    //    edge arguments and the target `block_argument`.
    for (graph.edges) |edge| {
        var ordinal: usize = 0;
        for (nodes) |phi| {
            if (phi.kind != .block_argument or phi.block != edge.to) continue;
            const slot = ordinal;
            ordinal += 1;
            if (slot >= edge.argument_count) break;
            const src = graph.edge_arguments[edge.first_argument + slot];
            if (src < n_nodes) {
                const csrc = canonical_id[src];
                try dep_edges.append(allocator, .{ .from = phi.id, .to = csrc });
                try dep_edges.append(allocator, .{ .from = csrc, .to = phi.id });
            }
        }
    }

    // 4. Frame states: `.throw_`/`.call`/`.abrupt_*`/`.finally_dispatch` hard-escape;
    //    `.block_entry`/`.effect`/`.continuation`/`.branch` require `.arg_escape`.
    const fs_ref_counts = try allocator.alloc(u32, n_nodes);
    defer allocator.free(fs_ref_counts);
    @memset(fs_ref_counts, 0);

    for (graph.frame_states) |fs| {
        const total = @as(usize, fs.local_count) + fs.stack_count;
        const hard_escape = switch (fs.kind) {
            .throw_, .call, .abrupt_return, .abrupt_jump, .finally_dispatch => true,
            .block_entry, .branch, .return_, .effect, .continuation => false,
        };
        for (graph.frame_state_values[fs.first_value .. fs.first_value + total]) |val_id| {
            if (val_id >= n_nodes) continue;
            const cid = canonical_id[val_id];
            if (allocKindFor(nodes[cid].kind) != null or nodes[cid].kind == .block_argument) {
                fs_ref_counts[cid] += 1;
                if (hard_escape) {
                    states[cid] = .global_escape;
                    scalar_ok[cid] = false;
                } else {
                    states[cid] = EscapeState.join(states[cid], .arg_escape);
                }
            }
        }
    }

    // 4b. Prototype getter/setter escape checks (must run before Step 5 so
    //     escaping receivers transitively escape their stored values):
    //     - Uninitialized `.get_prop` or `.set_prop` on `.new_object` (including
    //       through phis) can invoke `Object.prototype` getters/setters with
    //       `this === receiver`.
    //     - `.get_prop`/`.set_prop` on `.new_array` without a dominating own
    //       property init can observe `Array.prototype` accessors.
    //     - Out-of-bounds `.set_index` on `.new_array` (index >= count of
    //       dominating `.array_append` elements) can invoke indexed prototype
    //       setters.
    const idom = try computeEscapeIdoms(plan, allocator);
    defer allocator.free(idom);
    {
        for (nodes) |use_node| {
            if (use_node.lhs >= n_nodes) continue;
            if (use_node.kind == .get_prop or use_node.kind == .set_prop) {
                const cid = canonical_id[use_node.lhs];
                if (nodes[cid].kind == .block_argument) {
                    var unified: ?optimizer.ValueId = null;
                    var ok = true;
                    const slot = graph.blockArgumentOrdinal(cid);
                    if (slot) |s| {
                        for (graph.edges) |e| {
                            if (e.to != nodes[cid].block or s >= e.argument_count) continue;
                            const src = graph.edge_arguments[e.first_argument + s];
                            if (src >= n_nodes) {
                                ok = false;
                                break;
                            }
                            const cs = canonical_id[src];
                            if (cs == cid) continue;
                            if (unified) |u| {
                                if (u != cs) {
                                    ok = false;
                                    break;
                                }
                            } else unified = cs;
                        }
                    } else ok = false;
                    const target_cid = if (ok and unified != null and nodes[unified.?].kind == .new_object) unified.? else {
                        states[cid] = .global_escape;
                        scalar_ok[cid] = false;
                        continue;
                    };
                    var has_dom_init = false;
                    for (nodes) |init_node| {
                        if ((init_node.kind == .init_prop or init_node.kind == .set_prop) and
                            init_node.lhs < n_nodes and canonical_id[init_node.lhs] == target_cid and
                            init_node.immediate == use_node.immediate)
                        {
                            const dominates_use = if (init_node.block == use_node.block)
                                init_node.id < use_node.id
                            else
                                blockDominates(idom, init_node.block, use_node.block);
                            if (dominates_use) {
                                has_dom_init = true;
                                break;
                            }
                        }
                    }
                    if (!has_dom_init) {
                        states[target_cid] = .global_escape;
                        scalar_ok[target_cid] = false;
                        states[cid] = .global_escape;
                        scalar_ok[cid] = false;
                    }
                    continue;
                }
                if (nodes[cid].kind == .new_array) {
                    if (use_node.kind == .set_prop) {
                        states[cid] = .global_escape;
                        scalar_ok[cid] = false;
                    }
                    continue;
                }
                if (nodes[cid].kind != .new_object) continue;
                var has_dom_init = false;
                for (nodes) |init_node| {
                    if ((init_node.kind == .init_prop or init_node.kind == .set_prop) and
                        init_node.lhs < n_nodes and canonical_id[init_node.lhs] == cid and
                        init_node.immediate == use_node.immediate)
                    {
                        const dominates_use = if (init_node.block == use_node.block)
                            init_node.id < use_node.id
                        else
                            blockDominates(idom, init_node.block, use_node.block);
                        if (dominates_use) {
                            has_dom_init = true;
                            break;
                        }
                    }
                }
                if (!has_dom_init) {
                    states[cid] = .global_escape;
                    scalar_ok[cid] = false;
                }
            } else if (use_node.kind == .set_index) {
                const cid = canonical_id[use_node.lhs];
                if (nodes[cid].kind != .new_array) continue;
                const const_idx = constantArrayIndex(nodes, use_node.rhs) orelse continue;
                // Count dominating `array_append` nodes before `use_node`.
                var dom_appends: u32 = 0;
                for (nodes) |app_node| {
                    if (app_node.kind != .array_append or app_node.lhs >= n_nodes or canonical_id[app_node.lhs] != cid) continue;
                    const dominates_use = if (app_node.block == use_node.block)
                        app_node.id < use_node.id
                    else
                        blockDominates(idom, app_node.block, use_node.block);
                    if (dominates_use) dom_appends +|= 1;
                }
                if (const_idx >= dom_appends) {
                    states[cid] = .global_escape;
                    scalar_ok[cid] = false;
                }
            }
        }
    }

    // 5. Monotone fixed-point propagation along `dep_edges`.
    var changed = true;
    while (changed) {
        changed = false;
        for (dep_edges.items) |de| {
            const next = EscapeState.join(states[de.to], states[de.from]);
            if (next != states[de.to]) {
                states[de.to] = next;
                if (next == .global_escape) scalar_ok[de.to] = false;
                changed = true;
            }
        }
    }
    // Mirror canonical allocation state onto chained `init_prop`/`array_append` nodes,
    // and disqualify any allocation that flows through a multi-hop `block_argument` phi
    // chain mutated via `set_prop`/`set_index`/`array_append` (whose mutations cannot
    // be tracked in Step 6's `MaterializationDescriptor`, #173).
    const phi_disqualified = try allocator.alloc(bool, n_nodes);
    defer allocator.free(phi_disqualified);
    @memset(phi_disqualified, false);
    for (nodes) |use_node| {
        if (use_node.kind == .set_prop or use_node.kind == .set_index or use_node.kind == .array_append) {
            if (use_node.lhs < n_nodes and nodes[use_node.lhs].kind == .block_argument) {
                phi_disqualified[use_node.lhs] = true;
            }
        }
    }
    var disq_changed = true;
    while (disq_changed) {
        disq_changed = false;
        for (dep_edges.items) |edge| {
            if (edge.from < n_nodes and edge.to < n_nodes) {
                if (phi_disqualified[edge.from] and !phi_disqualified[edge.to]) {
                    phi_disqualified[edge.to] = true;
                    disq_changed = true;
                }
                if (nodes[edge.from].kind == .block_argument and nodes[edge.to].kind == .block_argument and
                    phi_disqualified[edge.to] and !phi_disqualified[edge.from])
                {
                    phi_disqualified[edge.from] = true;
                    disq_changed = true;
                }
            }
        }
    }
    for (0..n_nodes) |i| {
        if (phi_disqualified[i]) scalar_ok[canonical_id[i]] = false;
    }
    for (0..n_nodes) |i| {
        if (canonical_id[i] != i) states[i] = states[canonical_id[i]];
    }

    // 6. Build MaterializationDescriptors and ScalarField tables for every allocation.
    var descriptors: std.ArrayListUnmanaged(MaterializationDescriptor) = .empty;
    errdefer descriptors.deinit(allocator);
    var fields: std.ArrayListUnmanaged(ScalarField) = .empty;
    errdefer fields.deinit(allocator);

    var stats = Stats{};
    for (nodes, 0..) |node, i| {
        const ak = allocKindFor(node.kind) orelse continue;
        const id: optimizer.ValueId = @intCast(i);
        const st = states[i];
        stats.total_allocations += 1;
        switch (st) {
            .no_escape => stats.no_escape_allocations += 1,
            .arg_escape => stats.arg_escape_allocations += 1,
            .global_escape => stats.global_escape_allocations += 1,
        }

        var can_scalar = scalar_ok[i] and st != .global_escape;
        const first_field: u32 = @intCast(fields.items.len);
        if (can_scalar) {
            if (ak == .object) {
                for (nodes) |use_node| {
                    if ((use_node.kind == .init_prop or use_node.kind == .set_prop) and
                        use_node.lhs < n_nodes and canonical_id[use_node.lhs] == id)
                    {
                        // Writes in branches/loops outside the allocation's own block
                        // cannot be flattened into a single CFG-insensitive descriptor.
                        if (use_node.block != node.block) {
                            can_scalar = false;
                            fields.items.len = first_field;
                            break;
                        }
                        const key_idx: u32 = @intCast(use_node.immediate);
                        var updated = false;
                        for (fields.items[first_field..]) |*f| {
                            if (f.key_index == key_idx) {
                                f.value = use_node.rhs;
                                updated = true;
                                break;
                            }
                        }
                        if (!updated) {
                            try fields.append(allocator, .{ .key_index = key_idx, .value = use_node.rhs });
                        }
                    }
                }
            } else if (ak == .array) {
                var elem_idx: u32 = 0;
                for (nodes) |use_node| {
                    if (use_node.kind == .array_append and
                        use_node.lhs < n_nodes and canonical_id[use_node.lhs] == id)
                    {
                        if (use_node.block != node.block) {
                            can_scalar = false;
                            fields.items.len = first_field;
                            break;
                        }
                        try fields.append(allocator, .{ .key_index = elem_idx, .value = use_node.rhs });
                        elem_idx += 1;
                    } else if (use_node.kind == .set_index and
                        use_node.lhs < n_nodes and canonical_id[use_node.lhs] == id and
                        use_node.third < n_nodes)
                    {
                        if (use_node.block != node.block) {
                            can_scalar = false;
                            fields.items.len = first_field;
                            break;
                        }
                        if (constantArrayIndex(nodes, use_node.rhs)) |const_idx| {
                            // Sparse array writes create holes that flat descriptors cannot represent.
                            if (const_idx >= elem_idx) {
                                can_scalar = false;
                                fields.items.len = first_field;
                                break;
                            }
                            const key_idx: u32 = @intCast(const_idx);
                            var updated = false;
                            for (fields.items[first_field..]) |*f| {
                                if (f.key_index == key_idx) {
                                    f.value = use_node.third;
                                    updated = true;
                                    break;
                                }
                            }
                            if (!updated) {
                                try fields.append(allocator, .{ .key_index = key_idx, .value = use_node.third });
                            }
                        }
                    }
                }
            }
            if (can_scalar) {
                stats.scalar_replaceable_allocations += 1;
                stats.scalar_fields_planned += @intCast(fields.items.len - first_field);
                if (st == .arg_escape) stats.deopt_materializations_required += 1;
            }
        }

        try descriptors.append(allocator, .{
            .alloc_id = id,
            .kind = ak,
            .escape = st,
            .scalar_replaceable = can_scalar,
            .first_field = first_field,
            .field_count = @intCast(fields.items.len - first_field),
            .deopt_frame_state_refs = fs_ref_counts[i],
        });
    }

    return .{
        .allocator = allocator,
        .states = states,
        .descriptors = try descriptors.toOwnedSlice(allocator),
        .fields = try fields.toOwnedSlice(allocator),
        .stats = stats,
    };
}

// ============================================================================
// Bounded Monomorphic / Polymorphic Call-Site Profile & Inlining Budget (#468)
// ============================================================================

pub const CallSiteState = enum(u8) {
    uninitialized = 0,
    monomorphic = 1,
    polymorphic = 2,
    megamorphic = 3,
};

pub const CallTargetEntry = struct {
    callee_id: u64 = 0,
    shape_version: u64 = 0,
    realm_epoch: u32 = 0,
    call_count: u32 = 0,
};

/// Bounded 4-way polymorphic call-site profile with versioned callee/shape/realm
/// guard keys (transitions cleanly to `.megamorphic` without unbounded growth).
pub const CallSiteProfile = struct {
    pub const max_polymorphic_targets: usize = 4;

    state: CallSiteState = .uninitialized,
    target_count: u8 = 0,
    total_calls: u64 = 0,
    targets: [max_polymorphic_targets]CallTargetEntry = @splat(.{}),

    pub fn observe(self: *CallSiteProfile, callee_id: u64, shape_version: u64, realm_epoch: u32) void {
        self.total_calls +|= 1;
        if (self.state == .megamorphic) return;

        for (self.targets[0..self.target_count]) |*entry| {
            if (entry.callee_id == callee_id and entry.shape_version == shape_version and entry.realm_epoch == realm_epoch) {
                entry.call_count +|= 1;
                return;
            }
        }

        if (self.target_count < max_polymorphic_targets) {
            self.targets[self.target_count] = .{
                .callee_id = callee_id,
                .shape_version = shape_version,
                .realm_epoch = realm_epoch,
                .call_count = 1,
            };
            self.target_count += 1;
            self.state = if (self.target_count == 1) .monomorphic else .polymorphic;
        } else {
            self.state = .megamorphic;
        }
    }

    pub fn invalidateRealm(self: *CallSiteProfile, current_realm_epoch: u32) void {
        if (self.state == .uninitialized) return;
        var kept: u8 = 0;
        for (self.targets[0..self.target_count]) |entry| {
            if (entry.realm_epoch == current_realm_epoch) {
                self.targets[kept] = entry;
                kept += 1;
            }
        }
        self.target_count = kept;
        if (kept == 0) {
            self.state = .uninitialized;
        } else if (self.state != .megamorphic) {
            self.state = if (kept == 1) .monomorphic else .polymorphic;
        }
    }
};

pub const InliningConfig = struct {
    max_depth: u8 = 4,
    max_callee_bytecode: u32 = 128,
    max_total_inlined_bytecode: u32 = 512,
    max_polymorphic_inline_targets: u8 = 2,
    min_call_count: u64 = 8,
};

pub const CalleeSummary = struct {
    callee_id: u64,
    bytecode_len: u32,
    has_direct_eval: bool = false,
    has_with_statement: bool = false,
    is_generator_or_async: bool = false,
};

pub const InlineRejectReason = enum(u8) {
    unprofiled,
    cold_site,
    megamorphic,
    too_polymorphic,
    depth_limit,
    recursive_cycle,
    callee_too_large,
    total_budget_exceeded,
    callee_has_dynamic_scope,
    callee_suspendable,
};

pub const InlineDecision = union(enum) {
    inline_monomorphic: CallTargetEntry,
    inline_polymorphic: u8,
    reject: InlineRejectReason,
};

/// Deterministic code-growth, depth, and recursion-cycle controller for
/// guarded call inlining (#468).
pub const InliningBudget = struct {
    config: InliningConfig = .{},
    total_inlined_bytecode: u32 = 0,
    active_stack: [16]u64 = @splat(0),
    active_depth: u8 = 0,

    pub fn init(root_callee_id: u64, config: InliningConfig) InliningBudget {
        var b = InliningBudget{ .config = config };
        b.active_stack[0] = root_callee_id;
        b.active_depth = 1;
        return b;
    }

    pub fn decide(self: *const InliningBudget, profile: *const CallSiteProfile, callee: CalleeSummary) InlineDecision {
        if (profile.state == .uninitialized or profile.target_count == 0) return .{ .reject = .unprofiled };
        if (profile.state == .megamorphic) return .{ .reject = .megamorphic };
        if (profile.total_calls < self.config.min_call_count) return .{ .reject = .cold_site };
        if (profile.target_count > self.config.max_polymorphic_inline_targets) return .{ .reject = .too_polymorphic };
        if (self.active_depth > self.config.max_depth) return .{ .reject = .depth_limit };
        if (callee.has_direct_eval or callee.has_with_statement) return .{ .reject = .callee_has_dynamic_scope };
        if (callee.is_generator_or_async) return .{ .reject = .callee_suspendable };
        for (self.active_stack[0..self.active_depth]) |active_id| {
            if (active_id == callee.callee_id) return .{ .reject = .recursive_cycle };
        }
        if (callee.bytecode_len > self.config.max_callee_bytecode) return .{ .reject = .callee_too_large };
        const projected = std.math.add(u32, self.total_inlined_bytecode, callee.bytecode_len) catch
            return .{ .reject = .total_budget_exceeded };
        if (projected > self.config.max_total_inlined_bytecode) return .{ .reject = .total_budget_exceeded };

        return if (profile.state == .monomorphic)
            .{ .inline_monomorphic = profile.targets[0] }
        else
            .{ .inline_polymorphic = profile.target_count };
    }

    pub fn pushInlined(self: *InliningBudget, callee: CalleeSummary) bool {
        if (self.active_depth >= self.active_stack.len) return false;
        self.active_stack[self.active_depth] = callee.callee_id;
        self.active_depth += 1;
        self.total_inlined_bytecode +|= callee.bytecode_len;
        return true;
    }

    pub fn popInlined(self: *InliningBudget) void {
        std.debug.assert(self.active_depth > 1);
        self.active_depth -= 1;
    }
};

test "escape analysis separates scalar-replaceable objects from returned, transitive, and identity-compared escapes (#468 / #1230)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // 1. Non-escaping local object: `const o = { x: p0, y: 2 }; return o.x + o.y;`
    //    `o` escapes ONLY into pre-effect frame states -> `.arg_escape` with
    //    `scalar_replaceable = true` and exact 2-field MaterializationDescriptor!
    {
        var chunk = bc.Chunk.init(a);
        chunk.param_count = 1;
        chunk.local_count = 2;
        const nx = try chunk.addName("x");
        const ny = try chunk.addName("y");
        const k2 = try chunk.addConst(RuntimeValue.num(2));
        _ = try chunk.emit(.new_object, 0);
        _ = try chunk.emit(.load_local, 0);
        _ = try chunk.emit(.init_prop, nx);
        _ = try chunk.emit(.load_const, k2);
        _ = try chunk.emit(.init_prop, ny);
        _ = try chunk.emit(.store_local, 1);
        _ = try chunk.emit(.pop, 0);
        _ = try chunk.emit(.load_local, 1);
        _ = try chunk.emit(.get_prop, nx);
        _ = try chunk.emit(.load_local, 1);
        _ = try chunk.emit(.get_prop, ny);
        _ = try chunk.emit(.add, 0);
        _ = try chunk.emit(.ret, 0);

        var plan = try optimizer.build(&chunk, std.testing.allocator);
        defer plan.deinit();
        try plan.verify(.function);

        var eplan = try analyze(&plan, std.testing.allocator);
        defer eplan.deinit();
        try eplan.verify(&plan);

        try std.testing.expectEqual(@as(u32, 1), eplan.stats.total_allocations);
        try std.testing.expectEqual(@as(u32, 1), eplan.stats.scalar_replaceable_allocations);
        try std.testing.expectEqual(@as(u32, 2), eplan.stats.scalar_fields_planned);
        const desc = eplan.descriptors[0];
        try std.testing.expectEqual(AllocKind.object, desc.kind);
        try std.testing.expect(desc.scalar_replaceable);
        try std.testing.expect(desc.escape != .global_escape);
        const flds = eplan.fieldsOf(desc);
        try std.testing.expectEqual(@as(usize, 2), flds.len);
        try std.testing.expectEqual(nx, flds[0].key_index);
        try std.testing.expectEqual(ny, flds[1].key_index);
    }

    // 2. Transitive escape: `const inner = { a: 1 }; const outer = { b: inner }; return outer;`
    //    BOTH `outer` and `inner` MUST become `.global_escape` (`scalar_replaceable = false`).
    {
        var chunk = bc.Chunk.init(a);
        chunk.param_count = 0;
        chunk.local_count = 1;
        const na = try chunk.addName("a");
        const nb = try chunk.addName("b");
        const k1 = try chunk.addConst(RuntimeValue.num(1));
        _ = try chunk.emit(.new_object, 0); // inner
        _ = try chunk.emit(.load_const, k1);
        _ = try chunk.emit(.init_prop, na);
        _ = try chunk.emit(.store_local, 0);
        _ = try chunk.emit(.pop, 0);
        _ = try chunk.emit(.new_object, 0); // outer
        _ = try chunk.emit(.load_local, 0);
        _ = try chunk.emit(.init_prop, nb);
        _ = try chunk.emit(.ret, 0);

        var plan = try optimizer.build(&chunk, std.testing.allocator);
        defer plan.deinit();
        try plan.verify(.function);

        var eplan = try analyze(&plan, std.testing.allocator);
        defer eplan.deinit();
        try eplan.verify(&plan);

        try std.testing.expectEqual(@as(u32, 2), eplan.stats.total_allocations);
        try std.testing.expectEqual(@as(u32, 2), eplan.stats.global_escape_allocations);
        try std.testing.expectEqual(@as(u32, 0), eplan.stats.scalar_replaceable_allocations);

        // Negative verifier check: forging `.no_escape` on a returned allocation fails verify().
        const ret_alloc = originAlloc(plan.graph.nodes, plan.graph.returns[0].value).?;
        eplan.states[ret_alloc] = .no_escape;
        try std.testing.expectError(error.EscapingReturnNotMarked, eplan.verify(&plan));
    }

    // 3. Identity-comparison escape: `const o = { x: 1 }; return o === o;`
    //    Observable object identity MUST force `.global_escape`.
    {
        var chunk = bc.Chunk.init(a);
        chunk.param_count = 0;
        chunk.local_count = 1;
        const nx = try chunk.addName("x");
        const k1 = try chunk.addConst(RuntimeValue.num(1));
        _ = try chunk.emit(.new_object, 0);
        _ = try chunk.emit(.load_const, k1);
        _ = try chunk.emit(.init_prop, nx);
        _ = try chunk.emit(.store_local, 0);
        _ = try chunk.emit(.load_local, 0);
        _ = try chunk.emit(.eq_strict, 0);
        _ = try chunk.emit(.ret, 0);

        var plan = try optimizer.build(&chunk, std.testing.allocator);
        defer plan.deinit();
        try plan.verify(.function);

        var eplan = try analyze(&plan, std.testing.allocator);
        defer eplan.deinit();
        try eplan.verify(&plan);

        try std.testing.expectEqual(@as(u32, 1), eplan.stats.global_escape_allocations);
        try std.testing.expectEqual(@as(u32, 0), eplan.stats.scalar_replaceable_allocations);
    }
}

test "CallSiteProfile bounded polymorphism and InliningBudget recursion/size/dynamic-scope guards (#468 / #1230)" {
    var prof = CallSiteProfile{};
    try std.testing.expectEqual(CallSiteState.uninitialized, prof.state);

    // 1. Monomorphic warmup -> inline allowed.
    for (0..10) |_| prof.observe(100, 1, 1);
    try std.testing.expectEqual(CallSiteState.monomorphic, prof.state);
    try std.testing.expectEqual(@as(u8, 1), prof.target_count);

    var budget = InliningBudget.init(1, .{
        .max_depth = 2,
        .max_callee_bytecode = 64,
        .max_total_inlined_bytecode = 100,
        .max_polymorphic_inline_targets = 2,
        .min_call_count = 8,
    });
    const small_callee = CalleeSummary{ .callee_id = 100, .bytecode_len = 48 };
    try std.testing.expect(budget.decide(&prof, small_callee) == .inline_monomorphic);

    // 2. Recursion cycle rejected immediately after pushing callee 100.
    try std.testing.expect(budget.pushInlined(small_callee));
    try std.testing.expectEqual(InlineDecision{ .reject = .recursive_cycle }, budget.decide(&prof, small_callee));
    budget.popInlined();

    // 3. Eval/with, suspendable, and oversized callees rejected.
    try std.testing.expectEqual(
        InlineDecision{ .reject = .callee_has_dynamic_scope },
        budget.decide(&prof, .{ .callee_id = 101, .bytecode_len = 24, .has_direct_eval = true }),
    );
    try std.testing.expectEqual(
        InlineDecision{ .reject = .callee_suspendable },
        budget.decide(&prof, .{ .callee_id = 102, .bytecode_len = 24, .is_generator_or_async = true }),
    );
    try std.testing.expectEqual(
        InlineDecision{ .reject = .callee_too_large },
        budget.decide(&prof, .{ .callee_id = 103, .bytecode_len = 96 }),
    );

    // 4. Polymorphic (2 targets -> allowed), then 3 -> too_polymorphic, then 5 -> megamorphic.
    prof.observe(200, 1, 1);
    try std.testing.expectEqual(CallSiteState.polymorphic, prof.state);
    try std.testing.expectEqual(InlineDecision{ .inline_polymorphic = 2 }, budget.decide(&prof, .{ .callee_id = 200, .bytecode_len = 32 }));

    prof.observe(300, 1, 1);
    try std.testing.expectEqual(InlineDecision{ .reject = .too_polymorphic }, budget.decide(&prof, .{ .callee_id = 300, .bytecode_len = 32 }));

    prof.observe(400, 1, 1);
    prof.observe(500, 1, 1);
    try std.testing.expectEqual(CallSiteState.megamorphic, prof.state);
    try std.testing.expectEqual(InlineDecision{ .reject = .megamorphic }, budget.decide(&prof, .{ .callee_id = 500, .bytecode_len = 32 }));

    // 5. Realm invalidation clears stale epoch entries cleanly.
    prof.invalidateRealm(2);
    try std.testing.expectEqual(CallSiteState.uninitialized, prof.state);
    try std.testing.expectEqual(@as(u8, 0), prof.target_count);
}
