//! Effect-aware load/store forwarding, redundant guard elimination, and
//! dead-store analysis over `optimizer.Plan` (#469 / #468 / #471 / #472 / #1250).
//!
//! Operates directly on verified `optimizer.Plan` SSA graphs with an explicit
//! effect lattice (`none`, `read_heap`, `write_prop`, `write_element`,
//! `barrier`) and `escape_analysis` must-not-alias proofs:
//! - Load-to-load forwarding: eliminates duplicate `get_prop` and `get_index`
//!   reads of the same `(receiver, key)` when no intervening barrier or
//!   may-aliasing store occurs.
//! - Store-to-load forwarding: forwards `init_prop` / `set_prop` -> `get_prop`
//!   and `set_index` -> `get_index` directly to the stored SSA `ValueId`.
//! - Redundant guard elimination: tracks active dominating `shape_no_getter`
//!   and `packed_elements` guards along RPO + predecessor intersection +
//!   loop-body kill filtering.
//! - Same-block overwritten dead-store detection (preserving RHS effects).
//! - Explicit `MemoryModelMode` (`single_threaded` vs
//!   `shared_nogil_conservative`) so shared-realm no-GIL execution never
//!   elides observable cross-thread loads on escaping receivers.
//! - Independent soundness verifier (`LoadStorePlan.verify`).

const std = @import("std");
const bc = @import("../bytecode.zig");
const optimizer = @import("optimizer.zig");
const escape_analysis = @import("escape_analysis.zig");

const RuntimeValue = @import("../value.zig").Value;

pub const MemoryModelMode = enum(u8) {
    /// Ordinary single-threaded / thread-confined execution: heap reads on
    /// guarded receivers may forward across non-barrier regions.
    single_threaded,
    /// Shared-realm no-GIL conservative mode: another JS thread may mutate any
    /// escaping/shared object concurrently, so only thread-private non-escaping
    /// fresh allocations may forward loads or elide guards.
    shared_nogil_conservative,
};

pub const GuardKind = enum(u8) {
    shape_no_getter,
    packed_elements,
    /// Own data property is proven writable (not frozen/read-only) so `set_prop`
    /// actually stores the forwarded value (#167).
    writable_own_data_prop,
    /// Receiver is a plain JS Array (not a TypedArray that coerces/truncates
    /// stored elements) with packed elements (#168).
    packed_plain_array_elements,
};

pub const ForwardKind = enum(u8) {
    load_to_load_prop,
    store_to_load_prop,
    load_to_load_index,
    store_to_load_index,
};

pub const ForwardedLoad = struct {
    load_id: optimizer.ValueId,
    load_block: u32,
    load_origin: u32,
    producer_id: optimizer.ValueId,
    forwarded_value: optimizer.ValueId,
    receiver_id: optimizer.ValueId,
    kind: ForwardKind,
    requires_guard: GuardKind,
};

pub const EliminatedGuard = struct {
    node_id: optimizer.ValueId,
    block: u32,
    origin: u32,
    receiver_id: optimizer.ValueId,
    guard: GuardKind,
    dominated_by_node: optimizer.ValueId,
};

pub const DeadStore = struct {
    dead_store_id: optimizer.ValueId,
    overwritten_by_id: optimizer.ValueId,
    block: u32,
    receiver_id: optimizer.ValueId,
    prop_name_index: u32,
    requires_guard: GuardKind = .writable_own_data_prop,
};

pub const Stats = struct {
    prop_loads_inspected: u32 = 0,
    index_loads_inspected: u32 = 0,
    prop_load_to_load_forwarded: u32 = 0,
    prop_store_to_load_forwarded: u32 = 0,
    index_load_to_load_forwarded: u32 = 0,
    index_store_to_load_forwarded: u32 = 0,
    guards_eliminated: u32 = 0,
    dead_stores_found: u32 = 0,
    barriers_encountered: u32 = 0,
};

pub const VerifyError = error{
    InvalidNodeId,
    InvalidForwardKind,
    ProducerDoesNotDominateLoad,
    InterveningBarrierOrKill,
    SharedNoGilViolation,
    InvalidDeadStore,
    InvalidGuardElimination,
};

