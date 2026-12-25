//! The WHATWG URL parser, with the behaviour of WebKit's `WTF::URLParser` and
//! of the setters in Bun's `URLDecomposition`, including where those differ
//! from the standard (each such place says so).
//!
//! A parsed URL is its serialization plus offsets into it, so reading a
//! component is a slice and changing one is a parse of the edited string.
//! Everything returned is allocated with the caller's allocator, which is
//! expected to be an arena: temporaries aren't freed.
//!
//! Input is WTF-8. Lone surrogates become U+FFFD, as USVString conversion has it.

const std = @import("std");
const idna = @import("idna.zig");
const Allocator = std.mem.Allocator;
const Buffer = std.ArrayListUnmanaged(u8);

pub const Error = error{OutOfMemory};

pub const Url = struct {
    /// The serialization, which is ASCII.
    href: []const u8 = "",
    scheme_end: usize = 0,
    user_start: usize = 0,
    user_end: usize = 0,
    password_end: usize = 0,
    host_end: usize = 0,
    /// Length of `:port`, or 0 without a port.
    port_length: usize = 0,
    path_after_last_slash: usize = 0,
    path_end: usize = 0,
    query_end: usize = 0,
    opaque_path: bool = false,

    pub fn scheme(self: Url) []const u8 {
        return self.href[0..self.scheme_end];
    }

    pub fn isSpecial(self: Url) bool {
        return isSpecialScheme(self.scheme());
    }

    fn isFile(self: Url) bool {
        return std.mem.eql(u8, self.scheme(), "file");
    }

    pub fn username(self: Url) []const u8 {
        return self.href[self.user_start..self.user_end];
    }

    pub fn password(self: Url) []const u8 {
        // Skip the ':' in front of it.
        return if (self.password_end > self.user_end) self.href[self.user_end + 1 .. self.password_end] else "";
    }

    fn hostStart(self: Url) usize {
        return if (self.password_end == self.user_start) self.password_end else self.password_end + 1;
    }

    /// Where the credentials end, after the '@' if there is one.
    fn credentialsEnd(self: Url) usize {
        const end = self.password_end;
        return if (end != self.host_end and self.href[end] == '@') end + 1 else end;
    }

    pub fn hasAuthority(self: Url) bool {
        return self.user_start == self.scheme_end + 3;
    }

    pub fn host(self: Url) []const u8 {
        return self.href[@min(self.hostStart(), self.host_end)..self.host_end];
    }

    pub fn hostAndPort(self: Url) []const u8 {
        return self.href[@min(self.hostStart(), self.host_end) .. self.host_end + self.port_length];
    }

    pub fn port(self: Url) []const u8 {
        return if (self.port_length == 0) "" else self.href[self.host_end + 1 .. self.host_end + self.port_length];
    }

    /// Where the path starts, after the "/." that keeps a path with two leading
    /// slashes from reading as an authority. WebKit takes any "/." there for
    /// it, so that the path of `foo:/.x` is `x`.
    pub fn pathStart(self: Url) usize {
        const start = self.host_end + self.port_length;
        if (start == self.scheme_end + 1 and std.mem.startsWith(u8, self.href[start..], "/.")) return start + 2;
        return start;
    }

    pub fn path(self: Url) []const u8 {
        return self.href[self.pathStart()..self.path_end];
    }

    pub fn query(self: Url) ?[]const u8 {
        return if (self.query_end > self.path_end) self.href[self.path_end + 1 .. self.query_end] else null;
    }

    pub fn fragment(self: Url) ?[]const u8 {
        return if (self.href.len > self.query_end) self.href[self.query_end + 1 ..] else null;
    }

    /// `search`: the query with its '?', or nothing for an empty one.
    pub fn search(self: Url) []const u8 {
        const text = self.query() orelse return "";
        return if (text.len == 0) "" else self.href[self.path_end..self.query_end];
    }

    /// `hash`: the fragment with its '#', or nothing for an empty one.
    pub fn hash(self: Url) []const u8 {
        const text = self.fragment() orelse return "";
        return if (text.len == 0) "" else self.href[self.query_end..];
    }

    /// The origin that WebKit gives, which has a value for `ftps:` too.
    pub fn origin(self: Url, arena: Allocator) Error![]const u8 {
        if (std.mem.eql(u8, self.scheme(), "blob")) {
            const inner = (try parse(arena, self.path(), null)) orelse return "null";
            return if (inner.hasOrigin() or inner.isFile()) inner.schemeHostAndPort(arena) else "null";
        }
        return if (self.hasOrigin()) self.schemeHostAndPort(arena) else "null";
    }

    fn hasOrigin(self: Url) bool {
        return defaultPort(self.scheme()) != null or std.mem.eql(u8, self.scheme(), "ftps");
    }

    /// What precedes the path, without the credentials.
    fn schemeHostAndPort(self: Url, arena: Allocator) Error![]const u8 {
        return std.mem.concat(arena, u8, &.{ self.href[0..self.user_start], self.href[self.credentialsEnd()..self.pathStart()] });
    }

    const Offset = u26;

    /// The offsets as numbers that hold two each, or null for a URL that is too
    /// long for that. `path_after_last_slash` only matters for a base.
    pub fn packOffsets(self: Url) ?[4]f64 {
        if (self.href.len > std.math.maxInt(Offset) / 2) return null;
        const pairs = [4][2]usize{
            .{ self.scheme_end, self.user_start },
            .{ self.user_end, self.password_end },
            .{ self.host_end, self.port_length * 2 + @intFromBool(self.opaque_path) },
            .{ self.path_end, self.query_end },
        };
        var numbers: [4]f64 = undefined;
        for (pairs, &numbers) |pair, *number| number.* = @floatFromInt(pair[0] << @bitSizeOf(Offset) | pair[1]);
        return numbers;
    }

    pub fn unpackOffsets(href: []const u8, numbers: [4]f64) Url {
        var pairs: [4][2]usize = undefined;
        for (numbers, &pairs) |number, *pair| {
            const both: u64 = @intFromFloat(number);
            pair.* = .{ @intCast(both >> @bitSizeOf(Offset)), @as(Offset, @truncate(both)) };
        }
        return .{
            .href = href,
            .scheme_end = pairs[0][0],
            .user_start = pairs[0][1],
            .user_end = pairs[1][0],
            .password_end = pairs[1][1],
            .host_end = pairs[2][0],
            .port_length = pairs[2][1] / 2,
            .opaque_path = pairs[2][1] % 2 == 1,
            .path_end = pairs[3][0],
            .query_end = pairs[3][1],
        };
    }

    pub fn withoutFragment(self: Url) Url {
        var copy = self;
        copy.href = self.href[0..self.query_end];
        return copy;
    }
};

