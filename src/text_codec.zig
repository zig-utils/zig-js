//! Revision-pinned native TextCodec fallback used by the Home/Bun private ABI.
//!
//! The pinned consumer deliberately handles UTF-8, UTF-16, and Latin-1 outside
//! this boundary. This registry therefore mirrors only its remaining Encoding
//! Standard codecs and keeps incremental decoder state in an opaque record.

const std = @import("std");
const tables = @import("text_codec_tables.zig");

const SimdVec = @Vector(16, u8);
const SimdMask = @Vector(16, bool);
const ascii_high_bit: SimdVec = @splat(0x80);
const zero_vec: SimdVec = @splat(0);

/// Returns the length of the leading pure-ASCII (`< 0x80`) prefix using
/// 16-byte SIMD chunks before finishing any tail bytes scalar.
fn asciiPrefixLen(slice: []const u8) usize {
    var i: usize = 0;
    while (i + 16 <= slice.len) : (i += 16) {
        const chunk: SimdVec = slice[i..][0..16].*;
        const non_ascii: SimdMask = (chunk & ascii_high_bit) != zero_vec;
        const mask: u16 = @bitCast(non_ascii);
        if (mask != 0) return i + @ctz(mask);
    }
    while (i < slice.len and slice[i] < 0x80) : (i += 1) {}
    return i;
}

/// Counts bytes with the high bit set (`>= 0x80`) using 16-byte SIMD chunks.
fn countNonAscii(slice: []const u8) usize {
    var i: usize = 0;
    var count: usize = 0;
    while (i + 16 <= slice.len) : (i += 16) {
        const chunk: SimdVec = slice[i..][0..16].*;
        const non_ascii: SimdMask = (chunk & ascii_high_bit) != zero_vec;
        const mask: u16 = @bitCast(non_ascii);
        count += @popCount(mask);
    }
    while (i < slice.len) : (i += 1) {
        if (slice[i] >= 0x80) count += 1;
    }
    return count;
}

/// Returns the length of the leading ISO-2022-JP `.ascii`-state pass-through
/// run: bytes `< 0x80` excluding ESC (`0x1b`), SO (`0x0e`), and SI (`0x0f`).
fn iso2022AsciiRunLen(slice: []const u8) usize {
    const esc_vec: SimdVec = @splat(0x1b);
    const so_vec: SimdVec = @splat(0x0e);
    const si_vec: SimdVec = @splat(0x0f);
    var i: usize = 0;
    while (i + 16 <= slice.len) : (i += 16) {
        const chunk: SimdVec = slice[i..][0..16].*;
        const m_hi: u16 = @bitCast((chunk & ascii_high_bit) != zero_vec);
        const m_esc: u16 = @bitCast(chunk == esc_vec);
        const m_so: u16 = @bitCast(chunk == so_vec);
        const m_si: u16 = @bitCast(chunk == si_vec);
        const mask = m_hi | m_esc | m_so | m_si;
        if (mask != 0) return i + @ctz(mask);
    }
    while (i < slice.len) : (i += 1) {
        const b = slice[i];
        if (b >= 0x80 or b == 0x1b or b == 0x0e or b == 0x0f) break;
    }
    return i;
}

pub const Encoding = enum {
    x_user_defined,
    replacement,
    big5,
    euc_jp,
    shift_jis,
    euc_kr,
    iso_2022_jp,
    gbk,
    gb18030,
    iso_8859_3,
    iso_8859_6,
    iso_8859_7,
    iso_8859_8,
    iso_8859_8_i,
    windows_874,
    windows_1253,
    windows_1255,
    windows_1257,
    koi8_u,
    ibm866,

    pub fn canonicalName(self: Encoding) []const u8 {
        return switch (self) {
            .x_user_defined => "x-user-defined",
            .replacement => "replacement",
            .big5 => "Big5",
            .euc_jp => "EUC-JP",
            .shift_jis => "Shift_JIS",
            .euc_kr => "EUC-KR",
            .iso_2022_jp => "ISO-2022-JP",
            .gbk => "GBK",
            .gb18030 => "gb18030",
            .iso_8859_3 => "ISO-8859-3",
            .iso_8859_6 => "ISO-8859-6",
            .iso_8859_7 => "ISO-8859-7",
            .iso_8859_8 => "ISO-8859-8",
            .iso_8859_8_i => "ISO-8859-8-I",
            .windows_874 => "windows-874",
            .windows_1253 => "windows-1253",
            .windows_1255 => "windows-1255",
            .windows_1257 => "windows-1257",
            .koi8_u => "KOI8-U",
            .ibm866 => "IBM866",
        };
    }
};

const AliasGroup = struct {
    encoding: Encoding,
    aliases: []const []const u8,
};

const alias_groups = [_]AliasGroup{
    .{ .encoding = .x_user_defined, .aliases = &.{"x-user-defined"} },
    .{ .encoding = .replacement, .aliases = &.{ "replacement", "csiso2022kr", "hz-gb-2312", "iso-2022-cn", "iso-2022-cn-ext", "iso-2022-kr" } },
    .{ .encoding = .big5, .aliases = &.{ "Big5", "big5-hkscs", "cn-big5", "csbig5", "x-x-big5" } },
    .{ .encoding = .euc_jp, .aliases = &.{ "EUC-JP", "cseucpkdfmtjapanese", "x-euc-jp" } },
    .{ .encoding = .shift_jis, .aliases = &.{ "Shift_JIS", "csshiftjis", "ms932", "ms_kanji", "shift-jis", "sjis", "windows-31j", "x-sjis" } },
    .{ .encoding = .euc_kr, .aliases = &.{ "EUC-KR", "cseuckr", "csksc56011987", "iso-ir-149", "korean", "ks_c_5601-1987", "ks_c_5601-1989", "ksc5601", "ksc_5601", "windows-949", "x-windows-949", "x-uhc" } },
    .{ .encoding = .iso_2022_jp, .aliases = &.{ "ISO-2022-JP", "csiso2022jp" } },
    .{ .encoding = .gbk, .aliases = &.{ "GBK", "chinese", "csgb2312", "csiso58gb231280", "gb2312", "gb_2312", "gb_2312-80", "iso-ir-58", "x-gbk", "cn-gb", "csgb231280", "x-euc-cn", "euc-cn", "cp936", "ms936", "gb2312-1980", "windows-936", "windows-936-2000" } },
    .{ .encoding = .gb18030, .aliases = &.{ "gb18030", "ibm-1392", "windows-54936" } },
    .{ .encoding = .iso_8859_3, .aliases = &.{ "ISO-8859-3", "csisolatin3", "iso-ir-109", "iso8859-3", "iso88593", "iso_8859-3", "iso_8859-3:1988", "l3", "latin3" } },
    .{ .encoding = .iso_8859_6, .aliases = &.{ "ISO-8859-6", "arabic", "asmo-708", "csiso88596e", "csiso88596i", "csisolatinarabic", "ecma-114", "iso-8859-6-e", "iso-8859-6-i", "iso-ir-127", "iso8859-6", "iso88596", "iso_8859-6", "iso_8859-6:1987" } },
    .{ .encoding = .iso_8859_7, .aliases = &.{ "ISO-8859-7", "csisolatingreek", "ecma-118", "elot_928", "greek", "greek8", "iso-ir-126", "iso8859-7", "iso88597", "iso_8859-7", "iso_8859-7:1987", "sun_eu_greek" } },
    .{ .encoding = .iso_8859_8, .aliases = &.{ "ISO-8859-8", "csiso88598e", "csisolatinhebrew", "hebrew", "iso-8859-8-e", "iso-ir-138", "iso8859-8", "iso88598", "iso_8859-8", "iso_8859-8:1988", "visual" } },
    .{ .encoding = .iso_8859_8_i, .aliases = &.{ "ISO-8859-8-I", "csiso88598i", "logical" } },
    .{ .encoding = .windows_874, .aliases = &.{ "windows-874", "dos-874", "iso-8859-11", "iso8859-11", "iso885911", "tis-620" } },
    .{ .encoding = .windows_1253, .aliases = &.{ "windows-1253", "cp1253", "x-cp1253" } },
    .{ .encoding = .windows_1255, .aliases = &.{ "windows-1255", "cp1255", "x-cp1255" } },
    .{ .encoding = .windows_1257, .aliases = &.{ "windows-1257", "cp1257", "x-cp1257" } },
    .{ .encoding = .koi8_u, .aliases = &.{ "KOI8-U", "koi8-ru" } },
    .{ .encoding = .ibm866, .aliases = &.{ "IBM866", "866", "cp866", "csibm866" } },
};

