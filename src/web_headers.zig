//! Headers as Bun has it (FetchHeaders.cpp and JSFetchHeaders.cpp).
//!
//! JavaScript and the private WebCore ABI share one independently owned native
//! record. A wrapper owns exactly one record reference and is branded by the
//! private-data tag; prototype spoofing cannot manufacture a Headers instance.
const std = @import("std");
const value = @import("value.zig");
const interp = @import("interpreter.zig");
const gc_mod = @import("gc.zig");
const strcell = @import("strcell.zig");
const webidl = @import("webidl.zig");
const fetch_headers = @import("fetch_headers.zig");
const Shape = @import("shape.zig").Shape;

const Value = value.Value;
const Interpreter = interp.Interpreter;
const Environment = interp.Environment;
const EvalError = interp.EvalError;
const HostError = value.HostError;
const Record = fetch_headers.Record;
const argument = webidl.argument;

pub fn fetchHeadersRecord(input: Value) ?*Record {
    if (!input.isObject()) return null;
    const object = input.asObj();
    if (object.private_data_tag != .fetch_headers) return null;
    return @ptrCast(@alignCast(object.private_data orelse return null));
}

// ---- Strings ----

/// The text of a name or a value. A record holds bytes, one for each code unit.
const Text = struct {
    /// Latin-1, or UTF-8 when there is a code unit that isn't.
    bytes: []const u8,
    is_latin1: bool,

    fn utf8(text: Text, tmp: std.mem.Allocator) EvalError![]const u8 {
        return if (text.is_latin1) strcell.latin1FlatToWtf8(tmp, text.bytes) else text.bytes;
    }
};

/// The conversion can run JavaScript, so the text is a copy.
fn convertText(self: *Interpreter, tmp: std.mem.Allocator, v: Value) EvalError!Text {
    const string = try self.toStringValue(v);
    if (string.strIsAscii() or string.strIsFlatLatin1()) return .{ .bytes = try tmp.dupe(u8, string.asStr()), .is_latin1 = true };
    var length: usize = 0;
    var units = Interpreter.StringCodeUnitIterator.initValue(string);
    while (units.next()) |unit| : (length += 1) {
        if (unit.unit > 0xff) return .{ .bytes = try tmp.dupe(u8, try interp.wtf8ToUtf8Bytes(tmp, try string.asWtf8(tmp))), .is_latin1 = false };
    }
    const bytes = try tmp.alloc(u8, length);
    units = Interpreter.StringCodeUnitIterator.initValue(string);
    for (bytes) |*byte| byte.* = @intCast(units.next().?.unit);
    return .{ .bytes = bytes, .is_latin1 = true };
}

pub fn headersStringValue(self: *Interpreter, bytes: []const u8) EvalError!Value {
    if (bytes.len == 0) return Value.str("");
    if (bytes.len == 1 and bytes[0] < 0x80) return Value.strCell(ascii_characters[bytes[0]]);
    for (bytes) |byte| if (byte >= 0x80) {
        var scratch = self.stringScratch();
        defer scratch.deinit();
        return Value.strAlloc(self.arena, try strcell.latin1FlatToWtf8(scratch.allocator(), bytes));
    };
    return Value.strAlloc(self.arena, bytes);
}

fn throwRecordError(self: *Interpreter, name: Text, err: fetch_headers.Error) EvalError {
    var scratch = self.stringScratch();
    defer scratch.deinit();
    const tmp = scratch.allocator();
    return switch (err) {
        error.InvalidName => self.throwErrorFmt("TypeError", "Invalid header name: '{s}'", .{try name.utf8(tmp)}),
        error.InvalidValue => {
            const known = fetch_headers.knownNameIndex(name.bytes);
            return self.throwErrorFmt("TypeError", "Header '{s}' has invalid value", .{if (known) |index| fetch_headers.knownName(index).? else name.bytes});
        },
        error.Immutable => self.throwError("TypeError", "Headers object's guard is 'immutable'"),
        error.ValueTooLong => self.throwError("RangeError", "Out of memory"),
        error.OutOfMemory => error.OutOfMemory,
    };
}

