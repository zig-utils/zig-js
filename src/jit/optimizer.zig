//! Architecture-neutral optimizer foundation.
//!
//! Bytecode becomes a deterministic control-flow/SSA plan with explicit
//! recovery state. Guarded executable lowering lives in optimizer_compiler;
//! planning alone is never attributed as native execution.

const std = @import("std");
const builtin = @import("builtin");
const verification = @import("optimizer_verify.zig");
const bc = @import("../bytecode.zig");
const RuntimeValue = @import("../value.zig").Value;

pub const BuildError = std.mem.Allocator.Error || error{
    EmptyChunk,
    InvalidControlFlow,
    UnsupportedChunk,
};

pub const Instruction = struct {
    id: u32,
    origin: u32,
    op: bc.Op,
    a: u32,
    b: u32,
};

pub const ValueId = u32;

/// SSA values use block arguments instead of mutable phi nodes. Every incoming
/// edge supplies the live local/stack values for its target block, which keeps
/// loops deterministic without a sealing or renaming pass.
pub const ValueKind = enum {
    argument,
    frame_slot,
    load_frame,
    store_frame,
    init_frame,
    make_closure,
    block_argument,
    constant,
    undefined,
    null,
    true,
    false,
    add,
    sub,
    mul,
    div,
    mod,
    pow,
    bit_and,
    bit_or,
    bit_xor,
    shl,
    shr,
    ushr,
    lt,
    le,
    gt,
    ge,
    eq,
    neq,
    eq_strict,
    neq_strict,
    to_numeric,
    neg,
    pos,
    not,
    typeof_op,
    inc,
    dec,
    bit_not,
    to_string,
    to_property_key,
    call,
    call_eval,
    call_method,
    call_spread,
    call_eval_spread,
    call_with_this_spread,
    call_with_this,
    construct,
    construct_spread,
    new_object,
    new_array,
    init_prop,
    init_proto,
    init_prop_computed,
    init_spread,
    init_getter,
    init_setter,
    array_append,
    array_spread,
    array_append_hole,
    iter_of,
    assert_iter_result,
    iter_close,
    iter_close_completion,
    get_prop,
    get_index,
    set_prop,
    set_index,
    in_op,
    instance_of,
    private_in,
    /// A global-scope identifier read. The compiler emits `load_var` only for a
    /// name it resolved to the global scope, so this is the environment load
    /// that roots every reference to a builtin constructor. It resolves through
    /// the same `lookupIdent`/`globalProp`/ReferenceError sequence as bytecode,
    /// which is why it carries an effect frame state and an exceptional target
    /// rather than being treated as a pure leaf.
    load_var,
    load_this,
    load_new_target,
    load_capture,
    store_capture,
    load_var_or_undef,
    store_var,
    def_var,
    def_lex,
    init_declarations,
    copy_annex_b,
    resolve_binding_ref,
    load_binding_ref,
    clear_binding_ref,
    store_binding_ref,
    enum_keys,
    enum_next,
    enum_end_completion,
    enum_result,
    class_result,
    iter_result,
    enter_block,
    exit_block,
    prepare_class_heritage,
    prepare_class_private_environment,
    eval_class,
    iter_of_record,
    iter_step,
    iter_materialize,
    load_managed_constant,
    binding_base,
    branch_predicate,
    /// A value produced by exact bytecode but deliberately not embedded in the
    /// graph — regex literals and managed constants.
    ///
    /// Those operations used to bump the operand-stack depth without writing
    /// the slot, so the next consumer read an undefined `ValueId` and wired it
    /// in as an input. It only escaped notice because the fresh page-backed
    /// stack reads as zero, aliasing node 0. Pushing an explicit opaque node
    /// keeps the graph well defined; it carries no data flow, so consumers must
    /// treat it as unknown rather than speculate on it.
    interpreter_value,
};

pub const ValueNode = struct {
    id: ValueId,
    block: u32,
    origin: u32,
    kind: ValueKind,
    lhs: ValueId = none,
    rhs: ValueId = none,
    third: ValueId = none,
    immediate: u64 = 0,
    may_have_effect: bool = false,

    pub const none = std.math.maxInt(ValueId);
};

pub const EdgeKind = enum { normal, catch_, finally_ };

pub const Edge = struct {
    from: u32,
    to: u32,
    first_argument: u32,
    argument_count: u32,
    kind: EdgeKind = .normal,
};

pub const ReturnValue = struct {
    block: u32,
    origin: u32,
    value: ValueId,
};

pub const BranchValue = struct {
    block: u32,
    origin: u32,
    condition: ValueId,
    false_block: u32,
    true_block: u32,
};

pub const FrameStateKind = enum { block_entry, branch, return_, throw_, finally_dispatch, abrupt_return, abrupt_jump, call, effect, continuation };

fn terminalFrameStateKind(op: bc.Op) ?FrameStateKind {
    return switch (op) {
        .throw_op => .throw_,
        .end_finally => .finally_dispatch,
        .abrupt_return => .abrupt_return,
        .abrupt_break, .abrupt_continue => .abrupt_jump,
        .tail_call,
        .tail_call_eval,
        .tail_call_eval_with_this,
        .tail_call_method,
        .tail_call_with_this,
        .tail_call_spread,
        .tail_call_with_this_spread,
        => .call,
        .load_bigint,
        .bind_pattern,
        .call_eval_with_this,
        .call_eval_with_this_spread,
        .name_anon,
        .super_get,
        .super_get_index,
        .dispose_scope,
        .enter_with,
        .exit_with,
        .make_regex,
        .register_disposable,
        .import_call,
        .object_rest,
        .async_iter_of,
        .async_iter_close,
        .async_iter_close_completion,
        .scratch_load,
        .scratch_store,
        .template_object,
        => .effect,
        else => null,
    };
}

pub const HandlerState = struct {
    catch_ip: u32,
    finally_ip: u32,
    stack_depth: u32,
    environment_depth: u32 = 0,
    class_strict_depth: u32 = 0,
};

/// Interpreter-owned operation target if the operation raises after its
/// mandatory pre-effect side exit. The exception value does not exist yet, so
/// this records control/unwind state rather than an SSA value edge.
pub const ExceptionalTarget = struct {
    block: u32,
    origin: u32,
    target: u32,
    kind: EdgeKind,
    unwind_stack_depth: u32,
    target_stack_depth: u32,
    first_handler: u32,
    handler_count: u32,
};

/// Immutable interpreter reconstruction state at an optimizer entry or exit.
/// Values are SSA ids in locals-then-operand-stack order. Keeping the boundary
/// explicit prevents a future side exit from guessing at dead values or
/// restarting bytecode after observable work has already happened.
pub const FrameState = struct {
    kind: FrameStateKind,
    block: u32,
    origin: u32,
    first_value: u32,
    local_count: u32,
    stack_count: u32,
    first_handler: u32,
    handler_count: u32,
};

/// Exact state supplied by one predecessor edge. Unlike a block-entry state,
/// these values remain unambiguous at loop headers and other SSA merges.
pub const EdgeState = struct {
    from: u32,
    to: u32,
    origin: u32,
    first_value: u32,
    local_count: u32,
    stack_count: u32,
    first_handler: u32,
    handler_count: u32,
};

pub const OptimizationStats = struct {
    constants_folded: u32 = 0,
    identities_simplified: u32 = 0,
    range_comparisons_folded: u32 = 0,
    gvn_eliminated: u32 = 0,
    phi_aliases_resolved: u32 = 0,
    dead_nodes_eliminated: u32 = 0,
};

pub const ValueGraph = struct {
    allocator: std.mem.Allocator,
    nodes: []ValueNode,
    edges: []Edge,
    edge_arguments: []ValueId,
    returns: []ReturnValue,
    branches: []BranchValue,
    frame_states: []FrameState,
    frame_state_values: []ValueId,
    handler_states: []HandlerState,
    edge_states: []EdgeState,
    exceptional_targets: []ExceptionalTarget,
    canonical_locals: bool = false,
    optimization_stats: OptimizationStats = .{},

    pub fn deinit(self: *ValueGraph) void {
        self.allocator.free(self.nodes);
        self.allocator.free(self.edges);
        self.allocator.free(self.edge_arguments);
        self.allocator.free(self.returns);
        self.allocator.free(self.branches);
        self.allocator.free(self.frame_states);
        self.allocator.free(self.frame_state_values);
        self.allocator.free(self.handler_states);
        self.allocator.free(self.edge_states);
        self.allocator.free(self.exceptional_targets);
        self.* = undefined;
    }

    /// Return the compacted `edge_arguments` ordinal for `phi_id` (a
    /// `.block_argument` node in `self.nodes`). After `compactValueGraph` drops
    /// dead block arguments, `node.immediate` retains the original slot index
    /// while `edge_arguments` packs surviving arguments densely in node order.
    pub fn blockArgumentOrdinal(self: *const ValueGraph, phi_id: ValueId) ?usize {
        if (phi_id >= self.nodes.len) return null;
        const target = self.nodes[phi_id];
        if (target.kind != .block_argument) return null;
        var ordinal: usize = 0;
        for (self.nodes[0..phi_id]) |node| {
            if (node.kind == .block_argument and node.block == target.block) ordinal += 1;
        }
        return ordinal;
    }
};

pub const Block = struct {
    id: u32,
    start: u32,
    end: u32,
    first_instruction: u32,
    instruction_count: u32,
    successors: [2]u32 = .{ none, none },
    successor_count: u8 = 0,

    pub const none = std.math.maxInt(u32);
};

pub const Plan = struct {
    allocator: std.mem.Allocator,
    blocks: []Block,
    instructions: []Instruction,
    graph: ValueGraph,
    entry_region_exit: ?u32 = null,

    pub fn verify(self: *const Plan, mode: verification.Mode) verification.Error!void {
        return verification.verify(self, mode);
    }

    pub fn verifyForTesting(self: *const Plan, mode: verification.Mode) std.mem.Allocator.Error!void {
        if (builtin.is_test) self.verify(mode) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => std.debug.panic("optimizer IR verification failed: {s}", .{@errorName(err)}),
        };
    }

    pub fn deinit(self: *Plan) void {
        self.allocator.free(self.blocks);
        self.allocator.free(self.instructions);
        self.graph.deinit();
        self.* = undefined;
    }

    /// Stable text used by focused tests and future differential tooling.
    pub fn dump(self: *const Plan, allocator: std.mem.Allocator) std.mem.Allocator.Error![]u8 {
        var out: std.ArrayListUnmanaged(u8) = .empty;
        errdefer out.deinit(allocator);
        for (self.blocks) |block| {
            try out.print(allocator, "block {d} [{d},{d})", .{ block.id, block.start, block.end });
            if (block.successor_count == 0) {
                try out.appendSlice(allocator, " -> -\n");
            } else {
                try out.appendSlice(allocator, " -> ");
                for (0..block.successor_count) |index| {
                    if (index != 0) try out.append(allocator, ',');
                    try out.print(allocator, "{d}", .{block.successors[index]});
                }
                try out.append(allocator, '\n');
            }
            const first: usize = block.first_instruction;
            const end = first + block.instruction_count;
            for (self.instructions[first..end]) |inst| {
                try out.print(allocator, "  %{d} @{d} {s} {d} {d}\n", .{
                    inst.id,
                    inst.origin,
                    @tagName(inst.op),
                    inst.a,
                    inst.b,
                });
            }
        }
        for (self.graph.nodes) |node| {
            try out.print(allocator, "value %{d} b{d} @{d} {s}", .{ node.id, node.block, node.origin, @tagName(node.kind) });
            if (node.lhs != ValueNode.none) try out.print(allocator, " %{d}", .{node.lhs});
            if (node.rhs != ValueNode.none) try out.print(allocator, " %{d}", .{node.rhs});
            if (node.third != ValueNode.none) try out.print(allocator, " %{d}", .{node.third});
            switch (node.kind) {
                .argument, .block_argument, .constant => try out.print(allocator, " 0x{x}", .{node.immediate}),
                else => {},
            }
            if (node.may_have_effect) try out.appendSlice(allocator, " effect");
            try out.append(allocator, '\n');
        }
        for (self.graph.edges) |edge| {
            if (edge.from == Block.none) {
                try out.print(allocator, "edge entry -> b{d} (", .{edge.to});
            } else {
                try out.print(allocator, "edge {s} b{d} -> b{d} (", .{ @tagName(edge.kind), edge.from, edge.to });
            }
            const first: usize = edge.first_argument;
            for (self.graph.edge_arguments[first .. first + edge.argument_count], 0..) |argument, index| {
                if (index != 0) try out.append(allocator, ',');
                try out.print(allocator, "%{d}", .{argument});
            }
            try out.appendSlice(allocator, ")\n");
        }
        for (self.graph.returns) |ret| try out.print(allocator, "return b{d} @{d} %{d}\n", .{ ret.block, ret.origin, ret.value });
        for (self.graph.branches) |branch| try out.print(allocator, "branch b{d} @{d} %{d} -> b{d},b{d}\n", .{
            branch.block,
            branch.origin,
            branch.condition,
            branch.false_block,
            branch.true_block,
        });
        for (self.graph.frame_states) |state| {
            try out.print(allocator, "state {s} b{d} @{d} locals={d} stack={d} handlers={d} (", .{
                @tagName(state.kind),
                state.block,
                state.origin,
                state.local_count,
                state.stack_count,
                state.handler_count,
            });
            const first: usize = state.first_value;
            const count: usize = state.local_count + state.stack_count;
            for (self.graph.frame_state_values[first .. first + count], 0..) |value, index| {
                if (index != 0) try out.append(allocator, ',');
                try out.print(allocator, "%{d}", .{value});
            }
            try out.appendSlice(allocator, ")\n");
        }
        for (self.graph.edge_states) |state| {
            if (state.from == Block.none) {
                try out.print(allocator, "state edge entry -> b{d} @{d} handlers={d} (", .{ state.to, state.origin, state.handler_count });
            } else {
                try out.print(allocator, "state edge b{d} -> b{d} @{d} handlers={d} (", .{ state.from, state.to, state.origin, state.handler_count });
            }
            const first: usize = state.first_value;
            const count: usize = state.local_count + state.stack_count;
            for (self.graph.edge_arguments[first .. first + count], 0..) |value, index| {
                if (index != 0) try out.append(allocator, ',');
                try out.print(allocator, "%{d}", .{value});
            }
            try out.appendSlice(allocator, ")\n");
        }
        for (self.graph.exceptional_targets) |target| try out.print(
            allocator,
            "exception {s} b{d} @{d} -> b{d} unwind={d} stack={d} handlers={d}\n",
            .{
                @tagName(target.kind),
                target.block,
                target.origin,
                target.target,
                target.unwind_stack_depth,
                target.target_stack_depth,
                target.handler_count,
            },
        );
        return out.toOwnedSlice(allocator);
    }
};

fn canonicalLocals(chunk: *const bc.Chunk) bool {
    if (chunk.arguments_slot != null) return true;
    for (chunk.code.items) |inst| switch (inst.op) {
        .make_closure, .load_local_mapped, .store_local_mapped, .load_local_lexical, .store_local_lexical, .init_local_lexical => return true,
        else => {},
    };
    return false;
}

pub fn build(chunk: *const bc.Chunk, allocator: std.mem.Allocator) BuildError!Plan {
    return buildWithEntryExit(chunk, allocator, null);
}

/// A bounded entry region ends before its first control transfer. Bytecode
/// and handler coordinates remain untouched; the exit publishes the complete
/// block-entry state before that instruction executes.
pub fn buildEntryRegion(chunk: *const bc.Chunk, allocator: std.mem.Allocator) BuildError!Plan {
    for (chunk.code.items, 0..) |inst, origin| switch (inst.op) {
        .jump, .jump_if_false, .jump_if_true_peek, .jump_if_false_peek, .jump_if_nullish_peek, .jump_if_not_nullish_peek => {
            if (origin == 0) return error.UnsupportedChunk;
            return buildWithEntryExit(chunk, allocator, @intCast(origin));
        },
        .ret, .ret_undef => return error.UnsupportedChunk,
        else => if (terminalFrameStateKind(inst.op) != null) return error.UnsupportedChunk,
    };
    return error.UnsupportedChunk;
}

fn buildWithEntryExit(chunk: *const bc.Chunk, allocator: std.mem.Allocator, entry_exit: ?u32) BuildError!Plan {
    const code = chunk.code.items;
    if (code.len == 0) return error.EmptyChunk;
    if (code.len > std.math.maxInt(u32)) return error.UnsupportedChunk;
    // Environment-unwinding jumps mutate interpreter-owned lexical state. They
    // remain exact bytecode exits until native frame states carry that depth.
    for (code) |instruction| {
        if (instruction.op == .jump_env or instruction.op == .push_handler_catch or instruction.op == .push_handler_outer)
            return error.UnsupportedChunk;
        // The deferred call tail is activation-owned state outside the native
        // frame. Keep the whole mixed-rest prologue on exact bytecode until a
        // native entry descriptor can carry and relocate that slice.
        if (instruction.op == .collect_rest_parameter) return error.UnsupportedChunk;
    }

    const starts = try allocator.alloc(bool, code.len);
    defer allocator.free(starts);
    @memset(starts, false);
    starts[0] = true;
    if (entry_exit) |origin| starts[origin] = true;
    for (code, 0..) |inst, ip| switch (inst.op) {
        .jump, .jump_if_false, .jump_if_true_peek, .jump_if_false_peek, .jump_if_nullish_peek, .jump_if_not_nullish_peek => {
            if (inst.a >= code.len) return error.InvalidControlFlow;
            starts[inst.a] = true;
            if (ip + 1 < code.len) starts[ip + 1] = true;
        },
        .abrupt_break, .abrupt_continue => {
            if (inst.a >= code.len) return error.InvalidControlFlow;
            starts[inst.a] = true;
            if (ip + 1 < code.len) starts[ip + 1] = true;
        },
        .ret, .ret_undef => if (ip + 1 < code.len) {
            starts[ip + 1] = true;
        },
        .push_handler => {
            if (inst.a != std.math.maxInt(u32)) {
                if (inst.a >= code.len) return error.InvalidControlFlow;
                starts[inst.a] = true;
            }
            if (inst.b != std.math.maxInt(u32)) {
                if (inst.b >= code.len) return error.InvalidControlFlow;
                starts[inst.b] = true;
            }
        },
        else => if (terminalFrameStateKind(inst.op) != null and ip + 1 < code.len) {
            starts[ip + 1] = true;
        },
    };

    var blocks_list: std.ArrayListUnmanaged(Block) = .empty;
    errdefer blocks_list.deinit(allocator);
    var start: usize = 0;
    while (start < code.len) {
        if (!starts[start]) return error.InvalidControlFlow;
        var end = start + 1;
        while (end < code.len and !starts[end]) : (end += 1) {}
        try blocks_list.append(allocator, .{
            .id = @intCast(blocks_list.items.len),
            .start = @intCast(start),
            .end = @intCast(end),
            .first_instruction = @intCast(start),
            .instruction_count = @intCast(end - start),
        });
        start = end;
    }

    const block_at = try allocator.alloc(u32, code.len);
    defer allocator.free(block_at);
    for (blocks_list.items) |block| {
        for (block.start..block.end) |ip| block_at[ip] = block.id;
    }

    for (blocks_list.items, 0..) |*block, index| {
        if (entry_exit == block.start) continue;
        const last = code[block.end - 1];
        switch (last.op) {
            .jump => addSuccessor(block, block_at[last.a]),
            .jump_if_false, .jump_if_true_peek, .jump_if_false_peek, .jump_if_nullish_peek, .jump_if_not_nullish_peek => {
                addSuccessor(block, block_at[last.a]);
                if (index + 1 < blocks_list.items.len) addSuccessor(block, @intCast(index + 1));
            },
            .ret, .ret_undef => {},
            else => if (terminalFrameStateKind(last.op) == null and index + 1 < blocks_list.items.len)
                addSuccessor(block, @intCast(index + 1)),
        }
    }

    const instructions = try allocator.alloc(Instruction, code.len);
    errdefer allocator.free(instructions);
    for (code, 0..) |inst, id| instructions[id] = .{
        .id = @intCast(id),
        .origin = @intCast(id),
        .op = inst.op,
        .a = inst.a,
        .b = inst.b,
    };

    const blocks = try blocks_list.toOwnedSlice(allocator);
    errdefer allocator.free(blocks);
    var graph = try buildValueGraph(chunk, blocks, allocator, entry_exit);
    graph.canonical_locals = canonicalLocals(chunk);
    errdefer graph.deinit();
    const result: Plan = .{
        .allocator = allocator,
        .blocks = blocks,
        .instructions = instructions,
        .graph = graph,
        .entry_region_exit = entry_exit,
    };
    if (builtin.is_test) try result.verifyForTesting(.function);
    return result;
}

pub const DepthEffect = struct {
    required: u32,
    removed: u32,
    added: u32,
};

fn depthEffect(inst: bc.Inst) DepthEffect {
    return switch (inst.op) {
        .load_const,
        .load_bigint,
        .load_undefined,
        .load_null,
        .load_true,
        .load_false,
        .load_var,
        .load_var_or_undef,
        .load_local,
        .load_local_lexical,
        .load_local_mapped,
        .load_upval,
        .load_upval_mapped,
        .load_upval_lexical,
        .load_this,
        .load_new_target,
        .new_object,
        .new_array,
        .super_get,
        .make_regex,
        .make_closure,
        .template_object,
        => .{ .required = 0, .removed = 0, .added = 1 },
        .jump_if_true_peek, .jump_if_false_peek, .jump_if_nullish_peek, .jump_if_not_nullish_peek => .{ .required = 1, .removed = 0, .added = 0 },
        .pop, .jump_if_false, .ret, .throw_op, .abrupt_return => .{ .required = 1, .removed = 1, .added = 0 },
        .end_finally => .{ .required = 2, .removed = 2, .added = 0 },
        .store_var, .store_local, .store_local_mapped, .store_local_lexical, .store_upval, .store_upval_mapped, .store_upval_lexical, .name_anon, .assert_iter_result, .array_append_hole => .{ .required = 1, .removed = 0, .added = 0 },
        .collect_rest_parameter, .init_declarations, .copy_annex_b => .{ .required = 0, .removed = 0, .added = 0 },
        .store_binding_ref => .{ .required = 1, .removed = 1, .added = 0 },
        .dup => .{ .required = 1, .removed = 0, .added = 1 },
        .swap => .{ .required = 2, .removed = 0, .added = 0 },
        .def_var, .def_lex, .bind_pattern, .enter_with, .register_disposable, .iter_close => .{ .required = 1, .removed = 1, .added = 0 },
        .add, .sub, .mul, .div, .mod, .lt, .le, .gt, .ge, .eq, .neq, .eq_strict, .neq_strict => .{ .required = 2, .removed = 2, .added = 1 },
        .jump, .ret_undef, .push_handler, .pop_handler, .abrupt_break, .abrupt_continue, .enter_block, .exit_block, .prepare_class_private_environment, .exit_with, .init_local_lexical, .resolve_binding_ref, .clear_binding_ref => .{ .required = 0, .removed = 0, .added = 0 },
        // Not in `supports`: a chunk that reaches this Annex-B throw stays off
        // the optimizer. Listed here only so the depth walk never trips.
        .throw_not_a_reference, .throw_type_error => .{ .required = 0, .removed = 0, .added = 0 },
        // Reads the [value, kind] completion in place; likewise not in `supports`.
        .dispose_scope_completion, .dispose_seed_completion => .{ .required = 2, .removed = 0, .added = 0 },
        .dispose_record_error => .{ .required = 1, .removed = 1, .added = 0 },
        .load_binding_ref => .{
            .required = 0,
            .removed = 0,
            .added = if ((inst.b & bc.binding_ref_load_with_base) != 0) 2 else 1,
        },
        .push_handler_catch => .{ .required = 1, .removed = 0, .added = 0 },
        .push_completion => .{ .required = 0, .removed = 0, .added = 2 },
        .call, .call_eval, .new_call, .tail_call, .tail_call_eval => .{ .required = inst.a +| 1, .removed = inst.a +| 1, .added = 1 },
        .call_method, .tail_call_method => .{ .required = inst.b +| 1, .removed = inst.b +| 1, .added = 1 },
        .call_with_this, .call_eval_with_this, .tail_call_with_this, .tail_call_eval_with_this => .{ .required = inst.a +| 2, .removed = inst.a +| 2, .added = 1 },
        .call_spread, .call_eval_spread, .tail_call_spread, .new_spread => .{ .required = 2, .removed = 2, .added = 1 },
        .call_with_this_spread, .call_eval_with_this_spread, .tail_call_with_this_spread => .{ .required = 3, .removed = 3, .added = 1 },
        .get_prop, .super_get_index, .iter_of, .async_iter_of => .{ .required = 1, .removed = 1, .added = 1 },
        .enum_keys => .{ .required = 1, .removed = 1, .added = 3 },
        .enum_next => .{ .required = 3, .removed = 0, .added = 3 },
        .enum_end_completion => .{ .required = 5, .removed = 3, .added = 0 },
        .prepare_class_heritage => .{ .required = 1, .removed = 1, .added = 2 },
        .iter_of_record => .{ .required = 1, .removed = 1, .added = 2 },
        .iter_step => .{ .required = 2, .removed = 2, .added = 3 },
        .iter_materialize => .{ .required = 2, .removed = 2, .added = 1 },
        .scratch_store => .{ .required = 1, .removed = 1, .added = 0 },
        .scratch_load => .{ .required = 0, .removed = 0, .added = 1 },
        .get_index, .set_prop, .instance_of, .import_call => .{ .required = 2, .removed = 2, .added = 1 },
        .set_index => .{ .required = 3, .removed = 3, .added = 1 },
        .private_in => .{ .required = 1, .removed = 1, .added = 1 },
        .neg, .pos, .not, .typeof_op, .bit_not, .void_op, .to_string, .to_numeric, .inc, .dec, .to_property_key => .{ .required = 1, .removed = 1, .added = 1 },
        .pow, .in_op, .bit_and, .bit_or, .bit_xor, .shl, .shr, .ushr => .{ .required = 2, .removed = 2, .added = 1 },
        .init_prop, .init_proto, .init_spread, .array_append, .array_spread => .{ .required = 2, .removed = 1, .added = 0 },
        .init_prop_computed, .init_getter, .init_setter => .{ .required = 3, .removed = 2, .added = 0 },
        .object_rest => .{ .required = inst.a +| 1, .removed = inst.a +| 1, .added = 1 },
        .iter_close_completion => .{ .required = 3, .removed = 1, .added = 0 },
        .async_iter_close => .{ .required = 1, .removed = 1, .added = 2 },
        .async_iter_close_completion => .{ .required = 3, .removed = 1, .added = 2 },
        .eval_class => .{ .required = inst.b, .removed = inst.b, .added = 1 },
        // An async step pushes [awaitable, needs_await].
        .dispose_scope => if (inst.a == 1)
            .{ .required = 0, .removed = 0, .added = 2 }
        else
            .{ .required = 0, .removed = 0, .added = 0 },
        else => unreachable,
    };
}

