//! GENERATED from the Unicode Character Database (UnicodeData.txt +
//! CompositionExclusions.txt). Do not edit by hand; see tools/gen_norm.ts.
//! Canonical/compatibility decomposition, combining classes, and primary
//! composites for String.prototype.normalize (NFC/NFD/NFKC/NFKD), packed in
//! zero-relocation little-endian binary `unicode_normalize_data.bin`.

const std = @import("std");

const blob = @embedFile("unicode_normalize_data.bin");
const header_size: usize = 28;

fn readU32(off: usize) u32 {
    return std.mem.readInt(u32, blob[off..][0..4], .little);
}

pub const canon_len: usize = readU32(8);
pub const compat_len: usize = readU32(12);
pub const ccc_len: usize = readU32(16);
pub const compose_len: usize = readU32(20);
pub const pool_len: usize = readU32(24);

const canon_offset: usize = header_size;
const compat_offset: usize = canon_offset + canon_len * 8;
const ccc_offset: usize = compat_offset + compat_len * 8;
const compose_offset: usize = ccc_offset + ccc_len * 4;
const pool_offset: usize = compose_offset + compose_len * 12;
const expected_size: usize = pool_offset + pool_len * 4;

comptime {
    if (blob.len != expected_size or !std.mem.eql(u8, blob[0..8], "ZJNM0001")) {
        @compileError("corrupt unicode_normalize_data.bin header or bounds");
    }
}

pub const DecompSeq = struct {
    off: u32,
    len: u8,

    pub inline fn at(self: DecompSeq, index: usize) u21 {
        std.debug.assert(index < self.len);
        return @intCast(readU32(pool_offset + (@as(usize, self.off) + index) * 4));
    }
};

pub fn canonicalCombiningClass(cp: u21) u8 {
    const target: u32 = cp;
    var lo: usize = 0;
    var hi: usize = ccc_len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const packed_val = readU32(ccc_offset + mid * 4);
        const e_cp = packed_val & 0x00FF_FFFF;
        if (e_cp == target) return @intCast(packed_val >> 24);
        if (e_cp < target) lo = mid + 1 else hi = mid;
    }
    return 0;
}

fn lookupDecompIn(base: usize, len: usize, cp: u21) ?DecompSeq {
    const target: u32 = cp;
    var lo: usize = 0;
    var hi: usize = len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const pos = base + mid * 8;
        const e_cp = readU32(pos);
        if (e_cp == target) {
            const off_len = readU32(pos + 4);
            return .{ .off = off_len & 0x00FF_FFFF, .len = @intCast(off_len >> 24) };
        }
        if (e_cp < target) lo = mid + 1 else hi = mid;
    }
    return null;
}

pub fn lookupCanonDecomp(cp: u21) ?DecompSeq {
    return lookupDecompIn(canon_offset, canon_len, cp);
}

pub fn lookupCompatDecomp(cp: u21) ?DecompSeq {
    return lookupDecompIn(compat_offset, compat_len, cp);
}

pub fn composePair(a: u21, b: u21) ?u21 {
    const ta: u32 = a;
    const tb: u32 = b;
    var lo: usize = 0;
    var hi: usize = compose_len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const pos = compose_offset + mid * 12;
        const ea = readU32(pos);
        const eb = readU32(pos + 4);
        if (ea == ta and eb == tb) return @intCast(readU32(pos + 8));
        if (ea < ta or (ea == ta and eb < tb)) lo = mid + 1 else hi = mid;
    }
    return null;
}
