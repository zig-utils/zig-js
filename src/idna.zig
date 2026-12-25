//! UTS-46 "domain to ASCII" (IDNA) for the WHATWG URL host parser:
//! non-transitional processing, UseSTD3ASCIIRules=false, CheckHyphens=false.
//! Maps via the generated IdnaMappingTable, NFC-normalizes, then Punycode-encodes
//! (RFC 3492) each label that still contains non-ASCII. Returns null on any
//! disallowed code point or a malformed label.
const std = @import("std");
const data = @import("unicode_idna_data.zig");
const unicode_normalize = @import("unicode_normalize.zig");

fn lookup(cp: u21) data.Lookup {
    return data.lookup(cp);
}

// RFC 3492 Bootstring parameters for Punycode.
const base = 36;
const tmin = 1;
const tmax = 26;
const skew = 38;
const damp = 700;
const initial_bias = 72;
const initial_n = 128;

fn digit(d: u32) u8 {
    return if (d < 26) @intCast('a' + d) else @intCast('0' + (d - 26));
}

fn adapt(delta_in: u64, numpoints: u64, firsttime: bool) u64 {
    var delta = if (firsttime) delta_in / damp else delta_in / 2;
    delta += delta / numpoints;
    var k: u64 = 0;
    while (delta > ((base - tmin) * tmax) / 2) : (k += base) delta /= (base - tmin);
    return k + ((base - tmin + 1) * delta) / (delta + skew);
}

const puny_fast_threshold: usize = 64;

/// 1-indexed Binary Indexed Tree (Fenwick tree) used to keep Punycode encoding
/// and decoding O(N log N) instead of O(N^2) on long adversarial labels (#493 / #1233).
const Fenwick = struct {
    tree: []u32,

    fn initZero(arena: std.mem.Allocator, len: usize) !Fenwick {
        const tree = try arena.alloc(u32, len + 1);
        @memset(tree, 0);
        return .{ .tree = tree };
    }

    fn initOnes(arena: std.mem.Allocator, len: usize) !Fenwick {
        const tree = try arena.alloc(u32, len + 1);
        tree[0] = 0;
        for (1..len + 1) |i| {
            tree[i] = @intCast(i & (~i +% 1));
        }
        return .{ .tree = tree };
    }

    inline fn addOne(self: *Fenwick, pos: usize) void {
        var idx = pos + 1;
        while (idx < self.tree.len) : (idx += idx & (~idx +% 1)) {
            self.tree[idx] += 1;
        }
    }

    inline fn subOne(self: *Fenwick, pos: usize) void {
        var idx = pos + 1;
        while (idx < self.tree.len) : (idx += idx & (~idx +% 1)) {
            self.tree[idx] -= 1;
        }
    }

    /// Count of 1s in `[0, pos)`.
    inline fn prefixBefore(self: *const Fenwick, pos: usize) u32 {
        var sum: u32 = 0;
        var idx = pos;
        while (idx > 0) : (idx &= idx - 1) {
            sum += self.tree[idx];
        }
        return sum;
    }

    /// 0-based index of the `k`-th (0-based) slot currently holding 1.
    inline fn kthOne(self: *const Fenwick, k: usize) usize {
        const n = self.tree.len - 1;
        var step: usize = @as(usize, 1) << @intCast(std.math.log2_int(usize, n));
        var idx: usize = 0;
        var rem: usize = k;
        while (step > 0) : (step >>= 1) {
            const next = idx + step;
            if (next <= n and self.tree[next] <= rem) {
                rem -= self.tree[next];
                idx = next;
            }
        }
        return idx;
    }
};

inline fn appendPunyVarint(arena: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), delta: u64, bias: u64) !void {
    var q = delta;
    var k: u64 = base;
    while (true) : (k += base) {
        const t: u64 = if (k <= bias) tmin else if (k >= bias + tmax) tmax else k - bias;
        if (q < t) break;
        try out.append(arena, digit(@intCast(t + (q - t) % (base - t))));
        q = (q - t) / (base - t);
    }
    try out.append(arena, digit(@intCast(q)));
}