pub fn isSpecialScheme(scheme: []const u8) bool {
    return defaultPort(scheme) != null or std.mem.eql(u8, scheme, "file");
}

fn defaultPort(scheme: []const u8) ?u16 {
    const ports = std.StaticStringMap(u16).initComptime(.{
        .{ "http", 80 }, .{ "https", 443 }, .{ "ws", 80 }, .{ "wss", 443 }, .{ "ftp", 21 },
    });
    return ports.get(scheme);
}

// --- Percent-encoding ---------------------------------------------------

pub const EncodeSet = enum { c0, fragment, query, special_query, path, userinfo };

fn mustEncode(set: EncodeSet, byte: u8) bool {
    if (byte <= 0x1F or byte > 0x7E) return true;
    const others = switch (set) {
        .c0 => "",
        .fragment => " \"<>`",
        .query => " \"#<>",
        .special_query => " \"#<>'",
        .path => " \"#<>?^`{}",
        .userinfo => " \"#/:;<=>?@[\\]^`{|}",
    };
    return std.mem.indexOfScalar(u8, others, byte) != null;
}

fn appendEncodedByte(arena: Allocator, out: *Buffer, byte: u8) Error!void {
    const hex = "0123456789ABCDEF";
    try out.appendSlice(arena, &.{ '%', hex[byte >> 4], hex[byte & 15] });
}

/// Append `text`, which is UTF-8, with the bytes of `set` percent-encoded.
fn appendEncoded(arena: Allocator, out: *Buffer, text: []const u8, set: EncodeSet) Error!void {
    var start: usize = 0;
    for (text, 0..) |byte, i| {
        if (!mustEncode(set, byte)) continue;
        try out.appendSlice(arena, text[start..i]);
        try appendEncodedByte(arena, out, byte);
        start = i + 1;
    }
    try out.appendSlice(arena, text[start..]);
}

/// Append WTF-8 `text` with the bytes of `set` percent-encoded.
pub fn percentEncode(arena: Allocator, out: *Buffer, text: []const u8, set: EncodeSet) Error!void {
    try appendEncoded(arena, out, try toUtf8(arena, text), set);
}

/// Decode the `%XX` in `text`. Unlike in a form, '+' is itself.
pub fn percentDecode(arena: Allocator, text: []const u8) Error![]const u8 {
    if (std.mem.indexOfScalar(u8, text, '%') == null) return text;
    var out: Buffer = try .initCapacity(arena, text.len);
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] == '%' and i + 2 < text.len and std.ascii.isHex(text[i + 1]) and std.ascii.isHex(text[i + 2])) {
            out.appendAssumeCapacity(std.fmt.parseInt(u8, text[i + 1 ..][0..2], 16) catch unreachable);
            i += 2;
        } else out.appendAssumeCapacity(text[i]);
    }
    return out.items;
}

/// WTF-8 with its lone surrogates (ED A0..BF xx) replaced by U+FFFD.
fn toUtf8(arena: Allocator, text: []const u8) Error![]const u8 {
    if (std.mem.indexOfScalar(u8, text, 0xED) == null) return text;
    const out = try arena.dupe(u8, text);
    var i: usize = 0;
    while (i + 2 < out.len) : (i += 1) {
        if (out[i] == 0xED and out[i + 1] >= 0xA0) {
            out[i..][0..3].* = "\u{FFFD}".*;
            i += 2;
        }
    }
    return out;
}

// --- Hosts --------------------------------------------------------------

fn isForbiddenHostByte(byte: u8) bool {
    return std.mem.indexOfScalar(u8, "\x00\t\n\r #/:<>?@[\\]^|", byte) != null;
}

/// "Ends in a number": such a host is an IPv4 address or invalid.
fn endsInNumber(domain: []const u8) bool {
    const text = if (std.mem.endsWith(u8, domain, ".")) domain[0 .. domain.len - 1] else domain;
    const last = if (std.mem.lastIndexOfScalar(u8, text, '.')) |dot| text[dot + 1 ..] else text;
    if (last.len == 0) return false;
    if (last.len >= 2 and last[0] == '0' and (last[1] | 0x20) == 'x') {
        for (last[2..]) |byte| if (!std.ascii.isHex(byte)) return false;
        return true;
    }
    for (last) |byte| if (!std.ascii.isDigit(byte)) return false;
    return true;
}

/// One part of an IPv4 address: decimal, octal after a `0`, or hex after `0x`.
/// Values that don't fit in 32 bits come back as `maxInt(u64)`.
fn parseIPv4Number(part: []const u8) ?u64 {
    if (part.len == 0) return null;
    var radix: u8 = 10;
    var digits = part;
    if (part.len >= 2 and part[0] == '0') {
        radix = if ((part[1] | 0x20) == 'x') 16 else 8;
        digits = part[if (radix == 16) 2 else 1..];
    }
    var number: u64 = 0;
    for (digits) |byte| {
        const digit = std.fmt.charToDigit(byte, radix) catch return null;
        number = if (number > std.math.maxInt(u32)) std.math.maxInt(u64) else number * radix + digit;
    }
    return if (number > std.math.maxInt(u32)) std.math.maxInt(u64) else number;
}

/// The address `domain` stands for, or null when it isn't one.
fn parseIPv4(domain: []const u8) ?u32 {
    const text = if (std.mem.endsWith(u8, domain, ".")) domain[0 .. domain.len - 1] else domain;
    var numbers: [4]u64 = undefined;
    var count: usize = 0;
    var parts = std.mem.splitScalar(u8, text, '.');
    while (parts.next()) |part| : (count += 1) {
        if (count == numbers.len) return null;
        numbers[count] = parseIPv4Number(part) orelse return null;
    }
    // The last part fills all the bytes that are left.
    const last = numbers[count - 1];
    if (last >= @as(u64, 1) << @intCast(8 * (5 - count))) return null;
    var address: u64 = last;
    for (numbers[0 .. count - 1], 0..) |number, i| {
        if (number > 255) return null;
        address += number << @intCast(8 * (3 - i));
    }
    return @intCast(address);
}

