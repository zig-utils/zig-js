//! Object shapes (a.k.a. hidden classes / maps) — tier-3 of the perf ladder.
//!
//! Instead of every object carrying its own name→value hashmap, objects that
//! are built the same way *share* a `Shape`: an immutable description of which
//! property names exist and at which flat `slots` index each lives. Adding a
//! property walks a transition edge to a child shape (created once, then cached
//! and shared), so objects with the same construction history end up pointing at
//! the same `Shape`. That sharing is what later makes inline caches monomorphic,
//! and it means object creation no longer allocates a per-object hashmap — just
//! a small `slots` array.
//!
//! Shapes live in the owning Context's arena (their property-name strings are
//! context-scoped), so a Context owns one root (empty) shape and every object
//! transitions out from there. The transition map is locked per shape: the
//! no-GIL default allows ordinary JS mutation in parallel, and the map does not
//! depend on the optional GIL fallback for convergence or hash-table integrity.

const std = @import("std");
const agent = @import("agent.zig");

pub const ShapeStats = struct {
    transition_requests: u64 = 0,
    transition_hits: u64 = 0,
    transition_misses: u64 = 0,
    transition_lock_yields: u64 = 0,
};

const ShapeCounters = struct {
    transition_requests: std.atomic.Value(u64) = .init(0),
    transition_hits: std.atomic.Value(u64) = .init(0),
    transition_misses: std.atomic.Value(u64) = .init(0),
    transition_lock_yields: std.atomic.Value(u64) = .init(0),
};

const shape_counter_stripes = 16;

const PaddedShapeCounters = struct {
    counters: ShapeCounters align(std.atomic.cache_line) = .{},
};

var shape_counters: [shape_counter_stripes]PaddedShapeCounters = @splat(.{});
var shape_stats_enabled: std.atomic.Value(bool) = .init(false);
var next_shape_stat_stripe: std.atomic.Value(u32) = .init(0);
threadlocal var tls_shape_stat_stripe: u8 = 0xff;

inline fn currentStatStripe() usize {
    const cached = tls_shape_stat_stripe;
    if (cached < shape_counter_stripes) return cached;
    const assigned: u8 = @intCast(next_shape_stat_stripe.fetchAdd(1, .monotonic) & (shape_counter_stripes - 1));
    tls_shape_stat_stripe = assigned;
    return assigned;
}

var shape_stats_lock: std.atomic.Mutex = .unlocked;

pub fn resetShapeStats() void {
    while (!shape_stats_lock.tryLock()) std.atomic.spinLoopHint();
    defer shape_stats_lock.unlock();
    shape_stats_enabled.store(false, .release);
    for (&shape_counters) |*stripe| {
        stripe.counters.transition_requests.store(0, .release);
        stripe.counters.transition_hits.store(0, .release);
        stripe.counters.transition_misses.store(0, .release);
        stripe.counters.transition_lock_yields.store(0, .release);
    }
    shape_stats_enabled.store(true, .release);
}

pub fn disableShapeStats() void {
    while (!shape_stats_lock.tryLock()) std.atomic.spinLoopHint();
    defer shape_stats_lock.unlock();
    shape_stats_enabled.store(false, .release);
}

pub fn shapeStats() ShapeStats {
    var out: ShapeStats = .{};
    for (&shape_counters) |*stripe| {
        out.transition_requests += stripe.counters.transition_requests.load(.acquire);
        out.transition_hits += stripe.counters.transition_hits.load(.acquire);
        out.transition_misses += stripe.counters.transition_misses.load(.acquire);
        out.transition_lock_yields += stripe.counters.transition_lock_yields.load(.acquire);
    }
    return out;
}

inline fn bumpShapeStat(comptime field: []const u8) void {
    if (!shape_stats_enabled.load(.monotonic)) return;
    _ = @field(shape_counters[currentStatStripe()].counters, field).fetchAdd(1, .monotonic);
}

/// Immutable collision-free string map. Every update path-copies an AVL spine,
/// so a published root and all nodes reachable from it remain read-only forever.
/// Byte ordering gives a worst-case O(log entries) tree bound independently of
/// attacker-controlled hash collisions; comparisons themselves remain
/// proportional to the exact property-name bytes they distinguish.
fn PersistentStringTree(comptime ValueType: type) type {
    return struct {
        pub const Node = struct {
            left: ?*const Node,
            right: ?*const Node,
            key: []const u8,
            value: ValueType,
            height: u8,
        };

        fn height(node: ?*const Node) u8 {
            return if (node) |present| present.height else 0;
        }

        fn create(
            arena: std.mem.Allocator,
            left: ?*const Node,
            right: ?*const Node,
            key: []const u8,
            tree_value: ValueType,
        ) std.mem.Allocator.Error!*const Node {
            const node = try arena.create(Node);
            node.* = .{
                .left = left,
                .right = right,
                .key = key,
                .value = tree_value,
                .height = 1 + @max(height(left), height(right)),
            };
            return node;
        }

        fn assemble(
            arena: std.mem.Allocator,
            left: ?*const Node,
            right: ?*const Node,
            key: []const u8,
            tree_value: ValueType,
        ) std.mem.Allocator.Error!*const Node {
            const left_height: i16 = height(left);
            const right_height: i16 = height(right);
            const balance = left_height - right_height;
            if (balance > 1) {
                const branch = left.?;
                if (height(branch.left) >= height(branch.right)) {
                    const rotated_right = try create(arena, branch.right, right, key, tree_value);
                    return create(arena, branch.left, rotated_right, branch.key, branch.value);
                }
                const pivot = branch.right.?;
                const rotated_left = try create(arena, branch.left, pivot.left, branch.key, branch.value);
                const rotated_right = try create(arena, pivot.right, right, key, tree_value);
                return create(arena, rotated_left, rotated_right, pivot.key, pivot.value);
            }
            if (balance < -1) {
                const branch = right.?;
                if (height(branch.right) >= height(branch.left)) {
                    const rotated_left = try create(arena, left, branch.left, key, tree_value);
                    return create(arena, rotated_left, branch.right, branch.key, branch.value);
                }
                const pivot = branch.left.?;
                const rotated_left = try create(arena, left, pivot.left, key, tree_value);
                const rotated_right = try create(arena, pivot.right, branch.right, branch.key, branch.value);
                return create(arena, rotated_left, rotated_right, pivot.key, pivot.value);
            }
            return create(arena, left, right, key, tree_value);
        }

        pub const BatchEntry = struct {
            key: []const u8,
            value: ValueType,
        };

        /// Balance two AVL subtrees with arbitrary heights around `(key, val)`.
        fn join(
            arena: std.mem.Allocator,
            left: ?*const Node,
            key: []const u8,
            tree_value: ValueType,
            right: ?*const Node,
        ) std.mem.Allocator.Error!*const Node {
            const lh: i16 = height(left);
            const rh: i16 = height(right);
            if (lh > rh + 1) {
                const l = left.?;
                return assemble(arena, l.left, try join(arena, l.right, key, tree_value, right), l.key, l.value);
            }
            if (rh > lh + 1) {
                const r = right.?;
                return assemble(arena, try join(arena, left, key, tree_value, r.left), r.right, r.key, r.value);
            }
            return create(arena, left, right, key, tree_value);
        }

        fn buildBalanced(arena: std.mem.Allocator, sorted: []const BatchEntry) std.mem.Allocator.Error!?*const Node {
            if (sorted.len == 0) return null;
            const mid = sorted.len / 2;
            const left = try buildBalanced(arena, sorted[0..mid]);
            const right = try buildBalanced(arena, sorted[mid + 1 ..]);
            return try create(arena, left, right, sorted[mid].key, sorted[mid].value);
        }

        /// Merge a strictly-sorted unique slice of entries into an immutable
        /// AVL tree in a single bottom-up pass, avoiding per-key spine copies.
        pub fn putSorted(
            arena: std.mem.Allocator,
            root: ?*const Node,
            sorted: []const BatchEntry,
        ) std.mem.Allocator.Error!?*const Node {
            if (sorted.len == 0) return root;
            const current = root orelse return buildBalanced(arena, sorted);
            // Binary search `sorted` for `current.key`.
            var lo: usize = 0;
            var hi: usize = sorted.len;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                if (std.mem.order(u8, sorted[mid].key, current.key) == .lt) {
                    lo = mid + 1;
                } else {
                    hi = mid;
                }
            }
            const left_entries = sorted[0..lo];
            var val = current.value;
            var right_start = lo;
            if (lo < sorted.len and std.mem.eql(u8, sorted[lo].key, current.key)) {
                val = sorted[lo].value;
                right_start = lo + 1;
            }
            const right_entries = sorted[right_start..];
            const new_left = if (left_entries.len > 0) try putSorted(arena, current.left, left_entries) else current.left;
            const new_right = if (right_entries.len > 0) try putSorted(arena, current.right, right_entries) else current.right;
            return try join(arena, new_left, current.key, val, new_right);
        }

        pub fn put(
            arena: std.mem.Allocator,
            root: ?*const Node,
            key: []const u8,
            tree_value: ValueType,
        ) std.mem.Allocator.Error!*const Node {
            const current = root orelse return create(arena, null, null, key, tree_value);
            return switch (std.mem.order(u8, key, current.key)) {
                .lt => assemble(arena, try put(arena, current.left, key, tree_value), current.right, current.key, current.value),
                .gt => assemble(arena, current.left, try put(arena, current.right, key, tree_value), current.key, current.value),
                .eq => create(arena, current.left, current.right, key, tree_value),
            };
        }

        pub fn get(root: ?*const Node, key: []const u8) ?ValueType {
            var cursor = root;
            while (cursor) |current| {
                switch (std.mem.order(u8, key, current.key)) {
                    .lt => cursor = current.left,
                    .gt => cursor = current.right,
                    .eq => return current.value,
                }
            }
            return null;
        }

        pub fn getComparisonCount(root: ?*const Node, key: []const u8) usize {
            var cursor = root;
            var comparisons: usize = 0;
            while (cursor) |current| {
                comparisons += 1;
                switch (std.mem.order(u8, key, current.key)) {
                    .lt => cursor = current.left,
                    .gt => cursor = current.right,
                    .eq => return comparisons,
                }
            }
            return comparisons;
        }
    };
}

