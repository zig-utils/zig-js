/** Generate UTS-46 IDNA and label-validity tables into zero-relocation binary. */
import { readText, utf8Bytes, writeHex, writeText } from "./lib/home";

type Entry = [number, number, string, number, number];
type Range = [number, number, string];
const args = process.argv.slice(2);
const mappingPath = args[0] || "/tmp/idnamap.txt", ucdPath = args[1] || "/tmp/ucd.txt", joiningPath = args[2] || "/tmp/jt.txt", bidiPath = args[3] || "/tmp/bidi.txt", output = args[4] || "src/unicode_idna_data.zig", binOut = args[5] || "src/unicode_idna_data.bin";
const entries: Entry[] = [], mapData: number[] = [], mapIndex: Record<string, number> = {};
function addMap(values: number[]): number { const key = values.join(","); if (mapIndex[key] != null) return mapIndex[key]; const offset = mapData.length; mapData.push(...values); mapIndex[key] = offset; return offset; }
for (const raw of readText(mappingPath).split("\n")) {
  const line = raw.split("#")[0].trim(); if (!line) continue;
  const parts = line.split(";").map(value => value.trim()), bounds = parts[0].split("..");
  const low = Number.parseInt(bounds[0], 16), high = Number.parseInt(bounds[1] || bounds[0], 16), status = parts[1] || "";
  if (["valid", "deviation", "disallowed_STD3_valid"].indexOf(status) >= 0) continue;
  if (status === "mapped" || status === "disallowed_STD3_mapped") {
    const target = parts[2] ? parts[2].split(/\s+/).map(value => Number.parseInt(value, 16)) : [];
    if (!target.length) continue;
    entries.push([low, high, "mapped", addMap(target), target.length]);
  } else if (status === "ignored" || status === "disallowed") entries.push([low, high, status, 0, 0]);
  else throw new Error(`unknown status: '${status}' on ${line}`);
}
entries.sort((a, b) => a[0] - b[0] || a[1] - b[1]);
const merged: Entry[] = [];
for (const entry of entries) { const prior = merged[merged.length - 1]; if (prior && prior[2] === entry[2] && (entry[2] === "ignored" || entry[2] === "disallowed") && entry[0] === prior[1] + 1) prior[1] = entry[1]; else merged.push(entry.slice() as Entry); }
const marks: number[] = [], virama: number[] = []; let pending: [number, string, string] | null = null;
for (const raw of readText(ucdPath).split("\n")) {
  const fields = raw.replace(/\r$/, "").split(";"); if (fields.length < 4) continue;
  const point = Number.parseInt(fields[0], 16), name = fields[1], category = fields[2], combining = fields[3];
  if (name.endsWith(", First>")) { pending = [point, category, combining]; continue; }
  if (name.endsWith(", Last>") && pending) { for (let value = pending[0]; value <= point; value += 1) { if (["Mn", "Mc", "Me"].indexOf(pending[1]) >= 0) marks.push(value); if (pending[2] === "9") virama.push(value); } pending = null; continue; }
  if (["Mn", "Mc", "Me"].indexOf(category) >= 0) marks.push(point); if (combining === "9") virama.push(point);
}
function coalesce(points: number[]): number[][] { const unique = Array.from(new Set(points)).sort((a, b) => a - b), rows: number[][] = []; for (const point of unique) { const prior = rows[rows.length - 1]; if (prior && point === prior[1] + 1) prior[1] = point; else rows.push([point, point]); } return rows; }
const bidiMap: Record<string, string> = { R: "r", AL: "al", AN: "an", EN: "en", ES: "es", CS: "cs", ET: "et", ON: "on", BN: "bn", NSM: "nsm" }, bidiRaw: Range[] = [];
for (const raw of readText(bidiPath).split("\n")) { const line = raw.split("#")[0].trim(); if (!line) continue; const parts = line.split(";").map(value => value.trim()); if (parts[1] === "L") continue; const bounds = parts[0].split(".."); bidiRaw.push([Number.parseInt(bounds[0], 16), Number.parseInt(bounds[1] || bounds[0], 16), bidiMap[parts[1]] || "other"]); }
bidiRaw.sort((a, b) => a[0] - b[0]); const bidi: Range[] = [];
for (const row of bidiRaw) { const prior = bidi[bidi.length - 1]; if (prior && prior[2] === row[2] && row[0] === prior[1] + 1) prior[1] = row[1]; else bidi.push(row.slice() as Range); }
const joiningMap: Record<string, string> = { L: "l", R: "r", D: "d", T: "t" }, joining: Range[] = [];
for (const raw of readText(joiningPath).split("\n")) { const line = raw.split("#")[0].trim(); if (!line) continue; const parts = line.split(";").map(value => value.trim()); if (!joiningMap[parts[1]]) continue; const bounds = parts[0].split(".."); joining.push([Number.parseInt(bounds[0], 16), Number.parseInt(bounds[1] || bounds[0], 16), joiningMap[parts[1]]]); }
joining.sort((a, b) => a[0] - b[0]); const markRanges = coalesce(marks), viramaValues = Array.from(new Set(virama)).sort((a, b) => a - b);

