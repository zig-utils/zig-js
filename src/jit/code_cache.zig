//! Bounded, epoch-reclaimed native code cache with O(1) lookup, pressure-driven
//! eviction, active-reader pinning, and epoch-coupled observability retirement
//! (#480 / #481 / #492 / #493 / #501 / #502 / #1227 / #1248).
//!
//! Tracks published native code artifacts across JavaScript and WebAssembly
//! tiers under explicit code-byte and entry budgets:
//! - O(1) `acquire(id)` and `retire(id)` via an exact `id -> index` hash table
//!   kept synchronized with the dense `live` vector across `swapRemove`.
//! - Evicts coldest entries when pressure exceeds `high_water_pct` down to
//!   `low_water_pct`, with an anti-thrash age window (`min_age_epochs`).
//! - Never unmaps executable memory or deregisters symbol/unwind metadata while
//!   any thread holds an active `Handle` (`active_readers > 0`); evicted
//!   in-flight entries mark their `SignalSafeRegistryNode` as `retired = true`
//!   and move to a deferred retirement queue until `reclaimRetired()` drains
//!   them.
//! - Deregisters `SignalSafeRegistry` and external `Publisher` records strictly
//!   BEFORE calling `memory.deinit()`, outside `CodeCache.lock` via an
//!   allocation-free intrusive `next_destroy` chain, preventing both stale
//!   PC/symbol aliasing on address reuse and lock-order inversions.

const std = @import("std");
const executable_memory = @import("executable_memory.zig");
const observability = @import("native_observability.zig");

pub const EntryKind = enum(u8) {
    js_baseline = 0,
    js_optimizer = 1,
    wasm_baseline = 2,
    wasm_optimizer = 3,

    pub fn toCodeKind(self: EntryKind) observability.CodeKind {
        return switch (self) {
            .js_baseline => .baseline,
            .js_optimizer => .optimizer,
            .wasm_baseline => .wasm_baseline,
            .wasm_optimizer => .wasm_optimizer,
        };
    }
};

pub const ObservabilityBinding = struct {
    registry: ?*observability.SignalSafeRegistry = null,
    publisher: ?observability.Publisher = null,
};

pub const ArtifactDescriptor = struct {
    symbol_name: []const u8,
    function_name: []const u8,
    function_identity: usize = 0,
    script_id: u64 = 0,
    source_url: []const u8 = "",
    source_byte_offset: usize = 0,
    source_line: usize = 1,
    source_column: usize = 1,
    pc_locations: []const observability.PcLocation = &.{},
    inline_frames: []const observability.InlineFrame = &.{},
    unwind: observability.UnwindPlan = .none,
};

pub const Config = struct {
    max_code_bytes: usize = 16 * 1024 * 1024,
    max_entries: usize = 4096,
    high_water_pct: u8 = 85,
    low_water_pct: u8 = 65,
    /// Minimum epoch age before a live entry is eligible for soft eviction
    /// (prevents compilation storms when a hot working set approaches budget).
    min_age_epochs: u64 = 2,
    /// Optional signal-safe registry and external symbol/unwind publisher
    /// coupled to each entry's active-reader lifetime (#501 / #1248).
    observability: ObservabilityBinding = .{},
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
    live_symbol_registrations: usize = 0,
    retired_symbol_registrations: usize = 0,
};

pub const EvictionReport = struct {
    evicted_entries: usize = 0,
    reclaimed_immediately: usize = 0,
    reclaimed_code_bytes: usize = 0,
    deferred_entries: usize = 0,
    thrash_skipped: usize = 0,
    idle_slab_bytes_reclaimed: usize = 0,
};

pub const InsertError = std.mem.Allocator.Error || observability.PublishError || error{
    CodeBudgetExceeded,
    NotExecutable,
};

