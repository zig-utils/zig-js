//! GENERATED from CLDR-JSON revision a79b499916d486dca4b0f74fe423ea457705fdd9.
//! Do not edit by hand; see tools/gen_dn.ts. Locale-indexed immutable
//! Intl.DisplayNames data and composition patterns stored in a zero-relocation
//! packed binary (`intl_displaynames_data.bin`).

const std = @import("std");

const blob = @embedFile("intl_displaynames_data.bin");
const header_size: usize = 48;
const locale_record_size: usize = 24 + 19 * 8; // 176 bytes
const entry_size: usize = 12;

comptime {
    if (blob.len < header_size or !std.mem.eql(u8, blob[0..8], "ZJSDN001")) {
        @compileError("invalid intl_displaynames_data.bin header");
    }
    const expected_strings_off = header_size + locales_len * locale_record_size + entry_count * entry_size;
    if (strings_offset != expected_strings_off or strings_offset + strings_len != blob.len) {
        @compileError("corrupt intl_displaynames_data.bin section bounds");
    }
}

fn readU16(off: usize) u16 {
    return std.mem.readInt(u16, blob[off..][0..2], .little);
}

fn readU32(off: usize) u32 {
    return std.mem.readInt(u32, blob[off..][0..4], .little);
}

pub const locales_len: usize = readU32(8);
const entry_count: usize = readU32(12);
const entries_offset: usize = header_size + locales_len * locale_record_size;
const strings_offset: usize = readU32(40);
const strings_len: usize = readU32(44);

inline fn stringSlice(off: u32, len: u16) []const u8 {
    return blob[strings_offset + off ..][0..len];
}

pub const Entry = struct {
    code: []const u8,
    name: []const u8,
};

pub const Table = struct {
    start: u32,
    len: u32,

    pub inline fn at(self: Table, index: usize) Entry {
        std.debug.assert(index < self.len);
        const pos = entries_offset + (@as(usize, self.start) + index) * entry_size;
        return .{
            .code = stringSlice(readU32(pos), readU16(pos + 8)),
            .name = stringSlice(readU32(pos + 4), readU16(pos + 10)),
        };
    }

    pub fn lookup(self: Table, code: []const u8) ?[]const u8 {
        var lo: usize = 0;
        var hi: usize = self.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const pos = entries_offset + (@as(usize, self.start) + mid) * entry_size;
            const entry_code = stringSlice(readU32(pos), readU16(pos + 8));
            const ord = std.mem.order(u8, entry_code, code);
            if (ord == .eq) return stringSlice(readU32(pos + 4), readU16(pos + 10));
            if (ord == .lt) lo = mid + 1 else hi = mid;
        }
        return null;
    }
};

pub const LocaleData = struct {
    locale: []const u8,
    locale_pattern: []const u8,
    locale_separator: []const u8,
    languages_long: Table,
    languages_short: Table,
    languages_narrow: Table,
    regions_long: Table,
    regions_short: Table,
    regions_narrow: Table,
    scripts_long: Table,
    scripts_short: Table,
    scripts_narrow: Table,
    variants_long: Table,
    variants_short: Table,
    variants_narrow: Table,
    currencies_long: Table,
    currencies_short: Table,
    currencies_narrow: Table,
    calendars_long: Table,
    date_fields_long: Table,
    date_fields_short: Table,
    date_fields_narrow: Table,
};

pub const en_currencies_long = Table{ .start = readU32(16), .len = readU32(20) };
pub const en_regions_short = Table{ .start = readU32(24), .len = readU32(28) };
pub const language_aliases = Table{ .start = readU32(32), .len = readU32(36) };

inline fn readTable(off: usize) Table {
    return .{ .start = readU32(off), .len = readU32(off + 4) };
}

pub fn localeNameAt(index: usize) []const u8 {
    std.debug.assert(index < locales_len);
    const rec = header_size + index * locale_record_size;
    return stringSlice(readU32(rec), readU16(rec + 4));
}

pub fn localeAt(index: usize) LocaleData {
    std.debug.assert(index < locales_len);
    const rec = header_size + index * locale_record_size;
    return .{
        .locale = stringSlice(readU32(rec), readU16(rec + 4)),
        .locale_pattern = stringSlice(readU32(rec + 8), readU16(rec + 12)),
        .locale_separator = stringSlice(readU32(rec + 16), readU16(rec + 20)),
        .languages_long = readTable(rec + 24 + 0 * 8),
        .languages_short = readTable(rec + 24 + 1 * 8),
        .languages_narrow = readTable(rec + 24 + 2 * 8),
        .regions_long = readTable(rec + 24 + 3 * 8),
        .regions_short = readTable(rec + 24 + 4 * 8),
        .regions_narrow = readTable(rec + 24 + 5 * 8),
        .scripts_long = readTable(rec + 24 + 6 * 8),
        .scripts_short = readTable(rec + 24 + 7 * 8),
        .scripts_narrow = readTable(rec + 24 + 8 * 8),
        .variants_long = readTable(rec + 24 + 9 * 8),
        .variants_short = readTable(rec + 24 + 10 * 8),
        .variants_narrow = readTable(rec + 24 + 11 * 8),
        .currencies_long = readTable(rec + 24 + 12 * 8),
        .currencies_short = readTable(rec + 24 + 13 * 8),
        .currencies_narrow = readTable(rec + 24 + 14 * 8),
        .calendars_long = readTable(rec + 24 + 15 * 8),
        .date_fields_long = readTable(rec + 24 + 16 * 8),
        .date_fields_short = readTable(rec + 24 + 17 * 8),
        .date_fields_narrow = readTable(rec + 24 + 18 * 8),
    };
}
