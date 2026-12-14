//! Register-allocated AArch64 lowering for all 67 WebAssembly threads/atomic
//! opcodes (`0xfe`, #490 Milestone 2 / #489 Milestone 4 / #1158).
//!
//! Invoked directly by `OptCompiler` in `src/wasm/optimize.zig` for linear
//! memory 0 (shared or unshared 32-bit memory). Uses hardware `DMB ISH`,
//! `LDAR`/`STLR`, and `LDAXR`/`STLXR` LL/SC loops straight on virtual-stack
//! GPRs with direct `op; local.set k` destination fusion and exact trap
//! precedence (`out of bounds memory access` strictly before `unaligned atomic`).

const std = @import("std");
const types = @import("types.zig");
const wasm_atomic = @import("atomic.zig");
const baseline = @import("baseline.zig");
const optimize = @import("optimize.zig");

const RuntimeContext = baseline.RuntimeContext;
const TrapCode = baseline.TrapCode;

/// Validate whether an `.atomic` instruction is eligible for the optimizing tier.
pub fn isEligibleAtomicOp(mod: *const types.Module, mem0_usable: bool, instr: types.Instr, uses_mem0: *bool, has_calls_or_grow: *bool) bool {
    switch (instr.imm) {
        .atomic => |op| return op == .memory_atomic_fence,
        .atomic_memarg => |am| {
            if (!optimize.checkMemEligible(mod, mem0_usable, am.memarg.memory_index, uses_mem0)) return false;
            switch (am.op.shape()) {
                .notify, .wait32, .wait64 => has_calls_or_grow.* = true,
                else => {},
            }
            return true;
        },
        else => return false,
    }
}

fn emitAtomicBoundsAndAlign(c: anytype, memarg: types.Instr.MemArg, width: u64) !u5 {
    // Spec order: bounds check first ("out of bounds memory access"), then natural alignment ("unaligned atomic").
    // Leaves effective address `ea` in x9 and returns base pointer register (`x27` or `x16`).
    const base_reg = try c.emitMemBoundsCheck(memarg, width);
    switch (width) {
        1 => {},
        2 => {
            // TST X9, #1
            try c.emit32(0xf240_013f);
            try c.emitTrapIfCond(.ne, .unaligned_atomic);
        },
        4 => {
            // TST X9, #3
            try c.emit32(0xf240_053f);
            try c.emitTrapIfCond(.ne, .unaligned_atomic);
        },
        8 => {
            // TST X9, #7
            try c.emit32(0xf240_093f);
            try c.emitTrapIfCond(.ne, .unaligned_atomic);
        },
        else => unreachable,
    }
    return base_reg;
}

