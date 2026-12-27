//! Architecture-neutral bytecode selection for the baseline native tier.
//!
//! The supported set begins deliberately small. A chunk is accepted only when
//! every instruction has a native implementation; otherwise the VM caches the
//! rejection and interprets it normally.

const std = @import("std");
const builtin = @import("builtin");

const bc = @import("../bytecode.zig");
const jit = @import("../jit.zig");
const aarch64 = @import("aarch64.zig");
const compiler_x86_64 = @import("compiler_x86_64.zig");
const value = @import("../value.zig");

const Chunk = bc.Chunk;
const Value = value.Value;

pub fn compile(chunk: *const Chunk) !jit.CompiledCode {
    return compileWithAllocator(chunk, std.heap.page_allocator);
}

pub fn compileObserved(chunk: *const Chunk) !jit.CompiledCode {
    return compileObservedWithAllocator(chunk, std.heap.page_allocator);
}

pub fn compileWithAllocator(chunk: *const Chunk, scratch_allocator: std.mem.Allocator) !jit.CompiledCode {
    return compileWithObservability(chunk, false, scratch_allocator);
}

pub fn compileObservedWithAllocator(chunk: *const Chunk, scratch_allocator: std.mem.Allocator) !jit.CompiledCode {
    return compileWithObservability(chunk, true, scratch_allocator);
}

fn compileWithObservability(
    chunk: *const Chunk,
    native_observability: bool,
    scratch_allocator: std.mem.Allocator,
) !jit.CompiledCode {
    // VM activation setup initializes this non-parameter slot with a managed
    // exotic object. Native entry analyses currently model only parameter
    // inputs, so reject before constant/numeric selection rather than treating
    // the slot as undefined or an unguarded numeric local.
    if (chunk.arguments_slot != null) return error.UnsupportedChunk;
    if (constantResult(chunk)) |selection| {
        const exit_bytecode_offset: usize = if (chunk.code.items.len == 3 and chunk.code.items[1].op == .set_acc) 2 else 1;
        var compiled = if (native_observability)
            try jit.compileConstantEntryObserved(selection.bits, exit_bytecode_offset)
        else
            try jit.compileConstantEntry(selection.bits);
        errdefer compiled.deinit();
        compiled.bytecode_steps = selection.steps;
        return compiled;
    }
    return compileNumeric(chunk, native_observability, scratch_allocator);
}

/// Allocation-free entry filter for eager tiering. A false result guarantees
/// that numeric analysis would reject on opcode/size grounds; a true result is
/// only a candidate and still receives the full type/range analysis in
/// `compile`. This keeps cold first calls fast without paying compiler setup
/// for object, property, call, or closure-heavy functions.
pub fn isCandidate(chunk: *const Chunk) bool {
    if (chunk.arguments_slot != null) return false;
    if (constantResult(chunk) != null) return true;
    if (chunk.code.items.len == 0 or chunk.code.items.len > max_code_len or
        chunk.local_count > numeric_local_register_capacity or chunk.param_count > chunk.local_count)
        return false;
    for (chunk.code.items) |inst| switch (inst.op) {
        .load_const,
        .load_undefined,
        .load_null,
        .load_true,
        .load_false,
        .pop,
        .load_local,
        .store_local,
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
        .ret,
        .ret_undef,
        => {},
        else => return false,
    };
    return true;
}

const ConstantSelection = struct { bits: u64, steps: u32 };

fn constantResult(chunk: *const Chunk) ?ConstantSelection {
    const code = chunk.code.items;
    if ((code.len == 2 or (code.len == 3 and code[2].op == .ret_undef)) and code[0].op == .load_const and code[1].op == .ret) {
        if (code[0].a >= chunk.consts.items.len) return null;
        const result = chunk.consts.items[code[0].a];
        // Generated code may not embed a movable GC pointer. Primitive words
        // are immutable and self-contained; strings/objects come later through
        // a rooted constant table in NativeFrame.
        if (result.isObject() or result.isString()) return null;
        return .{ .bits = result.rawBits(), .steps = 2 };
    }
    if (code.len == 3 and code[0].op == .load_const and code[1].op == .set_acc and code[2].op == .halt) {
        if (code[0].a >= chunk.consts.items.len) return null;
        const result = chunk.consts.items[code[0].a];
        if (result.isObject() or result.isString()) return null;
        return .{ .bits = result.rawBits(), .steps = 3 };
    }
    return null;
}

const max_slots = 64;
const max_code_len = 4096;
pub const numeric_stack_register_capacity = 8;
pub const numeric_local_register_capacity = 8;
pub const unreachable_offset = std.math.maxInt(usize);

pub const Kind = enum(u8) { unknown, undefined, null, boolean, number };

/// Integer-valued expression provenance. This deliberately does not encode a
/// finite bound: lowering must also obtain a range proof before relying on a
/// fact, because repeated Number arithmetic can overflow to infinity.
pub const IntegerFact = enum(u8) { unknown, signed, nonnegative, positive };

const max_safe_integer: i64 = 9_007_199_254_740_991;

pub const IntegerRange = struct {
    min: i64,
    max: i64,

    pub const unknown: IntegerRange = .{ .min = 1, .max = 0 };

    pub fn isKnown(self: IntegerRange) bool {
        return self.min <= self.max;
    }
};

pub const RangeOperand = struct {
    integer: IntegerFact,
    range: IntegerRange,
    local: ?u8,
};

pub const Condition = struct {
    op: bc.Op,
    lhs: RangeOperand,
    rhs: RangeOperand,
};

pub const StackValue = struct {
    kind: Kind,
    integer: IntegerFact,
    range: IntegerRange,
    local: ?u8 = null,
    condition: ?Condition = null,
};

pub const State = struct {
    locals: [max_slots]Kind = @splat(.undefined),
    local_integers: [max_slots]IntegerFact = @splat(.unknown),
    local_ranges: [max_slots]IntegerRange = @splat(.unknown),
    stack: [jit.numeric_scratch_capacity]Kind = @splat(.undefined),
    stack_integers: [jit.numeric_scratch_capacity]IntegerFact = @splat(.unknown),
    stack_ranges: [jit.numeric_scratch_capacity]IntegerRange = @splat(.unknown),
    stack_locals: [jit.numeric_scratch_capacity]?u8 = @splat(null),
    stack_conditions: [jit.numeric_scratch_capacity]?Condition = @splat(null),
    depth: u8 = 0,

    fn push(self: *State, value_state: StackValue) error{UnsupportedChunk}!void {
        if (self.depth == jit.numeric_scratch_capacity) return error.UnsupportedChunk;
        self.stack[self.depth] = value_state.kind;
        self.stack_integers[self.depth] = value_state.integer;
        self.stack_ranges[self.depth] = value_state.range;
        self.stack_locals[self.depth] = value_state.local;
        self.stack_conditions[self.depth] = value_state.condition;
        self.depth += 1;
    }

    fn pop(self: *State) error{UnsupportedChunk}!StackValue {
        if (self.depth == 0) return error.UnsupportedChunk;
        self.depth -= 1;
        const kind = self.stack[self.depth];
        const integer = self.stack_integers[self.depth];
        const range = self.stack_ranges[self.depth];
        const local = self.stack_locals[self.depth];
        const condition = self.stack_conditions[self.depth];
        self.stack[self.depth] = .undefined;
        self.stack_integers[self.depth] = .unknown;
        self.stack_ranges[self.depth] = .unknown;
        self.stack_locals[self.depth] = null;
        self.stack_conditions[self.depth] = null;
        return .{ .kind = kind, .integer = integer, .range = range, .local = local, .condition = condition };
    }
};

pub const Analysis = struct {
    states: []?State,
    max_stack_depth: u8,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *Analysis) void {
        self.allocator.free(self.states);
        self.* = undefined;
    }
};

const integer_local_register_capacity = 4;

pub const RepresentationState = struct {
    locals: u64 = 0,
    stack: u128 = 0,
    depth: u8 = 0,

    fn push(self: *RepresentationState, integer: bool) error{UnsupportedChunk}!void {
        if (self.depth == jit.numeric_scratch_capacity) return error.UnsupportedChunk;
        const bit = @as(u128, 1) << @intCast(self.depth);
        if (integer) self.stack |= bit else self.stack &= ~bit;
        self.depth += 1;
    }

    fn pop(self: *RepresentationState) error{UnsupportedChunk}!bool {
        if (self.depth == 0) return error.UnsupportedChunk;
        self.depth -= 1;
        const bit = @as(u128, 1) << @intCast(self.depth);
        const integer = self.stack & bit != 0;
        self.stack &= ~bit;
        return integer;
    }
};

pub const IntegerSelection = struct {
    locals: u64,
    states: []?RepresentationState,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *IntegerSelection) void {
        self.allocator.free(self.states);
        self.* = undefined;
    }
};

pub const Block = struct {
    start: u32,
    end: u32,

    pub fn instructionCount(self: Block) u12 {
        return @intCast(self.end - self.start);
    }
};

pub fn isBlockTerminator(op: bc.Op) bool {
    return switch (op) {
        .jump, .jump_if_false, .ret, .ret_undef => true,
        else => false,
    };
}

pub fn buildBlocks(chunk: *const Chunk, analysis: *const Analysis, allocator: std.mem.Allocator) ![]Block {
    const code = chunk.code.items;
    const starts = try allocator.alloc(bool, code.len);
    defer allocator.free(starts);
    @memset(starts, false);
    starts[0] = true;

    for (code, 0..) |inst, ip| {
        if (analysis.states[ip] == null) continue;
        switch (inst.op) {
            .jump => {
                if (inst.a >= code.len) return error.UnsupportedChunk;
                starts[inst.a] = true;
            },
            .jump_if_false => {
                if (inst.a >= code.len) return error.UnsupportedChunk;
                starts[inst.a] = true;
                if (ip + 1 < code.len) starts[ip + 1] = true;
            },
            else => {},
        }
    }

    var blocks: std.ArrayListUnmanaged(Block) = .empty;
    errdefer blocks.deinit(allocator);
    var ip: usize = 0;
    while (ip < code.len) {
        if (analysis.states[ip] == null) {
            ip += 1;
            continue;
        }
        if (!starts[ip]) return error.UnsupportedChunk;
        const start = ip;
        while (true) {
            const terminates = isBlockTerminator(code[ip].op);
            ip += 1;
            const reached_encoding_limit = ip - start == std.math.maxInt(u12);
            if (reached_encoding_limit and ip < code.len and analysis.states[ip] != null) starts[ip] = true;
            if (terminates or ip == code.len or analysis.states[ip] == null or starts[ip] or reached_encoding_limit) break;
        }
        try blocks.append(allocator, .{ .start = @intCast(start), .end = @intCast(ip) });
    }
    return blocks.toOwnedSlice(allocator);
}