/// Punycode-encode a label's code points (RFC 3492), without the `xn--` prefix.
/// Uses the direct loop for short labels (`<= 64`) and an O(N log N) sorted +
/// Fenwick-tree algorithm for long labels so adversarial hosts cannot hit O(N^2).
fn punyEncode(arena: std.mem.Allocator, cps: []const u21) !?[]const u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    try out.ensureTotalCapacity(arena, cps.len + 16);
    var n: u64 = initial_n;
    var delta: u64 = 0;
    var bias: u64 = initial_bias;
    var b: usize = 0;
    for (cps) |c| if (c < 0x80) {
        try out.append(arena, @intCast(c));
        b += 1;
    };
    var h = b;
    if (b > 0) try out.append(arena, '-');
    if (h == cps.len) return out.items;

    if (cps.len <= puny_fast_threshold) {
        while (h < cps.len) {
            var m: u64 = 0x10FFFF + 1;
            for (cps) |c| if (@as(u64, c) >= n and @as(u64, c) < m) {
                m = c;
            };
            const step = std.math.mul(u64, m - n, @as(u64, h) + 1) catch return null;
            delta = std.math.add(u64, delta, step) catch return null;
            n = m;
            for (cps) |cc| {
                const c: u64 = cc;
                if (c < n) delta = std.math.add(u64, delta, 1) catch return null;
                if (c == n) {
                    try appendPunyVarint(arena, &out, delta, bias);
                    bias = adapt(delta, @as(u64, h) + 1, h == b);
                    delta = 0;
                    h += 1;
                }
            }
            delta = std.math.add(u64, delta, 1) catch return null;
            n += 1;
        }
        return out.items;
    }

    const Entry = struct {
        cp: u21,
        pos: u32,
        fn lessThan(_: void, a: @This(), rhs: @This()) bool {
            if (a.cp != rhs.cp) return a.cp < rhs.cp;
            return a.pos < rhs.pos;
        }
    };
    const non_ascii = try arena.alloc(Entry, cps.len - b);
    var bit = try Fenwick.initZero(arena, cps.len);
    var ni: usize = 0;
    for (cps, 0..) |c, pos| {
        if (c < 0x80) {
            bit.addOne(pos);
        } else {
            non_ascii[ni] = .{ .cp = c, .pos = @intCast(pos) };
            ni += 1;
        }
    }
    std.mem.sortUnstable(Entry, non_ascii, {}, Entry.lessThan);

    var gi: usize = 0;
    while (gi < non_ascii.len) {
        const m: u64 = non_ascii[gi].cp;
        const step = std.math.mul(u64, m - n, @as(u64, h) + 1) catch return null;
        delta = std.math.add(u64, delta, step) catch return null;
        n = m;

        const h_before: u64 = h;
        var prev_less: u32 = 0;
        const group_start = gi;
        while (gi < non_ascii.len and non_ascii[gi].cp == non_ascii[group_start].cp) : (gi += 1) {
            const cur_less = bit.prefixBefore(non_ascii[gi].pos);
            delta = std.math.add(u64, delta, cur_less - prev_less) catch return null;
            prev_less = cur_less;
            try appendPunyVarint(arena, &out, delta, bias);
            bias = adapt(delta, @as(u64, h) + 1, h == b);
            delta = 0;
            h += 1;
        }
        // Remaining indices after the last occurrence of `m` with code point < m, plus +1 per RFC 3492.
        delta = std.math.add(u64, h_before - prev_less, 1) catch return null;
        n += 1;
        for (non_ascii[group_start..gi]) |entry| bit.addOne(entry.pos);
    }
    return out.items;
}

fn digitValue(c: u8) ?u32 {
    return switch (c) {
        'a'...'z' => c - 'a',
        'A'...'Z' => c - 'A',
        '0'...'9' => c - '0' + 26,
        else => null,
    };
}