fn append(self: *Interpreter, record: *Record, name: Text, text: Text) EvalError!void {
    if (!name.is_latin1) return throwRecordError(self, name, error.InvalidName);
    if (!text.is_latin1) return throwRecordError(self, name, if (fetch_headers.validName(name.bytes)) error.InvalidValue else error.InvalidName);
    record.appendGuarded(name.bytes, text.bytes) catch |err| return throwRecordError(self, name, err);
}

// ---- Instances ----

fn attach(self: *Interpreter, object: *value.Object, record: *Record) EvalError!void {
    if (self.fetch_headers_attach) |attachTo| return attachTo(self.fetch_headers_attach_ctx, object, record);
    object.private_data = @ptrCast(record);
    object.private_data_tag = .fetch_headers;
}

/// Consumes one reference to `record`, and wraps it.
pub fn fetchHeadersCreateWithRecord(self: *Interpreter, record: *Record) EvalError!Value {
    errdefer record.release();
    const scope = webidl.Scope.enter(self);
    defer scope.leave();
    const object = try webidl.allocate(scope, "Headers");
    try attach(self, object, record);
    return Value.obj(object);
}

pub fn fetchHeadersCreateEmpty(self: *Interpreter) EvalError!Value {
    return fetchHeadersCreateEmptyGuarded(self, .none);
}

pub fn fetchHeadersCreateEmptyGuarded(self: *Interpreter, guard: fetch_headers.Guard) EvalError!Value {
    const record = Record.create() catch return error.OutOfMemory;
    record.setGuard(guard);
    return fetchHeadersCreateWithRecord(self, record);
}

pub fn fetchHeadersCloneWithGuard(self: *Interpreter, source: Value, guard: fetch_headers.Guard) EvalError!Value {
    const record = fetchHeadersRecord(source) orelse return fetchHeadersCreateEmptyGuarded(self, guard);
    return fetchHeadersCreateWithRecord(self, record.cloneWithGuard(guard) catch return error.OutOfMemory);
}

pub fn fetchHeadersAppendBytes(self: *Interpreter, headers: Value, name: []const u8, header_value: []const u8) EvalError!void {
    return append(self, fetchHeadersRecord(headers).?, .{ .bytes = name, .is_latin1 = true }, .{ .bytes = header_value, .is_latin1 = true });
}

pub fn fetchHeadersAppendBytesPrivileged(self: *Interpreter, headers: Value, name: []const u8, header_value: []const u8) EvalError!void {
    fetchHeadersRecord(headers).?.append(name, header_value) catch |err| return throwRecordError(self, .{ .bytes = name, .is_latin1 = true }, err);
}

// ---- HeadersInit ----

const Init = webidl.PairsInit(Text, convertText);

fn appendInit(self: *Interpreter, record: *Record, init: Init) EvalError!void {
    var texts = init.texts.items;
    for (init.lengths.items) |length| {
        if (length != 2) return self.throwError("TypeError", "Header sub-sequence must contain exactly two items");
        try append(self, record, texts[0], texts[1]);
        texts = texts[2..];
    }
}

/// https://fetch.spec.whatwg.org/#concept-headers-fill
pub fn fetchHeadersFill(self: *Interpreter, headers: Value, given: Value) EvalError!void {
    const record = fetchHeadersRecord(headers).?;
    var scratch = self.stringScratch();
    defer scratch.deinit();
    if (fetchHeadersRecord(given)) |source| {
        const snapshot = source.storageSnapshot(scratch.allocator(), .display) catch return error.OutOfMemory;
        for (snapshot.rows) |row| try fetchHeadersAppendBytes(self, headers, row.name, row.value);
        return;
    }
    if (!webidl.isObject(given)) return webidl.throwTypeError(self);
    var init: Init = .{ .tmp = scratch.allocator() };
    try init.convert(self, given);
    try appendInit(self, record, init);
}