pub fn buildCoveredSuccessors(
    chunk: *const Chunk,
    analysis: *const Analysis,
    blocks: []const Block,
    allocator: std.mem.Allocator,
) ![]bool {
    const block_at = try allocator.alloc(usize, chunk.code.items.len);
    defer allocator.free(block_at);
    @memset(block_at, unreachable_offset);
    for (blocks, 0..) |block, index| block_at[block.start] = index;

    const predecessors = try allocator.alloc(u32, blocks.len);
    defer allocator.free(predecessors);
    @memset(predecessors, 0);
    for (blocks) |block| {
        const last = chunk.code.items[block.end - 1];
        switch (last.op) {
            .jump => {
                if (last.a >= block_at.len or block_at[last.a] == unreachable_offset) return error.UnsupportedChunk;
                predecessors[block_at[last.a]] += 1;
            },
            .jump_if_false => {
                if (last.a >= block_at.len or block_at[last.a] == unreachable_offset) return error.UnsupportedChunk;
                predecessors[block_at[last.a]] += 1;
                if (block.end < block_at.len and analysis.states[block.end] != null) {
                    if (block_at[block.end] == unreachable_offset) return error.UnsupportedChunk;
                    predecessors[block_at[block.end]] += 1;
                }
            },
            .ret, .ret_undef => {},
            else => if (block.end < block_at.len and analysis.states[block.end] != null) {
                if (block_at[block.end] == unreachable_offset) return error.UnsupportedChunk;
                predecessors[block_at[block.end]] += 1;
            },
        }
    }

    const covered = try allocator.alloc(bool, blocks.len);
    @memset(covered, false);
    for (blocks[0 .. blocks.len - 1], 0..) |block, index| {
        if (covered[index] or chunk.code.items[block.end - 1].op != .jump_if_false) continue;
        const successor = blocks[index + 1];
        const combined = @as(u32, block.instructionCount()) + successor.instructionCount();
        if (block.end == successor.start and predecessors[index + 1] == 1 and combined <= std.math.maxInt(u12))
            covered[index + 1] = true;
    }
    return covered;
}

pub fn classify(v: Value) ?Kind {
    return switch (v.kind()) {
        .undefined => .undefined,
        .null => .null,
        .boolean => .boolean,
        .number => .number,
        .string, .object => null,
    };
}

fn classifyInteger(v: Value) IntegerFact {
    if (!v.isNumber()) return .unknown;
    const number = v.asNum();
    if (!std.math.isFinite(number) or @trunc(number) != number or (number == 0 and std.math.signbit(number))) return .unknown;
    if (number > 0) return .positive;
    if (number == 0) return .nonnegative;
    return .signed;
}

pub fn classifyIntegerRange(v: Value) IntegerRange {
    if (classifyInteger(v) == .unknown) return .unknown;
    const number = v.asNum();
    if (number < -@as(f64, @floatFromInt(max_safe_integer)) or number > @as(f64, @floatFromInt(max_safe_integer)))
        return .unknown;
    const integer: i64 = @intFromFloat(number);
    return .{ .min = integer, .max = integer };
}

fn joinIntegerFact(left: IntegerFact, right: IntegerFact) IntegerFact {
    if (left == right) return left;
    if (left == .unknown or right == .unknown) return .unknown;
    if (left == .signed or right == .signed) return .signed;
    return .nonnegative;
}

fn joinIntegerRange(left: IntegerRange, right: IntegerRange, widen: bool, thresholds: []const i64) IntegerRange {
    if (!left.isKnown() or !right.isKnown()) return .unknown;
    var joined: IntegerRange = .{ .min = @min(left.min, right.min), .max = @max(left.max, right.max) };
    if (widen and joined.min < left.min) {
        var widened: ?i64 = null;
        for (thresholds) |threshold| {
            if (threshold > joined.min) break;
            widened = threshold;
        }
        joined.min = widened orelse return .unknown;
    }
    if (widen and joined.max > left.max) {
        var widened: ?i64 = null;
        for (thresholds) |threshold| {
            if (threshold < joined.max) continue;
            widened = threshold;
            break;
        }
        joined.max = widened orelse return .unknown;
    }
    return joined;
}

fn joinKind(left: Kind, right: Kind) Kind {
    if (left == right) return left;
    return .unknown;
}

fn joinCondition(left: ?Condition, right: ?Condition, widen_ranges: bool, thresholds: []const i64) ?Condition {
    const lhs = left orelse return null;
    const rhs = right orelse return null;
    if (lhs.op != rhs.op or
        !std.meta.eql(lhs.lhs.local, rhs.lhs.local) or
        !std.meta.eql(lhs.rhs.local, rhs.rhs.local))
        return null;
    return .{
        .op = lhs.op,
        .lhs = .{
            .integer = joinIntegerFact(lhs.lhs.integer, rhs.lhs.integer),
            .range = joinIntegerRange(lhs.lhs.range, rhs.lhs.range, widen_ranges, thresholds),
            .local = lhs.lhs.local,
        },
        .rhs = .{
            .integer = joinIntegerFact(lhs.rhs.integer, rhs.rhs.integer),
            .range = joinIntegerRange(lhs.rhs.range, rhs.rhs.range, widen_ranges, thresholds),
            .local = lhs.rhs.local,
        },
    };
}

fn mergeState(existing: *State, incoming: State, widen_ranges: bool, thresholds: []const i64) error{UnsupportedChunk}!bool {
    if (existing.depth != incoming.depth) return error.UnsupportedChunk;
    for (existing.stack[0..existing.depth], incoming.stack[0..incoming.depth]) |current, next|
        if (current != next) return error.UnsupportedChunk;

    var changed = false;
    for (&existing.locals, incoming.locals) |*current, next| {
        const merged = joinKind(current.*, next);
        if (merged != current.*) {
            current.* = merged;
            changed = true;
        }
    }
    for (&existing.local_integers, incoming.local_integers) |*current, next| {
        const merged = joinIntegerFact(current.*, next);
        if (merged != current.*) {
            current.* = merged;
            changed = true;
        }
    }
    for (&existing.local_ranges, incoming.local_ranges) |*current, next| {
        const merged = joinIntegerRange(current.*, next, widen_ranges, thresholds);
        if (!std.meta.eql(merged, current.*)) {
            current.* = merged;
            changed = true;
        }
    }
    for (existing.stack_integers[0..existing.depth], incoming.stack_integers[0..incoming.depth]) |*current, next| {
        const merged = joinIntegerFact(current.*, next);
        if (merged != current.*) {
            current.* = merged;
            changed = true;
        }
    }
    for (existing.stack_ranges[0..existing.depth], incoming.stack_ranges[0..incoming.depth]) |*current, next| {
        const merged = joinIntegerRange(current.*, next, widen_ranges, thresholds);
        if (!std.meta.eql(merged, current.*)) {
            current.* = merged;
            changed = true;
        }
    }
    for (existing.stack_locals[0..existing.depth], incoming.stack_locals[0..incoming.depth]) |*current, next| {
        if (!std.meta.eql(current.*, next) and current.* != null) {
            current.* = null;
            changed = true;
        }
    }
    for (existing.stack_conditions[0..existing.depth], incoming.stack_conditions[0..incoming.depth]) |*current, next| {
        const merged = joinCondition(current.*, next, widen_ranges, thresholds);
        if (!std.meta.eql(current.*, merged)) {
            current.* = merged;
            changed = true;
        }
    }
    return changed;
}

fn arithmeticIntegerFact(op: bc.Op, lhs: StackValue, rhs: StackValue, range: IntegerRange) IntegerFact {
    if (lhs.integer == .unknown or rhs.integer == .unknown) return .unknown;
    if (range.isKnown()) {
        return switch (op) {
            .add, .sub, .mul => if (range.min > 0) .positive else if (range.min >= 0) .nonnegative else .signed,
            .mod => if (!rhs.range.isKnown() or rhs.range.min <= 0) .unknown else if (range.min >= 0) .nonnegative else .signed,
            .div => .unknown,
            else => unreachable,
        };
    }
    // Without a finite safe-integer range, only preserve sign provenance when
    // IEEE-754 overflow cannot yield NaN (e.g. nonnegative + nonnegative can
    // overflow to +Infinity but never Infinity - Infinity or 0 * Infinity).
    // Note: lowering and comparison refinement independently require `range.isKnown()`.
    return switch (op) {
        .add => if (lhs.integer == .signed or rhs.integer == .signed)
            .unknown
        else if (lhs.integer == .positive or rhs.integer == .positive)
            .positive
        else
            .nonnegative,
        .mul => if (lhs.integer == .positive and rhs.integer == .positive) .positive else .unknown,
        .sub, .mod, .div => .unknown,
        else => unreachable,
    };
}

fn boundedIntegerRange(min: i128, max: i128) IntegerRange {
    if (min < -@as(i128, max_safe_integer) or max > max_safe_integer) return .unknown;
    return .{ .min = @intCast(min), .max = @intCast(max) };
}

fn arithmeticIntegerRange(op: bc.Op, lhs: StackValue, rhs: StackValue) IntegerRange {
    if (!lhs.range.isKnown() or !rhs.range.isKnown()) return .unknown;
    if (op == .mod) {
        if (rhs.range.min <= 0) return .unknown;
        // Negative dividend can yield `-0.0` (e.g. `(-4) % 2 === -0.0`) or
        // inverted bounds if `lhs.range.max < -remainder_bound`; fail closed.
        if (lhs.range.min < 0) return .unknown;
        const remainder_bound = rhs.range.max - 1;
        return .{ .min = 0, .max = @min(lhs.range.max, remainder_bound) };
    }
    const lhs_min: i128 = lhs.range.min;
    const lhs_max: i128 = lhs.range.max;
    const rhs_min: i128 = rhs.range.min;
    const rhs_max: i128 = rhs.range.max;
    return switch (op) {
        .add => boundedIntegerRange(lhs_min + rhs_min, lhs_max + rhs_max),
        .sub => boundedIntegerRange(lhs_min - rhs_max, lhs_max - rhs_min),
        .mul => blk: {
            // Multiplying a negative value by zero produces IEEE-754 `-0.0`,
            // which cannot be represented as an integer range without `-0.0` tracking.
            if ((lhs_min < 0 and rhs_min <= 0 and rhs_max >= 0) or
                (rhs_min < 0 and lhs_min <= 0 and lhs_max >= 0))
            {
                break :blk .unknown;
            }
            const products = [4]i128{
                lhs_min * rhs_min,
                lhs_min * rhs_max,
                lhs_max * rhs_min,
                lhs_max * rhs_max,
            };
            break :blk boundedIntegerRange(std.mem.min(i128, &products), std.mem.max(i128, &products));
        },
        .div, .mod => .unknown,
        else => unreachable,
    };
}

fn operandLowerBound(operand: RangeOperand) ?i64 {
    if (operand.range.isKnown()) return operand.range.min;
    return switch (operand.integer) {
        .positive => 1,
        .nonnegative => 0,
        .signed, .unknown => null,
    };
}

fn operandUpperBound(operand: RangeOperand) ?i64 {
    return if (operand.range.isKnown()) operand.range.max else null;
}

fn refineOperand(state: *State, operand: RangeOperand, minimum: ?i64, maximum: ?i64) void {
    const slot = operand.local orelse return;
    if (state.locals[slot] != .number) return;
    var lower = operandLowerBound(operand);
    var upper = operandUpperBound(operand);
    if (state.local_ranges[slot].isKnown()) {
        lower = if (lower) |current| @max(current, state.local_ranges[slot].min) else state.local_ranges[slot].min;
        upper = if (upper) |current| @min(current, state.local_ranges[slot].max) else state.local_ranges[slot].max;
    }
    if (minimum) |bound| lower = if (lower) |current| @max(current, bound) else bound;
    if (maximum) |bound| upper = if (upper) |current| @min(current, bound) else bound;
    if (lower == null or upper == null or lower.? > upper.?) return;
    state.local_ranges[slot] = .{ .min = lower.?, .max = upper.? };
}

fn refineOrdered(state: *State, lhs: RangeOperand, rhs: RangeOperand, inclusive: bool) void {
    const delta: i64 = if (inclusive) 0 else 1;
    const lhs_max = if (operandUpperBound(rhs)) |bound| bound - delta else null;
    const rhs_min = if (operandLowerBound(lhs)) |bound| bound + delta else null;
    refineOperand(state, lhs, null, lhs_max);
    refineOperand(state, rhs, rhs_min, null);
}

