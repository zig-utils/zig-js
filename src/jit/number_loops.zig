//! Native code for loops that only compute with numbers.
//!
//! The optimizer's general code generator keeps every SSA value in a memory
//! slot: each operation loads its operands and stores its result, and a loop
//! must leave to bytecode at least every 1024 steps. For arithmetic that costs
//! more than the arithmetic. This generator takes one natural loop out of an
//! optimizer plan, gives each value a machine type, and assigns registers with
//! `regalloc.zig`, so values stay in registers across iterations.
//!
//! What is taken, and what makes it correct:
//!
//! - Only loops whose bytecode is constants, locals, numeric operators,
//!   comparisons, branches and typed-array elements. Nothing in them can call,
//!   allocate, throw, or be seen from outside, so their only effects are typed
//!   array stores and the values of locals.
//! - Whether a value entering the loop is a Number, or which kind of typed
//!   array it is, is observed when the loop is compiled and checked at every
//!   entry (`prepare`). When a check fails, nothing has happened yet and the
//!   loop runs as bytecode.
//! - Locals of the activation are not written until the loop is left. Every way
//!   out stores the values bytecode expects and continues there: at the target
//!   of the edge that leaves, before an element access that is out of range, or
//!   at the loop header.
//! - No managed pointer is held in a register. A collection can happen only in
//!   the call at a loop header (`emitService`), when the frame slots still root
//!   everything; addresses inside typed arrays are derived again after it.
//! - Steps are counted exactly as bytecode counts them, one per instruction,
//!   and a header is not passed when its iteration could reach the step at
//!   which the realm must be serviced or its step budget ends.

const std = @import("std");
const builtin = @import("builtin");
const aarch64 = @import("aarch64.zig");
const bc = @import("../bytecode.zig");
const jit = @import("../jit.zig");
const optimizer = @import("optimizer.zig");
const regalloc = @import("regalloc.zig");
const regalloc_check = @import("regalloc_check.zig");
const representation = @import("representation.zig");
const value = @import("../value.zig");

const Value = value.Value;
const TAKind = value.TAKind;
const ValueId = optimizer.ValueId;
const ValueNode = optimizer.ValueNode;
const Block = optimizer.Block;
const Representation = representation.Representation;
const none = ValueNode.none;

pub const Error = error{ OutOfMemory, UnsupportedChunk };

/// The live activation at the loop header that triggered the compilation.
pub const Observation = struct {
    entry_ip: u32,
    slots: []const Value,
    stack: []const Value,
};

/// Native scratch: entry and exit values, then spill slots from the bottom and
/// typed-array views from the top of the second half.
const exit_slots = 64;
const spill_base = 64;
const spill_slots = jit.numeric_scratch_capacity - spill_base;

const max_loops = 8;
/// Loops an artifact knows of, with or without code.
const max_entries = 32;
const max_region_nodes = 600;
/// Longest run of instructions between two headers. Two of them must fit
/// between two service points.
const max_steps_between_headers = 1000;

/// Whether bytecode of this operation may be part of a number loop.
fn loopOperation(op: bc.Op) bool {
    return switch (op) {
        .nop,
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
        .neg,
        .pos,
        .not,
        .bit_not,
        .void_op,
        .to_numeric,
        .inc,
        .dec,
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
        .bit_and,
        .bit_or,
        .bit_xor,
        .shl,
        .shr,
        .ushr,
        .jump,
        .jump_if_false,
        .jump_if_true_peek,
        .jump_if_false_peek,
        .get_index,
        .set_index,
        => true,
        else => false,
    };
}

/// Whether some loop of the chunk consists of such operations. Cheap enough to
/// ask before building a plan.
pub fn hasCandidate(chunk: *const bc.Chunk) bool {
    if (chunk.arguments_slot != null) return false;
    const code = chunk.code.items;
    // `run` is the length of the run of loop operations ending at `ip`.
    var run: usize = 0;
    for (code, 0..) |inst, ip| {
        if (!loopOperation(inst.op)) {
            run = 0;
            continue;
        }
        run += 1;
        switch (inst.op) {
            .jump, .jump_if_false, .jump_if_true_peek, .jump_if_false_peek => if (inst.a <= ip and run > ip - inst.a) return true,
            else => {},
        }
    }
    return false;
}

/// The machine type of a value of the loop, in the order in which knowledge
/// about it can grow while types are inferred.
const Type = enum {
    unset,
    int32,
    uint32,
    boolean,
    float64,
    /// A primitive that no operation of the loop reads, kept as its Value.
    primitive,
    /// A typed array, only ever read by element accesses.
    view,
    unusable,

    fn isNumeric(self: Type) bool {
        return switch (self) {
            .int32, .uint32, .boolean, .float64 => true,
            else => false,
        };
    }

    fn isInteger(self: Type) bool {
        return switch (self) {
            .int32, .uint32, .boolean => true,
            else => false,
        };
    }

    fn representationOf(self: Type) Representation {
        return switch (self) {
            .int32 => .int32,
            .uint32 => .uint32,
            .boolean => .boolean,
            .float64 => .float64,
            else => .boxed_primitive,
        };
    }
};

/// How bytecode gets a value back when the loop is left.
const Recovery = union(enum) {
    constant: u64,
    frame_slot: u8,
    node: ValueId,
};

const ExitPoint = struct {
    /// Index of the state in the region's graph.
    frame_state: u32,
    exit_ip: u32,
    first_recovery: u32,
    local_count: u16,
    stack_count: u16,
    first_handler: u32,
    handler_count: u32,
    /// Steps of the current block that have run and are not yet counted.
    uncounted_steps: u32,
};

const Import = struct {
    slot: u16,
    kind: jit.NumberLoopImport.Kind,
    element: TAKind = .u8,
    writes: bool = false,
};

const View = struct {
    /// Value of the source plan that is the typed array.
    source: ValueId,
    slot: u16,
    element: TAKind,
    writes: bool,
    data: ValueId,
};

fn viewDataSlot(index: usize) u8 {
    return @intCast(jit.numeric_scratch_capacity - 2 * index - 2);
}

fn viewLengthSlot(index: usize) u8 {
    return @intCast(jit.numeric_scratch_capacity - 2 * index - 1);
}

/// One loop as a plan of its own: block 0 defines what enters the loop, the
/// loop's blocks follow in bytecode order, then one empty block per edge that
/// leaves it.
const Region = struct {
    entry_ip: u32,
    local_count: u16,
    stack_count: u16,
    handler_count: u16,
    plan: optimizer.Plan,
    rep: representation.RepresentationPlan,
    imports: []const Import,
    views: []const View,
    exits: []const ExitPoint,
    recoveries: []const Recovery,
    /// Per block of the region.
    blocks: []const RegionBlock,
    /// Exit of each element access, by node id.
    node_exits: std.AutoHashMapUnmanaged(ValueId, u32),
};

const RegionBlock = struct {
    origin: u32,
    steps: u32,
    /// Most steps from the start of this header to the next header or exit.
    header_steps: ?u32 = null,
    /// Exit at the start of a header, which has the state before its block.
    header_exit: u32 = 0,
    /// Exit this empty block stands for.
    exit: ?u32 = null,
};

/// Why a loop has no native code.
const Refusal = error{
    OutOfMemory,
    /// The loop can never be taken.
    UnsupportedChunk,
    /// It could be taken with other values in the frame.
    Unobserved,
};

const SourceLoop = struct {
    header: u32,
    body: []bool,
};

fn findLoops(plan: *const optimizer.Plan, arena: std.mem.Allocator) error{OutOfMemory}![]SourceLoop {
    const graph = &plan.graph;
    var loops: std.ArrayListUnmanaged(SourceLoop) = .empty;
    for (graph.edges) |edge| {
        if (edge.kind != .normal or edge.from == Block.none) continue;
        if (plan.blocks[edge.to].start > plan.blocks[edge.from].start) continue;
        const body = for (loops.items) |loop| {
            if (loop.header == edge.to) break loop.body;
        } else new: {
            const body = try arena.alloc(bool, plan.blocks.len);
            @memset(body, false);
            body[edge.to] = true;
            try loops.append(arena, .{ .header = edge.to, .body = body });
            break :new body;
        };
        // Everything that reaches the back edge without passing the header.
        var worklist: std.ArrayListUnmanaged(u32) = .empty;
        if (!body[edge.from]) {
            body[edge.from] = true;
            try worklist.append(arena, edge.from);
        }
        while (worklist.pop()) |block| for (graph.edges) |incoming| {
            if (incoming.to != block or incoming.from == Block.none or body[incoming.from]) continue;
            body[incoming.from] = true;
            try worklist.append(arena, incoming.from);
        };
    }
    return loops.items;
}

/// Whether the blocks form a loop entered only at its header whose bytecode is
/// all loop operations.
fn acceptsLoop(chunk: *const bc.Chunk, plan: *const optimizer.Plan, loop: SourceLoop) bool {
    for (plan.graph.edges) |edge| {
        if (!loop.body[edge.to]) continue;
        if (edge.kind != .normal) return false;
        if (edge.to == loop.header) continue;
        if (edge.from == Block.none or !loop.body[edge.from]) return false;
    }
    for (plan.blocks, loop.body) |block, inside| {
        if (!inside) continue;
        for (chunk.code.items[block.start..block.end]) |inst| if (!loopOperation(inst.op)) return false;
    }
    return true;
}

