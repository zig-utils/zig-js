//! Backend-neutral SSA linear-scan register allocator, parallel-copy phi-edge
//! sequentializer, and precise GC safepoint stack-map planner (#483 / #484 /
//! #470 / #466 / #468 / #1253).
//!
//! Consumes a verified `optimizer.Plan`, `representation.RepresentationPlan`,
//! and `cost_model.CostLayoutPlan` (plus optional `scalar_replacement.ScalarReplacementPlan`)
//! to produce concrete physical locations (GPR/FPR registers or strictly
//! segregated managed vs unboxed spill slots), symbolically verified sequential
//! phi-edge move lists, and exact GC safepoint root bitmaps across all six
//! `backend_contract.TargetAbi` profiles.

const std = @import("std");
const optimizer = @import("optimizer.zig");
const representation = @import("representation.zig");
const cost_model = @import("cost_model.zig");
const scalar_replacement = @import("scalar_replacement.zig");
const escape_analysis = @import("escape_analysis.zig");
const backend_contract = @import("backend_contract.zig");
const bc = @import("../bytecode.zig");
const RuntimeValue = @import("../value.zig").Value;

pub const TargetAbi = backend_contract.TargetAbi;
pub const RegisterClass = representation.RegisterClass;
pub const Representation = representation.Representation;

/// Target ABI register bank descriptor. Every bit in `caller_saved_*` and
/// `callee_saved_*` is an allocatable physical register; reserved registers
/// (SP, FP, LR, platform register x18 on Darwin/Windows AArch64, and the
/// dedicated cycle-breaking scratch registers) are excluded from both masks.
pub const RegBank = struct {
    abi: TargetAbi,
    gpr_caller_saved: u32,
    gpr_callee_saved: u32,
    fpr_caller_saved: u32,
    fpr_callee_saved: u32,
    scratch_gpr: u8,
    scratch_gpr_2: u8,
    scratch_fpr: u8,
    scratch_fpr_2: u8,

    pub fn forAbi(abi: TargetAbi) RegBank {
        return switch (abi) {
            // AAPCS64 / Darwin ARM64 / Windows ARM64:
            // - x0..x15 caller-saved; x16 (IP0) cycle scratch, x17 (IP1) mem-move scratch;
            //   x18 platform-reserved on Darwin & Windows (excluded everywhere for
            //   uniform safety); x19..x28 callee-saved; x29=FP, x30=LR, x31=SP.
            // - v0..v7, v16..v29 caller-saved; v30 mem-move scratch, v31 cycle scratch;
            //   v8..v15 callee-saved (d8..d15).
            .darwin_aarch64, .linux_aarch64, .windows_aarch64 => .{
                .abi = abi,
                .gpr_caller_saved = bitRange(0, 15),
                .gpr_callee_saved = bitRange(19, 28),
                .fpr_caller_saved = bitRange(0, 7) | bitRange(16, 29),
                .fpr_callee_saved = bitRange(8, 15),
                .scratch_gpr = 16,
                .scratch_gpr_2 = 17,
                .scratch_fpr = 31,
                .scratch_fpr_2 = 30,
            },
            // System V AMD64 (Linux & macOS x86-64):
            // - rax(0), rcx(1), rdx(2), rsi(6), rdi(7), r8(8), r9(9) caller-saved.
            // - r11(11) cycle scratch, r10(10) mem-move scratch; rsp(4), rbp(5) reserved.
            // - rbx(3), r12(12), r13(13), r14(14), r15(15) callee-saved.
            // - xmm0..xmm13 caller-saved; xmm14 mem-move scratch, xmm15 cycle scratch; NO callee-saved XMMs.
            .darwin_x86_64, .linux_x86_64 => .{
                .abi = abi,
                .gpr_caller_saved = bitMask(&.{ 0, 1, 2, 6, 7, 8, 9 }),
                .gpr_callee_saved = bitMask(&.{ 3, 12, 13, 14, 15 }),
                .fpr_caller_saved = bitRange(0, 13),
                .fpr_callee_saved = 0,
                .scratch_gpr = 11,
                .scratch_gpr_2 = 10,
                .scratch_fpr = 15,
                .scratch_fpr_2 = 14,
            },
            // Microsoft x64 (Windows x86-64):
            // - rax(0), rcx(1), rdx(2), r8(8), r9(9) caller-saved.
            // - r11(11) cycle scratch, r10(10) mem-move scratch; rsp(4), rbp(5) reserved.
            // - rbx(3), rsi(6), rdi(7), r12(12), r13(13), r14(14), r15(15) callee-saved.
            // - xmm0..xmm3 caller-saved; xmm4 mem-move scratch, xmm5 cycle scratch; xmm6..xmm15 callee-saved!
            .windows_x86_64 => .{
                .abi = abi,
                .gpr_caller_saved = bitMask(&.{ 0, 1, 2, 8, 9 }),
                .gpr_callee_saved = bitMask(&.{ 3, 6, 7, 12, 13, 14, 15 }),
                .fpr_caller_saved = bitRange(0, 3),
                .fpr_callee_saved = bitRange(6, 15),
                .scratch_gpr = 11,
                .scratch_gpr_2 = 10,
                .scratch_fpr = 5,
                .scratch_fpr_2 = 4,
            },
        };
    }

    pub fn callerMask(self: RegBank, class: RegisterClass) u32 {
        return switch (class) {
            .gpr => self.gpr_caller_saved,
            .fpr => self.fpr_caller_saved,
        };
    }

    pub fn calleeMask(self: RegBank, class: RegisterClass) u32 {
        return switch (class) {
            .gpr => self.gpr_callee_saved,
            .fpr => self.fpr_callee_saved,
        };
    }

    pub fn allocatableMask(self: RegBank, class: RegisterClass) u32 {
        return self.callerMask(class) | self.calleeMask(class);
    }

    pub fn scratchReg(self: RegBank, class: RegisterClass) u8 {
        return switch (class) {
            .gpr => self.scratch_gpr,
            .fpr => self.scratch_fpr,
        };
    }

    pub fn memScratchReg(self: RegBank, class: RegisterClass) u8 {
        return switch (class) {
            .gpr => self.scratch_gpr_2,
            .fpr => self.scratch_fpr_2,
        };
    }
};

fn bitRange(lo: u5, hi: u5) u32 {
    var m: u32 = 0;
    var i: u6 = lo;
    while (i <= hi) : (i += 1) {
        m |= @as(u32, 1) << @as(u5, @intCast(i));
    }
    return m;
}

fn bitMask(regs: []const u5) u32 {
    var m: u32 = 0;
    for (regs) |r| m |= @as(u32, 1) << r;
    return m;
}

/// Physical storage location assigned to an SSA value. Managed and unboxed
/// spill slots live in strictly separate frame partitions so GC stack maps
/// never trace raw unboxed numbers and never miss a live managed pointer.
pub const Location = union(enum) {
    unassigned: void,
    gpr: u8,
    fpr: u8,
    managed_spill: u16,
    unboxed_spill: u16,

    pub fn eql(a: Location, b: Location) bool {
        return std.meta.eql(a, b);
    }

    pub fn isRegister(self: Location) bool {
        return self == .gpr or self == .fpr;
    }

    pub fn isSpill(self: Location) bool {
        return self == .managed_spill or self == .unboxed_spill;
    }

    pub fn forReg(class: RegisterClass, reg: u8) Location {
        return switch (class) {
            .gpr => .{ .gpr = reg },
            .fpr => .{ .fpr = reg },
        };
    }
};

pub const LiveInterval = struct {
    value: optimizer.ValueId,
    start: u32,
    end: u32,
    repr: Representation,
    class: RegisterClass,
    needs_gc_root: bool,
    crosses_call: bool,
    weight: u64,
    location: Location = .unassigned,
};

pub const ParallelCopy = struct {
    dst: Location,
    src: Location,
    class: RegisterClass,
    src_repr: Representation = .boxed_managed,
    dst_repr: Representation = .boxed_managed,
};

pub const MoveOp = struct {
    dst: Location,
    src: Location,
    class: RegisterClass,
    conversion: representation.ConversionKind = .none,
};

pub const EdgeMovePlan = struct {
    edge_index: u32,
    from_block: u32,
    to_block: u32,
    first_move: u32,
    move_count: u32,
    cycles_broken: u16,
};

pub const SafepointKind = enum(u8) {
    call_or_effect = 0,
    frame_state = 1,
};

/// Exact GC-root and deopt reconstruction descriptor at a safepoint position.
pub const SafepointMap = struct {
    position: u32,
    block: u32,
    origin: u32,
    kind: SafepointKind,
    frame_state_index: ?u32 = null,
    /// Bitmask of physical GPRs holding live GC-managed values at this point.
    managed_gpr_mask: u32,
    /// Bitmask of managed spill slots `0..63` holding live GC-managed values.
    managed_spill_mask: u64,
    /// Number of managed slots >= 64 live at this safepoint.
    managed_spill_overflow_count: u16,
    /// Slice bounds into `RegAllocPlan.safepoint_overflow_words` for slots >= 64
    /// (word `w` covers slots `64 + 64*w .. 64 + 64*(w+1)`).
    first_overflow_word: u32 = 0,
    overflow_word_count: u16 = 0,
    /// Total live managed values rooted at this safepoint.
    live_managed_count: u16,
    /// Total live unboxed values excluded from GC tracing at this safepoint.
    live_unboxed_count: u16,

    pub fn hasManagedSpillRoot(self: SafepointMap, overflow_words: []const u64, slot: u16) bool {
        if (slot < 64) {
            return (self.managed_spill_mask & (@as(u64, 1) << @as(u6, @intCast(slot)))) != 0;
        }
        const ov_slot = slot - 64;
        const word_idx = ov_slot / 64;
        if (word_idx >= self.overflow_word_count) return false;
        const global_idx = @as(usize, self.first_overflow_word) + word_idx;
        if (global_idx >= overflow_words.len) return false;
        return (overflow_words[global_idx] & (@as(u64, 1) << @as(u6, @intCast(ov_slot % 64)))) != 0;
    }

    pub fn toContractStackMap(self: SafepointMap, native_offset: u32, total_frame_slots: u16) backend_contract.StackMap {
        return .{
            .native_offset = native_offset,
            .frame_slots = total_frame_slots,
            .ref_bitmap = self.managed_spill_mask,
            .managed_gpr_mask = self.managed_gpr_mask,
            .overflow_root_count = self.managed_spill_overflow_count,
        };
    }

    pub fn toContractStackMapStrict(self: SafepointMap, native_offset: u32, total_frame_slots: u16) error{UnsupportedStackMapRoots}!backend_contract.StackMap {
        if (self.managed_gpr_mask != 0 or self.managed_spill_overflow_count != 0)
            return error.UnsupportedStackMapRoots;
        return self.toContractStackMap(native_offset, total_frame_slots);
    }
};

