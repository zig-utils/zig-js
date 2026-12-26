//! Date, time zone, relative time and list data of every locale, written by
//! tools/gen_cldr_dates.ts to `cldr_dates_data.bin`.
//!
//! Texts and lists of u16 (ids of texts or of other lists) are numbered. They
//! live in 64 KB pages that are compressed one by one; a page is unpacked when
//! first read and then stays, so every slice returned here is permanent. The
//! generator has already resolved inheritance between locales: a locale's
//! record is complete. Only time zone names are looked up through the parents.
const std = @import("std");
const iana_offsets = @import("iana_offsets.zig");

const Oom = error{OutOfMemory};
const blob = @embedFile("cldr_dates_data.bin");
const page_size = 0x10000;

fn read(comptime T: type, off: usize) T {
    return std.mem.readInt(T, blob[off..][0..@sizeOf(T)], .little);
}

const Section = struct {
    offset: usize,
    count: usize,

    fn at(self: Section, comptime T: type, index: usize) T {
        return read(T, self.offset + index * @sizeOf(T));
    }
};
fn section(index: usize) Section {
    return .{ .offset = read(u32, 8 + 8 * index), .count = read(u32, 12 + 8 * index) };
}
const page_offsets = section(0);
const page_bytes = section(1);
const text_groups = section(2);
const list_groups = section(3);
const locale_index = section(4);
const zone_text_offsets = section(5);
const zone_text_parents = section(6);
const zone_rows = section(7);
const zone_history = section(8);
const zone_ids = section(9);
const zone_golden = section(10);
const zone_regions = section(11);
const strong_directions = section(12);

comptime {
    if (!std.mem.eql(u8, blob[0..8], "ZJDT0001")) @compileError("invalid cldr_dates_data.bin header");
}

// ── Pages, texts and lists ──────────────────────────────────────────────────

/// Unpacked pages. They are derived from constant data alone, so threads that race to fill a slot all have the right bytes.
var pages: [page_offsets.count]std.atomic.Value(?*const [page_size]u8) = @splat(.init(null));

fn page(index: usize) Oom!*const [page_size]u8 {
    return pages[index].load(.acquire) orelse unpack(index);
}

noinline fn unpack(index: usize) Oom!*const [page_size]u8 {
    const allocator = std.heap.page_allocator;
    const out = try allocator.create([page_size]u8);
    const start = page_offsets.at(u32, index);
    var input: std.Io.Reader = .fixed(blob[page_bytes.offset + start .. page_bytes.offset + page_offsets.at(u32, index + 1)]);
    var inflate: std.compress.flate.Decompress = .init(&input, .raw, &.{});
    var output: std.Io.Writer = .fixed(out);
    _ = inflate.reader.streamRemaining(&output) catch unreachable;
    std.debug.assert(output.end == page_size);
    if (pages[index].cmpxchgStrong(null, out, .acq_rel, .acquire)) |winner| {
        allocator.destroy(out);
        return winner.?;
    }
    return out;
}

/// Items are found by walking from the start of their group of 16.
fn group(groups: Section, id: u16) Oom![]const u8 {
    const offset = groups.at(u32, id / 16);
    return (try page(offset / page_size))[offset % page_size ..];
}

pub fn text(id: u16) Oom![]const u8 {
    var rest = try group(text_groups, id);
    for (0..id % 16) |_| rest = rest[std.mem.indexOfScalar(u8, rest, 0).? + 1 ..];
    return rest[0..std.mem.indexOfScalar(u8, rest, 0).?];
}

pub const List = struct {
    /// The length and the items; or, with the top bit set, the number of changes, the list changed, and (index, item) pairs.
    words: [*]const u8,

    fn word(self: List, index: usize) u16 {
        return std.mem.readInt(u16, self.words[2 * index ..][0..2], .little);
    }
    pub fn len(self: List) Oom!usize {
        const head = self.word(0);
        return if (head & 0x8000 == 0) head else (try list(self.word(1))).len();
    }
    pub fn at(self: List, index: usize) Oom!u16 {
        var from = self;
        next: while (true) {
            const head = from.word(0);
            if (head & 0x8000 == 0) return from.word(1 + index);
            for (0..head & 0x7fff) |i| if (from.word(2 + 2 * i) == index) return from.word(3 + 2 * i);
            from = try list(from.word(1));
            continue :next;
        }
    }
    pub fn text(self: List, index: usize) Oom![]const u8 {
        return @This().textOf(try self.at(index));
    }
    pub fn sub(self: List, index: usize) Oom!List {
        return list(try self.at(index));
    }
    const textOf = @import("cldr_dates.zig").text;
};