const Builder = struct {
    arena: std.mem.Allocator,
    chunk: *const bc.Chunk,
    source: *const optimizer.Plan,
    loop: SourceLoop,
    observation: Observation,

    types: []Type = &.{},
    /// Read by an operation, or by a block argument that is.
    read: []bool = &.{},
    /// The value that a block argument always carries, and every other value
    /// itself. The graph passes each local to every block, changed or not.
    carried: []ValueId = &.{},
    /// Arguments of the header that no way around the loop changes. They are what
    /// the frame holds, as if they were made outside.
    invariant: []bool = &.{},
    header_state: optimizer.FrameState = undefined,
    at_header: bool = false,

    nodes: std.ArrayListUnmanaged(ValueNode) = .empty,
    entries: std.ArrayListUnmanaged(representation.ValueEntry) = .empty,
    edges: std.ArrayListUnmanaged(optimizer.Edge) = .empty,
    edge_arguments: std.ArrayListUnmanaged(ValueId) = .empty,
    branches: std.ArrayListUnmanaged(optimizer.BranchValue) = .empty,
    frame_states: std.ArrayListUnmanaged(optimizer.FrameState) = .empty,
    frame_state_values: std.ArrayListUnmanaged(ValueId) = .empty,
    imports: std.ArrayListUnmanaged(Import) = .empty,
    views: std.ArrayListUnmanaged(View) = .empty,
    exits: std.ArrayListUnmanaged(ExitPoint) = .empty,
    recoveries: std.ArrayListUnmanaged(Recovery) = .empty,
    blocks: std.ArrayListUnmanaged(RegionBlock) = .empty,
    node_exits: std.AutoHashMapUnmanaged(ValueId, u32) = .empty,
    /// Region node of a source value.
    mapped: []ValueId = &.{},
    /// Region block of a source block.
    new_block: []u32 = &.{},
    constants: std.AutoHashMapUnmanaged(struct { bits: u64, repr: Representation }, ValueId) = .empty,

    fn graph(self: *const Builder) *const optimizer.ValueGraph {
        return &self.source.graph;
    }

    fn inside(self: *const Builder, id: ValueId) bool {
        const block = self.graph().nodes[id].block;
        return block != Block.none and self.loop.body[block] and !isConstant(self.graph().nodes[id]) and
            self.carried[id] == id and !self.invariant[id];
    }

    fn isConstant(node: ValueNode) bool {
        return switch (node.kind) {
            .constant, .undefined, .null, .true, .false => true,
            else => false,
        };
    }

    fn constantValue(node: ValueNode) Value {
        return switch (node.kind) {
            .undefined => Value.undef(),
            .null => Value.nul(),
            .true => Value.boolVal(true),
            .false => Value.boolVal(false),
            else => Value.fromRawBits(node.immediate),
        };
    }

    /// The value an operation without effect on a Number returns unchanged.
    fn resolve(self: *const Builder, id: ValueId) ValueId {
        var current = self.carried[id];
        while (self.inside(current)) {
            const node = self.graph().nodes[current];
            switch (node.kind) {
                .set_index => current = self.carried[node.third],
                .to_numeric, .pos => {
                    const operand = self.resolve(node.lhs);
                    switch (self.types[operand]) {
                        .int32, .uint32, .float64 => current = operand,
                        else => return current,
                    }
                },
                else => return current,
            }
        }
        return current;
    }

    fn headerSlot(self: *const Builder, id: ValueId) ?u16 {
        const values = self.graph().frame_state_values[self.header_state.first_value..][0 .. self.header_state.local_count + self.header_state.stack_count];
        for (values, 0..) |candidate, slot| if (candidate == id) return @intCast(slot);
        return null;
    }

    fn observed(self: *const Builder, slot: u16) ?Value {
        if (slot < self.header_state.local_count)
            return if (slot < self.observation.slots.len) self.observation.slots[slot] else null;
        // The operand stack belongs to the header where the activation stands.
        const depth = slot - self.header_state.local_count;
        return if (self.at_header and depth < self.observation.stack.len) self.observation.stack[depth] else null;
    }

    fn observedNumber(self: *const Builder, slot: u16) Type {
        const live = self.observed(slot) orelse return .unusable;
        return switch (live.kind()) {
            .number => if (exactInt32(live.asNum()) != null) .int32 else .float64,
            .boolean => .boolean,
            .undefined, .null => .primitive,
            else => .unusable,
        };
    }

    fn observedView(self: *const Builder, slot: u16) ?TAKind {
        const live = self.observed(slot) orelse return null;
        if (!live.isObject()) return null;
        const array = live.asObj().typedArray() orelse return null;
        return array.kind;
    }

    fn exitsWith(self: *const Builder, id: ValueId) bool {
        // Only element accesses need the operand stack of the middle of a block.
        for (self.graph().frame_states) |state| {
            if (state.block == Block.none or !self.loop.body[state.block]) continue;
            if (state.kind != .effect or !self.isElementAccess(state.origin)) continue;
            for (self.graph().frame_state_values[state.first_value..][0 .. state.local_count + state.stack_count]) |candidate|
                if (self.resolve(candidate) == id) return true;
        }
        for (self.graph().edge_states) |state| {
            if (state.from == Block.none or !self.loop.body[state.from] or self.loop.body[state.to]) continue;
            for (self.graph().edge_arguments[state.first_value..][0 .. state.local_count + state.stack_count]) |candidate|
                if (self.resolve(candidate) == id) return true;
        }
        return false;
    }

    fn isElementAccess(self: *const Builder, origin: u32) bool {
        const op = self.chunk.code.items[origin].op;
        return op == .get_index or op == .set_index;
    }

    /// Whether every reader of a value takes it modulo 2^32, so that a sum or
    /// product may be computed in 32 bits.
    fn onlyTruncated(self: *const Builder, id: ValueId) bool {
        for (self.graph().nodes) |user| {
            if (!self.inside(user.id)) continue;
            if (user.kind == .block_argument) continue;
            for ([_]ValueId{ user.lhs, user.rhs, user.third }, 0..) |operand, position| {
                if (operand == none or self.resolve(operand) != id) continue;
                switch (user.kind) {
                    .bit_and, .bit_or, .bit_xor, .bit_not, .shl, .shr, .ushr => {},
                    .set_index => {
                        if (position != 2) return false;
                        const slot = self.headerSlot(self.carried[user.lhs]) orelse return false;
                        switch (self.observedView(slot) orelse return false) {
                            .i8, .u8, .i16, .u16, .i32, .u32 => {},
                            else => return false,
                        }
                    },
                    else => return false,
                }
            }
        }
        for (self.graph().branches) |branch| {
            if (self.loop.body[branch.block] and self.resolve(branch.condition) == id) return false;
        }
        for (self.graph().edges) |edge| {
            if (edge.from == Block.none or !self.loop.body[edge.from]) continue;
            for (self.graph().edge_arguments[edge.first_argument..][0..edge.argument_count]) |argument|
                if (self.resolve(argument) == id) return false;
        }
        return !self.exitsWith(id);
    }

    fn typeOfOperand(self: *const Builder, id: ValueId) Type {
        return self.types[self.resolve(id)];
    }

    fn join(a: Type, b: Type) Type {
        if (a == .unset) return b;
        if (b == .unset or a == b) return a;
        const numbers = (a == .int32 or a == .uint32 or a == .float64) and (b == .int32 or b == .uint32 or b == .float64);
        return if (numbers) .float64 else .unusable;
    }

    fn phiArgument(self: *const Builder, edge_index: usize, phi: ValueNode) ?ValueId {
        const edge = self.graph().edges[edge_index];
        if (phi.immediate >= edge.argument_count) return null;
        return self.graph().edge_arguments[edge.first_argument + @as(usize, @intCast(phi.immediate))];
    }

    fn findCarried(self: *Builder) error{OutOfMemory}!void {
        const nodes = self.graph().nodes;
        self.carried = try self.arena.alloc(ValueId, nodes.len);
        self.invariant = try self.arena.alloc(bool, nodes.len);
        @memset(self.invariant, false);
        for (nodes, self.carried) |node, *carried| {
            const follows = node.kind == .block_argument and node.block != Block.none and
                self.loop.body[node.block] and node.block != self.loop.header;
            // Not known yet, until an edge brings something.
            carried.* = if (follows) none else node.id;
        }
        // An argument goes from unknown to one value to itself, so this ends.
        var changed = true;
        while (changed) {
            changed = false;
            for (nodes) |node| {
                if (node.kind != .block_argument or node.block == Block.none or !self.loop.body[node.block] or
                    node.block == self.loop.header or self.carried[node.id] == node.id) continue;
                var one = self.carried[node.id];
                for (self.graph().edges, 0..) |edge, index| {
                    if (edge.to != node.block) continue;
                    const incoming = if (self.phiArgument(index, node)) |argument| self.carried[argument] else node.id;
                    if (incoming == none or incoming == one) continue;
                    one = if (one == none) incoming else node.id;
                }
                if (one != self.carried[node.id]) {
                    self.carried[node.id] = one;
                    changed = true;
                }
            }
        }
        for (nodes, self.carried) |node, *carried| if (carried.* == none) {
            carried.* = node.id;
        };
        for (nodes) |node| {
            if (node.kind != .block_argument or node.block != self.loop.header) continue;
            self.invariant[node.id] = for (self.graph().edges, 0..) |edge, index| {
                if (edge.to != node.block or edge.from == Block.none or !self.loop.body[edge.from]) continue;
                const argument = self.phiArgument(index, node) orelse break false;
                if (self.carried[argument] != node.id) break false;
            } else true;
        }
    }

    fn markReads(self: *Builder) error{OutOfMemory}!void {
        const nodes = self.graph().nodes;
        self.read = try self.arena.alloc(bool, nodes.len);
        @memset(self.read, false);
        for (nodes) |node| {
            if (!self.inside(node.id) or node.kind == .block_argument) continue;
            for ([_]ValueId{ node.lhs, node.rhs, node.third }) |operand| if (operand != none) {
                self.read[self.carried[operand]] = true;
            };
        }
        for (self.graph().branches) |branch| if (self.loop.body[branch.block]) {
            self.read[self.carried[branch.condition]] = true;
        };
        var changed = true;
        while (changed) {
            changed = false;
            for (nodes) |node| {
                if (!self.inside(node.id) or node.kind != .block_argument or !self.read[node.id]) continue;
                for (self.graph().edges, 0..) |edge, index| {
                    if (edge.to != node.block or edge.from == Block.none or !self.loop.body[edge.from]) continue;
                    const argument = self.carried[self.phiArgument(index, node) orelse continue];
                    if (!self.read[argument]) {
                        self.read[argument] = true;
                        changed = true;
                    }
                }
            }
        }
    }

    fn inferTypes(self: *Builder) Refusal!void {
        const nodes = self.graph().nodes;
        self.types = try self.arena.alloc(Type, nodes.len);
        for (nodes, self.types) |node, *slot| {
            slot.* = .unset;
            if (isConstant(node)) {
                const constant = constantValue(node);
                slot.* = switch (constant.kind()) {
                    .number => if (exactInt32(constant.asNum()) != null) .int32 else .float64,
                    .boolean => .boolean,
                    .undefined, .null => .primitive,
                    else => .unusable,
                };
            } else if (!self.inside(node.id)) {
                const home = self.headerSlot(node.id) orelse {
                    slot.* = .unusable;
                    continue;
                };
                if (self.observedView(home) != null) {
                    slot.* = .view;
                } else {
                    slot.* = self.observedNumber(home);
                    // Another call may pass a fraction where this one has an
                    // integer, and nothing in the loop repairs that.
                    if (slot.* == .int32) slot.* = .float64;
                }
            }
        }
        var changed = true;
        while (changed) {
            changed = false;
            for (nodes) |node| {
                if (!self.inside(node.id)) continue;
                const inferred = try self.inferNode(node);
                if (inferred != self.types[node.id]) {
                    // Types only grow, so the loop ends.
                    std.debug.assert(@backingInt(inferred) >= @backingInt(self.types[node.id]) or inferred == .unset);
                    self.types[node.id] = inferred;
                    changed = true;
                }
            }
        }
    }

    fn inferNode(self: *Builder, node: ValueNode) Refusal!Type {
        const old = self.types[node.id];
        const inferred: Type = switch (node.kind) {
            .block_argument => phi: {
                if (!self.read[node.id]) break :phi .primitive;
                var joined: Type = .unset;
                for (self.graph().edges, 0..) |edge, index| {
                    if (edge.to != node.block or edge.from == Block.none or !self.loop.body[edge.from]) continue;
                    joined = join(joined, self.typeOfOperand(self.phiArgument(index, node) orelse return error.UnsupportedChunk));
                }
                if (node.block == self.loop.header) {
                    // What enters is known first: the edges of the loop depend
                    // on this value in turn, and their types only grow.
                    // An integer that enters where the loop keeps a double is
                    // simply converted; the reverse needs the entry to be one.
                    const entering = self.observedNumber(@intCast(node.immediate));
                    joined = join(joined, entering);
                }
                break :phi joined;
            },
            .bit_and, .bit_or, .bit_xor, .shl, .shr => try self.fromNumbers(node, .int32),
            .ushr => try self.fromNumbers(node, .uint32),
            .bit_not => try self.fromNumbers(node, .int32),
            .lt, .le, .gt, .ge, .eq, .neq => try self.fromNumbers(node, .boolean),
            .eq_strict, .neq_strict => strict: {
                const lhs = self.typeOfOperand(node.lhs);
                const rhs = self.typeOfOperand(node.rhs);
                if (lhs != .unset and rhs != .unset and (lhs == .boolean) != (rhs == .boolean)) break :strict .unusable;
                break :strict try self.fromNumbers(node, .boolean);
            },
            .not => try self.fromNumbers(node, .boolean),
            .branch_predicate => switch (@as(bc.Op, @fromBackingInt(@intCast(node.immediate)))) {
                .jump_if_true_peek, .jump_if_false_peek => try self.fromNumbers(node, .boolean),
                else => .unusable,
            },
            .to_numeric, .pos => numeric: {
                const operand = self.typeOfOperand(node.lhs);
                break :numeric if (operand == .boolean) .int32 else try self.fromNumbers(node, operand);
            },
            .div, .mod, .neg, .inc, .dec => try self.fromNumbers(node, .float64),
            .add, .sub, .mul => arithmetic: {
                const lhs = self.typeOfOperand(node.lhs);
                const rhs = self.typeOfOperand(node.rhs);
                if (lhs.isInteger() and rhs.isInteger() and old != .float64 and self.onlyTruncated(node.id) and
                    (node.kind != .mul or self.smallConstant(node.lhs) or self.smallConstant(node.rhs)))
                    break :arithmetic .int32;
                break :arithmetic try self.fromNumbers(node, .float64);
            },
            .get_index => element: {
                if (self.typeOfOperand(node.lhs) != .view) return self.unobserved(node.lhs);
                if (try self.fromNumbers2(node.rhs, .boolean) == .unusable) break :element .unusable;
                break :element switch (self.observedView(self.headerSlot(self.carried[node.lhs]).?).?) {
                    .i8, .u8, .u8c, .i16, .u16, .i32 => .int32,
                    .u32 => .uint32,
                    .f32, .f64 => .float64,
                    .f16, .i64, .u64 => .unusable,
                };
            },
            .set_index => element: {
                if (self.typeOfOperand(node.lhs) != .view) return self.unobserved(node.lhs);
                switch (self.observedView(self.headerSlot(self.carried[node.lhs]).?).?) {
                    .i8, .u8, .i16, .u16, .i32, .u32, .f32, .f64 => {},
                    .u8c, .f16, .i64, .u64 => break :element .unusable,
                }
                if (try self.fromNumbers2(node.rhs, .boolean) == .unusable or
                    try self.fromNumbers2(node.third, .boolean) == .unusable) break :element .unusable;
                // The value of the expression is the value stored.
                break :element .primitive;
            },
            else => .unusable,
        };
        if (inferred == .unusable) return error.Unobserved;
        return if (@backingInt(inferred) < @backingInt(old)) old else inferred;
    }

    /// An access whose object is not a typed array now may meet one later,
    /// unless the object is made inside the loop.
    fn unobserved(self: *const Builder, object: ValueId) Refusal {
        return if (self.inside(self.carried[object])) error.UnsupportedChunk else error.Unobserved;
    }

    fn smallConstant(self: *const Builder, id: ValueId) bool {
        const node = self.graph().nodes[self.resolve(id)];
        if (!isConstant(node)) return false;
        const constant = constantValue(node);
        if (!constant.isNumber()) return false;
        // The product with a 32-bit integer is exact as a double.
        const integer = exactInt32(constant.asNum()) orelse return false;
        return integer >= -(1 << 20) and integer <= 1 << 20;
    }

    fn fromNumbers2(self: *const Builder, operand: ValueId, result: Type) Refusal!Type {
        const operand_type = self.typeOfOperand(operand);
        if (operand_type == .unset) return .unset;
        return if (operand_type.isNumeric()) result else .unusable;
    }

    fn fromNumbers(self: *const Builder, node: ValueNode, result: Type) Refusal!Type {
        for ([_]ValueId{ node.lhs, node.rhs }) |operand| {
            if (operand == none) continue;
            const operand_type = self.typeOfOperand(operand);
            if (operand_type == .unset) return .unset;
            if (!operand_type.isNumeric()) return .unusable;
        }
        return result;
    }

    // ---- Building the region ------------------------------------------------

    fn append(self: *Builder, node: ValueNode, repr: Representation) Refusal!ValueId {
        if (self.nodes.items.len >= max_region_nodes) return error.UnsupportedChunk;
        const id: ValueId = @intCast(self.nodes.items.len);
        var copy = node;
        copy.id = id;
        copy.may_have_effect = false;
        try self.nodes.append(self.arena, copy);
        try self.entries.append(self.arena, .{
            .repr = repr,
            .reg_class = if (repr == .float64) .fpr else .gpr,
            .needs_gc_root = false,
        });
        return id;
    }

    fn constantAs(self: *Builder, bits: u64, repr: Representation) Refusal!ValueId {
        const found = try self.constants.getOrPut(self.arena, .{ .bits = bits, .repr = repr });
        if (!found.found_existing) found.value_ptr.* = try self.append(.{
            .id = undefined,
            .block = 0,
            .origin = self.source.blocks[self.loop.header].start,
            .kind = .constant,
            .immediate = bits,
        }, repr);
        return found.value_ptr.*;
    }

    fn importSlot(self: *Builder, slot: u16, repr: Representation) Refusal!ValueId {
        try self.imports.append(self.arena, .{ .slot = slot, .kind = switch (repr) {
            .float64 => .float64,
            .int32 => .int32,
            .boolean => .boolean,
            .boxed_primitive => .primitive,
            // A value that enters is never typed uint32.
            .uint32, .boxed_managed => return error.UnsupportedChunk,
        } });
        return self.append(.{
            .id = undefined,
            .block = 0,
            .origin = self.source.blocks[self.loop.header].start,
            .kind = .argument,
            .immediate = self.imports.items.len - 1,
        }, repr);
    }

    /// The region's node for a source value that is not a constant.
    fn use(self: *Builder, id: ValueId) Refusal!ValueId {
        if (self.mapped[id] != none) return self.mapped[id];
        // Everything inside the loop is mapped before it is used, except by a
        // block argument, whose uses are added last.
        if (self.inside(id)) return error.UnsupportedChunk;
        const slot = self.headerSlot(id) orelse return error.UnsupportedChunk;
        if (self.types[id] == .unusable) return error.Unobserved;
        self.mapped[id] = try self.importSlot(slot, self.types[id].representationOf());
        return self.mapped[id];
    }

    /// An operand as an operation wants it. Values keep the register they have
    /// and are converted where they are used; constants are made to fit.
    fn operandAs(self: *Builder, id: ValueId, wanted: Representation) Refusal!ValueId {
        const resolved = self.resolve(id);
        const node = self.graph().nodes[resolved];
        if (!isConstant(node)) return self.use(resolved);
        const constant_value = constantValue(node);
        const number: f64 = switch (constant_value.kind()) {
            .number => constant_value.asNum(),
            .boolean => if (constant_value.asBool()) 1 else 0,
            else => return error.UnsupportedChunk,
        };
        return switch (wanted) {
            .int32 => self.constantAs(@as(u32, @bitCast(Value.num(number).toInt32())), .int32),
            .float64 => self.constantAs(@bitCast(number), .float64),
            else => error.UnsupportedChunk,
        };
    }

    fn comparisonOperands(self: *Builder, node: ValueNode) Refusal![2]ValueId {
        const lhs = self.resolve(node.lhs);
        const rhs = self.resolve(node.rhs);
        // A constant takes the form of the value it is compared with. As an
        // integer it must be exact and signed like the other side.
        const lhs_constant = isConstant(self.graph().nodes[lhs]);
        const other = self.types[if (lhs_constant) rhs else lhs];
        const constant_type = self.types[if (lhs_constant) lhs else rhs];
        const wanted: Representation = if ((other == .int32 or other == .boolean) and constant_type.isInteger()) .int32 else .float64;
        return .{ try self.operandAs(lhs, wanted), try self.operandAs(rhs, wanted) };
    }

    /// A value in the representation of the block argument it is passed to.
    fn converted(self: *Builder, id: ValueId, wanted: Representation, block: u32, origin: u32) Refusal!ValueId {
        const resolved = self.resolve(id);
        const node = self.graph().nodes[resolved];
        if (isConstant(node)) {
            if (wanted == .boxed_primitive) return self.constantAs(constantValue(node).rawBits(), .boxed_primitive);
            if (wanted == .boolean) return self.constantAs(@intFromBool(constantValue(node).asBool()), .boolean);
            if (wanted == .uint32) return self.constantAs(@as(u32, @bitCast(constantValue(node).toInt32())), .uint32);
            return self.operandAs(resolved, wanted);
        }
        const from = try self.use(resolved);
        if (self.entries.items[from].repr == wanted) return from;
        if (self.types[resolved] == .view) return error.UnsupportedChunk;
        return self.append(.{ .id = undefined, .block = block, .origin = origin, .kind = .convert, .lhs = from }, wanted);
    }

    fn viewOf(self: *Builder, id: ValueId, writes: bool) Refusal!usize {
        for (self.views.items, 0..) |*view, index| if (view.source == id) {
            view.writes = view.writes or writes;
            return index;
        };
        const slot = self.headerSlot(id) orelse return error.UnsupportedChunk;
        const index = self.views.items.len;
        const data = try self.append(.{
            .id = undefined,
            .block = 0,
            .origin = self.source.blocks[self.loop.header].start,
            .kind = .binding_base,
            .immediate = index,
        }, .boxed_primitive);
        try self.views.append(self.arena, .{
            .source = id,
            .slot = slot,
            .element = self.observedView(slot) orelse return error.Unobserved,
            .writes = writes,
            .data = data,
        });
        return index;
    }

    /// Record how bytecode continues with `values`, and that the region reads
    /// the ones it computes at this point.
    fn addExit(
        self: *Builder,
        kind: optimizer.FrameStateKind,
        block: u32,
        origin: u32,
        exit_ip: u32,
        values: []const ValueId,
        local_count: u32,
        first_handler: u32,
        handler_count: u32,
        uncounted_steps: u32,
    ) Refusal!u32 {
        if (values.len > exit_slots or handler_count > 64) return error.UnsupportedChunk;
        const first_recovery: u32 = @intCast(self.recoveries.items.len);
        const first_value: u32 = @intCast(self.frame_state_values.items.len);
        for (values) |id| {
            const resolved = self.resolve(id);
            const node = self.graph().nodes[resolved];
            const recovery: Recovery = if (isConstant(node))
                .{ .constant = constantValue(node).rawBits() }
            else if (!self.inside(resolved)) from_outside: {
                const slot = self.headerSlot(resolved) orelse return error.UnsupportedChunk;
                // Frame slots are not written before the exit is complete.
                if (slot < self.header_state.local_count) break :from_outside .{ .frame_slot = std.math.cast(u8, slot) orelse return error.UnsupportedChunk };
                if (!self.types[resolved].isNumeric()) return error.UnsupportedChunk;
                break :from_outside .{ .node = try self.use(resolved) };
            } else .{ .node = try self.use(resolved) };
            try self.recoveries.append(self.arena, recovery);
            if (recovery == .node) try self.frame_state_values.append(self.arena, recovery.node);
        }
        const state: u32 = @intCast(self.frame_states.items.len);
        try self.frame_states.append(self.arena, .{
            .kind = kind,
            .block = block,
            .origin = origin,
            .first_value = first_value,
            .local_count = @intCast(self.frame_state_values.items.len - first_value),
            .stack_count = 0,
            .first_handler = 0,
            .handler_count = 0,
        });
        const index: u32 = @intCast(self.exits.items.len);
        try self.exits.append(self.arena, .{
            .frame_state = state,
            .exit_ip = exit_ip,
            .first_recovery = first_recovery,
            .local_count = @intCast(local_count),
            .stack_count = @intCast(values.len - local_count),
            .first_handler = first_handler,
            .handler_count = handler_count,
            .uncounted_steps = uncounted_steps,
        });
        return index;
    }

    fn buildNode(self: *Builder, node: ValueNode, block: u32) Refusal!void {
        if (self.resolve(node.id) != node.id and node.kind != .set_index) return;
        const repr = self.types[node.id].representationOf();
        var built: ValueNode = .{ .id = undefined, .block = block, .origin = node.origin, .kind = node.kind };
        switch (node.kind) {
            // The branch reads its operand.
            .branch_predicate => return,
            .bit_and, .bit_or, .bit_xor, .shl, .shr, .ushr => {
                built.lhs = try self.operandAs(node.lhs, .int32);
                built.rhs = try self.operandAs(node.rhs, .int32);
            },
            .bit_not => built.lhs = try self.operandAs(node.lhs, .int32),
            .lt, .le, .gt, .ge, .eq, .neq, .eq_strict, .neq_strict => {
                const operands = try self.comparisonOperands(node);
                built.lhs = operands[0];
                built.rhs = operands[1];
            },
            .add, .sub, .mul => {
                const wanted: Representation = if (repr == .int32) .int32 else .float64;
                built.lhs = try self.operandAs(node.lhs, wanted);
                built.rhs = try self.operandAs(node.rhs, wanted);
            },
            .div, .mod => {
                built.lhs = try self.operandAs(node.lhs, .float64);
                built.rhs = try self.operandAs(node.rhs, .float64);
            },
            .neg => built.lhs = try self.operandAs(node.lhs, .float64),
            .inc, .dec => {
                built.kind = if (node.kind == .inc) .add else .sub;
                built.lhs = try self.operandAs(node.lhs, .float64);
                built.rhs = try self.constantAs(@bitCast(@as(f64, 1)), .float64);
            },
            .not => built.lhs = try self.operandAs(node.lhs, .float64),
            // Only a Boolean is left here, which becomes 0 or 1.
            .to_numeric, .pos => {
                built.kind = .convert;
                built.lhs = try self.operandAs(node.lhs, .int32);
            },
            .get_index, .set_index => {
                const writes = node.kind == .set_index;
                const view = try self.viewOf(self.carried[node.lhs], writes);
                built.kind = if (writes) .store_element else .load_element;
                built.lhs = self.views.items[view].data;
                built.rhs = try self.operandAs(node.rhs, if (self.types[self.resolve(node.rhs)] == .int32) .int32 else .float64);
                built.immediate = view;
                if (writes) built.third = try self.operandAs(node.third, switch (self.views.items[view].element) {
                    .f32, .f64 => .float64,
                    else => .int32,
                });
                const state = for (self.graph().frame_states) |state| {
                    if (state.kind == .effect and state.block == node.block and state.origin == node.origin) break state;
                } else return error.UnsupportedChunk;
                const exit = try self.addExit(
                    .effect,
                    block,
                    node.origin,
                    node.origin,
                    self.graph().frame_state_values[state.first_value..][0 .. state.local_count + state.stack_count],
                    state.local_count,
                    state.first_handler,
                    state.handler_count,
                    node.origin - self.source.blocks[node.block].start,
                );
                const id = try self.append(built, if (writes) .boxed_primitive else repr);
                try self.node_exits.put(self.arena, id, exit);
                if (!writes) self.mapped[node.id] = id;
                return;
            },
            else => return error.UnsupportedChunk,
        }
        self.mapped[node.id] = try self.append(built, repr);
    }

    fn build(self: *Builder) Refusal!Region {
        const source = self.source;
        const source_graph = self.graph();
        const header_block = source.blocks[self.loop.header];
        self.at_header = self.observation.entry_ip == header_block.start;
        self.header_state = for (source_graph.frame_states) |state| {
            if (state.kind == .block_entry and state.block == self.loop.header) break state;
        } else return error.UnsupportedChunk;
        const slot_count = self.header_state.local_count + self.header_state.stack_count;
        if (slot_count > exit_slots) return error.UnsupportedChunk;
        for (source_graph.edges, source_graph.edge_states) |edge, state|
            if (edge.argument_count != state.local_count + state.stack_count) return error.UnsupportedChunk;

        try self.findCarried();
        try self.markReads();
        try self.inferTypes();
        for (source_graph.nodes) |node| if (self.inside(node.id) and self.types[node.id] == .unset) return error.UnsupportedChunk;

        self.mapped = try self.arena.alloc(ValueId, source_graph.nodes.len);
        @memset(self.mapped, none);
        self.new_block = try self.arena.alloc(u32, source.blocks.len);
        @memset(self.new_block, Block.none);
        try self.blocks.append(self.arena, .{ .origin = header_block.start, .steps = 0 });
        // The header first: only it has an edge from the entry block.
        self.new_block[self.loop.header] = 1;
        try self.blocks.append(self.arena, .{ .origin = header_block.start, .steps = header_block.instruction_count });
        for (source.blocks, 0..) |block, index| {
            if (!self.loop.body[index] or index == self.loop.header) continue;
            self.new_block[index] = @intCast(self.blocks.items.len);
            try self.blocks.append(self.arena, .{ .origin = block.start, .steps = block.instruction_count });
        }

        // Block arguments of all blocks, since a back edge reads later ones.
        for (source_graph.nodes) |node| {
            if (!self.inside(node.id) or node.kind != .block_argument) continue;
            self.mapped[node.id] = try self.append(.{
                .id = undefined,
                .block = self.new_block[node.block],
                .origin = node.origin,
                .kind = .block_argument,
                .immediate = node.immediate,
            }, self.types[node.id].representationOf());
        }
        // Blocks are in bytecode order, in which a definition precedes its uses
        // unless it comes around a back edge into a block argument.
        // Block 0 defines what the loop needs from outside, so whatever is added
        // to it on the way is still ahead of the loop.
        for (source.blocks, 0..) |block, index| {
            if (!self.loop.body[index]) continue;
            const new = self.new_block[index];
            if (self.isHeader(new)) {
                const state = for (source_graph.frame_states) |state| {
                    if (state.kind == .block_entry and state.block == index) break state;
                } else return error.UnsupportedChunk;
                self.blocks.items[new].header_exit = try self.addExit(
                    .block_entry,
                    new,
                    block.start,
                    block.start,
                    source_graph.frame_state_values[state.first_value..][0 .. state.local_count + state.stack_count],
                    state.local_count,
                    state.first_handler,
                    state.handler_count,
                    0,
                );
            }
            for (source_graph.nodes) |node| {
                if (node.block != index or !self.inside(node.id) or node.kind == .block_argument) continue;
                if (node.origin < block.start or node.origin >= block.end) return error.UnsupportedChunk;
                try self.buildNode(node, new);
            }
        }
        try self.buildEntryEdge();
        for (source.blocks, 0..) |_, index| if (self.loop.body[index]) try self.buildEdges(@intCast(index));
        try self.measureHeaders();

        return self.finish();
    }

    /// Whether a region block is entered by an edge that goes back.
    fn isHeader(self: *const Builder, block: u32) bool {
        for (self.graph().edges) |edge| {
            if (edge.from == Block.none or !self.loop.body[edge.from] or !self.loop.body[edge.to]) continue;
            if (self.new_block[edge.to] == block and self.new_block[edge.from] >= block) return true;
        }
        return false;
    }

    fn buildEntryEdge(self: *Builder) Refusal!void {
        const first: u32 = @intCast(self.edge_arguments.items.len);
        for (self.graph().nodes) |node| {
            if (node.block != self.loop.header or node.kind != .block_argument or !self.inside(node.id)) continue;
            try self.edge_arguments.append(self.arena, try self.importSlot(@intCast(node.immediate), self.types[node.id].representationOf()));
        }
        try self.edges.append(self.arena, .{
            .from = 0,
            .to = 1,
            .first_argument = first,
            .argument_count = @intCast(self.edge_arguments.items.len - first),
        });
    }

    fn buildEdges(self: *Builder, index: u32) Refusal!void {
        const source_graph = self.graph();
        const block = self.source.blocks[index];
        const from = self.new_block[index];
        const last = block.end - 1;
        var successors: [2]u32 = .{ Block.none, Block.none };
        var targets: [2]u32 = .{ Block.none, Block.none };
        var count: usize = 0;
        for (source_graph.edges, source_graph.edge_states, 0..) |edge, state, edge_index| {
            if (edge.from != index) continue;
            if (edge.kind != .normal or count == 2) return error.UnsupportedChunk;
            targets[count] = edge.to;
            if (self.loop.body[edge.to]) {
                successors[count] = self.new_block[edge.to];
                const first: u32 = @intCast(self.edge_arguments.items.len);
                for (source_graph.nodes) |node| {
                    if (node.block != edge.to or node.kind != .block_argument or !self.inside(node.id)) continue;
                    const argument = self.phiArgument(edge_index, node) orelse return error.UnsupportedChunk;
                    try self.edge_arguments.append(self.arena, try self.converted(argument, self.types[node.id].representationOf(), from, last));
                }
                try self.edges.append(self.arena, .{
                    .from = from,
                    .to = successors[count],
                    .first_argument = first,
                    .argument_count = @intCast(self.edge_arguments.items.len - first),
                });
            } else {
                const exit_block: u32 = @intCast(self.blocks.items.len);
                successors[count] = exit_block;
                const target = self.source.blocks[edge.to].start;
                const exit = try self.addExit(
                    .block_entry,
                    exit_block,
                    target,
                    target,
                    source_graph.edge_arguments[state.first_value..][0 .. state.local_count + state.stack_count],
                    state.local_count,
                    state.first_handler,
                    state.handler_count,
                    0,
                );
                try self.blocks.append(self.arena, .{ .origin = target, .steps = 0, .exit = exit });
                try self.edges.append(self.arena, .{
                    .from = from,
                    .to = exit_block,
                    .first_argument = @intCast(self.edge_arguments.items.len),
                    .argument_count = 0,
                });
            }
            count += 1;
        }
        if (count == 0) return error.UnsupportedChunk;
        if (count == 1) return;
        const branch = for (source_graph.branches) |branch| {
            if (branch.block == index) break branch;
        } else return error.UnsupportedChunk;
        const condition_node = source_graph.nodes[self.carried[branch.condition]];
        const condition = self.resolve(if (condition_node.kind == .branch_predicate) condition_node.lhs else condition_node.id);
        if (isConstant(source_graph.nodes[condition])) return error.UnsupportedChunk;
        if (!self.types[condition].isNumeric()) return error.Unobserved;
        if (targets[0] == targets[1]) return error.UnsupportedChunk;
        try self.branches.append(self.arena, .{
            .block = from,
            .origin = branch.origin,
            .condition = try self.use(condition),
            .false_block = if (branch.false_block == targets[0]) successors[0] else successors[1],
            .true_block = if (branch.true_block == targets[0]) successors[0] else successors[1],
        });
    }

    /// Longest path from each header of the region to the next check.
    fn measureHeaders(self: *Builder) Refusal!void {
        const count = self.blocks.items.len;
        const is_header = try self.arena.alloc(bool, count);
        for (is_header, 0..) |*header, block| header.* = self.isHeader(@intCast(block));
        const longest = try self.arena.alloc(u32, count);
        // Every edge that is not to a header goes forward, so one pass from the
        // end sees successors first.
        var block = count;
        while (block > 1) {
            block -= 1;
            var rest: u32 = 0;
            for (self.edges.items) |edge| {
                if (edge.from != block or is_header[edge.to]) continue;
                if (edge.to <= block) return error.UnsupportedChunk;
                rest = @max(rest, longest[edge.to]);
            }
            longest[block] = std.math.add(u32, self.blocks.items[block].steps, rest) catch return error.UnsupportedChunk;
            if (longest[block] > max_steps_between_headers) return error.UnsupportedChunk;
            if (is_header[block]) self.blocks.items[block].header_steps = longest[block];
        }
    }

    fn finish(self: *Builder) Refusal!Region {
        if (2 * self.views.items.len > spill_slots / 2 or self.imports.items.len > exit_slots) return error.UnsupportedChunk;
        const blocks = try self.arena.alloc(Block, self.blocks.items.len);
        for (blocks, self.blocks.items, 0..) |*block, info, id| {
            block.* = .{
                .id = @intCast(id),
                .start = info.origin,
                .end = info.origin,
                .first_instruction = 0,
                .instruction_count = info.steps,
            };
            for (self.edges.items) |edge| if (edge.from == id) {
                block.successors[block.successor_count] = edge.to;
                block.successor_count += 1;
            };
        }
        return .{
            .entry_ip = self.source.blocks[self.loop.header].start,
            .local_count = @intCast(self.header_state.local_count),
            .stack_count = @intCast(self.header_state.stack_count),
            .handler_count = @intCast(self.header_state.handler_count),
            .plan = .{
                .allocator = self.arena,
                .blocks = blocks,
                .instructions = &.{},
                .graph = .{
                    .allocator = self.arena,
                    .nodes = self.nodes.items,
                    .edges = self.edges.items,
                    .edge_arguments = self.edge_arguments.items,
                    .returns = &.{},
                    .branches = self.branches.items,
                    .frame_states = self.frame_states.items,
                    .frame_state_values = self.frame_state_values.items,
                    .handler_states = &.{},
                    .edge_states = &.{},
                    .exceptional_targets = &.{},
                },
            },
            .rep = .{ .allocator = self.arena, .entries = self.entries.items, .conversions = &.{}, .stats = .{} },
            .imports = self.imports.items,
            .views = self.views.items,
            .exits = self.exits.items,
            .recoveries = self.recoveries.items,
            .blocks = self.blocks.items,
            .node_exits = self.node_exits,
        };
    }
};

