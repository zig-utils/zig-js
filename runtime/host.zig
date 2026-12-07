//! Native POSIX + SQLite3 + HTTP/1.1 host bindings for `zig-js-runtime`.
//!
//! Keeps zero third-party native dependencies — links only libc and the OS's
//! system `libsqlite3`, so a stripped `ReleaseSmall -Dslim=true` runtime
//! executable weighs ~4.5 MB (compared to ~86 MB for `bun build --compile`).

const std = @import("std");
const builtin = @import("builtin");
const js = @import("js");

const posix = std.c;

// Direct `extern "c"` declarations avoid `@cImport` (removed in Zig 0.18) and
// link cleanly against macOS/POSIX libc + system `/usr/lib/libsqlite3.dylib`.
const Sqlite3 = opaque {};
const Sqlite3Stmt = opaque {};
const SQLITE_OK: c_int = 0;
const SQLITE_ROW: c_int = 100;
const SQLITE_DONE: c_int = 101;
const SQLITE_INTEGER: c_int = 1;
const SQLITE_FLOAT: c_int = 2;
const SQLITE_TEXT: c_int = 3;
const SQLITE_BLOB: c_int = 4;
const SQLITE_TRANSIENT: usize = @bitCast(@as(isize, -1));

extern "c" fn sqlite3_open(filename: [*:0]const u8, ppDb: *?*Sqlite3) c_int;
extern "c" fn sqlite3_close(db: *Sqlite3) c_int;
extern "c" fn sqlite3_exec(db: *Sqlite3, sql: [*:0]const u8, cb: ?*const anyopaque, arg: ?*anyopaque, errmsg: *?[*:0]u8) c_int;
extern "c" fn sqlite3_free(ptr: ?*anyopaque) void;
extern "c" fn sqlite3_prepare_v2(db: *Sqlite3, sql: [*:0]const u8, nByte: c_int, ppStmt: *?*Sqlite3Stmt, pzTail: ?*?[*:0]const u8) c_int;
extern "c" fn sqlite3_finalize(stmt: *Sqlite3Stmt) c_int;
extern "c" fn sqlite3_step(stmt: *Sqlite3Stmt) c_int;
extern "c" fn sqlite3_bind_null(stmt: *Sqlite3Stmt, col: c_int) c_int;
extern "c" fn sqlite3_bind_int(stmt: *Sqlite3Stmt, col: c_int, val: c_int) c_int;
extern "c" fn sqlite3_bind_int64(stmt: *Sqlite3Stmt, col: c_int, val: i64) c_int;
extern "c" fn sqlite3_bind_double(stmt: *Sqlite3Stmt, col: c_int, val: f64) c_int;
extern "c" fn sqlite3_bind_text(stmt: *Sqlite3Stmt, col: c_int, val: [*]const u8, n: c_int, destructor: usize) c_int;
extern "c" fn sqlite3_column_count(stmt: *Sqlite3Stmt) c_int;
extern "c" fn sqlite3_column_name(stmt: *Sqlite3Stmt, col: c_int) ?[*:0]const u8;
extern "c" fn sqlite3_column_type(stmt: *Sqlite3Stmt, col: c_int) c_int;
extern "c" fn sqlite3_column_int64(stmt: *Sqlite3Stmt, col: c_int) i64;
extern "c" fn sqlite3_column_double(stmt: *Sqlite3Stmt, col: c_int) f64;
extern "c" fn sqlite3_column_text(stmt: *Sqlite3Stmt, col: c_int) ?[*]const u8;
extern "c" fn sqlite3_column_blob(stmt: *Sqlite3Stmt, col: c_int) ?[*]const u8;
extern "c" fn sqlite3_column_bytes(stmt: *Sqlite3Stmt, col: c_int) c_int;
extern "c" fn sqlite3_changes(db: *Sqlite3) c_int;
extern "c" fn sqlite3_last_insert_rowid(db: *Sqlite3) i64;
extern "c" fn sqlite3_errmsg(db: *Sqlite3) [*:0]const u8;

extern "c" fn access(path: [*:0]const u8, mode: c_int) c_int;
extern "c" fn truncate(path: [*:0]const u8, length: i64) c_int;
extern "c" fn getloadavg(loadavg: [*]f64, nelem: c_int) c_int;
extern "c" fn getuid() u32;
extern "c" fn getgid() u32;
const StatFsMac = extern struct {
    f_bsize: u32,
    f_iosize: i32,
    f_blocks: u64,
    f_bfree: u64,
    f_bavail: u64,
    f_files: u64,
    f_ffree: u64,
    f_fsid: [2]i32,
    f_owner: u32,
    f_type: u32,
    f_flags: u32,
    f_fssubtype: u32,
    f_fstypename: [16]u8,
    f_mntonname: [1024]u8,
    f_mntfromname: [1024]u8,
    f_flags_ext: u32,
    f_reserved: [7]u32,
};
extern "c" fn statfs(path: [*:0]const u8, buf: *StatFsMac) c_int;
extern "c" fn chdir(path: [*:0]const u8) c_int;
extern "c" fn chmod(path: [*:0]const u8, mode: posix.mode_t) c_int;
extern "c" fn lstat(path: [*:0]const u8, buf: *posix.Stat) c_int;
extern "c" fn getcwd(buf: [*]u8, size: usize) ?[*:0]u8;
extern "c" fn gethostname(buf: [*]u8, len: usize) c_int;
extern "c" fn getpid() posix.pid_t;
extern "c" fn getppid() posix.pid_t;
extern "c" fn realpath(path: [*:0]const u8, resolved: [*]u8) ?[*:0]u8;
extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn sysconf(name: c_int) c_long;
extern "c" fn setsid() posix.pid_t;
extern "c" fn time(tloc: ?*i64) i64;
extern "c" fn inet_pton(af: c_int, src: [*:0]const u8, dst: *anyopaque) c_int;
const TimeSpec = extern struct { tv_sec: isize, tv_nsec: isize };
const SockTimeVal = extern struct { tv_sec: isize, tv_usec: if (builtin.os.tag == .macos) i32 else isize };
const PollFd = extern struct { fd: c_int, events: i16, revents: i16 };
const POLLIN: i16 = 0x0001;
extern "c" fn nanosleep(req: *const TimeSpec, rem: ?*TimeSpec) c_int;
extern "c" fn poll(fds: [*]PollFd, nfds: usize, timeout: c_int) c_int;
extern "c" fn arc4random_buf(buf: [*]u8, nbytes: usize) void;
const SigHandler = *const fn (c_int) callconv(.c) void;
extern "c" fn signal(sig: c_int, handler: SigHandler) ?SigHandler;

var g_pending_signal: std.atomic.Value(c_int) = std.atomic.Value(c_int).init(0);

fn onPosixSignal(sig: c_int) callconv(.c) void {
    g_pending_signal.store(sig, .release);
}

extern var environ: [*:null]?[*:0]u8;

const Value = js.Value;
const Interpreter = js.Interpreter;
const HostError = js.HostError;

pub const FetchJob = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    url: []u8,
    method: []u8,
    headers: []std.http.Header,
    body: ?[]u8,
    body_path: []u8,
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    ok: bool = false,
    status: u16 = 0,
    size: usize = 0,
    resp_headers_json: ?[]u8 = null,
    err_msg: ?[]u8 = null,
    thread: ?std.Thread = null,

    fn deinit(self: *FetchJob) void {
        if (self.thread) |t| {
            t.join();
            self.thread = null;
        }
        const a = self.gpa;
        a.free(self.url);
        a.free(self.method);
        for (self.headers) |h| {
            a.free(h.name);
            a.free(h.value);
        }
        a.free(self.headers);
        if (self.body) |b| a.free(b);
        a.free(self.body_path);
        if (self.resp_headers_json) |h| a.free(h);
        if (self.err_msg) |e| a.free(e);
        a.destroy(self);
    }
};

pub const RuntimeState = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    argv: []const []const u8,
    exec_path: []const u8,
    sql_dbs: std.AutoHashMapUnmanaged(u32, *Sqlite3) = .empty,
    next_sql_id: u32 = 1,
    active_server_fd: c_int = -1,
    active_server_port: u16 = 0,
    active_server_stop: bool = false,
    active_server_handler: ?*js.Context.ProtectedValue = null,
    event_tick: ?*js.Context.ProtectedValue = null,
    pending_http_clients: std.AutoHashMapUnmanaged(u32, c_int) = .empty,
    next_http_req_id: u32 = 1,
    pending_fetches: std.AutoHashMapUnmanaged(u32, *FetchJob) = .empty,
    next_fetch_id: u32 = 1,
    sha256_hashers: std.AutoHashMapUnmanaged(u32, std.crypto.hash.sha2.Sha256) = .empty,
    next_sha256_id: u32 = 1,
    context: ?*js.Context = null,

    pub fn deinit(self: *RuntimeState) void {
        var it = self.sql_dbs.valueIterator();
        while (it.next()) |db_ptr| {
            _ = sqlite3_close(db_ptr.*);
        }
        self.sql_dbs.deinit(self.gpa);
        var hc_it = self.pending_http_clients.valueIterator();
        while (hc_it.next()) |fd_ptr| {
            _ = posix.close(fd_ptr.*);
        }
        self.pending_http_clients.deinit(self.gpa);
        var pf_it = self.pending_fetches.valueIterator();
        while (pf_it.next()) |job_ptr| {
            job_ptr.*.deinit();
        }
        self.pending_fetches.deinit(self.gpa);
        self.sha256_hashers.deinit(self.gpa);
        if (self.event_tick) |tick| {
            if (self.context) |js_ctx| _ = js_ctx.unprotectValue(tick);
            self.event_tick = null;
        }
        if (self.active_server_handler) |handler| {
            if (self.context) |js_ctx| _ = js_ctx.unprotectValue(handler);
            self.active_server_handler = null;
        }
        if (self.active_server_fd >= 0) {
            _ = posix.close(self.active_server_fd);
            self.active_server_fd = -1;
        }
    }
};

var g_state: *RuntimeState = undefined;

fn interpFrom(ctx: *anyopaque) *Interpreter {
    return @ptrCast(@alignCast(ctx));
}

fn argStr(self: *Interpreter, args: []const Value, idx: usize) HostError![]const u8 {
    if (idx >= args.len or args[idx].isUndefined() or args[idx].isNull()) return "";
    return self.toStringV(args[idx]);
}

/// Safely coerce an optional numeric JS argument to integer type `T`, clamping
/// out-of-range values and returning `default` for non-finite/non-numeric inputs.
fn argInt(comptime T: type, args: []const Value, idx: usize, default: T) T {
    if (idx >= args.len or !args[idx].isNumber()) return default;
    const raw = args[idx].asNum();
    if (!std.math.isFinite(raw)) return default;
    const tr = @trunc(raw);
    const min_f: f64 = @floatFromInt(std.math.minInt(T));
    const max_f: f64 = @floatFromInt(std.math.maxInt(T));
    if (tr <= min_f) return std.math.minInt(T);
    if (tr >= max_f) return std.math.maxInt(T);
    return @intFromFloat(tr);
}

pub fn dupeZ(alloc: std.mem.Allocator, s: []const u8) ![:0]u8 {
    const out = try alloc.allocSentinel(u8, s.len, 0);
    @memcpy(out, s);
    return out;
}

fn toZ(alloc: std.mem.Allocator, s: []const u8) HostError![:0]u8 {
    return dupeZ(alloc, s) catch return error.OutOfMemory;
}

fn jsonEscapeAppend(alloc: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), s: []const u8) HostError!void {
    try out.append(alloc, '"');
    for (s) |ch| {
        switch (ch) {
            '"' => try out.appendSlice(alloc, "\\\""),
            '\\' => try out.appendSlice(alloc, "\\\\"),
            '\n' => try out.appendSlice(alloc, "\\n"),
            '\r' => try out.appendSlice(alloc, "\\r"),
            '\t' => try out.appendSlice(alloc, "\\t"),
            0x00...0x08, 0x0b, 0x0c, 0x0e...0x1f => {
                var buf: [6]u8 = undefined;
                const esc = std.fmt.bufPrint(&buf, "\\u{x:0>4}", .{ch}) catch unreachable;
                try out.appendSlice(alloc, esc);
            },
            else => try out.append(alloc, ch),
        }
    }
    try out.append(alloc, '"');
}

fn setCloexec(fd: c_int) void {
    if (fd < 0) return;
    const flags = posix.fcntl(fd, posix.F.GETFD, @as(c_int, 0));
    if (flags >= 0) {
        _ = posix.fcntl(fd, posix.F.SETFD, flags | posix.FD_CLOEXEC);
    }
}

fn writeAllFd(fd: c_int, data: []const u8) bool {
    var off: usize = 0;
    while (off < data.len) {
        const n = posix.write(fd, data.ptr + off, data.len - off);
        if (n < 0) {
            if (posix.errno(n) == .INTR) continue;
            return false;
        }
        if (n == 0) return false;
        off += @intCast(n);
    }
    return true;
}

fn writeStdoutFn(ctx: *anyopaque, _: Value, args: []const Value) HostError!Value {
    const self = interpFrom(ctx);
    const s = try argStr(self, args, 0);
    _ = writeAllFd(1, s);
    return Value.undef();
}

fn writeStderrFn(ctx: *anyopaque, _: Value, args: []const Value) HostError!Value {
    const self = interpFrom(ctx);
    const s = try argStr(self, args, 0);
    _ = writeAllFd(2, s);
    return Value.undef();
}

fn exitFn(_: *anyopaque, _: Value, args: []const Value) HostError!Value {
    const code = argInt(c_int, args, 0, 0);
    posix.exit(code);
}

fn cwdFn(ctx: *anyopaque, _: Value, _: []const Value) HostError!Value {
    const self = interpFrom(ctx);
    var buf: [4096]u8 = undefined;
    const ptr = getcwd(&buf, buf.len) orelse return Value.str("/");
    return try Value.strAlloc(self.arena, std.mem.sliceTo(ptr, 0));
}