pub fn nativeOperationDepthEffect(inst: bc.Inst) ?DepthEffect {
    if (nativeOperationInputCount(inst) == null) return null;
    return depthEffect(inst);
}

pub fn nativeOperationStackDepth(inst: bc.Inst, before: u32) ?u32 {
    if (nativeOperationInputCount(inst) == null) return null;
    const effect = depthEffect(inst);
    if (before < effect.required or before < effect.removed) return null;
    return std.math.add(u32, before - effect.removed, effect.added) catch null;
}

pub fn nativeOperationInputCount(inst: bc.Inst) ?u32 {
    switch (inst.op) {
        .load_const => return 0,
        .enter_block, .exit_block, .prepare_class_private_environment => return 0,
        .make_closure, .load_local, .load_local_mapped, .load_local_lexical, .store_local, .store_local_mapped, .store_local_lexical, .init_local_lexical => return depthEffect(inst).required,
        .to_numeric,
        .neg,
        .pos,
        .not,
        .typeof_op,
        .inc,
        .dec,
        .bit_not,
        .to_string,
        .to_property_key,
        .load_var,
        .load_this,
        .load_new_target,
        .load_var_or_undef,
        .store_var,
        .def_var,
        .def_lex,
        .init_declarations,
        .copy_annex_b,
        .resolve_binding_ref,
        .load_binding_ref,
        .clear_binding_ref,
        .store_binding_ref,

        .load_upval,
        .load_upval_mapped,
        .load_upval_lexical,
        .store_upval,
        .store_upval_mapped,
        .store_upval_lexical,
        .get_prop,
        .get_index,
        .set_prop,
        .set_index,
        .add,
        .sub,
        .mul,
        .div,
        .mod,
        .lt,
        .le,
        .gt,
        .ge,
        .eq,
        .neq,
        .eq_strict,
        .neq_strict,
        .pow,
        .bit_and,
        .bit_or,
        .bit_xor,
        .shl,
        .shr,
        .ushr,
        .in_op,
        .instance_of,
        .private_in,
        .call,
        .call_eval,
        .call_method,
        .call_spread,
        .call_eval_spread,
        .call_with_this_spread,
        .tail_call_spread,
        .tail_call_with_this_spread,
        .call_with_this,
        .new_call,
        .new_spread,
        .new_object,
        .new_array,
        .init_prop,
        .init_proto,
        .init_prop_computed,
        .init_spread,
        .init_getter,
        .init_setter,
        .array_append,
        .array_spread,
        .array_append_hole,
        .iter_of,
        .assert_iter_result,
        .iter_close,
        .iter_close_completion,
        .enum_keys,
        .enum_next,
        .enum_end_completion,
        .prepare_class_heritage,
        .eval_class,
        .iter_of_record,
        .iter_step,
        .iter_materialize,
        => return depthEffect(inst).required,
        else => {},
    }
    const kind = terminalFrameStateKind(inst.op) orelse return null;
    if (kind != .call and kind != .effect) return null;
    return depthEffect(inst).required;
}

fn hasNativeContinuation(inst: bc.Inst) bool {
    // A tail call replaces the activation; there is no next instruction in
    // that activation to reconstruct after its result arrives.
    return nativeOperationInputCount(inst) != null and terminalFrameStateKind(inst.op) != .call;
}

const GraphBuilder = struct {
    const LeafKey = struct {
        kind: ValueKind,
        immediate: u64,
    };
    const BinaryCseKey = struct {
        block: u32,
        kind: ValueKind,
        lhs: ValueId,
        rhs: ValueId,
    };

    allocator: std.mem.Allocator,
    nodes: std.ArrayListUnmanaged(ValueNode) = .empty,
    edges: std.ArrayListUnmanaged(Edge) = .empty,
    edge_arguments: std.ArrayListUnmanaged(ValueId) = .empty,
    roots: std.ArrayListUnmanaged(ValueId) = .empty,
    returns: std.ArrayListUnmanaged(ReturnValue) = .empty,
    branches: std.ArrayListUnmanaged(BranchValue) = .empty,
    frame_states: std.ArrayListUnmanaged(FrameState) = .empty,
    frame_state_values: std.ArrayListUnmanaged(ValueId) = .empty,
    handler_states: std.ArrayListUnmanaged(HandlerState) = .empty,
    exceptional_targets: std.ArrayListUnmanaged(ExceptionalTarget) = .empty,
    leaf_map: std.AutoHashMapUnmanaged(LeafKey, ValueId) = .empty,
    binary_cse: std.AutoHashMapUnmanaged(BinaryCseKey, ValueId) = .empty,
    stats: OptimizationStats = .{},

    fn deinit(self: *GraphBuilder) void {
        self.nodes.deinit(self.allocator);
        self.edges.deinit(self.allocator);
        self.edge_arguments.deinit(self.allocator);
        self.roots.deinit(self.allocator);
        self.returns.deinit(self.allocator);
        self.branches.deinit(self.allocator);
        self.frame_states.deinit(self.allocator);
        self.frame_state_values.deinit(self.allocator);
        self.handler_states.deinit(self.allocator);
        self.exceptional_targets.deinit(self.allocator);
        self.leaf_map.deinit(self.allocator);
        self.binary_cse.deinit(self.allocator);
    }

    fn appendNode(self: *GraphBuilder, node: ValueNode) std.mem.Allocator.Error!ValueId {
        var value = node;
        value.id = @intCast(self.nodes.items.len);
        try self.nodes.append(self.allocator, value);
        return value.id;
    }

    fn internLeaf(self: *GraphBuilder, block: u32, origin: u32, kind: ValueKind, immediate: u64) std.mem.Allocator.Error!ValueId {
        const key: LeafKey = .{ .kind = kind, .immediate = immediate };
        const gop = try self.leaf_map.getOrPut(self.allocator, key);
        if (gop.found_existing) return gop.value_ptr.*;
        const id = try self.appendNode(.{
            .id = undefined,
            .block = block,
            .origin = origin,
            .kind = kind,
            .immediate = immediate,
        });
        gop.value_ptr.* = id;
        return id;
    }

    fn isKnownNumeric(nodes: []const ValueNode, node: ValueNode) bool {
        return switch (node.kind) {
            .constant => RuntimeValue.fromRawBits(node.immediate).isNumber(),
            // Pure `.add` only accepts `knownSafePrimitive` operands (no strings
            // or objects), so its ECMAScript result is always a Number.
            .add => !node.may_have_effect,
            // `-`, `*`, `/`, `%` either throws TypeError on BigInt/Symbol or
            // produces a primitive Number when pure or when either operand is a
            // Number constant (mixing BigInt with Number always throws).
            .sub, .mul, .div, .mod => !node.may_have_effect or
                isNumericConstantNode(nodes, node.lhs) or isNumericConstantNode(nodes, node.rhs),
            else => false,
        };
    }

    fn foldNumericBinary(kind: ValueKind, a: f64, b: f64) ?struct { kind: ValueKind, immediate: u64 } {
        return switch (kind) {
            .add => .{ .kind = .constant, .immediate = RuntimeValue.num(a + b).rawBits() },
            .sub => .{ .kind = .constant, .immediate = RuntimeValue.num(a - b).rawBits() },
            .mul => .{ .kind = .constant, .immediate = RuntimeValue.num(a * b).rawBits() },
            .div => .{ .kind = .constant, .immediate = RuntimeValue.num(a / b).rawBits() },
            .mod => blk: {
                const res: f64 = if (std.math.isNan(a) or std.math.isNan(b) or std.math.isInf(a) or b == 0.0)
                    std.math.nan(f64)
                else if (std.math.isInf(b))
                    a
                else
                    @rem(a, b);
                break :blk .{ .kind = .constant, .immediate = RuntimeValue.num(res).rawBits() };
            },
            .lt => .{ .kind = if (a < b) .true else .false, .immediate = 0 },
            .le => .{ .kind = if (a <= b) .true else .false, .immediate = 0 },
            .gt => .{ .kind = if (a > b) .true else .false, .immediate = 0 },
            .ge => .{ .kind = if (a >= b) .true else .false, .immediate = 0 },
            .eq, .eq_strict => .{ .kind = if (a == b) .true else .false, .immediate = 0 },
            .neq, .neq_strict => .{ .kind = if (a != b) .true else .false, .immediate = 0 },
            else => null,
        };
    }

    /// Strictly bit-exact IEEE-754 numeric identities (preserving `-0.0`, `+0.0`,
    /// `NaN`, and `+/-Inf` bit-for-bit; deliberately NOT folding `x + +0.0`,
    /// `x * 0.0`, or `x - x`).
    fn simplifyNumericIdentity(nodes: []const ValueNode, kind: ValueKind, lhs: ValueId, rhs: ValueId, lhs_node: ValueNode, rhs_node: ValueNode) ?ValueId {
        const one_bits: u64 = @bitCast(@as(f64, 1.0));
        const pos_zero_bits: u64 = @bitCast(@as(f64, 0.0));
        const neg_zero_bits: u64 = @bitCast(@as(f64, -0.0));
        const lhs_is_num = isKnownNumeric(nodes, lhs_node);
        const rhs_is_num = isKnownNumeric(nodes, rhs_node);
        return switch (kind) {
            .mul => if (rhs_node.kind == .constant and rhs_node.immediate == one_bits and lhs_is_num)
                lhs
            else if (lhs_node.kind == .constant and lhs_node.immediate == one_bits and rhs_is_num)
                rhs
            else
                null,
            .div => if (rhs_node.kind == .constant and rhs_node.immediate == one_bits and lhs_is_num) lhs else null,
            .sub => if (rhs_node.kind == .constant and rhs_node.immediate == pos_zero_bits and lhs_is_num) lhs else null,
            .add => if (rhs_node.kind == .constant and rhs_node.immediate == neg_zero_bits and lhs_is_num)
                lhs
            else if (lhs_node.kind == .constant and lhs_node.immediate == neg_zero_bits and rhs_is_num)
                rhs
            else
                null,
            else => null,
        };
    }

    fn appendBinary(
        self: *GraphBuilder,
        block: u32,
        origin: u32,
        kind: ValueKind,
        lhs: ValueId,
        rhs: ValueId,
        force_effect: bool,
    ) std.mem.Allocator.Error!ValueId {
        const lhs_node = self.nodes.items[lhs];
        const rhs_node = self.nodes.items[rhs];
        const may_have_effect = force_effect or !knownSafePrimitive(self.nodes.items, lhs) or
            !knownSafePrimitive(self.nodes.items, rhs);
        if (!may_have_effect) {
            // Constant-fold pure numeric binary expressions at graph-build time.
            if (lhs_node.kind == .constant and rhs_node.kind == .constant) {
                const lv = RuntimeValue.fromRawBits(lhs_node.immediate);
                const rv = RuntimeValue.fromRawBits(rhs_node.immediate);
                if (lv.isNumber() and rv.isNumber()) {
                    if (foldNumericBinary(kind, lv.asNum(), rv.asNum())) |folded| {
                        self.stats.constants_folded += 1;
                        return self.internLeaf(block, origin, folded.kind, folded.immediate);
                    }
                }
            }
            if (simplifyNumericIdentity(self.nodes.items, kind, lhs, rhs, lhs_node, rhs_node)) |identity_id| {
                self.stats.identities_simplified += 1;
                return identity_id;
            }
            // Canonicalize commutative operand order so `a * b` and `b * a`
            // share one CSE entry (only canonicalize `.add` when both sides are
            // proven numeric, since string concatenation is non-commutative).
            const commutative = switch (kind) {
                .mul, .eq, .neq, .eq_strict, .neq_strict => true,
                .add => isKnownNumeric(self.nodes.items, lhs_node) and isKnownNumeric(self.nodes.items, rhs_node),
                else => false,
            };
            const key_lhs = if (commutative and lhs > rhs) rhs else lhs;
            const key_rhs = if (commutative and lhs > rhs) lhs else rhs;
            const key: BinaryCseKey = .{
                .block = block,
                .kind = kind,
                .lhs = key_lhs,
                .rhs = key_rhs,
            };
            const gop = try self.binary_cse.getOrPut(self.allocator, key);
            if (gop.found_existing) return gop.value_ptr.*;
            const id = try self.appendNode(.{
                .id = undefined,
                .block = block,
                .origin = origin,
                .kind = kind,
                .lhs = key_lhs,
                .rhs = key_rhs,
                .may_have_effect = false,
            });
            gop.value_ptr.* = id;
            return id;
        }
        const id = try self.appendNode(.{
            .id = undefined,
            .block = block,
            .origin = origin,
            .kind = kind,
            .lhs = lhs,
            .rhs = rhs,
            .may_have_effect = may_have_effect,
        });
        try self.roots.append(self.allocator, id);
        return id;
    }

    fn appendFrameState(
        self: *GraphBuilder,
        kind: FrameStateKind,
        block: u32,
        origin: u32,
        locals: []const ValueId,
        stack: []const ValueId,
        handlers: []const HandlerState,
    ) std.mem.Allocator.Error!void {
        const first_value: u32 = @intCast(self.frame_state_values.items.len);
        const first_handler: u32 = @intCast(self.handler_states.items.len);
        try self.frame_state_values.appendSlice(self.allocator, locals);
        try self.frame_state_values.appendSlice(self.allocator, stack);
        try self.handler_states.appendSlice(self.allocator, handlers);
        try self.roots.appendSlice(self.allocator, locals);
        try self.roots.appendSlice(self.allocator, stack);
        try self.frame_states.append(self.allocator, .{
            .kind = kind,
            .block = block,
            .origin = origin,
            .first_value = first_value,
            .local_count = @intCast(locals.len),
            .stack_count = @intCast(stack.len),
            .first_handler = first_handler,
            .handler_count = @intCast(handlers.len),
        });
    }

    fn appendContinuation(
        self: *GraphBuilder,
        block: u32,
        origin: u32,
        locals: []const ValueId,
        stack: []const ValueId,
        handlers: []const HandlerState,
        native_operation: bool,
    ) std.mem.Allocator.Error!void {
        if (!native_operation or origin == 0 or self.frame_states.items.len == 0) return;
        const previous = self.frame_states.items[self.frame_states.items.len - 1];
        if (previous.block != block or previous.origin != origin - 1 or (previous.kind != .effect and previous.kind != .call) or
            self.roots.items.len == 0) return;
        // Interpreter-owned terminals have pre-effect maps too, but no native
        // result to resume after. Keep their original before-operation exit.
        const producer = self.nodes.items[self.roots.items[self.roots.items.len - 1]];
        if (producer.block == block and producer.origin == previous.origin and producer.may_have_effect and producer.kind != .interpreter_value)
            try self.appendFrameState(.continuation, block, origin, locals, stack, handlers);
    }

    fn appendExceptionalTarget(
        self: *GraphBuilder,
        blocks: []const Block,
        block: u32,
        origin: u32,
        handlers: []const HandlerState,
    ) BuildError!void {
        if (handlers.len == 0) return;
        const handler = handlers[handlers.len - 1];
        const catches = handler.catch_ip != std.math.maxInt(u32);
        const target_ip = if (catches) handler.catch_ip else handler.finally_ip;
        if (target_ip == std.math.maxInt(u32)) return error.InvalidControlFlow;
        const target = blockAtIp(blocks, target_ip) orelse return error.InvalidControlFlow;
        const first_handler: u32 = @intCast(self.handler_states.items.len);
        try self.handler_states.appendSlice(self.allocator, handlers[0 .. handlers.len - 1]);
        const target_stack_depth = std.math.add(u32, handler.stack_depth, if (catches) 1 else 2) catch
            return error.InvalidControlFlow;
        try self.exceptional_targets.append(self.allocator, .{
            .block = block,
            .origin = origin,
            .target = target,
            .kind = if (catches) .catch_ else .finally_,
            .unwind_stack_depth = handler.stack_depth,
            .target_stack_depth = target_stack_depth,
            .first_handler = first_handler,
            .handler_count = @intCast(handlers.len - 1),
        });
    }
};

/// Whether a binary must run through the runtime operation ABI because the
/// straight-line lowering cannot type one of its operands.
///
/// That lowering proves Numbers for arguments (through the entry guard in
/// `required_numeric_slots`), numeric constants, and arithmetic results. A
/// property read is always typed `.other`, so a binary consuming one has no
/// Number-specialized form. The graph must give such a binary an effect frame
/// state, or `stageNativeOperationDescriptors` stages no descriptor for it and
/// the lowering's runtime fallback has nothing to emit against — which used to
/// leave the whole chunk uncompiled over a single `o.y + 1` (#457).
///
/// Both the graph and the lowering call this with the *unresolved* operand ids
/// so the two decisions cannot drift apart through alias resolution.
pub fn binaryNeedsRuntimeOperands(nodes: []const ValueNode, lhs: ValueId, rhs: ValueId) bool {
    for ([_]ValueId{ lhs, rhs }) |operand| {
        if (operand >= nodes.len) continue;
        // Neither a property read nor an environment load carries a static
        // type, so Number specialization would reject the whole chunk over one
        // operand. Both stay narrowly listed rather than keying on
        // `may_have_effect`, which is already true for any argument operand and
        // would push all argument arithmetic through the runtime ABI.
        if (nodes[operand].kind == .get_prop or nodes[operand].kind == .load_var or
            nodes[operand].kind == .load_this or nodes[operand].kind == .load_new_target or
            nodes[operand].kind == .load_frame or nodes[operand].kind == .store_frame or nodes[operand].kind == .load_capture or nodes[operand].kind == .store_capture or
            nodes[operand].kind == .load_var_or_undef or nodes[operand].kind == .load_binding_ref or nodes[operand].kind == .store_var) return true;
    }
    return false;
}

fn isNumericConstantNode(nodes: []const ValueNode, id: ValueId) bool {
    if (id >= nodes.len) return false;
    const node = nodes[id];
    return node.kind == .constant and RuntimeValue.fromRawBits(node.immediate).isNumber();
}

fn knownSafePrimitive(nodes: []const ValueNode, id: ValueId) bool {
    if (id >= nodes.len) return false;
    const node = nodes[id];
    return switch (node.kind) {
        .argument, .frame_slot, .block_argument, .binding_base => false,
        .constant, .undefined, .null, .true, .false, .lt, .le, .gt, .ge, .eq, .neq, .eq_strict, .neq_strict, .not => true,
        // `-`, `*`, `/`, `%` with a Number constant operand either throws TypeError
        // (for BigInt/Symbol) or produces a primitive Number — never an Object,
        // String, or BigInt.
        .sub, .mul, .div, .mod => !node.may_have_effect or
            isNumericConstantNode(nodes, node.lhs) or isNumericConstantNode(nodes, node.rhs),
        else => !node.may_have_effect,
    };
}

fn valueKindForBinary(op: bc.Op) ValueKind {
    return switch (op) {
        .add => .add,
        .sub => .sub,
        .mul => .mul,
        .div => .div,
        .mod => .mod,
        .lt => .lt,
        .le => .le,
        .gt => .gt,
        .ge => .ge,
        .eq => .eq,
        .neq => .neq,
        .eq_strict => .eq_strict,
        .neq_strict => .neq_strict,
        else => unreachable,
    };
}

fn handlerStatesEqual(lhs: []const HandlerState, rhs: []const HandlerState) bool {
    if (lhs.len != rhs.len) return false;
    for (lhs, rhs) |a, b| {
        if (a.catch_ip != b.catch_ip or a.finally_ip != b.finally_ip or a.stack_depth != b.stack_depth or
            a.environment_depth != b.environment_depth or a.class_strict_depth != b.class_strict_depth)
            return false;
    }
    return true;
}

const EntryEnvDepth = struct {
    env_depth: u32 = 0,
    class_strict_depth: u32 = 0,
};

fn blockAtIp(blocks: []const Block, ip: u32) ?u32 {
    for (blocks) |block| if (block.start == ip) return block.id;
    return null;
}

fn propagateEntryState(
    allocator: std.mem.Allocator,
    entry_depths: []?u32,
    entry_env_depths: []?EntryEnvDepth,
    entry_handlers: []?[]HandlerState,
    queue: *std.ArrayListUnmanaged(u32),
    target: u32,
    depth: u32,
    env_depth: EntryEnvDepth,
    handlers: []const HandlerState,
) BuildError!void {
    if (target >= entry_depths.len) return error.InvalidControlFlow;
    if (entry_depths[target]) |known_depth| {
        if (known_depth != depth) return error.InvalidControlFlow;
        const known_env = entry_env_depths[target] orelse return error.InvalidControlFlow;
        if (known_env.env_depth != env_depth.env_depth or known_env.class_strict_depth != env_depth.class_strict_depth)
            return error.InvalidControlFlow;
        const known_handlers = entry_handlers[target] orelse return error.InvalidControlFlow;
        if (!handlerStatesEqual(known_handlers, handlers)) return error.InvalidControlFlow;
        return;
    }
    entry_depths[target] = depth;
    entry_env_depths[target] = env_depth;
    entry_handlers[target] = try allocator.dupe(HandlerState, handlers);
    try queue.append(allocator, target);
}

