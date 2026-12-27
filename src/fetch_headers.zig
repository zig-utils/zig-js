//! Shared Fetch `Headers` storage used by the JavaScript implementation and
//! Bun/Home's private `WebCore::FetchHeaders` ABI.
//!
//! The record owns every byte and is independently reference counted so a
//! native handle can outlive a JS wrapper (and vice versa). Normal headers are
//! stored once with their already-combined value. `Set-Cookie` is the one
//! exception: each occurrence remains a distinct row, matching WebCore's
//! `HTTPHeaderMap` and `FetchHeaders::Iterator`.

const std = @import("std");
const engine_io = @import("engine_io.zig");

pub const Error = error{ InvalidName, InvalidValue, Immutable, OutOfMemory };

/// Fetch Standard headers guards. The value lives beside the native header
/// list so shared-realm wrappers observe one synchronized mutation policy.
pub const Guard = enum { none, request, request_no_cors, response, immutable };

pub const known_names = [_][]const u8{
    "Accept",
    "Accept-Charset",
    "Accept-Encoding",
    "Accept-Language",
    "Accept-Ranges",
    "Access-Control-Allow-Credentials",
    "Access-Control-Allow-Headers",
    "Access-Control-Allow-Methods",
    "Access-Control-Allow-Origin",
    "Access-Control-Expose-Headers",
    "Access-Control-Max-Age",
    "Access-Control-Request-Headers",
    "Access-Control-Request-Method",
    "Age",
    "Authorization",
    "Cache-Control",
    "Connection",
    "Content-Disposition",
    "Content-Encoding",
    "Content-Language",
    "Content-Length",
    "Content-Location",
    "Content-Range",
    "Content-Security-Policy",
    "Content-Security-Policy-Report-Only",
    "Content-Type",
    "Cookie",
    "Cookie2",
    "Cross-Origin-Embedder-Policy",
    "Cross-Origin-Embedder-Policy-Report-Only",
    "Cross-Origin-Opener-Policy",
    "Cross-Origin-Opener-Policy-Report-Only",
    "Cross-Origin-Resource-Policy",
    "DNT",
    "Date",
    "Default-Style",
    "ETag",
    "Expect",
    "Expires",
    "Host",
    "Icy-MetaInt",
    "Icy-Metadata",
    "If-Match",
    "If-Modified-Since",
    "If-None-Match",
    "If-Range",
    "If-Unmodified-Since",
    "Keep-Alive",
    "Last-Event-ID",
    "Last-Modified",
    "Link",
    "Location",
    "Origin",
    "Ping-From",
    "Ping-To",
    "Pragma",
    "Proxy-Authorization",
    "Proxy-Connection",
    "Purpose",
    "Range",
    "Referer",
    "Referrer-Policy",
    "Refresh",
    "Report-To",
    "Sec-Fetch-Dest",
    "Sec-Fetch-Mode",
    "Sec-WebSocket-Accept",
    "Sec-WebSocket-Extensions",
    "Sec-WebSocket-Key",
    "Sec-WebSocket-Protocol",
    "Sec-WebSocket-Version",
    "Server-Timing",
    "Service-Worker",
    "Service-Worker-Allowed",
    "Service-Worker-Navigation-Preload",
    "Set-Cookie",
    "Set-Cookie2",
    "SourceMap",
    "Strict-Transport-Security",
    "TE",
    "Timing-Allow-Origin",
    "Trailer",
    "Transfer-Encoding",
    "Upgrade",
    "Upgrade-Insecure-Requests",
    "User-Agent",
    "Vary",
    "Via",
    "X-Content-Type-Options",
    "X-DNS-Prefetch-Control",
    "X-Frame-Options",
    "X-SourceMap",
    "X-Temp-Tablet",
    "X-XSS-Protection",
};

comptime {
    if (known_names.len != 94) @compileError("HTTPHeaderName ABI must contain exactly 94 entries");
    // Verify known_names are grouped contiguously by lowercase first letter
    // so the 26-bucket lookup table is exact.
    var seen_bucket: [26]bool = @splat(false);
    var prev_bucket: ?usize = null;
    for (known_names) |name| {
        if (name.len == 0) @compileError("empty known HTTP header name");
        const c = name[0] | 0x20;
        if (c < 'a' or c > 'z') @compileError("known HTTP header name must start with ASCII letter");
        const bucket = c - 'a';
        if (prev_bucket == null or prev_bucket.? != bucket) {
            if (seen_bucket[bucket]) @compileError("known_names must be grouped contiguously by first letter");
            seen_bucket[bucket] = true;
            prev_bucket = bucket;
        }
    }
}

const known_lower_names: [known_names.len][]const u8 = blk: {
    @setEvalBranchQuota(20000);
    var result: [known_names.len][]const u8 = undefined;
    for (known_names, 0..) |name, idx| {
        var lower: [name.len]u8 = undefined;
        for (name, 0..) |ch, k| lower[k] = std.ascii.toLower(ch);
        const frozen = lower;
        result[idx] = &frozen;
    }
    break :blk result;
};

const BucketRange = struct { start: u8 = 0, end: u8 = 0 };

const known_letter_buckets: [26]BucketRange = blk: {
    var buckets: [26]BucketRange = @splat(.{});
    for (known_names, 0..) |name, idx| {
        const b = (name[0] | 0x20) - 'a';
        if (buckets[b].end == 0) {
            buckets[b].start = @intCast(idx);
        }
        buckets[b].end = @intCast(idx + 1);
    }
    break :blk buckets;
};

const known_min_len: usize = blk: {
    var min_len: usize = std.math.maxInt(usize);
    for (known_names) |name| min_len = @min(min_len, name.len);
    break :blk min_len;
};

const known_max_len: usize = blk: {
    var max_len: usize = 0;
    for (known_names) |name| max_len = @max(max_len, name.len);
    break :blk max_len;
};

const valid_name_lut: [256]bool = blk: {
    var lut: [256]bool = @splat(false);
    for ('a'..'z' + 1) |c| lut[c] = true;
    for ('A'..'Z' + 1) |c| lut[c] = true;
    for ('0'..'9' + 1) |c| lut[c] = true;
    for ("!#$%&'*+-.^_`|~") |c| lut[c] = true;
    break :blk lut;
};

inline fn eqlLowercaseAscii(lower_target: []const u8, raw: []const u8) bool {
    std.debug.assert(lower_target.len == raw.len);
    for (lower_target, raw) |expected, b| {
        const folded = if (b >= 'A' and b <= 'Z') b | 0x20 else b;
        if (expected != folded) return false;
    }
    return true;
}

inline fn eqlCaseInsensitiveAscii(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |ca, cb| {
        const fa = if (ca >= 'A' and ca <= 'Z') ca | 0x20 else ca;
        const fb = if (cb >= 'A' and cb <= 'Z') cb | 0x20 else cb;
        if (fa != fb) return false;
    }
    return true;
}

const UncommonSipHash = std.crypto.auth.siphash.SipHash64(1, 3);
const uncommon_index_threshold: usize = 16;

const UncommonContext = struct {
    seed: [UncommonSipHash.key_length]u8,

    pub fn hash(self: UncommonContext, key: []const u8) u64 {
        var hasher = UncommonSipHash.init(&self.seed);
        var buf: [64]u8 = undefined;
        var i: usize = 0;
        while (i < key.len) {
            const n = @min(buf.len, key.len - i);
            for (0..n) |k| {
                const b = key[i + k];
                buf[k] = if (b >= 'A' and b <= 'Z') b | 0x20 else b;
            }
            hasher.update(buf[0..n]);
            i += n;
        }
        return hasher.finalInt();
    }

    pub fn eql(_: UncommonContext, a: []const u8, b: []const u8) bool {
        return eqlCaseInsensitiveAscii(a, b);
    }
};

const UncommonMap = std.HashMapUnmanaged([]const u8, usize, UncommonContext, 80);

const UncommonIndex = struct {
    map: UncommonMap = .empty,
    ctx: UncommonContext,
};

pub const set_cookie_index: u8 = 75;
pub const cookie_index: u8 = 26;

pub fn knownName(index: u8) ?[]const u8 {
    if (index >= known_names.len) return null;
    return known_names[index];
}

