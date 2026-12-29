//! Assembles the published package: every `.paths` entry of build.zig.zon, with
//! the unit tests taken out of the Zig sources.
//!
//! The engine keeps its tests beside the code they cover, and they make up a
//! large part of the source. A dependency's tests never run for its consumers,
//! so the package leaves them out. Each removed test keeps its line breaks:
//! compile errors and stack traces from the package point at the same lines as
//! this repository.

const std = @import("std");

const max_file_bytes = 64 * 1024 * 1024;

const Manifest = struct { paths: []const []const u8 };

const Totals = struct { files: usize = 0, tests: usize = 0 };

/// Returns `source` with every `test` declaration reduced to its line breaks.
fn withoutTests(gpa: std.mem.Allocator, source: [:0]const u8, tests: *usize) ![]u8 {
    var tree = try std.zig.Ast.parse(gpa, source, .{ .mode = .zig });
    defer tree.deinit(gpa);
    if (tree.errors.len != 0) return error.InvalidZigSource;

    const out = try gpa.dupe(u8, source);
    errdefer gpa.free(out);
    const removed = try gpa.alloc(bool, source.len);
    defer gpa.free(removed);
    @memset(removed, false);

    for (tree.nodes.items(.tag), 0..) |tag, index| {
        if (tag != .test_decl) continue;
        const node: std.zig.Ast.Node.Index = @fromBackingInt(@as(u32, @intCast(index)));
        const last = tree.lastToken(node);
        const start = tree.tokenStart(tree.firstToken(node));
        const end = tree.tokenStart(last) + tree.tokenSlice(last).len;
        @memset(removed[start..end], true);
        tests.* += 1;
    }

    var len: usize = 0;
    for (source, removed) |byte, gone| {
        if (gone and byte != '\n') continue;
        out[len] = byte;
        len += 1;
    }
    return gpa.realloc(out, len);
}

fn copyFile(gpa: std.mem.Allocator, io: std.Io, from: std.Io.Dir, to: std.Io.Dir, path: []const u8, totals: *Totals) !void {
    const source = try from.readFileAllocOptions(io, path, gpa, .limited(max_file_bytes), .of(u8), 0);
    defer gpa.free(source);
    if (std.fs.path.dirname(path)) |parent| try to.createDirPath(io, parent);
    totals.files += 1;
    if (!std.mem.endsWith(u8, path, ".zig")) return to.writeFile(io, .{ .sub_path = path, .data = source });

    const stripped = withoutTests(gpa, source, &totals.tests) catch |err| {
        std.debug.print("package: {s}: {t}\n", .{ path, err });
        return err;
    };
    defer gpa.free(stripped);
    try to.writeFile(io, .{ .sub_path = path, .data = stripped });
}

fn assemble(gpa: std.mem.Allocator, io: std.Io, from: std.Io.Dir, to: std.Io.Dir) !Totals {
    const manifest_source = try from.readFileAllocOptions(io, "build.zig.zon", gpa, .limited(max_file_bytes), .of(u8), 0);
    defer gpa.free(manifest_source);
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const manifest = std.zon.parse.fromSlice(Manifest, .{
        .gpa = gpa,
        .arena = arena_state.allocator(),
        .source = manifest_source,
        .diagnostics = &diagnostics,
        .ignore_unknown_fields = true,
    }) catch |err| {
        if (err == error.ParseZon) std.debug.print("{f}", .{diagnostics.fmt("build.zig.zon")});
        return err;
    };

    var totals: Totals = .{};
    for (manifest.paths) |path| {
        var dir = from.openDir(io, path, .{ .iterate = true }) catch |err| switch (err) {
            error.NotDir => {
                try copyFile(gpa, io, from, to, path, &totals);
                continue;
            },
            else => return err,
        };
        defer dir.close(io);
        var walker = try dir.walk(gpa);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            if (entry.kind != .file) continue;
            const file = try std.fs.path.join(gpa, &.{ path, entry.path });
            defer gpa.free(file);
            try copyFile(gpa, io, from, to, file, &totals);
        }
    }
    return totals;
}