fn buildValueGraph(chunk: *const bc.Chunk, blocks: []const Block, allocator: std.mem.Allocator, entry_exit: ?u32) BuildError!ValueGraph {
    const local_count: usize = chunk.local_count;
    const canonical = canonicalLocals(chunk);
    if (chunk.param_count > chunk.local_count) return error.UnsupportedChunk;

    const entry_depths = try allocator.alloc(?u32, blocks.len);
    defer allocator.free(entry_depths);
    @memset(entry_depths, null);
    const entry_env_depths = try allocator.alloc(?EntryEnvDepth, blocks.len);
    defer allocator.free(entry_env_depths);
    @memset(entry_env_depths, null);
    const entry_handlers = try allocator.alloc(?[]HandlerState, blocks.len);
    @memset(entry_handlers, null);
    defer {
        for (entry_handlers) |maybe_handlers| if (maybe_handlers) |handlers| allocator.free(handlers);
        allocator.free(entry_handlers);
    }
    entry_depths[0] = 0;
    entry_env_depths[0] = .{};
    entry_handlers[0] = try allocator.alloc(HandlerState, 0);
    var queue: std.ArrayListUnmanaged(u32) = .empty;
    defer queue.deinit(allocator);
    try queue.append(allocator, 0);
    var queue_index: usize = 0;
    var active_handlers: std.ArrayListUnmanaged(HandlerState) = .empty;
    defer active_handlers.deinit(allocator);
    var max_stack_depth: u32 = 0;
    while (queue_index < queue.items.len) : (queue_index += 1) {
        const block_id = queue.items[queue_index];
        const block = blocks[block_id];
        active_handlers.clearRetainingCapacity();
        try active_handlers.appendSlice(allocator, entry_handlers[block_id].?);
        var depth = entry_depths[block_id] orelse return error.InvalidControlFlow;
        var env_state = entry_env_depths[block_id] orelse return error.InvalidControlFlow;
        max_stack_depth = @max(max_stack_depth, depth);
        if (entry_exit == block.start) continue;
        for (chunk.code.items[block.start..block.end]) |inst| {
            if (!supports(inst.op)) return error.UnsupportedChunk;
            switch (inst.op) {
                .enter_block => {
                    env_state.env_depth = std.math.add(u32, env_state.env_depth, 1) catch return error.InvalidControlFlow;
                    if (inst.a & bc.block_environment_class != 0)
                        env_state.class_strict_depth = std.math.add(u32, env_state.class_strict_depth, 1) catch return error.InvalidControlFlow;
                },
                .exit_block => {
                    if (env_state.env_depth == 0) return error.InvalidControlFlow;
                    env_state.env_depth -= 1;
                    if (inst.a & bc.block_environment_class != 0) {
                        if (env_state.class_strict_depth == 0) return error.InvalidControlFlow;
                        env_state.class_strict_depth -= 1;
                    }
                },
                .enter_with => {
                    env_state.env_depth = std.math.add(u32, env_state.env_depth, 1) catch return error.InvalidControlFlow;
                },
                .exit_with => {
                    // `.exit_with` is an interpreter-owned side exit (never
                    // executed natively), so saturate instead of rejecting
                    // isolated side-exit test chunks that start at depth 0.
                    env_state.env_depth -|= 1;
                },
                .push_handler => {
                    if (inst.a == std.math.maxInt(u32) and inst.b == std.math.maxInt(u32))
                        return error.InvalidControlFlow;
                    try active_handlers.append(allocator, .{
                        .catch_ip = inst.a,
                        .finally_ip = inst.b,
                        .stack_depth = depth,
                        .environment_depth = env_state.env_depth,
                        .class_strict_depth = env_state.class_strict_depth,
                    });
                },
                .pop_handler => if (active_handlers.pop() == null) return error.InvalidControlFlow,
                .throw_op => if (active_handlers.items.len != 0) {
                    if (depth == 0) return error.InvalidControlFlow;
                    const handler = active_handlers.items[active_handlers.items.len - 1];
                    if (handler.stack_depth > depth - 1) return error.InvalidControlFlow;
                    const catches = handler.catch_ip != std.math.maxInt(u32);
                    const target_ip = if (catches) handler.catch_ip else handler.finally_ip;
                    if (target_ip == std.math.maxInt(u32)) return error.InvalidControlFlow;
                    const target = blockAtIp(blocks, target_ip) orelse return error.InvalidControlFlow;
                    const target_depth = std.math.add(u32, handler.stack_depth, if (catches) 1 else 2) catch
                        return error.InvalidControlFlow;
                    try propagateEntryState(
                        allocator,
                        entry_depths,
                        entry_env_depths,
                        entry_handlers,
                        &queue,
                        target,
                        target_depth,
                        .{ .env_depth = handler.environment_depth, .class_strict_depth = handler.class_strict_depth },
                        active_handlers.items[0 .. active_handlers.items.len - 1],
                    );
                },
                else => {},
            }
            const effect = depthEffect(inst);
            if (depth < effect.required) return error.InvalidControlFlow;
            depth = depth - effect.removed + effect.added;
            max_stack_depth = @max(max_stack_depth, depth);
        }
        for (block.successors[0..block.successor_count]) |successor| {
            try propagateEntryState(allocator, entry_depths, entry_env_depths, entry_handlers, &queue, successor, depth, env_state, active_handlers.items);
        }
    }

    const entry_starts = try allocator.alloc(usize, blocks.len);
    defer allocator.free(entry_starts);
    const entry_counts = try allocator.alloc(usize, blocks.len);
    defer allocator.free(entry_counts);
    var total_entries: usize = 0;
    for (entry_depths, 0..) |maybe_depth, block_id| {
        entry_starts[block_id] = total_entries;
        entry_counts[block_id] = if (maybe_depth) |depth| local_count + depth else 0;
        total_entries = std.math.add(usize, total_entries, entry_counts[block_id]) catch return error.UnsupportedChunk;
    }
    const entry_values = try allocator.alloc(ValueId, total_entries);
    defer allocator.free(entry_values);

    var builder = GraphBuilder{ .allocator = allocator };
    defer builder.deinit();
    for (blocks, 0..) |block, block_id| {
        const depth = entry_depths[block_id] orelse continue;
        const entry = entry_values[entry_starts[block_id] .. entry_starts[block_id] + entry_counts[block_id]];
        for (0..local_count) |slot| {
            entry[slot] = try builder.appendNode(.{
                .id = undefined,
                .block = @intCast(block_id),
                .origin = block.start,
                .kind = .block_argument,
                .immediate = slot,
            });
        }
        for (0..depth) |stack_slot| {
            entry[local_count + stack_slot] = try builder.appendNode(.{
                .id = undefined,
                .block = @intCast(block_id),
                .origin = block.start,
                .kind = .block_argument,
                .immediate = local_count + stack_slot,
            });
        }
        if (block_id == 0) {
            const first_argument: u32 = @intCast(builder.edge_arguments.items.len);
            for (0..local_count) |slot| {
                const source = if (canonical)
                    try builder.internLeaf(Block.none, block.start, .frame_slot, slot)
                else if (slot < chunk.param_count)
                    try builder.appendNode(.{
                        .id = undefined,
                        .block = Block.none,
                        .origin = block.start,
                        .kind = .argument,
                        .immediate = slot,
                    })
                else
                    try builder.internLeaf(Block.none, block.start, .undefined, 0);
                try builder.edge_arguments.append(allocator, source);
            }
            try builder.edges.append(allocator, .{
                .from = Block.none,
                .to = 0,
                .first_argument = first_argument,
                .argument_count = @intCast(local_count),
            });
        }
    }

    const locals = try allocator.alloc(ValueId, local_count);
    defer allocator.free(locals);
    // Multi-result interpreter-owned opcodes can grow the operand stack faster
    // than the instruction count. The validation walk above already computes
    // every reachable depth, so size the SSA scratch buffer from that contract.
    const stack = try allocator.alloc(ValueId, @max(@as(usize, 1), max_stack_depth));
    defer allocator.free(stack);
    var handlers: std.ArrayListUnmanaged(HandlerState) = .empty;
    defer handlers.deinit(allocator);

    for (blocks, 0..) |block, block_id| {
        const entry_depth = entry_depths[block_id] orelse continue;
        const entry = entry_values[entry_starts[block_id] .. entry_starts[block_id] + entry_counts[block_id]];
        @memcpy(locals, entry[0..local_count]);
        @memcpy(stack[0..entry_depth], entry[local_count..]);
        var depth: usize = entry_depth;
        var env_state = entry_env_depths[block_id] orelse return error.InvalidControlFlow;
        handlers.clearRetainingCapacity();
        try handlers.appendSlice(allocator, entry_handlers[block_id].?);
        try builder.appendFrameState(.block_entry, @intCast(block_id), block.start, locals, stack[0..depth], handlers.items);
        if (entry_exit == block.start) continue;

        for (chunk.code.items[block.start..block.end], block.start..) |inst, origin| switch (operation: {
            // Re-entry consumes child dispatch. Preserve the completed effect
            // before any later bytecode can mutate native locals or operands.
            try builder.appendContinuation(@intCast(block_id), @intCast(origin), locals, stack[0..depth], handlers.items, origin > 0 and hasNativeContinuation(chunk.code.items[origin - 1]));
            break :operation inst.op;
        }) {
            .load_const => {
                if (inst.a >= chunk.consts.items.len) return error.InvalidControlFlow;
                const constant: RuntimeValue = chunk.consts.items[inst.a];
                if (constant.isObject() or constant.isString()) {
                    // Read the traced constant through the live Exec/chunk;
                    // executable code never embeds a managed pointer.
                    try builder.appendFrameState(.effect, @intCast(block_id), @intCast(origin), locals, stack[0..depth], handlers.items);
                    try builder.appendExceptionalTarget(blocks, @intCast(block_id), @intCast(origin), handlers.items);
                    stack[depth] = try builder.appendNode(.{
                        .id = undefined,
                        .block = @intCast(block_id),
                        .origin = @intCast(origin),
                        .kind = .load_managed_constant,
                        .immediate = inst.a,
                        .may_have_effect = true,
                    });
                    try builder.roots.append(allocator, stack[depth]);
                } else stack[depth] = try builder.internLeaf(0, @intCast(origin), .constant, constant.rawBits());
                depth += 1;
            },
            .load_undefined => {
                stack[depth] = try builder.internLeaf(0, @intCast(origin), .undefined, 0);
                depth += 1;
            },
            .load_null => {
                stack[depth] = try builder.internLeaf(0, @intCast(origin), .null, 0);
                depth += 1;
            },
            .load_true => {
                stack[depth] = try builder.internLeaf(0, @intCast(origin), .true, 1);
                depth += 1;
            },
            .load_false => {
                stack[depth] = try builder.internLeaf(0, @intCast(origin), .false, 0);
                depth += 1;
            },
            .load_local, .load_local_mapped, .load_local_lexical, .store_local, .store_local_mapped, .store_local_lexical, .init_local_lexical => {
                if (inst.a >= local_count) return error.InvalidControlFlow;
                const write = inst.op == .store_local or inst.op == .store_local_mapped or inst.op == .store_local_lexical;
                const initialize = inst.op == .init_local_lexical;
                if (write and depth == 0) return error.InvalidControlFlow;
                if (!canonical) {
                    if (write) locals[inst.a] = stack[depth - 1] else {
                        stack[depth] = locals[inst.a];
                        depth += 1;
                    }
                } else {
                    try builder.appendFrameState(.effect, @intCast(block_id), @intCast(origin), locals, stack[0..depth], handlers.items);
                    try builder.appendExceptionalTarget(blocks, @intCast(block_id), @intCast(origin), handlers.items);
                    const result = try builder.appendNode(.{
                        .id = undefined,
                        .block = @intCast(block_id),
                        .origin = @intCast(origin),
                        .kind = if (initialize) .init_frame else if (write) .store_frame else .load_frame,
                        .lhs = locals[inst.a],
                        .rhs = if (write) stack[depth - 1] else ValueNode.none,
                        .immediate = (@as(u64, inst.a) << 32) | inst.b,
                        .may_have_effect = true,
                    });
                    try builder.roots.append(allocator, result);
                    if (write) stack[depth - 1] = result else if (!initialize) {
                        stack[depth] = result;
                        depth += 1;
                    }
                }
            },
            .make_closure => {
                if (inst.a >= chunk.fns.items.len) return error.InvalidControlFlow;
                try builder.appendFrameState(.effect, @intCast(block_id), @intCast(origin), locals, stack[0..depth], handlers.items);
                try builder.appendExceptionalTarget(blocks, @intCast(block_id), @intCast(origin), handlers.items);
                const result = try builder.appendNode(.{
                    .id = undefined,
                    .block = @intCast(block_id),
                    .origin = @intCast(origin),
                    .kind = .make_closure,
                    .immediate = inst.a,
                    .may_have_effect = true,
                });
                try builder.roots.append(allocator, result);
                stack[depth] = result;
                depth += 1;
            },
            .pop => {
                if (depth == 0) return error.InvalidControlFlow;
                depth -= 1;
            },
            .dup => {
                if (depth == 0) return error.InvalidControlFlow;
                stack[depth] = stack[depth - 1];
                depth += 1;
            },
            .swap => {
                if (depth < 2) return error.InvalidControlFlow;
                std.mem.swap(ValueId, &stack[depth - 1], &stack[depth - 2]);
            },
            .add, .sub, .mul, .div, .mod, .lt, .le, .gt, .ge, .eq, .neq, .eq_strict, .neq_strict => {
                if (depth < 2) return error.InvalidControlFlow;
                const rhs = stack[depth - 1];
                const lhs = stack[depth - 2];
                const runtime_operation = chunk.optimizerBinaryRequiresRuntime(origin) or
                    binaryNeedsRuntimeOperands(builder.nodes.items, lhs, rhs);
                if (runtime_operation) {
                    try builder.appendFrameState(.effect, @intCast(block_id), @intCast(origin), locals, stack[0..depth], handlers.items);
                    try builder.appendExceptionalTarget(blocks, @intCast(block_id), @intCast(origin), handlers.items);
                }
                depth -= 1;
                stack[depth - 1] = try builder.appendBinary(
                    @intCast(block_id),
                    @intCast(origin),
                    valueKindForBinary(inst.op),
                    lhs,
                    rhs,
                    runtime_operation,
                );
            },
            .to_numeric, .neg, .pos, .not, .typeof_op, .inc, .dec, .bit_not, .to_string, .to_property_key => {
                if (depth == 0) return error.InvalidControlFlow;
                try builder.appendFrameState(.effect, @intCast(block_id), @intCast(origin), locals, stack[0..depth], handlers.items);
                try builder.appendExceptionalTarget(blocks, @intCast(block_id), @intCast(origin), handlers.items);
                const input = stack[depth - 1];
                const result = try builder.appendNode(.{
                    .id = undefined,
                    .block = @intCast(block_id),
                    .origin = @intCast(origin),
                    .kind = switch (inst.op) {
                        .to_numeric => .to_numeric,
                        .neg => .neg,
                        .pos => .pos,
                        .not => .not,
                        .typeof_op => .typeof_op,
                        .inc => .inc,
                        .dec => .dec,
                        .bit_not => .bit_not,
                        .to_string => .to_string,
                        .to_property_key => .to_property_key,
                        else => unreachable,
                    },
                    .lhs = input,
                    .may_have_effect = true,
                });
                try builder.roots.append(allocator, result);
                stack[depth - 1] = result;
            },
            .void_op => {
                if (depth == 0) return error.InvalidControlFlow;
                stack[depth - 1] = try builder.internLeaf(0, @intCast(origin), .undefined, 0);
            },
            .load_var_or_undef, .store_var, .def_var, .def_lex, .init_declarations, .copy_annex_b, .resolve_binding_ref, .load_binding_ref, .clear_binding_ref, .store_binding_ref => {
                const effect = depthEffect(inst);
                if (depth < effect.required) return error.InvalidControlFlow;
                if (inst.op == .load_var_or_undef or inst.op == .store_var or inst.op == .def_var or inst.op == .def_lex) {
                    if (inst.a >= chunk.names.items.len) return error.InvalidControlFlow;
                } else if (inst.op == .resolve_binding_ref or inst.op == .load_binding_ref or inst.op == .clear_binding_ref or inst.op == .store_binding_ref) {
                    if (inst.a >= chunk.binding_reference_plans.items.len) return error.InvalidControlFlow;
                } else if (inst.op == .copy_annex_b and inst.a >= chunk.environment_declarations.annex_b.len) return error.InvalidControlFlow;
                try builder.appendFrameState(.effect, @intCast(block_id), @intCast(origin), locals, stack[0..depth], handlers.items);
                try builder.appendExceptionalTarget(blocks, @intCast(block_id), @intCast(origin), handlers.items);
                const result = try builder.appendNode(.{
                    .id = undefined,
                    .block = @intCast(block_id),
                    .origin = @intCast(origin),
                    .kind = std.meta.stringToEnum(ValueKind, @tagName(inst.op)).?,
                    .lhs = if (effect.required == 1) stack[depth - 1] else ValueNode.none,
                    .immediate = (@as(u64, inst.a) << 32) | inst.b,
                    .may_have_effect = true,
                });
                try builder.roots.append(allocator, result);
                depth -= effect.removed;
                if (inst.op == .store_var) stack[depth - 1] = result else if (inst.op == .load_var_or_undef or inst.op == .load_binding_ref) {
                    if (inst.op == .load_binding_ref and inst.b & bc.binding_ref_load_with_base != 0) {
                        const base = try builder.appendNode(.{ .id = undefined, .block = @intCast(block_id), .origin = @intCast(origin), .kind = .binding_base, .lhs = result });
                        stack[depth] = base;
                        depth += 1;
                    }
                    stack[depth] = result;
                    depth += 1;
                }
            },
            .iter_of, .assert_iter_result, .iter_close, .iter_close_completion => {
                const effect = depthEffect(inst);
                if (depth < effect.required) return error.InvalidControlFlow;
                try builder.appendFrameState(.effect, @intCast(block_id), @intCast(origin), locals, stack[0..depth], handlers.items);
                try builder.appendExceptionalTarget(blocks, @intCast(block_id), @intCast(origin), handlers.items);
                const first = depth - effect.required;
                const result = try builder.appendNode(.{
                    .id = undefined,
                    .block = @intCast(block_id),
                    .origin = @intCast(origin),
                    .kind = switch (inst.op) {
                        .iter_of => .iter_of,
                        .assert_iter_result => .assert_iter_result,
                        .iter_close => .iter_close,
                        .iter_close_completion => .iter_close_completion,
                        else => unreachable,
                    },
                    .lhs = stack[first],
                    .rhs = if (effect.required == 3) stack[first + 1] else ValueNode.none,
                    .third = if (effect.required == 3) stack[first + 2] else ValueNode.none,
                    .may_have_effect = true,
                });
                try builder.roots.append(allocator, result);
                depth -= effect.removed;
                if (inst.op == .iter_of) {
                    stack[depth] = result;
                    depth += 1;
                }
                if (inst.op == .assert_iter_result) stack[depth - 1] = result;
                // IteratorClose consumes only the iterator. The completion
                // value/kind remain the original SSA values, even after reentry.
            },
            .enum_keys, .enum_next, .enum_end_completion => {
                const effect = depthEffect(inst);
                if (depth < effect.required) return error.InvalidControlFlow;
                try builder.appendFrameState(.effect, @intCast(block_id), @intCast(origin), locals, stack[0..depth], handlers.items);
                try builder.appendExceptionalTarget(blocks, @intCast(block_id), @intCast(origin), handlers.items);
                const first = depth - effect.required;
                const result = try builder.appendNode(.{
                    .id = undefined,
                    .block = @intCast(block_id),
                    .origin = @intCast(origin),
                    .kind = switch (inst.op) {
                        .enum_keys => .enum_keys,
                        .enum_next => .enum_next,
                        .enum_end_completion => .enum_end_completion,
                        else => unreachable,
                    },
                    .lhs = if (inst.op == .enum_end_completion) ValueNode.none else stack[first],
                    .rhs = if (inst.op != .enum_end_completion and effect.required >= 2) stack[first + 1] else ValueNode.none,
                    .third = if (inst.op != .enum_end_completion and effect.required >= 3) stack[first + 2] else ValueNode.none,
                    .may_have_effect = true,
                });
                try builder.roots.append(allocator, result);
                depth -= effect.removed;
                switch (inst.op) {
                    .enum_keys => {
                        stack[depth] = result;
                        depth += 1;
                        for (1..3) |result_index| {
                            const value = try builder.appendNode(.{
                                .id = undefined,
                                .block = @intCast(block_id),
                                .origin = @intCast(origin),
                                .kind = .enum_result,
                                .immediate = result_index,
                                .may_have_effect = true,
                            });
                            try builder.roots.append(allocator, value);
                            stack[depth] = value;
                            depth += 1;
                        }
                    },
                    .enum_next => {
                        // The updated cursor replaces the retained state word;
                        // key, presence, and candidate are appended in order.
                        stack[first + 2] = result;
                        for (1..4) |result_index| {
                            const value = try builder.appendNode(.{
                                .id = undefined,
                                .block = @intCast(block_id),
                                .origin = @intCast(origin),
                                .kind = .enum_result,
                                .immediate = result_index,
                                .may_have_effect = true,
                            });
                            try builder.roots.append(allocator, value);
                            stack[depth] = value;
                            depth += 1;
                        }
                    },
                    .enum_end_completion => {
                        // The VM shrinks the private [target, keys, cursor]
                        // prefix and appends the completion pair. Move that
                        // pair in the SSA stack model before the continuation
                        // state is recorded.
                        stack[first] = stack[first + 3];
                        stack[first + 1] = stack[first + 4];
                    },
                    else => unreachable,
                }
            },
            .load_upval, .load_upval_mapped, .load_upval_lexical, .store_upval, .store_upval_mapped, .store_upval_lexical => {
                const write = inst.op == .store_upval or inst.op == .store_upval_mapped or inst.op == .store_upval_lexical;
                if (write and depth == 0) return error.InvalidControlFlow;
                try builder.appendFrameState(.effect, @intCast(block_id), @intCast(origin), locals, stack[0..depth], handlers.items);
                try builder.appendExceptionalTarget(blocks, @intCast(block_id), @intCast(origin), handlers.items);
                const result = try builder.appendNode(.{
                    .id = undefined,
                    .block = @intCast(block_id),
                    .origin = @intCast(origin),
                    .kind = if (write) .store_capture else .load_capture,
                    .lhs = if (write) stack[depth - 1] else ValueNode.none,
                    .immediate = (@as(u64, inst.a) << 32) | inst.b,
                    .may_have_effect = true,
                });
                try builder.roots.append(allocator, result);
                if (write) {
                    stack[depth - 1] = result;
                } else {
                    stack[depth] = result;
                    depth += 1;
                }
            },
            .load_var, .load_this, .load_new_target => {
                if (inst.op == .load_var and inst.a >= chunk.names.items.len) return error.InvalidControlFlow;
                try builder.appendFrameState(.effect, @intCast(block_id), @intCast(origin), locals, stack[0..depth], handlers.items);
                try builder.appendExceptionalTarget(blocks, @intCast(block_id), @intCast(origin), handlers.items);
                const result = try builder.appendNode(.{
                    .id = undefined,
                    .block = @intCast(block_id),
                    .origin = @intCast(origin),
                    .kind = switch (inst.op) {
                        .load_var => .load_var,
                        .load_this => .load_this,
                        .load_new_target => .load_new_target,
                        else => unreachable,
                    },
                    .immediate = inst.a,
                    .may_have_effect = true,
                });
                try builder.roots.append(allocator, result);
                stack[depth] = result;
                depth += 1;
            },
            .get_prop => {
                if (depth == 0 or inst.a >= chunk.names.items.len) return error.InvalidControlFlow;
                try builder.appendFrameState(.effect, @intCast(block_id), @intCast(origin), locals, stack[0..depth], handlers.items);
                try builder.appendExceptionalTarget(blocks, @intCast(block_id), @intCast(origin), handlers.items);
                const input = stack[depth - 1];
                const result = try builder.appendNode(.{
                    .id = undefined,
                    .block = @intCast(block_id),
                    .origin = @intCast(origin),
                    .kind = .get_prop,
                    .lhs = input,
                    .immediate = inst.a,
                    .may_have_effect = true,
                });
                try builder.roots.append(allocator, result);
                stack[depth - 1] = result;
            },
            .get_index => {
                if (depth < 2) return error.InvalidControlFlow;
                try builder.appendFrameState(.effect, @intCast(block_id), @intCast(origin), locals, stack[0..depth], handlers.items);
                try builder.appendExceptionalTarget(blocks, @intCast(block_id), @intCast(origin), handlers.items);
                const object = stack[depth - 2];
                const key = stack[depth - 1];
                depth -= 1;
                const result = try builder.appendNode(.{
                    .id = undefined,
                    .block = @intCast(block_id),
                    .origin = @intCast(origin),
                    .kind = .get_index,
                    .lhs = object,
                    .rhs = key,
                    .may_have_effect = true,
                });
                try builder.roots.append(allocator, result);
                stack[depth - 1] = result;
            },
            .set_prop => {
                if (depth < 2 or inst.a >= chunk.names.items.len) return error.InvalidControlFlow;
                try builder.appendFrameState(.effect, @intCast(block_id), @intCast(origin), locals, stack[0..depth], handlers.items);
                try builder.appendExceptionalTarget(blocks, @intCast(block_id), @intCast(origin), handlers.items);
                const object = stack[depth - 2];
                const value_word = stack[depth - 1];
                depth -= 1;
                const result = try builder.appendNode(.{
                    .id = undefined,
                    .block = @intCast(block_id),
                    .origin = @intCast(origin),
                    .kind = .set_prop,
                    .lhs = object,
                    .rhs = value_word,
                    .immediate = inst.a,
                    .may_have_effect = true,
                });
                try builder.roots.append(allocator, result);
                stack[depth - 1] = result;
            },
            .set_index => {
                if (depth < 3) return error.InvalidControlFlow;
                try builder.appendFrameState(.effect, @intCast(block_id), @intCast(origin), locals, stack[0..depth], handlers.items);
                try builder.appendExceptionalTarget(blocks, @intCast(block_id), @intCast(origin), handlers.items);
                const object = stack[depth - 3];
                const key = stack[depth - 2];
                const value_word = stack[depth - 1];
                depth -= 2;
                const result = try builder.appendNode(.{
                    .id = undefined,
                    .block = @intCast(block_id),
                    .origin = @intCast(origin),
                    .kind = .set_index,
                    .lhs = object,
                    .rhs = key,
                    .third = value_word,
                    .may_have_effect = true,
                });
                try builder.roots.append(allocator, result);
                stack[depth - 1] = result;
            },
            .pow, .bit_and, .bit_or, .bit_xor, .shl, .shr, .ushr, .in_op, .instance_of => {
                if (depth < 2) return error.InvalidControlFlow;
                try builder.appendFrameState(.effect, @intCast(block_id), @intCast(origin), locals, stack[0..depth], handlers.items);
                try builder.appendExceptionalTarget(blocks, @intCast(block_id), @intCast(origin), handlers.items);
                const lhs = stack[depth - 2];
                const rhs = stack[depth - 1];
                depth -= 1;
                const result = try builder.appendNode(.{
                    .id = undefined,
                    .block = @intCast(block_id),
                    .origin = @intCast(origin),
                    .kind = switch (inst.op) {
                        .pow => .pow,
                        .bit_and => .bit_and,
                        .bit_or => .bit_or,
                        .bit_xor => .bit_xor,
                        .shl => .shl,
                        .shr => .shr,
                        .ushr => .ushr,
                        .in_op => .in_op,
                        .instance_of => .instance_of,
                        else => unreachable,
                    },
                    .lhs = lhs,
                    .rhs = rhs,
                    .may_have_effect = true,
                });
                try builder.roots.append(allocator, result);
                stack[depth - 1] = result;
            },
            .private_in => {
                if (depth == 0 or inst.a >= chunk.names.items.len) return error.InvalidControlFlow;
                try builder.appendFrameState(.effect, @intCast(block_id), @intCast(origin), locals, stack[0..depth], handlers.items);
                try builder.appendExceptionalTarget(blocks, @intCast(block_id), @intCast(origin), handlers.items);
                const input = stack[depth - 1];
                const result = try builder.appendNode(.{
                    .id = undefined,
                    .block = @intCast(block_id),
                    .origin = @intCast(origin),
                    .kind = .private_in,
                    .lhs = input,
                    .immediate = inst.a,
                    .may_have_effect = true,
                });
                try builder.roots.append(allocator, result);
                stack[depth - 1] = result;
            },
            .enter_block, .exit_block, .prepare_class_private_environment => {
                if (inst.op == .prepare_class_private_environment and inst.a >= chunk.classes.items.len)
                    return error.InvalidControlFlow;
                try builder.appendFrameState(.effect, @intCast(block_id), @intCast(origin), locals, stack[0..depth], handlers.items);
                try builder.appendExceptionalTarget(blocks, @intCast(block_id), @intCast(origin), handlers.items);
                if (inst.op == .enter_block) {
                    env_state.env_depth = std.math.add(u32, env_state.env_depth, 1) catch return error.InvalidControlFlow;
                    if (inst.a & bc.block_environment_class != 0)
                        env_state.class_strict_depth = std.math.add(u32, env_state.class_strict_depth, 1) catch return error.InvalidControlFlow;
                } else if (inst.op == .exit_block) {
                    if (env_state.env_depth == 0) return error.InvalidControlFlow;
                    env_state.env_depth -= 1;
                    if (inst.a & bc.block_environment_class != 0) {
                        if (env_state.class_strict_depth == 0) return error.InvalidControlFlow;
                        env_state.class_strict_depth -= 1;
                    }
                }
                const result = try builder.appendNode(.{
                    .id = undefined,
                    .block = @intCast(block_id),
                    .origin = @intCast(origin),
                    .kind = switch (inst.op) {
                        .enter_block => .enter_block,
                        .exit_block => .exit_block,
                        .prepare_class_private_environment => .prepare_class_private_environment,
                        else => unreachable,
                    },
                    .immediate = inst.a,
                    .may_have_effect = true,
                });
                try builder.roots.append(allocator, result);
            },
            .prepare_class_heritage => {
                const effect = depthEffect(inst);
                if (depth < effect.required) return error.InvalidControlFlow;
                try builder.appendFrameState(.effect, @intCast(block_id), @intCast(origin), locals, stack[0..depth], handlers.items);
                try builder.appendExceptionalTarget(blocks, @intCast(block_id), @intCast(origin), handlers.items);
                const result = try builder.appendNode(.{
                    .id = undefined,
                    .block = @intCast(block_id),
                    .origin = @intCast(origin),
                    .kind = .prepare_class_heritage,
                    .lhs = stack[depth - 1],
                    .may_have_effect = true,
                });
                try builder.roots.append(allocator, result);
                depth -= 1;
                for (0..2) |result_index| {
                    const value = try builder.appendNode(.{
                        .id = undefined,
                        .block = @intCast(block_id),
                        .origin = @intCast(origin),
                        .kind = .class_result,
                        .immediate = result_index,
                        .may_have_effect = true,
                    });
                    try builder.roots.append(allocator, value);
                    stack[depth] = value;
                    depth += 1;
                }
            },
            .iter_of_record, .iter_step, .iter_materialize => {
                // The compiled iteration record: [iterable] -> [iterator, next],
                // [next, iterator] -> [value, done, iterator'], and
                // [next, iterator] -> [iterator object].
                const effect = depthEffect(inst);
                if (depth < effect.required) return error.InvalidControlFlow;
                try builder.appendFrameState(.effect, @intCast(block_id), @intCast(origin), locals, stack[0..depth], handlers.items);
                try builder.appendExceptionalTarget(blocks, @intCast(block_id), @intCast(origin), handlers.items);
                const first = depth - effect.required;
                const result = try builder.appendNode(.{
                    .id = undefined,
                    .block = @intCast(block_id),
                    .origin = @intCast(origin),
                    .kind = switch (inst.op) {
                        .iter_of_record => .iter_of_record,
                        .iter_step => .iter_step,
                        .iter_materialize => .iter_materialize,
                        else => unreachable,
                    },
                    .lhs = stack[first],
                    .rhs = if (effect.required == 2) stack[first + 1] else ValueNode.none,
                    .may_have_effect = true,
                });
                try builder.roots.append(allocator, result);
                depth -= effect.removed;
                if (inst.op == .iter_materialize) {
                    stack[depth] = result;
                    depth += 1;
                } else for (0..effect.added) |result_index| {
                    const value = try builder.appendNode(.{
                        .id = undefined,
                        .block = @intCast(block_id),
                        .origin = @intCast(origin),
                        .kind = .iter_result,
                        .immediate = result_index,
                        .may_have_effect = true,
                    });
                    try builder.roots.append(allocator, value);
                    stack[depth] = value;
                    depth += 1;
                }
            },
            .eval_class => {
                if (inst.a >= chunk.classes.items.len or depth < inst.b) return error.InvalidControlFlow;
                try builder.appendFrameState(.effect, @intCast(block_id), @intCast(origin), locals, stack[0..depth], handlers.items);
                try builder.appendExceptionalTarget(blocks, @intCast(block_id), @intCast(origin), handlers.items);
                const result = try builder.appendNode(.{
                    .id = undefined,
                    .block = @intCast(block_id),
                    .origin = @intCast(origin),
                    .kind = .eval_class,
                    .immediate = inst.a,
                    .may_have_effect = true,
                });
                try builder.roots.append(allocator, result);
                depth -= inst.b;
                stack[depth] = result;
                depth += 1;
            },
            .new_object, .new_array => {
                try builder.appendFrameState(.effect, @intCast(block_id), @intCast(origin), locals, stack[0..depth], handlers.items);
                try builder.appendExceptionalTarget(blocks, @intCast(block_id), @intCast(origin), handlers.items);
                const result = try builder.appendNode(.{
                    .id = undefined,
                    .block = @intCast(block_id),
                    .origin = @intCast(origin),
                    .kind = if (inst.op == .new_object) .new_object else .new_array,
                    .may_have_effect = true,
                });
                try builder.roots.append(allocator, result);
                stack[depth] = result;
                depth += 1;
            },
            .init_prop, .init_proto, .init_prop_computed, .init_spread, .init_getter, .init_setter, .array_append, .array_spread, .array_append_hole => {
                const effect = depthEffect(inst);
                if (depth < effect.required) return error.InvalidControlFlow;
                if (inst.op == .init_prop and inst.a >= chunk.names.items.len) return error.InvalidControlFlow;
                try builder.appendFrameState(.effect, @intCast(block_id), @intCast(origin), locals, stack[0..depth], handlers.items);
                try builder.appendExceptionalTarget(blocks, @intCast(block_id), @intCast(origin), handlers.items);
                const input_count: usize = @intCast(effect.required);
                const first_input = depth - input_count;
                const result = try builder.appendNode(.{
                    .id = undefined,
                    .block = @intCast(block_id),
                    .origin = @intCast(origin),
                    .kind = switch (inst.op) {
                        .init_prop => .init_prop,
                        .init_proto => .init_proto,
                        .init_prop_computed => .init_prop_computed,
                        .init_spread => .init_spread,
                        .init_getter => .init_getter,
                        .init_setter => .init_setter,
                        .array_append => .array_append,
                        .array_spread => .array_spread,
                        .array_append_hole => .array_append_hole,
                        else => unreachable,
                    },
                    .lhs = stack[first_input],
                    .rhs = if (input_count >= 2) stack[first_input + 1] else ValueNode.none,
                    .third = if (input_count >= 3) stack[first_input + 2] else ValueNode.none,
                    .immediate = inst.a,
                    .may_have_effect = true,
                });
                try builder.roots.append(allocator, result);
                depth -= effect.removed;
                stack[depth - 1] = result;
            },
            .call, .call_eval, .call_method, .call_spread, .call_eval_spread, .call_with_this_spread, .call_with_this, .new_call, .new_spread => {
                const effect = depthEffect(inst);
                if (depth < effect.required) return error.InvalidControlFlow;
                try builder.appendFrameState(.call, @intCast(block_id), @intCast(origin), locals, stack[0..depth], handlers.items);
                try builder.appendExceptionalTarget(blocks, @intCast(block_id), @intCast(origin), handlers.items);
                depth -= effect.removed;
                const result = try builder.appendNode(.{
                    .id = undefined,
                    .block = @intCast(block_id),
                    .origin = @intCast(origin),
                    .kind = switch (inst.op) {
                        .call => .call,
                        .call_eval => .call_eval,
                        .call_method => .call_method,
                        .call_spread => .call_spread,
                        .call_eval_spread => .call_eval_spread,
                        .call_with_this_spread => .call_with_this_spread,
                        .call_with_this => .call_with_this,
                        .new_call => .construct,
                        .new_spread => .construct_spread,
                        else => unreachable,
                    },
                    .immediate = if (inst.op == .call_method) inst.b else inst.a,
                    .may_have_effect = true,
                });
                try builder.roots.append(allocator, result);
                stack[depth] = result;
                depth += effect.added;
            },
            .tail_call, .tail_call_eval, .tail_call_method, .tail_call_with_this, .tail_call_spread, .tail_call_with_this_spread => {
                const effect = depthEffect(inst);
                if (depth < effect.required) return error.InvalidControlFlow;
                try builder.appendFrameState(.call, @intCast(block_id), @intCast(origin), locals, stack[0..depth], handlers.items);
                try builder.appendExceptionalTarget(blocks, @intCast(block_id), @intCast(origin), handlers.items);
                depth -= effect.removed;
                const result = try builder.appendNode(.{
                    .id = undefined,
                    .block = @intCast(block_id),
                    .origin = @intCast(origin),
                    .kind = switch (inst.op) {
                        .tail_call => .call,
                        .tail_call_eval => .call_eval,
                        .tail_call_method => .call_method,
                        .tail_call_with_this => .call_with_this,
                        .tail_call_spread => .call_spread,
                        .tail_call_with_this_spread => .call_with_this_spread,
                        else => unreachable,
                    },
                    .immediate = if (inst.op == .tail_call_method) inst.b else inst.a,
                    .may_have_effect = true,
                });
                try builder.roots.append(allocator, result);
                try builder.returns.append(allocator, .{
                    .block = @intCast(block_id),
                    .origin = @intCast(origin),
                    .value = result,
                });
            },
            .jump => {},
            .jump_if_true_peek, .jump_if_false_peek, .jump_if_nullish_peek, .jump_if_not_nullish_peek => {
                if (depth == 0 or block.successor_count != 2) return error.InvalidControlFlow;
                try builder.appendFrameState(.branch, @intCast(block_id), @intCast(origin), locals, stack[0..depth], handlers.items);
                const predicate = try builder.appendNode(.{ .id = undefined, .block = @intCast(block_id), .origin = @intCast(origin), .kind = .branch_predicate, .lhs = stack[depth - 1], .immediate = @backingInt(inst.op) });
                try builder.roots.append(allocator, predicate);
                const positive = inst.op == .jump_if_true_peek or inst.op == .jump_if_nullish_peek;
                try builder.branches.append(allocator, .{ .block = @intCast(block_id), .origin = @intCast(origin), .condition = predicate, .false_block = if (positive) block.successors[1] else block.successors[0], .true_block = if (positive) block.successors[0] else block.successors[1] });
            },
            .jump_if_false => {
                if (depth == 0) return error.InvalidControlFlow;
                try builder.appendFrameState(.branch, @intCast(block_id), @intCast(origin), locals, stack[0..depth], handlers.items);
                depth -= 1;
                try builder.roots.append(allocator, stack[depth]);
                if (block.successor_count != 2) return error.InvalidControlFlow;
                try builder.branches.append(allocator, .{
                    .block = @intCast(block_id),
                    .origin = @intCast(origin),
                    .condition = stack[depth],
                    .false_block = block.successors[0],
                    .true_block = block.successors[1],
                });
            },
            .ret => {
                if (depth == 0) return error.InvalidControlFlow;
                try builder.appendFrameState(.return_, @intCast(block_id), @intCast(origin), locals, stack[0..depth], handlers.items);
                depth -= 1;
                try builder.roots.append(allocator, stack[depth]);
                try builder.returns.append(allocator, .{
                    .block = @intCast(block_id),
                    .origin = @intCast(origin),
                    .value = stack[depth],
                });
            },
            .ret_undef => {
                try builder.appendFrameState(.return_, @intCast(block_id), @intCast(origin), locals, stack[0..depth], handlers.items);
                const result = try builder.internLeaf(0, @intCast(origin), .undefined, 0);
                try builder.roots.append(allocator, result);
                try builder.returns.append(allocator, .{
                    .block = @intCast(block_id),
                    .origin = @intCast(origin),
                    .value = result,
                });
            },
            .throw_op => {
                if (depth == 0) return error.InvalidControlFlow;
                // Preserve the pre-instruction state for uncaught throws and
                // any policy-driven side exit. With an active handler, also
                // publish the exact exceptional SSA edge after unwinding the
                // innermost record; guarded native lowering may follow it.
                try builder.appendFrameState(.throw_, @intCast(block_id), @intCast(origin), locals, stack[0..depth], handlers.items);
                try builder.appendExceptionalTarget(blocks, @intCast(block_id), @intCast(origin), handlers.items);
                depth -= 1;
                if (handlers.items.len != 0) {
                    const handler = handlers.items[handlers.items.len - 1];
                    if (handler.stack_depth > depth) return error.InvalidControlFlow;
                    const catches = handler.catch_ip != std.math.maxInt(u32);
                    const target_ip = if (catches) handler.catch_ip else handler.finally_ip;
                    if (target_ip == std.math.maxInt(u32)) return error.InvalidControlFlow;
                    const target = blockAtIp(blocks, target_ip) orelse return error.InvalidControlFlow;
                    const first_argument: u32 = @intCast(builder.edge_arguments.items.len);
                    try builder.edge_arguments.appendSlice(allocator, locals);
                    try builder.edge_arguments.appendSlice(allocator, stack[0..handler.stack_depth]);
                    try builder.edge_arguments.append(allocator, stack[depth]);
                    if (!catches) {
                        const completion = try builder.internLeaf(
                            @intCast(block_id),
                            @intCast(origin),
                            .constant,
                            RuntimeValue.num(1).rawBits(),
                        );
                        try builder.edge_arguments.append(allocator, completion);
                    }
                    try builder.edges.append(allocator, .{
                        .from = @intCast(block_id),
                        .to = target,
                        .first_argument = first_argument,
                        .argument_count = @intCast(builder.edge_arguments.items.len - first_argument),
                        .kind = if (catches) .catch_ else .finally_,
                    });
                }
            },
            .push_completion => {
                stack[depth] = try builder.internLeaf(@intCast(block_id), @intCast(origin), .undefined, 0);
                stack[depth + 1] = try builder.internLeaf(
                    @intCast(block_id),
                    @intCast(origin),
                    .constant,
                    RuntimeValue.num(@floatFromInt(inst.a)).rawBits(),
                );
                depth += 2;
            },
            .end_finally => {
                if (depth < 2) return error.InvalidControlFlow;
                try builder.appendFrameState(
                    .finally_dispatch,
                    @intCast(block_id),
                    @intCast(origin),
                    locals,
                    stack[0..depth],
                    handlers.items,
                );
                depth -= 2;
            },
            .abrupt_return => {
                if (depth == 0) return error.InvalidControlFlow;
                // The bytecode VM owns completion propagation through finally;
                // retain its input and handler stack and resume this opcode.
                try builder.appendFrameState(.abrupt_return, @intCast(block_id), @intCast(origin), locals, stack[0..depth], handlers.items);
                depth -= 1;
            },
            .abrupt_break, .abrupt_continue => {
                // The target is encoded in the bytecode. Preserve locals and
                // active finally records before canonical completion unwinding.
                try builder.appendFrameState(.abrupt_jump, @intCast(block_id), @intCast(origin), locals, stack[0..depth], handlers.items);
            },
            .push_handler => try handlers.append(allocator, .{
                .catch_ip = inst.a,
                .finally_ip = inst.b,
                .stack_depth = @intCast(depth),
                .environment_depth = env_state.env_depth,
                .class_strict_depth = env_state.class_strict_depth,
            }),
            .pop_handler => if (handlers.pop() == null) return error.InvalidControlFlow,
            else => {
                const kind = terminalFrameStateKind(inst.op) orelse unreachable;
                if (kind != .call and kind != .effect) unreachable;
                const effect = depthEffect(inst);
                const required: usize = @intCast(effect.required);
                if (depth < required) return error.InvalidControlFlow;
                // Interpreter-owned operations exit before observable work.
                // Preserve every input and active handler so calls, allocation,
                // environment access, iteration, and other effects execute once.
                try builder.appendFrameState(kind, @intCast(block_id), @intCast(origin), locals, stack[0..depth], handlers.items);
                try builder.appendExceptionalTarget(blocks, @intCast(block_id), @intCast(origin), handlers.items);
                if (inst.op == .enter_with) {
                    env_state.env_depth = std.math.add(u32, env_state.env_depth, 1) catch return error.InvalidControlFlow;
                } else if (inst.op == .exit_with) {
                    env_state.env_depth -|= 1;
                }
                depth -= @as(usize, @intCast(effect.removed));
                // Give every value this operation pushes an explicit opaque
                // node. Bumping `depth` alone left the slot holding whatever
                // the uninitialized stack buffer contained, and the next
                // consumer read it as a real input.
                for (0..effect.added) |_| {
                    stack[depth] = try builder.appendNode(.{
                        .id = undefined,
                        .block = @intCast(block_id),
                        .origin = @intCast(origin),
                        .kind = .interpreter_value,
                        .may_have_effect = true,
                    });
                    depth += 1;
                }
            },
        };

        if (block.end < chunk.code.items.len)
            try builder.appendContinuation(@intCast(block_id), block.end, locals, stack[0..depth], handlers.items, hasNativeContinuation(chunk.code.items[block.end - 1]));

        for (block.successors[0..block.successor_count]) |successor| {
            const first_argument: u32 = @intCast(builder.edge_arguments.items.len);
            try builder.edge_arguments.appendSlice(allocator, locals);
            try builder.edge_arguments.appendSlice(allocator, stack[0..depth]);
            try builder.edges.append(allocator, .{
                .from = @intCast(block_id),
                .to = successor,
                .first_argument = first_argument,
                .argument_count = @intCast(local_count + depth),
            });
        }
    }

    try optimizeValueGraph(chunk, &builder, blocks, entry_values, entry_starts, entry_counts, canonical, allocator);
    return compactValueGraph(&builder, entry_values, entry_starts, entry_counts, allocator);
}

