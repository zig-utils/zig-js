//! Bounded, realm-owned, thread-safe Date/Intl/Temporal lookup caches and
//! zero-allocation ISO-8601 calendar codec (#475 / #480 / #492 / #1276).
//!
//! Design principles:
//! - Zero process-global mutable state: callers/realms own `TimeZoneWindowCache`
//!   and `LocaleLikelyCache` instances and release them cleanly on teardown.
//! - Fixed inline storage with zero heap allocations: immune to stack-buffer
//!   address aliasing, bounded memory footprint, and O(1) cache hits.
//! - Thread-safe under shared-realm no-GIL execution via per-slot
//!   `std.atomic.Mutex` guards.
//! - 100% mathematical parity with `src/iana_offsets.zig` and
//!   `src/cldr_locale.zig` across every DST boundary and locale tag.

const std = @import("std");
const iana_offsets = @import("iana_offsets.zig");
const cldr_locale = @import("cldr_locale.zig");

/// Telemetry counters for bounded Date/Intl lookup caches (#461 / #475).
pub const LookupStats = struct {
    hits: u64 = 0,
    misses: u64 = 0,
    bypasses: u64 = 0,
};

fn hashSlice(bytes: []const u8) u64 {
    return std.hash.Wyhash.hash(0x9e3779b97f4a7c15, bytes);
}

/// Fixed-size, zero-heap-allocation, thread-safe IANA timezone DST-window
/// cache (#475 / #480 / #1276).
///
/// Caches exact half-open constant-offset intervals `[window_start_s,
/// window_end_s)` derived from `src/iana_offsets.zig`. Queries within the
/// active DST window resolve in O(1) without repeating binary searches over
/// the zone table or transition array.
pub const TimeZoneWindowCache = struct {
    pub const slot_count: usize = 64;
    pub const max_zone_name_len: usize = 64;

    const Slot = struct {
        lock: std.atomic.Mutex align(std.atomic.cache_line) = .unlocked,
        populated: bool = false,
        found: bool = false,
        has_prev: bool = false,
        has_next: bool = false,
        name_len: u8 = 0,
        offset_s: i32 = 0,
        window_start_s: i64 = std.math.minInt(i64),
        window_end_s: i64 = std.math.maxInt(i64),
        name_buf: [max_zone_name_len]u8 = undefined,

        inline fn acquire(self: *Slot) void {
            var spins: usize = 0;
            while (!self.lock.tryLock()) : (spins += 1) {
                if ((spins & 0x3f) == 0x3f) std.Thread.yield() catch {} else std.atomic.spinLoopHint();
            }
        }

        inline fn release(self: *Slot) void {
            self.lock.unlock();
        }

        inline fn matchesName(self: *const Slot, name: []const u8) bool {
            return self.populated and
                self.name_len == name.len and
                std.mem.eql(u8, self.name_buf[0..self.name_len], name);
        }

        inline fn containsForOffsetOrNext(self: *const Slot, epoch_s: i64) bool {
            if (epoch_s < self.window_start_s) return false;
            return if (self.has_next) epoch_s < self.window_end_s else true;
        }

        inline fn containsForPrev(self: *const Slot, epoch_s: i64) bool {
            if (self.has_prev and epoch_s <= self.window_start_s) return false;
            return if (self.has_next) epoch_s <= self.window_end_s else true;
        }
    };

    slots: [slot_count]Slot = @splat(.{}),
    hits: std.atomic.Value(u64) = .init(0),
    misses: std.atomic.Value(u64) = .init(0),
    bypasses: std.atomic.Value(u64) = .init(0),

    pub fn init() TimeZoneWindowCache {
        return .{};
    }

    pub fn reset(self: *TimeZoneWindowCache) void {
        for (&self.slots) |*slot| {
            slot.acquire();
            slot.populated = false;
            slot.name_len = 0;
            slot.release();
        }
        self.hits.store(0, .monotonic);
        self.misses.store(0, .monotonic);
        self.bypasses.store(0, .monotonic);
    }

    pub fn stats(self: *const TimeZoneWindowCache) LookupStats {
        return .{
            .hits = self.hits.load(.monotonic),
            .misses = self.misses.load(.monotonic),
            .bypasses = self.bypasses.load(.monotonic),
        };
    }

    fn slotFor(self: *TimeZoneWindowCache, name: []const u8) *Slot {
        const idx: usize = @intCast(hashSlice(name) & (slot_count - 1));
        return &self.slots[idx];
    }

    fn storeWindow(
        slot: *Slot,
        name: []const u8,
        found: bool,
        offset_s: i32,
        prev_t: ?i64,
        next_t: ?i64,
    ) void {
        slot.acquire();
        defer slot.release();
        slot.populated = true;
        slot.found = found;
        slot.name_len = @intCast(name.len);
        @memcpy(slot.name_buf[0..name.len], name);
        slot.offset_s = offset_s;
        slot.has_prev = prev_t != null;
        slot.has_next = next_t != null;
        slot.window_start_s = prev_t orelse std.math.minInt(i64);
        slot.window_end_s = next_t orelse std.math.maxInt(i64);
    }

    /// Exact drop-in accelerated equivalent of `iana_offsets.offsetAt(name, epoch_s)`.
    pub fn offsetAt(self: *TimeZoneWindowCache, name: []const u8, epoch_s: i64) ?i32 {
        if (name.len == 0 or name.len > max_zone_name_len or epoch_s == std.math.maxInt(i64)) {
            _ = self.bypasses.fetchAdd(1, .monotonic);
            return iana_offsets.offsetAt(name, epoch_s);
        }

        const slot = self.slotFor(name);
        {
            slot.acquire();
            defer slot.release();
            if (slot.matchesName(name)) {
                if (!slot.found) {
                    _ = self.hits.fetchAdd(1, .monotonic);
                    return null;
                }
                if (slot.containsForOffsetOrNext(epoch_s)) {
                    _ = self.hits.fetchAdd(1, .monotonic);
                    return slot.offset_s;
                }
            }
        }

        _ = self.misses.fetchAdd(1, .monotonic);
        const off = iana_offsets.offsetAt(name, epoch_s) orelse {
            storeWindow(slot, name, false, 0, null, null);
            return null;
        };
        // `transitionAt(name, epoch_s + 1, false)` returns the latest real
        // transition `<= epoch_s` (or null when `epoch_s` precedes the first
        // real transition, where `offsetAt` is constant at index 0 / LMT).
        const prev_t = iana_offsets.transitionAt(name, epoch_s + 1, false);
        const next_t = iana_offsets.transitionAt(name, epoch_s, true);
        storeWindow(slot, name, true, off, prev_t, next_t);
        return off;
    }

    /// Exact drop-in accelerated equivalent of `iana_offsets.transitionAt(name, epoch_s, next)`.
    pub fn transitionAt(self: *TimeZoneWindowCache, name: []const u8, epoch_s: i64, next: bool) ?i64 {
        if (name.len == 0 or name.len > max_zone_name_len or epoch_s == std.math.maxInt(i64)) {
            _ = self.bypasses.fetchAdd(1, .monotonic);
            return iana_offsets.transitionAt(name, epoch_s, next);
        }

        const slot = self.slotFor(name);
        {
            slot.acquire();
            defer slot.release();
            if (slot.matchesName(name)) {
                if (!slot.found) {
                    _ = self.hits.fetchAdd(1, .monotonic);
                    return null;
                }
                if (next) {
                    if (slot.containsForOffsetOrNext(epoch_s)) {
                        _ = self.hits.fetchAdd(1, .monotonic);
                        return if (slot.has_next) slot.window_end_s else null;
                    }
                } else {
                    if (slot.containsForPrev(epoch_s)) {
                        _ = self.hits.fetchAdd(1, .monotonic);
                        return if (slot.has_prev) slot.window_start_s else null;
                    }
                }
            }
        }

        _ = self.misses.fetchAdd(1, .monotonic);
        const result = iana_offsets.transitionAt(name, epoch_s, next);

        // Populate the active window for `epoch_s` so subsequent offset and
        // transition queries in this DST interval hit in O(1).
        if (iana_offsets.offsetAt(name, epoch_s)) |off| {
            const prev_t = iana_offsets.transitionAt(name, epoch_s + 1, false);
            const next_t = if (next) result else iana_offsets.transitionAt(name, epoch_s, true);
            storeWindow(slot, name, true, off, prev_t, next_t);
        } else {
            storeWindow(slot, name, false, 0, null, null);
        }
        return result;
    }
};

