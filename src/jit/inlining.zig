//! Guarded call inlining planner, interprocedural effect/escape summaries, and
//! observability `InlineFrame` emission over `optimizer.Plan` (#468 / #469 / #481 / #501 / #1249).
//!
//! Operates strictly on verified `optimizer.Plan` SSA graphs and `bc.Chunk`
//! callees with fail-closed semantics:
//! - Interprocedural `CalleeSummary`: derives `is_pure`, `writes_heap`,
//!   `allocates`, `throws`, `calls_unknown`, `param_escapes` bitmask, and
//!   `returns_fresh_alloc` (factory pattern) via `optimizer.analyze` +
//!   `escape_analysis.analyze`.
//! - Monomorphic & bounded-polymorphic call-site planning driven by
//!   `cost_model.analyze` block frequencies and explicit `InlineBudget` caps.
//! - Multi-level inlining with strict cycle detection (rejects direct and
//!   mutual recursion with `.recursive_cycle`), realm/version/shape guards,
//!   and fail-closed rejection of megamorphic, cross-realm, `eval`/`with`,
//!   generator/async, and `arguments`-object callees.
//! - Interprocedural escape refinement: identifies caller `new_object` /
//!   `new_array` allocations whose sole escape was a monomorphically inlined
//!   call in a non-escaping parameter position, unlocking cross-call SRA.
//! - Emits a topologically acyclic `[]observability.InlineFrame` table directly
//!   consumable by `SignalSafeRegistry.lookupStack` and `CodeCache`.

const std = @import("std");
const bc = @import("../bytecode.zig");
const optimizer = @import("optimizer.zig");
const escape_analysis = @import("escape_analysis.zig");
const cost_model = @import("cost_model.zig");
const observability = @import("native_observability.zig");

pub const InlineBudget = struct {
    max_depth: u8 = 4,
    max_total_inlined_ops: u32 = 256,
    max_single_callee_ops: u32 = 64,
    max_polymorphic_targets: u8 = 2,
    max_megamorphic_targets: u8 = 4,
    min_polymorphic_share_pct: u8 = 20,
    min_site_frequency: f64 = 0.25,
};

pub const RejectReason = enum(u8) {
    no_profile,
    cold_site,
    call_kind_unsupported,
    megamorphic,
    cross_realm,
    eval_or_with,
    generator_or_async,
    uses_arguments,
    recursive_cycle,
    depth_limit,
    callee_too_large,
    bytecode_budget_exceeded,
    callee_not_optimizable,
    target_below_share_threshold,
    missing_frame_state,
    not_a_constructor,
};

pub const CallKind = enum(u8) {
    call,
    call_method,
    call_with_this,
    construct,
};

pub const CalleeTarget = struct {
    callee_id: u64,
    chunk: *const bc.Chunk,
    function_name: []const u8,
    source_url: []const u8 = "",
    script_id: u64 = 0,
    realm_id: u64 = 0,
    expected_callee_version: u64 = 1,
    expected_shape_id: ?u64 = null,
    call_count: u64 = 1,
    is_constructor: bool = false,
    has_eval_or_with: bool = false,
    is_generator_or_async: bool = false,
    uses_arguments_object: bool = false,
    source_byte_offset: usize = 0,
    source_line: usize = 1,
    source_column: usize = 1,
};

pub const CallSiteProfile = struct {
    caller_id: u64,
    origin: u32,
    targets: []const CalleeTarget,
};

pub const CalleeSummary = struct {
    callee_id: u64,
    param_count: u32,
    op_count: u32,
    bytecode_len: u32,
    loop_count: u16,
    is_pure: bool,
    writes_heap: bool,
    allocates: bool,
    throws: bool,
    calls_unknown: bool,
    /// Bit `k` (0 <= k < 64) is 1 iff formal parameter `k` may escape or be
    /// mutated inside the callee; 0 proves read-only non-escaping use.
    param_escapes: u64,
    /// Bit `k` (0 <= k < 64) is 1 iff the purity/non-escaping classification of
    /// formal parameter `k` depends on guarding that argument `k` is a plain
    /// non-Proxy data object with primitive own field values at the call site (#171).
    requires_plain_param_guard_mask: u64 = 0,
    /// True iff every return path returns a fresh callee-local object/array
    /// that does not otherwise escape inside the callee.
    returns_fresh_alloc: bool,
};

pub const InlineGuard = struct {
    callee_id: u64,
    expected_callee_version: u64,
    expected_shape_id: ?u64,
    expected_realm_id: u64,
    require_constructor: bool,
    requires_plain_param_guard_mask: u64 = 0,
};

pub const InlinedTarget = struct {
    guard: InlineGuard,
    summary: CalleeSummary,
    share_pct: u8,
    inline_frame_index: u32,
};

pub const InlineDecision = struct {
    caller_id: u64,
    parent_frame_index: ?u32,
    depth: u8,
    call_node_id: optimizer.ValueId,
    call_origin: u32,
    call_block: u32,
    call_kind: CallKind,
    frame_state_index: u32,
    site_frequency: f64,
    targets: []InlinedTarget,
    has_polymorphic_fallback: bool,
    rejected: ?RejectReason,
};

pub const RefinedAlloc = struct {
    alloc_id: optimizer.ValueId,
    alloc_origin: u32,
    sole_inlined_call_count: u32,
    requires_plain_param_guard_mask: u64 = 0,
};

pub const Stats = struct {
    call_sites_inspected: u32 = 0,
    sites_inlined_monomorphic: u32 = 0,
    sites_inlined_polymorphic: u32 = 0,
    sites_rejected: u32 = 0,
    total_inlined_targets: u32 = 0,
    total_inlined_ops: u32 = 0,
    max_depth_reached: u8 = 0,
    cycles_broken: u32 = 0,
    allocs_refined_non_escaping: u32 = 0,
};

pub const VerifyError = error{
    BudgetExceeded,
    DepthExceeded,
    InvalidDecisionState,
    RealmMismatch,
    CalleeTooLarge,
    InvalidInlineFrameTopology,
    RecursiveCyclePresent,
    InvalidRefinedAlloc,
};

pub const InliningPlan = struct {
    allocator: std.mem.Allocator,
    caller_id: u64,
    caller_realm_id: u64,
    budget: InlineBudget,
    decisions: []InlineDecision,
    inline_frames: []observability.InlineFrame,
    refined_allocs: []RefinedAlloc,
    stats: Stats,

    pub fn deinit(self: *InliningPlan) void {
        for (self.decisions) |d| {
            if (d.targets.len > 0) self.allocator.free(d.targets);
        }
        self.allocator.free(self.decisions);
        self.allocator.free(self.inline_frames);
        self.allocator.free(self.refined_allocs);
        self.* = undefined;
    }

    pub fn verify(
        self: *const InliningPlan,
        caller_plan: *const optimizer.Plan,
    ) VerifyError!void {
        // 1. Validate topological acyclicity of `inline_frames` (`parent < self_index`).
        for (self.inline_frames, 0..) |frame, i| {
            if (frame.parent) |p| {
                if (p >= i) return error.InvalidInlineFrameTopology;
            }
        }

        // 2. Validate every decision against budget, depth, realm, and cycle freedom.
        var total_ops: u32 = 0;
        for (self.decisions) |d| {
            if (d.depth == 0 or d.depth > self.budget.max_depth) return error.DepthExceeded;
            if (d.targets.len == 0) {
                if (d.rejected == null) return error.InvalidDecisionState;
                continue;
            }
            if (d.rejected != null) return error.InvalidDecisionState;
            if (d.targets.len > self.budget.max_polymorphic_targets) return error.BudgetExceeded;
            for (d.targets) |t| {
                if (t.guard.expected_realm_id != self.caller_realm_id) return error.RealmMismatch;
                if (t.guard.requires_plain_param_guard_mask != t.summary.requires_plain_param_guard_mask)
                    return error.InvalidDecisionState;
                if (t.summary.op_count > self.budget.max_single_callee_ops) return error.CalleeTooLarge;
                if (t.inline_frame_index >= self.inline_frames.len) return error.InvalidInlineFrameTopology;
                total_ops +|= t.summary.op_count;

                // Walk ancestor frames to guarantee zero recursive cycles in the inline tree.
                var cur = self.inline_frames[t.inline_frame_index].parent;
                if (t.guard.callee_id == self.caller_id) return error.RecursiveCyclePresent;
                while (cur) |p_idx| {
                    if (p_idx >= self.inline_frames.len) return error.InvalidInlineFrameTopology;
                    if (self.inline_frames[p_idx].function_identity == @as(usize, @truncate(t.guard.callee_id))) {
                        return error.RecursiveCyclePresent;
                    }
                    cur = self.inline_frames[p_idx].parent;
                }
            }
        }
        if (total_ops > self.budget.max_total_inlined_ops) return error.BudgetExceeded;

        // 3. Validate refined allocations point to real object/array allocations.
        for (self.refined_allocs) |ra| {
            if (ra.alloc_id >= caller_plan.graph.nodes.len) return error.InvalidRefinedAlloc;
            const kind = caller_plan.graph.nodes[ra.alloc_id].kind;
            if (kind != .new_object and kind != .new_array) return error.InvalidRefinedAlloc;
            if (ra.sole_inlined_call_count == 0) return error.InvalidRefinedAlloc;
        }
    }
};

