//! THROWAWAY diagnostic. Two modes over the test262 `test/language` tree:
//!   (default)  parse-only: prints `err<TAB>tokKind<TAB>snippet<TAB>path` for
//!              every parse failure.
//!   `run`      full eval: prints `name<TAB>message` for every runtime throw, so
//!              the highest-leverage missing builtin/semantic is found via
//!              `| sort | uniq -c | sort -rn`. Tests with `includes:` are skipped
//!              in run-mode (their harness helpers aren't loaded), to cut noise.
//! Delete after use.

const std = @import("std");
const js = @import("js");
const build_options = @import("build_options");
const Parser = js.Parser;

const harness_shim =
    \\function Test262Error(message) { this.message = message || ""; this.name = "Test262Error"; }
    \\Test262Error.thrower = function (message) { throw new Test262Error(message); };
    \\function $ERROR(message) { throw new Test262Error(message); }
    \\function $DONOTEVALUATE() { throw "Test262: This statement should not be evaluated."; }
    \\var assert = function (m, msg) { if (m === true) return; throw new Test262Error(msg || "Expected true"); };
    \\assert._isSameValue = function (a, b) { if (a === b) return a !== 0 || 1 / a === 1 / b; return a !== a && b !== b; };
    \\assert.sameValue = function (a, e, msg) { if (assert._isSameValue(a, e)) return; throw new Test262Error(msg || "SameValue"); };
    \\assert.notSameValue = function (a, u, msg) { if (!assert._isSameValue(a, u)) return; throw new Test262Error(msg || "NotSameValue"); };
    \\assert.throws = function (E, fn, msg) { try { fn(); } catch (t) { return; } throw new Test262Error(msg || "Expected throw"); };
    \\
;

const Meta = struct {
    skip: bool = false,
    negative: bool = false,
    raw: bool = false,
    only_strict: bool = false,
    async_: bool = false,
    module: bool = false,
    neg_parse: bool = false,
    includes: [12][]const u8 = undefined,
    includes_n: usize = 0,
};

fn parseMeta(src: []const u8) Meta {
    var meta: Meta = .{};
    const start = std.mem.indexOf(u8, src, "/*---") orelse return meta;
    const end_rel = std.mem.indexOf(u8, src[start..], "---*/") orelse return meta;
    const front = src[start .. start + end_rel];
    if (std.mem.indexOf(u8, front, "flags:")) |fi| {
        const flags = flagsRegion(front, fi);
        if (std.mem.indexOf(u8, flags, "module") != null or
            std.mem.indexOf(u8, flags, "async") != null) meta.skip = true;
        if (std.mem.indexOf(u8, flags, "raw") != null) meta.raw = true;
        if (std.mem.indexOf(u8, flags, "onlyStrict") != null) meta.only_strict = true;
    }
    meta.negative = std.mem.indexOf(u8, front, "negative:") != null;
    if (std.mem.indexOf(u8, front, "includes:")) |ii| {
        const after = front[ii + "includes:".len ..];
        const nl = std.mem.indexOfScalar(u8, after, '\n') orelse after.len;
        if (std.mem.indexOfScalar(u8, after, '[')) |lb| {
            if (lb < nl) {
                const rb = std.mem.indexOfScalarPos(u8, after, lb, ']') orelse after.len;
                var it = std.mem.tokenizeAny(u8, after[lb + 1 .. rb], ", \t\r");
                while (it.next()) |name| {
                    if (meta.includes_n < meta.includes.len) {
                        meta.includes[meta.includes_n] = name;
                        meta.includes_n += 1;
                    }
                }
            }
        }
    }
    return meta;
}

fn flagsRegion(front: []const u8, fi: usize) []const u8 {
    const line_end = std.mem.indexOfScalarPos(u8, front, fi, '\n') orelse front.len;
    const line = front[fi..line_end];
    if (std.mem.indexOfScalar(u8, line, '[') != null) {
        const flags_end = if (std.mem.indexOfScalar(u8, line, ']') == null)
            (if (std.mem.indexOfScalarPos(u8, front, line_end, ']')) |close| close + 1 else front.len)
        else
            line_end;
        return front[fi..flags_end];
    }

    var end = line_end;
    var pos = if (line_end < front.len) line_end + 1 else line_end;
    while (pos < front.len) {
        const next = std.mem.indexOfScalarPos(u8, front, pos, '\n') orelse front.len;
        const trimmed = trimFlagsLineLeft(front[pos..next]);
        if (trimmed.len == 0 or trimmed[0] == '-') {
            end = next;
            pos = if (next < front.len) next + 1 else next;
            continue;
        }
        break;
    }
    return front[fi..end];
}

