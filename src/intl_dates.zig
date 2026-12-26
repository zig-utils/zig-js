//! Date formatting for Intl.DateTimeFormat and Date: choosing a locale's
//! pattern for a set of options, writing a date with it, date ranges, and time
//! zone names. The rules are ICU's (DateTimePatternGenerator, SimpleDateFormat,
//! DateIntervalFormat, TimeZoneFormat) as JavaScriptCore drives them, over the
//! data in cldr_dates.zig.
const std = @import("std");
pub const cldr = @import("cldr_dates.zig");
const calendars = @import("intl_calendars.zig");
pub const iana_offsets = @import("iana_offsets.zig");
const numbering_systems = @import("numbering_systems.zig");

const Allocator = std.mem.Allocator;
const Oom = Allocator.Error;
const Buffer = std.ArrayListUnmanaged(u8);

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

// ── Pattern letters ─────────────────────────────────────────────────────────

const Field = enum(u8) { era, year, quarter, month, week_of_year, week_of_month, weekday, day_of_year, weekday_in_month, day, period, hour, minute, second, fraction, zone };
const field_count = 16;

const narrow = -0x101;
const shorter = -0x102;
const short = -0x103;
const long = -0x104;
const numeric = 0x100;
const delta = 0x10;

/// What a run of a letter asks for, by its minimum length. Types that differ less make a better match.
const Letter = struct { letter: u8, field: Field, type: i16, min: u8 };
const letters = [_]Letter{
    .{ .letter = 'G', .field = .era, .type = short, .min = 1 },
    .{ .letter = 'G', .field = .era, .type = long, .min = 4 },
    .{ .letter = 'G', .field = .era, .type = narrow, .min = 5 },
    .{ .letter = 'y', .field = .year, .type = numeric, .min = 1 },
    .{ .letter = 'Y', .field = .year, .type = numeric + delta, .min = 1 },
    .{ .letter = 'r', .field = .year, .type = numeric + 3 * delta, .min = 1 },
    .{ .letter = 'U', .field = .year, .type = short, .min = 1 },
    .{ .letter = 'U', .field = .year, .type = long, .min = 4 },
    .{ .letter = 'U', .field = .year, .type = narrow, .min = 5 },
    .{ .letter = 'M', .field = .month, .type = numeric, .min = 1 },
    .{ .letter = 'M', .field = .month, .type = short, .min = 3 },
    .{ .letter = 'M', .field = .month, .type = long, .min = 4 },
    .{ .letter = 'M', .field = .month, .type = narrow, .min = 5 },
    .{ .letter = 'L', .field = .month, .type = numeric + delta, .min = 1 },
    .{ .letter = 'L', .field = .month, .type = short - delta, .min = 3 },
    .{ .letter = 'L', .field = .month, .type = long - delta, .min = 4 },
    .{ .letter = 'L', .field = .month, .type = narrow - delta, .min = 5 },
    .{ .letter = 'E', .field = .weekday, .type = short, .min = 1 },
    .{ .letter = 'E', .field = .weekday, .type = long, .min = 4 },
    .{ .letter = 'E', .field = .weekday, .type = narrow, .min = 5 },
    .{ .letter = 'E', .field = .weekday, .type = shorter, .min = 6 },
    .{ .letter = 'c', .field = .weekday, .type = numeric + 2 * delta, .min = 1 },
    .{ .letter = 'c', .field = .weekday, .type = short - 2 * delta, .min = 3 },
    .{ .letter = 'c', .field = .weekday, .type = long - 2 * delta, .min = 4 },
    .{ .letter = 'c', .field = .weekday, .type = narrow - 2 * delta, .min = 5 },
    .{ .letter = 'c', .field = .weekday, .type = shorter - 2 * delta, .min = 6 },
    .{ .letter = 'e', .field = .weekday, .type = numeric + delta, .min = 1 },
    .{ .letter = 'e', .field = .weekday, .type = short - delta, .min = 3 },
    .{ .letter = 'e', .field = .weekday, .type = long - delta, .min = 4 },
    .{ .letter = 'e', .field = .weekday, .type = narrow - delta, .min = 5 },
    .{ .letter = 'e', .field = .weekday, .type = shorter - delta, .min = 6 },
    .{ .letter = 'd', .field = .day, .type = numeric, .min = 1 },
    .{ .letter = 'd', .field = .day, .type = short, .min = 3 },
    .{ .letter = 'a', .field = .period, .type = short, .min = 1 },
    .{ .letter = 'a', .field = .period, .type = long, .min = 4 },
    .{ .letter = 'a', .field = .period, .type = narrow, .min = 5 },
    .{ .letter = 'B', .field = .period, .type = short - 3 * delta, .min = 1 },
    .{ .letter = 'B', .field = .period, .type = long - 3 * delta, .min = 4 },
    .{ .letter = 'B', .field = .period, .type = narrow - 3 * delta, .min = 5 },
    .{ .letter = 'H', .field = .hour, .type = numeric + 10 * delta, .min = 1 },
    .{ .letter = 'k', .field = .hour, .type = numeric + 11 * delta, .min = 1 },
    .{ .letter = 'h', .field = .hour, .type = numeric, .min = 1 },
    .{ .letter = 'K', .field = .hour, .type = numeric + delta, .min = 1 },
    .{ .letter = 'm', .field = .minute, .type = numeric, .min = 1 },
    .{ .letter = 's', .field = .second, .type = numeric, .min = 1 },
    .{ .letter = 'S', .field = .fraction, .type = numeric, .min = 1 },
    .{ .letter = 'v', .field = .zone, .type = short - 2 * delta, .min = 1 },
    .{ .letter = 'v', .field = .zone, .type = long - 2 * delta, .min = 4 },
    .{ .letter = 'z', .field = .zone, .type = short, .min = 1 },
    .{ .letter = 'z', .field = .zone, .type = long, .min = 4 },
    .{ .letter = 'Z', .field = .zone, .type = narrow - delta, .min = 1 },
    .{ .letter = 'O', .field = .zone, .type = short - delta, .min = 1 },
    .{ .letter = 'O', .field = .zone, .type = long - delta, .min = 4 },
};

fn letterOf(letter: u8, len: usize) ?*const Letter {
    var found: ?*const Letter = null;
    for (&letters) |*row| {
        if (row.letter == letter and (found == null or row.min <= len)) found = row;
    }
    return found;
}

/// Splits a pattern into runs of one letter and the literal text between them, quotes included.
const Pieces = struct {
    pattern: []const u8,
    index: usize = 0,

    const Piece = struct {
        text: []const u8,
        is_field: bool,

        fn letter(self: Piece) u8 {
            return self.text[0];
        }
    };

    fn next(self: *Pieces) ?Piece {
        const start = self.index;
        if (start == self.pattern.len) return null;
        if (std.ascii.isAlphabetic(self.pattern[start])) {
            while (self.index < self.pattern.len and self.pattern[self.index] == self.pattern[start]) self.index += 1;
            return .{ .text = self.pattern[start..self.index], .is_field = true };
        }
        var quoted = false;
        while (self.index < self.pattern.len) : (self.index += 1) {
            const c = self.pattern[self.index];
            if (c == '\'') quoted = !quoted else if (!quoted and std.ascii.isAlphabetic(c)) break;
        }
        return .{ .text = self.pattern[start..self.index], .is_field = false };
    }

    fn nextField(self: *Pieces) ?Piece {
        while (self.next()) |piece| if (piece.is_field) return piece;
        return null;
    }

    fn has(pattern: []const u8, letter: u8) bool {
        var pieces: Pieces = .{ .pattern = pattern };
        while (pieces.nextField()) |piece| if (piece.letter() == letter) return true;
        return false;
    }
};

/// What ICU's pattern generator reads of a pattern: its first 50 tokens, which are runs of one letter,
/// also in quotes, and other single characters.
fn readable(pattern: []const u8) []const u8 {
    var tokens: usize = 0;
    for (pattern, 0..) |c, i| {
        const continues = if (std.ascii.isAlphabetic(c)) i != 0 and pattern[i - 1] == c else c & 0xc0 == 0x80;
        if (continues) continue;
        if (tokens == 50) return pattern[0..i];
        tokens += 1;
    }
    return pattern;
}