pub const LoadStorePlan = struct {
    allocator: std.mem.Allocator,
    mode: MemoryModelMode,
    forwarded_loads: []ForwardedLoad,
    eliminated_guards: []EliminatedGuard,
    dead_stores: []DeadStore,
    stats: Stats,

    pub fn deinit(self: *LoadStorePlan) void {
        self.allocator.free(self.forwarded_loads);
        self.allocator.free(self.eliminated_guards);
        self.allocator.free(self.dead_stores);
        self.* = undefined;
    }

    pub fn totalForwarded(self: *const LoadStorePlan) u32 {
        return self.stats.prop_load_to_load_forwarded +
            self.stats.prop_store_to_load_forwarded +
            self.stats.index_load_to_load_forwarded +
            self.stats.index_store_to_load_forwarded;
    }

    /// Independent soundness verifier checking dominance, absence of
    /// same-block intervening barriers/kills, dead-store ordering, and
    /// `shared_nogil_conservative` isolation.
    pub fn verify(
        self: *const LoadStorePlan,
        plan: *const optimizer.Plan,
        chunk: *const bc.Chunk,
        allocator: std.mem.Allocator,
    ) (VerifyError || std.mem.Allocator.Error)!void {
        const graph = &plan.graph;
        const nodes = graph.nodes;
        const n_nodes = nodes.len;
        const n_blocks = plan.blocks.len;
        if (n_blocks == 0) return;

        var esc = try escape_analysis.analyze(plan, allocator);
        defer esc.deinit();

        const idom = try computeIdoms(plan, allocator);
        defer allocator.free(idom);

        for (self.forwarded_loads) |fl| {
            if (fl.load_id >= n_nodes or fl.producer_id >= n_nodes or
                fl.forwarded_value >= n_nodes or fl.receiver_id >= n_nodes)
                return error.InvalidNodeId;

            const load_node = nodes[fl.load_id];
            const prod_node = nodes[fl.producer_id];

            // Validate kind consistency.
            switch (fl.kind) {
                .load_to_load_prop => {
                    if (load_node.kind != .get_prop or prod_node.kind != .get_prop) return error.InvalidForwardKind;
                    if (fl.forwarded_value != fl.producer_id) return error.InvalidForwardKind;
                },
                .store_to_load_prop => {
                    if (load_node.kind != .get_prop) return error.InvalidForwardKind;
                    if (prod_node.kind != .set_prop and prod_node.kind != .init_prop) return error.InvalidForwardKind;
                    if (fl.forwarded_value != prod_node.rhs) return error.InvalidForwardKind;
                },
                .load_to_load_index => {
                    if (load_node.kind != .get_index or prod_node.kind != .get_index) return error.InvalidForwardKind;
                    if (fl.forwarded_value != fl.producer_id) return error.InvalidForwardKind;
                },
                .store_to_load_index => {
                    if (load_node.kind != .get_index or prod_node.kind != .set_index) return error.InvalidForwardKind;
                    if (fl.forwarded_value != prod_node.third) return error.InvalidForwardKind;
                },
            }

            // Shared no-GIL mode may ONLY forward thread-private non-escaping fresh allocations.
            if (self.mode == .shared_nogil_conservative) {
                const orig = escape_analysis.originAlloc(nodes, fl.receiver_id) orelse return error.SharedNoGilViolation;
                if (esc.states[orig] == .global_escape) return error.SharedNoGilViolation;
            }

            // Producer must strictly dominate the load.
            if (prod_node.block == load_node.block) {
                if (fl.producer_id >= fl.load_id) return error.ProducerDoesNotDominateLoad;
                // Independently verify no intervening barrier or aliasing kill between producer and load in the same block!
                var id: usize = fl.producer_id + 1;
                while (id < fl.load_id) : (id += 1) {
                    const mid = nodes[id];
                    if (mid.block != load_node.block) continue;
                    const eff = classifyEffect(mid, chunk);
                    switch (eff) {
                        .none, .read_heap => {},
                        .barrier => return error.InterveningBarrierOrKill,
                        .write_prop => |wp| {
                            if (fl.kind == .load_to_load_prop or fl.kind == .store_to_load_prop) {
                                if (wp.prop_idx == @as(u32, @truncate(load_node.immediate)) and
                                    mayAlias(nodes, &esc, wp.receiver, fl.receiver_id))
                                {
                                    return error.InterveningBarrierOrKill;
                                }
                            } else if (isLengthProp(chunk, wp.prop_idx) and
                                mayAlias(nodes, &esc, wp.receiver, fl.receiver_id))
                            {
                                return error.InterveningBarrierOrKill;
                            }
                        },
                        .write_element => |we| {
                            if (fl.kind == .load_to_load_index or fl.kind == .store_to_load_index) {
                                if (mayAlias(nodes, &esc, we.receiver, fl.receiver_id) and
                                    mayAliasIndex(nodes, we.index_id, load_node.rhs))
                                {
                                    return error.InterveningBarrierOrKill;
                                }
                            } else if (mayAlias(nodes, &esc, we.receiver, fl.receiver_id) and
                                ((we.changes_length and isLengthProp(chunk, @truncate(load_node.immediate))) or
                                    (we.index_id != optimizer.ValueNode.none and constIntIndex(nodes, we.index_id) == null)))
                            {
                                return error.InterveningBarrierOrKill;
                            }
                        },
                    }
                }
            } else {
                if (!dominates(idom, prod_node.block, load_node.block)) {
                    return error.ProducerDoesNotDominateLoad;
                }
                // Cross-block soundness check: verify no intervening barrier or
                // aliasing write exists on any CFG path from `prod_node.block`
                // to `load_node.block`.
                const fwd = try self.allocator.alloc(bool, n_blocks);
                defer self.allocator.free(fwd);
                @memset(fwd, false);
                const bwd = try self.allocator.alloc(bool, n_blocks);
                defer self.allocator.free(bwd);
                @memset(bwd, false);
                var wl: std.ArrayListUnmanaged(u32) = .empty;
                defer wl.deinit(self.allocator);

                fwd[prod_node.block] = true;
                try wl.append(self.allocator, prod_node.block);
                while (wl.pop()) |cb| {
                    if (cb == load_node.block) continue;
                    const blk = plan.blocks[cb];
                    for (blk.successors[0..blk.successor_count]) |s| {
                        if (s < n_blocks and !fwd[s]) {
                            fwd[s] = true;
                            try wl.append(self.allocator, s);
                        }
                    }
                    for (graph.exceptional_targets) |et| {
                        if (et.block == cb and et.target < n_blocks and !fwd[et.target]) {
                            fwd[et.target] = true;
                            try wl.append(self.allocator, et.target);
                        }
                    }
                }

                bwd[load_node.block] = true;
                try wl.append(self.allocator, load_node.block);
                while (wl.pop()) |cb| {
                    if (cb == prod_node.block) continue;
                    for (plan.blocks, 0..) |pb, pbi| {
                        if (bwd[pbi]) continue;
                        var reaches = false;
                        for (pb.successors[0..pb.successor_count]) |s| {
                            if (s == cb) {
                                reaches = true;
                                break;
                            }
                        }
                        if (!reaches) {
                            for (graph.exceptional_targets) |et| {
                                if (et.block == pbi and et.target == cb) {
                                    reaches = true;
                                    break;
                                }
                            }
                        }
                        if (reaches) {
                            bwd[pbi] = true;
                            try wl.append(self.allocator, @intCast(pbi));
                        }
                    }
                }

                for (nodes, 0..) |mid, mid_idx| {
                    if (mid.block >= n_blocks) continue;
                    const on_path = if (mid.block == prod_node.block)
                        mid_idx > fl.producer_id
                    else if (mid.block == load_node.block)
                        mid_idx < fl.load_id
                    else
                        fwd[mid.block] and bwd[mid.block];
                    if (!on_path) continue;
                    const eff = classifyEffect(mid, chunk);
                    switch (eff) {
                        .none => {},
                        .read_heap => {
                            if (mid.kind == .get_index and constIntIndex(nodes, mid.rhs) == null) {
                                return error.InterveningBarrierOrKill;
                            }
                        },
                        .barrier => return error.InterveningBarrierOrKill,
                        .write_prop => |wp| {
                            if (fl.kind == .load_to_load_prop or fl.kind == .store_to_load_prop) {
                                if (wp.prop_idx == @as(u32, @truncate(load_node.immediate)) and
                                    mayAlias(nodes, &esc, wp.receiver, fl.receiver_id))
                                {
                                    return error.InterveningBarrierOrKill;
                                }
                            } else if (isLengthProp(chunk, wp.prop_idx) and
                                mayAlias(nodes, &esc, wp.receiver, fl.receiver_id))
                            {
                                return error.InterveningBarrierOrKill;
                            }
                        },
                        .write_element => |we| {
                            if (fl.kind == .load_to_load_index or fl.kind == .store_to_load_index) {
                                if (mayAlias(nodes, &esc, we.receiver, fl.receiver_id) and
                                    mayAliasIndex(nodes, we.index_id, load_node.rhs))
                                {
                                    return error.InterveningBarrierOrKill;
                                }
                            } else if (mayAlias(nodes, &esc, we.receiver, fl.receiver_id) and
                                ((we.changes_length and isLengthProp(chunk, @truncate(load_node.immediate))) or
                                    (we.index_id != optimizer.ValueNode.none and constIntIndex(nodes, we.index_id) == null)))
                            {
                                return error.InterveningBarrierOrKill;
                            }
                        },
                    }
                }
            }
        }

        for (self.eliminated_guards) |eg| {
            if (eg.node_id >= n_nodes or eg.dominated_by_node >= n_nodes or eg.receiver_id >= n_nodes)
                return error.InvalidGuardElimination;
            const n = nodes[eg.node_id];
            const d = nodes[eg.dominated_by_node];
            if (d.block == n.block) {
                if (eg.dominated_by_node >= eg.node_id) return error.InvalidGuardElimination;
            } else if (!dominates(idom, d.block, n.block)) {
                return error.InvalidGuardElimination;
            }
            if (self.mode == .shared_nogil_conservative) {
                const orig = escape_analysis.originAlloc(nodes, eg.receiver_id) orelse return error.SharedNoGilViolation;
                if (esc.states[orig] == .global_escape) return error.SharedNoGilViolation;
            }
        }

        for (self.dead_stores) |ds| {
            if (ds.dead_store_id >= n_nodes or ds.overwritten_by_id >= n_nodes) return error.InvalidDeadStore;
            if (ds.dead_store_id >= ds.overwritten_by_id) return error.InvalidDeadStore;
            const s1 = nodes[ds.dead_store_id];
            const s2 = nodes[ds.overwritten_by_id];
            if (s1.block != s2.block or s1.kind != .set_prop or s2.kind != .set_prop) return error.InvalidDeadStore;
            if (s1.immediate != s2.immediate) return error.InvalidDeadStore;
            if (isLengthProp(chunk, @truncate(s1.immediate))) return error.InvalidDeadStore;
            if (ds.requires_guard != .writable_own_data_prop) return error.InvalidDeadStore;
            if (self.mode == .shared_nogil_conservative) {
                const orig = escape_analysis.originAlloc(nodes, ds.receiver_id) orelse return error.SharedNoGilViolation;
                if (esc.states[orig] == .global_escape) return error.SharedNoGilViolation;
            }
            // Verify no intervening barrier, heap read, or aliasing write occurs
            // between `ds.dead_store_id` and `ds.overwritten_by_id`.
            for (ds.dead_store_id + 1..ds.overwritten_by_id) |mid_idx| {
                const mid = nodes[mid_idx];
                if (mid.block != s1.block) continue;
                switch (classifyEffect(mid, chunk)) {
                    .none => {},
                    .barrier, .read_heap => return error.InvalidDeadStore,
                    .write_prop => |wp| {
                        if (wp.prop_idx == @as(u32, @truncate(s1.immediate)) and
                            mayAlias(nodes, &esc, wp.receiver, ds.receiver_id))
                        {
                            return error.InvalidDeadStore;
                        }
                    },
                    .write_element => |we| {
                        if (we.index_id != optimizer.ValueNode.none and constIntIndex(nodes, we.index_id) == null)
                            return error.InvalidDeadStore;
                    },
                }
            }
        }
    }
};

const Effect = union(enum) {
    none,
    read_heap,
    write_prop: struct { receiver: optimizer.ValueId, prop_idx: u32 },
    write_element: struct { receiver: optimizer.ValueId, index_id: optimizer.ValueId, changes_length: bool },
    barrier,
};

fn propName(chunk: *const bc.Chunk, idx: u32) ?[]const u8 {
    if (idx >= chunk.names.items.len) return null;
    return chunk.names.items[idx];
}

fn isProtoProp(chunk: *const bc.Chunk, idx: u32) bool {
    const name = propName(chunk, idx) orelse return true;
    return std.mem.eql(u8, name, "__proto__");
}

fn isLengthProp(chunk: *const bc.Chunk, idx: u32) bool {
    const name = propName(chunk, idx) orelse return false;
    return std.mem.eql(u8, name, "length");
}

/// Explicit fail-closed effect classification for every `optimizer.ValueNode`.
/// Unknown or unmodeled operations ALWAYS return `.barrier`.
fn classifyEffect(node: optimizer.ValueNode, chunk: *const bc.Chunk) Effect {
    return switch (node.kind) {
        .block_argument,
        .argument,
        .frame_slot,
        .constant,
        .undefined,
        .null,
        .true,
        .false,
        .branch_predicate,
        .new_object,
        .new_array,
        .make_closure,
        .not,
        .typeof_op,
        .eq_strict,
        .neq_strict,
        => .none,
        .add, .sub, .mul, .div, .mod, .lt, .le, .gt, .ge, .eq, .neq, .neg, .pos, .inc, .dec, .bit_not, .pow, .bit_and, .bit_or, .bit_xor, .shl, .shr, .ushr => if (!node.may_have_effect) .none else .barrier,
        .get_prop => if (isProtoProp(chunk, @truncate(node.immediate))) .barrier else .read_heap,
        // `load_var`/`load_var_or_undef` perform global property lookups that may
        // invoke arbitrary global getters on `globalThis`, so treat them as barriers.
        .load_var, .load_var_or_undef => .barrier,
        .get_index, .load_capture, .load_frame, .load_this, .load_new_target => .read_heap,
        .init_prop, .set_prop => blk: {
            const idx: u32 = @truncate(node.immediate);
            if (isProtoProp(chunk, idx)) break :blk .barrier;
            break :blk .{ .write_prop = .{ .receiver = node.lhs, .prop_idx = idx } };
        },
        .set_index => .{ .write_element = .{ .receiver = node.lhs, .index_id = node.rhs, .changes_length = true } },
        .array_append => .{ .write_element = .{ .receiver = node.lhs, .index_id = optimizer.ValueNode.none, .changes_length = true } },
        // Calls, captures/globals, iterators, spread, getters/setters, throws,
        // coercions with user valueOf/toString, and unknown ops are full barriers!
        else => .barrier,
    };
}