fn chdirFn(ctx: *anyopaque, _: Value, args: []const Value) HostError!Value {
    const self = interpFrom(ctx);
    const dir = try argStr(self, args, 0);
    const dir_z = try toZ(g_state.gpa, dir);
    defer g_state.gpa.free(dir_z);
    if (chdir(dir_z.ptr) != 0) return self.throwError("Error", "chdir failed");
    return Value.undef();
}

fn pidFn(_: *anyopaque, _: Value, _: []const Value) HostError!Value {
    return Value.num(@floatFromInt(getpid()));
}

fn ppidFn(_: *anyopaque, _: Value, _: []const Value) HostError!Value {
    return Value.num(@floatFromInt(getppid()));
}

fn platformFn(_: *anyopaque, _: Value, _: []const Value) HostError!Value {
    const name = switch (builtin.os.tag) {
        .macos => "darwin",
        .linux => "linux",
        .windows => "win32",
        else => @tagName(builtin.os.tag),
    };
    return Value.str(name);
}

fn archFn(_: *anyopaque, _: Value, _: []const Value) HostError!Value {
    const name = switch (builtin.cpu.arch) {
        .aarch64 => "arm64",
        .x86_64 => "x64",
        else => @tagName(builtin.cpu.arch),
    };
    return Value.str(name);
}

fn execPathFn(ctx: *anyopaque, _: Value, _: []const Value) HostError!Value {
    const self = interpFrom(ctx);
    return try Value.strAlloc(self.arena, g_state.exec_path);
}

fn argvJsonFn(ctx: *anyopaque, _: Value, _: []const Value) HostError!Value {
    const self = interpFrom(ctx);
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(g_state.gpa);
    try out.append(g_state.gpa, '[');
    for (g_state.argv, 0..) |a, idx| {
        if (idx > 0) try out.append(g_state.gpa, ',');
        try jsonEscapeAppend(g_state.gpa, &out, a);
    }
    try out.append(g_state.gpa, ']');
    return try Value.strAlloc(self.arena, out.items);
}

fn getenvFn(ctx: *anyopaque, _: Value, args: []const Value) HostError!Value {
    const self = interpFrom(ctx);
    const key = try argStr(self, args, 0);
    const key_z = try toZ(g_state.gpa, key);
    defer g_state.gpa.free(key_z);
    const val = posix.getenv(key_z.ptr) orelse return Value.nul();
    return try Value.strAlloc(self.arena, std.mem.sliceTo(val, 0));
}

fn setenvFn(ctx: *anyopaque, _: Value, args: []const Value) HostError!Value {
    const self = interpFrom(ctx);
    const key = try argStr(self, args, 0);
    const val = try argStr(self, args, 1);
    const key_z = try toZ(g_state.gpa, key);
    defer g_state.gpa.free(key_z);
    const val_z = try toZ(g_state.gpa, val);
    defer g_state.gpa.free(val_z);
    _ = setenv(key_z.ptr, val_z.ptr, 1);
    return Value.undef();
}

fn envKeysJsonFn(ctx: *anyopaque, _: Value, _: []const Value) HostError!Value {
    const self = interpFrom(ctx);
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(g_state.gpa);
    try out.append(g_state.gpa, '[');
    var i: usize = 0;
    var first = true;
    while (environ[i]) |entry_ptr| : (i += 1) {
        const entry = std.mem.sliceTo(entry_ptr, 0);
        const eq = std.mem.indexOfScalar(u8, entry, '=') orelse continue;
        if (!first) try out.append(g_state.gpa, ',');
        first = false;
        try jsonEscapeAppend(g_state.gpa, &out, entry[0..eq]);
    }
    try out.append(g_state.gpa, ']');
    return try Value.strAlloc(self.arena, out.items);
}

// --- Filesystem (POSIX) ---

fn fsExistsFn(ctx: *anyopaque, _: Value, args: []const Value) HostError!Value {
    const self = interpFrom(ctx);
    const p = try argStr(self, args, 0);
    const pz = try toZ(g_state.gpa, p);
    defer g_state.gpa.free(pz);
    return Value.boolVal(access(pz.ptr, 0) == 0);
}

pub fn readEntireFileAlloc(alloc: std.mem.Allocator, path_str: []const u8) ![]u8 {
    const pz = try dupeZ(alloc, path_str);
    defer alloc.free(pz);
    const fd = posix.open(pz.ptr, .{ .ACCMODE = .RDONLY }, @as(posix.mode_t, 0));
    if (fd < 0) return error.FileNotFound;
    defer _ = posix.close(fd);
    var st: posix.Stat = undefined;
    if (posix.fstat(fd, &st) != 0) return error.StatFailed;
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    if (st.size > 0) try out.ensureTotalCapacity(alloc, @intCast(st.size));
    var buf: [16384]u8 = undefined;
    while (true) {
        const n = posix.read(fd, &buf, buf.len);
        if (n < 0) {
            if (posix.errno(n) == .INTR) continue;
            return error.ReadFailed;
        }
        if (n == 0) break;
        try out.appendSlice(alloc, buf[0..@intCast(n)]);
    }
    return out.toOwnedSlice(alloc);
}

fn fsReadFileFn(ctx: *anyopaque, _: Value, args: []const Value) HostError!Value {
    const self = interpFrom(ctx);
    const p = try argStr(self, args, 0);
    const bytes = readEntireFileAlloc(g_state.gpa, p) catch return self.throwError("Error", "ENOENT: cannot read file");
    defer g_state.gpa.free(bytes);
    return try Value.strAlloc(self.arena, bytes);
}

fn fsReadFileBase64Fn(ctx: *anyopaque, _: Value, args: []const Value) HostError!Value {
    const self = interpFrom(ctx);
    const p = try argStr(self, args, 0);
    const bytes = readEntireFileAlloc(g_state.gpa, p) catch return self.throwError("Error", "ENOENT: cannot read file");
    defer g_state.gpa.free(bytes);
    const enc_len = std.base64.standard.Encoder.calcSize(bytes.len);
    const enc = g_state.gpa.alloc(u8, enc_len) catch return error.OutOfMemory;
    defer g_state.gpa.free(enc);
    _ = std.base64.standard.Encoder.encode(enc, bytes);
    return try Value.strAlloc(self.arena, enc);
}

fn fsWriteFileBase64Fn(ctx: *anyopaque, _: Value, args: []const Value) HostError!Value {
    const self = interpFrom(ctx);
    const p = try argStr(self, args, 0);
    const b64 = try argStr(self, args, 1);
    const append = args.len > 2 and args[2].toBoolean();
    const dec_len = std.base64.standard.Decoder.calcSizeForSlice(b64) catch
        return self.throwError("TypeError", "Invalid base64 payload");
    const raw = g_state.gpa.alloc(u8, dec_len) catch return error.OutOfMemory;
    defer g_state.gpa.free(raw);
    std.base64.standard.Decoder.decode(raw, b64) catch
        return self.throwError("TypeError", "Invalid base64 payload");
    if (!writeFileMode(p, raw, append)) return self.throwError("Error", "EIO: failed to write file");
    return Value.undef();
}

fn writeFileMode(path_str: []const u8, data: []const u8, append: bool) bool {
    const pz = dupeZ(g_state.gpa, path_str) catch return false;
    defer g_state.gpa.free(pz);
    const fd = posix.open(pz.ptr, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .TRUNC = !append,
        .APPEND = append,
    }, @as(posix.mode_t, 0o644));
    if (fd < 0) return false;
    defer _ = posix.close(fd);
    return writeAllFd(fd, data);
}

fn fsWriteFileFn(ctx: *anyopaque, _: Value, args: []const Value) HostError!Value {
    const self = interpFrom(ctx);
    const p = try argStr(self, args, 0);
    const data = try argStr(self, args, 1);
    if (!writeFileMode(p, data, false)) return self.throwError("Error", "EIO: failed to write file");
    return Value.undef();
}

fn fsAppendFileFn(ctx: *anyopaque, _: Value, args: []const Value) HostError!Value {
    const self = interpFrom(ctx);
    const p = try argStr(self, args, 0);
    const data = try argStr(self, args, 1);
    if (!writeFileMode(p, data, true)) return self.throwError("Error", "EIO: failed to append file");
    return Value.undef();
}

fn mkdirRecursive(path_str: []const u8) bool {
    if (path_str.len == 0) return false;
    var buf: [4096]u8 = undefined;
    if (path_str.len >= buf.len) return false;
    @memcpy(buf[0..path_str.len], path_str);
    buf[path_str.len] = 0;
    var i: usize = 1;
    while (i < path_str.len) : (i += 1) {
        if (buf[i] == '/') {
            buf[i] = 0;
            _ = posix.mkdir(@ptrCast(&buf), 0o755);
            buf[i] = '/';
        }
    }
    const rc = posix.mkdir(@ptrCast(&buf), 0o755);
    return rc == 0 or access(@ptrCast(&buf), 0) == 0;
}

fn fsMkdirFn(ctx: *anyopaque, _: Value, args: []const Value) HostError!Value {
    const self = interpFrom(ctx);
    const p = try argStr(self, args, 0);
    const recursive = args.len > 1 and args[1].toBoolean();
    if (recursive) {
        if (!mkdirRecursive(p)) return self.throwError("Error", "mkdir failed");
        return Value.undef();
    }
    const pz = try toZ(g_state.gpa, p);
    defer g_state.gpa.free(pz);
    if (posix.mkdir(pz.ptr, 0o755) != 0) return self.throwError("Error", "mkdir failed");
    return Value.undef();
}

fn removeTree(path_str: []const u8) void {
    const pz = dupeZ(g_state.gpa, path_str) catch return;
    defer g_state.gpa.free(pz);
    var st: posix.Stat = undefined;
    if (lstat(pz.ptr, &st) != 0) return;
    if ((st.mode & posix.S.IFMT) == posix.S.IFDIR) {
        if (posix.opendir(pz.ptr)) |dir| {
            defer _ = posix.closedir(dir);
            while (posix.readdir(dir)) |ent| {
                const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&ent.name)), 0);
                if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
                const child = std.fmt.allocPrint(g_state.gpa, "{s}/{s}", .{ path_str, name }) catch continue;
                defer g_state.gpa.free(child);
                removeTree(child);
            }
        }
        _ = posix.rmdir(pz.ptr);
    } else {
        _ = posix.unlink(pz.ptr);
    }
}

fn fsRmFn(ctx: *anyopaque, _: Value, args: []const Value) HostError!Value {
    const self = interpFrom(ctx);
    const p = try argStr(self, args, 0);
    const recursive = args.len > 1 and args[1].toBoolean();
    const force = args.len > 2 and args[2].toBoolean();
    const pz = try toZ(g_state.gpa, p);
    defer g_state.gpa.free(pz);
    var rm_st: posix.Stat = undefined;
    if (lstat(pz.ptr, &rm_st) != 0) {
        if (force) return Value.undef();
        return self.throwError("Error", "ENOENT: path not found");
    }
    if (recursive) {
        removeTree(p);
        return Value.undef();
    }
    if (posix.unlink(pz.ptr) != 0 and posix.rmdir(pz.ptr) != 0 and !force)
        return self.throwError("Error", "rm failed");
    return Value.undef();
}

fn fsUnlinkFn(ctx: *anyopaque, _: Value, args: []const Value) HostError!Value {
    const self = interpFrom(ctx);
    const p = try argStr(self, args, 0);
    const pz = try toZ(g_state.gpa, p);
    defer g_state.gpa.free(pz);
    if (posix.unlink(pz.ptr) != 0) return self.throwError("Error", "unlink failed");
    return Value.undef();
}

fn fsRmdirFn(ctx: *anyopaque, _: Value, args: []const Value) HostError!Value {
    const self = interpFrom(ctx);
    const p = try argStr(self, args, 0);
    const pz = try toZ(g_state.gpa, p);
    defer g_state.gpa.free(pz);
    if (posix.rmdir(pz.ptr) != 0) return self.throwError("Error", "rmdir failed");
    return Value.undef();
}

fn argTypedArrayBytes(args: []const Value, idx: usize) ?[]u8 {
    if (idx >= args.len or !args[idx].isObject()) return null;
    const obj = args[idx].asObj();
    if (obj.typedArray()) |ta| {
        const ab = ta.buffer.arrayBuffer() orelse return null;
        const len = ta.currentLength() orelse return null;
        const byte_len = len * ta.kind.byteSize();
        return ab.bytes()[ta.byte_offset .. ta.byte_offset + byte_len];
    }
    if (obj.arrayBuffer()) |ab| {
        if (ab.isDetached()) return null;
        return ab.bytes();
    }
    return null;
}

/// Zero-copy read from `path` at `fileOffset` directly into a JS TypedArray/Buffer.
fn fsReadIntoFn(ctx: *anyopaque, _: Value, args: []const Value) HostError!Value {
    const self = interpFrom(ctx);
    const p = try argStr(self, args, 0);
    const file_off = argInt(u64, args, 1, 0);
    const target = argTypedArrayBytes(args, 2) orelse
        return self.throwError("TypeError", "fsReadInto requires a TypedArray or ArrayBuffer target");
    const target_off = argInt(usize, args, 3, 0);
    if (target_off >= target.len) return Value.num(0);
    const max_req = argInt(usize, args, 4, target.len - target_off);
    const to_read = @min(max_req, target.len - target_off);
    if (to_read == 0) return Value.num(0);

    const pz = try toZ(g_state.gpa, p);
    defer g_state.gpa.free(pz);
    const fd = posix.open(pz.ptr, .{ .ACCMODE = .RDONLY }, @as(posix.mode_t, 0));
    if (fd < 0) return self.throwError("Error", "ENOENT");
    defer _ = posix.close(fd);
    if (file_off > 0) {
        if (posix.lseek(fd, @intCast(file_off), posix.SEEK.SET) < 0) return Value.num(0);
    }
    var total: usize = 0;
    while (total < to_read) {
        const n = posix.read(fd, target.ptr + target_off + total, to_read - total);
        if (n < 0) {
            if (posix.errno(n) == .INTR) continue;
            break;
        }
        if (n == 0) break;
        total += @intCast(n);
    }
    return Value.num(@floatFromInt(total));
}

