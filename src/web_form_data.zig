//! `FormData` as in Bun (JSDOMFormData.cpp, DOMFormData.cpp).
//!
//! The entries are `[name, value]` arrays in one hidden array, in order. A value
//! is a string or a File. A File created for an opaque native BlobImpl carries
//! that pointer under the `form_data_native_blob` owner tag; it is an identity
//! token only and is never dereferenced by the engine.
const std = @import("std");
const value = @import("value.zig");
const interp = @import("interpreter.zig");
const webidl = @import("webidl.zig");
const Shape = @import("shape.zig").Shape;

const Value = value.Value;
const Interpreter = interp.Interpreter;
const Environment = interp.Environment;
const EvalError = interp.EvalError;
const HostError = value.HostError;
const Scope = webidl.Scope;
const Frame = interp.OperandFrame(2);
const argument = webidl.argument;

const entries_slot = "\x00fd";

pub fn formDataIsInstance(input: Value) bool {
    return input.isObject() and input.asObj().behavior.is_form_data;
}

fn entriesOf(form: Value) *value.Object {
    return form.asObj().getOwn(entries_slot).?.asObj();
}

fn create(scope: Scope) EvalError!Value {
    const self = scope.self;
    const form = try webidl.allocate(scope, "FormData");
    const entries = try scope.keep(try self.newArray());
    try form.setOwn(self.arena, self.root_shape, entries_slot, entries);
    form.behavior.is_form_data = true;
    return Value.obj(form);
}

fn push(self: *Interpreter, entries: *value.Object, name: Value, data: Value) EvalError!void {
    const scope = Scope.enter(self);
    defer scope.leave();
    const entry = try scope.keep(try self.newArray());
    try entry.asObj().appendElement(self.arena, name);
    try entry.asObj().appendElement(self.arena, data);
    try entries.appendElement(self.arena, entry);
}

/// `text`, without its lone surrogates.
fn scalarString(self: *Interpreter, tmp: std.mem.Allocator, text: []const u8) EvalError!Value {
    return Value.strAlloc(self.arena, try interp.wtf8ToUtf8Bytes(tmp, text));
}

fn append(self: *Interpreter, form: Value, name: []const u8, data: union(enum) { text: []const u8, file: Value }) EvalError!void {
    var scratch = self.stringScratch();
    defer scratch.deinit();
    const tmp = scratch.allocator();
    var frame: Frame = .{};
    frame.enter(self);
    defer frame.leave(self);
    if (data == .file) frame.slot(1).* = data.file;
    frame.slot(0).* = try scalarString(self, tmp, name);
    if (data == .text) frame.slot(1).* = try scalarString(self, tmp, data.text);
    try push(self, entriesOf(form), frame.values[0], frame.values[1]);
}

// ---- What the embedder uses ----

pub const FormDataEntry = struct {
    name: []const u8,
    value: Value,
};

pub fn formDataCreate(self: *Interpreter) EvalError!Value {
    const scope = Scope.enter(self);
    defer scope.leave();
    return create(scope);
}

pub fn formDataCreateFromURLQuery(self: *Interpreter, query: []const u8) EvalError!Value {
    const scope = Scope.enter(self);
    defer scope.leave();
    const form = try create(scope);
    var segments = std.mem.splitScalar(u8, query, '&');
    while (segments.next()) |segment| {
        if (segment.len == 0) continue;
        var scratch = self.stringScratch();
        defer scratch.deinit();
        const tmp = scratch.allocator();
        const equals = std.mem.indexOfScalar(u8, segment, '=') orelse segment.len;
        try append(self, form, try interp.formUrlDecodeIn(tmp, segment[0..equals]), .{ .text = try interp.formUrlDecodeIn(tmp, segment[@min(equals + 1, segment.len)..]) });
    }
    return form;
}

pub fn formDataAppendString(self: *Interpreter, form: Value, name: []const u8, string: []const u8) EvalError!void {
    return append(self, form, name, .{ .text = string });
}