fn canonicalRecv(nodes: []const optimizer.ValueNode, id: optimizer.ValueId) optimizer.ValueId {
    return escape_analysis.originAlloc(nodes, id) orelse id;
}

fn mayAlias(
    nodes: []const optimizer.ValueNode,
    esc: *const escape_analysis.EscapePlan,
    a: optimizer.ValueId,
    b: optimizer.ValueId,
) bool {
    const ca = canonicalRecv(nodes, a);
    const cb = canonicalRecv(nodes, b);
    if (ca == cb) return true;
    const orig_a = escape_analysis.originAlloc(nodes, a);
    const orig_b = escape_analysis.originAlloc(nodes, b);
    // Two distinct fresh allocations cannot alias.
    if (orig_a != null and orig_b != null and orig_a.? != orig_b.?) return false;
    // A non-escaping fresh allocation cannot alias a parameter/global/other
    // unknown receiver, EXCEPT a `.block_argument` phi or property/index load
    // that `orig_a` may itself flow into.
    const mayBeAliasOfLocal = struct {
        fn check(ns: []const optimizer.ValueNode, id: optimizer.ValueId) bool {
            if (id >= ns.len) return true;
            return switch (ns[id].kind) {
                .block_argument, .get_prop, .get_index => true,
                else => false,
            };
        }
    }.check;
    if (orig_a) |oa| {
        if (esc.states[oa] != .global_escape and !mayBeAliasOfLocal(nodes, cb)) return false;
    }
    if (orig_b) |ob| {
        if (esc.states[ob] != .global_escape and !mayBeAliasOfLocal(nodes, ca)) return false;
    }
    return true;
}

fn constIntIndex(nodes: []const optimizer.ValueNode, id: optimizer.ValueId) ?i64 {
    if (id == optimizer.ValueNode.none or id >= nodes.len) return null;
    const node = nodes[id];
    if (node.kind != .constant) return null;
    const v = RuntimeValue.fromRawBits(node.immediate);
    if (v.kind() != .number) return null;
    const f = v.asNum();
    // Canonical JS array indices are integers in `[0, 2^32 - 2]`; negative or
    // `>= 2^32 - 1` keys are ordinary named properties that can alias named
    // properties and must fall through to the dynamic-key path.
    if (!std.math.isFinite(f) or @trunc(f) != f or f < 0.0 or f >= 4294967295.0) return null;
    return @intFromFloat(f);
}

fn sameIndex(nodes: []const optimizer.ValueNode, a: optimizer.ValueId, b: optimizer.ValueId) bool {
    if (a == b) return true;
    const ia = constIntIndex(nodes, a) orelse return false;
    const ib = constIntIndex(nodes, b) orelse return false;
    return ia == ib;
}

fn mayAliasIndex(nodes: []const optimizer.ValueNode, a: optimizer.ValueId, b: optimizer.ValueId) bool {
    if (a == optimizer.ValueNode.none or b == optimizer.ValueNode.none) return true;
    if (a == b) return true;
    const ia = constIntIndex(nodes, a);
    const ib = constIntIndex(nodes, b);
    if (ia != null and ib != null) return ia.? == ib.?;
    return true;
}

fn receiverAllowedForMode(
    mode: MemoryModelMode,
    nodes: []const optimizer.ValueNode,
    esc: *const escape_analysis.EscapePlan,
    recv: optimizer.ValueId,
) bool {
    if (mode == .single_threaded) return true;
    const orig = escape_analysis.originAlloc(nodes, recv) orelse return false;
    return esc.states[orig] != .global_escape;
}

const PropFact = struct {
    receiver: optimizer.ValueId,
    prop_idx: u32,
    producer_id: optimizer.ValueId,
    value_id: optimizer.ValueId,
    from_store: bool,
    /// Non-null only for same-block unread `set_prop` stores eligible for dead-store overwrite.
    unread_set_prop_id: ?optimizer.ValueId = null,
    unread_set_prop_block: u32 = 0,
};

const IndexFact = struct {
    receiver: optimizer.ValueId,
    index_id: optimizer.ValueId,
    producer_id: optimizer.ValueId,
    value_id: optimizer.ValueId,
    from_store: bool,
};

const GuardFact = struct {
    receiver: optimizer.ValueId,
    guard: GuardKind,
    /// Property name index for `.shape_no_getter`; `no_prop` for `.packed_elements`.
    prop_idx: u32 = no_prop,
    node_id: optimizer.ValueId,

    const no_prop: u32 = std.math.maxInt(u32);
};