/// Append-only concurrent exact string map. One writer per owning Shape is
/// already serialized by `transition_lock`; readers traverse immutable keys and
/// release-published forward links without taking that lock. SipHash-keyed
/// levels keep the expected search bound logarithmic even when property names
/// are attacker-controlled, while one node per edge avoids the AVL path-copy
/// amplification that made independent transition publishers saturate memory.
fn ConcurrentStringSkipList(comptime ValueType: type) type {
    return struct {
        pub const max_level: usize = 24;
        const Link = std.atomic.Value(?*const Node);
        const SipHash = std.crypto.auth.siphash.SipHash64(2, 4);

        pub const Node = struct {
            key: []const u8,
            value: ValueType,
            height: u8,

            /// Trailing `[height]Link` forward pointers stored immediately after
            /// the Node header, cutting average node size from 224 B to ~48 B.
            inline fn nextConst(self: *const Node) [*]const Link {
                comptime std.debug.assert(@sizeOf(Node) % @alignOf(Link) == 0);
                const base: [*]const u8 = @ptrCast(self);
                return @ptrCast(@alignCast(base + @sizeOf(Node)));
            }

            inline fn nextMut(self: *Node) [*]Link {
                comptime std.debug.assert(@sizeOf(Node) % @alignOf(Link) == 0);
                const base: [*]u8 = @ptrCast(self);
                return @ptrCast(@alignCast(base + @sizeOf(Node)));
            }
        };

        pub const Head = struct {
            next: [max_level]Link,
            height: std.atomic.Value(u8) = .init(1),
            seed: [SipHash.key_length]u8,
        };

        fn emptyLinks() [max_level]Link {
            var links: [max_level]Link = undefined;
            for (&links) |*link| link.* = .init(null);
            return links;
        }

        pub fn initHead(head: *Head, seed: [SipHash.key_length]u8) void {
            head.* = .{ .next = emptyLinks(), .seed = seed };
        }

        pub fn createHead(arena: std.mem.Allocator, seed: [SipHash.key_length]u8) std.mem.Allocator.Error!*Head {
            const head = try arena.create(Head);
            initHead(head, seed);
            return head;
        }

        pub fn nodeHeightWithSeed(seed: *const [SipHash.key_length]u8, key: []const u8) u8 {
            const hash = SipHash.toInt(key, seed);
            return @intCast(@min(@as(usize, @ctz(hash)) + 1, max_level));
        }

        pub fn nodeHeight(head: *const Head, key: []const u8) u8 {
            return nodeHeightWithSeed(&head.seed, key);
        }

        pub fn nodeByteSize(height: u8) usize {
            return @sizeOf(Node) + @as(usize, height) * @sizeOf(Link);
        }

        pub fn get(head: ?*const Head, key: []const u8) ?ValueType {
            const list = head orelse return null;
            var predecessor: ?*const Node = null;
            var level: usize = list.height.load(.acquire);
            while (level > 0) {
                level -= 1;
                var cursor = if (predecessor) |node|
                    node.nextConst()[level].load(.acquire)
                else
                    list.next[level].load(.acquire);
                while (cursor) |node| {
                    switch (std.mem.order(u8, node.key, key)) {
                        .lt => {
                            predecessor = node;
                            cursor = node.nextConst()[level].load(.acquire);
                        },
                        .eq => return node.value,
                        .gt => break,
                    }
                }
            }
            return null;
        }

        /// Infallibly publish a pre-allocated skip-list node while the owning
        /// Shape's writer lock is held. Used by single-allocation transition
        /// coalescing (#531 / #1259).
        pub fn insertPreallocated(
            head: *Head,
            node: *Node,
            height: u8,
            key: []const u8,
            list_value: ValueType,
        ) void {
            var predecessors: [max_level]*Link = undefined;
            var predecessor: ?*const Node = null;
            const current_height: usize = head.height.load(.monotonic);
            for (current_height..max_level) |index| predecessors[index] = &head.next[index];
            var level = current_height;
            while (level > 0) {
                level -= 1;
                var link: *Link = if (predecessor) |n|
                    @constCast(&n.nextConst()[level])
                else
                    &head.next[level];
                var cursor = link.load(.acquire);
                while (cursor) |n| {
                    switch (std.mem.order(u8, n.key, key)) {
                        .lt => {
                            predecessor = n;
                            link = @constCast(&n.nextConst()[level]);
                            cursor = link.load(.acquire);
                        },
                        .eq => return,
                        .gt => break,
                    }
                }
                predecessors[level] = link;
            }

            node.* = .{ .key = key, .value = list_value, .height = height };
            const links = node.nextMut();
            for (0..height) |index|
                links[index] = .init(predecessors[index].load(.monotonic));
            for (0..height) |index| predecessors[index].store(node, .release);
            if (height > head.height.load(.monotonic)) head.height.store(height, .release);
        }

        /// Insert while the owning Shape's writer lock is held. No fallible work
        /// occurs after the node allocation, so allocation failure publishes no
        /// partial edge.
        pub fn put(
            arena: std.mem.Allocator,
            head: *Head,
            key: []const u8,
            list_value: ValueType,
        ) std.mem.Allocator.Error!void {
            const height = nodeHeight(head, key);
            const node_align = comptime std.mem.Alignment.fromByteUnits(@max(@alignOf(Node), @alignOf(Link)));
            const raw = try arena.alignedAlloc(u8, node_align, nodeByteSize(height));
            const node: *Node = @ptrCast(@alignCast(raw.ptr));
            insertPreallocated(head, node, height, key, list_value);
        }

        pub fn getComparisonCount(head: ?*const Head, key: []const u8) usize {
            const list = head orelse return 0;
            var predecessor: ?*const Node = null;
            var comparisons: usize = 0;
            var level: usize = list.height.load(.acquire);
            while (level > 0) {
                level -= 1;
                var cursor = if (predecessor) |node|
                    node.nextConst()[level].load(.acquire)
                else
                    list.next[level].load(.acquire);
                while (cursor) |node| {
                    comparisons += 1;
                    switch (std.mem.order(u8, node.key, key)) {
                        .lt => {
                            predecessor = node;
                            cursor = node.nextConst()[level].load(.acquire);
                        },
                        .eq, .gt => break,
                    }
                    if (std.mem.eql(u8, node.key, key)) return comparisons;
                }
            }
            return comparisons;
        }
    };
}