pub fn list(id: u16) Oom!List {
    var rest = try group(list_groups, id);
    for (0..id % 16) |_| {
        const head = std.mem.readInt(u16, rest[0..2], .little);
        rest = rest[2 * @as(usize, if (head & 0x8000 == 0) 1 + head else 2 + 2 * (head & 0x7fff)) ..];
    }
    return .{ .words = rest.ptr };
}

// ── Locales ─────────────────────────────────────────────────────────────────

pub const Calendar = enum(u8) {
    gregory,
    buddhist,
    chinese,
    coptic,
    dangi,
    ethiopic,
    ethioaa,
    hebrew,
    indian,
    islamic,
    @"islamic-civil",
    @"islamic-tbla",
    @"islamic-umalqura",
    iso8601,
    japanese,
    persian,
    roc,
};

/// The widths of names, in the order that the data has them.
pub const Width = enum(u8) { abbreviated, wide, narrow };

pub const Style = enum(u8) { long, short, narrow };

pub const Locale = struct {
    record: List,
    /// The BCP 47 tag of the data, which a requested locale resolves to.
    tag: []const u8,

    pub fn defaultCalendar(self: Locale) Oom!Calendar {
        return @fromBackingInt(@intCast(try self.record.at(0) & 0x1f));
    }
    /// The region's preferred hour letter in patterns: h, H, k or K.
    pub fn hourLetter(self: Locale) Oom!u8 {
        return "hHkK"[try self.record.at(0) >> 8 & 3];
    }
    /// The day's place in the locale's week, from 0.
    pub fn dayOfWeek(self: Locale, weekday: u8) Oom!u8 {
        return @intCast((weekday + 7 - (try self.record.at(0) >> 10 & 7)) % 7);
    }
    /// How far a day of the week is from the day that decides which year its week belongs to.
    pub fn daysToWeekYear(self: Locale, weekday: u8) Oom!i8 {
        const word = try self.record.at(0);
        return ([_]i8{ 6, 3, 2 })[word >> 13 & 3] - @as(i8, @intCast(try self.dayOfWeek(weekday)));
    }
    /// Whether a 12-hour clock names the part of the day where others have AM or PM.
    pub fn flexibleHours(self: Locale) Oom!bool {
        return try self.record.at(0) & 0x8000 != 0;
    }
    /// Whether time styles are written as their fields would be, not with the pattern of the style.
    pub fn timeStylesByFields(self: Locale) Oom!bool {
        return try self.record.at(0) & 0x20 != 0;
    }
    /// Whether time styles are written as their fields would be where their pattern has another clock than the region.
    pub fn fitsTimeStyles(self: Locale) Oom!bool {
        return try self.record.at(13 + std.enums.values(Calendar).len) != 0;
    }
    pub fn isRightToLeft(self: Locale) Oom!bool {
        return try self.record.at(0) & 0x40 != 0;
    }
    pub fn calendar(self: Locale, which: Calendar) Oom!CalendarNames {
        return .{ .groups = try self.record.sub(9 + @as(usize, @backingInt(which))) };
    }
    /// The locale's region, or the one that is most likely for it.
    pub fn region(self: Locale) Oom![]const u8 {
        return self.record.text(9 + std.enums.values(Calendar).len);
    }
    pub fn zoneNames(self: Locale) Oom!ZoneNames {
        return .{ .block = try self.record.at(1) };
    }
    /// The display name of a pattern field, in the order of `intl_dates.Field`.
    pub fn fieldName(self: Locale, field: usize) Oom![]const u8 {
        return (try self.record.sub(8)).text(field);
    }
    /// How the hours of the day are named (an index for `CalendarNames.dayPeriod`, 0xff for none), or null for a language without such names.
    pub fn dayPeriods(self: Locale) Oom!?List {
        const id = try self.record.at(2);
        return if (id == 0) null else try list(id);
    }
    pub const Symbols = struct {
        decimal: []const u8,
        group: []const u8,
        minus: []const u8,
        pattern: []const u8,
        time_separator: []const u8,

        /// The digits of the last group before the decimal separator and of those before it, as in "#,##,##0.###".
        pub fn groupSizes(self: Symbols) [2]usize {
            const whole = self.pattern[0 .. std.mem.indexOfScalar(u8, self.pattern, '.') orelse self.pattern.len];
            const last = std.mem.lastIndexOfScalar(u8, whole, ',') orelse return .{ 0, 0 };
            const primary = std.mem.count(u8, whole[last..], "#") + std.mem.count(u8, whole[last..], "0");
            const before = std.mem.lastIndexOfScalar(u8, whole[0..last], ',') orelse return .{ primary, primary };
            return .{ primary, last - before - 1 };
        }
    };
    pub fn symbols(self: Locale, numbering_system: []const u8) Oom!Symbols {
        const all = try self.record.sub(3);
        var row: usize = 2;
        var i: usize = 2;
        const n = try all.len();
        while (i < n) : (i += 6) if (std.mem.eql(u8, try all.text(i), numbering_system)) {
            row = i;
        };
        return .{
            .decimal = try all.text(row + 1),
            .group = try all.text(row + 2),
            .minus = try all.text(row + 3),
            .pattern = try all.text(row + 4),
            .time_separator = try all.text(row + 5),
        };
    }
    pub fn defaultNumberingSystem(self: Locale) Oom![]const u8 {
        return (try self.record.sub(3)).text(0);
    }
    pub fn minimumGroupingDigits(self: Locale) Oom!u8 {
        return (try (try self.record.sub(3)).text(1))[0] - '0';
    }

    pub const ListKind = enum(u8) { conjunction, disjunction, unit };
    pub const ListPart = enum(u8) { start, middle, end, pair };
    pub fn listPattern(self: Locale, kind: ListKind, style: Style, part: ListPart) Oom![]const u8 {
        const row = @as(usize, @backingInt(kind)) * 3 + @backingInt(style);
        return (try self.record.sub(4)).text(row * 4 + @backingInt(part));
    }

    pub const RelativeUnit = enum(u8) { second, minute, hour, day, week, month, quarter, year };
    pub const Plural = enum(u8) { zero, one, two, few, many, other };
    fn relative(self: Locale, unit: RelativeUnit, style: Style, what: u16) Oom!?[]const u8 {
        const items = try (try self.record.sub(5 + @as(usize, @backingInt(style)))).sub(@backingInt(unit));
        var i: usize = 0;
        const n = try items.len();
        while (i < n) : (i += 2) if (try items.at(i) == what) return try items.text(i + 1);
        return null;
    }
    /// The word for `offset` (-2 to 2) units from now, such as "yesterday".
    pub fn relativeName(self: Locale, unit: RelativeUnit, style: Style, offset: i8) Oom!?[]const u8 {
        return self.relative(unit, style, @intCast(offset + 2));
    }
    /// The pattern of a number of units in the past or future, such as "in {0} days".
    pub fn relativePattern(self: Locale, unit: RelativeUnit, style: Style, past: bool, plural: Plural) Oom![]const u8 {
        const base: u16 = if (past) 16 else 8;
        return try self.relative(unit, style, base + @backingInt(plural)) orelse
            try self.relative(unit, style, base + @backingInt(Plural.other)) orelse "{0}";
    }

    pub const DurationUnit = enum { year, month, week, day, hour, minute, second, millisecond, microsecond, nanosecond };
    /// The pattern of a number of units, such as "{0} days".
    pub fn unitPattern(self: Locale, unit: DurationUnit, style: Style, plural: Plural) Oom![]const u8 {
        const widths = 10 + std.enums.values(Calendar).len;
        const items = try (try self.record.sub(widths + @backingInt(style))).sub(@backingInt(unit));
        var pattern: []const u8 = "{0}";
        for (0..try items.len() / 2) |i| {
            const of: Plural = @fromBackingInt(@intCast(try items.at(2 * i)));
            if (of == plural) return items.text(2 * i + 1);
            if (of == .other) pattern = try items.text(2 * i + 1);
        }
        return pattern;
    }
};