/// Punycode-decode `input` (the text after `xn--`) to code points (RFC 3492), or
/// null on any malformation (bad digit, truncation, or overflow).
/// Reconstructs long labels (`> 64`) in reverse with an order-statistic Fenwick
/// tree in O(N log N) time instead of O(N^2) mid-array shifts.
fn punyDecode(arena: std.mem.Allocator, input: []const u8) !?[]const u21 {
    var n: u64 = initial_n;
    var bias: u64 = initial_bias;
    // Basic code points: everything before the last hyphen.
    var basic: []const u8 = &.{};
    var pos: usize = 0;
    if (std.mem.lastIndexOfScalar(u8, input, '-')) |last| {
        for (input[0..last]) |c| if (c >= 0x80) return null;
        basic = input[0..last];
        pos = last + 1;
    }

    const InsertOp = struct { pos: u32, cp: u21 };
    var ops: std.ArrayListUnmanaged(InsertOp) = .empty;
    var cur_len: usize = basic.len;
    var i: u64 = 0;
    while (pos < input.len) {
        const oldi = i;
        var w: u64 = 1;
        var k: u64 = base;
        while (true) : (k += base) {
            if (pos >= input.len) return null;
            const d = digitValue(input[pos]) orelse return null;
            pos += 1;
            if (d > (0x7fffffff - i) / w) return null;
            i += d * w;
            const t: u64 = if (k <= bias) tmin else if (k >= bias + tmax) tmax else k - bias;
            if (d < t) break;
            if (w > 0x7fffffff / (base - t)) return null;
            w *= (base - t);
        }
        const out_len = cur_len + 1;
        bias = adapt(i - oldi, out_len, oldi == 0);
        if (i / out_len > 0x10FFFF - n) return null;
        n += i / out_len;
        i %= out_len;
        if (n > 0x10FFFF or (n >= 0xD800 and n <= 0xDFFF)) return null;
        try ops.append(arena, .{ .pos = @intCast(i), .cp = @intCast(n) });
        cur_len = out_len;
        i += 1;
    }

    if (cur_len == 0) return &.{};
    const result = try arena.alloc(u21, cur_len);
    if (ops.items.len == 0) {
        for (basic, 0..) |c, idx| result[idx] = c;
        return result;
    }

    if (cur_len <= puny_fast_threshold) {
        for (basic, 0..) |c, idx| result[idx] = c;
        var filled: usize = basic.len;
        for (ops.items) |op| {
            const p: usize = op.pos;
            std.mem.copyBackwards(u21, result[p + 1 .. filled + 1], result[p..filled]);
            result[p] = op.cp;
            filled += 1;
        }
        return result;
    }

    const empty_sentinel: u21 = 0x1FFFFF;
    @memset(result, empty_sentinel);
    var bit = try Fenwick.initOnes(arena, cur_len);
    var oi: usize = ops.items.len;
    while (oi > 0) {
        oi -= 1;
        const op = ops.items[oi];
        const slot = bit.kthOne(op.pos);
        result[slot] = op.cp;
        bit.subOne(slot);
    }
    var bi: usize = 0;
    for (result) |*slot| {
        if (slot.* == empty_sentinel) {
            slot.* = basic[bi];
            bi += 1;
        }
    }
    std.debug.assert(bi == basic.len);
    return result;
}

/// Decode and validate an `xn--` label (without CheckBidi, which requires
/// whole-domain bidi classification after all `xn--` labels are decoded).
/// Rejects empty, all-ASCII, non-NFC, non-canonical, or invalid labels.
fn decodeValidXnLabel(arena: std.mem.Allocator, puny: []const u8) !?[]const u21 {
    const cps = (try punyDecode(arena, puny)) orelse return null;
    if (cps.len == 0) return null;
    // RFC 5891 / UTS-46: a Punycode A-label must contain at least one non-ASCII
    // code point (rejects all-ASCII Punycode such as `xn--abc-`).
    var has_non_ascii = false;
    var utf8_buf: std.ArrayListUnmanaged(u8) = .empty;
    try utf8_buf.ensureTotalCapacity(arena, cps.len * 2);
    for (cps) |cp| {
        if (cp >= 0x80) has_non_ascii = true;
        var enc_buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &enc_buf) catch return null;
        try utf8_buf.appendSlice(arena, enc_buf[0..n]);
    }
    if (!has_non_ascii) return null;
    // UTS-46 Validity Criterion 1: decoded U-label must already be in NFC.
    const nfc = try unicode_normalize.normalize(arena, utf8_buf.items, .nfc);
    if (!std.mem.eql(u8, utf8_buf.items, nfc)) return null;
    if (!validateLabel(cps)) return null;
    const re = (try punyEncode(arena, cps)) orelse return null;
    if (!std.ascii.eqlIgnoreCase(re, puny)) return null;
    return cps;
}

fn isMark(cp: u21) bool {
    return data.isMark(cp);
}

fn isVirama(cp: u21) bool {
    return data.isVirama(cp);
}