pub fn knownNameIndex(name: []const u8) ?u8 {
    if (name.len < known_min_len or name.len > known_max_len) return null;
    const first = name[0] | 0x20;
    if (first < 'a' or first > 'z') return null;
    const range = known_letter_buckets[first - 'a'];
    var idx: usize = range.start;
    while (idx < range.end) : (idx += 1) {
        const candidate = known_lower_names[idx];
        if (candidate.len == name.len and eqlLowercaseAscii(candidate, name)) {
            return @intCast(idx);
        }
    }
    return null;
}

pub fn validName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |char| if (!valid_name_lut[char]) return false;
    return true;
}

pub fn normalizeValue(value: []const u8) []const u8 {
    var result = value;
    while (result.len != 0 and isHttpSpace(result[0])) result = result[1..];
    while (result.len != 0 and isHttpSpace(result[result.len - 1])) result = result[0 .. result.len - 1];
    return result;
}

fn isHttpSpace(char: u8) bool {
    return char == '\t' or char == '\n' or char == '\r' or char == ' ';
}

pub fn validValue(value: []const u8) bool {
    const SimdVec = @Vector(16, u8);
    const nul_v: SimdVec = @splat(0);
    const lf_v: SimdVec = @splat('\n');
    const cr_v: SimdVec = @splat('\r');
    var i: usize = 0;
    while (i + 16 <= value.len) : (i += 16) {
        const chunk: SimdVec = value[i..][0..16].*;
        const m0: u16 = @bitCast(chunk == nul_v);
        const m1: u16 = @bitCast(chunk == lf_v);
        const m2: u16 = @bitCast(chunk == cr_v);
        if ((m0 | m1 | m2) != 0) return false;
    }
    while (i < value.len) : (i += 1) {
        const char = value[i];
        if (char == 0 or char == '\n' or char == '\r') return false;
    }
    return true;
}

fn isForbiddenMethod(value: []const u8) bool {
    return std.ascii.eqlIgnoreCase(value, "CONNECT") or
        std.ascii.eqlIgnoreCase(value, "TRACE") or
        std.ascii.eqlIgnoreCase(value, "TRACK");
}

/// Fetch's "get, decode, and split" keeps quoted strings intact, so commas in
/// them do not manufacture separate override-method values.
fn containsForbiddenMethodValue(value: []const u8) bool {
    var start: usize = 0;
    var index: usize = 0;
    var quoted = false;
    var escaped = false;
    while (index <= value.len) : (index += 1) {
        if (index == value.len or (value[index] == ',' and !quoted)) {
            if (isForbiddenMethod(std.mem.trim(u8, value[start..index], " \t"))) return true;
            start = index + 1;
            continue;
        }
        const byte = value[index];
        if (quoted) {
            if (escaped) {
                escaped = false;
            } else if (byte == '\\') {
                escaped = true;
            } else if (byte == '"') {
                quoted = false;
            }
        } else if (byte == '"') {
            quoted = true;
        }
    }
    return false;
}

fn isMethodOverrideHeader(name: []const u8) bool {
    inline for (.{ "x-http-method", "x-http-method-override", "x-method-override" }) |override| {
        if (std.ascii.eqlIgnoreCase(name, override)) return true;
    }
    return false;
}

pub fn forbiddenRequestHeader(name: []const u8, value: []const u8) bool {
    inline for (.{
        "accept-charset",
        "accept-encoding",
        "access-control-request-headers",
        "access-control-request-method",
        "connection",
        "content-length",
        "cookie",
        "cookie2",
        "date",
        "dnt",
        "expect",
        "host",
        "keep-alive",
        "origin",
        "referer",
        "set-cookie",
        "te",
        "trailer",
        "transfer-encoding",
        "upgrade",
        "via",
    }) |forbidden| if (std.ascii.eqlIgnoreCase(name, forbidden)) return true;
    if ((name.len >= 6 and std.ascii.startsWithIgnoreCase(name, "proxy-")) or
        (name.len >= 4 and std.ascii.startsWithIgnoreCase(name, "sec-"))) return true;
    if (isMethodOverrideHeader(name)) return containsForbiddenMethodValue(value);
    return false;
}

fn corsUnsafeByte(byte: u8) bool {
    if (byte < 0x20 and byte != '\t') return true;
    return switch (byte) {
        '"', '(', ')', ':', '<', '>', '?', '@', '[', '\\', ']', '{', '}', 0x7f => true,
        else => false,
    };
}

fn corsLanguageByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or switch (byte) {
        ' ', '*', ',', '-', '.', ';', '=' => true,
        else => false,
    };
}

fn corsSafelistedMime(value: []const u8) bool {
    const semicolon = std.mem.indexOfScalar(u8, value, ';') orelse value.len;
    const essence = std.mem.trim(u8, value[0..semicolon], " \t");
    inline for (.{ "application/x-www-form-urlencoded", "multipart/form-data", "text/plain" }) |allowed| {
        if (std.ascii.eqlIgnoreCase(essence, allowed)) return true;
    }
    return false;
}

pub fn corsSafelistedRequestHeader(name: []const u8, value: []const u8) bool {
    if (value.len > 128) return false;
    if (std.ascii.eqlIgnoreCase(name, "accept")) {
        for (value) |byte| if (corsUnsafeByte(byte)) return false;
        return true;
    }
    if (std.ascii.eqlIgnoreCase(name, "accept-language") or std.ascii.eqlIgnoreCase(name, "content-language")) {
        for (value) |byte| if (!corsLanguageByte(byte)) return false;
        return true;
    }
    if (std.ascii.eqlIgnoreCase(name, "content-type")) {
        for (value) |byte| if (corsUnsafeByte(byte)) return false;
        return corsSafelistedMime(value);
    }
    return false;
}

fn noCorsSafelistedName(name: []const u8) bool {
    inline for (.{ "accept", "accept-language", "content-language", "content-type" }) |allowed| {
        if (std.ascii.eqlIgnoreCase(name, allowed)) return true;
    }
    return false;
}

const Entry = struct {
    /// Canonical WebCore spelling for known names (borrowed from `known_names`);
    /// owned first spelling for uncommon names. Comparisons always use `lower_name`
    /// (borrowed from `known_lower_names` for known headers, owned for uncommon).
    display_name: []const u8,
    lower_name: []const u8,
    value: []u8,
    known_index: ?u8,
    deleted: bool = false,

    fn deinit(self: Entry, allocator: std.mem.Allocator) void {
        if (self.deleted) return;
        if (self.known_index == null) {
            allocator.free(self.display_name);
            allocator.free(self.lower_name);
        }
        allocator.free(self.value);
    }
};

pub const SnapshotMode = enum { lower, display };

pub const Row = struct {
    name: []u8,
    value: []u8,

    fn deinit(self: Row, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.value);
    }
};

pub const Snapshot = struct {
    rows: []Row,

    pub fn deinit(self: Snapshot, allocator: std.mem.Allocator) void {
        for (self.rows) |row| row.deinit(allocator);
        allocator.free(self.rows);
    }
};

