//! Bounded, epoch-reclaimed native code cache with pressure-driven eviction
//! and active-reader pinning (#480 / #481 / #502 / #1227).
//!
//! Tracks published native code artifacts across JavaScript and WebAssembly
//! tiers under explicit code-byte and entry budgets:
//! - Evicts coldest entries when pressure exceeds `high_water_pct` down to
//!   `low_water_pct`, with an anti-thrash age window (`min_age_epochs`).
//! - Never unmaps executable memory while any thread holds an active `Handle`
//!   (`active_readers > 0`); evicted in-flight entries move to a deferred
//!   retirement queue and are unmapped by `reclaimRetired()` once readers drain.
//! - Reconciles owned code and metadata bytes deterministically via `snapshot()`.

const std = @import("std");
const executable_memory = @import("executable_memory.zig");

pub const EntryKind = enum(u8) {
    js_baseline = 0,
    js_optimizer = 1,
    wasm_baseline = 2,
    wasm_optimizer = 3,
};

pub const Config = struct {
    max_code_bytes: usize = 16 * 1024 * 1024,
    max_entries: usize = 4096,
    high_water_pct: u8 = 85,
    low_water_pct: u8 = 65,
    /// Minimum epoch age before a live entry is eligible for soft eviction
    /// (prevents compilation storms when a hot working set approaches budget).
    min_age_epochs: u64 = 2,
};

pub const Snapshot = struct {
    epoch: u64,
    live_entries: usize,
    live_code_bytes: usize,
    live_metadata_bytes: usize,
    retired_entries: usize,
    retired_code_bytes: usize,
    peak_code_bytes: usize,
    total_insertions: u64,
    total_evictions: u64,
    total_deferred_retirements: u64,
    total_reclamations: u64,
    total_thrash_skips: u64,
};

pub const EvictionReport = struct {
    evicted_entries: usize = 0,
    reclaimed_immediately: usize = 0,
    reclaimed_code_bytes: usize = 0,
    deferred_entries: usize = 0,
    thrash_skipped: usize = 0,
    idle_slab_bytes_reclaimed: usize = 0,
};

pub const InsertError = std.mem.Allocator.Error || error{
    CodeBudgetExceeded,
    NotExecutable,
};

pub const Entry = struct {
    id: u64,
    kind: EntryKind,
    memory: executable_memory.Memory,
    code_bytes: usize,
    metadata_bytes: usize,
    inserted_epoch: u64,
    last_used_tick: std.atomic.Value(u64),
    active_readers: std.atomic.Value(usize),
    retired: std.atomic.Value(bool),
};

/// Pinned execution handle. While held (`active_readers > 0`), the backing
/// executable mapping is guaranteed to remain valid and mapped even if evicted
/// under memory pressure.
pub const Handle = struct {
    entry: *Entry,

    pub fn id(self: Handle) u64 {
        return self.entry.id;
    }

    pub fn kind(self: Handle) EntryKind {
        return self.entry.kind;
    }

    pub fn executableBytes(self: Handle) []const u8 {
        return self.entry.memory.executableBytes();
    }

    pub fn isRetired(self: Handle) bool {
        return self.entry.retired.load(.acquire);
    }

    pub fn release(self: Handle) void {
        const prev = self.entry.active_readers.fetchSub(1, .release);
        std.debug.assert(prev > 0);
    }
};