const SymbolRecord = struct {
    node: observability.SignalSafeRegistryNode,
    registered_in_registry: bool = false,
    publication: ?observability.Publication = null,
    owned_symbol_name: []u8,
    owned_function_name: []u8,
    owned_source_url: []u8,
    owned_pc_locations: []observability.PcLocation,
    owned_inline_frames: []observability.InlineFrame,
    owned_inline_strings: []u8,
    owned_bytes: usize,

    fn create(
        allocator: std.mem.Allocator,
        id: u64,
        kind: EntryKind,
        code: []const u8,
        desc: ArtifactDescriptor,
    ) std.mem.Allocator.Error!*SymbolRecord {
        const owned_symbol_name = try allocator.dupe(u8, desc.symbol_name);
        errdefer allocator.free(owned_symbol_name);
        const owned_function_name = try allocator.dupe(u8, desc.function_name);
        errdefer allocator.free(owned_function_name);
        const owned_source_url = try allocator.dupe(u8, desc.source_url);
        errdefer allocator.free(owned_source_url);

        const owned_pc_locations: []observability.PcLocation = if (desc.pc_locations.len > 0)
            try allocator.dupe(observability.PcLocation, desc.pc_locations)
        else
            &.{};
        errdefer if (owned_pc_locations.len > 0) allocator.free(owned_pc_locations);

        var total_inline_str_bytes: usize = 0;
        for (desc.inline_frames) |f| {
            total_inline_str_bytes = std.math.add(usize, total_inline_str_bytes, f.function_name.len) catch return error.OutOfMemory;
            total_inline_str_bytes = std.math.add(usize, total_inline_str_bytes, f.source_url.len) catch return error.OutOfMemory;
        }
        const owned_inline_strings: []u8 = if (total_inline_str_bytes > 0)
            try allocator.alloc(u8, total_inline_str_bytes)
        else
            &.{};
        errdefer if (owned_inline_strings.len > 0) allocator.free(owned_inline_strings);

        const owned_inline_frames: []observability.InlineFrame = if (desc.inline_frames.len > 0)
            try allocator.alloc(observability.InlineFrame, desc.inline_frames.len)
        else
            &.{};
        errdefer if (owned_inline_frames.len > 0) allocator.free(owned_inline_frames);

        var str_cursor: usize = 0;
        for (desc.inline_frames, 0..) |f, i| {
            const fn_slice = owned_inline_strings[str_cursor .. str_cursor + f.function_name.len];
            @memcpy(fn_slice, f.function_name);
            str_cursor += f.function_name.len;

            const url_slice = owned_inline_strings[str_cursor .. str_cursor + f.source_url.len];
            @memcpy(url_slice, f.source_url);
            str_cursor += f.source_url.len;

            owned_inline_frames[i] = .{
                .parent = f.parent,
                .function_name = fn_slice,
                .function_identity = f.function_identity,
                .script_id = f.script_id,
                .source_url = url_slice,
                .bytecode_offset = f.bytecode_offset,
                .source = f.source,
            };
        }

        const rec = try allocator.create(SymbolRecord);
        const owned_bytes = @sizeOf(SymbolRecord) +
            owned_symbol_name.len +
            owned_function_name.len +
            owned_source_url.len +
            owned_pc_locations.len * @sizeOf(observability.PcLocation) +
            owned_inline_frames.len * @sizeOf(observability.InlineFrame) +
            owned_inline_strings.len;

        rec.* = .{
            .node = .{
                .artifact_id = id,
                .artifact = .{
                    .kind = kind.toCodeKind(),
                    .pc_start = @intFromPtr(code.ptr),
                    .code = code,
                    .symbol_name = owned_symbol_name,
                    .function_name = owned_function_name,
                    .function_identity = desc.function_identity,
                    .script_id = desc.script_id,
                    .source_url = owned_source_url,
                    .source_byte_offset = desc.source_byte_offset,
                    .source_line = desc.source_line,
                    .source_column = desc.source_column,
                    .pc_locations = owned_pc_locations,
                    .inline_frames = owned_inline_frames,
                    .unwind = desc.unwind,
                },
            },
            .owned_symbol_name = owned_symbol_name,
            .owned_function_name = owned_function_name,
            .owned_source_url = owned_source_url,
            .owned_pc_locations = owned_pc_locations,
            .owned_inline_frames = owned_inline_frames,
            .owned_inline_strings = owned_inline_strings,
            .owned_bytes = owned_bytes,
        };
        return rec;
    }

    fn destroy(self: *SymbolRecord, allocator: std.mem.Allocator, binding: ObservabilityBinding) void {
        if (self.registered_in_registry) {
            if (binding.registry) |reg| reg.unregister(&self.node);
            self.registered_in_registry = false;
        }
        if (self.publication) |*pub_handle| {
            pub_handle.deinit();
            self.publication = null;
        }
        allocator.free(self.owned_symbol_name);
        allocator.free(self.owned_function_name);
        allocator.free(self.owned_source_url);
        if (self.owned_pc_locations.len > 0) allocator.free(self.owned_pc_locations);
        if (self.owned_inline_frames.len > 0) allocator.free(self.owned_inline_frames);
        if (self.owned_inline_strings.len > 0) allocator.free(self.owned_inline_strings);
        allocator.destroy(self);
    }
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
    symbol_record: ?*SymbolRecord = null,
    /// Intrusive LRU doubly-linked list links for live entries (`lru_head` is
    /// oldest/coldest, `lru_tail` is newest/hottest, #245).
    lru_prev: ?*Entry = null,
    lru_next: ?*Entry = null,
    /// Intrusive list link for deferred retirement while readers drain.
    /// Infallible and allocation-free so `retireEntryLocked` can never OOM or
    /// spin while holding `CodeCache.lock`.
    next_retired: ?*Entry = null,
    /// Intrusive list link used exclusively after an entry has been unlinked
    /// with `active_readers == 0` to tear down observability & executable pages
    /// outside `CodeCache.lock`.
    next_destroy: ?*Entry = null,
};

