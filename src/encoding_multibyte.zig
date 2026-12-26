//! WHATWG gb18030 TextDecoder decoder (1/2/4-byte, incl. the 4-byte range map).
//! Appends UTF-8 to `out`; an invalid sequence appends U+FFFD, or returns
//! error.DecodeInvalid in fatal mode.
//!
//! Only gb18030 is implemented here. node/ICU follows WHATWG for gb18030 (so we
//! match it byte-for-byte), but its big5/euc-kr/shift_jis/euc-jp/gbk decoders use
//! legacy ICU converter tables that deviate from the WHATWG indexes by thousands
//! of entries (e.g. big5 PUA remaps) — matching those would mean shipping ICU's
//! tables, so they stay unsupported (RangeError) rather than subtly wrong.
const std = @import("std");
const tables = @import("text_codec_tables.zig");

const SimdVec = @Vector(16, u8);
const SimdMask = @Vector(16, bool);
const ascii_high_bit: SimdVec = @splat(0x80);
const zero_vec: SimdVec = @splat(0);

fn asciiPrefixLen(slice: []const u8) usize {
    var i: usize = 0;
    while (i + 16 <= slice.len) : (i += 16) {
        const chunk: SimdVec = slice[i..][0..16].*;
        const non_ascii: SimdMask = (chunk & ascii_high_bit) != zero_vec;
        const mask: u16 = @bitCast(non_ascii);
        if (mask != 0) return i + @ctz(mask);
    }
    while (i < slice.len and slice[i] <= 0x7f) : (i += 1) {}
    return i;
}

pub const Error = error{ OutOfMemory, DecodeInvalid };

fn emit(arena: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), cp: u21) Error!void {
    var b: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(cp, &b) catch {
        try out.appendSlice(arena, "\u{FFFD}");
        return;
    };
    try out.appendSlice(arena, b[0..n]);
}

fn err(arena: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), fatal: bool) Error!void {
    if (fatal) return error.DecodeInvalid;
    try out.appendSlice(arena, "\u{FFFD}");
}

pub fn isMultibyte(name: []const u8) bool {
    return std.mem.eql(u8, name, "gb18030");
}

pub fn decode(
    arena: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(u8),
    name: []const u8,
    bytes: []const u8,
    fatal: bool,
) Error!void {
    var dummy_pending: [4]u8 = undefined;
    var dummy_len: usize = 0;
    return decodeStream(arena, out, name, bytes, fatal, false, &dummy_pending, &dummy_len);
}

pub fn decodeStream(
    arena: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(u8),
    name: []const u8,
    bytes: []const u8,
    fatal: bool,
    stream: bool,
    pending_out: *[4]u8,
    pending_len: *usize,
) Error!void {
    std.debug.assert(std.mem.eql(u8, name, "gb18030"));
    return decodeGb18030(arena, out, bytes, fatal, stream, pending_out, pending_len);
}

fn decodeGb18030(
    arena: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(u8),
    bytes: []const u8,
    fatal: bool,
    stream: bool,
    pending_out: *[4]u8,
    pending_len: *usize,
) Error!void {
    pending_len.* = 0;
    if (bytes.len == 0) return;
    const prefix = asciiPrefixLen(bytes);
    if (prefix == bytes.len) {
        try out.appendSlice(arena, bytes);
        return;
    }
    if (!fatal) {
        try out.ensureUnusedCapacity(arena, bytes.len);
    }
    if (prefix > 0) {
        try out.appendSlice(arena, bytes[0..prefix]);
    }
    var first: u16 = 0;
    var second: u16 = 0;
    var third: u16 = 0;
    var i: usize = prefix;
    while (i < bytes.len) {
        const b = bytes[i];
        if (first == 0 and second == 0 and third == 0 and b <= 0x7F) {
            const run = asciiPrefixLen(bytes[i..]);
            try out.appendSlice(arena, bytes[i .. i + run]);
            i += run;
            continue;
        }
        if (third != 0) {
            if (b < 0x30 or b > 0x39) {
                first = 0;
                second = 0;
                third = 0;
                try err(arena, out, fatal);
                i -= 2; // prepend « second, third, byte » → reprocess from `second`
                continue;
            }
            const ptr: u32 = (@as(u32, first - 0x81) * 10 * 126 * 10) +
                (@as(u32, second - 0x30) * 10 * 126) +
                (@as(u32, third - 0x81) * 10) + (b - 0x30);
            first = 0;
            second = 0;
            third = 0;
            if (tables.gb18030RangeCodePoint(ptr)) |cp| {
                try emit(arena, out, cp);
            } else try err(arena, out, fatal);
            i += 1;
            continue;
        }
        if (second != 0) {
            if (b >= 0x81 and b <= 0xFE) {
                third = b;
                i += 1;
                continue;
            }
            first = 0;
            second = 0;
            try err(arena, out, fatal);
            i -= 1; // prepend « second, byte » → reprocess from `second`
            continue;
        }
        if (first != 0) {
            if (b >= 0x30 and b <= 0x39) {
                second = b;
                i += 1;
                continue;
            }
            const L = first;
            first = 0;
            const offset: u16 = if (b < 0x7F) 0x40 else 0x41;
            if ((b >= 0x40 and b <= 0x7E) or (b >= 0x80 and b <= 0xFE)) {
                const ptr: usize = @as(usize, L - 0x81) * 190 + (b - offset);
                if (ptr < 23940) {
                    const cp = tables.gb18030(@intCast(ptr));
                    if (cp != 0) {
                        try emit(arena, out, cp);
                        i += 1;
                        continue;
                    }
                }
            }
            try err(arena, out, fatal);
            if (b <= 0x7F) continue;
            i += 1;
            continue;
        }
        if (b <= 0x7F) {
            try emit(arena, out, b);
        } else if (b == 0x80) {
            try emit(arena, out, 0x20AC); // gb18030 0x80 → EURO SIGN (matches node/ICU)
        } else if (b >= 0x81 and b <= 0xFE) {
            first = b;
        } else try err(arena, out, fatal);
        i += 1;
    }
    if (first != 0 or second != 0 or third != 0) {
        if (stream) {
            var n: usize = 0;
            if (first != 0) {
                pending_out[n] = @truncate(first);
                n += 1;
            }
            if (second != 0) {
                pending_out[n] = @truncate(second);
                n += 1;
            }
            if (third != 0) {
                pending_out[n] = @truncate(third);
                n += 1;
            }
            pending_len.* = n;
        } else {
            try err(arena, out, fatal);
        }
    }
}