fn refineEqual(state: *State, lhs: RangeOperand, rhs: RangeOperand) void {
    const minimum = if (operandLowerBound(lhs)) |lhs_min|
        if (operandLowerBound(rhs)) |rhs_min| @max(lhs_min, rhs_min) else lhs_min
    else
        operandLowerBound(rhs);
    const maximum = if (operandUpperBound(lhs)) |lhs_max|
        if (operandUpperBound(rhs)) |rhs_max| @min(lhs_max, rhs_max) else lhs_max
    else
        operandUpperBound(rhs);
    refineOperand(state, lhs, minimum, maximum);
    refineOperand(state, rhs, minimum, maximum);
}

fn refineComparison(state: *State, condition: Condition, truth: bool) void {
    // Both operands must have proven finite integer ranges; an unbounded operand
    // may be NaN, where `!(n < NaN)` does NOT imply `n >= rhs`.
    if (condition.lhs.integer == .unknown or condition.rhs.integer == .unknown) return;
    if (!condition.lhs.range.isKnown() or !condition.rhs.range.isKnown()) return;
    switch (condition.op) {
        .lt => if (truth) refineOrdered(state, condition.lhs, condition.rhs, false) else refineOrdered(state, condition.rhs, condition.lhs, true),
        .le => if (truth) refineOrdered(state, condition.lhs, condition.rhs, true) else refineOrdered(state, condition.rhs, condition.lhs, false),
        .gt => if (truth) refineOrdered(state, condition.rhs, condition.lhs, false) else refineOrdered(state, condition.lhs, condition.rhs, true),
        .ge => if (truth) refineOrdered(state, condition.rhs, condition.lhs, true) else refineOrdered(state, condition.lhs, condition.rhs, false),
        .eq, .eq_strict => if (truth) refineEqual(state, condition.lhs, condition.rhs),
        .neq, .neq_strict => if (!truth) refineEqual(state, condition.lhs, condition.rhs),
        else => unreachable,
    }
}

fn collectRangeThresholds(chunk: *const Chunk, allocator: std.mem.Allocator) ![]i64 {
    var thresholds: std.ArrayListUnmanaged(i64) = .empty;
    errdefer thresholds.deinit(allocator);
    try thresholds.append(allocator, 0);
    try thresholds.append(allocator, std.math.maxInt(u32));
    for (chunk.consts.items) |constant| {
        const range = classifyIntegerRange(constant);
        if (range.isKnown()) try thresholds.append(allocator, range.min);
    }
    std.mem.sort(i64, thresholds.items, {}, std.sort.asc(i64));
    var unique: usize = 0;
    for (thresholds.items) |threshold| {
        if (unique != 0 and thresholds.items[unique - 1] == threshold) continue;
        thresholds.items[unique] = threshold;
        unique += 1;
    }
    thresholds.items.len = unique;
    return thresholds.toOwnedSlice(allocator);
}

fn enqueueState(
    states: []?State,
    worklist: *std.ArrayListUnmanaged(u32),
    allocator: std.mem.Allocator,
    target: u32,
    state: State,
    widen_ranges: bool,
    thresholds: []const i64,
) !void {
    if (target >= states.len) return error.UnsupportedChunk;
    if (states[target]) |existing_state| {
        var existing = existing_state;
        if (try mergeState(&existing, state, widen_ranges, thresholds)) {
            states[target] = existing;
            try worklist.append(allocator, target);
        }
        return;
    }
    states[target] = state;
    try worklist.append(allocator, target);
}

pub fn analyzeNumeric(chunk: *const Chunk, integer_parameters: bool, allocator: std.mem.Allocator) !Analysis {
    if (chunk.code.items.len == 0 or chunk.code.items.len > max_code_len) return error.UnsupportedChunk;
    if (chunk.local_count > max_slots or chunk.param_count > chunk.local_count) return error.UnsupportedChunk;

    const thresholds = try collectRangeThresholds(chunk, allocator);
    defer allocator.free(thresholds);
    const states = try allocator.alloc(?State, chunk.code.items.len);
    errdefer allocator.free(states);
    @memset(states, null);

    var initial = State{};
    for (0..chunk.param_count) |slot| {
        initial.locals[slot] = .number;
        if (integer_parameters) {
            initial.local_integers[slot] = .nonnegative;
            initial.local_ranges[slot] = .{ .min = 0, .max = std.math.maxInt(u32) };
        }
    }
    states[0] = initial;

    var worklist: std.ArrayListUnmanaged(u32) = .empty;
    defer worklist.deinit(allocator);
    try worklist.append(allocator, 0);
    var max_stack_depth: u8 = 0;
    var saw_return = false;

    while (worklist.pop()) |ip_u32| {
        const ip: usize = ip_u32;
        const inst = chunk.code.items[ip];
        var state = states[ip].?;
        var fallthrough = true;

        switch (inst.op) {
            .load_const => {
                if (inst.a >= chunk.consts.items.len) return error.UnsupportedChunk;
                const constant = chunk.consts.items[inst.a];
                try state.push(.{
                    .kind = classify(constant) orelse return error.UnsupportedChunk,
                    .integer = classifyInteger(constant),
                    .range = classifyIntegerRange(constant),
                });
            },
            .load_undefined => try state.push(.{ .kind = .undefined, .integer = .unknown, .range = .unknown }),
            .load_null => try state.push(.{ .kind = .null, .integer = .unknown, .range = .unknown }),
            .load_true, .load_false => try state.push(.{ .kind = .boolean, .integer = .unknown, .range = .unknown }),
            .pop => _ = try state.pop(),
            .load_local => {
                if (inst.a >= chunk.local_count) return error.UnsupportedChunk;
                // A local whose representation differs across predecessors is
                // safe only after an unconditional overwrite. Reconciliation
                // at a live mixed-kind merge is outside this numeric tier.
                if (state.locals[inst.a] == .unknown) return error.UnsupportedChunk;
                try state.push(.{
                    .kind = state.locals[inst.a],
                    .integer = state.local_integers[inst.a],
                    .range = state.local_ranges[inst.a],
                    .local = @intCast(inst.a),
                });
            },
            .store_local => {
                if (inst.a >= chunk.local_count or state.depth == 0) return error.UnsupportedChunk;
                state.locals[inst.a] = state.stack[state.depth - 1];
                state.local_integers[inst.a] = state.stack_integers[state.depth - 1];
                state.local_ranges[inst.a] = state.stack_ranges[state.depth - 1];
                // Invalidate any pre-assignment local aliases or comparison
                // conditions still on the operand stack referencing `inst.a`.
                const written_slot: u8 = @intCast(inst.a);
                for (0..state.depth) |s| {
                    if (state.stack_locals[s] == written_slot) state.stack_locals[s] = null;
                    if (state.stack_conditions[s]) |cond| {
                        if (cond.lhs.local == written_slot or cond.rhs.local == written_slot)
                            state.stack_conditions[s] = null;
                    }
                }
            },
            .add, .sub, .mul, .div, .mod => {
                const rhs = try state.pop();
                const lhs = try state.pop();
                if (rhs.kind != .number or lhs.kind != .number) return error.UnsupportedChunk;
                const range = arithmeticIntegerRange(inst.op, lhs, rhs);
                try state.push(.{
                    .kind = .number,
                    .integer = arithmeticIntegerFact(inst.op, lhs, rhs, range),
                    .range = range,
                });
            },
            .lt, .le, .gt, .ge, .eq, .neq, .eq_strict, .neq_strict => {
                const rhs = try state.pop();
                const lhs = try state.pop();
                if (rhs.kind != .number or lhs.kind != .number) return error.UnsupportedChunk;
                try state.push(.{
                    .kind = .boolean,
                    .integer = .unknown,
                    .range = .unknown,
                    .condition = .{
                        .op = inst.op,
                        .lhs = .{ .integer = lhs.integer, .range = lhs.range, .local = lhs.local },
                        .rhs = .{ .integer = rhs.integer, .range = rhs.range, .local = rhs.local },
                    },
                });
            },
            .jump => {
                try enqueueState(states, &worklist, allocator, inst.a, state, inst.a <= ip, thresholds);
                fallthrough = false;
            },
            .jump_if_false => {
                const condition_value = try state.pop();
                if (condition_value.kind != .boolean) return error.UnsupportedChunk;
                var false_state = state;
                if (condition_value.condition) |condition| {
                    refineComparison(&false_state, condition, false);
                    refineComparison(&state, condition, true);
                }
                try enqueueState(states, &worklist, allocator, inst.a, false_state, inst.a <= ip, thresholds);
            },
            .ret => {
                _ = try state.pop();
                if (state.depth != 0) return error.UnsupportedChunk;
                saw_return = true;
                fallthrough = false;
            },
            .ret_undef => {
                if (state.depth != 0) return error.UnsupportedChunk;
                saw_return = true;
                fallthrough = false;
            },
            else => return error.UnsupportedChunk,
        }

        max_stack_depth = @max(max_stack_depth, state.depth);
        if (fallthrough) {
            const next = std.math.cast(u32, ip + 1) orelse return error.UnsupportedChunk;
            try enqueueState(states, &worklist, allocator, next, state, false, thresholds);
        }
    }

    if (!saw_return) return error.UnsupportedChunk;
    return .{ .states = states, .max_stack_depth = max_stack_depth, .allocator = allocator };
}

pub fn lowBits(count: u32) u64 {
    if (count == 64) return std.math.maxInt(u64);
    if (count == 0) return 0;
    return (@as(u64, 1) << @intCast(count)) - 1;
}

pub fn isUnsignedSafeRange(range: IntegerRange) bool {
    return range.isKnown() and range.min >= 0 and range.max <= max_safe_integer;
}

fn candidateIntegerLocals(chunk: *const Chunk, analysis: *const Analysis) u64 {
    var candidates = lowBits(chunk.local_count);
    var uses: [max_slots]u32 = @splat(0);
    for (chunk.code.items, 0..) |inst, ip| {
        const state = analysis.states[ip] orelse continue;
        switch (inst.op) {
            .load_local => {
                const bit = @as(u64, 1) << @intCast(inst.a);
                uses[inst.a] += 1;
                if (state.locals[inst.a] != .number or !isUnsignedSafeRange(state.local_ranges[inst.a])) candidates &= ~bit;
            },
            .store_local => {
                const bit = @as(u64, 1) << @intCast(inst.a);
                if (state.depth == 0 or
                    state.stack[state.depth - 1] != .number or
                    !isUnsignedSafeRange(state.stack_ranges[state.depth - 1]))
                    candidates &= ~bit;
            },
            else => {},
        }
    }

    var selected: u64 = 0;
    while (@popCount(selected) < integer_local_register_capacity) {
        var best_slot: ?u6 = null;
        var best_uses: u32 = 0;
        for (0..chunk.local_count) |slot| {
            const bit = @as(u64, 1) << @intCast(slot);
            if (candidates & bit == 0 or selected & bit != 0 or uses[slot] <= best_uses) continue;
            best_slot = @intCast(slot);
            best_uses = uses[slot];
        }
        const slot = best_slot orelse break;
        selected |= @as(u64, 1) << slot;
    }
    return selected;
}

fn enqueueRepresentation(
    states: []?RepresentationState,
    worklist: *std.ArrayListUnmanaged(u32),
    allocator: std.mem.Allocator,
    target: u32,
    incoming: RepresentationState,
) !void {
    if (target >= states.len) return error.UnsupportedChunk;
    if (states[target]) |existing_state| {
        if (existing_state.depth != incoming.depth or existing_state.stack != incoming.stack) return error.UnsupportedChunk;
        var existing = existing_state;
        const merged_locals = existing.locals & incoming.locals;
        if (merged_locals != existing.locals) {
            existing.locals = merged_locals;
            states[target] = existing;
            try worklist.append(allocator, target);
        }
        return;
    }
    states[target] = incoming;
    try worklist.append(allocator, target);
}