pub const Record = struct {
    allocator: std.mem.Allocator,
    refs: std.atomic.Value(usize) = .init(1),
    mutex: std.atomic.Mutex = .unlocked,
    guard: Guard = .none,
    /// Bitset tracking which of the 94 `known_names` are currently present in `entries`.
    known_present_mask: u128 = 0,
    live_count: usize = 0,
    uncommon_count: usize = 0,
    uncommon_count_approx: std.atomic.Value(usize) = .init(0),
    uncommon_index_ready: std.atomic.Value(bool) = .init(false),
    /// Lazily promoted SipHash-1-3 case-insensitive index (`lower_name -> entry_idx`)
    /// once `uncommon_count >= uncommon_index_threshold`, bounding custom-header
    /// lookup/insert/delete to amortized O(1) (#493 / #495 / #1231).
    uncommon_index: ?UncommonIndex = null,
    entries: std.ArrayListUnmanaged(Entry) = .empty,

    inline fn knownBit(index: u8) u128 {
        return @as(u128, 1) << @intCast(index);
    }

    pub fn create() Error!*Record {
        const allocator = std.heap.smp_allocator;
        const self = allocator.create(Record) catch return error.OutOfMemory;
        self.* = .{ .allocator = allocator };
        return self;
    }

    pub fn retain(self: *Record) *Record {
        _ = self.refs.fetchAdd(1, .monotonic);
        return self;
    }

    pub fn release(self: *Record) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        self.lock();
        if (self.uncommon_index) |*idx| {
            idx.map.deinit(self.allocator);
            self.uncommon_index = null;
        }
        for (self.entries.items) |entry| entry.deinit(self.allocator);
        self.entries.deinit(self.allocator);
        self.mutex.unlock();
        self.allocator.destroy(self);
    }

    fn lock(self: *Record) void {
        var spins: usize = 0;
        while (!self.mutex.tryLock()) : (spins += 1) {
            if ((spins & 0x3f) == 0x3f) std.Thread.yield() catch {} else std.atomic.spinLoopHint();
        }
    }

    fn findKnownLocked(self: *const Record, known_index: u8) ?usize {
        if ((self.known_present_mask & knownBit(known_index)) == 0) return null;
        for (self.entries.items, 0..) |entry, index| {
            if (!entry.deleted and entry.known_index == known_index) return index;
        }
        return null;
    }

    fn findUncommonLocked(self: *const Record, name: []const u8) ?usize {
        if (self.uncommon_index) |*idx| {
            return idx.map.getContext(name, idx.ctx);
        }
        for (self.entries.items, 0..) |entry, index| {
            if (!entry.deleted and entry.known_index == null and entry.lower_name.len == name.len and eqlLowercaseAscii(entry.lower_name, name)) {
                return index;
            }
        }
        return null;
    }

    fn findNameLocked(self: *const Record, name: []const u8) ?usize {
        if (knownNameIndex(name)) |ki| return self.findKnownLocked(ki);
        return self.findUncommonLocked(name);
    }

    fn ensureUncommonIndexLocked(self: *Record, preseeded: ?[UncommonSipHash.key_length]u8) Error!void {
        if (self.uncommon_index != null) return;
        const seed = preseeded orelse blk: {
            var s: [UncommonSipHash.key_length]u8 = undefined;
            engine_io.get().randomSecure(&s) catch return error.OutOfMemory;
            break :blk s;
        };
        var idx = UncommonIndex{ .ctx = .{ .seed = seed } };
        errdefer idx.map.deinit(self.allocator);
        idx.map.ensureTotalCapacityContext(self.allocator, @intCast(self.uncommon_count + 8), idx.ctx) catch return error.OutOfMemory;
        for (self.entries.items, 0..) |entry, i| {
            if (!entry.deleted and entry.known_index == null) {
                idx.map.putAssumeCapacityContext(entry.lower_name, i, idx.ctx);
            }
        }
        self.uncommon_index = idx;
        self.uncommon_index_ready.store(true, .release);
    }

    fn insertEntryLocked(self: *Record, entry: Entry, preseeded: ?[UncommonSipHash.key_length]u8) Error!void {
        const new_idx = self.entries.items.len;
        if (entry.known_index == null) {
            if (self.uncommon_index) |*idx| {
                idx.map.ensureUnusedCapacityContext(self.allocator, 1, idx.ctx) catch return error.OutOfMemory;
            }
        }
        self.entries.append(self.allocator, entry) catch return error.OutOfMemory;
        self.live_count += 1;
        if (entry.known_index) |ki| {
            self.known_present_mask |= knownBit(ki);
        } else {
            self.uncommon_count += 1;
            self.uncommon_count_approx.store(self.uncommon_count, .monotonic);
            if (self.uncommon_index) |*idx| {
                idx.map.putAssumeCapacityContext(entry.lower_name, new_idx, idx.ctx);
            } else if (self.uncommon_count >= uncommon_index_threshold) {
                // Best-effort promotion: if entropy/OOM fails, linear fallback remains exact.
                self.ensureUncommonIndexLocked(preseeded) catch {};
            }
        }
    }

    fn deleteEntryAtLocked(self: *Record, index: usize) void {
        const entry = &self.entries.items[index];
        std.debug.assert(!entry.deleted);
        if (entry.known_index == null) {
            if (self.uncommon_index) |*idx| {
                _ = idx.map.removeContext(entry.lower_name, idx.ctx);
            }
            self.uncommon_count -= 1;
            self.uncommon_count_approx.store(self.uncommon_count, .monotonic);
        }
        entry.deinit(self.allocator);
        entry.deleted = true;
        self.live_count -= 1;
    }

    fn maybeCompactLocked(self: *Record) void {
        if (self.live_count == 0) {
            self.entries.clearRetainingCapacity();
            if (self.uncommon_index) |*idx| idx.map.clearRetainingCapacity();
            return;
        }
        if (self.entries.items.len < 32 or self.live_count * 2 > self.entries.items.len) return;
        var write_idx: usize = 0;
        for (self.entries.items) |entry| {
            if (entry.deleted) continue;
            self.entries.items[write_idx] = entry;
            write_idx += 1;
        }
        std.debug.assert(write_idx == self.live_count);
        self.entries.items.len = write_idx;
        if (self.uncommon_index) |*idx| {
            idx.map.clearRetainingCapacity();
            for (self.entries.items, 0..) |entry, i| {
                if (entry.known_index == null) {
                    idx.map.putAssumeCapacityContext(entry.lower_name, i, idx.ctx);
                }
            }
        }
    }

    fn removeKnownLocked(self: *Record, known_index: u8) void {
        const bit = knownBit(known_index);
        if ((self.known_present_mask & bit) == 0) return;
        for (self.entries.items, 0..) |entry, index| {
            if (entry.deleted or entry.known_index != known_index) continue;
            self.deleteEntryAtLocked(index);
            if (known_index != set_cookie_index) break;
        }
        self.known_present_mask &= ~bit;
        self.maybeCompactLocked();
    }

    fn removeNameLocked(self: *Record, name: []const u8) void {
        if (knownNameIndex(name)) |ki| {
            self.removeKnownLocked(ki);
            return;
        }
        if (self.findUncommonLocked(name)) |index| {
            self.deleteEntryAtLocked(index);
            self.maybeCompactLocked();
        }
    }

    fn removePrivilegedNoCorsLocked(self: *Record) void {
        self.removeKnownLocked(comptime knownNameIndex("Range").?);
    }

    fn validateGuardLocked(self: *const Record, name: []const u8, value: []const u8) Error!bool {
        return switch (self.guard) {
            .none, .request_no_cors => true,
            .immutable => error.Immutable,
            .request => !forbiddenRequestHeader(name, value),
            .response => !std.ascii.eqlIgnoreCase(name, "set-cookie") and !std.ascii.eqlIgnoreCase(name, "set-cookie2"),
        };
    }

    pub fn setGuard(self: *Record, guard: Guard) void {
        self.lock();
        defer self.mutex.unlock();
        self.guard = guard;
    }

    pub fn getGuard(self: *Record) Guard {
        self.lock();
        defer self.mutex.unlock();
        return self.guard;
    }

    /// Empty the underlying list without consulting the Headers API guard.
    /// Fetch construction uses this after it has copied the initializer.
    pub fn clear(self: *Record) void {
        self.lock();
        defer self.mutex.unlock();
        if (self.uncommon_index) |*idx| idx.map.clearRetainingCapacity();
        for (self.entries.items) |entry| entry.deinit(self.allocator);
        self.entries.clearRetainingCapacity();
        self.known_present_mask = 0;
        self.live_count = 0;
        self.uncommon_count = 0;
        self.uncommon_count_approx.store(0, .monotonic);
    }

    fn lowerAlloc(self: *Record, name: []const u8) Error![]u8 {
        const lower = self.allocator.alloc(u8, name.len) catch return error.OutOfMemory;
        for (name, lower) |char, *slot| slot.* = std.ascii.toLower(char);
        return lower;
    }

    fn makeEntry(self: *Record, name: []const u8, value: []const u8, known_index: ?u8) Error!Entry {
        if (known_index) |index| {
            const owned_value = self.allocator.dupe(u8, value) catch return error.OutOfMemory;
            return .{
                .display_name = known_names[index],
                .lower_name = known_lower_names[index],
                .value = owned_value,
                .known_index = index,
            };
        }
        const display = self.allocator.dupe(u8, name) catch return error.OutOfMemory;
        errdefer self.allocator.free(display);
        const lower = try self.lowerAlloc(name);
        errdefer self.allocator.free(lower);
        const owned_value = self.allocator.dupe(u8, value) catch return error.OutOfMemory;
        return .{ .display_name = display, .lower_name = lower, .value = owned_value, .known_index = null };
    }

    fn maybePreseedUncommon(self: *const Record, known_index: ?u8) ?[UncommonSipHash.key_length]u8 {
        if (known_index != null) return null;
        if (self.uncommon_index_ready.load(.acquire)) return null;
        if (self.uncommon_count_approx.load(.monotonic) + 1 < uncommon_index_threshold) return null;
        var s: [UncommonSipHash.key_length]u8 = undefined;
        engine_io.get().randomSecure(&s) catch return null;
        return s;
    }

    fn appendWithKnownLocked(self: *Record, name: []const u8, value: []const u8, known_index: ?u8, preseeded: ?[UncommonSipHash.key_length]u8, cookie_semicolon: bool) Error!void {
        if (known_index) |ki| {
            if (ki != set_cookie_index) {
                if (self.findKnownLocked(ki)) |index| {
                    const entry = &self.entries.items[index];
                    // Fetch spec joins Cookie headers with `, ` on JS Headers;
                    // privileged WebCore HTTPHeaderMap ABI uses `; ` (#314).
                    const separator: []const u8 = if (ki == cookie_index and cookie_semicolon) "; " else ", ";
                    const joined = std.mem.concat(self.allocator, u8, &.{ entry.value, separator, value }) catch return error.OutOfMemory;
                    self.allocator.free(entry.value);
                    entry.value = joined;
                    return;
                }
            }
            const entry = try self.makeEntry(name, value, ki);
            errdefer entry.deinit(self.allocator);
            try self.insertEntryLocked(entry, preseeded);
            return;
        }

        if (self.findUncommonLocked(name)) |index| {
            const entry = &self.entries.items[index];
            const joined = std.mem.concat(self.allocator, u8, &.{ entry.value, ", ", value }) catch return error.OutOfMemory;
            self.allocator.free(entry.value);
            entry.value = joined;
            return;
        }

        const entry = try self.makeEntry(name, value, null);
        errdefer entry.deinit(self.allocator);
        try self.insertEntryLocked(entry, preseeded);
    }

    fn appendLocked(self: *Record, name: []const u8, value: []const u8, preseeded: ?[UncommonSipHash.key_length]u8) Error!void {
        return self.appendWithKnownLocked(name, value, knownNameIndex(name), preseeded, true);
    }

    /// Privileged mutation of the underlying header list. Network and private
    /// ABI adapters use this path; JavaScript Headers methods use appendGuarded.
    pub fn append(self: *Record, name: []const u8, raw_value: []const u8) Error!void {
        if (!validName(name)) return error.InvalidName;
        const value = normalizeValue(raw_value);
        if (!validValue(value)) return error.InvalidValue;
        const known_index = knownNameIndex(name);
        const preseeded = self.maybePreseedUncommon(known_index);
        self.lock();
        defer self.mutex.unlock();
        try self.appendWithKnownLocked(name, value, known_index, preseeded, true);
    }

    pub fn appendGuarded(self: *Record, name: []const u8, raw_value: []const u8) Error!void {
        if (!validName(name)) return error.InvalidName;
        const value = normalizeValue(raw_value);
        if (!validValue(value)) return error.InvalidValue;
        const known_index = knownNameIndex(name);
        const preseeded = self.maybePreseedUncommon(known_index);
        self.lock();
        defer self.mutex.unlock();
        if (!try self.validateGuardLocked(name, value)) return;
        // Validate forbidden method-override headers against the combined
        // existing + ", " + incoming value so split quoted chunks cannot
        // smuggle an unquoted TRACE/CONNECT/TRACK token (#290).
        if (self.guard == .request and isMethodOverrideHeader(name)) {
            const existing_idx = if (known_index) |ki| self.findKnownLocked(ki) else self.findUncommonLocked(name);
            if (existing_idx) |index| {
                const stored = self.entries.items[index].value;
                const combined = std.mem.concat(self.allocator, u8, &.{ stored, ", ", value }) catch return error.OutOfMemory;
                defer self.allocator.free(combined);
                if (containsForbiddenMethodValue(combined)) return;
            }
        }
        if (self.guard == .request_no_cors) {
            const existing_idx = if (known_index) |ki| self.findKnownLocked(ki) else self.findUncommonLocked(name);
            const previous = if (existing_idx) |index| self.entries.items[index].value else null;
            const appended_len = std.math.add(usize, 2, value.len) catch return;
            const combined_len = if (previous) |stored| std.math.add(usize, stored.len, appended_len) catch return else value.len;
            if (combined_len > 128) return;
            var combined_storage: [128]u8 = undefined;
            const combined = if (previous) |stored| blk: {
                @memcpy(combined_storage[0..stored.len], stored);
                @memcpy(combined_storage[stored.len .. stored.len + 2], ", ");
                @memcpy(combined_storage[stored.len + 2 .. combined_len], value);
                break :blk combined_storage[0..combined_len];
            } else value;
            if (!corsSafelistedRequestHeader(name, combined)) return;
        }
        try self.appendWithKnownLocked(name, value, known_index, preseeded, false);
        if (self.guard == .request_no_cors) self.removePrivilegedNoCorsLocked();
    }

    pub fn appendKnown(self: *Record, index: u8, raw_value: []const u8) Error!void {
        const name = knownName(index) orelse return error.InvalidName;
        const value = normalizeValue(raw_value);
        if (!validValue(value)) return error.InvalidValue;
        self.lock();
        defer self.mutex.unlock();
        try self.appendWithKnownLocked(name, value, index, null, true);
    }

    /// Import a header row that has already been parsed by an HTTP parser.
    /// Unlike the WebIDL mutation path, this deliberately preserves value
    /// bytes without trimming or re-validating them. It matches the pinned
    /// `HTTPHeaderMap` adapter semantics: known duplicates combine, Cookie
    /// uses `; `, Set-Cookie stays multi-row, and uncommon duplicates replace
    /// the value while retaining the first name spelling.
    pub fn putParsed(self: *Record, name: []const u8, value: []const u8) Error!void {
        const known_index = knownNameIndex(name);
        const preseeded = self.maybePreseedUncommon(known_index);

        self.lock();
        defer self.mutex.unlock();

        if (known_index) |ki| {
            if (ki != set_cookie_index) {
                if (self.findKnownLocked(ki)) |index| {
                    const entry = &self.entries.items[index];
                    const separator: []const u8 = if (ki == cookie_index) "; " else ", ";
                    const joined = std.mem.concat(self.allocator, u8, &.{ entry.value, separator, value }) catch return error.OutOfMemory;
                    self.allocator.free(entry.value);
                    entry.value = joined;
                    return;
                }
            }
            const entry = try self.makeEntry(name, value, ki);
            errdefer entry.deinit(self.allocator);
            try self.insertEntryLocked(entry, preseeded);
            return;
        }

        if (self.findUncommonLocked(name)) |index| {
            const entry = &self.entries.items[index];
            const replacement = self.allocator.dupe(u8, value) catch return error.OutOfMemory;
            self.allocator.free(entry.value);
            entry.value = replacement;
            return;
        }

        const entry = try self.makeEntry(name, value, null);
        errdefer entry.deinit(self.allocator);
        try self.insertEntryLocked(entry, preseeded);
    }

    fn setWithKnownLocked(self: *Record, name: []const u8, value: []const u8, known_index: ?u8, preseeded: ?[UncommonSipHash.key_length]u8) Error!void {
        if (known_index) |ki| {
            const bit = knownBit(ki);
            if ((self.known_present_mask & bit) != 0) {
                if (ki != set_cookie_index) {
                    if (self.findKnownLocked(ki)) |found| {
                        const new_val = self.allocator.dupe(u8, value) catch return error.OutOfMemory;
                        self.allocator.free(self.entries.items[found].value);
                        self.entries.items[found].value = new_val;
                        return;
                    }
                } else {
                    const new_val = self.allocator.dupe(u8, value) catch return error.OutOfMemory;
                    var first: ?usize = null;
                    for (self.entries.items, 0..) |entry, index| {
                        if (entry.deleted or entry.known_index != set_cookie_index) continue;
                        if (first == null) {
                            first = index;
                            continue;
                        }
                        self.deleteEntryAtLocked(index);
                    }
                    if (first) |found| {
                        self.allocator.free(self.entries.items[found].value);
                        self.entries.items[found].value = new_val;
                        self.maybeCompactLocked();
                        return;
                    }
                    self.allocator.free(new_val);
                }
            }
            const entry = try self.makeEntry(name, value, ki);
            errdefer entry.deinit(self.allocator);
            try self.insertEntryLocked(entry, preseeded);
            return;
        }

        const replacement = try self.makeEntry(name, value, null);
        var owns_replacement = true;
        defer if (owns_replacement) replacement.deinit(self.allocator);

        if (self.findUncommonLocked(name)) |found| {
            const old = self.entries.items[found];
            // Keep the hash index key pointing at the live `replacement.lower_name`
            // before freeing `old`.
            if (self.uncommon_index) |*idx| {
                const map_entry = idx.map.getEntryContext(old.lower_name, idx.ctx).?;
                map_entry.key_ptr.* = replacement.lower_name;
            }
            self.entries.items[found] = replacement;
            owns_replacement = false;
            old.deinit(self.allocator);
        } else {
            try self.insertEntryLocked(replacement, preseeded);
            owns_replacement = false;
        }
    }

    fn setLocked(self: *Record, name: []const u8, value: []const u8, preseeded: ?[UncommonSipHash.key_length]u8) Error!void {
        return self.setWithKnownLocked(name, value, knownNameIndex(name), preseeded);
    }

    pub fn set(self: *Record, name: []const u8, raw_value: []const u8) Error!void {
        if (!validName(name)) return error.InvalidName;
        const value = normalizeValue(raw_value);
        if (!validValue(value)) return error.InvalidValue;
        const known_index = knownNameIndex(name);
        const preseeded = self.maybePreseedUncommon(known_index);
        self.lock();
        defer self.mutex.unlock();
        try self.setWithKnownLocked(name, value, known_index, preseeded);
    }

    pub fn setGuarded(self: *Record, name: []const u8, raw_value: []const u8) Error!void {
        if (!validName(name)) return error.InvalidName;
        const value = normalizeValue(raw_value);
        if (!validValue(value)) return error.InvalidValue;
        const known_index = knownNameIndex(name);
        const preseeded = self.maybePreseedUncommon(known_index);
        self.lock();
        defer self.mutex.unlock();
        if (!try self.validateGuardLocked(name, value)) return;
        if (self.guard == .request_no_cors and !corsSafelistedRequestHeader(name, value)) return;
        try self.setWithKnownLocked(name, value, known_index, preseeded);
        if (self.guard == .request_no_cors) self.removePrivilegedNoCorsLocked();
    }

    pub fn setKnown(self: *Record, index: u8, raw_value: []const u8) Error!void {
        const name = knownName(index) orelse return error.InvalidName;
        const value = normalizeValue(raw_value);
        if (!validValue(value)) return error.InvalidValue;
        self.lock();
        defer self.mutex.unlock();
        try self.setWithKnownLocked(name, value, index, null);
    }

    pub fn remove(self: *Record, name: []const u8) Error!void {
        if (!validName(name)) return error.InvalidName;
        const known_index = knownNameIndex(name);
        self.lock();
        defer self.mutex.unlock();
        if (known_index) |ki| self.removeKnownLocked(ki) else self.removeNameLocked(name);
    }

    pub fn removeGuarded(self: *Record, name: []const u8) Error!void {
        if (!validName(name)) return error.InvalidName;
        const known_index = knownNameIndex(name);
        self.lock();
        defer self.mutex.unlock();
        if (!try self.validateGuardLocked(name, "")) return;
        if (self.guard == .request_no_cors and
            !noCorsSafelistedName(name) and
            !std.ascii.eqlIgnoreCase(name, "range")) return;
        if (known_index) |ki| {
            if ((self.known_present_mask & knownBit(ki)) == 0) return;
            self.removeKnownLocked(ki);
        } else {
            if (self.findUncommonLocked(name) == null) return;
            self.removeNameLocked(name);
        }
        if (self.guard == .request_no_cors) self.removePrivilegedNoCorsLocked();
    }

    pub fn removeKnown(self: *Record, index: u8) void {
        if (index >= known_names.len) return;
        self.lock();
        defer self.mutex.unlock();
        self.removeKnownLocked(index);
    }

    pub fn has(self: *Record, name: []const u8) Error!bool {
        if (!validName(name)) return error.InvalidName;
        const known_index = knownNameIndex(name);
        self.lock();
        defer self.mutex.unlock();
        if (known_index) |ki| return (self.known_present_mask & knownBit(ki)) != 0;
        return self.findUncommonLocked(name) != null;
    }

    pub fn hasKnown(self: *Record, index: u8) bool {
        if (index >= known_names.len) return false;
        self.lock();
        defer self.mutex.unlock();
        return (self.known_present_mask & knownBit(index)) != 0;
    }

    fn getKnownCopyLocked(self: *const Record, allocator: std.mem.Allocator, ki: u8) Error!?[]u8 {
        if ((self.known_present_mask & knownBit(ki)) == 0) return null;
        if (ki != set_cookie_index) {
            for (self.entries.items) |entry| {
                if (!entry.deleted and entry.known_index == ki) {
                    return allocator.dupe(u8, entry.value) catch return error.OutOfMemory;
                }
            }
            return null;
        }
        var total: usize = 0;
        var matches: usize = 0;
        for (self.entries.items) |entry| if (!entry.deleted and entry.known_index == set_cookie_index) {
            total = std.math.add(usize, total, entry.value.len) catch return error.OutOfMemory;
            if (matches != 0) total = std.math.add(usize, total, 2) catch return error.OutOfMemory;
            matches += 1;
        };
        if (matches == 0) return null;
        const result = allocator.alloc(u8, total) catch return error.OutOfMemory;
        var used: usize = 0;
        var seen: usize = 0;
        for (self.entries.items) |entry| if (!entry.deleted and entry.known_index == set_cookie_index) {
            if (seen != 0) {
                @memcpy(result[used .. used + 2], ", ");
                used += 2;
            }
            @memcpy(result[used .. used + entry.value.len], entry.value);
            used += entry.value.len;
            seen += 1;
        };
        return result;
    }

    /// Caller owns the returned byte slice. Set-Cookie is joined with `, ` for
    /// `get`, while iterator snapshots keep its rows separate.
    pub fn getCopy(self: *Record, allocator: std.mem.Allocator, name: []const u8) Error!?[]u8 {
        if (!validName(name)) return error.InvalidName;
        const known_index = knownNameIndex(name);

        self.lock();
        defer self.mutex.unlock();
        if (known_index) |ki| return self.getKnownCopyLocked(allocator, ki);
        if (self.findUncommonLocked(name)) |idx| {
            return allocator.dupe(u8, self.entries.items[idx].value) catch return error.OutOfMemory;
        }
        return null;
    }

    pub fn getKnownCopy(self: *Record, allocator: std.mem.Allocator, index: u8) Error!?[]u8 {
        if (index >= known_names.len) return error.InvalidName;
        self.lock();
        defer self.mutex.unlock();
        return self.getKnownCopyLocked(allocator, index);
    }

    pub fn isEmpty(self: *Record) bool {
        self.lock();
        defer self.mutex.unlock();
        return self.live_count == 0;
    }

    pub fn count(self: *Record) usize {
        self.lock();
        defer self.mutex.unlock();
        return self.live_count;
    }

    pub fn clone(self: *Record) Error!*Record {
        const result = try Record.create();
        errdefer result.release();
        const preseeded: ?[UncommonSipHash.key_length]u8 = if (self.uncommon_count_approx.load(.monotonic) >= uncommon_index_threshold) blk: {
            var s: [UncommonSipHash.key_length]u8 = undefined;
            engine_io.get().randomSecure(&s) catch break :blk null;
            break :blk s;
        } else null;
        self.lock();
        defer self.mutex.unlock();
        result.guard = self.guard;
        result.entries.ensureTotalCapacity(result.allocator, self.live_count) catch return error.OutOfMemory;
        for (self.entries.items) |entry| {
            if (entry.deleted) continue;
            const copied = result.makeEntry(entry.display_name, entry.value, entry.known_index) catch return error.OutOfMemory;
            errdefer copied.deinit(result.allocator);
            try result.insertEntryLocked(copied, preseeded);
        }
        return result;
    }

    pub fn cloneWithGuard(self: *Record, guard: Guard) Error!*Record {
        const result = try self.clone();
        result.guard = guard;
        return result;
    }

    pub fn snapshot(self: *Record, allocator: std.mem.Allocator, mode: SnapshotMode) Error!Snapshot {
        const rows = blk: {
            self.lock();
            defer self.mutex.unlock();
            const out = allocator.alloc(Row, self.live_count) catch return error.OutOfMemory;
            var initialized: usize = 0;
            errdefer {
                for (out[0..initialized]) |row| row.deinit(allocator);
                allocator.free(out);
            }
            for (self.entries.items) |entry| {
                if (entry.deleted) continue;
                const name = allocator.dupe(u8, if (mode == .lower) entry.lower_name else entry.display_name) catch return error.OutOfMemory;
                const header_value = allocator.dupe(u8, entry.value) catch {
                    allocator.free(name);
                    return error.OutOfMemory;
                };
                out[initialized] = .{ .name = name, .value = header_value };
                initialized += 1;
            }
            std.debug.assert(initialized == out.len);
            break :blk out;
        };
        // Sort caller-owned rows OUTSIDE `self.mutex` (#278).
        // Stable block sort keeps Set-Cookie rows in insertion order while the
        // sentinel comparison moves the entire cookie run after normal names.
        std.sort.block(Row, rows, {}, struct {
            fn lessThan(_: void, left: Row, right: Row) bool {
                const left_cookie = std.ascii.eqlIgnoreCase(left.name, "set-cookie");
                const right_cookie = std.ascii.eqlIgnoreCase(right.name, "set-cookie");
                if (left_cookie != right_cookie) return !left_cookie;
                if (left_cookie) return false;
                return std.ascii.orderIgnoreCase(left.name, right.name) == .lt;
            }
        }.lessThan);
        return .{ .rows = rows };
    }

    /// Snapshot sorted strictly alphabetically by lowercase name per WHATWG
    /// Fetch spec (`Headers` iteration), preserving insertion order among
    /// multiple `set-cookie` entries (#315).
    pub fn snapshotFetchSorted(self: *Record, allocator: std.mem.Allocator) Error!Snapshot {
        const rows = blk: {
            self.lock();
            defer self.mutex.unlock();
            const out = allocator.alloc(Row, self.live_count) catch return error.OutOfMemory;
            var initialized: usize = 0;
            errdefer {
                for (out[0..initialized]) |row| row.deinit(allocator);
                allocator.free(out);
            }
            for (self.entries.items) |entry| {
                if (entry.deleted) continue;
                const name = allocator.dupe(u8, entry.lower_name) catch return error.OutOfMemory;
                const header_value = allocator.dupe(u8, entry.value) catch {
                    allocator.free(name);
                    return error.OutOfMemory;
                };
                out[initialized] = .{ .name = name, .value = header_value };
                initialized += 1;
            }
            std.debug.assert(initialized == out.len);
            break :blk out;
        };
        std.sort.block(Row, rows, {}, struct {
            fn lessThan(_: void, left: Row, right: Row) bool {
                return std.ascii.orderIgnoreCase(left.name, right.name) == .lt;
            }
        }.lessThan);
        return .{ .rows = rows };
    }

    /// O(1)-absent copy of all `set-cookie` values in insertion order (#316).
    /// Caller owns each returned slice and the outer slice.
    pub fn getSetCookieCopy(self: *Record, allocator: std.mem.Allocator) Error![][]u8 {
        self.lock();
        defer self.mutex.unlock();
        if ((self.known_present_mask & knownBit(set_cookie_index)) == 0) {
            return allocator.alloc([]u8, 0) catch return error.OutOfMemory;
        }
        var sc_count: usize = 0;
        for (self.entries.items) |entry| {
            if (!entry.deleted and entry.known_index == set_cookie_index) sc_count += 1;
        }
        const out = allocator.alloc([]u8, sc_count) catch return error.OutOfMemory;
        var initialized: usize = 0;
        errdefer {
            for (out[0..initialized]) |s| allocator.free(s);
            allocator.free(out);
        }
        for (self.entries.items) |entry| {
            if (!entry.deleted and entry.known_index == set_cookie_index) {
                out[initialized] = allocator.dupe(u8, entry.value) catch return error.OutOfMemory;
                initialized += 1;
            }
        }
        return out;
    }

    /// Snapshot in the order used by Bun 4982b91e's response adapters:
    /// Set-Cookie rows first, then known/common headers in insertion order,
    /// then uncommon headers in insertion order.
    pub fn responseSnapshot(self: *Record, allocator: std.mem.Allocator) Error!Snapshot {
        self.lock();
        defer self.mutex.unlock();
        const rows = allocator.alloc(Row, self.live_count) catch return error.OutOfMemory;
        var initialized: usize = 0;
        errdefer {
            for (rows[0..initialized]) |row| row.deinit(allocator);
            allocator.free(rows);
        }
        for (0..3) |category| {
            for (self.entries.items) |entry| {
                if (entry.deleted) continue;
                const selected = switch (category) {
                    0 => entry.known_index == set_cookie_index,
                    1 => entry.known_index != null and entry.known_index != set_cookie_index,
                    2 => entry.known_index == null,
                    else => unreachable,
                };
                if (!selected) continue;
                const name = allocator.dupe(u8, entry.display_name) catch return error.OutOfMemory;
                const header_value = allocator.dupe(u8, entry.value) catch {
                    allocator.free(name);
                    return error.OutOfMemory;
                };
                rows[initialized] = .{ .name = name, .value = header_value };
                initialized += 1;
            }
        }
        std.debug.assert(initialized == rows.len);
        return .{ .rows = rows };
    }
};

