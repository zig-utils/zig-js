//! Independent proof that a finished register allocation is correct.
//!
//! `RegAllocPlan.verify` compares live intervals with each other, so it trusts
//! the liveness that also produced the allocation: an interval that is too short
//! satisfies both. This checker uses no interval. It executes the plan
//! symbolically, remembering which SSA value each register and spill slot holds,
//! joins the states of all paths into a block until nothing changes, and requires:
//!
//! 1. every operand, branch condition, return value and frame-state value is in
//!    its assigned location when it is read;
//! 2. after the moves of an edge, every block argument's location holds the
//!    value the edge passes, and the scratch registers carry nothing further;
//! 3. a point that can collect or call forgets every location that does not
//!    survive it. A managed value survives in a spill slot its stack map names,
//!    where the collector updates it. A later read of any other copy fails;
//! 4. a stack map names only slots that hold a managed value at that point.
//!
//! States only lose knowledge while the fixpoint runs, so a failed requirement
//! can be reported at once.

const std = @import("std");
const optimizer = @import("optimizer.zig");
const representation = @import("representation.zig");
const regalloc = @import("regalloc.zig");
const Location = regalloc.Location;
const ValueId = optimizer.ValueId;

pub const Error = std.mem.Allocator.Error || error{
    /// The plan and the allocation do not describe the same graph.
    LengthMismatch,
    LocationOutOfRange,
    /// A value is read from a location that holds another value, or none.
    WrongValue,
    /// A managed operand of an operation that can collect is not in memory.
    ManagedValueNotInMemory,
    /// A stack map names a slot without a managed value.
    StaleRoot,
    MissingSafepointMap,
    MissingEdgeMoves,
};

const nothing = optimizer.ValueNode.none;

/// Where a frame state is read relative to the nodes of its block.
const Anchor = union(enum) { start, before: ValueId, after: ValueId, end };