fn joinType(cp: u21) ?data.JoinType {
    return data.joinType(cp);
}

/// UTS-46 label validity (the subset the URL host parser needs, CheckHyphens
/// off): a label may not begin with a combining mark, and ZWJ/ZWNJ (CheckJoiners)
/// are only valid in a virama / joining-type context (RFC 5892 A.1/A.2).
/// Strict O(N) via single left-to-right and right-to-left joiner passes.
fn validateLabel(cps: []const u21) bool {
    if (cps.len == 0) return true;
    if (isMark(cps[0])) return false;
    // Every code point must be "valid"/"deviation" (kept) — a mapped, ignored,
    // or disallowed code point means the label is not in canonical form. This is
    // what rejects a bogus `xn--` label that decodes to disallowed code points.
    var has_context_zwnj = false;
    for (cps, 0..) |cp, i| {
        switch (lookup(cp)) {
            .keep => {},
            else => return false,
        }
        if (cp == 0x200D) { // ZWJ: only immediately after a virama
            if (i == 0 or !isVirama(cps[i - 1])) return false;
        } else if (cp == 0x200C) { // ZWNJ (CheckJoiners, matching ICU)
            if (i == 0) return false;
            if (!isVirama(cps[i - 1])) has_context_zwnj = true;
        }
    }
    if (!has_context_zwnj) return true;

    // Before: skip {T,R}, require {L,D}. (ICU is looser than strict RFC 5892, which forbids R before.)
    var before_ok = false;
    for (cps, 0..) |cp, i| {
        if (cp == 0x200C and !isVirama(cps[i - 1])) {
            if (!before_ok) return false;
        }
        const jt = joinType(cp);
        if (jt == .l or jt == .d) {
            before_ok = true;
        } else if (jt != .t and jt != .r) {
            before_ok = false;
        }
    }
    // After: skip {T,L}, require {R,D}.
    var after_ok = false;
    var i: usize = cps.len;
    while (i > 0) {
        i -= 1;
        const cp = cps[i];
        if (cp == 0x200C and !isVirama(cps[i - 1])) {
            if (!after_ok) return false;
        }
        const jt = joinType(cp);
        if (jt == .r or jt == .d) {
            after_ok = true;
        } else if (jt != .t and jt != .l) {
            after_ok = false;
        }
    }
    return true;
}

fn bidiClass(cp: u21) data.BidiClass {
    return data.bidiClass(cp);
}

/// RFC 5893 Bidi Rule: applied to every label of a "bidi domain" (a domain with
/// any R/AL/AN code point). An RTL label (first char R/AL) admits only RTL-safe
/// classes and must end in R/AL/EN/AN; an LTR label (first char L) admits only
/// LTR-safe classes and must end in L/EN; EN and AN can't mix in an RTL label.
fn checkBidiLabel(cps: []const u21) bool {
    if (cps.len == 0) return true;
    // RFC 5893 Rule 1: the first character of every label in a bidi domain
    // must be a strong directional character (L, R, or AL).
    const rtl = switch (bidiClass(cps[0])) {
        .r, .al => true,
        .l => false,
        else => return false,
    };
    var last = cps.len;
    while (last > 0 and bidiClass(cps[last - 1]) == .nsm) last -= 1;
    if (last == 0) return false;
    const last_bc = bidiClass(cps[last - 1]);
    if (rtl) {
        var has_en = false;
        var has_an = false;
        for (cps) |cp| {
            const bc = bidiClass(cp);
            switch (bc) {
                .r, .al, .an, .en, .es, .cs, .et, .on, .bn, .nsm => {},
                else => return false, // rule 2
            }
            if (bc == .en) has_en = true;
            if (bc == .an) has_an = true;
        }
        if (has_en and has_an) return false; // rule 4
        switch (last_bc) { // rule 3
            .r, .al, .en, .an => {},
            else => return false,
        }
    } else {
        for (cps) |cp| switch (bidiClass(cp)) {
            .l, .en, .es, .cs, .et, .on, .bn, .nsm => {},
            else => return false, // rule 5
        };
        switch (last_bc) { // rule 6
            .l, .en => {},
            else => return false,
        }
    }
    return true;
}

