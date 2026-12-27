//! Register-allocated AArch64 NEON lowering for the Wasm optimizing compiler
//! (#488 Milestone 2 / #489 Milestone 3 / #1157).
//!
//! Invoked directly by `OptCompiler` in `src/wasm/optimize.zig` for leaf
//! `v128` functions. Keeps up to 8 `v128` locals in `q16..q23`, allocates
//! operands from `q0..q7`, uses `q28..q31` as compiler temps, caches linear
//! memory 0 in `(x27, x28)`, and fuses `op; local.set k` straight into pinned
//! vector local registers with zero frame spills.

const std = @import("std");
const types = @import("types.zig");
const simd = @import("simd.zig");
const optimize = @import("optimize.zig");

/// Validate whether a `.simd` instruction is eligible for the optimizing tier.
/// All 256 fixed-width SIMD128 + relaxed SIMD opcodes are lowered directly in
/// NEON registers across linear memory 0, multi-memory, and memory64.
pub fn isEligibleSimdOp(mod: *const types.Module, mem0_usable: bool, instr: types.Instr, uses_mem0: *bool) bool {
    switch (instr.imm) {
        .simd, .simd_v128, .simd_shuffle, .simd_lane => return true,
        .simd_memarg => |sm| return optimize.checkMemEligible(mod, mem0_usable, sm.memarg.memory_index, uses_mem0),
        .simd_memarg_lane => |sml| return optimize.checkMemEligible(mod, mem0_usable, sml.memarg.memory_index, uses_mem0),
        else => return false,
    }
}

