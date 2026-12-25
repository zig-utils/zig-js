//! Time zone offsets and daylight saving through time, for Temporal, Date and
//! Intl. tools/gen_iana_offsets.ts writes `iana_offsets_data.bin` from ICU's
//! own zone rules; it holds every transition through 2100, and later years
//! repeat the calendar of an earlier one.
const std = @import("std");

const blob = @embedFile("iana_offsets_data.bin");
const header_size: usize = 16;
const zone_record_size: usize = 8;

fn read(comptime T: type, off: usize) T {
    return std.mem.readInt(T, blob[off..][0..@sizeOf(T)], .little);
}

const zones_len: usize = read(u32, 8);
const rows_offset: usize = header_size + zones_len * zone_record_size;
const names_offset: usize = rows_offset + @as(usize, read(u32, 12)) * 8;

comptime {
    if (!std.mem.eql(u8, blob[0..8], "ZJIZ0002") or names_offset > blob.len)
        @compileError("corrupt iana_offsets_data.bin");
}

pub const Offset = struct {
    /// Seconds east of UTC, daylight saving included.
    total: i32,
    /// Seconds of daylight saving in `total`.
    saving: i32,
};

/// One zone's transitions; row 0 is the offset before the first of them.
const Zone = struct {
    start: usize,
    len: usize,

    /// A row packs the instant (seconds, upper 36 bits), the offset (18 bits) and the minutes saved (10 bits).
    fn row(self: Zone, index: usize) i64 {
        return read(i64, rows_offset + (self.start + index) * 8);
    }
    fn time(self: Zone, index: usize) i64 {
        return self.row(index) >> 28;
    }
    fn offset(self: Zone, index: usize) Offset {
        const bits: u64 = @bitCast(self.row(index));
        return .{
            .total = @as(i32, @intCast((bits >> 10) & 0x3ffff)) - (1 << 17),
            .saving = @as(i32, @intCast(bits & 0x3ff)) * 60,
        };
    }
    /// The number of transitions at or before `epoch_s`, row 0 included.
    fn countThrough(self: Zone, epoch_s: i64) usize {
        var lo: usize = 1;
        var hi: usize = self.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.time(mid) <= epoch_s) lo = mid + 1 else hi = mid;
        }
        return lo;
    }
    /// Whether the zone still changes its clocks when the table ends.
    fn recurs(self: Zone) bool {
        return self.time(self.len - 1) >= table_end - 366 * 86400;
    }
    fn changesOffset(self: Zone, index: usize) bool {
        return self.offset(index).total != self.offset(index - 1).total;
    }
};

const table_end = 4_133_980_800; // 2101-01-01T00:00:00Z

fn find(name: []const u8) ?Zone {
    var lo: usize = 0;
    var hi: usize = zones_len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const pos = header_size + mid * zone_record_size;
        const zone_name = blob[names_offset + read(u16, pos) ..][0..read(u16, pos + 2)];
        switch (std.mem.order(u8, zone_name, name)) {
            .lt => lo = mid + 1,
            .gt => hi = mid,
            .eq => return .{ .start = read(u16, pos + 4), .len = read(u16, pos + 6) },
        }
    }
    return null;
}

/// 1 January of `year`, in days since 1970.
fn yearStart(year: i64) i64 {
    const y = year - 1;
    return 365 * (year - 1970) + @divFloor(y, 4) - @divFloor(y, 100) + @divFloor(y, 400) - 477;
}

fn yearOf(epoch_s: i64) i64 {
    const days = @divFloor(epoch_s, 86400);
    var year = 1970 + @divFloor(days * 400, 146097);
    while (yearStart(year) > days) year -= 1;
    while (yearStart(year + 1) <= days) year += 1;
    return year;
}

/// Seconds between the start of `year` and the start of the year in 2072-2099 with the same calendar.
fn repeatShift(year: i64) i64 {
    const start = yearStart(year);
    const length = yearStart(year + 1) - start;
    var like: i64 = 2072;
    while (@mod(start - yearStart(like), 7) != 0 or yearStart(like + 1) - yearStart(like) != length) like += 1;
    return (start - yearStart(like)) * 86400;
}