const AliasSlot = struct {
    key: []const u8 = "",
    encoding: Encoding = .x_user_defined,
};

const alias_table_len: usize = 512;
const alias_table_mask: usize = alias_table_len - 1;

const alias_bounds = blk: {
    @setEvalBranchQuota(20000);
    var min_len: usize = std.math.maxInt(usize);
    var max_len: usize = 0;
    for (alias_groups) |group| {
        for (group.aliases) |alias| {
            min_len = @min(min_len, alias.len);
            max_len = @max(max_len, alias.len);
        }
    }
    break :blk .{ .min = min_len, .max = max_len };
};

inline fn fnv1aLower(bytes: []const u8) u32 {
    var h: u32 = 2166136261;
    for (bytes) |b| {
        h = (h ^ b) *% 16777619;
    }
    return h;
}

const alias_table: [alias_table_len]AliasSlot = blk: {
    @setEvalBranchQuota(100000);
    var table: [alias_table_len]AliasSlot = @splat(.{});
    var count: usize = 0;
    for (alias_groups) |group| {
        for (group.aliases) |alias| {
            var lower_buf: [alias.len]u8 = undefined;
            for (alias, 0..) |ch, k| {
                if (!std.ascii.isAscii(ch)) @compileError("non-ASCII alias in text_codec");
                lower_buf[k] = std.ascii.toLower(ch);
            }
            const lower_key = lower_buf;
            const key_slice: []const u8 = &lower_key;
            var idx: usize = fnv1aLower(key_slice) & alias_table_mask;
            while (table[idx].key.len != 0) : (idx = (idx + 1) & alias_table_mask) {
                if (std.mem.eql(u8, table[idx].key, key_slice)) {
                    @compileError("duplicate alias in text_codec alias_groups");
                }
            }
            table[idx] = .{ .key = key_slice, .encoding = group.encoding };
            count += 1;
        }
    }
    if (count * 2 >= alias_table_len) @compileError("text_codec alias_table load factor >= 50%");
    break :blk table;
};

/// The pinned registry rejects empty/non-ASCII labels and caps labels at 63
/// bytes before performing ASCII-only case folding. It does not trim input.
pub fn canonicalEncoding(label: []const u8) ?Encoding {
    if (label.len < alias_bounds.min or label.len > alias_bounds.max) return null;
    var lower: [alias_bounds.max]u8 = undefined;
    var h: u32 = 2166136261;
    for (label, 0..) |byte, k| {
        if ((byte & 0x80) != 0) return null;
        const folded = if (byte >= 'A' and byte <= 'Z') byte | 0x20 else byte;
        lower[k] = folded;
        h = (h ^ folded) *% 16777619;
    }
    const needle = lower[0..label.len];
    var idx: usize = h & alias_table_mask;
    while (true) {
        const slot = alias_table[idx];
        if (slot.key.len == 0) return null;
        if (slot.key.len == needle.len and std.mem.eql(u8, slot.key, needle)) {
            return slot.encoding;
        }
        idx = (idx + 1) & alias_table_mask;
    }
}

pub const DecodeResult = struct {
    bytes: []u8,
    saw_error: bool,

    pub fn deinit(self: DecodeResult, allocator: std.mem.Allocator) void {
        if (self.bytes.len > 0) allocator.free(self.bytes);
    }
};

const Iso2022State = enum(u3) {
    ascii,
    roman,
    katakana,
    lead_byte,
    trail_byte,
    escape_start,
    escape,
};