/// Emit register-allocated AArch64 NEON machine code for any `.simd` instruction.
pub fn compileSimd(c: anytype, instrs: []const types.Instr, pc: *usize) !void {
    const instr = instrs[pc.*];
    const op: simd.Op = switch (instr.imm) {
        .simd => |o| o,
        .simd_memarg => |sm| sm.op,
        .simd_v128 => |sv| sv.op,
        .simd_shuffle => |ss| ss.op,
        .simd_lane => |sl| sl.op,
        .simd_memarg_lane => |sml| sml.op,
        else => return error.Ineligible,
    };

    switch (op) {
        // ---- Constants ----------------------------------------------------
        .v128_const => {
            const bits = instr.imm.simd_v128.bits;
            const fused = try c.tryFuseDestVprLocal(instrs, pc.*);
            if (c.findHoistedVConst(bits)) |vr| {
                if (fused) |k| {
                    try emitMovVec(c, c.pinnedVpr(k), vr);
                    pc.* += 1;
                } else {
                    try c.pushItem(.{ .vconst_reg = vr });
                }
                return;
            }
            const vd = if (fused) |k| c.pinnedVpr(k) else try c.allocVReg();
            try emitLoadV128Const(c, vd, bits);
            if (fused != null) {
                pc.* += 1;
            } else {
                try c.pushItem(.{ .vreg = vd });
            }
        },

        // ---- Linear memory loads & stores (mem0 cached or mem_views) ------
        .v128_load => {
            const base_reg = try c.emitMemBoundsCheck(instr.imm.simd_memarg.memarg, 16);
            const fused = try c.tryFuseDestVprLocal(instrs, pc.*);
            const vd = if (fused) |k| c.pinnedVpr(k) else try c.allocVReg();
            // LDR Qd, [Xbase, X9] (keeps Apple Silicon 128-bit STLF replay-free in tight loops!)
            try c.emit32(@as(u32, 0x3ce0_6800) | (9 << 16) | (@as(u32, base_reg) << 5) | vd);
            if (fused != null) {
                pc.* += 1;
            } else {
                try c.pushItem(.{ .vreg = vd });
            }
        },
        .v128_store => {
            const val_item = c.popItem();
            const vr = try c.materializeReadVec(val_item);
            defer if (vr.owned) c.freeFReg(vr.reg);
            const base_reg = try c.emitMemBoundsCheck(instr.imm.simd_memarg.memarg, 16);
            // STR Qv, [Xbase, X9]
            try c.emit32(@as(u32, 0x3ca0_6800) | (9 << 16) | (@as(u32, base_reg) << 5) | vr.reg);
        },
        .v128_load32_zero => {
            const base_reg = try c.emitMemBoundsCheck(instr.imm.simd_memarg.memarg, 4);
            const fused = try c.tryFuseDestVprLocal(instrs, pc.*);
            const vd = if (fused) |k| c.pinnedVpr(k) else try c.allocVReg();
            try c.emit32(@as(u32, 0xbc60_6800) | (9 << 16) | (@as(u32, base_reg) << 5) | vd); // LDR Sd, [Xbase, X9]
            if (fused != null) pc.* += 1 else try c.pushItem(.{ .vreg = vd });
        },
        .v128_load64_zero => {
            const base_reg = try c.emitMemBoundsCheck(instr.imm.simd_memarg.memarg, 8);
            const fused = try c.tryFuseDestVprLocal(instrs, pc.*);
            const vd = if (fused) |k| c.pinnedVpr(k) else try c.allocVReg();
            try c.emit32(@as(u32, 0xfc60_6800) | (9 << 16) | (@as(u32, base_reg) << 5) | vd); // LDR Dd, [Xbase, X9]
            if (fused != null) pc.* += 1 else try c.pushItem(.{ .vreg = vd });
        },
        .v128_load8_splat => try emitLoadSplat(c, instr.imm.simd_memarg.memarg, 1, 0, instrs, pc),
        .v128_load16_splat => try emitLoadSplat(c, instr.imm.simd_memarg.memarg, 2, 1, instrs, pc),
        .v128_load32_splat => try emitLoadSplat(c, instr.imm.simd_memarg.memarg, 4, 2, instrs, pc),
        .v128_load64_splat => try emitLoadSplat(c, instr.imm.simd_memarg.memarg, 8, 3, instrs, pc),
        .v128_load8x8_s => try emitLoadExtend(c, instr.imm.simd_memarg.memarg, 0x0f08_a400, instrs, pc),
        .v128_load8x8_u => try emitLoadExtend(c, instr.imm.simd_memarg.memarg, 0x2f08_a400, instrs, pc),
        .v128_load16x4_s => try emitLoadExtend(c, instr.imm.simd_memarg.memarg, 0x0f10_a400, instrs, pc),
        .v128_load16x4_u => try emitLoadExtend(c, instr.imm.simd_memarg.memarg, 0x2f10_a400, instrs, pc),
        .v128_load32x2_s => try emitLoadExtend(c, instr.imm.simd_memarg.memarg, 0x0f20_a400, instrs, pc),
        .v128_load32x2_u => try emitLoadExtend(c, instr.imm.simd_memarg.memarg, 0x2f20_a400, instrs, pc),
        .v128_load8_lane, .v128_load16_lane, .v128_load32_lane, .v128_load64_lane => {
            const sml = instr.imm.simd_memarg_lane;
            const width: u64 = switch (op) {
                .v128_load8_lane => 1,
                .v128_load16_lane => 2,
                .v128_load32_lane => 4,
                .v128_load64_lane => 8,
                else => unreachable,
            };
            const ldr_base: u32 = switch (op) {
                .v128_load8_lane => 0x3860_6800,
                .v128_load16_lane => 0x7860_6800,
                .v128_load32_lane => 0xb860_6800,
                .v128_load64_lane => 0xf860_6800,
                else => unreachable,
            };
            const elem: Elem = switch (op) {
                .v128_load8_lane => .b16,
                .v128_load16_lane => .h8,
                .v128_load32_lane => .s4,
                .v128_load64_lane => .d2,
                else => unreachable,
            };
            const vec_item = c.popItem();
            const vr = try c.materializeReadVec(vec_item);
            const base_reg = try c.emitMemBoundsCheck(sml.memarg, width);
            try c.emit32(ldr_base | (9 << 16) | (@as(u32, base_reg) << 5) | 10); // LDR* {W10|X10}, [Xbase, X9]
            const fused = try c.tryFuseDestVprLocal(instrs, pc.*);
            const vd = if (fused) |k| c.pinnedVpr(k) else if (vr.owned) vr.reg else try c.allocVReg();
            if (vd != vr.reg) try emitMovVec(c, vd, vr.reg);
            try emitInsGpr(c, vd, sml.lane, 10, elem);
            if (vr.owned and vr.reg != vd) c.freeFReg(vr.reg);
            if (fused != null) pc.* += 1 else try c.pushItem(.{ .vreg = vd });
        },
        .v128_store8_lane, .v128_store16_lane, .v128_store32_lane, .v128_store64_lane => {
            const sml = instr.imm.simd_memarg_lane;
            const width: u64 = switch (op) {
                .v128_store8_lane => 1,
                .v128_store16_lane => 2,
                .v128_store32_lane => 4,
                .v128_store64_lane => 8,
                else => unreachable,
            };
            const str_base: u32 = switch (op) {
                .v128_store8_lane => 0x3820_6800,
                .v128_store16_lane => 0x7820_6800,
                .v128_store32_lane => 0xb820_6800,
                .v128_store64_lane => 0xf820_6800,
                else => unreachable,
            };
            const elem: Elem = switch (op) {
                .v128_store8_lane => .b16,
                .v128_store16_lane => .h8,
                .v128_store32_lane => .s4,
                .v128_store64_lane => .d2,
                else => unreachable,
            };
            const vec_item = c.popItem();
            const vr = try c.materializeReadVec(vec_item);
            defer if (vr.owned) c.freeFReg(vr.reg);
            const base_reg = try c.emitMemBoundsCheck(sml.memarg, width);
            try emitUmov(c, 10, vr.reg, sml.lane, elem);
            try c.emit32(str_base | (9 << 16) | (@as(u32, base_reg) << 5) | 10); // STR* {W10|X10}, [Xbase, X9]
        },

        // ---- Splats, extract/replace lane, swizzle, shuffle ---------------
        .i8x16_splat => try emitSplat(c, .b16, false, instrs, pc),
        .i16x8_splat => try emitSplat(c, .h8, false, instrs, pc),
        .i32x4_splat => try emitSplat(c, .s4, false, instrs, pc),
        .f32x4_splat => try emitSplat(c, .s4, true, instrs, pc),
        .i64x2_splat => try emitSplat(c, .d2, false, instrs, pc),
        .f64x2_splat => try emitSplat(c, .d2, true, instrs, pc),
        .i8x16_extract_lane_s => try emitExtractInt(c, instr.imm.simd_lane.lane, .b16, true),
        .i8x16_extract_lane_u => try emitExtractInt(c, instr.imm.simd_lane.lane, .b16, false),
        .i16x8_extract_lane_s => try emitExtractInt(c, instr.imm.simd_lane.lane, .h8, true),
        .i16x8_extract_lane_u => try emitExtractInt(c, instr.imm.simd_lane.lane, .h8, false),
        .i32x4_extract_lane => try emitExtractInt(c, instr.imm.simd_lane.lane, .s4, false),
        .i64x2_extract_lane => try emitExtractInt(c, instr.imm.simd_lane.lane, .d2, false),
        .f32x4_extract_lane => {
            const v_item = c.popItem();
            const vr = try c.materializeReadVec(v_item);
            const fd = if (vr.owned) vr.reg else try c.allocFReg();
            const lane = instr.imm.simd_lane.lane;
            // DUP Sd, Vn.S[lane] (scalar DUP: 0x5e00_0400 | (imm5 << 16) | (vn << 5) | fd)
            try c.emit32(@as(u32, 0x5e00_0400) | (elemImm5(.s4, lane) << 16) | (@as(u32, vr.reg) << 5) | fd);
            if (vr.owned and vr.reg != fd) c.freeFReg(vr.reg);
            try c.pushItem(.{ .freg = fd });
        },
        .f64x2_extract_lane => {
            const v_item = c.popItem();
            const vr = try c.materializeReadVec(v_item);
            const fd = if (vr.owned) vr.reg else try c.allocFReg();
            const lane = instr.imm.simd_lane.lane;
            // DUP Dd, Vn.D[lane]
            try c.emit32(@as(u32, 0x5e00_0400) | (elemImm5(.d2, lane) << 16) | (@as(u32, vr.reg) << 5) | fd);
            if (vr.owned and vr.reg != fd) c.freeFReg(vr.reg);
            try c.pushItem(.{ .freg = fd });
        },
        .i8x16_replace_lane => try emitReplaceLane(c, instr.imm.simd_lane.lane, .b16, instrs, pc),
        .i16x8_replace_lane => try emitReplaceLane(c, instr.imm.simd_lane.lane, .h8, instrs, pc),
        .i32x4_replace_lane, .f32x4_replace_lane => try emitReplaceLane(c, instr.imm.simd_lane.lane, .s4, instrs, pc),
        .i64x2_replace_lane, .f64x2_replace_lane => try emitReplaceLane(c, instr.imm.simd_lane.lane, .d2, instrs, pc),
        .i8x16_swizzle, .i8x16_relaxed_swizzle => {
            const idx_item = c.popItem();
            const tbl_item = c.popItem();
            const tr = try c.materializeReadVec(tbl_item);
            const ir = try c.materializeReadVec(idx_item);
            const fused = try c.tryFuseDestVprLocal(instrs, pc.*);
            const vd = if (fused) |k| c.pinnedVpr(k) else if (tr.owned) tr.reg else if (ir.owned) ir.reg else try c.allocVReg();
            // TBL Vd.16B, {Vt.16B}, Vi.16B (ARMv8 TBL allows Vd to alias Vt or Vi!)
            try c.emit32(@as(u32, 0x4e00_0000) | (@as(u32, ir.reg) << 16) | (@as(u32, tr.reg) << 5) | vd);
            if (tr.owned and tr.reg != vd) c.freeFReg(tr.reg);
            if (ir.owned and ir.reg != vd) c.freeFReg(ir.reg);
            if (fused != null) pc.* += 1 else try c.pushItem(.{ .vreg = vd });
        },
        .i8x16_shuffle => try emitShuffle(c, instr.imm.simd_shuffle.lanes, instrs, pc),

        // ---- Bitwise & lane select ----------------------------------------
        .v128_not => try emitUnarySimd(c, 0x6e20_5800, instrs, pc),
        .v128_and => try emitBinSimd(c, 0x4e20_1c00, instrs, pc),
        .v128_andnot => try emitBinSimd(c, 0x4e60_1c00, instrs, pc),
        .v128_or => try emitBinSimd(c, 0x4ea0_1c00, instrs, pc),
        .v128_xor => try emitBinSimd(c, 0x6e20_1c00, instrs, pc),
        .v128_bitselect,
        .i8x16_relaxed_laneselect,
        .i16x8_relaxed_laneselect,
        .i32x4_relaxed_laneselect,
        .i64x2_relaxed_laneselect,
        => {
            const m_item = c.popItem();
            const b_item = c.popItem();
            const a_item = c.popItem();
            const ar = try c.materializeReadVec(a_item);
            const br = try c.materializeReadVec(b_item);
            const mr = try c.materializeReadVec(m_item);
            const fused = try c.tryFuseDestVprLocal(instrs, pc.*);
            const vd = if (fused) |k| c.pinnedVpr(k) else if (mr.owned) mr.reg else try c.allocVReg();
            var areg = ar.reg;
            var breg = br.reg;
            if (vd != mr.reg) {
                if (vd == areg) {
                    try emitMovVec(c, 28, areg);
                    areg = 28;
                }
                if (vd == breg) {
                    try emitMovVec(c, 29, breg);
                    breg = 29;
                }
                try emitMovVec(c, vd, mr.reg);
            }
            // BSL Vd.16B, Va.16B, Vb.16B
            try c.emit32(@as(u32, 0x6e60_1c00) | (@as(u32, breg) << 16) | (@as(u32, areg) << 5) | vd);
            if (ar.owned and ar.reg != vd) c.freeFReg(ar.reg);
            if (br.owned and br.reg != vd) c.freeFReg(br.reg);
            if (mr.owned and mr.reg != vd) c.freeFReg(mr.reg);
            if (fused != null) pc.* += 1 else try c.pushItem(.{ .vreg = vd });
        },

        // ---- Predicates & bitmasks ----------------------------------------
        .v128_any_true => {
            const v_item = c.popItem();
            const vr = try c.materializeReadVec(v_item);
            defer if (vr.owned) c.freeFReg(vr.reg);
            try emitUmov(c, 9, vr.reg, 0, .d2);
            try emitUmov(c, 10, vr.reg, 1, .d2);
            try c.emit32(@as(u32, 0xaa00_0000) | (10 << 16) | (9 << 5) | 9); // ORR X9, X9, X10
            try c.asm_.compareImmediate64(9, 0);
            const rd = try c.allocReg();
            try c.asm_.conditionalSet32(rd, .ne);
            try c.pushItem(.{ .reg = rd });
        },
        .i8x16_all_true => try emitAllTrue(c, 0x6e31_a800, .b16),
        .i16x8_all_true => try emitAllTrue(c, 0x6e71_a800, .h8),
        .i32x4_all_true => try emitAllTrue(c, 0x6eb1_a800, .s4),
        .i64x2_all_true => {
            const v_item = c.popItem();
            const vr = try c.materializeReadVec(v_item);
            defer if (vr.owned) c.freeFReg(vr.reg);
            try emitUmov(c, 9, vr.reg, 0, .d2);
            try emitUmov(c, 10, vr.reg, 1, .d2);
            try c.asm_.compareImmediate64(9, 0);
            try c.asm_.conditionalSet32(9, .ne);
            try c.asm_.compareImmediate64(10, 0);
            try c.asm_.conditionalSet32(10, .ne);
            const rd = try c.allocReg();
            try c.asm_.andRegister32(rd, 9, 10);
            try c.pushItem(.{ .reg = rd });
        },
        .i8x16_bitmask => {
            const v_item = c.popItem();
            const vr = try c.materializeReadVec(v_item);
            defer if (vr.owned) c.freeFReg(vr.reg);
            try c.emit32(@as(u32, 0x4f09_0400) | (@as(u32, vr.reg) << 5) | 28); // SSHR V28.16B, Vr, #7
            try emitLoadV128Const(c, 29, (@as(u128, 0x8040_2010_0804_0201) << 64) | 0x8040_2010_0804_0201);
            try c.emit32(@as(u32, 0x4e20_1c00) | (29 << 16) | (28 << 5) | 28); // AND V28, V28, V29
            // Three pairwise byte sums pack low-8 and high-8 bitmasks into V28.H[0] (1 single UMOV!).
            try c.emit32(@as(u32, 0x4e20_bc00) | (28 << 16) | (28 << 5) | 28); // ADDP V28.16B, V28, V28
            try c.emit32(@as(u32, 0x4e20_bc00) | (28 << 16) | (28 << 5) | 28);
            try c.emit32(@as(u32, 0x4e20_bc00) | (28 << 16) | (28 << 5) | 28);
            const rd = try c.allocReg();
            try emitUmov(c, rd, 28, 0, .h8);
            try c.pushItem(.{ .reg = rd });
        },
        .i16x8_bitmask => {
            const v_item = c.popItem();
            const vr = try c.materializeReadVec(v_item);
            defer if (vr.owned) c.freeFReg(vr.reg);
            try c.emit32(@as(u32, 0x4f11_0400) | (@as(u32, vr.reg) << 5) | 28);
            try emitLoadV128Const(c, 29, (@as(u128, 0x0080_0040_0020_0010) << 64) | 0x0008_0004_0002_0001);
            try c.emit32(@as(u32, 0x4e20_1c00) | (29 << 16) | (28 << 5) | 28);
            try c.emit32(@as(u32, 0x4e71_b800) | (28 << 5) | 28);
            const rd = try c.allocReg();
            try emitUmov(c, rd, 28, 0, .h8);
            try c.pushItem(.{ .reg = rd });
        },
        .i32x4_bitmask => {
            const v_item = c.popItem();
            const vr = try c.materializeReadVec(v_item);
            defer if (vr.owned) c.freeFReg(vr.reg);
            try c.emit32(@as(u32, 0x4f21_0400) | (@as(u32, vr.reg) << 5) | 28);
            try emitLoadV128Const(c, 29, (@as(u128, 0x0000_0008_0000_0004) << 64) | 0x0000_0002_0000_0001);
            try c.emit32(@as(u32, 0x4e20_1c00) | (29 << 16) | (28 << 5) | 28);
            try c.emit32(@as(u32, 0x4eb1_b800) | (28 << 5) | 28);
            const rd = try c.allocReg();
            try emitUmov(c, rd, 28, 0, .s4);
            try c.pushItem(.{ .reg = rd });
        },
        .i64x2_bitmask => {
            const v_item = c.popItem();
            const vr = try c.materializeReadVec(v_item);
            defer if (vr.owned) c.freeFReg(vr.reg);
            try emitUmov(c, 9, vr.reg, 0, .d2);
            try emitUmov(c, 10, vr.reg, 1, .d2);
            try c.emit32(@as(u32, 0xd37f_fc00) | (9 << 5) | 9); // LSR X9, X9, #63
            try c.emit32(@as(u32, 0xd37f_fc00) | (10 << 5) | 10); // LSR X10, X10, #63
            const rd = try c.allocReg();
            try c.emit32(@as(u32, 0xaa00_0400) | (10 << 16) | (9 << 5) | rd); // ORR Xd, X9, X10, LSL #1
            try c.pushItem(.{ .reg = rd });
        },

        // ---- Integer comparisons ------------------------------------------
        .i8x16_eq => try emitBinSimd(c, 0x6e20_8c00, instrs, pc),
        .i16x8_eq => try emitBinSimd(c, 0x6e60_8c00, instrs, pc),
        .i32x4_eq => try emitBinSimd(c, 0x6ea0_8c00, instrs, pc),
        .i64x2_eq => try emitBinSimd(c, 0x6ee0_8c00, instrs, pc),
        .i8x16_ne => try emitBinSimdNot(c, 0x6e20_8c00, instrs, pc),
        .i16x8_ne => try emitBinSimdNot(c, 0x6e60_8c00, instrs, pc),
        .i32x4_ne => try emitBinSimdNot(c, 0x6ea0_8c00, instrs, pc),
        .i64x2_ne => try emitBinSimdNot(c, 0x6ee0_8c00, instrs, pc),
        .i8x16_gt_s => try emitBinSimd(c, 0x4e20_3400, instrs, pc),
        .i16x8_gt_s => try emitBinSimd(c, 0x4e60_3400, instrs, pc),
        .i32x4_gt_s => try emitBinSimd(c, 0x4ea0_3400, instrs, pc),
        .i64x2_gt_s => try emitBinSimd(c, 0x4ee0_3400, instrs, pc),
        .i8x16_lt_s => try emitBinSimdSwap(c, 0x4e20_3400, instrs, pc),
        .i16x8_lt_s => try emitBinSimdSwap(c, 0x4e60_3400, instrs, pc),
        .i32x4_lt_s => try emitBinSimdSwap(c, 0x4ea0_3400, instrs, pc),
        .i64x2_lt_s => try emitBinSimdSwap(c, 0x4ee0_3400, instrs, pc),
        .i8x16_ge_s => try emitBinSimd(c, 0x4e20_3c00, instrs, pc),
        .i16x8_ge_s => try emitBinSimd(c, 0x4e60_3c00, instrs, pc),
        .i32x4_ge_s => try emitBinSimd(c, 0x4ea0_3c00, instrs, pc),
        .i64x2_ge_s => try emitBinSimd(c, 0x4ee0_3c00, instrs, pc),
        .i8x16_le_s => try emitBinSimdSwap(c, 0x4e20_3c00, instrs, pc),
        .i16x8_le_s => try emitBinSimdSwap(c, 0x4e60_3c00, instrs, pc),
        .i32x4_le_s => try emitBinSimdSwap(c, 0x4ea0_3c00, instrs, pc),
        .i64x2_le_s => try emitBinSimdSwap(c, 0x4ee0_3c00, instrs, pc),
        .i8x16_gt_u => try emitBinSimd(c, 0x6e20_3400, instrs, pc),
        .i16x8_gt_u => try emitBinSimd(c, 0x6e60_3400, instrs, pc),
        .i32x4_gt_u => try emitBinSimd(c, 0x6ea0_3400, instrs, pc),
        .i8x16_lt_u => try emitBinSimdSwap(c, 0x6e20_3400, instrs, pc),
        .i16x8_lt_u => try emitBinSimdSwap(c, 0x6e60_3400, instrs, pc),
        .i32x4_lt_u => try emitBinSimdSwap(c, 0x6ea0_3400, instrs, pc),
        .i8x16_ge_u => try emitBinSimd(c, 0x6e20_3c00, instrs, pc),
        .i16x8_ge_u => try emitBinSimd(c, 0x6e60_3c00, instrs, pc),
        .i32x4_ge_u => try emitBinSimd(c, 0x6ea0_3c00, instrs, pc),
        .i8x16_le_u => try emitBinSimdSwap(c, 0x6e20_3c00, instrs, pc),
        .i16x8_le_u => try emitBinSimdSwap(c, 0x6e60_3c00, instrs, pc),
        .i32x4_le_u => try emitBinSimdSwap(c, 0x6ea0_3c00, instrs, pc),

        // ---- Float comparisons --------------------------------------------
        .f32x4_eq => try emitBinSimd(c, 0x4e20_e400, instrs, pc),
        .f64x2_eq => try emitBinSimd(c, 0x4e60_e400, instrs, pc),
        .f32x4_ne => try emitBinSimdNot(c, 0x4e20_e400, instrs, pc),
        .f64x2_ne => try emitBinSimdNot(c, 0x4e60_e400, instrs, pc),
        .f32x4_gt => try emitBinSimd(c, 0x6ea0_e400, instrs, pc),
        .f64x2_gt => try emitBinSimd(c, 0x6ee0_e400, instrs, pc),
        .f32x4_lt => try emitBinSimdSwap(c, 0x6ea0_e400, instrs, pc),
        .f64x2_lt => try emitBinSimdSwap(c, 0x6ee0_e400, instrs, pc),
        .f32x4_ge => try emitBinSimd(c, 0x6e20_e400, instrs, pc),
        .f64x2_ge => try emitBinSimd(c, 0x6e60_e400, instrs, pc),
        .f32x4_le => try emitBinSimdSwap(c, 0x6e20_e400, instrs, pc),
        .f64x2_le => try emitBinSimdSwap(c, 0x6e60_e400, instrs, pc),

        // ---- Integer unary ------------------------------------------------
        .i8x16_abs => try emitUnarySimd(c, 0x4e20_b800, instrs, pc),
        .i16x8_abs => try emitUnarySimd(c, 0x4e60_b800, instrs, pc),
        .i32x4_abs => try emitUnarySimd(c, 0x4ea0_b800, instrs, pc),
        .i64x2_abs => try emitUnarySimd(c, 0x4ee0_b800, instrs, pc),
        .i8x16_neg => try emitUnarySimd(c, 0x6e20_b800, instrs, pc),
        .i16x8_neg => try emitUnarySimd(c, 0x6e60_b800, instrs, pc),
        .i32x4_neg => try emitUnarySimd(c, 0x6ea0_b800, instrs, pc),
        .i64x2_neg => try emitUnarySimd(c, 0x6ee0_b800, instrs, pc),
        .i8x16_popcnt => try emitUnarySimd(c, 0x4e20_5800, instrs, pc),

        // ---- Integer arithmetic -------------------------------------------
        .i8x16_add => try emitBinSimd(c, 0x4e20_8400, instrs, pc),
        .i16x8_add => try emitBinSimd(c, 0x4e60_8400, instrs, pc),
        .i32x4_add => try emitBinSimd(c, 0x4ea0_8400, instrs, pc),
        .i64x2_add => try emitBinSimd(c, 0x4ee0_8400, instrs, pc),
        .i8x16_sub => try emitBinSimd(c, 0x6e20_8400, instrs, pc),
        .i16x8_sub => try emitBinSimd(c, 0x6e60_8400, instrs, pc),
        .i32x4_sub => try emitBinSimd(c, 0x6ea0_8400, instrs, pc),
        .i64x2_sub => try emitBinSimd(c, 0x6ee0_8400, instrs, pc),
        .i8x16_add_sat_s => try emitBinSimd(c, 0x4e20_0c00, instrs, pc),
        .i16x8_add_sat_s => try emitBinSimd(c, 0x4e60_0c00, instrs, pc),
        .i8x16_add_sat_u => try emitBinSimd(c, 0x6e20_0c00, instrs, pc),
        .i16x8_add_sat_u => try emitBinSimd(c, 0x6e60_0c00, instrs, pc),
        .i8x16_sub_sat_s => try emitBinSimd(c, 0x4e20_2c00, instrs, pc),
        .i16x8_sub_sat_s => try emitBinSimd(c, 0x4e60_2c00, instrs, pc),
        .i8x16_sub_sat_u => try emitBinSimd(c, 0x6e20_2c00, instrs, pc),
        .i16x8_sub_sat_u => try emitBinSimd(c, 0x6e60_2c00, instrs, pc),
        .i16x8_mul => try emitIntMulSimd(c, 0x4e60_9c00, 0x4e60_9400, 0x6e60_9400, .i16x8_add, .i16x8_sub, instrs, pc),
        .i32x4_mul => try emitIntMulSimd(c, 0x4ea0_9c00, 0x4ea0_9400, 0x6ea0_9400, .i32x4_add, .i32x4_sub, instrs, pc),
        .i64x2_mul => {
            const b_item = c.popItem();
            const a_item = c.popItem();
            const ar = try c.materializeReadVec(a_item);
            const br = try c.materializeReadVec(b_item);
            try emitUmov(c, 9, ar.reg, 0, .d2);
            try emitUmov(c, 10, br.reg, 0, .d2);
            try c.asm_.multiply64(9, 9, 10);
            try emitInsGpr(c, 28, 0, 9, .d2);
            try emitUmov(c, 9, ar.reg, 1, .d2);
            try emitUmov(c, 10, br.reg, 1, .d2);
            try c.asm_.multiply64(9, 9, 10);
            try emitInsGpr(c, 28, 1, 9, .d2);
            const fused = try c.tryFuseDestVprLocal(instrs, pc.*);
            const vd = if (fused) |k| c.pinnedVpr(k) else if (ar.owned) ar.reg else if (br.owned) br.reg else try c.allocVReg();
            try emitMovVec(c, vd, 28);
            if (ar.owned and ar.reg != vd) c.freeFReg(ar.reg);
            if (br.owned and br.reg != vd) c.freeFReg(br.reg);
            if (fused != null) pc.* += 1 else try c.pushItem(.{ .vreg = vd });
        },
        .i8x16_min_s => try emitBinSimd(c, 0x4e20_6c00, instrs, pc),
        .i16x8_min_s => try emitBinSimd(c, 0x4e60_6c00, instrs, pc),
        .i32x4_min_s => try emitBinSimd(c, 0x4ea0_6c00, instrs, pc),
        .i8x16_min_u => try emitBinSimd(c, 0x6e20_6c00, instrs, pc),
        .i16x8_min_u => try emitBinSimd(c, 0x6e60_6c00, instrs, pc),
        .i32x4_min_u => try emitBinSimd(c, 0x6ea0_6c00, instrs, pc),
        .i8x16_max_s => try emitBinSimd(c, 0x4e20_6400, instrs, pc),
        .i16x8_max_s => try emitBinSimd(c, 0x4e60_6400, instrs, pc),
        .i32x4_max_s => try emitBinSimd(c, 0x4ea0_6400, instrs, pc),
        .i8x16_max_u => try emitBinSimd(c, 0x6e20_6400, instrs, pc),
        .i16x8_max_u => try emitBinSimd(c, 0x6e60_6400, instrs, pc),
        .i32x4_max_u => try emitBinSimd(c, 0x6ea0_6400, instrs, pc),
        .i8x16_avgr_u => try emitBinSimd(c, 0x6e20_1400, instrs, pc),
        .i16x8_avgr_u => try emitBinSimd(c, 0x6e60_1400, instrs, pc),
        .i16x8_q15mulr_sat_s, .i16x8_relaxed_q15mulr_s => try emitBinSimd(c, 0x6e60_b400, instrs, pc),

        // ---- Narrow, extend, extadd_pairwise, extmul, dot -----------------
        .i8x16_narrow_i16x8_s => try emitNarrow(c, 0x0e21_4800, 0x4e21_4800, instrs, pc),
        .i8x16_narrow_i16x8_u => try emitNarrow(c, 0x2e21_2800, 0x6e21_2800, instrs, pc),
        .i16x8_narrow_i32x4_s => try emitNarrow(c, 0x0e61_4800, 0x4e61_4800, instrs, pc),
        .i16x8_narrow_i32x4_u => try emitNarrow(c, 0x2e61_2800, 0x6e61_2800, instrs, pc),
        .i16x8_extend_low_i8x16_s => try emitUnarySimd(c, 0x0f08_a400, instrs, pc),
        .i16x8_extend_high_i8x16_s => try emitUnarySimd(c, 0x4f08_a400, instrs, pc),
        .i16x8_extend_low_i8x16_u => try emitUnarySimd(c, 0x2f08_a400, instrs, pc),
        .i16x8_extend_high_i8x16_u => try emitUnarySimd(c, 0x6f08_a400, instrs, pc),
        .i32x4_extend_low_i16x8_s => try emitUnarySimd(c, 0x0f10_a400, instrs, pc),
        .i32x4_extend_high_i16x8_s => try emitUnarySimd(c, 0x4f10_a400, instrs, pc),
        .i32x4_extend_low_i16x8_u => try emitUnarySimd(c, 0x2f10_a400, instrs, pc),
        .i32x4_extend_high_i16x8_u => try emitUnarySimd(c, 0x6f10_a400, instrs, pc),
        .i64x2_extend_low_i32x4_s => try emitUnarySimd(c, 0x0f20_a400, instrs, pc),
        .i64x2_extend_high_i32x4_s => try emitUnarySimd(c, 0x4f20_a400, instrs, pc),
        .i64x2_extend_low_i32x4_u => try emitUnarySimd(c, 0x2f20_a400, instrs, pc),
        .i64x2_extend_high_i32x4_u => try emitUnarySimd(c, 0x6f20_a400, instrs, pc),
        .i16x8_extadd_pairwise_i8x16_s => try emitUnarySimd(c, 0x4e20_2800, instrs, pc),
        .i16x8_extadd_pairwise_i8x16_u => try emitUnarySimd(c, 0x6e20_2800, instrs, pc),
        .i32x4_extadd_pairwise_i16x8_s => try emitUnarySimd(c, 0x4e60_2800, instrs, pc),
        .i32x4_extadd_pairwise_i16x8_u => try emitUnarySimd(c, 0x6e60_2800, instrs, pc),
        .i16x8_extmul_low_i8x16_s => try emitBinSimd(c, 0x0e20_c000, instrs, pc),
        .i16x8_extmul_high_i8x16_s => try emitBinSimd(c, 0x4e20_c000, instrs, pc),
        .i16x8_extmul_low_i8x16_u => try emitBinSimd(c, 0x2e20_c000, instrs, pc),
        .i16x8_extmul_high_i8x16_u => try emitBinSimd(c, 0x6e20_c000, instrs, pc),
        .i32x4_extmul_low_i16x8_s => try emitBinSimd(c, 0x0e60_c000, instrs, pc),
        .i32x4_extmul_high_i16x8_s => try emitBinSimd(c, 0x4e60_c000, instrs, pc),
        .i32x4_extmul_low_i16x8_u => try emitBinSimd(c, 0x2e60_c000, instrs, pc),
        .i32x4_extmul_high_i16x8_u => try emitBinSimd(c, 0x6e60_c000, instrs, pc),
        .i64x2_extmul_low_i32x4_s => try emitBinSimd(c, 0x0ea0_c000, instrs, pc),
        .i64x2_extmul_high_i32x4_s => try emitBinSimd(c, 0x4ea0_c000, instrs, pc),
        .i64x2_extmul_low_i32x4_u => try emitBinSimd(c, 0x2ea0_c000, instrs, pc),
        .i64x2_extmul_high_i32x4_u => try emitBinSimd(c, 0x6ea0_c000, instrs, pc),
        .i32x4_dot_i16x8_s => {
            const b_item = c.popItem();
            const a_item = c.popItem();
            const ar = try c.materializeReadVec(a_item);
            const br = try c.materializeReadVec(b_item);
            try c.emit32(@as(u32, 0x0e60_c000) | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 5) | 28); // SMULL V28.4S
            try c.emit32(@as(u32, 0x4e60_c000) | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 5) | 29); // SMULL2 V29.4S
            const fused = try c.tryFuseDestVprLocal(instrs, pc.*);
            const vd = if (fused) |k| c.pinnedVpr(k) else if (ar.owned) ar.reg else if (br.owned) br.reg else try c.allocVReg();
            try c.emit32(@as(u32, 0x4ea0_bc00) | (29 << 16) | (28 << 5) | vd); // ADDP Vd.4S, V28.4S, V29.4S
            if (ar.owned and ar.reg != vd) c.freeFReg(ar.reg);
            if (br.owned and br.reg != vd) c.freeFReg(br.reg);
            if (fused != null) pc.* += 1 else try c.pushItem(.{ .vreg = vd });
        },
        .i16x8_relaxed_dot_i8x16_i7x16_s => {
            const b_item = c.popItem();
            const a_item = c.popItem();
            const ar = try c.materializeReadVec(a_item);
            const br = try c.materializeReadVec(b_item);
            try c.emit32(@as(u32, 0x0e20_c000) | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 5) | 28);
            try c.emit32(@as(u32, 0x4e20_c000) | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 5) | 29);
            const fused = try c.tryFuseDestVprLocal(instrs, pc.*);
            const vd = if (fused) |k| c.pinnedVpr(k) else if (ar.owned) ar.reg else if (br.owned) br.reg else try c.allocVReg();
            try c.emit32(@as(u32, 0x4e60_bc00) | (29 << 16) | (28 << 5) | vd);
            if (ar.owned and ar.reg != vd) c.freeFReg(ar.reg);
            if (br.owned and br.reg != vd) c.freeFReg(br.reg);
            if (fused != null) pc.* += 1 else try c.pushItem(.{ .vreg = vd });
        },
        .i32x4_relaxed_dot_i8x16_i7x16_add_s => {
            const c_item = c.popItem();
            const b_item = c.popItem();
            const a_item = c.popItem();
            const ar = try c.materializeReadVec(a_item);
            const br = try c.materializeReadVec(b_item);
            const cr = try c.materializeReadVec(c_item);
            const fused = try c.tryFuseDestVprLocal(instrs, pc.*);
            if (c.has_dotprod) {
                // ARMv8.2-A DotProd single-instruction SDOT Vd.4S, Va.16B, Vb.16B (#488 / #1201)!
                const vd = if (fused) |k| c.pinnedVpr(k) else if (cr.owned) cr.reg else try c.allocVReg();
                var areg = ar.reg;
                var breg = br.reg;
                if (vd != cr.reg) {
                    if (vd == areg) {
                        try emitMovVec(c, 28, areg);
                        areg = 28;
                    }
                    if (vd == breg) {
                        try emitMovVec(c, 29, breg);
                        breg = 29;
                    }
                    try emitMovVec(c, vd, cr.reg);
                }
                try c.emit32(@as(u32, 0x4e80_9400) | (@as(u32, breg) << 16) | (@as(u32, areg) << 5) | vd);
                if (ar.owned and ar.reg != vd) c.freeFReg(ar.reg);
                if (br.owned and br.reg != vd) c.freeFReg(br.reg);
                if (cr.owned and cr.reg != vd) c.freeFReg(cr.reg);
                if (fused != null) pc.* += 1 else try c.pushItem(.{ .vreg = vd });
                return;
            }
            try c.emit32(@as(u32, 0x0e20_c000) | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 5) | 28);
            try c.emit32(@as(u32, 0x4e20_c000) | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 5) | 29);
            try c.emit32(@as(u32, 0x4e60_2800) | (28 << 5) | 28);
            try c.emit32(@as(u32, 0x4e60_2800) | (29 << 5) | 29);
            try c.emit32(@as(u32, 0x4ea0_bc00) | (29 << 16) | (28 << 5) | 28);
            const vd = if (fused) |k| c.pinnedVpr(k) else if (cr.owned) cr.reg else if (ar.owned) ar.reg else if (br.owned) br.reg else try c.allocVReg();
            try c.emit32(@as(u32, 0x4ea0_8400) | (@as(u32, cr.reg) << 16) | (28 << 5) | vd);
            if (ar.owned and ar.reg != vd) c.freeFReg(ar.reg);
            if (br.owned and br.reg != vd) c.freeFReg(br.reg);
            if (cr.owned and cr.reg != vd) c.freeFReg(cr.reg);
            if (fused != null) pc.* += 1 else try c.pushItem(.{ .vreg = vd });
        },

        // ---- Integer shifts -----------------------------------------------
        .i8x16_shl => try emitShiftSimd(c, .b16, 7, false, false, instrs, pc),
        .i8x16_shr_s => try emitShiftSimd(c, .b16, 7, true, true, instrs, pc),
        .i8x16_shr_u => try emitShiftSimd(c, .b16, 7, true, false, instrs, pc),
        .i16x8_shl => try emitShiftSimd(c, .h8, 15, false, false, instrs, pc),
        .i16x8_shr_s => try emitShiftSimd(c, .h8, 15, true, true, instrs, pc),
        .i16x8_shr_u => try emitShiftSimd(c, .h8, 15, true, false, instrs, pc),
        .i32x4_shl => try emitShiftSimd(c, .s4, 31, false, false, instrs, pc),
        .i32x4_shr_s => try emitShiftSimd(c, .s4, 31, true, true, instrs, pc),
        .i32x4_shr_u => try emitShiftSimd(c, .s4, 31, true, false, instrs, pc),
        .i64x2_shl => try emitShiftSimd(c, .d2, 63, false, false, instrs, pc),
        .i64x2_shr_s => try emitShiftSimd(c, .d2, 63, true, true, instrs, pc),
        .i64x2_shr_u => try emitShiftSimd(c, .d2, 63, true, false, instrs, pc),

        // ---- Float unary, arithmetic, min/max, pmin/pmax, FMA -------------
        .f32x4_abs => try emitUnarySimd(c, 0x4ea0_f800, instrs, pc),
        .f64x2_abs => try emitUnarySimd(c, 0x4ee0_f800, instrs, pc),
        .f32x4_neg => try emitUnarySimd(c, 0x6ea0_f800, instrs, pc),
        .f64x2_neg => try emitUnarySimd(c, 0x6ee0_f800, instrs, pc),
        .f32x4_sqrt => try emitUnarySimd(c, 0x6ea1_f800, instrs, pc),
        .f64x2_sqrt => try emitUnarySimd(c, 0x6ee1_f800, instrs, pc),
        .f32x4_ceil => try emitUnarySimd(c, 0x4ea1_8800, instrs, pc),
        .f64x2_ceil => try emitUnarySimd(c, 0x4ee1_8800, instrs, pc),
        .f32x4_floor => try emitUnarySimd(c, 0x4e21_9800, instrs, pc),
        .f64x2_floor => try emitUnarySimd(c, 0x4e61_9800, instrs, pc),
        .f32x4_trunc => try emitUnarySimd(c, 0x4ea1_9800, instrs, pc),
        .f64x2_trunc => try emitUnarySimd(c, 0x4ee1_9800, instrs, pc),
        .f32x4_nearest => try emitUnarySimd(c, 0x4e21_8800, instrs, pc),
        .f64x2_nearest => try emitUnarySimd(c, 0x4e61_8800, instrs, pc),
        .f32x4_add => try emitBinSimd(c, 0x4e20_d400, instrs, pc),
        .f64x2_add => try emitBinSimd(c, 0x4e60_d400, instrs, pc),
        .f32x4_sub => try emitBinSimd(c, 0x4ea0_d400, instrs, pc),
        .f64x2_sub => try emitBinSimd(c, 0x4ee0_d400, instrs, pc),
        .f32x4_mul => try emitBinSimd(c, 0x6e20_dc00, instrs, pc),
        .f64x2_mul => try emitBinSimd(c, 0x6e60_dc00, instrs, pc),
        .f32x4_div => try emitBinSimd(c, 0x6e20_fc00, instrs, pc),
        .f64x2_div => try emitBinSimd(c, 0x6e60_fc00, instrs, pc),
        .f32x4_min => try emitBinSimd(c, 0x4ea0_f400, instrs, pc),
        .f64x2_min => try emitBinSimd(c, 0x4ee0_f400, instrs, pc),
        .f32x4_max => try emitBinSimd(c, 0x4e20_f400, instrs, pc),
        .f64x2_max => try emitBinSimd(c, 0x4e60_f400, instrs, pc),
        .f32x4_pmin, .f32x4_relaxed_min => try emitPMinMax(c, 0x6ea0_e400, true, instrs, pc),
        .f32x4_pmax, .f32x4_relaxed_max => try emitPMinMax(c, 0x6ea0_e400, false, instrs, pc),
        .f64x2_pmin, .f64x2_relaxed_min => try emitPMinMax(c, 0x6ee0_e400, true, instrs, pc),
        .f64x2_pmax, .f64x2_relaxed_max => try emitPMinMax(c, 0x6ee0_e400, false, instrs, pc),
        .f32x4_relaxed_madd => try emitFma(c, 0x4e20_cc00, instrs, pc), // FMLA 4S
        .f32x4_relaxed_nmadd => try emitFma(c, 0x4ea0_cc00, instrs, pc), // FMLS 4S
        .f64x2_relaxed_madd => try emitFma(c, 0x4e60_cc00, instrs, pc), // FMLA 2D
        .f64x2_relaxed_nmadd => try emitFma(c, 0x4ee0_cc00, instrs, pc), // FMLS 2D

        // ---- Float <-> int & float width conversions ----------------------
        .i32x4_trunc_sat_f32x4_s, .i32x4_relaxed_trunc_f32x4_s => try emitUnarySimd(c, 0x4ea1_b800, instrs, pc),
        .i32x4_trunc_sat_f32x4_u, .i32x4_relaxed_trunc_f32x4_u => try emitUnarySimd(c, 0x6ea1_b800, instrs, pc),
        .f32x4_convert_i32x4_s => try emitUnarySimd(c, 0x4e21_d800, instrs, pc),
        .f32x4_convert_i32x4_u => try emitUnarySimd(c, 0x6e21_d800, instrs, pc),
        .f32x4_demote_f64x2_zero => try emitUnarySimd(c, 0x0e61_6800, instrs, pc),
        .f64x2_promote_low_f32x4 => try emitUnarySimd(c, 0x0e61_7800, instrs, pc),
        .f64x2_convert_low_i32x4_s => try emitUnarySimd2(c, 0x0f20_a400, 0x4e61_d800, instrs, pc),
        .f64x2_convert_low_i32x4_u => try emitUnarySimd2(c, 0x2f20_a400, 0x6e61_d800, instrs, pc),
        .i32x4_trunc_sat_f64x2_s_zero, .i32x4_relaxed_trunc_f64x2_s_zero => try emitUnarySimd2(c, 0x4ee1_b800, 0x0ea1_4800, instrs, pc),
        .i32x4_trunc_sat_f64x2_u_zero, .i32x4_relaxed_trunc_f64x2_u_zero => try emitUnarySimd2(c, 0x6ee1_b800, 0x2ea1_4800, instrs, pc),
    }
}

