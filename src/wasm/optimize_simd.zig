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
            const fused = try c.tryFuseDestVprLocal(instrs, pc.*);
            const vd = if (fused) |k| c.pinnedVpr(k) else try c.allocVReg();
            try emitLoadV128Const(c, vd, instr.imm.simd_v128.bits);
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
            // LDR Qd, [Xbase, X9]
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
        .v128_load8_splat => try emitLoadSplat(c, instr.imm.simd_memarg.memarg, 1, 0x3860_6800, .b16, instrs, pc),
        .v128_load16_splat => try emitLoadSplat(c, instr.imm.simd_memarg.memarg, 2, 0x7860_6800, .h8, instrs, pc),
        .v128_load32_splat => try emitLoadSplat(c, instr.imm.simd_memarg.memarg, 4, 0xb860_6800, .s4, instrs, pc),
        .v128_load64_splat => try emitLoadSplat(c, instr.imm.simd_memarg.memarg, 8, 0xf860_6800, .d2, instrs, pc),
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
        .i8x16_splat => try emitSplat(c, .b16, instrs, pc),
        .i16x8_splat => try emitSplat(c, .h8, instrs, pc),
        .i32x4_splat, .f32x4_splat => try emitSplat(c, .s4, instrs, pc),
        .i64x2_splat, .f64x2_splat => try emitSplat(c, .d2, instrs, pc),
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
        .i8x16_shuffle => {
            const b_item = c.popItem();
            const a_item = c.popItem();
            const ar = try c.materializeReadVec(a_item);
            const br = try c.materializeReadVec(b_item);
            // 2-register TBL requires consecutive table regs: copy into (V28, V29) and mask into V30.
            try emitMovVec(c, 28, ar.reg);
            try emitMovVec(c, 29, br.reg);
            if (ar.owned) c.freeFReg(ar.reg);
            if (br.owned) c.freeFReg(br.reg);
            const lane_bits: u128 = @bitCast(instr.imm.simd_shuffle.lanes);
            try emitLoadV128Const(c, 30, lane_bits);
            const fused = try c.tryFuseDestVprLocal(instrs, pc.*);
            const vd = if (fused) |k| c.pinnedVpr(k) else try c.allocVReg();
            // TBL Vd.16B, {V28.16B, V29.16B}, V30.16B
            try c.emit32(@as(u32, 0x4e00_2000) | (30 << 16) | (28 << 5) | vd);
            if (fused != null) pc.* += 1 else try c.pushItem(.{ .vreg = vd });
        },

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
            try c.emit32(@as(u32, 0x6e00_4000) | (28 << 16) | (28 << 5) | 30); // EXT V30, V28, V28, #8
            try c.emit32(@as(u32, 0x0e31_b800) | (28 << 5) | 28); // ADDV B28, V28.8B
            try c.emit32(@as(u32, 0x0e31_b800) | (30 << 5) | 30); // ADDV B30, V30.8B
            try emitUmov(c, 9, 28, 0, .b16);
            try emitUmov(c, 10, 30, 0, .b16);
            const rd = try c.allocReg();
            // ORR Wd, W9, W10, LSL #8
            try c.emit32(@as(u32, 0x2a00_2000) | (10 << 16) | (9 << 5) | rd);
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
        .i16x8_mul => try emitBinSimd(c, 0x4e60_9c00, instrs, pc),
        .i32x4_mul => try emitBinSimd(c, 0x4ea0_9c00, instrs, pc),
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
            try c.emit32(@as(u32, 0x0e20_c000) | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 5) | 28);
            try c.emit32(@as(u32, 0x4e20_c000) | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 5) | 29);
            try c.emit32(@as(u32, 0x4e60_2800) | (28 << 5) | 28);
            try c.emit32(@as(u32, 0x4e60_2800) | (29 << 5) | 29);
            try c.emit32(@as(u32, 0x4ea0_bc00) | (29 << 16) | (28 << 5) | 28);
            const fused = try c.tryFuseDestVprLocal(instrs, pc.*);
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

fn emitLoadV128Const(c: anytype, vd: u5, bits: u128) !void {
    if (bits == 0) {
        try emitZeroVec(c, vd);
        return;
    }
    const lo: u64 = @truncate(bits);
    const hi: u64 = @truncate(bits >> 64);
    try c.asm_.movImmediate64(9, lo);
    try emitInsGpr(c, vd, 0, 9, .d2);
    if (hi == lo) {
        try emitInsGpr(c, vd, 1, 9, .d2);
    } else {
        try c.asm_.movImmediate64(9, hi);
        try emitInsGpr(c, vd, 1, 9, .d2);
    }
}

fn emitLoadSplat(c: anytype, memarg: types.Instr.MemArg, width: u64, ldr_base: u32, elem: Elem, instrs: []const types.Instr, pc: *usize) !void {
    const base_reg = try c.emitMemBoundsCheck(memarg, width);
    try c.emit32(ldr_base | (9 << 16) | (@as(u32, base_reg) << 5) | 10); // LDR* {W10|X10}, [Xbase, X9]
    const fused = try c.tryFuseDestVprLocal(instrs, pc.*);
    const vd = if (fused) |k| c.pinnedVpr(k) else try c.allocVReg();
    try emitDupGpr(c, vd, 10, elem);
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

fn emitSplat(c: anytype, elem: Elem, instrs: []const types.Instr, pc: *usize) !void {
    const val_item = c.popItem();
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

fn emitShiftSimd(c: anytype, elem: Elem, mask: u64, is_right: bool, is_signed: bool, instrs: []const types.Instr, pc: *usize) !void {
    const sh_item = c.popItem();
    const v_item = c.popItem();
    const vr = try c.materializeReadVec(v_item);
    if (sh_item == .const_u64) {
        const sh_amt: u64 = sh_item.const_u64 & mask;
        const signed_amt: u64 = if (is_right) (0 -% sh_amt) else sh_amt;
        try c.asm_.movImmediate64(9, signed_amt);
    } else {
        try c.materializeInto(sh_item, 9);
        try c.asm_.movImmediate64(10, mask);
        try c.asm_.andRegister64(9, 9, 10);
        if (is_right) {
            try c.emit32(@as(u32, 0xcb00_03e0) | (9 << 16) | 9); // NEG X9, X9
        }
    }
    try emitDupGpr(c, 28, 9, elem);
    const base: u32 = switch (elem) {
        .b16 => if (is_signed) 0x4e20_4400 else 0x6e20_4400,
        .h8 => if (is_signed) 0x4e60_4400 else 0x6e60_4400,
        .s4 => if (is_signed) 0x4ea0_4400 else 0x6ea0_4400,
        .d2 => if (is_signed) 0x4ee0_4400 else 0x6ee0_4400,
    };
    const fused = try c.tryFuseDestVprLocal(instrs, pc.*);
    const vd = if (fused) |k| c.pinnedVpr(k) else if (vr.owned) vr.reg else try c.allocVReg();
    try c.emit32(base | (28 << 16) | (@as(u32, vr.reg) << 5) | vd);
    if (vr.owned and vr.reg != vd) c.freeFReg(vr.reg);
    if (fused != null) pc.* += 1 else try c.pushItem(.{ .vreg = vd });
}
