// Generate src/cldr_dates_data.bin: everything Intl needs to write dates, time
// zones, relative times and lists in each locale.
//
// The source is the ICU data archive that Bun's JavaScriptCore reads, so the
// output is what `bun` prints. On macOS that is the system's own ICU.
//
//   bun tools/gen_cldr_dates.ts [icudt.dat]
//
// Resource inheritance (parent bundles, "/LOCALE/…" aliases) is resolved here;
// src/cldr_dates.zig only does indexed lookups. Layout is described there.
import { Alias, IcuData, type Res } from "./lib/icu_data";

declare const Bun: any;
const root = import.meta.dir + "/../src/";
const icu = await IcuData.system(process.argv[2]);
type Table = { [key: string]: Res };
const isTable = (v: Res | undefined): v is Table => typeof v === "object" && v !== null && !Array.isArray(v) && !(v instanceof Alias) && !(v instanceof Uint8Array);

// ── Resource inheritance ────────────────────────────────────────────────────

/** The value at `path`, inherited as ICU inherits it: tables merge key by key, nearest bundle first. */
function lookup(tree: string, locale: string, path: string[]): Res | undefined {
  let merged: Table | undefined;
  for (const l of icu.chain(tree, locale)) {
    let at: Res | undefined = icu.bundle(tree + l) ?? undefined;
    for (let i = 0; at !== undefined && i <= path.length; i++) {
      if (at instanceof Alias) {
        const target = at.path.split("/").slice(2);
        at = lookup(tree, locale, [...target, ...path.slice(i)]);
        break;
      }
      if (i < path.length) at = isTable(at) ? at[path[i]] : undefined;
    }
    if (at === undefined) continue;
    if (!isTable(at)) return merged ?? at;
    merged ??= {};
    for (const key in at) if (!(key in merged)) {
      const item = at[key];
      merged[key] = item instanceof Alias || isTable(item) ? lookup(tree, locale, [...path, key])! : item;
    }
  }
  return merged;
}
const table = (tree: string, locale: string, ...path: string[]): Table => {
  const v = lookup(tree, locale, path);
  return isTable(v) ? v : {};
};
/** The value at `path` in the first bundle that has one itself. */
function nearest(locale: string, ...path: string[]): Res | undefined {
  for (const l of icu.chain("", locale)) {
    let at: Res | undefined = icu.bundle(l) ?? undefined;
    for (const key of path) at = isTable(at) ? at[key] : undefined;
    if (at !== undefined && !(at instanceof Alias)) return at;
  }
}
const strings = (v: Res | undefined): string[] => Array.isArray(v) ? v.map(x => Array.isArray(x) ? String(x[0]) : String(x)) : [];

// ── Interned output ─────────────────────────────────────────────────────────

class Pool<T> {
  ids = new Map<string, number>();
  items: T[] = [];
  id(item: T): number {
    const key = JSON.stringify(item);
    let id = this.ids.get(key);
    if (id === undefined) {
      this.ids.set(key, (id = this.items.length));
      this.items.push(item);
      if (id > 0xffff) throw new Error("pool overflow");
    }
    return id;
  }
}
const texts = new Pool<string>();
const lists = new Pool<number[]>();
texts.id("");
lists.id([]);
const textList = (items: string[]) => lists.id(items.map(x => texts.id(x)));

// ── Date patterns: DateTimePatternGenerator's pattern map ───────────────────