fn exactInt32(number: f64) ?i32 {
    if (!(number >= std.math.minInt(i32) and number <= std.math.maxInt(i32))) return null;
    const integer: i32 = @intFromFloat(number);
    const back: f64 = @floatFromInt(integer);
    // Comparing the bits keeps negative zero a double.
    return if (@as(u64, @bitCast(back)) == @as(u64, @bitCast(number))) integer else null;
}

// ---- Entering a loop ----------------------------------------------------------

/// Check what the code of `entry` assumes about the values that enter the loop
/// and store them, converted, where it reads them. Nothing else is written, so
/// the loop can still run as bytecode when this returns false.
pub fn prepare(
    metadata: *const jit.NumberLoopMetadata,
    entry: jit.NumberLoopEntry,
    slots: []const Value,
    stack: []const Value,
    scratch: *[jit.numeric_scratch_capacity]u64,
) bool {
    // The code addresses array bytes without the element locks of that mode.
    if (value.Object.element_locks_enabled.load(.monotonic)) return false;
    for (metadata.imports[entry.first_import..][0..entry.import_count]) |import| {
        const live = if (import.slot < entry.local_count) slots[import.slot] else stack[import.slot - entry.local_count];
        scratch[import.destination] = switch (import.kind) {
            .float64 => if (live.isNumber()) @bitCast(live.asNum()) else return false,
            .int32 => if (live.isNumber()) @as(u32, @bitCast(exactInt32(live.asNum()) orelse return false)) else return false,
            .boolean => if (live.isBoolean()) @intFromBool(live.asBool()) else return false,
            .primitive => switch (live.kind()) {
                .number, .boolean, .undefined, .null => live.rawBits(),
                // Not rooted in native scratch.
                .string, .object => return false,
            },
            .view => {
                if (!prepareView(import, live, scratch)) return false;
                continue;
            },
        };
    }
    return true;
}