pub const CalendarNames = struct {
    groups: List,

    fn patterns(self: CalendarNames, index: usize) Oom!List {
        return (try self.groups.sub(0)).sub(index);
    }
    /// The four time styles, the four date styles and a default glue; then the glue between date and time by date style.
    pub fn stylePattern(self: CalendarNames, index: usize) Oom![]const u8 {
        return (try self.patterns(0)).text(index);
    }
    pub fn appendPattern(self: CalendarNames, field: usize) Oom![]const u8 {
        return (try self.patterns(1)).text(field);
    }
    /// (skeleton, pattern) pairs; the skeleton is empty where the pattern itself supplies it.
    pub fn available(self: CalendarNames) Oom!List {
        return self.patterns(2);
    }
    /// For each skeleton: its text, a count, and as many pairs of a letter and a pattern.
    pub fn intervals(self: CalendarNames) Oom!List {
        return self.patterns(3);
    }
    pub fn intervalFallback(self: CalendarNames) Oom![]const u8 {
        return (try self.groups.sub(0)).text(4);
    }
    fn name(self: CalendarNames, which: usize, set: usize, index: usize) Oom![]const u8 {
        const names = try (try self.groups.sub(which)).sub(set);
        return if (index < try names.len()) names.text(index) else "";
    }
    pub fn era(self: CalendarNames, width: Width, index: usize) Oom![]const u8 {
        return self.name(1, @backingInt(width), index);
    }
    pub fn month(self: CalendarNames, standalone: bool, width: Width, index: usize) Oom![]const u8 {
        return self.name(2, @as(usize, @intFromBool(standalone)) * 3 + @backingInt(width), index);
    }
    pub fn weekday(self: CalendarNames, standalone: bool, width: Width, index: usize) Oom![]const u8 {
        return self.name(3, @as(usize, @intFromBool(standalone)) * 3 + @backingInt(width), index);
    }
    pub fn amPm(self: CalendarNames, width: Width, pm: bool) Oom![]const u8 {
        return self.name(4, @backingInt(width), @intFromBool(pm));
    }
    pub const midnight = 0;
    pub const noon = 1;
    pub fn dayPeriod(self: CalendarNames, width: Width, index: usize) Oom![]const u8 {
        return self.name(4, 3 + @as(usize, @backingInt(width)), index);
    }
    /// The pattern of a leap month's name, or of its number when `width` is null.
    pub fn leapMonth(self: CalendarNames, standalone: bool, width: ?Width) Oom![]const u8 {
        return self.name(5, 0, if (width) |w| @as(usize, @intFromBool(standalone)) * 3 + @backingInt(w) else 6);
    }
    pub fn cyclicYear(self: CalendarNames, index: usize) Oom![]const u8 {
        return self.name(5, 1, index);
    }
    /// The names of days 1-31; or five patterns by plural category; or nothing.
    pub fn daysOfMonth(self: CalendarNames) Oom!List {
        return (try self.groups.sub(5)).sub(2);
    }
};