const NARROW = -0x101, SHORTER = -0x102, SHORT = -0x103, LONG = -0x104, NUMERIC = 0x100, DELTA = 0x10;
// ICU's dtTypes: pattern letter, field, type, minimum length.
const types: [string, number, number, number][] = [
  ["G", 0, SHORT, 1], ["G", 0, LONG, 4], ["G", 0, NARROW, 5],
  ["y", 1, NUMERIC, 1], ["Y", 1, NUMERIC + DELTA, 1], ["u", 1, NUMERIC + 2 * DELTA, 1], ["r", 1, NUMERIC + 3 * DELTA, 1],
  ["U", 1, SHORT, 1], ["U", 1, LONG, 4], ["U", 1, NARROW, 5],
  ["Q", 2, NUMERIC, 1], ["Q", 2, SHORT, 3], ["Q", 2, LONG, 4], ["Q", 2, NARROW, 5],
  ["M", 3, NUMERIC, 1], ["M", 3, SHORT, 3], ["M", 3, LONG, 4], ["M", 3, NARROW, 5],
  ["L", 3, NUMERIC + DELTA, 1], ["L", 3, SHORT - DELTA, 3], ["L", 3, LONG - DELTA, 4], ["L", 3, NARROW - DELTA, 5],
  ["w", 4, NUMERIC, 1], ["W", 5, NUMERIC, 1],
  ["E", 6, SHORT, 1], ["E", 6, LONG, 4], ["E", 6, NARROW, 5], ["E", 6, SHORTER, 6],
  ["c", 6, NUMERIC + 2 * DELTA, 1], ["c", 6, SHORT - 2 * DELTA, 3], ["c", 6, LONG - 2 * DELTA, 4], ["c", 6, NARROW - 2 * DELTA, 5], ["c", 6, SHORTER - 2 * DELTA, 6],
  ["e", 6, NUMERIC + DELTA, 1], ["e", 6, SHORT - DELTA, 3], ["e", 6, LONG - DELTA, 4], ["e", 6, NARROW - DELTA, 5], ["e", 6, SHORTER - DELTA, 6],
  ["D", 7, NUMERIC, 1], ["F", 8, NUMERIC, 1], ["d", 9, NUMERIC, 1], ["d", 9, SHORT, 3], ["g", 9, NUMERIC + DELTA, 1],
  ["a", 10, SHORT, 1], ["a", 10, LONG, 4], ["a", 10, NARROW, 5],
  ["b", 10, SHORT - DELTA, 1], ["b", 10, LONG - DELTA, 4], ["b", 10, NARROW - DELTA, 5],
  ["B", 10, SHORT - 3 * DELTA, 1], ["B", 10, LONG - 3 * DELTA, 4], ["B", 10, NARROW - 3 * DELTA, 5],
  ["H", 11, NUMERIC + 10 * DELTA, 1], ["k", 11, NUMERIC + 11 * DELTA, 1], ["h", 11, NUMERIC, 1], ["K", 11, NUMERIC + DELTA, 1],
  ["m", 12, NUMERIC, 1], ["s", 13, NUMERIC, 1], ["A", 13, NUMERIC + DELTA, 1], ["S", 14, NUMERIC, 1],
  ["v", 15, SHORT - 2 * DELTA, 1], ["v", 15, LONG - 2 * DELTA, 4], ["z", 15, SHORT, 1], ["z", 15, LONG, 4],
  ["Z", 15, NARROW - DELTA, 1], ["Z", 15, LONG - DELTA, 4], ["Z", 15, SHORT - DELTA, 5], ["O", 15, SHORT - DELTA, 1], ["O", 15, LONG - DELTA, 4],
  ["V", 15, SHORT - DELTA, 1], ["V", 15, LONG - DELTA, 2], ["V", 15, LONG - 1 - DELTA, 3], ["V", 15, LONG - 2 - DELTA, 4],
  ["X", 15, NARROW - DELTA, 1], ["X", 15, SHORT - DELTA, 2], ["X", 15, LONG - DELTA, 4],
  ["x", 15, NARROW - DELTA, 1], ["x", 15, SHORT - DELTA, 2], ["x", 15, LONG - DELTA, 4],
];