pub fn analyzeRepresentations(
    chunk: *const Chunk,
    analysis: *const Analysis,
    selected_locals: u64,
    allocator: std.mem.Allocator,
) ![]?RepresentationState {
    const states = try allocator.alloc(?RepresentationState, chunk.code.items.len);
    errdefer allocator.free(states);
    @memset(states, null);
    states[0] = .{ .locals = selected_locals & lowBits(chunk.param_count) };

    var worklist: std.ArrayListUnmanaged(u32) = .empty;
    defer worklist.deinit(allocator);
    try worklist.append(allocator, 0);
    while (worklist.pop()) |ip_u32| {
        const ip: usize = ip_u32;
        const inst = chunk.code.items[ip];
        const numeric_state = analysis.states[ip].?;
        var state = states[ip].?;
        var fallthrough = true;
        switch (inst.op) {
            .load_const => try state.push(isUnsignedSafeRange(classifyIntegerRange(chunk.consts.items[inst.a]))),
            .load_undefined, .load_null, .load_true, .load_false => try state.push(false),
            .pop => _ = try state.pop(),
            .load_local => {
                const bit = @as(u64, 1) << @intCast(inst.a);
                try state.push(selected_locals & bit != 0 and state.locals & bit != 0);
            },
            .store_local => {
                if (state.depth == 0) return error.UnsupportedChunk;
                const bit = @as(u64, 1) << @intCast(inst.a);
                if (selected_locals & bit != 0) {
                    const stack_bit = @as(u128, 1) << @intCast(state.depth - 1);
                    if (state.stack & stack_bit != 0) state.locals |= bit else state.locals &= ~bit;
                }
            },
            .add, .sub, .mul, .div, .mod => {
                const rhs_integer = try state.pop();
                const lhs_integer = try state.pop();
                const rhs_slot = numeric_state.depth - 1;
                const lhs_slot = rhs_slot - 1;
                const lhs: StackValue = .{
                    .kind = numeric_state.stack[lhs_slot],
                    .integer = numeric_state.stack_integers[lhs_slot],
                    .range = numeric_state.stack_ranges[lhs_slot],
                };
                const rhs: StackValue = .{
                    .kind = numeric_state.stack[rhs_slot],
                    .integer = numeric_state.stack_integers[rhs_slot],
                    .range = numeric_state.stack_ranges[rhs_slot],
                };
                const supported = inst.op != .div and (inst.op != .mod or (rhs.range.isKnown() and rhs.range.min > 0));
                try state.push(lhs_integer and rhs_integer and supported and isUnsignedSafeRange(arithmeticIntegerRange(inst.op, lhs, rhs)));
            },
            .lt, .le, .gt, .ge, .eq, .neq, .eq_strict, .neq_strict => {
                _ = try state.pop();
                _ = try state.pop();
                try state.push(false);
            },
            .jump => {
                try enqueueRepresentation(states, &worklist, allocator, inst.a, state);
                fallthrough = false;
            },
            .jump_if_false => {
                _ = try state.pop();
                try enqueueRepresentation(states, &worklist, allocator, inst.a, state);
            },
            .ret => {
                _ = try state.pop();
                fallthrough = false;
            },
            .ret_undef => fallthrough = false,
            else => return error.UnsupportedChunk,
        }
        if (fallthrough) {
            const next = std.math.cast(u32, ip + 1) orelse return error.UnsupportedChunk;
            try enqueueRepresentation(states, &worklist, allocator, next, state);
        }
    }
    return states;
}

pub fn selectIntegerLocals(
    chunk: *const Chunk,
    analysis: *const Analysis,
    allocator: std.mem.Allocator,
) !IntegerSelection {
    var selected = candidateIntegerLocals(chunk, analysis);
    while (true) {
        const states = try analyzeRepresentations(chunk, analysis, selected, allocator);
        var valid = selected;
        for (chunk.code.items, 0..) |inst, ip| {
            const representation = states[ip] orelse continue;
            const numeric = analysis.states[ip].?;
            var required = selected;
            while (required != 0) {
                const slot: u6 = @intCast(@ctz(required));
                const bit = @as(u64, 1) << slot;
                if (numeric.locals[slot] == .number and representation.locals & bit == 0) valid &= ~bit;
                required &= required - 1;
            }
            if (inst.op == .load_local) {
                const bit = @as(u64, 1) << @intCast(inst.a);
                if (selected & bit != 0 and representation.locals & bit == 0) valid &= ~bit;
            }
        }
        if (valid == selected) return .{ .locals = selected, .states = states, .allocator = allocator };
        allocator.free(states);
        selected = valid;
    }
}

const ControlFixup = union(enum) {
    branch: struct { at: usize, target: u32 },
    condition: struct { at: usize, target: u32 },
    test_zero: struct { at: usize, target: u32 },
};

fn slotOffset(index: usize) error{UnsupportedChunk}!u15 {
    return std.math.cast(u15, index * @sizeOf(u64)) orelse error.UnsupportedChunk;
}

fn frameOffset(comptime field: []const u8) u15 {
    return @intCast(@offsetOf(jit.NativeFrame, field));
}

fn numericRegister(stack_slot: usize) error{UnsupportedChunk}!u5 {
    if (stack_slot >= numeric_stack_register_capacity) return error.UnsupportedChunk;
    return @intCast(16 + stack_slot);
}

fn numericLocalRegister(local_slot: usize) error{UnsupportedChunk}!u5 {
    if (local_slot >= numeric_local_register_capacity) return error.UnsupportedChunk;
    return @intCast(8 + local_slot);
}

fn integerStackRegister(stack_slot: usize) error{UnsupportedChunk}!u5 {
    if (stack_slot >= numeric_stack_register_capacity) return error.UnsupportedChunk;
    return @intCast(stack_slot);
}

fn integerLocalRegister(selected: u64, local_slot: usize) error{UnsupportedChunk}!u5 {
    const bit = @as(u64, 1) << @intCast(local_slot);
    if (selected & bit == 0) return error.UnsupportedChunk;
    const lower = selected & (bit - 1);
    const index = @popCount(lower);
    return switch (index) {
        0 => 23,
        1 => 26,
        2 => 27,
        3 => 28,
        else => error.UnsupportedChunk,
    };
}

pub fn stackIsInteger(representation: RepresentationState, stack_slot: usize) bool {
    if (stack_slot >= jit.numeric_scratch_capacity) return false;
    return representation.stack & (@as(u128, 1) << @intCast(stack_slot)) != 0;
}

fn emitIntegerAsNumber(assembler: *aarch64.Assembler, raw_register: u5, integer_register: u5) !void {
    try assembler.convertUnsigned64ToFloat64(0, integer_register);
    try assembler.moveRegisterFromFloat64(raw_register, 0);
}

fn ensureFloatStackValue(assembler: *aarch64.Assembler, representation: RepresentationState, stack_slot: usize) !void {
    if (stackIsInteger(representation, stack_slot))
        try assembler.convertUnsigned64ToFloat64(try numericRegister(stack_slot), try integerStackRegister(stack_slot));
}

fn emitRestoreAndReturn(assembler: *aarch64.Assembler, selected_integers: u64) !usize {
    try assembler.popFloatPair64(14, 15);
    try assembler.popFloatPair64(12, 13);
    try assembler.popFloatPair64(10, 11);
    try assembler.popFloatPair64(8, 9);
    if (@popCount(selected_integers) > 2) try assembler.popPair(27, 28);
    try assembler.popPair(25, 26);
    try assembler.popPair(23, 24);
    try assembler.popPair(21, 22);
    try assembler.popPair(19, 20);
    const frame_epilogue_offset = assembler.position();
    try assembler.popPair(29, 30);
    try assembler.ret();
    return frame_epilogue_offset;
}

fn emitCompletedExit(
    assembler: *aarch64.Assembler,
    returns: *aarch64.ReturnBranches,
    result_register: u5,
) !void {
    try assembler.load64(10, 21, frameOffset("steps"));
    try assembler.store64(19, 10, 0);
    try assembler.store64(result_register, 21, frameOffset("result_bits"));
    try assembler.movImmediate32(0, @backingInt(jit.ExitStatus.complete));
    try returns.emit(assembler);
}

fn emitCanonicalNumber(assembler: *aarch64.Assembler, register: u5, float_register: u5) !void {
    try assembler.moveRegisterFromFloat64(register, float_register);
    try assembler.compareFloat64(float_register, float_register);
    const ordered = try assembler.branchConditionPlaceholder(.vc);
    try assembler.movImmediate64(register, Value.num(std.math.nan(f64)).rawBits());
    try assembler.patchConditionBranch(ordered, assembler.position());
}

fn comparisonCondition(op: bc.Op) aarch64.Condition {
    return switch (op) {
        .lt => .mi,
        .le => .ls,
        .gt => .gt,
        .ge => .ge,
        .eq, .eq_strict => .eq,
        .neq, .neq_strict => .ne,
        else => unreachable,
    };
}

pub fn isNumericComparison(op: bc.Op) bool {
    return switch (op) {
        .lt, .le, .gt, .ge, .eq, .neq, .eq_strict, .neq_strict => true,
        else => false,
    };
}

fn comparisonFalseCondition(op: bc.Op) aarch64.Condition {
    return switch (op) {
        .lt => .pl,
        .le => .hi,
        .gt => .le,
        .ge => .lt,
        .eq, .eq_strict => .ne,
        .neq, .neq_strict => .eq,
        else => unreachable,
    };
}

fn integerComparisonCondition(op: bc.Op) aarch64.Condition {
    return switch (op) {
        .lt => .lo,
        .le => .ls,
        .gt => .hi,
        .ge => .hs,
        .eq, .eq_strict => .eq,
        .neq, .neq_strict => .ne,
        else => unreachable,
    };
}

fn integerComparisonFalseCondition(op: bc.Op) aarch64.Condition {
    return switch (op) {
        .lt => .hs,
        .le => .hi,
        .gt => .ls,
        .ge => .lo,
        .eq, .eq_strict => .ne,
        .neq, .neq_strict => .eq,
        else => unreachable,
    };
}

const FusedComparisonBranch = struct {
    fixup: ControlFixup,
    branch_offset: usize,
};

fn emitFarConditionBranchPlaceholder(assembler: *aarch64.Assembler, condition: aarch64.Condition) !usize {
    const skip = try assembler.branchConditionPlaceholder(condition.inverted());
    const jump = try assembler.branchPlaceholder();
    try assembler.patchConditionBranch(skip, assembler.position());
    return jump;
}

fn emitFusedComparisonBranch(
    assembler: *aarch64.Assembler,
    state: State,
    representation: RepresentationState,
    comparison: bc.Op,
    target: u32,
) !FusedComparisonBranch {
    const lhs_slot = state.depth - 2;
    const both_integer = stackIsInteger(representation, lhs_slot) and stackIsInteger(representation, lhs_slot + 1);
    if (both_integer) {
        try assembler.compareRegister64(try integerStackRegister(lhs_slot), try integerStackRegister(lhs_slot + 1));
    } else {
        try ensureFloatStackValue(assembler, representation, lhs_slot);
        try ensureFloatStackValue(assembler, representation, lhs_slot + 1);
        try assembler.compareFloat64(try numericRegister(lhs_slot), try numericRegister(lhs_slot + 1));
    }
    const branch_offset = assembler.position();
    const cond = if (both_integer)
        integerComparisonFalseCondition(comparison)
    else
        comparisonFalseCondition(comparison);
    // Inverted short B.cond + 26-bit B trampoline avoids ±1 MiB B.cond range limits (#177).
    return .{
        .fixup = .{ .branch = .{
            .at = try emitFarConditionBranchPlaceholder(assembler, cond),
            .target = target,
        } },
        .branch_offset = branch_offset,
    };
}