test "gb18030 decoder uses shared text_codec_tables" {
    const gpa = std.testing.allocator;
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(gpa);

    // ASCII 'A', 0x80 -> U+20AC, 2-byte ptr 0 (0x81 0x40 -> U+4E02),
    // 4-byte ptr 0 (0x81 0x30 0x81 0x30 -> U+0080),
    // 4-byte ptr 7457 (0x81 0x35 0xF4 0x37 -> U+E7C7),
    // 4-byte ptr 189000 (0x90 0x30 0x81 0x30 -> U+10000).
    const input = [_]u8{
        'A',
        0x80,
        0x81, 0x40,
        0x81, 0x30, 0x81, 0x30,
        0x81, 0x35, 0xF4, 0x37,
        0x90, 0x30, 0x81, 0x30,
    };
    try decode(gpa, &out, "gb18030", &input, true);
    try std.testing.expectEqualStrings("A\u{20AC}\u{4E02}\u{0080}\u{E7C7}\u{10000}", out.items);

    out.clearRetainingCapacity();
    try std.testing.expectError(error.DecodeInvalid, decode(gpa, &out, "gb18030", &[_]u8{0xFF}, true));
    out.clearRetainingCapacity();
    try decode(gpa, &out, "gb18030", &[_]u8{0xFF}, false);
    try std.testing.expectEqualStrings("\u{FFFD}", out.items);
}

test "gb18030 SIMD ASCII fast path preserves alignment, fatal errors, and OOM safety" {
    const gpa = std.testing.allocator;
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(gpa);

    // Pure ASCII lengths 0..35 across SIMD boundaries.
    var ascii_buf: [35]u8 = undefined;
    for (&ascii_buf, 0..) |*b, idx| b.* = @intCast('a' + (idx % 26));
    for (0..ascii_buf.len + 1) |len| {
        out.clearRetainingCapacity();
        try decode(gpa, &out, "gb18030", ascii_buf[0..len], true);
        try std.testing.expectEqualStrings(ascii_buf[0..len], out.items);
    }

    // Mixed ASCII + 2-byte + 4-byte + 0x80 across every SIMD lane offset.
    const seq = [_]u8{ 0x80, 0x81, 0x40, 0x81, 0x30, 0x81, 0x30 };
    for ([_]usize{ 0, 1, 15, 16, 17, 31, 32, 33 }) |prefix_len| {
        var buf: [64]u8 = undefined;
        @memset(buf[0..prefix_len], 'A');
        @memcpy(buf[prefix_len .. prefix_len + seq.len], &seq);
        const tail_start = prefix_len + seq.len;
        @memset(buf[tail_start .. tail_start + 18], 'Z');
        out.clearRetainingCapacity();
        try decode(gpa, &out, "gb18030", buf[0 .. tail_start + 18], true);

        var expected: std.ArrayListUnmanaged(u8) = .empty;
        defer expected.deinit(gpa);
        try expected.appendSlice(gpa, buf[0..prefix_len]);
        try expected.appendSlice(gpa, "\u{20AC}\u{4E02}\u{0080}");
        try expected.appendSlice(gpa, buf[tail_start .. tail_start + 18]);
        try std.testing.expectEqualStrings(expected.items, out.items);
    }

    // Fatal error after a 20-byte SIMD ASCII prefix must still report DecodeInvalid.
    const fatal_input = "01234567890123456789\xff";
    out.clearRetainingCapacity();
    try std.testing.expectError(error.DecodeInvalid, decode(gpa, &out, "gb18030", fatal_input, true));

    // OOM safety sweep.
    const OomCase = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var buf: std.ArrayListUnmanaged(u8) = .empty;
            defer buf.deinit(allocator);
            try decode(allocator, &buf, "gb18030", "0123456789abcdef0123456789abcdef", false);
            buf.clearRetainingCapacity();
            try decode(allocator, &buf, "gb18030", "0123456789abcdef01\x81\x30\x81\x300123456789abcdef", false);
        }
    };
    try std.testing.checkAllAllocationFailures(gpa, OomCase.run, .{});
}
