const std = @import("std");
const regex = @import("regex");

pub fn compileErrorMessage(reason: regex.CompileErrorReason) []const u8 {
    return switch (reason) {
        .missing_closing_parenthesis => "Invalid regular expression: missing )",
        .missing_character_class_terminator => "Invalid regular expression: missing terminating ] for character class",
        .quantifier_numbers_out_of_order => "Invalid regular expression: numbers out of order in {} quantifier",
        .nothing_to_repeat => "Invalid regular expression: nothing to repeat",
        .trailing_backslash => "Invalid regular expression: \\ at end of pattern",
        .invalid_group_specifier_name => "Invalid regular expression: invalid group specifier name",
        .range_out_of_order_in_character_class => "Invalid regular expression: range out of order in character class",
        .duplicate_group_specifier_name => "Invalid regular expression: duplicate group specifier name",
        .invalid_named_backreference => "Invalid regular expression: invalid \\k<> named backreference",
        .invalid_property_expression => "Invalid regular expression: invalid property expression",
        .invalid_escaped_character_for_unicode_pattern => "Invalid regular expression: invalid escaped character for Unicode pattern",
        .invalid_unicode_escape => "Invalid regular expression: invalid Unicode \\u escape",
        .invalid_unicode_code_point_escape => "Invalid regular expression: invalid Unicode code point \\u{} escape",
        .invalid_octal_escape_for_unicode_pattern => "Invalid regular expression: invalid octal escape for Unicode pattern",
        .invalid_range_in_character_class_for_unicode_pattern => "Invalid regular expression: invalid range in character class for Unicode pattern",
        .invalid_backreference_for_unicode_pattern => "Invalid regular expression: invalid backreference for Unicode pattern",
        .unrecognized_character_after_group_start => "Invalid regular expression: unrecognized character after (?",
        .unmatched_parentheses => "Invalid regular expression: unmatched parentheses",
        .invalid_quantifier => "Invalid regular expression: invalid quantifier",
        .incomplete_quantifier_for_unicode_pattern => "Invalid regular expression: incomplete {} quantifier for Unicode pattern",
        .unmatched_bracket_for_unicode_pattern => "Invalid regular expression: unmatched ] or } bracket for Unicode pattern",
    };
}

fn isLegacyClassEscape(c: u8) bool {
    return switch (c) {
        'd', 'D', 's', 'S', 'w', 'W' => true,
        else => false,
    };
}

pub const NormalizedPattern = struct {
    bytes: []const u8,
    owned: bool,

    pub fn borrowed(bytes: []const u8) NormalizedPattern {
        return .{ .bytes = bytes, .owned = false };
    }

    pub fn deinit(self: NormalizedPattern, allocator: std.mem.Allocator) void {
        if (self.owned) allocator.free(@constCast(self.bytes));
    }
};

const NormalizedSize = struct {
    len: usize,
    changed: bool,
};

const ClassAtom = struct {
    start: usize,
    end: usize,
    is_class_escape: bool,
    is_escaped_hyphen: bool,
    is_raw_hyphen: bool,
};

fn isHexDigit(c: u8) bool {
    return (c >= '0' and c <= '9') or (c >= 'a' and c <= 'f') or (c >= 'A' and c <= 'F');
}