/// One secure root secret feeds independently domain-separated
/// algorithmic-complexity keys for this realm. Transition maps are the primary
/// consumer; parser-owned transient indexes also borrow this source so parsing
/// does not request OS entropy per table. SipHash acts as the derivation PRF,
/// and the atomic domain allocator keeps every output distinct under parallel
/// realm use.
const TransitionKeySource = struct {
    const SipHash = std.crypto.auth.siphash.SipHash64(2, 4);

    root_secret: [SipHash.key_length]u8,
    next_domain: std.atomic.Value(u64) = .init(0),

    fn claimDomain(self: *TransitionKeySource) std.mem.Allocator.Error!u64 {
        var current = self.next_domain.load(.monotonic);
        while (current != std.math.maxInt(u64)) {
            if (self.next_domain.cmpxchgWeak(current, current + 1, .monotonic, .monotonic)) |observed| {
                current = observed;
                continue;
            }
            return current;
        }
        // Reusing a domain would repeat a transition-map key. No real realm can
        // allocate 2^64 maps, but the security invariant still fails closed.
        return error.OutOfMemory;
    }

    fn derive(self: *TransitionKeySource) std.mem.Allocator.Error![SipHash.key_length]u8 {
        const domain = try self.claimDomain();
        var input: [9]u8 = undefined;
        std.mem.writeInt(u64, input[0..8], domain, .little);

        var derived: [SipHash.key_length]u8 = undefined;
        input[8] = 0;
        std.mem.writeInt(u64, derived[0..8], SipHash.toInt(&input, &self.root_secret), .little);
        input[8] = 1;
        std.mem.writeInt(u64, derived[8..16], SipHash.toInt(&input, &self.root_secret), .little);
        return derived;
    }
};

/// Shape allocation and transition-key ownership have the same arena lifetime.
/// Keeping the allocator here lets every Shape carry one owner pointer instead
/// of growing each immutable Shape with both an allocator and a key-source
/// pointer.
const ShapeOwner = struct {
    arena: std.mem.Allocator,
    transition_keys: TransitionKeySource,
};

