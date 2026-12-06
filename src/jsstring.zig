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
            // Pure ASCII: zero-extend bytes directly.
            for (self.bytes, buf) |b, *dst| dst.* = b;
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

fn utf16ToUtf8ReplacingUnpaired(gpa: std.mem.Allocator, units: []const u16, has_unpaired: *bool) ![]u8 {
    has_unpaired.* = false;
    const max_len = try std.math.mul(usize, units.len, 3);
    const scratch = try gpa.alloc(u8, max_len);
    defer gpa.free(scratch);

    var input: usize = 0;
    var output: usize = 0;
    while (input < units.len) {
        const first = units[input];
        var codepoint: u21 = first;
        if (first >= 0xD800 and first <= 0xDBFF) {
            if (input + 1 < units.len and units[input + 1] >= 0xDC00 and units[input + 1] <= 0xDFFF) {
                const high: u32 = first - 0xD800;
                const low: u32 = units[input + 1] - 0xDC00;
                codepoint = @intCast(0x10000 + (high << 10) + low);
                input += 1;
            } else {
                has_unpaired.* = true;
                codepoint = 0xFFFD;
            }
        } else if (first >= 0xDC00 and first <= 0xDFFF) {
            has_unpaired.* = true;
            codepoint = 0xFFFD;
        }

        var encoded: [4]u8 = undefined;
        const encoded_len = std.unicode.utf8Encode(codepoint, &encoded) catch unreachable;
        @memcpy(scratch[output .. output + encoded_len], encoded[0..encoded_len]);
        output += encoded_len;
        input += 1;
    }
    return gpa.dupe(u8, scratch[0..output]);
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