const Elem = enum { b16, h8, s4, d2 };

fn elemImm5(elem: Elem, lane: u8) u32 {
    return switch (elem) {
        .b16 => (@as(u32, lane) << 1) | 1,
        .h8 => (@as(u32, lane) << 2) | 2,
        .s4 => (@as(u32, lane) << 3) | 4,
        .d2 => (@as(u32, lane) << 4) | 8,
    };
}

pub fn emitMovVec(c: anytype, vd: u5, vn: u5) !void {
    if (vd == vn) return;
    // ORR Vd.16B, Vn.16B, Vn.16B
    try c.emit32(@as(u32, 0x4ea0_1c00) | (@as(u32, vn) << 16) | (@as(u32, vn) << 5) | vd);
}

pub fn emitZeroVec(c: anytype, vd: u5) !void {
    // MOVI Vd.16B, #0
    try c.emit32(@as(u32, 0x4f00_e400) | vd);
}

fn emitDupGpr(c: anytype, vd: u5, rn: u5, elem: Elem) !void {
    const imm5: u32 = switch (elem) {
        .b16 => 0b00001,
        .h8 => 0b00010,
        .s4 => 0b00100,
        .d2 => 0b01000,
    };
    try c.emit32(@as(u32, 0x4e00_0c00) | (imm5 << 16) | (@as(u32, rn) << 5) | vd);
}