pub const Codec = struct {
    encoding: Encoding,
    replacement_sent: bool = false,
    jis0212: bool = false,
    iso_state: Iso2022State = .ascii,
    iso_output_state: Iso2022State = .ascii,
    iso_output: bool = false,
    iso_second_prepended: ?u8 = null,
    gb_first: u8 = 0,
    gb_second: u8 = 0,
    gb_third: u8 = 0,
    lead: u8 = 0,
    prepended: ?u8 = null,

    pub fn init(encoding: Encoding) Codec {
        return .{ .encoding = encoding };
    }

    pub fn deinit(self: *Codec) void {
        _ = self;
    }

    pub fn decode(
        self: *Codec,
        allocator: std.mem.Allocator,
        data: []const u8,
        flush: bool,
        stop_on_error: bool,
    ) error{OutOfMemory}!DecodeResult {
        return switch (self.encoding) {
            .x_user_defined => self.decodeUserDefined(allocator, data),
            .replacement => self.decodeReplacement(allocator, data),
            .iso_8859_3,
            .iso_8859_6,
            .iso_8859_7,
            .iso_8859_8,
            .iso_8859_8_i,
            .windows_874,
            .windows_1253,
            .windows_1255,
            .windows_1257,
            .koi8_u,
            .ibm866,
            => self.decodeSingleByte(allocator, data, stop_on_error),
            .iso_2022_jp => self.decodeIso2022Jp(allocator, data, flush, stop_on_error),
            .gbk, .gb18030 => self.decodeGb(allocator, data, flush, stop_on_error),
            .big5, .euc_jp, .shift_jis, .euc_kr => self.decodeCommon(allocator, data, flush, stop_on_error),
        };
    }

    fn decodeUserDefined(
        self: *Codec,
        allocator: std.mem.Allocator,
        data: []const u8,
    ) error{OutOfMemory}!DecodeResult {
        _ = self;
        if (data.len == 0) return .{ .bytes = &.{}, .saw_error = false };
        const prefix = asciiPrefixLen(data);
        if (prefix == data.len) {
            return .{ .bytes = try allocator.dupe(u8, data), .saw_error = false };
        }
        // Every non-ASCII byte maps to U+F780..U+F7FF, which is always 3 UTF-8 bytes.
        const non_ascii = countNonAscii(data[prefix..]);
        const extra = std.math.mul(usize, non_ascii, 2) catch return error.OutOfMemory;
        const out_len = std.math.add(usize, data.len, extra) catch return error.OutOfMemory;
        const buf = try allocator.alloc(u8, out_len);
        @memcpy(buf[0..prefix], data[0..prefix]);
        var i: usize = prefix;
        var w: usize = prefix;
        while (i < data.len) {
            const byte = data[i];
            if (byte < 0x80) {
                const run = asciiPrefixLen(data[i..]);
                @memcpy(buf[w .. w + run], data[i .. i + run]);
                w += run;
                i += run;
            } else {
                // Direct UTF-8 encoding of 0xF700 | byte (0x80..0xFF):
                // 1110_1111 1001_11xx 10xx_xxxx where high 2 bits of byte are 10 or 11.
                buf[w] = 0xef;
                buf[w + 1] = 0x9c | (byte >> 6);
                buf[w + 2] = 0x80 | (byte & 0x3f);
                w += 3;
                i += 1;
            }
        }
        std.debug.assert(w == out_len);
        return .{ .bytes = buf, .saw_error = false };
    }

    fn decodeReplacement(
        self: *Codec,
        allocator: std.mem.Allocator,
        data: []const u8,
    ) error{OutOfMemory}!DecodeResult {
        // WHATWG Encoding §14.1: end-of-queue (empty input) finishes cleanly
        // without emitting U+FFFD or flagging an error (even in fatal mode).
        // Non-empty calls after the first preserve WebKit/Home `TextCodecReplacement`
        // semantics: return empty string with `saw_error = true`.
        if (data.len == 0) return .{ .bytes = &.{}, .saw_error = false };
        if (self.replacement_sent) return .{ .bytes = &.{}, .saw_error = true };
        self.replacement_sent = true;
        return .{ .bytes = try allocator.dupe(u8, "\xef\xbf\xbd"), .saw_error = true };
    }

    fn finish(out: *std.ArrayList(u8), allocator: std.mem.Allocator, saw_error: bool) error{OutOfMemory}!DecodeResult {
        return .{ .bytes = try out.toOwnedSlice(allocator), .saw_error = saw_error };
    }

    inline fn appendCodePointAssumeCapacity(out: *std.ArrayList(u8), code_point: u21) void {
        if (code_point < 0x80) {
            out.appendAssumeCapacity(@intCast(code_point));
        } else if (code_point < 0x800) {
            out.appendSliceAssumeCapacity(&.{
                @intCast(0xc0 | (code_point >> 6)),
                @intCast(0x80 | (code_point & 0x3f)),
            });
        } else if (code_point < 0x10000) {
            out.appendSliceAssumeCapacity(&.{
                @intCast(0xe0 | (code_point >> 12)),
                @intCast(0x80 | ((code_point >> 6) & 0x3f)),
                @intCast(0x80 | (code_point & 0x3f)),
            });
        } else {
            out.appendSliceAssumeCapacity(&.{
                @intCast(0xf0 | (code_point >> 18)),
                @intCast(0x80 | ((code_point >> 12) & 0x3f)),
                @intCast(0x80 | ((code_point >> 6) & 0x3f)),
                @intCast(0x80 | (code_point & 0x3f)),
            });
        }
    }

    fn appendCodePoint(out: *std.ArrayList(u8), allocator: std.mem.Allocator, code_point: u21) error{OutOfMemory}!void {
        try out.ensureUnusedCapacity(allocator, 4);
        appendCodePointAssumeCapacity(out, code_point);
    }

    fn appendReplacement(out: *std.ArrayList(u8), allocator: std.mem.Allocator) error{OutOfMemory}!void {
        try appendCodePoint(out, allocator, 0xfffd);
    }

    fn singleByteTable(self: *const Codec) u4 {
        return switch (self.encoding) {
            .iso_8859_3 => 0,
            .iso_8859_6 => 1,
            .iso_8859_7 => 2,
            .iso_8859_8, .iso_8859_8_i => 3,
            .windows_874 => 4,
            .windows_1253 => 5,
            .windows_1255 => 6,
            .windows_1257 => 7,
            .koi8_u => 8,
            .ibm866 => 9,
            else => unreachable,
        };
    }

    fn decodeSingleByte(
        self: *Codec,
        allocator: std.mem.Allocator,
        data: []const u8,
        stop_on_error: bool,
    ) error{OutOfMemory}!DecodeResult {
        if (data.len == 0) return .{ .bytes = &.{}, .saw_error = false };
        const prefix = asciiPrefixLen(data);
        if (prefix == data.len) {
            return .{ .bytes = try allocator.dupe(u8, data), .saw_error = false };
        }
        const table = self.singleByteTable();
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        if (!stop_on_error) {
            // Every table entry is a BMP u16, so each non-ASCII byte adds at most 2 bytes over input length.
            const non_ascii = countNonAscii(data[prefix..]);
            const extra = std.math.mul(usize, non_ascii, 2) catch return error.OutOfMemory;
            const cap = std.math.add(usize, data.len, extra) catch return error.OutOfMemory;
            try out.ensureTotalCapacityPrecise(allocator, cap);
            out.appendSliceAssumeCapacity(data[0..prefix]);
            var saw_error = false;
            var i: usize = prefix;
            while (i < data.len) {
                const byte = data[i];
                if (byte < 0x80) {
                    const run = asciiPrefixLen(data[i..]);
                    out.appendSliceAssumeCapacity(data[i .. i + run]);
                    i += run;
                } else {
                    const code_point: u21 = tables.singleByte(table, byte);
                    if (code_point == 0xfffd) saw_error = true;
                    appendCodePointAssumeCapacity(&out, code_point);
                    i += 1;
                }
            }
            return finish(&out, allocator, saw_error);
        }

        // In stop_on_error mode, avoid allocating for bytes after an early invalid byte.
        const initial_cap = @min(data.len, prefix +| 64);
        try out.ensureTotalCapacityPrecise(allocator, initial_cap);
        out.appendSliceAssumeCapacity(data[0..prefix]);
        var saw_error = false;
        var i: usize = prefix;
        while (i < data.len) {
            const byte = data[i];
            if (byte < 0x80) {
                const run = asciiPrefixLen(data[i..]);
                try out.appendSlice(allocator, data[i .. i + run]);
                i += run;
            } else {
                const code_point: u21 = tables.singleByte(table, byte);
                if (code_point == 0xfffd) saw_error = true;
                try appendCodePoint(&out, allocator, code_point);
                i += 1;
                if (saw_error) break;
            }
        }
        return finish(&out, allocator, saw_error);
    }

    inline fn isCommonGroundState(self: *const Codec) bool {
        return self.lead == 0 and self.prepended == null and
            self.gb_first == 0 and self.gb_second == 0 and self.gb_third == 0;
    }

    inline fn parseCommonByteFor(
        self: *Codec,
        comptime enc: Encoding,
        out: *std.ArrayList(u8),
        allocator: std.mem.Allocator,
        byte: u8,
        stop_on_error: bool,
        saw_error: *bool,
    ) error{OutOfMemory}!bool {
        return switch (enc) {
            .euc_jp => self.parseEucJp(out, allocator, byte),
            .shift_jis => self.parseShiftJis(out, allocator, byte),
            .euc_kr => self.parseEucKr(out, allocator, byte),
            .big5 => self.parseBig5(out, allocator, byte),
            .gbk, .gb18030 => self.parseGb(out, allocator, byte, stop_on_error, saw_error),
            else => unreachable,
        };
    }

    inline fn processCommonByteFor(
        self: *Codec,
        comptime enc: Encoding,
        out: *std.ArrayList(u8),
        allocator: std.mem.Allocator,
        byte: u8,
        stop_on_error: bool,
        saw_error: *bool,
    ) error{OutOfMemory}!bool {
        const err = try self.parseCommonByteFor(enc, out, allocator, byte, stop_on_error, saw_error);
        if (err) {
            saw_error.* = true;
            try appendReplacement(out, allocator);
        }
        if ((err or saw_error.*) and stop_on_error) {
            self.lead = 0;
            self.jis0212 = false;
            self.prepended = null;
            self.gb_first = 0;
            self.gb_second = 0;
            self.gb_third = 0;
            return true;
        }
        return false;
    }

    inline fn tryDecodeGroundPair(self: *const Codec, comptime enc: Encoding, b0: u8, b1: u8) ?u21 {
        switch (enc) {
            .shift_jis => {
                if ((b0 >= 0x81 and b0 <= 0x9f) or (b0 >= 0xe0 and b0 <= 0xfc)) {
                    if ((b1 >= 0x40 and b1 <= 0x7e) or (b1 >= 0x80 and b1 <= 0xfc)) {
                        const offset: u8 = if (b1 < 0x7f) 0x40 else 0x41;
                        const lead_offset: u8 = if (b0 < 0xa0) 0x81 else 0xc1;
                        const pointer: u16 = (@as(u16, b0) - lead_offset) * 188 + b1 - offset;
                        if (pointer >= 8836 and pointer <= 10715) return 0xe000 - 8836 + pointer;
                        return tables.jis0208(pointer);
                    }
                }
                return null;
            },
            .euc_jp => {
                if (!self.jis0212 and b0 >= 0xa1 and b0 <= 0xfe and b1 >= 0xa1 and b1 <= 0xfe) {
                    const pointer: u16 = (@as(u16, b0) - 0xa1) * 94 + b1 - 0xa1;
                    return tables.jis0208(pointer);
                }
                return null;
            },
            .euc_kr => {
                if (b0 >= 0x81 and b0 <= 0xfe and b1 >= 0x41 and b1 <= 0xfe) {
                    const pointer: u16 = (@as(u16, b0) - 0x81) * 190 + b1 - 0x41;
                    return tables.eucKr(pointer);
                }
                return null;
            },
            .big5 => {
                if (b0 >= 0x81 and b0 <= 0xfe and ((b1 >= 0x40 and b1 <= 0x7e) or (b1 >= 0xa1 and b1 <= 0xfe))) {
                    const offset: u8 = if (b1 < 0x7f) 0x40 else 0x62;
                    const pointer: u16 = (@as(u16, b0) - 0x81) * 157 + b1 - offset;
                    if (pointer == 1133 or pointer == 1135 or pointer == 1164 or pointer == 1166) return null;
                    return tables.big5(pointer);
                }
                return null;
            },
            .gbk, .gb18030 => {
                if (b0 >= 0x81 and b0 <= 0xfe and ((b1 >= 0x40 and b1 <= 0x7e) or (b1 >= 0x80 and b1 <= 0xfe))) {
                    const offset: u8 = if (b1 < 0x7f) 0x40 else 0x41;
                    const pointer: u16 = (@as(u16, b0) - 0x81) * 190 + b1 - offset;
                    if (pointer < 23940) return tables.gb18030(pointer);
                }
                return null;
            },
            else => unreachable,
        }
    }

    fn processCommonFor(
        self: *Codec,
        comptime enc: Encoding,
        out: *std.ArrayList(u8),
        allocator: std.mem.Allocator,
        data: []const u8,
        flush: bool,
        stop_on_error: bool,
        saw_error: *bool,
    ) error{OutOfMemory}!bool {
        if (!stop_on_error and data.len > 0) {
            // 2-byte CJK sequences expand by +1 byte (2 -> 3 UTF-8 bytes).
            // Pre-sizing avoids repeated reallocations on dense CJK payloads.
            const non_ascii = countNonAscii(data);
            const extra = if (enc == .euc_jp) (non_ascii + 1) / 2 else non_ascii;
            const est = std.math.add(usize, data.len, extra) catch data.len;
            try out.ensureTotalCapacityPrecise(allocator, est);
        }
        if (self.prepended) |prepended| {
            self.prepended = null;
            if (try self.processCommonByteFor(enc, out, allocator, prepended, stop_on_error, saw_error)) return true;
        }
        var i: usize = 0;
        while (i < data.len) {
            if (self.isCommonGroundState()) {
                const b0 = data[i];
                if (b0 < 0x80) {
                    if (i + 1 >= data.len or data[i + 1] >= 0x80) {
                        if (out.capacity == out.items.len) try out.ensureUnusedCapacity(allocator, 1);
                        out.appendAssumeCapacity(b0);
                        i += 1;
                    } else {
                        const run = asciiPrefixLen(data[i..]);
                        try out.appendSlice(allocator, data[i .. i + run]);
                        i += run;
                    }
                    continue;
                }
                if (i + 1 < data.len) {
                    if (self.tryDecodeGroundPair(enc, b0, data[i + 1])) |cp| {
                        if (out.capacity - out.items.len < 4) try out.ensureUnusedCapacity(allocator, 4);
                        appendCodePointAssumeCapacity(out, cp);
                        i += 2;
                        continue;
                    }
                }
            }
            const byte = data[i];
            i += 1;
            if (try self.processCommonByteFor(enc, out, allocator, byte, stop_on_error, saw_error)) return true;
            if (self.prepended) |prepended| {
                self.prepended = null;
                if (try self.processCommonByteFor(enc, out, allocator, prepended, stop_on_error, saw_error)) return true;
            }
        }
        if (flush and self.lead != 0) {
            self.lead = 0;
            self.jis0212 = false;
            saw_error.* = true;
            try appendReplacement(out, allocator);
        }
        return false;
    }

    fn processCommon(
        self: *Codec,
        out: *std.ArrayList(u8),
        allocator: std.mem.Allocator,
        data: []const u8,
        flush: bool,
        stop_on_error: bool,
        saw_error: *bool,
    ) error{OutOfMemory}!bool {
        return switch (self.encoding) {
            .euc_jp => self.processCommonFor(.euc_jp, out, allocator, data, flush, stop_on_error, saw_error),
            .shift_jis => self.processCommonFor(.shift_jis, out, allocator, data, flush, stop_on_error, saw_error),
            .euc_kr => self.processCommonFor(.euc_kr, out, allocator, data, flush, stop_on_error, saw_error),
            .big5 => self.processCommonFor(.big5, out, allocator, data, flush, stop_on_error, saw_error),
            .gbk, .gb18030 => self.processCommonFor(.gb18030, out, allocator, data, flush, stop_on_error, saw_error),
            else => unreachable,
        };
    }

    fn decodeCommon(
        self: *Codec,
        allocator: std.mem.Allocator,
        data: []const u8,
        flush: bool,
        stop_on_error: bool,
    ) error{OutOfMemory}!DecodeResult {
        if (self.isCommonGroundState()) {
            if (data.len == 0) return .{ .bytes = &.{}, .saw_error = false };
            if (asciiPrefixLen(data) == data.len) {
                return .{ .bytes = try allocator.dupe(u8, data), .saw_error = false };
            }
        }
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        var saw_error = false;
        _ = try self.processCommon(&out, allocator, data, flush, stop_on_error, &saw_error);
        return finish(&out, allocator, saw_error);
    }

    fn parseEucJp(self: *Codec, out: *std.ArrayList(u8), allocator: std.mem.Allocator, byte: u8) error{OutOfMemory}!bool {
        if (self.lead != 0) {
            const lead = self.lead;
            const use_jis0212 = self.jis0212;
            self.lead = 0;
            self.jis0212 = false;
            if (lead == 0x8e and byte >= 0xa1 and byte <= 0xdf) {
                try appendCodePoint(out, allocator, @as(u21, 0xff61) - 0xa1 + byte);
                return false;
            }
            if (lead == 0x8f and byte >= 0xa1 and byte <= 0xfe) {
                self.jis0212 = true;
                self.lead = byte;
                return false;
            }
            if (lead >= 0xa1 and lead <= 0xfe and byte >= 0xa1 and byte <= 0xfe) {
                const pointer: u16 = (@as(u16, lead) - 0xa1) * 94 + byte - 0xa1;
                const code_point = if (use_jis0212) tables.jis0212(pointer) else tables.jis0208(pointer);
                if (code_point) |value| {
                    try appendCodePoint(out, allocator, value);
                    return false;
                }
            }
            if (byte < 0x80) self.prepended = byte;
            return true;
        }
        if (byte < 0x80) {
            try out.append(allocator, byte);
            return false;
        }
        if (byte == 0x8e or byte == 0x8f or (byte >= 0xa1 and byte <= 0xfe)) {
            self.lead = byte;
            return false;
        }
        return true;
    }

    fn parseShiftJis(self: *Codec, out: *std.ArrayList(u8), allocator: std.mem.Allocator, byte: u8) error{OutOfMemory}!bool {
        if (self.lead != 0) {
            const lead = self.lead;
            self.lead = 0;
            const offset: u8 = if (byte < 0x7f) 0x40 else 0x41;
            const lead_offset: u8 = if (lead < 0xa0) 0x81 else 0xc1;
            if ((byte >= 0x40 and byte <= 0x7e) or (byte >= 0x80 and byte <= 0xfc)) {
                const pointer: u16 = (@as(u16, lead) - lead_offset) * 188 + byte - offset;
                if (pointer >= 8836 and pointer <= 10715) {
                    try appendCodePoint(out, allocator, 0xe000 - 8836 + pointer);
                    return false;
                }
                if (tables.jis0208(pointer)) |code_point| {
                    try appendCodePoint(out, allocator, code_point);
                    return false;
                }
            }
            if (byte < 0x80) self.prepended = byte;
            return true;
        }
        if (byte < 0x80 or byte == 0x80) {
            try appendCodePoint(out, allocator, byte);
            return false;
        }
        if (byte >= 0xa1 and byte <= 0xdf) {
            try appendCodePoint(out, allocator, @as(u21, 0xff61) - 0xa1 + byte);
            return false;
        }
        if ((byte >= 0x81 and byte <= 0x9f) or (byte >= 0xe0 and byte <= 0xfc)) {
            self.lead = byte;
            return false;
        }
        return true;
    }

    fn parseEucKr(self: *Codec, out: *std.ArrayList(u8), allocator: std.mem.Allocator, byte: u8) error{OutOfMemory}!bool {
        if (self.lead != 0) {
            const lead = self.lead;
            self.lead = 0;
            if (byte >= 0x41 and byte <= 0xfe) {
                const pointer: u16 = (@as(u16, lead) - 0x81) * 190 + byte - 0x41;
                if (tables.eucKr(pointer)) |code_point| {
                    try appendCodePoint(out, allocator, code_point);
                    return false;
                }
            }
            if (byte < 0x80) self.prepended = byte;
            return true;
        }
        if (byte < 0x80) {
            try out.append(allocator, byte);
            return false;
        }
        if (byte >= 0x81 and byte <= 0xfe) {
            self.lead = byte;
            return false;
        }
        return true;
    }

    fn parseBig5(self: *Codec, out: *std.ArrayList(u8), allocator: std.mem.Allocator, byte: u8) error{OutOfMemory}!bool {
        if (self.lead != 0) {
            const lead = self.lead;
            self.lead = 0;
            const offset: u8 = if (byte < 0x7f) 0x40 else 0x62;
            if ((byte >= 0x40 and byte <= 0x7e) or (byte >= 0xa1 and byte <= 0xfe)) {
                const pointer: u16 = (@as(u16, lead) - 0x81) * 157 + byte - offset;
                switch (pointer) {
                    1133 => {
                        try appendCodePoint(out, allocator, 0x00ca);
                        try appendCodePoint(out, allocator, 0x0304);
                        return false;
                    },
                    1135 => {
                        try appendCodePoint(out, allocator, 0x00ca);
                        try appendCodePoint(out, allocator, 0x030c);
                        return false;
                    },
                    1164 => {
                        try appendCodePoint(out, allocator, 0x00ea);
                        try appendCodePoint(out, allocator, 0x0304);
                        return false;
                    },
                    1166 => {
                        try appendCodePoint(out, allocator, 0x00ea);
                        try appendCodePoint(out, allocator, 0x030c);
                        return false;
                    },
                    else => if (tables.big5(pointer)) |code_point| {
                        try appendCodePoint(out, allocator, code_point);
                        return false;
                    },
                }
            }
            if (byte < 0x80) self.prepended = byte;
            return true;
        }
        if (byte < 0x80) {
            try out.append(allocator, byte);
            return false;
        }
        if (byte >= 0x81 and byte <= 0xfe) {
            self.lead = byte;
            return false;
        }
        return true;
    }

    fn parseGb(
        self: *Codec,
        out: *std.ArrayList(u8),
        allocator: std.mem.Allocator,
        byte: u8,
        stop_on_error: bool,
        saw_error: *bool,
    ) error{OutOfMemory}!bool {
        if (self.gb_third != 0) {
            if (byte < 0x30 or byte > 0x39) {
                saw_error.* = true;
                try appendReplacement(out, allocator);
                self.gb_first = 0;
                const second = self.gb_second;
                const third = self.gb_third;
                self.gb_second = 0;
                self.gb_third = 0;
                if (stop_on_error) return false;
                if (try self.parseGb(out, allocator, second, false, saw_error)) {
                    saw_error.* = true;
                    try appendReplacement(out, allocator);
                }
                if (try self.parseGb(out, allocator, third, false, saw_error)) {
                    saw_error.* = true;
                    try appendReplacement(out, allocator);
                }
                return self.parseGb(out, allocator, byte, false, saw_error);
            }
            const first = self.gb_first;
            const second = self.gb_second;
            const third = self.gb_third;
            self.gb_first = 0;
            self.gb_second = 0;
            self.gb_third = 0;
            const pointer: u32 = (@as(u32, first) - 0x81) * 10 * 126 * 10 +
                (@as(u32, second) - 0x30) * 10 * 126 +
                (@as(u32, third) - 0x81) * 10 + byte - 0x30;
            if (tables.gb18030RangeCodePoint(pointer)) |code_point| {
                try appendCodePoint(out, allocator, code_point);
                return false;
            }
            return true;
        }
        if (self.gb_second != 0) {
            if (byte >= 0x81 and byte <= 0xfe) {
                self.gb_third = byte;
                return false;
            }
            saw_error.* = true;
            try appendReplacement(out, allocator);
            self.gb_first = 0;
            const second = self.gb_second;
            self.gb_second = 0;
            if (stop_on_error) return false;
            if (try self.parseGb(out, allocator, second, false, saw_error)) {
                saw_error.* = true;
                try appendReplacement(out, allocator);
            }
            return self.parseGb(out, allocator, byte, false, saw_error);
        }
        if (self.gb_first != 0) {
            if (byte >= 0x30 and byte <= 0x39) {
                self.gb_second = byte;
                return false;
            }
            const lead = self.gb_first;
            self.gb_first = 0;
            const offset: u8 = if (byte < 0x7f) 0x40 else 0x41;
            if ((byte >= 0x40 and byte <= 0x7e) or (byte >= 0x80 and byte <= 0xfe)) {
                const pointer: u16 = (@as(u16, lead) - 0x81) * 190 + byte - offset;
                if (pointer < 23940) {
                    try appendCodePoint(out, allocator, tables.gb18030(pointer));
                    return false;
                }
            }
            if (byte < 0x80) self.prepended = byte;
            return true;
        }
        if (byte < 0x80) {
            try out.append(allocator, byte);
            return false;
        }
        if (byte == 0x80) {
            try appendCodePoint(out, allocator, 0x20ac);
            return false;
        }
        if (byte >= 0x81 and byte <= 0xfe) {
            self.gb_first = byte;
            return false;
        }
        return true;
    }

    fn decodeGb(
        self: *Codec,
        allocator: std.mem.Allocator,
        data: []const u8,
        flush: bool,
        stop_on_error: bool,
    ) error{OutOfMemory}!DecodeResult {
        if (self.isCommonGroundState()) {
            if (data.len == 0) return .{ .bytes = &.{}, .saw_error = false };
            if (asciiPrefixLen(data) == data.len) {
                return .{ .bytes = try allocator.dupe(u8, data), .saw_error = false };
            }
        }
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        var saw_error = false;
        if (try self.processCommon(&out, allocator, data, flush, stop_on_error, &saw_error)) {
            return finish(&out, allocator, saw_error);
        }
        if (flush and (self.gb_first != 0 or self.gb_second != 0 or self.gb_third != 0)) {
            self.gb_first = 0;
            self.gb_second = 0;
            self.gb_third = 0;
            saw_error = true;
            try appendReplacement(&out, allocator);
        }
        return finish(&out, allocator, saw_error);
    }

    fn parseIso2022Jp(self: *Codec, out: *std.ArrayList(u8), allocator: std.mem.Allocator, byte: u8) error{OutOfMemory}!bool {
        switch (self.iso_state) {
            .ascii => {
                if (byte == 0x1b) {
                    self.iso_state = .escape_start;
                    return false;
                }
                if (byte <= 0x7f and byte != 0x0e and byte != 0x0f) {
                    self.iso_output = false;
                    try out.append(allocator, byte);
                    return false;
                }
                self.iso_output = false;
                return true;
            },
            .roman => {
                if (byte == 0x1b) {
                    self.iso_state = .escape_start;
                    return false;
                }
                self.iso_output = false;
                if (byte == 0x5c) {
                    try appendCodePoint(out, allocator, 0x00a5);
                    return false;
                }
                if (byte == 0x7e) {
                    try appendCodePoint(out, allocator, 0x203e);
                    return false;
                }
                if (byte <= 0x7f and byte != 0x0e and byte != 0x0f) {
                    try out.append(allocator, byte);
                    return false;
                }
                return true;
            },
            .katakana => {
                if (byte == 0x1b) {
                    self.iso_state = .escape_start;
                    return false;
                }
                self.iso_output = false;
                if (byte >= 0x21 and byte <= 0x5f) {
                    try appendCodePoint(out, allocator, @as(u21, 0xff61) - 0x21 + byte);
                    return false;
                }
                return true;
            },
            .lead_byte => {
                if (byte == 0x1b) {
                    self.iso_state = .escape_start;
                    return false;
                }
                self.iso_output = false;
                if (byte >= 0x21 and byte <= 0x7e) {
                    self.lead = byte;
                    self.iso_state = .trail_byte;
                    return false;
                }
                return true;
            },
            .trail_byte => {
                if (byte == 0x1b) {
                    self.iso_state = .escape_start;
                    return true;
                }
                self.iso_state = .lead_byte;
                if (byte >= 0x21 and byte <= 0x7e) {
                    const pointer: u16 = (@as(u16, self.lead) - 0x21) * 94 + byte - 0x21;
                    if (tables.jis0208(pointer)) |code_point| {
                        try appendCodePoint(out, allocator, code_point);
                        return false;
                    }
                }
                return true;
            },
            .escape_start => {
                if (byte == 0x24 or byte == 0x28) {
                    self.lead = byte;
                    self.iso_state = .escape;
                    return false;
                }
                self.prepended = byte;
                self.iso_output = false;
                self.iso_state = self.iso_output_state;
                return true;
            },
            .escape => {
                const lead = self.lead;
                self.lead = 0;
                const next: ?Iso2022State = if (lead == 0x28)
                    switch (byte) {
                        0x42 => .ascii,
                        0x4a => .roman,
                        0x49 => .katakana,
                        else => null,
                    }
                else if (lead == 0x24 and (byte == 0x40 or byte == 0x42))
                    .lead_byte
                else
                    null;
                if (next) |state| {
                    self.iso_state = state;
                    self.iso_output_state = state;
                    const repeated = self.iso_output;
                    self.iso_output = true;
                    return repeated;
                }
                self.prepended = lead;
                self.iso_second_prepended = byte;
                self.iso_output = false;
                self.iso_state = self.iso_output_state;
                return true;
            },
        }
    }

    fn isoError(
        self: *Codec,
        out: *std.ArrayList(u8),
        allocator: std.mem.Allocator,
        stop_on_error: bool,
        saw_error: *bool,
    ) error{OutOfMemory}!bool {
        saw_error.* = true;
        try appendReplacement(out, allocator);
        if (!stop_on_error) return false;
        self.lead = 0;
        self.prepended = null;
        self.iso_second_prepended = null;
        return true;
    }

    fn decodeIso2022Jp(
        self: *Codec,
        allocator: std.mem.Allocator,
        data: []const u8,
        flush: bool,
        stop_on_error: bool,
    ) error{OutOfMemory}!DecodeResult {
        if (self.iso_state == .ascii and self.prepended == null and self.iso_second_prepended == null) {
            if (data.len == 0) return .{ .bytes = &.{}, .saw_error = false };
            if (iso2022AsciiRunLen(data) == data.len) {
                self.iso_output = false;
                return .{ .bytes = try allocator.dupe(u8, data), .saw_error = false };
            }
        }
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        if (!stop_on_error and data.len > 0) {
            try out.ensureTotalCapacityPrecise(allocator, data.len);
        }
        var saw_error = false;

        if (self.prepended) |byte| {
            self.prepended = null;
            if (try self.parseIso2022Jp(&out, allocator, byte) and
                try self.isoError(&out, allocator, stop_on_error, &saw_error))
                return finish(&out, allocator, saw_error);
        }
        if (self.iso_second_prepended) |byte| {
            self.iso_second_prepended = null;
            if (try self.parseIso2022Jp(&out, allocator, byte) and
                try self.isoError(&out, allocator, stop_on_error, &saw_error))
                return finish(&out, allocator, saw_error);
        }
        var i: usize = 0;
        while (i < data.len) {
            if (self.iso_state == .ascii and self.prepended == null and self.iso_second_prepended == null) {
                const run = iso2022AsciiRunLen(data[i..]);
                if (run > 0) {
                    self.iso_output = false;
                    try out.appendSlice(allocator, data[i .. i + run]);
                    i += run;
                    continue;
                }
            }
            const byte = data[i];
            i += 1;
            if (try self.parseIso2022Jp(&out, allocator, byte) and
                try self.isoError(&out, allocator, stop_on_error, &saw_error))
                return finish(&out, allocator, saw_error);
            if (self.prepended) |prepended| {
                self.prepended = null;
                if (try self.parseIso2022Jp(&out, allocator, prepended) and
                    try self.isoError(&out, allocator, stop_on_error, &saw_error))
                    return finish(&out, allocator, saw_error);
            }
            if (self.iso_second_prepended) |second| {
                self.iso_second_prepended = null;
                if (try self.parseIso2022Jp(&out, allocator, second) and
                    try self.isoError(&out, allocator, stop_on_error, &saw_error))
                    return finish(&out, allocator, saw_error);
            }
        }

        if (flush) switch (self.iso_state) {
            .ascii, .roman, .katakana, .lead_byte => {},
            .trail_byte => {
                self.iso_state = .lead_byte;
                self.iso_output = false;
                self.lead = 0;
                saw_error = true;
                try appendReplacement(&out, allocator);
            },
            .escape_start => {
                self.iso_state = self.iso_output_state;
                self.iso_output = false;
                if (stop_on_error) {
                    self.lead = 0;
                    self.prepended = null;
                    self.iso_second_prepended = null;
                }
                saw_error = true;
                try appendReplacement(&out, allocator);
            },
            .escape => {
                // WHATWG Encoding §12.3.1: on EOF in escape state, restore
                // iso_state to iso_output_state, clear iso_output and lead,
                // emit an error, and (when non-fatal) re-process the saved lead
                // byte in iso_output_state followed by a final EOF check.
                self.iso_state = self.iso_output_state;
                self.iso_output = false;
                const lead = self.lead;
                self.lead = 0;
                saw_error = true;
                try appendReplacement(&out, allocator);
                if (stop_on_error) {
                    self.prepended = null;
                    self.iso_second_prepended = null;
                } else if (lead != 0) {
                    if (try self.parseIso2022Jp(&out, allocator, lead)) {
                        saw_error = true;
                        try appendReplacement(&out, allocator);
                    }
                    if (self.iso_state == .trail_byte) {
                        self.iso_state = .lead_byte;
                        self.iso_output = false;
                        self.lead = 0;
                        saw_error = true;
                        try appendReplacement(&out, allocator);
                    }
                }
            },
        };
        return finish(&out, allocator, saw_error);
    }
};