fn isPureGvnBinary(kind: ValueKind) bool {
    return switch (kind) {
        .add, .sub, .mul, .div, .mod, .lt, .le, .gt, .ge, .eq, .neq, .eq_strict, .neq_strict => true,
        else => false,
    };
}

fn isLeafKind(kind: ValueKind) bool {
    return switch (kind) {
        .argument, .frame_slot, .constant, .undefined, .null, .true, .false => true,
        else => false,
    };
}

pub const max_safe_int: i64 = (1 << 53) - 1;
pub const min_safe_int: i64 = -max_safe_int;

pub const IntRange = struct {
    min: i64,
    max: i64,
    /// True when IEEE-754 `-0.0` is a possible runtime value (only meaningful
    /// when `min <= 0 and max >= 0`).
    may_be_neg_zero: bool = false,

    pub fn exact(v: i64, neg_zero: bool) IntRange {
        return .{ .min = v, .max = v, .may_be_neg_zero = neg_zero and v == 0 };
    }

    pub fn intersect(a: IntRange, b: IntRange) ?IntRange {
        const lo = @max(a.min, b.min);
        const hi = @min(a.max, b.max);
        if (lo > hi) return null;
        return .{
            .min = lo,
            .max = hi,
            .may_be_neg_zero = (a.may_be_neg_zero and b.may_be_neg_zero) and (lo <= 0 and hi >= 0),
        };
    }

    pub fn join(a: IntRange, b: IntRange) IntRange {
        const lo = @min(a.min, b.min);
        const hi = @max(a.max, b.max);
        return .{
            .min = lo,
            .max = hi,
            .may_be_neg_zero = (a.may_be_neg_zero or b.may_be_neg_zero) and (lo <= 0 and hi >= 0),
        };
    }
};

