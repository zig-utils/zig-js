//! Date.parse for text: ECMA-262's date time string format, and then the many forms that mail, HTTP and
//! people write, which every engine reads in V8's way. The rules of that second part:
//!
//!   - Words before the first number are ignored, and so is anything in parentheses.
//!   - A number before ':' or '.', and the one after it, belongs to the time; "8::" is 8:00.
//!   - A sign after a time or after "UTC" begins an offset: "+2", "+0200", "+02:00".
//!   - Every other number belongs to the day, month and year, in the order that the values allow.
//!   - Months are known by their first three letters.
const std = @import("std");

pub const Parsed = struct {
    /// Milliseconds since the epoch, before the zone is applied when `is_local`.
    ms: f64,
    /// No zone was given, so the time is one of the local zone.
    is_local: bool,
};

const Word = union(enum) { month: i64, half: i64, zone: i64, separator, other };

const Token = union(enum) {
    invalid,
    end,
    number: struct { value: i64, width: usize },
    symbol: u8,
    space,
    word: struct { is: Word, is_z: bool = false },
    unknown,

    fn isSymbol(token: Token, char: u8) bool {
        return token == .symbol and token.symbol == char;
    }

    fn isSign(token: Token) bool {
        return token.isSymbol('+') or token.isSymbol('-');
    }

    /// The value of a number of exactly `width` digits that is not above `most`.
    fn fixed(token: Token, width: usize, most: i64) ?i64 {
        return if (token == .number and token.number.width == width and token.number.value <= most) token.number.value else null;
    }

    fn milliseconds(token: Token) i64 {
        var value = token.number.value;
        var width = @min(token.number.width, significant_digits);
        while (width < 3) : (width += 1) value *= 10;
        while (width > 3) : (width -= 1) value = @divTrunc(value, 10);
        return value;
    }
};

const significant_digits = 9;

const words = [_]struct { []const u8, Word }{
    .{ "jan", .{ .month = 1 } }, .{ "feb", .{ .month = 2 } },  .{ "mar", .{ .month = 3 } },  .{ "apr", .{ .month = 4 } },
    .{ "may", .{ .month = 5 } }, .{ "jun", .{ .month = 6 } },  .{ "jul", .{ .month = 7 } },  .{ "aug", .{ .month = 8 } },
    .{ "sep", .{ .month = 9 } }, .{ "oct", .{ .month = 10 } }, .{ "nov", .{ .month = 11 } }, .{ "dec", .{ .month = 12 } },
    .{ "am", .{ .half = 0 } },   .{ "pm", .{ .half = 12 } },   .{ "ut", .{ .zone = 0 } },    .{ "utc", .{ .zone = 0 } },
    .{ "z", .{ .zone = 0 } },    .{ "gmt", .{ .zone = 0 } },   .{ "est", .{ .zone = -5 } },  .{ "edt", .{ .zone = -4 } },
    .{ "cst", .{ .zone = -6 } }, .{ "cdt", .{ .zone = -5 } },  .{ "mst", .{ .zone = -7 } },  .{ "mdt", .{ .zone = -6 } },
    .{ "pst", .{ .zone = -8 } }, .{ "pdt", .{ .zone = -7 } },  .{ "t", .separator },
};