const actionIds: Record<string, number> = { mapped: 0, disallowed: 1, ignored: 2 };
const jtIds: Record<string, number> = { l: 0, r: 1, d: 2, t: 3 };
const bcIds: Record<string, number> = { l: 0, r: 1, al: 2, an: 3, en: 4, es: 5, cs: 6, et: 7, on: 8, bn: 9, nsm: 10, other: 11 };

const bin: number[] = [];
const pushU16 = (v: number) => bin.push(v & 0xff, (v >>> 8) & 0xff);
const pushU32 = (v: number) => bin.push(v & 0xff, (v >>> 8) & 0xff, (v >>> 16) & 0xff, (v >>> 24) & 0xff);
for (const b of utf8Bytes("ZJID0001")) bin.push(b);
pushU32(merged.length); pushU32(mapData.length); pushU32(markRanges.length); pushU32(joining.length); pushU32(viramaValues.length); pushU32(bidi.length);
for (const row of merged) { pushU32(row[0]); pushU32(row[1]); pushU32(row[3]); pushU16(row[4]); bin.push(actionIds[row[2]], 0); }
for (const cp of mapData) pushU32(cp);
for (const row of markRanges) { pushU32(row[0]); pushU32(row[1]); }
for (const row of joining) { pushU32(row[0]); pushU32(row[1]); bin.push(jtIds[row[2]], 0, 0, 0); }
for (const cp of viramaValues) pushU32(cp);
for (const row of bidi) { pushU32(row[0]); pushU32(row[1]); bin.push(bcIds[row[2]], 0, 0, 0); }
writeHex(binOut, bin.map(b => b.toString(16).padStart(2, "0")).join(""));