fn scanClassAtom(pattern: []const u8, start: usize) ClassAtom {
    const c = pattern[start];
    if (c == '\\') {
        if (start + 1 >= pattern.len) {
            return .{ .start = start, .end = pattern.len, .is_class_escape = false, .is_escaped_hyphen = false, .is_raw_hyphen = false };
        }
        const next = pattern[start + 1];
        if (next == '-') {
            return .{ .start = start, .end = start + 2, .is_class_escape = false, .is_escaped_hyphen = true, .is_raw_hyphen = false };
        }
        if (isLegacyClassEscape(next)) {
            return .{ .start = start, .end = start + 2, .is_class_escape = true, .is_escaped_hyphen = false, .is_raw_hyphen = false };
        }
        if (next == 'x' and start + 3 < pattern.len and isHexDigit(pattern[start + 2]) and isHexDigit(pattern[start + 3])) {
            return .{ .start = start, .end = start + 4, .is_class_escape = false, .is_escaped_hyphen = false, .is_raw_hyphen = false };
        }
        if (next == 'u' and start + 5 < pattern.len and isHexDigit(pattern[start + 2]) and isHexDigit(pattern[start + 3]) and isHexDigit(pattern[start + 4]) and isHexDigit(pattern[start + 5])) {
            return .{ .start = start, .end = start + 6, .is_class_escape = false, .is_escaped_hyphen = false, .is_raw_hyphen = false };
        }
        if (next == 'c') {
            if (start + 2 < pattern.len and
                ((pattern[start + 2] >= 'a' and pattern[start + 2] <= 'z') or
                    (pattern[start + 2] >= 'A' and pattern[start + 2] <= 'Z') or
                    (pattern[start + 2] >= '0' and pattern[start + 2] <= '9') or
                    pattern[start + 2] == '_'))
            {
                return .{ .start = start, .end = start + 3, .is_class_escape = false, .is_escaped_hyphen = false, .is_raw_hyphen = false };
            }
            // Annex B B.1.4: `\c` not followed by ClassControlLetter parses as
            // a lone literal `\` atom, leaving `c` as the next atom (so e.g.
            // `[\d-\c-z]` preserves the valid `c-z` range).
            return .{ .start = start, .end = start + 1, .is_class_escape = false, .is_escaped_hyphen = false, .is_raw_hyphen = false };
        }
        // Annex B B.1.4 LegacyOctalEscapeSequence inside CharacterClass:
        // \0..\377 (0..3 followed by up to 2 octal digits, or 4..7 followed by up to 1).
        if (next >= '0' and next <= '7') {
            var end = start + 2;
            if (next <= '3') {
                if (end < pattern.len and pattern[end] >= '0' and pattern[end] <= '7') {
                    end += 1;
                    if (end < pattern.len and pattern[end] >= '0' and pattern[end] <= '7') end += 1;
                }
            } else {
                if (end < pattern.len and pattern[end] >= '0' and pattern[end] <= '7') end += 1;
            }
            return .{ .start = start, .end = end, .is_class_escape = false, .is_escaped_hyphen = false, .is_raw_hyphen = false };
        }
        const esc_step: usize = if (next < 0x80) 1 else @min(std.unicode.utf8ByteSequenceLength(next) catch 1, pattern.len - (start + 1));
        return .{ .start = start, .end = start + 1 + esc_step, .is_class_escape = false, .is_escaped_hyphen = false, .is_raw_hyphen = false };
    }
    const step: usize = if (c < 0x80) 1 else @min(std.unicode.utf8ByteSequenceLength(c) catch 1, pattern.len - start);
    return .{
        .start = start,
        .end = start + step,
        .is_class_escape = false,
        .is_escaped_hyphen = false,
        .is_raw_hyphen = c == '-',
    };
}