fn emitInsGpr(c: anytype, vd: u5, lane: u8, rn: u5, elem: Elem) !void {
    try c.emit32(@as(u32, 0x4e00_1c00) | (elemImm5(elem, lane) << 16) | (@as(u32, rn) << 5) | vd);
}

fn emitUmov(c: anytype, rd: u5, vn: u5, lane: u8, elem: Elem) !void {
    const base: u32 = if (elem == .d2) 0x4e00_3c00 else 0x0e00_3c00;
    try c.emit32(base | (elemImm5(elem, lane) << 16) | (@as(u32, vn) << 5) | rd);
}

fn emitSmov(c: anytype, rd: u5, vn: u5, lane: u8, elem: Elem) !void {
    try c.emit32(@as(u32, 0x0e00_2c00) | (elemImm5(elem, lane) << 16) | (@as(u32, vn) << 5) | rd);
}

pub fn splatConstBits(elem: Elem, raw: u64) u128 {
    return switch (elem) {
        .b16 => @as(u128, @as(u8, @truncate(raw))) * 0x0101_0101_0101_0101_0101_0101_0101_0101,
        .h8 => @as(u128, @as(u16, @truncate(raw))) * 0x0001_0001_0001_0001_0001_0001_0001_0001,
        .s4 => @as(u128, @as(u32, @truncate(raw))) * 0x0000_0001_0000_0001_0000_0001_0000_0001,
        .d2 => @as(u128, raw) | (@as(u128, raw) << 64),
    };
}

pub fn splatBitsForSimdOp(op: simd.Op, raw: u64) ?u128 {
    return switch (op) {
        .i8x16_splat => splatConstBits(.b16, raw),
        .i16x8_splat => splatConstBits(.h8, raw),
        .i32x4_splat, .f32x4_splat => splatConstBits(.s4, raw),
        .i64x2_splat, .f64x2_splat => splatConstBits(.d2, raw),
        else => null,
    };
}

pub fn emitLoadV128Const(c: anytype, vd: u5, bits: u128) !void {
    if (bits == 0) {
        try emitZeroVec(c, vd);
        return;
    }
    // Single-instruction 1-cycle `MOVI Vd.16B, #imm8` for any repeated-byte vector!
    const b0: u8 = @truncate(bits);
    const rep16: u128 = @as(u128, b0) * 0x0101_0101_0101_0101_0101_0101_0101_0101;
    if (bits == rep16) {
        try emitAdvSimdImm8(c, 0x4f00_e400, vd, b0);
        return;
    }
    const lo: u64 = @truncate(bits);
    const hi: u64 = @truncate(bits >> 64);
    if (hi == lo) {
        // Check single-instruction repeated-16b/32b/64b MOVI / FMOV immediates!
        const w0: u32 = @truncate(lo);
        if (lo == (@as(u64, w0) | (@as(u64, w0) << 32))) {
            const h0: u16 = @truncate(w0);
            if (w0 == (@as(u32, h0) | (@as(u32, h0) << 16)) and h0 <= 255) {
                try emitAdvSimdImm8(c, 0x4f00_8400, vd, @intCast(h0)); // MOVI Vd.8H, #imm8
                return;
            }
            if (w0 <= 255) {
                try emitAdvSimdImm8(c, 0x4f00_0400, vd, @intCast(w0)); // MOVI Vd.4S, #imm8
                return;
            }
            if (encodeFmovImm8F32(w0)) |imm8| {
                try emitAdvSimdImm8(c, 0x4f00_f400, vd, imm8); // FMOV Vd.4S, #imm8
                return;
            }
            try c.asm_.movImmediate64(9, w0);
            try emitDupGpr(c, vd, 9, .s4);
            return;
        }
        if (encodeFmovImm8F64(lo)) |imm8| {
            try emitAdvSimdImm8(c, 0x6f00_f400, vd, imm8); // FMOV Vd.2D, #imm8
            return;
        }
        try c.asm_.movImmediate64(9, lo);
        try emitDupGpr(c, vd, 9, .d2);
    } else {
        try c.asm_.movImmediate64(9, lo);
        try emitInsGpr(c, vd, 0, 9, .d2);
        try c.asm_.movImmediate64(9, hi);
        try emitInsGpr(c, vd, 1, 9, .d2);
    }
}

fn emitLoadSplat(c: anytype, memarg: types.Instr.MemArg, width: u64, size_enc: u32, instrs: []const types.Instr, pc: *usize) !void {
    const base_reg = try c.emitMemBoundsCheck(memarg, width);
    const fused = try c.tryFuseDestVprLocal(instrs, pc.*);
    const vd = if (fused) |k| c.pinnedVpr(k) else try c.allocVReg();
    // NEON-native load-and-replicate: ADD X9, Xbase, X9; LD1R {Vd.<T>}, [X9] (zero GPR->NEON crossing!).
    try c.asm_.addRegister64(9, base_reg, 9);
    try c.emit32(@as(u32, 0x4d40_c000) | (size_enc << 10) | (9 << 5) | vd);
    if (fused != null) pc.* += 1 else try c.pushItem(.{ .vreg = vd });
}

fn emitLoadExtend(c: anytype, memarg: types.Instr.MemArg, ext_base: u32, instrs: []const types.Instr, pc: *usize) !void {
    const base_reg = try c.emitMemBoundsCheck(memarg, 8);
    const fused = try c.tryFuseDestVprLocal(instrs, pc.*);
    const vd = if (fused) |k| c.pinnedVpr(k) else try c.allocVReg();
    try c.emit32(@as(u32, 0xfc60_6800) | (9 << 16) | (@as(u32, base_reg) << 5) | vd); // LDR Dd, [Xbase, X9]
    try c.emit32(ext_base | (@as(u32, vd) << 5) | vd);
    if (fused != null) pc.* += 1 else try c.pushItem(.{ .vreg = vd });
}

pub fn encodeFmovImm8F32(bits: u32) ?u8 {
    // ARM64 VFPExpandImm(imm8, 32): sign=a, exp=NOT(b):bbbbb:cd (124..131), frac=efgh:0^19
    if ((bits & 0x7_ffff) != 0) return null;
    const exp: u32 = (bits >> 23) & 0xff;
    if (exp < 124 or exp > 131) return null;
    const a: u8 = @intCast((bits >> 31) & 1);
    const b: u8 = @intCast(((exp >> 7) & 1) ^ 1);
    const cd: u8 = @intCast(exp & 3);
    const efgh: u8 = @intCast((bits >> 19) & 0xf);
    return (a << 7) | (b << 6) | (cd << 4) | efgh;
}

pub fn encodeFmovImm8F64(bits: u64) ?u8 {
    // ARM64 VFPExpandImm(imm8, 64): sign=a, exp=NOT(b):bbbbbbbb:cd (1020..1027), frac=efgh:0^48
    if ((bits & 0xffff_ffff_ffff) != 0) return null;
    const exp: u64 = (bits >> 52) & 0x7ff;
    if (exp < 1020 or exp > 1027) return null;
    const a: u8 = @intCast((bits >> 63) & 1);
    const b: u8 = @intCast(((exp >> 10) & 1) ^ 1);
    const cd: u8 = @intCast(exp & 3);
    const efgh: u8 = @intCast((bits >> 48) & 0xf);
    return (a << 7) | (b << 6) | (cd << 4) | efgh;
}

fn emitAdvSimdImm8(c: anytype, base: u32, vd: u5, imm8: u8) !void {
    const abc: u32 = (imm8 >> 5) & 7;
    const defgh: u32 = imm8 & 0x1f;
    try c.emit32(base | (abc << 16) | (defgh << 5) | vd);
}

fn emitSplat(c: anytype, elem: Elem, is_float: bool, instrs: []const types.Instr, pc: *usize) !void {
    const val_item = c.popItem();
    // Hoisted constant hit (#1209) + single-instruction NEON MOVI/FMOV fast path (#1207):
    // avoids GPR MOVZ/MOVK + cross-domain GPR->NEON DUP latency inside loops!
    if (val_item == .const_u64) {
        const raw = val_item.const_u64;
        const bits = splatConstBits(elem, raw);
        const fused = try c.tryFuseDestVprLocal(instrs, pc.*);
        if (c.findHoistedVConst(bits)) |vr| {
            if (fused) |k| {
                try emitMovVec(c, c.pinnedVpr(k), vr);
                pc.* += 1;
            } else {
                try c.pushItem(.{ .vconst_reg = vr });
            }
            return;
        }
        const vd = if (fused) |k| c.pinnedVpr(k) else try c.allocVReg();
        if (is_float and elem == .s4) {
            const b32: u32 = @truncate(raw);
            if (b32 == 0) {
                try emitAdvSimdImm8(c, 0x4f00_0400, vd, 0); // MOVI Vd.4S, #0
            } else if (encodeFmovImm8F32(b32)) |imm8| {
                try emitAdvSimdImm8(c, 0x4f00_f400, vd, imm8); // FMOV Vd.4S, #imm8
            } else {
                try c.asm_.movImmediate64(9, b32);
                try emitDupGpr(c, vd, 9, .s4);
            }
            if (fused != null) pc.* += 1 else try c.pushItem(.{ .vreg = vd });
            return;
        }
        if (is_float and elem == .d2) {
            if (raw == 0) {
                try emitAdvSimdImm8(c, 0x4f00_e400, vd, 0); // MOVI Vd.16B, #0
            } else if (encodeFmovImm8F64(raw)) |imm8| {
                try emitAdvSimdImm8(c, 0x6f00_f400, vd, imm8); // FMOV Vd.2D, #imm8
            } else {
                try c.asm_.movImmediate64(9, raw);
                try emitDupGpr(c, vd, 9, .d2);
            }
            if (fused != null) pc.* += 1 else try c.pushItem(.{ .vreg = vd });
            return;
        }
        switch (elem) {
            .b16 => {
                try emitAdvSimdImm8(c, 0x4f00_e400, vd, @truncate(raw)); // MOVI Vd.16B, #imm8
                if (fused != null) pc.* += 1 else try c.pushItem(.{ .vreg = vd });
                return;
            },
            .h8 => {
                const v16: u16 = @truncate(raw);
                if (v16 <= 255) {
                    try emitAdvSimdImm8(c, 0x4f00_8400, vd, @intCast(v16)); // MOVI Vd.8H, #imm8
                    if (fused != null) pc.* += 1 else try c.pushItem(.{ .vreg = vd });
                    return;
                }
            },
            .s4 => {
                const v32: u32 = @truncate(raw);
                if (v32 <= 255) {
                    try emitAdvSimdImm8(c, 0x4f00_0400, vd, @intCast(v32)); // MOVI Vd.4S, #imm8
                    if (fused != null) pc.* += 1 else try c.pushItem(.{ .vreg = vd });
                    return;
                }
            },
            .d2 => {
                if (raw == 0) {
                    try emitAdvSimdImm8(c, 0x4f00_e400, vd, 0); // MOVI Vd.16B, #0
                    if (fused != null) pc.* += 1 else try c.pushItem(.{ .vreg = vd });
                    return;
                } else if (raw == std.math.maxInt(u64)) {
                    try emitAdvSimdImm8(c, 0x4f00_e400, vd, 0xff); // MOVI Vd.16B, #0xff
                    if (fused != null) pc.* += 1 else try c.pushItem(.{ .vreg = vd });
                    return;
                }
            },
        }
        try c.asm_.movImmediate64(9, raw);
        try emitDupGpr(c, vd, 9, elem);
        if (fused != null) pc.* += 1 else try c.pushItem(.{ .vreg = vd });
        return;
    }
    // FP-native fast path: avoid NEON->GPR->NEON cross-domain round-trip when scalar is already in FPR!
    if ((elem == .s4 or elem == .d2) and (val_item == .freg or val_item == .flocal_reg)) {
        const src_reg: u5 = if (val_item == .freg) val_item.freg else c.pinnedFpr(val_item.flocal_reg);
        const owned = val_item == .freg;
        const fused = try c.tryFuseDestVprLocal(instrs, pc.*);
        const vd = if (fused) |k| c.pinnedVpr(k) else if (owned) src_reg else try c.allocVReg();
        // DUP Vd.{4S|2D}, Vsrc.{S|D}[0]
        try c.emit32(@as(u32, 0x4e00_0400) | (elemImm5(elem, 0) << 16) | (@as(u32, src_reg) << 5) | vd);
        if (owned and src_reg != vd) c.freeFReg(src_reg);
        if (fused != null) pc.* += 1 else try c.pushItem(.{ .vreg = vd });
        return;
    }
    try c.materializeInto(val_item, 9);
    const fused = try c.tryFuseDestVprLocal(instrs, pc.*);
    const vd = if (fused) |k| c.pinnedVpr(k) else try c.allocVReg();
    try emitDupGpr(c, vd, 9, elem);
    if (fused != null) pc.* += 1 else try c.pushItem(.{ .vreg = vd });
}

fn emitExtractInt(c: anytype, lane: u8, elem: Elem, signed: bool) !void {
    const v_item = c.popItem();
    const vr = try c.materializeReadVec(v_item);
    defer if (vr.owned) c.freeFReg(vr.reg);
    const rd = try c.allocReg();
    if (signed) try emitSmov(c, rd, vr.reg, lane, elem) else try emitUmov(c, rd, vr.reg, lane, elem);
    try c.pushItem(.{ .reg = rd });
}

fn emitReplaceLane(c: anytype, lane: u8, elem: Elem, instrs: []const types.Instr, pc: *usize) !void {
    const val_item = c.popItem();
    const vec_item = c.popItem();
    try c.materializeInto(val_item, 9);
    const vr = try c.materializeReadVec(vec_item);
    const fused = try c.tryFuseDestVprLocal(instrs, pc.*);
    const vd = if (fused) |k| c.pinnedVpr(k) else if (vr.owned) vr.reg else try c.allocVReg();
    if (vd != vr.reg) try emitMovVec(c, vd, vr.reg);
    try emitInsGpr(c, vd, lane, 9, elem);
    if (vr.owned and vr.reg != vd) c.freeFReg(vr.reg);
    if (fused != null) pc.* += 1 else try c.pushItem(.{ .vreg = vd });
}

fn emitAllTrue(c: anytype, uminv_base: u32, elem: Elem) !void {
    const v_item = c.popItem();
    const vr = try c.materializeReadVec(v_item);
    defer if (vr.owned) c.freeFReg(vr.reg);
    try c.emit32(uminv_base | (@as(u32, vr.reg) << 5) | 28);
    try emitUmov(c, 9, 28, 0, elem);
    try c.asm_.compareImmediate32(9, 0);
    const rd = try c.allocReg();
    try c.asm_.conditionalSet32(rd, .ne);
    try c.pushItem(.{ .reg = rd });
}