/// Zero-copy write from a JS TypedArray/Buffer directly to `path`.
fn fsWriteFromFn(ctx: *anyopaque, _: Value, args: []const Value) HostError!Value {
    const self = interpFrom(ctx);
    const p = try argStr(self, args, 0);
    const src = argTypedArrayBytes(args, 1) orelse
        return self.throwError("TypeError", "fsWriteFrom requires a TypedArray or ArrayBuffer source");
    const src_off = argInt(usize, args, 2, 0);
    const avail = if (src_off < src.len) src.len - src_off else 0;
    const req_len = argInt(usize, args, 3, avail);
    const to_write = @min(req_len, avail);
    const append = args.len > 4 and args[4].toBoolean();
    if (!writeFileMode(p, src[src_off .. src_off + to_write], append)) {
        return self.throwError("Error", "EIO: failed to write file");
    }
    return Value.num(@floatFromInt(to_write));
}

fn fsRenameFn(ctx: *anyopaque, _: Value, args: []const Value) HostError!Value {
    const self = interpFrom(ctx);
    const a = try toZ(g_state.gpa, try argStr(self, args, 0));
    defer g_state.gpa.free(a);
    const b = try toZ(g_state.gpa, try argStr(self, args, 1));
    defer g_state.gpa.free(b);
    if (posix.rename(a.ptr, b.ptr) != 0) return self.throwError("Error", "rename failed");
    return Value.undef();
}

fn fsCopyFileFn(ctx: *anyopaque, _: Value, args: []const Value) HostError!Value {
    const self = interpFrom(ctx);
    const src = try argStr(self, args, 0);
    const dst = try argStr(self, args, 1);
    const data = readEntireFileAlloc(g_state.gpa, src) catch return self.throwError("Error", "copyFile read failed");
    defer g_state.gpa.free(data);
    if (!writeFileMode(dst, data, false)) return self.throwError("Error", "copyFile write failed");
    return Value.undef();
}

fn fsChmodFn(ctx: *anyopaque, _: Value, args: []const Value) HostError!Value {
    const self = interpFrom(ctx);
    const p = try toZ(g_state.gpa, try argStr(self, args, 0));
    defer g_state.gpa.free(p);
    const mode = argInt(posix.mode_t, args, 1, 0o644);
    if (chmod(p.ptr, mode) != 0) return self.throwError("Error", "chmod failed");
    return Value.undef();
}

fn fsRealpathFn(ctx: *anyopaque, _: Value, args: []const Value) HostError!Value {
    const self = interpFrom(ctx);
    const p = try toZ(g_state.gpa, try argStr(self, args, 0));
    defer g_state.gpa.free(p);
    var resolved: [4096]u8 = undefined;
    const ptr = realpath(p.ptr, &resolved) orelse return self.throwError("Error", "ENOENT: realpath failed");
    return try Value.strAlloc(self.arena, std.mem.sliceTo(ptr, 0));
}

fn errnoName() []const u8 {
    const e: posix.E = @enumFromInt(posix._errno().*);
    return switch (e) {
        .PERM => "EPERM",
        .ACCES => "EACCES",
        .NOENT => "ENOENT",
        .NOTDIR => "ENOTDIR",
        .ISDIR => "EISDIR",
        .EXIST => "EEXIST",
        .NOTEMPTY => "ENOTEMPTY",
        .BUSY => "EBUSY",
        .INVAL => "EINVAL",
        .ROFS => "EROFS",
        .NOSPC => "ENOSPC",
        else => "EIO",
    };
}

fn throwErrno(self: *Interpreter, op: []const u8) HostError!Value {
    const code = errnoName();
    var buf: [128]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "{s}: {s} failed", .{ code, op }) catch "EIO: syscall failed";
    return self.throwError("Error", msg);
}

fn fsStatFn(ctx: *anyopaque, _: Value, args: []const Value) HostError!Value {
    const self = interpFrom(ctx);
    const p = try toZ(g_state.gpa, try argStr(self, args, 0));
    defer g_state.gpa.free(p);
    const is_lstat = args.len > 1 and args[1].toBoolean();
    var st: posix.Stat = undefined;
    const rc = if (is_lstat) lstat(p.ptr, &st) else posix.stat(p.ptr, &st);
    if (rc != 0) return throwErrno(self, "stat");
    const fmt = st.mode & posix.S.IFMT;
    const is_file = fmt == posix.S.IFREG;
    const is_dir = fmt == posix.S.IFDIR;
    const is_sym = fmt == posix.S.IFLNK;
    const mt = st.mtime();
    const mtime_ms: i64 = @as(i64, mt.sec) * 1000 + @divTrunc(@as(i64, mt.nsec), 1_000_000);
    const json = std.fmt.allocPrint(g_state.gpa, "{{\"size\":{d},\"mode\":{d},\"mtimeMs\":{d},\"atimeMs\":{d},\"ctimeMs\":{d},\"isFile\":{},\"isDirectory\":{},\"isSymlink\":{}}}", .{
        st.size, st.mode, mtime_ms, mtime_ms, mtime_ms, is_file, is_dir, is_sym,
    }) catch return error.OutOfMemory;
    defer g_state.gpa.free(json);
    return try Value.strAlloc(self.arena, json);
}

fn fsOpendirCheckFn(ctx: *anyopaque, _: Value, args: []const Value) HostError!Value {
    const self = interpFrom(ctx);
    const p = try toZ(g_state.gpa, try argStr(self, args, 0));
    defer g_state.gpa.free(p);
    const dir = posix.opendir(p.ptr) orelse return throwErrno(self, "opendir");
    _ = posix.closedir(dir);
    return Value.undef();
}

fn fsAccessFn(ctx: *anyopaque, _: Value, args: []const Value) HostError!Value {
    const self = interpFrom(ctx);
    const p = try toZ(g_state.gpa, try argStr(self, args, 0));
    defer g_state.gpa.free(p);
    const mode = argInt(c_int, args, 1, 0);
    if (access(p.ptr, mode) != 0) return throwErrno(self, "access");
    return Value.undef();
}

fn fsTruncateFn(ctx: *anyopaque, _: Value, args: []const Value) HostError!Value {
    const self = interpFrom(ctx);
    const p = try toZ(g_state.gpa, try argStr(self, args, 0));
    defer g_state.gpa.free(p);
    const len = argInt(i64, args, 1, 0);
    if (truncate(p.ptr, len) != 0) return throwErrno(self, "truncate");
    return Value.undef();
}

fn fsStatfsFn(ctx: *anyopaque, _: Value, args: []const Value) HostError!Value {
    const self = interpFrom(ctx);
    const p = try toZ(g_state.gpa, try argStr(self, args, 0));
    defer g_state.gpa.free(p);
    if (builtin.os.tag == .macos) {
        var sfs: StatFsMac = undefined;
        if (statfs(p.ptr, &sfs) != 0) return throwErrno(self, "statfs");
        const json = std.fmt.allocPrint(g_state.gpa, "{{\"bsize\":{d},\"blocks\":{d},\"bfree\":{d},\"bavail\":{d},\"files\":{d},\"ffree\":{d}}}", .{
            sfs.f_bsize, sfs.f_blocks, sfs.f_bfree, sfs.f_bavail, sfs.f_files, sfs.f_ffree,
        }) catch return error.OutOfMemory;
        defer g_state.gpa.free(json);
        return try Value.strAlloc(self.arena, json);
    }
    return Value.str("{\"bsize\":4096,\"blocks\":0,\"bfree\":0,\"bavail\":0,\"files\":0,\"ffree\":0}");
}

fn fsReaddirFn(ctx: *anyopaque, _: Value, args: []const Value) HostError!Value {
    const self = interpFrom(ctx);
    const p = try argStr(self, args, 0);
    const pz = try toZ(g_state.gpa, p);
    defer g_state.gpa.free(pz);
    const dir = posix.opendir(pz.ptr) orelse return throwErrno(self, "opendir");
    defer _ = posix.closedir(dir);
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(g_state.gpa);
    try out.append(g_state.gpa, '[');
    var first = true;
    while (posix.readdir(dir)) |ent| {
        const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&ent.name)), 0);
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
        if (!first) try out.append(g_state.gpa, ',');
        first = false;
        const kind_str: []const u8 = switch (ent.type) {
            posix.DT.DIR => "dir",
            posix.DT.LNK => "symlink",
            posix.DT.REG => "file",
            else => "file",
        };
        try out.appendSlice(g_state.gpa, "{\"name\":");
        try jsonEscapeAppend(g_state.gpa, &out, name);
        try out.appendSlice(g_state.gpa, ",\"type\":\"");
        try out.appendSlice(g_state.gpa, kind_str);
        try out.appendSlice(g_state.gpa, "\"}");
    }
    try out.append(g_state.gpa, ']');
    return try Value.strAlloc(self.arena, out.items);
}

// --- OS info ---

fn osHomedirFn(ctx: *anyopaque, _: Value, _: []const Value) HostError!Value {
    const self = interpFrom(ctx);
    if (posix.getenv("HOME")) |h| return try Value.strAlloc(self.arena, std.mem.sliceTo(h, 0));
    return Value.str("/");
}

fn osTmpdirFn(ctx: *anyopaque, _: Value, _: []const Value) HostError!Value {
    const self = interpFrom(ctx);
    if (posix.getenv("TMPDIR")) |t| return try Value.strAlloc(self.arena, std.mem.sliceTo(t, 0));
    return Value.str("/tmp");
}

fn osHostnameFn(ctx: *anyopaque, _: Value, _: []const Value) HostError!Value {
    const self = interpFrom(ctx);
    var buf: [256]u8 = undefined;
    if (gethostname(&buf, buf.len) == 0) {
        buf[buf.len - 1] = 0;
        return try Value.strAlloc(self.arena, std.mem.sliceTo(&buf, 0));
    }
    return Value.str("localhost");
}

fn osReleaseFn(_: *anyopaque, _: Value, _: []const Value) HostError!Value {
    return Value.str("24.0.0");
}

fn osTotalmemFn(_: *anyopaque, _: Value, _: []const Value) HostError!Value {
    if (builtin.os.tag == .macos) {
        var mem: u64 = 0;
        var len: usize = @sizeOf(u64);
        var mib = [2]c_int{ 6, 24 }; // CTL_HW, HW_MEMSIZE
        if (posix.sysctl(&mib, 2, &mem, &len, null, 0) == 0) return Value.num(@floatFromInt(mem));
    }
    return Value.num(0);
}

fn osFreememFn(_: *anyopaque, _: Value, _: []const Value) HostError!Value {
    return Value.num(0);
}

fn osCpuCountFn(_: *anyopaque, _: Value, _: []const Value) HostError!Value {
    // macOS _SC_NPROCESSORS_ONLN = 58, Linux = 84
    const sc_nprocs: c_int = if (builtin.os.tag == .macos) 58 else 84;
    const n = sysconf(sc_nprocs);
    return Value.num(@floatFromInt(if (n > 0) n else 1));
}

fn osUptimeFn(_: *anyopaque, _: Value, _: []const Value) HostError!Value {
    if (builtin.os.tag == .macos) {
        const TimeVal = extern struct { tv_sec: i64, tv_usec: i64 };
        var bt: TimeVal = .{ .tv_sec = 0, .tv_usec = 0 };
        var len: usize = @sizeOf(TimeVal);
        var mib = [2]c_int{ 1, 21 }; // CTL_KERN, KERN_BOOTTIME
        if (posix.sysctl(&mib, 2, &bt, &len, null, 0) == 0 and bt.tv_sec > 0) {
            const now = time(null);
            if (now > bt.tv_sec) return Value.num(@floatFromInt(now - bt.tv_sec));
        }
    }
    return Value.num(0);
}

fn osLoadavgFn(ctx: *anyopaque, _: Value, _: []const Value) HostError!Value {
    const self = interpFrom(ctx);
    var av = [3]f64{ 0, 0, 0 };
    _ = getloadavg(&av, 3);
    const json = std.fmt.allocPrint(g_state.gpa, "[{d:.4},{d:.4},{d:.4}]", .{ av[0], av[1], av[2] }) catch return error.OutOfMemory;
    defer g_state.gpa.free(json);
    return try Value.strAlloc(self.arena, json);
}

fn osUserInfoFn(ctx: *anyopaque, _: Value, _: []const Value) HostError!Value {
    const self = interpFrom(ctx);
    const user = if (posix.getenv("USER")) |u| std.mem.sliceTo(u, 0) else "user";
    const home = if (posix.getenv("HOME")) |h| std.mem.sliceTo(h, 0) else "/";
    const shell = if (posix.getenv("SHELL")) |s| std.mem.sliceTo(s, 0) else "/bin/zsh";
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(g_state.gpa);
    try out.appendSlice(g_state.gpa, "{\"username\":");
    try jsonEscapeAppend(g_state.gpa, &out, user);
    try out.appendSlice(g_state.gpa, ",\"homedir\":");
    try jsonEscapeAppend(g_state.gpa, &out, home);
    try out.appendSlice(g_state.gpa, ",\"shell\":");
    try jsonEscapeAppend(g_state.gpa, &out, shell);
    const ids = std.fmt.allocPrint(g_state.gpa, ",\"uid\":{d},\"gid\":{d}}}", .{ getuid(), getgid() }) catch return error.OutOfMemory;
    defer g_state.gpa.free(ids);
    try out.appendSlice(g_state.gpa, ids);
    return try Value.strAlloc(self.arena, out.items);
}

// --- Crypto (Zig std.crypto) ---

fn cryptoSha256HexFn(ctx: *anyopaque, _: Value, args: []const Value) HostError!Value {
    const self = interpFrom(ctx);
    const data = try argStr(self, args, 0);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    return try Value.strAlloc(self.arena, &hex);
}