/// Zero-heap-allocation CLDR AddLikelySubtags lookup matching the exact
/// UTS #35 §4.3 search order (`l-s-r`, `l-s`, `l-r`, `l`, `und-s`, `und-r`)
/// without allocating temporary formatted strings on the Context arena (#475 / #1276).
///
/// Returns a `'static` slice directly into `@embedFile("cldr_locale_data.bin")`,
/// or `null` if no rule matches or a subtag exceeds the stack formatting bound.
pub fn lookupLikelyStack(lang: []const u8, script: []const u8, region: []const u8) ?[]const u8 {
    const l = if (lang.len == 0) "und" else lang;
    var buf: [64]u8 = undefined;

    if (script.len > 0 and region.len > 0) {
        if (std.fmt.bufPrint(&buf, "{s}-{s}-{s}", .{ l, script, region })) |key| {
            if (cldr_locale.likely(key)) |v| return v;
        } else |_| {}
    }
    if (script.len > 0) {
        if (std.fmt.bufPrint(&buf, "{s}-{s}", .{ l, script })) |key| {
            if (cldr_locale.likely(key)) |v| return v;
        } else |_| {}
    }
    if (region.len > 0) {
        if (std.fmt.bufPrint(&buf, "{s}-{s}", .{ l, region })) |key| {
            if (cldr_locale.likely(key)) |v| return v;
        } else |_| {}
    }
    if (cldr_locale.likely(l)) |v| return v;
    if (script.len > 0) {
        if (std.fmt.bufPrint(&buf, "und-{s}", .{script})) |key| {
            if (cldr_locale.likely(key)) |v| return v;
        } else |_| {}
    }
    if (region.len > 0) {
        if (std.fmt.bufPrint(&buf, "und-{s}", .{region})) |key| {
            if (cldr_locale.likely(key)) |v| return v;
        } else |_| {}
    }
    return null;
}