/// Parse an IPv6 address, without its brackets.
fn parseIPv6(input: []const u8) ?[8]u16 {
    var address = std.mem.zeroes([8]u16);
    var piece: usize = 0;
    var compress: ?usize = null;
    var i: usize = 0;
    if (std.mem.startsWith(u8, input, ":")) {
        if (!std.mem.startsWith(u8, input, "::")) return null;
        i = 2;
        piece = 1;
        compress = 1;
    }
    while (i < input.len) {
        if (piece == 8) return null;
        if (input[i] == ':') {
            if (compress != null) return null;
            i += 1;
            piece += 1;
            compress = piece;
            continue;
        }
        const start = i;
        var number: u16 = 0;
        while (i < input.len and i - start < 4 and std.ascii.isHex(input[i])) : (i += 1) {
            number = number << 4 | (std.fmt.charToDigit(input[i], 16) catch unreachable);
        }
        if (i < input.len and input[i] == '.') {
            if (i == start or piece > 6) return null;
            const tail = parseEmbeddedIPv4(input[start..]) orelse return null;
            address[piece] = @intCast(tail >> 16);
            address[piece + 1] = @truncate(tail);
            piece += 2;
            break;
        }
        if (i < input.len) {
            if (input[i] != ':') return null;
            i += 1;
            if (i == input.len) return null;
        }
        address[piece] = number;
        piece += 1;
    }
    const first = compress orelse return if (piece == 8) address else null;
    // Move the pieces after the `::` to the end.
    const moved = piece - first;
    std.mem.copyBackwards(u16, address[8 - moved ..], address[first..piece]);
    @memset(address[first .. 8 - moved], 0);
    return address;
}

/// The IPv4 address an IPv6 one may end in: four decimal bytes without leading zeros.
fn parseEmbeddedIPv4(text: []const u8) ?u32 {
    var address: u32 = 0;
    var count: usize = 0;
    var parts = std.mem.splitScalar(u8, text, '.');
    while (parts.next()) |part| : (count += 1) {
        if (count == 4 or part.len == 0 or part.len > 3 or (part.len > 1 and part[0] == '0')) return null;
        for (part) |byte| if (!std.ascii.isDigit(byte)) return null;
        address = address << 8 | (std.fmt.parseInt(u8, part, 10) catch return null);
    }
    return if (count == 4) address else null;
}

/// Append an IPv6 address in brackets, its first longest run of zeros as `::`.
fn appendIPv6(arena: Allocator, out: *Buffer, address: [8]u16) Error!void {
    var run_start: usize = 8;
    var run_length: usize = 1;
    var i: usize = 0;
    while (i < 8) : (i += 1) {
        const start = i;
        while (i < 8 and address[i] == 0) i += 1;
        if (i - start > run_length) {
            run_start = start;
            run_length = i - start;
        }
    }
    try out.append(arena, '[');
    i = 0;
    while (i < 8) {
        if (i == run_start) {
            try out.appendSlice(arena, "::");
            i += run_length;
            continue;
        }
        if (i != 0 and i != run_start + run_length) try out.append(arena, ':');
        var digits: [4]u8 = undefined;
        try out.appendSlice(arena, std.fmt.bufPrint(&digits, "{x}", .{address[i]}) catch unreachable);
        i += 1;
    }
    try out.append(arena, ']');
}

// --- The parser ---------------------------------------------------------

/// Parse `input`, against `base` when it is relative. Null when it isn't a URL.
pub fn parse(arena: Allocator, input: []const u8, base: ?Url) Error!?Url {
    return parseWith(arena, input, base, .trim_end);
}

/// Setters keep what follows an edited component, so for them a trailing space
/// or control character is text to encode.
const End = enum { trim_end, keep_end };

fn parseWith(arena: Allocator, input: []const u8, base: ?Url, end: End) Error!?Url {
    var text = try toUtf8(arena, input);
    while (text.len > 0 and text[0] <= ' ') text = text[1..];
    if (end == .trim_end) while (text.len > 0 and text[text.len - 1] <= ' ') {
        text = text[0 .. text.len - 1];
    };
    if (std.mem.indexOfAny(u8, text, "\t\n\r") != null) {
        var kept: Buffer = try .initCapacity(arena, text.len);
        for (text) |byte| if (byte != '\t' and byte != '\n' and byte != '\r') kept.appendAssumeCapacity(byte);
        text = kept.items;
    }
    var parser: Parser = .{ .arena = arena, .in = text, .base = base };
    try parser.out.ensureTotalCapacity(arena, text.len + 8);
    parser.run() catch |err| switch (err) {
        error.OutOfMemory => |oom| return oom,
        error.InvalidUrl => return null,
    };
    parser.url.href = parser.out.items;
    return parser.url;
}