const Checker = struct {
    plan: *const optimizer.Plan,
    rep: *const representation.RepresentationPlan,
    allocation: *const regalloc.RegAllocPlan,
    /// Nodes other than block arguments, grouped by block, in execution order.
    order: []const ValueId,
    first: []const usize,
    anchors: []const Anchor,

    const spill_base = 64;

    fn locationCount(self: *const Checker) usize {
        return spill_base + @as(usize, self.allocation.stats.managed_spill_slots) + self.allocation.stats.unboxed_spill_slots;
    }

    /// Index of a location in a state, or null for a value without one.
    fn indexOf(self: *const Checker, location: Location) Error!?usize {
        const index: usize = switch (location) {
            .unassigned => return null,
            .gpr => |register| if (register < 32) register else return error.LocationOutOfRange,
            .fpr => |register| if (register < 32) 32 + @as(usize, register) else return error.LocationOutOfRange,
            .managed_spill => |slot| managed: {
                if (slot >= self.allocation.stats.managed_spill_slots) return error.LocationOutOfRange;
                break :managed spill_base + @as(usize, slot);
            },
            .unboxed_spill => |slot| unboxed: {
                if (slot >= self.allocation.stats.unboxed_spill_slots) return error.LocationOutOfRange;
                break :unboxed spill_base + @as(usize, self.allocation.stats.managed_spill_slots) + slot;
            },
        };
        return index;
    }

    fn expect(self: *const Checker, state: []const ValueId, id: ValueId) Error!void {
        if (id == nothing) return;
        if (id >= self.plan.graph.nodes.len) return error.LengthMismatch;
        const index = try self.indexOf(self.allocation.locationOf(id)) orelse return error.WrongValue;
        if (state[index] != id) return error.WrongValue;
    }

    fn define(self: *const Checker, state: []ValueId, id: ValueId) Error!void {
        // A copy of the value from an earlier iteration is not this one.
        for (state) |*held| if (held.* == id) {
            held.* = nothing;
        };
        if (try self.indexOf(self.allocation.locationOf(id))) |index| state[index] = id;
    }

    fn checkFrameStates(self: *const Checker, state: []const ValueId, block: u32, anchor: Anchor) Error!void {
        for (self.plan.graph.frame_states, self.anchors) |frame, at| {
            if (frame.block != block or !std.meta.eql(at, anchor)) continue;
            for (self.plan.graph.frame_state_values[frame.first_value..][0 .. frame.local_count + frame.stack_count]) |id|
                try self.expect(state, id);
        }
    }

    /// The stack map of a node: maps are in program order, and one instruction
    /// may have produced several nodes that need one.
    fn mapOf(self: *const Checker, node: optimizer.ValueNode) Error!regalloc.SafepointMap {
        var skip: usize = 0;
        for (self.order[self.first[node.block]..self.first[node.block + 1]]) |id| {
            if (id == node.id) break;
            const other = self.plan.graph.nodes[id];
            if (other.origin == node.origin and regalloc.isSafepointNode(other)) skip += 1;
        }
        for (self.allocation.safepoints) |map| {
            if (map.kind != .call_or_effect or map.block != node.block or map.origin != node.origin) continue;
            if (skip == 0) return map;
            skip -= 1;
        }
        return error.MissingSafepointMap;
    }

    fn passSafepoint(self: *const Checker, state: []ValueId, node: optimizer.ValueNode) Error!void {
        const bank = self.allocation.bank;
        const in_registers = self.allocation.options.managed_in_registers;
        const map = try self.mapOf(node);
        for ([_]ValueId{ node.lhs, node.rhs, node.third }) |id| {
            if (id == nothing or !self.rep.entryAt(id).needs_gc_root) continue;
            if (!in_registers and self.allocation.locationOf(id) != .managed_spill) return error.ManagedValueNotInMemory;
        }
        for (0..32) |register| {
            const bit = @as(u32, 1) << @as(u5, @intCast(register));
            const kept_gpr = bank.calleeMask(.gpr) & bit != 0 and state[register] != nothing and
                (!self.rep.entryAt(state[register]).needs_gc_root or (in_registers and map.managed_gpr_mask & bit != 0));
            if (!kept_gpr) state[register] = nothing;
            if (bank.calleeMask(.fpr) & bit == 0) state[32 + register] = nothing;
        }
        if (!in_registers and map.managed_gpr_mask != 0) return error.ManagedValueNotInMemory;
        for (state[spill_base..][0..self.allocation.stats.managed_spill_slots], 0..) |*held, slot| {
            // A map has 64 bits. A slot past them is not updated.
            const named = slot < 64 and map.managed_spill_mask & (@as(u64, 1) << @as(u6, @intCast(slot))) != 0;
            if (!named) {
                held.* = nothing;
            } else if (held.* == nothing or !self.rep.entryAt(held.*).needs_gc_root) return error.StaleRoot;
        }
    }

    fn passBlock(self: *const Checker, state: []ValueId, block: u32) Error!void {
        const graph = &self.plan.graph;
        try self.checkFrameStates(state, block, .start);
        for (self.order[self.first[block]..self.first[block + 1]]) |id| {
            const node = graph.nodes[id];
            try self.checkFrameStates(state, block, .{ .before = id });
            for ([_]ValueId{ node.lhs, node.rhs, node.third }) |operand| try self.expect(state, operand);
            if (regalloc.isSafepointNode(node)) try self.passSafepoint(state, node);
            try self.define(state, id);
            try self.checkFrameStates(state, block, .{ .after = id });
        }
        try self.checkFrameStates(state, block, .end);
        for (graph.branches) |branch| if (branch.block == block) try self.expect(state, branch.condition);
        for (graph.returns) |result| if (result.block == block) try self.expect(state, result.value);
    }

    fn passEdge(self: *const Checker, state: []ValueId, edge_index: usize) Error!void {
        const graph = &self.plan.graph;
        const edge = graph.edges[edge_index];
        const arguments = graph.edge_arguments[edge.first_argument..][0..edge.argument_count];
        const moves = moves: {
            for (self.allocation.edge_plans) |edge_plan| if (edge_plan.edge_index == edge_index)
                break :moves self.allocation.edge_moves[edge_plan.first_move..][0..edge_plan.move_count];
            if (arguments.len != 0) return error.MissingEdgeMoves;
            break :moves self.allocation.edge_moves[0..0];
        };
        for (moves) |move| {
            const from = try self.indexOf(move.src) orelse return error.WrongValue;
            const to = try self.indexOf(move.dst) orelse return error.WrongValue;
            state[to] = state[from];
        }
        const bank = self.allocation.bank;
        for ([_]usize{ bank.scratch_gpr, bank.scratch_gpr_2, 32 + @as(usize, bank.scratch_fpr), 32 + @as(usize, bank.scratch_fpr_2) }) |scratch|
            state[scratch] = nothing;

        // Every argument must have arrived before any location is renamed: an
        // argument may itself be a block argument of the same target.
        var ordinal: usize = 0;
        for (graph.nodes) |node| {
            if (node.kind != .block_argument or node.block != edge.to) continue;
            if (ordinal >= arguments.len) return error.LengthMismatch;
            defer ordinal += 1;
            const index = try self.indexOf(self.allocation.locationOf(node.id)) orelse continue;
            if (state[index] != arguments[ordinal]) return error.WrongValue;
        }
        for (state) |*held| {
            if (held.* == nothing) continue;
            const node = graph.nodes[held.*];
            if (node.kind == .block_argument and node.block == edge.to) held.* = nothing;
        }
        for (graph.nodes) |node| {
            if (node.kind != .block_argument or node.block != edge.to) continue;
            if (try self.indexOf(self.allocation.locationOf(node.id))) |index| state[index] = node.id;
        }
    }
};