fn emitUnarySimd(c: anytype, base: u32, instrs: []const types.Instr, pc: *usize) !void {
    const a_item = c.popItem();
    const ar = try c.materializeReadVec(a_item);
    const fused = try c.tryFuseDestVprLocal(instrs, pc.*);
    const vd = if (fused) |k| c.pinnedVpr(k) else if (ar.owned) ar.reg else try c.allocVReg();
    try c.emit32(base | (@as(u32, ar.reg) << 5) | vd);
    if (ar.owned and ar.reg != vd) c.freeFReg(ar.reg);
    if (fused != null) pc.* += 1 else try c.pushItem(.{ .vreg = vd });
}

fn emitUnarySimd2(c: anytype, base1: u32, base2: u32, instrs: []const types.Instr, pc: *usize) !void {
    const a_item = c.popItem();
    const ar = try c.materializeReadVec(a_item);
    const fused = try c.tryFuseDestVprLocal(instrs, pc.*);
    const vd = if (fused) |k| c.pinnedVpr(k) else if (ar.owned) ar.reg else try c.allocVReg();
    try c.emit32(base1 | (@as(u32, ar.reg) << 5) | vd);
    try c.emit32(base2 | (@as(u32, vd) << 5) | vd);
    if (ar.owned and ar.reg != vd) c.freeFReg(ar.reg);
    if (fused != null) pc.* += 1 else try c.pushItem(.{ .vreg = vd });
}

fn emitBinSimd(c: anytype, base: u32, instrs: []const types.Instr, pc: *usize) !void {
    const b_item = c.popItem();
    const a_item = c.popItem();
    const ar = try c.materializeReadVec(a_item);
    const br = try c.materializeReadVec(b_item);
    const fused = try c.tryFuseDestVprLocal(instrs, pc.*);
    const vd = if (fused) |k| c.pinnedVpr(k) else if (ar.owned) ar.reg else if (br.owned) br.reg else try c.allocVReg();
    try c.emit32(base | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 5) | vd);
    if (ar.owned and ar.reg != vd) c.freeFReg(ar.reg);
    if (br.owned and br.reg != vd) c.freeFReg(br.reg);
    if (fused != null) pc.* += 1 else try c.pushItem(.{ .vreg = vd });
}

fn emitBinSimdSwap(c: anytype, base: u32, instrs: []const types.Instr, pc: *usize) !void {
    const b_item = c.popItem();
    const a_item = c.popItem();
    const ar = try c.materializeReadVec(a_item);
    const br = try c.materializeReadVec(b_item);
    const fused = try c.tryFuseDestVprLocal(instrs, pc.*);
    const vd = if (fused) |k| c.pinnedVpr(k) else if (ar.owned) ar.reg else if (br.owned) br.reg else try c.allocVReg();
    try c.emit32(base | (@as(u32, ar.reg) << 16) | (@as(u32, br.reg) << 5) | vd);
    if (ar.owned and ar.reg != vd) c.freeFReg(ar.reg);
    if (br.owned and br.reg != vd) c.freeFReg(br.reg);
    if (fused != null) pc.* += 1 else try c.pushItem(.{ .vreg = vd });
}

fn emitBinSimdNot(c: anytype, base: u32, instrs: []const types.Instr, pc: *usize) !void {
    const b_item = c.popItem();
    const a_item = c.popItem();
    const ar = try c.materializeReadVec(a_item);
    const br = try c.materializeReadVec(b_item);
    const fused = try c.tryFuseDestVprLocal(instrs, pc.*);
    const vd = if (fused) |k| c.pinnedVpr(k) else if (ar.owned) ar.reg else if (br.owned) br.reg else try c.allocVReg();
    try c.emit32(base | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 5) | vd);
    try c.emit32(@as(u32, 0x6e20_5800) | (@as(u32, vd) << 5) | vd); // MVN Vd.16B, Vd.16B
    if (ar.owned and ar.reg != vd) c.freeFReg(ar.reg);
    if (br.owned and br.reg != vd) c.freeFReg(br.reg);
    if (fused != null) pc.* += 1 else try c.pushItem(.{ .vreg = vd });
}

fn emitNarrow(c: anytype, base_lo: u32, base_hi: u32, instrs: []const types.Instr, pc: *usize) !void {
    const b_item = c.popItem();
    const a_item = c.popItem();
    const ar = try c.materializeReadVec(a_item);
    const br = try c.materializeReadVec(b_item);
    const fused = try c.tryFuseDestVprLocal(instrs, pc.*);
    const vd = if (fused) |k| c.pinnedVpr(k) else if (ar.owned) ar.reg else try c.allocVReg();
    var breg = br.reg;
    if (vd == breg) {
        try emitMovVec(c, 28, breg);
        breg = 28;
    }
    try c.emit32(base_lo | (@as(u32, ar.reg) << 5) | vd);
    try c.emit32(base_hi | (@as(u32, breg) << 5) | vd);
    if (ar.owned and ar.reg != vd) c.freeFReg(ar.reg);
    if (br.owned and br.reg != vd) c.freeFReg(br.reg);
    if (fused != null) pc.* += 1 else try c.pushItem(.{ .vreg = vd });
}

fn emitPMinMax(c: anytype, fcmgt_base: u32, is_min: bool, instrs: []const types.Instr, pc: *usize) !void {
    const b_item = c.popItem();
    const a_item = c.popItem();
    const ar = try c.materializeReadVec(a_item);
    const br = try c.materializeReadVec(b_item);
    // Compute mask into V28 so Va and Vb stay untouched.
    if (is_min) {
        try c.emit32(fcmgt_base | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 5) | 28);
    } else {
        try c.emit32(fcmgt_base | (@as(u32, ar.reg) << 16) | (@as(u32, br.reg) << 5) | 28);
    }
    try c.emit32(@as(u32, 0x6e60_1c00) | (@as(u32, ar.reg) << 16) | (@as(u32, br.reg) << 5) | 28); // BSL V28, Vb, Va
    const fused = try c.tryFuseDestVprLocal(instrs, pc.*);
    const vd = if (fused) |k| c.pinnedVpr(k) else if (ar.owned) ar.reg else if (br.owned) br.reg else try c.allocVReg();
    try emitMovVec(c, vd, 28);
    if (ar.owned and ar.reg != vd) c.freeFReg(ar.reg);
    if (br.owned and br.reg != vd) c.freeFReg(br.reg);
    if (fused != null) pc.* += 1 else try c.pushItem(.{ .vreg = vd });
}

fn emitFma(c: anytype, base: u32, instrs: []const types.Instr, pc: *usize) !void {
    // Wasm order: a * b + c (pops c, b, a). AArch64 FMLA/FMLS: Vd = Vd +- Va * Vb.
    const c_item = c.popItem();
    const b_item = c.popItem();
    const a_item = c.popItem();
    const ar = try c.materializeReadVec(a_item);
    const br = try c.materializeReadVec(b_item);
    const cr = try c.materializeReadVec(c_item);
    const fused = try c.tryFuseDestVprLocal(instrs, pc.*);
    const vd = if (fused) |k| c.pinnedVpr(k) else if (cr.owned) cr.reg else try c.allocVReg();
    var areg = ar.reg;
    var breg = br.reg;
    if (vd != cr.reg) {
        if (vd == areg) {
            try emitMovVec(c, 28, areg);
            areg = 28;
        }
        if (vd == breg) {
            try emitMovVec(c, 29, breg);
            breg = 29;
        }
        try emitMovVec(c, vd, cr.reg);
    }
    // Single-instruction FMLA/FMLS straight into pinned accumulator when c == dst!
    try c.emit32(base | (@as(u32, breg) << 16) | (@as(u32, areg) << 5) | vd);
    if (ar.owned and ar.reg != vd) c.freeFReg(ar.reg);
    if (br.owned and br.reg != vd) c.freeFReg(br.reg);
    if (cr.owned and cr.reg != vd) c.freeFReg(cr.reg);
    if (fused != null) pc.* += 1 else try c.pushItem(.{ .vreg = vd });
}

fn emitIntMulSimd(
    c: anytype,
    mul_base: u32,
    mla_base: u32,
    mls_base: u32,
    add_op: simd.Op,
    sub_op: simd.Op,
    instrs: []const types.Instr,
    pc: *usize,
) !void {
    // Fuse `c + a * b` -> MLA / `c - a * b` -> MLS (exact 2's-complement wraparound!).
    if (pc.* + 1 < instrs.len and instrs[pc.* + 1].op == .simd and instrs[pc.* + 1].imm == .simd and
        c.vstack.items.len > c.control.items[c.control.items.len - 1].base_sp + 2)
    {
        const next_simd = instrs[pc.* + 1].imm.simd;
        if (next_simd == add_op or next_simd == sub_op) {
            const b_item = c.popItem();
            const a_item = c.popItem();
            const c_item = c.popItem();
            const ar = try c.materializeReadVec(a_item);
            const br = try c.materializeReadVec(b_item);
            const cr = try c.materializeReadVec(c_item);
            const fused = try c.tryFuseDestVprLocal(instrs, pc.* + 1);
            const vd = if (fused) |k| c.pinnedVpr(k) else if (cr.owned) cr.reg else try c.allocVReg();
            var areg = ar.reg;
            var breg = br.reg;
            if (vd != cr.reg) {
                if (vd == areg) {
                    try emitMovVec(c, 28, areg);
                    areg = 28;
                }
                if (vd == breg) {
                    try emitMovVec(c, 29, breg);
                    breg = 29;
                }
                try emitMovVec(c, vd, cr.reg);
            }
            const base = if (next_simd == add_op) mla_base else mls_base;
            try c.emit32(base | (@as(u32, breg) << 16) | (@as(u32, areg) << 5) | vd);
            if (ar.owned and ar.reg != vd) c.freeFReg(ar.reg);
            if (br.owned and br.reg != vd) c.freeFReg(br.reg);
            if (cr.owned and cr.reg != vd) c.freeFReg(cr.reg);
            if (fused != null) {
                pc.* += 2;
            } else {
                pc.* += 1;
                try c.pushItem(.{ .vreg = vd });
            }
            return;
        }
    }
    try emitBinSimd(c, mul_base, instrs, pc);
}

fn matchPermute(lanes: [16]u8, comptime kind: enum { uzp1, uzp2, trn1, trn2, zip1, zip2 }, size: u2, s0: u8, s1: u8) bool {
    const elem_bytes: usize = @as(usize, 1) << size;
    const num_elems: usize = 16 / elem_bytes;
    const half: usize = num_elems / 2;
    var expected: [16]u8 = undefined;
    for (0..num_elems) |e| {
        const src_base: u8 = switch (kind) {
            .uzp1 => if (e < half) s0 + @as(u8, @intCast((2 * e) * elem_bytes)) else s1 + @as(u8, @intCast((2 * (e - half)) * elem_bytes)),
            .uzp2 => if (e < half) s0 + @as(u8, @intCast((2 * e + 1) * elem_bytes)) else s1 + @as(u8, @intCast((2 * (e - half) + 1) * elem_bytes)),
            .trn1 => if ((e & 1) == 0) s0 + @as(u8, @intCast(e * elem_bytes)) else s1 + @as(u8, @intCast((e - 1) * elem_bytes)),
            .trn2 => if ((e & 1) == 0) s0 + @as(u8, @intCast((e + 1) * elem_bytes)) else s1 + @as(u8, @intCast(e * elem_bytes)),
            .zip1 => if ((e & 1) == 0) s0 + @as(u8, @intCast((e / 2) * elem_bytes)) else s1 + @as(u8, @intCast((e / 2) * elem_bytes)),
            .zip2 => if ((e & 1) == 0) s0 + @as(u8, @intCast((half + e / 2) * elem_bytes)) else s1 + @as(u8, @intCast((half + e / 2) * elem_bytes)),
        };
        for (0..elem_bytes) |bi| {
            expected[e * elem_bytes + bi] = src_base + @as(u8, @intCast(bi));
        }
    }
    return std.mem.eql(u8, &lanes, &expected);
}

