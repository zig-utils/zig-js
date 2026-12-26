//! What the web platform's classes have in common in Bun (WebCore's generated
//! bindings): conversions, errors and the shapes of constructors, attributes
//! and operations.
const std = @import("std");
const value = @import("value.zig");
const interp = @import("interpreter.zig");
const gc_mod = @import("gc.zig");
const Shape = @import("shape.zig").Shape;

const Value = value.Value;
const Interpreter = interp.Interpreter;
const Environment = interp.Environment;
const EvalError = interp.EvalError;

/// A function's name in its source text, where that isn't its `name`.
pub const source_name_slot = "\x00SourceName";

pub fn argument(args: []const Value, index: usize) Value {
    return if (index < args.len) args[index] else Value.undef();
}

/// An object of the language: the engine keeps symbols and BigInts in one too.
pub fn isObject(v: Value) bool {
    return v.isObject() and !v.asObj().is_symbol and !v.asObj().is_bigint;
}

pub fn isNullish(v: Value) bool {
    return v.isUndefined() or v.isNull();
}

/// Keeps fresh objects alive that nothing refers to yet: an allocation can collect.
pub const Scope = struct {
    self: *Interpreter,
    mark: usize,

    pub fn enter(self: *Interpreter) Scope {
        return .{ .self = self, .mark = self.gc_temp_roots.items.len };
    }

    pub fn keep(scope: Scope, v: Value) EvalError!Value {
        _ = try scope.self.pushTempRoot(v);
        return v;
    }

    pub fn leave(scope: Scope) void {
        scope.self.restoreTempRoots(scope.mark);
    }
};

// ---- Conversions ----

/// `USVString`. `slot` is of an active operand frame, and holds the result.
pub fn toUsvString(self: *Interpreter, v: Value, slot: *Value) EvalError!void {
    if (v.isObject() and v.asObj().is_symbol)
        return self.throwError("TypeError", "Cannot convert a Symbol value to a string");
    slot.* = try self.toStringValue(v);
    var scratch = self.stringScratch();
    defer scratch.deinit();
    const text = try slot.asWtf8(scratch.allocator());
    // A surrogate that isn't part of a pair is ED A0..BF xx in WTF-8.
    if (std.mem.indexOfScalar(u8, text, 0xED) == null) return;
    const scalar = try interp.wtf8ToUtf8Bytes(scratch.allocator(), text);
    if (!std.mem.eql(u8, scalar, text)) slot.* = try Value.strAlloc(self.arena, scalar);
}

/// `unsigned short` and `unsigned long`: modulo their range.
pub fn toUnsigned(self: *Interpreter, comptime T: type, v: Value) EvalError!T {
    const number = try self.toNumberV(v);
    if (!std.math.isFinite(number)) return 0;
    const modulus: f64 = @floatFromInt(@as(u64, std.math.maxInt(T)) + 1);
    return @intFromFloat(@mod(@trunc(number), modulus));
}

/// `[EnforceRange] unsigned long long`.
pub fn toEnforcedU64(self: *Interpreter, v: Value) EvalError!u64 {
    const number = try self.toNumberV(v);
    const integer = @trunc(number);
    if (!(integer >= 0 and integer <= 9007199254740991)) {
        var scratch = self.stringScratch();
        defer scratch.deinit();
        return self.throwErrorFmt("TypeError", "Value {s} is outside the range [0, 9007199254740991]", .{try Value.num(number).toString(scratch.allocator())});
    }
    return @intFromFloat(integer);
}

/// `v[Symbol.iterator]`, read once.
pub fn iteratorMethod(self: *Interpreter, v: Value) EvalError!Value {
    return self.getProperty(v, self.wellKnownSymbolKey("iterator") orelse return Value.undef());
}