pub const DeoptSlotLocation = struct {
    frame_state_index: u32,
    slot_index: u16,
    value: optimizer.ValueId,
    repr: Representation,
    location: Location,
    needs_boxing_on_deopt: bool,
    scalar_replaced_alloc: ?optimizer.ValueId = null,
};

pub const Stats = struct {
    intervals_allocated: u32 = 0,
    assigned_gpr: u32 = 0,
    assigned_fpr: u32 = 0,
    assigned_callee_saved: u32 = 0,
    spilled_managed: u32 = 0,
    spilled_unboxed: u32 = 0,
    managed_spill_slots: u16 = 0,
    unboxed_spill_slots: u16 = 0,
    used_callee_saved_gpr_mask: u32 = 0,
    used_callee_saved_fpr_mask: u32 = 0,
    safepoint_count: u32 = 0,
    edge_moves_emitted: u32 = 0,
    phi_cycles_broken: u32 = 0,
    deopt_slots_mapped: u32 = 0,
};

pub const VerifyError = error{
    LengthMismatch,
    UnassignedLiveValue,
    RegisterClassMismatch,
    RegisterOutOfBank,
    RegisterInterference,
    SpillPartitionMismatch,
    SpillInterference,
    CallerSavedAcrossCall,
    MissingSafepointRoot,
    UnexpectedUnboxedRoot,
    DuplicateParallelDestination,
    MemoryToMemoryMove,
    ParallelCopySemanticsMismatch,
    InvalidDeoptSlot,
};

pub const RegAllocPlan = struct {
    allocator: std.mem.Allocator,
    abi: TargetAbi,
    bank: RegBank,
    intervals: []LiveInterval,
    node_to_interval: []u32,
    safepoints: []SafepointMap,
    safepoint_overflow_words: []u64 = &.{},
    edge_plans: []EdgeMovePlan,
    edge_moves: []MoveOp,
    deopt_slots: []DeoptSlotLocation,
    stats: Stats,

    pub const no_interval = std.math.maxInt(u32);

    pub fn deinit(self: *RegAllocPlan) void {
        self.allocator.free(self.intervals);
        self.allocator.free(self.node_to_interval);
        self.allocator.free(self.safepoints);
        if (self.safepoint_overflow_words.len > 0) self.allocator.free(self.safepoint_overflow_words);
        self.allocator.free(self.edge_plans);
        self.allocator.free(self.edge_moves);
        self.allocator.free(self.deopt_slots);
        self.* = undefined;
    }

    pub fn locationOf(self: *const RegAllocPlan, id: optimizer.ValueId) Location {
        if (id >= self.node_to_interval.len) return .unassigned;
        const idx = self.node_to_interval[id];
        if (idx == no_interval) return .unassigned;
        return self.intervals[idx].location;
    }

    /// Independent fail-closed verifier proving:
    /// 1. Every live SSA value has a valid location matching its RegisterClass,
    ///    TargetAbi RegBank, and managed-vs-unboxed spill partition.
    /// 2. Zero register or spill-slot interference between any two overlapping
    ///    live intervals.
    /// 3. Zero values held in caller-saved registers across a clobbering call.
    /// 4. Every safepoint's managed GPR/spill bitmap contains EVERY live managed
    ///    value and ZERO unboxed values.
    /// 5. Every phi edge's sequential move sequence symbolically equals the
    ///    exact simultaneous parallel assignment with zero memory-to-memory moves.
    pub fn verify(
        self: *const RegAllocPlan,
        plan: *const optimizer.Plan,
        rep: *const representation.RepresentationPlan,
        allocator: std.mem.Allocator,
    ) (VerifyError || std.mem.Allocator.Error)!void {
        if (self.node_to_interval.len != plan.graph.nodes.len) return error.LengthMismatch;
        if (rep.entries.len != plan.graph.nodes.len) return error.LengthMismatch;

        // 1. Validate every interval's class, bank membership, spill partition, and call safety.
        for (self.intervals) |iv| {
            const entry = rep.entryAt(iv.value);
            if (iv.repr != entry.repr or iv.class != entry.reg_class or iv.needs_gc_root != entry.needs_gc_root) {
                return error.RegisterClassMismatch;
            }
            switch (iv.location) {
                .unassigned => return error.UnassignedLiveValue,
                .gpr => |r| {
                    if (iv.class != .gpr) return error.RegisterClassMismatch;
                    const bit = @as(u32, 1) << @as(u5, @intCast(r));
                    if ((self.bank.allocatableMask(.gpr) & bit) == 0) return error.RegisterOutOfBank;
                    if (iv.crosses_call and (self.bank.calleeMask(.gpr) & bit) == 0) return error.CallerSavedAcrossCall;
                },
                .fpr => |r| {
                    if (iv.class != .fpr) return error.RegisterClassMismatch;
                    const bit = @as(u32, 1) << @as(u5, @intCast(r));
                    if ((self.bank.allocatableMask(.fpr) & bit) == 0) return error.RegisterOutOfBank;
                    if (iv.crosses_call and (self.bank.calleeMask(.fpr) & bit) == 0) return error.CallerSavedAcrossCall;
                },
                .managed_spill => |slot| {
                    if (!iv.needs_gc_root) return error.SpillPartitionMismatch;
                    if (slot >= self.stats.managed_spill_slots) return error.SpillPartitionMismatch;
                },
                .unboxed_spill => |slot| {
                    if (iv.needs_gc_root) return error.SpillPartitionMismatch;
                    if (slot >= self.stats.unboxed_spill_slots) return error.SpillPartitionMismatch;
                },
            }
        }

        // 2. Pairwise non-interference check on all intervals (sorted by start).
        for (self.intervals, 0..) |a, i| {
            if (a.start >= a.end) continue;
            var j = i + 1;
            while (j < self.intervals.len) : (j += 1) {
                const b = self.intervals[j];
                if (b.start >= a.end) break;
                if (b.start >= b.end) continue;
                // Overlapping [a.start, a.end) and [b.start, b.end):
                if (Location.eql(a.location, b.location)) {
                    if (a.location.isRegister()) return error.RegisterInterference;
                    return error.SpillInterference;
                }
            }
        }

        // 3. Verify every safepoint's managed root masks.
        for (self.safepoints) |sp| {
            var expected_gpr: u32 = 0;
            var expected_spill: u64 = 0;
            const inclusive = isInclusiveFrameStateSafepoint(plan, sp.kind, sp.frame_state_index);
            for (self.intervals) |iv| {
                // Non-effect frame-state safepoints (e.g. `.block_entry` where phis
                // start at `block_start[b] == sp.position`) include `iv.start == sp.position`.
                // Pre-effect `.effect` and `.call` safepoints exclude the not-yet-defined
                // output register/spill slot (`iv.start < sp.position`, #183).
                const live_at_sp = if (inclusive)
                    (iv.start <= sp.position and sp.position < iv.end)
                else
                    (iv.start < sp.position and sp.position < iv.end);
                if (!live_at_sp) continue;
                if (sp.kind == .call_or_effect) {
                    switch (iv.location) {
                        .gpr => |r| if ((self.bank.calleeMask(.gpr) & (@as(u32, 1) << @as(u5, @intCast(r)))) == 0) return error.CallerSavedAcrossCall,
                        .fpr => |r| if ((self.bank.calleeMask(.fpr) & (@as(u32, 1) << @as(u5, @intCast(r)))) == 0) return error.CallerSavedAcrossCall,
                        else => {},
                    }
                }
                if (iv.needs_gc_root) {
                    switch (iv.location) {
                        .gpr => |r| expected_gpr |= @as(u32, 1) << @as(u5, @intCast(r)),
                        .managed_spill => |slot| if (slot < 64) {
                            expected_spill |= @as(u64, 1) << @as(u6, @intCast(slot));
                        } else if (!sp.hasManagedSpillRoot(self.safepoint_overflow_words, slot)) {
                            return error.MissingSafepointRoot;
                        },
                        .fpr, .unboxed_spill, .unassigned => return error.MissingSafepointRoot,
                    }
                } else {
                    switch (iv.location) {
                        .gpr => |r| {
                            if ((sp.managed_gpr_mask & (@as(u32, 1) << @as(u5, @intCast(r)))) != 0) {
                                return error.UnexpectedUnboxedRoot;
                            }
                        },
                        .managed_spill => return error.SpillPartitionMismatch,
                        else => {},
                    }
                }
            }
            if ((sp.managed_gpr_mask & expected_gpr) != expected_gpr) return error.MissingSafepointRoot;
            if ((sp.managed_spill_mask & expected_spill) != expected_spill) return error.MissingSafepointRoot;
        }

        // 4. Symbolically verify every phi edge's parallel-copy sequentialization.
        for (self.edge_plans) |ep| {
            const edge = plan.graph.edges[ep.edge_index];
            var copies: std.ArrayListUnmanaged(ParallelCopy) = .empty;
            defer copies.deinit(allocator);
            try collectEdgeCopies(plan, self, edge, &copies, allocator);
            const moves = self.edge_moves[ep.first_move .. ep.first_move + ep.move_count];
            try verifyParallelCopyMoves(copies.items, moves, self.bank, allocator);
        }

        // 5. Verify deopt slot records match FrameStates and locations.
        for (self.deopt_slots) |ds| {
            if (ds.frame_state_index >= plan.graph.frame_states.len) return error.InvalidDeoptSlot;
            if (ds.value >= plan.graph.nodes.len) return error.InvalidDeoptSlot;
            if (!Location.eql(ds.location, self.locationOf(ds.value))) return error.InvalidDeoptSlot;
            if (ds.needs_boxing_on_deopt != ds.repr.isUnboxed()) return error.InvalidDeoptSlot;
        }
    }
};

