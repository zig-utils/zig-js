//! Sound Scalar Replacement of Aggregates (SRA), load-to-init/store forwarding,
//! and exact point-in-time per-FrameState deopt materialization planning over
//! verified `optimizer.Plan` + `escape_analysis.EscapePlan` (#468 / #469 / #1241).
//!
//! No-workaround soundness guarantees:
//! - Only allocations proven `scalar_replaceable == true` and `!= .global_escape`
//!   by `escape_analysis` are eligible.
//! - Any `__proto__` property access/mutation, `array_append_hole`, missing
//!   property load (which could observe `Object.prototype`), non-`length` array
//!   property load, dynamic or out-of-bounds array index, or write outside the
//!   allocation's defining block fails closed and keeps the heap allocation.
//! - Every `get_prop` / `get_index` load on a scalar-replaced allocation forwards
//!   to the exact dominating SSA `ValueId` (or static `array.length` constant).
//! - Every `FrameState` referencing an eliminated allocation receives an exact
//!   **point-in-time** `FrameStateMaterialization` snapshot (`op.origin < fs.origin`
//!   in the allocation block; end-of-block state in strictly dominated blocks) so
//!   side exits materialize `{ x: 1 }` before `o.x = 2` and `{ x: 2 }` after.
//! - `ScalarReplacementPlan.verify(plan, escape_plan, chunk)` independently
//!   re-checks every elimination, forwarded load, and deopt materialization.

const std = @import("std");
const optimizer = @import("optimizer.zig");
const escape_analysis = @import("escape_analysis.zig");
const bc = @import("../bytecode.zig");
const RuntimeValue = @import("../value.zig").Value;

pub const ForwardKind = enum(u8) {
    /// `get_prop(obj, key)` forwarded directly to an SSA scalar `ValueId`.
    object_prop_load = 0,
    /// `get_index(arr, const_k)` forwarded directly to an SSA scalar `ValueId`.
    array_element_load = 1,
    /// `get_prop(arr, "length")` folded directly to exact constant `const_length`.
    array_length_const = 2,
};

pub const ForwardedLoad = struct {
    load_node: optimizer.ValueId,
    alloc_id: optimizer.ValueId,
    kind: ForwardKind,
    /// Property name index for `.object_prop_load`, or element index `k` for `.array_element_load`.
    key_index: u32 = 0,
    /// Replacement SSA `ValueId` (`ValueNode.none` for `.array_length_const`).
    replacement_value: optimizer.ValueId = optimizer.ValueNode.none,
    /// Static element count when `kind == .array_length_const`.
    const_length: u32 = 0,
};

pub const EliminatedAlloc = struct {
    alloc_id: optimizer.ValueId,
    kind: escape_analysis.AllocKind,
    alloc_block: u32,
    eliminated_init_and_store_ops: u32,
    forwarded_load_count: u32,
    deopt_snapshots_planned: u32,
};

pub const MaterializedField = struct {
    /// Property name index (`chunk.names`) for `.object`, or element index for `.array`.
    key_index: u32,
    /// Exact SSA `ValueId` live in this slot at the target `FrameState`.
    value: optimizer.ValueId,
};

pub const FrameStateMaterialization = struct {
    frame_state_index: u32,
    alloc_id: optimizer.ValueId,
    kind: escape_analysis.AllocKind,
    first_field: u32,
    field_count: u32,
    /// Exact array length at this `FrameState` (0 for `.object`).
    array_length: u32 = 0,
};

pub const Stats = struct {
    candidates_considered: u32 = 0,
    allocations_eliminated: u32 = 0,
    allocations_disqualified: u32 = 0,
    init_and_store_ops_eliminated: u32 = 0,
    object_loads_forwarded: u32 = 0,
    array_element_loads_forwarded: u32 = 0,
    array_length_loads_folded: u32 = 0,
    frame_state_materializations: u32 = 0,

    pub fn totalLoadsForwarded(self: Stats) u32 {
        return self.object_loads_forwarded + self.array_element_loads_forwarded + self.array_length_loads_folded;
    }
};

pub const VerifyError = error{
    EscapingAllocationEliminated,
    ProtoKeyNotAllowed,
    InvalidForwardedLoad,
    MissingDeoptMaterialization,
    InvalidMaterializationSnapshot,
};