fn trimFlagsLineLeft(line: []const u8) []const u8 {
    var i: usize = 0;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t' or line[i] == '\r')) : (i += 1) {}
    return line[i..];
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const root = build_options.root;
    const sub = "test/language";
    const root_abs = try std.fs.path.resolve(gpa, &.{root});
    defer gpa.free(root_abs);

    var args = std.process.Args.Iterator.init(init.minimal.args);
    _ = args.next();
    const first = args.next();
    // `file <abs-path>`: eval ONE test exactly like the runner (harness +
    // includes + async-done + module), printing outcome/print-buffer/exception.
    if (first != null and std.mem.eql(u8, first.?, "file")) {
        const fpath = args.next() orelse {
            std.debug.print("usage: diag file <path>\n", .{});
            return;
        };
        try fileMode(gpa, io, root_abs, fpath);
        return;
    }
    const run_mode = if (first) |m| std.mem.eql(u8, m, "run") else false;
    // Optional third arg overrides the subtree (e.g. `test/built-ins/Symbol`).
    const subtree = args.next() orelse sub;

    const path = try std.fs.path.resolve(gpa, &.{ root_abs, subtree });
    defer gpa.free(path);
    if (!pathWithinRoot(root_abs, path)) {
        std.debug.print("subtree escapes test262 root: {s}\n", .{subtree});
        return;
    }
    var dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch {
        std.debug.print("missing {s}\n", .{path});
        return;
    };
    defer dir.close(io);

    const out = std.Io.File.stdout();
    var wbuf: [4096]u8 = undefined;

    var walker = try dir.walk(gpa);
    defer walker.deinit();
    while (walker.next(io) catch null) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.basename, ".js")) continue;
        if (std.mem.endsWith(u8, entry.basename, "_FIXTURE.js")) continue;

        const src = entry.dir.readFileAlloc(io, entry.basename, gpa, .limited(1 << 20)) catch continue;
        defer gpa.free(src);
        const meta = parseMeta(src);
        if (meta.skip or meta.negative or meta.raw) continue;

        if (run_mode) {
            runOne(gpa, io, root_abs, out, &wbuf, src, meta, entry.path);
        } else {
            parseOne(gpa, out, io, &wbuf, src, entry.path);
        }
    }
}

fn fmeta(src: []const u8) Meta {
    var r: Meta = .{};
    const start = std.mem.indexOf(u8, src, "/*---") orelse return r;
    const end_rel = std.mem.indexOf(u8, src[start..], "---*/") orelse return r;
    const front = src[start .. start + end_rel];
    if (std.mem.indexOf(u8, front, "flags:")) |fi| {
        const flags = flagsRegion(front, fi);
        if (std.mem.indexOf(u8, flags, "async") != null) r.async_ = true;
        if (std.mem.indexOf(u8, flags, "module") != null) r.module = true;
        if (std.mem.indexOf(u8, flags, "raw") != null) r.raw = true;
        if (std.mem.indexOf(u8, flags, "onlyStrict") != null) r.only_strict = true;
    }
    if (std.mem.indexOf(u8, front, "negative:") != null) {
        r.negative = true;
        if (std.mem.indexOf(u8, front, "phase: parse") != null or std.mem.indexOf(u8, front, "phase:parse") != null) r.neg_parse = true;
    }
    if (std.mem.indexOf(u8, front, "includes:")) |ii| {
        const after = front[ii + "includes:".len ..];
        const nl = std.mem.indexOfScalar(u8, after, '\n') orelse after.len;
        if (std.mem.indexOfScalar(u8, after, '[')) |lb| if (lb < nl) {
            const rb = std.mem.indexOfScalarPos(u8, after, lb, ']') orelse after.len;
            var it = std.mem.tokenizeAny(u8, after[lb + 1 .. rb], ", \t\r");
            while (it.next()) |name| if (r.includes_n < r.includes.len) {
                r.includes[r.includes_n] = name;
                r.includes_n += 1;
            };
        };
    }
    return r;
}