/// Calls `each(context, self, item)` for what `v` iterates over with `method`.
pub fn iterate(self: *Interpreter, v: Value, method: Value, context: anytype, comptime each: fn (@TypeOf(context), *Interpreter, Value) EvalError!void) EvalError!void {
    var frame: interp.OperandFrame(3) = .{};
    frame.enter(self);
    defer frame.leave(self);
    const iterator = try self.callValueWithThis(method, &.{}, v);
    if (!isObject(iterator)) return throwTypeError(self);
    frame.slot(0).* = iterator;
    const next = try self.getProperty(iterator, "next");
    frame.slot(1).* = next;
    while (true) {
        const step = try self.iterStepM(iterator, next);
        if (step.done) return;
        frame.slot(2).* = step.value;
        each(context, self, step.value) catch |err| {
            self.iteratorCloseKeepingThrow(iterator);
            return err;
        };
    }
}

/// `(sequence<sequence<string>> or record<string, string>)`, converted as a
/// whole before anything is done with it. `Text` is a converted string, and
/// `convertText(self, tmp, value)` makes one.
pub fn PairsInit(comptime Text: type, comptime convertText: fn (*Interpreter, std.mem.Allocator, Value) EvalError!Text) type {
    return struct {
        tmp: std.mem.Allocator,
        /// The texts of all entries, one after the other.
        texts: std.ArrayListUnmanaged(Text) = .empty,
        /// How many texts each entry has.
        lengths: std.ArrayListUnmanaged(usize) = .empty,

        const Init = @This();

        pub fn convert(init: *Init, self: *Interpreter, v: Value) EvalError!void {
            const method = try iteratorMethod(self, v);
            if (isNullish(method)) return init.convertRecord(self, v);
            if (!method.isCallable()) return self.throwError("TypeError", "Symbol.iterator property should be callable");
            try iterate(self, v, method, init, addSequence);
        }

        fn convertRecord(init: *Init, self: *Interpreter, v: Value) EvalError!void {
            var keys = try self.objectOwnKeysList(v.asObj());
            defer keys.deinit();
            for (keys.items) |key| {
                if (!try self.propertyIsEnumerableResult(v.asObj(), key)) continue;
                const name = try convertText(self, init.tmp, try self.toStringValue(try self.keyToValue(key)));
                const text = try convertText(self, init.tmp, try self.getProperty(v, key));
                if (Text == []const u8 and init.replace(name, text)) continue;
                try init.texts.appendSlice(init.tmp, &.{ name, text });
                try init.lengths.append(init.tmp, 2);
            }
        }

        /// Names that differ in lone surrogates only are the same USVString:
        /// the last one's value is used, in the place of the first.
        fn replace(init: *Init, name: []const u8, text: []const u8) bool {
            if (std.mem.indexOf(u8, name, "\u{FFFD}") == null) return false;
            var index: usize = 0;
            while (index < init.texts.items.len) : (index += 2) {
                if (!std.mem.eql(u8, init.texts.items[index], name)) continue;
                init.texts.items[index + 1] = text;
                return true;
            }
            return false;
        }

        fn addSequence(init: *Init, self: *Interpreter, item: Value) EvalError!void {
            if (!isObject(item)) return throwNodeError(self, "TypeError", "ERR_INVALID_ARG_TYPE", "Value is not a sequence");
            const method = try iteratorMethod(self, item);
            if (!method.isCallable()) return throwTypeError(self);
            const before = init.texts.items.len;
            try iterate(self, item, method, init, addText);
            try init.lengths.append(init.tmp, init.texts.items.len - before);
        }

        fn addText(init: *Init, self: *Interpreter, item: Value) EvalError!void {
            try init.texts.append(init.tmp, try convertText(self, init.tmp, item));
        }
    };
}

// ---- Errors ----

/// What a conversion throws when nothing better is known.
pub fn throwTypeError(self: *Interpreter) EvalError {
    return self.throwError("TypeError", "Type error");
}

/// An error of `$ERR_…`: `name`, `code` and `toString` are its prototype's.
pub fn throwNodeError(self: *Interpreter, base: []const u8, code: []const u8, message: []const u8) EvalError {
    self.exception = try self.makeErrorWithProto(base, message, try nodeErrorPrototype(self, base, code));
    try self.notifyDebuggerException(false);
    return error.Throw;
}