const HeapState = struct {
    props: std.ArrayListUnmanaged(PropFact) = .empty,
    elems: std.ArrayListUnmanaged(IndexFact) = .empty,
    guards: std.ArrayListUnmanaged(GuardFact) = .empty,

    fn deinit(self: *HeapState, alloc: std.mem.Allocator) void {
        self.props.deinit(alloc);
        self.elems.deinit(alloc);
        self.guards.deinit(alloc);
    }

    fn clearAll(self: *HeapState) void {
        self.props.clearRetainingCapacity();
        self.elems.clearRetainingCapacity();
        self.guards.clearRetainingCapacity();
    }

    fn cloneFrom(self: *HeapState, alloc: std.mem.Allocator, other: *const HeapState) !void {
        self.clearAll();
        try self.props.appendSlice(alloc, other.props.items);
        // Clear cross-block unread-store flag (dead store analysis is strictly intra-block).
        for (self.props.items) |*p| p.unread_set_prop_id = null;
        try self.elems.appendSlice(alloc, other.elems.items);
        try self.guards.appendSlice(alloc, other.guards.items);
    }

    fn intersectWith(self: *HeapState, other: *const HeapState) void {
        var i: usize = 0;
        while (i < self.props.items.len) {
            const pf = self.props.items[i];
            const found = for (other.props.items) |opf| {
                if (opf.receiver == pf.receiver and opf.prop_idx == pf.prop_idx and
                    opf.producer_id == pf.producer_id and opf.value_id == pf.value_id) break true;
            } else false;
            if (!found) {
                _ = self.props.swapRemove(i);
            } else {
                self.props.items[i].unread_set_prop_id = null;
                i += 1;
            }
        }
        i = 0;
        while (i < self.elems.items.len) {
            const ef = self.elems.items[i];
            const found = for (other.elems.items) |oef| {
                if (oef.receiver == ef.receiver and oef.index_id == ef.index_id and
                    oef.producer_id == ef.producer_id and oef.value_id == ef.value_id) break true;
            } else false;
            if (!found) {
                _ = self.elems.swapRemove(i);
            } else {
                i += 1;
            }
        }
        i = 0;
        while (i < self.guards.items.len) {
            const gf = self.guards.items[i];
            const found = for (other.guards.items) |ogf| {
                if (ogf.receiver == gf.receiver and ogf.guard == gf.guard and ogf.prop_idx == gf.prop_idx and ogf.node_id == gf.node_id) break true;
            } else false;
            if (!found) {
                _ = self.guards.swapRemove(i);
            } else {
                i += 1;
            }
        }
    }

    fn killProp(
        self: *HeapState,
        nodes: []const optimizer.ValueNode,
        esc: *const escape_analysis.EscapePlan,
        chunk: *const bc.Chunk,
        recv: optimizer.ValueId,
        prop_idx: u32,
    ) void {
        var i: usize = 0;
        while (i < self.props.items.len) {
            if (self.props.items[i].prop_idx == prop_idx and mayAlias(nodes, esc, self.props.items[i].receiver, recv)) {
                _ = self.props.swapRemove(i);
            } else {
                i += 1;
            }
        }
        if (isLengthProp(chunk, prop_idx)) {
            self.killElementsFor(nodes, esc, recv, optimizer.ValueNode.none);
        }
    }

    fn killElementsFor(
        self: *HeapState,
        nodes: []const optimizer.ValueNode,
        esc: *const escape_analysis.EscapePlan,
        recv: optimizer.ValueId,
        index_id: optimizer.ValueId,
    ) void {
        var i: usize = 0;
        while (i < self.elems.items.len) {
            if (mayAlias(nodes, esc, self.elems.items[i].receiver, recv) and
                mayAliasIndex(nodes, self.elems.items[i].index_id, index_id))
            {
                _ = self.elems.swapRemove(i);
            } else {
                i += 1;
            }
        }
    }

    fn killGuardsFor(
        self: *HeapState,
        nodes: []const optimizer.ValueNode,
        esc: *const escape_analysis.EscapePlan,
        recv: optimizer.ValueId,
        guard_kind: ?GuardKind,
    ) void {
        var i: usize = 0;
        while (i < self.guards.items.len) {
            const gf = self.guards.items[i];
            if ((guard_kind == null or gf.guard == guard_kind.?) and
                mayAlias(nodes, esc, gf.receiver, recv))
            {
                _ = self.guards.swapRemove(i);
            } else {
                i += 1;
            }
        }
    }

    fn killAllPropsFor(
        self: *HeapState,
        nodes: []const optimizer.ValueNode,
        esc: *const escape_analysis.EscapePlan,
        recv: optimizer.ValueId,
    ) void {
        var i: usize = 0;
        while (i < self.props.items.len) {
            if (mayAlias(nodes, esc, self.props.items[i].receiver, recv)) {
                _ = self.props.swapRemove(i);
            } else {
                i += 1;
            }
        }
    }

    fn killEscapingStateExcept(
        self: *HeapState,
        nodes: []const optimizer.ValueNode,
        esc: *const escape_analysis.EscapePlan,
        exempt_recv: ?optimizer.ValueId,
    ) void {
        var i: usize = 0;
        while (i < self.props.items.len) {
            const r = self.props.items[i].receiver;
            const non_escaping = if (escape_analysis.originAlloc(nodes, r)) |orig|
                esc.states[orig] != .global_escape
            else
                false;
            if (non_escaping or (exempt_recv != null and r == exempt_recv.?)) {
                self.props.items[i].unread_set_prop_id = null;
                i += 1;
            } else {
                _ = self.props.swapRemove(i);
            }
        }
        i = 0;
        while (i < self.elems.items.len) {
            const r = self.elems.items[i].receiver;
            const non_escaping = if (escape_analysis.originAlloc(nodes, r)) |orig|
                esc.states[orig] != .global_escape
            else
                false;
            if (non_escaping or (exempt_recv != null and r == exempt_recv.?)) {
                i += 1;
            } else {
                _ = self.elems.swapRemove(i);
            }
        }
        i = 0;
        while (i < self.guards.items.len) {
            const r = self.guards.items[i].receiver;
            const non_escaping = if (escape_analysis.originAlloc(nodes, r)) |orig|
                esc.states[orig] != .global_escape
            else
                false;
            if (non_escaping or (exempt_recv != null and r == exempt_recv.?)) {
                i += 1;
            } else {
                _ = self.guards.swapRemove(i);
            }
        }
    }

    fn clearUnreadStores(self: *HeapState) void {
        for (self.props.items) |*pf| pf.unread_set_prop_id = null;
    }

    fn killLengthProps(
        self: *HeapState,
        nodes: []const optimizer.ValueNode,
        esc: *const escape_analysis.EscapePlan,
        chunk: *const bc.Chunk,
        recv: optimizer.ValueId,
    ) void {
        var i: usize = 0;
        while (i < self.props.items.len) {
            if (isLengthProp(chunk, self.props.items[i].prop_idx) and
                mayAlias(nodes, esc, self.props.items[i].receiver, recv))
            {
                _ = self.props.swapRemove(i);
            } else {
                i += 1;
            }
        }
    }

    fn findProp(self: *const HeapState, recv: optimizer.ValueId, prop_idx: u32) ?usize {
        for (self.props.items, 0..) |pf, i| {
            if (pf.receiver == recv and pf.prop_idx == prop_idx) return i;
        }
        return null;
    }

    fn findElem(self: *const HeapState, nodes: []const optimizer.ValueNode, recv: optimizer.ValueId, index_id: optimizer.ValueId) ?usize {
        for (self.elems.items, 0..) |ef, i| {
            if (ef.receiver == recv and sameIndex(nodes, ef.index_id, index_id)) return i;
        }
        return null;
    }

    fn findGuard(self: *const HeapState, recv: optimizer.ValueId, guard: GuardKind, prop_idx: u32) ?optimizer.ValueId {
        for (self.guards.items) |gf| {
            if (gf.receiver == recv and gf.guard == guard and gf.prop_idx == prop_idx) return gf.node_id;
        }
        return null;
    }

    fn recordGuard(self: *HeapState, alloc: std.mem.Allocator, recv: optimizer.ValueId, guard: GuardKind, prop_idx: u32, node_id: optimizer.ValueId) !void {
        if (self.findGuard(recv, guard, prop_idx) == null) {
            try self.guards.append(alloc, .{ .receiver = recv, .guard = guard, .prop_idx = prop_idx, .node_id = node_id });
        }
    }
};

fn computeRpoAndIdoms(plan: *const optimizer.Plan, alloc: std.mem.Allocator) !struct {
    idom: []u32,
    rpo: []u32,
    rpo_rank: []u32,
} {
    const n = plan.blocks.len;
    const none = optimizer.Block.none;
    const idom = try alloc.alloc(u32, n);
    errdefer alloc.free(idom);
    @memset(idom, none);
    const rpo = try alloc.alloc(u32, n);
    errdefer alloc.free(rpo);
    const rpo_rank = try alloc.alloc(u32, n);
    errdefer alloc.free(rpo_rank);
    @memset(rpo_rank, none);
    if (n == 0) return .{ .idom = idom, .rpo = rpo, .rpo_rank = rpo_rank };

    // Build RPO order from entry block 0 traversing both normal successors and
    // exceptional targets (`plan.graph.exceptional_targets`).
    var visited = try alloc.alloc(bool, n);
    defer alloc.free(visited);
    @memset(visited, false);
    var postorder: std.ArrayListUnmanaged(u32) = .empty;
    defer postorder.deinit(alloc);
    try postorder.ensureTotalCapacity(alloc, n);

    const Frame = struct { block: u32, next_succ: u32, next_exc: usize };
    var stack: std.ArrayListUnmanaged(Frame) = .empty;
    defer stack.deinit(alloc);
    visited[0] = true;
    try stack.append(alloc, .{ .block = 0, .next_succ = 0, .next_exc = 0 });
    while (stack.items.len > 0) {
        const top = &stack.items[stack.items.len - 1];
        const b = plan.blocks[top.block];
        if (top.next_succ < b.successor_count) {
            const s = b.successors[top.next_succ];
            top.next_succ += 1;
            if (s < n and !visited[s]) {
                visited[s] = true;
                try stack.append(alloc, .{ .block = s, .next_succ = 0, .next_exc = 0 });
            }
            continue;
        }
        var pushed_exc = false;
        while (top.next_exc < plan.graph.exceptional_targets.len) {
            const et = plan.graph.exceptional_targets[top.next_exc];
            top.next_exc += 1;
            if (et.block == top.block and et.target < n and !visited[et.target]) {
                visited[et.target] = true;
                try stack.append(alloc, .{ .block = et.target, .next_succ = 0, .next_exc = 0 });
                pushed_exc = true;
                break;
            }
        }
        if (pushed_exc) continue;
        const done_block = stack.pop().?.block;
        postorder.appendAssumeCapacity(done_block);
    }

    var rpo_len: usize = 0;
    var pi = postorder.items.len;
    while (pi > 0) {
        pi -= 1;
        const blk = postorder.items[pi];
        rpo[rpo_len] = blk;
        rpo_rank[blk] = @intCast(rpo_len);
        rpo_len += 1;
    }
    for (0..n) |bi| {
        if (!visited[bi]) {
            rpo[rpo_len] = @intCast(bi);
            rpo_rank[bi] = @intCast(rpo_len);
            rpo_len += 1;
        }
    }

    // Predecessors per block (including exceptional targets).
    var pred_counts = try alloc.alloc(u32, n);
    defer alloc.free(pred_counts);
    @memset(pred_counts, 0);
    for (plan.blocks) |b| {
        for (b.successors[0..b.successor_count]) |s| {
            if (s < n) pred_counts[s] += 1;
        }
    }
    for (plan.graph.exceptional_targets) |et| {
        if (et.block < n and et.target < n) pred_counts[et.target] += 1;
    }
    var pred_starts = try alloc.alloc(u32, n + 1);
    defer alloc.free(pred_starts);
    pred_starts[0] = 0;
    for (0..n) |i| pred_starts[i + 1] = pred_starts[i] + pred_counts[i];
    var preds = try alloc.alloc(u32, pred_starts[n]);
    defer alloc.free(preds);
    var fill = try alloc.alloc(u32, n);
    defer alloc.free(fill);
    @memcpy(fill, pred_starts[0..n]);
    for (plan.blocks, 0..) |b, bi| {
        for (b.successors[0..b.successor_count]) |s| {
            if (s < n) {
                preds[fill[s]] = @intCast(bi);
                fill[s] += 1;
            }
        }
    }
    for (plan.graph.exceptional_targets) |et| {
        if (et.block < n and et.target < n) {
            preds[fill[et.target]] = et.block;
            fill[et.target] += 1;
        }
    }

    idom[0] = 0;
    var changed = true;
    while (changed) {
        changed = false;
        for (rpo[1..]) |b| {
            if (!visited[b]) continue;
            var new_idom: u32 = none;
            for (preds[pred_starts[b]..pred_starts[b + 1]]) |p| {
                if (idom[p] == none) continue;
                if (new_idom == none) {
                    new_idom = p;
                } else {
                    var f1 = p;
                    var f2 = new_idom;
                    var guard: usize = 0;
                    while (f1 != f2 and guard <= n * 2) : (guard += 1) {
                        while (rpo_rank[f1] > rpo_rank[f2]) f1 = idom[f1];
                        while (rpo_rank[f2] > rpo_rank[f1]) f2 = idom[f2];
                    }
                    new_idom = f1;
                }
            }
            if (new_idom != none and idom[b] != new_idom) {
                idom[b] = new_idom;
                changed = true;
            }
        }
    }
    return .{ .idom = idom, .rpo = rpo, .rpo_rank = rpo_rank };
}

