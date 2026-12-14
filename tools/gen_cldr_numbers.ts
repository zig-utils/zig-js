// Generate src/cldr_numbers.zig: per-locale decimal/grouping separators (and
// currency-symbol placement) from a revision-pinned CLDR-JSON checkout.
import { fileExists, readText, run, utf8Bytes, writeHex } from "./lib/home";
const CLDR_REVISION = "a79b499916d486dca4b0f74fe423ea457705fdd9";
const CLDR_ROOT = process.argv[2];
const BIN_OUT = process.argv[3] || "src/cldr_numbers_data.bin";
if (!CLDR_ROOT) throw new Error("usage: gen_cldr_numbers.ts <cldr-json-checkout> [bin-out]");
const revision = run(["git", "-C", CLDR_ROOT, "rev-parse", "HEAD"]);
if (revision.exitCode !== 0 || revision.stdout.trim() !== CLDR_REVISION) {
  throw new Error(`CLDR checkout pin drift: expected ${CLDR_REVISION}, found ${revision.stdout.trim() || revision.stderr.trim()}`);
}
const BASE = CLDR_ROOT.replace(/\/$/, "") + "/cldr-json/cldr-numbers-full/main";

// Common languages used by the test corpus (region variants inherit symbols).
const LOCALES = [
  "en", "en-GB", "en-CA", "en-IN", "de", "de-CH", "fr", "fr-CA", "fr-CH", "es", "es-419",
  "it", "pt", "pt-BR", "nl", "ru", "ja", "ko", "zh", "zh-Hant", "ar",
  "hi", "th", "tr", "pl", "cs", "sv", "da", "fi", "nb", "hu",
  "ro", "el", "he", "id", "vi", "uk", "ca", "hr", "sk", "sl",
  "bg", "et", "lv", "lt", "fa", "sr", "is", "ga", "mt", "cy",
];

function zstr(s) {
  // Zig string literal with \xHH for non-ASCII bytes.
  const bytes = utf8Bytes(s);
  let out = '"';
  for (const b of bytes) {
    if (b === 0x22) out += '\\"';
    else if (b === 0x5c) out += "\\\\";
    else if (b >= 0x20 && b < 0x7f) out += String.fromCharCode(b);
    else out += "\\x" + b.toString(16).padStart(2, "0");
  }
  return out + '"';
}

function unquotePattern(pattern) {
  let result = "", quoted = false;
  for (let i = 0; i < pattern.length; i++) {
    if (pattern[i] !== "'") {
      result += pattern[i];
    } else if (pattern[i + 1] === "'") {
      result += "'";
      i++;
    } else {
      quoted = !quoted;
    }
  }
  if (quoted) throw new Error(`unterminated CLDR pattern quote: ${pattern}`);
  return result;
}

function boundaryCharacter(character) {
  return /\s/u.test(character) || character === "\u200e" || character === "\u200f" || character === "\u061c";
}

function splitPrefix(prefix) {
  let boundary = prefix.length;
  while (boundary > 0) {
    const previous = Array.from(prefix.slice(0, boundary)).pop();
    if (!boundaryCharacter(previous)) break;
    boundary -= previous.length;
  }
  return { affix: prefix.slice(0, boundary), literal: prefix.slice(boundary) };
}

function splitSuffix(suffix) {
  let boundary = 0;
  for (const character of suffix) {
    if (!boundaryCharacter(character)) break;
    boundary += character.length;
  }
  return { literal: suffix.slice(0, boundary), affix: suffix.slice(boundary) };
}

function symbolParts(symbol) {
  let start = 0, end = symbol.length;
  for (const character of symbol) {
    if (!boundaryCharacter(character)) break;
    start += character.length;
  }
  while (end > start) {
    const previous = Array.from(symbol.slice(start, end)).pop();
    if (!boundaryCharacter(previous)) break;
    end -= previous.length;
  }
  if (start === end) throw new Error(`number symbol has no semantic character: ${JSON.stringify(symbol)}`);
  return { prefix: symbol.slice(0, start), value: symbol.slice(start, end), suffix: symbol.slice(end) };
}

function rangePattern(sourcePattern) {
  const pattern = unquotePattern(sourcePattern);
  const startAt = pattern.indexOf("{0}");
  const endAt = pattern.indexOf("{1}");
  if (startAt < 0 || endAt < startAt || pattern.indexOf("{0}", startAt + 3) >= 0 || pattern.indexOf("{1}", endAt + 3) >= 0) {
    throw new Error(`range pattern must contain ordered {0} and {1}: ${sourcePattern}`);
  }
  const between = pattern.slice(startAt + 3, endAt);
  const characters = Array.from(between);
  const padded = `${characters.length > 0 && boundaryCharacter(characters[0]) ? "" : " "}${between}${characters.length > 0 && boundaryCharacter(characters[characters.length - 1]) ? "" : " "}`;
  return { leading: pattern.slice(0, startAt), between, padded, trailing: pattern.slice(endAt + 3) };
}

function compactRows(nums, sys) {
  const formats = nums[`decimalFormats-numberSystem-${sys}`] || nums["decimalFormats-numberSystem-latn"] || {};
  const result = [];
  for (const display of ["short", "long"]) {
    const patterns = formats[display]?.decimalFormat || {};
    for (const [key, sourcePattern] of Object.entries(patterns)) {
      const match = key.match(/^([0-9]+)-count-(.+)$/);
      if (!match || !/^10*$/.test(match[1])) throw new Error(`invalid compact pattern key ${key}`);
      const magnitude = match[1].length - 1;
      const pattern = unquotePattern(sourcePattern);
      const firstZero = pattern.indexOf("0");
      let zeros = 0, prefix = "", suffix = "", showNumber = firstZero >= 0;
      if (showNumber) {
        while (pattern[firstZero + zeros] === "0") zeros++;
        prefix = pattern.slice(0, firstZero);
        suffix = pattern.slice(firstZero + zeros);
      } else {
        suffix = pattern;
      }
      const prefixParts = splitPrefix(prefix);
      const suffixParts = splitSuffix(suffix);
      const hasAffix = prefixParts.affix.length > 0 || suffixParts.affix.length > 0;
      result.push({
        display,
        magnitude,
        category: match[2],
        exponent: showNumber && hasAffix ? magnitude - zeros + 1 : showNumber ? 0 : magnitude,
        prefix: prefixParts.affix,
        prefixLiteral: prefixParts.literal,
        suffixLiteral: suffixParts.literal,
        suffix: suffixParts.affix,
        showNumber,
      });
    }
  }
  result.sort((a, b) => a.display.localeCompare(b.display) || a.magnitude - b.magnitude || a.category.localeCompare(b.category));
  const groups = {};
  for (const row of result) (groups[`${row.display}:${row.magnitude}`] ||= []).push(row);
  for (const [key, group] of Object.entries(groups)) {
    const fallback = group.find((row) => row.category === "other");
    if (!fallback) throw new Error(`${key}: missing count-other compact fallback`);
    if (new Set(group.map((row) => row.exponent)).size !== 1) throw new Error(`${key}: plural categories disagree on compact exponent`);
    const fallbackPattern = JSON.stringify([
      fallback.exponent, fallback.prefix, fallback.prefixLiteral,
      fallback.suffixLiteral, fallback.suffix, fallback.showNumber,
    ]);
    for (const row of group) {
      const pattern = JSON.stringify([
        row.exponent, row.prefix, row.prefixLiteral,
        row.suffixLiteral, row.suffix, row.showNumber,
      ]);
      row.distinct = row.category === "other" || pattern !== fallbackPattern;
    }
    const pluralSensitive = group.some((row) => row.category !== "other" && row.distinct);
    for (const row of group) row.pluralSensitive = pluralSensitive;
  }
  return result.filter((row) => row.distinct);
}