test "TextCodec registry mirrors the pinned fallback profile" {
    for (alias_groups) |group| {
        try std.testing.expectEqualStrings(group.encoding.canonicalName(), group.aliases[0]);
        for (group.aliases) |alias| try std.testing.expectEqual(group.encoding, canonicalEncoding(alias).?);
    }
    try std.testing.expectEqual(Encoding.shift_jis, canonicalEncoding("sJiS").?);
    try std.testing.expectEqualStrings("Shift_JIS", canonicalEncoding("windows-31j").?.canonicalName());
    try std.testing.expectEqual(Encoding.replacement, canonicalEncoding("ISO-2022-KR").?);
    try std.testing.expect(canonicalEncoding("utf-8") == null);
    try std.testing.expect(canonicalEncoding(" latin3") == null);
    try std.testing.expect(canonicalEncoding("\xc3\xa9") == null);
    var too_long: [64]u8 = undefined;
    @memset(&too_long, 'a');
    try std.testing.expect(canonicalEncoding(&too_long) == null);
}

test "TextCodec direct codecs preserve replacement and user-defined state" {
    const allocator = std.testing.allocator;
    var user = Codec.init(.x_user_defined);
    defer user.deinit();
    const mapped = try user.decode(allocator, &.{ 0x41, 0x80, 0xff }, false, false);
    defer mapped.deinit(allocator);
    try std.testing.expectEqualStrings("A\u{f780}\u{f7ff}", mapped.bytes);
    try std.testing.expect(!mapped.saw_error);

    var replacement = Codec.init(.replacement);
    defer replacement.deinit();
    const empty_res = try replacement.decode(allocator, &.{}, false, true);
    defer empty_res.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), empty_res.bytes.len);
    try std.testing.expect(!empty_res.saw_error);
    const first = try replacement.decode(allocator, "a", false, false);
    defer first.deinit(allocator);
    try std.testing.expectEqualStrings("\u{fffd}", first.bytes);
    try std.testing.expect(first.saw_error);
    const second = try replacement.decode(allocator, "ignored", true, true);
    defer second.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), second.bytes.len);
    try std.testing.expect(second.saw_error);
}