/// Fixed-size, zero-heap-allocation, thread-safe bounded cache for CLDR
/// AddLikelySubtags (`cldr_locale.likely`) lookups (#475 / #480 / #1276).
pub const LocaleLikelyCache = struct {
    pub const slot_count: usize = 64;
    pub const max_key_len: usize = 32;

    const Slot = struct {
        lock: std.atomic.Mutex align(std.atomic.cache_line) = .unlocked,
        populated: bool = false,
        key_len: u8 = 0,
        key_buf: [max_key_len]u8 = undefined,
        /// Static slice into `cldr_locale_data.bin`, or null for cached miss.
        value: ?[]const u8 = null,

        inline fn acquire(self: *Slot) void {
            var spins: usize = 0;
            while (!self.lock.tryLock()) : (spins += 1) {
                if ((spins & 0x3f) == 0x3f) std.Thread.yield() catch {} else std.atomic.spinLoopHint();
            }
        }

        inline fn release(self: *Slot) void {
            self.lock.unlock();
        }
    };

    slots: [slot_count]Slot = @splat(.{}),
    hits: std.atomic.Value(u64) = .init(0),
    misses: std.atomic.Value(u64) = .init(0),
    bypasses: std.atomic.Value(u64) = .init(0),

    pub fn init() LocaleLikelyCache {
        return .{};
    }

    pub fn reset(self: *LocaleLikelyCache) void {
        for (&self.slots) |*slot| {
            slot.acquire();
            slot.populated = false;
            slot.key_len = 0;
            slot.value = null;
            slot.release();
        }
        self.hits.store(0, .monotonic);
        self.misses.store(0, .monotonic);
        self.bypasses.store(0, .monotonic);
    }

    pub fn stats(self: *const LocaleLikelyCache) LookupStats {
        return .{
            .hits = self.hits.load(.monotonic),
            .misses = self.misses.load(.monotonic),
            .bypasses = self.bypasses.load(.monotonic),
        };
    }

    fn encodeTripleKey(out: *[max_key_len]u8, lang: []const u8, script: []const u8, region: []const u8) ?[]const u8 {
        const l = if (lang.len == 0) "und" else lang;
        const total = l.len + 1 + script.len + 1 + region.len;
        if (total > max_key_len) return null;
        var pos: usize = 0;
        @memcpy(out[pos .. pos + l.len], l);
        pos += l.len;
        out[pos] = 0;
        pos += 1;
        if (script.len != 0) {
            @memcpy(out[pos .. pos + script.len], script);
            pos += script.len;
        }
        out[pos] = 0;
        pos += 1;
        if (region.len != 0) {
            @memcpy(out[pos .. pos + region.len], region);
            pos += region.len;
        }
        return out[0..pos];
    }

    /// Look up the maximal likely subtag string for `(lang, script, region)`.
    pub fn lookup(self: *LocaleLikelyCache, lang: []const u8, script: []const u8, region: []const u8) ?[]const u8 {
        var key_buf: [max_key_len]u8 = undefined;
        const key = encodeTripleKey(&key_buf, lang, script, region) orelse {
            _ = self.bypasses.fetchAdd(1, .monotonic);
            return lookupLikelyStack(lang, script, region);
        };

        const idx: usize = @intCast(hashSlice(key) & (slot_count - 1));
        const slot = &self.slots[idx];
        {
            slot.acquire();
            defer slot.release();
            if (slot.populated and slot.key_len == key.len and std.mem.eql(u8, slot.key_buf[0..slot.key_len], key)) {
                _ = self.hits.fetchAdd(1, .monotonic);
                return slot.value;
            }
        }

        _ = self.misses.fetchAdd(1, .monotonic);
        const result = lookupLikelyStack(lang, script, region);

        slot.acquire();
        slot.populated = true;
        slot.key_len = @intCast(key.len);
        @memcpy(slot.key_buf[0..key.len], key);
        slot.value = result;
        slot.release();
        return result;
    }
};