pub const CodeCache = struct {
    allocator: std.mem.Allocator,
    config: Config,
    lock: std.atomic.Mutex = .unlocked,

    live: std.ArrayListUnmanaged(*Entry) = .empty,
    retired: std.ArrayListUnmanaged(*Entry) = .empty,

    next_id: u64 = 1,
    epoch: u64 = 1,
    tick: u64 = 1,

    live_code_bytes: usize = 0,
    live_metadata_bytes: usize = 0,
    retired_code_bytes: usize = 0,
    peak_code_bytes: usize = 0,
    total_insertions: u64 = 0,
    total_evictions: u64 = 0,
    total_deferred_retirements: u64 = 0,
    total_reclamations: u64 = 0,
    total_thrash_skips: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, config: Config) CodeCache {
        return .{
            .allocator = allocator,
            .config = config,
        };
    }

    pub fn deinit(self: *CodeCache) void {
        self.acquireLock();
        defer self.lock.unlock();

        for (self.live.items) |entry| {
            std.debug.assert(entry.active_readers.load(.acquire) == 0);
            entry.memory.deinit();
            self.allocator.destroy(entry);
        }
        for (self.retired.items) |entry| {
            std.debug.assert(entry.active_readers.load(.acquire) == 0);
            entry.memory.deinit();
            self.allocator.destroy(entry);
        }
        self.live.deinit(self.allocator);
        self.retired.deinit(self.allocator);
        self.live_code_bytes = 0;
        self.live_metadata_bytes = 0;
        self.retired_code_bytes = 0;
        _ = executable_memory.reclaimIdleSlabs();
    }

    fn acquireLock(self: *CodeCache) void {
        var spins: usize = 0;
        while (!self.lock.tryLock()) {
            std.atomic.spinLoopHint();
            spins +%= 1;
            if ((spins & 0x3f) == 0x3f) std.Thread.yield() catch {};
        }
    }

    pub fn advanceEpoch(self: *CodeCache) u64 {
        self.acquireLock();
        defer self.lock.unlock();
        self.epoch += 1;
        _ = self.reclaimRetiredLocked();
        return self.epoch;
    }

    pub fn snapshot(self: *CodeCache) Snapshot {
        self.acquireLock();
        defer self.lock.unlock();
        return .{
            .epoch = self.epoch,
            .live_entries = self.live.items.len,
            .live_code_bytes = self.live_code_bytes,
            .live_metadata_bytes = self.live_metadata_bytes,
            .retired_entries = self.retired.items.len,
            .retired_code_bytes = self.retired_code_bytes,
            .peak_code_bytes = self.peak_code_bytes,
            .total_insertions = self.total_insertions,
            .total_evictions = self.total_evictions,
            .total_deferred_retirements = self.total_deferred_retirements,
            .total_reclamations = self.total_reclamations,
            .total_thrash_skips = self.total_thrash_skips,
        };
    }

    /// Take ownership of a published executable `Memory` artifact under the
    /// cache's configured budget, triggering soft/hard eviction as needed.
    /// On error, ownership of `memory` remains with the caller.
    pub fn insert(
        self: *CodeCache,
        kind: EntryKind,
        memory: executable_memory.Memory,
        metadata_bytes: usize,
    ) InsertError!u64 {
        if (memory.state != .executable) return error.NotExecutable;
        const code_bytes = memory.used;
        if (self.config.max_code_bytes == 0 or self.config.max_entries == 0 or
            code_bytes > self.config.max_code_bytes)
        {
            return error.CodeBudgetExceeded;
        }

        self.acquireLock();
        defer self.lock.unlock();

        _ = self.reclaimRetiredLocked();

        const high_water_bytes = (self.config.max_code_bytes * @as(usize, @min(self.config.high_water_pct, 100))) / 100;
        const low_water_bytes = (self.config.max_code_bytes * @as(usize, @min(self.config.low_water_pct, 100))) / 100;

        if (self.live_code_bytes + code_bytes > high_water_bytes or self.live.items.len >= self.config.max_entries) {
            const target_bytes = @min(low_water_bytes, self.config.max_code_bytes - code_bytes);
            const target_entries = self.config.max_entries - 1;
            _ = self.evictLocked(target_bytes, target_entries, false);
        }
        // If soft eviction (respecting `min_age_epochs`) could not bring us
        // within the hard ceiling, perform a forced pass over young entries.
        if (self.live_code_bytes + code_bytes > self.config.max_code_bytes or
            self.live.items.len >= self.config.max_entries)
        {
            _ = self.evictLocked(self.config.max_code_bytes - code_bytes, self.config.max_entries - 1, true);
        }
        if (self.live_code_bytes + code_bytes > self.config.max_code_bytes or
            self.live.items.len >= self.config.max_entries)
        {
            return error.CodeBudgetExceeded;
        }

        try self.live.ensureUnusedCapacity(self.allocator, 1);
        const entry = try self.allocator.create(Entry);
        const id = self.next_id;
        self.next_id += 1;
        const now_tick = self.tick;
        self.tick += 1;
        entry.* = .{
            .id = id,
            .kind = kind,
            .memory = memory,
            .code_bytes = code_bytes,
            .metadata_bytes = metadata_bytes,
            .inserted_epoch = self.epoch,
            .last_used_tick = .init(now_tick),
            .active_readers = .init(0),
            .retired = .init(false),
        };
        self.live.appendAssumeCapacity(entry);
        self.live_code_bytes += code_bytes;
        self.live_metadata_bytes += metadata_bytes;
        if (self.live_code_bytes > self.peak_code_bytes) {
            self.peak_code_bytes = self.live_code_bytes;
        }
        self.total_insertions += 1;
        return id;
    }

    /// Pin a live artifact for execution. Returns `null` if evicted/absent.
    pub fn acquire(self: *CodeCache, id: u64) ?Handle {
        self.acquireLock();
        defer self.lock.unlock();
        for (self.live.items) |entry| {
            if (entry.id == id) {
                _ = entry.active_readers.fetchAdd(1, .acq_rel);
                const t = self.tick;
                self.tick += 1;
                entry.last_used_tick.store(t, .release);
                return .{ .entry = entry };
            }
        }
        return null;
    }

    /// Explicitly retire a single artifact (e.g. on shape/tier invalidation).
    pub fn retire(self: *CodeCache, id: u64) bool {
        self.acquireLock();
        defer self.lock.unlock();
        for (self.live.items, 0..) |entry, idx| {
            if (entry.id == id) {
                _ = self.live.swapRemove(idx);
                self.live_code_bytes -= entry.code_bytes;
                self.live_metadata_bytes -= entry.metadata_bytes;
                self.total_evictions += 1;
                self.retireEntryLocked(entry);
                return true;
            }
        }
        return false;
    }

    /// Evict coldest live artifacts under memory pressure down to
    /// `target_code_bytes`, reclaiming any drained retired entries first.
    pub fn evictForPressure(self: *CodeCache, target_code_bytes: usize, force_young: bool) EvictionReport {
        self.acquireLock();
        defer self.lock.unlock();
        self.epoch += 1;
        _ = self.reclaimRetiredLocked();
        var report = self.evictLocked(target_code_bytes, self.config.max_entries, force_young);
        if (self.live.items.len == 0 and self.retired.items.len == 0) {
            report.idle_slab_bytes_reclaimed = executable_memory.reclaimIdleSlabs();
        }
        return report;
    }

    /// Reclaim all deferred retired artifacts whose active readers have drained.
    pub fn reclaimRetired(self: *CodeCache) usize {
        self.acquireLock();
        defer self.lock.unlock();
        const reclaimed = self.reclaimRetiredLocked();
        if (self.live.items.len == 0 and self.retired.items.len == 0) {
            _ = executable_memory.reclaimIdleSlabs();
        }
        return reclaimed;
    }

    fn retireEntryLocked(self: *CodeCache, entry: *Entry) void {
        entry.retired.store(true, .release);
        if (entry.active_readers.load(.acquire) == 0) {
            entry.memory.deinit();
            self.allocator.destroy(entry);
            self.total_reclamations += 1;
            return;
        }
        // In-flight readers exist: defer unmap until `reclaimRetired`.
        // If `retired` append OOMs, spin-wait only when unavoidable — in practice
        // `retired` is tiny and capacity growth succeeds.
        self.retired.append(self.allocator, entry) catch {
            while (entry.active_readers.load(.acquire) != 0) {
                std.atomic.spinLoopHint();
            }
            entry.memory.deinit();
            self.allocator.destroy(entry);
            self.total_reclamations += 1;
            return;
        };
        self.retired_code_bytes += entry.code_bytes;
        self.total_deferred_retirements += 1;
    }

    fn reclaimRetiredLocked(self: *CodeCache) usize {
        var reclaimed: usize = 0;
        var i: usize = 0;
        while (i < self.retired.items.len) {
            const entry = self.retired.items[i];
            if (entry.active_readers.load(.acquire) == 0) {
                _ = self.retired.swapRemove(i);
                self.retired_code_bytes -= entry.code_bytes;
                entry.memory.deinit();
                self.allocator.destroy(entry);
                self.total_reclamations += 1;
                reclaimed += 1;
            } else {
                i += 1;
            }
        }
        return reclaimed;
    }

    fn evictLocked(self: *CodeCache, target_code_bytes: usize, target_entries: usize, force_young: bool) EvictionReport {
        var report = EvictionReport{};
        while (self.live_code_bytes > target_code_bytes or self.live.items.len > target_entries) {
            var victim_idx: ?usize = null;
            var victim_pinned = true;
            var victim_tick: u64 = std.math.maxInt(u64);
            var skipped_young: usize = 0;

            for (self.live.items, 0..) |entry, idx| {
                const age = self.epoch -| entry.inserted_epoch;
                if (!force_young and age < self.config.min_age_epochs) {
                    skipped_young += 1;
                    continue;
                }
                const pinned = entry.active_readers.load(.acquire) != 0;
                const t = entry.last_used_tick.load(.acquire);
                // Prefer unpinned cold entries over pinned ones; break ties by LRU tick.
                if (victim_idx == null or
                    (!pinned and victim_pinned) or
                    (pinned == victim_pinned and t < victim_tick))
                {
                    victim_idx = idx;
                    victim_pinned = pinned;
                    victim_tick = t;
                }
            }
            if (victim_idx == null) {
                report.thrash_skipped += skipped_young;
                self.total_thrash_skips += skipped_young;
                break;
            }
            const entry = self.live.swapRemove(victim_idx.?);
            const cbytes = entry.code_bytes;
            self.live_code_bytes -= cbytes;
            self.live_metadata_bytes -= entry.metadata_bytes;
            self.total_evictions += 1;
            report.evicted_entries += 1;
            const before_reclaimed = self.total_reclamations;
            self.retireEntryLocked(entry);
            if (self.total_reclamations > before_reclaimed) {
                report.reclaimed_immediately += 1;
                report.reclaimed_code_bytes += cbytes;
            } else {
                report.deferred_entries += 1;
            }
        }
        return report;
    }
};