fn constructorFn(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    const self: *Interpreter = @ptrCast(@alignCast(ctx));
    try webidl.requireNew(self, "Headers");
    const scope = webidl.Scope.enter(self);
    defer scope.leave();
    const given = argument(args, 0);
    if (fetchHeadersRecord(given) != null)
        return interp.forNewTarget(self, try scope.keep(try fetchHeadersCloneWithGuard(self, given, .none)));
    var scratch = self.stringScratch();
    defer scratch.deinit();
    var init: Init = .{ .tmp = scratch.allocator() };
    if (!given.isUndefined()) {
        if (!webidl.isObject(given)) return webidl.throwTypeError(self);
        try init.convert(self, given);
    }
    const created = try interp.forNewTarget(self, try scope.keep(try fetchHeadersCreateEmpty(self)));
    try appendInit(self, fetchHeadersRecord(created).?, init);
    return created;
}

// ---- Operations ----

const Operation = enum { append, delete, get, has, set };

fn operation(comptime name: Operation) value.NativeFn {
    return struct {
        fn call(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
            const self: *Interpreter = @ptrCast(@alignCast(ctx));
            const record = fetchHeadersRecord(this) orelse return webidl.throwInvalidThis(self, "Headers", @tagName(name));
            const takes_value = name == .append or name == .set;
            try webidl.requireArguments(self, args, if (takes_value) 2 else 1);
            var scratch = self.stringScratch();
            defer scratch.deinit();
            const tmp = scratch.allocator();
            const header = try convertText(self, tmp, args[0]);
            if (takes_value) {
                const text = try convertText(self, tmp, args[1]);
                if (name == .append) {
                    try append(self, record, header, text);
                    return Value.undef();
                }
                if (!header.is_latin1 or !fetch_headers.validName(header.bytes)) return throwRecordError(self, header, error.InvalidName);
                if (!text.is_latin1) return throwRecordError(self, header, error.InvalidValue);
                record.setGuarded(header.bytes, text.bytes) catch |err| return throwRecordError(self, header, err);
                return Value.undef();
            }
            if (!header.is_latin1) return throwRecordError(self, header, error.InvalidName);
            switch (name) {
                .delete => record.removeGuarded(header.bytes) catch |err| return throwRecordError(self, header, err),
                .has => return Value.boolVal(record.has(header.bytes) catch |err| return throwRecordError(self, header, err)),
                .get => {
                    const found = record.getCopy(tmp, header.bytes) catch |err| return throwRecordError(self, header, err);
                    return if (found) |bytes| headersStringValue(self, bytes) else Value.nul();
                },
                .append, .set => comptime unreachable,
            }
            return Value.undef();
        }
    }.call;
}

fn setCookies(self: *Interpreter, record: *Record) EvalError!Value {
    const scope = webidl.Scope.enter(self);
    defer scope.leave();
    var scratch = self.stringScratch();
    defer scratch.deinit();
    const cookies = try scope.keep(try self.newArray());
    const snapshot = record.storageSnapshot(scratch.allocator(), .lower) catch return error.OutOfMemory;
    for (snapshot.rows) |row| if (isSetCookie(row.name))
        try cookies.asObj().appendElement(self.arena, try headersStringValue(self, row.value));
    return cookies;
}

fn isSetCookie(name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, "set-cookie");
}

fn getAllFn(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    const self: *Interpreter = @ptrCast(@alignCast(ctx));
    const record = fetchHeadersRecord(this) orelse return Value.undef();
    if (args.len == 0) return self.throwError("TypeError", "Missing argument");
    var scratch = self.stringScratch();
    defer scratch.deinit();
    if (!isSetCookie((try convertText(self, scratch.allocator(), args[0])).bytes))
        return self.throwError("TypeError", "Only \"set-cookie\" is supported.");
    return setCookies(self, record);
}

