const std = @import("std");

/// A reference-counted, heap-allocated UTF-8 string backing the JavaScriptCore
/// `JSStringRef` C-API type. Unlike interpreter values (which live in the
/// Context arena), JSStrings have an explicit retain/release lifecycle because
/// the C API hands ownership across the boundary.
pub const JsString = struct {
    bytes: []u8,
    /// Lazily materialized UTF-16 storage for JSStringGetCharactersPtr.
    /// Published via acquire/release CAS so the borrowed pointer remains valid
    /// for the retained lifetime of this immutable string and is race-free
    /// across threads, while UTF-8-only C-API callers avoid allocating and
    /// transcoding UTF-16 altogether.
    utf16_ptr: std.atomic.Value(?[*]u16) = .init(null),
    utf16_len: usize,
    /// True when constructed from UTF-16/WTF-8 that may contain lone surrogates
    /// (in which case `bytes` substitutes U+FFFD and equality must compare UTF-16).
    has_unpaired_surrogate: bool = false,
    refcount: std.atomic.Value(usize),
    gpa: std.mem.Allocator,

    /// Create from engine bytes, which are **WTF-8**: a lone surrogate is a legal
    /// three-byte `ED xx xx` sequence there, and strict UTF-8 validation rejects
    /// it. Well-formed UTF-8 (the overwhelmingly common case) keeps the direct
    /// path; anything else is decoded to code units and handed to `createUtf16`,
    /// which already defines the lone-surrogate contract — keep the unit exactly,
    /// and substitute U+FFFD in the UTF-8 view a C caller reads. Genuinely
    /// malformed input still fails with `error.InvalidUtf8`.
    pub fn create(gpa: std.mem.Allocator, wtf8: []const u8) !*JsString {
        const utf16_len = utf8ValidatedUtf16Len(wtf8) orelse {
            const units = try wtf8ToUtf16Alloc(gpa, wtf8);
            defer gpa.free(units);
            return createUtf16(gpa, units);
        };
        const self = try gpa.create(JsString);
        errdefer gpa.destroy(self);
        const buf = try gpa.dupe(u8, wtf8);
        self.* = .{
            .bytes = buf,
            .utf16_ptr = .init(null),
            .utf16_len = utf16_len,
            .has_unpaired_surrogate = false,
            .refcount = .init(1),
            .gpa = gpa,
        };
        return self;
    }

    /// Create from raw UTF-16 code units. JavaScript strings may contain lone
    /// surrogates, so retain the original units exactly; the UTF-8 view uses
    /// U+FFFD for those units when a C caller requests UTF-8 conversion.
    pub fn createUtf16(gpa: std.mem.Allocator, units: []const u16) !*JsString {
        const self = try gpa.create(JsString);
        errdefer gpa.destroy(self);
        const utf16: ?[]u16 = if (units.len > 0) try gpa.dupe(u16, units) else null;
        errdefer if (utf16) |slice| gpa.free(slice);
        var has_unpaired = false;
        const bytes = try utf16ToUtf8ReplacingUnpaired(gpa, units, &has_unpaired);
        self.* = .{
            .bytes = bytes,
            .utf16_ptr = .init(if (utf16) |slice| slice.ptr else null),
            .utf16_len = units.len,
            .has_unpaired_surrogate = has_unpaired,
            .refcount = .init(1),
            .gpa = gpa,
        };
        return self;
    }

    pub fn retain(self: *JsString) *JsString {
        return self.tryRetain() orelse @panic("JSString refcount overflow");
    }

    pub fn tryRetain(self: *JsString) ?*JsString {
        var current = self.refcount.load(.monotonic);
        while (true) {
            if (current == std.math.maxInt(usize)) return null;
            if (self.refcount.cmpxchgWeak(current, current + 1, .monotonic, .monotonic)) |observed| {
                current = observed;
                continue;
            }
            return self;
        }
    }

    pub fn release(self: *JsString) void {
        const prev = self.refcount.fetchSub(1, .release);
        std.debug.assert(prev > 0);
        if (prev == 1) {
            _ = self.refcount.load(.acquire);
            self.gpa.free(self.bytes);
            if (self.utf16_ptr.load(.monotonic)) |ptr| {
                self.gpa.free(ptr[0..self.utf16_len]);
            }
            self.gpa.destroy(self);
        }
    }

    /// JSC's JSStringGetLength returns the number of UTF-16 code units. For
    /// ASCII this equals the byte length; astral code points count as 2.
    pub fn utf16Len(self: *const JsString) usize {
        return self.utf16_len;
    }

    /// Return the stable UTF-16 view, lazily transcoding from `self.bytes` on
    /// first request. Safe for concurrent callers via acquire/release CAS.
    pub fn utf16Slice(self: *JsString) std.mem.Allocator.Error![]const u16 {
        if (self.utf16_len == 0) return &.{};
        if (self.utf16_ptr.load(.acquire)) |ptr| return ptr[0..self.utf16_len];

        const buf = try self.gpa.alloc(u16, self.utf16_len);
        if (self.utf16_len == self.bytes.len) {
            // Pure ASCII: SIMD 16-wide zero-extension directly into UTF-16 (#473 / #1176).
            const Vec8 = @Vector(16, u8);
            const Vec16 = @Vector(16, u16);
            var i: usize = 0;
            while (i + 16 <= self.bytes.len) : (i += 16) {
                const v8: Vec8 = self.bytes[i..][0..16].*;
                const v16: Vec16 = v8;
                buf[i..][0..16].* = v16;
            }
            while (i < self.bytes.len) : (i += 1) buf[i] = self.bytes[i];
        } else {
            const written = std.unicode.utf8ToUtf16Le(buf, self.bytes) catch unreachable;
            std.debug.assert(written == self.utf16_len);
        }
        if (self.utf16_ptr.cmpxchgStrong(null, buf.ptr, .acq_rel, .acquire)) |existing| {
            self.gpa.free(buf);
            return existing.?[0..self.utf16_len];
        }
        return buf;
    }

    pub fn equals(self: *JsString, other: *JsString) bool {
        if (self == other) return true;
        if (self.utf16_len != other.utf16_len) return false;
        if (!self.has_unpaired_surrogate and !other.has_unpaired_surrogate) {
            return std.mem.eql(u8, self.bytes, other.bytes);
        }
        const a = self.utf16Slice() catch return false;
        const b = other.utf16Slice() catch return false;
        return std.mem.eql(u16, a, b);
    }
};