const Skeleton = struct {
    letter: [field_count]u8 = @splat(0),
    len: [field_count]u8 = @splat(0),
    type: [field_count]i16 = @splat(0),
    /// A 12-hour clock without a day period was given one.
    added_period: bool = false,

    fn parse(pattern: []const u8) Skeleton {
        var self: Skeleton = .{};
        var pieces: Pieces = .{ .pattern = readable(pattern) };
        while (pieces.nextField()) |piece| self.set(piece.letter(), piece.text.len);
        const at = @backingInt(Field.period);
        // A fraction of a second needs the seconds that it belongs to.
        if (self.has(.minute) and self.has(.fraction) and !self.has(.second)) self.set('s', 1);
        switch (self.letter[@backingInt(Field.hour)]) {
            0 => {},
            'h', 'K' => if (self.len[at] == 0) {
                self.set('a', 1);
                self.added_period = true;
            },
            else => {
                self.letter[at] = 0;
                self.len[at] = 0;
                self.type[at] = 0;
            },
        }
        return self;
    }

    fn set(self: *Skeleton, letter: u8, len: usize) void {
        const row = letterOf(letter, len) orelse return;
        const at = @backingInt(row.field);
        self.letter[at] = letter;
        self.len[at] = @intCast(len);
        self.type[at] = row.type + if (row.type > 0) @as(i16, @intCast(len)) else 0;
    }

    fn has(self: *const Skeleton, field: Field) bool {
        return self.len[@backingInt(field)] != 0;
    }

    fn mask(self: *const Skeleton) u16 {
        var bits: u16 = 0;
        for (self.type, 0..) |t, i| if (t != 0) {
            bits |= @as(u16, 1) << @intCast(i);
        };
        return bits;
    }

    /// The letters in field order, without a day period that `parse` added.
    fn write(self: *const Skeleton, allocator: Allocator, out: *Buffer) Oom!void {
        for (self.letter, self.len, 0..) |letter, len, i| {
            if (i == @backingInt(Field.period) and self.added_period) continue;
            try out.appendNTimes(allocator, letter, len);
        }
    }
};

// ── Choosing a pattern ──────────────────────────────────────────────────────

/// A calendar's patterns in one locale, for one numbering system.
pub const Patterns = struct {
    allocator: Allocator,
    locale: cldr.Locale,
    names: cldr.CalendarNames,
    numbering_system: []const u8,
    /// The locale's hour letter, or the one of an `hc` extension.
    hour: u8,
    /// Leaves out the patterns of the styles: ICU's createInstanceNoStdPat.
    without_styles: bool = false,
    /// Writes hours as wide as asked for, not as the known pattern has them: ICU's UDATPG_MATCH_HOUR_FIELD_LENGTH.
    exact_hours: bool = true,

    const Match = struct { pattern: []const u8, specified: ?Skeleton, missing: u16, extra: u16 };

    /// DateTimePatternGenerator::getBestRaw: the nearest known pattern for the fields in `include`.
    fn bestRaw(self: Patterns, wanted: *const Skeleton, include: u16) Oom!Match {
        const known = try self.names.available();
        const n = try known.len();
        var best_distance: i32 = std.math.maxInt(i32);
        var found: Match = .{ .pattern = "", .specified = null, .missing = 0, .extra = 0 };
        var i: usize = 0;
        while (i < n) : (i += 2) {
            const key = try known.text(i);
            const pattern = try known.text(i + 1);
            if (self.without_styles and key.len == 0 and pattern.len > 1) continue;
            const trial: Skeleton = .parse(if (key.len != 0) key else pattern);
            var distance: i32 = 0;
            var missing: u16 = 0;
            var extra: u16 = 0;
            for (0..field_count) |f| {
                const bit = @as(u16, 1) << @intCast(f);
                const mine = if (include & bit != 0) wanted.type[f] else 0;
                const theirs = trial.type[f];
                if (mine == theirs) continue;
                if (mine == 0) {
                    distance += 0x10000;
                    extra |= bit;
                } else if (theirs == 0) {
                    distance += 0x1000;
                    missing |= bit;
                } else distance += @intCast(@abs(mine - theirs));
            }
            if (distance < best_distance or (distance == best_distance and found.missing < missing)) {
                best_distance = distance;
                found = .{ .pattern = pattern, .specified = if (key.len != 0) trial else null, .missing = missing, .extra = extra };
                if (distance == 0) break;
            }
        }
        return found;
    }

    /// DateTimePatternGenerator::adjustFieldTypes: gives a found pattern the widths that were asked for.
    fn adjust(self: Patterns, pattern: []const u8, specified: ?Skeleton, wanted: *const Skeleton, fix_fraction: bool) Oom![]const u8 {
        var out: Buffer = .empty;
        var pieces: Pieces = .{ .pattern = readable(pattern) };
        while (pieces.next()) |piece| {
            const row = (if (piece.is_field) letterOf(piece.letter(), piece.text.len) else null) orelse {
                try out.appendSlice(self.allocator, piece.text);
                continue;
            };
            const at = @backingInt(row.field);
            if (fix_fraction and row.field == .second) {
                try out.appendSlice(self.allocator, piece.text);
                try out.appendSlice(self.allocator, (try self.locale.symbols(self.numbering_system)).decimal);
                try out.appendNTimes(self.allocator, 'S', wanted.len[@backingInt(Field.fraction)]);
                continue;
            }
            if (wanted.type[at] == 0) {
                try out.appendSlice(self.allocator, piece.text);
                continue;
            }
            const asked = wanted.letter[at];
            const asked_len = if (asked == 'E') @max(wanted.len[at], 3) else wanted.len[at];
            var len: usize = asked_len;
            if (row.field == .minute or row.field == .second or (row.field == .hour and !self.exact_hours)) {
                len = piece.text.len;
            } else if (specified) |skeleton| if (asked != 'c' and asked != 'e') {
                if (skeleton.len[at] == asked_len or (row.type > 0) != (wanted.type[at] > 0)) len = piece.text.len;
            };
            var letter = switch (row.field) {
                .hour, .month, .weekday => piece.letter(),
                .year => if (asked == 'Y') asked else piece.letter(),
                else => asked,
            };
            if (letter == 'E' and len < 3) letter = 'e';
            if (row.field == .hour) {
                if (asked == self.hour) {
                    letter = self.hour;
                } else if (hourPeer(asked) == self.hour) {
                    letter = self.hour;
                }
            }
            try out.appendNTimes(self.allocator, letter, len);
        }
        return out.items;
    }

    /// DateTimePatternGenerator::getBestAppending: joins several patterns when none has all the fields.
    fn appending(self: Patterns, wanted: *const Skeleton, fields: u16) Oom![]const u8 {
        if (fields == 0) return "";
        var match = try self.bestRaw(wanted, fields);
        var result = try self.adjust(match.pattern, match.specified, wanted, false);
        var last_missing: u16 = 0;
        const fraction = @as(u16, 1) << @backingInt(Field.fraction);
        const second = @as(u16, 1) << @backingInt(Field.second);
        while (match.missing != 0 and match.missing != last_missing) {
            if (match.missing & (second | fraction) == fraction and fields & second != 0) {
                result = try self.adjust(result, match.specified, wanted, true);
                match.missing &= ~fraction;
                continue;
            }
            const before = match.missing;
            match = try self.bestRaw(wanted, before);
            const addition = try self.adjust(match.pattern, match.specified, wanted, false);
            const found = before & ~match.missing;
            const top: usize = if (found == 0) 0 else 15 - @as(usize, @clz(found));
            var append = try self.names.appendPattern(top);
            if (append.len == 0) append = "{0} \u{251c}{2}: {1}\u{2524}";
            var name = try self.locale.fieldName(top);
            if (name.len == 0) name = try std.fmt.allocPrint(self.allocator, "F{d}", .{top});
            result = try fill(self.allocator, append, &.{ result, addition, try std.fmt.allocPrint(self.allocator, "'{s}'", .{name}) });
            last_missing = match.missing;
        }
        return result;
    }

    /// DateTimePatternGenerator::getBestPattern.
    fn forSkeleton(self: Patterns, skeleton: []const u8) Oom![]const u8 {
        var wanted: Skeleton = .parse(skeleton);
        if (wanted.added_period and try self.locale.flexibleHours()) {
            wanted.set('B', 1);
            wanted.added_period = false;
        }
        const all = wanted.mask();
        const match = try self.bestRaw(&wanted, 0xffff);
        if (match.missing == 0 and match.extra == 0) return self.adjust(match.pattern, match.specified, &wanted, false);
        const date_fields = (@as(u16, 1) << @backingInt(Field.period)) - 1;
        const date = try self.appending(&wanted, all & date_fields);
        const time = try self.appending(&wanted, all & ~date_fields);
        if (date.len == 0) return time;
        if (time.len == 0) return date;
        const month_len = wanted.len[@backingInt(Field.month)];
        const style: usize = if (month_len == 4) (if (wanted.has(.weekday)) 0 else 1) else if (month_len == 3) 2 else 3;
        return fill(self.allocator, try self.names.stylePattern(9 + style), &.{ time, date });
    }

    fn timeStyle(self: Patterns, time: usize) Oom![]const u8 {
        if (!try self.locale.timeStylesByFields()) {
            const pattern = try self.names.stylePattern(time);
            if (!try self.locale.fitsTimeStyles() or isTwelveHour(patternHour(pattern).?) == isTwelveHour(try self.locale.hourLetter())) return pattern;
        }
        var patterns = self;
        patterns.without_styles = true;
        const skeletons = [_][]const u8{ "jmmsszzzz", "jmmssz", "jmmss", "jmm" };
        return patterns.forSkeleton(try withLocaleHour(self.allocator, skeletons[time], self.hour));
    }

    fn forStyles(self: Patterns, date: ?usize, time: ?usize) Oom![]const u8 {
        const date_pattern = if (date) |d| try self.names.stylePattern(4 + d) else return self.timeStyle(time.?);
        const time_pattern = if (time) |t| try self.timeStyle(t) else return date_pattern;
        return fill(self.allocator, try self.names.stylePattern(9 + date.?), &.{ time_pattern, date_pattern });
    }
};