pub fn integerArithmeticResult(state: State, representation: RepresentationState, op: bc.Op) bool {
    if (state.depth < 2) return false;
    const rhs_slot = state.depth - 1;
    const lhs_slot = rhs_slot - 1;
    if (!stackIsInteger(representation, lhs_slot) or !stackIsInteger(representation, rhs_slot) or op == .div) return false;
    const lhs: StackValue = .{
        .kind = state.stack[lhs_slot],
        .integer = state.stack_integers[lhs_slot],
        .range = state.stack_ranges[lhs_slot],
    };
    const rhs: StackValue = .{
        .kind = state.stack[rhs_slot],
        .integer = state.stack_integers[rhs_slot],
        .range = state.stack_ranges[rhs_slot],
    };
    if (op == .mod and (!rhs.range.isKnown() or rhs.range.min <= 0)) return false;
    return isUnsignedSafeRange(arithmeticIntegerRange(op, lhs, rhs));
}

fn emitOperation(
    assembler: *aarch64.Assembler,
    returns: *aarch64.ReturnBranches,
    chunk: *const Chunk,
    state: State,
    representation: RepresentationState,
    selected_integers: u64,
    inst: bc.Inst,
) !?ControlFixup {
    switch (inst.op) {
        .load_const => {
            const constant = chunk.consts.items[inst.a];
            const integer_range = classifyIntegerRange(constant);
            if (isUnsignedSafeRange(integer_range)) {
                try assembler.movImmediate64(try integerStackRegister(state.depth), @intCast(integer_range.min));
            } else {
                try assembler.movImmediate64(9, constant.rawBits());
                if (classify(constant).? == .number)
                    try assembler.moveFloatFromRegister64(try numericRegister(state.depth), 9)
                else
                    try assembler.store64(9, 20, try slotOffset(state.depth));
            }
        },
        .load_undefined => {
            try assembler.movImmediate64(9, Value.undef().rawBits());
            try assembler.store64(9, 20, try slotOffset(state.depth));
        },
        .load_null => {
            try assembler.movImmediate64(9, Value.nul().rawBits());
            try assembler.store64(9, 20, try slotOffset(state.depth));
        },
        .load_true, .load_false => {
            try assembler.movImmediate64(9, Value.boolVal(inst.op == .load_true).rawBits());
            try assembler.store64(9, 20, try slotOffset(state.depth));
        },
        .pop => {},
        .load_local => {
            const bit = @as(u64, 1) << @intCast(inst.a);
            if (selected_integers & bit != 0 and representation.locals & bit != 0)
                try assembler.moveRegister64(try integerStackRegister(state.depth), try integerLocalRegister(selected_integers, inst.a))
            else if (state.locals[inst.a] == .number)
                try assembler.moveFloat64(try numericRegister(state.depth), try numericLocalRegister(inst.a))
            else {
                try assembler.load64(9, 22, try slotOffset(inst.a));
                try assembler.store64(9, 20, try slotOffset(state.depth));
            }
        },
        .store_local => {
            const stack_slot = state.depth - 1;
            const bit = @as(u64, 1) << @intCast(inst.a);
            if (selected_integers & bit != 0 and stackIsInteger(representation, stack_slot))
                try assembler.moveRegister64(try integerLocalRegister(selected_integers, inst.a), try integerStackRegister(stack_slot))
            else if (state.stack[stack_slot] == .number) {
                try ensureFloatStackValue(assembler, representation, stack_slot);
                try assembler.moveFloat64(try numericLocalRegister(inst.a), try numericRegister(stack_slot));
            } else {
                try assembler.load64(9, 20, try slotOffset(stack_slot));
                try assembler.store64(9, 22, try slotOffset(inst.a));
            }
        },
        .add, .sub, .mul, .div, .mod => {
            const result_slot = state.depth - 2;
            const result_register = try numericRegister(result_slot);
            const rhs_register = try numericRegister(result_slot + 1);
            if (integerArithmeticResult(state, representation, inst.op)) {
                const integer_result = try integerStackRegister(result_slot);
                const integer_rhs = try integerStackRegister(result_slot + 1);
                switch (inst.op) {
                    .add => try assembler.addRegister64(integer_result, integer_result, integer_rhs),
                    .sub => try assembler.subtractRegister64(integer_result, integer_result, integer_rhs),
                    .mul => try assembler.multiply64(integer_result, integer_result, integer_rhs),
                    .mod => {
                        try assembler.divideUnsigned64(9, integer_result, integer_rhs);
                        try assembler.multiplySubtract64(integer_result, 9, integer_rhs, integer_result);
                    },
                    else => unreachable,
                }
            } else {
                try ensureFloatStackValue(assembler, representation, result_slot);
                try ensureFloatStackValue(assembler, representation, result_slot + 1);
                if (inst.op == .mod) {
                    // Match `numberRemainder`'s hot positive-u32 guard. Exact
                    // integral conversions stay entirely in generated code;
                    // negative, zero, fractional, infinite, and NaN operands
                    // take the full IEEE helper without changing VM semantics.
                    try assembler.convertFloat64ToUnsigned32(9, result_register);
                    try assembler.convertUnsigned32ToFloat64(2, 9);
                    try assembler.compareFloat64(result_register, 2);
                    const lhs_slow = try assembler.branchConditionPlaceholder(.ne);
                    const lhs_zero = try assembler.branchZero32Placeholder(9);
                    try assembler.convertFloat64ToUnsigned32(10, rhs_register);
                    try assembler.convertUnsigned32ToFloat64(2, 10);
                    try assembler.compareFloat64(rhs_register, 2);
                    const rhs_slow = try assembler.branchConditionPlaceholder(.ne);
                    const rhs_zero = try assembler.branchZero32Placeholder(10);
                    try assembler.divideUnsigned32(11, 9, 10);
                    try assembler.multiplySubtract32(9, 11, 10, 9);
                    try assembler.convertUnsigned32ToFloat64(result_register, 9);
                    const fast_done = try assembler.branchPlaceholder();
                    const slow = assembler.position();
                    try assembler.patchConditionBranch(lhs_slow, slow);
                    try assembler.patchCompareBranch(lhs_zero, slow);
                    try assembler.patchConditionBranch(rhs_slow, slow);
                    try assembler.patchCompareBranch(rhs_zero, slow);
                    // The semantic helper follows the C ABI and may clobber
                    // caller-saved d16-d23. Preserve any outer numeric operands
                    // that remain live below this binary expression.
                    for (0..result_slot) |slot| if (state.stack[slot] == .number) {
                        if (stackIsInteger(representation, slot))
                            try emitIntegerAsNumber(assembler, 9, try integerStackRegister(slot))
                        else
                            try assembler.moveRegisterFromFloat64(9, try numericRegister(slot));
                        try assembler.store64(9, 20, try slotOffset(slot));
                    };
                    try assembler.moveFloat64(0, result_register);
                    try assembler.moveFloat64(1, rhs_register);
                    try assembler.load64(16, 21, frameOffset("remainder"));
                    const rem_present = try assembler.branchNotZero64Placeholder(16);
                    try assembler.load64(10, 21, frameOffset("steps"));
                    try assembler.store64(19, 10, 0);
                    try assembler.movImmediate32(0, @backingInt(jit.ExitStatus.operation_trap));
                    try returns.emit(assembler);
                    try assembler.patchCompareBranch(rem_present, assembler.position());
                    try assembler.branchLinkRegister(16);
                    try assembler.moveFloat64(result_register, 0);
                    for (0..result_slot) |slot| if (state.stack[slot] == .number) {
                        try assembler.load64(9, 20, try slotOffset(slot));
                        if (stackIsInteger(representation, slot)) {
                            try assembler.moveFloatFromRegister64(0, 9);
                            try assembler.convertFloat64ToUnsigned64(try integerStackRegister(slot), 0);
                        } else try assembler.moveFloatFromRegister64(try numericRegister(slot), 9);
                    };
                    try assembler.patchBranch(fast_done, assembler.position());
                } else {
                    const op: aarch64.FloatOp = switch (inst.op) {
                        .add => .add,
                        .sub => .sub,
                        .mul => .mul,
                        .div => .div,
                        else => unreachable,
                    };
                    try assembler.floatBinary64(op, result_register, result_register, rhs_register);
                }
            }
        },
        .lt, .le, .gt, .ge, .eq, .neq, .eq_strict, .neq_strict => {
            const result_slot = state.depth - 2;
            const both_integer = stackIsInteger(representation, result_slot) and stackIsInteger(representation, result_slot + 1);
            if (both_integer) {
                try assembler.compareRegister64(try integerStackRegister(result_slot), try integerStackRegister(result_slot + 1));
            } else {
                try ensureFloatStackValue(assembler, representation, result_slot);
                try ensureFloatStackValue(assembler, representation, result_slot + 1);
                try assembler.compareFloat64(try numericRegister(result_slot), try numericRegister(result_slot + 1));
            }
            try assembler.conditionalSet32(9, if (both_integer) integerComparisonCondition(inst.op) else comparisonCondition(inst.op));
            try assembler.movImmediate64(10, Value.boolVal(false).rawBits());
            try assembler.addRegister64(9, 10, 9);
            try assembler.store64(9, 20, try slotOffset(result_slot));
        },
        .jump => return .{ .branch = .{ .at = try assembler.branchPlaceholder(), .target = inst.a } },
        .jump_if_false => {
            try assembler.load64(9, 20, try slotOffset(state.depth - 1));
            // Inverted tbnz over an unconditional ±128 MiB branch avoids tbz's ±32 KiB limit.
            const skip_jump = try assembler.testBitNotZeroPlaceholder(9, 0);
            const jump_at = try assembler.branchPlaceholder();
            try assembler.patchTestBranch(skip_jump, assembler.position());
            return .{ .branch = .{ .at = jump_at, .target = inst.a } };
        },
        .ret => {
            const result_slot = state.depth - 1;
            if (stackIsInteger(representation, result_slot)) {
                try emitIntegerAsNumber(assembler, 9, try integerStackRegister(result_slot));
            } else if (state.stack[result_slot] == .number)
                try emitCanonicalNumber(assembler, 9, try numericRegister(result_slot))
            else
                try assembler.load64(9, 20, try slotOffset(result_slot));
            try emitCompletedExit(assembler, returns, 9);
        },
        .ret_undef => {
            try assembler.movImmediate64(9, Value.undef().rawBits());
            try emitCompletedExit(assembler, returns, 9);
        },
        else => unreachable,
    }
    return null;
}

fn patchControlFixups(
    assembler: *aarch64.Assembler,
    fixups: []const ?ControlFixup,
    bytecode_offsets: []const usize,
) !void {
    for (fixups) |fixup_opt| if (fixup_opt) |fixup| switch (fixup) {
        .branch => |branch| {
            if (branch.target >= bytecode_offsets.len or bytecode_offsets[branch.target] == unreachable_offset)
                return error.UnsupportedChunk;
            try assembler.patchBranch(branch.at, bytecode_offsets[branch.target]);
        },
        .condition => |branch| {
            if (branch.target >= bytecode_offsets.len or bytecode_offsets[branch.target] == unreachable_offset)
                return error.UnsupportedChunk;
            try assembler.patchConditionBranch(branch.at, bytecode_offsets[branch.target]);
        },
        .test_zero => |branch| {
            if (branch.target >= bytecode_offsets.len or bytecode_offsets[branch.target] == unreachable_offset)
                return error.UnsupportedChunk;
            try assembler.patchTestBranch(branch.at, bytecode_offsets[branch.target]);
        },
    };
}

