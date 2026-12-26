//! Random programs whose loops `number_loops.zig` takes, as JavaScript source.
//!
//! The tests in `vm.zig` run each of them as bytecode and as native code, with a
//! service point, a collection or an exit forced where the code can have one, and
//! compare the results and the number of steps. The programs use every operation
//! such a loop may contain on the values where ECMAScript arithmetic differs from
//! machine arithmetic: both zeros, NaN, infinities, fractions, and numbers around
//! the limits of 32 bits.

const std = @import("std");

const constants = [_][]const u8{
    "0", "-0", "1",           "-1",          "2",          "3",      "7",          "31",    "32",  "33",       "255",
    "0.5", "-1.5", "4095", "65535", "1000",       "1e10",   "2147483647", "2147483648", "-2147483648", "4294967295", "4294967296",
    "1e300", "nan", "infinite", "-infinite",   "5e-324",
};

/// Reading `NaN` and `Infinity` themselves is reading the global object.
const names = "const nan = 0 / 0, infinite = 1 / 0;\n";

/// A small integer more often than not: loops mostly compute with those.
const small = [_][]const u8{ "0", "1", "2", "3", "4", "5", "7", "8", "15", "16", "255" };

pub const arrays = [_][]const u8{ "i8", "u8", "i16", "u16", "i32", "u32", "f32", "f64" };
const array_length = 16;

