//! `URL` and `URLSearchParams` as in Bun (JSDOMURL.cpp, DOMURL.cpp,
//! JSURLSearchParams.cpp, URLSearchParams.cpp). The parser is `whatwg_url.zig`.
//!
//! A URL keeps its serialization in one hidden slot and the offsets of its
//! components, packed, in four more. The pairs of a URLSearchParams are
//! `[name, value]` arrays in one hidden array.
const std = @import("std");
const value = @import("value.zig");
const interp = @import("interpreter.zig");
const webidl = @import("webidl.zig");
const whatwg_url = @import("whatwg_url.zig");
const Shape = @import("shape.zig").Shape;

const Value = value.Value;
const Interpreter = interp.Interpreter;
const Environment = interp.Environment;
const EvalError = interp.EvalError;
const HostError = value.HostError;
const Scope = webidl.Scope;
const Frame = interp.OperandFrame(2);
const Url = whatwg_url.Url;
const Component = whatwg_url.Component;
const argument = webidl.argument;

const href_slot = "\x00Uhref";
const offset_slots = [_][]const u8{ "\x00Uo0", "\x00Uo1", "\x00Uo2", "\x00Uo3" };
/// A URL's `searchParams`, once it was asked for.
const params_slot = "\x00Usp";
/// Whether `searchParams` has changed since the URL was stored.
const dirty_slot = "\x00Udirty";

const pairs_slot = "\x00usp";
/// The URL that a URLSearchParams belongs to.
const url_slot = "\x00Uspurl";

/// A program can neither read nor copy a private brand.
const url_brand = "\x00BuiltinURLReceiver";

pub fn isUrlObject(v: Value) bool {
    return v.isObject() and v.asObj().hasPrivateBrand(url_brand);
}

fn isParams(v: Value) bool {
    return v.isObject() and v.asObj().getOwn(pairs_slot) != null;
}

// ---- URL ----

fn store(self: *Interpreter, o: *value.Object, url: Url) EvalError!void {
    try o.setOwn(self.arena, self.root_shape, href_slot, try Value.strAlloc(self.arena, url.href));
    const packed_offsets = url.packOffsets();
    for (offset_slots, 0..) |slot, i|
        try o.setOwn(self.arena, self.root_shape, slot, if (packed_offsets) |numbers| Value.num(numbers[i]) else Value.nul());
}

/// The URL that `o`, a URL object, stands for. The bytes are the allocator's,
/// so nothing that runs or collects afterwards can move them.
pub fn urlLoadIn(allocator: std.mem.Allocator, o: *value.Object) error{OutOfMemory}!Url {
    const slot = o.getOwn(href_slot) orelse return .{};
    const href = try allocator.dupe(u8, slot.asStr());
    var numbers: [offset_slots.len]f64 = undefined;
    const url = for (offset_slots, 0..) |name, i| {
        const number = o.getOwn(name) orelse Value.nul();
        // Too long for packed offsets.
        if (!number.isNumber()) break (try whatwg_url.parse(allocator, href, null)) orelse return .{};
        numbers[i] = number.asNum();
    } else Url.unpackOffsets(href, numbers);

    // `searchParams` has changed since: its text is the query.
    const params = changedParams(o) orelse return url;
    return (try whatwg_url.withQuery(allocator, url, try serialize(allocator, params))) orelse url;
}

fn changedParams(o: *value.Object) ?*value.Object {
    const dirty = o.getOwn(dirty_slot) orelse return null;
    if (!dirty.toBoolean()) return null;
    return o.getOwn(params_slot).?.asObj();
}

/// `urlLoadIn`, and store what `searchParams` changed.
fn current(self: *Interpreter, allocator: std.mem.Allocator, o: *value.Object) EvalError!Url {
    const url = try urlLoadIn(allocator, o);
    if (changedParams(o) != null) {
        try store(self, o, url);
        try o.setOwn(self.arena, self.root_shape, dirty_slot, Value.boolVal(false));
    }
    return url;
}

/// `input` and `base` are strings that a frame holds.
fn throwInvalidUrl(self: *Interpreter, input: Value, base: Value) EvalError {
    self.exception = try self.makeError("TypeError", "Invalid URL");
    const o = self.exception.asObj();
    try o.setOwn(self.arena, self.root_shape, "code", Value.staticStr("ERR_INVALID_URL"));
    try o.setOwn(self.arena, self.root_shape, "input", input);
    if (!base.isUndefined()) try o.setOwn(self.arena, self.root_shape, "base", base);
    try self.notifyDebuggerException(false);
    return error.Throw;
}