/// WHATWG forbidden domain code point: a forbidden host code point, a C0
/// control, U+007F, or U+0025 (%). The ToASCII result must contain none.
fn isForbiddenDomainCodePoint(c: u8) bool {
    return switch (c) {
        0x00...0x20, 0x7f => true,
        '%', '#', '/', ':', '<', '>', '?', '@', '[', '\\', ']', '^', '|' => true,
        else => false,
    };
}

fn decodeUtf8(bytes: []const u8, i: *usize) ?u21 {
    const len = std.unicode.utf8ByteSequenceLength(bytes[i.*]) catch return null;
    if (i.* + len > bytes.len) return null;
    const cp = std.unicode.utf8Decode(bytes[i.* .. i.* + len]) catch return null;
    i.* += len;
    return cp;
}

const AsciiDomainClass = enum(u2) { ok, upper, forbidden, non_ascii };

const ascii_domain_lut: [256]AsciiDomainClass = blk: {
    var lut: [256]AsciiDomainClass = @splat(.non_ascii);
    for (0..128) |b| {
        const ch: u8 = @intCast(b);
        if (isForbiddenDomainCodePoint(ch)) {
            lut[b] = .forbidden;
        } else if (ch >= 'A' and ch <= 'Z') {
            lut[b] = .upper;
        } else {
            lut[b] = .ok;
        }
    }
    break :blk lut;
};

/// Single-pass ASCII fast path for `domainToAscii`. Returns:
/// - `.fast_ok` with the arena-allocated lowercased ASCII hostname,
/// - `.invalid` when an ASCII forbidden domain code point is seen,
/// - `.needs_full` when non-ASCII bytes or an `xn--` label require full UTS-46.
const FastAsciiResult = union(enum) {
    fast_ok: []const u8,
    invalid,
    needs_full,
};

fn tryFastAsciiDomain(arena: std.mem.Allocator, input: []const u8) !FastAsciiResult {
    var has_upper = false;
    var at_label_start = true;
    for (input, 0..) |b, idx| {
        switch (ascii_domain_lut[b]) {
            .ok => {
                if (at_label_start and b == 'x' and idx + 3 < input.len and
                    (input[idx + 1] | 0x20) == 'n' and input[idx + 2] == '-' and input[idx + 3] == '-')
                {
                    return .needs_full;
                }
                at_label_start = (b == '.');
            },
            .upper => {
                has_upper = true;
                if (at_label_start and b == 'X' and idx + 3 < input.len and
                    (input[idx + 1] | 0x20) == 'n' and input[idx + 2] == '-' and input[idx + 3] == '-')
                {
                    return .needs_full;
                }
                at_label_start = false;
            },
            // A combining character after it may make another one of it, as
            // U+0338 makes "≮" of '<'.
            .forbidden => return for (input[idx..]) |c| {
                if (c >= 0x80) break .needs_full;
            } else .invalid,
            .non_ascii => return .needs_full,
        }
    }
    if (input.len == 0) return .{ .fast_ok = &.{} };
    const dst = try arena.alloc(u8, input.len);
    if (!has_upper) {
        @memcpy(dst, input);
        return .{ .fast_ok = dst };
    }
    const SimdVec = @Vector(16, u8);
    const upper_a: SimdVec = @splat('A');
    const upper_z: SimdVec = @splat('Z');
    const case_bit: SimdVec = @splat(0x20);
    const zero_vec: SimdVec = @splat(0);
    var i: usize = 0;
    while (i + 16 <= input.len) : (i += 16) {
        const chunk: SimdVec = input[i..][0..16].*;
        const is_upper = (chunk >= upper_a) & (chunk <= upper_z);
        dst[i..][0..16].* = chunk | @select(u8, is_upper, case_bit, zero_vec);
    }
    while (i < input.len) : (i += 1) {
        const c = input[i];
        dst[i] = if (c >= 'A' and c <= 'Z') c | 0x20 else c;
    }
    return .{ .fast_ok = dst };
}