/// Zero-heap-allocation O(1) Gregorian calendar arithmetic and ECMA-262
/// Date ISO-8601 UTC formatter & parser (#475 / #1276).
pub const DateIsoCodec = struct {
    /// ECMA-262 21.4.1.1 Time Values and Time Range: ±8.64e15 ms (±100,000,000 days).
    pub const max_time_ms: i64 = 8_640_000_000_000_000;
    pub const ms_per_day: i64 = 86_400_000;
    pub const ms_per_hour: i64 = 3_600_000;
    pub const ms_per_minute: i64 = 60_000;
    pub const ms_per_second: i64 = 1_000;

    pub const CivilDate = struct {
        year: i64,
        month: u8, // 1..12
        day: u8, // 1..31
    };

    pub const ParsedIsoDateTime = struct {
        /// Milliseconds since Unix epoch (UTC when `is_local == false`,
        /// wall-clock milliseconds since epoch when `is_local == true`).
        epoch_ms: i64,
        /// Per ECMA-262 21.4.1.32: date-only forms and forms with `Z` / `±HH:mm`
        /// are UTC (`is_local == false`); date-time forms omitting a timezone
        /// offset represent local time (`is_local == true`).
        is_local: bool,
    };

    /// Howard Hinnant's O(1) civil-from-days algorithm (exact across the full
    /// ECMA-262 Date ±100,000,000-day and Temporal ±271,821-year ranges).
    pub fn civilFromDays(z_in: i64) CivilDate {
        const z = z_in + 719468;
        const era = @divFloor(z, 146097);
        const doe: u64 = @intCast(z - era * 146097); // [0, 146096]
        const yoe: u64 = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365; // [0, 399]
        const y: i64 = @as(i64, @intCast(yoe)) + era * 400;
        const doy: u64 = doe - (365 * yoe + yoe / 4 - yoe / 100); // [0, 365]
        const mp: u64 = (5 * doy + 2) / 153; // [0, 11]
        const d: u8 = @intCast(doy - (153 * mp + 2) / 5 + 1); // [1, 31]
        const m: u8 = @intCast(if (mp < 10) mp + 3 else mp - 9); // [1, 12]
        return .{
            .year = y + @as(i64, @intFromBool(m <= 2)),
            .month = m,
            .day = d,
        };
    }

    /// Howard Hinnant's O(1) days-from-civil algorithm (inverse of `civilFromDays`).
    pub fn daysFromCivil(year_in: i64, month: u8, day: u8) i64 {
        const y = year_in - @as(i64, @intFromBool(month <= 2));
        const era = @divFloor(y, 400);
        const yoe: i64 = y - era * 400; // [0, 399]
        const m: i64 = month;
        const doy: i64 = @divTrunc(153 * (if (m > 2) m - 3 else m + 9) + 2, 5) + @as(i64, day) - 1; // [0, 365]
        const doe: i64 = yoe * 365 + @divTrunc(yoe, 4) - @divTrunc(yoe, 100) + doy; // [0, 146096]
        return era * 146097 + doe - 719468;
    }

    /// Day of week for `days` since 1970-01-01 (Thursday = 4): 0 = Sun .. 6 = Sat.
    pub fn dayOfWeek(days: i64) u8 {
        return @intCast(@mod(days + 4, 7));
    }

    inline fn write2Digits(dst: *[2]u8, v: u64) void {
        dst[0] = @intCast('0' + (v / 10) % 10);
        dst[1] = @intCast('0' + (v % 10));
    }

    inline fn write3Digits(dst: *[3]u8, v: u64) void {
        dst[0] = @intCast('0' + (v / 100) % 10);
        dst[1] = @intCast('0' + (v / 10) % 10);
        dst[2] = @intCast('0' + (v % 10));
    }

    inline fn write4Digits(dst: *[4]u8, v: u64) void {
        dst[0] = @intCast('0' + (v / 1000) % 10);
        dst[1] = @intCast('0' + (v / 100) % 10);
        dst[2] = @intCast('0' + (v / 10) % 10);
        dst[3] = @intCast('0' + (v % 10));
    }

    inline fn write6Digits(dst: *[6]u8, v: u64) void {
        dst[0] = @intCast('0' + (v / 100000) % 10);
        dst[1] = @intCast('0' + (v / 10000) % 10);
        dst[2] = @intCast('0' + (v / 1000) % 10);
        dst[3] = @intCast('0' + (v / 100) % 10);
        dst[4] = @intCast('0' + (v / 10) % 10);
        dst[5] = @intCast('0' + (v % 10));
    }

    /// Zero-allocation ECMA-262 `Date.prototype.toISOString()` formatter.
    /// Returns `null` when `epoch_ms` is outside `[-max_time_ms, +max_time_ms]`.
    pub fn formatIsoUtc(epoch_ms: i64, out: *[32]u8) ?[]const u8 {
        if (epoch_ms < -max_time_ms or epoch_ms > max_time_ms) return null;

        const days = @divFloor(epoch_ms, ms_per_day);
        const day_ms: u64 = @intCast(@mod(epoch_ms, ms_per_day));
        const civil = civilFromDays(days);

        const hour = day_ms / @as(u64, ms_per_hour);
        const rem_h = day_ms % @as(u64, ms_per_hour);
        const minute = rem_h / @as(u64, ms_per_minute);
        const rem_m = rem_h % @as(u64, ms_per_minute);
        const second = rem_m / @as(u64, ms_per_second);
        const ms = rem_m % @as(u64, ms_per_second);

        var pos: usize = 0;
        if (civil.year >= 0 and civil.year <= 9999) {
            write4Digits(out[0..4], @intCast(civil.year));
            pos = 4;
        } else if (civil.year < 0) {
            out[0] = '-';
            write6Digits(out[1..7], @intCast(-civil.year));
            pos = 7;
        } else {
            out[0] = '+';
            write6Digits(out[1..7], @intCast(civil.year));
            pos = 7;
        }

        out[pos] = '-';
        write2Digits(out[pos + 1 ..][0..2], civil.month);
        out[pos + 3] = '-';
        write2Digits(out[pos + 4 ..][0..2], civil.day);
        out[pos + 6] = 'T';
        write2Digits(out[pos + 7 ..][0..2], hour);
        out[pos + 9] = ':';
        write2Digits(out[pos + 10 ..][0..2], minute);
        out[pos + 12] = ':';
        write2Digits(out[pos + 13 ..][0..2], second);
        out[pos + 15] = '.';
        write3Digits(out[pos + 16 ..][0..3], ms);
        out[pos + 19] = 'Z';
        return out[0 .. pos + 20];
    }

    inline fn parseDigits(s: []const u8, count: usize) ?u64 {
        if (s.len < count) return null;
        var v: u64 = 0;
        for (s[0..count]) |ch| {
            if (ch < '0' or ch > '9') return null;
            v = v * 10 + (ch - '0');
        }
        return v;
    }

    fn daysInMonth(year: i64, month: u8) u8 {
        return switch (month) {
            1, 3, 5, 7, 8, 10, 12 => 31,
            4, 6, 9, 11 => 30,
            2 => if ((@mod(year, 4) == 0 and @mod(year, 100) != 0) or @mod(year, 400) == 0) 29 else 28,
            else => 0,
        };
    }

    /// Zero-allocation ECMA-262 21.4.1.32 Date Time String Format parser.
    /// Supports `YYYY`, `YYYY-MM`, `YYYY-MM-DD`, expanded `±YYYYYY` (rejecting
    /// `-000000`), optional `THH:mm[:ss[.sss...]]`, and optional `Z` / `±HH:mm`.
    pub fn parseIsoDateTime(input: []const u8) ?ParsedIsoDateTime {
        if (input.len < 4) return null;
        var pos: usize = 0;

        // 1. Year (`YYYY` or expanded `±YYYYYY`; `-000000` is invalid per spec).
        var year: i64 = 0;
        if (input[0] == '+' or input[0] == '-') {
            const neg = input[0] == '-';
            const y_mag = parseDigits(input[1..], 6) orelse return null;
            if (neg and y_mag == 0) return null;
            year = if (neg) -@as(i64, @intCast(y_mag)) else @as(i64, @intCast(y_mag));
            pos = 7;
        } else {
            year = @intCast(parseDigits(input, 4) orelse return null);
            pos = 4;
        }

        // 2. Optional `-MM` and `-DD` (defaults to 01-01).
        var month: u8 = 1;
        var day: u8 = 1;
        if (pos < input.len and input[pos] == '-') {
            pos += 1;
            const m = parseDigits(input[pos..], 2) orelse return null;
            if (m < 1 or m > 12) return null;
            month = @intCast(m);
            pos += 2;
            if (pos < input.len and input[pos] == '-') {
                pos += 1;
                const d = parseDigits(input[pos..], 2) orelse return null;
                if (d < 1 or d > daysInMonth(year, month)) return null;
                day = @intCast(d);
                pos += 2;
            }
        }

        // 3. Date-only form -> UTC per ECMA-262 21.4.3.2.
        if (pos == input.len) {
            const days = daysFromCivil(year, month, day);
            const epoch_ms = std.math.mul(i64, days, ms_per_day) catch return null;
            if (epoch_ms < -max_time_ms or epoch_ms > max_time_ms) return null;
            return .{ .epoch_ms = epoch_ms, .is_local = false };
        }

        // 4. Time component `THH:mm[:ss[.sss...]]`
        if (input[pos] != 'T') return null;
        pos += 1;
        const hour = parseDigits(input[pos..], 2) orelse return null;
        pos += 2;
        if (pos >= input.len or input[pos] != ':') return null;
        pos += 1;
        const minute = parseDigits(input[pos..], 2) orelse return null;
        pos += 2;
        if (hour > 24 or minute > 59) return null;

        var second: u64 = 0;
        var ms: u64 = 0;
        var any_nonzero_frac = false;
        if (pos < input.len and input[pos] == ':') {
            pos += 1;
            second = parseDigits(input[pos..], 2) orelse return null;
            if (second > 59) return null;
            pos += 2;
            if (pos < input.len and input[pos] == '.') {
                pos += 1;
                const frac_start = pos;
                var frac_digits: usize = 0;
                var mult: u64 = 100;
                while (pos < input.len and input[pos] >= '0' and input[pos] <= '9') : (pos += 1) {
                    if (input[pos] != '0') any_nonzero_frac = true;
                    if (frac_digits < 3) {
                        ms += (input[pos] - '0') * mult;
                        mult /= 10;
                    }
                    frac_digits += 1;
                }
                if (pos == frac_start) return null;
            }
        }

        // Hour 24 is only permitted for exact midnight `24:00:00.000...0`.
        if (hour == 24 and (minute != 0 or second != 0 or ms != 0 or any_nonzero_frac)) return null;

        // 5. Optional timezone offset: `Z` or `±HH:mm`.
        var is_local = true;
        var tz_offset_ms: i64 = 0;
        if (pos < input.len) {
            is_local = false;
            if (input[pos] == 'Z') {
                pos += 1;
            } else if (input[pos] == '+' or input[pos] == '-') {
                const tz_neg = input[pos] == '-';
                pos += 1;
                const tz_h = parseDigits(input[pos..], 2) orelse return null;
                pos += 2;
                if (pos >= input.len or input[pos] != ':') return null;
                pos += 1;
                const tz_m = parseDigits(input[pos..], 2) orelse return null;
                pos += 2;
                if (tz_h > 23 or tz_m > 59) return null;
                const mag: i64 = @intCast(tz_h * @as(u64, ms_per_hour) + tz_m * @as(u64, ms_per_minute));
                tz_offset_ms = if (tz_neg) -mag else mag;
            } else {
                return null;
            }
        }
        if (pos != input.len) return null;

        const days = daysFromCivil(year, month, day);
        const day_base = std.math.mul(i64, days, ms_per_day) catch return null;
        const time_ms: i64 = @intCast(
            hour * @as(u64, ms_per_hour) +
                minute * @as(u64, ms_per_minute) +
                second * @as(u64, ms_per_second) +
                ms,
        );
        const with_time = std.math.add(i64, day_base, time_ms) catch return null;
        const epoch_ms = std.math.sub(i64, with_time, tz_offset_ms) catch return null;

        if (!is_local and (epoch_ms < -max_time_ms or epoch_ms > max_time_ms)) return null;
        return .{ .epoch_ms = epoch_ms, .is_local = is_local };
    }
};