/// Single-pass UTF-8 validation + UTF-16 code-unit count. Returns `null` if
/// `bytes` is not valid UTF-8 (including WTF-8 lone surrogates).
fn utf8ValidatedUtf16Len(bytes: []const u8) ?usize {
    const Vec = @Vector(16, u8);
    const high_bit: Vec = @splat(0x80);
    const zero: Vec = @splat(0);
    var i: usize = 0;
    while (i + 16 <= bytes.len) : (i += 16) {
        const chunk: Vec = bytes[i..][0..16].*;
        if (@reduce(.Or, (chunk & high_bit) != zero)) break;
    }
    while (i < bytes.len and bytes[i] < 0x80) : (i += 1) {}
    if (i == bytes.len) return bytes.len;

    if (!std.unicode.utf8ValidateSlice(bytes[i..])) return null;
    var units: usize = i;
    while (i < bytes.len) {
        const b = bytes[i];
        if (b < 0x80) {
            units += 1;
            i += 1;
        } else if (b < 0xE0) {
            units += 1;
            i += 2;
        } else if (b < 0xF0) {
            units += 1;
            i += 3;
        } else {
            units += 2;
            i += 4;
        }
    }
    return units;
}

/// Decode WTF-8 to UTF-16 code units. Identical to UTF-8 decoding except that a
/// three-byte sequence encoding U+D800..U+DFFF yields that lone surrogate as one
/// unit instead of being rejected. Astral code points still become a pair.
fn wtf8ToUtf16Alloc(gpa: std.mem.Allocator, wtf8: []const u8) ![]u16 {
    var units: std.ArrayListUnmanaged(u16) = .empty;
    errdefer units.deinit(gpa);
    try units.ensureTotalCapacity(gpa, wtf8.len);

    var i: usize = 0;
    while (i < wtf8.len) {
        const lead = wtf8[i];
        const seq_len: usize = if (lead < 0x80) 1 else if (lead >= 0xC2 and lead <= 0xDF)
            2
        else if (lead >= 0xE0 and lead <= 0xEF)
            3
        else if (lead >= 0xF0 and lead <= 0xF4)
            4
        else
            return error.InvalidUtf8;
        if (i + seq_len > wtf8.len) return error.InvalidUtf8;
        for (wtf8[i + 1 .. i + seq_len]) |continuation| {
            if (continuation & 0xC0 != 0x80) return error.InvalidUtf8;
        }

        const codepoint: u21 = switch (seq_len) {
            1 => lead,
            2 => (@as(u21, lead & 0x1F) << 6) | (wtf8[i + 1] & 0x3F),
            3 => (@as(u21, lead & 0x0F) << 12) | (@as(u21, wtf8[i + 1] & 0x3F) << 6) |
                (wtf8[i + 2] & 0x3F),
            else => (@as(u21, lead & 0x07) << 18) | (@as(u21, wtf8[i + 1] & 0x3F) << 12) |
                (@as(u21, wtf8[i + 2] & 0x3F) << 6) | (wtf8[i + 3] & 0x3F),
        };
        if (seq_len == 3 and codepoint < 0x800) return error.InvalidUtf8; // overlong
        if (seq_len == 4 and (codepoint < 0x10000 or codepoint > 0x10FFFF)) return error.InvalidUtf8;

        if (codepoint <= 0xFFFF) {
            try units.append(gpa, @intCast(codepoint));
        } else {
            const offset = codepoint - 0x10000;
            try units.append(gpa, @intCast(0xD800 + (offset >> 10)));
            try units.append(gpa, @intCast(0xDC00 + (offset & 0x3FF)));
        }
        i += seq_len;
    }
    return units.toOwnedSlice(gpa);
}