fn computeIdoms(plan: *const optimizer.Plan, alloc: std.mem.Allocator) ![]u32 {
    const res = try computeRpoAndIdoms(plan, alloc);
    alloc.free(res.rpo);
    alloc.free(res.rpo_rank);
    return res.idom;
}

fn dominates(idom: []const u32, a: u32, b: u32) bool {
    if (a == b) return true;
    const none = optimizer.Block.none;
    var cur = b;
    var steps: usize = 0;
    while (cur != none and steps < idom.len) : (steps += 1) {
        if (cur == a) return true;
        if (cur == 0) break;
        cur = idom[cur];
    }
    return false;
}

fn collectLoopBody(
    idom: []const u32,
    header: u32,
    preds: []const u32,
    pred_starts: []const u32,
    in_loop: []bool,
    worklist: *std.ArrayListUnmanaged(u32),
    alloc: std.mem.Allocator,
) !bool {
    @memset(in_loop, false);
    worklist.clearRetainingCapacity();
    var has_backedge = false;
    for (preds[pred_starts[header]..pred_starts[header + 1]]) |p| {
        if (dominates(idom, header, p)) {
            has_backedge = true;
            if (!in_loop[p]) {
                in_loop[p] = true;
                try worklist.append(alloc, p);
            }
        }
    }
    if (!has_backedge) return false;
    in_loop[header] = true;
    while (worklist.pop()) |b| {
        if (b == header) continue;
        for (preds[pred_starts[b]..pred_starts[b + 1]]) |p| {
            if (!in_loop[p]) {
                in_loop[p] = true;
                try worklist.append(alloc, p);
            }
        }
    }
    return true;
}

