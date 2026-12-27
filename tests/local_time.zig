//! `Date` in the process zone, run by `zig build test-local-time` with
//! `TZ=Europe/Berlin`: winter, summer, both directions, and the hour the
//! spring change skips. The expectations hold for the default build, which has
//! its own IANA tables, and for `-Dslim=true`, which asks libc.

const std = @import("std");
const js = @import("js");

const checks = [_]struct { source: []const u8, expected: []const u8 }{
    .{ .source = "String(new Date(Date.UTC(2026, 11, 26, 23, 30)))", .expected = "Sun Dec 27 2026 00:30:00 GMT+0100 (Europe/Berlin)" },
    .{ .source = "String(new Date(Date.UTC(2026, 6, 1, 12)).getHours())", .expected = "14" },
    .{ .source = "String(new Date(Date.UTC(2026, 6, 1, 12)).getTimezoneOffset())", .expected = "-120" },
    .{ .source = "new Date(2026, 6, 1, 12).toISOString()", .expected = "2026-07-01T10:00:00.000Z" },
    .{ .source = "new Date('2026-12-27T00:15').toISOString()", .expected = "2026-12-26T23:15:00.000Z" },
    .{ .source = "new Date(2026, 2, 29, 2, 30).toISOString()", .expected = "2026-03-29T01:30:00.000Z" },
    .{ .source = "new Date(2026, 9, 25, 2, 30).toISOString()", .expected = "2026-10-25T00:30:00.000Z" },
    .{ .source = "new Date(Date.UTC(2026, 6, 1, 12)).toISOString()", .expected = "2026-07-01T12:00:00.000Z" },
};

pub fn main() !void {
    const allocator = std.heap.c_allocator;
    const context = try js.Context.createWith(allocator, .{ .enable_gc = true, .enable_jit = false });
    defer context.destroy();
    var failed: usize = 0;
    for (checks) |check| {
        // Compared inside the engine, so this needs no string export.
        const source = try std.fmt.allocPrint(allocator, "(() => {{ const actual = {s}; if (actual !== \"{s}\") throw new Error(actual); return 1; }})()", .{ check.source, check.expected });
        defer allocator.free(source);
        const result = context.evaluateProtected(source) catch {
            std.debug.print("local time: {s} is not {s}\n", .{ check.source, check.expected });
            failed += 1;
            continue;
        };
        _ = context.unprotectValue(result);
    }
    if (failed != 0) return error.LocalTimeMismatch;
    std.debug.print("local time: {d} checks passed\n", .{checks.len});
}