function currencyPattern(sourcePattern) {
  const pattern = unquotePattern(sourcePattern);
  const numberAt = pattern.indexOf("{0}");
  const currencyAt = pattern.indexOf("{1}");
  if (numberAt < 0 || currencyAt < 0 || pattern.indexOf("{0}", numberAt + 3) >= 0 || pattern.indexOf("{1}", currencyAt + 3) >= 0) {
    throw new Error(`currency unit pattern must contain exactly one {0} and {1}: ${sourcePattern}`);
  }
  const numberFirst = numberAt < currencyAt;
  const firstAt = numberFirst ? numberAt : currencyAt;
  const secondAt = numberFirst ? currencyAt : numberAt;
  const leading = pattern.slice(0, firstAt);
  const between = pattern.slice(firstAt + 3, secondAt);
  const trailing = pattern.slice(secondAt + 3);
  const beforeName = splitSuffix(numberFirst ? between : leading);
  const afterName = splitPrefix(numberFirst ? trailing : between);
  return {
    numberFirst,
    leading: numberFirst ? leading : beforeName.literal,
    between: numberFirst ? beforeName.literal : afterName.literal,
    trailing: numberFirst ? afterName.literal : trailing,
    namePrefix: beforeName.affix,
    nameSuffix: afterName.affix,
  };
}

function currencyRows(currencies, nums, sys) {
  const names = [];
  for (const code of Object.keys(currencies).sort()) {
    const entry = currencies[code];
    if (entry.displayName == null) continue;
    const fallback = entry["displayName-count-other"] || entry.displayName;
    names.push({ code, category: "other", name: fallback });
    for (const [key, name] of Object.entries(entry)) {
      const match = key.match(/^displayName-count-(.+)$/);
      if (match && match[1] !== "other" && name !== fallback) names.push({ code, category: match[1], name });
    }
  }
  names.sort((a, b) => a.code < b.code ? -1 : a.code > b.code ? 1 : a.category < b.category ? -1 : a.category > b.category ? 1 : 0);

  const formats = nums[`currencyFormats-numberSystem-${sys}`] || nums["currencyFormats-numberSystem-latn"] || {};
  const patterns = [];
  for (const [key, sourcePattern] of Object.entries(formats)) {
    const match = key.match(/^unitPattern-count-(.+)$/);
    if (match) patterns.push({ category: match[1], ...currencyPattern(sourcePattern) });
  }
  if (!patterns.some((row) => row.category === "other")) patterns.push({ category: "other", ...currencyPattern("{0} {1}") });
  const fallback = patterns.find((row) => row.category === "other");
  const fallbackPattern = JSON.stringify([fallback.numberFirst, fallback.leading, fallback.between, fallback.trailing, fallback.namePrefix, fallback.nameSuffix]);
  const distinctPatterns = patterns.filter((row) => row.category === "other" || JSON.stringify([row.numberFirst, row.leading, row.between, row.trailing, row.namePrefix, row.nameSuffix]) !== fallbackPattern);
  distinctPatterns.sort((a, b) => a.category.localeCompare(b.category));
  return { names, patterns: distinctPatterns };
}

const numberFilesResult = run(["git", "-C", CLDR_ROOT, "ls-files", "cldr-json/cldr-numbers-full/main/*/numbers.json"]);
if (numberFilesResult.exitCode !== 0) throw new Error(`cannot inventory CLDR number data: ${numberFilesResult.stderr.trim()}`);
const numberFiles = numberFilesResult.stdout.trim().split("\n").filter(Boolean);
if (!numberFiles.length) throw new Error("CLDR number-data inventory is empty");

const defaultSystemRows = [];
const symbolRows = [];
const rangeRows = [];
for (const relativePath of numberFiles) {
  const loc = relativePath.split("/").slice(-2, -1)[0];
  const j = JSON.parse(readText(`${CLDR_ROOT.replace(/\/$/, "")}/${relativePath}`));
  const nums = j.main[loc].numbers;
  defaultSystemRows.push({ loc, system: nums.defaultNumberingSystem || "latn" });
  const latn = nums["symbols-numberSystem-latn"];
  for (const [key, sym] of Object.entries(nums)) {
    if (!key.startsWith("symbols-numberSystem-")) continue;
    const system = key.slice("symbols-numberSystem-".length);
    symbolRows.push({
      loc,
      system,
      decimal: sym.decimal || ".",
      group: sym.group || ",",
      percent: symbolParts(sym.percentSign || "%"),
      plus: symbolParts(sym.plusSign || "+"),
      minus: symbolParts(sym.minusSign || "-"),
      nan: sym.nan || "NaN",
      infinity: sym.infinity || "∞",
      differsFromLatn: latn != null && (sym.decimal !== latn.decimal || sym.group !== latn.group),
    });
  }
  for (const [key, patterns] of Object.entries(nums)) {
    if (!key.startsWith("miscPatterns-numberSystem-")) continue;
    const system = key.slice("miscPatterns-numberSystem-".length);
    const symbols = nums[`symbols-numberSystem-${system}`] || latn || {};
    rangeRows.push({
      loc,
      system,
      range: rangePattern(patterns.range || "{0}–{1}"),
      approximately: symbolParts(symbols.approximatelySign || "~"),
    });
  }
}
const byteOrder = (a, b) => a < b ? -1 : a > b ? 1 : 0;
defaultSystemRows.sort((a, b) => byteOrder(a.loc, b.loc));
symbolRows.sort((a, b) => byteOrder(a.loc, b.loc) || byteOrder(a.system, b.system));
rangeRows.sort((a, b) => byteOrder(a.loc, b.loc) || byteOrder(a.system, b.system));