test "executable_memory hard budget cap and idle slab reclamation (#480 / #1227)" {
    if (comptime !executable_memory.supported) return;

    const prev_cap = executable_memory.maxMappingBytes();
    defer executable_memory.setMaxMappingBytes(prev_cap);

    const base = executable_memory.accountingSnapshot();
    // Cap allows exactly one small allocation (~64..16384B depending on backend)
    // and rejects a second allocation that pushes past the cap.
    const first_mem = try executable_memory.Memory.init(64);
    const first_size = first_mem.mapping.len;
    executable_memory.setMaxMappingBytes(base.live_mapping_bytes + first_size);

    try std.testing.expectError(error.CodeBudgetExceeded, executable_memory.Memory.init(64));
    const after_reject = executable_memory.accountingSnapshot();
    try std.testing.expectEqual(base.total_budget_rejections + 1, after_reject.total_budget_rejections);
    try std.testing.expectEqual(base.live_mappings + 1, after_reject.live_mappings);

    var owned = first_mem;
    owned.deinit();

    // After retirement, budget headroom is restored and idle Darwin slabs reclaim cleanly.
    const after_free = executable_memory.accountingSnapshot();
    try std.testing.expectEqual(base.live_mappings, after_free.live_mappings);
    try std.testing.expectEqual(base.live_mapping_bytes, after_free.live_mapping_bytes);
    _ = executable_memory.reclaimIdleSlabs();

    var second = try executable_memory.Memory.init(64);
    second.deinit();
    _ = executable_memory.reclaimIdleSlabs();
}