pub const ScalarReplacementPlan = struct {
    allocator: std.mem.Allocator,
    eliminated_allocs: []EliminatedAlloc,
    eliminated_ops: []optimizer.ValueId,
    forwarded_loads: []ForwardedLoad,
    deopt_materializations: []FrameStateMaterialization,
    materialized_fields: []MaterializedField,
    stats: Stats,

    pub fn deinit(self: *ScalarReplacementPlan) void {
        self.allocator.free(self.eliminated_allocs);
        self.allocator.free(self.eliminated_ops);
        self.allocator.free(self.forwarded_loads);
        self.allocator.free(self.deopt_materializations);
        self.allocator.free(self.materialized_fields);
        self.* = undefined;
    }

    pub fn isAllocEliminated(self: *const ScalarReplacementPlan, alloc_id: optimizer.ValueId) bool {
        for (self.eliminated_allocs) |ea| {
            if (ea.alloc_id == alloc_id) return true;
        }
        return false;
    }

    pub fn forwardedFor(self: *const ScalarReplacementPlan, load_node: optimizer.ValueId) ?ForwardedLoad {
        for (self.forwarded_loads) |fl| {
            if (fl.load_node == load_node) return fl;
        }
        return null;
    }

    pub fn materializationAt(
        self: *const ScalarReplacementPlan,
        frame_state_index: u32,
        alloc_id: optimizer.ValueId,
    ) ?FrameStateMaterialization {
        for (self.deopt_materializations) |m| {
            if (m.frame_state_index == frame_state_index and m.alloc_id == alloc_id) return m;
        }
        return null;
    }

    pub fn fieldsOf(self: *const ScalarReplacementPlan, mat: FrameStateMaterialization) []const MaterializedField {
        return self.materialized_fields[mat.first_field .. mat.first_field + mat.field_count];
    }

    /// Independently verify every scalar replacement, forwarded load, and
    /// point-in-time deopt materialization snapshot against `plan`, `escape_plan`,
    /// and `chunk`.
    pub fn verify(
        self: *const ScalarReplacementPlan,
        plan: *const optimizer.Plan,
        escape_plan: *const escape_analysis.EscapePlan,
        chunk: *const bc.Chunk,
    ) (VerifyError || std.mem.Allocator.Error)!void {
        const graph = &plan.graph;
        const nodes = graph.nodes;
        const n_nodes = nodes.len;
        const n_blocks = plan.blocks.len;

        var dom = try DomTree.init(plan, self.allocator);
        defer dom.deinit();

        const canon = try buildCanonicalAllocMap(plan, self.allocator);
        defer self.allocator.free(canon);

        // 1. Verify every eliminated allocation against `escape_plan`.
        const is_elim = try self.allocator.alloc(bool, n_nodes);
        defer self.allocator.free(is_elim);
        @memset(is_elim, false);

        for (self.eliminated_allocs) |ea| {
            if (ea.alloc_id >= n_nodes or ea.alloc_block >= n_blocks)
                return error.EscapingAllocationEliminated;
            if (is_elim[ea.alloc_id]) return error.EscapingAllocationEliminated;
            const desc = escape_plan.descriptorFor(ea.alloc_id) orelse return error.EscapingAllocationEliminated;
            if (!desc.scalar_replaceable or desc.escape == .global_escape or desc.kind != ea.kind)
                return error.EscapingAllocationEliminated;
            if (nodes[ea.alloc_id].block != ea.alloc_block)
                return error.EscapingAllocationEliminated;
            is_elim[ea.alloc_id] = true;
        }

        // 2. Verify no eliminated allocation ever touches `__proto__`, mutates outside
        //    `alloc_block`, or is referenced in `rhs`/`third` of a surviving (non-eliminated) node.
        for (nodes) |node| {
            switch (node.kind) {
                .init_prop, .set_prop, .get_prop => {
                    if (node.lhs < n_nodes) {
                        const cid = canon[node.lhs];
                        if (cid < n_nodes and is_elim[cid]) {
                            if (isProtoName(chunk, node.immediate)) return error.ProtoKeyNotAllowed;
                            if ((node.kind == .init_prop or node.kind == .set_prop) and node.block != nodes[cid].block)
                                return error.EscapingAllocationEliminated;
                        }
                    }
                },
                .array_append, .set_index => {
                    if (node.lhs < n_nodes) {
                        const cid = canon[node.lhs];
                        if (cid < n_nodes and is_elim[cid] and node.block != nodes[cid].block)
                            return error.EscapingAllocationEliminated;
                    }
                },
                else => {},
            }
            if (node.kind == .block_argument) continue;
            // Any reference to an eliminated allocation in `rhs` or `third` is ONLY
            // sound when stored into a container that is ALSO eliminated!
            for ([_]optimizer.ValueId{ node.rhs, node.third }) |op_id| {
                if (op_id == optimizer.ValueNode.none or op_id >= n_nodes) continue;
                const op_cid = canon[op_id];
                if (op_cid >= n_nodes or !is_elim[op_cid]) continue;
                const stored_into_elim_container = switch (node.kind) {
                    .init_prop, .set_prop, .array_append => op_id == node.rhs and node.lhs < n_nodes and canon[node.lhs] < n_nodes and is_elim[canon[node.lhs]],
                    .set_index => op_id == node.third and node.lhs < n_nodes and canon[node.lhs] < n_nodes and is_elim[canon[node.lhs]],
                    else => false,
                };
                if (!stored_into_elim_container) return error.EscapingAllocationEliminated;
            }
        }

        // 3. Verify every forwarded load.
        const seen_load = try self.allocator.alloc(bool, n_nodes);
        defer self.allocator.free(seen_load);
        @memset(seen_load, false);

        for (self.forwarded_loads) |fl| {
            if (fl.load_node >= n_nodes or fl.alloc_id >= n_nodes) return error.InvalidForwardedLoad;
            if (!is_elim[fl.alloc_id] or seen_load[fl.load_node]) return error.InvalidForwardedLoad;
            seen_load[fl.load_node] = true;

            const load_n = nodes[fl.load_node];
            if (load_n.lhs >= n_nodes or canon[load_n.lhs] != fl.alloc_id) return error.InvalidForwardedLoad;
            const alloc_block = nodes[fl.alloc_id].block;
            if (load_n.block >= n_blocks or !dom.dominates(alloc_block, load_n.block))
                return error.InvalidForwardedLoad;

            switch (fl.kind) {
                .object_prop_load => {
                    if (load_n.kind != .get_prop or nodes[fl.alloc_id].kind != .new_object)
                        return error.InvalidForwardedLoad;
                    if (load_n.immediate != fl.key_index or isProtoName(chunk, fl.key_index))
                        return error.ProtoKeyNotAllowed;
                    if (fl.replacement_value >= n_nodes) return error.InvalidForwardedLoad;
                    if (!valueAvailableAtNode(&dom, nodes, fl.replacement_value, fl.load_node))
                        return error.InvalidForwardedLoad;
                },
                .array_element_load => {
                    if (load_n.kind != .get_index or nodes[fl.alloc_id].kind != .new_array)
                        return error.InvalidForwardedLoad;
                    const idx = constantArrayIndex(nodes, load_n.rhs) orelse return error.InvalidForwardedLoad;
                    if (idx != fl.key_index or fl.replacement_value >= n_nodes)
                        return error.InvalidForwardedLoad;
                    if (!valueAvailableAtNode(&dom, nodes, fl.replacement_value, fl.load_node))
                        return error.InvalidForwardedLoad;
                },
                .array_length_const => {
                    if (load_n.kind != .get_prop or nodes[fl.alloc_id].kind != .new_array)
                        return error.InvalidForwardedLoad;
                    if (!isLengthName(chunk, load_n.immediate)) return error.InvalidForwardedLoad;
                    if (fl.replacement_value != optimizer.ValueNode.none) return error.InvalidForwardedLoad;
                },
            }
        }

        // 4. Verify every FrameState referencing an eliminated allocation has an exact
        //    point-in-time materialization snapshot with valid, available SSA field values,
        //    and any nested eliminated allocation referenced in a field is materialized
        //    before its enclosing container at that same FrameState.
        for (self.deopt_materializations, 0..) |mat, mat_idx| {
            if (mat.frame_state_index >= graph.frame_states.len or mat.alloc_id >= n_nodes)
                return error.InvalidMaterializationSnapshot;
            if (!is_elim[mat.alloc_id]) return error.InvalidMaterializationSnapshot;
            if (mat.first_field > self.materialized_fields.len or
                mat.field_count > self.materialized_fields.len - mat.first_field)
                return error.InvalidMaterializationSnapshot;

            const fs = graph.frame_states[mat.frame_state_index];
            const alloc_node = nodes[mat.alloc_id];
            if (fs.block >= n_blocks or !dom.dominates(alloc_node.block, fs.block))
                return error.InvalidMaterializationSnapshot;
            if (fs.block == alloc_node.block and fs.origin <= alloc_node.origin)
                return error.InvalidMaterializationSnapshot;
            for (self.fieldsOf(mat)) |f| {
                if (f.value >= n_nodes) return error.InvalidMaterializationSnapshot;
                if (!valueAvailableAtOrigin(&dom, nodes, f.value, fs.block, fs.origin))
                    return error.InvalidMaterializationSnapshot;
                const f_cid = canon[f.value];
                if (f_cid < n_nodes and is_elim[f_cid]) {
                    var found_earlier = false;
                    for (self.deopt_materializations[0..mat_idx]) |prev_mat| {
                        if (prev_mat.frame_state_index == mat.frame_state_index and prev_mat.alloc_id == f_cid) {
                            found_earlier = true;
                            break;
                        }
                    }
                    if (!found_earlier) return error.MissingDeoptMaterialization;
                }
            }
        }

        var expected_fields: std.ArrayListUnmanaged(MaterializedField) = .empty;
        defer expected_fields.deinit(self.allocator);

        for (graph.frame_states, 0..) |fs, fs_idx| {
            const total = @as(usize, fs.local_count) + fs.stack_count;
            const vals = graph.frame_state_values[fs.first_value .. fs.first_value + total];
            for (vals) |v| {
                if (v >= n_nodes) continue;
                const cid = canon[v];
                if (cid >= n_nodes or !is_elim[cid]) continue;

                const mat = self.materializationAt(@intCast(fs_idx), cid) orelse
                    return error.MissingDeoptMaterialization;

                expected_fields.clearRetainingCapacity();
                const expected_len = try reconstructFieldsAtPoint(
                    nodes,
                    canon,
                    cid,
                    fs.block,
                    fs.origin,
                    &expected_fields,
                    self.allocator,
                );
                const actual_fields = self.fieldsOf(mat);
                if (actual_fields.len != expected_fields.items.len)
                    return error.InvalidMaterializationSnapshot;
                if (nodes[cid].kind == .new_array and mat.array_length != expected_len)
                    return error.InvalidMaterializationSnapshot;
                for (actual_fields, expected_fields.items) |a, e| {
                    if (a.key_index != e.key_index or a.value != e.value)
                        return error.InvalidMaterializationSnapshot;
                }
            }
        }
    }
};

