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
  procObj.exit = (code = 0) => z.exit(Number(code) | 0);
  procObj.stdout = { write: (s) => { z.writeStdout(String(s)); return true; } };
  procObj.stderr = { write: (s) => { z.writeStderr(String(s)); return true; } };
  procObj.on = () => procObj;
  procObj.once = () => procObj;
  procObj.off = () => procObj;
  procObj.removeListener = () => procObj;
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
      includes(val) {
        const needle = typeof val === 'string' ? BufferPolyfill.from(val) : val;
        if (!needle.length) return true;
        outer: for (let i = 0; i <= this.length - needle.length; i++) {
          for (let j = 0; j < needle.length; j++) if (this[i + j] !== needle[j]) continue outer;
          return true;
        }
        return false;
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
  const fsMod = {
    existsSync: (p) => z.fsExists(String(p)),
    readFileSync: (p, opts) => {
      const enc = typeof opts === 'string' ? opts : opts?.encoding;
      if (enc) return z.fsReadFile(String(p));
      return Buffer.from(z.fsReadFileBase64(String(p)), 'base64');
    },
    writeFileSync: (p, data) => {
      if (typeof data === 'string') {
        z.fsWriteFile(String(p), data);
      } else {
        z.fsWriteFileBase64(String(p), Buffer.from(data).toString('base64'), false);
      }
    },
    appendFileSync: (p, data) => {
      if (typeof data === 'string') {
        z.fsAppendFile(String(p), data);
      } else {
        z.fsWriteFileBase64(String(p), Buffer.from(data).toString('base64'), true);
      }
    },
    mkdirSync: (p, opts) => z.fsMkdir(String(p), Boolean(opts && opts.recursive)),
    rmSync: (p, opts) => z.fsRm(String(p), Boolean(opts && opts.recursive), Boolean(opts && opts.force)),
    unlinkSync: (p) => z.fsUnlink(String(p)),
    renameSync: (a, b) => z.fsRename(String(a), String(b)),
    copyFileSync: (a, b) => z.fsCopyFile(String(a), String(b)),
    chmodSync: (p, mode) => z.fsChmod(String(p), Number(mode)),
    realpathSync: (p) => z.fsRealpath(String(p)),
    statSync: (p) => wrapStat(z.fsStat(String(p), false)),
    lstatSync: (p) => wrapStat(z.fsStat(String(p), true)),
    accessSync: (p) => { if (!z.fsExists(String(p))) throw new Error(`ENOENT: ${p}`); },
    mkdtempSync: (prefix) => {
      const dir = String(prefix) + z.cryptoRandomBytesHex(6);
      z.fsMkdir(dir, true);
      return dir;
    },
    constants: { F_OK: 0, R_OK: 4, W_OK: 2, X_OK: 1 },
    openSync: (p) => {
      const content = Buffer.from(z.fsReadFileBase64(String(p)), 'base64');
      const id = ++_nextFd;
      _openFds.set(id, { buf: content, pos: 0 });
      return id;
    },
    readSync: (fd, buf, offset, length, position) => {
      const entry = _openFds.get(fd);
      if (!entry) return 0;
      const start = position === null || position === undefined ? entry.pos : position;
      if (start >= entry.buf.length) return 0;
      const count = Math.min(length, entry.buf.length - start);
      buf.set(entry.buf.subarray(start, start + count), offset);
      entry.pos = start + count;
      return count;
    },
    closeSync: (fd) => { _openFds.delete(fd); },
    watch: () => ({ close() {} }),
    readdirSync: (p, opts) => {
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
    },
  };
  fsMod.promises = {
    readFile: async (p, o) => fsMod.readFileSync(p, o),
    writeFile: async (p, d) => fsMod.writeFileSync(p, d),
    mkdir: async (p, o) => fsMod.mkdirSync(p, o),
    rm: async (p, o) => fsMod.rmSync(p, o),
    unlink: async (p) => fsMod.unlinkSync(p),
    rename: async (a, b) => fsMod.renameSync(a, b),
    copyFile: async (a, b) => fsMod.copyFileSync(a, b),
    readdir: async (p, o) => fsMod.readdirSync(p, o),
    stat: async (p) => fsMod.statSync(p),
    lstat: async (p) => fsMod.lstatSync(p),
    realpath: async (p) => fsMod.realpathSync(p),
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
    loadavg: () => [0, 0, 0],
    cpus: () => Array.from({ length: Math.max(1, z.osCpuCount()) }, () => ({
      model: 'Apple Silicon',
      speed: 3200,
      times: { user: 1000, nice: 0, sys: 500, idle: 8500, irq: 0 },
    })),
    userInfo: () => ({ username: procObj.env.USER || 'user', homedir: z.osHomedir() }),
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
    createHash: (alg) => {
      if (String(alg).toLowerCase() !== 'sha256') throw new Error(`Unsupported hash algorithm: ${alg}`);
      const parts = [];
      let allStrings = true;
      return {
        update(data) {
          if (typeof data === 'string') {
            parts.push(data);
          } else {
            allStrings = false;
            parts.push(Buffer.from(data));
          }
          return this;
        },
        digest(enc = 'hex') {
          const hex = allStrings
            ? z.cryptoSha256Hex(parts.join(''))
            : z.cryptoSha256Base64(Buffer.concat(parts.map((p) => (typeof p === 'string' ? Buffer.from(p, 'utf8') : p))).toString('base64'));
          return enc === 'hex' ? hex : Buffer.from(hex, 'hex');
        },
      };
    },
  };
  cryptoMod.default = cryptoMod;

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
    spawn: (cmd, args = [], opts = {}) => {
      const pid = z.procSpawnDetached(JSON.stringify([cmd, ...args].map(String)), JSON.stringify({ cwd: opts.cwd || null }));
      return { pid, unref() {}, kill: (sig = 15) => z.procKill(pid, sig), once: (ev, fn) => { if (ev === 'spawn' && fn) fn(); } };
    },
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
      } else {
        super(body, init);
      }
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
    sleep: async (ms) => { z.sleepMs(Number(ms) | 0); },
    file: (filePath) => ({
      __zigjsFilePath: String(filePath),
      exists: async () => fsMod.existsSync(filePath),
      text: async () => z.fsReadFile(String(filePath)),
      json: async () => JSON.parse(z.fsReadFile(String(filePath))),
      arrayBuffer: async () => {
        const buf = Buffer.from(z.fsReadFileBase64(String(filePath)), 'base64');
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
      const buf = Buffer.from(data);
      z.fsWriteFileBase64(String(filePath), buf.toString('base64'), false);
      return buf.byteLength;
    },
    spawnSync: (cmd, opts) => {
      const argv = Array.isArray(cmd) ? cmd : (cmd && cmd.cmd ? cmd.cmd : []);
      return spawnSyncImpl(argv, Array.isArray(cmd) ? opts : cmd);
    },
    spawn: (cmd, opts = {}) => {
      const argv = Array.isArray(cmd) ? cmd : (cmd && cmd.cmd ? cmd.cmd : []);
      const r = spawnSyncImpl(argv, opts);
      return {
        exited: Promise.resolve(r.exitCode),
        exitCode: r.exitCode,
        stdout: new ReadableStream({ start(c) { c.enqueue(r.stdout); c.close(); } }),
        stderr: new ReadableStream({ start(c) { c.enqueue(r.stderr); c.close(); } }),
        kill() {},
      };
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
      const serverHandle = z.httpServe(hostname, port, (method, rawPath, headersJson, body) => {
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
            z.httpFinish(JSON.stringify({ status: resp.status || 200, headers: outHeaders, filePath: resp.__zigjsFilePath }));
            return;
          }
          const respBody = resp && typeof resp.text === 'function' ? await resp.text() : '';
          z.httpFinish(JSON.stringify({ status: (resp && resp.status) || 200, headers: outHeaders, body: respBody }));
        }).catch((err) => {
          z.httpFinish(JSON.stringify({ status: 500, headers: { 'content-type': 'text/plain' }, body: String(err) }));
        });
      });
      serverHandle.url = new URL(`http://${hostname}:${serverHandle.port}/`);
      return serverHandle;
    },
  };

  // --- EventEmitter ---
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

  // --- Timers & fetch ---
  let _nextTimer = 1;
  const _cancelledTimers = new Set();
  globalThis.setTimeout = (fn, _delay, ...args) => {
    const id = _nextTimer++;
    Promise.resolve().then(() => {
      if (_cancelledTimers.delete(id)) return;
      try { if (typeof fn === 'function') fn(...args); } catch {}
    });
    return id;
  };
  globalThis.clearTimeout = (id) => { if (id !== undefined && id !== null) _cancelledTimers.add(id); };
  globalThis.setInterval = () => _nextTimer++;
  globalThis.clearInterval = (id) => { if (id !== undefined && id !== null) _cancelledTimers.add(id); };

  globalThis.fetch = async (input, init = {}) => {
    const url = typeof input === 'string' ? input : (input && input.url ? input.url : String(input));
    const method = (init && init.method) || 'GET';
    const args = ['curl', '-sS', '-i', '-X', method];
    if (init && init.headers) {
      const entries = typeof init.headers.entries === 'function' ? [...init.headers.entries()] : Object.entries(init.headers);
      for (const [k, v] of entries) args.push('-H', `${k}: ${v}`);
    }
    if (init && init.body) args.push('--data-raw', String(init.body));
    // `--` prevents a URL starting with `-` from injecting arbitrary curl flags.
    args.push('--', url);
    const r = spawnSyncImpl(args, {});
    if (r.exitCode !== 0) throw new Error(`fetch failed: ${r.stderr.toString().trim()}`);
    const raw = r.stdout.toString('utf8');
    // Skip interim responses (e.g. HTTP/1.1 100 Continue) to locate the final header block.
    let offset = 0;
    let hdrPart = '';
    let bodyPart = raw;
    while (true) {
      const sep = raw.indexOf('\r\n\r\n', offset);
      if (sep < 0) break;
      const candidate = raw.slice(offset, sep);
      if (!candidate.startsWith('HTTP/')) break;
      hdrPart = candidate;
      bodyPart = raw.slice(sep + 4);
      offset = sep + 4;
      if (!raw.slice(offset).startsWith('HTTP/')) break;
    }
    const statusMatch = hdrPart.match(/^HTTP\/\S+\s+(\d+)/);
    const status = statusMatch ? parseInt(statusMatch[1], 10) : 200;
    const hdrs = new Headers();
    for (const line of hdrPart.split('\r\n').slice(1)) {
      const idx = line.indexOf(':');
      if (idx > 0) hdrs.set(line.slice(0, idx).trim(), line.slice(idx + 1).trim());
    }
    return new Response(bodyPart, { status, headers: hdrs });
  };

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
    'node:stream/consumers': { text: async (s) => (typeof s === 'string' ? s : String(s ?? '')) },
    'stream/consumers': { text: async (s) => (typeof s === 'string' ? s : String(s ?? '')) },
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