pub const ValueFact = union(enum) {
    unknown,
    /// Exact ECMAScript safe integer interval in `[-2^53+1, 2^53-1]` (guaranteed
    /// finite Number, never NaN).
    int_range: IntRange,
    /// Proven Number that is guaranteed non-NaN (finite non-integer or +/-Inf).
    number_non_nan,
    /// Proven Number (may be NaN).
    number_any,
    /// Proven Boolean (`?bool` is non-null when exact constant).
    boolean: ?bool,
    null_val,
    undefined_val,

    pub fn isProvenPrimitive(self: ValueFact) bool {
        return self != .unknown;
    }

    pub fn isNumber(self: ValueFact) bool {
        return switch (self) {
            .int_range, .number_non_nan, .number_any => true,
            else => false,
        };
    }

    pub fn isNonNaN(self: ValueFact) bool {
        return switch (self) {
            .int_range, .number_non_nan, .boolean, .null_val, .undefined_val => true,
            .number_any, .unknown => false,
        };
    }

    pub fn exactSafeInt(self: ValueFact) ?i64 {
        return switch (self) {
            .int_range => |r| if (r.min == r.max and !r.may_be_neg_zero) r.min else null,
            else => null,
        };
    }

    pub fn fromNode(node: ValueNode) ValueFact {
        return switch (node.kind) {
            .constant => blk: {
                const v = RuntimeValue.fromRawBits(node.immediate);
                break :blk switch (v.kind()) {
                    .number => num_blk: {
                        const f = v.asNum();
                        if (std.math.isNan(f)) break :num_blk .number_any;
                        const max_f: f64 = @floatFromInt(max_safe_int);
                        if (std.math.isFinite(f) and @trunc(f) == f and f >= -max_f and f <= max_f) {
                            const iv: i64 = @intFromFloat(f);
                            const is_neg_zero = @as(u64, @bitCast(f)) == @as(u64, @bitCast(@as(f64, -0.0)));
                            break :num_blk .{ .int_range = IntRange.exact(iv, is_neg_zero) };
                        }
                        break :num_blk .number_non_nan;
                    },
                    .boolean => .{ .boolean = v.asBool() },
                    .null => .null_val,
                    .undefined => .undefined_val,
                    else => .unknown,
                };
            },
            .true => .{ .boolean = true },
            .false => .{ .boolean = false },
            .null => .null_val,
            .undefined => .undefined_val,
            .lt, .le, .gt, .ge, .eq, .neq, .eq_strict, .neq_strict, .not, .in_op, .instance_of, .private_in => .{ .boolean = null },
            .add, .sub, .mul, .div, .mod => if (!node.may_have_effect) .number_any else .unknown,
            else => .unknown,
        };
    }

    pub fn join(a: ValueFact, b: ValueFact) ValueFact {
        return switch (a) {
            .unknown => .unknown,
            .int_range => |ra| switch (b) {
                .int_range => |rb| .{ .int_range = IntRange.join(ra, rb) },
                .number_non_nan => .number_non_nan,
                .number_any => .number_any,
                else => .unknown,
            },
            .number_non_nan => switch (b) {
                .int_range, .number_non_nan => .number_non_nan,
                .number_any => .number_any,
                else => .unknown,
            },
            .number_any => if (b.isNumber()) .number_any else .unknown,
            .boolean => |ba| switch (b) {
                .boolean => |bb| .{ .boolean = if (ba != null and bb != null and ba.? == bb.?) ba.? else null },
                else => .unknown,
            },
            .null_val => if (b == .null_val) .null_val else .unknown,
            .undefined_val => if (b == .undefined_val) .undefined_val else .unknown,
        };
    }

    pub fn refine(base: ValueFact, constraint: ValueFact) ValueFact {
        return switch (constraint) {
            .unknown => base,
            .int_range => |rc| switch (base) {
                .int_range => |rb| if (IntRange.intersect(rb, rc)) |inter|
                    .{ .int_range = inter }
                else
                    base,
                // Strict-equality constraint (`x === c`) proves `x` is in `rc` even
                // when `base` was `.unknown` or `.number_any`.
                else => .{ .int_range = rc },
            },
            else => if (base == .unknown) constraint else base,
        };
    }
};

pub fn transferBinaryFact(kind: ValueKind, fl: ValueFact, fr: ValueFact) ValueFact {
    switch (kind) {
        .lt, .le, .gt, .ge, .eq, .neq, .eq_strict, .neq_strict => return .{ .boolean = null },
        .add => {
            if (fl == .int_range and fr == .int_range) {
                const ra = fl.int_range;
                const rb = fr.int_range;
                const lo: i128 = @as(i128, ra.min) + @as(i128, rb.min);
                const hi: i128 = @as(i128, ra.max) + @as(i128, rb.max);
                if (lo >= min_safe_int and hi <= max_safe_int) {
                    const neg_zero = (lo <= 0 and hi >= 0) and ra.may_be_neg_zero and rb.may_be_neg_zero;
                    return .{ .int_range = .{ .min = @intCast(lo), .max = @intCast(hi), .may_be_neg_zero = neg_zero } };
                }
                return .number_non_nan;
            }
            if (fl.isNumber() and fr.isNumber()) return .number_any;
            return .unknown;
        },
        .sub => {
            if (fl == .int_range and fr == .int_range) {
                const ra = fl.int_range;
                const rb = fr.int_range;
                const lo: i128 = @as(i128, ra.min) - @as(i128, rb.max);
                const hi: i128 = @as(i128, ra.max) - @as(i128, rb.min);
                if (lo >= min_safe_int and hi <= max_safe_int) {
                    const neg_zero = (lo <= 0 and hi >= 0) and ra.may_be_neg_zero and (rb.min <= 0 and rb.max >= 0);
                    return .{ .int_range = .{ .min = @intCast(lo), .max = @intCast(hi), .may_be_neg_zero = neg_zero } };
                }
                return .number_non_nan;
            }
            if (fl != .unknown or fr != .unknown) return .number_any;
            return .unknown;
        },
        .mul => {
            if (fl == .int_range and fr == .int_range) {
                const ra = fl.int_range;
                const rb = fr.int_range;
                const c0: i128 = @as(i128, ra.min) * @as(i128, rb.min);
                const c1: i128 = @as(i128, ra.min) * @as(i128, rb.max);
                const c2: i128 = @as(i128, ra.max) * @as(i128, rb.min);
                const c3: i128 = @as(i128, ra.max) * @as(i128, rb.max);
                const lo = @min(@min(c0, c1), @min(c2, c3));
                const hi = @max(@max(c0, c1), @max(c2, c3));
                if (lo >= min_safe_int and hi <= max_safe_int) {
                    const a_has_zero = ra.min <= 0 and ra.max >= 0;
                    const b_has_zero = rb.min <= 0 and rb.max >= 0;
                    const neg_zero = (lo <= 0 and hi >= 0) and
                        (ra.may_be_neg_zero or rb.may_be_neg_zero or
                        (ra.min < 0 and b_has_zero) or (rb.min < 0 and a_has_zero));
                    return .{ .int_range = .{ .min = @intCast(lo), .max = @intCast(hi), .may_be_neg_zero = neg_zero } };
                }
                return .number_non_nan;
            }
            if (fl != .unknown or fr != .unknown) return .number_any;
            return .unknown;
        },
        .mod => {
            if (fl == .int_range and fr == .int_range) {
                const ra = fl.int_range;
                const rb = fr.int_range;
                if (rb.min > 0) {
                    const bound = rb.max - 1;
                    const lo: i64 = if (ra.min >= 0) 0 else @max(ra.min, -bound);
                    const hi: i64 = if (ra.max <= 0) 0 else @min(ra.max, bound);
                    const neg_zero = (lo <= 0 and hi >= 0) and (ra.min < 0 or ra.may_be_neg_zero);
                    return .{ .int_range = .{ .min = lo, .max = hi, .may_be_neg_zero = neg_zero } };
                }
            }
            if (fl != .unknown or fr != .unknown) return .number_any;
            return .unknown;
        },
        .div => return if (fl != .unknown or fr != .unknown) .number_any else .unknown,
        else => return .unknown,
    }
}

fn exactNumberForFact(node: ValueNode, fact: ValueFact) ?f64 {
    if (node.kind == .constant) {
        const v = RuntimeValue.fromRawBits(node.immediate);
        if (v.isNumber()) return v.asNum();
    }
    if (fact.exactSafeInt()) |iv| return @floatFromInt(iv);
    return null;
}

const FoldedLeaf = struct { kind: ValueKind, immediate: u64 };

fn foldBoolResult(v: bool) FoldedLeaf {
    return .{ .kind = if (v) .true else .false, .immediate = 0 };
}

/// Sound comparison/equality folding driven by safe-integer intervals,
/// reflexive non-NaN identity, and disjoint primitive types (#469 / #1223).
fn foldFactComparison(kind: ValueKind, norm_lhs: ValueId, norm_rhs: ValueId, fl: ValueFact, fr: ValueFact) ?FoldedLeaf {
    // 1. Safe-integer range comparisons (both operands guaranteed finite non-NaN Numbers).
    if (fl == .int_range and fr == .int_range) {
        const ra = fl.int_range;
        const rb = fr.int_range;
        switch (kind) {
            .lt => {
                if (ra.max < rb.min) return foldBoolResult(true);
                if (ra.min >= rb.max) return foldBoolResult(false);
            },
            .le => {
                if (ra.max <= rb.min) return foldBoolResult(true);
                if (ra.min > rb.max) return foldBoolResult(false);
            },
            .gt => {
                if (ra.min > rb.max) return foldBoolResult(true);
                if (ra.max <= rb.min) return foldBoolResult(false);
            },
            .ge => {
                if (ra.min >= rb.max) return foldBoolResult(true);
                if (ra.max < rb.min) return foldBoolResult(false);
            },
            .eq, .eq_strict => {
                if (ra.max < rb.min or ra.min > rb.max) return foldBoolResult(false);
                if (ra.min == ra.max and rb.min == rb.max and ra.min == rb.min) return foldBoolResult(true);
            },
            .neq, .neq_strict => {
                if (ra.max < rb.min or ra.min > rb.max) return foldBoolResult(true);
                if (ra.min == ra.max and rb.min == rb.max and ra.min == rb.min) return foldBoolResult(false);
            },
            else => {},
        }
    }

    // 2. Reflexive same-operand comparisons when proven non-NaN.
    // Note: `undefined` equals itself (`==`/`===`), but relational comparisons
    // convert `undefined` via ToNumber to `NaN` so `<`/`<=`/`>`/`>=` are false!
    if (norm_lhs == norm_rhs and fl.isNonNaN()) {
        if (fl == .undefined_val) {
            return switch (kind) {
                .eq, .eq_strict => foldBoolResult(true),
                .neq, .neq_strict, .lt, .le, .gt, .ge => foldBoolResult(false),
                else => null,
            };
        }
        return switch (kind) {
            .eq, .eq_strict, .le, .ge => foldBoolResult(true),
            .neq, .neq_strict, .lt, .gt => foldBoolResult(false),
            else => null,
        };
    }

    // 3. Exact boolean / null / undefined equalities and disjoint primitive types.
    switch (kind) {
        .eq_strict, .neq_strict => {
            const invert = kind == .neq_strict;
            if (fl == .boolean and fr == .boolean) {
                if (fl.boolean != null and fr.boolean != null) {
                    return foldBoolResult((fl.boolean.? == fr.boolean.?) != invert);
                }
                return null;
            }
            if ((fl == .null_val and fr == .null_val) or (fl == .undefined_val and fr == .undefined_val)) {
                return foldBoolResult(true != invert);
            }
            // Disjoint primitive types are never strictly equal.
            const fl_tag: u8 = if (fl.isNumber()) 1 else if (fl == .boolean) 2 else if (fl == .null_val) 3 else if (fl == .undefined_val) 4 else 0;
            const fr_tag: u8 = if (fr.isNumber()) 1 else if (fr == .boolean) 2 else if (fr == .null_val) 3 else if (fr == .undefined_val) 4 else 0;
            if (fl_tag != 0 and fr_tag != 0 and fl_tag != fr_tag) {
                return foldBoolResult(false != invert);
            }
        },
        .eq, .neq => {
            const invert = kind == .neq;
            if (fl == .boolean and fr == .boolean) {
                if (fl.boolean != null and fr.boolean != null) {
                    return foldBoolResult((fl.boolean.? == fr.boolean.?) != invert);
                }
                return null;
            }
            const fl_nullish = fl == .null_val or fl == .undefined_val;
            const fr_nullish = fr == .null_val or fr == .undefined_val;
            if (fl_nullish and fr_nullish) {
                // ECMA-262 7.2.13: null == undefined, null == null, undefined == undefined.
                return foldBoolResult(true != invert);
            }
            if ((fl_nullish and (fr.isNumber() or fr == .boolean)) or
                (fr_nullish and (fl.isNumber() or fl == .boolean)))
            {
                // null/undefined are never loosely equal to Numbers or Booleans.
                return foldBoolResult(false != invert);
            }
        },
        else => {},
    }
    return null;
}

