//! `TextEncoder` and `TextDecoder` as in Bun (JSTextEncoder.cpp, TextDecoder.rs).
const std = @import("std");
const engine_options = @import("engine_options");
const value = @import("value.zig");
const interp = @import("interpreter.zig");
const gc_mod = @import("gc.zig");
const webidl = @import("webidl.zig");
const text_codec = @import("text_codec.zig");
const data = @import("encoding_singlebyte_data.zig");
const Shape = @import("shape.zig").Shape;

const Value = value.Value;
const Interpreter = interp.Interpreter;
const Environment = interp.Environment;
const EvalError = interp.EvalError;
const HostError = value.HostError;
const Scope = webidl.Scope;
const argument = webidl.argument;

// ---- TextEncoder ----

const encoder_slot = "\x00TextEncoder";

fn isEncoder(v: Value) bool {
    return v.isObject() and v.asObj().getOwn(encoder_slot) != null;
}

fn encoderConstructorFn(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    _ = args;
    const self: *Interpreter = @ptrCast(@alignCast(ctx));
    try webidl.requireNew(self, "TextEncoder");
    const scope = Scope.enter(self);
    defer scope.leave();
    const encoder = try webidl.allocate(scope, "TextEncoder");
    try encoder.setOwn(self.arena, self.root_shape, encoder_slot, Value.boolVal(true));
    return interp.forNewTarget(self, Value.obj(encoder));
}

fn encoderEncodingGet(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = args;
    const self: *Interpreter = @ptrCast(@alignCast(ctx));
    if (!isEncoder(this)) return webidl.throwInvalidAttributeThis(self, "TextEncoder", "encoding", .getter);
    return Value.staticStr("utf-8");
}

fn encodeFn(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    const self: *Interpreter = @ptrCast(@alignCast(ctx));
    if (!isEncoder(this)) return webidl.throwInvalidThis(self, "TextEncoder", "encode");
    var frame: interp.OperandFrame(1) = .{};
    frame.enter(self);
    defer frame.leave(self);
    var scratch = self.stringScratch();
    defer scratch.deinit();
    const tmp = scratch.allocator();
    var bytes: []const u8 = "";
    if (!argument(args, 0).isUndefined()) {
        frame.slot(0).* = try self.toStringValue(args[0]);
        bytes = try interp.wtf8ToUtf8Bytes(tmp, try frame.slot(0).asWtf8(tmp));
    }
    const result = try interp.newTypedArray(self, .u8, bytes.len);
    if (bytes.len > 0) @memcpy(result.typedArray().?.buffer.arrayBuffer().?.bytes()[0..bytes.len], bytes);
    return Value.obj(result);
}

/// The bytes that an ArrayBuffer or a view shows now, for as long as the lock is held.
const Bytes = struct {
    buffer: *value.ArrayBufferData,
    bytes: []u8,
    locked: bool,

    fn open(v: Value) ?Bytes {
        if (!v.isObject()) return null;
        const o = v.asObj();
        const holder = if (o.typedArray()) |array| array.buffer else if (o.dataView()) |view| view.buffer else o;
        const buffer = holder.arrayBuffer() orelse return null;
        const locked = buffer.needsElementLock();
        if (locked) buffer.lockBuffer();
        return .{ .buffer = buffer, .bytes = @constCast(interp.bufferSourceBytes(v).?), .locked = locked };
    }

    fn close(source: Bytes) void {
        if (source.locked) source.buffer.unlockBuffer();
    }

    /// What nothing changes until the end of the call: a copy where another thread could.
    fn stable(v: Value, tmp: std.mem.Allocator) error{OutOfMemory}![]const u8 {
        const source = open(v) orelse return "";
        defer source.close();
        if (!source.locked and !source.buffer.is_shared) return source.bytes;
        const copy = try tmp.alloc(u8, source.bytes.len);
        if (source.buffer.is_shared) {
            for (copy, source.bytes) |*to, *from| to.* = @atomicLoad(u8, from, .monotonic);
        } else @memcpy(copy, source.bytes);
        return copy;
    }
};