fn emitShuffle(c: anytype, lanes: [16]u8, instrs: []const types.Instr, pc: *usize) !void {
    const b_item = c.popItem();
    const a_item = c.popItem();
    const ar = try c.materializeReadVec(a_item);
    const br = try c.materializeReadVec(b_item);
    const fused = try c.tryFuseDestVprLocal(instrs, pc.*);
    const vd = if (fused) |k| c.pinnedVpr(k) else if (ar.owned) ar.reg else if (br.owned) br.reg else try c.allocVReg();

    // 1. Identity (`0..15` -> Va, `16..31` -> Vb)
    var is_id_a = true;
    var is_id_b = true;
    var all_a = true;
    var all_b = true;
    for (lanes, 0..) |l, i| {
        if (l != i) is_id_a = false;
        if (l != i + 16) is_id_b = false;
        if (l >= 16) all_a = false else all_b = false;
    }
    if (is_id_a or is_id_b) {
        try emitMovVec(c, vd, if (is_id_a) ar.reg else br.reg);
        if (ar.owned and ar.reg != vd) c.freeFReg(ar.reg);
        if (br.owned and br.reg != vd) c.freeFReg(br.reg);
        if (fused != null) pc.* += 1 else try c.pushItem(.{ .vreg = vd });
        return;
    }

    // 2. Lane splat (`DUP Vd.{16B|8H|4S|2D}, Vsrc.{B|H|S|D}[lane]`)
    inline for (.{
        .{ .elem = Elem.b16, .width = @as(u8, 1) },
        .{ .elem = Elem.h8, .width = @as(u8, 2) },
        .{ .elem = Elem.s4, .width = @as(u8, 4) },
        .{ .elem = Elem.d2, .width = @as(u8, 8) },
    }) |spec| {
        const base_l = lanes[0];
        if ((base_l % spec.width) == 0) {
            var ok = true;
            for (lanes, 0..) |l, i| {
                if (l != base_l + @as(u8, @intCast(i % spec.width))) {
                    ok = false;
                    break;
                }
            }
            if (ok) {
                const src = if (base_l < 16) ar.reg else br.reg;
                const lane_idx: u8 = (base_l % 16) / spec.width;
                try c.emit32(@as(u32, 0x4e00_0400) | (elemImm5(spec.elem, lane_idx) << 16) | (@as(u32, src) << 5) | vd);
                if (ar.owned and ar.reg != vd) c.freeFReg(ar.reg);
                if (br.owned and br.reg != vd) c.freeFReg(br.reg);
                if (fused != null) pc.* += 1 else try c.pushItem(.{ .vreg = vd });
                return;
            }
        }
    }

    // 3. Contiguous extract / rotate (`EXT Vd.16B, Vn.16B, Vm.16B, #imm4`)
    const start0 = lanes[0];
    if (start0 >= 1 and start0 <= 15) {
        var ext_ab = true;
        var ext_aa = true;
        for (lanes, 0..) |l, i| {
            const idx: u8 = @intCast(i);
            if (l != start0 + idx) ext_ab = false;
            if (l != (start0 + idx) % 16) ext_aa = false;
        }
        if (ext_ab or ext_aa) {
            const vm = if (ext_ab) br.reg else ar.reg;
            try c.emit32(@as(u32, 0x6e00_0000) | (@as(u32, vm) << 16) | (@as(u32, start0) << 11) | (@as(u32, ar.reg) << 5) | vd);
            if (ar.owned and ar.reg != vd) c.freeFReg(ar.reg);
            if (br.owned and br.reg != vd) c.freeFReg(br.reg);
            if (fused != null) pc.* += 1 else try c.pushItem(.{ .vreg = vd });
            return;
        }
    } else if (start0 >= 17 and start0 <= 31) {
        const imm4: u8 = start0 - 16;
        var ext_ba = true;
        var ext_bb = true;
        for (lanes, 0..) |l, i| {
            const idx: u8 = @intCast(i);
            if (l != (start0 + idx) % 32) ext_ba = false;
            if (l != 16 + ((imm4 + idx) % 16)) ext_bb = false;
        }
        if (ext_ba or ext_bb) {
            const vm = if (ext_ba) ar.reg else br.reg;
            try c.emit32(@as(u32, 0x6e00_0000) | (@as(u32, vm) << 16) | (@as(u32, imm4) << 11) | (@as(u32, br.reg) << 5) | vd);
            if (ar.owned and ar.reg != vd) c.freeFReg(ar.reg);
            if (br.owned and br.reg != vd) c.freeFReg(br.reg);
            if (fused != null) pc.* += 1 else try c.pushItem(.{ .vreg = vd });
            return;
        }
    }

    // 4. Single-source element reverses (`REV64` / `REV32` / `REV16`)
    if (all_a or all_b) {
        const src = if (all_a) ar.reg else br.reg;
        const off: u8 = if (all_a) 0 else 16;
        const rev_specs = [_]struct { xor_mask: u8, enc: u32 }{
            .{ .xor_mask = 7, .enc = 0x4e20_0800 }, // REV64 .16B
            .{ .xor_mask = 3, .enc = 0x6e20_0800 }, // REV32 .16B
            .{ .xor_mask = 1, .enc = 0x4e20_1800 }, // REV16 .16B
            .{ .xor_mask = 4, .enc = 0x4ea0_0800 }, // REV64 .4S
            .{ .xor_mask = 6, .enc = 0x4e60_0800 }, // REV64 .8H
            .{ .xor_mask = 2, .enc = 0x6e60_0800 }, // REV32 .8H
        };
        for (rev_specs) |rs| {
            var ok = true;
            for (lanes, 0..) |l, i| {
                if (l != off + (@as(u8, @intCast(i)) ^ rs.xor_mask)) {
                    ok = false;
                    break;
                }
            }
            if (ok) {
                try c.emit32(rs.enc | (@as(u32, src) << 5) | vd);
                if (ar.owned and ar.reg != vd) c.freeFReg(ar.reg);
                if (br.owned and br.reg != vd) c.freeFReg(br.reg);
                if (fused != null) pc.* += 1 else try c.pushItem(.{ .vreg = vd });
                return;
            }
        }
    }

    // 5. 1-instruction permutes: ZIP1/ZIP2/UZP1/UZP2/TRN1/TRN2 across 8/16/32/64-bit lanes!
    const pairs = [_]struct { s0: u8, s1: u8, vn: u5, vm: u5 }{
        .{ .s0 = 0, .s1 = 16, .vn = ar.reg, .vm = br.reg },
        .{ .s0 = 16, .s1 = 0, .vn = br.reg, .vm = ar.reg },
        .{ .s0 = 0, .s1 = 0, .vn = ar.reg, .vm = ar.reg },
        .{ .s0 = 16, .s1 = 16, .vn = br.reg, .vm = br.reg },
    };
    inline for (.{
        .{ .kind = .zip1, .base = @as(u32, 0x4e00_3800) },
        .{ .kind = .zip2, .base = @as(u32, 0x4e00_7800) },
        .{ .kind = .uzp1, .base = @as(u32, 0x4e00_1800) },
        .{ .kind = .uzp2, .base = @as(u32, 0x4e00_5800) },
        .{ .kind = .trn1, .base = @as(u32, 0x4e00_2800) },
        .{ .kind = .trn2, .base = @as(u32, 0x4e00_6800) },
    }) |pk| {
        inline for (.{ @as(u2, 0), @as(u2, 1), @as(u2, 2), @as(u2, 3) }) |sz| {
            for (pairs) |pr| {
                if (matchPermute(lanes, pk.kind, sz, pr.s0, pr.s1)) {
                    try c.emit32(pk.base | (@as(u32, sz) << 22) | (@as(u32, pr.vm) << 16) | (@as(u32, pr.vn) << 5) | vd);
                    if (ar.owned and ar.reg != vd) c.freeFReg(ar.reg);
                    if (br.owned and br.reg != vd) c.freeFReg(br.reg);
                    if (fused != null) pc.* += 1 else try c.pushItem(.{ .vreg = vd });
                    return;
                }
            }
        }
    }

    // 6. Single-source general TBL (saves 2 vector moves vs 2-register TBL)
    if (all_a or all_b) {
        const src = if (all_a) ar.reg else br.reg;
        var adj: [16]u8 = lanes;
        if (all_b) for (&adj) |*x| {
            x.* -= 16;
        };
        const lane_bits: u128 = @bitCast(adj);
        try emitLoadV128Const(c, 30, lane_bits);
        // TBL Vd.16B, {Vsrc.16B}, V30.16B
        try c.emit32(@as(u32, 0x4e00_0000) | (30 << 16) | (@as(u32, src) << 5) | vd);
        if (ar.owned and ar.reg != vd) c.freeFReg(ar.reg);
        if (br.owned and br.reg != vd) c.freeFReg(br.reg);
        if (fused != null) pc.* += 1 else try c.pushItem(.{ .vreg = vd });
        return;
    }

    // 7. General 2-source TBL fallback
    try emitMovVec(c, 28, ar.reg);
    try emitMovVec(c, 29, br.reg);
    if (ar.owned and ar.reg != vd) c.freeFReg(ar.reg);
    if (br.owned and br.reg != vd) c.freeFReg(br.reg);
    const lane_bits: u128 = @bitCast(lanes);
    try emitLoadV128Const(c, 30, lane_bits);
    // TBL Vd.16B, {V28.16B, V29.16B}, V30.16B
    try c.emit32(@as(u32, 0x4e00_2000) | (30 << 16) | (28 << 5) | vd);
    if (fused != null) pc.* += 1 else try c.pushItem(.{ .vreg = vd });
}

fn emitShiftSimd(c: anytype, elem: Elem, mask: u64, is_right: bool, is_signed: bool, instrs: []const types.Instr, pc: *usize) !void {
    const sh_item = c.popItem();
    const v_item = c.popItem();
    const vr = try c.materializeReadVec(v_item);
    const fused = try c.tryFuseDestVprLocal(instrs, pc.*);
    const vd = if (fused) |k| c.pinnedVpr(k) else if (vr.owned) vr.reg else try c.allocVReg();

    // 1-instruction NEON immediate shift (`SHL` / `USHR` / `SSHR`) for constant counts!
    if (sh_item == .const_u64) {
        const sh_amt: u32 = @intCast(sh_item.const_u64 & mask);
        if (sh_amt == 0) {
            try emitMovVec(c, vd, vr.reg);
        } else if (!is_right) {
            const immh_immb: u32 = switch (elem) {
                .b16 => 8 + sh_amt,
                .h8 => 16 + sh_amt,
                .s4 => 32 + sh_amt,
                .d2 => 64 + sh_amt,
            };
            // SHL Vd.<T>, Vn.<T>, #shift
            try c.emit32(@as(u32, 0x4f00_5400) | (immh_immb << 16) | (@as(u32, vr.reg) << 5) | vd);
        } else {
            const immh_immb: u32 = switch (elem) {
                .b16 => 16 - sh_amt,
                .h8 => 32 - sh_amt,
                .s4 => 64 - sh_amt,
                .d2 => 128 - sh_amt,
            };
            const base: u32 = if (is_signed) 0x4f00_0400 else 0x6f00_0400; // SSHR / USHR
            try c.emit32(base | (immh_immb << 16) | (@as(u32, vr.reg) << 5) | vd);
        }
        if (vr.owned and vr.reg != vd) c.freeFReg(vr.reg);
        if (fused != null) pc.* += 1 else try c.pushItem(.{ .vreg = vd });
        return;
    }

    try c.materializeInto(sh_item, 9);
    try c.asm_.movImmediate64(10, mask);
    try c.asm_.andRegister64(9, 9, 10);
    if (is_right) {
        try c.emit32(@as(u32, 0xcb00_03e0) | (9 << 16) | 9); // NEG X9, X9
    }
    try emitDupGpr(c, 28, 9, elem);
    const base: u32 = switch (elem) {
        .b16 => if (is_signed) 0x4e20_4400 else 0x6e20_4400,
        .h8 => if (is_signed) 0x4e60_4400 else 0x6e60_4400,
        .s4 => if (is_signed) 0x4ea0_4400 else 0x6ea0_4400,
        .d2 => if (is_signed) 0x4ee0_4400 else 0x6ee0_4400,
    };
    try c.emit32(base | (28 << 16) | (@as(u32, vr.reg) << 5) | vd);
    if (vr.owned and vr.reg != vd) c.freeFReg(vr.reg);
    if (fused != null) pc.* += 1 else try c.pushItem(.{ .vreg = vd });
}