test "TextCodec single-byte decoders use the pinned tables" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { encoding: Encoding, byte: u8, expected: []const u8 }{
        .{ .encoding = .iso_8859_3, .byte = 0xa1, .expected = "\u{0126}" },
        .{ .encoding = .iso_8859_6, .byte = 0xc7, .expected = "\u{0627}" },
        .{ .encoding = .iso_8859_7, .byte = 0xc1, .expected = "\u{0391}" },
        .{ .encoding = .iso_8859_8, .byte = 0xe0, .expected = "\u{05d0}" },
        .{ .encoding = .iso_8859_8_i, .byte = 0xe0, .expected = "\u{05d0}" },
        .{ .encoding = .windows_874, .byte = 0xa1, .expected = "\u{0e01}" },
        .{ .encoding = .windows_1253, .byte = 0xc1, .expected = "\u{0391}" },
        .{ .encoding = .windows_1255, .byte = 0xe0, .expected = "\u{05d0}" },
        .{ .encoding = .windows_1257, .byte = 0xc0, .expected = "\u{0104}" },
        .{ .encoding = .koi8_u, .byte = 0xe1, .expected = "\u{0410}" },
        .{ .encoding = .ibm866, .byte = 0x80, .expected = "\u{0410}" },
    };
    for (cases) |case| {
        var codec = Codec.init(case.encoding);
        const decoded = try codec.decode(allocator, &.{case.byte}, true, false);
        defer decoded.deinit(allocator);
        try std.testing.expectEqualStrings(case.expected, decoded.bytes);
        try std.testing.expect(!decoded.saw_error);
    }

    var invalid = Codec.init(.iso_8859_3);
    const stopped = try invalid.decode(allocator, &.{ 0xa5, 'A' }, true, true);
    defer stopped.deinit(allocator);
    try std.testing.expectEqualStrings("\u{fffd}", stopped.bytes);
    try std.testing.expect(stopped.saw_error);
}