// CLDR carries locale-independent punctuation for Arabic digit systems in many
// locales, while the other alternate systems inherit their locale's punctuation.
// Derive that distinction from the pinned data: a portable row needs multiple
// witnesses and must differ from the same locale's latn symbols in every one.
const portableSystemRows = [];
for (const system of Array.from(new Set(symbolRows.map((row) => row.system))).sort(byteOrder)) {
  if (system === "latn") continue;
  const candidates = symbolRows.filter((row) => row.system === system);
  if (candidates.length < 2 || !candidates.every((row) => row.differsFromLatn)) continue;
  const counts = new Map();
  for (const row of candidates) {
    const key = JSON.stringify([row.decimal, row.group, row.percent, row.plus, row.minus]);
    const found = counts.get(key);
    if (found) found.count++;
    else counts.set(key, { count: 1, row });
  }
  const selected = Array.from(counts.values()).sort((a, b) => b.count - a.count || byteOrder(JSON.stringify(a.row), JSON.stringify(b.row)))[0].row;
  portableSystemRows.push(selected);
}

const rows = [];
for (const loc of LOCALES) {
  const path = `${BASE}/${loc}/numbers.json`;
  if (!fileExists(path)) {
    process.stderr.write(`skip ${loc}: inherited locale has no dedicated numbers.json\n`);
    continue;
  }
  const j = JSON.parse(readText(path));
  const nums = j.main[loc].numbers;
  const currencies = JSON.parse(readText(`${BASE}/${loc}/currencies.json`)).main[loc].numbers.currencies;
  const sys = nums.defaultNumberingSystem || "latn";
  const sym = nums[`symbols-numberSystem-${sys}`] || nums["symbols-numberSystem-latn"];
  if (!sym) throw new Error(`${loc}: missing number symbols for ${sys} and latn`);
  const curFmts = nums[`currencyFormats-numberSystem-${sys}`] || nums["currencyFormats-numberSystem-latn"] || {};
  const curFmt = curFmts.standard || "¤#,##0.00";
  // Symbol placement: does ¤ come before the number?
  const symBefore = curFmt.indexOf("¤") < curFmt.indexOf("#");
  // Accounting negatives: some locales wrap in parentheses (en "(¤#,##0.00)"),
  // others just use the minus sign (de "-#,##0.00 ¤").
  const acctFmt = curFmts.accounting || "";
  const acctParens = acctFmt.includes("(");
  const compact = compactRows(nums, sys);
  if (!compact.length) throw new Error(`${loc}: missing compact number patterns`);
  const currency = currencyRows(currencies, nums, sys);
  if (!currency.names.length) throw new Error(`${loc}: missing currency display names`);
  rows.push({
    loc,
    decimal: sym.decimal, group: sym.group,
    percent: symbolParts(sym.percentSign || "%"),
    plus: symbolParts(sym.plusSign || "+"),
    minus: symbolParts(sym.minusSign || "-"),
    nan: sym.nan || "NaN", infinity: sym.infinity || "∞",
    symBefore, acctParens, compact, currency,
  });
  process.stderr.write(`ok ${loc}\n`);
}
// Region→script aliases the simple "xx-YY"→"xx" fallback can't derive
// (Traditional Chinese regions inherit from zh-Hant, not zh).
const ALIASES = { "zh-TW": "zh-Hant", "zh-HK": "zh-Hant", "zh-MO": "zh-Hant" };
for (const [alias, src] of Object.entries(ALIASES)) {
  const base = rows.find((r) => r.loc === src);
  if (base && !rows.find((r) => r.loc === alias)) rows.push({ ...base, loc: alias });
}
rows.sort((a, b) => (a.loc < b.loc ? -1 : 1));
const currencyGroups = [];
const currencyGroupByData = new Map();
for (const row of rows) {
  const key = JSON.stringify(row.currency);
  let index = currencyGroupByData.get(key);
  if (index === undefined) {
    index = currencyGroups.length;
    currencyGroupByData.set(key, index);
    currencyGroups.push(row.currency);
  }
  row.currencyGroup = index;
}


// Pack all tables into the zero-relocation ZJSCN001 binary blob and emit the
// thin Zig wrapper to stdout.
type StrRef = { off: number; len: number };
type SliceRef = { start: number; len: number };

const stringBytes: number[] = [];
const stringMap = new Map<string, StrRef>();
function internString(s: string): StrRef {
  if (s.length === 0) return { off: 0, len: 0 };
  const existing = stringMap.get(s);
  if (existing) return existing;
  const encoded = utf8Bytes(s);
  if (encoded.length > 0xffff) throw new Error(`cldr_numbers string too long: ${encoded.length}`);
  const ref = { off: stringBytes.length, len: encoded.length };
  for (const b of encoded) stringBytes.push(b);
  stringMap.set(s, ref);
  return ref;
}

const symbolPool: StrRef[][] = [];
const symbolMap = new Map<string, number>();
function internSymbol(s: any): number {
  const fields = [
    s.decimal, s.group, s.percent.prefix, s.percent.value, s.percent.suffix,
    s.plus.prefix, s.plus.value, s.plus.suffix, s.minus.prefix, s.minus.value,
    s.minus.suffix, s.nan, s.infinity,
  ].map(internString);
  const key = fields.map((r) => `${r.off}:${r.len}`).join(",");
  const existing = symbolMap.get(key);
  if (existing !== undefined) return existing;
  const idx = symbolPool.length;
  symbolPool.push(fields);
  symbolMap.set(key, idx);
  return idx;
}

const rangePool: StrRef[][] = [];
const rangeMap = new Map<string, number>();
function internRange(r: any): number {
  const fields = [
    r.range.leading, r.range.between, r.range.padded, r.range.trailing,
    r.approximately.prefix, r.approximately.value, r.approximately.suffix,
  ].map(internString);
  const key = fields.map((f) => `${f.off}:${f.len}`).join(",");
  const existing = rangeMap.get(key);
  if (existing !== undefined) return existing;
  const idx = rangePool.length;
  rangePool.push(fields);
  rangeMap.set(key, idx);
  return idx;
}