const DomTree = struct {
    allocator: std.mem.Allocator,
    n_blocks: usize,
    root: u32,
    idom: []u32,

    fn deinit(self: *DomTree) void {
        self.allocator.free(self.idom);
        self.* = undefined;
    }

    fn dominates(self: *const DomTree, a: u32, b: u32) bool {
        const none = optimizer.Block.none;
        var cur = b;
        while (cur != self.root and cur != none) {
            if (cur == a) return true;
            cur = self.idom[cur];
        }
        return a == self.root and cur == self.root;
    }

    fn init(plan: *const optimizer.Plan, allocator: std.mem.Allocator) std.mem.Allocator.Error!DomTree {
        const n_blocks = plan.blocks.len;
        const none = optimizer.Block.none;
        const root: u32 = @intCast(n_blocks);
        const vcount = n_blocks + 1;

        const Arc = struct { from: u32, to: u32 };
        var arcs: std.ArrayListUnmanaged(Arc) = .empty;
        defer arcs.deinit(allocator);
        for (plan.graph.edges) |e| {
            const from = if (e.from == none) root else e.from;
            if (e.to < n_blocks and from < vcount) try arcs.append(allocator, .{ .from = from, .to = e.to });
        }
        for (plan.graph.exceptional_targets) |t| {
            if (t.block < n_blocks and t.target < n_blocks) try arcs.append(allocator, .{ .from = t.block, .to = t.target });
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

        return .{
            .allocator = allocator,
            .n_blocks = n_blocks,
            .root = root,
            .idom = idom,
        };
    }
};

fn isLeaf(kind: optimizer.ValueKind) bool {
    return switch (kind) {
        .argument, .frame_slot, .constant, .undefined, .null, .true, .false => true,
        else => false,
    };
}

fn isProtoName(chunk: *const bc.Chunk, name_idx: u64) bool {
    if (name_idx >= chunk.names.items.len) return true; // fail closed on invalid index
    return std.mem.eql(u8, chunk.names.items[@intCast(name_idx)], "__proto__");
}

fn isLengthName(chunk: *const bc.Chunk, name_idx: u64) bool {
    if (name_idx >= chunk.names.items.len) return false;
    return std.mem.eql(u8, chunk.names.items[@intCast(name_idx)], "length");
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

fn valueAvailableAtNode(
    dom: *const DomTree,
    nodes: []const optimizer.ValueNode,
    val_id: optimizer.ValueId,
    use_id: optimizer.ValueId,
) bool {
    if (val_id >= nodes.len or use_id >= nodes.len) return false;
    const vn = nodes[val_id];
    if (isLeaf(vn.kind)) return true;
    const un = nodes[use_id];
    if (vn.block >= dom.n_blocks or un.block >= dom.n_blocks) return false;
    if (vn.block == un.block) return val_id < use_id;
    return dom.dominates(vn.block, un.block);
}

fn valueAvailableAtOrigin(
    dom: *const DomTree,
    nodes: []const optimizer.ValueNode,
    val_id: optimizer.ValueId,
    block: u32,
    origin: u32,
) bool {
    if (val_id >= nodes.len or block >= dom.n_blocks) return false;
    const vn = nodes[val_id];
    if (isLeaf(vn.kind)) return true;
    if (vn.block >= dom.n_blocks) return false;
    if (vn.block == block) return vn.origin < origin or vn.kind == .block_argument;
    return dom.dominates(vn.block, block);
}

/// Resolve each node's canonical allocation identity through `init_prop` /
/// `array_append` chains AND unanimous incoming `block_argument` pass-throughs.
fn buildCanonicalAllocMap(plan: *const optimizer.Plan, allocator: std.mem.Allocator) std.mem.Allocator.Error![]optimizer.ValueId {
    const graph = &plan.graph;
    const nodes = graph.nodes;
    const n_nodes = nodes.len;
    const canon = try allocator.alloc(optimizer.ValueId, n_nodes);
    errdefer allocator.free(canon);

    for (nodes, 0..) |_, i| {
        const id: optimizer.ValueId = @intCast(i);
        canon[i] = escape_analysis.originAlloc(nodes, id) orelse id;
    }

    // Propagate unanimous `block_argument` aliases (e.g., an object created in
    // block 0 and read inside dominated branch block 1).
    var changed = true;
    var iter: usize = 0;
    while (changed and iter < 8) : (iter += 1) {
        changed = false;
        for (nodes, 0..) |node, i| {
            if (node.kind != .block_argument) continue;
            const slot = graph.blockArgumentOrdinal(@intCast(i)) orelse continue;
            var unified: ?optimizer.ValueId = null;
            var ok = true;
            for (graph.edges) |e| {
                if (e.to != node.block or slot >= e.argument_count) continue;
                const src = graph.edge_arguments[e.first_argument + slot];
                if (src >= n_nodes) {
                    ok = false;
                    break;
                }
                const cs = canon[src];
                if (cs == i) continue;
                if (unified) |u| {
                    if (u != cs) {
                        ok = false;
                        break;
                    }
                } else {
                    unified = cs;
                }
            }
            if (ok) {
                if (unified) |u| {
                    if (canon[i] != u) {
                        canon[i] = u;
                        changed = true;
                    }
                }
            }
        }
    }
    return canon;
}

fn upsertField(
    fields: *std.ArrayListUnmanaged(MaterializedField),
    allocator: std.mem.Allocator,
    key_index: u32,
    val: optimizer.ValueId,
) std.mem.Allocator.Error!void {
    for (fields.items) |*f| {
        if (f.key_index == key_index) {
            f.value = val;
            return;
        }
    }
    try fields.append(allocator, .{ .key_index = key_index, .value = val });
}

fn lookupField(fields: []const MaterializedField, key_index: u32) ?optimizer.ValueId {
    for (fields) |f| {
        if (f.key_index == key_index) return f.value;
    }
    return null;
}

/// Reconstruct the exact live fields of `alloc_id` at program point `(block, origin)`.
/// Returns the exact array length (0 for `.object`).
fn reconstructFieldsAtPoint(
    nodes: []const optimizer.ValueNode,
    canon: []const optimizer.ValueId,
    alloc_id: optimizer.ValueId,
    block: u32,
    origin: u32,
    out_fields: *std.ArrayListUnmanaged(MaterializedField),
    allocator: std.mem.Allocator,
) std.mem.Allocator.Error!u32 {
    const alloc_node = nodes[alloc_id];
    const in_alloc_block = (block == alloc_node.block);
    if (in_alloc_block and origin <= alloc_node.origin) return 0;
    var elem_count: u32 = 0;

    for (nodes) |n| {
        if (n.block != alloc_node.block) continue;
        if (in_alloc_block and n.origin >= origin) continue;
        if (n.lhs >= nodes.len or canon[n.lhs] != alloc_id) continue;

        if (alloc_node.kind == .new_object) {
            if (n.kind == .init_prop or n.kind == .set_prop) {
                try upsertField(out_fields, allocator, @intCast(n.immediate), n.rhs);
            }
        } else if (alloc_node.kind == .new_array) {
            if (n.kind == .array_append) {
                try upsertField(out_fields, allocator, elem_count, n.rhs);
                elem_count += 1;
            } else if (n.kind == .set_index) {
                if (constantArrayIndex(nodes, n.rhs)) |k| {
                    if (k < elem_count) try upsertField(out_fields, allocator, k, n.third);
                }
            }
        }
    }
    return elem_count;
}

/// Analyze `plan` + `escape_plan` to produce a verified scalar-replacement,
/// load-forwarding, and point-in-time deopt materialization plan.
pub fn analyze(
    plan: *const optimizer.Plan,
    escape_plan: *const escape_analysis.EscapePlan,
    chunk: *const bc.Chunk,
    allocator: std.mem.Allocator,
) std.mem.Allocator.Error!ScalarReplacementPlan {
    const graph = &plan.graph;
    const nodes = graph.nodes;
    const n_nodes = nodes.len;
    const n_blocks = plan.blocks.len;

    if (n_nodes == 0 or n_blocks == 0) {
        return .{
            .allocator = allocator,
            .eliminated_allocs = try allocator.alloc(EliminatedAlloc, 0),
            .eliminated_ops = try allocator.alloc(optimizer.ValueId, 0),
            .forwarded_loads = try allocator.alloc(ForwardedLoad, 0),
            .deopt_materializations = try allocator.alloc(FrameStateMaterialization, 0),
            .materialized_fields = try allocator.alloc(MaterializedField, 0),
            .stats = .{},
        };
    }

    var dom = try DomTree.init(plan, allocator);
    defer dom.deinit();

    const canon = try buildCanonicalAllocMap(plan, allocator);
    defer allocator.free(canon);

    var stats: Stats = .{};
    var elim_allocs: std.ArrayListUnmanaged(EliminatedAlloc) = .empty;
    errdefer elim_allocs.deinit(allocator);
    var elim_ops: std.ArrayListUnmanaged(optimizer.ValueId) = .empty;
    errdefer elim_ops.deinit(allocator);
    var forwarded: std.ArrayListUnmanaged(ForwardedLoad) = .empty;
    errdefer forwarded.deinit(allocator);
    var deopt_mats: std.ArrayListUnmanaged(FrameStateMaterialization) = .empty;
    errdefer deopt_mats.deinit(allocator);
    var mat_fields: std.ArrayListUnmanaged(MaterializedField) = .empty;
    errdefer mat_fields.deinit(allocator);

    // Track per-allocation candidate eligibility across a fixpoint so that if
    // container `outer` is disqualified (e.g. missing property, OOB index, etc.),
    // any nested `inner` stored into `outer` via `rhs`/`third` is also disqualified.
    const cand_active = try allocator.alloc(bool, n_nodes);
    defer allocator.free(cand_active);
    @memset(cand_active, false);
    for (escape_plan.descriptors) |desc| {
        if (!desc.scalar_replaceable or desc.escape == .global_escape) continue;
        if (desc.kind != .object and desc.kind != .array) continue;
        if (desc.alloc_id >= n_nodes or nodes[desc.alloc_id].block >= n_blocks) continue;
        cand_active[desc.alloc_id] = true;
    }

    // Preliminary single-allocation qualification + container-use fixpoint.
    const cand_indiv_ok = try allocator.alloc(bool, n_nodes);
    defer allocator.free(cand_indiv_ok);
    @memset(cand_indiv_ok, false);

    // Scratch buffers reused per candidate allocation so a disqualified candidate
    // cleanly rolls back with zero partial entries emitted.
    var live_fields: std.ArrayListUnmanaged(MaterializedField) = .empty;
    defer live_fields.deinit(allocator);
    var cand_ops: std.ArrayListUnmanaged(optimizer.ValueId) = .empty;
    defer cand_ops.deinit(allocator);
    var cand_loads: std.ArrayListUnmanaged(ForwardedLoad) = .empty;
    defer cand_loads.deinit(allocator);
    var snap_fields: std.ArrayListUnmanaged(MaterializedField) = .empty;
    defer snap_fields.deinit(allocator);

    // Phase A: Qualify each candidate individually (Pass 1/2/3 checks).
    for (escape_plan.descriptors) |desc| {
        if (!desc.scalar_replaceable or desc.escape == .global_escape) continue;
        if (desc.kind != .object and desc.kind != .array) continue;
        if (desc.alloc_id >= n_nodes) continue;
        stats.candidates_considered += 1;
        const alloc_id = desc.alloc_id;
        const alloc_node = nodes[alloc_id];
        if (alloc_node.block >= n_blocks) {
            cand_active[alloc_id] = false;
            continue;
        }

        live_fields.clearRetainingCapacity();
        var disqualified = false;
        var elem_count: u32 = 0;

        for (nodes, 0..) |n, idx| {
            const id: optimizer.ValueId = @intCast(idx);
            if (n.block != alloc_node.block or id == alloc_id) continue;
            if (n.lhs >= n_nodes or canon[n.lhs] != alloc_id) continue;
            if (desc.kind == .object) {
                switch (n.kind) {
                    .init_prop => {
                        if (isProtoName(chunk, n.immediate)) {
                            disqualified = true;
                            break;
                        }
                        try upsertField(&live_fields, allocator, @intCast(n.immediate), n.rhs);
                    },
                    .set_prop => {
                        // `set_prop` on an uninitialized property must run `[[Set]]`
                        // against `Object.prototype` (may trigger an inherited setter).
                        if (isProtoName(chunk, n.immediate) or lookupField(live_fields.items, @intCast(n.immediate)) == null) {
                            disqualified = true;
                            break;
                        }
                        try upsertField(&live_fields, allocator, @intCast(n.immediate), n.rhs);
                    },
                    .get_prop => {
                        if (isProtoName(chunk, n.immediate) or lookupField(live_fields.items, @intCast(n.immediate)) == null) {
                            disqualified = true;
                            break;
                        }
                    },
                    .branch_predicate => {},
                    else => {
                        disqualified = true;
                        break;
                    },
                }
            } else {
                switch (n.kind) {
                    .array_append => {
                        try upsertField(&live_fields, allocator, elem_count, n.rhs);
                        elem_count += 1;
                    },
                    .set_index => {
                        const k = constantArrayIndex(nodes, n.rhs) orelse {
                            disqualified = true;
                            break;
                        };
                        if (k >= elem_count) {
                            disqualified = true;
                            break;
                        }
                        try upsertField(&live_fields, allocator, k, n.third);
                    },
                    .get_index => {
                        const k = constantArrayIndex(nodes, n.rhs) orelse {
                            disqualified = true;
                            break;
                        };
                        if (k >= elem_count or lookupField(live_fields.items, k) == null) {
                            disqualified = true;
                            break;
                        }
                    },
                    .get_prop => {
                        if (!isLengthName(chunk, n.immediate)) {
                            disqualified = true;
                            break;
                        }
                    },
                    .branch_predicate => {},
                    else => {
                        disqualified = true;
                        break;
                    },
                }
            }
        }

        if (!disqualified) {
            for (nodes, 0..) |n, idx| {
                const id: optimizer.ValueId = @intCast(idx);
                if (n.block == alloc_node.block or n.block >= n_blocks or n.kind == .block_argument) continue;
                if (n.lhs >= n_nodes or canon[n.lhs] != alloc_id) continue;
                if (!dom.dominates(alloc_node.block, n.block)) {
                    disqualified = true;
                    break;
                }
                if (desc.kind == .object) {
                    if (n.kind == .get_prop) {
                        const val = if (isProtoName(chunk, n.immediate)) null else lookupField(live_fields.items, @intCast(n.immediate));
                        if (val == null or !valueAvailableAtNode(&dom, nodes, val.?, id)) {
                            disqualified = true;
                            break;
                        }
                    } else if (n.kind != .branch_predicate) {
                        disqualified = true;
                        break;
                    }
                } else {
                    if (n.kind == .get_index) {
                        const k = constantArrayIndex(nodes, n.rhs) orelse {
                            disqualified = true;
                            break;
                        };
                        const val = if (k < elem_count) lookupField(live_fields.items, k) else null;
                        if (val == null or !valueAvailableAtNode(&dom, nodes, val.?, id)) {
                            disqualified = true;
                            break;
                        }
                    } else if (n.kind == .get_prop and isLengthName(chunk, n.immediate)) {
                        // ok
                    } else if (n.kind != .branch_predicate) {
                        disqualified = true;
                        break;
                    }
                }
            }
        }

        if (!disqualified) {
            for (graph.frame_states) |fs| {
                const total = @as(usize, fs.local_count) + fs.stack_count;
                const vals = graph.frame_state_values[fs.first_value .. fs.first_value + total];
                var refs_alloc = false;
                for (vals) |v| {
                    if (v < n_nodes and canon[v] == alloc_id) {
                        refs_alloc = true;
                        break;
                    }
                }
                if (!refs_alloc) continue;
                if (fs.block >= n_blocks or !dom.dominates(alloc_node.block, fs.block) or
                    (fs.block == alloc_node.block and fs.origin <= alloc_node.origin))
                {
                    disqualified = true;
                    break;
                }
                snap_fields.clearRetainingCapacity();
                _ = try reconstructFieldsAtPoint(nodes, canon, alloc_id, fs.block, fs.origin, &snap_fields, allocator);
                for (snap_fields.items) |sf| {
                    if (!valueAvailableAtOrigin(&dom, nodes, sf.value, fs.block, fs.origin)) {
                        disqualified = true;
                        break;
                    }
                }
                if (disqualified) break;
            }
        }

        cand_active[alloc_id] = !disqualified;
        cand_indiv_ok[alloc_id] = !disqualified;
    }

    // Phase B: Fixpoint disqualify any candidate referenced in `rhs`/`third` of
    // a node whose target container is NOT also an active eliminated candidate,
    // OR any nested candidate stored inside an outer active container that
    // cannot be transitively materialized at every FrameState referencing the
    // outer container.
    const canMaterializeTransitive = struct {
        fn check(
            d: *const DomTree,
            ns: []const optimizer.ValueNode,
            cn: []const optimizer.ValueId,
            active: []const bool,
            aid: optimizer.ValueId,
            fs_block: u32,
            fs_origin: u32,
            alloc: std.mem.Allocator,
            depth: u8,
        ) std.mem.Allocator.Error!bool {
            if (depth >= 16) return false;
            const anode = ns[aid];
            if (fs_block >= d.n_blocks or !d.dominates(anode.block, fs_block)) return false;
            if (fs_block == anode.block and fs_origin <= anode.origin) return false;
            var tmp: std.ArrayListUnmanaged(MaterializedField) = .empty;
            defer tmp.deinit(alloc);
            _ = try reconstructFieldsAtPoint(ns, cn, aid, fs_block, fs_origin, &tmp, alloc);
            for (tmp.items) |sf| {
                if (!valueAvailableAtOrigin(d, ns, sf.value, fs_block, fs_origin)) return false;
                const f_cid = cn[sf.value];
                if (f_cid < ns.len and active[f_cid]) {
                    if (f_cid == aid) return false;
                    if (!try check(d, ns, cn, active, f_cid, fs_block, fs_origin, alloc, depth + 1))
                        return false;
                }
            }
            return true;
        }
    }.check;

    var fp_changed = true;
    while (fp_changed) {
        fp_changed = false;
        for (nodes) |n| {
            if (n.kind == .block_argument) continue;
            for ([_]optimizer.ValueId{ n.rhs, n.third }) |op_id| {
                if (op_id == optimizer.ValueNode.none or op_id >= n_nodes) continue;
                const op_cid = canon[op_id];
                if (op_cid >= n_nodes or !cand_active[op_cid]) continue;
                const stored_into_active_container = switch (n.kind) {
                    .init_prop, .set_prop, .array_append => op_id == n.rhs and n.lhs < n_nodes and canon[n.lhs] < n_nodes and cand_active[canon[n.lhs]],
                    .set_index => op_id == n.third and n.lhs < n_nodes and canon[n.lhs] < n_nodes and cand_active[canon[n.lhs]],
                    else => false,
                };
                if (!stored_into_active_container) {
                    cand_active[op_cid] = false;
                    fp_changed = true;
                }
            }
            // If a load from an active container (`outer.p` / `outer[0]`) is
            // returned or consumed by a non-eliminated operation, disqualify any
            // active candidate stored into that field/element so an eliminated
            // allocation can never be forwarded into a return or live consumer.
            if ((n.kind == .get_prop or n.kind == .get_index) and n.lhs < n_nodes and canon[n.lhs] < n_nodes and cand_active[canon[n.lhs]]) {
                const load_id = n.id;
                const load_escapes = blk: {
                    for (graph.returns) |ret| if (ret.value == load_id) break :blk true;
                    for (nodes) |consumer| {
                        const uses_load = consumer.lhs == load_id or consumer.rhs == load_id or consumer.third == load_id;
                        if (!uses_load) continue;
                        const safe_use = switch (consumer.kind) {
                            .get_prop, .get_index, .branch_predicate => consumer.lhs == load_id,
                            else => false,
                        };
                        if (!safe_use) break :blk true;
                    }
                    break :blk false;
                };
                if (load_escapes) {
                    const outer_cid = canon[n.lhs];
                    for (nodes) |st| {
                        if ((st.kind == .init_prop or st.kind == .set_prop) and n.kind == .get_prop and
                            st.lhs < n_nodes and canon[st.lhs] == outer_cid and st.immediate == n.immediate and st.rhs < n_nodes)
                        {
                            const vcid = canon[st.rhs];
                            if (vcid < n_nodes and cand_active[vcid]) {
                                cand_active[vcid] = false;
                                fp_changed = true;
                            }
                        } else if ((st.kind == .array_append or st.kind == .set_index) and n.kind == .get_index and
                            st.lhs < n_nodes and canon[st.lhs] == outer_cid)
                        {
                            const vnode = if (st.kind == .array_append) st.rhs else st.third;
                            if (vnode < n_nodes) {
                                const vcid = canon[vnode];
                                if (vcid < n_nodes and cand_active[vcid]) {
                                    cand_active[vcid] = false;
                                    fp_changed = true;
                                }
                            }
                        }
                    }
                }
            }
        }
        // Verify transitive FrameState materializability for nested active containers.
        for (graph.frame_states) |fs| {
            const total = @as(usize, fs.local_count) + fs.stack_count;
            const vals = graph.frame_state_values[fs.first_value .. fs.first_value + total];
            for (vals) |v| {
                if (v >= n_nodes) continue;
                const cid = canon[v];
                if (cid >= n_nodes or !cand_active[cid]) continue;
                if (!try canMaterializeTransitive(&dom, nodes, canon, cand_active, cid, fs.block, fs.origin, allocator, 0)) {
                    cand_active[cid] = false;
                    fp_changed = true;
                }
            }
        }
    }

    // Phase C: Emit finalized SRA tables only for candidates surviving the fixpoint.
    for (escape_plan.descriptors) |desc| {
        if (!desc.scalar_replaceable or desc.escape == .global_escape) continue;
        if (desc.kind != .object and desc.kind != .array) continue;
        if (desc.alloc_id >= n_nodes) continue;

        const alloc_id = desc.alloc_id;
        if (!cand_active[alloc_id]) {
            stats.allocations_disqualified += 1;
            continue;
        }
        const alloc_node = nodes[alloc_id];

        live_fields.clearRetainingCapacity();
        cand_ops.clearRetainingCapacity();
        cand_loads.clearRetainingCapacity();

        var disqualified = false;
        var elem_count: u32 = 0;

        // Pass 1: Walk `alloc_node.block` in SSA creation order (exact execution order).
        for (nodes, 0..) |n, idx| {
            const id: optimizer.ValueId = @intCast(idx);
            if (n.block != alloc_node.block) continue;
            if (id == alloc_id) {
                try cand_ops.append(allocator, id);
                continue;
            }
            if (n.lhs >= n_nodes or canon[n.lhs] != alloc_id) continue;

            if (desc.kind == .object) {
                switch (n.kind) {
                    .init_prop => {
                        if (isProtoName(chunk, n.immediate)) {
                            disqualified = true;
                            break;
                        }
                        try upsertField(&live_fields, allocator, @intCast(n.immediate), n.rhs);
                        try cand_ops.append(allocator, id);
                    },
                    .set_prop => {
                        if (isProtoName(chunk, n.immediate) or lookupField(live_fields.items, @intCast(n.immediate)) == null) {
                            disqualified = true;
                            break;
                        }
                        try upsertField(&live_fields, allocator, @intCast(n.immediate), n.rhs);
                        try cand_ops.append(allocator, id);
                    },
                    .get_prop => {
                        if (isProtoName(chunk, n.immediate)) {
                            disqualified = true;
                            break;
                        }
                        const key: u32 = @intCast(n.immediate);
                        const val = lookupField(live_fields.items, key) orelse {
                            // Uninitialized property read could observe Object.prototype -> fail closed!
                            disqualified = true;
                            break;
                        };
                        try cand_loads.append(allocator, .{
                            .load_node = id,
                            .alloc_id = alloc_id,
                            .kind = .object_prop_load,
                            .key_index = key,
                            .replacement_value = val,
                        });
                    },
                    .branch_predicate => {},
                    else => {
                        disqualified = true;
                        break;
                    },
                }
            } else {
                // `.array`
                switch (n.kind) {
                    .array_append => {
                        try upsertField(&live_fields, allocator, elem_count, n.rhs);
                        elem_count += 1;
                        try cand_ops.append(allocator, id);
                    },
                    .set_index => {
                        const k = constantArrayIndex(nodes, n.rhs) orelse {
                            disqualified = true;
                            break;
                        };
                        if (k >= elem_count) {
                            disqualified = true;
                            break;
                        }
                        try upsertField(&live_fields, allocator, k, n.third);
                        try cand_ops.append(allocator, id);
                    },
                    .get_index => {
                        const k = constantArrayIndex(nodes, n.rhs) orelse {
                            disqualified = true;
                            break;
                        };
                        if (k >= elem_count) {
                            disqualified = true;
                            break;
                        }
                        const val = lookupField(live_fields.items, k) orelse {
                            disqualified = true;
                            break;
                        };
                        try cand_loads.append(allocator, .{
                            .load_node = id,
                            .alloc_id = alloc_id,
                            .kind = .array_element_load,
                            .key_index = k,
                            .replacement_value = val,
                        });
                    },
                    .get_prop => {
                        if (!isLengthName(chunk, n.immediate)) {
                            disqualified = true;
                            break;
                        }
                        try cand_loads.append(allocator, .{
                            .load_node = id,
                            .alloc_id = alloc_id,
                            .kind = .array_length_const,
                            .const_length = elem_count,
                        });
                    },
                    .branch_predicate => {},
                    else => {
                        disqualified = true;
                        break;
                    },
                }
            }
        }

        // Pass 2: Inspect all uses outside `alloc_node.block`.
        // Writes outside `alloc_node.block` fail closed; pure loads in strictly
        // dominated blocks forward from the final end-of-`alloc_block` state.
        if (!disqualified) {
            for (nodes, 0..) |n, idx| {
                const id: optimizer.ValueId = @intCast(idx);
                if (n.block == alloc_node.block or n.block >= n_blocks) continue;
                if (n.kind == .block_argument) continue;
                if (n.lhs >= n_nodes or canon[n.lhs] != alloc_id) continue;

                if (!dom.dominates(alloc_node.block, n.block)) {
                    disqualified = true;
                    break;
                }

                if (desc.kind == .object) {
                    if (n.kind == .get_prop) {
                        if (isProtoName(chunk, n.immediate)) {
                            disqualified = true;
                            break;
                        }
                        const key: u32 = @intCast(n.immediate);
                        const val = lookupField(live_fields.items, key) orelse {
                            disqualified = true;
                            break;
                        };
                        if (!valueAvailableAtNode(&dom, nodes, val, id)) {
                            disqualified = true;
                            break;
                        }
                        try cand_loads.append(allocator, .{
                            .load_node = id,
                            .alloc_id = alloc_id,
                            .kind = .object_prop_load,
                            .key_index = key,
                            .replacement_value = val,
                        });
                    } else if (n.kind == .branch_predicate) {
                        continue;
                    } else {
                        disqualified = true;
                        break;
                    }
                } else {
                    if (n.kind == .get_index) {
                        const k = constantArrayIndex(nodes, n.rhs) orelse {
                            disqualified = true;
                            break;
                        };
                        if (k >= elem_count) {
                            disqualified = true;
                            break;
                        }
                        const val = lookupField(live_fields.items, k) orelse {
                            disqualified = true;
                            break;
                        };
                        if (!valueAvailableAtNode(&dom, nodes, val, id)) {
                            disqualified = true;
                            break;
                        }
                        try cand_loads.append(allocator, .{
                            .load_node = id,
                            .alloc_id = alloc_id,
                            .kind = .array_element_load,
                            .key_index = k,
                            .replacement_value = val,
                        });
                    } else if (n.kind == .get_prop and isLengthName(chunk, n.immediate)) {
                        try cand_loads.append(allocator, .{
                            .load_node = id,
                            .alloc_id = alloc_id,
                            .kind = .array_length_const,
                            .const_length = elem_count,
                        });
                    } else if (n.kind == .branch_predicate) {
                        continue;
                    } else {
                        disqualified = true;
                        break;
                    }
                }
            }
        }

        // Pass 3: FrameState materializations are emitted bottom-up in Phase D below
        // after all surviving eliminated allocations are finalized so nested eliminated
        // allocations stored inside an outer eliminated container are materialized first.
        if (disqualified) {
            cand_active[alloc_id] = false;
            stats.allocations_disqualified += 1;
            continue;
        }

        // Commit scalar-replaced allocation!
        const init_store_ops: u32 = if (cand_ops.items.len > 0) @intCast(cand_ops.items.len - 1) else 0;

        try elim_ops.appendSlice(allocator, cand_ops.items);
        try forwarded.appendSlice(allocator, cand_loads.items);
        try elim_allocs.append(allocator, .{
            .alloc_id = alloc_id,
            .kind = desc.kind,
            .alloc_block = alloc_node.block,
            .eliminated_init_and_store_ops = init_store_ops,
            .forwarded_load_count = @intCast(cand_loads.items.len),
            .deopt_snapshots_planned = 0,
        });

        stats.allocations_eliminated += 1;
        stats.init_and_store_ops_eliminated += init_store_ops;
        for (cand_loads.items) |fl| {
            switch (fl.kind) {
                .object_prop_load => stats.object_loads_forwarded += 1,
                .array_element_load => stats.array_element_loads_forwarded += 1,
                .array_length_const => stats.array_length_loads_folded += 1,
            }
        }
    }

    // Phase D: Emit bottom-up point-in-time FrameStateMaterialization snapshots
    // (including nested eliminated allocations referenced inside an outer
    // container's fields, emitted before their enclosing container).
    const emitMat = struct {
        fn run(
            ns: []const optimizer.ValueNode,
            cn: []const optimizer.ValueId,
            active: []const bool,
            fs_idx: u32,
            fs_block: u32,
            fs_origin: u32,
            aid: optimizer.ValueId,
            out_mats: *std.ArrayListUnmanaged(FrameStateMaterialization),
            out_fields: *std.ArrayListUnmanaged(MaterializedField),
            e_allocs: []EliminatedAlloc,
            st: *Stats,
            alloc: std.mem.Allocator,
        ) std.mem.Allocator.Error!void {
            for (out_mats.items) |existing| {
                if (existing.frame_state_index == fs_idx and existing.alloc_id == aid) return;
            }
            var fields_buf: std.ArrayListUnmanaged(MaterializedField) = .empty;
            defer fields_buf.deinit(alloc);
            const snap_len = try reconstructFieldsAtPoint(ns, cn, aid, fs_block, fs_origin, &fields_buf, alloc);
            for (fields_buf.items) |sf| {
                const f_cid = cn[sf.value];
                if (f_cid < ns.len and active[f_cid] and f_cid != aid) {
                    try run(ns, cn, active, fs_idx, fs_block, fs_origin, f_cid, out_mats, out_fields, e_allocs, st, alloc);
                }
            }
            const first_f: u32 = @intCast(out_fields.items.len);
            try out_fields.appendSlice(alloc, fields_buf.items);
            const kind: escape_analysis.AllocKind = if (ns[aid].kind == .new_array) .array else .object;
            try out_mats.append(alloc, .{
                .frame_state_index = fs_idx,
                .alloc_id = aid,
                .kind = kind,
                .first_field = first_f,
                .field_count = @intCast(fields_buf.items.len),
                .array_length = if (kind == .array) snap_len else 0,
            });
            st.frame_state_materializations += 1;
            for (e_allocs) |*ea| {
                if (ea.alloc_id == aid) {
                    ea.deopt_snapshots_planned += 1;
                    break;
                }
            }
        }
    }.run;

    for (graph.frame_states, 0..) |fs, fs_idx| {
        const total = @as(usize, fs.local_count) + fs.stack_count;
        const vals = graph.frame_state_values[fs.first_value .. fs.first_value + total];
        for (vals) |v| {
            if (v >= n_nodes) continue;
            const cid = canon[v];
            if (cid >= n_nodes or !cand_active[cid]) continue;
            try emitMat(
                nodes,
                canon,
                cand_active,
                @intCast(fs_idx),
                fs.block,
                fs.origin,
                cid,
                &deopt_mats,
                &mat_fields,
                elim_allocs.items,
                &stats,
                allocator,
            );
        }
    }

    return .{
        .allocator = allocator,
        .eliminated_allocs = try elim_allocs.toOwnedSlice(allocator),
        .eliminated_ops = try elim_ops.toOwnedSlice(allocator),
        .forwarded_loads = try forwarded.toOwnedSlice(allocator),
        .deopt_materializations = try deopt_mats.toOwnedSlice(allocator),
        .materialized_fields = try mat_fields.toOwnedSlice(allocator),
        .stats = stats,
    };
}

// ---- Tests ------------------------------------------------------------------

fn emitStorePop(chunk: *bc.Chunk, slot: u32) !void {
    _ = try chunk.emit(.store_local, slot);
    _ = try chunk.emit(.pop, 0);
}

test "scalar_replacement: forwards object init_prop + set_prop loads and captures exact point-in-time deopt snapshots (#1241)" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    // function(a, b) {
    //   const o = { x: a, y: b };
    //   const r1 = o.x;
    //   o.x = 42;
    //   const r2 = o.x;
    //   return r1 + r2 + o.y;
    // }
    var chunk = bc.Chunk.init(arena.allocator());
    chunk.param_count = 2; // 0: a, 1: b
    chunk.local_count = 5; // 2: o, 3: r1, 4: r2
    const c42 = try chunk.addConst(RuntimeValue.num(42));
    const nx = try chunk.addName("x");
    const ny = try chunk.addName("y");

    _ = try chunk.emit(.new_object, 0);
    _ = try chunk.emit(.load_local, 0);
    _ = try chunk.emit(.init_prop, nx);
    _ = try chunk.emit(.load_local, 1);
    _ = try chunk.emit(.init_prop, ny);
    try emitStorePop(&chunk, 2); // o = { x: a, y: b }

    _ = try chunk.emit(.load_local, 2);
    _ = try chunk.emit(.get_prop, nx);
    try emitStorePop(&chunk, 3); // r1 = o.x (expects `a`)

    const set_x_pc: u32 = @intCast(chunk.code.items.len);
    _ = try chunk.emit(.load_local, 2);
    _ = try chunk.emit(.load_const, c42);
    const set_prop_origin: u32 = @intCast(chunk.code.items.len);
    _ = try chunk.emit(.set_prop, nx);
    _ = try chunk.emit(.pop, 0);
    _ = set_x_pc;

    _ = try chunk.emit(.load_local, 2);
    _ = try chunk.emit(.get_prop, nx);
    try emitStorePop(&chunk, 4); // r2 = o.x (expects `42`)

    _ = try chunk.emit(.load_local, 3);
    _ = try chunk.emit(.load_local, 4);
    _ = try chunk.emit(.add, 0);
    _ = try chunk.emit(.load_local, 2);
    _ = try chunk.emit(.get_prop, ny);
    _ = try chunk.emit(.add, 0);
    _ = try chunk.emit(.ret, 0);

    var plan = try optimizer.build(&chunk, allocator);
    defer plan.deinit();
    try plan.verifyForTesting(.function);

    var esc = try escape_analysis.analyze(&plan, allocator);
    defer esc.deinit();
    try esc.verify(&plan);

    var sra = try analyze(&plan, &esc, &chunk, allocator);
    defer sra.deinit();
    try sra.verify(&plan, &esc, &chunk);

    try std.testing.expectEqual(@as(u32, 1), sra.stats.allocations_eliminated);
    try std.testing.expectEqual(@as(u32, 3), sra.stats.object_loads_forwarded);
    try std.testing.expectEqual(@as(u32, 3), sra.stats.init_and_store_ops_eliminated);

    // Check that r1 forwarded to param 0 (block_argument slot 0), r2 forwarded to const 42,
    // and o.y forwarded to param 1 (block_argument slot 1).
    const fl0 = sra.forwarded_loads[0];
    const fl1 = sra.forwarded_loads[1];
    const fl2 = sra.forwarded_loads[2];
    try std.testing.expectEqual(optimizer.ValueKind.block_argument, plan.graph.nodes[fl0.replacement_value].kind);
    try std.testing.expectEqual(@as(u64, 0), plan.graph.nodes[fl0.replacement_value].immediate);
    try std.testing.expectEqual(optimizer.ValueKind.constant, plan.graph.nodes[fl1.replacement_value].kind);
    try std.testing.expectEqual(RuntimeValue.num(42).rawBits(), plan.graph.nodes[fl1.replacement_value].immediate);
    try std.testing.expectEqual(optimizer.ValueKind.block_argument, plan.graph.nodes[fl2.replacement_value].kind);
    try std.testing.expectEqual(@as(u64, 1), plan.graph.nodes[fl2.replacement_value].immediate);

    // Verify point-in-time deopt materialization snapshots: BEFORE `set_prop` has `x == arg0`,
    // AFTER `set_prop` has `x == const 42`!
    var saw_before_store = false;
    var saw_after_store = false;
    for (sra.deopt_materializations) |mat| {
        const fs = plan.graph.frame_states[mat.frame_state_index];
        const fields = sra.fieldsOf(mat);
        if (fs.origin == set_prop_origin and fs.kind == .effect) {
            // Pre-effect of `o.x = 42`: x MUST still be arg 0!
            for (fields) |f| {
                if (f.key_index == nx) {
                    try std.testing.expectEqual(fl0.replacement_value, f.value);
                    saw_before_store = true;
                }
            }
        } else if (fs.origin == set_prop_origin + 1 and fs.kind == .continuation) {
            // Post-effect of `o.x = 42`: x MUST now be const 42!
            for (fields) |f| {
                if (f.key_index == nx) {
                    try std.testing.expectEqual(fl1.replacement_value, f.value);
                    saw_after_store = true;
                }
            }
        }
    }
    try std.testing.expect(saw_before_store);
    try std.testing.expect(saw_after_store);
}

test "scalar_replacement: forwards array literal constant-index loads, set_index updates, and .length constant (#1241)" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    // function(a, b) {
    //   const arr = [a, b];
    //   arr[0] = 99;
    //   return arr[0] + arr[1] + arr.length;
    // }
    var chunk = bc.Chunk.init(arena.allocator());
    chunk.param_count = 2; // 0: a, 1: b
    chunk.local_count = 3; // 2: arr
    const c0 = try chunk.addConst(RuntimeValue.num(0));
    const c1 = try chunk.addConst(RuntimeValue.num(1));
    const c99 = try chunk.addConst(RuntimeValue.num(99));
    const nlen = try chunk.addName("length");

    _ = try chunk.emit(.new_array, 0);
    _ = try chunk.emit(.load_local, 0);
    _ = try chunk.emit(.array_append, 0);
    _ = try chunk.emit(.load_local, 1);
    _ = try chunk.emit(.array_append, 0);
    try emitStorePop(&chunk, 2);

    // arr[0] = 99
    _ = try chunk.emit(.load_local, 2);
    _ = try chunk.emit(.load_const, c0);
    _ = try chunk.emit(.load_const, c99);
    _ = try chunk.emit(.set_index, 0);
    _ = try chunk.emit(.pop, 0);

    // return arr[0] + arr[1] + arr.length
    _ = try chunk.emit(.load_local, 2);
    _ = try chunk.emit(.load_const, c0);
    _ = try chunk.emit(.get_index, 0);
    _ = try chunk.emit(.load_local, 2);
    _ = try chunk.emit(.load_const, c1);
    _ = try chunk.emit(.get_index, 0);
    _ = try chunk.emit(.add, 0);
    _ = try chunk.emit(.load_local, 2);
    _ = try chunk.emit(.get_prop, nlen);
    _ = try chunk.emit(.add, 0);
    _ = try chunk.emit(.ret, 0);

    var plan = try optimizer.build(&chunk, allocator);
    defer plan.deinit();
    try plan.verifyForTesting(.function);

    var esc = try escape_analysis.analyze(&plan, allocator);
    defer esc.deinit();
    try esc.verify(&plan);

    var sra = try analyze(&plan, &esc, &chunk, allocator);
    defer sra.deinit();
    try sra.verify(&plan, &esc, &chunk);

    try std.testing.expectEqual(@as(u32, 1), sra.stats.allocations_eliminated);
    try std.testing.expectEqual(@as(u32, 2), sra.stats.array_element_loads_forwarded);
    try std.testing.expectEqual(@as(u32, 1), sra.stats.array_length_loads_folded);

    // arr[0] -> 99, arr[1] -> arg 1, arr.length -> 2
    try std.testing.expectEqual(ForwardKind.array_element_load, sra.forwarded_loads[0].kind);
    try std.testing.expectEqual(RuntimeValue.num(99).rawBits(), plan.graph.nodes[sra.forwarded_loads[0].replacement_value].immediate);
    try std.testing.expectEqual(ForwardKind.array_element_load, sra.forwarded_loads[1].kind);
    try std.testing.expectEqual(@as(u64, 1), plan.graph.nodes[sra.forwarded_loads[1].replacement_value].immediate);
    try std.testing.expectEqual(ForwardKind.array_length_const, sra.forwarded_loads[2].kind);
    try std.testing.expectEqual(@as(u32, 2), sra.forwarded_loads[2].const_length);
}