// ===========================================================================
// Tests (#475 / #480 / #1276)
// ===========================================================================

test "intl_tz_cache: TimeZoneWindowCache matches iana_offsets across DST boundaries, pre-LMT, post-final, and unknown zones (#475 / #1276)" {
    var cache = TimeZoneWindowCache.init();

    const zones = [_][]const u8{
        "America/New_York",
        "America/Los_Angeles",
        "Europe/London",
        "Europe/Berlin",
        "Asia/Tokyo",
        "Australia/Sydney",
        "Pacific/Chatham",
        "Africa/Abidjan",
        "UTC",
        "Mars/Olympus_Mons",
    };

    // Walk every zone across historical LMT, 1970, multiple modern DST
    // transitions (testing exact t-1, t, t+1), and far-future post-final epochs.
    for (zones) |zone| {
        const anchors = [_]i64{
            -2_500_000_000, // 1890 (pre-first-transition / LMT)
            0, // 1970-01-01
            1_705_276_800, // 2024-01-15 (winter)
            1_721_001_600, // 2024-07-15 (summer)
            4_200_000_000, // 2103 (post-last-transition)
        };
        for (anchors) |anchor| {
            // Query anchor twice (miss then hit) + nearby timestamps in same window.
            for ([_]i64{ anchor, anchor + 60, anchor + 3600, anchor + 86400 }) |ts| {
                try std.testing.expectEqual(iana_offsets.offsetAt(zone, ts), cache.offsetAt(zone, ts));
                try std.testing.expectEqual(iana_offsets.transitionAt(zone, ts, true), cache.transitionAt(zone, ts, true));
                try std.testing.expectEqual(iana_offsets.transitionAt(zone, ts, false), cache.transitionAt(zone, ts, false));
            }

            // Probe exact DST transition boundaries t-1, t, t+1 around anchor.
            if (iana_offsets.transitionAt(zone, anchor, true)) |t_next| {
                for ([_]i64{ t_next - 2, t_next - 1, t_next, t_next + 1, t_next + 2 }) |edge| {
                    try std.testing.expectEqual(iana_offsets.offsetAt(zone, edge), cache.offsetAt(zone, edge));
                    try std.testing.expectEqual(iana_offsets.transitionAt(zone, edge, true), cache.transitionAt(zone, edge, true));
                    try std.testing.expectEqual(iana_offsets.transitionAt(zone, edge, false), cache.transitionAt(zone, edge, false));
                }
            }
            if (iana_offsets.transitionAt(zone, anchor, false)) |t_prev| {
                for ([_]i64{ t_prev - 2, t_prev - 1, t_prev, t_prev + 1, t_prev + 2 }) |edge| {
                    try std.testing.expectEqual(iana_offsets.offsetAt(zone, edge), cache.offsetAt(zone, edge));
                    try std.testing.expectEqual(iana_offsets.transitionAt(zone, edge, true), cache.transitionAt(zone, edge, true));
                    try std.testing.expectEqual(iana_offsets.transitionAt(zone, edge, false), cache.transitionAt(zone, edge, false));
                }
            }
        }
    }

    // Long (>64-byte) and maxInt(i64) queries bypass cleanly without corrupting cache.
    const long_zone = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA";
    try std.testing.expectEqual(@as(?i32, null), cache.offsetAt(long_zone, 1_705_276_800));
    try std.testing.expectEqual(
        iana_offsets.offsetAt("America/New_York", std.math.maxInt(i64)),
        cache.offsetAt("America/New_York", std.math.maxInt(i64)),
    );

    const st = cache.stats();
    try std.testing.expect(st.hits > st.misses);
    try std.testing.expectEqual(@as(u64, 2), st.bypasses);
}