fn prepareView(import: jit.NumberLoopImport, live: Value, scratch: *[jit.numeric_scratch_capacity]u64) bool {
    if (!live.isObject()) return false;
    const array = live.asObj().typedArray() orelse return false;
    if (@backingInt(array.kind) != import.element) return false;
    // An array without elements has no address, and nothing to do natively.
    const first = array.plainElement(0, import.writes) orelse return false;
    if (array.length > std.math.maxInt(i32)) return false;
    scratch[import.destination] = @intFromPtr(first);
    scratch[import.destination + 1] = array.length;
    return true;
}

/// Derive the array addresses of a running loop again after other code ran.
/// False when one of them is no longer what the loop was compiled for.
pub fn refreshViews(
    metadata: *const jit.NumberLoopMetadata,
    entry: jit.NumberLoopEntry,
    slots: []const Value,
    stack: []const Value,
    scratch: *[jit.numeric_scratch_capacity]u64,
) bool {
    if (value.Object.element_locks_enabled.load(.monotonic)) return false;
    for (metadata.imports[entry.first_import..][0..entry.import_count]) |import| {
        if (import.kind != .view) continue;
        const live = if (import.slot < entry.local_count) slots[import.slot] else stack[import.slot - entry.local_count];
        if (!prepareView(import, live, scratch)) return false;
    }
    return true;
}