/// Classify whether an SSA node represents a GC safepoint / call boundary that
/// clobbers caller-saved registers and requires precise managed-root bitmaps.
pub fn isSafepointNode(node: optimizer.ValueNode) bool {
    if (node.may_have_effect) return true;
    return switch (node.kind) {
        // Both AArch64 and x86-64 backends emit C-ABI helper calls for `.mod`
        // (fmod slow path) and `.branch_predicate` (ToBoolean), clobbering
        // caller-saved registers.
        .mod,
        .branch_predicate,
        .new_object,
        .new_array,
        .make_closure,
        .init_prop,
        .array_append,
        .array_append_hole,
        .get_prop,
        .set_prop,
        .get_index,
        .set_index,
        .in_op,
        .instance_of,
        .private_in,
        .load_var,
        .load_var_or_undef,
        .store_var,
        .def_var,
        .def_lex,
        .init_declarations,
        .copy_annex_b,
        .load_capture,
        .store_capture,
        .resolve_binding_ref,
        .load_binding_ref,
        .clear_binding_ref,
        .store_binding_ref,
        .enum_keys,
        .enum_next,
        .enum_end_completion,
        .eval_class,
        .prepare_class_heritage,
        .prepare_class_private_environment,
        .iter_of_record,
        .iter_step,
        .iter_materialize,
        .load_managed_constant,
        .interpreter_value,
        => true,
        else => false,
    };
}

fn locationRegisterClass(loc: Location, fallback: RegisterClass) RegisterClass {
    return switch (loc) {
        .gpr => .gpr,
        .fpr => .fpr,
        else => fallback,
    };
}

/// Sequentialize an arbitrary set of simultaneous parallel copies `(dst <- src)`
/// into an equivalent ordered list of moves using the target bank's scratch
/// register to break cycles and split memory-to-memory copies.
pub fn resolveParallelCopies(
    copies: []const ParallelCopy,
    bank: RegBank,
    out_moves: *std.ArrayListUnmanaged(MoveOp),
    allocator: std.mem.Allocator,
) (VerifyError || std.mem.Allocator.Error)!u16 {
    // Reject duplicate destinations fail-closed.
    for (copies, 0..) |a, i| {
        for (copies[i + 1 ..]) |b| {
            if (Location.eql(a.dst, b.dst)) return error.DuplicateParallelDestination;
        }
    }

    var pending: std.ArrayListUnmanaged(ParallelCopy) = .empty;
    defer pending.deinit(allocator);
    for (copies) |c| {
        const conv = representation.conversionBetween(c.src_repr, c.dst_repr);
        if (!Location.eql(c.dst, c.src) or conv != .none) {
            try pending.append(allocator, c);
        }
    }

    var cycles_broken: u16 = 0;
    while (pending.items.len > 0) {
        // 1. Prefer any copy whose `dst` is not currently read as a `src`.
        var ready_idx: ?usize = null;
        for (pending.items, 0..) |cand, i| {
            var is_needed_src = false;
            for (pending.items, 0..) |other, j| {
                if (i == j) continue;
                if (Location.eql(cand.dst, other.src)) {
                    is_needed_src = true;
                    break;
                }
            }
            if (!is_needed_src) {
                ready_idx = i;
                break;
            }
        }

        if (ready_idx) |idx| {
            const c = pending.orderedRemove(idx);
            const conv = representation.conversionBetween(c.src_repr, c.dst_repr);
            const src_class = locationRegisterClass(c.src, c.src_repr.registerClass());
            const dst_class = locationRegisterClass(c.dst, c.class);
            try emitNonMemToMemMove(c.dst, c.src, src_class, dst_class, conv, bank, out_moves, allocator);
            continue;
        }

        // 2. Pure cycle: every remaining `dst` is also a `src`. Save `p[0].src`
        // into the *source* location's register-class scratch (never moving a GPR
        // into an FPR scratch or vice versa) and rewrite reads of `p[0].src`.
        const c = pending.items[0];
        const src_class = locationRegisterClass(c.src, c.src_repr.registerClass());
        const scratch = Location.forReg(src_class, bank.scratchReg(src_class));
        try out_moves.append(allocator, .{ .dst = scratch, .src = c.src, .class = src_class, .conversion = .none });
        const saved_src = c.src;
        for (pending.items) |*p| {
            if (Location.eql(p.src, saved_src)) {
                p.src = scratch;
            }
        }
        cycles_broken +|= 1;
    }

    return cycles_broken;
}

fn emitNonMemToMemMove(
    dst: Location,
    src: Location,
    src_class: RegisterClass,
    dst_class: RegisterClass,
    conversion: representation.ConversionKind,
    bank: RegBank,
    out_moves: *std.ArrayListUnmanaged(MoveOp),
    allocator: std.mem.Allocator,
) std.mem.Allocator.Error!void {
    if (dst.isSpill() and src.isSpill()) {
        // Use dedicated mem-to-mem bounce register in the source bank so an
        // in-flight cycle-breaker register (`scratchReg`) is never clobbered
        // mid-cycle and any representation conversion happens on the bounce->dst step.
        const bounce = Location.forReg(src_class, bank.memScratchReg(src_class));
        try out_moves.append(allocator, .{ .dst = bounce, .src = src, .class = src_class, .conversion = .none });
        try out_moves.append(allocator, .{ .dst = dst, .src = bounce, .class = dst_class, .conversion = conversion });
    } else {
        try out_moves.append(allocator, .{ .dst = dst, .src = src, .class = dst_class, .conversion = conversion });
    }
}

/// Independent symbolic evaluator proving that executing `moves` sequentially
/// transforms every location into the exact simultaneous parallel-copy result,
/// and never emits a memory-to-memory move or clobbers an unreserved scratch.
pub fn verifyParallelCopyMoves(
    copies: []const ParallelCopy,
    moves: []const MoveOp,
    bank: RegBank,
    allocator: std.mem.Allocator,
) (VerifyError || std.mem.Allocator.Error)!void {
    // Reject duplicate destinations and memory-to-memory moves.
    for (copies, 0..) |a, i| {
        for (copies[i + 1 ..]) |b| {
            if (Location.eql(a.dst, b.dst)) return error.DuplicateParallelDestination;
        }
    }
    for (moves) |m| {
        if (m.dst.isSpill() and m.src.isSpill()) return error.MemoryToMemoryMove;
        if (m.conversion == .none) {
            if ((m.dst == .gpr and m.src == .fpr) or (m.dst == .fpr and m.src == .gpr))
                return error.RegisterClassMismatch;
        }
    }

    // Collect all referenced locations into a small dense table and give each
    // initial location a distinct symbolic token `tok = index + 1`.
    var locs: std.ArrayListUnmanaged(Location) = .empty;
    defer locs.deinit(allocator);

    const internLoc = struct {
        fn call(list: *std.ArrayListUnmanaged(Location), alloc: std.mem.Allocator, loc: Location) !usize {
            for (list.items, 0..) |existing, idx| {
                if (Location.eql(existing, loc)) return idx;
            }
            const idx = list.items.len;
            try list.append(alloc, loc);
            return idx;
        }
    }.call;

    _ = try internLoc(&locs, allocator, Location.forReg(.gpr, bank.scratch_gpr));
    _ = try internLoc(&locs, allocator, Location.forReg(.gpr, bank.scratch_gpr_2));
    _ = try internLoc(&locs, allocator, Location.forReg(.fpr, bank.scratch_fpr));
    _ = try internLoc(&locs, allocator, Location.forReg(.fpr, bank.scratch_fpr_2));
    for (copies) |c| {
        _ = try internLoc(&locs, allocator, c.dst);
        _ = try internLoc(&locs, allocator, c.src);
    }
    for (moves) |m| {
        _ = try internLoc(&locs, allocator, m.dst);
        _ = try internLoc(&locs, allocator, m.src);
    }

    const state = try allocator.alloc(u32, locs.items.len);
    defer allocator.free(state);
    for (state, 0..) |*s, idx| s.* = @intCast(idx + 1);

    // Execute sequential moves.
    for (moves) |m| {
        const dst_idx = try internLoc(&locs, allocator, m.dst);
        const src_idx = try internLoc(&locs, allocator, m.src);
        state[dst_idx] = state[src_idx];
    }

    // Verify every parallel copy destination holds the initial token of its source.
    for (copies) |c| {
        const dst_idx = try internLoc(&locs, allocator, c.dst);
        const src_idx = try internLoc(&locs, allocator, c.src);
        const expected_token: u32 = @intCast(src_idx + 1);
        if (state[dst_idx] != expected_token) {
            return error.ParallelCopySemanticsMismatch;
        }
    }
}

