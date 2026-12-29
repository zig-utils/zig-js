//! Unicode normalization core for String.prototype.normalize (NFC/NFD/NFKC/NFKD).
//!
//! Follows UAX #15: canonical/compatibility decomposition, canonical ordering,
//! then (for the composing forms) canonical composition. Hangul syllables are
//! (de)composed algorithmically; every other mapping, the combining classes, and
//! the primary-composite set come from the generated `unicode_normalize_data.zig`
//! table (built from the UCD by tools/gen_norm.ts).

const std = @import("std");
const data = @import("unicode_normalize_data.zig");

const Codepoint = u21;

pub const Form = enum { nfc, nfd, nfkc, nfkd };

// Hangul jamo/syllable constants (Unicode 3.12): algorithmic (de)composition.
const s_base: Codepoint = 0xAC00;
const l_base: Codepoint = 0x1100;
const v_base: Codepoint = 0x1161;
const t_base: Codepoint = 0x11A7;
const l_count: Codepoint = 19;
const v_count: Codepoint = 21;
const t_count: Codepoint = 28;
const n_count: Codepoint = v_count * t_count; // 588
const s_count: Codepoint = l_count * n_count; // 11172

inline fn canonicalCombiningClass(cp: Codepoint) u8 {
    // Lowest code point in Unicode with non-zero CCC is U+0300; lone surrogates
    // (WTF-8 U+D800..U+DFFF) always have CCC = 0.
    if (cp < 0x300 or (cp >= 0xD800 and cp <= 0xDFFF)) return 0;
    return data.canonicalCombiningClass(cp);
}

fn lookupDecomp(cp: Codepoint, compat: bool) ?data.DecompSeq {
    if (data.lookupCanonDecomp(cp)) |d| return d;
    if (compat) return data.lookupCompatDecomp(cp);
    return null;
}

/// Fast O(1) check for single-code-point strings: returns true when `cp` is
/// already normalized in `form` (never decomposes, so output equals input).
pub inline fn isSingleCodepointNormalized(cp: Codepoint, form: Form) bool {
    if (cp < 0xA0) return true;
    if ((form == .nfd or form == .nfkd) and cp >= s_base and cp < s_base + s_count) return false;
    return lookupDecomp(cp, form == .nfkc or form == .nfkd) == null;
}

fn composePair(a: Codepoint, b: Codepoint) ?Codepoint {
    if ((a >= 0xD800 and a <= 0xDFFF) or (b >= 0xD800 and b <= 0xDFFF)) return null;
    // Hangul L + V → LV syllable.
    if (a >= l_base and a < l_base + l_count and b >= v_base and b < v_base + v_count) {
        return s_base + ((a - l_base) * v_count + (b - v_base)) * t_count;
    }
    // Hangul LV + T → LVT syllable.
    if (a >= s_base and a < s_base + s_count and (a - s_base) % t_count == 0 and b > t_base and b < t_base + t_count) {
        return a + (b - t_base);
    }
    // Table of primary composites, sorted by (a, b).
    return data.composePair(a, b);
}

fn appendDecomposed(out: *std.ArrayListUnmanaged(Codepoint), alloc: std.mem.Allocator, cp: Codepoint, compat: bool) !void {
    // ASCII (< 0x80) never decomposes in any UAX #15 form.
    if (cp < 0x80) {
        try out.append(alloc, cp);
        return;
    }
    // Hangul syllables decompose algorithmically into L, V (, T) jamo.
    if (cp >= s_base and cp < s_base + s_count) {
        const si = cp - s_base;
        try out.append(alloc, l_base + si / n_count);
        try out.append(alloc, v_base + (si % n_count) / t_count);
        const t = si % t_count;
        if (t != 0) try out.append(alloc, t_base + t);
        return;
    }
    if (lookupDecomp(cp, compat)) |mapping| {
        var mi: usize = 0;
        while (mi < mapping.len) : (mi += 1) try appendDecomposed(out, alloc, mapping.at(mi), compat);
    } else {
        try out.append(alloc, cp);
    }
}