pub fn throwNodeErrorFmt(self: *Interpreter, base: []const u8, code: []const u8, comptime format: []const u8, args: anytype) EvalError {
    var scratch = self.stringScratch();
    defer scratch.deinit();
    return throwNodeError(self, base, code, try std.fmt.allocPrint(scratch.allocator(), format, args));
}

fn nodeErrorPrototype(self: *Interpreter, base: []const u8, code: []const u8) EvalError!*value.Object {
    var buffer: [128]u8 = undefined;
    const slot = std.fmt.bufPrint(&buffer, "\x00NodeError.{s}.{s}", .{ base, code }) catch return error.OutOfMemory;
    const root = interp.rootEnv(self.env);
    if (root.get(slot)) |found| if (found.isObject()) return found.asObj();
    const a = self.arena;
    const scope = Scope.enter(self);
    defer scope.leave();
    const proto = try gc_mod.allocObj(a);
    _ = try scope.keep(Value.obj(proto));
    proto.* = .{ .proto = self.env.errorIntrinsic(base, true) orelse self.env.errorIntrinsic("Error", true) };
    try proto.setOwn(a, self.root_shape, "name", try Value.strAlloc(a, base));
    try proto.setOwn(a, self.root_shape, "code", try Value.strAlloc(a, code));
    try interp.setNative(a, self.root_shape, proto, "toString", 0, nodeErrorToStringFn);
    try proto.setAttr(a, "toString", .{ .writable = true, .enumerable = true, .configurable = true });
    try root.put(slot, Value.obj(proto));
    return proto;
}

fn nodeErrorToStringFn(ctx: *anyopaque, this: Value, args: []const Value) value.HostError!Value {
    _ = args;
    const self: *Interpreter = @ptrCast(@alignCast(ctx));
    var scratch = self.stringScratch();
    defer scratch.deinit();
    const tmp = scratch.allocator();
    var frame: interp.OperandFrame(3) = .{};
    frame.enter(self);
    defer frame.leave(self);
    var parts: [3][]const u8 = undefined;
    for ([_][]const u8{ "name", "code", "message" }, 0..) |name, i| {
        frame.slot(i).* = try self.toStringValue(try self.getProperty(this, name));
        parts[i] = try tmp.dupe(u8, try frame.slot(i).asWtf8(tmp));
    }
    return Value.strAlloc(self.arena, try std.fmt.allocPrint(tmp, "{s} [{s}]: {s}", .{ parts[0], parts[1], parts[2] }));
}

pub fn requireArguments(self: *Interpreter, args: []const Value, count: usize) EvalError!void {
    if (args.len >= count) return;
    const err = try self.makeError("TypeError", "Not enough arguments");
    self.exception = err;
    try err.asObj().setOwn(self.arena, self.root_shape, "code", Value.staticStr("ERR_MISSING_ARGS"));
    try self.notifyDebuggerException(false);
    return error.Throw;
}

/// A constructor that is called without `new`.
pub fn requireNew(self: *Interpreter, comptime name: []const u8) EvalError!void {
    if (self.new_target.isUndefined())
        return throwNodeError(self, "TypeError", "ERR_ILLEGAL_CONSTRUCTOR", "Use `new " ++ name ++ "(...)` instead of `" ++ name ++ "(...)`");
}

/// An operation of `interface` called on something else.
pub fn throwInvalidThis(self: *Interpreter, comptime interface: []const u8, comptime name: []const u8) EvalError {
    return throwNodeError(self, "TypeError", "ERR_INVALID_THIS", "Can only call " ++ interface ++ "." ++ name ++ " on instances of " ++ interface);
}

/// An attribute of `interface` used on something else.
pub fn throwInvalidAttributeThis(self: *Interpreter, comptime interface: []const u8, comptime name: []const u8, comptime kind: enum { getter, setter }) EvalError {
    return self.throwError("TypeError", "The " ++ interface ++ "." ++ name ++ " " ++ @tagName(kind) ++ " can only be used on instances of " ++ interface);
}