fn runAnnexBClassPass(pattern: []const u8, out_opt: ?[]u8) error{OutOfMemory}!NormalizedSize {
    var written: usize = 0;
    var changed = false;
    const emit = struct {
        fn slice(out: ?[]u8, w: *usize, bytes: []const u8) error{OutOfMemory}!void {
            if (out) |buf| @memcpy(buf[w.* .. w.* + bytes.len], bytes);
            w.* = std.math.add(usize, w.*, bytes.len) catch return error.OutOfMemory;
        }
    }.slice;

    var i: usize = 0;
    while (i < pattern.len) {
        const c = pattern[i];
        if (c == '\\') {
            const next_step: usize = if (i + 1 < pattern.len)
                (if (pattern[i + 1] < 0x80) 1 else @min(std.unicode.utf8ByteSequenceLength(pattern[i + 1]) catch 1, pattern.len - (i + 1)))
            else
                0;
            const end = i + 1 + next_step;
            try emit(out_opt, &written, pattern[i..end]);
            i = end;
            continue;
        }
        if (c != '[') {
            const step: usize = if (c < 0x80) 1 else @min(std.unicode.utf8ByteSequenceLength(c) catch 1, pattern.len - i);
            try emit(out_opt, &written, pattern[i .. i + step]);
            i += step;
            continue;
        }
        // Enter character class `[` (and optional `^`).
        try emit(out_opt, &written, pattern[i .. i + 1]);
        i += 1;
        if (i < pattern.len and pattern[i] == '^') {
            try emit(out_opt, &written, pattern[i .. i + 1]);
            i += 1;
        }
        var prev_ended_pseudo_range = false;
        while (i < pattern.len and pattern[i] != ']') {
            const atom1 = scanClassAtom(pattern, i);
            const has_range = atom1.end < pattern.len and
                pattern[atom1.end] == '-' and
                atom1.end + 1 < pattern.len and
                pattern[atom1.end + 1] != ']';
            if (has_range) {
                const atom2 = scanClassAtom(pattern, atom1.end + 1);
                if (atom1.is_class_escape or atom2.is_class_escape) {
                    // Annex B pseudo-range: both atoms and `-` are literal union
                    // members; consume `atom2` so a following `-` cannot form a
                    // range with `atom2`.
                    if (atom1.is_escaped_hyphen or (atom1.is_raw_hyphen and prev_ended_pseudo_range)) {
                        try emit(out_opt, &written, "\\x2d");
                        changed = true;
                    } else if (atom1.end == atom1.start + 1 and pattern[atom1.start] == '\\') {
                        try emit(out_opt, &written, "\\\\");
                        changed = true;
                    } else {
                        try emit(out_opt, &written, pattern[atom1.start..atom1.end]);
                    }
                    try emit(out_opt, &written, "\\x2d");
                    changed = true;
                    if (atom2.is_escaped_hyphen or atom2.is_raw_hyphen) {
                        try emit(out_opt, &written, "\\x2d");
                        changed = true;
                    } else if (atom2.end == atom2.start + 1 and pattern[atom2.start] == '\\') {
                        try emit(out_opt, &written, "\\\\");
                        changed = true;
                    } else {
                        try emit(out_opt, &written, pattern[atom2.start..atom2.end]);
                    }
                    prev_ended_pseudo_range = true;
                } else {
                    if (atom1.is_escaped_hyphen or (atom1.is_raw_hyphen and prev_ended_pseudo_range)) {
                        try emit(out_opt, &written, "\\x2d");
                        changed = true;
                    } else if (atom1.end == atom1.start + 1 and pattern[atom1.start] == '\\') {
                        try emit(out_opt, &written, "\\\\");
                        changed = true;
                    } else {
                        try emit(out_opt, &written, pattern[atom1.start..atom1.end]);
                    }
                    try emit(out_opt, &written, "-");
                    if (atom2.is_escaped_hyphen) {
                        try emit(out_opt, &written, "\\x2d");
                        changed = true;
                    } else if (atom2.end == atom2.start + 1 and pattern[atom2.start] == '\\') {
                        try emit(out_opt, &written, "\\\\");
                        changed = true;
                    } else {
                        try emit(out_opt, &written, pattern[atom2.start..atom2.end]);
                    }
                    prev_ended_pseudo_range = false;
                }
                i = atom2.end;
            } else {
                const followed_by_class_escape = atom1.is_raw_hyphen and
                    atom1.end + 1 < pattern.len and
                    pattern[atom1.end] == '\\' and
                    isLegacyClassEscape(pattern[atom1.end + 1]);
                if (atom1.is_escaped_hyphen or (atom1.is_raw_hyphen and (prev_ended_pseudo_range or followed_by_class_escape))) {
                    try emit(out_opt, &written, "\\x2d");
                    changed = true;
                } else if (atom1.end == atom1.start + 1 and pattern[atom1.start] == '\\') {
                    try emit(out_opt, &written, "\\\\");
                    changed = true;
                } else {
                    try emit(out_opt, &written, pattern[atom1.start..atom1.end]);
                }
                prev_ended_pseudo_range = false;
                i = atom1.end;
            }
        }
        if (i < pattern.len and pattern[i] == ']') {
            try emit(out_opt, &written, pattern[i .. i + 1]);
            i += 1;
        }
    }
    return .{ .len = written, .changed = changed };
}