/// Pinned execution handle. While held (`active_readers > 0`), the backing
/// executable mapping and any attached observability symbols/unwind records are
/// guaranteed to remain valid and mapped even if evicted under memory pressure.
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
    id_to_index: std.AutoHashMapUnmanaged(u64, usize) = .empty,
    lru_head: ?*Entry = null,
    lru_tail: ?*Entry = null,
    retired_head: ?*Entry = null,
    retired_entries: usize = 0,

    next_id: std.atomic.Value(u64) = .init(1),
    epoch: u64 = 1,
    tick: u64 = 1,

    live_code_bytes: usize = 0,
    live_metadata_bytes: usize = 0,
    live_symbol_registrations: usize = 0,
    retired_code_bytes: usize = 0,
    retired_symbol_registrations: usize = 0,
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
        var destroy_head: ?*Entry = null;
        {
            self.acquireLock();
            defer self.lock.unlock();

            for (self.live.items) |entry| {
                std.debug.assert(entry.active_readers.load(.acquire) == 0);
                entry.next_destroy = destroy_head;
                destroy_head = entry;
            }
            var cur_retired = self.retired_head;
            while (cur_retired) |entry| {
                cur_retired = entry.next_retired;
                entry.next_retired = null;
                std.debug.assert(entry.active_readers.load(.acquire) == 0);
                entry.next_destroy = destroy_head;
                destroy_head = entry;
            }
            self.live.deinit(self.allocator);
            self.id_to_index.deinit(self.allocator);
            self.retired_head = null;
            self.retired_entries = 0;
            self.live_code_bytes = 0;
            self.live_metadata_bytes = 0;
            self.live_symbol_registrations = 0;
            self.retired_code_bytes = 0;
            self.retired_symbol_registrations = 0;
        }
        self.destroyChain(destroy_head);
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

    fn destroyChain(self: *CodeCache, head: ?*Entry) void {
        var cur = head;
        while (cur) |entry| {
            const next = entry.next_destroy;
            entry.next_destroy = null;
            // Deregister symbols and unwind metadata strictly BEFORE unmapping
            // executable memory so reused virtual addresses never alias stale metadata.
            if (entry.symbol_record) |rec| {
                rec.destroy(self.allocator, self.config.observability);
                entry.symbol_record = null;
            }
            entry.memory.deinit();
            self.allocator.destroy(entry);
            cur = next;
        }
    }

    pub fn advanceEpoch(self: *CodeCache) u64 {
        var destroy_head: ?*Entry = null;
        const new_epoch = blk: {
            self.acquireLock();
            defer self.lock.unlock();
            self.epoch += 1;
            _ = self.reclaimRetiredLocked(&destroy_head);
            break :blk self.epoch;
        };
        self.destroyChain(destroy_head);
        return new_epoch;
    }

    pub fn snapshot(self: *CodeCache) Snapshot {
        self.acquireLock();
        defer self.lock.unlock();
        return .{
            .epoch = self.epoch,
            .live_entries = self.live.items.len,
            .live_code_bytes = self.live_code_bytes,
            .live_metadata_bytes = self.live_metadata_bytes,
            .retired_entries = self.retired_entries,
            .retired_code_bytes = self.retired_code_bytes,
            .peak_code_bytes = self.peak_code_bytes,
            .total_insertions = self.total_insertions,
            .total_evictions = self.total_evictions,
            .total_deferred_retirements = self.total_deferred_retirements,
            .total_reclamations = self.total_reclamations,
            .total_thrash_skips = self.total_thrash_skips,
            .live_symbol_registrations = self.live_symbol_registrations,
            .retired_symbol_registrations = self.retired_symbol_registrations,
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
        return self.insertWithObservability(kind, memory, metadata_bytes, null);
    }

    /// Take ownership of a published executable `Memory` artifact together with
    /// optional native observability metadata (`SignalSafeRegistry` + external
    /// `Publisher`), coupled to this entry's active-reader epoch (#501 / #1248).
    /// On error, ownership of `memory` remains with the caller and no symbol or
    /// publisher registration is leaked.
    pub fn insertWithObservability(
        self: *CodeCache,
        kind: EntryKind,
        memory: executable_memory.Memory,
        metadata_bytes: usize,
        descriptor: ?ArtifactDescriptor,
    ) InsertError!u64 {
        if (memory.state != .executable) return error.NotExecutable;
        const code_bytes = memory.used;
        if (self.config.max_code_bytes == 0 or self.config.max_entries == 0 or
            code_bytes > self.config.max_code_bytes)
        {
            return error.CodeBudgetExceeded;
        }

        const id = self.next_id.fetchAdd(1, .monotonic);
        var sym_rec: ?*SymbolRecord = null;
        errdefer if (sym_rec) |rec| rec.destroy(self.allocator, self.config.observability);

        // Pre-check immovable byte budget (retired + pinned live entries) before
        // calling external `Publisher.publish` so append-only streams like
        // `perf_jitdump` are not polluted when admission will fail with
        // `CodeBudgetExceeded` (#239).
        var precheck_destroy_head: ?*Entry = null;
        defer self.destroyChain(precheck_destroy_head);
        {
            self.acquireLock();
            defer self.lock.unlock();
            _ = self.reclaimRetiredLocked(&precheck_destroy_head);
            var pinned_live_bytes: usize = 0;
            for (self.live.items) |live_entry| {
                if (live_entry.active_readers.load(.acquire) != 0) {
                    pinned_live_bytes +|= live_entry.code_bytes;
                }
            }
            if ((self.retired_code_bytes +| pinned_live_bytes) +| code_bytes > self.config.max_code_bytes) {
                return error.CodeBudgetExceeded;
            }
        }

        var total_meta_bytes = metadata_bytes;
        // Build SymbolRecord and invoke external publisher OUTSIDE `self.lock`
        // and BEFORE evicting any live cache victims, so I/O/global locks never
        // run under the cache spinlock and a publisher failure never evicts live code.
        if (descriptor) |desc| {
            const binding = self.config.observability;
            if (binding.registry != null or binding.publisher != null) {
                const rec = try SymbolRecord.create(self.allocator, id, kind, memory.executableBytes(), desc);
                sym_rec = rec;
                total_meta_bytes +|= rec.owned_bytes;
                if (binding.publisher) |pub_iface| {
                    rec.publication = try pub_iface.publish(self.allocator, rec.node.artifact);
                }
            }
        }

        const entry = try self.allocator.create(Entry);
        errdefer self.allocator.destroy(entry);

        var destroy_head: ?*Entry = null;
        defer self.destroyChain(destroy_head);

        {
            self.acquireLock();
            defer self.lock.unlock();

            _ = self.reclaimRetiredLocked(&destroy_head);

            const high_pct: usize = @min(self.config.high_water_pct, 100);
            const low_pct: usize = @min(self.config.low_water_pct, 100);
            const high_water_bytes = (self.config.max_code_bytes / 100) * high_pct +
                ((self.config.max_code_bytes % 100) * high_pct) / 100;
            const low_water_bytes = (self.config.max_code_bytes / 100) * low_pct +
                ((self.config.max_code_bytes % 100) * low_pct) / 100;

            const total_mapped = self.live_code_bytes +| self.retired_code_bytes;
            if (total_mapped +| code_bytes > high_water_bytes or self.live.items.len >= self.config.max_entries) {
                const target_total = @min(low_water_bytes, self.config.max_code_bytes - code_bytes);
                const target_live = target_total -| self.retired_code_bytes;
                const target_entries = self.config.max_entries - 1;
                // Never evict pinned entries for byte-budget reclamation (they free 0 bytes, #195).
                _ = self.evictLocked(target_live, target_entries, false, false, &destroy_head);
                _ = self.reclaimRetiredLocked(&destroy_head);
            }
            // If soft eviction (respecting `min_age_epochs`) could not bring us
            // within the hard ceiling, perform a forced pass over young unpinned entries.
            if ((self.live_code_bytes +| self.retired_code_bytes) +| code_bytes > self.config.max_code_bytes or
                self.live.items.len >= self.config.max_entries)
            {
                const hard_live_target = (self.config.max_code_bytes - code_bytes) -| self.retired_code_bytes;
                _ = self.evictLocked(hard_live_target, self.config.max_entries - 1, true, false, &destroy_head);
                _ = self.reclaimRetiredLocked(&destroy_head);
            }
            // If byte headroom already suffices but `live.items.len >= max_entries`
            // because live entries are pinned, allow retiring a pinned entry from
            // the live index so the table cannot wedge on `max_entries`.
            if ((self.live_code_bytes +| self.retired_code_bytes) +| code_bytes <= self.config.max_code_bytes and
                self.live.items.len >= self.config.max_entries)
            {
                _ = self.evictLocked(self.live_code_bytes, self.config.max_entries - 1, true, true, &destroy_head);
                _ = self.reclaimRetiredLocked(&destroy_head);
            }
            if ((self.live_code_bytes +| self.retired_code_bytes) +| code_bytes > self.config.max_code_bytes or
                self.live.items.len >= self.config.max_entries)
            {
                return error.CodeBudgetExceeded;
            }

            try self.live.ensureUnusedCapacity(self.allocator, 1);
            try self.id_to_index.ensureUnusedCapacity(self.allocator, 1);

            // Admission is now guaranteed: register in lock-free SignalSafeRegistry.
            if (sym_rec) |rec| {
                const binding = self.config.observability;
                if (binding.registry) |reg| {
                    reg.register(&rec.node);
                    rec.registered_in_registry = true;
                }
            }

            const now_tick = self.tick;
            self.tick += 1;
            const live_idx = self.live.items.len;
            entry.* = .{
                .id = id,
                .kind = kind,
                .memory = memory,
                .code_bytes = code_bytes,
                .metadata_bytes = total_meta_bytes,
                .inserted_epoch = self.epoch,
                .last_used_tick = .init(now_tick),
                .active_readers = .init(0),
                .retired = .init(false),
                .symbol_record = sym_rec,
            };
            self.live.appendAssumeCapacity(entry);
            self.id_to_index.putAssumeCapacity(id, live_idx);
            self.lruAppendLocked(entry);
            self.live_code_bytes += code_bytes;
            self.live_metadata_bytes += total_meta_bytes;
            if (sym_rec != null) self.live_symbol_registrations += 1;
            if (self.live_code_bytes > self.peak_code_bytes) {
                self.peak_code_bytes = self.live_code_bytes;
            }
            self.total_insertions += 1;
            sym_rec = null; // Ownership transferred to `entry`.
        }
        return id;
    }

    /// Pin a live artifact for execution in O(1). Returns `null` if evicted/absent.
    pub fn acquire(self: *CodeCache, id: u64) ?Handle {
        self.acquireLock();
        defer self.lock.unlock();
        const idx = self.id_to_index.get(id) orelse return null;
        const entry = self.live.items[idx];
        std.debug.assert(entry.id == id);
        _ = entry.active_readers.fetchAdd(1, .acq_rel);
        const t = self.tick;
        self.tick += 1;
        entry.last_used_tick.store(t, .release);
        self.lruMoveToTailLocked(entry);
        return .{ .entry = entry };
    }

    /// Explicitly retire a single artifact in O(1) (e.g. on shape/tier invalidation).
    pub fn retire(self: *CodeCache, id: u64) bool {
        var destroy_head: ?*Entry = null;
        const retired_ok = blk: {
            self.acquireLock();
            defer self.lock.unlock();
            const idx = self.id_to_index.get(id) orelse break :blk false;
            const entry = self.removeLiveAtLocked(idx);
            self.live_code_bytes -= entry.code_bytes;
            self.live_metadata_bytes -= entry.metadata_bytes;
            if (entry.symbol_record != null) self.live_symbol_registrations -= 1;
            self.total_evictions += 1;
            self.retireEntryLocked(entry, &destroy_head);
            break :blk true;
        };
        self.destroyChain(destroy_head);
        return retired_ok;
    }

    /// Evict coldest live artifacts under memory pressure down to
    /// `target_code_bytes`, reclaiming any drained retired entries first.
    pub fn evictForPressure(self: *CodeCache, target_code_bytes: usize, force_young: bool) EvictionReport {
        var destroy_head: ?*Entry = null;
        var report: EvictionReport = undefined;
        var empty_after = false;
        {
            self.acquireLock();
            defer self.lock.unlock();
            self.epoch += 1;
            _ = self.reclaimRetiredLocked(&destroy_head);
            report = self.evictLocked(target_code_bytes, self.config.max_entries, force_young, true, &destroy_head);
            empty_after = (self.live.items.len == 0 and self.retired_entries == 0);
        }
        self.destroyChain(destroy_head);
        if (empty_after) {
            report.idle_slab_bytes_reclaimed = executable_memory.reclaimIdleSlabs();
        }
        return report;
    }

    /// Reclaim all deferred retired artifacts whose active readers have drained.
    pub fn reclaimRetired(self: *CodeCache) usize {
        var destroy_head: ?*Entry = null;
        var reclaimed: usize = 0;
        var empty_after = false;
        {
            self.acquireLock();
            defer self.lock.unlock();
            reclaimed = self.reclaimRetiredLocked(&destroy_head);
            empty_after = (self.live.items.len == 0 and self.retired_entries == 0);
        }
        self.destroyChain(destroy_head);
        if (empty_after) {
            _ = executable_memory.reclaimIdleSlabs();
        }
        return reclaimed;
    }

    fn lruAppendLocked(self: *CodeCache, entry: *Entry) void {
        entry.lru_prev = self.lru_tail;
        entry.lru_next = null;
        if (self.lru_tail) |tail| {
            tail.lru_next = entry;
        } else {
            self.lru_head = entry;
        }
        self.lru_tail = entry;
    }

    fn lruUnlinkLocked(self: *CodeCache, entry: *Entry) void {
        if (entry.lru_prev) |prev| {
            prev.lru_next = entry.lru_next;
        } else {
            self.lru_head = entry.lru_next;
        }
        if (entry.lru_next) |next| {
            next.lru_prev = entry.lru_prev;
        } else {
            self.lru_tail = entry.lru_prev;
        }
        entry.lru_prev = null;
        entry.lru_next = null;
    }

    fn lruMoveToTailLocked(self: *CodeCache, entry: *Entry) void {
        if (self.lru_tail == entry) return;
        self.lruUnlinkLocked(entry);
        self.lruAppendLocked(entry);
    }

    fn removeLiveAtLocked(self: *CodeCache, idx: usize) *Entry {
        const removed = self.live.swapRemove(idx);
        const existed = self.id_to_index.remove(removed.id);
        std.debug.assert(existed);
        self.lruUnlinkLocked(removed);
        if (idx < self.live.items.len) {
            const moved = self.live.items[idx];
            self.id_to_index.putAssumeCapacity(moved.id, idx);
        }
        return removed;
    }

    fn retireEntryLocked(self: *CodeCache, entry: *Entry, destroy_head: *?*Entry) void {
        entry.retired.store(true, .release);
        if (entry.symbol_record) |rec| {
            rec.node.retired.store(true, .release);
        }
        if (entry.active_readers.load(.acquire) == 0) {
            entry.next_destroy = destroy_head.*;
            destroy_head.* = entry;
            self.total_reclamations += 1;
            return;
        }
        // In-flight readers exist: push onto the intrusive retired list without
        // allocating, so `CodeCache.lock` never spins waiting on readers.
        entry.next_retired = self.retired_head;
        self.retired_head = entry;
        self.retired_entries += 1;
        self.retired_code_bytes += entry.code_bytes;
        if (entry.symbol_record != null) self.retired_symbol_registrations += 1;
        self.total_deferred_retirements += 1;
    }

    fn reclaimRetiredLocked(self: *CodeCache, destroy_head: *?*Entry) usize {
        var reclaimed: usize = 0;
        var prev_ptr: *?*Entry = &self.retired_head;
        while (prev_ptr.*) |entry| {
            if (entry.active_readers.load(.acquire) == 0) {
                prev_ptr.* = entry.next_retired;
                entry.next_retired = null;
                self.retired_entries -= 1;
                self.retired_code_bytes -= entry.code_bytes;
                if (entry.symbol_record != null) self.retired_symbol_registrations -= 1;
                entry.next_destroy = destroy_head.*;
                destroy_head.* = entry;
                self.total_reclamations += 1;
                reclaimed += 1;
            } else {
                prev_ptr = &entry.next_retired;
            }
        }
        return reclaimed;
    }

    fn evictLocked(
        self: *CodeCache,
        target_code_bytes: usize,
        target_entries: usize,
        force_young: bool,
        allow_pinned: bool,
        destroy_head: *?*Entry,
    ) EvictionReport {
        var report = EvictionReport{};
        var skipped_young: usize = 0;
        // Intrusive LRU traversal (`lru_head -> lru_tail` is strictly ordered
        // by ascending `last_used_tick`): pass 1 evicts unpinned cold entries
        // in O(N), pass 2 (only if `allow_pinned`) evicts pinned cold entries (#245).
        var pass: u8 = 0;
        while (pass < (if (allow_pinned) @as(u8, 2) else @as(u8, 1))) : (pass += 1) {
            const evict_pinned_pass = (pass == 1);
            var cur = self.lru_head;
            while (cur) |entry| {
                if (self.live_code_bytes <= target_code_bytes and self.live.items.len <= target_entries) {
                    return report;
                }
                const next = entry.lru_next;
                const age = self.epoch -| entry.inserted_epoch;
                if (!force_young and age < self.config.min_age_epochs) {
                    if (!evict_pinned_pass) skipped_young += 1;
                    cur = next;
                    continue;
                }
                const pinned = entry.active_readers.load(.acquire) != 0;
                if (pinned != evict_pinned_pass) {
                    cur = next;
                    continue;
                }
                const idx = self.id_to_index.get(entry.id) orelse unreachable;
                _ = self.removeLiveAtLocked(idx);
                const cbytes = entry.code_bytes;
                self.live_code_bytes -= cbytes;
                self.live_metadata_bytes -= entry.metadata_bytes;
                if (entry.symbol_record != null) self.live_symbol_registrations -= 1;
                self.total_evictions += 1;
                report.evicted_entries += 1;
                const before_reclaimed = self.total_reclamations;
                self.retireEntryLocked(entry, destroy_head);
                if (self.total_reclamations > before_reclaimed) {
                    report.reclaimed_immediately += 1;
                    report.reclaimed_code_bytes += cbytes;
                } else {
                    report.deferred_entries += 1;
                }
                cur = next;
            }
        }
        if ((self.live_code_bytes > target_code_bytes or self.live.items.len > target_entries) and skipped_young > 0) {
            report.thrash_skipped += skipped_young;
            self.total_thrash_skips += skipped_young;
        }
        return report;
    }
};