/// Stable UAX #15 Canonical Ordering Algorithm in strict O(N) time (#493 / #1177).
/// Short runs of non-starters (< 16) use a cached-CCC insertion sort on the
/// stack; long runs (>= 16) use a stable 256-bucket counting sort so adversarial
/// combining-mark runs never degrade to O(K^2).
fn reorderCanonical(alloc: std.mem.Allocator, cps: []Codepoint) !void {
    var i: usize = 0;
    while (i < cps.len) {
        const first_ccc = canonicalCombiningClass(cps[i]);
        if (first_ccc == 0) {
            i += 1;
            continue;
        }
        const run_start = i;
        var run_end = i + 1;
        var sorted = true;
        var prev_ccc = first_ccc;
        while (run_end < cps.len) : (run_end += 1) {
            const c = canonicalCombiningClass(cps[run_end]);
            if (c == 0) break;
            if (c < prev_ccc) sorted = false;
            prev_ccc = c;
        }
        const run_len = run_end - run_start;
        if (!sorted and run_len > 1) {
            const run = cps[run_start..run_end];
            if (run_len <= 16) {
                var cccs: [16]u8 = undefined;
                for (run, 0..) |cp, k| cccs[k] = canonicalCombiningClass(cp);
                var a: usize = 1;
                while (a < run_len) : (a += 1) {
                    const key_cp = run[a];
                    const key_ccc = cccs[a];
                    var j = a;
                    while (j > 0 and cccs[j - 1] > key_ccc) : (j -= 1) {
                        run[j] = run[j - 1];
                        cccs[j] = cccs[j - 1];
                    }
                    run[j] = key_cp;
                    cccs[j] = key_ccc;
                }
            } else {
                const cccs = try alloc.alloc(u8, run_len);
                defer alloc.free(cccs);
                const tmp = try alloc.alloc(Codepoint, run_len);
                defer alloc.free(tmp);

                var counts: [256]usize = @splat(0);
                for (run, 0..) |cp, k| {
                    const c = canonicalCombiningClass(cp);
                    cccs[k] = c;
                    counts[c] += 1;
                }
                var offsets: [256]usize = undefined;
                var total: usize = 0;
                for (0..256) |b| {
                    offsets[b] = total;
                    total += counts[b];
                }
                for (run, 0..) |cp, k| {
                    const b = cccs[k];
                    tmp[offsets[b]] = cp;
                    offsets[b] += 1;
                }
                @memcpy(run, tmp);
            }
        }
        i = run_end;
    }
}

/// In-place UAX #15 Canonical Composition (`result_len <= cps.len`, zero extra allocation).
fn composeInPlace(cps: []Codepoint) usize {
    var write_len: usize = 0;
    var starter_index: ?usize = null;
    // Combining class of the last character appended after the active starter
    // (0 = nothing yet). Because `cps` is already canonically ordered, this is the
    // max ccc among the in-between characters, so a candidate is "not blocked"
    // exactly when prev_ccc is 0 or strictly less than the candidate's ccc.
    var prev_ccc: u8 = 0;

    for (cps) |cp| {
        const ccc = canonicalCombiningClass(cp);
        if (starter_index) |si| {
            if (prev_ccc == 0 or prev_ccc < ccc) {
                if (composePair(cps[si], cp)) |composed| {
                    cps[si] = composed;
                    continue; // starter absorbed the character; prev_ccc unchanged
                }
            }
        }
        cps[write_len] = cp;
        write_len += 1;
        if (ccc == 0) {
            starter_index = write_len - 1;
            prev_ccc = 0;
        } else {
            prev_ccc = ccc;
        }
    }
    return write_len;
}

fn findAsciiPrefix(s: []const u8) usize {
    const Vec = @Vector(16, u8);
    const high_bit: Vec = @splat(0x80);
    const zero: Vec = @splat(0);
    var i: usize = 0;
    while (i + 16 <= s.len) : (i += 16) {
        const chunk: Vec = s[i..][0..16].*;
        if (@reduce(.Or, (chunk & high_bit) != zero)) break;
    }
    while (i < s.len and s[i] < 0x80) : (i += 1) {}
    return i;
}

fn appendUtf8(out: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator, cp: Codepoint) !void {
    if (cp < 0x80) {
        try out.append(alloc, @truncate(cp));
        return;
    }
    // Preserve WTF-8 lone UTF-16 surrogates (U+D800..U+DFFF) verbatim as 3-byte
    // WTF-8 sequences; strict `utf8Encode` rejects surrogate code points.
    if (cp >= 0xD800 and cp <= 0xDFFF) {
        const sur = [3]u8{
            @intCast(0xE0 | (cp >> 12)),
            @intCast(0x80 | ((cp >> 6) & 0x3F)),
            @intCast(0x80 | (cp & 0x3F)),
        };
        try out.appendSlice(alloc, &sur);
        return;
    }
    var buf: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(cp, &buf) catch return;
    try out.appendSlice(alloc, buf[0..n]);
}