/// `v` as in "Received type number (5)" (`determineSpecificType` of ErrorCode.cpp).
pub fn describe(self: *Interpreter, tmp: std.mem.Allocator, v: Value) EvalError![]const u8 {
    if (v.isNull()) return "null";
    if (v.isUndefined()) return "undefined";
    if (v.isNumber()) return std.fmt.allocPrint(tmp, "type number ({s})", .{try v.toString(tmp)});
    if (v.isBoolean()) return if (v.toBoolean()) "type boolean (true)" else "type boolean (false)";
    if (v.isString()) {
        const text = try v.asWtf8(tmp);
        const long = utf16Length(text) > 28;
        const shown = if (long) utf16Prefix(text, 25) else text;
        const dots: []const u8 = if (long) "..." else "";
        if (std.mem.indexOfScalar(u8, text, '\'') == null)
            return std.fmt.allocPrint(tmp, "type string ('{s}{s}')", .{ shown, dots });
        return std.fmt.allocPrint(tmp, "type string (\"{s}{s}\")", .{ try std.mem.replaceOwned(u8, tmp, shown, "\"", "\\\""), dots });
    }
    const o = v.asObj();
    if (o.is_bigint) return std.fmt.allocPrint(tmp, "type bigint ({s}n)", .{try v.toString(tmp)});
    if (o.is_symbol) return std.fmt.allocPrint(tmp, "type symbol ({s})", .{try symbolText(tmp, o)});
    if (o.isCallableObject()) {
        const name = o.getOwn("name") orelse Value.undef();
        return std.fmt.allocPrint(tmp, "function {s}", .{if (name.isString()) try name.asWtf8(tmp) else ""});
    }
    const constructor = try self.getProperty(v, "constructor");
    if (constructor.toBoolean() and constructor.isObject()) {
        var frame: interp.OperandFrame(1) = .{};
        frame.enter(self);
        defer frame.leave(self);
        frame.slot(0).* = try self.toStringValue(try self.getProperty(constructor, "name"));
        return std.fmt.allocPrint(tmp, "an instance of {s}", .{try frame.slot(0).asWtf8(tmp)});
    }
    return "[Object: null prototype] {}";
}

/// `Symbol(description)`.
pub fn symbolText(tmp: std.mem.Allocator, symbol: *value.Object) EvalError![]const u8 {
    return std.fmt.allocPrint(tmp, "Symbol({s})", .{symbol.symbolDescription() orelse ""});
}

fn utf16Length(text: []const u8) usize {
    var length: usize = 0;
    for (text) |byte| {
        if (byte & 0xC0 != 0x80) length += if (byte >= 0xF0) 2 else 1;
    }
    return length;
}

fn utf16Prefix(text: []const u8, units: usize) []const u8 {
    var seen: usize = 0;
    for (text, 0..) |byte, i| {
        if (byte & 0xC0 == 0x80) continue;
        if (seen >= units) return text[0..i];
        seen += if (byte >= 0xF0) 2 else 1;
    }
    return text;
}

// ---- Classes ----

/// The property key of `Symbol.<name>`.
pub fn wellKnownKey(env: *Environment, name: []const u8) ?[]const u8 {
    const symbol = env.get("Symbol") orelse return null;
    const key = symbol.asObj().getOwn(name) orelse return null;
    return key.asObj().symbolKey();
}