/// Attach each frame state where native code would leave with it.
fn findAnchor(plan: *const optimizer.Plan, frame: optimizer.FrameState) Anchor {
    if (frame.kind == .block_entry) return .start;
    var preceding: ?ValueId = null;
    for (plan.graph.nodes) |node| {
        if (node.block != frame.block or node.kind == .block_argument) continue;
        if (node.origin == frame.origin) return .{ .before = node.id };
        if (node.origin < frame.origin) preceding = node.id;
    }
    if (frame.kind == .continuation) if (preceding) |id| return .{ .after = id };
    return .end;
}

pub fn check(
    plan: *const optimizer.Plan,
    rep: *const representation.RepresentationPlan,
    allocation: *const regalloc.RegAllocPlan,
    allocator: std.mem.Allocator,
) Error!void {
    const graph = &plan.graph;
    const blocks = plan.blocks.len;
    if (allocation.node_to_interval.len != graph.nodes.len or rep.entries.len != graph.nodes.len) return error.LengthMismatch;
    if (blocks == 0) return;

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const first = try arena.alloc(usize, blocks + 1);
    var order: std.ArrayListUnmanaged(ValueId) = .empty;
    for (0..blocks) |block| {
        first[block] = order.items.len;
        for (graph.nodes) |node| if (node.block == block and node.kind != .block_argument) try order.append(arena, node.id);
    }
    first[blocks] = order.items.len;
    const anchors = try arena.alloc(Anchor, graph.frame_states.len);
    for (graph.frame_states, anchors) |frame, *anchor| anchor.* = findAnchor(plan, frame);

    const checker: Checker = .{
        .plan = plan,
        .rep = rep,
        .allocation = allocation,
        .order = order.items,
        .first = first,
        .anchors = anchors,
    };
    const locations = checker.locationCount();
    // The joined state at the start of each block; null until a path reaches it.
    const entries = try arena.alloc(?[]ValueId, blocks);
    @memset(entries, null);
    const waiting = try arena.alloc(bool, blocks);
    @memset(waiting, false);
    const state = try arena.alloc(ValueId, locations);
    const after = try arena.alloc(ValueId, locations);

    const Join = struct {
        fn into(entry: *?[]ValueId, incoming: []const ValueId, memory: std.mem.Allocator) Error!bool {
            const held = entry.* orelse {
                entry.* = try memory.dupe(ValueId, incoming);
                return true;
            };
            var changed = false;
            for (held, incoming) |*old, new| if (old.* != new and old.* != nothing) {
                old.* = nothing;
                changed = true;
            };
            return changed;
        }
    };

    // Constants, arguments and frame slots exist before the first block.
    @memset(after, nothing);
    for (graph.nodes) |node| if (node.block == optimizer.Block.none) try checker.define(after, node.id);
    // Two of them in one location would have overwritten each other.
    for (graph.nodes) |node| if (node.block == optimizer.Block.none) try checker.expect(after, node.id);
    var entered = false;
    for (graph.edges, 0..) |edge, index| {
        if (edge.from != optimizer.Block.none) continue;
        if (edge.to >= blocks) return error.LengthMismatch;
        @memcpy(state, after);
        try checker.passEdge(state, index);
        if (try Join.into(&entries[edge.to], state, arena)) waiting[edge.to] = true;
        entered = true;
    }
    if (!entered) {
        _ = try Join.into(&entries[0], after, arena);
        waiting[0] = true;
    }

    var progress = true;
    while (progress) {
        progress = false;
        for (0..blocks) |block| {
            if (!waiting[block]) continue;
            waiting[block] = false;
            progress = true;
            @memcpy(after, entries[block].?);
            try checker.passBlock(after, @intCast(block));
            for (graph.edges, 0..) |edge, index| {
                if (edge.from != block) continue;
                if (edge.to >= blocks) return error.LengthMismatch;
                @memcpy(state, after);
                try checker.passEdge(state, index);
                if (try Join.into(&entries[edge.to], state, arena)) waiting[edge.to] = true;
            }
        }
    }
}

