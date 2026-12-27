//! Local-time offsets from the operating system, for builds without the IANA
//! tables.
//!
//! The default engine carries its own transition tables, which `Intl` and
//! `Temporal` need for any zone. A `-Dslim=true` build leaves them out, but
//! `Date` still has to run in the host's zone, and libc already knows it: the
//! rules, daylight saving included, come from the system's own tzdata, so they
//! cost no bytes here and stay as current as the system.

const std = @import("std");
const builtin = @import("builtin");

/// `struct tm` with `tm_gmtoff`, which every libc listed below lays out alike.
const Tm = extern struct {
    sec: c_int,
    min: c_int,
    hour: c_int,
    mday: c_int,
    mon: c_int,
    year: c_int,
    wday: c_int,
    yday: c_int,
    isdst: c_int,
    gmtoff: c_long,
    zone: ?[*:0]const u8,
};

extern "c" fn tzset() void;
extern "c" fn localtime_r(clock: *const std.c.time_t, result: *Tm) ?*Tm;

/// Whether libc can answer for this target. Elsewhere local time is UTC.
pub const supported = builtin.link_libc and switch (builtin.os.tag) {
    .macos, .ios, .tvos, .watchos, .visionos, .linux, .freebsd, .openbsd, .netbsd => true,
    else => false,
};

/// Read the process zone from `TZ` or the system setting. `localtime_r` need
/// not do that itself (POSIX), so this comes once, before the first lookup.
pub fn prepare() void {
    if (comptime supported) tzset();
}

/// Offset from UTC in seconds at `epoch_s` in the process zone, or null when
/// libc cannot tell.
pub fn offsetAt(epoch_s: i64) ?i64 {
    if (comptime !supported) return null;
    const clock = std.math.cast(std.c.time_t, epoch_s) orelse return null;
    var local: Tm = undefined;
    if (localtime_r(&clock, &local) == null) return null;
    return local.gmtoff;
}

/// The name to show for the process zone, given a non-empty `TZ` value or the
/// target of `/etc/localtime`: the part after `zoneinfo/`, or the value itself
/// when it is a rule such as `CET-1CEST`. It is a label only; `offsetAt` never
/// depends on it.
pub fn label(raw_in: []const u8) []const u8 {
    const raw = if (raw_in.len != 0 and raw_in[0] == ':') raw_in[1..] else raw_in;
    const name = if (std.mem.lastIndexOf(u8, raw, "/zoneinfo/")) |marker|
        raw[marker + "/zoneinfo/".len ..]
    else
        raw;
    if (name.len == 0) return "UTC";
    for ([_][]const u8{ "UTC", "Etc/UTC", "GMT" }) |utc| {
        if (std.ascii.eqlIgnoreCase(name, utc)) return "UTC";
    }
    return if (name[0] == '/') "Local Time" else name;
}

test "host zone labels" {
    try std.testing.expectEqualStrings("Europe/Berlin", label("/var/db/timezone/zoneinfo/Europe/Berlin"));
    try std.testing.expectEqualStrings("US/Pacific", label(":US/Pacific"));
    try std.testing.expectEqualStrings("CET-1CEST", label("CET-1CEST"));
    try std.testing.expectEqualStrings("UTC", label("/usr/share/zoneinfo/Etc/UTC"));
    try std.testing.expectEqualStrings("UTC", label(":"));
    try std.testing.expectEqualStrings("Local Time", label("/etc/my-localtime"));
}

test "host offsets follow the process zone and its daylight saving" {
    if (comptime !supported) return error.SkipZigTest;
    const setenv = @extern(*const fn ([*:0]const u8, [*:0]const u8, c_int) callconv(.c) c_int, .{ .name = "setenv" });
    const unsetenv = @extern(*const fn ([*:0]const u8) callconv(.c) c_int, .{ .name = "unsetenv" });
    const before = std.c.getenv("TZ");
    var saved: [256:0]u8 = undefined;
    const keep = if (before) |value| blk: {
        const text = std.mem.span(value);
        if (text.len >= saved.len) return error.SkipZigTest;
        @memcpy(saved[0..text.len], text);
        saved[text.len] = 0;
        break :blk true;
    } else false;
    defer {
        _ = if (keep) setenv("TZ", &saved, 1) else unsetenv("TZ");
        prepare();
    }

    // A rule string needs no tzdata files, so this holds on a bare machine.
    try std.testing.expectEqual(@as(c_int, 0), setenv("TZ", "CET-1CEST,M3.5.0,M10.5.0/3", 1));
    prepare();
    try std.testing.expectEqual(@as(?i64, 3600), offsetAt(1_798_286_400)); // 2026-12-26T12:00Z
    try std.testing.expectEqual(@as(?i64, 7200), offsetAt(1_782_475_200)); // 2026-06-26T12:00Z
}