const DiagModHost = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    root: []const u8,
    paths: std.ArrayListUnmanaged([]const u8) = .empty,
    sources: std.ArrayListUnmanaged([]const u8) = .empty,

    fn deinit(self: *DiagModHost) void {
        for (self.paths.items) |p| self.gpa.free(p);
        for (self.sources.items) |s| self.gpa.free(s);
        self.paths.deinit(self.gpa);
        self.sources.deinit(self.gpa);
    }
};

fn pathWithinRoot(root: []const u8, path: []const u8) bool {
    if (std.mem.eql(u8, root, path)) return true;
    if (!std.mem.startsWith(u8, path, root)) return false;
    if (root.len != 0 and (root[root.len - 1] == '/' or root[root.len - 1] == '\\')) return true;
    return path.len > root.len and (path[root.len] == '/' or path[root.len] == '\\');
}

fn dgModLoad(ctx: *anyopaque, referrer: []const u8, specifier: []const u8, out_path: *[]const u8) ?[]const u8 {
    const h: *DiagModHost = @ptrCast(@alignCast(ctx));
    const dir = std.fs.path.dirname(referrer) orelse ".";
    const joined = std.fs.path.resolve(h.gpa, &.{ dir, specifier }) catch return null;
    if (!pathWithinRoot(h.root, joined)) {
        h.gpa.free(joined);
        return null;
    }
    const source = std.Io.Dir.cwd().readFileAlloc(h.io, joined, h.gpa, .limited(1 << 20)) catch {
        h.gpa.free(joined);
        return null;
    };
    h.paths.append(h.gpa, joined) catch {
        h.gpa.free(source);
        h.gpa.free(joined);
        return null;
    };
    h.sources.append(h.gpa, source) catch {
        h.paths.items.len -= 1;
        h.gpa.free(source);
        h.gpa.free(joined);
        return null;
    };
    out_path.* = joined;
    return source;
}

fn fileMode(gpa: std.mem.Allocator, io: std.Io, root: []const u8, fpath: []const u8) !void {
    const src = std.Io.Dir.cwd().readFileAlloc(io, fpath, gpa, .limited(1 << 20)) catch {
        std.debug.print("cannot read {s}\n", .{fpath});
        return;
    };
    defer gpa.free(src);
    const m = fmeta(src);
    const ctx = js.Context.create(gpa) catch return;
    defer ctx.destroy();

    if (m.module) {
        // Install harness in global scope, then evaluate as module.
        if (!m.raw) {
            var hbuf: std.ArrayListUnmanaged(u8) = .empty;
            defer hbuf.deinit(gpa);
            if (readHarness(gpa, io, root, "sta.js")) |sta| {
                defer gpa.free(sta);
                hbuf.appendSlice(gpa, sta) catch {};
                hbuf.append(gpa, '\n') catch {};
            }
            if (readHarness(gpa, io, root, "assert.js")) |ass| {
                defer gpa.free(ass);
                hbuf.appendSlice(gpa, ass) catch {};
                hbuf.append(gpa, '\n') catch {};
            }
            var i: usize = 0;
            while (i < m.includes_n) : (i += 1) {
                if (readHarness(gpa, io, root, m.includes[i])) |inc| {
                    defer gpa.free(inc);
                    hbuf.appendSlice(gpa, inc) catch {};
                    hbuf.append(gpa, '\n') catch {};
                }
            }
            _ = ctx.evaluate(hbuf.items) catch {};
        }
        var host = DiagModHost{ .gpa = gpa, .io = io, .root = root };
        defer host.deinit();
        const mh = js.Context.ModuleHost{ .ctx = &host, .load = dgModLoad };
        if (ctx.evaluateModule(fpath, src, mh)) |_| {
            std.debug.print("OUTCOME: {s}\n", .{if (m.negative) "FAIL(neg-not-thrown)" else "PASS"});
        } else |err| reportErr(ctx, err, m);
        dumpBuf(ctx);
        return;
    }

    var full: std.ArrayListUnmanaged(u8) = .empty;
    defer full.deinit(gpa);
    if (m.only_strict and !m.raw) full.appendSlice(gpa, "\"use strict\";\n") catch {};
    if (!m.raw) {
        if (readHarness(gpa, io, root, "sta.js")) |sta| {
            defer gpa.free(sta);
            full.appendSlice(gpa, sta) catch {};
            full.append(gpa, '\n') catch {};
        }
        if (readHarness(gpa, io, root, "assert.js")) |ass| {
            defer gpa.free(ass);
            full.appendSlice(gpa, ass) catch {};
            full.append(gpa, '\n') catch {};
        }
        var i: usize = 0;
        while (i < m.includes_n) : (i += 1) {
            if (readHarness(gpa, io, root, m.includes[i])) |inc| {
                defer gpa.free(inc);
                full.appendSlice(gpa, inc) catch {};
                full.append(gpa, '\n') catch {};
            }
        }
        if (m.async_) {
            if (readHarness(gpa, io, root, "doneprintHandle.js")) |dph| {
                defer gpa.free(dph);
                full.appendSlice(gpa, dph) catch {};
                full.append(gpa, '\n') catch {};
            }
        }
    }
    full.appendSlice(gpa, src) catch {};
    if (ctx.evaluate(full.items)) |_| {
        if (m.negative) {
            std.debug.print("OUTCOME: FAIL(neg-not-thrown)\n", .{});
        } else if (m.async_) {
            const done = std.mem.indexOf(u8, ctx.print_buffer.items, "Test262:AsyncTestComplete") != null;
            std.debug.print("OUTCOME: {s}\n", .{if (done) "PASS" else "FAIL(async-not-done)"});
        } else std.debug.print("OUTCOME: PASS\n", .{});
    } else |err| reportErr(ctx, err, m);
    dumpBuf(ctx);
}