const Scanner = struct {
    /// WTF-8.
    text: []const u8,
    index: usize = 0,
    current: Token = .end,

    fn init(text: []const u8) Scanner {
        var scanner = Scanner{ .text = text };
        scanner.current = scanner.scan();
        return scanner;
    }

    fn next(self: *Scanner) Token {
        defer self.current = self.scan();
        return self.current;
    }

    fn skip(self: *Scanner, symbol: u8) bool {
        if (!self.current.isSymbol(symbol)) return false;
        _ = self.next();
        return true;
    }

    /// A NUL ends the text.
    fn char(self: *const Scanner) u8 {
        return if (self.index < self.text.len) self.text[self.index] else 0;
    }

    /// The size of the white space or line terminator here.
    fn spaceWidth(self: *const Scanner) usize {
        const rest = self.text[@min(self.index, self.text.len)..];
        if (rest.len == 0) return 0;
        switch (rest[0]) {
            ' ', '\t'...'\r' => return 1,
            0xC2 => return if (rest.len > 1 and rest[1] == 0xA0) 2 else 0,
            0xE1, 0xE2, 0xE3, 0xEF => {},
            else => return 0,
        }
        if (rest.len < 3) return 0;
        return switch (std.mem.readInt(u24, rest[0..3], .big)) {
            0xE19A80, 0xE28080...0xE2808A, 0xE280A8, 0xE280A9, 0xE280AF, 0xE2819F, 0xE38080, 0xEFBBBF => 3,
            else => 0,
        };
    }

    fn inWord(self: *const Scanner) bool {
        return self.char() >= 'A' and self.spaceWidth() == 0;
    }

    fn scan(self: *Scanner) Token {
        const from = self.index;
        switch (self.char()) {
            0 => return .end,
            '0'...'9' => {
                while (self.char() == '0') self.index += 1;
                var value: i64 = 0;
                var digits: usize = 0;
                while (std.ascii.isDigit(self.char())) : (self.index += 1) {
                    if (digits < significant_digits) value = value * 10 + (self.char() - '0');
                    digits += 1;
                }
                return .{ .number = .{ .value = value, .width = self.index - from } };
            },
            ':', '-', '+', '.', ')' => |symbol| {
                self.index += 1;
                return .{ .symbol = symbol };
            },
            '(' => {
                self.skipParentheses();
                return .unknown;
            },
            else => {},
        }
        const space = self.spaceWidth();
        if (space > 0) {
            self.index += space;
            return .space;
        }
        if (!self.inWord()) {
            self.index += 1;
            return .unknown;
        }
        while (self.inWord()) self.index += 1;
        const word = self.text[from..self.index];
        for (words) |known| {
            const matches = if (known[1] == .month) std.ascii.startsWithIgnoreCase(word, known[0]) else std.ascii.eqlIgnoreCase(word, known[0]);
            if (matches) return .{ .word = .{ .is = known[1], .is_z = known[0].len == 1 and known[1] == .zone } };
        }
        return .{ .word = .{ .is = .other } };
    }

    fn skipParentheses(self: *Scanner) void {
        var depth: usize = 0;
        while (self.char() != 0) {
            if (self.char() == '(') depth += 1 else if (self.char() == ')') depth -= 1;
            self.index += 1;
            if (depth == 0) return;
        }
    }
};

const Day = struct {
    parts: [3]i64 = @splat(1),
    count: usize = 0,
    named_month: ?i64 = null,
    is_iso: bool = false,

    fn add(self: *Day, value: i64) bool {
        if (self.count == self.parts.len) return false;
        self.parts[self.count] = value;
        self.count += 1;
        return true;
    }

    fn isDay(value: i64) bool {
        return value >= 1 and value <= 31;
    }

    fn days(self: *const Day) ?i64 {
        if (self.count == 0) return null;
        const a, const b, const c = self.parts;
        // Year, month, day.
        var date: [3]i64 = if (self.named_month) |month|
            // Of a day without a year, the year is the 1 that the other places hold: 2001.
            (if (isDay(a)) .{ b, month, a } else .{ a, month, b })
        else if (self.is_iso or !isDay(a))
            .{ a, b, c }
        else
            .{ c, a, b };
        if (!self.is_iso and date[0] >= 0 and date[0] < 100) date[0] += if (date[0] < 50) 2000 else 1900;
        if (date[1] < 1 or date[1] > 12 or !isDay(date[2])) return null;
        return daysFromCivil(date[0], date[1]) + date[2] - 1;
    }
};

const Time = struct {
    /// Hour, minute, second, millisecond.
    parts: [4]i64 = @splat(0),
    count: usize = 0,
    half: ?i64 = null,

    const most = [4]i64{ 23, 59, 59, 999 };

    fn add(self: *Time, value: i64) bool {
        if (self.count == self.parts.len) return false;
        self.parts[self.count] = value;
        self.count += 1;
        return true;
    }

    fn addLast(self: *Time, value: i64) void {
        _ = self.add(value);
        self.count = self.parts.len;
    }

    fn expects(self: *const Time, value: i64) bool {
        return self.count > 0 and self.count < self.parts.len and value <= most[self.count];
    }

    fn ms(self: *const Time) ?i64 {
        var hour, const minute, const second, const milli = self.parts;
        if (self.half) |offset| {
            if (hour > 12) return null;
            hour = @mod(hour, 12) + offset;
        }
        // 24:00 is the end of the day.
        const is_end = hour == 24 and minute == 0 and second == 0 and milli == 0;
        if (!is_end) for ([4]i64{ hour, minute, second, milli }, most) |value, limit| if (value > limit) return null;
        return ((hour * 60 + minute) * 60 + second) * 1000 + milli;
    }
};

const Zone = struct {
    sign: ?i64 = null,
    hour: ?i64 = null,
    minute: ?i64 = null,

    fn set(self: *Zone, hours: i64) void {
        self.* = .{ .sign = if (hours < 0) -1 else 1, .hour = @intCast(@abs(hours)), .minute = 0 };
    }

    fn isUtc(self: *const Zone) bool {
        return self.hour == 0 and self.minute == 0;
    }

    fn expects(self: *const Zone, value: i64) bool {
        return self.hour != null and self.minute == null and value <= 59;
    }

    fn offsetMs(self: *const Zone) ?i64 {
        const sign = self.sign orelse return null;
        return sign * ((self.hour orelse 0) * 60 + (self.minute orelse 0)) * 60_000;
    }
};