fn encodeIntoFn(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    const self: *Interpreter = @ptrCast(@alignCast(ctx));
    if (!isEncoder(this)) return webidl.throwInvalidThis(self, "TextEncoder", "encodeInto");
    try webidl.requireArguments(self, args, 2);
    var frame: interp.OperandFrame(1) = .{};
    frame.enter(self);
    defer frame.leave(self);
    var scratch = self.stringScratch();
    defer scratch.deinit();
    frame.slot(0).* = try self.toStringValue(args[0]);
    const source = try frame.slot(0).asWtf8(scratch.allocator());
    var read: usize = 0;
    var written: usize = 0;
    {
        if (!args[1].isObject() or args[1].asObj().typedArray() == null and args[1].asObj().dataView() == null)
            return self.throwError("TypeError", "Expected Uint8Array");
        const view = Bytes.open(args[1]) orelse return self.throwError("TypeError", "Expected Uint8Array");
        defer view.close();
        var at: usize = 0;
        while (at < source.len) {
            const length = interp.utf8SeqLen(source, at);
            var bytes = source[at .. at + length];
            var consumed = length;
            var units: usize = if (length == 4) 2 else 1;
            var astral: [4]u8 = undefined;
            if (interp.wtf8SurrogateAt(source, at)) |first| {
                bytes = "\u{FFFD}";
                consumed = 3;
                if (first < 0xDC00) if (interp.wtf8SurrogateAt(source, at + 3)) |second| if (second >= 0xDC00) {
                    const code_point = 0x10000 + ((first - 0xD800) << 10) + (second - 0xDC00);
                    bytes = astral[0 .. std.unicode.utf8Encode(code_point, &astral) catch unreachable];
                    consumed = 6;
                    units = 2;
                };
            }
            if (view.bytes.len - written < bytes.len) break;
            value.writeArrayBufferBytes(view.buffer, view.bytes, written, bytes);
            written += bytes.len;
            read += units;
            at += consumed;
        }
    }
    const scope = Scope.enter(self);
    defer scope.leave();
    const result = try scope.keep(try self.newObject());
    try self.setProp(result.asObj(), "read", Value.num(@floatFromInt(read)));
    try self.setProp(result.asObj(), "written", Value.num(@floatFromInt(written)));
    return result;
}

// ---- TextDecoder ----

/// Every encoding of the Encoding Standard but `replacement`, which no decoder can have.
const Encoding = enum(u6) {
    @"utf-8",
    @"utf-16le",
    @"utf-16be",
    ibm866,
    @"iso-8859-2",
    @"iso-8859-3",
    @"iso-8859-4",
    @"iso-8859-5",
    @"iso-8859-6",
    @"iso-8859-7",
    @"iso-8859-8",
    @"iso-8859-8-i",
    @"iso-8859-10",
    @"iso-8859-13",
    @"iso-8859-14",
    @"iso-8859-15",
    @"iso-8859-16",
    @"koi8-r",
    @"koi8-u",
    macintosh,
    @"windows-874",
    @"windows-1250",
    @"windows-1251",
    @"windows-1252",
    @"windows-1253",
    @"windows-1254",
    @"windows-1255",
    @"windows-1256",
    @"windows-1257",
    @"windows-1258",
    @"x-mac-cyrillic",
    @"x-user-defined",
    big5,
    @"euc-jp",
    @"iso-2022-jp",
    shift_jis,
    @"euc-kr",
    gbk,
    gb18030,

    fn ofLabel(label: []const u8) ?Encoding {
        const name = data.labels.get(std.mem.trim(u8, label, " \t\r\n\x0C")) orelse return null;
        const encoding = std.meta.stringToEnum(Encoding, name).?;
        if (!engine_options.enable_legacy_encodings) switch (encoding) {
            .@"utf-8", .@"utf-16le", .@"utf-16be", .@"windows-1252" => {},
            else => return null,
        };
        return encoding;
    }

    /// Those with more than one byte to a character, or with a state.
    fn codec(encoding: Encoding) ?text_codec.Encoding {
        return switch (encoding) {
            .@"x-user-defined" => .x_user_defined,
            .big5 => .big5,
            .@"euc-jp" => .euc_jp,
            .@"iso-2022-jp" => .iso_2022_jp,
            .shift_jis => .shift_jis,
            .@"euc-kr" => .euc_kr,
            .gbk => .gbk,
            .gb18030 => .gb18030,
            else => null,
        };
    }
};