pub fn formDataAppendFile(self: *Interpreter, form: Value, name: []const u8, file: Value) EvalError!void {
    return append(self, form, name, .{ .file = file });
}

pub fn formDataAppendNativeBlob(
    self: *Interpreter,
    form: Value,
    name: []const u8,
    raw_blob: *anyopaque,
    filename: []const u8,
    source: ?Value,
) EvalError!void {
    var scratch = self.stringScratch();
    defer scratch.deinit();
    const scalar_filename = try interp.wtf8ToUtf8Bytes(scratch.allocator(), filename);
    const file = if (source) |blob|
        try interp.blobCloneAsFile(self, blob.asObj(), scalar_filename)
    else
        try interp.blobMakeNativeFile(self, raw_blob, scalar_filename);
    file.private_data = raw_blob;
    file.private_data_tag = .form_data_native_blob;
    return append(self, form, name, .{ .file = Value.obj(file) });
}

pub fn formDataCount(_: *Interpreter, form: Value) usize {
    return entriesOf(form).arrayLength();
}

pub fn formDataEntryAt(self: *Interpreter, form: Value, index: usize) EvalError!?FormDataEntry {
    const entry = entriesOf(form).elementAt(index) orelse return null;
    return .{ .name = try entry.asObj().elementAt(0).?.asWtf8(self.arena), .value = entry.asObj().elementAt(1).? };
}

pub fn formDataSerialize(self: *Interpreter, form: Value) EvalError![]const u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    for (0..formDataCount(self, form)) |index| {
        const entry = (try formDataEntryAt(self, form, index)).?;
        if (!entry.value.isString()) continue;
        if (out.items.len > 0) try out.append(self.arena, '&');
        try out.appendSlice(self.arena, try interp.formUrlEncodeIn(self.arena, entry.name));
        try out.append(self.arena, '=');
        try out.appendSlice(self.arena, try interp.formUrlEncodeIn(self.arena, try entry.value.asWtf8(self.arena)));
    }
    return out.items;
}

pub fn formDataNativeBlobPointer(input: Value) ?*anyopaque {
    if (!interp.blobIsBlob(input) or input.asObj().private_data_tag != .form_data_native_blob) return null;
    return input.asObj().private_data;
}

pub fn formDataFilename(self: *Interpreter, input: Value) EvalError!?[]const u8 {
    if (!interp.blobIsFile(input)) return null;
    const filename = input.asObj().getOwn("\x00filename") orelse return "";
    return if (filename.isString()) try filename.asWtf8(self.arena) else "";
}

// ---- The class ----

fn constructorFn(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    _ = args;
    const self: *Interpreter = @ptrCast(@alignCast(ctx));
    try webidl.requireNew(self, "FormData");
    const scope = Scope.enter(self);
    defer scope.leave();
    return interp.forNewTarget(self, try create(scope));
}

fn sameName(tmp: std.mem.Allocator, entry: Value, name: []const u8) EvalError!bool {
    return std.mem.eql(u8, try entry.asObj().elementAt(0).?.asWtf8(tmp), name);
}

/// The name and the value of `append` and `set`. A Blob becomes a File, which
/// has no name (`undefined`) unless one is given or it has one.
fn convertEntry(self: *Interpreter, args: []const Value, frame: *Frame) EvalError!void {
    try webidl.requireArguments(self, args, 2);
    const is_blob = interp.blobIsBlob(args[1]);
    try webidl.toUsvString(self, args[0], frame.slot(0));
    if (!is_blob) {
        if (args.len > 2) return self.throwError("TypeError", "Expected argument to be a Blob.");
        return webidl.toUsvString(self, args[1], frame.slot(1));
    }
    var scratch = self.stringScratch();
    defer scratch.deinit();
    var filename: []const u8 = "";
    if (!argument(args, 2).isUndefined()) {
        try webidl.toUsvString(self, args[2], frame.slot(1));
        filename = try frame.slot(1).asWtf8(scratch.allocator());
    }
    frame.slot(1).* = if (filename.len == 0 and interp.blobIsFile(args[1])) args[1] else Value.obj(try interp.blobCloneAsFile(self, args[1].asObj(), filename));
}

