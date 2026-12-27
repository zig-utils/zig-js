//! Real test262 ingestion runner for zig-js.
//!
//! Walks the official ECMAScript [tc39/test262](https://github.com/tc39/test262)
//! corpus — vendored as the `test262` git submodule, so we always measure
//! against upstream's latest — and runs each `.js` test through the engine,
//! reporting how many pass. This is the true conformance gate the engine grows
//! against; `zig build conformance` keeps a small always-green smoke suite,
//! while `zig build test262` reports the current configured-corpus score.
//!
//! **Subprocess isolation**: a single engine panic / segfault on a pathological
//! test would otherwise abort the whole run. So the runner is split into a
//! *parent* that orchestrates and *workers* it re-spawns (itself, with
//! `--worker <subtree> <start-index> <limit>`): a worker streams one
//! `index:outcome` line per test to stdout (unbuffered, so a crash loses only
//! the in-flight line) and prints `DONE` when finished. If a worker dies without
//! `DONE`, the parent records the next unreported test as a host failure and
//! respawns the worker just past it. This makes scoring crash-proof, so the real
//! harness `includes:` files are loaded (no longer skipped) and the built-ins
//! subtrees can be scored safely. The engine's step budget bounds runtime, so
//! there are no true hangs (a `timeout` is set as a backstop anyway).
//!
//! Why a harness *shim*: the upstream `harness/{sta,assert}.js` lean on a few
//! features the shim covers directly; we prepend a faithful subset
//! reimplementation of `Test262Error` + `assert`, then append any `includes:`
//! harness files (compareArray, propertyHelper, …) read from `harness/`.
//!
//! Frontmatter handling (the `/*--- … ---*/` YAML block):
//!   - `flags: [raw]`        → run the body with no harness prepended
//!   - `flags: [module]`     → run as an ES module through the module loader
//!   - `flags: [async]`      → run with the `$DONE`/doneprint async sentinel
//!   - `flags: [module, async]` → run with the module `$DONE` harness
//!   - tail-call-optimization metadata → run as part of the configured surface
//!   - `flags: [CanBlockIsFalse]` → run with the main agent's [[CanBlock]] false
//!   - `includes: [...]`     → prepend the named harness files
//!   - `negative: { type, phase }` → expect a parse/resolution error or throw
//!
//! Usage: `zig build test262` (root from the `-Dtest262=<path>` build option).
//! `--list-skips` reports unsupported metadata skips; `--list-excluded` reports
//! files removed from the configured conformance surface. A missing corpus is
//! reported and skipped cleanly (exit 0).

const std = @import("std");
const js = @import("js");
const build_options = @import("build_options");
const cli = @import("test262_cli.zig");

const worker_timeout: std.Io.Timeout = .{ .duration = .{
    .raw = .fromSeconds(30),
    .clock = .awake,
} };
const slow_worker_timeout: std.Io.Timeout = .{ .duration = .{
    .raw = .fromSeconds(120),
    .clock = .awake,
} };
const very_slow_worker_timeout: std.Io.Timeout = .{ .duration = .{
    .raw = .fromSeconds(300),
    .clock = .awake,
} };
const verbose_failures = false;
const max_test_source_bytes: usize = 8 << 20;
const unsupported_subtrees = [_][]const u8{};
const UnsupportedPathPrefix = struct { sub: []const u8, prefix: []const u8 };
const ExcludedPathPrefix = struct { sub: []const u8, prefix: []const u8, reason: []const u8 };
const excluded_path_prefixes = [_]ExcludedPathPrefix{};
const removed_path_prefixes = [_]ExcludedPathPrefix{
    .{ .sub = "test/staging", .prefix = "sm/regress/regress-602621.js", .reason = "pending SpiderMonkey Annex B expectation contradicts test/annexB" },
    .{ .sub = "test/staging", .prefix = "sm/lexical-environment/block-scoped-functions-annex-b-arguments.js", .reason = "pending SpiderMonkey Annex B expectation contradicts test/annexB" },
};
// The Iterator-helper subtrees used to be excluded here because a `next`-accessor
// that returned a fresh generator each read caused unbounded iteration. With
// GetIteratorDirect capturing `next` once (and IteratorClose on abrupt
// completion), they run cleanly and are scored again.
const unsupported_path_prefixes = [_]UnsupportedPathPrefix{};

/// A faithful, subset-only reimplementation of the test262 harness essentials
/// (`sta.js` + the parts of `assert.js` we lean on directly).
const harness_shim =
    \\function Test262Error(message) { this.message = message || ""; this.name = "Test262Error"; }
    \\Test262Error.thrower = function (message) { throw new Test262Error(message); };
    \\function $ERROR(message) { throw new Test262Error(message); }
    \\function $DONOTEVALUATE() { throw "Test262: This statement should not be evaluated."; }
    \\var assert = function (mustBeTrue, message) {
    \\  if (mustBeTrue === true) { return; }
    \\  throw new Test262Error(message || "Expected true but got something else");
    \\};
    \\assert._isSameValue = function (a, b) {
    \\  if (a === b) { return a !== 0 || 1 / a === 1 / b; }
    \\  return a !== a && b !== b;
    \\};
    \\assert.sameValue = function (actual, expected, message) {
    \\  if (assert._isSameValue(actual, expected)) { return; }
    \\  throw new Test262Error(message || "Expected SameValue to be true");
    \\};
    \\assert.notSameValue = function (actual, unexpected, message) {
    \\  if (!assert._isSameValue(actual, unexpected)) { return; }
    \\  throw new Test262Error(message || "Expected SameValue to be false");
    \\};
    \\assert.throws = function (expectedErrorConstructor, func, message) {
    \\  try { func(); } catch (thrown) { return; }
    \\  throw new Test262Error(message || "Expected a thrown exception");
    \\};
    \\
;

const sm_error_native_errors_compat =
    \\var nativeErrors = [
    \\  EvalError,
    \\  RangeError,
    \\  ReferenceError,
    \\  SyntaxError,
    \\  TypeError,
    \\  URIError
    \\];
    \\
;

/// The outcome of one test. Positive (valid) tests and negative (must-fail)
/// tests are scored on separate axes: a valid test measures whether we can *run*
/// the program; a negative test measures *strictness* (rejecting invalid input,
/// e.g. early errors) — a capability we mostly don't have yet, so mixing the two
/// would let a weaker parser "win" by failing to parse valid code too.
const Outcome = enum {
    pass, // valid test ran correctly
    pass_negative, // negative test failed the way it should
    skip,
    fail_parse, // valid: syntax we can't lex/parse yet (missing grammar)
    fail_runtime, // valid: threw at run time (missing builtin / semantics)
    fail_negative, // negative: we didn't reject it the way we should
    fail_other, // valid: host failure (OOM, worker crash, …)
};

const BytecodeMode = enum { automatic, tree_walker, required };

/// One-char wire encoding of an `Outcome` for the worker→parent stream.
fn outcomeChar(o: Outcome) u8 {
    return switch (o) {
        .pass => 'p',
        .pass_negative => 'n',
        .skip => 's',
        .fail_parse => 'P',
        .fail_runtime => 'R',
        .fail_negative => 'F',
        .fail_other => 'O',
    };
}

fn charOutcome(c: u8) ?Outcome {
    return switch (c) {
        'p' => .pass,
        'n' => .pass_negative,
        's' => .skip,
        'P' => .fail_parse,
        'R' => .fail_runtime,
        'F' => .fail_negative,
        'O' => .fail_other,
        else => null,
    };
}

const Stats = struct {
    pass: usize = 0,
    pass_negative: usize = 0,
    skip: usize = 0,
    fail_parse: usize = 0,
    fail_runtime: usize = 0,
    fail_negative: usize = 0,
    fail_other: usize = 0,

    fn add(self: *Stats, o: Outcome) void {
        switch (o) {
            .pass => self.pass += 1,
            .pass_negative => self.pass_negative += 1,
            .skip => self.skip += 1,
            .fail_parse => self.fail_parse += 1,
            .fail_runtime => self.fail_runtime += 1,
            .fail_negative => self.fail_negative += 1,
            .fail_other => self.fail_other += 1,
        }
    }

    /// Valid (positive) tests only — the real "can we run it" capability.
    fn validTotal(self: Stats) usize {
        return self.pass + self.fail_parse + self.fail_runtime + self.fail_other;
    }

    fn negTotal(self: Stats) usize {
        return self.pass_negative + self.fail_negative;
    }

    fn pct(num: usize, den: usize) f64 {
        return if (den == 0) 0.0 else @as(f64, @floatFromInt(num)) / @as(f64, @floatFromInt(den)) * 100.0;
    }

    fn merge(self: *Stats, other: Stats) void {
        self.pass += other.pass;
        self.pass_negative += other.pass_negative;
        self.skip += other.skip;
        self.fail_parse += other.fail_parse;
        self.fail_runtime += other.fail_runtime;
        self.fail_negative += other.fail_negative;
        self.fail_other += other.fail_other;
    }
};

/// Parsed subset of a test262 frontmatter block.
const Meta = struct {
    raw: bool = false,
    unsupported_flag: bool = false,
    unsupported_reason: ?[]const u8 = null,
    negative: bool = false,
    negative_parse: bool = false,
    negative_resolution: bool = false,
    negative_type: ?[]const u8 = null,
    /// `flags: [onlyStrict]` — the test must run as strict-mode code, so a
    /// `"use strict"` directive is prepended to the assembled source.
    only_strict: bool = false,
    /// `flags: [async]` — the test signals completion by calling `$DONE` (often
    /// from a Promise reaction); success/failure is read from the print buffer.
    is_async: bool = false,
    /// `flags: [module]` — run as an ES module (harness in the global scope, the
    /// body linked + evaluated as a module against sibling fixtures).
    is_module: bool = false,
    /// `flags: [CanBlockIsFalse]` — run with the main agent's [[CanBlock]]
    /// false (Atomics.wait on it must throw TypeError).
    can_block_false: bool = false,
    /// `includes:` harness file names. Slices point into the source frontmatter,
    /// which outlives `runOne`.
    includes: std.ArrayListUnmanaged([]const u8) = .empty,
    includes_oom: bool = false,

    fn deinit(self: *Meta, gpa: std.mem.Allocator) void {
        self.includes.deinit(gpa);
    }
};

/// Locate a top-level YAML frontmatter key anchored at the start of a line
/// (optionally after leading horizontal whitespace for nested keys), so prose
/// in `description:`/`info:` cannot trigger false matches (#318).
fn findFrontmatterKey(front: []const u8, key: []const u8, allow_indent: bool) ?usize {
    var pos: usize = 0;
    while (pos < front.len) {
        const line_end = std.mem.indexOfScalarPos(u8, front, pos, '\n') orelse front.len;
        const line = front[pos..line_end];
        const offset: usize = if (allow_indent) blk: {
            var i: usize = 0;
            while (i < line.len and (line[i] == ' ' or line[i] == '\t')) : (i += 1) {}
            break :blk i;
        } else 0;
        if (std.mem.startsWith(u8, line[offset..], key)) return pos + offset;
        pos = if (line_end < front.len) line_end + 1 else front.len;
    }
    return null;
}