/// A decoder with what a `{ stream: true }` chunk left over. It fits in a
/// Number, so it lives in a hidden slot and needs no finalizer.
const Decoder = packed struct(u52) {
    encoding: Encoding = .@"utf-8",
    fatal: bool = false,
    ignore_bom: bool = false,
    do_not_flush: bool = false,
    bom_seen: bool = false,
    rest: Rest = .{},

    const slot = "\x00TextDecoder";

    /// UTF-8: `count` bytes of a sequence. UTF-16: with `count` 1 the first
    /// byte of a code unit in `a`, with `flag` a lead surrogate in `b` and `c`.
    /// The other encodings: a `text_codec.Codec`.
    const Rest = packed struct(u42) {
        a: u8 = 0,
        b: u8 = 0,
        c: u8 = 0,
        /// A byte to read again, plus 0x100.
        pending: u9 = 0,
        count: u2 = 0,
        flag: bool = false,
        iso_state: u3 = 0,
        iso_output_state: u3 = 0,

        fn bytes(rest: Rest) [3]u8 {
            return .{ rest.a, rest.b, rest.c };
        }
    };

    fn of(v: Value) ?Decoder {
        if (!v.isObject()) return null;
        const stored = v.asObj().getOwn(slot) orelse return null;
        return @bitCast(@as(u52, @intFromFloat(stored.asNum())));
    }

    fn save(decoder: Decoder, self: *Interpreter, o: *value.Object) EvalError!void {
        try o.setOwn(self.arena, self.root_shape, slot, Value.num(@floatFromInt(@as(u52, @bitCast(decoder)))));
    }
};

/// Between two calls a codec has no more than one byte to read again, except
/// that a failed escape sequence of ISO-2022-JP is read again within the call.
fn loadCodec(encoding: text_codec.Encoding, rest: Decoder.Rest) text_codec.Codec {
    var codec: text_codec.Codec = .init(encoding);
    switch (encoding) {
        .gbk, .gb18030 => {
            codec.gb_first = rest.a;
            codec.gb_second = rest.b;
            codec.gb_third = rest.c;
        },
        .iso_2022_jp => {
            codec.lead = rest.a;
            codec.iso_state = @fromBackingInt(rest.iso_state);
            codec.iso_output_state = @fromBackingInt(rest.iso_output_state);
            codec.iso_output = rest.flag;
        },
        else => {
            codec.lead = rest.a;
            codec.jis0212 = rest.flag;
        },
    }
    if (rest.pending != 0) codec.prepended = @truncate(rest.pending);
    return codec;
}

fn storeCodec(codec: text_codec.Codec) Decoder.Rest {
    var rest: Decoder.Rest = switch (codec.encoding) {
        .gbk, .gb18030 => .{ .a = codec.gb_first, .b = codec.gb_second, .c = codec.gb_third },
        .iso_2022_jp => .{
            .a = codec.lead,
            .iso_state = @backingInt(codec.iso_state),
            .iso_output_state = @backingInt(codec.iso_output_state),
            .flag = codec.iso_output,
        },
        else => .{ .a = codec.lead, .flag = codec.jis0212 },
    };
    if (codec.prepended) |byte| rest.pending = @as(u9, 0x100) | byte;
    std.debug.assert(codec.iso_second_prepended == null);
    return rest;
}

fn throwInvalidData(self: *Interpreter, encoding: Encoding) EvalError {
    return webidl.throwNodeErrorFmt(self, "TypeError", "ERR_ENCODING_INVALID_ENCODED_DATA", "The encoded data was not valid for encoding {s}", .{@tagName(encoding)});
}

const Sequence = struct { length: usize, kind: enum { valid, invalid, incomplete } };

/// The next character, or the maximal subpart of an ill-formed one.
fn nextSequence(bytes: []const u8) Sequence {
    var lower: u8 = 0x80;
    var upper: u8 = 0xBF;
    const length: usize = switch (bytes[0]) {
        0x00...0x7F => return .{ .length = 1, .kind = .valid },
        0xC2...0xDF => 2,
        0xE0...0xEF => |first| length: {
            if (first == 0xE0) lower = 0xA0;
            if (first == 0xED) upper = 0x9F;
            break :length 3;
        },
        0xF0...0xF4 => |first| length: {
            if (first == 0xF0) lower = 0x90;
            if (first == 0xF4) upper = 0x8F;
            break :length 4;
        },
        else => return .{ .length = 1, .kind = .invalid },
    };
    for (1..length) |i| {
        if (i == bytes.len) return .{ .length = i, .kind = .incomplete };
        if (bytes[i] < lower or bytes[i] > upper) return .{ .length = i, .kind = .invalid };
        lower = 0x80;
        upper = 0xBF;
    }
    return .{ .length = length, .kind = .valid };
}