test "intl_tz_cache: LocaleLikelyCache zero-alloc stack lookup parity with cldr_locale (#475 / #1276)" {
    var cache = LocaleLikelyCache.init();

    const cases = [_]struct { l: []const u8, s: []const u8, r: []const u8, expected: ?[]const u8 }{
        .{ .l = "en", .s = "", .r = "", .expected = cldr_locale.likely("en") },
        .{ .l = "zh", .s = "", .r = "tw", .expected = cldr_locale.likely("zh-tw") },
        .{ .l = "zh", .s = "hant", .r = "", .expected = cldr_locale.likely("zh-hant") },
        .{ .l = "sr", .s = "latn", .r = "", .expected = cldr_locale.likely("sr") },
        .{ .l = "", .s = "cyrl", .r = "", .expected = cldr_locale.likely("und-cyrl") },
        .{ .l = "fr", .s = "", .r = "ca", .expected = cldr_locale.likely("fr") },
        .{ .l = "zzz", .s = "", .r = "", .expected = null },
    };

    for (0..4) |_| {
        for (cases) |tc| {
            const got = cache.lookup(tc.l, tc.s, tc.r);
            if (tc.expected) |exp| {
                try std.testing.expectEqualStrings(exp, got.?);
            } else {
                try std.testing.expectEqual(@as(?[]const u8, null), got);
            }
        }
    }

    const st = cache.stats();
    try std.testing.expectEqual(@as(u64, cases.len), st.misses);
    try std.testing.expectEqual(@as(u64, cases.len * 3), st.hits);
}