const bc = @import("../bytecode.zig");
const RuntimeValue = @import("../value.zig").Value;

const TestPlans = struct {
    plan: optimizer.Plan,
    rep: representation.RepresentationPlan,

    fn init(chunk: *const bc.Chunk) !TestPlans {
        var plan = try optimizer.build(chunk, std.testing.allocator);
        errdefer plan.deinit();
        return .{ .plan = plan, .rep = try representation.analyze(&plan, std.testing.allocator) };
    }

    fn deinit(self: *TestPlans) void {
        self.rep.deinit();
        self.plan.deinit();
    }

    fn allocate(self: *TestPlans, abi: regalloc.TargetAbi, options: regalloc.Options) !regalloc.RegAllocPlan {
        return regalloc.allocateWithOptions(&self.plan, &self.rep, null, null, abi, options, std.testing.allocator);
    }

    fn checkAllocation(self: *TestPlans, allocation: *const regalloc.RegAllocPlan) !void {
        return check(&self.plan, &self.rep, allocation, std.testing.allocator);
    }

    const all_abis = [_]regalloc.TargetAbi{ .darwin_aarch64, .linux_aarch64, .windows_aarch64, .darwin_x86_64, .linux_x86_64, .windows_x86_64 };

    fn store(chunk: *bc.Chunk, slot: u32) !void {
        _ = try chunk.emit(.store_local, slot);
        _ = try chunk.emit(.pop, 0);
    }

    /// let a = 1, b = 2, i = 0; while (i < 10) { [a, b] = [b, a]; i = i + 1; } return a + b
    fn swapLoop(arena: std.mem.Allocator) !bc.Chunk {
        var chunk = bc.Chunk.init(arena);
        chunk.local_count = 4;
        const one = try chunk.addConst(RuntimeValue.num(1));
        for ([_]f64{ 1, 2, 0 }, 0..) |number, slot| {
            _ = try chunk.emit(.load_const, try chunk.addConst(RuntimeValue.num(number)));
            try store(&chunk, @intCast(slot));
        }
        const ten = try chunk.addConst(RuntimeValue.num(10));
        const head = chunk.code.items.len;
        _ = try chunk.emit(.load_local, 2);
        _ = try chunk.emit(.load_const, ten);
        _ = try chunk.emit(.lt, 0);
        const leave = try chunk.emit(.jump_if_false, 0);
        for ([_][2]u32{ .{ 0, 3 }, .{ 1, 0 }, .{ 3, 1 } }) |copy| {
            _ = try chunk.emit(.load_local, copy[0]);
            try store(&chunk, copy[1]);
        }
        _ = try chunk.emit(.load_local, 2);
        _ = try chunk.emit(.load_const, one);
        _ = try chunk.emit(.add, 0);
        try store(&chunk, 2);
        _ = try chunk.emit(.jump, @intCast(head));
        chunk.patchToHere(leave);
        _ = try chunk.emit(.load_local, 0);
        _ = try chunk.emit(.load_local, 1);
        _ = try chunk.emit(.add, 0);
        _ = try chunk.emit(.ret, 0);
        return chunk;
    }

    /// Eight parameters and six numbers that live across a property read.
    fn pressure(arena: std.mem.Allocator) !bc.Chunk {
        var chunk = bc.Chunk.init(arena);
        chunk.param_count = 8;
        chunk.local_count = 14;
        const name = try chunk.addName("prop");
        for (0..6) |index| {
            _ = try chunk.emit(.load_const, try chunk.addConst(RuntimeValue.num(@floatFromInt(index + 10))));
            try store(&chunk, @intCast(8 + index));
        }
        _ = try chunk.emit(.load_local, 0);
        _ = try chunk.emit(.get_prop, name);
        for (1..14) |slot| {
            _ = try chunk.emit(.load_local, @intCast(slot));
            _ = try chunk.emit(.add, 0);
        }
        _ = try chunk.emit(.ret, 0);
        return chunk;
    }
};