/// Convert a Unicode domain to its ASCII (Punycode) form. `input` is UTF-8.
pub fn domainToAscii(arena: std.mem.Allocator, input: []const u8) !?[]const u8 {
    switch (try tryFastAsciiDomain(arena, input)) {
        .fast_ok => |ascii| return ascii,
        .invalid => return null,
        .needs_full => {},
    }
    // 1. Map: apply the IdnaMappingTable to every code point.
    var mapped: std.ArrayListUnmanaged(u8) = .empty;
    try mapped.ensureTotalCapacity(arena, input.len);
    var i: usize = 0;
    while (i < input.len) {
        const start = i;
        const cp = decodeUtf8(input, &i) orelse return null;
        switch (lookup(cp)) {
            .keep => try mapped.appendSlice(arena, input[start..i]),
            .ignored => {},
            .disallowed => return null,
            .mapped => |targets| {
                var ti: usize = 0;
                while (ti < targets.len) : (ti += 1) {
                    var buf: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(targets.at(ti), &buf) catch return null;
                    try mapped.appendSlice(arena, buf[0..n]);
                }
            },
        }
    }
    // 2. NFC-normalize the mapped string.
    const norm = try unicode_normalize.normalize(arena, mapped.items, .nfc);

    // 3. Split labels, decode ALL `xn--` Punycode labels and Unicode labels
    // BEFORE determining `is_bidi`, so CheckBidi applies to ASCII Punycode
    // domains as well as Unicode domains (UTS-46 §4 / RFC 5893).
    const DecodedLabel = struct {
        raw: []const u8,
        cps: []const u21,
        needs_puny_encode: bool,
    };
    var labels: std.ArrayListUnmanaged(DecodedLabel) = .empty;
    var is_bidi = false;
    var it = std.mem.splitScalar(u8, norm, '.');
    while (it.next()) |label| {
        var has_unicode = false;
        for (label) |c| if (c >= 0x80) {
            has_unicode = true;
            break;
        };
        if (!has_unicode) {
            if (label.len >= 4 and std.ascii.eqlIgnoreCase(label[0..4], "xn--")) {
                const cps = (try decodeValidXnLabel(arena, label[4..])) orelse return null;
                if (!is_bidi) {
                    for (cps) |cp| switch (bidiClass(cp)) {
                        .r, .al, .an => {
                            is_bidi = true;
                            break;
                        },
                        else => {},
                    };
                }
                try labels.append(arena, .{ .raw = label, .cps = cps, .needs_puny_encode = false });
            } else {
                try labels.append(arena, .{ .raw = label, .cps = &.{}, .needs_puny_encode = false });
            }
            continue;
        }
        // UTS-46 §4 step 4.1: a label starting with "xn--" that contains
        // non-ASCII code points is invalid and must not be double-encoded.
        if (label.len >= 4 and std.ascii.eqlIgnoreCase(label[0..4], "xn--")) return null;
        var cps: std.ArrayListUnmanaged(u21) = .empty;
        var j: usize = 0;
        while (j < label.len) {
            const cp = decodeUtf8(label, &j) orelse return null;
            if (!is_bidi) switch (bidiClass(cp)) {
                .r, .al, .an => is_bidi = true,
                else => {},
            };
            try cps.append(arena, cp);
        }
        if (!validateLabel(cps.items)) return null;
        try labels.append(arena, .{ .raw = label, .cps = cps.items, .needs_puny_encode = true });
    }

    // 4. If ANY label (including decoded `xn--`) made this a bidi domain, run
    // CheckBidi across EVERY label, then Punycode-encode non-ASCII labels.
    var out: std.ArrayListUnmanaged(u8) = .empty;
    try out.ensureTotalCapacity(arena, norm.len);
    for (labels.items, 0..) |entry, idx| {
        if (idx != 0) try out.append(arena, '.');
        if (is_bidi) {
            if (entry.cps.len > 0) {
                if (!checkBidiLabel(entry.cps)) return null;
            } else if (entry.raw.len > 0) {
                const ascii_cps = try arena.alloc(u21, entry.raw.len);
                for (entry.raw, 0..) |b, k| ascii_cps[k] = b;
                if (!checkBidiLabel(ascii_cps)) return null;
            }
        }
        if (entry.needs_puny_encode) {
            const enc = (try punyEncode(arena, entry.cps)) orelse return null;
            try out.appendSlice(arena, "xn--");
            try out.appendSlice(arena, enc);
        } else {
            try out.appendSlice(arena, entry.raw);
        }
    }
    // The ToASCII result must contain no forbidden domain code point.
    for (out.items) |c| if (isForbiddenDomainCodePoint(c)) return null;
    return out.items;
}