test "executable_memory hard budget cap and idle slab reclamation (#480 / #1227)" {
    if (comptime !executable_memory.supported) return;

    const prev_cap = executable_memory.maxMappingBytes();
    defer executable_memory.setMaxMappingBytes(prev_cap);

    const base = executable_memory.accountingSnapshot();
    const first_mem = try executable_memory.Memory.init(64);
    const first_size = first_mem.mapping.len;
    executable_memory.setMaxMappingBytes(base.live_mapping_bytes + first_size);

    try std.testing.expectError(error.CodeBudgetExceeded, executable_memory.Memory.init(64));
    const after_reject = executable_memory.accountingSnapshot();
    try std.testing.expectEqual(base.total_budget_rejections + 1, after_reject.total_budget_rejections);
    try std.testing.expectEqual(base.live_mappings + 1, after_reject.live_mappings);

    var owned = first_mem;
    owned.deinit();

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

    const dummy_code: [32]u8 = @splat(0x90);

    var cache = CodeCache.init(std.testing.allocator, .{
        .max_code_bytes = 96,
        .max_entries = 8,
        .high_water_pct = 85,
        .low_water_pct = 65,
        .min_age_epochs = 2,
    });
    defer cache.deinit();

    const huge_code: [128]u8 = @splat(0x90);
    var huge = try executable_memory.Memory.initFromBytes(&huge_code);
    defer huge.deinit();
    try std.testing.expectError(error.CodeBudgetExceeded, cache.insert(.js_optimizer, huge, 16));

    const id1 = try cache.insert(.js_baseline, try executable_memory.Memory.initFromBytes(&dummy_code), 64);
    const id2 = try cache.insert(.wasm_optimizer, try executable_memory.Memory.initFromBytes(&dummy_code), 64);

    const young_rep = cache.evictForPressure(0, false);
    try std.testing.expectEqual(@as(usize, 0), young_rep.evicted_entries);
    try std.testing.expect(young_rep.thrash_skipped >= 2);

    const h1 = cache.acquire(id1).?;
    try std.testing.expectEqual(@as(usize, 32), h1.executableBytes().len);
    const h2 = cache.acquire(id2).?;
    h2.release();
    _ = cache.advanceEpoch();
    _ = cache.advanceEpoch();

    const rep = cache.evictForPressure(0, false);
    try std.testing.expectEqual(@as(usize, 2), rep.evicted_entries);
    try std.testing.expectEqual(@as(usize, 1), rep.reclaimed_immediately);
    try std.testing.expectEqual(@as(usize, 1), rep.deferred_entries);
    try std.testing.expect(h1.isRetired());

    try std.testing.expectEqual(@as(usize, 32), h1.executableBytes().len);
    const snap_mid = cache.snapshot();
    try std.testing.expectEqual(@as(usize, 0), snap_mid.live_entries);
    try std.testing.expectEqual(@as(usize, 1), snap_mid.retired_entries);
    try std.testing.expectEqual(@as(usize, 32), snap_mid.retired_code_bytes);

    h1.release();
    try std.testing.expectEqual(@as(usize, 1), cache.reclaimRetired());
    const snap_end = cache.snapshot();
    try std.testing.expectEqual(@as(usize, 0), snap_end.retired_entries);
    try std.testing.expectEqual(@as(usize, 0), snap_end.retired_code_bytes);
    try std.testing.expectEqual(@as(u64, 2), snap_end.total_reclamations);
}