pub const Shape = struct {
    /// The shape this one extends (null for the root/empty shape).
    parent: ?*Shape,
    /// The single property name this shape adds over `parent` (null at root).
    name: ?[]const u8,
    /// Slot index of `name` (meaningful only when `name != null`).
    slot: u32,
    /// Whether this operation removes `name` instead of publishing its slot.
    /// The first matching operation while walking toward the root wins.
    deleted: bool,
    /// Physical slot span described by this shape. Deletion transitions retain
    /// stable offsets; re-adding a deleted name reuses its prior slot.
    count: u32,
    /// Exact live named-data property count after this operation.
    live_count: u32,
    /// Number of immutable operations from the root. Unlike `count`, this also
    /// includes tombstones and re-adds, so Objects can bound historical lookup
    /// work independently of their physical slot span.
    depth: u32,
    /// Deep shapes carry a persistent exact name -> latest-operation index
    /// checkpointed at adaptive strides, bounding worst-case parent hops while
    /// avoiding Θ(N log N) Context-arena spine amplification on dynamic dicts.
    lookup_root: ?*const LookupTree.Node = null,
    lookup_root_depth: u32 = 0,
    /// Transition fanout is an append-only, keyed skip list. Readers acquire
    /// published links without locking; the existing per-Shape writer lock
    /// Inline fan-out-1 transition edge. Linear shape chains (`{a}->{a,b}->{a,b,c}`)
    /// stay here without allocating the 216-byte skip-list `Head` or running
    /// SipHash; only the second distinct outgoing key promotes to `transition_head`.
    single_transition: std.atomic.Value(?*Shape) = .init(null),
    /// serializes insertion and same-name convergence.
    transition_head: std.atomic.Value(?*TransitionList.Head) = .init(null),
    transition_count: std.atomic.Value(usize) = .init(0),
    /// Fixed-size bounded direct-mapped overflow cache lazily allocated only
    /// once `transition_count >= max_transition_fanout`, so repeated property
    /// transitions past the skip-list cap converge and stop leaking arena Shapes (#165).
    overflow_transitions: std.atomic.Value(?*OverflowCache) = .init(null),
    /// The two most recently taken transition edges, newest first. Probed by
    /// name before the keyed skip list: shapes that fan out widely (the root,
    /// prototype-less dictionaries) still see the same few additions in a row
    /// from one construction site. Advisory: every entry is an immutable
    /// published child, so a stale or racing entry only costs the list probe.
    recent_transitions: [2]std.atomic.Value(?*Shape) = .{ .init(null), .init(null) },
    transition_lock: std.atomic.Mutex = .unlocked,
    owner: *ShapeOwner,

    const lookup_index_threshold: u32 = 32;
    const max_lookup_stride: u32 = 128;
    /// Cap per-Shape outgoing transition fanout cached in the permanent arena
    /// so dynamic-key dictionary objects cannot grow TransitionLists without bound (#155).
    const max_transition_fanout: usize = 4096;
    const overflow_cache_slots: usize = 256;
    const overflow_probe_ways: usize = 8;
    const OverflowCache = [overflow_cache_slots]std.atomic.Value(?*Shape);

    inline fn overflowSlotIndex(head: *const TransitionList.Head, name: []const u8) usize {
        return @intCast(TransitionKeySource.SipHash.toInt(name, &head.seed) & (overflow_cache_slots - 1));
    }

    inline fn recordRecentTransition(self: *Shape, child: *Shape) void {
        const newest = self.recent_transitions[0].load(.acquire);
        if (newest != child) {
            self.recent_transitions[1].store(newest, .release);
            self.recent_transitions[0].store(child, .release);
        }
    }

    inline fn lookupStrideForDepth(depth: u32) u32 {
        if (depth < 512) return 8;
        if (depth < 2048) return 32;
        return max_lookup_stride;
    }

    const TransitionLockResult = union(enum) {
        locked,
        cached: *Shape,
    };

    /// Create the empty root shape for a Context.
    pub fn createRoot(arena: std.mem.Allocator) std.mem.Allocator.Error!*Shape {
        var root_secret: [TransitionKeySource.SipHash.key_length]u8 = undefined;
        // Algorithmic-complexity protection fails closed when the host has no
        // secure entropy, matching attacker-controlled collection hashes.
        agent.engineIo().randomSecure(&root_secret) catch return error.OutOfMemory;
        return createRootWithSeed(arena, root_secret);
    }

    /// Derive one realm-secret seed for a transient native index. The root-owned
    /// atomic domain source is shared by every Shape in the tree, so callers may
    /// hold any current Shape without introducing another secret or
    /// synchronization boundary.
    pub fn deriveSecureHashSeed(self: *Shape) std.mem.Allocator.Error!u64 {
        const key = try self.owner.transition_keys.derive();
        return std.mem.readInt(u64, key[0..8], .little);
    }

    fn createRootWithSeed(arena: std.mem.Allocator, root_secret: [TransitionKeySource.SipHash.key_length]u8) std.mem.Allocator.Error!*Shape {
        const owner = try arena.create(ShapeOwner);
        errdefer arena.destroy(owner);
        owner.* = .{
            .arena = arena,
            .transition_keys = .{ .root_secret = root_secret },
        };
        const root = try arena.create(Shape);
        root.* = .{ .parent = null, .name = null, .slot = 0, .deleted = false, .count = 0, .live_count = 0, .depth = 0, .owner = owner };
        return root;
    }

    pub const LookupState = union(enum) {
        absent,
        deleted: u32,
        present: u32,
    };

    pub const DataWritePlan = union(enum) {
        present: u32,
        transition: struct {
            shape: *Shape,
            slot: u32,
        },
    };

    const LookupTree = PersistentStringTree(LookupState);
    const TransitionList = ConcurrentStringSkipList(*Shape);

    pub fn lookupState(self: *Shape, name: []const u8) LookupState {
        const stop_depth = self.lookup_root_depth;
        var shape: ?*Shape = self;
        while (shape) |current| {
            if (current.depth <= stop_depth) break;
            if (current.name) |candidate| {
                // Most steps are misses between names of equal length; the
                // last byte rejects nearly all of them without a call.
                if (candidate.len == name.len and (name.len == 0 or candidate[name.len - 1] == name[name.len - 1]) and
                    std.mem.eql(u8, candidate, name))
                    return if (current.deleted) .{ .deleted = current.slot } else .{ .present = current.slot };
            }
            shape = current.parent;
        }
        if (self.lookup_root) |root|
            return LookupTree.get(root, name) orelse .absent;
        return .absent;
    }

    /// Find the slot for `name` in this shape, or null if absent. Small shapes
    /// walk a compact parent chain; deep shapes use the immutable exact AVL.
    /// Inline caches at stable access sites skip either path on a hit.
    pub fn lookup(self: *Shape, name: []const u8) ?u32 {
        return switch (self.lookupState(name)) {
            .present => |slot| slot,
            .absent, .deleted => null,
        };
    }

    /// Resolve a small compile-time field set with one newest-to-oldest walk of
    /// a shallow immutable Shape. `classify` must return an exact field index,
    /// not a hash-only identity. Deep shapes deliberately decline this bounded
    /// path and retain their persistent-tree lookups at the caller.
    pub fn classifiedLookupStatesShallow(
        self: *Shape,
        comptime field_count: usize,
        comptime classify: anytype,
        out: *[field_count]LookupState,
    ) bool {
        comptime std.debug.assert(field_count > 0 and field_count <= 64);
        if (self.depth > lookup_index_threshold) return false;
        @memset(out, .absent);
        var resolved: u64 = 0;
        var shape: ?*Shape = self;
        while (shape) |current| : (shape = current.parent) {
            const name = current.name orelse continue;
            const index = classify(name) orelse continue;
            if (index >= field_count) return false;
            const bit = @as(u64, 1) << @intCast(index);
            if (resolved & bit != 0) continue;
            out[index] = if (current.deleted)
                .{ .deleted = current.slot }
            else
                .{ .present = current.slot };
            resolved |= bit;
        }
        return true;
    }

    /// The shape that results from adding `name` to this one. Cached: the same
    /// `name` added to the same shape always returns the same child, so objects
    /// share structure.
    pub fn transition(self: *Shape, name: []const u8) std.mem.Allocator.Error!*Shape {
        return self.transitionFromState(name, self.lookupState(name));
    }

    /// Resolve the shape operation for a low-level own-data write. A cached
    /// immutable edge already proves the current state: an addition child means
    /// the name is absent/deleted, while a deletion child means the parent still
    /// contains the slot being removed. Reuse that proof before walking the
    /// parent chain; cache misses retain the complete lookup/transition path.
    pub fn planDataWrite(self: *Shape, name: []const u8) std.mem.Allocator.Error!DataWritePlan {
        if (self.findTransitionCached(name)) |child| {
            if (child.deleted) return .{ .present = child.slot };
            bumpShapeStat("transition_requests");
            bumpShapeStat("transition_hits");
            return .{ .transition = .{ .shape = child, .slot = child.slot } };
        }
        const state = self.lookupState(name);
        return switch (state) {
            .present => |slot| .{ .present = slot },
            .absent => {
                const child = try self.transitionFromStateAfterCacheMiss(name, state);
                return .{ .transition = .{ .shape = child, .slot = child.slot } };
            },
            .deleted => |slot| .{ .transition = .{
                .shape = try self.transitionFromStateAfterCacheMiss(name, state),
                .slot = slot,
            } },
        };
    }

    pub fn transitionFromState(self: *Shape, name: []const u8, state: LookupState) std.mem.Allocator.Error!*Shape {
        if (state == .present) return self;
        // An immediate delete/re-add is an exact undo: return to the immutable
        // parent shape and create no historical shape or slot capacity.
        if (state == .deleted and self.deleted and self.name != null and std.mem.eql(u8, self.name.?, name))
            return self.parent.?;
        bumpShapeStat("transition_requests");

        if (self.findTransitionCached(name)) |child| {
            bumpShapeStat("transition_hits");
            return child;
        }

        switch (self.lockTransitionsOrCached(name)) {
            .locked => {},
            .cached => |child| {
                bumpShapeStat("transition_hits");
                return child;
            },
        }
        defer self.transition_lock.unlock();

        if (self.findTransitionCached(name)) |child| {
            bumpShapeStat("transition_hits");
            return child;
        }
        bumpShapeStat("transition_misses");
        const slot = switch (state) {
            .deleted => |deleted_slot| deleted_slot,
            .absent => self.count,
            .present => unreachable,
        };
        const next_count = if (state == .absent) self.count + 1 else self.count;
        return self.createAndPublishChildLocked(name, slot, false, next_count, self.live_count + 1);
    }

    /// Complete a transition after an exact cache miss. The writer acquisition
    /// and its recheck still close the concurrent-publication race; only the
    /// redundant lock-free probe is omitted.
    fn transitionFromStateAfterCacheMiss(self: *Shape, name: []const u8, state: LookupState) std.mem.Allocator.Error!*Shape {
        std.debug.assert(state != .present);
        if (state == .deleted and self.deleted and self.name != null and std.mem.eql(u8, self.name.?, name))
            return self.parent.?;
        bumpShapeStat("transition_requests");
        switch (self.lockTransitionsOrCached(name)) {
            .locked => {},
            .cached => |child| {
                bumpShapeStat("transition_hits");
                return child;
            },
        }
        defer self.transition_lock.unlock();

        if (self.findTransitionCached(name)) |child| {
            bumpShapeStat("transition_hits");
            return child;
        }
        bumpShapeStat("transition_misses");
        const slot = switch (state) {
            .deleted => |deleted_slot| deleted_slot,
            .absent => self.count,
            .present => unreachable,
        };
        const next_count = if (state == .absent) self.count + 1 else self.count;
        return self.createAndPublishChildLocked(name, slot, false, next_count, self.live_count + 1);
    }

    /// Shape token for removing a present property while retaining its stable
    /// physical slot. Deleting the most recently added operation can return its
    /// parent directly; all other deletion shapes are cached like additions.
    pub fn deleteTransition(self: *Shape, name: []const u8) std.mem.Allocator.Error!?*Shape {
        const slot = switch (self.lookupState(name)) {
            .present => |present_slot| present_slot,
            .absent, .deleted => return null,
        };
        if (!self.deleted and self.name != null and std.mem.eql(u8, self.name.?, name))
            return self.parent;

        if (self.findTransitionCached(name)) |child| return child;
        switch (self.lockTransitionsOrCached(name)) {
            .locked => {},
            .cached => |child| return child,
        }
        defer self.transition_lock.unlock();
        if (self.findTransitionCached(name)) |child| return child;

        return try self.createAndPublishChildLocked(name, slot, true, self.count, self.live_count - 1);
    }

    /// Coalesce the child `Shape`, its owned property name, and any required
    /// `TransitionList` structures (`Head` / `Node`s) into ONE contiguous arena
    /// allocation while `self.transition_lock` is held (#531 / #1259).
    /// Reduces shared `LockedArena` acquisitions per unique edge from 2–5 down
    /// to 1 and keeps shallow-shape OOM rollback allocation-atomic.
    fn createAndPublishChildLocked(
        self: *Shape,
        name: []const u8,
        slot: u32,
        deleted: bool,
        next_count: u32,
        next_live_count: u32,
    ) std.mem.Allocator.Error!*Shape {
        const arena = self.owner.arena;
        const slab_align = comptime std.mem.Alignment.fromByteUnits(
            @max(@alignOf(Shape), @max(@alignOf(TransitionList.Head), @max(@alignOf(TransitionList.Node), @alignOf(TransitionList.Link)))),
        );
        const node_align_bytes = comptime @max(@alignOf(TransitionList.Node), @alignOf(TransitionList.Link));

        if (self.transition_head.load(.monotonic)) |head| {
            // Once a shape exceeds dictionary-mode fanout cutoff, store the
            // child in a bounded direct-mapped overflow cache + recent_transitions
            // so repeated transitions for the same property converge without
            // unbounded skip-list or permanent-arena Shape growth (#165).
            if (self.transition_count.load(.monotonic) >= max_transition_fanout) {
                // Probe an 8-way linear window in the overflow cache so 2-key
                // (and up to 8-key) hash collisions never thrash and leak
                // permanent arena Shapes (#102).
                const base_idx = overflowSlotIndex(head, name);
                var insert_idx = base_idx;
                if (self.overflow_transitions.load(.monotonic)) |cache| {
                    var found_empty = false;
                    for (0..overflow_probe_ways) |way| {
                        const probe_idx = (base_idx + way) & (overflow_cache_slots - 1);
                        if (cache[probe_idx].load(.acquire)) |existing| {
                            if (existing.name != null and std.mem.eql(u8, existing.name.?, name)) {
                                self.recordRecentTransition(existing);
                                return existing;
                            }
                        } else if (!found_empty) {
                            insert_idx = probe_idx;
                            found_empty = true;
                        }
                    }
                }
                const name_off = @sizeOf(Shape);
                const total_bytes = std.math.add(usize, name_off, name.len) catch return error.OutOfMemory;
                const raw = try arena.alignedAlloc(u8, slab_align, total_bytes);
                const owned = raw[name_off .. name_off + name.len];
                @memcpy(owned, name);
                const next_lookup = try self.nextLookupCheckpoint(owned, slot, deleted);
                const child: *Shape = @ptrCast(@alignCast(raw.ptr));
                child.* = .{
                    .parent = self,
                    .name = owned,
                    .slot = slot,
                    .deleted = deleted,
                    .count = next_count,
                    .live_count = next_live_count,
                    .depth = self.depth + 1,
                    .lookup_root = next_lookup.root,
                    .lookup_root_depth = next_lookup.depth,
                    .owner = self.owner,
                };
                const cache = self.overflow_transitions.load(.monotonic) orelse blk: {
                    const allocated = try arena.create(OverflowCache);
                    allocated.* = @splat(.init(null));
                    self.overflow_transitions.store(allocated, .release);
                    break :blk allocated;
                };
                cache[insert_idx].store(child, .release);
                self.recordRecentTransition(child);
                return child;
            }
            // Steady-state fanout: [ Shape | Node + links | name ] in 1 allocation.
            const h = TransitionList.nodeHeight(head, name);
            const node_off = std.mem.alignForward(usize, @sizeOf(Shape), node_align_bytes);
            const name_off = std.math.add(usize, node_off, TransitionList.nodeByteSize(h)) catch return error.OutOfMemory;
            const total_bytes = std.math.add(usize, name_off, name.len) catch return error.OutOfMemory;
            const raw = try arena.alignedAlloc(u8, slab_align, total_bytes);
            const owned = raw[name_off .. name_off + name.len];
            @memcpy(owned, name);
            const next_lookup = try self.nextLookupCheckpoint(owned, slot, deleted);
            const child: *Shape = @ptrCast(@alignCast(raw.ptr));
            child.* = .{
                .parent = self,
                .name = owned,
                .slot = slot,
                .deleted = deleted,
                .count = next_count,
                .live_count = next_live_count,
                .depth = self.depth + 1,
                .lookup_root = next_lookup.root,
                .lookup_root_depth = next_lookup.depth,
                .owner = self.owner,
            };
            const node: *TransitionList.Node = @ptrCast(@alignCast(raw.ptr + node_off));
            TransitionList.insertPreallocated(head, node, h, owned, child);
            _ = self.transition_count.fetchAdd(1, .release);
            return child;
        }

        if (self.single_transition.load(.monotonic)) |first| {
            // Fanout-1 -> fanout-2 promotion: [ Shape | Head | Node(first) | Node(child) | name ] in 1 allocation.
            const seed = try self.owner.transition_keys.derive();
            const h1 = TransitionList.nodeHeightWithSeed(&seed, first.name.?);
            const h2 = TransitionList.nodeHeightWithSeed(&seed, name);
            const head_off = std.mem.alignForward(usize, @sizeOf(Shape), @alignOf(TransitionList.Head));
            const n1_off = std.mem.alignForward(usize, head_off + @sizeOf(TransitionList.Head), node_align_bytes);
            const n2_off = std.mem.alignForward(usize, n1_off + TransitionList.nodeByteSize(h1), node_align_bytes);
            const name_off = std.math.add(usize, n2_off, TransitionList.nodeByteSize(h2)) catch return error.OutOfMemory;
            const total_bytes = std.math.add(usize, name_off, name.len) catch return error.OutOfMemory;
            const raw = try arena.alignedAlloc(u8, slab_align, total_bytes);
            const owned = raw[name_off .. name_off + name.len];
            @memcpy(owned, name);
            const next_lookup = try self.nextLookupCheckpoint(owned, slot, deleted);
            const child: *Shape = @ptrCast(@alignCast(raw.ptr));
            child.* = .{
                .parent = self,
                .name = owned,
                .slot = slot,
                .deleted = deleted,
                .count = next_count,
                .live_count = next_live_count,
                .depth = self.depth + 1,
                .lookup_root = next_lookup.root,
                .lookup_root_depth = next_lookup.depth,
                .owner = self.owner,
            };
            const head: *TransitionList.Head = @ptrCast(@alignCast(raw.ptr + head_off));
            TransitionList.initHead(head, seed);
            const n1: *TransitionList.Node = @ptrCast(@alignCast(raw.ptr + n1_off));
            const n2: *TransitionList.Node = @ptrCast(@alignCast(raw.ptr + n2_off));
            TransitionList.insertPreallocated(head, n1, h1, first.name.?, first);
            TransitionList.insertPreallocated(head, n2, h2, owned, child);
            self.transition_head.store(head, .release);
            self.recent_transitions[1].store(first, .release);
            self.recent_transitions[0].store(child, .release);
            _ = self.transition_count.fetchAdd(1, .release);
            return child;
        }

        // Fanout-1 linear chain: [ Shape | name ] in 1 allocation.
        const name_off = @sizeOf(Shape);
        const total_bytes = std.math.add(usize, name_off, name.len) catch return error.OutOfMemory;
        const raw = try arena.alignedAlloc(u8, slab_align, total_bytes);
        const owned = raw[name_off .. name_off + name.len];
        @memcpy(owned, name);
        const next_lookup = try self.nextLookupCheckpoint(owned, slot, deleted);
        const child: *Shape = @ptrCast(@alignCast(raw.ptr));
        child.* = .{
            .parent = self,
            .name = owned,
            .slot = slot,
            .deleted = deleted,
            .count = next_count,
            .live_count = next_live_count,
            .depth = self.depth + 1,
            .lookup_root = next_lookup.root,
            .lookup_root_depth = next_lookup.depth,
            .owner = self.owner,
        };
        self.single_transition.store(child, .release);
        self.recent_transitions[0].store(child, .release);
        _ = self.transition_count.fetchAdd(1, .release);
        return child;
    }

    fn findTransitionCached(self: *Shape, name: []const u8) ?*Shape {
        const newest = self.recent_transitions[0].load(.acquire);
        if (newest) |child| if (std.mem.eql(u8, child.name.?, name)) return child;
        if (self.recent_transitions[1].load(.acquire)) |child| if (std.mem.eql(u8, child.name.?, name)) {
            // Avoid MRU-swapping slot 1 -> slot 0 on hit: two-way polymorphic
            // shapes stay read-only across cores without cache-line ping-pong.
            return child;
        };
        if (self.transition_head.load(.acquire)) |head| {
            // Keep read-only parallel lookups free of `.release` writes to
            // `recent_transitions` to avoid cross-core cache-line ping-pong (#102).
            if (TransitionList.get(head, name)) |child| return child;
            if (self.overflow_transitions.load(.acquire)) |cache| {
                const base_idx = overflowSlotIndex(head, name);
                for (0..overflow_probe_ways) |way| {
                    const probe_idx = (base_idx + way) & (overflow_cache_slots - 1);
                    if (cache[probe_idx].load(.acquire)) |child| {
                        if (child.name != null and std.mem.eql(u8, child.name.?, name)) return child;
                    }
                }
            }
            return null;
        }
        if (self.single_transition.load(.acquire)) |only| {
            if (std.mem.eql(u8, only.name.?, name)) return only;
        }
        return null;
    }

    fn publishTransition(self: *Shape, child: *Shape) std.mem.Allocator.Error!void {
        const arena = self.owner.arena;
        const existing = self.transition_head.load(.monotonic);
        if (existing) |head| {
            try TransitionList.put(arena, head, child.name.?, child);
            _ = self.transition_count.fetchAdd(1, .release);
            return;
        }
        if (self.single_transition.load(.monotonic)) |first| {
            // Second distinct outgoing edge: promote to the keyed skip list
            // containing both edges before publishing `transition_head`.
            const head = try TransitionList.createHead(arena, try self.owner.transition_keys.derive());
            try TransitionList.put(arena, head, first.name.?, first);
            try TransitionList.put(arena, head, child.name.?, child);
            self.transition_head.store(head, .release);
            self.recent_transitions[1].store(first, .release);
            self.recent_transitions[0].store(child, .release);
            _ = self.transition_count.fetchAdd(1, .release);
            return;
        }
        self.single_transition.store(child, .release);
        self.recent_transitions[0].store(child, .release);
        _ = self.transition_count.fetchAdd(1, .release);
    }

    pub fn transitionCount(self: *const Shape) usize {
        return @constCast(&self.transition_count).load(.acquire);
    }

    fn stateForOperation(shape: *const Shape) LookupState {
        return if (shape.deleted) .{ .deleted = shape.slot } else .{ .present = shape.slot };
    }

    const LookupCheckpoint = struct {
        root: ?*const LookupTree.Node,
        depth: u32,
    };

    fn nextLookupCheckpoint(
        self: *Shape,
        owned_name: []const u8,
        slot: u32,
        deleted: bool,
    ) std.mem.Allocator.Error!LookupCheckpoint {
        const child_depth = self.depth + 1;
        if (child_depth < lookup_index_threshold) return .{ .root = null, .depth = 0 };
        const stride = lookupStrideForDepth(child_depth);
        const pending = child_depth - self.lookup_root_depth;
        if ((child_depth % stride) != 0 and pending < max_lookup_stride) {
            return .{ .root = self.lookup_root, .depth = self.lookup_root_depth };
        }

        // Collect the newest operations since `self.lookup_root_depth`
        // (at most `max_lookup_stride`), deduplicate keeping the newest state
        // per key, sort by byte order, and batch-merge in one AVL pass.
        var entries: [max_lookup_stride]LookupTree.BatchEntry = undefined;
        var count: usize = 0;
        const next_state: LookupState = if (deleted) .{ .deleted = slot } else .{ .present = slot };
        entries[count] = .{ .key = owned_name, .value = next_state };
        count += 1;

        var cursor: ?*Shape = self;
        while (cursor) |operation| : (cursor = operation.parent) {
            if (operation.depth <= self.lookup_root_depth) break;
            const op_name = operation.name orelse break;
            // Newest-first walk: skip any older operation for a key we already captured.
            var dup = false;
            for (entries[0..count]) |existing| {
                if (std.mem.eql(u8, existing.key, op_name)) {
                    dup = true;
                    break;
                }
            }
            if (!dup) {
                entries[count] = .{ .key = op_name, .value = stateForOperation(operation) };
                count += 1;
            }
        }

        const batch = entries[0..count];
        std.mem.sortUnstable(LookupTree.BatchEntry, batch, {}, struct {
            fn lessThan(_: void, a: LookupTree.BatchEntry, b: LookupTree.BatchEntry) bool {
                return std.mem.order(u8, a.key, b.key) == .lt;
            }
        }.lessThan);

        const merged = try LookupTree.putSorted(self.owner.arena, self.lookup_root, batch);
        return .{ .root = merged, .depth = child_depth };
    }

    pub fn lookupComparisonCountForTesting(self: *const Shape, name: []const u8) usize {
        var comparisons: usize = 0;
        const stop_depth = self.lookup_root_depth;
        var cursor: ?*const Shape = self;
        while (cursor) |operation| : (cursor = operation.parent) {
            if (operation.depth <= stop_depth) break;
            if (operation.name) |candidate| {
                comparisons += 1;
                if (std.mem.eql(u8, candidate, name)) return comparisons;
            }
        }
        if (self.lookup_root) |root| return comparisons + LookupTree.getComparisonCount(root, name);
        return comparisons;
    }

    pub fn lookupIndexHeightForTesting(self: *const Shape) u8 {
        return if (self.lookup_root) |root| root.height else 0;
    }

    pub fn transitionComparisonCountForTesting(self: *const Shape, name: []const u8) usize {
        return TransitionList.getComparisonCount(self.transition_head.load(.acquire), name);
    }

    pub fn transitionIndexHeightForTesting(self: *const Shape) u8 {
        return if (self.transition_head.load(.acquire)) |head| head.height.load(.acquire) else 0;
    }

    fn lockTransitionsOrCached(self: *Shape, name: []const u8) TransitionLockResult {
        var spins: usize = 0;
        while (!self.transition_lock.tryLock()) : (spins += 1) {
            if (self.findTransitionCached(name)) |child| return .{ .cached = child };
            if ((spins & 0x3f) == 0x3f) {
                bumpShapeStat("transition_lock_yields");
                std.Thread.yield() catch {};
            } else {
                std.atomic.spinLoopHint();
            }
        }
        return .locked;
    }
};