fn reportErr(ctx: *js.Context, err: anyerror, m: anytype) void {
    if (m.negative) {
        if (err == error.OutOfMemory) {
            std.debug.print("OUTCOME: FAIL (neg, err=OutOfMemory)\n", .{});
            return;
        }
        const ok = if (m.neg_parse) err != error.Throw else err == error.Throw;
        std.debug.print("OUTCOME: {s} (neg, err={s})\n", .{ if (ok) "PASS" else "FAIL", @errorName(err) });
        return;
    }
    var name: []const u8 = "?";
    var msg: []const u8 = "";
    if (ctx.exception) |ex| {
        if (ex.isObject()) {
            const o = ex.asObj();
            if (o.errorName().len > 0) name = o.errorName();
            if (o.getOwn("name")) |nv| if (nv.isString()) {
                name = nv.asStr();
            };
            if (o.getOwn("message")) |mv| if (mv.isString()) {
                msg = mv.asStr();
            };
        } else if (ex.isString()) {
            name = "(string)";
            msg = ex.asStr();
        } else name = @tagName(ex.kind());
    }
    std.debug.print("OUTCOME: FAIL err={s} | {s}: {s}\n", .{ @errorName(err), name, msg });
}

fn dumpBuf(ctx: *js.Context) void {
    if (ctx.print_buffer.items.len > 0) std.debug.print("PRINT: {s}\n", .{ctx.print_buffer.items});
}

fn readHarness(gpa: std.mem.Allocator, io: std.Io, root: []const u8, name: []const u8) ?[]const u8 {
    if (!safeHarnessIncludeName(name)) return null;
    const hpath = std.fs.path.join(gpa, &.{ root, "harness", name }) catch return null;
    defer gpa.free(hpath);
    return std.Io.Dir.cwd().readFileAlloc(io, hpath, gpa, .limited(1 << 20)) catch null;
}

