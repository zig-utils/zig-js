// Generate locale-indexed Intl.DisplayNames data from a revision-pinned
// CLDR-JSON checkout into a zero-relocation packed binary
// (`src/intl_displaynames_data.bin`) plus thin Zig accessor wrapper.
// The runtime remains independent of CLDR and ICU.
import { fileExists, readText, run, writeHex } from "./lib/home";

const CLDR_REVISION = "a79b499916d486dca4b0f74fe423ea457705fdd9";
const CLDR_ROOT = process.argv[2];
const BIN_OUT = process.argv[3] || "src/intl_displaynames_data.bin";
if (!CLDR_ROOT) throw new Error("usage: gen_dn.ts <cldr-json-checkout> [bin-out]");
const revision = run(["git", "-C", CLDR_ROOT, "rev-parse", "HEAD"]);
if (revision.exitCode !== 0 || revision.stdout.trim() !== CLDR_REVISION) {
  throw new Error(`CLDR checkout pin drift: expected ${CLDR_REVISION}, found ${revision.stdout.trim() || revision.stderr.trim()}`);
}

const root = CLDR_ROOT.replace(/\/$/, "") + "/cldr-json";
const localeNamesRoot = root + "/cldr-localenames-full/main";
const numbersRoot = root + "/cldr-numbers-full/main";
const datesRoot = root + "/cldr-dates-full/main";
const aliasesPath = root + "/cldr-core/supplemental/aliases.json";
const locales = [
  "ar", "bg", "ca", "cs", "cy", "da", "de", "de-CH", "el", "en", "en-CA", "en-GB", "en-IN",
  "es", "es-419", "et", "fa", "fi", "fr", "fr-CA", "fr-CH", "ga", "he", "hi", "hr", "hu",
  "id", "is", "it", "ja", "ko", "lt", "lv", "mt", "nb", "nl", "pl", "pt", "pt-BR", "ro",
  "ru", "sk", "sl", "sr", "sv", "th", "tr", "uk", "vi", "zh", "zh-Hant",
].sort();

function load(path: string, keys: string[]): any {
  if (!fileExists(path)) throw new Error(`missing pinned CLDR input: ${path}`);
  let value = JSON.parse(readText(path));
  for (const key of keys) value = value[key];
  if (value == null || typeof value !== "object") throw new Error(`missing CLDR path ${keys.join(".")} in ${path}`);
  return value;
}

function loadOptional(path: string, keys: string[]): any {
  return fileExists(path) ? load(path, keys) : {};
}

const aliasesRaw = load(aliasesPath, ["supplemental", "metadata", "alias", "languageAlias"]);
const languageAliases: Record<string, string> = {};
for (const code of Object.keys(aliasesRaw)) {
  const replacement = aliasesRaw[code]._replacement;
  if (replacement && !code.includes("-") && /^[A-Za-z]+$/.test(code)) languageAliases[code] = replacement.replace(/_/g, "-");
}

function base(values: Record<string, string>): Record<string, string> {
  const out: Record<string, string> = {};
  for (const key of Object.keys(values)) if (!key.includes("-alt-")) out[key] = values[key];
  return out;
}

function alternate(values: Record<string, string>, style: "short" | "narrow"): Record<string, string> {
  const out: Record<string, string> = {};
  const suffix = `-alt-${style}`;
  for (const key of Object.keys(values)) if (key.endsWith(suffix)) out[key.slice(0, -suffix.length)] = values[key];
  return out;
}

function lowerKeys(values: Record<string, string>): Record<string, string> {
  const out: Record<string, string> = {};
  for (const key of Object.keys(values)) out[key.toLowerCase()] = values[key];
  return out;
}

function utf8Encode(text: string): number[] {
  const out: number[] = [];
  for (let i = 0; i < text.length; i++) {
    let cp = text.charCodeAt(i);
    if (cp >= 0xd800 && cp <= 0xdbff && i + 1 < text.length) {
      const lo = text.charCodeAt(i + 1);
      if (lo >= 0xdc00 && lo <= 0xdfff) {
        cp = 0x10000 + ((cp - 0xd800) << 10) + (lo - 0xdc00);
        i++;
      }
    }
    if (cp < 0x80) out.push(cp);
    else if (cp < 0x800) out.push(0xc0 | (cp >> 6), 0x80 | (cp & 0x3f));
    else if (cp < 0x10000) out.push(0xe0 | (cp >> 12), 0x80 | ((cp >> 6) & 0x3f), 0x80 | (cp & 0x3f));
    else out.push(0xf0 | (cp >> 18), 0x80 | ((cp >> 12) & 0x3f), 0x80 | ((cp >> 6) & 0x3f), 0x80 | (cp & 0x3f));
  }
  return out;
}