fn isCallNodeKind(kind: optimizer.ValueKind) bool {
    return switch (kind) {
        .call,
        .call_eval,
        .call_method,
        .call_spread,
        .call_eval_spread,
        .call_with_this_spread,
        .call_with_this,
        .construct,
        .construct_spread,
        => true,
        else => false,
    };
}

fn supportedCallKind(kind: optimizer.ValueKind) ?CallKind {
    return switch (kind) {
        .call => .call,
        .call_method => .call_method,
        .call_with_this => .call_with_this,
        .construct => .construct,
        else => null,
    };
}

fn isMarkerNode(kind: optimizer.ValueKind) bool {
    return switch (kind) {
        .block_argument, .argument, .frame_slot, .constant, .undefined, .null, .true, .false => true,
        else => false,
    };
}

/// Analyze a single callee `bc.Chunk` and derive its interprocedural effect and
/// parameter-escape summary.
pub fn analyzeCallee(
    allocator: std.mem.Allocator,
    callee_id: u64,
    chunk: *const bc.Chunk,
) optimizer.BuildError!CalleeSummary {
    var plan = try optimizer.build(chunk, allocator);
    defer plan.deinit();

    const graph = &plan.graph;
    const nodes = graph.nodes;
    const n_nodes = nodes.len;

    var op_count: u32 = 0;
    var writes_heap = false;
    var allocates = false;
    var throws = false;
    var calls_unknown = false;

    // Track which formal parameters (bits 0..63) can flow into each SSA ValueId,
    // plus a conservative flag for parameters >= 64 that do not fit in the u64 mask.
    const param_mask = try allocator.alloc(u64, n_nodes);
    defer allocator.free(param_mask);
    @memset(param_mask, 0);
    const has_high_param = try allocator.alloc(bool, n_nodes);
    defer allocator.free(has_high_param);
    @memset(has_high_param, false);
    for (nodes, 0..) |node, i| {
        if (node.kind == .block_argument and node.block == 0 and node.immediate < chunk.param_count) {
            if (node.immediate < 64) {
                param_mask[i] = @as(u64, 1) << @intCast(node.immediate);
            } else {
                has_high_param[i] = true;
            }
        } else if (node.kind == .argument) {
            if (node.immediate < 64) {
                param_mask[i] = @as(u64, 1) << @intCast(node.immediate);
            } else {
                has_high_param[i] = true;
            }
        }
    }
    var mask_changed = true;
    while (mask_changed) {
        mask_changed = false;
        for (graph.edges) |edge| {
            var ordinal: usize = 0;
            for (nodes) |phi| {
                if (phi.kind != .block_argument or phi.block != edge.to) continue;
                const slot = ordinal;
                ordinal += 1;
                if (slot >= edge.argument_count) break;
                const src = graph.edge_arguments[edge.first_argument + slot];
                if (src < n_nodes) {
                    const merged = param_mask[phi.id] | param_mask[src];
                    if (merged != param_mask[phi.id]) {
                        param_mask[phi.id] = merged;
                        mask_changed = true;
                    }
                    if (has_high_param[src] and !has_high_param[phi.id]) {
                        has_high_param[phi.id] = true;
                        mask_changed = true;
                    }
                }
            }
        }
    }

    var param_escapes: u64 = if (chunk.param_count >= 64) std.math.maxInt(u64) else 0;
    var requires_plain_param_guard_mask: u64 = 0;

    // Track nodes whose values come from a named property read on a formal
    // parameter (so `p.x + p.y` can be marked guarded-pure under
    // `requires_plain_param_guard_mask` without treating arbitrary effectful
    // binary/unary ops or unguarded `.get_prop` as pure, #171).
    const param_prop_mask = try allocator.alloc(u64, n_nodes);
    defer allocator.free(param_prop_mask);
    @memset(param_prop_mask, 0);

    // Returned parameters escape.
    for (graph.returns) |ret| {
        if (ret.value < n_nodes) param_escapes |= param_mask[ret.value];
    }

    for (nodes, 0..) |node, node_idx| {
        if (!isMarkerNode(node.kind)) op_count += 1;
        if (node.kind == .get_prop and node.lhs < n_nodes and param_mask[node.lhs] != 0) {
            param_prop_mask[node_idx] = param_mask[node.lhs];
        }
        if (node.may_have_effect) {
            switch (node.kind) {
                .new_object,
                .new_array,
                .make_closure,
                .init_prop,
                .branch_predicate,
                => {},
                .get_prop => {
                    if (node.lhs < n_nodes and param_mask[node.lhs] != 0 and !has_high_param[node.lhs]) {
                        requires_plain_param_guard_mask |= param_mask[node.lhs];
                    } else {
                        throws = true;
                        writes_heap = true;
                        calls_unknown = true;
                    }
                },
                .add,
                .sub,
                .mul,
                .div,
                .mod,
                .pow,
                .lt,
                .le,
                .gt,
                .ge,
                .eq,
                .neq,
                .eq_strict,
                .neq_strict,
                .not,
                .neg,
                .pos,
                .inc,
                .dec,
                .bit_not,
                .bit_and,
                .bit_or,
                .bit_xor,
                .shl,
                .shr,
                .ushr,
                => {
                    var guarded_param_bits: u64 = 0;
                    var all_guarded_or_prim = true;
                    for ([_]optimizer.ValueId{ node.lhs, node.rhs }) |op_id| {
                        if (op_id == optimizer.ValueNode.none) continue;
                        if (op_id >= n_nodes) {
                            all_guarded_or_prim = false;
                            break;
                        }
                        const op_n = nodes[op_id];
                        // Explicit primitive-producing allowlist: never classify
                        // `.block_argument` phis, `.argument` (incl. param >= 64),
                        // `.frame_slot`, or allocations as known primitives.
                        const is_known_prim = !has_high_param[op_id] and param_mask[op_id] == 0 and switch (op_n.kind) {
                            .constant, .undefined, .null, .true, .false => true,
                            .not,
                            .typeof_op,
                            .eq_strict,
                            .neq_strict,
                            .lt,
                            .le,
                            .gt,
                            .ge,
                            .eq,
                            .neq,
                            .add,
                            .sub,
                            .mul,
                            .div,
                            .mod,
                            .pow,
                            .neg,
                            .pos,
                            .inc,
                            .dec,
                            .bit_not,
                            .bit_and,
                            .bit_or,
                            .bit_xor,
                            .shl,
                            .shr,
                            .ushr,
                            => !op_n.may_have_effect,
                            else => false,
                        };
                        if (is_known_prim) continue;
                        if (param_prop_mask[op_id] != 0) {
                            guarded_param_bits |= param_prop_mask[op_id];
                            continue;
                        }
                        all_guarded_or_prim = false;
                        break;
                    }
                    if (all_guarded_or_prim and guarded_param_bits != 0) {
                        requires_plain_param_guard_mask |= guarded_param_bits;
                        param_prop_mask[node_idx] = guarded_param_bits;
                    } else {
                        throws = true;
                        writes_heap = true;
                        calls_unknown = true;
                    }
                },
                else => {
                    throws = true;
                    writes_heap = true;
                },
            }
        }
        switch (node.kind) {
            .new_object, .new_array, .make_closure, .eval_class => {
                allocates = true;
            },
            .get_prop, .branch_predicate => {
                // Read-only named property lookup or truthiness check does not escape `lhs`.
            },
            .init_prop => {
                // Storing a parameter into a newly allocated object escapes the stored parameter (`rhs`).
                if (node.rhs < n_nodes) param_escapes |= param_mask[node.rhs];
            },
            .set_prop, .set_index, .store_capture, .store_var, .store_binding_ref, .def_var, .def_lex, .init_getter, .init_setter, .init_spread, .array_spread, .init_proto, .init_prop_computed => {
                writes_heap = true;
                for ([_]optimizer.ValueId{ node.lhs, node.rhs, node.third }) |op_id| {
                    if (op_id != optimizer.ValueNode.none and op_id < n_nodes) {
                        param_escapes |= param_mask[op_id];
                    }
                }
            },
            .array_append => {
                if (node.lhs < n_nodes) {
                    if (escape_analysis.originAlloc(nodes, node.lhs) == null) writes_heap = true;
                    param_escapes |= param_mask[node.lhs];
                }
                if (node.rhs < n_nodes) param_escapes |= param_mask[node.rhs];
            },
            .call,
            .call_eval,
            .call_method,
            .call_spread,
            .call_eval_spread,
            .call_with_this_spread,
            .call_with_this,
            .construct,
            .construct_spread,
            => {
                calls_unknown = true;
            },
            .interpreter_value => {
                if (node.may_have_effect) writes_heap = true;
                for ([_]optimizer.ValueId{ node.lhs, node.rhs, node.third }) |op_id| {
                    if (op_id != optimizer.ValueNode.none and op_id < n_nodes) {
                        param_escapes |= param_mask[op_id];
                    }
                }
            },
            .block_argument, .argument, .frame_slot, .constant, .undefined, .null, .true, .false => {},
            else => {
                // Any other consumer (binary/unary coercions, dynamic get_index, etc.)
                // conservatively marks any parameter operand as escaping.
                for ([_]optimizer.ValueId{ node.lhs, node.rhs, node.third }) |op_id| {
                    if (op_id != optimizer.ValueNode.none and op_id < n_nodes) {
                        param_escapes |= param_mask[op_id];
                    }
                }
            },
        }
    }

    // Scan raw bytecode for mutating opcodes not represented as distinct
    // SSA write kinds (e.g. `delete_prop`, `delete_index`, `delete_name`,
    // private field/name writes).
    for (chunk.code.items) |inst| {
        switch (inst.op) {
            .delete_prop, .delete_index, .delete_name, .set_private_name, .init_private_field => {
                writes_heap = true;
            },
            else => {},
        }
    }

    // Any formal parameter visible in a hard-escape FrameState (`.call`, `.throw_`,
    // `.abrupt_*`, `.finally_dispatch`) conservatively escapes.
    for (graph.frame_states) |fs| {
        if (fs.kind == .throw_) throws = true;
        const hard = switch (fs.kind) {
            .call, .throw_, .abrupt_return, .abrupt_jump, .finally_dispatch => true,
            else => false,
        };
        if (!hard) continue;
        const total = @as(usize, fs.local_count) + fs.stack_count;
        for (graph.frame_state_values[fs.first_value .. fs.first_value + total]) |vid| {
            if (vid < n_nodes) param_escapes |= param_mask[vid];
        }
    }

    // Count natural loop headers (blocks targeted by a backedge from block id >= bid).
    var loop_count: u16 = 0;
    for (plan.blocks, 0..) |blk, bid| {
        const is_loop = outer: for (plan.blocks) |other| {
            if (other.id >= bid) {
                for (other.successors[0..other.successor_count]) |succ| {
                    if (succ == blk.id) break :outer true;
                }
            }
        } else false;
        if (is_loop) loop_count +|= 1;
    }

    // Check factory pattern: every return path returns a fresh local allocation
    // whose only escape is the return itself.
    var returns_fresh_alloc = graph.returns.len > 0 and !calls_unknown and !throws;
    if (returns_fresh_alloc) {
        for (graph.returns) |ret| {
            const alloc_id = escape_analysis.originAlloc(nodes, ret.value) orelse {
                returns_fresh_alloc = false;
                break;
            };
            const ak = nodes[alloc_id].kind;
            if (ak != .new_object and ak != .new_array) {
                returns_fresh_alloc = false;
                break;
            }
            // Verify the returned allocation never escapes via ANY non-local
            // consumer (store_var, store_capture, store_binding_ref, init_proto,
            // init_spread, comparisons, phi aliases, or storage as another
            // container's property/element value).
            for (nodes) |n| {
                const uses_lhs = n.lhs < n_nodes and escape_analysis.originAlloc(nodes, n.lhs) == alloc_id;
                const uses_rhs = n.rhs < n_nodes and escape_analysis.originAlloc(nodes, n.rhs) == alloc_id;
                const uses_third = n.third < n_nodes and escape_analysis.originAlloc(nodes, n.third) == alloc_id;
                if (!uses_lhs and !uses_rhs and !uses_third) continue;
                switch (n.kind) {
                    .init_prop, .set_prop, .array_append => {
                        if (uses_rhs or uses_third) {
                            returns_fresh_alloc = false;
                            break;
                        }
                    },
                    .set_index => {
                        if (uses_rhs or uses_third) {
                            returns_fresh_alloc = false;
                            break;
                        }
                    },
                    .get_prop, .get_index => {
                        if (uses_rhs or uses_third) {
                            returns_fresh_alloc = false;
                            break;
                        }
                    },
                    .branch_predicate => {},
                    else => {
                        returns_fresh_alloc = false;
                        break;
                    },
                }
            }
            if (returns_fresh_alloc) {
                for (graph.edges) |edge| {
                    for (graph.edge_arguments[edge.first_argument .. edge.first_argument + edge.argument_count]) |arg| {
                        if (arg < n_nodes and escape_analysis.originAlloc(nodes, arg) == alloc_id) {
                            returns_fresh_alloc = false;
                            break;
                        }
                    }
                    if (!returns_fresh_alloc) break;
                }
            }
            if (!returns_fresh_alloc) break;
        }
    }

    return .{
        .callee_id = callee_id,
        .param_count = chunk.param_count,
        .op_count = op_count,
        .bytecode_len = @intCast(chunk.code.items.len),
        .loop_count = loop_count,
        .is_pure = !writes_heap and !allocates and !throws and !calls_unknown,
        .writes_heap = writes_heap,
        .allocates = allocates,
        .throws = throws,
        .calls_unknown = calls_unknown,
        .param_escapes = param_escapes,
        .requires_plain_param_guard_mask = requires_plain_param_guard_mask,
        .returns_fresh_alloc = returns_fresh_alloc,
    };
}