fn collectEdgeCopies(
    plan: *const optimizer.Plan,
    alloc_plan: *const RegAllocPlan,
    edge: optimizer.Edge,
    out: *std.ArrayListUnmanaged(ParallelCopy),
    allocator: std.mem.Allocator,
) std.mem.Allocator.Error!void {
    if (edge.argument_count == 0) return;
    // Collect target block's `.block_argument` nodes in definition order.
    var param_idx: u32 = 0;
    for (plan.graph.nodes) |node| {
        if (node.block == edge.to and node.kind == .block_argument) {
            if (param_idx >= edge.argument_count) break;
            const src_id = plan.graph.edge_arguments[edge.first_argument + param_idx];
            param_idx += 1;
            const dst_loc = alloc_plan.locationOf(node.id);
            const src_loc = alloc_plan.locationOf(src_id);
            if (dst_loc == .unassigned or src_loc == .unassigned) continue;
            const iv_idx = alloc_plan.node_to_interval[node.id];
            const src_iv_idx = alloc_plan.node_to_interval[src_id];
            const class = alloc_plan.intervals[iv_idx].class;
            const dst_repr = alloc_plan.intervals[iv_idx].repr;
            const src_repr = if (src_iv_idx != RegAllocPlan.no_interval) alloc_plan.intervals[src_iv_idx].repr else dst_repr;
            try out.append(allocator, .{
                .dst = dst_loc,
                .src = src_loc,
                .class = class,
                .src_repr = src_repr,
                .dst_repr = dst_repr,
            });
        }
    }
}