test "TextCodec CJK decoders match pinned representative vectors" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { encoding: Encoding, bytes: []const u8, expected: []const u8 }{
        .{ .encoding = .euc_jp, .bytes = &.{ 0xa4, 0xa2 }, .expected = "\u{3042}" },
        .{ .encoding = .shift_jis, .bytes = &.{ 0x82, 0xa0 }, .expected = "\u{3042}" },
        .{ .encoding = .iso_2022_jp, .bytes = &.{ 0x1b, 0x24, 0x42, 0x24, 0x22 }, .expected = "\u{3042}" },
        .{ .encoding = .euc_kr, .bytes = &.{ 0xb0, 0xa1 }, .expected = "\u{ac00}" },
        .{ .encoding = .big5, .bytes = &.{ 0xa4, 0x40 }, .expected = "\u{4e00}" },
        .{ .encoding = .gbk, .bytes = &.{ 0xd2, 0xbb }, .expected = "\u{4e00}" },
        .{ .encoding = .gb18030, .bytes = &.{ 0x81, 0x30, 0x81, 0x30 }, .expected = "\u{0080}" },
    };
    for (cases) |case| {
        var decoder = Codec.init(case.encoding);
        const decoded = try decoder.decode(allocator, case.bytes, true, false);
        defer decoded.deinit(allocator);
        try std.testing.expectEqualStrings(case.expected, decoded.bytes);
        try std.testing.expect(!decoded.saw_error);
    }
}

