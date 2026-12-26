// Generate src/iana_offsets_data.bin: the UTC offset and daylight saving of
// every zone in src/iana_zones.zig through 2100 (src/iana_offsets.zig repeats the last
// rules from there on), from the time zone rules that
// Bun's JavaScriptCore reads through ICU (see gen_cldr_dates.ts).
//
//   bun tools/gen_iana_offsets.ts [icudt.dat]
import { IcuData } from "./lib/icu_data";

declare const Bun: any;
const src = import.meta.dir + "/../src/";
const tz = (await IcuData.system(process.argv[2])).bundle("zoneinfo64")! as any;
const names = [...(await Bun.file(src + "iana_zones.zig").text()).matchAll(/^ {4}"([^"]+)",$/gm)].map(m => m[1]).filter(n => tz.Names.includes(n)).sort();
const LAST_YEAR = 2100;

/** The local day (since 1970) that a rule names: ICU's SimpleTimeZone encoding of day and weekday. */
function ruleDay(year: number, month: number, day: number, weekday: number): number {
  const at = (d: number, m = month) => Date.UTC(year, m, d) / 864e5, dow = (d: number) => (((d + 4) % 7) + 7) % 7;
  if (weekday === 0) return at(day);
  if (weekday > 0) { // the day-th weekday of the month, from its end when negative
    const w = weekday - 1;
    if (day > 0) return at(1) + ((w - dow(at(1)) + 7) % 7) + 7 * (day - 1);
    const last = at(0, month + 1);
    return last - ((dow(last) - w + 7) % 7) + 7 * (day + 1);
  }
  const w = -weekday - 1, edge = at(Math.abs(day));
  return day > 0 ? edge + ((w - dow(edge) + 7) % 7) : edge - ((dow(edge) - w + 7) % 7);
}

type Row = [at: number, raw: number, saving: number];
function rowsOf(name: string): Row[] {
  let zone = tz.Zones[tz.Names.indexOf(name)];
  if (typeof zone === "number") zone = tz.Zones[zone];
  const wide = (v: number[] = []) => Array.from({ length: v.length / 2 }, (_, i) => v[2 * i] * 2 ** 32 + (v[2 * i + 1] >>> 0));
  const at = [...wide(zone.transPre32), ...(zone.trans ?? []), ...wide(zone.transPost32)];
  const type = (i: number): [number, number] => [zone.typeOffsets[2 * i], zone.typeOffsets[2 * i + 1]];
  const rows: Row[] = [[-(2 ** 34), ...type(0)], ...at.map((t, i): Row => [t, ...type(zone.typeMap[i])])];
  if (zone.finalRule) {
    const raw = zone.finalRaw, r = tz.Rules[zone.finalRule], saving = r[10];
    // Rule times are in wall, standard or universal time.
    const instant = (year: number, i: number, before: number) =>
      ruleDay(year, r[i], r[i + 1], r[i + 2]) * 86400 + r[i + 3] - (r[i + 4] === 2 ? 0 : raw + (r[i + 4] === 0 ? before : 0));
    const final: Row[] = [];
    for (let y = zone.finalYear; y <= LAST_YEAR; y++) final.push([instant(y, 0, 0), raw, saving], [instant(y, 5, saving), raw, 0]);
    final.sort((a, b) => a[0] - b[0]);
    rows.push(...final);
  }
  return rows.filter((row, i) => i === 0 || row[1] !== rows[i - 1][1] || row[2] !== rows[i - 1][2]);
}

const zones = names.map(rowsOf), text = Buffer.from(names.join("")), rows = zones.flat();
const HEADER = 16, ZONE = 8, out = Buffer.alloc(HEADER + ZONE * names.length + 8 * rows.length + text.length);
out.write("ZJIZ0002");
out.writeUInt32LE(names.length, 8);
out.writeUInt32LE(rows.length, 12);
let row = 0, nameAt = 0;
names.forEach((name, i) => {
  out.writeUInt16LE(nameAt, HEADER + ZONE * i);
  out.writeUInt16LE(name.length, HEADER + ZONE * i + 2);
  out.writeUInt16LE(row, HEADER + ZONE * i + 4);
  out.writeUInt16LE(zones[i].length, HEADER + ZONE * i + 6);
  for (const [at, raw, saving] of zones[i])
    out.writeBigInt64LE((BigInt(at) << 28n) | (BigInt(raw + saving + (1 << 17)) << 10n) | BigInt(saving / 60), HEADER + ZONE * names.length + 8 * row++);
  nameAt += name.length;
});
text.copy(out, HEADER + ZONE * names.length + 8 * rows.length);
if (row > 0xffff) throw new Error("too many transitions");
await Bun.write(src + "iana_offsets_data.bin", out);
console.log(`tzdata ${tz.TZVersion}: ${names.length} zones, ${rows.length} transitions, ${out.length} bytes`);