type PackedCompactRow = {
  category: StrRef; prefix: StrRef; prefix_literal: StrRef; suffix_literal: StrRef; suffix: StrRef;
  magnitude: number; exponent: number; flags: number;
};
const compactRowsPool: PackedCompactRow[] = [];
const compactRowsMap = new Map<string, SliceRef>();
function internCompactRows(list: any[]): SliceRef {
  if (list.length === 0) return { start: 0, len: 0 };
  const packed: PackedCompactRow[] = list.map((p) => ({
    category: internString(p.category),
    prefix: internString(p.prefix),
    prefix_literal: internString(p.prefixLiteral),
    suffix_literal: internString(p.suffixLiteral),
    suffix: internString(p.suffix),
    magnitude: p.magnitude,
    exponent: p.exponent,
    flags: (p.showNumber ? 1 : 0) | (p.pluralSensitive ? 2 : 0),
  }));
  const key = packed.map((p) =>
    `${p.category.off}:${p.category.len}:${p.prefix.off}:${p.prefix.len}:${p.prefix_literal.off}:${p.prefix_literal.len}:${p.suffix_literal.off}:${p.suffix_literal.len}:${p.suffix.off}:${p.suffix.len}:${p.magnitude}:${p.exponent}:${p.flags}`
  ).join("|");
  const existing = compactRowsMap.get(key);
  if (existing) return existing;
  const ref = { start: compactRowsPool.length, len: packed.length };
  for (const p of packed) compactRowsPool.push(p);
  compactRowsMap.set(key, ref);
  return ref;
}

type PackedCurrencyName = { code: StrRef; category: StrRef; name: StrRef };
const currencyNamesPool: PackedCurrencyName[] = [];
const currencyNamesMap = new Map<string, SliceRef>();
function internCurrencyNames(list: any[]): SliceRef {
  if (list.length === 0) return { start: 0, len: 0 };
  const packed: PackedCurrencyName[] = list.map((n) => ({
    code: internString(n.code),
    category: internString(n.category),
    name: internString(n.name),
  }));
  const key = packed.map((n) => `${n.code.off}:${n.code.len}:${n.category.off}:${n.category.len}:${n.name.off}:${n.name.len}`).join("|");
  const existing = currencyNamesMap.get(key);
  if (existing) return existing;
  const ref = { start: currencyNamesPool.length, len: packed.length };
  for (const n of packed) currencyNamesPool.push(n);
  currencyNamesMap.set(key, ref);
  return ref;
}

type PackedCurrencyPattern = {
  category: StrRef; leading: StrRef; between: StrRef; trailing: StrRef; namePrefix: StrRef; nameSuffix: StrRef; numberFirst: number;
};
const currencyPatternsPool: PackedCurrencyPattern[] = [];
const currencyPatternsMap = new Map<string, SliceRef>();
function internCurrencyPatterns(list: any[]): SliceRef {
  if (list.length === 0) return { start: 0, len: 0 };
  const packed: PackedCurrencyPattern[] = list.map((p) => ({
    category: internString(p.category),
    leading: internString(p.leading),
    between: internString(p.between),
    trailing: internString(p.trailing),
    namePrefix: internString(p.namePrefix),
    nameSuffix: internString(p.nameSuffix),
    numberFirst: p.numberFirst ? 1 : 0,
  }));
  const key = packed.map((p) =>
    `${p.category.off}:${p.category.len}:${p.leading.off}:${p.leading.len}:${p.between.off}:${p.between.len}:${p.trailing.off}:${p.trailing.len}:${p.namePrefix.off}:${p.namePrefix.len}:${p.nameSuffix.off}:${p.nameSuffix.len}:${p.numberFirst}`
  ).join("|");
  const existing = currencyPatternsMap.get(key);
  if (existing) return existing;
  const ref = { start: currencyPatternsPool.length, len: packed.length };
  for (const p of packed) currencyPatternsPool.push(p);
  currencyPatternsMap.set(key, ref);
  return ref;
}

const localeSyms = rows.map((r) => ({
  loc: internString(r.loc),
  symIdx: internSymbol(r),
  flags: (r.symBefore ? 1 : 0) | (r.acctParens ? 2 : 0),
}));
const compactLocales = rows.map((r) => ({
  loc: internString(r.loc),
  short: internCompactRows(r.compact.filter((e) => e.display === "short")),
  long: internCompactRows(r.compact.filter((e) => e.display === "long")),
}));
const currencyGroupRefs = currencyGroups.map((g) => ({
  names: internCurrencyNames(g.names),
  patterns: internCurrencyPatterns(g.patterns),
}));
const currencyLocales = rows.map((r) => ({
  loc: internString(r.loc),
  names: currencyGroupRefs[r.currencyGroup].names,
  patterns: currencyGroupRefs[r.currencyGroup].patterns,
}));
const packedDefaultSystems = defaultSystemRows.map((r) => ({
  loc: internString(r.loc),
  system: internString(r.system),
}));
const packedNumberSymbols = symbolRows.map((r) => ({
  loc: internString(r.loc),
  system: internString(r.system),
  symIdx: internSymbol(r),
}));
const packedPortableSystems = portableSystemRows.map((r) => ({
  system: internString(r.system),
  symIdx: internSymbol(r),
}));
const packedRangeRows = rangeRows.map((r) => ({
  loc: internString(r.loc),
  system: internString(r.system),
  rangeIdx: internRange(r),
}));

const HEADER_SIZE = 64;
const stringsOffset = HEADER_SIZE +
  symbolPool.length * 78 +
  rangePool.length * 42 +
  localeSyms.length * 12 +
  compactRowsPool.length * 34 +
  compactLocales.length * 22 +
  currencyNamesPool.length * 18 +
  currencyPatternsPool.length * 38 +
  currencyLocales.length * 22 +
  packedDefaultSystems.length * 12 +
  packedNumberSymbols.length * 16 +
  packedPortableSystems.length * 10 +
  packedRangeRows.length * 16;

const outBytes: number[] = [];
const pushU16 = (v: number) => outBytes.push(v & 0xff, (v >>> 8) & 0xff);
const pushU32 = (v: number) => outBytes.push(v & 0xff, (v >>> 8) & 0xff, (v >>> 16) & 0xff, (v >>> 24) & 0xff);
const pushStrRef = (r: StrRef) => { pushU32(r.off); pushU16(r.len); };