const Text = std.ArrayListUnmanaged(u8);

fn appendUnit(out: *Text, a: std.mem.Allocator, unit: u21) error{OutOfMemory}!void {
    var buffer: [4]u8 = undefined;
    try out.appendSlice(a, buffer[0 .. std.unicode.utf8Encode(unit, &buffer) catch unreachable]);
}

const byte_order_mark = "\u{FEFF}";

/// Appends the text of one chunk to `out`; false is malformed data for a fatal
/// decoder. `tmp` is for the time of the call.
fn decodeUtf8(decoder: *Decoder, tmp: std.mem.Allocator, out: *Text, a: std.mem.Allocator, chunk: []const u8, flush: bool) error{OutOfMemory}!bool {
    const carried = decoder.rest.bytes();
    const count = decoder.rest.count;
    decoder.rest = .{};
    const joined = if (count == 0) chunk else try std.mem.concat(tmp, u8, &.{ carried[0..count], chunk });
    var input = joined;
    // A strict prefix of the byte order mark can still become one.
    const undecided = decoder.ignore_bom or decoder.bom_seen or std.mem.startsWith(u8, byte_order_mark, joined) and joined.len < byte_order_mark.len;
    if (!undecided and std.mem.startsWith(u8, joined, byte_order_mark)) input = joined[byte_order_mark.len..];
    if (std.unicode.utf8ValidateSlice(input)) {
        try out.appendSlice(a, input);
    } else {
        var start: usize = 0;
        var at: usize = 0;
        while (at < input.len) {
            const sequence = nextSequence(input[at..]);
            if (sequence.kind == .valid) {
                at += sequence.length;
                continue;
            }
            try out.appendSlice(a, input[start..at]);
            if (sequence.kind == .incomplete and !flush) {
                const left = input[at..];
                decoder.rest = .{ .a = left[0], .b = if (left.len > 1) left[1] else 0, .c = if (left.len > 2) left[2] else 0, .count = @intCast(left.len) };
                start = input.len;
                break;
            }
            if (decoder.fatal) return false;
            try out.appendSlice(a, "\u{FFFD}");
            at += sequence.length;
            start = at;
        }
        try out.appendSlice(a, input[start..]);
    }
    if (!undecided) decoder.bom_seen = true;
    return true;
}

fn decodeUtf16(decoder: *Decoder, comptime endian: std.builtin.Endian, out: *Text, a: std.mem.Allocator, chunk: []const u8, flush: bool) error{OutOfMemory}!bool {
    var malformed = false;
    var bom_seen = decoder.bom_seen;
    var lead: ?u16 = if (decoder.rest.flag) @as(u16, decoder.rest.b) << 8 | decoder.rest.c else null;
    var pair: [2]u8 = undefined;
    var filled: usize = decoder.rest.count;
    pair[0] = decoder.rest.a;
    try out.ensureUnusedCapacity(a, chunk.len / 2);
    for (chunk) |byte| {
        pair[filled] = byte;
        filled += 1;
        if (filled < 2) continue;
        filled = 0;
        const unit = std.mem.readInt(u16, &pair, endian);
        if (lead) |high| {
            lead = null;
            // The first code unit of a stream is no byte order mark then.
            bom_seen = true;
            if (unit & 0xFC00 == 0xDC00) {
                try appendUnit(out, a, 0x10000 + (@as(u21, high & 0x3FF) << 10) + (unit & 0x3FF));
                continue;
            }
            try out.appendSlice(a, "\u{FFFD}");
            malformed = true;
        }
        if (unit & 0xFC00 == 0xD800) {
            lead = unit;
            continue;
        }
        const first = !bom_seen;
        bom_seen = true;
        if (unit & 0xFC00 == 0xDC00) {
            try out.appendSlice(a, "\u{FFFD}");
            malformed = true;
        } else if (!(first and unit == 0xFEFF and !decoder.ignore_bom)) {
            try appendUnit(out, a, unit);
        }
    }
    decoder.rest = .{};
    if (flush) {
        if (filled != 0 or lead != null) {
            try out.appendSlice(a, "\u{FFFD}");
            malformed = true;
        }
    } else {
        decoder.rest.a = if (filled != 0) pair[0] else 0;
        decoder.rest.count = @intCast(filled);
        if (lead) |high| {
            decoder.rest.flag = true;
            decoder.rest.b = @intCast(high >> 8);
            decoder.rest.c = @truncate(high);
        }
    }
    if (malformed and decoder.fatal) return false;
    decoder.bom_seen = bom_seen;
    return true;
}