fn createUrl(self: *Interpreter, url: Url) EvalError!Value {
    const scope = Scope.enter(self);
    defer scope.leave();
    const o = try webidl.allocate(scope, "URL");
    try o.addPrivateBrand(self.arena, url_brand);
    try store(self, o, url);
    return Value.obj(o);
}

/// Converts and parses `(url, base)`; null when either isn't valid.
/// `frame` keeps the two strings.
fn parseArguments(self: *Interpreter, allocator: std.mem.Allocator, args: []const Value, frame: *Frame) EvalError!?Url {
    try webidl.requireArguments(self, args, 1);
    try webidl.toUsvString(self, args[0], frame.slot(0));
    const has_base = !argument(args, 1).isUndefined();
    if (has_base) try webidl.toUsvString(self, args[1], frame.slot(1));
    const base: ?Url = if (!has_base) null else (try whatwg_url.parse(allocator, try frame.slot(1).asWtf8(allocator), null)) orelse return null;
    return whatwg_url.parse(allocator, try frame.slot(0).asWtf8(allocator), base);
}

fn urlConstructorFn(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    const self: *Interpreter = @ptrCast(@alignCast(ctx));
    try webidl.requireNew(self, "URL");
    var frame: Frame = .{};
    frame.enter(self);
    defer frame.leave(self);
    var scratch = self.stringScratch();
    defer scratch.deinit();
    const url = (try parseArguments(self, scratch.allocator(), args, &frame)) orelse {
        // `new.target.prototype` is read before the constructor steps, and that may throw.
        _ = try interp.forNewTarget(self, try self.newObject());
        return throwInvalidUrl(self, frame.values[0], frame.values[1]);
    };
    return interp.forNewTarget(self, try createUrl(self, url));
}

/// `URL.canParse` and `URL.parse`.
fn urlStatic(comptime which: enum { can_parse, parse }) value.NativeFn {
    return struct {
        fn call(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
            _ = this;
            const self: *Interpreter = @ptrCast(@alignCast(ctx));
            var frame: Frame = .{};
            frame.enter(self);
            defer frame.leave(self);
            var scratch = self.stringScratch();
            defer scratch.deinit();
            const url = try parseArguments(self, scratch.allocator(), args, &frame);
            if (which == .can_parse) return Value.boolVal(url != null);
            return if (url) |parsed| createUrl(self, parsed) else Value.nul();
        }
    }.call;
}

/// `WebCore::DOMURL::create(str, "")` (BunString.cpp): the object of
/// `new URL(input)`, or its TypeError.
pub fn urlCreateDomUrlObject(self: *Interpreter, input: []const u8) EvalError!Value {
    var scratch = self.stringScratch();
    defer scratch.deinit();
    if (try whatwg_url.parse(scratch.allocator(), input, null)) |url| return createUrl(self, url);
    var frame: Frame = .{};
    frame.enter(self);
    defer frame.leave(self);
    frame.slot(0).* = try Value.strAlloc(self.arena, input);
    return throwInvalidUrl(self, frame.values[0], Value.undef());
}

fn componentGetter(comptime component: Component) value.NativeFn {
    return struct {
        fn call(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
            _ = args;
            const self: *Interpreter = @ptrCast(@alignCast(ctx));
            if (!isUrlObject(this)) return webidl.throwInvalidAttributeThis(self, "URL", @tagName(component), .getter);
            var scratch = self.stringScratch();
            defer scratch.deinit();
            const url = try current(self, scratch.allocator(), this.asObj());
            return Value.strAlloc(self.arena, switch (component) {
                .href => url.href,
                .protocol => url.href[0 .. url.scheme_end + 1],
                .username => url.username(),
                .password => url.password(),
                .host => url.hostAndPort(),
                .hostname => url.host(),
                .port => url.port(),
                .pathname => url.path(),
                .search => url.search(),
                .hash => url.hash(),
            });
        }
    }.call;
}