test "CodeCache epoch-coupled observability keeps symbols/inline-frames alive until final reader drains (#501 / #1248)" {
    if (comptime !executable_memory.supported) return;

    const TestPublisher = struct {
        live_count: std.atomic.Value(usize) = .init(0),
        total_published: std.atomic.Value(usize) = .init(0),
        total_unpublished: std.atomic.Value(usize) = .init(0),

        fn publishFn(ctx: ?*anyopaque, allocator: std.mem.Allocator, artifact: observability.Artifact) observability.PublishError!?*anyopaque {
            _ = allocator;
            _ = artifact;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            _ = self.live_count.fetchAdd(1, .acq_rel);
            const seq = self.total_published.fetchAdd(1, .acq_rel) + 1;
            return @ptrFromInt(seq * 8);
        }

        fn unpublishFn(ctx: ?*anyopaque, token: *anyopaque) void {
            _ = token;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            const prev = self.live_count.fetchSub(1, .acq_rel);
            std.debug.assert(prev > 0);
            _ = self.total_unpublished.fetchAdd(1, .acq_rel);
        }

        fn iface(self: *@This()) observability.Publisher {
            return .{
                .context = self,
                .publish_fn = publishFn,
                .unpublish_fn = unpublishFn,
            };
        }
    };

    var registry = observability.SignalSafeRegistry{};
    var pub_state = TestPublisher{};
    const acct_before = executable_memory.accountingSnapshot();

    {
        var cache = CodeCache.init(std.testing.allocator, .{
            .max_code_bytes = 256,
            .max_entries = 16,
            .min_age_epochs = 1,
            .observability = .{
                .registry = &registry,
                .publisher = pub_state.iface(),
            },
        });
        defer cache.deinit();

        const code_bytes: [32]u8 = @splat(0x90);
        const inline_frames = [_]observability.InlineFrame{
            .{
                .parent = null,
                .function_name = "inlinedLeaf",
                .function_identity = 0x777,
                .script_id = 42,
                .source_url = "leaf.js",
                .bytecode_offset = 12,
                .source = .{ .byte_offset = 100, .line = 7, .column = 3 },
            },
        };
        const pc_locs = [_]observability.PcLocation{
            .{ .native_offset = 0 },
            .{ .native_offset = 8, .bytecode_offset = 16, .source = .{ .byte_offset = 120, .line = 9, .column = 5 }, .inline_frame_index = 0 },
        };

        const id = try cache.insertWithObservability(
            .js_optimizer,
            try executable_memory.Memory.initFromBytes(&code_bytes),
            16,
            .{
                .symbol_name = "zig_js_opt_hotLoop",
                .function_name = "hotLoop",
                .function_identity = 0x501,
                .script_id = 42,
                .source_url = "app.js",
                .source_byte_offset = 10,
                .source_line = 2,
                .source_column = 1,
                .pc_locations = &pc_locs,
                .inline_frames = &inline_frames,
            },
        );

        try std.testing.expectEqual(@as(usize, 1), pub_state.live_count.load(.acquire));
        const h = cache.acquire(id).?;
        const pc = @intFromPtr(h.executableBytes().ptr) + 8;

        var sym_buf: [64]u8 = undefined;
        var fn_buf: [64]u8 = undefined;
        var url_buf: [64]u8 = undefined;
        var frame_buf: [4]observability.SignalSafeInlineFrame = undefined;
        var pool_buf: [128]u8 = undefined;
        const lookup_bufs = observability.SignalSafeInlineBuffers{
            .base = .{ .symbol_name = &sym_buf, .function_name = &fn_buf, .source_url = &url_buf },
            .frames = &frame_buf,
            .string_pool = &pool_buf,
        };

        // Live lookup sees retired=false and exact inline frame chain.
        const live_hit = (try registry.lookupStack(pc, lookup_bufs)) orelse return error.TestUnexpectedResult;
        try std.testing.expect(!live_hit.snapshot.retired);
        try std.testing.expectEqualStrings("zig_js_opt_hotLoop", live_hit.snapshot.symbol_name);
        try std.testing.expectEqual(@as(usize, 1), live_hit.inline_frames.len);
        try std.testing.expectEqualStrings("inlinedLeaf", live_hit.inline_frames[0].function_name);

        // Explicitly retire while reader handle `h` is still executing!
        try std.testing.expect(cache.retire(id));
        try std.testing.expect(h.isRetired());
        try std.testing.expect(cache.acquire(id) == null);

        // Symbol & publisher MUST remain registered with retired=true until reader drains!
        try std.testing.expectEqual(@as(usize, 1), pub_state.live_count.load(.acquire));
        const snap_pinned = cache.snapshot();
        try std.testing.expectEqual(@as(usize, 0), snap_pinned.live_symbol_registrations);
        try std.testing.expectEqual(@as(usize, 1), snap_pinned.retired_symbol_registrations);

        const retired_hit = (try registry.lookupStack(pc, lookup_bufs)) orelse return error.TestUnexpectedResult;
        try std.testing.expect(retired_hit.snapshot.retired);
        try std.testing.expectEqualStrings("hotLoop", retired_hit.snapshot.function_name);
        try std.testing.expectEqual(@as(usize, 1), retired_hit.inline_frames.len);

        // Drain reader and reclaim -> symbol & publisher deregister cleanly!
        h.release();
        try std.testing.expectEqual(@as(usize, 1), cache.reclaimRetired());
        try std.testing.expectEqual(@as(usize, 0), pub_state.live_count.load(.acquire));
        try std.testing.expectEqual(@as(usize, 1), pub_state.total_unpublished.load(.acquire));
        try std.testing.expect((try registry.lookupStack(pc, lookup_bufs)) == null);
    }

    const acct_after = executable_memory.accountingSnapshot();
    try std.testing.expectEqual(acct_before.live_mappings, acct_after.live_mappings);
    try std.testing.expectEqual(acct_before.live_mapping_bytes, acct_after.live_mapping_bytes);
}