fn cryptoSha256Base64Fn(ctx: *anyopaque, _: Value, args: []const Value) HostError!Value {
    const self = interpFrom(ctx);
    const b64 = try argStr(self, args, 0);
    const dec_len = std.base64.standard.Decoder.calcSizeForSlice(b64) catch
        return self.throwError("TypeError", "Invalid base64 payload");
    const raw = g_state.gpa.alloc(u8, dec_len) catch return error.OutOfMemory;
    defer g_state.gpa.free(raw);
    std.base64.standard.Decoder.decode(raw, b64) catch
        return self.throwError("TypeError", "Invalid base64 payload");
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(raw, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    return try Value.strAlloc(self.arena, &hex);
}

fn cryptoSha256CreateFn(_: *anyopaque, _: Value, _: []const Value) HostError!Value {
    const id = g_state.next_sha256_id;
    g_state.next_sha256_id +%= 1;
    if (g_state.next_sha256_id == 0) g_state.next_sha256_id = 1;
    g_state.sha256_hashers.put(g_state.gpa, id, std.crypto.hash.sha2.Sha256.init(.{})) catch return error.OutOfMemory;
    return Value.num(@floatFromInt(id));
}

fn cryptoSha256UpdateFn(ctx: *anyopaque, _: Value, args: []const Value) HostError!Value {
    const self = interpFrom(ctx);
    const id = argInt(u32, args, 0, 0);
    const hasher = g_state.sha256_hashers.getPtr(id) orelse
        return self.throwError("Error", "Invalid sha256 handle");
    if (argTypedArrayBytes(args, 1)) |bytes| {
        hasher.update(bytes);
    } else {
        const s = try argStr(self, args, 1);
        hasher.update(s);
    }
    return Value.undef();
}

fn cryptoSha256DigestHexFn(ctx: *anyopaque, _: Value, args: []const Value) HostError!Value {
    const self = interpFrom(ctx);
    const id = argInt(u32, args, 0, 0);
    const kv = g_state.sha256_hashers.fetchRemove(id) orelse
        return self.throwError("Error", "Invalid sha256 handle");
    var hasher = kv.value;
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    const hex = std.fmt.bytesToHex(digest, .lower);
    return try Value.strAlloc(self.arena, &hex);
}

fn fillEntropy(buf: []u8) !void {
    if (buf.len == 0) return;
    if (builtin.os.tag == .macos or builtin.os.tag == .freebsd or builtin.os.tag == .openbsd) {
        arc4random_buf(buf.ptr, buf.len);
        return;
    }
    const fd = posix.open("/dev/urandom", .{ .ACCMODE = .RDONLY }, @as(posix.mode_t, 0));
    if (fd < 0) return error.EntropyUnavailable;
    defer _ = posix.close(fd);
    var off: usize = 0;
    while (off < buf.len) {
        const got = posix.read(fd, buf.ptr + off, buf.len - off);
        if (got < 0) {
            if (posix.errno(got) == .INTR) continue;
            return error.EntropyUnavailable;
        }
        if (got == 0) return error.EntropyUnavailable;
        off += @intCast(got);
    }
}

fn cryptoRandomBytesHexFn(ctx: *anyopaque, _: Value, args: []const Value) HostError!Value {
    const self = interpFrom(ctx);
    const n: usize = argInt(u32, args, 0, 16);
    const raw = g_state.gpa.alloc(u8, n) catch return error.OutOfMemory;
    defer g_state.gpa.free(raw);
    fillEntropy(raw) catch return self.throwError("Error", "OS entropy unavailable");
    const hex = g_state.gpa.alloc(u8, n * 2) catch return error.OutOfMemory;
    defer g_state.gpa.free(hex);
    const lut = "0123456789abcdef";
    for (raw, 0..) |b, i| {
        hex[i * 2] = lut[b >> 4];
        hex[i * 2 + 1] = lut[b & 0x0f];
    }
    return try Value.strAlloc(self.arena, hex);
}

fn cryptoRandomUUIDFn(ctx: *anyopaque, _: Value, _: []const Value) HostError!Value {
    const self = interpFrom(ctx);
    var b: [16]u8 = undefined;
    fillEntropy(&b) catch return self.throwError("Error", "OS entropy unavailable");
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    var buf: [36]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "{x:0>2}{x:0>2}{x:0>2}{x:0>2}-{x:0>2}{x:0>2}-{x:0>2}{x:0>2}-{x:0>2}{x:0>2}-{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}", .{
        b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15],
    }) catch unreachable;
    return try Value.strAlloc(self.arena, s);
}

// --- Process spawning (POSIX fork/execvp/pipe) ---

fn parseJsonStringArray(alloc: std.mem.Allocator, json_str: []const u8) !std.ArrayListUnmanaged([:0]u8) {
    var list: std.ArrayListUnmanaged([:0]u8) = .empty;
    errdefer {
        for (list.items) |item| alloc.free(item);
        list.deinit(alloc);
    }
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, json_str, .{});
    defer parsed.deinit();
    if (parsed.value == .array) {
        for (parsed.value.array.items) |v| {
            if (v == .string) try list.append(alloc, try dupeZ(alloc, v.string));
        }
    }
    return list;
}

fn parseSpawnCwd(alloc: std.mem.Allocator, opts_json: []const u8) !?[:0]u8 {
    if (opts_json.len == 0) return null;
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, opts_json, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const cwd_val = parsed.value.object.get("cwd") orelse return null;
    if (cwd_val != .string or cwd_val.string.len == 0) return null;
    return try dupeZ(alloc, cwd_val.string);
}

/// Drain stdout and stderr concurrently with `poll()` so a child producing
/// >64 KB on stderr before closing stdout cannot deadlock.
fn drainTwoPipes(
    alloc: std.mem.Allocator,
    out_fd: c_int,
    err_fd: c_int,
    stdout_out: *std.ArrayListUnmanaged(u8),
    stderr_out: *std.ArrayListUnmanaged(u8),
) !void {
    var fds = [2]PollFd{
        .{ .fd = out_fd, .events = POLLIN, .revents = 0 },
        .{ .fd = err_fd, .events = POLLIN, .revents = 0 },
    };
    var open_count: usize = 2;
    var buf: [4096]u8 = undefined;
    while (open_count > 0) {
        const ready = poll(&fds, fds.len, -1);
        if (ready < 0) {
            if (posix.errno(ready) == .INTR) continue;
            break;
        }
        for (0..2) |idx| {
            if (fds[idx].fd < 0 or fds[idx].revents == 0) continue;
            const n = posix.read(fds[idx].fd, &buf, buf.len);
            if (n < 0) {
                if (posix.errno(n) == .INTR) continue;
                fds[idx].fd = -1;
                open_count -= 1;
            } else if (n == 0) {
                fds[idx].fd = -1;
                open_count -= 1;
            } else {
                const target = if (idx == 0) stdout_out else stderr_out;
                try target.appendSlice(alloc, buf[0..@intCast(n)]);
            }
        }
    }
}

extern "c" fn execvp(file: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;
extern "c" fn execve(path: [*:0]const u8, argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) c_int;

/// Resolve a command name against PATH before fork() so the child can invoke
/// async-signal-safe `execve` without touching libc locks (e.g. `setenv`).
fn resolveExecutablePreFork(alloc: std.mem.Allocator, cmd: []const u8) !?[:0]u8 {
    if (std.mem.indexOfScalar(u8, cmd, '/') != null) {
        return try dupeZ(alloc, cmd);
    }
    const path_c = posix.getenv("PATH") orelse return null;
    const path_env = std.mem.span(path_c);
    var it = std.mem.splitScalar(u8, path_env, ':');
    while (it.next()) |dir| {
        const prefix = if (dir.len == 0) "." else dir;
        const candidate = try std.fmt.allocPrintSentinel(alloc, "{s}/{s}", .{ prefix, cmd }, 0);
        if (access(candidate.ptr, 1) == 0) return candidate;
        alloc.free(candidate);
    }
    return null;
}

/// Build a merged `KEY=VAL` environment vector before `fork()` so the child
/// never calls non-async-signal-safe `setenv()` after a multithreaded `fork()`.
fn buildMergedEnvp(
    alloc: std.mem.Allocator,
    keys: []const [:0]u8,
    vals: []const [:0]u8,
) !struct { owned: std.ArrayListUnmanaged([:0]u8), ptrs: [][:null]?[*:0]const u8 } {
    var owned: std.ArrayListUnmanaged([:0]u8) = .empty;
    errdefer {
        for (owned.items) |s| alloc.free(s);
        owned.deinit(alloc);
    }
    var raw_ptrs: std.ArrayListUnmanaged(?[*:0]const u8) = .empty;
    errdefer raw_ptrs.deinit(alloc);

    var env_i: usize = 0;
    while (posix.environ[env_i]) |entry_ptr| : (env_i += 1) {
        const entry = std.mem.span(entry_ptr);
        const eq_pos = std.mem.indexOfScalar(u8, entry, '=') orelse entry.len;
        const name = entry[0..eq_pos];
        var overridden = false;
        for (keys) |k| {
            if (std.mem.eql(u8, name, k)) {
                overridden = true;
                break;
            }
        }
        if (!overridden) try raw_ptrs.append(alloc, entry_ptr);
    }
    for (keys, vals) |k, v| {
        const kv = try std.fmt.allocPrintSentinel(alloc, "{s}={s}", .{ k, v }, 0);
        try owned.append(alloc, kv);
        try raw_ptrs.append(alloc, kv.ptr);
    }
    try raw_ptrs.append(alloc, null);
    const slice = try raw_ptrs.toOwnedSlice(alloc);
    return .{ .owned = owned, .ptrs = @ptrCast(slice) };
}

fn procSpawnSyncFn(ctx: *anyopaque, _: Value, args: []const Value) HostError!Value {
    const self = interpFrom(ctx);
    const argv_json = try argStr(self, args, 0);
    const opts_json = try argStr(self, args, 1);
    var argv_list = parseJsonStringArray(g_state.gpa, argv_json) catch return self.throwError("TypeError", "Invalid argv JSON");
    defer {
        for (argv_list.items) |item| g_state.gpa.free(item);
        argv_list.deinit(g_state.gpa);
    }
    if (argv_list.items.len == 0) return self.throwError("TypeError", "Empty argv");

    const cwd_z = parseSpawnCwd(g_state.gpa, opts_json) catch return error.OutOfMemory;
    defer if (cwd_z) |c| g_state.gpa.free(c);

    var c_argv = g_state.gpa.alloc(?[*:0]const u8, argv_list.items.len + 1) catch return error.OutOfMemory;
    defer g_state.gpa.free(c_argv);
    for (argv_list.items, 0..) |s, i| c_argv[i] = s.ptr;
    c_argv[argv_list.items.len] = null;

    var out_pipe: [2]c_int = undefined;
    var err_pipe: [2]c_int = undefined;
    if (posix.pipe(&out_pipe) != 0) return self.throwError("Error", "pipe failed");
    if (posix.pipe(&err_pipe) != 0) {
        _ = posix.close(out_pipe[0]);
        _ = posix.close(out_pipe[1]);
        return self.throwError("Error", "pipe failed");
    }

    const pid = posix.fork();
    if (pid < 0) {
        _ = posix.close(out_pipe[0]);
        _ = posix.close(out_pipe[1]);
        _ = posix.close(err_pipe[0]);
        _ = posix.close(err_pipe[1]);
        return self.throwError("Error", "fork failed");
    }
    if (pid == 0) {
        _ = posix.close(out_pipe[0]);
        _ = posix.close(err_pipe[0]);
        _ = posix.dup2(out_pipe[1], 1);
        _ = posix.dup2(err_pipe[1], 2);
        _ = posix.close(out_pipe[1]);
        _ = posix.close(err_pipe[1]);
        if (cwd_z) |c| {
            if (chdir(c.ptr) != 0) posix._exit(127);
        }
        _ = execvp(c_argv[0].?, @ptrCast(c_argv.ptr));
        posix._exit(127);
    }
    _ = posix.close(out_pipe[1]);
    _ = posix.close(err_pipe[1]);
    var stdout_buf: std.ArrayListUnmanaged(u8) = .empty;
    defer stdout_buf.deinit(g_state.gpa);
    var stderr_buf: std.ArrayListUnmanaged(u8) = .empty;
    defer stderr_buf.deinit(g_state.gpa);
    drainTwoPipes(g_state.gpa, out_pipe[0], err_pipe[0], &stdout_buf, &stderr_buf) catch {};
    _ = posix.close(out_pipe[0]);
    _ = posix.close(err_pipe[0]);
    var status: c_int = 0;
    while (true) {
        const w = posix.waitpid(pid, &status, 0);
        if (w < 0 and posix.errno(w) == .INTR) continue;
        break;
    }
    const exit_code: c_int = if ((status & 0x7f) == 0) (status >> 8) & 0xff else 128 + (status & 0x7f);

    var res: std.ArrayListUnmanaged(u8) = .empty;
    defer res.deinit(g_state.gpa);
    var hdr_buf: [64]u8 = undefined;
    const hdr = std.fmt.bufPrint(&hdr_buf, "{{\"exitCode\":{d},\"stdout\":", .{exit_code}) catch unreachable;
    try res.appendSlice(g_state.gpa, hdr);
    try jsonEscapeAppend(g_state.gpa, &res, stdout_buf.items);
    try res.appendSlice(g_state.gpa, ",\"stderr\":");
    try jsonEscapeAppend(g_state.gpa, &res, stderr_buf.items);
    try res.append(g_state.gpa, '}');
    return try Value.strAlloc(self.arena, res.items);
}

fn procSpawnDetachedFn(ctx: *anyopaque, _: Value, args: []const Value) HostError!Value {
    const self = interpFrom(ctx);
    const argv_json = try argStr(self, args, 0);
    const opts_json = try argStr(self, args, 1);
    var argv_list = parseJsonStringArray(g_state.gpa, argv_json) catch return self.throwError("TypeError", "Invalid argv JSON");
    defer {
        for (argv_list.items) |item| g_state.gpa.free(item);
        argv_list.deinit(g_state.gpa);
    }
    if (argv_list.items.len == 0) return self.throwError("TypeError", "Empty argv");
    const cwd_z = parseSpawnCwd(g_state.gpa, opts_json) catch return error.OutOfMemory;
    defer if (cwd_z) |c| g_state.gpa.free(c);

    var c_argv = g_state.gpa.alloc(?[*:0]const u8, argv_list.items.len + 1) catch return error.OutOfMemory;
    defer g_state.gpa.free(c_argv);
    for (argv_list.items, 0..) |s, i| c_argv[i] = s.ptr;
    c_argv[argv_list.items.len] = null;

    // Double-fork so the detached grandchild is reparented to init (no zombies)
    // while sending its real PID back to the parent over a pipe.
    var pid_pipe: [2]c_int = undefined;
    if (posix.pipe(&pid_pipe) != 0) return self.throwError("Error", "pipe failed");

    const mid_pid = posix.fork();
    if (mid_pid < 0) {
        _ = posix.close(pid_pipe[0]);
        _ = posix.close(pid_pipe[1]);
        return self.throwError("Error", "fork failed");
    }
    if (mid_pid == 0) {
        _ = posix.close(pid_pipe[0]);
        _ = setsid();
        const grand_pid = posix.fork();
        if (grand_pid == 0) {
            _ = posix.close(pid_pipe[1]);
            if (cwd_z) |c| {
                if (chdir(c.ptr) != 0) posix._exit(127);
            }
            _ = execvp(c_argv[0].?, @ptrCast(c_argv.ptr));
            posix._exit(127);
        }
        var pid_bytes: [@sizeOf(posix.pid_t)]u8 = undefined;
        std.mem.writeInt(posix.pid_t, &pid_bytes, grand_pid, .little);
        _ = writeAllFd(pid_pipe[1], &pid_bytes);
        _ = posix.close(pid_pipe[1]);
        posix._exit(0);
    }
    _ = posix.close(pid_pipe[1]);
    var pid_bytes: [@sizeOf(posix.pid_t)]u8 = std.mem.zeroes([@sizeOf(posix.pid_t)]u8);
    var off: usize = 0;
    while (off < pid_bytes.len) {
        const n = posix.read(pid_pipe[0], pid_bytes[off..].ptr, pid_bytes.len - off);
        if (n < 0) {
            if (posix.errno(n) == .INTR) continue;
            break;
        }
        if (n == 0) break;
        off += @intCast(n);
    }
    _ = posix.close(pid_pipe[0]);
    var status: c_int = 0;
    while (true) {
        const w = posix.waitpid(mid_pid, &status, 0);
        if (w < 0 and posix.errno(w) == .INTR) continue;
        break;
    }
    const grand_pid = if (off == pid_bytes.len) std.mem.readInt(posix.pid_t, &pid_bytes, .little) else -1;
    if (grand_pid < 0) return self.throwError("Error", "fork failed");
    return Value.num(@floatFromInt(grand_pid));
}

const SpawnOpts = struct {
    cwd: ?[:0]u8 = null,
    env_keys: std.ArrayListUnmanaged([:0]u8) = .empty,
    env_vals: std.ArrayListUnmanaged([:0]u8) = .empty,
    stdout_pipe: bool = false,
    stdout_ignore: bool = false,
    stderr_pipe: bool = false,
    stderr_ignore: bool = false,
    stdin_ignore: bool = false,
    detached: bool = false,

    fn deinit(self: *SpawnOpts, alloc: std.mem.Allocator) void {
        if (self.cwd) |c| alloc.free(c);
        for (self.env_keys.items) |k| alloc.free(k);
        for (self.env_vals.items) |v| alloc.free(v);
        self.env_keys.deinit(alloc);
        self.env_vals.deinit(alloc);
    }
};

fn parseSpawnOpts(alloc: std.mem.Allocator, opts_json: []const u8) !SpawnOpts {
    var opts: SpawnOpts = .{};
    errdefer opts.deinit(alloc);
    if (opts_json.len == 0) return opts;
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, opts_json, .{}) catch return opts;
    defer parsed.deinit();
    if (parsed.value != .object) return opts;
    const obj = parsed.value.object;
    if (obj.get("cwd")) |v| {
        if (v == .string and v.string.len > 0) opts.cwd = try dupeZ(alloc, v.string);
    }
    if (obj.get("detached")) |v| {
        if (v == .bool) opts.detached = v.bool;
    }
    if (obj.get("stdin")) |v| {
        if (v == .string and std.mem.eql(u8, v.string, "ignore")) opts.stdin_ignore = true;
    }
    if (obj.get("stdout")) |v| {
        if (v == .string) {
            if (std.mem.eql(u8, v.string, "pipe")) opts.stdout_pipe = true;
            if (std.mem.eql(u8, v.string, "ignore")) opts.stdout_ignore = true;
        }
    }
    if (obj.get("stderr")) |v| {
        if (v == .string) {
            if (std.mem.eql(u8, v.string, "pipe")) opts.stderr_pipe = true;
            if (std.mem.eql(u8, v.string, "ignore")) opts.stderr_ignore = true;
        }
    }
    if (obj.get("env")) |ev| {
        if (ev == .object) {
            var it = ev.object.iterator();
            while (it.next()) |kv| {
                if (kv.value_ptr.* == .string) {
                    const kz = try dupeZ(alloc, kv.key_ptr.*);
                    errdefer alloc.free(kz);
                    const vz = try dupeZ(alloc, kv.value_ptr.string);
                    errdefer alloc.free(vz);
                    try opts.env_keys.append(alloc, kz);
                    try opts.env_vals.append(alloc, vz);
                }
            }
        }
    }
    return opts;
}