pub fn normalize(alloc: std.mem.Allocator, s: []const u8, form: Form) ![]u8 {
    // Fast SIMD ASCII check: pure ASCII is already normalized in all 4 UAX #15 forms (#473 / #1177).
    const ascii_prefix = findAsciiPrefix(s);
    if (ascii_prefix == s.len) return try alloc.dupe(u8, s);

    // Every ASCII byte is a starter (`ccc == 0`), so bytes before the last ASCII
    // character preceding the first non-ASCII byte can never reorder or compose
    // with the tail. Preserve the final ASCII byte (`ascii_prefix - 1`) in the
    // normalized tail so sequences like `e + U+0301` compose cleanly.
    const safe_prefix: usize = if (ascii_prefix > 1) ascii_prefix - 1 else 0;
    const tail = s[safe_prefix..];

    const compat = form == .nfkc or form == .nfkd;
    const do_compose = form == .nfc or form == .nfkc;

    var decomposed: std.ArrayListUnmanaged(Codepoint) = .empty;
    defer decomposed.deinit(alloc);
    try decomposed.ensureTotalCapacity(alloc, tail.len);

    var i: usize = 0;
    while (i < tail.len) {
        const b0 = tail[i];
        if (b0 < 0x80) {
            try decomposed.append(alloc, b0);
            i += 1;
            continue;
        }
        // Decode 3-byte WTF-8 lone surrogates (U+D800..U+DFFF: 0xED 0xA0..0xBF 0x80..0xBF)
        // directly; they have CCC = 0 and never decompose or compose.
        if (b0 == 0xED and i + 2 < tail.len and
            (tail[i + 1] & 0xE0) == 0xA0 and
            (tail[i + 2] & 0xC0) == 0x80)
        {
            const sur: Codepoint = (@as(Codepoint, b0 & 0x0F) << 12) |
                (@as(Codepoint, tail[i + 1] & 0x3F) << 6) |
                @as(Codepoint, tail[i + 2] & 0x3F);
            try decomposed.append(alloc, sur);
            i += 3;
            continue;
        }
        const seq = std.unicode.utf8ByteSequenceLength(b0) catch {
            // Never coerce invalid non-WTF-8 bytes >= 0x80 into Latin-1 code points.
            try decomposed.append(alloc, 0xFFFD);
            i += 1;
            continue;
        };
        if (i + seq > tail.len) {
            try decomposed.append(alloc, 0xFFFD);
            i += 1;
            continue;
        }
        const cp = std.unicode.utf8Decode(tail[i .. i + seq]) catch {
            try decomposed.append(alloc, 0xFFFD);
            i += 1;
            continue;
        };
        try appendDecomposed(&decomposed, alloc, cp, compat);
        i += seq;
    }

    try reorderCanonical(alloc, decomposed.items);

    const final_len = if (do_compose) composeInPlace(decomposed.items) else decomposed.items.len;

    var bytes: std.ArrayListUnmanaged(u8) = .empty;
    errdefer bytes.deinit(alloc);
    try bytes.ensureTotalCapacity(alloc, safe_prefix + final_len);
    if (safe_prefix > 0) try bytes.appendSlice(alloc, s[0..safe_prefix]);
    for (decomposed.items[0..final_len]) |cp| try appendUtf8(&bytes, alloc, cp);
    return bytes.toOwnedSlice(alloc);
}

test "normalizes test262 sample forms" {
    const a = std.testing.allocator;

    const s = "\u{1E9B}\u{0323}";
    const nfd = try normalize(a, s, .nfd);
    defer a.free(nfd);
    try std.testing.expectEqualStrings("\u{017F}\u{0323}\u{0307}", nfd);

    const nfkc = try normalize(a, s, .nfkc);
    defer a.free(nfkc);
    try std.testing.expectEqualStrings("\u{1E69}", nfkc);

    const s2 = "\u{00C5}\u{2ADC}\u{0958}\u{2126}\u{0344}";
    const nfc = try normalize(a, s2, .nfc);
    defer a.free(nfc);
    try std.testing.expectEqualStrings("\u{00C5}\u{2ADD}\u{0338}\u{0915}\u{093C}\u{03A9}\u{0308}\u{0301}", nfc);
}

test "nfd canonical equivalence samples" {
    const a = std.testing.allocator;

    const l = try normalize(a, "o\u{0308}", .nfd);
    defer a.free(l);
    const r = try normalize(a, "\u{00F6}", .nfd);
    defer a.free(r);
    try std.testing.expectEqualStrings(l, r);

    const h1 = try normalize(a, "\u{1111}\u{1171}\u{11B6}", .nfd);
    defer a.free(h1);
    const h2 = try normalize(a, "\u{D4DB}", .nfd);
    defer a.free(h2);
    try std.testing.expectEqualStrings(h1, h2);

    const u_left = try normalize(a, "\u{1EF1}", .nfd);
    defer a.free(u_left);
    const u_right = try normalize(a, "u\u{0323}\u{031B}", .nfd);
    defer a.free(u_right);
    try std.testing.expectEqualStrings(u_left, u_right);
}

