//! Native AArch64 NEON lowering for WebAssembly fixed-width SIMD128 and
//! relaxed SIMD (#488 / #1154).
//!
//! Invoked directly by `Compiler` in `src/wasm/baseline.zig`. Every opcode
//! lowers to ARMv8.0 Advanced SIMD (NEON) machine instructions with zero
//! per-instruction interpreter callbacks.

const std = @import("std");
const types = @import("types.zig");
const simd = @import("simd.zig");

/// Validate whether a `.simd` instruction can be lowered natively.
/// Currently all 256 fixed-width SIMD128 + relaxed SIMD opcodes (`0x00..0x113`)
/// are lowered directly to AArch64 NEON; only the memory index (if any) must be usable.
pub fn validateSimdOp(compiler: anytype, instr: types.Instr) !void {
    switch (instr.imm) {
        .simd => {},
        .simd_v128 => {},
        .simd_shuffle => {},
        .simd_lane => {},
        .simd_memarg => |sm| _ = try compiler.checkMemUsable(sm.memarg.memory_index),
        .simd_memarg_lane => |sml| _ = try compiler.checkMemUsable(sml.memarg.memory_index),
        else => return error.UnsupportedOpcode,
    }
}

/// Emit AArch64 NEON machine code for any validated `.simd` instruction.
pub fn compileSimd(c: anytype, instr: types.Instr) !void {
    const op: simd.Op = switch (instr.imm) {
        .simd => |o| o,
        .simd_memarg => |sm| sm.op,
        .simd_v128 => |sv| sv.op,
        .simd_shuffle => |ss| ss.op,
        .simd_lane => |sl| sl.op,
        .simd_memarg_lane => |sml| sml.op,
        else => return error.UnsupportedOpcode,
    };

    switch (op) {
        // ---- Constants ----------------------------------------------------
        .v128_const => {
            try emitLoadV128Const(c, 0, instr.imm.simd_v128.bits);
            try c.push128(0);
        },

        // ---- Memory loads & stores ----------------------------------------
        .v128_load => {
            try c.emitMemBoundsCheck(instr.imm.simd_memarg.memarg, 16);
            // LDR Q0, [X2, X0]
            try c.emit32(0x3ce0_6800 | (0 << 16) | (2 << 5) | 0);
            try c.push128(0);
        },
        .v128_store => {
            _ = try c.checkMemUsable(instr.imm.simd_memarg.memarg.memory_index);
            try c.pop128(3); // Q3 = value (untouched by bounds check)
            try c.emitMemBoundsCheck(instr.imm.simd_memarg.memarg, 16);
            // STR Q3, [X2, X0]
            try c.emit32(0x3ca0_6800 | (0 << 16) | (2 << 5) | 3);
        },
        .v128_load32_zero => {
            try c.emitMemBoundsCheck(instr.imm.simd_memarg.memarg, 4);
            // LDR S0, [X2, X0] (zero-extends upper 96 bits of Q0)
            try c.emit32(0xbc60_6800 | (0 << 16) | (2 << 5) | 0);
            try c.push128(0);
        },
        .v128_load64_zero => {
            try c.emitMemBoundsCheck(instr.imm.simd_memarg.memarg, 8);
            // LDR D0, [X2, X0] (zero-extends upper 64 bits of Q0)
            try c.emit32(0xfc60_6800 | (0 << 16) | (2 << 5) | 0);
            try c.push128(0);
        },
        .v128_load8_splat => {
            try c.emitMemBoundsCheck(instr.imm.simd_memarg.memarg, 1);
            try c.emit32(0x3860_6800 | (0 << 16) | (2 << 5) | 0); // LDRB W0, [X2, X0]
            try emitDupGpr(c, 0, 0, .b16);
            try c.push128(0);
        },
        .v128_load16_splat => {
            try c.emitMemBoundsCheck(instr.imm.simd_memarg.memarg, 2);
            try c.emit32(0x7860_6800 | (0 << 16) | (2 << 5) | 0); // LDRH W0, [X2, X0]
            try emitDupGpr(c, 0, 0, .h8);
            try c.push128(0);
        },
        .v128_load32_splat => {
            try c.emitMemBoundsCheck(instr.imm.simd_memarg.memarg, 4);
            try c.emit32(0xb860_6800 | (0 << 16) | (2 << 5) | 0); // LDR W0, [X2, X0]
            try emitDupGpr(c, 0, 0, .s4);
            try c.push128(0);
        },
        .v128_load64_splat => {
            try c.emitMemBoundsCheck(instr.imm.simd_memarg.memarg, 8);
            try c.emit32(0xf860_6800 | (0 << 16) | (2 << 5) | 0); // LDR X0, [X2, X0]
            try emitDupGpr(c, 0, 0, .d2);
            try c.push128(0);
        },
        .v128_load8x8_s => {
            try c.emitMemBoundsCheck(instr.imm.simd_memarg.memarg, 8);
            try c.emit32(0xfc60_6800 | (0 << 16) | (2 << 5) | 0); // LDR D0, [X2, X0]
            try c.emit32(0x0f08_a400 | (0 << 5) | 0); // SXTL V0.8H, V0.8B (SSHLL #0)
            try c.push128(0);
        },
        .v128_load8x8_u => {
            try c.emitMemBoundsCheck(instr.imm.simd_memarg.memarg, 8);
            try c.emit32(0xfc60_6800 | (0 << 16) | (2 << 5) | 0);
            try c.emit32(0x2f08_a400 | (0 << 5) | 0); // UXTL V0.8H, V0.8B (USHLL #0)
            try c.push128(0);
        },
        .v128_load16x4_s => {
            try c.emitMemBoundsCheck(instr.imm.simd_memarg.memarg, 8);
            try c.emit32(0xfc60_6800 | (0 << 16) | (2 << 5) | 0);
            try c.emit32(0x0f10_a400 | (0 << 5) | 0); // SXTL V0.4S, V0.4H
            try c.push128(0);
        },
        .v128_load16x4_u => {
            try c.emitMemBoundsCheck(instr.imm.simd_memarg.memarg, 8);
            try c.emit32(0xfc60_6800 | (0 << 16) | (2 << 5) | 0);
            try c.emit32(0x2f10_a400 | (0 << 5) | 0); // UXTL V0.4S, V0.4H
            try c.push128(0);
        },
        .v128_load32x2_s => {
            try c.emitMemBoundsCheck(instr.imm.simd_memarg.memarg, 8);
            try c.emit32(0xfc60_6800 | (0 << 16) | (2 << 5) | 0);
            try c.emit32(0x0f20_a400 | (0 << 5) | 0); // SXTL V0.2D, V0.2S
            try c.push128(0);
        },
        .v128_load32x2_u => {
            try c.emitMemBoundsCheck(instr.imm.simd_memarg.memarg, 8);
            try c.emit32(0xfc60_6800 | (0 << 16) | (2 << 5) | 0);
            try c.emit32(0x2f20_a400 | (0 << 5) | 0); // UXTL V0.2D, V0.2S
            try c.push128(0);
        },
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
            try c.pop128(3); // Q3 = existing vector (preserved across bounds check)
            try c.emitMemBoundsCheck(sml.memarg, width);
            try c.emit32(ldr_base | (0 << 16) | (2 << 5) | 0); // LDR* {W0|X0}, [X2, X0]
            try emitInsGpr(c, 3, sml.lane, 0, elem);
            try c.push128(3);
        },
        .v128_store8_lane, .v128_store16_lane, .v128_store32_lane, .v128_store64_lane => {
            const sml = instr.imm.simd_memarg_lane;
            _ = try c.checkMemUsable(sml.memarg.memory_index);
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
            try c.pop128(3);
            try emitUmov(c, 3, 3, sml.lane, elem); // extract lane into X3 (preserved across bounds check)
            try c.emitMemBoundsCheck(sml.memarg, width);
            try c.emit32(str_base | (0 << 16) | (2 << 5) | 3); // STR* {W3|X3}, [X2, X0]
        },

        // ---- Splats, extract/replace lane, swizzle, shuffle ---------------
        .i8x16_splat => {
            try c.pop64(0);
            try emitDupGpr(c, 0, 0, .b16);
            try c.push128(0);
        },
        .i16x8_splat => {
            try c.pop64(0);
            try emitDupGpr(c, 0, 0, .h8);
            try c.push128(0);
        },
        .i32x4_splat, .f32x4_splat => {
            try c.pop64(0);
            try emitDupGpr(c, 0, 0, .s4);
            try c.push128(0);
        },
        .i64x2_splat, .f64x2_splat => {
            try c.pop64(0);
            try emitDupGpr(c, 0, 0, .d2);
            try c.push128(0);
        },
        .i8x16_extract_lane_s => {
            try c.pop128(0);
            try emitSmov(c, 0, 0, instr.imm.simd_lane.lane, .b16);
            try c.push64(0);
        },
        .i8x16_extract_lane_u => {
            try c.pop128(0);
            try emitUmov(c, 0, 0, instr.imm.simd_lane.lane, .b16);
            try c.push64(0);
        },
        .i16x8_extract_lane_s => {
            try c.pop128(0);
            try emitSmov(c, 0, 0, instr.imm.simd_lane.lane, .h8);
            try c.push64(0);
        },
        .i16x8_extract_lane_u => {
            try c.pop128(0);
            try emitUmov(c, 0, 0, instr.imm.simd_lane.lane, .h8);
            try c.push64(0);
        },
        .i32x4_extract_lane, .f32x4_extract_lane => {
            try c.pop128(0);
            try emitUmov(c, 0, 0, instr.imm.simd_lane.lane, .s4);
            try c.push64(0);
        },
        .i64x2_extract_lane, .f64x2_extract_lane => {
            try c.pop128(0);
            try emitUmov(c, 0, 0, instr.imm.simd_lane.lane, .d2);
            try c.push64(0);
        },
        .i8x16_replace_lane => {
            try c.pop64(0);
            try c.pop128(1);
            try emitInsGpr(c, 1, instr.imm.simd_lane.lane, 0, .b16);
            try c.push128(1);
        },
        .i16x8_replace_lane => {
            try c.pop64(0);
            try c.pop128(1);
            try emitInsGpr(c, 1, instr.imm.simd_lane.lane, 0, .h8);
            try c.push128(1);
        },
        .i32x4_replace_lane, .f32x4_replace_lane => {
            try c.pop64(0);
            try c.pop128(1);
            try emitInsGpr(c, 1, instr.imm.simd_lane.lane, 0, .s4);
            try c.push128(1);
        },
        .i64x2_replace_lane, .f64x2_replace_lane => {
            try c.pop64(0);
            try c.pop128(1);
            try emitInsGpr(c, 1, instr.imm.simd_lane.lane, 0, .d2);
            try c.push128(1);
        },
        .i8x16_swizzle, .i8x16_relaxed_swizzle => {
            try c.pop128(1); // indices
            try c.pop128(0); // table
            // TBL V2.16B, {V0.16B}, V1.16B (indices >= 16 yield 0 -> exact Wasm semantics!)
            try c.emit32(0x4e00_0000 | (1 << 16) | (0 << 5) | 2);
            try c.push128(2);
        },
        .i8x16_shuffle => {
            try c.pop128(1); // second source vector -> V1
            try c.pop128(0); // first source vector -> V0
            const lane_bits: u128 = @bitCast(instr.imm.simd_shuffle.lanes);
            try emitLoadV128Const(c, 2, lane_bits);
            // TBL V3.16B, {V0.16B, V1.16B}, V2.16B
            try c.emit32(0x4e00_2000 | (2 << 16) | (0 << 5) | 3);
            try c.push128(3);
        },

        // ---- Bitwise & lane select ----------------------------------------
        .v128_not => {
            try c.pop128(0);
            try c.emit32(0x6e20_5800 | (0 << 5) | 0); // MVN V0.16B, V0.16B
            try c.push128(0);
        },
        .v128_and => {
            try c.pop128(1);
            try c.pop128(0);
            try c.emit32(0x4e20_1c00 | (1 << 16) | (0 << 5) | 0); // AND V0.16B, V0.16B, V1.16B
            try c.push128(0);
        },
        .v128_andnot => {
            try c.pop128(1);
            try c.pop128(0);
            try c.emit32(0x4e60_1c00 | (1 << 16) | (0 << 5) | 0); // BIC V0.16B, V0.16B, V1.16B
            try c.push128(0);
        },
        .v128_or => {
            try c.pop128(1);
            try c.pop128(0);
            try c.emit32(0x4ea0_1c00 | (1 << 16) | (0 << 5) | 0); // ORR V0.16B, V0.16B, V1.16B
            try c.push128(0);
        },
        .v128_xor => {
            try c.pop128(1);
            try c.pop128(0);
            try c.emit32(0x6e20_1c00 | (1 << 16) | (0 << 5) | 0); // EOR V0.16B, V0.16B, V1.16B
            try c.push128(0);
        },
        .v128_bitselect,
        .i8x16_relaxed_laneselect,
        .i16x8_relaxed_laneselect,
        .i32x4_relaxed_laneselect,
        .i64x2_relaxed_laneselect,
        => {
            try c.pop128(2); // mask -> V2
            try c.pop128(1); // false / right -> V1
            try c.pop128(0); // true / left -> V0
            // BSL V2.16B, V0.16B, V1.16B => (V0 & V2) | (V1 & ~V2)
            try c.emit32(0x6e60_1c00 | (1 << 16) | (0 << 5) | 2);
            try c.push128(2);
        },

        // ---- Predicates & bitmasks ----------------------------------------
        .v128_any_true => {
            try c.pop128(0);
            try emitUmov(c, 0, 0, 0, .d2);
            try emitUmov(c, 1, 0, 1, .d2);
            try c.emit32(0xaa01_0000); // ORR X0, X0, X1
            try c.asm_.compareImmediate64(0, 0);
            try c.asm_.conditionalSet32(0, .ne);
            try c.push64(0);
        },
        .i8x16_all_true => {
            try c.pop128(0);
            try c.emit32(0x6e31_a800 | (0 << 5) | 0); // UMINV B0, V0.16B
            try emitUmov(c, 0, 0, 0, .b16);
            try c.asm_.compareImmediate32(0, 0);
            try c.asm_.conditionalSet32(0, .ne);
            try c.push64(0);
        },
        .i16x8_all_true => {
            try c.pop128(0);
            try c.emit32(0x6e71_a800 | (0 << 5) | 0); // UMINV H0, V0.8H
            try emitUmov(c, 0, 0, 0, .h8);
            try c.asm_.compareImmediate32(0, 0);
            try c.asm_.conditionalSet32(0, .ne);
            try c.push64(0);
        },
        .i32x4_all_true => {
            try c.pop128(0);
            try c.emit32(0x6eb1_a800 | (0 << 5) | 0); // UMINV S0, V0.4S
            try emitUmov(c, 0, 0, 0, .s4);
            try c.asm_.compareImmediate32(0, 0);
            try c.asm_.conditionalSet32(0, .ne);
            try c.push64(0);
        },
        .i64x2_all_true => {
            try c.pop128(0);
            try emitUmov(c, 0, 0, 0, .d2);
            try emitUmov(c, 1, 0, 1, .d2);
            try c.asm_.compareImmediate64(0, 0);
            try c.asm_.conditionalSet32(0, .ne);
            try c.asm_.compareImmediate64(1, 0);
            try c.asm_.conditionalSet32(1, .ne);
            try c.emit32(0x0a01_0000); // AND W0, W0, W1
            try c.push64(0);
        },
        .i8x16_bitmask => {
            try c.pop128(0);
            // SSHR V0.16B, V0.16B, #7 (immh=0001, immb=001 -> imm=0x09)
            try c.emit32(0x4f09_0400 | (0 << 5) | 0);
            try emitLoadV128Const(c, 1, (@as(u128, 0x8040_2010_0804_0201) << 64) | 0x8040_2010_0804_0201);
            try c.emit32(0x4e20_1c00 | (1 << 16) | (0 << 5) | 0); // AND V0, V0, V1
            // EXT V2.16B, V0.16B, V0.16B, #8 (bytes 8..15 into low half of V2)
            try c.emit32(0x6e00_4000 | (0 << 16) | (0 << 5) | 2);
            try c.emit32(0x0e31_b800 | (0 << 5) | 0); // ADDV B0, V0.8B
            try c.emit32(0x0e31_b800 | (2 << 5) | 2); // ADDV B2, V2.8B
            try emitUmov(c, 0, 0, 0, .b16);
            try emitUmov(c, 1, 2, 0, .b16);
            try c.emit32(0x2a01_2000); // ORR W0, W0, W1, LSL #8
            try c.push64(0);
        },
        .i16x8_bitmask => {
            try c.pop128(0);
            // SSHR V0.8H, V0.8H, #15 (immh=0010, immb=001 -> imm=0x11)
            try c.emit32(0x4f11_0400 | (0 << 5) | 0);
            try emitLoadV128Const(c, 1, (@as(u128, 0x0080_0040_0020_0010) << 64) | 0x0008_0004_0002_0001);
            try c.emit32(0x4e20_1c00 | (1 << 16) | (0 << 5) | 0);
            try c.emit32(0x4e71_b800 | (0 << 5) | 0); // ADDV H0, V0.8H
            try emitUmov(c, 0, 0, 0, .h8);
            try c.push64(0);
        },
        .i32x4_bitmask => {
            try c.pop128(0);
            // SSHR V0.4S, V0.4S, #31 (immh=0100, immb=001 -> imm=0x21)
            try c.emit32(0x4f21_0400 | (0 << 5) | 0);
            try emitLoadV128Const(c, 1, (@as(u128, 0x0000_0008_0000_0004) << 64) | 0x0000_0002_0000_0001);
            try c.emit32(0x4e20_1c00 | (1 << 16) | (0 << 5) | 0);
            try c.emit32(0x4eb1_b800 | (0 << 5) | 0); // ADDV S0, V0.4S
            try emitUmov(c, 0, 0, 0, .s4);
            try c.push64(0);
        },
        .i64x2_bitmask => {
            try c.pop128(0);
            try emitUmov(c, 0, 0, 0, .d2);
            try emitUmov(c, 1, 0, 1, .d2);
            try c.emit32(0xd37f_fc00); // LSR X0, X0, #63
            try c.emit32(0xd37f_fc21); // LSR X1, X1, #63
            try c.emit32(0xaa01_0400); // ORR X0, X0, X1, LSL #1
            try c.push64(0);
        },

        // ---- Integer comparisons ------------------------------------------
        .i8x16_eq => try emitBinSimd(c, 0x6e20_8c00), // CMEQ 16B
        .i16x8_eq => try emitBinSimd(c, 0x6e60_8c00), // CMEQ 8H
        .i32x4_eq => try emitBinSimd(c, 0x6ea0_8c00), // CMEQ 4S
        .i64x2_eq => try emitBinSimd(c, 0x6ee0_8c00), // CMEQ 2D
        .i8x16_ne => try emitBinSimdNot(c, 0x6e20_8c00),
        .i16x8_ne => try emitBinSimdNot(c, 0x6e60_8c00),
        .i32x4_ne => try emitBinSimdNot(c, 0x6ea0_8c00),
        .i64x2_ne => try emitBinSimdNot(c, 0x6ee0_8c00),
        .i8x16_gt_s => try emitBinSimd(c, 0x4e20_3400), // CMGT 16B
        .i16x8_gt_s => try emitBinSimd(c, 0x4e60_3400), // CMGT 8H
        .i32x4_gt_s => try emitBinSimd(c, 0x4ea0_3400), // CMGT 4S
        .i64x2_gt_s => try emitBinSimd(c, 0x4ee0_3400), // CMGT 2D
        .i8x16_lt_s => try emitBinSimdSwap(c, 0x4e20_3400),
        .i16x8_lt_s => try emitBinSimdSwap(c, 0x4e60_3400),
        .i32x4_lt_s => try emitBinSimdSwap(c, 0x4ea0_3400),
        .i64x2_lt_s => try emitBinSimdSwap(c, 0x4ee0_3400),
        .i8x16_ge_s => try emitBinSimd(c, 0x4e20_3c00), // CMGE 16B
        .i16x8_ge_s => try emitBinSimd(c, 0x4e60_3c00), // CMGE 8H
        .i32x4_ge_s => try emitBinSimd(c, 0x4ea0_3c00), // CMGE 4S
        .i64x2_ge_s => try emitBinSimd(c, 0x4ee0_3c00), // CMGE 2D
        .i8x16_le_s => try emitBinSimdSwap(c, 0x4e20_3c00),
        .i16x8_le_s => try emitBinSimdSwap(c, 0x4e60_3c00),
        .i32x4_le_s => try emitBinSimdSwap(c, 0x4ea0_3c00),
        .i64x2_le_s => try emitBinSimdSwap(c, 0x4ee0_3c00),
        .i8x16_gt_u => try emitBinSimd(c, 0x6e20_3400), // CMHI 16B
        .i16x8_gt_u => try emitBinSimd(c, 0x6e60_3400), // CMHI 8H
        .i32x4_gt_u => try emitBinSimd(c, 0x6ea0_3400), // CMHI 4S
        .i8x16_lt_u => try emitBinSimdSwap(c, 0x6e20_3400),
        .i16x8_lt_u => try emitBinSimdSwap(c, 0x6e60_3400),
        .i32x4_lt_u => try emitBinSimdSwap(c, 0x6ea0_3400),
        .i8x16_ge_u => try emitBinSimd(c, 0x6e20_3c00), // CMHS 16B
        .i16x8_ge_u => try emitBinSimd(c, 0x6e60_3c00), // CMHS 8H
        .i32x4_ge_u => try emitBinSimd(c, 0x6ea0_3c00), // CMHS 4S
        .i8x16_le_u => try emitBinSimdSwap(c, 0x6e20_3c00),
        .i16x8_le_u => try emitBinSimdSwap(c, 0x6e60_3c00),
        .i32x4_le_u => try emitBinSimdSwap(c, 0x6ea0_3c00),

        // ---- Float comparisons --------------------------------------------
        .f32x4_eq => try emitBinSimd(c, 0x4e20_e400), // FCMEQ 4S
        .f64x2_eq => try emitBinSimd(c, 0x4e60_e400), // FCMEQ 2D
        .f32x4_ne => try emitBinSimdNot(c, 0x4e20_e400),
        .f64x2_ne => try emitBinSimdNot(c, 0x4e60_e400),
        .f32x4_gt => try emitBinSimd(c, 0x6ea0_e400), // FCMGT 4S
        .f64x2_gt => try emitBinSimd(c, 0x6ee0_e400), // FCMGT 2D
        .f32x4_lt => try emitBinSimdSwap(c, 0x6ea0_e400),
        .f64x2_lt => try emitBinSimdSwap(c, 0x6ee0_e400),
        .f32x4_ge => try emitBinSimd(c, 0x6e20_e400), // FCMGE 4S
        .f64x2_ge => try emitBinSimd(c, 0x6e60_e400), // FCMGE 2D
        .f32x4_le => try emitBinSimdSwap(c, 0x6e20_e400),
        .f64x2_le => try emitBinSimdSwap(c, 0x6e60_e400),

        // ---- Integer unary ------------------------------------------------
        .i8x16_abs => try emitUnarySimd(c, 0x4e20_b800), // ABS 16B
        .i16x8_abs => try emitUnarySimd(c, 0x4e60_b800), // ABS 8H
        .i32x4_abs => try emitUnarySimd(c, 0x4ea0_b800), // ABS 4S
        .i64x2_abs => try emitUnarySimd(c, 0x4ee0_b800), // ABS 2D
        .i8x16_neg => try emitUnarySimd(c, 0x6e20_b800), // NEG 16B
        .i16x8_neg => try emitUnarySimd(c, 0x6e60_b800), // NEG 8H
        .i32x4_neg => try emitUnarySimd(c, 0x6ea0_b800), // NEG 4S
        .i64x2_neg => try emitUnarySimd(c, 0x6ee0_b800), // NEG 2D
        .i8x16_popcnt => try emitUnarySimd(c, 0x4e20_5800), // CNT 16B

        // ---- Integer arithmetic, sat, min/max, avgr, q15mulr --------------
        .i8x16_add => try emitBinSimd(c, 0x4e20_8400), // ADD 16B
        .i16x8_add => try emitBinSimd(c, 0x4e60_8400), // ADD 8H
        .i32x4_add => try emitBinSimd(c, 0x4ea0_8400), // ADD 4S
        .i64x2_add => try emitBinSimd(c, 0x4ee0_8400), // ADD 2D
        .i8x16_sub => try emitBinSimd(c, 0x6e20_8400), // SUB 16B
        .i16x8_sub => try emitBinSimd(c, 0x6e60_8400), // SUB 8H
        .i32x4_sub => try emitBinSimd(c, 0x6ea0_8400), // SUB 4S
        .i64x2_sub => try emitBinSimd(c, 0x6ee0_8400), // SUB 2D
        .i8x16_add_sat_s => try emitBinSimd(c, 0x4e20_0c00), // SQADD 16B
        .i16x8_add_sat_s => try emitBinSimd(c, 0x4e60_0c00), // SQADD 8H
        .i8x16_add_sat_u => try emitBinSimd(c, 0x6e20_0c00), // UQADD 16B
        .i16x8_add_sat_u => try emitBinSimd(c, 0x6e60_0c00), // UQADD 8H
        .i8x16_sub_sat_s => try emitBinSimd(c, 0x4e20_2c00), // SQSUB 16B
        .i16x8_sub_sat_s => try emitBinSimd(c, 0x4e60_2c00), // SQSUB 8H
        .i8x16_sub_sat_u => try emitBinSimd(c, 0x6e20_2c00), // UQSUB 16B
        .i16x8_sub_sat_u => try emitBinSimd(c, 0x6e60_2c00), // UQSUB 8H
        .i16x8_mul => try emitBinSimd(c, 0x4e60_9c00), // MUL 8H
        .i32x4_mul => try emitBinSimd(c, 0x4ea0_9c00), // MUL 4S
        .i64x2_mul => {
            try c.pop128(1);
            try c.pop128(0);
            try emitUmov(c, 0, 0, 0, .d2);
            try emitUmov(c, 1, 1, 0, .d2);
            try c.asm_.multiply64(0, 0, 1);
            try emitInsGpr(c, 2, 0, 0, .d2);
            try emitUmov(c, 0, 0, 1, .d2);
            try emitUmov(c, 1, 1, 1, .d2);
            try c.asm_.multiply64(0, 0, 1);
            try emitInsGpr(c, 2, 1, 0, .d2);
            try c.push128(2);
        },
        .i8x16_min_s => try emitBinSimd(c, 0x4e20_6c00), // SMIN 16B
        .i16x8_min_s => try emitBinSimd(c, 0x4e60_6c00), // SMIN 8H
        .i32x4_min_s => try emitBinSimd(c, 0x4ea0_6c00), // SMIN 4S
        .i8x16_min_u => try emitBinSimd(c, 0x6e20_6c00), // UMIN 16B
        .i16x8_min_u => try emitBinSimd(c, 0x6e60_6c00), // UMIN 8H
        .i32x4_min_u => try emitBinSimd(c, 0x6ea0_6c00), // UMIN 4S
        .i8x16_max_s => try emitBinSimd(c, 0x4e20_6400), // SMAX 16B
        .i16x8_max_s => try emitBinSimd(c, 0x4e60_6400), // SMAX 8H
        .i32x4_max_s => try emitBinSimd(c, 0x4ea0_6400), // SMAX 4S
        .i8x16_max_u => try emitBinSimd(c, 0x6e20_6400), // UMAX 16B
        .i16x8_max_u => try emitBinSimd(c, 0x6e60_6400), // UMAX 8H
        .i32x4_max_u => try emitBinSimd(c, 0x6ea0_6400), // UMAX 4S
        .i8x16_avgr_u => try emitBinSimd(c, 0x6e20_1400), // URHADD 16B
        .i16x8_avgr_u => try emitBinSimd(c, 0x6e60_1400), // URHADD 8H
        .i16x8_q15mulr_sat_s, .i16x8_relaxed_q15mulr_s => try emitBinSimd(c, 0x6e60_b400), // SQRDMULH 8H

        // ---- Narrow, extend, extadd_pairwise, extmul, dot -----------------
        .i8x16_narrow_i16x8_s => {
            try c.pop128(1);
            try c.pop128(0);
            try c.emit32(0x0e21_4800 | (0 << 5) | 0); // SQXTN V0.8B, V0.8H
            try c.emit32(0x4e21_4800 | (1 << 5) | 0); // SQXTN2 V0.16B, V1.8H
            try c.push128(0);
        },
        .i8x16_narrow_i16x8_u => {
            try c.pop128(1);
            try c.pop128(0);
            try c.emit32(0x2e21_2800 | (0 << 5) | 0); // SQXTUN V0.8B, V0.8H
            try c.emit32(0x6e21_2800 | (1 << 5) | 0); // SQXTUN2 V0.16B, V1.8H
            try c.push128(0);
        },
        .i16x8_narrow_i32x4_s => {
            try c.pop128(1);
            try c.pop128(0);
            try c.emit32(0x0e61_4800 | (0 << 5) | 0); // SQXTN V0.4H, V0.4S
            try c.emit32(0x4e61_4800 | (1 << 5) | 0); // SQXTN2 V0.8H, V1.4S
            try c.push128(0);
        },
        .i16x8_narrow_i32x4_u => {
            try c.pop128(1);
            try c.pop128(0);
            try c.emit32(0x2e61_2800 | (0 << 5) | 0); // SQXTUN V0.4H, V0.4S
            try c.emit32(0x6e61_2800 | (1 << 5) | 0); // SQXTUN2 V0.8H, V1.4S
            try c.push128(0);
        },
        .i16x8_extend_low_i8x16_s => try emitUnarySimd(c, 0x0f08_a400), // SXTL V0.8H, V0.8B
        .i16x8_extend_high_i8x16_s => try emitUnarySimd(c, 0x4f08_a400), // SXTL2 V0.8H, V0.16B
        .i16x8_extend_low_i8x16_u => try emitUnarySimd(c, 0x2f08_a400), // UXTL V0.8H, V0.8B
        .i16x8_extend_high_i8x16_u => try emitUnarySimd(c, 0x6f08_a400), // UXTL2 V0.8H, V0.16B
        .i32x4_extend_low_i16x8_s => try emitUnarySimd(c, 0x0f10_a400), // SXTL V0.4S, V0.4H
        .i32x4_extend_high_i16x8_s => try emitUnarySimd(c, 0x4f10_a400), // SXTL2 V0.4S, V0.8H
        .i32x4_extend_low_i16x8_u => try emitUnarySimd(c, 0x2f10_a400), // UXTL V0.4S, V0.4H
        .i32x4_extend_high_i16x8_u => try emitUnarySimd(c, 0x6f10_a400), // UXTL2 V0.4S, V0.8H
        .i64x2_extend_low_i32x4_s => try emitUnarySimd(c, 0x0f20_a400), // SXTL V0.2D, V0.2S
        .i64x2_extend_high_i32x4_s => try emitUnarySimd(c, 0x4f20_a400), // SXTL2 V0.2D, V0.4S
        .i64x2_extend_low_i32x4_u => try emitUnarySimd(c, 0x2f20_a400), // UXTL V0.2D, V0.2S
        .i64x2_extend_high_i32x4_u => try emitUnarySimd(c, 0x6f20_a400), // UXTL2 V0.2D, V0.4S
        .i16x8_extadd_pairwise_i8x16_s => try emitUnarySimd(c, 0x4e20_2800), // SADDLP 8H, 16B
        .i16x8_extadd_pairwise_i8x16_u => try emitUnarySimd(c, 0x6e20_2800), // UADDLP 8H, 16B
        .i32x4_extadd_pairwise_i16x8_s => try emitUnarySimd(c, 0x4e60_2800), // SADDLP 4S, 8H
        .i32x4_extadd_pairwise_i16x8_u => try emitUnarySimd(c, 0x6e60_2800), // UADDLP 4S, 8H
        .i16x8_extmul_low_i8x16_s => try emitBinSimd(c, 0x0e20_c000), // SMULL 8H, 8B, 8B
        .i16x8_extmul_high_i8x16_s => try emitBinSimd(c, 0x4e20_c000), // SMULL2 8H, 16B, 16B
        .i16x8_extmul_low_i8x16_u => try emitBinSimd(c, 0x2e20_c000), // UMULL 8H, 8B, 8B
        .i16x8_extmul_high_i8x16_u => try emitBinSimd(c, 0x6e20_c000), // UMULL2 8H, 16B, 16B
        .i32x4_extmul_low_i16x8_s => try emitBinSimd(c, 0x0e60_c000), // SMULL 4S, 4H, 4H
        .i32x4_extmul_high_i16x8_s => try emitBinSimd(c, 0x4e60_c000), // SMULL2 4S, 8H, 8H
        .i32x4_extmul_low_i16x8_u => try emitBinSimd(c, 0x2e60_c000), // UMULL 4S, 4H, 4H
        .i32x4_extmul_high_i16x8_u => try emitBinSimd(c, 0x6e60_c000), // UMULL2 4S, 8H, 8H
        .i64x2_extmul_low_i32x4_s => try emitBinSimd(c, 0x0ea0_c000), // SMULL 2D, 2S, 2S
        .i64x2_extmul_high_i32x4_s => try emitBinSimd(c, 0x4ea0_c000), // SMULL2 2D, 4S, 4S
        .i64x2_extmul_low_i32x4_u => try emitBinSimd(c, 0x2ea0_c000), // UMULL 2D, 2S, 2S
        .i64x2_extmul_high_i32x4_u => try emitBinSimd(c, 0x6ea0_c000), // UMULL2 2D, 4S, 4S
        .i32x4_dot_i16x8_s => {
            try c.pop128(1);
            try c.pop128(0);
            try c.emit32(0x0e60_c000 | (1 << 16) | (0 << 5) | 2); // SMULL V2.4S, V0.4H, V1.4H
            try c.emit32(0x4e60_c000 | (1 << 16) | (0 << 5) | 3); // SMULL2 V3.4S, V0.8H, V1.8H
            try c.emit32(0x4ea0_bc00 | (3 << 16) | (2 << 5) | 0); // ADDP V0.4S, V2.4S, V3.4S
            try c.push128(0);
        },
        .i16x8_relaxed_dot_i8x16_i7x16_s => {
            try c.pop128(1);
            try c.pop128(0);
            try c.emit32(0x0e20_c000 | (1 << 16) | (0 << 5) | 2); // SMULL V2.8H, V0.8B, V1.8B
            try c.emit32(0x4e20_c000 | (1 << 16) | (0 << 5) | 3); // SMULL2 V3.8H, V0.16B, V1.16B
            try c.emit32(0x4e60_bc00 | (3 << 16) | (2 << 5) | 0); // ADDP V0.8H, V2.8H, V3.8H
            try c.push128(0);
        },
        .i32x4_relaxed_dot_i8x16_i7x16_add_s => {
            try c.pop128(4); // addend
            try c.pop128(1); // right
            try c.pop128(0); // left
            try c.emit32(0x0e20_c000 | (1 << 16) | (0 << 5) | 2); // SMULL V2.8H, V0.8B, V1.8B
            try c.emit32(0x4e20_c000 | (1 << 16) | (0 << 5) | 3); // SMULL2 V3.8H, V0.16B, V1.16B
            try c.emit32(0x4e60_2800 | (2 << 5) | 2); // SADDLP V2.4S, V2.8H
            try c.emit32(0x4e60_2800 | (3 << 5) | 3); // SADDLP V3.4S, V3.8H
            try c.emit32(0x4ea0_bc00 | (3 << 16) | (2 << 5) | 0); // ADDP V0.4S, V2.4S, V3.4S
            try c.emit32(0x4ea0_8400 | (4 << 16) | (0 << 5) | 0); // ADD V0.4S, V0.4S, V4.4S
            try c.push128(0);
        },

        // ---- Integer shifts (count % lane_bits, DUP, SSHL/USHL) -----------
        .i8x16_shl => try emitShiftSimd(c, .b16, 7, false, false),
        .i8x16_shr_s => try emitShiftSimd(c, .b16, 7, true, true),
        .i8x16_shr_u => try emitShiftSimd(c, .b16, 7, true, false),
        .i16x8_shl => try emitShiftSimd(c, .h8, 15, false, false),
        .i16x8_shr_s => try emitShiftSimd(c, .h8, 15, true, true),
        .i16x8_shr_u => try emitShiftSimd(c, .h8, 15, true, false),
        .i32x4_shl => try emitShiftSimd(c, .s4, 31, false, false),
        .i32x4_shr_s => try emitShiftSimd(c, .s4, 31, true, true),
        .i32x4_shr_u => try emitShiftSimd(c, .s4, 31, true, false),
        .i64x2_shl => try emitShiftSimd(c, .d2, 63, false, false),
        .i64x2_shr_s => try emitShiftSimd(c, .d2, 63, true, true),
        .i64x2_shr_u => try emitShiftSimd(c, .d2, 63, true, false),

        // ---- Float unary, arithmetic, min/max, pmin/pmax, rounding --------
        .f32x4_abs => try emitUnarySimd(c, 0x4ea0_f800), // FABS 4S
        .f64x2_abs => try emitUnarySimd(c, 0x4ee0_f800), // FABS 2D
        .f32x4_neg => try emitUnarySimd(c, 0x6ea0_f800), // FNEG 4S
        .f64x2_neg => try emitUnarySimd(c, 0x6ee0_f800), // FNEG 2D
        .f32x4_sqrt => try emitUnarySimd(c, 0x6ea1_f800), // FSQRT 4S
        .f64x2_sqrt => try emitUnarySimd(c, 0x6ee1_f800), // FSQRT 2D
        .f32x4_ceil => try emitUnarySimd(c, 0x4ea1_8800), // FRINTP 4S
        .f64x2_ceil => try emitUnarySimd(c, 0x4ee1_8800), // FRINTP 2D
        .f32x4_floor => try emitUnarySimd(c, 0x4e21_9800), // FRINTM 4S
        .f64x2_floor => try emitUnarySimd(c, 0x4e61_9800), // FRINTM 2D
        .f32x4_trunc => try emitUnarySimd(c, 0x4ea1_9800), // FRINTZ 4S
        .f64x2_trunc => try emitUnarySimd(c, 0x4ee1_9800), // FRINTZ 2D
        .f32x4_nearest => try emitUnarySimd(c, 0x4e21_8800), // FRINTN 4S
        .f64x2_nearest => try emitUnarySimd(c, 0x4e61_8800), // FRINTN 2D
        .f32x4_add => try emitBinSimd(c, 0x4e20_d400), // FADD 4S
        .f64x2_add => try emitBinSimd(c, 0x4e60_d400), // FADD 2D
        .f32x4_sub => try emitBinSimd(c, 0x4ea0_d400), // FSUB 4S
        .f64x2_sub => try emitBinSimd(c, 0x4ee0_d400), // FSUB 2D
        .f32x4_mul => try emitBinSimd(c, 0x6e20_dc00), // FMUL 4S
        .f64x2_mul => try emitBinSimd(c, 0x6e60_dc00), // FMUL 2D
        .f32x4_div => try emitBinSimd(c, 0x6e20_fc00), // FDIV 4S
        .f64x2_div => try emitBinSimd(c, 0x6e60_fc00), // FDIV 2D
        .f32x4_min => try emitBinSimd(c, 0x4ea0_f400), // FMIN 4S (exact Wasm NaN & -0 semantics)
        .f64x2_min => try emitBinSimd(c, 0x4ee0_f400), // FMIN 2D
        .f32x4_max => try emitBinSimd(c, 0x4e20_f400), // FMAX 4S
        .f64x2_max => try emitBinSimd(c, 0x4e60_f400), // FMAX 2D
        .f32x4_pmin, .f32x4_relaxed_min => try emitPMinMax(c, 0x6ea0_e400, true), // FCMGT 4S + BSL
        .f32x4_pmax, .f32x4_relaxed_max => try emitPMinMax(c, 0x6ea0_e400, false),
        .f64x2_pmin, .f64x2_relaxed_min => try emitPMinMax(c, 0x6ee0_e400, true), // FCMGT 2D + BSL
        .f64x2_pmax, .f64x2_relaxed_max => try emitPMinMax(c, 0x6ee0_e400, false),
        .f32x4_relaxed_madd => {
            try c.pop128(2); // addend -> V2
            try c.pop128(1); // right -> V1
            try c.pop128(0); // left -> V0
            try c.emit32(0x4e20_cc00 | (1 << 16) | (0 << 5) | 2); // FMLA V2.4S, V0.4S, V1.4S
            try c.push128(2);
        },
        .f32x4_relaxed_nmadd => {
            try c.pop128(2);
            try c.pop128(1);
            try c.pop128(0);
            try c.emit32(0x4ea0_cc00 | (1 << 16) | (0 << 5) | 2); // FMLS V2.4S, V0.4S, V1.4S
            try c.push128(2);
        },
        .f64x2_relaxed_madd => {
            try c.pop128(2);
            try c.pop128(1);
            try c.pop128(0);
            try c.emit32(0x4e60_cc00 | (1 << 16) | (0 << 5) | 2); // FMLA V2.2D, V0.2D, V1.2D
            try c.push128(2);
        },
        .f64x2_relaxed_nmadd => {
            try c.pop128(2);
            try c.pop128(1);
            try c.pop128(0);
            try c.emit32(0x4ee0_cc00 | (1 << 16) | (0 << 5) | 2); // FMLS V2.2D, V0.2D, V1.2D
            try c.push128(2);
        },

        // ---- Float <-> int & float width conversions ----------------------
        .i32x4_trunc_sat_f32x4_s, .i32x4_relaxed_trunc_f32x4_s => try emitUnarySimd(c, 0x4ea1_b800), // FCVTZS 4S
        .i32x4_trunc_sat_f32x4_u, .i32x4_relaxed_trunc_f32x4_u => try emitUnarySimd(c, 0x6ea1_b800), // FCVTZU 4S
        .f32x4_convert_i32x4_s => try emitUnarySimd(c, 0x4e21_d800), // SCVTF 4S
        .f32x4_convert_i32x4_u => try emitUnarySimd(c, 0x6e21_d800), // UCVTF 4S
        .f32x4_demote_f64x2_zero => try emitUnarySimd(c, 0x0e61_6800), // FCVTN V0.2S, V0.2D (zeroes upper 64 bits!)
        .f64x2_promote_low_f32x4 => try emitUnarySimd(c, 0x0e61_7800), // FCVTL V0.2D, V0.2S
        .f64x2_convert_low_i32x4_s => {
            try c.pop128(0);
            try c.emit32(0x0f20_a400 | (0 << 5) | 0); // SXTL V0.2D, V0.2S
            try c.emit32(0x4e61_d800 | (0 << 5) | 0); // SCVTF V0.2D, V0.2D
            try c.push128(0);
        },
        .f64x2_convert_low_i32x4_u => {
            try c.pop128(0);
            try c.emit32(0x2f20_a400 | (0 << 5) | 0); // UXTL V0.2D, V0.2S
            try c.emit32(0x6e61_d800 | (0 << 5) | 0); // UCVTF V0.2D, V0.2D
            try c.push128(0);
        },
        .i32x4_trunc_sat_f64x2_s_zero, .i32x4_relaxed_trunc_f64x2_s_zero => {
            try c.pop128(0);
            try c.emit32(0x4ee1_b800 | (0 << 5) | 0); // FCVTZS V0.2D, V0.2D
            try c.emit32(0x0ea1_4800 | (0 << 5) | 0); // SQXTN V0.2S, V0.2D (clamps to i32 & zeroes upper 64 bits!)
            try c.push128(0);
        },
        .i32x4_trunc_sat_f64x2_u_zero, .i32x4_relaxed_trunc_f64x2_u_zero => {
            try c.pop128(0);
            try c.emit32(0x6ee1_b800 | (0 << 5) | 0); // FCVTZU V0.2D, V0.2D
            try c.emit32(0x2ea1_4800 | (0 << 5) | 0); // UQXTN V0.2S, V0.2D (clamps to u32 & zeroes upper 64 bits!)
            try c.push128(0);
        },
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

fn emitDupGpr(c: anytype, vd: u5, rn: u5, elem: Elem) !void {
    const imm5: u32 = switch (elem) {
        .b16 => 0b00001,
        .h8 => 0b00010,
        .s4 => 0b00100,
        .d2 => 0b01000,
    };
    try c.emit32(0x4e00_0c00 | (imm5 << 16) | (@as(u32, rn) << 5) | vd);
}

fn emitInsGpr(c: anytype, vd: u5, lane: u8, rn: u5, elem: Elem) !void {
    try c.emit32(0x4e00_1c00 | (elemImm5(elem, lane) << 16) | (@as(u32, rn) << 5) | vd);
}

fn emitUmov(c: anytype, rd: u5, vn: u5, lane: u8, elem: Elem) !void {
    const base: u32 = if (elem == .d2) 0x4e00_3c00 else 0x0e00_3c00;
    try c.emit32(base | (elemImm5(elem, lane) << 16) | (@as(u32, vn) << 5) | rd);
}

fn emitSmov(c: anytype, rd: u5, vn: u5, lane: u8, elem: Elem) !void {
    // Q=0 -> sign-extends into 32-bit Wd (zero-extending upper 32 bits of Xd)
    try c.emit32(0x0e00_2c00 | (elemImm5(elem, lane) << 16) | (@as(u32, vn) << 5) | rd);
}

fn emitLoadV128Const(c: anytype, vd: u5, bits: u128) !void {
    const lo: u64 = @truncate(bits);
    const hi: u64 = @truncate(bits >> 64);
    try c.asm_.movImmediate64(0, lo);
    try emitInsGpr(c, vd, 0, 0, .d2);
    try c.asm_.movImmediate64(0, hi);
    try emitInsGpr(c, vd, 1, 0, .d2);
}

fn emitUnarySimd(c: anytype, base: u32) !void {
    try c.pop128(0);
    try c.emit32(base | (0 << 5) | 0);
    try c.push128(0);
}

fn emitBinSimd(c: anytype, base: u32) !void {
    try c.pop128(1); // rhs -> V1
    try c.pop128(0); // lhs -> V0
    try c.emit32(base | (1 << 16) | (0 << 5) | 0);
    try c.push128(0);
}

fn emitBinSimdSwap(c: anytype, base: u32) !void {
    try c.pop128(1); // rhs -> V1
    try c.pop128(0); // lhs -> V0
    try c.emit32(base | (0 << 16) | (1 << 5) | 0);
    try c.push128(0);
}

fn emitBinSimdNot(c: anytype, base: u32) !void {
    try c.pop128(1);
    try c.pop128(0);
    try c.emit32(base | (1 << 16) | (0 << 5) | 0);
    try c.emit32(0x6e20_5800 | (0 << 5) | 0); // MVN V0.16B, V0.16B
    try c.push128(0);
}

fn emitPMinMax(c: anytype, fcmgt_base: u32, is_min: bool) !void {
    try c.pop128(1); // b -> V1
    try c.pop128(0); // a -> V0
    // pmin(a, b) = (b < a) ? b : a  => mask = (a > b) = FCMGT V2, V0, V1
    // pmax(a, b) = (a < b) ? b : a  => mask = (b > a) = FCMGT V2, V1, V0
    if (is_min) {
        try c.emit32(fcmgt_base | (1 << 16) | (0 << 5) | 2);
    } else {
        try c.emit32(fcmgt_base | (0 << 16) | (1 << 5) | 2);
    }
    // BSL V2.16B, V1.16B, V0.16B => mask ? V1 (b) : V0 (a)
    try c.emit32(0x6e60_1c00 | (0 << 16) | (1 << 5) | 2);
    try c.push128(2);
}

fn emitShiftSimd(c: anytype, elem: Elem, mask: u64, is_right: bool, is_signed: bool) !void {
    try c.pop64(0); // shift amount (i32) in X0
    try c.pop128(0); // vector in V0
    // X0 = X0 & mask (logical AND via MOV X1, mask; AND X0, X0, X1)
    try c.asm_.movImmediate64(1, mask);
    try c.emit32(0x8a01_0000); // AND X0, X0, X1
    if (is_right) {
        // Negate shift count for AArch64 SSHL/USHL right-shift semantics
        try c.emit32(0xcb00_03e0); // SUB X0, XZR, X0 (NEG X0, X0)
    }
    try emitDupGpr(c, 1, 0, elem);
    const base: u32 = switch (elem) {
        .b16 => if (is_signed) 0x4e20_4400 else 0x6e20_4400, // SSHL/USHL 16B
        .h8 => if (is_signed) 0x4e60_4400 else 0x6e60_4400, // SSHL/USHL 8H
        .s4 => if (is_signed) 0x4ea0_4400 else 0x6ea0_4400, // SSHL/USHL 4S
        .d2 => if (is_signed) 0x4ee0_4400 else 0x6ee0_4400, // SSHL/USHL 2D
    };
    // SSHL/USHL V0, V0, V1
    try c.emit32(base | (1 << 16) | (0 << 5) | 0);
    try c.push128(0);
}