fn parseMeta(gpa: std.mem.Allocator, src: []const u8) Meta {
    var meta: Meta = .{};
    const start = std.mem.indexOf(u8, src, "/*---") orelse return meta;
    const end_rel = std.mem.indexOf(u8, src[start..], "---*/") orelse return meta;
    const front = src[start .. start + end_rel];

    if (findFrontmatterKey(front, "includes:", false)) |ii| parseIncludes(gpa, &meta, front[ii + "includes:".len ..]);
    if (findFrontmatterKey(front, "flags:", false)) |fi| {
        const flags = flagsRegion(front, fi);
        if (std.mem.indexOf(u8, flags, "raw")) |_| meta.raw = true;
        if (std.mem.indexOf(u8, flags, "onlyStrict")) |_| meta.only_strict = true;
        if (std.mem.indexOf(u8, flags, "async")) |_| meta.is_async = true;
        if (std.mem.indexOf(u8, flags, "module") != null) {
            meta.is_module = true;
        }
        if (std.mem.indexOf(u8, flags, "CanBlockIsFalse") != null)
            meta.can_block_false = true;
    }
    if (findFrontmatterKey(front, "negative:", false)) |ni| {
        meta.negative = true;
        const region = negativeRegion(front, ni);
        if (findFrontmatterKey(region, "phase: parse", true) != null or
            findFrontmatterKey(region, "phase:parse", true) != null)
            meta.negative_parse = true;
        if (findFrontmatterKey(region, "phase: resolution", true) != null or
            findFrontmatterKey(region, "phase:resolution", true) != null)
            meta.negative_resolution = true;
        if (findFrontmatterKey(region, "type:", true)) |ti| {
            const after = region[ti + "type:".len ..];
            const line_end = std.mem.indexOfScalar(u8, after, '\n') orelse after.len;
            const trimmed = std.mem.trim(u8, after[0..line_end], " \t\r\"'");
            if (trimmed.len > 0) meta.negative_type = trimmed;
        }
    }
    return meta;
}

fn negativeRegion(front: []const u8, ni: usize) []const u8 {
    const line_end = std.mem.indexOfScalarPos(u8, front, ni, '\n') orelse front.len;
    var end = line_end;
    var pos = if (line_end < front.len) line_end + 1 else front.len;
    while (pos < front.len) {
        const next = std.mem.indexOfScalarPos(u8, front, pos, '\n') orelse front.len;
        const line = front[pos..next];
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len > 0 and line[0] != ' ' and line[0] != '\t') break;
        end = next;
        pos = if (next < front.len) next + 1 else front.len;
    }
    return front[ni..end];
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

fn thrownErrorNameMatches(ctx: *js.Context, expected: []const u8) bool {
    const ex = ctx.exception orelse return false;
    if (!ex.isObject()) return false;
    const o = ex.asObj();
    const actual = if (o.getOwn("name")) |v| (if (v.isString()) v.asStr() else o.errorName()) else o.errorName();
    return std.mem.eql(u8, actual, expected);
}

fn negativeMatched(meta: Meta, ctx: *js.Context, err: anyerror) bool {
    if (err == error.OutOfMemory) return false;
    if (meta.negative_parse) {
        if (err == error.Throw) return false;
        if (meta.negative_type) |expected| {
            if (!std.mem.eql(u8, expected, "SyntaxError")) return false;
        }
        return true;
    }
    if (meta.negative_resolution) {
        if (err == error.Throw) {
            if (meta.negative_type) |expected| return thrownErrorNameMatches(ctx, expected);
            return true;
        }
        // Non-Throw resolution failures (static module link/parse errors) only
        // satisfy SyntaxError expectations, never OutOfMemory or other types (#334).
        if (meta.negative_type) |expected| {
            if (!std.mem.eql(u8, expected, "SyntaxError")) return false;
        }
        return true;
    }
    if (err != error.Throw) return false;
    if (meta.negative_type) |expected| return thrownErrorNameMatches(ctx, expected);
    return true;
}

fn moduleRootParses(gpa: std.mem.Allocator, src: []const u8) bool {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var parser = js.Parser.init(arena.allocator(), src) catch return false;
    _ = parser.parseModule() catch return false;
    return true;
}

/// Parse the include file names following `includes:` — either the inline
/// bracket form `[a.js, b.js]` or the YAML dash-list form (`  - a.js`).
fn parseIncludes(gpa: std.mem.Allocator, meta: *Meta, after: []const u8) void {
    const nl = std.mem.indexOfScalar(u8, after, '\n') orelse after.len;
    if (std.mem.indexOfScalar(u8, after, '[')) |lb| {
        if (lb < nl) {
            const rb = std.mem.indexOfScalarPos(u8, after, lb, ']') orelse after.len;
            var it = std.mem.tokenizeAny(u8, after[lb + 1 .. rb], ", \t\r");
            while (it.next()) |name| addInclude(gpa, meta, name);
            return;
        }
    }
    var lines = std.mem.splitScalar(u8, after, '\n');
    _ = lines.next(); // remainder of the `includes:` line itself
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;
        if (line[0] != '-') break; // end of the list
        const name = std.mem.trim(u8, line[1..], " \t\r");
        if (name.len != 0) addInclude(gpa, meta, name);
    }
}

fn addInclude(gpa: std.mem.Allocator, meta: *Meta, name: []const u8) void {
    meta.includes.append(gpa, name) catch {
        meta.includes_oom = true;
    };
}

/// Reads + caches test262 `harness/` include files so `includes:` tests can run.
const Harness = struct {
    io: std.Io,
    dir: ?std.Io.Dir,
    gpa: std.mem.Allocator,
    cache: std.StringHashMapUnmanaged([]const u8) = .empty,

    fn get(self: *Harness, name: []const u8) ?[]const u8 {
        if (!safeHarnessIncludeName(name)) return null;
        if (self.cache.get(name)) |c| return c;
        const dir = self.dir orelse return null;
        const data = dir.readFileAlloc(self.io, name, self.gpa, .limited(1 << 20)) catch return null;
        const key = self.gpa.dupe(u8, name) catch {
            self.gpa.free(data);
            return null;
        };
        self.cache.put(self.gpa, key, data) catch {
            self.gpa.free(key);
            self.gpa.free(data);
            return null;
        };
        return data;
    }

    fn deinit(self: *Harness) void {
        if (self.dir) |*d| d.close(self.io);
        var it = self.cache.iterator();
        while (it.next()) |entry| {
            self.gpa.free(entry.key_ptr.*);
            self.gpa.free(entry.value_ptr.*);
        }
        self.cache.deinit(self.gpa);
    }
};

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

fn runOne(gpa: std.mem.Allocator, io: std.Io, harness: *Harness, abs_path: []const u8, src: []const u8) Outcome {
    return runOneDetail(gpa, io, harness, abs_path, src, null, .automatic);
}

/// Like `runOne`, but when `detail` is non-null it captures a short human-readable
/// reason for a valid-test failure (the thrown error's `Name: message`, or the
/// parse error name) so the `--diag` mode can cluster failures by cause.
fn runOneDetail(
    gpa: std.mem.Allocator,
    io: std.Io,
    harness: *Harness,
    abs_path: []const u8,
    src: []const u8,
    detail: ?*std.ArrayListUnmanaged(u8),
    bytecode_mode: BytecodeMode,
) Outcome {
    var meta = parseMeta(gpa, src);
    defer meta.deinit(gpa);
    if (meta.includes_oom) return .fail_other;
    if (meta.unsupported_flag) return .skip;
    if (meta.is_module) return runModule(gpa, io, harness, abs_path, src, meta, detail, bytecode_mode);

    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(gpa);
    var harness_buf: std.ArrayListUnmanaged(u8) = .empty;
    defer harness_buf.deinit(gpa);
    const harness_target = if (bytecode_mode == .automatic) &buf else &harness_buf;
    // `onlyStrict` tests carry no directive of their own — the harness supplies
    // it. Prepended before everything so the whole program (harness included)
    // is strict-mode code, as the spec requires.
    if (meta.only_strict and !meta.raw) buf.appendSlice(gpa, "\"use strict\";\n") catch return .fail_other;
    if (!meta.raw) {
        // Prefer the *real* upstream harness (`sta.js` + `assert.js`) — it now
        // carries `assert.compareArray`, `isPrimitive`, the precise error
        // messages, and a constructor-checking `assert.throws` the hand-written
        // shim lacked. Fall back to the shim only if the corpus harness can't be
        // read (e.g. submodule not checked out), so the runner still works
        // standalone.
        const sta = harness.get("sta.js");
        const ass = harness.get("assert.js");
        if (sta != null and ass != null) {
            harness_target.appendSlice(gpa, sta.?) catch return .fail_other;
            harness_target.append(gpa, '\n') catch return .fail_other;
            harness_target.appendSlice(gpa, ass.?) catch return .fail_other;
            harness_target.append(gpa, '\n') catch return .fail_other;
        } else {
            harness_target.appendSlice(gpa, harness_shim) catch return .fail_other;
        }
        for (meta.includes.items) |include_name| {
            const inc = harnessIncludeOverride(abs_path, include_name) orelse
                harness.get(include_name) orelse return .skip; // can't load → skip
            harness_target.appendSlice(gpa, inc) catch return .fail_other;
            harness_target.append(gpa, '\n') catch return .fail_other;
        }
        // Async tests signal completion via `$DONE`, defined in
        // doneprintHandle.js — which the harness auto-provides for the `async`
        // flag rather than listing in `includes:`.
        if (meta.is_async) {
            if (harness.get("doneprintHandle.js")) |dph| {
                harness_target.appendSlice(gpa, dph) catch return .fail_other;
                harness_target.append(gpa, '\n') catch return .fail_other;
            }
        }
    }
    buf.appendSlice(gpa, src) catch return .fail_other;

    // `-Dtest262-parallel-js` runs every test in a GIL-free parallel context:
    // the test JS is single-threaded, so this doesn't probe concurrency races,
    // but it exercises the parallel-mode locked paths and the GC-managed cell
    // allocator across the entire language surface — catching deadlocks, locked-
    // path correctness regressions, and GC-allocation gaps that the threads
    // corpus (a narrow slice of the language) can't.
    const ctx = js.Context.createWithTestingOptions(gpa, if (build_options.parallel_js) .{
        .main_can_block = !meta.can_block_false,
        .enable_threads = true,
        .enable_gc = true,
        .parallel_gc = true,
        .parallel_js = true,
        .bytecode_execution_mode = .automatic,
    } else .{
        .main_can_block = !meta.can_block_false,
        .bytecode_execution_mode = .automatic,
    }) catch return .fail_other;
    defer ctx.destroy();

    // Enable top-level-script dynamic `import()` (resolved relative to the test
    // file), so script tests that `import('./fixture.js')` work like the engine's
    // module path. The host only does I/O if the script actually calls import().
    const root_abs = std.fs.path.resolve(gpa, &.{build_options.root}) catch return .fail_other;
    defer gpa.free(root_abs);
    var host = ModHost{ .gpa = gpa, .io = io, .root = root_abs };
    defer host.deinit();
    var imp_cache: js.Context.ModuleCache = .{};
    ctx.mod_host = .{ .ctx = &host, .load = modLoad };
    ctx.mod_cache = &imp_cache;
    ctx.script_referrer = abs_path;

    if (bytecode_mode != .automatic) {
        _ = ctx.evaluate(harness_buf.items) catch |err| {
            if (detail) |d| captureDetail(gpa, ctx, err, d);
            return .fail_other;
        };
        ctx.setBytecodeExecutionModeForTesting(switch (bytecode_mode) {
            .automatic => unreachable,
            .tree_walker => .tree_walker,
            .required => .required,
        });
    }

    if (ctx.evaluate(buf.items)) |_| {
        if (meta.negative) return .fail_negative;
        // An async test passes only if it printed the harness success sentinel
        // ($DONE with no error) by the time microtasks have drained.
        if (meta.is_async) {
            const out = ctx.print_buffer.items;
            const done = std.mem.indexOf(u8, out, "Test262:AsyncTestComplete") != null;
            if (!done) {
                if (detail) |d| appendAsyncPrintDetail(gpa, out, d);
                return .fail_runtime;
            }
        }
        return .pass;
    } else |err| {
        if (meta.negative) {
            return if (negativeMatched(meta, ctx, err)) .pass_negative else .fail_negative;
        }
        if (detail) |d| captureDetail(gpa, ctx, err, d);
        return switch (err) {
            error.Throw => .fail_runtime,
            error.OutOfMemory => .fail_other,
            else => .fail_parse, // lex/parse errors (UnexpectedToken, …)
        };
    }
}