/// Dominator-tree Global Value Numbering (GVN), cross-block constant/identity
/// folding, safe-integer range analysis with dominating branch narrowing, and
/// reflexive/disjoint-type comparison folding (#469 / #1221 / #1223).
fn optimizeValueGraph(
    chunk: *const bc.Chunk,
    builder: *GraphBuilder,
    blocks: []const Block,
    entry_values: []const ValueId,
    entry_starts: []const usize,
    entry_counts: []const usize,
    canonical: bool,
    allocator: std.mem.Allocator,
) std.mem.Allocator.Error!void {
    const n_blocks = blocks.len;
    if (n_blocks == 0 or builder.nodes.items.len == 0) return;

    const none = Block.none;
    const root: u32 = @intCast(n_blocks);
    const vcount = n_blocks + 1;

    // 1. Build CFG adjacency (edges + exceptional targets) for exact dominance.
    const Arc = struct { from: u32, to: u32 };
    var arcs: std.ArrayListUnmanaged(Arc) = .empty;
    defer arcs.deinit(allocator);
    for (builder.edges.items) |edge| {
        const from = if (edge.from == none) root else edge.from;
        try arcs.append(allocator, .{ .from = from, .to = edge.to });
    }
    for (builder.exceptional_targets.items) |t| {
        try arcs.append(allocator, .{ .from = t.block, .to = t.target });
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

    // Iterative DFS for RPO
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

    const DomHelper = struct {
        fn dominates(dom: []const u32, r: u32, a: u32, b: u32) bool {
            var cur = b;
            while (cur != r and cur != none) {
                if (cur == a) return true;
                cur = dom[cur];
            }
            return false;
        }
        fn sameLoopDominates(dom: []const u32, loop_hdr: []const bool, r: u32, a: u32, b: u32) bool {
            var cur = b;
            while (cur != r and cur != none) {
                if (cur == a) return true;
                // Never cross a loop-header boundary into a loop from outside it.
                if (loop_hdr[cur]) return false;
                cur = dom[cur];
            }
            return false;
        }
    };

    // 2. Identify loop headers (targets of backedges where target dominates source).
    const is_loop_header = try allocator.alloc(bool, n_blocks);
    defer allocator.free(is_loop_header);
    @memset(is_loop_header, false);
    for (arcs.items) |a| {
        if (a.from < n_blocks and a.to < n_blocks and DomHelper.dominates(idom, root, a.to, a.from)) {
            is_loop_header[a.to] = true;
        }
    }

    // 3. Identify single-predecessor trivial block_argument aliases (in non-loop-header blocks)
    //    so pure expressions in dominated branches see the same canonical SSA operand IDs.
    const incoming_edge_count = try allocator.alloc(u32, n_blocks);
    defer allocator.free(incoming_edge_count);
    @memset(incoming_edge_count, 0);
    const single_edge_index = try allocator.alloc(u32, n_blocks);
    defer allocator.free(single_edge_index);
    @memset(single_edge_index, none);
    for (builder.edges.items, 0..) |edge, ei| {
        incoming_edge_count[edge.to] += 1;
        single_edge_index[edge.to] = @intCast(ei);
    }
    for (builder.exceptional_targets.items) |t| {
        incoming_edge_count[t.target] +|= 2;
    }

    const n_nodes = builder.nodes.items.len;
    const phi_alias = try allocator.alloc(ValueId, n_nodes);
    defer allocator.free(phi_alias);
    for (0..n_nodes) |i| phi_alias[i] = @intCast(i);

    if (!canonical) {
        for (rpo.items[1..]) |b| {
            if (b >= n_blocks or is_loop_header[b] or incoming_edge_count[b] != 1) continue;
            const ei = single_edge_index[b];
            const edge = builder.edges.items[ei];
            if (edge.from == none) continue;
            const target_entry = entry_values[entry_starts[b] .. entry_starts[b] + entry_counts[b]];
            for (target_entry, 0..) |phi_id, slot| {
                const src = builder.edge_arguments.items[edge.first_argument + slot];
                const resolved = phi_alias[src];
                const rnode = builder.nodes.items[resolved];
                if (isLeafKind(rnode.kind) or
                    (rnode.block < n_blocks and DomHelper.sameLoopDominates(idom, is_loop_header, root, rnode.block, b)))
                {
                    if (phi_alias[phi_id] != resolved) {
                        phi_alias[phi_id] = resolved;
                        builder.stats.phi_aliases_resolved += 1;
                    }
                }
            }
        }
    }

    // 4. Collect non-runtime binary nodes per block and map each block's branch.
    const node_counts = try allocator.alloc(usize, n_blocks + 1);
    defer allocator.free(node_counts);
    @memset(node_counts, 0);
    for (builder.nodes.items) |node| {
        if (node.block < n_blocks and isPureGvnBinary(node.kind) and
            !chunk.optimizerBinaryRequiresRuntime(node.origin) and
            !binaryNeedsRuntimeOperands(builder.nodes.items, node.lhs, node.rhs))
        {
            node_counts[node.block + 1] += 1;
        }
    }
    for (1..n_blocks + 1) |i| node_counts[i] += node_counts[i - 1];
    const block_nodes = try allocator.alloc(ValueId, node_counts[n_blocks]);
    defer allocator.free(block_nodes);
    const nc = try allocator.dupe(usize, node_counts[0..n_blocks]);
    defer allocator.free(nc);
    for (builder.nodes.items) |node| {
        if (node.block < n_blocks and isPureGvnBinary(node.kind) and
            !chunk.optimizerBinaryRequiresRuntime(node.origin) and
            !binaryNeedsRuntimeOperands(builder.nodes.items, node.lhs, node.rhs))
        {
            block_nodes[nc[node.block]] = node.id;
            nc[node.block] += 1;
        }
    }

    const branch_by_block = try allocator.alloc(u32, n_blocks);
    defer allocator.free(branch_by_block);
    @memset(branch_by_block, none);
    for (builder.branches.items, 0..) |br, bi| {
        if (br.block < n_blocks) branch_by_block[br.block] = @intCast(bi);
    }

    const has_exceptional_in = try allocator.alloc(bool, n_blocks);
    defer allocator.free(has_exceptional_in);
    @memset(has_exceptional_in, false);
    for (builder.exceptional_targets.items) |t| {
        if (t.target < n_blocks) has_exceptional_in[t.target] = true;
    }

    // Index incoming normal edges per block for O(1) merge-block ValueFact joins.
    const in_edge_off = try allocator.alloc(usize, n_blocks + 1);
    defer allocator.free(in_edge_off);
    @memset(in_edge_off, 0);
    for (builder.edges.items) |edge| {
        if (edge.to < n_blocks) in_edge_off[edge.to + 1] += 1;
    }
    for (1..n_blocks + 1) |i| in_edge_off[i] += in_edge_off[i - 1];
    const in_edges = try allocator.alloc(u32, in_edge_off[n_blocks]);
    defer allocator.free(in_edges);
    const iec = try allocator.dupe(usize, in_edge_off[0..n_blocks]);
    defer allocator.free(iec);
    for (builder.edges.items, 0..) |edge, ei| {
        if (edge.to < n_blocks) {
            in_edges[iec[edge.to]] = @intCast(ei);
            iec[edge.to] += 1;
        }
    }

    const replace = try allocator.alloc(ValueId, n_nodes);
    defer allocator.free(replace);
    for (0..n_nodes) |i| replace[i] = @intCast(i);

    const facts = try allocator.alloc(ValueFact, n_nodes);
    defer allocator.free(facts);
    for (builder.nodes.items, 0..) |node, i| facts[i] = ValueFact.fromNode(node);

    const BlockRefinement = struct { val: ValueId, fact: ValueFact };
    const block_refinements = try allocator.alloc(?BlockRefinement, n_blocks);
    defer allocator.free(block_refinements);
    @memset(block_refinements, null);

    const FactHelper = struct {
        fn resolveRep(rep: []const ValueId, id: ValueId) ValueId {
            var cur = id;
            while (rep[cur] != cur) cur = rep[cur];
            return cur;
        }

        fn resolveCanon(rep: []const ValueId, alias: []const ValueId, id: ValueId) ValueId {
            return resolveRep(rep, alias[resolveRep(rep, id)]);
        }

        fn effectiveFact(
            base_facts: []const ValueFact,
            refs: []const ?BlockRefinement,
            dom: []const u32,
            loop_hdr: []const bool,
            r: u32,
            val: ValueId,
            blk: u32,
        ) ValueFact {
            var result = base_facts[val];
            var cur = blk;
            while (cur != r and cur != none) {
                if (refs[cur]) |ref| {
                    if (ref.val == val) result = ValueFact.refine(result, ref.fact);
                }
                if (loop_hdr[cur]) break;
                cur = dom[cur];
            }
            return result;
        }

        fn flipCmp(kind: ValueKind) ValueKind {
            return switch (kind) {
                .lt => .gt,
                .le => .ge,
                .gt => .lt,
                .ge => .le,
                else => kind,
            };
        }

        fn narrowIntRange(kind: ValueKind, is_true: bool, base: IntRange, c: i64) ?IntRange {
            const eff_kind: ValueKind = if (is_true) kind else switch (kind) {
                .lt => .ge,
                .le => .gt,
                .gt => .le,
                .ge => .lt,
                .eq, .eq_strict => .neq_strict,
                .neq, .neq_strict => .eq_strict,
                else => return null,
            };
            return switch (eff_kind) {
                .lt => if (c <= min_safe_int) null else IntRange.intersect(base, .{
                    .min = min_safe_int,
                    .max = c - 1,
                    .may_be_neg_zero = base.may_be_neg_zero,
                }),
                .le => IntRange.intersect(base, .{
                    .min = min_safe_int,
                    .max = c,
                    .may_be_neg_zero = base.may_be_neg_zero,
                }),
                .gt => if (c >= max_safe_int) null else IntRange.intersect(base, .{
                    .min = c + 1,
                    .max = max_safe_int,
                    .may_be_neg_zero = base.may_be_neg_zero,
                }),
                .ge => IntRange.intersect(base, .{
                    .min = c,
                    .max = max_safe_int,
                    .may_be_neg_zero = base.may_be_neg_zero,
                }),
                .eq, .eq_strict => IntRange.intersect(base, IntRange.exact(c, c == 0 and base.may_be_neg_zero)),
                .neq, .neq_strict => blk: {
                    if (c == base.min and c < max_safe_int) {
                        break :blk IntRange.intersect(base, .{
                            .min = c + 1,
                            .max = base.max,
                            .may_be_neg_zero = base.may_be_neg_zero,
                        });
                    }
                    if (c == base.max and c > min_safe_int) {
                        break :blk IntRange.intersect(base, .{
                            .min = base.min,
                            .max = c - 1,
                            .may_be_neg_zero = base.may_be_neg_zero,
                        });
                    }
                    break :blk null;
                },
                else => null,
            };
        }

        fn deriveBranchRefinement(
            nodes: []const ValueNode,
            rep: []const ValueId,
            alias: []const ValueId,
            base_facts: []const ValueFact,
            refs: []const ?BlockRefinement,
            dom: []const u32,
            loop_hdr: []const bool,
            r: u32,
            br: BranchValue,
            target_blk: u32,
        ) ?BlockRefinement {
            if (br.true_block == br.false_block) return null;
            const is_true = if (target_blk == br.true_block)
                true
            else if (target_blk == br.false_block)
                false
            else
                return null;
            const cond_id = resolveCanon(rep, alias, br.condition);
            const cond_node = nodes[cond_id];
            switch (cond_node.kind) {
                .lt, .le, .gt, .ge, .eq, .neq, .eq_strict, .neq_strict => {},
                else => return null,
            }
            const cl = resolveCanon(rep, alias, cond_node.lhs);
            const cr = resolveCanon(rep, alias, cond_node.rhs);
            const fl = effectiveFact(base_facts, refs, dom, loop_hdr, r, cl, br.block);
            const fr = effectiveFact(base_facts, refs, dom, loop_hdr, r, cr, br.block);

            const Side = struct { v: ValueId, vf: ValueFact, cf: ValueFact, op: ValueKind };
            const sides = [2]Side{
                .{ .v = cl, .vf = fl, .cf = fr, .op = cond_node.kind },
                .{ .v = cr, .vf = fr, .cf = fl, .op = flipCmp(cond_node.kind) },
            };
            for (sides) |s| {
                if (s.cf != .int_range or s.cf.int_range.min != s.cf.int_range.max) continue;
                const c = s.cf.int_range.min;
                // Strict equality (`x === c` on true arm, or `x !== c` on false arm)
                // proves `x` is Number `c` even when `x` was previously unknown.
                if ((s.op == .eq_strict and is_true) or (s.op == .neq_strict and !is_true)) {
                    const refined = if (s.vf == .int_range)
                        (IntRange.intersect(s.vf.int_range, IntRange.exact(c, c == 0 and s.vf.int_range.may_be_neg_zero)) orelse
                            IntRange.exact(c, c == 0))
                    else
                        IntRange.exact(c, c == 0);
                    return .{ .val = s.v, .fact = .{ .int_range = refined } };
                }
                if (s.vf == .int_range) {
                    if (narrowIntRange(s.op, is_true, s.vf.int_range, c)) |narrowed| {
                        return .{ .val = s.v, .fact = .{ .int_range = narrowed } };
                    }
                }
            }
            return null;
        }
    };

    const GvnKey = struct { block: u32, kind: ValueKind, lhs: ValueId, rhs: ValueId };
    var gvn_table = std.AutoHashMapUnmanaged(GvnKey, ValueId).empty;
    defer gvn_table.deinit(allocator);
    // Pre-index `(block, origin)` sites owning FrameState or ExceptionalTarget
    // metadata so the per-node fold loop checks in O(1) instead of O(N*(F+E)).
    var effect_metadata_sites = std.AutoHashMapUnmanaged(u64, void).empty;
    defer effect_metadata_sites.deinit(allocator);
    if (rpo.items.len > 1) {
        try effect_metadata_sites.ensureTotalCapacity(allocator, @intCast(builder.frame_states.items.len + builder.exceptional_targets.items.len));
        for (builder.frame_states.items) |state| {
            effect_metadata_sites.putAssumeCapacity((@as(u64, state.block) << 32) | state.origin, {});
        }
        for (builder.exceptional_targets.items) |target| {
            effect_metadata_sites.putAssumeCapacity((@as(u64, target.block) << 32) | target.origin, {});
        }
    }
    var any_replaced = false;

    for (rpo.items[1..]) |b| {
        if (b >= n_blocks) continue;

        // 4a. Derive dominating branch refinement for single-predecessor blocks.
        if (!is_loop_header[b] and incoming_edge_count[b] == 1 and single_edge_index[b] != none) {
            const edge = builder.edges.items[single_edge_index[b]];
            if (edge.from != none and edge.from < n_blocks and branch_by_block[edge.from] != none) {
                const br = builder.branches.items[branch_by_block[edge.from]];
                block_refinements[b] = FactHelper.deriveBranchRefinement(
                    builder.nodes.items,
                    replace,
                    phi_alias,
                    facts,
                    block_refinements,
                    idom,
                    is_loop_header,
                    root,
                    br,
                    b,
                );
            }
        }

        // 4b. Propagate ValueFacts into this block's `block_argument`s.
        if (!has_exceptional_in[b] and in_edge_off[b + 1] > in_edge_off[b]) {
            const target_entry = entry_values[entry_starts[b] .. entry_starts[b] + entry_counts[b]];
            const edges_to_b = in_edges[in_edge_off[b]..in_edge_off[b + 1]];
            if (!is_loop_header[b] and incoming_edge_count[b] == 1) {
                const edge = builder.edges.items[single_edge_index[b]];
                if (edge.from != none) {
                    for (target_entry, 0..) |phi_id, slot| {
                        const src = builder.edge_arguments.items[edge.first_argument + slot];
                        const canon_src = FactHelper.resolveCanon(replace, phi_alias, src);
                        facts[phi_id] = FactHelper.effectiveFact(facts, block_refinements, idom, is_loop_header, root, canon_src, b);
                    }
                }
            } else if (!is_loop_header[b]) {
                var all_preceding = true;
                for (edges_to_b) |ei| {
                    const edge = builder.edges.items[ei];
                    if (edge.from == none or edge.from >= n_blocks or rank[edge.from] >= rank[b]) {
                        all_preceding = false;
                        break;
                    }
                }
                if (all_preceding) {
                    for (target_entry, 0..) |phi_id, slot| {
                        var joined: ?ValueFact = null;
                        for (edges_to_b) |ei| {
                            const edge = builder.edges.items[ei];
                            const src = builder.edge_arguments.items[edge.first_argument + slot];
                            const canon_src = FactHelper.resolveCanon(replace, phi_alias, src);
                            const f = FactHelper.effectiveFact(facts, block_refinements, idom, is_loop_header, root, canon_src, edge.from);
                            joined = if (joined) |acc| ValueFact.join(acc, f) else f;
                        }
                        if (joined) |j| facts[phi_id] = j;
                    }
                }
            } else {
                // Loop header: propagate facts for loop-invariant block arguments
                // whose backedges pass the header block_argument itself.
                for (target_entry, 0..) |phi_id, slot| {
                    var invariant = true;
                    var joined: ?ValueFact = null;
                    for (edges_to_b) |ei| {
                        const edge = builder.edges.items[ei];
                        const src = builder.edge_arguments.items[edge.first_argument + slot];
                        if (edge.from != none and edge.from < n_blocks and rank[edge.from] >= rank[b]) {
                            if (FactHelper.resolveCanon(replace, phi_alias, src) != phi_id) {
                                invariant = false;
                                break;
                            }
                        } else if (edge.from != none and edge.from < n_blocks) {
                            const canon_src = FactHelper.resolveCanon(replace, phi_alias, src);
                            const f = FactHelper.effectiveFact(facts, block_refinements, idom, is_loop_header, root, canon_src, edge.from);
                            joined = if (joined) |acc| ValueFact.join(acc, f) else f;
                        } else {
                            invariant = false;
                            break;
                        }
                    }
                    if (invariant) {
                        if (joined) |j| facts[phi_id] = j;
                    }
                }
            }
        }

        // 4c. Constant folding, range/type/reflexive comparison folding,
        //     algebraic identity simplification, and dominator-tree GVN.
        for (block_nodes[node_counts[b]..node_counts[b + 1]]) |id| {
            const node = builder.nodes.items[id];
            const norm_lhs = FactHelper.resolveCanon(replace, phi_alias, node.lhs);
            const norm_rhs = FactHelper.resolveCanon(replace, phi_alias, node.rhs);
            const ln = builder.nodes.items[norm_lhs];
            const rn = builder.nodes.items[norm_rhs];
            const fl = FactHelper.effectiveFact(facts, block_refinements, idom, is_loop_header, root, norm_lhs, b);
            const fr = FactHelper.effectiveFact(facts, block_refinements, idom, is_loop_header, root, norm_rhs, b);

            const applyFold = struct {
                fn run(
                    bld: *GraphBuilder,
                    alloc: std.mem.Allocator,
                    rep: []ValueId,
                    f_arr: []ValueFact,
                    any_rep: *bool,
                    target_id: ValueId,
                    origin: u32,
                    folded: FoldedLeaf,
                ) std.mem.Allocator.Error!void {
                    const key: GraphBuilder.LeafKey = .{ .kind = folded.kind, .immediate = folded.immediate };
                    if (bld.leaf_map.get(key)) |existing_leaf| {
                        if (existing_leaf < target_id) {
                            rep[target_id] = existing_leaf;
                            f_arr[target_id] = f_arr[existing_leaf];
                            any_rep.* = true;
                            return;
                        }
                    }
                    bld.nodes.items[target_id] = .{
                        .id = target_id,
                        .block = Block.none,
                        .origin = origin,
                        .kind = folded.kind,
                        .lhs = ValueNode.none,
                        .rhs = ValueNode.none,
                        .third = ValueNode.none,
                        .immediate = folded.immediate,
                        .may_have_effect = false,
                    };
                    f_arr[target_id] = ValueFact.fromNode(bld.nodes.items[target_id]);
                    try bld.leaf_map.put(alloc, key, target_id);
                }
            }.run;

            // Check whether `(node.block, node.origin)` owns attached effect
            // metadata (`FrameState` / `ExceptionalTarget`). Nodes built with
            // `.block_argument` operands before single-predecessor phi folding
            // may carry `may_have_effect = true` even when no effect metadata
            // exists and normalized operands are proven safe primitives (#170).
            const has_effect_metadata = effect_metadata_sites.contains((@as(u64, node.block) << 32) | node.origin);

            // (1) Cross-block exact constant folding (only when the node has no
            //     attached FrameState / ExceptionalTarget, #170).
            if (!has_effect_metadata) {
                if (exactNumberForFact(ln, fl)) |a_num| {
                    if (exactNumberForFact(rn, fr)) |b_num| {
                        if (GraphBuilder.foldNumericBinary(node.kind, a_num, b_num)) |folded| {
                            try applyFold(builder, allocator, replace, facts, &any_replaced, id, node.origin, .{
                                .kind = folded.kind,
                                .immediate = folded.immediate,
                            });
                            builder.stats.constants_folded += 1;
                            continue;
                        }
                    }
                }
            }

            // (2) Safe-integer range transfer & exact-point fold (e.g., `(-0.0) + 1 => 1`).
            const out_fact = transferBinaryFact(node.kind, fl, fr);
            facts[id] = out_fact;
            if (!has_effect_metadata and fl.isProvenPrimitive() and fr.isProvenPrimitive()) {
                if (out_fact.exactSafeInt()) |exact_iv| {
                    try applyFold(builder, allocator, replace, facts, &any_replaced, id, node.origin, .{
                        .kind = .constant,
                        .immediate = RuntimeValue.num(@floatFromInt(exact_iv)).rawBits(),
                    });
                    builder.stats.constants_folded += 1;
                    continue;
                }
                if (foldFactComparison(node.kind, norm_lhs, norm_rhs, fl, fr)) |folded| {
                    try applyFold(builder, allocator, replace, facts, &any_replaced, id, node.origin, folded);
                    builder.stats.range_comparisons_folded += 1;
                    continue;
                }
            }

            // (3) Cross-block bit-exact algebraic identity simplification & GVN
            //     (gated on `!has_effect_metadata` so FrameStates and
            //     ExceptionalTargets never become dangling, while allowing
            //     pure binary expressions whose operands became safe primitives
            //     after single-predecessor phi normalization, #170).
            if (!has_effect_metadata and
                knownSafePrimitive(builder.nodes.items, norm_lhs) and
                knownSafePrimitive(builder.nodes.items, norm_rhs))
            {
                if (GraphBuilder.simplifyNumericIdentity(builder.nodes.items, node.kind, norm_lhs, norm_rhs, ln, rn)) |ident_id| {
                    const ident_node = builder.nodes.items[ident_id];
                    const can_reuse = ident_id < id and
                        !(canonical and (ident_node.kind == .frame_slot or ident_node.kind == .block_argument)) and
                        (isLeafKind(ident_node.kind) or
                        (ident_node.block < n_blocks and DomHelper.sameLoopDominates(idom, is_loop_header, root, ident_node.block, b)));
                    if (can_reuse) {
                        replace[id] = ident_id;
                        facts[id] = facts[ident_id];
                        any_replaced = true;
                        builder.stats.identities_simplified += 1;
                        continue;
                    }
                }

                // (4) Dominator-tree GVN within the same loop region.
                const commutative = switch (node.kind) {
                    .mul, .eq, .neq, .eq_strict, .neq_strict => true,
                    .add => GraphBuilder.isKnownNumeric(builder.nodes.items, ln) and GraphBuilder.isKnownNumeric(builder.nodes.items, rn),
                    else => false,
                };
                const k_lhs = if (commutative and norm_lhs > norm_rhs) norm_rhs else norm_lhs;
                const k_rhs = if (commutative and norm_lhs > norm_rhs) norm_lhs else norm_rhs;

                var found: ?ValueId = null;
                var cur = b;
                while (cur != root and cur != none) {
                    if (gvn_table.get(.{ .block = cur, .kind = node.kind, .lhs = k_lhs, .rhs = k_rhs })) |existing| {
                        if (existing < id) {
                            found = existing;
                            break;
                        }
                    }
                    if (is_loop_header[cur]) break;
                    cur = idom[cur];
                }
                if (found) |dom_id| {
                    replace[id] = dom_id;
                    facts[id] = facts[dom_id];
                    any_replaced = true;
                    builder.stats.gvn_eliminated += 1;
                } else {
                    try gvn_table.put(allocator, .{ .block = b, .kind = node.kind, .lhs = k_lhs, .rhs = k_rhs }, id);
                }
            }
        }
    }

    if (!any_replaced) return;

    // 5. Rewrite all uses of replaced pure binary nodes (flattening multi-hop chains).
    for (builder.nodes.items) |*node| {
        if (node.lhs != ValueNode.none) node.lhs = FactHelper.resolveRep(replace, node.lhs);
        if (node.rhs != ValueNode.none) node.rhs = FactHelper.resolveRep(replace, node.rhs);
        if (node.third != ValueNode.none) node.third = FactHelper.resolveRep(replace, node.third);
    }
    for (builder.edge_arguments.items) |*arg| arg.* = FactHelper.resolveRep(replace, arg.*);
    for (builder.returns.items) |*ret| ret.value = FactHelper.resolveRep(replace, ret.value);
    for (builder.branches.items) |*br| br.condition = FactHelper.resolveRep(replace, br.condition);
    for (builder.frame_state_values.items) |*v| v.* = FactHelper.resolveRep(replace, v.*);
    for (builder.roots.items) |*r| r.* = FactHelper.resolveRep(replace, r.*);
}

fn compactValueGraph(
    builder: *GraphBuilder,
    entry_values: []const ValueId,
    entry_starts: []const usize,
    entry_counts: []const usize,
    allocator: std.mem.Allocator,
) std.mem.Allocator.Error!ValueGraph {
    const live = try allocator.alloc(bool, builder.nodes.items.len);
    defer allocator.free(live);
    @memset(live, false);
    var queue: std.ArrayListUnmanaged(ValueId) = .empty;
    defer queue.deinit(allocator);
    try queue.appendSlice(allocator, builder.roots.items);
    var index: usize = 0;
    while (index < queue.items.len) : (index += 1) {
        const id = queue.items[index];
        if (live[id]) continue;
        live[id] = true;
        const node = builder.nodes.items[id];
        if (node.lhs != ValueNode.none) try queue.append(allocator, node.lhs);
        if (node.rhs != ValueNode.none) try queue.append(allocator, node.rhs);
        if (node.third != ValueNode.none) try queue.append(allocator, node.third);
        if (node.kind == .block_argument) {
            const slot: usize = @intCast(node.immediate);
            for (builder.edges.items) |edge| {
                if (edge.to != node.block or slot >= edge.argument_count) continue;
                try queue.append(allocator, builder.edge_arguments.items[edge.first_argument + slot]);
            }
        }
    }

    const remap = try allocator.alloc(ValueId, builder.nodes.items.len);
    defer allocator.free(remap);
    @memset(remap, ValueNode.none);
    var node_count: usize = 0;
    for (live, 0..) |is_live, old_id| if (is_live) {
        remap[old_id] = @intCast(node_count);
        node_count += 1;
    };
    const nodes = try allocator.alloc(ValueNode, node_count);
    errdefer allocator.free(nodes);
    var next_node: usize = 0;
    for (builder.nodes.items, 0..) |old, old_id| {
        if (!live[old_id]) continue;
        var node = old;
        node.id = remap[old_id];
        if (node.lhs != ValueNode.none) node.lhs = remap[node.lhs];
        if (node.rhs != ValueNode.none) node.rhs = remap[node.rhs];
        if (node.third != ValueNode.none) node.third = remap[node.third];
        nodes[next_node] = node;
        next_node += 1;
    }

    var edges: std.ArrayListUnmanaged(Edge) = .empty;
    errdefer edges.deinit(allocator);
    var edge_arguments: std.ArrayListUnmanaged(ValueId) = .empty;
    errdefer edge_arguments.deinit(allocator);
    for (builder.edges.items) |old_edge| {
        const first_argument: u32 = @intCast(edge_arguments.items.len);
        const target_entry = entry_values[entry_starts[old_edge.to] .. entry_starts[old_edge.to] + entry_counts[old_edge.to]];
        for (target_entry, 0..) |target_value, slot| {
            if (!live[target_value]) continue;
            const source = builder.edge_arguments.items[old_edge.first_argument + slot];
            try edge_arguments.append(allocator, remap[source]);
        }
        try edges.append(allocator, .{
            .from = old_edge.from,
            .to = old_edge.to,
            .first_argument = first_argument,
            .argument_count = @intCast(edge_arguments.items.len - first_argument),
            .kind = old_edge.kind,
        });
    }

    const owned_edges = try edges.toOwnedSlice(allocator);
    errdefer allocator.free(owned_edges);
    const owned_edge_arguments = try edge_arguments.toOwnedSlice(allocator);
    errdefer allocator.free(owned_edge_arguments);
    const returns = try allocator.alloc(ReturnValue, builder.returns.items.len);
    errdefer allocator.free(returns);
    for (builder.returns.items, returns) |old, *ret| ret.* = .{
        .block = old.block,
        .origin = old.origin,
        .value = remap[old.value],
    };
    const branches = try allocator.alloc(BranchValue, builder.branches.items.len);
    errdefer allocator.free(branches);
    for (builder.branches.items, branches) |old, *branch| branch.* = .{
        .block = old.block,
        .origin = old.origin,
        .condition = remap[old.condition],
        .false_block = old.false_block,
        .true_block = old.true_block,
    };
    const frame_states = try allocator.dupe(FrameState, builder.frame_states.items);
    errdefer allocator.free(frame_states);
    const frame_state_values = try allocator.alloc(ValueId, builder.frame_state_values.items.len);
    errdefer allocator.free(frame_state_values);
    for (builder.frame_state_values.items, frame_state_values) |old, *value| value.* = remap[old];
    const handler_states = try allocator.dupe(HandlerState, builder.handler_states.items);
    errdefer allocator.free(handler_states);
    const exceptional_targets = try allocator.dupe(ExceptionalTarget, builder.exceptional_targets.items);
    errdefer allocator.free(exceptional_targets);
    const edge_states = try allocator.alloc(EdgeState, owned_edges.len);
    errdefer allocator.free(edge_states);
    for (owned_edges, edge_states) |edge, *state| {
        var entry_state: ?FrameState = null;
        for (frame_states) |candidate| if (candidate.kind == .block_entry and candidate.block == edge.to) {
            std.debug.assert(entry_state == null);
            entry_state = candidate;
        };
        const target = entry_state.?;
        std.debug.assert(target.local_count + target.stack_count == edge.argument_count);
        state.* = .{
            .from = edge.from,
            .to = edge.to,
            .origin = target.origin,
            .first_value = edge.first_argument,
            .local_count = target.local_count,
            .stack_count = target.stack_count,
            .first_handler = target.first_handler,
            .handler_count = target.handler_count,
        };
    }
    var stats = builder.stats;
    stats.dead_nodes_eliminated = @intCast(builder.nodes.items.len - node_count);
    return .{
        .allocator = allocator,
        .nodes = nodes,
        .edges = owned_edges,
        .edge_arguments = owned_edge_arguments,
        .returns = returns,
        .branches = branches,
        .frame_states = frame_states,
        .frame_state_values = frame_state_values,
        .handler_states = handler_states,
        .edge_states = edge_states,
        .exceptional_targets = exceptional_targets,
        .optimization_stats = stats,
    };
}

fn addSuccessor(block: *Block, successor: u32) void {
    for (block.successors[0..block.successor_count]) |existing| if (existing == successor) return;
    std.debug.assert(block.successor_count < block.successors.len);
    block.successors[block.successor_count] = successor;
    block.successor_count += 1;
}

fn supports(op: bc.Op) bool {
    if (terminalFrameStateKind(op) != null) return true;
    return switch (op) {
        .load_const,
        .load_undefined,
        .load_null,
        .load_true,
        .load_false,
        .pop,
        .dup,
        .swap,
        .load_local,
        .store_local,
        .load_local_mapped,
        .store_local_mapped,
        .load_local_lexical,
        .store_local_lexical,
        .init_local_lexical,
        .make_closure,
        .add,
        .sub,
        .mul,
        .div,
        .mod,
        .lt,
        .le,
        .gt,
        .ge,
        .eq,
        .neq,
        .eq_strict,
        .neq_strict,
        .jump,
        .jump_if_false,
        .jump_if_true_peek,
        .jump_if_false_peek,
        .jump_if_nullish_peek,
        .jump_if_not_nullish_peek,

        .ret,
        .ret_undef,
        .push_handler,
        .pop_handler,
        .push_completion,
        .to_numeric,
        .neg,
        .pos,
        .not,
        .typeof_op,
        .void_op,
        .inc,
        .dec,
        .bit_not,
        .to_string,
        .to_property_key,
        .load_var,
        .load_this,
        .load_new_target,
        .load_var_or_undef,
        .store_var,
        .def_var,
        .def_lex,
        .init_declarations,
        .copy_annex_b,
        .resolve_binding_ref,
        .load_binding_ref,
        .clear_binding_ref,
        .store_binding_ref,

        .load_upval,
        .load_upval_mapped,
        .load_upval_lexical,
        .store_upval,
        .store_upval_mapped,
        .store_upval_lexical,
        .get_prop,
        .get_index,
        .set_prop,
        .set_index,
        .pow,
        .bit_and,
        .bit_or,
        .bit_xor,
        .shl,
        .shr,
        .ushr,
        .in_op,
        .instance_of,
        .private_in,
        .call,
        .call_eval,
        .call_method,
        .call_spread,
        .call_eval_spread,
        .call_with_this_spread,
        .tail_call_spread,
        .tail_call_with_this_spread,
        .call_with_this,
        .new_call,
        .new_spread,
        .new_object,
        .new_array,
        .init_prop,
        .init_proto,
        .init_prop_computed,
        .init_spread,
        .init_getter,
        .init_setter,
        .array_append,
        .array_spread,
        .array_append_hole,
        .iter_of,
        .assert_iter_result,
        .iter_close,
        .iter_close_completion,
        .enum_keys,
        .enum_next,
        .enum_end_completion,
        .enter_block,
        .exit_block,
        .prepare_class_heritage,
        .prepare_class_private_environment,
        .eval_class,
        .iter_of_record,
        .iter_step,
        .iter_materialize,
        => true,
        else => false,
    };
}

test "optimizer control-flow plans are deterministic" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var chunk = bc.Chunk.init(a);
    chunk.param_count = 1;
    chunk.local_count = 1;
    _ = try chunk.addConst(RuntimeValue.num(1));
    _ = try chunk.addConst(RuntimeValue.num(2));
    _ = try chunk.emit(.load_local, 0);
    _ = try chunk.emit(.load_const, 0);
    _ = try chunk.emit(.lt, 0);
    _ = try chunk.emit(.jump_if_false, 8);
    _ = try chunk.emit(.load_local, 0);
    _ = try chunk.emit(.load_const, 1);
    _ = try chunk.emit(.add, 0);
    _ = try chunk.emit(.ret, 0);
    _ = try chunk.emit(.ret_undef, 0);

    var first = try build(&chunk, std.testing.allocator);
    defer first.deinit();
    var second = try build(&chunk, std.testing.allocator);
    defer second.deinit();
    const first_dump = try first.dump(std.testing.allocator);
    defer std.testing.allocator.free(first_dump);
    const second_dump = try second.dump(std.testing.allocator);
    defer std.testing.allocator.free(second_dump);

    try std.testing.expectEqualStrings(first_dump, second_dump);
    try std.testing.expectEqual(@as(usize, 3), first.blocks.len);
    try std.testing.expectEqualSlices(u32, &.{ 2, 1 }, first.blocks[0].successors[0..2]);
    try std.testing.expect(std.mem.indexOf(u8, first_dump, "block 0 [0,4) -> 2,1") != null);
    try std.testing.expect(std.mem.indexOf(u8, first_dump, "%3 @3 jump_if_false 8 0") != null);
    try std.testing.expect(std.mem.indexOf(u8, first_dump, "block_argument") != null);
    try std.testing.expect(std.mem.indexOf(u8, first_dump, "edge entry -> b0") != null);
    try std.testing.expectEqual(@as(usize, 1), first.graph.branches.len);
    try std.testing.expect(std.mem.indexOf(u8, first_dump, "branch b0 @3") != null);
    try std.testing.expectEqual(@as(usize, 6), first.graph.frame_states.len);
    try std.testing.expectEqual(first.graph.edges.len, first.graph.edge_states.len);
    try std.testing.expect(std.mem.indexOf(u8, first_dump, "state branch b0 @3 locals=1 stack=1") != null);
    try std.testing.expect(std.mem.indexOf(u8, first_dump, "state edge entry -> b0 @0") != null);
    for (first.graph.frame_state_values) |value| try std.testing.expect(value < first.graph.nodes.len);
}