/// The other letter of the same 12- or 24-hour clock.
fn hourPeer(letter: u8) u8 {
    return switch (letter) {
        'h' => 'K',
        'K' => 'h',
        'H' => 'k',
        else => 'H',
    };
}

/// ICU's SimpleFormatter: replaces {0}, {1}… in a pattern whose quotes mostly belong to the result.
fn fill(allocator: Allocator, pattern: []const u8, items: []const []const u8) Oom![]const u8 {
    var out: Buffer = .empty;
    var i: usize = 0;
    var quoted = false;
    while (i < pattern.len) : (i += 1) {
        const c = pattern[i];
        const after = if (i + 1 < pattern.len) pattern[i + 1] else 0;
        if (c == '\'') {
            if (after == '\'') {
                i += 1;
            } else if (quoted) {
                quoted = false;
                continue;
            } else if (after == '{' or after == '}') {
                quoted = true;
                continue;
            }
        } else if (c == '{' and !quoted and std.ascii.isDigit(after)) {
            const index = after - '0';
            if (index < items.len) try out.appendSlice(allocator, items[index]);
            i += 2;
            continue;
        }
        try out.append(allocator, c);
    }
    return out.items;
}

// ── Options ─────────────────────────────────────────────────────────────────

/// Intl.DateTimeFormat's options, by their ECMA-402 values; "" is undefined.
pub const Options = struct {
    weekday: []const u8 = "",
    era: []const u8 = "",
    year: []const u8 = "",
    month: []const u8 = "",
    day: []const u8 = "",
    day_period: []const u8 = "",
    hour: []const u8 = "",
    minute: []const u8 = "",
    second: []const u8 = "",
    fraction_digits: u8 = 0,
    time_zone_name: []const u8 = "",
    date_style: []const u8 = "",
    time_style: []const u8 = "",
    hour12: ?bool = null,
    hour_cycle: []const u8 = "",
};

pub fn hourLetter(hour_cycle: []const u8) ?u8 {
    const all = [_]struct { []const u8, u8 }{ .{ "h11", 'K' }, .{ "h12", 'h' }, .{ "h23", 'H' }, .{ "h24", 'k' } };
    for (all) |pair| if (eql(pair[0], hour_cycle)) return pair[1];
    return null;
}

fn isTwelveHour(letter: u8) bool {
    return letter == 'h' or letter == 'K';
}

fn writeWidth(allocator: Allocator, out: *Buffer, letter: u8, option: []const u8) Oom!void {
    if (option.len == 0) return;
    const widths = [_]struct { []const u8, usize }{ .{ "numeric", 1 }, .{ "2-digit", 2 }, .{ "short", 3 }, .{ "long", 4 }, .{ "narrow", 5 } };
    for (widths) |pair| if (eql(pair[0], option)) return out.appendNTimes(allocator, letter, pair[1]);
}

/// JavaScriptCore's buildSkeleton.
fn skeletonFor(allocator: Allocator, options: *const Options) Oom![]const u8 {
    var out: Buffer = .empty;
    try writeWidth(allocator, &out, 'E', options.weekday);
    try writeWidth(allocator, &out, 'G', options.era);
    try writeWidth(allocator, &out, 'y', options.year);
    try writeWidth(allocator, &out, 'M', options.month);
    try writeWidth(allocator, &out, 'd', options.day);
    const hour: u8 = if (options.hour12) |twelve|
        (if (twelve) 'h' else 'H')
    else if (hourLetter(options.hour_cycle)) |letter| (if (isTwelveHour(letter)) 'h' else 'H') else 'j';
    try writeWidth(allocator, &out, hour, options.hour);
    if (eql(options.day_period, "short")) try out.append(allocator, 'B') else try writeWidth(allocator, &out, 'B', options.day_period);
    try writeWidth(allocator, &out, 'm', options.minute);
    try writeWidth(allocator, &out, 's', options.second);
    try out.appendNTimes(allocator, 'S', options.fraction_digits);
    const zones = [_]struct { []const u8, []const u8 }{
        .{ "short", "z" },        .{ "long", "zzzz" },        .{ "shortOffset", "O" }, .{ "longOffset", "OOOO" },
        .{ "shortGeneric", "v" }, .{ "longGeneric", "vvvv" },
    };
    for (zones) |pair| if (eql(pair[0], options.time_zone_name)) try out.appendSlice(allocator, pair[1]);
    return out.items;
}

/// Replaces the `j` of a skeleton with the locale's own hour letter.
fn withLocaleHour(allocator: Allocator, skeleton: []const u8, hour: u8) Oom![]const u8 {
    const out = try allocator.dupe(u8, skeleton);
    std.mem.replaceScalar(u8, out, 'j', hour);
    return out;
}

fn styleIndex(option: []const u8) ?usize {
    for ([_][]const u8{ "full", "long", "medium", "short" }, 0..) |name, i| if (eql(name, option)) return i;
    return null;
}

/// The hour letter that a pattern uses, or null when it shows no hour.
pub fn patternHour(pattern: []const u8) ?u8 {
    var pieces: Pieces = .{ .pattern = pattern };
    while (pieces.nextField()) |piece| switch (piece.letter()) {
        'h', 'H', 'k', 'K' => |letter| return letter,
        else => {},
    };
    return null;
}

/// The pattern for `options`: DateTimeStyleFormat or BestFitFormatMatcher, then the hour cycle that was asked for.
pub fn choosePattern(self: Patterns, options: *const Options) Oom![]const u8 {
    const date = styleIndex(options.date_style);
    const time = styleIndex(options.time_style);
    const cycle = if (options.hour12 == null) hourLetter(options.hour_cycle) else null;
    var pattern: []const u8 = undefined;
    if (date != null or time != null) {
        pattern = try self.forStyles(date, time);
        const twelve = options.hour12 orelse if (cycle) |letter| isTwelveHour(letter) else null;
        if (twelve) |wanted| if (patternHour(pattern)) |letter| if (isTwelveHour(letter) != wanted) {
            // Exchanging the letter alone would keep or lack a day period, so another pattern is needed.
            var skeleton: Buffer = .empty;
            try Skeleton.parse(pattern).write(self.allocator, &skeleton);
            for (skeleton.items) |*c| switch (c.*) {
                'h', 'H' => c.* = if (wanted) 'h' else 'H',
                else => {},
            };
            pattern = try self.forSkeleton(skeleton.items);
        };
    } else {
        pattern = try self.forSkeleton(try withLocaleHour(self.allocator, try skeletonFor(self.allocator, options), self.hour));
    }
    return if (cycle) |letter| withHour(self.allocator, pattern, letter) else pattern;
}

/// `pattern` with its hours counted as `letter` does; a clock of 24 hours that replaces one of 12 has two digits.
fn withHour(allocator: Allocator, pattern: []const u8, letter: u8) Oom![]const u8 {
    var out: Buffer = .empty;
    var pieces: Pieces = .{ .pattern = pattern };
    while (pieces.next()) |piece| switch (piece.letter()) {
        'h', 'H', 'k', 'K' => |old| {
            const len = if (isTwelveHour(old) and !isTwelveHour(letter)) 2 else piece.text.len;
            try out.appendNTimes(allocator, letter, len);
        },
        else => try out.appendSlice(allocator, piece.text),
    };
    return out.items;
}

/// What a kind of Temporal value can show.
pub const Model = enum {
    date,
    time,
    date_time,
    year_month,
    month_day,
    instant,
    zoned_date_time,

    fn shows(self: Model, letter: u8) bool {
        return std.mem.indexOfScalar(u8, switch (self) {
            .date => "GyrUMLdEec",
            .time => "aBhHkKmsS",
            .date_time => "GyrUMLdEecaBhHkKmsS",
            .year_month => "GyrUML",
            .month_day => "MLd",
            .instant, .zoned_date_time => return true,
        }, letter) != null;
    }
};