pub const Generator = struct {
    out: std.ArrayListUnmanaged(u8) = .empty,
    arena: std.mem.Allocator,
    random: std.Random,
    /// Loop variables in scope, innermost last.
    loops: usize = 0,
    statements_left: usize = 14,

    const variables = 5;

    fn text(self: *Generator, comptime format: []const u8, arguments: anytype) std.mem.Allocator.Error!void {
        try self.out.print(self.arena, format, arguments);
    }

    fn pick(self: *Generator, options: []const []const u8) []const u8 {
        return options[self.random.uintLessThan(usize, options.len)];
    }

    fn leaf(self: *Generator) std.mem.Allocator.Error!void {
        switch (self.random.uintLessThan(u8, 10)) {
            0...3 => try self.text("v{d}", .{self.random.uintLessThan(usize, variables)}),
            4...6 => if (self.loops != 0)
                try self.text("k{d}", .{self.random.uintLessThan(usize, self.loops)})
            else
                try self.text("{s}", .{self.pick(&small)}),
            7, 8 => try self.text("{s}", .{self.pick(&small)}),
            else => try self.text("({s})", .{self.pick(&constants)}),
        }
    }

    fn expression(self: *Generator, depth: usize) std.mem.Allocator.Error!void {
        if (depth == 0) return self.leaf();
        switch (self.random.uintLessThan(u8, 20)) {
            0, 1 => try self.leaf(),
            2...10 => {
                const operators = [_][]const u8{ "+", "-", "*", "+", "-", "/", "%", "&", "|", "^", "<<", ">>", ">>>" };
                try self.text("(", .{});
                try self.expression(depth - 1);
                try self.text(" {s} ", .{self.pick(&operators)});
                try self.expression(depth - 1);
                try self.text(")", .{});
            },
            11, 12 => {
                try self.text("(", .{});
                try self.expression(depth - 1);
                try self.text(" | 0)", .{});
            },
            13, 14 => {
                const operators = [_][]const u8{ "-", "+", "~" };
                try self.text("({s}", .{self.pick(&operators)});
                try self.expression(depth - 1);
                try self.text(")", .{});
            },
            15 => {
                try self.text("(", .{});
                try self.condition(depth - 1);
                try self.text(" ? ", .{});
                try self.expression(depth - 1);
                try self.text(" : ", .{});
                try self.expression(depth - 1);
                try self.text(")", .{});
            },
            16 => {
                // The value of these is an operand, not a Boolean.
                try self.text("(", .{});
                try self.expression(depth - 1);
                try self.text(" {s} ", .{if (self.random.boolean()) "&&" else "||"});
                try self.expression(depth - 1);
                try self.text(")", .{});
            },
            else => try self.elementOf(depth - 1),
        }
    }

    fn elementOf(self: *Generator, depth: usize) std.mem.Allocator.Error!void {
        try self.text("{s}[", .{self.pick(&arrays)});
        if (self.random.uintLessThan(u8, 12) == 0) {
            // Often out of range or not an index at all.
            try self.expression(depth);
        } else {
            try self.expression(depth);
            try self.text(" & {d}", .{array_length - 1});
        }
        try self.text("]", .{});
    }

    fn condition(self: *Generator, depth: usize) std.mem.Allocator.Error!void {
        switch (self.random.uintLessThan(u8, 10)) {
            0 => {
                try self.text("!(", .{});
                try self.condition(if (depth == 0) 0 else depth - 1);
                try self.text(")", .{});
            },
            1 => try self.expression(depth),
            else => {
                const operators = [_][]const u8{ "<", "<=", ">", ">=", "==", "!=", "===", "!==" };
                try self.expression(depth);
                try self.text(" {s} ", .{self.pick(&operators)});
                try self.expression(depth);
            },
        }
    }

    fn statement(self: *Generator, nesting: usize) std.mem.Allocator.Error!void {
        if (self.statements_left == 0) return;
        self.statements_left -= 1;
        const variable = self.random.uintLessThan(usize, variables);
        switch (self.random.uintLessThan(u8, 20)) {
            0...6 => {
                try self.text("v{d} = ", .{variable});
                try self.expression(2);
                try self.text(";\n", .{});
            },
            7...9 => {
                // Keeps a variable an integer, as most loops do.
                try self.text("v{d} = (v{d} + ", .{ variable, variable });
                try self.expression(2);
                try self.text(") | 0;\n", .{});
            },
            10 => try self.text("v{d}{s};\n", .{ variable, if (self.random.boolean()) "++" else "--" }),
            11 => try self.text("v{d} = v{d}++ + 1;\n", .{ variable, self.random.uintLessThan(usize, variables) }),
            12...14 => {
                try self.elementOf(1);
                try self.text(" = ", .{});
                try self.expression(2);
                try self.text(";\n", .{});
            },
            15, 16 => {
                try self.text("if (", .{});
                try self.condition(1);
                try self.text(") {{\n", .{});
                try self.statement(nesting);
                try self.statement(nesting);
                if (self.random.boolean()) {
                    try self.text("}} else {{\n", .{});
                    try self.statement(nesting);
                }
                try self.text("}}\n", .{});
            },
            17 => {
                try self.text("if (", .{});
                try self.condition(1);
                try self.text(") {s};\n", .{if (self.random.uintLessThan(u8, 4) == 0) "break" else "continue"});
            },
            else => if (nesting > 0) try self.loop(nesting - 1, 3 + self.random.uintLessThan(usize, 9)),
        }
    }

    fn loop(self: *Generator, nesting: usize, count: usize) std.mem.Allocator.Error!void {
        const name = self.loops;
        self.loops += 1;
        defer self.loops -= 1;
        // `let` in a header would make a binding per iteration for closures, of
        // which there are none; `var` and `let` take the same paths otherwise.
        try self.text("for (let k{d} = {d}; k{d} < {d}; k{d}{s}) {{\n", .{
            name,                                    self.random.uintLessThan(usize, 3), name, count, name,
            if (self.random.boolean()) "++" else " += 1",
        });
        for (0..2 + self.random.uintLessThan(usize, 3)) |_| try self.statement(nesting);
        try self.text("}}\n", .{});
    }

    /// A function expression without parameters that returns a string with the
    /// final value of everything it changed.
    fn program(self: *Generator) std.mem.Allocator.Error!void {
        try self.text("(function () {{\n" ++ names, .{});
        for (arrays, [_][]const u8{ "Int8", "Uint8", "Int16", "Uint16", "Int32", "Uint32", "Float32", "Float64" }) |name, class|
            try self.text("const {s} = new {s}Array({d}); for (let j = 0; j < {d}; j++) {s}[j] = j * {s};\n", .{
                name, class, array_length, array_length, name, self.pick(&constants),
            });
        for (0..variables) |index|
            try self.text("let v{d} = {s};\n", .{ index, if (self.random.boolean()) self.pick(&small) else self.pick(&constants) });
        self.statements_left = 14;
        try self.loop(2, 80 + self.random.uintLessThan(usize, 60));
        if (self.random.boolean()) {
            self.statements_left = 8;
            try self.loop(1, 80 + self.random.uintLessThan(usize, 40));
        }
        // `join` does not show negative zero.
        try self.text("return [", .{});
        for (0..variables) |index| try self.text("v{d}, 1 / v{d}, ", .{ index, index });
        try self.text("0].join() + '/' + [", .{});
        for (arrays) |name| try self.text("{s}.join(), ", .{name});
        try self.text("''].join('/');\n}})()", .{});
    }
};

pub fn generate(arena: std.mem.Allocator, seed: u64) std.mem.Allocator.Error![]const u8 {
    var state = std.Random.DefaultPrng.init(seed);
    var generator: Generator = .{ .arena = arena, .random = state.random() };
    try generator.program();
    return generator.out.items;
}

test "number loop programs are the same for the same seed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings(try generate(arena.allocator(), 7), try generate(arena.allocator(), 7));
    try std.testing.expect(!std.mem.eql(u8, try generate(arena.allocator(), 7), try generate(arena.allocator(), 8)));
}