pub fn main(init: std.process.Init) !void {
    var args = std.process.Args.Iterator.init(init.minimal.args);
    _ = args.next();
    const destination = args.next() orelse {
        std.debug.print("usage: zig build package -- <new directory>\n", .{});
        std.process.exit(2);
    };
    // A leftover file would be published too, so only ever fill a new directory.
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(destination)) |parent| try cwd.createDirPath(init.io, parent);
    try cwd.createDir(init.io, destination, .default_dir);
    var to = try cwd.openDir(init.io, destination, .{});
    defer to.close(init.io);
    const totals = try assemble(init.gpa, init.io, cwd, to);
    std.debug.print("package: {d} files, {d} tests left out\n", .{ totals.files, totals.tests });
}

fn expectWithoutTests(expected: []const u8, source: [:0]const u8, expected_tests: usize) !void {
    var tests: usize = 0;
    const actual = try withoutTests(std.testing.allocator, source, &tests);
    defer std.testing.allocator.free(actual);
    try std.testing.expectEqualStrings(expected, actual);
    try std.testing.expectEqual(expected_tests, tests);
}

test "named, unnamed, identifier and nested tests go and line numbers stay" {
    try expectWithoutTests(
        "const a = 1;\n\n\n\nconst b = struct {\n    \n    const c = 2;\n};\n\n\n",
        "const a = 1;\ntest \"a\" {\n    _ = a;\n}\nconst b = struct {\n    test {}\n    const c = 2;\n};\ntest b {}\n\n",
        3,
    );
}

test "text that only looks like a test stays" {
    const source =
        \\const testing = "test \"x\" {";
        \\// test "comment" {
        \\const text =
        \\    \\test "in a string" {
        \\    \\}
        \\;
        \\
    ;
    try expectWithoutTests(source, source, 0);
}

test "braces inside a test's strings do not end it early" {
    try expectWithoutTests("\n\n\n\nconst after = 1;\n", "test \"a\" {\n    _ =\n        \\\\}\n    ; }\nconst after = 1;\n", 1);
}

test "source that does not parse is refused" {
    var tests: usize = 0;
    try std.testing.expectError(error.InvalidZigSource, withoutTests(std.testing.allocator, "test {", &tests));
}

test "the package holds the manifest's paths and nothing else" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var from = std.testing.tmpDir(.{ .iterate = true });
    defer from.cleanup();
    var to = std.testing.tmpDir(.{ .iterate = true });
    defer to.cleanup();
    try from.dir.createDirPath(io, "src/deep");
    try from.dir.createDirPath(io, "tools");
    for ([_][2][]const u8{
        .{ "build.zig.zon", ".{ .name = .x, .paths = .{ \"build.zig.zon\", \"src\", \"tools/used.js\" } }" },
        .{ "src/a.zig", "const a = 1;\ntest {}\n" },
        .{ "src/deep/data.txt", "test {}\n" },
        .{ "tools/used.js", "used" },
        .{ "tools/unused.js", "unused" },
    }) |file| try from.dir.writeFile(io, .{ .sub_path = file[0], .data = file[1] });

    const totals = try assemble(gpa, io, from.dir, to.dir);
    try std.testing.expectEqual(Totals{ .files = 4, .tests = 1 }, totals);
    for ([_][2][]const u8{
        .{ "src/a.zig", "const a = 1;\n\n" },
        .{ "src/deep/data.txt", "test {}\n" },
        .{ "tools/used.js", "used" },
    }) |file| {
        const actual = try to.dir.readFileAlloc(io, file[0], gpa, .limited(1024));
        defer gpa.free(actual);
        try std.testing.expectEqualStrings(file[1], actual);
    }
    try std.testing.expectError(error.FileNotFound, to.dir.access(io, "tools/unused.js", .{}));
}