/// Analyze `plan` + `chunk` under `mode`, returning forwarded loads, eliminated
/// guards, intra-block overwritten dead stores, and attribution counters.
pub fn analyze(
    plan: *const optimizer.Plan,
    chunk: *const bc.Chunk,
    mode: MemoryModelMode,
    allocator: std.mem.Allocator,
) std.mem.Allocator.Error!LoadStorePlan {
    const graph = &plan.graph;
    const nodes = graph.nodes;
    const n_blocks = plan.blocks.len;

    if (n_blocks == 0) {
        return .{
            .allocator = allocator,
            .mode = mode,
            .forwarded_loads = try allocator.alloc(ForwardedLoad, 0),
            .eliminated_guards = try allocator.alloc(EliminatedGuard, 0),
            .dead_stores = try allocator.alloc(DeadStore, 0),
            .stats = .{},
        };
    }

    var esc = try escape_analysis.analyze(plan, allocator);
    defer esc.deinit();

    const dom_info = try computeRpoAndIdoms(plan, allocator);
    const idom = dom_info.idom;
    const rpo = dom_info.rpo;
    defer allocator.free(idom);
    defer allocator.free(rpo);
    defer allocator.free(dom_info.rpo_rank);

    const is_exc_target = try allocator.alloc(bool, n_blocks);
    defer allocator.free(is_exc_target);
    @memset(is_exc_target, false);
    for (graph.exceptional_targets) |et| {
        if (et.target < n_blocks) is_exc_target[et.target] = true;
    }

    // Build predecessor CSR table (normal + exceptional edges).
    var pred_counts = try allocator.alloc(u32, n_blocks);
    defer allocator.free(pred_counts);
    @memset(pred_counts, 0);
    for (plan.blocks) |b| {
        for (b.successors[0..b.successor_count]) |s| {
            if (s < n_blocks) pred_counts[s] += 1;
        }
    }
    for (graph.exceptional_targets) |et| {
        if (et.block < n_blocks and et.target < n_blocks) pred_counts[et.target] += 1;
    }
    var pred_starts = try allocator.alloc(u32, n_blocks + 1);
    defer allocator.free(pred_starts);
    pred_starts[0] = 0;
    for (0..n_blocks) |i| pred_starts[i + 1] = pred_starts[i] + pred_counts[i];
    var preds = try allocator.alloc(u32, pred_starts[n_blocks]);
    defer allocator.free(preds);
    var fill = try allocator.alloc(u32, n_blocks);
    defer allocator.free(fill);
    @memcpy(fill, pred_starts[0..n_blocks]);
    for (plan.blocks, 0..) |b, bi| {
        for (b.successors[0..b.successor_count]) |s| {
            if (s < n_blocks) {
                preds[fill[s]] = @intCast(bi);
                fill[s] += 1;
            }
        }
    }
    for (graph.exceptional_targets) |et| {
        if (et.block < n_blocks and et.target < n_blocks) {
            preds[fill[et.target]] = et.block;
            fill[et.target] += 1;
        }
    }

    // Group SSA nodes by block in emission order.
    var blk_node_counts = try allocator.alloc(u32, n_blocks);
    defer allocator.free(blk_node_counts);
    @memset(blk_node_counts, 0);
    for (nodes) |n| {
        if (n.block < n_blocks) blk_node_counts[n.block] += 1;
    }
    var blk_node_starts = try allocator.alloc(u32, n_blocks + 1);
    defer allocator.free(blk_node_starts);
    blk_node_starts[0] = 0;
    for (0..n_blocks) |i| blk_node_starts[i + 1] = blk_node_starts[i] + blk_node_counts[i];
    var blk_nodes = try allocator.alloc(optimizer.ValueId, blk_node_starts[n_blocks]);
    defer allocator.free(blk_nodes);
    @memcpy(fill, blk_node_starts[0..n_blocks]);
    for (nodes, 0..) |n, idx| {
        if (n.block < n_blocks) {
            blk_nodes[fill[n.block]] = @intCast(idx);
            fill[n.block] += 1;
        }
    }

    // Per-block exit heap states for predecessor intersection.
    const out_states = try allocator.alloc(HeapState, n_blocks);
    for (out_states) |*st| st.* = .{};
    defer {
        for (out_states) |*st| st.deinit(allocator);
        allocator.free(out_states);
    }
    const visited = try allocator.alloc(bool, n_blocks);
    defer allocator.free(visited);
    @memset(visited, false);

    const in_loop = try allocator.alloc(bool, n_blocks);
    defer allocator.free(in_loop);
    var worklist: std.ArrayListUnmanaged(u32) = .empty;
    defer worklist.deinit(allocator);

    var forwarded: std.ArrayListUnmanaged(ForwardedLoad) = .empty;
    errdefer forwarded.deinit(allocator);
    var elim_guards: std.ArrayListUnmanaged(EliminatedGuard) = .empty;
    errdefer elim_guards.deinit(allocator);
    var dead_stores: std.ArrayListUnmanaged(DeadStore) = .empty;
    errdefer dead_stores.deinit(allocator);
    var stats = Stats{};

    // Process blocks in RPO order from entry block 0.
    for (rpo) |b| {
        const bi: usize = b;
        var state = &out_states[bi];

        if (b > 0 and !is_exc_target[bi]) {
            const b_preds = preds[pred_starts[bi]..pred_starts[bi + 1]];
            const is_loop_hdr = try collectLoopBody(idom, b, preds, pred_starts, in_loop, &worklist, allocator);
            if (is_loop_hdr) {
                // Start from intersection of non-backedge (preheader) predecessors.
                var first = true;
                for (b_preds) |p| {
                    if (dominates(idom, b, p)) continue; // skip backedge
                    if (!visited[p]) {
                        state.clearAll();
                        break;
                    }
                    if (first) {
                        try state.cloneFrom(allocator, &out_states[p]);
                        first = false;
                    } else {
                        state.intersectWith(&out_states[p]);
                    }
                }
                // Filter out any heap fact or guard killed anywhere in the loop body!
                loop_scan: for (0..n_blocks) |lb| {
                    if (!in_loop[lb]) continue;
                    for (blk_nodes[blk_node_starts[lb]..blk_node_starts[lb + 1]]) |nid| {
                        const eff = classifyEffect(nodes[nid], chunk);
                        switch (eff) {
                            .none => {},
                            .read_heap => {
                                state.clearUnreadStores();
                                if (nodes[nid].kind == .get_prop) {
                                    const r = canonicalRecv(nodes, nodes[nid].lhs);
                                    const pidx: u32 = @truncate(nodes[nid].immediate);
                                    const non_esc = if (escape_analysis.originAlloc(nodes, r)) |orig|
                                        esc.states[orig] != .global_escape
                                    else
                                        false;
                                    if (!non_esc and state.findGuard(r, .shape_no_getter, pidx) == null) {
                                        state.killEscapingStateExcept(nodes, &esc, r);
                                    }
                                } else if (nodes[nid].kind == .get_index) {
                                    const r = canonicalRecv(nodes, nodes[nid].lhs);
                                    const non_esc = if (escape_analysis.originAlloc(nodes, r)) |orig|
                                        esc.states[orig] != .global_escape
                                    else
                                        false;
                                    const dynamic_key = constIntIndex(nodes, nodes[nid].rhs) == null;
                                    if (dynamic_key) {
                                        state.killEscapingStateExcept(nodes, &esc, null);
                                        state.killAllPropsFor(nodes, &esc, r);
                                        state.killGuardsFor(nodes, &esc, r, null);
                                    } else if (!non_esc and state.findGuard(r, .packed_elements, GuardFact.no_prop) == null) {
                                        state.killEscapingStateExcept(nodes, &esc, r);
                                    }
                                }
                            },
                            .barrier => {
                                state.clearAll();
                                break :loop_scan;
                            },
                            .write_prop => |wp| {
                                state.clearUnreadStores();
                                state.killProp(nodes, &esc, chunk, wp.receiver, wp.prop_idx);
                                // A loop-body property write may transition the receiver's hidden
                                // class (or attach an accessor), invalidating prior shape guards.
                                state.killGuardsFor(nodes, &esc, wp.receiver, .shape_no_getter);
                                const r = canonicalRecv(nodes, wp.receiver);
                                const non_esc = if (escape_analysis.originAlloc(nodes, r)) |orig|
                                    esc.states[orig] != .global_escape
                                else
                                    false;
                                if (!non_esc and state.findGuard(r, .shape_no_getter, wp.prop_idx) == null) {
                                    state.killEscapingStateExcept(nodes, &esc, r);
                                }
                            },
                            .write_element => |we| {
                                state.clearUnreadStores();
                                const r = canonicalRecv(nodes, we.receiver);
                                const non_esc = if (escape_analysis.originAlloc(nodes, r)) |orig|
                                    esc.states[orig] != .global_escape
                                else
                                    false;
                                const dynamic_key = we.index_id != optimizer.ValueNode.none and constIntIndex(nodes, we.index_id) == null;
                                if (dynamic_key) {
                                    // Non-constant index ToPropertyKey may invoke user toString/valueOf
                                    // and mutate arbitrary properties or element storage.
                                    state.killEscapingStateExcept(nodes, &esc, null);
                                    state.killAllPropsFor(nodes, &esc, we.receiver);
                                    state.killGuardsFor(nodes, &esc, we.receiver, null);
                                } else if (!non_esc and state.findGuard(r, .packed_elements, GuardFact.no_prop) == null) {
                                    state.killEscapingStateExcept(nodes, &esc, r);
                                }
                                state.killElementsFor(nodes, &esc, we.receiver, we.index_id);
                                if (we.changes_length) state.killLengthProps(nodes, &esc, chunk, we.receiver);
                                if (nodes[nid].kind == .array_append) {
                                    state.killGuardsFor(nodes, &esc, we.receiver, .packed_elements);
                                }
                            },
                        }
                    }
                }
            } else if (b_preds.len > 0) {
                var first = true;
                for (b_preds) |p| {
                    if (!visited[p]) {
                        state.clearAll();
                        break;
                    }
                    if (first) {
                        try state.cloneFrom(allocator, &out_states[p]);
                        first = false;
                    } else {
                        state.intersectWith(&out_states[p]);
                    }
                }
            }
        }

        // Walk nodes in block `b`.
        for (blk_nodes[blk_node_starts[bi]..blk_node_starts[bi + 1]]) |nid| {
            const node = nodes[nid];
            const eff = classifyEffect(node, chunk);
            switch (eff) {
                .none => {},
                .barrier => {
                    stats.barriers_encountered += 1;
                    state.clearAll();
                },
                .read_heap => {
                    // Any heap read can observe an earlier escaping store (via
                    // getter/Proxy/global), so never mark an earlier store dead
                    // across an intervening heap read.
                    state.clearUnreadStores();
                    if (node.kind == .get_prop) {
                        stats.prop_loads_inspected += 1;
                        const prop_idx: u32 = @truncate(node.immediate);
                        const recv = canonicalRecv(nodes, node.lhs);
                        const recv_non_esc = if (escape_analysis.originAlloc(nodes, recv)) |orig|
                            esc.states[orig] != .global_escape
                        else
                            false;
                        // An unguarded property read on an escaping receiver may
                        // invoke a getter/Proxy for `prop_idx` that mutates other
                        // properties (even on the same receiver) or other objects.
                        if (!recv_non_esc and state.findGuard(recv, .shape_no_getter, prop_idx) == null) {
                            state.killEscapingStateExcept(nodes, &esc, null);
                        }
                        if (!receiverAllowedForMode(mode, nodes, &esc, recv)) continue;

                        if (state.findGuard(recv, .shape_no_getter, prop_idx)) |dom_node| {
                            try elim_guards.append(allocator, .{
                                .node_id = nid,
                                .block = b,
                                .origin = node.origin,
                                .receiver_id = recv,
                                .guard = .shape_no_getter,
                                .dominated_by_node = dom_node,
                            });
                            stats.guards_eliminated += 1;
                        } else {
                            try state.recordGuard(allocator, recv, .shape_no_getter, prop_idx, nid);
                        }

                        if (state.findProp(recv, prop_idx)) |fi| {
                            const pf = &state.props.items[fi];
                            pf.unread_set_prop_id = null; // read observed this store!
                            const fkind: ForwardKind = if (pf.from_store) .store_to_load_prop else .load_to_load_prop;
                            try forwarded.append(allocator, .{
                                .load_id = nid,
                                .load_block = b,
                                .load_origin = node.origin,
                                .producer_id = pf.producer_id,
                                .forwarded_value = pf.value_id,
                                .receiver_id = recv,
                                .kind = fkind,
                                .requires_guard = if (pf.from_store) .writable_own_data_prop else .shape_no_getter,
                            });
                            if (pf.from_store) {
                                stats.prop_store_to_load_forwarded += 1;
                            } else {
                                stats.prop_load_to_load_forwarded += 1;
                            }
                        } else {
                            try state.props.append(allocator, .{
                                .receiver = recv,
                                .prop_idx = prop_idx,
                                .producer_id = nid,
                                .value_id = nid,
                                .from_store = false,
                            });
                        }
                    } else if (node.kind == .get_index) {
                        stats.index_loads_inspected += 1;
                        const recv = canonicalRecv(nodes, node.lhs);
                        const recv_non_esc = if (escape_analysis.originAlloc(nodes, recv)) |orig|
                            esc.states[orig] != .global_escape
                        else
                            false;
                        // Dynamic-key `.get_index` runs `ToPropertyKey`, which
                        // may invoke user `toString`/`valueOf` and mutate
                        // arbitrary properties or object shapes (#169).
                        const dynamic_key = constIntIndex(nodes, node.rhs) == null;
                        if (dynamic_key) {
                            state.killEscapingStateExcept(nodes, &esc, null);
                            state.killAllPropsFor(nodes, &esc, recv);
                            state.killGuardsFor(nodes, &esc, recv, null);
                        } else if (!recv_non_esc and state.findGuard(recv, .packed_elements, GuardFact.no_prop) == null) {
                            state.killEscapingStateExcept(nodes, &esc, recv);
                        }
                        if (!receiverAllowedForMode(mode, nodes, &esc, recv)) continue;

                        if (state.findGuard(recv, .packed_elements, GuardFact.no_prop)) |dom_node| {
                            try elim_guards.append(allocator, .{
                                .node_id = nid,
                                .block = b,
                                .origin = node.origin,
                                .receiver_id = recv,
                                .guard = .packed_elements,
                                .dominated_by_node = dom_node,
                            });
                            stats.guards_eliminated += 1;
                        } else {
                            try state.recordGuard(allocator, recv, .packed_elements, GuardFact.no_prop, nid);
                        }

                        if (state.findElem(nodes, recv, node.rhs)) |fi| {
                            const ef = state.elems.items[fi];
                            const fkind: ForwardKind = if (ef.from_store) .store_to_load_index else .load_to_load_index;
                            // `store_to_load_index` must only forward on canonical
                            // array indices (`0 <= idx < 2^32 - 1`) and requires
                            // a plain JS Array guard (TypedArrays coerce writes) (#168).
                            const can_forward_elem = !ef.from_store or constIntIndex(nodes, node.rhs) != null;
                            if (can_forward_elem) {
                                try forwarded.append(allocator, .{
                                    .load_id = nid,
                                    .load_block = b,
                                    .load_origin = node.origin,
                                    .producer_id = ef.producer_id,
                                    .forwarded_value = ef.value_id,
                                    .receiver_id = recv,
                                    .kind = fkind,
                                    .requires_guard = if (ef.from_store) .packed_plain_array_elements else .packed_elements,
                                });
                                if (ef.from_store) {
                                    stats.index_store_to_load_forwarded += 1;
                                } else {
                                    stats.index_load_to_load_forwarded += 1;
                                }
                            }
                        } else {
                            try state.elems.append(allocator, .{
                                .receiver = recv,
                                .index_id = node.rhs,
                                .producer_id = nid,
                                .value_id = nid,
                                .from_store = false,
                            });
                        }
                    }
                },
                .write_prop => |wp| {
                    const recv = canonicalRecv(nodes, wp.receiver);
                    const recv_non_esc = if (escape_analysis.originAlloc(nodes, recv)) |orig|
                        esc.states[orig] != .global_escape
                    else
                        false;
                    // An unguarded `set_prop` on an escaping receiver may run a
                    // setter or Proxy trap mutating arbitrary escaping objects
                    // (including other properties on the same receiver).
                    if (node.kind == .set_prop and !recv_non_esc and state.findGuard(recv, .shape_no_getter, wp.prop_idx) == null) {
                        state.killEscapingStateExcept(nodes, &esc, null);
                    }
                    // Detect same-block unread `set_prop` overwritten by another `set_prop` on exact same receiver & prop!
                    // Never eliminate `.length` stores: `arr.length = 0; arr.length = 5;` truncates elements (#167).
                    const known_prop_present = state.findProp(recv, wp.prop_idx) != null;
                    if (node.kind == .set_prop and !isLengthProp(chunk, wp.prop_idx) and receiverAllowedForMode(mode, nodes, &esc, recv)) {
                        if (state.findProp(recv, wp.prop_idx)) |fi| {
                            const prev = state.props.items[fi];
                            if (prev.unread_set_prop_id) |dead_id| {
                                if (prev.unread_set_prop_block == b) {
                                    try dead_stores.append(allocator, .{
                                        .dead_store_id = dead_id,
                                        .overwritten_by_id = nid,
                                        .block = b,
                                        .receiver_id = recv,
                                        .prop_name_index = wp.prop_idx,
                                        .requires_guard = .writable_own_data_prop,
                                    });
                                    stats.dead_stores_found += 1;
                                }
                            }
                        }
                    }
                    // A potentially-throwing `set_prop` makes any earlier unread store
                    // on another property/receiver observable if this store throws.
                    if (node.kind == .set_prop) state.clearUnreadStores();
                    // A `set_prop` on a property not already known present may
                    // transition `recv`'s hidden class; invalidate prior shape guard (#167).
                    if (node.kind == .set_prop and !known_prop_present) {
                        state.killGuardsFor(nodes, &esc, recv, .shape_no_getter);
                    }
                    state.killProp(nodes, &esc, chunk, recv, wp.prop_idx);
                    if (receiverAllowedForMode(mode, nodes, &esc, recv) and node.rhs < nodes.len) {
                        if (state.findGuard(recv, .shape_no_getter, wp.prop_idx)) |dom_node| {
                            try elim_guards.append(allocator, .{
                                .node_id = nid,
                                .block = b,
                                .origin = node.origin,
                                .receiver_id = recv,
                                .guard = .shape_no_getter,
                                .dominated_by_node = dom_node,
                            });
                            stats.guards_eliminated += 1;
                        } else {
                            try state.recordGuard(allocator, recv, .shape_no_getter, wp.prop_idx, nid);
                        }
                        try state.props.append(allocator, .{
                            .receiver = recv,
                            .prop_idx = wp.prop_idx,
                            .producer_id = nid,
                            .value_id = node.rhs,
                            .from_store = true,
                            .unread_set_prop_id = if (node.kind == .set_prop) nid else null,
                            .unread_set_prop_block = b,
                        });
                    }
                },
                .write_element => |we| {
                    state.clearUnreadStores();
                    const recv = canonicalRecv(nodes, we.receiver);
                    const recv_non_esc = if (escape_analysis.originAlloc(nodes, recv)) |orig|
                        esc.states[orig] != .global_escape
                    else
                        false;
                    const dynamic_key = we.index_id != optimizer.ValueNode.none and constIntIndex(nodes, we.index_id) == null;
                    if (dynamic_key) {
                        // Dynamic key ToPropertyKey may invoke user toString/valueOf and
                        // modify arbitrary properties or transition object shapes/elements.
                        state.killEscapingStateExcept(nodes, &esc, null);
                        state.killAllPropsFor(nodes, &esc, recv);
                        state.killGuardsFor(nodes, &esc, recv, null);
                    } else if (!recv_non_esc and state.findGuard(recv, .packed_elements, GuardFact.no_prop) == null) {
                        state.killEscapingStateExcept(nodes, &esc, recv);
                    }
                    state.killElementsFor(nodes, &esc, recv, we.index_id);
                    if (we.changes_length) state.killLengthProps(nodes, &esc, chunk, recv);
                    if (node.kind == .array_append) {
                        state.killGuardsFor(nodes, &esc, recv, .packed_elements);
                    }
                    if (node.kind == .set_index and receiverAllowedForMode(mode, nodes, &esc, recv) and node.third < nodes.len) {
                        if (state.findGuard(recv, .packed_elements, GuardFact.no_prop)) |dom_node| {
                            try elim_guards.append(allocator, .{
                                .node_id = nid,
                                .block = b,
                                .origin = node.origin,
                                .receiver_id = recv,
                                .guard = .packed_elements,
                                .dominated_by_node = dom_node,
                            });
                            stats.guards_eliminated += 1;
                        } else {
                            try state.recordGuard(allocator, recv, .packed_elements, GuardFact.no_prop, nid);
                        }
                        if (constIntIndex(nodes, we.index_id) != null) {
                            try state.elems.append(allocator, .{
                                .receiver = recv,
                                .index_id = we.index_id,
                                .producer_id = nid,
                                .value_id = node.third,
                                .from_store = true,
                            });
                        }
                    }
                },
            }
        }
        visited[bi] = true;
    }

    return .{
        .allocator = allocator,
        .mode = mode,
        .forwarded_loads = try forwarded.toOwnedSlice(allocator),
        .eliminated_guards = try elim_guards.toOwnedSlice(allocator),
        .dead_stores = try dead_stores.toOwnedSlice(allocator),
        .stats = stats,
    };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "load_store_forwarding: load-to-load, store-to-load, dead-store, and call barrier invalidation (#469 / #1250)" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();

    // function f(obj, v1, v2, fn) {
    //   obj.x = v1;
    //   obj.x = v2;          // dead store on v1!
    //   let a = obj.x;       // store-to-load -> v2 (guard eliminated!)
    //   let b = obj.x;       // load-to-load -> v2 (guard eliminated!)
    //   fn();                // full effect barrier!
    //   let c = obj.x;       // MUST NOT forward across call barrier!
    //   return a + b + c;
    // }
    var c = bc.Chunk.init(arena.allocator());
    c.param_count = 4;
    c.local_count = 7;
    const x_idx = try c.addName("x");
    _ = try c.emit(.load_local, 0);
    _ = try c.emit(.load_local, 1);
    _ = try c.emit(.set_prop, x_idx);
    _ = try c.emit(.pop, 0);
    _ = try c.emit(.load_local, 0);
    _ = try c.emit(.load_local, 2);
    _ = try c.emit(.set_prop, x_idx);
    _ = try c.emit(.pop, 0);
    _ = try c.emit(.load_local, 0);
    _ = try c.emit(.get_prop, x_idx);
    _ = try c.emit(.store_local, 4);
    _ = try c.emit(.pop, 0);
    _ = try c.emit(.load_local, 0);
    _ = try c.emit(.get_prop, x_idx);
    _ = try c.emit(.store_local, 5);
    _ = try c.emit(.pop, 0);
    _ = try c.emit(.load_local, 3);
    _ = try c.emit(.call, 0);
    _ = try c.emit(.pop, 0);
    _ = try c.emit(.load_local, 0);
    _ = try c.emit(.get_prop, x_idx);
    _ = try c.emit(.store_local, 6);
    _ = try c.emit(.pop, 0);
    _ = try c.emit(.load_local, 4);
    _ = try c.emit(.load_local, 5);
    _ = try c.emit(.add, 0);
    _ = try c.emit(.load_local, 6);
    _ = try c.emit(.add, 0);
    _ = try c.emit(.ret, 0);

    var plan = try optimizer.build(&c, alloc);
    defer plan.deinit();

    var lsf = try analyze(&plan, &c, .single_threaded, alloc);
    defer lsf.deinit();
    try lsf.verify(&plan, &c, alloc);

    try std.testing.expectEqual(@as(u32, 3), lsf.stats.prop_loads_inspected);
    // First 2 loads forward to `v2`, 3rd load after `fn()` barrier MUST NOT forward!
    try std.testing.expectEqual(@as(u32, 2), lsf.stats.prop_store_to_load_forwarded);
    try std.testing.expectEqual(@as(u32, 1), lsf.stats.dead_stores_found);
    try std.testing.expect(lsf.stats.guards_eliminated >= 3);
    try std.testing.expect(lsf.stats.barriers_encountered >= 1);

    // Under shared_nogil_conservative, escaping parameter `obj` MUST NOT forward or elide guards!
    var lsf_nogil = try analyze(&plan, &c, .shared_nogil_conservative, alloc);
    defer lsf_nogil.deinit();
    try lsf_nogil.verify(&plan, &c, alloc);
    try std.testing.expectEqual(@as(u32, 0), lsf_nogil.totalForwarded());
    try std.testing.expectEqual(@as(u32, 0), lsf_nogil.stats.dead_stores_found);
    try std.testing.expectEqual(@as(u32, 0), lsf_nogil.stats.guards_eliminated);
}

