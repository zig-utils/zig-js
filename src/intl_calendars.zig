//! A day's era, year, month and day in the calendars that Intl.DateTimeFormat
//! knows, numbered as ICU numbers them so that they index its names. The rules
//! are ICU's; tools/gen_calendar_tables.ts explains `intl_calendars_data.bin`,
//! which holds what no short rule gives.
const std = @import("std");
const Calendar = @import("cldr_dates.zig").Calendar;

const blob = @embedFile("intl_calendars_data.bin");

fn read(comptime T: type, off: usize) T {
    return std.mem.readInt(T, blob[off..][0..@divExact(@bitSizeOf(T), 8)], .little);
}

const Table = struct {
    offset: usize,
    count: usize,

    fn at(self: Table, comptime T: type, index: usize) T {
        return read(T, self.offset + index * @divExact(@bitSizeOf(T), 8));
    }
};
fn table(index: usize) Table {
    return .{ .offset = read(u32, 8 + 8 * index), .count = read(u32, 12 + 8 * index) };
}
const chinese_years = table(0);
const dangi_years = table(1);
const umalqura_years = table(2);
const persian_years = table(3);
const japanese_eras = table(4);

comptime {
    if (!std.mem.eql(u8, blob[0..8], "ZJCA0001")) @compileError("invalid intl_calendars_data.bin header");
}

pub const Day = struct {
    era: usize = 0,
    /// The year of the era; in a Chinese calendar, that of the cycle of 60.
    year: i64,
    /// The year without an era; in a Chinese calendar, the Gregorian year it begins in.
    related_year: i64,
    /// 1-60 in a Chinese calendar, else 0.
    cyclic_year: u8 = 0,
    /// From 0. The Hebrew calendar always counts Adar I.
    month: u8,
    leap_month: bool = false,
    leap_year: bool = false,
    day: u8,
};

const Civil = struct { year: i64, month: u8, day: u8 };

fn civil(epoch_day: i64) Civil {
    const from_march = epoch_day + 719468;
    const era = @divFloor(from_march, 146097);
    const doe = from_march - era * 146097;
    const yoe = @divTrunc(doe - @divTrunc(doe, 1460) + @divTrunc(doe, 36524) - @divTrunc(doe, 146096), 365);
    const doy = doe - (365 * yoe + @divTrunc(yoe, 4) - @divTrunc(yoe, 100));
    const month = @divTrunc(5 * doy + 2, 153);
    return .{
        .year = yoe + era * 400 + @as(i64, if (month >= 10) 1 else 0),
        .month = @intCast(if (month < 10) month + 2 else month - 10),
        .day = @intCast(doy - @divTrunc(153 * month + 2, 5) + 1),
    };
}

/// 1 January of `year`, in days since 1970.
fn yearStart(year: i64) i64 {
    const y = year - 1;
    return 365 * y + @divFloor(y, 4) - @divFloor(y, 100) + @divFloor(y, 400) - 719162;
}

fn isLeap(year: i64) bool {
    return yearStart(year + 1) - yearStart(year) == 366;
}

fn plain(era: usize, year: i64, related_year: i64, month: i64, day: i64) Day {
    return .{ .era = era, .year = year, .related_year = related_year, .month = @intCast(month), .day = @intCast(day) };
}

pub fn of(calendar: Calendar, epoch_day: i64) Day {
    return switch (calendar) {
        .gregory, .iso8601, .buddhist, .roc, .japanese => gregorian(calendar, epoch_day),
        .chinese => lunar(chinese_years, epoch_day),
        .dangi => lunar(dangi_years, epoch_day),
        .coptic, .ethiopic, .ethioaa => coptic(calendar, epoch_day),
        .hebrew => hebrew(epoch_day),
        .indian => indian(epoch_day),
        .islamic, .@"islamic-civil" => islamic(epoch_day + 492148),
        .@"islamic-tbla" => islamic(epoch_day + 492149),
        .@"islamic-umalqura" => umalqura(epoch_day),
        .persian => persian(epoch_day),
    };
}

fn gregorian(calendar: Calendar, epoch_day: i64) Day {
    const date = civil(epoch_day);
    const y = date.year;
    var era: usize = 0;
    const year = switch (calendar) {
        .buddhist => y + 543,
        .roc => if (y > 1911) y - 1911 else 1912 - y,
        .japanese => blk: {
            // Days before the first era count back from it.
            const start = y << 9 | (@as(i64, date.month) + 1) << 5 | date.day;
            var i = japanese_eras.count;
            while (i > 1) {
                i -= 1;
                if (japanese_eras.at(i32, i) <= start) break;
            } else i = 0;
            era = i;
            break :blk y - (japanese_eras.at(i32, i) >> 9) + 1;
        },
        else => if (y > 0) y else 1 - y,
    };
    if (calendar != .japanese and calendar != .buddhist) era = @intFromBool(y > @as(i64, if (calendar == .roc) 1911 else 0));
    return plain(era, year, y, date.month, date.day);
}