fn appendFn(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    const self: *Interpreter = @ptrCast(@alignCast(ctx));
    if (!formDataIsInstance(this)) return webidl.throwInvalidThis(self, "FormData", "append");
    var frame: Frame = .{};
    frame.enter(self);
    defer frame.leave(self);
    try convertEntry(self, args, &frame);
    try push(self, entriesOf(this), frame.values[0], frame.values[1]);
    return Value.undef();
}

/// The entries but those called `name`. The first of them is replaced with `data`, if there is one.
fn replaceEntries(self: *Interpreter, form: Value, name: Value, data: ?Value) EvalError!void {
    const scope = Scope.enter(self);
    defer scope.leave();
    var scratch = self.stringScratch();
    defer scratch.deinit();
    const tmp = scratch.allocator();
    const wanted = try name.asWtf8(tmp);
    const old = entriesOf(form);
    const entries = (try scope.keep(try self.newArray())).asObj();
    var left = data;
    for (0..old.arrayLength()) |index| {
        const entry = old.elementAt(index).?;
        if (!try sameName(tmp, entry, wanted)) {
            try entries.appendElement(self.arena, entry);
        } else if (left) |new| {
            try push(self, entries, name, new);
            left = null;
        }
    }
    if (left) |new| try push(self, entries, name, new);
    try form.asObj().setOwn(self.arena, self.root_shape, entries_slot, Value.obj(entries));
}

fn setFn(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    const self: *Interpreter = @ptrCast(@alignCast(ctx));
    if (!formDataIsInstance(this)) return webidl.throwInvalidThis(self, "FormData", "set");
    var frame: Frame = .{};
    frame.enter(self);
    defer frame.leave(self);
    try convertEntry(self, args, &frame);
    try replaceEntries(self, this, frame.values[0], frame.values[1]);
    return Value.undef();
}

fn byName(comptime operation: enum { delete, get, getAll, has }) value.NativeFn {
    return struct {
        fn call(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
            const self: *Interpreter = @ptrCast(@alignCast(ctx));
            if (!formDataIsInstance(this)) return webidl.throwInvalidThis(self, "FormData", @tagName(operation));
            try webidl.requireArguments(self, args, 1);
            var frame: Frame = .{};
            frame.enter(self);
            defer frame.leave(self);
            try webidl.toUsvString(self, args[0], frame.slot(0));
            if (operation == .delete) {
                try replaceEntries(self, this, frame.values[0], null);
                return Value.undef();
            }
            if (operation == .getAll) frame.slot(1).* = try self.newArray();
            var scratch = self.stringScratch();
            defer scratch.deinit();
            const tmp = scratch.allocator();
            const name = try frame.values[0].asWtf8(tmp);
            const entries = entriesOf(this);
            for (0..entries.arrayLength()) |index| {
                const entry = entries.elementAt(index).?;
                if (!try sameName(tmp, entry, name)) continue;
                const found = entry.asObj().elementAt(1).?;
                switch (operation) {
                    .get => return found,
                    .has => return Value.boolVal(true),
                    .getAll => try frame.slot(1).asObj().appendElement(self.arena, found),
                    .delete => comptime unreachable,
                }
            }
            return switch (operation) {
                .get => Value.nul(),
                .has => Value.boolVal(false),
                .getAll => frame.values[1],
                .delete => comptime unreachable,
            };
        }
    }.call;
}

fn toJsonFn(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = args;
    const self: *Interpreter = @ptrCast(@alignCast(ctx));
    if (!formDataIsInstance(this)) return webidl.throwInvalidThis(self, "FormData", "toJSON");
    // Only an empty form's object has no tag.
    return if (formDataCount(self, this) == 0) self.newObject() else webidl.pairsToObject(self, "FormData", entriesOf(this));
}