test "load_store_forwarding: must-not-alias disambiguates fresh objects and preserves aliasing kills (#469 / #1250)" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();

    // Distinct fresh objects: writing o2.x MUST NOT kill o1.x even in shared_nogil_conservative!
    // function distinct(a, b) {
    //   const o1 = { x: a };
    //   const o2 = { x: b };
    //   o2.x = b;
    //   return o1.x + o2.x;
    // }
    var c1 = bc.Chunk.init(arena.allocator());
    c1.param_count = 2;
    c1.local_count = 4;
    const x1 = try c1.addName("x");
    _ = try c1.emit(.new_object, 0);
    _ = try c1.emit(.load_local, 0);
    _ = try c1.emit(.init_prop, x1);
    _ = try c1.emit(.store_local, 2);
    _ = try c1.emit(.pop, 0);
    _ = try c1.emit(.new_object, 0);
    _ = try c1.emit(.load_local, 1);
    _ = try c1.emit(.init_prop, x1);
    _ = try c1.emit(.store_local, 3);
    _ = try c1.emit(.pop, 0);
    _ = try c1.emit(.load_local, 3);
    _ = try c1.emit(.load_local, 1);
    _ = try c1.emit(.set_prop, x1);
    _ = try c1.emit(.pop, 0);
    _ = try c1.emit(.load_local, 2);
    _ = try c1.emit(.get_prop, x1);
    _ = try c1.emit(.load_local, 3);
    _ = try c1.emit(.get_prop, x1);
    _ = try c1.emit(.add, 0);
    _ = try c1.emit(.ret, 0);

    var p1 = try optimizer.build(&c1, alloc);
    defer p1.deinit();
    var lsf1 = try analyze(&p1, &c1, .shared_nogil_conservative, alloc);
    defer lsf1.deinit();
    try lsf1.verify(&p1, &c1, alloc);
    // Both o1.x (from init_prop) and o2.x (from set_prop) forward safely even under no-GIL!
    try std.testing.expectEqual(@as(u32, 2), lsf1.stats.prop_store_to_load_forwarded);

    // Potentially aliasing parameters: writing q.x MUST kill p.x!
    // function aliased(p, q, v) { const a = p.x; q.x = v; return a + p.x; }
    var c2 = bc.Chunk.init(arena.allocator());
    c2.param_count = 3;
    c2.local_count = 4;
    const x2 = try c2.addName("x");
    _ = try c2.emit(.load_local, 0);
    _ = try c2.emit(.get_prop, x2);
    _ = try c2.emit(.store_local, 3);
    _ = try c2.emit(.pop, 0);
    _ = try c2.emit(.load_local, 1);
    _ = try c2.emit(.load_local, 2);
    _ = try c2.emit(.set_prop, x2);
    _ = try c2.emit(.pop, 0);
    _ = try c2.emit(.load_local, 3);
    _ = try c2.emit(.load_local, 0);
    _ = try c2.emit(.get_prop, x2);
    _ = try c2.emit(.add, 0);
    _ = try c2.emit(.ret, 0);

    var p2 = try optimizer.build(&c2, alloc);
    defer p2.deinit();
    var lsf2 = try analyze(&p2, &c2, .single_threaded, alloc);
    defer lsf2.deinit();
    try lsf2.verify(&p2, &c2, alloc);
    try std.testing.expectEqual(@as(u32, 0), lsf2.totalForwarded());
}