for (const b of utf8Bytes("ZJSCN001")) outBytes.push(b);
pushU32(symbolPool.length);
pushU32(rangePool.length);
pushU32(localeSyms.length);
pushU32(compactRowsPool.length);
pushU32(compactLocales.length);
pushU32(currencyNamesPool.length);
pushU32(currencyPatternsPool.length);
pushU32(currencyLocales.length);
pushU32(packedDefaultSystems.length);
pushU32(packedNumberSymbols.length);
pushU32(packedPortableSystems.length);
pushU32(packedRangeRows.length);
pushU32(stringsOffset);
pushU32(stringBytes.length);

for (const sym of symbolPool) for (const sr of sym) pushStrRef(sr);
for (const rp of rangePool) for (const sr of rp) pushStrRef(sr);
for (const ls of localeSyms) { pushStrRef(ls.loc); pushU32(ls.symIdx); outBytes.push(ls.flags, 0); }
for (const cr of compactRowsPool) {
  pushStrRef(cr.category); pushStrRef(cr.prefix); pushStrRef(cr.prefix_literal);
  pushStrRef(cr.suffix_literal); pushStrRef(cr.suffix);
  outBytes.push(cr.magnitude, cr.exponent, cr.flags, 0);
}
for (const cl of compactLocales) {
  pushStrRef(cl.loc); pushU32(cl.short.start); pushU32(cl.short.len); pushU32(cl.long.start); pushU32(cl.long.len);
}
for (const cn of currencyNamesPool) { pushStrRef(cn.code); pushStrRef(cn.category); pushStrRef(cn.name); }
for (const cp of currencyPatternsPool) {
  pushStrRef(cp.category); pushStrRef(cp.leading); pushStrRef(cp.between);
  pushStrRef(cp.trailing); pushStrRef(cp.namePrefix); pushStrRef(cp.nameSuffix);
  outBytes.push(cp.numberFirst, 0);
}
for (const cl of currencyLocales) {
  pushStrRef(cl.loc); pushU32(cl.names.start); pushU32(cl.names.len); pushU32(cl.patterns.start); pushU32(cl.patterns.len);
}
for (const ds of packedDefaultSystems) { pushStrRef(ds.loc); pushStrRef(ds.system); }
for (const ns of packedNumberSymbols) { pushStrRef(ns.loc); pushStrRef(ns.system); pushU32(ns.symIdx); }
for (const ps of packedPortableSystems) { pushStrRef(ps.system); pushU32(ps.symIdx); }
for (const rr of packedRangeRows) { pushStrRef(rr.loc); pushStrRef(rr.system); pushU32(rr.rangeIdx); }
for (const b of stringBytes) outBytes.push(b);

const hexChars: string[] = [];
for (const b of outBytes) hexChars.push(b.toString(16).padStart(2, "0"));
writeHex(BIN_OUT, hexChars.join(""));