const Parser = struct {
    arena: Allocator,
    in: []const u8,
    i: usize = 0,
    base: ?Url,
    out: Buffer = .empty,
    url: Url = .{},
    special: bool = false,
    file: bool = false,

    const Failure = error{ OutOfMemory, InvalidUrl };
    const Part = enum { scheme_end, port_end, path_after_last_slash, path_end, query_end };

    fn append(self: *Parser, text: []const u8) Error!void {
        try self.out.appendSlice(self.arena, text);
    }

    fn peek(self: *const Parser) ?u8 {
        return if (self.i < self.in.len) self.in[self.i] else null;
    }

    /// Whether the next byte separates path segments.
    fn atSlash(self: *const Parser) bool {
        const byte = self.peek() orelse return false;
        return byte == '/' or (self.special and byte == '\\');
    }

    fn fileBase(self: *const Parser) ?Url {
        const base = self.base orelse return null;
        return if (base.isFile()) base else null;
    }

    fn run(self: *Parser) Failure!void {
        if (self.in.len == 0) {
            const base = self.base orelse return error.InvalidUrl;
            if (base.opaque_path) return error.InvalidUrl;
            self.url = base.withoutFragment();
            return self.append(self.url.href);
        }
        if (self.schemeLength()) |length| {
            try self.afterScheme(length);
        } else {
            const base = self.base orelse return error.InvalidUrl;
            if (base.opaque_path) {
                if (self.in[0] != '#') return error.InvalidUrl;
                try self.copyBase(base, .query_end);
                return self.fragment();
            }
            if (base.isFile()) try self.fileState() else {
                self.special = base.isSpecial();
                try self.relative(base);
            }
        }
        try self.addDotSlash();
    }

    /// The length of the scheme the input starts with, if it has one.
    fn schemeLength(self: *const Parser) ?usize {
        if (!std.ascii.isAlphabetic(self.in[0])) return null;
        for (self.in, 0..) |byte, i| switch (byte) {
            'a'...'z', 'A'...'Z', '0'...'9', '+', '-', '.' => {},
            ':' => return i,
            else => return null,
        };
        return null;
    }

    fn afterScheme(self: *Parser, length: usize) Failure!void {
        for (self.in[0..length]) |byte| try self.out.append(self.arena, std.ascii.toLower(byte));
        const scheme = self.out.items[0..length];
        self.url.scheme_end = length;
        self.special = isSpecialScheme(scheme);
        self.file = std.mem.eql(u8, scheme, "file");
        self.i = length + 1;
        try self.append(":");
        if (self.file) return self.fileState();
        if (self.special) {
            if (self.base) |base| if (std.mem.eql(u8, base.scheme(), scheme) and !std.mem.startsWith(u8, self.in[self.i..], "//"))
                return self.relative(base);
            // Any number of slashes, even none, leads to the authority.
            while (self.atSlash()) self.i += 1;
            try self.append("//");
            return self.authority();
        }
        const rest = self.in[self.i..];
        if (std.mem.startsWith(u8, rest, "//")) {
            self.i += 2;
            try self.append("//");
            return self.authority();
        }
        self.noAuthority();
        if (std.mem.startsWith(u8, rest, "/")) return self.path();
        self.url.path_after_last_slash = self.out.items.len;
        self.url.opaque_path = true;
        return self.opaquePath();
    }

    /// The authority, here, is empty.
    fn noAuthority(self: *Parser) void {
        const here = self.out.items.len;
        self.url.user_start = here;
        self.url.user_end = here;
        self.url.password_end = here;
        self.url.host_end = here;
        self.url.port_length = 0;
    }

    /// Start over from the part of the base's serialization up to `part`.
    fn copyBase(self: *Parser, base: Url, part: Part) Error!void {
        const end = switch (part) {
            .scheme_end => base.scheme_end,
            .port_end => base.host_end + base.port_length,
            .path_after_last_slash => base.path_after_last_slash,
            .path_end => base.path_end,
            .query_end => base.query_end,
        };
        self.out.clearRetainingCapacity();
        try self.append(base.href[0..end]);
        const opaque_path = self.url.opaque_path;
        self.url = if (part == .scheme_end) .{ .scheme_end = base.scheme_end } else base;
        self.url.opaque_path = opaque_path;
        self.special = base.isSpecial();
        self.file = base.isFile();
        // The "/." is put back at the end if the new path needs it.
        const start = base.host_end + base.port_length;
        if (!self.special and end > start + 2 and std.mem.startsWith(u8, self.out.items[start..], "/./")) {
            self.out.replaceRangeAssumeCapacity(start + 1, 2, "");
            self.url.path_after_last_slash = @max(2, self.url.path_after_last_slash) - 2;
            self.url.path_end = @max(2, self.url.path_end) - 2;
            self.url.query_end = @max(2, self.url.query_end) - 2;
        }
    }

    fn relative(self: *Parser, base: Url) Failure!void {
        if (self.atSlash()) {
            self.i += 1;
            if (self.atSlash()) {
                self.i += 1;
                try self.copyBase(base, .scheme_end);
                try self.append("://");
                if (self.special) while (self.atSlash()) {
                    self.i += 1;
                };
                return self.authority();
            }
            try self.copyBase(base, .port_end);
            try self.append("/");
            self.url.path_after_last_slash = self.out.items.len;
            return self.path();
        }
        switch (self.peek() orelse return self.copyBase(base, .query_end)) {
            '?' => {
                try self.copyBase(base, .path_end);
                return self.query();
            },
            '#' => {
                try self.copyBase(base, .query_end);
                return self.fragment();
            },
            else => {
                try self.copyBase(base, .path_after_last_slash);
                if (!self.afterSlash() or (base.host().len == 0 and base.path().len == 0)) {
                    try self.append("/");
                    self.url.path_after_last_slash = self.out.items.len;
                }
                return self.path();
            },
        }
    }

    // --- Authority ---

    fn authority(self: *Parser) Failure!void {
        const start = self.i;
        self.url.user_start = self.out.items.len;
        var at: ?usize = null;
        while (self.peek()) |byte| : (self.i += 1) switch (byte) {
            '@' => at = self.i,
            '/', '?', '#' => break,
            '\\' => if (self.special) break,
            else => {},
        };
        if (at) |index| {
            try self.credentials(self.in[start..index]);
            try self.hostAndPort(self.in[index + 1 .. self.i]);
        } else {
            self.url.user_end = self.out.items.len;
            self.url.password_end = self.out.items.len;
            if (start != self.i) {
                try self.hostAndPort(self.in[start..self.i]);
            } else {
                if (self.special) return error.InvalidUrl;
                self.url.host_end = self.out.items.len;
            }
        }
        // WebKit also adds the slash after credentials in a URL that isn't
        // special, unless the URL ends here.
        if (!self.atSlash() and (self.special or (at != null and self.peek() != null))) try self.append("/");
        self.url.path_after_last_slash = self.out.items.len;
        return self.path();
    }

    fn credentials(self: *Parser, text: []const u8) Error!void {
        const colon = std.mem.indexOfScalar(u8, text, ':');
        try appendEncoded(self.arena, &self.out, text[0 .. colon orelse text.len], .userinfo);
        self.url.user_end = self.out.items.len;
        if (colon) |index| if (index + 1 < text.len) {
            try self.append(":");
            try appendEncoded(self.arena, &self.out, text[index + 1 ..], .userinfo);
        };
        self.url.password_end = self.out.items.len;
        if (self.url.password_end > self.url.user_start) try self.append("@");
    }

    fn hostAndPort(self: *Parser, text: []const u8) Failure!void {
        if (text.len == 0 or text[0] == ':') return error.InvalidUrl;
        var end: usize = undefined;
        if (text[0] == '[') {
            const close = std.mem.indexOfScalar(u8, text, ']') orelse return error.InvalidUrl;
            try appendIPv6(self.arena, &self.out, parseIPv6(text[1..close]) orelse return error.InvalidUrl);
            end = close + 1;
            if (end < text.len and text[end] != ':') return error.InvalidUrl;
        } else {
            end = std.mem.indexOfScalar(u8, text, ':') orelse text.len;
            if (self.special) try self.domain(text[0..end]) else {
                for (text[0..end]) |byte| if (isForbiddenHostByte(byte)) return error.InvalidUrl;
                try appendEncoded(self.arena, &self.out, text[0..end], .c0);
            }
        }
        self.url.host_end = self.out.items.len;
        self.url.port_length = 0;
        if (end == text.len) return;

        if (self.file) return error.InvalidUrl;
        const digits = text[end + 1 ..];
        if (digits.len == 0) return;
        var port: u32 = 0;
        for (digits) |byte| {
            if (!std.ascii.isDigit(byte)) return error.InvalidUrl;
            port = port * 10 + byte - '0';
            if (port > std.math.maxInt(u16)) return error.InvalidUrl;
        }
        if (defaultPort(self.out.items[0..self.url.scheme_end]) == @as(u16, @intCast(port))) return;
        try self.out.print(self.arena, ":{d}", .{port});
        self.url.port_length = self.out.items.len - self.url.host_end;
    }

    /// The host of a special URL: a domain name or an IPv4 address.
    fn domain(self: *Parser, text: []const u8) Failure!void {
        const name = (idna.domainToAscii(self.arena, try percentDecode(self.arena, text)) catch
            return error.OutOfMemory) orelse return error.InvalidUrl;
        if (name.len == 0) return error.InvalidUrl;
        if (!endsInNumber(name)) return self.append(name);
        const address = parseIPv4(name) orelse return error.InvalidUrl;
        try self.out.print(self.arena, "{d}.{d}.{d}.{d}", .{ address >> 24, address >> 16 & 255, address >> 8 & 255, address & 255 });
    }

    // --- `file:` ---

    /// Whether `text` starts with a drive letter that is a whole path segment.
    fn isDriveLetter(text: []const u8) bool {
        if (text.len < 2 or !std.ascii.isAlphabetic(text[0]) or (text[1] != ':' and text[1] != '|')) return false;
        return text.len == 2 or std.mem.indexOfScalar(u8, "/\\?#", text[2]) != null;
    }

    fn driveLetter(self: *Parser) Error!void {
        const start = self.url.host_end + self.url.port_length + 1;
        if (self.url.path_after_last_slash > start) {
            self.url.path_after_last_slash = start;
            self.out.shrinkRetainingCapacity(start);
        }
        try self.append(&.{ self.in[self.i], ':' });
        self.i += 2;
    }

    /// Start an absolute path, with the host of the base if that is a file too.
    fn fileRoot(self: *Parser) Error!void {
        const base = self.fileBase();
        if (base != null and base.?.host().len > 0) {
            try self.copyBase(base.?, .port_end);
        } else {
            if (base) |url| {
                try self.copyBase(url, .scheme_end);
                try self.append(":");
            }
            try self.append("//");
            self.noAuthority();
        }
        try self.append("/");
        self.url.path_after_last_slash = self.out.items.len;
    }

    fn fileState(self: *Parser) Failure!void {
        self.special = true;
        self.file = true;
        const base = self.fileBase();
        const next = self.peek() orelse {
            if (base) |url| return self.copyBase(url, .query_end);
            try self.fileRoot();
            return self.path();
        };
        switch (next) {
            '/', '\\' => {
                self.i += 1;
                return self.fileSlash();
            },
            '?', '#' => if (base) |url| {
                try self.copyBase(url, if (next == '?') .path_end else .query_end);
                return if (next == '?') self.query() else self.fragment();
            } else try self.fileRoot(),
            else => {
                if (base != null and !isDriveLetter(self.in[self.i..])) {
                    try self.copyBase(base.?, .path_after_last_slash);
                } else {
                    try self.fileRoot();
                    if (isDriveLetter(self.in[self.i..])) try self.driveLetter();
                }
            },
        }
        return self.path();
    }

    fn fileSlash(self: *Parser) Failure!void {
        if (!self.atSlash()) {
            try self.fileRoot();
            if (isDriveLetter(self.in[self.i..])) {
                try self.driveLetter();
            } else if (self.fileBase()) |base| {
                // The drive of the base stays.
                const drive = base.href[base.host_end + base.port_length + 1 ..];
                if (isDriveLetter(drive)) {
                    try self.append(&.{ drive[0], ':', '/' });
                    self.url.path_after_last_slash = self.out.items.len;
                }
            }
            return self.path();
        }
        self.i += 1;
        if (self.fileBase()) |base| {
            try self.copyBase(base, .scheme_end);
            try self.append(":");
        }
        try self.append("//");
        self.noAuthority();

        const start = self.i;
        while (self.peek()) |byte| : (self.i += 1) {
            if (std.mem.indexOfScalar(u8, "/\\?#", byte) != null) break;
        }
        const host = self.in[start..self.i];
        if (host.len == 2 and isDriveLetter(host)) {
            try self.append(&.{ '/', host[0], ':' });
            // WebKit adds a slash in front of a query or fragment.
            if (!self.atSlash() and self.peek() != null) try self.append("/");
            self.url.path_after_last_slash = self.out.items.len;
            return self.path();
        }
        if (host.len > 0) {
            try self.hostAndPort(host);
            if (std.mem.eql(u8, self.url_host(), "localhost")) {
                self.out.shrinkRetainingCapacity(self.url.password_end);
                self.url.host_end = self.url.password_end;
            }
            if (!self.atSlash()) try self.append("/");
            self.url.path_after_last_slash = self.out.items.len;
            return self.path();
        }
        try self.append("/");
        if (self.atSlash()) self.i += 1;
        self.url.path_after_last_slash = self.out.items.len;
        // With a host, WebKit leaves `C|` as it is.
        if (isDriveLetter(self.in[self.i..])) try self.driveLetter();
        return self.path();
    }

    fn url_host(self: *const Parser) []const u8 {
        return self.out.items[self.url.password_end..self.url.host_end];
    }

    // --- Path, query and fragment ---

    fn afterSlash(self: *const Parser) bool {
        return std.mem.endsWith(u8, self.out.items, "/");
    }

    /// The length of the `.` or `%2e` at the start of `text`.
    fn dotLength(text: []const u8) usize {
        if (std.mem.startsWith(u8, text, ".")) return 1;
        return if (text.len >= 3 and std.ascii.eqlIgnoreCase(text[0..3], "%2e")) 3 else 0;
    }

    /// Consume a `.` or `..` segment and its slash. WebKit takes a backslash
    /// for that slash in any URL.
    fn dotSegment(self: *Parser) bool {
        const rest = self.in[self.i..];
        const first = dotLength(rest);
        if (first == 0) return false;
        const both = first + dotLength(rest[first..]);
        if (both < rest.len and std.mem.indexOfScalar(u8, "/\\?#", rest[both]) == null) return false;
        self.i += both;
        if (self.peek()) |byte| if (byte == '/' or byte == '\\') {
            self.i += 1;
        };
        if (both > first) self.popPath();
        return true;
    }

    fn popPath(self: *Parser) void {
        const root = self.url.host_end + self.url.port_length + 1;
        if (self.url.path_after_last_slash > root) {
            const items = self.out.items;
            var start = self.url.path_after_last_slash - 1;
            while (start > root and items[start - 1] != '/') start -= 1;
            // The drive letter of a file can't be left.
            if (!(self.file and start == root and isDriveLetter(items[start..self.url.path_after_last_slash])))
                self.url.path_after_last_slash = start;
        }
        self.out.shrinkRetainingCapacity(self.url.path_after_last_slash);
    }

    fn path(self: *Parser) Error!void {
        while (self.peek()) |byte| {
            if (byte == '?' or byte == '#') break;
            if ((byte == '.' or byte == '%') and self.afterSlash() and self.dotSegment()) continue;
            if (self.atSlash()) {
                try self.append("/");
                self.url.path_after_last_slash = self.out.items.len;
            } else if (mustEncode(.path, byte)) {
                try appendEncodedByte(self.arena, &self.out, byte);
            } else try self.out.append(self.arena, byte);
            self.i += 1;
        }
        self.url.path_end = self.out.items.len;
        return self.afterPath();
    }

    fn opaquePath(self: *Parser) Error!void {
        while (self.peek()) |byte| : (self.i += 1) {
            if (byte == '?' or byte == '#') break;
            const next = if (self.i + 1 < self.in.len) self.in[self.i + 1] else 0;
            if (mustEncode(.c0, byte) or (byte == ' ' and (next == '?' or next == '#'))) {
                try appendEncodedByte(self.arena, &self.out, byte);
            } else try self.out.append(self.arena, byte);
            if (byte == '/') self.url.path_after_last_slash = self.out.items.len;
        }
        self.url.path_end = self.out.items.len;
        return self.afterPath();
    }

    fn afterPath(self: *Parser) Error!void {
        self.url.query_end = self.out.items.len;
        const byte = self.peek() orelse return;
        return if (byte == '?') self.query() else self.fragment();
    }

    fn query(self: *Parser) Error!void {
        const rest = self.in[self.i + 1 ..];
        const length = std.mem.indexOfScalar(u8, rest, '#') orelse rest.len;
        try self.append("?");
        try appendEncoded(self.arena, &self.out, rest[0..length], if (self.special) .special_query else .query);
        self.url.query_end = self.out.items.len;
        self.i += 1 + length;
        if (self.peek() != null) try self.fragment();
    }

    fn fragment(self: *Parser) Error!void {
        try self.append("#");
        try appendEncoded(self.arena, &self.out, self.in[self.i + 1 ..], .fragment);
    }

    /// Without an authority, a path that starts with two slashes would read as
    /// one: "/." goes in front.
    fn addDotSlash(self: *Parser) Error!void {
        const start = self.url.scheme_end + 1;
        if (self.special or self.url.host_end + self.url.port_length != start) return;
        if (!std.mem.startsWith(u8, self.out.items[start..], "//")) return;
        try self.out.insertSlice(self.arena, start, "/.");
        self.url.path_after_last_slash += 2;
        self.url.path_end += 2;
        self.url.query_end += 2;
    }
};