/// The pattern for a Temporal value: `pattern` without the fields that the value lacks or, when
/// `options` asked for no field, its usual ones. Null when nothing is left.
pub fn temporalPattern(self: Patterns, pattern: []const u8, model: Model, options: *const Options, defaults: bool) Oom!?[]const u8 {
    if (model == .zoned_date_time) return pattern;
    if (defaults) {
        const usual = struct {
            fn field(shown: bool) []const u8 {
                return if (shown) "numeric" else "";
            }
        }.field;
        const has_time = model.shows('h');
        // As in JavaScriptCore, a formatter that shows no hours for a Date has forgotten which clock was asked for,
        // and an instant takes only the width of the hour from it.
        const hour = describe(pattern).hour;
        const knows_clock = hour.len != 0 and model != .instant;
        return try choosePattern(self, &.{
            .era = if (model.shows('G')) options.era else "",
            .year = usual(model.shows('y')),
            .month = usual(model.shows('M')),
            .day = usual(model.shows('d')),
            .hour = if (model == .instant and hour.len != 0) hour else usual(has_time),
            .minute = usual(has_time),
            .second = usual(has_time),
            .hour12 = if (knows_clock) options.hour12 else null,
            .hour_cycle = if (knows_clock) options.hour_cycle else "",
            .time_zone_name = if (model.shows('z')) options.time_zone_name else "",
        });
    }
    var whole: Buffer = .empty;
    try Skeleton.parse(pattern).write(self.allocator, &whole);
    var skeleton: Buffer = .empty;
    for (whole.items) |c| if (model.shows(c)) try skeleton.append(self.allocator, c);
    if (skeleton.items.len == whole.items.len) return pattern;
    if (skeleton.items.len == 0) return null;
    const found = try self.forSkeleton(skeleton.items);
    return if (patternHour(pattern)) |letter| try withHour(self.allocator, found, letter) else found;
}

/// What a pattern shows, as resolvedOptions reports it.
pub fn describe(pattern: []const u8) Options {
    var out: Options = .{};
    var pieces: Pieces = .{ .pattern = pattern };
    while (pieces.nextField()) |piece| {
        const n = piece.text.len;
        const number = if (n == 2) "2-digit" else "numeric";
        const name = switch (n) {
            1...3 => "short",
            4 => "long",
            else => "narrow",
        };
        switch (piece.letter()) {
            'G' => out.era = name,
            'y', 'Y' => out.year = number,
            'M', 'L' => out.month = if (n < 3) number else name,
            'E', 'e', 'c' => out.weekday = name,
            'd' => out.day = number,
            'B' => out.day_period = name,
            'h', 'H', 'k', 'K' => |letter| {
                out.hour = number;
                out.hour_cycle = switch (letter) {
                    'h' => "h12",
                    'H' => "h23",
                    'k' => "h24",
                    else => "h11",
                };
                out.hour12 = isTwelveHour(letter);
            },
            'm' => out.minute = number,
            's' => out.second = number,
            'S' => out.fraction_digits = @intCast(n),
            'z' => out.time_zone_name = if (n == 4) "long" else "short",
            'O' => out.time_zone_name = if (n == 4) "longOffset" else "shortOffset",
            'v' => out.time_zone_name = if (n == 4) "longGeneric" else "shortGeneric",
            else => {},
        }
    }
    return out;
}

// ── Writing dates ───────────────────────────────────────────────────────────

/// A date and time of day as its calendar and time zone have them.
pub const Date = struct {
    day: calendars.Day,
    /// From 0, Sunday.
    weekday: u8,
    hour: u8,
    minute: u8,
    second: u8,
    millisecond: u16,
    epoch_ms: i64,
    /// Seconds east of UTC.
    offset_s: i32,

    pub fn at(calendar: cldr.Calendar, epoch_ms: i64, offset_s: i32) Date {
        const local = epoch_ms + @as(i64, offset_s) * 1000;
        const epoch_day = @divFloor(local, 86_400_000);
        const time: u32 = @intCast(@mod(local, 86_400_000));
        return .{
            .day = calendars.of(calendar, epoch_day),
            .weekday = @intCast(@mod(epoch_day + 4, 7)),
            .hour = @intCast(time / 3_600_000),
            .minute = @intCast(time / 60_000 % 60),
            .second = @intCast(time / 1000 % 60),
            .millisecond = @intCast(time % 1000),
            .epoch_ms = epoch_ms,
            .offset_s = offset_s,
        };
    }
};

pub const Kind = enum(u8) { literal, era, year, month, day, weekday, day_period, hour, minute, second, fractional_second, time_zone_name, related_year, year_name, unknown };

pub const Part = struct {
    kind: Kind,
    /// The pattern letter that wrote the part.
    letter: u8,
    start: usize,
    end: usize,
};