fn procSpawnAsyncFn(ctx: *anyopaque, _: Value, args: []const Value) HostError!Value {
    const self = interpFrom(ctx);
    const argv_json = try argStr(self, args, 0);
    const opts_json = try argStr(self, args, 1);
    var argv_list = parseJsonStringArray(g_state.gpa, argv_json) catch return self.throwError("TypeError", "Invalid argv JSON");
    defer {
        for (argv_list.items) |item| g_state.gpa.free(item);
        argv_list.deinit(g_state.gpa);
    }
    if (argv_list.items.len == 0) return self.throwError("TypeError", "Empty argv");

    var opts = parseSpawnOpts(g_state.gpa, opts_json) catch return error.OutOfMemory;
    defer opts.deinit(g_state.gpa);

    var c_argv = g_state.gpa.alloc(?[*:0]const u8, argv_list.items.len + 1) catch return error.OutOfMemory;
    defer g_state.gpa.free(c_argv);
    for (argv_list.items, 0..) |s, i| c_argv[i] = s.ptr;
    c_argv[argv_list.items.len] = null;

    var out_pipe: [2]c_int = .{ -1, -1 };
    var err_pipe: [2]c_int = .{ -1, -1 };
    if (opts.stdout_pipe) {
        if (posix.pipe(&out_pipe) != 0) return self.throwError("Error", "pipe failed");
        setCloexec(out_pipe[0]);
    }
    if (opts.stderr_pipe) {
        if (posix.pipe(&err_pipe) != 0) {
            if (out_pipe[0] >= 0) _ = posix.close(out_pipe[0]);
            if (out_pipe[1] >= 0) _ = posix.close(out_pipe[1]);
            return self.throwError("Error", "pipe failed");
        }
        setCloexec(err_pipe[0]);
    }

    var resolved_exec: ?[:0]u8 = null;
    defer if (resolved_exec) |p| g_state.gpa.free(p);
    var merged_env_owned: std.ArrayListUnmanaged([:0]u8) = .empty;
    defer {
        for (merged_env_owned.items) |s| g_state.gpa.free(s);
        merged_env_owned.deinit(g_state.gpa);
    }
    var merged_envp: ?[]?[*:0]const u8 = null;
    defer if (merged_envp) |ep| g_state.gpa.free(ep);
    if (opts.env_keys.items.len > 0) {
        resolved_exec = resolveExecutablePreFork(g_state.gpa, argv_list.items[0]) catch return error.OutOfMemory;
        const built = buildMergedEnvp(g_state.gpa, opts.env_keys.items, opts.env_vals.items) catch return error.OutOfMemory;
        merged_env_owned = built.owned;
        merged_envp = @ptrCast(built.ptrs);
    }

    const pid = posix.fork();
    if (pid < 0) {
        if (out_pipe[0] >= 0) _ = posix.close(out_pipe[0]);
        if (out_pipe[1] >= 0) _ = posix.close(out_pipe[1]);
        if (err_pipe[0] >= 0) _ = posix.close(err_pipe[0]);
        if (err_pipe[1] >= 0) _ = posix.close(err_pipe[1]);
        return self.throwError("Error", "fork failed");
    }
    if (pid == 0) {
        if (opts.detached) _ = setsid();
        const need_devnull = opts.stdin_ignore or opts.stdout_ignore or opts.stderr_ignore;
        const devnull = if (need_devnull) posix.open("/dev/null", .{ .ACCMODE = .RDWR }, @as(posix.mode_t, 0)) else -1;
        if (opts.stdin_ignore and devnull >= 0) _ = posix.dup2(devnull, 0);
        if (opts.stdout_pipe) {
            _ = posix.close(out_pipe[0]);
            _ = posix.dup2(out_pipe[1], 1);
            _ = posix.close(out_pipe[1]);
        } else if (opts.stdout_ignore and devnull >= 0) {
            _ = posix.dup2(devnull, 1);
        }
        if (opts.stderr_pipe) {
            _ = posix.close(err_pipe[0]);
            _ = posix.dup2(err_pipe[1], 2);
            _ = posix.close(err_pipe[1]);
        } else if (opts.stderr_ignore and devnull >= 0) {
            _ = posix.dup2(devnull, 2);
        }
        if (devnull >= 0) _ = posix.close(devnull);
        if (opts.cwd) |c| {
            if (chdir(c.ptr) != 0) posix._exit(127);
        }
        if (merged_envp) |ep| {
            if (resolved_exec) |exec_path| {
                _ = execve(exec_path.ptr, @ptrCast(c_argv.ptr), @ptrCast(ep.ptr));
            }
            posix._exit(127);
        }
        _ = execvp(c_argv[0].?, @ptrCast(c_argv.ptr));
        posix._exit(127);
    }
    if (out_pipe[1] >= 0) _ = posix.close(out_pipe[1]);
    if (err_pipe[1] >= 0) _ = posix.close(err_pipe[1]);

    var res_buf: [128]u8 = undefined;
    const json = std.fmt.bufPrint(&res_buf, "{{\"pid\":{d},\"stdoutFd\":{d},\"stderrFd\":{d}}}", .{
        pid, out_pipe[0], err_pipe[0],
    }) catch unreachable;
    return try Value.strAlloc(self.arena, json);
}

fn fdReadBase64Fn(ctx: *anyopaque, _: Value, args: []const Value) HostError!Value {
    const self = interpFrom(ctx);
    const fd = argInt(c_int, args, 0, -1);
    const timeout_ms = argInt(c_int, args, 1, 0);
    if (fd < 0) return Value.nul();

    var pfd = [1]PollFd{.{ .fd = fd, .events = POLLIN, .revents = 0 }};
    const ready = poll(&pfd, 1, timeout_ms);
    if (ready < 0) {
        if (posix.errno(ready) == .INTR) return Value.str("");
        if (fd > 2) _ = posix.close(fd);
        return Value.nul();
    }
    if (ready == 0) return Value.str("");

    var buf: [16384]u8 = undefined;
    const n = posix.read(fd, &buf, buf.len);
    if (n < 0) {
        if (posix.errno(n) == .INTR) return Value.str("");
        if (fd > 2) _ = posix.close(fd);
        return Value.nul();
    }
    if (n == 0) {
        if (fd > 2) _ = posix.close(fd);
        return Value.nul();
    }
    const slice = buf[0..@intCast(n)];
    const enc_len = std.base64.standard.Encoder.calcSize(slice.len);
    const out = g_state.gpa.alloc(u8, enc_len) catch return error.OutOfMemory;
    defer g_state.gpa.free(out);
    _ = std.base64.standard.Encoder.encode(out, slice);
    return try Value.strAlloc(self.arena, out);
}

fn fdCloseFn(_: *anyopaque, _: Value, args: []const Value) HostError!Value {
    const fd = argInt(c_int, args, 0, -1);
    if (fd > 2) _ = posix.close(fd);
    return Value.undef();
}

const WNOHANG: c_int = 1;

fn procWaitFn(_: *anyopaque, _: Value, args: []const Value) HostError!Value {
    const pid = argInt(posix.pid_t, args, 0, 0);
    const no_hang = args.len > 1 and args[1].toBoolean();
    if (pid <= 0) return Value.num(-1);
    var status: c_int = 0;
    const w = posix.waitpid(pid, &status, if (no_hang) WNOHANG else 0);
    if (w == 0) return Value.nul();
    if (w < 0) {
        if (posix.errno(w) == .INTR) return Value.nul();
        return Value.num(0);
    }
    const exit_code: c_int = if ((status & 0x7f) == 0) (status >> 8) & 0xff else 128 + (status & 0x7f);
    return Value.num(@floatFromInt(exit_code));
}

fn procKillFn(_: *anyopaque, _: Value, args: []const Value) HostError!Value {
    if (args.len == 0 or !args[0].isNumber() or !std.math.isFinite(args[0].asNum())) return Value.boolVal(false);
    const pid = argInt(posix.pid_t, args, 0, 0);
    const sig = argInt(c_int, args, 1, @intFromEnum(posix.SIG.TERM));
    if (pid == 0 or sig < 0 or sig > 64) return Value.boolVal(false);
    const rc = posix.kill(pid, @enumFromInt(sig));
    return Value.boolVal(rc == 0);
}

fn sleepMsFn(_: *anyopaque, _: Value, args: []const Value) HostError!Value {
    const ms: u64 = argInt(u64, args, 0, 0);
    if (ms == 0) return Value.undef();
    var req: TimeSpec = .{
        .tv_sec = @intCast(@min(ms / 1000, @as(u64, std.math.maxInt(isize)))),
        .tv_nsec = @intCast((ms % 1000) * 1_000_000),
    };
    var rem: TimeSpec = .{ .tv_sec = 0, .tv_nsec = 0 };
    while (nanosleep(&req, &rem) != 0) {
        if (posix.errno(-1) != .INTR) break;
        req = rem;
    }
    return Value.undef();
}