// --- Setters ------------------------------------------------------------

pub const Component = enum { href, protocol, username, password, host, hostname, port, pathname, search, hash };

/// `url` with `component` set to `value`, or null when that leaves it as it is.
/// Only for `href` does null mean that `value` is invalid.
pub fn assign(arena: Allocator, url: Url, component: Component, value: []const u8) Error!?Url {
    const changed = (switch (component) {
        .href => return parse(arena, value, null),
        .protocol => try setProtocol(arena, url, value),
        .username => try setUsername(arena, url, value),
        .password => try setPassword(arena, url, value),
        .host => try setHost(arena, url, value),
        .hostname => try setHostname(arena, url, value),
        .port => try setPort(arena, url, value),
        .pathname => try setPathname(arena, url, value),
        .search => try setSearch(arena, url, value),
        .hash => if (value.len == 0) url.withoutFragment() else try parseEdited(arena, &.{
            url.href[0..url.query_end], if (value[0] == '#') "" else "#", value,
        }, .keep_end),
    }) orelse return null;
    // Bun assigns the new serialization to `href`, which parses it once more.
    return parse(arena, changed.href, null);
}

fn parseEdited(arena: Allocator, pieces: []const []const u8, end: End) Error!?Url {
    return parseWith(arena, try std.mem.concat(arena, u8, pieces), null, end);
}