fn coptic(calendar: Calendar, epoch_day: i64) Day {
    const day = epoch_day + @as(i64, if (calendar == .coptic) 615923 else 716732);
    const cycle = @divFloor(day, 1461);
    const rest = @mod(day, 1461);
    const y = 4 * cycle + @divTrunc(rest, 365) - @divTrunc(rest, 1460);
    const day_of_year = if (rest == 1460) 365 else @mod(rest, 365);
    const month = @divTrunc(day_of_year, 30);
    const day_of_month = @mod(day_of_year, 30) + 1;
    if (calendar == .ethioaa) return plain(0, y + 5500, y + 5500, month, day_of_month);
    if (y > 0) return plain(1, y, y, month, day_of_month);
    return plain(0, if (calendar == .coptic) 1 - y else y + 5500, y, month, day_of_month);
}

fn indian(epoch_day: i64) Day {
    var date_year = civil(epoch_day).year;
    var day = epoch_day - yearStart(date_year) - 80;
    if (day < 0) {
        date_year -= 1;
        day = epoch_day - yearStart(date_year) - 80;
    }
    const year = date_year - 78;
    const first: i64 = if (isLeap(date_year)) 31 else 30;
    if (day < first) return plain(0, year, year, 0, day + 1);
    day -= first;
    if (day < 5 * 31) return plain(0, year, year, @divTrunc(day, 31) + 1, @mod(day, 31) + 1);
    day -= 5 * 31;
    return plain(0, year, year, @divTrunc(day, 30) + 6, @mod(day, 30) + 1);
}

/// The arithmetic calendar; `day` counts from its first day.
fn islamic(day: i64) Day {
    const year = @divFloor(30 * day + 10646, 10631);
    const day_of_year = day - (year - 1) * 354 - @divFloor(3 + 11 * year, 30);
    // Months have 30 and 29 days by turns; the last one ends with the year.
    const month = @min(@divTrunc(2 * day_of_year, 59), 11);
    const day_of_month = day_of_year - @divTrunc(59 * month + 1, 2) + 1;
    return plain(0, year, year, month, day_of_month);
}

fn umalqura(epoch_day: i64) Day {
    const first_day = -31826; // 1 Muharram 1300, 1882-11-12
    var day = epoch_day - first_day;
    if (day >= 0) for (0..umalqura_years.count) |i| {
        const long = umalqura_years.at(u16, i);
        const length = 29 * 12 + @as(i64, @popCount(long));
        if (day < length) return monthOf(plain(0, 1300 + @as(i64, @intCast(i)), 1300 + @as(i64, @intCast(i)), 0, 1), long, day);
        day -= length;
    };
    return islamic(epoch_day + 492148);
}

/// Moves `first`, the first day of a year, on by `days` through months of 29 days, or 30 where `long` has a bit.
fn monthOf(first: Day, long: u16, days: i64) Day {
    var out = first;
    var day = days;
    while (true) {
        const length: i64 = 29 + @as(i64, long >> @intCast(out.month) & 1);
        if (day < length) break;
        day -= length;
        out.month += 1;
    }
    out.day = @intCast(day + 1);
    return out;
}

fn persian(epoch_day: i64) Day {
    const day = epoch_day + 492268;
    var year = @divFloor(33 * day + 3, 12053) + 1;
    if (persianStart(year) > day) year -= 1 else if (persianStart(year + 1) <= day) year += 1;
    const day_of_year = day - persianStart(year);
    const month = if (day_of_year < 216) @divTrunc(day_of_year, 31) else @divTrunc(day_of_year - 6, 30);
    return plain(0, year, year, month, day_of_year - (if (month <= 6) 31 * month else 30 * month + 6) + 1);
}

fn persianStart(year: i64) i64 {
    const start = 365 * (year - 1) + @divFloor(8 * year + 21, 33);
    for (0..persian_years.count) |i| if (persian_years.at(i16, i) == year) return start - 1;
    return start;
}

