// Reads ICU's common data archive (icudt*.dat) and the resource bundles in it.
// Formats: "CmnD" version 1 and "ResB" version 3 (ICU 53 and later).

declare const Bun: any;

export type Res = string | number | Res[] | { [key: string]: Res } | Alias | Uint8Array | null;
export class Alias { constructor(public path: string) {} }

const utf16 = new TextDecoder("utf-16le");
const latin1 = new TextDecoder("latin1");

function cString(bytes: Uint8Array, at: number): string {
  let end = at;
  while (bytes[end] !== 0) end++;
  return latin1.decode(bytes.subarray(at, end));
}

class Bundle {
  root: number; keyLimit: number; units: number; poolLimit: number; poolLimit16: number;
  keysAt: number;
  view: DataView;
  constructor(public bytes: Uint8Array, public pool: Bundle | null) {
    const v = (this.view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength));
    if (cString(bytes, 12).slice(0, 4) !== "ResB" || bytes[16] < 2) throw new Error("not a version 2+ resource bundle");
    this.root = v.getUint16(0, true);
    const index = (i: number) => v.getInt32(this.root + 4 + 4 * i, true);
    const indexes = index(0) & 0xff;
    this.keysAt = this.root + 4 * (1 + indexes);
    this.keyLimit = index(1) > 1 + indexes ? index(1) << 2 : 0; // 0: every key is in the pool
    this.units = this.root + (index(1) << 2);
    const attributes = indexes > 5 ? index(5) : 0;
    this.poolLimit = ((index(0) >>> 8) & 0xffffff) | ((attributes & 0xf000) << 12);
    this.poolLimit16 = attributes >>> 16;
  }
  key(k: number): string {
    if (k < this.keyLimit) return cString(this.bytes, this.root + k);
    return cString(this.pool!.bytes, this.pool!.keysAt + k - this.keyLimit);
  }
  text(offset: number): string {
    if (offset < this.poolLimit) return this.pool!.rawText(offset);
    return this.rawText(offset - this.poolLimit);
  }
  rawText(offset: number): string {
    let at = this.units + 2 * offset;
    const u = (i: number) => this.view.getUint16(at + 2 * i, true);
    const first = u(0);
    let length = 0;
    if (first < 0xdc00 || first > 0xdfff) while (u(length) !== 0) length++;
    else if (first < 0xdfef) { length = first & 0x3ff; at += 2; }
    else if (first < 0xdfff) { length = ((first - 0xdfef) << 16) | u(1); at += 4; }
    else { length = (u(1) << 16) | u(2); at += 6; }
    return utf16.decode(this.bytes.subarray(at, at + 2 * length));
  }
  read(res: number = this.view.getUint32(this.root, true)): Res {
    const v = this.view, type = res >>> 28, offset = res & 0xfffffff, at = this.root + 4 * offset;
    const small = (r: number) => this.text(r < this.poolLimit16 ? r : r - this.poolLimit16 + this.poolLimit);
    const table = (count: number, key: (i: number) => number, item: (i: number) => Res) => {
      const out: { [key: string]: Res } = {};
      for (let i = 0; i < count; i++) out[this.key(key(i))] = item(i);
      return out;
    };
    switch (type) {
      case 0: case 3: {
        const length = offset === 0 ? 0 : v.getInt32(at, true);
        const text = utf16.decode(this.bytes.subarray(at + 4, at + 4 + 2 * length));
        return type === 3 ? new Alias(text) : text;
      }
      case 1: return offset === 0 ? new Uint8Array() : this.bytes.slice(at + 4, at + 4 + v.getInt32(at, true));
      case 2: {
        if (offset === 0) return {};
        const count = v.getUint16(at, true), items = at + 2 * (1 + count + (~count & 1));
        return table(count, i => v.getUint16(at + 2 + 2 * i, true), i => this.read(v.getUint32(items + 4 * i, true)));
      }
      case 4: {
        const count = offset === 0 ? 0 : v.getInt32(at, true);
        const key = (i: number) => { const k = v.getInt32(at + 4 + 4 * i, true); return k >= 0 ? k : (k & 0x7fffffff) + this.keyLimit; };
        return table(count, key, i => this.read(v.getUint32(at + 4 + 4 * count + 4 * i, true)));
      }
      case 5: {
        const p = this.units + 2 * offset, count = v.getUint16(p, true);
        return table(count, i => v.getUint16(p + 2 + 2 * i, true), i => small(v.getUint16(p + 2 + 2 * (count + i), true)));
      }
      case 6: return this.text(offset);
      case 7: return (res << 4) >> 4;
      case 8: return offset === 0 ? [] : Array.from({ length: v.getInt32(at, true) }, (_, i) => this.read(v.getUint32(at + 4 + 4 * i, true)));
      case 9: {
        const p = this.units + 2 * offset;
        return Array.from({ length: v.getUint16(p, true) }, (_, i) => small(v.getUint16(p + 2 + 2 * i, true)));
      }
      case 14: return offset === 0 ? [] : Array.from({ length: v.getInt32(at, true) }, (_, i) => v.getInt32(at + 4 + 4 * i, true));
    }
    throw new Error(`resource type ${type}`);
  }
}