fn findCallFrameStateIndex(graph: *const optimizer.ValueGraph, block: u32, origin: u32) ?u32 {
    for (graph.frame_states, 0..) |fs, i| {
        if (fs.kind == .call and fs.block == block and fs.origin == origin) {
            return @intCast(i);
        }
    }
    return null;
}

fn findProfile(profiles: []const CallSiteProfile, caller_id: u64, origin: u32) ?*const CallSiteProfile {
    for (profiles) |*p| {
        if (p.caller_id == caller_id and p.origin == origin) return p;
    }
    return null;
}

const PlannerContext = struct {
    allocator: std.mem.Allocator,
    caller_realm_id: u64,
    budget: InlineBudget,
    profiles: []const CallSiteProfile,
    decisions: std.ArrayListUnmanaged(InlineDecision) = .empty,
    inline_frames: std.ArrayListUnmanaged(observability.InlineFrame) = .empty,
    active_stack: std.ArrayListUnmanaged(u64) = .empty,
    stats: Stats = .{},

    fn deinitOnError(self: *PlannerContext) void {
        for (self.decisions.items) |d| {
            if (d.targets.len > 0) self.allocator.free(d.targets);
        }
        self.decisions.deinit(self.allocator);
        self.inline_frames.deinit(self.allocator);
        self.active_stack.deinit(self.allocator);
    }

    fn isOnActiveStack(self: *const PlannerContext, callee_id: u64) bool {
        for (self.active_stack.items) |id| {
            if (id == callee_id) return true;
        }
        return false;
    }

    fn planForPlan(
        self: *PlannerContext,
        caller_id: u64,
        caller_plan: *const optimizer.Plan,
        caller_chunk: *const bc.Chunk,
        parent_frame_index: ?u32,
        depth: u8,
        parent_frequency: f64,
    ) std.mem.Allocator.Error!void {
        var cost = try cost_model.analyze(caller_plan, caller_chunk, .aarch64, .{}, self.allocator);
        defer cost.deinit();

        const graph = &caller_plan.graph;
        for (graph.nodes) |node| {
            if (!isCallNodeKind(node.kind)) continue;
            self.stats.call_sites_inspected += 1;

            const blk_freq = if (node.block < cost.block_metrics.len) cost.block_metrics[node.block].frequency else 1.0;
            const site_freq = parent_frequency * blk_freq;

            const fs_idx = findCallFrameStateIndex(graph, node.block, node.origin) orelse {
                self.stats.sites_rejected += 1;
                try self.decisions.append(self.allocator, .{
                    .caller_id = caller_id,
                    .parent_frame_index = parent_frame_index,
                    .depth = depth,
                    .call_node_id = node.id,
                    .call_origin = node.origin,
                    .call_block = node.block,
                    .call_kind = supportedCallKind(node.kind) orelse .call,
                    .frame_state_index = optimizer.Block.none,
                    .site_frequency = site_freq,
                    .targets = &.{},
                    .has_polymorphic_fallback = false,
                    .rejected = .missing_frame_state,
                });
                continue;
            };

            const call_kind = supportedCallKind(node.kind) orelse {
                self.stats.sites_rejected += 1;
                try self.decisions.append(self.allocator, .{
                    .caller_id = caller_id,
                    .parent_frame_index = parent_frame_index,
                    .depth = depth,
                    .call_node_id = node.id,
                    .call_origin = node.origin,
                    .call_block = node.block,
                    .call_kind = .call,
                    .frame_state_index = fs_idx,
                    .site_frequency = site_freq,
                    .targets = &.{},
                    .has_polymorphic_fallback = false,
                    .rejected = .call_kind_unsupported,
                });
                continue;
            };

            const prof = findProfile(self.profiles, caller_id, node.origin) orelse {
                self.stats.sites_rejected += 1;
                try self.decisions.append(self.allocator, .{
                    .caller_id = caller_id,
                    .parent_frame_index = parent_frame_index,
                    .depth = depth,
                    .call_node_id = node.id,
                    .call_origin = node.origin,
                    .call_block = node.block,
                    .call_kind = call_kind,
                    .frame_state_index = fs_idx,
                    .site_frequency = site_freq,
                    .targets = &.{},
                    .has_polymorphic_fallback = false,
                    .rejected = .no_profile,
                });
                continue;
            };

            if (prof.targets.len == 0) {
                self.stats.sites_rejected += 1;
                try self.decisions.append(self.allocator, .{
                    .caller_id = caller_id,
                    .parent_frame_index = parent_frame_index,
                    .depth = depth,
                    .call_node_id = node.id,
                    .call_origin = node.origin,
                    .call_block = node.block,
                    .call_kind = call_kind,
                    .frame_state_index = fs_idx,
                    .site_frequency = site_freq,
                    .targets = &.{},
                    .has_polymorphic_fallback = false,
                    .rejected = .no_profile,
                });
                continue;
            }

            if (site_freq < self.budget.min_site_frequency) {
                self.stats.sites_rejected += 1;
                try self.decisions.append(self.allocator, .{
                    .caller_id = caller_id,
                    .parent_frame_index = parent_frame_index,
                    .depth = depth,
                    .call_node_id = node.id,
                    .call_origin = node.origin,
                    .call_block = node.block,
                    .call_kind = call_kind,
                    .frame_state_index = fs_idx,
                    .site_frequency = site_freq,
                    .targets = &.{},
                    .has_polymorphic_fallback = false,
                    .rejected = .cold_site,
                });
                continue;
            }

            if (prof.targets.len > self.budget.max_megamorphic_targets) {
                self.stats.sites_rejected += 1;
                try self.decisions.append(self.allocator, .{
                    .caller_id = caller_id,
                    .parent_frame_index = parent_frame_index,
                    .depth = depth,
                    .call_node_id = node.id,
                    .call_origin = node.origin,
                    .call_block = node.block,
                    .call_kind = call_kind,
                    .frame_state_index = fs_idx,
                    .site_frequency = site_freq,
                    .targets = &.{},
                    .has_polymorphic_fallback = false,
                    .rejected = .megamorphic,
                });
                continue;
            }

            // Compute total call count and sort target indices by descending call_count.
            var total_calls: u64 = 0;
            for (prof.targets) |t| total_calls +|= @max(t.call_count, 1);

            const order = try self.allocator.alloc(usize, prof.targets.len);
            defer self.allocator.free(order);
            for (order, 0..) |*slot, idx| slot.* = idx;
            var si: usize = 1;
            while (si < order.len) : (si += 1) {
                const key = order[si];
                var sj = si;
                while (sj > 0 and prof.targets[order[sj - 1]].call_count < prof.targets[key].call_count) : (sj -= 1) {
                    order[sj] = order[sj - 1];
                }
                order[sj] = key;
            }

            var accepted: std.ArrayListUnmanaged(InlinedTarget) = .empty;
            defer accepted.deinit(self.allocator);
            const ChildWork = struct {
                target: CalleeTarget,
                frame_idx: u32,
                share_freq: f64,
            };
            var children: std.ArrayListUnmanaged(ChildWork) = .empty;
            defer children.deinit(self.allocator);

            var first_reject: ?RejectReason = null;
            var skipped_any = false;

            for (order) |tidx| {
                const target = prof.targets[tidx];
                const share_pct: u8 = @intCast(@min((@as(u128, @max(target.call_count, 1)) * 100) / @as(u128, total_calls), 100));

                if (accepted.items.len >= self.budget.max_polymorphic_targets) {
                    skipped_any = true;
                    break;
                }
                if (prof.targets.len > 1 and share_pct < self.budget.min_polymorphic_share_pct) {
                    if (first_reject == null) first_reject = .target_below_share_threshold;
                    skipped_any = true;
                    continue;
                }
                if (call_kind == .construct and !target.is_constructor) {
                    if (first_reject == null) first_reject = .not_a_constructor;
                    skipped_any = true;
                    continue;
                }
                if (target.realm_id != self.caller_realm_id) {
                    if (first_reject == null) first_reject = .cross_realm;
                    skipped_any = true;
                    continue;
                }
                if (target.has_eval_or_with) {
                    if (first_reject == null) first_reject = .eval_or_with;
                    skipped_any = true;
                    continue;
                }
                if (target.is_generator_or_async) {
                    if (first_reject == null) first_reject = .generator_or_async;
                    skipped_any = true;
                    continue;
                }
                if (target.uses_arguments_object) {
                    if (first_reject == null) first_reject = .uses_arguments;
                    skipped_any = true;
                    continue;
                }
                if (self.isOnActiveStack(target.callee_id)) {
                    self.stats.cycles_broken += 1;
                    if (first_reject == null) first_reject = .recursive_cycle;
                    skipped_any = true;
                    continue;
                }

                const summary = analyzeCallee(self.allocator, target.callee_id, target.chunk) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => {
                        if (first_reject == null) first_reject = .callee_not_optimizable;
                        skipped_any = true;
                        continue;
                    },
                };

                if (summary.op_count > self.budget.max_single_callee_ops) {
                    if (first_reject == null) first_reject = .callee_too_large;
                    skipped_any = true;
                    continue;
                }
                if (self.stats.total_inlined_ops +| summary.op_count > self.budget.max_total_inlined_ops) {
                    if (first_reject == null) first_reject = .bytecode_budget_exceeded;
                    skipped_any = true;
                    continue;
                }

                // Append topological observability `InlineFrame` (parent strictly precedes child).
                const frame_idx: u32 = @intCast(self.inline_frames.items.len);
                try self.inline_frames.append(self.allocator, .{
                    .parent = parent_frame_index,
                    .function_name = target.function_name,
                    .function_identity = @truncate(target.callee_id),
                    .script_id = target.script_id,
                    .source_url = target.source_url,
                    .bytecode_offset = node.origin,
                    .source = .{
                        .byte_offset = target.source_byte_offset,
                        .line = target.source_line,
                        .column = target.source_column,
                    },
                });

                try accepted.append(self.allocator, .{
                    .guard = .{
                        .callee_id = target.callee_id,
                        .expected_callee_version = target.expected_callee_version,
                        .expected_shape_id = target.expected_shape_id,
                        .expected_realm_id = target.realm_id,
                        .require_constructor = (call_kind == .construct or target.is_constructor),
                        .requires_plain_param_guard_mask = summary.requires_plain_param_guard_mask,
                    },
                    .summary = summary,
                    .share_pct = share_pct,
                    .inline_frame_index = frame_idx,
                });
                self.stats.total_inlined_ops += summary.op_count;
                self.stats.total_inlined_targets += 1;
                if (depth > self.stats.max_depth_reached) self.stats.max_depth_reached = depth;

                try children.append(self.allocator, .{
                    .target = target,
                    .frame_idx = frame_idx,
                    .share_freq = site_freq * (@as(f64, @floatFromInt(share_pct)) / 100.0),
                });
            }

            if (accepted.items.len == 0) {
                self.stats.sites_rejected += 1;
                try self.decisions.append(self.allocator, .{
                    .caller_id = caller_id,
                    .parent_frame_index = parent_frame_index,
                    .depth = depth,
                    .call_node_id = node.id,
                    .call_origin = node.origin,
                    .call_block = node.block,
                    .call_kind = call_kind,
                    .frame_state_index = fs_idx,
                    .site_frequency = site_freq,
                    .targets = &.{},
                    .has_polymorphic_fallback = false,
                    .rejected = first_reject orelse .no_profile,
                });
                continue;
            }

            const owned_targets = try accepted.toOwnedSlice(self.allocator);
            const has_fallback = skipped_any or (prof.targets.len > owned_targets.len) or (owned_targets.len > 1);
            if (owned_targets.len == 1 and !skipped_any and prof.targets.len == 1) {
                self.stats.sites_inlined_monomorphic += 1;
            } else {
                self.stats.sites_inlined_polymorphic += 1;
            }

            try self.decisions.append(self.allocator, .{
                .caller_id = caller_id,
                .parent_frame_index = parent_frame_index,
                .depth = depth,
                .call_node_id = node.id,
                .call_origin = node.origin,
                .call_block = node.block,
                .call_kind = call_kind,
                .frame_state_index = fs_idx,
                .site_frequency = site_freq,
                .targets = owned_targets,
                .has_polymorphic_fallback = has_fallback,
                .rejected = null,
            });

            // Recursively inspect nested call sites inside each inlined callee.
            for (children.items) |ch| {
                var child_plan = optimizer.build(ch.target.chunk, self.allocator) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => continue,
                };
                defer child_plan.deinit();

                if (depth >= self.budget.max_depth) {
                    // Record explicit `.depth_limit` rejection for nested call sites.
                    for (child_plan.graph.nodes) |cnode| {
                        if (!isCallNodeKind(cnode.kind)) continue;
                        self.stats.call_sites_inspected += 1;
                        self.stats.sites_rejected += 1;
                        const cfs_idx = findCallFrameStateIndex(&child_plan.graph, cnode.block, cnode.origin) orelse optimizer.Block.none;
                        try self.decisions.append(self.allocator, .{
                            .caller_id = ch.target.callee_id,
                            .parent_frame_index = ch.frame_idx,
                            .depth = depth,
                            .call_node_id = cnode.id,
                            .call_origin = cnode.origin,
                            .call_block = cnode.block,
                            .call_kind = supportedCallKind(cnode.kind) orelse .call,
                            .frame_state_index = cfs_idx,
                            .site_frequency = ch.share_freq,
                            .targets = &.{},
                            .has_polymorphic_fallback = false,
                            .rejected = .depth_limit,
                        });
                    }
                    continue;
                }

                try self.active_stack.append(self.allocator, ch.target.callee_id);
                defer _ = self.active_stack.pop();
                try self.planForPlan(
                    ch.target.callee_id,
                    &child_plan,
                    ch.target.chunk,
                    ch.frame_idx,
                    depth + 1,
                    ch.share_freq,
                );
            }
        }
    }
};

