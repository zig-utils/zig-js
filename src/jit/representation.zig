//! Architecture-neutral unboxed representation selection, conversion boundary
//! planning, and GC stack-map root elision over verified `optimizer.Plan` SSA
//! graphs (#470 / #469 / #461 / #1229).
//!
//! Consumes `optimizer.Plan` and `optimizer.ValueFact` (the single source of
//! truth for exact IEEE-754 safe-integer intervals and `-0.0` tracking) to
//! assign every SSA `ValueId` a concrete storage `Representation`,
//! `RegisterClass`, and `needs_gc_root` flag. Values stay unboxed across pure
//! arithmetic, comparison, and merge pipelines and box only at observable
//! storage, generic runtime, return, or deopt frame-state boundaries.

const std = @import("std");
const optimizer = @import("optimizer.zig");
const bc = @import("../bytecode.zig");
const RuntimeValue = @import("../value.zig").Value;

pub const Representation = enum(u8) {
    /// Proven exact signed 32-bit integer (never `-0.0`, `NaN`, or `+/-Inf`).
    int32 = 0,
    /// Proven exact unsigned 32-bit integer in `[2^31, 2^32 - 1]` (never `-0.0`).
    uint32 = 1,
    /// Proven IEEE-754 Number (may be fractional, `-0.0`, `NaN`, `+/-Inf`, or > 32-bit int).
    float64 = 2,
    /// Proven unboxed Boolean (`0` or `1`).
    boolean = 3,
    /// Proven non-managed NaN-boxed primitive (`null`, `undefined`, or primitive union).
    boxed_primitive = 4,
    /// Canonical 8-byte NaN-boxed `Value` that may hold a GC-managed pointer
    /// (`Object`, `StringCell`, `BigInt`, etc.) and MUST be rooted across safepoints.
    boxed_managed = 5,

    pub fn isUnboxed(self: Representation) bool {
        return switch (self) {
            .int32, .uint32, .float64, .boolean => true,
            .boxed_primitive, .boxed_managed => false,
        };
    }

    pub fn needsGcRoot(self: Representation) bool {
        return self == .boxed_managed;
    }

    pub fn registerClass(self: Representation) RegisterClass {
        return switch (self) {
            .float64 => .fpr,
            .int32, .uint32, .boolean, .boxed_primitive, .boxed_managed => .gpr,
        };
    }
};

pub const RegisterClass = enum(u8) {
    gpr = 0,
    fpr = 1,
};

pub const ConversionKind = enum(u8) {
    none = 0,
    int32_to_float64 = 1,
    uint32_to_float64 = 2,
    box_int32 = 3,
    box_uint32 = 4,
    box_float64 = 5,
    box_boolean = 6,
    unbox_float64_guarded = 7,
    unbox_int32_guarded = 8,
    unbox_boolean_guarded = 9,
    unbox_uint32_guarded = 10,
    bool_to_float64 = 11,
    int32_to_uint32_guarded = 12,
    uint32_to_int32_guarded = 13,
};

pub const ValueEntry = struct {
    fact: optimizer.ValueFact = .unknown,
    repr: Representation = .boxed_managed,
    reg_class: RegisterClass = .gpr,
    needs_gc_root: bool = true,
};

pub const BoundaryRole = enum(u8) {
    operand,
    edge_arg,
    return_value,
    frame_state,
};

pub const ConversionSite = struct {
    value: optimizer.ValueId,
    from: Representation,
    to: Representation,
    kind: ConversionKind,
    role: BoundaryRole,
};

pub const Stats = struct {
    int32_values: u32 = 0,
    uint32_values: u32 = 0,
    float64_values: u32 = 0,
    boolean_values: u32 = 0,
    boxed_primitive_values: u32 = 0,
    boxed_managed_values: u32 = 0,
    elided_gc_roots: u32 = 0,
    unboxed_operand_uses: u32 = 0,
    boxing_boundaries: u32 = 0,
    guarded_unbox_boundaries: u32 = 0,
};

pub const VerifyError = error{
    LengthMismatch,
    UnsafeUnboxing,
    UnsafeInt32Range,
    UnsafeUint32Range,
    MissingGcRoot,
    UnexpectedGcRoot,
    RegisterClassMismatch,
};

