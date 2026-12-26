//! Portable optimizer lowering plus the first executable backend.
//!
//! `lower` consumes optimizer SSA, not bytecode, and produces a small virtual-
//! register program. Backends consume that program. The first AArch64 backend
//! handles straight-line Number parameters/constants, arithmetic, comparisons,
//! and primitive returns; unsupported control/effects reject before publication.

const std = @import("std");
const builtin = @import("builtin");
const ir = @import("optimizer_ir.zig");
const optimizer_x86_64 = @import("optimizer_x86_64.zig");
const bc = @import("../bytecode.zig");
const jit = @import("../jit.zig");
const optimizer = @import("optimizer.zig");
const representation = @import("representation.zig");
const escape_analysis = @import("escape_analysis.zig");
const scalar_replacement = @import("scalar_replacement.zig");
const load_store_forwarding = @import("load_store_forwarding.zig");
const bounds_check = @import("bounds_check.zig");
const licm = @import("licm.zig");
const regalloc = @import("regalloc.zig");
const backend_contract = @import("backend_contract.zig");
const aarch64 = @import("aarch64.zig");
const Value = @import("../value.zig").Value;
const Shape = @import("../shape.zig").Shape;
const Object = @import("../value.zig").Object;
const ObjectColdState = @import("../value.zig").ObjectColdState;
const ObjectSlotsState = @import("../value.zig").ObjectSlotsState;
const ObjectStorageState = @import("../value.zig").ObjectStorageState;
const ObjectElementsState = @import("../value.zig").ObjectElementsState;
const Interpreter = @import("../interpreter.zig").Interpreter;
const Environment = @import("../interpreter.zig").Environment;
const strcell = @import("../strcell.zig");
const StringCell = strcell.StringCell;
const moving_safepoint_backedge_interval: u32 = 32;

pub const OperationKind = ir.OperationKind;
pub const Operation = ir.Operation;

const CopyPair = struct {
    destination: u8,
    source: u8,
};

pub const BranchSelection = ir.BranchSelection;
pub const SideExitBranch = ir.SideExitBranch;
pub const SideExit = ir.SideExit;
pub const LoopBranch = ir.LoopBranch;
pub const LoopExitGuard = ir.LoopExitGuard;
pub const LoopLatchGuard = ir.LoopLatchGuard;
pub const LoopRegionTargetKind = ir.LoopRegionTargetKind;
pub const LoopRegionTarget = ir.LoopRegionTarget;
pub const LoopRegionBlock = ir.LoopRegionBlock;
pub const FinallyDispatch = ir.FinallyDispatch;
pub const Program = ir.Program;

fn collectNativeCallSites(
    chunk: *const bc.Chunk,
    descriptors: []const jit.NativeOperationDescriptor,
    allocator: std.mem.Allocator,
) ![]bc.CallSiteSpan {
    var has_site = false;
    for (descriptors) |descriptor| {
        if (descriptor.origin >= chunk.code.items.len) return error.UnsupportedChunk;
        if (chunk.callSiteAt(descriptor.origin) != null) {
            has_site = true;
            break;
        }
    }
    if (!has_site) return &.{};
    const sites = try allocator.alloc(bc.CallSiteSpan, descriptors.len);
    errdefer if (sites.len != 0) allocator.free(sites);
    for (descriptors, sites) |descriptor, *site| {
        if (descriptor.origin >= chunk.code.items.len) return error.UnsupportedChunk;
        site.* = chunk.callSiteAt(descriptor.origin) orelse .{};
    }
    return sites;
}

fn collectNativeEvaluationSites(
    chunk: *const bc.Chunk,
    descriptors: []const jit.NativeOperationDescriptor,
    allocator: std.mem.Allocator,
) ![]bc.EvaluationSiteSpan {
    var has_site = false;
    for (descriptors) |descriptor| {
        if (descriptor.origin >= chunk.code.items.len) return error.UnsupportedChunk;
        if (chunk.evaluationSiteAt(descriptor.origin) != null) {
            has_site = true;
            break;
        }
    }
    if (!has_site) return &.{};
    const sites = try allocator.alloc(bc.EvaluationSiteSpan, descriptors.len);
    errdefer if (sites.len != 0) allocator.free(sites);
    for (descriptors, sites) |descriptor, *site| {
        if (descriptor.origin >= chunk.code.items.len) return error.UnsupportedChunk;
        site.* = chunk.evaluationSiteAt(descriptor.origin) orelse .{};
    }
    return sites;
}

/// Build the exact interpreter-to-SSA import contract for every reachable loop
/// header. This is deliberately separate from executable lowering so an
/// unsupported backend can reject publication without losing OSR state.
pub fn buildOsrMetadata(plan: *const optimizer.Plan, allocator: std.mem.Allocator) !*jit.OsrMetadata {
    const graph = &plan.graph;
    var entries: std.ArrayListUnmanaged(jit.OsrEntry) = .empty;
    defer entries.deinit(allocator);
    var imports: std.ArrayListUnmanaged(jit.OsrImport) = .empty;
    defer imports.deinit(allocator);

    for (plan.blocks) |header| {
        var has_backedge = false;
        for (graph.edges) |edge| if (edge.to == header.id and edge.from != optimizer.Block.none) {
            const predecessor = plan.blocks[edge.from];
            if (predecessor.start >= header.start) {
                has_backedge = true;
                break;
            }
        };
        if (!has_backedge) continue;

        const state = blockEntryState(graph.frame_states, header.id) orelse return error.UnsupportedChunk;
        const first_import: u32 = @intCast(imports.items.len);
        const first: usize = state.first_value;
        const count: usize = state.local_count + state.stack_count;
        if (first > graph.frame_state_values.len or count > graph.frame_state_values.len - first)
            return error.UnsupportedChunk;
        for (graph.frame_state_values[first .. first + count], 0..) |value, index| {
            if (value >= graph.nodes.len) return error.UnsupportedChunk;
            const node = graph.nodes[value];
            if (node.kind != .block_argument or node.block != header.id or value >= jit.numeric_scratch_capacity)
                return error.UnsupportedChunk;
            try imports.append(allocator, .{
                .source = if (index < state.local_count) (if (graph.canonical_locals) .frame_location else .frame_slot) else .stack_slot,
                .source_index = @intCast(if (index < state.local_count) index else index - state.local_count),
                .destination = @intCast(value),
            });
        }
        try entries.append(allocator, .{
            .entry_ip = state.origin,
            .first_import = first_import,
            .local_count = std.math.cast(u16, state.local_count) orelse return error.UnsupportedChunk,
            .stack_count = std.math.cast(u16, state.stack_count) orelse return error.UnsupportedChunk,
            .handler_count = std.math.cast(u16, state.handler_count) orelse return error.UnsupportedChunk,
            .accumulator_bits = Value.undef().rawBits(),
        });
    }
    return jit.OsrMetadata.create(allocator, entries.items, imports.items);
}

fn selectLoopOsrMetadata(
    plan: *const optimizer.Plan,
    allocator: std.mem.Allocator,
    outermost: bool,
) !*jit.OsrMetadata {
    const available = try buildOsrMetadata(plan, allocator);
    defer available.destroy();
    if (available.entries.len == 0) return error.UnsupportedChunk;

    // One artifact owns one native loop region. Prefer the last bytecode loop
    // header, which is the innermost header for ordinary structured nesting,
    // and publish only that exact entry. Other backedges miss the table and
    // remain in bytecode instead of entering a region compiled for a different
    // header.
    const selected = available.entries[if (outermost) 0 else available.entries.len - 1];
    const selected_first: usize = selected.first_import;
    const selected_count: usize = @as(usize, selected.local_count) + selected.stack_count;
    if (selected_first > available.imports.len or selected_count > available.imports.len - selected_first)
        return error.UnsupportedChunk;
    const selected_entry = jit.OsrEntry{
        .entry_ip = selected.entry_ip,
        .first_import = 0,
        .local_count = selected.local_count,
        .stack_count = selected.stack_count,
        .handler_count = selected.handler_count,
        .accumulator_bits = selected.accumulator_bits,
    };
    return jit.OsrMetadata.create(
        allocator,
        &.{selected_entry},
        available.imports[selected_first .. selected_first + selected_count],
    );
}

fn selectedNaturalLoopHeader(plan: *const optimizer.Plan, outermost: bool) !u32 {
    var selected: ?u32 = null;
    for (plan.blocks) |header| {
        var has_backedge = false;
        for (plan.graph.edges) |edge| {
            if (edge.to != header.id or edge.from == optimizer.Block.none) continue;
            if (edge.from >= plan.blocks.len) return error.UnsupportedChunk;
            if (plan.blocks[edge.from].start >= header.start) {
                has_backedge = true;
                break;
            }
        }
        if (!has_backedge) continue;
        if (outermost) return header.id;
        selected = header.id;
    }
    return selected orelse error.UnsupportedChunk;
}

/// Own a value-compact copy of one natural loop. The optimizer graph is
/// function-wide because every exact frame state is a liveness root, while a
/// native OSR artifact executes only one loop region. Keeping global SSA ids as
/// scratch indexes made unrelated pre-loop work consume the fixed native frame.
///
/// External entries into the loop body are rejected before their edges are
/// removed. The selected header is the only legal bytecode-to-native entry;
/// its block arguments are repopulated from exact OSR imports.
fn compactSelectedLoopPlan(
    plan: *const optimizer.Plan,
    allocator: std.mem.Allocator,
    outermost: bool,
) !optimizer.Plan {
    const graph = &plan.graph;
    if (plan.blocks.len == 0 or graph.nodes.len == 0 or graph.edges.len != graph.edge_states.len)
        return error.UnsupportedChunk;
    const header = try selectedNaturalLoopHeader(plan, outermost);
    if (header >= plan.blocks.len) return error.UnsupportedChunk;

    // A lexical backedge alone does not make a natural loop: the header must
    // dominate every latch. Otherwise pruning the alternate entry would turn
    // irreducible control flow into a falsely single-entry native region.
    if (header != 0) {
        const without_header = try allocator.alloc(bool, plan.blocks.len);
        defer allocator.free(without_header);
        @memset(without_header, false);
        var dominance_queue: std.ArrayListUnmanaged(u32) = .empty;
        defer dominance_queue.deinit(allocator);
        without_header[0] = true;
        try dominance_queue.append(allocator, 0);
        var dominance_index: usize = 0;
        while (dominance_index < dominance_queue.items.len) : (dominance_index += 1) {
            const current_block = dominance_queue.items[dominance_index];
            const block = plan.blocks[current_block];
            for (block.successors[0..block.successor_count]) |successor| {
                if (successor >= plan.blocks.len) return error.UnsupportedChunk;
                if (successor == header or without_header[successor]) continue;
                without_header[successor] = true;
                try dominance_queue.append(allocator, successor);
            }
            for (graph.exceptional_targets) |et| {
                if (et.block != current_block) continue;
                if (et.target >= plan.blocks.len) return error.UnsupportedChunk;
                if (et.target == header or without_header[et.target]) continue;
                without_header[et.target] = true;
                try dominance_queue.append(allocator, et.target);
            }
        }
        for (graph.edges) |edge| {
            if (edge.to != header or edge.from == optimizer.Block.none) continue;
            if (edge.from >= plan.blocks.len) return error.UnsupportedChunk;
            if (plan.blocks[edge.from].start >= plan.blocks[header].start and without_header[edge.from])
                return error.UnsupportedChunk;
        }
    }

    const included = try allocator.alloc(bool, plan.blocks.len);
    defer allocator.free(included);
    @memset(included, false);
    included[header] = true;
    var block_queue: std.ArrayListUnmanaged(u32) = .empty;
    defer block_queue.deinit(allocator);
    for (graph.edges) |edge| {
        if (edge.to != header or edge.from == optimizer.Block.none) continue;
        if (edge.from >= plan.blocks.len) return error.UnsupportedChunk;
        if (plan.blocks[edge.from].start < plan.blocks[header].start) continue;
        if (!included[edge.from]) {
            included[edge.from] = true;
            try block_queue.append(allocator, edge.from);
        }
    }
    if (block_queue.items.len == 0) return error.UnsupportedChunk;
    var block_index: usize = 0;
    while (block_index < block_queue.items.len) : (block_index += 1) {
        const block = block_queue.items[block_index];
        for (graph.edges) |edge| {
            if (edge.to != block or edge.from == optimizer.Block.none or edge.from == header) continue;
            if (edge.from >= plan.blocks.len) return error.UnsupportedChunk;
            if (!included[edge.from]) {
                included[edge.from] = true;
                try block_queue.append(allocator, edge.from);
            }
        }
    }

    // Dropping an external edge (normal or exceptional) into a loop block
    // would make an irreducible region look single-entry. Refuse it before compacting.
    for (graph.edges) |edge| {
        if (edge.to >= included.len or !included[edge.to] or edge.to == header or
            edge.from == optimizer.Block.none)
            continue;
        if (edge.from >= included.len or !included[edge.from]) return error.UnsupportedChunk;
    }
    for (graph.exceptional_targets) |et| {
        if (et.target >= included.len or !included[et.target]) continue;
        if (et.block >= included.len or !included[et.block]) return error.UnsupportedChunk;
    }

    const live = try allocator.alloc(bool, graph.nodes.len);
    defer allocator.free(live);
    @memset(live, false);
    var value_queue: std.ArrayListUnmanaged(optimizer.ValueId) = .empty;
    defer value_queue.deinit(allocator);
    for (graph.nodes) |node| {
        if (node.block < included.len and included[node.block]) try value_queue.append(allocator, node.id);
    }
    for (graph.returns) |ret| {
        if (ret.block >= included.len) return error.UnsupportedChunk;
        if (included[ret.block]) try value_queue.append(allocator, ret.value);
    }
    for (graph.branches) |branch| {
        if (branch.block >= included.len) return error.UnsupportedChunk;
        if (included[branch.block]) try value_queue.append(allocator, branch.condition);
    }
    for (graph.frame_states) |state| {
        if (state.block >= included.len) return error.UnsupportedChunk;
        if (!included[state.block]) continue;
        const first: usize = state.first_value;
        const count: usize = state.local_count + state.stack_count;
        if (first > graph.frame_state_values.len or count > graph.frame_state_values.len - first)
            return error.UnsupportedChunk;
        try value_queue.appendSlice(allocator, graph.frame_state_values[first .. first + count]);
    }
    for (graph.edges) |edge| {
        if (edge.from == optimizer.Block.none or edge.from >= included.len or !included[edge.from]) continue;
        const first: usize = edge.first_argument;
        const count: usize = edge.argument_count;
        if (first > graph.edge_arguments.len or count > graph.edge_arguments.len - first)
            return error.UnsupportedChunk;
        try value_queue.appendSlice(allocator, graph.edge_arguments[first .. first + count]);
    }
    var value_index: usize = 0;
    while (value_index < value_queue.items.len) : (value_index += 1) {
        const id = value_queue.items[value_index];
        if (id >= graph.nodes.len) return error.UnsupportedChunk;
        if (live[id]) continue;
        live[id] = true;
        const node = graph.nodes[id];
        if (node.lhs != optimizer.ValueNode.none) try value_queue.append(allocator, node.lhs);
        if (node.rhs != optimizer.ValueNode.none) try value_queue.append(allocator, node.rhs);
        if (node.third != optimizer.ValueNode.none) try value_queue.append(allocator, node.third);
    }

    const remap = try allocator.alloc(optimizer.ValueId, graph.nodes.len);
    defer allocator.free(remap);
    @memset(remap, optimizer.ValueNode.none);
    var node_count: usize = 0;
    for (live, 0..) |is_live, old_id| {
        if (!is_live) continue;
        remap[old_id] = @intCast(node_count);
        node_count += 1;
    }
    if (node_count == 0 or node_count > jit.numeric_scratch_capacity) return error.UnsupportedChunk;
    const nodes = try allocator.alloc(optimizer.ValueNode, node_count);
    errdefer allocator.free(nodes);
    var next_node: usize = 0;
    for (graph.nodes, 0..) |old, old_id| {
        if (!live[old_id]) continue;
        var node = old;
        node.id = remap[old_id];
        if (node.lhs != optimizer.ValueNode.none) node.lhs = remap[node.lhs];
        if (node.rhs != optimizer.ValueNode.none) node.rhs = remap[node.rhs];
        if (node.third != optimizer.ValueNode.none) node.third = remap[node.third];
        nodes[next_node] = node;
        next_node += 1;
    }

    var edge_list: std.ArrayListUnmanaged(optimizer.Edge) = .empty;
    errdefer edge_list.deinit(allocator);
    var edge_arguments: std.ArrayListUnmanaged(optimizer.ValueId) = .empty;
    errdefer edge_arguments.deinit(allocator);
    var edge_states: std.ArrayListUnmanaged(optimizer.EdgeState) = .empty;
    errdefer edge_states.deinit(allocator);
    for (graph.edges, 0..) |edge, edge_index| {
        if (edge.from == optimizer.Block.none or edge.from >= included.len or !included[edge.from]) continue;
        const first: usize = edge.first_argument;
        const count: usize = edge.argument_count;
        if (first > graph.edge_arguments.len or count > graph.edge_arguments.len - first)
            return error.UnsupportedChunk;
        const compact_first: u32 = @intCast(edge_arguments.items.len);
        for (graph.edge_arguments[first .. first + count]) |value| {
            if (value >= remap.len or remap[value] == optimizer.ValueNode.none) return error.UnsupportedChunk;
            try edge_arguments.append(allocator, remap[value]);
        }
        try edge_list.append(allocator, .{
            .from = edge.from,
            .to = edge.to,
            .first_argument = compact_first,
            .argument_count = edge.argument_count,
            .kind = edge.kind,
        });
        const old_state = graph.edge_states[edge_index];
        if (old_state.from != edge.from or old_state.to != edge.to or
            old_state.local_count + old_state.stack_count != edge.argument_count)
            return error.UnsupportedChunk;
        var state = old_state;
        state.first_value = compact_first;
        try edge_states.append(allocator, state);
    }

    var returns: std.ArrayListUnmanaged(optimizer.ReturnValue) = .empty;
    errdefer returns.deinit(allocator);
    for (graph.returns) |old| {
        if (!included[old.block]) continue;
        if (old.value >= remap.len or remap[old.value] == optimizer.ValueNode.none)
            return error.UnsupportedChunk;
        var ret = old;
        ret.value = remap[old.value];
        try returns.append(allocator, ret);
    }
    var branches: std.ArrayListUnmanaged(optimizer.BranchValue) = .empty;
    errdefer branches.deinit(allocator);
    for (graph.branches) |old| {
        if (!included[old.block]) continue;
        if (old.condition >= remap.len or remap[old.condition] == optimizer.ValueNode.none)
            return error.UnsupportedChunk;
        var branch = old;
        branch.condition = remap[old.condition];
        try branches.append(allocator, branch);
    }
    var frame_states: std.ArrayListUnmanaged(optimizer.FrameState) = .empty;
    errdefer frame_states.deinit(allocator);
    var frame_state_values: std.ArrayListUnmanaged(optimizer.ValueId) = .empty;
    errdefer frame_state_values.deinit(allocator);
    for (graph.frame_states) |old| {
        if (!included[old.block]) continue;
        const first: usize = old.first_value;
        const count: usize = old.local_count + old.stack_count;
        if (first > graph.frame_state_values.len or count > graph.frame_state_values.len - first)
            return error.UnsupportedChunk;
        var state = old;
        state.first_value = @intCast(frame_state_values.items.len);
        for (graph.frame_state_values[first .. first + count]) |value| {
            if (value >= remap.len or remap[value] == optimizer.ValueNode.none) return error.UnsupportedChunk;
            try frame_state_values.append(allocator, remap[value]);
        }
        try frame_states.append(allocator, state);
    }
    var exceptional_targets: std.ArrayListUnmanaged(optimizer.ExceptionalTarget) = .empty;
    errdefer exceptional_targets.deinit(allocator);
    for (graph.exceptional_targets) |target| {
        if (target.block >= included.len) return error.UnsupportedChunk;
        if (included[target.block]) try exceptional_targets.append(allocator, target);
    }

    const owned_edges = try edge_list.toOwnedSlice(allocator);
    errdefer allocator.free(owned_edges);
    const owned_edge_arguments = try edge_arguments.toOwnedSlice(allocator);
    errdefer allocator.free(owned_edge_arguments);
    const owned_edge_states = try edge_states.toOwnedSlice(allocator);
    errdefer allocator.free(owned_edge_states);
    const owned_returns = try returns.toOwnedSlice(allocator);
    errdefer allocator.free(owned_returns);
    const owned_branches = try branches.toOwnedSlice(allocator);
    errdefer allocator.free(owned_branches);
    const owned_frame_states = try frame_states.toOwnedSlice(allocator);
    errdefer allocator.free(owned_frame_states);
    const owned_frame_state_values = try frame_state_values.toOwnedSlice(allocator);
    errdefer allocator.free(owned_frame_state_values);
    const handlers = try allocator.dupe(optimizer.HandlerState, graph.handler_states);
    errdefer allocator.free(handlers);
    const owned_exceptional_targets = try exceptional_targets.toOwnedSlice(allocator);
    errdefer allocator.free(owned_exceptional_targets);
    const blocks = try allocator.dupe(optimizer.Block, plan.blocks);
    errdefer allocator.free(blocks);
    const instructions = try allocator.dupe(optimizer.Instruction, plan.instructions);
    errdefer allocator.free(instructions);
    const result: optimizer.Plan = .{
        .allocator = allocator,
        .blocks = blocks,
        .instructions = instructions,
        .graph = .{
            .allocator = allocator,
            .nodes = nodes,
            .canonical_locals = graph.canonical_locals,
            .edges = owned_edges,
            .edge_arguments = owned_edge_arguments,
            .returns = owned_returns,
            .branches = owned_branches,
            .frame_states = owned_frame_states,
            .frame_state_values = owned_frame_state_values,
            .handler_states = handlers,
            .edge_states = owned_edge_states,
            .exceptional_targets = owned_exceptional_targets,
        },
    };
    if (builtin.is_test) try result.verifyForTesting(.region);
    return result;
}

const ValueType = enum { number, boolean, other, location };

const NativeOperationStepMode = enum { deterministic, block_local };

fn operationMayConsumeChildSteps(op: bc.Op) bool {
    return switch (op) {
        .load_const, .load_this, .load_new_target, .load_upval, .load_upval_mapped, .load_upval_lexical, .store_upval, .store_upval_mapped, .store_upval_lexical, .new_object, .new_array, .array_append, .array_append_hole, .tail_call, .tail_call_eval, .tail_call_eval_with_this, .tail_call_method, .tail_call_with_this, .tail_call_spread, .tail_call_with_this_spread => false,
        else => true,
    };
}

fn stageNativeOperationDescriptors(
    chunk: *const bc.Chunk,
    plan: *const optimizer.Plan,
    graph: *const optimizer.ValueGraph,
    aliases: [jit.numeric_scratch_capacity]optimizer.ValueId,
    allocator: std.mem.Allocator,
    operations: *std.ArrayListUnmanaged(Operation),
    scratch_slots: *usize,
    step_mode: NativeOperationStepMode,
    state_deopt_indexes: ?[]const u16,
    numeric_results: ?[]const bool,
    whole_steps: u32,
    block_windows: ?[]const u32,
) ![]jit.NativeOperationDescriptor {
    var descriptors: std.ArrayListUnmanaged(jit.NativeOperationDescriptor) = .empty;
    errdefer descriptors.deinit(allocator);
    var previous_runtime_steps: u32 = 0;
    var previous_block_steps: []u32 = if (step_mode == .block_local)
        try allocator.alloc(u32, plan.blocks.len)
    else
        &.{};
    defer if (previous_block_steps.len != 0) allocator.free(previous_block_steps);
    @memset(previous_block_steps, 0);
    for (graph.frame_states, 0..) |state, state_index| {
        if (state.kind != .call and state.kind != .effect) continue;
        if (state.origin >= chunk.code.items.len) return error.UnsupportedChunk;
        const inst = chunk.code.items[state.origin];
        const input_count = optimizer.nativeOperationInputCount(inst) orelse return error.UnsupportedChunk;
        if (input_count > state.stack_count) return error.UnsupportedChunk;
        const stack_start: usize = state.first_value + state.local_count;
        const source_start = stack_start + state.stack_count - input_count;
        var exceptional_target: u16 = jit.NativeOperationDescriptor.none;
        for (graph.exceptional_targets, 0..) |target, index| {
            if (target.block == state.block and target.origin == state.origin) {
                if (exceptional_target != jit.NativeOperationDescriptor.none) return error.UnsupportedChunk;
                exceptional_target = std.math.cast(u16, index) orelse return error.UnsupportedChunk;
            }
        }
        var runtime_operation: ?*Operation = null;
        for (operations.items) |*operation| {
            if (operation.kind != .runtime_operation or operation.block != state.block or
                operation.immediate != state.origin) continue;
            if (runtime_operation != null) return error.UnsupportedChunk;
            runtime_operation = operation;
        }
        if (step_mode == .block_local and runtime_operation == null) continue;
        const first_input: usize = if (runtime_operation) |operation| runtime: {
            if (inst.op == .to_numeric or inst.op == .neg or inst.op == .pos or inst.op == .not or
                inst.op == .typeof_op or inst.op == .inc or inst.op == .dec or inst.op == .bit_not or
                inst.op == .to_string or inst.op == .to_property_key or inst.op == .get_prop or
                inst.op == .private_in)
            {
                if (input_count != 1) return error.UnsupportedChunk;
                const source = try resolveAlias(graph.frame_state_values[source_start], aliases);
                if (source != operation.lhs) return error.UnsupportedChunk;
                break :runtime source;
            }
            if ((inst.op == .get_index or inst.op == .set_prop or inst.op == .add or
                inst.op == .sub or inst.op == .mul or inst.op == .div or inst.op == .mod or
                inst.op == .lt or inst.op == .le or inst.op == .gt or inst.op == .ge or
                inst.op == .eq or inst.op == .neq or inst.op == .eq_strict or inst.op == .neq_strict or
                inst.op == .pow or
                inst.op == .bit_and or inst.op == .bit_or or inst.op == .bit_xor or
                inst.op == .shl or inst.op == .shr or inst.op == .ushr or inst.op == .in_op or
                inst.op == .instance_of) and input_count == 2) break :runtime operation.lhs;
            if (inst.op == .set_index and input_count == 3) break :runtime operation.lhs;
            if (inst.op == .enum_keys or inst.op == .enum_next or inst.op == .enum_end_completion)
                break :runtime operation.lhs;
            if (inst.op == .call or inst.op == .call_eval or inst.op == .call_method or
                inst.op == .call_spread or inst.op == .call_eval_spread or
                inst.op == .call_with_this_spread or inst.op == .call_with_this or
                inst.op == .new_call or inst.op == .new_spread or inst.op == .tail_call or
                inst.op == .tail_call_eval or inst.op == .tail_call_method or
                inst.op == .tail_call_with_this or inst.op == .tail_call_spread or
                inst.op == .tail_call_with_this_spread)
                break :runtime operation.lhs;
            if (inst.op == .load_const or inst.op == .enter_block or inst.op == .exit_block or inst.op == .prepare_class_heritage or inst.op == .prepare_class_private_environment or inst.op == .eval_class or inst.op == .load_var_or_undef or inst.op == .store_var or inst.op == .def_var or inst.op == .def_lex or inst.op == .init_declarations or inst.op == .copy_annex_b or inst.op == .resolve_binding_ref or inst.op == .load_binding_ref or inst.op == .clear_binding_ref or inst.op == .store_binding_ref or
                inst.op == .load_upval or inst.op == .load_upval_mapped or inst.op == .load_upval_lexical or
                inst.op == .store_upval or inst.op == .store_upval_mapped or inst.op == .store_upval_lexical or
                inst.op == .load_var or inst.op == .load_this or inst.op == .load_new_target or
                inst.op == .new_object or inst.op == .new_array or inst.op == .init_prop or
                inst.op == .init_proto or inst.op == .init_prop_computed or inst.op == .init_spread or
                inst.op == .init_getter or inst.op == .init_setter or inst.op == .array_append or
                inst.op == .make_closure or inst.op == .load_local or inst.op == .load_local_mapped or inst.op == .load_local_lexical or inst.op == .store_local or inst.op == .store_local_mapped or inst.op == .store_local_lexical or inst.op == .init_local_lexical or inst.op == .array_spread or inst.op == .array_append_hole or inst.op == .iter_of or inst.op == .assert_iter_result or inst.op == .iter_close or inst.op == .iter_close_completion or
                inst.op == .iter_of_record or inst.op == .iter_step or inst.op == .iter_materialize)
                break :runtime operation.lhs;
            return error.UnsupportedChunk;
        } else staged: {
            if (scratch_slots.* + input_count > jit.numeric_scratch_capacity) return error.UnsupportedChunk;
            const first = scratch_slots.*;
            for (0..input_count) |input| {
                const source = try resolveAlias(graph.frame_state_values[source_start + input], aliases);
                try operations.append(allocator, .{
                    .kind = .copy,
                    .destination = @intCast(scratch_slots.*),
                    .block = state.block,
                    .lhs = @intCast(source),
                    .origin = state.origin,
                });
                scratch_slots.* += 1;
            }
            break :staged first;
        };
        var step_delta: u16 = 0;
        var absolute_steps: u32 = 0;
        if (runtime_operation != null) {
            const block = plan.blocks[state.block];
            if (state.origin < block.start) return error.UnsupportedChunk;
            absolute_steps = if (step_mode == .block_local)
                std.math.add(u32, state.origin - block.start, 1) catch return error.UnsupportedChunk
            else
                try deterministicPrefixSteps(plan, state.block, state.origin - block.start + 1);
            const previous = if (step_mode == .block_local)
                previous_block_steps[state.block]
            else
                previous_runtime_steps;
            if (absolute_steps <= previous) return error.UnsupportedChunk;
            step_delta = std.math.cast(u16, absolute_steps - previous) orelse return error.UnsupportedChunk;
            if (step_mode == .block_local)
                previous_block_steps[state.block] = absolute_steps
            else
                previous_runtime_steps = absolute_steps;
        }
        var continuation_index: u16 = jit.NativeOperationDescriptor.none;
        var continuation_steps: u32 = 0;
        if (runtime_operation != null and operationMayConsumeChildSteps(inst.op)) {
            for (graph.frame_states, 0..) |next, next_index| {
                if (next.kind != .continuation or next.block != state.block or next.origin != state.origin + 1) continue;
                if (continuation_index != jit.NativeOperationDescriptor.none) return error.UnsupportedChunk;
                continuation_index = if (state_deopt_indexes) |indexes| indexes[next_index] else std.math.cast(u16, next_index) orelse return error.UnsupportedChunk;
                if (continuation_index == jit.NativeOperationDescriptor.none) return error.UnsupportedChunk;
            }
            if (continuation_index != jit.NativeOperationDescriptor.none) {
                const window = if (block_windows) |windows| windows[state.block] else whole_steps;
                if (absolute_steps > window) return error.UnsupportedChunk;
                continuation_steps = window - absolute_steps;
            }
        }
        const descriptor_index = std.math.cast(u32, descriptors.items.len) orelse return error.UnsupportedChunk;
        const literal_flags = switch (inst.op) {
            .init_prop => inst.b,
            .init_prop_computed => inst.a,
            else => 0,
        };
        const function_flags: u16 =
            (if (literal_flags & bc.literal_function_method != 0) jit.NativeOperationDescriptor.literal_function_method else @as(u16, 0)) |
            (if (literal_flags & bc.literal_function_anonymous != 0) jit.NativeOperationDescriptor.literal_function_anonymous else @as(u16, 0));
        try descriptors.append(allocator, .{
            .bytecode_op = std.math.cast(u16, @backingInt(inst.op)) orelse return error.UnsupportedChunk,
            .first_input = @intCast(first_input),
            .input_count = @intCast(input_count),
            .exceptional_target = exceptional_target,
            .deopt_index = if (state_deopt_indexes) |indexes| deopt: {
                if (state_index >= indexes.len or indexes[state_index] == std.math.maxInt(u16))
                    return error.UnsupportedChunk;
                break :deopt indexes[state_index];
            } else std.math.cast(u16, state_index) orelse return error.UnsupportedChunk,
            .step_delta = step_delta,
            .flags = function_flags | (if (numeric_results) |required|
                if (runtime_operation) |operation|
                    if (operation.destination < required.len and required[operation.destination])
                        jit.NativeOperationDescriptor.numeric_result
                    else
                        0
                else
                    0
            else
                0),
            .origin = state.origin,
            .operand_a = inst.a,
            .operand_b = inst.b,
            .continuation_deopt_index = continuation_index,
            .continuation_steps = continuation_steps,
            .block_prefix_steps = state.origin - plan.blocks[state.block].start + 1,
            .result_count = switch (inst.op) {
                .enum_keys => 3,
                .enum_next => 4,
                .enum_end_completion => 0,
                .prepare_class_heritage => 2,
                .iter_of_record => 2,
                .iter_step => 3,
                .enter_block, .exit_block, .prepare_class_private_environment => 0,
                else => 1,
            },
        });
        if (runtime_operation) |operation| {
            operation.immediate = descriptor_index;
            for (operations.items) |*result| if (result.kind == .runtime_result and
                result.block == state.block and result.origin == state.origin)
            {
                result.immediate = descriptor_index;
            };
        }
    }
    return descriptors.toOwnedSlice(allocator);
}

fn lowerNativeExceptionalTargets(
    plan: *const optimizer.Plan,
    allocator: std.mem.Allocator,
) ![]jit.NativeExceptionalTarget {
    const graph = &plan.graph;
    const targets = try allocator.alloc(jit.NativeExceptionalTarget, graph.exceptional_targets.len);
    errdefer allocator.free(targets);
    for (graph.exceptional_targets, targets) |target, *lowered| {
        if (target.target >= plan.blocks.len or target.unwind_stack_depth > std.math.maxInt(u16) or
            target.target_stack_depth > std.math.maxInt(u16) or target.handler_count > std.math.maxInt(u16) or
            target.first_handler > graph.handler_states.len or
            target.handler_count > graph.handler_states.len - target.first_handler)
            return error.UnsupportedChunk;
        lowered.* = .{
            .target_ip = plan.blocks[target.target].start,
            .first_handler = target.first_handler,
            .unwind_stack_depth = @intCast(target.unwind_stack_depth),
            .target_stack_depth = @intCast(target.target_stack_depth),
            .handler_count = @intCast(target.handler_count),
            .kind = switch (target.kind) {
                .catch_ => .catch_,
                .finally_ => .finally_,
                .normal => return error.UnsupportedChunk,
            },
        };
    }
    return targets;
}

fn deterministicPathSteps(
    plan: *const optimizer.Plan,
    target_block: u32,
    target_steps: u32,
) error{UnsupportedChunk}!u32 {
    return deterministicSteps(plan, target_block, target_steps, false);
}

fn deterministicPrefixSteps(
    plan: *const optimizer.Plan,
    target_block: u32,
    target_steps: u32,
) error{UnsupportedChunk}!u32 {
    return deterministicSteps(plan, target_block, target_steps, true);
}

fn deterministicSteps(
    plan: *const optimizer.Plan,
    target_block: u32,
    target_steps: u32,
    allow_target_successors: bool,
) error{UnsupportedChunk}!u32 {
    const graph = &plan.graph;
    var entry_count: usize = 0;
    for (graph.edges) |edge| if (edge.from == optimizer.Block.none and edge.to == 0) {
        entry_count += 1;
    };
    if (entry_count != 1 or target_block >= plan.blocks.len or target_steps > plan.blocks[target_block].instruction_count)
        return error.UnsupportedChunk;

    var current: u32 = 0;
    var traversed: usize = 0;
    var steps: u32 = 0;
    while (traversed <= plan.blocks.len) : (traversed += 1) {
        // A runtime operation in the common prefix owns a deterministic step
        // count even when control branches after it. Only predecessors must be
        // single-path; successors are irrelevant until the operation returns.
        if (current == target_block and allow_target_successors)
            return std.math.add(u32, steps, target_steps) catch error.UnsupportedChunk;
        var outgoing: ?optimizer.Edge = null;
        for (graph.edges) |edge| if (edge.from == current) {
            if (outgoing != null) return error.UnsupportedChunk;
            outgoing = edge;
        };
        if (current == target_block) {
            if (outgoing != null or traversed + 1 != graph.edges.len) return error.UnsupportedChunk;
            return std.math.add(u32, steps, target_steps) catch error.UnsupportedChunk;
        }
        steps = std.math.add(u32, steps, plan.blocks[current].instruction_count) catch
            return error.UnsupportedChunk;
        const edge = outgoing orelse return error.UnsupportedChunk;
        if (edge.to >= plan.blocks.len) return error.UnsupportedChunk;
        current = edge.to;
    }
    return error.UnsupportedChunk;
}

fn frameStateHasRuntimeValue(graph: *const optimizer.ValueGraph, state: optimizer.FrameState) bool {
    if (state.kind != .effect and state.kind != .call) return false;
    for (graph.nodes) |node| if ((node.kind == .load_capture or node.kind == .store_capture or node.kind == .load_var_or_undef or node.kind == .store_var or node.kind == .def_var or node.kind == .def_lex or node.kind == .init_declarations or node.kind == .copy_annex_b or node.kind == .resolve_binding_ref or node.kind == .load_binding_ref or node.kind == .clear_binding_ref or node.kind == .store_binding_ref or node.kind == .to_numeric or node.kind == .neg or node.kind == .pos or
        node.kind == .not or node.kind == .typeof_op or node.kind == .inc or node.kind == .dec or
        node.kind == .bit_not or node.kind == .to_string or node.kind == .to_property_key or
        node.kind == .get_prop or node.kind == .get_index or node.kind == .add or
        node.kind == .sub or node.kind == .mul or node.kind == .div or node.kind == .mod or
        node.kind == .lt or node.kind == .le or node.kind == .gt or node.kind == .ge or
        node.kind == .eq or node.kind == .neq or node.kind == .eq_strict or node.kind == .neq_strict or
        node.kind == .pow or
        node.kind == .bit_and or node.kind == .bit_or or node.kind == .bit_xor or
        node.kind == .shl or node.kind == .shr or node.kind == .ushr or
        node.kind == .set_prop or node.kind == .set_index or node.kind == .in_op or
        node.kind == .instance_of or node.kind == .private_in or node.kind == .enter_block or
        node.kind == .exit_block or node.kind == .prepare_class_heritage or
        node.kind == .prepare_class_private_environment or node.kind == .eval_class or
        node.kind == .class_result or node.kind == .iter_result or node.kind == .iter_of_record or
        node.kind == .iter_step or node.kind == .iter_materialize or node.kind == .call or
        node.kind == .call_eval or node.kind == .call_method or node.kind == .call_spread or
        node.kind == .call_eval_spread or node.kind == .call_with_this_spread or
        node.kind == .call_with_this or node.kind == .construct or node.kind == .construct_spread or
        node.kind == .new_object or node.kind == .new_array or node.kind == .init_prop or
        node.kind == .init_proto or node.kind == .init_prop_computed or node.kind == .init_spread or
        node.kind == .init_getter or node.kind == .init_setter or node.kind == .array_append or
        node.kind == .load_managed_constant or node.kind == .make_closure or node.kind == .load_frame or node.kind == .store_frame or node.kind == .init_frame or node.kind == .array_spread or node.kind == .array_append_hole or node.kind == .iter_of or node.kind == .assert_iter_result or node.kind == .iter_close or node.kind == .iter_close_completion or node.kind == .enum_keys or node.kind == .enum_next or node.kind == .enum_end_completion) and
        node.block == state.block and
        node.origin == state.origin)
    {
        return true;
    };
    return false;
}

pub fn lower(chunk: *const bc.Chunk, plan: *const optimizer.Plan, allocator: std.mem.Allocator) !Program {
    const graph = &plan.graph;
    if (graph.nodes.len == 0 or graph.nodes.len > jit.numeric_scratch_capacity or chunk.local_count > 64 or
        graph.branches.len > 1)
        return error.UnsupportedChunk;
    var scratch_slots = graph.nodes.len;

    var aliases: [jit.numeric_scratch_capacity]optimizer.ValueId = @splat(optimizer.ValueNode.none);
    var types: [jit.numeric_scratch_capacity]ValueType = @splat(.other);
    var block_arg_ordinals = try allocator.alloc(u32, plan.blocks.len);
    defer allocator.free(block_arg_ordinals);
    @memset(block_arg_ordinals, 0);
    for (graph.nodes) |node| if (node.kind == .block_argument) {
        if (node.block >= block_arg_ordinals.len) return error.UnsupportedChunk;
        const ordinal: usize = block_arg_ordinals[node.block];
        block_arg_ordinals[node.block] += 1;
        var incoming: ?optimizer.Edge = null;
        var incoming_count: usize = 0;
        for (graph.edges) |edge| if (edge.to == node.block) {
            incoming_count += 1;
            incoming = edge;
        };
        const edge = incoming orelse return error.UnsupportedChunk;
        // A merge owns a scratch slot. Each predecessor writes it on its edge,
        // so recovery never aliases the unselected arm.
        if (incoming_count > 1) continue;
        if (ordinal >= edge.argument_count) return error.UnsupportedChunk;
        aliases[node.id] = graph.edge_arguments[edge.first_argument + ordinal];
    };

    var operations: std.ArrayListUnmanaged(Operation) = .empty;
    errdefer operations.deinit(allocator);
    var required_numeric_slots: u64 = 0;
    var numeric_inputs: [jit.numeric_scratch_capacity]bool = @splat(false);
    for (graph.nodes) |node| switch (node.kind) {
        .add, .sub, .mul, .div, .mod, .lt, .le, .gt, .ge, .eq, .neq, .eq_strict, .neq_strict => {
            if (chunk.optimizerBinaryRequiresRuntime(node.origin)) continue;
            numeric_inputs[try resolveAlias(node.lhs, aliases)] = true;
            numeric_inputs[try resolveAlias(node.rhs, aliases)] = true;
        },
        else => {},
    };
    for (graph.nodes) |node| switch (node.kind) {
        .block_argument => {},
        // A value from an interpreter-owned operation the graph does not model
        // (a regex literal or a managed constant). There is no data flow to
        // lower, so refuse the chunk rather than speculate on an opaque value.
        // Global-scope identifier reads used to land here, which kept every
        // global-rooted function — the whole of `return typeof String.raw;` —
        // out of the tier; they are now modelled as `.load_var` and staged as
        // zero-input runtime operations.
        .interpreter_value => return error.UnsupportedChunk,
        .branch_predicate => {
            types[node.id] = .boolean;
            try operations.append(allocator, .{ .kind = .branch_predicate, .destination = @intCast(node.id), .block = node.block, .lhs = @intCast(try resolveAlias(node.lhs, aliases)), .immediate = node.immediate, .origin = node.origin });
        },
        .binding_base => {
            types[node.id] = .other;
            try operations.append(allocator, .{ .kind = .runtime_base, .destination = @intCast(node.id), .block = node.block, .lhs = @intCast(node.lhs), .origin = node.origin });
        },
        .frame_slot => {
            if (!graph.canonical_locals or node.immediate >= chunk.local_count) return error.UnsupportedChunk;
            types[node.id] = .location;
            try operations.append(allocator, .{ .kind = .frame_slot, .destination = @intCast(node.id), .block = node.block, .immediate = node.immediate, .origin = node.origin });
        },
        .argument => {
            if (node.immediate >= chunk.param_count or node.immediate >= 64) return error.UnsupportedChunk;
            if (numeric_inputs[node.id]) required_numeric_slots |= @as(u64, 1) << @intCast(node.immediate);
            types[node.id] = if (numeric_inputs[node.id]) .number else .other;
            try operations.append(allocator, .{
                .kind = .argument,
                .destination = @intCast(node.id),
                .block = node.block,
                .immediate = node.immediate,
                .origin = node.origin,
            });
        },
        .constant => {
            const constant = Value.fromRawBits(node.immediate);
            types[node.id] = if (constant.isNumber()) .number else if (constant.isBoolean()) .boolean else .other;
            try operations.append(allocator, .{
                .kind = .constant,
                .destination = @intCast(node.id),
                .block = node.block,
                .immediate = node.immediate,
                .origin = node.origin,
            });
        },
        .undefined => {
            types[node.id] = .other;
            try operations.append(allocator, .{
                .kind = .constant,
                .destination = @intCast(node.id),
                .block = node.block,
                .immediate = Value.undef().rawBits(),
                .origin = node.origin,
            });
        },
        .null => {
            types[node.id] = .other;
            try operations.append(allocator, .{
                .kind = .constant,
                .destination = @intCast(node.id),
                .block = node.block,
                .immediate = Value.nul().rawBits(),
                .origin = node.origin,
            });
        },
        .true, .false => {
            types[node.id] = .boolean;
            try operations.append(allocator, .{
                .kind = .constant,
                .destination = @intCast(node.id),
                .block = node.block,
                .immediate = Value.boolVal(node.kind == .true).rawBits(),
                .origin = node.origin,
            });
        },
        .add, .sub, .mul, .div, .mod, .lt, .le, .gt, .ge, .eq, .neq, .eq_strict, .neq_strict => {
            const lhs = try resolveAlias(node.lhs, aliases);
            const rhs = try resolveAlias(node.rhs, aliases);
            // Mirrors the graph's own decision exactly — same helper, same
            // unresolved operand ids — so a binary the graph gave an effect
            // frame state always finds its staged descriptor here (#457).
            if (chunk.optimizerBinaryRequiresRuntime(node.origin) or
                optimizer.binaryNeedsRuntimeOperands(graph.nodes, node.lhs, node.rhs))
            {
                if (scratch_slots + 2 > jit.numeric_scratch_capacity) return error.UnsupportedChunk;
                const first_input = scratch_slots;
                for ([_]optimizer.ValueId{ lhs, rhs }) |source| {
                    try operations.append(allocator, .{
                        .kind = .copy,
                        .destination = @intCast(scratch_slots),
                        .block = node.block,
                        .lhs = @intCast(source),
                        .origin = node.origin,
                    });
                    scratch_slots += 1;
                }
                types[node.id] = switch (node.kind) {
                    .lt, .le, .gt, .ge, .eq, .neq, .eq_strict, .neq_strict => .boolean,
                    else => .other,
                };
                try operations.append(allocator, .{
                    .kind = .runtime_operation,
                    .destination = @intCast(node.id),
                    .block = node.block,
                    .lhs = @intCast(first_input),
                    .immediate = node.origin,
                    .origin = node.origin,
                });
                continue;
            }
            // The architecture-neutral graph must conservatively mark
            // parameter operations effectful because it has no type guards.
            // This lowering installs Number guards for every live argument,
            // making these primitive operations side-effect free.
            if (types[lhs] != .number or types[rhs] != .number) return error.UnsupportedChunk;
            const kind: OperationKind = switch (node.kind) {
                .add => .add,
                .sub => .sub,
                .mul => .mul,
                .div => .div,
                .lt => .lt,
                .le => .le,
                .gt => .gt,
                .ge => .ge,
                .eq, .eq_strict => .eq,
                .neq, .neq_strict => .neq,
                .mod => .mod,
                else => unreachable,
            };
            types[node.id] = switch (kind) {
                .lt, .le, .gt, .ge, .eq, .neq => .boolean,
                else => .number,
            };
            try operations.append(allocator, .{
                .kind = kind,
                .destination = @intCast(node.id),
                .block = node.block,
                .lhs = @intCast(lhs),
                .rhs = @intCast(rhs),
                .origin = node.origin,
            });
        },
        .to_numeric, .neg, .pos, .not, .typeof_op, .inc, .dec, .bit_not, .to_string, .to_property_key, .get_prop, .private_in => {
            const input = try resolveAlias(node.lhs, aliases);
            types[node.id] = if (node.kind == .not or node.kind == .private_in)
                .boolean
            else if (node.kind == .pos)
                .number
            else
                .other;
            try operations.append(allocator, .{
                .kind = .runtime_operation,
                .destination = @intCast(node.id),
                .block = node.block,
                .lhs = @intCast(input),
                .immediate = node.origin,
                .origin = node.origin,
            });
        },
        .get_index, .set_prop, .set_index, .pow, .bit_and, .bit_or, .bit_xor, .shl, .shr, .ushr, .in_op, .instance_of => {
            const input_count: usize = if (node.kind == .set_index) 3 else 2;
            if (scratch_slots + input_count > jit.numeric_scratch_capacity) return error.UnsupportedChunk;
            const first_input = scratch_slots;
            const inputs = [_]optimizer.ValueId{ node.lhs, node.rhs, node.third };
            for (inputs[0..input_count]) |input| {
                const source = try resolveAlias(input, aliases);
                try operations.append(allocator, .{
                    .kind = .copy,
                    .destination = @intCast(scratch_slots),
                    .block = node.block,
                    .lhs = @intCast(source),
                    .origin = node.origin,
                });
                scratch_slots += 1;
            }
            types[node.id] = if (node.kind == .in_op or node.kind == .instance_of) .boolean else .other;
            try operations.append(allocator, .{
                .kind = .runtime_operation,
                .destination = @intCast(node.id),
                .block = node.block,
                .lhs = @intCast(first_input),
                .immediate = node.origin,
                .origin = node.origin,
            });
        },
        .load_managed_constant, .make_closure, .load_frame, .store_frame, .init_frame, .iter_of, .assert_iter_result, .iter_close, .iter_close_completion, .iter_of_record, .iter_step, .iter_materialize, .enum_keys, .enum_next, .enum_end_completion, .enter_block, .exit_block, .prepare_class_heritage, .prepare_class_private_environment, .eval_class, .load_var_or_undef, .store_var, .def_var, .def_lex, .init_declarations, .copy_annex_b, .resolve_binding_ref, .load_binding_ref, .clear_binding_ref, .store_binding_ref, .load_var, .load_this, .load_new_target, .load_capture, .store_capture, .new_object, .new_array, .init_prop, .init_proto, .init_prop_computed, .init_spread, .init_getter, .init_setter, .array_append, .array_spread, .array_append_hole => {
            var state: ?optimizer.FrameState = null;
            for (graph.frame_states) |candidate| if (candidate.kind == .effect and
                candidate.block == node.block and candidate.origin == node.origin)
            {
                if (state != null) return error.UnsupportedChunk;
                state = candidate;
            };
            const effect_state = state orelse return error.UnsupportedChunk;
            if (node.origin >= chunk.code.items.len) return error.UnsupportedChunk;
            const input_count = optimizer.nativeOperationInputCount(chunk.code.items[node.origin]) orelse
                return error.UnsupportedChunk;
            if (input_count > effect_state.stack_count or
                scratch_slots + input_count > jit.numeric_scratch_capacity)
                return error.UnsupportedChunk;
            const first_input = scratch_slots;
            const stack_start: usize = effect_state.first_value + effect_state.local_count;
            const source_start = stack_start + effect_state.stack_count - input_count;
            for (0..input_count) |input| {
                const source = try resolveAlias(graph.frame_state_values[source_start + input], aliases);
                try operations.append(allocator, .{
                    .kind = .copy,
                    .destination = @intCast(scratch_slots),
                    .block = node.block,
                    .lhs = @intCast(source),
                    .origin = node.origin,
                });
                scratch_slots += 1;
            }
            types[node.id] = .other;
            try operations.append(allocator, .{
                .kind = .runtime_operation,
                .destination = @intCast(node.id),
                .block = node.block,
                .lhs = @intCast(first_input),
                .immediate = node.origin,
                .origin = node.origin,
            });
        },
        .enum_result, .class_result, .iter_result => {
            if (node.immediate >= 4) return error.UnsupportedChunk;
            types[node.id] = .other;
            try operations.append(allocator, .{
                .kind = .runtime_result,
                .destination = @intCast(node.id),
                .block = node.block,
                .lhs = @intCast(node.immediate),
                .origin = node.origin,
            });
        },
        .call, .call_eval, .call_method, .call_spread, .call_eval_spread, .call_with_this_spread, .call_with_this, .construct, .construct_spread => {
            var state: ?optimizer.FrameState = null;
            for (graph.frame_states) |candidate| if (candidate.kind == .call and
                candidate.block == node.block and candidate.origin == node.origin)
            {
                if (state != null) return error.UnsupportedChunk;
                state = candidate;
            };
            const call_state = state orelse return error.UnsupportedChunk;
            if (node.origin >= chunk.code.items.len) return error.UnsupportedChunk;
            const input_count = optimizer.nativeOperationInputCount(chunk.code.items[node.origin]) orelse
                return error.UnsupportedChunk;
            if (input_count > call_state.stack_count or
                scratch_slots + input_count > jit.numeric_scratch_capacity)
                return error.UnsupportedChunk;
            const first_input = scratch_slots;
            const stack_start: usize = call_state.first_value + call_state.local_count;
            const source_start = stack_start + call_state.stack_count - input_count;
            for (0..input_count) |input| {
                const source = try resolveAlias(graph.frame_state_values[source_start + input], aliases);
                try operations.append(allocator, .{
                    .kind = .copy,
                    .destination = @intCast(scratch_slots),
                    .block = node.block,
                    .lhs = @intCast(source),
                    .origin = node.origin,
                });
                scratch_slots += 1;
            }
            types[node.id] = .other;
            try operations.append(allocator, .{
                .kind = .runtime_operation,
                .destination = @intCast(node.id),
                .block = node.block,
                .lhs = @intCast(first_input),
                .immediate = node.origin,
                .origin = node.origin,
            });
        },
    };

    var result: optimizer.ValueId = 0;
    var branch_selection: ?BranchSelection = null;
    var side_exit: ?SideExit = null;
    var side_exit_branch: ?SideExitBranch = null;
    var finally_dispatch: ?FinallyDispatch = null;
    var completion_origin: ?u32 = null;
    var bytecode_steps: u32 = 0;
    var deterministic_path = false;
    if (graph.branches.len == 0) {
        if (graph.returns.len == 1) {
            result = try resolveAlias(graph.returns[0].value, aliases);
            completion_origin = graph.returns[0].origin;
            const return_block = plan.blocks[graph.returns[0].block];
            bytecode_steps = try deterministicPathSteps(
                plan,
                graph.returns[0].block,
                graph.returns[0].origin - return_block.start + 1,
            );
            deterministic_path = true;
        } else if (graph.returns.len == 0) {
            var terminal_index: ?u16 = null;
            if (plan.entry_region_exit) |exit_ip| for (graph.frame_states, 0..) |state, index| {
                if (state.kind != .block_entry or state.origin != exit_ip) continue;
                terminal_index = std.math.cast(u16, index) orelse return error.UnsupportedChunk;
                bytecode_steps = try deterministicPathSteps(plan, state.block, 0);
            };
            for (graph.frame_states, 0..) |state, index| if ((state.kind == .throw_ or state.kind == .abrupt_return or state.kind == .abrupt_jump or state.kind == .call or state.kind == .effect) and
                !frameStateHasRuntimeValue(graph, state))
            {
                const block = plan.blocks[state.block];
                const steps = deterministicPathSteps(plan, state.block, state.origin - block.start) catch continue;
                if (terminal_index != null) return error.UnsupportedChunk;
                terminal_index = std.math.cast(u16, index) orelse return error.UnsupportedChunk;
                bytecode_steps = steps;
            };
            for (graph.frame_states, 0..) |state, index| if (state.kind == .finally_dispatch) {
                const block = plan.blocks[state.block];
                const steps = deterministicPathSteps(plan, state.block, state.origin - block.start + 1) catch continue;
                if (terminal_index != null or finally_dispatch != null or state.stack_count < 2)
                    return error.UnsupportedChunk;
                const first: usize = state.first_value + state.local_count;
                const value_index = first + state.stack_count - 2;
                const kind_index = value_index + 1;
                if (kind_index >= graph.frame_state_values.len) return error.UnsupportedChunk;
                finally_dispatch = .{
                    .deopt_index = std.math.cast(u16, index) orelse return error.UnsupportedChunk,
                    .completion_value = std.math.cast(u8, try resolveAlias(graph.frame_state_values[value_index], aliases)) orelse
                        return error.UnsupportedChunk,
                    .completion_kind = std.math.cast(u8, try resolveAlias(graph.frame_state_values[kind_index], aliases)) orelse
                        return error.UnsupportedChunk,
                    .steps = std.math.cast(u12, steps) orelse return error.UnsupportedChunk,
                };
                bytecode_steps = steps;
            };
            if (finally_dispatch == null) side_exit = .{
                .deopt_index = terminal_index orelse return error.UnsupportedChunk,
                .steps = std.math.cast(u12, bytecode_steps) orelse return error.UnsupportedChunk,
            };
            deterministic_path = graph.edges.len > 1;
        } else return error.UnsupportedChunk;
    } else {
        const branch = graph.branches[0];
        if (graph.returns.len == 1 and branch.block == 0 and graph.edges.len == 5 and
            branch.false_block != branch.true_block and branch.false_block < plan.blocks.len and
            branch.true_block < plan.blocks.len)
        {
            const false_arm = plan.blocks[branch.false_block];
            const true_arm = plan.blocks[branch.true_block];
            const returned = graph.returns[0];
            if (false_arm.successor_count != 1 or true_arm.successor_count != 1 or
                false_arm.successors[0] != returned.block or true_arm.successors[0] != returned.block or
                returned.block == 0 or returned.block == branch.false_block or returned.block == branch.true_block or
                plan.blocks[returned.block].successor_count != 0) return error.UnsupportedChunk;
            for (graph.edges) |edge| {
                if ((edge.from == optimizer.Block.none and edge.to == 0) or
                    (edge.from == 0 and (edge.to == branch.false_block or edge.to == branch.true_block)) or
                    ((edge.from == branch.false_block or edge.from == branch.true_block) and edge.to == returned.block)) continue;
                return error.UnsupportedChunk;
            }
            const condition = try resolveAlias(branch.condition, aliases);
            if (types[condition] != .boolean) return error.UnsupportedChunk;
            for ([_]u32{ branch.false_block, branch.true_block }) |arm| {
                var copies: [jit.numeric_scratch_capacity]CopyPair = undefined;
                var copy_count: usize = 0;
                const edge = for (graph.edges) |candidate| {
                    if (candidate.from == arm and candidate.to == returned.block) break candidate;
                } else return error.UnsupportedChunk;
                for (graph.nodes) |node| if (node.kind == .block_argument and node.block == returned.block) {
                    if (copy_count >= edge.argument_count) return error.UnsupportedChunk;
                    copies[copy_count] = .{
                        .destination = @intCast(node.id),
                        .source = @intCast(try resolveAlias(graph.edge_arguments[edge.first_argument + copy_count], aliases)),
                    };
                    copy_count += 1;
                };
                if (copy_count != edge.argument_count) return error.UnsupportedChunk;
                try appendParallelCopies(allocator, &operations, arm, copies[0..copy_count], &scratch_slots);
            }
            result = try resolveAlias(returned.value, aliases);
            const merge_steps = returned.origin - plan.blocks[returned.block].start + 1;
            const entry_steps = plan.blocks[0].instruction_count;
            bytecode_steps = entry_steps + @max(false_arm.instruction_count, true_arm.instruction_count) + merge_steps;
            branch_selection = .{
                .condition = @intCast(condition),
                .false_result = @intCast(result),
                .true_result = @intCast(result),
                .false_block = branch.false_block,
                .true_block = branch.true_block,
                .origin = branch.origin,
                .false_return_origin = returned.origin,
                .true_return_origin = returned.origin,
                .merge_block = returned.block,
                .entry_steps = std.math.cast(u12, entry_steps) orelse return error.UnsupportedChunk,
                .false_steps = std.math.cast(u12, false_arm.instruction_count) orelse return error.UnsupportedChunk,
                .true_steps = std.math.cast(u12, true_arm.instruction_count) orelse return error.UnsupportedChunk,
                .merge_steps = std.math.cast(u12, merge_steps) orelse return error.UnsupportedChunk,
            };
        } else {
            if (branch.block != 0 or graph.edges.len != 3 or graph.returns.len != 2 or
                branch.false_block == branch.true_block or branch.false_block >= plan.blocks.len or
                branch.true_block >= plan.blocks.len or plan.blocks[branch.false_block].successor_count != 0 or
                plan.blocks[branch.true_block].successor_count != 0)
                return error.UnsupportedChunk;
            var saw_entry = false;
            var saw_false = false;
            var saw_true = false;
            for (graph.edges) |edge| {
                if (edge.from == optimizer.Block.none and edge.to == 0) saw_entry = true else if (edge.from == 0 and edge.to == branch.false_block) saw_false = true else if (edge.from == 0 and edge.to == branch.true_block) saw_true = true else return error.UnsupportedChunk;
            }
            if (!saw_entry or !saw_false or !saw_true) return error.UnsupportedChunk;
            const false_return = returnForBlock(graph.returns, branch.false_block) orelse return error.UnsupportedChunk;
            const true_return = returnForBlock(graph.returns, branch.true_block) orelse return error.UnsupportedChunk;
            const condition = try resolveAlias(branch.condition, aliases);
            if (types[condition] != .boolean) return error.UnsupportedChunk;
            const false_result = try resolveAlias(false_return.value, aliases);
            const true_result = try resolveAlias(true_return.value, aliases);
            const entry_steps = plan.blocks[0].instruction_count;
            const false_arm_steps = plan.blocks[branch.false_block].instruction_count;
            const true_arm_steps = plan.blocks[branch.true_block].instruction_count;
            const false_steps = entry_steps + false_arm_steps;
            const true_steps = entry_steps + true_arm_steps;
            if (false_steps == true_steps) {
                bytecode_steps = false_steps;
                branch_selection = .{
                    .condition = @intCast(condition),
                    .false_result = @intCast(false_result),
                    .true_result = @intCast(true_result),
                    .false_block = branch.false_block,
                    .true_block = branch.true_block,
                    .origin = branch.origin,
                    .false_return_origin = false_return.origin,
                    .true_return_origin = true_return.origin,
                };
            } else if (entry_steps <= std.math.maxInt(u12) and
                false_arm_steps <= std.math.maxInt(u12) and
                true_arm_steps <= std.math.maxInt(u12))
            {
                bytecode_steps = entry_steps + @max(false_arm_steps, true_arm_steps);
                branch_selection = .{
                    .condition = @intCast(condition),
                    .false_result = @intCast(false_result),
                    .true_result = @intCast(true_result),
                    .false_block = branch.false_block,
                    .true_block = branch.true_block,
                    .origin = branch.origin,
                    .false_return_origin = false_return.origin,
                    .true_return_origin = true_return.origin,
                    .entry_steps = @intCast(entry_steps),
                    .false_steps = @intCast(false_arm_steps),
                    .true_steps = @intCast(true_arm_steps),
                    .per_arm_steps = true,
                };
            } else {
                bytecode_steps = plan.blocks[0].instruction_count;
                side_exit_branch = .{
                    .condition = @intCast(condition),
                    .false_deopt_index = try blockEntryStateIndex(graph.frame_states, branch.false_block),
                    .true_deopt_index = try blockEntryStateIndex(graph.frame_states, branch.true_block),
                    .false_steps = @intCast(plan.blocks[0].instruction_count),
                    .true_steps = @intCast(plan.blocks[0].instruction_count),
                    .origin = branch.origin,
                };
            }
        }
    }
    var deopt_points: std.ArrayListUnmanaged(jit.DeoptPoint) = .empty;
    errdefer deopt_points.deinit(allocator);
    var deopt_values: std.ArrayListUnmanaged(jit.RecoveryValue) = .empty;
    errdefer deopt_values.deinit(allocator);
    for (graph.frame_states) |state| {
        const first_value: u32 = @intCast(deopt_values.items.len);
        const first: usize = state.first_value;
        const count: usize = state.local_count + state.stack_count;
        for (graph.frame_state_values[first .. first + count], 0..) |value, ordinal| {
            if (graph.canonical_locals and ordinal < state.local_count) {
                try deopt_values.append(allocator, .{ .source = .frame_slot, .index = @intCast(ordinal) });
                continue;
            }
            const resolved = try resolveAlias(value, aliases);
            const node = graph.nodes[resolved];
            try deopt_values.append(allocator, if (node.kind == .argument and !numeric_inputs[resolved])
                .{ .source = .frame_slot, .index = @intCast(node.immediate) }
            else
                .{ .source = .scratch_slot, .index = @intCast(resolved) });
        }
        const first_handler: usize = state.first_handler;
        const handler_count: usize = state.handler_count;
        if (first_handler > graph.handler_states.len or handler_count > graph.handler_states.len - first_handler)
            return error.UnsupportedChunk;
        try deopt_points.append(allocator, .{
            .kind = switch (state.kind) {
                .block_entry => .block_entry,
                .branch => .branch,
                .return_ => .return_,
                .throw_ => .throw_,
                .finally_dispatch => .finally_dispatch,
                .abrupt_return => .abrupt_return,
                .abrupt_jump => .abrupt_jump,
                .call => .call,
                .effect => .effect,
                .continuation => .continuation,
            },
            .exit_ip = state.origin,
            .first_value = first_value,
            .local_count = @intCast(state.local_count),
            .preserve_locals = graph.canonical_locals,
            .stack_count = @intCast(state.stack_count),
            .first_handler = state.first_handler,
            .handler_count = std.math.cast(u16, state.handler_count) orelse return error.UnsupportedChunk,
            .accumulator = .{ .source = .constant, .bits = Value.undef().rawBits() },
        });
    }
    var diamond_windows: []u32 = &.{};
    defer if (diamond_windows.len != 0) allocator.free(diamond_windows);
    if (branch_selection) |branch| if (branch.merge_block) |merge| {
        diamond_windows = try allocator.alloc(u32, plan.blocks.len);
        @memset(diamond_windows, 0);
        diamond_windows[0] = bytecode_steps;
        diamond_windows[branch.false_block] = @as(u32, branch.false_steps) + branch.merge_steps;
        diamond_windows[branch.true_block] = @as(u32, branch.true_steps) + branch.merge_steps;
        diamond_windows[merge] = branch.merge_steps;
    };
    var native_operations = try stageNativeOperationDescriptors(
        chunk,
        plan,
        graph,
        aliases,
        allocator,
        &operations,
        &scratch_slots,
        if (branch_selection != null and branch_selection.?.merge_block != null) .block_local else .deterministic,
        null,
        null,
        bytecode_steps,
        if (diamond_windows.len == 0) null else diamond_windows,
    );
    errdefer if (native_operations.len != 0) allocator.free(native_operations);
    const enum_cleanup = try publishEnumExceptionalCleanup(
        chunk,
        plan,
        graph,
        allocator,
        &operations,
        &scratch_slots,
        &types,
        &deopt_points,
        &deopt_values,
        native_operations,
    );
    native_operations = enum_cleanup.descriptors;
    const native_operation_names = try allocator.alloc(?[]const u8, native_operations.len);
    errdefer if (native_operation_names.len != 0) allocator.free(native_operation_names);
    for (native_operations, 0..) |descriptor, index| {
        if (descriptor.origin >= chunk.code.items.len) return error.UnsupportedChunk;
        const inst = chunk.code.items[descriptor.origin];
        native_operation_names[index] = if (inst.op == .load_var_or_undef or inst.op == .store_var or inst.op == .def_var or inst.op == .def_lex or inst.op == .load_var or
            inst.op == .get_prop or inst.op == .set_prop or
            inst.op == .private_in or inst.op == .call_method or inst.op == .tail_call_method or
            inst.op == .init_prop)
        name: {
            if (inst.a >= chunk.names.items.len) return error.UnsupportedChunk;
            break :name chunk.names.items[inst.a];
        } else null;
    }
    const native_call_sites = try collectNativeCallSites(chunk, native_operations, allocator);
    errdefer if (native_call_sites.len != 0) allocator.free(native_call_sites);
    const native_evaluation_sites = try collectNativeEvaluationSites(chunk, native_operations, allocator);
    errdefer if (native_evaluation_sites.len != 0) allocator.free(native_evaluation_sites);
    const native_property_caches = try allocator.alloc(jit.NativePropertyCache, native_operations.len);
    errdefer if (native_property_caches.len != 0) allocator.free(native_property_caches);
    @memset(native_property_caches, .{});
    const parallel_inline_caches = bc.ic_seqlock_enabled.load(.monotonic);
    for (native_operations, native_property_caches) |descriptor, *property_cache| {
        if (descriptor.origin >= chunk.code.items.len) continue;
        const instruction = chunk.code.items[descriptor.origin];
        const op = instruction.op;
        if (op != .get_prop and op != .set_prop) continue;
        if (instruction.a >= chunk.names.items.len) return error.UnsupportedChunk;
        const name = chunk.names.items[instruction.a];
        const ic = chunk.icAt(descriptor.origin) orelse continue;
        const snapshot = ic.snapshotMode(parallel_inline_caches) orelse continue;
        for (snapshot.shapes, snapshot.slots, 0..) |maybe_shape, slot, cache_index| {
            const shape = maybe_shape orelse continue;
            if (shape.lookup(name) != slot) continue;
            property_cache.shape_tokens[cache_index] = @intFromPtr(shape);
            property_cache.slots[cache_index] = slot;
        }
        if (instruction.op == .get_prop) if (snapshot.inherited_holder_shape) |holder_shape| {
            if (holder_shape.lookup(name) == snapshot.inherited_slot) {
                property_cache.inherited_receiver_shape_token = if (snapshot.inherited_receiver_shape) |shape|
                    @intFromPtr(shape)
                else if (snapshot.inherited_receiver_shape_is_null)
                    jit.NativePropertyCache.empty_receiver_shape_token
                else
                    0;
                property_cache.inherited_holder_shape_token = @intFromPtr(holder_shape);
                property_cache.inherited_slot = snapshot.inherited_slot;
            }
        };
    }
    const native_exceptional_targets = try lowerNativeExceptionalTargets(plan, allocator);
    errdefer if (native_exceptional_targets.len != 0) allocator.free(native_exceptional_targets);
    const owned_operations = try operations.toOwnedSlice(allocator);
    errdefer allocator.free(owned_operations);
    const owned_deopt_points = try deopt_points.toOwnedSlice(allocator);
    errdefer allocator.free(owned_deopt_points);
    const owned_deopt_values = try deopt_values.toOwnedSlice(allocator);
    errdefer allocator.free(owned_deopt_values);
    const owned_deopt_handlers = try ownRecoveryHandlers(allocator, graph.handler_states);
    errdefer allocator.free(owned_deopt_handlers);
    const stack_maps = try typedRecoveryStackMaps(allocator, owned_deopt_points, owned_deopt_values, &types);
    errdefer allocator.free(stack_maps);
    for (native_operations) |descriptor| {
        if (descriptor.step_delta == 0) continue;
        if (descriptor.deopt_index >= stack_maps.len) return error.UnsupportedChunk;
        const point = owned_deopt_points[descriptor.deopt_index];
        const first: usize = point.first_value;
        const count: usize = point.local_count + point.stack_count;
        if (first > owned_deopt_values.len or count > owned_deopt_values.len - first)
            return error.UnsupportedChunk;
        for (owned_deopt_values[first .. first + count]) |recovery| if (recovery.source == .scratch_slot) {
            stack_maps[descriptor.deopt_index].scratch_pointer_slots |= @as(u128, 1) <<
                (std.math.cast(u7, recovery.index) orelse return error.UnsupportedChunk);
        };
        if (point.accumulator.source == .scratch_slot)
            stack_maps[descriptor.deopt_index].scratch_pointer_slots |= @as(u128, 1) <<
                (std.math.cast(u7, point.accumulator.index) orelse return error.UnsupportedChunk);
        const end = @as(usize, descriptor.first_input) + descriptor.input_count;
        if (end > jit.numeric_scratch_capacity) return error.UnsupportedChunk;
        for (descriptor.first_input..end) |slot| stack_maps[descriptor.deopt_index].scratch_pointer_slots |=
            @as(u128, 1) << (std.math.cast(u7, slot) orelse return error.UnsupportedChunk);
        if (descriptor.result_count > 1) {
            if (descriptor.result_count > 4) return error.UnsupportedChunk;
            stack_maps[descriptor.deopt_index].operation_result_pointer_slots =
                @intCast((@as(u8, 1) << @intCast(descriptor.result_count)) - 1);
        }
    }
    if (graph.canonical_locals) for (stack_maps) |*map| {
        map.frame_pointer_slots = 0;
    };
    // Validate worst-case step count including throw-path enum cleanup, while
    // keeping `bytecode_steps` equal to the normal completion step count.
    _ = std.math.add(u32, bytecode_steps, enum_cleanup.step_count) catch return error.UnsupportedChunk;
    const lowered: Program = .{
        .allocator = allocator,
        .operations = owned_operations,
        .result = @intCast(result),
        .completion_origin = completion_origin,
        .branch = branch_selection,
        .side_exit = side_exit,
        .side_exit_branch = side_exit_branch,
        .finally_dispatch = finally_dispatch,
        .scratch_slots = @intCast(scratch_slots),
        .frame_slots = chunk.local_count,
        .canonical_locals = graph.canonical_locals,
        .required_numeric_slots = required_numeric_slots,
        .bytecode_steps = bytecode_steps,
        .enum_cleanup_steps = enum_cleanup.step_count,
        .deopt_points = owned_deopt_points,
        .deopt_values = owned_deopt_values,
        .deopt_handlers = owned_deopt_handlers,
        .stack_maps = stack_maps,
        .native_operations = native_operations,
        .native_exceptional_targets = native_exceptional_targets,
        .native_operation_names = native_operation_names,
        .native_property_caches = native_property_caches,
        .native_call_sites = native_call_sites,
        .native_evaluation_sites = native_evaluation_sites,
        .deterministic_path = deterministic_path,
    };
    if (builtin.is_test) lowered.verifyForTesting();
    return lowered;
}

const EnumCleanupPublication = struct {
    descriptors: []jit.NativeOperationDescriptor,
    step_count: u32 = 0,
};

fn publishEnumExceptionalCleanup(
    chunk: *const bc.Chunk,
    plan: *const optimizer.Plan,
    graph: *const optimizer.ValueGraph,
    allocator: std.mem.Allocator,
    operations: *std.ArrayListUnmanaged(Operation),
    scratch_slots: *usize,
    types: *[jit.numeric_scratch_capacity]ValueType,
    deopt_points: *std.ArrayListUnmanaged(jit.DeoptPoint),
    deopt_values: *std.ArrayListUnmanaged(jit.RecoveryValue),
    descriptors: []jit.NativeOperationDescriptor,
) !EnumCleanupPublication {
    const Candidate = struct {
        operation_index: usize,
        cleanup_start: u32,
        first_handler: u32,
        handler_count: u16,
    };
    var candidates: std.ArrayListUnmanaged(Candidate) = .empty;
    defer candidates.deinit(allocator);

    for (descriptors, 0..) |descriptor, operation_index| {
        if (descriptor.bytecode_op != @backingInt(bc.Op.enum_next)) continue;
        const effect_state = for (graph.frame_states) |state| {
            if (state.kind == .effect and state.origin == descriptor.origin and
                state.origin < chunk.code.items.len and chunk.code.items[state.origin].op == .enum_next)
                break state;
        } else return error.UnsupportedChunk;
        const exceptional = for (graph.exceptional_targets) |target| {
            if (target.block != effect_state.block or target.origin != effect_state.origin or target.kind != .finally_)
                continue;
            break target;
        } else continue;
        if (exceptional.target >= plan.blocks.len) continue;
        const cleanup_block = plan.blocks[exceptional.target];
        // The interpreter-owned cleanup always starts by removing the
        // private for-in state. It may then end immediately or run user
        // finally code before dispatching the original completion.
        if (cleanup_block.instruction_count < 2 or cleanup_block.start + 1 >= chunk.code.items.len or
            chunk.code.items[cleanup_block.start].op != .enum_end_completion)
            continue;

        try candidates.append(allocator, .{
            .operation_index = operation_index,
            .cleanup_start = cleanup_block.start,
            .first_handler = exceptional.first_handler,
            .handler_count = std.math.cast(u16, exceptional.handler_count) orelse return error.UnsupportedChunk,
        });
    }

    if (candidates.items.len == 0) return .{ .descriptors = descriptors };

    const original_count = descriptors.len;
    const extended_count = std.math.add(usize, original_count, candidates.items.len) catch return error.UnsupportedChunk;
    var native_operations = try allocator.alloc(jit.NativeOperationDescriptor, extended_count);
    errdefer allocator.free(native_operations);
    @memcpy(native_operations[0..original_count], descriptors);

    var cleanup_step_count: u32 = 0;
    for (candidates.items, 0..) |candidate, cleanup_number| {
        const descriptor = &native_operations[candidate.operation_index];
        const cleanup_start = candidate.cleanup_start;

        const source_deopt = descriptor.deopt_index;
        if (source_deopt >= deopt_points.items.len) return error.UnsupportedChunk;
        const source_point = deopt_points.items[source_deopt];
        if (source_point.stack_count != 3 or source_point.local_count > 64) return error.UnsupportedChunk;
        // Allocate a dedicated 5-slot staging window for enum_end_completion:
        // slots +0..+2 receive the 3 enum_next state values on the throw path,
        // and slots +3..+4 hold [thrown_error, Completion.throw] for both the
        // cleanup operation and cleanup_dispatch_deopt. Using enum_next's
        // original first_input would collide with any loop-body staging slots
        // allocated after enum_next and desync cleanup_dispatch_deopt.
        const cleanup_first = scratch_slots.*;
        scratch_slots.* = std.math.add(usize, scratch_slots.*, 5) catch return error.UnsupportedChunk;
        if (scratch_slots.* > jit.numeric_scratch_capacity) return error.UnsupportedChunk;
        const extra_first = cleanup_first + 3;
        for (0..3) |offset| {
            try operations.append(allocator, .{
                .kind = .constant,
                .destination = @intCast(cleanup_first + offset),
                .block = optimizer.Block.none,
                .immediate = Value.undef().rawBits(),
                .origin = cleanup_start,
            });
            types[cleanup_first + offset] = .other;
        }
        try operations.append(allocator, .{
            .kind = .constant,
            .destination = @intCast(extra_first),
            .block = optimizer.Block.none,
            .immediate = Value.undef().rawBits(),
            .origin = cleanup_start,
        });
        try operations.append(allocator, .{
            .kind = .constant,
            .destination = @intCast(extra_first + 1),
            .block = optimizer.Block.none,
            // Completion.throw is the bytecode completion discriminator (1).
            // Keep this lowering independent of vm.zig's private enum.
            .immediate = Value.num(1).rawBits(),
            .origin = cleanup_start,
        });
        types[extra_first] = .other;
        types[extra_first + 1] = .other;

        const cleanup_first_value: u32 = @intCast(deopt_values.items.len);
        const source_first: usize = source_point.first_value;
        const source_count: usize = source_point.local_count + source_point.stack_count;
        if (source_count > 128 or source_first > deopt_values.items.len or
            source_count > deopt_values.items.len - source_first)
            return error.UnsupportedChunk;
        var source_values: [128]jit.RecoveryValue = undefined;
        @memcpy(source_values[0..source_count], deopt_values.items[source_first .. source_first + source_count]);
        for (source_values[0..source_point.local_count]) |value| try deopt_values.append(allocator, value);
        for (0..5) |offset|
            try deopt_values.append(allocator, .{ .source = .scratch_slot, .index = @intCast(cleanup_first + offset) });
        const cleanup_deopt = std.math.cast(u16, deopt_points.items.len) orelse return error.UnsupportedChunk;
        try deopt_points.append(allocator, .{
            .kind = .effect,
            .exit_ip = cleanup_start,
            .first_value = cleanup_first_value,
            .local_count = source_point.local_count,
            .preserve_locals = source_point.preserve_locals,
            .stack_count = 5,
            .first_handler = candidate.first_handler,
            .handler_count = candidate.handler_count,
            .accumulator = .{ .source = .constant, .bits = Value.undef().rawBits() },
        });

        const dispatch_first_value: u32 = @intCast(deopt_values.items.len);
        for (source_values[0..source_point.local_count]) |value| try deopt_values.append(allocator, value);
        try deopt_values.append(allocator, .{ .source = .scratch_slot, .index = @intCast(extra_first) });
        try deopt_values.append(allocator, .{ .source = .scratch_slot, .index = @intCast(extra_first + 1) });
        const cleanup_dispatch_deopt = std.math.cast(u16, deopt_points.items.len) orelse return error.UnsupportedChunk;
        const cleanup_dispatch_exit_ip = cleanup_start + 1;
        try deopt_points.append(allocator, .{
            .kind = .finally_dispatch,
            .exit_ip = cleanup_dispatch_exit_ip,
            .first_value = dispatch_first_value,
            .local_count = source_point.local_count,
            .preserve_locals = source_point.preserve_locals,
            .stack_count = 2,
            .first_handler = candidate.first_handler,
            .handler_count = candidate.handler_count,
            .accumulator = .{ .source = .constant, .bits = Value.undef().rawBits() },
        });

        const cleanup_index = std.math.cast(u16, original_count + cleanup_number) orelse return error.UnsupportedChunk;
        native_operations[cleanup_index] = .{
            .bytecode_op = @backingInt(bc.Op.enum_end_completion),
            .first_input = @intCast(cleanup_first),
            .input_count = 5,
            .deopt_index = cleanup_deopt,
            .step_delta = 1,
            .origin = cleanup_start,
            .result_count = 0,
        };
        descriptor.exception_cleanup_operation = cleanup_index;
        descriptor.exception_cleanup_deopt_index = cleanup_dispatch_deopt;
        descriptor.exception_cleanup_exit_ip = cleanup_dispatch_exit_ip;
        cleanup_step_count = std.math.add(u32, cleanup_step_count, 1) catch return error.UnsupportedChunk;
    }
    allocator.free(descriptors);
    return .{ .descriptors = native_operations, .step_count = cleanup_step_count };
}

const LoopExitArm = struct {
    block: u32,
    direct: bool,
};

fn branchForBlock(branches: []const optimizer.BranchValue, block: u32) ?optimizer.BranchValue {
    var found: ?optimizer.BranchValue = null;
    for (branches) |branch| if (branch.block == block) {
        if (found != null) return null;
        found = branch;
    };
    return found;
}

fn loopExitArm(
    plan: *const optimizer.Plan,
    branches: []const optimizer.BranchValue,
    outer_exit: u32,
    target: u32,
) ?LoopExitArm {
    if (target == outer_exit) return .{ .block = target, .direct = true };
    if (target >= plan.blocks.len) return null;
    for (branches) |branch| if (branch.block == target) return null;
    const block = plan.blocks[target];
    if (block.successor_count != 1 or block.successors[0] != outer_exit) return null;
    return .{ .block = target, .direct = false };
}

fn loopBackedgeArm(
    plan: *const optimizer.Plan,
    branches: []const optimizer.BranchValue,
    header: u32,
    target: u32,
) ?LoopExitArm {
    if (target == header) return .{ .block = target, .direct = true };
    if (target >= plan.blocks.len) return null;
    for (branches) |branch| if (branch.block == target) return null;
    const block = plan.blocks[target];
    if (block.successor_count != 1 or block.successors[0] != header) return null;
    return .{ .block = target, .direct = false };
}

fn lowerLoopOsr(chunk: *const bc.Chunk, plan: *const optimizer.Plan, allocator: std.mem.Allocator) !Program {
    const graph = &plan.graph;
    if (graph.nodes.len == 0 or graph.nodes.len > jit.numeric_scratch_capacity or chunk.local_count > 64 or
        graph.branches.len == 0)
        return error.UnsupportedChunk;

    const osr = try selectLoopOsrMetadata(plan, allocator, false);
    errdefer osr.destroy();
    const entry = osr.entries[0];
    var header_block: ?u32 = null;
    for (plan.blocks) |block| if (block.start == entry.entry_ip) {
        if (header_block != null) return error.UnsupportedChunk;
        header_block = block.id;
    };
    const header = header_block orelse return error.UnsupportedChunk;
    var outer_branch: ?optimizer.BranchValue = null;
    for (graph.branches) |candidate| {
        if (candidate.block == header) {
            if (outer_branch != null) return error.UnsupportedChunk;
            outer_branch = candidate;
        }
    }
    const branch = outer_branch orelse return error.UnsupportedChunk;
    if (branch.block != header or branch.false_block == branch.true_block) return error.UnsupportedChunk;

    var body: ?u32 = null;
    var exit_guards: std.ArrayListUnmanaged(LoopExitGuard) = .empty;
    defer exit_guards.deinit(allocator);
    var latch_guards: std.ArrayListUnmanaged(LoopLatchGuard) = .empty;
    defer latch_guards.deinit(allocator);
    var loop_branches: std.ArrayListUnmanaged(LoopBranch) = .empty;
    defer loop_branches.deinit(allocator);
    var latch: u32 = undefined;
    var true_steps: u32 = undefined;
    var backedge_steps: u32 = undefined;
    var guarded_backedge_steps: u32 = 0;
    var tail_block = branch.true_block;
    var tail_prefix_steps = plan.blocks[header].instruction_count;

    // Recognize a reducible chain of conditional exits. Each guard has exactly
    // one arm into the outer exit (directly or through a tiny arm block) and
    // one arm that advances to the next guard, a branch tail, or a backedge.
    if (branchForBlock(graph.branches, branch.true_block) != null) chain: {
        while (exit_guards.items.len < graph.branches.len) {
            const guard_branch = branchForBlock(graph.branches, tail_block) orelse break;
            if (guard_branch.false_block == guard_branch.true_block or
                guard_branch.false_block >= plan.blocks.len or guard_branch.true_block >= plan.blocks.len)
                break;
            const false_exit = loopExitArm(plan, graph.branches, branch.false_block, guard_branch.false_block);
            const true_exit = loopExitArm(plan, graph.branches, branch.false_block, guard_branch.true_block);
            if ((false_exit == null) == (true_exit == null)) break;
            const exit = false_exit orelse true_exit.?;
            const exit_on_true = true_exit != null;
            const continue_block = if (exit_on_true) guard_branch.false_block else guard_branch.true_block;
            tail_prefix_steps = std.math.add(u32, tail_prefix_steps, plan.blocks[tail_block].instruction_count) catch break;
            const exit_steps = if (exit.direct)
                tail_prefix_steps
            else
                std.math.add(u32, tail_prefix_steps, plan.blocks[exit.block].instruction_count) catch break;
            exit_guards.append(allocator, .{
                .entry_block = tail_block,
                .condition = std.math.cast(u8, guard_branch.condition) orelse break,
                .exit_block = exit.block,
                .exit_from = if (exit.direct) tail_block else exit.block,
                .exit_on_true = exit_on_true,
                .exit_steps = std.math.cast(u12, exit_steps) orelse break,
                .origin = guard_branch.origin,
            }) catch return error.OutOfMemory;
            tail_block = continue_block;
        }
        if (exit_guards.items.len == 0 or tail_block >= plan.blocks.len) {
            exit_guards.clearRetainingCapacity();
            tail_block = branch.true_block;
            tail_prefix_steps = plan.blocks[header].instruction_count;
            break :chain;
        }
        if (plan.blocks[tail_block].successor_count == 1 and plan.blocks[tail_block].successors[0] == header) {
            body = tail_block;
            latch = tail_block;
            true_steps = std.math.add(u32, tail_prefix_steps, plan.blocks[tail_block].instruction_count) catch
                return error.UnsupportedChunk;
            backedge_steps = true_steps;
        } else if (branchForBlock(graph.branches, tail_block) == null) {
            exit_guards.clearRetainingCapacity();
            tail_block = branch.true_block;
            tail_prefix_steps = plan.blocks[header].instruction_count;
        }
    }

    // Consume a chain of conditional continues before the shared tail. Each
    // guard owns one exact backedge arm and leaves the other arm available for
    // another guard, a shared branch region, or the final straight latch.
    if (body == null and branchForBlock(graph.branches, tail_block) != null) {
        while (latch_guards.items.len < graph.branches.len) {
            const guard_branch = branchForBlock(graph.branches, tail_block) orelse break;
            if (guard_branch.false_block == guard_branch.true_block or
                guard_branch.false_block >= plan.blocks.len or guard_branch.true_block >= plan.blocks.len)
                break;
            const false_latch = loopBackedgeArm(plan, graph.branches, header, guard_branch.false_block);
            const true_latch = loopBackedgeArm(plan, graph.branches, header, guard_branch.true_block);
            if ((false_latch == null) == (true_latch == null)) break;
            const backedge = false_latch orelse true_latch.?;
            const backedge_on_true = true_latch != null;
            const continue_block = if (backedge_on_true) guard_branch.false_block else guard_branch.true_block;
            tail_prefix_steps = std.math.add(u32, tail_prefix_steps, plan.blocks[tail_block].instruction_count) catch
                return error.UnsupportedChunk;
            const latch_steps = if (backedge.direct)
                tail_prefix_steps
            else
                std.math.add(u32, tail_prefix_steps, plan.blocks[backedge.block].instruction_count) catch
                    return error.UnsupportedChunk;
            const synthetic_block = std.math.add(
                u32,
                std.math.cast(u32, plan.blocks.len) orelse return error.UnsupportedChunk,
                std.math.cast(u32, latch_guards.items.len) orelse return error.UnsupportedChunk,
            ) catch return error.UnsupportedChunk;
            try latch_guards.append(allocator, .{
                .entry_block = tail_block,
                .condition = std.math.cast(u8, guard_branch.condition) orelse return error.UnsupportedChunk,
                .latch_block = backedge.block,
                .latch_from = if (backedge.direct) tail_block else backedge.block,
                .operations_block = if (backedge.direct) synthetic_block else backedge.block,
                .backedge_on_true = backedge_on_true,
                .backedge_steps = std.math.cast(u12, latch_steps) orelse return error.UnsupportedChunk,
                .origin = guard_branch.origin,
            });
            guarded_backedge_steps = @max(guarded_backedge_steps, latch_steps);
            tail_block = continue_block;
            if (tail_block >= plan.blocks.len) return error.UnsupportedChunk;
            if (plan.blocks[tail_block].successor_count == 1 and plan.blocks[tail_block].successors[0] == header) {
                body = tail_block;
                latch = tail_block;
                backedge_steps = std.math.add(u32, tail_prefix_steps, plan.blocks[tail_block].instruction_count) catch
                    return error.UnsupportedChunk;
                true_steps = @max(guarded_backedge_steps, backedge_steps);
                break;
            }
            if (branchForBlock(graph.branches, tail_block) == null) return error.UnsupportedChunk;
        }
    }

    if (body == null and branchForBlock(graph.branches, tail_block) != null) {
        var current = tail_block;
        var total_steps = tail_prefix_steps;
        var terminal = false;
        while (loop_branches.items.len < graph.branches.len) {
            const nested = branchForBlock(graph.branches, current) orelse return error.UnsupportedChunk;
            if (nested.false_block == nested.true_block or nested.false_block >= plan.blocks.len or
                nested.true_block >= plan.blocks.len)
                return error.UnsupportedChunk;
            const false_arm = plan.blocks[nested.false_block];
            const true_arm = plan.blocks[nested.true_block];
            if (false_arm.successor_count != 1 or true_arm.successor_count != 1)
                return error.UnsupportedChunk;
            const false_successor = false_arm.successors[0];
            const true_successor = true_arm.successors[0];
            var merge: ?u32 = null;
            var emit_merge = false;
            var next: ?u32 = null;
            if (false_successor == header and true_successor == header) {
                terminal = true;
                latch = nested.true_block;
            } else if (false_successor == true_successor and false_successor != header) {
                merge = false_successor;
                if (merge.? >= plan.blocks.len) return error.UnsupportedChunk;
                if (branchForBlock(graph.branches, merge.?)) |_| {
                    next = merge.?;
                } else {
                    const merge_plan = plan.blocks[merge.?];
                    if (merge_plan.successor_count != 1) return error.UnsupportedChunk;
                    emit_merge = true;
                    if (merge_plan.successors[0] == header) {
                        terminal = true;
                        latch = merge.?;
                    } else if (branchForBlock(graph.branches, merge_plan.successors[0]) != null) {
                        next = merge_plan.successors[0];
                    } else return error.UnsupportedChunk;
                }
            } else return error.UnsupportedChunk;

            const common_steps = plan.blocks[nested.block].instruction_count;
            var false_steps = std.math.add(u32, common_steps, false_arm.instruction_count) catch
                return error.UnsupportedChunk;
            var nested_true_steps = std.math.add(u32, common_steps, true_arm.instruction_count) catch
                return error.UnsupportedChunk;
            if (emit_merge) {
                false_steps = std.math.add(u32, false_steps, plan.blocks[merge.?].instruction_count) catch
                    return error.UnsupportedChunk;
                nested_true_steps = std.math.add(u32, nested_true_steps, plan.blocks[merge.?].instruction_count) catch
                    return error.UnsupportedChunk;
            }
            try loop_branches.append(allocator, .{
                .entry_block = nested.block,
                .condition = std.math.cast(u8, nested.condition) orelse return error.UnsupportedChunk,
                .false_block = nested.false_block,
                .true_block = nested.true_block,
                .merge_block = merge,
                .emit_merge = emit_merge,
                .terminal = terminal,
                .false_steps = std.math.cast(u12, false_steps) orelse return error.UnsupportedChunk,
                .true_steps = std.math.cast(u12, nested_true_steps) orelse return error.UnsupportedChunk,
                .origin = nested.origin,
            });
            total_steps = std.math.add(u32, total_steps, @max(false_steps, nested_true_steps)) catch
                return error.UnsupportedChunk;
            if (terminal) {
                true_steps = @max(guarded_backedge_steps, total_steps);
                backedge_steps = total_steps;
                break;
            }
            current = next orelse return error.UnsupportedChunk;
        }
        if (!terminal) return error.UnsupportedChunk;
    } else if (body == null) {
        if (exit_guards.items.len != 0) return error.UnsupportedChunk;
        const straight_body = branch.true_block;
        if (straight_body >= plan.blocks.len or plan.blocks[straight_body].successor_count != 1 or
            plan.blocks[straight_body].successors[0] != header)
            return error.UnsupportedChunk;
        body = straight_body;
        latch = straight_body;
        true_steps = try sumInstructionCounts(plan, &.{ header, straight_body });
        backedge_steps = true_steps;
    }

    var types: [jit.numeric_scratch_capacity]ValueType = @splat(.other);
    var initialized: [jit.numeric_scratch_capacity]bool = @splat(false);
    const required_numeric = try numericRequirements(graph, plan.blocks.len, allocator);
    for (osr.imports[entry.first_import + entry.local_count .. entry.first_import + entry.local_count + entry.stack_count]) |import|
        if (import.source != .stack_slot or import.destination >= required_numeric.len or required_numeric[import.destination])
            return error.UnsupportedChunk;
    var scratch_slots = graph.nodes.len;
    var operations: std.ArrayListUnmanaged(Operation) = .empty;
    errdefer operations.deinit(allocator);
    try appendPrimitiveLeaves(graph, allocator, &operations, &types, &initialized);
    try appendBlockOperations(graph, header, true, allocator, &operations, &types, &initialized, &required_numeric, null);
    if (types[branch.condition] != .boolean) return error.UnsupportedChunk;
    var path_from: ?u32 = header;
    for (exit_guards.items) |guard| {
        try appendEdgeCopies(graph, path_from.?, guard.entry_block, guard.entry_block, allocator, &operations, &types, &initialized, &required_numeric, &scratch_slots);
        try appendBlockOperations(graph, guard.entry_block, false, allocator, &operations, &types, &initialized, &required_numeric, null);
        if (types[guard.condition] != .boolean) return error.UnsupportedChunk;
        if (guard.exit_from != guard.entry_block) {
            try appendEdgeCopies(graph, guard.entry_block, guard.exit_block, guard.exit_block, allocator, &operations, &types, &initialized, &required_numeric, &scratch_slots);
            try appendBlockOperations(graph, guard.exit_block, false, allocator, &operations, &types, &initialized, &required_numeric, null);
        }
        path_from = guard.entry_block;
    }
    for (latch_guards.items) |guard| {
        try appendEdgeCopies(graph, path_from.?, guard.entry_block, guard.entry_block, allocator, &operations, &types, &initialized, &required_numeric, &scratch_slots);
        try appendBlockOperations(graph, guard.entry_block, false, allocator, &operations, &types, &initialized, &required_numeric, null);
        if (types[guard.condition] != .boolean) return error.UnsupportedChunk;
        try appendEdgeCopies(graph, guard.entry_block, guard.latch_block, guard.operations_block, allocator, &operations, &types, &initialized, &required_numeric, &scratch_slots);
        if (guard.latch_from != guard.entry_block) {
            try appendBlockOperations(graph, guard.latch_block, false, allocator, &operations, &types, &initialized, &required_numeric, null);
            try appendEdgeCopies(graph, guard.latch_block, header, guard.operations_block, allocator, &operations, &types, &initialized, &required_numeric, &scratch_slots);
        }
        path_from = guard.entry_block;
    }
    for (loop_branches.items) |segment| {
        if (path_from) |from|
            try appendEdgeCopies(graph, from, segment.entry_block, segment.entry_block, allocator, &operations, &types, &initialized, &required_numeric, &scratch_slots);
        try appendBlockOperations(graph, segment.entry_block, false, allocator, &operations, &types, &initialized, &required_numeric, null);
        if (types[segment.condition] != .boolean) return error.UnsupportedChunk;

        const true_target = segment.merge_block orelse header;
        try appendEdgeCopies(graph, segment.entry_block, segment.true_block, segment.true_block, allocator, &operations, &types, &initialized, &required_numeric, &scratch_slots);
        try appendBlockOperations(graph, segment.true_block, false, allocator, &operations, &types, &initialized, &required_numeric, null);
        try appendEdgeCopies(graph, segment.true_block, true_target, segment.true_block, allocator, &operations, &types, &initialized, &required_numeric, &scratch_slots);

        const false_target = segment.merge_block orelse header;
        try appendEdgeCopies(graph, segment.entry_block, segment.false_block, segment.false_block, allocator, &operations, &types, &initialized, &required_numeric, &scratch_slots);
        try appendBlockOperations(graph, segment.false_block, false, allocator, &operations, &types, &initialized, &required_numeric, null);
        try appendEdgeCopies(graph, segment.false_block, false_target, segment.false_block, allocator, &operations, &types, &initialized, &required_numeric, &scratch_slots);

        if (segment.merge_block) |merge_block| {
            if (segment.emit_merge) {
                try appendBlockOperations(graph, merge_block, false, allocator, &operations, &types, &initialized, &required_numeric, null);
                if (segment.terminal) {
                    try appendEdgeCopies(graph, merge_block, header, merge_block, allocator, &operations, &types, &initialized, &required_numeric, &scratch_slots);
                    path_from = null;
                } else {
                    path_from = merge_block;
                }
            } else {
                path_from = null;
            }
        } else {
            path_from = null;
        }
    }
    if (loop_branches.items.len == 0) {
        const straight_body = body.?;
        try appendEdgeCopies(graph, path_from.?, straight_body, straight_body, allocator, &operations, &types, &initialized, &required_numeric, &scratch_slots);
        try appendBlockOperations(graph, straight_body, false, allocator, &operations, &types, &initialized, &required_numeric, null);
        try appendEdgeCopies(graph, straight_body, header, straight_body, allocator, &operations, &types, &initialized, &required_numeric, &scratch_slots);
    }

    var deopt_points: std.ArrayListUnmanaged(jit.DeoptPoint) = .empty;
    errdefer deopt_points.deinit(allocator);
    var deopt_values: std.ArrayListUnmanaged(jit.RecoveryValue) = .empty;
    errdefer deopt_values.deinit(allocator);
    const entry_index = try appendBlockEntryDeopt(graph, &initialized, header, allocator, &deopt_points, &deopt_values);
    const false_index = try appendEdgeDeopt(graph, &initialized, header, branch.false_block, allocator, &deopt_points, &deopt_values);
    const true_index = try appendEdgeDeopt(graph, &initialized, latch, header, allocator, &deopt_points, &deopt_values);
    for (exit_guards.items) |*guard| {
        guard.exit_deopt_index = try appendEdgeDeopt(
            graph,
            &initialized,
            guard.exit_from,
            branch.false_block,
            allocator,
            &deopt_points,
            &deopt_values,
        );
    }

    const owned_operations = try operations.toOwnedSlice(allocator);
    errdefer allocator.free(owned_operations);
    const owned_deopt_points = try deopt_points.toOwnedSlice(allocator);
    errdefer allocator.free(owned_deopt_points);
    const owned_deopt_values = try deopt_values.toOwnedSlice(allocator);
    errdefer allocator.free(owned_deopt_values);
    const owned_deopt_handlers = try ownRecoveryHandlers(allocator, graph.handler_states);
    errdefer allocator.free(owned_deopt_handlers);
    const stack_maps = try typedRecoveryStackMaps(allocator, owned_deopt_points, owned_deopt_values, &types);
    errdefer allocator.free(stack_maps);
    const owned_exit_guards = try exit_guards.toOwnedSlice(allocator);
    errdefer if (owned_exit_guards.len != 0) allocator.free(owned_exit_guards);
    const owned_latch_guards = try latch_guards.toOwnedSlice(allocator);
    errdefer if (owned_latch_guards.len != 0) allocator.free(owned_latch_guards);
    const owned_loop_branches = try loop_branches.toOwnedSlice(allocator);
    errdefer if (owned_loop_branches.len != 0) allocator.free(owned_loop_branches);
    var local_mask: u64 = 0;
    for (osr.imports[entry.first_import .. entry.first_import + entry.local_count]) |import| {
        if ((import.source != .frame_slot and import.source != .frame_location) or import.source_index >= 64 or import.destination >= required_numeric.len)
            return error.UnsupportedChunk;
        if (required_numeric[import.destination]) local_mask |= @as(u64, 1) << @intCast(import.source_index);
    }
    const exit_steps = std.math.cast(u12, plan.blocks[header].instruction_count) orelse return error.UnsupportedChunk;
    const iteration_steps = std.math.cast(u12, true_steps) orelse return error.UnsupportedChunk;
    if (graph.canonical_locals) for (stack_maps) |*map| {
        map.frame_pointer_slots = 0;
    };
    const lowered: Program = .{
        .allocator = allocator,
        .operations = owned_operations,
        .result = 0,
        .branch = null,
        .side_exit = null,
        .side_exit_branch = .{
            .condition = @intCast(branch.condition),
            .entry_deopt_index = entry_index,
            .false_deopt_index = false_index,
            .true_deopt_index = true_index,
            .false_steps = exit_steps,
            .true_steps = iteration_steps,
            .backedge_steps = std.math.cast(u12, backedge_steps) orelse return error.UnsupportedChunk,
            .loop_prefix_steps = std.math.cast(u12, tail_prefix_steps) orelse return error.UnsupportedChunk,
            .true_block = body,
            .origin = branch.origin,
        },
        .loop_exit_guards = owned_exit_guards,
        .loop_latch_guards = owned_latch_guards,
        .loop_branches = owned_loop_branches,
        .scratch_slots = @intCast(scratch_slots),
        .frame_slots = chunk.local_count,
        .canonical_locals = graph.canonical_locals,
        .required_numeric_slots = local_mask,
        .bytecode_steps = true_steps,
        .deopt_points = owned_deopt_points,
        .deopt_values = owned_deopt_values,
        .deopt_handlers = owned_deopt_handlers,
        .stack_maps = stack_maps,
        .osr = osr,
        .execution_block = header,
        .entry_enabled = false,
    };
    if (builtin.is_test) lowered.verifyForTesting();
    return lowered;
}

const RegionEdgeOperations = struct {
    from: u32,
    to: u32,
    operations_block: u32,
};

const RegionExitDeopt = struct {
    from: u32,
    deopt_index: u16,
};

const RegionBlockDeopt = struct {
    block: u32,
    deopt_index: u16,
};

fn regionEdgeOperations(edges: []const RegionEdgeOperations, from: u32, to: u32) ?u32 {
    var found: ?u32 = null;
    for (edges) |edge| if (edge.from == from and edge.to == to) {
        if (found != null) return null;
        found = edge.operations_block;
    };
    return found;
}

fn regionExitDeopt(exits: []const RegionExitDeopt, from: u32) ?u16 {
    var found: ?u16 = null;
    for (exits) |exit| if (exit.from == from) {
        if (found != null) return null;
        found = exit.deopt_index;
    };
    return found;
}

fn regionBlockDeopt(entries: []const RegionBlockDeopt, block: u32) ?u16 {
    var found: ?u16 = null;
    for (entries) |entry| if (entry.block == block) {
        if (found != null) return null;
        found = entry.deopt_index;
    };
    return found;
}

const LoopRegionMode = enum { dag, fused };

fn regionBackedge(plan: *const optimizer.Plan, from: u32, to: u32) bool {
    if (from >= plan.blocks.len or to >= plan.blocks.len or from == to) return false;
    return plan.blocks[from].start >= plan.blocks[to].start;
}

fn lowerRegionOsr(
    chunk: *const bc.Chunk,
    plan: *const optimizer.Plan,
    allocator: std.mem.Allocator,
    mode: LoopRegionMode,
) !Program {
    const graph = &plan.graph;
    if (graph.nodes.len == 0 or graph.nodes.len > jit.numeric_scratch_capacity or chunk.local_count > 64 or
        graph.branches.len == 0 or plan.blocks.len == 0)
        return error.UnsupportedChunk;

    const osr = try selectLoopOsrMetadata(plan, allocator, mode == .fused);
    errdefer osr.destroy();
    if (osr.entries.len != 1) return error.UnsupportedChunk;
    const entry = osr.entries[0];

    var header: ?u32 = null;
    for (plan.blocks) |block| if (block.start == entry.entry_ip) {
        if (header != null) return error.UnsupportedChunk;
        header = block.id;
    };
    const header_block = header orelse return error.UnsupportedChunk;
    const outer = branchForBlock(graph.branches, header_block) orelse return error.UnsupportedChunk;
    if (outer.false_block == outer.true_block or outer.false_block >= plan.blocks.len or
        outer.true_block >= plan.blocks.len)
        return error.UnsupportedChunk;
    const outer_exit = outer.false_block;
    const region_entry = outer.true_block;
    if (region_entry == header_block or region_entry == outer_exit) return error.UnsupportedChunk;

    const reachable = try allocator.alloc(bool, plan.blocks.len);
    defer allocator.free(reachable);
    @memset(reachable, false);
    var discover: std.ArrayListUnmanaged(u32) = .empty;
    defer discover.deinit(allocator);
    try discover.append(allocator, region_entry);
    reachable[region_entry] = true;
    var discover_index: usize = 0;
    while (discover_index < discover.items.len) : (discover_index += 1) {
        const block_id = discover.items[discover_index];
        if (block_id >= plan.blocks.len) return error.UnsupportedChunk;
        const block = plan.blocks[block_id];
        if (block.successor_count == 0 or block.successor_count > 2) return error.UnsupportedChunk;
        if (block.successor_count == 2) {
            const conditional = branchForBlock(graph.branches, block_id) orelse return error.UnsupportedChunk;
            if (conditional.false_block == conditional.true_block) return error.UnsupportedChunk;
        } else if (branchForBlock(graph.branches, block_id) != null) {
            return error.UnsupportedChunk;
        }
        for (block.successors[0..block.successor_count]) |successor| {
            if (successor == header_block or successor == outer_exit) continue;
            if (successor >= plan.blocks.len) return error.UnsupportedChunk;
            if (!reachable[successor]) {
                reachable[successor] = true;
                try discover.append(allocator, successor);
            }
        }
    }

    // A selected region has one external entry from its header. Any other
    // predecessor (normal or exceptional) would be a second entry and therefore irreducible here.
    for (graph.edges) |edge| {
        if (edge.to >= reachable.len or !reachable[edge.to]) continue;
        if (edge.from == header_block) {
            if (edge.to != region_entry) return error.UnsupportedChunk;
        } else if (edge.from >= reachable.len or !reachable[edge.from]) {
            return error.UnsupportedChunk;
        }
    }
    for (graph.exceptional_targets) |et| {
        if (et.target >= reachable.len or !reachable[et.target]) continue;
        if (et.block >= reachable.len or !reachable[et.block]) return error.UnsupportedChunk;
    }

    // Every removed internal backedge must target a dominator. Test that no
    // path from the region entry can reach the source while avoiding the
    // proposed header; accepting such an edge would turn a multi-entry SCC
    // into a falsely structured loop.
    if (mode == .fused) {
        const dominance_seen = try allocator.alloc(bool, plan.blocks.len);
        defer allocator.free(dominance_seen);
        var dominance_stack: std.ArrayListUnmanaged(u32) = .empty;
        defer dominance_stack.deinit(allocator);
        for (discover.items) |source| {
            const source_block = plan.blocks[source];
            for (source_block.successors[0..source_block.successor_count]) |target| {
                if (target >= reachable.len or !reachable[target] or !regionBackedge(plan, source, target) or
                    target == region_entry)
                    continue;
                @memset(dominance_seen, false);
                dominance_stack.clearRetainingCapacity();
                dominance_seen[region_entry] = true;
                try dominance_stack.append(allocator, region_entry);
                var dominance_index: usize = 0;
                while (dominance_index < dominance_stack.items.len) : (dominance_index += 1) {
                    const current = dominance_stack.items[dominance_index];
                    if (current == source) return error.UnsupportedChunk;
                    const current_block = plan.blocks[current];
                    for (current_block.successors[0..current_block.successor_count]) |successor| {
                        if (successor == target or successor >= reachable.len or !reachable[successor] or
                            dominance_seen[successor])
                            continue;
                        dominance_seen[successor] = true;
                        try dominance_stack.append(allocator, successor);
                    }
                    for (graph.exceptional_targets) |et| {
                        if (et.block != current) continue;
                        if (et.target == target or et.target >= reachable.len or !reachable[et.target] or
                            dominance_seen[et.target])
                            continue;
                        dominance_seen[et.target] = true;
                        try dominance_stack.append(allocator, et.target);
                    }
                }
            }
        }
    }

    const indegree = try allocator.alloc(u32, plan.blocks.len);
    defer allocator.free(indegree);
    @memset(indegree, 0);
    var region_count: usize = 0;
    var has_internal_backedge = false;
    for (reachable, 0..) |is_reachable, block_index| {
        if (!is_reachable) continue;
        region_count += 1;
        const block = plan.blocks[block_index];
        for (block.successors[0..block.successor_count]) |successor| {
            if (successor < reachable.len and reachable[successor]) {
                if (mode == .fused and regionBackedge(plan, @intCast(block_index), successor)) {
                    has_internal_backedge = true;
                    continue;
                }
                indegree[successor] = std.math.add(u32, indegree[successor], 1) catch
                    return error.UnsupportedChunk;
            }
        }
    }
    if (mode == .fused and !has_internal_backedge) return error.UnsupportedChunk;
    if (indegree[region_entry] != 0) return error.UnsupportedChunk;
    var topo: std.ArrayListUnmanaged(u32) = .empty;
    defer topo.deinit(allocator);
    try topo.append(allocator, region_entry);
    var topo_index: usize = 0;
    while (topo_index < topo.items.len) : (topo_index += 1) {
        const block_id = topo.items[topo_index];
        const block = plan.blocks[block_id];
        for (block.successors[0..block.successor_count]) |successor| {
            if (successor >= reachable.len or !reachable[successor]) continue;
            if (mode == .fused and regionBackedge(plan, block_id, successor)) continue;
            if (indegree[successor] == 0) return error.UnsupportedChunk;
            indegree[successor] -= 1;
            if (indegree[successor] == 0) try topo.append(allocator, successor);
        }
    }
    if (topo.items.len != region_count) return error.UnsupportedChunk;

    const longest = try allocator.alloc(u32, plan.blocks.len);
    defer allocator.free(longest);
    @memset(longest, 0);
    var reverse_index = topo.items.len;
    while (reverse_index != 0) {
        reverse_index -= 1;
        const block_id = topo.items[reverse_index];
        const block = plan.blocks[block_id];
        var longest_tail: u32 = 0;
        for (block.successors[0..block.successor_count]) |successor| {
            if (successor < reachable.len and reachable[successor] and
                !(mode == .fused and regionBackedge(plan, block_id, successor)))
                longest_tail = @max(longest_tail, longest[successor]);
        }
        longest[block_id] = std.math.add(u32, block.instruction_count, longest_tail) catch
            return error.UnsupportedChunk;
    }
    const maximum_steps = std.math.add(
        u32,
        plan.blocks[header_block].instruction_count,
        longest[region_entry],
    ) catch return error.UnsupportedChunk;

    var types: [jit.numeric_scratch_capacity]ValueType = @splat(.other);
    var initialized: [jit.numeric_scratch_capacity]bool = @splat(false);
    const required_numeric = try numericRequirements(graph, plan.blocks.len, allocator);
    for (osr.imports[entry.first_import + entry.local_count .. entry.first_import + entry.local_count + entry.stack_count]) |import|
        if (import.source != .stack_slot or import.destination >= required_numeric.len or required_numeric[import.destination])
            return error.UnsupportedChunk;
    var scratch_slots = graph.nodes.len;
    var operations: std.ArrayListUnmanaged(Operation) = .empty;
    errdefer operations.deinit(allocator);
    var runtime_lowering = RegionRuntimeLowering{ .chunk = chunk, .scratch_slots = &scratch_slots };
    var edge_operations: std.ArrayListUnmanaged(RegionEdgeOperations) = .empty;
    defer edge_operations.deinit(allocator);
    var next_synthetic_block = std.math.cast(u32, plan.blocks.len) orelse return error.UnsupportedChunk;

    try appendPrimitiveLeaves(graph, allocator, &operations, &types, &initialized);
    try appendBlockOperations(graph, header_block, true, allocator, &operations, &types, &initialized, &required_numeric, &runtime_lowering);
    if (types[outer.condition] != .boolean) return error.UnsupportedChunk;

    const entry_operations_block = next_synthetic_block;
    next_synthetic_block = std.math.add(u32, next_synthetic_block, 1) catch return error.UnsupportedChunk;
    try edge_operations.append(allocator, .{
        .from = header_block,
        .to = region_entry,
        .operations_block = entry_operations_block,
    });
    try appendEdgeCopies(graph, header_block, region_entry, entry_operations_block, allocator, &operations, &types, &initialized, &required_numeric, &scratch_slots);

    for (topo.items) |block_id| {
        for (graph.edges) |edge| {
            if (edge.to != block_id or edge.from == header_block) continue;
            if (edge.from >= reachable.len or !reachable[edge.from]) return error.UnsupportedChunk;
            if (mode == .fused and regionBackedge(plan, edge.from, edge.to)) continue;
            const operations_block = next_synthetic_block;
            next_synthetic_block = std.math.add(u32, next_synthetic_block, 1) catch
                return error.UnsupportedChunk;
            try edge_operations.append(allocator, .{
                .from = edge.from,
                .to = edge.to,
                .operations_block = operations_block,
            });
            try appendEdgeCopies(graph, edge.from, edge.to, operations_block, allocator, &operations, &types, &initialized, &required_numeric, &scratch_slots);
        }
        try appendBlockOperations(graph, block_id, false, allocator, &operations, &types, &initialized, &required_numeric, &runtime_lowering);
        if (plan.blocks[block_id].successor_count == 2) {
            const conditional = branchForBlock(graph.branches, block_id) orelse return error.UnsupportedChunk;
            if (types[conditional.condition] != .boolean) return error.UnsupportedChunk;
        }
    }

    var first_backedge: ?u32 = null;
    for (topo.items) |block_id| {
        const block = plan.blocks[block_id];
        for (block.successors[0..block.successor_count]) |successor| {
            const is_outer_backedge = successor == header_block;
            const is_internal_backedge = mode == .fused and successor < reachable.len and reachable[successor] and
                regionBackedge(plan, block_id, successor);
            if (!is_outer_backedge and !is_internal_backedge) continue;
            if (is_outer_backedge and first_backedge == null) first_backedge = block_id;
            const operations_block = next_synthetic_block;
            next_synthetic_block = std.math.add(u32, next_synthetic_block, 1) catch
                return error.UnsupportedChunk;
            try edge_operations.append(allocator, .{
                .from = block_id,
                .to = successor,
                .operations_block = operations_block,
            });
            try appendEdgeCopies(graph, block_id, successor, operations_block, allocator, &operations, &types, &initialized, &required_numeric, &scratch_slots);
        }
    }
    const recovery_backedge = first_backedge orelse return error.UnsupportedChunk;

    // Backedge `appendEdgeCopies` may widen a block-argument phi from `.boolean`
    // to `.other`; re-validate every branch condition after all backedges.
    if (types[outer.condition] != .boolean) return error.UnsupportedChunk;
    for (topo.items) |block_id| {
        if (plan.blocks[block_id].successor_count == 2) {
            const conditional = branchForBlock(graph.branches, block_id) orelse return error.UnsupportedChunk;
            if (types[conditional.condition] != .boolean) return error.UnsupportedChunk;
        }
    }

    var deopt_points: std.ArrayListUnmanaged(jit.DeoptPoint) = .empty;
    errdefer deopt_points.deinit(allocator);
    var deopt_values: std.ArrayListUnmanaged(jit.RecoveryValue) = .empty;
    errdefer deopt_values.deinit(allocator);
    var exit_deopts: std.ArrayListUnmanaged(RegionExitDeopt) = .empty;
    defer exit_deopts.deinit(allocator);
    var block_deopts: std.ArrayListUnmanaged(RegionBlockDeopt) = .empty;
    defer block_deopts.deinit(allocator);
    const state_deopt_indexes = try allocator.alloc(u16, graph.frame_states.len);
    defer allocator.free(state_deopt_indexes);
    @memset(state_deopt_indexes, std.math.maxInt(u16));
    for (graph.frame_states, 0..) |state, state_index| {
        const match_origin: u32 = switch (state.kind) {
            .effect, .call => state.origin,
            .continuation => blk: {
                if (state.origin == 0) continue;
                break :blk state.origin - 1;
            },
            else => continue,
        };
        var has_runtime_operation = false;
        for (operations.items) |operation| if (operation.kind == .runtime_operation and
            operation.block == state.block and operation.immediate == match_origin)
        {
            if (has_runtime_operation) return error.UnsupportedChunk;
            has_runtime_operation = true;
        };
        if (has_runtime_operation)
            state_deopt_indexes[state_index] = try appendFrameStateDeopt(
                graph,
                &initialized,
                state,
                allocator,
                &deopt_points,
                &deopt_values,
            );
    }
    const entry_index = try appendBlockEntryDeopt(graph, &initialized, header_block, allocator, &deopt_points, &deopt_values);
    const false_index = try appendEdgeDeopt(graph, &initialized, header_block, outer_exit, allocator, &deopt_points, &deopt_values);
    const true_index = try appendEdgeDeopt(graph, &initialized, recovery_backedge, header_block, allocator, &deopt_points, &deopt_values);
    if (mode == .fused) for (topo.items) |block_id| {
        try block_deopts.append(allocator, .{
            .block = block_id,
            .deopt_index = try appendBlockEntryDeopt(
                graph,
                &initialized,
                block_id,
                allocator,
                &deopt_points,
                &deopt_values,
            ),
        });
    };
    for (topo.items) |block_id| {
        const block = plan.blocks[block_id];
        for (block.successors[0..block.successor_count]) |successor| if (successor == outer_exit) {
            try exit_deopts.append(allocator, .{
                .from = block_id,
                .deopt_index = try appendEdgeDeopt(graph, &initialized, block_id, outer_exit, allocator, &deopt_points, &deopt_values),
            });
        };
    }

    longest[header_block] = maximum_steps;
    const identity_aliases: [jit.numeric_scratch_capacity]optimizer.ValueId = @splat(optimizer.ValueNode.none);
    var native_operations = try stageNativeOperationDescriptors(
        chunk,
        plan,
        graph,
        identity_aliases,
        allocator,
        &operations,
        &scratch_slots,
        .block_local,
        state_deopt_indexes,
        &required_numeric,
        maximum_steps,
        longest,
    );
    errdefer if (native_operations.len != 0) allocator.free(native_operations);

    const enum_cleanup = try publishEnumExceptionalCleanup(
        chunk,
        plan,
        graph,
        allocator,
        &operations,
        &scratch_slots,
        &types,
        &deopt_points,
        &deopt_values,
        native_operations,
    );
    native_operations = enum_cleanup.descriptors;
    const native_operation_names = try allocator.alloc(?[]const u8, native_operations.len);
    errdefer if (native_operation_names.len != 0) allocator.free(native_operation_names);
    for (native_operations, 0..) |descriptor, index| {
        if (descriptor.origin >= chunk.code.items.len) return error.UnsupportedChunk;
        const inst = chunk.code.items[descriptor.origin];
        native_operation_names[index] = if (inst.op == .load_var_or_undef or inst.op == .store_var or inst.op == .def_var or inst.op == .def_lex or inst.op == .load_var or
            inst.op == .get_prop or inst.op == .set_prop or
            inst.op == .private_in or inst.op == .call_method or inst.op == .tail_call_method or
            inst.op == .init_prop)
        name: {
            if (inst.a >= chunk.names.items.len) return error.UnsupportedChunk;
            break :name chunk.names.items[inst.a];
        } else null;
    }
    const native_call_sites = try collectNativeCallSites(chunk, native_operations, allocator);
    errdefer if (native_call_sites.len != 0) allocator.free(native_call_sites);
    const native_evaluation_sites = try collectNativeEvaluationSites(chunk, native_operations, allocator);
    errdefer if (native_evaluation_sites.len != 0) allocator.free(native_evaluation_sites);
    const native_property_caches = try allocator.alloc(jit.NativePropertyCache, native_operations.len);
    errdefer if (native_property_caches.len != 0) allocator.free(native_property_caches);
    @memset(native_property_caches, .{});
    const parallel_inline_caches = bc.ic_seqlock_enabled.load(.monotonic);
    for (native_operations, native_property_caches) |descriptor, *property_cache| {
        if (descriptor.origin >= chunk.code.items.len) continue;
        const instruction = chunk.code.items[descriptor.origin];
        if (instruction.op != .get_prop and instruction.op != .set_prop) continue;
        if (instruction.a >= chunk.names.items.len) return error.UnsupportedChunk;
        const name = chunk.names.items[instruction.a];
        const ic = chunk.icAt(descriptor.origin) orelse continue;
        const snapshot = ic.snapshotMode(parallel_inline_caches) orelse continue;
        for (snapshot.shapes, snapshot.slots, 0..) |maybe_shape, slot, cache_index| {
            const shape = maybe_shape orelse continue;
            if (shape.lookup(name) != slot) continue;
            property_cache.shape_tokens[cache_index] = @intFromPtr(shape);
            property_cache.slots[cache_index] = slot;
        }
        if (instruction.op == .get_prop) if (snapshot.inherited_holder_shape) |holder_shape| {
            if (holder_shape.lookup(name) == snapshot.inherited_slot) {
                property_cache.inherited_receiver_shape_token = if (snapshot.inherited_receiver_shape) |shape|
                    @intFromPtr(shape)
                else if (snapshot.inherited_receiver_shape_is_null)
                    jit.NativePropertyCache.empty_receiver_shape_token
                else
                    0;
                property_cache.inherited_holder_shape_token = @intFromPtr(holder_shape);
                property_cache.inherited_slot = snapshot.inherited_slot;
            }
        };
    }
    const native_exceptional_targets = try lowerNativeExceptionalTargets(plan, allocator);
    errdefer if (native_exceptional_targets.len != 0) allocator.free(native_exceptional_targets);

    var region_blocks: std.ArrayListUnmanaged(LoopRegionBlock) = .empty;
    defer region_blocks.deinit(allocator);
    for (topo.items) |block_id| {
        const block = plan.blocks[block_id];
        var block_runtime_steps: u32 = 0;
        for (operations.items) |operation| if (operation.kind == .runtime_operation and operation.block == block_id) {
            if (operation.immediate >= native_operations.len) return error.UnsupportedChunk;
            block_runtime_steps = std.math.add(
                u32,
                block_runtime_steps,
                native_operations[operation.immediate].step_delta,
            ) catch return error.UnsupportedChunk;
        };
        if (block_runtime_steps > block.instruction_count) return error.UnsupportedChunk;
        var lowered = LoopRegionBlock{
            .block = block_id,
            .successor_count = block.successor_count,
            .steps = std.math.cast(u12, block.instruction_count) orelse return error.UnsupportedChunk,
            .runtime_steps = std.math.cast(u12, block_runtime_steps) orelse return error.UnsupportedChunk,
            .entry_deopt_index = if (mode == .fused)
                regionBlockDeopt(block_deopts.items, block_id) orelse return error.UnsupportedChunk
            else
                entry_index,
        };
        var targets: [2]u32 = undefined;
        if (block.successor_count == 2) {
            const conditional = branchForBlock(graph.branches, block_id) orelse return error.UnsupportedChunk;
            lowered.condition = std.math.cast(u8, conditional.condition) orelse return error.UnsupportedChunk;
            lowered.condition_origin = conditional.origin;
            targets[0] = conditional.false_block;
            targets[1] = conditional.true_block;
        } else {
            targets[0] = block.successors[0];
        }
        for (targets[0..block.successor_count], 0..) |target, target_index| {
            lowered.successors[target_index] = if (target == header_block)
                .{
                    .kind = .header,
                    .block = target,
                    .operations_block = regionEdgeOperations(edge_operations.items, block_id, target) orelse
                        return error.UnsupportedChunk,
                }
            else if (target == outer_exit)
                .{
                    .kind = .exit,
                    .block = target,
                    .deopt_index = regionExitDeopt(exit_deopts.items, block_id) orelse
                        return error.UnsupportedChunk,
                }
            else if (target < reachable.len and reachable[target]) lowered_target: {
                const is_backedge = mode == .fused and regionBackedge(plan, block_id, target);
                break :lowered_target .{
                    .kind = .block,
                    .block = target,
                    .operations_block = regionEdgeOperations(edge_operations.items, block_id, target) orelse
                        return error.UnsupportedChunk,
                    .moving_safepoint = is_backedge,
                    .safepoint_deopt_index = if (is_backedge)
                        regionBlockDeopt(block_deopts.items, target) orelse return error.UnsupportedChunk
                    else
                        0,
                };
            } else return error.UnsupportedChunk;
        }
        try region_blocks.append(allocator, lowered);
    }

    const owned_operations = try operations.toOwnedSlice(allocator);
    errdefer allocator.free(owned_operations);
    const owned_deopt_points = try deopt_points.toOwnedSlice(allocator);
    errdefer allocator.free(owned_deopt_points);
    const owned_deopt_values = try deopt_values.toOwnedSlice(allocator);
    errdefer allocator.free(owned_deopt_values);
    const owned_deopt_handlers = try ownRecoveryHandlers(allocator, graph.handler_states);
    errdefer allocator.free(owned_deopt_handlers);
    const stack_maps = try typedRecoveryStackMaps(allocator, owned_deopt_points, owned_deopt_values, &types);
    errdefer allocator.free(stack_maps);
    const owned_region_blocks = try region_blocks.toOwnedSlice(allocator);
    errdefer allocator.free(owned_region_blocks);
    for (native_operations) |descriptor| {
        if (descriptor.deopt_index >= stack_maps.len) return error.UnsupportedChunk;
        const end = @as(usize, descriptor.first_input) + descriptor.input_count;
        if (end > jit.numeric_scratch_capacity) return error.UnsupportedChunk;
        for (descriptor.first_input..end) |slot| stack_maps[descriptor.deopt_index].scratch_pointer_slots |=
            @as(u128, 1) << (std.math.cast(u7, slot) orelse return error.UnsupportedChunk);
        if (descriptor.result_count > 1) {
            if (descriptor.result_count > 4) return error.UnsupportedChunk;
            stack_maps[descriptor.deopt_index].operation_result_pointer_slots =
                @intCast((@as(u8, 1) << @intCast(descriptor.result_count)) - 1);
        }
    }

    var local_mask: u64 = 0;
    for (osr.imports[entry.first_import .. entry.first_import + entry.local_count]) |import| {
        if ((import.source != .frame_slot and import.source != .frame_location) or import.source_index >= 64 or import.destination >= required_numeric.len)
            return error.UnsupportedChunk;
        if (required_numeric[import.destination]) local_mask |= @as(u64, 1) << @intCast(import.source_index);
    }
    const header_steps = std.math.cast(u12, plan.blocks[header_block].instruction_count) orelse
        return error.UnsupportedChunk;
    var header_runtime_steps_u32: u32 = 0;
    for (owned_operations) |operation| if (operation.kind == .runtime_operation and operation.block == header_block) {
        if (operation.immediate >= native_operations.len) return error.UnsupportedChunk;
        header_runtime_steps_u32 = std.math.add(
            u32,
            header_runtime_steps_u32,
            native_operations[operation.immediate].step_delta,
        ) catch return error.UnsupportedChunk;
    };
    if (header_runtime_steps_u32 > header_steps) return error.UnsupportedChunk;
    const header_runtime_steps: u12 = @intCast(header_runtime_steps_u32);
    _ = std.math.add(u32, maximum_steps, enum_cleanup.step_count) catch return error.UnsupportedChunk;
    const iteration_steps = std.math.cast(u12, maximum_steps) orelse return error.UnsupportedChunk;
    if (graph.canonical_locals) for (stack_maps) |*map| {
        map.frame_pointer_slots = 0;
    };
    const lowered: Program = .{
        .allocator = allocator,
        .operations = owned_operations,
        .result = 0,
        .branch = null,
        .side_exit = null,
        .side_exit_branch = .{
            .condition = @intCast(outer.condition),
            .entry_deopt_index = entry_index,
            .false_deopt_index = false_index,
            .true_deopt_index = true_index,
            .false_steps = header_steps,
            .true_steps = iteration_steps,
            .backedge_steps = iteration_steps,
            .origin = outer.origin,
        },
        .loop_region_blocks = owned_region_blocks,
        .loop_region_entry_operations_block = entry_operations_block,
        .loop_region_header_steps = header_steps,
        .loop_region_header_runtime_steps = header_runtime_steps,
        .loop_region_dynamic_checks = mode == .fused,
        .scratch_slots = @intCast(scratch_slots),
        .frame_slots = chunk.local_count,
        .canonical_locals = graph.canonical_locals,
        .required_numeric_slots = local_mask,
        .bytecode_steps = maximum_steps,
        .enum_cleanup_steps = enum_cleanup.step_count,
        .deopt_points = owned_deopt_points,
        .deopt_values = owned_deopt_values,
        .deopt_handlers = owned_deopt_handlers,
        .stack_maps = stack_maps,
        .native_operations = native_operations,
        .native_exceptional_targets = native_exceptional_targets,
        .native_operation_names = native_operation_names,
        .native_property_caches = native_property_caches,
        .native_call_sites = native_call_sites,
        .native_evaluation_sites = native_evaluation_sites,
        .osr = osr,
        .execution_block = header_block,
        .entry_enabled = false,
    };
    if (builtin.is_test) lowered.verifyForTesting();
    return lowered;
}

fn lowerGeneralLoopOsr(chunk: *const bc.Chunk, plan: *const optimizer.Plan, allocator: std.mem.Allocator) !Program {
    return lowerRegionOsr(chunk, plan, allocator, .dag);
}

fn lowerFusedLoopOsr(chunk: *const bc.Chunk, plan: *const optimizer.Plan, allocator: std.mem.Allocator) !Program {
    return lowerRegionOsr(chunk, plan, allocator, .fused);
}

fn sumInstructionCounts(plan: *const optimizer.Plan, blocks: []const u32) error{UnsupportedChunk}!u32 {
    var total: u32 = 0;
    for (blocks) |block| {
        if (block >= plan.blocks.len) return error.UnsupportedChunk;
        total = std.math.add(u32, total, plan.blocks[block].instruction_count) catch return error.UnsupportedChunk;
    }
    return total;
}

fn primitiveStackMaps(allocator: std.mem.Allocator, deopt_count: usize) ![]jit.StackMap {
    const maps = try allocator.alloc(jit.StackMap, deopt_count);
    for (maps, 0..) |*map, index| map.* = .{
        .deopt_index = std.math.cast(u16, index) orelse {
            allocator.free(maps);
            return error.UnsupportedChunk;
        },
    };
    return maps;
}

fn typedRecoveryStackMaps(
    allocator: std.mem.Allocator,
    points: []const jit.DeoptPoint,
    values: []const jit.RecoveryValue,
    types: *const [jit.numeric_scratch_capacity]ValueType,
) ![]jit.StackMap {
    const maps = try primitiveStackMaps(allocator, points.len);
    errdefer allocator.free(maps);
    for (points, maps) |point, *map| {
        const first: usize = point.first_value;
        const count: usize = point.local_count + point.stack_count;
        if (first > values.len or count > values.len - first) return error.UnsupportedChunk;
        for (values[first .. first + count]) |recovery| switch (recovery.source) {
            .frame_slot => map.frame_pointer_slots |= @as(u64, 1) <<
                (std.math.cast(u6, recovery.index) orelse return error.UnsupportedChunk),
            .scratch_slot => {
                if (recovery.index >= types.len) return error.UnsupportedChunk;
                if (types[recovery.index] == .other) map.scratch_pointer_slots |= @as(u128, 1) <<
                    (std.math.cast(u7, recovery.index) orelse return error.UnsupportedChunk);
            },
            .constant => {},
        };
        switch (point.accumulator.source) {
            .frame_slot => map.frame_pointer_slots |= @as(u64, 1) <<
                (std.math.cast(u6, point.accumulator.index) orelse return error.UnsupportedChunk),
            .scratch_slot => {
                if (point.accumulator.index >= types.len) return error.UnsupportedChunk;
                if (types[point.accumulator.index] == .other) map.scratch_pointer_slots |= @as(u128, 1) <<
                    (std.math.cast(u7, point.accumulator.index) orelse return error.UnsupportedChunk);
            },
            .constant => {},
        }
    }
    return maps;
}

fn ownRecoveryHandlers(allocator: std.mem.Allocator, handlers: []const optimizer.HandlerState) ![]jit.RecoveryHandler {
    const owned = try allocator.alloc(jit.RecoveryHandler, handlers.len);
    errdefer allocator.free(owned);
    for (handlers, owned) |handler, *recovery| recovery.* = .{
        .catch_ip = handler.catch_ip,
        .finally_ip = handler.finally_ip,
        .stack_depth = std.math.cast(u16, handler.stack_depth) orelse return error.UnsupportedChunk,
        .environment_depth = std.math.cast(u16, handler.environment_depth) orelse return error.UnsupportedChunk,
        .class_strict_depth = std.math.cast(u16, handler.class_strict_depth) orelse return error.UnsupportedChunk,
    };
    return owned;
}

fn appendPrimitiveLeaves(
    graph: *const optimizer.ValueGraph,
    allocator: std.mem.Allocator,
    operations: *std.ArrayListUnmanaged(Operation),
    types: *[jit.numeric_scratch_capacity]ValueType,
    initialized: *[jit.numeric_scratch_capacity]bool,
) !void {
    for (graph.nodes) |node| switch (node.kind) {
        .frame_slot => {
            if (!graph.canonical_locals) return error.UnsupportedChunk;
            types[node.id] = .location;
            try operations.append(allocator, .{ .kind = .frame_slot, .destination = @intCast(node.id), .block = optimizer.Block.none, .immediate = node.immediate, .origin = node.origin });
            initialized[node.id] = true;
        },
        .constant => {
            const constant = Value.fromRawBits(node.immediate);
            types[node.id] = if (constant.isNumber()) .number else if (constant.isBoolean()) .boolean else .other;
            try operations.append(allocator, .{
                .kind = .constant,
                .destination = @intCast(node.id),
                .block = optimizer.Block.none,
                .immediate = node.immediate,
                .origin = node.origin,
            });
            initialized[node.id] = true;
        },
        .true, .false => {
            types[node.id] = .boolean;
            try operations.append(allocator, .{
                .kind = .constant,
                .destination = @intCast(node.id),
                .block = optimizer.Block.none,
                .immediate = Value.boolVal(node.kind == .true).rawBits(),
                .origin = node.origin,
            });
            initialized[node.id] = true;
        },
        .undefined => {
            types[node.id] = .other;
            try operations.append(allocator, .{
                .kind = .constant,
                .destination = @intCast(node.id),
                .block = optimizer.Block.none,
                .immediate = Value.undef().rawBits(),
                .origin = node.origin,
            });
            initialized[node.id] = true;
        },
        .null => {
            types[node.id] = .other;
            try operations.append(allocator, .{
                .kind = .constant,
                .destination = @intCast(node.id),
                .block = optimizer.Block.none,
                .immediate = Value.nul().rawBits(),
                .origin = node.origin,
            });
            initialized[node.id] = true;
        },
        else => {},
    };
}

fn numericRequirements(
    graph: *const optimizer.ValueGraph,
    block_count: usize,
    allocator: std.mem.Allocator,
) error{ OutOfMemory, UnsupportedChunk }![jit.numeric_scratch_capacity]bool {
    var required: [jit.numeric_scratch_capacity]bool = @splat(false);
    for (graph.nodes) |node| switch (node.kind) {
        .add, .sub, .mul, .div, .mod, .lt, .le, .gt, .ge, .eq, .neq, .eq_strict, .neq_strict => {
            if (node.lhs >= required.len or node.rhs >= required.len) return error.UnsupportedChunk;
            required[node.lhs] = true;
            required[node.rhs] = true;
        },
        else => {},
    };

    // Precompute block_argument ordinals in O(N) before the fixed-point loop.
    // Size `per_block_counts` dynamically to `block_count` so compacted OSR
    // loops whose original header block ID >= 128 are never rejected.
    var arg_ordinals: [jit.numeric_scratch_capacity]u16 = @splat(0);
    const per_block_counts = try allocator.alloc(u16, block_count);
    defer allocator.free(per_block_counts);
    @memset(per_block_counts, 0);
    for (graph.nodes) |node| if (node.kind == .block_argument) {
        if (node.id >= arg_ordinals.len or node.block >= per_block_counts.len) return error.UnsupportedChunk;
        arg_ordinals[node.id] = per_block_counts[node.block];
        per_block_counts[node.block] += 1;
    };

    // Numeric phi inputs require their matching source on every predecessor.
    // Iterate to a fixed point so loop-carried chains reach the OSR import.
    var changed = true;
    while (changed) {
        changed = false;
        for (graph.nodes) |node| {
            if (node.kind != .block_argument or !required[node.id]) continue;
            const ordinal: usize = arg_ordinals[node.id];
            for (graph.edges) |edge| {
                if (edge.to != node.block or ordinal >= edge.argument_count) continue;
                const source = graph.edge_arguments[edge.first_argument + ordinal];
                if (source >= required.len) return error.UnsupportedChunk;
                if (!required[source]) {
                    required[source] = true;
                    changed = true;
                }
            }
        }
    }
    return required;
}

fn appendEdgeCopies(
    graph: *const optimizer.ValueGraph,
    from: u32,
    to: u32,
    operation_block: u32,
    allocator: std.mem.Allocator,
    operations: *std.ArrayListUnmanaged(Operation),
    types: *[jit.numeric_scratch_capacity]ValueType,
    initialized: *[jit.numeric_scratch_capacity]bool,
    required_numeric: *const [jit.numeric_scratch_capacity]bool,
    scratch_slots: *usize,
) !void {
    var found: ?optimizer.Edge = null;
    for (graph.edges) |edge| if (edge.from == from and edge.to == to) {
        if (found != null) return error.UnsupportedChunk;
        found = edge;
    };
    const edge = found orelse return error.UnsupportedChunk;
    var copies: [jit.numeric_scratch_capacity]CopyPair = undefined;
    var source_types: [jit.numeric_scratch_capacity]ValueType = undefined;
    var copy_count: usize = 0;
    for (graph.nodes) |node| if (node.kind == .block_argument and node.block == to) {
        if (copy_count >= edge.argument_count) return error.UnsupportedChunk;
        const source = graph.edge_arguments[edge.first_argument + copy_count];
        if (source >= initialized.len or !initialized[source]) return error.UnsupportedChunk;
        if (required_numeric[node.id] and types[source] != .number) return error.UnsupportedChunk;
        copies[copy_count] = .{
            .destination = @intCast(node.id),
            .source = @intCast(source),
        };
        source_types[copy_count] = types[source];
        copy_count += 1;
    };
    if (copy_count != edge.argument_count) return error.UnsupportedChunk;

    // Validate the complete incoming state before mutating type/initialization
    // state, then schedule the assignment with true parallel-copy semantics.
    // One-slot-per-SSA lowering makes current graphs acyclic, while the cycle
    // breaker keeps this boundary correct when scratch slots are coalesced.
    try appendParallelCopies(allocator, operations, operation_block, copies[0..copy_count], scratch_slots);
    for (copies[0..copy_count], source_types[0..copy_count]) |copy, source_type| {
        const destination = copy.destination;
        const incoming_type: ValueType = if (required_numeric[destination]) .number else source_type;
        if (initialized[destination] and types[destination] != incoming_type) {
            if (required_numeric[destination]) return error.UnsupportedChunk;
            types[destination] = .other;
        } else {
            types[destination] = incoming_type;
        }
        initialized[destination] = true;
    }
}

fn appendParallelCopies(
    allocator: std.mem.Allocator,
    operations: *std.ArrayListUnmanaged(Operation),
    operation_block: u32,
    copies: []const CopyPair,
    scratch_slots: *usize,
) !void {
    var pending: [jit.numeric_scratch_capacity]CopyPair = undefined;
    var pending_count: usize = 0;
    for (copies) |copy| {
        if (copy.destination >= jit.numeric_scratch_capacity or copy.source >= jit.numeric_scratch_capacity)
            return error.UnsupportedChunk;
        if (copy.destination == copy.source) continue;
        if (pending_count == pending.len) return error.UnsupportedChunk;
        for (pending[0..pending_count]) |existing| if (existing.destination == copy.destination)
            return error.UnsupportedChunk;
        pending[pending_count] = copy;
        pending_count += 1;
    }

    var temporary_slot: ?u8 = null;
    while (pending_count != 0) {
        var ready: ?usize = null;
        for (pending[0..pending_count], 0..) |copy, index| {
            var destination_is_live_source = false;
            for (pending[0..pending_count]) |other| if (other.source == copy.destination) {
                destination_is_live_source = true;
                break;
            };
            if (!destination_is_live_source) {
                ready = index;
                break;
            }
        }

        if (ready) |index| {
            const copy = pending[index];
            try operations.append(allocator, .{
                .kind = .copy,
                .destination = copy.destination,
                .block = operation_block,
                .lhs = copy.source,
            });
            for (index + 1..pending_count) |next| pending[next - 1] = pending[next];
            pending_count -= 1;
            continue;
        }

        const saved_destination = pending[0].destination;
        const temporary = temporary_slot orelse temporary: {
            if (scratch_slots.* >= jit.numeric_scratch_capacity) return error.UnsupportedChunk;
            const slot: u8 = @intCast(scratch_slots.*);
            scratch_slots.* += 1;
            temporary_slot = slot;
            break :temporary slot;
        };
        try operations.append(allocator, .{
            .kind = .copy,
            .destination = temporary,
            .block = operation_block,
            .lhs = saved_destination,
        });
        for (pending[0..pending_count]) |*copy| {
            if (copy.source == saved_destination) copy.source = temporary;
        }
    }
}

const RegionRuntimeLowering = struct {
    chunk: *const bc.Chunk,
    scratch_slots: *usize,
    binary_inputs: ?u8 = null,
    ternary_inputs: ?u8 = null,

    fn stageFrameInputs(
        self: *RegionRuntimeLowering,
        graph: *const optimizer.ValueGraph,
        node: optimizer.ValueNode,
        state_kind: optimizer.FrameStateKind,
        initialized: *const [jit.numeric_scratch_capacity]bool,
        allocator: std.mem.Allocator,
        operations: *std.ArrayListUnmanaged(Operation),
    ) !u8 {
        if (node.origin >= self.chunk.code.items.len) return error.UnsupportedChunk;
        const input_count = optimizer.nativeOperationInputCount(self.chunk.code.items[node.origin]) orelse
            return error.UnsupportedChunk;
        var state: ?optimizer.FrameState = null;
        for (graph.frame_states) |candidate| if (candidate.kind == state_kind and
            candidate.block == node.block and candidate.origin == node.origin)
        {
            if (state != null) return error.UnsupportedChunk;
            state = candidate;
        };
        const frame_state = state orelse return error.UnsupportedChunk;
        if (input_count > frame_state.stack_count) return error.UnsupportedChunk;
        if (input_count == 0) return std.math.cast(u8, node.id) orelse error.UnsupportedChunk;
        if (self.scratch_slots.* + input_count > jit.numeric_scratch_capacity)
            return error.UnsupportedChunk;
        const first = std.math.cast(u8, self.scratch_slots.*) orelse return error.UnsupportedChunk;
        const stack_start: usize = frame_state.first_value + frame_state.local_count;
        const source_start = stack_start + frame_state.stack_count - input_count;
        for (graph.frame_state_values[source_start .. source_start + input_count]) |source| {
            if (source >= initialized.len or !initialized[source]) return error.UnsupportedChunk;
            try operations.append(allocator, .{
                .kind = .copy,
                .destination = @intCast(self.scratch_slots.*),
                .block = node.block,
                .lhs = @intCast(source),
                .origin = node.origin,
            });
            self.scratch_slots.* += 1;
        }
        return first;
    }

    fn stageBinaryInputs(
        self: *RegionRuntimeLowering,
        allocator: std.mem.Allocator,
        operations: *std.ArrayListUnmanaged(Operation),
        block: u32,
        origin: u32,
        lhs: u8,
        rhs: u8,
    ) !u8 {
        const first = self.binary_inputs orelse first: {
            if (self.scratch_slots.* + 2 > jit.numeric_scratch_capacity) return error.UnsupportedChunk;
            const slot = std.math.cast(u8, self.scratch_slots.*) orelse return error.UnsupportedChunk;
            self.scratch_slots.* += 2;
            self.binary_inputs = slot;
            break :first slot;
        };
        try operations.append(allocator, .{ .kind = .copy, .destination = first, .block = block, .lhs = lhs, .origin = origin });
        try operations.append(allocator, .{ .kind = .copy, .destination = first + 1, .block = block, .lhs = rhs, .origin = origin });
        return first;
    }

    fn stageTernaryInputs(
        self: *RegionRuntimeLowering,
        allocator: std.mem.Allocator,
        operations: *std.ArrayListUnmanaged(Operation),
        block: u32,
        origin: u32,
        first_source: u8,
        second_source: u8,
        third_source: u8,
    ) !u8 {
        const first = self.ternary_inputs orelse first: {
            if (self.scratch_slots.* + 3 > jit.numeric_scratch_capacity) return error.UnsupportedChunk;
            const slot = std.math.cast(u8, self.scratch_slots.*) orelse return error.UnsupportedChunk;
            self.scratch_slots.* += 3;
            self.ternary_inputs = slot;
            break :first slot;
        };
        try operations.append(allocator, .{ .kind = .copy, .destination = first, .block = block, .lhs = first_source, .origin = origin });
        try operations.append(allocator, .{ .kind = .copy, .destination = first + 1, .block = block, .lhs = second_source, .origin = origin });
        try operations.append(allocator, .{ .kind = .copy, .destination = first + 2, .block = block, .lhs = third_source, .origin = origin });
        return first;
    }
};

fn appendBlockOperations(
    graph: *const optimizer.ValueGraph,
    block: u32,
    imports_block_arguments: bool,
    allocator: std.mem.Allocator,
    operations: *std.ArrayListUnmanaged(Operation),
    types: *[jit.numeric_scratch_capacity]ValueType,
    initialized: *[jit.numeric_scratch_capacity]bool,
    required_numeric: *const [jit.numeric_scratch_capacity]bool,
    runtime_lowering: ?*RegionRuntimeLowering,
) !void {
    for (graph.nodes) |node| {
        if (node.block != block) continue;
        switch (node.kind) {
            .block_argument => {
                if (!initialized[node.id] and !imports_block_arguments) return error.UnsupportedChunk;
                const expected: ValueType = if (required_numeric[node.id]) .number else .other;
                if (initialized[node.id] and required_numeric[node.id] and types[node.id] != .number)
                    return error.UnsupportedChunk;
                if (!initialized[node.id]) types[node.id] = expected;
                initialized[node.id] = true;
            },
            .constant, .true, .false, .frame_slot => {}, // emitted once before control flow
            .add, .sub, .mul, .div, .mod, .lt, .le, .gt, .ge, .eq, .neq, .eq_strict, .neq_strict => {
                if (node.lhs >= graph.nodes.len or node.rhs >= graph.nodes.len or
                    types[node.lhs] != .number or types[node.rhs] != .number)
                    return error.UnsupportedChunk;
                const kind: OperationKind = switch (node.kind) {
                    .add => .add,
                    .sub => .sub,
                    .mul => .mul,
                    .div => .div,
                    .mod => .mod,
                    .lt => .lt,
                    .le => .le,
                    .gt => .gt,
                    .ge => .ge,
                    .eq, .eq_strict => .eq,
                    .neq, .neq_strict => .neq,
                    else => unreachable,
                };
                types[node.id] = switch (kind) {
                    .lt, .le, .gt, .ge, .eq, .neq => .boolean,
                    else => .number,
                };
                try operations.append(allocator, .{
                    .kind = kind,
                    .destination = @intCast(node.id),
                    .block = block,
                    .lhs = @intCast(node.lhs),
                    .rhs = @intCast(node.rhs),
                    .origin = node.origin,
                });
                initialized[node.id] = true;
            },
            .branch_predicate => {
                if (node.lhs >= initialized.len or !initialized[node.lhs]) return error.UnsupportedChunk;
                types[node.id] = .boolean;
                initialized[node.id] = true;
                try operations.append(allocator, .{ .kind = .branch_predicate, .destination = @intCast(node.id), .block = block, .lhs = @intCast(node.lhs), .immediate = node.immediate, .origin = node.origin });
            },
            .binding_base => {
                if (node.lhs >= initialized.len or !initialized[node.lhs]) return error.UnsupportedChunk;
                types[node.id] = .other;
                initialized[node.id] = true;
                try operations.append(allocator, .{ .kind = .runtime_base, .destination = @intCast(node.id), .block = block, .lhs = @intCast(node.lhs), .origin = node.origin });
            },
            .load_managed_constant, .make_closure, .load_frame, .store_frame, .init_frame, .iter_of, .assert_iter_result, .iter_close, .iter_close_completion, .iter_of_record, .iter_step, .iter_materialize, .enum_keys, .enum_next, .enum_end_completion, .enter_block, .exit_block, .prepare_class_heritage, .prepare_class_private_environment, .eval_class, .load_var_or_undef, .store_var, .def_var, .def_lex, .init_declarations, .copy_annex_b, .resolve_binding_ref, .load_binding_ref, .clear_binding_ref, .store_binding_ref, .load_var, .load_this, .load_new_target, .load_capture => {
                const runtime = runtime_lowering orelse return error.UnsupportedChunk;
                const first_input = try runtime.stageFrameInputs(
                    graph,
                    node,
                    .effect,
                    initialized,
                    allocator,
                    operations,
                );
                types[node.id] = if (required_numeric[node.id]) .number else .other;
                try operations.append(allocator, .{
                    .kind = .runtime_operation,
                    .destination = @intCast(node.id),
                    .block = block,
                    .lhs = first_input,
                    .immediate = node.origin,
                    .origin = node.origin,
                });
                initialized[node.id] = true;
            },
            .store_capture,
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
            .private_in,
            => {
                if (runtime_lowering == null or node.lhs >= initialized.len or !initialized[node.lhs])
                    return error.UnsupportedChunk;
                types[node.id] = if (node.kind == .not or node.kind == .private_in)
                    .boolean
                else if (node.kind == .pos or required_numeric[node.id])
                    .number
                else
                    .other;
                try operations.append(allocator, .{
                    .kind = .runtime_operation,
                    .destination = @intCast(node.id),
                    .block = block,
                    .lhs = @intCast(node.lhs),
                    .immediate = node.origin,
                    .origin = node.origin,
                });
                initialized[node.id] = true;
            },
            .pow,
            .bit_and,
            .bit_or,
            .bit_xor,
            .shl,
            .shr,
            .ushr,
            .in_op,
            .instance_of,
            => {
                const runtime = runtime_lowering orelse return error.UnsupportedChunk;
                if (node.lhs >= initialized.len or node.rhs >= initialized.len or
                    !initialized[node.lhs] or !initialized[node.rhs])
                    return error.UnsupportedChunk;
                const first_input = try runtime.stageBinaryInputs(
                    allocator,
                    operations,
                    block,
                    node.origin,
                    @intCast(node.lhs),
                    @intCast(node.rhs),
                );
                types[node.id] = if (node.kind == .in_op or node.kind == .instance_of)
                    .boolean
                else if (required_numeric[node.id])
                    .number
                else
                    .other;
                try operations.append(allocator, .{
                    .kind = .runtime_operation,
                    .destination = @intCast(node.id),
                    .block = block,
                    .lhs = first_input,
                    .immediate = node.origin,
                    .origin = node.origin,
                });
                initialized[node.id] = true;
            },
            .get_prop => {
                if (runtime_lowering == null or node.lhs >= initialized.len or !initialized[node.lhs])
                    return error.UnsupportedChunk;
                types[node.id] = if (required_numeric[node.id]) .number else .other;
                try operations.append(allocator, .{
                    .kind = .runtime_operation,
                    .destination = @intCast(node.id),
                    .block = block,
                    .lhs = @intCast(node.lhs),
                    .immediate = node.origin,
                    .origin = node.origin,
                });
                initialized[node.id] = true;
            },
            .get_index => {
                const runtime = runtime_lowering orelse return error.UnsupportedChunk;
                if (node.lhs >= initialized.len or node.rhs >= initialized.len or
                    !initialized[node.lhs] or !initialized[node.rhs])
                    return error.UnsupportedChunk;
                const first_input = try runtime.stageBinaryInputs(
                    allocator,
                    operations,
                    block,
                    node.origin,
                    @intCast(node.lhs),
                    @intCast(node.rhs),
                );
                types[node.id] = if (required_numeric[node.id]) .number else .other;
                try operations.append(allocator, .{
                    .kind = .runtime_operation,
                    .destination = @intCast(node.id),
                    .block = block,
                    .lhs = first_input,
                    .immediate = node.origin,
                    .origin = node.origin,
                });
                initialized[node.id] = true;
            },
            .set_prop => {
                const runtime = runtime_lowering orelse return error.UnsupportedChunk;
                if (node.lhs >= initialized.len or node.rhs >= initialized.len or
                    !initialized[node.lhs] or !initialized[node.rhs])
                    return error.UnsupportedChunk;
                const first_input = try runtime.stageBinaryInputs(
                    allocator,
                    operations,
                    block,
                    node.origin,
                    @intCast(node.lhs),
                    @intCast(node.rhs),
                );
                types[node.id] = .other;
                try operations.append(allocator, .{
                    .kind = .runtime_operation,
                    .destination = @intCast(node.id),
                    .block = block,
                    .lhs = first_input,
                    .immediate = node.origin,
                    .origin = node.origin,
                });
                initialized[node.id] = true;
            },
            .set_index => {
                const runtime = runtime_lowering orelse return error.UnsupportedChunk;
                if (node.lhs >= initialized.len or node.rhs >= initialized.len or node.third >= initialized.len or
                    !initialized[node.lhs] or !initialized[node.rhs] or !initialized[node.third])
                    return error.UnsupportedChunk;
                const first_input = try runtime.stageTernaryInputs(
                    allocator,
                    operations,
                    block,
                    node.origin,
                    @intCast(node.lhs),
                    @intCast(node.rhs),
                    @intCast(node.third),
                );
                types[node.id] = .other;
                try operations.append(allocator, .{
                    .kind = .runtime_operation,
                    .destination = @intCast(node.id),
                    .block = block,
                    .lhs = first_input,
                    .immediate = node.origin,
                    .origin = node.origin,
                });
                initialized[node.id] = true;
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
                const runtime = runtime_lowering orelse return error.UnsupportedChunk;
                const first_input = try runtime.stageFrameInputs(
                    graph,
                    node,
                    .call,
                    initialized,
                    allocator,
                    operations,
                );
                types[node.id] = .other;
                try operations.append(allocator, .{
                    .kind = .runtime_operation,
                    .destination = @intCast(node.id),
                    .block = block,
                    .lhs = first_input,
                    .immediate = node.origin,
                    .origin = node.origin,
                });
                initialized[node.id] = true;
            },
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
            => {
                const runtime = runtime_lowering orelse return error.UnsupportedChunk;
                const first_input = try runtime.stageFrameInputs(
                    graph,
                    node,
                    .effect,
                    initialized,
                    allocator,
                    operations,
                );
                types[node.id] = .other;
                try operations.append(allocator, .{
                    .kind = .runtime_operation,
                    .destination = @intCast(node.id),
                    .block = block,
                    .lhs = first_input,
                    .immediate = node.origin,
                    .origin = node.origin,
                });
                initialized[node.id] = true;
            },
            .enum_result, .class_result, .iter_result => {
                const runtime = runtime_lowering orelse return error.UnsupportedChunk;
                if (node.immediate >= 4 or node.origin >= runtime.chunk.code.items.len)
                    return error.UnsupportedChunk;
                types[node.id] = switch (runtime.chunk.code.items[node.origin].op) {
                    .enum_keys => switch (node.immediate) {
                        0, 1 => .other,
                        2 => .number,
                        else => return error.UnsupportedChunk,
                    },
                    .enum_next => switch (node.immediate) {
                        0 => .number,
                        1 => .other,
                        2, 3 => .boolean,
                        else => return error.UnsupportedChunk,
                    },
                    .prepare_class_heritage => .other,
                    .iter_of_record => .other,
                    .iter_step => switch (node.immediate) {
                        0, 2 => .other,
                        1 => .boolean,
                        else => return error.UnsupportedChunk,
                    },
                    else => return error.UnsupportedChunk,
                };
                try operations.append(allocator, .{
                    .kind = .runtime_result,
                    .destination = @intCast(node.id),
                    .block = block,
                    .lhs = @intCast(node.immediate),
                    .immediate = node.origin,
                    .origin = node.origin,
                });
                initialized[node.id] = true;
            },
            else => return error.UnsupportedChunk,
        }
    }
}

fn appendEdgeDeopt(
    graph: *const optimizer.ValueGraph,
    initialized: []const bool,
    from: u32,
    to: u32,
    allocator: std.mem.Allocator,
    points: *std.ArrayListUnmanaged(jit.DeoptPoint),
    values: *std.ArrayListUnmanaged(jit.RecoveryValue),
) !u16 {
    var found: ?optimizer.EdgeState = null;
    for (graph.edge_states) |state| if (state.from == from and state.to == to) {
        if (found != null) return error.UnsupportedChunk;
        found = state;
    };
    const state = found orelse return error.UnsupportedChunk;
    const index = std.math.cast(u16, points.items.len) orelse return error.UnsupportedChunk;
    const first_value: u32 = @intCast(values.items.len);
    const first: usize = state.first_value;
    const count: usize = state.local_count + state.stack_count;
    if (first > graph.edge_arguments.len or count > graph.edge_arguments.len - first) return error.UnsupportedChunk;
    const first_handler: usize = state.first_handler;
    const handler_count: usize = state.handler_count;
    if (first_handler > graph.handler_states.len or handler_count > graph.handler_states.len - first_handler)
        return error.UnsupportedChunk;
    for (graph.edge_arguments[first .. first + count], 0..) |value, ordinal| {
        if (graph.canonical_locals and ordinal < state.local_count) {
            try values.append(allocator, .{ .source = .frame_slot, .index = @intCast(ordinal) });
            continue;
        }
        if (value >= initialized.len or !initialized[value]) return error.UnsupportedChunk;
        try values.append(allocator, .{ .source = .scratch_slot, .index = @intCast(value) });
    }
    try points.append(allocator, .{
        .kind = .edge,
        .exit_ip = state.origin,
        .first_value = first_value,
        .local_count = std.math.cast(u16, state.local_count) orelse return error.UnsupportedChunk,
        .preserve_locals = graph.canonical_locals,
        .stack_count = std.math.cast(u16, state.stack_count) orelse return error.UnsupportedChunk,
        .first_handler = state.first_handler,
        .handler_count = std.math.cast(u16, state.handler_count) orelse return error.UnsupportedChunk,
        .accumulator = .{ .source = .constant, .bits = Value.undef().rawBits() },
    });
    return index;
}

fn appendFrameStateDeopt(
    graph: *const optimizer.ValueGraph,
    initialized: []const bool,
    state: optimizer.FrameState,
    allocator: std.mem.Allocator,
    points: *std.ArrayListUnmanaged(jit.DeoptPoint),
    values: *std.ArrayListUnmanaged(jit.RecoveryValue),
) !u16 {
    const index = std.math.cast(u16, points.items.len) orelse return error.UnsupportedChunk;
    const first_value: u32 = @intCast(values.items.len);
    const first: usize = state.first_value;
    const count: usize = state.local_count + state.stack_count;
    if (first > graph.frame_state_values.len or count > graph.frame_state_values.len - first)
        return error.UnsupportedChunk;
    const first_handler: usize = state.first_handler;
    const handler_count: usize = state.handler_count;
    if (first_handler > graph.handler_states.len or handler_count > graph.handler_states.len - first_handler)
        return error.UnsupportedChunk;
    for (graph.frame_state_values[first .. first + count], 0..) |value, ordinal| {
        if (graph.canonical_locals and ordinal < state.local_count) {
            try values.append(allocator, .{ .source = .frame_slot, .index = @intCast(ordinal) });
            continue;
        }
        if (value >= initialized.len or !initialized[value]) return error.UnsupportedChunk;
        try values.append(allocator, .{ .source = .scratch_slot, .index = @intCast(value) });
    }
    try points.append(allocator, .{
        .kind = switch (state.kind) {
            .block_entry => .block_entry,
            .branch => .branch,
            .return_ => .return_,
            .throw_ => .throw_,
            .finally_dispatch => .finally_dispatch,
            .abrupt_return => .abrupt_return,
            .abrupt_jump => .abrupt_jump,
            .call => .call,
            .effect => .effect,
            .continuation => .continuation,
        },
        .exit_ip = state.origin,
        .first_value = first_value,
        .local_count = std.math.cast(u16, state.local_count) orelse return error.UnsupportedChunk,
        .preserve_locals = graph.canonical_locals,
        .stack_count = std.math.cast(u16, state.stack_count) orelse return error.UnsupportedChunk,
        .first_handler = state.first_handler,
        .handler_count = std.math.cast(u16, state.handler_count) orelse return error.UnsupportedChunk,
        .accumulator = .{ .source = .constant, .bits = Value.undef().rawBits() },
    });
    return index;
}

fn appendBlockEntryDeopt(
    graph: *const optimizer.ValueGraph,
    initialized: []const bool,
    block: u32,
    allocator: std.mem.Allocator,
    points: *std.ArrayListUnmanaged(jit.DeoptPoint),
    values: *std.ArrayListUnmanaged(jit.RecoveryValue),
) !u16 {
    const state = blockEntryState(graph.frame_states, block) orelse return error.UnsupportedChunk;
    const index = std.math.cast(u16, points.items.len) orelse return error.UnsupportedChunk;
    const first_value: u32 = @intCast(values.items.len);
    const first: usize = state.first_value;
    const count: usize = state.local_count + state.stack_count;
    if (first > graph.frame_state_values.len or count > graph.frame_state_values.len - first)
        return error.UnsupportedChunk;
    const first_handler: usize = state.first_handler;
    const handler_count: usize = state.handler_count;
    if (first_handler > graph.handler_states.len or handler_count > graph.handler_states.len - first_handler)
        return error.UnsupportedChunk;
    for (graph.frame_state_values[first .. first + count], 0..) |value, ordinal| {
        if (graph.canonical_locals and ordinal < state.local_count) {
            try values.append(allocator, .{ .source = .frame_slot, .index = @intCast(ordinal) });
            continue;
        }
        if (value >= initialized.len or !initialized[value]) return error.UnsupportedChunk;
        try values.append(allocator, .{ .source = .scratch_slot, .index = @intCast(value) });
    }
    try points.append(allocator, .{
        .kind = .block_entry,
        .exit_ip = state.origin,
        .first_value = first_value,
        .local_count = std.math.cast(u16, state.local_count) orelse return error.UnsupportedChunk,
        .preserve_locals = graph.canonical_locals,
        .stack_count = std.math.cast(u16, state.stack_count) orelse return error.UnsupportedChunk,
        .first_handler = state.first_handler,
        .handler_count = std.math.cast(u16, state.handler_count) orelse return error.UnsupportedChunk,
        .accumulator = .{ .source = .constant, .bits = Value.undef().rawBits() },
    });
    return index;
}

fn blockEntryStateIndex(states: []const optimizer.FrameState, block: u32) error{UnsupportedChunk}!u16 {
    for (states, 0..) |state, index| if (state.kind == .block_entry and state.block == block)
        return std.math.cast(u16, index) orelse error.UnsupportedChunk;
    return error.UnsupportedChunk;
}

fn blockEntryState(states: []const optimizer.FrameState, block: u32) ?optimizer.FrameState {
    for (states) |state| if (state.kind == .block_entry and state.block == block) return state;
    return null;
}

fn returnForBlock(returns: []const optimizer.ReturnValue, block: u32) ?optimizer.ReturnValue {
    var found: ?optimizer.ReturnValue = null;
    for (returns) |ret| if (ret.block == block) {
        if (found != null) return null;
        found = ret;
    };
    return found;
}

fn resolveAlias(initial: optimizer.ValueId, aliases: [jit.numeric_scratch_capacity]optimizer.ValueId) error{UnsupportedChunk}!optimizer.ValueId {
    var current = initial;
    for (0..jit.numeric_scratch_capacity) |_| {
        if (current >= aliases.len) return error.UnsupportedChunk;
        if (aliases[current] == optimizer.ValueNode.none) return current;
        current = aliases[current];
    }
    return error.UnsupportedChunk;
}

pub const VerifiedPassSummary = struct {
    representation_nodes: usize,
    escape_allocations: usize,
    scalar_replaced_allocations: usize,
    forwarded_loads: usize,
    eliminated_bounds_checks: usize,
    hoisted_invariants: usize,
    allocated_intervals: usize,
};

/// Execute and verify all staged optimizer analysis/transform passes
/// (`representation`, `escape_analysis`, `scalar_replacement`,
/// `load_store_forwarding`, `bounds_check`, `licm`, `regalloc`) over `plan`
/// as a differential verification gate before native lowering (#246).
pub fn runVerifiedOptimizationPipeline(
    chunk: *const bc.Chunk,
    plan: *const optimizer.Plan,
    allocator: std.mem.Allocator,
) !VerifiedPassSummary {
    var rep = try representation.analyze(plan, allocator);
    defer rep.deinit();
    try rep.verify(plan);

    var esc = try escape_analysis.analyze(plan, allocator);
    defer esc.deinit();
    try esc.verify(plan);

    var sra = try scalar_replacement.analyze(plan, &esc, chunk, allocator);
    defer sra.deinit();
    try sra.verify(plan, &esc, chunk);

    var lsf = try load_store_forwarding.analyze(plan, chunk, .conservative_shared, allocator);
    defer lsf.deinit();
    try lsf.verify(plan, chunk, allocator);

    var bce = try bounds_check.analyze(plan, chunk, allocator);
    defer bce.deinit();
    try bce.verify(plan, chunk);

    var licm_plan = try licm.analyze(plan, chunk, allocator);
    defer licm_plan.deinit();
    try licm_plan.verify(plan, chunk);

    const abi = backend_contract.TargetAbi.host() orelse .darwin_aarch64;
    var ra = try regalloc.allocate(plan, &rep, null, &sra, abi, allocator);
    defer ra.deinit();
    try ra.verify(plan, &rep, allocator);

    var scalar_replaced_count: usize = 0;
    for (sra.candidates) |cand| {
        if (cand.eligible) scalar_replaced_count += 1;
    }
    var eliminated_bce: usize = 0;
    for (bce.accesses) |acc| {
        if (acc.decision != .keep_in_loop) eliminated_bce += 1;
    }
    return .{
        .representation_nodes = rep.entries.len,
        .escape_allocations = esc.allocations.len,
        .scalar_replaced_allocations = scalar_replaced_count,
        .forwarded_loads = lsf.forwarded_loads.len,
        .eliminated_bounds_checks = eliminated_bce,
        .hoisted_invariants = licm_plan.hoisted.len,
        .allocated_intervals = ra.intervals.len,
    };
}

/// Compile `chunk` through the verified optimizer pass pipeline before lowering
/// and native code generation (#246).
pub fn compileVerifiedWithAllocator(
    chunk: *const bc.Chunk,
    native_observability: bool,
    scratch_allocator: std.mem.Allocator,
) !jit.CompiledCode {
    var plan = try optimizer.build(chunk, scratch_allocator);
    defer plan.deinit();
    _ = try runVerifiedOptimizationPipeline(chunk, &plan, scratch_allocator);
    return compileWithObservability(chunk, native_observability, scratch_allocator);
}

pub fn compile(chunk: *const bc.Chunk) !jit.CompiledCode {
    return compileWithAllocator(chunk, std.heap.c_allocator);
}

pub fn compileObserved(chunk: *const bc.Chunk) !jit.CompiledCode {
    return compileObservedWithAllocator(chunk, std.heap.c_allocator);
}

pub fn compileWithAllocator(chunk: *const bc.Chunk, scratch_allocator: std.mem.Allocator) !jit.CompiledCode {
    return compileWithObservability(chunk, false, scratch_allocator);
}

pub fn compileObservedWithAllocator(chunk: *const bc.Chunk, scratch_allocator: std.mem.Allocator) !jit.CompiledCode {
    return compileWithObservability(chunk, true, scratch_allocator);
}

fn lowerCompactedLoop(
    chunk: *const bc.Chunk,
    plan: *const optimizer.Plan,
    allocator: std.mem.Allocator,
) !Program {
    var outer = compactSelectedLoopPlan(plan, allocator, true) catch |err| switch (err) {
        error.UnsupportedChunk => null,
        else => return err,
    };
    if (outer) |*compact| {
        defer compact.deinit();
        if (lowerFusedLoopOsr(chunk, compact, allocator)) |program| return program else |err| switch (err) {
            error.UnsupportedChunk => {},
            else => return err,
        }
    }

    var inner = try compactSelectedLoopPlan(plan, allocator, false);
    defer inner.deinit();
    return lowerLoopOsr(chunk, &inner, allocator) catch |err| switch (err) {
        error.UnsupportedChunk => try lowerGeneralLoopOsr(chunk, &inner, allocator),
        else => return err,
    };
}

fn compileWithObservability(
    chunk: *const bc.Chunk,
    native_observability: bool,
    scratch_allocator: std.mem.Allocator,
) !jit.CompiledCode {
    var plan = try optimizer.build(chunk, scratch_allocator);
    defer plan.deinit();
    var program = lower(chunk, &plan, scratch_allocator) catch |err| switch (err) {
        error.UnsupportedChunk => lowerFusedLoopOsr(chunk, &plan, scratch_allocator) catch |fused_err| switch (fused_err) {
            error.UnsupportedChunk => lowerLoopOsr(chunk, &plan, scratch_allocator) catch |loop_err| switch (loop_err) {
                error.UnsupportedChunk => lowerGeneralLoopOsr(chunk, &plan, scratch_allocator) catch |general_err| switch (general_err) {
                    error.UnsupportedChunk => lowerCompactedLoop(chunk, &plan, scratch_allocator) catch |compact_err| switch (compact_err) {
                        error.UnsupportedChunk => entry: {
                            var entry_plan = try optimizer.buildEntryRegion(chunk, scratch_allocator);
                            defer entry_plan.deinit();
                            var region = try lower(chunk, &entry_plan, scratch_allocator);
                            // A dispatch-only numeric prefix adds an entry/exit
                            // without covering a runtime effect. Keep the full
                            // numeric-region admission policy in that case.
                            if (region.native_operations.len == 0) {
                                region.deinit();
                                return error.UnsupportedChunk;
                            }
                            break :entry region;
                        },
                        else => return compact_err,
                    },
                    else => return general_err,
                },
                else => return loop_err,
            },
            else => return fused_err,
        },
        else => return err,
    };
    defer program.deinit();
    program.global_binding_layout = .{
        .interpreter_env_offset = @intCast(@offsetOf(Interpreter, "env")),
        .interpreter_global_object_offset = @intCast(@offsetOf(Interpreter, "global_object")),
        .environment_realm_global_offset = @intCast(@offsetOf(Environment, "realm_global")),
    };
    var code = if (builtin.cpu.arch == .x86_64)
        try optimizer_x86_64.compileWithAllocator(&program, native_observability, scratch_allocator)
    else
        try compileAarch64WithAllocator(&program, native_observability, scratch_allocator);
    if (program.canonical_locals) code.canonical_chunk = chunk;
    return code;
}

const LoopRegionPatch = struct {
    at: usize,
    target_block: u32,
};

fn emitLoopRegionTarget(
    assembler: *aarch64.Assembler,
    returns: *aarch64.ReturnBranches,
    program: *const Program,
    target: LoopRegionTarget,
    loop_top: usize,
    entry_deopt_index: u16,
    patches: *std.ArrayListUnmanaged(LoopRegionPatch),
    pc_map: *jit.NativePcMapBuilder,
    unlowered_runtime_ops: *u32,
    scratch_allocator: std.mem.Allocator,
) !void {
    switch (target.kind) {
        .block => {
            try emitBlockOperations(assembler, returns, program, target.operations_block, pc_map, unlowered_runtime_ops);
            if (target.moving_safepoint) {
                try pc_map.mark(assembler.position(), program.deopt_points[target.safepoint_deopt_index].exit_ip);
                try emitMovingSafepointPoll(
                    assembler,
                    target.safepoint_deopt_index,
                    program.deopt_points[target.safepoint_deopt_index].exit_ip,
                );
                if (program.observe_loop_backedges) try emitBackedgeObserver(assembler);
            }
            try patches.append(scratch_allocator, .{
                .at = try assembler.branchPlaceholder(),
                .target_block = target.block,
            });
        },
        .header => {
            try emitBlockOperations(assembler, returns, program, target.operations_block, pc_map, unlowered_runtime_ops);
            try pc_map.mark(assembler.position(), program.deopt_points[entry_deopt_index].exit_ip);
            try emitMovingSafepointPoll(
                assembler,
                entry_deopt_index,
                program.deopt_points[entry_deopt_index].exit_ip,
            );
            if (program.observe_loop_backedges) try emitBackedgeObserver(assembler);
            const backedge = try assembler.branchPlaceholder();
            try assembler.patchBranch(backedge, loop_top);
        },
        .exit => {
            try pc_map.mark(assembler.position(), program.deopt_points[target.deopt_index].exit_ip);
            try emitSideExit(
                assembler,
                returns,
                target.deopt_index,
                program.deopt_points[target.deopt_index].exit_ip,
            );
        },
    }
}

fn compileAarch64(program: *const Program, native_observability: bool) !jit.CompiledCode {
    return compileAarch64WithAllocator(program, native_observability, std.heap.c_allocator);
}

fn compileAarch64WithAllocator(
    program: *const Program,
    native_observability: bool,
    scratch_allocator: std.mem.Allocator,
) !jit.CompiledCode {
    if (builtin.is_test) program.verifyForTesting();
    if (!jit.optimizer_supported) return error.UnsupportedTarget;
    var assembler = try aarch64.Assembler.initDynamic(
        scratch_allocator,
        @as(usize, program.operations.len) * 192 + @as(usize, program.loop_region_blocks.len) * 256 + 2048,
    );
    defer assembler.deinit();
    var returns = aarch64.ReturnBranches.init(scratch_allocator);
    defer returns.deinit();
    var pc_map = jit.NativePcMapBuilder.init(scratch_allocator, native_observability);
    defer pc_map.deinit();
    var unlowered_runtime_ops: u32 = 0;
    try pc_map.mark(0, null);
    try assembler.pushPair(29, 30);
    try assembler.establishFramePointer();
    try assembler.pushPair(19, 20);
    try assembler.pushPair(21, 22);
    try assembler.pushPair(23, 24);
    try assembler.moveRegister64(19, 0); // stable NativeFrame
    try assembler.load64(20, 19, frameOffset("slots"));
    try assembler.load64(21, 19, frameOffset("scratch"));
    try emitInvalidationPoll(&assembler, &returns);

    for (program.operations) |operation| if (operation.block == optimizer.Block.none)
        try emitMappedOperation(&assembler, &returns, program, operation, &pc_map, &unlowered_runtime_ops);
    if (program.side_exit) |side_exit| {
        for (program.operations) |operation| if ((program.deterministic_path and operation.block != optimizer.Block.none) or
            (!program.deterministic_path and operation.block == program.execution_block))
            try emitMappedOperation(&assembler, &returns, program, operation, &pc_map, &unlowered_runtime_ops);
        const runtime_steps = try runtimeOperationSteps(program);
        if (runtime_steps > side_exit.steps) return error.UnsupportedChunk;
        const remaining_steps: u12 = @intCast(side_exit.steps - runtime_steps);
        if (remaining_steps != 0) try emitStepIncrement(&assembler, remaining_steps);
        try pc_map.mark(assembler.position(), program.deopt_points[side_exit.deopt_index].exit_ip);
        try emitSideExit(&assembler, &returns, side_exit.deopt_index, program.deopt_points[side_exit.deopt_index].exit_ip);
    } else if (program.finally_dispatch) |dispatch| {
        for (program.operations) |operation| if ((program.deterministic_path and operation.block != optimizer.Block.none) or
            (!program.deterministic_path and operation.block == program.execution_block))
            try emitMappedOperation(&assembler, &returns, program, operation, &pc_map, &unlowered_runtime_ops);
        const runtime_steps = try runtimeOperationSteps(program);
        if (runtime_steps > dispatch.steps) return error.UnsupportedChunk;
        const remaining_steps: u12 = @intCast(dispatch.steps - runtime_steps);
        if (remaining_steps != 0) try emitStepIncrement(&assembler, remaining_steps);
        try pc_map.mark(assembler.position(), program.deopt_points[dispatch.deopt_index].exit_ip);
        try emitFinallyDispatch(&assembler, &returns, program, dispatch);
    } else if (program.side_exit_branch) |branch| if (branch.entry_deopt_index) |entry_deopt_index| {
        try assembler.load64(22, 19, frameOffset("steps_until_checkpoint"));
        try assembler.load64(23, 19, frameOffset("steps_until_budget"));
        try assembler.movImmediate32(24, moving_safepoint_backedge_interval);
        const loop_top = assembler.position();
        try pc_map.mark(loop_top, program.deopt_points[entry_deopt_index].exit_ip);
        const invalidated = try emitInvalidationSideExitPoll(&assembler);
        try assembler.compareImmediate64(22, branch.true_steps);
        const checkpoint_exit = try emitFarConditionBranchPlaceholder(&assembler, .ls);
        try assembler.compareImmediate64(23, branch.true_steps);
        const budget_exit = try emitFarConditionBranchPlaceholder(&assembler, .lo);
        for (program.operations) |operation| if (operation.block == program.execution_block)
            try emitMappedOperation(&assembler, &returns, program, operation, &pc_map, &unlowered_runtime_ops);
        if (program.loop_region_blocks.len != 0) {
            if (program.loop_region_header_runtime_steps > program.loop_region_header_steps) return error.UnsupportedChunk;
            const header_remaining = program.loop_region_header_steps - program.loop_region_header_runtime_steps;
            if (header_remaining != 0) try emitStepIncrement(&assembler, header_remaining);
            try assembler.subtractImmediate64(22, 22, program.loop_region_header_steps);
            try assembler.subtractImmediate64(23, 23, program.loop_region_header_steps);
        }
        try pc_map.mark(assembler.position(), branch.origin);
        try assembler.load64(9, 21, try slotOffset(branch.condition));
        try assembler.movImmediate64(10, Value.boolVal(false).rawBits());
        try assembler.compareRegister64(9, 10);
        const false_jump = try emitFarConditionBranchPlaceholder(&assembler, .eq);
        if (program.loop_region_blocks.len != 0) {
            var patches: std.ArrayListUnmanaged(LoopRegionPatch) = .empty;
            defer patches.deinit(scratch_allocator);
            const block_positions = try scratch_allocator.alloc(usize, program.loop_region_blocks.len);
            defer scratch_allocator.free(block_positions);

            try emitBlockOperations(&assembler, &returns, program, program.loop_region_entry_operations_block, &pc_map, &unlowered_runtime_ops);
            for (program.loop_region_blocks, 0..) |region, region_index| {
                block_positions[region_index] = assembler.position();
                try pc_map.mark(block_positions[region_index], program.deopt_points[region.entry_deopt_index].exit_ip);
                var region_invalidated: ?usize = null;
                var region_checkpoint: ?usize = null;
                var region_budget: ?usize = null;
                if (program.loop_region_dynamic_checks) {
                    region_invalidated = try emitInvalidationSideExitPoll(&assembler);
                    try assembler.compareImmediate64(22, region.steps);
                    region_checkpoint = try emitFarConditionBranchPlaceholder(&assembler, .ls);
                    try assembler.compareImmediate64(23, region.steps);
                    region_budget = try emitFarConditionBranchPlaceholder(&assembler, .lo);
                }
                try emitBlockOperations(&assembler, &returns, program, region.block, &pc_map, &unlowered_runtime_ops);
                if (region.runtime_steps > region.steps) return error.UnsupportedChunk;
                const remaining_steps = region.steps - region.runtime_steps;
                if (remaining_steps != 0) {
                    try emitStepIncrement(&assembler, remaining_steps);
                }
                if (region.steps != 0) {
                    try assembler.subtractImmediate64(22, 22, region.steps);
                    try assembler.subtractImmediate64(23, 23, region.steps);
                }
                if (region.successor_count == 1) {
                    try emitLoopRegionTarget(
                        &assembler,
                        &returns,
                        program,
                        region.successors[0],
                        loop_top,
                        entry_deopt_index,
                        &patches,
                        &pc_map,
                        &unlowered_runtime_ops,
                        scratch_allocator,
                    );
                } else {
                    try pc_map.mark(
                        assembler.position(),
                        if (region.condition_origin) |origin| @as(usize, origin) else null,
                    );
                    try assembler.load64(9, 21, try slotOffset(region.condition));
                    try assembler.movImmediate64(10, Value.boolVal(false).rawBits());
                    try assembler.compareRegister64(9, 10);
                    const false_edge = try emitFarConditionBranchPlaceholder(&assembler, .eq);
                    try emitLoopRegionTarget(
                        &assembler,
                        &returns,
                        program,
                        region.successors[1],
                        loop_top,
                        entry_deopt_index,
                        &patches,
                        &pc_map,
                        &unlowered_runtime_ops,
                        scratch_allocator,
                    );
                    try assembler.patchBranch(false_edge, assembler.position());
                    try emitLoopRegionTarget(
                        &assembler,
                        &returns,
                        program,
                        region.successors[0],
                        loop_top,
                        entry_deopt_index,
                        &patches,
                        &pc_map,
                        &unlowered_runtime_ops,
                        scratch_allocator,
                    );
                }
                if (program.loop_region_dynamic_checks) {
                    const region_poll_exit = assembler.position();
                    try assembler.patchBranch(region_invalidated.?, region_poll_exit);
                    try assembler.patchBranch(region_checkpoint.?, region_poll_exit);
                    try assembler.patchBranch(region_budget.?, region_poll_exit);
                    try pc_map.mark(region_poll_exit, program.deopt_points[region.entry_deopt_index].exit_ip);
                    try emitSideExit(
                        &assembler,
                        &returns,
                        region.entry_deopt_index,
                        program.deopt_points[region.entry_deopt_index].exit_ip,
                    );
                }
            }
            for (patches.items) |patch| {
                var target_position: ?usize = null;
                for (program.loop_region_blocks, block_positions) |region, position| {
                    if (region.block != patch.target_block) continue;
                    if (target_position != null) return error.UnsupportedChunk;
                    target_position = position;
                }
                try assembler.patchBranch(patch.at, target_position orelse return error.UnsupportedChunk);
            }
        } else {
            for (program.loop_exit_guards) |guard| {
                try emitBlockOperations(&assembler, &returns, program, guard.entry_block, &pc_map, &unlowered_runtime_ops);
                try pc_map.mark(assembler.position(), guard.origin);
                try assembler.load64(9, 21, try slotOffset(guard.condition));
                try assembler.movImmediate64(10, Value.boolVal(false).rawBits());
                try assembler.compareRegister64(9, 10);
                const continue_jump = try emitFarConditionBranchPlaceholder(
                    &assembler,
                    if (guard.exit_on_true) .eq else .ne,
                );
                if (guard.exit_from != guard.entry_block)
                    try emitBlockOperations(&assembler, &returns, program, guard.exit_block, &pc_map, &unlowered_runtime_ops);
                try emitStepIncrement(&assembler, guard.exit_steps);
                try pc_map.mark(assembler.position(), program.deopt_points[guard.exit_deopt_index].exit_ip);
                try emitSideExit(
                    &assembler,
                    &returns,
                    guard.exit_deopt_index,
                    program.deopt_points[guard.exit_deopt_index].exit_ip,
                );
                const continue_target = assembler.position();
                try assembler.patchBranch(continue_jump, continue_target);
                try pc_map.mark(continue_target, null);
            }
            for (program.loop_latch_guards) |guard| {
                try emitBlockOperations(&assembler, &returns, program, guard.entry_block, &pc_map, &unlowered_runtime_ops);
                try pc_map.mark(assembler.position(), guard.origin);
                try assembler.load64(9, 21, try slotOffset(guard.condition));
                try assembler.movImmediate64(10, Value.boolVal(false).rawBits());
                try assembler.compareRegister64(9, 10);
                const continue_jump = try emitFarConditionBranchPlaceholder(
                    &assembler,
                    if (guard.backedge_on_true) .eq else .ne,
                );
                try emitBlockOperations(&assembler, &returns, program, guard.operations_block, &pc_map, &unlowered_runtime_ops);
                try emitStepIncrement(&assembler, guard.backedge_steps);
                try assembler.subtractImmediate64(22, 22, guard.backedge_steps);
                try assembler.subtractImmediate64(23, 23, guard.backedge_steps);
                try pc_map.mark(assembler.position(), program.deopt_points[entry_deopt_index].exit_ip);
                try emitMovingSafepointPoll(&assembler, entry_deopt_index, program.deopt_points[entry_deopt_index].exit_ip);
                if (program.observe_loop_backedges) try emitBackedgeObserver(&assembler);
                const guarded_backedge = try assembler.branchPlaceholder();
                try assembler.patchBranch(guarded_backedge, loop_top);
                const continue_target = assembler.position();
                try assembler.patchBranch(continue_jump, continue_target);
                try pc_map.mark(continue_target, null);
            }
            if (program.loop_branches.len != 0) {
                try emitStepIncrement(&assembler, branch.loop_prefix_steps);
                try assembler.subtractImmediate64(22, 22, branch.loop_prefix_steps);
                try assembler.subtractImmediate64(23, 23, branch.loop_prefix_steps);
                for (program.loop_branches) |segment| {
                    try emitBlockOperations(&assembler, &returns, program, segment.entry_block, &pc_map, &unlowered_runtime_ops);
                    try pc_map.mark(assembler.position(), segment.origin);
                    try assembler.load64(9, 21, try slotOffset(segment.condition));
                    try assembler.movImmediate64(10, Value.boolVal(false).rawBits());
                    try assembler.compareRegister64(9, 10);
                    const segment_false_jump = try emitFarConditionBranchPlaceholder(&assembler, .eq);

                    try emitBlockOperations(&assembler, &returns, program, segment.true_block, &pc_map, &unlowered_runtime_ops);
                    if (segment.emit_merge) if (segment.merge_block) |merge_block|
                        try emitBlockOperations(&assembler, &returns, program, merge_block, &pc_map, &unlowered_runtime_ops);
                    try emitStepIncrement(&assembler, segment.true_steps);
                    try assembler.subtractImmediate64(22, 22, segment.true_steps);
                    try assembler.subtractImmediate64(23, 23, segment.true_steps);
                    const true_join = try assembler.branchPlaceholder();

                    const false_target = assembler.position();
                    try assembler.patchBranch(segment_false_jump, false_target);
                    try pc_map.mark(false_target, null);
                    try emitBlockOperations(&assembler, &returns, program, segment.false_block, &pc_map, &unlowered_runtime_ops);
                    if (segment.emit_merge) if (segment.merge_block) |merge_block|
                        try emitBlockOperations(&assembler, &returns, program, merge_block, &pc_map, &unlowered_runtime_ops);
                    try emitStepIncrement(&assembler, segment.false_steps);
                    try assembler.subtractImmediate64(22, 22, segment.false_steps);
                    try assembler.subtractImmediate64(23, 23, segment.false_steps);
                    const join = assembler.position();
                    try assembler.patchBranch(true_join, join);
                    try pc_map.mark(join, null);
                }
                try pc_map.mark(assembler.position(), program.deopt_points[entry_deopt_index].exit_ip);
                try emitMovingSafepointPoll(&assembler, entry_deopt_index, program.deopt_points[entry_deopt_index].exit_ip);
                if (program.observe_loop_backedges) try emitBackedgeObserver(&assembler);
                const backedge = try assembler.branchPlaceholder();
                try assembler.patchBranch(backedge, loop_top);
            } else {
                try emitBlockOperations(&assembler, &returns, program, branch.true_block.?, &pc_map, &unlowered_runtime_ops);
                try emitStepIncrement(&assembler, branch.backedge_steps);
                try assembler.subtractImmediate64(22, 22, branch.backedge_steps);
                try assembler.subtractImmediate64(23, 23, branch.backedge_steps);
                try pc_map.mark(assembler.position(), program.deopt_points[entry_deopt_index].exit_ip);
                try emitMovingSafepointPoll(&assembler, entry_deopt_index, program.deopt_points[entry_deopt_index].exit_ip);
                if (program.observe_loop_backedges) try emitBackedgeObserver(&assembler);
                const backedge = try assembler.branchPlaceholder();
                try assembler.patchBranch(backedge, loop_top);
            }
        }

        const false_target = assembler.position();
        try assembler.patchBranch(false_jump, false_target);
        try pc_map.mark(false_target, program.deopt_points[branch.false_deopt_index].exit_ip);
        if (program.loop_region_blocks.len == 0) try emitStepIncrement(&assembler, branch.false_steps);
        try emitSideExit(&assembler, &returns, branch.false_deopt_index, program.deopt_points[branch.false_deopt_index].exit_ip);

        const poll_exit = assembler.position();
        try assembler.patchBranch(invalidated, poll_exit);
        try assembler.patchBranch(checkpoint_exit, poll_exit);
        try assembler.patchBranch(budget_exit, poll_exit);
        try pc_map.mark(poll_exit, program.deopt_points[entry_deopt_index].exit_ip);
        try emitSideExit(&assembler, &returns, entry_deopt_index, program.deopt_points[entry_deopt_index].exit_ip);
    } else {
        for (program.operations) |operation| if (operation.block == program.execution_block)
            try emitMappedOperation(&assembler, &returns, program, operation, &pc_map, &unlowered_runtime_ops);
        try pc_map.mark(assembler.position(), branch.origin);
        try assembler.load64(9, 21, try slotOffset(branch.condition));
        try assembler.movImmediate64(10, Value.boolVal(false).rawBits());
        try assembler.compareRegister64(9, 10);
        const false_jump = try assembler.branchConditionPlaceholder(.eq);
        if (branch.true_block) |block| for (program.operations) |operation|
            if (operation.block == block) try emitMappedOperation(&assembler, &returns, program, operation, &pc_map, &unlowered_runtime_ops);
        try pc_map.mark(assembler.position(), program.deopt_points[branch.true_deopt_index].exit_ip);
        try emitStepIncrement(&assembler, branch.true_steps);
        try emitSideExit(&assembler, &returns, branch.true_deopt_index, program.deopt_points[branch.true_deopt_index].exit_ip);
        const false_target = assembler.position();
        try assembler.patchConditionBranch(false_jump, false_target);
        try pc_map.mark(false_target, program.deopt_points[branch.false_deopt_index].exit_ip);
        try emitStepIncrement(&assembler, branch.false_steps);
        try emitSideExit(&assembler, &returns, branch.false_deopt_index, program.deopt_points[branch.false_deopt_index].exit_ip);
    } else if (program.branch) |branch| {
        comptime {
            std.debug.assert((Value.boolVal(false).rawBits() & 1) == 0);
            std.debug.assert((Value.boolVal(true).rawBits() & 1) == 1);
        }
        const tracks_arm_steps = branch.merge_block != null or branch.per_arm_steps;
        for (program.operations) |operation| if (operation.block == program.execution_block)
            try emitMappedOperation(&assembler, &returns, program, operation, &pc_map, &unlowered_runtime_ops);
        if (tracks_arm_steps) try emitBlockStepSuffix(&assembler, program, program.execution_block, branch.entry_steps);
        try pc_map.mark(assembler.position(), branch.origin);
        try assembler.load64(9, 21, try slotOffset(branch.condition));
        // Inverted TBNZ +8 over 26-bit B avoids TBZ's ±32 KiB displacement limit (#176).
        const skip_false = try assembler.testBitNotZeroPlaceholder(9, 0);
        const false_jump = try assembler.branchPlaceholder();
        try assembler.patchTestBranch(skip_false, assembler.position());
        try emitBlockOperations(&assembler, &returns, program, branch.true_block, &pc_map, &unlowered_runtime_ops);
        if (tracks_arm_steps) try emitBlockStepSuffix(&assembler, program, branch.true_block, branch.true_steps);
        try pc_map.mark(assembler.position(), branch.true_return_origin);
        if (branch.merge_block == null) try assembler.load64(9, 21, try slotOffset(branch.true_result));
        const done = try assembler.branchPlaceholder();
        try assembler.patchBranch(false_jump, assembler.position());
        try emitBlockOperations(&assembler, &returns, program, branch.false_block, &pc_map, &unlowered_runtime_ops);
        if (tracks_arm_steps) try emitBlockStepSuffix(&assembler, program, branch.false_block, branch.false_steps);
        try pc_map.mark(assembler.position(), branch.false_return_origin);
        if (branch.merge_block == null) try assembler.load64(9, 21, try slotOffset(branch.false_result));
        try assembler.patchBranch(done, assembler.position());
        try pc_map.mark(assembler.position(), null);
        if (branch.merge_block) |merge| {
            try emitBlockOperations(&assembler, &returns, program, merge, &pc_map, &unlowered_runtime_ops);
            try emitBlockStepSuffix(&assembler, program, merge, branch.merge_steps);
            try pc_map.mark(assembler.position(), branch.true_return_origin);
            try assembler.load64(9, 21, try slotOffset(program.result));
        }
    } else {
        for (program.operations) |operation| if ((program.deterministic_path and operation.block != optimizer.Block.none) or
            (!program.deterministic_path and operation.block == program.execution_block))
            try emitMappedOperation(&assembler, &returns, program, operation, &pc_map, &unlowered_runtime_ops);
        try pc_map.mark(assembler.position(), if (program.completion_origin) |origin| @as(usize, origin) else null);
        try assembler.load64(9, 21, try slotOffset(program.result));
    }
    if (program.side_exit == null and program.side_exit_branch == null and program.finally_dispatch == null) {
        try assembler.store64(9, 19, frameOffset("result_bits"));
        const runtime_steps = if (program.branch != null and (program.branch.?.merge_block != null or program.branch.?.per_arm_steps))
            program.bytecode_steps
        else
            try runtimeOperationSteps(program);
        if (runtime_steps > program.bytecode_steps) return error.UnsupportedChunk;
        const suffix_steps = std.math.cast(u12, program.bytecode_steps - runtime_steps) orelse
            return error.UnsupportedChunk;
        if (program.native_operations.len != 0 and suffix_steps != 0)
            try emitStepIncrement(&assembler, suffix_steps);
        try assembler.movImmediate32(0, @backingInt(jit.ExitStatus.complete));
        try emitReturn(&assembler, &returns);
    }
    const return_target = assembler.position();
    try pc_map.mark(return_target, null);
    try returns.patchAll(&assembler, return_target);
    try assembler.popPair(23, 24);
    try assembler.popPair(21, 22);
    try assembler.popPair(19, 20);
    const epilogue_offset = assembler.position();
    try assembler.popPair(29, 30);
    try assembler.ret();
    var memory = try jit.CodeMemory.initFromBytes(assembler.bytes());
    errdefer memory.deinit();
    const metadata_alloc = std.heap.smp_allocator;
    const native_pc_map = try pc_map.finishWithAllocator(metadata_alloc);
    errdefer if (native_pc_map) |metadata| metadata.destroy();
    const deopt = try jit.DeoptMetadata.create(
        metadata_alloc,
        program.deopt_points,
        program.deopt_values,
        program.deopt_handlers,
    );
    errdefer deopt.destroy();
    const stack_maps = try jit.StackMapMetadata.create(metadata_alloc, program.stack_maps);
    errdefer stack_maps.destroy();
    const native_operations = if (program.native_operations.len != 0) blk: {
        var needs_global_binding_caches = false;
        var needs_call_links = false;
        for (program.native_operations) |descriptor| {
            const op: bc.Op = @enumFromInt(descriptor.bytecode_op);
            switch (op) {
                .load_var, .load_var_or_undef, .store_var => needs_global_binding_caches = true,
                .call, .call_with_this, .call_method, .tail_call, .tail_call_method, .tail_call_with_this, .new_call => needs_call_links = true,
                else => {},
            }
        }
        break :blk try jit.NativeOperationMetadata.createWithSelectiveSideTables(
            metadata_alloc,
            program.native_operations,
            program.native_exceptional_targets,
            program.native_operation_names,
            program.native_property_caches,
            program.native_call_sites,
            program.native_evaluation_sites,
            needs_global_binding_caches,
            needs_call_links,
        );
    } else null;
    errdefer if (native_operations) |metadata| metadata.destroy();
    const osr = if (program.osr) |metadata|
        try jit.OsrMetadata.create(metadata_alloc, metadata.entries, metadata.imports)
    else
        null;
    errdefer if (osr) |metadata| metadata.destroy();

    var requires_activation_context = false;
    var requires_frame_context = false;
    var requires_execution_context = false;
    for (program.native_operations) |descriptor| {
        const op: bc.Op = @fromBackingInt(@intCast(descriptor.bytecode_op));
        if (op == .load_const or op == .load_var_or_undef or op == .store_var or op == .def_var or op == .def_lex or op == .init_declarations or op == .copy_annex_b or op == .resolve_binding_ref or op == .load_binding_ref or op == .clear_binding_ref or op == .store_binding_ref) {
            requires_execution_context = true;
            requires_activation_context = true;
        }
        if (op == .load_upval or op == .load_upval_mapped or op == .load_upval_lexical or
            op == .store_upval or op == .store_upval_mapped or op == .store_upval_lexical)
        {
            requires_frame_context = true;
            requires_activation_context = true;
        }
        if (descriptor.bytecode_op == @backingInt(bc.Op.load_this) or
            descriptor.bytecode_op == @backingInt(bc.Op.load_new_target))
        {
            requires_activation_context = true;
        }
    }
    if (program.canonical_locals) {
        requires_activation_context = true;
        requires_frame_context = program.frame_slots != 0;
        requires_execution_context = true;
    }
    var has_continuation_exits = false;
    for (program.native_operations) |descriptor| if (descriptor.continuation_deopt_index != jit.NativeOperationDescriptor.none and
        descriptor.flags & jit.NativeOperationDescriptor.numeric_result == 0)
    {
        has_continuation_exits = true;
    };
    return .{
        .memory = memory,
        .entry = @ptrCast(@alignCast(memory.executableBytes().ptr)),
        .kind = .optimizer,
        .requires_activation_context = requires_activation_context,
        .requires_frame_context = requires_frame_context,
        .requires_execution_context = requires_execution_context,
        .canonical_locals = program.canonical_locals,
        .bytecode_steps = program.bytecode_steps,
        .enum_cleanup_steps = program.enum_cleanup_steps,
        .frame_slots = program.frame_slots,
        .required_numeric_slots = program.required_numeric_slots,
        .max_stack_depth = program.scratch_slots,
        .native_pc_map = native_pc_map,
        .deopt = deopt,
        .unlowered_runtime_operations = unlowered_runtime_ops,
        .stack_maps = stack_maps,
        .native_operations = native_operations,
        .osr = osr,
        .entry_enabled = program.entry_enabled,
        .manages_steps = program.side_exit != null or program.side_exit_branch != null or
            program.finally_dispatch != null or program.native_operations.len != 0 or
            (program.branch != null and (program.branch.?.merge_block != null or program.branch.?.per_arm_steps)),
        .has_side_exits = program.side_exit != null or program.side_exit_branch != null or
            program.finally_dispatch != null or programHasExceptionalOperations(program) or has_continuation_exits,
        .has_continuation_exits = has_continuation_exits,
        .continuation_only_exits = has_continuation_exits and program.entry_enabled and program.osr == null and
            program.side_exit == null and program.side_exit_branch == null and program.finally_dispatch == null and
            !programHasExceptionalOperations(program),
        .unwind = .{ .aarch64_frame_pointer = .{
            .epilogue_offset = std.math.cast(u32, epilogue_offset) orelse return error.UnsupportedChunk,
            .saved_gpr_count = 6,
        } },
    };
}

fn emitReturn(assembler: *aarch64.Assembler, returns: *aarch64.ReturnBranches) !void {
    try returns.emit(assembler);
}

fn programHasExceptionalOperations(program: *const Program) bool {
    for (program.native_operations) |descriptor|
        if (descriptor.exceptional_target != jit.NativeOperationDescriptor.none) return true;
    return false;
}

fn runtimeOperationSteps(program: *const Program) !u32 {
    var steps: u32 = 0;
    for (program.operations) |operation| if (operation.kind == .runtime_operation) {
        if (operation.immediate >= program.native_operations.len) return error.UnsupportedChunk;
        steps = std.math.add(
            u32,
            steps,
            program.native_operations[operation.immediate].step_delta,
        ) catch return error.UnsupportedChunk;
    };
    return steps;
}

fn emitBlockStepSuffix(assembler: *aarch64.Assembler, program: *const Program, block: u32, steps: u12) !void {
    var runtime_steps: u32 = 0;
    for (program.operations) |operation| if (operation.block == block and operation.kind == .runtime_operation) {
        if (operation.immediate >= program.native_operations.len) return error.UnsupportedChunk;
        runtime_steps += program.native_operations[operation.immediate].step_delta;
    };
    if (runtime_steps > steps) return error.UnsupportedChunk;
    if (runtime_steps != steps) try emitStepIncrement(assembler, @intCast(steps - runtime_steps));
}

fn emitBlockOperations(
    assembler: *aarch64.Assembler,
    returns: *aarch64.ReturnBranches,
    program: *const Program,
    block: u32,
    pc_map: *jit.NativePcMapBuilder,
    unlowered_runtime_ops: *u32,
) !void {
    for (program.operations) |operation| if (operation.block == block)
        try emitMappedOperation(assembler, returns, program, operation, pc_map, unlowered_runtime_ops);
}

fn emitMappedOperation(
    assembler: *aarch64.Assembler,
    returns: *aarch64.ReturnBranches,
    program: *const Program,
    operation: Operation,
    pc_map: *jit.NativePcMapBuilder,
    unlowered_runtime_ops: *u32,
) !void {
    try pc_map.mark(assembler.position(), if (operation.origin) |origin| @as(usize, origin) else null);
    try emitOperation(assembler, returns, program, operation, unlowered_runtime_ops);
    var producer: ?Operation = null;
    if (operation.kind == .runtime_operation) {
        // Non-numeric scalar runtime_operations emit their continuation
        // checkpoint strictly on the callback path inside emitRuntimeOperation,
        // so direct inline fast paths pay zero checkpoint overhead.
    } else if (operation.kind == .runtime_result) {
        if (operation.immediate >= program.native_operations.len) return error.UnsupportedChunk;
        const descriptor = program.native_operations[operation.immediate];
        // Recovery describes the entire enumeration tuple. Publish every
        // projection into traced scratch before a callback can exit or move it.
        if (operation.lhs + 1 == descriptor.result_count) {
            for (program.operations) |candidate| {
                if (candidate.kind != .runtime_operation or candidate.immediate != operation.immediate or candidate.origin != operation.origin) continue;
                if (producer != null) return error.UnsupportedChunk;
                producer = candidate;
            }
            if (producer == null) return error.UnsupportedChunk;
            // Scratch now owns every live result; transport must not retain
            // dead targets or snapshots across a later operation/checkpoint.
            try assembler.movImmediate64(9, Value.undef().rawBits());
            for (0..descriptor.result_count) |ordinal|
                try assembler.store64(9, 19, std.math.cast(u15, @offsetOf(jit.NativeFrame, "operation_result_bits") + ordinal * @sizeOf(u64)) orelse return error.UnsupportedChunk);
        }
    } else if (operation.kind == .runtime_base) {
        for (program.operations) |candidate| {
            if (candidate.kind != .runtime_operation or candidate.destination != operation.lhs or candidate.origin != operation.origin) continue;
            if (producer != null) return error.UnsupportedChunk;
            producer = candidate;
        }
        if (producer == null) return error.UnsupportedChunk;
    }
    if (producer) |completed| {
        const descriptor = program.native_operations[completed.immediate];
        // Number-only helpers cannot consume child dispatch. A retained call
        // receiver must be in scratch before a generic post-effect exit.
        if (descriptor.flags & jit.NativeOperationDescriptor.numeric_result == 0)
            try emitContinuationCheckpoint(assembler, returns, program, completed, descriptor);
    }
}

fn emitOperation(
    assembler: *aarch64.Assembler,
    returns: *aarch64.ReturnBranches,
    program: *const Program,
    operation: Operation,
    unlowered_runtime_ops: *u32,
) !void {
    switch (operation.kind) {
        .copy => {
            if (operation.destination == operation.lhs) return;
            try assembler.load64(9, 21, try slotOffset(operation.lhs));
            try assembler.store64(9, 21, try slotOffset(operation.destination));
        },
        .argument => {
            try assembler.load64(9, 20, try slotOffset(operation.immediate));
            try assembler.store64(9, 21, try slotOffset(operation.destination));
        },
        .frame_slot, .constant => {
            try assembler.movImmediate64(9, operation.immediate);
            try assembler.store64(9, 21, try slotOffset(operation.destination));
        },
        .add, .sub, .mul, .div => {
            try loadNumericOperands(assembler, operation);
            try assembler.floatBinary64(switch (operation.kind) {
                .add => .add,
                .sub => .sub,
                .mul => .mul,
                .div => .div,
                else => unreachable,
            }, 0, 0, 1);
            // AArch64 IEEE-754 binary FP ops on canonical zig-js Numbers
            // (which never carry negative/signaling NaNs) always produce
            // canonical positive Default NaN (0x7FF8_0000_0000_0000), never
            // colliding with NaN-boxed tags (0xFFF8...). Store directly from d0.
            try assembler.storeFloat64(0, 21, try slotOffset(operation.destination));
        },
        .mod => {
            try loadNumericOperands(assembler, operation);
            // Fast path for strictly positive exact uint32 operands: avoids
            // the C-ABI remainder call while sending ±0.0, negatives,
            // fractional numbers, and non-finites to the exact helper.
            try assembler.convertFloat64ToUnsigned32(9, 0);
            try assembler.convertUnsigned32ToFloat64(2, 9);
            try assembler.compareFloat64(0, 2);
            const lhs_not_u32 = try assembler.branchConditionPlaceholder(.ne);
            const lhs_zero = try assembler.branchZero32Placeholder(9);
            try assembler.convertFloat64ToUnsigned32(10, 1);
            try assembler.convertUnsigned32ToFloat64(2, 10);
            try assembler.compareFloat64(1, 2);
            const rhs_not_u32 = try assembler.branchConditionPlaceholder(.ne);
            const rhs_zero = try assembler.branchZero32Placeholder(10);
            try assembler.divideUnsigned32(11, 9, 10);
            try assembler.multiplySubtract32(9, 11, 10, 9);
            try assembler.convertUnsigned32ToFloat64(0, 9);
            try assembler.storeFloat64(0, 21, try slotOffset(operation.destination));
            const fast_done = try assembler.branchPlaceholder();

            const slow_mod = assembler.position();
            try assembler.patchConditionBranch(lhs_not_u32, slow_mod);
            try assembler.patchCompareBranch(lhs_zero, slow_mod);
            try assembler.patchConditionBranch(rhs_not_u32, slow_mod);
            try assembler.patchCompareBranch(rhs_zero, slow_mod);
            try assembler.load64(17, 19, frameOffset("remainder"));
            const absent = try assembler.branchZero64Placeholder(17);
            try assembler.branchLinkRegister(17);
            try emitCanonicalNumber(assembler, 9, 0);
            try assembler.store64(9, 21, try slotOffset(operation.destination));
            const done = try assembler.branchPlaceholder();
            try assembler.patchCompareBranch(absent, assembler.position());
            try assembler.movImmediate32(0, @backingInt(jit.ExitStatus.operation_trap));
            try emitReturn(assembler, returns);
            const end_mod = assembler.position();
            try assembler.patchBranch(fast_done, end_mod);
            try assembler.patchBranch(done, end_mod);
        },
        .lt, .le, .gt, .ge, .eq, .neq => {
            try loadNumericOperands(assembler, operation);
            try assembler.compareFloat64(0, 1);
            try assembler.conditionalSet32(9, comparisonCondition(operation.kind));
            try assembler.movImmediate64(10, Value.boolVal(false).rawBits());
            try assembler.addRegister64(9, 10, 9);
            try assembler.store64(9, 21, try slotOffset(operation.destination));
        },
        .runtime_operation => try emitRuntimeOperation(assembler, returns, program, operation, unlowered_runtime_ops),
        .runtime_result => try emitRuntimeResult(assembler, program, operation),
        .branch_predicate => {
            const op: bc.Op = @fromBackingInt(@intCast(operation.immediate));
            const nullish = op == .jump_if_nullish_peek or op == .jump_if_not_nullish_peek;
            try assembler.load64(0, 21, try slotOffset(operation.lhs));
            if (nullish) {
                try assembler.movImmediate64(9, Value.undef().rawBits());
                try assembler.compareRegister64(0, 9);
                const is_undef = try assembler.branchConditionPlaceholder(.eq);
                try assembler.movImmediate64(9, Value.nul().rawBits());
                try assembler.compareRegister64(0, 9);
                const is_null = try assembler.branchConditionPlaceholder(.eq);
                try assembler.movImmediate64(0, Value.boolVal(false).rawBits());
                const not_nullish_done = try assembler.branchPlaceholder();
                const nullish_true = assembler.position();
                try assembler.patchConditionBranch(is_undef, nullish_true);
                try assembler.patchConditionBranch(is_null, nullish_true);
                try assembler.movImmediate64(0, Value.boolVal(true).rawBits());
                try assembler.patchBranch(not_nullish_done, assembler.position());
                try assembler.store64(0, 21, try slotOffset(operation.destination));
            } else {
                // Inline fast paths for booleans, numbers, undefined, and null;
                // fall back to evaluateBranchPredicate only for strings/objects/BigInt.
                try assembler.movImmediate64(9, Value.number_box_mask);
                try assembler.andRegister64(10, 0, 9);
                try assembler.compareRegister64(10, 9);
                const not_number = try assembler.branchConditionPlaceholder(.eq);
                try assembler.moveFloatFromRegister64(0, 0);
                try assembler.movImmediate64(10, 0);
                try assembler.moveFloatFromRegister64(1, 10);
                try assembler.compareFloat64(0, 1);
                const num_zero = try assembler.branchConditionPlaceholder(.eq);
                const num_nan = try assembler.branchConditionPlaceholder(.vs);
                try assembler.movImmediate64(0, Value.boolVal(true).rawBits());
                const num_true_done = try assembler.branchPlaceholder();

                try assembler.patchConditionBranch(not_number, assembler.position());
                try assembler.movImmediate64(9, Value.boolVal(false).rawBits());
                try assembler.compareRegister64(0, 9);
                const is_bool_false = try assembler.branchConditionPlaceholder(.eq);
                try assembler.movImmediate64(9, Value.boolVal(true).rawBits());
                try assembler.compareRegister64(0, 9);
                const is_bool_true = try assembler.branchConditionPlaceholder(.eq);
                try assembler.movImmediate64(9, Value.undef().rawBits());
                try assembler.compareRegister64(0, 9);
                const is_undef = try assembler.branchConditionPlaceholder(.eq);
                try assembler.movImmediate64(9, Value.nul().rawBits());
                try assembler.compareRegister64(0, 9);
                const is_null = try assembler.branchConditionPlaceholder(.eq);

                try assembler.movImmediate64(1, 0);
                try assembler.load64(17, 19, frameOffset("evaluate_branch_predicate"));
                const eval_present = try assembler.branchNotZero64Placeholder(17);
                try assembler.movImmediate32(0, @backingInt(jit.ExitStatus.operation_trap));
                try emitReturn(assembler, returns);
                try assembler.patchCompareBranch(eval_present, assembler.position());
                try assembler.branchLinkRegister(17);
                const slow_done = try assembler.branchPlaceholder();

                const falsy_label = assembler.position();
                try assembler.patchConditionBranch(num_zero, falsy_label);
                try assembler.patchConditionBranch(num_nan, falsy_label);
                try assembler.patchConditionBranch(is_undef, falsy_label);
                try assembler.patchConditionBranch(is_null, falsy_label);
                try assembler.movImmediate64(0, Value.boolVal(false).rawBits());

                const end_pred = assembler.position();
                try assembler.patchBranch(num_true_done, end_pred);
                try assembler.patchConditionBranch(is_bool_false, end_pred);
                try assembler.patchConditionBranch(is_bool_true, end_pred);
                try assembler.patchBranch(slow_done, end_pred);
                try assembler.store64(0, 21, try slotOffset(operation.destination));
            }
        },
        .runtime_base => {
            try assembler.load64(9, 19, frameOffset("operation_base_bits"));
            try assembler.store64(9, 21, try slotOffset(operation.destination));
        },
    }
}

const DirectRuntimeAccess = struct {
    const Fallback = struct { branch: usize, compare: bool };

    fallbacks: [48]Fallback = undefined,
    fallback_count: usize = 0,
    completions: [8]usize = undefined,
    completion_count: usize = 0,
    statuses: [2]usize = undefined,
    status_count: usize = 0,

    fn addFallback(self: *DirectRuntimeAccess, branch: usize, compare: bool) !void {
        if (self.fallback_count >= self.fallbacks.len) return error.UnsupportedChunk;
        self.fallbacks[self.fallback_count] = .{ .branch = branch, .compare = compare };
        self.fallback_count += 1;
    }

    fn patchFallbacks(self: DirectRuntimeAccess, assembler: *aarch64.Assembler, callback: usize) !void {
        for (self.fallbacks[0..self.fallback_count]) |fallback| {
            if (fallback.compare)
                try assembler.patchCompareBranch(fallback.branch, callback)
            else
                try assembler.patchConditionBranch(fallback.branch, callback);
        }
    }

    fn addCompletion(self: *DirectRuntimeAccess, branch: usize) !void {
        if (self.completion_count >= self.completions.len) return error.UnsupportedChunk;
        self.completions[self.completion_count] = branch;
        self.completion_count += 1;
    }

    fn addStatus(self: *DirectRuntimeAccess, branch: usize) !void {
        if (self.status_count >= self.statuses.len) return error.UnsupportedChunk;
        self.statuses[self.status_count] = branch;
        self.status_count += 1;
    }

    fn patchStatuses(self: DirectRuntimeAccess, assembler: *aarch64.Assembler, status: usize) !void {
        for (self.statuses[0..self.status_count]) |branch|
            try assembler.patchBranch(branch, status);
    }

    fn patchCompletions(self: DirectRuntimeAccess, assembler: *aarch64.Assembler, completion: usize) !void {
        for (self.completions[0..self.completion_count]) |branch|
            try assembler.patchBranch(branch, completion);
    }
};

fn objectByteOffset(comptime field: []const u8) !u12 {
    return std.math.cast(u12, @offsetOf(Object, field)) orelse error.UnsupportedChunk;
}

fn interpreterByteOffset(comptime field: []const u8) !u15 {
    return std.math.cast(u15, @offsetOf(Interpreter, field)) orelse error.UnsupportedChunk;
}

fn environmentByteOffset(comptime field: []const u8) !u15 {
    return std.math.cast(u15, @offsetOf(Environment, field)) orelse error.UnsupportedChunk;
}

fn globalBindingCacheByteOffset(comptime field: []const u8) !u15 {
    return std.math.cast(u15, @offsetOf(jit.NativeGlobalBindingCache, field)) orelse error.UnsupportedChunk;
}

fn emitZeroByteGuard(
    assembler: *aarch64.Assembler,
    direct: *DirectRuntimeAccess,
    comptime field: []const u8,
) !void {
    try assembler.load8(10, 9, try objectByteOffset(field));
    try direct.addFallback(try assembler.branchNotZero32Placeholder(10), true);
}

fn objectColdByteOffset(comptime field: []const u8) !u12 {
    return std.math.cast(u12, @offsetOf(ObjectColdState, field)) orelse error.UnsupportedChunk;
}

/// Attribute overrides do not affect [[Get]], so an own-data read may still use
/// its shape/slot proof when the receiver's only cold named metadata is attrs.
/// Every representation or behavior that can change the value remains a live
/// guard. Shared realms take the runtime path before these unlocked snapshots.
fn emitDirectReadableStorageGuards(
    assembler: *aarch64.Assembler,
    direct: *DirectRuntimeAccess,
) !void {
    try assembler.load64(10, 9, try objectByteOffset("storage"));
    const no_storage = try assembler.branchZero64Placeholder(10);

    try assembler.load64(11, 10, try objectStorageByteOffset("c_api_object_owner"));
    try direct.addFallback(try assembler.branchNotZero64Placeholder(11), true);
    try assembler.load64(10, 10, try objectStorageByteOffset("cold"));
    const no_cold = try assembler.branchZero64Placeholder(10);

    try assembler.load8(11, 10, try objectColdByteOffset("rare_tag"));
    try direct.addFallback(try assembler.branchNotZero32Placeholder(11), true);
    try assembler.load64(11, 10, try objectColdByteOffset("accessors"));
    try direct.addFallback(try assembler.branchNotZero64Placeholder(11), true);
    try assembler.load64(11, 10, try objectColdByteOffset("restricted_to"));
    try direct.addFallback(try assembler.branchNotZero64Placeholder(11), true);

    const done = assembler.position();
    try assembler.patchCompareBranch(no_storage, done);
    try assembler.patchCompareBranch(no_cold, done);
}

fn emitDirectNamedPropertyValueLoad(
    assembler: *aarch64.Assembler,
    direct: *DirectRuntimeAccess,
    object_register: u5,
    slot: u32,
) !void {
    const byte_offset = @as(usize, @intCast(slot)) * @sizeOf(Value);
    if (slot < Object.inline_slot_capacity) {
        try assembler.load64(10, object_register, try objectByteOffset("storage"));
        const inline_without_storage = try assembler.branchZero64Placeholder(10);
        try assembler.load64(10, 10, try objectStorageByteOffset("slots"));
        const inline_without_slots = try assembler.branchZero64Placeholder(10);
        try assembler.load64(17, 10, try objectSlotsByteOffset("len"));
        try assembler.compareImmediate64(17, @intCast(slot));
        try direct.addFallback(try assembler.branchConditionPlaceholder(.ls), false);
        try assembler.load64(10, 10, try objectSlotsByteOffset("items"));
        try assembler.load64(10, 10, @as(u15, @intCast(byte_offset)));
        const loaded = try assembler.branchPlaceholder();

        const inline_path = assembler.position();
        try assembler.patchCompareBranch(inline_without_storage, inline_path);
        try assembler.patchCompareBranch(inline_without_slots, inline_path);
        const inline_offset = @offsetOf(Object, "inline_slots") + byte_offset;
        try assembler.load64(10, object_register, std.math.cast(u15, inline_offset) orelse return error.UnsupportedChunk);
        try assembler.patchBranch(loaded, assembler.position());
        return;
    }

    // External slot (object has >= 5 own properties): load from storage.slots.list.items[slot]
    // with null and bounds guards that fall back to the runtime operation on any mismatch.
    try assembler.load64(10, object_register, try objectByteOffset("storage"));
    try direct.addFallback(try assembler.branchZero64Placeholder(10), true);
    try assembler.load64(10, 10, try objectStorageByteOffset("slots"));
    try direct.addFallback(try assembler.branchZero64Placeholder(10), true);
    try assembler.load64(17, 10, try objectSlotsByteOffset("len"));
    if (std.math.cast(u12, slot)) |slot_imm| {
        try assembler.compareImmediate64(17, slot_imm);
    } else {
        try assembler.movImmediate64(1, slot);
        try assembler.compareRegister64(17, 1);
    }
    try direct.addFallback(try assembler.branchConditionPlaceholder(.ls), false);
    try assembler.load64(10, 10, try objectSlotsByteOffset("items"));
    if (std.math.cast(u15, byte_offset)) |imm| {
        try assembler.load64(10, 10, imm);
    } else {
        try assembler.movImmediate64(17, byte_offset);
        try assembler.addRegister64(10, 10, 17);
        try assembler.load64(10, 10, 0);
    }
}

fn emitDirectDynamicExternalPropertyValueLoad(
    assembler: *aarch64.Assembler,
    direct: *DirectRuntimeAccess,
    object_register: u5,
    cache_register: u5,
) !void {
    try assembler.load64(10, object_register, try objectByteOffset("storage"));
    try direct.addFallback(try assembler.branchZero64Placeholder(10), true);
    try assembler.load64(10, 10, try objectStorageByteOffset("slots"));
    try direct.addFallback(try assembler.branchZero64Placeholder(10), true);
    try assembler.load64(11, cache_register, try globalBindingCacheByteOffset("slot_byte_offset"));
    // Bounds-check `slot_byte_offset < slots.len * @sizeOf(Value)` before indexing `slots.items`.
    comptime std.debug.assert(@sizeOf(Value) == 8);
    try assembler.load64(12, 10, try objectSlotsByteOffset("len"));
    try assembler.addRegister64(12, 12, 12);
    try assembler.addRegister64(12, 12, 12);
    try assembler.addRegister64(12, 12, 12);
    try assembler.compareRegister64(12, 11);
    try direct.addFallback(try assembler.branchConditionPlaceholder(.ls), false);
    try assembler.load64(10, 10, try objectSlotsByteOffset("items"));
    try assembler.addRegister64(10, 10, 11);
    try assembler.load64(10, 10, 0);
}

fn emitDirectOrdinaryObjectReadGuards(
    assembler: *aarch64.Assembler,
    direct: *DirectRuntimeAccess,
) !void {
    try emitDirectReadableStorageGuards(assembler, direct);
    try assembler.load16(10, 9, try objectByteOffset("behavior"));
    try direct.addFallback(try assembler.branchNotZero32Placeholder(10), true);
    try emitZeroByteGuard(assembler, direct, "is_symbol");
    try emitZeroByteGuard(assembler, direct, "is_bigint");
    try emitZeroByteGuard(assembler, direct, "is_array");
    try emitZeroByteGuard(assembler, direct, "is_arguments");
    try emitZeroByteGuard(assembler, direct, "proxy_revoked");
    try assembler.load64(10, 9, try objectByteOffset("private_data"));
    try assembler.compareImmediate64(10, 0);
    try direct.addFallback(try assembler.branchConditionPlaceholder(.ne), false);
    try assembler.load64(11, 9, try objectByteOffset("shape"));
}

const DirectNamedPropertyAccess = enum { read, write };

fn emitDirectPropertyGuards(
    assembler: *aarch64.Assembler,
    direct: *DirectRuntimeAccess,
    descriptor: jit.NativeOperationDescriptor,
    comptime access: DirectNamedPropertyAccess,
) !void {
    try assembler.load64(10, 19, frameOffset("ic_seqlock_enabled"));
    try assembler.loadAcquire8(10, 10);
    try direct.addFallback(try assembler.branchNotZero32Placeholder(10), true);

    try assembler.load64(9, 21, try slotOffset(descriptor.first_input));
    try assembler.movImmediate64(10, Value.boxed_kind_mask);
    try assembler.andRegister64(11, 9, 10);
    try assembler.movImmediate64(10, Value.object_kind_bits);
    try assembler.compareRegister64(11, 10);
    try direct.addFallback(try assembler.branchConditionPlaceholder(.ne), false);
    try assembler.andMask48(9, 9);

    if (access == .read) {
        try emitDirectOrdinaryObjectReadGuards(assembler, direct);
        return;
    } else {
        // Writes must consult attribute overrides (writable) and accessors, both
        // stored in `storage.cold`, plus C-API hooks in `storage.c_api_object_owner`.
        // Objects with >= 5 own properties allocate `storage.slots` while leaving
        // `cold` and `c_api_object_owner` null, so permit non-null storage when both
        // sidecars are absent.
        try assembler.load64(10, 9, try objectByteOffset("storage"));
        const no_storage = try assembler.branchZero64Placeholder(10);
        try assembler.load64(11, 10, try objectStorageByteOffset("c_api_object_owner"));
        try direct.addFallback(try assembler.branchNotZero64Placeholder(11), true);
        try assembler.load64(11, 10, try objectStorageByteOffset("cold"));
        try direct.addFallback(try assembler.branchNotZero64Placeholder(11), true);
        try assembler.patchCompareBranch(no_storage, assembler.position());
    }
    try assembler.load16(10, 9, try objectByteOffset("behavior"));
    try direct.addFallback(try assembler.branchNotZero32Placeholder(10), true);
    try emitZeroByteGuard(assembler, direct, "is_symbol");
    try emitZeroByteGuard(assembler, direct, "is_bigint");
    try emitZeroByteGuard(assembler, direct, "is_array");
    try emitZeroByteGuard(assembler, direct, "is_arguments");
    try emitZeroByteGuard(assembler, direct, "proxy_revoked");
    try assembler.load64(10, 9, try objectByteOffset("private_data"));
    try assembler.compareImmediate64(10, 0);
    try direct.addFallback(try assembler.branchConditionPlaceholder(.ne), false);
    try assembler.load64(11, 9, try objectByteOffset("shape"));
}

fn emitDirectGlobalBindingRead(
    assembler: *aarch64.Assembler,
    program: *const Program,
    operation: Operation,
    descriptor: jit.NativeOperationDescriptor,
) !?DirectRuntimeAccess {
    _ = program;
    if (descriptor.bytecode_op != @backingInt(bc.Op.load_var) or descriptor.input_count != 0) return null;
    const cache_offset = std.math.mul(usize, operation.immediate, @sizeOf(jit.NativeGlobalBindingCache)) catch
        return error.UnsupportedChunk;

    var direct = DirectRuntimeAccess{};
    // Shared-realm execution never warms this cache and must not consume an
    // isolated observation after the Context changes mode.
    try assembler.load64(10, 19, frameOffset("ic_seqlock_enabled"));
    try assembler.loadAcquire8(10, 10);
    try direct.addFallback(try assembler.branchNotZero32Placeholder(10), true);

    try assembler.load64(17, 19, frameOffset("global_binding_caches"));
    try direct.addFallback(try assembler.branchZero64Placeholder(17), true);
    if (std.math.cast(u12, cache_offset)) |imm| {
        try assembler.addImmediate64(17, 17, imm);
    } else {
        try assembler.movImmediate64(10, cache_offset);
        try assembler.addRegister64(17, 17, 10);
    }
    try assembler.loadAcquire64(11, 17);
    // Reject both empty (0) and in-flight publishing_token (1) before reading
    // non-atomic cache fields like `binding_cache_epoch`.
    try assembler.compareImmediate64(11, 1);
    try direct.addFallback(try assembler.branchConditionPlaceholder(.ls), false);

    // Guard `binding_cache_epoch` so later global `let`/`const`/`class` lexical
    // declarations invalidate cached root-global reads (#175).
    try assembler.load64(10, 19, frameOffset("binding_cache_epoch"));
    try direct.addFallback(try assembler.branchZero64Placeholder(10), true);
    try assembler.loadAcquire64(10, 10);
    try assembler.load64(9, 17, try globalBindingCacheByteOffset("binding_cache_epoch"));
    try assembler.compareRegister64(10, 9);
    try direct.addFallback(try assembler.branchConditionPlaceholder(.ne), false);

    try assembler.load64(9, 19, frameOffset("runtime_context"));
    try direct.addFallback(try assembler.branchZero64Placeholder(9), true);
    try assembler.load64(10, 9, try interpreterByteOffset("env"));
    try assembler.compareRegister64(10, 11);
    try direct.addFallback(try assembler.branchConditionPlaceholder(.ne), false);

    try assembler.load64(9, 9, try interpreterByteOffset("global_object"));
    try direct.addFallback(try assembler.branchZero64Placeholder(9), true);
    try assembler.load64(10, 11, try environmentByteOffset("realm_global"));
    try assembler.compareRegister64(9, 10);
    try direct.addFallback(try assembler.branchConditionPlaceholder(.ne), false);

    try emitDirectOrdinaryObjectReadGuards(assembler, &direct);
    try assembler.load64(10, 17, try globalBindingCacheByteOffset("shape_token"));
    try assembler.compareRegister64(11, 10);
    try direct.addFallback(try assembler.branchConditionPlaceholder(.ne), false);
    try emitDirectDynamicExternalPropertyValueLoad(assembler, &direct, 9, 17);
    try assembler.store64(10, 21, try slotOffset(operation.destination));
    try direct.addCompletion(try assembler.branchPlaceholder());
    return direct;
}

fn emitDirectNamedPropertyRead(
    assembler: *aarch64.Assembler,
    program: *const Program,
    operation: Operation,
    descriptor: jit.NativeOperationDescriptor,
) !?DirectRuntimeAccess {
    if (descriptor.bytecode_op != @backingInt(bc.Op.get_prop) or descriptor.input_count != 1 or
        program.native_property_caches.len != program.native_operations.len)
        return null;
    const cache = program.native_property_caches[operation.immediate];
    var usable_entries: usize = 0;
    for (cache.shape_tokens) |shape_token|
        if (shape_token != 0) {
            usable_entries += 1;
        };
    const inherited_usable = cache.inherited_receiver_shape_token != 0 and
        cache.inherited_holder_shape_token != 0;
    if (usable_entries == 0 and !inherited_usable) return null;

    var direct = DirectRuntimeAccess{};
    try emitDirectPropertyGuards(assembler, &direct, descriptor, .read);
    for (cache.shape_tokens, cache.slots) |shape_token, slot| {
        if (shape_token == 0) continue;
        try assembler.movImmediate64(10, shape_token);
        try assembler.compareRegister64(11, 10);
        const next_shape = try assembler.branchConditionPlaceholder(.ne);
        try emitDirectNamedPropertyValueLoad(assembler, &direct, 9, slot);
        try assembler.store64(10, 21, try slotOffset(operation.destination));
        try direct.addCompletion(try assembler.branchPlaceholder());
        try assembler.patchConditionBranch(next_shape, assembler.position());
    }
    if (inherited_usable) {
        if (cache.inherited_receiver_shape_token == jit.NativePropertyCache.empty_receiver_shape_token) {
            try assembler.compareImmediate64(11, 0);
        } else {
            try assembler.movImmediate64(10, cache.inherited_receiver_shape_token);
            try assembler.compareRegister64(11, 10);
        }
        try direct.addFallback(try assembler.branchConditionPlaceholder(.ne), false);
        try assembler.load64(9, 9, try objectByteOffset("proto"));
        try assembler.compareImmediate64(9, 0);
        try direct.addFallback(try assembler.branchConditionPlaceholder(.eq), false);
        try emitDirectReadableStorageGuards(assembler, &direct);
        try assembler.load16(10, 9, try objectByteOffset("behavior"));
        try direct.addFallback(try assembler.branchNotZero32Placeholder(10), true);
        try emitZeroByteGuard(assembler, &direct, "is_symbol");
        try emitZeroByteGuard(assembler, &direct, "is_bigint");
        try emitZeroByteGuard(assembler, &direct, "is_array");
        try emitZeroByteGuard(assembler, &direct, "is_arguments");
        try emitZeroByteGuard(assembler, &direct, "proxy_revoked");
        try assembler.load64(10, 9, try objectByteOffset("private_data"));
        try assembler.compareImmediate64(10, 0);
        try direct.addFallback(try assembler.branchConditionPlaceholder(.ne), false);
        try assembler.load64(11, 9, try objectByteOffset("shape"));
        try assembler.movImmediate64(10, cache.inherited_holder_shape_token);
        try assembler.compareRegister64(11, 10);
        try direct.addFallback(try assembler.branchConditionPlaceholder(.ne), false);
        try emitDirectNamedPropertyValueLoad(assembler, &direct, 9, cache.inherited_slot);
        try assembler.store64(10, 21, try slotOffset(operation.destination));
        try direct.addCompletion(try assembler.branchPlaceholder());
    }
    return direct;
}

fn emitDirectNamedPropertyWrite(
    assembler: *aarch64.Assembler,
    program: *const Program,
    operation: Operation,
    descriptor: jit.NativeOperationDescriptor,
) !?DirectRuntimeAccess {
    if (descriptor.bytecode_op != @backingInt(bc.Op.set_prop) or descriptor.input_count != 2 or
        program.native_property_caches.len != program.native_operations.len)
        return null;
    const cache = program.native_property_caches[operation.immediate];
    var usable_entries: usize = 0;
    for (cache.shape_tokens) |shape_token|
        if (shape_token != 0) {
            usable_entries += 1;
        };
    if (usable_entries == 0) return null;

    var direct = DirectRuntimeAccess{};
    try emitDirectPropertyGuards(assembler, &direct, descriptor, .write);
    for (cache.shape_tokens, cache.slots) |shape_token, slot| {
        if (shape_token == 0) continue;
        try assembler.movImmediate64(10, shape_token);
        try assembler.compareRegister64(11, 10);
        const next_shape = try assembler.branchConditionPlaceholder(.ne);
        // Validate external slot storage and bounds before invoking the write barrier.
        if (slot >= Object.inline_slot_capacity) {
            try assembler.load64(10, 9, try objectByteOffset("storage"));
            try direct.addFallback(try assembler.branchZero64Placeholder(10), true);
            try assembler.load64(10, 10, try objectStorageByteOffset("slots"));
            try direct.addFallback(try assembler.branchZero64Placeholder(10), true);
            try assembler.load64(17, 10, try objectSlotsByteOffset("len"));
            if (std.math.cast(u12, slot)) |slot_imm| {
                try assembler.compareImmediate64(17, slot_imm);
            } else {
                try assembler.movImmediate64(1, slot);
                try assembler.compareRegister64(17, 1);
            }
            try direct.addFallback(try assembler.branchConditionPlaceholder(.ls), false);
        } else {
            try assembler.load64(10, 9, try objectByteOffset("storage"));
            const pre_no_storage = try assembler.branchZero64Placeholder(10);
            try assembler.load64(10, 10, try objectStorageByteOffset("slots"));
            const pre_no_slots = try assembler.branchZero64Placeholder(10);
            try assembler.load64(17, 10, try objectSlotsByteOffset("len"));
            try assembler.compareImmediate64(17, @intCast(slot));
            try direct.addFallback(try assembler.branchConditionPlaceholder(.ls), false);
            const pre_ok = assembler.position();
            try assembler.patchCompareBranch(pre_no_storage, pre_ok);
            try assembler.patchCompareBranch(pre_no_slots, pre_ok);
        }
        try assembler.load64(17, 19, frameOffset("property_write_barrier"));
        try assembler.compareImmediate64(17, 0);
        try direct.addFallback(try assembler.branchConditionPlaceholder(.eq), false);

        // Elide the C write-barrier call when storing an unboxed IEEE-754 Number.
        try assembler.load64(10, 21, try slotOffset(descriptor.first_input + 1));
        try assembler.movImmediate64(1, Value.number_box_mask);
        try assembler.andRegister64(10, 10, 1);
        try assembler.compareRegister64(10, 1);
        const skip_prop_barrier = try assembler.branchConditionPlaceholder(.ne);

        try assembler.load64(0, 21, try slotOffset(descriptor.first_input));
        try assembler.load64(1, 21, try slotOffset(descriptor.first_input + 1));
        try assembler.branchLinkRegister(17);
        try assembler.patchConditionBranch(skip_prop_barrier, assembler.position());

        try assembler.load64(9, 21, try slotOffset(descriptor.first_input));
        try assembler.movImmediate64(10, Value.boxed_payload_mask);
        try assembler.andRegister64(9, 9, 10);
        try assembler.load64(10, 21, try slotOffset(descriptor.first_input + 1));
        const byte_offset = @as(usize, @intCast(slot)) * @sizeOf(Value);
        if (slot < Object.inline_slot_capacity) {
            try assembler.load64(17, 9, try objectByteOffset("storage"));
            const inline_without_storage = try assembler.branchZero64Placeholder(17);
            try assembler.load64(17, 17, try objectStorageByteOffset("slots"));
            const inline_without_slots = try assembler.branchZero64Placeholder(17);
            try assembler.load64(17, 17, try objectSlotsByteOffset("items"));
            try assembler.store64(10, 17, @as(u15, @intCast(byte_offset)));
            const stored = try assembler.branchPlaceholder();

            const inline_path = assembler.position();
            try assembler.patchCompareBranch(inline_without_storage, inline_path);
            try assembler.patchCompareBranch(inline_without_slots, inline_path);
            const value_offset = @offsetOf(Object, "inline_slots") + byte_offset;
            try assembler.store64(10, 9, std.math.cast(u15, value_offset) orelse return error.UnsupportedChunk);
            try assembler.patchBranch(stored, assembler.position());
        } else {
            try assembler.load64(17, 9, try objectByteOffset("storage"));
            try assembler.load64(17, 17, try objectStorageByteOffset("slots"));
            try assembler.load64(17, 17, try objectSlotsByteOffset("items"));
            if (std.math.cast(u15, byte_offset)) |imm| {
                try assembler.store64(10, 17, imm);
            } else {
                try assembler.movImmediate64(1, byte_offset);
                try assembler.addRegister64(17, 17, 1);
                try assembler.store64(10, 17, 0);
            }
        }
        try assembler.store64(10, 21, try slotOffset(operation.destination));
        try direct.addCompletion(try assembler.branchPlaceholder());
        try assembler.patchConditionBranch(next_shape, assembler.position());
    }
    return direct;
}

/// The three words the JIT reads out of an `ObjectElementsState.list`, named
/// for the loads that use them.
///
/// A description of the prefix, not a mirror of the type.
///
/// This used to be asserted `@sizeOf`-equal to `std.ArrayListUnmanaged(Value)`,
/// which stopped being true when 0.17.0-dev.1963 appended `pointer_stability`.
/// Measured, `@sizeOf(ArrayListUnmanaged(u64))`:
///
///     toolchain   Debug  ReleaseSafe  ReleaseFast
///     dev.1818       24           24           24
///     dev.1963       32           32           24
///
/// So the equality held everywhere on 1818, and on 1963 it fails in two build
/// modes and passes in the third — a compile error that depends on `-O`. The
/// JIT never read that tail: `@offsetOf(items)` is 0 and `@offsetOf(capacity)`
/// is 16 in all six combinations above. Only the assertion was wrong.
///
/// The offsets the loads use come from the real type now
/// (`denseListWordOffset`); this struct only bounds them.
const DenseListLayout = extern struct {
    items: [*]Value,
    len: usize,
    capacity: usize,
};

const DenseList = std.ArrayListUnmanaged(Value);

/// Byte offset of one of the words above, inside the real list type.
///
/// `@offsetOf` on `DenseList`, not on `DenseListLayout`: a std that reorders
/// or extends the struct moves the loads with it instead of silently reading
/// the wrong word. `len` is the second word of the `items` slice — pointer,
/// then length — which is the one layout fact here the language does fix.
fn denseListWordOffset(comptime field: []const u8) usize {
    if (comptime std.mem.eql(u8, field, "items")) return @offsetOf(DenseList, "items");
    if (comptime std.mem.eql(u8, field, "len")) return @offsetOf(DenseList, "items") + @sizeOf([*]Value);
    if (comptime std.mem.eql(u8, field, "capacity")) return @offsetOf(DenseList, "capacity");
    @compileError("not a word the JIT reads: " ++ field);
}

fn objectStorageByteOffset(comptime field: []const u8) !u15 {
    return std.math.cast(u15, @offsetOf(ObjectStorageState, field)) orelse error.UnsupportedChunk;
}

fn objectSlotsByteOffset(comptime field: []const u8) !u15 {
    return std.math.cast(
        u15,
        @offsetOf(ObjectSlotsState, "list") + denseListWordOffset(field),
    ) orelse error.UnsupportedChunk;
}

fn objectElementsByteOffset(comptime field: []const u8) !u15 {
    return std.math.cast(
        u15,
        @offsetOf(ObjectElementsState, "list") + denseListWordOffset(field),
    ) orelse error.UnsupportedChunk;
}

fn emitDirectDenseArrayGuards(
    assembler: *aarch64.Assembler,
    direct: *DirectRuntimeAccess,
    descriptor: jit.NativeOperationDescriptor,
    receiver_input: u16,
    comptime has_index: bool,
) !void {
    comptime {
        // The prefix the JIT reads, not the whole type — see `DenseListLayout`.
        std.debug.assert(@sizeOf([]Value) == 2 * @sizeOf(usize)); // pointer, then length
        std.debug.assert(@sizeOf(DenseListLayout) <= @sizeOf(DenseList));
        std.debug.assert(@alignOf(DenseListLayout) <= @alignOf(DenseList));
        std.debug.assert(denseListWordOffset("capacity") + @sizeOf(usize) <= @sizeOf(DenseList));
    }

    // Shared-realm mutation requires the element lock. The same global gate
    // that selects seqlock IC publication therefore keeps this unlocked native
    // path isolated; shared arrays enter the canonical callback instead.
    try assembler.load64(10, 19, frameOffset("ic_seqlock_enabled"));
    try assembler.loadAcquire8(10, 10);
    try direct.addFallback(try assembler.branchNotZero32Placeholder(10), true);

    if (has_index) {
        // ToPropertyKey(Number) is an array index only for an exactly
        // represented uint32 below 2^32-1. Round-trip the hardware conversion
        // so fractional, negative, NaN, infinite, and overflowing keys miss.
        try assembler.load64(10, 21, try slotOffset(descriptor.first_input + 1));
        try assembler.movImmediate64(11, Value.number_box_mask);
        try assembler.andRegister64(9, 10, 11);
        try assembler.compareRegister64(9, 11);
        try direct.addFallback(try assembler.branchConditionPlaceholder(.eq), false);
        try assembler.moveFloatFromRegister64(0, 10);
        try assembler.convertFloat64ToUnsigned32(0, 0);
        try assembler.convertUnsigned32ToFloat64(1, 0);
        try assembler.compareFloat64(0, 1);
        try direct.addFallback(try assembler.branchConditionPlaceholder(.ne), false);
        try assembler.movImmediate64(11, std.math.maxInt(u32));
        try assembler.compareRegister64(0, 11);
        try direct.addFallback(try assembler.branchConditionPlaceholder(.eq), false);
    }

    try assembler.load64(9, 21, try slotOffset(receiver_input));
    try assembler.movImmediate64(10, Value.boxed_kind_mask);
    try assembler.andRegister64(11, 9, 10);
    try assembler.movImmediate64(10, Value.object_kind_bits);
    try assembler.compareRegister64(11, 10);
    try direct.addFallback(try assembler.branchConditionPlaceholder(.ne), false);
    try assembler.andMask48(9, 9);

    try assembler.load8(10, 9, try objectByteOffset("is_array"));
    try direct.addFallback(try assembler.branchZero32Placeholder(10), true);
    try assembler.load16(10, 9, try objectByteOffset("behavior"));
    try direct.addFallback(try assembler.branchNotZero32Placeholder(10), true);
    try emitZeroByteGuard(assembler, direct, "is_symbol");
    try emitZeroByteGuard(assembler, direct, "is_bigint");
    try emitZeroByteGuard(assembler, direct, "is_arguments");
    try emitZeroByteGuard(assembler, direct, "proxy_revoked");
    try emitZeroByteGuard(assembler, direct, "has_indexed_property");
    try assembler.load64(10, 9, try objectByteOffset("private_data"));
    try assembler.compareImmediate64(10, 0);
    try direct.addFallback(try assembler.branchConditionPlaceholder(.ne), false);

    try assembler.load64(10, 9, try objectByteOffset("storage"));
    try assembler.compareImmediate64(10, 0);
    try direct.addFallback(try assembler.branchConditionPlaceholder(.eq), false);
    try assembler.load64(11, 10, try objectStorageByteOffset("cold"));
    try assembler.compareImmediate64(11, 0);
    try direct.addFallback(try assembler.branchConditionPlaceholder(.ne), false);
    try assembler.load64(11, 10, try objectStorageByteOffset("c_api_object_owner"));
    try assembler.compareImmediate64(11, 0);
    try direct.addFallback(try assembler.branchConditionPlaceholder(.ne), false);
    try assembler.load64(10, 10, try objectStorageByteOffset("elements"));
    try assembler.compareImmediate64(10, 0);
    try direct.addFallback(try assembler.branchConditionPlaceholder(.eq), false);
}

fn emitDenseArrayElementAddress(assembler: *aarch64.Assembler, index_register: u5) !void {
    comptime std.debug.assert(@sizeOf(Value) == 8);
    try assembler.load64(11, 10, try objectElementsByteOffset("items"));
    try assembler.addRegisterShiftedLeft64(11, 11, index_register, 3);
}

fn emitDirectDenseArrayRead(
    assembler: *aarch64.Assembler,
    operation: Operation,
    descriptor: jit.NativeOperationDescriptor,
) !?DirectRuntimeAccess {
    if (descriptor.bytecode_op != @backingInt(bc.Op.get_index) or descriptor.input_count != 2)
        return null;
    var direct = DirectRuntimeAccess{};
    try emitDirectDenseArrayGuards(assembler, &direct, descriptor, descriptor.first_input, true);
    try assembler.load64(16, 10, try objectElementsByteOffset("len"));
    try assembler.compareRegister64(0, 16);
    try direct.addFallback(try assembler.branchConditionPlaceholder(.hs), false);
    try emitDenseArrayElementAddress(assembler, 0);
    try assembler.load64(10, 11, 0);
    try assembler.store64(10, 21, try slotOffset(operation.destination));
    try direct.addCompletion(try assembler.branchPlaceholder());
    return direct;
}

fn emitDirectStringOrDenseArrayLengthRead(
    assembler: *aarch64.Assembler,
    program: *const Program,
    operation: Operation,
    descriptor: jit.NativeOperationDescriptor,
) !?DirectRuntimeAccess {
    if (descriptor.bytecode_op != @backingInt(bc.Op.get_prop) or descriptor.input_count != 1 or
        operation.immediate >= program.native_operation_names.len)
        return null;
    const name = program.native_operation_names[operation.immediate] orelse return null;
    if (!std.mem.eql(u8, name, "length")) return null;

    var direct = DirectRuntimeAccess{};
    // Primitive String length is an immutable UTF-16-unit count cached in the
    // atomically-published StringCell state. Values beyond that cache's exact
    // range keep the canonical representation-aware runtime fallback.
    try assembler.load64(9, 21, try slotOffset(descriptor.first_input));
    try assembler.movImmediate64(10, Value.boxed_kind_mask);
    try assembler.andRegister64(11, 9, 10);
    try assembler.movImmediate64(10, Value.string_kind_bits);
    try assembler.compareRegister64(11, 10);
    const not_string = try assembler.branchConditionPlaceholder(.ne);
    try assembler.andMask48(9, 9);
    try assembler.addImmediate64(9, 9, @intCast(@offsetOf(StringCell, "hash")));
    try assembler.loadAcquire64(16, 9);
    try assembler.movImmediate64(10, strcell.utf16_length_mask);
    try assembler.andRegister64(16, 16, 10);
    try assembler.movImmediate64(10, strcell.utf16_length_unknown);
    try assembler.compareRegister64(16, 10);
    try direct.addFallback(try assembler.branchConditionPlaceholder(.eq), false);
    try assembler.convertUnsigned64ToFloat64(0, 16);
    try assembler.moveRegisterFromFloat64(17, 0);
    try assembler.store64(17, 21, try slotOffset(operation.destination));
    try direct.addCompletion(try assembler.branchPlaceholder());
    try assembler.patchConditionBranch(not_string, assembler.position());

    // Array length is protected by the element lock in shared realms. The
    // common dense-array guard rejects whenever parallel inline caches are on,
    // before loading either the list base or length; bytecode then performs the
    // canonical locked read. Isolated ordinary dense arrays with no cold length
    // floor have list.len as their exact exotic Array length.
    try emitDirectDenseArrayGuards(assembler, &direct, descriptor, descriptor.first_input, false);
    try assembler.load64(16, 10, try objectElementsByteOffset("len"));
    try assembler.convertUnsigned64ToFloat64(0, 16);
    try assembler.moveRegisterFromFloat64(17, 0);
    try assembler.store64(17, 21, try slotOffset(operation.destination));
    try direct.addCompletion(try assembler.branchPlaceholder());
    return direct;
}

fn emitExactInt32Operand(
    assembler: *aarch64.Assembler,
    direct: *DirectRuntimeAccess,
    input: u16,
    value_register: u5,
    masked_register: u5,
    float_register: u5,
) !void {
    try assembler.load64(value_register, 21, try slotOffset(input));
    try assembler.movImmediate64(11, Value.number_box_mask);
    try assembler.andRegister64(masked_register, value_register, 11);
    try assembler.compareRegister64(masked_register, 11);
    try direct.addFallback(try assembler.branchConditionPlaceholder(.eq), false);
    try assembler.moveFloatFromRegister64(float_register, value_register);
    // Signed i32 fast check admits [-2^31, 2^31-1] and -0.0 (whose ToInt32 is 0),
    // so negative bitwise outputs stay in native code across chains; unsigned u32
    // fallback admits [2^31, 2^32-1] with identical mod-2^32 bit pattern.
    try assembler.convertFloat64ToSigned32(value_register, float_register);
    try assembler.convertSigned32ToFloat64(2, value_register);
    try assembler.compareFloat64(float_register, 2);
    const signed_ok = try assembler.branchConditionPlaceholder(.eq);
    try assembler.convertFloat64ToUnsigned32(value_register, float_register);
    try assembler.convertUnsigned32ToFloat64(2, value_register);
    try assembler.compareFloat64(float_register, 2);
    try direct.addFallback(try assembler.branchConditionPlaceholder(.ne), false);
    try assembler.patchConditionBranch(signed_ok, assembler.position());
}

fn emitDirectNumberUnary(
    assembler: *aarch64.Assembler,
    operation: Operation,
    descriptor: jit.NativeOperationDescriptor,
) !?DirectRuntimeAccess {
    if (descriptor.input_count != 1) return null;
    const op: bc.Op = @fromBackingInt(@intCast(descriptor.bytecode_op));
    switch (op) {
        .to_numeric, .pos => {
            var direct = DirectRuntimeAccess{};
            try assembler.load64(9, 21, try slotOffset(descriptor.first_input));
            try assembler.movImmediate64(10, Value.number_box_mask);
            try assembler.andRegister64(11, 9, 10);
            try assembler.compareRegister64(11, 10);
            try direct.addFallback(try assembler.branchConditionPlaceholder(.eq), false);
            try assembler.store64(9, 21, try slotOffset(operation.destination));
            try direct.addCompletion(try assembler.branchPlaceholder());
            return direct;
        },
        .inc, .dec => {
            var direct = DirectRuntimeAccess{};
            try assembler.load64(9, 21, try slotOffset(descriptor.first_input));
            try assembler.movImmediate64(10, Value.number_box_mask);
            try assembler.andRegister64(11, 9, 10);
            try assembler.compareRegister64(11, 10);
            try direct.addFallback(try assembler.branchConditionPlaceholder(.eq), false);
            try assembler.moveFloatFromRegister64(0, 9);
            try assembler.movImmediate64(10, @bitCast(@as(f64, 1.0)));
            try assembler.moveFloatFromRegister64(1, 10);
            try assembler.floatBinary64(if (op == .inc) .add else .sub, 0, 0, 1);
            try assembler.storeFloat64(0, 21, try slotOffset(operation.destination));
            try direct.addCompletion(try assembler.branchPlaceholder());
            return direct;
        },
        .neg => {
            var direct = DirectRuntimeAccess{};
            try assembler.load64(9, 21, try slotOffset(descriptor.first_input));
            try assembler.movImmediate64(10, Value.number_box_mask);
            try assembler.andRegister64(11, 9, 10);
            try assembler.compareRegister64(11, 10);
            try direct.addFallback(try assembler.branchConditionPlaceholder(.eq), false);
            try assembler.moveFloatFromRegister64(0, 9);
            try assembler.floatNegate64(0, 0);
            // fneg flips the sign bit of canonical NaN to 0xFFF8...; canonicalize.
            try emitCanonicalNumber(assembler, 9, 0);
            try assembler.store64(9, 21, try slotOffset(operation.destination));
            try direct.addCompletion(try assembler.branchPlaceholder());
            return direct;
        },
        .bit_not => {
            var direct = DirectRuntimeAccess{};
            try emitExactInt32Operand(assembler, &direct, descriptor.first_input, 9, 16, 0);
            try assembler.mvnRegister32(9, 9);
            try assembler.convertSigned32ToFloat64(0, 9);
            try assembler.storeFloat64(0, 21, try slotOffset(operation.destination));
            try direct.addCompletion(try assembler.branchPlaceholder());
            return direct;
        },
        .not => {
            if (descriptor.flags & jit.NativeOperationDescriptor.numeric_result != 0) return null;
            var direct = DirectRuntimeAccess{};
            try assembler.load64(9, 21, try slotOffset(descriptor.first_input));
            try assembler.movImmediate64(10, Value.number_box_mask);
            try assembler.andRegister64(11, 9, 10);
            try assembler.compareRegister64(11, 10);
            const not_number = try assembler.branchConditionPlaceholder(.eq);
            try assembler.moveFloatFromRegister64(0, 9);
            try assembler.movImmediate64(10, 0);
            try assembler.moveFloatFromRegister64(1, 10);
            try assembler.compareFloat64(0, 1);
            const num_zero = try assembler.branchConditionPlaceholder(.eq);
            const num_nan = try assembler.branchConditionPlaceholder(.vs);
            try assembler.movImmediate64(9, Value.boolVal(false).rawBits());
            try assembler.store64(9, 21, try slotOffset(operation.destination));
            try direct.addCompletion(try assembler.branchPlaceholder());

            try assembler.patchConditionBranch(not_number, assembler.position());
            try assembler.movImmediate64(10, Value.boolVal(false).rawBits());
            try assembler.compareRegister64(9, 10);
            const is_false = try assembler.branchConditionPlaceholder(.eq);
            try assembler.movImmediate64(10, Value.boolVal(true).rawBits());
            try assembler.compareRegister64(9, 10);
            const is_true = try assembler.branchConditionPlaceholder(.eq);
            try assembler.movImmediate64(10, Value.undef().rawBits());
            try assembler.compareRegister64(9, 10);
            const is_undef = try assembler.branchConditionPlaceholder(.eq);
            try assembler.movImmediate64(10, Value.nul().rawBits());
            try assembler.compareRegister64(9, 10);
            try direct.addFallback(try assembler.branchConditionPlaceholder(.ne), false);

            const emit_true = assembler.position();
            try assembler.patchConditionBranch(num_zero, emit_true);
            try assembler.patchConditionBranch(num_nan, emit_true);
            try assembler.patchConditionBranch(is_false, emit_true);
            try assembler.patchConditionBranch(is_undef, emit_true);
            try assembler.movImmediate64(9, Value.boolVal(true).rawBits());
            try assembler.store64(9, 21, try slotOffset(operation.destination));
            try direct.addCompletion(try assembler.branchPlaceholder());

            try assembler.patchConditionBranch(is_true, assembler.position());
            try assembler.movImmediate64(9, Value.boolVal(false).rawBits());
            try assembler.store64(9, 21, try slotOffset(operation.destination));
            try direct.addCompletion(try assembler.branchPlaceholder());
            return direct;
        },
        else => return null,
    }
}

fn emitDirectBitwiseBinary(
    assembler: *aarch64.Assembler,
    operation: Operation,
    descriptor: jit.NativeOperationDescriptor,
) !?DirectRuntimeAccess {
    if (descriptor.input_count != 2) return null;
    const op: bc.Op = @fromBackingInt(@intCast(descriptor.bytecode_op));
    switch (op) {
        .bit_and, .bit_or, .bit_xor, .shl, .shr, .ushr => {},
        else => return null,
    }

    var direct = DirectRuntimeAccess{};
    try emitExactInt32Operand(assembler, &direct, descriptor.first_input, 9, 16, 0);
    try emitExactInt32Operand(assembler, &direct, descriptor.first_input + 1, 10, 16, 1);
    switch (op) {
        .bit_and => {
            try assembler.andRegister32(9, 9, 10);
            try assembler.convertSigned32ToFloat64(0, 9);
        },
        .bit_or => {
            try assembler.orRegister32(9, 9, 10);
            try assembler.convertSigned32ToFloat64(0, 9);
        },
        .bit_xor => {
            try assembler.eorRegister32(9, 9, 10);
            try assembler.convertSigned32ToFloat64(0, 9);
        },
        .shl => {
            try assembler.lslRegister32(9, 9, 10);
            try assembler.convertSigned32ToFloat64(0, 9);
        },
        .shr => {
            try assembler.asrRegister32(9, 9, 10);
            try assembler.convertSigned32ToFloat64(0, 9);
        },
        .ushr => {
            try assembler.lsrRegister32(9, 9, 10);
            try assembler.convertUnsigned32ToFloat64(0, 9);
        },
        else => unreachable,
    }
    try assembler.storeFloat64(0, 21, try slotOffset(operation.destination));
    try direct.addCompletion(try assembler.branchPlaceholder());
    return direct;
}

fn emitDenseArrayWriteBarrier(
    assembler: *aarch64.Assembler,
    direct: *DirectRuntimeAccess,
    object_input: u16,
    value_input: u16,
) !void {
    try assembler.load64(17, 19, frameOffset("property_write_barrier"));
    try assembler.compareImmediate64(17, 0);
    try direct.addFallback(try assembler.branchConditionPlaceholder(.eq), false);

    // Elide the C write-barrier call when storing an unboxed IEEE-754 Number.
    try assembler.load64(1, 21, try slotOffset(value_input));
    try assembler.movImmediate64(2, Value.number_box_mask);
    try assembler.andRegister64(1, 1, 2);
    try assembler.compareRegister64(1, 2);
    const skip_dense_barrier = try assembler.branchConditionPlaceholder(.ne);

    try assembler.pushPair(16, 17);
    try assembler.pushPair(9, 10);
    try assembler.pushPair(11, 0);
    try assembler.load64(0, 21, try slotOffset(object_input));
    try assembler.load64(1, 21, try slotOffset(value_input));
    try assembler.branchLinkRegister(17);
    try assembler.popPair(11, 0);
    try assembler.popPair(9, 10);
    try assembler.popPair(16, 17);
    try assembler.patchConditionBranch(skip_dense_barrier, assembler.position());
}

const DenseAppendResult = enum { target, value, length };

fn emitDenseArrayAppendSemanticGuard(
    assembler: *aarch64.Assembler,
    direct: *DirectRuntimeAccess,
    object_input: u16,
    callee_input: ?u16,
    value_count: u16,
) !void {
    try assembler.load64(17, 19, frameOffset("array_append_guard"));
    try assembler.compareImmediate64(17, 0);
    try direct.addFallback(try assembler.branchConditionPlaceholder(.eq), false);
    // Prove the barrier exists before the semantic guard records a direct hit.
    try assembler.load64(11, 19, frameOffset("property_write_barrier"));
    try assembler.compareImmediate64(11, 0);
    try direct.addFallback(try assembler.branchConditionPlaceholder(.eq), false);

    try assembler.pushPair(16, 17);
    try assembler.pushPair(9, 10);
    try assembler.load64(0, 19, frameOffset("runtime_context"));
    try assembler.load64(1, 21, try slotOffset(object_input));
    if (callee_input) |input| {
        try assembler.load64(2, 21, try slotOffset(input));
    } else {
        try assembler.movImmediate64(2, Value.undef().rawBits());
    }
    try assembler.movImmediate64(3, value_count);
    try assembler.branchLinkRegister(17);
    try assembler.popPair(9, 10);
    try assembler.popPair(16, 17);
    try assembler.zeroExtend8(0, 0);
    try direct.addFallback(try assembler.branchZero32Placeholder(0), true);
}

fn emitDenseArrayAppendValues(
    assembler: *aarch64.Assembler,
    direct: *DirectRuntimeAccess,
    operation: Operation,
    object_input: u16,
    value_first: u16,
    value_count: u16,
    result_kind: DenseAppendResult,
) !void {
    for (0..value_count) |index|
        try emitDenseArrayWriteBarrier(assembler, direct, object_input, value_first + @as(u16, @intCast(index)));

    for (0..value_count) |index| {
        const offset = std.math.cast(u12, index) orelse return error.UnsupportedChunk;
        if (offset == 0)
            try assembler.moveRegister64(0, 16)
        else
            try assembler.addImmediate64(0, 16, offset);
        try emitDenseArrayElementAddress(assembler, 0);
        try assembler.load64(17, 21, try slotOffset(value_first + @as(u16, @intCast(index))));
        try assembler.store64(17, 11, 0);
    }

    if (value_count != 0) {
        try assembler.addImmediate64(16, 16, std.math.cast(u12, value_count) orelse return error.UnsupportedChunk);
        try assembler.store64(16, 10, try objectElementsByteOffset("len"));
        try assembler.addImmediate64(11, 9, try objectByteOffset("indexed_own_seen"));
        try assembler.movImmediate32(17, 1);
        try assembler.storeRelease8(17, 11);
    }
    switch (result_kind) {
        .target => try assembler.load64(17, 21, try slotOffset(object_input)),
        .value => try assembler.load64(17, 21, try slotOffset(value_first)),
        .length => {
            try assembler.convertUnsigned64ToFloat64(0, 16);
            try assembler.moveRegisterFromFloat64(17, 0);
        },
    }
    try assembler.store64(17, 21, try slotOffset(operation.destination));
    try direct.addCompletion(try assembler.branchPlaceholder());
}

fn emitDenseArrayAppendMutation(
    assembler: *aarch64.Assembler,
    direct: *DirectRuntimeAccess,
    operation: Operation,
    object_input: u16,
    value_input: u16,
    callee_input: ?u16,
    result_kind: DenseAppendResult,
) !void {
    try emitDenseArrayAppendSemanticGuard(assembler, direct, object_input, callee_input, 1);
    try emitDenseArrayAppendValues(assembler, direct, operation, object_input, value_input, 1, result_kind);
}

fn emitDirectDenseArrayWrite(
    assembler: *aarch64.Assembler,
    operation: Operation,
    descriptor: jit.NativeOperationDescriptor,
) !?DirectRuntimeAccess {
    if (descriptor.bytecode_op != @backingInt(bc.Op.set_index) or descriptor.input_count != 3)
        return null;
    var direct = DirectRuntimeAccess{};
    try emitDirectDenseArrayGuards(assembler, &direct, descriptor, descriptor.first_input, true);
    try assembler.load64(16, 10, try objectElementsByteOffset("len"));
    try assembler.compareRegister64(0, 16);
    const existing = try assembler.branchConditionPlaceholder(.lo);
    try direct.addFallback(try assembler.branchConditionPlaceholder(.ne), false);
    try assembler.load64(11, 10, try objectElementsByteOffset("capacity"));
    try assembler.compareRegister64(16, 11);
    try direct.addFallback(try assembler.branchConditionPlaceholder(.hs), false);
    try emitDenseArrayAppendMutation(
        assembler,
        &direct,
        operation,
        descriptor.first_input,
        descriptor.first_input + 2,
        null,
        .value,
    );

    try assembler.patchConditionBranch(existing, assembler.position());
    try emitDenseArrayWriteBarrier(assembler, &direct, descriptor.first_input, descriptor.first_input + 2);
    try emitDenseArrayElementAddress(assembler, 0);
    try assembler.load64(10, 21, try slotOffset(descriptor.first_input + 2));
    try assembler.store64(10, 11, 0);
    try assembler.store64(10, 21, try slotOffset(operation.destination));
    try direct.addCompletion(try assembler.branchPlaceholder());
    return direct;
}

fn emitDirectDenseArrayAppend(
    assembler: *aarch64.Assembler,
    operation: Operation,
    descriptor: jit.NativeOperationDescriptor,
) !?DirectRuntimeAccess {
    if (descriptor.bytecode_op != @backingInt(bc.Op.array_append) or descriptor.input_count != 2)
        return null;
    var direct = DirectRuntimeAccess{};
    try emitDirectDenseArrayGuards(assembler, &direct, descriptor, descriptor.first_input, false);
    try assembler.load64(16, 10, try objectElementsByteOffset("len"));
    try assembler.load64(11, 10, try objectElementsByteOffset("capacity"));
    try assembler.compareRegister64(16, 11);
    try direct.addFallback(try assembler.branchConditionPlaceholder(.hs), false);
    try emitDenseArrayAppendMutation(
        assembler,
        &direct,
        operation,
        descriptor.first_input,
        descriptor.first_input + 1,
        null,
        .target,
    );
    return direct;
}

fn emitDirectDenseArrayPush(
    assembler: *aarch64.Assembler,
    returns: *aarch64.ReturnBranches,
    operation: Operation,
    descriptor: jit.NativeOperationDescriptor,
) !?DirectRuntimeAccess {
    if (descriptor.bytecode_op != @backingInt(bc.Op.call_with_this) or descriptor.input_count < 2)
        return null;
    const receiver_input = descriptor.first_input + 1;
    const value_count = descriptor.input_count - 2;
    var direct = DirectRuntimeAccess{};
    try emitDirectDenseArrayGuards(assembler, &direct, descriptor, receiver_input, false);
    try emitDenseArrayAppendSemanticGuard(
        assembler,
        &direct,
        receiver_input,
        descriptor.first_input,
        value_count,
    );
    // x16 is the dense-length temporary `emitDenseArrayAppendValues` consumes
    // and stores back. It is not a persistent register: x23 carries
    // `steps_until_budget` for the whole function, and loading the length
    // there both destroyed the budget and left x16 stale, so the append
    // published a garbage `len`.
    try assembler.load64(16, 10, try objectElementsByteOffset("len"));
    try assembler.addImmediate64(0, 16, std.math.cast(u12, value_count) orelse return error.UnsupportedChunk);
    try assembler.movImmediate64(11, std.math.maxInt(u32));
    try assembler.compareRegister64(0, 11);
    try direct.addFallback(try assembler.branchConditionPlaceholder(.hi), false);

    var needs_narrow: ?usize = null;
    if (value_count <= jit.native_direct_append_limit) {
        try assembler.load64(11, 10, try objectElementsByteOffset("capacity"));
        try assembler.compareRegister64(0, 11);
        needs_narrow = try assembler.branchConditionPlaceholder(.hi);
        try emitDenseArrayAppendValues(
            assembler,
            &direct,
            operation,
            receiver_input,
            descriptor.first_input + 2,
            value_count,
            .length,
        );
    }

    if (needs_narrow) |branch| try assembler.patchConditionBranch(branch, assembler.position());
    try assembler.load64(17, 19, frameOffset("array_push_grow"));
    try assembler.compareImmediate64(17, 0);
    try direct.addFallback(try assembler.branchConditionPlaceholder(.eq), false);
    try assembler.moveRegister64(0, 19);
    try assembler.movImmediate32(1, @intCast(operation.immediate));
    try assembler.branchLinkRegister(17);

    // Route `.fallback` from `array_push_grow` back to canonical `frame.operation` (#181).
    try assembler.compareImmediate64(0, @backingInt(jit.NativeOperationStatus.fallback));
    try direct.addFallback(try assembler.branchConditionPlaceholder(.eq), false);

    _ = returns;
    try direct.addStatus(try assembler.branchPlaceholder());
    return direct;
}

fn emitDirectNativeBuiltinCall(
    assembler: *aarch64.Assembler,
    operation: Operation,
    descriptor: jit.NativeOperationDescriptor,
) !?DirectRuntimeAccess {
    if (descriptor.bytecode_op != @backingInt(bc.Op.call_with_this) or descriptor.input_count < 2)
        return null;
    const link_offset = std.math.add(
        usize,
        std.math.mul(usize, operation.immediate, @sizeOf(jit.NativeCallLink)) catch
            return error.UnsupportedChunk,
        @offsetOf(jit.NativeCallLink, "native_target"),
    ) catch return error.UnsupportedChunk;

    var direct = DirectRuntimeAccess{};
    try assembler.load64(10, 19, frameOffset("ic_seqlock_enabled"));
    try assembler.loadAcquire8(10, 10);
    try direct.addFallback(try assembler.branchNotZero32Placeholder(10), true);
    try assembler.load64(17, 19, frameOffset("call_links"));
    try direct.addFallback(try assembler.branchZero64Placeholder(17), true);
    try assembler.movImmediate64(10, link_offset);
    try assembler.addRegister64(17, 17, 10);
    try assembler.loadAcquire64(10, 17);
    try direct.addFallback(try assembler.branchZero64Placeholder(10), true);
    try assembler.load64(17, 19, frameOffset("native_builtin_call"));
    try direct.addFallback(try assembler.branchZero64Placeholder(17), true);

    try assembler.moveRegister64(0, 19);
    try assembler.movImmediate32(1, @intCast(operation.immediate));
    try assembler.branchLinkRegister(17);

    try assembler.compareImmediate64(0, @backingInt(jit.NativeOperationStatus.fallback));
    try direct.addFallback(try assembler.branchConditionPlaceholder(.eq), false);
    try direct.addStatus(try assembler.branchPlaceholder());
    return direct;
}

fn emitDirectNumericDataAccess(
    assembler: *aarch64.Assembler,
    operation: Operation,
    descriptor: jit.NativeOperationDescriptor,
) !?DirectRuntimeAccess {
    const op: bc.Op = @fromBackingInt(@intCast(descriptor.bytecode_op));
    if (op != .get_prop and op != .get_index and op != .load_binding_ref and op != .load_local and op != .load_local_mapped and op != .load_local_lexical and op != .store_local and op != .store_local_mapped and op != .store_local_lexical and op != .load_upval and op != .load_upval_mapped and op != .load_upval_lexical and
        op != .store_upval and op != .store_upval_mapped and op != .store_upval_lexical) return null;
    var direct = DirectRuntimeAccess{};
    try assembler.load64(17, 19, frameOffset("numeric_data_access"));
    try direct.addFallback(try assembler.branchZero64Placeholder(17), true);
    // Unlike the pure leaf fast paths, this is a call into the runtime, and
    // the callback refuses an operation whose origin and deopt index are not
    // the ones the frame has published. The fallback's own publication comes
    // too late for it: without these stores every access missed, so a loop
    // reading a captured binding left native code on its first iteration and
    // never reached its backedge safepoint poll (#1136).
    try assembler.movImmediate64(9, descriptor.origin);
    try assembler.store64(9, 19, frameOffset("exit_ip"));
    try assembler.movImmediate64(9, descriptor.deopt_index);
    try assembler.store64(9, 19, frameOffset("deopt_index"));
    try assembler.moveRegister64(0, 19);
    try assembler.movImmediate32(1, @intCast(operation.immediate));
    try assembler.branchLinkRegister(17);
    try assembler.zeroExtend8(0, 0);
    try assembler.compareImmediate64(0, 0);
    try direct.addFallback(try assembler.branchConditionPlaceholder(.eq), false);
    try assembler.load64(9, 19, frameOffset("operation_value_bits"));
    try assembler.store64(9, 21, try slotOffset(operation.destination));
    try direct.addCompletion(try assembler.branchPlaceholder());
    return direct;
}

fn emitRuntimeResult(
    assembler: *aarch64.Assembler,
    program: *const Program,
    operation: Operation,
) !void {
    if (operation.immediate >= program.native_operations.len or operation.lhs >= 4)
        return error.UnsupportedChunk;
    const descriptor = program.native_operations[operation.immediate];
    if (descriptor.result_count <= operation.lhs or descriptor.result_count > 4)
        return error.UnsupportedChunk;
    const offset = @offsetOf(jit.NativeFrame, "operation_result_bits") +
        @as(usize, operation.lhs) * @sizeOf(u64);
    try assembler.load64(9, 19, std.math.cast(u15, offset) orelse return error.UnsupportedChunk);
    try assembler.store64(9, 21, try slotOffset(operation.destination));
}

fn emitRuntimeOperation(
    assembler: *aarch64.Assembler,
    returns: *aarch64.ReturnBranches,
    program: *const Program,
    operation: Operation,
    unlowered_runtime_ops: *u32,
) !void {
    if (operation.immediate >= program.native_operations.len) return error.UnsupportedChunk;
    const descriptor = program.native_operations[operation.immediate];
    if (descriptor.first_input != operation.lhs or descriptor.step_delta == 0 or
        (descriptor.exceptional_target != jit.NativeOperationDescriptor.none and
            descriptor.exceptional_target >= program.native_exceptional_targets.len))
        return error.UnsupportedChunk;

    // The pre-effect map exposes result storage during callback reentry.
    // Publish undefined before installing it, so first entry and failed effects
    // cannot expose uninitialized or stale transport words to the collector.
    const numeric_result = descriptor.flags & jit.NativeOperationDescriptor.numeric_result != 0;
    if (numeric_result) {
        const fast = (try emitDirectGlobalBindingRead(assembler, program, operation, descriptor)) orelse
            (try emitDirectNamedPropertyRead(assembler, program, operation, descriptor)) orelse
            (try emitDirectStringOrDenseArrayLengthRead(assembler, program, operation, descriptor)) orelse
            (try emitDirectDenseArrayRead(assembler, operation, descriptor)) orelse
            (try emitDirectNumberUnary(assembler, operation, descriptor)) orelse
            try emitDirectBitwiseBinary(assembler, operation, descriptor);
        const synchronized_position = assembler.position();
        const synchronized = try emitDirectNumericDataAccess(assembler, operation, descriptor);
        var direct: DirectRuntimeAccess = undefined;
        if (synchronized) |guarded| {
            direct = guarded;
            if (fast) |specialized| {
                // Fast-path misses, including shared-mode guards, continue to
                // the synchronized canonical snapshot before deoptimizing.
                try specialized.patchFallbacks(assembler, synchronized_position);
                for (specialized.completions[0..specialized.completion_count]) |branch| try direct.addCompletion(branch);
            }
        } else direct = fast orelse return error.UnsupportedChunk;
        try direct.patchCompletions(assembler, assembler.position());
        const guaranteed_number = switch (@as(bc.Op, @fromBackingInt(@intCast(descriptor.bytecode_op)))) {
            .to_numeric, .pos, .inc, .dec, .neg, .bit_not, .bit_and, .bit_or, .bit_xor, .shl, .shr, .ushr => true,
            else => false,
        };
        if (!guaranteed_number) {
            try assembler.load64(9, 21, try slotOffset(operation.destination));
            try assembler.movImmediate64(10, Value.number_box_mask);
            try assembler.andRegister64(9, 9, 10);
            try assembler.compareRegister64(9, 10);
            try direct.addFallback(try assembler.branchConditionPlaceholder(.eq), false);
        }
        try emitStepIncrement(
            assembler,
            std.math.cast(u12, descriptor.step_delta) orelse return error.UnsupportedChunk,
        );
        const completed = try assembler.branchPlaceholder();
        const fallback = assembler.position();
        try direct.patchFallbacks(assembler, fallback);
        // Sink side-exit metadata writes off the fast path.
        try assembler.movImmediate64(9, descriptor.origin);
        try assembler.store64(9, 19, frameOffset("exit_ip"));
        try assembler.movImmediate64(9, descriptor.deopt_index);
        try assembler.store64(9, 19, frameOffset("deopt_index"));
        try assembler.movImmediate64(9, operation.immediate);
        try assembler.store64(9, 19, frameOffset("operation_detail"));
        try assembler.movImmediate32(0, @backingInt(jit.ExitStatus.side_exit));
        try emitReturn(assembler, returns);
        try assembler.patchBranch(completed, assembler.position());
        return;
    }
    try emitStepIncrement(
        assembler,
        std.math.cast(u12, descriptor.step_delta) orelse return error.UnsupportedChunk,
    );

    // Pure leaf inline fast paths never invoke C callbacks or GC, so they can
    // run before publishing NativeFrame exit/deopt/continuation metadata.
    var direct_runtime_access = (try emitDirectGlobalBindingRead(assembler, program, operation, descriptor)) orelse
        (try emitDirectNamedPropertyRead(assembler, program, operation, descriptor)) orelse
        (try emitDirectStringOrDenseArrayLengthRead(assembler, program, operation, descriptor)) orelse
        (try emitDirectDenseArrayRead(assembler, operation, descriptor)) orelse
        (try emitDirectNumberUnary(assembler, operation, descriptor)) orelse
        try emitDirectBitwiseBinary(assembler, operation, descriptor);
    const pure_leaf_fast_path = direct_runtime_access != null;
    if (pure_leaf_fast_path) {
        try direct_runtime_access.?.patchFallbacks(assembler, assembler.position());
    }

    if (descriptor.result_count > 1) {
        if (descriptor.result_count > 4) return error.UnsupportedChunk;
        try assembler.movImmediate64(9, Value.undef().rawBits());
        for (0..descriptor.result_count) |ordinal|
            try assembler.store64(9, 19, std.math.cast(u15, @offsetOf(jit.NativeFrame, "operation_result_bits") + ordinal * @sizeOf(u64)) orelse return error.UnsupportedChunk);
    }
    try assembler.movImmediate64(9, descriptor.origin);
    try assembler.store64(9, 19, frameOffset("exit_ip"));
    try assembler.movImmediate64(9, descriptor.deopt_index);
    try assembler.store64(9, 19, frameOffset("deopt_index"));
    try assembler.movImmediate64(9, operation.immediate);
    try assembler.store64(9, 19, frameOffset("operation_detail"));

    if (descriptor.continuation_deopt_index != jit.NativeOperationDescriptor.none) {
        try assembler.load64(9, 19, frameOffset("steps"));
        try assembler.load64(10, 9, 0);
        try assembler.store64(10, 19, frameOffset("operation_entry_steps"));
    }

    var secondary_runtime_access: ?DirectRuntimeAccess = null;
    if (!pure_leaf_fast_path) {
        direct_runtime_access = (try emitDirectNamedPropertyWrite(assembler, program, operation, descriptor)) orelse
            (try emitDirectDenseArrayWrite(assembler, operation, descriptor)) orelse
            try emitDirectDenseArrayAppend(assembler, operation, descriptor);
        if (direct_runtime_access == null) {
            direct_runtime_access = try emitDirectDenseArrayPush(assembler, returns, operation, descriptor);
            if (direct_runtime_access != null) {
                const secondary_position = assembler.position();
                try direct_runtime_access.?.patchFallbacks(assembler, secondary_position);
                secondary_runtime_access = try emitDirectNativeBuiltinCall(assembler, operation, descriptor);
            } else {
                direct_runtime_access = try emitDirectNativeBuiltinCall(assembler, operation, descriptor);
            }
        }
    }
    if (direct_runtime_access == null and secondary_runtime_access == null) {
        unlowered_runtime_ops.* +|= 1;
    }
    const callback_position = assembler.position();
    if (secondary_runtime_access) |direct|
        try direct.patchFallbacks(assembler, callback_position)
    else if (!pure_leaf_fast_path)
        if (direct_runtime_access) |direct|
            try direct.patchFallbacks(assembler, callback_position);

    try assembler.load64(17, 19, frameOffset("operation"));
    const absent = try assembler.branchZero64Placeholder(17);
    try assembler.moveRegister64(0, 19);
    try assembler.movImmediate32(1, @intCast(operation.immediate));
    try assembler.branchLinkRegister(17);

    const status_position = assembler.position();
    if (secondary_runtime_access) |direct| try direct.patchStatuses(assembler, status_position);
    if (direct_runtime_access) |direct| try direct.patchStatuses(assembler, status_position);

    try assembler.compareImmediate64(0, @backingInt(jit.NativeOperationStatus.value));
    const non_value = try assembler.branchConditionPlaceholder(.ne);
    if (descriptor.result_count != 0) {
        const result_offset = if (descriptor.result_count == 1)
            frameOffset("operation_value_bits")
        else
            std.math.cast(u15, @offsetOf(jit.NativeFrame, "operation_result_bits")) orelse return error.UnsupportedChunk;
        try assembler.load64(9, 19, result_offset);
        try assembler.store64(9, 21, try slotOffset(operation.destination));
    }
    if (descriptor.result_count <= 1 and
        (descriptor.bytecode_op != @backingInt(bc.Op.load_binding_ref) or descriptor.operand_b & bc.binding_ref_load_with_base == 0))
    {
        try emitContinuationCheckpoint(assembler, returns, program, operation, descriptor);
    }
    const done = try assembler.branchPlaceholder();

    try assembler.patchConditionBranch(non_value, assembler.position());
    try assembler.compareImmediate64(0, @backingInt(jit.NativeOperationStatus.catchable_exception));
    const not_throw = try assembler.branchConditionPlaceholder(.ne);

    if (descriptor.exception_cleanup_operation != jit.NativeOperationDescriptor.none) {
        const cleanup_index = descriptor.exception_cleanup_operation;
        if (cleanup_index >= program.native_operations.len or
            descriptor.exception_cleanup_deopt_index >= program.deopt_points.len)
            return error.UnsupportedChunk;
        const cleanup = program.native_operations[cleanup_index];
        if (cleanup.bytecode_op != @backingInt(bc.Op.enum_end_completion) or cleanup.input_count != 5 or
            cleanup.result_count != 0 or cleanup.first_input > program.scratch_slots or
            5 > program.scratch_slots - cleanup.first_input or cleanup.step_delta == 0)
            return error.UnsupportedChunk;

        // enum_next has already captured the thrown value in operation_value_bits.
        // The cleanup operation itself is value-only; the following side exit
        // reconstructs [error, Completion.throw] at end_finally.
        try assembler.movImmediate64(9, cleanup.origin);
        try assembler.store64(9, 19, frameOffset("exit_ip"));
        try assembler.movImmediate64(9, cleanup.deopt_index);
        try assembler.store64(9, 19, frameOffset("deopt_index"));
        try assembler.movImmediate64(9, cleanup_index);
        try assembler.store64(9, 19, frameOffset("operation_detail"));
        for (0..3) |enum_slot| {
            const src_slot = std.math.add(u16, descriptor.first_input, @intCast(enum_slot)) catch return error.UnsupportedChunk;
            const dst_slot = std.math.add(u16, cleanup.first_input, @intCast(enum_slot)) catch return error.UnsupportedChunk;
            if (src_slot != dst_slot) {
                try assembler.load64(9, 21, try slotOffset(src_slot));
                try assembler.store64(9, 21, try slotOffset(dst_slot));
            }
        }
        const cleanup_value_slot = std.math.add(u16, cleanup.first_input, 3) catch return error.UnsupportedChunk;
        const cleanup_kind_slot = std.math.add(u16, cleanup.first_input, 4) catch return error.UnsupportedChunk;
        try assembler.load64(9, 19, frameOffset("operation_value_bits"));
        try assembler.store64(9, 21, try slotOffset(cleanup_value_slot));
        try assembler.movImmediate64(9, Value.num(1).rawBits());
        try assembler.store64(9, 21, try slotOffset(cleanup_kind_slot));
        // x17 is caller-saved: the operation call above is free to clobber
        // it (and the dynamic linker's stubs do), so the cleanup call needs
        // its own load. Reusing the stale register branched to whatever the
        // first callee left there.
        try assembler.load64(17, 19, frameOffset("operation"));
        const cleanup_absent = try assembler.branchZero64Placeholder(17);
        try assembler.moveRegister64(0, 19);
        try assembler.movImmediate32(1, cleanup_index);
        try assembler.branchLinkRegister(17);
        try assembler.compareImmediate64(0, @backingInt(jit.NativeOperationStatus.value));
        const cleanup_not_value = try assembler.branchConditionPlaceholder(.ne);
        try emitStepIncrement(assembler, std.math.cast(u12, cleanup.step_delta) orelse return error.UnsupportedChunk);
        try assembler.movImmediate64(9, descriptor.exception_cleanup_exit_ip);
        try assembler.store64(9, 19, frameOffset("exit_ip"));
        try assembler.movImmediate64(9, descriptor.exception_cleanup_deopt_index);
        try assembler.store64(9, 19, frameOffset("deopt_index"));
        try assembler.movImmediate64(9, cleanup_index);
        try assembler.store64(9, 19, frameOffset("operation_detail"));
        try assembler.movImmediate32(0, @backingInt(jit.ExitStatus.side_exit));
        try emitReturn(assembler, returns);
        const cleanup_trap = assembler.position();
        try assembler.patchCompareBranch(cleanup_absent, cleanup_trap);
        try assembler.patchConditionBranch(cleanup_not_value, cleanup_trap);
        try assembler.movImmediate32(0, @backingInt(jit.ExitStatus.operation_trap));
        try emitReturn(assembler, returns);
    }

    try assembler.movImmediate32(
        0,
        @intCast(@backingInt(if (descriptor.exceptional_target == jit.NativeOperationDescriptor.none)
            jit.ExitStatus.throw
        else
            jit.ExitStatus.operation_exception)),
    );
    try emitReturn(assembler, returns);

    try assembler.patchConditionBranch(not_throw, assembler.position());
    try assembler.compareImmediate64(0, @backingInt(jit.NativeOperationStatus.invalidated));
    const trap = try assembler.branchConditionPlaceholder(.ne);
    try assembler.movImmediate32(0, @backingInt(jit.ExitStatus.invalidated));
    try emitReturn(assembler, returns);

    try assembler.patchConditionBranch(trap, assembler.position());
    try assembler.compareImmediate64(0, @backingInt(jit.NativeOperationStatus.out_of_memory));
    const operation_trap = try assembler.branchConditionPlaceholder(.ne);
    try assembler.movImmediate32(0, @backingInt(jit.ExitStatus.stop));
    try emitReturn(assembler, returns);
    const trap_position = assembler.position();
    try assembler.patchCompareBranch(absent, trap_position);
    try assembler.patchConditionBranch(operation_trap, trap_position);
    try assembler.movImmediate32(0, @backingInt(jit.ExitStatus.operation_trap));
    try emitReturn(assembler, returns);
    const completion_position = assembler.position();
    try assembler.patchBranch(done, completion_position);
    if (direct_runtime_access) |direct| try direct.patchCompletions(assembler, completion_position);
    if (secondary_runtime_access) |direct| try direct.patchCompletions(assembler, completion_position);
}

fn emitContinuationCheckpoint(
    assembler: *aarch64.Assembler,
    returns: *aarch64.ReturnBranches,
    program: *const Program,
    operation: Operation,
    descriptor: jit.NativeOperationDescriptor,
) !void {
    if (descriptor.continuation_deopt_index == jit.NativeOperationDescriptor.none) return;
    if (descriptor.continuation_deopt_index >= program.deopt_points.len) return error.UnsupportedChunk;
    const point = program.deopt_points[descriptor.continuation_deopt_index];
    try assembler.load64(9, 19, frameOffset("steps"));
    try assembler.load64(10, 9, 0);
    try assembler.load64(11, 19, frameOffset("operation_entry_steps"));
    try assembler.compareRegister64(10, 11);
    const unchanged = try assembler.branchConditionPlaceholder(.eq);
    try assembler.movImmediate64(9, descriptor.continuation_deopt_index);
    try assembler.store64(9, 19, frameOffset("deopt_index"));
    try assembler.movImmediate64(9, point.exit_ip);
    try assembler.store64(9, 19, frameOffset("exit_ip"));
    try assembler.load64(17, 19, frameOffset("continuation_checkpoint"));
    try assembler.compareImmediate64(17, 0);
    const absent = try assembler.branchConditionPlaceholder(.eq);
    try assembler.moveRegister64(0, 19);
    try assembler.movImmediate32(1, @intCast(operation.immediate));
    try assembler.branchLinkRegister(17);
    try assembler.zeroExtend8(0, 0);
    try assembler.compareImmediate64(0, 0);
    const resume_branch = try assembler.branchConditionPlaceholder(.eq);
    if (program.osr != null) {
        // `nativeContinuationCheckpoint` already added `block_prefix_steps`
        // back with saturating arithmetic so unlimited step budgets
        // (`maxInt(u64)`) cannot wrap.
        try assembler.load64(22, 19, frameOffset("steps_until_checkpoint"));
        try assembler.load64(23, 19, frameOffset("steps_until_budget"));
    }
    const done = try assembler.branchPlaceholder();
    try assembler.patchConditionBranch(resume_branch, assembler.position());
    try assembler.movImmediate32(0, @backingInt(jit.ExitStatus.side_exit));
    try emitReturn(assembler, returns);
    try assembler.patchConditionBranch(absent, assembler.position());
    try assembler.movImmediate32(0, @backingInt(jit.ExitStatus.operation_trap));
    try emitReturn(assembler, returns);
    try assembler.patchBranch(done, assembler.position());
    try assembler.patchConditionBranch(unchanged, assembler.position());
}

fn emitStepIncrement(assembler: *aarch64.Assembler, steps: u12) !void {
    try assembler.load64(9, 19, frameOffset("steps"));
    try assembler.load64(10, 9, 0);
    try assembler.addImmediate64(10, 10, steps);
    try assembler.store64(10, 9, 0);
}

fn emitInvalidationPoll(assembler: *aarch64.Assembler, returns: *aarch64.ReturnBranches) !void {
    try assembler.load64(9, 19, frameOffset("invalidation_generation"));
    try assembler.compareImmediate64(9, 0);
    const no_owner = try assembler.branchConditionPlaceholder(.eq);
    try assembler.loadAcquire64(10, 9);
    try assembler.load64(11, 19, frameOffset("expected_invalidation_generation"));
    try assembler.compareRegister64(10, 11);
    const current = try assembler.branchConditionPlaceholder(.eq);
    try assembler.movImmediate32(0, @backingInt(jit.ExitStatus.invalidated));
    try emitReturn(assembler, returns);
    try assembler.patchConditionBranch(no_owner, assembler.position());
    try assembler.patchConditionBranch(current, assembler.position());
}

fn emitFarConditionBranchPlaceholder(assembler: *aarch64.Assembler, condition: aarch64.Condition) !usize {
    const skip = try assembler.branchConditionPlaceholder(condition.inverted());
    const jump = try assembler.branchPlaceholder();
    try assembler.patchConditionBranch(skip, assembler.position());
    return jump;
}

fn emitInvalidationSideExitPoll(assembler: *aarch64.Assembler) !usize {
    try assembler.load64(9, 19, frameOffset("invalidation_generation"));
    try assembler.compareImmediate64(9, 0);
    const no_owner = try assembler.branchConditionPlaceholder(.eq);
    try assembler.loadAcquire64(10, 9);
    try assembler.load64(11, 19, frameOffset("expected_invalidation_generation"));
    try assembler.compareRegister64(10, 11);
    const invalidated = try emitFarConditionBranchPlaceholder(assembler, .ne);
    try assembler.patchConditionBranch(no_owner, assembler.position());
    return invalidated;
}

fn emitMovingSafepointPoll(assembler: *aarch64.Assembler, deopt_index: u16, exit_ip: u32) !void {
    try assembler.subtractImmediateSetFlags64(24, 24, 1);
    const not_due = try assembler.branchConditionPlaceholder(.ne);
    try assembler.movImmediate32(24, moving_safepoint_backedge_interval);
    try assembler.load64(17, 19, frameOffset("moving_safepoint"));
    try assembler.compareImmediate64(17, 0);
    const absent = try assembler.branchConditionPlaceholder(.eq);

    // Publish the exact loop-header state before entering Zig. All generated
    // temporaries are dead here; the callback may rewrite selected frame and
    // scratch words in place, after which the next iteration reloads them.
    try assembler.movImmediate64(9, exit_ip);
    try assembler.store64(9, 19, frameOffset("exit_ip"));
    try assembler.movImmediate64(9, deopt_index);
    try assembler.store64(9, 19, frameOffset("deopt_index"));
    try assembler.moveRegister64(0, 19);
    try assembler.branchLinkRegister(17);

    const done = assembler.position();
    try assembler.patchConditionBranch(absent, done);
    try assembler.patchConditionBranch(not_due, done);
}

fn emitBackedgeObserver(assembler: *aarch64.Assembler) !void {
    try assembler.load64(17, 19, frameOffset("loop_backedge_observer"));
    const absent = try assembler.branchZero64Placeholder(17);
    try assembler.movImmediate32(9, 1);
    try assembler.storeRelease64(9, 17);
    try assembler.patchCompareBranch(absent, assembler.position());
}

fn emitSideExit(
    assembler: *aarch64.Assembler,
    returns: *aarch64.ReturnBranches,
    deopt_index: u16,
    exit_ip: u32,
) !void {
    try assembler.movImmediate64(9, exit_ip);
    try assembler.store64(9, 19, frameOffset("exit_ip"));
    try assembler.movImmediate64(9, deopt_index);
    try assembler.store64(9, 19, frameOffset("deopt_index"));
    try assembler.movImmediate32(0, @backingInt(jit.ExitStatus.side_exit));
    try emitReturn(assembler, returns);
}

fn emitFinallyDispatch(
    assembler: *aarch64.Assembler,
    returns: *aarch64.ReturnBranches,
    program: *const Program,
    dispatch: FinallyDispatch,
) !void {
    if (dispatch.deopt_index >= program.deopt_points.len or
        program.deopt_points[dispatch.deopt_index].kind != .finally_dispatch)
        return error.UnsupportedChunk;
    const point = program.deopt_points[dispatch.deopt_index];
    try assembler.movImmediate64(9, point.exit_ip);
    try assembler.store64(9, 19, frameOffset("exit_ip"));
    try assembler.movImmediate64(9, dispatch.deopt_index);
    try assembler.store64(9, 19, frameOffset("deopt_index"));
    try assembler.load64(9, 21, try slotOffset(dispatch.completion_value));
    try assembler.store64(9, 19, frameOffset("result_bits"));
    try assembler.load64(9, 21, try slotOffset(dispatch.completion_kind));

    const cases = [_]struct { kind: u8, status: jit.ExitStatus }{
        .{ .kind = 0, .status = .finally_normal },
        .{ .kind = 1, .status = .finally_throw },
        .{ .kind = 2, .status = .finally_return },
        .{ .kind = 3, .status = .finally_break },
        .{ .kind = 4, .status = .finally_continue },
    };
    for (cases) |case| {
        try assembler.movImmediate64(10, Value.num(@floatFromInt(case.kind)).rawBits());
        try assembler.compareRegister64(9, 10);
        const next = try assembler.branchConditionPlaceholder(.ne);
        try assembler.movImmediate32(0, @intCast(@backingInt(case.status)));
        try emitReturn(assembler, returns);
        try assembler.patchConditionBranch(next, assembler.position());
    }
    try assembler.movImmediate32(0, @intCast(@backingInt(jit.ExitStatus.operation_trap)));
    try emitReturn(assembler, returns);
}

fn loadNumericOperands(assembler: *aarch64.Assembler, operation: Operation) !void {
    try assembler.loadFloat64(0, 21, try slotOffset(operation.lhs));
    try assembler.loadFloat64(1, 21, try slotOffset(operation.rhs));
}

fn emitCanonicalNumber(assembler: *aarch64.Assembler, register: u5, float_register: u5) !void {
    try assembler.moveRegisterFromFloat64(register, float_register);
    try assembler.compareFloat64(float_register, float_register);
    const ordered = try assembler.branchConditionPlaceholder(.vc);
    try assembler.movImmediate64(register, Value.num(std.math.nan(f64)).rawBits());
    try assembler.patchConditionBranch(ordered, assembler.position());
}

fn comparisonCondition(kind: OperationKind) aarch64.Condition {
    return switch (kind) {
        .lt => .mi,
        .le => .ls,
        .gt => .gt,
        .ge => .ge,
        .eq => .eq,
        .neq => .ne,
        else => unreachable,
    };
}

fn slotOffset(index: anytype) error{UnsupportedChunk}!u15 {
    const value: usize = @intCast(index);
    return std.math.cast(u15, value * @sizeOf(u64)) orelse error.UnsupportedChunk;
}

fn frameOffset(comptime field: []const u8) u15 {
    return @intCast(@offsetOf(jit.NativeFrame, field));
}

fn makeExactBranchChunk(allocator: std.mem.Allocator) !bc.Chunk {
    var chunk = bc.Chunk.init(allocator);
    chunk.param_count = 2;
    chunk.local_count = 2;
    const ten = try chunk.addConst(Value.num(10));
    const twenty = try chunk.addConst(Value.num(20));
    _ = try chunk.emit(.load_local, 0);
    _ = try chunk.emit(.load_local, 1);
    _ = try chunk.emit(.lt, 0);
    _ = try chunk.emit(.jump_if_false, 8);
    _ = try chunk.emit(.load_local, 0);
    _ = try chunk.emit(.load_const, ten);
    _ = try chunk.emit(.add, 0);
    _ = try chunk.emit(.ret, 0);
    _ = try chunk.emit(.load_local, 1);
    _ = try chunk.emit(.load_const, twenty);
    _ = try chunk.emit(.add, 0);
    _ = try chunk.emit(.ret, 0);
    return chunk;
}

test "optimizer schedules edge assignments as parallel copies" {
    var operations: std.ArrayListUnmanaged(Operation) = .empty;
    defer operations.deinit(std.testing.allocator);
    var scratch_slots: usize = 3;
    try appendParallelCopies(
        std.testing.allocator,
        &operations,
        7,
        &.{
            .{ .destination = 0, .source = 1 },
            .{ .destination = 1, .source = 0 },
            .{ .destination = 2, .source = 1 },
        },
        &scratch_slots,
    );

    try std.testing.expectEqual(@as(usize, 4), scratch_slots);
    try std.testing.expectEqual(@as(usize, 4), operations.items.len);
    var values = [_]u64{ 10, 20, 30, 0 };
    for (operations.items) |operation| {
        try std.testing.expectEqual(OperationKind.copy, operation.kind);
        try std.testing.expectEqual(@as(u32, 7), operation.block);
        try std.testing.expect(operation.origin == null);
        values[operation.destination] = values[operation.lhs];
    }
    try std.testing.expectEqualSlices(u64, &.{ 20, 10, 20 }, values[0..3]);
}

test "observed optimizer code records exact operation branch and return PCs" {
    if (!jit.optimizer_supported) return error.SkipZigTest;
    const runtime_threads = @import("../runtime_threads.zig");

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chunk = try makeExactBranchChunk(arena.allocator());

    var ordinary = try compile(&chunk);
    defer ordinary.deinit();
    try std.testing.expect(ordinary.native_pc_map == null);

    var scratch = runtime_threads.ScratchAllocator.init(.native_compilation, std.testing.allocator);
    const scratch_allocator = scratch.allocator();
    var observed = try compileObservedWithAllocator(&chunk, scratch_allocator);
    try std.testing.expectEqual(@as(u64, 0), scratch.currentBytes());
    scratch.deinit();
    defer observed.deinit();
    const metadata = observed.native_pc_map.?;
    try std.testing.expect(metadata.allocator.ptr != scratch_allocator.ptr);
    const entries = metadata.entries;
    try std.testing.expect(entries.len >= 6);
    try std.testing.expectEqual(@as(u32, 0), entries[0].native_offset);
    try std.testing.expect(entries[0].bytecode_offset == null);
    var saw_comparison = false;
    var saw_branch = false;
    var saw_true_return = false;
    var saw_false_return = false;
    var saw_shared_plumbing = false;
    for (entries, 0..) |entry, index| {
        try std.testing.expect(entry.native_offset < observed.memory.executableBytes().len);
        try std.testing.expect(entry.source == null);
        if (index != 0) try std.testing.expect(entries[index - 1].native_offset < entry.native_offset);
        if (entry.bytecode_offset) |bytecode_offset| switch (bytecode_offset) {
            2 => saw_comparison = true,
            3 => saw_branch = true,
            7 => saw_true_return = true,
            11 => saw_false_return = true,
            else => {},
        } else if (index != 0) {
            saw_shared_plumbing = true;
        }
    }
    try std.testing.expect(saw_comparison);
    try std.testing.expect(saw_branch);
    try std.testing.expect(saw_true_return);
    try std.testing.expect(saw_false_return);
    try std.testing.expect(saw_shared_plumbing);
}

test "optimizer lowerer produces portable guarded numeric operations" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chunk = bc.Chunk.init(arena.allocator());
    chunk.param_count = 2;
    chunk.local_count = 2;
    const two = try chunk.addConst(Value.num(2));
    _ = try chunk.emit(.load_local, 0);
    _ = try chunk.emit(.load_local, 1);
    _ = try chunk.emit(.add, 0);
    _ = try chunk.emit(.load_const, two);
    _ = try chunk.emit(.mul, 0);
    _ = try chunk.emit(.ret, 0);
    var plan = try optimizer.build(&chunk, std.testing.allocator);
    defer plan.deinit();
    var program = try lower(&chunk, &plan, std.testing.allocator);
    defer program.deinit();

    try std.testing.expectEqual(@as(u64, 0b11), program.required_numeric_slots);
    try std.testing.expectEqual(@as(u32, 2), program.frame_slots);
    try std.testing.expectEqual(@as(u32, 6), program.bytecode_steps);
    try std.testing.expect(program.branch == null);
    try std.testing.expectEqual(@as(usize, 2), program.deopt_points.len);
    try std.testing.expectEqual(program.deopt_points.len, program.stack_maps.len);
    for (program.stack_maps) |map| {
        try std.testing.expectEqual(@as(u64, 0), map.frame_pointer_slots);
        try std.testing.expectEqual(@as(u128, 0), map.scratch_pointer_slots);
    }
    try std.testing.expectEqual(jit.DeoptPointKind.block_entry, program.deopt_points[0].kind);
    try std.testing.expectEqual(jit.DeoptPointKind.return_, program.deopt_points[1].kind);
    try std.testing.expectEqual(OperationKind.mul, program.operations[program.operations.len - 1].kind);
}

test "optimizer lowering publishes frame-state handlers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chunk = bc.Chunk.init(arena.allocator());
    const value = try chunk.addConst(Value.num(7));
    _ = try chunk.emit(.load_const, value);
    _ = try chunk.emit(.ret, 0);
    var plan = try optimizer.build(&chunk, std.testing.allocator);
    defer plan.deinit();
    std.testing.allocator.free(plan.graph.handler_states);
    plan.graph.handler_states = try std.testing.allocator.dupe(optimizer.HandlerState, &.{.{
        .catch_ip = 1,
        .finally_ip = jit.RecoveryHandler.none,
        .stack_depth = 0,
    }});
    for (plan.graph.frame_states) |*state| {
        state.first_handler = 0;
        state.handler_count = 1;
    }

    var program = try lower(&chunk, &plan, std.testing.allocator);
    defer program.deinit();
    try std.testing.expectEqual(@as(usize, 1), program.deopt_handlers.len);
    try std.testing.expectEqual(@as(u32, 1), program.deopt_handlers[0].catch_ip);
    try std.testing.expectEqual(jit.RecoveryHandler.none, program.deopt_handlers[0].finally_ip);
    for (program.deopt_points) |point| {
        try std.testing.expectEqual(@as(u32, 0), point.first_handler);
        try std.testing.expectEqual(@as(u16, 1), point.handler_count);
    }
}

test "optimizer lowering executes a deterministic catch path natively" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chunk = bc.Chunk.init(arena.allocator());
    const seven = try chunk.addConst(Value.num(7));
    const one = try chunk.addConst(Value.num(1));
    _ = try chunk.emitAB(.push_handler, 4, std.math.maxInt(u32));
    _ = try chunk.emit(.load_const, seven);
    _ = try chunk.emit(.throw_op, 0);
    _ = try chunk.emit(.ret_undef, 0);
    _ = try chunk.emit(.load_const, one);
    _ = try chunk.emit(.add, 0);
    _ = try chunk.emit(.ret, 0);
    var plan = try optimizer.build(&chunk, std.testing.allocator);
    defer plan.deinit();
    var program = try lower(&chunk, &plan, std.testing.allocator);
    defer program.deinit();

    try std.testing.expect(program.side_exit == null);
    try std.testing.expect(program.deterministic_path);
    try std.testing.expectEqual(@as(u32, 6), program.bytecode_steps);
    var saw_throw = false;
    for (program.deopt_points) |point| if (point.kind == .throw_) {
        try std.testing.expectEqual(@as(u32, 2), point.exit_ip);
        try std.testing.expectEqual(@as(u16, 1), point.stack_count);
        try std.testing.expectEqual(@as(u16, 1), point.handler_count);
        try std.testing.expectEqual(@as(u32, 4), program.deopt_handlers[point.first_handler].catch_ip);
        saw_throw = true;
    };
    try std.testing.expect(saw_throw);

    if (jit.supported and builtin.cpu.arch == .aarch64) {
        var compiled = try compile(&chunk);
        defer compiled.deinit();
        try std.testing.expect(!compiled.manages_steps);
        try std.testing.expect(!compiled.has_side_exits);
        var scratch: [jit.numeric_scratch_capacity]u64 = undefined;
        var frame = jit.NativeFrame{ .scratch = &scratch };
        try std.testing.expectEqual(jit.ExitStatus.complete, compiled.run(&frame));
        try std.testing.expectEqual(Value.num(8).rawBits(), frame.result_bits);
    }
}

test "optimizer lowering executes nested catch edges natively" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chunk = bc.Chunk.init(arena.allocator());
    const three = try chunk.addConst(Value.num(3));
    const four = try chunk.addConst(Value.num(4));
    const five = try chunk.addConst(Value.num(5));
    _ = try chunk.emitAB(.push_handler, 8, std.math.maxInt(u32));
    _ = try chunk.emitAB(.push_handler, 5, std.math.maxInt(u32));
    _ = try chunk.emit(.load_const, three);
    _ = try chunk.emit(.throw_op, 0);
    _ = try chunk.emit(.ret_undef, 0);
    _ = try chunk.emit(.load_const, four);
    _ = try chunk.emit(.add, 0);
    _ = try chunk.emit(.throw_op, 0);
    _ = try chunk.emit(.load_const, five);
    _ = try chunk.emit(.add, 0);
    _ = try chunk.emit(.ret, 0);
    var plan = try optimizer.build(&chunk, std.testing.allocator);
    defer plan.deinit();
    var program = try lower(&chunk, &plan, std.testing.allocator);
    defer program.deinit();

    try std.testing.expect(program.deterministic_path);
    try std.testing.expectEqual(@as(u32, 10), program.bytecode_steps);
    var catch_edges: usize = 0;
    for (plan.graph.edges) |edge| {
        if (edge.kind == .catch_) catch_edges += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), catch_edges);

    if (jit.supported and builtin.cpu.arch == .aarch64) {
        var compiled = try compile(&chunk);
        defer compiled.deinit();
        var scratch: [jit.numeric_scratch_capacity]u64 = undefined;
        var frame = jit.NativeFrame{ .scratch = &scratch };
        try std.testing.expectEqual(jit.ExitStatus.complete, compiled.run(&frame));
        try std.testing.expectEqual(Value.num(12).rawBits(), frame.result_bits);
    }
}

test "optimizer lowering executes a finally body before exact dispatch" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chunk = bc.Chunk.init(arena.allocator());
    chunk.local_count = 1;
    const seven = try chunk.addConst(Value.num(7));
    const one = try chunk.addConst(Value.num(1));
    const two = try chunk.addConst(Value.num(2));
    _ = try chunk.emitAB(.push_handler, std.math.maxInt(u32), 4);
    _ = try chunk.emit(.load_const, seven);
    _ = try chunk.emit(.throw_op, 0);
    _ = try chunk.emit(.ret_undef, 0);
    _ = try chunk.emit(.load_const, one);
    _ = try chunk.emit(.load_const, two);
    _ = try chunk.emit(.add, 0);
    _ = try chunk.emit(.store_local, 0);
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.end_finally, 0);
    var plan = try optimizer.build(&chunk, std.testing.allocator);
    defer plan.deinit();
    var program = try lower(&chunk, &plan, std.testing.allocator);
    defer program.deinit();

    const dispatch = program.finally_dispatch orelse return error.TestUnexpectedResult;
    try std.testing.expect(program.deterministic_path);
    try std.testing.expect(program.side_exit == null);
    try std.testing.expectEqual(@as(u12, 9), dispatch.steps);
    try std.testing.expectEqual(jit.DeoptPointKind.finally_dispatch, program.deopt_points[dispatch.deopt_index].kind);
    try std.testing.expectEqual(@as(u16, 2), program.deopt_points[dispatch.deopt_index].stack_count);
    var saw_finally_three = false;
    for (program.operations) |operation| if (operation.kind == .constant and operation.immediate == Value.num(3).rawBits()) {
        saw_finally_three = true;
    };
    try std.testing.expect(saw_finally_three);

    if (jit.supported and builtin.cpu.arch == .aarch64) {
        var compiled = try compile(&chunk);
        defer compiled.deinit();
        var scratch: [jit.numeric_scratch_capacity]u64 = undefined;
        var steps: u64 = 0;
        var frame = jit.NativeFrame{ .scratch = &scratch, .steps = &steps };
        try std.testing.expectEqual(jit.ExitStatus.finally_throw, compiled.run(&frame));
        try std.testing.expectEqual(@as(u64, 9), steps);
        try std.testing.expectEqual(Value.num(7).rawBits(), frame.result_bits);
        try std.testing.expectEqual(jit.DeoptPointKind.finally_dispatch, compiled.deopt.?.points[frame.deopt_index].kind);
    }
}

test "optimizer lowering selects every native finally completion" {
    const cases = [_]struct {
        kind: u32,
        status: jit.ExitStatus,
    }{
        .{ .kind = 0, .status = .finally_normal },
        .{ .kind = 1, .status = .finally_throw },
        .{ .kind = 2, .status = .finally_return },
        .{ .kind = 3, .status = .finally_break },
        .{ .kind = 4, .status = .finally_continue },
        .{ .kind = 9, .status = .operation_trap },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var chunk = bc.Chunk.init(arena.allocator());
        const completion_value = Value.num(@floatFromInt(40 + case.kind));
        const value_constant = try chunk.addConst(completion_value);
        const kind_constant = try chunk.addConst(Value.num(@floatFromInt(case.kind)));
        _ = try chunk.emit(.load_const, value_constant);
        _ = try chunk.emit(.load_const, kind_constant);
        _ = try chunk.emit(.end_finally, 0);
        var plan = try optimizer.build(&chunk, std.testing.allocator);
        defer plan.deinit();
        var program = try lower(&chunk, &plan, std.testing.allocator);
        defer program.deinit();

        const dispatch = program.finally_dispatch orelse return error.TestUnexpectedResult;
        try std.testing.expect(program.side_exit == null);
        try std.testing.expectEqual(@as(u12, 3), dispatch.steps);
        const point = program.deopt_points[dispatch.deopt_index];
        try std.testing.expectEqual(jit.DeoptPointKind.finally_dispatch, point.kind);
        try std.testing.expectEqual(@as(u32, 2), point.exit_ip);
        try std.testing.expectEqual(@as(u16, 2), point.stack_count);

        if (jit.supported and builtin.cpu.arch == .aarch64) {
            var compiled = try compile(&chunk);
            defer compiled.deinit();
            var scratch: [jit.numeric_scratch_capacity]u64 = undefined;
            var steps: u64 = 0;
            var frame = jit.NativeFrame{ .scratch = &scratch, .steps = &steps };
            try std.testing.expectEqual(case.status, compiled.run(&frame));
            try std.testing.expectEqual(@as(u64, 3), steps);
            try std.testing.expectEqual(completion_value.rawBits(), frame.result_bits);
            try std.testing.expectEqual(@as(u32, 2), frame.exit_ip);
            try std.testing.expectEqual(jit.DeoptPointKind.finally_dispatch, compiled.deopt.?.points[frame.deopt_index].kind);
        }
    }
}

test "optimizer lowering lets a native finally return override a throw" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chunk = bc.Chunk.init(arena.allocator());
    const seven = try chunk.addConst(Value.num(7));
    const nine = try chunk.addConst(Value.num(9));
    _ = try chunk.emitAB(.push_handler, std.math.maxInt(u32), 4);
    _ = try chunk.emit(.load_const, seven);
    _ = try chunk.emit(.throw_op, 0);
    _ = try chunk.emit(.ret_undef, 0);
    _ = try chunk.emit(.load_const, nine);
    _ = try chunk.emit(.ret, 0);
    _ = try chunk.emit(.end_finally, 0);
    var plan = try optimizer.build(&chunk, std.testing.allocator);
    defer plan.deinit();
    var program = try lower(&chunk, &plan, std.testing.allocator);
    defer program.deinit();

    try std.testing.expect(program.deterministic_path);
    try std.testing.expect(program.side_exit == null);
    try std.testing.expectEqual(@as(u32, 5), program.bytecode_steps);

    if (jit.supported and builtin.cpu.arch == .aarch64) {
        var compiled = try compile(&chunk);
        defer compiled.deinit();
        var scratch: [jit.numeric_scratch_capacity]u64 = undefined;
        var frame = jit.NativeFrame{ .scratch = &scratch };
        try std.testing.expectEqual(jit.ExitStatus.complete, compiled.run(&frame));
        try std.testing.expectEqual(Value.num(9).rawBits(), frame.result_bits);
    }
}

test "optimizer lowering keeps an uncaught throw as an exact side exit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chunk = bc.Chunk.init(arena.allocator());
    const seven = try chunk.addConst(Value.num(7));
    _ = try chunk.emit(.load_const, seven);
    _ = try chunk.emit(.throw_op, 0);
    var plan = try optimizer.build(&chunk, std.testing.allocator);
    defer plan.deinit();
    var program = try lower(&chunk, &plan, std.testing.allocator);
    defer program.deinit();

    const side_exit = program.side_exit orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u12, 1), side_exit.steps);
    const point = program.deopt_points[side_exit.deopt_index];
    try std.testing.expectEqual(jit.DeoptPointKind.throw_, point.kind);
    try std.testing.expectEqual(@as(u32, 1), point.exit_ip);
    try std.testing.expectEqual(@as(u16, 0), point.handler_count);
}

test "optimizer lowering publishes an exact abrupt return side exit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chunk = bc.Chunk.init(arena.allocator());
    const seven = try chunk.addConst(Value.num(7));
    _ = try chunk.emitAB(.push_handler, std.math.maxInt(u32), 4);
    _ = try chunk.emit(.load_const, seven);
    _ = try chunk.emit(.abrupt_return, 0);
    _ = try chunk.emit(.ret_undef, 0);
    _ = try chunk.emit(.push_completion, 0);
    _ = try chunk.emit(.end_finally, 0);
    var plan = try optimizer.build(&chunk, std.testing.allocator);
    defer plan.deinit();
    var program = try lower(&chunk, &plan, std.testing.allocator);
    defer program.deinit();

    const side_exit = program.side_exit orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u12, 2), side_exit.steps);
    const point = program.deopt_points[side_exit.deopt_index];
    try std.testing.expectEqual(jit.DeoptPointKind.abrupt_return, point.kind);
    try std.testing.expectEqual(@as(u32, 2), point.exit_ip);
    try std.testing.expectEqual(@as(u16, 1), point.stack_count);
    try std.testing.expectEqual(@as(u16, 1), point.handler_count);
    try std.testing.expectEqual(@as(u32, 4), program.deopt_handlers[point.first_handler].finally_ip);
}

test "optimizer lowering publishes exact abrupt loop-jump side exits" {
    for ([_]bc.Op{ .abrupt_break, .abrupt_continue }) |op| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var chunk = bc.Chunk.init(arena.allocator());
        chunk.param_count = 1;
        chunk.local_count = 1;
        _ = try chunk.emitAB(.push_handler, std.math.maxInt(u32), 2);
        _ = try chunk.emit(op, 4);
        _ = try chunk.emit(.push_completion, 0);
        _ = try chunk.emit(.end_finally, 0);
        _ = try chunk.emit(.ret_undef, 0);
        var plan = try optimizer.build(&chunk, std.testing.allocator);
        defer plan.deinit();
        var program = try lower(&chunk, &plan, std.testing.allocator);
        defer program.deinit();

        const side_exit = program.side_exit orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(u12, 1), side_exit.steps);
        const point = program.deopt_points[side_exit.deopt_index];
        try std.testing.expectEqual(jit.DeoptPointKind.abrupt_jump, point.kind);
        try std.testing.expectEqual(@as(u32, 1), point.exit_ip);
        try std.testing.expectEqual(@as(u16, 0), point.stack_count);
        try std.testing.expectEqual(@as(u16, 1), point.handler_count);
        try std.testing.expectEqual(@as(u32, 2), program.deopt_handlers[point.first_handler].finally_ip);
    }
}

test "optimizer lowering publishes an executable ordinary call" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chunk = bc.Chunk.init(arena.allocator());
    chunk.param_count = 2;
    chunk.local_count = 2;
    _ = try chunk.emit(.load_local, 0);
    _ = try chunk.emit(.load_local, 1);
    _ = try chunk.emit(.call, 1);
    _ = try chunk.emit(.ret, 0);
    var plan = try optimizer.build(&chunk, std.testing.allocator);
    defer plan.deinit();
    var program = try lower(&chunk, &plan, std.testing.allocator);
    defer program.deinit();

    try std.testing.expect(program.side_exit == null);
    try std.testing.expectEqual(@as(u32, 4), program.bytecode_steps);
    try std.testing.expectEqual(@as(u64, 0), program.required_numeric_slots);
    try std.testing.expectEqual(@as(usize, 1), program.native_operations.len);
    const operation = program.native_operations[0];
    const point = program.deopt_points[operation.deopt_index];
    try std.testing.expectEqual(jit.DeoptPointKind.call, point.kind);
    try std.testing.expectEqual(@as(u32, 2), point.exit_ip);
    try std.testing.expectEqual(@as(u16, 2), point.stack_count);
    const map = program.stack_maps[operation.deopt_index];
    try std.testing.expectEqual(@as(u64, 0b11), map.frame_pointer_slots);
    const input_roots = (@as(u128, 1) << @intCast(operation.first_input)) |
        (@as(u128, 1) << @intCast(operation.first_input + 1));
    try std.testing.expectEqual(input_roots, map.scratch_pointer_slots & input_roots);
    for (program.deopt_values[point.first_value .. point.first_value + point.local_count + point.stack_count]) |recovery|
        try std.testing.expectEqual(jit.RecoverySource.frame_slot, recovery.source);
    try std.testing.expectEqual(@as(u16, @backingInt(bc.Op.call)), operation.bytecode_op);
    try std.testing.expectEqual(@as(u16, 2), operation.input_count);
    try std.testing.expectEqual(jit.NativeOperationDescriptor.none, operation.exceptional_target);
    try std.testing.expectEqual(@as(u16, 3), operation.step_delta);
    try std.testing.expectEqual(@as(u32, 2), operation.origin);
    try std.testing.expectEqual(plan.graph.nodes.len + 2, @as(usize, program.scratch_slots));

    if (jit.supported and builtin.cpu.arch == .aarch64) {
        var compiled = try compile(&chunk);
        defer compiled.deinit();
        const metadata = compiled.native_operations orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualSlices(
            jit.NativeOperationDescriptor,
            program.native_operations,
            metadata.descriptors,
        );
    }
}

const RuntimeOperationTestContext = struct {
    input_slot: u16,
    expected_input: u64,
    output: u64,
    status: jit.NativeOperationStatus,
    calls: u32 = 0,

    fn dispatch(frame: *jit.NativeFrame, operation_id: u32) callconv(.c) u32 {
        const context: *@This() = @ptrCast(@alignCast(frame.operation_context.?));
        if (operation_id != 0 or frame.scratch.?[context.input_slot] != context.expected_input)
            return @backingInt(jit.NativeOperationStatus.host_trap);
        context.calls += 1;
        frame.operation_value_bits = context.output;
        return @backingInt(context.status);
    }
};

test "optimizer executes to_numeric through the native operation ABI" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chunk = bc.Chunk.init(arena.allocator());
    chunk.param_count = 1;
    chunk.local_count = 1;
    _ = try chunk.emit(.load_local, 0);
    _ = try chunk.emit(.to_numeric, 0);
    _ = try chunk.emit(.ret, 0);
    var plan = try optimizer.build(&chunk, std.testing.allocator);
    defer plan.deinit();
    var program = try lower(&chunk, &plan, std.testing.allocator);
    defer program.deinit();

    try std.testing.expect(program.side_exit == null);
    try std.testing.expectEqual(@as(u32, 3), program.bytecode_steps);
    try std.testing.expectEqual(@as(usize, 1), program.native_operations.len);
    const descriptor = program.native_operations[0];
    try std.testing.expectEqual(@as(u16, @backingInt(bc.Op.to_numeric)), descriptor.bytecode_op);
    try std.testing.expectEqual(@as(u16, 1), descriptor.input_count);
    try std.testing.expectEqual(@as(u16, 2), descriptor.step_delta);
    try std.testing.expectEqual(jit.NativeOperationDescriptor.none, descriptor.exceptional_target);
    const map = program.stack_maps[descriptor.deopt_index];
    try std.testing.expect(map.scratch_pointer_slots & (@as(u128, 1) << @intCast(descriptor.first_input)) != 0);
    var runtime_operation: ?Operation = null;
    for (program.operations) |operation| if (operation.kind == .runtime_operation) {
        runtime_operation = operation;
    };
    const operation = runtime_operation orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u64, 0), operation.immediate);
    try std.testing.expectEqual(descriptor.first_input, operation.lhs);

    if (jit.supported and builtin.cpu.arch == .aarch64) {
        var compiled = try compileAarch64(&program, false);
        defer compiled.deinit();
        const native_bytes = compiled.memory.executableBytes();
        try std.testing.expectEqual(@as(u32, 0xa9bf_7bfd), std.mem.readInt(u32, native_bytes[0..4], .little));
        try std.testing.expectEqual(@as(u32, 0x9100_03fd), std.mem.readInt(u32, native_bytes[4..8], .little));
        try std.testing.expectEqual(@as(u32, 0xa8c1_7bfd), std.mem.readInt(u32, native_bytes[native_bytes.len - 8 ..][0..4], .little));
        try std.testing.expectEqual(@as(u32, 0xd65f_03c0), std.mem.readInt(u32, native_bytes[native_bytes.len - 4 ..][0..4], .little));
        const unwind = compiled.unwind.aarch64_frame_pointer;
        try std.testing.expectEqual(@as(u8, 6), unwind.saved_gpr_count);
        try std.testing.expectEqual(@as(u8, 0), unwind.saved_float_count);
        try std.testing.expectEqual(native_bytes.len - 8, unwind.epilogue_offset);
        try std.testing.expect(compiled.manages_steps);
        // Number input completes inline via the direct unary fast path with zero callbacks.
        var num_slots = [_]u64{Value.num(7).rawBits()};
        var scratch: [jit.numeric_scratch_capacity]u64 = undefined;
        var steps: u64 = 0;
        var num_context = RuntimeOperationTestContext{
            .input_slot = descriptor.first_input,
            .expected_input = num_slots[0],
            .output = Value.num(42).rawBits(),
            .status = .value,
        };
        var num_frame = jit.NativeFrame{
            .slots = &num_slots,
            .scratch = &scratch,
            .steps = &steps,
            .operation = RuntimeOperationTestContext.dispatch,
            .operation_context = &num_context,
        };
        try std.testing.expectEqual(jit.ExitStatus.complete, compiled.run(&num_frame));
        try std.testing.expectEqual(Value.num(7).rawBits(), num_frame.result_bits);
        try std.testing.expectEqual(@as(u64, 3), steps);
        try std.testing.expectEqual(@as(u32, 0), num_context.calls);

        // Non-number input falls back through the native operation ABI.
        var slots = [_]u64{Value.boolVal(true).rawBits()};
        steps = 0;
        var context = RuntimeOperationTestContext{
            .input_slot = descriptor.first_input,
            .expected_input = slots[0],
            .output = Value.num(42).rawBits(),
            .status = .value,
        };
        var frame = jit.NativeFrame{
            .slots = &slots,
            .scratch = &scratch,
            .steps = &steps,
            .operation = RuntimeOperationTestContext.dispatch,
            .operation_context = &context,
        };
        try std.testing.expectEqual(jit.ExitStatus.complete, compiled.run(&frame));
        try std.testing.expectEqual(Value.num(42).rawBits(), frame.result_bits);
        try std.testing.expectEqual(@as(u64, 3), steps);
        try std.testing.expectEqual(@as(u32, 1), context.calls);

        inline for (.{
            .{ jit.NativeOperationStatus.catchable_exception, jit.ExitStatus.throw },
            .{ jit.NativeOperationStatus.out_of_memory, jit.ExitStatus.stop },
            .{ jit.NativeOperationStatus.host_trap, jit.ExitStatus.operation_trap },
            .{ jit.NativeOperationStatus.invalidated, jit.ExitStatus.invalidated },
        }) |case| {
            steps = 0;
            context.status = case[0];
            context.calls = 0;
            try std.testing.expectEqual(case[1], compiled.run(&frame));
            try std.testing.expectEqual(@as(u64, 2), steps);
            try std.testing.expectEqual(@as(u32, 1), context.calls);
        }
    }
}

test "optimizer lowering publishes executable unary coercions" {
    const effects = [_]bc.Op{
        .neg,
        .pos,
        .not,
        .typeof_op,
        .inc,
        .dec,
        .bit_not,
        .to_string,
        .to_property_key,
    };
    for (effects) |op| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var chunk = bc.Chunk.init(arena.allocator());
        chunk.param_count = 1;
        chunk.local_count = 1;
        _ = try chunk.emit(.load_local, 0);
        _ = try chunk.emit(op, 0);
        _ = try chunk.emit(.ret, 0);
        var plan = try optimizer.build(&chunk, std.testing.allocator);
        defer plan.deinit();
        var program = try lower(&chunk, &plan, std.testing.allocator);
        defer program.deinit();

        try std.testing.expect(program.side_exit == null);
        try std.testing.expectEqual(@as(usize, 1), program.native_operations.len);
        const descriptor = program.native_operations[0];
        try std.testing.expectEqual(@as(u16, @backingInt(op)), descriptor.bytecode_op);
        try std.testing.expectEqual(@as(u16, 1), descriptor.input_count);
        try std.testing.expect(program.stack_maps[descriptor.deopt_index].scratch_pointer_slots &
            (@as(u64, 1) << @intCast(descriptor.first_input)) != 0);
    }

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chunk = bc.Chunk.init(arena.allocator());
    chunk.param_count = 1;
    chunk.local_count = 1;
    _ = try chunk.emit(.load_local, 0);
    _ = try chunk.emit(.void_op, 0);
    _ = try chunk.emit(.ret, 0);
    var plan = try optimizer.build(&chunk, std.testing.allocator);
    defer plan.deinit();
    var program = try lower(&chunk, &plan, std.testing.allocator);
    defer program.deinit();
    try std.testing.expect(program.side_exit == null);
    try std.testing.expectEqual(@as(usize, 0), program.native_operations.len);

    var branch_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer branch_arena.deinit();
    var branch = bc.Chunk.init(branch_arena.allocator());
    branch.param_count = 1;
    branch.local_count = 1;
    const eleven = try branch.addConst(Value.num(11));
    const twenty_two = try branch.addConst(Value.num(22));
    _ = try branch.emit(.load_local, 0);
    _ = try branch.emit(.not, 0);
    _ = try branch.emit(.jump_if_false, 5);
    _ = try branch.emit(.load_const, eleven);
    _ = try branch.emit(.ret, 0);
    _ = try branch.emit(.load_const, twenty_two);
    _ = try branch.emit(.ret, 0);
    var branch_plan = try optimizer.build(&branch, std.testing.allocator);
    defer branch_plan.deinit();
    var branch_program = try lower(&branch, &branch_plan, std.testing.allocator);
    defer branch_program.deinit();
    try std.testing.expect(branch_program.side_exit == null);
    try std.testing.expectEqual(@as(usize, 1), branch_program.native_operations.len);
    try std.testing.expectEqual(@as(u16, @backingInt(bc.Op.not)), branch_program.native_operations[0].bytecode_op);
}

test "optimizer routes native to_numeric exceptions to an owned catch target" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chunk = bc.Chunk.init(arena.allocator());
    chunk.param_count = 1;
    chunk.local_count = 1;
    const ninety_nine = try chunk.addConst(Value.num(99));
    _ = try chunk.emitAB(.push_handler, 5, std.math.maxInt(u32));
    _ = try chunk.emit(.load_local, 0);
    _ = try chunk.emit(.to_numeric, 0);
    _ = try chunk.emit(.pop_handler, 0);
    _ = try chunk.emit(.ret, 0);
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.load_const, ninety_nine);
    _ = try chunk.emit(.ret, 0);
    var plan = try optimizer.build(&chunk, std.testing.allocator);
    defer plan.deinit();
    var program = try lower(&chunk, &plan, std.testing.allocator);
    defer program.deinit();

    try std.testing.expectEqual(@as(usize, 1), program.native_operations.len);
    try std.testing.expectEqual(@as(usize, 1), program.native_exceptional_targets.len);
    const descriptor = program.native_operations[0];
    try std.testing.expectEqual(@as(u16, 0), descriptor.exceptional_target);
    try std.testing.expectEqual(@as(u16, 3), descriptor.step_delta);
    const target = program.native_exceptional_targets[0];
    try std.testing.expectEqual(@as(u32, 5), target.target_ip);
    try std.testing.expectEqual(jit.NativeExceptionalTargetKind.catch_, target.kind);
    try std.testing.expectEqual(@as(u16, 0), target.unwind_stack_depth);
    try std.testing.expectEqual(@as(u16, 1), target.target_stack_depth);

    if (jit.supported and builtin.cpu.arch == .aarch64) {
        var compiled = try compileAarch64(&program, false);
        defer compiled.deinit();
        try std.testing.expect(compiled.has_side_exits);
        // Non-number input invokes the runtime operation callback (numbers never throw in ToNumeric).
        var slots = [_]u64{Value.boolVal(true).rawBits()};
        var scratch: [jit.numeric_scratch_capacity]u64 = undefined;
        var steps: u64 = 0;
        var context = RuntimeOperationTestContext{
            .input_slot = descriptor.first_input,
            .expected_input = slots[0],
            .output = Value.num(91).rawBits(),
            .status = .catchable_exception,
        };
        var frame = jit.NativeFrame{
            .slots = &slots,
            .scratch = &scratch,
            .steps = &steps,
            .operation = RuntimeOperationTestContext.dispatch,
            .operation_context = &context,
        };
        try std.testing.expectEqual(jit.ExitStatus.operation_exception, compiled.run(&frame));
        try std.testing.expectEqual(@as(u64, 3), steps);
        try std.testing.expectEqual(@as(u64, 0), frame.operation_detail);
    }
}

test "optimizer lowering publishes an executable tail call" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chunk = bc.Chunk.init(arena.allocator());
    chunk.param_count = 2;
    chunk.local_count = 2;
    _ = try chunk.emit(.load_local, 0);
    _ = try chunk.emit(.load_local, 1);
    const call_ip = try chunk.emit(.tail_call, 1);
    try chunk.recordCallSite(call_ip, .{ .text = "callee(arg)", .callee_len = 6 });
    var plan = try optimizer.build(&chunk, std.testing.allocator);
    defer plan.deinit();
    var program = try lower(&chunk, &plan, std.testing.allocator);
    defer program.deinit();

    try std.testing.expect(program.side_exit == null);
    try std.testing.expectEqual(@as(usize, 1), program.native_operations.len);
    const operation = program.native_operations[0];
    try std.testing.expectEqual(@as(u16, @backingInt(bc.Op.tail_call)), operation.bytecode_op);
    try std.testing.expectEqual(@as(u16, 2), operation.input_count);
    try std.testing.expectEqual(@as(u32, 3), program.bytecode_steps);
    try std.testing.expectEqualStrings("callee(arg)", program.native_call_sites[0].text);
    try std.testing.expectEqual(@as(u32, 6), program.native_call_sites[0].callee_len);
}

test "optimizer lowering publishes an executable named property read" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chunk = bc.Chunk.init(arena.allocator());
    chunk.param_count = 1;
    chunk.local_count = 1;
    const name = try chunk.addName("value");
    _ = try chunk.emit(.load_local, 0);
    const property_ip = try chunk.emit(.get_prop, name);
    try chunk.recordEvaluationSite(property_ip, .{ .text = "input.value" });
    _ = try chunk.emit(.ret, 0);
    try chunk.finalize();
    const root_shape = try Shape.createRoot(arena.allocator());
    const observed_shape = try root_shape.transition("value");
    chunk.icAt(1).?.recordMode(observed_shape, observed_shape.slot, false);
    var plan = try optimizer.build(&chunk, std.testing.allocator);
    defer plan.deinit();
    var program = try lower(&chunk, &plan, std.testing.allocator);
    defer program.deinit();

    try std.testing.expect(program.side_exit == null);
    try std.testing.expectEqual(@as(usize, 1), program.native_operations.len);
    try std.testing.expectEqual(@as(usize, 1), program.native_operation_names.len);
    try std.testing.expectEqual(@as(usize, 1), program.native_property_caches.len);
    try std.testing.expectEqual(@intFromPtr(observed_shape), program.native_property_caches[0].shape_tokens[0]);
    try std.testing.expectEqual(observed_shape.slot, program.native_property_caches[0].slots[0]);
    const operation = program.native_operations[0];
    try std.testing.expectEqual(@as(u16, @backingInt(bc.Op.get_prop)), operation.bytecode_op);
    try std.testing.expectEqual(@as(u16, 1), operation.input_count);
    try std.testing.expectEqualStrings("value", program.native_operation_names[0].?);
    try std.testing.expectEqualStrings("input.value", program.native_evaluation_sites[0].text);
    const point = program.deopt_points[operation.deopt_index];
    try std.testing.expectEqual(jit.DeoptPointKind.effect, point.kind);
    try std.testing.expectEqual(@as(u32, 1), point.exit_ip);
    try std.testing.expectEqual(@as(u16, 1), point.stack_count);
    try std.testing.expectEqual(@as(u64, 1), program.stack_maps[operation.deopt_index].frame_pointer_slots);
    try std.testing.expect(program.stack_maps[operation.deopt_index].scratch_pointer_slots &
        (@as(u64, 1) << @intCast(operation.first_input)) != 0);

    if (jit.supported and builtin.cpu.arch == .aarch64) {
        var compiled = try compile(&chunk);
        defer compiled.deinit();
        const metadata = compiled.native_operations orelse return error.TestUnexpectedResult;
        const owned_name = metadata.nameFor(0) orelse return error.TestUnexpectedResult;
        const owned_cache = metadata.propertyCacheFor(0) orelse return error.TestUnexpectedResult;
        const owned_site = metadata.evaluationSiteFor(0) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings("value", owned_name);
        try std.testing.expectEqualStrings("input.value", owned_site.text);
        try std.testing.expect(owned_name.ptr != chunk.names.items[name].ptr);
        try std.testing.expectEqual(@intFromPtr(observed_shape), owned_cache.shape_tokens[0]);
        try std.testing.expectEqual(observed_shape.slot, owned_cache.slots[0]);
        try std.testing.expect(owned_cache != &program.native_property_caches[0]);
        try std.testing.expect(owned_site.text.ptr != program.native_evaluation_sites[0].text.ptr);
    }
}

test "optimizer lowering publishes an executable computed property read" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chunk = bc.Chunk.init(arena.allocator());
    chunk.param_count = 2;
    chunk.local_count = 2;
    _ = try chunk.emit(.load_local, 0);
    _ = try chunk.emit(.load_local, 1);
    _ = try chunk.emit(.get_index, 0);
    _ = try chunk.emit(.ret, 0);
    var plan = try optimizer.build(&chunk, std.testing.allocator);
    defer plan.deinit();
    var program = try lower(&chunk, &plan, std.testing.allocator);
    defer program.deinit();

    try std.testing.expect(program.side_exit == null);
    try std.testing.expectEqual(@as(usize, 1), program.native_operations.len);
    const operation = program.native_operations[0];
    try std.testing.expectEqual(@as(u16, @backingInt(bc.Op.get_index)), operation.bytecode_op);
    try std.testing.expectEqual(@as(u16, 2), operation.input_count);
    const roots = (@as(u64, 1) << @intCast(operation.first_input)) |
        (@as(u64, 1) << @intCast(operation.first_input + 1));
    try std.testing.expectEqual(
        roots,
        program.stack_maps[operation.deopt_index].scratch_pointer_slots & roots,
    );
}

test "optimizer lowering publishes an executable named property write" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chunk = bc.Chunk.init(arena.allocator());
    chunk.param_count = 2;
    chunk.local_count = 2;
    const name = try chunk.addName("value");
    _ = try chunk.emit(.load_local, 0);
    _ = try chunk.emit(.load_local, 1);
    _ = try chunk.emit(.set_prop, name);
    _ = try chunk.emit(.ret, 0);
    var plan = try optimizer.build(&chunk, std.testing.allocator);
    defer plan.deinit();
    var program = try lower(&chunk, &plan, std.testing.allocator);
    defer program.deinit();

    try std.testing.expect(program.side_exit == null);
    try std.testing.expectEqual(@as(usize, 1), program.native_operations.len);
    const operation = program.native_operations[0];
    try std.testing.expectEqual(@as(u16, @backingInt(bc.Op.set_prop)), operation.bytecode_op);
    try std.testing.expectEqual(@as(u16, 2), operation.input_count);
    try std.testing.expectEqualStrings("value", program.native_operation_names[0].?);
    const roots = (@as(u64, 1) << @intCast(operation.first_input)) |
        (@as(u64, 1) << @intCast(operation.first_input + 1));
    try std.testing.expectEqual(roots, program.stack_maps[operation.deopt_index].scratch_pointer_slots & roots);
}

test "optimizer lowering publishes an executable computed property write" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chunk = bc.Chunk.init(arena.allocator());
    chunk.param_count = 3;
    chunk.local_count = 3;
    _ = try chunk.emit(.load_local, 0);
    _ = try chunk.emit(.load_local, 1);
    _ = try chunk.emit(.load_local, 2);
    _ = try chunk.emit(.set_index, 0);
    _ = try chunk.emit(.ret, 0);
    var plan = try optimizer.build(&chunk, std.testing.allocator);
    defer plan.deinit();
    var program = try lower(&chunk, &plan, std.testing.allocator);
    defer program.deinit();

    try std.testing.expect(program.side_exit == null);
    try std.testing.expectEqual(@as(usize, 1), program.native_operations.len);
    const operation = program.native_operations[0];
    try std.testing.expectEqual(@as(u16, @backingInt(bc.Op.set_index)), operation.bytecode_op);
    try std.testing.expectEqual(@as(u16, 3), operation.input_count);
    var roots: u64 = 0;
    for (operation.first_input..operation.first_input + operation.input_count) |slot|
        roots |= @as(u64, 1) << @intCast(slot);
    try std.testing.expectEqual(roots, program.stack_maps[operation.deopt_index].scratch_pointer_slots & roots);
}

test "optimizer lowering publishes executable membership operations" {
    const Case = struct {
        op: bc.Op,
        inputs: u32,
        name: ?[]const u8 = null,
    };
    const cases = [_]Case{
        .{ .op = .in_op, .inputs = 2 },
        .{ .op = .instance_of, .inputs = 2 },
        .{ .op = .private_in, .inputs = 1, .name = "#value" },
    };

    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var chunk = bc.Chunk.init(arena.allocator());
        chunk.param_count = case.inputs;
        chunk.local_count = case.inputs;
        for (0..case.inputs) |slot| _ = try chunk.emit(.load_local, @intCast(slot));
        const operand = if (case.name) |name| try chunk.addName(name) else 0;
        _ = try chunk.emit(case.op, operand);
        _ = try chunk.emit(.ret, 0);
        var plan = try optimizer.build(&chunk, std.testing.allocator);
        defer plan.deinit();
        var program = try lower(&chunk, &plan, std.testing.allocator);
        defer program.deinit();

        try std.testing.expect(program.side_exit == null);
        try std.testing.expectEqual(@as(usize, 1), program.native_operations.len);
        const operation = program.native_operations[0];
        try std.testing.expectEqual(@as(u16, @backingInt(case.op)), operation.bytecode_op);
        try std.testing.expectEqual(@as(u16, @intCast(case.inputs)), operation.input_count);
        if (case.name) |name|
            try std.testing.expectEqualStrings(name, program.native_operation_names[0].?)
        else
            try std.testing.expect(program.native_operation_names[0] == null);
        var roots: u64 = 0;
        for (operation.first_input..operation.first_input + operation.input_count) |slot|
            roots |= @as(u64, 1) << @intCast(slot);
        try std.testing.expectEqual(roots, program.stack_maps[operation.deopt_index].scratch_pointer_slots & roots);
    }
}

test "optimizer lowering publishes executable binary coercions" {
    const cases = [_]bc.Op{ .pow, .bit_and, .bit_or, .bit_xor, .shl, .shr, .ushr };

    for (cases) |op| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var chunk = bc.Chunk.init(arena.allocator());
        chunk.param_count = 2;
        chunk.local_count = 2;
        _ = try chunk.emit(.load_local, 0);
        _ = try chunk.emit(.load_local, 1);
        _ = try chunk.emit(op, 0);
        _ = try chunk.emit(.ret, 0);
        var plan = try optimizer.build(&chunk, std.testing.allocator);
        defer plan.deinit();
        var program = try lower(&chunk, &plan, std.testing.allocator);
        defer program.deinit();

        try std.testing.expect(program.side_exit == null);
        try std.testing.expectEqual(@as(usize, 1), program.native_operations.len);
        const operation = program.native_operations[0];
        try std.testing.expectEqual(@as(u16, @backingInt(op)), operation.bytecode_op);
        try std.testing.expectEqual(@as(u16, 2), operation.input_count);
        const roots = (@as(u64, 1) << @intCast(operation.first_input)) |
            (@as(u64, 1) << @intCast(operation.first_input + 1));
        try std.testing.expectEqual(roots, program.stack_maps[operation.deopt_index].scratch_pointer_slots & roots);
    }
}

test "optimizer lowering selects runtime semantics only for observed dynamic arithmetic" {
    const cases = [_]bc.Op{
        .add, .sub,       .mul,        .div, .mod,
        .lt,  .le,        .gt,         .ge,  .eq,
        .neq, .eq_strict, .neq_strict,
    };

    for (cases) |op| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var chunk = bc.Chunk.init(arena.allocator());
        chunk.param_count = 2;
        chunk.local_count = 2;
        _ = try chunk.emit(.load_local, 0);
        _ = try chunk.emit(.load_local, 1);
        const operation_origin = try chunk.emit(op, 0);
        _ = try chunk.emit(.ret, 0);
        try chunk.finalize();
        chunk.observeOptimizerBinary(operation_origin, .object, .number);
        var plan = try optimizer.build(&chunk, std.testing.allocator);
        defer plan.deinit();
        var program = try lower(&chunk, &plan, std.testing.allocator);
        defer program.deinit();

        try std.testing.expect(program.side_exit == null);
        try std.testing.expectEqual(@as(u64, 0), program.required_numeric_slots);
        try std.testing.expectEqual(@as(usize, 1), program.native_operations.len);
        const operation = program.native_operations[0];
        try std.testing.expectEqual(@as(u16, @backingInt(op)), operation.bytecode_op);
        try std.testing.expectEqual(@as(u16, 2), operation.input_count);
        const roots = (@as(u64, 1) << @intCast(operation.first_input)) |
            (@as(u64, 1) << @intCast(operation.first_input + 1));
        try std.testing.expectEqual(roots, program.stack_maps[operation.deopt_index].scratch_pointer_slots & roots);
    }

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var numeric = bc.Chunk.init(arena.allocator());
    numeric.param_count = 2;
    numeric.local_count = 2;
    _ = try numeric.emit(.load_local, 0);
    _ = try numeric.emit(.load_local, 1);
    _ = try numeric.emit(.add, 0);
    _ = try numeric.emit(.ret, 0);
    var numeric_plan = try optimizer.build(&numeric, std.testing.allocator);
    defer numeric_plan.deinit();
    var numeric_program = try lower(&numeric, &numeric_plan, std.testing.allocator);
    defer numeric_program.deinit();
    try std.testing.expectEqual(@as(u64, 0b11), numeric_program.required_numeric_slots);
    try std.testing.expectEqual(@as(usize, 0), numeric_program.native_operations.len);
}

test "optimizer lowering publishes an executable construction" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chunk = bc.Chunk.init(arena.allocator());
    chunk.param_count = 2;
    chunk.local_count = 2;
    _ = try chunk.emit(.load_local, 0);
    _ = try chunk.emit(.load_local, 1);
    _ = try chunk.emit(.new_call, 1);
    _ = try chunk.emit(.ret, 0);
    var plan = try optimizer.build(&chunk, std.testing.allocator);
    defer plan.deinit();
    var program = try lower(&chunk, &plan, std.testing.allocator);
    defer program.deinit();

    try std.testing.expect(program.side_exit == null);
    try std.testing.expectEqual(@as(u64, 0), program.required_numeric_slots);
    try std.testing.expectEqual(@as(usize, 1), program.native_operations.len);
    const operation = program.native_operations[0];
    try std.testing.expectEqual(@as(u16, @backingInt(bc.Op.new_call)), operation.bytecode_op);
    try std.testing.expectEqual(@as(u16, 2), operation.input_count);
    const point = program.deopt_points[operation.deopt_index];
    try std.testing.expectEqual(jit.DeoptPointKind.call, point.kind);
    try std.testing.expectEqual(@as(u16, 2), point.stack_count);
}

test "optimizer lowering publishes an executable explicit-this call" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chunk = bc.Chunk.init(arena.allocator());
    chunk.param_count = 3;
    chunk.local_count = 3;
    _ = try chunk.emit(.load_local, 0);
    _ = try chunk.emit(.load_local, 1);
    _ = try chunk.emit(.load_local, 2);
    _ = try chunk.emit(.call_with_this, 1);
    _ = try chunk.emit(.ret, 0);
    var plan = try optimizer.build(&chunk, std.testing.allocator);
    defer plan.deinit();
    var program = try lower(&chunk, &plan, std.testing.allocator);
    defer program.deinit();

    try std.testing.expect(program.side_exit == null);
    try std.testing.expectEqual(@as(usize, 1), program.native_operations.len);
    const operation = program.native_operations[0];
    try std.testing.expectEqual(@as(u16, @backingInt(bc.Op.call_with_this)), operation.bytecode_op);
    try std.testing.expectEqual(@as(u16, 3), operation.input_count);
    const map = program.stack_maps[operation.deopt_index];
    const roots = (@as(u64, 1) << @intCast(operation.first_input)) |
        (@as(u64, 1) << @intCast(operation.first_input + 1)) |
        (@as(u64, 1) << @intCast(operation.first_input + 2));
    try std.testing.expectEqual(roots, map.scratch_pointer_slots & roots);
}

test "optimizer native builtin links address the full descriptor table" {
    var code: [512]u8 = undefined;
    var assembler = aarch64.Assembler.init(&code);
    const high_operation_id: u64 = jit.numeric_scratch_capacity - 1;
    try std.testing.expect(
        high_operation_id * @as(u64, @sizeOf(jit.NativeCallLink)) +
            @as(u64, @offsetOf(jit.NativeCallLink, "native_target")) > std.math.maxInt(u12),
    );
    const direct = try emitDirectNativeBuiltinCall(
        &assembler,
        .{
            .kind = .runtime_operation,
            .destination = 0,
            .block = 0,
            .immediate = high_operation_id,
        },
        .{
            .bytecode_op = @backingInt(bc.Op.call_with_this),
            .first_input = 0,
            .input_count = 2,
            .deopt_index = 0,
            .step_delta = 1,
            .origin = 0,
        },
    );
    try std.testing.expect(direct != null);
}

test "optimizer lowering publishes executable invocation forms" {
    const Case = struct {
        op: bc.Op,
        a: u32 = 0,
        b: u32 = 0,
        inputs: u32,
        name: ?[]const u8 = null,
    };
    const cases = [_]Case{
        .{ .op = .call_eval, .a = 1, .inputs = 2 },
        .{ .op = .call_method, .b = 1, .inputs = 2, .name = "method" },
        .{ .op = .call_spread, .inputs = 2 },
        .{ .op = .call_eval_spread, .inputs = 2 },
        .{ .op = .call_with_this_spread, .inputs = 3 },
        .{ .op = .new_spread, .inputs = 2 },
        .{ .op = .tail_call, .a = 1, .inputs = 2 },
        .{ .op = .tail_call_eval, .a = 1, .inputs = 2 },
        .{ .op = .tail_call_method, .b = 1, .inputs = 2, .name = "method" },
        .{ .op = .tail_call_with_this, .a = 1, .inputs = 3 },
        .{ .op = .tail_call_spread, .inputs = 2 },
        .{ .op = .tail_call_with_this_spread, .inputs = 3 },
    };

    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var chunk = bc.Chunk.init(arena.allocator());
        chunk.param_count = case.inputs;
        chunk.local_count = case.inputs;
        for (0..case.inputs) |slot| _ = try chunk.emit(.load_local, @intCast(slot));
        const operand_a = if (case.name) |name| try chunk.addName(name) else case.a;
        _ = try chunk.emitAB(case.op, operand_a, case.b);
        _ = try chunk.emit(.ret, 0);
        var plan = try optimizer.build(&chunk, std.testing.allocator);
        defer plan.deinit();
        var program = try lower(&chunk, &plan, std.testing.allocator);
        defer program.deinit();

        try std.testing.expect(program.side_exit == null);
        try std.testing.expectEqual(@as(usize, 1), program.native_operations.len);
        const operation = program.native_operations[0];
        try std.testing.expectEqual(@as(u16, @backingInt(case.op)), operation.bytecode_op);
        try std.testing.expectEqual(@as(u16, @intCast(case.inputs)), operation.input_count);
        if (case.name) |name|
            try std.testing.expectEqualStrings(name, program.native_operation_names[0].?)
        else
            try std.testing.expect(program.native_operation_names[0] == null);
        var roots: u64 = 0;
        for (operation.first_input..operation.first_input + operation.input_count) |slot|
            roots |= @as(u64, 1) << @intCast(slot);
        try std.testing.expectEqual(
            roots,
            program.stack_maps[operation.deopt_index].scratch_pointer_slots & roots,
        );
    }
}

test "optimizer lowering publishes executable object and array construction effects" {
    const Case = struct {
        op: bc.Op,
        inputs: u32,
        name: ?[]const u8 = null,
    };
    const cases = [_]Case{
        .{ .op = .new_object, .inputs = 0 },
        .{ .op = .new_array, .inputs = 0 },
        .{ .op = .init_prop, .inputs = 2, .name = "value" },
        .{ .op = .init_proto, .inputs = 2 },
        .{ .op = .init_prop_computed, .inputs = 3 },
        .{ .op = .init_spread, .inputs = 2 },
        .{ .op = .init_getter, .inputs = 3 },
        .{ .op = .init_setter, .inputs = 3 },
        .{ .op = .array_append, .inputs = 2 },
        .{ .op = .array_spread, .inputs = 2 },
        .{ .op = .array_append_hole, .inputs = 1 },
    };

    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var chunk = bc.Chunk.init(arena.allocator());
        chunk.param_count = case.inputs;
        chunk.local_count = case.inputs;
        for (0..case.inputs) |slot| _ = try chunk.emit(.load_local, @intCast(slot));
        const operand = if (case.name) |name| try chunk.addName(name) else 0;
        _ = try chunk.emit(case.op, operand);
        _ = try chunk.emit(.ret, 0);
        var plan = try optimizer.build(&chunk, std.testing.allocator);
        defer plan.deinit();
        var program = try lower(&chunk, &plan, std.testing.allocator);
        defer program.deinit();

        try std.testing.expect(program.side_exit == null);
        try std.testing.expectEqual(@as(usize, 1), program.native_operations.len);
        const operation = program.native_operations[0];
        try std.testing.expectEqual(@as(u16, @backingInt(case.op)), operation.bytecode_op);
        try std.testing.expectEqual(@as(u16, @intCast(case.inputs)), operation.input_count);
        if (case.name) |name|
            try std.testing.expectEqualStrings(name, program.native_operation_names[0].?)
        else
            try std.testing.expect(program.native_operation_names[0] == null);
        var roots: u64 = 0;
        for (operation.first_input..operation.first_input + operation.input_count) |slot|
            roots |= @as(u64, 1) << @intCast(slot);
        try std.testing.expectEqual(
            roots,
            program.stack_maps[operation.deopt_index].scratch_pointer_slots & roots,
        );
    }
}

test "literal function metadata survives native operation lowering" {
    const cases = [_]struct { op: bc.Op, flags: u32 }{
        .{ .op = .init_prop, .flags = 0 },
        .{ .op = .init_prop, .flags = bc.literal_function_method },
        .{ .op = .init_prop_computed, .flags = 0 },
        .{ .op = .init_prop_computed, .flags = bc.literal_function_method },
        .{ .op = .init_prop_computed, .flags = bc.literal_function_anonymous },
        .{ .op = .init_prop_computed, .flags = bc.literal_function_method | bc.literal_function_anonymous },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var chunk = bc.Chunk.init(arena.allocator());
        const inputs: u32 = if (case.op == .init_prop) 2 else 3;
        chunk.param_count = inputs;
        chunk.local_count = inputs;
        for (0..inputs) |slot| _ = try chunk.emit(.load_local, @intCast(slot));
        if (case.op == .init_prop)
            _ = try chunk.emitAB(case.op, try chunk.addName("method"), case.flags)
        else
            _ = try chunk.emit(case.op, case.flags);
        _ = try chunk.emit(.ret, 0);
        var plan = try optimizer.build(&chunk, std.testing.allocator);
        defer plan.deinit();
        var program = try lower(&chunk, &plan, std.testing.allocator);
        defer program.deinit();
        try std.testing.expect(program.side_exit == null);
        try std.testing.expectEqual(@as(usize, 1), program.native_operations.len);
        const descriptor = program.native_operations[0];
        const expected: u16 =
            (if (case.flags & bc.literal_function_method != 0) jit.NativeOperationDescriptor.literal_function_method else @as(u16, 0)) |
            (if (case.flags & bc.literal_function_anonymous != 0) jit.NativeOperationDescriptor.literal_function_anonymous else @as(u16, 0));
        try std.testing.expectEqual(expected, descriptor.flags);
        var roots: u64 = 0;
        for (descriptor.first_input..descriptor.first_input + descriptor.input_count) |slot|
            roots |= @as(u64, 1) << @intCast(slot);
        try std.testing.expectEqual(roots, program.stack_maps[descriptor.deopt_index].scratch_pointer_slots & roots);
    }
}

test "optimizer lowering publishes rooted interpreter-owned side exits" {
    const Case = struct {
        op: bc.Op,
        a: u32 = 0,
        b: u32 = 0,
        inputs: u32,
        kind: jit.DeoptPointKind,
    };
    const cases = [_]Case{
        .{ .op = .bind_pattern, .inputs = 1, .kind = .effect },
        .{ .op = .name_anon, .inputs = 1, .kind = .effect },
        .{ .op = .super_get_index, .inputs = 1, .kind = .effect },
        .{ .op = .enter_with, .inputs = 1, .kind = .effect },
        .{ .op = .register_disposable, .inputs = 1, .kind = .effect },
        .{ .op = .import_call, .inputs = 2, .kind = .effect },
        .{ .op = .object_rest, .a = 2, .inputs = 3, .kind = .effect },
        .{ .op = .async_iter_of, .inputs = 1, .kind = .effect },
        .{ .op = .async_iter_close, .inputs = 1, .kind = .effect },
        .{ .op = .async_iter_close_completion, .inputs = 3, .kind = .effect },
    };

    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var chunk = bc.Chunk.init(arena.allocator());
        chunk.param_count = case.inputs;
        chunk.local_count = case.inputs;
        for (0..case.inputs) |slot| _ = try chunk.emit(.load_local, @intCast(slot));
        _ = try chunk.emitAB(case.op, case.a, case.b);
        var plan = try optimizer.build(&chunk, std.testing.allocator);
        defer plan.deinit();
        var program = try lower(&chunk, &plan, std.testing.allocator);
        defer program.deinit();

        const side_exit = program.side_exit orelse return error.TestUnexpectedResult;
        const point = program.deopt_points[side_exit.deopt_index];
        try std.testing.expectEqual(case.kind, point.kind);
        try std.testing.expectEqual(case.inputs, point.exit_ip);
        try std.testing.expectEqual(std.math.cast(u16, case.inputs).?, point.stack_count);
        try std.testing.expectEqual(@as(u64, 0), program.required_numeric_slots);
        const expected_roots = (@as(u64, 1) << @intCast(case.inputs)) - 1;
        try std.testing.expectEqual(expected_roots, program.stack_maps[side_exit.deopt_index].frame_pointer_slots);
        try std.testing.expectEqual(@as(u128, 0), program.stack_maps[side_exit.deopt_index].scratch_pointer_slots);
    }
}

test "optimizer lowering publishes exact for-in result transport" {
    const Case = struct {
        op: bc.Op,
        inputs: u32,
        result_count: u8,
        result_nodes: u8,
    };
    const cases = [_]Case{
        .{ .op = .enum_keys, .inputs = 1, .result_count = 3, .result_nodes = 2 },
        .{ .op = .enum_next, .inputs = 3, .result_count = 4, .result_nodes = 3 },
        .{ .op = .enum_end_completion, .inputs = 5, .result_count = 0, .result_nodes = 0 },
    };

    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var chunk = bc.Chunk.init(arena.allocator());
        chunk.param_count = case.inputs;
        chunk.local_count = case.inputs;
        for (0..case.inputs) |slot| _ = try chunk.emit(.load_local, @intCast(slot));
        _ = try chunk.emit(case.op, 0);
        _ = try chunk.emit(.ret, 0);

        var plan = try optimizer.build(&chunk, std.testing.allocator);
        defer plan.deinit();
        var program = try lower(&chunk, &plan, std.testing.allocator);
        defer program.deinit();

        try std.testing.expect(program.side_exit == null);
        try std.testing.expectEqual(@as(usize, 1), program.native_operations.len);
        const descriptor = program.native_operations[0];
        try std.testing.expectEqual(case.result_count, descriptor.result_count);
        try std.testing.expectEqual(@as(u16, @backingInt(case.op)), descriptor.bytecode_op);

        var result_nodes: u8 = 0;
        for (program.operations) |operation| if (operation.kind == .runtime_result) {
            result_nodes += 1;
            try std.testing.expectEqual(@as(u64, 0), operation.immediate);
            try std.testing.expect(operation.lhs < descriptor.result_count);
        };
        try std.testing.expectEqual(case.result_nodes, result_nodes);
    }
}

test "optimizer lowering admits a resumable for-in loop" {
    if (!jit.supported or builtin.cpu.arch != .aarch64) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chunk = bc.Chunk.init(arena.allocator());
    chunk.param_count = 1;
    chunk.local_count = 1;
    _ = try chunk.emit(.load_local, 0);
    _ = try chunk.emit(.enum_keys, 0);
    _ = try chunk.emit(.enum_next, 0);
    _ = try chunk.emit(.jump_if_false, 9);
    _ = try chunk.emit(.jump_if_false, 7);
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.jump, 2);
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.jump, 2);
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.load_true, 0);
    _ = try chunk.emit(.ret, 0);

    var plan = try optimizer.build(&chunk, std.testing.allocator);
    defer plan.deinit();
    var loop_program = try lowerGeneralLoopOsr(&chunk, &plan, std.testing.allocator);
    defer loop_program.deinit();
    var artifact = try compileWithAllocator(&chunk, std.testing.allocator);
    defer artifact.deinit();
    try std.testing.expect(!artifact.entry_enabled);
    try std.testing.expect(artifact.osr != null and artifact.has_side_exits);
    const operations = artifact.native_operations orelse return error.TestUnexpectedResult;
    var saw_next = false;
    for (operations.descriptors) |descriptor| {
        saw_next = saw_next or descriptor.bytecode_op == @backingInt(bc.Op.enum_next);
    }
    try std.testing.expect(saw_next);
}

test "optimizer lowering publishes zero-stack interpreter-owned side exits" {
    const Case = struct {
        op: bc.Op,
        a: u32 = 0,
    };
    const cases = [_]Case{
        .{ .op = .load_bigint },
        // `load_var` used to belong here; it is now a modelled zero-input
        // runtime operation, covered below.
        .{ .op = .super_get },
        .{ .op = .dispose_scope },
        .{ .op = .dispose_scope, .a = 1 },
        .{ .op = .exit_with },
        .{ .op = .make_regex },
        .{ .op = .template_object },
    };

    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var chunk = bc.Chunk.init(arena.allocator());
        chunk.param_count = 1;
        chunk.local_count = 1;
        _ = try chunk.emit(.load_local, 0);
        _ = try chunk.emit(.pop, 0);
        _ = try chunk.emit(case.op, case.a);
        var plan = try optimizer.build(&chunk, std.testing.allocator);
        defer plan.deinit();
        var program = try lower(&chunk, &plan, std.testing.allocator);
        defer program.deinit();

        const side_exit = program.side_exit orelse return error.TestUnexpectedResult;
        const point = program.deopt_points[side_exit.deopt_index];
        try std.testing.expectEqual(jit.DeoptPointKind.effect, point.kind);
        try std.testing.expectEqual(@as(u32, 2), point.exit_ip);
        try std.testing.expectEqual(@as(u16, 0), point.stack_count);
        try std.testing.expectEqual(@as(u64, 1), program.stack_maps[side_exit.deopt_index].frame_pointer_slots);
        try std.testing.expectEqual(@as(u128, 0), program.stack_maps[side_exit.deopt_index].scratch_pointer_slots);
    }
}

test "optimizer lowering stages a zero-input environment load" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chunk = bc.Chunk.init(arena.allocator());
    chunk.param_count = 0;
    chunk.local_count = 0;
    const name = try chunk.addName("Number");
    _ = try chunk.emit(.load_var, name);
    _ = try chunk.emit(.ret, 0);

    var plan = try optimizer.build(&chunk, std.testing.allocator);
    defer plan.deinit();
    var saw_node = false;
    for (plan.graph.nodes) |node| if (node.kind == .load_var) {
        try std.testing.expectEqual(@as(u64, name), node.immediate);
        try std.testing.expect(node.may_have_effect);
        saw_node = true;
    };
    try std.testing.expect(saw_node);
    // The load is a value, not a terminal effect: nothing may treat it as the
    // end of the region the way an unmodelled interpreter operation would.
    for (plan.graph.nodes) |node| try std.testing.expect(node.kind != .interpreter_value);

    var program = try lower(&chunk, &plan, std.testing.allocator);
    defer program.deinit();
    var saw_descriptor = false;
    for (program.native_operations) |descriptor| {
        if (descriptor.bytecode_op != @backingInt(bc.Op.load_var)) continue;
        try std.testing.expectEqual(@as(u16, 0), descriptor.input_count);
        try std.testing.expectEqual(@as(u32, 0), descriptor.origin);
        try std.testing.expect(descriptor.step_delta != 0);
        saw_descriptor = true;
    }
    try std.testing.expect(saw_descriptor);
}

test "optimizer lowering rejects an environment load with an out-of-range name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chunk = bc.Chunk.init(arena.allocator());
    chunk.param_count = 0;
    chunk.local_count = 0;
    _ = try chunk.emit(.load_var, 7);
    _ = try chunk.emit(.ret, 0);
    try std.testing.expectError(error.InvalidControlFlow, optimizer.build(&chunk, std.testing.allocator));
}

test "optimizer compiler executes guarded parameter SSA" {
    if (!jit.supported or builtin.cpu.arch != .aarch64) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chunk = bc.Chunk.init(arena.allocator());
    chunk.param_count = 2;
    chunk.local_count = 2;
    const two = try chunk.addConst(Value.num(2));
    _ = try chunk.emit(.load_local, 0);
    _ = try chunk.emit(.load_local, 1);
    _ = try chunk.emit(.add, 0);
    _ = try chunk.emit(.load_const, two);
    _ = try chunk.emit(.mul, 0);
    _ = try chunk.emit(.ret, 0);

    var compiled = try compile(&chunk);
    defer compiled.deinit();
    var slots = [_]Value{ Value.num(19), Value.num(2) };
    var scratch: [jit.numeric_scratch_capacity]u64 = undefined;
    var frame = jit.NativeFrame{ .slots = @ptrCast(slots[0..].ptr), .scratch = scratch[0..].ptr };
    try std.testing.expectEqual(jit.CodeKind.optimizer, compiled.kind);
    try std.testing.expectEqual(@as(u64, 0b11), compiled.required_numeric_slots);
    try std.testing.expectEqual(@as(usize, 2), compiled.deopt.?.points.len);
    try std.testing.expectEqual(compiled.deopt.?.points.len, compiled.stack_maps.?.maps.len);
    try std.testing.expectEqual(jit.ExitStatus.complete, compiled.run(&frame));
    try std.testing.expectEqual(@as(f64, 42), Value.fromRawBits(frame.result_bits).asNum());

    slots[0] = Value.num(std.math.nan(f64));
    try std.testing.expectEqual(jit.ExitStatus.complete, compiled.run(&frame));
    const nan_result = Value.fromRawBits(frame.result_bits);
    try std.testing.expect(nan_result.isNumber());
    try std.testing.expect(std.math.isNan(nan_result.asNum()));
}

test "optimizer compiler preserves numeric comparison semantics" {
    if (!jit.supported or builtin.cpu.arch != .aarch64) return error.SkipZigTest;
    const cases = [_]struct {
        op: bc.Op,
        lhs: f64,
        rhs: f64,
        expected: bool,
    }{
        .{ .op = .lt, .lhs = 1, .rhs = 2, .expected = true },
        .{ .op = .le, .lhs = 2, .rhs = 2, .expected = true },
        .{ .op = .gt, .lhs = 2, .rhs = 1, .expected = true },
        .{ .op = .ge, .lhs = 2, .rhs = 2, .expected = true },
        .{ .op = .eq, .lhs = 2, .rhs = 2, .expected = true },
        .{ .op = .neq, .lhs = std.math.nan(f64), .rhs = 2, .expected = true },
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for (cases) |case| {
        var chunk = bc.Chunk.init(arena.allocator());
        chunk.param_count = 2;
        chunk.local_count = 2;
        _ = try chunk.emit(.load_local, 0);
        _ = try chunk.emit(.load_local, 1);
        _ = try chunk.emit(case.op, 0);
        _ = try chunk.emit(.ret, 0);

        var compiled = try compile(&chunk);
        defer compiled.deinit();
        var slots = [_]Value{ Value.num(case.lhs), Value.num(case.rhs) };
        var scratch: [jit.numeric_scratch_capacity]u64 = undefined;
        var frame = jit.NativeFrame{ .slots = @ptrCast(slots[0..].ptr), .scratch = scratch[0..].ptr };
        try std.testing.expectEqual(jit.ExitStatus.complete, compiled.run(&frame));
        try std.testing.expectEqual(case.expected, Value.fromRawBits(frame.result_bits).asBool());
    }
}

test "optimizer lowerer accepts exact two-way SSA control" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chunk = try makeExactBranchChunk(arena.allocator());
    var plan = try optimizer.build(&chunk, std.testing.allocator);
    defer plan.deinit();
    var program = try lower(&chunk, &plan, std.testing.allocator);
    defer program.deinit();
    try std.testing.expect(program.branch != null);
    try std.testing.expectEqual(@as(u32, 8), program.bytecode_steps);
    try std.testing.expectEqual(@as(usize, 6), program.deopt_points.len);
}

test "optimizer compiler executes exact two-way SSA control" {
    if (!jit.supported or builtin.cpu.arch != .aarch64) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chunk = try makeExactBranchChunk(arena.allocator());
    var compiled = try compile(&chunk);
    defer compiled.deinit();
    var slots = [_]Value{ Value.num(1), Value.num(2) };
    var scratch: [jit.numeric_scratch_capacity]u64 = undefined;
    var frame = jit.NativeFrame{ .slots = @ptrCast(slots[0..].ptr), .scratch = scratch[0..].ptr };
    try std.testing.expectEqual(jit.ExitStatus.complete, compiled.run(&frame));
    try std.testing.expectEqual(@as(f64, 11), Value.fromRawBits(frame.result_bits).asNum());
    slots = .{ Value.num(3), Value.num(2) };
    try std.testing.expectEqual(jit.ExitStatus.complete, compiled.run(&frame));
    try std.testing.expectEqual(@as(f64, 22), Value.fromRawBits(frame.result_bits).asNum());
}

test "optimizer compiler lowers remainder with guarded u32 fast path" {
    if (!jit.supported or builtin.cpu.arch != .aarch64) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chunk = bc.Chunk.init(arena.allocator());
    chunk.param_count = 1;
    chunk.local_count = 1;
    const two = try chunk.addConst(Value.num(2));
    _ = try chunk.emit(.load_local, 0);
    _ = try chunk.emit(.load_const, two);
    _ = try chunk.emit(.mod, 0);
    _ = try chunk.emit(.ret, 0);
    var compiled = try compile(&chunk);
    defer compiled.deinit();
    var slots = [_]Value{Value.num(7)};
    var scratch: [jit.numeric_scratch_capacity]u64 = undefined;
    // Positive u32 operands succeed inline without a remainder C helper.
    var frame = jit.NativeFrame{ .slots = @ptrCast(slots[0..].ptr), .scratch = scratch[0..].ptr };
    try std.testing.expectEqual(jit.ExitStatus.complete, compiled.run(&frame));
    try std.testing.expectEqual(@as(f64, 1), Value.fromRawBits(frame.result_bits).asNum());
    // Negative operand falls back to the remainder helper (trapping when absent).
    slots[0] = Value.num(-7);
    try std.testing.expectEqual(jit.ExitStatus.operation_trap, compiled.run(&frame));
}

test "optimizer compiler executes asymmetric control with exact per-arm steps" {
    if (!jit.supported or builtin.cpu.arch != .aarch64) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var asymmetric = bc.Chunk.init(arena.allocator());
    asymmetric.param_count = 1;
    asymmetric.local_count = 1;
    const zero = try asymmetric.addConst(Value.num(0));
    const one = try asymmetric.addConst(Value.num(1));
    const two_value = try asymmetric.addConst(Value.num(2));
    _ = try asymmetric.emit(.load_local, 0);
    _ = try asymmetric.emit(.load_const, zero);
    _ = try asymmetric.emit(.lt, 0);
    _ = try asymmetric.emit(.jump_if_false, 8);
    _ = try asymmetric.emit(.load_const, one);
    _ = try asymmetric.emit(.load_const, zero);
    _ = try asymmetric.emit(.pop, 0);
    _ = try asymmetric.emit(.ret, 0);
    _ = try asymmetric.emit(.load_const, two_value);
    _ = try asymmetric.emit(.ret, 0);

    var compiled = try compileObserved(&asymmetric);
    defer compiled.deinit();
    try std.testing.expect(compiled.manages_steps);
    try std.testing.expect(!compiled.has_side_exits);
    try std.testing.expectEqual(@as(u32, 8), compiled.bytecode_steps);
    var slots = [_]Value{Value.num(-1)};
    var scratch: [jit.numeric_scratch_capacity]u64 = undefined;
    var steps: u64 = 0;
    var frame = jit.NativeFrame{
        .slots = @ptrCast(slots[0..].ptr),
        .scratch = scratch[0..].ptr,
        .steps = &steps,
    };
    try std.testing.expectEqual(jit.ExitStatus.complete, compiled.run(&frame));
    try std.testing.expectEqual(@as(f64, 1), Value.fromRawBits(frame.result_bits).asNum());
    try std.testing.expectEqual(@as(u64, 8), steps);

    slots[0] = Value.num(1);
    steps = 0;
    try std.testing.expectEqual(jit.ExitStatus.complete, compiled.run(&frame));
    try std.testing.expectEqual(@as(f64, 2), Value.fromRawBits(frame.result_bits).asNum());
    try std.testing.expectEqual(@as(u64, 6), steps);
}

test "optimizer compiler side exits with an active catch handler" {
    if (!jit.supported or builtin.cpu.arch != .aarch64) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chunk = bc.Chunk.init(arena.allocator());
    chunk.param_count = 1;
    chunk.local_count = 1;
    const zero = try chunk.addConst(Value.num(0));
    const eleven = try chunk.addConst(Value.num(11));
    const dummy = try chunk.addConst(Value.num(1));
    const twenty_two = try chunk.addConst(Value.num(22));
    const ninety_nine = try chunk.addConst(Value.num(99));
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

    var compiled = try compile(&chunk);
    defer compiled.deinit();
    var slots = [_]Value{Value.num(-1)};
    var scratch: [jit.numeric_scratch_capacity]u64 = undefined;
    var steps: u64 = 0;
    var frame = jit.NativeFrame{
        .slots = @ptrCast(slots[0..].ptr),
        .scratch = &scratch,
        .steps = &steps,
    };
    try std.testing.expectEqual(jit.ExitStatus.complete, compiled.run(&frame));
    try std.testing.expectEqual(@as(f64, 11), Value.fromRawBits(frame.result_bits).asNum());
    try std.testing.expectEqual(@as(u64, 8), steps);
    var saw_catch_handler = false;
    for (compiled.deopt.?.points) |point| {
        if (point.handler_count == 1 and compiled.deopt.?.handlers[point.first_handler].catch_ip == 13) {
            saw_catch_handler = true;
            break;
        }
    }
    try std.testing.expect(saw_catch_handler);

    slots[0] = Value.num(1);
    steps = 0;
    try std.testing.expectEqual(jit.ExitStatus.complete, compiled.run(&frame));
    try std.testing.expectEqual(@as(f64, 22), Value.fromRawBits(frame.result_bits).asNum());
    try std.testing.expectEqual(@as(u64, 10), steps);
}

test "optimizer loop OSR metadata imports an exact VM frame" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chunk = bc.Chunk.init(arena.allocator());
    chunk.param_count = 1;
    chunk.local_count = 2;
    const zero = try chunk.addConst(Value.num(0));
    const one = try chunk.addConst(Value.num(1));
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

    var plan = try optimizer.build(&chunk, std.testing.allocator);
    defer plan.deinit();
    const metadata = try buildOsrMetadata(&plan, std.testing.allocator);
    defer metadata.destroy();

    try std.testing.expectEqual(@as(usize, 1), metadata.entries.len);
    const entry_index = metadata.findEntry(4, 2, 0, 0, Value.undef().rawBits()) orelse
        return error.TestUnexpectedResult;
    try std.testing.expect(metadata.findEntry(4, 2, 1, 0, Value.undef().rawBits()) == null);
    try std.testing.expect(metadata.findEntry(4, 2, 0, 1, Value.undef().rawBits()) == null);
    try std.testing.expect(metadata.findEntry(4, 2, 0, 0, Value.nul().rawBits()) == null);

    const slots = [_]u64{ Value.num(9).rawBits(), Value.num(3).rawBits() };
    var scratch: [jit.numeric_scratch_capacity]u64 = @splat(0);
    try std.testing.expect(metadata.prepareScratch(entry_index, &slots, &.{}, &scratch));
    const entry = metadata.entries[entry_index];
    for (metadata.imports[entry.first_import .. entry.first_import + entry.local_count], 0..) |import, index| {
        try std.testing.expectEqual(jit.OsrImportSource.frame_slot, import.source);
        try std.testing.expectEqual(@as(u16, @intCast(index)), import.source_index);
        try std.testing.expectEqual(slots[index], scratch[import.destination]);
    }
    try std.testing.expect(!metadata.prepareScratch(entry_index, slots[0..1], &.{}, &scratch));

    const last_import = entry.first_import + entry.local_count - 1;
    const saved_destination = metadata.imports[last_import].destination;
    metadata.imports[last_import].destination = std.math.maxInt(u8);
    scratch = @splat(0xfeed_face);
    try std.testing.expect(!metadata.prepareScratch(entry_index, &slots, &.{}, scratch[0..2]));
    try std.testing.expectEqualSlices(u64, &.{ 0xfeed_face, 0xfeed_face }, scratch[0..2]);
    metadata.imports[last_import].destination = saved_destination;
}

test "optimizer compiler executes multiple loop iterations through OSR" {
    if (!jit.supported or builtin.cpu.arch != .aarch64) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chunk = bc.Chunk.init(arena.allocator());
    chunk.param_count = 1;
    chunk.local_count = 2;
    const zero = try chunk.addConst(Value.num(0));
    const one = try chunk.addConst(Value.num(1));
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

    var compiled = try compile(&chunk);
    defer compiled.deinit();
    try std.testing.expect(!compiled.entry_enabled);
    try std.testing.expect(compiled.has_side_exits);
    const osr = compiled.osr orelse return error.TestUnexpectedResult;
    const entry_index = osr.findEntry(4, 2, 0, 0, Value.undef().rawBits()) orelse
        return error.TestUnexpectedResult;
    var slots = [_]u64{ Value.num(9).rawBits(), Value.num(3).rawBits() };
    var scratch: [jit.numeric_scratch_capacity]u64 = @splat(0);
    try std.testing.expect(osr.prepareScratch(entry_index, &slots, &.{}, &scratch));
    var steps: u64 = 0;
    var frame = jit.NativeFrame{
        .slots = slots[0..].ptr,
        .scratch = &scratch,
        .steps = &steps,
        .steps_until_checkpoint = 1024,
        .steps_until_budget = 1024,
    };
    try std.testing.expectEqual(jit.ExitStatus.side_exit, compiled.run(&frame));
    try std.testing.expectEqual(@as(usize, 14), frame.exit_ip);
    try std.testing.expectEqual(@as(u64, 64), steps);
    const point = compiled.deopt.?.points[frame.deopt_index];
    try std.testing.expectEqual(jit.DeoptPointKind.edge, point.kind);
    const recovered_i = compiled.deopt.?.values[point.first_value + 1].materialize(&slots, &scratch) orelse
        return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(f64, 9), Value.fromRawBits(recovered_i).asNum());
    const stack_map = compiled.stack_maps.?.forDeopt(frame.deopt_index) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u64, 0), stack_map.frame_pointer_slots);
    try std.testing.expectEqual(@as(u128, 0), stack_map.scratch_pointer_slots);

    var invalidation_generation: std.atomic.Value(u64) = .init(1);
    frame.invalidation_generation = &invalidation_generation;
    frame.expected_invalidation_generation = 0;
    steps = 0;
    try std.testing.expectEqual(jit.ExitStatus.invalidated, compiled.run(&frame));
    try std.testing.expectEqual(@as(u64, 0), steps);

    invalidation_generation.store(0, .release);
    slots[0] = Value.num(4).rawBits();
    slots[1] = Value.num(3).rawBits();
    try std.testing.expect(osr.prepareScratch(entry_index, &slots, &.{}, &scratch));
    steps = 0;
    try std.testing.expectEqual(jit.ExitStatus.side_exit, compiled.run(&frame));
    try std.testing.expectEqual(@as(usize, 14), frame.exit_ip);
    try std.testing.expectEqual(@as(u64, 14), steps);
    const one_iteration_point = compiled.deopt.?.points[frame.deopt_index];
    const one_iteration_i = compiled.deopt.?.values[one_iteration_point.first_value + 1].materialize(&slots, &scratch) orelse
        return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(f64, 4), Value.fromRawBits(one_iteration_i).asNum());

    slots[0] = Value.num(9).rawBits();
    slots[1] = Value.num(3).rawBits();
    try std.testing.expect(osr.prepareScratch(entry_index, &slots, &.{}, &scratch));
    frame.steps_until_checkpoint = compiled.bytecode_steps;
    steps = 0;
    try std.testing.expectEqual(jit.ExitStatus.side_exit, compiled.run(&frame));
    try std.testing.expectEqual(@as(usize, 4), frame.exit_ip);
    try std.testing.expectEqual(@as(u64, 0), steps);
    try std.testing.expectEqual(jit.DeoptPointKind.block_entry, compiled.deopt.?.points[frame.deopt_index].kind);

    frame.steps_until_checkpoint = 1024;
    slots[1] = Value.num(9).rawBits();
    try std.testing.expect(osr.prepareScratch(entry_index, &slots, &.{}, &scratch));
    steps = 0;
    try std.testing.expectEqual(jit.ExitStatus.side_exit, compiled.run(&frame));
    try std.testing.expectEqual(@as(usize, 14), frame.exit_ip);
    try std.testing.expectEqual(@as(u64, 4), steps);

    if (!builtin.single_threaded) {
        var race_plan = try optimizer.build(&chunk, std.testing.allocator);
        defer race_plan.deinit();
        var race_program = try lowerLoopOsr(&chunk, &race_plan, std.testing.allocator);
        defer race_program.deinit();
        race_program.observe_loop_backedges = true;
        var race_compiled = try compileAarch64(&race_program, false);
        defer race_compiled.deinit();
        const race_osr = race_compiled.osr orelse return error.TestUnexpectedResult;
        const race_entry = race_osr.findEntry(4, 2, 0, 0, Value.undef().rawBits()) orelse
            return error.TestUnexpectedResult;
        var race_slots = [_]u64{ Value.num(1_000_000_000).rawBits(), Value.num(0).rawBits() };
        var race_scratch: [jit.numeric_scratch_capacity]u64 = @splat(0);
        try std.testing.expect(race_osr.prepareScratch(race_entry, &race_slots, &.{}, &race_scratch));
        var race_steps: u64 = 0;
        var generation: std.atomic.Value(u64) = .init(0);
        var backedge_observer: std.atomic.Value(u64) = .init(0);
        const Invalidation = struct {
            observer: *std.atomic.Value(u64),
            generation: *std.atomic.Value(u64),

            fn run(shared: *@This()) void {
                while (shared.observer.load(.acquire) == 0) std.atomic.spinLoopHint();
                shared.generation.store(1, .release);
            }
        };
        var invalidation = Invalidation{
            .observer = &backedge_observer,
            .generation = &generation,
        };
        var invalidator = try std.Thread.spawn(.{}, Invalidation.run, .{&invalidation});
        var race_frame = jit.NativeFrame{
            .slots = &race_slots,
            .scratch = &race_scratch,
            .steps = &race_steps,
            .steps_until_checkpoint = std.math.maxInt(u64),
            .steps_until_budget = std.math.maxInt(u64),
            .invalidation_generation = &generation,
            .expected_invalidation_generation = 0,
            .loop_backedge_observer = &backedge_observer,
        };
        const race_status = race_compiled.run(&race_frame);
        invalidator.join();

        try std.testing.expectEqual(jit.ExitStatus.side_exit, race_status);
        try std.testing.expectEqual(@as(u64, 1), backedge_observer.load(.acquire));
        try std.testing.expectEqual(@as(usize, 4), race_frame.exit_ip);
        try std.testing.expect(race_steps >= race_compiled.bytecode_steps);
        try std.testing.expect(race_steps < 1_000_000_000 * @as(u64, race_compiled.bytecode_steps));
        try std.testing.expectEqual(@as(u64, 0), race_steps % race_compiled.bytecode_steps);
        const race_point = race_compiled.deopt.?.points[race_frame.deopt_index];
        try std.testing.expectEqual(jit.DeoptPointKind.block_entry, race_point.kind);
        const race_i = race_compiled.deopt.?.values[race_point.first_value + 1].materialize(&race_slots, &race_scratch) orelse
            return error.TestUnexpectedResult;
        try std.testing.expectEqual(
            @as(f64, @floatFromInt(race_steps / race_compiled.bytecode_steps)),
            Value.fromRawBits(race_i).asNum(),
        );
    }
}

test "optimizer loop OSR imports managed constants from the exact VM frame" {
    if (!jit.supported or builtin.cpu.arch != .aarch64) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chunk = bc.Chunk.init(arena.allocator());
    chunk.param_count = 1;
    chunk.local_count = 3;
    const marker = try Value.strAlloc(arena.allocator(), "managed-constant-marker");
    const marker_index = try chunk.addConst(marker);
    const zero = try chunk.addConst(Value.num(0));
    const one = try chunk.addConst(Value.num(1));
    _ = try chunk.emit(.load_const, marker_index);
    _ = try chunk.emit(.store_local, 2);
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.load_const, zero);
    _ = try chunk.emit(.store_local, 1);
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.jump, 7);
    _ = try chunk.emit(.load_local, 1);
    _ = try chunk.emit(.load_local, 0);
    _ = try chunk.emit(.lt, 0);
    _ = try chunk.emit(.jump_if_false, 17);
    _ = try chunk.emit(.load_local, 1);
    _ = try chunk.emit(.load_const, one);
    _ = try chunk.emit(.add, 0);
    _ = try chunk.emit(.store_local, 1);
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.jump, 7);
    _ = try chunk.emit(.load_local, 1);
    _ = try chunk.emit(.ret, 0);

    var plan = try optimizer.build(&chunk, std.testing.allocator);
    defer plan.deinit();
    var found_managed_constant = false;
    for (plan.graph.nodes) |node| {
        if (node.kind == .load_managed_constant and node.origin == 0 and node.immediate == marker_index) found_managed_constant = true;
    }
    try std.testing.expect(found_managed_constant);

    var compiled = try compile(&chunk);
    defer compiled.deinit();
    try std.testing.expect(!compiled.entry_enabled);
    const osr = compiled.osr orelse return error.TestUnexpectedResult;
    const entry_index = osr.findEntry(7, 3, 0, 0, Value.undef().rawBits()) orelse
        return error.TestUnexpectedResult;
    const entry = osr.entries[entry_index];
    const marker_import = osr.imports[entry.first_import + 2];
    try std.testing.expectEqual(jit.OsrImportSource.frame_slot, marker_import.source);
    try std.testing.expectEqual(@as(u16, 2), marker_import.source_index);

    var slots = [_]u64{ Value.num(4).rawBits(), Value.num(0).rawBits(), marker.rawBits() };
    var scratch: [jit.numeric_scratch_capacity]u64 = @splat(0);
    try std.testing.expect(osr.prepareScratch(entry_index, &slots, &.{}, &scratch));
    try std.testing.expectEqual(marker.rawBits(), scratch[marker_import.destination]);
    var steps: u64 = 0;
    var frame = jit.NativeFrame{
        .slots = &slots,
        .scratch = &scratch,
        .steps = &steps,
        .steps_until_checkpoint = 1024,
        .steps_until_budget = 1024,
    };
    try std.testing.expectEqual(jit.ExitStatus.side_exit, compiled.run(&frame));
    try std.testing.expectEqual(@as(usize, 17), frame.exit_ip);
    const point = compiled.deopt.?.points[frame.deopt_index];
    const recovered_marker = compiled.deopt.?.values[point.first_value + 2].materialize(&slots, &scratch) orelse
        return error.TestUnexpectedResult;
    try std.testing.expectEqual(marker.rawBits(), recovered_marker);
    const stack_map = compiled.stack_maps.?.forDeopt(frame.deopt_index) orelse
        return error.TestUnexpectedResult;
    const marker_root = @as(u128, 1) << @intCast(marker_import.destination);
    try std.testing.expectEqual(marker_root, stack_map.scratch_pointer_slots & marker_root);
}

test "optimizer compacts function-wide SSA before loop OSR" {
    if (!jit.supported or builtin.cpu.arch != .aarch64) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chunk = bc.Chunk.init(arena.allocator());
    chunk.param_count = 1;
    chunk.local_count = 3;
    const marker = try Value.strAlloc(arena.allocator(), "managed-constant-marker");
    const marker_index = try chunk.addConst(marker);
    const zero = try chunk.addConst(Value.num(0));
    const one = try chunk.addConst(Value.num(1));
    for (0..130) |_| {
        _ = try chunk.emit(.load_local, 0);
        _ = try chunk.emit(.load_const, one);
        _ = try chunk.emit(.add, 0);
        _ = try chunk.emit(.pop, 0);
    }
    _ = try chunk.emit(.load_const, marker_index);
    _ = try chunk.emit(.store_local, 2);
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.load_const, zero);
    _ = try chunk.emit(.store_local, 1);
    _ = try chunk.emit(.pop, 0);
    const to_header = try chunk.emit(.jump, 0);
    const header: u32 = @intCast(chunk.code.items.len);
    chunk.code.items[to_header].a = header;
    _ = try chunk.emit(.load_local, 1);
    _ = try chunk.emit(.load_local, 0);
    _ = try chunk.emit(.lt, 0);
    const to_exit = try chunk.emit(.jump_if_false, 0);
    _ = try chunk.emit(.load_local, 1);
    _ = try chunk.emit(.load_const, one);
    _ = try chunk.emit(.add, 0);
    _ = try chunk.emit(.store_local, 1);
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.jump, header);
    const exit: u32 = @intCast(chunk.code.items.len);
    chunk.code.items[to_exit].a = exit;
    _ = try chunk.emit(.load_local, 1);
    _ = try chunk.emit(.ret, 0);

    var plan = try optimizer.build(&chunk, std.testing.allocator);
    defer plan.deinit();
    try std.testing.expect(plan.graph.nodes.len > jit.numeric_scratch_capacity);
    var compact = try compactSelectedLoopPlan(&plan, std.testing.allocator, false);
    defer compact.deinit();
    try std.testing.expect(compact.graph.nodes.len < jit.numeric_scratch_capacity);

    var compiled = try compile(&chunk);
    defer compiled.deinit();
    try std.testing.expect(!compiled.entry_enabled);
    const osr = compiled.osr orelse return error.TestUnexpectedResult;
    const entry_index = osr.findEntry(header, 3, 0, 0, Value.undef().rawBits()) orelse
        return error.TestUnexpectedResult;
    const entry = osr.entries[entry_index];
    const marker_import = osr.imports[entry.first_import + 2];
    var slots = [_]u64{ Value.num(4).rawBits(), Value.num(0).rawBits(), marker.rawBits() };
    var scratch: [jit.numeric_scratch_capacity]u64 = @splat(0);
    try std.testing.expect(osr.prepareScratch(entry_index, &slots, &.{}, &scratch));
    var steps: u64 = 0;
    var frame = jit.NativeFrame{
        .slots = &slots,
        .scratch = &scratch,
        .steps = &steps,
        .steps_until_checkpoint = 1024,
        .steps_until_budget = 1024,
    };
    try std.testing.expectEqual(jit.ExitStatus.side_exit, compiled.run(&frame));
    try std.testing.expectEqual(@as(usize, exit), frame.exit_ip);
    const point = compiled.deopt.?.points[frame.deopt_index];
    const recovered_i = compiled.deopt.?.values[point.first_value + 1].materialize(&slots, &scratch) orelse
        return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(f64, 4), Value.fromRawBits(recovered_i).asNum());
    const recovered_marker = compiled.deopt.?.values[point.first_value + 2].materialize(&slots, &scratch) orelse
        return error.TestUnexpectedResult;
    try std.testing.expectEqual(marker.rawBits(), recovered_marker);
    const stack_map = compiled.stack_maps.?.forDeopt(frame.deopt_index) orelse
        return error.TestUnexpectedResult;
    const marker_root = @as(u128, 1) << @intCast(marker_import.destination);
    try std.testing.expectEqual(marker_root, stack_map.scratch_pointer_slots & marker_root);
}

test "optimizer loop executes primitive string length without callbacks" {
    if (!jit.supported or builtin.cpu.arch != .aarch64) return error.SkipZigTest;
    const original_parallel = bc.ic_seqlock_enabled.swap(false, .monotonic);
    defer bc.ic_seqlock_enabled.store(original_parallel, .monotonic);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chunk = bc.Chunk.init(arena.allocator());
    chunk.param_count = 2;
    chunk.local_count = 4;
    const zero = try chunk.addConst(Value.num(0));
    const one = try chunk.addConst(Value.num(1));
    const length = try chunk.addName("length");
    _ = try chunk.emit(.load_const, zero);
    _ = try chunk.emit(.store_local, 2);
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.load_const, zero);
    _ = try chunk.emit(.store_local, 3);
    _ = try chunk.emit(.pop, 0);
    const to_header = try chunk.emit(.jump, 0);
    const header: u32 = @intCast(chunk.code.items.len);
    chunk.code.items[to_header].a = header;
    _ = try chunk.emit(.load_local, 2);
    _ = try chunk.emit(.load_local, 1);
    _ = try chunk.emit(.lt, 0);
    const to_exit = try chunk.emit(.jump_if_false, 0);
    _ = try chunk.emit(.load_local, 3);
    _ = try chunk.emit(.load_local, 0);
    const length_ip = try chunk.emit(.get_prop, length);
    _ = try chunk.emit(.add, 0);
    _ = try chunk.emit(.store_local, 3);
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.load_local, 2);
    _ = try chunk.emit(.load_const, one);
    _ = try chunk.emit(.add, 0);
    _ = try chunk.emit(.store_local, 2);
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.jump, header);
    const exit: u32 = @intCast(chunk.code.items.len);
    chunk.code.items[to_exit].a = exit;
    _ = try chunk.emit(.load_local, 3);
    _ = try chunk.emit(.ret, 0);

    var compiled = try compile(&chunk);
    defer compiled.deinit();
    const metadata = compiled.native_operations orelse return error.TestUnexpectedResult;
    var length_operation: ?jit.NativeOperationDescriptor = null;
    for (metadata.descriptors) |descriptor| {
        if (descriptor.origin == length_ip) length_operation = descriptor;
    }
    const descriptor = length_operation orelse return error.TestUnexpectedResult;
    try std.testing.expect(descriptor.flags & jit.NativeOperationDescriptor.numeric_result != 0);

    const osr = compiled.osr orelse return error.TestUnexpectedResult;
    const entry_index = osr.findEntry(header, 4, 0, 0, Value.undef().rawBits()) orelse
        return error.TestUnexpectedResult;
    const text = try Value.strAlloc(arena.allocator(), "a\xf0\x9f\x92\xa9b");
    var slots = [_]u64{
        text.rawBits(),
        Value.num(3).rawBits(),
        Value.num(0).rawBits(),
        Value.num(0).rawBits(),
    };
    var scratch: [jit.numeric_scratch_capacity]u64 = @splat(0);
    try std.testing.expect(osr.prepareScratch(entry_index, &slots, &.{}, &scratch));
    var steps: u64 = 0;
    var frame = jit.NativeFrame{
        .slots = &slots,
        .scratch = &scratch,
        .steps = &steps,
        .steps_until_checkpoint = 1024,
        .steps_until_budget = 1024,
    };
    try std.testing.expectEqual(jit.ExitStatus.side_exit, compiled.run(&frame));
    try std.testing.expectEqual(@as(usize, exit), frame.exit_ip);
    const point = compiled.deopt.?.points[frame.deopt_index];
    const recovered_total = compiled.deopt.?.values[point.first_value + 3].materialize(&slots, &scratch) orelse
        return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(f64, 12), Value.fromRawBits(recovered_total).asNum());

    var array = Object{ .is_array = true };
    try array.appendElement(arena.allocator(), Value.num(1));
    try array.appendElement(arena.allocator(), Value.num(2));
    try array.appendElement(arena.allocator(), Value.num(3));
    slots = .{
        Value.obj(&array).rawBits(),
        Value.num(2).rawBits(),
        Value.num(0).rawBits(),
        Value.num(0).rawBits(),
    };
    try std.testing.expect(osr.prepareScratch(entry_index, &slots, &.{}, &scratch));
    steps = 0;
    try std.testing.expectEqual(jit.ExitStatus.side_exit, compiled.run(&frame));
    try std.testing.expectEqual(@as(usize, exit), frame.exit_ip);
    const array_point = compiled.deopt.?.points[frame.deopt_index];
    const array_total = compiled.deopt.?.values[array_point.first_value + 3].materialize(&slots, &scratch) orelse
        return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(f64, 6), Value.fromRawBits(array_total).asNum());

    const uncached = try Value.strAlloc(arena.allocator(), "oversized-fallback");
    const cell = @constCast(uncached.asStringCell());
    @atomicStore(
        u64,
        &cell.hash,
        (cell.hashState() & ~strcell.utf16_length_mask) | strcell.utf16_length_unknown,
        .monotonic,
    );
    slots = .{
        uncached.rawBits(),
        Value.num(1).rawBits(),
        Value.num(0).rawBits(),
        Value.num(0).rawBits(),
    };
    try std.testing.expect(osr.prepareScratch(entry_index, &slots, &.{}, &scratch));
    steps = 0;
    try std.testing.expectEqual(jit.ExitStatus.side_exit, compiled.run(&frame));
    try std.testing.expectEqual(@as(usize, length_ip), frame.exit_ip);
}

test "optimizer executes guarded uint32 bit and without callbacks" {
    if (!jit.supported or builtin.cpu.arch != .aarch64) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chunk = bc.Chunk.init(arena.allocator());
    chunk.param_count = 2;
    chunk.local_count = 2;
    _ = try chunk.emit(.load_local, 0);
    _ = try chunk.emit(.load_local, 1);
    const bit_and_ip = try chunk.emit(.bit_and, 0);
    _ = try chunk.emit(.ret, 0);

    var compiled = try compile(&chunk);
    defer compiled.deinit();
    const metadata = compiled.native_operations orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 1), metadata.descriptors.len);
    const descriptor = metadata.descriptors[0];
    try std.testing.expectEqual(bit_and_ip, descriptor.origin);
    try std.testing.expectEqual(@as(u16, @backingInt(bc.Op.bit_and)), descriptor.bytecode_op);

    const Context = struct {
        descriptor: jit.NativeOperationDescriptor,
        lhs: u64,
        rhs: u64,
        result: u64,
        calls: u32 = 0,

        fn dispatch(frame: *jit.NativeFrame, operation_id: u32) callconv(.c) u32 {
            const self: *@This() = @ptrCast(@alignCast(frame.operation_context.?));
            if (operation_id != 0 or
                frame.scratch.?[self.descriptor.first_input] != self.lhs or
                frame.scratch.?[self.descriptor.first_input + 1] != self.rhs)
                return @backingInt(jit.NativeOperationStatus.host_trap);
            self.calls += 1;
            frame.operation_value_bits = self.result;
            return @backingInt(jit.NativeOperationStatus.value);
        }
    };
    var coercive_object = Object{};
    var bigint_object = Object{ .is_bigint = true };
    const cases = [_]struct {
        lhs: Value,
        rhs: Value,
        expected: f64,
        direct: bool,
    }{
        .{ .lhs = Value.num(0xffff_ffff), .rhs = Value.num(0x8000_0001), .expected = -2_147_483_647, .direct = true },
        .{ .lhs = Value.num(-0.0), .rhs = Value.num(0xffff_ffff), .expected = 0, .direct = true },
        .{ .lhs = Value.num(-1), .rhs = Value.num(1), .expected = 1, .direct = true },
        .{ .lhs = Value.num(-2_147_483_649.0), .rhs = Value.num(1), .expected = 1, .direct = false },
        .{ .lhs = Value.num(3.5), .rhs = Value.num(1), .expected = 1, .direct = false },
        .{ .lhs = Value.num(std.math.nan(f64)), .rhs = Value.num(1), .expected = 0, .direct = false },
        .{ .lhs = Value.num(std.math.inf(f64)), .rhs = Value.num(1), .expected = 0, .direct = false },
        .{ .lhs = Value.num(0x1_0000_0000), .rhs = Value.num(1), .expected = 0, .direct = false },
        .{ .lhs = Value.boolVal(true), .rhs = Value.num(1), .expected = 1, .direct = false },
        .{ .lhs = Value.obj(&bigint_object), .rhs = Value.obj(&bigint_object), .expected = 1, .direct = false },
        .{ .lhs = Value.obj(&coercive_object), .rhs = Value.num(1), .expected = 1, .direct = false },
    };
    for (cases) |case| {
        var slots = [_]u64{ case.lhs.rawBits(), case.rhs.rawBits() };
        var scratch: [jit.numeric_scratch_capacity]u64 = @splat(0);
        var steps: u64 = 0;
        var context = Context{
            .descriptor = descriptor,
            .lhs = slots[0],
            .rhs = slots[1],
            .result = Value.num(case.expected).rawBits(),
        };
        var frame = jit.NativeFrame{
            .slots = &slots,
            .scratch = &scratch,
            .steps = &steps,
            .operation = Context.dispatch,
            .operation_context = &context,
        };
        try std.testing.expectEqual(jit.ExitStatus.complete, compiled.run(&frame));
        try std.testing.expectEqual(case.expected, Value.fromRawBits(frame.result_bits).asNum());
        try std.testing.expectEqual(@as(u32, if (case.direct) 0 else 1), context.calls);
    }
}

test "optimizer loop stages environment and coercive operations" {
    if (!jit.supported or builtin.cpu.arch != .aarch64) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chunk = bc.Chunk.init(arena.allocator());
    chunk.param_count = 2;
    chunk.local_count = 3;
    const global_name = try chunk.addName("Number");
    const marker = try Value.strAlloc(arena.allocator(), "managed-bitwise-input");
    const zero = try chunk.addConst(Value.num(0));
    const one = try chunk.addConst(Value.num(1));
    _ = try chunk.emit(.load_const, zero);
    _ = try chunk.emit(.store_local, 2);
    _ = try chunk.emit(.pop, 0);
    const to_header = try chunk.emit(.jump, 0);
    const header: u32 = @intCast(chunk.code.items.len);
    chunk.code.items[to_header].a = header;
    _ = try chunk.emit(.load_local, 2);
    _ = try chunk.emit(.load_local, 0);
    _ = try chunk.emit(.lt, 0);
    const to_exit = try chunk.emit(.jump_if_false, 0);
    _ = try chunk.emit(.load_var, global_name);
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.load_local, 1);
    _ = try chunk.emit(.load_const, one);
    _ = try chunk.emit(.bit_and, 0);
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.load_local, 2);
    _ = try chunk.emit(.load_const, one);
    _ = try chunk.emit(.add, 0);
    _ = try chunk.emit(.store_local, 2);
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.jump, header);
    const exit: u32 = @intCast(chunk.code.items.len);
    chunk.code.items[to_exit].a = exit;
    _ = try chunk.emit(.load_local, 2);
    _ = try chunk.emit(.ret, 0);

    var compiled = try compile(&chunk);
    defer compiled.deinit();
    const metadata = compiled.native_operations orelse return error.TestUnexpectedResult;
    var load_descriptor: ?jit.NativeOperationDescriptor = null;
    var bit_descriptor: ?jit.NativeOperationDescriptor = null;
    for (metadata.descriptors) |descriptor| {
        if (descriptor.bytecode_op == @backingInt(bc.Op.load_var)) load_descriptor = descriptor;
        if (descriptor.bytecode_op == @backingInt(bc.Op.bit_and)) bit_descriptor = descriptor;
    }
    const load = load_descriptor orelse return error.TestUnexpectedResult;
    const bit = bit_descriptor orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 0), load.input_count);
    try std.testing.expectEqual(@as(u16, 2), bit.input_count);
    const bit_map = compiled.stack_maps.?.forDeopt(bit.deopt_index) orelse
        return error.TestUnexpectedResult;
    const bit_roots = (@as(u128, 1) << @intCast(bit.first_input)) |
        (@as(u128, 1) << @intCast(bit.first_input + 1));
    try std.testing.expectEqual(bit_roots, bit_map.scratch_pointer_slots & bit_roots);

    const Context = struct {
        metadata: *const jit.NativeOperationMetadata,
        marker_bits: u64,
        load_calls: u32 = 0,
        bit_calls: u32 = 0,
        fail_bitwise: bool = false,

        fn dispatch(frame: *jit.NativeFrame, operation_id: u32) callconv(.c) u32 {
            const self: *@This() = @ptrCast(@alignCast(frame.operation_context.?));
            const operation_index: usize = @intCast(operation_id);
            if (operation_index >= self.metadata.descriptors.len)
                return @backingInt(jit.NativeOperationStatus.host_trap);
            const descriptor = self.metadata.descriptors[operation_index];
            if (descriptor.bytecode_op == @backingInt(bc.Op.load_var)) {
                if (descriptor.input_count != 0 or
                    !std.mem.eql(u8, self.metadata.nameFor(operation_index) orelse return @backingInt(jit.NativeOperationStatus.host_trap), "Number"))
                    return @backingInt(jit.NativeOperationStatus.host_trap);
                self.load_calls += 1;
                frame.operation_value_bits = self.marker_bits;
                return @backingInt(jit.NativeOperationStatus.value);
            }
            if (descriptor.bytecode_op != @backingInt(bc.Op.bit_and) or descriptor.input_count != 2)
                return @backingInt(jit.NativeOperationStatus.host_trap);
            const scratch = frame.scratch.?;
            if (scratch[descriptor.first_input] != self.marker_bits or
                scratch[descriptor.first_input + 1] != Value.num(1).rawBits())
                return @backingInt(jit.NativeOperationStatus.host_trap);
            self.bit_calls += 1;
            frame.operation_value_bits = if (self.fail_bitwise) self.marker_bits else Value.num(1).rawBits();
            return @backingInt(if (self.fail_bitwise)
                jit.NativeOperationStatus.catchable_exception
            else
                jit.NativeOperationStatus.value);
        }
    };

    const osr = compiled.osr orelse return error.TestUnexpectedResult;
    const entry_index = osr.findEntry(header, 3, 0, 0, Value.undef().rawBits()) orelse
        return error.TestUnexpectedResult;
    var slots = [_]u64{ Value.num(4).rawBits(), marker.rawBits(), Value.num(0).rawBits() };
    var scratch: [jit.numeric_scratch_capacity]u64 = @splat(0);
    try std.testing.expect(osr.prepareScratch(entry_index, &slots, &.{}, &scratch));
    var context = Context{ .metadata = metadata, .marker_bits = marker.rawBits() };
    var steps: u64 = 0;
    var frame = jit.NativeFrame{
        .slots = &slots,
        .scratch = &scratch,
        .steps = &steps,
        .steps_until_checkpoint = 1024,
        .steps_until_budget = 1024,
        .operation = Context.dispatch,
        .operation_context = &context,
    };
    try std.testing.expectEqual(jit.ExitStatus.side_exit, compiled.run(&frame));
    try std.testing.expectEqual(@as(usize, exit), frame.exit_ip);
    try std.testing.expectEqual(@as(u32, 4), context.load_calls);
    try std.testing.expectEqual(@as(u32, 4), context.bit_calls);
    const point = compiled.deopt.?.points[frame.deopt_index];
    const recovered_marker = compiled.deopt.?.values[point.first_value + 1].materialize(&slots, &scratch) orelse
        return error.TestUnexpectedResult;
    try std.testing.expectEqual(marker.rawBits(), recovered_marker);

    slots[2] = Value.num(0).rawBits();
    try std.testing.expect(osr.prepareScratch(entry_index, &slots, &.{}, &scratch));
    context.load_calls = 0;
    context.bit_calls = 0;
    context.fail_bitwise = true;
    steps = 0;
    try std.testing.expectEqual(jit.ExitStatus.throw, compiled.run(&frame));
    try std.testing.expectEqual(@as(usize, bit.deopt_index), frame.deopt_index);
    try std.testing.expectEqual(@as(u32, 1), context.load_calls);
    try std.testing.expectEqual(@as(u32, 1), context.bit_calls);
}

test "optimizer loop moving safepoint publishes and rewrites recovery-only local" {
    if (!jit.supported or builtin.cpu.arch != .aarch64) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chunk = bc.Chunk.init(arena.allocator());
    chunk.param_count = 2;
    chunk.local_count = 3;
    const zero = try chunk.addConst(Value.num(0));
    const one = try chunk.addConst(Value.num(1));
    _ = try chunk.emit(.load_const, zero);
    _ = try chunk.emit(.store_local, 2);
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.jump, 4);
    _ = try chunk.emit(.load_local, 2);
    _ = try chunk.emit(.load_local, 0);
    _ = try chunk.emit(.lt, 0);
    _ = try chunk.emit(.jump_if_false, 14);
    _ = try chunk.emit(.load_local, 2);
    _ = try chunk.emit(.load_const, one);
    _ = try chunk.emit(.add, 0);
    _ = try chunk.emit(.store_local, 2);
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.jump, 4);
    _ = try chunk.emit(.load_local, 1);
    _ = try chunk.emit(.ret, 0);

    var compiled = try compile(&chunk);
    defer compiled.deinit();
    try std.testing.expectEqual(@as(u64, 0b101), compiled.required_numeric_slots);
    const osr = compiled.osr orelse return error.TestUnexpectedResult;
    const osr_entry = osr.findEntry(4, 3, 0, 0, Value.undef().rawBits()) orelse
        return error.TestUnexpectedResult;
    const entry = osr.entries[osr_entry];
    const held_import = osr.imports[entry.first_import + 1];
    try std.testing.expectEqual(jit.OsrImportSource.frame_slot, held_import.source);
    try std.testing.expectEqual(@as(u16, 1), held_import.source_index);

    const Callback = struct {
        hits: u32 = 0,
        seen_deopt: usize = std.math.maxInt(usize),
        held_slot: u8,

        fn run(frame: *jit.NativeFrame) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(frame.runtime_context.?));
            self.hits += 1;
            self.seen_deopt = frame.deopt_index;
            frame.scratch.?[self.held_slot] = Value.boolVal(true).rawBits();
            frame.moving_safepoint = null;
        }
    };
    var callback = Callback{ .held_slot = held_import.destination };
    var slots = [_]u64{ Value.num(70).rawBits(), Value.nul().rawBits(), Value.num(0).rawBits() };
    var scratch: [jit.numeric_scratch_capacity]u64 = @splat(0);
    try std.testing.expect(osr.prepareScratch(osr_entry, &slots, &.{}, &scratch));
    var steps: u64 = 0;
    var frame = jit.NativeFrame{
        .slots = &slots,
        .scratch = &scratch,
        .steps = &steps,
        .runtime_context = &callback,
        .moving_safepoint = Callback.run,
        .steps_until_checkpoint = 1024,
        .steps_until_budget = 1024,
    };
    try std.testing.expectEqual(jit.ExitStatus.side_exit, compiled.run(&frame));
    try std.testing.expectEqual(@as(u32, 1), callback.hits);
    const live_map = compiled.stack_maps.?.forDeopt(callback.seen_deopt) orelse
        return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u64, 0), live_map.frame_pointer_slots);
    try std.testing.expectEqual(@as(u128, 1) << @intCast(held_import.destination), live_map.scratch_pointer_slots);
    const exit = compiled.deopt.?.points[frame.deopt_index];
    const held = compiled.deopt.?.values[exit.first_value + 1].materialize(&slots, &scratch) orelse
        return error.TestUnexpectedResult;
    try std.testing.expect(Value.fromRawBits(held).asBool());
}

test "optimizer loop OSR preserves parallel multi-local backedges" {
    if (!jit.supported or builtin.cpu.arch != .aarch64) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chunk = bc.Chunk.init(arena.allocator());
    chunk.param_count = 1;
    chunk.local_count = 4;
    const zero = try chunk.addConst(Value.num(0));
    const one = try chunk.addConst(Value.num(1));
    const ten = try chunk.addConst(Value.num(10));
    const twenty = try chunk.addConst(Value.num(20));
    _ = try chunk.emit(.load_const, zero);
    _ = try chunk.emit(.store_local, 1);
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.load_const, ten);
    _ = try chunk.emit(.store_local, 2);
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.load_const, twenty);
    _ = try chunk.emit(.store_local, 3);
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.jump, 10);
    _ = try chunk.emit(.load_local, 1);
    _ = try chunk.emit(.load_local, 0);
    _ = try chunk.emit(.lt, 0);
    _ = try chunk.emit(.jump_if_false, 26);
    _ = try chunk.emit(.load_local, 2);
    _ = try chunk.emit(.load_local, 3);
    _ = try chunk.emit(.store_local, 2);
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.store_local, 3);
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.load_local, 1);
    _ = try chunk.emit(.load_const, one);
    _ = try chunk.emit(.add, 0);
    _ = try chunk.emit(.store_local, 1);
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.jump, 10);
    _ = try chunk.emit(.load_local, 2);
    _ = try chunk.emit(.ret, 0);

    var compiled = try compile(&chunk);
    defer compiled.deinit();
    const osr = compiled.osr orelse return error.TestUnexpectedResult;
    const entry_index = osr.findEntry(10, 4, 0, 0, Value.undef().rawBits()) orelse
        return error.TestUnexpectedResult;
    var slots = [_]u64{
        Value.num(5).rawBits(),
        Value.num(0).rawBits(),
        Value.num(10).rawBits(),
        Value.num(20).rawBits(),
    };
    var scratch: [jit.numeric_scratch_capacity]u64 = @splat(0);
    try std.testing.expect(osr.prepareScratch(entry_index, &slots, &.{}, &scratch));
    var steps: u64 = 0;
    var frame = jit.NativeFrame{
        .slots = &slots,
        .scratch = &scratch,
        .steps = &steps,
        .steps_until_checkpoint = 1024,
        .steps_until_budget = 1024,
    };
    try std.testing.expectEqual(jit.ExitStatus.side_exit, compiled.run(&frame));
    try std.testing.expectEqual(@as(usize, 26), frame.exit_ip);
    try std.testing.expectEqual(@as(u64, 84), steps);
    const exit = compiled.deopt.?.points[frame.deopt_index];
    const expected = [_]f64{ 5, 5, 20, 10 };
    for (expected, 0..) |value, local| {
        const recovered = compiled.deopt.?.values[exit.first_value + local].materialize(&slots, &scratch) orelse
            return error.TestUnexpectedResult;
        try std.testing.expectEqual(value, Value.fromRawBits(recovered).asNum());
    }

    slots = .{
        Value.num(5).rawBits(),
        Value.num(0).rawBits(),
        Value.num(10).rawBits(),
        Value.num(20).rawBits(),
    };
    try std.testing.expect(osr.prepareScratch(entry_index, &slots, &.{}, &scratch));
    frame.steps_until_checkpoint = compiled.bytecode_steps * 2 + 1;
    steps = 0;
    try std.testing.expectEqual(jit.ExitStatus.side_exit, compiled.run(&frame));
    try std.testing.expectEqual(@as(usize, 10), frame.exit_ip);
    try std.testing.expectEqual(@as(u64, 32), steps);
    const checkpoint = compiled.deopt.?.points[frame.deopt_index];
    const checkpoint_expected = [_]f64{ 5, 2, 10, 20 };
    for (checkpoint_expected, 0..) |value, local| {
        const recovered = compiled.deopt.?.values[checkpoint.first_value + local].materialize(&slots, &scratch) orelse
            return error.TestUnexpectedResult;
        try std.testing.expectEqual(value, Value.fromRawBits(recovered).asNum());
    }
}

test "optimizer loop OSR executes an equal-cost nested branch" {
    if (!jit.supported or builtin.cpu.arch != .aarch64) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chunk = bc.Chunk.init(arena.allocator());
    chunk.param_count = 1;
    chunk.local_count = 3;
    const zero = try chunk.addConst(Value.num(0));
    const one = try chunk.addConst(Value.num(1));
    const two = try chunk.addConst(Value.num(2));
    const ten = try chunk.addConst(Value.num(10));
    _ = try chunk.emit(.load_const, zero);
    _ = try chunk.emit(.store_local, 1);
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.load_const, zero);
    _ = try chunk.emit(.store_local, 2);
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.jump, 7);
    _ = try chunk.emit(.load_local, 1);
    _ = try chunk.emit(.load_local, 0);
    _ = try chunk.emit(.lt, 0);
    _ = try chunk.emit(.jump_if_false, 33);
    _ = try chunk.emit(.load_local, 1);
    _ = try chunk.emit(.load_const, two);
    _ = try chunk.emit(.lt, 0);
    _ = try chunk.emit(.jump_if_false, 21);
    _ = try chunk.emit(.load_local, 2);
    _ = try chunk.emit(.load_const, ten);
    _ = try chunk.emit(.add, 0);
    _ = try chunk.emit(.store_local, 2);
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.jump, 27);
    _ = try chunk.emit(.load_local, 2);
    _ = try chunk.emit(.load_const, one);
    _ = try chunk.emit(.add, 0);
    _ = try chunk.emit(.store_local, 2);
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.jump, 27);
    _ = try chunk.emit(.load_local, 1);
    _ = try chunk.emit(.load_const, one);
    _ = try chunk.emit(.add, 0);
    _ = try chunk.emit(.store_local, 1);
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.jump, 7);
    _ = try chunk.emit(.load_local, 2);
    _ = try chunk.emit(.ret, 0);

    var compiled = try compile(&chunk);
    defer compiled.deinit();
    try std.testing.expectEqual(@as(u32, 20), compiled.bytecode_steps);
    const osr = compiled.osr orelse return error.TestUnexpectedResult;
    const entry_index = osr.findEntry(7, 3, 0, 0, Value.undef().rawBits()) orelse
        return error.TestUnexpectedResult;
    var slots = [_]u64{
        Value.num(4).rawBits(),
        Value.num(0).rawBits(),
        Value.num(0).rawBits(),
    };
    var scratch: [jit.numeric_scratch_capacity]u64 = @splat(0);
    try std.testing.expect(osr.prepareScratch(entry_index, &slots, &.{}, &scratch));
    var steps: u64 = 0;
    var frame = jit.NativeFrame{
        .slots = &slots,
        .scratch = &scratch,
        .steps = &steps,
        .steps_until_checkpoint = 1024,
        .steps_until_budget = 1024,
    };
    try std.testing.expectEqual(jit.ExitStatus.side_exit, compiled.run(&frame));
    try std.testing.expectEqual(@as(usize, 33), frame.exit_ip);
    try std.testing.expectEqual(@as(u64, 84), steps);
    const exit = compiled.deopt.?.points[frame.deopt_index];
    const expected = [_]f64{ 4, 4, 22 };
    for (expected, 0..) |value, local| {
        const recovered = compiled.deopt.?.values[exit.first_value + local].materialize(&slots, &scratch) orelse
            return error.TestUnexpectedResult;
        try std.testing.expectEqual(value, Value.fromRawBits(recovered).asNum());
    }

    slots = .{
        Value.num(4).rawBits(),
        Value.num(0).rawBits(),
        Value.num(0).rawBits(),
    };
    try std.testing.expect(osr.prepareScratch(entry_index, &slots, &.{}, &scratch));
    frame.steps_until_checkpoint = compiled.bytecode_steps * 2 + 1;
    steps = 0;
    try std.testing.expectEqual(jit.ExitStatus.side_exit, compiled.run(&frame));
    try std.testing.expectEqual(@as(usize, 7), frame.exit_ip);
    try std.testing.expectEqual(@as(u64, 40), steps);
    const checkpoint = compiled.deopt.?.points[frame.deopt_index];
    const checkpoint_expected = [_]f64{ 4, 2, 20 };
    for (checkpoint_expected, 0..) |value, local| {
        const recovered = compiled.deopt.?.values[checkpoint.first_value + local].materialize(&slots, &scratch) orelse
            return error.TestUnexpectedResult;
        try std.testing.expectEqual(value, Value.fromRawBits(recovered).asNum());
    }
}

fn makeUnequalNestedLoopChunk(allocator: std.mem.Allocator, pad_true: bool) !bc.Chunk {
    var chunk = bc.Chunk.init(allocator);
    chunk.param_count = 1;
    chunk.local_count = 3;
    const zero = try chunk.addConst(Value.num(0));
    const one = try chunk.addConst(Value.num(1));
    const two = try chunk.addConst(Value.num(2));
    const ten = try chunk.addConst(Value.num(10));
    _ = try chunk.emit(.load_const, zero);
    _ = try chunk.emit(.store_local, 1);
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.load_const, zero);
    _ = try chunk.emit(.store_local, 2);
    _ = try chunk.emit(.pop, 0);
    const enter_loop = try chunk.emit(.jump, 0);

    const header: u32 = @intCast(chunk.code.items.len);
    chunk.code.items[enter_loop].a = header;
    _ = try chunk.emit(.load_local, 1);
    _ = try chunk.emit(.load_local, 0);
    _ = try chunk.emit(.lt, 0);
    const leave_loop = try chunk.emit(.jump_if_false, 0);
    _ = try chunk.emit(.load_local, 1);
    _ = try chunk.emit(.load_const, two);
    _ = try chunk.emit(.lt, 0);
    const take_false = try chunk.emit(.jump_if_false, 0);

    _ = try chunk.emit(.load_local, 2);
    _ = try chunk.emit(.load_const, ten);
    _ = try chunk.emit(.add, 0);
    _ = try chunk.emit(.store_local, 2);
    _ = try chunk.emit(.pop, 0);
    if (pad_true) {
        _ = try chunk.emit(.load_const, zero);
        _ = try chunk.emit(.pop, 0);
    }
    const true_to_merge = try chunk.emit(.jump, 0);

    const false_start: u32 = @intCast(chunk.code.items.len);
    chunk.code.items[take_false].a = false_start;
    _ = try chunk.emit(.load_local, 2);
    _ = try chunk.emit(.load_const, one);
    _ = try chunk.emit(.add, 0);
    _ = try chunk.emit(.store_local, 2);
    _ = try chunk.emit(.pop, 0);
    if (!pad_true) {
        _ = try chunk.emit(.load_const, zero);
        _ = try chunk.emit(.pop, 0);
    }
    const false_to_merge = try chunk.emit(.jump, 0);

    const merge: u32 = @intCast(chunk.code.items.len);
    chunk.code.items[true_to_merge].a = merge;
    chunk.code.items[false_to_merge].a = merge;
    _ = try chunk.emit(.load_local, 1);
    _ = try chunk.emit(.load_const, one);
    _ = try chunk.emit(.add, 0);
    _ = try chunk.emit(.store_local, 1);
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.jump, header);

    const exit: u32 = @intCast(chunk.code.items.len);
    chunk.code.items[leave_loop].a = exit;
    _ = try chunk.emit(.load_local, 2);
    _ = try chunk.emit(.ret, 0);
    return chunk;
}

test "optimizer loop OSR accounts unequal nested branch paths" {
    if (!jit.supported or builtin.cpu.arch != .aarch64) return error.SkipZigTest;
    for ([_]bool{ true, false }) |pad_true| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var chunk = try makeUnequalNestedLoopChunk(arena.allocator(), pad_true);
        var compiled = try compile(&chunk);
        defer compiled.deinit();
        try std.testing.expectEqual(@as(u32, 22), compiled.bytecode_steps);
        const osr = compiled.osr orelse return error.TestUnexpectedResult;
        const entry_index = osr.findEntry(7, 3, 0, 0, Value.undef().rawBits()) orelse
            return error.TestUnexpectedResult;
        var slots = [_]u64{
            Value.num(4).rawBits(),
            Value.num(0).rawBits(),
            Value.num(0).rawBits(),
        };
        var scratch: [jit.numeric_scratch_capacity]u64 = @splat(0);
        try std.testing.expect(osr.prepareScratch(entry_index, &slots, &.{}, &scratch));
        var steps: u64 = 0;
        var frame = jit.NativeFrame{
            .slots = &slots,
            .scratch = &scratch,
            .steps = &steps,
            .steps_until_checkpoint = 1024,
            .steps_until_budget = 1024,
        };
        try std.testing.expectEqual(jit.ExitStatus.side_exit, compiled.run(&frame));
        try std.testing.expectEqual(@as(u64, 88), steps);
        const complete_exit = compiled.deopt.?.points[frame.deopt_index];
        try std.testing.expectEqual(@as(f64, 22), Value.fromRawBits(
            compiled.deopt.?.values[complete_exit.first_value + 2].materialize(&slots, &scratch) orelse
                return error.TestUnexpectedResult,
        ).asNum());

        slots = .{ Value.num(4).rawBits(), Value.num(0).rawBits(), Value.num(0).rawBits() };
        try std.testing.expect(osr.prepareScratch(entry_index, &slots, &.{}, &scratch));
        frame.steps_until_checkpoint = 43;
        steps = 0;
        try std.testing.expectEqual(jit.ExitStatus.side_exit, compiled.run(&frame));
        const true_checkpoint = compiled.deopt.?.points[frame.deopt_index];
        const expected_true_steps: u64 = if (pad_true) 22 else 40;
        const expected_true_i: f64 = if (pad_true) 1 else 2;
        try std.testing.expectEqual(expected_true_steps, steps);
        try std.testing.expectEqual(expected_true_i, Value.fromRawBits(
            compiled.deopt.?.values[true_checkpoint.first_value + 1].materialize(&slots, &scratch) orelse
                return error.TestUnexpectedResult,
        ).asNum());

        slots = .{ Value.num(4).rawBits(), Value.num(2).rawBits(), Value.num(20).rawBits() };
        try std.testing.expect(osr.prepareScratch(entry_index, &slots, &.{}, &scratch));
        frame.steps_until_checkpoint = 43;
        steps = 0;
        try std.testing.expectEqual(jit.ExitStatus.side_exit, compiled.run(&frame));
        const false_checkpoint = compiled.deopt.?.points[frame.deopt_index];
        const expected_false_steps: u64 = if (pad_true) 40 else 22;
        const expected_false_i: f64 = if (pad_true) 4 else 3;
        try std.testing.expectEqual(expected_false_steps, steps);
        try std.testing.expectEqual(expected_false_i, Value.fromRawBits(
            compiled.deopt.?.values[false_checkpoint.first_value + 1].materialize(&slots, &scratch) orelse
                return error.TestUnexpectedResult,
        ).asNum());
    }
}

fn makeTwoLatchLoopChunk(allocator: std.mem.Allocator) !bc.Chunk {
    var chunk = bc.Chunk.init(allocator);
    chunk.param_count = 1;
    chunk.local_count = 3;
    const zero = try chunk.addConst(Value.num(0));
    const one = try chunk.addConst(Value.num(1));
    const two = try chunk.addConst(Value.num(2));
    const ten = try chunk.addConst(Value.num(10));
    _ = try chunk.emit(.load_const, zero);
    _ = try chunk.emit(.store_local, 1);
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.load_const, zero);
    _ = try chunk.emit(.store_local, 2);
    _ = try chunk.emit(.pop, 0);
    const enter_loop = try chunk.emit(.jump, 0);

    const header: u32 = @intCast(chunk.code.items.len);
    chunk.code.items[enter_loop].a = header;
    _ = try chunk.emit(.load_local, 1);
    _ = try chunk.emit(.load_local, 0);
    _ = try chunk.emit(.lt, 0);
    const leave_loop = try chunk.emit(.jump_if_false, 0);
    _ = try chunk.emit(.load_local, 1);
    _ = try chunk.emit(.load_const, two);
    _ = try chunk.emit(.lt, 0);
    const take_false = try chunk.emit(.jump_if_false, 0);

    _ = try chunk.emit(.load_local, 2);
    _ = try chunk.emit(.load_const, ten);
    _ = try chunk.emit(.add, 0);
    _ = try chunk.emit(.store_local, 2);
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.load_local, 1);
    _ = try chunk.emit(.load_const, one);
    _ = try chunk.emit(.add, 0);
    _ = try chunk.emit(.store_local, 1);
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.jump, header);

    const false_start: u32 = @intCast(chunk.code.items.len);
    chunk.code.items[take_false].a = false_start;
    _ = try chunk.emit(.load_local, 2);
    _ = try chunk.emit(.load_const, one);
    _ = try chunk.emit(.add, 0);
    _ = try chunk.emit(.store_local, 2);
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.load_local, 1);
    _ = try chunk.emit(.load_const, one);
    _ = try chunk.emit(.add, 0);
    _ = try chunk.emit(.store_local, 1);
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.jump, header);

    const exit: u32 = @intCast(chunk.code.items.len);
    chunk.code.items[leave_loop].a = exit;
    _ = try chunk.emit(.load_local, 2);
    _ = try chunk.emit(.ret, 0);
    return chunk;
}

test "optimizer loop OSR executes independent branch latches" {
    if (!jit.supported or builtin.cpu.arch != .aarch64) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chunk = try makeTwoLatchLoopChunk(arena.allocator());
    var compiled = try compileObserved(&chunk);
    defer compiled.deinit();
    try std.testing.expectEqual(@as(u32, 19), compiled.bytecode_steps);
    const osr = compiled.osr orelse return error.TestUnexpectedResult;
    const entry_index = osr.findEntry(7, 3, 0, 0, Value.undef().rawBits()) orelse
        return error.TestUnexpectedResult;
    var slots = [_]u64{ Value.num(4).rawBits(), Value.num(0).rawBits(), Value.num(0).rawBits() };
    var scratch: [jit.numeric_scratch_capacity]u64 = @splat(0);
    try std.testing.expect(osr.prepareScratch(entry_index, &slots, &.{}, &scratch));
    var steps: u64 = 0;
    var frame = jit.NativeFrame{
        .slots = &slots,
        .scratch = &scratch,
        .steps = &steps,
        .steps_until_checkpoint = 1024,
        .steps_until_budget = 1024,
    };
    try std.testing.expectEqual(jit.ExitStatus.side_exit, compiled.run(&frame));
    try std.testing.expectEqual(@as(usize, 37), frame.exit_ip);
    try std.testing.expectEqual(@as(u64, 80), steps);
    const pc_map = compiled.native_pc_map orelse return error.TestUnexpectedResult;
    for (pc_map.entries) |entry| {
        if (entry.bytecode_offset == @as(u32, @intCast(frame.exit_ip))) break;
    } else return error.TestUnexpectedResult;
    const exit = compiled.deopt.?.points[frame.deopt_index];
    try std.testing.expectEqual(@as(f64, 4), Value.fromRawBits(
        compiled.deopt.?.values[exit.first_value + 1].materialize(&slots, &scratch) orelse
            return error.TestUnexpectedResult,
    ).asNum());
    try std.testing.expectEqual(@as(f64, 22), Value.fromRawBits(
        compiled.deopt.?.values[exit.first_value + 2].materialize(&slots, &scratch) orelse
            return error.TestUnexpectedResult,
    ).asNum());
}

fn makeConditionalBreakLoopChunk(allocator: std.mem.Allocator) !bc.Chunk {
    var chunk = bc.Chunk.init(allocator);
    chunk.param_count = 1;
    chunk.local_count = 3;
    const zero = try chunk.addConst(Value.num(0));
    const one = try chunk.addConst(Value.num(1));
    const two = try chunk.addConst(Value.num(2));
    _ = try chunk.emit(.load_const, zero);
    _ = try chunk.emit(.store_local, 1);
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.load_const, zero);
    _ = try chunk.emit(.store_local, 2);
    _ = try chunk.emit(.pop, 0);
    const enter_loop = try chunk.emit(.jump, 0);

    const header: u32 = @intCast(chunk.code.items.len);
    chunk.code.items[enter_loop].a = header;
    _ = try chunk.emit(.load_local, 1);
    _ = try chunk.emit(.load_local, 0);
    _ = try chunk.emit(.lt, 0);
    const leave_loop = try chunk.emit(.jump_if_false, 0);
    _ = try chunk.emit(.load_local, 1);
    _ = try chunk.emit(.load_const, two);
    _ = try chunk.emit(.eq, 0);
    const keep_running = try chunk.emit(.jump_if_false, 0);
    const break_jump = try chunk.emit(.jump, 0);

    const body: u32 = @intCast(chunk.code.items.len);
    chunk.code.items[keep_running].a = body;
    _ = try chunk.emit(.load_local, 2);
    _ = try chunk.emit(.load_const, one);
    _ = try chunk.emit(.add, 0);
    _ = try chunk.emit(.store_local, 2);
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.load_local, 1);
    _ = try chunk.emit(.load_const, one);
    _ = try chunk.emit(.add, 0);
    _ = try chunk.emit(.store_local, 1);
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.jump, header);

    const exit: u32 = @intCast(chunk.code.items.len);
    chunk.code.items[leave_loop].a = exit;
    chunk.code.items[break_jump].a = exit;
    _ = try chunk.emit(.load_local, 2);
    _ = try chunk.emit(.ret, 0);
    return chunk;
}

test "optimizer loop OSR side exits a conditional break edge" {
    if (!jit.supported or builtin.cpu.arch != .aarch64) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chunk = try makeConditionalBreakLoopChunk(arena.allocator());
    var compiled = try compile(&chunk);
    defer compiled.deinit();
    try std.testing.expectEqual(@as(u32, 19), compiled.bytecode_steps);
    const osr = compiled.osr orelse return error.TestUnexpectedResult;
    const entry_index = osr.findEntry(7, 3, 0, 0, Value.undef().rawBits()) orelse
        return error.TestUnexpectedResult;
    var slots = [_]u64{ Value.num(5).rawBits(), Value.num(0).rawBits(), Value.num(0).rawBits() };
    var scratch: [jit.numeric_scratch_capacity]u64 = @splat(0);
    try std.testing.expect(osr.prepareScratch(entry_index, &slots, &.{}, &scratch));
    var steps: u64 = 0;
    var frame = jit.NativeFrame{
        .slots = &slots,
        .scratch = &scratch,
        .steps = &steps,
        .steps_until_checkpoint = 1024,
        .steps_until_budget = 1024,
    };
    try std.testing.expectEqual(jit.ExitStatus.side_exit, compiled.run(&frame));
    try std.testing.expectEqual(@as(usize, 27), frame.exit_ip);
    try std.testing.expectEqual(@as(u64, 47), steps);
    const exit = compiled.deopt.?.points[frame.deopt_index];
    try std.testing.expectEqual(@as(f64, 2), Value.fromRawBits(
        compiled.deopt.?.values[exit.first_value + 1].materialize(&slots, &scratch) orelse
            return error.TestUnexpectedResult,
    ).asNum());
    try std.testing.expectEqual(@as(f64, 2), Value.fromRawBits(
        compiled.deopt.?.values[exit.first_value + 2].materialize(&slots, &scratch) orelse
            return error.TestUnexpectedResult,
    ).asNum());
}

fn makeMultiExitLoopChunk(allocator: std.mem.Allocator) !bc.Chunk {
    var chunk = bc.Chunk.init(allocator);
    chunk.param_count = 1;
    chunk.local_count = 3;
    const zero = try chunk.addConst(Value.num(0));
    const one = try chunk.addConst(Value.num(1));
    const two = try chunk.addConst(Value.num(2));
    const ninety_nine = try chunk.addConst(Value.num(99));
    _ = try chunk.emit(.load_const, zero);
    _ = try chunk.emit(.store_local, 1);
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.load_const, zero);
    _ = try chunk.emit(.store_local, 2);
    _ = try chunk.emit(.pop, 0);
    const enter_loop = try chunk.emit(.jump, 0);

    const header: u32 = @intCast(chunk.code.items.len);
    chunk.code.items[enter_loop].a = header;
    _ = try chunk.emit(.load_local, 1);
    _ = try chunk.emit(.load_local, 0);
    _ = try chunk.emit(.lt, 0);
    const leave_loop = try chunk.emit(.jump_if_false, 0);

    _ = try chunk.emit(.load_local, 1);
    _ = try chunk.emit(.load_const, two);
    _ = try chunk.emit(.eq, 0);
    const continue_first = try chunk.emit(.jump_if_false, 0);
    const first_break = try chunk.emit(.jump, 0);

    const second_guard: u32 = @intCast(chunk.code.items.len);
    chunk.code.items[continue_first].a = second_guard;
    _ = try chunk.emit(.load_local, 2);
    _ = try chunk.emit(.load_const, ninety_nine);
    _ = try chunk.emit(.eq, 0);
    const continue_second = try chunk.emit(.jump_if_false, 0);
    const second_break = try chunk.emit(.jump, 0);

    const body: u32 = @intCast(chunk.code.items.len);
    chunk.code.items[continue_second].a = body;
    _ = try chunk.emit(.load_local, 2);
    _ = try chunk.emit(.load_const, one);
    _ = try chunk.emit(.add, 0);
    _ = try chunk.emit(.store_local, 2);
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.load_local, 1);
    _ = try chunk.emit(.load_const, one);
    _ = try chunk.emit(.add, 0);
    _ = try chunk.emit(.store_local, 1);
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.jump, header);

    const exit: u32 = @intCast(chunk.code.items.len);
    chunk.code.items[leave_loop].a = exit;
    chunk.code.items[first_break].a = exit;
    chunk.code.items[second_break].a = exit;
    _ = try chunk.emit(.load_local, 2);
    _ = try chunk.emit(.ret, 0);
    return chunk;
}

test "optimizer loop OSR side exits either guard in a multi-exit chain" {
    if (!jit.supported or builtin.cpu.arch != .aarch64) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chunk = try makeMultiExitLoopChunk(arena.allocator());
    var compiled = try compile(&chunk);
    defer compiled.deinit();
    try std.testing.expectEqual(@as(u32, 23), compiled.bytecode_steps);
    try std.testing.expectEqual(@as(usize, 5), compiled.deopt.?.points.len);
    const osr = compiled.osr orelse return error.TestUnexpectedResult;
    const entry_index = osr.findEntry(7, 3, 0, 0, Value.undef().rawBits()) orelse
        return error.TestUnexpectedResult;
    var scratch: [jit.numeric_scratch_capacity]u64 = @splat(0);

    var slots = [_]u64{ Value.num(5).rawBits(), Value.num(0).rawBits(), Value.num(0).rawBits() };
    try std.testing.expect(osr.prepareScratch(entry_index, &slots, &.{}, &scratch));
    var steps: u64 = 0;
    var frame = jit.NativeFrame{
        .slots = &slots,
        .scratch = &scratch,
        .steps = &steps,
        .steps_until_checkpoint = 1024,
        .steps_until_budget = 1024,
    };
    try std.testing.expectEqual(jit.ExitStatus.side_exit, compiled.run(&frame));
    try std.testing.expectEqual(@as(usize, 32), frame.exit_ip);
    try std.testing.expectEqual(@as(u64, 55), steps);
    var exit = compiled.deopt.?.points[frame.deopt_index];
    try std.testing.expectEqual(@as(f64, 2), Value.fromRawBits(
        compiled.deopt.?.values[exit.first_value + 1].materialize(&slots, &scratch) orelse
            return error.TestUnexpectedResult,
    ).asNum());
    try std.testing.expectEqual(@as(f64, 2), Value.fromRawBits(
        compiled.deopt.?.values[exit.first_value + 2].materialize(&slots, &scratch) orelse
            return error.TestUnexpectedResult,
    ).asNum());

    slots = .{ Value.num(5).rawBits(), Value.num(1).rawBits(), Value.num(99).rawBits() };
    try std.testing.expect(osr.prepareScratch(entry_index, &slots, &.{}, &scratch));
    steps = 0;
    frame.steps_until_checkpoint = 1024;
    frame.steps_until_budget = 1024;
    try std.testing.expectEqual(jit.ExitStatus.side_exit, compiled.run(&frame));
    try std.testing.expectEqual(@as(usize, 32), frame.exit_ip);
    try std.testing.expectEqual(@as(u64, 13), steps);
    exit = compiled.deopt.?.points[frame.deopt_index];
    try std.testing.expectEqual(@as(f64, 1), Value.fromRawBits(
        compiled.deopt.?.values[exit.first_value + 1].materialize(&slots, &scratch) orelse
            return error.TestUnexpectedResult,
    ).asNum());
    try std.testing.expectEqual(@as(f64, 99), Value.fromRawBits(
        compiled.deopt.?.values[exit.first_value + 2].materialize(&slots, &scratch) orelse
            return error.TestUnexpectedResult,
    ).asNum());
}

fn makeIrreducibleLoopChunk(allocator: std.mem.Allocator, padding: usize) !bc.Chunk {
    var chunk = bc.Chunk.init(allocator);
    chunk.param_count = 1;
    chunk.local_count = 1;
    const one = try chunk.addConst(Value.num(1));
    for (0..padding) |_| {
        _ = try chunk.emit(.load_local, 0);
        _ = try chunk.emit(.load_const, one);
        _ = try chunk.emit(.add, 0);
        _ = try chunk.emit(.pop, 0);
    }
    _ = try chunk.emit(.load_local, 0);
    const enter_second = try chunk.emit(.jump_if_false, 0);

    const first: u32 = @intCast(chunk.code.items.len);
    _ = try chunk.emit(.load_local, 0);
    const leave_first = try chunk.emit(.jump_if_false, 0);
    const first_to_second = try chunk.emit(.jump, 0);

    const second: u32 = @intCast(chunk.code.items.len);
    chunk.code.items[enter_second].a = second;
    chunk.code.items[first_to_second].a = second;
    _ = try chunk.emit(.load_local, 0);
    const leave_second = try chunk.emit(.jump_if_false, 0);
    _ = try chunk.emit(.jump, first);

    const exit: u32 = @intCast(chunk.code.items.len);
    chunk.code.items[leave_first].a = exit;
    chunk.code.items[leave_second].a = exit;
    _ = try chunk.emit(.load_local, 0);
    _ = try chunk.emit(.ret, 0);
    return chunk;
}

test "optimizer loop OSR rejects an irreducible two-entry region" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chunk = try makeIrreducibleLoopChunk(arena.allocator(), 0);
    try std.testing.expectError(error.UnsupportedChunk, compile(&chunk));
}

test "optimizer compaction preserves irreducible two-entry rejection" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chunk = try makeIrreducibleLoopChunk(arena.allocator(), 130);
    var plan = try optimizer.build(&chunk, std.testing.allocator);
    defer plan.deinit();
    try std.testing.expect(plan.graph.nodes.len > jit.numeric_scratch_capacity);
    try std.testing.expectError(error.UnsupportedChunk, compactSelectedLoopPlan(&plan, std.testing.allocator, false));
    try std.testing.expectError(error.UnsupportedChunk, compile(&chunk));
}

fn lowerActivationReadForTest(allocator: std.mem.Allocator, op: bc.Op) !Program {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var chunk = bc.Chunk.init(arena.allocator());
    _ = try chunk.emit(op, 0);
    _ = try chunk.emit(.ret, 0);
    var plan = try optimizer.build(&chunk, allocator);
    defer plan.deinit();
    try std.testing.expectEqual(@as(usize, 1), plan.graph.nodes.len);
    try std.testing.expect(plan.graph.nodes[0].may_have_effect);
    return lower(&chunk, &plan, allocator);
}

test "optimizer activation reads lower as rooted zero-input effects with OOM cleanup" {
    for ([_]bc.Op{ .load_this, .load_new_target }) |op| {
        var program = try lowerActivationReadForTest(std.testing.allocator, op);
        defer program.deinit();
        try program.verify();
        try std.testing.expect(program.side_exit == null);
        try std.testing.expectEqual(@as(usize, 1), program.native_operations.len);
        const descriptor = program.native_operations[0];
        try std.testing.expectEqual(@as(u16, @backingInt(op)), descriptor.bytecode_op);
        try std.testing.expectEqual(@as(u16, 0), descriptor.input_count);
        try std.testing.expectEqual(@as(u16, 1), descriptor.step_delta);
        const exit = program.deopt_points[program.deopt_points.len - 1];
        try std.testing.expectEqual(@as(u16, 1), exit.stack_count);
        const recovered = program.deopt_values[exit.first_value + exit.local_count];
        try std.testing.expectEqual(jit.RecoverySource.scratch_slot, recovered.source);
        try std.testing.expect(program.stack_maps[program.stack_maps.len - 1].scratch_pointer_slots &
            (@as(u128, 1) << @intCast(recovered.index)) != 0);
        const Probe = struct {
            fn run(allocator: std.mem.Allocator, operation: bc.Op) !void {
                var lowered = try lowerActivationReadForTest(allocator, operation);
                defer lowered.deinit();
            }
        };
        try std.testing.checkAllAllocationFailures(allocationFailureBackingForTesting(), Probe.run, .{op});
    }
}

test "optimizer captured binding effects retain exact coordinates" {
    for ([_]bc.Op{ .load_upval, .load_upval_mapped, .load_upval_lexical, .store_upval, .store_upval_mapped, .store_upval_lexical }) |op| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var chunk = bc.Chunk.init(arena.allocator());
        const write = op == .store_upval or op == .store_upval_mapped or op == .store_upval_lexical;
        chunk.param_count = if (write) 1 else 0;
        chunk.local_count = chunk.param_count;
        if (write) _ = try chunk.emit(.load_local, 0);
        _ = try chunk.emitAB(op, 2, 3);
        _ = try chunk.emit(.ret, 0);
        var plan = try optimizer.build(&chunk, std.testing.allocator);
        defer plan.deinit();
        var program = lower(&chunk, &plan, std.testing.allocator) catch |err| {
            std.debug.print("{s}: {s}\n", .{ @tagName(op), @errorName(err) });
            return err;
        };
        defer program.deinit();
        try program.verify();
        try std.testing.expect(program.side_exit == null);
        try std.testing.expectEqual(@as(usize, 1), program.native_operations.len);
        try std.testing.expectEqual(@as(u32, 2), program.native_operations[0].operand_a);
        try std.testing.expectEqual(@as(u32, 3), program.native_operations[0].operand_b);
        try std.testing.expectEqual(@as(u16, if (write) 1 else 0), program.native_operations[0].input_count);
    }
}

fn allocationFailureBackingForTesting() std.mem.Allocator {
    // ArrayList remapping depends on adjacent free storage. Make every resize
    // an allocation so failure replay covers a deterministic growth sequence.
    return .{ .ptr = std.testing.allocator.ptr, .vtable = &.{
        .alloc = std.testing.allocator.vtable.alloc,
        .resize = std.mem.Allocator.noResize,
        .remap = std.mem.Allocator.noRemap,
        .free = std.testing.allocator.vtable.free,
    } };
}

fn lowerCaptureForTesting(allocator: std.mem.Allocator, op: bc.Op) !Program {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var chunk = bc.Chunk.init(arena.allocator());
    const write = op == .store_upval or op == .store_upval_mapped or op == .store_upval_lexical;
    chunk.param_count = if (write) 1 else 0;
    chunk.local_count = chunk.param_count;
    if (write) _ = try chunk.emit(.load_local, 0);
    _ = try chunk.emitAB(op, 2, 3);
    _ = try chunk.emit(.ret, 0);
    var plan = try optimizer.build(&chunk, allocator);
    defer plan.deinit();
    return lower(&chunk, &plan, allocator);
}

test "optimizer captured binding allocation failures release effect and recovery tables" {
    const Probe = struct {
        fn run(allocator: std.mem.Allocator, op: bc.Op) !void {
            var program = try lowerCaptureForTesting(allocator, op);
            defer program.deinit();
        }
    };
    for ([_]bc.Op{ .load_upval, .load_upval_mapped, .load_upval_lexical, .store_upval, .store_upval_mapped, .store_upval_lexical }) |op|
        try std.testing.checkAllAllocationFailures(allocationFailureBackingForTesting(), Probe.run, .{op});
}

fn lowerEnvironmentForTesting(allocator: std.mem.Allocator, op: bc.Op, flags: u32) !Program {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chunk = bc.Chunk.init(arena.allocator());
    const name = try chunk.addName("environmentProbe");
    try chunk.binding_reference_plans.append(arena.allocator(), .{ .name_index = name, .environment_depth = bc.delete_name_full_environment_depth, .fallback = .{ .op = .store_local, .a = 0 } });
    const annex = try arena.allocator().alloc(bc.EnvironmentDeclarations.AnnexB, 1);
    annex[0] = .{ .name = "environmentProbe", .create_binding = true };
    chunk.environment_declarations.annex_b = annex;
    const input = op == .store_var or op == .def_var or op == .def_lex or op == .store_binding_ref;
    chunk.param_count = if (input) 1 else 0;
    chunk.local_count = chunk.param_count;
    if (input) _ = try chunk.emit(.load_local, 0);
    _ = try chunk.emitAB(op, 0, flags);
    if (op == .load_binding_ref and flags & bc.binding_ref_load_with_base != 0) _ = try chunk.emit(.pop, 0);
    if (op == .load_binding_ref or op == .load_var_or_undef or op == .store_var) _ = try chunk.emit(.ret, 0) else _ = try chunk.emit(.ret_undef, 0);
    var plan = try optimizer.build(&chunk, allocator);
    defer plan.deinit();
    return lower(&chunk, &plan, allocator);
}

test "optimizer environment binding metadata covers declarations references and receiver roots" {
    const cases = [_]struct { op: bc.Op, flags: u32 = 0 }{
        .{ .op = .load_var_or_undef },                                        .{ .op = .store_var },
        .{ .op = .def_var, .flags = 0 },                                      .{ .op = .def_var, .flags = 1 },
        .{ .op = .def_var, .flags = 2 },                                      .{ .op = .def_var, .flags = 3 },
        .{ .op = .def_lex, .flags = 0 },                                      .{ .op = .def_lex, .flags = 1 },
        .{ .op = .def_lex, .flags = 2 },                                      .{ .op = .def_lex, .flags = 3 },
        .{ .op = .def_lex, .flags = 4 },                                      .{ .op = .init_declarations },
        .{ .op = .copy_annex_b },                                             .{ .op = .resolve_binding_ref },
        .{ .op = .clear_binding_ref },                                        .{ .op = .store_binding_ref },
        .{ .op = .load_binding_ref },                                         .{ .op = .load_binding_ref, .flags = bc.binding_ref_load_retain },
        .{ .op = .load_binding_ref, .flags = bc.binding_ref_load_with_base }, .{ .op = .load_binding_ref, .flags = bc.binding_ref_load_with_base | bc.binding_ref_load_retain | bc.binding_ref_load_allow_unresolvable },
    };
    const Probe = struct {
        fn run(allocator: std.mem.Allocator, op: bc.Op, flags: u32) !void {
            var program = try lowerEnvironmentForTesting(allocator, op, flags);
            defer program.deinit();
        }
    };
    for (cases) |case| {
        var program = try lowerEnvironmentForTesting(std.testing.allocator, case.op, case.flags);
        defer program.deinit();
        try program.verify();
        try std.testing.expect(program.side_exit == null);
        try std.testing.expectEqual(@as(usize, 1), program.native_operations.len);
        try std.testing.expectEqual(@as(u32, 0), program.native_operations[0].operand_a);
        try std.testing.expectEqual(case.flags, program.native_operations[0].operand_b);
        const descriptor = program.native_operations[0];
        program.native_operations[0].input_count += 1;
        try std.testing.expectError(error.InvalidDescriptor, program.verify());
        program.native_operations[0] = descriptor;
        if (case.op == .load_binding_ref and case.flags & bc.binding_ref_load_with_base != 0) {
            program.native_operations[0].operand_b &= ~bc.binding_ref_load_with_base;
            try std.testing.expectError(error.InvalidDescriptor, program.verify());
            program.native_operations[0] = descriptor;
            var base_slot: ?u8 = null;
            for (program.operations, 0..) |operation, index| if (operation.kind == .runtime_base) {
                base_slot = operation.destination;
                program.operations[index].origin = null;
                try std.testing.expectError(error.InvalidOperation, program.verify());
                program.operations[index] = operation;
            };
            const slot = base_slot orelse return error.TestUnexpectedResult;
            const last = program.stack_maps.len - 1;
            const map = program.stack_maps[last];
            program.stack_maps[last].scratch_pointer_slots &= ~(@as(u128, 1) << @intCast(slot));
            try std.testing.expectError(error.MissingRoot, program.verify());
            program.stack_maps[last] = map;
        }
        try program.verify();
        try std.testing.checkAllAllocationFailures(allocationFailureBackingForTesting(), Probe.run, .{ case.op, case.flags });
    }
}

fn makePeekDiamond(allocator: std.mem.Allocator, op: bc.Op) !bc.Chunk {
    var chunk = bc.Chunk.init(allocator);
    chunk.param_count = 2;
    chunk.local_count = 2;
    _ = try chunk.emit(.load_local, 0);
    _ = try chunk.emit(op, 5);
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.load_local, 1);
    _ = try chunk.emit(.jump, 6);
    _ = try chunk.emit(.jump, 6);
    _ = try chunk.emit(.ret, 0);
    return chunk;
}

fn lowerPeekDiamond(allocator: std.mem.Allocator, op: bc.Op) !Program {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chunk = try makePeekDiamond(arena.allocator(), op);
    var plan = try optimizer.build(&chunk, allocator);
    defer plan.deinit();
    return lower(&chunk, &plan, allocator);
}

test "optimizer environment binding peek diamonds preserve all branch modes and allocation failures" {
    const Probe = struct {
        fn run(allocator: std.mem.Allocator, op: bc.Op) !void {
            var program = try lowerPeekDiamond(allocator, op);
            defer program.deinit();
            try program.verify();
        }
    };
    for ([_]bc.Op{ .jump_if_true_peek, .jump_if_false_peek, .jump_if_nullish_peek, .jump_if_not_nullish_peek }) |op| {
        var lowered = try lowerPeekDiamond(std.testing.allocator, op);
        defer lowered.deinit();
        for (lowered.operations, 0..) |operation, index| if (operation.kind == .branch_predicate) {
            lowered.operations[index].immediate = std.math.maxInt(u64);
            try std.testing.expectError(error.InvalidOperation, lowered.verify());
            lowered.operations[index] = operation;
        };
        const branch = lowered.branch.?;
        lowered.branch.?.merge_block = branch.true_block;
        try std.testing.expectError(error.InvalidControl, lowered.verify());
        lowered.branch = branch;
        var plan_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer plan_arena.deinit();
        var planned = try makePeekDiamond(plan_arena.allocator(), op);
        var plan = try optimizer.build(&planned, std.testing.allocator);
        defer plan.deinit();
        for (plan.graph.nodes, 0..) |node, index| if (node.kind == .branch_predicate) {
            plan.graph.nodes[index].immediate = @backingInt(bc.Op.ret);
            try std.testing.expectError(error.InvalidValue, plan.verify(.function));
            plan.graph.nodes[index] = node;
            plan.graph.nodes[index].may_have_effect = true;
            try std.testing.expectError(error.InvalidEffect, plan.verify(.function));
            plan.graph.nodes[index] = node;
        };
        try plan.verify(.function);
        try std.testing.checkAllAllocationFailures(allocationFailureBackingForTesting(), Probe.run, .{op});
        if (!jit.optimizer_supported) continue;
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var chunk = try makePeekDiamond(arena.allocator(), op);
        var code = try compile(&chunk);
        defer code.deinit();
        try std.testing.expect(code.manages_steps and !code.has_side_exits);
        for ([_]Value{ Value.undef(), Value.nul(), Value.boolVal(false), Value.num(0), Value.num(-0.0), Value.num(std.math.nan(f64)), Value.str(""), Value.str("x"), Value.num(1) }) |input| {
            const taken = switch (op) {
                .jump_if_true_peek => input.toBoolean(),
                .jump_if_false_peek => !input.toBoolean(),
                .jump_if_nullish_peek => input.isNull() or input.isUndefined(),
                .jump_if_not_nullish_peek => !input.isNull() and !input.isUndefined(),
                else => unreachable,
            };
            var slots = [_]Value{ input, Value.num(17) };
            var scratch: [jit.numeric_scratch_capacity]u64 = undefined;
            var steps: u64 = 0;
            var frame = jit.NativeFrame{ .slots = @ptrCast(&slots), .scratch = &scratch, .steps = &steps };
            try std.testing.expectEqual(jit.ExitStatus.complete, code.run(&frame));
            try std.testing.expectEqual((if (taken) input else slots[1]).bits, frame.result_bits);
            try std.testing.expectEqual(@as(u64, if (taken) 4 else 6), steps);
        }
    }
}
fn lowerIteratorEffectForTesting(allocator: std.mem.Allocator, op: bc.Op) !Program {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chunk = bc.Chunk.init(arena.allocator());
    const inputs: u32 = if (op == .iter_close_completion) 3 else 1;
    chunk.param_count = inputs;
    chunk.local_count = inputs;
    for (0..inputs) |slot| _ = try chunk.emit(.load_local, @intCast(slot));
    _ = try chunk.emit(op, 0);
    if (op == .iter_close_completion) _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(if (op == .iter_close) .ret_undef else .ret, 0);
    var plan = try optimizer.build(&chunk, allocator);
    defer plan.deinit();
    return lower(&chunk, &plan, allocator);
}

test "optimizer synchronous iterator roots continuations and allocation failures" {
    const Probe = struct {
        fn run(allocator: std.mem.Allocator, op: bc.Op) !void {
            var program = try lowerIteratorEffectForTesting(allocator, op);
            defer program.deinit();
            try program.verify();
            try std.testing.expect(program.side_exit == null);
        }
    };
    for ([_]bc.Op{ .iter_of, .assert_iter_result, .iter_close, .iter_close_completion }) |op| {
        var program = try lowerIteratorEffectForTesting(std.testing.allocator, op);
        defer program.deinit();
        try program.verify();
        const descriptor = program.native_operations[0];
        try std.testing.expect(descriptor.continuation_deopt_index != jit.NativeOperationDescriptor.none);
        if (op == .iter_close_completion) {
            const state = program.deopt_points[descriptor.continuation_deopt_index];
            try std.testing.expectEqual(@as(u16, 2), state.stack_count);
            program.deopt_points[descriptor.continuation_deopt_index].stack_count = 1;
            try std.testing.expectError(error.InvalidDescriptor, program.verify());
            program.deopt_points[descriptor.continuation_deopt_index] = state;
        }
        try std.testing.checkAllAllocationFailures(allocationFailureBackingForTesting(), Probe.run, .{op});
    }
}

test "optimizer entry regions stop before control and preserve handler state" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chunk = bc.Chunk.init(arena.allocator());
    chunk.param_count = 1;
    chunk.local_count = 1;
    _ = try chunk.emitAB(.push_handler, 8, std.math.maxInt(u32));
    _ = try chunk.emit(.load_local, 0);
    _ = try chunk.emit(.iter_of, 0);
    _ = try chunk.emit(.assert_iter_result, 0);
    _ = try chunk.emit(.jump_if_false, 7);
    _ = try chunk.emit(.load_true, 0);
    _ = try chunk.emit(.ret, 0);
    _ = try chunk.emit(.ret_undef, 0);
    _ = try chunk.emit(.ret, 0);
    var plan = try optimizer.buildEntryRegion(&chunk, std.testing.allocator);
    defer plan.deinit();
    try std.testing.expectEqual(@as(?u32, 4), plan.entry_region_exit);
    try std.testing.expectEqual(@as(usize, 0), plan.graph.branches.len);
    const saved = plan.entry_region_exit;
    plan.entry_region_exit = 3;
    try std.testing.expectError(error.InvalidFrameState, plan.verify(.function));
    plan.entry_region_exit = saved;
    var program = try lower(&chunk, &plan, std.testing.allocator);
    defer program.deinit();
    const exit = program.side_exit orelse return error.TestUnexpectedResult;
    const point = program.deopt_points[exit.deopt_index];
    try std.testing.expectEqual(@as(u32, 4), point.exit_ip);
    try std.testing.expectEqual(@as(u16, 1), point.stack_count);
    try std.testing.expectEqual(@as(u16, 1), point.handler_count);
    try std.testing.expectEqual(@as(u32, 4), program.bytecode_steps);
    try std.testing.expectEqual(@as(usize, 2), program.native_operations.len);
    var actual: usize = 0;
    for (program.operations) |operation| if (operation.kind == .runtime_operation) {
        actual += 1;
    };
    try std.testing.expectEqual(@as(usize, 2), actual);
}

test "optimizer bounded entry region allocation failures release plans and recovery" {
    const Probe = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            var chunk = bc.Chunk.init(arena.allocator());
            chunk.param_count = 1;
            chunk.local_count = 1;
            _ = try chunk.emit(.load_local, 0);
            _ = try chunk.emit(.iter_of, 0);
            _ = try chunk.emit(.jump_if_false, 5);
            _ = try chunk.emit(.load_true, 0);
            _ = try chunk.emit(.ret, 0);
            _ = try chunk.emit(.ret_undef, 0);
            var plan = try optimizer.buildEntryRegion(&chunk, allocator);
            defer plan.deinit();
            var program = try lower(&chunk, &plan, allocator);
            defer program.deinit();
            try program.verify();
            try std.testing.expect(program.side_exit != null);
        }
    };
    try std.testing.checkAllAllocationFailures(allocationFailureBackingForTesting(), Probe.run, .{});
}

test "optimizer entry regions reject unreachable control after an earlier exit" {
    for ([_]bc.Op{ .ret, .make_regex }) |terminal| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var chunk = bc.Chunk.init(arena.allocator());
        chunk.param_count = 1;
        chunk.local_count = 1;
        _ = try chunk.emit(.load_local, 0);
        _ = try chunk.emit(.iter_of, 0);
        _ = try chunk.emit(terminal, 0);
        _ = try chunk.emit(.load_local, 0);
        _ = try chunk.emit(.jump_if_false, 0);
        _ = try chunk.emit(.ret_undef, 0);
        try std.testing.expectError(error.UnsupportedChunk, optimizer.buildEntryRegion(&chunk, std.testing.allocator));
    }
}

fn lowerCanonicalLocalForTesting(allocator: std.mem.Allocator) !Program {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chunk = bc.Chunk.init(arena.allocator());
    chunk.param_count = 1;
    chunk.local_count = 1;
    _ = try chunk.emit(.load_local_mapped, 0);
    _ = try chunk.emit(.ret, 0);
    var plan = try optimizer.build(&chunk, allocator);
    defer plan.deinit();
    return lower(&chunk, &plan, allocator);
}

test "optimizer canonical frame locations reject value use and stale recovery" {
    var program = try lowerCanonicalLocalForTesting(std.testing.allocator);
    defer program.deinit();
    try program.verify();
    try std.testing.expect(program.canonical_locals);
    const point = program.deopt_points[0];
    program.deopt_points[0].preserve_locals = false;
    try std.testing.expectError(error.InvalidRecovery, program.verify());
    program.deopt_points[0] = point;
    const local = program.deopt_values[point.first_value];
    program.deopt_values[point.first_value] = .{ .source = .constant, .bits = Value.undef().rawBits() };
    try std.testing.expectError(error.InvalidRecovery, program.verify());
    program.deopt_values[point.first_value] = local;
    var location_slot: ?u8 = null;
    for (program.operations) |operation| if (operation.kind == .frame_slot) {
        location_slot = operation.destination;
    };
    const location = location_slot orelse return error.TestUnexpectedResult;
    const result = program.result;
    program.result = location;
    try std.testing.expectError(error.InvalidOperation, program.verify());
    program.result = result;
    program.branch = .{ .condition = location, .false_result = result, .true_result = result, .false_block = 0, .true_block = 0, .origin = 0, .false_return_origin = 0, .true_return_origin = 0 };
    try std.testing.expectError(error.InvalidOperation, program.verify());
    program.branch.?.condition = result;
    program.branch.?.true_result = location;
    try std.testing.expectError(error.InvalidOperation, program.verify());
    program.branch = null;
    const saved_map = program.stack_maps[0];
    program.stack_maps[0].frame_pointer_slots = 1;
    try std.testing.expectError(error.InvalidRecovery, program.verify());
    program.stack_maps[0] = saved_map;
    for (program.operations, 0..) |operation, index| if (operation.kind == .frame_slot) {
        program.operations[index].immediate = program.frame_slots;
        try std.testing.expectError(error.InvalidOperation, program.verify());
        program.operations[index] = operation;
        break;
    };
    try program.verify();
}

test "optimizer canonical frame lowering cleans up every allocation failure" {
    const Probe = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var program = try lowerCanonicalLocalForTesting(allocator);
            defer program.deinit();
            try program.verify();
        }
    };
    try std.testing.checkAllAllocationFailures(allocationFailureBackingForTesting(), Probe.run, .{});
}

fn verifierBoxedProgramForTesting(allocator: std.mem.Allocator, caught: bool) !Program {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var chunk = bc.Chunk.init(arena.allocator());
    chunk.param_count = 1;
    chunk.local_count = 1;
    const key = try chunk.addName("value");
    if (caught) _ = try chunk.emitAB(.push_handler, 6, std.math.maxInt(u32));
    _ = try chunk.emit(.load_local, 0);
    _ = try chunk.emit(.get_prop, key);
    _ = try chunk.emit(.ret, 0);
    if (caught) {
        _ = try chunk.emit(.ret_undef, 0);
        _ = try chunk.emit(.ret_undef, 0);
        _ = try chunk.emit(.ret, 0);
    }
    var plan = try optimizer.build(&chunk, allocator);
    defer plan.deinit();
    return lower(&chunk, &plan, allocator);
}

test "optimizer native metadata verifier rejects invalid dimensions recovery and callback spans" {
    var program = try verifierBoxedProgramForTesting(std.testing.allocator, false);
    defer program.deinit();
    try program.verify();
    const frame_slots = program.frame_slots;
    program.frame_slots = 65;
    try std.testing.expectError(error.InvalidDimensions, program.verify());
    program.frame_slots = frame_slots;
    const scratch_slots = program.scratch_slots;
    program.scratch_slots = 129;
    try std.testing.expectError(error.InvalidDimensions, program.verify());
    program.scratch_slots = scratch_slots;
    const maps = program.stack_maps;
    program.stack_maps = maps[0 .. maps.len - 1];
    try std.testing.expectError(error.InvalidStackMap, program.verify());
    program.stack_maps = maps;
    const original_point = program.deopt_points[0];
    program.deopt_points[0].first_value = @intCast(program.deopt_values.len + 1);
    try std.testing.expectError(error.InvalidRecovery, program.verify());
    program.deopt_points[0] = original_point;
    const original_descriptor = program.native_operations[0];
    program.native_operations[0].first_input = scratch_slots;
    program.native_operations[0].input_count = 1;
    try std.testing.expectError(error.InvalidDescriptor, program.verify());
    program.native_operations[0] = original_descriptor;
    const original_operation = program.operations[0];
    program.operations[0].destination = scratch_slots;
    try std.testing.expectError(error.InvalidOperation, program.verify());
    program.operations[0] = original_operation;
    try program.verify();
}

test "optimizer native metadata verifier roots boxed scratch recovery and callback inputs" {
    var program = try verifierBoxedProgramForTesting(std.testing.allocator, false);
    defer program.deinit();
    var scratch_point: ?usize = null;
    var scratch_index: u8 = 0;
    for (program.deopt_points, 0..) |entry, index| {
        if (entry.kind != .return_) continue;
        const count: usize = @as(usize, entry.local_count) + entry.stack_count;
        for (program.deopt_values[entry.first_value .. entry.first_value + count]) |v| {
            if (v.source != .scratch_slot) continue;
            scratch_point = index;
            scratch_index = v.index;
        }
    }
    const index = scratch_point orelse return error.TestUnexpectedResult;
    const scratch_bit = @as(u128, 1) << @intCast(scratch_index);
    try std.testing.expect(program.stack_maps[index].scratch_pointer_slots & scratch_bit != 0);
    const map = program.stack_maps[index];
    program.stack_maps[index].scratch_pointer_slots &= ~scratch_bit;
    try std.testing.expectError(error.MissingRoot, program.verify());
    program.stack_maps[index] = map;
    const descriptor = program.native_operations[0];
    const input_map = program.stack_maps[descriptor.deopt_index];
    program.stack_maps[descriptor.deopt_index].scratch_pointer_slots &= ~(@as(u128, 1) << @intCast(descriptor.first_input));
    try std.testing.expectError(error.MissingRoot, program.verify());
    program.stack_maps[descriptor.deopt_index] = input_map;
    const entry_map = program.stack_maps[0];
    program.stack_maps[0].frame_pointer_slots = 0;
    try std.testing.expectError(error.MissingRoot, program.verify());
    program.stack_maps[0] = entry_map;
    try program.verify();
}

test "optimizer native metadata verifier rejects unsafe constants and exceptional target shape" {
    var program = try verifierBoxedProgramForTesting(std.testing.allocator, true);
    defer program.deinit();
    try program.verify();
    var object: @import("../value.zig").Object = .{};
    const saved = program.deopt_points[0].accumulator;
    program.deopt_points[0].accumulator = .{ .source = .constant, .bits = Value.obj(&object).rawBits() };
    try std.testing.expectError(error.InvalidRecovery, program.verify());
    program.deopt_points[0].accumulator = saved;
    const target = program.native_exceptional_targets[0];
    program.native_exceptional_targets[0].target_stack_depth += 1;
    try std.testing.expectError(error.InvalidHandler, program.verify());
    program.native_exceptional_targets[0] = target;
    const descriptor = program.native_operations[0];
    program.native_operations[0].deopt_index = @intCast(program.deopt_points.len);
    try std.testing.expectError(error.InvalidDescriptor, program.verify());
    program.native_operations[0] = descriptor;
    try program.verify();
}

test "optimizer native metadata verifier lowering allocation failures free owned tables" {
    const Probe = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var program = try verifierBoxedProgramForTesting(allocator, false);
            defer program.deinit();
            try program.verify();
        }
    };
    try std.testing.checkAllAllocationFailures(allocationFailureBackingForTesting(), Probe.run, .{});
}

test "optimizer native metadata verifier rejects OSR imports and control references" {
    var program = try verifierBoxedProgramForTesting(std.testing.allocator, false);
    defer program.deinit();
    const metadata = try jit.OsrMetadata.create(std.testing.allocator, &.{.{
        .entry_ip = 0,
        .first_import = 0,
        .local_count = 1,
        .stack_count = 0,
        .accumulator_bits = Value.undef().rawBits(),
    }}, &.{.{ .source = .frame_slot, .source_index = 0, .destination = 0 }});
    program.osr = metadata;
    try program.verify();
    const entry = metadata.entries[0];
    metadata.entries[0].first_import = 2;
    try std.testing.expectError(error.InvalidOsr, program.verify());
    metadata.entries[0] = entry;
    const import = metadata.imports[0];
    metadata.imports[0].destination = program.scratch_slots;
    try std.testing.expectError(error.InvalidOsr, program.verify());
    metadata.imports[0] = import;
    metadata.imports[0].source_index = 1;
    try std.testing.expectError(error.InvalidOsr, program.verify());
    metadata.imports[0] = import;
    const exit = program.side_exit;
    program.side_exit = .{ .deopt_index = @intCast(program.deopt_points.len), .steps = 1 };
    try std.testing.expectError(error.InvalidControl, program.verify());
    program.side_exit = exit;
    try program.verify();
}

test "optimizer native metadata verifier validates completed effect continuations" {
    var program = try verifierBoxedProgramForTesting(std.testing.allocator, false);
    defer program.deinit();
    try program.verify();
    const descriptor = program.native_operations[0];
    try std.testing.expect(descriptor.continuation_deopt_index != jit.NativeOperationDescriptor.none);
    program.native_operations[0].continuation_deopt_index = @intCast(program.deopt_points.len);
    try std.testing.expectError(error.InvalidDescriptor, program.verify());
    program.native_operations[0] = descriptor;
    const index = descriptor.continuation_deopt_index;
    const original = program.deopt_points[index];
    program.deopt_points[index].exit_ip += 1;
    try std.testing.expectError(error.InvalidDescriptor, program.verify());
    program.deopt_points[index] = original;
    program.deopt_points[index].stack_count -= 1;
    try std.testing.expectError(error.InvalidDescriptor, program.verify());
    program.deopt_points[index] = original;
    program.native_operations[0].continuation_steps = program.bytecode_steps + 1;
    try std.testing.expectError(error.InvalidDescriptor, program.verify());
    program.native_operations[0] = descriptor;
    try program.verify();
}

test "optimizer native metadata verifier requires exact enumeration transport roots" {
    for ([_]bc.Op{ .enum_keys, .enum_next }) |op| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var chunk = bc.Chunk.init(arena.allocator());
        const count: u32 = if (op == .enum_keys) 1 else 3;
        chunk.param_count = count;
        chunk.local_count = count;
        for (0..count) |argument_index| _ = try chunk.emit(.load_local, @intCast(argument_index));
        _ = try chunk.emit(op, 0);
        _ = try chunk.emit(.ret, 0);
        var plan = try optimizer.build(&chunk, std.testing.allocator);
        defer plan.deinit();
        var program = try lower(&chunk, &plan, std.testing.allocator);
        defer program.deinit();
        const descriptor = program.native_operations[0];
        const original = program.stack_maps[descriptor.deopt_index];
        try std.testing.expectEqual(@as(u4, if (op == .enum_keys) 7 else 15), original.operation_result_pointer_slots);
        program.stack_maps[descriptor.deopt_index].operation_result_pointer_slots &= ~@as(u4, 2);
        try std.testing.expectError(error.MissingRoot, program.verify());
        program.stack_maps[descriptor.deopt_index] = original;
        program.native_operations[0].result_count = 1;
        try std.testing.expectError(error.InvalidDescriptor, program.verify());
        program.native_operations[0] = descriptor;
        try program.verify();
    }
}