fn computeRefinedAllocs(
    allocator: std.mem.Allocator,
    caller_plan: *const optimizer.Plan,
    decisions: []const InlineDecision,
) std.mem.Allocator.Error![]RefinedAlloc {
    var esc = try escape_analysis.analyze(caller_plan, allocator);
    defer esc.deinit();

    const graph = &caller_plan.graph;
    const nodes = graph.nodes;
    const n_nodes = nodes.len;

    // Index top-level (depth == 1) monomorphic inlined decisions by `frame_state_index`.
    var mono_by_fs = try allocator.alloc(?*const InlineDecision, graph.frame_states.len);
    defer allocator.free(mono_by_fs);
    @memset(mono_by_fs, null);
    for (decisions) |*d| {
        if (d.depth == 1 and d.targets.len == 1 and !d.has_polymorphic_fallback and d.frame_state_index < mono_by_fs.len) {
            mono_by_fs[d.frame_state_index] = d;
        }
    }

    // Track allocations that hard-escape outside monomorphic inlined calls.
    var disqualified = try allocator.alloc(bool, n_nodes);
    defer allocator.free(disqualified);
    for (nodes, 0..) |node, i| {
        disqualified[i] = (node.kind != .new_object and node.kind != .new_array) or esc.states[i] != .global_escape;
    }

    // Track per-node escape disqualification so escaping `block_argument` phis
    // and container stores propagate disqualification backwards to every
    // originating allocation (#172).
    var node_disqualified = try allocator.alloc(bool, n_nodes);
    defer allocator.free(node_disqualified);
    @memset(node_disqualified, false);

    const markDisqualified = struct {
        fn call(ns: []const optimizer.ValueNode, nd: []bool, vid: optimizer.ValueId) void {
            if (vid == optimizer.ValueNode.none or vid >= ns.len) return;
            nd[vid] = true;
            if (escape_analysis.originAlloc(ns, vid)) |aid| nd[aid] = true;
        }
    }.call;

    // Any return disqualifies the returned allocation / phi.
    for (graph.returns) |ret| {
        markDisqualified(nodes, node_disqualified, ret.value);
    }

    // Helper matching escape_analysis.constantArrayIndex: finite integer in [0, 2^32 - 1).
    const validConstArrayIndex = struct {
        fn get(ns: []const optimizer.ValueNode, id: optimizer.ValueId) ?u32 {
            if (id >= ns.len or ns[id].kind != .constant) return null;
            const v = @import("../value.zig").Value.fromRawBits(ns[id].immediate);
            if (!v.isNumber()) return null;
            const f = v.asNum();
            if (!std.math.isFinite(f) or @trunc(f) != f or f < 0 or f >= @as(f64, @floatFromInt(std.math.maxInt(u32))))
                return null;
            return @intFromFloat(f);
        }
    }.get;

    // Any escaping SSA operation (other than safe property/element reads/writes on the alloc itself) disqualifies it.
    for (nodes) |node| {
        switch (node.kind) {
            .init_prop => {
                markDisqualified(nodes, node_disqualified, node.rhs);
                if (node.lhs < n_nodes and nodes[node.lhs].kind == .block_argument) {
                    markDisqualified(nodes, node_disqualified, node.lhs);
                }
            },
            .set_prop => {
                // Storing an alloc/phi as a value into an escaping container disqualifies the stored value.
                markDisqualified(nodes, node_disqualified, node.rhs);
                const lhs_alloc = escape_analysis.originAlloc(nodes, node.lhs);
                if (lhs_alloc == null or nodes[lhs_alloc.?].kind != .new_object) {
                    markDisqualified(nodes, node_disqualified, node.lhs);
                } else {
                    // Reject uninitialized `.set_prop` on `.new_object` (may invoke Object.prototype setter).
                    var has_prior_init = false;
                    for (nodes) |prev| {
                        if ((prev.kind == .init_prop or prev.kind == .set_prop) and prev.id < node.id and
                            prev.block == node.block and escape_analysis.originAlloc(nodes, prev.lhs) == lhs_alloc.? and
                            prev.immediate == node.immediate)
                        {
                            has_prior_init = true;
                            break;
                        }
                    }
                    if (!has_prior_init) markDisqualified(nodes, node_disqualified, node.lhs);
                }
            },
            .array_append => {
                markDisqualified(nodes, node_disqualified, node.rhs);
                if (node.lhs < n_nodes and nodes[node.lhs].kind == .block_argument) {
                    markDisqualified(nodes, node_disqualified, node.lhs);
                }
            },
            .get_prop => {
                // Disqualify `.get_prop` on `.new_array` or uninitialized `.get_prop` on `.new_object`
                // (may invoke prototype getters with `this === receiver`).
                if (escape_analysis.originAlloc(nodes, node.lhs)) |lhs_alloc| {
                    if (nodes[lhs_alloc].kind == .new_array) {
                        markDisqualified(nodes, node_disqualified, node.lhs);
                    } else if (nodes[lhs_alloc].kind == .new_object) {
                        var has_prior_init = false;
                        for (nodes) |prev| {
                            if ((prev.kind == .init_prop or prev.kind == .set_prop) and prev.id < node.id and
                                prev.block == node.block and escape_analysis.originAlloc(nodes, prev.lhs) == lhs_alloc and
                                prev.immediate == node.immediate)
                            {
                                has_prior_init = true;
                                break;
                            }
                        }
                        if (!has_prior_init) markDisqualified(nodes, node_disqualified, node.lhs);
                    }
                }
            },
            .new_object, .new_array, .branch_predicate, .block_argument, .argument, .frame_slot, .constant, .undefined, .null, .true, .false => {},
            .get_index => {
                // Only valid non-negative integer constant index reads on `new_array` are safe.
                const lhs_alloc = escape_analysis.originAlloc(nodes, node.lhs);
                const const_idx = validConstArrayIndex(nodes, node.rhs);
                if (!(lhs_alloc != null and nodes[lhs_alloc.?].kind == .new_array and const_idx != null)) {
                    markDisqualified(nodes, node_disqualified, node.lhs);
                }
                markDisqualified(nodes, node_disqualified, node.rhs);
            },
            .set_index => {
                const lhs_alloc = escape_analysis.originAlloc(nodes, node.lhs);
                const const_idx = validConstArrayIndex(nodes, node.rhs);
                var safe_set_index = false;
                if (lhs_alloc != null and nodes[lhs_alloc.?].kind == .new_array and const_idx != null) {
                    var prior_appends: u32 = 0;
                    for (nodes) |prev| {
                        if (prev.kind == .array_append and prev.id < node.id and prev.block == node.block and
                            escape_analysis.originAlloc(nodes, prev.lhs) == lhs_alloc.?)
                        {
                            prior_appends +|= 1;
                        }
                    }
                    safe_set_index = const_idx.? < prior_appends;
                }
                if (!safe_set_index) {
                    markDisqualified(nodes, node_disqualified, node.lhs);
                }
                markDisqualified(nodes, node_disqualified, node.rhs);
                markDisqualified(nodes, node_disqualified, node.third);
            },
            else => {
                for ([_]optimizer.ValueId{ node.lhs, node.rhs, node.third }) |op_id| {
                    markDisqualified(nodes, node_disqualified, op_id);
                }
            },
        }
    }

    var inlined_call_counts = try allocator.alloc(u32, n_nodes);
    defer allocator.free(inlined_call_counts);
    @memset(inlined_call_counts, 0);

    var refined_plain_guard_masks = try allocator.alloc(u64, n_nodes);
    defer allocator.free(refined_plain_guard_masks);
    @memset(refined_plain_guard_masks, 0);

    // Inspect every hard-escape FrameState: only monomorphically inlined `.call`
    // sites where the callee never throws/calls unknown and every argument
    // position holding `aid` has `param_escapes` bit clear are permitted.
    for (graph.frame_states, 0..) |fs, fs_idx| {
        const total = @as(usize, fs.local_count) + fs.stack_count;
        const vals = graph.frame_state_values[fs.first_value .. fs.first_value + total];
        switch (fs.kind) {
            .throw_, .abrupt_return, .abrupt_jump, .finally_dispatch => {
                for (vals) |vid| {
                    markDisqualified(nodes, node_disqualified, vid);
                }
            },
            .call => {
                const maybe_dec = mono_by_fs[fs_idx];
                if (maybe_dec == null) {
                    for (vals) |vid| {
                        markDisqualified(nodes, node_disqualified, vid);
                    }
                    continue;
                }
                const dec = maybe_dec.?;
                const summary = dec.targets[0].summary;
                if (summary.throws or summary.calls_unknown) {
                    for (vals) |vid| {
                        markDisqualified(nodes, node_disqualified, vid);
                    }
                    continue;
                }

                const call_node = nodes[dec.call_node_id];
                const argc: usize = @intCast(call_node.immediate);
                const prefix_slots: usize = switch (dec.call_kind) {
                    .call, .construct, .call_method => 1,
                    .call_with_this => 2,
                };
                const required = prefix_slots + argc;
                if (required > fs.stack_count) {
                    for (vals) |vid| {
                        markDisqualified(nodes, node_disqualified, vid);
                    }
                    continue;
                }
                const stack_slice = vals[fs.local_count..];
                const call_base = stack_slice.len - required;

                // Prefix slots (callee / receiver / this) conservatively disqualify if passed directly.
                for (stack_slice[call_base .. call_base + prefix_slots]) |vid| {
                    markDisqualified(nodes, node_disqualified, vid);
                }
                // Check whether any guarded parameter slot in `requires_plain_param_guard_mask`
                // is omitted (becomes `undefined` and throws on property read) or is a known
                // nullish/non-object primitive, in which case the callee can throw or fail the guard.
                var guarded_param_invalid = false;
                if (summary.requires_plain_param_guard_mask != 0) {
                    if (argc < 64) {
                        const omitted_mask = summary.requires_plain_param_guard_mask >> @intCast(argc);
                        if (omitted_mask != 0) guarded_param_invalid = true;
                    }
                    if (!guarded_param_invalid) {
                        for (0..@min(argc, 64)) |arg_i| {
                            if ((summary.requires_plain_param_guard_mask & (@as(u64, 1) << @intCast(arg_i))) == 0) continue;
                            const vid = stack_slice[call_base + prefix_slots + arg_i];
                            if (vid < n_nodes) {
                                switch (nodes[vid].kind) {
                                    .null, .undefined, .true, .false, .constant => {
                                        guarded_param_invalid = true;
                                        break;
                                    },
                                    else => {},
                                }
                            }
                        }
                    }
                }
                if (guarded_param_invalid) {
                    for (vals) |vid| {
                        markDisqualified(nodes, node_disqualified, vid);
                    }
                    continue;
                }
                // Check each argument slot against `summary.param_escapes`.
                for (0..argc) |arg_i| {
                    const vid = stack_slice[call_base + prefix_slots + arg_i];
                    const escapes = if (arg_i >= 64) true else ((summary.param_escapes & (@as(u64, 1) << @intCast(arg_i))) != 0);
                    if (escapes) {
                        markDisqualified(nodes, node_disqualified, vid);
                    } else if (escape_analysis.originAlloc(nodes, vid)) |aid| {
                        inlined_call_counts[aid] += 1;
                        refined_plain_guard_masks[aid] |= summary.requires_plain_param_guard_mask;
                    }
                }
                // Allocations only live in caller locals or below the call frame do not escape into a pure/non-throwing callee.
                for (vals[0 .. fs.local_count + call_base]) |vid| {
                    if (escape_analysis.originAlloc(nodes, vid)) |aid| {
                        if (inlined_call_counts[aid] == 0) inlined_call_counts[aid] = 1;
                        refined_plain_guard_masks[aid] |= summary.requires_plain_param_guard_mask;
                    }
                }
            },
            else => {},
        }
    }

    // Backwards fixpoint over `block_argument` phi edges so an allocation flowing
    // into a disqualified phi is also disqualified (#172).
    var prop_changed = true;
    while (prop_changed) {
        prop_changed = false;
        for (graph.edges) |edge| {
            var ordinal: usize = 0;
            for (nodes) |phi| {
                if (phi.kind != .block_argument or phi.block != edge.to) continue;
                const slot = ordinal;
                ordinal += 1;
                if (slot >= edge.argument_count) break;
                if (!node_disqualified[phi.id]) continue;
                const src = graph.edge_arguments[edge.first_argument + slot];
                if (src < n_nodes) {
                    if (!node_disqualified[src]) {
                        node_disqualified[src] = true;
                        prop_changed = true;
                    }
                    if (escape_analysis.originAlloc(nodes, src)) |aid| {
                        if (!node_disqualified[aid]) {
                            node_disqualified[aid] = true;
                            prop_changed = true;
                        }
                    }
                }
            }
        }
    }
    for (0..n_nodes) |i| {
        if (node_disqualified[i]) disqualified[i] = true;
    }

    var out: std.ArrayListUnmanaged(RefinedAlloc) = .empty;
    errdefer out.deinit(allocator);
    for (nodes, 0..) |node, i| {
        if (!disqualified[i] and inlined_call_counts[i] > 0) {
            try out.append(allocator, .{
                .alloc_id = @intCast(i),
                .alloc_origin = node.origin,
                .sole_inlined_call_count = inlined_call_counts[i],
                .requires_plain_param_guard_mask = refined_plain_guard_masks[i],
            });
        }
    }
    return out.toOwnedSlice(allocator);
}