test "scalar_replacement: fails closed on __proto__, missing property, OOB array index, and escaping return (#1241)" {
    const allocator = std.testing.allocator;

    // Case 1: `__proto__` property MUST disqualify scalar replacement!
    {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        var chunk = bc.Chunk.init(arena.allocator());
        chunk.param_count = 1;
        chunk.local_count = 2;
        const nproto = try chunk.addName("__proto__");
        _ = try chunk.emit(.new_object, 0);
        _ = try chunk.emit(.load_local, 0);
        _ = try chunk.emit(.init_prop, nproto);
        try emitStorePop(&chunk, 1);
        _ = try chunk.emit(.load_local, 1);
        _ = try chunk.emit(.get_prop, nproto);
        _ = try chunk.emit(.ret, 0);

        var plan = try optimizer.build(&chunk, allocator);
        defer plan.deinit();
        var esc = try escape_analysis.analyze(&plan, allocator);
        defer esc.deinit();
        var sra = try analyze(&plan, &esc, &chunk, allocator);
        defer sra.deinit();
        try sra.verify(&plan, &esc, &chunk);
        try std.testing.expectEqual(@as(u32, 0), sra.stats.allocations_eliminated);
        try std.testing.expectEqual(@as(u32, 1), sra.stats.allocations_disqualified);
    }

    // Case 2: Reading an uninitialized property (`o.missing`) could observe Object.prototype -> fail closed!
    {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        var chunk = bc.Chunk.init(arena.allocator());
        chunk.param_count = 1;
        chunk.local_count = 2;
        const nx = try chunk.addName("x");
        const nmiss = try chunk.addName("missing");
        _ = try chunk.emit(.new_object, 0);
        _ = try chunk.emit(.load_local, 0);
        _ = try chunk.emit(.init_prop, nx);
        try emitStorePop(&chunk, 1);
        _ = try chunk.emit(.load_local, 1);
        _ = try chunk.emit(.get_prop, nmiss);
        _ = try chunk.emit(.ret, 0);

        var plan = try optimizer.build(&chunk, allocator);
        defer plan.deinit();
        var esc = try escape_analysis.analyze(&plan, allocator);
        defer esc.deinit();
        var sra = try analyze(&plan, &esc, &chunk, allocator);
        defer sra.deinit();
        try sra.verify(&plan, &esc, &chunk);
        try std.testing.expectEqual(@as(u32, 0), sra.stats.allocations_eliminated);
    }

    // Case 3: Out-of-bounds array index `arr[5]` on length-1 array -> fail closed!
    {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        var chunk = bc.Chunk.init(arena.allocator());
        chunk.param_count = 1;
        chunk.local_count = 2;
        const c5 = try chunk.addConst(RuntimeValue.num(5));
        _ = try chunk.emit(.new_array, 0);
        _ = try chunk.emit(.load_local, 0);
        _ = try chunk.emit(.array_append, 0);
        try emitStorePop(&chunk, 1);
        _ = try chunk.emit(.load_local, 1);
        _ = try chunk.emit(.load_const, c5);
        _ = try chunk.emit(.get_index, 0);
        _ = try chunk.emit(.ret, 0);

        var plan = try optimizer.build(&chunk, allocator);
        defer plan.deinit();
        var esc = try escape_analysis.analyze(&plan, allocator);
        defer esc.deinit();
        var sra = try analyze(&plan, &esc, &chunk, allocator);
        defer sra.deinit();
        try sra.verify(&plan, &esc, &chunk);
        try std.testing.expectEqual(@as(u32, 0), sra.stats.allocations_eliminated);
    }

    // Case 4: Returned object escapes -> never scalar-replaced!
    {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        var chunk = bc.Chunk.init(arena.allocator());
        chunk.param_count = 1;
        chunk.local_count = 2;
        const nx = try chunk.addName("x");
        _ = try chunk.emit(.new_object, 0);
        _ = try chunk.emit(.load_local, 0);
        _ = try chunk.emit(.init_prop, nx);
        try emitStorePop(&chunk, 1);
        _ = try chunk.emit(.load_local, 1);
        _ = try chunk.emit(.ret, 0);

        var plan = try optimizer.build(&chunk, allocator);
        defer plan.deinit();
        var esc = try escape_analysis.analyze(&plan, allocator);
        defer esc.deinit();
        var sra = try analyze(&plan, &esc, &chunk, allocator);
        defer sra.deinit();
        try sra.verify(&plan, &esc, &chunk);
        try std.testing.expectEqual(@as(u32, 0), sra.stats.allocations_eliminated);
    }
}

