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

/// Spec-ordered bounds check + natural alignment check, returning the register
/// holding the final host address (`x27` directly when `const_ea == 0`, else `x9`).
fn emitAtomicPtr(c: anytype, memarg: types.Instr.MemArg, width: u64) !u5 {
    const check = try c.emitMemBoundsCheckFast(memarg, width);
    if (check.const_ea) |ea| {
        if ((ea & (width - 1)) != 0) {
            try c.emitTrap(.unaligned_atomic);
            return check.base_reg;
        }
        if (ea == 0) return check.base_reg;
        if (ea <= 4095) {
            try c.asm_.addImmediate64(9, check.base_reg, @intCast(ea));
        } else {
            try c.asm_.movImmediate64(9, ea);
            try c.asm_.addRegister64(9, check.base_reg, 9);
        }
        return 9;
    }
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
    try c.asm_.addRegister64(9, check.base_reg, 9); // x9 = base + ea
    return 9;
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
            const ptr_reg = try emitAtomicPtr(c, memarg, width);
            const fused = try c.tryFuseDestLocal(instrs, pc.*);
            const rd = if (fused) |k| c.pinnedGpr(k) else try c.allocReg();
            // LDAR{B|H|W|X} rd, [ptr_reg] (automatically zero-extends sub-64-bit widths)
            try c.emit32(ldar_base | (@as(u32, ptr_reg) << 5) | rd);
            if (fused != null) pc.* += 1 else try c.pushItem(.{ .reg = rd });
        },
        .store_i32, .store_i64 => {
            const val_item = c.popItem();
            const vr = try c.materializeRead(val_item);
            defer if (vr.owned) c.freeReg(vr.reg);
            const ptr_reg = try emitAtomicPtr(c, memarg, width);
            // STLR{B|H|W|X} vr.reg, [ptr_reg]
            try c.emit32(stlr_base | (@as(u32, ptr_reg) << 5) | vr.reg);
        },
        .rmw_i32, .rmw_i64 => {
            const val_item = c.popItem();
            const vr = try c.materializeRead(val_item);
            const ptr_reg = try emitAtomicPtr(c, memarg, width);
            const group = (@intFromEnum(op) - 0x1e) / 7;
            if (c.has_lse) {
                // ARMv8.1-A LSE single-instruction acquire-release atomics (#490 / #1200 / #1207):
                // LDADDAL (add, sub via NEG), LDCLRAL (and via MVN), LDSETAL (or),
                // LDEORAL (xor), SWPAL (xchg). Never encode Rt=XZR (31) on a fused
                // `drop`: ARM64 aliases Rt=31 to Release-only ST*L, violating Wasm
                // seq_cst Acquire semantics — use dead caller-saved scratch x14 instead.
                const is_dropped = pc.* + 1 < instrs.len and instrs[pc.* + 1].op == .drop;
                const fused = if (is_dropped) null else try c.tryFuseDestLocal(instrs, pc.*);
                const rd: u5 = if (is_dropped)
                    14
                else if (fused) |k|
                    c.pinnedGpr(k)
                else if (vr.owned)
                    vr.reg
                else
                    try c.allocReg();
                const size: u32 = switch (width) {
                    1 => 0,
                    2 => 1,
                    4 => 2,
                    8 => 3,
                    else => unreachable,
                };
                var rs: u5 = vr.reg;
                if (group == 1) {
                    // NEG X10, Xrs (SUB X10, XZR, Xrs)
                    try c.emit32(@as(u32, 0xcb00_03e0) | (@as(u32, rs) << 16) | 10);
                    rs = 10;
                } else if (group == 2) {
                    // MVN X10, Xrs (ORN X10, XZR, Xrs)
                    try c.emit32(@as(u32, 0xaa20_03e0) | (@as(u32, rs) << 16) | 10);
                    rs = 10;
                }
                const lse_opc: u32 = switch (group) {
                    0, 1 => 0x38e0_0000, // LDADDAL
                    2 => 0x38e0_1000, // LDCLRAL
                    3 => 0x38e0_3000, // LDSETAL
                    4 => 0x38e0_2000, // LDEORAL
                    5 => 0x38e0_8000, // SWPAL
                    else => unreachable,
                };
                try c.emit32(lse_opc | (size << 30) | (@as(u32, rs) << 16) | (@as(u32, ptr_reg) << 5) | rd);
                if (vr.owned and (is_dropped or vr.reg != rd)) c.freeReg(vr.reg);
                if (is_dropped or fused != null) pc.* += 1 else try c.pushItem(.{ .reg = rd });
                return;
            }
            const fused = try c.tryFuseDestLocal(instrs, pc.*);
            const rd = if (fused) |k| c.pinnedGpr(k) else if (vr.owned) vr.reg else try c.allocReg();
            // ARMv8.0-A LL/SC fallback: keep operand in x15 if rd aliases vr.reg so retries never read clobbered value!
            var op_reg = vr.reg;
            if (rd == op_reg) {
                try c.asm_.moveRegister64(15, op_reg);
                op_reg = 15;
            }
            const loop_pos = c.asm_.position();
            // LDAXR{B|H|W|X} rd, [ptr_reg]
            try c.emit32(ldaxr_base | (@as(u32, ptr_reg) << 5) | rd);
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
            // STLXR{B|H|W|X} w14, x10, [ptr_reg] (w14 != x10 and w14 != ptr_reg)
            try c.emit32(stlxr_base | (14 << 16) | (@as(u32, ptr_reg) << 5) | 10);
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
            const ptr_reg = try emitAtomicPtr(c, memarg, width);
            if (c.has_lse) {
                // ARMv8.1-A LSE single-instruction CASAL{B,H,,X} Rs, Rt, [Xn]:
                // compares low width bits of Rs (expected) against [ptr_reg], stores Rt
                // (replacement) on match, and writes ZeroExtend(old) into Rs!
                const fused = try c.tryFuseDestLocal(instrs, pc.*);
                const rd = if (fused) |k|
                    c.pinnedGpr(k)
                else if (exp_r.owned)
                    exp_r.reg
                else if (rep_r.owned)
                    rep_r.reg
                else
                    try c.allocReg();
                var rep_reg = rep_r.reg;
                if (rep_reg == rd) {
                    try c.asm_.moveRegister64(15, rep_reg);
                    rep_reg = 15;
                }
                if (exp_r.reg != rd) {
                    try c.asm_.moveRegister64(rd, exp_r.reg);
                }
                const size: u32 = switch (width) {
                    1 => 0,
                    2 => 1,
                    4 => 2,
                    8 => 3,
                    else => unreachable,
                };
                try c.emit32(@as(u32, 0x08e0_fc00) | (size << 30) | (@as(u32, rd) << 16) | (@as(u32, ptr_reg) << 5) | rep_reg);
                if (exp_r.owned and exp_r.reg != rd) c.freeReg(exp_r.reg);
                if (rep_r.owned and rep_r.reg != rd) c.freeReg(rep_r.reg);
                if (fused != null) pc.* += 1 else try c.pushItem(.{ .reg = rd });
                return;
            }
            // ARMv8.0-A LL/SC fallback: copy replacement into x15 and masked expected into x10.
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
            // LDAXR{B|H|W|X} rd, [ptr_reg]
            try c.emit32(ldaxr_base | (@as(u32, ptr_reg) << 5) | rd);
            try c.asm_.compareRegister64(rd, 10);
            const ne_br = try c.asm_.branchConditionPlaceholder(.ne);
            // STLXR{B|H|W|X} w14, x15, [ptr_reg]
            try c.emit32(stlxr_base | (14 << 16) | (@as(u32, ptr_reg) << 5) | 15);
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
            // A peer thread may have grown and reallocated unshared `mem0`
            // while this thread blocked in `memory.atomic.wait*` on another memory.
            if (c.uses_mem0 and !c.mem0_shared) try c.emitReloadMem0();
            try c.emitZeroExt32(0, 0);
            std.debug.assert((c.reg_used & 1) == 0);
            c.reg_used |= 1;
            try c.pushItem(.{ .reg = 0 });
        },
    }
}