fn getSetCookieFn(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = args;
    const self: *Interpreter = @ptrCast(@alignCast(ctx));
    return setCookies(self, fetchHeadersRecord(this) orelse return Value.undef());
}

fn countGet(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = ctx;
    _ = args;
    const record = fetchHeadersRecord(this) orelse return Value.undef();
    return Value.num(@floatFromInt(record.count()));
}

/// The names in the order they were added, those that are well known first.
fn toJsonFn(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = args;
    const self: *Interpreter = @ptrCast(@alignCast(ctx));
    const record = fetchHeadersRecord(this) orelse return webidl.throwInvalidThis(self, "Headers", "toJSON");
    const scope = webidl.Scope.enter(self);
    defer scope.leave();
    var scratch = self.stringScratch();
    defer scratch.deinit();
    const snapshot = record.storageSnapshot(scratch.allocator(), .lower) catch return error.OutOfMemory;
    const object = (try scope.keep(try self.newObject())).asObj();
    for (snapshot.rows) |row| {
        if (isSetCookie(row.name)) {
            if (object.getOwn("set-cookie") == null) try object.setOwn(self.arena, self.root_shape, "set-cookie", try setCookies(self, record));
        } else try object.setOwn(self.arena, self.root_shape, row.name, try headersStringValue(self, row.value));
    }
    return Value.obj(object);
}

/// The names that `fetch_headers` knows, in lower case, and the characters of
/// ASCII: walking a Headers makes no String for either.
const known_names: [256]?*const strcell.StringCell = blk: {
    @setEvalBranchQuota(1_000_000);
    var names: [256]?*const strcell.StringCell = @splat(null);
    for (0..256) |index| if (fetch_headers.knownName(index)) |name| {
        var lower: [name.len]u8 = undefined;
        for (&lower, name) |*to, from| to.* = std.ascii.toLower(from);
        const final = lower;
        names[index] = strcell.staticCell(&final);
    };
    break :blk names;
};
const ascii_characters: [128]*const strcell.StringCell = blk: {
    @setEvalBranchQuota(1_000_000);
    var characters: [128]*const strcell.StringCell = undefined;
    for (&characters, 0..) |*character, byte| character.* = strcell.staticCell(&[_]u8{byte});
    break :blk characters;
};

fn lowerNameValue(self: *Interpreter, name: []const u8) EvalError!Value {
    if (fetch_headers.knownNameIndex(name)) |index| return Value.strCell(known_names[index].?);
    return headersStringValue(self, name);
}

const Iterator = webidl.PairIterator("Headers", struct {
    /// The sorted names and values, one after the other, and the revision they are of.
    const entries_slot = "\x00Ientries";
    const revision_slot = "\x00Irevision";
    const removals_slot = "\x00Iremovals";

    pub fn is(v: Value) bool {
        return fetchHeadersRecord(v) != null;
    }

    pub fn pair(self: *Interpreter, iterator: *value.Object, target: *value.Object, index: *usize, out: *[2]Value) EvalError!bool {
        const record = fetchHeadersRecord(Value.obj(target)).?;
        const changes = record.changes();
        const revision: f64 = @floatFromInt(changes.revision);
        const removals: f64 = @floatFromInt(changes.native_removals);
        if (iterator.getOwn(entries_slot) == null or iterator.getOwn(revision_slot).?.asNum() != revision) {
            const scope = webidl.Scope.enter(self);
            defer scope.leave();
            var scratch = self.stringScratch();
            defer scratch.deinit();
            const snapshot = record.snapshot(scratch.allocator(), .lower) catch return error.OutOfMemory;
            // Scripts did not ask for what `removeKnown` took out, so that leaves the iterator on the name it stood on.
            if (iterator.getOwn(entries_slot)) |before| {
                const removed = removals - iterator.getOwn(removals_slot).?.asNum();
                if (removed > 0 and removed == revision - iterator.getOwn(revision_slot).?.asNum()) {
                    for (0..index.*) |passed| {
                        const name = before.asObj().elementAt(passed * 2) orelse break;
                        if (!(record.has(try name.asWtf8(scratch.allocator())) catch true)) index.* -= 1;
                    }
                }
            }
            const entries = try scope.keep(try self.newArray());
            for (snapshot.rows) |row| {
                try entries.asObj().appendElement(self.arena, try lowerNameValue(self, row.name));
                try entries.asObj().appendElement(self.arena, try headersStringValue(self, row.value));
            }
            try iterator.setOwn(self.arena, self.root_shape, entries_slot, entries);
            try iterator.setOwn(self.arena, self.root_shape, revision_slot, Value.num(revision));
            try iterator.setOwn(self.arena, self.root_shape, removals_slot, Value.num(removals));
        }
        const entries = iterator.getOwn(entries_slot).?.asObj();
        out[0] = entries.elementAt(index.* * 2) orelse return false;
        out[1] = entries.elementAt(index.* * 2 + 1).?;
        return true;
    }
});

