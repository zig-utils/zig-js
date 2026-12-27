const std = @import("std");
const builtin = @import("builtin");

/// A reference-counted, heap-allocated UTF-8 string backing the JavaScriptCore
/// `JSStringRef` C-API type. Unlike interpreter values (which live in the
/// Context arena), JSStrings have an explicit retain/release lifecycle because
/// the C API hands ownership across the boundary.
pub const JsString = struct {
    /// Inline small-string buffer capacity. Heap-pinned `JsString` instances
    /// (`JSStringRef`) store strings `<= inline_byte_cap` UTF-8 bytes inline,
    /// cutting `create()` from 2 -> 1 allocation and valid `createUtf16()`
    /// from 3 -> 1 allocation (#495 / #473 / #1280).
    pub const inline_byte_cap: usize = 32;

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
    /// True when `bytes` is a separate heap allocation that must be freed on
    /// `release()`; false when `bytes` slices `inline_bytes`.
    owns_heap_bytes: bool = false,
    refcount: std.atomic.Value(usize),
    gpa: std.mem.Allocator,
    inline_bytes: [inline_byte_cap]u8 = undefined,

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
        self.* = .{
            .bytes = &.{},
            .utf16_ptr = .init(null),
            .utf16_len = utf16_len,
            .has_unpaired_surrogate = false,
            .owns_heap_bytes = false,
            .refcount = .init(1),
            .gpa = gpa,
        };
        if (wtf8.len <= inline_byte_cap) {
            if (wtf8.len != 0) @memcpy(self.inline_bytes[0..wtf8.len], wtf8);
            self.bytes = self.inline_bytes[0..wtf8.len];
        } else {
            self.bytes = try gpa.dupe(u8, wtf8);
            self.owns_heap_bytes = true;
        }
        return self;
    }

    /// Create from raw UTF-16 code units. JavaScript strings may contain lone
    /// surrogates, so retain the original units eagerly when unpaired surrogates
    /// are present; well-formed UTF-16 defers UTF-16 backing to `utf16Slice()`
    /// and stores short UTF-8 inline (#495 / #473 / #1280).
    pub fn createUtf16(gpa: std.mem.Allocator, units: []const u16) !*JsString {
        const scan = scanUtf16ForUtf8(units);
        const self = try gpa.create(JsString);
        errdefer gpa.destroy(self);

        const utf16_slice: ?[]u16 = if (scan.has_unpaired and units.len > 0)
            try gpa.dupe(u16, units)
        else
            null;
        errdefer if (utf16_slice) |slice| gpa.free(slice);

        self.* = .{
            .bytes = &.{},
            .utf16_ptr = .init(if (utf16_slice) |slice| slice.ptr else null),
            .utf16_len = units.len,
            .has_unpaired_surrogate = scan.has_unpaired,
            .owns_heap_bytes = false,
            .refcount = .init(1),
            .gpa = gpa,
        };
        if (scan.utf8_len <= inline_byte_cap) {
            const dst = self.inline_bytes[0..scan.utf8_len];
            encodeUtf16ToUtf8Into(dst, units, scan.ascii_prefix);
            self.bytes = dst;
        } else {
            const out = try gpa.alloc(u8, scan.utf8_len);
            encodeUtf16ToUtf8Into(out, units, scan.ascii_prefix);
            self.bytes = out;
            self.owns_heap_bytes = true;
        }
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
            if (self.owns_heap_bytes) self.gpa.free(self.bytes);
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
            // `utf8ToUtf16Le` writes little-endian u16 values; convert to native
            // endianness on big-endian hosts (#103).
            if (comptime builtin.cpu.arch.endian() == .big) {
                for (buf) |*unit| unit.* = @byteSwap(unit.*);
            }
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
        if (self.has_unpaired_surrogate != other.has_unpaired_surrogate) return false;
        if (!self.has_unpaired_surrogate and !other.has_unpaired_surrogate) {
            return std.mem.eql(u8, self.bytes, other.bytes);
        }
        if (self.utf16_len == 0) return true;
        // `createUtf16` eagerly retains UTF-16 storage whenever
        // `has_unpaired_surrogate` is true, so comparison never allocates or
        // risks swallowing OOM as `false` (#103).
        const a = self.utf16_ptr.load(.acquire).?[0..self.utf16_len];
        const b = other.utf16_ptr.load(.acquire).?[0..other.utf16_len];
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

const Utf16ScanInfo = struct {
    ascii_prefix: usize,
    utf8_len: usize,
    has_unpaired: bool,
};

/// Single-pass SIMD ASCII prefix + exact UTF-8 byte-length and lone-surrogate
/// scanner over UTF-16 code units (#473 / #495 / #1280).
fn scanUtf16ForUtf8(units: []const u16) Utf16ScanInfo {
    if (units.len == 0) return .{ .ascii_prefix = 0, .utf8_len = 0, .has_unpaired = false };

    const Vec16 = @Vector(16, u16);
    const non_ascii_mask: Vec16 = @splat(0xff80);
    const zero: Vec16 = @splat(0);
    var ascii_prefix: usize = 0;
    while (ascii_prefix + 16 <= units.len) : (ascii_prefix += 16) {
        const chunk: Vec16 = units[ascii_prefix..][0..16].*;
        if (@reduce(.Or, (chunk & non_ascii_mask) != zero)) break;
    }
    while (ascii_prefix < units.len and units[ascii_prefix] < 0x80) : (ascii_prefix += 1) {}
    if (ascii_prefix == units.len) {
        return .{ .ascii_prefix = units.len, .utf8_len = units.len, .has_unpaired = false };
    }

    var utf8_len: usize = ascii_prefix;
    var has_unpaired = false;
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
                has_unpaired = true;
                utf8_len += 3; // U+FFFD
                scan += 1;
            }
        } else if (u >= 0xDC00 and u <= 0xDFFF) {
            has_unpaired = true;
            utf8_len += 3; // U+FFFD
            scan += 1;
        } else {
            utf8_len += 3;
            scan += 1;
        }
    }
    return .{ .ascii_prefix = ascii_prefix, .utf8_len = utf8_len, .has_unpaired = has_unpaired };
}