const wrapper = `//! GENERATED by tools/gen_idna.ts from the UTS-46 IdnaMappingTable.
//! Non-transitional, UseSTD3ASCIIRules=false. Do not edit by hand.
//! Packed in zero-relocation little-endian binary \`unicode_idna_data.bin\`.

const std = @import("std");

pub const Action = enum(u8) { mapped = 0, disallowed = 1, ignored = 2 };
pub const JoinType = enum(u8) { l = 0, r = 1, d = 2, t = 3 };
pub const BidiClass = enum(u8) { l = 0, r = 1, al = 2, an = 3, en = 4, es = 5, cs = 6, et = 7, on = 8, bn = 9, nsm = 10, other = 11 };

pub const MappedSeq = struct {
    off: u32,
    len: u16,

    pub inline fn at(self: MappedSeq, index: usize) u21 {
        std.debug.assert(index < self.len);
        return @intCast(readU32(map_data_offset + (@as(usize, self.off) + index) * 4));
    }
};

pub const Lookup = union(enum) { keep, ignored, disallowed, mapped: MappedSeq };

const blob = @embedFile("unicode_idna_data.bin");
const header_size: usize = 32;
const entry_size: usize = 16;
const mark_size: usize = 8;
const join_size: usize = 12;
const bidi_size: usize = 12;

fn readU16(off: usize) u16 {
    return std.mem.readInt(u16, blob[off..][0..2], .little);
}

fn readU32(off: usize) u32 {
    return std.mem.readInt(u32, blob[off..][0..4], .little);
}

pub const entries_len: usize = readU32(8);
pub const map_data_len: usize = readU32(12);
pub const mark_ranges_len: usize = readU32(16);
pub const join_ranges_len: usize = readU32(20);
pub const virama_len: usize = readU32(24);
pub const bidi_ranges_len: usize = readU32(28);

const entries_offset: usize = header_size;
const map_data_offset: usize = entries_offset + entries_len * entry_size;
const mark_ranges_offset: usize = map_data_offset + map_data_len * 4;
const join_ranges_offset: usize = mark_ranges_offset + mark_ranges_len * mark_size;
const virama_offset: usize = join_ranges_offset + join_ranges_len * join_size;
const bidi_ranges_offset: usize = virama_offset + virama_len * 4;
const expected_size: usize = bidi_ranges_offset + bidi_ranges_len * bidi_size;

comptime {
    if (blob.len != expected_size or !std.mem.eql(u8, blob[0..8], "ZJID0001")) {
        @compileError("corrupt unicode_idna_data.bin header or bounds");
    }
}

pub fn lookup(cp: u21) Lookup {
    const target: u32 = cp;
    var lo: usize = 0;
    var hi: usize = entries_len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const pos = entries_offset + mid * entry_size;
        const rlo = readU32(pos);
        const rhi = readU32(pos + 4);
        if (target < rlo) {
            hi = mid;
        } else if (target > rhi) {
            lo = mid + 1;
        } else {
            const action: Action = @enumFromInt(blob[pos + 14]);
            return switch (action) {
                .mapped => .{ .mapped = .{ .off = readU32(pos + 8), .len = readU16(pos + 12) } },
                .ignored => .ignored,
                .disallowed => .disallowed,
            };
        }
    }
    return .keep;
}

pub fn isMark(cp: u21) bool {
    const target: u32 = cp;
    var lo: usize = 0;
    var hi: usize = mark_ranges_len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const pos = mark_ranges_offset + mid * mark_size;
        const rlo = readU32(pos);
        const rhi = readU32(pos + 4);
        if (target < rlo) hi = mid else if (target > rhi) lo = mid + 1 else return true;
    }
    return false;
}

pub fn isVirama(cp: u21) bool {
    const target: u32 = cp;
    var lo: usize = 0;
    var hi: usize = virama_len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const v = readU32(virama_offset + mid * 4);
        if (target < v) hi = mid else if (target > v) lo = mid + 1 else return true;
    }
    return false;
}

pub fn joinType(cp: u21) ?JoinType {
    const target: u32 = cp;
    var lo: usize = 0;
    var hi: usize = join_ranges_len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const pos = join_ranges_offset + mid * join_size;
        const rlo = readU32(pos);
        const rhi = readU32(pos + 4);
        if (target < rlo) hi = mid else if (target > rhi) lo = mid + 1 else return @enumFromInt(blob[pos + 8]);
    }
    return null;
}

pub fn bidiClass(cp: u21) BidiClass {
    const target: u32 = cp;
    var lo: usize = 0;
    var hi: usize = bidi_ranges_len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const pos = bidi_ranges_offset + mid * bidi_size;
        const rlo = readU32(pos);
        const rhi = readU32(pos + 4);
        if (target < rlo) hi = mid else if (target > rhi) lo = mid + 1 else return @enumFromInt(blob[pos + 8]);
    }
    return .l;
}
`;
writeText(output, wrapper);
console.log(`wrote ${output} + ${binOut}: ${merged.length} entries, ${mapData.length} map cps, ${markRanges.length} mark ranges, ${joining.length} join ranges, ${viramaValues.length} virama, ${bidi.length} bidi ranges`);