pub fn install(env: *Environment, shape: *Shape, object_proto: *value.Object) EvalError!void {
    const class = try webidl.Class.define(env, shape, object_proto, "Headers", constructorFn, .{});
    try class.operation("append", 2, operation(.append));
    try class.operation("delete", 1, operation(.delete));
    try class.operation("get", 1, operation(.get));
    try class.operation("getAll", 1, getAllFn);
    try class.operation("has", 1, operation(.has));
    try class.operation("set", 2, operation(.set));
    try Iterator.operations(class);
    try class.operation("toJSON", 0, toJsonFn);
    try class.attribute("count", countGet, null);
    try class.prototype.setAttr(class.a, "count", .{ .enumerable = true, .configurable = false });
    try class.operation("getSetCookie", 0, getSetCookieFn);
    try Iterator.finish(class);
    try class.tag("Headers");
}

test "Headers combines, sorts and reports as Bun's" {
    try webidl.expectScript(
        \\var headers = new Headers([["X-B", " 1 "], ["a", "x"], ["x-b", "2"], ["Set-Cookie", "c=1"], ["set-cookie", "d=2"]]);
        \\out(JSON.stringify([...headers]), headers.get("X-b"), headers.get("set-cookie"), headers.get("none"));
        \\out(JSON.stringify(headers.getSetCookie()), JSON.stringify(headers.getAll("Set-Cookie")), headers.count, JSON.stringify(headers.toJSON()));
        \\headers.set("X-B", "3"); headers.delete("a"); out([...headers.keys()], [...headers.values()], headers.has("A"));
        \\out(thrown(() => headers.getAll("a")), thrown(() => headers.get("")), thrown(() => headers.append("a", "\0")), thrown(() => headers.set("a")));
        \\out(thrown(() => new Headers(null)), thrown(() => new Headers([["a"]])), thrown(() => new Headers([5])), thrown(() => new Headers(5)));
        \\out(headers, headers.entries(), Headers.prototype[Symbol.iterator] === Headers.prototype.entries);
        \\var order = []; new Headers({ get b() { order.push("b"); return { toString() { order.push("text"); return ""; } }; }, get a() { order.push("a"); return ""; } }); out(order);
    ,
        \\[["a","x"],["x-b","1, 2"],["set-cookie","c=1"],["set-cookie","d=2"]] 1, 2 c=1, d=2 null
        \\["c=1","d=2"] ["c=1","d=2"] 4 {"set-cookie":["c=1","d=2"],"x-b":"1, 2","a":"x"}
        \\x-b,set-cookie,set-cookie 3,c=1,d=2 false
        \\TypeError||Only "set-cookie" is supported. TypeError||Invalid header name: '' TypeError||Header 'a' has invalid value TypeError|ERR_MISSING_ARGS|Not enough arguments
        \\TypeError||Type error TypeError||Header sub-sequence must contain exactly two items TypeError|ERR_INVALID_ARG_TYPE|Value is not a sequence TypeError||Type error
        \\[object Headers] [object Headers Iterator] true
        \\b,text,a
    );
}