process.stdout.write('// GENERATED by tools/gen_cldr_numbers.ts from CLDR-JSON — do not edit.\n// Data tables live in the zero-relocation little-endian binary blob\n// `src/cldr_numbers_data.bin` loaded via `@embedFile`.\nconst std = @import("std");\n\npub const NumSym = struct {\n    decimal: []const u8,\n    group: []const u8,\n    percent_prefix: []const u8,\n    percent: []const u8,\n    percent_suffix: []const u8,\n    plus_prefix: []const u8,\n    plus: []const u8,\n    plus_suffix: []const u8,\n    minus_prefix: []const u8,\n    minus: []const u8,\n    minus_suffix: []const u8,\n    nan: []const u8,\n    infinity: []const u8,\n    symbol_before: bool,\n    /// Whether the locale\'s accounting currency format wraps negatives in\n    /// parentheses ("(¤#,##0.00)") rather than using a minus sign.\n    accounting_parens: bool,\n};\n\npub const RangePattern = struct {\n    leading: []const u8,\n    between: []const u8,\n    padded_between: []const u8,\n    trailing: []const u8,\n    approximately_prefix_literal: []const u8,\n    approximately: []const u8,\n    approximately_suffix_literal: []const u8,\n};\n\npub const CompactPattern = struct {\n    exponent: u8 = 0,\n    prefix: []const u8 = "",\n    prefix_literal: []const u8 = "",\n    suffix_literal: []const u8 = "",\n    suffix: []const u8 = "",\n    show_number: bool = true,\n    plural_sensitive: bool = false,\n};\n\npub const CurrencyDisplay = struct {\n    name: []const u8,\n    plural_sensitive: bool,\n    name_prefix: []const u8,\n    name_suffix: []const u8,\n    number_first: bool,\n    leading_literal: []const u8,\n    between_literal: []const u8,\n    trailing_literal: []const u8,\n};\n\nconst CurrencyNameMatch = struct { name: []const u8, plural_sensitive: bool };\nconst CurrencyPatternRow = struct {\n    category: []const u8,\n    number_first: bool,\n    leading_literal: []const u8,\n    between_literal: []const u8,\n    trailing_literal: []const u8,\n    name_prefix: []const u8,\n    name_suffix: []const u8,\n};\n\nconst SymbolData = struct {\n    decimal: []const u8,\n    group: []const u8,\n    percent_prefix: []const u8,\n    percent: []const u8,\n    percent_suffix: []const u8,\n    plus_prefix: []const u8,\n    plus: []const u8,\n    plus_suffix: []const u8,\n    minus_prefix: []const u8,\n    minus: []const u8,\n    minus_suffix: []const u8,\n    nan: []const u8,\n    infinity: []const u8,\n};\n\nconst SliceRange = struct { start: u32, len: u32 };\nconst CompactLocale = struct { short: SliceRange, long: SliceRange };\nconst CurrencyLocale = struct { names: SliceRange, patterns: SliceRange };\n\nconst blob = @embedFile("cldr_numbers_data.bin");\nconst header_size: usize = 64;\n\ncomptime {\n    if (blob.len < header_size or !std.mem.eql(u8, blob[0..8], "ZJSCN001")) {\n        @compileError("invalid cldr_numbers_data.bin header");\n    }\n    const expected_strings_off = range_rows_off + range_row_count * 16;\n    if (strings_offset != expected_strings_off or strings_offset + strings_len != blob.len) {\n        @compileError("corrupt cldr_numbers_data.bin section bounds");\n    }\n}\n\ninline fn readU16(off: usize) u16 {\n    return std.mem.readInt(u16, blob[off..][0..2], .little);\n}\n\ninline fn readU32(off: usize) u32 {\n    return std.mem.readInt(u32, blob[off..][0..4], .little);\n}\n\nconst symbol_count: usize = readU32(8);\nconst range_pattern_count: usize = readU32(12);\nconst locale_sym_count: usize = readU32(16);\nconst compact_row_count: usize = readU32(20);\nconst compact_locale_count: usize = readU32(24);\nconst currency_name_count: usize = readU32(28);\nconst currency_pattern_count: usize = readU32(32);\nconst currency_locale_count: usize = readU32(36);\nconst default_system_count: usize = readU32(40);\nconst number_symbol_count: usize = readU32(44);\nconst portable_system_count: usize = readU32(48);\nconst range_row_count: usize = readU32(52);\nconst strings_offset: usize = readU32(56);\nconst strings_len: usize = readU32(60);\n\nconst symbols_off: usize = header_size;\nconst ranges_off: usize = symbols_off + symbol_count * 78;\nconst locale_syms_off: usize = ranges_off + range_pattern_count * 42;\nconst compact_rows_off: usize = locale_syms_off + locale_sym_count * 12;\nconst compact_locales_off: usize = compact_rows_off + compact_row_count * 34;\nconst currency_names_off: usize = compact_locales_off + compact_locale_count * 22;\nconst currency_patterns_off: usize = currency_names_off + currency_name_count * 18;\nconst currency_locales_off: usize = currency_patterns_off + currency_pattern_count * 38;\nconst default_systems_off: usize = currency_locales_off + currency_locale_count * 22;\nconst number_symbols_off: usize = default_systems_off + default_system_count * 12;\nconst portable_systems_off: usize = number_symbols_off + number_symbol_count * 16;\nconst range_rows_off: usize = portable_systems_off + portable_system_count * 10;\n\ninline fn readStr(off: usize) []const u8 {\n    const s_off = readU32(off);\n    const s_len = readU16(off + 4);\n    return blob[strings_offset + s_off ..][0..s_len];\n}\n\nfn readSymbolData(idx: u32) SymbolData {\n    const base = symbols_off + @as(usize, idx) * 78;\n    return .{\n        .decimal = readStr(base + 0 * 6),\n        .group = readStr(base + 1 * 6),\n        .percent_prefix = readStr(base + 2 * 6),\n        .percent = readStr(base + 3 * 6),\n        .percent_suffix = readStr(base + 4 * 6),\n        .plus_prefix = readStr(base + 5 * 6),\n        .plus = readStr(base + 6 * 6),\n        .plus_suffix = readStr(base + 7 * 6),\n        .minus_prefix = readStr(base + 8 * 6),\n        .minus = readStr(base + 9 * 6),\n        .minus_suffix = readStr(base + 10 * 6),\n        .nan = readStr(base + 11 * 6),\n        .infinity = readStr(base + 12 * 6),\n    };\n}\n\nfn readRangePattern(idx: u32) RangePattern {\n    const base = ranges_off + @as(usize, idx) * 42;\n    return .{\n        .leading = readStr(base + 0 * 6),\n        .between = readStr(base + 1 * 6),\n        .padded_between = readStr(base + 2 * 6),\n        .trailing = readStr(base + 3 * 6),\n        .approximately_prefix_literal = readStr(base + 4 * 6),\n        .approximately = readStr(base + 5 * 6),\n        .approximately_suffix_literal = readStr(base + 6 * 6),\n    };\n}\n\nconst default_sym = NumSym{ .decimal = ".", .group = ",", .percent_prefix = "", .percent = "%", .percent_suffix = "", .plus_prefix = "", .plus = "+", .plus_suffix = "", .minus_prefix = "", .minus = "-", .minus_suffix = "", .nan = "NaN", .infinity = "\\xe2\\x88\\x9e", .symbol_before = true, .accounting_parens = true };\nconst default_range = RangePattern{ .leading = "", .between = "\\xe2\\x80\\x93", .padded_between = " \\xe2\\x80\\x93 ", .trailing = "", .approximately_prefix_literal = "", .approximately = "~", .approximately_suffix_literal = "" };\n\nfn localeSymbols(locale: []const u8) ?NumSym {\n    var lo: usize = 0;\n    var hi: usize = locale_sym_count;\n    while (lo < hi) {\n        const mid = lo + (hi - lo) / 2;\n        const pos = locale_syms_off + mid * 12;\n        switch (std.mem.order(u8, readStr(pos), locale)) {\n            .lt => lo = mid + 1,\n            .gt => hi = mid,\n            .eq => {\n                const sym = readSymbolData(readU32(pos + 6));\n                const flags = blob[pos + 10];\n                return .{\n                    .decimal = sym.decimal,\n                    .group = sym.group,\n                    .percent_prefix = sym.percent_prefix,\n                    .percent = sym.percent,\n                    .percent_suffix = sym.percent_suffix,\n                    .plus_prefix = sym.plus_prefix,\n                    .plus = sym.plus,\n                    .plus_suffix = sym.plus_suffix,\n                    .minus_prefix = sym.minus_prefix,\n                    .minus = sym.minus,\n                    .minus_suffix = sym.minus_suffix,\n                    .nan = sym.nan,\n                    .infinity = sym.infinity,\n                    .symbol_before = (flags & 1) != 0,\n                    .accounting_parens = (flags & 2) != 0,\n                };\n            },\n        }\n    }\n    return null;\n}\n\nfn baseLocale(locale: []const u8) []const u8 {\n    return if (std.mem.indexOf(u8, locale, "-u-")) |index| locale[0..index] else locale;\n}\n\n/// Look up a locale\'s number symbols, falling back from "xx-YY" to "xx", then\n/// to the en-style default.\npub fn lookup(locale: []const u8) NumSym {\n    var probe = baseLocale(locale);\n    while (true) {\n        if (localeSymbols(probe)) |symbols| return symbols;\n        if (std.mem.lastIndexOfScalar(u8, probe, \'-\')) |i| {\n            probe = probe[0..i];\n        } else break;\n    }\n    return default_sym;\n}\n\nfn defaultSystemExact(locale: []const u8) ?[]const u8 {\n    var lo: usize = 0;\n    var hi: usize = default_system_count;\n    while (lo < hi) {\n        const mid = lo + (hi - lo) / 2;\n        const pos = default_systems_off + mid * 12;\n        switch (std.mem.order(u8, readStr(pos), locale)) {\n            .lt => lo = mid + 1,\n            .gt => hi = mid,\n            .eq => return readStr(pos + 6),\n        }\n    }\n    return null;\n}\n\n/// Resolve CLDR\'s default numbering system with locale-parent fallback.\npub fn defaultNumberingSystem(locale: []const u8) []const u8 {\n    var probe = baseLocale(locale);\n    while (true) {\n        if (defaultSystemExact(probe)) |system| return system;\n        if (std.mem.lastIndexOfScalar(u8, probe, \'-\')) |i| probe = probe[0..i] else break;\n    }\n    return "latn";\n}\n\nfn numberSymbolsExact(locale: []const u8, system: []const u8) ?SymbolData {\n    var lo: usize = 0;\n    var hi: usize = number_symbol_count;\n    while (lo < hi) {\n        const mid = lo + (hi - lo) / 2;\n        const pos = number_symbols_off + mid * 16;\n        const locale_order = std.mem.order(u8, readStr(pos), locale);\n        const order = if (locale_order == .eq) std.mem.order(u8, readStr(pos + 6), system) else locale_order;\n        switch (order) {\n            .lt => lo = mid + 1,\n            .gt => hi = mid,\n            .eq => return readSymbolData(readU32(pos + 12)),\n        }\n    }\n    return null;\n}\n\nfn rangeExact(locale: []const u8, system: []const u8) ?RangePattern {\n    var lo: usize = 0;\n    var hi: usize = range_row_count;\n    while (lo < hi) {\n        const mid = lo + (hi - lo) / 2;\n        const pos = range_rows_off + mid * 16;\n        const locale_order = std.mem.order(u8, readStr(pos), locale);\n        const order = if (locale_order == .eq) std.mem.order(u8, readStr(pos + 6), system) else locale_order;\n        switch (order) {\n            .lt => lo = mid + 1,\n            .gt => hi = mid,\n            .eq => return readRangePattern(readU32(pos + 12)),\n        }\n    }\n    return null;\n}\n\nfn portableSymbols(system: []const u8) ?SymbolData {\n    var lo: usize = 0;\n    var hi: usize = portable_system_count;\n    while (lo < hi) {\n        const mid = lo + (hi - lo) / 2;\n        const pos = portable_systems_off + mid * 10;\n        switch (std.mem.order(u8, readStr(pos), system)) {\n            .lt => lo = mid + 1,\n            .gt => hi = mid,\n            .eq => return readSymbolData(readU32(pos + 6)),\n        }\n    }\n    return null;\n}\n\nfn applySymbols(base: NumSym, symbols: SymbolData, preserve_words: bool) NumSym {\n    var result = base;\n    result.decimal = symbols.decimal;\n    result.group = symbols.group;\n    result.percent_prefix = symbols.percent_prefix;\n    result.percent = symbols.percent;\n    result.percent_suffix = symbols.percent_suffix;\n    result.plus_prefix = symbols.plus_prefix;\n    result.plus = symbols.plus;\n    result.plus_suffix = symbols.plus_suffix;\n    result.minus_prefix = symbols.minus_prefix;\n    result.minus = symbols.minus;\n    result.minus_suffix = symbols.minus_suffix;\n    if (!preserve_words) {\n        result.nan = symbols.nan;\n        result.infinity = symbols.infinity;\n    }\n    return result;\n}\n\n/// Pair a locale with its resolved numbering system. Exact locale/system CLDR\n/// rows win; Arabic systems then use their generated cross-locale punctuation,\n/// while other systems retain the locale\'s punctuation and change only digits.\npub fn lookupFor(locale: []const u8, system: []const u8) NumSym {\n    const base = lookup(locale);\n    const exact_locale = baseLocale(locale);\n    var probe = exact_locale;\n    while (true) {\n        if (numberSymbolsExact(probe, system)) |symbols| return applySymbols(base, symbols, !std.mem.eql(u8, probe, exact_locale));\n        if (std.mem.lastIndexOfScalar(u8, probe, \'-\')) |i| probe = probe[0..i] else break;\n    }\n    if (portableSymbols(system)) |symbols| return applySymbols(base, symbols, true);\n    return base;\n}\n\n/// Resolve the locale/system interval and approximation patterns. A requested\n/// system without dedicated misc patterns inherits the locale\'s default/latn\n/// pattern rather than borrowing interval syntax from another language.\npub fn numberRange(locale: []const u8, system: []const u8) RangePattern {\n    var probe = baseLocale(locale);\n    while (true) {\n        if (rangeExact(probe, system)) |pattern| return pattern;\n        const default_system = defaultSystemExact(probe) orelse "latn";\n        if (!std.mem.eql(u8, default_system, system)) if (rangeExact(probe, default_system)) |pattern| return pattern;\n        if (!std.mem.eql(u8, system, "latn") and !std.mem.eql(u8, default_system, "latn")) if (rangeExact(probe, "latn")) |pattern| return pattern;\n        if (std.mem.lastIndexOfScalar(u8, probe, \'-\')) |i| probe = probe[0..i] else break;\n    }\n    return default_range;\n}\n\nfn compactLocale(locale: []const u8) ?CompactLocale {\n    var lo: usize = 0;\n    var hi: usize = compact_locale_count;\n    while (lo < hi) {\n        const mid = lo + (hi - lo) / 2;\n        const pos = compact_locales_off + mid * 22;\n        switch (std.mem.order(u8, readStr(pos), locale)) {\n            .lt => lo = mid + 1,\n            .gt => hi = mid,\n            .eq => return .{\n                .short = .{ .start = readU32(pos + 6), .len = readU32(pos + 10) },\n                .long = .{ .start = readU32(pos + 14), .len = readU32(pos + 18) },\n            },\n        }\n    }\n    return null;\n}\n\nfn readCompactPattern(pos: usize) CompactPattern {\n    const flags = blob[pos + 32];\n    return .{\n        .exponent = blob[pos + 31],\n        .prefix = readStr(pos + 6),\n        .prefix_literal = readStr(pos + 12),\n        .suffix_literal = readStr(pos + 18),\n        .suffix = readStr(pos + 24),\n        .show_number = (flags & 1) != 0,\n        .plural_sensitive = (flags & 2) != 0,\n    };\n}\n\nfn compactIn(rows: SliceRange, magnitude: usize, category: []const u8, exact_one: bool) CompactPattern {\n    if (rows.len == 0) return .{};\n    const base: usize = rows.start;\n    const first_mag = blob[compact_rows_off + base * 34 + 30];\n    if (magnitude < @as(usize, first_mag)) return .{};\n    var lo: usize = 0;\n    var hi: usize = rows.len;\n    while (lo < hi) {\n        const mid = lo + (hi - lo) / 2;\n        const mag = blob[compact_rows_off + (base + mid) * 34 + 30];\n        if (@as(usize, mag) <= magnitude) lo = mid + 1 else hi = mid;\n    }\n    if (lo == 0) return .{};\n    const end = lo;\n    const selected_magnitude = blob[compact_rows_off + (base + end - 1) * 34 + 30];\n    var start = end - 1;\n    while (start > 0 and blob[compact_rows_off + (base + start - 1) * 34 + 30] == selected_magnitude) : (start -= 1) {}\n    var fallback: ?CompactPattern = null;\n    for (start..end) |i| {\n        const pos = compact_rows_off + (base + i) * 34;\n        const row_cat = readStr(pos);\n        if (exact_one and std.mem.eql(u8, row_cat, "1")) return readCompactPattern(pos);\n        if (std.mem.eql(u8, row_cat, category)) return readCompactPattern(pos);\n        if (std.mem.eql(u8, row_cat, "other")) fallback = readCompactPattern(pos);\n    }\n    return fallback orelse .{};\n}\n\n/// Look up the greatest compact magnitude no larger than the requested one, with\n/// locale fallback and a category→other fallback at that exact magnitude.\npub fn compact(locale: []const u8, long: bool, magnitude: usize, category: []const u8, exact_one: bool) CompactPattern {\n    var probe = locale;\n    while (true) {\n        if (compactLocale(probe)) |found| return compactIn(if (long) found.long else found.short, magnitude, category, exact_one);\n        if (std.mem.lastIndexOfScalar(u8, probe, \'-\')) |i| probe = probe[0..i] else break;\n    }\n    const english = compactLocale("en") orelse return .{};\n    return compactIn(if (long) english.long else english.short, magnitude, category, exact_one);\n}\n\nfn currencyLocale(locale: []const u8) ?CurrencyLocale {\n    var lo: usize = 0;\n    var hi: usize = currency_locale_count;\n    while (lo < hi) {\n        const mid = lo + (hi - lo) / 2;\n        const pos = currency_locales_off + mid * 22;\n        switch (std.mem.order(u8, readStr(pos), locale)) {\n            .lt => lo = mid + 1,\n            .gt => hi = mid,\n            .eq => return .{\n                .names = .{ .start = readU32(pos + 6), .len = readU32(pos + 10) },\n                .patterns = .{ .start = readU32(pos + 14), .len = readU32(pos + 18) },\n            },\n        }\n    }\n    return null;\n}\n\nfn currencyNameIn(rows: SliceRange, code: []const u8, category: []const u8) ?CurrencyNameMatch {\n    var lo: usize = 0;\n    var hi: usize = rows.len;\n    while (lo < hi) {\n        const mid = lo + (hi - lo) / 2;\n        const pos = currency_names_off + (@as(usize, rows.start) + mid) * 18;\n        if (std.mem.order(u8, readStr(pos), code) == .lt) lo = mid + 1 else hi = mid;\n    }\n    if (lo == rows.len) return null;\n    if (!std.mem.eql(u8, readStr(currency_names_off + (@as(usize, rows.start) + lo) * 18), code)) return null;\n    var end = lo + 1;\n    while (end < rows.len and std.mem.eql(u8, readStr(currency_names_off + (@as(usize, rows.start) + end) * 18), code)) : (end += 1) {}\n    const plural_sensitive = end - lo > 1;\n    var fallback: ?[]const u8 = null;\n    for (lo..end) |idx| {\n        const pos = currency_names_off + (@as(usize, rows.start) + idx) * 18;\n        const row_cat = readStr(pos + 6);\n        const row_name = readStr(pos + 12);\n        if (std.mem.eql(u8, row_cat, category)) return .{ .name = row_name, .plural_sensitive = plural_sensitive };\n        if (std.mem.eql(u8, row_cat, "other")) fallback = row_name;\n    }\n    return if (fallback) |name| .{ .name = name, .plural_sensitive = plural_sensitive } else null;\n}\n\nfn readCurrencyPatternRow(pos: usize) CurrencyPatternRow {\n    return .{\n        .category = readStr(pos + 0 * 6),\n        .leading_literal = readStr(pos + 1 * 6),\n        .between_literal = readStr(pos + 2 * 6),\n        .trailing_literal = readStr(pos + 3 * 6),\n        .name_prefix = readStr(pos + 4 * 6),\n        .name_suffix = readStr(pos + 5 * 6),\n        .number_first = blob[pos + 36] != 0,\n    };\n}\n\nfn currencyPatternIn(rows: SliceRange, category: []const u8) CurrencyPatternRow {\n    var fallback = CurrencyPatternRow{ .category = "other", .number_first = true, .leading_literal = "", .between_literal = " ", .trailing_literal = "", .name_prefix = "", .name_suffix = "" };\n    for (0..rows.len) |i| {\n        const pos = currency_patterns_off + (@as(usize, rows.start) + i) * 38;\n        const row_cat = readStr(pos);\n        if (std.mem.eql(u8, row_cat, category)) return readCurrencyPatternRow(pos);\n        if (std.mem.eql(u8, row_cat, "other")) fallback = readCurrencyPatternRow(pos);\n    }\n    return fallback;\n}\n\n/// Resolve a locale currency display name and its plural unit pattern. Missing\n/// locale/code data falls back through locale parents, then to the ISO code\n/// rather than borrowing a name from another language.\npub fn currency(locale: []const u8, code: []const u8, category: []const u8) CurrencyDisplay {\n    var probe = locale;\n    var selected_pattern: ?CurrencyPatternRow = null;\n    while (true) {\n        if (currencyLocale(probe)) |found| {\n            if (selected_pattern == null) selected_pattern = currencyPatternIn(found.patterns, category);\n            if (currencyNameIn(found.names, code, category)) |match| {\n                const pattern = selected_pattern.?;\n                return .{ .name = match.name, .plural_sensitive = match.plural_sensitive, .name_prefix = pattern.name_prefix, .name_suffix = pattern.name_suffix, .number_first = pattern.number_first, .leading_literal = pattern.leading_literal, .between_literal = pattern.between_literal, .trailing_literal = pattern.trailing_literal };\n            }\n        }\n        if (std.mem.lastIndexOfScalar(u8, probe, \'-\')) |i| probe = probe[0..i] else break;\n    }\n    const pattern = selected_pattern orelse currencyPatternIn(.{ .start = 0, .len = 0 }, category);\n    return .{ .name = code, .plural_sensitive = false, .name_prefix = pattern.name_prefix, .name_suffix = pattern.name_suffix, .number_first = pattern.number_first, .leading_literal = pattern.leading_literal, .between_literal = pattern.between_literal, .trailing_literal = pattern.trailing_literal };\n}\n');