test "wasm optimize_simd aarch64: immediate shifts, 1-insn shuffles (DUP/EXT/REV/ZIP/UZP/TRN), MOVI consts, FP splat, and MLA/MLS (#1199)" {
    const decode = @import("decode.zig");
    const validate = @import("validate.zig");
    const exec = @import("exec.zig");
    const baseline = @import("baseline.zig");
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
        fn simdOp(out: *std.ArrayList(u8), a: std.mem.Allocator, sub: usize) !void {
            try out.append(a, 0xfd);
            try uleb(out, a, sub);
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
    // Type 0: (v128, v128) -> v128; Type 1: (f32, f64) -> v128
    try H.sec(&wasm, alloc, 1, &.{
        2,
        0x60, 2, 0x7b, 0x7b, 1, 0x7b,
        0x60, 2, 0x7d, 0x7c, 1, 0x7b,
    });
    // 4 funcs: f0=all 12 immediate shifts, f1=shuffles (id/DUP/EXT/REV/ZIP/UZP/TRN/1-src/2-src), f2=MLA/MLS + MOVI consts, f3=FP splats
    try H.sec(&wasm, alloc, 3, &.{ 4, 0, 0, 0, 1 });

    // f0(a, b): exercise all 12 SIMD shift ops with counts 0, 1, mid, max, wrapped!
    var b0: std.ArrayList(u8) = .empty;
    defer b0.deinit(alloc);
    try b0.appendSlice(alloc, &.{ 0, 0x20, 0 }); // start with a
    const shift_ops = [_]struct { sub: usize, amt: u8 }{
        .{ .sub = 107, .amt = 0 }, .{ .sub = 107, .amt = 3 }, .{ .sub = 107, .amt = 11 }, // i8x16.shl
        .{ .sub = 108, .amt = 7 }, .{ .sub = 109, .amt = 4 }, // i8x16.shr_s, shr_u
        .{ .sub = 139, .amt = 5 }, .{ .sub = 140, .amt = 15 }, .{ .sub = 141, .amt = 9 }, // i16x8
        .{ .sub = 171, .amt = 13 }, .{ .sub = 172, .amt = 31 }, .{ .sub = 173, .amt = 17 }, // i32x4
        .{ .sub = 203, .amt = 21 }, .{ .sub = 204, .amt = 63 }, .{ .sub = 205, .amt = 37 }, // i64x2
    };
    for (shift_ops) |so| {
        try b0.appendSlice(alloc, &.{ 0x20, 1, 0x41, so.amt });
        try H.simdOp(&b0, alloc, so.sub);
        try H.simdOp(&b0, alloc, 81); // v128.xor into acc
    }
    try b0.append(alloc, 0x0b);

    // f1(a, b): exercise EVERY shuffle specialization!
    var b1: std.ArrayList(u8) = .empty;
    defer b1.deinit(alloc);
    try b1.appendSlice(alloc, &.{ 0, 0x20, 0 });
    const shuffles = [_][16]u8{
        .{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 }, // id A
        .{ 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31 }, // id B
        .{ 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5 }, // DUP.16B from A
        .{ 18, 19, 18, 19, 18, 19, 18, 19, 18, 19, 18, 19, 18, 19, 18, 19 }, // DUP.8H from B
        .{ 8, 9, 10, 11, 8, 9, 10, 11, 8, 9, 10, 11, 8, 9, 10, 11 }, // DUP.4S from A
        .{ 24, 25, 26, 27, 28, 29, 30, 31, 24, 25, 26, 27, 28, 29, 30, 31 }, // DUP.2D from B
        .{ 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18 }, // EXT(A,B,3)
        .{ 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 0, 1, 2, 3 }, // EXT(B,A,4)
        .{ 7, 8, 9, 10, 11, 12, 13, 14, 15, 0, 1, 2, 3, 4, 5, 6 }, // EXT(A,A,7)
        .{ 7, 6, 5, 4, 3, 2, 1, 0, 15, 14, 13, 12, 11, 10, 9, 8 }, // REV64.16B
        .{ 3, 2, 1, 0, 7, 6, 5, 4, 11, 10, 9, 8, 15, 14, 13, 12 }, // REV32.16B
        .{ 17, 16, 19, 18, 21, 20, 23, 22, 25, 24, 27, 26, 29, 28, 31, 30 }, // REV16.16B from B
        .{ 0, 1, 2, 3, 16, 17, 18, 19, 4, 5, 6, 7, 20, 21, 22, 23 }, // ZIP1.4S
        .{ 8, 9, 10, 11, 24, 25, 26, 27, 12, 13, 14, 15, 28, 29, 30, 31 }, // ZIP2.4S
        .{ 0, 2, 4, 6, 8, 10, 12, 14, 16, 18, 20, 22, 24, 26, 28, 30 }, // UZP1.16B
        .{ 1, 3, 5, 7, 9, 11, 13, 15, 17, 19, 21, 23, 25, 27, 29, 31 }, // UZP2.16B
        .{ 0, 1, 16, 17, 4, 5, 20, 21, 8, 9, 24, 25, 12, 13, 28, 29 }, // TRN1.8H
        .{ 2, 3, 18, 19, 6, 7, 22, 23, 10, 11, 26, 27, 14, 15, 30, 31 }, // TRN2.8H
        .{ 0, 1, 2, 3, 4, 5, 6, 7, 16, 17, 18, 19, 20, 21, 22, 23 }, // ZIP1.2D
        .{ 15, 0, 14, 1, 13, 2, 12, 3, 11, 4, 10, 5, 9, 6, 8, 7 }, // 1-source TBL
        .{ 31, 0, 15, 16, 29, 2, 13, 18, 27, 4, 11, 20, 25, 6, 9, 22 }, // 2-source TBL
    };
    for (shuffles) |mask| {
        try b1.appendSlice(alloc, &.{ 0x20, 0, 0x20, 1 });
        try H.simdOp(&b1, alloc, 13);
        try b1.appendSlice(alloc, &mask);
        try H.simdOp(&b1, alloc, 174); // i32x4.add into acc
    }
    try b1.append(alloc, 0x0b);

    // f2(a, b): MLA/MLS (i16x8 & i32x4, incl. self-alias local.set) + MOVI/DUP.2D consts
    var b2: std.ArrayList(u8) = .empty;
    defer b2.deinit(alloc);
    try b2.appendSlice(alloc, &.{ 1, 1, 0x7b }); // local 2 = acc
    try H.simdOp(&b2, alloc, 12); // repeated byte 0x5a -> MOVI
    try b2.appendSlice(alloc, &@as([16]u8, @splat(0x5a)));
    try b2.appendSlice(alloc, &.{ 0x21, 2 });
    // acc = acc + a * b (i32x4 MLA)
    try b2.appendSlice(alloc, &.{ 0x20, 2, 0x20, 0, 0x20, 1 });
    try H.simdOp(&b2, alloc, 181);
    try H.simdOp(&b2, alloc, 174);
    try b2.appendSlice(alloc, &.{ 0x21, 2 });
    // acc = acc - a * acc (i32x4 MLS with alias!)
    try b2.appendSlice(alloc, &.{ 0x20, 2, 0x20, 0, 0x20, 2 });
    try H.simdOp(&b2, alloc, 181);
    try H.simdOp(&b2, alloc, 177);
    try b2.appendSlice(alloc, &.{ 0x21, 2 });
    // acc = acc + a * b (i16x8 MLA) - a * b (i16x8 MLS) + hi==lo const
    try b2.appendSlice(alloc, &.{ 0x20, 2, 0x20, 0, 0x20, 1 });
    try H.simdOp(&b2, alloc, 149); // i16x8.mul
    try H.simdOp(&b2, alloc, 142); // i16x8.add
    try b2.appendSlice(alloc, &.{ 0x20, 1, 0x20, 0 });
    try H.simdOp(&b2, alloc, 149);
    try H.simdOp(&b2, alloc, 145); // i16x8.sub
    try H.simdOp(&b2, alloc, 12); // hi == lo -> DUP.2D
    try b2.appendSlice(alloc, &.{ 1, 2, 3, 4, 5, 6, 7, 8, 1, 2, 3, 4, 5, 6, 7, 8 });
    try H.simdOp(&b2, alloc, 81); // xor
    try b2.append(alloc, 0x0b);

    // f3(f32, f64): FP-native splats from live FPRs
    var b3: std.ArrayList(u8) = .empty;
    defer b3.deinit(alloc);
    try b3.appendSlice(alloc, &.{ 0, 0x20, 0 });
    try H.simdOp(&b3, alloc, 19); // f32x4.splat
    try b3.appendSlice(alloc, &.{ 0x20, 1 });
    try H.simdOp(&b3, alloc, 20); // f64x2.splat
    try H.simdOp(&b3, alloc, 81); // v128.xor
    try b3.append(alloc, 0x0b);

    var code_sec: std.ArrayList(u8) = .empty;
    defer code_sec.deinit(alloc);
    try code_sec.append(alloc, 4);
    try H.uleb(&code_sec, alloc, b0.items.len);
    try code_sec.appendSlice(alloc, b0.items);
    try H.uleb(&code_sec, alloc, b1.items.len);
    try code_sec.appendSlice(alloc, b1.items);
    try H.uleb(&code_sec, alloc, b2.items.len);
    try code_sec.appendSlice(alloc, b2.items);
    try H.uleb(&code_sec, alloc, b3.items.len);
    try code_sec.appendSlice(alloc, b3.items);
    try H.sec(&wasm, alloc, 10, code_sec.items);

    var diag = types.Diagnostic{};
    const mod = try decode.decodeWithFeatures(alloc, wasm.items, .{ .fixed_width_simd = true }, &diag);
    defer decode.destroyModule(alloc, mod);
    try validate.validate(mod, &diag);

    if (!baseline.supported) return;

    const ref_inst = try exec.instantiate(alloc, mod, .{}, &diag);
    defer exec.destroyInstance(alloc, ref_inst);
    ref_inst.enable_native_baseline = false;

    const opt_inst = try exec.instantiate(alloc, mod, .{}, &diag);
    defer exec.destroyInstance(alloc, opt_inst);
    opt_inst.enable_native_baseline = true;
    opt_inst.enable_native_optimize = true;

    const v0: u128 = 0x80f1_7e6d_5c4b_3a29_1807_f6e5_d4c3_b2a1;
    const v1: u128 = 0x1324_3546_5768_798a_9bac_bdce_dfe0_f102;
    const v_args = [_]exec.ValueSlot{ .{ .vector = v0 }, .{ .vector = v1 } };
    var rr = [_]exec.ValueSlot{.{ .vector = 0 }};
    var or_ = [_]exec.ValueSlot{.{ .vector = 0 }};

    for (0..3) |fi| {
        try exec.callFuncInstSlots(ref_inst.funcs[fi], &v_args, &rr, &diag);
        try exec.callFuncInstSlots(opt_inst.funcs[fi], &v_args, &or_, &diag);
        try std.testing.expectEqual(rr[0].vector, or_[0].vector);
    }

    const fp_args = [_]exec.ValueSlot{
        .{ .numeric = @as(u32, @bitCast(@as(f32, -3.25))) },
        .{ .numeric = @bitCast(@as(f64, 42.625)) },
    };
    try exec.callFuncInstSlots(ref_inst.funcs[3], &fp_args, &rr, &diag);
    try exec.callFuncInstSlots(opt_inst.funcs[3], &fp_args, &or_, &diag);
    try std.testing.expectEqual(rr[0].vector, or_[0].vector);
    try std.testing.expectEqual(@as(u32, 4), opt_inst.nativeBaselineStats().optimized_functions);
}

test "wasm optimize_simd aarch64: ARMv8.2-A SDOT, 1-UMOV ADDP bitmask, and LD1R load_splat (#488 / #1201)" {
    const decode = @import("decode.zig");
    const validate = @import("validate.zig");
    const exec = @import("exec.zig");
    const baseline = @import("baseline.zig");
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
        fn simdOp(out: *std.ArrayList(u8), a: std.mem.Allocator, sub: usize) !void {
            try out.append(a, 0xfd);
            try uleb(out, a, sub);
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
    // Type 0: (v128, v128, v128) -> v128; Type 1: (v128) -> i32; Type 2: (i32) -> v128
    try H.sec(&wasm, alloc, 1, &.{
        3,
        0x60, 3, 0x7b, 0x7b, 0x7b, 1, 0x7b,
        0x60, 1, 0x7b, 1, 0x7f,
        0x60, 1, 0x7f, 1, 0x7b,
    });
    try H.sec(&wasm, alloc, 3, &.{ 3, 0, 1, 2 });
    try H.sec(&wasm, alloc, 5, &.{ 1, 0x00, 1 });

    // f0(a, b, c): SDOT normal + aliased (a, b, a) + aliased (a, b, b)
    var b0: std.ArrayList(u8) = .empty;
    defer b0.deinit(alloc);
    try b0.appendSlice(alloc, &.{ 0, 0x20, 0, 0x20, 1, 0x20, 2 });
    try H.simdOp(&b0, alloc, 0x113);
    try b0.appendSlice(alloc, &.{ 0x21, 2 }); // fused local.set 2 (c == dst)
    try b0.appendSlice(alloc, &.{ 0x20, 0, 0x20, 1, 0x20, 0 });
    try H.simdOp(&b0, alloc, 0x113);
    try b0.appendSlice(alloc, &.{ 0x20, 2 });
    try H.simdOp(&b0, alloc, 174); // i32x4.add
    try b0.append(alloc, 0x0b);

    // f1(v): i8x16.bitmask
    var b1: std.ArrayList(u8) = .empty;
    defer b1.deinit(alloc);
    try b1.appendSlice(alloc, &.{ 0, 0x20, 0 });
    try H.simdOp(&b1, alloc, 100);
    try b1.append(alloc, 0x0b);

    // f2(addr): XOR of all 4 load*_splat widths (8, 16, 32, 64) via LD1R!
    var b2: std.ArrayList(u8) = .empty;
    defer b2.deinit(alloc);
    try b2.appendSlice(alloc, &.{ 0, 0x20, 0 });
    try H.simdOp(&b2, alloc, 7); // load8_splat
    try b2.appendSlice(alloc, &.{ 0, 0, 0x20, 0 });
    try H.simdOp(&b2, alloc, 8); // load16_splat
    try b2.appendSlice(alloc, &.{ 1, 0 });
    try H.simdOp(&b2, alloc, 81);
    try b2.appendSlice(alloc, &.{ 0x20, 0 });
    try H.simdOp(&b2, alloc, 9); // load32_splat
    try b2.appendSlice(alloc, &.{ 2, 0 });
    try H.simdOp(&b2, alloc, 81);
    try b2.appendSlice(alloc, &.{ 0x20, 0 });
    try H.simdOp(&b2, alloc, 10); // load64_splat
    try b2.appendSlice(alloc, &.{ 3, 0 });
    try H.simdOp(&b2, alloc, 81);
    try b2.append(alloc, 0x0b);

    var code_sec: std.ArrayList(u8) = .empty;
    defer code_sec.deinit(alloc);
    try code_sec.append(alloc, 3);
    try H.uleb(&code_sec, alloc, b0.items.len);
    try code_sec.appendSlice(alloc, b0.items);
    try H.uleb(&code_sec, alloc, b1.items.len);
    try code_sec.appendSlice(alloc, b1.items);
    try H.uleb(&code_sec, alloc, b2.items.len);
    try code_sec.appendSlice(alloc, b2.items);
    try H.sec(&wasm, alloc, 10, code_sec.items);

    var diag = types.Diagnostic{};
    const mod = try decode.decodeWithFeatures(alloc, wasm.items, .{ .fixed_width_simd = true, .relaxed_simd = true }, &diag);
    defer decode.destroyModule(alloc, mod);
    try validate.validate(mod, &diag);

    // 1. Verify SDOT instruction emitted when has_dotprod=true and strictly smaller code!
    var sdot_cc = try optimize.compileAArch64CodeWithFeatures(alloc, mod, true, 0, false, false, true);
    defer sdot_cc.deinit();
    var base_cc = try optimize.compileAArch64CodeWithFeatures(alloc, mod, true, 0, false, false, false);
    defer base_cc.deinit();
    try std.testing.expect(sdot_cc.code.len < base_cc.code.len);
    var sdot_count: usize = 0;
    var off: usize = 0;
    while (off + 4 <= sdot_cc.code.len) : (off += 4) {
        const insn = std.mem.readInt(u32, sdot_cc.code[off..][0..4], .little);
        if ((insn & 0xffe0_fc00) == 0x4e80_9400) sdot_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), sdot_count);

    if (!baseline.supported) return;

    const ref_inst = try exec.instantiate(alloc, mod, .{}, &diag);
    defer exec.destroyInstance(alloc, ref_inst);
    ref_inst.enable_native_baseline = false;

    const opt_inst = try exec.instantiate(alloc, mod, .{}, &diag);
    defer exec.destroyInstance(alloc, opt_inst);
    opt_inst.enable_native_baseline = true;
    opt_inst.enable_native_optimize = true;

    for (0..64) |k| {
        const v: u8 = @truncate(k *% 31 +% 7);
        ref_inst.mems[0].bytes()[k] = v;
        opt_inst.mems[0].bytes()[k] = v;
    }

    // f0: SDOT differential (note: b has i7 lanes 0..127 so exact across all implementations!)
    const va: u128 = 0x81f2_73e4_65d6_57c8_49ba_3bac_2d9e_1f80;
    const vb: u128 = 0x7f01_4203_7015_2637_4859_6a7b_0c1d_2e3f;
    const vc: u128 = 0x1122_3344_5566_7788_99aa_bbcc_ddee_ff00;
    var rr = [_]exec.ValueSlot{.{ .vector = 0 }};
    var or_ = [_]exec.ValueSlot{.{ .vector = 0 }};
    try exec.callFuncInstSlots(ref_inst.funcs[0], &.{ .{ .vector = va }, .{ .vector = vb }, .{ .vector = vc } }, &rr, &diag);
    try exec.callFuncInstSlots(opt_inst.funcs[0], &.{ .{ .vector = va }, .{ .vector = vb }, .{ .vector = vc } }, &or_, &diag);
    try std.testing.expectEqual(rr[0].vector, or_[0].vector);

    // f1: i8x16.bitmask across all 16 single-lane high bits + mixed vector
    for (0..16) |lane| {
        var bytes_arr: [16]u8 = @splat(0x7f);
        bytes_arr[lane] = 0x80;
        const v: u128 = @bitCast(bytes_arr);
        var r_i = [_]exec.ValueSlot{.{ .numeric = 0 }};
        var o_i = [_]exec.ValueSlot{.{ .numeric = 0 }};
        try exec.callFuncInstSlots(ref_inst.funcs[1], &.{.{ .vector = v }}, &r_i, &diag);
        try exec.callFuncInstSlots(opt_inst.funcs[1], &.{.{ .vector = v }}, &o_i, &diag);
        try std.testing.expectEqual(@as(u64, @as(u64, 1) << @intCast(lane)), o_i[0].numericBits());
        try std.testing.expectEqual(r_i[0].numericBits(), o_i[0].numericBits());
    }

    // f2: LD1R load{8,16,32,64}_splat
    for ([_]u64{ 0, 8, 24, 56 }) |addr| {
        try exec.callFuncInstSlots(ref_inst.funcs[2], &.{.{ .numeric = addr }}, &rr, &diag);
        try exec.callFuncInstSlots(opt_inst.funcs[2], &.{.{ .numeric = addr }}, &or_, &diag);
        try std.testing.expectEqual(rr[0].vector, or_[0].vector);
    }
    try std.testing.expectEqual(@as(u32, 3), opt_inst.nativeBaselineStats().optimized_functions);
}

test "wasm optimize AArch64: MOVI/FMOV constant splats, const-addr mem0 LDR/STR, and dropped LSE RMW (#1207)" {
    const builtin = @import("builtin");
    const baseline = @import("baseline.zig");
    if (!baseline.supported or builtin.cpu.arch != .aarch64) return error.SkipZigTest;
    const decode = @import("decode.zig");
    const validate = @import("validate.zig");
    const exec = @import("exec.zig");
    const alloc = std.testing.allocator;

    // Verify encodeFmovImm8F32 / encodeFmovImm8F64 round-trip exactness on key values + rejects.
    try std.testing.expectEqual(@as(?u8, 0x50), encodeFmovImm8F32(@bitCast(@as(f32, 0.25))));
    try std.testing.expectEqual(@as(?u8, 0x70), encodeFmovImm8F32(@bitCast(@as(f32, 1.0))));
    try std.testing.expectEqual(@as(?u8, 0x00), encodeFmovImm8F32(@bitCast(@as(f32, 2.0))));
    try std.testing.expectEqual(@as(?u8, 0xf0), encodeFmovImm8F32(@bitCast(@as(f32, -1.0))));
    try std.testing.expectEqual(@as(?u8, null), encodeFmovImm8F32(@bitCast(@as(f32, 0.99975))));
    try std.testing.expectEqual(@as(?u8, null), encodeFmovImm8F32(@bitCast(@as(f32, 0.0))));
    try std.testing.expectEqual(@as(?u8, null), encodeFmovImm8F32(@bitCast(@as(f32, -0.0))));
    try std.testing.expectEqual(@as(?u8, 0x50), encodeFmovImm8F64(@bitCast(@as(f64, 0.25))));
    try std.testing.expectEqual(@as(?u8, 0x70), encodeFmovImm8F64(@bitCast(@as(f64, 1.0))));
    try std.testing.expectEqual(@as(?u8, 0x00), encodeFmovImm8F64(@bitCast(@as(f64, 2.0))));
    try std.testing.expectEqual(@as(?u8, null), encodeFmovImm8F64(@bitCast(@as(f64, 0.1))));

    const H = struct {
        fn appendUleb(out: *std.ArrayList(u8), gpa: std.mem.Allocator, val: usize) !void {
            var v = val;
            while (true) {
                var byte: u8 = @intCast(v & 0x7f);
                v >>= 7;
                if (v != 0) byte |= 0x80;
                try out.append(gpa, byte);
                if (v == 0) break;
            }
        }
        fn appendSec(out: *std.ArrayList(u8), gpa: std.mem.Allocator, id: u8, payload: []const u8) !void {
            try out.append(gpa, id);
            try appendUleb(out, gpa, payload.len);
            try out.appendSlice(gpa, payload);
        }
        fn appendF32(out: *std.ArrayList(u8), gpa: std.mem.Allocator, v: f32) !void {
            var b: [4]u8 = undefined;
            std.mem.writeInt(u32, &b, @bitCast(v), .little);
            try out.append(gpa, 0x43);
            try out.appendSlice(gpa, &b);
        }
        fn appendF64(out: *std.ArrayList(u8), gpa: std.mem.Allocator, v: f64) !void {
            var b: [8]u8 = undefined;
            std.mem.writeInt(u64, &b, @bitCast(v), .little);
            try out.append(gpa, 0x44);
            try out.appendSlice(gpa, &b);
        }
    };

    var wasm: std.ArrayList(u8) = .empty;
    defer wasm.deinit(alloc);
    try wasm.appendSlice(alloc, &.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 });
    // Type 0: () -> v128; Type 1: () -> i32
    try H.appendSec(&wasm, alloc, 1, &.{
        2,
        0x60, 0, 1, 0x7b,
        0x60, 0, 1, 0x7f,
    });
    // 4 functions: f0=f32x4 FMOV+fallback splats, f1=f64x2 FMOV+MOVI splats, f2=const-addr v128+scalar mem0, f3=dropped LSE atomic at 0
    try H.appendSec(&wasm, alloc, 3, &.{ 4, 0, 0, 1, 1 });
    try H.appendSec(&wasm, alloc, 5, &.{ 1, 0x03, 1, 2 }); // shared memory (exercises shared const-addr too!)

    // f0: f32x4.add(f32x4.splat(0.25), f32x4.mul(f32x4.splat(-1.5), f32x4.splat(0.99975)))
    var b0: std.ArrayList(u8) = .empty;
    defer b0.deinit(alloc);
    try b0.append(alloc, 0);
    try H.appendF32(&b0, alloc, 0.25);
    try b0.appendSlice(alloc, &.{ 0xfd, 19 });
    try H.appendF32(&b0, alloc, -1.5);
    try b0.appendSlice(alloc, &.{ 0xfd, 19 });
    try H.appendF32(&b0, alloc, 0.99975);
    try b0.appendSlice(alloc, &.{ 0xfd, 19, 0xfd, 0xe6, 0x01, 0xfd, 0xe4, 0x01, 0x0b });

    // f1: f64x2.add(f64x2.splat(2.0), f64x2.splat(-0.25)) XOR i32x4.splat(42) XOR i16x8.splat(7) XOR i8x16.splat(0x5a)
    var b1: std.ArrayList(u8) = .empty;
    defer b1.deinit(alloc);
    try b1.append(alloc, 0);
    try H.appendF64(&b1, alloc, 2.0);
    try b1.appendSlice(alloc, &.{ 0xfd, 20 });
    try H.appendF64(&b1, alloc, -0.25);
    try b1.appendSlice(alloc, &.{ 0xfd, 20, 0xfd, 0xf0, 0x01 }); // f64x2.add (240)
    try b1.appendSlice(alloc, &.{ 0x41, 42, 0xfd, 17, 0xfd, 81 }); // i32x4.splat(42); v128.xor
    try b1.appendSlice(alloc, &.{ 0x41, 7, 0xfd, 16, 0xfd, 81 }); // i16x8.splat(7); v128.xor
    try b1.appendSlice(alloc, &.{ 0x41, 0xda, 0x00, 0xfd, 15, 0xfd, 81, 0x0b }); // i8x16.splat(0x5a); v128.xor

    // f2: aligned const-addr v128.store(32), v128.load(32), aligned i32.store(48), unaligned i32.load(35)
    const b2 = [_]u8{
        0,
        0x41, 32, 0x41, 11, 0xfd, 17, 0xfd, 11, 4, 0, // v128.store(32, i32x4.splat(11))
        0x41, 48, 0x41, 32, 0xfd, 0, 4, 0, 0xfd, 27, 0, 0x36, 2, 0, // i32.store(48, lane0(v128.load(32)))
        0x41, 48, 0x28, 2, 0, // i32.load(48) (aligned imm)
        0x41, 35, 0x28, 0, 0, // i32.load(35) (unaligned fallback)
        0x6a, 0x0b,
    };

    // f3: drop(i32.atomic.rmw.add(0, 5)); i32.atomic.load(0)
    const b3 = [_]u8{
        0,
        0x41, 0, 0x41, 5, 0xfe, 0x1e, 2, 0, 0x1a, // drop(i32.atomic.rmw.add(0, 5))
        0x41, 0, 0xfe, 0x10, 2, 0, // i32.atomic.load(0)
        0x0b,
    };

    var cs: std.ArrayList(u8) = .empty;
    defer cs.deinit(alloc);
    try cs.append(alloc, 4);
    for ([_][]const u8{ b0.items, b1.items, &b2, &b3 }) |body| {
        try H.appendUleb(&cs, alloc, body.len);
        try cs.appendSlice(alloc, body);
    }
    try H.appendSec(&wasm, alloc, 10, cs.items);

    var diag = types.Diagnostic{};
    const mod = try decode.decodeWithFeatures(alloc, wasm.items, .{ .fixed_width_simd = true, .threads = true }, &diag);
    defer decode.destroyModule(alloc, mod);
    try validate.validate(mod, &diag);

    // Codegen check on f3 with LSE: LDADDAL with dead scratch Rt=x14 (not XZR,
    // which ARM64 aliases to Release-only STADDL) and Rn=X27 (#274)!
    if (optimize.host_has_lse) {
        var cc = try optimize.compileAArch64CodeWithLse(alloc, mod, false, 3, false, true);
        defer cc.deinit();
        var found_dropped_lse_x27 = false;
        var off: usize = 0;
        while (off + 4 <= cc.code.len) : (off += 4) {
            const w = std.mem.readInt(u32, cc.code[off..][0..4], .little);
            // LDADDAL Ws, W14, [X27]: (w & 0xffe0_ffff) == (0xb8e0_0000 | (27 << 5) | 14)
            if ((w & 0xffe0_ffff) == (0xb8e0_0000 | (27 << 5) | 14)) {
                found_dropped_lse_x27 = true;
            }
        }
        try std.testing.expect(found_dropped_lse_x27);
    }

    const ref_inst = try exec.instantiate(alloc, mod, .{}, &diag);
    defer exec.destroyInstance(alloc, ref_inst);
    ref_inst.enable_native_baseline = false;

    const opt_inst = try exec.instantiate(alloc, mod, .{}, &diag);
    defer exec.destroyInstance(alloc, opt_inst);
    opt_inst.enable_native_baseline = true;
    opt_inst.enable_native_optimize = true;

    var rv = [_]exec.ValueSlot{.{ .vector = 0 }};
    var ov = [_]exec.ValueSlot{.{ .vector = 0 }};
    try exec.callFuncInstSlots(ref_inst.funcs[0], &.{}, &rv, &diag);
    try exec.callFuncInstSlots(opt_inst.funcs[0], &.{}, &ov, &diag);
    try std.testing.expectEqual(rv[0].vector, ov[0].vector);

    try exec.callFuncInstSlots(ref_inst.funcs[1], &.{}, &rv, &diag);
    try exec.callFuncInstSlots(opt_inst.funcs[1], &.{}, &ov, &diag);
    try std.testing.expectEqual(rv[0].vector, ov[0].vector);

    var ri = [_]u64{0};
    var oi = [_]u64{0};
    try exec.invoke(ref_inst, 2, &.{}, &ri, &diag);
    try exec.invoke(opt_inst, 2, &.{}, &oi, &diag);
    try std.testing.expectEqual(ri[0], oi[0]);

    try exec.invoke(ref_inst, 3, &.{}, &ri, &diag);
    try exec.invoke(opt_inst, 3, &.{}, &oi, &diag);
    try std.testing.expectEqual(@as(u64, 5), oi[0]);
    try std.testing.expectEqual(ri[0], oi[0]);
    try std.testing.expectEqual(@as(u32, 4), opt_inst.nativeBaselineStats().optimized_functions);
}