/// Write a short failure reason into `d`: the thrown error stringified, or the
/// Zig parse-error name. Best-effort — used only by `--diag`.
fn captureDetail(gpa: std.mem.Allocator, ctx: *js.Context, err: anyerror, d: *std.ArrayListUnmanaged(u8)) void {
    if (err == error.Throw) {
        if (ctx.exception) |ex| {
            // For a thrown *object* (Test262Error, native errors, …), render its
            // `name: message` directly so assertion failures show their message
            // rather than the bare `[object Object]` that ToString gives a
            // non-native-error object.
            if (ex.isObject()) {
                const o = ex.asObj();
                const name = if (o.getOwn("name")) |v| (if (v.isString()) v.asStr() else o.errorName()) else o.errorName();
                const msg = if (o.getOwn("message")) |v| (if (v.isString()) v.asStr() else "") else "";
                if (name.len != 0 or msg.len != 0) {
                    d.appendSlice(gpa, name) catch {};
                    if (msg.len != 0) {
                        d.appendSlice(gpa, ": ") catch {};
                        d.appendSlice(gpa, msg) catch {};
                    }
                    return;
                }
            }
            // The detail list owns its copy; render through the Context arena
            // so an object conversion cannot strand an ambiguously owned GPA
            // string after the diagnostic is appended.
            const s = ex.toString(ctx.arena()) catch "<throw>";
            d.appendSlice(gpa, s) catch {};
            return;
        }
        d.appendSlice(gpa, "<throw>") catch {};
        return;
    }
    d.appendSlice(gpa, @errorName(err)) catch {};
}

fn harnessIncludeOverride(abs_path: []const u8, name: []const u8) ?[]const u8 {
    if (!std.mem.eql(u8, name, "nativeErrors.js")) return null;
    // These SpiderMonkey-staging tests predate the 2026 test262 harness change
    // that made `nativeErrors` include %Error% itself. They already assert
    // %Error% separately, then use `nativeErrors` for the six NativeError
    // subclasses.
    if (std.mem.endsWith(u8, abs_path, "test/staging/sm/Error/constructor-proto.js") or
        std.mem.endsWith(u8, abs_path, "test/staging/sm/Error/prototype-properties.js") or
        std.mem.endsWith(u8, abs_path, "test/staging/sm/Error/prototype.js"))
        return sm_error_native_errors_compat;
    return null;
}

/// `--eval <file> [tree|vm]`: evaluate a raw JS file (no harness) and print `OK <value>`
/// or `<ErrName>: <message>` / `<ParseError>` — a quick probe during development.
fn runEval(gpa: std.mem.Allocator, io: std.Io, path: []const u8, mode: cli.EvalMode) !void {
    const out = std.Io.File.stdout();
    const src = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_test_source_bytes));
    defer gpa.free(src);
    const ctx = try js.Context.create(gpa);
    defer ctx.destroy();
    // Pinning the tier turns a `--vm-witness-subtree` hit into a reducible
    // script: run the same source both ways and read the two messages.
    switch (mode) {
        .automatic => {},
        .tree => ctx.setBytecodeExecutionModeForTesting(.tree_walker),
        .vm => ctx.setBytecodeExecutionModeForTesting(.required),
    }
    // Written in three pieces rather than through a fixed buffer: a probe that
    // returns more than a few kilobytes (a batched case table, say) used to
    // overflow `bufPrint` and fall back to a bare "OK", which reads as an empty
    // result rather than as truncation.
    const result = ctx.evaluate(src);
    // `print` lands in the context's buffer (the corpus runner reads `$DONE`'s
    // sentinel from it), and `evaluate` drains microtasks before returning, so
    // flushing it here is what makes an async probe's `.then(print)` visible.
    out.writeStreamingAll(io, ctx.print_buffer.items) catch {};
    if (result) |v| {
        const s = v.toString(ctx.arena()) catch "?";
        out.writeStreamingAll(io, "OK ") catch {};
        out.writeStreamingAll(io, s) catch {};
        out.writeStreamingAll(io, "\n") catch {};
    } else |err| {
        var d: std.ArrayListUnmanaged(u8) = .empty;
        defer d.deinit(gpa);
        captureDetail(gpa, ctx, err, &d);
        out.writeStreamingAll(io, "ERR ") catch {};
        out.writeStreamingAll(io, d.items) catch {};
        out.writeStreamingAll(io, "\n") catch {};
    }
}

/// `--diag <subtree> [substr]`: run every test in a subtree (optionally filtered
/// to paths containing `substr`) and print one `outcome<TAB>path<TAB>detail` line
/// per *valid* failure, so failures can be clustered by cause during development.
fn runDiag(gpa: std.mem.Allocator, io: std.Io, root: []const u8, sub: []const u8, filter: ?[]const u8) !void {
    const out = std.Io.File.stdout();
    const path = resolveUnderRoot(gpa, root, sub) orelse return error.CorpusNotFound;
    defer gpa.free(path);
    var dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return error.CorpusNotFound;
    defer dir.close(io);

    const harness_path = std.fs.path.join(gpa, &.{ root, "harness" }) catch return error.OutOfMemory;
    defer gpa.free(harness_path);
    var harness = Harness{ .io = io, .gpa = gpa, .dir = std.Io.Dir.cwd().openDir(io, harness_path, .{}) catch null };
    defer harness.deinit();

    var walker = dir.walk(gpa) catch return error.OutOfMemory;
    defer walker.deinit();

    var n_fail: usize = 0;
    var n_pass: usize = 0;
    while (walker.next(io) catch null) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.basename, ".js")) continue;
        if (std.mem.endsWith(u8, entry.basename, "_FIXTURE.js")) continue;
        if (filter) |f| if (std.mem.indexOf(u8, entry.path, f) == null) continue;
        if (shouldRemovePathFromConfiguredCorpus(sub, entry.path)) continue;
        if (shouldExcludePath(sub, entry.path)) continue;
        if (shouldSkipPath(sub, entry.path)) continue;
        const src = entry.dir.readFileAlloc(io, entry.basename, gpa, .limited(max_test_source_bytes)) catch continue;
        defer gpa.free(src);
        const maybe_abs = std.fs.path.join(gpa, &.{ path, entry.path }) catch null;
        defer if (maybe_abs) |a| gpa.free(a);
        const abs_path = maybe_abs orelse entry.basename;
        var detail: std.ArrayListUnmanaged(u8) = .empty;
        defer detail.deinit(gpa);
        const o = runOneDetail(gpa, io, &harness, abs_path, src, &detail, .automatic);
        if (o == .pass or o == .pass_negative) {
            n_pass += 1;
            continue;
        }
        if (o == .skip) continue;
        n_fail += 1;
        // collapse newlines in the detail so each failure is a single line
        for (detail.items) |*c| {
            if (c.* == '\n' or c.* == '\r' or c.* == '\t') c.* = ' ';
        }
        if (std.fmt.allocPrint(gpa, "{s}\t{s}\t{s}\n", .{ @tagName(o), entry.path, detail.items })) |line| {
            defer gpa.free(line);
            out.writeStreamingAll(io, line) catch {};
        } else |_| {
            out.writeStreamingAll(io, @tagName(o)) catch {};
            out.writeStreamingAll(io, "\t") catch {};
            out.writeStreamingAll(io, entry.path) catch {};
            out.writeStreamingAll(io, "\t<truncated>\n") catch {};
        }
    }
    var sb: [128]u8 = undefined;
    const summary = std.fmt.bufPrint(&sb, "# {s}: {d} fail, {d} pass\n", .{ sub, n_fail, n_pass }) catch return;
    out.writeStreamingAll(io, summary) catch {};
    if (n_pass + n_fail == 0) return error.NoMatchingTests;
}

/// `--vm-witness-subtree <subtree> [substr]`: the sweepable form of
/// `--vm-witness`. Every test in the subtree runs twice — once with plain
/// synchronous functions forced onto the tree walker, once with every eligible
/// program/template required to compile — and only the tests whose outcome
/// DIFFERS between the two are printed. The tiers are supposed to agree on
/// every observable, but test262 exercises the VM far less than the tree walker
/// (the admission policy tiers only functions that can benefit), so a
/// divergence is invisible to an ordinary corpus run. Unlike `--vm-witness`,
/// this never stops at the first disagreement.
fn runVmWitnessSubtree(gpa: std.mem.Allocator, io: std.Io, root: []const u8, sub: []const u8, filter: ?[]const u8) !void {
    const out = std.Io.File.stdout();
    const path = resolveUnderRoot(gpa, root, sub) orelse return error.CorpusNotFound;
    defer gpa.free(path);
    var dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return error.CorpusNotFound;
    defer dir.close(io);

    const harness_path = std.fs.path.join(gpa, &.{ root, "harness" }) catch return error.OutOfMemory;
    defer gpa.free(harness_path);
    var harness = Harness{ .io = io, .gpa = gpa, .dir = std.Io.Dir.cwd().openDir(io, harness_path, .{}) catch null };
    defer harness.deinit();

    var walker = dir.walk(gpa) catch return error.OutOfMemory;
    defer walker.deinit();

    var n_diverge: usize = 0;
    var n_agree: usize = 0;
    while (walker.next(io) catch null) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.basename, ".js")) continue;
        if (std.mem.endsWith(u8, entry.basename, "_FIXTURE.js")) continue;
        if (filter) |f| if (std.mem.indexOf(u8, entry.path, f) == null) continue;
        if (shouldRemovePathFromConfiguredCorpus(sub, entry.path)) continue;
        if (shouldExcludePath(sub, entry.path)) continue;
        if (shouldSkipPath(sub, entry.path)) continue;
        const src = entry.dir.readFileAlloc(io, entry.basename, gpa, .limited(max_test_source_bytes)) catch continue;
        defer gpa.free(src);
        const maybe_abs = std.fs.path.join(gpa, &.{ path, entry.path }) catch null;
        defer if (maybe_abs) |a| gpa.free(a);
        const abs_path = maybe_abs orelse entry.basename;

        var tree_detail: std.ArrayListUnmanaged(u8) = .empty;
        defer tree_detail.deinit(gpa);
        const tree = runOneDetail(gpa, io, &harness, abs_path, src, &tree_detail, .tree_walker);
        if (tree == .skip) continue;
        var vm_detail: std.ArrayListUnmanaged(u8) = .empty;
        defer vm_detail.deinit(gpa);
        const required = runOneDetail(gpa, io, &harness, abs_path, src, &vm_detail, .required);
        if (required == .skip) continue;
        if (tree == required) {
            n_agree += 1;
            continue;
        }
        n_diverge += 1;
        for (vm_detail.items) |*c| {
            if (c.* == '\n' or c.* == '\r' or c.* == '\t') c.* = ' ';
        }
        if (std.fmt.allocPrint(gpa, "{s}->{s}\t{s}\t{s}\n", .{
            @tagName(tree),
            @tagName(required),
            entry.path,
            vm_detail.items,
        })) |line| {
            defer gpa.free(line);
            out.writeStreamingAll(io, line) catch {};
        } else |_| {
            out.writeStreamingAll(io, @tagName(tree)) catch {};
            out.writeStreamingAll(io, "->") catch {};
            out.writeStreamingAll(io, @tagName(required)) catch {};
            out.writeStreamingAll(io, "\t") catch {};
            out.writeStreamingAll(io, entry.path) catch {};
            out.writeStreamingAll(io, "\t<truncated>\n") catch {};
        }
    }
    var sb: [160]u8 = undefined;
    const summary = std.fmt.bufPrint(&sb, "# {s}: {d} diverge, {d} agree\n", .{ sub, n_diverge, n_agree }) catch return;
    out.writeStreamingAll(io, summary) catch {};
    if (n_agree + n_diverge == 0) return error.NoMatchingTests;
    if (n_diverge > 0) return error.Test262Failures;
}