fn narrowAsciiUtf16ToUtf8(dst: []u8, src: []const u16) void {
    std.debug.assert(dst.len == src.len);
    const Vec16 = @Vector(16, u16);
    const Vec8 = @Vector(16, u8);
    var i: usize = 0;
    while (i + 16 <= src.len) : (i += 16) {
        const v16: Vec16 = src[i..][0..16].*;
        const v8: Vec8 = @truncate(v16);
        dst[i..][0..16].* = v8;
    }
    while (i < src.len) : (i += 1) dst[i] = @truncate(src[i]);
}

/// Convert UTF-16 code units to UTF-8 replacing unpaired surrogates with U+FFFD
/// in a single exact-sized allocation (#473 / #495 / #1176).
fn utf16ToUtf8ReplacingUnpaired(gpa: std.mem.Allocator, units: []const u16, has_unpaired: *bool) ![]u8 {
    has_unpaired.* = false;
    if (units.len == 0) return try gpa.alloc(u8, 0);

    // 1. SIMD 16-wide scan for pure-ASCII prefix.
    const Vec16 = @Vector(16, u16);
    const non_ascii_mask: Vec16 = @splat(0xff80);
    const zero: Vec16 = @splat(0);
    var ascii_prefix: usize = 0;
    while (ascii_prefix + 16 <= units.len) : (ascii_prefix += 16) {
        const chunk: Vec16 = units[ascii_prefix..][0..16].*;
        if (@reduce(.Or, (chunk & non_ascii_mask) != zero)) break;
    }
    while (ascii_prefix < units.len and units[ascii_prefix] < 0x80) : (ascii_prefix += 1) {}

    // Pure-ASCII fast path: 1 exact allocation, SIMD narrow, zero scratch.
    if (ascii_prefix == units.len) {
        const out = try gpa.alloc(u8, units.len);
        narrowAsciiUtf16ToUtf8(out, units);
        return out;
    }

    // 2. Non-ASCII path: exact UTF-8 byte-length pass, then single exact allocation.
    var utf8_len: usize = ascii_prefix;
    var scan: usize = ascii_prefix;
    while (scan < units.len) {
        const u = units[scan];
        if (u < 0x80) {
            utf8_len += 1;
            scan += 1;
        } else if (u < 0x800) {
            utf8_len += 2;
            scan += 1;
        } else if (u >= 0xD800 and u <= 0xDBFF) {
            if (scan + 1 < units.len and units[scan + 1] >= 0xDC00 and units[scan + 1] <= 0xDFFF) {
                utf8_len += 4;
                scan += 2;
            } else {
                has_unpaired.* = true;
                utf8_len += 3; // U+FFFD
                scan += 1;
            }
        } else if (u >= 0xDC00 and u <= 0xDFFF) {
            has_unpaired.* = true;
            utf8_len += 3; // U+FFFD
            scan += 1;
        } else {
            utf8_len += 3;
            scan += 1;
        }
    }

    const out = try gpa.alloc(u8, utf8_len);
    if (ascii_prefix > 0) narrowAsciiUtf16ToUtf8(out[0..ascii_prefix], units[0..ascii_prefix]);

    var input: usize = ascii_prefix;
    var output: usize = ascii_prefix;
    while (input < units.len) {
        const first = units[input];
        if (first < 0x80) {
            out[output] = @truncate(first);
            output += 1;
            input += 1;
        } else if (first < 0x800) {
            out[output] = @intCast(0xC0 | (first >> 6));
            out[output + 1] = @intCast(0x80 | (first & 0x3F));
            output += 2;
            input += 1;
        } else if (first >= 0xD800 and first <= 0xDBFF) {
            if (input + 1 < units.len and units[input + 1] >= 0xDC00 and units[input + 1] <= 0xDFFF) {
                const high: u32 = first - 0xD800;
                const low: u32 = units[input + 1] - 0xDC00;
                const cp: u32 = 0x10000 + (high << 10) + low;
                out[output] = @intCast(0xF0 | (cp >> 18));
                out[output + 1] = @intCast(0x80 | ((cp >> 12) & 0x3F));
                out[output + 2] = @intCast(0x80 | ((cp >> 6) & 0x3F));
                out[output + 3] = @intCast(0x80 | (cp & 0x3F));
                output += 4;
                input += 2;
            } else {
                out[output] = 0xEF;
                out[output + 1] = 0xBF;
                out[output + 2] = 0xBD;
                output += 3;
                input += 1;
            }
        } else if (first >= 0xDC00 and first <= 0xDFFF) {
            out[output] = 0xEF;
            out[output + 1] = 0xBF;
            out[output + 2] = 0xBD;
            output += 3;
            input += 1;
        } else {
            out[output] = @intCast(0xE0 | (first >> 12));
            out[output + 1] = @intCast(0x80 | ((first >> 6) & 0x3F));
            out[output + 2] = @intCast(0x80 | (first & 0x3F));
            output += 3;
            input += 1;
        }
    }
    std.debug.assert(output == utf8_len);
    return out;
}