/// Allocate physical registers, segregated managed/unboxed spill slots,
/// parallel-copy edge moves, and precise safepoint stack maps for `plan`.
pub fn allocate(
    plan: *const optimizer.Plan,
    rep: *const representation.RepresentationPlan,
    cost: ?*const cost_model.CostLayoutPlan,
    sra: ?*const scalar_replacement.ScalarReplacementPlan,
    abi: TargetAbi,
    allocator: std.mem.Allocator,
) std.mem.Allocator.Error!RegAllocPlan {
    const bank = RegBank.forAbi(abi);
    const n_blocks = plan.blocks.len;
    const n_nodes = plan.graph.nodes.len;

    const node_to_interval = try allocator.alloc(u32, n_nodes);
    errdefer allocator.free(node_to_interval);
    @memset(node_to_interval, RegAllocPlan.no_interval);

    if (n_blocks == 0 or n_nodes == 0) {
        return .{
            .allocator = allocator,
            .abi = abi,
            .bank = bank,
            .intervals = try allocator.alloc(LiveInterval, 0),
            .node_to_interval = node_to_interval,
            .safepoints = try allocator.alloc(SafepointMap, 0),
            .edge_plans = try allocator.alloc(EdgeMovePlan, 0),
            .edge_moves = try allocator.alloc(MoveOp, 0),
            .deopt_slots = try allocator.alloc(DeoptSlotLocation, 0),
            .stats = .{},
        };
    }

    // ---- 1. Compute RPO block ordering and linear instruction positions -----
    const rpo_order = try computeRpoOrder(plan, allocator);
    defer allocator.free(rpo_order);

    const block_start = try allocator.alloc(u32, n_blocks);
    defer allocator.free(block_start);
    const block_end = try allocator.alloc(u32, n_blocks);
    defer allocator.free(block_end);
    const node_pos = try allocator.alloc(u32, n_nodes);
    defer allocator.free(node_pos);
    @memset(node_pos, 0);

    var cursor: u32 = 2;
    for (rpo_order) |b_id| {
        block_start[b_id] = cursor;
        cursor += 2;
        for (plan.graph.nodes) |node| {
            if (node.block != b_id) continue;
            if (node.kind == .block_argument) {
                node_pos[node.id] = block_start[b_id];
            } else {
                node_pos[node.id] = cursor;
                cursor += 2;
            }
        }
        block_end[b_id] = cursor;
        cursor += 2;
    }

    // ---- 2. Backward SSA liveness dataflow (handles loops & back-edges) -----
    const words = (n_nodes + 63) / 64;
    const live_in = try allocator.alloc(u64, n_blocks * words);
    defer allocator.free(live_in);
    @memset(live_in, 0);
    const live_out = try allocator.alloc(u64, n_blocks * words);
    defer allocator.free(live_out);
    @memset(live_out, 0);
    const block_uses = try allocator.alloc(u64, n_blocks * words);
    defer allocator.free(block_uses);
    @memset(block_uses, 0);
    const edge_uses = try allocator.alloc(u64, n_blocks * words);
    defer allocator.free(edge_uses);
    @memset(edge_uses, 0);
    const phi_defs = try allocator.alloc(u64, n_blocks * words);
    defer allocator.free(phi_defs);
    @memset(phi_defs, 0);
    const non_phi_defs = try allocator.alloc(u64, n_blocks * words);
    defer allocator.free(non_phi_defs);
    @memset(non_phi_defs, 0);

    const setBit = struct {
        inline fn call(buf: []u64, stride: usize, max_blocks: usize, b: u32, id: optimizer.ValueId) void {
            if (b >= max_blocks or id == optimizer.ValueNode.none) return;
            const base = @as(usize, b) * stride;
            buf[base + (id / 64)] |= @as(u64, 1) << @as(u6, @intCast(id % 64));
        }
    }.call;

    for (plan.graph.nodes) |node| {
        if (node.kind == .block_argument) {
            setBit(phi_defs, words, n_blocks, node.block, node.id);
        } else {
            setBit(non_phi_defs, words, n_blocks, node.block, node.id);
        }
        setBit(block_uses, words, n_blocks, node.block, node.lhs);
        setBit(block_uses, words, n_blocks, node.block, node.rhs);
        setBit(block_uses, words, n_blocks, node.block, node.third);
    }
    for (plan.graph.returns) |ret| setBit(block_uses, words, n_blocks, ret.block, ret.value);
    for (plan.graph.branches) |br| setBit(block_uses, words, n_blocks, br.block, br.condition);
    for (plan.graph.frame_states) |fs| {
        const slice = plan.graph.frame_state_values[fs.first_value .. fs.first_value + fs.local_count + fs.stack_count];
        for (slice) |v| setBit(block_uses, words, n_blocks, fs.block, v);
    }
    for (plan.graph.edges) |edge| {
        const args = plan.graph.edge_arguments[edge.first_argument .. edge.first_argument + edge.argument_count];
        for (args) |arg| setBit(edge_uses, words, n_blocks, edge.from, arg);
    }

    // Pre-index outgoing normal + exceptional edges per block (CSC) so the
    // liveness fixpoint avoids O(E) inner scans and preserves values live into
    // catch/finally handlers.
    const out_off = try allocator.alloc(usize, n_blocks + 1);
    defer allocator.free(out_off);
    @memset(out_off, 0);
    for (plan.graph.edges) |edge| {
        if (edge.from < n_blocks and edge.to < n_blocks) out_off[edge.from + 1] += 1;
    }
    for (plan.graph.exceptional_targets) |et| {
        if (et.block < n_blocks and et.target < n_blocks) out_off[et.block + 1] += 1;
    }
    for (1..n_blocks + 1) |i| out_off[i] += out_off[i - 1];
    const out_succs = try allocator.alloc(u32, out_off[n_blocks]);
    defer allocator.free(out_succs);
    const out_cur = try allocator.dupe(usize, out_off[0..n_blocks]);
    defer allocator.free(out_cur);
    for (plan.graph.edges) |edge| {
        if (edge.from < n_blocks and edge.to < n_blocks) {
            out_succs[out_cur[edge.from]] = edge.to;
            out_cur[edge.from] += 1;
        }
    }
    for (plan.graph.exceptional_targets) |et| {
        if (et.block < n_blocks and et.target < n_blocks) {
            out_succs[out_cur[et.block]] = et.target;
            out_cur[et.block] += 1;
        }
    }

    var changed = true;
    while (changed) {
        changed = false;
        var ri = rpo_order.len;
        while (ri > 0) {
            ri -= 1;
            const b = rpo_order[ri];
            const b_off = @as(usize, b) * words;
            const extra_succs = out_succs[out_off[b]..out_off[b + 1]];

            // live_out[b] = edge_uses[b] U union_{succ} (live_in[succ] \ phi_defs[succ])
            for (0..words) |w| {
                var out_w = edge_uses[b_off + w];
                const blk = plan.blocks[b];
                for (0..blk.successor_count) |si| {
                    const succ = blk.successors[si];
                    if (succ == optimizer.Block.none or succ >= n_blocks) continue;
                    const s_off = @as(usize, succ) * words;
                    out_w |= live_in[s_off + w] & ~phi_defs[s_off + w];
                }
                for (extra_succs) |succ| {
                    const s_off = @as(usize, succ) * words;
                    out_w |= live_in[s_off + w] & ~phi_defs[s_off + w];
                }
                if (out_w != live_out[b_off + w]) {
                    live_out[b_off + w] = out_w;
                    changed = true;
                }
                // live_in[b] = (uses[b] U live_out[b]) \ non_phi_defs[b]
                const in_w = (block_uses[b_off + w] | out_w) & ~non_phi_defs[b_off + w];
                if (in_w != live_in[b_off + w]) {
                    live_in[b_off + w] = in_w;
                    changed = true;
                }
            }
        }
    }

    // ---- 3. Build single-range live intervals and safepoint list ------------
    const iv_start = try allocator.alloc(u32, n_nodes);
    defer allocator.free(iv_start);
    const iv_end = try allocator.alloc(u32, n_nodes);
    defer allocator.free(iv_end);
    for (plan.graph.nodes) |node| {
        const is_pure_const = switch (node.kind) {
            .constant, .undefined, .null, .true, .false => true,
            else => false,
        };
        if (is_pure_const) {
            // Defer pure constant live intervals to their first use instead of
            // pinning them from position 0 across earlier call safepoints.
            iv_start[node.id] = std.math.maxInt(u32);
            iv_end[node.id] = 0;
        } else {
            iv_start[node.id] = node_pos[node.id];
            iv_end[node.id] = node_pos[node.id] + 1;
        }
    }

    const extendEnd = struct {
        inline fn call(starts: []u32, ends: []u32, id: optimizer.ValueId, pos: u32) void {
            if (id == optimizer.ValueNode.none) return;
            if (pos > ends[id]) ends[id] = pos;
            if (pos < starts[id]) starts[id] = pos;
        }
    }.call;

    // Extend intervals for direct uses inside blocks. For call/effect safepoint
    // nodes, extend managed inputs to `p + 1` so last-use managed call arguments
    // stay rooted across the safepoint.
    for (plan.graph.nodes) |node| {
        const p = node_pos[node.id];
        const is_sp = isSafepointNode(node);
        for ([_]optimizer.ValueId{ node.lhs, node.rhs, node.third }) |op_id| {
            if (op_id == optimizer.ValueNode.none) continue;
            const use_end: u32 = if (is_sp and op_id < n_nodes and rep.entryAt(op_id).repr.needsGcRoot()) p + 1 else p;
            extendEnd(iv_start, iv_end, op_id, use_end);
        }
    }
    for (plan.graph.returns) |ret| {
        const p: u32 = if (ret.block < n_blocks) block_end[ret.block] else 0;
        extendEnd(iv_start, iv_end, ret.value, p);
    }
    for (plan.graph.branches) |br| {
        const p: u32 = if (br.block < n_blocks) block_end[br.block] else 0;
        extendEnd(iv_start, iv_end, br.condition, p);
    }
    for (plan.graph.edges) |edge| {
        const edge_pos: u32 = if (edge.from < n_blocks) block_end[edge.from] else if (edge.to < n_blocks) block_start[edge.to] else 0;
        const args = plan.graph.edge_arguments[edge.first_argument .. edge.first_argument + edge.argument_count];
        for (args) |arg| extendEnd(iv_start, iv_end, arg, edge_pos);
    }
    for (plan.graph.frame_states) |fs| {
        const fs_pos = frameStatePosition(plan, fs, block_start, block_end, node_pos);
        const slice = plan.graph.frame_state_values[fs.first_value .. fs.first_value + fs.local_count + fs.stack_count];
        for (slice) |v| extendEnd(iv_start, iv_end, v, fs_pos + 1);
    }
    // Normalize any unreferenced pure constant interval to its nominal position.
    for (plan.graph.nodes) |node| {
        if (iv_start[node.id] > iv_end[node.id]) {
            iv_start[node.id] = node_pos[node.id];
            iv_end[node.id] = node_pos[node.id] + 1;
        }
    }

    // Extend intervals for cross-block & back-edge live_out sets.
    for (0..n_blocks) |bi| {
        const b: u32 = @intCast(bi);
        const b_off = bi * words;
        for (0..words) |w| {
            var bits = live_out[b_off + w];
            while (bits != 0) {
                const tz = @ctz(bits);
                const id: optimizer.ValueId = @intCast(w * 64 + tz);
                if (id < n_nodes) {
                    extendEnd(iv_start, iv_end, id, block_end[b]);
                }
                bits &= bits - 1;
            }
        }
    }

    // Collect safepoint positions (clobbering nodes + FrameStates).
    const RawSafepoint = struct {
        pos: u32,
        block: u32,
        origin: u32,
        kind: SafepointKind,
        fs_index: ?u32,
    };
    var raw_safepoints: std.ArrayListUnmanaged(RawSafepoint) = .empty;
    defer raw_safepoints.deinit(allocator);

    for (plan.graph.nodes) |node| {
        if (isSafepointNode(node)) {
            try raw_safepoints.append(allocator, .{
                .pos = node_pos[node.id],
                .block = node.block,
                .origin = node.origin,
                .kind = .call_or_effect,
                .fs_index = null,
            });
        }
    }
    for (plan.graph.frame_states, 0..) |fs, fi| {
        const fs_pos = frameStatePosition(plan, fs, block_start, block_end, node_pos);
        try raw_safepoints.append(allocator, .{
            .pos = fs_pos,
            .block = fs.block,
            .origin = fs.origin,
            .kind = .frame_state,
            .fs_index = @intCast(fi),
        });
    }
    std.mem.sort(RawSafepoint, raw_safepoints.items, {}, struct {
        fn lessThan(_: void, a: RawSafepoint, b: RawSafepoint) bool {
            if (a.pos != b.pos) return a.pos < b.pos;
            return @intFromEnum(a.kind) < @intFromEnum(b.kind);
        }
    }.lessThan);

    // Build LiveInterval array sorted by (start, end, value).
    const intervals = try allocator.alloc(LiveInterval, n_nodes);
    errdefer allocator.free(intervals);

    for (plan.graph.nodes, 0..) |node, i| {
        const entry = rep.entryAt(node.id);
        const start = iv_start[node.id];
        const end = iv_end[node.id];
        var crosses_call = false;
        for (raw_safepoints.items) |sp| {
            if (sp.kind == .call_or_effect and start < sp.pos and sp.pos < end) {
                crosses_call = true;
                break;
            }
        }
        const block_weight: u64 = if (cost) |cm| blk: {
            if (node.block < cm.block_metrics.len) {
                const freq = cm.block_metrics[node.block].frequency;
                const clamped = if (std.math.isFinite(freq) and freq > 0.0) @min(freq * 100.0, 1e12) else 1.0;
                break :blk @max(@as(u64, 1), @as(u64, @intFromFloat(clamped)));
            }
            break :blk 1;
        } else 1;
        intervals[i] = .{
            .value = node.id,
            .start = start,
            .end = end,
            .repr = entry.repr,
            .class = entry.reg_class,
            .needs_gc_root = entry.needs_gc_root,
            .crosses_call = crosses_call,
            .weight = block_weight,
            .location = .unassigned,
        };
    }

    std.mem.sort(LiveInterval, intervals, {}, struct {
        fn lessThan(_: void, a: LiveInterval, b: LiveInterval) bool {
            if (a.start != b.start) return a.start < b.start;
            if (a.end != b.end) return a.end < b.end;
            return a.value < b.value;
        }
    }.lessThan);

    for (intervals, 0..) |iv, idx| {
        node_to_interval[iv.value] = @intCast(idx);
    }

    // ---- 4. Linear-scan allocation with segregated managed/unboxed spills ---
    var stats: Stats = .{};
    var active_gpr: std.ArrayListUnmanaged(usize) = .empty;
    defer active_gpr.deinit(allocator);
    var active_fpr: std.ArrayListUnmanaged(usize) = .empty;
    defer active_fpr.deinit(allocator);
    // Track the maximum `end` of any interval assigned to each spill slot so
    // evicted victims (`victim.start < cur_start`) never reuse an expired slot
    // whose previous occupant still overlapped `[victim.start, victim.end)`.
    var managed_slot_free_at: std.ArrayListUnmanaged(u32) = .empty;
    defer managed_slot_free_at.deinit(allocator);
    var unboxed_slot_free_at: std.ArrayListUnmanaged(u32) = .empty;
    defer unboxed_slot_free_at.deinit(allocator);

    var free_gpr_mask: u32 = bank.allocatableMask(.gpr);
    var free_fpr_mask: u32 = bank.allocatableMask(.fpr);

    const expireActive = struct {
        fn expireRegs(
            active: *std.ArrayListUnmanaged(usize),
            free_mask: *u32,
            all_intervals: []const LiveInterval,
            cur_start: u32,
        ) void {
            var i: usize = 0;
            while (i < active.items.len) {
                const iv = all_intervals[active.items[i]];
                if (iv.end <= cur_start) {
                    const reg: u8 = switch (iv.location) {
                        .gpr => |r| r,
                        .fpr => |r| r,
                        else => unreachable,
                    };
                    free_mask.* |= @as(u32, 1) << @as(u5, @intCast(reg));
                    _ = active.swapRemove(i);
                } else {
                    i += 1;
                }
            }
        }
    };

    const allocSpillSlot = struct {
        fn call(
            alloc: std.mem.Allocator,
            needs_gc_root: bool,
            target_start: u32,
            target_end: u32,
            managed_free_at: *std.ArrayListUnmanaged(u32),
            unboxed_free_at: *std.ArrayListUnmanaged(u32),
            st: *Stats,
        ) std.mem.Allocator.Error!Location {
            const table = if (needs_gc_root) managed_free_at else unboxed_free_at;
            for (table.items, 0..) |*free_at, slot_i| {
                if (free_at.* <= target_start) {
                    free_at.* = target_end;
                    const slot: u16 = @intCast(slot_i);
                    return if (needs_gc_root) .{ .managed_spill = slot } else .{ .unboxed_spill = slot };
                }
            }
            const slot: u16 = @intCast(table.items.len);
            try table.append(alloc, target_end);
            if (needs_gc_root) {
                st.managed_spill_slots = @intCast(table.items.len);
                return .{ .managed_spill = slot };
            } else {
                st.unboxed_spill_slots = @intCast(table.items.len);
                return .{ .unboxed_spill = slot };
            }
        }
    }.call;

    for (intervals, 0..) |*iv, idx| {
        expireActive.expireRegs(&active_gpr, &free_gpr_mask, intervals, iv.start);
        expireActive.expireRegs(&active_fpr, &free_fpr_mask, intervals, iv.start);

        const active_list = if (iv.class == .gpr) &active_gpr else &active_fpr;
        const free_mask = if (iv.class == .gpr) &free_gpr_mask else &free_fpr_mask;

        // If interval crosses a clobbering call, restrict strictly to callee-saved regs.
        // Otherwise prefer caller-saved regs first to avoid prologue save/restore cost.
        const callee_avail = free_mask.* & bank.calleeMask(iv.class);
        const caller_avail = free_mask.* & bank.callerMask(iv.class);
        const chosen_mask: u32 = if (iv.crosses_call)
            callee_avail
        else if (caller_avail != 0)
            caller_avail
        else
            callee_avail;

        if (chosen_mask != 0) {
            const reg: u8 = @intCast(@ctz(chosen_mask));
            free_mask.* &= ~(@as(u32, 1) << @as(u5, @intCast(reg)));
            iv.location = Location.forReg(iv.class, reg);
            try active_list.append(allocator, idx);
        } else {
            // Try spilling a lower-weight or further-ending active interval in an
            // eligible register (preserving call-crossing constraints!).
            var victim_pos: ?usize = null;
            for (active_list.items, 0..) |act_idx, pos| {
                const act = intervals[act_idx];
                const act_reg: u8 = switch (act.location) {
                    .gpr => |r| r,
                    .fpr => |r| r,
                    else => unreachable,
                };
                const act_bit = @as(u32, 1) << @as(u5, @intCast(act_reg));
                if (iv.crosses_call and (bank.calleeMask(iv.class) & act_bit) == 0) continue;
                const better_victim = if (victim_pos) |vp| blk: {
                    const prev = intervals[active_list.items[vp]];
                    if (act.weight != prev.weight) break :blk act.weight < prev.weight;
                    break :blk act.end > prev.end;
                } else (act.weight < iv.weight or (act.weight == iv.weight and act.end > iv.end));
                if (better_victim) victim_pos = pos;
            }

            if (victim_pos) |vp| {
                const victim_idx = active_list.swapRemove(vp);
                const freed_loc = intervals[victim_idx].location;
                // Reassign victim to a non-overlapping segregated spill slot.
                intervals[victim_idx].location = try allocSpillSlot(
                    allocator,
                    intervals[victim_idx].needs_gc_root,
                    intervals[victim_idx].start,
                    intervals[victim_idx].end,
                    &managed_slot_free_at,
                    &unboxed_slot_free_at,
                    &stats,
                );
                iv.location = freed_loc;
                try active_list.append(allocator, idx);
            } else {
                // Spill current interval directly into its segregated spill partition.
                iv.location = try allocSpillSlot(
                    allocator,
                    iv.needs_gc_root,
                    iv.start,
                    iv.end,
                    &managed_slot_free_at,
                    &unboxed_slot_free_at,
                    &stats,
                );
            }
        }
    }

    // Tally final assignment statistics.
    stats.intervals_allocated = @intCast(intervals.len);
    for (intervals) |iv| {
        switch (iv.location) {
            .gpr => |r| {
                stats.assigned_gpr += 1;
                const bit = @as(u32, 1) << @as(u5, @intCast(r));
                if ((bank.calleeMask(.gpr) & bit) != 0) {
                    stats.assigned_callee_saved += 1;
                    stats.used_callee_saved_gpr_mask |= bit;
                }
            },
            .fpr => |r| {
                stats.assigned_fpr += 1;
                const bit = @as(u32, 1) << @as(u5, @intCast(r));
                if ((bank.calleeMask(.fpr) & bit) != 0) {
                    stats.assigned_callee_saved += 1;
                    stats.used_callee_saved_fpr_mask |= bit;
                }
            },
            .managed_spill => stats.spilled_managed += 1,
            .unboxed_spill => stats.spilled_unboxed += 1,
            .unassigned => {},
        }
    }

    // ---- 5. Emit precise GC safepoint maps ----------------------------------
    const safepoints = try allocator.alloc(SafepointMap, raw_safepoints.items.len);
    errdefer allocator.free(safepoints);
    var safepoint_overflow_words: std.ArrayListUnmanaged(u64) = .empty;
    errdefer safepoint_overflow_words.deinit(allocator);
    for (raw_safepoints.items, 0..) |rsp, si| {
        var gpr_mask: u32 = 0;
        var spill_mask: u64 = 0;
        var spill_overflow: u16 = 0;
        var max_overflow_slot: u16 = 0;
        var live_managed: u16 = 0;
        var live_unboxed: u16 = 0;
        const inclusive = isInclusiveFrameStateSafepoint(plan, rsp.kind, rsp.fs_index);
        for (intervals) |iv| {
            const live_at_sp = if (inclusive)
                (iv.start <= rsp.pos and rsp.pos < iv.end)
            else
                (iv.start < rsp.pos and rsp.pos < iv.end);
            if (!live_at_sp) continue;
            if (iv.needs_gc_root) {
                live_managed +|= 1;
                switch (iv.location) {
                    .gpr => |r| gpr_mask |= @as(u32, 1) << @as(u5, @intCast(r)),
                    .managed_spill => |slot| {
                        if (slot < 64) {
                            spill_mask |= @as(u64, 1) << @as(u6, @intCast(slot));
                        } else {
                            spill_overflow +|= 1;
                            max_overflow_slot = @max(max_overflow_slot, slot);
                        }
                    },
                    else => {},
                }
            } else {
                live_unboxed +|= 1;
            }
        }
        var first_ov_word: u32 = 0;
        var ov_word_count: u16 = 0;
        if (spill_overflow > 0) {
            first_ov_word = @intCast(safepoint_overflow_words.items.len);
            ov_word_count = @intCast((max_overflow_slot - 64) / 64 + 1);
            try safepoint_overflow_words.appendNTimes(allocator, 0, ov_word_count);
            for (intervals) |iv| {
                const live_at_sp = if (inclusive)
                    (iv.start <= rsp.pos and rsp.pos < iv.end)
                else
                    (iv.start < rsp.pos and rsp.pos < iv.end);
                if (!live_at_sp or !iv.needs_gc_root) continue;
                if (iv.location == .managed_spill and iv.location.managed_spill >= 64) {
                    const ov = iv.location.managed_spill - 64;
                    safepoint_overflow_words.items[@as(usize, first_ov_word) + ov / 64] |=
                        @as(u64, 1) << @as(u6, @intCast(ov % 64));
                }
            }
        }
        safepoints[si] = .{
            .position = rsp.pos,
            .block = rsp.block,
            .origin = rsp.origin,
            .kind = rsp.kind,
            .frame_state_index = rsp.fs_index,
            .managed_gpr_mask = gpr_mask,
            .managed_spill_mask = spill_mask,
            .managed_spill_overflow_count = spill_overflow,
            .first_overflow_word = first_ov_word,
            .overflow_word_count = ov_word_count,
            .live_managed_count = live_managed,
            .live_unboxed_count = live_unboxed,
        };
    }
    stats.safepoint_count = @intCast(safepoints.len);

    // ---- 6. Resolve SSA phi-edge parallel copies ----------------------------
    var edge_plans: std.ArrayListUnmanaged(EdgeMovePlan) = .empty;
    errdefer edge_plans.deinit(allocator);
    var edge_moves: std.ArrayListUnmanaged(MoveOp) = .empty;
    errdefer edge_moves.deinit(allocator);

    // Temporary partial plan view for `collectEdgeCopies`.
    const partial_view = RegAllocPlan{
        .allocator = allocator,
        .abi = abi,
        .bank = bank,
        .intervals = intervals,
        .node_to_interval = node_to_interval,
        .safepoints = safepoints,
        .edge_plans = &.{},
        .edge_moves = &.{},
        .deopt_slots = &.{},
        .stats = stats,
    };

    var copies_buf: std.ArrayListUnmanaged(ParallelCopy) = .empty;
    defer copies_buf.deinit(allocator);

    for (plan.graph.edges, 0..) |edge, ei| {
        if (edge.argument_count == 0) continue;
        copies_buf.clearRetainingCapacity();
        try collectEdgeCopies(plan, &partial_view, edge, &copies_buf, allocator);
        const first_move: u32 = @intCast(edge_moves.items.len);
        const cycles = resolveParallelCopies(copies_buf.items, bank, &edge_moves, allocator) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => unreachable, // Optimizer SSA block_arguments have distinct dst ValueIds/locations
        };
        const move_count: u32 = @intCast(edge_moves.items.len - first_move);
        try edge_plans.append(allocator, .{
            .edge_index = @intCast(ei),
            .from_block = edge.from,
            .to_block = edge.to,
            .first_move = first_move,
            .move_count = move_count,
            .cycles_broken = cycles,
        });
        stats.edge_moves_emitted += move_count;
        stats.phi_cycles_broken += cycles;
    }

    // ---- 7. Build deopt slot reconstruction table ---------------------------
    var deopt_slots: std.ArrayListUnmanaged(DeoptSlotLocation) = .empty;
    errdefer deopt_slots.deinit(allocator);

    // Build canonical phi-alias map when SRA is active so scalar-replaced
    // allocations flowing through unanimous `block_argument` phis are mapped
    // in `deopt_slots` (#184).
    const sra_canon: ?[]optimizer.ValueId = if (sra != null)
        try buildCanonicalAllocMapForDeopt(plan, allocator)
    else
        null;
    defer if (sra_canon) |c| allocator.free(c);

    for (plan.graph.frame_states, 0..) |fs, fi| {
        const count = fs.local_count + fs.stack_count;
        const slice = plan.graph.frame_state_values[fs.first_value .. fs.first_value + count];
        for (slice, 0..) |val_id, slot_i| {
            if (val_id == optimizer.ValueNode.none or val_id >= n_nodes) continue;
            const iv_idx = node_to_interval[val_id];
            if (iv_idx == RegAllocPlan.no_interval) continue;
            const iv = intervals[iv_idx];
            const sra_alloc: ?optimizer.ValueId = if (sra) |sp| blk: {
                const orig_id = if (sra_canon) |c| c[val_id] else (escape_analysis.originAlloc(plan.graph.nodes, val_id) orelse val_id);
                for (sp.eliminated_allocs) |ea| {
                    if (ea.alloc_id == orig_id) break :blk ea.alloc_id;
                }
                break :blk null;
            } else null;
            try deopt_slots.append(allocator, .{
                .frame_state_index = @intCast(fi),
                .slot_index = @intCast(slot_i),
                .value = val_id,
                .repr = iv.repr,
                .location = iv.location,
                .needs_boxing_on_deopt = iv.repr.isUnboxed(),
                .scalar_replaced_alloc = sra_alloc,
            });
        }
    }
    stats.deopt_slots_mapped = @intCast(deopt_slots.items.len);

    return .{
        .allocator = allocator,
        .abi = abi,
        .bank = bank,
        .intervals = intervals,
        .node_to_interval = node_to_interval,
        .safepoints = safepoints,
        .safepoint_overflow_words = try safepoint_overflow_words.toOwnedSlice(allocator),
        .edge_plans = try edge_plans.toOwnedSlice(allocator),
        .edge_moves = try edge_moves.toOwnedSlice(allocator),
        .deopt_slots = try deopt_slots.toOwnedSlice(allocator),
        .stats = stats,
    };
}