test "shape transitions share structure and assign sequential slots" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try Shape.createRoot(a);

    const sa = try root.transition("a");
    const sab = try sa.transition("b");
    try std.testing.expectEqual(@as(?u32, 0), sab.lookup("a"));
    try std.testing.expectEqual(@as(?u32, 1), sab.lookup("b"));
    try std.testing.expectEqual(@as(?u32, null), sab.lookup("c"));

    // Building {a,b} again converges on the very same shapes (monomorphism).
    const sa2 = try root.transition("a");
    const sab2 = try sa2.transition("b");
    try std.testing.expectEqual(sab, sab2);
}

test "data write plans distinguish cached additions and deletions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const root = try Shape.createRoot(arena.allocator());
    const a = try root.transition("a");
    const ab = try a.transition("b");

    switch (try root.planDataWrite("a")) {
        .transition => |transition| {
            try std.testing.expectEqual(a, transition.shape);
            try std.testing.expectEqual(@as(u32, 0), transition.slot);
        },
        .present => return error.TestUnexpectedResult,
    }

    const without_a = (try ab.deleteTransition("a")).?;
    switch (try ab.planDataWrite("a")) {
        .present => |slot| try std.testing.expectEqual(@as(u32, 0), slot),
        .transition => return error.TestUnexpectedResult,
    }
    switch (try without_a.planDataWrite("a")) {
        .transition => |transition| {
            try std.testing.expectEqual(ab, transition.shape);
            try std.testing.expectEqual(@as(u32, 0), transition.slot);
        },
        .present => return error.TestUnexpectedResult,
    }
}

