//! Lists as Intl.ListFormat and Intl.DurationFormat write them, after ICU's ListFormatter.
const std = @import("std");
const cldr = @import("cldr_dates.zig");

const Oom = std.mem.Allocator.Error;

pub const Part = union(enum) {
    literal: []const u8,
    /// An index into the items.
    item: usize,
};

/// The items of a list in order, with what stands around them.
pub fn join(allocator: std.mem.Allocator, locale: cldr.Locale, kind: cldr.Locale.ListKind, style: cldr.Style, items: []const []const u8) Oom![]const Part {
    var parts: std.ArrayListUnmanaged(Part) = .empty;
    if (items.len == 0) return parts.items;
    // Each pattern takes the list so far for {0}, so its text goes around that.
    var before: std.ArrayListUnmanaged(u8) = .empty;
    try parts.append(allocator, .{ .item = 0 });
    for (items[1..], 1..) |item, i| {
        const last = i == items.len - 1;
        const pattern = try locale.listPattern(kind, style, if (items.len == 2) .pair else if (last) .end else if (i == 1) .start else .middle);
        const list_at = std.mem.indexOf(u8, pattern, "{0}").?;
        const item_at = std.mem.indexOf(u8, pattern, "{1}").?;
        try before.insertSlice(allocator, 0, pattern[0..list_at]);
        const between = pattern[list_at + 3 .. item_at];
        try addLiteral(allocator, &parts, if (last) try euphonic(allocator, locale, between, items[i - 1], item) else between);
        try parts.append(allocator, .{ .item = i });
        try addLiteral(allocator, &parts, pattern[item_at + 3 ..]);
    }
    if (before.items.len != 0) try parts.insert(allocator, 0, .{ .literal = before.items });
    return parts.items;
}

fn addLiteral(allocator: std.mem.Allocator, parts: *std.ArrayListUnmanaged(Part), text: []const u8) Oom!void {
    if (text.len == 0) return;
    const last = &parts.items[parts.items.len - 1];
    switch (last.*) {
        .literal => |before| last.* = .{ .literal = try std.mem.concat(allocator, u8, &.{ before, text }) },
        .item => try parts.append(allocator, .{ .literal = text }),
    }
}

/// The last connector, in the form that it takes between the sounds or scripts of the items around it.
fn euphonic(allocator: std.mem.Allocator, locale: cldr.Locale, connector: []const u8, previous: []const u8, next: []const u8) Oom![]const u8 {
    const language = locale.tag[0 .. std.mem.indexOfScalar(u8, locale.tag, '-') orelse locale.tag.len];
    if (std.mem.eql(u8, language, "es")) {
        if (std.mem.eql(u8, connector, " y ") and startsWithI(next)) return " e ";
        if (std.mem.eql(u8, connector, " o ") and startsWithO(next)) return " u ";
    } else if (std.mem.eql(u8, language, "he") and std.mem.eql(u8, connector, " ו") and next.len != 0) {
        const char = firstChar(next);
        // The Hebrew block and its presentation forms
        const is_hebrew = (char >= 0x591 and char <= 0x5f4) or (char >= 0xfb1d and char <= 0xfb4f);
        if (!is_hebrew) return std.mem.concat(allocator, u8, &.{ connector, "-" });
    } else if (std.mem.eql(u8, language, "th") and connector.len != 0) {
        // Thai is written without spaces, but not next to another script.
        const before = if (isThai(connector) and previous.len != 0 and !isThai(lastChar(previous))) " " else "";
        const after = if (isThai(lastChar(connector)) and next.len != 0 and !isThai(next)) " " else "";
        return std.mem.concat(allocator, u8, &.{ before, connector, after });
    }
    return connector;
}

/// Whether the text begins with a Thai character.
fn isThai(text: []const u8) bool {
    return switch (firstChar(text)) {
        0xe01...0xe3a, 0xe40...0xe5b => true,
        else => false,
    };
}

fn lastChar(text: []const u8) []const u8 {
    var at = text.len - 1;
    while (at > 0 and text[at] & 0xc0 == 0x80) at -= 1;
    return text[at..];
}