test "regalloc check: accepts what the allocator makes, with and without managed registers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_]bc.Chunk{ try TestPlans.swapLoop(arena.allocator()), try TestPlans.pressure(arena.allocator()) }) |chunk| {
        var plans = try TestPlans.init(&chunk);
        defer plans.deinit();
        for (TestPlans.all_abis) |abi| for ([_]regalloc.Options{ .{}, .{ .managed_in_registers = false } }) |options| {
            var allocation = try plans.allocate(abi, options);
            defer allocation.deinit();
            try allocation.verify(&plans.plan, &plans.rep, std.testing.allocator);
            try plans.checkAllocation(&allocation);
            if (!options.managed_in_registers)
                // Leaving with a frame state does not collect.
                for (allocation.safepoints) |map| if (map.kind == .call_or_effect)
                    try std.testing.expectEqual(@as(u32, 0), map.managed_gpr_mask);
        };
    }
}

test "regalloc check: rejects a lost edge move and two values in one place" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const chunk = try TestPlans.swapLoop(arena.allocator());
    var plans = try TestPlans.init(&chunk);
    defer plans.deinit();
    var allocation = try plans.allocate(.darwin_aarch64, .{});
    defer allocation.deinit();

    var lost: usize = 0;
    for (allocation.edge_moves) |*move| {
        if (move.src.eql(move.dst)) continue;
        const saved = move.src;
        move.src = move.dst;
        try std.testing.expectError(error.WrongValue, plans.checkAllocation(&allocation));
        move.src = saved;
        lost += 1;
    }
    // The swap needs at least three.
    try std.testing.expect(lost >= 3);
    try plans.checkAllocation(&allocation);

    // The two swapped values, which are both alive in the whole loop.
    var arguments: [2]*regalloc.LiveInterval = undefined;
    var found: usize = 0;
    for (plans.plan.graph.nodes) |node| {
        if (node.kind != .block_argument or found == 2) continue;
        const interval = allocation.node_to_interval[node.id];
        if (interval == regalloc.RegAllocPlan.no_interval) continue;
        if (!allocation.intervals[interval].location.isRegister()) continue;
        arguments[found] = &allocation.intervals[interval];
        found += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), found);
    const saved = arguments[1].location;
    arguments[1].location = arguments[0].location;
    if (plans.checkAllocation(&allocation)) |_| return error.TestUnexpectedResult else |_| {}
    arguments[1].location = saved;
    try plans.checkAllocation(&allocation);
}

test "regalloc check: rejects a managed value that a collection would not find" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const chunk = try TestPlans.pressure(arena.allocator());
    var plans = try TestPlans.init(&chunk);
    defer plans.deinit();
    var allocation = try plans.allocate(.darwin_aarch64, .{ .managed_in_registers = false });
    defer allocation.deinit();
    try plans.checkAllocation(&allocation);

    // The first map has every parameter in it: leaving one out loses its value.
    const map = for (allocation.safepoints) |*candidate| {
        if (candidate.kind == .call_or_effect and candidate.managed_spill_mask != 0) break candidate;
    } else return error.TestUnexpectedResult;
    const mask = map.managed_spill_mask;
    var bits = mask;
    var missed: usize = 0;
    while (bits != 0) : (bits &= bits - 1) {
        map.managed_spill_mask = mask & ~(bits & (~bits + 1));
        if (plans.checkAllocation(&allocation)) |_| {} else |err| {
            try std.testing.expectEqual(error.WrongValue, err);
            missed += 1;
        }
    }
    // The object that is read is not used again; the other seven are.
    try std.testing.expect(missed >= 7);
    map.managed_spill_mask = mask;

    // A value kept in a register that calls preserve is alive but not updated.
    for (allocation.intervals) |*interval| {
        if (interval.location != .managed_spill or !interval.crosses_call) continue;
        const saved = interval.location;
        interval.location = .{ .gpr = 28 };
        if (plans.checkAllocation(&allocation)) |_| return error.TestUnexpectedResult else |_| {}
        interval.location = saved;
    }
    try plans.checkAllocation(&allocation);
}