const Parser = struct {
    scanner: Scanner,
    day: Day = .{},
    time: Time = .{},
    zone: Zone = .{},

    /// The standard's format. `.end` when all of the text was that, `.invalid` when it can be nothing else,
    /// and otherwise the token at which the other rules go on, with what was read so far.
    fn standard(self: *Parser) Token {
        const in = &self.scanner;
        if (in.current.isSign()) {
            const sign = in.next();
            const year = in.current.fixed(6, 999_999) orelse return sign;
            _ = in.next();
            if (sign.isSymbol('-') and year == 0) return sign;
            _ = self.day.add(if (sign.isSymbol('-')) -year else year);
        } else {
            const year = in.current.fixed(4, 9999) orelse return in.next();
            _ = in.next();
            _ = self.day.add(year);
        }
        for ([_]i64{ 12, 31 }) |most| {
            if (!in.skip('-')) break;
            const value = in.current.fixed(2, most) orelse return in.next();
            if (value == 0) return in.next();
            _ = in.next();
            _ = self.day.add(value);
        }

        if (in.current == .word and in.current.word.is == .separator) {
            _ = in.next();
            if (!self.standardTime() or in.current != .end) return .invalid;
        } else if (in.current == .end) {
            // A date alone is in UTC.
            self.zone.set(0);
        } else return in.next();
        self.day.is_iso = true;
        return .end;
    }

    fn standardTime(self: *Parser) bool {
        const in = &self.scanner;
        const hour = in.current.fixed(2, 24) orelse return false;
        _ = in.next();
        _ = self.time.add(hour);
        const most: i64 = if (hour == 24) 0 else 59;
        if (!in.skip(':')) return false;
        _ = self.time.add(in.current.fixed(2, most) orelse return false);
        _ = in.next();
        if (in.skip(':')) {
            _ = self.time.add(in.current.fixed(2, most) orelse return false);
            _ = in.next();
            if (in.skip('.')) {
                if (in.current != .number or (hour == 24 and in.current.number.value > 0)) return false;
                _ = self.time.add(in.next().milliseconds());
            }
        }
        if (in.current == .word and in.current.word.is_z) {
            _ = in.next();
            self.zone.set(0);
        } else if (in.current.isSign()) {
            self.zone.sign = if (in.next().isSymbol('-')) -1 else 1;
            if (in.current.fixed(4, 2359)) |both| {
                self.zone.hour = @divTrunc(both, 100);
                self.zone.minute = @mod(both, 100);
                if (self.zone.minute.? > 59) return false;
            } else {
                self.zone.hour = in.current.fixed(2, 23) orelse return false;
                _ = in.next();
                if (!in.skip(':')) return false;
                self.zone.minute = in.current.fixed(2, 59) orelse return false;
            }
            _ = in.next();
        }
        return true;
    }

    fn number(self: *Parser, value: i64) bool {
        const in = &self.scanner;
        if (in.skip(':')) {
            if (in.skip(':')) {
                if (self.time.count > 0) return false;
                return self.time.add(value) and self.time.add(0);
            }
            if (!self.time.add(value)) return false;
            _ = in.skip('.');
            return true;
        }
        if (in.skip('.') and self.time.expects(value)) {
            _ = self.time.add(value);
            if (in.current != .number) return false;
            self.time.addLast(in.next().milliseconds());
            return true;
        }
        if (self.zone.expects(value)) {
            self.zone.minute = value;
            return true;
        }
        if (self.time.expects(value)) {
            self.time.addLast(value);
            return in.current == .end or in.current == .space or in.current.isSign() or (in.current == .word and in.current.word.is_z);
        }
        if (!self.day.add(value)) return false;
        _ = in.skip('-');
        return true;
    }

    fn offset(self: *Parser, sign: i64) bool {
        const in = &self.scanner;
        self.zone.sign = sign;
        const given = if (in.current == .number) in.next().number else null;
        const value = if (given) |digits| digits.value else 0;
        const width = if (given) |digits| digits.width else 0;
        if (in.current.isSymbol(':')) {
            self.zone.hour = value;
            self.zone.minute = null;
        } else switch (width) {
            1, 2 => {
                self.zone.hour = value;
                self.zone.minute = 0;
            },
            3, 4 => {
                self.zone.hour = @divTrunc(value, 100);
                self.zone.minute = @mod(value, 100);
            },
            else => return false,
        }
        return true;
    }

    fn run(self: *Parser) bool {
        const in = &self.scanner;
        var token = self.standard();
        if (token == .invalid) return false;
        var had_number = self.day.count > 0;
        while (token != .end) : (token = in.next()) switch (token) {
            .number => |digits| {
                had_number = true;
                if (!self.number(digits.value)) return false;
            },
            .word => |word| {
                switch (word.is) {
                    .month => |month| {
                        self.day.named_month = month;
                        _ = in.skip('-');
                        continue;
                    },
                    .half => |hours| if (self.time.count > 0) {
                        self.time.half = hours;
                        continue;
                    },
                    .zone => |hours| if (had_number) {
                        self.zone.set(hours);
                        continue;
                    },
                    else => {},
                }
                // Other words may only come before the numbers, and apart from them.
                if (had_number or in.current == .number) return false;
            },
            .symbol => |symbol| {
                const is_sign = symbol == '+' or symbol == '-';
                if (is_sign and (self.zone.isUtc() or self.time.count > 0)) {
                    if (!self.offset(if (symbol == '-') -1 else 1)) return false;
                    had_number = true;
                } else if ((is_sign or symbol == ')') and had_number) return false;
            },
            else => {},
        };
        return true;
    }
};