test "FetchHeaders combines normal values and preserves Set-Cookie rows" {
    const headers = try Record.create();
    defer headers.release();
    try headers.append("X-Test", " one ");
    try headers.append("x-test", "two");
    try headers.append("Cookie", "a=1");
    try headers.append("cookie", "b=2");
    try headers.append("Set-Cookie", "a=1");
    try headers.append("set-cookie", "b=2");

    const test_value = (try headers.getCopy(std.testing.allocator, "x-test")).?;
    defer std.testing.allocator.free(test_value);
    try std.testing.expectEqualStrings("one, two", test_value);
    const cookie_value = (try headers.getCopy(std.testing.allocator, "cookie")).?;
    defer std.testing.allocator.free(cookie_value);
    try std.testing.expectEqualStrings("a=1; b=2", cookie_value);
    const set_cookie = (try headers.getCopy(std.testing.allocator, "set-cookie")).?;
    defer std.testing.allocator.free(set_cookie);
    try std.testing.expectEqualStrings("a=1, b=2", set_cookie);
    try std.testing.expectEqual(@as(usize, 4), headers.count());

    const rows = try headers.snapshot(std.testing.allocator, .lower);
    defer rows.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("cookie", rows.rows[0].name);
    try std.testing.expectEqualStrings("x-test", rows.rows[1].name);
    try std.testing.expectEqualStrings("set-cookie", rows.rows[2].name);
    try std.testing.expectEqualStrings("a=1", rows.rows[2].value);
    try std.testing.expectEqualStrings("b=2", rows.rows[3].value);
}