test "transition map keys are deterministic and domain separated for a fixed realm seed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const seed = [_]u8{ 0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff };

    const first_root = try Shape.createRootWithSeed(arena.allocator(), seed);
    const first_zero = try first_root.owner.transition_keys.derive();
    const first_one = try first_root.owner.transition_keys.derive();
    try std.testing.expect(!std.mem.eql(u8, &first_zero, &first_one));

    const second_root = try Shape.createRootWithSeed(arena.allocator(), seed);
    try std.testing.expectEqualSlices(u8, &first_zero, &(try second_root.owner.transition_keys.derive()));
    try std.testing.expectEqualSlices(u8, &first_one, &(try second_root.owner.transition_keys.derive()));
}

test "transition map domains remain unique under concurrent allocation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const seed: [TransitionKeySource.SipHash.key_length]u8 = @splat(0x5a);
    const root = try Shape.createRootWithSeed(arena.allocator(), seed);

    const Worker = struct {
        fn run(source: *TransitionKeySource, out: *[TransitionKeySource.SipHash.key_length]u8) void {
            out.* = source.derive() catch @panic("transition key derivation failed");
        }
    };
    var keys: [16][TransitionKeySource.SipHash.key_length]u8 = undefined;
    var threads: [keys.len]std.Thread = undefined;
    for (&threads, &keys) |*thread, *key|
        thread.* = try std.Thread.spawn(.{}, Worker.run, .{ &root.owner.transition_keys, key });
    for (threads) |thread| thread.join();

    for (keys, 0..) |key, index| {
        for (keys[index + 1 ..]) |other|
            try std.testing.expect(!std.mem.eql(u8, &key, &other));
    }
    try std.testing.expectEqual(@as(u64, keys.len), root.owner.transition_keys.next_domain.load(.monotonic));
}