/// Builds the constructor and the prototype of one interface.
pub const Class = struct {
    a: std.mem.Allocator,
    shape: *Shape,
    env: *Environment,
    constructor: *value.Object,
    prototype: *value.Object,

    pub const Options = struct {
        length: usize = 0,
        /// The interface it inherits from.
        base: ?Class = null,
        /// The caller adds the prototype's `constructor` itself, behind the members.
        constructor_last: bool = false,
    };

    /// The prototype is bound to `\x00web.<name>` as well, which a program cannot replace.
    pub fn define(env: *Environment, shape: *Shape, object_proto: *value.Object, comptime name: []const u8, native: value.NativeFn, options: Options) EvalError!Class {
        const a = env.arena;
        const prototype = try gc_mod.allocObj(a);
        prototype.* = .{ .proto = if (options.base) |base| base.prototype else object_proto };
        const constructor = try gc_mod.allocObj(a);
        constructor.* = .{ .native = native, .native_ctor = true };
        if (options.base) |base| constructor.proto = base.constructor;
        try interp.installNativeProps(a, shape, constructor, name, options.length);
        try constructor.setOwnWithAttr(a, shape, "prototype", Value.obj(prototype), .{ .writable = false, .enumerable = false, .configurable = false });
        if (!options.constructor_last) try interp.setConstructor(a, shape, prototype, constructor);
        try env.put("\x00web." ++ name, Value.obj(prototype));
        try env.put(name, Value.obj(constructor));
        return .{ .a = a, .shape = shape, .env = env, .constructor = constructor, .prototype = prototype };
    }

    pub fn attribute(class: Class, comptime name: []const u8, getter: value.NativeFn, setter: ?value.NativeFn) EvalError!void {
        const get = try accessorFunction(class.a, class.shape, "get " ++ name, name, 0, getter);
        const set: ?Value = if (setter) |native| Value.obj(try accessorFunction(class.a, class.shape, "set " ++ name, name, 1, native)) else null;
        try class.prototype.setAccessor(class.a, name, Value.obj(get), set);
        try class.prototype.setAttr(class.a, name, .{ .enumerable = true, .configurable = true });
    }

    pub fn operation(class: Class, comptime name: []const u8, length: usize, native: value.NativeFn) EvalError!void {
        try interp.setWebMethod(class.a, class.shape, class.prototype, name, length, native);
    }

    pub fn static(class: Class, comptime name: []const u8, length: usize, native: value.NativeFn) EvalError!void {
        try interp.setWebMethod(class.a, class.shape, class.constructor, name, length, native);
    }

    pub fn constant(class: Class, comptime name: []const u8, number: f64) EvalError!void {
        for ([_]*value.Object{ class.constructor, class.prototype }) |o|
            try o.setOwnWithAttr(class.a, class.shape, name, Value.num(number), .{ .writable = false, .enumerable = true, .configurable = false });
    }

    fn wellKnown(class: Class, name: []const u8) ?[]const u8 {
        return wellKnownKey(class.env, name);
    }

    /// The last property of a prototype.
    pub fn tag(class: Class, comptime name: []const u8) EvalError!void {
        const key = class.wellKnown("toStringTag") orelse return;
        try class.prototype.setOwnWithAttr(class.a, class.shape, key, Value.staticStr(name), .{ .writable = false, .enumerable = false, .configurable = true });
    }
};

pub fn accessorFunction(a: std.mem.Allocator, shape: *Shape, comptime name: []const u8, comptime source_name: []const u8, length: usize, native: value.NativeFn) EvalError!*value.Object {
    const function = try gc_mod.allocObj(a);
    function.* = .{ .native = native };
    try interp.installNativeProps(a, shape, function, name, length);
    try function.setOwn(a, shape, source_name_slot, Value.staticStr(source_name));
    return function;
}