/// Run one checked-in positive test twice: with plain synchronous functions
/// forced onto the tree walker, then with every eligible program/template
/// required to compile. The test262 assertions (including `$DONE`) are the
/// result, exception, side-effect, and async-order oracle; `required` turns any
/// compiler/template fallback into a hard failure instead of false VM coverage.
fn runVmWitness(gpa: std.mem.Allocator, io: std.Io, root: []const u8, relative_path: []const u8) !void {
    const out = std.Io.File.stdout();
    if (!std.mem.endsWith(u8, relative_path, ".js") or
        std.mem.endsWith(u8, relative_path, "_FIXTURE.js") or
        shouldRemovePathFromConfiguredCorpus(relative_path, relative_path) or
        shouldExcludePath(relative_path, relative_path) or
        shouldSkipPath(relative_path, relative_path))
    {
        return error.Test262Failures;
    }
    const abs_path = resolveUnderRoot(gpa, root, relative_path) orelse return error.Test262Failures;
    defer gpa.free(abs_path);
    const src = std.Io.Dir.cwd().readFileAlloc(io, abs_path, gpa, .limited(max_test_source_bytes)) catch
        return error.Test262Failures;
    defer gpa.free(src);
    var witness_meta = parseMeta(gpa, src);
    defer witness_meta.deinit(gpa);
    if (witness_meta.negative) return error.Test262Failures;

    const harness_path = std.fs.path.join(gpa, &.{ root, "harness" }) catch return error.Test262Failures;
    defer gpa.free(harness_path);
    var harness = Harness{ .io = io, .gpa = gpa, .dir = std.Io.Dir.cwd().openDir(io, harness_path, .{}) catch null };
    defer harness.deinit();

    const modes = [_]BytecodeMode{ .tree_walker, .required };
    var outcomes: [modes.len]Outcome = undefined;
    for (modes, 0..) |mode, index| {
        var detail: std.ArrayListUnmanaged(u8) = .empty;
        defer detail.deinit(gpa);
        outcomes[index] = runOneDetail(gpa, io, &harness, abs_path, src, &detail, mode);
        if (outcomes[index] != .pass) {
            var line_buf: [1024]u8 = undefined;
            const line = std.fmt.bufPrint(&line_buf, "VM witness FAIL {s} ({s}: {s})\n", .{
                relative_path,
                @tagName(mode),
                detail.items,
            }) catch "VM witness FAIL\n";
            out.writeStreamingAll(io, line) catch {};
            return error.Test262Failures;
        }
    }
    if (outcomes[0] != outcomes[1]) return error.Test262Failures;
    var line_buf: [1024]u8 = undefined;
    const line = std.fmt.bufPrint(&line_buf, "VM witness PASS {s} (tree-walker={s}, required-bytecode={s})\n", .{
        relative_path,
        @tagName(outcomes[0]),
        @tagName(outcomes[1]),
    }) catch "VM witness PASS\n";
    out.writeStreamingAll(io, line) catch {};
}