pub const RepresentationPlan = struct {
    allocator: std.mem.Allocator,
    entries: []ValueEntry,
    conversions: []ConversionSite,
    stats: Stats,

    pub fn deinit(self: *RepresentationPlan) void {
        self.allocator.free(self.entries);
        self.allocator.free(self.conversions);
        self.* = undefined;
    }

    pub fn entryAt(self: *const RepresentationPlan, id: optimizer.ValueId) ValueEntry {
        return self.entries[id];
    }

    /// Verify every representation and GC-root safety invariant against `plan`.
    pub fn verify(self: *const RepresentationPlan, plan: *const optimizer.Plan) VerifyError!void {
        const nodes = plan.graph.nodes;
        if (self.entries.len != nodes.len) return error.LengthMismatch;

        for (nodes, self.entries) |node, entry| {
            if (entry.reg_class != entry.repr.registerClass()) return error.RegisterClassMismatch;
            if (entry.needs_gc_root != entry.repr.needsGcRoot()) {
                return if (entry.repr.needsGcRoot()) error.MissingGcRoot else error.UnexpectedGcRoot;
            }
            // Any node that may produce an arbitrary heap-managed value MUST stay
            // `.boxed_managed` with `needs_gc_root = true`.
            if (mayProduceManaged(self.entries, node) and entry.repr != .boxed_managed) {
                return error.UnsafeUnboxing;
            }
            switch (entry.repr) {
                .int32 => {
                    if (entry.fact != .int_range) return error.UnsafeInt32Range;
                    const r = entry.fact.int_range;
                    if (r.may_be_neg_zero or r.min < std.math.minInt(i32) or r.max > std.math.maxInt(i32))
                        return error.UnsafeInt32Range;
                },
                .uint32 => {
                    if (entry.fact != .int_range) return error.UnsafeUint32Range;
                    const r = entry.fact.int_range;
                    if (r.may_be_neg_zero or r.min < 0 or r.max > std.math.maxInt(u32))
                        return error.UnsafeUint32Range;
                },
                .float64 => {
                    if (!entry.fact.isNumber()) return error.UnsafeUnboxing;
                },
                .boolean => {
                    if (entry.fact != .boolean) return error.UnsafeUnboxing;
                },
                .boxed_primitive => {
                    if (entry.fact == .unknown) return error.UnsafeUnboxing;
                },
                .boxed_managed => {},
            }
        }
    }
};

fn binaryOperandsProvenNumeric(entries: []const ValueEntry, node: optimizer.ValueNode) bool {
    return node.lhs < entries.len and node.rhs < entries.len and
        entries[node.lhs].fact.isNumber() and entries[node.rhs].fact.isNumber();
}

fn binaryOperandsCannotBeBigInt(entries: []const ValueEntry, node: optimizer.ValueNode) bool {
    return node.lhs < entries.len and node.rhs < entries.len and
        (entries[node.lhs].fact != .unknown or entries[node.rhs].fact != .unknown);
}

fn mayProduceManaged(entries: []const ValueEntry, node: optimizer.ValueNode) bool {
    // Explicit fail-closed allowlist of strictly non-managed ValueKinds.
    // Every other kind (including `.to_numeric`, store/init ops, iterators,
    // classes, and future opcodes) defaults to `true` so GC roots are never omitted.
    return switch (node.kind) {
        .undefined,
        .null,
        .true,
        .false,
        .branch_predicate,
        .not,
        .pos,
        .ushr,
        .lt,
        .le,
        .gt,
        .ge,
        .eq,
        .neq,
        .eq_strict,
        .neq_strict,
        .in_op,
        .instance_of,
        .private_in,
        => false,
        .constant => node.id >= entries.len or entries[node.id].fact == .unknown,
        // `block_argument` facts are resolved explicitly via the phi fixpoint.
        .block_argument => false,
        .add => node.may_have_effect and !binaryOperandsProvenNumeric(entries, node),
        .sub, .mul, .div, .mod, .pow, .bit_and, .bit_or, .bit_xor, .shl, .shr => node.may_have_effect and !binaryOperandsCannotBeBigInt(entries, node),
        .neg, .inc, .dec, .bit_not, .to_numeric => node.may_have_effect and (node.lhs >= entries.len or entries[node.lhs].fact == .unknown),
        else => true,
    };
}