/// Annex B permits non-Unicode character class "ranges" where one side is a
/// class escape, treating the `-` as a literal union member. zig-regex rejects
/// those as invalid ranges, so compile an equivalent pattern with `\x2d`.
pub fn normalizeAnnexBClassRanges(allocator: std.mem.Allocator, pattern: []const u8) !NormalizedPattern {
    const size = try runAnnexBClassPass(pattern, null);
    if (!size.changed) return .borrowed(pattern);

    const out = try allocator.alloc(u8, size.len);
    errdefer allocator.free(out);
    const written = try runAnnexBClassPass(pattern, out);
    std.debug.assert(written.len == out.len);
    return .{ .bytes = out, .owned = true };
}

test "Annex B class normalization borrows unchanged source and owns one exact rewrite" {
    var no_memory: [0]u8 = .{};
    var fixed = std.heap.FixedBufferAllocator.init(&no_memory);
    const unchanged_source = "literal-(?:[a-z]+|\\d{2,4})";
    const unchanged = try normalizeAnnexBClassRanges(fixed.allocator(), unchanged_source);
    try std.testing.expect(!unchanged.owned);
    try std.testing.expectEqual(@intFromPtr(unchanged_source.ptr), @intFromPtr(unchanged.bytes.ptr));

    var measured = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const rewritten = try normalizeAnnexBClassRanges(measured.allocator(), "[\\d-a][a-\\s][\\--z]");
    defer rewritten.deinit(measured.allocator());
    try std.testing.expect(rewritten.owned);
    try std.testing.expectEqualStrings("[\\d\\x2da][a\\x2d\\s][\\x2d-z]", rewritten.bytes);
    try std.testing.expectEqual(@as(usize, 1), measured.allocations);
    try std.testing.expectEqual(rewritten.bytes.len, measured.allocated_bytes);

    var no_rewrite_memory: [0]u8 = .{};
    var no_rewrite = std.heap.FixedBufferAllocator.init(&no_rewrite_memory);
    try std.testing.expectError(error.OutOfMemory, normalizeAnnexBClassRanges(no_rewrite.allocator(), "[\\d-a]"));
}

test "Annex B class normalization consumes multi-byte UTF-8, octal, and ClassControlLetter atoms" {
    const a = std.testing.allocator;

    // Multi-byte UTF-8 atom2 (`é`) must be consumed whole so `-ÿ` stays a literal hyphen.
    const utf8_pseudo = try normalizeAnnexBClassRanges(a, "[\\d-é-ÿ]");
    defer utf8_pseudo.deinit(a);
    try std.testing.expect(utf8_pseudo.owned);
    try std.testing.expectEqualStrings("[\\d\\x2dé\\x2dÿ]", utf8_pseudo.bytes);

    // Annex B octal escape `\012` as atom2 must be consumed whole so `-z` is not a range.
    const oct_pseudo = try normalizeAnnexBClassRanges(a, "[\\d-\\012-z]");
    defer oct_pseudo.deinit(a);
    try std.testing.expect(oct_pseudo.owned);
    try std.testing.expectEqualStrings("[\\d\\x2d\\012\\x2dz]", oct_pseudo.bytes);

    // Annex B ClassControlLetter `\c0` and `\c_` must be consumed as single atoms.
    const ctrl_pseudo = try normalizeAnnexBClassRanges(a, "[\\d-\\c0-z][\\d-\\c_-z]");
    defer ctrl_pseudo.deinit(a);
    try std.testing.expect(ctrl_pseudo.owned);
    try std.testing.expectEqualStrings("[\\d\\x2d\\c0\\x2dz][\\d\\x2d\\c_\\x2dz]", ctrl_pseudo.bytes);
}