test "wasm optimize aarch64: leaf loop-invariant float/SIMD constant hoisting into q24..q27 + checkpoint preservation (#1209)" {
    const decode = @import("decode.zig");
    const validate = @import("validate.zig");
    const exec = @import("exec.zig");
    const alloc = std.testing.allocator;

    const H = struct {
        fn appendUleb(out: *std.ArrayList(u8), gpa: std.mem.Allocator, val: usize) !void {
            var v = val;
            while (true) {
                var byte: u8 = @intCast(v & 0x7f);
                v >>= 7;
                if (v != 0) byte |= 0x80;
                try out.append(gpa, byte);
                if (v == 0) break;
            }
        }
        fn appendSec(out: *std.ArrayList(u8), gpa: std.mem.Allocator, id: u8, payload: []const u8) !void {
            try out.append(gpa, id);
            try appendUleb(out, gpa, payload.len);
            try out.appendSlice(gpa, payload);
        }
        fn appendF32(out: *std.ArrayList(u8), gpa: std.mem.Allocator, v: f32) !void {
            var b: [4]u8 = undefined;
            std.mem.writeInt(u32, &b, @bitCast(v), .little);
            try out.append(gpa, 0x43);
            try out.appendSlice(gpa, &b);
        }
        fn enterCb(_: *anyopaque, _: *@import("../value.zig").WasmExecutionRoots) error{OutOfMemory}!void {}
        fn leaveCb(_: *anyopaque, _: *@import("../value.zig").WasmExecutionRoots) void {}
        fn checkpointCb(ctx_raw: *anyopaque, _: *@import("../value.zig").WasmExecutionRoots) void {
            const count_ptr: *u32 = @ptrCast(@alignCast(ctx_raw));
            count_ptr.* += 1;
            // Perform FP/SIMD math inside C/Zig callback to exercise caller-saved q24..q27 preservation.
            var acc: @Vector(4, f32) = .{ 1.1, 2.2, 3.3, 4.4 };
            const mul: @Vector(4, f32) = .{ 0.5, 1.5, 2.5, 3.5 };
            acc = acc * mul + acc;
            std.mem.doNotOptimizeAway(&acc);
        }
    };

    var wasm: std.ArrayList(u8) = .empty;
    defer wasm.deinit(alloc);
    try wasm.appendSlice(alloc, &.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 });
    try H.appendSec(&wasm, alloc, 1, &.{ 1, 0x60, 1, 0x7f, 1, 0x7f });
    try H.appendSec(&wasm, alloc, 3, &.{ 2, 0, 0 });

    // f0: float_simd loop using f32x4.splat(0.25) and f32x4.splat(0.99975)
    var b0: std.ArrayList(u8) = .empty;
    defer b0.deinit(alloc);
    try b0.appendSlice(alloc, &.{ 2, 1, 0x7f, 1, 0x7b });
    try b0.appendSlice(alloc, &.{ 0xfd, 12 });
    for ([_]f32{ 1, 2, 3, 4 }) |fv| {
        var tb: [4]u8 = undefined;
        std.mem.writeInt(u32, &tb, @bitCast(fv), .little);
        try b0.appendSlice(alloc, &tb);
    }
    try b0.appendSlice(alloc, &.{ 0x21, 2, 0x02, 0x40, 0x03, 0x40 });
    try b0.appendSlice(alloc, &.{ 0x20, 1, 0x20, 0, 0x4f, 0x0d, 1 });
    try b0.appendSlice(alloc, &.{ 0x20, 2 });
    try H.appendF32(&b0, alloc, 0.25);
    try b0.appendSlice(alloc, &.{ 0xfd, 19, 0xfd, 0xe4, 0x01 });
    try H.appendF32(&b0, alloc, 0.99975);
    try b0.appendSlice(alloc, &.{ 0xfd, 19, 0xfd, 0xe6, 0x01, 0x21, 2 });
    try b0.appendSlice(alloc, &.{ 0x20, 1, 0x41, 1, 0x6a, 0x21, 1, 0x0c, 0, 0x0b, 0x0b });
    try b0.appendSlice(alloc, &.{ 0x20, 2, 0xfd, 31, 0, 0xfc, 0, 0x0b });

    // f1: float_scalar loop using f32.const 0.25 and f32.const 0.99975 across 4 lanes
    var b1: std.ArrayList(u8) = .empty;
    defer b1.deinit(alloc);
    try b1.appendSlice(alloc, &.{ 2, 1, 0x7f, 4, 0x7d });
    try H.appendF32(&b1, alloc, 1);
    try b1.appendSlice(alloc, &.{ 0x21, 2 });
    try H.appendF32(&b1, alloc, 2);
    try b1.appendSlice(alloc, &.{ 0x21, 3 });
    try H.appendF32(&b1, alloc, 3);
    try b1.appendSlice(alloc, &.{ 0x21, 4 });
    try H.appendF32(&b1, alloc, 4);
    try b1.appendSlice(alloc, &.{ 0x21, 5 });
    try b1.appendSlice(alloc, &.{ 0x02, 0x40, 0x03, 0x40 });
    try b1.appendSlice(alloc, &.{ 0x20, 1, 0x20, 0, 0x4f, 0x0d, 1 });
    for ([_]u8{ 2, 3, 4, 5 }) |loc| {
        try b1.appendSlice(alloc, &.{ 0x20, loc });
        try H.appendF32(&b1, alloc, 0.25);
        try b1.append(alloc, 0x92);
        try H.appendF32(&b1, alloc, 0.99975);
        try b1.appendSlice(alloc, &.{ 0x94, 0x21, loc });
    }
    try b1.appendSlice(alloc, &.{ 0x20, 1, 0x41, 1, 0x6a, 0x21, 1, 0x0c, 0, 0x0b, 0x0b });
    try b1.appendSlice(alloc, &.{
        0x20, 2, 0xfc, 0, 0x20, 3, 0xfc, 0, 0x6a,
        0x20, 4, 0xfc, 0, 0x20, 5, 0xfc, 0, 0x6a, 0x6a, 0x0b,
    });

    var cs: std.ArrayList(u8) = .empty;
    defer cs.deinit(alloc);
    try cs.append(alloc, 2);
    for ([_][]const u8{ b0.items, b1.items }) |b| {
        try H.appendUleb(&cs, alloc, b.len);
        try cs.appendSlice(alloc, b);
    }
    try H.appendSec(&wasm, alloc, 10, cs.items);

    var diag = types.Diagnostic{};
    const mod = try decode.decodeWithFeatures(alloc, wasm.items, .{
        .fixed_width_simd = true,
        .nontrapping_float_to_int = true,
    }, &diag);
    defer decode.destroyModule(alloc, mod);
    try validate.validate(mod, &diag);

    // Codegen verification: both f0 (float_simd) and f1 (float_scalar) hoist into q24 & q25
    // and emit STP Q24, Q25 in the cold checkpoint tail.
    for ([_]u32{ 0, 1 }) |fi| {
        var cc = try optimize.compileAArch64Code(alloc, mod, false, fi, false);
        defer cc.deinit();
        var saw_stp_q24_25 = false;
        var saw_q24_use = false;
        var off: usize = 0;
        while (off + 4 <= cc.code.len) : (off += 4) {
            const w = std.mem.readInt(u32, cc.code[off..][0..4], .little);
            if (w == (@as(u32, 0xadbf_03e0) | (25 << 10) | 24)) saw_stp_q24_25 = true;
            // FADD/FMUL scalar or vector with Rm == 24
            const rm = (w >> 16) & 0x1f;
            if (rm == 24 and ((w & 0xff20_fc00) == 0x1e20_2800 or (w & 0xff20_fc00) == 0x1e20_0800 or
                (w & 0xffe0_fc00) == 0x4e20_d400 or (w & 0xffe0_fc00) == 0x6e20_dc00))
            {
                saw_q24_use = true;
            }
        }
        try std.testing.expect(saw_stp_q24_25);
        try std.testing.expect(saw_q24_use);
    }

    const ref_inst = try exec.instantiate(alloc, mod, .{}, &diag);
    defer exec.destroyInstance(alloc, ref_inst);
    ref_inst.enable_native_baseline = false;

    const opt_inst = try exec.instantiate(alloc, mod, .{}, &diag);
    defer exec.destroyInstance(alloc, opt_inst);
    opt_inst.enable_native_baseline = true;
    opt_inst.enable_native_optimize = true;

    // Install a live cooperative checkpoint callback to verify q24..q27 survive callbacks!
    var cb_hits: u32 = 0;
    opt_inst.root_hooks = .{
        .ctx = &cb_hits,
        .enter = H.enterCb,
        .leave = H.leaveCb,
        .checkpoint = H.checkpointCb,
        .checkpoint_interval = 64,
    };

    for ([_]u32{ 0, 1 }) |fi| {
        var ri = [_]u64{0};
        var oi = [_]u64{0};
        try exec.invoke(ref_inst, fi, &.{2000}, &ri, &diag);
        try exec.invoke(opt_inst, fi, &.{2000}, &oi, &diag);
        try std.testing.expectEqual(ri[0], oi[0]);
    }
    try std.testing.expect(cb_hits >= 10);
    try std.testing.expectEqual(@as(u32, 2), opt_inst.nativeBaselineStats().optimized_functions);
}