fn isInclusiveFrameStateSafepoint(plan: *const optimizer.Plan, kind: SafepointKind, fs_index: ?u32) bool {
    if (kind != .frame_state) return false;
    const fi = fs_index orelse return false;
    if (fi >= plan.graph.frame_states.len) return false;
    return switch (plan.graph.frame_states[fi].kind) {
        .effect, .call => false,
        else => true,
    };
}

fn buildCanonicalAllocMapForDeopt(
    plan: *const optimizer.Plan,
    allocator: std.mem.Allocator,
) std.mem.Allocator.Error![]optimizer.ValueId {
    const graph = &plan.graph;
    const nodes = graph.nodes;
    const canon = try allocator.alloc(optimizer.ValueId, nodes.len);
    for (nodes, 0..) |_, i| {
        const id: optimizer.ValueId = @intCast(i);
        canon[i] = escape_analysis.originAlloc(nodes, id) orelse id;
    }
    var changed = true;
    while (changed) {
        changed = false;
        for (nodes, 0..) |node, i| {
            if (node.kind != .block_argument) continue;
            const slot = graph.blockArgumentOrdinal(@intCast(i)) orelse continue;
            var unanimous: ?optimizer.ValueId = null;
            var saw_edge = false;
            var ok = true;
            for (graph.edges) |edge| {
                if (edge.to != node.block) continue;
                if (slot >= edge.argument_count) {
                    ok = false;
                    break;
                }
                saw_edge = true;
                const src = graph.edge_arguments[edge.first_argument + slot];
                if (src >= nodes.len) {
                    ok = false;
                    break;
                }
                const csrc = canon[src];
                if (csrc == @as(optimizer.ValueId, @intCast(i))) continue;
                if (unanimous) |u| {
                    if (u != csrc) {
                        ok = false;
                        break;
                    }
                } else {
                    unanimous = csrc;
                }
            }
            if (ok and saw_edge) {
                if (unanimous) |u| {
                    if (canon[i] != u) {
                        canon[i] = u;
                        changed = true;
                    }
                }
            }
        }
    }
    return canon;
}