fn setProtocol(arena: Allocator, url: Url, value: []const u8) Error!?Url {
    var scheme: Buffer = .empty;
    for (value[0 .. std.mem.indexOfScalar(u8, value, ':') orelse value.len]) |byte| switch (byte) {
        'a'...'z', 'A'...'Z', '0'...'9', '+', '-', '.' => try scheme.append(arena, std.ascii.toLower(byte)),
        '\t', '\n', '\r' => {},
        else => return null,
    };
    if (scheme.items.len == 0 or !std.ascii.isAlphabetic(scheme.items[0])) return null;
    // A scheme that doesn't fit is ignored, though the URL is parsed again.
    if (url.isSpecial() != isSpecialScheme(scheme.items)) return url;
    if ((url.password_end != url.user_start or url.port_length > 0) and std.mem.eql(u8, scheme.items, "file")) return url;
    if (url.isFile() and url.host().len == 0) return url;
    return parseEdited(arena, &.{ scheme.items, url.href[url.scheme_end..] }, .trim_end);
}

fn cannotHaveCredentialsOrPort(url: Url) bool {
    return url.host().len == 0 or url.isFile();
}

fn encodedUserInfo(arena: Allocator, value: []const u8) Error![]const u8 {
    var out: Buffer = .empty;
    try percentEncode(arena, &out, value, .userinfo);
    return out.items;
}