fn componentSetter(comptime component: Component) value.NativeFn {
    return struct {
        fn call(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
            const self: *Interpreter = @ptrCast(@alignCast(ctx));
            if (!isUrlObject(this)) return webidl.throwInvalidAttributeThis(self, "URL", @tagName(component), .setter);
            const o = this.asObj();
            var frame: Frame = .{};
            frame.enter(self);
            defer frame.leave(self);
            try webidl.toUsvString(self, argument(args, 0), frame.slot(0));
            var scratch = self.stringScratch();
            defer scratch.deinit();
            const tmp = scratch.allocator();
            const text = try frame.slot(0).asWtf8(tmp);
            const before: Url = if (component == .href) .{} else try current(self, tmp, o);
            const url = (try whatwg_url.assign(tmp, before, component, text)) orelse {
                if (component == .href) return throwInvalidUrl(self, frame.values[0], Value.undef());
                return Value.undef();
            };
            try store(self, o, url);
            // `searchParams` stays the same object, with the new query.
            const params = o.getOwn(params_slot) orelse return Value.undef();
            try o.setOwn(self.arena, self.root_shape, dirty_slot, Value.boolVal(false));
            frame.slot(1).* = try self.newArray();
            try parsePairs(self, frame.values[1].asObj(), url.query() orelse "");
            try params.asObj().setOwn(self.arena, self.root_shape, pairs_slot, frame.values[1]);
            return Value.undef();
        }
    }.call;
}

fn originGet(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = args;
    const self: *Interpreter = @ptrCast(@alignCast(ctx));
    if (!isUrlObject(this)) return webidl.throwInvalidAttributeThis(self, "URL", "origin", .getter);
    var scratch = self.stringScratch();
    defer scratch.deinit();
    const tmp = scratch.allocator();
    return Value.strAlloc(self.arena, try (try current(self, tmp, this.asObj())).origin(tmp));
}

/// The one URLSearchParams of a URL, which is made when first asked for.
fn searchParamsGet(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = args;
    const self: *Interpreter = @ptrCast(@alignCast(ctx));
    if (!isUrlObject(this)) return webidl.throwInvalidAttributeThis(self, "URL", "searchParams", .getter);
    const o = this.asObj();
    if (o.getOwn(params_slot)) |params| return params;
    var scratch = self.stringScratch();
    defer scratch.deinit();
    const url = try current(self, scratch.allocator(), o);
    const scope = Scope.enter(self);
    defer scope.leave();
    const params = try createParams(scope);
    try parsePairs(self, pairsOf(params), url.query() orelse "");
    try params.asObj().setOwn(self.arena, self.root_shape, url_slot, this);
    try o.setOwn(self.arena, self.root_shape, params_slot, params);
    return params;
}

fn hrefOperation(comptime name: []const u8) value.NativeFn {
    return struct {
        fn call(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
            _ = args;
            const self: *Interpreter = @ptrCast(@alignCast(ctx));
            if (!isUrlObject(this)) return webidl.throwInvalidThis(self, "URL", name);
            var scratch = self.stringScratch();
            defer scratch.deinit();
            return Value.strAlloc(self.arena, (try current(self, scratch.allocator(), this.asObj())).href);
        }
    }.call;
}

// ---- URLSearchParams ----

fn pairsOf(params: Value) *value.Object {
    return params.asObj().getOwn(pairs_slot).?.asObj();
}

fn createParams(scope: Scope) EvalError!Value {
    const self = scope.self;
    const params = try webidl.allocate(scope, "URLSearchParams");
    const pairs = try scope.keep(try self.newArray());
    try params.setOwn(self.arena, self.root_shape, pairs_slot, pairs);
    return Value.obj(params);
}

fn push(self: *Interpreter, pairs: *value.Object, name: Value, text: Value) EvalError!void {
    const scope = Scope.enter(self);
    defer scope.leave();
    const pair = try scope.keep(try self.newArray());
    try pair.asObj().appendElement(self.arena, name);
    try pair.asObj().appendElement(self.arena, text);
    try pairs.appendElement(self.arena, pair);
}

fn pushText(self: *Interpreter, pairs: *value.Object, name: []const u8, text: []const u8) EvalError!void {
    var frame: Frame = .{};
    frame.enter(self);
    defer frame.leave(self);
    frame.slot(0).* = try Value.strAlloc(self.arena, name);
    frame.slot(1).* = try Value.strAlloc(self.arena, text);
    try push(self, pairs, frame.values[0], frame.values[1]);
}