fn decodeSingleByte(decoder: *Decoder, table: *const [128]u16, out: *Text, a: std.mem.Allocator, chunk: []const u8) error{OutOfMemory}!bool {
    try out.ensureUnusedCapacity(a, chunk.len);
    for (chunk) |byte| {
        const unit = if (byte < 0x80) byte else table[byte - 0x80];
        if (unit == 0xFFFD and decoder.fatal) return false;
        try appendUnit(out, a, unit);
    }
    return true;
}

fn decodeWithCodec(decoder: *Decoder, encoding: text_codec.Encoding, tmp: std.mem.Allocator, out: *Text, a: std.mem.Allocator, chunk: []const u8, flush: bool) error{OutOfMemory}!bool {
    if (chunk.len == 0 and !flush) return true;
    var codec = loadCodec(encoding, decoder.rest);
    const result = try codec.decode(tmp, chunk, flush, decoder.fatal);
    if (result.saw_error and decoder.fatal) {
        decoder.rest = .{};
        return false;
    }
    decoder.rest = if (flush) .{} else storeCodec(codec);
    try out.appendSlice(a, result.bytes);
    return true;
}

fn decoderConstructorFn(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    _ = this;
    const self: *Interpreter = @ptrCast(@alignCast(ctx));
    if (self.new_target.isUndefined())
        return webidl.throwNodeError(self, "TypeError", "ERR_ILLEGAL_CONSTRUCTOR", "TextDecoder constructor cannot be invoked without 'new'");
    var frame: interp.OperandFrame(1) = .{};
    frame.enter(self);
    defer frame.leave(self);
    if (!argument(args, 0).isUndefined()) frame.slot(0).* = try self.toStringValue(args[0]);
    const options = try decoderOptions(self, argument(args, 1));
    var decoder: Decoder = .{};
    if (options) |given| {
        decoder.fatal = (try self.getProperty(given, "fatal")).toBoolean();
        decoder.ignore_bom = (try self.getProperty(given, "ignoreBOM")).toBoolean();
    }
    if (frame.slot(0).isString()) {
        var scratch = self.stringScratch();
        defer scratch.deinit();
        const tmp = scratch.allocator();
        const label = try interp.wtf8ToUtf8Bytes(tmp, try frame.slot(0).asWtf8(tmp));
        decoder.encoding = Encoding.ofLabel(label) orelse
            return webidl.throwNodeErrorFmt(self, "RangeError", "ERR_ENCODING_NOT_SUPPORTED", "Unsupported encoding label \"{s}\"", .{label});
    }
    const scope = Scope.enter(self);
    defer scope.leave();
    const o = try webidl.allocate(scope, "TextDecoder");
    try decoder.save(self, o);
    return interp.forNewTarget(self, Value.obj(o));
}

fn decoderOptions(self: *Interpreter, options: Value) EvalError!?Value {
    if (webidl.isNullish(options)) return null;
    if (webidl.isObject(options)) return options;
    var scratch = self.stringScratch();
    defer scratch.deinit();
    return webidl.throwNodeErrorFmt(self, "TypeError", "ERR_INVALID_ARG_TYPE", "The \"options\" argument must be of type object. Received {s}", .{try webidl.describe(self, scratch.allocator(), options)});
}

fn decoderAttribute(comptime name: enum { encoding, fatal, ignoreBOM }) value.NativeFn {
    return struct {
        fn get(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
            _ = args;
            const self: *Interpreter = @ptrCast(@alignCast(ctx));
            const decoder = Decoder.of(this) orelse return webidl.throwInvalidAttributeThis(self, "TextDecoder", @tagName(name), .getter);
            return switch (name) {
                .encoding => switch (decoder.encoding) {
                    inline else => |encoding| Value.staticStr(@tagName(encoding)),
                },
                .fatal => Value.boolVal(decoder.fatal),
                .ignoreBOM => Value.boolVal(decoder.ignore_bom),
            };
        }
    }.get;
}

