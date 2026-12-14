//! Owned AArch64 optimizing WebAssembly compiler (#489 / #1155).
//!
//! Compiles eligible integer/control/memory/global/direct-call Wasm functions
//! directly to optimized AArch64 machine code using:
//! - Callee-saved register allocation (`x21..x26`) for up to 6 scalar locals
//! - Cached linear memory 0 base/length (`x27` = `mem0_base`, `x28` = `mem0_len`)
//!   refreshed only across effectful calls
//! - Per-block virtual operand stack with constant propagation/folding,
//!   immediate ALU/shift lowering, power-of-2 multiply strength reduction,
//!   lazy local-register aliasing (with write-barrier materialization), and
//!   11-register scratch GPR allocation
//! - Fused compare-and-branch (`CMP + B.<cond>`) for `if` and `br_if`
//! - Direct ALU-to-local destination fusion (`op; local.set k`)
//! - Zero-store cooperative checkpoint fast path (`LDR checkpoint_fn; CBZ`)
//!
//! Functions outside the optimizing subset transparently fall back to the
//! baseline native compiler (`src/wasm/baseline.zig`) or portable interpreter
//! (`src/wasm/exec.zig`), keeping identical `EntryFn` ABI and trap semantics.

const std = @import("std");
const types = @import("types.zig");
const baseline = @import("baseline.zig");
const aarch64 = @import("../jit/aarch64.zig");
const executable_memory = @import("../jit/executable_memory.zig");

const Assembler = aarch64.Assembler;
const Condition = aarch64.Condition;
const RuntimeContext = baseline.RuntimeContext;
const TrapCode = baseline.TrapCode;
const CompiledFunc = baseline.CompiledFunc;
const EntryFn = baseline.EntryFn;

const max_pinned_locals: u32 = 6; // x21..x26
const max_frame_slots: usize = 3840;
const max_code_bytes: usize = 512 * 1024;
const scratch_pool = [_]u5{ 0, 1, 2, 3, 4, 5, 6, 7, 11, 12, 13 };
const scratch_mask_all: u32 = blk: {
    var m: u32 = 0;
    for (scratch_pool) |r| m |= (@as(u32, 1) << r);
    break :blk m;
};

pub const OptError = error{
    Ineligible,
    FrameTooLarge,
    CodeTooLarge,
    OutOfMemory,
    NoSpace,
    UnsupportedTarget,
};

fn isIntValType(vt: types.ValType) bool {
    return vt == .i32 or vt == .i64;
}

fn isIntFuncType(fty: types.FuncType) bool {
    for (fty.params) |p| if (!isIntValType(p)) return false;
    for (fty.results) |r| if (!isIntValType(r)) return false;
    return true;
}

fn funcTypeAtIndex(mod: *const types.Module, func_idx: u32) ?types.FuncType {
    if (func_idx < mod.imported_funcs) {
        var seen: u32 = 0;
        for (mod.imports) |imp| {
            if (imp.desc == .func) {
                if (seen == func_idx) return mod.funcTypeAt(imp.desc.func);
                seen += 1;
            }
        }
        return null;
    }
    const def = func_idx - mod.imported_funcs;
    if (def >= mod.funcs.len) return null;
    return mod.funcTypeAt(mod.funcs[def]);
}

fn globalValType(mod: *const types.Module, global_idx: u32) ?types.ValType {
    if (global_idx < mod.imported_globals) {
        var seen: u32 = 0;
        for (mod.imports) |imp| {
            if (imp.desc == .global) {
                if (seen == global_idx) return imp.desc.global.val;
                seen += 1;
            }
        }
        return null;
    }
    const def = global_idx - mod.imported_globals;
    if (def >= mod.globals.len) return null;
    return mod.globals[def].type.val;
}

const Eligibility = struct {
    uses_mem0: bool = false,
};

/// Pre-scan eligibility so unsupported functions fall straight to baseline
/// without allocating an assembler or emitting partial code.
fn checkEligibility(mod: *const types.Module, mem0_usable: bool, def_idx: u32) ?Eligibility {
    const fty = mod.funcTypeAt(mod.funcs[def_idx]) orelse return null;
    if (!isIntFuncType(fty)) return null;
    const body = &mod.code[def_idx];
    for (body.locals) |l| if (!isIntValType(l)) return null;

    var elig = Eligibility{};
    for (body.instrs) |instr| {
        switch (instr.op) {
            .nop, .unreachable_, .else_, .end, .br, .br_if, .return_, .drop, .select,
            .local_get, .local_set, .local_tee,
            .i32_const, .i64_const,
            .i32_eqz, .i32_eq, .i32_ne, .i32_lt_s, .i32_lt_u, .i32_gt_s, .i32_gt_u, .i32_le_s, .i32_le_u, .i32_ge_s, .i32_ge_u,
            .i64_eqz, .i64_eq, .i64_ne, .i64_lt_s, .i64_lt_u, .i64_gt_s, .i64_gt_u, .i64_le_s, .i64_le_u, .i64_ge_s, .i64_ge_u,
            .i32_clz, .i32_ctz, .i32_popcnt,
            .i32_add, .i32_sub, .i32_mul, .i32_div_s, .i32_div_u, .i32_rem_s, .i32_rem_u,
            .i32_and, .i32_or, .i32_xor, .i32_shl, .i32_shr_s, .i32_shr_u, .i32_rotl, .i32_rotr,
            .i64_clz, .i64_ctz, .i64_popcnt,
            .i64_add, .i64_sub, .i64_mul, .i64_div_s, .i64_div_u, .i64_rem_s, .i64_rem_u,
            .i64_and, .i64_or, .i64_xor, .i64_shl, .i64_shr_s, .i64_shr_u, .i64_rotl, .i64_rotr,
            .i32_wrap_i64, .i64_extend_i32_s, .i64_extend_i32_u,
            .i32_extend8_s, .i32_extend16_s, .i64_extend8_s, .i64_extend16_s, .i64_extend32_s,
            => {},
            .block, .loop, .if_ => {
                const bt = instr.imm.block.type.funcType(mod) orelse return null;
                if (!isIntFuncType(bt)) return null;
            },
            .typed_select => if (!isIntValType(instr.imm.type)) return null,
            .global_get, .global_set => {
                const gvt = globalValType(mod, instr.imm.idx) orelse return null;
                if (!isIntValType(gvt)) return null;
            },
            .i32_load, .i64_load,
            .i32_load8_s, .i32_load8_u, .i32_load16_s, .i32_load16_u,
            .i64_load8_s, .i64_load8_u, .i64_load16_s, .i64_load16_u, .i64_load32_s, .i64_load32_u,
            .i32_store, .i64_store, .i32_store8, .i32_store16, .i64_store8, .i64_store16, .i64_store32,
            => {
                if (!mem0_usable or instr.imm.memarg.memory_index != 0) return null;
                elig.uses_mem0 = true;
            },
            .memory_size => {
                const mem_idx: u32 = if (mod.features.multi_memory) instr.imm.idx else 0;
                if (!mem0_usable or mem_idx != 0) return null;
                elig.uses_mem0 = true;
            },
            .call => {
                const cty = funcTypeAtIndex(mod, instr.imm.idx) orelse return null;
                if (!isIntFuncType(cty)) return null;
            },
            else => return null,
        }
    }
    return elig;
}

const VItem = union(enum) {
    const_u64: u64,
    /// Lazy alias of pinned local `0..5` residing in callee-saved register `21 + idx`.
    local_reg: u32,
    /// Allocated scratch register from `scratch_pool`.
    reg: u5,
    /// Value residing in frame slot `total_locals + slot`.
    spill: u32,
};

const BlockKind = enum { function, block, loop, if_ };

const ControlFrame = struct {
    kind: BlockKind,
    param_count: u32,
    result_count: u32,
    base_sp: u32,
    loop_start: usize = 0,
    if_false_branch: ?usize = null,
    if_false_is_cond: bool = false,
    else_skip_branch: ?usize = null,
    end_branches: std.ArrayListUnmanaged(usize) = .empty,
    outer_unreachable: bool = false,
    is_unreachable: bool = false,

    fn branchArity(self: *const ControlFrame) u32 {
        return if (self.kind == .loop) self.param_count else self.result_count;
    }

    fn deinit(self: *ControlFrame, alloc: std.mem.Allocator) void {
        self.end_branches.deinit(alloc);
    }
};

const TrapBranch = struct {
    at: usize,
    kind: enum { unconditional, condition, compare },
    code: TrapCode,
};

