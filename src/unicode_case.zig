//! Unicode case mapping for String.prototype.to{Upper,Lower}Case.
//!
//! ECMAScript defines these via the Unicode `SpecialCasing.txt` full mappings
//! (locale-independent) layered on the simple 1:1 mappings from
//! `UnicodeData.txt`. The tables in `unicode_case_data.zig` are generated
//! directly from those files (see tools/gen_case.ts), so coverage is the full
//! Unicode range. The only conditional mapping ECMAScript keeps is Final_Sigma,
//! which we evaluate from surrounding context here; all other conditional
//! (locale-specific) SpecialCasing entries are intentionally excluded.

const std = @import("std");
const data = @import("unicode_case_data.zig");

pub const Codepoint = u21;

/// Up to three codepoints (the longest full upper mapping is 3, e.g. ﬃ→FFI).
pub const Mapped = struct {
    cps: [3]Codepoint = .{ 0, 0, 0 },
    len: u8 = 0,
};

/// Binary search a sorted `Pair` table; returns the mapping or null.
fn lookupPair(table: []const data.Pair, cp: Codepoint) ?Codepoint {
    var lo: usize = 0;
    var hi: usize = table.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const e = table[mid];
        if (cp < e.cp) {
            hi = mid;
        } else if (cp > e.cp) {
            lo = mid + 1;
        } else return e.to;
    }
    return null;
}

/// Binary search a sorted `Full` table; returns the entry or null.
fn lookupFull(table: []const data.Full, cp: Codepoint) ?data.Full {
    var lo: usize = 0;
    var hi: usize = table.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const e = table[mid];
        if (cp < e.cp) {
            hi = mid;
        } else if (cp > e.cp) {
            lo = mid + 1;
        } else return e;
    }
    return null;
}

/// Simple (1:1) uppercase mapping. Returns cp unchanged when uncased.
pub fn simpleUpper(cp: Codepoint) Codepoint {
    if (cp < 0x80) return asciiMapped(@intCast(cp), .upper);
    return lookupPair(&data.simple_upper, cp) orelse cp;
}

/// Simple (1:1) lowercase mapping. Returns cp unchanged when uncased.
pub fn simpleLower(cp: Codepoint) Codepoint {
    if (cp < 0x80) return asciiMapped(@intCast(cp), .lower);
    return lookupPair(&data.simple_lower, cp) orelse cp;
}

fn toMapped(f: data.Full) Mapped {
    return .{ .cps = .{ f.a, f.b, f.c }, .len = f.len };
}

/// Full (1:N) uppercase mapping; falls back to the simple mapping.
fn fullUpper(cp: Codepoint) Mapped {
    if (lookupFull(&data.full_upper, cp)) |f| return toMapped(f);
    return .{ .cps = .{ simpleUpper(cp), 0, 0 }, .len = 1 };
}

/// Cased property — used by the Final_Sigma context scan. UnicodeData encodes
/// it via the simple mappings: a character with an upper or lower mapping is
/// cased, as is one that is itself the target of a mapping (already upper/lower).
fn isCased(cp: Codepoint) bool {
    return switch (cp) {
        'A'...'Z', 'a'...'z' => true,
        0xAA, 0xB5, 0xBA => true,
        0xC0...0xD6, 0xD8...0xF6, 0xF8...0x1FF => true,
        0x200...0x24F => true, // Latin Extended-A/B
        0x250...0x2AF => true, // IPA Extensions (Ll)
        0x370...0x3FF => true, // Greek
        0x400...0x52F => true, // Cyrillic
        0x531...0x556, 0x561...0x587 => true, // Armenian
        0x10A0...0x10FF => true, // Georgian
        0x1E00...0x1FFF => true, // Latin/Greek Extended Additional
        0x2C00...0x2D2F => true, // Glagolitic / Georgian Supplement
        0xFB00...0xFB17 => true, // Latin/Armenian ligatures
        0xFF21...0xFF3A, 0xFF41...0xFF5A => true, // fullwidth Latin
        0x1D400...0x1D7CB => true, // mathematical alphanumeric symbols
        else => false,
    };
}