test "shape deletion transitions preserve slots and undo immediate re-adds" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const root = try Shape.createRoot(arena.allocator());
    const a = try root.transition("a");
    const ab = try a.transition("b");
    const abc = try ab.transition("c");

    const without_b = (try abc.deleteTransition("b")).?;
    try std.testing.expectEqual(@as(?u32, null), without_b.lookup("b"));
    try std.testing.expectEqual(@as(?u32, 0), without_b.lookup("a"));
    try std.testing.expectEqual(@as(?u32, 2), without_b.lookup("c"));
    try std.testing.expectEqual(@as(u32, 3), without_b.count);
    try std.testing.expectEqual(@as(u32, 2), without_b.live_count);
    try std.testing.expectEqual(without_b, (try abc.deleteTransition("b")).?);

    const restored = try without_b.transition("b");
    try std.testing.expectEqual(abc, restored);
    try std.testing.expectEqual(@as(?u32, 1), restored.lookup("b"));

    // The newest add can be removed by returning directly to its parent; its
    // physical tail slot no longer belongs to the resulting shape.
    const without_c = (try abc.deleteTransition("c")).?;
    try std.testing.expectEqual(ab, without_c);
    try std.testing.expectEqual(@as(u32, 2), without_c.count);
    try std.testing.expectEqual(@as(u32, 2), without_c.live_count);
}

test "classified shallow lookup preserves newest deletion state and bounds depth" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const root = try Shape.createRoot(arena.allocator());
    const a = try root.transition("alpha");
    const ab = try a.transition("beta");
    const abc = try ab.transition("gamma");
    const without_b = (try abc.deleteTransition("beta")).?;
    const classify = struct {
        fn field(name: []const u8) ?usize {
            if (std.mem.eql(u8, name, "alpha")) return 0;
            if (std.mem.eql(u8, name, "beta")) return 1;
            if (std.mem.eql(u8, name, "gamma")) return 2;
            return null;
        }
    }.field;

    var states: [3]Shape.LookupState = undefined;
    try std.testing.expect(without_b.classifiedLookupStatesShallow(3, classify, &states));
    try std.testing.expectEqual(@as(Shape.LookupState, .{ .present = 0 }), states[0]);
    try std.testing.expectEqual(@as(Shape.LookupState, .{ .deleted = 1 }), states[1]);
    try std.testing.expectEqual(@as(Shape.LookupState, .{ .present = 2 }), states[2]);

    const restored = try without_b.transition("beta");
    try std.testing.expect(restored.classifiedLookupStatesShallow(3, classify, &states));
    try std.testing.expectEqual(@as(Shape.LookupState, .{ .present = 1 }), states[1]);

    var deep = restored;
    var key_storage: [32]u8 = undefined;
    for (0..Shape.lookup_index_threshold) |index| {
        const key = try std.fmt.bufPrint(&key_storage, "extra-{d}", .{index});
        deep = try deep.transition(key);
    }
    try std.testing.expect(!deep.classifiedLookupStatesShallow(3, classify, &states));
}

test "shape deletion transitions converge under concurrent same-name removal" {
    const root = try Shape.createRoot(std.heap.page_allocator);
    const a = try root.transition("a");
    const ab = try a.transition("b");
    const abc = try ab.transition("c");

    const Worker = struct {
        fn run(shape: *Shape, out: **Shape) void {
            out.* = (shape.deleteTransition("b") catch @panic("shape delete transition failed")) orelse @panic("missing property");
        }
    };
    var children: [8]*Shape = undefined;
    var threads: [children.len]std.Thread = undefined;
    for (&threads, &children) |*thread, *child| thread.* = try std.Thread.spawn(.{}, Worker.run, .{ abc, child });
    for (threads) |thread| thread.join();
    for (children[1..]) |child| try std.testing.expectEqual(children[0], child);
}

test "shape transition stats reset and snapshot" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try Shape.createRoot(a);

    disableShapeStats();
    _ = try root.transition("off");
    try std.testing.expectEqual(@as(u64, 0), shapeStats().transition_requests);

    resetShapeStats();
    const one = try root.transition("a");
    const two = try root.transition("a");
    try std.testing.expectEqual(one, two);

    const stats = shapeStats();
    try std.testing.expectEqual(@as(u64, 2), stats.transition_requests);
    try std.testing.expectEqual(@as(u64, 1), stats.transition_hits);
    try std.testing.expectEqual(@as(u64, 1), stats.transition_misses);

    resetShapeStats();
    try std.testing.expectEqual(@as(u64, 0), shapeStats().transition_requests);
    try std.testing.expectEqual(@as(u64, 0), shapeStats().transition_hits);
    try std.testing.expectEqual(@as(u64, 0), shapeStats().transition_misses);
    try std.testing.expectEqual(@as(u64, 0), shapeStats().transition_lock_yields);
    disableShapeStats();
}

test "shape transition lock wait observes published cache" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try Shape.createRoot(a);

    const owned = try a.dupe(u8, "shared");
    const child = try a.create(Shape);
    child.* = .{
        .parent = root,
        .name = owned,
        .slot = 0,
        .deleted = false,
        .count = 1,
        .live_count = 1,
        .depth = 1,
        .owner = root.owner,
    };
    try root.publishTransition(child);

    try std.testing.expect(root.transition_lock.tryLock());
    defer root.transition_lock.unlock();

    switch (root.lockTransitionsOrCached("shared")) {
        .cached => |got| try std.testing.expectEqual(child, got),
        .locked => return error.ExpectedCachedTransition,
    }
}

test "shape transitions converge under concurrent same-name insertion" {
    const root = try Shape.createRoot(std.heap.page_allocator);

    const Worker = struct {
        fn run(shape: *Shape, out: **Shape) void {
            out.* = shape.transition("shared") catch @panic("shape transition failed");
        }
    };

    var children: [8]*Shape = undefined;
    var threads: [children.len]std.Thread = undefined;
    for (&threads, &children) |*t, *child| {
        t.* = try std.Thread.spawn(.{}, Worker.run, .{ root, child });
    }
    for (threads) |t| t.join();

    for (children[1..]) |child| try std.testing.expectEqual(children[0], child);
    try std.testing.expectEqual(@as(usize, 1), root.transitionCount());
    try std.testing.expectEqual(@as(?u32, 0), children[0].lookup("shared"));
}

test "persistent exact string tree balances single and double rotations" {
    const Tree = PersistentStringTree(u32);
    const orders = [_][5][]const u8{
        .{ "a", "b", "c", "d", "e" },
        .{ "e", "d", "c", "b", "a" },
        .{ "c", "a", "b", "e", "d" },
        .{ "c", "e", "d", "a", "b" },
    };
    for (orders) |order| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var root: ?*const Tree.Node = null;
        for (order, 0..) |key, index| root = try Tree.put(arena.allocator(), root, key, @intCast(index));
        try std.testing.expect(root.?.height <= 3);
        for (order, 0..) |key, index| try std.testing.expectEqual(@as(?u32, @intCast(index)), Tree.get(root, key));
        try std.testing.expectEqual(@as(?u32, null), Tree.get(root, "missing"));
    }
}

test "deep shape lookup is exact and logarithmically bounded without hashing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const root = try Shape.createRoot(arena.allocator());
    var shape = root;

    var key_storage: [32]u8 = undefined;
    for (0..4096) |index| {
        const key = std.fmt.bufPrint(&key_storage, "property-{d:0>4}", .{index}) catch unreachable;
        shape = try shape.transition(key);
    }

    const height = shape.lookupIndexHeightForTesting();
    try std.testing.expect(height > 0);
    try std.testing.expect(height <= 16);
    for (0..4096) |index| {
        const key = std.fmt.bufPrint(&key_storage, "property-{d:0>4}", .{index}) catch unreachable;
        try std.testing.expectEqual(@as(?u32, @intCast(index)), shape.lookup(key));
        try std.testing.expect(shape.lookupComparisonCountForTesting(key) <= height);
    }
    try std.testing.expectEqual(@as(?u32, null), shape.lookup("property-missing"));
    try std.testing.expect(shape.lookupComparisonCountForTesting("property-missing") <= height);

    const without_middle = (try shape.deleteTransition("property-2048")).?;
    try std.testing.expectEqual(@as(?u32, null), without_middle.lookup("property-2048"));
    try std.testing.expectEqual(@as(?u32, 4095), without_middle.lookup("property-4095"));
    const restored = try without_middle.transition("property-2048");
    try std.testing.expectEqual(shape, restored);
    try std.testing.expectEqual(@as(?u32, 2048), restored.lookup("property-2048"));
}