pub fn selectForFact(fact: optimizer.ValueFact) Representation {
    return switch (fact) {
        .unknown => .boxed_managed,
        .int_range => |r| blk: {
            if (!r.may_be_neg_zero) {
                if (r.min >= std.math.minInt(i32) and r.max <= std.math.maxInt(i32)) {
                    break :blk .int32;
                }
                if (r.min >= 0 and r.max <= std.math.maxInt(u32)) {
                    break :blk .uint32;
                }
            }
            break :blk .float64;
        },
        .number_non_nan, .number_any => .float64,
        .boolean => .boolean,
        .null_val, .undefined_val => .boxed_primitive,
    };
}

pub fn conversionBetween(from: Representation, to: Representation) ConversionKind {
    if (from == to) return .none;
    return switch (to) {
        .float64 => switch (from) {
            .int32 => .int32_to_float64,
            .uint32 => .uint32_to_float64,
            .boolean => .bool_to_float64,
            .boxed_managed, .boxed_primitive => .unbox_float64_guarded,
            .float64 => .none,
        },
        .int32 => switch (from) {
            .uint32 => .uint32_to_int32_guarded,
            else => .unbox_int32_guarded,
        },
        .uint32 => switch (from) {
            .int32 => .int32_to_uint32_guarded,
            else => .unbox_uint32_guarded,
        },
        .boolean => .unbox_boolean_guarded,
        .boxed_managed, .boxed_primitive => switch (from) {
            .int32 => .box_int32,
            .uint32 => .box_uint32,
            .float64 => .box_float64,
            .boolean => .box_boolean,
            .boxed_primitive, .boxed_managed => .none,
        },
    };
}

fn expectedOperandRepr(entries: []const ValueEntry, node: optimizer.ValueNode, op_repr: Representation) Representation {
    return switch (node.kind) {
        .add, .sub, .mul, .div, .mod => if (node.may_have_effect and !binaryOperandsProvenNumeric(entries, node))
            .boxed_managed
        else switch (op_repr) {
            .int32, .uint32, .float64 => op_repr,
            else => .float64,
        },
        .lt, .le, .gt, .ge, .eq, .neq, .eq_strict, .neq_strict => if (node.may_have_effect and !binaryOperandsProvenNumeric(entries, node))
            .boxed_managed
        else switch (op_repr) {
            .int32, .uint32, .float64, .boolean, .boxed_primitive => op_repr,
            .boxed_managed => .boxed_managed,
        },
        .branch_predicate => op_repr,
        else => .boxed_managed,
    };
}