// --- SQLite3 (system /usr/lib/libsqlite3.dylib — 0 bytes added to binary!) ---

fn sqlOpenFn(ctx: *anyopaque, _: Value, args: []const Value) HostError!Value {
    const self = interpFrom(ctx);
    const p = try toZ(g_state.gpa, try argStr(self, args, 0));
    defer g_state.gpa.free(p);
    var db: ?*Sqlite3 = null;
    if (sqlite3_open(p.ptr, &db) != SQLITE_OK or db == null) {
        if (db) |d| _ = sqlite3_close(d);
        return self.throwError("Error", "sqlite3_open failed");
    }
    errdefer _ = sqlite3_close(db.?);
    const id = g_state.next_sql_id;
    g_state.next_sql_id += 1;
    g_state.sql_dbs.put(g_state.gpa, id, db.?) catch return error.OutOfMemory;
    return Value.num(@floatFromInt(id));
}

fn sqlCloseFn(_: *anyopaque, _: Value, args: []const Value) HostError!Value {
    const id = argInt(u32, args, 0, 0);
    if (id == 0) return Value.undef();
    if (g_state.sql_dbs.fetchRemove(id)) |kv| _ = sqlite3_close(kv.value);
    return Value.undef();
}

fn sqlExecFn(ctx: *anyopaque, _: Value, args: []const Value) HostError!Value {
    const self = interpFrom(ctx);
    const id = argInt(u32, args, 0, 0);
    if (id == 0) return self.throwError("Error", "Invalid db id");
    const db = g_state.sql_dbs.get(id) orelse return self.throwError("Error", "Database closed");
    const sql = try toZ(g_state.gpa, try argStr(self, args, 1));
    defer g_state.gpa.free(sql);
    var err_msg: ?[*:0]u8 = null;
    if (sqlite3_exec(db, sql.ptr, null, null, &err_msg) != SQLITE_OK) {
        defer if (err_msg) |em| sqlite3_free(em);
        const msg = if (err_msg) |em| std.mem.sliceTo(em, 0) else "sqlite3_exec failed";
        return self.throwError("Error", msg);
    }
    return Value.undef();
}

fn bindJsonParams(alloc: std.mem.Allocator, stmt: *Sqlite3Stmt, params_json: []const u8) !void {
    if (params_json.len == 0) return;
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, params_json, .{});
    defer parsed.deinit();
    if (parsed.value != .array) return;
    for (parsed.value.array.items, 0..) |val, idx| {
        const col: c_int = @intCast(idx + 1);
        switch (val) {
            .null => _ = sqlite3_bind_null(stmt, col),
            .bool => |b| _ = sqlite3_bind_int(stmt, col, if (b) 1 else 0),
            .integer => |n| _ = sqlite3_bind_int64(stmt, col, n),
            .float => |f| _ = sqlite3_bind_double(stmt, col, f),
            .string => |s| _ = sqlite3_bind_text(stmt, col, s.ptr, @intCast(s.len), SQLITE_TRANSIENT),
            else => _ = sqlite3_bind_null(stmt, col),
        }
    }
}

fn appendRowJson(alloc: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), stmt: *Sqlite3Stmt) HostError!void {
    const cols = sqlite3_column_count(stmt);
    try out.append(alloc, '{');
    var num_buf: [64]u8 = undefined;
    var i: c_int = 0;
    while (i < cols) : (i += 1) {
        if (i > 0) try out.append(alloc, ',');
        const name = if (sqlite3_column_name(stmt, i)) |ptr| std.mem.sliceTo(ptr, 0) else "";
        try jsonEscapeAppend(alloc, out, name);
        try out.append(alloc, ':');
        switch (sqlite3_column_type(stmt, i)) {
            SQLITE_INTEGER => {
                const s = std.fmt.bufPrint(&num_buf, "{d}", .{sqlite3_column_int64(stmt, i)}) catch unreachable;
                try out.appendSlice(alloc, s);
            },
            SQLITE_FLOAT => {
                const f = sqlite3_column_double(stmt, i);
                if (!std.math.isFinite(f)) {
                    try out.appendSlice(alloc, "null");
                } else {
                    const s = std.fmt.bufPrint(&num_buf, "{d}", .{f}) catch unreachable;
                    try out.appendSlice(alloc, s);
                }
            },
            SQLITE_TEXT => {
                const ptr = sqlite3_column_text(stmt, i);
                const len: usize = @intCast(@max(0, sqlite3_column_bytes(stmt, i)));
                const slice = if (ptr) |p| p[0..len] else "";
                try jsonEscapeAppend(alloc, out, slice);
            },
            SQLITE_BLOB => {
                const ptr = sqlite3_column_blob(stmt, i);
                const len: usize = @intCast(@max(0, sqlite3_column_bytes(stmt, i)));
                const slice = if (ptr) |p| p[0..len] else "";
                const enc_len = std.base64.standard.Encoder.calcSize(slice.len);
                const enc = alloc.alloc(u8, enc_len) catch return error.OutOfMemory;
                defer alloc.free(enc);
                _ = std.base64.standard.Encoder.encode(enc, slice);
                try out.appendSlice(alloc, "{\"__zigjsBlobBase64\":\"");
                try out.appendSlice(alloc, enc);
                try out.appendSlice(alloc, "\"}");
            },
            else => try out.appendSlice(alloc, "null"),
        }
    }
    try out.append(alloc, '}');
}

fn sqlQueryAllFn(ctx: *anyopaque, _: Value, args: []const Value) HostError!Value {
    const self = interpFrom(ctx);
    const id = argInt(u32, args, 0, 0);
    if (id == 0) return self.throwError("Error", "Invalid db id");
    const db = g_state.sql_dbs.get(id) orelse return self.throwError("Error", "Database closed");
    const sql = try toZ(g_state.gpa, try argStr(self, args, 1));
    defer g_state.gpa.free(sql);
    const params_json = try argStr(self, args, 2);

    var stmt: ?*Sqlite3Stmt = null;
    if (sqlite3_prepare_v2(db, sql.ptr, -1, &stmt, null) != SQLITE_OK or stmt == null)
        return self.throwError("Error", std.mem.sliceTo(sqlite3_errmsg(db), 0));
    defer _ = sqlite3_finalize(stmt.?);
    bindJsonParams(g_state.gpa, stmt.?, params_json) catch return self.throwError("Error", "Invalid SQL params");

    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(g_state.gpa);
    try out.append(g_state.gpa, '[');
    var first = true;
    while (true) {
        const rc = sqlite3_step(stmt.?);
        if (rc == SQLITE_ROW) {
            if (!first) try out.append(g_state.gpa, ',');
            first = false;
            try appendRowJson(g_state.gpa, &out, stmt.?);
        } else if (rc == SQLITE_DONE) {
            break;
        } else {
            return self.throwError("Error", std.mem.sliceTo(sqlite3_errmsg(db), 0));
        }
    }
    try out.append(g_state.gpa, ']');
    return try Value.strAlloc(self.arena, out.items);
}

fn sqlQueryGetFn(ctx: *anyopaque, _: Value, args: []const Value) HostError!Value {
    const self = interpFrom(ctx);
    const id = argInt(u32, args, 0, 0);
    if (id == 0) return self.throwError("Error", "Invalid db id");
    const db = g_state.sql_dbs.get(id) orelse return self.throwError("Error", "Database closed");
    const sql = try toZ(g_state.gpa, try argStr(self, args, 1));
    defer g_state.gpa.free(sql);
    const params_json = try argStr(self, args, 2);

    var stmt: ?*Sqlite3Stmt = null;
    if (sqlite3_prepare_v2(db, sql.ptr, -1, &stmt, null) != SQLITE_OK or stmt == null)
        return self.throwError("Error", std.mem.sliceTo(sqlite3_errmsg(db), 0));
    defer _ = sqlite3_finalize(stmt.?);
    bindJsonParams(g_state.gpa, stmt.?, params_json) catch return self.throwError("Error", "Invalid SQL params");

    const rc = sqlite3_step(stmt.?);
    if (rc == SQLITE_DONE) return Value.nul();
    if (rc != SQLITE_ROW) return self.throwError("Error", std.mem.sliceTo(sqlite3_errmsg(db), 0));
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(g_state.gpa);
    try appendRowJson(g_state.gpa, &out, stmt.?);
    return try Value.strAlloc(self.arena, out.items);
}

fn sqlRunFn(ctx: *anyopaque, _: Value, args: []const Value) HostError!Value {
    const self = interpFrom(ctx);
    const id = argInt(u32, args, 0, 0);
    if (id == 0) return self.throwError("Error", "Invalid db id");
    const db = g_state.sql_dbs.get(id) orelse return self.throwError("Error", "Database closed");
    const sql = try toZ(g_state.gpa, try argStr(self, args, 1));
    defer g_state.gpa.free(sql);
    const params_json = try argStr(self, args, 2);

    var stmt: ?*Sqlite3Stmt = null;
    if (sqlite3_prepare_v2(db, sql.ptr, -1, &stmt, null) != SQLITE_OK or stmt == null)
        return self.throwError("Error", std.mem.sliceTo(sqlite3_errmsg(db), 0));
    defer _ = sqlite3_finalize(stmt.?);
    bindJsonParams(g_state.gpa, stmt.?, params_json) catch return self.throwError("Error", "Invalid SQL params");
    const rc = sqlite3_step(stmt.?);
    if (rc != SQLITE_DONE and rc != SQLITE_ROW)
        return self.throwError("Error", std.mem.sliceTo(sqlite3_errmsg(db), 0));
    var res_buf: [96]u8 = undefined;
    const json = std.fmt.bufPrint(&res_buf, "{{\"changes\":{d},\"lastInsertRowid\":{d}}}", .{
        sqlite3_changes(db), sqlite3_last_insert_rowid(db),
    }) catch unreachable;
    return try Value.strAlloc(self.arena, json);
}

fn fsReadSliceBase64Fn(ctx: *anyopaque, _: Value, args: []const Value) HostError!Value {
    const self = interpFrom(ctx);
    const p = try argStr(self, args, 0);
    const offset = argInt(u64, args, 1, 0);
    const length = @min(argInt(usize, args, 2, 65536), 4 * 1024 * 1024);
    const pz = try toZ(g_state.gpa, p);
    defer g_state.gpa.free(pz);
    const fd = posix.open(pz.ptr, .{ .ACCMODE = .RDONLY }, @as(posix.mode_t, 0));
    if (fd < 0) return self.throwError("Error", "ENOENT");
    defer _ = posix.close(fd);
    if (offset > 0) {
        if (posix.lseek(fd, @intCast(offset), posix.SEEK.SET) < 0) return Value.str("");
    }
    const buf = g_state.gpa.alloc(u8, length) catch return error.OutOfMemory;
    defer g_state.gpa.free(buf);
    var total: usize = 0;
    while (total < length) {
        const n = posix.read(fd, buf.ptr + total, length - total);
        if (n < 0) {
            if (posix.errno(n) == .INTR) continue;
            break;
        }
        if (n == 0) break;
        total += @intCast(n);
    }
    if (total == 0) return Value.str("");
    const enc_len = std.base64.standard.Encoder.calcSize(total);
    const out = g_state.gpa.alloc(u8, enc_len) catch return error.OutOfMemory;
    defer g_state.gpa.free(out);
    _ = std.base64.standard.Encoder.encode(out, buf[0..total]);
    return try Value.strAlloc(self.arena, out);
}

fn parseHttpMethod(name: []const u8) std.http.Method {
    if (std.ascii.eqlIgnoreCase(name, "GET")) return .GET;
    if (std.ascii.eqlIgnoreCase(name, "POST")) return .POST;
    if (std.ascii.eqlIgnoreCase(name, "PUT")) return .PUT;
    if (std.ascii.eqlIgnoreCase(name, "DELETE")) return .DELETE;
    if (std.ascii.eqlIgnoreCase(name, "PATCH")) return .PATCH;
    if (std.ascii.eqlIgnoreCase(name, "HEAD")) return .HEAD;
    if (std.ascii.eqlIgnoreCase(name, "OPTIONS")) return .OPTIONS;
    return .GET;
}

fn runFetchJob(job: *FetchJob) void {
    defer job.done.store(true, .release);
    executeFetchJob(job) catch |err| {
        job.ok = false;
        job.err_msg = std.fmt.allocPrint(job.gpa, "fetch failed: {s}", .{@errorName(err)}) catch null;
    };
}