fn patchControlToOffset(assembler: *aarch64.Assembler, fixup: ControlFixup, target: usize) !void {
    switch (fixup) {
        .branch => |branch| try assembler.patchBranch(branch.at, target),
        .condition => |branch| try assembler.patchConditionBranch(branch.at, target),
        .test_zero => |branch| try assembler.patchTestBranch(branch.at, target),
    }
}

fn compileNumeric(
    chunk: *const Chunk,
    native_observability: bool,
    allocator: std.mem.Allocator,
) !jit.CompiledCode {
    if (!jit.supported) return error.UnsupportedTarget;
    if (builtin.cpu.arch == .x86_64) {
        return compiler_x86_64.compileNumeric(chunk, native_observability, allocator);
    }
    if (builtin.cpu.arch != .aarch64) return error.UnsupportedTarget;
    // The opcode/size filter rejects exactly what the analysis would reject on
    // those grounds, without allocating one abstract state per instruction.
    // Object- and call-heavy chunks reach this tier through the ordinary hot
    // threshold; zero-filling a multi-kilobyte state for each of their
    // instructions only to fail on the first property access made every such
    // tier-up cost far more than the call it was meant to accelerate.
    if (!isCandidate(chunk)) return error.UnsupportedChunk;

    var analysis = try analyzeNumeric(chunk, true, allocator);
    defer analysis.deinit();
    var selection = selectIntegerLocals(chunk, &analysis, allocator) catch blk: {
        const states = try analyzeRepresentations(chunk, &analysis, 0, allocator);
        break :blk IntegerSelection{ .locals = 0, .states = states, .allocator = allocator };
    };
    defer selection.deinit();
    if (selection.locals == 0 and chunk.param_count != 0) {
        selection.deinit();
        analysis.deinit();
        analysis = try analyzeNumeric(chunk, false, allocator);
        const states = try analyzeRepresentations(chunk, &analysis, 0, allocator);
        selection = .{ .locals = 0, .states = states, .allocator = allocator };
    }
    if (analysis.max_stack_depth > numeric_stack_register_capacity or chunk.local_count > numeric_local_register_capacity)
        return error.UnsupportedChunk;
    const code_len = chunk.code.items.len;
    const blocks = try buildBlocks(chunk, &analysis, allocator);
    defer allocator.free(blocks);
    const covered_successors = try buildCoveredSuccessors(chunk, &analysis, blocks, allocator);
    defer allocator.free(covered_successors);

    const estimated = std.math.mul(usize, code_len, 256) catch return error.UnsupportedChunk;
    var assembler = try aarch64.Assembler.initDynamic(allocator, estimated + 1024);
    defer assembler.deinit();
    var returns = aarch64.ReturnBranches.init(allocator);
    defer returns.deinit();
    var pc_map = jit.NativePcMapBuilder.init(allocator, native_observability);
    defer pc_map.deinit();
    try pc_map.mark(0, null);

    const fast_offsets = try allocator.alloc(usize, code_len);
    defer allocator.free(fast_offsets);
    const hot_offsets = try allocator.alloc(usize, blocks.len);
    defer allocator.free(hot_offsets);
    const fast_budget_fixups = try allocator.alloc(usize, blocks.len);
    defer allocator.free(fast_budget_fixups);
    const fast_checkpoint_fixups = try allocator.alloc(usize, blocks.len);
    defer allocator.free(fast_checkpoint_fixups);
    const fast_control_fixups = try allocator.alloc(?ControlFixup, code_len);
    defer allocator.free(fast_control_fixups);
    const refund_fixups = try allocator.alloc(?ControlFixup, blocks.len);
    defer allocator.free(refund_fixups);
    const slow_offsets = try allocator.alloc(usize, blocks.len);
    defer allocator.free(slow_offsets);
    const slow_fallthrough_fixups = try allocator.alloc(usize, blocks.len);
    defer allocator.free(slow_fallthrough_fixups);
    const operation_offsets = try allocator.alloc(usize, code_len);
    defer allocator.free(operation_offsets);
    const budget_fixups = try allocator.alloc(usize, code_len);
    defer allocator.free(budget_fixups);
    const checkpoint_fixups = try allocator.alloc(usize, code_len);
    defer allocator.free(checkpoint_fixups);
    const slow_control_fixups = try allocator.alloc(?ControlFixup, code_len);
    defer allocator.free(slow_control_fixups);
    const status_fixups = try allocator.alloc(usize, code_len);
    defer allocator.free(status_fixups);
    @memset(fast_offsets, unreachable_offset);
    @memset(hot_offsets, unreachable_offset);
    @memset(fast_budget_fixups, unreachable_offset);
    @memset(fast_checkpoint_fixups, unreachable_offset);
    @memset(fast_control_fixups, null);
    @memset(refund_fixups, null);
    @memset(slow_offsets, unreachable_offset);
    @memset(slow_fallthrough_fixups, unreachable_offset);
    @memset(operation_offsets, unreachable_offset);
    @memset(budget_fixups, unreachable_offset);
    @memset(checkpoint_fixups, unreachable_offset);
    @memset(slow_control_fixups, null);
    @memset(status_fixups, unreachable_offset);

    // Preserve every callee-saved register used by the generated entry. x21 is
    // the stable NativeFrame, x22 slots, x20 scratch, x19 exact steps, x24 the
    // checkpoint countdown, and x25 the remaining evaluation budget.
    try assembler.pushPair(29, 30);
    try assembler.establishFramePointer();
    try assembler.pushPair(19, 20);
    try assembler.pushPair(21, 22);
    try assembler.pushPair(23, 24);
    try assembler.pushPair(25, 26);
    if (@popCount(selection.locals) > 2) try assembler.pushPair(27, 28);
    try assembler.pushFloatPair64(8, 9);
    try assembler.pushFloatPair64(10, 11);
    try assembler.pushFloatPair64(12, 13);
    try assembler.pushFloatPair64(14, 15);
    try assembler.moveRegister64(21, 0);
    try assembler.load64(22, 21, frameOffset("slots"));
    try assembler.load64(20, 21, frameOffset("scratch"));
    try assembler.load64(9, 21, frameOffset("steps"));
    try assembler.load64(19, 9, 0);
    try assembler.load64(24, 21, frameOffset("steps_until_checkpoint"));
    try assembler.load64(25, 21, frameOffset("steps_until_budget"));
    for (0..chunk.param_count) |slot| {
        try assembler.loadFloat64(try numericLocalRegister(slot), 22, try slotOffset(slot));
        const bit = @as(u64, 1) << @intCast(slot);
        if (selection.locals & bit != 0)
            try assembler.convertFloat64ToUnsigned64(try integerLocalRegister(selection.locals, slot), try numericLocalRegister(slot));
    }

    // Normal execution accounts for an entire basic block at once. A block
    // enters the exact replay path when either the evaluation budget or the
    // next 1024-step safepoint falls within it, so observable boundaries keep
    // the interpreter's instruction-level semantics.
    for (blocks, 0..) |block, block_index| {
        if (!covered_successors[block_index]) {
            try pc_map.mark(assembler.position(), block.start);
            fast_offsets[block.start] = assembler.position();
            const instruction_count: u12 = if (block_index + 1 < blocks.len and covered_successors[block_index + 1])
                @intCast(@as(u32, block.instructionCount()) + blocks[block_index + 1].instructionCount())
            else
                block.instructionCount();
            try assembler.compareImmediate64(25, instruction_count);
            fast_budget_fixups[block_index] = try emitFarConditionBranchPlaceholder(&assembler, .lo);
            try assembler.compareImmediate64(24, instruction_count);
            fast_checkpoint_fixups[block_index] = try emitFarConditionBranchPlaceholder(&assembler, .ls);
            try assembler.subtractImmediate64(25, 25, instruction_count);
            try assembler.subtractImmediate64(24, 24, instruction_count);
            try assembler.addImmediate64(19, 19, instruction_count);
        }
        hot_offsets[block_index] = assembler.position();

        var ip: usize = block.start;
        while (ip < block.end) {
            const state = analysis.states[ip].?;
            const representation = selection.states[ip].?;
            const inst = chunk.code.items[ip];
            try pc_map.mark(assembler.position(), ip);
            if (isNumericComparison(inst.op) and ip + 1 < block.end and chunk.code.items[ip + 1].op == .jump_if_false) {
                const fused = try emitFusedComparisonBranch(
                    &assembler,
                    state,
                    representation,
                    inst.op,
                    chunk.code.items[ip + 1].a,
                );
                fast_control_fixups[ip + 1] = fused.fixup;
                try pc_map.mark(fused.branch_offset, ip + 1);
                ip += 2;
                continue;
            }
            fast_control_fixups[ip] = try emitOperation(&assembler, &returns, chunk, state, representation, selection.locals, inst);
            ip += 1;
        }
        if (block_index + 1 < blocks.len and covered_successors[block_index + 1]) {
            const last_ip = block.end - 1;
            refund_fixups[block_index] = fast_control_fixups[last_ip] orelse return error.UnsupportedChunk;
            fast_control_fixups[last_ip] = null;
        }
    }

    // A covered successor is physically entered without another accounting
    // prefix only from its pre-accounting predecessor. Slow replay and explicit
    // transfers use this guarded entry, which then jumps back to the same body.
    for (blocks, 0..) |block, block_index| if (covered_successors[block_index]) {
        try pc_map.mark(assembler.position(), block.start);
        fast_offsets[block.start] = assembler.position();
        const instruction_count = block.instructionCount();
        try assembler.compareImmediate64(25, instruction_count);
        fast_budget_fixups[block_index] = try emitFarConditionBranchPlaceholder(&assembler, .lo);
        try assembler.compareImmediate64(24, instruction_count);
        fast_checkpoint_fixups[block_index] = try emitFarConditionBranchPlaceholder(&assembler, .ls);
        try assembler.subtractImmediate64(25, 25, instruction_count);
        try assembler.subtractImmediate64(24, 24, instruction_count);
        try assembler.addImmediate64(19, 19, instruction_count);
        const body = try assembler.branchPlaceholder();
        try assembler.patchBranch(body, hot_offsets[block_index]);
    };

    // A false conditional executes only the predecessor bytecodes. Refund the
    // covered successor that was conservatively pre-accounted, then enter the
    // false target through its ordinary guarded offset.
    for (blocks, 0..) |block, block_index| if (refund_fixups[block_index]) |fixup| {
        try pc_map.mark(assembler.position(), block.end - 1);
        const stub = assembler.position();
        try patchControlToOffset(&assembler, fixup, stub);
        const successor_count = blocks[block_index + 1].instructionCount();
        try assembler.addImmediate64(25, 25, successor_count);
        try assembler.addImmediate64(24, 24, successor_count);
        try assembler.subtractImmediate64(19, 19, successor_count);
        const target = chunk.code.items[block.end - 1].a;
        if (target >= code_len or fast_offsets[target] == unreachable_offset) return error.UnsupportedChunk;
        const leave = try assembler.branchPlaceholder();
        try assembler.patchBranch(leave, fast_offsets[target]);
    };
    try patchControlFixups(&assembler, fast_control_fixups, fast_offsets);

    // Boundary blocks replay the original instruction accounting until their
    // end, then rejoin a fast block. Checkpoint islands resume immediately at
    // the operation whose accounting triggered the callback.
    for (blocks, 0..) |block, block_index| {
        try pc_map.mark(assembler.position(), block.start);
        slow_offsets[block_index] = assembler.position();
        try assembler.patchBranch(fast_budget_fixups[block_index], slow_offsets[block_index]);
        try assembler.patchBranch(fast_checkpoint_fixups[block_index], slow_offsets[block_index]);

        for (block.start..block.end) |ip| {
            const state = analysis.states[ip].?;
            const representation = selection.states[ip].?;
            try pc_map.mark(assembler.position(), ip);
            try assembler.addImmediate64(19, 19, 1);
            try assembler.subtractImmediateSetFlags64(25, 25, 1);
            budget_fixups[ip] = try emitFarConditionBranchPlaceholder(&assembler, .lo);
            try assembler.subtractImmediateSetFlags64(24, 24, 1);
            checkpoint_fixups[ip] = try emitFarConditionBranchPlaceholder(&assembler, .ls);
            operation_offsets[ip] = assembler.position();
            slow_control_fixups[ip] = try emitOperation(
                &assembler,
                &returns,
                chunk,
                state,
                representation,
                selection.locals,
                chunk.code.items[ip],
            );
        }

        const last_op = chunk.code.items[block.end - 1].op;
        if (!isBlockTerminator(last_op) or last_op == .jump_if_false) {
            if (block.end >= code_len or fast_offsets[block.end] == unreachable_offset) return error.UnsupportedChunk;
            slow_fallthrough_fixups[block_index] = try assembler.branchPlaceholder();
        }
    }
    try patchControlFixups(&assembler, slow_control_fixups, fast_offsets);
    for (blocks, slow_fallthrough_fixups) |block, at| if (at != unreachable_offset)
        try assembler.patchBranch(at, fast_offsets[block.end]);

    // Each bytecode instruction has one cold checkpoint island. The hot path
    // reaches these only through a boundary block's exact replay. Runtime work
    // happens before the instruction whose step reaches a 1024 boundary (or
    // exceeds the evaluation budget).
    for (chunk.code.items, 0..) |_, ip| {
        const state = analysis.states[ip] orelse continue;
        const representation = selection.states[ip].?;
        const stub = assembler.position();
        try pc_map.mark(stub, ip);
        try assembler.patchBranch(budget_fixups[ip], stub);
        try assembler.patchBranch(checkpoint_fixups[ip], stub);
        // Numeric locals live in callee-saved d8-d15 or, for selected safe
        // integers, x23/x26-x28. Publish canonical frame words only at a
        // safepoint, where precise GC and error creation can inspect the
        // activation. The frame is proven unescaped before entry, so no peer
        // can observe the write-back delay.
        for (0..chunk.local_count) |slot| if (state.locals[slot] == .number) {
            const bit = @as(u64, 1) << @intCast(slot);
            if (selection.locals & bit != 0 and representation.locals & bit != 0)
                try emitIntegerAsNumber(&assembler, 9, try integerLocalRegister(selection.locals, slot))
            else
                try emitCanonicalNumber(&assembler, 9, try numericLocalRegister(slot));
            try assembler.store64(9, 22, try slotOffset(slot));
        };
        // d16-d23 and x0-x7 are caller-saved. Spill live numeric operand values
        // around the runtime callback; non-numeric values already live in
        // scratch.
        for (0..state.depth) |slot| if (state.stack[slot] == .number) {
            if (stackIsInteger(representation, slot))
                try emitIntegerAsNumber(&assembler, 9, try integerStackRegister(slot))
            else
                try emitCanonicalNumber(&assembler, 9, try numericRegister(slot));
            try assembler.store64(9, 20, try slotOffset(slot));
        };
        try assembler.load64(9, 21, frameOffset("steps"));
        try assembler.store64(19, 9, 0);
        try assembler.movImmediate64(9, ip);
        try assembler.store64(9, 21, frameOffset("exit_ip"));
        // Seed default post-checkpoint distance before calling `checkpoint` so
        // custom callbacks that don't rewrite the field still resume at 1024,
        // while `nativeCheckpoint` overwrites both counters with exact values.
        try assembler.movImmediate32(9, 1024);
        try assembler.store64(9, 21, frameOffset("steps_until_checkpoint"));
        try assembler.moveRegister64(0, 21);
        try assembler.load64(16, 21, frameOffset("checkpoint"));
        const chk_present = try assembler.branchNotZero64Placeholder(16);
        try assembler.movImmediate32(0, @backingInt(jit.ExitStatus.operation_trap));
        try returns.emit(&assembler);
        try assembler.patchCompareBranch(chk_present, assembler.position());
        try assembler.branchLinkRegister(16);
        const skip_status = try assembler.branchZero32Placeholder(0);
        status_fixups[ip] = try assembler.branchPlaceholder();
        try assembler.patchCompareBranch(skip_status, assembler.position());
        for (0..state.depth) |slot| if (state.stack[slot] == .number) {
            try assembler.load64(9, 20, try slotOffset(slot));
            if (stackIsInteger(representation, slot)) {
                try assembler.moveFloatFromRegister64(0, 9);
                try assembler.convertFloat64ToUnsigned64(try integerStackRegister(slot), 0);
            } else try assembler.moveFloatFromRegister64(try numericRegister(slot), 9);
        };
        // Reload both counters from `NativeFrame` so budget wraparound cannot
        // persist across checkpoint return.
        try assembler.load64(24, 21, frameOffset("steps_until_checkpoint"));
        try assembler.load64(25, 21, frameOffset("steps_until_budget"));
        const resume_branch = try assembler.branchPlaceholder();
        try assembler.patchBranch(resume_branch, operation_offsets[ip]);
    }

    const status_exit = assembler.position();
    try pc_map.mark(status_exit, null);
    try returns.emit(&assembler);
    for (status_fixups) |at| if (at != unreachable_offset) try assembler.patchBranch(at, status_exit);

    const epilogue_offset = assembler.position();
    try returns.patchAll(&assembler, epilogue_offset);
    const frame_epilogue_offset = try emitRestoreAndReturn(&assembler, selection.locals);

    var memory = try jit.CodeMemory.initFromBytes(assembler.bytes());
    errdefer memory.deinit();
    const native_pc_map = try pc_map.finishWithAllocator(std.heap.smp_allocator);
    errdefer if (native_pc_map) |metadata| metadata.destroy();
    const entry: jit.NativeEntry = @ptrCast(@alignCast(memory.executableBytes().ptr));
    const required_numeric_slots: u64 = if (chunk.param_count == 64)
        std.math.maxInt(u64)
    else if (chunk.param_count == 0)
        0
    else
        (@as(u64, 1) << @intCast(chunk.param_count)) - 1;
    return .{
        .memory = memory,
        .entry = entry,
        .manages_steps = true,
        .frame_slots = chunk.local_count,
        .required_numeric_slots = required_numeric_slots,
        .required_u32_slots = if (selection.locals != 0) lowBits(chunk.param_count) else 0,
        .max_stack_depth = analysis.max_stack_depth,
        .native_pc_map = native_pc_map,
        .unwind = .{ .aarch64_frame_pointer = .{
            .epilogue_offset = std.math.cast(u32, frame_epilogue_offset) orelse return error.UnsupportedChunk,
            .saved_gpr_count = if (@popCount(selection.locals) > 2) 10 else 8,
            .saved_float_count = 8,
        } },
    };
}