test "load_store_forwarding: indexed store-to-load forwarding, valueOf barrier safety, and primitive forwarding (#469 / #472 / #1250)" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();

    // Case 1: Untyped parameters v, w -> `arr[0] + arr[1]` has `may_have_effect=true`
    // (user `valueOf()` could mutate `arr[0]`), so the first 2 loads forward and the
    // 3rd load after `+` MUST NOT forward!
    var c_untyped = bc.Chunk.init(arena.allocator());
    c_untyped.param_count = 3;
    c_untyped.local_count = 3;
    const k0 = try c_untyped.addConst(RuntimeValue.num(0));
    const k1 = try c_untyped.addConst(RuntimeValue.num(1));
    _ = try c_untyped.emit(.load_local, 0);
    _ = try c_untyped.emit(.load_const, k0);
    _ = try c_untyped.emit(.load_local, 1);
    _ = try c_untyped.emit(.set_index, 0);
    _ = try c_untyped.emit(.pop, 0);
    _ = try c_untyped.emit(.load_local, 0);
    _ = try c_untyped.emit(.load_const, k1);
    _ = try c_untyped.emit(.load_local, 2);
    _ = try c_untyped.emit(.set_index, 0);
    _ = try c_untyped.emit(.pop, 0);
    _ = try c_untyped.emit(.load_local, 0);
    _ = try c_untyped.emit(.load_const, k0);
    _ = try c_untyped.emit(.get_index, 0);
    _ = try c_untyped.emit(.load_local, 0);
    _ = try c_untyped.emit(.load_const, k1);
    _ = try c_untyped.emit(.get_index, 0);
    _ = try c_untyped.emit(.add, 0); // barrier: untyped operands may invoke valueOf()!
    _ = try c_untyped.emit(.load_local, 0);
    _ = try c_untyped.emit(.load_const, k0);
    _ = try c_untyped.emit(.get_index, 0);
    _ = try c_untyped.emit(.add, 0);
    _ = try c_untyped.emit(.ret, 0);

    var p_untyped = try optimizer.build(&c_untyped, alloc);
    defer p_untyped.deinit();
    var lsf_untyped = try analyze(&p_untyped, &c_untyped, .single_threaded, alloc);
    defer lsf_untyped.deinit();
    try lsf_untyped.verify(&p_untyped, &c_untyped, alloc);
    try std.testing.expectEqual(@as(u32, 2), lsf_untyped.stats.index_store_to_load_forwarded);
    try std.testing.expect(lsf_untyped.stats.barriers_encountered >= 1);

    // Case 2: Proven numeric constants stored into arr[0], arr[1] -> all 3 loads
    // before any barrier (`let a = arr[0]; let b = arr[1]; let c = arr[0];`) forward!
    var c_pure = bc.Chunk.init(arena.allocator());
    c_pure.param_count = 1;
    c_pure.local_count = 4;
    const p0 = try c_pure.addConst(RuntimeValue.num(0));
    const p1 = try c_pure.addConst(RuntimeValue.num(1));
    const v10 = try c_pure.addConst(RuntimeValue.num(10));
    const v20 = try c_pure.addConst(RuntimeValue.num(20));
    _ = try c_pure.emit(.load_local, 0);
    _ = try c_pure.emit(.load_const, p0);
    _ = try c_pure.emit(.load_const, v10);
    _ = try c_pure.emit(.set_index, 0);
    _ = try c_pure.emit(.pop, 0);
    _ = try c_pure.emit(.load_local, 0);
    _ = try c_pure.emit(.load_const, p1);
    _ = try c_pure.emit(.load_const, v20);
    _ = try c_pure.emit(.set_index, 0);
    _ = try c_pure.emit(.pop, 0);
    _ = try c_pure.emit(.load_local, 0);
    _ = try c_pure.emit(.load_const, p0);
    _ = try c_pure.emit(.get_index, 0);
    _ = try c_pure.emit(.store_local, 1);
    _ = try c_pure.emit(.pop, 0);
    _ = try c_pure.emit(.load_local, 0);
    _ = try c_pure.emit(.load_const, p1);
    _ = try c_pure.emit(.get_index, 0);
    _ = try c_pure.emit(.store_local, 2);
    _ = try c_pure.emit(.pop, 0);
    _ = try c_pure.emit(.load_local, 0);
    _ = try c_pure.emit(.load_const, p0);
    _ = try c_pure.emit(.get_index, 0);
    _ = try c_pure.emit(.store_local, 3);
    _ = try c_pure.emit(.pop, 0);
    _ = try c_pure.emit(.load_local, 1);
    _ = try c_pure.emit(.load_local, 2);
    _ = try c_pure.emit(.add, 0);
    _ = try c_pure.emit(.load_local, 3);
    _ = try c_pure.emit(.add, 0);
    _ = try c_pure.emit(.ret, 0);

    var p_pure = try optimizer.build(&c_pure, alloc);
    defer p_pure.deinit();
    var lsf_pure = try analyze(&p_pure, &c_pure, .single_threaded, alloc);
    defer lsf_pure.deinit();
    try lsf_pure.verify(&p_pure, &c_pure, alloc);
    try std.testing.expectEqual(@as(u32, 3), lsf_pure.stats.index_store_to_load_forwarded);
    try std.testing.expect(lsf_pure.stats.guards_eliminated >= 4);
}