fn frameStatePosition(
    plan: *const optimizer.Plan,
    fs: optimizer.FrameState,
    block_start: []const u32,
    block_end: []const u32,
    node_pos: []const u32,
) u32 {
    if (fs.block >= block_start.len) return 0;
    if (fs.kind == .block_entry) return block_start[fs.block];
    for (plan.graph.nodes) |node| {
        if (node.block == fs.block and node.origin == fs.origin and node.kind != .block_argument) {
            return node_pos[node.id];
        }
    }
    if (fs.kind == .continuation) {
        var best_pos: ?u32 = null;
        for (plan.graph.nodes) |node| {
            if (node.block == fs.block and node.origin < fs.origin and node.kind != .block_argument) {
                const candidate = node_pos[node.id] + 1;
                if (best_pos == null or candidate > best_pos.?) best_pos = candidate;
            }
        }
        if (best_pos) |p| return @min(p, block_end[fs.block]);
    }
    return block_end[fs.block];
}

fn computeRpoOrder(plan: *const optimizer.Plan, allocator: std.mem.Allocator) std.mem.Allocator.Error![]u32 {
    const n = plan.blocks.len;
    const rpo = try allocator.alloc(u32, n);
    errdefer allocator.free(rpo);
    if (n == 0) return rpo;

    const visited = try allocator.alloc(bool, n);
    defer allocator.free(visited);
    @memset(visited, false);

    var postorder: std.ArrayListUnmanaged(u32) = .empty;
    defer postorder.deinit(allocator);
    try postorder.ensureTotalCapacity(allocator, n);

    const Frame = struct { block: u32, next_succ: u8, next_exc: usize };
    var stack: std.ArrayListUnmanaged(Frame) = .empty;
    defer stack.deinit(allocator);

    // Traverse from entry block 0 following both normal successors and
    // exceptional targets (`plan.graph.exceptional_targets`) so catch/finally
    // handlers are ordered AFTER entry block 0 rather than prepended ahead of it.
    visited[0] = true;
    try stack.append(allocator, .{ .block = 0, .next_succ = 0, .next_exc = 0 });
    while (stack.items.len > 0) {
        const top = &stack.items[stack.items.len - 1];
        const blk = plan.blocks[top.block];
        if (top.next_succ < blk.successor_count) {
            const succ = blk.successors[top.next_succ];
            top.next_succ += 1;
            if (succ != optimizer.Block.none and succ < n and !visited[succ]) {
                visited[succ] = true;
                try stack.append(allocator, .{ .block = succ, .next_succ = 0, .next_exc = 0 });
            }
            continue;
        }
        var pushed_exc = false;
        while (top.next_exc < plan.graph.exceptional_targets.len) {
            const et = plan.graph.exceptional_targets[top.next_exc];
            top.next_exc += 1;
            if (et.block == top.block and et.target < n and !visited[et.target]) {
                visited[et.target] = true;
                try stack.append(allocator, .{ .block = et.target, .next_succ = 0, .next_exc = 0 });
                pushed_exc = true;
                break;
            }
        }
        if (pushed_exc) continue;
        const done_b = stack.pop().?.block;
        postorder.appendAssumeCapacity(done_b);
    }

    var out_idx: usize = 0;
    var pi = postorder.items.len;
    while (pi > 0) {
        pi -= 1;
        rpo[out_idx] = postorder.items[pi];
        out_idx += 1;
    }
    // Append any truly unreachable blocks AFTER reachable RPO blocks.
    for (0..n) |bi| {
        if (!visited[bi]) {
            rpo[out_idx] = @intCast(bi);
            out_idx += 1;
        }
    }
    return rpo;
}

// ---- Tests ------------------------------------------------------------------

test "regalloc: parallel-copy resolver handles 2-cycles, 3-cycles, chains, fan-out, and spill-to-spill across all 6 ABIs (#483 / #1253)" {
    const allocator = std.testing.allocator;
    const abis = [_]TargetAbi{
        .darwin_aarch64,
        .linux_aarch64,
        .windows_aarch64,
        .darwin_x86_64,
        .linux_x86_64,
        .windows_x86_64,
    };

    for (abis) |abi| {
        const bank = RegBank.forAbi(abi);
        var moves: std.ArrayListUnmanaged(MoveOp) = .empty;
        defer moves.deinit(allocator);

        // Case 1: Pure GPR 2-cycle (r0 <-> r1) + chain (r2 <- r0) + self-move (r3 <- r3)
        const c1 = [_]ParallelCopy{
            .{ .dst = .{ .gpr = 0 }, .src = .{ .gpr = 1 }, .class = .gpr },
            .{ .dst = .{ .gpr = 1 }, .src = .{ .gpr = 0 }, .class = .gpr },
            .{ .dst = .{ .gpr = 2 }, .src = .{ .gpr = 0 }, .class = .gpr },
            .{ .dst = .{ .gpr = 3 }, .src = .{ .gpr = 3 }, .class = .gpr },
        };
        const cyc1 = try resolveParallelCopies(&c1, bank, &moves, allocator);
        try std.testing.expectEqual(@as(u16, 1), cyc1);
        try verifyParallelCopyMoves(&c1, moves.items, bank, allocator);

        // Case 2: Mixed FPR 3-cycle + spill-to-spill 2-cycle (must never emit mem->mem!)
        moves.clearRetainingCapacity();
        const c2 = [_]ParallelCopy{
            .{ .dst = .{ .fpr = 0 }, .src = .{ .fpr = 1 }, .class = .fpr },
            .{ .dst = .{ .fpr = 1 }, .src = .{ .fpr = 2 }, .class = .fpr },
            .{ .dst = .{ .fpr = 2 }, .src = .{ .fpr = 0 }, .class = .fpr },
            .{ .dst = .{ .managed_spill = 0 }, .src = .{ .managed_spill = 1 }, .class = .gpr },
            .{ .dst = .{ .managed_spill = 1 }, .src = .{ .managed_spill = 0 }, .class = .gpr },
            .{ .dst = .{ .unboxed_spill = 2 }, .src = .{ .unboxed_spill = 3 }, .class = .fpr },
        };
        const cyc2 = try resolveParallelCopies(&c2, bank, &moves, allocator);
        try std.testing.expectEqual(@as(u16, 2), cyc2);
        try verifyParallelCopyMoves(&c2, moves.items, bank, allocator);

        // Case 3: Duplicate destination must fail closed.
        moves.clearRetainingCapacity();
        const dup = [_]ParallelCopy{
            .{ .dst = .{ .gpr = 0 }, .src = .{ .gpr = 1 }, .class = .gpr },
            .{ .dst = .{ .gpr = 0 }, .src = .{ .gpr = 2 }, .class = .gpr },
        };
        try std.testing.expectError(
            error.DuplicateParallelDestination,
            resolveParallelCopies(&dup, bank, &moves, allocator),
        );
    }
}