/// The application/x-www-form-urlencoded parser.
fn parsePairs(self: *Interpreter, pairs: *value.Object, input: []const u8) EvalError!void {
    var sequences = std.mem.splitScalar(u8, input, '&');
    while (sequences.next()) |sequence| {
        if (sequence.len == 0) continue;
        var scratch = self.stringScratch();
        defer scratch.deinit();
        const tmp = scratch.allocator();
        const equals = std.mem.indexOfScalar(u8, sequence, '=') orelse sequence.len;
        try pushText(
            self,
            pairs,
            try interp.formUrlDecodeIn(tmp, sequence[0..equals]),
            try interp.formUrlDecodeIn(tmp, sequence[@min(equals + 1, sequence.len)..]),
        );
    }
}

fn withoutQuestionMark(search: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, search, "?")) search[1..] else search;
}

fn pairText(allocator: std.mem.Allocator, pair: Value, index: usize) error{OutOfMemory}![]const u8 {
    return pair.asObj().elementAt(index).?.asWtf8(allocator);
}

fn serialize(allocator: std.mem.Allocator, params: *value.Object) error{OutOfMemory}![]const u8 {
    const pairs = pairsOf(Value.obj(params));
    var out: std.ArrayListUnmanaged(u8) = .empty;
    for (0..pairs.arrayLength()) |index| {
        const pair = pairs.elementAt(index).?;
        if (index != 0) try out.append(allocator, '&');
        try out.appendSlice(allocator, try interp.formUrlEncodeIn(allocator, try pairText(allocator, pair, 0)));
        try out.append(allocator, '=');
        try out.appendSlice(allocator, try interp.formUrlEncodeIn(allocator, try pairText(allocator, pair, 1)));
    }
    return out.items;
}

/// c_api `URLSearchParams__create`: `new URLSearchParams(init)`.
pub fn urlSearchParamsCreateFromString(self: *Interpreter, init: []const u8) EvalError!Value {
    const scope = Scope.enter(self);
    defer scope.leave();
    const params = try createParams(scope);
    try parsePairs(self, pairsOf(params), withoutQuestionMark(init));
    return params;
}

/// c_api `URLSearchParams__toString`; empty when `this` isn't one.
pub fn urlSearchParamsSerializeIn(self: *Interpreter, allocator: std.mem.Allocator, this: Value) EvalError![]const u8 {
    _ = self;
    return if (isParams(this)) serialize(allocator, this.asObj()) else "";
}

pub fn urlSearchParamsSerialize(self: *Interpreter, this: Value) EvalError![]const u8 {
    return urlSearchParamsSerializeIn(self, self.arena, this);
}

fn convertText(self: *Interpreter, tmp: std.mem.Allocator, v: Value) EvalError![]const u8 {
    var frame: Frame = .{};
    frame.enter(self);
    defer frame.leave(self);
    try webidl.toUsvString(self, v, frame.slot(0));
    return tmp.dupe(u8, try frame.values[0].asWtf8(tmp));
}

fn paramsConstructorFn(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    const self: *Interpreter = @ptrCast(@alignCast(ctx));
    try webidl.requireNew(self, "URLSearchParams");
    const scope = Scope.enter(self);
    defer scope.leave();
    const params = try createParams(scope);
    const given = argument(args, 0);
    var scratch = self.stringScratch();
    defer scratch.deinit();
    const tmp = scratch.allocator();
    if (webidl.isObject(given)) {
        var init: webidl.PairsInit([]const u8, convertText) = .{ .tmp = tmp };
        try init.convert(self, given);
        var texts = init.texts.items;
        for (init.lengths.items) |length| {
            if (length != 2) return webidl.throwTypeError(self);
            try pushText(self, pairsOf(params), texts[0], texts[1]);
            texts = texts[2..];
        }
    } else if (!given.isUndefined()) {
        try parsePairs(self, pairsOf(params), withoutQuestionMark(try convertText(self, tmp, given)));
    }
    return interp.forNewTarget(self, params);
}

/// `pairs` are the parameters from now on, and the query of the URL that they
/// belong to; that is written when the URL is next read.
fn replacePairs(self: *Interpreter, this: Value, pairs: Value) EvalError!void {
    try this.asObj().setOwn(self.arena, self.root_shape, pairs_slot, pairs);
    const url = this.asObj().getOwn(url_slot) orelse return;
    try url.asObj().setOwn(self.arena, self.root_shape, dirty_slot, Value.boolVal(true));
}