/// The day since the calendar's epoch on which `year` begins: that of its new moon, or later where the week or the length of a year forbids it.
fn hebrewNewYear(year: i64) i64 {
    const months = @divFloor(235 * year - 234, 19);
    const parts = months * 13753 + 12084; // of which a day has 25920
    const day = months * 29 + @divFloor(parts, 25920);
    const part = @mod(parts, 25920);
    const delay: i64 = switch (@mod(day, 7)) { // from Monday
        2, 4, 6 => 1,
        1 => if (part > 15 * 1080 + 204 and !hebrewLeap(year)) 2 else 0,
        0 => if (part > 21 * 1080 + 589 and hebrewLeap(year - 1)) 1 else 0,
        else => 0,
    };
    return day + delay + 1;
}

fn hebrewLeap(year: i64) bool {
    return @mod(7 * year + 1, 19) < 7;
}

fn hebrew(epoch_day: i64) Day {
    const day = epoch_day + 2092591;
    var year = @divFloor(day * 98496, 35975351) + 1;
    while (hebrewNewYear(year) > day) year -= 1;
    while (hebrewNewYear(year + 1) <= day) year += 1;
    const start = hebrewNewYear(year);
    const length = hebrewNewYear(year + 1) - start;
    const leap = hebrewLeap(year);
    // Heshvan and Kislev vary; Adar I exists in leap years only.
    const extra = @mod(length, 10) - 3;
    const lengths = [13]i64{ 30, @as(i64, if (extra == 2) 30 else 29), if (extra == 0) 29 else 30, 29, 30, if (leap) 30 else 0, 29, 30, 29, 30, 29, 30, 29 };
    var rest = day - start;
    var month: usize = 0;
    while (rest >= lengths[month]) : (month += 1) rest -= lengths[month];
    var out = plain(0, year, year, @intCast(month), rest + 1);
    out.leap_year = leap;
    return out;
}

/// The first year in the tables of the Chinese and Korean calendars.
const lunar_from = -1000;
/// About how long the seasons and the moon take to agree again; days beyond the tables look this many years nearer.
const lunar_cycle_years = 1689;
const lunar_cycle_days = 616_894;

fn lunar(years: Table, epoch_day: i64) Day {
    const last = lunar_from + @as(i64, @intCast(years.count)) - 1;
    var day = epoch_day;
    var shift: i64 = 0;
    const guess = civil(day).year;
    if (guess >= last) shift = @divFloor(guess - last, lunar_cycle_years) + 1;
    if (guess <= lunar_from) shift = -(@divFloor(lunar_from - guess, lunar_cycle_years) + 1);
    day -= shift * lunar_cycle_days;
    var year = civil(day).year;
    var row = years.at(u24, @intCast(year - lunar_from));
    var start = yearStart(year) + (row & 63);
    if (start > day) {
        year -= 1;
        row = years.at(u24, @intCast(year - lunar_from));
        start = yearStart(year) + (row & 63);
    }
    const leap: u8 = @intCast(row >> 6 & 15);
    var out = monthOf(plain(0, 0, year + shift * lunar_cycle_years, 0, 1), @intCast(row >> 10), day - start);
    if (leap != 0 and out.month + 1 >= leap) {
        out.leap_month = out.month + 1 == leap;
        out.month -= 1;
    }
    out.leap_year = leap != 0;
    out.cyclic_year = @intCast(@mod(out.related_year - 4, 60) + 1);
    out.year = out.cyclic_year;
    out.era = @intCast(@max(0, @divFloor(out.related_year + 2636, 60) + 1));
    return out;
}

test "intl_calendars days" {
    const expectEqual = std.testing.expectEqual;
    const day = 20152; // 2025-03-05
    try expectEqual(plain(1, 2025, 2025, 2, 5), of(.gregory, day));
    try expectEqual(plain(0, 2568, 2025, 2, 5), of(.buddhist, day));
    try expectEqual(plain(236, 7, 2025, 2, 5), of(.japanese, day));
    try expectEqual(plain(0, 1446, 1446, 8, 5), of(.@"islamic-umalqura", day));
    try expectEqual(plain(0, 1403, 1403, 11, 15), of(.persian, day));
    try expectEqual(plain(1, 1741, 1741, 5, 26), of(.coptic, day));
    try expectEqual(plain(0, 1946, 1946, 11, 14), of(.indian, day));
    const lunar_day = of(.chinese, day);
    try expectEqual(@as(u8, 42), lunar_day.cyclic_year);
    try expectEqual(@as(u8, 1), lunar_day.month);
    try expectEqual(@as(u8, 6), lunar_day.day);
    try std.testing.expect(of(.chinese, 20295).leap_month); // 2025-07-26, in the repeated sixth month
    try expectEqual(@as(u8, 6), of(.hebrew, day).month);
}