fn localeAt(index: usize) Oom!Locale {
    return .{ .tag = try text(locale_index.at(u16, 2 * index)), .record = try list(locale_index.at(u16, 2 * index + 1)) };
}

fn exactLocale(tag: []const u8) Oom!?Locale {
    var lo: usize = 0;
    var hi: usize = locale_index.count;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        switch (std.mem.order(u8, try text(locale_index.at(u16, 2 * mid)), tag)) {
            .lt => lo = mid + 1,
            .gt => hi = mid,
            .eq => return try localeAt(mid),
        }
    }
    return null;
}

/// The data for a canonical BCP 47 tag, dropping subtags from its end until there is some.
pub fn locale(tag: []const u8) Oom!?Locale {
    var end = std.mem.indexOf(u8, tag, "-u-") orelse tag.len;
    while (true) {
        if (try exactLocale(tag[0..end])) |found| return found;
        end = std.mem.lastIndexOfScalar(u8, tag[0..end], '-') orelse return null;
    }
}

/// The locale of a canonical tag among the fewer that collation has.
pub fn collationLocale(tag: []const u8) Oom!?Locale {
    var found = try locale(tag);
    while (found) |candidate| {
        if (try candidate.record.at(0) & 0x80 != 0) break;
        found = if (std.mem.lastIndexOfScalar(u8, candidate.tag, '-')) |end| try locale(candidate.tag[0..end]) else null;
    }
    return found;
}

pub const Direction = enum(u8) { neutral, left_to_right, right_to_left };

/// The direction that a character has by itself; that of digits and signs is mostly neutral.
pub fn directionOf(char: u21) Direction {
    var direction: Direction = .neutral;
    var at: u32 = 0;
    var i: usize = 0;
    while (i < strong_directions.count) {
        const step = readVarint(blob[strong_directions.offset..][0..strong_directions.count], &i);
        at += step / 3;
        if (at > char) break;
        direction = @fromBackingInt(@intCast(step % 3));
    }
    return direction;
}