test "FetchHeaders validates atomically and clones independently" {
    const headers = try Record.create();
    defer headers.release();
    try headers.append("Accept", "text/plain");
    try std.testing.expectError(error.InvalidName, headers.append("bad name", "value"));
    try std.testing.expectError(error.InvalidValue, headers.set("Accept", "bad\rvalue"));
    const original = (try headers.getKnownCopy(std.testing.allocator, 0)).?;
    defer std.testing.allocator.free(original);
    try std.testing.expectEqualStrings("text/plain", original);

    const cloned = try headers.clone();
    defer cloned.release();
    try cloned.setKnown(0, "application/json");
    const changed = (try cloned.getKnownCopy(std.testing.allocator, 0)).?;
    defer std.testing.allocator.free(changed);
    try std.testing.expectEqualStrings("application/json", changed);
    const unchanged = (try headers.getKnownCopy(std.testing.allocator, 0)).?;
    defer std.testing.allocator.free(unchanged);
    try std.testing.expectEqualStrings("text/plain", unchanged);
}

test "FetchHeaders imports parsed HTTP rows without WebIDL normalization" {
    const headers = try Record.create();
    defer headers.release();
    try headers.putParsed("Accept", " one ");
    try headers.putParsed("accept", "two");
    try headers.putParsed("Cookie", "a=1");
    try headers.putParsed("cookie", "b=2");
    try headers.putParsed("X-Raw", "first");
    try headers.putParsed("x-raw", "last");
    try headers.putParsed("Set-Cookie", "a=1");
    try headers.putParsed("set-cookie", "b=2");

    const accept = (try headers.getCopy(std.testing.allocator, "accept")).?;
    defer std.testing.allocator.free(accept);
    try std.testing.expectEqualStrings(" one , two", accept);
    const cookie = (try headers.getCopy(std.testing.allocator, "cookie")).?;
    defer std.testing.allocator.free(cookie);
    try std.testing.expectEqualStrings("a=1; b=2", cookie);
    const raw = (try headers.getCopy(std.testing.allocator, "x-raw")).?;
    defer std.testing.allocator.free(raw);
    try std.testing.expectEqualStrings("last", raw);
    try std.testing.expectEqual(@as(usize, 5), headers.count());
}