/// The days from the epoch to the first of a month.
fn daysFromCivil(year_in: i64, month: i64) i64 {
    const year = year_in - @intFromBool(month <= 2);
    const era = @divFloor(year, 400);
    const of_era = year - era * 400;
    const of_year = @divFloor(153 * (if (month > 2) month - 3 else month + 9) + 2, 5);
    return era * 146097 + of_era * 365 + @divFloor(of_era, 4) - @divFloor(of_era, 100) + of_year - 719468;
}

/// `text` is WTF-8. The caller applies the local zone and the limits of a Date.
pub fn parse(text: []const u8) ?Parsed {
    var parser = Parser{ .scanner = .init(text) };
    if (!parser.run()) return null;
    const days = parser.day.days() orelse return null;
    const in_day = parser.time.ms() orelse return null;
    const offset = parser.zone.offsetMs();
    return .{ .ms = @as(f64, @floatFromInt(days)) * 86_400_000 + @as(f64, @floatFromInt(in_day - (offset orelse 0))), .is_local = offset == null };
}

fn expectParsed(text: []const u8, ms: f64, is_local: bool) !void {
    const parsed = parse(text) orelse return error.NotParsed;
    try std.testing.expectEqual(ms, parsed.ms);
    try std.testing.expectEqual(is_local, parsed.is_local);
}

test "date texts of every common form" {
    const noon = 1798200000000; // 2026-12-25T12:00:00Z
    for ([_][]const u8{
        "2026-12-25T12:00:00Z",             "2026-12-25T14:00+02:00",         "2026-12-25T12:00:00.000000Z",
        "Fri, 25 Dec 2026 12:00:00 GMT",    "Friday, 25-Dec-26 12:00:00 GMT", "Fri Dec 25 12:00:00 GMT 2026",
        "Dec 25 12:00:00 2026 GMT",         "Dec 25, 2026 12:00 PM UTC",      "25 December 2026 07:00 EST",
        "12/25/2026 12:00 Z",               "2026/12/25 12:00 UTC",           "Fri Dec 25 2026 13:00:00 GMT+0100 (CET)",
        "Dec 25, 2026, 12:00:00\u{202F}PM UTC", "2026-12-25 17:30 +0530",
    }) |text| try expectParsed(text, noon, false);
    for ([_][]const u8{ "2026-12-25T12:00", "2026-12-25 12:00:00", "Dec 25, 2026 12:00", "12/25/2026 12:00:00", "12/25/26, 12:00:00 PM" }) |text|
        try expectParsed(text, noon, true);
    try expectParsed("2026-12-25", noon - 43_200_000, false);
    try expectParsed("Dec 25, 2026", noon - 43_200_000, true);
    try expectParsed("2026-1-5", 1767571200000, true);
    try expectParsed("Jan 5", 978652800000, true);
    try expectParsed("Jan 2026", 1767225600000, true);
    // The format that OpenSSL prints: a day of one digit after two spaces.
    try expectParsed("Jul  3 06:50:01 2026 GMT", 1783061401000, false);
    for ([_][]const u8{ "", "x", "Dec", "2026-13-01", "2026-12-25T1:00", "2026-12-25T24:01", "2026-12-25 noon", "25:00 Dec 1", "Dec 25 2026 13:00 PM" }) |text|
        try std.testing.expectEqual(null, parse(text));
}