fn readVarint(bytes: []const u8, index: *usize) u32 {
    var out: u32 = 0;
    var shift: u5 = 0;
    while (true) : (shift += 7) {
        const byte = bytes[index.*];
        index.* += 1;
        out |= @as(u32, byte & 0x7f) << shift;
        if (byte & 0x80 == 0) return out;
    }
}

// ── Time zones ──────────────────────────────────────────────────────────────

pub const no_region = 0xffff;

pub const Zone = struct {
    index: u16,

    fn field(self: Zone, which: usize) u16 {
        return zone_rows.at(u16, 4 * @as(usize, self.index) + which);
    }
    /// The identifier that CLDR's names go by, which can be an older one than ECMAScript's.
    pub fn id(self: Zone) Oom![]const u8 {
        return text(self.field(0));
    }
    /// The identifier that iana_offsets knows the zone by.
    pub fn offsetsName(self: Zone) Oom!?[]const u8 {
        const own = try self.id();
        if (iana_offsets.at(own, 0) != null) return own;
        var other: ?ZoneId = .{ .index = 0 };
        while (other) |candidate| : (other = candidate.next()) {
            const name = if (candidate.zone().index == self.index) try candidate.text() else continue;
            if (iana_offsets.at(name, 0) != null) return name;
        }
        return null;
    }
    pub fn region(self: Zone) u16 {
        return self.field(1);
    }
    /// Whether the region's name alone tells which zone is meant.
    pub fn isPrimary(self: Zone) bool {
        return self.field(2) != 0;
    }
    pub fn metazone(self: Zone, epoch_ms: i64) ?u16 {
        const minute = @divFloor(epoch_ms, 60_000);
        const last_minute = 4_223_371_679; // of the year 9999, after which ICU knows no metazones
        if (minute >= last_minute) return null;
        const end = (Zone{ .index = self.index + 1 }).field(3);
        for (self.field(3)..end) |i| {
            const until = zone_history.at(i32, 3 * i + 2);
            if (minute >= zone_history.at(i32, 3 * i + 1) and (minute < until or until == std.math.maxInt(i32)))
                return @intCast(zone_history.at(i32, 3 * i));
        }
        return null;
    }
};

/// An identifier that Intl and Temporal accept for a zone.
pub const ZoneId = struct {
    index: usize,

    pub fn text(self: ZoneId) Oom![]const u8 {
        return textOf(zone_ids.at(u16, 2 * self.index));
    }
    pub fn zone(self: ZoneId) Zone {
        return .{ .index = zone_ids.at(u16, 2 * self.index + 1) & 0x7fff };
    }
    /// Whether Intl.supportedValuesOf has it.
    pub fn isListed(self: ZoneId) bool {
        return zone_ids.at(u16, 2 * self.index + 1) & 0x8000 != 0;
    }
    pub fn next(self: ZoneId) ?ZoneId {
        return if (self.index + 1 < zone_ids.count) .{ .index = self.index + 1 } else null;
    }
    const textOf = @import("cldr_dates.zig").text;
};

/// The identifier that `name` is, whatever its case.
pub fn zoneId(name: []const u8) Oom!?ZoneId {
    var lo: usize = 0;
    var hi: usize = zone_ids.count;
    while (lo < hi) {
        const mid: ZoneId = .{ .index = lo + (hi - lo) / 2 };
        switch (std.ascii.orderIgnoreCase(try mid.text(), name)) {
            .lt => lo = mid.index + 1,
            .gt => hi = mid.index,
            .eq => return mid,
        }
    }
    return null;
}

pub fn zone(id: []const u8) Oom!?Zone {
    return if (try zoneId(id)) |found| found.zone() else null;
}

pub fn regionCode(region: u16) Oom![]const u8 {
    return text(zone_regions.at(u16, region));
}

/// The number of a two-letter region that has a time zone, or `no_region`.
pub fn regionIndex(code: []const u8) Oom!u16 {
    for (0..zone_regions.count) |i| if (std.mem.eql(u8, try text(zone_regions.at(u16, i)), code)) return @intCast(i);
    return no_region;
}

/// The zone that a metazone takes its offset from, as seen from a region.
pub fn goldenZone(metazone: u16, region: u16) ?Zone {
    var found: ?Zone = null;
    for (0..zone_golden.count) |i| {
        if (zone_golden.at(u16, 3 * i) != metazone) continue;
        const of = zone_golden.at(u16, 3 * i + 1);
        if (of == region or (of == no_region and found == null)) found = .{ .index = zone_golden.at(u16, 3 * i + 2) };
        if (of == region) break;
    }
    return found;
}