test "shape transition fanout is exact and keyed-logarithmic" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const root = try Shape.createRoot(arena.allocator());
    var children: [2048]*Shape = undefined;
    var key_storage: [32]u8 = undefined;

    for (&children, 0..) |*child, index| {
        const key = std.fmt.bufPrint(&key_storage, "fanout-{d:0>4}", .{index}) catch unreachable;
        child.* = try root.transition(key);
    }
    try std.testing.expectEqual(children.len, root.transitionCount());
    const height = root.transitionIndexHeightForTesting();
    try std.testing.expect(height > 0);
    try std.testing.expect(height <= 24);

    for (children, 0..) |expected, index| {
        const key = std.fmt.bufPrint(&key_storage, "fanout-{d:0>4}", .{index}) catch unreachable;
        try std.testing.expectEqual(expected, try root.transition(key));
        try std.testing.expect(root.transitionComparisonCountForTesting(key) <= 128);
    }
    try std.testing.expect(root.transitionComparisonCountForTesting("fanout-missing") <= 128);
}

fn exerciseDeepShapeAllocationFailures(backing: std.mem.Allocator) !void {
    var arena = std.heap.ArenaAllocator.init(backing);
    defer arena.deinit();
    const root = try Shape.createRoot(arena.allocator());
    var shape = root;
    var key_storage: [32]u8 = undefined;

    for (0..96) |index| {
        const key = std.fmt.bufPrint(&key_storage, "oom-{d:0>3}", .{index}) catch unreachable;
        const before_transitions = shape.transitionCount();
        shape = shape.transition(key) catch |err| {
            // A failed index insertion cannot publish either the child edge or a
            // lookup result backed by the caller's borrowed key.
            try std.testing.expectEqual(before_transitions, shape.transitionCount());
            try std.testing.expectEqual(@as(?u32, null), shape.lookup(key));
            return err;
        };
    }
    for (0..96) |index| {
        const key = std.fmt.bufPrint(&key_storage, "oom-{d:0>3}", .{index}) catch unreachable;
        try std.testing.expectEqual(@as(?u32, @intCast(index)), shape.lookup(key));
    }
}

test "deep shape indexes roll back every allocation failure" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        exerciseDeepShapeAllocationFailures,
        .{},
    );
}

test "fan-out-1 linear shape chains avoid TransitionList.Head allocation until second edge" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const root = try Shape.createRoot(arena.allocator());
    var shape = root;
    const keys = [_][]const u8{ "a", "b", "c", "d", "e", "f" };
    for (keys) |k| {
        const next = try shape.transition(k);
        try std.testing.expectEqual(@as(usize, 1), shape.transitionCount());
        try std.testing.expect(shape.transition_head.load(.acquire) == null);
        try std.testing.expectEqual(next, try shape.transition(k));
        shape = next;
    }
    // Adding a second distinct key on root promotes cleanly and preserves both edges.
    const a_child = try root.transition("a");
    const z_child = try root.transition("z");
    try std.testing.expect(root.transition_head.load(.acquire) != null);
    try std.testing.expectEqual(@as(usize, 2), root.transitionCount());
    try std.testing.expectEqual(a_child, try root.transition("a"));
    try std.testing.expectEqual(z_child, try root.transition("z"));
}

test "shape transitions coalesce into a single arena allocation per unique edge across linear, promotion, and steady-state fanout (#531 / #1259)" {
    const CountingAllocator = struct {
        child: std.mem.Allocator,
        alloc_calls: usize = 0,

        fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.alloc_calls += 1;
            return self.child.rawAlloc(len, alignment, ret_addr);
        }
        fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.child.rawResize(memory, alignment, new_len, ret_addr);
        }
        fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.child.rawRemap(memory, alignment, new_len, ret_addr);
        }
        fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.child.rawFree(memory, alignment, ret_addr);
        }
        const vtable: std.mem.Allocator.VTable = .{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };
        fn allocator(self: *@This()) std.mem.Allocator {
            return .{ .ptr = self, .vtable = &vtable };
        }
    };

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var counter = CountingAllocator{ .child = arena.allocator() };
    const root = try Shape.createRoot(counter.allocator());

    // 1. Linear fanout-1 edge: exactly 1 allocation!
    counter.alloc_calls = 0;
    const s0 = try root.transition("edge_0");
    try std.testing.expectEqual(@as(usize, 1), counter.alloc_calls);

    // 2. Fanout-1 -> fanout-2 promotion (Shape + Head + 2 SkipList nodes + name): exactly 1 allocation!
    counter.alloc_calls = 0;
    const s1 = try root.transition("edge_1");
    try std.testing.expectEqual(@as(usize, 1), counter.alloc_calls);
    try std.testing.expect(root.transition_head.load(.acquire) != null);

    // 3. Steady-state fanout edges (Shape + SkipList node + name): exactly 1 allocation each!
    var key_buf: [32]u8 = undefined;
    for (2..32) |i| {
        const k = try std.fmt.bufPrint(&key_buf, "edge_{d}", .{i});
        counter.alloc_calls = 0;
        const child = try root.transition(k);
        try std.testing.expectEqual(@as(usize, 1), counter.alloc_calls);
        try std.testing.expectEqual(@as(?u32, 0), child.lookup(k));
    }
    try std.testing.expectEqual(s0, try root.transition("edge_0"));
    try std.testing.expectEqual(s1, try root.transition("edge_1"));
}

test "shape 8-lane partitioned and contended fanout with striped stats is TSan-clean (#531 / #1259)" {
    const LockedArena = struct {
        lock: std.atomic.Mutex = .unlocked,
        inner: std.heap.ArenaAllocator,

        fn acquire(self: *@This()) void {
            var spins: u32 = 0;
            while (!self.lock.tryLock()) : (spins +|= 1) {
                std.atomic.spinLoopHint();
                if ((spins & 0x3f) == 0x3f) std.Thread.yield() catch {};
            }
        }
        fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.acquire();
            defer self.lock.unlock();
            return self.inner.allocator().rawAlloc(len, alignment, ret_addr);
        }
        fn resize(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) bool {
            return false;
        }
        fn remap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
            return null;
        }
        fn free(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize) void {}
        const vtable: std.mem.Allocator.VTable = .{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };
        fn allocator(self: *@This()) std.mem.Allocator {
            return .{ .ptr = self, .vtable = &vtable };
        }
    };

    var locked = LockedArena{ .inner = std.heap.ArenaAllocator.init(std.testing.allocator) };
    defer locked.inner.deinit();
    const root = try Shape.createRoot(locked.allocator());

    // Prepare 8 independent lane parent shapes + 1 contended shared parent.
    var lane_bases: [8]*Shape = undefined;
    var name_buf: [32]u8 = undefined;
    for (0..8) |i| {
        const k = try std.fmt.bufPrint(&name_buf, "lane_base_{d}", .{i});
        lane_bases[i] = try root.transition(k);
    }
    const contended = try root.transition("contended_parent");

    resetShapeStats();
    defer disableShapeStats();

    const Worker = struct {
        fn run(base: *Shape, shared_parent: *Shape, tid: usize) void {
            var buf: [32]u8 = undefined;
            for (0..64) |i| {
                const uk = std.fmt.bufPrint(&buf, "u_{d}_{d}", .{ tid, i }) catch unreachable;
                const child = base.transition(uk) catch @panic("partitioned transition OOM");
                const back = (child.deleteTransition(uk) catch @panic("delete OOM")).?;
                if (back != base) @panic("undo mismatch");

                const sk = std.fmt.bufPrint(&buf, "shared_{d}", .{i}) catch unreachable;
                _ = shared_parent.transition(sk) catch @panic("contended transition OOM");
            }
        }
    };

    var threads: [8]std.Thread = undefined;
    for (0..8) |i| {
        threads[i] = try std.Thread.spawn(.{}, Worker.run, .{ lane_bases[i], contended, i });
    }
    for (threads) |t| t.join();

    // Every partitioned parent has exactly 64 unique edges; contended parent converged to exactly 64 edges!
    for (lane_bases) |b| try std.testing.expectEqual(@as(usize, 64), b.transitionCount());
    try std.testing.expectEqual(@as(usize, 64), contended.transitionCount());
    const st = shapeStats();
    try std.testing.expectEqual(@as(u64, 8 * 64 * 2), st.transition_requests);
    try std.testing.expectEqual(@as(u64, 8 * 64 + 64), st.transition_misses);
}