fn byName(comptime operation: enum { append, delete, get, getAll, has, set }) value.NativeFn {
    return struct {
        const writes = operation == .append or operation == .set;

        fn call(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
            const self: *Interpreter = @ptrCast(@alignCast(ctx));
            if (!isParams(this)) return webidl.throwInvalidThis(self, "URLSearchParams", @tagName(operation));
            try webidl.requireArguments(self, args, if (writes) 2 else 1);
            var frame: Frame = .{};
            frame.enter(self);
            defer frame.leave(self);
            try webidl.toUsvString(self, args[0], frame.slot(0));
            const has_value = switch (operation) {
                .append, .set => true,
                .delete, .has => !argument(args, 1).isUndefined(),
                .get, .getAll => false,
            };
            if (has_value) try webidl.toUsvString(self, args[1], frame.slot(1));
            const scope = Scope.enter(self);
            defer scope.leave();
            // Converting the arguments may have changed the pairs.
            const pairs = pairsOf(this);
            if (operation == .append) {
                try push(self, pairs, frame.values[0], frame.values[1]);
                try replacePairs(self, this, Value.obj(pairs));
                return Value.undef();
            }
            var scratch = self.stringScratch();
            defer scratch.deinit();
            const tmp = scratch.allocator();
            const name = try frame.values[0].asWtf8(tmp);
            const text = if (has_value) try frame.values[1].asWtf8(tmp) else "";
            const list = try scope.keep(if (operation == .get or operation == .has) Value.undef() else try self.newArray());
            var found = false;
            for (0..pairs.arrayLength()) |index| {
                const pair = pairs.elementAt(index).?;
                const matches = std.mem.eql(u8, try pairText(tmp, pair, 0), name) and
                    (writes or !has_value or std.mem.eql(u8, try pairText(tmp, pair, 1), text));
                switch (operation) {
                    .append => comptime unreachable,
                    .get => if (matches) return pair.asObj().elementAt(1).?,
                    .getAll => if (matches) try list.asObj().appendElement(self.arena, pair.asObj().elementAt(1).?),
                    .has => if (matches) return Value.boolVal(true),
                    .delete => if (!matches) try list.asObj().appendElement(self.arena, pair),
                    .set => if (!matches) {
                        try list.asObj().appendElement(self.arena, pair);
                    } else if (!found) {
                        try push(self, list.asObj(), frame.values[0], frame.values[1]);
                    },
                }
                found = found or matches;
            }
            switch (operation) {
                .append => comptime unreachable,
                .get => return Value.nul(),
                .getAll => return list,
                .has => return Value.boolVal(false),
                .delete => {},
                .set => if (!found) try push(self, list.asObj(), frame.values[0], frame.values[1]),
            }
            try replacePairs(self, this, list);
            return Value.undef();
        }
    }.call;
}

/// Stable, by the UTF-16 code units of the names.
fn sortFn(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = args;
    const self: *Interpreter = @ptrCast(@alignCast(ctx));
    if (!isParams(this)) return webidl.throwInvalidThis(self, "URLSearchParams", "sort");
    var scratch = self.stringScratch();
    defer scratch.deinit();
    const tmp = scratch.allocator();
    const Keyed = struct {
        name: []const u8,
        index: usize,

        fn lessThan(_: void, a: @This(), b: @This()) bool {
            const at = std.mem.indexOfDiff(u8, a.name, b.name) orelse return false;
            if (at == a.name.len or at == b.name.len) return a.name.len < b.name.len;
            const x = a.name[at];
            const y = b.name[at];
            // Only a surrogate pair (F0..F4) and U+E000..U+FFFF (EE, EF) are in
            // another order as bytes than as code units.
            if (x >= 0xF0 and (y == 0xEE or y == 0xEF)) return true;
            if (y >= 0xF0 and (x == 0xEE or x == 0xEF)) return false;
            return x < y;
        }
    };
    const pairs = pairsOf(this);
    const keyed = try tmp.alloc(Keyed, pairs.arrayLength());
    for (keyed, 0..) |*entry, index| entry.* = .{ .name = try pairText(tmp, pairs.elementAt(index).?, 0), .index = index };
    std.mem.sort(Keyed, keyed, {}, Keyed.lessThan);
    const scope = Scope.enter(self);
    defer scope.leave();
    const sorted = try scope.keep(try self.newArray());
    for (keyed) |entry| try sorted.asObj().appendElement(self.arena, pairs.elementAt(entry.index).?);
    try replacePairs(self, this, sorted);
    return Value.undef();
}