/// Everything that writing needs besides the pattern and the date.
pub const Formatter = struct {
    allocator: Allocator,
    locale: cldr.Locale,
    calendar: cldr.Calendar,
    names: cldr.CalendarNames,
    numbering_system: []const u8,
    /// The digits, or null for ASCII.
    digits: ?[]const u8,
    zone: ?cldr.Zone,
    /// The offset of a zone such as "+05:30".
    fixed_offset_s: i32,
    /// Whether the calendar was asked for, not just the locale's own; see `date`.
    calendar_asked: bool = true,
    /// The name of the zone's offsets, which may be another of its identifiers than was asked for.
    offsets: ?[]const u8,
    text: Buffer = .empty,
    /// Only the parts that are not literals, in order.
    parts: std.ArrayListUnmanaged(Part) = .empty,

    pub fn init(allocator: Allocator, locale: cldr.Locale, calendar: cldr.Calendar, numbering_system: []const u8, time_zone: []const u8) Oom!Formatter {
        const zone = try cldr.zone(time_zone);
        return .{
            .allocator = allocator,
            .locale = locale,
            .calendar = calendar,
            .names = try locale.calendar(calendar),
            .numbering_system = numbering_system,
            .digits = if (eql(numbering_system, "latn")) null else numbering_systems.digits(numbering_system),
            .zone = zone,
            .fixed_offset_s = fixedOffset(time_zone),
            .offsets = if (iana_offsets.at(time_zone, 0) != null) time_zone else if (zone) |z| try z.offsetsName() else null,
        };
    }

    fn fixedOffset(time_zone: []const u8) i32 {
        if (time_zone.len != 6 or (time_zone[0] != '+' and time_zone[0] != '-')) return 0;
        const hours = std.fmt.parseInt(i32, time_zone[1..3], 10) catch return 0;
        const minutes = std.fmt.parseInt(i32, time_zone[4..6], 10) catch return 0;
        return (hours * 60 + minutes) * @as(i32, if (time_zone[0] == '-') -60 else 60);
    }

    /// The date and time of `epoch_ms` in the formatter's calendar and time zone.
    pub fn dateAt(self: *const Formatter, epoch_ms: i64) Date {
        return .at(self.calendar, epoch_ms, self.offsetAt(epoch_ms).total);
    }

    /// Like JavaScriptCore, writes narrow no-break and thin spaces as ordinary ones.
    fn append(self: *Formatter, bytes: []const u8) Oom!void {
        var rest = bytes;
        while (std.mem.indexOf(u8, rest, "\u{202f}") orelse std.mem.indexOf(u8, rest, "\u{2009}")) |found| {
            const first = if (std.mem.indexOf(u8, rest, "\u{2009}")) |thin| @min(thin, found) else found;
            try self.text.appendSlice(self.allocator, rest[0..first]);
            try self.text.append(self.allocator, ' ');
            rest = rest[first + 3 ..];
        }
        try self.text.appendSlice(self.allocator, rest);
    }

    fn appendDigit(self: *Formatter, digit: u8) Oom!void {
        if (self.digits) |set| try self.text.appendSlice(self.allocator, numbering_systems.nth(set, digit)) else try self.text.append(self.allocator, '0' + digit);
    }

    fn number(self: *Formatter, value: i64, min_digits: usize) Oom!void {
        if (value < 0) try self.append((try self.locale.symbols(self.numbering_system)).minus);
        var digits: [20]u8 = undefined;
        for (decimal(&digits, @abs(value), min_digits)) |digit| try self.appendDigit(digit - '0');
    }

    fn decimal(buffer: *[20]u8, value: u64, min_digits: usize) []const u8 {
        return std.fmt.bufPrint(buffer, "{d:0>[1]}", .{ value, min_digits }) catch unreachable;
    }

    /// A date by itself. In a calendar that was asked for, JavaScriptCore names the years before two eras, and adds the name at the end where the locale has none.
    pub fn date(self: *Formatter, pattern: []const u8, when: *const Date) Oom!void {
        const old_era: ?[]const u8 = if (!self.calendar_asked or !Pieces.has(pattern, 'G'))
            null
        else if (std.mem.startsWith(u8, @tagName(self.calendar), "islamic") and when.day.year <= 0)
            "Before Hijra"
        else if (self.calendar == .coptic and when.day.era == 0)
            "Anno Martyrum"
        else
            null;
        try self.write(pattern, when, old_era);
        const era = old_era orelse return;
        for (self.parts.items) |part| if (part.kind == .era) return;
        for ([_][]const u8{ " ", era }, [_]Kind{ .literal, .era }) |text, kind| {
            if (kind == .literal and std.mem.endsWith(u8, self.text.items, " ")) continue;
            const start = self.text.items.len;
            try self.append(text);
            try self.parts.append(self.allocator, .{ .kind = kind, .letter = 'G', .start = start, .end = self.text.items.len });
        }
    }

    /// SimpleDateFormat::format, with `old_era` in place of the name of an era.
    pub fn write(self: *Formatter, pattern: []const u8, when: *const Date, old_era: ?[]const u8) Oom!void {
        const has_minute = Pieces.has(pattern, 'm');
        const has_second = Pieces.has(pattern, 's');
        // Beside the character for year, ICU's "jpanyear" numbers write the years of Japanese eras.
        const jpanyear = self.calendar == .japanese and std.mem.startsWith(u8, self.locale.tag, "ja") and std.mem.indexOf(u8, pattern, "年") != null;
        var pieces: Pieces = .{ .pattern = pattern };
        while (pieces.next()) |piece| {
            if (!piece.is_field) {
                try self.literal(piece.text);
                continue;
            }
            const start = self.text.items.len;
            const year = when.day.year;
            if (piece.letter() == 'y' and jpanyear and year <= 1) {
                try self.append(if (year == 1) "元" else if (year < 0) "マイナス" else "");
                if (year < 1) try self.number(@intCast(@abs(year)), 1);
            } else if (piece.letter() == 'y' and old_era != null and year <= 0) {
                // These numbers are always written with ASCII digits.
                var digits: [20]u8 = undefined;
                const all = decimal(&digits, @intCast(1 - year), piece.text.len);
                try self.append(if (piece.text.len == 2) all[all.len - 2 ..] else all);
            } else if (piece.letter() == 'G' and old_era != null) {
                if ((try self.names.era(widthOf(piece.text.len), when.day.era)).len != 0) try self.append(old_era.?);
            } else try self.field(piece.letter(), piece.text.len, when, has_minute, has_second);
            if (self.text.items.len != start) try self.parts.append(self.allocator, .{
                .kind = kindOf(piece.letter()),
                .letter = piece.letter(),
                .start = start,
                .end = self.text.items.len,
            });
        }
    }

    fn kindOf(letter: u8) Kind {
        return switch (letter) {
            'G' => .era,
            'y' => .year,
            'Y' => .unknown,
            'r' => .related_year,
            'U' => .year_name,
            'M', 'L' => .month,
            'd' => .day,
            'E', 'e', 'c' => .weekday,
            'a', 'b', 'B' => .day_period,
            'h', 'H', 'k', 'K' => .hour,
            'm' => .minute,
            's' => .second,
            'S' => .fractional_second,
            else => .time_zone_name,
        };
    }

    fn literal(self: *Formatter, pattern: []const u8) Oom!void {
        var i: usize = 0;
        while (i < pattern.len) {
            if (pattern[i] == '\'') {
                if (i + 1 < pattern.len and pattern[i + 1] == '\'') {
                    try self.append("'");
                    i += 2;
                } else i += 1;
                continue;
            }
            const end = std.mem.indexOfScalarPos(u8, pattern, i, '\'') orelse pattern.len;
            try self.append(pattern[i..end]);
            i = end;
        }
    }

    fn widthOf(len: usize) cldr.Width {
        return switch (len) {
            4 => .wide,
            5 => .narrow,
            else => .abbreviated,
        };
    }

    fn field(self: *Formatter, letter: u8, len: usize, when: *const Date, has_minute: bool, has_second: bool) Oom!void {
        switch (letter) {
            'G' => if (self.calendar == .chinese or self.calendar == .dangi)
                try self.number(@intCast(when.day.era), 1)
            else
                try self.append(try self.names.era(widthOf(len), when.day.era)),
            'y' => try self.number(if (len == 2) @rem(when.day.year, 100) else when.day.year, len),
            'Y' => {
                const epoch_day = @divFloor(when.epoch_ms + @as(i64, when.offset_s) * 1000, 86_400_000);
                const year = calendars.of(self.calendar, epoch_day + try self.locale.daysToWeekYear(when.weekday)).related_year;
                try self.number(if (len == 2) @rem(year, 100) else year, len);
            },
            'r' => try self.number(when.day.related_year, len),
            'U' => if (when.day.cyclic_year != 0)
                try self.append(try self.names.cyclicYear(when.day.cyclic_year - 1))
            else
                try self.number(when.day.year, 1),
            'M', 'L' => try self.month(letter == 'L', len, when),
            'd' => try self.day(len, when),
            'E', 'e', 'c' => if (letter != 'E' and len < 3)
                try self.number(try self.locale.dayOfWeek(when.weekday) + 1, if (letter == 'c') 1 else len)
            else
                try self.append(try self.names.weekday(letter == 'c', widthOf(len), when.weekday)),
            'a' => try self.append(try self.names.amPm(widthOf(len), when.hour >= 12)),
            'B' => try self.append(try self.flexiblePeriod(widthOf(len), when, has_minute, has_second)),
            'H' => try self.number(when.hour, len),
            'k' => try self.number(if (when.hour == 0) 24 else when.hour, len),
            'K' => try self.number(when.hour % 12, len),
            'h' => try self.number(if (when.hour % 12 == 0) 12 else when.hour % 12, len),
            'm' => try self.number(when.minute, len),
            's' => try self.number(when.second, len),
            'S' => {
                var digits: [20]u8 = undefined;
                const all = decimal(&digits, when.millisecond, 3);
                for (0..len) |i| try self.appendDigit(if (i < 3) all[i] - '0' else 0);
            },
            'z' => try self.specificZone(len >= 4, when),
            'v' => try self.genericZone(len >= 4, when),
            'O' => try self.offsetZone(len >= 4, self.offsetAt(when.epoch_ms)),
            else => {},
        }
    }

    fn month(self: *Formatter, standalone: bool, len: usize, when: *const Date) Oom!void {
        var index = when.day.month;
        if (self.calendar == .hebrew) {
            // Adar has another name in leap years; in other years there is no Adar I to count.
            if (when.day.leap_year and index == 6 and len >= 3) index = 13;
            if (!when.day.leap_year and index >= 6 and len < 3) index -= 1;
        }
        const leap = if (!when.day.leap_month) "" else try self.names.leapMonth(standalone, if (len < 3) null else widthOf(len));
        const mark = std.mem.indexOf(u8, leap, "{0}");
        if (mark) |at| try self.append(leap[0..at]);
        if (len < 3) try self.number(@as(i64, index) + 1, len) else try self.append(try self.names.month(standalone, widthOf(len), index));
        if (mark) |at| try self.append(leap[at + 3 ..]);
    }

    /// `ddd` is a day's name or ordinal number where the calendar has them.
    fn day(self: *Formatter, len: usize, when: *const Date) Oom!void {
        if (len < 3) return self.number(when.day.day, len);
        const names = try self.names.daysOfMonth();
        const n = try names.len();
        if (n > 5) return self.append(try names.text(when.day.day - 1));
        if (n == 0) return self.number(when.day.day, 1);
        const category: usize = if (when.day.day / 10 == 1) 4 else switch (when.day.day % 10) {
            1 => 0,
            2 => 1,
            3 => 2,
            else => 4,
        };
        const pattern = try names.text(category);
        const mark = std.mem.indexOf(u8, pattern, "{0}") orelse return self.append(pattern);
        try self.append(pattern[0..mark]);
        try self.number(when.day.day, 1);
        try self.append(pattern[mark + 3 ..]);
    }

    fn flexiblePeriod(self: *Formatter, width: cldr.Width, when: *const Date, has_minute: bool, has_second: bool) Oom![]const u8 {
        const am_pm = try self.names.amPm(width, when.hour >= 12);
        const hours = try self.locale.dayPeriods() orelse return am_pm;
        const on_the_hour = (!has_minute or when.minute == 0) and (!has_second or when.second == 0);
        if (on_the_hour and when.hour == 12 and try hours.at(24) == 1) {
            const name = try self.names.dayPeriod(width, cldr.CalendarNames.noon);
            if (name.len != 0) return name;
        }
        const period = try hours.at(when.hour);
        if (period == 0xff) return am_pm;
        const name = try self.names.dayPeriod(width, period);
        return if (name.len != 0) name else am_pm;
    }

    // ── Time zone names: TimeZoneFormat and TimeZoneGenericNames ────────────

    fn offsetAt(self: *const Formatter, epoch_ms: i64) iana_offsets.Offset {
        const known = if (self.offsets) |name| iana_offsets.at(name, @divFloor(epoch_ms, 1000)) else null;
        return known orelse .{ .total = self.fixed_offset_s, .saving = 0 };
    }

    fn offsetZone(self: *Formatter, is_long: bool, offset: iana_offsets.Offset) Oom!void {
        const names = try self.locale.zoneNames();
        const both = try names.format(.hour);
        const split = std.mem.indexOfScalar(u8, both, ';').?;
        const clock = if (offset.total >= 0) both[0..split] else both[split + 1 ..];
        const hour_at = std.mem.indexOfScalar(u8, clock, 'H').?;
        const minute_at = std.mem.indexOf(u8, clock, "mm").?;
        const separator_at = std.mem.lastIndexOfScalar(u8, clock[0..minute_at], 'H').? + 1;
        const total: i64 = @abs(offset.total);
        const gmt = try names.format(.gmt);
        const mark = std.mem.indexOf(u8, gmt, "{0}").?;
        try self.append(gmt[0..mark]);
        try self.append(clock[0..hour_at]);
        try self.number(@divFloor(total, 3600), if (is_long) 2 else 1);
        const minutes = @mod(@divFloor(total, 60), 60);
        const seconds = @mod(total, 60);
        if (is_long or minutes != 0 or seconds != 0) {
            const separator = clock[separator_at..minute_at];
            try self.append(separator);
            try self.number(minutes, 2);
            if (seconds != 0) {
                try self.append(separator);
                try self.number(seconds, 2);
            }
            try self.append(clock[minute_at + 2 ..]);
        }
        try self.append(gmt[mark + 3 ..]);
    }

    fn specificZone(self: *Formatter, is_long: bool, when: *const Date) Oom!void {
        const offset = self.offsetAt(when.epoch_ms);
        const kind: cldr.ZoneNames.Kind = if (is_long)
            (if (offset.saving != 0) .long_daylight else .long_standard)
        else if (offset.saving != 0) .short_daylight else .short_standard;
        if (self.zone) |zone| if (try self.specificName(zone, kind, when)) |name| return self.append(name);
        try self.offsetZone(is_long, offset);
    }

    fn specificName(self: *Formatter, zone: cldr.Zone, kind: cldr.ZoneNames.Kind, when: *const Date) Oom!?[]const u8 {
        const names = try self.locale.zoneNames();
        if (try names.zoneName(zone, kind)) |name| return name;
        const metazone = zone.metazone(when.epoch_ms) orelse return null;
        return names.metazoneName(metazone, kind);
    }

    fn genericZone(self: *Formatter, is_long: bool, when: *const Date) Oom!void {
        if (self.zone) |zone| {
            if (try self.genericName(zone, is_long, when)) |name| return self.append(name);
            if (zone.region() != cldr.no_region) {
                const names = try self.locale.zoneNames();
                const place = if (zone.isPrimary()) try names.regionName(zone.region()) orelse try cldr.regionCode(zone.region()) else try self.city(zone);
                return self.append(try fill(self.allocator, try names.format(.region), &.{place}));
            }
        }
        try self.offsetZone(is_long, self.offsetAt(when.epoch_ms));
    }

    fn city(self: *Formatter, zone: cldr.Zone) Oom![]const u8 {
        if (try (try self.locale.zoneNames()).city(zone)) |name| return name;
        const id = try zone.id();
        if (std.mem.startsWith(u8, id, "Etc/")) return "";
        const slash = std.mem.lastIndexOfScalar(u8, id, '/') orelse return "";
        const name = try self.allocator.dupe(u8, id[slash + 1 ..]);
        std.mem.replaceScalar(u8, name, '_', ' ');
        return name;
    }

    /// TZGNCore::formatGenericNonLocationName.
    fn genericName(self: *Formatter, zone: cldr.Zone, is_long: bool, when: *const Date) Oom!?[]const u8 {
        const names = try self.locale.zoneNames();
        const kind: cldr.ZoneNames.Kind = if (is_long) .long_generic else .short_generic;
        if (try names.zoneName(zone, kind)) |name| return name;
        const metazone = zone.metazone(when.epoch_ms) orelse return null;
        const generic = try names.metazoneName(metazone, kind);
        const epoch_s = @divFloor(when.epoch_ms, 1000);
        const offset = self.offsetAt(when.epoch_ms);
        const half_year = 184 * 86400;
        if (offset.saving == 0 and !iana_offsets.savesNear(self.offsets orelse "", epoch_s, half_year)) {
            // Without daylight saving, the standard name says it all, unless it is no different.
            if (try self.specificName(zone, if (is_long) .long_standard else .short_standard, when)) |name|
                if (generic == null or !eql(name, generic.?)) return name;
        }
        const name = generic orelse return null;
        const region = try cldr.regionIndex(try self.locale.region());
        const golden = cldr.goldenZone(metazone, region) orelse return name;
        if (golden.index == zone.index) return name;
        const local = epoch_s + offset.total;
        // The golden zone's offset at the same wall time
        const golden_name = try golden.offsetsName() orelse return name;
        const near = iana_offsets.at(golden_name, local).?;
        const golden_offset = iana_offsets.at(golden_name, local - near.total).?;
        if (golden_offset.total == offset.total and golden_offset.saving == offset.saving) return name;
        const place = if (zone.region() == cldr.no_region) blk: {
            const exemplar = try self.city(zone);
            break :blk if (exemplar.len != 0) exemplar else try zone.id();
        } else blk: {
            const regional = cldr.goldenZone(metazone, zone.region());
            if (regional != null and regional.?.index == zone.index) break :blk try names.regionName(zone.region()) orelse try cldr.regionCode(zone.region());
            break :blk try self.city(zone);
        };
        return try fill(self.allocator, try names.format(.fallback), &.{ place, name });
    }
};