test "FetchHeaders response snapshot uses pinned category order" {
    const headers = try Record.create();
    defer headers.release();
    try headers.append("X-First", "x");
    try headers.append("Set-Cookie", "a=1");
    try headers.append("Date", "today");
    try headers.append("set-cookie", "b=2");
    try headers.append("Accept", "text/plain");

    const snapshot = try headers.responseSnapshot(std.testing.allocator);
    defer snapshot.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 5), snapshot.rows.len);
    try std.testing.expectEqualStrings("Set-Cookie", snapshot.rows[0].name);
    try std.testing.expectEqualStrings("a=1", snapshot.rows[0].value);
    try std.testing.expectEqualStrings("Set-Cookie", snapshot.rows[1].name);
    try std.testing.expectEqualStrings("b=2", snapshot.rows[1].value);
    try std.testing.expectEqualStrings("Date", snapshot.rows[2].name);
    try std.testing.expectEqualStrings("Accept", snapshot.rows[3].name);
    try std.testing.expectEqualStrings("X-First", snapshot.rows[4].name);
}

test "FetchHeaders guards enforce Fetch mutation algorithms" {
    const request = try Record.create();
    defer request.release();
    request.setGuard(.request);
    try request.appendGuarded("Cookie", "secret=1");
    try request.appendGuarded("Sec-Fetch-Site", "same-origin");
    try request.appendGuarded("X-HTTP-Method-Override", "GET, track ");
    try std.testing.expect(request.isEmpty());
    try request.appendGuarded("X-HTTP-Method-Override", "\",TRACE\",");
    try std.testing.expect(try request.has("x-http-method-override"));

    const response = try Record.create();
    defer response.release();
    response.setGuard(.response);
    try response.appendGuarded("Set-Cookie", "secret=1");
    try response.appendGuarded("X-Visible", "yes");
    try std.testing.expect(!try response.has("set-cookie"));
    try std.testing.expect(try response.has("x-visible"));

    response.setGuard(.immutable);
    try std.testing.expectError(error.Immutable, response.appendGuarded("X-New", "no"));
    try std.testing.expectError(error.Immutable, response.setGuarded("X-Visible", "no"));
    try std.testing.expectError(error.Immutable, response.removeGuarded("X-Visible"));
}