test "intl_tz_cache: DateIsoCodec O(1) Gregorian arithmetic, toISOString formatting, and ECMA-262 21.4.1.32 parsing (#475 / #1276)" {
    // 1. Round-trip civilFromDays <-> daysFromCivil across wide positive/negative dates.
    const test_days = [_]i64{
        -100_000_000, // min JS Date day (-271821-04-20)
        -719_528, // 0000-01-01
        -719_162, // 0001-01-01
        -14_610, // 1929-12-31
        -1, // 1969-12-31
        0, // 1970-01-01 (Thursday)
        10_957, // 2000-01-01 (leap century)
        11_016, // 2000-02-29
        19_782, // 2024-02-29
        2_932_896, // 9999-12-31
        100_000_000, // max JS Date day (+275760-09-13)
    };
    for (test_days) |d| {
        const c = DateIsoCodec.civilFromDays(d);
        try std.testing.expectEqual(d, DateIsoCodec.daysFromCivil(c.year, c.month, c.day));
    }
    try std.testing.expectEqual(@as(u8, 4), DateIsoCodec.dayOfWeek(0)); // 1970-01-01 = Thu
    try std.testing.expectEqual(@as(u8, 3), DateIsoCodec.dayOfWeek(-1)); // 1969-12-31 = Wed

    // 2. Exact formatIsoUtc + parseIsoDateTime round-trips (4-digit and expanded ±YYYYYY).
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("1970-01-01T00:00:00.000Z", DateIsoCodec.formatIsoUtc(0, &buf).?);
    try std.testing.expectEqualStrings("1969-12-31T23:59:59.999Z", DateIsoCodec.formatIsoUtc(-1, &buf).?);
    try std.testing.expectEqualStrings("2024-02-29T12:34:56.789Z", DateIsoCodec.formatIsoUtc(1_709_210_096_789, &buf).?);
    try std.testing.expectEqualStrings("-271821-04-20T00:00:00.000Z", DateIsoCodec.formatIsoUtc(-DateIsoCodec.max_time_ms, &buf).?);
    try std.testing.expectEqualStrings("+275760-09-13T00:00:00.000Z", DateIsoCodec.formatIsoUtc(DateIsoCodec.max_time_ms, &buf).?);
    try std.testing.expectEqual(@as(?[]const u8, null), DateIsoCodec.formatIsoUtc(DateIsoCodec.max_time_ms + 1, &buf));
    try std.testing.expectEqual(@as(?[]const u8, null), DateIsoCodec.formatIsoUtc(-DateIsoCodec.max_time_ms - 1, &buf));

    const round_trips = [_]i64{
        -DateIsoCodec.max_time_ms,
        -62_167_219_200_000, // 0000-01-01T00:00:00.000Z
        -1,
        0,
        1_709_210_096_789,
        253_402_300_799_999, // 9999-12-31T23:59:59.999Z
        DateIsoCodec.max_time_ms,
    };
    for (round_trips) |ms| {
        const s = DateIsoCodec.formatIsoUtc(ms, &buf).?;
        const parsed = DateIsoCodec.parseIsoDateTime(s).?;
        try std.testing.expect(!parsed.is_local);
        try std.testing.expectEqual(ms, parsed.epoch_ms);
    }

    // 3. Date-only = UTC, date-time without tz = local, 24:00, offsets, fractional truncation, and rejections.
    const d_only = DateIsoCodec.parseIsoDateTime("2024-07-15").?;
    try std.testing.expect(!d_only.is_local);
    try std.testing.expectEqual(@as(i64, 1_721_001_600_000), d_only.epoch_ms);

    const local_dt = DateIsoCodec.parseIsoDateTime("2024-07-15T12:30:45.5").?;
    try std.testing.expect(local_dt.is_local);
    try std.testing.expectEqual(@as(i64, 1_721_001_600_000 + 12 * 3_600_000 + 30 * 60_000 + 45_000 + 500), local_dt.epoch_ms);

    const with_off = DateIsoCodec.parseIsoDateTime("2024-07-15T08:00:00.123999-04:00").?;
    try std.testing.expect(!with_off.is_local);
    try std.testing.expectEqual(@as(i64, 1_721_001_600_000 + 12 * 3_600_000 + 123), with_off.epoch_ms);

    const midnight24 = DateIsoCodec.parseIsoDateTime("2024-07-15T24:00:00.000Z").?;
    try std.testing.expectEqual(DateIsoCodec.parseIsoDateTime("2024-07-16T00:00:00.000Z").?.epoch_ms, midnight24.epoch_ms);

    // Rejections per ECMA-262 21.4.1.32:
    try std.testing.expectEqual(@as(?DateIsoCodec.ParsedIsoDateTime, null), DateIsoCodec.parseIsoDateTime("-000000-01-01"));
    try std.testing.expectEqual(@as(?DateIsoCodec.ParsedIsoDateTime, null), DateIsoCodec.parseIsoDateTime("2024-07-15T24:00:01Z"));
    try std.testing.expectEqual(@as(?DateIsoCodec.ParsedIsoDateTime, null), DateIsoCodec.parseIsoDateTime("2024-13-01"));
    try std.testing.expectEqual(@as(?DateIsoCodec.ParsedIsoDateTime, null), DateIsoCodec.parseIsoDateTime("2024-07-15T12:00:00.Z"));
    try std.testing.expectEqual(@as(?DateIsoCodec.ParsedIsoDateTime, null), DateIsoCodec.parseIsoDateTime("+275760-09-13T00:00:00.001Z"));
}