/// The offset of the canonical zone `name` at `epoch_s`, or null for a zone without a table.
pub fn at(name: []const u8, epoch_s: i64) ?Offset {
    const zone = find(name) orelse return null;
    const time = if (epoch_s >= table_end and zone.recurs()) epoch_s - repeatShift(yearOf(epoch_s)) else epoch_s;
    return zone.offset(zone.countThrough(time) - 1);
}

/// Whether daylight saving is in force at the nearest change of clocks on
/// either side of `epoch_s`, looking no further than `range` seconds.
pub fn savesNear(name: []const u8, epoch_s: i64, range: i64) bool {
    const zone = find(name) orelse return false;
    const time = if (epoch_s >= table_end and zone.recurs()) epoch_s - repeatShift(yearOf(epoch_s)) else epoch_s;
    const after = zone.countThrough(time);
    if (after > 1 and time - zone.time(after - 1) < range and zone.offset(after - 2).saving != 0) return true;
    return after < zone.len and zone.time(after) - time < range and zone.offset(after).saving != 0;
}

pub fn offsetAt(name: []const u8, epoch_s: i64) ?i32 {
    return if (at(name, epoch_s)) |o| o.total else null;
}

/// The instant after (`next`) or before `epoch_s` at which the zone's offset changes, or null.
pub fn transitionAt(name: []const u8, epoch_s: i64, next: bool) ?i64 {
    const zone = find(name) orelse return null;
    if (epoch_s >= yearStart(2100) * 86400 and zone.recurs()) {
        // The rule changes the clocks twice a year, so a neighboring year always has a transition.
        var year = yearOf(epoch_s);
        for (0..3) |_| {
            const shift = repeatShift(year);
            const from = yearStart(year) * 86400 - shift;
            const to = yearStart(year + 1) * 86400 - shift;
            var best: ?i64 = null;
            var i = zone.countThrough(from - 1);
            while (i < zone.len and zone.time(i) < to) : (i += 1) {
                const t = zone.time(i) + shift;
                if (next and t > epoch_s) return t;
                if (!next and t < epoch_s) best = t;
            }
            if (best) |t| return t;
            year += if (next) 1 else -1;
        }
        return null;
    }
    if (next) {
        var i = zone.countThrough(epoch_s);
        while (i < zone.len) : (i += 1) if (zone.changesOffset(i)) return zone.time(i);
        return null;
    }
    var i = zone.countThrough(epoch_s - 1);
    while (i > 1) {
        i -= 1;
        if (zone.changesOffset(i)) return zone.time(i);
    }
    return null;
}

test "iana_offsets packed binary lookups" {
    const expectEqual = std.testing.expectEqual;
    // 2024-01-15T00:00:00Z (EST) and 2024-07-15T00:00:00Z (EDT)
    try expectEqual(Offset{ .total = -18000, .saving = 0 }, at("America/New_York", 1705276800).?);
    try expectEqual(Offset{ .total = -14400, .saving = 3600 }, at("America/New_York", 1721001600).?);
    try expectEqual(@as(?i32, 0), offsetAt("Africa/Abidjan", 1705276800));
    try std.testing.expect(offsetAt("Mars/Olympus_Mons", 0) == null);
    try expectEqual(@as(?i64, 1710054000), transitionAt("America/New_York", 1705276800, true));
    try expectEqual(@as(?i64, 1699164000), transitionAt("America/New_York", 1705276800, false));
}

test "iana_offsets repeat the last rule after 2100" {
    const expectEqual = std.testing.expectEqual;
    const july_2433 = 14_627_779_200;
    try expectEqual(@as(?i32, -14400), offsetAt("America/New_York", july_2433));
    try expectEqual(@as(?i32, -18000), offsetAt("America/New_York", july_2433 + 180 * 86400));
    try expectEqual(@as(?i32, 0), offsetAt("Africa/Casablanca", july_2433));
    // 2101-03-13T07:00:00Z and 2100-11-07T06:00:00Z
    try expectEqual(@as(?i64, 4_140_140_400), transitionAt("America/New_York", table_end, true));
    try expectEqual(@as(?i64, 4_129_250_400), transitionAt("America/New_York", table_end, false));
}