fn startsWithI(word: []const u8) bool {
    if (std.ascii.startsWithIgnoreCase(word, "i")) return true;
    if (!std.ascii.startsWithIgnoreCase(word, "hi")) return false;
    return word.len == 2 or (std.ascii.toLower(word[2]) != 'a' and std.ascii.toLower(word[2]) != 'e');
}

fn startsWithO(word: []const u8) bool {
    if (std.ascii.startsWithIgnoreCase(word, "o") or std.ascii.startsWithIgnoreCase(word, "ho") or std.mem.startsWith(u8, word, "8")) return true;
    return std.mem.startsWith(u8, word, "11") and (word.len == 2 or word[2] == ' ');
}

fn firstChar(text: []const u8) u21 {
    const len = std.unicode.utf8ByteSequenceLength(text[0]) catch return 0;
    if (len > text.len) return 0;
    return std.unicode.wtf8Decode(text[0..len]) catch 0;
}

/// Whether an item has letters that are written against the direction of the locale, and so is set apart by `isolate`.
pub fn needsIsolation(locale: cldr.Locale, item: []const u8) Oom!bool {
    const opposite: cldr.Direction = if (try locale.isRightToLeft()) .left_to_right else .right_to_left;
    var rest = item;
    while (rest.len != 0) {
        const len = @min(std.unicode.utf8ByteSequenceLength(rest[0]) catch 1, rest.len);
        if (cldr.directionOf(firstChar(rest)) == opposite) return true;
        rest = rest[len..];
    }
    return false;
}

/// `item` between the characters FIRST STRONG ISOLATE and POP DIRECTIONAL ISOLATE where it needs them.
pub fn isolate(allocator: std.mem.Allocator, locale: cldr.Locale, item: []const u8) Oom![]const u8 {
    return if (try needsIsolation(locale, item)) std.mem.concat(allocator, u8, &.{ "\u{2068}", item, "\u{2069}" }) else item;
}

fn expectList(expected: []const u8, tag: []const u8, kind: cldr.Locale.ListKind, style: cldr.Style, items: []const []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const locale = (try cldr.locale(tag)).?;
    var out: std.ArrayListUnmanaged(u8) = .empty;
    for (try join(allocator, locale, kind, style, items)) |part| try out.appendSlice(allocator, switch (part) {
        .literal => |text| text,
        .item => |i| try isolate(allocator, locale, items[i]),
    });
    try std.testing.expectEqualStrings(expected, out.items);
}

test "intl_lists joins items as each locale does" {
    try expectList("a, b, and c", "en", .conjunction, .long, &.{ "a", "b", "c" });
    try expectList("a, b und c", "de", .conjunction, .long, &.{ "a", "b", "c" });
    try expectList("a", "de", .conjunction, .long, &.{"a"});
    try expectList("a、b或c", "zh", .disjunction, .long, &.{ "a", "b", "c" });
    try expectList("a e iglesia", "es", .conjunction, .long, &.{ "a", "iglesia" });
    try expectList("a y hielo", "es", .conjunction, .long, &.{ "a", "hielo" });
    try expectList("a, b u 11 x", "es-MX", .disjunction, .long, &.{ "a", "b", "11 x" });
    try expectList("ก ข และ b", "th", .conjunction, .long, &.{ "ก", "ข", "b" });
    try expectList("กและข", "th", .conjunction, .long, &.{ "ก", "ข" });
    try expectList("กหรือ b", "th", .disjunction, .short, &.{ "ก", "b" });
    try expectList("ก และ ข", "th", .unit, .long, &.{ "ก", "ข" });
}

test "intl_lists sets items of the other direction apart" {
    try expectList("ב, ג וד", "he", .conjunction, .long, &.{ "ב", "ג", "ד" });
    try expectList("\u{2068}a\u{2069} ו-\u{2068}c\u{2069}", "he", .conjunction, .long, &.{ "a", "c" });
    try expectList("1 and \u{2068}ב\u{2069}", "en", .conjunction, .long, &.{ "1", "ב" });
}
