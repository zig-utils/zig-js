// Generate src/intl_calendars_data.bin: the parts of ICU's calendars that no
// short formula gives, as Bun's Intl shows them.
//
//   bun tools/gen_calendar_tables.ts
//
// Layout (little-endian): "ZJCA0001", then five (u32 offset, u32 count) pairs:
//   chinese, dangi   24 bits a year from `lunarFrom`: the first day counted from 1 January of the
//                    Gregorian year (6 bits), the ordinal of the leap month or 0 (4), the long months (13)
//   umalqura         u16 a year from 1300: the long months; other years are those of islamic-civil
//   persian          i16 years which begin a day before the 33-year cycle says
//   japanese         i32 first day of each era, as year << 9 | month << 5 | day
import { IcuData } from "./lib/icu_data";

declare const Bun: any;
const DAY = 86400e3;
const lunarFrom = -1000, lunarTo = 4000;

function reader(calendar: string) {
  const format = new Intl.DateTimeFormat("en-u-ca-" + calendar, { timeZone: "UTC", year: "numeric", month: "numeric", day: "numeric" });
  return (day: number) => {
    const out = { year: 0, month: 0, leap: false, day: 0 };
    for (const { type, value } of format.formatToParts(day * DAY)) {
      if (type === "year" || type === "relatedYear") out.year = parseInt(value);
      if (type === "month") { out.month = parseInt(value.replace(/^\D+/, "")); out.leap = value.endsWith("bis"); }
      if (type === "day") out.day = parseInt(value);
    }
    return out;
  };
}
const dayOf = (year: number, month: number, day: number) => { const d = new Date(0); d.setUTCFullYear(year, month - 1, day); return Math.round(+d / DAY); };

function lunar(calendar: string): Uint8Array {
  const read = reader(calendar), out = new Uint8Array((lunarTo - lunarFrom) * 3);
  let day = dayOf(lunarFrom, 1, 15);
  for (let at = read(day); at.month !== 1 || at.leap || at.day !== 1; ) at = read(++day);
  for (let year = lunarFrom; year < lunarTo; year++) {
    const offset = day - dayOf(year, 1, 1);
    if (offset < 0 || offset > 63) throw new Error(`${calendar} ${year} begins ${offset} days into the year`);
    let long = 0, leap = 0;
    for (let month = 0; ; month++) {
      const next = read(day + 29).day === 1 ? 29 : 30, at = read(day + next);
      if (at.day !== 1 || month > 12) throw new Error(`${calendar} ${year}: month ${month + 1}`);
      if (next === 30) long |= 1 << month;
      day += next;
      if (at.leap) leap = month + 2;
      if (at.month === 1 && !at.leap) break;
    }
    const row = offset | leap << 6 | long << 10;
    out.set([row & 255, row >> 8 & 255, row >> 16], (year - lunarFrom) * 3);
  }
  return out;
}

function umalqura(): Uint8Array {
  const read = reader("islamic-umalqura"), rows: number[] = [];
  let day = dayOf(1882, 11, 12);
  for (let year = 1300; year <= 1600; year++) {
    let long = 0;
    for (let month = 0; month < 12; month++) {
      const at = read(day), next = read(day + 29).day === 1 ? 29 : 30;
      if (at.day !== 1 || at.year !== year || at.month !== month + 1) throw new Error(`islamic-umalqura ${year}-${month + 1}: ${JSON.stringify(at)}`);
      if (next === 30) long |= 1 << month;
      day += next;
    }
    rows.push(long);
  }
  return new Uint8Array(new Uint16Array(rows).buffer);
}

function persian(): Uint8Array {
  const read = reader("persian"), years: number[] = [];
  for (let year = 1; year < 9000; year++) {
    const day = 365 * (year - 1) + Math.floor((8 * year + 21) / 33) - 492268;
    const at = read(day);
    if (at.month === 1 && at.day === 1) continue;
    if (at.month !== 1 || at.day !== 2) throw new Error(`persian ${year}: ${JSON.stringify(at)}`);
    years.push(year);
  }
  return new Uint8Array(new Int16Array(years).buffer);
}

function japanese(icu: IcuData): Uint8Array {
  const eras = (icu.bundle("supplementalData") as any).calendarData.japanese.eras, starts: number[] = [];
  for (const key in eras) if (Array.isArray(eras[key].start)) { const [y, m, d] = eras[key].start; starts[+key] = y << 9 | m << 5 | d; }
  return new Uint8Array(new Int32Array(Array.from(starts, x => x ?? 0)).buffer);
}

const sections: [Uint8Array, number][] = [[lunar("chinese"), 3], [lunar("dangi"), 3], [umalqura(), 2], [persian(), 2], [japanese(await IcuData.system()), 4]];
let offset = 8 + 8 * sections.length;
const head = Buffer.alloc(offset), body: Uint8Array[] = [];
head.write("ZJCA0001");
sections.forEach(([bytes, size], i) => {
  head.writeUInt32LE(offset, 8 + 8 * i); head.writeUInt32LE(bytes.length / size, 12 + 8 * i);
  body.push(bytes, new Uint8Array(-bytes.length & 3));
  offset += bytes.length + (-bytes.length & 3);
});
await Bun.write(import.meta.dir + "/../src/intl_calendars_data.bin", Buffer.concat([head, ...body]));
console.log(`intl_calendars_data.bin ${offset}:`, sections.map(([bytes, size]) => bytes.length / size).join(", "));