/// The name in `locale` of a zone's standard or daylight saving time as the zone keeps it at `now_ms`, or null without one.
pub fn zoneTimeName(locale: cldr.Locale, time_zone: []const u8, saving: bool, now_ms: i64) Oom!?[]const u8 {
    const zone = try cldr.zone(time_zone) orelse return null;
    const names = try locale.zoneNames();
    const kind: cldr.ZoneNames.Kind = if (saving) .long_daylight else .long_standard;
    if (try names.zoneName(zone, kind)) |name| return name;
    return names.metazoneName(zone.metazone(now_ms) orelse return null, kind);
}

// ── Date ranges: DateIntervalFormat ─────────────────────────────────────────

const RangeField = enum(u8) { era, year, month, day, am_pm, hour, minute, second, millisecond };

/// A pattern in two halves, one for each date; or a whole pattern in `second` to write both dates with.
const Interval = struct { first: []const u8 = "", second: []const u8 = "", later_first: bool = false };

const IntervalPatterns = struct {
    source: Patterns,
    skeleton: []const u8,
    later_first: bool,
    fallback: []const u8,
    by_field: [std.enums.values(RangeField).len]Interval = @splat(.{}),
    /// What the skeleton amounts to as a pattern.
    whole: []const u8 = "",
    /// When the skeleton has both a date and a time: the glue, and the patterns of either half.
    glue: []const u8 = "",
    date: []const u8 = "",
    time: []const u8 = "",

    const Widths = [128]u8;

    fn count(skeleton: []const u8) Widths {
        var widths: Widths = @splat(0);
        for (skeleton) |c| widths[c] += 1;
        return widths;
    }

    const Known = struct {
        skeleton: []const u8,
        /// Absent when the data has no such skeleton.
        entry: ?usize,
        /// same: no difference; width: some widths differ; letter: only variants of a letter do; field: fields differ.
        difference: enum { same, width, letter, field },
    };

    fn nearest(self: *const IntervalPatterns, wanted: []const u8) Oom!?Known {
        const known = try self.source.names.intervals();
        var widths = count(wanted);
        const varied = widths['z'] + widths['k'] + widths['K'] + widths['a'] + widths['b'] != 0;
        for ([_][2]u8{ "zv".*, "kH".*, "Kh".* }) |pair| {
            widths[pair[1]] += widths[pair[0]];
            widths[pair[0]] = 0;
        }
        widths['a'] = 0;
        widths['b'] = 0;
        var best: ?Known = null;
        var best_distance: u32 = std.math.maxInt(u32);
        var i: usize = 0;
        const n = try known.len();
        while (i < n) : (i += 2 + 2 * @as(usize, try known.at(i + 1))) {
            const skeleton = try known.text(i);
            const theirs = count(skeleton);
            var distance: u32 = 0;
            var other_fields = false;
            for ('A'..'z' + 1) |c| {
                const a = widths[c];
                const b = theirs[c];
                if (a == b) continue;
                if (a == 0 or b == 0) {
                    other_fields = true;
                    distance += 0x1000;
                } else if (c == 'M' and (a <= 2) != (b <= 2)) {
                    distance += 0x100;
                } else distance += @max(a, b) - @min(a, b);
            }
            if (distance < best_distance) {
                best_distance = distance;
                best = .{ .skeleton = skeleton, .entry = i, .difference = if (other_fields) .field else if (distance == 0) .same else .width };
            }
            if (distance == 0) break;
        }
        if (best) |*found| if (varied and found.difference != .field) {
            found.difference = .letter;
        };
        return best;
    }

    fn entryOf(self: *const IntervalPatterns, skeleton: []const u8) Oom!?usize {
        const known = try self.source.names.intervals();
        var i: usize = 0;
        const n = try known.len();
        while (i < n) : (i += 2 + 2 * @as(usize, try known.at(i + 1))) if (eql(try known.text(i), skeleton)) return i;
        return null;
    }

    fn patternIn(self: *const IntervalPatterns, entry: usize, field: RangeField) Oom!?[]const u8 {
        const known = try self.source.names.intervals();
        for (0..try known.at(entry + 1)) |i| {
            const of: RangeField = switch (@as(u8, @intCast(try known.at(entry + 2 + 2 * i)))) {
                'G' => .era,
                'y' => .year,
                'M' => .month,
                'd' => .day,
                'a', 'B' => .am_pm,
                'h', 'H' => .hour,
                'm' => .minute,
                else => continue,
            };
            if (of == field) return try known.text(entry + 3 + 2 * i);
        }
        return null;
    }

    /// A skeleton that is looked for, and the one that was found for it.
    const Search = struct {
        wanted: []const u8,
        known: Known,
        /// Both with further fields in front, since ICU last looked for a field that the skeleton lacks.
        extended: ?[2][]const u8 = null,
        /// Whether the extended ones have taken the place of the others: ICU goes on with the very strings that it extends.
        same: bool = false,
    };

    /// setIntervalPattern: the pattern of `field`, or for a field that the skeleton lacks, that of the skeleton with it added.
    fn choose(self: *IntervalPatterns, field: RangeField, search: *Search, may_extend: bool) Oom!void {
        const allocator = self.source.allocator;
        var known = search.known;
        var pattern = if (known.entry) |entry| try self.patternIn(entry, field) else null;
        if (pattern == null) {
            if (isFinerThan(known.skeleton, field)) return;
            if (field == .am_pm) {
                // On a 24-hour clock the halves of the day differ no more than hours do.
                pattern = try self.patternIn(known.entry.?, .hour);
            } else if (may_extend) {
                const letter = "GyMd"[@backingInt(field)..][0..1];
                const extended = [2][]const u8{
                    try std.mem.concat(allocator, u8, &.{ letter, search.wanted }),
                    try std.mem.concat(allocator, u8, &.{ letter, known.skeleton }),
                };
                search.extended = extended;
                const entry = try self.entryOf(extended[1]);
                if (search.same) {
                    search.wanted = extended[0];
                    search.known.skeleton = extended[1];
                    search.known.entry = entry;
                    known.skeleton = extended[1];
                }
                if (entry) |e| pattern = try self.patternIn(e, field);
                if (pattern == null and known.difference == .same) if (try self.nearest(extended[1])) |found| if (found.difference != .field) {
                    known = found;
                    pattern = try self.patternIn(found.entry.?, field);
                };
            }
        }
        const found = pattern orelse return;
        self.set(field, if (known.difference == .same) found else try self.widen(search.wanted, known.skeleton, found, known.difference == .letter));
    }

    /// Gives the letters of `pattern` that are as wide as in `known` the width they have in `wanted`.
    fn widen(self: *const IntervalPatterns, wanted: []const u8, known: []const u8, pattern: []const u8, variants: bool) Oom![]const u8 {
        const allocator = self.source.allocator;
        const input = count(wanted);
        var widths = count(known);
        if (widths['a'] == 0) widths['a'] = 1;
        if (widths['b'] == 0) widths['b'] = 1;
        var out: Buffer = .empty;
        var pieces: Pieces = .{ .pattern = pattern };
        while (pieces.next()) |piece| {
            if (!piece.is_field) {
                try out.appendSlice(allocator, piece.text);
                continue;
            }
            var letter = piece.letter();
            if (variants) for ([_][2]u8{ "vz".*, "hK".*, "Hk".*, "ab".* }) |pair| {
                if (letter == pair[0] and input[pair[1]] != 0) letter = pair[1];
            };
            const key = if (letter == 'L') 'M' else letter;
            const len = if (widths[key] == piece.text.len) @max(input[key], piece.text.len) else piece.text.len;
            try out.appendNTimes(allocator, letter, len);
        }
        return out.items;
    }

    fn set(self: *IntervalPatterns, field: RangeField, pattern: []const u8) void {
        var later_first = self.later_first;
        var both = pattern;
        if (std.mem.startsWith(u8, both, "latestFirst:")) {
            later_first = true;
            both = both["latestFirst:".len..];
        } else if (std.mem.startsWith(u8, both, "earliestFirst:")) {
            later_first = false;
            both = both["earliestFirst:".len..];
        }
        // The second date begins where a letter comes back.
        var seen: [128]bool = @splat(false);
        var pieces: Pieces = .{ .pattern = both };
        var split = both.len;
        while (pieces.nextField()) |piece| {
            if (seen[piece.letter()]) {
                split = pieces.index - piece.text.len;
                break;
            }
            seen[piece.letter()] = true;
        }
        self.by_field[@backingInt(field)] = .{ .first = both[0..split], .second = both[split..], .later_first = later_first };
    }

    fn setWhole(self: *IntervalPatterns, field: RangeField, skeleton: []const u8) Oom!void {
        self.by_field[@backingInt(field)] = .{ .second = try self.source.forSkeleton(skeleton), .later_first = self.later_first };
    }

    fn init(source: Patterns, pattern: []const u8) Oom!IntervalPatterns {
        const allocator = source.allocator;
        var inexact = source;
        inexact.exact_hours = false;
        var skeleton: Buffer = .empty;
        try Skeleton.parse(pattern).write(allocator, &skeleton);
        const fallback = try source.names.intervalFallback();
        var self: IntervalPatterns = .{
            .source = inexact,
            .skeleton = skeleton.items,
            .fallback = fallback,
            .later_first = std.mem.indexOf(u8, fallback, "{1}").? < std.mem.indexOf(u8, fallback, "{0}").?,
        };
        const widths = count(skeleton.items);
        var date: Buffer = .empty;
        var time: Buffer = .empty;
        var plain_date: Buffer = .empty;
        var plain_time: Buffer = .empty;
        for (skeleton.items) |c| switch (c) {
            'y', 'M', 'E', 'd' => try date.append(allocator, c),
            'G', 'Y', 'u', 'U', 'r', 'Q', 'q', 'L', 'w', 'W', 'D', 'F', 'c', 'e' => {
                try date.append(allocator, c);
                try plain_date.append(allocator, c);
            },
            'O' => {},
            // A part of the day beside an hour is no longer wide.
            'B' => if (widths[c] != 4 or !Skeleton.parse(pattern).has(.hour) or std.mem.indexOfScalar(u8, time.items, c) == null) {
                try time.append(allocator, c);
                try plain_time.append(allocator, c);
            },
            'a', 'h', 'H', 'k', 'K', 'm', 'z', 'v' => try time.append(allocator, c),
            else => {
                try time.append(allocator, c);
                try plain_time.append(allocator, c);
            },
        };
        try plain_date.appendNTimes(allocator, 'y', widths['y']);
        try plain_date.appendNTimes(allocator, 'M', if (widths['M'] < 3) @min(widths['M'], 1) else widths['M']);
        try plain_date.appendNTimes(allocator, 'E', if (widths['E'] <= 3) @min(widths['E'], 1) else widths['E']);
        try plain_date.appendNTimes(allocator, 'd', @min(widths['d'], 1));
        for ("hHkKmzv") |c| try plain_time.appendNTimes(allocator, c, @min(widths[c], 1));

        self.whole = try self.source.forSkeleton(self.skeleton);
        const has_date = date.items.len != 0;
        const has_time = time.items.len != 0;
        if (has_date and has_time) {
            self.glue = try (try source.locale.calendar(.gregory)).stylePattern(8);
            self.date = try self.source.forSkeleton(plain_date.items);
            self.time = try self.source.forSkeleton(plain_time.items);
        }
        const found = try self.separate(plain_date.items, plain_time.items);
        if (!has_time) return self;
        if (!has_date) {
            // A range of times that spans days needs the dates too.
            const dated = try std.mem.concat(allocator, u8, &.{ "GyMd", time.items });
            for ([_]RangeField{ .day, .month, .year }) |field| try self.setWhole(field, dated[1..]);
            try self.setWhole(.era, dated);
            return self;
        }
        if (!found) return self;
        var fuller = self.skeleton;
        for ([_]RangeField{ .day, .month, .year, .era }) |field| {
            const letter = "GyMd"[@backingInt(field)..][0..1];
            if (std.mem.indexOfScalar(u8, date.items, letter[0]) != null) continue;
            fuller = try std.mem.concat(allocator, u8, &.{ letter, fuller });
            try self.setWhole(field, fuller);
        }
        const whole_date = try self.source.forSkeleton(date.items);
        for ([_]RangeField{ .am_pm, .hour, .minute }) |field| {
            const interval = &self.by_field[@backingInt(field)];
            if (interval.first.len == 0) continue;
            const times = try std.mem.concat(allocator, u8, &.{ interval.first, interval.second });
            const later_first = interval.later_first;
            self.set(field, try fill(allocator, self.glue, &.{ times, whole_date }));
            interval.later_first = later_first;
        }
        return self;
    }

    /// setSeparateDateTimePtn: the interval patterns of the time, or without one of the date.
    fn separate(self: *IntervalPatterns, date: []const u8, time: []const u8) Oom!bool {
        var search: Search = .{ .wanted = if (time.len != 0) time else date, .known = undefined };
        search.known = try self.nearest(search.wanted) orelse return false;
        if (search.known.difference == .field) return false;
        if (time.len != 0) {
            for ([_]RangeField{ .minute, .hour, .am_pm }) |field| try self.choose(field, &search, false);
            return true;
        }
        try self.choose(.day, &search, true);
        try self.choose(.month, &search, true);
        if (search.extended) |extended| if (self.by_field[@backingInt(RangeField.month)].second.len != 0) {
            search.wanted = extended[0];
            search.known.skeleton = extended[1];
            search.known.entry = try self.entryOf(extended[1]);
            search.same = true;
        };
        try self.choose(.year, &search, true);
        try self.choose(.era, &search, true);
        return true;
    }

    /// SimpleDateFormat::isFieldUnitIgnored: whether `pattern` shows nothing as fine as `field`.
    fn isFinerThan(pattern: []const u8, field: RangeField) bool {
        var pieces: Pieces = .{ .pattern = pattern };
        while (pieces.nextField()) |piece| {
            const level: RangeField = switch (piece.letter()) {
                'y', 'Y', 'u', 'U', 'r' => .year,
                'M', 'L', 'Q', 'q', 'w', 'W' => .month,
                'd', 'D', 'F', 'E', 'e', 'c' => .day,
                'a' => .am_pm,
                'h', 'H', 'k', 'K' => .hour,
                'm' => .minute,
                's' => .second,
                'S' => .millisecond,
                else => .era,
            };
            if (@backingInt(field) <= @backingInt(level)) return false;
        }
        return true;
    }
};