/// The iterators and `forEach` of an interface that is a list of pairs
/// (JSDOMIterator.h). `Source.pair(self, iterator, target, index, out)` puts
/// the key and the value at `index.*` in `out`, or returns false behind the end.
/// It moves the index when what the iterator has passed is no longer there.
pub fn PairIterator(comptime interface: []const u8, comptime Source: type) type {
    return struct {
        /// What is iterated over; undefined once it's done.
        const target_slot = "\x00It" ++ interface;
        const index_slot = "\x00Iindex";
        const kind_slot = "\x00Ikind";

        const Kind = enum(u8) { entries, keys, values };

        fn create(scope: Scope, target: Value, kind: Kind) EvalError!*value.Object {
            const self = scope.self;
            const iterator = try allocate(scope, interface ++ " Iterator");
            try iterator.setOwn(self.arena, self.root_shape, target_slot, target);
            try iterator.setOwn(self.arena, self.root_shape, index_slot, Value.num(0));
            try iterator.setOwn(self.arena, self.root_shape, kind_slot, Value.num(@floatFromInt(@backingInt(kind))));
            return iterator;
        }

        fn advance(self: *Interpreter, iterator: *value.Object, out: *[2]Value) EvalError!bool {
            const target = iterator.getOwn(target_slot).?;
            if (target.isUndefined()) return false;
            var index: usize = @intFromFloat(iterator.getOwn(index_slot).?.asNum());
            if (try Source.pair(self, iterator, target.asObj(), &index, out)) {
                try iterator.setOwn(self.arena, self.root_shape, index_slot, Value.num(@floatFromInt(index + 1)));
                return true;
            }
            try iterator.setOwn(self.arena, self.root_shape, target_slot, Value.undef());
            return false;
        }

        fn nextFn(ctx: *anyopaque, this: Value, args: []const Value) value.HostError!Value {
            _ = args;
            const self: *Interpreter = @ptrCast(@alignCast(ctx));
            if (!this.isObject() or this.asObj().getOwn(target_slot) == null)
                return throwNodeError(self, "TypeError", "ERR_INVALID_THIS", "Cannot call next() on a non-Iterator object");
            const iterator = this.asObj();
            const scope = Scope.enter(self);
            defer scope.leave();
            var frame: interp.OperandFrame(2) = .{};
            frame.enter(self);
            defer frame.leave(self);
            if (!try advance(self, iterator, &frame.values)) return self.iterResultObj(Value.undef(), true);
            const kind: Kind = @fromBackingInt(@intCast(@as(u8, @intFromFloat(iterator.getOwn(kind_slot).?.asNum()))));
            return self.iterResultObj(switch (kind) {
                .keys => frame.values[0],
                .values => frame.values[1],
                .entries => entry: {
                    const pair = try scope.keep(try self.newArray());
                    for (frame.values) |item| try pair.asObj().appendElement(self.arena, item);
                    break :entry pair;
                },
            }, false);
        }

        fn iteratorOperation(comptime kind: Kind) value.NativeFn {
            return struct {
                fn call(ctx: *anyopaque, this: Value, args: []const Value) value.HostError!Value {
                    _ = args;
                    const self: *Interpreter = @ptrCast(@alignCast(ctx));
                    if (!Source.is(this)) return throwInvalidThis(self, interface, @tagName(kind));
                    const scope = Scope.enter(self);
                    defer scope.leave();
                    return Value.obj(try create(scope, this, kind));
                }
            }.call;
        }

        fn forEachFn(ctx: *anyopaque, this: Value, args: []const Value) value.HostError!Value {
            const self: *Interpreter = @ptrCast(@alignCast(ctx));
            if (!Source.is(this)) return throwInvalidThis(self, interface, "forEach");
            const callback = argument(args, 0);
            if (!callback.isCallable())
                return throwNodeError(self, "TypeError", "ERR_INVALID_ARG_TYPE", "Cannot call callback on a non-function");
            const scope = Scope.enter(self);
            defer scope.leave();
            var frame: interp.OperandFrame(2) = .{};
            frame.enter(self);
            defer frame.leave(self);
            const iterator = try create(scope, this, .entries);
            while (try advance(self, iterator, &frame.values))
                _ = try self.callValueWithThis(callback, &.{ frame.values[1], frame.values[0], this }, argument(args, 1));
            return Value.undef();
        }

        /// `entries`, `keys`, `values` and `forEach`.
        pub fn operations(class: Class) EvalError!void {
            inline for (comptime std.enums.values(Kind)) |kind| try class.operation(@tagName(kind), 0, iteratorOperation(kind));
            try class.operation("forEach", 1, forEachFn);
        }

        /// `[Symbol.iterator]`, which is `entries`, and the iterators' prototype.
        pub fn finish(class: Class) EvalError!void {
            const a = class.a;
            if (class.wellKnown("iterator")) |key|
                try class.prototype.setOwnWithAttr(a, class.shape, key, class.prototype.getOwn("entries").?, .{ .writable = true, .enumerable = false, .configurable = true });
            const prototype = try gc_mod.allocObj(a);
            const parent = class.env.get("\x00IterProto").?;
            prototype.* = .{ .proto = parent.asObj() };
            try class.env.put("\x00web." ++ interface ++ " Iterator", Value.obj(prototype));
            try interp.setWebMethod(a, class.shape, prototype, "next", 0, nextFn);
            if (class.wellKnown("toStringTag")) |key|
                try prototype.setOwnWithAttr(a, class.shape, key, Value.staticStr(interface ++ " Iterator"), .{ .writable = false, .enumerable = false, .configurable = true });
        }
    };
}

