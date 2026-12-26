//! Native x86-64 SSE2/SSSE3/SSE4.1/SSE4.2 lowering for WebAssembly fixed-width
//! SIMD128 in `src/wasm/baseline_x86_64.zig` (#484 / #488 / #1185).
//!
//! Uses strictly volatile registers (`xmm0..xmm5`, `rax, rcx, rdx, r8..r11`)
//! across both System V (`darwin_x86_64`, `linux_x86_64`) and Windows x64
//! (`windows_x86_64`) ABIs so no extra callee-saved vector spills are needed
//! and `UnwindPlan.x86_64_frame_pointer` remains unchanged.

const std = @import("std");
const types = @import("types.zig");
const simd = @import("simd.zig");
const x64 = @import("../jit/x86_64.zig");

const Xmm = x64.Xmm;
const Mem = x64.Mem;

fn emitLoadV128Imm(c: anytype, dst: Xmm, bits: u128) !void {
    if (bits == 0) {
        try c.asm_.pxor(dst, dst);
        return;
    }
    const lo: u64 = @truncate(bits);
    const hi: u64 = @truncate(bits >> 64);
    try c.asm_.movImm64(.rax, lo);
    try c.asm_.movqFromGpr(dst, .rax);
    if (hi == lo) {
        try c.asm_.punpcklqdq(dst, dst);
    } else if (hi != 0) {
        try c.asm_.movImm64(.rax, hi);
        try c.asm_.pinsrq(dst, .rax, 1);
    }
}

fn emitSplatByteImm(c: anytype, dst: Xmm, b: u8) !void {
    const rep64: u64 = @as(u64, b) * 0x0101_0101_0101_0101;
    try c.asm_.movImm64(.rax, rep64);
    try c.asm_.movqFromGpr(dst, .rax);
    try c.asm_.punpcklqdq(dst, dst);
}

fn emitSplat32Imm(c: anytype, dst: Xmm, v: u32) !void {
    try c.asm_.movImm32(.rax, v);
    try c.asm_.movdFromGpr(dst, .rax);
    try c.asm_.pshufd(dst, dst, 0);
}

fn emitSplat64Imm(c: anytype, dst: Xmm, v: u64) !void {
    try c.asm_.movImm64(.rax, v);
    try c.asm_.movqFromGpr(dst, .rax);
    try c.asm_.punpcklqdq(dst, dst);
}

