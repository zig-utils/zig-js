// Embedded bootstrap for zig-js-runtime — wires globalThis.console, process,
// Buffer, Bun.*, fetch, timers, and Node/Bun built-in module shims onto
// native Zig bindings exposed at globalThis.__zigjs.
(function initZigJsRuntime() {
  const z = globalThis.__zigjs;
  if (!z) throw new Error('zig-js-runtime native host bindings missing');
  // Remove raw privileged host bindings from globalThis after bootstrap capture.
  try { delete globalThis.__zigjs; } catch {}

  // --- console ---
  function fmtArg(v) {
    if (typeof v === 'string') return v;
    if (v instanceof Error) return v.stack || (v.name + ': ' + v.message);
    if (v === null) return 'null';
    if (v === undefined) return 'undefined';
    if (typeof v === 'object') {
      try { return JSON.stringify(v); } catch { return String(v); }
    }
    return String(v);
  }
  globalThis.console = {
    log(...args) { z.writeStdout(args.map(fmtArg).join(' ') + '\n'); },
    info(...args) { z.writeStdout(args.map(fmtArg).join(' ') + '\n'); },
    debug(...args) { z.writeStdout(args.map(fmtArg).join(' ') + '\n'); },
    warn(...args) { z.writeStderr(args.map(fmtArg).join(' ') + '\n'); },
    error(...args) { z.writeStderr(args.map(fmtArg).join(' ') + '\n'); },
  };

  // --- process ---
  const envProxy = new Proxy({}, {
    get(_t, prop) {
      if (typeof prop !== 'string') return undefined;
      const v = z.getenv(prop);
      return v === null ? undefined : v;
    },
    set(_t, prop, val) {
      if (typeof prop === 'string') z.setenv(prop, String(val));
      return true;
    },
    has(_t, prop) {
      return typeof prop === 'string' && z.getenv(prop) !== null;
    },
    ownKeys() {
      return JSON.parse(z.envKeysJson());
    },
    getOwnPropertyDescriptor(_t, prop) {
      if (typeof prop !== 'string') return undefined;
      const v = z.getenv(prop);
      if (v === null) return undefined;
      return { enumerable: true, configurable: true, writable: true, value: v };
    },
  });

  // --- EventEmitter (defined early so process and streams can use it) ---
  class EventEmitter {
    constructor() { this._events = new Map(); this._maxListeners = 10; }
    setMaxListeners(n) { this._maxListeners = n; return this; }
    getMaxListeners() { return this._maxListeners; }
    addListener(ev, fn) { return this.on(ev, fn); }
    prependListener(ev, fn) { if (!this._events.has(ev)) this._events.set(ev, []); this._events.get(ev).unshift(fn); return this; }
    on(ev, fn) { if (!this._events.has(ev)) this._events.set(ev, []); this._events.get(ev).push(fn); return this; }
    once(ev, fn) { const w = (...a) => { this.off(ev, w); fn(...a); }; return this.on(ev, w); }
    off(ev, fn) { const l = this._events.get(ev); if (l) this._events.set(ev, l.filter(f => f !== fn)); return this; }
    removeListener(ev, fn) { return this.off(ev, fn); }
    removeAllListeners(ev) { if (ev === undefined) this._events.clear(); else this._events.delete(ev); return this; }
    listeners(ev) { return [...(this._events.get(ev) || [])]; }
    listenerCount(ev) { return (this._events.get(ev) || []).length; }
    emit(ev, ...args) { const l = this._events.get(ev); if (!l || !l.length) return false; for (const fn of [...l]) fn(...args); return true; }
  }
  const eventsMod = { EventEmitter, default: EventEmitter };

  const SIGNALS = { SIGHUP: 1, SIGINT: 2, SIGQUIT: 3, SIGKILL: 9, SIGTERM: 15 };
  const SIGNAL_NAMES = { 1: 'SIGHUP', 2: 'SIGINT', 3: 'SIGQUIT', 9: 'SIGKILL', 15: 'SIGTERM' };
  function parseSignal(sig) {
    if (sig === undefined || sig === null) return 15;
    if (typeof sig === 'number') return sig | 0;
    return SIGNALS[String(sig).toUpperCase()] ?? 15;
  }

  const _procEmitter = new EventEmitter();
  const procObj = globalThis.process && typeof globalThis.process === 'object' ? globalThis.process : {};
  procObj.argv = JSON.parse(z.argvJson());
  procObj.env = envProxy;
  procObj.platform = z.platform();
  procObj.arch = z.arch();
  procObj.pid = z.pid();
  procObj.ppid = z.ppid();
  procObj.execPath = z.execPath();
  procObj.version = 'v22.0.0';
  procObj.versions = { zigjs: '0.1.0', bun: '1.4.4-zigjs', node: '22.0.0' };
  procObj.cwd = () => z.cwd();
  procObj.chdir = (dir) => z.chdir(String(dir));
  procObj.exit = (code = 0) => {
    const c = Number(code) | 0;
    try { _procEmitter.emit('exit', c); } catch {}
    z.exit(c);
  };
  procObj.kill = (pid, sig = 'SIGTERM') => {
    const ok = z.procKill(Number(pid) | 0, parseSignal(sig));
    if (!ok) {
      const err = new Error(`kill ESRCH ${pid}`);
      err.code = 'ESRCH';
      throw err;
    }
    return true;
  };
  procObj.stdout = { write: (s) => { z.writeStdout(String(s)); return true; } };
  procObj.stderr = { write: (s) => { z.writeStderr(String(s)); return true; } };
  procObj.on = (ev, fn) => { _procEmitter.on(ev, fn); return procObj; };
  procObj.once = (ev, fn) => { _procEmitter.once(ev, fn); return procObj; };
  procObj.off = (ev, fn) => { _procEmitter.off(ev, fn); return procObj; };
  procObj.removeListener = (ev, fn) => { _procEmitter.removeListener(ev, fn); return procObj; };
  procObj.emit = (ev, ...args) => _procEmitter.emit(ev, ...args);
  procObj.hrtime = { bigint: () => BigInt(Date.now()) * 1000000n };
  globalThis.process = procObj;

  // --- Minimal Buffer polyfill backed by Uint8Array ---
  if (typeof globalThis.Buffer === 'undefined') {
    const enc = new TextEncoder();
    const dec = new TextDecoder();
    class BufferPolyfill extends Uint8Array {
      static from(input, encoding) {
        if (typeof input === 'string') {
          if (encoding === 'hex') {
            const len = Math.floor(input.length / 2);
            const out = new BufferPolyfill(len);
            for (let i = 0; i < len; i++) out[i] = parseInt(input.slice(i * 2, i * 2 + 2), 16);
            return out;
          }
          if (encoding === 'base64') {
            const bin = atob(input.replace(/\s+/g, ''));
            const out = new BufferPolyfill(bin.length);
            for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
            return out;
          }
          if (encoding === 'latin1' || encoding === 'binary') {
            const out = new BufferPolyfill(input.length);
            for (let i = 0; i < input.length; i++) out[i] = input.charCodeAt(i) & 0xff;
            return out;
          }
          const bytes = enc.encode(input);
          const out = new BufferPolyfill(bytes.length);
          out.set(bytes);
          return out;
        }
        if (input instanceof ArrayBuffer) return new BufferPolyfill(input);
        if (ArrayBuffer.isView(input)) {
          const out = new BufferPolyfill(input.byteLength);
          out.set(new Uint8Array(input.buffer, input.byteOffset, input.byteLength));
          return out;
        }
        if (Array.isArray(input)) return new BufferPolyfill(input);
        return new BufferPolyfill(0);
      }
      static alloc(size, fill = 0) {
        const out = new BufferPolyfill(size);
        if (fill) out.fill(fill);
        return out;
      }
      static allocUnsafe(size) {
        return new BufferPolyfill(size);
      }
      static byteLength(val, encoding = 'utf8') {
        if (typeof val === 'string') return BufferPolyfill.from(val, encoding).length;
        if (val && typeof val.byteLength === 'number') return val.byteLength;
        return 0;
      }
      static isBuffer(v) { return v instanceof Uint8Array; }
      static concat(list) {
        const total = list.reduce((a, b) => a + b.length, 0);
        const out = new BufferPolyfill(total);
        let off = 0;
        for (const chunk of list) { out.set(chunk, off); off += chunk.length; }
        return out;
      }
      toString(encoding = 'utf8') {
        if (encoding === 'hex') {
          let s = '';
          for (let i = 0; i < this.length; i++) s += this[i].toString(16).padStart(2, '0');
          return s;
        }
        if (encoding === 'base64') {
          let bin = '';
          for (let i = 0; i < this.length; i++) bin += String.fromCharCode(this[i]);
          return btoa(bin);
        }
        if (encoding === 'latin1' || encoding === 'binary') {
          let s = '';
          for (let i = 0; i < this.length; i++) s += String.fromCharCode(this[i]);
          return s;
        }
        return dec.decode(this);
      }
      copy(target, targetStart = 0, sourceStart = 0, sourceEnd = this.length) {
        const s = Math.max(0, sourceStart | 0);
        const e = Math.min(this.length, sourceEnd === undefined ? this.length : (sourceEnd | 0));
        const t = Math.max(0, targetStart | 0);
        const len = Math.max(0, Math.min(e - s, target.length - t));
        if (len === 0) return 0;
        if (target === this || target.buffer === this.buffer) {
          target.set(Uint8Array.prototype.slice.call(this, s, s + len), t);
        } else {
          target.set(Uint8Array.prototype.subarray.call(this, s, s + len), t);
        }
        return len;
      }
      write(str, offset = 0, length, encoding = 'utf8') {
        const off = Math.max(0, offset | 0);
        if (off >= this.length) return 0;
        const bytes = BufferPolyfill.from(String(str), encoding);
        const len = Math.min(bytes.length, length === undefined ? this.length - off : Math.max(0, length | 0), this.length - off);
        this.set(bytes.subarray(0, len), off);
        return len;
      }
      equals(other) {
        if (!other || this.length !== other.length) return false;
        for (let i = 0; i < this.length; i++) if (this[i] !== other[i]) return false;
        return true;
      }
      readUInt32BE(off = 0) {
        return (((this[off] << 24) >>> 0) | (this[off + 1] << 16) | (this[off + 2] << 8) | this[off + 3]) >>> 0;
      }
      readUInt32LE(off = 0) {
        return (((this[off + 3] << 24) >>> 0) | (this[off + 2] << 16) | (this[off + 1] << 8) | this[off]) >>> 0;
      }
      readInt32BE(off = 0) {
        return (this[off] << 24) | (this[off + 1] << 16) | (this[off + 2] << 8) | this[off + 3];
      }
      readInt32LE(off = 0) {
        return (this[off + 3] << 24) | (this[off + 2] << 16) | (this[off + 1] << 8) | this[off];
      }
      readUInt16BE(off = 0) { return (this[off] << 8) | this[off + 1]; }
      readUInt16LE(off = 0) { return this[off] | (this[off + 1] << 8); }
      indexOf(val, byteOffset = 0, encoding) {
        if (typeof val === 'number') return Uint8Array.prototype.indexOf.call(this, val & 0xff, byteOffset);
        const needle = typeof val === 'string' ? BufferPolyfill.from(val, encoding) : val;
        const nlen = needle.length;
        if (nlen === 0) return Math.max(0, Math.min(byteOffset | 0, this.length));
        const first = needle[0];
        const limit = this.length - nlen;
        let pos = Math.max(0, byteOffset | 0);
        while (pos <= limit) {
          pos = Uint8Array.prototype.indexOf.call(this, first, pos);
          if (pos === -1 || pos > limit) return -1;
          let match = true;
          for (let j = 1; j < nlen; j++) {
            if (this[pos + j] !== needle[j]) { match = false; break; }
          }
          if (match) return pos;
          pos++;
        }
        return -1;
      }
      includes(val, byteOffset = 0, encoding) {
        return this.indexOf(val, byteOffset, encoding) !== -1;
      }
    }
    globalThis.Buffer = BufferPolyfill;
  }

  // --- node:path (POSIX + win32) ---
  function makePath(sep) {
    const isWin = sep === '\\';
    function normalize(p) {
      const s = String(p).replace(isWin ? /\//g : /\\/g, sep);
      const isAbs = isWin ? (/^[a-zA-Z]:\\/.test(s) || s.startsWith('\\\\')) : s.startsWith('/');
      const drive = isWin && /^[a-zA-Z]:/.test(s) ? s.slice(0, 2) : '';
      const rest = drive ? s.slice(2) : s;
      const parts = rest.split(sep).filter(Boolean);
      const stack = [];
      for (const part of parts) {
        if (part === '.') continue;
        if (part === '..') {
          if (stack.length && stack[stack.length - 1] !== '..') stack.pop();
          else if (!isAbs) stack.push('..');
        } else stack.push(part);
      }
      const joined = stack.join(sep);
      if (drive) return drive + (isAbs ? sep : '') + joined;
      return (isAbs ? sep : '') + (joined || (isAbs ? '' : '.'));
    }
    function join(...args) {
      const filtered = args.filter(a => a !== undefined && a !== null && String(a).length > 0).map(String);
      return filtered.length ? normalize(filtered.join(sep)) : '.';
    }
    function isAbsolute(p) {
      const s = String(p);
      return isWin ? (/^[a-zA-Z]:[\\/]/.test(s) || s.startsWith('\\\\')) : s.startsWith('/');
    }
    function resolve(...args) {
      let resolved = '';
      for (let i = args.length - 1; i >= 0; i--) {
        const p = String(args[i] ?? '');
        if (!p) continue;
        resolved = resolved ? p + sep + resolved : p;
        if (isAbsolute(p)) break;
      }
      if (!isAbsolute(resolved)) resolved = z.cwd() + sep + resolved;
      return normalize(resolved);
    }
    function dirname(p) {
      const s = normalize(p);
      if (s === sep) return sep;
      const trimmed = s.endsWith(sep) ? s.slice(0, -1) : s;
      const idx = trimmed.lastIndexOf(sep);
      if (idx < 0) return '.';
      if (idx === 0) return sep;
      return trimmed.slice(0, idx);
    }
    function basename(p, ext) {
      const s = String(p).replace(new RegExp(sep === '\\' ? '\\\\+$' : '/+$'), '');
      const idx = s.lastIndexOf(sep);
      let base = idx >= 0 ? s.slice(idx + 1) : s;
      if (ext && base.endsWith(ext)) base = base.slice(0, -ext.length);
      return base;
    }
    function extname(p) {
      const base = basename(p);
      const idx = base.lastIndexOf('.');
      return idx > 0 ? base.slice(idx) : '';
    }
    function relative(from, to) {
      const a = resolve(from).split(sep).filter(Boolean);
      const b = resolve(to).split(sep).filter(Boolean);
      let i = 0;
      while (i < a.length && i < b.length && a[i] === b[i]) i++;
      return [...Array(a.length - i).fill('..'), ...b.slice(i)].join(sep) || '.';
    }
    return { sep, delimiter: isWin ? ';' : ':', join, resolve, dirname, basename, extname, normalize, isAbsolute, relative };
  }
  const posixPath = makePath('/');
  const win32Path = makePath('\\');
  const pathMod = { ...posixPath, posix: posixPath, win32: win32Path };
  pathMod.default = pathMod;

  // --- node:fs ---
  const _openFds = new Map();
  let _nextFd = 100;
  function wrapStat(raw) {
    const info = JSON.parse(raw);
    return {
      size: info.size,
      mtimeMs: info.mtimeMs,
      atimeMs: info.atimeMs,
      ctimeMs: info.ctimeMs,
      birthtimeMs: info.mtimeMs,
      mtime: new Date(info.mtimeMs),
      mode: info.mode,
      isFile: () => info.isFile,
      isDirectory: () => info.isDirectory,
      isSymbolicLink: () => info.isSymlink,
    };
  }
  function rethrowErrno(err, pathStr) {
    const msg = err && typeof err.message === 'string' ? err.message : String(err);
    const m = /^([A-Z0-9_]+):/.exec(msg);
    const wrapped = err instanceof Error ? err : new Error(msg);
    if (m && !wrapped.code) wrapped.code = m[1];
    if (pathStr !== undefined && !wrapped.path) wrapped.path = String(pathStr);
    throw wrapped;
  }
  function callFs(fn, pathStr) {
    try { return fn(); } catch (err) { rethrowErrno(err, pathStr); }
  }
  const fsMod = {
    existsSync: (p) => z.fsExists(String(p)),
    readFileSync: (p, opts) => callFs(() => {
      const enc = typeof opts === 'string' ? opts : opts?.encoding;
      if (enc) return z.fsReadFile(String(p));
      const filePath = String(p);
      const st = wrapStat(z.fsStat(filePath, false));
      const size = st.size || 0;
      if (size === 0) return Buffer.alloc(0);
      const out = Buffer.allocUnsafe(size);
      const n = z.fsReadInto(filePath, 0, out, 0, size);
      return n === size ? out : out.subarray(0, n);
    }, p),
    writeFileSync: (p, data) => callFs(() => {
      if (typeof data === 'string') {
        z.fsWriteFile(String(p), data);
      } else {
        const buf = ArrayBuffer.isView(data) ? data : Buffer.from(data);
        z.fsWriteFrom(String(p), buf, 0, buf.byteLength, false);
      }
    }, p),
    appendFileSync: (p, data) => callFs(() => {
      if (typeof data === 'string') {
        z.fsAppendFile(String(p), data);
      } else {
        const buf = ArrayBuffer.isView(data) ? data : Buffer.from(data);
        z.fsWriteFrom(String(p), buf, 0, buf.byteLength, true);
      }
    }, p),
    mkdirSync: (p, opts) => callFs(() => z.fsMkdir(String(p), Boolean(opts && opts.recursive)), p),
    rmSync: (p, opts) => callFs(() => z.fsRm(String(p), Boolean(opts && opts.recursive), Boolean(opts && opts.force)), p),
    rmdirSync: (p) => callFs(() => z.fsRmdir(String(p)), p),
    utimesSync: () => {},
    unlinkSync: (p) => callFs(() => z.fsUnlink(String(p)), p),
    renameSync: (a, b) => callFs(() => z.fsRename(String(a), String(b)), a),
    copyFileSync: (a, b) => callFs(() => z.fsCopyFile(String(a), String(b)), a),
    chmodSync: (p, mode) => callFs(() => z.fsChmod(String(p), Number(mode)), p),
    realpathSync: (p) => callFs(() => z.fsRealpath(String(p)), p),
    statSync: (p) => callFs(() => wrapStat(z.fsStat(String(p), false)), p),
    lstatSync: (p) => callFs(() => wrapStat(z.fsStat(String(p), true)), p),
    statfsSync: (p) => callFs(() => JSON.parse(z.fsStatfs(String(p))), p),
    accessSync: (p, mode = 0) => callFs(() => z.fsAccess(String(p), Number(mode) || 0), p),
    opendirSync: (p) => callFs(() => {
      const dirPath = String(p);
      z.fsOpendirCheck(dirPath);
      let entries = null;
      let idx = 0;
      let closed = false;
      const load = () => {
        if (entries === null) {
          entries = JSON.parse(z.fsReaddir(dirPath)).map((e) => ({
            name: e.name,
            isFile: () => e.type === 'file',
            isDirectory: () => e.type === 'dir',
            isSymbolicLink: () => e.type === 'symlink',
          }));
        }
      };
      return {
        path: dirPath,
        readSync() {
          if (closed) return null;
          load();
          return idx < entries.length ? entries[idx++] : null;
        },
        async read() { return this.readSync(); },
        closeSync() { closed = true; entries = null; },
        async close() { closed = true; entries = null; },
        [Symbol.asyncIterator]() {
          const self = this;
          return {
            async next() {
              const v = self.readSync();
              if (v === null) { self.closeSync(); return { done: true, value: undefined }; }
              return { done: false, value: v };
            },
          };
        },
      };
    }, p),
    mkdtempSync: (prefix) => callFs(() => {
      const dir = String(prefix) + z.cryptoRandomBytesHex(6);
      z.fsMkdir(dir, true);
      return dir;
    }, prefix),
    constants: { F_OK: 0, R_OK: 4, W_OK: 2, X_OK: 1 },
    openSync: (p, flags = 'r') => callFs(() => {
      const filePath = String(p);
      const fl = String(flags || 'r');
      if (fl.includes('w') || fl.includes('a')) {
        if (!z.fsExists(filePath)) z.fsWriteFile(filePath, '');
      } else {
        z.fsStat(filePath, false);
      }
      const id = ++_nextFd;
      _openFds.set(id, { path: filePath, pos: 0 });
      return id;
    }, p),
    readSync: (fd, buf, offset, length, position) => {
      const entry = _openFds.get(fd);
      if (!entry) return 0;
      const start = position === null || position === undefined ? entry.pos : position;
      const count = callFs(() => z.fsReadInto(entry.path, start, buf, offset || 0, length), entry.path);
      entry.pos = start + count;
      return count;
    },
    writeSync: (fd, buf, offset = 0, length, position) => {
      const entry = _openFds.get(fd);
      if (!entry) return 0;
      const bytes = typeof buf === 'string' ? Buffer.from(buf, 'utf8') : (ArrayBuffer.isView(buf) ? buf : Buffer.from(buf));
      const off = offset || 0;
      const len = length === undefined ? (bytes.byteLength - off) : length;
      const append = position === null || position === undefined ? entry.pos > 0 : position > 0;
      const written = callFs(() => z.fsWriteFrom(entry.path, bytes, off, len, append), entry.path);
      entry.pos = (position === null || position === undefined ? entry.pos : position) + written;
      return written;
    },
    fstatSync: (fd) => {
      const entry = _openFds.get(fd);
      if (!entry) throw Object.assign(new Error('EBADF: bad file descriptor'), { code: 'EBADF' });
      return fsMod.statSync(entry.path);
    },
    fsyncSync: () => {},
    ftruncateSync: (fd, len = 0) => {
      const entry = _openFds.get(fd);
      if (!entry) return;
      callFs(() => z.fsTruncate(entry.path, Number(len) || 0), entry.path);
    },
    closeSync: (fd) => { _openFds.delete(fd); },
    createReadStream: (p, opts = {}) => {
      const filePath = String(p);
      const em = new EventEmitter();
      const chunkSize = (opts && opts.highWaterMark) || 65536;
      let destroyed = false;
      const stream = {
        on: (ev, fn) => { em.on(ev, fn); return stream; },
        once: (ev, fn) => { em.once(ev, fn); return stream; },
        off: (ev, fn) => { em.off(ev, fn); return stream; },
        removeListener: (ev, fn) => { em.removeListener(ev, fn); return stream; },
        destroy: () => { destroyed = true; return stream; },
      };
      setTimeout(() => {
        if (destroyed) return;
        let total = 0;
        try {
          total = wrapStat(z.fsStat(filePath, false)).size || 0;
        } catch (err) {
          em.emit('error', err);
          em.emit('close');
          return;
        }
        let off = 0;
        const pump = () => {
          if (destroyed) return;
          if (off >= total) {
            em.emit('end');
            em.emit('close');
            return;
          }
          const toRead = Math.min(chunkSize, total - off);
          const buf = Buffer.allocUnsafe(toRead);
          let n = 0;
          try {
            n = z.fsReadInto(filePath, off, buf, 0, toRead);
          } catch (err) {
            em.emit('error', err);
            em.emit('close');
            return;
          }
          if (n <= 0) {
            em.emit('end');
            em.emit('close');
            return;
          }
          off += n;
          em.emit('data', n === toRead ? buf : buf.subarray(0, n));
          if (off >= total) {
            em.emit('end');
            em.emit('close');
          } else {
            setTimeout(pump, 0);
          }
        };
        pump();
      }, 0);
      return stream;
    },
    createWriteStream: (p) => {
      const filePath = String(p);
      const em = new EventEmitter();
      let opened = false;
      let finished = false;
      let failed = null;
      const writeChunk = (chunk) => {
        if (failed) return;
        try {
          const append = opened;
          opened = true;
          if (typeof chunk === 'string') {
            if (append) z.fsAppendFile(filePath, chunk);
            else z.fsWriteFile(filePath, chunk);
          } else {
            const buf = ArrayBuffer.isView(chunk) ? chunk : Buffer.from(chunk);
            z.fsWriteFrom(filePath, buf, 0, buf.byteLength, append);
          }
        } catch (err) {
          failed = err;
          Promise.resolve().then(() => em.emit('error', err));
        }
      };
      const stream = {
        on: (ev, fn) => {
          em.on(ev, fn);
          if (ev === 'finish' && finished) Promise.resolve().then(fn);
          if (ev === 'error' && failed) Promise.resolve().then(() => fn(failed));
          return stream;
        },
        once: (ev, fn) => {
          if (ev === 'finish' && finished) { Promise.resolve().then(fn); return stream; }
          if (ev === 'error' && failed) { Promise.resolve().then(() => fn(failed)); return stream; }
          em.once(ev, fn);
          return stream;
        },
        off: (ev, fn) => { em.off(ev, fn); return stream; },
        removeListener: (ev, fn) => { em.removeListener(ev, fn); return stream; },
        write: (chunk) => {
          if (chunk !== undefined && chunk !== null) writeChunk(chunk);
          return !failed;
        },
        end: (chunk) => {
          if (chunk !== undefined && chunk !== null) writeChunk(chunk);
          else if (!opened && !failed) writeChunk('');
          if (!failed && !finished) {
            finished = true;
            Promise.resolve().then(() => {
              em.emit('finish');
              em.emit('close');
            });
          }
          return stream;
        },
        destroy: () => stream,
      };
      return stream;
    },
    watch: () => ({ close() {} }),
    readdirSync: (p, opts) => callFs(() => {
      const entries = JSON.parse(z.fsReaddir(String(p)));
      if (opts && opts.withFileTypes) {
        return entries.map((e) => ({
          name: e.name,
          isFile: () => e.type === 'file',
          isDirectory: () => e.type === 'dir',
          isSymbolicLink: () => e.type === 'symlink',
        }));
      }
      return entries.map((e) => e.name);
    }, p),
  };
  fsMod.promises = {
    readFile: async (p, o) => fsMod.readFileSync(p, o),
    writeFile: async (p, d) => fsMod.writeFileSync(p, d),
    mkdir: async (p, o) => fsMod.mkdirSync(p, o),
    mkdtemp: async (p) => fsMod.mkdtempSync(p),
    rm: async (p, o) => fsMod.rmSync(p, o),
    rmdir: async (p) => fsMod.rmdirSync(p),
    unlink: async (p) => fsMod.unlinkSync(p),
    rename: async (a, b) => fsMod.renameSync(a, b),
    copyFile: async (a, b) => fsMod.copyFileSync(a, b),
    chmod: async (p, m) => fsMod.chmodSync(p, m),
    readdir: async (p, o) => fsMod.readdirSync(p, o),
    stat: async (p) => fsMod.statSync(p),
    lstat: async (p) => fsMod.lstatSync(p),
    statfs: async (p) => fsMod.statfsSync(p),
    realpath: async (p) => fsMod.realpathSync(p),
    access: async (p, m) => fsMod.accessSync(p, m),
    open: async (p, flags = 'r') => {
      const fd = fsMod.openSync(p, flags);
      return {
        fd,
        stat: async () => fsMod.fstatSync(fd),
        read: async (buf, off, len, pos) => ({ bytesRead: fsMod.readSync(fd, buf, off, len, pos), buffer: buf }),
        write: async (buf, off, len, pos) => ({ bytesWritten: fsMod.writeSync(fd, buf, off, len, pos), buffer: buf }),
        sync: async () => fsMod.fsyncSync(fd),
        truncate: async (len = 0) => fsMod.ftruncateSync(fd, len),
        close: async () => fsMod.closeSync(fd),
      };
    },
  };
  fsMod.default = fsMod;

  // --- node:os ---
  const osMod = {
    EOL: '\n',
    constants: { signals: { SIGTERM: 15, SIGINT: 2, SIGKILL: 9 } },
    platform: () => z.platform(),
    arch: () => z.arch(),
    homedir: () => z.osHomedir(),
    tmpdir: () => z.osTmpdir(),
    hostname: () => z.osHostname(),
    uptime: () => z.osUptime(),
    totalmem: () => z.osTotalmem(),
    freemem: () => z.osFreemem(),
    release: () => z.osRelease(),
    loadavg: () => JSON.parse(z.osLoadavg()),
    networkInterfaces: () => ({}),
    cpus: () => Array.from({ length: Math.max(1, z.osCpuCount()) }, () => ({
      model: 'Apple Silicon',
      speed: 3200,
      times: { user: 1000, nice: 0, sys: 500, idle: 8500, irq: 0 },
    })),
    userInfo: () => JSON.parse(z.osUserInfo()),
  };
  osMod.default = osMod;

  // --- bun:sqlite ---
  function reviveSqliteRow(row) {
    if (!row || typeof row !== 'object') return row;
    for (const k of Object.keys(row)) {
      const v = row[k];
      if (v && typeof v === 'object' && typeof v.__zigjsBlobBase64 === 'string') {
        row[k] = Buffer.from(v.__zigjsBlobBase64, 'base64');
      }
    }
    return row;
  }
  class Statement {
    constructor(dbId, sql) { this._dbId = dbId; this._sql = sql; }
    all(...params) { return JSON.parse(z.sqlQueryAll(this._dbId, this._sql, JSON.stringify(params))).map(reviveSqliteRow); }
    get(...params) {
      const raw = z.sqlQueryGet(this._dbId, this._sql, JSON.stringify(params));
      return raw === null ? null : reviveSqliteRow(JSON.parse(raw));
    }
    run(...params) { return JSON.parse(z.sqlRun(this._dbId, this._sql, JSON.stringify(params))); }
    finalize() {}
  }
  class Database {
    constructor(filename = ':memory:') { this._id = z.sqlOpen(String(filename)); }
    exec(sql) { z.sqlExec(this._id, String(sql)); }
    run(sql, ...params) { return JSON.parse(z.sqlRun(this._id, String(sql), JSON.stringify(params))); }
    query(sql) { return new Statement(this._id, String(sql)); }
    prepare(sql) { return new Statement(this._id, String(sql)); }
    transaction(fn) {
      return (...args) => {
        this.exec('BEGIN');
        try {
          const res = fn(...args);
          this.exec('COMMIT');
          return res;
        } catch (err) {
          try { this.exec('ROLLBACK'); } catch {}
          throw err;
        }
      };
    }
    close() { z.sqlClose(this._id); }
  }
  const sqliteMod = { Database, default: Database };

  // --- node:crypto ---
  const cryptoMod = {
    randomUUID: () => z.cryptoRandomUUID(),
    randomBytes: (n) => Buffer.from(z.cryptoRandomBytesHex(Number(n)), 'hex'),
    randomFillSync: (buf, offset = 0, size) => {
      const target = buf instanceof Uint8Array ? buf : new Uint8Array(buf.buffer, buf.byteOffset, buf.byteLength);
      const off = Math.max(0, offset | 0);
      const len = Math.min(size === undefined ? target.length - off : (size | 0), target.length - off);
      if (len > 0) {
        const rnd = Buffer.from(z.cryptoRandomBytesHex(len), 'hex');
        target.set(rnd.subarray(0, len), off);
      }
      return buf;
    },
    createHash: (alg) => {
      if (String(alg).toLowerCase() !== 'sha256') throw new Error(`Unsupported hash algorithm: ${alg}`);
      const id = z.cryptoSha256Create();
      return {
        update(data) {
          if (typeof data === 'string') {
            z.cryptoSha256Update(id, data);
          } else {
            const buf = ArrayBuffer.isView(data) ? data : Buffer.from(data);
            z.cryptoSha256Update(id, buf);
          }
          return this;
        },
        digest(enc = 'hex') {
          const hex = z.cryptoSha256DigestHex(id);
          return enc === 'hex' ? hex : Buffer.from(hex, 'hex');
        },
      };
    },
  };
  cryptoMod.default = cryptoMod;

  // --- Unified timers & async child process scheduler ---
  let _nextTimer = 1;
  const _timers = new Map();
  function makeTimerHandle(entry) {
    return {
      id: entry.id,
      ref() { entry.refd = true; return this; },
      unref() { entry.refd = false; return this; },
      [Symbol.toPrimitive]() { return entry.id; },
    };
  }
  function timerIdOf(t) {
    if (t === undefined || t === null) return null;
    return typeof t === 'object' ? t.id : t;
  }
  globalThis.setTimeout = (fn, delay = 0, ...args) => {
    const id = _nextTimer++;
    const ms = Math.max(0, Number(delay) || 0);
    const entry = { id, fn, args, dueAt: Date.now() + ms, interval: 0, refd: true };
    _timers.set(id, entry);
    return makeTimerHandle(entry);
  };
  globalThis.clearTimeout = (t) => { const id = timerIdOf(t); if (id !== null) _timers.delete(id); };
  globalThis.setInterval = (fn, delay = 0, ...args) => {
    const id = _nextTimer++;
    const ms = Math.max(10, Number(delay) || 10);
    const entry = { id, fn, args, dueAt: Date.now() + ms, interval: ms, refd: true };
    _timers.set(id, entry);
    return makeTimerHandle(entry);
  };
  globalThis.clearInterval = (t) => { const id = timerIdOf(t); if (id !== null) _timers.delete(id); };

  const _activePipes = new Set();
  const _activeChildren = new Set();
  const _activeFetches = new Map();

  function createPipeStream(fd) {
    const emitter = new EventEmitter();
    const queue = [];
    const waiters = [];
    let closed = fd < 0;
    let encoding = null;
    let decoder = null;
    const decodeChunk = (buf) => {
      if (!encoding) return buf;
      if (encoding === 'utf8' || encoding === 'utf-8') {
        if (!decoder) decoder = new TextDecoder('utf-8');
        return decoder.decode(buf, { stream: true });
      }
      return buf.toString(encoding);
    };
    const pipeObj = {
      fd,
      closed,
      emitter,
      pushChunk(buf) {
        if (emitter.listenerCount('data') > 0) {
          try { emitter.emit('data', decodeChunk(buf)); } catch {}
        }
        if (waiters.length > 0) {
          const w = waiters.shift();
          w({ done: false, value: buf });
        } else {
          queue.push(buf);
        }
      },
      finish() {
        if (pipeObj.closed) return;
        pipeObj.closed = true;
        _activePipes.delete(pipeObj);
        if (decoder && emitter.listenerCount('data') > 0) {
          const tail = decoder.decode();
          if (tail) { try { emitter.emit('data', tail); } catch {} }
        }
        while (waiters.length > 0) {
          const w = waiters.shift();
          w({ done: true, value: undefined });
        }
        try { emitter.emit('end'); } catch {}
        try { emitter.emit('close'); } catch {}
      },
    };
    if (!closed) _activePipes.add(pipeObj);

    const readNext = () => {
      if (queue.length > 0) return Promise.resolve({ done: false, value: queue.shift() });
      if (pipeObj.closed) return Promise.resolve({ done: true, value: undefined });
      return new Promise((resolve) => { waiters.push(resolve); });
    };

    const stream = {
      setEncoding: (enc) => {
        encoding = enc ? String(enc).toLowerCase() : null;
        decoder = (encoding === 'utf8' || encoding === 'utf-8') ? new TextDecoder('utf-8') : null;
        return stream;
      },
      resume: () => stream,
      pause: () => stream,
      destroy: () => { if (pipeObj.fd > 2 && !pipeObj.closed) { z.fdClose(pipeObj.fd); pipeObj.finish(); } return stream; },
      on: (ev, fn) => {
        emitter.on(ev, fn);
        if (ev === 'data' && queue.length > 0) {
          while (queue.length > 0) {
            try { emitter.emit('data', decodeChunk(queue.shift())); } catch {}
          }
        }
        if ((ev === 'end' || ev === 'close') && pipeObj.closed) {
          Promise.resolve().then(() => { try { fn(); } catch {} });
        }
        return stream;
      },
      once: (ev, fn) => { emitter.once(ev, fn); return stream; },
      off: (ev, fn) => { emitter.off(ev, fn); return stream; },
      removeListener: (ev, fn) => { emitter.removeListener(ev, fn); return stream; },
      getReader: () => ({
        read: readNext,
        releaseLock() {},
        cancel: async () => { if (pipeObj.fd > 2 && !pipeObj.closed) { z.fdClose(pipeObj.fd); pipeObj.finish(); } },
      }),
      [Symbol.asyncIterator]: () => ({ next: readNext }),
    };
    return { stream, pipeObj };
  }

  function collectEnvObject(envObj) {
    if (!envObj || typeof envObj !== 'object') return undefined;
    const out = {};
    for (const k of Object.keys(envObj)) {
      const v = envObj[k];
      if (v !== undefined && v !== null) out[k] = String(v);
    }
    return out;
  }

  function spawnAsyncCore(argv, opts = {}) {
    const stdio = opts.stdio;
    let stdinMode = opts.stdin || 'inherit';
    let stdoutMode = opts.stdout || 'inherit';
    let stderrMode = opts.stderr || 'inherit';
    if (typeof stdio === 'string') {
      stdinMode = stdio; stdoutMode = stdio; stderrMode = stdio;
    } else if (Array.isArray(stdio)) {
      if (stdio[0]) stdinMode = stdio[0];
      if (stdio[1]) stdoutMode = stdio[1];
      if (stdio[2]) stderrMode = stdio[2];
    }

    if (opts.detached && stdoutMode === 'ignore' && stderrMode === 'ignore') {
      const pid = z.procSpawnDetached(JSON.stringify(argv.map(String)), JSON.stringify({ cwd: opts.cwd || null }));
      const em = new EventEmitter();
      const child = {
        pid,
        exitCode: null,
        stdout: null,
        stderr: null,
        exited: Promise.resolve(0),
        unref() {},
        kill: (sig = 'SIGTERM') => z.procKill(pid, parseSignal(sig)),
        on: (ev, fn) => { em.on(ev, fn); return child; },
        once: (ev, fn) => { if (ev === 'spawn') Promise.resolve().then(fn); else em.once(ev, fn); return child; },
        off: (ev, fn) => { em.off(ev, fn); return child; },
      };
      return child;
    }

    const spawnPayload = {
      cwd: opts.cwd || null,
      env: collectEnvObject(opts.env),
      stdin: stdinMode,
      stdout: stdoutMode,
      stderr: stderrMode,
      detached: Boolean(opts.detached),
    };
    const info = JSON.parse(z.procSpawnAsync(JSON.stringify(argv.map(String)), JSON.stringify(spawnPayload)));
    const outPipe = info.stdoutFd >= 0 ? createPipeStream(info.stdoutFd) : null;
    const errPipe = info.stderrFd >= 0 ? createPipeStream(info.stderrFd) : null;
    const em = new EventEmitter();
    let resolveExit;
    const exited = new Promise((res) => { resolveExit = res; });
    const entry = {
      pid: info.pid,
      refd: true,
      done: false,
      exitCode: null,
      outPipe: outPipe ? outPipe.pipeObj : null,
      errPipe: errPipe ? errPipe.pipeObj : null,
      finish(code) {
        if (entry.done) return;
        entry.done = true;
        entry.exitCode = code;
        child.exitCode = code;
        _activeChildren.delete(entry);
        // Drain any remaining buffered pipe bytes before signaling close.
        for (const p of [entry.outPipe, entry.errPipe]) {
          if (p && !p.closed) {
            while (true) {
              const b64 = z.fdReadBase64(p.fd, 0);
              if (b64 === null) { p.finish(); break; }
              if (b64.length === 0) break;
              p.pushChunk(Buffer.from(b64, 'base64'));
            }
            if (!p.closed) { z.fdClose(p.fd); p.finish(); }
          }
        }
        resolveExit(code);
        try { em.emit('exit', code, null); } catch {}
        try { em.emit('close', code, null); } catch {}
      },
    };
    _activeChildren.add(entry);

    const child = {
      pid: info.pid,
      exitCode: null,
      stdout: outPipe ? outPipe.stream : null,
      stderr: errPipe ? errPipe.stream : null,
      exited,
      unref() { entry.refd = false; },
      kill: (sig = 'SIGTERM') => z.procKill(info.pid, parseSignal(sig)),
      on: (ev, fn) => {
        em.on(ev, fn);
        if ((ev === 'exit' || ev === 'close') && entry.done) Promise.resolve().then(() => fn(entry.exitCode, null));
        return child;
      },
      once: (ev, fn) => {
        if (ev === 'spawn') Promise.resolve().then(fn);
        else if ((ev === 'exit' || ev === 'close') && entry.done) Promise.resolve().then(() => fn(entry.exitCode, null));
        else em.once(ev, fn);
        return child;
      },
      off: (ev, fn) => { em.off(ev, fn); return child; },
    };
    return child;
  }

  z.setEventTick((sigNum) => {
    let didWork = false;
    if (sigNum && sigNum !== 0) {
      const sigName = SIGNAL_NAMES[sigNum];
      if (sigName && _procEmitter.listenerCount(sigName) > 0) {
        didWork = true;
        try { _procEmitter.emit(sigName); } catch {}
      } else {
        procObj.exit(128 + sigNum);
      }
    }

    // 1. Poll open pipes for incoming stdout/stderr/stdin bytes.
    for (const p of [..._activePipes]) {
      if (p.closed) { _activePipes.delete(p); continue; }
      for (let reads = 0; reads < 8; reads++) {
        const b64 = z.fdReadBase64(p.fd, 0);
        if (b64 === null) { didWork = true; p.finish(); break; }
        if (b64.length === 0) break;
        didWork = true;
        p.pushChunk(Buffer.from(b64, 'base64'));
      }
    }

    // 2. Poll active child processes for exit.
    for (const c of [..._activeChildren]) {
      if (c.done) { _activeChildren.delete(c); continue; }
      const code = z.procWait(c.pid, true);
      if (code !== null && code !== undefined) {
        didWork = true;
        c.finish(code);
      }
    }

    // 3. Poll native async HTTP/TLS fetches.
    for (const [fid, fjob] of [..._activeFetches.entries()]) {
      const raw = z.httpFetchPoll(fid);
      if (raw !== null && raw !== undefined) {
        _activeFetches.delete(fid);
        didWork = true;
        try { fjob.finish(JSON.parse(raw)); } catch (err) { fjob.reject(err); }
      }
    }

    // 4. Fire due timers.
    const now = Date.now();
    for (const [id, t] of [..._timers.entries()]) {
      if (!_timers.has(id)) continue;
      if (now >= t.dueAt) {
        if (t.interval > 0) {
          t.dueAt = now + t.interval;
        } else {
          _timers.delete(id);
        }
        didWork = true;
        try { if (typeof t.fn === 'function') t.fn(...t.args); } catch {}
      }
    }

    let hasWork = didWork || _activePipes.size > 0 || _activeFetches.size > 0;
    if (!hasWork) {
      for (const t of _timers.values()) {
        if (t.refd) { hasWork = true; break; }
      }
    }
    if (!hasWork) {
      for (const c of _activeChildren) {
        if (c.refd && !c.done) { hasWork = true; break; }
      }
    }
    return hasWork;
  });

  // --- node:child_process + Bun.spawn / Bun.spawnSync ---
  function spawnSyncImpl(argv, opts = {}) {
    const raw = z.procSpawnSync(JSON.stringify(argv.map(String)), JSON.stringify({ cwd: opts.cwd || null }));
    const res = JSON.parse(raw);
    return {
      exitCode: res.exitCode,
      success: res.exitCode === 0,
      stdout: Buffer.from(res.stdout, 'utf8'),
      stderr: Buffer.from(res.stderr, 'utf8'),
    };
  }
  const childProcessMod = {
    spawnSync: (cmd, args = [], opts = {}) => {
      const r = spawnSyncImpl([cmd, ...args], opts);
      return { status: r.exitCode, stdout: r.stdout, stderr: r.stderr };
    },
    execSync: (cmd, opts = {}) => {
      const r = spawnSyncImpl(['/bin/sh', '-c', String(cmd)], opts);
      if (r.exitCode !== 0) throw new Error(r.stderr.toString() || `Process exited ${r.exitCode}`);
      return opts && opts.encoding ? r.stdout.toString(opts.encoding) : r.stdout;
    },
    execFileSync: (cmd, args = [], opts = {}) => {
      const r = spawnSyncImpl([cmd, ...args], opts);
      if (r.exitCode !== 0) throw new Error(r.stderr.toString() || `Process exited ${r.exitCode}`);
      return opts.encoding ? r.stdout.toString(opts.encoding) : r.stdout;
    },
    execFile: (cmd, args, opts, cb) => {
      if (typeof opts === 'function') { cb = opts; opts = {}; }
      const r = spawnSyncImpl([cmd, ...(args || [])], opts || {});
      if (cb) cb(r.exitCode === 0 ? null : new Error(r.stderr.toString()), r.stdout.toString(), r.stderr.toString());
    },
    spawn: (cmd, args = [], opts = {}) => spawnAsyncCore([cmd, ...args], opts),
  };
  childProcessMod.default = childProcessMod;

  // Allow `new Response(Bun.file(p), init)` to carry the raw file path so the
  // Zig HTTP server streams binary/static files directly from disk with zero
  // UTF-8 mangling.
  const NativeResponse = globalThis.Response;
  globalThis.Response = class ZigJsResponse extends NativeResponse {
    constructor(body, init) {
      if (body && typeof body === 'object' && typeof body.__zigjsFilePath === 'string') {
        super('', init);
        this.__zigjsFilePath = body.__zigjsFilePath;
      } else if (body && typeof body === 'object' && (typeof body.getReader === 'function' || typeof body[Symbol.asyncIterator] === 'function')) {
        super('', init);
        this.__zigjsStream = body;
      } else {
        super(body, init);
      }
    }
    async text() {
      if (this.__zigjsStream) return readStreamText(this.__zigjsStream);
      if (this.__zigjsFilePath) return z.fsReadFile(this.__zigjsFilePath);
      return super.text();
    }
    async json() {
      if (this.__zigjsStream || this.__zigjsFilePath) return JSON.parse(await this.text());
      return super.json();
    }
    async arrayBuffer() {
      if (this.__zigjsStream) {
        const b = Buffer.from(await readStreamText(this.__zigjsStream), 'utf8');
        return b.buffer.slice(b.byteOffset, b.byteOffset + b.byteLength);
      }
      if (this.__zigjsFilePath) {
        const b = fsMod.readFileSync(this.__zigjsFilePath);
        return b.buffer.slice(b.byteOffset, b.byteOffset + b.byteLength);
      }
      return super.arrayBuffer();
    }
  };
  globalThis.Response.json = (data, init = {}) => {
    const hdrs = new Headers(init.headers || {});
    if (!hdrs.has('content-type')) hdrs.set('content-type', 'application/json; charset=utf-8');
    return new globalThis.Response(JSON.stringify(data), { ...init, headers: hdrs });
  };
  globalThis.Response.redirect = (url, status = 302) => new globalThis.Response('', { status, headers: { location: String(url) } });

  // --- Bun global ---
  globalThis.Bun = {
    version: '1.4.4-zigjs',
    sleep: (ms) => new Promise((resolve) => { setTimeout(resolve, Math.max(0, Number(ms) || 0)); }),
    stdin: {
      stream: () => createPipeStream(0).stream,
    },
    file: (filePath) => ({
      __zigjsFilePath: String(filePath),
      exists: async () => fsMod.existsSync(filePath),
      text: async () => z.fsReadFile(String(filePath)),
      json: async () => JSON.parse(z.fsReadFile(String(filePath))),
      arrayBuffer: async () => {
        const buf = fsMod.readFileSync(String(filePath));
        return buf.buffer.slice(buf.byteOffset, buf.byteOffset + buf.byteLength);
      },
    }),
    stdout: { __zigjsFd: 1 },
    stderr: { __zigjsFd: 2 },
    write: async (filePath, data) => {
      if (filePath && typeof filePath === 'object' && filePath.__zigjsFd === 1) {
        const str = typeof data === 'string' ? data : Buffer.from(data).toString('utf8');
        z.writeStdout(str);
        return str.length;
      }
      if (filePath && typeof filePath === 'object' && filePath.__zigjsFd === 2) {
        const str = typeof data === 'string' ? data : Buffer.from(data).toString('utf8');
        z.writeStderr(str);
        return str.length;
      }
      if (typeof data === 'string') {
        z.fsWriteFile(String(filePath), data);
        return data.length;
      }
      const buf = ArrayBuffer.isView(data) ? data : Buffer.from(data);
      z.fsWriteFrom(String(filePath), buf, 0, buf.byteLength, false);
      return buf.byteLength;
    },
    spawnSync: (cmd, opts) => {
      const argv = Array.isArray(cmd) ? cmd : (cmd && cmd.cmd ? cmd.cmd : []);
      return spawnSyncImpl(argv, Array.isArray(cmd) ? opts : cmd);
    },
    spawn: (cmd, opts = {}) => {
      const argv = Array.isArray(cmd) ? cmd : (cmd && cmd.cmd ? cmd.cmd : []);
      const mergedOpts = Array.isArray(cmd) ? opts : cmd;
      return spawnAsyncCore(argv, mergedOpts || {});
    },
    CryptoHasher: class {
      constructor(alg) { this._h = cryptoMod.createHash(alg); }
      update(d) { this._h.update(d); return this; }
      digest(enc) { return this._h.digest(enc); }
    },
    which: (bin) => {
      const r = spawnSyncImpl(['which', '--', String(bin)], {});
      return r.exitCode === 0 ? r.stdout.toString().trim() || null : null;
    },
    serve: (options) => {
      const hostname = options.hostname || '127.0.0.1';
      const port = Number(options.port ?? 0) | 0;
      const fetchFn = options.fetch;
      if (typeof fetchFn !== 'function') throw new Error('Bun.serve requires a fetch(req) handler');
      const serverHandle = z.httpServe(hostname, port, (reqId, method, rawPath, headersJson, body) => {
        const url = `http://${hostname}:${serverHandle.port}${rawPath}`;
        const hdrs = new Headers(JSON.parse(headersJson || '{}'));
        const reqInit = { method, headers: hdrs };
        if (method !== 'GET' && method !== 'HEAD' && body && body.length > 0) reqInit.body = body;
        const req = new Request(url, reqInit);
        Promise.resolve(fetchFn(req)).then(async (resp) => {
          const outHeaders = {};
          if (resp && resp.headers && typeof resp.headers.forEach === 'function') {
            resp.headers.forEach((v, k) => { outHeaders[k] = v; });
          }
          if (resp && typeof resp.__zigjsFilePath === 'string') {
            z.httpFinish(reqId, JSON.stringify({ status: resp.status || 200, headers: outHeaders, filePath: resp.__zigjsFilePath }));
            return;
          }
          const respBody = resp && typeof resp.text === 'function' ? await resp.text() : '';
          z.httpFinish(reqId, JSON.stringify({ status: (resp && resp.status) || 200, headers: outHeaders, body: respBody }));
        }).catch((err) => {
          z.httpFinish(reqId, JSON.stringify({ status: 500, headers: { 'content-type': 'text/plain' }, body: String(err) }));
        });
      });
      serverHandle.url = new URL(`http://${hostname}:${serverHandle.port}/`);
      return serverHandle;
    },
  };

  // --- Native non-blocking Zig HTTP/TLS fetch (App Sandbox safe, zero curl) ---
  globalThis.fetch = (input, init = {}) => {
    const url = typeof input === 'string' ? input : (input && input.url ? input.url : String(input));
    const method = (init && init.method) || 'GET';
    const headersObj = {};
    if (init && init.headers) {
      const entries = typeof init.headers.entries === 'function' ? [...init.headers.entries()] : Object.entries(init.headers);
      for (const [k, v] of entries) headersObj[String(k)] = String(v);
    }
    const bodyPath = pathMod.join(z.osTmpdir(), `zigjs-fetch-${z.cryptoRandomBytesHex(8)}.body`);
    const payload = {
      url,
      method,
      headers: headersObj,
      body: init && init.body !== undefined && init.body !== null ? String(init.body) : undefined,
      bodyPath,
    };
    const fetchId = z.httpFetchStart(JSON.stringify(payload));
    return new Promise((resolve, reject) => {
      _activeFetches.set(fetchId, {
        reject(err) {
          try { if (fsMod.existsSync(bodyPath)) z.fsUnlink(bodyPath); } catch {}
          reject(err);
        },
        finish(res) {
          if (!res.ok) {
            try { if (fsMod.existsSync(bodyPath)) z.fsUnlink(bodyPath); } catch {}
            reject(new Error(res.error || 'fetch failed'));
            return;
          }
          const status = res.status || 200;
          const totalSize = res.size || 0;
          const hdrs = new Headers(res.headers || {});
          let cleaned = false;
          const cleanup = () => {
            if (cleaned) return;
            cleaned = true;
            try { if (fsMod.existsSync(bodyPath)) z.fsUnlink(bodyPath); } catch {}
          };
          const readAllBytes = () => {
            try {
              if (!fsMod.existsSync(bodyPath) || totalSize === 0) return Buffer.alloc(0);
              const out = Buffer.allocUnsafe(totalSize);
              const n = z.fsReadInto(bodyPath, 0, out, 0, totalSize);
              return n === totalSize ? out : out.subarray(0, n);
            } finally {
              cleanup();
            }
          };
          const CHUNK = 65536;
          const bodyStream = {
            getReader() {
              let offset = 0;
              return {
                async read() {
                  if (offset >= totalSize || cleaned) {
                    cleanup();
                    return { done: true, value: undefined };
                  }
                  const toRead = Math.min(CHUNK, totalSize - offset);
                  const buf = Buffer.allocUnsafe(toRead);
                  const n = z.fsReadInto(bodyPath, offset, buf, 0, toRead);
                  if (n <= 0) {
                    cleanup();
                    return { done: true, value: undefined };
                  }
                  offset += n;
                  if (offset >= totalSize) cleanup();
                  return { done: false, value: n === toRead ? buf : buf.subarray(0, n) };
                },
                releaseLock() {},
                async cancel() { cleanup(); },
              };
            },
            [Symbol.asyncIterator]() {
              const reader = this.getReader();
              return { next: () => reader.read() };
            },
          };
          resolve({
            ok: status >= 200 && status < 300,
            status,
            statusText: status >= 200 && status < 300 ? 'OK' : '',
            headers: hdrs,
            url,
            body: bodyStream,
            text: async () => readAllBytes().toString('utf8'),
            json: async () => JSON.parse(readAllBytes().toString('utf8')),
            bytes: async () => new Uint8Array(readAllBytes()),
            arrayBuffer: async () => {
              const b = readAllBytes();
              return b.buffer.slice(b.byteOffset, b.byteOffset + b.byteLength);
            },
          });
        },
      });
    });
  };

  async function readStreamText(s) {
    if (s === null || s === undefined) return '';
    if (typeof s === 'string') return s;
    const dec = new TextDecoder();
    if (typeof s.getReader === 'function') {
      const reader = s.getReader();
      const parts = [];
      while (true) {
        const { done, value } = await reader.read();
        if (done) break;
        if (value) parts.push(typeof value === 'string' ? value : dec.decode(value, { stream: true }));
      }
      parts.push(dec.decode());
      return parts.join('');
    }
    if (typeof s[Symbol.asyncIterator] === 'function') {
      const parts = [];
      for await (const chunk of s) {
        parts.push(typeof chunk === 'string' ? chunk : dec.decode(chunk, { stream: true }));
      }
      parts.push(dec.decode());
      return parts.join('');
    }
    return String(s);
  }

  // --- Built-in module registry for bundled apps ---
  const builtins = {
    'node:fs': fsMod, 'fs': fsMod,
    'node:fs/promises': fsMod.promises, 'fs/promises': fsMod.promises,
    'node:path': pathMod, 'path': pathMod,
    'node:os': osMod, 'os': osMod,
    'node:process': procObj, 'process': procObj,
    'node:crypto': cryptoMod, 'crypto': cryptoMod,
    'node:child_process': childProcessMod, 'child_process': childProcessMod,
    'node:events': eventsMod, 'events': eventsMod,
    'bun:sqlite': sqliteMod,
    'bun:ffi': { dlopen: () => { throw new Error('bun:ffi unavailable in zig-js-runtime'); }, CString: String, FFIType: {}, ptr: (x) => x },
    'node:stream/consumers': { text: readStreamText },
    'stream/consumers': { text: readStreamText },
    'node:url': { fileURLToPath: (u) => String(u).replace(/^file:\/\//, ''), pathToFileURL: (p) => new URL('file://' + p) },
    'url': { fileURLToPath: (u) => String(u).replace(/^file:\/\//, ''), pathToFileURL: (p) => new URL('file://' + p) },
    'node:util': { promisify: (fn) => (...args) => new Promise((res, rej) => fn(...args, (e, v) => e ? rej(e) : res(v))) },
    'util': { promisify: (fn) => (...args) => new Promise((res, rej) => fn(...args, (e, v) => e ? rej(e) : res(v))) },
    'node:zlib': {
      deflateRawSync: () => { throw new Error('node:zlib.deflateRawSync is not implemented in zig-js-runtime'); },
      inflateRawSync: () => { throw new Error('node:zlib.inflateRawSync is not implemented in zig-js-runtime'); },
    },
    'zlib': {
      deflateRawSync: () => { throw new Error('node:zlib.deflateRawSync is not implemented in zig-js-runtime'); },
      inflateRawSync: () => { throw new Error('node:zlib.inflateRawSync is not implemented in zig-js-runtime'); },
    },
  };
  globalThis.__zigjs_require = (spec) => {
    if (Object.prototype.hasOwnProperty.call(builtins, spec)) return builtins[spec];
    throw new Error(`zig-js-runtime: unsupported built-in module "${spec}"`);
  };
})();