pub const Span = struct {
    start: usize = 0,
    end: usize = 0,

    pub fn contains(self: Span, index: usize) bool {
        return index >= self.start and index < self.end;
    }
};

/// The stretches of a formatted range that belong to one of its dates.
pub const RangeSpans = struct { start: Span, end: Span };

fn largestDifference(from: *const Date, to: *const Date) ?RangeField {
    if (from.day.era != to.day.era) return .era;
    if (from.day.year != to.day.year) return .year;
    if (from.day.month != to.day.month) return .month;
    if (from.day.day != to.day.day) return .day;
    if ((from.hour < 12) != (to.hour < 12)) return .am_pm;
    if (from.hour != to.hour) return .hour;
    if (from.minute != to.minute) return .minute;
    if (from.second != to.second) return .second;
    if (from.millisecond != to.millisecond) return .millisecond;
    return null;
}

/// Writes two dates, sharing what they have in common, in the pattern that `pattern` amounts to for ranges.
/// Returns null, having written nothing, when the dates do not differ in anything that is shown.
pub fn formatRange(out: *Formatter, source: Patterns, pattern: []const u8, from: *const Date, to: *const Date) Oom!?RangeSpans {
    var field = largestDifference(from, to) orelse return null;
    if (field == .hour and Pieces.has(pattern, 'B')) if (try source.locale.dayPeriods()) |hours| {
        // Other parts of the day differ like the halves of the day.
        if (try hours.at(from.hour) != try hours.at(to.hour)) field = .am_pm;
    };
    const patterns = try IntervalPatterns.init(source, pattern);
    const interval = patterns.by_field[@backingInt(field)];
    const text_start = out.text.items.len;
    const parts_start = out.parts.items.len;
    var later_first = interval.later_first;
    if (interval.first.len == 0) {
        if (interval.second.len == 0 and IntervalPatterns.isFinerThan(patterns.whole, field)) return null;
        const same_day = @backingInt(field) >= @backingInt(RangeField.am_pm);
        later_first = patterns.later_first;
        if (interval.second.len == 0 and same_day and patterns.glue.len != 0) {
            const glue = patterns.glue;
            const time_at = std.mem.indexOf(u8, glue, "{0}").?;
            const date_at = std.mem.indexOf(u8, glue, "{1}").?;
            try out.append(glue[0..@min(time_at, date_at)]);
            if (time_at < date_at) try writeBoth(out, &patterns, patterns.time, from, to) else try out.write(patterns.date, from, null);
            try out.append(glue[@min(time_at, date_at) + 3 .. @max(time_at, date_at)]);
            if (time_at < date_at) try out.write(patterns.date, from, null) else try writeBoth(out, &patterns, patterns.time, from, to);
            try out.append(glue[@max(time_at, date_at) + 3 ..]);
        } else try writeBoth(out, &patterns, if (interval.second.len != 0) interval.second else patterns.whole, from, to);
    } else {
        try out.write(interval.first, if (later_first) to else from, null);
        try out.write(interval.second, if (later_first) from else to, null);
    }
    const parts = out.parts.items[parts_start..];
    var first: Span = .{ .start = std.math.maxInt(usize) };
    var second: Span = first;
    for (parts, 0..) |a, i| for (parts[i + 1 ..]) |b| if (a.letter == b.letter) {
        first = .{ .start = @min(first.start, a.start), .end = @max(first.end, a.end) };
        second = .{ .start = @min(second.start, b.start), .end = @max(second.end, b.end) };
        break;
    };
    if (first.end == 0) {
        out.text.items.len = text_start;
        out.parts.items.len = parts_start;
        return null;
    }
    return if (later_first) .{ .start = second, .end = first } else .{ .start = first, .end = second };
}