pub const ZoneNames = struct {
    block: u16,

    pub const Kind = enum(u8) { long_generic, long_standard, long_daylight, short_generic, short_standard, short_daylight };
    pub const Format = enum(u8) { gmt, hour, region, fallback };

    pub fn format(self: ZoneNames, which: Format) Oom![]const u8 {
        return (try self.get(@backingInt(which))).?;
    }
    pub fn city(self: ZoneNames, of: Zone) Oom!?[]const u8 {
        return self.get(0x100 + @as(u32, of.index));
    }
    pub fn regionName(self: ZoneNames, region: u16) Oom!?[]const u8 {
        return self.get(0x400 + @as(u32, region));
    }
    pub fn zoneName(self: ZoneNames, of: Zone, kind: Kind) Oom!?[]const u8 {
        return self.get(0x1000 + 8 * @as(u32, of.index) + @backingInt(kind));
    }
    pub fn metazoneName(self: ZoneNames, metazone: u16, kind: Kind) Oom!?[]const u8 {
        return self.get(0x2000 + 8 * @as(u32, metazone) + @backingInt(kind));
    }

    /// A block has a count, the increasing keys as variable-length differences, and their texts.
    fn get(self: ZoneNames, key: u32) Oom!?[]const u8 {
        var block = self.block;
        while (block != 0xffff) : (block = zone_text_parents.at(u16, block)) {
            const offset = zone_text_offsets.at(u32, block);
            var rest: []const u8 = (try page(offset / page_size))[offset % page_size ..];
            const count = std.mem.readInt(u16, rest[0..2], .little);
            var texts_at: usize = 2;
            var current: u32 = 0;
            var found: ?usize = null;
            for (0..count) |i| {
                current += readVarint(rest, &texts_at);
                if (current == key) found = i;
            }
            rest = rest[texts_at..];
            const index = found orelse continue;
            for (0..index) |_| rest = rest[std.mem.indexOfScalar(u8, rest, 0).? + 1 ..];
            const name = rest[0..std.mem.indexOfScalar(u8, rest, 0).?];
            // CLDR's mark for a name that a locale does without
            return if (std.mem.eql(u8, name, "∅∅∅")) null else name;
        }
        return null;
    }
};

test "cldr_dates locale and calendar data" {
    const eql = std.testing.expectEqualStrings;
    const german = (try locale("de-LU-u-nu-latn")).?;
    try eql("de-LU", german.tag);
    try eql("Mittwoch", try (try german.calendar(.gregory)).weekday(false, .wide, 3));
    try eql("Sept.", try (try german.calendar(.gregory)).month(false, .abbreviated, 8));
    try eql("{1} 'um' {0}", try (try german.calendar(.gregory)).stylePattern(9));
    try eql("vor {0} Tagen", try german.relativePattern(.day, .long, true, .other));
    try eql("gestern", (try german.relativeName(.day, .long, -1)).?);
    try std.testing.expect(try locale("xx") == null);
    try eql("de", (try collationLocale("de-LU")).?.tag);
    try std.testing.expect(!try german.isRightToLeft() and try (try locale("ckb")).?.isRightToLeft());
    try std.testing.expectEqual(Direction.right_to_left, directionOf('ש'));
    try std.testing.expectEqual(Direction.left_to_right, directionOf('я'));
    try std.testing.expectEqual(Direction.neutral, directionOf('1'));
    try eql("zh-Hant", (try locale("zh-Hant-US")).?.tag);
    const hebrew = try (try locale("en")).?.calendar(.hebrew);
    try eql("Adar II", try hebrew.month(false, .wide, 13));
}

test "cldr_dates zone data" {
    const eql = std.testing.expectEqualStrings;
    const kolkata = (try zone("Asia/Kolkata")).?;
    try eql("Asia/Calcutta", try kolkata.id());
    const spanish = try (try locale("es-MX")).?.zoneNames();
    try eql("Nueva York", (try spanish.city((try zone("US/Eastern")).?)).?);
    const pacific = (try zone("America/Los_Angeles")).?.metazone(0).?;
    try std.testing.expect((try zone("America/Los_Angeles")).?.metazone(-1) == null);
    try eql("America/Vancouver", try goldenZone(pacific, try regionIndex("CA")).?.id());
    try eql("Pacific Daylight Time", (try (try (try locale("en")).?.zoneNames()).metazoneName(pacific, .long_daylight)).?);
}