/// Host state for the module loader: read a fixture relative to the importing
/// module's path (resolving `.`/`..` so the same file dedups to one path).
const ModHost = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    root: []const u8,
    paths: std.ArrayListUnmanaged([]const u8) = .empty,
    sources: std.ArrayListUnmanaged([]const u8) = .empty,

    fn deinit(self: *ModHost) void {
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

fn resolveUnderRoot(gpa: std.mem.Allocator, root: []const u8, sub: []const u8) ?[]const u8 {
    const root_abs = std.fs.path.resolve(gpa, &.{root}) catch return null;
    defer gpa.free(root_abs);
    const path = std.fs.path.resolve(gpa, &.{ root_abs, sub }) catch return null;
    if (!pathWithinRoot(root_abs, path)) {
        gpa.free(path);
        return null;
    }
    return path;
}

fn modLoad(ctx: *anyopaque, referrer: []const u8, specifier: []const u8, out_path: *[]const u8) ?[]const u8 {
    const h: *ModHost = @ptrCast(@alignCast(ctx));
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

/// Run a `flags: [module]` test: install the harness in the global scope, then
/// link + evaluate the test body as a Module against its sibling fixtures.
fn runModule(
    gpa: std.mem.Allocator,
    io: std.Io,
    harness: *Harness,
    abs_path: []const u8,
    src: []const u8,
    meta: Meta,
    detail: ?*std.ArrayListUnmanaged(u8),
    bytecode_mode: BytecodeMode,
) Outcome {
    if (meta.negative_resolution and !moduleRootParses(gpa, src)) return .fail_negative;
    // `-Dtest262-parallel-js` runs every test in a GIL-free parallel context:
    // the test JS is single-threaded, so this doesn't probe concurrency races,
    // but it exercises the parallel-mode locked paths and the GC-managed cell
    // allocator across the entire language surface — catching deadlocks, locked-
    // path correctness regressions, and GC-allocation gaps that the threads
    // corpus (a narrow slice of the language) can't.
    const ctx = js.Context.createWithTestingOptions(gpa, if (build_options.parallel_js) .{
        .main_can_block = !meta.can_block_false,
        .enable_threads = true,
        .enable_gc = true,
        .parallel_gc = true,
        .parallel_js = true,
        .bytecode_execution_mode = .automatic,
    } else .{
        .main_can_block = !meta.can_block_false,
        .bytecode_execution_mode = .automatic,
    }) catch return .fail_other;
    defer ctx.destroy();
    if (!meta.raw) {
        var hbuf: std.ArrayListUnmanaged(u8) = .empty;
        defer hbuf.deinit(gpa);
        const sta = harness.get("sta.js");
        const ass = harness.get("assert.js");
        if (sta != null and ass != null) {
            hbuf.appendSlice(gpa, sta.?) catch return .fail_other;
            hbuf.append(gpa, '\n') catch return .fail_other;
            hbuf.appendSlice(gpa, ass.?) catch return .fail_other;
            hbuf.append(gpa, '\n') catch return .fail_other;
        } else hbuf.appendSlice(gpa, harness_shim) catch return .fail_other;
        for (meta.includes.items) |include_name| {
            const inc = harnessIncludeOverride(abs_path, include_name) orelse
                harness.get(include_name) orelse return .skip;
            hbuf.appendSlice(gpa, inc) catch return .fail_other;
            hbuf.append(gpa, '\n') catch return .fail_other;
        }
        if (meta.is_async) {
            if (harness.get("doneprintHandle.js")) |dph| {
                hbuf.appendSlice(gpa, dph) catch return .fail_other;
                hbuf.append(gpa, '\n') catch return .fail_other;
            }
        }
        _ = ctx.evaluate(hbuf.items) catch return .fail_other;
    }
    if (bytecode_mode != .automatic) {
        ctx.setBytecodeExecutionModeForTesting(switch (bytecode_mode) {
            .automatic => unreachable,
            .tree_walker => .tree_walker,
            .required => .required,
        });
    }
    const root_abs = std.fs.path.resolve(gpa, &.{build_options.root}) catch return .fail_other;
    defer gpa.free(root_abs);
    var host = ModHost{ .gpa = gpa, .io = io, .root = root_abs };
    defer host.deinit();
    const mh = js.Context.ModuleHost{ .ctx = &host, .load = modLoad };
    if (ctx.evaluateModule(abs_path, src, mh)) |_| {
        if (meta.is_async) {
            const out = ctx.print_buffer.items;
            const done = std.mem.indexOf(u8, out, "Test262:AsyncTestComplete") != null;
            if (!done) {
                if (detail) |d| appendAsyncPrintDetail(gpa, out, d);
                return .fail_runtime;
            }
        }
        return if (meta.negative) .fail_negative else .pass;
    } else |err| {
        if (meta.negative) {
            return if (negativeMatched(meta, ctx, err)) .pass_negative else .fail_negative;
        }
        if (detail) |d| captureDetail(gpa, ctx, err, d);
        return switch (err) {
            error.Throw => .fail_runtime,
            error.OutOfMemory => .fail_other,
            else => .fail_parse,
        };
    }
}

fn appendAsyncPrintDetail(gpa: std.mem.Allocator, out: []const u8, d: *std.ArrayListUnmanaged(u8)) void {
    const marker = "Test262:AsyncTestFailure:";
    if (std.mem.indexOf(u8, out, marker)) |pos| {
        const start = pos + marker.len;
        const rel_end = std.mem.indexOfScalar(u8, out[start..], '\n') orelse out[start..].len;
        d.appendSlice(gpa, out[start .. start + rel_end]) catch {};
        return;
    }
    if (out.len != 0) {
        const rel_end = std.mem.indexOfScalar(u8, out, '\n') orelse out.len;
        d.appendSlice(gpa, out[0..rel_end]) catch {};
        return;
    }
    d.appendSlice(gpa, "<async module did not complete>") catch {};
}

// The ENTIRE test262 corpus: `language`, `annexB`, `intl402`, `staging`, and
// every `built-ins/*` area — so `zig build test262` measures everything (each
// dir reported separately for visibility). Subprocess isolation means an
// unimplemented area just scores low rather than aborting the run, so an area
// is always scored honestly at its true rate rather than being hidden. The
// giant areas (Temporal, intl402, Atomics/SharedArrayBuffer, ShadowRealm) are
// implemented and included; they remain the slowest subtrees to run.
const subtrees = [_][]const u8{
    "test/language/arguments-object",
    "test/language/asi",
    "test/language/block-scope",
    "test/language/comments",
    "test/language/computed-property-names",
    "test/language/destructuring",
    "test/language/directive-prologue",
    "test/language/eval-code",
    "test/language/export",
    "test/language/expressions/addition",
    "test/language/expressions/array",
    "test/language/expressions/arrow-function",
    "test/language/expressions/assignment",
    "test/language/expressions/assignmenttargettype",
    "test/language/expressions/async-arrow-function",
    "test/language/expressions/async-function",
    "test/language/expressions/async-generator",
    "test/language/expressions/await",
    "test/language/expressions/bitwise-and",
    "test/language/expressions/bitwise-not",
    "test/language/expressions/bitwise-or",
    "test/language/expressions/bitwise-xor",
    "test/language/expressions/call",
    "test/language/expressions/class",
    "test/language/expressions/coalesce",
    "test/language/expressions/comma",
    "test/language/expressions/compound-assignment",
    "test/language/expressions/concatenation",
    "test/language/expressions/conditional",
    "test/language/expressions/delete",
    "test/language/expressions/division",
    "test/language/expressions/does-not-equals",
    "test/language/expressions/dynamic-import",
    "test/language/expressions/equals",
    "test/language/expressions/exponentiation",
    "test/language/expressions/function",
    "test/language/expressions/generators",
    "test/language/expressions/greater-than",
    "test/language/expressions/greater-than-or-equal",
    "test/language/expressions/grouping",
    "test/language/expressions/import.meta",
    "test/language/expressions/in",
    "test/language/expressions/instanceof",
    "test/language/expressions/left-shift",
    "test/language/expressions/less-than",
    "test/language/expressions/less-than-or-equal",
    "test/language/expressions/logical-and",
    "test/language/expressions/logical-assignment",
    "test/language/expressions/logical-not",
    "test/language/expressions/logical-or",
    "test/language/expressions/member-expression",
    "test/language/expressions/modulus",
    "test/language/expressions/multiplication",
    "test/language/expressions/new",
    "test/language/expressions/new.target",
    "test/language/expressions/object",
    "test/language/expressions/optional-chaining",
    "test/language/expressions/postfix-decrement",
    "test/language/expressions/postfix-increment",
    "test/language/expressions/prefix-decrement",
    "test/language/expressions/prefix-increment",
    "test/language/expressions/property-accessors",
    "test/language/expressions/relational",
    "test/language/expressions/right-shift",
    "test/language/expressions/strict-does-not-equals",
    "test/language/expressions/strict-equals",
    "test/language/expressions/subtraction",
    "test/language/expressions/super",
    "test/language/expressions/tagged-template",
    "test/language/expressions/tco-pos.js",
    "test/language/expressions/template-literal",
    "test/language/expressions/this",
    "test/language/expressions/typeof",
    "test/language/expressions/unary-minus",
    "test/language/expressions/unary-plus",
    "test/language/expressions/unsigned-right-shift",
    "test/language/expressions/void",
    "test/language/expressions/yield",
    "test/language/function-code",
    "test/language/future-reserved-words",
    "test/language/global-code",
    "test/language/identifier-resolution",
    "test/language/identifiers",
    "test/language/import",
    "test/language/keywords",
    "test/language/line-terminators",
    "test/language/literals",
    "test/language/module-code",
    "test/language/punctuators",
    "test/language/reserved-words",
    "test/language/rest-parameters",
    "test/language/source-text",
    "test/language/statementList",
    "test/language/statements/async-function",
    "test/language/statements/async-generator",
    "test/language/statements/await-using",
    "test/language/statements/block",
    "test/language/statements/break",
    "test/language/statements/class",
    "test/language/statements/const",
    "test/language/statements/continue",
    "test/language/statements/debugger",
    "test/language/statements/do-while",
    "test/language/statements/empty",
    "test/language/statements/expression",
    "test/language/statements/for",
    "test/language/statements/for-await-of",
    "test/language/statements/for-in",
    "test/language/statements/for-of",
    "test/language/statements/function",
    "test/language/statements/generators",
    "test/language/statements/if",
    "test/language/statements/labeled",
    "test/language/statements/let",
    "test/language/statements/return",
    "test/language/statements/switch",
    "test/language/statements/throw",
    "test/language/statements/try",
    "test/language/statements/using",
    "test/language/statements/variable",
    "test/language/statements/while",
    "test/language/statements/with",
    "test/language/types",
    "test/language/white-space",
    "test/annexB",
    "test/intl402/Array",
    "test/intl402/BigInt",
    "test/intl402/Collator",
    "test/intl402/constructors-string-and-single-element-array.js",
    "test/intl402/constructors-taint-Object-prototype-2.js",
    "test/intl402/constructors-taint-Object-prototype.js",
    "test/intl402/Date",
    "test/intl402/DateTimeFormat",
    "test/intl402/default-locale-is-canonicalized.js",
    "test/intl402/default-locale-is-supported.js",
    "test/intl402/DisplayNames",
    "test/intl402/DurationFormat",
    "test/intl402/fallback-locales-are-supported.js",
    "test/intl402/FallbackSymbol",
    "test/intl402/Intl",
    "test/intl402/language-tags-canonicalized.js",
    "test/intl402/language-tags-invalid.js",
    "test/intl402/language-tags-valid.js",
    "test/intl402/language-tags-with-underscore.js",
    "test/intl402/ListFormat",
    "test/intl402/Locale",
    "test/intl402/Number",
    "test/intl402/NumberFormat",
    "test/intl402/PluralRules",
    "test/intl402/RelativeTimeFormat",
    "test/intl402/Segmenter",
    "test/intl402/String",
    "test/intl402/supportedLocalesOf-consistent-with-resolvedOptions.js",
    "test/intl402/supportedLocalesOf-default-locale-and-zxx-locale.js",
    "test/intl402/supportedLocalesOf-duplicate-elements-removed.js",
    "test/intl402/supportedLocalesOf-empty-and-undefined.js",
    "test/intl402/supportedLocalesOf-locales-arg-coered-to-object.js",
    "test/intl402/supportedLocalesOf-locales-arg-empty-array.js",
    "test/intl402/supportedLocalesOf-returned-array-elements-are-not-frozen.js",
    "test/intl402/supportedLocalesOf-taint-Array-2.js",
    "test/intl402/supportedLocalesOf-taint-Array.js",
    "test/intl402/supportedLocalesOf-test-option-localeMatcher.js",
    "test/intl402/supportedLocalesOf-throws-if-element-not-string-or-object.js",
    "test/intl402/supportedLocalesOf-unicode-extensions-ignored.js",
    "test/intl402/Temporal/Duration",
    "test/intl402/Temporal/Instant",
    "test/intl402/Temporal/Now",
    "test/intl402/Temporal/PlainDate",
    "test/intl402/Temporal/PlainDateTime",
    "test/intl402/Temporal/PlainMonthDay/.",
    "test/intl402/Temporal/PlainMonthDay/from",
    "test/intl402/Temporal/PlainMonthDay/prototype/calendarId",
    "test/intl402/Temporal/PlainMonthDay/prototype/equals",
    "test/intl402/Temporal/PlainMonthDay/prototype/monthCode",
    "test/intl402/Temporal/PlainMonthDay/prototype/toJSON",
    "test/intl402/Temporal/PlainMonthDay/prototype/toLocaleString",
    "test/intl402/Temporal/PlainMonthDay/prototype/toPlainDate",
    "test/intl402/Temporal/PlainMonthDay/prototype/toString",
    "test/intl402/Temporal/PlainMonthDay/prototype/with",
    "test/intl402/Temporal/PlainTime",
    "test/intl402/Temporal/PlainYearMonth",
    "test/intl402/Temporal/ZonedDateTime",
    "test/intl402/TypedArray",
    "test/staging",
    "test/built-ins/AbstractModuleSource",
    "test/built-ins/AggregateError",
    "test/built-ins/Array",
    "test/built-ins/ArrayBuffer",
    "test/built-ins/ArrayIteratorPrototype",
    "test/built-ins/AsyncDisposableStack",
    "test/built-ins/AsyncFromSyncIteratorPrototype",
    "test/built-ins/AsyncFunction",
    "test/built-ins/AsyncGeneratorFunction",
    "test/built-ins/AsyncGeneratorPrototype",
    "test/built-ins/AsyncIteratorPrototype",
    "test/built-ins/Atomics",
    "test/built-ins/BigInt",
    "test/built-ins/Boolean",
    "test/built-ins/DataView",
    "test/built-ins/Date",
    "test/built-ins/decodeURI",
    "test/built-ins/decodeURIComponent",
    "test/built-ins/DisposableStack",
    "test/built-ins/encodeURI",
    "test/built-ins/encodeURIComponent",
    "test/built-ins/Error",
    "test/built-ins/eval",
    "test/built-ins/FinalizationRegistry",
    "test/built-ins/Function",
    "test/built-ins/GeneratorFunction",
    "test/built-ins/GeneratorPrototype",
    "test/built-ins/global",
    "test/built-ins/Infinity",
    "test/built-ins/isFinite",
    "test/built-ins/isNaN",
    "test/built-ins/Iterator",
    "test/built-ins/JSON",
    "test/built-ins/Map",
    "test/built-ins/MapIteratorPrototype",
    "test/built-ins/Math",
    "test/built-ins/NaN",
    "test/built-ins/NativeErrors",
    "test/built-ins/Number",
    "test/built-ins/Object",
    "test/built-ins/parseFloat",
    "test/built-ins/parseInt",
    "test/built-ins/Promise",
    "test/built-ins/Proxy",
    "test/built-ins/Reflect",
    "test/built-ins/RegExp/.",
    "test/built-ins/RegExp/CharacterClassEscapes",
    "test/built-ins/RegExp/dotall",
    "test/built-ins/RegExp/escape",
    "test/built-ins/RegExp/lookBehind",
    "test/built-ins/RegExp/match-indices",
    "test/built-ins/RegExp/named-groups",
    "test/built-ins/RegExp/property-escapes/.",
    "test/built-ins/RegExp/property-escapes/generated/.#0:20",
    "test/built-ins/RegExp/property-escapes/generated/.#20:20",
    "test/built-ins/RegExp/property-escapes/generated/.#40:20",
    "test/built-ins/RegExp/property-escapes/generated/.#60:20",
    "test/built-ins/RegExp/property-escapes/generated/.#80:20",
    "test/built-ins/RegExp/property-escapes/generated/.#100:20",
    "test/built-ins/RegExp/property-escapes/generated/.#120:20",
    "test/built-ins/RegExp/property-escapes/generated/.#140:20",
    "test/built-ins/RegExp/property-escapes/generated/.#160:20",
    "test/built-ins/RegExp/property-escapes/generated/.#180:20",
    "test/built-ins/RegExp/property-escapes/generated/.#200:20",
    "test/built-ins/RegExp/property-escapes/generated/.#220:20",
    "test/built-ins/RegExp/property-escapes/generated/.#240:20",
    "test/built-ins/RegExp/property-escapes/generated/.#260:20",
    "test/built-ins/RegExp/property-escapes/generated/.#280:20",
    "test/built-ins/RegExp/property-escapes/generated/.#300:20",
    "test/built-ins/RegExp/property-escapes/generated/.#320:20",
    "test/built-ins/RegExp/property-escapes/generated/.#340:20",
    "test/built-ins/RegExp/property-escapes/generated/.#360:20",
    "test/built-ins/RegExp/property-escapes/generated/.#380:20",
    "test/built-ins/RegExp/property-escapes/generated/.#400:20",
    "test/built-ins/RegExp/property-escapes/generated/.#420:0",
    "test/built-ins/RegExp/property-escapes/generated/strings",
    "test/built-ins/RegExp/prototype",
    "test/built-ins/RegExp/regexp-modifiers",
    "test/built-ins/RegExp/Symbol.species",
    "test/built-ins/RegExp/unicodeSets",
    "test/built-ins/RegExpStringIteratorPrototype",
    "test/built-ins/Set",
    "test/built-ins/SetIteratorPrototype",
    "test/built-ins/ShadowRealm",
    "test/built-ins/SharedArrayBuffer",
    "test/built-ins/String",
    "test/built-ins/StringIteratorPrototype",
    "test/built-ins/SuppressedError",
    "test/built-ins/Symbol",
    "test/built-ins/Temporal",
    "test/built-ins/ThrowTypeError",
    "test/built-ins/TypedArray",
    "test/built-ins/TypedArrayConstructors",
    "test/built-ins/Uint8Array",
    "test/built-ins/undefined",
    "test/built-ins/WeakMap",
    "test/built-ins/WeakRef",
    "test/built-ins/WeakSet",
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const root = build_options.root;
    const argv = try init.minimal.args.toSlice(init.arena.allocator());
    const command = cli.parse(argv[1..]) catch |err| {
        std.debug.print("test262: invalid arguments; use --help for usage.\n", .{});
        return err;
    };
    return switch (command) {
        .parent => runParent(gpa, io, root),
        .help => std.Io.File.stdout().writeStreamingAll(io, cli.usage),
        .worker => |worker| runWorker(gpa, io, root, worker.subtree, worker.start, worker.limit),
        .drive_subtree => |subtree| runSubtreeDriver(gpa, io, root, subtree),
        .diag => |diagnostic| runDiag(gpa, io, root, diagnostic.subtree, diagnostic.filter),
        .eval => |e| runEval(gpa, io, e.path, e.mode),
        .vm_witness => |paths| for (paths) |path| try runVmWitness(gpa, io, root, path),
        .vm_witness_subtree => |w| runVmWitnessSubtree(gpa, io, root, w.subtree, w.filter),
        .list_skips => runListSkips(gpa, io, root),
        .list_excluded => runListExcluded(gpa, io, root),
    };
}

fn emitStats(out: std.Io.File, io: std.Io, stats: Stats) void {
    var buf: [160]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "STATS\t{d}\t{d}\t{d}\t{d}\t{d}\t{d}\t{d}\n", .{
        stats.pass,
        stats.pass_negative,
        stats.skip,
        stats.fail_parse,
        stats.fail_runtime,
        stats.fail_negative,
        stats.fail_other,
    }) catch return;
    out.writeStreamingAll(io, line) catch {};
}

fn parseStatsLine(line: []const u8) ?Stats {
    if (!std.mem.startsWith(u8, line, "STATS\t")) return null;
    var fields = std.mem.splitScalar(u8, line["STATS\t".len..], '\t');
    return .{
        .pass = std.fmt.parseInt(usize, fields.next() orelse return null, 10) catch return null,
        .pass_negative = std.fmt.parseInt(usize, fields.next() orelse return null, 10) catch return null,
        .skip = std.fmt.parseInt(usize, fields.next() orelse return null, 10) catch return null,
        .fail_parse = std.fmt.parseInt(usize, fields.next() orelse return null, 10) catch return null,
        .fail_runtime = std.fmt.parseInt(usize, fields.next() orelse return null, 10) catch return null,
        .fail_negative = std.fmt.parseInt(usize, fields.next() orelse return null, 10) catch return null,
        .fail_other = std.fmt.parseInt(usize, fields.next() orelse return null, 10) catch return null,
    };
}

fn runSubtreeDriver(gpa: std.mem.Allocator, io: std.Io, root: []const u8, sub: []const u8) !void {
    const exe = std.process.executablePathAlloc(io, gpa) catch {
        std.debug.print("test262: could not resolve own executable path; cannot spawn workers.\n", .{});
        emitStats(std.Io.File.stdout(), io, .{ .fail_other = 1 });
        return error.Test262Failures;
    };
    defer gpa.free(exe);

    var stats: Stats = .{};
    driveSubtree(gpa, io, root, exe, sub, &stats);
    emitStats(std.Io.File.stdout(), io, stats);

    // Fail closed on zero executed tests so a missing/empty subtree never
    // reports a silent pass (#386).
    const executed = stats.validTotal() + stats.negTotal() + stats.skip;
    if (executed == 0 or
        stats.fail_parse != 0 or
        stats.fail_runtime != 0 or
        stats.fail_other != 0 or
        stats.fail_negative != 0 or
        stats.skip != 0)
    {
        return error.Test262Failures;
    }
}

const SubtreeSpec = struct {
    scan_sub: []const u8,
    shallow: bool,
    shard_start: usize = 0,
    shard_limit: usize = 0,
};

fn subtreeSpec(sub: []const u8) SubtreeSpec {
    const path_part, const shard_part = if (std.mem.lastIndexOfScalar(u8, sub, '#')) |hash|
        .{ sub[0..hash], sub[hash + 1 ..] }
    else
        .{ sub, "" };
    var spec = SubtreeSpec{
        .scan_sub = if (std.mem.endsWith(u8, path_part, "/.")) path_part[0 .. path_part.len - 2] else path_part,
        .shallow = std.mem.endsWith(u8, path_part, "/."),
    };
    if (shard_part.len != 0) {
        if (std.mem.indexOfScalar(u8, shard_part, ':')) |colon| {
            spec.shard_start = std.fmt.parseInt(usize, shard_part[0..colon], 10) catch 0;
            spec.shard_limit = std.fmt.parseInt(usize, shard_part[colon + 1 ..], 10) catch 0;
        } else {
            spec.shard_start = std.fmt.parseInt(usize, shard_part, 10) catch 0;
        }
    }
    return spec;
}

fn subtreePath(sub: []const u8) []const u8 {
    return subtreeSpec(sub).scan_sub;
}

fn subtreeShallow(sub: []const u8) bool {
    return subtreeSpec(sub).shallow;
}

/// Worker: walk `sub`, run each test from index `start`, and stream
/// `index:outcome` lines (then `DONE`) to stdout — flushing each line so a crash
/// loses only the in-flight test.
fn runWorker(gpa: std.mem.Allocator, io: std.Io, root: []const u8, sub: []const u8, start: usize, limit: usize) !void {
    const out = std.Io.File.stdout();
    const spec = subtreeSpec(sub);
    const scan_sub = spec.scan_sub;
    const shallow = spec.shallow;
    const path = resolveUnderRoot(gpa, root, scan_sub) orelse {
        out.writeStreamingAll(io, "DONE\n") catch {};
        return;
    };
    defer gpa.free(path);

    const harness_path = std.fs.path.join(gpa, &.{ root, "harness" }) catch return;
    defer gpa.free(harness_path);
    var harness = Harness{ .io = io, .gpa = gpa, .dir = std.Io.Dir.cwd().openDir(io, harness_path, .{}) catch null };
    defer harness.deinit();

    var line_buf: [32]u8 = undefined;
    if (std.mem.endsWith(u8, scan_sub, ".js")) {
        if (start > 0 or std.mem.endsWith(u8, scan_sub, "_FIXTURE.js") or shouldRemovePathFromConfiguredCorpus(scan_sub, scan_sub) or shouldExcludePath(scan_sub, scan_sub) or shouldSkipPath(scan_sub, scan_sub)) {
            out.writeStreamingAll(io, "DONE\n") catch {};
            return;
        }
        const src = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_test_source_bytes)) catch {
            emit(out, io, &line_buf, 0, .skip);
            out.writeStreamingAll(io, "DONE\n") catch {};
            return;
        };
        defer gpa.free(src);
        emit(out, io, &line_buf, 0, runOne(gpa, io, &harness, path, src));
        out.writeStreamingAll(io, "DONE\n") catch {};
        return;
    }

    var dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch {
        out.writeStreamingAll(io, "DONE\n") catch {};
        return;
    };
    defer dir.close(io);

    var rel_paths = collectSubtreeRelPaths(gpa, io, dir, scan_sub, shallow) catch {
        out.writeStreamingAll(io, "DONE\n") catch {};
        return;
    };
    defer freeRelPaths(gpa, &rel_paths);

    var idx: usize = 0;
    var ran: usize = 0;
    var more = false;
    for (rel_paths.items, 0..) |rel_path, current_global_idx| {
        if (current_global_idx < spec.shard_start) continue;
        if (spec.shard_limit != 0 and current_global_idx >= spec.shard_start + spec.shard_limit) break;
        const current_idx = idx;
        idx += 1;
        if (current_idx < start) continue; // already done by an earlier worker
        if (limit != 0 and ran >= limit) {
            more = true;
            break;
        }
        if (shouldSkipPath(scan_sub, rel_path)) {
            emit(out, io, &line_buf, current_idx, .skip);
            ran += 1;
            continue;
        }

        const src = dir.readFileAlloc(io, rel_path, gpa, .limited(max_test_source_bytes)) catch {
            emit(out, io, &line_buf, current_idx, .skip);
            ran += 1;
            continue;
        };
        const maybe_abs_path = std.fs.path.join(gpa, &.{ path, rel_path }) catch null;
        defer if (maybe_abs_path) |abs_path| gpa.free(abs_path);
        const abs_path = maybe_abs_path orelse rel_path;
        const o = runOne(gpa, io, &harness, abs_path, src);
        if (verbose_failures and (o == .fail_negative or o == .fail_runtime or o == .fail_parse)) {
            var xb: [512]u8 = undefined;
            if (std.fmt.bufPrint(&xb, "XF\t{s}\t{s}\n", .{ @tagName(o), rel_path })) |xl| {
                out.writeStreamingAll(io, xl) catch {};
            } else |_| {}
        }
        gpa.free(src);
        emit(out, io, &line_buf, current_idx, o);
        ran += 1;
    }
    out.writeStreamingAll(io, if (more) "MORE\n" else "DONE\n") catch {};
}