fn writeBoth(out: *Formatter, patterns: *const IntervalPatterns, pattern: []const u8, from: *const Date, to: *const Date) Oom!void {
    const fallback = patterns.fallback;
    const a = @min(std.mem.indexOf(u8, fallback, "{0}").?, std.mem.indexOf(u8, fallback, "{1}").?);
    const b = std.mem.lastIndexOfScalar(u8, fallback, '{').?;
    try out.append(fallback[0..a]);
    try out.write(pattern, if (patterns.later_first) to else from, null);
    try out.append(fallback[a + 3 .. b]);
    try out.write(pattern, if (patterns.later_first) from else to, null);
    try out.append(fallback[b + 3 ..]);
}

test "intl_dates writes dates as the locale does" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const Case = struct { []const u8, []const u8, cldr.Calendar, []const u8, Options, i64, ?i64 };
    const cases = [_]Case{ // as Bun 1.4.4 has them
        .{ "Samstag, 9. März 2024 um 21:05", "de", .gregory, "latn", .{ .date_style = "full", .time_style = "short" }, 1710018300000, null },
        .{ "2024甲辰年正月廿九星期六", "zh", .chinese, "latn", .{ .date_style = "full" }, 1710018300000, null },
        .{ "٩ مارس، ٢٠٢٤", "ar-EG", .gregory, "arab", .{ .date_style = "long" }, 1710018300000, null },
        .{ "1200 BC", "en", .gregory, "latn", .{ .year = "numeric", .era = "short" }, -100000000000000, null },
        .{ "Jan 1 – 4", "en", .gregory, "latn", .{ .month = "short", .day = "numeric" }, 0, 3 * 86_400_000 },
        .{ "05.3.68 – 07.5.70 BE", "he", .buddhist, "latn", .{ .year = "numeric", .month = "numeric", .day = "numeric" }, 1741165200000, 1809684000000 },
        .{ "중화민국 114년 3월 5일 4요일 – 3월 8일 7요일", "ko", .roc, "latn", .{ .weekday = "long", .year = "numeric", .month = "long", .day = "numeric" }, 1741165200000, 1741424400000 },
        .{ "12 في المساء – 1 بعد الظهر", "ar", .gregory, "latn", .{ .hour = "numeric", .day_period = "long" }, 0, 13 * 3_600_000 },
        .{ "7/7/898 Before Hijra", "en", .@"islamic-civil", "latn", .{ .year = "numeric", .month = "numeric", .day = "numeric" }, -70000000000000, null },
    };
    for (cases) |case| {
        const expected, const tag, const calendar, const numbering_system, const options, const from, const to = case;
        const locale = (try cldr.locale(tag)).?;
        const patterns: Patterns = .{ .allocator = allocator, .locale = locale, .names = try locale.calendar(calendar), .numbering_system = numbering_system, .hour = try locale.hourLetter() };
        const pattern = try choosePattern(patterns, &options);
        var out: Formatter = try .init(allocator, locale, calendar, numbering_system, "UTC");
        const start = out.dateAt(from);
        if (to) |end| {
            const spans = (try formatRange(&out, patterns, pattern, &start, &out.dateAt(end))).?;
            try std.testing.expect(spans.start.end <= spans.end.start and spans.end.end != 0);
        } else try out.date(pattern, &start);
        try std.testing.expectEqualStrings(expected, out.text.items);
    }
}

test "intl_dates names time zones" {
    const locale = (try cldr.locale("en")).?;
    const now = 1735141500123;
    try std.testing.expectEqualStrings("Pacific Daylight Time", (try zoneTimeName(locale, "America/Los_Angeles", true, now)).?);
    try std.testing.expectEqualStrings("Irish Standard Time", (try zoneTimeName(locale, "Europe/Dublin", true, now)).?);
    try std.testing.expectEqualStrings("Coordinated Universal Time", (try zoneTimeName(locale, "UTC", false, now)).?);
    try std.testing.expect(try zoneTimeName(locale, "Europe/London", false, now) == null);
}