/// Emit register-allocated AArch64 machine code for any `.atomic` instruction.
pub fn compileAtomic(c: anytype, instrs: []const types.Instr, pc: *usize) !void {
    const instr = instrs[pc.*];
    const op: wasm_atomic.Op = switch (instr.imm) {
        .atomic => |a| a,
        .atomic_memarg => |am| am.op,
        else => return error.Ineligible,
    };
    if (op == .memory_atomic_fence) {
        // DMB ISH
        try c.emit32(0xd503_3bbf);
        return;
    }

    const memarg = instr.imm.atomic_memarg.memarg;
    const width: u64 = @as(u64, 1) << @intCast(op.naturalAlignment().?);
    const ldar_base: u32 = switch (width) {
        1 => 0x08df_fc00,
        2 => 0x48df_fc00,
        4 => 0x88df_fc00,
        8 => 0xc8df_fc00,
        else => unreachable,
    };
    const stlr_base: u32 = switch (width) {
        1 => 0x089f_fc00,
        2 => 0x489f_fc00,
        4 => 0x889f_fc00,
        8 => 0xc89f_fc00,
        else => unreachable,
    };
    const ldaxr_base: u32 = switch (width) {
        1 => 0x085f_fc00,
        2 => 0x485f_fc00,
        4 => 0x885f_fc00,
        8 => 0xc85f_fc00,
        else => unreachable,
    };
    const stlxr_base: u32 = switch (width) {
        1 => 0x0800_fc00,
        2 => 0x4800_fc00,
        4 => 0x8800_fc00,
        8 => 0xc800_fc00,
        else => unreachable,
    };

    switch (op.shape()) {
        .fence => unreachable,
        .load_i32, .load_i64 => {
            const base_reg = try emitAtomicBoundsAndAlign(c, memarg, width);
            try c.asm_.addRegister64(9, base_reg, 9); // x9 = base + ea
            const fused = try c.tryFuseDestLocal(instrs, pc.*);
            const rd = if (fused) |k| c.pinnedGpr(k) else try c.allocReg();
            // LDAR{B|H|W|X} rd, [x9] (automatically zero-extends sub-64-bit widths)
            try c.emit32(ldar_base | (9 << 5) | rd);
            if (fused != null) pc.* += 1 else try c.pushItem(.{ .reg = rd });
        },
        .store_i32, .store_i64 => {
            const val_item = c.popItem();
            const vr = try c.materializeRead(val_item);
            defer if (vr.owned) c.freeReg(vr.reg);
            const base_reg = try emitAtomicBoundsAndAlign(c, memarg, width);
            try c.asm_.addRegister64(9, base_reg, 9); // x9 = base + ea
            // STLR{B|H|W|X} vr.reg, [x9]
            try c.emit32(stlr_base | (9 << 5) | vr.reg);
        },
        .rmw_i32, .rmw_i64 => {
            const val_item = c.popItem();
            const vr = try c.materializeRead(val_item);
            const base_reg = try emitAtomicBoundsAndAlign(c, memarg, width);
            try c.asm_.addRegister64(9, base_reg, 9); // x9 = base + ea
            const fused = try c.tryFuseDestLocal(instrs, pc.*);
            const rd = if (fused) |k| c.pinnedGpr(k) else if (vr.owned) vr.reg else try c.allocReg();
            // Keep operand in x15 if rd aliases vr.reg so LL/SC retries never read clobbered value!
            var op_reg = vr.reg;
            if (rd == op_reg) {
                try c.asm_.moveRegister64(15, op_reg);
                op_reg = 15;
            }
            const group = (@intFromEnum(op) - 0x1e) / 7;
            const loop_pos = c.asm_.position();
            // LDAXR{B|H|W|X} rd, [x9]
            try c.emit32(ldaxr_base | (9 << 5) | rd);
            // Compute new value in x10 from rd (old) and op_reg (operand)
            switch (group) {
                0 => try c.asm_.addRegister64(10, rd, op_reg), // add
                1 => try c.asm_.subtractRegister64(10, rd, op_reg), // sub
                2 => try c.emit32(@as(u32, 0x8a00_0000) | (@as(u32, op_reg) << 16) | (@as(u32, rd) << 5) | 10), // AND
                3 => try c.emit32(@as(u32, 0xaa00_0000) | (@as(u32, op_reg) << 16) | (@as(u32, rd) << 5) | 10), // ORR
                4 => try c.emit32(@as(u32, 0xca00_0000) | (@as(u32, op_reg) << 16) | (@as(u32, rd) << 5) | 10), // EOR
                5 => try c.asm_.moveRegister64(10, op_reg), // xchg
                else => unreachable,
            }
            // STLXR{B|H|W|X} w14, x10, [x9] (w14 != x10 and w14 != x9)
            try c.emit32(stlxr_base | (14 << 16) | (9 << 5) | 10);
            const retry = try c.asm_.branchNotZero32Placeholder(14);
            c.asm_.patchCompareBranch(retry, loop_pos) catch return error.CodeTooLarge;
            if (vr.owned and vr.reg != rd) c.freeReg(vr.reg);
            if (fused != null) pc.* += 1 else try c.pushItem(.{ .reg = rd });
        },
        .cmpxchg_i32, .cmpxchg_i64 => {
            const rep_item = c.popItem();
            const exp_item = c.popItem();
            const rep_r = try c.materializeRead(rep_item);
            const exp_r = try c.materializeRead(exp_item);
            const base_reg = try emitAtomicBoundsAndAlign(c, memarg, width);
            try c.asm_.addRegister64(9, base_reg, 9); // x9 = base + ea
            // Copy replacement into x15 and masked expected into x10 so neither aliases rd across retries!
            try c.asm_.moveRegister64(15, rep_r.reg);
            switch (width) {
                1 => try c.emit32(@as(u32, 0x5300_1c00) | (@as(u32, exp_r.reg) << 5) | 10), // UXTB W10, Wexp
                2 => try c.emit32(@as(u32, 0x5300_3c00) | (@as(u32, exp_r.reg) << 5) | 10), // UXTH W10, Wexp
                4 => try c.emitZeroExt32(10, exp_r.reg),
                8 => try c.asm_.moveRegister64(10, exp_r.reg),
                else => unreachable,
            }
            if (rep_r.owned) c.freeReg(rep_r.reg);
            if (exp_r.owned) c.freeReg(exp_r.reg);

            const fused = try c.tryFuseDestLocal(instrs, pc.*);
            const rd = if (fused) |k| c.pinnedGpr(k) else try c.allocReg();
            const loop_pos = c.asm_.position();
            // LDAXR{B|H|W|X} rd, [x9]
            try c.emit32(ldaxr_base | (9 << 5) | rd);
            try c.asm_.compareRegister64(rd, 10);
            const ne_br = try c.asm_.branchConditionPlaceholder(.ne);
            // STLXR{B|H|W|X} w14, x15, [x9]
            try c.emit32(stlxr_base | (14 << 16) | (9 << 5) | 15);
            const retry = try c.asm_.branchNotZero32Placeholder(14);
            c.asm_.patchCompareBranch(retry, loop_pos) catch return error.CodeTooLarge;
            const done_br = try c.asm_.branchPlaceholder();
            c.asm_.patchConditionBranch(ne_br, c.asm_.position()) catch return error.CodeTooLarge;
            try c.emit32(0xd503_3f5f); // CLREX
            try c.emit32(0xd503_3bbf); // DMB ISH
            c.asm_.patchBranch(done_br, c.asm_.position()) catch return error.CodeTooLarge;
            if (fused != null) pc.* += 1 else try c.pushItem(.{ .reg = rd });
        },
        .notify => {
            // Flush items below [addr, count] before C helper call!
            try c.flushPrefix(c.vstack.items.len - 2);
            const count_item = c.popItem();
            try c.materializeInto(count_item, 15); // x15 = count (untouched by bounds+align)
            _ = try emitAtomicBoundsAndAlign(c, memarg, 4); // x9 = ea
            try c.asm_.moveRegister64(0, 19); // x0 = ctx
            try c.asm_.movImmediate64(1, memarg.memory_index); // w1 = mem_idx
            try c.asm_.moveRegister64(2, 9); // x2 = ea
            try c.asm_.moveRegister64(3, 15); // w3 = count
            c.asm_.load64(9, 19, @offsetOf(RuntimeContext, "atomic_notify_fn")) catch return error.FrameTooLarge;
            try c.asm_.branchLinkRegister(9);
            try c.emitZeroExt32(0, 0);
            std.debug.assert((c.reg_used & 1) == 0);
            c.reg_used |= 1;
            try c.pushItem(.{ .reg = 0 });
        },
        .wait32, .wait64 => {
            // Flush items through `addr` (leaving only `expected` and `timeout`) so `addr` is
            // spilled and scratch reg x4 is guaranteed free across emitAtomicBoundsAndAlign!
            try c.flushPrefix(c.vstack.items.len - 2);
            const timeout_item = c.popItem();
            const exp_item = c.popItem();
            try c.materializeInto(timeout_item, 15); // x15 = timeout
            try c.materializeInto(exp_item, 4); // x4 = expected
            _ = try emitAtomicBoundsAndAlign(c, memarg, width); // x9 = ea
            try c.asm_.moveRegister64(0, 19); // x0 = ctx
            try c.asm_.movImmediate64(1, memarg.memory_index); // w1 = mem_idx
            try c.asm_.moveRegister64(2, 9); // x2 = ea
            try c.asm_.moveRegister64(3, 4); // x3 = expected
            try c.asm_.moveRegister64(4, 15); // x4 = timeout
            try c.asm_.movImmediate64(5, if (op.shape() == .wait64) 1 else 0);
            c.asm_.load64(9, 19, @offsetOf(RuntimeContext, "atomic_wait_fn")) catch return error.FrameTooLarge;
            try c.asm_.branchLinkRegister(9);
            // Return value 0..2 is normal; 0xffff_ffff means trap/interrupt in bridge.
            try c.asm_.compareImmediate32(0, 2);
            try c.emitTrapIfCond(.hi, .external_error);
            try c.emitZeroExt32(0, 0);
            std.debug.assert((c.reg_used & 1) == 0);
            c.reg_used |= 1;
            try c.pushItem(.{ .reg = 0 });
        },
    }
}