fn toStringFn(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = args;
    const self: *Interpreter = @ptrCast(@alignCast(ctx));
    if (!isParams(this)) return webidl.throwInvalidThis(self, "URLSearchParams", "toString");
    var scratch = self.stringScratch();
    defer scratch.deinit();
    return Value.strAlloc(self.arena, try serialize(scratch.allocator(), this.asObj()));
}

fn toJsonFn(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = args;
    const self: *Interpreter = @ptrCast(@alignCast(ctx));
    if (!isParams(this)) return webidl.throwInvalidThis(self, "URLSearchParams", "toJSON");
    return webidl.pairsToObject(self, "URLSearchParams", pairsOf(this));
}

fn sizeGet(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = args;
    const self: *Interpreter = @ptrCast(@alignCast(ctx));
    if (!isParams(this)) return webidl.throwTypeError(self);
    return Value.num(@floatFromInt(pairsOf(this).arrayLength()));
}

const Iterator = webidl.PairIterator("URLSearchParams", struct {
    pub const is = isParams;

    pub fn pair(_: *Interpreter, _: *value.Object, target: *value.Object, index: *const usize, out: *[2]Value) EvalError!bool {
        const found = pairsOf(Value.obj(target)).elementAt(index.*) orelse return false;
        out.* = .{ found.asObj().elementAt(0).?, found.asObj().elementAt(1).? };
        return true;
    }
});

/// `createObjectURL`, `revokeObjectURL` and `[util.inspect.custom]` are the
/// embedder's to add: it has the registry of Blobs and `util.inspect`.
pub fn install(env: *Environment, shape: *Shape, object_proto: *value.Object) EvalError!void {
    const url = try webidl.Class.define(env, shape, object_proto, "URL", urlConstructorFn, .{ .length = 1 });
    try url.static("parse", 1, urlStatic(.parse));
    try url.static("canParse", 1, urlStatic(.can_parse));
    try url.attribute("href", componentGetter(.href), componentSetter(.href));
    try url.attribute("origin", originGet, null);
    inline for (.{ .protocol, .username, .password, .host, .hostname, .port, .pathname, .hash, .search }) |component|
        try url.attribute(@tagName(component), componentGetter(component), componentSetter(component));
    try url.attribute("searchParams", searchParamsGet, null);
    inline for (.{ "toJSON", "toString" }) |name| try url.operation(name, 0, hrefOperation(name));
    try url.tag("URL");

    const params = try webidl.Class.define(env, shape, object_proto, "URLSearchParams", paramsConstructorFn, .{});
    try params.operation("append", 2, byName(.append));
    inline for (.{ .delete, .get, .getAll, .has }) |operation| try params.operation(@tagName(operation), 1, byName(operation));
    try params.operation("set", 2, byName(.set));
    try params.operation("sort", 0, sortFn);
    try Iterator.operations(params);
    try params.operation("toString", 0, toStringFn);
    try params.operation("toJSON", 0, toJsonFn);
    try params.attribute("length", sizeGet, null);
    try params.prototype.setAttr(params.a, "length", .{ .enumerable = false, .configurable = false });
    try params.attribute("size", sizeGet, null);
    try Iterator.finish(params);
    try params.tag("URLSearchParams");
}