/// Plan guarded call inlining, interprocedural escape refinement, and
/// observability `InlineFrame` metadata for `caller_plan` under `budget`.
pub fn planInlining(
    allocator: std.mem.Allocator,
    caller_id: u64,
    caller_realm_id: u64,
    caller_plan: *const optimizer.Plan,
    caller_chunk: *const bc.Chunk,
    profiles: []const CallSiteProfile,
    budget: InlineBudget,
) std.mem.Allocator.Error!InliningPlan {
    var ctx = PlannerContext{
        .allocator = allocator,
        .caller_realm_id = caller_realm_id,
        .budget = budget,
        .profiles = profiles,
    };
    errdefer ctx.deinitOnError();

    try ctx.active_stack.append(allocator, caller_id);
    try ctx.planForPlan(caller_id, caller_plan, caller_chunk, null, 1, 1.0);
    ctx.active_stack.deinit(allocator);

    const decisions = try ctx.decisions.toOwnedSlice(allocator);
    errdefer {
        for (decisions) |d| {
            if (d.targets.len > 0) allocator.free(d.targets);
        }
        allocator.free(decisions);
    }
    const inline_frames = try ctx.inline_frames.toOwnedSlice(allocator);
    errdefer allocator.free(inline_frames);

    const refined = try computeRefinedAllocs(allocator, caller_plan, decisions);
    ctx.stats.allocs_refined_non_escaping = @intCast(refined.len);

    return .{
        .allocator = allocator,
        .caller_id = caller_id,
        .caller_realm_id = caller_realm_id,
        .budget = budget,
        .decisions = decisions,
        .inline_frames = inline_frames,
        .refined_allocs = refined,
        .stats = ctx.stats,
    };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const RuntimeValue = @import("../value.zig").Value;

fn buildSumPointCallee(arena: std.mem.Allocator) !bc.Chunk {
    // function sumPoint(p) { return p.x + p.y; }
    var c = bc.Chunk.init(arena);
    c.param_count = 1;
    c.local_count = 1;
    const x_idx = try c.addName("x");
    const y_idx = try c.addName("y");
    _ = try c.emit(.load_local, 0);
    _ = try c.emit(.get_prop, x_idx);
    _ = try c.emit(.load_local, 0);
    _ = try c.emit(.get_prop, y_idx);
    _ = try c.emit(.add, 0);
    _ = try c.emit(.ret, 0);
    return c;
}

fn buildFactoryCallee(arena: std.mem.Allocator) !bc.Chunk {
    // function makePoint(a, b) { return { x: a, y: b }; }
    var c = bc.Chunk.init(arena);
    c.param_count = 2;
    c.local_count = 2;
    const x_idx = try c.addName("x");
    const y_idx = try c.addName("y");
    _ = try c.emit(.new_object, 0);
    _ = try c.emit(.load_local, 0);
    _ = try c.emit(.init_prop, x_idx);
    _ = try c.emit(.load_local, 1);
    _ = try c.emit(.init_prop, y_idx);
    _ = try c.emit(.ret, 0);
    return c;
}

fn buildEscapingCallee(arena: std.mem.Allocator) !bc.Chunk {
    // function mutateAndReturn(p, v) { p.x = v; return p; }
    var c = bc.Chunk.init(arena);
    c.param_count = 2;
    c.local_count = 2;
    const x_idx = try c.addName("x");
    _ = try c.emit(.load_local, 0);
    _ = try c.emit(.load_local, 1);
    _ = try c.emit(.set_prop, x_idx);
    _ = try c.emit(.pop, 0);
    _ = try c.emit(.load_local, 0);
    _ = try c.emit(.ret, 0);
    return c;
}

fn buildCallerAllocAndCall(arena: std.mem.Allocator) !bc.Chunk {
    // function caller(fn, a, b) { const p = { x: a, y: b }; return fn(p); }
    var c = bc.Chunk.init(arena);
    c.param_count = 3;
    c.local_count = 4;
    const x_idx = try c.addName("x");
    const y_idx = try c.addName("y");
    _ = try c.emit(.new_object, 0);
    _ = try c.emit(.load_local, 1);
    _ = try c.emit(.init_prop, x_idx);
    _ = try c.emit(.load_local, 2);
    _ = try c.emit(.init_prop, y_idx);
    _ = try c.emit(.store_local, 3);
    _ = try c.emit(.pop, 0);
    _ = try c.emit(.load_local, 0); // callee fn
    _ = try c.emit(.load_local, 3); // arg0 = p
    _ = try c.emit(.call, 1); // origin = 9
    _ = try c.emit(.ret, 0);
    return c;
}

fn buildTwoLevelWrapper(arena: std.mem.Allocator) !bc.Chunk {
    // function mid(fn, p) { return fn(p); }
    var c = bc.Chunk.init(arena);
    c.param_count = 2;
    c.local_count = 2;
    _ = try c.emit(.load_local, 0);
    _ = try c.emit(.load_local, 1);
    _ = try c.emit(.call, 1); // origin = 2
    _ = try c.emit(.ret, 0);
    return c;
}

test "inlining: interprocedural CalleeSummary distinguishes pure non-escaping, factory, and escaping callees (#468 / #1249)" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();

    const sum_pt = try buildSumPointCallee(arena.allocator());
    const s_sum = try analyzeCallee(alloc, 100, &sum_pt);
    try std.testing.expect(s_sum.is_pure);
    try std.testing.expect(!s_sum.writes_heap);
    try std.testing.expect(!s_sum.allocates);
    try std.testing.expect(!s_sum.throws);
    try std.testing.expect(!s_sum.calls_unknown);
    try std.testing.expectEqual(@as(u64, 0), s_sum.param_escapes & 1);
    try std.testing.expect(!s_sum.returns_fresh_alloc);

    const factory = try buildFactoryCallee(arena.allocator());
    const s_fac = try analyzeCallee(alloc, 101, &factory);
    try std.testing.expect(s_fac.allocates);
    try std.testing.expect(!s_fac.writes_heap);
    try std.testing.expect(s_fac.returns_fresh_alloc);

    const esc_fn = try buildEscapingCallee(arena.allocator());
    const s_esc = try analyzeCallee(alloc, 102, &esc_fn);
    try std.testing.expect(s_esc.writes_heap);
    try std.testing.expect(!s_esc.is_pure);
    try std.testing.expect((s_esc.param_escapes & 1) != 0);
}