test "intl_tz_cache: concurrent 4-thread TimeZoneWindowCache and LocaleLikelyCache TSan stress (#475 / #1276)" {
    var tz_cache = TimeZoneWindowCache.init();
    var loc_cache = LocaleLikelyCache.init();

    const Worker = struct {
        tz: *TimeZoneWindowCache,
        loc: *LocaleLikelyCache,
        tid: usize,
        failed: std.atomic.Value(bool) = .init(false),

        fn run(self: *@This()) void {
            const zones = [_][]const u8{
                "America/New_York",
                "America/Los_Angeles",
                "Europe/London",
                "Asia/Tokyo",
                "Australia/Sydney",
                "Mars/Unknown",
            };
            const locales = [_][3][]const u8{
                .{ "en", "", "" },
                .{ "zh", "", "tw" },
                .{ "sr", "latn", "" },
                .{ "", "cyrl", "" },
                .{ "ja", "", "" },
                .{ "zzz", "", "" },
            };
            for (0..200) |iter| {
                const z = zones[(self.tid + iter) % zones.len];
                const ts: i64 = 1_705_276_800 + @as(i64, @intCast((iter % 12) * 2_592_000));
                if (self.tz.offsetAt(z, ts) != iana_offsets.offsetAt(z, ts)) {
                    self.failed.store(true, .release);
                    return;
                }
                if (self.tz.transitionAt(z, ts, (iter & 1) == 0) != iana_offsets.transitionAt(z, ts, (iter & 1) == 0)) {
                    self.failed.store(true, .release);
                    return;
                }
                const loc = locales[(self.tid + iter) % locales.len];
                const got_l = self.loc.lookup(loc[0], loc[1], loc[2]);
                const ref_l = lookupLikelyStack(loc[0], loc[1], loc[2]);
                const eq = if (got_l == null and ref_l == null)
                    true
                else if (got_l != null and ref_l != null)
                    std.mem.eql(u8, got_l.?, ref_l.?)
                else
                    false;
                if (!eq) {
                    self.failed.store(true, .release);
                    return;
                }
            }
        }
    };

    var workers: [4]Worker = undefined;
    var threads: [4]std.Thread = undefined;
    for (0..4) |t| {
        workers[t] = .{ .tz = &tz_cache, .loc = &loc_cache, .tid = t };
        threads[t] = try std.Thread.spawn(.{}, Worker.run, .{&workers[t]});
    }
    for (&threads) |t| t.join();
    for (&workers) |*w| try std.testing.expect(!w.failed.load(.acquire));

    try std.testing.expect(tz_cache.stats().hits > 0);
    try std.testing.expect(loc_cache.stats().hits > 0);
}