type StrRef = { off: number; len: number };
type TableRef = { start: number; len: number };
type PackedEntry = { code_off: number; name_off: number; code_len: number; name_len: number };

const stringBytes: number[] = [];
const stringMap = new Map<string, StrRef>();
const entries: PackedEntry[] = [];
const tableMap = new Map<string, TableRef>();

function internString(text: string): StrRef {
  if (text.length === 0) return { off: 0, len: 0 };
  const existing = stringMap.get(text);
  if (existing) return existing;
  const encoded = utf8Encode(text);
  if (encoded.length > 0xffff) throw new Error(`DisplayNames string too long: ${encoded.length}`);
  const ref = { off: stringBytes.length, len: encoded.length };
  for (const b of encoded) stringBytes.push(b);
  stringMap.set(text, ref);
  return ref;
}

function internTable(values: Record<string, string>): TableRef {
  const keys = Object.keys(values).sort();
  if (keys.length === 0) return { start: 0, len: 0 };
  const packed: PackedEntry[] = [];
  const sigParts: string[] = [];
  for (const key of keys) {
    const c = internString(key);
    const n = internString(values[key]);
    packed.push({ code_off: c.off, name_off: n.off, code_len: c.len, name_len: n.len });
    sigParts.push(`${c.off}:${c.len}:${n.off}:${n.len}`);
  }
  const sig = sigParts.join(",");
  const existing = tableMap.get(sig);
  if (existing) return existing;
  const ref = { start: entries.length, len: packed.length };
  for (const e of packed) entries.push(e);
  tableMap.set(sig, ref);
  return ref;
}

const dateFieldCodes: Record<string, string> = {
  era: "era", year: "year", quarter: "quarter", month: "month", weekOfYear: "week", weekday: "weekday",
  day: "day", dayPeriod: "dayperiod", hour: "hour", minute: "minute", second: "second", timeZoneName: "zone",
};

type LocalePacked = {
  locale: StrRef;
  locale_pattern: StrRef;
  locale_separator: StrRef;
  tables: TableRef[];
};

const localeRecords: LocalePacked[] = [];
let enCurrenciesLong: TableRef = { start: 0, len: 0 };
let enRegionsShort: TableRef = { start: 0, len: 0 };

for (const locale of locales) {
  const sourceLocale = locale === "pt-BR" ? "pt" : locale;
  const languageData = load(`${localeNamesRoot}/${sourceLocale}/languages.json`, ["main", sourceLocale, "localeDisplayNames", "languages"]);
  const regionData = load(`${localeNamesRoot}/${sourceLocale}/territories.json`, ["main", sourceLocale, "localeDisplayNames", "territories"]);
  const scriptData = load(`${localeNamesRoot}/${sourceLocale}/scripts.json`, ["main", sourceLocale, "localeDisplayNames", "scripts"]);
  const variantData = loadOptional(`${localeNamesRoot}/${sourceLocale}/variants.json`, ["main", sourceLocale, "localeDisplayNames", "variants"]);
  const displayData = load(`${localeNamesRoot}/${sourceLocale}/localeDisplayNames.json`, ["main", sourceLocale, "localeDisplayNames"]);
  const currencyData = load(`${numbersRoot}/${sourceLocale}/currencies.json`, ["main", sourceLocale, "numbers", "currencies"]);
  const dateFields = load(`${datesRoot}/${sourceLocale}/dateFields.json`, ["main", sourceLocale, "dates", "fields"]);

  const languagesLong = base(languageData);
  languagesLong.und = languagesLong.und || "root";
  const currenciesLong: Record<string, string> = {};
  const currenciesShort: Record<string, string> = {};
  const currenciesNarrow: Record<string, string> = {};
  for (const code of Object.keys(currencyData)) {
    const currency = currencyData[code];
    if (currency.displayName != null) currenciesLong[code] = currency.displayName;
    if (currency.symbol != null) currenciesShort[code] = currency.symbol;
    if (currency["symbol-alt-narrow"] != null) currenciesNarrow[code] = currency["symbol-alt-narrow"];
  }

  const fieldsLong: Record<string, string> = {};
  const fieldsShort: Record<string, string> = {};
  const fieldsNarrow: Record<string, string> = {};
  for (const code of Object.keys(dateFieldCodes)) {
    const cldr = dateFieldCodes[code];
    if (dateFields[cldr]?.displayName != null) fieldsLong[code] = dateFields[cldr].displayName;
    if (dateFields[`${cldr}-short`]?.displayName != null) fieldsShort[code] = dateFields[`${cldr}-short`].displayName;
    if (dateFields[`${cldr}-narrow`]?.displayName != null) fieldsNarrow[code] = dateFields[`${cldr}-narrow`].displayName;
  }

  const tableInputs: Array<[string, Record<string, string>]> = [
    ["languages_long", languagesLong], ["languages_short", alternate(languageData, "short")], ["languages_narrow", alternate(languageData, "narrow")],
    ["regions_long", base(regionData)], ["regions_short", alternate(regionData, "short")], ["regions_narrow", alternate(regionData, "narrow")],
    ["scripts_long", base(scriptData)], ["scripts_short", alternate(scriptData, "short")], ["scripts_narrow", alternate(scriptData, "narrow")],
    ["variants_long", lowerKeys(base(variantData))], ["variants_short", lowerKeys(alternate(variantData, "short"))], ["variants_narrow", lowerKeys(alternate(variantData, "narrow"))],
    ["currencies_long", currenciesLong], ["currencies_short", currenciesShort], ["currencies_narrow", currenciesNarrow],
    ["calendars_long", base(displayData.types?.calendar || {})],
    ["date_fields_long", fieldsLong], ["date_fields_short", fieldsShort], ["date_fields_narrow", fieldsNarrow],
  ];

  const tables: TableRef[] = [];
  for (const [name, values] of tableInputs) {
    const ref = internTable(values);
    tables.push(ref);
    if (locale === "en" && name === "currencies_long") enCurrenciesLong = ref;
    if (locale === "en" && name === "regions_short") enRegionsShort = ref;
  }

  const patterns = displayData.localeDisplayPattern;
  for (const key of ["localePattern", "localeSeparator"]) {
    const pattern = patterns[key];
    if (typeof pattern !== "string" || !pattern.includes("{0}") || !pattern.includes("{1}")) {
      throw new Error(`invalid ${key} for ${locale}`);
    }
  }
  localeRecords.push({
    locale: internString(locale),
    locale_pattern: internString(patterns.localePattern),
    locale_separator: internString(patterns.localeSeparator),
    tables,
  });
}