test "inlining: monomorphic inlining unlocks interprocedural escape refinement and exports SignalSafeRegistry InlineFrames (#468 / #501 / #1249)" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();

    const sum_pt = try buildSumPointCallee(arena.allocator());
    const caller = try buildCallerAllocAndCall(arena.allocator());

    var caller_plan = try optimizer.build(&caller, alloc);
    defer caller_plan.deinit();

    // 1. Monomorphic inlining of pure `sumPoint` refines caller's `{x, y}` alloc from global_escape -> non-escaping!
    const mono_targets = [_]CalleeTarget{.{
        .callee_id = 0x200,
        .chunk = &sum_pt,
        .function_name = "sumPoint",
        .source_url = "point.js",
        .script_id = 7,
        .realm_id = 1,
        .expected_callee_version = 3,
        .call_count = 500,
        .source_byte_offset = 40,
        .source_line = 4,
        .source_column = 2,
    }};
    const profiles = [_]CallSiteProfile{.{
        .caller_id = 0x100,
        .origin = 9,
        .targets = &mono_targets,
    }};

    var iplan = try planInlining(alloc, 0x100, 1, &caller_plan, &caller, &profiles, .{});
    defer iplan.deinit();
    try iplan.verify(&caller_plan);

    try std.testing.expectEqual(@as(u32, 1), iplan.stats.sites_inlined_monomorphic);
    try std.testing.expectEqual(@as(u32, 1), iplan.stats.allocs_refined_non_escaping);
    try std.testing.expectEqual(@as(usize, 1), iplan.refined_allocs.len);
    try std.testing.expectEqual(@as(usize, 1), iplan.inline_frames.len);

    // 2. Verify exported `InlineFrame` table directly in `SignalSafeRegistry.lookupStack`!
    var code: [32]u8 = @splat(0);
    const pc_start = @intFromPtr(&code);
    const pc_locs = [_]observability.PcLocation{
        .{ .native_offset = 0 },
        .{ .native_offset = 12, .bytecode_offset = 9, .inline_frame_index = 0 },
    };
    var reg = observability.SignalSafeRegistry{};
    var node = observability.SignalSafeRegistryNode{
        .artifact_id = 1,
        .artifact = .{
            .kind = .optimizer,
            .pc_start = pc_start,
            .code = &code,
            .symbol_name = "zig_js_opt_caller",
            .function_name = "caller",
            .function_identity = 0x100,
            .script_id = 7,
            .source_url = "point.js",
            .source_byte_offset = 0,
            .source_line = 1,
            .source_column = 1,
            .pc_locations = &pc_locs,
            .inline_frames = iplan.inline_frames,
        },
    };
    reg.register(&node);
    defer reg.unregister(&node);

    var sym_b: [64]u8 = undefined;
    var fn_b: [64]u8 = undefined;
    var url_b: [64]u8 = undefined;
    var f_b: [4]observability.SignalSafeInlineFrame = undefined;
    var pool_b: [128]u8 = undefined;
    const stack = (try reg.lookupStack(pc_start + 12, .{
        .base = .{ .symbol_name = &sym_b, .function_name = &fn_b, .source_url = &url_b },
        .frames = &f_b,
        .string_pool = &pool_b,
    })) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("caller", stack.snapshot.function_name);
    try std.testing.expectEqual(@as(usize, 1), stack.inline_frames.len);
    try std.testing.expectEqualStrings("sumPoint", stack.inline_frames[0].function_name);

    // 3. Contrast: inlining `mutateAndReturn` (which mutates/returns param 0) MUST NOT refine the allocation!
    const esc_fn = try buildEscapingCallee(arena.allocator());
    const esc_targets = [_]CalleeTarget{.{
        .callee_id = 0x201,
        .chunk = &esc_fn,
        .function_name = "mutateAndReturn",
        .realm_id = 1,
        .call_count = 500,
    }};
    const esc_profiles = [_]CallSiteProfile{.{ .caller_id = 0x100, .origin = 9, .targets = &esc_targets }};
    var iplan_esc = try planInlining(alloc, 0x100, 1, &caller_plan, &caller, &esc_profiles, .{});
    defer iplan_esc.deinit();
    try iplan_esc.verify(&caller_plan);
    try std.testing.expectEqual(@as(u32, 1), iplan_esc.stats.sites_inlined_monomorphic);
    try std.testing.expectEqual(@as(u32, 0), iplan_esc.stats.allocs_refined_non_escaping);
}