test "CodeCache 64-epoch multi-phase plateau soak and 4-thread concurrent observability TSan stress (#492 / #501 / #1248)" {
    if (comptime !executable_memory.supported) return;

    const CounterPub = struct {
        live: std.atomic.Value(usize) = .init(0),
        seq: std.atomic.Value(usize) = .init(0),

        fn publishFn(ctx: ?*anyopaque, allocator: std.mem.Allocator, artifact: observability.Artifact) observability.PublishError!?*anyopaque {
            _ = allocator;
            _ = artifact;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            _ = self.live.fetchAdd(1, .acq_rel);
            const id = self.seq.fetchAdd(1, .acq_rel) + 1;
            return @ptrFromInt(id * 16);
        }

        fn unpublishFn(ctx: ?*anyopaque, token: *anyopaque) void {
            _ = token;
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            const prev = self.live.fetchSub(1, .acq_rel);
            std.debug.assert(prev > 0);
        }

        fn iface(self: *@This()) observability.Publisher {
            return .{ .context = self, .publish_fn = publishFn, .unpublish_fn = unpublishFn };
        }
    };

    const acct_before = executable_memory.accountingSnapshot();
    var registry = observability.SignalSafeRegistry{};
    var pub_state = CounterPub{};

    // Phase 1: 64-epoch deterministic plateau soak (early vs late window bounds).
    {
        var cache = CodeCache.init(std.testing.allocator, .{
            .max_code_bytes = 512,
            .max_entries = 16,
            .high_water_pct = 80,
            .low_water_pct = 55,
            .min_age_epochs = 2,
            .observability = .{
                .registry = &registry,
                .publisher = pub_state.iface(),
            },
        });
        defer cache.deinit();

        const payload: [32]u8 = @splat(0x90);
        var early_peak_code: usize = 0;
        var late_peak_code: usize = 0;
        var early_peak_syms: usize = 0;
        var late_peak_syms: usize = 0;

        for (0..64) |epoch_idx| {
            const kind: EntryKind = @enumFromInt(@as(u8, @intCast(epoch_idx % 4)));
            const id1 = try cache.insertWithObservability(kind, try executable_memory.Memory.initFromBytes(&payload), 16, .{
                .symbol_name = "soak_sym_a",
                .function_name = "soakA",
                .script_id = epoch_idx,
                .source_url = "soak.js",
            });
            const id2 = try cache.insertWithObservability(kind, try executable_memory.Memory.initFromBytes(&payload), 16, .{
                .symbol_name = "soak_sym_b",
                .function_name = "soakB",
                .script_id = epoch_idx,
                .source_url = "soak.js",
            });

            if (cache.acquire(id1)) |h| {
                // Simulate pressure drop during phase transitions while reader is active.
                if ((epoch_idx & 7) == 3) {
                    _ = cache.evictForPressure(192, false);
                }
                if ((epoch_idx & 7) == 7) {
                    _ = cache.retire(id2);
                }
                h.release();
            }
            _ = cache.advanceEpoch();

            const snap = cache.snapshot();
            try std.testing.expect(snap.live_code_bytes <= 512);
            try std.testing.expect(snap.live_entries <= 16);
            try std.testing.expectEqual(snap.live_symbol_registrations + snap.retired_symbol_registrations, pub_state.live.load(.acquire));

            if (epoch_idx >= 8 and epoch_idx < 32) {
                early_peak_code = @max(early_peak_code, snap.live_code_bytes);
                early_peak_syms = @max(early_peak_syms, snap.live_symbol_registrations);
            } else if (epoch_idx >= 40) {
                late_peak_code = @max(late_peak_code, snap.live_code_bytes);
                late_peak_syms = @max(late_peak_syms, snap.live_symbol_registrations);
            }
        }
        // Strict plateau: late window never grows monotonically above early window ceiling.
        try std.testing.expect(late_peak_code <= 512);
        try std.testing.expect(late_peak_code <= early_peak_code + 64);
        try std.testing.expect(late_peak_syms <= early_peak_syms + 2);
    }
    try std.testing.expectEqual(@as(usize, 0), pub_state.live.load(.acquire));

    // Phase 2: 4-thread concurrent insert/acquire/retire/evict/reclaim + lock-free SignalSafeRegistry lookup!
    {
        var cache = CodeCache.init(std.testing.allocator, .{
            .max_code_bytes = 512,
            .max_entries = 16,
            .high_water_pct = 80,
            .low_water_pct = 50,
            .min_age_epochs = 1,
            .observability = .{
                .registry = &registry,
                .publisher = pub_state.iface(),
            },
        });
        defer cache.deinit();

        const Shared = struct {
            cache: *CodeCache,
            registry: *observability.SignalSafeRegistry,
            recent_pcs: [4]std.atomic.Value(usize) = .{ .init(0), .init(0), .init(0), .init(0) },
        };
        var shared = Shared{ .cache = &cache, .registry = &registry };

        const Worker = struct {
            fn run(s: *Shared, tid: usize) void {
                const payload: [32]u8 = @splat(0x90);
                var recent_ids: [4]u64 = .{ 0, 0, 0, 0 };
                var sym_buf: [64]u8 = undefined;
                var fn_buf: [64]u8 = undefined;
                var url_buf: [64]u8 = undefined;
                const bufs = observability.SignalSafeBuffers{
                    .symbol_name = &sym_buf,
                    .function_name = &fn_buf,
                    .source_url = &url_buf,
                };
                for (0..40) |iter| {
                    var mem = executable_memory.Memory.initFromBytes(&payload) catch continue;
                    const pc = @intFromPtr(mem.executableBytes().ptr);
                    if (s.cache.insertWithObservability(.js_optimizer, mem, 16, .{
                        .symbol_name = "tsan_worker_fn",
                        .function_name = "workerFn",
                        .script_id = tid,
                        .source_url = "tsan.js",
                    })) |id| {
                        recent_ids[iter % 4] = id;
                        s.recent_pcs[tid].store(pc, .release);
                    } else |_| {
                        mem.deinit();
                    }

                    const target = recent_ids[(iter + tid) % 4];
                    if (target != 0) {
                        if (s.cache.acquire(target)) |h| {
                            const hpc = @intFromPtr(h.executableBytes().ptr);
                            if (h.executableBytes().len != 32) @panic("corrupted executable slice");
                            // While handle is pinned, signal-safe lookup MUST resolve it safely!
                            const hit = (s.registry.lookup(hpc + 4, bufs) catch @panic("lookup error")) orelse @panic("missing pinned symbol");
                            if (!std.mem.eql(u8, hit.symbol_name, "tsan_worker_fn")) @panic("corrupted symbol");
                            h.release();
                        }
                    }

                    // Also probe another thread's recent PC lock-free (may hit live, retired, or null — must never race!).
                    const peer_pc = s.recent_pcs[(tid + 1) % 4].load(.acquire);
                    if (peer_pc != 0) {
                        _ = s.registry.lookup(peer_pc + 4, bufs) catch {};
                    }

                    if ((iter & 7) == 7) {
                        _ = s.cache.evictForPressure(128, false);
                    }
                    if ((iter & 3) == 3) {
                        _ = s.cache.reclaimRetired();
                    }
                }
            }
        };

        var threads: [4]std.Thread = undefined;
        for (&threads, 0..) |*t, i| {
            t.* = try std.Thread.spawn(.{}, Worker.run, .{ &shared, i });
        }
        for (threads) |t| t.join();
        _ = cache.reclaimRetired();
        const snap = cache.snapshot();
        try std.testing.expect(snap.total_insertions >= 40);
        try std.testing.expect(snap.live_code_bytes <= 512);
        try std.testing.expectEqual(snap.live_symbol_registrations + snap.retired_symbol_registrations, pub_state.live.load(.acquire));
    }

    try std.testing.expectEqual(@as(usize, 0), pub_state.live.load(.acquire));
    const acct_after = executable_memory.accountingSnapshot();
    try std.testing.expectEqual(acct_before.live_mappings, acct_after.live_mappings);
    try std.testing.expectEqual(acct_before.live_mapping_bytes, acct_after.live_mapping_bytes);
    try std.testing.expectEqual(acct_before.live_code_bytes, acct_after.live_code_bytes);
}