test "unicode_normalize: UCD table invariants, SIMD ASCII prefix + combining boundary, O(K) stable sort, and OOM (#473 / #493 / #1177)" {
    const a = std.testing.allocator;

    // 1. Prove UCD table invariants behind our fast short-circuits.
    for (0..0x300) |cp| {
        try std.testing.expectEqual(@as(u8, 0), data.canonicalCombiningClass(@intCast(cp)));
    }
    for (0..0x80) |cp| {
        try std.testing.expect(data.lookupCanonDecomp(@intCast(cp)) == null);
        try std.testing.expect(data.lookupCompatDecomp(@intCast(cp)) == null);
    }

    // 2. Pure ASCII across SIMD boundaries in all 4 forms.
    const ascii_in = "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_!";
    for ([_]Form{ .nfc, .nfd, .nfkc, .nfkd }) |form| {
        const res = try normalize(a, ascii_in, form);
        defer a.free(res);
        try std.testing.expectEqualStrings(ascii_in, res);
    }

    // 3. Long ASCII prefix immediately followed by combining acute accent composes the final ASCII starter!
    const prefixed = "0123456789abcdefghijklmnopqre\u{0301}";
    const prefixed_nfc = try normalize(a, prefixed, .nfc);
    defer a.free(prefixed_nfc);
    try std.testing.expectEqualStrings("0123456789abcdefghijklmnopqr\u{00E9}", prefixed_nfc);

    // 4. Long combining-mark run (>= 16 triggers O(K) stable counting sort):
    // verify canonical order AND stability of equal-CCC marks (U+0300 & U+0301 both CCC=230!).
    var run_in: std.ArrayListUnmanaged(u8) = .empty;
    defer run_in.deinit(a);
    try run_in.append(a, 'x');
    for (0..40) |k| {
        try run_in.appendSlice(a, if (k % 2 == 0) "\u{0300}" else "\u{0301}"); // CCC 230
        try run_in.appendSlice(a, "\u{0323}"); // CCC 220
        try run_in.appendSlice(a, "\u{031B}"); // CCC 216
    }
    const run_nfd = try normalize(a, run_in.items, .nfd);
    defer a.free(run_nfd);
    // Expected: 'x', 40x U+031B (216), 40x U+0323 (220), alternating U+0300/U+0301 (230, stable!).
    var run_exp: std.ArrayListUnmanaged(u8) = .empty;
    defer run_exp.deinit(a);
    try run_exp.append(a, 'x');
    for (0..40) |_| try run_exp.appendSlice(a, "\u{031B}");
    for (0..40) |_| try run_exp.appendSlice(a, "\u{0323}");
    for (0..40) |k| try run_exp.appendSlice(a, if (k % 2 == 0) "\u{0300}" else "\u{0301}");
    try std.testing.expectEqualStrings(run_exp.items, run_nfd);

    // 5. OOM safety across pure ASCII, prefixed combining, and long counting-sort run.
    const OomCheck = struct {
        fn run(alloc: std.mem.Allocator, p: []const u8, r: []const u8) !void {
            const x1 = try normalize(alloc, "0123456789abcdefXYZ", .nfc);
            defer alloc.free(x1);
            const x2 = try normalize(alloc, p, .nfc);
            defer alloc.free(x2);
            const x3 = try normalize(alloc, r, .nfd);
            defer alloc.free(x3);
        }
    };
    try std.testing.checkAllAllocationFailures(a, OomCheck.run, .{ prefixed, run_in.items });
}

test "normalize preserves WTF-8 lone surrogates across all forms" {
    const a = std.testing.allocator;
    const lone_high = "\xED\xA0\x80"; // U+D800
    const lone_low = "\xED\xBF\xBF"; // U+DFFF
    const mixed = "\xED\xA0\x80e\u{0301}\xED\xBF\xBF";
    for ([_]Form{ .nfc, .nfd, .nfkc, .nfkd }) |form| {
        const h = try normalize(a, lone_high, form);
        defer a.free(h);
        try std.testing.expectEqualStrings(lone_high, h);

        const l = try normalize(a, lone_low, form);
        defer a.free(l);
        try std.testing.expectEqualStrings(lone_low, l);

        const m = try normalize(a, mixed, form);
        defer a.free(m);
        if (form == .nfc or form == .nfkc) {
            try std.testing.expectEqualStrings("\xED\xA0\x80\u{00E9}\xED\xBF\xBF", m);
        } else {
            try std.testing.expectEqualStrings(mixed, m);
        }
    }
}