/// Combining marks / MidLetter chars are transparent to the Final_Sigma scan.
/// Per Unicode DerivedCoreProperties `Case_Ignorable`, ASCII hyphen-minus
/// (U+002D, Pd) and Unicode space characters (U+2000..U+200A, Zs) are NOT
/// Case_Ignorable; only format characters (U+200B..U+200F, Cf) are.
fn isCaseIgnorable(cp: Codepoint) bool {
    return switch (cp) {
        0x27, 0x2E, 0x2019, 0xB7, 0x387 => true, // MidLetter apostrophes / middots / full stop
        0xAD, 0x55A, 0x180E => true,
        0x300...0x36F => true, // combining diacritical marks
        0x2B0...0x2FF => true, // spacing modifier letters (incl. 0x2BC ʼ)
        0x483...0x489 => true, // Cyrillic combining marks
        0x591...0x5BD, 0x5BF, 0x5C1, 0x5C2 => true, // Hebrew points
        0x1D165...0x1D169, 0x1D16D...0x1D172, 0x1D242...0x1D244 => true, // musical combining marks
        0x1AB0...0x1AFF, 0x1DC0...0x1DFF => true, // combining marks extended
        0x200B...0x200F => true, // format characters (Cf)
        0xFE20...0xFE2F => true, // combining half marks
        else => false,
    };
}

const Case = enum { upper, lower };

/// Map `s` (UTF-8) to upper/lowercase, allocating the result on `alloc`.
/// Default (non-locale) case mapping of an ASCII byte. Within ASCII the mapping
/// is 1:1 and stays ASCII, so these bytes need no decode, table lookup, or
/// re-encode. The locale-sensitive Turkic and Lithuanian mappings have their own
/// entry points and never reach here.
inline fn asciiMapped(b: u8, comptime which: Case) u8 {
    return switch (which) {
        .upper => if (b >= 'a' and b <= 'z') b - ('a' - 'A') else b,
        .lower => if (b >= 'A' and b <= 'Z') b + ('a' - 'A') else b,
    };
}

const SimdVec = @Vector(16, u8);
const simd_hi_bit: SimdVec = @splat(0x80);
const simd_zero: SimdVec = @splat(0);
const simd_case_bit: SimdVec = @splat(0x20);

/// Map a 16-byte pure-ASCII chunk to upper or lower case in a single SIMD step.
inline fn mapAsciiChunk16(chunk: SimdVec, comptime which: Case) SimdVec {
    const lo_bound: SimdVec = @splat(if (which == .upper) 'a' else 'A');
    const hi_bound: SimdVec = @splat(if (which == .upper) 'z' else 'Z');
    const in_range = (chunk >= lo_bound) & (chunk <= hi_bound);
    const delta = @select(u8, in_range, simd_case_bit, simd_zero);
    return chunk ^ delta;
}