test "optimizer retains activation-initialized arguments in canonical storage" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chunk = bc.Chunk.init(arena.allocator());
    chunk.local_count = 1;
    chunk.arguments_slot = 0;
    _ = try chunk.emit(.load_local, 0);
    _ = try chunk.emit(.ret, 0);

    var plan = try build(&chunk, std.testing.allocator);
    defer plan.deinit();
    try std.testing.expect(plan.graph.canonical_locals);
    var found = false;
    for (plan.graph.nodes) |node| if (node.kind == .frame_slot and node.immediate == 0) {
        found = true;
    };
    try std.testing.expect(found);
    try plan.verify(.function);
}

test "optimizer SSA block arguments close loop backedges" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var chunk = bc.Chunk.init(a);
    chunk.param_count = 1;
    chunk.local_count = 2;
    const zero = try chunk.addConst(RuntimeValue.num(0));
    const one = try chunk.addConst(RuntimeValue.num(1));
    _ = try chunk.emit(.load_const, zero);
    _ = try chunk.emit(.store_local, 1);
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.jump, 4);
    _ = try chunk.emit(.load_local, 1);
    _ = try chunk.emit(.load_local, 0);
    _ = try chunk.emit(.lt, 0);
    _ = try chunk.emit(.jump_if_false, 14);
    _ = try chunk.emit(.load_local, 1);
    _ = try chunk.emit(.load_const, one);
    _ = try chunk.emit(.add, 0);
    _ = try chunk.emit(.store_local, 1);
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.jump, 4);
    _ = try chunk.emit(.load_local, 1);
    _ = try chunk.emit(.ret, 0);

    var plan = try build(&chunk, std.testing.allocator);
    defer plan.deinit();
    const dump = try plan.dump(std.testing.allocator);
    defer std.testing.allocator.free(dump);

    try std.testing.expectEqual(@as(usize, 4), plan.blocks.len);
    try std.testing.expectEqual(@as(usize, 5), plan.graph.edges.len);
    try std.testing.expectEqual(plan.graph.edges.len, plan.graph.edge_states.len);
    try std.testing.expect(std.mem.indexOf(u8, dump, "edge b2 -> b1") != null);
    try std.testing.expect(std.mem.indexOf(u8, dump, "state edge b0 -> b1 @4") != null);
    try std.testing.expect(std.mem.indexOf(u8, dump, "state edge b2 -> b1 @4") != null);
    try std.testing.expect(std.mem.indexOf(u8, dump, "block_argument") != null);

    var preheader: ?EdgeState = null;
    var backedge: ?EdgeState = null;
    for (plan.graph.edge_states) |state| {
        if (state.from == 0 and state.to == 1) preheader = state;
        if (state.from == 2 and state.to == 1) backedge = state;
    }
    const preheader_state = preheader.?;
    const backedge_state = backedge.?;
    try std.testing.expectEqual(preheader_state.local_count, backedge_state.local_count);
    try std.testing.expectEqual(preheader_state.stack_count, backedge_state.stack_count);
    const count: usize = preheader_state.local_count + preheader_state.stack_count;
    const preheader_values = plan.graph.edge_arguments[preheader_state.first_value .. preheader_state.first_value + count];
    const backedge_values = plan.graph.edge_arguments[backedge_state.first_value .. backedge_state.first_value + count];
    try std.testing.expect(!std.mem.eql(ValueId, preheader_values, backedge_values));
    try std.testing.expect(preheader_values[1] != backedge_values[1]);
}

test "optimizer frame states preserve active normal-flow handlers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chunk = bc.Chunk.init(arena.allocator());
    chunk.param_count = 1;
    chunk.local_count = 1;
    const zero = try chunk.addConst(RuntimeValue.num(0));
    const eleven = try chunk.addConst(RuntimeValue.num(11));
    const dummy = try chunk.addConst(RuntimeValue.num(1));
    const twenty_two = try chunk.addConst(RuntimeValue.num(22));
    const ninety_nine = try chunk.addConst(RuntimeValue.num(99));
    _ = try chunk.emitAB(.push_handler, 13, std.math.maxInt(u32));
    _ = try chunk.emit(.load_local, 0);
    _ = try chunk.emit(.load_const, zero);
    _ = try chunk.emit(.lt, 0);
    _ = try chunk.emit(.jump_if_false, 8);
    _ = try chunk.emit(.pop_handler, 0);
    _ = try chunk.emit(.load_const, eleven);
    _ = try chunk.emit(.ret, 0);
    _ = try chunk.emit(.pop_handler, 0);
    _ = try chunk.emit(.load_const, dummy);
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.load_const, twenty_two);
    _ = try chunk.emit(.ret, 0);
    _ = try chunk.emit(.load_const, ninety_nine);
    _ = try chunk.emit(.ret, 0);

    var plan = try build(&chunk, std.testing.allocator);
    defer plan.deinit();
    var active_entries: usize = 0;
    for (plan.graph.frame_states) |state| {
        if (state.kind == .branch or (state.kind == .block_entry and state.block != 0)) {
            try std.testing.expectEqual(@as(u32, 1), state.handler_count);
            const handler = plan.graph.handler_states[state.first_handler];
            try std.testing.expectEqual(@as(u32, 13), handler.catch_ip);
            try std.testing.expectEqual(std.math.maxInt(u32), handler.finally_ip);
            try std.testing.expectEqual(@as(u32, 0), handler.stack_depth);
            active_entries += 1;
        } else {
            try std.testing.expectEqual(@as(u32, 0), state.handler_count);
        }
    }
    try std.testing.expectEqual(@as(usize, 3), active_entries);
    for (plan.graph.edge_states) |state| {
        if (state.to != 0) try std.testing.expectEqual(@as(u32, 1), state.handler_count);
    }
}

test "optimizer models throw as a resumable terminal frame" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chunk = bc.Chunk.init(arena.allocator());
    const seven = try chunk.addConst(RuntimeValue.num(7));
    _ = try chunk.emitAB(.push_handler, std.math.maxInt(u32), 4);
    _ = try chunk.emit(.load_const, seven);
    _ = try chunk.emit(.throw_op, 0);
    _ = try chunk.emit(.ret_undef, 0);
    _ = try chunk.emit(.end_finally, 0);

    var plan = try build(&chunk, std.testing.allocator);
    defer plan.deinit();
    try std.testing.expectEqual(@as(usize, 0), plan.graph.returns.len);
    var throw_state: ?FrameState = null;
    for (plan.graph.frame_states) |state| if (state.kind == .throw_) {
        try std.testing.expect(throw_state == null);
        throw_state = state;
    };
    const state = throw_state orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 2), state.origin);
    try std.testing.expectEqual(@as(u32, 1), state.stack_count);
    try std.testing.expectEqual(@as(u32, 1), state.handler_count);
    const handler = plan.graph.handler_states[state.first_handler];
    try std.testing.expectEqual(std.math.maxInt(u32), handler.catch_ip);
    try std.testing.expectEqual(@as(u32, 4), handler.finally_ip);
    try std.testing.expectEqual(@as(u32, 0), handler.stack_depth);
    try std.testing.expectEqual(@as(usize, 2), plan.graph.edges.len);
    try std.testing.expectEqual(EdgeKind.finally_, plan.graph.edges[1].kind);
    try std.testing.expectEqual(@as(u32, 2), plan.graph.edges[1].argument_count);
    const edge_state = plan.graph.edge_states[1];
    try std.testing.expectEqual(@as(u32, 2), edge_state.stack_count);
    try std.testing.expectEqual(@as(u32, 0), edge_state.handler_count);
    var dispatch_state: ?FrameState = null;
    for (plan.graph.frame_states) |candidate| if (candidate.kind == .finally_dispatch) {
        dispatch_state = candidate;
    };
    try std.testing.expectEqual(@as(u32, 4), dispatch_state.?.origin);
    try std.testing.expectEqual(@as(u32, 2), dispatch_state.?.stack_count);
}

test "optimizer publishes an exact catch edge after handler unwind" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chunk = bc.Chunk.init(arena.allocator());
    const seven = try chunk.addConst(RuntimeValue.num(7));
    _ = try chunk.emitAB(.push_handler, 4, std.math.maxInt(u32));
    _ = try chunk.emit(.load_const, seven);
    _ = try chunk.emit(.throw_op, 0);
    _ = try chunk.emit(.ret_undef, 0);
    _ = try chunk.emit(.ret, 0);

    var plan = try build(&chunk, std.testing.allocator);
    defer plan.deinit();
    try std.testing.expectEqual(@as(usize, 2), plan.graph.edges.len);
    const edge = plan.graph.edges[1];
    try std.testing.expectEqual(EdgeKind.catch_, edge.kind);
    try std.testing.expectEqual(@as(u32, 0), edge.from);
    try std.testing.expectEqual(@as(u32, 2), edge.to);
    try std.testing.expectEqual(@as(u32, 1), edge.argument_count);
    const state = plan.graph.edge_states[1];
    try std.testing.expectEqual(@as(u32, 1), state.stack_count);
    try std.testing.expectEqual(@as(u32, 0), state.handler_count);
    try std.testing.expectEqual(@as(usize, 1), plan.graph.returns.len);
    try std.testing.expectEqual(edge.to, plan.graph.returns[0].block);
}

test "optimizer models abrupt return as a resumable terminal frame" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chunk = bc.Chunk.init(arena.allocator());
    const seven = try chunk.addConst(RuntimeValue.num(7));
    _ = try chunk.emitAB(.push_handler, std.math.maxInt(u32), 4);
    _ = try chunk.emit(.load_const, seven);
    _ = try chunk.emit(.abrupt_return, 0);
    _ = try chunk.emit(.ret_undef, 0);
    _ = try chunk.emit(.push_completion, 0);
    _ = try chunk.emit(.end_finally, 0);

    var plan = try build(&chunk, std.testing.allocator);
    defer plan.deinit();
    var abrupt_state: ?FrameState = null;
    for (plan.graph.frame_states) |state| {
        if (state.kind == .abrupt_return) abrupt_state = state;
    }
    const state = abrupt_state orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 2), state.origin);
    try std.testing.expectEqual(@as(u32, 1), state.stack_count);
    try std.testing.expectEqual(@as(u32, 1), state.handler_count);
    try std.testing.expectEqual(@as(u32, 4), plan.graph.handler_states[state.first_handler].finally_ip);
}

test "optimizer models a call as an effectful value with normal flow" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chunk = bc.Chunk.init(arena.allocator());
    chunk.param_count = 2;
    chunk.local_count = 2;
    _ = try chunk.emit(.load_local, 0);
    _ = try chunk.emit(.load_local, 1);
    _ = try chunk.emit(.call, 1);
    _ = try chunk.emit(.ret, 0);

    var plan = try build(&chunk, std.testing.allocator);
    defer plan.deinit();
    var call_state: ?FrameState = null;
    for (plan.graph.frame_states) |state| {
        if (state.kind == .call) call_state = state;
    }
    const state = call_state orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 2), state.origin);
    try std.testing.expectEqual(@as(u32, 2), state.stack_count);
    try std.testing.expectEqual(@as(usize, 1), plan.graph.returns.len);
    const result = plan.graph.returns[0].value;
    try std.testing.expectEqual(ValueKind.call, plan.graph.nodes[result].kind);
    try std.testing.expectEqual(@as(u64, 1), plan.graph.nodes[result].immediate);
    try std.testing.expect(plan.graph.nodes[result].may_have_effect);
}

test "optimizer models to_numeric as an effectful value with normal flow" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chunk = bc.Chunk.init(arena.allocator());
    chunk.param_count = 1;
    chunk.local_count = 1;
    _ = try chunk.emit(.load_local, 0);
    _ = try chunk.emit(.to_numeric, 0);
    _ = try chunk.emit(.ret, 0);

    var plan = try build(&chunk, std.testing.allocator);
    defer plan.deinit();
    try std.testing.expectEqual(@as(usize, 1), plan.graph.returns.len);
    const result = plan.graph.returns[0].value;
    try std.testing.expectEqual(ValueKind.to_numeric, plan.graph.nodes[result].kind);
    try std.testing.expect(plan.graph.nodes[result].may_have_effect);
    var effect_state: ?FrameState = null;
    for (plan.graph.frame_states) |state| if (state.kind == .effect and state.origin == 1) {
        effect_state = state;
    };
    const state = effect_state orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 1), state.stack_count);
    try std.testing.expectEqual(@as(usize, 0), plan.graph.exceptional_targets.len);
}

test "optimizer models a named read through dup and swap with normal flow" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chunk = bc.Chunk.init(arena.allocator());
    chunk.param_count = 1;
    chunk.local_count = 1;
    const name = try chunk.addName("value");
    _ = try chunk.emit(.load_local, 0);
    _ = try chunk.emit(.dup, 0);
    _ = try chunk.emit(.get_prop, name);
    _ = try chunk.emit(.swap, 0);
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.ret, 0);

    var plan = try build(&chunk, std.testing.allocator);
    defer plan.deinit();
    try std.testing.expectEqual(@as(usize, 1), plan.graph.returns.len);
    const result = plan.graph.returns[0].value;
    try std.testing.expectEqual(ValueKind.get_prop, plan.graph.nodes[result].kind);
    try std.testing.expectEqual(@as(u64, name), plan.graph.nodes[result].immediate);
    try std.testing.expect(plan.graph.nodes[result].may_have_effect);
}

test "optimizer keeps every computed write operand live" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chunk = bc.Chunk.init(arena.allocator());
    chunk.param_count = 2;
    chunk.local_count = 2;
    const seven = try chunk.addConst(RuntimeValue.num(7));
    _ = try chunk.emit(.load_local, 0);
    _ = try chunk.emit(.load_local, 1);
    _ = try chunk.emit(.load_const, seven);
    _ = try chunk.emit(.set_index, 0);
    _ = try chunk.emit(.ret, 0);

    var plan = try build(&chunk, std.testing.allocator);
    defer plan.deinit();
    const result = plan.graph.returns[0].value;
    const write = plan.graph.nodes[result];
    try std.testing.expectEqual(ValueKind.set_index, write.kind);
    try std.testing.expect(write.lhs != ValueNode.none and write.rhs != ValueNode.none and write.third != ValueNode.none);
    try std.testing.expectEqual(ValueKind.constant, plan.graph.nodes[write.third].kind);
}

test "optimizer records exact exceptional targets for interpreter-owned effects" {
    const Case = struct { op: bc.Op, inputs: u32, a: u32 = 0, b: u32 = 0 };
    const cases = [_]Case{
        .{ .op = .add, .inputs = 2 },
        .{ .op = .sub, .inputs = 2 },
        .{ .op = .mul, .inputs = 2 },
        .{ .op = .div, .inputs = 2 },
        .{ .op = .mod, .inputs = 2 },
        .{ .op = .lt, .inputs = 2 },
        .{ .op = .le, .inputs = 2 },
        .{ .op = .gt, .inputs = 2 },
        .{ .op = .ge, .inputs = 2 },
        .{ .op = .eq, .inputs = 2 },
        .{ .op = .neq, .inputs = 2 },
        .{ .op = .eq_strict, .inputs = 2 },
        .{ .op = .neq_strict, .inputs = 2 },
        .{ .op = .call, .inputs = 2, .a = 1 },
        .{ .op = .call_eval, .inputs = 2, .a = 1 },
        .{ .op = .call_method, .inputs = 2, .b = 1 },
        .{ .op = .call_spread, .inputs = 2 },
        .{ .op = .call_eval_spread, .inputs = 2 },
        .{ .op = .call_with_this_spread, .inputs = 3 },
        .{ .op = .call_with_this, .inputs = 3, .a = 1 },
        .{ .op = .new_call, .inputs = 2, .a = 1 },
        .{ .op = .new_spread, .inputs = 2 },
        .{ .op = .tail_call, .inputs = 2, .a = 1 },
        .{ .op = .tail_call_eval, .inputs = 2, .a = 1 },
        .{ .op = .tail_call_method, .inputs = 2, .b = 1 },
        .{ .op = .tail_call_with_this, .inputs = 3, .a = 1 },
        .{ .op = .tail_call_spread, .inputs = 2 },
        .{ .op = .tail_call_with_this_spread, .inputs = 3 },
        .{ .op = .new_object, .inputs = 0 },
        .{ .op = .new_array, .inputs = 0 },
        .{ .op = .init_prop, .inputs = 2 },
        .{ .op = .init_proto, .inputs = 2 },
        .{ .op = .init_prop_computed, .inputs = 3 },
        .{ .op = .init_spread, .inputs = 2 },
        .{ .op = .init_getter, .inputs = 3 },
        .{ .op = .init_setter, .inputs = 3 },
        .{ .op = .array_append, .inputs = 2 },
        .{ .op = .array_spread, .inputs = 2 },
        .{ .op = .array_append_hole, .inputs = 1 },
        .{ .op = .get_prop, .inputs = 1 },
        .{ .op = .get_index, .inputs = 2 },
        .{ .op = .set_prop, .inputs = 2 },
        .{ .op = .set_index, .inputs = 3 },
        .{ .op = .pow, .inputs = 2 },
        .{ .op = .bit_and, .inputs = 2 },
        .{ .op = .bit_or, .inputs = 2 },
        .{ .op = .bit_xor, .inputs = 2 },
        .{ .op = .shl, .inputs = 2 },
        .{ .op = .shr, .inputs = 2 },
        .{ .op = .ushr, .inputs = 2 },
        .{ .op = .in_op, .inputs = 2 },
        .{ .op = .instance_of, .inputs = 2 },
        .{ .op = .private_in, .inputs = 1 },
        .{ .op = .to_numeric, .inputs = 1 },
        .{ .op = .neg, .inputs = 1 },
        .{ .op = .pos, .inputs = 1 },
        .{ .op = .not, .inputs = 1 },
        .{ .op = .typeof_op, .inputs = 1 },
        .{ .op = .inc, .inputs = 1 },
        .{ .op = .dec, .inputs = 1 },
        .{ .op = .bit_not, .inputs = 1 },
        .{ .op = .to_string, .inputs = 1 },
        .{ .op = .to_property_key, .inputs = 1 },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var chunk = bc.Chunk.init(arena.allocator());
        chunk.param_count = case.inputs;
        chunk.local_count = case.inputs;
        const catch_ip = case.inputs + 3;
        _ = try chunk.emitAB(.push_handler, catch_ip, std.math.maxInt(u32));
        for (0..case.inputs) |slot| _ = try chunk.emit(.load_local, @intCast(slot));
        const operand_a = if (case.op == .get_prop or case.op == .set_prop or case.op == .call_method or
            case.op == .init_prop)
            try chunk.addName("value")
        else if (case.op == .private_in)
            try chunk.addName("#value")
        else
            case.a;
        const operation = try chunk.emitAB(case.op, operand_a, case.b);
        _ = try chunk.emit(.ret_undef, 0);
        _ = try chunk.emit(.ret_undef, 0);
        try chunk.finalize();
        switch (case.op) {
            .add, .sub, .mul, .div, .mod, .lt, .le, .gt, .ge, .eq, .neq, .eq_strict, .neq_strict => chunk.observeOptimizerBinary(operation, .object, .number),
            else => {},
        }

        var plan = try build(&chunk, std.testing.allocator);
        defer plan.deinit();
        try std.testing.expectEqual(@as(usize, 1), plan.graph.exceptional_targets.len);
        const target = plan.graph.exceptional_targets[0];
        try std.testing.expectEqual(EdgeKind.catch_, target.kind);
        try std.testing.expectEqual(case.inputs + 1, target.origin);
        try std.testing.expectEqual(@as(u32, 0), target.unwind_stack_depth);
        try std.testing.expectEqual(@as(u32, 1), target.target_stack_depth);
        try std.testing.expectEqual(@as(u32, 0), target.handler_count);
        try std.testing.expectEqual(catch_ip, plan.blocks[target.target].start);
    }
}

test "optimizer exceptional targets retain outer handlers after finally unwind" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chunk = bc.Chunk.init(arena.allocator());
    chunk.param_count = 1;
    chunk.local_count = 1;
    _ = try chunk.emitAB(.push_handler, 7, std.math.maxInt(u32));
    _ = try chunk.emitAB(.push_handler, std.math.maxInt(u32), 6);
    _ = try chunk.emit(.load_local, 0);
    _ = try chunk.emit(.call, 0);
    _ = try chunk.emit(.ret_undef, 0);
    _ = try chunk.emit(.ret_undef, 0);
    _ = try chunk.emit(.end_finally, 0);
    _ = try chunk.emit(.ret_undef, 0);

    var plan = try build(&chunk, std.testing.allocator);
    defer plan.deinit();
    try std.testing.expectEqual(@as(usize, 1), plan.graph.exceptional_targets.len);
    const target = plan.graph.exceptional_targets[0];
    try std.testing.expectEqual(EdgeKind.finally_, target.kind);
    try std.testing.expectEqual(@as(u32, 2), target.target_stack_depth);
    try std.testing.expectEqual(@as(u32, 1), target.handler_count);
    const outer = plan.graph.handler_states[target.first_handler];
    try std.testing.expectEqual(@as(u32, 7), outer.catch_ip);
    try std.testing.expectEqual(std.math.maxInt(u32), outer.finally_ip);
}