test "FetchHeaders no-CORS guards combine atomically and remove privileged Range" {
    const headers = try Record.create();
    defer headers.release();
    headers.setGuard(.request_no_cors);

    var long_value: [127]u8 = undefined;
    @memset(&long_value, 's');
    try headers.appendGuarded("Accept", long_value[0..]);
    try headers.appendGuarded("Accept", "");
    const unchanged = (try headers.getCopy(std.testing.allocator, "accept")).?;
    defer std.testing.allocator.free(unchanged);
    try std.testing.expectEqualStrings(long_value[0..], unchanged);
    var too_long: [129]u8 = undefined;
    @memcpy(too_long[0..127], long_value[0..]);
    @memcpy(too_long[127..129], ", ");
    try headers.setGuarded("Accept", too_long[0..]);
    try headers.appendGuarded("X-Unsafe", "ignored");
    try headers.setGuarded("Content-Type", "application/json");
    try std.testing.expect(!try headers.has("x-unsafe"));
    try std.testing.expect(!try headers.has("content-type"));

    // A privileged API can seed Range. A no-op mutation preserves it, while a
    // successful unprivileged mutation removes it after publication.
    try headers.append("Range", "bytes=0-9");
    try headers.removeGuarded("Accept-Language");
    try std.testing.expect(try headers.has("range"));
    try headers.setGuarded("Content-Type", "text/plain;charset=UTF-8");
    try std.testing.expect(!try headers.has("range"));
    try std.testing.expect(try headers.has("content-type"));
}

test "FetchHeaders no-CORS guarded appends serialize shared mutations" {
    const headers = try Record.create();
    defer headers.release();
    headers.setGuard(.request_no_cors);
    const Worker = struct {
        fn run(record: *Record) void {
            for (0..100) |_| record.appendGuarded("Accept", "a") catch return;
        }
    };
    var threads: [8]std.Thread = undefined;
    for (&threads) |*thread| thread.* = try std.Thread.spawn(.{}, Worker.run, .{headers});
    for (&threads) |*thread| thread.join();
    const value = (try headers.getCopy(std.testing.allocator, "accept")).?;
    defer std.testing.allocator.free(value);
    try std.testing.expect(value.len <= 128);
    try std.testing.expect(corsSafelistedRequestHeader("accept", value));
}

test "FetchHeaders bucketed knownNameIndex, SIMD validValue, and bitset invariants (#1182)" {
    // 1. Exhaustive verification of all 94 known names in original, lower, and upper case.
    var upper_buf: [64]u8 = undefined;
    for (known_names, 0..) |name, idx| {
        try std.testing.expectEqual(@as(?u8, @intCast(idx)), knownNameIndex(name));
        try std.testing.expectEqual(@as(?u8, @intCast(idx)), knownNameIndex(known_lower_names[idx]));
        for (name, 0..) |c, k| upper_buf[k] = std.ascii.toUpper(c);
        try std.testing.expectEqual(@as(?u8, @intCast(idx)), knownNameIndex(upper_buf[0..name.len]));
    }
    try std.testing.expectEqual(@as(?u8, null), knownNameIndex(""));
    try std.testing.expectEqual(@as(?u8, null), knownNameIndex("a"));
    try std.testing.expectEqual(@as(?u8, null), knownNameIndex("1-Invalid"));
    try std.testing.expectEqual(@as(?u8, null), knownNameIndex("X-Custom-Unknown"));
    try std.testing.expectEqual(@as(?u8, null), knownNameIndex("Content-Type-Extra-Long-Name-Exceeding-Max-Known-Length"));

    // 2. SIMD validValue boundary checks at every lane position 0..35.
    var val_buf: [36]u8 = undefined;
    @memset(&val_buf, 'v');
    try std.testing.expect(validValue(&val_buf));
    for ([_]u8{ 0, '\n', '\r' }) |bad| {
        for (0..val_buf.len) |pos| {
            val_buf[pos] = bad;
            try std.testing.expect(!validValue(&val_buf));
            val_buf[pos] = 'v';
        }
    }

    // 3. known_present_mask consistency across append, set (incl. Set-Cookie collapse), remove, clear, and clone.
    const rec = try Record.create();
    defer rec.release();
    try rec.appendKnown(set_cookie_index, "a=1");
    try rec.appendKnown(set_cookie_index, "b=2");
    try rec.appendKnown(0, "text/html");
    try std.testing.expect(rec.hasKnown(set_cookie_index));
    try std.testing.expect(rec.hasKnown(0));
    try std.testing.expect(!rec.hasKnown(1));

    // Set-Cookie set collapses multiple rows while keeping mask bit set.
    try rec.setKnown(set_cookie_index, "c=3");
    try std.testing.expect(rec.hasKnown(set_cookie_index));
    const sc = (try rec.getKnownCopy(std.testing.allocator, set_cookie_index)).?;
    defer std.testing.allocator.free(sc);
    try std.testing.expectEqualStrings("c=3", sc);
    try std.testing.expectEqual(@as(usize, 2), rec.count());

    // Clone inherits exact bitset state independently.
    const cloned = try rec.clone();
    defer cloned.release();
    rec.removeKnown(set_cookie_index);
    try std.testing.expect(!rec.hasKnown(set_cookie_index));
    try std.testing.expect((try rec.getKnownCopy(std.testing.allocator, set_cookie_index)) == null);
    try std.testing.expect(cloned.hasKnown(set_cookie_index));

    // Clear resets bitset completely.
    cloned.clear();
    try std.testing.expect(!cloned.hasKnown(0));
    try std.testing.expect(!cloned.hasKnown(set_cookie_index));
    try std.testing.expect(cloned.isEmpty());
}