test "JSString retain/release is atomic across threads" {
    const s = try JsString.create(std.testing.allocator, "thread-safe string");
    defer s.release();

    const iterations = 10_000;
    const Worker = struct {
        fn run(str: *JsString) void {
            for (0..iterations) |_| {
                const held = str.retain();
                if (held.bytes.len == 0) @panic("lost JSString bytes");
                if (!std.mem.eql(u16, held.utf16Slice() catch @panic("oom"), std.unicode.utf8ToUtf16LeStringLiteral("thread-safe string")))
                    @panic("lost JSString UTF-16 backing");
                held.release();
            }
        }
    };

    var threads: [4]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, Worker.run, .{s});
    for (threads) |t| t.join();

    try std.testing.expectEqual(@as(usize, 1), s.refcount.load(.acquire));
    try std.testing.expectEqual(@as(usize, 18), s.utf16Len());
}

test "JSString rejects invalid UTF-8 before unchecked length walks" {
    try std.testing.expectError(error.InvalidUtf8, JsString.create(std.testing.allocator, "bad\xc0utf8"));
}

test "JSString preserves raw UTF-16 including lone surrogates" {
    const units = [_]u16{ 'A', 0xD83D, 0xDE00, 0xD800, 'Z' };
    const s = try JsString.createUtf16(std.testing.allocator, &units);
    defer s.release();
    try std.testing.expectEqualSlices(u16, &units, try s.utf16Slice());
    try std.testing.expectEqualStrings("A😀�Z", s.bytes);
}

test "JSString retain refuses refcount overflow" {
    const s = try JsString.create(std.testing.allocator, "overflow");
    defer s.release();
    s.refcount.store(std.math.maxInt(usize), .release);
    try std.testing.expect(s.tryRetain() == null);
    try std.testing.expectEqual(std.math.maxInt(usize), s.refcount.load(.acquire));
    s.refcount.store(1, .release);
}

