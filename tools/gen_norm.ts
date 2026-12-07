/** Generate Unicode normalization tables from UCD inputs into zero-relocation binary. */
import { readText, utf8Bytes, writeHex } from "./lib/home";

const binOut = process.argv[4] || "src/unicode_normalize_data.bin";
const ccc: Record<string, number> = {}, canonical: Record<string, number[]> = {}, compatibility: Record<string, number[]> = {};
for (const line of readText(process.argv[2] || "/tmp/UnicodeData.txt").split("\n")) {
  const parts = line.replace(/\r$/, "").split(";");
  if (parts.length < 6) continue;
  const point = Number.parseInt(parts[0], 16), combining = Number(parts[3]);
  if (combining !== 0) ccc[String(point)] = combining;
  const decomposition = parts[5].trim();
  if (!decomposition) continue;
  if (decomposition[0] === "<") {
    const rest = decomposition.slice(decomposition.indexOf(">") + 1).trim();
    compatibility[String(point)] = rest ? rest.split(/\s+/).map(value => Number.parseInt(value, 16)) : [];
  } else canonical[String(point)] = decomposition.split(/\s+/).map(value => Number.parseInt(value, 16));
}
const excluded: Record<string, boolean> = {};
for (const raw of readText(process.argv[3] || "/tmp/CompositionExclusions.txt").split("\n")) {
  const line = raw.split("#")[0].trim();
  if (line) excluded[String(Number.parseInt(line.split(/\s+/)[0], 16))] = true;
}
const compose: Array<[number, number, number]> = [];
for (const key of Object.keys(canonical)) {
  const point = Number(key), sequence = canonical[key];
  if (sequence.length === 2 && !excluded[key] && !ccc[String(sequence[0])]) compose.push([sequence[0], sequence[1], point]);
}
compose.sort((a, b) => a[0] - b[0] || a[1] - b[1]);
const keys = (record: any) => Object.keys(record).map(Number).sort((a, b) => a - b);

const pool: number[] = [];
const poolIdx: Record<string, number> = {};
function internSeq(seq: number[]): number {
  const key = seq.join(",");
  if (poolIdx[key] != null) return poolIdx[key];
  const off = pool.length;
  pool.push(...seq);
  poolIdx[key] = off;
  return off;
}

const canonKeys = keys(canonical);
const compatKeys = keys(compatibility);
const cccKeys = keys(ccc);
const canonRows = canonKeys.map(cp => { const seq = canonical[String(cp)]; return [cp, internSeq(seq), seq.length]; });
const compatRows = compatKeys.map(cp => { const seq = compatibility[String(cp)]; return [cp, internSeq(seq), seq.length]; });

const bin: number[] = [];
const pushU32 = (v: number) => bin.push(v & 0xff, (v >>> 8) & 0xff, (v >>> 16) & 0xff, (v >>> 24) & 0xff);
for (const b of utf8Bytes("ZJNM0001")) bin.push(b);
pushU32(canonRows.length); pushU32(compatRows.length); pushU32(cccKeys.length); pushU32(compose.length); pushU32(pool.length);
for (const [cp, off, len] of canonRows) { pushU32(cp); pushU32(off | (len << 24)); }
for (const [cp, off, len] of compatRows) { pushU32(cp); pushU32(off | (len << 24)); }
for (const cp of cccKeys) pushU32(cp | (ccc[String(cp)] << 24));
for (const [a, b, to] of compose) { pushU32(a); pushU32(b); pushU32(to); }
for (const cp of pool) pushU32(cp);
writeHex(binOut, bin.map(b => b.toString(16).padStart(2, "0")).join(""));

process.stdout.write(`//! GENERATED from the Unicode Character Database (UnicodeData.txt +
//! CompositionExclusions.txt). Do not edit by hand; see tools/gen_norm.ts.
//! Canonical/compatibility decomposition, combining classes, and primary
//! composites for String.prototype.normalize (NFC/NFD/NFKC/NFKD), packed in
//! zero-relocation little-endian binary \`unicode_normalize_data.bin\`.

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
`);
process.stderr.write(`canon=${canonKeys.length} compat=${compatKeys.length} ccc=${cccKeys.length} compose=${compose.length} pool=${pool.length}\n`);