test "compiler lowers a constant-return bytecode function" {
    if (!jit.supported or builtin.cpu.arch != .aarch64) return error.SkipZigTest;
    const Parser = @import("../parser.zig").Parser;
    const Compiler = @import("../compiler.zig").Compiler;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var parser = try Parser.init(allocator, "function answer() { return 42; }");
    const program = try parser.parseProgram();
    const root = try Compiler.compileProgram(allocator, program);
    const function_chunk = root.fns.items[0].chunk.?;
    try std.testing.expectEqual(@as(u32, 0), function_chunk.param_count);
    try std.testing.expectEqual(@as(u32, 0), function_chunk.local_count);

    var compiled = try compile(function_chunk);
    defer compiled.deinit();
    try std.testing.expect(compiled.native_pc_map == null);
    var frame = jit.NativeFrame{};
    try std.testing.expectEqual(jit.ExitStatus.complete, compiled.run(&frame));
    try std.testing.expectEqual(@as(f64, 42), @import("../value.zig").Value.fromRawBits(frame.result_bits).asNum());

    var observed = try compileObserved(function_chunk);
    defer observed.deinit();
    const locations = observed.native_pc_map.?.entries;
    try std.testing.expectEqual(@as(usize, 2), locations.len);
    try std.testing.expectEqual(@as(?u32, 0), locations[0].bytecode_offset);
    try std.testing.expectEqual(@as(?u32, 1), locations[1].bytecode_offset);
}

test "baseline compiler rejects activation-initialized arguments slots" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var chunk = Chunk.init(arena.allocator());
    chunk.local_count = 1;
    chunk.arguments_slot = 0;
    _ = try chunk.emit(.load_undefined, 0);
    _ = try chunk.emit(.ret, 0);

    try std.testing.expect(!isCandidate(&chunk));
    try std.testing.expectError(error.UnsupportedChunk, compile(&chunk));
}

test "observed baseline code records exact bytecode PC changes" {
    if (!jit.supported or builtin.cpu.arch != .aarch64) return error.SkipZigTest;
    const Parser = @import("../parser.zig").Parser;
    const Compiler = @import("../compiler.zig").Compiler;
    const runtime_threads = @import("../runtime_threads.zig");

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var parser = try Parser.init(allocator,
        \\function choose(a, b) {
        \\  if (a < b) return a + 1;
        \\  return b + 2;
        \\}
    );
    const program = try parser.parseProgram();
    const root = try Compiler.compileProgram(allocator, program);
    const chunk = root.fns.items[0].chunk.?;
    var scratch = runtime_threads.ScratchAllocator.init(.native_compilation, std.testing.allocator);
    const scratch_allocator = scratch.allocator();
    var compiled = try compileObservedWithAllocator(chunk, scratch_allocator);
    try std.testing.expectEqual(@as(u64, 0), scratch.currentBytes());
    scratch.deinit();
    defer compiled.deinit();

    const metadata = compiled.native_pc_map.?;
    try std.testing.expect(metadata.allocator.ptr != scratch_allocator.ptr);
    const entries = metadata.entries;
    try std.testing.expect(entries.len > chunk.code.items.len);
    try std.testing.expectEqual(@as(u32, 0), entries[0].native_offset);
    try std.testing.expect(entries[0].bytecode_offset == null);
    var saw_comparison = false;
    var saw_branch = false;
    var saw_unmapped_epilogue = false;
    for (entries, 0..) |entry, index| {
        try std.testing.expect(entry.native_offset < compiled.memory.executableBytes().len);
        try std.testing.expect(entry.source == null);
        if (index != 0) try std.testing.expect(entries[index - 1].native_offset < entry.native_offset);
        if (entry.bytecode_offset) |bytecode_offset| {
            const instruction: usize = bytecode_offset;
            if (chunk.code.items[instruction].op == .lt) saw_comparison = true;
            if (chunk.code.items[instruction].op == .jump_if_false) saw_branch = true;
        } else if (index != 0) {
            saw_unmapped_epilogue = true;
        }
    }
    try std.testing.expect(saw_comparison);
    try std.testing.expect(saw_branch);
    try std.testing.expect(saw_unmapped_epilogue);
}

test "plain function chunks record native frame arity" {
    const Parser = @import("../parser.zig").Parser;
    const Compiler = @import("../compiler.zig").Compiler;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var parser = try Parser.init(allocator, "function sum(a, b) { var c = 0; return a + b + c; }");
    const program = try parser.parseProgram();
    const root = try Compiler.compileProgram(allocator, program);
    const function_chunk = root.fns.items[0].chunk.?;

    try std.testing.expectEqual(@as(u32, 2), function_chunk.param_count);
    try std.testing.expectEqual(@as(u32, 3), function_chunk.local_count);
}