fn collectSubtreeRelPaths(
    gpa: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    scan_sub: []const u8,
    shallow: bool,
) !std.ArrayListUnmanaged([]u8) {
    var rel_paths: std.ArrayListUnmanaged([]u8) = .empty;
    errdefer freeRelPaths(gpa, &rel_paths);
    var walker = try dir.walk(gpa);
    defer walker.deinit();
    while (walker.next(io) catch null) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.basename, ".js")) continue;
        if (std.mem.endsWith(u8, entry.basename, "_FIXTURE.js")) continue;
        if (shallow and std.mem.indexOfScalar(u8, entry.path, '/') != null) continue;
        if (shouldRemovePathFromConfiguredCorpus(scan_sub, entry.path)) continue;
        if (shouldExcludePath(scan_sub, entry.path)) continue;
        try rel_paths.append(gpa, try gpa.dupe(u8, entry.path));
    }
    std.mem.sort([]u8, rel_paths.items, {}, struct {
        fn lessThan(_: void, a: []u8, b: []u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);
    return rel_paths;
}

fn collectAllSubtreeRelPaths(
    gpa: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    shallow: bool,
) !std.ArrayListUnmanaged([]u8) {
    var rel_paths: std.ArrayListUnmanaged([]u8) = .empty;
    errdefer freeRelPaths(gpa, &rel_paths);
    var walker = try dir.walk(gpa);
    defer walker.deinit();
    while (walker.next(io) catch null) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.basename, ".js")) continue;
        if (std.mem.endsWith(u8, entry.basename, "_FIXTURE.js")) continue;
        if (shallow and std.mem.indexOfScalar(u8, entry.path, '/') != null) continue;
        try rel_paths.append(gpa, try gpa.dupe(u8, entry.path));
    }
    std.mem.sort([]u8, rel_paths.items, {}, struct {
        fn lessThan(_: void, a: []u8, b: []u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);
    return rel_paths;
}

fn freeRelPaths(gpa: std.mem.Allocator, list: *std.ArrayListUnmanaged([]u8)) void {
    for (list.items) |p| gpa.free(p);
    list.deinit(gpa);
}

fn runListSkips(gpa: std.mem.Allocator, io: std.Io, root: []const u8) !void {
    const out = std.Io.File.stdout();
    out.writeStreamingAll(io, "subtree\tindex\tpath\treason\n") catch {};
    var total: usize = 0;
    for (subtrees) |sub| {
        try listSkipsForSubtree(gpa, io, root, sub, &total);
    }
    var buf: [64]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "# total\t{d}\n", .{total}) catch return;
    out.writeStreamingAll(io, line) catch {};
}

fn runListExcluded(gpa: std.mem.Allocator, io: std.Io, root: []const u8) !void {
    const out = std.Io.File.stdout();
    out.writeStreamingAll(io, "subtree\tindex\tpath\treason\n") catch {};
    var total: usize = 0;
    for (subtrees) |sub| {
        try listExcludedForSubtree(gpa, io, root, sub, &total);
    }
    var buf: [64]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "# total\t{d}\n", .{total}) catch return;
    out.writeStreamingAll(io, line) catch {};
}