fn setUsername(arena: Allocator, url: Url, value: []const u8) Error!?Url {
    if (cannotHaveCredentialsOrPort(url)) return null;
    var end = url.user_end;
    const no_password = end == url.password_end;
    if (value.len == 0) {
        if (no_password and end != url.host_end and url.href[end] == '@') end += 1;
        return parseEdited(arena, &.{ url.href[0..url.user_start], url.href[end..] }, .trim_end);
    }
    const separator = if (no_password and url.href[end] != '@') "@" else "";
    return parseEdited(arena, &.{ url.href[0..url.user_start], try encodedUserInfo(arena, value), separator, url.href[end..] }, .trim_end);
}

fn setPassword(arena: Allocator, url: Url, value: []const u8) Error!?Url {
    if (cannotHaveCredentialsOrPort(url)) return null;
    if (value.len == 0) {
        const end = if (url.user_start == url.user_end) url.credentialsEnd() else url.password_end;
        return parseEdited(arena, &.{ url.href[0..url.user_end], url.href[end..] }, .trim_end);
    }
    return parseEdited(arena, &.{ url.href[0..url.user_end], ":", try encodedUserInfo(arena, value), "@", url.href[url.credentialsEnd()..] }, .trim_end);
}

/// The part of `value` a host setter reads.
fn hostText(url: Url, value: []const u8) []const u8 {
    return value[0 .. std.mem.indexOfAny(u8, value, if (url.isSpecial()) "/\\?#" else "/?#") orelse value.len];
}

fn withHost(arena: Allocator, url: Url, host: []const u8, rest: []const u8) Error!?Url {
    const slashes = if (url.hasAuthority()) "" else "//";
    return parseEdited(arena, &.{ url.href[0..url.hostStart()], slashes, host, rest }, .trim_end);
}

fn setHostname(arena: Allocator, url: Url, value: []const u8) Error!?Url {
    if ((value.len == 0 and url.isSpecial() and !url.isFile()) or url.opaque_path) return null;
    const host = hostText(url, value);
    if (std.mem.indexOfScalar(u8, host, '@') != null) return url;
    if (std.mem.indexOfScalar(u8, host, ':') != null and host[0] != '[') return url;
    return withHost(arena, url, host, url.href[url.host_end..]);
}

fn setHost(arena: Allocator, url: Url, value: []const u8) Error!?Url {
    if ((value.len == 0 and url.isSpecial() and !url.isFile()) or url.opaque_path) return null;
    const colon = std.mem.lastIndexOfScalar(u8, value, ':') orelse return setHostname(arena, url, value);
    if (colon == 0) return null;
    const bracket = std.mem.lastIndexOfScalar(u8, value, ']');
    if (bracket) |index| {
        if (index > colon) return setHostname(arena, url, value);
    } else if (std.mem.indexOfScalar(u8, value, ':') != colon) return null;

    var end = colon + 1;
    while (end < value.len and std.ascii.isDigit(value[end])) end += 1;
    const host = value[0..colon];
    if (end == colon + 1) return setHostname(arena, url, host);
    // The colon may be past the end of the host.
    const text = hostText(url, value[0..end]);
    if (text.len < end) return setHost(arena, url, text);
    if (std.mem.indexOfScalar(u8, host, '@') != null) return null;
    // A port that is out of range is left out.
    const number = std.fmt.parseInt(u16, value[colon + 1 .. end], 10) catch null;
    // As in WebKit, the scheme's own port leaves the URL's as it is.
    if (number != null and number == defaultPort(url.scheme())) return withHost(arena, url, host, url.href[url.host_end..]);
    const port = if (number != null) value[colon..end] else "";
    return withHost(arena, url, try std.mem.concat(arena, u8, &.{ host, port }), url.href[url.pathStart()..]);
}

fn setPort(arena: Allocator, url: Url, value: []const u8) Error!?Url {
    if (cannotHaveCredentialsOrPort(url)) return null;
    var port: ?u32 = null;
    for (value) |byte| switch (byte) {
        '\t', '\n', '\r' => {},
        '0'...'9' => {
            port = (port orelse 0) * 10 + byte - '0';
            if (port.? > std.math.maxInt(u16)) return null;
        },
        else => {
            if (port == null) return null;
            break;
        },
    };
    const text = if (port) |number| try std.fmt.allocPrint(arena, ":{d}", .{number}) else "";
    return parseEdited(arena, &.{ url.href[0..url.host_end], text, url.href[url.host_end + url.port_length ..] }, .trim_end);
}

fn setPathname(arena: Allocator, url: Url, value: []const u8) Error!?Url {
    if (url.opaque_path) return null;
    const special = url.isSpecial();
    const text = try toUtf8(arena, value);
    const start = url.pathStart();
    const has_slash = std.mem.startsWith(u8, text, "/") or (special and std.mem.startsWith(u8, text, "\\")) or
        (!special and text.len == 0 and url.scheme_end + 1 < start);
    const dot_slash = !special and url.host().len == 0 and text.len > 2 and std.mem.startsWith(u8, text, "//");
    var escaped: Buffer = .empty;
    for (text) |byte| {
        if (byte == '?' or byte == '#' or byte >= 0x80) try appendEncodedByte(arena, &escaped, byte) else try escaped.append(arena, byte);
    }
    return parseEdited(arena, &.{
        url.href[0..start], if (has_slash) "" else "/", if (dot_slash) "/." else "", escaped.items, url.href[url.path_end..],
    }, .keep_end);
}

fn setSearch(arena: Allocator, url: Url, value: []const u8) Error!?Url {
    // A '#' in the query mustn't start the fragment.
    const text = try std.mem.replaceOwned(u8, arena, value, "#", "%23");
    return withQuery(arena, url, text);
}

/// `url` with a query of `text`, whose leading '?' is optional, or none for "".
pub fn withQuery(arena: Allocator, url: Url, text: []const u8) Error!?Url {
    const mark = if (text.len == 0 or text[0] == '?') "" else "?";
    return parseEdited(arena, &.{ url.href[0..url.path_end], mark, text, url.href[url.query_end..] }, .keep_end);
}

// --- Tests --------------------------------------------------------------

const testing = std.testing;

fn expectHref(expected: ?[]const u8, input: []const u8, base: ?[]const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base_url = if (base) |text| (try parse(arena, text, null)) orelse return error.InvalidBase else null;
    const url = try parse(arena, input, base_url);
    if (expected) |href| {
        try testing.expectEqualStrings(href, (url orelse return error.InvalidUrl).href);
    } else try testing.expect(url == null);
}