fn mapAlloc(alloc: std.mem.Allocator, s: []const u8, comptime which: Case) ![]u8 {
    if (s.len == 0) return &.{};

    // Fast path: allocate exact `s.len` once and convert pure-ASCII prefixes
    // 16 bytes at a time. If the entire input is ASCII we return `buf` directly
    // with zero ArrayList overhead; on the first non-ASCII byte we hand `buf`
    // off into `ArrayListUnmanaged` with zero copying of the mapped prefix.
    const buf = try alloc.alloc(u8, s.len);
    var i: usize = 0;
    while (i + 16 <= s.len) {
        const chunk: SimdVec = s[i..][0..16].*;
        const non_ascii_mask: u16 = @bitCast((chunk & simd_hi_bit) != simd_zero);
        if (non_ascii_mask != 0) {
            const prefix = @ctz(non_ascii_mask);
            for (0..prefix) |k| buf[i + k] = asciiMapped(s[i + k], which);
            i += prefix;
            break;
        }
        buf[i..][0..16].* = mapAsciiChunk16(chunk, which);
        i += 16;
    } else {
        while (i < s.len and s[i] < 0x80) : (i += 1) {
            buf[i] = asciiMapped(s[i], which);
        }
        if (i == s.len) return buf;
    }

    var out: std.ArrayListUnmanaged(u8) = .fromOwnedSlice(buf);
    out.items.len = i;
    errdefer out.deinit(alloc);
    var enc_buf: [4]u8 = undefined;

    while (i < s.len) {
        if (s[i] < 0x80) {
            // Bulk-map contiguous ASCII runs inside mixed UTF-8 strings using 16-byte SIMD.
            while (i + 16 <= s.len) {
                const chunk: SimdVec = s[i..][0..16].*;
                const non_ascii_mask: u16 = @bitCast((chunk & simd_hi_bit) != simd_zero);
                if (non_ascii_mask != 0) {
                    const prefix = @ctz(non_ascii_mask);
                    if (prefix > 0) {
                        try out.ensureUnusedCapacity(alloc, prefix);
                        const dst = out.addManyAsSliceAssumeCapacity(prefix);
                        for (0..prefix) |k| dst[k] = asciiMapped(s[i + k], which);
                        i += prefix;
                    }
                    break;
                }
                try out.ensureUnusedCapacity(alloc, 16);
                out.addManyAsArrayAssumeCapacity(16).* = mapAsciiChunk16(chunk, which);
                i += 16;
            }
            while (i < s.len and s[i] < 0x80) : (i += 1) {
                try out.append(alloc, asciiMapped(s[i], which));
            }
            continue;
        }
        const seq = std.unicode.utf8ByteSequenceLength(s[i]) catch {
            try out.append(alloc, s[i]);
            i += 1;
            continue;
        };
        if (i + seq > s.len) {
            try out.append(alloc, s[i]);
            i += 1;
            continue;
        }
        const cp = std.unicode.utf8Decode(s[i .. i + seq]) catch {
            try out.append(alloc, s[i]);
            i += 1;
            continue;
        };

        switch (which) {
            .upper => {
                const m = fullUpper(cp);
                for (m.cps[0..m.len]) |mc| {
                    const n = std.unicode.utf8Encode(@intCast(mc), &enc_buf) catch 0;
                    try out.appendSlice(alloc, enc_buf[0..n]);
                }
            },
            .lower => {
                if (cp == 0x3A3) {
                    // Σ: Final_Sigma is the only conditional lower mapping kept.
                    const mc = finalSigma(s, i, i + seq);
                    const n = std.unicode.utf8Encode(@intCast(mc), &enc_buf) catch 0;
                    try out.appendSlice(alloc, enc_buf[0..n]);
                } else if (lookupFull(&data.full_lower, cp)) |f| {
                    const seq3 = [_]Codepoint{ f.a, f.b, f.c };
                    for (seq3[0..f.len]) |mc| {
                        const n = std.unicode.utf8Encode(@intCast(mc), &enc_buf) catch 0;
                        try out.appendSlice(alloc, enc_buf[0..n]);
                    }
                } else {
                    const n = std.unicode.utf8Encode(@intCast(simpleLower(cp)), &enc_buf) catch 0;
                    try out.appendSlice(alloc, enc_buf[0..n]);
                }
            },
        }
        i += seq;
    }
    return out.toOwnedSlice(alloc);
}

/// Final_Sigma: Σ lowercases to ς (U+03C2) when preceded by a cased letter and
/// not followed by one (case-ignorable chars are transparent); else σ (U+03C3).
fn finalSigma(s: []const u8, start: usize, after: usize) Codepoint {
    var before_cased = false;
    var j = start;
    while (j > 0) {
        const cp = prevCp(s, &j) orelse break;
        if (isCaseIgnorable(cp)) continue;
        before_cased = isCased(cp);
        break;
    }
    if (!before_cased) return 0x3C3; // σ — not preceded by a cased letter

    var k = after;
    while (k < s.len) {
        const seq = std.unicode.utf8ByteSequenceLength(s[k]) catch break;
        if (k + seq > s.len) break;
        const cp = std.unicode.utf8Decode(s[k .. k + seq]) catch break;
        k += seq;
        if (isCaseIgnorable(cp)) continue;
        if (isCased(cp)) return 0x3C3; // σ — followed by a cased letter
        break;
    }
    return 0x3C2; // ς — final position
}

/// Decode the codepoint ending just before `*j`, moving `*j` to its start.
fn prevCp(s: []const u8, j: *usize) ?Codepoint {
    var p = j.*;
    if (p == 0) return null;
    p -= 1;
    while (p > 0 and (s[p] & 0xC0) == 0x80) p -= 1;
    const seq = std.unicode.utf8ByteSequenceLength(s[p]) catch {
        j.* = p;
        return null;
    };
    if (p + seq != j.* or p + seq > s.len) {
        j.* = p;
        return null;
    }
    const cp = std.unicode.utf8Decode(s[p .. p + seq]) catch {
        j.* = p;
        return null;
    };
    j.* = p;
    return cp;
}