const languageAliasesRef = internTable(languageAliases);

const HEADER_SIZE = 48;
const LOCALE_RECORD_SIZE = 24 + 19 * 8;
const ENTRY_SIZE = 12;
const entriesOffset = HEADER_SIZE + localeRecords.length * LOCALE_RECORD_SIZE;
const stringsOffset = entriesOffset + entries.length * ENTRY_SIZE;
const outBytes: number[] = [];

function pushU16(v: number): void {
  outBytes.push(v & 0xff, (v >>> 8) & 0xff);
}
function pushU32(v: number): void {
  outBytes.push(v & 0xff, (v >>> 8) & 0xff, (v >>> 16) & 0xff, (v >>> 24) & 0xff);
}

for (const b of utf8Encode("ZJSDN001")) outBytes.push(b);
pushU32(localeRecords.length);
pushU32(entries.length);
pushU32(enCurrenciesLong.start);
pushU32(enCurrenciesLong.len);
pushU32(enRegionsShort.start);
pushU32(enRegionsShort.len);
pushU32(languageAliasesRef.start);
pushU32(languageAliasesRef.len);
pushU32(stringsOffset);
pushU32(stringBytes.length);

for (const rec of localeRecords) {
  pushU32(rec.locale.off); pushU16(rec.locale.len); pushU16(0);
  pushU32(rec.locale_pattern.off); pushU16(rec.locale_pattern.len); pushU16(0);
  pushU32(rec.locale_separator.off); pushU16(rec.locale_separator.len); pushU16(0);
  for (const t of rec.tables) { pushU32(t.start); pushU32(t.len); }
}
for (const e of entries) {
  pushU32(e.code_off); pushU32(e.name_off); pushU16(e.code_len); pushU16(e.name_len);
}
for (const b of stringBytes) outBytes.push(b);

const hexChars: string[] = [];
for (const b of outBytes) hexChars.push(b.toString(16).padStart(2, "0"));
writeHex(BIN_OUT, hexChars.join(""));