fn lengthGet(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = args;
    const self: *Interpreter = @ptrCast(@alignCast(ctx));
    if (!formDataIsInstance(this)) return webidl.throwTypeError(self);
    return Value.num(@floatFromInt(formDataCount(self, this)));
}

const Iterator = webidl.PairIterator("FormData", struct {
    pub const is = formDataIsInstance;

    pub fn pair(_: *Interpreter, _: *value.Object, target: *value.Object, index: *const usize, out: *[2]Value) EvalError!bool {
        const entry = entriesOf(Value.obj(target)).elementAt(index.*) orelse return false;
        out.* = .{ entry.asObj().elementAt(0).?, entry.asObj().elementAt(1).? };
        return true;
    }
});

/// `FormData.from` reads multipart bodies, which is the embedder's to add.
pub fn install(env: *Environment, shape: *Shape, object_proto: *value.Object) EvalError!void {
    const class = try webidl.Class.define(env, shape, object_proto, "FormData", constructorFn, .{});
    try class.operation("append", 2, appendFn);
    inline for (.{ .delete, .get, .getAll, .has }) |operation| try class.operation(@tagName(operation), 1, byName(operation));
    try class.operation("set", 2, setFn);
    try Iterator.operations(class);
    try class.operation("toJSON", 1, toJsonFn);
    try class.prototype.setAttr(class.a, "toJSON", .{ .writable = false, .enumerable = true, .configurable = false });
    try class.attribute("length", lengthGet, null);
    try class.prototype.setAttr(class.a, "length", .{ .enumerable = false, .configurable = false });
    try Iterator.finish(class);
    try class.tag("FormData");
}

test "FormData keeps its entries as Bun's does" {
    try webidl.expectScript(
        \\var form = new FormData(); form.append("a", 1); form.append("b", "\ud800"); form.append("a", null); form.append("__proto__", "p");
        \\out(JSON.stringify([...form]), JSON.stringify(form), form.get("a"), form.get("z"), form.getAll("a"), form.has("b"), form.length);
        \\form.set("a", "only"); form.set("n", "new"); form.delete("b"); out([...form.keys()], [...form.values()], form, form.entries());
        \\form = new FormData(); form.append("f", new Blob(["x"], { type: "image/png" })); form.append("g", new File(["yz"], "own.txt")); form.append("h", new Blob([]), "given");
        \\out(form.get("f") instanceof File, form.get("f").size, form.get("f").type, form.get("f").name, form.get("g").name, form.get("h").name);
        \\out(thrown(() => form.append("a")), thrown(() => form.append("a", "b", "c")), thrown(() => form.get()), thrown(() => form.forEach()), thrown(() => FormData()), thrown(() => form.set(Symbol(), 1)));
        \\var seen = [], live = new FormData(); live.append("a", 1); live.append("b", 2);
        \\for (const [name] of live) { seen.push(name); if (name === "a") live.append("c", 3); } out(seen, JSON.stringify(new FormData()));
    ,
        \\[["a","1"],["b","�"],["a","null"],["__proto__","p"]] {"a":["1","null"],"b":"�","__proto__":"p"} 1 null 1,null true 4
        \\a,__proto__,n only,p,new [object FormData] [object FormData Iterator]
        \\true 1 image/png undefined own.txt given
        \\TypeError|ERR_MISSING_ARGS|Not enough arguments TypeError||Expected argument to be a Blob. TypeError|ERR_MISSING_ARGS|Not enough arguments TypeError|ERR_INVALID_ARG_TYPE|Cannot call callback on a non-function TypeError|ERR_ILLEGAL_CONSTRUCTOR|Use `new FormData(...)` instead of `FormData(...)` TypeError||Cannot convert a Symbol value to a string
        \\a,b,c {}
    );
}