test "CodeCache bounded pressure eviction, anti-thrash protection, and deferred active-reader retirement (#480 / #1227)" {
    if (comptime !executable_memory.supported) return;

    const acct_before = executable_memory.accountingSnapshot();
    const dummy_code: [32]u8 = @splat(0x90); // 32 bytes

    var cache = CodeCache.init(std.testing.allocator, .{
        .max_code_bytes = 96, // holds at most 3 x 32B entries
        .max_entries = 8,
        .high_water_pct = 85,
        .low_water_pct = 65,
        .min_age_epochs = 2,
    });
    defer cache.deinit();

    // Oversized single artifact fails closed without leaking.
    const huge_code: [128]u8 = @splat(0x90);
    var huge = try executable_memory.Memory.initFromBytes(&huge_code);
    defer huge.deinit();
    try std.testing.expectError(error.CodeBudgetExceeded, cache.insert(.js_optimizer, huge, 16));

    // Insert 2 entries in epoch 1.
    const id1 = try cache.insert(.js_baseline, try executable_memory.Memory.initFromBytes(&dummy_code), 64);
    const id2 = try cache.insert(.wasm_optimizer, try executable_memory.Memory.initFromBytes(&dummy_code), 64);

    // Soft pressure eviction in epoch 2 skips young entries (anti-thrash).
    const young_rep = cache.evictForPressure(0, false);
    try std.testing.expectEqual(@as(usize, 0), young_rep.evicted_entries);
    try std.testing.expect(young_rep.thrash_skipped >= 2);

    // Pin id1 as actively executing, age past min_age_epochs, and touch id2 so id1 is coldest.
    const h1 = cache.acquire(id1).?;
    try std.testing.expectEqual(@as(usize, 32), h1.executableBytes().len);
    const h2 = cache.acquire(id2).?;
    h2.release();
    _ = cache.advanceEpoch(); // epoch 3
    _ = cache.advanceEpoch(); // epoch 4

    // Evict down to 0: id2 reclaims immediately; pinned id1 moves to deferred retirement.
    const rep = cache.evictForPressure(0, false);
    try std.testing.expectEqual(@as(usize, 2), rep.evicted_entries);
    try std.testing.expectEqual(@as(usize, 1), rep.reclaimed_immediately);
    try std.testing.expectEqual(@as(usize, 1), rep.deferred_entries);
    try std.testing.expect(h1.isRetired());

    // Handle remains readable while pinned; cache reports 1 deferred entry.
    try std.testing.expectEqual(@as(usize, 32), h1.executableBytes().len);
    const snap_mid = cache.snapshot();
    try std.testing.expectEqual(@as(usize, 0), snap_mid.live_entries);
    try std.testing.expectEqual(@as(usize, 1), snap_mid.retired_entries);
    try std.testing.expectEqual(@as(usize, 32), snap_mid.retired_code_bytes);

    // Release handle -> reclaimRetired unmaps id1 cleanly.
    h1.release();
    try std.testing.expectEqual(@as(usize, 1), cache.reclaimRetired());
    const snap_end = cache.snapshot();
    try std.testing.expectEqual(@as(usize, 0), snap_end.retired_entries);
    try std.testing.expectEqual(@as(usize, 0), snap_end.retired_code_bytes);
    try std.testing.expectEqual(@as(u64, 2), snap_end.total_reclamations);

    huge.deinit();
    huge = try executable_memory.Memory.initFromBytes(&.{ 0x90, 0x90, 0x90, 0x90 });
    _ = acct_before;
}