const wrapper = `//! GENERATED from CLDR-JSON revision ${CLDR_REVISION}.
//! Do not edit by hand; see tools/gen_dn.ts. Locale-indexed immutable
//! Intl.DisplayNames data and composition patterns stored in a zero-relocation
//! packed binary (\`intl_displaynames_data.bin\`).

const std = @import("std");

const blob = @embedFile("intl_displaynames_data.bin");
const header_size: usize = 48;
const locale_record_size: usize = 24 + 19 * 8; // 176 bytes
const entry_size: usize = 12;

comptime {
    if (blob.len < header_size or !std.mem.eql(u8, blob[0..8], "ZJSDN001")) {
        @compileError("invalid intl_displaynames_data.bin header");
    }
    const expected_strings_off = header_size + locales_len * locale_record_size + entry_count * entry_size;
    if (strings_offset != expected_strings_off or strings_offset + strings_len != blob.len) {
        @compileError("corrupt intl_displaynames_data.bin section bounds");
    }
}

fn readU16(off: usize) u16 {
    return std.mem.readInt(u16, blob[off..][0..2], .little);
}

fn readU32(off: usize) u32 {
    return std.mem.readInt(u32, blob[off..][0..4], .little);
}

pub const locales_len: usize = readU32(8);
const entry_count: usize = readU32(12);
const entries_offset: usize = header_size + locales_len * locale_record_size;
const strings_offset: usize = readU32(40);
const strings_len: usize = readU32(44);

inline fn stringSlice(off: u32, len: u16) []const u8 {
    return blob[strings_offset + off ..][0..len];
}

pub const Entry = struct {
    code: []const u8,
    name: []const u8,
};

pub const Table = struct {
    start: u32,
    len: u32,

    pub inline fn at(self: Table, index: usize) Entry {
        std.debug.assert(index < self.len);
        const pos = entries_offset + (@as(usize, self.start) + index) * entry_size;
        return .{
            .code = stringSlice(readU32(pos), readU16(pos + 8)),
            .name = stringSlice(readU32(pos + 4), readU16(pos + 10)),
        };
    }

    pub fn lookup(self: Table, code: []const u8) ?[]const u8 {
        var lo: usize = 0;
        var hi: usize = self.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const pos = entries_offset + (@as(usize, self.start) + mid) * entry_size;
            const entry_code = stringSlice(readU32(pos), readU16(pos + 8));
            const ord = std.mem.order(u8, entry_code, code);
            if (ord == .eq) return stringSlice(readU32(pos + 4), readU16(pos + 10));
            if (ord == .lt) lo = mid + 1 else hi = mid;
        }
        return null;
    }
};

pub const LocaleData = struct {
    locale: []const u8,
    locale_pattern: []const u8,
    locale_separator: []const u8,
    languages_long: Table,
    languages_short: Table,
    languages_narrow: Table,
    regions_long: Table,
    regions_short: Table,
    regions_narrow: Table,
    scripts_long: Table,
    scripts_short: Table,
    scripts_narrow: Table,
    variants_long: Table,
    variants_short: Table,
    variants_narrow: Table,
    currencies_long: Table,
    currencies_short: Table,
    currencies_narrow: Table,
    calendars_long: Table,
    date_fields_long: Table,
    date_fields_short: Table,
    date_fields_narrow: Table,
};

pub const en_currencies_long = Table{ .start = readU32(16), .len = readU32(20) };
pub const en_regions_short = Table{ .start = readU32(24), .len = readU32(28) };
pub const language_aliases = Table{ .start = readU32(32), .len = readU32(36) };

inline fn readTable(off: usize) Table {
    return .{ .start = readU32(off), .len = readU32(off + 4) };
}

pub fn localeNameAt(index: usize) []const u8 {
    std.debug.assert(index < locales_len);
    const rec = header_size + index * locale_record_size;
    return stringSlice(readU32(rec), readU16(rec + 4));
}

pub fn localeAt(index: usize) LocaleData {
    std.debug.assert(index < locales_len);
    const rec = header_size + index * locale_record_size;
    return .{
        .locale = stringSlice(readU32(rec), readU16(rec + 4)),
        .locale_pattern = stringSlice(readU32(rec + 8), readU16(rec + 12)),
        .locale_separator = stringSlice(readU32(rec + 16), readU16(rec + 20)),
        .languages_long = readTable(rec + 24 + 0 * 8),
        .languages_short = readTable(rec + 24 + 1 * 8),
        .languages_narrow = readTable(rec + 24 + 2 * 8),
        .regions_long = readTable(rec + 24 + 3 * 8),
        .regions_short = readTable(rec + 24 + 4 * 8),
        .regions_narrow = readTable(rec + 24 + 5 * 8),
        .scripts_long = readTable(rec + 24 + 6 * 8),
        .scripts_short = readTable(rec + 24 + 7 * 8),
        .scripts_narrow = readTable(rec + 24 + 8 * 8),
        .variants_long = readTable(rec + 24 + 9 * 8),
        .variants_short = readTable(rec + 24 + 10 * 8),
        .variants_narrow = readTable(rec + 24 + 11 * 8),
        .currencies_long = readTable(rec + 24 + 12 * 8),
        .currencies_short = readTable(rec + 24 + 13 * 8),
        .currencies_narrow = readTable(rec + 24 + 14 * 8),
        .calendars_long = readTable(rec + 24 + 15 * 8),
        .date_fields_long = readTable(rec + 24 + 16 * 8),
        .date_fields_short = readTable(rec + 24 + 17 * 8),
        .date_fields_narrow = readTable(rec + 24 + 18 * 8),
    };
}
`;

process.stdout.write(wrapper);
process.stderr.write(`revision=${CLDR_REVISION} locales=${localeRecords.length} entries=${entries.length} bytes=${outBytes.length}\n`);