test "scalar_replacement: verifier rejects tampered forwarded load and missing/corrupted deopt snapshot (#1241)" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var chunk = bc.Chunk.init(arena.allocator());
    chunk.param_count = 1;
    chunk.local_count = 2;
    const nx = try chunk.addName("x");

    _ = try chunk.emit(.new_object, 0);
    _ = try chunk.emit(.load_local, 0);
    _ = try chunk.emit(.init_prop, nx);
    try emitStorePop(&chunk, 1);
    _ = try chunk.emit(.load_local, 1);
    _ = try chunk.emit(.get_prop, nx);
    _ = try chunk.emit(.ret, 0);

    var plan = try optimizer.build(&chunk, allocator);
    defer plan.deinit();
    var esc = try escape_analysis.analyze(&plan, allocator);
    defer esc.deinit();
    var sra = try analyze(&plan, &esc, &chunk, allocator);
    defer sra.deinit();
    try sra.verify(&plan, &esc, &chunk);
    try std.testing.expect(sra.forwarded_loads.len == 1);
    try std.testing.expect(sra.deopt_materializations.len >= 1);

    // Tamper 1: point forwarded replacement_value past the load node.
    const saved_rep = sra.forwarded_loads[0].replacement_value;
    sra.forwarded_loads[0].replacement_value = sra.forwarded_loads[0].load_node;
    try std.testing.expectError(error.InvalidForwardedLoad, sra.verify(&plan, &esc, &chunk));
    sra.forwarded_loads[0].replacement_value = saved_rep;

    // Tamper 2: corrupt a materialized field value in the deopt snapshot.
    var field_idx: ?usize = null;
    for (sra.deopt_materializations) |mat| {
        if (mat.field_count > 0) {
            field_idx = mat.first_field;
            break;
        }
    }
    const fi = field_idx.?;
    const saved_val = sra.materialized_fields[fi].value;
    sra.materialized_fields[fi].value = sra.forwarded_loads[0].load_node;
    try std.testing.expectError(error.InvalidMaterializationSnapshot, sra.verify(&plan, &esc, &chunk));
    sra.materialized_fields[fi].value = saved_val;

    // Clean again.
    try sra.verify(&plan, &esc, &chunk);
}