test "CodeCache 4-thread concurrent acquire/insert/evict/reclaim stress reconciles zero leaks (#480 / #502 / #1227)" {
    if (comptime !executable_memory.supported) return;

    const acct_before = executable_memory.accountingSnapshot();
    {
        var cache = CodeCache.init(std.testing.allocator, .{
            .max_code_bytes = 512,
            .max_entries = 16,
            .high_water_pct = 80,
            .low_water_pct = 50,
            .min_age_epochs = 1,
        });
        defer cache.deinit();

        const Worker = struct {
            fn run(c: *CodeCache, tid: usize) void {
                const payload: [32]u8 = @splat(0x90); // 32B
                var recent: [4]u64 = .{ 0, 0, 0, 0 };
                for (0..40) |iter| {
                    var mem = executable_memory.Memory.initFromBytes(&payload) catch continue;
                    if (c.insert(.js_baseline, mem, 32)) |id| {
                        recent[iter % 4] = id;
                    } else |_| {
                        mem.deinit();
                    }
                    const target = recent[(iter + tid) % 4];
                    if (target != 0) {
                        if (c.acquire(target)) |h| {
                            if (h.executableBytes().len != 32) @panic("corrupted executable slice");
                            h.release();
                        }
                    }
                    if ((iter & 7) == 7) {
                        _ = c.evictForPressure(128, false);
                    }
                    if ((iter & 3) == 3) {
                        _ = c.reclaimRetired();
                    }
                }
            }
        };

        var threads: [4]std.Thread = undefined;
        for (&threads, 0..) |*t, i| {
            t.* = try std.Thread.spawn(.{}, Worker.run, .{ &cache, i });
        }
        for (threads) |t| t.join();
        _ = cache.reclaimRetired();
        const snap = cache.snapshot();
        try std.testing.expect(snap.total_insertions >= 40);
        try std.testing.expect(snap.live_code_bytes <= 512);
    }

    const acct_after = executable_memory.accountingSnapshot();
    try std.testing.expectEqual(acct_before.live_mappings, acct_after.live_mappings);
    try std.testing.expectEqual(acct_before.live_mapping_bytes, acct_after.live_mapping_bytes);
    try std.testing.expectEqual(acct_before.live_code_bytes, acct_after.live_code_bytes);
}