test "absolute URLs" {
    try expectHref("http://example.com/", "http://EXAMPLE.com", null);
    try expectHref("http://example.com/c?d#e", "  http:\\\\example.com\\a\\..\\c?d#e\n", null);
    try expectHref("http://h/a%20b%22%5E", "http:h/a b\"^", null);
    try expectHref("http://u:p%3A@h/", "http://u:p:@h:80", null);
    try expectHref("http://h/", "http://:@h", null);
    try expectHref("https://h:80/?a%27b", "https://h:00080?a'b", null);
    try expectHref("foo:/a/b", "foo:/a/./b", null);
    try expectHref("foo:/.//b", "foo:/a/..//b", null);
    try expectHref("data:a b?c", "data:a b?c", null);
    try expectHref("data:a %20#c", "data:a  #c", null);
    for ([_][]const u8{ "", "abc", "http://", "http://h:65536", "http://h:8a", "http://a b", "http://[::1", "http://:80", "http://u@/", "foo://a^b" }) |input|
        try expectHref(null, input, null);
}

test "hosts" {
    try expectHref("http://127.0.0.1/", "http://0x7f.1", null);
    try expectHref("http://1.2.0.3/", "http://1.2.3.", null);
    try expectHref("http://[::1]/", "http://[0:0::0:1]", null);
    try expectHref("http://[1:0:0:2::]/", "http://[1:0:0:2:0:0:0:0]", null);
    try expectHref("http://[1:2::304:506]/", "http://[1:2::3.4.5.6]", null);
    try expectHref("http://xn--bcher-kva.de/", "http://b\u{FC}cher.de", null);
    try expectHref("foo://%C3%9F/", "foo://\u{DF}/", null);
    for ([_][]const u8{ "http://1.2.3.4.5", "http://09.1", "http://4294967296", "http://1..2", "http://0xfffffffff", "http://[1:2:3]", "http://[1::2::3]", "http://xn--i\u{F1}valid.com" }) |input|
        try expectHref(null, input, null);
}

test "relative references" {
    const base = "http://u@h:81/a/b?q#f";
    try expectHref("http://u@h:81/a/b?q", "", base);
    try expectHref("http://u@h:81/a/c", "c", base);
    try expectHref("http://u@h:81/a/c", "http:c", base);
    try expectHref("http://u@h:81/", "../../..", base);
    try expectHref("http://u@h:81/x", "/x", base);
    try expectHref("http://x/", "//x", base);
    try expectHref("http://u@h:81/a/b?n", "?n", base);
    try expectHref("http://u@h:81/a/b?q#n", "#n", base);
    try expectHref("foo:x#n", "#n", "foo:x");
    try expectHref(null, "n", "foo:x");
    try expectHref("foo:/.//y", "y", "foo:/.//x");
}

test "file URLs" {
    try expectHref("file:///c:/a", "file:c|/a", null);
    try expectHref("file:///C:/", "file:///C:/../..", null);
    try expectHref("file:///C:/x", "/x", "file:///C:/a/b");
    try expectHref("file:///x", "file://localhost/x", null);
    try expectHref("file://h/x", "/x", "file://h/a/b");
    try expectHref("file:///", "file:", null);
    try expectHref("file:///?q", "file:?q", null);
    try expectHref("file:///a/c", "c", "file:///a/b");
    try expectHref(null, "file://h:80/", null);
}

test "components and setters" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const url = (try parse(arena, "https://us:pw@h.com:81/p/q?s=1#f", null)).?;
    try testing.expectEqualStrings("us", url.username());
    try testing.expectEqualStrings("pw", url.password());
    try testing.expectEqualStrings("h.com", url.host());
    try testing.expectEqualStrings("81", url.port());
    try testing.expectEqualStrings("/p/q", url.path());
    try testing.expectEqualStrings("s=1", url.query().?);
    try testing.expectEqualStrings("f", url.fragment().?);
    for ([_][2][]const u8{
        .{ url.href, "https://h.com:81" },
        .{ "ftps://u:p@h:9/x", "ftps://h:9" },
        .{ "ftps:/x", "ftps:" },
        .{ "blob:file:///x", "file://" },
        .{ "file:///x", "null" },
        .{ "foo://u@h/", "null" },
        .{ "http://<\u{338}/", "http://xn--gdh" },
    }) |case| try testing.expectEqualStrings(case[1], try (try parse(arena, case[0], null)).?.origin(arena));
    var unpacked: Url = .unpackOffsets(url.href, url.packOffsets().?);
    unpacked.path_after_last_slash = url.path_after_last_slash;
    try testing.expectEqualDeep(url, unpacked);

    const cases = [_]struct { Component, []const u8, ?[]const u8 }{
        .{ .protocol, "http:", "http://us:pw@h.com:81/p/q?s=1#f" },
        .{ .protocol, "foo", "https://us:pw@h.com:81/p/q?s=1#f" },
        .{ .protocol, "a b", null },
        .{ .username, "", "https://:pw@h.com:81/p/q?s=1#f" },
        .{ .password, "", "https://us@h.com:81/p/q?s=1#f" },
        .{ .password, "a:b", "https://us:a%3Ab@h.com:81/p/q?s=1#f" },
        .{ .host, "x:443", "https://us:pw@x:81/p/q?s=1#f" },
        .{ .host, "x", "https://us:pw@x:81/p/q?s=1#f" },
        .{ .hostname, "x:1", "https://us:pw@h.com:81/p/q?s=1#f" },
        .{ .hostname, "", null },
        .{ .port, "", "https://us:pw@h.com/p/q?s=1#f" },
        .{ .port, "8x", "https://us:pw@h.com:8/p/q?s=1#f" },
        .{ .port, "x", null },
        .{ .pathname, "a?b#c", "https://us:pw@h.com:81/a%3Fb%23c?s=1#f" },
        .{ .search, "", "https://us:pw@h.com:81/p/q#f" },
        .{ .search, "a#b", "https://us:pw@h.com:81/p/q?a%23b#f" },
        .{ .hash, "", "https://us:pw@h.com:81/p/q?s=1" },
        .{ .hash, "a b ", "https://us:pw@h.com:81/p/q?s=1#a%20b%20" },
        .{ .href, "nope", null },
    };
    for (cases) |case| {
        const component, const value, const expected = case;
        const result = try assign(arena, url, component, value);
        if (expected) |href| try testing.expectEqualStrings(href, result.?.href) else try testing.expect(result == null);
    }
}