fn emitNot(c: anytype, dst: Xmm, tmp: Xmm) !void {
    try c.asm_.pcmpeqd(tmp, tmp);
    try c.asm_.pxor(dst, tmp);
}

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
            try emitLoadV128Imm(c, .xmm0, instr.imm.simd_v128.bits);
            try c.pushV128(.xmm0);
        },

        // ---- Linear memory loads & stores (mem0, multi-memory, memory64) --
        .v128_load => {
            try c.emitMemBoundsCheck(instr.imm.simd_memarg.memarg, 16);
            try c.asm_.loadDqu(.xmm0, Mem.indexed(.rcx, .rax, .x1, 0));
            try c.pushV128(.xmm0);
        },
        .v128_store => {
            try c.popV128(.xmm0);
            try c.emitMemBoundsCheck(instr.imm.simd_memarg.memarg, 16);
            try c.asm_.storeDqu(Mem.indexed(.rcx, .rax, .x1, 0), .xmm0);
        },
        .v128_load32_zero => {
            try c.emitMemBoundsCheck(instr.imm.simd_memarg.memarg, 4);
            try c.asm_.load32(.rax, Mem.indexed(.rcx, .rax, .x1, 0));
            try c.asm_.movdFromGpr(.xmm0, .rax);
            try c.pushV128(.xmm0);
        },
        .v128_load64_zero => {
            try c.emitMemBoundsCheck(instr.imm.simd_memarg.memarg, 8);
            try c.asm_.load64(.rax, Mem.indexed(.rcx, .rax, .x1, 0));
            try c.asm_.movqFromGpr(.xmm0, .rax);
            try c.pushV128(.xmm0);
        },
        .v128_load8_splat => {
            try c.emitMemBoundsCheck(instr.imm.simd_memarg.memarg, 1);
            try c.asm_.load8ZeroExt(.rax, Mem.indexed(.rcx, .rax, .x1, 0));
            try c.asm_.movdFromGpr(.xmm0, .rax);
            try c.asm_.pxor(.xmm1, .xmm1);
            try c.asm_.pshufb(.xmm0, .xmm1);
            try c.pushV128(.xmm0);
        },
        .v128_load16_splat => {
            try c.emitMemBoundsCheck(instr.imm.simd_memarg.memarg, 2);
            try c.asm_.load16ZeroExt(.rax, Mem.indexed(.rcx, .rax, .x1, 0));
            try c.asm_.movdFromGpr(.xmm0, .rax);
            try c.asm_.pshuflw(.xmm0, .xmm0, 0);
            try c.asm_.pshufd(.xmm0, .xmm0, 0);
            try c.pushV128(.xmm0);
        },
        .v128_load32_splat => {
            try c.emitMemBoundsCheck(instr.imm.simd_memarg.memarg, 4);
            try c.asm_.load32(.rax, Mem.indexed(.rcx, .rax, .x1, 0));
            try c.asm_.movdFromGpr(.xmm0, .rax);
            try c.asm_.pshufd(.xmm0, .xmm0, 0);
            try c.pushV128(.xmm0);
        },
        .v128_load64_splat => {
            try c.emitMemBoundsCheck(instr.imm.simd_memarg.memarg, 8);
            try c.asm_.load64(.rax, Mem.indexed(.rcx, .rax, .x1, 0));
            try c.asm_.movqFromGpr(.xmm0, .rax);
            try c.asm_.punpcklqdq(.xmm0, .xmm0);
            try c.pushV128(.xmm0);
        },
        .v128_load8x8_s, .v128_load8x8_u, .v128_load16x4_s, .v128_load16x4_u, .v128_load32x2_s, .v128_load32x2_u => {
            try c.emitMemBoundsCheck(instr.imm.simd_memarg.memarg, 8);
            try c.asm_.load64(.rax, Mem.indexed(.rcx, .rax, .x1, 0));
            try c.asm_.movqFromGpr(.xmm0, .rax);
            switch (op) {
                .v128_load8x8_s => try c.asm_.pmovsxbw(.xmm0, .xmm0),
                .v128_load8x8_u => try c.asm_.pmovzxbw(.xmm0, .xmm0),
                .v128_load16x4_s => try c.asm_.pmovsxwd(.xmm0, .xmm0),
                .v128_load16x4_u => try c.asm_.pmovzxwd(.xmm0, .xmm0),
                .v128_load32x2_s => try c.asm_.pmovsxdq(.xmm0, .xmm0),
                .v128_load32x2_u => try c.asm_.pmovzxdq(.xmm0, .xmm0),
                else => unreachable,
            }
            try c.pushV128(.xmm0);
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
            try c.popV128(.xmm0);
            try c.emitMemBoundsCheck(sml.memarg, width);
            const m = Mem.indexed(.rcx, .rax, .x1, 0);
            switch (op) {
                .v128_load8_lane => {
                    try c.asm_.load8ZeroExt(.rax, m);
                    try c.asm_.pinsrb(.xmm0, .rax, sml.lane);
                },
                .v128_load16_lane => {
                    try c.asm_.load16ZeroExt(.rax, m);
                    try c.asm_.pinsrw(.xmm0, .rax, sml.lane);
                },
                .v128_load32_lane => {
                    try c.asm_.load32(.rax, m);
                    try c.asm_.pinsrd(.xmm0, .rax, sml.lane);
                },
                .v128_load64_lane => {
                    try c.asm_.load64(.rax, m);
                    try c.asm_.pinsrq(.xmm0, .rax, sml.lane);
                },
                else => unreachable,
            }
            try c.pushV128(.xmm0);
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
            try c.popV128(.xmm0);
            try c.emitMemBoundsCheck(sml.memarg, width);
            const m = Mem.indexed(.rcx, .rax, .x1, 0);
            switch (op) {
                .v128_store8_lane => {
                    try c.asm_.pextrb(.r9, .xmm0, sml.lane);
                    try c.asm_.store8(m, .r9);
                },
                .v128_store16_lane => {
                    try c.asm_.pextrw(.r9, .xmm0, sml.lane);
                    try c.asm_.store16(m, .r9);
                },
                .v128_store32_lane => {
                    try c.asm_.pextrd(.r9, .xmm0, sml.lane);
                    try c.asm_.store32(m, .r9);
                },
                .v128_store64_lane => {
                    try c.asm_.pextrq(.r9, .xmm0, sml.lane);
                    try c.asm_.store64(m, .r9);
                },
                else => unreachable,
            }
        },

        // ---- Splats, extract/replace lane, swizzle, shuffle ---------------
        .i8x16_splat => {
            try c.pop64(.rax);
            try c.asm_.movdFromGpr(.xmm0, .rax);
            try c.asm_.pxor(.xmm1, .xmm1);
            try c.asm_.pshufb(.xmm0, .xmm1);
            try c.pushV128(.xmm0);
        },
        .i16x8_splat => {
            try c.pop64(.rax);
            try c.asm_.movdFromGpr(.xmm0, .rax);
            try c.asm_.pshuflw(.xmm0, .xmm0, 0);
            try c.asm_.pshufd(.xmm0, .xmm0, 0);
            try c.pushV128(.xmm0);
        },
        .i32x4_splat, .f32x4_splat => {
            try c.pop64(.rax);
            try c.asm_.movdFromGpr(.xmm0, .rax);
            try c.asm_.pshufd(.xmm0, .xmm0, 0);
            try c.pushV128(.xmm0);
        },
        .i64x2_splat, .f64x2_splat => {
            try c.pop64(.rax);
            try c.asm_.movqFromGpr(.xmm0, .rax);
            try c.asm_.punpcklqdq(.xmm0, .xmm0);
            try c.pushV128(.xmm0);
        },
        .i8x16_extract_lane_s => {
            try c.popV128(.xmm0);
            try c.asm_.pextrb(.rax, .xmm0, instr.imm.simd_lane.lane);
            try c.asm_.movsxByteTo64(.rax, .rax);
            try c.asm_.movReg32(.rax, .rax);
            try c.push64(.rax);
        },
        .i8x16_extract_lane_u => {
            try c.popV128(.xmm0);
            try c.asm_.pextrb(.rax, .xmm0, instr.imm.simd_lane.lane);
            try c.push64(.rax);
        },
        .i16x8_extract_lane_s => {
            try c.popV128(.xmm0);
            try c.asm_.pextrw(.rax, .xmm0, instr.imm.simd_lane.lane);
            try c.asm_.movsxWordTo64(.rax, .rax);
            try c.asm_.movReg32(.rax, .rax);
            try c.push64(.rax);
        },
        .i16x8_extract_lane_u => {
            try c.popV128(.xmm0);
            try c.asm_.pextrw(.rax, .xmm0, instr.imm.simd_lane.lane);
            try c.push64(.rax);
        },
        .i32x4_extract_lane, .f32x4_extract_lane => {
            try c.popV128(.xmm0);
            try c.asm_.pextrd(.rax, .xmm0, instr.imm.simd_lane.lane);
            try c.push64(.rax);
        },
        .i64x2_extract_lane, .f64x2_extract_lane => {
            try c.popV128(.xmm0);
            try c.asm_.pextrq(.rax, .xmm0, instr.imm.simd_lane.lane);
            try c.push64(.rax);
        },
        .i8x16_replace_lane => {
            try c.pop64(.rax);
            try c.popV128(.xmm0);
            try c.asm_.pinsrb(.xmm0, .rax, instr.imm.simd_lane.lane);
            try c.pushV128(.xmm0);
        },
        .i16x8_replace_lane => {
            try c.pop64(.rax);
            try c.popV128(.xmm0);
            try c.asm_.pinsrw(.xmm0, .rax, instr.imm.simd_lane.lane);
            try c.pushV128(.xmm0);
        },
        .i32x4_replace_lane, .f32x4_replace_lane => {
            try c.pop64(.rax);
            try c.popV128(.xmm0);
            try c.asm_.pinsrd(.xmm0, .rax, instr.imm.simd_lane.lane);
            try c.pushV128(.xmm0);
        },
        .i64x2_replace_lane, .f64x2_replace_lane => {
            try c.pop64(.rax);
            try c.popV128(.xmm0);
            try c.asm_.pinsrq(.xmm0, .rax, instr.imm.simd_lane.lane);
            try c.pushV128(.xmm0);
        },
        .i8x16_swizzle => {
            try c.popV128(.xmm1); // indices
            try c.popV128(.xmm0); // values
            // Wasm zeroes any index >= 16; x86 PSHUFB zeroes index >= 128 and wraps 16..127.
            // Saturating unsigned add of 0x70 turns 16..255 into 0x80..0xFF while preserving
            // low 4 bits of 0..15 unchanged (0x70..0x7F)!
            try emitSplatByteImm(c, .xmm2, 0x70);
            try c.asm_.paddusb(.xmm1, .xmm2);
            try c.asm_.pshufb(.xmm0, .xmm1);
            try c.pushV128(.xmm0);
        },
        .i8x16_shuffle => {
            const lanes = instr.imm.simd_shuffle.lanes;
            var mask_a: [16]u8 = undefined;
            var mask_b: [16]u8 = undefined;
            for (lanes, 0..) |l, i| {
                if (l < 16) {
                    mask_a[i] = l;
                    mask_b[i] = 0x80;
                } else {
                    mask_a[i] = 0x80;
                    mask_b[i] = l - 16;
                }
            }
            try c.popV128(.xmm1); // b
            try c.popV128(.xmm0); // a
            try emitLoadV128Imm(c, .xmm2, @bitCast(mask_a));
            try emitLoadV128Imm(c, .xmm3, @bitCast(mask_b));
            try c.asm_.pshufb(.xmm0, .xmm2);
            try c.asm_.pshufb(.xmm1, .xmm3);
            try c.asm_.por(.xmm0, .xmm1);
            try c.pushV128(.xmm0);
        },

        // ---- Bitwise & predicates -----------------------------------------
        .v128_not => {
            try c.popV128(.xmm0);
            try emitNot(c, .xmm0, .xmm1);
            try c.pushV128(.xmm0);
        },
        .v128_and => {
            try c.popV128(.xmm1);
            try c.popV128(.xmm0);
            try c.asm_.pand(.xmm0, .xmm1);
            try c.pushV128(.xmm0);
        },
        .v128_andnot => {
            try c.popV128(.xmm1); // b
            try c.popV128(.xmm0); // a
            try c.asm_.pandn(.xmm1, .xmm0); // (~b) & a
            try c.pushV128(.xmm1);
        },
        .v128_or => {
            try c.popV128(.xmm1);
            try c.popV128(.xmm0);
            try c.asm_.por(.xmm0, .xmm1);
            try c.pushV128(.xmm0);
        },
        .v128_xor => {
            try c.popV128(.xmm1);
            try c.popV128(.xmm0);
            try c.asm_.pxor(.xmm0, .xmm1);
            try c.pushV128(.xmm0);
        },
        .v128_bitselect => {
            try c.popV128(.xmm2); // c (mask)
            try c.popV128(.xmm1); // v2 (false)
            try c.popV128(.xmm0); // v1 (true)
            try c.asm_.pand(.xmm0, .xmm2); // v1 & c
            try c.asm_.pandn(.xmm2, .xmm1); // (~c) & v2
            try c.asm_.por(.xmm0, .xmm2);
            try c.pushV128(.xmm0);
        },
        .v128_any_true => {
            try c.popV128(.xmm0);
            try c.asm_.ptest(.xmm0, .xmm0);
            try c.asm_.setcc(.ne, .rax);
            try c.asm_.movzxByteTo32(.rax, .rax);
            try c.push64(.rax);
        },
        .i8x16_all_true, .i16x8_all_true, .i32x4_all_true, .i64x2_all_true => {
            try c.popV128(.xmm0);
            try c.asm_.pxor(.xmm1, .xmm1);
            switch (op) {
                .i8x16_all_true => try c.asm_.pcmpeqb(.xmm0, .xmm1),
                .i16x8_all_true => try c.asm_.pcmpeqw(.xmm0, .xmm1),
                .i32x4_all_true => try c.asm_.pcmpeqd(.xmm0, .xmm1),
                .i64x2_all_true => try c.asm_.pcmpeqq(.xmm0, .xmm1),
                else => unreachable,
            }
            try c.asm_.ptest(.xmm0, .xmm0);
            try c.asm_.setcc(.e, .rax);
            try c.asm_.movzxByteTo32(.rax, .rax);
            try c.push64(.rax);
        },
        .i8x16_bitmask => {
            try c.popV128(.xmm0);
            try c.asm_.pmovmskb(.rax, .xmm0);
            try c.push64(.rax);
        },
        .i16x8_bitmask => {
            try c.popV128(.xmm0);
            try c.asm_.packsswb(.xmm0, .xmm0);
            try c.asm_.pmovmskb(.rax, .xmm0);
            try c.asm_.aluImm32(.and_, .rax, 0xff);
            try c.push64(.rax);
        },
        .i32x4_bitmask => {
            try c.popV128(.xmm0);
            try c.asm_.movmskps(.rax, .xmm0);
            try c.push64(.rax);
        },
        .i64x2_bitmask => {
            try c.popV128(.xmm0);
            try c.asm_.movmskpd(.rax, .xmm0);
            try c.push64(.rax);
        },

        // ---- Integer binary ALU, saturation, min/max, avg, dot ------------
        .i8x16_add, .i16x8_add, .i32x4_add, .i64x2_add,
        .i8x16_sub, .i16x8_sub, .i32x4_sub, .i64x2_sub,
        .i8x16_add_sat_s, .i16x8_add_sat_s, .i8x16_add_sat_u, .i16x8_add_sat_u,
        .i8x16_sub_sat_s, .i16x8_sub_sat_s, .i8x16_sub_sat_u, .i16x8_sub_sat_u,
        .i16x8_mul, .i32x4_mul, .i32x4_dot_i16x8_s,
        .i8x16_min_s, .i8x16_min_u, .i16x8_min_s, .i16x8_min_u, .i32x4_min_s, .i32x4_min_u,
        .i8x16_max_s, .i8x16_max_u, .i16x8_max_s, .i16x8_max_u, .i32x4_max_s, .i32x4_max_u,
        .i8x16_avgr_u, .i16x8_avgr_u,
        .i8x16_narrow_i16x8_s, .i8x16_narrow_i16x8_u, .i16x8_narrow_i32x4_s, .i16x8_narrow_i32x4_u,
        => {
            try c.popV128(.xmm1);
            try c.popV128(.xmm0);
            switch (op) {
                .i8x16_add => try c.asm_.paddb(.xmm0, .xmm1),
                .i16x8_add => try c.asm_.paddw(.xmm0, .xmm1),
                .i32x4_add => try c.asm_.paddd(.xmm0, .xmm1),
                .i64x2_add => try c.asm_.paddq(.xmm0, .xmm1),
                .i8x16_sub => try c.asm_.psubb(.xmm0, .xmm1),
                .i16x8_sub => try c.asm_.psubw(.xmm0, .xmm1),
                .i32x4_sub => try c.asm_.psubd(.xmm0, .xmm1),
                .i64x2_sub => try c.asm_.psubq(.xmm0, .xmm1),
                .i8x16_add_sat_s => try c.asm_.paddsb(.xmm0, .xmm1),
                .i16x8_add_sat_s => try c.asm_.paddsw(.xmm0, .xmm1),
                .i8x16_add_sat_u => try c.asm_.paddusb(.xmm0, .xmm1),
                .i16x8_add_sat_u => try c.asm_.paddusw(.xmm0, .xmm1),
                .i8x16_sub_sat_s => try c.asm_.psubsb(.xmm0, .xmm1),
                .i16x8_sub_sat_s => try c.asm_.psubsw(.xmm0, .xmm1),
                .i8x16_sub_sat_u => try c.asm_.psubusb(.xmm0, .xmm1),
                .i16x8_sub_sat_u => try c.asm_.psubusw(.xmm0, .xmm1),
                .i16x8_mul => try c.asm_.pmullw(.xmm0, .xmm1),
                .i32x4_mul => try c.asm_.pmulld(.xmm0, .xmm1),
                .i32x4_dot_i16x8_s => try c.asm_.pmaddwd(.xmm0, .xmm1),
                .i8x16_min_s => try c.asm_.pminsb(.xmm0, .xmm1),
                .i8x16_min_u => try c.asm_.pminub(.xmm0, .xmm1),
                .i16x8_min_s => try c.asm_.pminsw(.xmm0, .xmm1),
                .i16x8_min_u => try c.asm_.pminuw(.xmm0, .xmm1),
                .i32x4_min_s => try c.asm_.pminsd(.xmm0, .xmm1),
                .i32x4_min_u => try c.asm_.pminud(.xmm0, .xmm1),
                .i8x16_max_s => try c.asm_.pmaxsb(.xmm0, .xmm1),
                .i8x16_max_u => try c.asm_.pmaxub(.xmm0, .xmm1),
                .i16x8_max_s => try c.asm_.pmaxsw(.xmm0, .xmm1),
                .i16x8_max_u => try c.asm_.pmaxuw(.xmm0, .xmm1),
                .i32x4_max_s => try c.asm_.pmaxsd(.xmm0, .xmm1),
                .i32x4_max_u => try c.asm_.pmaxud(.xmm0, .xmm1),
                .i8x16_avgr_u => try c.asm_.pavgb(.xmm0, .xmm1),
                .i16x8_avgr_u => try c.asm_.pavgw(.xmm0, .xmm1),
                .i8x16_narrow_i16x8_s => try c.asm_.packsswb(.xmm0, .xmm1),
                .i8x16_narrow_i16x8_u => try c.asm_.packuswb(.xmm0, .xmm1),
                .i16x8_narrow_i32x4_s => try c.asm_.packssdw(.xmm0, .xmm1),
                .i16x8_narrow_i32x4_u => try c.asm_.packusdw(.xmm0, .xmm1),
                else => unreachable,
            }
            try c.pushV128(.xmm0);
        },
        .i64x2_mul => {
            // 64x64->64 lane multiply via 3x PMULUDQ:
            // lo = a_lo * b_lo; cross = ((a_hi * b_lo) + (a_lo * b_hi)) << 32; res = lo + cross
            try c.popV128(.xmm1); // b
            try c.popV128(.xmm0); // a
            try c.asm_.movdqa(.xmm2, .xmm0);
            try c.asm_.psrlqImm(.xmm2, 32); // a_hi
            try c.asm_.pmuludq(.xmm2, .xmm1); // a_hi * b_lo
            try c.asm_.movdqa(.xmm3, .xmm1);
            try c.asm_.psrlqImm(.xmm3, 32); // b_hi
            try c.asm_.pmuludq(.xmm3, .xmm0); // a_lo * b_hi
            try c.asm_.paddq(.xmm2, .xmm3);
            try c.asm_.psllqImm(.xmm2, 32);
            try c.asm_.pmuludq(.xmm0, .xmm1); // a_lo * b_lo
            try c.asm_.paddq(.xmm0, .xmm2);
            try c.pushV128(.xmm0);
        },

        // ---- Integer unary: abs, neg, extend low/high ---------------------
        .i8x16_abs, .i16x8_abs, .i32x4_abs => {
            try c.popV128(.xmm0);
            switch (op) {
                .i8x16_abs => try c.asm_.pabsb(.xmm0, .xmm0),
                .i16x8_abs => try c.asm_.pabsw(.xmm0, .xmm0),
                .i32x4_abs => try c.asm_.pabsd(.xmm0, .xmm0),
                else => unreachable,
            }
            try c.pushV128(.xmm0);
        },
        .i64x2_abs => {
            // mask = (x <s 0) ? -1 : 0; (x ^ mask) - mask
            try c.popV128(.xmm0);
            try c.asm_.pxor(.xmm1, .xmm1);
            try c.asm_.pcmpgtq(.xmm1, .xmm0); // 0 > x <=> x < 0
            try c.asm_.pxor(.xmm0, .xmm1);
            try c.asm_.psubq(.xmm0, .xmm1);
            try c.pushV128(.xmm0);
        },
        .i8x16_neg, .i16x8_neg, .i32x4_neg, .i64x2_neg => {
            try c.popV128(.xmm1);
            try c.asm_.pxor(.xmm0, .xmm0);
            switch (op) {
                .i8x16_neg => try c.asm_.psubb(.xmm0, .xmm1),
                .i16x8_neg => try c.asm_.psubw(.xmm0, .xmm1),
                .i32x4_neg => try c.asm_.psubd(.xmm0, .xmm1),
                .i64x2_neg => try c.asm_.psubq(.xmm0, .xmm1),
                else => unreachable,
            }
            try c.pushV128(.xmm0);
        },
        .i16x8_extend_low_i8x16_s => {
            try c.popV128(.xmm0);
            try c.asm_.pmovsxbw(.xmm0, .xmm0);
            try c.pushV128(.xmm0);
        },
        .i16x8_extend_low_i8x16_u => {
            try c.popV128(.xmm0);
            try c.asm_.pmovzxbw(.xmm0, .xmm0);
            try c.pushV128(.xmm0);
        },
        .i16x8_extend_high_i8x16_s => {
            try c.popV128(.xmm0);
            try c.asm_.psrldqImm(.xmm0, 8);
            try c.asm_.pmovsxbw(.xmm0, .xmm0);
            try c.pushV128(.xmm0);
        },
        .i16x8_extend_high_i8x16_u => {
            try c.popV128(.xmm0);
            try c.asm_.psrldqImm(.xmm0, 8);
            try c.asm_.pmovzxbw(.xmm0, .xmm0);
            try c.pushV128(.xmm0);
        },
        .i32x4_extend_low_i16x8_s => {
            try c.popV128(.xmm0);
            try c.asm_.pmovsxwd(.xmm0, .xmm0);
            try c.pushV128(.xmm0);
        },
        .i32x4_extend_low_i16x8_u => {
            try c.popV128(.xmm0);
            try c.asm_.pmovzxwd(.xmm0, .xmm0);
            try c.pushV128(.xmm0);
        },
        .i32x4_extend_high_i16x8_s => {
            try c.popV128(.xmm0);
            try c.asm_.psrldqImm(.xmm0, 8);
            try c.asm_.pmovsxwd(.xmm0, .xmm0);
            try c.pushV128(.xmm0);
        },
        .i32x4_extend_high_i16x8_u => {
            try c.popV128(.xmm0);
            try c.asm_.psrldqImm(.xmm0, 8);
            try c.asm_.pmovzxwd(.xmm0, .xmm0);
            try c.pushV128(.xmm0);
        },
        .i64x2_extend_low_i32x4_s => {
            try c.popV128(.xmm0);
            try c.asm_.pmovsxdq(.xmm0, .xmm0);
            try c.pushV128(.xmm0);
        },
        .i64x2_extend_low_i32x4_u => {
            try c.popV128(.xmm0);
            try c.asm_.pmovzxdq(.xmm0, .xmm0);
            try c.pushV128(.xmm0);
        },
        .i64x2_extend_high_i32x4_s => {
            try c.popV128(.xmm0);
            try c.asm_.psrldqImm(.xmm0, 8);
            try c.asm_.pmovsxdq(.xmm0, .xmm0);
            try c.pushV128(.xmm0);
        },
        .i64x2_extend_high_i32x4_u => {
            try c.popV128(.xmm0);
            try c.asm_.psrldqImm(.xmm0, 8);
            try c.asm_.pmovzxdq(.xmm0, .xmm0);
            try c.pushV128(.xmm0);
        },

        // ---- Integer comparisons ------------------------------------------
        .i8x16_eq, .i16x8_eq, .i32x4_eq, .i64x2_eq => {
            try c.popV128(.xmm1);
            try c.popV128(.xmm0);
            switch (op) {
                .i8x16_eq => try c.asm_.pcmpeqb(.xmm0, .xmm1),
                .i16x8_eq => try c.asm_.pcmpeqw(.xmm0, .xmm1),
                .i32x4_eq => try c.asm_.pcmpeqd(.xmm0, .xmm1),
                .i64x2_eq => try c.asm_.pcmpeqq(.xmm0, .xmm1),
                else => unreachable,
            }
            try c.pushV128(.xmm0);
        },
        .i8x16_ne, .i16x8_ne, .i32x4_ne, .i64x2_ne => {
            try c.popV128(.xmm1);
            try c.popV128(.xmm0);
            switch (op) {
                .i8x16_ne => try c.asm_.pcmpeqb(.xmm0, .xmm1),
                .i16x8_ne => try c.asm_.pcmpeqw(.xmm0, .xmm1),
                .i32x4_ne => try c.asm_.pcmpeqd(.xmm0, .xmm1),
                .i64x2_ne => try c.asm_.pcmpeqq(.xmm0, .xmm1),
                else => unreachable,
            }
            try emitNot(c, .xmm0, .xmm2);
            try c.pushV128(.xmm0);
        },
        .i8x16_gt_s, .i16x8_gt_s, .i32x4_gt_s, .i64x2_gt_s => {
            try c.popV128(.xmm1);
            try c.popV128(.xmm0);
            switch (op) {
                .i8x16_gt_s => try c.asm_.pcmpgtb(.xmm0, .xmm1),
                .i16x8_gt_s => try c.asm_.pcmpgtw(.xmm0, .xmm1),
                .i32x4_gt_s => try c.asm_.pcmpgtd(.xmm0, .xmm1),
                .i64x2_gt_s => try c.asm_.pcmpgtq(.xmm0, .xmm1),
                else => unreachable,
            }
            try c.pushV128(.xmm0);
        },
        .i8x16_lt_s, .i16x8_lt_s, .i32x4_lt_s, .i64x2_lt_s => {
            try c.popV128(.xmm1); // b
            try c.popV128(.xmm0); // a
            switch (op) {
                .i8x16_lt_s => try c.asm_.pcmpgtb(.xmm1, .xmm0),
                .i16x8_lt_s => try c.asm_.pcmpgtw(.xmm1, .xmm0),
                .i32x4_lt_s => try c.asm_.pcmpgtd(.xmm1, .xmm0),
                .i64x2_lt_s => try c.asm_.pcmpgtq(.xmm1, .xmm0),
                else => unreachable,
            }
            try c.pushV128(.xmm1);
        },
        .i8x16_le_s, .i16x8_le_s, .i32x4_le_s, .i64x2_le_s => {
            try c.popV128(.xmm1);
            try c.popV128(.xmm0);
            switch (op) {
                .i8x16_le_s => try c.asm_.pcmpgtb(.xmm0, .xmm1),
                .i16x8_le_s => try c.asm_.pcmpgtw(.xmm0, .xmm1),
                .i32x4_le_s => try c.asm_.pcmpgtd(.xmm0, .xmm1),
                .i64x2_le_s => try c.asm_.pcmpgtq(.xmm0, .xmm1),
                else => unreachable,
            }
            try emitNot(c, .xmm0, .xmm2);
            try c.pushV128(.xmm0);
        },
        .i8x16_ge_s, .i16x8_ge_s, .i32x4_ge_s, .i64x2_ge_s => {
            try c.popV128(.xmm1);
            try c.popV128(.xmm0);
            switch (op) {
                .i8x16_ge_s => try c.asm_.pcmpgtb(.xmm1, .xmm0),
                .i16x8_ge_s => try c.asm_.pcmpgtw(.xmm1, .xmm0),
                .i32x4_ge_s => try c.asm_.pcmpgtd(.xmm1, .xmm0),
                .i64x2_ge_s => try c.asm_.pcmpgtq(.xmm1, .xmm0),
                else => unreachable,
            }
            try emitNot(c, .xmm1, .xmm2);
            try c.pushV128(.xmm1);
        },
        .i8x16_gt_u, .i8x16_lt_u, .i8x16_le_u, .i8x16_ge_u,
        .i16x8_gt_u, .i16x8_lt_u, .i16x8_le_u, .i16x8_ge_u,
        .i32x4_gt_u, .i32x4_lt_u, .i32x4_le_u, .i32x4_ge_u,
        => {
            try c.popV128(.xmm1); // b
            try c.popV128(.xmm0); // a
            switch (op) {
                .i8x16_gt_u, .i8x16_lt_u, .i8x16_le_u, .i8x16_ge_u => try emitSplatByteImm(c, .xmm2, 0x80),
                .i16x8_gt_u, .i16x8_lt_u, .i16x8_le_u, .i16x8_ge_u => try emitSplat32Imm(c, .xmm2, 0x8000_8000),
                .i32x4_gt_u, .i32x4_lt_u, .i32x4_le_u, .i32x4_ge_u => try emitSplat32Imm(c, .xmm2, 0x8000_0000),
                else => unreachable,
            }
            try c.asm_.pxor(.xmm0, .xmm2);
            try c.asm_.pxor(.xmm1, .xmm2);
            const swap = (op == .i8x16_lt_u or op == .i8x16_ge_u or op == .i16x8_lt_u or op == .i16x8_ge_u or op == .i32x4_lt_u or op == .i32x4_ge_u);
            const invert = (op == .i8x16_le_u or op == .i8x16_ge_u or op == .i16x8_le_u or op == .i16x8_ge_u or op == .i32x4_le_u or op == .i32x4_ge_u);
            const dst: Xmm = if (swap) .xmm1 else .xmm0;
            const rhs: Xmm = if (swap) .xmm0 else .xmm1;
            switch (op) {
                .i8x16_gt_u, .i8x16_lt_u, .i8x16_le_u, .i8x16_ge_u => try c.asm_.pcmpgtb(dst, rhs),
                .i16x8_gt_u, .i16x8_lt_u, .i16x8_le_u, .i16x8_ge_u => try c.asm_.pcmpgtw(dst, rhs),
                .i32x4_gt_u, .i32x4_lt_u, .i32x4_le_u, .i32x4_ge_u => try c.asm_.pcmpgtd(dst, rhs),
                else => unreachable,
            }
            if (invert) try emitNot(c, dst, .xmm2);
            try c.pushV128(dst);
        },

        // ---- Integer shifts -----------------------------------------------
        .i16x8_shl, .i16x8_shr_s, .i16x8_shr_u,
        .i32x4_shl, .i32x4_shr_s, .i32x4_shr_u,
        .i64x2_shl, .i64x2_shr_u,
        => {
            try c.pop64(.rax); // shift count (i32)
            try c.popV128(.xmm0);
            const mask: i32 = switch (op) {
                .i16x8_shl, .i16x8_shr_s, .i16x8_shr_u => 15,
                .i32x4_shl, .i32x4_shr_s, .i32x4_shr_u => 31,
                .i64x2_shl, .i64x2_shr_u => 63,
                else => unreachable,
            };
            try c.asm_.aluImm32(.and_, .rax, mask);
            try c.asm_.movdFromGpr(.xmm1, .rax);
            switch (op) {
                .i16x8_shl => try c.asm_.psllwReg(.xmm0, .xmm1),
                .i16x8_shr_s => try c.asm_.psrawReg(.xmm0, .xmm1),
                .i16x8_shr_u => try c.asm_.psrlwReg(.xmm0, .xmm1),
                .i32x4_shl => try c.asm_.pslldReg(.xmm0, .xmm1),
                .i32x4_shr_s => try c.asm_.psradReg(.xmm0, .xmm1),
                .i32x4_shr_u => try c.asm_.psrldReg(.xmm0, .xmm1),
                .i64x2_shl => try c.asm_.psllqReg(.xmm0, .xmm1),
                .i64x2_shr_u => try c.asm_.psrlqReg(.xmm0, .xmm1),
                else => unreachable,
            }
            try c.pushV128(.xmm0);
        },

        // ---- Floating-point f32x4 & f64x2 ---------------------------------
        .f32x4_abs => {
            try c.popV128(.xmm0);
            try emitSplat32Imm(c, .xmm1, 0x7fff_ffff);
            try c.asm_.pand(.xmm0, .xmm1);
            try c.pushV128(.xmm0);
        },
        .f32x4_neg => {
            try c.popV128(.xmm0);
            try emitSplat32Imm(c, .xmm1, 0x8000_0000);
            try c.asm_.pxor(.xmm0, .xmm1);
            try c.pushV128(.xmm0);
        },
        .f64x2_abs => {
            try c.popV128(.xmm0);
            try emitSplat64Imm(c, .xmm1, 0x7fff_ffff_ffff_ffff);
            try c.asm_.pand(.xmm0, .xmm1);
            try c.pushV128(.xmm0);
        },
        .f64x2_neg => {
            try c.popV128(.xmm0);
            try emitSplat64Imm(c, .xmm1, 0x8000_0000_0000_0000);
            try c.asm_.pxor(.xmm0, .xmm1);
            try c.pushV128(.xmm0);
        },
        .f32x4_sqrt => {
            try c.popV128(.xmm0);
            try c.asm_.sqrtps(.xmm0, .xmm0);
            try c.pushV128(.xmm0);
        },
        .f64x2_sqrt => {
            try c.popV128(.xmm0);
            try c.asm_.sqrtpd(.xmm0, .xmm0);
            try c.pushV128(.xmm0);
        },
        .f32x4_ceil => {
            try c.popV128(.xmm0);
            try c.asm_.roundps(.xmm0, .xmm0, .ceil);
            try c.pushV128(.xmm0);
        },
        .f32x4_floor => {
            try c.popV128(.xmm0);
            try c.asm_.roundps(.xmm0, .xmm0, .floor);
            try c.pushV128(.xmm0);
        },
        .f32x4_trunc => {
            try c.popV128(.xmm0);
            try c.asm_.roundps(.xmm0, .xmm0, .trunc);
            try c.pushV128(.xmm0);
        },
        .f32x4_nearest => {
            try c.popV128(.xmm0);
            try c.asm_.roundps(.xmm0, .xmm0, .nearest);
            try c.pushV128(.xmm0);
        },
        .f64x2_ceil => {
            try c.popV128(.xmm0);
            try c.asm_.roundpd(.xmm0, .xmm0, .ceil);
            try c.pushV128(.xmm0);
        },
        .f64x2_floor => {
            try c.popV128(.xmm0);
            try c.asm_.roundpd(.xmm0, .xmm0, .floor);
            try c.pushV128(.xmm0);
        },
        .f64x2_trunc => {
            try c.popV128(.xmm0);
            try c.asm_.roundpd(.xmm0, .xmm0, .trunc);
            try c.pushV128(.xmm0);
        },
        .f64x2_nearest => {
            try c.popV128(.xmm0);
            try c.asm_.roundpd(.xmm0, .xmm0, .nearest);
            try c.pushV128(.xmm0);
        },
        .f32x4_add, .f32x4_sub, .f32x4_mul, .f32x4_div,
        .f64x2_add, .f64x2_sub, .f64x2_mul, .f64x2_div,
        => {
            try c.popV128(.xmm1);
            try c.popV128(.xmm0);
            switch (op) {
                .f32x4_add => try c.asm_.addps(.xmm0, .xmm1),
                .f32x4_sub => try c.asm_.subps(.xmm0, .xmm1),
                .f32x4_mul => try c.asm_.mulps(.xmm0, .xmm1),
                .f32x4_div => try c.asm_.divps(.xmm0, .xmm1),
                .f64x2_add => try c.asm_.addpd(.xmm0, .xmm1),
                .f64x2_sub => try c.asm_.subpd(.xmm0, .xmm1),
                .f64x2_mul => try c.asm_.mulpd(.xmm0, .xmm1),
                .f64x2_div => try c.asm_.divpd(.xmm0, .xmm1),
                else => unreachable,
            }
            try c.pushV128(.xmm0);
        },
        .f32x4_pmin, .f32x4_pmax, .f64x2_pmin, .f64x2_pmax => {
            // Wasm pmin(a,b) = (b < a) ? b : a == x86 MINPS(b, a)!
            // Wasm pmax(a,b) = (a < b) ? b : a == x86 MAXPS(b, a)!
            try c.popV128(.xmm1); // b
            try c.popV128(.xmm0); // a
            switch (op) {
                .f32x4_pmin => try c.asm_.minps(.xmm1, .xmm0),
                .f32x4_pmax => try c.asm_.maxps(.xmm1, .xmm0),
                .f64x2_pmin => try c.asm_.minpd(.xmm1, .xmm0),
                .f64x2_pmax => try c.asm_.maxpd(.xmm1, .xmm0),
                else => unreachable,
            }
            try c.pushV128(.xmm1);
        },
        .f32x4_eq, .f32x4_ne, .f32x4_lt, .f32x4_le, .f32x4_gt, .f32x4_ge => {
            try c.popV128(.xmm1); // b
            try c.popV128(.xmm0); // a
            switch (op) {
                .f32x4_eq => try c.asm_.cmpps(.xmm0, .xmm1, 0), // EQ
                .f32x4_lt => try c.asm_.cmpps(.xmm0, .xmm1, 1), // LT
                .f32x4_le => try c.asm_.cmpps(.xmm0, .xmm1, 2), // LE
                .f32x4_ne => try c.asm_.cmpps(.xmm0, .xmm1, 4), // NEQ (true for NaN!)
                .f32x4_gt => {
                    try c.asm_.cmpps(.xmm1, .xmm0, 1); // b < a
                    try c.pushV128(.xmm1);
                    return;
                },
                .f32x4_ge => {
                    try c.asm_.cmpps(.xmm1, .xmm0, 2); // b <= a
                    try c.pushV128(.xmm1);
                    return;
                },
                else => unreachable,
            }
            try c.pushV128(.xmm0);
        },
        .f64x2_eq, .f64x2_ne, .f64x2_lt, .f64x2_le, .f64x2_gt, .f64x2_ge => {
            try c.popV128(.xmm1); // b
            try c.popV128(.xmm0); // a
            switch (op) {
                .f64x2_eq => try c.asm_.cmppd(.xmm0, .xmm1, 0),
                .f64x2_lt => try c.asm_.cmppd(.xmm0, .xmm1, 1),
                .f64x2_le => try c.asm_.cmppd(.xmm0, .xmm1, 2),
                .f64x2_ne => try c.asm_.cmppd(.xmm0, .xmm1, 4),
                .f64x2_gt => {
                    try c.asm_.cmppd(.xmm1, .xmm0, 1);
                    try c.pushV128(.xmm1);
                    return;
                },
                .f64x2_ge => {
                    try c.asm_.cmppd(.xmm1, .xmm0, 2);
                    try c.pushV128(.xmm1);
                    return;
                },
                else => unreachable,
            }
            try c.pushV128(.xmm0);
        },
        .f32x4_convert_i32x4_s => {
            try c.popV128(.xmm0);
            try c.asm_.cvtdq2ps(.xmm0, .xmm0);
            try c.pushV128(.xmm0);
        },
        .f64x2_convert_low_i32x4_s => {
            try c.popV128(.xmm0);
            try c.asm_.cvtdq2pd(.xmm0, .xmm0);
            try c.pushV128(.xmm0);
        },
        .f32x4_demote_f64x2_zero => {
            try c.popV128(.xmm0);
            try c.asm_.cvtpd2ps(.xmm0, .xmm0);
            try c.pushV128(.xmm0);
        },
        .f64x2_promote_low_f32x4 => {
            try c.popV128(.xmm0);
            try c.asm_.cvtps2pd(.xmm0, .xmm0);
            try c.pushV128(.xmm0);
        },

        // ---- Remaining fixed-width SIMD128 ops (#1186) -------------------

        // i8x16.popcnt via SSSE3 PSHUFB nibble lookup table.
        .i8x16_popcnt => {
            try c.popV128(.xmm0);
            // Low-nibble popcnt LUT: [0,1,1,2, 1,2,2,3, 1,2,2,3, 2,3,3,4]
            try emitLoadV128Imm(c, .xmm1, 0x0403_0302_0302_0201_0302_0201_0201_0100);
            try emitSplatByteImm(c, .xmm2, 0x0f);
            try c.asm_.movdqa(.xmm3, .xmm0);
            try c.asm_.pand(.xmm3, .xmm2); // low nibbles
            try c.asm_.psrlwImm(.xmm0, 4);
            try c.asm_.pand(.xmm0, .xmm2); // high nibbles
            try c.asm_.movdqa(.xmm4, .xmm1);
            try c.asm_.pshufb(.xmm4, .xmm3); // popcnt(lo)
            try c.asm_.pshufb(.xmm1, .xmm0); // popcnt(hi)
            try c.asm_.paddb(.xmm1, .xmm4);
            try c.pushV128(.xmm1);
        },

        // i8x16 shifts: split even/odd bytes into i16x8, shift, recombine.
        .i8x16_shl => {
            try c.pop64(.rax);
            try c.asm_.aluImm32(.and_, .rax, 7);
            try c.popV128(.xmm0);
            try c.asm_.movqFromGpr(.xmm3, .rax);
            // Even bytes (low byte of each i16)
            try c.asm_.movdqa(.xmm1, .xmm0);
            try c.asm_.psllwImm(.xmm1, 8);
            try c.asm_.psrlwImm(.xmm1, 8);
            try c.asm_.psllwReg(.xmm1, .xmm3);
            try c.asm_.psllwImm(.xmm1, 8);
            try c.asm_.psrlwImm(.xmm1, 8);
            // Odd bytes (high byte of each i16)
            try c.asm_.movdqa(.xmm2, .xmm0);
            try c.asm_.psrlwImm(.xmm2, 8);
            try c.asm_.psllwReg(.xmm2, .xmm3);
            try c.asm_.psllwImm(.xmm2, 8);
            try c.asm_.por(.xmm1, .xmm2);
            try c.pushV128(.xmm1);
        },
        .i8x16_shr_u => {
            try c.pop64(.rax);
            try c.asm_.aluImm32(.and_, .rax, 7);
            try c.popV128(.xmm0);
            try c.asm_.movqFromGpr(.xmm3, .rax);
            // Even bytes
            try c.asm_.movdqa(.xmm1, .xmm0);
            try c.asm_.psllwImm(.xmm1, 8);
            try c.asm_.psrlwImm(.xmm1, 8);
            try c.asm_.psrlwReg(.xmm1, .xmm3);
            // Odd bytes
            try c.asm_.movdqa(.xmm2, .xmm0);
            try c.asm_.psrlwImm(.xmm2, 8);
            try c.asm_.psrlwReg(.xmm2, .xmm3);
            try c.asm_.psllwImm(.xmm2, 8);
            try c.asm_.por(.xmm1, .xmm2);
            try c.pushV128(.xmm1);
        },
        .i8x16_shr_s => {
            try c.pop64(.rax);
            try c.asm_.aluImm32(.and_, .rax, 7);
            try c.popV128(.xmm0);
            try c.asm_.movqFromGpr(.xmm3, .rax);
            // Even bytes: sign-extend byte -> i16, arithmetic shift, mask low byte
            try c.asm_.movdqa(.xmm1, .xmm0);
            try c.asm_.psllwImm(.xmm1, 8);
            try c.asm_.psrawImm(.xmm1, 8);
            try c.asm_.psrawReg(.xmm1, .xmm3);
            try c.asm_.psllwImm(.xmm1, 8);
            try c.asm_.psrlwImm(.xmm1, 8);
            // Odd bytes: sign-extend high byte -> i16, arithmetic shift, place in high byte
            try c.asm_.movdqa(.xmm2, .xmm0);
            try c.asm_.psrawImm(.xmm2, 8);
            try c.asm_.psrawReg(.xmm2, .xmm3);
            try c.asm_.psllwImm(.xmm2, 8);
            try c.asm_.por(.xmm1, .xmm2);
            try c.pushV128(.xmm1);
        },

        // i64x2.shr_s: SSE2 lacks PSRAQ; use scalar 64-bit SAR on both lanes.
        .i64x2_shr_s => {
            try c.pop64(.rcx);
            try c.asm_.aluImm32(.and_, .rcx, 63);
            try c.popV128(.xmm0);
            try c.asm_.movqToGpr(.rax, .xmm0);
            try c.asm_.pextrq(.rdx, .xmm0, 1);
            try c.asm_.shiftCl64(.sar, .rax);
            try c.asm_.shiftCl64(.sar, .rdx);
            try c.asm_.movqFromGpr(.xmm0, .rax);
            try c.asm_.pinsrq(.xmm0, .rdx, 1);
            try c.pushV128(.xmm0);
        },

        // Pairwise extending integer adds
        .i16x8_extadd_pairwise_i8x16_u => {
            try c.popV128(.xmm0);
            try emitSplatByteImm(c, .xmm1, 1);
            try c.asm_.pmaddubsw(.xmm0, .xmm1);
            try c.pushV128(.xmm0);
        },
        .i16x8_extadd_pairwise_i8x16_s => {
            try c.popV128(.xmm0);
            try emitSplatByteImm(c, .xmm1, 1);
            try c.asm_.pmaddubsw(.xmm1, .xmm0);
            try c.pushV128(.xmm1);
        },
        .i32x4_extadd_pairwise_i16x8_s => {
            try c.popV128(.xmm0);
            try emitSplat32Imm(c, .xmm1, 0x0001_0001);
            try c.asm_.pmaddwd(.xmm0, .xmm1);
            try c.pushV128(.xmm0);
        },
        .i32x4_extadd_pairwise_i16x8_u => {
            // Bias unsigned i16 by 0x8000 -> signed i16, pmaddwd by 1, add 65536.
            try c.popV128(.xmm0);
            try emitSplat32Imm(c, .xmm1, 0x8000_8000);
            try c.asm_.pxor(.xmm0, .xmm1);
            try emitSplat32Imm(c, .xmm1, 0x0001_0001);
            try c.asm_.pmaddwd(.xmm0, .xmm1);
            try emitSplat32Imm(c, .xmm1, 0x0001_0000);
            try c.asm_.paddd(.xmm0, .xmm1);
            try c.pushV128(.xmm0);
        },

        // i16x8.q15mulr_sat_s: pmulhrsw produces 0x8000 iff both lanes are -32768;
        // XORing 0x8000 with 0xFFFF saturates it to 0x7FFF.
        .i16x8_q15mulr_sat_s => {
            try c.popV128(.xmm1);
            try c.popV128(.xmm0);
            try c.asm_.pmulhrsw(.xmm0, .xmm1);
            try emitSplat32Imm(c, .xmm2, 0x8000_8000);
            try c.asm_.pcmpeqw(.xmm2, .xmm0);
            try c.asm_.pxor(.xmm0, .xmm2);
            try c.pushV128(.xmm0);
        },

        // Extending integer multiplies (12 variants)
        .i16x8_extmul_low_i8x16_s,
        .i16x8_extmul_high_i8x16_s,
        .i16x8_extmul_low_i8x16_u,
        .i16x8_extmul_high_i8x16_u,
        => {
            try c.popV128(.xmm1);
            try c.popV128(.xmm0);
            if (op == .i16x8_extmul_high_i8x16_s or op == .i16x8_extmul_high_i8x16_u) {
                try c.asm_.psrldqImm(.xmm0, 8);
                try c.asm_.psrldqImm(.xmm1, 8);
            }
            if (op == .i16x8_extmul_low_i8x16_s or op == .i16x8_extmul_high_i8x16_s) {
                try c.asm_.pmovsxbw(.xmm0, .xmm0);
                try c.asm_.pmovsxbw(.xmm1, .xmm1);
            } else {
                try c.asm_.pmovzxbw(.xmm0, .xmm0);
                try c.asm_.pmovzxbw(.xmm1, .xmm1);
            }
            try c.asm_.pmullw(.xmm0, .xmm1);
            try c.pushV128(.xmm0);
        },
        .i32x4_extmul_low_i16x8_s,
        .i32x4_extmul_high_i16x8_s,
        .i32x4_extmul_low_i16x8_u,
        .i32x4_extmul_high_i16x8_u,
        => {
            try c.popV128(.xmm1);
            try c.popV128(.xmm0);
            if (op == .i32x4_extmul_high_i16x8_s or op == .i32x4_extmul_high_i16x8_u) {
                try c.asm_.psrldqImm(.xmm0, 8);
                try c.asm_.psrldqImm(.xmm1, 8);
            }
            if (op == .i32x4_extmul_low_i16x8_s or op == .i32x4_extmul_high_i16x8_s) {
                try c.asm_.pmovsxwd(.xmm0, .xmm0);
                try c.asm_.pmovsxwd(.xmm1, .xmm1);
            } else {
                try c.asm_.pmovzxwd(.xmm0, .xmm0);
                try c.asm_.pmovzxwd(.xmm1, .xmm1);
            }
            try c.asm_.pmulld(.xmm0, .xmm1);
            try c.pushV128(.xmm0);
        },
        .i64x2_extmul_low_i32x4_s,
        .i64x2_extmul_high_i32x4_s,
        .i64x2_extmul_low_i32x4_u,
        .i64x2_extmul_high_i32x4_u,
        => {
            try c.popV128(.xmm1);
            try c.popV128(.xmm0);
            if (op == .i64x2_extmul_high_i32x4_s or op == .i64x2_extmul_high_i32x4_u) {
                try c.asm_.psrldqImm(.xmm0, 8);
                try c.asm_.psrldqImm(.xmm1, 8);
            }
            // Spread low two 32-bit lanes into even dword positions [0, 0, 1, 1] (0x50).
            try c.asm_.pshufd(.xmm0, .xmm0, 0x50);
            try c.asm_.pshufd(.xmm1, .xmm1, 0x50);
            if (op == .i64x2_extmul_low_i32x4_s or op == .i64x2_extmul_high_i32x4_s) {
                try c.asm_.pmuldq(.xmm0, .xmm1);
            } else {
                try c.asm_.pmuludq(.xmm0, .xmm1);
            }
            try c.pushV128(.xmm0);
        },

        // IEEE-754 Wasm f32x4.min/max & f64x2.min/max (exact -0/+0 and NaN propagation)
        .f32x4_min, .f32x4_max => {
            try c.popV128(.xmm1); // b
            try c.popV128(.xmm0); // a
            try c.asm_.movdqa(.xmm4, .xmm0);
            try c.asm_.cmpps(.xmm4, .xmm1, 3); // UNORD mask: all-1s if either is NaN
            try c.asm_.movdqa(.xmm2, .xmm0);
            try c.asm_.movdqa(.xmm3, .xmm1);
            if (op == .f32x4_min) {
                try c.asm_.minps(.xmm2, .xmm1);
                try c.asm_.minps(.xmm3, .xmm0);
                try c.asm_.por(.xmm2, .xmm3); // min(-0,+0) = -0
            } else {
                try c.asm_.maxps(.xmm2, .xmm1);
                try c.asm_.maxps(.xmm3, .xmm0);
                try c.asm_.pand(.xmm2, .xmm3); // max(-0,+0) = +0
            }
            try emitSplat32Imm(c, .xmm5, 0x7fc0_0000); // canonical f32 qNaN
            try c.asm_.pand(.xmm5, .xmm4);
            try c.asm_.pandn(.xmm4, .xmm2);
            try c.asm_.por(.xmm4, .xmm5);
            try c.pushV128(.xmm4);
        },
        .f64x2_min, .f64x2_max => {
            try c.popV128(.xmm1); // b
            try c.popV128(.xmm0); // a
            try c.asm_.movdqa(.xmm4, .xmm0);
            try c.asm_.cmppd(.xmm4, .xmm1, 3); // UNORD mask
            try c.asm_.movdqa(.xmm2, .xmm0);
            try c.asm_.movdqa(.xmm3, .xmm1);
            if (op == .f64x2_min) {
                try c.asm_.minpd(.xmm2, .xmm1);
                try c.asm_.minpd(.xmm3, .xmm0);
                try c.asm_.por(.xmm2, .xmm3);
            } else {
                try c.asm_.maxpd(.xmm2, .xmm1);
                try c.asm_.maxpd(.xmm3, .xmm0);
                try c.asm_.pand(.xmm2, .xmm3);
            }
            try emitSplat64Imm(c, .xmm5, 0x7ff8_0000_0000_0000); // canonical f64 qNaN
            try c.asm_.pand(.xmm5, .xmm4);
            try c.asm_.pandn(.xmm4, .xmm2);
            try c.asm_.por(.xmm4, .xmm5);
            try c.pushV128(.xmm4);
        },

        // Saturating float -> int & unsigned int -> float conversions
        .i32x4_trunc_sat_f32x4_s, .i32x4_relaxed_trunc_f32x4_s => {
            try c.popV128(.xmm0);
            try c.asm_.movdqa(.xmm1, .xmm0);
            try c.asm_.cmpps(.xmm1, .xmm1, 0); // EQ: all-1s iff not NaN
            try c.asm_.pand(.xmm0, .xmm1); // NaN -> +0.0
            try emitSplat32Imm(c, .xmm2, 0x4f00_0000); // 2147483648.0f (2^31)
            try c.asm_.movdqa(.xmm3, .xmm0);
            try c.asm_.cmpps(.xmm3, .xmm2, 5); // NLT: all-1s iff x >= 2^31
            try c.asm_.cvttps2dq(.xmm0, .xmm0);
            try c.asm_.pxor(.xmm0, .xmm3); // 0x80000000 ^ 0xFFFFFFFF = INT32_MAX
            try c.pushV128(.xmm0);
        },
        .i32x4_trunc_sat_f32x4_u, .i32x4_relaxed_trunc_f32x4_u => {
            try c.popV128(.xmm0);
            try c.asm_.pxor(.xmm1, .xmm1);
            try c.asm_.maxps(.xmm0, .xmm1); // NaN & < 0 -> +0.0
            try emitSplat32Imm(c, .xmm1, 0x4f00_0000); // 2^31
            try emitSplat32Imm(c, .xmm2, 0x4f80_0000); // 2^32
            try c.asm_.movdqa(.xmm3, .xmm0);
            try c.asm_.cmpps(.xmm3, .xmm2, 5); // ovf: x >= 2^32
            try c.asm_.movdqa(.xmm4, .xmm0);
            try c.asm_.subps(.xmm4, .xmm1); // x - 2^31
            try c.asm_.movdqa(.xmm5, .xmm0);
            try c.asm_.cmpps(.xmm5, .xmm1, 5); // ge_2p31: x >= 2^31
            try c.asm_.cvttps2dq(.xmm0, .xmm0);
            try c.asm_.cvttps2dq(.xmm4, .xmm4);
            try emitSplat32Imm(c, .xmm1, 0x8000_0000);
            try c.asm_.pxor(.xmm4, .xmm1); // add 2^31 back
            try c.asm_.pand(.xmm4, .xmm5);
            try c.asm_.pandn(.xmm5, .xmm0);
            try c.asm_.por(.xmm4, .xmm5);
            try c.asm_.por(.xmm4, .xmm3); // saturate >= 2^32 to 0xFFFFFFFF
            try c.pushV128(.xmm4);
        },
        .i32x4_trunc_sat_f64x2_s_zero, .i32x4_relaxed_trunc_f64x2_s_zero => {
            try c.popV128(.xmm0);
            try c.asm_.movdqa(.xmm1, .xmm0);
            try c.asm_.cmppd(.xmm1, .xmm1, 0); // EQ: not NaN
            try c.asm_.pand(.xmm0, .xmm1); // NaN -> +0.0
            try emitSplat64Imm(c, .xmm2, 0x41df_ffff_ffc0_0000); // 2147483647.0
            try c.asm_.minpd(.xmm0, .xmm2);
            try emitSplat64Imm(c, .xmm2, 0xc1e0_0000_0000_0000); // -2147483648.0
            try c.asm_.maxpd(.xmm0, .xmm2);
            try c.asm_.cvttpd2dq(.xmm0, .xmm0); // automatically zeros upper 64 bits
            try c.pushV128(.xmm0);
        },
        .i32x4_trunc_sat_f64x2_u_zero, .i32x4_relaxed_trunc_f64x2_u_zero => {
            try c.popV128(.xmm0);
            try c.asm_.pxor(.xmm1, .xmm1);
            try c.asm_.maxpd(.xmm0, .xmm1); // NaN & < 0 -> +0.0
            try emitSplat64Imm(c, .xmm2, 0x41ef_ffff_ffe0_0000); // 4294967295.0
            try c.asm_.minpd(.xmm0, .xmm2);
            try c.asm_.roundpd(.xmm0, .xmm0, .trunc);
            try emitSplat64Imm(c, .xmm2, 0x41e0_0000_0000_0000); // 2147483648.0 (2^31)
            try c.asm_.subpd(.xmm0, .xmm2); // in [-2^31, 2^31 - 1]
            try c.asm_.cvttpd2dq(.xmm0, .xmm0); // upper 64 bits zeroed
            try emitLoadV128Imm(c, .xmm1, 0x0000_0000_0000_0000_8000_0000_8000_0000);
            try c.asm_.pxor(.xmm0, .xmm1); // unbias low two i32 lanes
            try c.pushV128(.xmm0);
        },
        .f32x4_convert_i32x4_u => {
            // Split u32 into exact 16-bit hi/lo halves so only one IEEE rounding occurs.
            try c.popV128(.xmm0);
            try c.asm_.movdqa(.xmm1, .xmm0);
            try c.asm_.psrldImm(.xmm1, 16);
            try emitSplat32Imm(c, .xmm2, 0x0000_ffff);
            try c.asm_.pand(.xmm0, .xmm2);
            try c.asm_.cvtdq2ps(.xmm0, .xmm0);
            try c.asm_.cvtdq2ps(.xmm1, .xmm1);
            try emitSplat32Imm(c, .xmm2, 0x4780_0000); // 65536.0f
            try c.asm_.mulps(.xmm1, .xmm2);
            try c.asm_.addps(.xmm0, .xmm1);
            try c.pushV128(.xmm0);
        },
        .f64x2_convert_low_i32x4_u => {
            // Exact 2^52 IEEE-754 double bias trick: (2^52 | u32) - 2^52.
            try c.popV128(.xmm0);
            try c.asm_.pmovzxdq(.xmm0, .xmm0);
            try emitSplat64Imm(c, .xmm1, 0x4330_0000_0000_0000); // 2^52
            try c.asm_.por(.xmm0, .xmm1);
            try c.asm_.subpd(.xmm0, .xmm1);
            try c.pushV128(.xmm0);
        },

        // ---- Relaxed SIMD ops (#1186) ------------------------------------
        .i8x16_relaxed_swizzle => {
            try c.popV128(.xmm1); // idx
            try c.popV128(.xmm0); // tbl
            // Unsigned saturating add of 0x70 preserves low 4 bits for 0..15 with
            // bit 7 clear (selecting tbl[idx]) and sets bit 7 for all 16..255 (zeroing).
            try emitSplatByteImm(c, .xmm2, 0x70);
            try c.asm_.paddusb(.xmm1, .xmm2);
            try c.asm_.pshufb(.xmm0, .xmm1);
            try c.pushV128(.xmm0);
        },
        .f32x4_relaxed_madd => {
            try c.popV128(.xmm2); // c
            try c.popV128(.xmm1); // b
            try c.popV128(.xmm0); // a
            try c.asm_.mulps(.xmm0, .xmm1);
            try c.asm_.addps(.xmm0, .xmm2);
            try c.pushV128(.xmm0);
        },
        .f32x4_relaxed_nmadd => {
            try c.popV128(.xmm2); // c
            try c.popV128(.xmm1); // b
            try c.popV128(.xmm0); // a
            try c.asm_.mulps(.xmm0, .xmm1);
            try c.asm_.subps(.xmm2, .xmm0);
            try c.pushV128(.xmm2);
        },
        .f64x2_relaxed_madd => {
            try c.popV128(.xmm2); // c
            try c.popV128(.xmm1); // b
            try c.popV128(.xmm0); // a
            try c.asm_.mulpd(.xmm0, .xmm1);
            try c.asm_.addpd(.xmm0, .xmm2);
            try c.pushV128(.xmm0);
        },
        .f64x2_relaxed_nmadd => {
            try c.popV128(.xmm2); // c
            try c.popV128(.xmm1); // b
            try c.popV128(.xmm0); // a
            try c.asm_.mulpd(.xmm0, .xmm1);
            try c.asm_.subpd(.xmm2, .xmm0);
            try c.pushV128(.xmm2);
        },
        .i8x16_relaxed_laneselect => {
            // pblendvb uses implicit xmm0 byte-MSB mask: dst = (msb ? src : dst).
            try c.popV128(.xmm0); // mask
            try c.popV128(.xmm2); // right (selected when MSB == 0)
            try c.popV128(.xmm1); // left (selected when MSB == 1)
            try c.asm_.pblendvb(.xmm2, .xmm1);
            try c.pushV128(.xmm2);
        },
        .i16x8_relaxed_laneselect,
        .i32x4_relaxed_laneselect,
        .i64x2_relaxed_laneselect,
        => {
            // Lower multi-byte lane relaxed_laneselect to v128.bitselect:
            // (left & mask) | (right & ~mask) — always a spec-valid result
            // without PBLENDVB's byte-granularity lane corruption.
            try c.popV128(.xmm0); // mask
            try c.popV128(.xmm2); // right
            try c.popV128(.xmm1); // left
            try c.asm_.pand(.xmm1, .xmm0);
            try c.asm_.pandn(.xmm0, .xmm2);
            try c.asm_.por(.xmm1, .xmm0);
            try c.pushV128(.xmm1);
        },
        .f32x4_relaxed_min => {
            // Match interpreter & AArch64 pmin order: (b < a) ? b : a == minps(b, a).
            try c.popV128(.xmm1);
            try c.popV128(.xmm0);
            try c.asm_.minps(.xmm1, .xmm0);
            try c.pushV128(.xmm1);
        },
        .f32x4_relaxed_max => {
            try c.popV128(.xmm1);
            try c.popV128(.xmm0);
            try c.asm_.maxps(.xmm1, .xmm0);
            try c.pushV128(.xmm1);
        },
        .f64x2_relaxed_min => {
            try c.popV128(.xmm1);
            try c.popV128(.xmm0);
            try c.asm_.minpd(.xmm1, .xmm0);
            try c.pushV128(.xmm1);
        },
        .f64x2_relaxed_max => {
            try c.popV128(.xmm1);
            try c.popV128(.xmm0);
            try c.asm_.maxpd(.xmm1, .xmm0);
            try c.pushV128(.xmm1);
        },
        .i16x8_relaxed_q15mulr_s => {
            try c.popV128(.xmm1);
            try c.popV128(.xmm0);
            try c.asm_.pmulhrsw(.xmm0, .xmm1);
            try c.pushV128(.xmm0);
        },
        .i16x8_relaxed_dot_i8x16_i7x16_s => {
            try c.popV128(.xmm1); // i7x16 (non-negative bytes -> unsigned operand)
            try c.popV128(.xmm0); // i8x16 (signed operand)
            try c.asm_.pmaddubsw(.xmm1, .xmm0);
            try c.pushV128(.xmm1);
        },
        .i32x4_relaxed_dot_i8x16_i7x16_add_s => {
            try c.popV128(.xmm2); // i32x4 accumulator
            try c.popV128(.xmm1); // i7x16
            try c.popV128(.xmm0); // i8x16
            try c.asm_.pmaddubsw(.xmm1, .xmm0);
            try emitSplat32Imm(c, .xmm3, 0x0001_0001);
            try c.asm_.pmaddwd(.xmm1, .xmm3);
            try c.asm_.paddd(.xmm1, .xmm2);
            try c.pushV128(.xmm1);
        },
    }
}