/// Encode `units` into an exact-sized `out` buffer (either inline or heap),
/// replacing unpaired surrogates with U+FFFD (#473 / #495 / #1280).
fn encodeUtf16ToUtf8Into(out: []u8, units: []const u16, ascii_prefix: usize) void {
    if (units.len == 0) return;
    if (ascii_prefix == units.len) {
        narrowAsciiUtf16ToUtf8(out, units);
        return;
    }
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
    std.debug.assert(output == out.len);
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

test "JSString inline SSO reduces create() to 1 alloc and valid createUtf16() to 1 alloc, with TSan lazy UTF-16 (#495 / #1280)" {
    const Counter = struct {
        child: std.mem.Allocator,
        allocs: std.atomic.Value(usize) = .init(0),
        frees: std.atomic.Value(usize) = .init(0),

        fn rawAlloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const ptr = self.child.rawAlloc(len, alignment, ret_addr) orelse return null;
            _ = self.allocs.fetchAdd(1, .acq_rel);
            return ptr;
        }
        fn rawResize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.child.rawResize(memory, alignment, new_len, ret_addr);
        }
        fn rawRemap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.child.rawRemap(memory, alignment, new_len, ret_addr);
        }
        fn rawFree(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.child.rawFree(memory, alignment, ret_addr);
            _ = self.frees.fetchAdd(1, .acq_rel);
        }
        const vtable: std.mem.Allocator.VTable = .{
            .alloc = rawAlloc,
            .resize = rawResize,
            .remap = rawRemap,
            .free = rawFree,
        };
        fn allocator(self: *@This()) std.mem.Allocator {
            return .{ .ptr = self, .vtable = &vtable };
        }
    };

    var cnt = Counter{ .child = std.testing.allocator };
    const a = cnt.allocator();

    // 1. Short UTF-8 (<=32B): 1 alloc (was 2), 1 free (was 2).
    {
        const s = try JsString.create(a, "prototype");
        defer s.release();
        try std.testing.expectEqual(@as(usize, 1), cnt.allocs.load(.acquire));
        try std.testing.expect(!s.owns_heap_bytes);
        try std.testing.expectEqualStrings("prototype", s.bytes);
        try std.testing.expectEqual(@as(usize, 9), s.utf16Len());
    }
    try std.testing.expectEqual(@as(usize, 1), cnt.frees.load(.acquire));

    // 2. Short valid UTF-16 (<=32 UTF-8 bytes, no lone surrogates): 1 alloc (was 3)!
    cnt.allocs.store(0, .release);
    cnt.frees.store(0, .release);
    {
        const u16_prop = [_]u16{ 'l', 'e', 'n', 'g', 't', 'h' };
        const s = try JsString.createUtf16(a, &u16_prop);
        defer s.release();
        try std.testing.expectEqual(@as(usize, 1), cnt.allocs.load(.acquire));
        try std.testing.expect(!s.owns_heap_bytes);
        try std.testing.expect(s.utf16_ptr.load(.acquire) == null);
        try std.testing.expectEqualStrings("length", s.bytes);

        // Concurrent lazy utf16Slice() materialization across 4 threads (TSan check).
        const Worker = struct {
            str: *JsString,
            failed: std.atomic.Value(bool) = .init(false),
            fn run(self: *@This()) void {
                const slice = self.str.utf16Slice() catch {
                    self.failed.store(true, .release);
                    return;
                };
                if (!std.mem.eql(u16, slice, &[_]u16{ 'l', 'e', 'n', 'g', 't', 'h' })) {
                    self.failed.store(true, .release);
                }
            }
        };
        var ws: [4]Worker = undefined;
        var ts: [4]std.Thread = undefined;
        for (0..4) |t| {
            ws[t] = .{ .str = s };
            ts[t] = try std.Thread.spawn(.{}, Worker.run, .{&ws[t]});
        }
        for (&ts) |t| t.join();
        for (&ws) |*w| try std.testing.expect(!w.failed.load(.acquire));
    }
    try std.testing.expectEqual(cnt.allocs.load(.acquire), cnt.frees.load(.acquire));

    // 3. Short lone-surrogate UTF-16: 2 allocs (struct + exact UTF-16), inline UTF-8!
    cnt.allocs.store(0, .release);
    cnt.frees.store(0, .release);
    {
        const lone = [_]u16{ 'a', 0xD800, 'b' };
        const s = try JsString.createUtf16(a, &lone);
        defer s.release();
        try std.testing.expectEqual(@as(usize, 2), cnt.allocs.load(.acquire));
        try std.testing.expect(!s.owns_heap_bytes);
        try std.testing.expect(s.has_unpaired_surrogate);
        try std.testing.expectEqualSlices(u16, &lone, try s.utf16Slice());
    }
    try std.testing.expectEqual(@as(usize, 2), cnt.frees.load(.acquire));

    // 4. Boundary 32B inline vs 33B heap.
    cnt.allocs.store(0, .release);
    cnt.frees.store(0, .release);
    {
        const s32 = try JsString.create(a, "01234567890123456789012345678901");
        defer s32.release();
        try std.testing.expectEqual(@as(usize, 1), cnt.allocs.load(.acquire));
        try std.testing.expect(!s32.owns_heap_bytes);

        const s33 = try JsString.create(a, "012345678901234567890123456789012");
        defer s33.release();
        try std.testing.expectEqual(@as(usize, 3), cnt.allocs.load(.acquire)); // +2 for heap-backed 33B string
        try std.testing.expect(s33.owns_heap_bytes);
        try std.testing.expectEqualStrings("012345678901234567890123456789012", s33.bytes);
    }
    try std.testing.expectEqual(cnt.allocs.load(.acquire), cnt.frees.load(.acquire));
}