test "optimizer canonicalizes pure values and removes dead SSA" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var chunk = bc.Chunk.init(a);
    const one = try chunk.addConst(RuntimeValue.num(1));
    const two = try chunk.addConst(RuntimeValue.num(2));
    const three = try chunk.addConst(RuntimeValue.num(3));
    const four = try chunk.addConst(RuntimeValue.num(4));
    _ = try chunk.emit(.load_const, three);
    _ = try chunk.emit(.load_const, four);
    _ = try chunk.emit(.add, 0);
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.load_const, one);
    _ = try chunk.emit(.load_const, two);
    _ = try chunk.emit(.add, 0);
    _ = try chunk.emit(.load_const, one);
    _ = try chunk.emit(.load_const, two);
    _ = try chunk.emit(.add, 0);
    _ = try chunk.emit(.add, 0);
    _ = try chunk.emit(.ret, 0);

    var plan = try build(&chunk, std.testing.allocator);
    defer plan.deinit();
    // Constant folding collapses `(1 + 2) + (1 + 2)` to a single constant `6`
    // while DCE drops the dead `3 + 4`.
    try std.testing.expectEqual(@as(usize, 1), plan.graph.nodes.len);
    try std.testing.expectEqual(ValueKind.constant, plan.graph.nodes[0].kind);
    try std.testing.expectEqual(RuntimeValue.num(6).rawBits(), plan.graph.nodes[0].immediate);

    // Commutative CSE merges `((a < 0) === (b < 0))` and `((b < 0) === (a < 0))`
    // into one boolean node `eq`, and reflexive non-NaN folding then collapses
    // `eq === eq` to `.true` (DCE drops the unused `eq` node).
    var cse_chunk = bc.Chunk.init(a);
    cse_chunk.param_count = 2;
    cse_chunk.local_count = 2;
    const zero = try cse_chunk.addConst(RuntimeValue.num(0));
    _ = try cse_chunk.emit(.load_local, 0);
    _ = try cse_chunk.emit(.load_const, zero);
    _ = try cse_chunk.emit(.lt, 0);
    _ = try cse_chunk.emit(.store_local, 0);
    _ = try cse_chunk.emit(.pop, 0);
    _ = try cse_chunk.emit(.load_local, 1);
    _ = try cse_chunk.emit(.load_const, zero);
    _ = try cse_chunk.emit(.lt, 0);
    _ = try cse_chunk.emit(.store_local, 1);
    _ = try cse_chunk.emit(.pop, 0);
    _ = try cse_chunk.emit(.load_local, 0);
    _ = try cse_chunk.emit(.load_local, 1);
    _ = try cse_chunk.emit(.eq_strict, 0);
    _ = try cse_chunk.emit(.load_local, 1);
    _ = try cse_chunk.emit(.load_local, 0);
    _ = try cse_chunk.emit(.eq_strict, 0);
    _ = try cse_chunk.emit(.eq_strict, 0);
    _ = try cse_chunk.emit(.ret, 0);
    var cse_plan = try build(&cse_chunk, std.testing.allocator);
    defer cse_plan.deinit();
    try cse_plan.verify(.function);
    var eqs: usize = 0;
    for (cse_plan.graph.nodes) |node| {
        if (node.kind == .eq_strict) eqs += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), eqs);
    try std.testing.expectEqual(ValueKind.true, cse_plan.graph.nodes[cse_plan.graph.returns[0].value].kind);

    // Non-reflexive commutative CSE: `(x * y) + (y * x)` retains exactly 1 `.mul`.
    var mul_cse = bc.Chunk.init(a);
    mul_cse.param_count = 2;
    mul_cse.local_count = 2;
    const k1 = try mul_cse.addConst(RuntimeValue.num(1));
    _ = try mul_cse.emit(.load_local, 0);
    _ = try mul_cse.emit(.load_const, k1);
    _ = try mul_cse.emit(.sub, 0);
    _ = try mul_cse.emit(.store_local, 0);
    _ = try mul_cse.emit(.pop, 0);
    _ = try mul_cse.emit(.load_local, 1);
    _ = try mul_cse.emit(.load_const, k1);
    _ = try mul_cse.emit(.sub, 0);
    _ = try mul_cse.emit(.store_local, 1);
    _ = try mul_cse.emit(.pop, 0);
    _ = try mul_cse.emit(.load_local, 0);
    _ = try mul_cse.emit(.load_local, 1);
    _ = try mul_cse.emit(.mul, 0);
    _ = try mul_cse.emit(.load_local, 1);
    _ = try mul_cse.emit(.load_local, 0);
    _ = try mul_cse.emit(.mul, 0);
    _ = try mul_cse.emit(.add, 0);
    _ = try mul_cse.emit(.ret, 0);
    var mul_plan = try build(&mul_cse, std.testing.allocator);
    defer mul_plan.deinit();
    try mul_plan.verify(.function);
    var muls: usize = 0;
    for (mul_plan.graph.nodes) |node| {
        if (node.kind == .mul) muls += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), muls);
}

test "optimizer rejects unsupported bytecode and invalid control flow" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chunk = bc.Chunk.init(arena.allocator());
    _ = try chunk.emit(.nop, 0);
    _ = try chunk.emit(.ret, 0);
    try std.testing.expectError(error.UnsupportedChunk, build(&chunk, std.testing.allocator));

    var environment_jump = bc.Chunk.init(arena.allocator());
    _ = try environment_jump.emitAB(.jump_env, 1, 0);
    _ = try environment_jump.emit(.ret_undef, 0);
    try std.testing.expectError(error.UnsupportedChunk, build(&environment_jump, std.testing.allocator));

    var outer_handler = bc.Chunk.init(arena.allocator());
    _ = try outer_handler.emitAB(.push_handler_outer, std.math.maxInt(u32), std.math.maxInt(u32));
    _ = try outer_handler.emit(.ret_undef, 0);
    try std.testing.expectError(error.UnsupportedChunk, build(&outer_handler, std.testing.allocator));

    var invalid = bc.Chunk.init(arena.allocator());
    _ = try invalid.emit(.jump, 1);
    try std.testing.expectError(error.InvalidControlFlow, build(&invalid, std.testing.allocator));

    var mismatched_merge = bc.Chunk.init(arena.allocator());
    const one = try mismatched_merge.addConst(RuntimeValue.num(1));
    _ = try mismatched_merge.emit(.load_true, 0);
    _ = try mismatched_merge.emit(.jump_if_false, 4);
    _ = try mismatched_merge.emit(.load_const, one);
    _ = try mismatched_merge.emit(.jump, 4);
    _ = try mismatched_merge.emit(.ret_undef, 0);
    try std.testing.expectError(error.InvalidControlFlow, build(&mismatched_merge, std.testing.allocator));

    var mismatched_handlers = bc.Chunk.init(arena.allocator());
    _ = try mismatched_handlers.emit(.load_true, 0);
    _ = try mismatched_handlers.emit(.jump_if_false, 4);
    _ = try mismatched_handlers.emitAB(.push_handler, 5, std.math.maxInt(u32));
    _ = try mismatched_handlers.emit(.jump, 4);
    _ = try mismatched_handlers.emit(.ret_undef, 0);
    _ = try mismatched_handlers.emit(.ret_undef, 0);
    try std.testing.expectError(error.InvalidControlFlow, build(&mismatched_handlers, std.testing.allocator));

    var unbalanced_handler = bc.Chunk.init(arena.allocator());
    _ = try unbalanced_handler.emit(.pop_handler, 0);
    _ = try unbalanced_handler.emit(.ret_undef, 0);
    try std.testing.expectError(error.InvalidControlFlow, build(&unbalanced_handler, std.testing.allocator));
}

test "optimizer continuation snapshots retain the completed call result before the next instruction" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chunk = bc.Chunk.init(arena.allocator());
    chunk.param_count = 1;
    chunk.local_count = 1;
    _ = try chunk.emit(.load_local, 0);
    _ = try chunk.emit(.call, 0);
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.ret_undef, 0);
    var plan = try build(&chunk, std.testing.allocator);
    defer plan.deinit();
    try plan.verify(.function);
    var continuations: usize = 0;
    for (plan.graph.frame_states) |state| if (state.kind == .continuation) {
        continuations += 1;
        try std.testing.expectEqual(@as(u32, 2), state.origin);
        try std.testing.expectEqual(@as(u32, 1), state.stack_count);
        const result = plan.graph.frame_state_values[state.first_value + state.local_count];
        try std.testing.expectEqual(ValueKind.call, plan.graph.nodes[result].kind);
        try std.testing.expectEqual(@as(u32, 1), plan.graph.nodes[result].origin);
    };
    try std.testing.expectEqual(@as(usize, 1), continuations);
    for (plan.graph.frame_states, 0..) |state, index| if (state.kind == .continuation) {
        plan.graph.frame_states[index].stack_count = 0;
        try std.testing.expectError(error.InvalidFrameState, plan.verify(.function));
        plan.graph.frame_states[index] = state;
        const result_slot = state.first_value + state.local_count;
        const original = plan.graph.frame_state_values[result_slot];
        plan.graph.frame_state_values[result_slot] = plan.graph.frame_state_values[state.first_value];
        try std.testing.expectError(error.InvalidFrameState, plan.verify(.function));
        plan.graph.frame_state_values[result_slot] = original;
    };
    try plan.verify(.function);
}

test "optimizer folds exact IEEE-754 mod constants and bit-exact numeric identities while preserving -0.0 and NaN (#469 / #1221)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // 1. Constant mod folding: 7 % 3 -> 1
    {
        var chunk = bc.Chunk.init(a);
        const k7 = try chunk.addConst(RuntimeValue.num(7));
        const k3 = try chunk.addConst(RuntimeValue.num(3));
        _ = try chunk.emit(.load_const, k7);
        _ = try chunk.emit(.load_const, k3);
        _ = try chunk.emit(.mod, 0);
        _ = try chunk.emit(.ret, 0);
        var plan = try build(&chunk, std.testing.allocator);
        defer plan.deinit();
        try plan.verify(.function);
        const ret_node = plan.graph.nodes[plan.graph.returns[0].value];
        try std.testing.expectEqual(ValueKind.constant, ret_node.kind);
        try std.testing.expectEqual(@as(f64, 1.0), RuntimeValue.fromRawBits(ret_node.immediate).asNum());
    }

    // 2. Bit-exact identity: ((p0 - 1) * 1) / 1 - (+0.0) + (-0.0) collapses to (p0 - 1)
    {
        var chunk = bc.Chunk.init(a);
        chunk.param_count = 1;
        chunk.local_count = 1;
        const k1 = try chunk.addConst(RuntimeValue.num(1.0));
        const kp0 = try chunk.addConst(RuntimeValue.num(0.0));
        const kn0 = try chunk.addConst(RuntimeValue.num(-0.0));
        _ = try chunk.emit(.load_local, 0);
        _ = try chunk.emit(.load_const, k1);
        _ = try chunk.emit(.sub, 0);
        _ = try chunk.emit(.load_const, k1);
        _ = try chunk.emit(.mul, 0);
        _ = try chunk.emit(.load_const, k1);
        _ = try chunk.emit(.div, 0);
        _ = try chunk.emit(.load_const, kp0);
        _ = try chunk.emit(.sub, 0);
        _ = try chunk.emit(.load_const, kn0);
        _ = try chunk.emit(.add, 0);
        _ = try chunk.emit(.ret, 0);
        var plan = try build(&chunk, std.testing.allocator);
        defer plan.deinit();
        try plan.verify(.function);
        const ret_node = plan.graph.nodes[plan.graph.returns[0].value];
        try std.testing.expectEqual(ValueKind.sub, ret_node.kind);
    }

    // 3. Negative control: (p0 - 1) + (+0.0) MUST NOT fold (changes -0.0 to +0.0)
    {
        var chunk = bc.Chunk.init(a);
        chunk.param_count = 1;
        chunk.local_count = 1;
        const k1 = try chunk.addConst(RuntimeValue.num(1.0));
        const kp0 = try chunk.addConst(RuntimeValue.num(0.0));
        _ = try chunk.emit(.load_local, 0);
        _ = try chunk.emit(.load_const, k1);
        _ = try chunk.emit(.sub, 0);
        _ = try chunk.emit(.load_const, kp0);
        _ = try chunk.emit(.add, 0);
        _ = try chunk.emit(.ret, 0);
        var plan = try build(&chunk, std.testing.allocator);
        defer plan.deinit();
        try plan.verify(.function);
        const ret_node = plan.graph.nodes[plan.graph.returns[0].value];
        try std.testing.expectEqual(ValueKind.add, ret_node.kind);
    }
}

test "optimizer dominator-tree GVN eliminates redundant pure binary expressions across dominated branches (#469 / #1221)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // function(p0, p1) {
    //   let x = p0 - 1;          // guaranteed pure numeric
    //   let y = p1 - 2;          // guaranteed pure numeric
    //   let prod = x * y;        // computed in dominating block 0
    //   if (prod < 10) return (x * y) + 1;  // dominated arm: reuses `prod`!
    //   else return (y * x) + 2;            // dominated arm (commuted!): reuses `prod`!
    // }
    var chunk = bc.Chunk.init(a);
    chunk.param_count = 2;
    chunk.local_count = 5;
    const k1 = try chunk.addConst(RuntimeValue.num(1));
    const k2 = try chunk.addConst(RuntimeValue.num(2));
    const k10 = try chunk.addConst(RuntimeValue.num(10));
    _ = try chunk.emit(.load_local, 0);
    _ = try chunk.emit(.load_const, k1);
    _ = try chunk.emit(.sub, 0);
    _ = try chunk.emit(.store_local, 2); // local 2 = x
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.load_local, 1);
    _ = try chunk.emit(.load_const, k2);
    _ = try chunk.emit(.sub, 0);
    _ = try chunk.emit(.store_local, 3); // local 3 = y
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.load_local, 2);
    _ = try chunk.emit(.load_local, 3);
    _ = try chunk.emit(.mul, 0);
    _ = try chunk.emit(.store_local, 4); // local 4 = x * y
    _ = try chunk.emit(.load_const, k10);
    _ = try chunk.emit(.lt, 0);
    const j_else = try chunk.emit(.jump_if_false, 0);
    // True arm: (x * y) + 1
    _ = try chunk.emit(.load_local, 2);
    _ = try chunk.emit(.load_local, 3);
    _ = try chunk.emit(.mul, 0);
    _ = try chunk.emit(.load_const, k1);
    _ = try chunk.emit(.add, 0);
    _ = try chunk.emit(.ret, 0);
    // False arm: (y * x) + 2
    chunk.code.items[j_else].a = @intCast(chunk.code.items.len);
    _ = try chunk.emit(.load_local, 3);
    _ = try chunk.emit(.load_local, 2);
    _ = try chunk.emit(.mul, 0);
    _ = try chunk.emit(.load_const, k2);
    _ = try chunk.emit(.add, 0);
    _ = try chunk.emit(.ret, 0);

    var plan = try build(&chunk, std.testing.allocator);
    defer plan.deinit();
    try plan.verify(.function);

    // Exactly ONE `.mul` node should survive across all 3 blocks!
    var mul_count: usize = 0;
    for (plan.graph.nodes) |node| {
        if (node.kind == .mul) mul_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), mul_count);
    try std.testing.expect(plan.graph.optimization_stats.gvn_eliminated >= 2);
}

test "optimizer safe-integer range merge, dominating branch narrowing, and OptimizationStats (#469 / #1223)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // 1. Diamond range join: `if (p0) x = 10; else x = 20; return x < 30;`
    //    `x` at merge has IntRange [10, 20], so `x < 30` folds to `.true`
    //    and `(x % 4) < 4` also folds to `.true`.
    {
        var chunk = bc.Chunk.init(a);
        chunk.param_count = 1;
        chunk.local_count = 2;
        const k10 = try chunk.addConst(RuntimeValue.num(10));
        const k20 = try chunk.addConst(RuntimeValue.num(20));
        const k30 = try chunk.addConst(RuntimeValue.num(30));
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
        _ = try chunk.emit(.load_const, k30);
        _ = try chunk.emit(.lt, 0);
        _ = try chunk.emit(.ret, 0);

        var plan = try build(&chunk, std.testing.allocator);
        defer plan.deinit();
        try plan.verify(.function);
        const ret_node = plan.graph.nodes[plan.graph.returns[0].value];
        try std.testing.expectEqual(ValueKind.true, ret_node.kind);
        try std.testing.expect(plan.graph.optimization_stats.range_comparisons_folded >= 1);
    }

    // 2. Positive-divisor modulo range: `if (p0) x = 10; else x = 25; return (x % 4) < 4;`
    //    `x in [10, 25]` => `x % 4 in [0, 3]` => `< 4` folds to `.true`.
    {
        var chunk = bc.Chunk.init(a);
        chunk.param_count = 1;
        chunk.local_count = 2;
        const k10 = try chunk.addConst(RuntimeValue.num(10));
        const k25 = try chunk.addConst(RuntimeValue.num(25));
        const k4 = try chunk.addConst(RuntimeValue.num(4));
        _ = try chunk.emit(.load_local, 0);
        const j_else = try chunk.emit(.jump_if_false, 0);
        _ = try chunk.emit(.load_const, k10);
        _ = try chunk.emit(.store_local, 1);
        _ = try chunk.emit(.pop, 0);
        const j_end = try chunk.emit(.jump, 0);
        chunk.code.items[j_else].a = @intCast(chunk.code.items.len);
        _ = try chunk.emit(.load_const, k25);
        _ = try chunk.emit(.store_local, 1);
        _ = try chunk.emit(.pop, 0);
        chunk.code.items[j_end].a = @intCast(chunk.code.items.len);
        _ = try chunk.emit(.load_local, 1);
        _ = try chunk.emit(.load_const, k4);
        _ = try chunk.emit(.mod, 0);
        _ = try chunk.emit(.load_const, k4);
        _ = try chunk.emit(.lt, 0);
        _ = try chunk.emit(.ret, 0);

        var plan = try build(&chunk, std.testing.allocator);
        defer plan.deinit();
        try plan.verify(.function);
        const ret_node = plan.graph.nodes[plan.graph.returns[0].value];
        try std.testing.expectEqual(ValueKind.true, ret_node.kind);
    }

    // 3. Dominating branch narrowing: `if (p0 === 5) return p0 + 1; return 0;`
    //    `p0 === 5` narrows `p0` to exact 5 on the true arm, folding `p0 + 1` to 6.
    {
        var chunk = bc.Chunk.init(a);
        chunk.param_count = 1;
        chunk.local_count = 1;
        const k5 = try chunk.addConst(RuntimeValue.num(5));
        const k1 = try chunk.addConst(RuntimeValue.num(1));
        const k0 = try chunk.addConst(RuntimeValue.num(0));
        _ = try chunk.emit(.load_local, 0);
        _ = try chunk.emit(.load_const, k5);
        _ = try chunk.emit(.eq_strict, 0);
        const j_else = try chunk.emit(.jump_if_false, 0);
        _ = try chunk.emit(.load_local, 0);
        _ = try chunk.emit(.load_const, k1);
        _ = try chunk.emit(.add, 0);
        _ = try chunk.emit(.ret, 0);
        chunk.code.items[j_else].a = @intCast(chunk.code.items.len);
        _ = try chunk.emit(.load_const, k0);
        _ = try chunk.emit(.ret, 0);

        var plan = try build(&chunk, std.testing.allocator);
        defer plan.deinit();
        try plan.verify(.function);
        // Return in true arm (returns[0]) must fold to constant 6.0.
        const ret_true = plan.graph.nodes[plan.graph.returns[0].value];
        try std.testing.expectEqual(ValueKind.constant, ret_true.kind);
        try std.testing.expectEqual(@as(f64, 6.0), RuntimeValue.fromRawBits(ret_true.immediate).asNum());
        try std.testing.expect(plan.graph.optimization_stats.constants_folded >= 1);
    }

    // 4. Negative-zero discipline on `if (p0 === 0)`:
    //    `p0 + 1` folds to `1.0` (exact for both +0 and -0),
    //    while `p0 * 5` MUST NOT fold (because `(-0.0) * 5 === -0.0`).
    {
        var chunk = bc.Chunk.init(a);
        chunk.param_count = 1;
        chunk.local_count = 1;
        const k0 = try chunk.addConst(RuntimeValue.num(0));
        const k1 = try chunk.addConst(RuntimeValue.num(1));
        const k5 = try chunk.addConst(RuntimeValue.num(5));
        _ = try chunk.emit(.load_local, 0);
        _ = try chunk.emit(.load_const, k0);
        _ = try chunk.emit(.eq_strict, 0);
        const j_else = try chunk.emit(.jump_if_false, 0);
        _ = try chunk.emit(.load_local, 0);
        _ = try chunk.emit(.load_const, k5);
        _ = try chunk.emit(.mul, 0);
        _ = try chunk.emit(.ret, 0);
        chunk.code.items[j_else].a = @intCast(chunk.code.items.len);
        _ = try chunk.emit(.load_const, k1);
        _ = try chunk.emit(.ret, 0);

        var plan = try build(&chunk, std.testing.allocator);
        defer plan.deinit();
        try plan.verify(.function);
        const ret_true = plan.graph.nodes[plan.graph.returns[0].value];
        try std.testing.expectEqual(ValueKind.mul, ret_true.kind);
    }

    // 5. Disjoint-type and reflexive comparisons + negative controls (NaN, `bool == num`).
    {
        // (p0 < 10) === 5 -> `.false` (Boolean === Number)
        var chunk = bc.Chunk.init(a);
        chunk.param_count = 1;
        chunk.local_count = 1;
        const k10 = try chunk.addConst(RuntimeValue.num(10));
        const k5 = try chunk.addConst(RuntimeValue.num(5));
        _ = try chunk.emit(.load_local, 0);
        _ = try chunk.emit(.load_const, k10);
        _ = try chunk.emit(.lt, 0);
        _ = try chunk.emit(.load_const, k5);
        _ = try chunk.emit(.eq_strict, 0);
        _ = try chunk.emit(.ret, 0);
        var plan = try build(&chunk, std.testing.allocator);
        defer plan.deinit();
        try plan.verify(.function);
        try std.testing.expectEqual(ValueKind.false, plan.graph.nodes[plan.graph.returns[0].value].kind);
    }
    {
        // Negative control: `(p0 < 10) == 1` MUST NOT fold (`true == 1` is true, `false == 1` is false).
        var chunk = bc.Chunk.init(a);
        chunk.param_count = 1;
        chunk.local_count = 1;
        const k10 = try chunk.addConst(RuntimeValue.num(10));
        const k1 = try chunk.addConst(RuntimeValue.num(1));
        _ = try chunk.emit(.load_local, 0);
        _ = try chunk.emit(.load_const, k10);
        _ = try chunk.emit(.lt, 0);
        _ = try chunk.emit(.load_const, k1);
        _ = try chunk.emit(.eq, 0);
        _ = try chunk.emit(.ret, 0);
        var plan = try build(&chunk, std.testing.allocator);
        defer plan.deinit();
        try plan.verify(.function);
        try std.testing.expectEqual(ValueKind.eq, plan.graph.nodes[plan.graph.returns[0].value].kind);
    }
    {
        // Negative control: `(p0 - 1) === (p0 - 1)` MUST NOT fold (may be NaN!).
        var chunk = bc.Chunk.init(a);
        chunk.param_count = 1;
        chunk.local_count = 2;
        const k1 = try chunk.addConst(RuntimeValue.num(1));
        _ = try chunk.emit(.load_local, 0);
        _ = try chunk.emit(.load_const, k1);
        _ = try chunk.emit(.sub, 0);
        _ = try chunk.emit(.store_local, 1);
        _ = try chunk.emit(.load_local, 1);
        _ = try chunk.emit(.eq_strict, 0);
        _ = try chunk.emit(.ret, 0);
        var plan = try build(&chunk, std.testing.allocator);
        defer plan.deinit();
        try plan.verify(.function);
        try std.testing.expectEqual(ValueKind.eq_strict, plan.graph.nodes[plan.graph.returns[0].value].kind);
    }
    {
        // Positive reflexive control: `(p0 < 10) === (p0 < 10)` folds to `.true` (Boolean is non-NaN!).
        var chunk = bc.Chunk.init(a);
        chunk.param_count = 1;
        chunk.local_count = 2;
        const k10 = try chunk.addConst(RuntimeValue.num(10));
        _ = try chunk.emit(.load_local, 0);
        _ = try chunk.emit(.load_const, k10);
        _ = try chunk.emit(.lt, 0);
        _ = try chunk.emit(.store_local, 1);
        _ = try chunk.emit(.load_local, 1);
        _ = try chunk.emit(.eq_strict, 0);
        _ = try chunk.emit(.ret, 0);
        var plan = try build(&chunk, std.testing.allocator);
        defer plan.deinit();
        try plan.verify(.function);
        try std.testing.expectEqual(ValueKind.true, plan.graph.nodes[plan.graph.returns[0].value].kind);
    }
}