fn decodeFn(ctx: *anyopaque, this: Value, args: []const Value) HostError!Value {
    const self: *Interpreter = @ptrCast(@alignCast(ctx));
    var scratch = self.stringScratch();
    defer scratch.deinit();
    const tmp = scratch.allocator();
    if (Decoder.of(this) == null) {
        if (this.isUndefined()) return webidl.throwNodeError(self, "TypeError", "ERR_INVALID_THIS", "Expected this to be instanceof TextDecoder");
        return webidl.throwNodeErrorFmt(self, "TypeError", "ERR_INVALID_THIS", "Expected this to be instanceof TextDecoder, but received {s}", .{try webidl.describe(self, tmp, this)});
    }
    const input = argument(args, 0);
    if (!input.isUndefined() and interp.bufferSourceBytes(input) == null)
        return webidl.throwNodeError(self, "TypeError", "ERR_INVALID_ARG_TYPE", "TextDecoder.decode expects an ArrayBuffer or TypedArray");
    const options = try decoderOptions(self, argument(args, 1));
    const stream = if (options) |given| (try self.getProperty(given, "stream")).toBoolean() else false;
    // The options' getter can have changed both.
    var decoder = Decoder.of(this).?;
    const chunk = try Bytes.stable(input, tmp);

    if (!decoder.do_not_flush) {
        decoder.bom_seen = false;
        if (decoder.encoding.codec() != null) decoder.rest = .{};
    }
    decoder.do_not_flush = stream;
    const a = gc_mod.temporaryAllocator(self.arena);
    var out: Text = .empty;
    errdefer out.deinit(a);
    const well_formed = switch (decoder.encoding) {
        .@"utf-8" => try decodeUtf8(&decoder, tmp, &out, a, chunk, !stream),
        .@"utf-16le" => try decodeUtf16(&decoder, .little, &out, a, chunk, !stream),
        .@"utf-16be" => try decodeUtf16(&decoder, .big, &out, a, chunk, !stream),
        .@"windows-1252" => try decodeSingleByte(&decoder, &data.windows_1252, &out, a, chunk),
        else => |encoding| if (!engine_options.enable_legacy_encodings) unreachable else if (encoding.codec()) |codec|
            try decodeWithCodec(&decoder, codec, tmp, &out, a, chunk, !stream)
        else
            try decodeSingleByte(&decoder, data.singleByteTable(@tagName(encoding)).?, &out, a, chunk),
    };
    try decoder.save(self, this.asObj());
    if (!well_formed) return throwInvalidData(self, decoder.encoding);
    return Value.strOwned(a, try out.toOwnedSlice(a));
}

pub fn install(env: *Environment, shape: *Shape, object_proto: *value.Object) EvalError!void {
    const encoder = try webidl.Class.define(env, shape, object_proto, "TextEncoder", encoderConstructorFn, .{});
    try encoder.attribute("encoding", encoderEncodingGet, null);
    try encoder.operation("encode", 1, encodeFn);
    try encoder.operation("encodeInto", 2, encodeIntoFn);
    try encoder.tag("TextEncoder");

    const decoder = try webidl.Class.define(env, shape, object_proto, "TextDecoder", decoderConstructorFn, .{ .constructor_last = true });
    try decoder.operation("decode", 0, decodeFn);
    inline for (.{ .encoding, .fatal, .ignoreBOM }) |name| try decoder.attribute(@tagName(name), decoderAttribute(name), null);
    // This one's prototype comes from Bun's own generator, not from WebCore's.
    for ([_][]const u8{ "decode", "encoding", "fatal", "ignoreBOM" }) |name| {
        var attributes = decoder.prototype.getAttr(name);
        attributes.configurable = false;
        try decoder.prototype.setAttr(env.arena, name, attributes);
    }
    try interp.setConstructor(env.arena, shape, decoder.prototype, decoder.constructor);
    try decoder.tag("TextDecoder");
}