test "TextCodec CJK decoder retains split sequences and flushes errors" {
    const allocator = std.testing.allocator;
    var codec = Codec.init(.shift_jis);
    defer codec.deinit();

    const lead = try codec.decode(allocator, &.{0x82}, false, false);
    defer lead.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), lead.bytes.len);
    try std.testing.expect(!lead.saw_error);
    const trail = try codec.decode(allocator, &.{0xa0}, false, false);
    defer trail.deinit(allocator);
    try std.testing.expectEqualStrings("\u{3042}", trail.bytes);
    try std.testing.expect(!trail.saw_error);

    const invalid = try codec.decode(allocator, &.{ 0xfd, 'A' }, true, true);
    defer invalid.deinit(allocator);
    try std.testing.expectEqualStrings("\u{fffd}", invalid.bytes);
    try std.testing.expect(invalid.saw_error);
    const split = try codec.decode(allocator, &.{0x82}, true, false);
    defer split.deinit(allocator);
    try std.testing.expectEqualStrings("\u{fffd}", split.bytes);
    try std.testing.expect(split.saw_error);
}

test "TextCodec SIMD fast paths match 1-byte streaming across all encodings and alignments" {
    const allocator = std.testing.allocator;
    const all_encodings = std.enums.values(Encoding);

    // Pure ASCII lengths 0..35 cover 0, <16, 16, 17..31, 32, and >32 SIMD boundaries.
    var ascii_buf: [35]u8 = undefined;
    for (&ascii_buf, 0..) |*b, idx| b.* = @intCast('A' + (idx % 26));

    for (all_encodings) |enc| {
        for (0..ascii_buf.len + 1) |len| {
            const input = ascii_buf[0..len];
            var whole = Codec.init(enc);
            const whole_res = try whole.decode(allocator, input, true, false);
            defer whole_res.deinit(allocator);

            var streamed = Codec.init(enc);
            var stream_out: std.ArrayList(u8) = .empty;
            defer stream_out.deinit(allocator);
            var stream_err = false;
            for (input) |byte| {
                const chunk = try streamed.decode(allocator, &.{byte}, false, false);
                defer chunk.deinit(allocator);
                stream_err = stream_err or chunk.saw_error;
                try stream_out.appendSlice(allocator, chunk.bytes);
            }
            const tail = try streamed.decode(allocator, &.{}, true, false);
            defer tail.deinit(allocator);
            stream_err = stream_err or tail.saw_error;
            try stream_out.appendSlice(allocator, tail.bytes);

            try std.testing.expectEqualStrings(stream_out.items, whole_res.bytes);
            try std.testing.expectEqual(stream_err, whole_res.saw_error);
        }
    }

    // Mixed ASCII + non-ASCII + control/escape/invalid bytes at every 16-byte lane offset.
    const mixed_payloads = [_][]const u8{
        &.{ 0x82, 0xa0, 'x', 'y', 0xff, 'z' },
        &.{ 0x81, 0x30, 0x81, 0x30, 0x80, 0xc1 },
        &.{ 0x1b, 0x24, 0x42, 0x24, 0x22, 0x1b, 0x28, 0x42, 'A', 0x0e, 'B', 0x0f, 'C' },
        &.{ 0xa4, 0x40, 0x81, 0x40, 0xa5, 0x8f, 0xa1, 0xa1 },
    };

    for (all_encodings) |enc| {
        for (mixed_payloads) |payload| {
            for ([_]usize{ 0, 1, 15, 16, 17, 31, 32, 33 }) |prefix_len| {
                var buf: [96]u8 = undefined;
                @memset(buf[0..prefix_len], 'a');
                @memcpy(buf[prefix_len .. prefix_len + payload.len], payload);
                const suffix_start = prefix_len + payload.len;
                const suffix_len: usize = 19;
                @memset(buf[suffix_start .. suffix_start + suffix_len], 'b');
                const input = buf[0 .. suffix_start + suffix_len];

                for ([_]bool{ false, true }) |stop_on_error| {
                    var whole = Codec.init(enc);
                    const whole_res = try whole.decode(allocator, input, true, stop_on_error);
                    defer whole_res.deinit(allocator);

                    var streamed = Codec.init(enc);
                    var stream_out: std.ArrayList(u8) = .empty;
                    defer stream_out.deinit(allocator);
                    var stream_err = false;
                    for (input) |byte| {
                        const chunk = try streamed.decode(allocator, &.{byte}, false, stop_on_error);
                        defer chunk.deinit(allocator);
                        try stream_out.appendSlice(allocator, chunk.bytes);
                        if (chunk.saw_error) {
                            stream_err = true;
                            if (stop_on_error) break;
                        }
                    }
                    if (!(stop_on_error and stream_err)) {
                        const tail = try streamed.decode(allocator, &.{}, true, stop_on_error);
                        defer tail.deinit(allocator);
                        stream_err = stream_err or tail.saw_error;
                        try stream_out.appendSlice(allocator, tail.bytes);
                    }

                    try std.testing.expectEqualStrings(stream_out.items, whole_res.bytes);
                    try std.testing.expectEqual(stream_err, whole_res.saw_error);
                }
            }
        }
    }
}