fn safeHarnessIncludeName(name: []const u8) bool {
    if (name.len == 0 or std.fs.path.isAbsolute(name)) return false;
    var it = std.mem.splitScalar(u8, name, '/');
    while (it.next()) |part| {
        if (part.len == 0) return false;
        if (std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
        if (std.mem.indexOfScalar(u8, part, '\\') != null) return false;
    }
    return true;
}

fn runOne(gpa: std.mem.Allocator, io: std.Io, root: []const u8, out: std.Io.File, buf: []u8, src: []const u8, meta: Meta, path: []const u8) void {
    var full: std.ArrayListUnmanaged(u8) = .empty;
    defer full.deinit(gpa);
    // Match the runner: onlyStrict tests run as strict-mode code.
    if (meta.only_strict) full.appendSlice(gpa, "\"use strict\";\n") catch return;
    // Prefer the real upstream harness (sta.js + assert.js) so the diagnostic
    // matches the runner; fall back to the shim if they can't be read.
    if (readHarness(gpa, io, root, "sta.js")) |sta| {
        defer gpa.free(sta);
        if (readHarness(gpa, io, root, "assert.js")) |ass| {
            defer gpa.free(ass);
            full.appendSlice(gpa, sta) catch return;
            full.append(gpa, '\n') catch return;
            full.appendSlice(gpa, ass) catch return;
            full.append(gpa, '\n') catch return;
        } else full.appendSlice(gpa, harness_shim) catch return;
    } else full.appendSlice(gpa, harness_shim) catch return;
    // Prepend any `includes:` harness files (propertyHelper, compareArray, …).
    var i: usize = 0;
    while (i < meta.includes_n) : (i += 1) {
        const inc = readHarness(gpa, io, root, meta.includes[i]) orelse return; // unloadable → skip
        defer gpa.free(inc);
        full.appendSlice(gpa, inc) catch return;
        full.append(gpa, '\n') catch return;
    }
    full.appendSlice(gpa, src) catch return;

    const ctx = js.Context.create(gpa) catch return;
    defer ctx.destroy();
    if (ctx.evaluate(full.items)) |_| {
        // pass — nothing to report
    } else |err| {
        if (err != error.Throw) return; // parse errors are the other mode's job
        var name: []const u8 = "?";
        var msg: []const u8 = "";
        if (ctx.exception) |ex| {
            if (ex.isObject()) {
                const o = ex.asObj();
                if (o.errorName().len > 0) name = o.errorName();
                if (o.getOwn("name")) |nv| {
                    if (nv.isString()) name = nv.asStr();
                }
                if (o.getOwn("message")) |mv| {
                    if (mv.isString()) msg = mv.asStr();
                }
            } else if (ex.isString()) {
                name = "(string)";
                msg = ex.asStr();
            } else name = @tagName(ex.kind());
        }
        emit2(out, io, buf, name, msg, path);
    }
}

fn parseOne(gpa: std.mem.Allocator, out: std.Io.File, io: std.Io, buf: []u8, src: []const u8, path: []const u8) void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var parser = Parser.init(a, src) catch |e| {
        var lx = js.Lexer.init(a, src);
        while (true) {
            _ = lx.next() catch break;
            if (lx.i >= src.len) break;
        }
        var ctxbuf: [16]u8 = undefined;
        const lo = lx.i -| 1;
        const hi = @min(lo + 4, src.len);
        var k: usize = 0;
        var j = lo;
        while (j < hi and k + 4 < ctxbuf.len) : (j += 1) {
            k += (std.fmt.bufPrint(ctxbuf[k..], "{x:0>2} ", .{src[j]}) catch break).len;
        }
        const line = std.fmt.bufPrint(buf, "{s}\tlex\t{s}\t{s}\n", .{ @errorName(e), ctxbuf[0..k], path }) catch return;
        out.writeStreamingAll(io, line) catch {};
        return;
    };
    _ = parser.parseProgram() catch |e| {
        if (parser.pos < parser.tokens.len) {
            const tok = parser.tokens[parser.pos];
            const n = @min(tok.text.len, 24);
            const line = std.fmt.bufPrint(buf, "{s}\t{s}\t{s}\t{s}\n", .{ @errorName(e), @tagName(tok.kind), tok.text[0..n], path }) catch return;
            out.writeStreamingAll(io, line) catch {};
        } else {
            const line = std.fmt.bufPrint(buf, "{s}\t<eof>\t\t{s}\n", .{ @errorName(e), path }) catch return;
            out.writeStreamingAll(io, line) catch {};
        }
    };
}

fn emit2(out: std.Io.File, io: std.Io, buf: []u8, name: []const u8, msg: []const u8, path: []const u8) void {
    var clean: [60]u8 = undefined;
    var n: usize = 0;
    for (msg) |c| {
        if (n >= clean.len) break;
        clean[n] = if (c == '\n' or c == '\t' or c == '\r') ' ' else c;
        n += 1;
    }
    const line = std.fmt.bufPrint(buf, "{s}\t{s}\t{s}\n", .{ name, clean[0..n], path }) catch return;
    out.writeStreamingAll(io, line) catch {};
}