fn executeFetchJob(job: *FetchJob) !void {
    const uri = try std.Uri.parse(job.url);
    const method = parseHttpMethod(job.method);
    var client: std.http.Client = .{ .allocator = job.gpa, .io = job.io };
    defer client.deinit();

    var req = try client.request(method, uri, .{
        .redirect_behavior = @enumFromInt(10),
        .extra_headers = job.headers,
        .keep_alive = false,
    });
    defer req.deinit();

    if (job.body) |payload| {
        req.transfer_encoding = .{ .content_length = payload.len };
        var body = try req.sendBodyUnflushed(&.{});
        try body.writer.writeAll(payload);
        try body.end();
        try req.connection.?.flush();
    } else {
        try req.sendBodiless();
    }

    var redirect_buf: [16 * 1024]u8 = undefined;
    var response = try req.receiveHead(&redirect_buf);
    job.status = @intFromEnum(response.head.status);

    var hdr_json: std.ArrayListUnmanaged(u8) = .empty;
    errdefer hdr_json.deinit(job.gpa);
    try hdr_json.append(job.gpa, '{');
    var first = true;
    var hit = response.head.iterateHeaders();
    while (hit.next()) |hdr| {
        if (!first) try hdr_json.append(job.gpa, ',');
        first = false;
        try jsonEscapeAppend(job.gpa, &hdr_json, hdr.name);
        try hdr_json.append(job.gpa, ':');
        try jsonEscapeAppend(job.gpa, &hdr_json, hdr.value);
    }
    try hdr_json.append(job.gpa, '}');
    job.resp_headers_json = try hdr_json.toOwnedSlice(job.gpa);

    var body_out = std.Io.Writer.Allocating.init(job.gpa);
    defer body_out.deinit();
    if (method != .HEAD) {
        const decompress_buf: []u8 = switch (response.head.content_encoding) {
            .identity => &.{},
            .zstd => try job.gpa.alloc(u8, std.compress.zstd.default_window_len),
            .deflate, .gzip => try job.gpa.alloc(u8, std.compress.flate.max_window_len),
            .compress => return error.UnsupportedCompressionMethod,
        };
        defer if (decompress_buf.len > 0) job.gpa.free(decompress_buf);
        var transfer_buf: [16 * 1024]u8 = undefined;
        var decompress: std.http.Decompress = undefined;
        const reader = response.readerDecompressing(&transfer_buf, &decompress, decompress_buf);
        _ = reader.streamRemaining(&body_out.writer) catch |err| switch (err) {
            error.ReadFailed => return response.bodyErr() orelse error.ReadFailed,
            else => return err,
        };
    }

    const bytes = body_out.written();
    const pz = try dupeZ(job.gpa, job.body_path);
    defer job.gpa.free(pz);
    const fd = posix.open(pz.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(posix.mode_t, 0o600));
    if (fd < 0) return error.CannotCreateBodyFile;
    defer _ = posix.close(fd);
    if (!writeAllFd(fd, bytes)) return error.BodyWriteFailed;
    job.size = bytes.len;
    job.ok = true;
}

fn httpFetchStartFn(ctx: *anyopaque, _: Value, args: []const Value) HostError!Value {
    const self = interpFrom(ctx);
    const opts_json = try argStr(self, args, 0);
    const parsed = std.json.parseFromSlice(std.json.Value, g_state.gpa, opts_json, .{}) catch
        return self.throwError("TypeError", "Invalid fetch options JSON");
    defer parsed.deinit();
    if (parsed.value != .object) return self.throwError("TypeError", "fetch options must be an object");
    const obj = parsed.value.object;
    const url_v = obj.get("url") orelse return self.throwError("TypeError", "fetch missing url");
    const body_path_v = obj.get("bodyPath") orelse return self.throwError("TypeError", "fetch missing bodyPath");
    if (url_v != .string or body_path_v != .string) return self.throwError("TypeError", "fetch url/bodyPath must be strings");

    const method_str = if (obj.get("method")) |m| (if (m == .string and m.string.len > 0) m.string else "GET") else "GET";
    var hdr_list: std.ArrayListUnmanaged(std.http.Header) = .empty;
    errdefer {
        for (hdr_list.items) |h| {
            g_state.gpa.free(h.name);
            g_state.gpa.free(h.value);
        }
        hdr_list.deinit(g_state.gpa);
    }
    if (obj.get("headers")) |hv| {
        if (hv == .object) {
            var it = hv.object.iterator();
            while (it.next()) |kv| {
                if (kv.value_ptr.* != .string) continue;
                const k = g_state.gpa.dupe(u8, kv.key_ptr.*) catch return error.OutOfMemory;
                errdefer g_state.gpa.free(k);
                const v = g_state.gpa.dupe(u8, kv.value_ptr.string) catch return error.OutOfMemory;
                errdefer g_state.gpa.free(v);
                hdr_list.append(g_state.gpa, .{ .name = k, .value = v }) catch return error.OutOfMemory;
            }
        }
    }
    const body_dup: ?[]u8 = if (obj.get("body")) |bv| (if (bv == .string) (g_state.gpa.dupe(u8, bv.string) catch return error.OutOfMemory) else null) else null;
    errdefer if (body_dup) |b| g_state.gpa.free(b);

    const url_dup = g_state.gpa.dupe(u8, url_v.string) catch return error.OutOfMemory;
    errdefer g_state.gpa.free(url_dup);
    const method_dup = g_state.gpa.dupe(u8, method_str) catch return error.OutOfMemory;
    errdefer g_state.gpa.free(method_dup);
    const body_path_dup = g_state.gpa.dupe(u8, body_path_v.string) catch return error.OutOfMemory;
    errdefer g_state.gpa.free(body_path_dup);
    const job = g_state.gpa.create(FetchJob) catch return error.OutOfMemory;
    errdefer g_state.gpa.destroy(job);
    const owned_headers = hdr_list.toOwnedSlice(g_state.gpa) catch return error.OutOfMemory;
    job.* = .{
        .gpa = g_state.gpa,
        .io = g_state.io,
        .url = url_dup,
        .method = method_dup,
        .headers = owned_headers,
        .body = body_dup,
        .body_path = body_path_dup,
    };

    const id = g_state.next_fetch_id;
    g_state.next_fetch_id += 1;
    g_state.pending_fetches.put(g_state.gpa, id, job) catch {
        job.deinit();
        return error.OutOfMemory;
    };
    const thread = std.Thread.spawn(.{}, runFetchJob, .{job}) catch {
        _ = g_state.pending_fetches.remove(id);
        job.deinit();
        return self.throwError("Error", "Could not spawn HTTP fetch thread");
    };
    job.thread = thread;
    return Value.num(@floatFromInt(id));
}

fn httpFetchPollFn(ctx: *anyopaque, _: Value, args: []const Value) HostError!Value {
    const self = interpFrom(ctx);
    const id = argInt(u32, args, 0, 0);
    const job = g_state.pending_fetches.get(id) orelse return Value.nul();
    if (!job.done.load(.acquire)) return Value.nul();
    _ = g_state.pending_fetches.remove(id);
    defer job.deinit();

    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(g_state.gpa);
    if (job.ok) {
        var hdr_buf: [128]u8 = undefined;
        const prefix = std.fmt.bufPrint(&hdr_buf, "{{\"ok\":true,\"status\":{d},\"size\":{d},\"headers\":", .{ job.status, job.size }) catch unreachable;
        try out.appendSlice(g_state.gpa, prefix);
        try out.appendSlice(g_state.gpa, job.resp_headers_json orelse "{}");
        try out.append(g_state.gpa, '}');
    } else {
        try out.appendSlice(g_state.gpa, "{\"ok\":false,\"error\":");
        try jsonEscapeAppend(g_state.gpa, &out, job.err_msg orelse "fetch failed");
        try out.append(g_state.gpa, '}');
    }
    return try Value.strAlloc(self.arena, out.items);
}

// --- Native POSIX Loopback HTTP/1.1 Server (Bun.serve) ---

fn httpFinishFn(ctx: *anyopaque, _: Value, args: []const Value) HostError!Value {
    const self = interpFrom(ctx);
    const req_id = argInt(u32, args, 0, 0);
    const payload = try argStr(self, args, 1);
    if (g_state.pending_http_clients.fetchRemove(req_id)) |kv| {
        const client_fd = kv.value;
        defer _ = posix.close(client_fd);
        writeJsonHttpResponse(client_fd, payload) catch {};
    }
    return Value.undef();
}

fn httpStopFn(_: *anyopaque, _: Value, _: []const Value) HostError!Value {
    g_state.active_server_stop = true;
    if (g_state.active_server_fd >= 0) {
        _ = posix.close(g_state.active_server_fd);
        g_state.active_server_fd = -1;
    }
    return Value.undef();
}

fn httpServeFn(ctx: *anyopaque, _: Value, args: []const Value) HostError!Value {
    const self = interpFrom(ctx);
    const hostname = try argStr(self, args, 0);
    const port = argInt(u16, args, 1, 0);
    if (args.len < 3 or !args[2].isObject()) return self.throwError("TypeError", "httpServe requires handler function");

    const fd = posix.socket(posix.AF.INET, posix.SOCK.STREAM, 0);
    if (fd < 0) return self.throwError("Error", "socket() failed");
    var opt: c_int = 1;
    _ = posix.setsockopt(fd, posix.SOL.SOCKET, posix.SO.REUSEADDR, &opt, @sizeOf(c_int));

    var addr: posix.sockaddr.in = std.mem.zeroes(posix.sockaddr.in);
    addr.family = posix.AF.INET;
    addr.port = std.mem.nativeToBig(u16, port);
    const host_z = try toZ(g_state.gpa, if (hostname.len > 0) hostname else "127.0.0.1");
    defer g_state.gpa.free(host_z);
    if (inet_pton(posix.AF.INET, host_z.ptr, &addr.addr) != 1) {
        addr.addr = std.mem.nativeToBig(u32, 0x7f000001);
    }

    if (posix.bind(fd, @ptrCast(&addr), @sizeOf(posix.sockaddr.in)) != 0) {
        _ = posix.close(fd);
        return self.throwError("Error", "bind() failed");
    }
    if (posix.listen(fd, 64) != 0) {
        _ = posix.close(fd);
        return self.throwError("Error", "listen() failed");
    }
    setCloexec(fd);

    var bound_addr: posix.sockaddr.in = std.mem.zeroes(posix.sockaddr.in);
    var bound_len: posix.socklen_t = @sizeOf(posix.sockaddr.in);
    _ = posix.getsockname(fd, @ptrCast(&bound_addr), &bound_len);
    const bound_port = std.mem.bigToNative(u16, bound_addr.port);

    if (g_state.active_server_fd >= 0) {
        _ = posix.close(g_state.active_server_fd);
    }
    if (g_state.active_server_handler) |old_handler| {
        if (g_state.context) |js_ctx| _ = js_ctx.unprotectValue(old_handler);
        g_state.active_server_handler = null;
    }
    g_state.active_server_fd = fd;
    g_state.active_server_port = bound_port;
    g_state.active_server_stop = false;
    if (g_state.context) |js_ctx| {
        g_state.active_server_handler = js_ctx.protectValue(args[2]) catch return error.OutOfMemory;
    }

    const obj = try self.newObject();
    const o = obj.asObj();
    try o.setOwn(self.arena, self.root_shape, "port", Value.num(@floatFromInt(bound_port)));
    try o.setOwn(self.arena, self.root_shape, "hostname", try Value.strAlloc(self.arena, hostname));
    try js.setNative(self.arena, self.root_shape, o, "stop", 0, httpStopFn);
    return obj;
}

const MAX_HTTP_REQ_BYTES: usize = 4 * 1024 * 1024;

fn isValidHeaderToken(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |ch| {
        if (ch <= 0x20 or ch == 0x7f or ch == ':') return false;
    }
    return true;
}

fn isSafeHeaderValue(s: []const u8) bool {
    for (s) |ch| {
        if (ch == '\r' or ch == '\n' or ch == 0) return false;
    }
    return true;
}

fn setEventTickFn(ctx: *anyopaque, _: Value, args: []const Value) HostError!Value {
    const self = interpFrom(ctx);
    if (args.len < 1 or !args[0].isObject()) return self.throwError("TypeError", "setEventTick requires function");
    if (g_state.event_tick) |old| {
        if (g_state.context) |js_ctx| _ = js_ctx.unprotectValue(old);
        g_state.event_tick = null;
    }
    if (g_state.context) |js_ctx| {
        g_state.event_tick = js_ctx.protectValue(args[0]) catch return error.OutOfMemory;
    }
    return Value.undef();
}

/// Unified POSIX event loop driving `Bun.serve`, async child processes,
/// timers (`setTimeout`/`setInterval`/`Bun.sleep`), and POSIX signals.
pub fn runEventLoop(js_ctx: *js.Context) !void {
    while (true) {
        const sig = g_pending_signal.swap(0, .acq_rel);
        const server_alive = g_state.active_server_fd >= 0 and !g_state.active_server_stop;

        var has_js_work = false;
        if (g_state.event_tick) |tick| {
            const v_sig = try js_ctx.createHostValue(.{ .number = @floatFromInt(sig) });
            defer _ = js_ctx.unprotectValue(v_sig);
            const res = js_ctx.callProtected(tick, null, &.{v_sig}) catch null;
            if (res) |r| {
                defer _ = js_ctx.unprotectValue(r);
                has_js_work = r.get().toBoolean();
            }
        } else if (sig != 0) {
            posix.exit(128 + sig);
        }

        const still_serving = g_state.active_server_fd >= 0 and !g_state.active_server_stop;
        const has_pending = has_js_work or g_state.pending_http_clients.count() > 0 or g_state.pending_fetches.count() > 0;
        if (!still_serving and !has_pending) break;

        if (still_serving) {
            var pfd = [1]PollFd{.{ .fd = g_state.active_server_fd, .events = POLLIN, .revents = 0 }};
            const wait_ms: c_int = if (has_pending) 10 else 150;
            const ready = poll(&pfd, 1, wait_ms);
            if (ready > 0 and (pfd[0].revents & POLLIN) != 0) {
                // Accept and dispatch incoming requests without blocking on async handlers.
                var accepted: usize = 0;
                while (accepted < 16) : (accepted += 1) {
                    const client_fd = posix.accept(g_state.active_server_fd, null, null);
                    if (client_fd < 0) break;
                    setCloexec(client_fd);
                    var tv = SockTimeVal{ .tv_sec = 10, .tv_usec = 0 };
                    _ = posix.setsockopt(client_fd, posix.SOL.SOCKET, posix.SO.RCVTIMEO, &tv, @sizeOf(SockTimeVal));
                    _ = posix.setsockopt(client_fd, posix.SOL.SOCKET, posix.SO.SNDTIMEO, &tv, @sizeOf(SockTimeVal));
                    handleHttpClient(js_ctx, client_fd) catch {};
                    // Check if another connection is already queued before returning to JS tick.
                    var more = [1]PollFd{.{ .fd = g_state.active_server_fd, .events = POLLIN, .revents = 0 }};
                    if (poll(&more, 1, 0) <= 0 or (more[0].revents & POLLIN) == 0) break;
                }
            }
        } else {
            // No HTTP server, only async children/timers/fetches — sleep 10ms between ticks.
            var req: TimeSpec = .{ .tv_sec = 0, .tv_nsec = 10_000_000 };
            _ = nanosleep(&req, null);
        }
        _ = server_alive;
    }
}