const OptCompiler = struct {
    allocator: std.mem.Allocator,
    mod: *const types.Module,
    def_idx: u32,
    asm_: Assembler,
    param_count: u32,
    result_count: u32,
    total_locals: u32,
    pinned_locals: u32,
    uses_mem0: bool,
    frame_slots: u32,
    has_calls: bool,
    has_loops: bool = false,

    vstack: std.ArrayListUnmanaged(VItem) = .empty,
    reg_used: u32 = 0,
    control: std.ArrayListUnmanaged(ControlFrame) = .empty,
    trap_branches: std.ArrayListUnmanaged(TrapBranch) = .empty,
    return_branches: std.ArrayListUnmanaged(usize) = .empty,
    shared_epilogue_branches: std.ArrayListUnmanaged(usize) = .empty,
    /// Pairs of callee-saved registers above (x19, x20):
    /// pair 0 = (x21, x22), pair 1 = (x23, x24), pair 2 = (x25, x26), pair 3 = (x27, x28).
    save_pair_21_22: bool = false,
    save_pair_23_24: bool = false,
    save_pair_25_26: bool = false,
    save_pair_27_28: bool = false,

    fn deinit(self: *OptCompiler) void {
        for (self.control.items) |*f| f.deinit(self.allocator);
        self.control.deinit(self.allocator);
        self.vstack.deinit(self.allocator);
        self.trap_branches.deinit(self.allocator);
        self.return_branches.deinit(self.allocator);
        self.shared_epilogue_branches.deinit(self.allocator);
        self.asm_.deinit();
    }

    inline fn emit32(self: *OptCompiler, inst: u32) OptError!void {
        if (self.asm_.offset >= max_code_bytes) return error.CodeTooLarge;
        try self.asm_.emit32(inst);
    }

    inline fn pinnedReg(local_idx: u32) u5 {
        return @intCast(21 + local_idx);
    }

    fn slotByteOffset(slot_idx: u32) OptError!u15 {
        const off = @as(usize, slot_idx) * 8;
        if (off > 32760) return error.FrameTooLarge;
        return @intCast(off);
    }

    fn loadFrameSlot(self: *OptCompiler, rd: u5, slot_idx: u32) OptError!void {
        const off = try slotByteOffset(slot_idx);
        self.asm_.load64(rd, 20, off) catch return error.FrameTooLarge;
    }

    fn storeFrameSlot(self: *OptCompiler, rs: u5, slot_idx: u32) OptError!void {
        const off = try slotByteOffset(slot_idx);
        self.asm_.store64(rs, 20, off) catch return error.FrameTooLarge;
    }

    fn loadCtxU32(self: *OptCompiler, wt: u5, byte_off: u14) OptError!void {
        try self.emit32(0xb940_0000 | (@as(u32, byte_off >> 2) << 10) | (19 << 5) | wt);
    }

    fn storeCtxU32(self: *OptCompiler, wt: u5, byte_off: u14) OptError!void {
        try self.emit32(0xb900_0000 | (@as(u32, byte_off >> 2) << 10) | (19 << 5) | wt);
    }

    inline fn isScratch(r: u5) bool {
        return (scratch_mask_all & (@as(u32, 1) << r)) != 0;
    }

    fn freeReg(self: *OptCompiler, r: u5) void {
        if (isScratch(r)) self.reg_used &= ~(@as(u32, 1) << r);
    }

    fn allocReg(self: *OptCompiler) OptError!u5 {
        for (scratch_pool) |r| {
            const bit = @as(u32, 1) << r;
            if ((self.reg_used & bit) == 0) {
                self.reg_used |= bit;
                return r;
            }
        }
        // Spill the oldest live `.reg` item on vstack to its frame slot and reuse its register.
        for (self.vstack.items, 0..) |*item, idx| {
            if (item.* == .reg) {
                const r = item.reg;
                try self.storeFrameSlot(r, self.total_locals + @as(u32, @intCast(idx)));
                item.* = .{ .spill = @intCast(idx) };
                return r;
            }
        }
        return error.FrameTooLarge;
    }

    fn emitZeroExt32(self: *OptCompiler, rd: u5, rn: u5) OptError!void {
        try self.emit32(0x2a00_03e0 | (@as(u32, rn) << 16) | rd);
    }

    fn emitCmp32(self: *OptCompiler, rn: u5, rm: u5) OptError!void {
        try self.emit32(0x6b00_001f | (@as(u32, rm) << 16) | (@as(u32, rn) << 5));
    }

    fn emitCsel64(self: *OptCompiler, rd: u5, rn: u5, rm: u5, cond: Condition) OptError!void {
        try self.emit32(0x9a80_0000 | (@as(u32, rm) << 16) | (@as(u32, @intFromEnum(cond)) << 12) | (@as(u32, rn) << 5) | rd);
    }

    fn emitTrap(self: *OptCompiler, code: TrapCode) OptError!void {
        const at = try self.asm_.branchPlaceholder();
        try self.trap_branches.append(self.allocator, .{ .at = at, .kind = .unconditional, .code = code });
    }

    fn emitTrapIfCond(self: *OptCompiler, cond: Condition, code: TrapCode) OptError!void {
        const at = try self.asm_.branchConditionPlaceholder(cond);
        try self.trap_branches.append(self.allocator, .{ .at = at, .kind = .condition, .code = code });
    }

    fn emitTrapIfZero32(self: *OptCompiler, rt: u5, code: TrapCode) OptError!void {
        const at = try self.asm_.branchZero32Placeholder(rt);
        try self.trap_branches.append(self.allocator, .{ .at = at, .kind = .compare, .code = code });
    }

    fn emitTrapIfZero64(self: *OptCompiler, rt: u5, code: TrapCode) OptError!void {
        const at = try self.asm_.branchZero64Placeholder(rt);
        try self.trap_branches.append(self.allocator, .{ .at = at, .kind = .compare, .code = code });
    }

    /// Zero-store fast path: when `ctx.checkpoint_fn == null`, skips the
    /// countdown decrement/store completely (eliminating store-forwarding stalls
    /// on every loop iteration). When attached, behaves identically to baseline.
    fn emitCheckpointCheck(self: *OptCompiler) OptError!void {
        self.asm_.load64(9, 19, @offsetOf(RuntimeContext, "checkpoint_fn")) catch return error.FrameTooLarge;
        const no_hook = try self.asm_.branchZero64Placeholder(9);
        try self.loadCtxU32(10, @offsetOf(RuntimeContext, "checkpoint_countdown"));
        try self.asm_.subtractImmediate32(10, 10, 1);
        try self.storeCtxU32(10, @offsetOf(RuntimeContext, "checkpoint_countdown"));
        const skip_call = try self.asm_.branchNotZero32Placeholder(10);
        // Cold path: flush live scratch registers? No — caller must only invoke
        // emitCheckpointCheck when vstack scratch regs are empty (loop backedge / call)!
        std.debug.assert(self.reg_used == 0);
        try self.asm_.movImmediate32(10, 256);
        try self.storeCtxU32(10, @offsetOf(RuntimeContext, "checkpoint_countdown"));
        self.asm_.load64(0, 19, @offsetOf(RuntimeContext, "checkpoint_ctx")) catch return error.FrameTooLarge;
        try self.asm_.branchLinkRegister(9);
        try self.asm_.compareImmediate32(0, 0);
        try self.emitTrapIfCond(.ne, .interrupted);
        const after = self.asm_.position();
        self.asm_.patchCompareBranch(no_hook, after) catch return error.CodeTooLarge;
        self.asm_.patchCompareBranch(skip_call, after) catch return error.CodeTooLarge;
    }

    /// Ensure no item on `vstack` lazily references pinned local `local_idx`
    /// before overwriting `x_(21 + local_idx)`.
    fn materializeLocalAliases(self: *OptCompiler, local_idx: u32) OptError!void {
        for (self.vstack.items) |*item| {
            if (item.* == .local_reg and item.local_reg == local_idx) {
                const r = try self.allocReg();
                try self.asm_.moveRegister64(r, pinnedReg(local_idx));
                item.* = .{ .reg = r };
            }
        }
    }

    /// Materialize a `VItem` into a readable register (without mutating its value).
    /// Returns `{ reg, owned }` where `owned == true` means caller must `freeReg(reg)`.
    fn materializeRead(self: *OptCompiler, item: VItem) OptError!struct { reg: u5, owned: bool } {
        return switch (item) {
            .reg => |r| .{ .reg = r, .owned = true },
            .local_reg => |idx| .{ .reg = pinnedReg(idx), .owned = false },
            .const_u64 => |val| blk: {
                const r = try self.allocReg();
                try self.asm_.movImmediate64(r, val);
                break :blk .{ .reg = r, .owned = true };
            },
            .spill => |slot| blk: {
                const r = try self.allocReg();
                try self.loadFrameSlot(r, self.total_locals + slot);
                break :blk .{ .reg = r, .owned = true };
            },
        };
    }

    /// Materialize a `VItem` into a specific target register `dst` (e.g. `x9` or `x21+k`),
    /// releasing any owned scratch register on `item`.
    fn materializeInto(self: *OptCompiler, item: VItem, dst: u5) OptError!void {
        switch (item) {
            .reg => |r| {
                if (r != dst) try self.asm_.moveRegister64(dst, r);
                self.freeReg(r);
            },
            .local_reg => |idx| {
                const src = pinnedReg(idx);
                if (src != dst) try self.asm_.moveRegister64(dst, src);
            },
            .const_u64 => |val| try self.asm_.movImmediate64(dst, val),
            .spill => |slot| try self.loadFrameSlot(dst, self.total_locals + slot),
        }
    }

    /// Flush all items in `vstack[0..count]` to their canonical frame slots
    /// `[total_locals + i]` and release their scratch registers.
    fn flushPrefix(self: *OptCompiler, count: usize) OptError!void {
        for (self.vstack.items[0..count], 0..) |*item, i| {
            const slot: u32 = @intCast(i);
            switch (item.*) {
                .spill => |s| {
                    if (s != slot) {
                        try self.loadFrameSlot(9, self.total_locals + s);
                        try self.storeFrameSlot(9, self.total_locals + slot);
                        item.* = .{ .spill = slot };
                    }
                },
                .reg => |r| {
                    try self.storeFrameSlot(r, self.total_locals + slot);
                    self.freeReg(r);
                    item.* = .{ .spill = slot };
                },
                .local_reg => |lidx| {
                    try self.storeFrameSlot(pinnedReg(lidx), self.total_locals + slot);
                    item.* = .{ .spill = slot };
                },
                .const_u64 => |val| {
                    try self.asm_.movImmediate64(9, val);
                    try self.storeFrameSlot(9, self.total_locals + slot);
                    item.* = .{ .spill = slot };
                },
            }
        }
    }

    fn flushAll(self: *OptCompiler) OptError!void {
        try self.flushPrefix(self.vstack.items.len);
        std.debug.assert(self.reg_used == 0);
    }

    fn clearVStackToSpills(self: *OptCompiler, count: u32) OptError!void {
        self.reg_used = 0;
        self.vstack.items.len = 0;
        var i: u32 = 0;
        while (i < count) : (i += 1) {
            try self.vstack.append(self.allocator, .{ .spill = i });
        }
    }

    fn pushItem(self: *OptCompiler, item: VItem) OptError!void {
        if (self.total_locals + self.vstack.items.len >= self.frame_slots) return error.FrameTooLarge;
        try self.vstack.append(self.allocator, item);
    }

    fn popItem(self: *OptCompiler) VItem {
        return self.vstack.pop().?;
    }

    fn currentFrame(self: *OptCompiler) *ControlFrame {
        return &self.control.items[self.control.items.len - 1];
    }

    fn emitBranchValuesAndJump(self: *OptCompiler, depth: u32) OptError!void {
        std.debug.assert(depth < self.control.items.len);
        const target_idx = self.control.items.len - 1 - depth;
        const target = &self.control.items[target_idx];
        const arity = target.branchArity();
        const cur_sp: u32 = @intCast(self.vstack.items.len);

        if (target.kind == .function) {
            var i: u32 = 0;
            while (i < arity) : (i += 1) {
                const item = self.vstack.items[cur_sp - arity + i];
                try self.materializeInto(item, 9);
                try self.storeFrameSlot(9, i);
            }
            const br_at = try self.asm_.branchPlaceholder();
            try self.return_branches.append(self.allocator, br_at);
            return;
        }
        // Copy top `arity` values to `target.base_sp .. target.base_sp + arity` as spilled frame slots.
        // Because `target.base_sp <= cur_sp - arity`, low-to-high is overlap-safe.
        var i: u32 = 0;
        while (i < arity) : (i += 1) {
            const item = self.vstack.items[cur_sp - arity + i];
            const dst_slot = self.total_locals + target.base_sp + i;
            if (item == .spill and item.spill == target.base_sp + i) continue;
            try self.materializeInto(item, 9);
            try self.storeFrameSlot(9, dst_slot);
        }
        if (target.kind == .loop) {
            // Release all live regs before checkpoint check (we are unconditionally jumping!).
            self.reg_used = 0;
            try self.emitCheckpointCheck();
            const br_at = try self.asm_.branchPlaceholder();
            self.asm_.patchBranch(br_at, target.loop_start) catch return error.CodeTooLarge;
        } else {
            const br_at = try self.asm_.branchPlaceholder();
            try self.control.items[target_idx].end_branches.append(self.allocator, br_at);
        }
    }

    /// Emit `CMP` for a binary comparison (or `CMP #0` for `eqz`), returning the
    /// AArch64 `Condition` that is TRUE when the Wasm comparison is true.
    fn emitCompareFlags(self: *OptCompiler, cmp_op: types.Op) OptError!Condition {
        switch (cmp_op) {
            .i32_eqz => {
                const a = self.popItem();
                const ar = try self.materializeRead(a);
                defer if (ar.owned) self.freeReg(ar.reg);
                try self.asm_.compareImmediate32(ar.reg, 0);
                return .eq;
            },
            .i64_eqz => {
                const a = self.popItem();
                const ar = try self.materializeRead(a);
                defer if (ar.owned) self.freeReg(ar.reg);
                try self.asm_.compareImmediate64(ar.reg, 0);
                return .eq;
            },
            .i32_eq, .i32_ne, .i32_lt_s, .i32_lt_u, .i32_gt_s, .i32_gt_u, .i32_le_s, .i32_le_u, .i32_ge_s, .i32_ge_u => {
                const b = self.popItem();
                const a = self.popItem();
                const ar = try self.materializeRead(a);
                defer if (ar.owned) self.freeReg(ar.reg);
                if (b == .const_u64 and (@as(u32, @truncate(b.const_u64)) <= 4095)) {
                    try self.asm_.compareImmediate32(ar.reg, @intCast(@as(u32, @truncate(b.const_u64))));
                } else {
                    const br = try self.materializeRead(b);
                    defer if (br.owned) self.freeReg(br.reg);
                    try self.emitCmp32(ar.reg, br.reg);
                }
                return switch (cmp_op) {
                    .i32_eq => .eq,
                    .i32_ne => .ne,
                    .i32_lt_s => .lt,
                    .i32_lt_u => .lo,
                    .i32_gt_s => .gt,
                    .i32_gt_u => .hi,
                    .i32_le_s => .le,
                    .i32_le_u => .ls,
                    .i32_ge_s => .ge,
                    .i32_ge_u => .hs,
                    else => unreachable,
                };
            },
            .i64_eq, .i64_ne, .i64_lt_s, .i64_lt_u, .i64_gt_s, .i64_gt_u, .i64_le_s, .i64_le_u, .i64_ge_s, .i64_ge_u => {
                const b = self.popItem();
                const a = self.popItem();
                const ar = try self.materializeRead(a);
                defer if (ar.owned) self.freeReg(ar.reg);
                if (b == .const_u64 and b.const_u64 <= 4095) {
                    try self.asm_.compareImmediate64(ar.reg, @intCast(b.const_u64));
                } else {
                    const br = try self.materializeRead(b);
                    defer if (br.owned) self.freeReg(br.reg);
                    try self.asm_.compareRegister64(ar.reg, br.reg);
                }
                return switch (cmp_op) {
                    .i64_eq => .eq,
                    .i64_ne => .ne,
                    .i64_lt_s => .lt,
                    .i64_lt_u => .lo,
                    .i64_gt_s => .gt,
                    .i64_gt_u => .hi,
                    .i64_le_s => .le,
                    .i64_le_u => .ls,
                    .i64_ge_s => .ge,
                    .i64_ge_u => .hs,
                    else => unreachable,
                };
            },
            else => unreachable,
        }
    }

    fn invertCond(cond: Condition) Condition {
        return @enumFromInt(@intFromEnum(cond) ^ 1);
    }

    fn isFusableCompare(op: types.Op) bool {
        return switch (op) {
            .i32_eqz, .i32_eq, .i32_ne, .i32_lt_s, .i32_lt_u, .i32_gt_s, .i32_gt_u, .i32_le_s, .i32_le_u, .i32_ge_s, .i32_ge_u,
            .i64_eqz, .i64_eq, .i64_ne, .i64_lt_s, .i64_lt_u, .i64_gt_s, .i64_gt_u, .i64_le_s, .i64_le_u, .i64_ge_s, .i64_ge_u,
            => true,
            else => false,
        };
    }

    fn compareArity(op: types.Op) usize {
        return if (op == .i32_eqz or op == .i64_eqz) 1 else 2;
    }

    /// Check if `pc + 1` is `local.set k` targeting a pinned local `k < pinned_locals`.
    /// When true, materializes any other stack aliases of `k` and returns `k` so the
    /// ALU op can write directly into `x_(21 + k)` with zero extra `MOV`!
    fn tryFuseDestLocal(self: *OptCompiler, instrs: []const types.Instr, pc: usize) OptError!?u32 {
        if (pc + 1 >= instrs.len) return null;
        if (instrs[pc + 1].op != .local_set) return null;
        const k = instrs[pc + 1].imm.idx;
        if (k >= self.pinned_locals) return null;
        try self.materializeLocalAliases(k);
        return k;
    }

    fn emitMem0BoundsCheck(self: *OptCompiler, memarg: types.Instr.MemArg, access_size: u64) OptError!void {
        const addr_item = self.popItem();
        if (memarg.offset > 0xFFFF_FFFF) {
            if (addr_item == .reg) self.freeReg(addr_item.reg);
            try self.emitTrap(.out_of_bounds_memory_access);
            try self.asm_.movImmediate64(9, 0);
            return;
        }
        // Compute eff_addr in x9 (scratch temp), eff_end in x10.
        if (addr_item == .const_u64) {
            const ea: u64 = @as(u64, @as(u32, @truncate(addr_item.const_u64))) + memarg.offset;
            try self.asm_.movImmediate64(9, ea);
        } else {
            try self.materializeInto(addr_item, 9);
            try self.emitZeroExt32(9, 9);
            if (memarg.offset != 0) {
                if (memarg.offset <= 4095) {
                    try self.asm_.addImmediate64(9, 9, @intCast(memarg.offset));
                } else {
                    try self.asm_.movImmediate64(10, memarg.offset);
                    try self.asm_.addRegister64(9, 9, 10);
                }
            }
        }
        // x10 = eff_end = x9 + access_size
        try self.asm_.addImmediate64(10, 9, @intCast(access_size));
        // Compare against cached mem0_len in x28!
        try self.asm_.compareRegister64(10, 28);
        try self.emitTrapIfCond(.hi, .out_of_bounds_memory_access);
    }

    fn emitMem0Load(self: *OptCompiler, memarg: types.Instr.MemArg, access_size: u64, ldr_base: u32, instrs: []const types.Instr, pc: *usize) OptError!void {
        try self.emitMem0BoundsCheck(memarg, access_size);
        if (try self.tryFuseDestLocal(instrs, pc.*)) |k| {
            const rd = pinnedReg(k);
            // LDR* {Wd|Xd}, [X27, X9]
            try self.emit32(ldr_base | (9 << 16) | (27 << 5) | rd);
            pc.* += 1;
            return;
        }
        const rd = try self.allocReg();
        try self.emit32(ldr_base | (9 << 16) | (27 << 5) | rd);
        try self.pushItem(.{ .reg = rd });
    }

    fn emitMem0Store(self: *OptCompiler, memarg: types.Instr.MemArg, access_size: u64, str_base: u32) OptError!void {
        const val_item = self.popItem();
        const vr = try self.materializeRead(val_item);
        defer if (vr.owned) self.freeReg(vr.reg);
        try self.emitMem0BoundsCheck(memarg, access_size);
        // STR* {Wv|Xv}, [X27, X9]
        try self.emit32(str_base | (9 << 16) | (27 << 5) | vr.reg);
    }

    fn emitRestoreCalleeSaved(self: *OptCompiler) OptError!void {
        if (self.save_pair_27_28) try self.asm_.popPair(27, 28);
        if (self.save_pair_25_26) try self.asm_.popPair(25, 26);
        if (self.save_pair_23_24) try self.asm_.popPair(23, 24);
        if (self.save_pair_21_22) try self.asm_.popPair(21, 22);
        try self.asm_.popPair(19, 20);
        try self.asm_.popPair(29, 30);
    }

    fn compile(self: *OptCompiler) OptError!CompiledFunc {
        const body = &self.mod.code[self.def_idx];
        self.save_pair_21_22 = self.pinned_locals >= 1;
        self.save_pair_23_24 = self.pinned_locals >= 3;
        self.save_pair_25_26 = self.pinned_locals >= 5;
        self.save_pair_27_28 = self.uses_mem0;

        // Prologue: save fp/lr, x19/x20, and only the callee-saved pairs we use.
        try self.asm_.pushPair(29, 30);
        try self.asm_.establishFramePointer();
        try self.asm_.pushPair(19, 20);
        if (self.save_pair_21_22) try self.asm_.pushPair(21, 22);
        if (self.save_pair_23_24) try self.asm_.pushPair(23, 24);
        if (self.save_pair_25_26) try self.asm_.pushPair(25, 26);
        if (self.save_pair_27_28) try self.asm_.pushPair(27, 28);

        try self.asm_.moveRegister64(19, 0); // x19 = ctx
        try self.asm_.moveRegister64(20, 1); // x20 = frame_base

        // Stack-buffer bounds check: x20 + frame_slots * 8 <= ctx.stack_end.
        const frame_bytes: u64 = @as(u64, self.frame_slots) * 8;
        if (frame_bytes <= 4095) {
            try self.asm_.addImmediate64(9, 20, @intCast(frame_bytes));
        } else {
            try self.asm_.movImmediate64(9, frame_bytes);
            try self.asm_.addRegister64(9, 20, 9);
        }
        self.asm_.load64(10, 19, @offsetOf(RuntimeContext, "stack_end")) catch return error.FrameTooLarge;
        try self.asm_.compareRegister64(9, 10);
        try self.emitTrapIfCond(.hi, .call_stack_exhausted);

        // Cache mem0_base in x27 and mem0_len in x28 once!
        if (self.uses_mem0) {
            self.asm_.load64(27, 19, @offsetOf(RuntimeContext, "mem0_base")) catch return error.FrameTooLarge;
            self.asm_.load64(28, 19, @offsetOf(RuntimeContext, "mem0_len")) catch return error.FrameTooLarge;
        }

        // Load pinned params into x21.. and zero-initialize non-parameter locals.
        var idx: u32 = 0;
        while (idx < self.pinned_locals) : (idx += 1) {
            if (idx < self.param_count) {
                try self.loadFrameSlot(pinnedReg(idx), idx);
            } else {
                try self.asm_.movImmediate64(pinnedReg(idx), 0);
            }
        }
        if (self.total_locals > @max(self.param_count, self.pinned_locals)) {
            try self.asm_.movImmediate64(9, 0);
            var sidx = @max(self.param_count, self.pinned_locals);
            while (sidx < self.total_locals) : (sidx += 1) {
                try self.storeFrameSlot(9, sidx);
            }
        }

        try self.control.append(self.allocator, .{
            .kind = .function,
            .param_count = 0,
            .result_count = self.result_count,
            .base_sp = 0,
        });

        var pc: usize = 0;
        while (pc < body.instrs.len) : (pc += 1) {
            try self.compileInstr(body.instrs, &pc);
        }

        // Normal epilogue (return TrapCode.ok = 0).
        const ok_epilogue = self.asm_.position();
        for (self.return_branches.items) |br_at| {
            self.asm_.patchBranch(br_at, ok_epilogue) catch return error.CodeTooLarge;
        }
        try self.asm_.movImmediate32(0, @intFromEnum(TrapCode.ok));
        const shared_epilogue = self.asm_.position();
        for (self.shared_epilogue_branches.items) |br_at| {
            self.asm_.patchCompareBranch(br_at, shared_epilogue) catch return error.CodeTooLarge;
        }
        try self.emitRestoreCalleeSaved();
        try self.asm_.ret();

        // Emit cold trap stubs jumping to shared_epilogue.
        var trap_offsets: [std.enums.values(TrapCode).len]?usize = @splat(null);
        for (self.trap_branches.items) |tb| {
            const t_idx = @intFromEnum(tb.code);
            const target = trap_offsets[t_idx] orelse blk: {
                const pos = self.asm_.position();
                try self.asm_.movImmediate32(0, @intCast(t_idx));
                const to_ret = try self.asm_.branchPlaceholder();
                self.asm_.patchBranch(to_ret, shared_epilogue) catch return error.CodeTooLarge;
                trap_offsets[t_idx] = pos;
                break :blk pos;
            };
            switch (tb.kind) {
                .unconditional => self.asm_.patchBranch(tb.at, target) catch return error.CodeTooLarge,
                .condition => self.asm_.patchConditionBranch(tb.at, target) catch return error.CodeTooLarge,
                .compare => self.asm_.patchCompareBranch(tb.at, target) catch return error.CodeTooLarge,
            }
        }

        const memory = executable_memory.Memory.initFromBytes(self.asm_.bytes()) catch |err| switch (err) {
            error.UnsupportedTarget => return error.UnsupportedTarget,
            else => return error.OutOfMemory,
        };
        const entry: EntryFn = @ptrCast(@alignCast(memory.executableBytes().ptr));
        return .{
            .memory = memory,
            .entry = entry,
            .param_count = self.param_count,
            .result_count = self.result_count,
            .total_locals = self.total_locals,
            .frame_slots = self.frame_slots,
            .has_calls = self.has_calls,
            .has_loops = self.has_loops,
            .has_v128 = false,
        };
    }

    fn compileInstr(self: *OptCompiler, instrs: []const types.Instr, pc: *usize) OptError!void {
        const instr = instrs[pc.*];

        // Dead / unreachable code tracking.
        if (self.currentFrame().is_unreachable) {
            switch (instr.op) {
                .block, .loop, .if_ => {
                    const bt = instr.imm.block.type.funcType(self.mod) orelse return error.Ineligible;
                    try self.control.append(self.allocator, .{
                        .kind = switch (instr.op) {
                            .block => .block,
                            .loop => .loop,
                            .if_ => .if_,
                            else => unreachable,
                        },
                        .param_count = @intCast(bt.params.len),
                        .result_count = @intCast(bt.results.len),
                        .base_sp = @intCast(self.vstack.items.len),
                        .outer_unreachable = true,
                        .is_unreachable = true,
                    });
                    return;
                },
                .else_ => {
                    const frame = self.currentFrame();
                    if (!frame.outer_unreachable) {
                        if (frame.if_false_branch) |fb| {
                            if (frame.if_false_is_cond)
                                self.asm_.patchConditionBranch(fb, self.asm_.position()) catch return error.CodeTooLarge
                            else
                                self.asm_.patchCompareBranch(fb, self.asm_.position()) catch return error.CodeTooLarge;
                            frame.if_false_branch = null;
                        }
                        frame.is_unreachable = false;
                        try self.clearVStackToSpills(frame.base_sp + frame.param_count);
                    }
                    return;
                },
                .end => {
                    try self.compileEnd();
                    return;
                },
                else => return,
            }
        }

        // ---- Peephole fusion: compare immediately followed by `if` or `br_if` ----
        if (isFusableCompare(instr.op) and pc.* + 1 < instrs.len) {
            const next = instrs[pc.* + 1];
            const arity = compareArity(instr.op);
            if (next.op == .if_) {
                // Flush items below the compared operands BEFORE branching!
                try self.flushPrefix(self.vstack.items.len - arity);
                const cond = try self.emitCompareFlags(instr.op);
                std.debug.assert(self.reg_used == 0);
                const bt = next.imm.block.type.funcType(self.mod) orelse return error.Ineligible;
                const base_sp: u32 = @intCast(self.vstack.items.len - bt.params.len);
                const false_br = try self.asm_.branchConditionPlaceholder(invertCond(cond));
                try self.control.append(self.allocator, .{
                    .kind = .if_,
                    .param_count = @intCast(bt.params.len),
                    .result_count = @intCast(bt.results.len),
                    .base_sp = base_sp,
                    .if_false_branch = false_br,
                    .if_false_is_cond = true,
                });
                pc.* += 1;
                return;
            }
            if (next.op == .br_if) {
                const depth = next.imm.idx;
                const target_idx = self.control.items.len - 1 - depth;
                const target = &self.control.items[target_idx];
                if (target.branchArity() == 0) {
                    // Flush items below the compared operands BEFORE the conditional branch!
                    try self.flushPrefix(self.vstack.items.len - arity);
                    const cond = try self.emitCompareFlags(instr.op);
                    std.debug.assert(self.reg_used == 0);
                    const skip = try self.asm_.branchConditionPlaceholder(invertCond(cond));
                    if (target.kind == .loop) {
                        try self.emitCheckpointCheck();
                        const br_at = try self.asm_.branchPlaceholder();
                        self.asm_.patchBranch(br_at, target.loop_start) catch return error.CodeTooLarge;
                    } else if (target.kind == .function) {
                        const br_at = try self.asm_.branchPlaceholder();
                        try self.return_branches.append(self.allocator, br_at);
                    } else {
                        const br_at = try self.asm_.branchPlaceholder();
                        try self.control.items[target_idx].end_branches.append(self.allocator, br_at);
                    }
                    self.asm_.patchConditionBranch(skip, self.asm_.position()) catch return error.CodeTooLarge;
                    pc.* += 1;
                    return;
                }
            }
        }

        switch (instr.op) {
            .nop => {},
            .unreachable_ => {
                self.reg_used = 0;
                try self.emitTrap(.unreachable_trap);
                self.currentFrame().is_unreachable = true;
            },
            .block => {
                try self.flushAll();
                const bt = instr.imm.block.type.funcType(self.mod) orelse return error.Ineligible;
                try self.control.append(self.allocator, .{
                    .kind = .block,
                    .param_count = @intCast(bt.params.len),
                    .result_count = @intCast(bt.results.len),
                    .base_sp = @intCast(self.vstack.items.len - bt.params.len),
                });
            },
            .loop => {
                self.has_loops = true;
                try self.flushAll();
                const bt = instr.imm.block.type.funcType(self.mod) orelse return error.Ineligible;
                try self.control.append(self.allocator, .{
                    .kind = .loop,
                    .param_count = @intCast(bt.params.len),
                    .result_count = @intCast(bt.results.len),
                    .base_sp = @intCast(self.vstack.items.len - bt.params.len),
                    .loop_start = self.asm_.position(),
                });
            },
            .if_ => {
                try self.flushPrefix(self.vstack.items.len - 1);
                const cond_item = self.popItem();
                const cr = try self.materializeRead(cond_item);
                const false_br = try self.asm_.branchZero32Placeholder(cr.reg);
                if (cr.owned) self.freeReg(cr.reg);
                const bt = instr.imm.block.type.funcType(self.mod) orelse return error.Ineligible;
                try self.control.append(self.allocator, .{
                    .kind = .if_,
                    .param_count = @intCast(bt.params.len),
                    .result_count = @intCast(bt.results.len),
                    .base_sp = @intCast(self.vstack.items.len - bt.params.len),
                    .if_false_branch = false_br,
                    .if_false_is_cond = false,
                });
            },
            .else_ => {
                try self.flushAll();
                const frame = self.currentFrame();
                frame.else_skip_branch = try self.asm_.branchPlaceholder();
                if (frame.if_false_branch) |fb| {
                    if (frame.if_false_is_cond)
                        self.asm_.patchConditionBranch(fb, self.asm_.position()) catch return error.CodeTooLarge
                    else
                        self.asm_.patchCompareBranch(fb, self.asm_.position()) catch return error.CodeTooLarge;
                    frame.if_false_branch = null;
                }
                try self.clearVStackToSpills(frame.base_sp + frame.param_count);
            },
            .end => try self.compileEnd(),
            .br => {
                try self.emitBranchValuesAndJump(instr.imm.idx);
                self.reg_used = 0;
                self.currentFrame().is_unreachable = true;
            },
            .br_if => {
                try self.flushPrefix(self.vstack.items.len - 1);
                const cond_item = self.popItem();
                const cr = try self.materializeRead(cond_item);
                const skip = try self.asm_.branchZero32Placeholder(cr.reg);
                if (cr.owned) self.freeReg(cr.reg);
                try self.emitBranchValuesAndJump(instr.imm.idx);
                self.asm_.patchCompareBranch(skip, self.asm_.position()) catch return error.CodeTooLarge;
            },
            .return_ => {
                try self.emitBranchValuesAndJump(@intCast(self.control.items.len - 1));
                self.reg_used = 0;
                self.currentFrame().is_unreachable = true;
            },
            .call => {
                const target_idx = instr.imm.idx;
                const callee_ty = funcTypeAtIndex(self.mod, target_idx) orelse return error.Ineligible;
                const callee_params: u32 = @intCast(callee_ty.params.len);
                const callee_results: u32 = @intCast(callee_ty.results.len);
                const arg_base: u32 = @intCast(self.vstack.items.len - callee_params);

                // Flush everything on vstack (operands below + args into contiguous frame slots).
                try self.flushAll();
                self.vstack.items.len = arg_base;

                try self.emitCheckpointCheck();
                try self.loadCtxU32(9, @offsetOf(RuntimeContext, "call_depth"));
                try self.asm_.compareImmediate32(9, baseline.max_call_frames);
                try self.emitTrapIfCond(.hs, .call_stack_exhausted);
                try self.emit32(0x1100_0400 | (9 << 5) | 9); // ADD W9, W9, #1
                try self.storeCtxU32(9, @offsetOf(RuntimeContext, "call_depth"));

                const arg_byte_off: u64 = @as(u64, self.total_locals + arg_base) * 8;
                if (target_idx >= self.mod.imported_funcs) {
                    const callee_def = target_idx - self.mod.imported_funcs;
                    if (callee_def == self.def_idx) {
                        try self.asm_.moveRegister64(0, 19);
                        try self.emitSlotPtr(1, arg_byte_off);
                        const bl_at = self.asm_.position();
                        const disp_bytes: isize = -@as(isize, @intCast(bl_at));
                        const disp_words: i32 = @intCast(@divExact(disp_bytes, 4));
                        try self.emit32(0x9400_0000 | (@as(u32, @bitCast(disp_words)) & 0x03ff_ffff));
                    } else {
                        self.asm_.load64(9, 19, @offsetOf(RuntimeContext, "call_entries")) catch return error.FrameTooLarge;
                        const entry_off = @as(usize, callee_def) * 8;
                        if (entry_off <= 32760) {
                            self.asm_.load64(9, 9, @intCast(entry_off)) catch return error.FrameTooLarge;
                        } else {
                            try self.asm_.movImmediate64(10, entry_off);
                            try self.asm_.addRegister64(9, 9, 10);
                            self.asm_.load64(9, 9, 0) catch return error.FrameTooLarge;
                        }
                        const slow_br = try self.asm_.branchZero64Placeholder(9);
                        try self.asm_.moveRegister64(0, 19);
                        try self.emitSlotPtr(1, arg_byte_off);
                        try self.asm_.branchLinkRegister(9);
                        const done_br = try self.asm_.branchPlaceholder();

                        self.asm_.patchCompareBranch(slow_br, self.asm_.position()) catch return error.CodeTooLarge;
                        try self.asm_.moveRegister64(0, 19);
                        try self.asm_.movImmediate64(1, target_idx);
                        try self.emitSlotPtr(2, arg_byte_off);
                        self.asm_.load64(9, 19, @offsetOf(RuntimeContext, "call_direct_fn")) catch return error.FrameTooLarge;
                        try self.asm_.branchLinkRegister(9);

                        self.asm_.patchBranch(done_br, self.asm_.position()) catch return error.CodeTooLarge;
                    }
                } else {
                    try self.asm_.moveRegister64(0, 19);
                    try self.asm_.movImmediate64(1, target_idx);
                    try self.emitSlotPtr(2, arg_byte_off);
                    self.asm_.load64(9, 19, @offsetOf(RuntimeContext, "call_direct_fn")) catch return error.FrameTooLarge;
                    try self.asm_.branchLinkRegister(9);
                }

                // call_depth -= 1
                try self.loadCtxU32(9, @offsetOf(RuntimeContext, "call_depth"));
                try self.asm_.subtractImmediate32(9, 9, 1);
                try self.storeCtxU32(9, @offsetOf(RuntimeContext, "call_depth"));

                // Propagate trap code in w0 -> jump directly to shared_epilogue!
                const trap_br = try self.asm_.branchNotZero32Placeholder(0);
                try self.shared_epilogue_branches.append(self.allocator, trap_br);

                // Refresh cached mem0_base/len in case callee grew memory 0.
                if (self.uses_mem0) {
                    self.asm_.load64(27, 19, @offsetOf(RuntimeContext, "mem0_base")) catch return error.FrameTooLarge;
                    self.asm_.load64(28, 19, @offsetOf(RuntimeContext, "mem0_len")) catch return error.FrameTooLarge;
                }

                var r: u32 = 0;
                while (r < callee_results) : (r += 1) {
                    try self.pushItem(.{ .spill = arg_base + r });
                }
            },
            .drop => {
                const item = self.popItem();
                if (item == .reg) self.freeReg(item.reg);
            },
            .select, .typed_select => {
                const c_item = self.popItem();
                const b_item = self.popItem();
                const a_item = self.popItem();
                if (c_item == .const_u64) {
                    if (@as(u32, @truncate(c_item.const_u64)) != 0) {
                        if (b_item == .reg) self.freeReg(b_item.reg);
                        try self.pushItem(a_item);
                    } else {
                        if (a_item == .reg) self.freeReg(a_item.reg);
                        try self.pushItem(b_item);
                    }
                    return;
                }
                const cr = try self.materializeRead(c_item);
                defer if (cr.owned) self.freeReg(cr.reg);
                const ar = try self.materializeRead(a_item);
                const br = try self.materializeRead(b_item);
                try self.asm_.compareImmediate32(cr.reg, 0);
                const dst = if (ar.owned) ar.reg else if (br.owned) br.reg else try self.allocReg();
                try self.emitCsel64(dst, ar.reg, br.reg, .ne);
                if (ar.owned and ar.reg != dst) self.freeReg(ar.reg);
                if (br.owned and br.reg != dst) self.freeReg(br.reg);
                try self.pushItem(.{ .reg = dst });
            },
            .local_get => {
                const lidx = instr.imm.idx;
                if (lidx < self.pinned_locals) {
                    try self.pushItem(.{ .local_reg = lidx });
                } else {
                    const rd = try self.allocReg();
                    try self.loadFrameSlot(rd, lidx);
                    try self.pushItem(.{ .reg = rd });
                }
            },
            .local_set => {
                const lidx = instr.imm.idx;
                const val = self.popItem();
                if (lidx < self.pinned_locals) {
                    try self.materializeLocalAliases(lidx);
                    try self.materializeInto(val, pinnedReg(lidx));
                } else {
                    try self.materializeInto(val, 9);
                    try self.storeFrameSlot(9, lidx);
                }
            },
            .local_tee => {
                const lidx = instr.imm.idx;
                const val = self.popItem();
                if (lidx < self.pinned_locals) {
                    try self.materializeLocalAliases(lidx);
                    try self.materializeInto(val, pinnedReg(lidx));
                    try self.pushItem(.{ .local_reg = lidx });
                } else {
                    const r = try self.allocReg();
                    try self.materializeInto(val, r);
                    try self.storeFrameSlot(r, lidx);
                    try self.pushItem(.{ .reg = r });
                }
            },
            .global_get => {
                const gidx = instr.imm.idx;
                self.asm_.load64(9, 19, @offsetOf(RuntimeContext, "globals")) catch return error.FrameTooLarge;
                const goff = @as(usize, gidx) * 8;
                if (goff <= 32760) {
                    self.asm_.load64(9, 9, @intCast(goff)) catch return error.FrameTooLarge;
                } else {
                    try self.asm_.movImmediate64(10, goff);
                    try self.asm_.addRegister64(9, 9, 10);
                    self.asm_.load64(9, 9, 0) catch return error.FrameTooLarge;
                }
                const rd = try self.allocReg();
                self.asm_.load64(rd, 9, 0) catch return error.FrameTooLarge;
                try self.pushItem(.{ .reg = rd });
            },
            .global_set => {
                const gidx = instr.imm.idx;
                const val = self.popItem();
                self.asm_.load64(9, 19, @offsetOf(RuntimeContext, "globals")) catch return error.FrameTooLarge;
                const goff = @as(usize, gidx) * 8;
                if (goff <= 32760) {
                    self.asm_.load64(9, 9, @intCast(goff)) catch return error.FrameTooLarge;
                } else {
                    try self.asm_.movImmediate64(10, goff);
                    try self.asm_.addRegister64(9, 9, 10);
                    self.asm_.load64(9, 9, 0) catch return error.FrameTooLarge;
                }
                const vr = try self.materializeRead(val);
                defer if (vr.owned) self.freeReg(vr.reg);
                self.asm_.store64(vr.reg, 9, 0) catch return error.FrameTooLarge;
            },

            // ---- Linear memory 0 (cached x27=base, x28=len!) ----
            .i32_load => try self.emitMem0Load(instr.imm.memarg, 4, 0xb860_6800, instrs, pc),
            .i64_load => try self.emitMem0Load(instr.imm.memarg, 8, 0xf860_6800, instrs, pc),
            .i32_load8_s => try self.emitMem0Load(instr.imm.memarg, 1, 0x38e0_6800, instrs, pc),
            .i32_load8_u => try self.emitMem0Load(instr.imm.memarg, 1, 0x3860_6800, instrs, pc),
            .i32_load16_s => try self.emitMem0Load(instr.imm.memarg, 2, 0x78e0_6800, instrs, pc),
            .i32_load16_u => try self.emitMem0Load(instr.imm.memarg, 2, 0x7860_6800, instrs, pc),
            .i64_load8_s => try self.emitMem0Load(instr.imm.memarg, 1, 0x38a0_6800, instrs, pc),
            .i64_load8_u => try self.emitMem0Load(instr.imm.memarg, 1, 0x3860_6800, instrs, pc),
            .i64_load16_s => try self.emitMem0Load(instr.imm.memarg, 2, 0x78a0_6800, instrs, pc),
            .i64_load16_u => try self.emitMem0Load(instr.imm.memarg, 2, 0x7860_6800, instrs, pc),
            .i64_load32_s => try self.emitMem0Load(instr.imm.memarg, 4, 0xb8a0_6800, instrs, pc),
            .i64_load32_u => try self.emitMem0Load(instr.imm.memarg, 4, 0xb860_6800, instrs, pc),
            .i32_store, .i64_store32 => try self.emitMem0Store(instr.imm.memarg, 4, 0xb820_6800),
            .i64_store => try self.emitMem0Store(instr.imm.memarg, 8, 0xf820_6800),
            .i32_store8, .i64_store8 => try self.emitMem0Store(instr.imm.memarg, 1, 0x3820_6800),
            .i32_store16, .i64_store16 => try self.emitMem0Store(instr.imm.memarg, 2, 0x7820_6800),
            .memory_size => {
                const rd = try self.allocReg();
                // LSR Xd, X28, #16
                try self.emit32(@as(u32, 0xd350_fc00) | (@as(u32, 28) << 5) | rd);
                try self.pushItem(.{ .reg = rd });
            },

            // ---- Constants (zero code emitted!) ----
            .i32_const => try self.pushItem(.{ .const_u64 = @as(u32, @bitCast(instr.imm.i32)) }),
            .i64_const => try self.pushItem(.{ .const_u64 = @bitCast(instr.imm.i64) }),

            // ---- Comparisons (non-fused fallback; constant-folded when both const!) ----
            .i32_eqz, .i64_eqz => {
                if (self.vstack.items[self.vstack.items.len - 1] == .const_u64) {
                    const v = self.popItem().const_u64;
                    const is_zero: u64 = if (instr.op == .i32_eqz)
                        @intFromBool(@as(u32, @truncate(v)) == 0)
                    else
                        @intFromBool(v == 0);
                    try self.pushItem(.{ .const_u64 = is_zero });
                    return;
                }
                const cond = try self.emitCompareFlags(instr.op);
                const rd = try self.allocReg();
                try self.asm_.conditionalSet32(rd, cond);
                try self.pushItem(.{ .reg = rd });
            },
            .i32_eq, .i32_ne, .i32_lt_s, .i32_lt_u, .i32_gt_s, .i32_gt_u, .i32_le_s, .i32_le_u, .i32_ge_s, .i32_ge_u,
            .i64_eq, .i64_ne, .i64_lt_s, .i64_lt_u, .i64_gt_s, .i64_gt_u, .i64_le_s, .i64_le_u, .i64_ge_s, .i64_ge_u,
            => {
                const cond = try self.emitCompareFlags(instr.op);
                const rd = try self.allocReg();
                try self.asm_.conditionalSet32(rd, cond);
                try self.pushItem(.{ .reg = rd });
            },

            // ---- i32 ALU (constant folding + immediate + strength reduction + dest-local fusion!) ----
            .i32_add => try self.emitIntBin32(.add, instrs, pc),
            .i32_sub => try self.emitIntBin32(.sub, instrs, pc),
            .i32_mul => try self.emitIntBin32(.mul, instrs, pc),
            .i32_and => try self.emitIntBin32(.bit_and, instrs, pc),
            .i32_or => try self.emitIntBin32(.bit_or, instrs, pc),
            .i32_xor => try self.emitIntBin32(.bit_xor, instrs, pc),
            .i32_shl => try self.emitIntBin32(.shl, instrs, pc),
            .i32_shr_s => try self.emitIntBin32(.shr_s, instrs, pc),
            .i32_shr_u => try self.emitIntBin32(.shr_u, instrs, pc),
            .i32_rotl => try self.emitIntBin32(.rotl, instrs, pc),
            .i32_rotr => try self.emitIntBin32(.rotr, instrs, pc),

            // ---- i64 ALU ----
            .i64_add => try self.emitIntBin64(.add, instrs, pc),
            .i64_sub => try self.emitIntBin64(.sub, instrs, pc),
            .i64_mul => try self.emitIntBin64(.mul, instrs, pc),
            .i64_and => try self.emitIntBin64(.bit_and, instrs, pc),
            .i64_or => try self.emitIntBin64(.bit_or, instrs, pc),
            .i64_xor => try self.emitIntBin64(.bit_xor, instrs, pc),
            .i64_shl => try self.emitIntBin64(.shl, instrs, pc),
            .i64_shr_s => try self.emitIntBin64(.shr_s, instrs, pc),
            .i64_shr_u => try self.emitIntBin64(.shr_u, instrs, pc),
            .i64_rotl => try self.emitIntBin64(.rotl, instrs, pc),
            .i64_rotr => try self.emitIntBin64(.rotr, instrs, pc),

            // ---- Div / Rem (trapping) ----
            .i32_div_s, .i32_div_u, .i32_rem_s, .i32_rem_u => try self.emitDivRem32(instr.op),
            .i64_div_s, .i64_div_u, .i64_rem_s, .i64_rem_u => try self.emitDivRem64(instr.op),

            // ---- Unary bitops & conversions ----
            .i32_clz => try self.emitUnaryInt(0x5ac0_1000, false),
            .i32_ctz => {
                const a = self.popItem();
                const ar = try self.materializeRead(a);
                const rd = if (ar.owned) ar.reg else try self.allocReg();
                try self.emit32(0x5ac0_0000 | (@as(u32, ar.reg) << 5) | rd); // RBIT Wd, Wn
                try self.emit32(0x5ac0_1000 | (@as(u32, rd) << 5) | rd); // CLZ Wd, Wd
                try self.pushItem(.{ .reg = rd });
            },
            .i32_popcnt => {
                const a = self.popItem();
                const ar = try self.materializeRead(a);
                const rd = if (ar.owned) ar.reg else try self.allocReg();
                try self.emitZeroExt32(rd, ar.reg);
                try self.asm_.moveFloatFromRegister64(0, rd);
                try self.emit32(0x0e20_5800); // CNT V0.8B, V0.8B
                try self.emit32(0x0e31_b800); // ADDV B0, V0.8B
                try self.asm_.moveRegisterFromFloat64(rd, 0);
                try self.pushItem(.{ .reg = rd });
            },
            .i64_clz => try self.emitUnaryInt(0xdac0_1000, true),
            .i64_ctz => {
                const a = self.popItem();
                const ar = try self.materializeRead(a);
                const rd = if (ar.owned) ar.reg else try self.allocReg();
                try self.emit32(0xdac0_0000 | (@as(u32, ar.reg) << 5) | rd); // RBIT Xd, Xn
                try self.emit32(0xdac0_1000 | (@as(u32, rd) << 5) | rd); // CLZ Xd, Xd
                try self.pushItem(.{ .reg = rd });
            },
            .i64_popcnt => {
                const a = self.popItem();
                const ar = try self.materializeRead(a);
                const rd = if (ar.owned) ar.reg else try self.allocReg();
                try self.asm_.moveFloatFromRegister64(0, ar.reg);
                try self.emit32(0x0e20_5800);
                try self.emit32(0x0e31_b800);
                try self.asm_.moveRegisterFromFloat64(rd, 0);
                try self.pushItem(.{ .reg = rd });
            },
            .i32_wrap_i64 => {
                const a = self.popItem();
                if (a == .const_u64) {
                    try self.pushItem(.{ .const_u64 = @as(u32, @truncate(a.const_u64)) });
                    return;
                }
                const ar = try self.materializeRead(a);
                const rd = if (ar.owned) ar.reg else try self.allocReg();
                try self.emitZeroExt32(rd, ar.reg);
                try self.pushItem(.{ .reg = rd });
            },
            .i64_extend_i32_u => {
                const a = self.popItem();
                if (a == .const_u64) {
                    try self.pushItem(.{ .const_u64 = @as(u32, @truncate(a.const_u64)) });
                    return;
                }
                const ar = try self.materializeRead(a);
                const rd = if (ar.owned) ar.reg else try self.allocReg();
                try self.emitZeroExt32(rd, ar.reg);
                try self.pushItem(.{ .reg = rd });
            },
            .i64_extend_i32_s => {
                const a = self.popItem();
                if (a == .const_u64) {
                    const s: i64 = @as(i32, @bitCast(@as(u32, @truncate(a.const_u64))));
                    try self.pushItem(.{ .const_u64 = @bitCast(s) });
                    return;
                }
                const ar = try self.materializeRead(a);
                const rd = if (ar.owned) ar.reg else try self.allocReg();
                try self.emit32(0x9340_7c00 | (@as(u32, ar.reg) << 5) | rd); // SXTW Xd, Wn
                try self.pushItem(.{ .reg = rd });
            },
            .i32_extend8_s => try self.emitUnaryInt(0x1300_1c00, false), // SXTB Wd, Wn
            .i32_extend16_s => try self.emitUnaryInt(0x1300_3c00, false), // SXTH Wd, Wn
            .i64_extend8_s => try self.emitUnaryInt(0x9340_1c00, true), // SXTB Xd, Xn
            .i64_extend16_s => try self.emitUnaryInt(0x9340_3c00, true), // SXTH Xd, Xn
            .i64_extend32_s => try self.emitUnaryInt(0x9340_7c00, true), // SXTW Xd, Xn
            else => return error.Ineligible,
        }
    }

    const BinOp = enum { add, sub, mul, bit_and, bit_or, bit_xor, shl, shr_s, shr_u, rotl, rotr };

    fn emitIntBin32(self: *OptCompiler, comptime op: BinOp, instrs: []const types.Instr, pc: *usize) OptError!void {
        const b = self.popItem();
        const a = self.popItem();

        // Constant folding when both operands are compile-time constants!
        if (a == .const_u64 and b == .const_u64) {
            const av: u32 = @truncate(a.const_u64);
            const bv: u32 = @truncate(b.const_u64);
            const sh: u5 = @truncate(bv);
            const res: u32 = switch (op) {
                .add => av +% bv,
                .sub => av -% bv,
                .mul => av *% bv,
                .bit_and => av & bv,
                .bit_or => av | bv,
                .bit_xor => av ^ bv,
                .shl => av << sh,
                .shr_s => @bitCast(@as(i32, @bitCast(av)) >> sh),
                .shr_u => av >> sh,
                .rotl => std.math.rotl(u32, av, sh),
                .rotr => std.math.rotr(u32, av, sh),
            };
            try self.pushItem(.{ .const_u64 = res });
            return;
        }

        // Check destination fusion (`op; local.set k` for pinned k < 6).
        const fused_local = try self.tryFuseDestLocal(instrs, pc.*);

        const ar = try self.materializeRead(a);
        const dst: u5 = if (fused_local) |k|
            pinnedReg(k)
        else if (ar.owned)
            ar.reg
        else if (b == .reg)
            b.reg
        else
            try self.allocReg();

        // Immediate & strength-reduction fast paths when `b` is a constant!
        if (b == .const_u64) {
            const imm32: u32 = @truncate(b.const_u64);
            const sh: u5 = @truncate(imm32);
            var handled = true;
            switch (op) {
                .add => {
                    if (imm32 <= 4095) {
                        try self.emit32(0x1100_0000 | (@as(u32, imm32) << 10) | (@as(u32, ar.reg) << 5) | dst);
                    } else handled = false;
                },
                .sub => {
                    if (imm32 <= 4095) {
                        try self.emit32(0x5100_0000 | (@as(u32, imm32) << 10) | (@as(u32, ar.reg) << 5) | dst);
                    } else handled = false;
                },
                .mul => {
                    if (imm32 != 0 and (imm32 & (imm32 - 1)) == 0) {
                        const pow: u5 = @intCast(@ctz(imm32));
                        if (pow == 0) {
                            try self.emitZeroExt32(dst, ar.reg);
                        } else {
                            // LSL Wd, Wn, #pow => UBFM Wd, Wn, #(32-pow), #(31-pow)
                            const immr: u32 = @as(u32, 32) - pow;
                            const imms: u32 = @as(u32, 31) - pow;
                            try self.emit32(0x5300_0000 | (immr << 16) | (imms << 10) | (@as(u32, ar.reg) << 5) | dst);
                        }
                    } else handled = false;
                },
                .shl => {
                    if (sh == 0) {
                        try self.emitZeroExt32(dst, ar.reg);
                    } else {
                        const immr: u32 = @as(u32, 32) - sh;
                        const imms: u32 = @as(u32, 31) - sh;
                        try self.emit32(0x5300_0000 | (immr << 16) | (imms << 10) | (@as(u32, ar.reg) << 5) | dst);
                    }
                },
                .shr_u => {
                    // LSR Wd, Wn, #sh => UBFM Wd, Wn, #sh, #31
                    try self.emit32(0x5300_7c00 | (@as(u32, sh) << 16) | (@as(u32, ar.reg) << 5) | dst);
                },
                .shr_s => {
                    // ASR Wd, Wn, #sh => SBFM Wd, Wn, #sh, #31
                    try self.emit32(0x1300_7c00 | (@as(u32, sh) << 16) | (@as(u32, ar.reg) << 5) | dst);
                },
                .rotr => {
                    // EXTR Wd, Wn, Wn, #sh
                    try self.emit32(0x1380_0000 | (@as(u32, ar.reg) << 16) | (@as(u32, sh) << 10) | (@as(u32, ar.reg) << 5) | dst);
                },
                .rotl => {
                    const rsh: u5 = @truncate(@as(u32, 32) -% sh);
                    try self.emit32(0x1380_0000 | (@as(u32, ar.reg) << 16) | (@as(u32, rsh) << 10) | (@as(u32, ar.reg) << 5) | dst);
                },
                else => handled = false,
            }
            if (handled) {
                if (ar.owned and ar.reg != dst) self.freeReg(ar.reg);
                if (fused_local != null) {
                    pc.* += 1;
                } else {
                    try self.pushItem(.{ .reg = dst });
                }
                return;
            }
        }

        const br = try self.materializeRead(b);
        switch (op) {
            .add => try self.emit32(0x0b00_0000 | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 5) | dst),
            .sub => try self.emit32(0x4b00_0000 | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 5) | dst),
            .mul => try self.emit32(0x1b00_7c00 | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 5) | dst),
            .bit_and => try self.emit32(0x0a00_0000 | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 5) | dst),
            .bit_or => try self.emit32(0x2a00_0000 | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 5) | dst),
            .bit_xor => try self.emit32(0x4a00_0000 | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 5) | dst),
            .shl => try self.emit32(0x1ac0_2000 | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 5) | dst),
            .shr_s => try self.emit32(0x1ac0_2800 | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 5) | dst),
            .shr_u => try self.emit32(0x1ac0_2400 | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 5) | dst),
            .rotr => try self.emit32(0x1ac0_2c00 | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 5) | dst),
            .rotl => {
                // W9 = -Wb; RORV Wd, Wa, W9
                try self.emit32(0x4b00_03e9 | (@as(u32, br.reg) << 16));
                try self.emit32(0x1ac0_2c00 | (9 << 16) | (@as(u32, ar.reg) << 5) | dst);
            },
        }
        if (ar.owned and ar.reg != dst) self.freeReg(ar.reg);
        if (br.owned and br.reg != dst) self.freeReg(br.reg);
        if (fused_local != null) {
            pc.* += 1;
        } else {
            try self.pushItem(.{ .reg = dst });
        }
    }

    fn emitIntBin64(self: *OptCompiler, comptime op: BinOp, instrs: []const types.Instr, pc: *usize) OptError!void {
        const b = self.popItem();
        const a = self.popItem();

        if (a == .const_u64 and b == .const_u64) {
            const av = a.const_u64;
            const bv = b.const_u64;
            const sh: u6 = @truncate(bv);
            const res: u64 = switch (op) {
                .add => av +% bv,
                .sub => av -% bv,
                .mul => av *% bv,
                .bit_and => av & bv,
                .bit_or => av | bv,
                .bit_xor => av ^ bv,
                .shl => av << sh,
                .shr_s => @bitCast(@as(i64, @bitCast(av)) >> sh),
                .shr_u => av >> sh,
                .rotl => std.math.rotl(u64, av, sh),
                .rotr => std.math.rotr(u64, av, sh),
            };
            try self.pushItem(.{ .const_u64 = res });
            return;
        }

        const fused_local = try self.tryFuseDestLocal(instrs, pc.*);

        const ar = try self.materializeRead(a);
        const dst: u5 = if (fused_local) |k|
            pinnedReg(k)
        else if (ar.owned)
            ar.reg
        else if (b == .reg)
            b.reg
        else
            try self.allocReg();

        if (b == .const_u64) {
            const imm = b.const_u64;
            const sh: u6 = @truncate(imm);
            var handled = true;
            switch (op) {
                .add => {
                    if (imm <= 4095) {
                        try self.asm_.addImmediate64(dst, ar.reg, @intCast(imm));
                    } else handled = false;
                },
                .sub => {
                    if (imm <= 4095) {
                        try self.asm_.subtractImmediate64(dst, ar.reg, @intCast(imm));
                    } else handled = false;
                },
                .mul => {
                    if (imm != 0 and (imm & (imm - 1)) == 0) {
                        const pow: u6 = @intCast(@ctz(imm));
                        if (pow == 0) {
                            if (dst != ar.reg) try self.asm_.moveRegister64(dst, ar.reg);
                        } else {
                            const immr: u32 = @as(u32, 64) - pow;
                            const imms: u32 = @as(u32, 63) - pow;
                            try self.emit32(0xd340_0000 | (immr << 16) | (imms << 10) | (@as(u32, ar.reg) << 5) | dst);
                        }
                    } else handled = false;
                },
                .shl => {
                    if (sh == 0) {
                        if (dst != ar.reg) try self.asm_.moveRegister64(dst, ar.reg);
                    } else {
                        const immr: u32 = @as(u32, 64) - sh;
                        const imms: u32 = @as(u32, 63) - sh;
                        try self.emit32(0xd340_0000 | (immr << 16) | (imms << 10) | (@as(u32, ar.reg) << 5) | dst);
                    }
                },
                .shr_u => {
                    try self.emit32(0xd340_fc00 | (@as(u32, sh) << 16) | (@as(u32, ar.reg) << 5) | dst);
                },
                .shr_s => {
                    try self.emit32(0x9340_fc00 | (@as(u32, sh) << 16) | (@as(u32, ar.reg) << 5) | dst);
                },
                .rotr => {
                    try self.emit32(0x93c0_0000 | (@as(u32, ar.reg) << 16) | (@as(u32, sh) << 10) | (@as(u32, ar.reg) << 5) | dst);
                },
                .rotl => {
                    const rsh: u6 = @truncate(@as(u64, 64) -% sh);
                    try self.emit32(0x93c0_0000 | (@as(u32, ar.reg) << 16) | (@as(u32, rsh) << 10) | (@as(u32, ar.reg) << 5) | dst);
                },
                else => handled = false,
            }
            if (handled) {
                if (ar.owned and ar.reg != dst) self.freeReg(ar.reg);
                if (fused_local != null) {
                    pc.* += 1;
                } else {
                    try self.pushItem(.{ .reg = dst });
                }
                return;
            }
        }

        const br = try self.materializeRead(b);
        switch (op) {
            .add => try self.asm_.addRegister64(dst, ar.reg, br.reg),
            .sub => try self.asm_.subtractRegister64(dst, ar.reg, br.reg),
            .mul => try self.asm_.multiply64(dst, ar.reg, br.reg),
            .bit_and => try self.emit32(0x8a00_0000 | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 5) | dst),
            .bit_or => try self.emit32(0xaa00_0000 | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 5) | dst),
            .bit_xor => try self.emit32(0xca00_0000 | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 5) | dst),
            .shl => try self.emit32(0x9ac0_2000 | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 5) | dst),
            .shr_s => try self.emit32(0x9ac0_2800 | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 5) | dst),
            .shr_u => try self.emit32(0x9ac0_2400 | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 5) | dst),
            .rotr => try self.emit32(0x9ac0_2c00 | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 5) | dst),
            .rotl => {
                try self.emit32(0xcb00_03e9 | (@as(u32, br.reg) << 16));
                try self.emit32(0x9ac0_2c00 | (9 << 16) | (@as(u32, ar.reg) << 5) | dst);
            },
        }
        if (ar.owned and ar.reg != dst) self.freeReg(ar.reg);
        if (br.owned and br.reg != dst) self.freeReg(br.reg);
        if (fused_local != null) {
            pc.* += 1;
        } else {
            try self.pushItem(.{ .reg = dst });
        }
    }

    fn emitDivRem32(self: *OptCompiler, op: types.Op) OptError!void {
        const b = self.popItem();
        const a = self.popItem();
        const ar = try self.materializeRead(a);
        const br = try self.materializeRead(b);
        const dst = if (ar.owned) ar.reg else if (br.owned) br.reg else try self.allocReg();
        try self.emitTrapIfZero32(br.reg, .integer_divide_by_zero);
        if (op == .i32_div_s or op == .i32_rem_s) {
            try self.asm_.movImmediate64(9, 0x8000_0000);
            try self.emitCmp32(ar.reg, 9);
            const not_min = try self.asm_.branchConditionPlaceholder(.ne);
            try self.asm_.movImmediate64(10, 0xffff_ffff);
            try self.emitCmp32(br.reg, 10);
            if (op == .i32_div_s) {
                try self.emitTrapIfCond(.eq, .integer_overflow);
                self.asm_.patchConditionBranch(not_min, self.asm_.position()) catch return error.CodeTooLarge;
                try self.emit32(0x1ac0_0c00 | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 5) | dst); // SDIV Wd
            } else {
                const not_neg1 = try self.asm_.branchConditionPlaceholder(.ne);
                try self.asm_.movImmediate64(dst, 0);
                const done = try self.asm_.branchPlaceholder();
                const normal = self.asm_.position();
                self.asm_.patchConditionBranch(not_min, normal) catch return error.CodeTooLarge;
                self.asm_.patchConditionBranch(not_neg1, normal) catch return error.CodeTooLarge;
                try self.emit32(0x1ac0_0c00 | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 5) | 9); // SDIV W9
                try self.emit32(0x1b00_8000 | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 10) | (9 << 5) | dst); // MSUB Wd, W9, Wb, Wa
                self.asm_.patchBranch(done, self.asm_.position()) catch return error.CodeTooLarge;
            }
        } else if (op == .i32_div_u) {
            try self.emit32(0x1ac0_0800 | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 5) | dst); // UDIV Wd
        } else {
            try self.emit32(0x1ac0_0800 | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 5) | 9); // UDIV W9
            try self.emit32(0x1b00_8000 | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 10) | (9 << 5) | dst); // MSUB Wd
        }
        if (ar.owned and ar.reg != dst) self.freeReg(ar.reg);
        if (br.owned and br.reg != dst) self.freeReg(br.reg);
        try self.pushItem(.{ .reg = dst });
    }

    fn emitDivRem64(self: *OptCompiler, op: types.Op) OptError!void {
        const b = self.popItem();
        const a = self.popItem();
        const ar = try self.materializeRead(a);
        const br = try self.materializeRead(b);
        const dst = if (ar.owned) ar.reg else if (br.owned) br.reg else try self.allocReg();
        try self.emitTrapIfZero64(br.reg, .integer_divide_by_zero);
        if (op == .i64_div_s or op == .i64_rem_s) {
            try self.asm_.movImmediate64(9, 0x8000_0000_0000_0000);
            try self.asm_.compareRegister64(ar.reg, 9);
            const not_min = try self.asm_.branchConditionPlaceholder(.ne);
            try self.asm_.movImmediate64(10, 0xffff_ffff_ffff_ffff);
            try self.asm_.compareRegister64(br.reg, 10);
            if (op == .i64_div_s) {
                try self.emitTrapIfCond(.eq, .integer_overflow);
                self.asm_.patchConditionBranch(not_min, self.asm_.position()) catch return error.CodeTooLarge;
                try self.emit32(0x9ac0_0c00 | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 5) | dst); // SDIV Xd
            } else {
                const not_neg1 = try self.asm_.branchConditionPlaceholder(.ne);
                try self.asm_.movImmediate64(dst, 0);
                const done = try self.asm_.branchPlaceholder();
                const normal = self.asm_.position();
                self.asm_.patchConditionBranch(not_min, normal) catch return error.CodeTooLarge;
                self.asm_.patchConditionBranch(not_neg1, normal) catch return error.CodeTooLarge;
                try self.emit32(0x9ac0_0c00 | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 5) | 9); // SDIV X9
                try self.emit32(0x9b00_8000 | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 10) | (9 << 5) | dst); // MSUB Xd
                self.asm_.patchBranch(done, self.asm_.position()) catch return error.CodeTooLarge;
            }
        } else if (op == .i64_div_u) {
            try self.emit32(0x9ac0_0800 | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 5) | dst); // UDIV Xd
        } else {
            try self.emit32(0x9ac0_0800 | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 5) | 9); // UDIV X9
            try self.emit32(0x9b00_8000 | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 10) | (9 << 5) | dst); // MSUB Xd
        }
        if (ar.owned and ar.reg != dst) self.freeReg(ar.reg);
        if (br.owned and br.reg != dst) self.freeReg(br.reg);
        try self.pushItem(.{ .reg = dst });
    }

    fn emitUnaryInt(self: *OptCompiler, base: u32, is64: bool) OptError!void {
        _ = is64;
        const a = self.popItem();
        const ar = try self.materializeRead(a);
        const rd = if (ar.owned) ar.reg else try self.allocReg();
        try self.emit32(base | (@as(u32, ar.reg) << 5) | rd);
        try self.pushItem(.{ .reg = rd });
    }

    fn emitSlotPtr(self: *OptCompiler, dst: u5, byte_off: u64) OptError!void {
        if (byte_off <= 4095) {
            try self.asm_.addImmediate64(dst, 20, @intCast(byte_off));
        } else {
            try self.asm_.movImmediate64(dst, byte_off);
            try self.asm_.addRegister64(dst, 20, dst);
        }
    }

    fn compileEnd(self: *OptCompiler) OptError!void {
        var frame = self.control.pop().?;
        defer frame.deinit(self.allocator);
        if (frame.kind == .function) {
            if (!frame.is_unreachable) {
                const cur_sp: u32 = @intCast(self.vstack.items.len);
                var i: u32 = 0;
                while (i < frame.result_count) : (i += 1) {
                    const item = self.vstack.items[cur_sp - frame.result_count + i];
                    try self.materializeInto(item, 9);
                    try self.storeFrameSlot(9, i);
                }
            }
            self.reg_used = 0;
            return;
        }
        if (!frame.is_unreachable) {
            try self.flushAll();
        }
        const end_pos = self.asm_.position();
        if (frame.if_false_branch) |fb| {
            if (frame.if_false_is_cond)
                self.asm_.patchConditionBranch(fb, end_pos) catch return error.CodeTooLarge
            else
                self.asm_.patchCompareBranch(fb, end_pos) catch return error.CodeTooLarge;
        }
        if (frame.else_skip_branch) |es| {
            self.asm_.patchBranch(es, end_pos) catch return error.CodeTooLarge;
        }
        for (frame.end_branches.items) |br_at| {
            self.asm_.patchBranch(br_at, end_pos) catch return error.CodeTooLarge;
        }
        try self.clearVStackToSpills(frame.base_sp + frame.result_count);
    }
};