type Skeleton = { original: string; base: string; type: number[] };
function skeletonOf(pattern: string): Skeleton {
  const original: string[] = Array(16).fill(""), base: string[] = Array(16).fill(""), type: number[] = Array(16).fill(0);
  // ICU reads 50 tokens at most: runs of one letter, also in quotes, and other single characters.
  const readable = (pattern.match(/([A-Za-z])\1*|[^A-Za-z]/g) ?? []).slice(0, 50).join("");
  for (const run of readable.replace(/'[^']*('|$)/g, " ").match(/([A-Za-z])\1*/g) ?? []) {
    const rows = types.filter(t => t[0] === run[0]);
    if (!rows.length) continue;
    let row = rows[0];
    for (const r of rows) if (r[3] <= run.length) row = r;
    original[row[1]] = run;
    base[row[1]] = row[0].repeat(row[3]);
    type[row[1]] = row[2] + (row[2] > 0 ? run.length : 0);
  }
  const hour = original[11][0];
  if (hour === "h" || hour === "K") {
    if (!original[10]) { original[10] = base[10] = "a"; type[10] = SHORT; }
  } else if (hour) { original[10] = base[10] = ""; type[10] = 0; }
  return { original: original.join(""), base: base.join(""), type };
}

type Entry = { skeleton: Skeleton; pattern: string; key: string };
/** addPatternWithSkeleton: `key` is "" when the skeleton comes from the pattern itself. */
function addPattern(map: Entry[], pattern: string, key: string, override: boolean) {
  const skeleton = skeletonOf(key || pattern);
  const sameBase = map.find(e => e.skeleton.base === skeleton.base);
  if (sameBase && (!sameBase.key || (key && !override)) && !override) return;
  const same = map.find(e => e.skeleton.original === skeleton.original);
  if (same && (!override || (key && same.key))) return;
  const old = map.find(e => e.skeleton.base === skeleton.base && e.skeleton.type.every((t, i) => t === skeleton.type[i]));
  if (old) { old.pattern = pattern; old.key = key; }
  else map.push({ skeleton, pattern, key });
}

const unused = /[QqwWDFg]/; // fields that no Intl option asks for
function patternMap(styles: string[], available: Table): Entry[] {
  const map: Entry[] = [];
  for (const c of "GyMEdaHmsSv") addPattern(map, c, "", false);
  for (let i = 0; i < 4; i++) { addPattern(map, styles[4 + i], "", false); addPattern(map, styles[i], "", false); }
  for (const key in available) {
    const v = available[key];
    if (typeof v === "string" && !unused.test(key)) addPattern(map, v, key, true);
  }
  // getBestRaw visits the entries by the first letter of the base skeleton, then as they were added; the first of equals wins.
  const order = (e: Entry) => e.skeleton.base.charCodeAt(0);
  return map.sort((a, b) => order(a) - order(b));
}

// ── Interval patterns: DateIntervalInfo's hash table ────────────────────────

/** Orders skeletons as ICU's UHashtable iterates over them, which breaks ties in getBestSkeleton. */
function hashOrder(keys: string[]): string[] {
  const primes = [7, 13, 31, 61, 127, 251, 509, 1021];
  const hash = (s: string) => { let h = s.length; const inc = ((s.length - 32) / 32 | 0) + 1; for (let i = 0; i < s.length; i += inc) h = (Math.imul(h, 37) + s.charCodeAt(i)) | 0; return h & 0x7fffffff; };
  let size = primes[4], slots: (string | null)[] = Array(size).fill(null), count = 0;
  const put = (key: string) => {
    const h = hash(key); let i = (h ^ 0x4000000) % size, jump = 0;
    while (slots[i] !== null) { jump ||= (h % (size - 1)) + 1; i = (i + jump) % size; }
    slots[i] = key;
  };
  for (const key of keys) {
    if (count > size / 2) {
      const old = slots; size = primes[primes.indexOf(size) + 1]; slots = Array(size).fill(null);
      for (let i = old.length - 1; i >= 0; i--) if (old[i] !== null) put(old[i]!);
    }
    put(key); count++;
  }
  return slots.filter(x => x !== null) as string[];
}

function intervals(v: Table): number[] {
  const keys = Object.keys(v).filter(k => isTable(v[k]) && !k.includes("%"));
  const out: number[] = [];
  for (const key of hashOrder(keys)) {
    if (unused.test(key)) continue;
    const items = Object.entries(v[key] as Table).filter(([letter, p]) => typeof p === "string" && letter.length === 1);
    out.push(texts.id(key), items.length);
    for (const [letter, p] of items) out.push(letter.charCodeAt(0), texts.id(p as string));
  }
  return out;
}

// ── Calendars ───────────────────────────────────────────────────────────────

const calendars = ["gregorian", "buddhist", "chinese", "coptic", "dangi", "ethiopic", "ethiopic-amete-alem", "hebrew", "indian",
  "islamic", "islamic-civil", "islamic-tbla", "islamic-umalqura", "iso8601", "japanese", "persian", "roc"];
const appendKeys = ["Era", "Year", "", "Month", "", "", "Day-Of-Week", "", "", "Day", "", "Hour", "Minute", "Second", "", "Timezone"];
const periods = ["midnight", "noon", "morning1", "afternoon1", "evening1", "night1", "morning2", "afternoon2", "evening2", "night2"];
const widths = ["abbreviated", "wide", "narrow"];

function indexed(v: Res | undefined, size = 0): string[] {
  if (!isTable(v)) return strings(v);
  const out: string[] = Array(size).fill("");
  for (const k in v) if (/^\d+$/.test(k)) out[+k] = String(v[k]);
  return Array.from(out, x => x ?? "");
}

/** Names as DateFormatSymbols finds them: another width of the same calendar comes before the calendar that lends to it. */
function symbols(locale: string, type: string, path: string[]): string[] {
  for (let calendar = type; ;) {
    const found = nearest(locale, "calendar", calendar, ...path);
    if (found !== undefined) return strings(found);
    let at: Res | undefined = icu.bundle("root")!.calendar, i = 0;
    for (const keys = [calendar, ...path]; i < keys.length && !(at instanceof Alias); i++) at = isTable(at) ? at[keys[i]] : undefined;
    if (!(at instanceof Alias)) return [];
    const [lender, ...rest] = at.path.split("/").slice(3);
    path = [...rest, ...path.slice(i - 1)];
    calendar = lender === calendar ? type : lender;
  }
}

/** Three groups that locales share separately: patterns; eras; month, day and period names. */
function calendarRecord(locale: string, type: string): number {
  const from = (type: string, path: string[]) => lookup("", locale, ["calendar", type, ...path]), get = (...path: string[]) => from(type, path);
  const styles = strings(get("DateTimePatterns"));
  // The "at time" glue is the calendar's own or the Gregorian one, but not the generic one that other data falls back on.
  const atTime = [type, "gregorian"].map(t => strings(nearest(locale, "calendar", t, "DateTimePatterns%atTime"))).find(v => v.length);
  const append = table("", locale, "calendar", type, "appendItems");
  const map = patternMap(styles, table("", locale, "calendar", type, "availableFormats"));
  const spans = table("", locale, "calendar", type, "intervalFormats");
  const names = (kind: string, context: string, ws: string[]) => ws.map(w => textList(symbols(locale, type, [kind, context, w])));
  // ICU does not complete these from the parents' tables.
  const periodNames = (w: string) => { const v = nearest(locale, "calendar", "gregorian", "dayPeriod", "format", w); return isTable(v) ? v : {}; };
  const shortPeriods = periodNames("abbreviated");
  const period = (w: string) => { const v = periodNames(w); return textList(periods.map(p => String(v[p] ?? shortPeriods[p] ?? ""))); };
  const leap = (context: string, w: string) => { const v = lookup("", locale, ["calendar", type, "monthPatterns", context, w]); return isTable(v) ? String(v.leap ?? "") : ""; };
  const ordinal = lookup("", locale, ["calendar", type, "dayOfMonthNames", "format", "abbreviated"]);
  const group = (...items: number[]) => lists.id(items);
  return group(group(
    textList([...styles.slice(0, 9), ...(atTime ?? styles.slice(9, 13))]),
    textList(appendKeys.map(k => k ? String(append[k] ?? "") : "")),
    lists.id(map.flatMap(e => [texts.id(e.key), texts.id(e.pattern)])),
    lists.id(intervals(spans)),
    texts.id(String(spans.fallback)),
  ), group(...widths.map(w => textList(indexed(get("eras", w)))),
  ), group(...names("monthNames", "format", widths), ...names("monthNames", "stand-alone", widths),
  ), group(...names("dayNames", "format", widths), ...names("dayNames", "stand-alone", widths),
  ), group(...["AmPmMarkersAbbr", "AmPmMarkers", "AmPmMarkersNarrow"].map(k => textList(strings(get(k) ?? from("gregorian", [k])))),
    ...widths.map(period),
  ), group(textList([...widths.map(w => leap("format", w)), ...widths.map(w => leap("stand-alone", w)), leap("numeric", "all")]),
    textList(strings(get("cyclicNameSets", "years", "format", "abbreviated"))),
    ordinal === undefined ? 0 : textList(isTable(ordinal) && "other" in ordinal
      ? ["one", "two", "few", "many", "other"].map(c => String(ordinal[c] ?? "")) : isTable(ordinal) ? indexed(ordinal).slice(1) : strings(ordinal)),
  ));
}

// ── Relative times and lists ────────────────────────────────────────────────

const units = ["second", "minute", "hour", "day", "week", "month", "quarter", "year"];
const plurals = ["zero", "one", "two", "few", "many", "other"];
/** Per unit, a list of (what, text) pairs; `what` is 0…4 for the names of -2…2, else 8 or 16 plus a plural category for future or past. */
function relativeTimes(locale: string, style: string): number {
  return lists.id(units.map(u => {
    const f = table("", locale, "fields", u + style), t = isTable(f.relativeTime) ? f.relativeTime : {}, out: number[] = [];
    const add = (from: Res | undefined, keys: string[], what: number) => {
      if (isTable(from)) keys.forEach((k, i) => { if (typeof from[k] === "string") out.push(what + i, texts.id(from[k] as string)); });
    };
    add(f.relative, ["-2", "-1", "0", "1", "2"], 0); add(t.future, plurals, 8); add(t.past, plurals, 16);
    return lists.id(out);
  }));
}
const durationUnits = ["year", "month", "week", "day", "hour", "minute", "second", "millisecond", "microsecond", "nanosecond"];
/** Per unit of a duration, a list of (plural category, pattern) pairs. */
const unitPatterns = (locale: string, width: string) => lists.id(durationUnits.map(unit => {
  const t = table("unit/", locale, width, "duration", unit);
  return lists.id(plurals.flatMap((p, i) => typeof t[p] === "string" ? [i, texts.id(t[p] as string)] : []));
}));
const listStyles = ["standard", "standard-short", "standard-narrow", "or", "or-short", "or-narrow", "unit", "unit-short", "unit-narrow"];
const listPatterns = (locale: string) => textList(listStyles.flatMap(s => {
  const v = table("", locale, "listPattern", s);
  return ["start", "middle", "end", "2"].map(k => String(v[k]));
}));

// ── Numbers inside dates and relative times ─────────────────────────────────

/** [system, decimal, group, minus, decimal pattern, time separator] for the default system and any other with its own symbols. */
function numberSymbols(locale: string): number {
  const all = table("", locale, "NumberElements"), system = String(all.default), out: string[] = [];
  const row = (nu: string) => {
    const s = table("", locale, "NumberElements", nu, "symbols");
    const p = lookup("", locale, ["NumberElements", nu, "patterns", "decimalFormat"]);
    return [nu, s.decimal, s.group, s.minusSign, p, s.timeSeparator ?? ":"].map(String);
  };
  const latn = row("latn");
  const minimum = String(lookup("", locale, ["NumberElements", "minimumGroupingDigits"]) ?? "1");
  out.push(system, minimum, ...latn);
  for (const nu in all) {
    if (nu === "latn" || !isTable(all[nu])) continue;
    const r = row(nu);
    if (nu === system || r.slice(1).join("\0") !== latn.slice(1).join("\0")) out.push(...r);
  }
  return textList(out);
}

// ── Locales ─────────────────────────────────────────────────────────────────

const periodRules = icu.bundle("dayPeriods")! as any;
/** The period (index into `periods`) of each hour, then whether noon and midnight have names of their own. */
function dayPeriodHours(locale: string): number {
  let set: string | undefined;
  for (let l = locale; l && set === undefined; l = l.slice(0, Math.max(0, l.lastIndexOf("_")))) set = periodRules.locales[l];
  if (set === undefined) return 0;
  const rules = periodRules.rules[set], hours: number[] = Array(26).fill(0xff);
  for (const p in rules) {
    const i = periods.indexOf(p), r = rules[p];
    if (r.at) { if (p === "noon") hours[24] = 1; else hours[25] = 1; continue; }
    if (i < 0) continue;
    for (let h = parseInt(r.from); h !== parseInt(r.before) % 24; h = (h + 1) % 24) hours[h] = i;
  }
  return lists.id(hours);
}

const supplemental = icu.bundle("supplementalData")! as any;
function regionOf(locale: string): string {
  const parts = locale.split("_"), own = parts.slice(1).find(p => /^([A-Z]{2}|\d{3})$/.test(p));
  return own ?? new Intl.Locale(parts.slice(0, 2).join("-")).maximize().region ?? "001";
}
function defaultHour(locale: string): string {
  const region = regionOf(locale), t = supplemental.timeData;
  return (t[locale.split("_")[0] + "_" + region] ?? t[region] ?? t["001"]).preferred[0];
}
/** The first day of the week (0 is Sunday), and how many days the first week of a year has at least: 1, 4 or 5. */
function weeks(locale: string): number {
  const [first, least] = (supplemental.weekData[regionOf(locale)] ?? supplemental.weekData["001"]) as unknown as number[];
  if (![1, 4, 5].includes(least)) throw new Error(`${locale}: first weeks of ${least} days`);
  return ((first - 1) << 10) | ([1, 4, 5].indexOf(least) << 13);
}
function defaultCalendar(locale: string): number {
  const p = supplemental.calendarPreferenceData, list = p[regionOf(locale)] ?? p["001"];
  return Math.max(0, calendars.indexOf(Array.isArray(list) ? list[0] : list));
}

/** Whether a 12-hour clock names the part of the day where others have AM or PM. ICU has this in its code, not its data. */
const flexibleHours = (locale: string) => new Intl.DateTimeFormat(tagOf(locale), { hour: "numeric", hour12: true }).resolvedOptions().dayPeriod === "short";

const isolated = (locale: string, item: string) => new Intl.ListFormat(locale).format([item]) !== item;
const tagOf = (locale: string) => locale.replaceAll("_", "-");
/** Whether ICU finds the locale under a name with a script, as zh_Hant_HK for zh_HK; then a time style must fit the region's clock. */
const isAliased = (name: string) => {
  const locale = icu.chain("", name)[0];
  return locale !== name && locale.replace(/_[A-Z][a-z]{3}(?=_)/, "") === name;
};
/**
 * Whether a time style is always written by its fields, not with the locale's pattern. This is code in ICU too: it does so with
 * flexible hours, and for one of the aliased names, zh_HK. So ask it whether it writes the Gregorian style as under the other name.
 */
const timeStylesByFields = (name: string) => {
  const write = (l: string) => new Intl.DateTimeFormat(tagOf(l), { timeStyle: "full", timeZone: "UTC" }).format(54e6);
  return flexibleHours(name) || (isAliased(name) && write(name) !== write(icu.chain("", name)[0]));
};
const flags = (locale: string) => (timeStylesByFields(locale) ? 0x20 : 0) | (isolated(tagOf(locale), "a") ? 0x40 : 0) | (new Intl.Collator(tagOf(locale)).resolvedOptions().locale === tagOf(locale) ? 0x80 : 0);
/** Where the direction of characters changes, as [length of the run, class of what follows] in one varint: 0 neither, 1 left to right, 2 right to left. */
function directions(): Uint8Array {
  const out: number[] = [];
  let from = 0, last = 0;
  for (let c = 0; c < 0x110000; c++) {
    const s = String.fromCodePoint(c), now = isolated("he", s) ? 1 : isolated("en", s) ? 2 : 0;
    if (now === last) continue;
    let n = (c - from) * 3 + now;
    while (n > 127) { out.push(128 | (n & 127)); n >>= 7; }
    out.push(n); from = c; last = now;
  }
  return Uint8Array.from(out);
}

const zoneRoots = new Pool<string>();
const zoneLocale = (l: string) => zoneRoots.id(icu.chain("zone/", l).find(x => x === "root" || zoneText(x))!);

function localeRecord(name: string): number[] {
  const locale = icu.chain("", name)[0];
  return [
    defaultCalendar(locale) | flags(name) | ("hHkK".indexOf(defaultHour(locale)) << 8) | weeks(locale) | (flexibleHours(locale) ? 0x8000 : 0),
    zoneLocale(locale), dayPeriodHours(locale), numberSymbols(locale), listPatterns(locale),
    relativeTimes(locale, ""), relativeTimes(locale, "-short"), relativeTimes(locale, "-narrow"),
    textList(["era", "year", "quarter", "month", "week", "", "weekday", "", "", "day", "dayperiod", "hour", "minute", "second", "", "zone"]
      .map(f => f ? String(table("", locale, "fields", f).dn ?? "") : "")),
    ...calendars.map(c => calendarRecord(locale, c)), texts.id(regionOf(locale)),
    unitPatterns(locale, "units"), unitPatterns(locale, "unitsShort"), unitPatterns(locale, "unitsNarrow"), isAliased(name) ? 1 : 0,
  ];
}

// ── Time zones ──────────────────────────────────────────────────────────────

const meta = icu.bundle("metaZones")! as any, zoneTypes = icu.bundle("timezoneTypes")! as any, tz = icu.bundle("zoneinfo64")! as any;
const zoneAliases: { [id: string]: string } = zoneTypes.typeAlias.timezone;
const canonical = (id: string) => { const to = zoneAliases[id.replaceAll("/", ":")]; return to ?? id; };
const zones: string[] = [...new Set<string>([...Object.keys(zoneTypes.typeMap.timezone).map(k => k.replaceAll(":", "/"))])].filter(id => canonical(id) === id).sort();
const zoneRegion = new Map<string, string>(tz.Names.map((n: string, i: number) => [n, tz.Regions[i]]));
const metazones: string[] = Object.keys(meta.mapTimezones).sort();
const regions = [...new Set(zones.map(z => zoneRegion.get(z) ?? "001"))].filter(r => r !== "001").sort();
const nameTypes = ["lg", "ls", "ld", "sg", "ss", "sd"];
const zoneFormats = ["gmtFormat", "hourFormat", "regionFormat", "fallbackFormat"];
const EXEMPLAR = 0x100, REGION = 0x400, OWN = 0x1000, META = 0x2000;

const blocks = new Map<string, Uint8Array | null>();
/** One locale's own zone strings, as sorted (key, text) pairs; null when it adds nothing to its parent's. */
function zoneText(locale: string): Uint8Array | null {
  let block = blocks.get(locale);
  if (block !== undefined) return block;
  const own = (icu.bundle("zone/" + locale)?.zoneStrings ?? {}) as Table, items = new Map<number, string>();
  const parent = icu.chain("zone/", locale)[1] ?? null;
  zoneFormats.forEach((k, i) => { if (typeof own[k] === "string") items.set(i, own[k] as string); });
  zones.forEach((z, i) => {
    const v = own[z.replaceAll("/", ":")];
    if (!isTable(v)) return;
    if (typeof v.ec === "string") items.set(EXEMPLAR + i, v.ec);
    nameTypes.forEach((t, j) => { if (typeof v[t] === "string") items.set(OWN + 8 * i + j, v[t] as string); });
  });
  metazones.forEach((m, i) => {
    const v = own["meta:" + m];
    if (isTable(v)) nameTypes.forEach((t, j) => { if (typeof v[t] === "string") items.set(META + 8 * i + j, v[t] as string); });
  });
  const countries = (l: string) => {
    while (!icu.bundle("region/" + l) && l.includes("_")) l = l.slice(0, l.lastIndexOf("_"));
    return table("region/", l, "Countries");
  };
  const mine = countries(locale), inherited = parent === null ? {} : countries(parent);
  regions.forEach((r, i) => { if (typeof mine[r] === "string" && mine[r] !== inherited[r]) items.set(REGION + i, mine[r] as string); });
  if (items.size === 0) block = null;
  else {
    const keys = [...items.keys()].sort((a, b) => a - b), head: number[] = [keys.length & 0xff, keys.length >> 8];
    let last = 0;
    for (const k of keys) { let d = k - last; last = k; while (d > 127) { head.push(128 | (d & 127)); d >>= 7; } head.push(d); }
    block = Buffer.concat([Buffer.from(head), Buffer.from(keys.map(k => items.get(k)!).join("\0") + "\0")]);
  }
  blocks.set(locale, block);
  return block;
}

// ── Output ──────────────────────────────────────────────────────────────────

class Out {
  parts: Uint8Array[] = []; length = 0;
  bytes(b: Uint8Array) { this.parts.push(b); this.length += b.length; }
  ints(items: number[], size: 2 | 4) {
    const b = new DataView(new ArrayBuffer(items.length * size));
    items.forEach((x, i) => size === 2 ? b.setUint16(2 * i, x, true) : b.setInt32(4 * i, x, true));
    this.bytes(new Uint8Array(b.buffer));
  }
  align() { while (this.length % 4) this.bytes(new Uint8Array(1)); }
  done() { return Buffer.concat(this.parts); }
}
/** Offsets of variable-length items, one more than there are items. */
function offsets(lengths: number[]): number[] { let at = 0; const out = [0]; for (const n of lengths) out.push((at += n)); return out; }
const PAGE = 0x10000;
/** Items that are only ever read in place, so none crosses a page: each page is compressed by itself and unpacked when first used. */
class Pages {
  out = new Out();
  /** Appends the items in groups and returns the offset of each group. */
  add(items: Uint8Array[], group: number): number[] {
    const at: number[] = [];
    for (let i = 0; i < items.length; i += group) {
      const bytes = Buffer.concat(items.slice(i, i + group));
      if (bytes.length > PAGE) throw new Error("item larger than a page");
      if ((this.out.length % PAGE) + bytes.length > PAGE) this.fill();
      at.push(this.out.length);
      this.out.bytes(bytes);
    }
    return at;
  }
  fill() { this.out.bytes(new Uint8Array((PAGE - this.out.length % PAGE) % PAGE)); }
  packed(): Uint8Array[] {
    this.fill();
    const all = this.out.done(), out: Uint8Array[] = [];
    for (let i = 0; i < all.length; i += PAGE) out.push(new Uint8Array(Bun.deflateSync(all.subarray(i, i + PAGE), { level: 9, windowBits: -15, memLevel: 9 })));
    return out;
  }
}
const u16 = (items: number[]) => { const o = new Out(); o.ints(items, 2); return o.done(); };
const i32 = (items: number[]) => { const o = new Out(); o.ints(items, 4); return o.done(); };

/** Some bundles, such as ja_JP_TRADITIONAL, have no tag of their own. */
const isTag = (tag: string) => { try { return new Intl.DateTimeFormat(tag).resolvedOptions().locale === Intl.getCanonicalLocales(tag)[0]; } catch { return false; } };
const localeNames = icu.locales("").filter(l => l !== "root" && isTag(l.replaceAll("_", "-"))).map(l => ({ l, tag: l.replaceAll("_", "-") })).sort((a, b) => a.tag < b.tag ? -1 : 1);
for (const { tag } of localeNames) texts.id(tag);
localeRecord("en"); // the default locale first, so that its data shares a few pages
const localeIndex = localeNames.flatMap(({ l, tag }) => [texts.id(tag), lists.id(localeRecord(l))]);

const minutes = (s: string) => Date.parse(s.replace(" ", "T") + "Z") / 60000;
const history = zones.map(z => ((meta.metazoneInfo[z.replaceAll("/", ":")] ?? []) as string[][]).flatMap(([m, from, to]) => {
  const at = metazones.indexOf(m);
  if (at < 0) throw new Error("unknown metazone " + m);
  return [at, from ? minutes(from) : 0, to && !to.startsWith("9999") ? minutes(to) : 0x7fffffff];
}));
const perRegion = new Map<string, number>();
for (const z of zones) { const r = zoneRegion.get(z) ?? "001"; perRegion.set(r, (perRegion.get(r) ?? 0) + 1); }
const historyAt = offsets(history.map(h => h.length / 3));
const zoneRows = zones.flatMap((z, i) => {
  const r = zoneRegion.get(z) ?? "001", primary = r !== "001" && (perRegion.get(r) === 1 || meta.primaryZones[r] === z);
  return [texts.id(z), r === "001" ? 0xffff : regions.indexOf(r), primary ? 1 : 0, historyAt[i]];
});
zoneRows.push(0, 0, 0, historyAt[zones.length]);
/** The identifiers that the engine accepts: not ICU's own, such as PST or SystemV/EST5. In the order of zoneIdOrder. */
const isZoneId = (id: string) => { try { new Intl.DateTimeFormat("en", { timeZone: id }); return true; } catch { return false; } };
const ids = [...new Set<string>([...zones, ...tz.Names, ...Object.keys(zoneAliases).map(k => k.replaceAll(":", "/"))])]
  .filter(id => zones.includes(canonical(id)) && isZoneId(id)).sort((a, b) => a.toLowerCase() < b.toLowerCase() ? -1 : 1);
const listedZones = new Set(Intl.supportedValuesOf("timeZone"));
const golden = metazones.flatMap((m, i) => Object.entries(meta.mapTimezones[m] as { [r: string]: string }).map(([r, z]) => [i, r === "001" ? 0xffff : regions.indexOf(r), zones.indexOf(canonical(z))]))
  .filter(g => g[2] >= 0).flat();
const idRows = ids.flatMap(id => [texts.id(id), zones.indexOf(canonical(id)) | (listedZones.has(id) ? 0x8000 : 0)]), regionIds = regions.map(r => texts.id(r));

const zoneParents = zoneRoots.items.map(() => 0);
for (let i = 0; i < zoneRoots.items.length; i++) {
  const p = icu.chain("zone/", zoneRoots.items[i])[1];
  zoneParents[i] = p === undefined ? 0xffff : zoneLocale(p);
}
/** A list as u16s: its length; or, with the top bit set, the number of (index, item) changes to the list named next. */
function packLists(): number[][] {
  const out: number[][] = [], depth: number[] = [], bySize = new Map<number, number[]>();
  lists.items.forEach((l, id) => {
    let best = [l.length, ...l], from = -1;
    const similar = bySize.get(l.length) ?? [];
    if (l.length > 4) for (const other of similar) {
      if (depth[other] > 3) continue;
      const o = lists.items[other], room = (best.length - 2) / 2;
      let changes = 0;
      for (let i = 0; i < l.length && changes < room; i++) if (o[i] !== l[i]) changes++;
      if (changes >= room) continue;
      best = [0x8000 | changes, other, ...l.flatMap((x, i) => x === o[i] ? [] : [i, x])];
      from = other;
    }
    out.push(best);
    depth.push(from < 0 ? 0 : depth[from] + 1);
    bySize.set(l.length, [...similar, id]);
  });
  return out;
}
// Texts and lists are found by walking from the start of their group of 16.
const pages = new Pages(), packedLists = packLists();
const textAt = pages.add(texts.items.map(s => Buffer.from(s + "\0")), 16);
const listAt = (pages.out.align(), pages.add(packedLists.map(l => u16(l)), 16));
const zoneTexts = zoneRoots.items.map(l => zoneText(l) ?? new Uint8Array(2));
const zoneTextAt = pages.add(zoneTexts, 1);
const packed = pages.packed();

const strong = directions();
const sections: [Uint8Array, number][] = [
  [i32(offsets(packed.map(b => b.length))), packed.length], [Buffer.concat(packed), 0],
  [i32(textAt), texts.items.length], [i32(listAt), lists.items.length],
  [u16(localeIndex), localeNames.length],
  [i32(zoneTextAt), zoneTextAt.length], [u16(zoneParents), 0],
  [u16(zoneRows), zones.length], [i32(history.flat()), history.flat().length / 3],
  [u16(idRows), ids.length],
  [u16(golden), golden.length / 3], [u16(regionIds), regions.length], [strong, strong.length],
];
const head = new Out(), body = new Out(), start = 8 + 8 * sections.length, index: number[] = [];
for (const [bytes, count] of sections) { body.align(); index.push(start + body.length, count); body.bytes(bytes); }
head.bytes(Buffer.from("ZJDT0001"));
head.ints(index, 4);
head.bytes(body.done());
const blob = head.done();
await Bun.write(root + "cldr_dates_data.bin", blob);
console.log(`ICU ${process.versions.icu}: ${localeNames.length} locales; ${texts.items.length} texts; ${lists.items.length} lists (${packedLists.flat().length} of ${lists.items.flat().length} items)`);
console.log(`${zones.length} zones, ${metazones.length} metazones, ${zoneRoots.items.length} zone texts (${zoneTexts.reduce((a, b) => a + b.length, 0)} bytes); ${packed.length} pages`);
console.log(`cldr_dates_data.bin ${blob.length}`);