/// Legacy alias kept for callers expecting `runHttpEventLoop`.
pub fn runHttpEventLoop(js_ctx: *js.Context) !void {
    return runEventLoop(js_ctx);
}

fn handleHttpClient(js_ctx: *js.Context, client_fd: c_int) !void {
    const handler = g_state.active_server_handler orelse {
        _ = posix.close(client_fd);
        return;
    };
    var owned_fd = true;
    errdefer if (owned_fd) {
        _ = posix.close(client_fd);
    };
    var req_buf: std.ArrayListUnmanaged(u8) = .empty;
    defer req_buf.deinit(g_state.gpa);
    var chunk: [8192]u8 = undefined;
    var header_end: ?usize = null;
    var content_length: usize = 0;

    while (req_buf.items.len < MAX_HTTP_REQ_BYTES) {
        const n = posix.read(client_fd, &chunk, chunk.len);
        if (n < 0) {
            if (posix.errno(n) == .INTR) continue;
            break;
        }
        if (n == 0) break;
        try req_buf.appendSlice(g_state.gpa, chunk[0..@intCast(n)]);
        if (header_end == null) {
            if (std.mem.indexOf(u8, req_buf.items, "\r\n\r\n")) |idx| {
                header_end = idx + 4;
                const hdr_block = req_buf.items[0..idx];
                var lines = std.mem.splitSequence(u8, hdr_block, "\r\n");
                _ = lines.next();
                while (lines.next()) |line| {
                    if (std.ascii.startsWithIgnoreCase(line, "content-length:")) {
                        const v = std.mem.trim(u8, line["content-length:".len..], " \t");
                        const parsed_len = std.fmt.parseInt(usize, v, 10) catch {
                            _ = writeAllFd(client_fd, "HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
                            _ = posix.close(client_fd);
                            return;
                        };
                        if (parsed_len > MAX_HTTP_REQ_BYTES) {
                            _ = writeAllFd(client_fd, "HTTP/1.1 413 Payload Too Large\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
                            _ = posix.close(client_fd);
                            return;
                        }
                        content_length = parsed_len;
                    }
                }
            }
        }
        if (header_end) |he| {
            if (req_buf.items.len - he >= content_length) break;
        }
    }

    const he = header_end orelse {
        _ = posix.close(client_fd);
        return;
    };
    const hdr_block = req_buf.items[0 .. he - 4];
    var lines = std.mem.splitSequence(u8, hdr_block, "\r\n");
    const req_line = lines.next() orelse {
        _ = posix.close(client_fd);
        return;
    };
    var parts = std.mem.splitScalar(u8, req_line, ' ');
    const method = parts.next() orelse "GET";
    const raw_path = parts.next() orelse "/";

    var hdr_json: std.ArrayListUnmanaged(u8) = .empty;
    defer hdr_json.deinit(g_state.gpa);
    try hdr_json.append(g_state.gpa, '{');
    var first = true;
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const k = std.mem.trim(u8, line[0..colon], " \t");
        const v = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (!first) try hdr_json.append(g_state.gpa, ',');
        first = false;
        try jsonEscapeAppend(g_state.gpa, &hdr_json, k);
        try hdr_json.append(g_state.gpa, ':');
        try jsonEscapeAppend(g_state.gpa, &hdr_json, v);
    }
    try hdr_json.append(g_state.gpa, '}');

    const avail = if (req_buf.items.len > he) req_buf.items.len - he else 0;
    const body_slice = req_buf.items[he .. he + @min(avail, content_length)];

    const req_id = g_state.next_http_req_id;
    g_state.next_http_req_id += 1;

    const v_req_id = try js_ctx.createHostValue(.{ .number = @floatFromInt(req_id) });
    defer _ = js_ctx.unprotectValue(v_req_id);
    const v_method = try js_ctx.createHostValue(.{ .string = method });
    defer _ = js_ctx.unprotectValue(v_method);
    const v_path = try js_ctx.createHostValue(.{ .string = raw_path });
    defer _ = js_ctx.unprotectValue(v_path);
    const v_hdrs = try js_ctx.createHostValue(.{ .string = hdr_json.items });
    defer _ = js_ctx.unprotectValue(v_hdrs);
    const v_body = js_ctx.createHostValue(.{ .string = body_slice }) catch blk: {
        break :blk try js_ctx.createHostValue(.{ .typed_array = .{ .kind = .u8, .bytes = body_slice } });
    };
    defer _ = js_ctx.unprotectValue(v_body);

    try g_state.pending_http_clients.put(g_state.gpa, req_id, client_fd);
    owned_fd = false;

    const res_val = js_ctx.callProtected(handler, null, &.{ v_req_id, v_method, v_path, v_hdrs, v_body }) catch {
        if (g_state.pending_http_clients.fetchRemove(req_id)) |kv| {
            _ = writeAllFd(kv.value, "HTTP/1.1 500 Internal Server Error\r\nContent-Length: 21\r\nConnection: close\r\n\r\nInternal Server Error");
            _ = posix.close(kv.value);
        }
        return;
    };
    defer _ = js_ctx.unprotectValue(res_val);
}

fn writeJsonHttpResponse(client_fd: c_int, reply_json: []const u8) !void {
    const parsed = std.json.parseFromSlice(std.json.Value, g_state.gpa, reply_json, .{}) catch {
        _ = writeAllFd(client_fd, "HTTP/1.1 500 Internal Server Error\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
        return;
    };
    defer parsed.deinit();

    if (parsed.value != .object) {
        _ = writeAllFd(client_fd, "HTTP/1.1 500 Internal Server Error\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
        return;
    }
    const root = parsed.value.object;
    const raw_status: i64 = if (root.get("status")) |s| (if (s == .integer) s.integer else 200) else 200;
    const status_code: u16 = if (raw_status >= 100 and raw_status <= 599) @intCast(raw_status) else 200;
    var owned_file_bytes: ?[]u8 = null;
    defer if (owned_file_bytes) |b| g_state.gpa.free(b);
    const body: []const u8 = blk: {
        if (root.get("filePath")) |fp| {
            if (fp == .string and fp.string.len > 0) {
                owned_file_bytes = readEntireFileAlloc(g_state.gpa, fp.string) catch {
                    _ = writeAllFd(client_fd, "HTTP/1.1 404 Not Found\r\nContent-Length: 9\r\nConnection: close\r\n\r\nNot Found");
                    return;
                };
                break :blk owned_file_bytes.?;
            }
        }
        break :blk if (root.get("body")) |b| (if (b == .string) b.string else "") else "";
    };

    var resp_buf: std.ArrayListUnmanaged(u8) = .empty;
    defer resp_buf.deinit(g_state.gpa);
    var status_buf: [64]u8 = undefined;
    const status_line = std.fmt.bufPrint(&status_buf, "HTTP/1.1 {d} OK\r\n", .{status_code}) catch unreachable;
    try resp_buf.appendSlice(g_state.gpa, status_line);

    var has_ct = false;
    if (root.get("headers")) |hdrs_val| {
        if (hdrs_val == .object) {
            var it = hdrs_val.object.iterator();
            while (it.next()) |kv| {
                if (kv.value_ptr.* != .string) continue;
                if (!isValidHeaderToken(kv.key_ptr.*) or !isSafeHeaderValue(kv.value_ptr.string)) continue;
                if (std.ascii.eqlIgnoreCase(kv.key_ptr.*, "content-length")) continue;
                if (std.ascii.eqlIgnoreCase(kv.key_ptr.*, "content-type")) has_ct = true;
                try resp_buf.appendSlice(g_state.gpa, kv.key_ptr.*);
                try resp_buf.appendSlice(g_state.gpa, ": ");
                try resp_buf.appendSlice(g_state.gpa, kv.value_ptr.string);
                try resp_buf.appendSlice(g_state.gpa, "\r\n");
            }
        }
    }
    if (!has_ct) try resp_buf.appendSlice(g_state.gpa, "content-type: text/plain; charset=utf-8\r\n");
    var cl_buf: [64]u8 = undefined;
    const cl = std.fmt.bufPrint(&cl_buf, "content-length: {d}\r\nconnection: close\r\n\r\n", .{body.len}) catch unreachable;
    try resp_buf.appendSlice(g_state.gpa, cl);
    try resp_buf.appendSlice(g_state.gpa, body);
    _ = writeAllFd(client_fd, resp_buf.items);
}

pub fn install(js_ctx: *js.Context, state: *RuntimeState) !void {
    g_state = state;
    state.context = js_ctx;
    const gc_saved = js.gc.setActiveContext(js_ctx);
    defer js.gc.restoreActiveContext(gc_saved);
    const a = js_ctx.arena();
    const rs = js_ctx.root_shape;
    const host_obj = try js.gc.allocObj(a);
    host_obj.* = .{};

    const bindings = .{
        .{ "writeStdout", 1, writeStdoutFn },
        .{ "writeStderr", 1, writeStderrFn },
        .{ "exit", 1, exitFn },
        .{ "cwd", 0, cwdFn },
        .{ "chdir", 1, chdirFn },
        .{ "pid", 0, pidFn },
        .{ "ppid", 0, ppidFn },
        .{ "platform", 0, platformFn },
        .{ "arch", 0, archFn },
        .{ "execPath", 0, execPathFn },
        .{ "argvJson", 0, argvJsonFn },
        .{ "getenv", 1, getenvFn },
        .{ "setenv", 2, setenvFn },
        .{ "envKeysJson", 0, envKeysJsonFn },
        .{ "fsExists", 1, fsExistsFn },
        .{ "fsReadFile", 1, fsReadFileFn },
        .{ "fsReadFileBase64", 1, fsReadFileBase64Fn },
        .{ "fsReadSliceBase64", 3, fsReadSliceBase64Fn },
        .{ "fsReadInto", 5, fsReadIntoFn },
        .{ "fsWriteFrom", 5, fsWriteFromFn },
        .{ "fsWriteFile", 2, fsWriteFileFn },
        .{ "fsWriteFileBase64", 3, fsWriteFileBase64Fn },
        .{ "fsAppendFile", 2, fsAppendFileFn },
        .{ "fsMkdir", 2, fsMkdirFn },
        .{ "fsRm", 3, fsRmFn },
        .{ "fsRmdir", 1, fsRmdirFn },
        .{ "fsUnlink", 1, fsUnlinkFn },
        .{ "fsRename", 2, fsRenameFn },
        .{ "fsCopyFile", 2, fsCopyFileFn },
        .{ "fsChmod", 2, fsChmodFn },
        .{ "fsRealpath", 1, fsRealpathFn },
        .{ "fsStat", 2, fsStatFn },
        .{ "fsOpendirCheck", 1, fsOpendirCheckFn },
        .{ "fsAccess", 2, fsAccessFn },
        .{ "fsTruncate", 2, fsTruncateFn },
        .{ "fsStatfs", 1, fsStatfsFn },
        .{ "fsReaddir", 1, fsReaddirFn },
        .{ "osHomedir", 0, osHomedirFn },
        .{ "osTmpdir", 0, osTmpdirFn },
        .{ "osHostname", 0, osHostnameFn },
        .{ "osRelease", 0, osReleaseFn },
        .{ "osTotalmem", 0, osTotalmemFn },
        .{ "osFreemem", 0, osFreememFn },
        .{ "osCpuCount", 0, osCpuCountFn },
        .{ "osUptime", 0, osUptimeFn },
        .{ "osLoadavg", 0, osLoadavgFn },
        .{ "osUserInfo", 0, osUserInfoFn },
        .{ "cryptoSha256Hex", 1, cryptoSha256HexFn },
        .{ "cryptoSha256Base64", 1, cryptoSha256Base64Fn },
        .{ "cryptoSha256Create", 0, cryptoSha256CreateFn },
        .{ "cryptoSha256Update", 2, cryptoSha256UpdateFn },
        .{ "cryptoSha256DigestHex", 1, cryptoSha256DigestHexFn },
        .{ "cryptoRandomBytesHex", 1, cryptoRandomBytesHexFn },
        .{ "cryptoRandomUUID", 0, cryptoRandomUUIDFn },
        .{ "procSpawnSync", 2, procSpawnSyncFn },
        .{ "procSpawnAsync", 2, procSpawnAsyncFn },
        .{ "procSpawnDetached", 2, procSpawnDetachedFn },
        .{ "procWait", 2, procWaitFn },
        .{ "procKill", 2, procKillFn },
        .{ "fdReadBase64", 2, fdReadBase64Fn },
        .{ "fdClose", 1, fdCloseFn },
        .{ "sleepMs", 1, sleepMsFn },
        .{ "sqlOpen", 1, sqlOpenFn },
        .{ "sqlClose", 1, sqlCloseFn },
        .{ "sqlExec", 2, sqlExecFn },
        .{ "sqlQueryAll", 3, sqlQueryAllFn },
        .{ "sqlQueryGet", 3, sqlQueryGetFn },
        .{ "sqlRun", 3, sqlRunFn },
        .{ "httpServe", 3, httpServeFn },
        .{ "httpFinish", 2, httpFinishFn },
        .{ "httpFetchStart", 1, httpFetchStartFn },
        .{ "httpFetchPoll", 1, httpFetchPollFn },
        .{ "setEventTick", 1, setEventTickFn },
    };
    _ = signal(@intFromEnum(posix.SIG.INT), onPosixSignal);
    _ = signal(@intFromEnum(posix.SIG.TERM), onPosixSignal);
    _ = signal(@intFromEnum(posix.SIG.HUP), onPosixSignal);
    inline for (bindings) |b| {
        try js.setNative(a, rs, host_obj, b[0], b[1], b[2]);
    }
    try js_ctx.env.put("__zigjs", Value.obj(host_obj));
    if (js_ctx.env.get("globalThis")) |gt| {
        if (gt.isObject()) try gt.asObj().setOwn(a, rs, "__zigjs", Value.obj(host_obj));
    }
    _ = try js_ctx.evaluate(@embedFile("bootstrap.js"));
}