/// Attempt to compile `def_idx` through the AArch64 optimizing compiler.
/// Returns `error.Ineligible` if the function uses features outside the
/// optimizing subset so the caller can cleanly compile via baseline.
pub fn compileFunction(
    gpa: std.mem.Allocator,
    mod: *const types.Module,
    mem0_usable: bool,
    def_idx: u32,
    has_calls: bool,
) OptError!CompiledFunc {
    if (!baseline.supported) return error.UnsupportedTarget;
    const elig = checkEligibility(mod, mem0_usable, def_idx) orelse return error.Ineligible;
    const fty = mod.funcTypeAt(mod.funcs[def_idx]).?;
    const body = &mod.code[def_idx];

    const param_count: u32 = @intCast(fty.params.len);
    const result_count: u32 = @intCast(fty.results.len);
    const total_locals: u32 = param_count + @as(u32, @intCast(body.locals.len));
    const max_stack: u32 = if (def_idx < mod.operand_depths.len) mod.operand_depths[def_idx] else 64;
    const min_slots = @max(total_locals + max_stack + 4, result_count);
    if (min_slots > max_frame_slots) return error.FrameTooLarge;

    var compiler = OptCompiler{
        .allocator = gpa,
        .mod = mod,
        .def_idx = def_idx,
        .asm_ = try Assembler.initDynamic(gpa, @max(body.instrs.len * 12, 256)),
        .param_count = param_count,
        .result_count = result_count,
        .total_locals = total_locals,
        .pinned_locals = @min(total_locals, max_pinned_locals),
        .uses_mem0 = elig.uses_mem0,
        .frame_slots = min_slots,
        .has_calls = has_calls,
    };
    defer compiler.deinit();
    return try compiler.compile();
}