// ---- Machine code -------------------------------------------------------------

const frame_register = 19;
const temporary_a = 20;
const scratch_register = 21;
/// Steps left before a header must not be passed, and the step count at which
/// none are left: their difference is the number of steps so far.
const window_register = 22;
const limit_register = 23;
const temporary_b = 24;
const temporary_x = 16;
const temporary_y = 17;
const temporary_f = 30;
const temporary_g = 31;
const temporary_h = 29;

const register_options: regalloc.Options = .{
    .managed_in_registers = false,
    // Registers a call may change, less the temporaries: the code calls only in
    // places that save what is live, and has no register pairs of its own to
    // save in the common case.
    .gpr = 0xffff,
    .fpr = 0x1fff00ff,
};

fn frameOffset(comptime field: []const u8) u15 {
    return @intCast(@offsetOf(jit.NativeFrame, field));
}

fn scratchOffset(slot: usize) u15 {
    return @intCast(slot * 8);
}

const Emitter = struct {
    arena: std.mem.Allocator,
    a: *aarch64.Assembler,
    pc_map: *jit.NativePcMapBuilder,
    region: *const Region,
    allocation: *const regalloc.RegAllocPlan,
    first_deopt: u32,
    returns: *std.ArrayListUnmanaged(usize),

    positions: []?usize = &.{},
    patches: std.ArrayListUnmanaged(Patch) = .empty,
    /// Element accesses that leave, by the exit they take.
    exit_patches: std.ArrayListUnmanaged(ExitPatch) = .empty,
    slow_calls: std.ArrayListUnmanaged(SlowCall) = .empty,
    services: std.ArrayListUnmanaged(Service) = .empty,
    used_gpr: u32 = 0,
    used_fpr: u32 = 0,

    const Patch = struct { at: usize, conditional: bool, block: u32 };
    const ExitPatch = struct { at: usize, exit: u32 };
    const SlowCall = struct { from: [4]usize, count: u8, back: usize, result: ValueId };
    const Service = struct { block: u32, from: usize, back: usize, steps: u32 };

    const EmitError = aarch64.EmitError || error{ UnsupportedChunk, InvalidOffset, InvalidBranch, BranchOutOfRange };

    fn repr(self: *const Emitter, id: ValueId) Representation {
        return self.region.rep.entries[id].repr;
    }

    fn node(self: *const Emitter, id: ValueId) ValueNode {
        return self.region.plan.graph.nodes[id];
    }

    fn spillOffset(self: *const Emitter, slot: u16) EmitError!u15 {
        _ = self;
        return scratchOffset(spill_base + @as(usize, slot));
    }

    // -- Instructions this generator needs and the others do not --

    fn word(self: *Emitter, base: u32, rd: u5, rn: u5, rm: u5) EmitError!void {
        try self.a.emit32(base | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rd);
    }

    /// `fjcvtzs wd, dn`: exactly ECMAScript ToInt32. In every processor the
    /// optimizer supports (ARMv8.3).
    fn toInt32(self: *Emitter, rd: u5, fn_: u5) EmitError!void {
        try self.a.emit32(0x1e7e_0000 | (@as(u32, fn_) << 5) | rd);
    }

    fn compareZeroFloat(self: *Emitter, fn_: u5) EmitError!void {
        try self.a.emit32(0x1e60_2008 | (@as(u32, fn_) << 5));
    }

    fn absoluteFloat(self: *Emitter, fd: u5, fn_: u5) EmitError!void {
        try self.a.emit32(0x1e60_c000 | (@as(u32, fn_) << 5) | fd);
    }

    fn compareWord(self: *Emitter, rn: u5, rm: u5) EmitError!void {
        try self.word(0x6b00_0000, 31, rn, rm);
    }

    // -- Values --

    /// A 32-bit integer (or a Boolean as 0 or 1), zero-extended, in a register.
    fn integer(self: *Emitter, id: ValueId, temporary: u5, float_temporary: u5) EmitError!u5 {
        if (self.repr(id) == .float64) {
            try self.toInt32(temporary, try self.float(id, float_temporary));
            return temporary;
        }
        return self.general(id, temporary);
    }

    fn general(self: *Emitter, id: ValueId, temporary: u5) EmitError!u5 {
        switch (self.allocation.locationOf(id)) {
            .gpr => |register| return @intCast(register),
            .unboxed_spill => |slot| {
                try self.a.load64(temporary, scratch_register, try self.spillOffset(slot));
                return temporary;
            },
            else => return error.UnsupportedChunk,
        }
    }

    fn float(self: *Emitter, id: ValueId, temporary: u5) EmitError!u5 {
        switch (self.repr(id)) {
            .float64 => switch (self.allocation.locationOf(id)) {
                .fpr => |register| return @intCast(register),
                .unboxed_spill => |slot| {
                    try self.a.loadFloat64(temporary, scratch_register, try self.spillOffset(slot));
                    return temporary;
                },
                else => return error.UnsupportedChunk,
            },
            .int32, .boolean => try self.a.convertSigned32ToFloat64(temporary, try self.general(id, temporary_x)),
            .uint32 => try self.a.convertUnsigned32ToFloat64(temporary, try self.general(id, temporary_x)),
            else => return error.UnsupportedChunk,
        }
        return temporary;
    }

    /// The register to compute a value into; `store` completes it.
    fn target(self: *const Emitter, id: ValueId, temporary: u5) EmitError!u5 {
        return switch (self.allocation.locationOf(id)) {
            .gpr, .fpr => |register| @intCast(register),
            .unboxed_spill => temporary,
            else => error.UnsupportedChunk,
        };
    }

    fn store(self: *Emitter, id: ValueId, register: u5) EmitError!void {
        switch (self.allocation.locationOf(id)) {
            .unboxed_spill => |slot| if (self.repr(id) == .float64)
                try self.a.storeFloat64(register, scratch_register, try self.spillOffset(slot))
            else
                try self.a.store64(register, scratch_register, try self.spillOffset(slot)),
            else => {},
        }
    }

    /// The value as a NaN-boxed Value. Only here does an unusual NaN become the
    /// one that boxing uses, so arithmetic need not care.
    fn boxed(self: *Emitter, id: ValueId, into: u5) EmitError!void {
        switch (self.repr(id)) {
            .boxed_primitive => {
                const register = try self.general(id, into);
                if (register != into) try self.a.moveRegister64(into, register);
            },
            .boolean => {
                const register = try self.general(id, into);
                std.debug.assert(register != temporary_y and into != temporary_y);
                try self.a.movImmediate64(temporary_y, Value.boolVal(false).rawBits());
                try self.a.addRegister64(into, temporary_y, register);
            },
            .float64 => {
                const register = try self.float(id, temporary_f);
                try self.a.moveRegisterFromFloat64(into, register);
                try self.a.compareFloat64(register, register);
                const ordered = try self.a.branchConditionPlaceholder(.vc);
                try self.a.movImmediate64(into, Value.num(std.math.nan(f64)).rawBits());
                try self.a.patchConditionBranch(ordered, self.a.position());
            },
            else => try self.a.moveRegisterFromFloat64(into, try self.float(id, temporary_f)),
        }
    }

    fn move(self: *Emitter, operation: regalloc.MoveOp) EmitError!void {
        switch (operation.dst) {
            .gpr => |to| switch (operation.src) {
                .gpr => |from| try self.a.moveRegister64(@intCast(to), @intCast(from)),
                .unboxed_spill => |slot| try self.a.load64(@intCast(to), scratch_register, try self.spillOffset(slot)),
                else => return error.UnsupportedChunk,
            },
            .fpr => |to| switch (operation.src) {
                .fpr => |from| try self.a.moveFloat64(@intCast(to), @intCast(from)),
                .unboxed_spill => |slot| try self.a.loadFloat64(@intCast(to), scratch_register, try self.spillOffset(slot)),
                else => return error.UnsupportedChunk,
            },
            .unboxed_spill => |slot| switch (operation.src) {
                .gpr => |from| try self.a.store64(@intCast(from), scratch_register, try self.spillOffset(slot)),
                .fpr => |from| try self.a.storeFloat64(@intCast(from), scratch_register, try self.spillOffset(slot)),
                else => return error.UnsupportedChunk,
            },
            else => return error.UnsupportedChunk,
        }
    }

    // -- Operations --

    /// Set the flags for a comparison and return the condition for true. An
    /// unordered comparison leaves every one of these false except `ne`.
    fn compare(self: *Emitter, operation: ValueNode) EmitError!aarch64.Condition {
        const lhs = self.repr(operation.lhs);
        const rhs = self.repr(operation.rhs);
        const signed = (lhs == .int32 or lhs == .boolean) and (rhs == .int32 or rhs == .boolean);
        if (signed or (lhs == .uint32 and rhs == .uint32)) {
            const left = try self.general(operation.lhs, temporary_x);
            try self.compareWord(left, try self.general(operation.rhs, temporary_y));
            return switch (operation.kind) {
                .lt => if (signed) .lt else .lo,
                .le => if (signed) .le else .ls,
                .gt => if (signed) .gt else .hi,
                .ge => if (signed) .ge else .hs,
                .eq, .eq_strict => .eq,
                .neq, .neq_strict => .ne,
                else => error.UnsupportedChunk,
            };
        }
        const left = try self.float(operation.lhs, temporary_f);
        try self.a.compareFloat64(left, try self.float(operation.rhs, temporary_g));
        return switch (operation.kind) {
            .lt => .mi,
            .le => .ls,
            .gt => .gt,
            .ge => .ge,
            .eq, .eq_strict => .eq,
            .neq, .neq_strict => .ne,
            else => error.UnsupportedChunk,
        };
    }

    /// Set the flags for ToBoolean and return the condition for true.
    fn truth(self: *Emitter, id: ValueId) EmitError!aarch64.Condition {
        if (self.repr(id) == .float64) {
            // Zero, negative zero and NaN are all "not greater than zero".
            try self.absoluteFloat(temporary_f, try self.float(id, temporary_f));
            try self.compareZeroFloat(temporary_f);
            return .gt;
        }
        try self.a.compareImmediate32(try self.general(id, temporary_x), 0);
        return .ne;
    }

    fn emitNode(self: *Emitter, id: ValueId) EmitError!void {
        const operation = self.node(id);
        try self.pc_map.mark(self.a.position(), operation.origin);
        switch (operation.kind) {
            .argument => {
                if (self.repr(id) == .float64) {
                    const register = try self.target(id, temporary_f);
                    try self.a.loadFloat64(register, scratch_register, scratchOffset(@intCast(operation.immediate)));
                    try self.store(id, register);
                } else {
                    const register = try self.target(id, temporary_x);
                    try self.a.load64(register, scratch_register, scratchOffset(@intCast(operation.immediate)));
                    try self.store(id, register);
                }
            },
            .binding_base => {
                const register = try self.target(id, temporary_x);
                try self.a.load64(register, scratch_register, scratchOffset(viewDataSlot(@intCast(operation.immediate))));
                try self.store(id, register);
            },
            .constant => {
                if (self.repr(id) == .float64) {
                    const register = try self.target(id, temporary_f);
                    try self.a.movImmediate64(temporary_x, operation.immediate);
                    try self.a.moveFloatFromRegister64(register, temporary_x);
                    try self.store(id, register);
                } else {
                    const register = try self.target(id, temporary_x);
                    try self.a.movImmediate64(register, operation.immediate);
                    try self.store(id, register);
                }
            },
            .convert => if (self.repr(id) == .float64) {
                const register = try self.float(operation.lhs, try self.target(id, temporary_f));
                const into = try self.target(id, temporary_f);
                if (register != into) try self.a.moveFloat64(into, register);
                try self.store(id, into);
            } else if (self.repr(id) == .boxed_primitive) {
                // The operand may share its register with the result.
                try self.boxed(operation.lhs, temporary_x);
                const register = try self.target(id, temporary_x);
                if (register != temporary_x) try self.a.moveRegister64(register, temporary_x);
                try self.store(id, register);
            } else {
                // A Boolean already is 0 or 1.
                if (self.repr(operation.lhs) != .boolean or self.repr(id) != .int32) return error.UnsupportedChunk;
                const from = try self.general(operation.lhs, temporary_x);
                const register = try self.target(id, temporary_x);
                if (register != from) try self.a.moveRegister64(register, from);
                try self.store(id, register);
            },
            .bit_and, .bit_or, .bit_xor, .shl, .shr, .ushr => {
                const lhs = try self.integer(operation.lhs, temporary_x, temporary_f);
                const rhs = try self.integer(operation.rhs, temporary_y, temporary_f);
                const register = try self.target(id, temporary_x);
                switch (operation.kind) {
                    .bit_and => try self.a.andRegister32(register, lhs, rhs),
                    .bit_or => try self.a.orRegister32(register, lhs, rhs),
                    .bit_xor => try self.a.eorRegister32(register, lhs, rhs),
                    // The register forms use the low five bits of the count.
                    .shl => try self.a.lslRegister32(register, lhs, rhs),
                    .shr => try self.a.asrRegister32(register, lhs, rhs),
                    else => try self.a.lsrRegister32(register, lhs, rhs),
                }
                try self.store(id, register);
            },
            .bit_not => {
                const lhs = try self.integer(operation.lhs, temporary_x, temporary_f);
                const register = try self.target(id, temporary_x);
                try self.a.mvnRegister32(register, lhs);
                try self.store(id, register);
            },
            .add, .sub, .mul => if (self.repr(id) == .int32) {
                const lhs = try self.general(operation.lhs, temporary_x);
                const rhs = try self.general(operation.rhs, temporary_y);
                const register = try self.target(id, temporary_x);
                try self.word(switch (operation.kind) {
                    .add => 0x0b00_0000,
                    .sub => 0x4b00_0000,
                    else => 0x1b00_7c00,
                }, register, lhs, rhs);
                try self.store(id, register);
            } else try self.floatBinary(id, operation),
            .div => try self.floatBinary(id, operation),
            .neg => {
                const lhs = try self.float(operation.lhs, temporary_f);
                const register = try self.target(id, temporary_f);
                try self.a.floatNegate64(register, lhs);
                try self.store(id, register);
            },
            .mod => try self.remainder(id, operation),
            .not => {
                const condition = try self.truth(operation.lhs);
                const register = try self.target(id, temporary_x);
                try self.a.conditionalSet32(register, condition.inverted());
                try self.store(id, register);
            },
            .lt, .le, .gt, .ge, .eq, .neq, .eq_strict, .neq_strict => {
                const condition = try self.compare(operation);
                const register = try self.target(id, temporary_x);
                try self.a.conditionalSet32(register, condition);
                try self.store(id, register);
            },
            .load_element, .store_element => try self.element(id, operation),
            else => return error.UnsupportedChunk,
        }
    }

    fn floatBinary(self: *Emitter, id: ValueId, operation: ValueNode) EmitError!void {
        const lhs = try self.float(operation.lhs, temporary_f);
        const rhs = try self.float(operation.rhs, temporary_g);
        const register = try self.target(id, temporary_f);
        try self.a.floatBinary64(switch (operation.kind) {
            .add => .add,
            .sub => .sub,
            .mul => .mul,
            else => .div,
        }, register, lhs, rhs);
        try self.store(id, register);
    }

    /// Two positive integers divide in a few cycles; everything else, where the
    /// sign of zero, infinities and fractions matter, is the runtime's.
    fn remainder(self: *Emitter, id: ValueId, operation: ValueNode) EmitError!void {
        const lhs = try self.float(operation.lhs, temporary_f);
        if (lhs != temporary_f) try self.a.moveFloat64(temporary_f, lhs);
        const rhs = try self.float(operation.rhs, temporary_g);
        if (rhs != temporary_g) try self.a.moveFloat64(temporary_g, rhs);
        var slow: [4]usize = undefined;
        try self.a.convertFloat64ToSigned32(temporary_x, temporary_f);
        try self.a.convertSigned32ToFloat64(temporary_h, temporary_x);
        // Comparing the bits tells negative zero from zero.
        try self.a.moveRegisterFromFloat64(temporary_a, temporary_h);
        try self.a.moveRegisterFromFloat64(temporary_b, temporary_f);
        try self.a.compareRegister64(temporary_a, temporary_b);
        slow[0] = try self.a.branchConditionPlaceholder(.ne);
        try self.a.convertFloat64ToSigned32(temporary_y, temporary_g);
        try self.a.convertSigned32ToFloat64(temporary_h, temporary_y);
        try self.a.compareFloat64(temporary_h, temporary_g);
        slow[1] = try self.a.branchConditionPlaceholder(.ne);
        try self.a.compareImmediate32(temporary_x, 0);
        slow[2] = try self.a.branchConditionPlaceholder(.lt);
        try self.a.compareImmediate32(temporary_y, 0);
        slow[3] = try self.a.branchConditionPlaceholder(.le);
        try self.a.divideUnsigned32(temporary_a, temporary_x, temporary_y);
        try self.a.multiplySubtract32(temporary_x, temporary_a, temporary_y, temporary_x);
        try self.a.convertSigned32ToFloat64(temporary_f, temporary_x);
        const back = self.a.position();
        try self.slow_calls.append(self.arena, .{ .from = slow, .count = 4, .back = back, .result = id });
        const register = try self.target(id, temporary_f);
        if (register != temporary_f) try self.a.moveFloat64(register, temporary_f);
        try self.store(id, register);
    }

    fn element(self: *Emitter, id: ValueId, operation: ValueNode) EmitError!void {
        const view_index: usize = @intCast(operation.immediate);
        const kind = self.region.views[view_index].element;
        const exit = self.region.node_exits.get(id) orelse return error.UnsupportedChunk;
        // Converting the value below may need the other temporaries.
        const index = switch (self.repr(operation.rhs)) {
            .float64 => index: {
                const from = try self.float(operation.rhs, temporary_f);
                try self.a.convertFloat64ToSigned32(temporary_b, from);
                try self.a.convertSigned32ToFloat64(temporary_g, temporary_b);
                try self.a.compareFloat64(temporary_g, from);
                // Also taken by NaN. Negative zero is index zero.
                try self.exit_patches.append(self.arena, .{ .at = try self.a.branchConditionPlaceholder(.ne), .exit = exit });
                break :index temporary_b;
            },
            // As an unsigned number a negative index is past any length.
            .int32, .uint32 => try self.general(operation.rhs, temporary_b),
            // `array[true]` is the property "true".
            else => return error.UnsupportedChunk,
        };
        try self.a.load64(temporary_y, scratch_register, scratchOffset(viewLengthSlot(view_index)));
        try self.compareWord(index, temporary_y);
        try self.exit_patches.append(self.arena, .{ .at = try self.a.branchConditionPlaceholder(.hs), .exit = exit });
        // All of it happens after the last way out.
        if (operation.kind == .load_element) {
            const data = try self.general(operation.lhs, temporary_y);
            if (self.repr(id) == .float64) {
                const register = try self.target(id, temporary_f);
                if (kind == .f32) {
                    try self.word(0xbc60_5800, register, data, index);
                    try self.a.emit32(0x1e22_c000 | (@as(u32, register) << 5) | register);
                } else try self.word(0xfc60_5800, register, data, index);
                try self.store(id, register);
            } else {
                const register = try self.target(id, temporary_x);
                try self.word(switch (kind) {
                    .i8 => 0x38e0_4800,
                    .u8, .u8c => 0x3860_4800,
                    .i16 => 0x78e0_5800,
                    .u16 => 0x7860_5800,
                    else => 0xb860_5800,
                }, register, data, index);
                try self.store(id, register);
            }
            return;
        }
        if (kind == .f32 or kind == .f64) {
            const from = try self.float(operation.third, temporary_f);
            if (from != temporary_f) try self.a.moveFloat64(temporary_f, from);
            // Store the NaN that the other tiers store.
            try self.a.compareFloat64(temporary_f, temporary_f);
            const ordered = try self.a.branchConditionPlaceholder(.vc);
            try self.a.movImmediate64(temporary_a, Value.num(std.math.nan(f64)).rawBits());
            try self.a.moveFloatFromRegister64(temporary_f, temporary_a);
            try self.a.patchConditionBranch(ordered, self.a.position());
            const data = try self.general(operation.lhs, temporary_y);
            if (kind == .f32) {
                try self.a.emit32(0x1e62_4000 | (@as(u32, temporary_f) << 5) | temporary_f);
                try self.word(0xbc20_5800, temporary_f, data, index);
            } else try self.word(0xfc20_5800, temporary_f, data, index);
        } else {
            const from = try self.integer(operation.third, temporary_a, temporary_f);
            const data = try self.general(operation.lhs, temporary_y);
            try self.word(switch (kind) {
                .i8, .u8 => 0x3820_4800,
                .i16, .u16 => 0x7820_5800,
                else => 0xb820_5800,
            }, from, data, index);
        }
    }

    // -- Control flow --

    fn movesOf(self: *const Emitter, edge_index: usize) []const regalloc.MoveOp {
        for (self.allocation.edge_plans) |plan| if (plan.edge_index == edge_index)
            return self.allocation.edge_moves[plan.first_move..][0..plan.move_count];
        return &.{};
    }

    fn jumpTo(self: *Emitter, block: u32, next: ?u32) EmitError!void {
        if (next == block) return;
        try self.patches.append(self.arena, .{ .at = try self.a.branchPlaceholder(), .conditional = false, .block = block });
    }

    fn edgeTo(self: *const Emitter, from: u32, to: u32) EmitError!usize {
        for (self.region.plan.graph.edges, 0..) |edge, index| if (edge.from == from and edge.to == to) return index;
        return error.UnsupportedChunk;
    }

    fn emitBlock(self: *Emitter, block: u32) EmitError!void {
        const graph = &self.region.plan.graph;
        const info = self.region.blocks[block];
        self.positions[block] = self.a.position();
        try self.pc_map.mark(self.a.position(), info.origin);
        if (info.exit) |exit| return self.emitExit(exit);
        if (info.header_steps) |steps| {
            try self.a.compareImmediate64(window_register, @intCast(steps));
            const from = try self.a.branchConditionPlaceholder(.ls);
            try self.services.append(self.arena, .{ .block = block, .from = from, .back = self.a.position(), .steps = steps });
        }

        const branch: ?optimizer.BranchValue = for (graph.branches) |candidate| {
            if (candidate.block == block) break candidate;
        } else null;
        // A comparison that ends the block and decides only its branch needs no
        // Boolean. As the last node its operands are where it finds them.
        var last: ValueId = none;
        for (graph.nodes) |candidate| if (candidate.block == block and candidate.kind != .block_argument) {
            last = candidate.id;
        };
        const fused = if (branch) |b| b.condition == last and self.isComparison(last) and !self.usedElsewhere(last) else false;
        for (graph.nodes) |candidate| {
            if (candidate.block != block or candidate.kind == .block_argument or (fused and candidate.id == last)) continue;
            try self.emitNode(candidate.id);
        }
        if (info.steps != 0) try self.a.subtractImmediate64(window_register, window_register, @intCast(info.steps));

        const decided = branch orelse {
            for (graph.edges, 0..) |edge, index| if (edge.from == block) {
                for (self.movesOf(index)) |operation| try self.move(operation);
                return self.jumpTo(edge.to, block + 1);
            };
            return error.UnsupportedChunk;
        };
        const condition = if (fused) try self.compare(self.node(last)) else try self.truth(decided.condition);
        const true_edge = try self.edgeTo(block, decided.true_block);
        const false_edge = try self.edgeTo(block, decided.false_block);
        const true_moves = self.movesOf(true_edge);
        const false_moves = self.movesOf(false_edge);
        if (false_moves.len == 0) {
            const at = try self.a.branchConditionPlaceholder(condition.inverted());
            try self.patches.append(self.arena, .{ .at = at, .conditional = true, .block = decided.false_block });
            for (true_moves) |operation| try self.move(operation);
            return self.jumpTo(decided.true_block, block + 1);
        }
        if (true_moves.len == 0) {
            const at = try self.a.branchConditionPlaceholder(condition);
            try self.patches.append(self.arena, .{ .at = at, .conditional = true, .block = decided.true_block });
            for (false_moves) |operation| try self.move(operation);
            return self.jumpTo(decided.false_block, block + 1);
        }
        const at = try self.a.branchConditionPlaceholder(condition.inverted());
        for (true_moves) |operation| try self.move(operation);
        try self.jumpTo(decided.true_block, null);
        try self.a.patchConditionBranch(at, self.a.position());
        for (false_moves) |operation| try self.move(operation);
        return self.jumpTo(decided.false_block, block + 1);
    }

    fn isComparison(self: *const Emitter, id: ValueId) bool {
        return switch (self.node(id).kind) {
            .lt, .le, .gt, .ge, .eq, .neq, .eq_strict, .neq_strict => true,
            else => false,
        };
    }

    fn usedElsewhere(self: *const Emitter, id: ValueId) bool {
        const graph = &self.region.plan.graph;
        for (graph.nodes) |user| if (user.lhs == id or user.rhs == id or user.third == id) return true;
        for (graph.edge_arguments) |argument| if (argument == id) return true;
        for (graph.frame_state_values) |held| if (held == id) return true;
        var branches: usize = 0;
        for (graph.branches) |branch| if (branch.condition == id) {
            branches += 1;
        };
        return branches != 1;
    }

    /// Give bytecode its values and steps and leave.
    fn emitExit(self: *Emitter, index: u32) EmitError!void {
        const exit = self.region.exits[index];
        try self.pc_map.mark(self.a.position(), exit.exit_ip);
        const values = self.region.recoveries[exit.first_recovery..][0 .. exit.local_count + exit.stack_count];
        for (values, 0..) |recovery, slot| if (recovery == .node) {
            try self.boxed(recovery.node, temporary_x);
            try self.a.store64(temporary_x, scratch_register, scratchOffset(slot));
        };
        try self.publishSteps(exit.uncounted_steps);
        try self.a.movImmediate64(temporary_x, exit.exit_ip);
        try self.a.store64(temporary_x, frame_register, frameOffset("exit_ip"));
        try self.a.movImmediate64(temporary_x, self.first_deopt + index);
        try self.a.store64(temporary_x, frame_register, frameOffset("deopt_index"));
        try self.a.movImmediate32(0, @backingInt(jit.ExitStatus.side_exit));
        try self.returns.append(self.arena, try self.a.branchPlaceholder());
    }

    fn publishSteps(self: *Emitter, uncounted: u32) EmitError!void {
        try self.a.subtractRegister64(temporary_x, limit_register, window_register);
        if (uncounted != 0) try self.a.addImmediate64(temporary_x, temporary_x, @intCast(uncounted));
        try self.a.load64(temporary_y, frame_register, frameOffset("steps"));
        try self.a.store64(temporary_x, temporary_y, 0);
    }

    fn loadWindow(self: *Emitter) EmitError!void {
        try self.a.load64(window_register, frame_register, frameOffset("steps_until_checkpoint"));
        try self.a.load64(temporary_x, frame_register, frameOffset("steps"));
        try self.a.load64(temporary_x, temporary_x, 0);
        try self.a.addRegister64(limit_register, temporary_x, window_register);
    }

    fn saveRegisters(self: *Emitter) EmitError!void {
        var register: u6 = 0;
        while (register < 32) : (register += 2) {
            const pair = @as(u32, 3) << @as(u5, @intCast(register));
            if (self.used_gpr & pair != 0) try self.a.pushPair(@intCast(register), @intCast(register + 1));
            if (self.used_fpr & pair != 0) try self.a.pushFloatPair64(@intCast(register), @intCast(register + 1));
        }
    }

    fn restoreRegisters(self: *Emitter) EmitError!void {
        var register: u6 = 32;
        while (register > 0) {
            register -= 2;
            const pair = @as(u32, 3) << @as(u5, @intCast(register));
            if (self.used_fpr & pair != 0) try self.a.popFloatPair64(@intCast(register), @intCast(register + 1));
            if (self.used_gpr & pair != 0) try self.a.popPair(@intCast(register), @intCast(register + 1));
        }
    }

    /// The header cannot be passed: let the realm collect, yield and stop, and
    /// go on here, or leave when only bytecode can do what is asked.
    fn emitService(self: *Emitter, service: Service) EmitError!void {
        try self.a.patchConditionBranch(service.from, self.a.position());
        const info = self.region.blocks[service.block];
        try self.pc_map.mark(self.a.position(), info.origin);
        try self.publishSteps(0);
        try self.saveRegisters();
        try self.a.moveRegister64(0, frame_register);
        try self.a.movImmediate32(1, @intCast(service.steps));
        try self.a.load64(temporary_x, frame_register, frameOffset("loop_service"));
        try self.a.branchLinkRegister(temporary_x);
        try self.a.moveRegister64(temporary_x, 0);
        try self.restoreRegisters();
        const leave = try self.a.branchNotZero32Placeholder(temporary_x);
        try self.loadWindow();
        for (self.region.views) |view| {
            const slot = scratchOffset(viewDataSlot(@intCast(self.node(view.data).immediate)));
            const register = try self.target(view.data, temporary_x);
            try self.a.load64(register, scratch_register, slot);
            try self.store(view.data, register);
        }
        const back = try self.a.branchPlaceholder();
        try self.a.patchBranch(back, service.back);
        try self.a.patchCompareBranch(leave, self.a.position());
        try self.emitExit(info.header_exit);
    }

    fn emitSlowCall(self: *Emitter, call: SlowCall) EmitError!void {
        for (call.from[0..call.count]) |at| try self.a.patchConditionBranch(at, self.a.position());
        try self.saveRegisters();
        try self.a.moveFloat64(0, temporary_f);
        try self.a.moveFloat64(1, temporary_g);
        try self.a.load64(temporary_x, frame_register, frameOffset("remainder"));
        try self.a.branchLinkRegister(temporary_x);
        try self.a.moveFloat64(temporary_f, 0);
        try self.restoreRegisters();
        const back = try self.a.branchPlaceholder();
        try self.a.patchBranch(back, call.back);
    }

    fn emit(self: *Emitter) EmitError!void {
        const graph = &self.region.plan.graph;
        for (self.allocation.intervals) |interval| switch (interval.location) {
            .gpr => |register| self.used_gpr |= @as(u32, 1) << @as(u5, @intCast(register)),
            .fpr => |register| self.used_fpr |= @as(u32, 1) << @as(u5, @intCast(register)),
            else => {},
        };
        self.positions = try self.arena.alloc(?usize, self.region.blocks.len);
        @memset(self.positions, null);
        try self.loadWindow();
        for (graph.nodes) |entering| if (entering.block == 0) try self.emitNode(entering.id);
        for (self.movesOf(0)) |operation| try self.move(operation);
        for (1..self.region.blocks.len) |block| try self.emitBlock(@intCast(block));
        for (self.slow_calls.items) |call| try self.emitSlowCall(call);
        for (self.services.items) |service| try self.emitService(service);
        for (self.region.exits, 0..) |_, exit| {
            var target_position: ?usize = null;
            for (self.exit_patches.items) |patch| {
                if (patch.exit != exit) continue;
                if (target_position == null) {
                    target_position = self.a.position();
                    try self.emitExit(@intCast(exit));
                }
                try self.a.patchConditionBranch(patch.at, target_position.?);
            }
        }
        for (self.patches.items) |patch| {
            const position = self.positions[patch.block] orelse return error.UnsupportedChunk;
            if (patch.conditional) try self.a.patchConditionBranch(patch.at, position) else try self.a.patchBranch(patch.at, position);
        }
    }
};

