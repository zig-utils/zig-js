//! `zig-js-runtime` — compact (~4.5 MB) standalone JavaScript app runtime and
//! single-file executable compiler powered by slim `zig-js`.
//!
//! Usage:
//!   zig-js-runtime run <script.js> [args...]
//!   zig-js-runtime eval <code>
//!   zig-js-runtime compile <bundle.js> -o <outfile>
//!   zig-js-runtime --version
//!
//! When invoked as a compiled app (trailer `\x00ZIGJSAPP\x01` + u64 len + u32 crc32
//! at EOF), executes the embedded JS bundle directly with zero external runtime.

const std = @import("std");
const builtin = @import("builtin");
const js = @import("js");
const host = @import("host.zig");
const runtime_options = @import("runtime_options");

const posix = std.c;

extern "c" fn chmod(path: [*:0]const u8, mode: posix.mode_t) c_int;
extern "c" fn _NSGetExecutablePath(buf: [*]u8, bufsize: *u32) c_int;
extern "c" fn readlink(path: [*:0]const u8, buf: [*]u8, bufsiz: usize) isize;
extern "c" fn execvp(file: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;

const TRAILER_MAGIC = "\x00ZIGJSAPP\x01"; // 10 bytes
const TRAILER_SIZE: usize = TRAILER_MAGIC.len + 8 + 4; // 22 bytes

fn writeFdAll(fd: c_int, msg: []const u8) void {
    var off: usize = 0;
    while (off < msg.len) {
        const n = posix.write(fd, msg.ptr + off, msg.len - off);
        if (n < 0) {
            if (posix.errno(n) == .INTR) continue;
            break;
        }
        if (n == 0) break;
        off += @intCast(n);
    }
}

fn writeStderr(msg: []const u8) void {
    writeFdAll(2, msg);
}

fn writeStdout(msg: []const u8) void {
    writeFdAll(1, msg);
}

fn selfExecPath(alloc: std.mem.Allocator, argv0: []const u8) ![]u8 {
    if (builtin.os.tag == .macos) {
        var buf: [4096]u8 = undefined;
        var sz: u32 = buf.len;
        if (_NSGetExecutablePath(&buf, &sz) == 0) {
            return alloc.dupe(u8, std.mem.sliceTo(&buf, 0));
        }
    } else if (builtin.os.tag == .linux) {
        var buf: [4096]u8 = undefined;
        const n = readlink("/proc/self/exe", &buf, buf.len);
        if (n > 0) {
            return alloc.dupe(u8, buf[0..@intCast(n)]);
        }
    }
    return alloc.dupe(u8, argv0);
}

fn readEmbeddedPayload(alloc: std.mem.Allocator, exe_path: []const u8) ?[]u8 {
    const pz = host.dupeZ(alloc, exe_path) catch return null;
    defer alloc.free(pz);
    const fd = posix.open(pz.ptr, .{ .ACCMODE = .RDONLY }, @as(posix.mode_t, 0));
    if (fd < 0) return null;
    defer _ = posix.close(fd);
    var st: posix.Stat = undefined;
    if (posix.fstat(fd, &st) != 0) return null;
    const total: usize = @intCast(st.size);
    if (total < TRAILER_SIZE) return null;

    var trailer: [TRAILER_SIZE]u8 = undefined;
    if (posix.lseek(fd, @intCast(total - TRAILER_SIZE), posix.SEEK.SET) < 0) return null;
    {
        var t_off: usize = 0;
        while (t_off < TRAILER_SIZE) {
            const n = posix.read(fd, trailer[t_off..].ptr, TRAILER_SIZE - t_off);
            if (n < 0) {
                if (posix.errno(n) == .INTR) continue;
                return null;
            }
            if (n == 0) return null;
            t_off += @intCast(n);
        }
    }
    if (!std.mem.eql(u8, trailer[0..TRAILER_MAGIC.len], TRAILER_MAGIC)) return null;

    const payload_len = std.mem.readInt(u64, trailer[TRAILER_MAGIC.len..][0..8], .little);
    const expected_crc = std.mem.readInt(u32, trailer[TRAILER_MAGIC.len + 8 ..][0..4], .little);
    if (payload_len == 0 or payload_len > total - TRAILER_SIZE) return null;

    const payload = alloc.alloc(u8, @intCast(payload_len)) catch return null;
    if (posix.lseek(fd, @intCast(total - TRAILER_SIZE - @as(usize, @intCast(payload_len))), posix.SEEK.SET) < 0) {
        alloc.free(payload);
        return null;
    }
    var off: usize = 0;
    while (off < payload.len) {
        const n = posix.read(fd, payload.ptr + off, payload.len - off);
        if (n < 0) {
            if (posix.errno(n) == .INTR) continue;
            alloc.free(payload);
            return null;
        }
        if (n == 0) {
            alloc.free(payload);
            return null;
        }
        off += @intCast(n);
    }
    const actual_crc = std.hash.Crc32.hash(payload);
    if (actual_crc != expected_crc) {
        alloc.free(payload);
        return null;
    }
    return payload;
}

fn readBundleSiblingPayload(alloc: std.mem.Allocator, exe_path: []const u8) ?[]u8 {
    const dir = std.fs.path.dirname(exe_path) orelse return null;
    const candidates = [_][]const u8{
        "../Resources/launcher.bundle.js",
        "../Resources/app.bundle.js",
    };
    for (candidates) |rel| {
        const full = std.fmt.allocPrint(alloc, "{s}/{s}", .{ dir, rel }) catch continue;
        defer alloc.free(full);
        const bytes = host.readEntireFileAlloc(alloc, full) catch continue;
        if (bytes.len > 0) return bytes;
        alloc.free(bytes);
    }
    return null;
}

fn compileStandalone(alloc: std.mem.Allocator, exe_path: []const u8, bundle_path: []const u8, out_path: []const u8) !void {
    const runtime_bytes = try host.readEntireFileAlloc(alloc, exe_path);
    defer alloc.free(runtime_bytes);
    const payload = try host.readEntireFileAlloc(alloc, bundle_path);
    defer alloc.free(payload);

    var base_len = runtime_bytes.len;
    if (base_len >= TRAILER_SIZE and std.mem.eql(u8, runtime_bytes[base_len - TRAILER_SIZE .. base_len - TRAILER_SIZE + TRAILER_MAGIC.len], TRAILER_MAGIC)) {
        const prev_len = std.mem.readInt(u64, runtime_bytes[base_len - 12 ..][0..8], .little);
        if (prev_len <= base_len - TRAILER_SIZE) base_len -= @as(usize, @intCast(prev_len)) + TRAILER_SIZE;
    }

    var trailer: [TRAILER_SIZE]u8 = undefined;
    @memcpy(trailer[0..TRAILER_MAGIC.len], TRAILER_MAGIC);
    std.mem.writeInt(u64, trailer[TRAILER_MAGIC.len..][0..8], payload.len, .little);
    std.mem.writeInt(u32, trailer[TRAILER_MAGIC.len + 8 ..][0..4], std.hash.Crc32.hash(payload), .little);

    const out_z = try host.dupeZ(alloc, out_path);
    defer alloc.free(out_z);
    {
        const fd = posix.open(out_z.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(posix.mode_t, 0o755));
        if (fd < 0) return error.CannotCreateOutput;
        defer _ = posix.close(fd);

        inline for (.{ runtime_bytes[0..base_len], payload, trailer[0..] }) |slice| {
            var off: usize = 0;
            while (off < slice.len) {
                const n = posix.write(fd, slice.ptr + off, slice.len - off);
                if (n < 0) {
                    if (posix.errno(n) == .INTR) continue;
                    return error.WriteFailed;
                }
                if (n == 0) return error.WriteFailed;
                off += @intCast(n);
            }
        }
    }
    _ = chmod(out_z.ptr, 0o755);
    // Appending a trailer modifies the last signed Mach-O page on Apple Silicon;
    // refresh the ad-hoc signature so macOS does not SIGKILL the output binary.
    if (builtin.os.tag == .macos) {
        const pid = posix.fork();
        if (pid == 0) {
            const devnull = posix.open("/dev/null", .{ .ACCMODE = .WRONLY }, @as(posix.mode_t, 0));
            if (devnull >= 0) {
                _ = posix.dup2(devnull, 1);
                _ = posix.dup2(devnull, 2);
                _ = posix.close(devnull);
            }
            const sign_argv = [_:null]?[*:0]const u8{ "/usr/bin/codesign", "--force", "--sign", "-", out_z.ptr, null };
            _ = execvp("/usr/bin/codesign", &sign_argv);
            posix._exit(127);
        } else if (pid > 0) {
            var status: c_int = 0;
            _ = posix.waitpid(pid, &status, 0);
        }
    }
}

fn runSource(alloc: std.mem.Allocator, io: std.Io, exe_path: []const u8, argv: []const []const u8, source: []const u8) !void {
    const js_ctx = try js.Context.createWith(alloc, .{
        .enable_gc = true,
        .enable_jit = false,
        .heap_limit_bytes = 256 * 1024 * 1024,
    });
    defer js_ctx.destroy();

    var state = host.RuntimeState{
        .gpa = alloc,
        .io = io,
        .argv = argv,
        .exec_path = exe_path,
    };
    defer state.deinit();

    host.install(js_ctx, &state) catch |err| {
        if (js_ctx.exception) |exc| {
            const msg = exc.toString(js_ctx.arena()) catch "Bootstrap exception";
            writeStderr("zig-js-runtime bootstrap error: ");
            writeStderr(msg);
            writeStderr("\n");
        } else {
            writeStderr("zig-js-runtime bootstrap error: ");
            writeStderr(@errorName(err));
            writeStderr("\n");
        }
        posix.exit(1);
    };
    _ = js_ctx.evaluate(source) catch |err| {
        if (js_ctx.exception) |exc| {
            const msg = exc.toString(js_ctx.arena()) catch "Uncaught JavaScript exception";
            writeStderr("zig-js-runtime error: ");
            writeStderr(msg);
            writeStderr("\n");
        } else {
            const msg = std.fmt.allocPrint(alloc, "zig-js-runtime error: {s}\n", .{@errorName(err)}) catch "zig-js-runtime error\n";
            defer alloc.free(msg);
            writeStderr(msg);
        }
        posix.exit(1);
    };

    try host.runEventLoop(js_ctx);
}

pub fn main(init: std.process.Init) !void {
    const alloc = std.heap.c_allocator;
    const io = init.io;
    var raw_args: std.ArrayListUnmanaged([]const u8) = .empty;
    defer raw_args.deinit(alloc);
    var it = init.minimal.args.iterate();
    while (it.next()) |arg| try raw_args.append(alloc, arg);

    const argv0 = if (raw_args.items.len > 0) raw_args.items[0] else "zig-js-runtime";
    const exe_path = try selfExecPath(alloc, argv0);
    defer alloc.free(exe_path);

    if (readEmbeddedPayload(alloc, exe_path) orelse readBundleSiblingPayload(alloc, exe_path)) |payload| {
        defer alloc.free(payload);
        var app_argv: std.ArrayListUnmanaged([]const u8) = .empty;
        defer app_argv.deinit(alloc);
        try app_argv.append(alloc, exe_path);
        try app_argv.append(alloc, exe_path);
        if (raw_args.items.len > 1) try app_argv.appendSlice(alloc, raw_args.items[1..]);
        try runSource(alloc, io, exe_path, app_argv.items, payload);
        return;
    }

    if (raw_args.items.len < 2) {
        writeStdout("zig-js-runtime " ++ runtime_options.version ++ " (slim zig-js)\nUsage:\n  zig-js-runtime run <script.js> [args...]\n  zig-js-runtime eval <code>\n  zig-js-runtime compile <bundle.js> -o <outfile>\n");
        return;
    }

    const cmd = raw_args.items[1];
    if (std.mem.eql(u8, cmd, "--version") or std.mem.eql(u8, cmd, "-v")) {
        writeStdout("zig-js-runtime " ++ runtime_options.version ++ "\n");
        return;
    }
    if (std.mem.eql(u8, cmd, "eval") and raw_args.items.len >= 3) {
        try runSource(alloc, io, exe_path, raw_args.items, raw_args.items[2]);
        return;
    }
    if (std.mem.eql(u8, cmd, "compile") and raw_args.items.len >= 3) {
        const bundle = raw_args.items[2];
        var outfile: []const u8 = "app";
        var i: usize = 3;
        while (i < raw_args.items.len) : (i += 1) {
            if ((std.mem.eql(u8, raw_args.items[i], "-o") or std.mem.eql(u8, raw_args.items[i], "--outfile")) and i + 1 < raw_args.items.len) {
                outfile = raw_args.items[i + 1];
                i += 1;
            }
        }
        try compileStandalone(alloc, exe_path, bundle, outfile);
        const msg = try std.fmt.allocPrint(alloc, "Compiled standalone zig-js executable -> {s}\n", .{outfile});
        defer alloc.free(msg);
        writeStdout(msg);
        return;
    }

    const script_idx: usize = if (std.mem.eql(u8, cmd, "run")) 2 else 1;
    if (script_idx >= raw_args.items.len) {
        writeStderr("Missing script path\n");
        posix.exit(1);
    }
    const script_path = raw_args.items[script_idx];
    const source = host.readEntireFileAlloc(alloc, script_path) catch {
        writeStderr("Cannot read script file\n");
        posix.exit(1);
    };
    defer alloc.free(source);
    var run_argv: std.ArrayListUnmanaged([]const u8) = .empty;
    defer run_argv.deinit(alloc);
    try run_argv.append(alloc, exe_path);
    try run_argv.appendSlice(alloc, raw_args.items[script_idx..]);
    try runSource(alloc, io, exe_path, run_argv.items, source);
}