/// Analyze a verified `optimizer.Plan` and select unboxed/boxed representations,
/// conversion boundaries, and exact GC stack-map root requirements.
pub fn analyze(plan: *const optimizer.Plan, allocator: std.mem.Allocator) std.mem.Allocator.Error!RepresentationPlan {
    const graph = &plan.graph;
    const nodes = graph.nodes;
    const n_nodes = nodes.len;
    const n_blocks = plan.blocks.len;

    const entries = try allocator.alloc(ValueEntry, n_nodes);
    errdefer allocator.free(entries);

    // 1. Seed initial ValueFacts from node kinds and constants.
    for (nodes, 0..) |node, i| {
        const fact = optimizer.ValueFact.fromNode(node);
        const repr = selectForFact(fact);
        entries[i] = .{
            .fact = fact,
            .repr = repr,
            .reg_class = repr.registerClass(),
            .needs_gc_root = repr.needsGcRoot(),
        };
    }

    // 2. Build per-block incoming edge lists, per-block node lists, and exact RPO
    //    block order (needed because `buildValueGraph` creates `block_argument`
    //    nodes before block bodies create constants/expressions).
    const none = optimizer.Block.none;
    const has_exceptional_in = try allocator.alloc(bool, n_blocks);
    defer allocator.free(has_exceptional_in);
    @memset(has_exceptional_in, false);
    for (graph.exceptional_targets) |t| {
        if (t.target < n_blocks) has_exceptional_in[t.target] = true;
    }

    const in_off = try allocator.alloc(usize, n_blocks + 1);
    defer allocator.free(in_off);
    @memset(in_off, 0);
    const out_off = try allocator.alloc(usize, n_blocks + 1);
    defer allocator.free(out_off);
    @memset(out_off, 0);
    for (graph.edges) |e| {
        if (e.to < n_blocks) in_off[e.to + 1] += 1;
        if (e.from < n_blocks and e.to < n_blocks) out_off[e.from + 1] += 1;
    }
    for (graph.exceptional_targets) |et| {
        if (et.block < n_blocks and et.target < n_blocks) out_off[et.block + 1] += 1;
    }
    for (1..n_blocks + 1) |i| {
        in_off[i] += in_off[i - 1];
        out_off[i] += out_off[i - 1];
    }
    const in_edges = try allocator.alloc(u32, in_off[n_blocks]);
    defer allocator.free(in_edges);
    const cur_in = try allocator.dupe(usize, in_off[0..n_blocks]);
    defer allocator.free(cur_in);
    const out_succ = try allocator.alloc(u32, out_off[n_blocks]);
    defer allocator.free(out_succ);
    const cur_out = try allocator.dupe(usize, out_off[0..n_blocks]);
    defer allocator.free(cur_out);
    for (graph.edges, 0..) |e, ei| {
        if (e.to < n_blocks) {
            in_edges[cur_in[e.to]] = @intCast(ei);
            cur_in[e.to] += 1;
        }
        if (e.from < n_blocks and e.to < n_blocks) {
            out_succ[cur_out[e.from]] = e.to;
            cur_out[e.from] += 1;
        }
    }
    for (graph.exceptional_targets) |et| {
        if (et.block < n_blocks and et.target < n_blocks) {
            out_succ[cur_out[et.block]] = et.target;
            cur_out[et.block] += 1;
        }
    }

    // Iterative DFS for RPO over blocks.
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
    for (0..n_blocks) |start_b| {
        if (seen[start_b]) continue;
        seen[start_b] = true;
        dfs.appendAssumeCapacity(.{ .b = @intCast(start_b), .next = out_off[start_b] });
        while (dfs.items.len != 0) {
            const top = &dfs.items[dfs.items.len - 1];
            if (top.next < out_off[top.b + 1]) {
                const child = out_succ[top.next];
                top.next += 1;
                if (!seen[child]) {
                    seen[child] = true;
                    dfs.appendAssumeCapacity(.{ .b = child, .next = out_off[child] });
                }
            } else {
                rpo.appendAssumeCapacity(top.b);
                _ = dfs.pop();
            }
        }
    }
    std.mem.reverse(u32, rpo.items);

    const rank = try allocator.alloc(u32, n_blocks);
    defer allocator.free(rank);
    @memset(rank, none);
    for (rpo.items, 0..) |b, ri| rank[b] = @intCast(ri);

    // Group non-leaf nodes by block in creation order (`block_argument`s first).
    const blk_node_off = try allocator.alloc(usize, n_blocks + 1);
    defer allocator.free(blk_node_off);
    @memset(blk_node_off, 0);
    for (nodes) |node| {
        if (node.block < n_blocks) blk_node_off[node.block + 1] += 1;
    }
    for (1..n_blocks + 1) |i| blk_node_off[i] += blk_node_off[i - 1];
    const blk_nodes = try allocator.alloc(u32, blk_node_off[n_blocks]);
    defer allocator.free(blk_nodes);
    const cur_bn = try allocator.dupe(usize, blk_node_off[0..n_blocks]);
    defer allocator.free(cur_bn);
    for (nodes) |node| {
        if (node.block < n_blocks) {
            blk_nodes[cur_bn[node.block]] = node.id;
            cur_bn[node.block] += 1;
        }
    }

    // 3. Monotone fixed-point invariant-phi origin table (handles single-pred
    //    pass-throughs, unchanged diamond merges, and arbitrarily nested loops).
    const inv_origin = try allocator.alloc(optimizer.ValueId, n_nodes);
    defer allocator.free(inv_origin);
    for (0..n_nodes) |i| inv_origin[i] = @intCast(i);

    var origin_changed = true;
    var origin_iter: usize = 0;
    while (origin_changed and origin_iter < 16) : (origin_iter += 1) {
        origin_changed = false;
        for (rpo.items) |b| {
            if (has_exceptional_in[b]) continue;
            const edges_to_b = in_edges[in_off[b]..in_off[b + 1]];
            if (edges_to_b.len == 0) continue;
            var phi_ordinal: usize = 0;
            for (blk_nodes[blk_node_off[b]..blk_node_off[b + 1]]) |id| {
                const node = nodes[id];
                if (node.kind != .block_argument) continue;
                const slot = phi_ordinal;
                phi_ordinal += 1;
                var entry_origin: ?optimizer.ValueId = null;
                var ok = true;
                for (edges_to_b) |ei| {
                    const e = graph.edges[ei];
                    if (slot >= e.argument_count) {
                        ok = false;
                        break;
                    }
                    const src = graph.edge_arguments[e.first_argument + slot];
                    const src_orig = inv_origin[src];
                    if (e.from != none and e.from < n_blocks and rank[e.from] >= rank[b]) {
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

    // 4. Monotone forward RPO pass to full convergence: join `block_argument`
    //    facts across loop-invariant phis and inductive numeric accumulators,
    //    and propagate through binary expressions. If the safety iteration cap
    //    is ever reached without convergence, fail-closed remaining entries to
    //    `.unknown` / `.boxed_managed`.
    const max_fact_iters: usize = @max(@as(usize, 64), n_blocks * 4);
    var fact_changed = true;
    var fact_iter: usize = 0;
    while (fact_changed and fact_iter < max_fact_iters) : (fact_iter += 1) {
        fact_changed = false;
        for (rpo.items) |b| {
            const edges_to_b = in_edges[in_off[b]..in_off[b + 1]];
            var fact_phi_ordinal: usize = 0;
            for (blk_nodes[blk_node_off[b]..blk_node_off[b + 1]]) |id| {
                const node = nodes[id];
                const prev_fact = entries[id].fact;
                var fact = prev_fact;
                switch (node.kind) {
                    .block_argument => {
                        const slot = fact_phi_ordinal;
                        fact_phi_ordinal += 1;
                        if (!has_exceptional_in[b] and edges_to_b.len > 0) {
                            if (inv_origin[id] != id) {
                                fact = entries[inv_origin[id]].fact;
                            } else {
                                var joined: ?optimizer.ValueFact = null;
                                var all_entry_ok = true;
                                var all_back_invariant = true;
                                var all_back_numeric_inductive = true;
                                for (edges_to_b) |ei| {
                                    const e = graph.edges[ei];
                                    if (slot >= e.argument_count) {
                                        all_entry_ok = false;
                                        break;
                                    }
                                    const src = graph.edge_arguments[e.first_argument + slot];
                                    if (e.from != none and e.from < n_blocks and rank[e.from] >= rank[b]) {
                                        const src_orig = inv_origin[src];
                                        if (src_orig != id) {
                                            all_back_invariant = false;
                                            // Check inductive numeric update tree (up to depth 4):
                                            // e.g. `sum = (sum + (i * stride + base)) + (base * inv)`.
                                            const Induct = struct {
                                                fn ok(
                                                    ns: []const optimizer.ValueNode,
                                                    ents: []const ValueEntry,
                                                    origs: []const optimizer.ValueId,
                                                    phi_id: optimizer.ValueId,
                                                    expr: optimizer.ValueId,
                                                    depth: u8,
                                                ) bool {
                                                    if (expr >= ns.len) return false;
                                                    if (origs[expr] == phi_id or ents[expr].fact.isNumber()) return true;
                                                    if (depth >= 4) return false;
                                                    const en = ns[expr];
                                                    const is_arith = switch (en.kind) {
                                                        .add, .sub, .mul, .div, .mod => true,
                                                        else => false,
                                                    };
                                                    if (!is_arith) return false;
                                                    return ok(ns, ents, origs, phi_id, en.lhs, depth + 1) and
                                                        ok(ns, ents, origs, phi_id, en.rhs, depth + 1);
                                                }
                                            };
                                            if (!Induct.ok(nodes, entries, inv_origin, id, src, 0)) {
                                                all_back_numeric_inductive = false;
                                            }
                                        }
                                        continue;
                                    }
                                    const sf = entries[src].fact;
                                    joined = if (joined) |acc| optimizer.ValueFact.join(acc, sf) else sf;
                                }
                                if (all_entry_ok) {
                                    if (joined) |j| {
                                        if (all_back_invariant) {
                                            fact = j;
                                        } else if (all_back_numeric_inductive and j.isNumber()) {
                                            fact = .number_any;
                                        } else {
                                            // Widen back to `.unknown` when a backedge stops
                                            // proving numeric inductiveness on a later pass.
                                            fact = .unknown;
                                        }
                                    } else {
                                        fact = .unknown;
                                    }
                                } else {
                                    fact = .unknown;
                                }
                            }
                        } else {
                            fact = .unknown;
                        }
                    },
                    .add, .sub, .mul, .div, .mod, .lt, .le, .gt, .ge, .eq, .neq, .eq_strict, .neq_strict => {
                        if (node.lhs < n_nodes and node.rhs < n_nodes) {
                            const fl = entries[node.lhs].fact;
                            const fr = entries[node.rhs].fact;
                            if (!node.may_have_effect or (fl.isNumber() and fr.isNumber())) {
                                fact = optimizer.transferBinaryFact(node.kind, fl, fr);
                            } else if (mayProduceManaged(entries, node)) {
                                fact = .unknown;
                            } else if (node.kind == .sub or node.kind == .mul or node.kind == .div or node.kind == .mod) {
                                // At least one operand is proven non-BigInt, so
                                // normal completion always yields a Number.
                                fact = .number_any;
                            }
                        } else if (mayProduceManaged(entries, node)) {
                            fact = .unknown;
                        }
                    },
                    else => {
                        if (mayProduceManaged(entries, node)) fact = .unknown;
                    },
                }
                const repr = selectForFact(fact);
                if (!std.meta.eql(fact, prev_fact) or entries[id].repr != repr) {
                    entries[id] = .{
                        .fact = fact,
                        .repr = repr,
                        .reg_class = repr.registerClass(),
                        .needs_gc_root = repr.needsGcRoot(),
                    };
                    fact_changed = true;
                }
            }
        }
    }
    if (fact_changed) {
        // Did not reach a fixed point within safety cap: fail-closed all
        // non-leaf entries to `.boxed_managed` so no stale narrow type survives.
        for (nodes, 0..) |node, id| {
            switch (node.kind) {
                .constant, .true, .false, .null, .undefined => {},
                else => {
                    entries[id] = .{
                        .fact = .unknown,
                        .repr = .boxed_managed,
                        .reg_class = .gpr,
                        .needs_gc_root = true,
                    };
                },
            }
        }
    }

    // 4. Compute conversion boundaries and pass-level statistics.
    var stats = Stats{};
    for (entries) |e| {
        switch (e.repr) {
            .int32 => stats.int32_values += 1,
            .uint32 => stats.uint32_values += 1,
            .float64 => stats.float64_values += 1,
            .boolean => stats.boolean_values += 1,
            .boxed_primitive => stats.boxed_primitive_values += 1,
            .boxed_managed => stats.boxed_managed_values += 1,
        }
        if (!e.needs_gc_root) stats.elided_gc_roots += 1;
    }

    var conversions: std.ArrayListUnmanaged(ConversionSite) = .empty;
    errdefer conversions.deinit(allocator);

    // 4a. Operand boundaries.
    for (nodes) |node| {
        for ([_]optimizer.ValueId{ node.lhs, node.rhs, node.third }) |op_id| {
            if (op_id == optimizer.ValueNode.none or op_id >= n_nodes) continue;
            const from = entries[op_id].repr;
            const to = expectedOperandRepr(entries, node, from);
            const conv = conversionBetween(from, to);
            if (conv == .none) {
                if (from.isUnboxed()) stats.unboxed_operand_uses += 1;
            } else {
                try conversions.append(allocator, .{
                    .value = op_id,
                    .from = from,
                    .to = to,
                    .kind = conv,
                    .role = .operand,
                });
                switch (conv) {
                    .box_int32, .box_uint32, .box_float64, .box_boolean => stats.boxing_boundaries += 1,
                    .unbox_float64_guarded, .unbox_int32_guarded, .unbox_uint32_guarded, .unbox_boolean_guarded, .int32_to_uint32_guarded, .uint32_to_int32_guarded => stats.guarded_unbox_boundaries += 1,
                    else => {},
                }
            }
        }
    }

    // 4a-2. Phi-edge argument boundaries (`BoundaryRole.edge_arg`): record
    // explicit conversions whenever an edge argument's representation differs
    // from the destination `block_argument`'s representation.
    for (graph.edges) |e| {
        if (e.to >= n_blocks or e.argument_count == 0) continue;
        var slot: usize = 0;
        for (blk_nodes[blk_node_off[e.to]..blk_node_off[e.to + 1]]) |dst_id| {
            if (nodes[dst_id].kind != .block_argument) continue;
            if (slot >= e.argument_count) break;
            const src_id = graph.edge_arguments[e.first_argument + slot];
            slot += 1;
            if (src_id >= n_nodes) continue;
            const from = entries[src_id].repr;
            const to = entries[dst_id].repr;
            const conv = conversionBetween(from, to);
            if (conv != .none) {
                try conversions.append(allocator, .{
                    .value = src_id,
                    .from = from,
                    .to = to,
                    .kind = conv,
                    .role = .edge_arg,
                });
                switch (conv) {
                    .box_int32, .box_uint32, .box_float64, .box_boolean => stats.boxing_boundaries += 1,
                    .unbox_float64_guarded, .unbox_int32_guarded, .unbox_uint32_guarded, .unbox_boolean_guarded, .int32_to_uint32_guarded, .uint32_to_int32_guarded => stats.guarded_unbox_boundaries += 1,
                    else => {},
                }
            }
        }
    }

    // 4b. Return boundaries (canonical JS return value is NaN-boxed `Value`).
    for (graph.returns) |ret| {
        if (ret.value >= n_nodes) continue;
        const from = entries[ret.value].repr;
        const conv = conversionBetween(from, .boxed_managed);
        if (conv != .none) {
            try conversions.append(allocator, .{
                .value = ret.value,
                .from = from,
                .to = .boxed_managed,
                .kind = conv,
                .role = .return_value,
            });
            stats.boxing_boundaries += 1;
        }
    }

    // 4c. Frame-state deopt boundaries (unboxed values must materialize boxed on deopt).
    for (graph.frame_states) |fs| {
        const total = @as(usize, fs.local_count) + fs.stack_count;
        for (graph.frame_state_values[fs.first_value .. fs.first_value + total]) |val_id| {
            if (val_id >= n_nodes) continue;
            const from = entries[val_id].repr;
            const conv = conversionBetween(from, .boxed_managed);
            if (conv != .none) {
                try conversions.append(allocator, .{
                    .value = val_id,
                    .from = from,
                    .to = .boxed_managed,
                    .kind = conv,
                    .role = .frame_state,
                });
                stats.boxing_boundaries += 1;
            }
        }
    }

    return .{
        .allocator = allocator,
        .entries = entries,
        .conversions = try conversions.toOwnedSlice(allocator),
        .stats = stats,
    };
}

test "representation selection assigns int32, uint32, float64, boolean, and boxed_managed with exact GC-root elision (#470 / #1229)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // 1. Diamond safe-int merge: `if (p0) x = 10; else x = 20; return x + 5;`
    //    `x` merges to [10, 20] -> `.int32` (GPR, no GC root);
    //    `x + 5` has [15, 25] -> `.int32` (unboxed across the add, boxed only at return!).
    {
        var chunk = bc.Chunk.init(a);
        chunk.param_count = 1;
        chunk.local_count = 2;
        const k10 = try chunk.addConst(RuntimeValue.num(10));
        const k20 = try chunk.addConst(RuntimeValue.num(20));
        const k5 = try chunk.addConst(RuntimeValue.num(5));
        _ = try chunk.emit(.load_local, 0);
        const j_else = try chunk.emit(.jump_if_false, 0);
        _ = try chunk.emit(.load_const, k10);
        _ = try chunk.emit(.store_local, 1);
        _ = try chunk.emit(.pop, 0);
        const j_end = try chunk.emit(.jump, 0);
        chunk.code.items[j_else].a = @intCast(chunk.code.items.len);
        _ = try chunk.emit(.load_const, k20);
        _ = try chunk.emit(.store_local, 1);
        _ = try chunk.emit(.pop, 0);
        chunk.code.items[j_end].a = @intCast(chunk.code.items.len);
        _ = try chunk.emit(.load_local, 1);
        _ = try chunk.emit(.load_const, k5);
        _ = try chunk.emit(.add, 0);
        _ = try chunk.emit(.ret, 0);

        var plan = try optimizer.build(&chunk, std.testing.allocator);
        defer plan.deinit();
        try plan.verify(.function);

        var rplan = try analyze(&plan, std.testing.allocator);
        defer rplan.deinit();
        try rplan.verify(&plan);

        const ret_entry = rplan.entryAt(plan.graph.returns[0].value);
        try std.testing.expectEqual(Representation.int32, ret_entry.repr);
        try std.testing.expectEqual(RegisterClass.gpr, ret_entry.reg_class);
        try std.testing.expect(!ret_entry.needs_gc_root);
        try std.testing.expect(rplan.stats.int32_values >= 3);
        try std.testing.expect(rplan.stats.elided_gc_roots >= 3);
        try std.testing.expect(rplan.stats.boxing_boundaries >= 1);
    }

    // 2. Overflow & uint32 & `-0.0` negative controls:
    //    - `2^31 + 10` (`0x8000_000A`) -> `.uint32` (not `.int32`!)
    //    - `-0.0` -> `.float64` (NEVER `.int32` or `.uint32`!)
    //    - `2^32 + 5` -> `.float64`
    //    - `NaN` -> `.float64`
    try std.testing.expectEqual(Representation.int32, selectForFact(.{ .int_range = optimizer.IntRange.exact(42, false) }));
    try std.testing.expectEqual(Representation.uint32, selectForFact(.{ .int_range = optimizer.IntRange.exact(3_000_000_000, false) }));
    try std.testing.expectEqual(Representation.float64, selectForFact(.{ .int_range = optimizer.IntRange.exact(0, true) }));
    try std.testing.expectEqual(Representation.float64, selectForFact(.{ .int_range = optimizer.IntRange.exact(5_000_000_000, false) }));
    try std.testing.expectEqual(Representation.float64, selectForFact(.number_any));
    try std.testing.expectEqual(Representation.boolean, selectForFact(.{ .boolean = null }));
    try std.testing.expectEqual(Representation.boxed_primitive, selectForFact(.null_val));
    try std.testing.expectEqual(Representation.boxed_managed, selectForFact(.unknown));

    // 3. Managed argument & property read stay `.boxed_managed` with `needs_gc_root = true`,
    //    while comparison result `(p0 < 10)` is unboxed `.boolean` with `needs_gc_root = false`.
    {
        var chunk = bc.Chunk.init(a);
        chunk.param_count = 1;
        chunk.local_count = 1;
        const k10 = try chunk.addConst(RuntimeValue.num(10));
        _ = try chunk.emit(.load_local, 0);
        _ = try chunk.emit(.load_const, k10);
        _ = try chunk.emit(.lt, 0);
        _ = try chunk.emit(.ret, 0);

        var plan = try optimizer.build(&chunk, std.testing.allocator);
        defer plan.deinit();
        try plan.verify(.function);

        var rplan = try analyze(&plan, std.testing.allocator);
        defer rplan.deinit();
        try rplan.verify(&plan);

        // Argument 0 must remain `.boxed_managed` + GC-rooted.
        var saw_arg_managed = false;
        for (plan.graph.nodes, rplan.entries) |node, entry| {
            if (node.kind == .argument) {
                try std.testing.expectEqual(Representation.boxed_managed, entry.repr);
                try std.testing.expect(entry.needs_gc_root);
                saw_arg_managed = true;
            }
        }
        try std.testing.expect(saw_arg_managed);
        const ret_entry = rplan.entryAt(plan.graph.returns[0].value);
        try std.testing.expectEqual(Representation.boolean, ret_entry.repr);
        try std.testing.expect(!ret_entry.needs_gc_root);
    }

    // 4. Verifier rejects unsafe unboxing of a managed argument or `-0.0` int32.
    {
        var chunk = bc.Chunk.init(a);
        chunk.param_count = 1;
        chunk.local_count = 1;
        _ = try chunk.emit(.load_local, 0);
        _ = try chunk.emit(.ret, 0);
        var plan = try optimizer.build(&chunk, std.testing.allocator);
        defer plan.deinit();
        var rplan = try analyze(&plan, std.testing.allocator);
        defer rplan.deinit();
        var arg_idx: ?usize = null;
        for (plan.graph.nodes, 0..) |node, idx| {
            if (node.kind == .argument) {
                arg_idx = idx;
                break;
            }
        }
        const ai = arg_idx.?;
        rplan.entries[ai] = .{
            .fact = .{ .int_range = optimizer.IntRange.exact(0, false) },
            .repr = .int32,
            .reg_class = .gpr,
            .needs_gc_root = false,
        };
        try std.testing.expectError(error.UnsafeUnboxing, rplan.verify(&plan));

        // Also verify `-0.0` cannot be assigned `.int32` on a non-managed node.
        rplan.entries[ai] = .{ .fact = .unknown, .repr = .boxed_managed, .reg_class = .gpr, .needs_gc_root = true };
        var non_arg_idx: ?usize = null;
        for (plan.graph.nodes, 0..) |node, idx| {
            if (node.kind != .argument) {
                non_arg_idx = idx;
                break;
            }
        }
        if (non_arg_idx) |ni| {
            rplan.entries[ni] = .{
                .fact = .{ .int_range = optimizer.IntRange.exact(0, true) },
                .repr = .int32,
                .reg_class = .gpr,
                .needs_gc_root = false,
            };
            try std.testing.expectError(error.UnsafeInt32Range, rplan.verify(&plan));
        }
    }
}