test "wasm optimize_atomic aarch64: ARMv8.1-A LSE (LDADDAL/LDCLRAL/LDEORAL/LDSETAL/SWPAL/CASAL) vs portable interpreter (#490 / #1200)" {
    const decode = @import("decode.zig");
    const validate = @import("validate.zig");
    const exec = @import("exec.zig");
    const alloc = std.testing.allocator;

    const H = struct {
        fn uleb(out: *std.ArrayList(u8), a: std.mem.Allocator, val: usize) !void {
            var v = val;
            while (true) {
                var b: u8 = @intCast(v & 0x7f);
                v >>= 7;
                if (v != 0) b |= 0x80;
                try out.append(a, b);
                if (v == 0) break;
            }
        }
        fn sec(out: *std.ArrayList(u8), a: std.mem.Allocator, id: u8, payload: []const u8) !void {
            try out.append(a, id);
            try uleb(out, a, payload.len);
            try out.appendSlice(a, payload);
        }
    };

    var wasm: std.ArrayList(u8) = .empty;
    defer wasm.deinit(alloc);
    try wasm.appendSlice(alloc, &.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 });
    // Type 0: (i32, i64) -> i64
    try H.sec(&wasm, alloc, 1, &.{ 1, 0x60, 2, 0x7f, 0x7e, 1, 0x7e });
    try H.sec(&wasm, alloc, 3, &.{ 1, 0 });
    // Shared memory 0: min 1, max 1
    try H.sec(&wasm, alloc, 5, &.{ 1, 0x03, 1, 1 });

    // Exercise ALL 42 RMW ops + ALL 7 cmpxchg ops (matching & mismatching, dirty high bits!) + accumulate every return value!
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(alloc);
    try body.appendSlice(alloc, &.{ 1, 1, 0x7e }); // local 2 = i64 acc
    var addr: u8 = 0;
    for (std.enums.values(wasm_atomic.Op)) |op| {
        const align_log2: u8 = @intCast(op.naturalAlignment() orelse 0);
        switch (op.shape()) {
            .rmw_i32 => {
                try body.appendSlice(alloc, &.{ 0x41, addr, 0x20, 0, 0xfe });
                try H.uleb(&body, alloc, @intFromEnum(op));
                try body.appendSlice(alloc, &.{ align_log2, 0 });
                try body.appendSlice(alloc, &.{ 0xad, 0x20, 2, 0x7c, 0x21, 2 }); // i64.extend_i32_u + acc
                addr +%= 8;
                if (addr >= 56) addr = 0;
            },
            .rmw_i64 => {
                try body.appendSlice(alloc, &.{ 0x41, addr, 0x20, 1, 0xfe });
                try H.uleb(&body, alloc, @intFromEnum(op));
                try body.appendSlice(alloc, &.{ align_log2, 0 });
                try body.appendSlice(alloc, &.{ 0x20, 2, 0x7c, 0x21, 2 });
                addr +%= 8;
                if (addr >= 56) addr = 0;
            },
            .cmpxchg_i32 => {
                // First call: expected with dirty high bits matching low byte/half/word; second call: mismatch!
                try body.appendSlice(alloc, &.{ 0x41, addr, 0x41, addr, 0xfe, 0x10, 2, 0 }); // load cur
                try body.appendSlice(alloc, &.{ 0x20, 0, 0x72 }); // dirty upper bits via OR when narrow
                try body.appendSlice(alloc, &.{ 0x20, 0, 0xfe });
                try H.uleb(&body, alloc, @intFromEnum(op));
                try body.appendSlice(alloc, &.{ align_log2, 0 });
                try body.appendSlice(alloc, &.{ 0xad, 0x20, 2, 0x7c, 0x21, 2 });
                // Exact match cmpxchg (load -> cmpxchg with exact loaded value)
                try body.appendSlice(alloc, &.{ 0x41, addr, 0x41, addr, 0xfe, 0x10, 2, 0, 0x20, 0, 0xfe });
                try H.uleb(&body, alloc, @intFromEnum(op));
                try body.appendSlice(alloc, &.{ align_log2, 0 });
                try body.appendSlice(alloc, &.{ 0xad, 0x20, 2, 0x7c, 0x21, 2 });
                addr +%= 8;
                if (addr >= 56) addr = 0;
            },
            .cmpxchg_i64 => {
                try body.appendSlice(alloc, &.{ 0x41, addr, 0x41, addr, 0xfe, 0x11, 3, 0, 0x20, 1, 0xfe });
                try H.uleb(&body, alloc, @intFromEnum(op));
                try body.appendSlice(alloc, &.{ align_log2, 0 });
                try body.appendSlice(alloc, &.{ 0x20, 2, 0x7c, 0x21, 2 });
                // Mismatching cmpxchg
                try body.appendSlice(alloc, &.{ 0x41, addr, 0x20, 1, 0x20, 1, 0xfe });
                try H.uleb(&body, alloc, @intFromEnum(op));
                try body.appendSlice(alloc, &.{ align_log2, 0 });
                try body.appendSlice(alloc, &.{ 0x20, 2, 0x7c, 0x21, 2 });
                addr +%= 8;
                if (addr >= 56) addr = 0;
            },
            else => {},
        }
    }
    try body.appendSlice(alloc, &.{ 0x20, 2, 0x0b });

    var code_sec: std.ArrayList(u8) = .empty;
    defer code_sec.deinit(alloc);
    try code_sec.append(alloc, 1);
    try H.uleb(&code_sec, alloc, body.items.len);
    try code_sec.appendSlice(alloc, body.items);
    try H.sec(&wasm, alloc, 10, code_sec.items);

    var diag = types.Diagnostic{};
    const mod = try decode.decodeWithFeatures(alloc, wasm.items, .{ .threads = true }, &diag);
    defer decode.destroyModule(alloc, mod);
    try validate.validate(mod, &diag);

    // 1. Verify LSE codegen emits ZERO LDAXR/STLXR instructions and is strictly smaller than LL/SC!
    var lse_cc = try optimize.compileAArch64CodeWithLse(alloc, mod, false, 0, false, true);
    defer lse_cc.deinit();
    var llsc_cc = try optimize.compileAArch64CodeWithLse(alloc, mod, false, 0, false, false);
    defer llsc_cc.deinit();
    try std.testing.expect(lse_cc.code.len < llsc_cc.code.len);
    var off: usize = 0;
    while (off + 4 <= lse_cc.code.len) : (off += 4) {
        const insn = std.mem.readInt(u32, lse_cc.code[off..][0..4], .little);
        // LDAXR/STLXR: (insn & 0x3fa0_0000) == 0x0800_0000 and bit 22 == 0 (exclusive, not CAS!)
        const is_ldaxr = (insn & 0x3fff_fc00) == 0x085f_fc00;
        const is_stlxr = (insn & 0x3fe0_fc00) == 0x0800_fc00;
        try std.testing.expect(!is_ldaxr and !is_stlxr);
    }

    if (!baseline.supported) return;

    // 2. Execute live on Apple Silicon (LSE enabled via compileFunction) vs portable interpreter!
    const ref_inst = try exec.instantiate(alloc, mod, .{}, &diag);
    defer exec.destroyInstance(alloc, ref_inst);
    ref_inst.enable_native_baseline = false;

    const opt_inst = try exec.instantiate(alloc, mod, .{}, &diag);
    defer exec.destroyInstance(alloc, opt_inst);
    opt_inst.enable_native_baseline = true;
    opt_inst.enable_native_optimize = true;

    for (0..128) |k| {
        const v: u8 = @truncate(k *% 53 +% 17);
        ref_inst.mems[0].bytes()[k] = v;
        opt_inst.mems[0].bytes()[k] = v;
    }

    var ro = [_]u64{0};
    var oo = [_]u64{0};
    try exec.invoke(ref_inst, 0, &.{ 0x1234_5678, 0xfedc_ba98_7654_3210 }, &ro, &diag);
    try exec.invoke(opt_inst, 0, &.{ 0x1234_5678, 0xfedc_ba98_7654_3210 }, &oo, &diag);
    try std.testing.expectEqual(ro[0], oo[0]);
    try std.testing.expectEqualSlices(u8, ref_inst.mems[0].bytes()[0..128], opt_inst.mems[0].bytes()[0..128]);
    try std.testing.expectEqual(@as(u32, 1), opt_inst.nativeBaselineStats().optimized_functions);
}