test "URL has the members and errors of Bun's" {
    try webidl.expectScript(
        \\var url = new URL("../c?x=1&y=2#h", "https://u:p@h:8443/a/b/"), params = url.searchParams;
        \\out(url, `${url}`, JSON.stringify(url), Object.prototype.toString.call(url), url.origin, url.host, url.pathname);
        \\params.append("z", "a b"); out(url.href, url.search); url.search = "?q=%7E"; out(params.get("q"), params === url.searchParams, url.search);
        \\params.delete("q"); out(url.href); url.host = "x:443"; url.port = "99999"; url.hostname = "a b"; out(url.host); url.host = "y:81"; url.protocol = "ftp"; url.hash = ""; out(url);
        \\out(thrown(() => new URL("x", "y")), thrown(() => new URL()), thrown(() => URL("a:")), thrown(() => { url.href = "nope"; }), thrown(() => new URL(Symbol())));
        \\var bad; try { new URL("\ud800", "b"); } catch (e) { bad = e; } out(Object.keys(bad), JSON.stringify([bad.input, bad.base]));
        \\out(URL.parse("nope"), URL.parse("/b", "http://a"), URL.canParse("a:b"), URL.canParse("a", ""), Object.keys(URL.prototype));
    ,
        \\https://u:p@h:8443/a/c?x=1&y=2#h https://u:p@h:8443/a/c?x=1&y=2#h "https://u:p@h:8443/a/c?x=1&y=2#h" [object URL] https://h:8443 h:8443 /a/c
        \\https://u:p@h:8443/a/c?x=1&y=2&z=a+b#h ?x=1&y=2&z=a+b
        \\~ true ?q=%7E
        \\https://u:p@h:8443/a/c#h
        \\x:8443
        \\ftp://u:p@y:81/a/c
        \\TypeError|ERR_INVALID_URL|Invalid URL TypeError|ERR_MISSING_ARGS|Not enough arguments TypeError|ERR_ILLEGAL_CONSTRUCTOR|Use `new URL(...)` instead of `URL(...)` TypeError|ERR_INVALID_URL|Invalid URL TypeError||Cannot convert a Symbol value to a string
        \\code,input,base ["�","b"]
        \\null http://a/b true false href,origin,protocol,username,password,host,hostname,port,pathname,hash,search,searchParams,toJSON,toString
    );
}

test "URLSearchParams converts, orders and reports as Bun's" {
    try webidl.expectScript(
        \\var S = init => new URLSearchParams(init).toString();
        \\out(S("?a=1&&b=%zz+c"), S({ a: 1, "\ud800": 2, "\udfff": 3 }), S(new Map([["m", null]])), S(null), S([]), S(new Proxy({ p: 1 }, {})));
        \\out(thrown(() => S([["a"]])), thrown(() => S([1])), thrown(() => S({ [Symbol.iterator]: 1 })), thrown(() => S({ [Symbol("s")]: 1 })), thrown(() => S(Symbol())));
        \\var p = new URLSearchParams("a=1&b=2&a=3"); out(p.has("a", "3"), p.has("a", null), p.get("a", Symbol()), p.getAll("a"), p.size, p.length, JSON.stringify(p));
        \\p.delete("a", "1"); p.set("b", "x"); p.append("\uFFFD", 1); p.append("\u{1F600}", 2); p.sort(); out(p);
        \\var json = p.toJSON(); out(json, Object.keys(json)); var seen = []; for (const [k] of p) { seen.push(k); if (k === "a") p.delete("a"); } out(seen);
        \\out(thrown(() => p.get()), thrown(() => p.set("a")), thrown(() => p.forEach()), thrown(() => p.get.call({}, "a")), thrown(() => p.keys().next.call({})));
        \\out(p.entries(), Object.keys(URLSearchParams.prototype));
    ,
        \\a=1&b=%25zz+c a=1&%EF%BF%BD=3 m=null null=  p=1
        \\TypeError||Type error TypeError|ERR_INVALID_ARG_TYPE|Value is not a sequence TypeError||Symbol.iterator property should be callable TypeError||Cannot convert a symbol to a string TypeError||Cannot convert a Symbol value to a string
        \\true false 1 1,3 3 3 {"a":["1","3"],"b":"2"}
        \\a=3&b=x&%F0%9F%98%80=2&%EF%BF%BD=1
        \\[object URLSearchParams] a,b,😀,�
        \\a,😀,�
        \\TypeError|ERR_MISSING_ARGS|Not enough arguments TypeError|ERR_MISSING_ARGS|Not enough arguments TypeError|ERR_INVALID_ARG_TYPE|Cannot call callback on a non-function TypeError|ERR_INVALID_THIS|Can only call URLSearchParams.get on instances of URLSearchParams TypeError|ERR_INVALID_THIS|Cannot call next() on a non-Iterator object
        \\[object URLSearchParams Iterator] append,delete,get,getAll,has,set,sort,entries,keys,values,forEach,toString,toJSON,size
    );
}