test "TextCodec ISO-2022-JP SIMD ASCII fast path clears iso_output flag" {
    const allocator = std.testing.allocator;
    // ESC ( B sets iso_output = true; a pure-ASCII chunk clears it so a
    // subsequent ESC ( B is NOT treated as a repeated empty escape sequence.
    var codec = Codec.init(.iso_2022_jp);
    const r1 = try codec.decode(allocator, &.{ 0x1b, 0x28, 0x42 }, false, false);
    defer r1.deinit(allocator);
    try std.testing.expect(!r1.saw_error);
    try std.testing.expectEqual(@as(usize, 0), r1.bytes.len);

    const ascii = "0123456789abcdef0123456789abcdef";
    const r2 = try codec.decode(allocator, ascii, false, false);
    defer r2.deinit(allocator);
    try std.testing.expect(!r2.saw_error);
    try std.testing.expectEqualStrings(ascii, r2.bytes);

    const r3 = try codec.decode(allocator, &.{ 0x1b, 0x28, 0x42 }, true, false);
    defer r3.deinit(allocator);
    try std.testing.expect(!r3.saw_error);
    try std.testing.expectEqual(@as(usize, 0), r3.bytes.len);

    // An empty chunk between two ESC ( B sequences must preserve iso_output = true.
    var repeated = Codec.init(.iso_2022_jp);
    const a1 = try repeated.decode(allocator, &.{ 0x1b, 0x28, 0x42 }, false, false);
    defer a1.deinit(allocator);
    const a2 = try repeated.decode(allocator, &.{}, false, false);
    defer a2.deinit(allocator);
    const a3 = try repeated.decode(allocator, &.{ 0x1b, 0x28, 0x42 }, true, false);
    defer a3.deinit(allocator);
    try std.testing.expect(a3.saw_error);
    try std.testing.expectEqualStrings("\u{fffd}", a3.bytes);
}

test "TextCodec SIMD fast paths are OOM safe with zero leaks" {
    const OomCase = struct {
        fn run(allocator: std.mem.Allocator) !void {
            const encodings = [_]Encoding{ .x_user_defined, .windows_1253, .shift_jis, .gb18030, .iso_2022_jp };
            const pure_ascii = "0123456789abcdef0123456789abcdefXYZ";
            const mixed = "0123456789abcdef01\x82\xa00123456789abcdef01\x1b$B$\"\x1b(B0123456789abcdef";
            for (encodings) |enc| {
                var c1 = Codec.init(enc);
                const r1 = try c1.decode(allocator, pure_ascii, true, false);
                r1.deinit(allocator);

                var c2 = Codec.init(enc);
                const r2 = try c2.decode(allocator, mixed, true, false);
                r2.deinit(allocator);
            }
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, OomCase.run, .{});
}

test "TextCodec comptime alias table and specialized CJK pair fast paths (#1232)" {
    const allocator = std.testing.allocator;

    // 1. Exhaustive case-folding check for every alias plus boundary rejections.
    var buf: [64]u8 = undefined;
    for (alias_groups) |group| {
        for (group.aliases) |alias| {
            try std.testing.expectEqual(group.encoding, canonicalEncoding(alias).?);
            for (alias, 0..) |c, k| buf[k] = std.ascii.toUpper(c);
            try std.testing.expectEqual(group.encoding, canonicalEncoding(buf[0..alias.len]).?);
            for (alias, 0..) |c, k| buf[k] = if ((k & 1) == 0) std.ascii.toUpper(c) else std.ascii.toLower(c);
            try std.testing.expectEqual(group.encoding, canonicalEncoding(buf[0..alias.len]).?);
            // Corrupting any single byte to non-ASCII must reject.
            buf[0] = 0x80;
            try std.testing.expect(canonicalEncoding(buf[0..alias.len]) == null);
        }
    }
    try std.testing.expect(canonicalEncoding("") == null);
    try std.testing.expect(canonicalEncoding("a") == null);
    try std.testing.expect(canonicalEncoding("cseucpkdfmtjapanesex") == null);
    try std.testing.expect(canonicalEncoding("utf-8") == null);
    try std.testing.expect(canonicalEncoding("windows-1252") == null);

    // 2. Specialized CJK pair fast paths match 1-byte streaming across edge cases
    //    (Shift_JIS PUA + halfwidth, Big5 dual-codepoint pointers, EUC-JP JIS0212,
    //    GB18030 2-byte + 4-byte + Euro + invalid rewind).
    const edge_cases = [_]struct { enc: Encoding, bytes: []const u8 }{
        .{ .enc = .shift_jis, .bytes = &.{ 'A', 0x82, 0xa0, 0xf0, 0x40, 0xb1, 0x82, 0x20, 0x80, 'Z' } },
        .{ .enc = .euc_jp, .bytes = &.{ 'A', 0xa4, 0xa2, 0x8e, 0xb1, 0x8f, 0xa2, 0xaf, 0xa4, 0x20, 'Z' } },
        .{ .enc = .euc_kr, .bytes = &.{ 'A', 0xb0, 0xa1, 0x81, 0x41, 0x81, 0x20, 'Z' } },
        // Big5 pointers 1133 (0x88 0x62), 1135 (0x88 0x64), 1164 (0x88 0xa3), 1166 (0x88 0xa5)
        .{ .enc = .big5, .bytes = &.{ 'A', 0xa4, 0x40, 0x88, 0x62, 0x88, 0x64, 0x88, 0xa3, 0x88, 0xa5, 0xa4, 0x20, 'Z' } },
        .{ .enc = .gb18030, .bytes = &.{ 'A', 0xd2, 0xbb, 0x80, 0x81, 0x30, 0x81, 0x30, 0x81, 0x30, 0x81, '!', 0x81, 0x20, 'Z' } },
    };
    for (edge_cases) |case| {
        for ([_]bool{ false, true }) |stop_on_error| {
            var whole = Codec.init(case.enc);
            const whole_res = try whole.decode(allocator, case.bytes, true, stop_on_error);
            defer whole_res.deinit(allocator);

            var streamed = Codec.init(case.enc);
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(allocator);
            var err = false;
            for (case.bytes) |b| {
                const c = try streamed.decode(allocator, &.{b}, false, stop_on_error);
                defer c.deinit(allocator);
                try out.appendSlice(allocator, c.bytes);
                if (c.saw_error) {
                    err = true;
                    if (stop_on_error) break;
                }
            }
            if (!(stop_on_error and err)) {
                const tail = try streamed.decode(allocator, &.{}, true, stop_on_error);
                defer tail.deinit(allocator);
                err = err or tail.saw_error;
                try out.appendSlice(allocator, tail.bytes);
            }
            try std.testing.expectEqualStrings(out.items, whole_res.bytes);
            try std.testing.expectEqual(err, whole_res.saw_error);
        }
    }
}

test "ISO-2022-JP flush in escape state respects iso_output_state and stop_on_error" {
    const allocator = std.testing.allocator;

    // In katakana state, `\x1b$` at EOF emits U+FFFD then re-processes `$` (0x24)
    // in katakana -> U+FF64 (`､`), not literal ASCII `$`.
    {
        var codec = Codec.init(.iso_2022_jp);
        const res = try codec.decode(allocator, "\x1b(I\x1b$", true, false);
        defer res.deinit(allocator);
        try std.testing.expect(res.saw_error);
        try std.testing.expectEqualStrings("\u{FFFD}\u{FF64}", res.bytes);
        try std.testing.expectEqual(@as(@TypeOf(codec.iso_state), .katakana), codec.iso_state);
    }

    // In JIS0208 lead_byte state, `\x1b$` at EOF emits U+FFFD, re-processes `$`
    // as a lead byte -> .trail_byte, and EOF emits a second U+FFFD.
    {
        var codec = Codec.init(.iso_2022_jp);
        const res = try codec.decode(allocator, "\x1b$B\x1b$", true, false);
        defer res.deinit(allocator);
        try std.testing.expect(res.saw_error);
        try std.testing.expectEqualStrings("\u{FFFD}\u{FFFD}", res.bytes);
        try std.testing.expectEqual(@as(@TypeOf(codec.iso_state), .lead_byte), codec.iso_state);
        try std.testing.expectEqual(@as(u8, 0), codec.lead);
    }

    // Under stop_on_error (fatal), `\x1b$` at EOF must not append raw `$`.
    {
        var codec = Codec.init(.iso_2022_jp);
        const res = try codec.decode(allocator, "\x1b$", true, true);
        defer res.deinit(allocator);
        try std.testing.expect(res.saw_error);
        try std.testing.expectEqualStrings("\u{FFFD}", res.bytes);
        try std.testing.expectEqual(@as(u8, 0), codec.lead);
    }
}