test "IDNA ASCII fast path matches UTS-46 table invariants across all 128 ASCII bytes (#1183)" {
    // Prove every ASCII byte 0x00..0x7f obeys the assumptions of tryFastAsciiDomain:
    // - never .ignored or .disallowed in UTS-46 (UseSTD3ASCIIRules=false),
    // - 'A'..'Z' maps 1:1 to 'a'..'z', all other ASCII bytes are .keep,
    // - never an RTL/AL/AN bidi class.
    for (0..128) |b| {
        const cp: u21 = @intCast(b);
        const bc = bidiClass(cp);
        try std.testing.expect(bc != .r and bc != .al and bc != .an);
        switch (lookup(cp)) {
            .keep => try std.testing.expect(!(b >= 'A' and b <= 'Z')),
            .mapped => |seq| {
                try std.testing.expect(b >= 'A' and b <= 'Z');
                try std.testing.expectEqual(@as(u16, 1), seq.len);
                try std.testing.expectEqual(@as(u21, @intCast(b | 0x20)), seq.at(0));
            },
            .ignored, .disallowed => return error.TestUnexpectedResult,
        }
    }
}

test "IDNA domainToAscii handles ASCII, uppercase SIMD, forbidden bytes, xn-- labels, and Unicode (#1183)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // Pure lowercase and mixed-case ASCII (including >16 and >32 bytes for SIMD path).
    try std.testing.expectEqualStrings("", (try domainToAscii(alloc, "")).?);
    try std.testing.expectEqualStrings("example.com", (try domainToAscii(alloc, "example.com")).?);
    try std.testing.expectEqualStrings(
        "cdn-01.static-assets.cloudfront.net",
        (try domainToAscii(alloc, "CDN-01.Static-Assets.CloudFront.NET")).?,
    );
    // Mid-label "xn--" is NOT a punycode prefix; leading "XN--" IS validated.
    try std.testing.expectEqualStrings("axn--foo.com", (try domainToAscii(alloc, "aXN--FOO.COM")).?);
    try std.testing.expectEqualStrings("xn--bcher-kva.example", (try domainToAscii(alloc, "XN--BCHER-KVA.EXAMPLE")).?);
    try std.testing.expect((try domainToAscii(alloc, "xn--.example")) == null);
    // UTS-46 §4 step 4.1: leading "xn--" with non-ASCII must fail (never double-encode).
    try std.testing.expect((try domainToAscii(alloc, "xn--é.example")) == null);
    // RFC 5893 Rule 1: bidi domain labels cannot start with a weak digit/symbol.
    try std.testing.expect((try domainToAscii(alloc, "1\u{05D0}.example")) == null);
    try std.testing.expect((try domainToAscii(alloc, "sub.XN--")) == null);

    // Forbidden domain code points rejected immediately.
    try std.testing.expect((try domainToAscii(alloc, "bad host.com")) == null);
    try std.testing.expect((try domainToAscii(alloc, "bad%20host.com")) == null);
    try std.testing.expect((try domainToAscii(alloc, "bad:80.com")) == null);
    try std.testing.expect((try domainToAscii(alloc, "bad<é.com")) == null);
    try std.testing.expectEqualStrings("xn--gdh", (try domainToAscii(alloc, "<\u{338}")).?);

    // Unicode domains continue through full UTS-46 + NFC + Punycode path.
    try std.testing.expectEqualStrings("xn--bcher-kva.example", (try domainToAscii(alloc, "Bücher.Example")).?);
    try std.testing.expectEqualStrings("xn--caf-dma.com", (try domainToAscii(alloc, "café.com")).?);
    try std.testing.expectEqualStrings("xn--wgv71a119e.jp", (try domainToAscii(alloc, "日本語.jp")).?);
}