/// Machine code for the number loops of a chunk, or `UnsupportedChunk` when none
/// can be made now. With `wait_for_values`, a chunk whose loops could be compiled
/// with other values in its frame gets an artifact without code, which counts how
/// often it is asked for them.
pub fn compile(
    chunk: *const bc.Chunk,
    observation: Observation,
    native_observability: bool,
    wait_for_values: bool,
    allocator: std.mem.Allocator,
) !jit.CompiledCode {
    if (!jit.optimizer_supported) return error.UnsupportedTarget;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var plan = try optimizer.build(chunk, allocator);
    defer plan.deinit();
    // A captured local can be read by other code whenever this one yields.
    if (plan.graph.canonical_locals) return error.UnsupportedChunk;

    var assembler = try aarch64.Assembler.initDynamic(allocator, 4096);
    defer assembler.deinit();
    var pc_map = jit.NativePcMapBuilder.init(allocator, native_observability);
    defer pc_map.deinit();
    var entries: std.ArrayListUnmanaged(jit.NumberLoopEntry) = .empty;
    var imports: std.ArrayListUnmanaged(jit.NumberLoopImport) = .empty;
    var points: std.ArrayListUnmanaged(jit.DeoptPoint) = .empty;
    var recoveries: std.ArrayListUnmanaged(jit.RecoveryValue) = .empty;
    var handlers: std.ArrayListUnmanaged(jit.RecoveryHandler) = .empty;
    var returns: std.ArrayListUnmanaged(usize) = .empty;

    try pc_map.mark(0, null);
    try assembler.pushPair(29, 30);
    try assembler.establishFramePointer();
    try assembler.pushPair(19, 20);
    try assembler.pushPair(21, 22);
    try assembler.pushPair(23, 24);
    try assembler.moveRegister64(frame_register, 0);
    try assembler.load64(scratch_register, frame_register, frameOffset("scratch"));
    try assembler.load64(temporary_a, frame_register, frameOffset("loop_entry"));

    const loops = try findLoops(&plan, arena);
    // The loop that is running comes first, however many the chunk has.
    for (loops) |*loop| if (plan.blocks[loop.header].start == observation.entry_ip) std.mem.swap(SourceLoop, loop, &loops[0]);
    var compiled: usize = 0;
    for (loops) |loop| {
        if (entries.items.len == max_entries) break;
        if (!acceptsLoop(chunk, &plan, loop)) continue;
        const entry_ip = plan.blocks[loop.header].start;
        if (compiled == max_loops) {
            // Its turn comes when it is the one that is running.
            try entries.append(arena, .{ .entry_ip = entry_ip, .compiled = false });
            continue;
        }
        const region = buildRegion(chunk, &plan, loop, observation, arena) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.UnsupportedChunk => continue,
            error.Unobserved => {
                try entries.append(arena, .{ .entry_ip = entry_ip, .compiled = false });
                continue;
            },
        };
        const allocation = try allocateRegisters(&region, arena) orelse continue;

        const first_import: u32 = @intCast(imports.items.len);
        for (region.imports, 0..) |import, slot| try imports.append(arena, .{
            .slot = import.slot,
            .destination = @intCast(slot),
            .kind = import.kind,
        });
        for (region.views, 0..) |view, index| try imports.append(arena, .{
            .slot = view.slot,
            .destination = viewDataSlot(index),
            .kind = .view,
            .element = @backingInt(view.element),
            .writes = view.writes,
        });
        // Offsets of the entry sequence depend on which row it is.
        try assembler.compareImmediate64(temporary_a, @intCast(entries.items.len));
        const other_row = try assembler.branchConditionPlaceholder(.ne);
        try entries.append(arena, .{
            .entry_ip = entry_ip,
            .first_import = first_import,
            .import_count = @intCast(imports.items.len - first_import),
            .local_count = region.local_count,
            .stack_count = region.stack_count,
            .handler_count = region.handler_count,
        });

        const first_deopt: u32 = @intCast(points.items.len);
        for (region.exits) |exit| {
            try points.append(arena, .{
                .kind = .edge,
                .exit_ip = exit.exit_ip,
                .first_value = @intCast(recoveries.items.len),
                .local_count = exit.local_count,
                .stack_count = exit.stack_count,
                .first_handler = @intCast(handlers.items.len),
                .handler_count = @intCast(exit.handler_count),
                .accumulator = .{ .source = .constant, .bits = Value.undef().rawBits() },
            });
            for (region.recoveries[exit.first_recovery..][0 .. exit.local_count + exit.stack_count], 0..) |recovery, slot|
                try recoveries.append(arena, switch (recovery) {
                    .constant => |bits| .{ .source = .constant, .bits = bits },
                    .frame_slot => |index| .{ .source = .frame_slot, .index = index },
                    .node => .{ .source = .scratch_slot, .index = @intCast(slot) },
                });
            for (plan.graph.handler_states[exit.first_handler..][0..exit.handler_count]) |handler| try handlers.append(arena, .{
                .catch_ip = handler.catch_ip,
                .finally_ip = handler.finally_ip,
                .stack_depth = std.math.cast(u16, handler.stack_depth) orelse return error.UnsupportedChunk,
            });
        }
        var emitter: Emitter = .{
            .arena = arena,
            .a = &assembler,
            .pc_map = &pc_map,
            .region = &region,
            .allocation = &allocation,
            .first_deopt = first_deopt,
            .returns = &returns,
        };
        try emitter.emit();
        try assembler.patchConditionBranch(other_row, assembler.position());
        compiled += 1;
    }
    if (compiled == 0 and !(wait_for_values and entries.items.len != 0)) return error.UnsupportedChunk;

    try pc_map.mark(assembler.position(), null);
    try assembler.movImmediate32(0, @backingInt(jit.ExitStatus.invalidated));
    for (returns.items) |at| try assembler.patchBranch(at, assembler.position());
    try assembler.popPair(23, 24);
    try assembler.popPair(21, 22);
    try assembler.popPair(19, 20);
    const epilogue_offset = assembler.position();
    try assembler.popPair(29, 30);
    try assembler.ret();

    var memory = try jit.CodeMemory.initFromBytes(assembler.bytes());
    errdefer memory.deinit();
    const owner = std.heap.smp_allocator;
    const native_pc_map = try pc_map.finishWithAllocator(owner);
    errdefer if (native_pc_map) |metadata| metadata.destroy();
    const deopt = try jit.DeoptMetadata.create(owner, points.items, recoveries.items, handlers.items);
    errdefer deopt.destroy();
    const number_loops = try jit.NumberLoopMetadata.create(owner, entries.items, imports.items);
    errdefer number_loops.destroy();
    return .{
        .memory = memory,
        .entry = @ptrCast(@alignCast(memory.executableBytes().ptr)),
        .kind = .optimizer,
        .frame_slots = @intCast(chunk.local_count),
        .max_stack_depth = jit.numeric_scratch_capacity,
        .native_pc_map = native_pc_map,
        .deopt = deopt,
        .number_loops = number_loops,
        .entry_enabled = false,
        .manages_steps = true,
        .has_side_exits = true,
        .unwind = .{ .aarch64_frame_pointer = .{
            .epilogue_offset = std.math.cast(u32, epilogue_offset) orelse return error.UnsupportedChunk,
            .saved_gpr_count = 6,
        } },
    };
}