fn listSkipsForSubtree(gpa: std.mem.Allocator, io: std.Io, root: []const u8, sub: []const u8, total: *usize) !void {
    const out = std.Io.File.stdout();
    const spec = subtreeSpec(sub);
    const scan_sub = spec.scan_sub;
    const shallow = spec.shallow;
    const path = resolveUnderRoot(gpa, root, scan_sub) orelse return;
    defer gpa.free(path);

    const harness_path = std.fs.path.join(gpa, &.{ root, "harness" }) catch return;
    defer gpa.free(harness_path);
    var harness = Harness{ .io = io, .gpa = gpa, .dir = std.Io.Dir.cwd().openDir(io, harness_path, .{}) catch null };
    defer harness.deinit();

    if (std.mem.endsWith(u8, scan_sub, ".js")) {
        if (shouldRemovePathFromConfiguredCorpus(scan_sub, scan_sub)) return;
        if (shouldExcludePath(scan_sub, scan_sub)) return;
        if (skipPathReason(scan_sub, scan_sub)) |reason| {
            emitSkipRow(gpa, io, out, total, sub, 0, scan_sub, reason);
            return;
        }
        const src = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_test_source_bytes)) catch {
            emitSkipRow(gpa, io, out, total, sub, 0, scan_sub, "unreadable test source");
            return;
        };
        defer gpa.free(src);
        if (skipReasonForSource(gpa, &harness, scan_sub, src)) |reason|
            emitSkipRow(gpa, io, out, total, sub, 0, scan_sub, reason);
        return;
    }

    var dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var rel_paths = collectSubtreeRelPaths(gpa, io, dir, scan_sub, shallow) catch return;
    defer freeRelPaths(gpa, &rel_paths);

    var idx: usize = 0;
    for (rel_paths.items, 0..) |rel_path, current_global_idx| {
        if (current_global_idx < spec.shard_start) continue;
        if (spec.shard_limit != 0 and current_global_idx >= spec.shard_start + spec.shard_limit) break;
        const current_idx = idx;
        idx += 1;

        if (skipPathReason(scan_sub, rel_path)) |reason| {
            emitSkipRow(gpa, io, out, total, sub, current_idx, rel_path, reason);
            continue;
        }

        const src = dir.readFileAlloc(io, rel_path, gpa, .limited(max_test_source_bytes)) catch {
            emitSkipRow(gpa, io, out, total, sub, current_idx, rel_path, "unreadable test source");
            continue;
        };
        const maybe_abs_path = std.fs.path.join(gpa, &.{ path, rel_path }) catch null;
        const abs_path = maybe_abs_path orelse rel_path;
        const maybe_reason = skipReasonForSource(gpa, &harness, abs_path, src);
        if (maybe_abs_path) |owned_abs_path| gpa.free(owned_abs_path);
        gpa.free(src);
        if (maybe_reason) |reason|
            emitSkipRow(gpa, io, out, total, sub, current_idx, rel_path, reason);
    }
}

fn listExcludedForSubtree(gpa: std.mem.Allocator, io: std.Io, root: []const u8, sub: []const u8, total: *usize) !void {
    const out = std.Io.File.stdout();
    const spec = subtreeSpec(sub);
    const scan_sub = spec.scan_sub;
    const shallow = spec.shallow;
    const path = resolveUnderRoot(gpa, root, scan_sub) orelse return;
    defer gpa.free(path);

    if (std.mem.endsWith(u8, scan_sub, ".js")) {
        if (removedPathReason(scan_sub, scan_sub)) |reason| {
            emitSkipRow(gpa, io, out, total, sub, 0, scan_sub, reason);
            return;
        }
        if (excludePathReason(scan_sub, scan_sub)) |reason|
            emitSkipRow(gpa, io, out, total, sub, 0, scan_sub, reason);
        return;
    }

    var dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var rel_paths = collectAllSubtreeRelPaths(gpa, io, dir, shallow) catch return;
    defer freeRelPaths(gpa, &rel_paths);

    var global_idx: usize = 0;
    var idx: usize = 0;
    for (rel_paths.items) |rel_path| {
        if (removedPathReason(scan_sub, rel_path)) |reason| {
            emitSkipRow(gpa, io, out, total, sub, idx, rel_path, reason);
            continue;
        }
        const current_global_idx = global_idx;
        global_idx += 1;
        if (current_global_idx < spec.shard_start) continue;
        if (spec.shard_limit != 0 and current_global_idx >= spec.shard_start + spec.shard_limit) break;
        if (excludePathReason(scan_sub, rel_path)) |reason| {
            emitSkipRow(gpa, io, out, total, sub, idx, rel_path, reason);
            continue;
        }
        idx += 1;
    }
}

fn emitSkipRow(gpa: std.mem.Allocator, io: std.Io, out: std.Io.File, total: *usize, sub: []const u8, idx: usize, path: []const u8, reason: []const u8) void {
    const row = std.fmt.allocPrint(gpa, "{s}\t{d}\t{s}\t{s}\n", .{ sub, idx, path, reason }) catch return;
    defer gpa.free(row);
    out.writeStreamingAll(io, row) catch {};
    total.* += 1;
}

fn skipReasonForSource(gpa: std.mem.Allocator, harness: *Harness, abs_path: []const u8, src: []const u8) ?[]const u8 {
    var meta = parseMeta(gpa, src);
    defer meta.deinit(gpa);
    if (meta.unsupported_flag) return meta.unsupported_reason orelse "unsupported metadata";
    if (!meta.raw) {
        for (meta.includes.items) |include_name| {
            _ = harnessIncludeOverride(abs_path, include_name) orelse
                harness.get(include_name) orelse return "missing harness include";
        }
    }
    return null;
}

fn shouldSkipPath(sub: []const u8, rel_path: []const u8) bool {
    return skipPathReason(sub, rel_path) != null;
}

fn shouldExcludePath(sub: []const u8, rel_path: []const u8) bool {
    return excludePathReason(sub, rel_path) != null;
}

fn removedPathReason(sub: []const u8, rel_path: []const u8) ?[]const u8 {
    const path = if (std.mem.startsWith(u8, rel_path, "./")) rel_path[2..] else rel_path;
    for (removed_path_prefixes) |removed| {
        if (pathPrefixMatches(sub, path, removed.sub, removed.prefix)) return removed.reason;
    }
    return null;
}

fn shouldRemovePathFromConfiguredCorpus(sub: []const u8, rel_path: []const u8) bool {
    return removedPathReason(sub, rel_path) != null;
}

fn excludePathReason(sub: []const u8, rel_path: []const u8) ?[]const u8 {
    const path = if (std.mem.startsWith(u8, rel_path, "./")) rel_path[2..] else rel_path;
    for (excluded_path_prefixes) |excluded| {
        if (pathPrefixMatches(sub, path, excluded.sub, excluded.prefix)) return excluded.reason;
    }
    return null;
}

fn skipPathReason(sub: []const u8, rel_path: []const u8) ?[]const u8 {
    const path = if (std.mem.startsWith(u8, rel_path, "./")) rel_path[2..] else rel_path;
    for (unsupported_subtrees) |unsupported| {
        if (std.mem.eql(u8, sub, unsupported)) return "unsupported subtree";
    }
    for (unsupported_path_prefixes) |unsupported| {
        if (std.mem.eql(u8, sub, unsupported.sub) and std.mem.startsWith(u8, path, unsupported.prefix)) return "unsupported path prefix";
    }
    return null;
}

fn pathPrefixMatches(sub: []const u8, path: []const u8, base_sub: []const u8, prefix: []const u8) bool {
    if (std.mem.eql(u8, sub, base_sub)) return std.mem.startsWith(u8, path, prefix);
    if (!std.mem.startsWith(u8, sub, base_sub) or sub.len <= base_sub.len or sub[base_sub.len] != '/') return false;

    const tail = sub[base_sub.len + 1 ..];
    if (std.mem.startsWith(u8, tail, prefix)) return true;
    if (std.mem.startsWith(u8, prefix, tail) and prefix.len > tail.len and prefix[tail.len] == '/')
        return std.mem.startsWith(u8, path, prefix[tail.len + 1 ..]);
    return false;
}

fn emit(out: std.Io.File, io: std.Io, buf: []u8, idx: usize, o: Outcome) void {
    // Prefix structured outcome lines with `RES\t` so arbitrary test output on
    // stdout cannot spoof outcomes or jump `max_idx` (#385).
    const line = std.fmt.bufPrint(buf, "RES\t{d}:{c}\n", .{ idx, outcomeChar(o) }) catch return;
    out.writeStreamingAll(io, line) catch {};
}

/// Parent: orchestrate per-subtree workers, recovering across crashes.
fn runParent(gpa: std.mem.Allocator, io: std.Io, root: []const u8) !void {
    const exe = std.process.executablePathAlloc(io, gpa) catch |err| {
        std.debug.print("test262: could not resolve own executable path ({s}); cannot spawn workers.\n", .{@errorName(err)});
        return err;
    };
    defer gpa.free(exe);

    std.debug.print("zig-js test262 ingestion (subprocess-isolated)\n==============================================\nroot: {s}\n", .{root});

    var total: Stats = .{};
    var any_dir = false;
    var missing_subtrees: usize = 0;
    for (subtrees) |sub| {
        const scan_sub = subtreePath(sub);
        const path = resolveUnderRoot(gpa, root, scan_sub) orelse {
            missing_subtrees += 1;
            continue;
        };
        defer gpa.free(path);
        if (std.mem.endsWith(u8, scan_sub, ".js")) {
            var probe = std.Io.Dir.cwd().openFile(io, path, .{}) catch {
                std.debug.print("  (missing: {s})\n", .{sub});
                missing_subtrees += 1;
                continue;
            };
            probe.close(io);
        } else {
            var probe = std.Io.Dir.cwd().openDir(io, path, .{}) catch {
                std.debug.print("  (missing: {s})\n", .{sub});
                missing_subtrees += 1;
                continue;
            };
            probe.close(io);
        }
        any_dir = true;

        var stats = driveSubtreeIsolated(gpa, io, exe, sub) catch |err| blk: {
            std.debug.print("  (subtree driver failed with {s} for {s})\n", .{ @errorName(err), sub });
            break :blk Stats{ .fail_other = 1 };
        };
        const vt = stats.validTotal();
        std.debug.print("  {s}: valid {d}/{d} ({d:.1}%)  [parse-fail {d} · runtime-fail {d} · host-fail {d}]  neg {d}/{d}\n", .{
            sub,              stats.pass,         vt,               Stats.pct(stats.pass, vt),
            stats.fail_parse, stats.fail_runtime, stats.fail_other, stats.pass_negative,
            stats.negTotal(),
        });
        total.merge(stats);
    }

    if (!any_dir) {
        std.debug.print("test262: corpus not found at '{s}'; skipping (set -Dtest262=<path>).\n", .{root});
        return;
    }

    const vt = total.validTotal();
    std.debug.print("----------------------------------------------\n", .{});
    std.debug.print("VALID (can we run it):  {d}/{d} ({d:.1}%)   parse-fail {d} · runtime-fail {d} · host-fail {d}\n", .{
        total.pass, vt, Stats.pct(total.pass, vt), total.fail_parse, total.fail_runtime, total.fail_other,
    });
    std.debug.print("NEGATIVE (strictness):  {d}/{d} ({d:.1}%)\n", .{
        total.pass_negative, total.negTotal(), Stats.pct(total.pass_negative, total.negTotal()),
    });
    std.debug.print("skipped (unsupported harness/path metadata): {d}\n", .{total.skip});
    if (missing_subtrees != 0) {
        std.debug.print("test262: {d} configured subtree(s) missing under '{s}'\n", .{ missing_subtrees, root });
        return error.Test262Failures;
    }
    if (total.fail_parse != 0 or
        total.fail_runtime != 0 or
        total.fail_other != 0 or
        total.fail_negative != 0 or
        total.skip != 0)
    {
        return error.Test262Failures;
    }
}