test "IDNA O(N log N) Fenwick punyEncode/punyDecode matches naive RFC 3492 across thresholds (#1233)" {
    const Reference = struct {
        fn encodeNaive(arena: std.mem.Allocator, cps: []const u21) ![]const u8 {
            var out: std.ArrayListUnmanaged(u8) = .empty;
            var n: u64 = initial_n;
            var delta: u64 = 0;
            var bias: u64 = initial_bias;
            var b: usize = 0;
            for (cps) |c| if (c < 0x80) {
                try out.append(arena, @intCast(c));
                b += 1;
            };
            var h = b;
            if (b > 0) try out.append(arena, '-');
            while (h < cps.len) {
                var m: u64 = 0x10FFFF + 1;
                for (cps) |c| if (@as(u64, c) >= n and @as(u64, c) < m) {
                    m = c;
                };
                delta += (m - n) * (@as(u64, h) + 1);
                n = m;
                for (cps) |cc| {
                    const c: u64 = cc;
                    if (c < n) delta += 1;
                    if (c == n) {
                        try appendPunyVarint(arena, &out, delta, bias);
                        bias = adapt(delta, @as(u64, h) + 1, h == b);
                        delta = 0;
                        h += 1;
                    }
                }
                delta += 1;
                n += 1;
            }
            return out.items;
        }
    };

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // Test lengths spanning below, at, and well above puny_fast_threshold (64),
    // covering mixed ASCII+duplicates, reverse-order CJK, all-non-ASCII, and supplementary plane.
    for ([_]usize{ 1, 17, 63, 64, 65, 66, 128, 300 }) |len| {
        const cps = try alloc.alloc(u21, len);
        for (0..len) |i| {
            cps[i] = switch (i % 5) {
                0 => @intCast('a' + (i % 26)),
                1 => 0x00E9, // repeated 'é'
                2 => @intCast(0x4E00 + (len - i)), // descending CJK
                3 => @intCast(0x4E00 + (i % 13)), // clustered duplicates
                else => @intCast(0x1F600 + (i % 64)), // supplementary plane
            };
        }
        const expected = try Reference.encodeNaive(alloc, cps);
        const actual = (try punyEncode(alloc, cps)).?;
        try std.testing.expectEqualStrings(expected, actual);

        const decoded = (try punyDecode(alloc, actual)).?;
        try std.testing.expectEqualSlices(u21, cps, decoded);

        // Also test all-non-ASCII (no basic '-' delimiter).
        for (0..len) |i| cps[i] = @intCast(0x3042 + ((i * 7) % 80));
        const expected_no_ascii = try Reference.encodeNaive(alloc, cps);
        const actual_no_ascii = (try punyEncode(alloc, cps)).?;
        try std.testing.expectEqualStrings(expected_no_ascii, actual_no_ascii);
        const decoded_no_ascii = (try punyDecode(alloc, actual_no_ascii)).?;
        try std.testing.expectEqualSlices(u21, cps, decoded_no_ascii);
    }

    // Full domainToAscii -> xn-- round-trip on a 512-char Unicode label.
    var long_utf8: std.ArrayListUnmanaged(u8) = .empty;
    var enc_buf: [4]u8 = undefined;
    for (0..512) |i| {
        const cp: u21 = if ((i & 7) == 0) @intCast('a' + (i % 26)) else @intCast(0x4E00 + i);
        const n = std.unicode.utf8Encode(cp, &enc_buf) catch unreachable;
        try long_utf8.appendSlice(alloc, enc_buf[0..n]);
    }
    const xn = (try domainToAscii(alloc, long_utf8.items)).?;
    try std.testing.expect(std.mem.startsWith(u8, xn, "xn--"));
    const rt = (try domainToAscii(alloc, xn)).?;
    try std.testing.expectEqualStrings(xn, rt);
}

test "IDNA linear validateLabel enforces ZWNJ/ZWJ context rules (#1233)" {
    // Valid Arabic ZWNJ surrounded by dual-joining BEH (U+0628) and transparent marks (U+064B).
    try std.testing.expect(validateLabel(&.{ 0x0628, 0x064B, 0x064B, 0x200C, 0x064B, 0x0628 }));
    // Valid virama (Devanagari U+094D) + ZWNJ and virama + ZWJ.
    try std.testing.expect(validateLabel(&.{ 0x0915, 0x094D, 0x200C, 0x0915 }));
    try std.testing.expect(validateLabel(&.{ 0x0915, 0x094D, 0x200D, 0x0915 }));
    // Invalid: ZWNJ at index 0, adjacent ZWNJs, non-joining Latin context, ZWJ without virama.
    try std.testing.expect(!validateLabel(&.{ 0x200C, 0x0628 }));
    try std.testing.expect(!validateLabel(&.{ 0x0628, 0x200C, 0x200C, 0x0628 }));
    try std.testing.expect(!validateLabel(&.{ 'a', 0x200C, 'b' }));
    try std.testing.expect(!validateLabel(&.{ 0x0628, 0x200D, 0x0628 }));
}