test "integer provenance converges through benchmark-shaped loops" {
    const Parser = @import("../parser.zig").Parser;
    const Compiler = @import("../compiler.zig").Compiler;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var parser = try Parser.init(allocator,
        \\function kernel(jobs, lane) {
        \\  var total = 0;
        \\  for (var job = 0; job < jobs; job = job + 1) {
        \\    var value = lane + job + 1;
        \\    for (var i = 0; i < 100000; i = i + 1)
        \\      value = (value + i + lane) % 1000003;
        \\    total = total + value;
        \\  }
        \\  return total;
        \\}
    );
    const program = try parser.parseProgram();
    const root = try Compiler.compileProgram(allocator, program);
    const chunk = root.fns.items[0].chunk.?;
    var analysis = try analyzeNumeric(chunk, true, std.testing.allocator);
    defer analysis.deinit();
    var selection = try selectIntegerLocals(chunk, &analysis, std.testing.allocator);
    defer selection.deinit();
    try std.testing.expectEqual(@as(usize, integer_local_register_capacity), @popCount(selection.locals));

    var saw_inner_bound = false;
    var saw_remainder = false;
    var saw_return = false;
    for (chunk.code.items, 0..) |inst, ip| switch (inst.op) {
        .lt => {
            const state = analysis.states[ip].?;
            if (state.depth >= 2 and
                std.meta.eql(state.stack_ranges[state.depth - 1], IntegerRange{ .min = 100_000, .max = 100_000 }))
            {
                const induction_slot = state.stack_locals[state.depth - 2].?;
                try std.testing.expectEqual(bc.Op.jump_if_false, chunk.code.items[ip + 1].op);
                try std.testing.expectEqual(IntegerRange{ .min = 0, .max = 100_000 }, state.local_ranges[induction_slot]);
                const body_state = analysis.states[ip + 2].?;
                try std.testing.expectEqual(IntegerRange{ .min = 0, .max = 99_999 }, body_state.local_ranges[induction_slot]);
                saw_inner_bound = true;
            }
        },
        .mod => {
            const state = analysis.states[ip].?;
            const representation = selection.states[ip].?;
            try std.testing.expect(state.depth >= 2);
            const operand_mask = (@as(u8, 1) << @intCast(state.depth - 2)) | (@as(u8, 1) << @intCast(state.depth - 1));
            try std.testing.expectEqual(operand_mask, representation.stack & operand_mask);
            try std.testing.expectEqual(IntegerFact.nonnegative, state.stack_integers[state.depth - 2]);
            try std.testing.expectEqual(IntegerFact.positive, state.stack_integers[state.depth - 1]);
            const dividend_range = state.stack_ranges[state.depth - 2];
            try std.testing.expect(dividend_range.isKnown());
            try std.testing.expect(dividend_range.min >= 0 and dividend_range.max <= max_safe_integer);
            try std.testing.expectEqual(IntegerRange{ .min = 1_000_003, .max = 1_000_003 }, state.stack_ranges[state.depth - 1]);
            const result_state = analysis.states[ip + 1].?;
            try std.testing.expectEqual(IntegerRange{ .min = 0, .max = 1_000_002 }, result_state.stack_ranges[result_state.depth - 1]);
            saw_remainder = true;
        },
        .ret => {
            const state = analysis.states[ip].?;
            try std.testing.expect(state.depth >= 1);
            try std.testing.expectEqual(IntegerFact.nonnegative, state.stack_integers[state.depth - 1]);
            saw_return = true;
        },
        else => {},
    };
    try std.testing.expect(saw_inner_bound);
    try std.testing.expect(saw_remainder);
    try std.testing.expect(saw_return);
}

test "integer ranges bound guarded straight-line remainder" {
    const Parser = @import("../parser.zig").Parser;
    const Compiler = @import("../compiler.zig").Compiler;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var parser = try Parser.init(allocator, "function bounded(n) { return (n + 5) % 1000; }");
    const program = try parser.parseProgram();
    const root = try Compiler.compileProgram(allocator, program);
    const chunk = root.fns.items[0].chunk.?;
    var analysis = try analyzeNumeric(chunk, true, std.testing.allocator);
    defer analysis.deinit();

    for (chunk.code.items, 0..) |inst, ip| if (inst.op == .ret) {
        const state = analysis.states[ip].?;
        try std.testing.expectEqual(IntegerRange{ .min = 0, .max = 999 }, state.stack_ranges[state.depth - 1]);
        return;
    };
    return error.TestExpectedEqual;
}

test "integer provenance rejects live mixed-kind locals" {
    const Parser = @import("../parser.zig").Parser;
    const Compiler = @import("../compiler.zig").Compiler;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var parser = try Parser.init(allocator,
        \\function mixed(n) {
        \\  var value;
        \\  if (n > 0) value = 1;
        \\  return value;
        \\}
    );
    const program = try parser.parseProgram();
    const root = try Compiler.compileProgram(allocator, program);
    const chunk = root.fns.items[0].chunk.?;
    try std.testing.expectError(error.UnsupportedChunk, analyzeNumeric(chunk, true, std.testing.allocator));
}

test "compiler executes guarded integer remainder loop" {
    if (!jit.supported or builtin.cpu.arch != .aarch64) return error.SkipZigTest;
    const Parser = @import("../parser.zig").Parser;
    const Compiler = @import("../compiler.zig").Compiler;

    const Runtime = struct {
        fn checkpoint(frame: *jit.NativeFrame) callconv(.c) u32 {
            const calls: *u32 = @ptrCast(@alignCast(frame.runtime_context.?));
            calls.* += 1;
            return 0;
        }

        fn remainder(a: f64, b: f64) callconv(.c) f64 {
            return @rem(a, b);
        }
    };

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var parser = try Parser.init(allocator,
        \\function kernel(jobs, lane) {
        \\  var total = 0;
        \\  for (var job = 0; job < jobs; job = job + 1) {
        \\    var value = lane + job + 1;
        \\    for (var i = 0; i < 2000; i = i + 1)
        \\      value = (value + i + lane) % 1000003;
        \\    total = total + value;
        \\  }
        \\  return total;
        \\}
    );
    const program = try parser.parseProgram();
    const root = try Compiler.compileProgram(allocator, program);
    const chunk = root.fns.items[0].chunk.?;
    var compiled = try compile(chunk);
    defer compiled.deinit();

    const jobs: usize = 3;
    const lane: u64 = 2;
    var expected: u64 = 0;
    for (0..jobs) |job| {
        var result = lane + @as(u64, @intCast(job)) + 1;
        for (0..2000) |i| result = (result + @as(u64, @intCast(i)) + lane) % 1_000_003;
        expected += result;
    }

    var slots = [_]u64{
        Value.num(@floatFromInt(jobs)).rawBits(),
        Value.num(@floatFromInt(lane)).rawBits(),
        Value.undef().rawBits(),
        Value.undef().rawBits(),
        Value.undef().rawBits(),
        Value.undef().rawBits(),
    };
    var scratch: [jit.numeric_scratch_capacity]u64 = undefined;
    for ([_]u64{ 1, 17, 1024 }) |checkpoint_distance| {
        var steps: u64 = 0;
        var checkpoint_calls: u32 = 0;
        var frame = jit.NativeFrame{
            .slots = &slots,
            .scratch = &scratch,
            .steps = &steps,
            .runtime_context = &checkpoint_calls,
            .checkpoint = Runtime.checkpoint,
            .remainder = Runtime.remainder,
            .steps_until_checkpoint = checkpoint_distance,
            .steps_until_budget = 1_000_000,
        };
        try std.testing.expectEqual(jit.ExitStatus.complete, compiled.run(&frame));
        try std.testing.expectEqual(@as(f64, @floatFromInt(expected)), Value.fromRawBits(frame.result_bits).asNum());
        try std.testing.expect(checkpoint_calls > 0);
    }
    try std.testing.expectEqual(@as(u64, 0b11), compiled.required_u32_slots);
}

test "compiler executes a numeric local loop across a checkpoint" {
    if (!jit.supported or builtin.cpu.arch != .aarch64) return error.SkipZigTest;
    const Parser = @import("../parser.zig").Parser;
    const Compiler = @import("../compiler.zig").Compiler;

    const Runtime = struct {
        fn checkpoint(frame: *jit.NativeFrame) callconv(.c) u32 {
            const calls: *u32 = @ptrCast(@alignCast(frame.runtime_context.?));
            calls.* += 1;
            return 0;
        }

        fn remainder(a: f64, b: f64) callconv(.c) f64 {
            return @rem(a, b);
        }
    };

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var parser = try Parser.init(allocator,
        \\function sum(n) {
        \\  var total = 0;
        \\  for (var i = 0; i < n; i = i + 1) total = total + i;
        \\  return total;
        \\}
    );
    const program = try parser.parseProgram();
    const root = try Compiler.compileProgram(allocator, program);
    const function_chunk = root.fns.items[0].chunk.?;
    var compiled = try compile(function_chunk);
    defer compiled.deinit();
    const native_bytes = compiled.memory.executableBytes();
    try std.testing.expectEqual(@as(u32, 0xa9bf_7bfd), std.mem.readInt(u32, native_bytes[0..4], .little));
    try std.testing.expectEqual(@as(u32, 0x9100_03fd), std.mem.readInt(u32, native_bytes[4..8], .little));
    try std.testing.expectEqual(@as(u32, 0xa8c1_7bfd), std.mem.readInt(u32, native_bytes[native_bytes.len - 8 ..][0..4], .little));
    try std.testing.expectEqual(@as(u32, 0xd65f_03c0), std.mem.readInt(u32, native_bytes[native_bytes.len - 4 ..][0..4], .little));
    const unwind = compiled.unwind.aarch64_frame_pointer;
    try std.testing.expectEqual(@as(u8, 8), unwind.saved_gpr_count);
    try std.testing.expectEqual(@as(u8, 8), unwind.saved_float_count);
    try std.testing.expectEqual(native_bytes.len - 8, unwind.epilogue_offset);

    var slots: [3]u64 = undefined;
    var scratch: [jit.numeric_scratch_capacity]u64 = undefined;
    var expected_steps: ?u64 = null;
    for (1..48) |checkpoint_distance| {
        slots = .{
            Value.num(10).rawBits(),
            Value.undef().rawBits(),
            Value.undef().rawBits(),
        };
        var steps: u64 = 0;
        var checkpoint_calls: u32 = 0;
        var frame = jit.NativeFrame{
            .slots = &slots,
            .scratch = &scratch,
            .steps = &steps,
            .runtime_context = &checkpoint_calls,
            .checkpoint = Runtime.checkpoint,
            .remainder = Runtime.remainder,
            .steps_until_checkpoint = checkpoint_distance,
            .steps_until_budget = 1_000_000,
        };
        try std.testing.expectEqual(jit.ExitStatus.complete, compiled.run(&frame));
        try std.testing.expectEqual(@as(f64, 45), Value.fromRawBits(frame.result_bits).asNum());
        try std.testing.expectEqual(@as(u32, 1), checkpoint_calls);
        if (expected_steps) |expected| try std.testing.expectEqual(expected, steps) else expected_steps = steps;
    }
    try std.testing.expect(expected_steps.? > 100);
    try std.testing.expect(compiled.manages_steps);
    try std.testing.expectEqual(@as(u32, 3), compiled.frame_slots);
    try std.testing.expectEqual(@as(u64, 1), compiled.required_numeric_slots);
}