pub fn toUpper(alloc: std.mem.Allocator, s: []const u8) ![]u8 {
    return mapAlloc(alloc, s, .upper);
}

pub fn toLower(alloc: std.mem.Allocator, s: []const u8) ![]u8 {
    return mapAlloc(alloc, s, .lower);
}

test "ascii" {
    const a = std.testing.allocator;
    const u = try toUpper(a, "hello");
    defer a.free(u);
    try std.testing.expectEqualStrings("HELLO", u);
    const l = try toLower(a, "HeLLo");
    defer a.free(l);
    try std.testing.expectEqualStrings("hello", l);
}

test "latin-1" {
    const a = std.testing.allocator;
    const u = try toUpper(a, "àbÿ");
    defer a.free(u);
    try std.testing.expectEqualStrings("ÀBŸ", u);
}

test "sharp s and ligatures expand" {
    const a = std.testing.allocator;
    const u = try toUpper(a, "straße ﬁ");
    defer a.free(u);
    try std.testing.expectEqualStrings("STRASSE FI", u);
}

test "ffi ligature" {
    const a = std.testing.allocator;
    const u = try toUpper(a, "\u{FB03}");
    defer a.free(u);
    try std.testing.expectEqualStrings("FFI", u);
}

test "final sigma" {
    const a = std.testing.allocator;
    const l = try toLower(a, "ΟΔΟΣ"); // Σ at end → ς
    defer a.free(l);
    try std.testing.expectEqualStrings("οδος", l);
    const l2 = try toLower(a, "ΣΟ"); // Σ at start → σ
    defer a.free(l2);
    try std.testing.expectEqualStrings("σο", l2);
}

test "final sigma case-ignorable context" {
    const a = std.testing.allocator;
    const l = try toLower(a, "A\u{180E}\u{03A3}");
    defer a.free(l);
    try std.testing.expectEqualStrings("a\u{180E}\u{03C2}", l);

    const l2 = try toLower(a, "\u{1D4A2}\u{03A3}");
    defer a.free(l2);
    try std.testing.expectEqualStrings("\u{1D4A2}\u{03C2}", l2);

    const l3 = try toLower(a, "A.\u{03A3}");
    defer a.free(l3);
    try std.testing.expectEqualStrings("a.\u{03C2}", l3);
}

test "greek extended full upper" {
    const a = std.testing.allocator;
    // U+0390 → U+0399 U+0308 U+0301
    const u = try toUpper(a, "\u{0390}");
    defer a.free(u);
    try std.testing.expectEqualStrings("\u{0399}\u{0308}\u{0301}", u);
}

test "dotted capital I lowercases to two cps" {
    const a = std.testing.allocator;
    const l = try toLower(a, "\u{0130}");
    defer a.free(l);
    try std.testing.expectEqualStrings("\u{0069}\u{0307}", l);
}

test "greek and cyrillic simple" {
    const a = std.testing.allocator;
    const u = try toUpper(a, "αβ привет");
    defer a.free(u);
    try std.testing.expectEqualStrings("ΑΒ ПРИВЕТ", u);
}