fn driveSubtreeIsolated(gpa: std.mem.Allocator, io: std.Io, exe: []const u8, sub: []const u8) !Stats {
    const argv = [_][]const u8{ exe, "--drive-subtree", sub };
    const res = try std.process.run(gpa, io, .{
        .argv = &argv,
        .stdout_limit = .limited(16 << 20),
        .stderr_limit = .limited(256 << 20),
    });
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);

    if (res.stderr.len != 0) std.debug.print("{s}", .{res.stderr});
    if (!res.term.success()) {
        std.debug.print("  (subtree driver exited unsuccessfully for {s}: {})\n", .{ sub, res.term });
    }

    var parsed: ?Stats = null;
    var lines = std.mem.splitScalar(u8, res.stdout, '\n');
    while (lines.next()) |line| {
        if (parseStatsLine(line)) |stats| {
            parsed = stats;
        } else if (line.len != 0) {
            std.debug.print("{s}\n", .{line});
        }
    }

    const stats = parsed orelse return error.MissingSubtreeStats;
    if (!res.term.success() and
        stats.fail_parse == 0 and
        stats.fail_runtime == 0 and
        stats.fail_other == 0 and
        stats.fail_negative == 0 and
        stats.skip == 0)
    {
        var failed = stats;
        failed.fail_other += 1;
        return failed;
    }
    return stats;
}

fn collectSubtreeSlice(gpa: std.mem.Allocator, io: std.Io, root: []const u8, sub: []const u8) ?std.ArrayListUnmanaged([]u8) {
    const spec = subtreeSpec(sub);
    const scan_sub = spec.scan_sub;
    const shallow = spec.shallow;
    const path = resolveUnderRoot(gpa, root, scan_sub) orelse return null;
    defer gpa.free(path);

    var out: std.ArrayListUnmanaged([]u8) = .empty;
    errdefer freeRelPaths(gpa, &out);

    if (std.mem.endsWith(u8, scan_sub, ".js")) {
        if (shouldRemovePathFromConfiguredCorpus(scan_sub, scan_sub)) return out;
        if (shouldExcludePath(scan_sub, scan_sub)) return out;
        const duped = gpa.dupe(u8, scan_sub) catch return null;
        out.append(gpa, duped) catch {
            gpa.free(duped);
            return null;
        };
        return out;
    }

    var dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return null;
    defer dir.close(io);

    var rel_paths = collectSubtreeRelPaths(gpa, io, dir, scan_sub, shallow) catch return null;
    defer freeRelPaths(gpa, &rel_paths);

    for (rel_paths.items, 0..) |rel_path, current_global_idx| {
        if (current_global_idx < spec.shard_start) continue;
        if (spec.shard_limit != 0 and current_global_idx >= spec.shard_start + spec.shard_limit) break;
        const duped = gpa.dupe(u8, rel_path) catch return null;
        out.append(gpa, duped) catch {
            gpa.free(duped);
            return null;
        };
    }
    return out;
}

/// Run one subtree to completion across worker (re)spawns. Each worker streams
/// `index:outcome` lines and a final `DONE`; a worker that dies without `DONE`
/// crashed on the next unreported test, which is recorded as a host failure
/// before respawning just past it.
fn driveSubtree(gpa: std.mem.Allocator, io: std.Io, root: []const u8, exe: []const u8, sub: []const u8, stats: *Stats) void {
    // Pre-collect subtree paths once instead of re-walking the directory on
    // every single worker invocation (O(N log N) vs O(N^2 log N)) (#318).
    var precollected = collectSubtreeSlice(gpa, io, root, sub);
    defer if (precollected) |*list| freeRelPaths(gpa, list);

    var next: usize = 0;
    // When a batched worker (>1 test) times out, fall back to single-test
    // workers through the end of that batch so earlier passing tests are
    // credited accurately and only the actual culprit is blamed (#337).
    var single_until: usize = 0;
    while (true) {
        var start_buf: [24]u8 = undefined;
        const start_str = std.fmt.bufPrint(&start_buf, "{d}", .{next}) catch return;
        var limit_buf: [24]u8 = undefined;
        const base_limit = workerLimitForSubtree(sub);
        const worker_limit: usize = if (next < single_until) 1 else base_limit;
        const limit_str = std.fmt.bufPrint(&limit_buf, "{d}", .{worker_limit}) catch return;
        const argv = [_][]const u8{ exe, "--worker", sub, start_str, limit_str };
        const next_path_for_timeout: ?[]const u8 = if (worker_limit == 1) blk: {
            if (precollected) |list| {
                break :blk if (next < list.items.len) list.items[next] else null;
            }
            break :blk null;
        } else null;
        // The engine's step budget handles normal execution, but malformed
        // semantics can still wedge one test. Treat no-output stalls like
        // crashes so one pathological case cannot block the whole corpus.
        const res = std.process.run(gpa, io, .{
            .argv = &argv,
            .stdout_limit = .limited(256 << 20),
            .stderr_limit = .limited(256 << 20),
            .timeout = workerTimeoutForSubtreePath(sub, next_path_for_timeout),
        }) catch |err| switch (err) {
            error.Timeout => {
                if (worker_limit > 1) {
                    single_until = @max(single_until, next + worker_limit);
                    continue;
                }
                const timed_path: ?[]const u8 = next_path_for_timeout orelse if (precollected) |list|
                    (if (next < list.items.len) list.items[next] else null)
                else
                    null;
                if (timed_path) |p| {
                    std.debug.print("  (worker timed out for {s} at {d}: {s})\n", .{ sub, next, p });
                } else {
                    std.debug.print("  (worker timed out for {s} at {d})\n", .{ sub, next });
                }
                stats.add(.fail_other);
                next += 1;
                continue;
            },
            else => {
                std.debug.print("  (worker run failed with {s} for {s} at {d})\n", .{ @errorName(err), sub, next });
                stats.add(.fail_other);
                return;
            },
        };
        defer gpa.free(res.stdout);
        defer gpa.free(res.stderr);

        var max_idx: ?usize = null;
        var expected_idx: usize = next;
        var done = false;
        var more = false;
        var lines = std.mem.splitScalar(u8, res.stdout, '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            if (std.mem.eql(u8, line, "DONE")) {
                done = true;
                continue;
            }
            if (std.mem.eql(u8, line, "MORE")) {
                more = true;
                continue;
            }
            if (std.mem.startsWith(u8, line, "XF\t")) {
                std.debug.print("{s}\n", .{line});
                continue;
            }
            // Require structured `RES\t<idx>:<char>` with exact length and
            // monotonic index so test stdout cannot spoof outcomes (#385).
            if (!std.mem.startsWith(u8, line, "RES\t")) continue;
            const payload = line[4..];
            const colon = std.mem.indexOfScalar(u8, payload, ':') orelse continue;
            if (colon + 2 != payload.len) continue;
            const idx = std.fmt.parseInt(usize, payload[0..colon], 10) catch continue;
            if (idx != expected_idx) continue;
            const o = charOutcome(payload[colon + 1]) orelse continue;
            stats.add(o);
            max_idx = idx;
            expected_idx = idx + 1;
        }
        if (done) {
            if (!res.term.success()) {
                std.debug.print("  (worker exited unsuccessfully after DONE for {s}: {})\n", .{ sub, res.term });
                stats.add(.fail_other);
            }
            break;
        }
        if (more) {
            if (!res.term.success()) {
                std.debug.print("  (worker exited unsuccessfully after MORE for {s}: {})\n", .{ sub, res.term });
                stats.add(.fail_other);
            }
            next = if (max_idx) |m| m + 1 else next + 1;
            continue;
        }

        // The worker crashed (or timed out). Blame the next unreported test.
        const crasher = if (max_idx) |m| m + 1 else next;
        const crash_path: ?[]const u8 = if (precollected) |list|
            (if (crasher < list.items.len) list.items[crasher] else null)
        else
            null;
        if (crash_path) |p| {
            std.debug.print("  (worker crashed for {s} at {d}: {s})\n", .{ sub, crasher, p });
        } else {
            std.debug.print("  (worker crashed for {s} at {d})\n", .{ sub, crasher });
        }
        stats.add(.fail_other);
        next = crasher + 1; // strictly increases → guaranteed progress
    }
}

fn workerLimitForSubtree(sub: []const u8) usize {
    if (std.mem.eql(u8, sub, "test/staging")) return 1;
    // One test per worker process for the blocking-wait corpus: a worker
    // timeout discards the batch's partial stdout and blames its FIRST test,
    // so a wedged agent test in a 10-batch would cost up to 10×30s to crawl
    // past. At limit 1 a deadlock costs one timeout and blames the right test.
    if (std.mem.eql(u8, sub, "test/built-ins/Atomics")) return 1;
    // These large built-ins contain clusters of individually quick constructor,
    // regexp, coercion, and resizable-buffer stress tests whose 10-test batches
    // can exceed the 30s backstop on a long parent run. Keep them single-test
    // so a finite slow cluster cannot be mis-scored as several host failures.
    if (std.mem.eql(u8, sub, "test/built-ins/RegExp/.") or
        std.mem.eql(u8, sub, "test/built-ins/String") or
        std.mem.eql(u8, sub, "test/built-ins/TypedArray")) return 1;
    // Class destructuring contains a few finite but expensive private-field
    // binding patterns. Keep them exact so the parent can grant only those
    // paths a longer timeout without hiding neighboring regressions.
    if (std.mem.eql(u8, sub, "test/language/expressions/class")) return 1;
    // Some non-ISO calendar PlainMonthDay intl cases are slow but finite. Keep
    // them isolated so the parent does not discard a completed slow batch as a
    // timeout and mis-score its first test as a host failure.
    if (std.mem.startsWith(u8, sub, "test/intl402/Temporal/PlainMonthDay")) return 1;
    // The URI decode Sputnik stress tests include large UTF-8 range sweeps.
    // Batch them singly so the one slow sweep does not lose nearby quick passes.
    if (std.mem.eql(u8, sub, "test/built-ins/decodeURI") or
        std.mem.eql(u8, sub, "test/built-ins/decodeURIComponent")) return 1;
    // Generated Unicode property RegExp tests are large but finite. One-test
    // workers keep parent progress granular and timeout blame exact.
    if (std.mem.startsWith(u8, sub, "test/built-ins/RegExp/property-escapes/generated/.#")) return 1;
    return 10;
}

fn workerTimeoutForSubtreePath(sub: []const u8, path: ?[]const u8) std.Io.Timeout {
    if (path) |p| {
        if (std.mem.eql(u8, sub, "test/staging") and
            std.mem.eql(u8, p, "sm/TypedArray/sort_large_countingsort.js"))
            return slow_worker_timeout;
        if (std.mem.eql(u8, sub, "test/staging") and
            std.mem.startsWith(u8, p, "sm/Date/dst-offset-caching-"))
            return very_slow_worker_timeout;
        if (std.mem.eql(u8, sub, "test/language/expressions/class") and
            std.mem.eql(u8, p, "dstr/private-meth-dflt-ary-ptrn-rest-id-direct.js"))
            return very_slow_worker_timeout;
        if (std.mem.eql(u8, sub, "test/built-ins/TypedArray") and
            std.mem.startsWith(u8, p, "prototype/copyWithin/coerced-values-"))
            return very_slow_worker_timeout;
    }
    if (std.mem.startsWith(u8, sub, "test/intl402/Temporal/PlainMonthDay") or
        std.mem.eql(u8, sub, "test/built-ins/decodeURI") or
        std.mem.eql(u8, sub, "test/built-ins/decodeURIComponent") or
        std.mem.startsWith(u8, sub, "test/built-ins/RegExp/property-escapes/generated/.#"))
        return slow_worker_timeout;
    return worker_timeout;
}