test "TextDecoder keeps its state between chunks and reports as Bun's" {
    try webidl.expectScript(
        \\var bytes = (...b) => new Uint8Array(b), decode = (label, options, ...chunks) => { const d = new TextDecoder(label, options); return JSON.stringify(chunks.map((c, i) => d.decode(bytes(...c), { stream: i < chunks.length - 1 }))); };
        \\out(decode("utf-8", {}, [0xef], [0xbb, 0xbf, 0x61], [0xe2, 0x82], [0xac, 0xff]), decode("utf8", { ignoreBOM: true }, [0xef, 0xbb, 0xbf, 0x61]));
        \\out(decode("utf-16", {}, [0xff], [0xfe, 0x3d], [0xd8, 0, 0xde], [0x41]), decode("utf-16be", {}, [0, 0x41, 0xd8, 0]));
        \\out(decode("shift_jis", {}, [0x82], [0xa0, 0x41]), decode("euc-kr", {}, [0xb0, 0xa1]), decode("gb18030", {}, [0x81, 0x30], [0x81, 0x30]), decode("big5", {}, [0xa4, 0x40]), decode("iso-2022-jp", {}, [0x1b, 0x24, 0x42, 0x24, 0x22]));
        \\out(decode("windows-1252", {}, [0x80, 0x9f]), decode("koi8-u", {}, [0xa4, 0xc1]), decode("x-user-defined", {}, [0x80, 0x41]).length, decode("macintosh", {}, [0xdb]));
        \\for (const label of [" UTF-8\n", "latin1", "ascii", "utf-16", "GBK", "x-sjis", "l5", "unicode11utf8"]) lines.push(new TextDecoder(label).encoding);
        \\out(thrown(() => new TextDecoder("nope")), thrown(() => new TextDecoder("replacement")), thrown(() => new TextDecoder("utf-7")));
        \\out(thrown(() => decode("utf-8", { fatal: true }, [0xff])), thrown(() => decode("utf-16le", { fatal: true }, [0x41])), thrown(() => new TextDecoder().decode(5)));
        \\var fatal = new TextDecoder("utf-8", { fatal: true }); out(thrown(() => fatal.decode(bytes(0xe2, 0x82))), fatal.decode(bytes(0x41)), fatal.fatal, fatal.ignoreBOM, fatal);
    ,
        \\["","a","","€�"] ["﻿a"]
        \\["","","😀","�"] ["A�"]
        \\["","あA"] ["가"] ["",""] ["一"] ["あ"]
        \\["€Ÿ"] ["єа"] 6 ["€"]
        \\utf-8
        \\windows-1252
        \\windows-1252
        \\utf-16le
        \\gbk
        \\shift_jis
        \\windows-1254
        \\utf-8
        \\RangeError|ERR_ENCODING_NOT_SUPPORTED|Unsupported encoding label "nope" RangeError|ERR_ENCODING_NOT_SUPPORTED|Unsupported encoding label "replacement" RangeError|ERR_ENCODING_NOT_SUPPORTED|Unsupported encoding label "utf-7"
        \\TypeError|ERR_ENCODING_INVALID_ENCODED_DATA|The encoded data was not valid for encoding utf-8 TypeError|ERR_ENCODING_INVALID_ENCODED_DATA|The encoded data was not valid for encoding utf-16le TypeError|ERR_INVALID_ARG_TYPE|TextDecoder.decode expects an ArrayBuffer or TypedArray
        \\TypeError|ERR_ENCODING_INVALID_ENCODED_DATA|The encoded data was not valid for encoding utf-8 A true false [object TextDecoder]
    );
}

test "TextEncoder writes whole code points only" {
    try webidl.expectScript(
        \\var encoder = new TextEncoder(), into = (text, size) => { const target = new Uint8Array(size), { read, written } = encoder.encodeInto(text, target); return [read, written, "[" + target + "]"]; };
        \\out(encoder.encode("a\ud800b€"), encoder.encode(), encoder.encode(null), encoder.encoding, encoder);
        \\out(into("aé€😀", 5), into("aé€😀", 6), into("aé€😀", 10), into("\ud800a", 2), into("\ud800a", 4), into("", 1));
        \\out(thrown(() => TextEncoder()), thrown(() => encoder.encodeInto("a", [])), thrown(() => encoder.encodeInto("a")), thrown(() => encoder.encode(Symbol())));
    ,
        \\97,239,191,189,98,226,130,172  110,117,108,108 utf-8 [object TextEncoder]
        \\2,3,[97,195,169,0,0] 3,6,[97,195,169,226,130,172] 5,10,[97,195,169,226,130,172,240,159,152,128] 0,0,[0,0] 2,4,[239,191,189,97] 0,0,[0]
        \\TypeError|ERR_ILLEGAL_CONSTRUCTOR|Use `new TextEncoder(...)` instead of `TextEncoder(...)` TypeError||Expected Uint8Array TypeError|ERR_MISSING_ARGS|Not enough arguments TypeError||Cannot convert a symbol to a string
    );
}