export class IcuData {
  items = new Map<string, Uint8Array>();
  pools = new Map<string, Bundle>();
  bundles = new Map<string, { [key: string]: Res } | null>();
  constructor(...archives: Uint8Array[]) { for (const bytes of archives) this.add(bytes); }
  /**
   * The archives that ICU reads on this machine: its data file, and on macOS
   * the newer time zone tables that system updates install beside it.
   */
  static async system(file = `/usr/share/icu/icudt${process.versions.icu.split(".")[0]}l.dat`): Promise<IcuData> {
    const read = async (path: string) => new Uint8Array(await Bun.file(path).arrayBuffer());
    const zones = "/var/db/timezone/icutz/icutz44l.dat";
    return new IcuData(await read(file), ...((await Bun.file(zones).exists()) ? [await read(zones)] : []));
  }
  add(bytes: Uint8Array) {
    const v = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength), base = v.getUint16(0, true);
    if (latin1.decode(bytes.subarray(12, 16)) !== "CmnD") throw new Error("not an ICU data archive");
    const count = v.getUint32(base, true), entry = (i: number, j: number) => base + v.getUint32(base + 4 + 8 * i + 4 * j, true);
    for (let i = 0; i < count; i++) {
      const name = cString(bytes, entry(i, 0));
      this.items.set(name.slice(name.indexOf("/") + 1), bytes.subarray(entry(i, 1), i + 1 < count ? entry(i + 1, 1) : bytes.length));
    }
  }
  /** Locales with a bundle in `tree` ("" for the calendar data, "zone/" for zone names, …). */
  locales(tree: string): string[] {
    const out: string[] = [];
    for (const name of this.items.keys())
      if (name.startsWith(tree) && /^(root|[a-z]{2,3}(_[A-Za-z0-9]+)*)\.res$/.test(name.slice(tree.length))) out.push(name.slice(tree.length, -4));
    return out;
  }
  bundle(name: string): { [key: string]: Res } | null {
    let found = this.bundles.get(name);
    if (found === undefined) {
      const bytes = this.items.get(name + ".res"), tree = name.slice(0, name.lastIndexOf("/") + 1);
      if (!bytes) found = null;
      else {
        const pool = this.items.get(tree + "pool.res");
        if (pool && !this.pools.has(tree)) this.pools.set(tree, new Bundle(pool, null));
        found = new Bundle(bytes, this.pools.get(tree) ?? null).read() as { [key: string]: Res };
      }
      this.bundles.set(name, found);
    }
    return found;
  }
  /** The bundles that a locale's data comes from, nearest first and root last. */
  chain(tree: string, locale: string): string[] {
    const out: string[] = [];
    while (locale !== "root") {
      let bundle, to;
      while (typeof (to = (bundle = this.bundle(tree + locale))?.["%%ALIAS"]) === "string") locale = to;
      out.push(locale);
      const cut = locale.lastIndexOf("_"), parent = bundle?.["%%Parent"];
      // Without a bundle, ICU leaves out the language's usual script, although sr_ME is written in Latin.
      if (locale === "sr_Cyrl_ME" && !bundle) { locale = "sr_ME"; continue; }
      // ICU asks a bare language for its parent only when it is one of these.
      if (cut < 0 && locale !== "nb" && locale !== "nn") break;
      locale = typeof parent === "string" ? parent : cut < 0 ? "root" : locale.slice(0, cut);
    }
    return [...out, "root"];
  }
}