test "JSString accepts WTF-8 lone surrogates from the engine" {
    // The engine stores '\ud800' as the three-byte WTF-8 sequence ED A0 80.
    const s = try JsString.create(std.testing.allocator, "A\xed\xa0\x80Z");
    defer s.release();
    try std.testing.expectEqualSlices(u16, &[_]u16{ 'A', 0xD800, 'Z' }, try s.utf16Slice());
    try std.testing.expectEqualStrings("A\u{FFFD}Z", s.bytes);
    try std.testing.expectEqual(@as(usize, 3), s.utf16Len());
}

test "JSString WTF-8 ingress keeps astral pairs and rejects malformed bytes" {
    const astral = try JsString.create(std.testing.allocator, "\xf0\x9f\x98\x80");
    defer astral.release();
    try std.testing.expectEqualSlices(u16, &[_]u16{ 0xD83D, 0xDE00 }, try astral.utf16Slice());

    // A surrogate PAIR spelled as two WTF-8 sequences stays two units.
    const paired = try JsString.create(std.testing.allocator, "\xed\xa0\xbd\xed\xb8\x80");
    defer paired.release();
    try std.testing.expectEqualSlices(u16, &[_]u16{ 0xD83D, 0xDE00 }, try paired.utf16Slice());

    try std.testing.expectError(error.InvalidUtf8, JsString.create(std.testing.allocator, "\xed\xa0"));
    try std.testing.expectError(error.InvalidUtf8, JsString.create(std.testing.allocator, "\xed\xa0\x41"));
}

test "JSString SIMD ASCII and mixed UTF-16 transcoding across edge lengths and OOM (#473 / #1176)" {
    const alloc = std.testing.allocator;

    // Pure ASCII across SIMD boundary lengths (0, 1, 15, 16, 17, 31, 32, 33, 131).
    const lengths = [_]usize{ 0, 1, 15, 16, 17, 31, 32, 33, 131 };
    for (lengths) |n| {
        const u16_in = try alloc.alloc(u16, n);
        defer alloc.free(u16_in);
        const u8_exp = try alloc.alloc(u8, n);
        defer alloc.free(u8_exp);
        for (0..n) |i| {
            const ch: u8 = @intCast(0x20 + (i % 95));
            u16_in[i] = ch;
            u8_exp[i] = ch;
        }
        const s1 = try JsString.createUtf16(alloc, u16_in);
        defer s1.release();
        try std.testing.expect(!s1.has_unpaired_surrogate);
        try std.testing.expectEqualStrings(u8_exp, s1.bytes);
        try std.testing.expectEqualSlices(u16, u16_in, try s1.utf16Slice());

        const s2 = try JsString.create(alloc, u8_exp);
        defer s2.release();
        try std.testing.expectEqualSlices(u16, u16_in, try s2.utf16Slice());
        try std.testing.expect(s1.equals(s2));
    }

    // Long ASCII prefix (>16) followed by 2-byte, 3-byte, surrogate pair, high-high-low, trailing lone high, lone low.
    const complex = [_]u16{
        '0', '1', '2', '3', '4', '5', '6', '7', '8', '9', 'a', 'b', 'c', 'd', 'e', 'f', 'g', 'h',
        0x00e9, // é
        0x4e2d, // 中
        0xD83D, 0xDE80, // 🚀
        0xD800, 0xD83D, 0xDE00, // lone high + 😀
        0xDC00, // lone low
        0xD801, // trailing lone high
    };
    const sc = try JsString.createUtf16(alloc, &complex);
    defer sc.release();
    try std.testing.expect(sc.has_unpaired_surrogate);
    try std.testing.expectEqualSlices(u16, &complex, try sc.utf16Slice());
    try std.testing.expectEqualStrings("0123456789abcdefghé中🚀\u{FFFD}😀\u{FFFD}\u{FFFD}", sc.bytes);

    // Exhaustive OOM safety across createUtf16 + create + utf16Slice.
    const OomCheck = struct {
        fn run(a: std.mem.Allocator, u16s: []const u16) !void {
            const a1 = try JsString.createUtf16(a, u16s);
            defer a1.release();
            const a2 = try JsString.create(a, "0123456789abcdefghijk");
            defer a2.release();
            _ = try a2.utf16Slice();
        }
    };
    try std.testing.checkAllAllocationFailures(alloc, OomCheck.run, .{&complex});
}