/// The object that `toJSON` makes of an array of `[name, value]` arrays: one
/// property for each name; one that comes more than once has an array.
pub fn pairsToObject(self: *Interpreter, comptime interface: []const u8, pairs: *value.Object) EvalError!Value {
    const scope = Scope.enter(self);
    defer scope.leave();
    const object = (try scope.keep(try self.newObject())).asObj();
    if (wellKnownKey(self.env, "toStringTag")) |key|
        try object.setOwnWithAttr(self.arena, self.root_shape, key, Value.staticStr(interface), .{ .writable = false, .enumerable = false, .configurable = true });
    for (0..pairs.arrayLength()) |index| {
        const pair = pairs.elementAt(index).?.asObj();
        const name = try self.keyOf(pair.elementAt(0).?);
        const item = pair.elementAt(1).?;
        const before = object.getOwn(name) orelse {
            try object.setOwn(self.arena, self.root_shape, name, item);
            continue;
        };
        if (before.isObject() and before.asObj().is_array) {
            try before.asObj().appendElement(self.arena, item);
            continue;
        }
        const list = try scope.keep(try self.newArray());
        try list.asObj().appendElement(self.arena, before);
        try list.asObj().appendElement(self.arena, item);
        try object.setOwn(self.arena, self.root_shape, name, list);
    }
    return Value.obj(object);
}

/// The prototype of an interface, whatever a program did to its global.
pub fn prototypeOf(self: *Interpreter, comptime name: []const u8) ?*value.Object {
    const found = self.env.get("\x00web." ++ name) orelse return null;
    return if (found.isObject()) found.asObj() else null;
}

/// An empty instance of an interface, which the caller's `scope` keeps.
pub fn allocate(scope: Scope, comptime name: []const u8) EvalError!*value.Object {
    const self = scope.self;
    const o = try gc_mod.allocObj(self.arena);
    o.* = .{};
    _ = try scope.keep(Value.obj(o));
    if (prototypeOf(self, name)) |proto| o.setProtoAtomic(proto);
    return o;
}

/// Runs `source`, which calls `out(...values)` for each line, with a collected
/// heap. `thrown(f)` describes what `f` throws. The expected lines are Bun's.
pub fn expectScript(source: []const u8, expected: []const u8) !void {
    const prelude =
        \\var lines = [], out = (...values) => lines.push(values.map(String).join(" "));
        \\var thrown = f => { try { f(); return "none"; } catch (e) { return [e.name, e.code, e.message].join("|"); } };
        \\
    ;
    const context = try @import("context.zig").Context.createWith(std.testing.allocator, .{ .enable_gc = true });
    defer context.destroy();
    const script = try std.mem.concat(std.testing.allocator, u8, &.{ prelude, source, "\nlines.join('\\n')" });
    defer std.testing.allocator.free(script);
    try std.testing.expectEqualStrings(expected, (try context.evaluate(script)).asStr());
}