fn buildRegion(
    chunk: *const bc.Chunk,
    plan: *const optimizer.Plan,
    loop: SourceLoop,
    observation: Observation,
    arena: std.mem.Allocator,
) Refusal!Region {
    var builder: Builder = .{
        .arena = arena,
        .chunk = chunk,
        .source = plan,
        .loop = loop,
        .observation = observation,
    };
    return builder.build();
}

/// Null when the loop needs more spill slots than native scratch has.
fn allocateRegisters(region: *const Region, arena: std.mem.Allocator) error{OutOfMemory}!?regalloc.RegAllocPlan {
    const allocation = try regalloc.allocateWithOptions(&region.plan, &region.rep, null, null, .darwin_aarch64, register_options, arena);
    if (allocation.stats.managed_spill_slots != 0 or
        @as(usize, allocation.stats.unboxed_spill_slots) + 2 * region.views.len > spill_slots) return null;
    if (std.debug.runtime_safety) {
        // A wrong register would be a wrong result, silently.
        allocation.verify(&region.plan, &region.rep, arena) catch |err| return refuseAllocation(err);
        regalloc_check.check(&region.plan, &region.rep, &allocation, arena) catch |err| return refuseAllocation(err);
    }
    return allocation;
}

fn refuseAllocation(err: anyerror) error{OutOfMemory}!?regalloc.RegAllocPlan {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    if (builtin.is_test) std.debug.panic("register allocation of a number loop is wrong: {s}", .{@errorName(err)});
    return null;
}