test "FetchHeaders lazy SipHash uncommon index, tombstone compaction, and ordering (#1231)" {
    const rec = try Record.create();
    defer rec.release();

    // Seed known headers (including multiple Set-Cookie rows) interleaved with uncommon headers.
    try rec.append("Set-Cookie", "sc=1");
    try rec.append("Date", "Mon");

    var name_buf: [32]u8 = undefined;
    var upper_buf: [32]u8 = undefined;
    var val_buf: [32]u8 = undefined;

    // Below threshold (< 16 uncommon): index stays unallocated.
    for (0..uncommon_index_threshold - 1) |i| {
        const name = std.fmt.bufPrint(&name_buf, "X-Custom-{d}", .{i}) catch unreachable;
        const val = std.fmt.bufPrint(&val_buf, "v{d}", .{i}) catch unreachable;
        try rec.append(name, val);
    }
    try std.testing.expect(rec.uncommon_index == null);

    // Crossing threshold promotes lazily to SipHash-1-3 index.
    try rec.append("Set-Cookie", "sc=2");
    for (uncommon_index_threshold - 1..256) |i| {
        const name = std.fmt.bufPrint(&name_buf, "X-Custom-{d}", .{i}) catch unreachable;
        const val = std.fmt.bufPrint(&val_buf, "v{d}", .{i}) catch unreachable;
        try rec.append(name, val);
    }
    try std.testing.expect(rec.uncommon_index != null);
    try std.testing.expectEqual(@as(usize, 256 + 3), rec.count());

    // Mixed-case lookup, append, set (replacing owned key slice), and putParsed.
    try rec.append("x-custom-42", "extra");
    {
        const v = (try rec.getCopy(std.testing.allocator, "X-CUSTOM-42")).?;
        defer std.testing.allocator.free(v);
        try std.testing.expectEqualStrings("v42, extra", v);
    }
    try rec.set("X-CUSTOM-42", "replaced");
    {
        const v = (try rec.getCopy(std.testing.allocator, "x-custom-42")).?;
        defer std.testing.allocator.free(v);
        try std.testing.expectEqualStrings("replaced", v);
    }
    try rec.putParsed("x-custom-100", " raw ");
    {
        const v = (try rec.getCopy(std.testing.allocator, "X-Custom-100")).?;
        defer std.testing.allocator.free(v);
        try std.testing.expectEqualStrings(" raw ", v);
    }

    // Delete 200 uncommon headers so tombstones cross the 50% compaction threshold.
    for (0..200) |i| {
        const name = std.fmt.bufPrint(&upper_buf, "X-CUSTOM-{d}", .{i}) catch unreachable;
        try rec.remove(name);
    }
    try std.testing.expectEqual(@as(usize, 56 + 3), rec.count());
    try std.testing.expect(rec.entries.items.len <= rec.count() * 2);

    // Verify all deleted headers are gone and all surviving headers resolve accurately.
    for (0..200) |i| {
        const name = std.fmt.bufPrint(&name_buf, "x-custom-{d}", .{i}) catch unreachable;
        try std.testing.expect(!try rec.has(name));
    }
    for (200..256) |i| {
        const name = std.fmt.bufPrint(&name_buf, "x-custom-{d}", .{i}) catch unreachable;
        const expected = std.fmt.bufPrint(&val_buf, "v{d}", .{i}) catch unreachable;
        const got = (try rec.getCopy(std.testing.allocator, name)).?;
        defer std.testing.allocator.free(got);
        try std.testing.expectEqualStrings(expected, got);
    }

    // Verify responseSnapshot preserves Set-Cookie, known, and uncommon insertion order.
    {
        const snap = try rec.responseSnapshot(std.testing.allocator);
        defer snap.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(usize, 59), snap.rows.len);
        try std.testing.expectEqualStrings("Set-Cookie", snap.rows[0].name);
        try std.testing.expectEqualStrings("sc=1", snap.rows[0].value);
        try std.testing.expectEqualStrings("Set-Cookie", snap.rows[1].name);
        try std.testing.expectEqualStrings("sc=2", snap.rows[1].value);
        try std.testing.expectEqualStrings("Date", snap.rows[2].name);
        try std.testing.expectEqualStrings("X-Custom-200", snap.rows[3].name);
        try std.testing.expectEqualStrings("X-Custom-255", snap.rows[58].name);
    }

    // Clone copies live entries independently and clear resets cleanly for reuse.
    const cloned = try rec.clone();
    defer cloned.release();
    try std.testing.expectEqual(rec.count(), cloned.count());
    try std.testing.expect(cloned.uncommon_index != null);
    try cloned.remove("X-Custom-200");
    try std.testing.expect(!try cloned.has("x-custom-200"));
    try std.testing.expect(try rec.has("x-custom-200"));

    rec.clear();
    try std.testing.expect(rec.isEmpty());
    try std.testing.expect(!try rec.has("x-custom-255"));
    try rec.set("X-Fresh", "ok");
    const fresh = (try rec.getCopy(std.testing.allocator, "x-fresh")).?;
    defer std.testing.allocator.free(fresh);
    try std.testing.expectEqualStrings("ok", fresh);
}

test "FetchHeaders concurrent uncommon mutations are race-free (#1231)" {
    const rec = try Record.create();
    defer rec.release();
    const Worker = struct {
        fn run(headers: *Record, tid: usize) void {
            var nbuf: [32]u8 = undefined;
            var vbuf: [16]u8 = undefined;
            for (0..40) |i| {
                const name = std.fmt.bufPrint(&nbuf, "X-Thr-{d}-{d}", .{ tid, i }) catch return;
                const val = std.fmt.bufPrint(&vbuf, "{d}", .{i}) catch return;
                headers.set(name, val) catch return;
                _ = headers.has(name) catch return;
                if ((i & 1) == 0) headers.remove(name) catch return;
            }
        }
    };
    var threads: [4]std.Thread = undefined;
    for (&threads, 0..) |*t, tid| t.* = try std.Thread.spawn(.{}, Worker.run, .{ rec, tid });
    for (&threads) |*t| t.join();
    try std.testing.expectEqual(@as(usize, 80), rec.count());
}

test "FetchHeaders display snapshot sorts case-insensitively" {
    const rec = try Record.create();
    defer rec.release();
    try rec.set("X-Zebra", "1");
    try rec.set("a-custom", "2");
    try rec.set("M-Middle", "3");
    const snap = try rec.snapshot(std.testing.allocator, .display);
    defer snap.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 3), snap.rows.len);
    try std.testing.expectEqualStrings("a-custom", snap.rows[0].name);
    try std.testing.expectEqualStrings("M-Middle", snap.rows[1].name);
    try std.testing.expectEqualStrings("X-Zebra", snap.rows[2].name);
}