test "inlining: multi-level expansion, cycle breaking, polymorphic cap, cross-realm/eval/megamorphic fail-closed (#468 / #1249)" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();

    const leaf = try buildSumPointCallee(arena.allocator());
    const mid = try buildTwoLevelWrapper(arena.allocator());
    const caller = try buildCallerAllocAndCall(arena.allocator());

    var caller_plan = try optimizer.build(&caller, alloc);
    defer caller_plan.deinit();

    // 1. Multi-level (caller -> mid -> leaf) builds a 2-frame acyclic chain [mid(parent=null), leaf(parent=0)].
    const t_mid = [_]CalleeTarget{.{ .callee_id = 0x200, .chunk = &mid, .function_name = "mid", .realm_id = 1, .call_count = 100 }};
    const t_leaf = [_]CalleeTarget{.{ .callee_id = 0x300, .chunk = &leaf, .function_name = "leaf", .realm_id = 1, .call_count = 100 }};
    const chain_profiles = [_]CallSiteProfile{
        .{ .caller_id = 0x100, .origin = 9, .targets = &t_mid },
        .{ .caller_id = 0x200, .origin = 2, .targets = &t_leaf },
    };
    var chain_plan = try planInlining(alloc, 0x100, 1, &caller_plan, &caller, &chain_profiles, .{});
    defer chain_plan.deinit();
    try chain_plan.verify(&caller_plan);
    try std.testing.expectEqual(@as(u8, 2), chain_plan.stats.max_depth_reached);
    try std.testing.expectEqual(@as(usize, 2), chain_plan.inline_frames.len);
    try std.testing.expectEqual(@as(?u32, null), chain_plan.inline_frames[0].parent);
    try std.testing.expectEqual(@as(?u32, 0), chain_plan.inline_frames[1].parent);

    // 2. Mutual recursion cycle (caller 0x100 -> mid 0x200 -> caller 0x100) breaks cleanly with `.recursive_cycle`.
    const t_back = [_]CalleeTarget{.{ .callee_id = 0x100, .chunk = &caller, .function_name = "caller", .realm_id = 1, .call_count = 100 }};
    const cycle_profiles = [_]CallSiteProfile{
        .{ .caller_id = 0x100, .origin = 9, .targets = &t_mid },
        .{ .caller_id = 0x200, .origin = 2, .targets = &t_back },
    };
    var cycle_plan = try planInlining(alloc, 0x100, 1, &caller_plan, &caller, &cycle_profiles, .{});
    defer cycle_plan.deinit();
    try cycle_plan.verify(&caller_plan);
    try std.testing.expectEqual(@as(u32, 1), cycle_plan.stats.cycles_broken);
    try std.testing.expectEqual(@as(usize, 2), cycle_plan.decisions.len);
    try std.testing.expectEqual(@as(?RejectReason, .recursive_cycle), cycle_plan.decisions[1].rejected);

    // 3. Bounded polymorphic (2 hot targets) succeeds with fallback; megamorphic (5 targets) fails closed!
    const poly_targets = [_]CalleeTarget{
        .{ .callee_id = 0x301, .chunk = &leaf, .function_name = "p1", .realm_id = 1, .expected_shape_id = 11, .call_count = 60 },
        .{ .callee_id = 0x302, .chunk = &leaf, .function_name = "p2", .realm_id = 1, .expected_shape_id = 22, .call_count = 40 },
    };
    const poly_profiles = [_]CallSiteProfile{.{ .caller_id = 0x100, .origin = 9, .targets = &poly_targets }};
    var poly_plan = try planInlining(alloc, 0x100, 1, &caller_plan, &caller, &poly_profiles, .{});
    defer poly_plan.deinit();
    try poly_plan.verify(&caller_plan);
    try std.testing.expectEqual(@as(u32, 1), poly_plan.stats.sites_inlined_polymorphic);
    try std.testing.expectEqual(@as(usize, 2), poly_plan.decisions[0].targets.len);
    try std.testing.expect(poly_plan.decisions[0].has_polymorphic_fallback);

    const mega_targets = [_]CalleeTarget{
        .{ .callee_id = 1, .chunk = &leaf, .function_name = "m1", .realm_id = 1, .call_count = 20 },
        .{ .callee_id = 2, .chunk = &leaf, .function_name = "m2", .realm_id = 1, .call_count = 20 },
        .{ .callee_id = 3, .chunk = &leaf, .function_name = "m3", .realm_id = 1, .call_count = 20 },
        .{ .callee_id = 4, .chunk = &leaf, .function_name = "m4", .realm_id = 1, .call_count = 20 },
        .{ .callee_id = 5, .chunk = &leaf, .function_name = "m5", .realm_id = 1, .call_count = 20 },
    };
    const mega_profiles = [_]CallSiteProfile{.{ .caller_id = 0x100, .origin = 9, .targets = &mega_targets }};
    var mega_plan = try planInlining(alloc, 0x100, 1, &caller_plan, &caller, &mega_profiles, .{});
    defer mega_plan.deinit();
    try mega_plan.verify(&caller_plan);
    try std.testing.expectEqual(@as(?RejectReason, .megamorphic), mega_plan.decisions[0].rejected);

    // 4. Cross-realm, eval/with, and generator/async fail closed with exact reasons.
    const cross_targets = [_]CalleeTarget{.{ .callee_id = 0x400, .chunk = &leaf, .function_name = "otherRealm", .realm_id = 99 }};
    const cross_prof = [_]CallSiteProfile{.{ .caller_id = 0x100, .origin = 9, .targets = &cross_targets }};
    var cross_plan = try planInlining(alloc, 0x100, 1, &caller_plan, &caller, &cross_prof, .{});
    defer cross_plan.deinit();
    try std.testing.expectEqual(@as(?RejectReason, .cross_realm), cross_plan.decisions[0].rejected);

    const eval_targets = [_]CalleeTarget{.{ .callee_id = 0x401, .chunk = &leaf, .function_name = "hasEval", .realm_id = 1, .has_eval_or_with = true }};
    const eval_prof = [_]CallSiteProfile{.{ .caller_id = 0x100, .origin = 9, .targets = &eval_targets }};
    var eval_plan = try planInlining(alloc, 0x100, 1, &caller_plan, &caller, &eval_prof, .{});
    defer eval_plan.deinit();
    try std.testing.expectEqual(@as(?RejectReason, .eval_or_with), eval_plan.decisions[0].rejected);

    const gen_targets = [_]CalleeTarget{.{ .callee_id = 0x402, .chunk = &leaf, .function_name = "isGen", .realm_id = 1, .is_generator_or_async = true }};
    const gen_prof = [_]CallSiteProfile{.{ .caller_id = 0x100, .origin = 9, .targets = &gen_targets }};
    var gen_plan = try planInlining(alloc, 0x100, 1, &caller_plan, &caller, &gen_prof, .{});
    defer gen_plan.deinit();
    try std.testing.expectEqual(@as(?RejectReason, .generator_or_async), gen_plan.decisions[0].rejected);
}