test "SIMD ASCII case mapping matches scalar across all 128 ASCII bytes, alignments, mixed UTF-8, and OOM (#1181)" {
    const a = std.testing.allocator;

    // 1. Verify simpleUpper/simpleLower match lookup tables for all 128 ASCII code points.
    for (0..128) |b| {
        const cp: Codepoint = @intCast(b);
        try std.testing.expectEqual(lookupPair(&data.simple_upper, cp) orelse cp, simpleUpper(cp));
        try std.testing.expectEqual(lookupPair(&data.simple_lower, cp) orelse cp, simpleLower(cp));
    }

    // 2. Pure ASCII lengths 0..67 exercising 0, <16, 16, 32, 48, 64, and tails, including
    //    boundary bytes around 'A'-1 ('@'), 'Z'+1 ('['), 'a'-1 ('`'), 'z'+1 ('{'), 0x00, 0x7f.
    var all_ascii: [128]u8 = undefined;
    for (&all_ascii, 0..) |*slot, idx| slot.* = @intCast(idx);
    for (0..68) |len| {
        const slice = all_ascii[32 .. 32 + len];
        const u = try toUpper(a, slice);
        defer a.free(u);
        const l = try toLower(a, slice);
        defer a.free(l);
        try std.testing.expectEqual(len, u.len);
        try std.testing.expectEqual(len, l.len);
        for (slice, 0..) |ch, k| {
            try std.testing.expectEqual(asciiMapped(ch, .upper), u[k]);
            try std.testing.expectEqual(asciiMapped(ch, .lower), l[k]);
        }
    }
    const full_u = try toUpper(a, &all_ascii);
    defer a.free(full_u);
    const full_l = try toLower(a, &all_ascii);
    defer a.free(full_l);
    for (all_ascii, 0..) |ch, k| {
        try std.testing.expectEqual(asciiMapped(ch, .upper), full_u[k]);
        try std.testing.expectEqual(asciiMapped(ch, .lower), full_l[k]);
    }

    // 3. Mixed ASCII + expanding Unicode (ß, ﬃ) + Final_Sigma + malformed UTF-8 across every lane offset.
    for ([_]usize{ 0, 1, 15, 16, 17, 31, 32, 33 }) |prefix_len| {
        var input: std.ArrayListUnmanaged(u8) = .empty;
        defer input.deinit(a);
        for (0..prefix_len) |k| try input.append(a, @intCast(if (k % 2 == 0) 'a' + (k % 26) else 'A' + (k % 26)));
        try input.appendSlice(a, "straße ΟΔΟΣ ");
        try input.append(a, 0xff); // invalid UTF-8 preserved byte-for-byte
        try input.appendSlice(a, "AbCdEfGhIjKlMnOpQrStUvWxYz0123456789 \u{FB03}");

        const u = try toUpper(a, input.items);
        defer a.free(u);
        const l = try toLower(a, input.items);
        defer a.free(l);

        // Verify prefix and suffix mapped accurately alongside Unicode expansion & Final_Sigma.
        for (0..prefix_len) |k| {
            try std.testing.expectEqual(asciiMapped(input.items[k], .upper), u[k]);
            try std.testing.expectEqual(asciiMapped(input.items[k], .lower), l[k]);
        }
        try std.testing.expect(std.mem.indexOf(u8, u, "STRASSE ΟΔΟΣ \xffABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 FFI") != null);
        try std.testing.expect(std.mem.indexOf(u8, l, "straße οδος \xffabcdefghijklmnopqrstuvwxyz0123456789 \u{FB03}") != null);
    }

    // 4. OOM failure sweep guarantees zero leaks on both pure-ASCII and mixed handoff paths.
    const OomCase = struct {
        fn run(allocator: std.mem.Allocator) !void {
            const up1 = try toUpper(allocator, "0123456789abcdef0123456789abcdefXYZ");
            allocator.free(up1);
            const lo1 = try toLower(allocator, "0123456789ABCDEF0123456789ABCDEFxyz");
            allocator.free(lo1);
            const up2 = try toUpper(allocator, "0123456789abcdef01straße0123456789abcdef01\u{FB03}");
            allocator.free(up2);
            const lo2 = try toLower(allocator, "0123456789ABCDEF01ΟΔΟΣ0123456789ABCDEF01\u{0130}");
            allocator.free(lo2);
        }
    };
    try std.testing.checkAllAllocationFailures(a, OomCase.run, .{});
}

test "prevCp handles truncated UTF-8 before Sigma and hyphen/space break Final_Sigma" {
    const a = std.testing.allocator;
    // Truncated 4-byte lead before U+03A3 must not OOB-panic in prevCp.
    const trunc = try toLower(a, "\xF0\xCE\xA3");
    defer a.free(trunc);
    try std.testing.expectEqualStrings("\xF0\xCF\x83", trunc);

    // U+002D hyphen-minus and U+2000..U+200A spaces are not Case_Ignorable, so
    // they terminate a word for Final_Sigma.
    const hyphen = try toLower(a, "AΣ-B");
    defer a.free(hyphen);
    try std.testing.expectEqualStrings("aς-b", hyphen);

    const en_quad = try toLower(a, "AΣ\u{2000}B");
    defer a.free(en_quad);
    try std.testing.expectEqualStrings("aς\u{2000}b", en_quad);

    // Format characters like U+200C (ZWNJ) remain Case_Ignorable.
    const zwnj = try toLower(a, "AΣ\u{200C}B");
    defer a.free(zwnj);
    try std.testing.expectEqualStrings("aσ\u{200C}b", zwnj);
}