test "regalloc: ABI call-clobbering honors Win64 rdi/rsi/xmm6..15 vs SysV XMM spill and AArch64 d8..15 (#484 / #470 / #1253)" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    // Function:
    //   let f = 1.5;          // unboxed float64
    //   let x = obj.prop;     // clobbering safepoint (get_prop), obj is managed arg
    //   return f + x + obj.k; // f AND obj are live across clobbering get_prop!
    var chunk = bc.Chunk.init(arena.allocator());
    chunk.local_count = 3; // local 0 = obj (arg), local 1 = f, local 2 = x
    chunk.param_count = 1;
    const c_num = try chunk.addConst(RuntimeValue.num(1.5));
    const c_prop = try chunk.addName("prop");
    const c_k = try chunk.addName("k");

    _ = try chunk.emit(.load_const, c_num);
    _ = try chunk.emit(.store_local, 1);
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.load_local, 0);
    _ = try chunk.emit(.get_prop, c_prop);
    _ = try chunk.emit(.store_local, 2);
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.load_local, 1);
    _ = try chunk.emit(.load_local, 2);
    _ = try chunk.emit(.add, 0);
    _ = try chunk.emit(.load_local, 0);
    _ = try chunk.emit(.get_prop, c_k);
    _ = try chunk.emit(.add, 0);
    _ = try chunk.emit(.ret, 0);

    var plan = try optimizer.build(&chunk, allocator);
    defer plan.deinit();
    try plan.verifyForTesting(.function);

    var rep = try representation.analyze(&plan, allocator);
    defer rep.deinit();
    try rep.verify(&plan);

    const abis = [_]TargetAbi{
        .darwin_aarch64,
        .linux_aarch64,
        .windows_aarch64,
        .darwin_x86_64,
        .linux_x86_64,
        .windows_x86_64,
    };

    for (abis) |abi| {
        var ra = try allocate(&plan, &rep, null, null, abi, allocator);
        defer ra.deinit();
        try ra.verify(&plan, &rep, allocator);

        // Verify float64 crossing a clobbering call:
        // - SysV x86-64 has 0 callee-saved XMMs => MUST spill to unboxed_spill (NEVER managed_spill!)
        // - Win64 has xmm6..xmm15 callee-saved & AArch64 has d8..d15 => stays in callee-saved FPR!
        var saw_f64_cross_call = false;
        for (ra.intervals) |iv| {
            if (iv.repr == .float64 and iv.crosses_call) {
                saw_f64_cross_call = true;
                switch (abi) {
                    .darwin_x86_64, .linux_x86_64 => {
                        try std.testing.expect(iv.location == .unboxed_spill);
                    },
                    .windows_x86_64, .darwin_aarch64, .linux_aarch64, .windows_aarch64 => {
                        try std.testing.expect(iv.location == .fpr);
                        const bit = @as(u32, 1) << @as(u5, @intCast(iv.location.fpr));
                        try std.testing.expect((ra.bank.calleeMask(.fpr) & bit) != 0);
                    },
                }
            }
        }
        try std.testing.expect(saw_f64_cross_call);
        try std.testing.expect(ra.stats.safepoint_count > 0);
    }
}

test "regalloc: loop back-edge extends live-through intervals and breaks phi swap cycles cleanly (#466 / #470 / #1253)" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    // Counted loop that swaps two loop-carried variables (a, b) = (b, a) every
    // iteration — creates a real 2-cycle on the back-edge phi!
    //   let a = 1, b = 2, i = 0;
    //   while (i < 10) { let t = a; a = b; b = t; i = i + 1; }
    //   return a + b;
    var chunk = bc.Chunk.init(arena.allocator());
    chunk.local_count = 4; // 0=a, 1=b, 2=i, 3=t
    const c0 = try chunk.addConst(RuntimeValue.num(0));
    const c1 = try chunk.addConst(RuntimeValue.num(1));
    const c2 = try chunk.addConst(RuntimeValue.num(2));
    const c10 = try chunk.addConst(RuntimeValue.num(10));

    _ = try chunk.emit(.load_const, c1);
    _ = try chunk.emit(.store_local, 0);
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.load_const, c2);
    _ = try chunk.emit(.store_local, 1);
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.load_const, c0);
    _ = try chunk.emit(.store_local, 2);
    _ = try chunk.emit(.pop, 0);

    const loop_head = chunk.code.items.len;
    _ = try chunk.emit(.load_local, 2);
    _ = try chunk.emit(.load_const, c10);
    _ = try chunk.emit(.lt, 0);
    const exit_jump = try chunk.emit(.jump_if_false, 0);

    // Swap a <-> b via t
    _ = try chunk.emit(.load_local, 0);
    _ = try chunk.emit(.store_local, 3);
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.load_local, 1);
    _ = try chunk.emit(.store_local, 0);
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.load_local, 3);
    _ = try chunk.emit(.store_local, 1);
    _ = try chunk.emit(.pop, 0);
    // i = i + 1
    _ = try chunk.emit(.load_local, 2);
    _ = try chunk.emit(.load_const, c1);
    _ = try chunk.emit(.add, 0);
    _ = try chunk.emit(.store_local, 2);
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.jump, @intCast(loop_head));

    chunk.code.items[exit_jump].a = @intCast(chunk.code.items.len);
    _ = try chunk.emit(.load_local, 0);
    _ = try chunk.emit(.load_local, 1);
    _ = try chunk.emit(.add, 0);
    _ = try chunk.emit(.ret, 0);

    var plan = try optimizer.build(&chunk, allocator);
    defer plan.deinit();
    try plan.verifyForTesting(.function);

    var rep = try representation.analyze(&plan, allocator);
    defer rep.deinit();
    try rep.verify(&plan);

    var cm = try cost_model.analyze(&plan, &chunk, .aarch64, .{}, allocator);
    defer cm.deinit();
    try cm.verify(&plan);

    for ([_]TargetAbi{ .darwin_aarch64, .linux_x86_64, .windows_x86_64 }) |abi| {
        var ra = try allocate(&plan, &rep, &cm, null, abi, allocator);
        defer ra.deinit();
        try ra.verify(&plan, &rep, allocator);
        try std.testing.expect(ra.edge_plans.len > 0);
    }
}

test "regalloc: high register pressure strictly segregates managed vs unboxed spill slots and fail-closed verifier catches corruption (#470 / #1253)" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    // Create > 10 live values across a clobbering call (mix of managed args and
    // unboxed numbers) to force spilling on x86-64 SysV (only 5 callee-saved GPRs!).
    var chunk = bc.Chunk.init(arena.allocator());
    chunk.param_count = 8; // 8 managed params
    chunk.local_count = 14; // 8 managed + 6 unboxed int32 constants
    const c_prop = try chunk.addName("prop");

    for (0..6) |k| {
        const ck = try chunk.addConst(RuntimeValue.num(@floatFromInt(k + 10)));
        _ = try chunk.emit(.load_const, ck);
        _ = try chunk.emit(.store_local, @intCast(8 + k));
        _ = try chunk.emit(.pop, 0);
    }
    // Clobbering call / property load while all 8 managed + 6 unboxed values remain live!
    _ = try chunk.emit(.load_local, 0);
    _ = try chunk.emit(.get_prop, c_prop);
    // Consume all 14 locals afterwards so every one crosses the safepoint.
    for (1..14) |k| {
        _ = try chunk.emit(.load_local, @intCast(k));
        _ = try chunk.emit(.add, 0);
    }
    _ = try chunk.emit(.ret, 0);

    var plan = try optimizer.build(&chunk, allocator);
    defer plan.deinit();
    try plan.verifyForTesting(.function);

    var rep = try representation.analyze(&plan, allocator);
    defer rep.deinit();
    try rep.verify(&plan);

    var ra = try allocate(&plan, &rep, null, null, .linux_x86_64, allocator);
    defer ra.deinit();
    try ra.verify(&plan, &rep, allocator);

    // On SysV x86-64 (5 callee-saved GPRs), 14 live values across a call MUST spill!
    try std.testing.expect(ra.stats.spilled_managed > 0);
    try std.testing.expect(ra.stats.managed_spill_slots > 0);
    try std.testing.expect(ra.stats.spilled_unboxed > 0);
    try std.testing.expect(ra.stats.unboxed_spill_slots > 0);

    // Every safepoint converts cleanly to backend_contract.StackMap.
    var saw_rooted_sp = false;
    for (ra.safepoints) |sp| {
        if (sp.live_managed_count > 0) {
            saw_rooted_sp = true;
            const sm = sp.toContractStackMap(0, ra.stats.managed_spill_slots + ra.stats.unboxed_spill_slots);
            try std.testing.expect(sm.ref_bitmap == sp.managed_spill_mask);
        }
    }
    try std.testing.expect(saw_rooted_sp);

    // Negative test: mutating a managed safepoint root bit must fail closed!
    for (ra.safepoints) |*sp| {
        if (sp.managed_spill_mask != 0) {
            const saved = sp.managed_spill_mask;
            sp.managed_spill_mask = 0;
            try std.testing.expectError(error.MissingSafepointRoot, ra.verify(&plan, &rep, allocator));
            sp.managed_spill_mask = saved;
            break;
        }
    }
}
