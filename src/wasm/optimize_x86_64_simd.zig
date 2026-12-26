//! Native x86-64 SSE2/SSSE3/SSE4.1/SSE4.2 SIMD128 lowering for the x86-64
//! optimizing WebAssembly compiler (`src/wasm/optimize_x86_64.zig`) (#488 / #489 / #484 / #1203).
//!
//! Operates strictly on volatile registers (`xmm0..xmm5`, `rax, rcx, rdx, r8..r11`
//! + `rsi, rdi` on SysV) so `UnwindPlan.x86_64_frame_pointer` (`saved_gpr_count=5`,
//! no callee-saved XMM spills) stays identical across `linux_x86_64` (with CET IBT),
//! `darwin_x86_64`, and `windows_x86_64`.
//!
//! Hot vector operations (`v128.const`, `v128.load`/`store`/`load*_splat`/`load*_zero`,
//! bitwise ops, integer/float vector arithmetic, splats, dot product, bitmasks,
//! `v128.any_true` fused `PTEST + Jcc`, lane extract/replace) execute directly on
//! virtual-stack XMM registers (`xmm0..xmm4`) with zero frame-slot spills and
//! cached `mem0` (`r13`/`r14`). All remaining fixed-width and relaxed SIMD128
//! opcodes delegate through `SimdFallbackAdapter` to `baseline_x86_64_simd.compileSimd`,
//! inheriting full 256-opcode semantics and `OptX64`'s cached `mem0` / multi-memory /
//! `memory64` / shared-memory bounds checks.

const std = @import("std");
const types = @import("types.zig");
const simd = @import("simd.zig");
const baseline_simd = @import("baseline_x86_64_simd.zig");
const x64 = @import("../jit/x86_64.zig");

const Assembler = x64.Assembler;
const Reg = x64.Reg;
const Xmm = x64.Xmm;
const Mem = x64.Mem;

const temp_gpr: Reg = .r11;
const temp_xmm: Xmm = .xmm5;

inline fn xmmBit(x: Xmm) u16 {
    return @as(u16, 1) << @intFromEnum(x);
}

inline fn regBit(r: Reg) u16 {
    return @as(u16, 1) << @intFromEnum(r);
}

/// Replicate a scalar constant `raw` into the exact 128-bit vector produced by
/// `op`, or `null` if `op` is not a splat opcode (#489 / #1226).
pub fn splatBitsForSimdOp(op: simd.Op, raw: u64) ?u128 {
    return switch (op) {
        .i8x16_splat => blk: {
            const b: u128 = @as(u8, @truncate(raw));
            break :blk b * 0x0101_0101_0101_0101_0101_0101_0101_0101;
        },
        .i16x8_splat => blk: {
            const h: u128 = @as(u16, @truncate(raw));
            break :blk h * 0x0001_0001_0001_0001_0001_0001_0001_0001;
        },
        .i32x4_splat, .f32x4_splat => blk: {
            const w: u128 = @as(u32, @truncate(raw));
            break :blk w * 0x0000_0001_0000_0001_0000_0001_0000_0001;
        },
        .i64x2_splat, .f64x2_splat => blk: {
            const d: u128 = raw;
            break :blk d | (d << 64);
        },
        else => null,
    };
}

/// Materialize a 128-bit immediate into `dst` using only `temp_gpr` (`r11`).
pub fn emitLoadV128Imm(asm_: *Assembler, dst: Xmm, bits: u128) !void {
    if (bits == 0) {
        try asm_.pxor(dst, dst);
        return;
    }
    if (bits == std.math.maxInt(u128)) {
        try asm_.pcmpeqd(dst, dst);
        return;
    }
    const lo: u64 = @truncate(bits);
    const hi: u64 = @truncate(bits >> 64);
    if (hi == 0 and lo <= std.math.maxInt(u32)) {
        try asm_.movImm32(temp_gpr, @intCast(lo));
        try asm_.movdFromGpr(dst, temp_gpr);
        return;
    }
    // Avoid `movImm64(temp_gpr, 0)` (which emits `xor` and clobbers live RFLAGS).
    if (lo == 0) {
        try asm_.pxor(dst, dst);
        try asm_.movImm64(temp_gpr, hi);
        try asm_.pinsrq(dst, temp_gpr, 1);
        return;
    }
    try asm_.movImm64(temp_gpr, lo);
    try asm_.movqFromGpr(dst, temp_gpr);
    if (hi == lo) {
        try asm_.punpcklqdq(dst, dst);
    } else if (hi != 0) {
        try asm_.movImm64(temp_gpr, hi);
        try asm_.pinsrq(dst, temp_gpr, 1);
    }
}

/// Adapter letting `baseline_x86_64_simd.compileSimd` run directly over
/// `optimize_x86_64`'s spilled virtual stack and cached `mem0` bounds checker.
fn SimdFallbackAdapter(comptime CompilerPtr: type) type {
    return struct {
        c: CompilerPtr,
        asm_: *Assembler,

        pub fn popV128(self: *@This(), dst: Xmm) !void {
            const v = self.c.popVVal();
            try self.c.loadV128IntoExactXmm(v, dst);
        }

        pub fn pushV128(self: *@This(), src: Xmm) !void {
            const dst: Xmm = if (src == temp_xmm) .xmm0 else src;
            if (dst != src) try self.asm_.movdqa(dst, src);
            self.c.xmm_used |= xmmBit(dst);
            try self.c.vstack.append(self.c.allocator, .{ .v128_xmm = dst });
        }

        pub fn pop64(self: *@This(), dst: Reg) !void {
            const v = self.c.popVVal();
            try self.c.loadIntoExactGpr(v, dst);
        }

        pub fn push64(self: *@This(), src: Reg) !void {
            const dst: Reg = if (src == temp_gpr) .rax else src;
            if (dst != src) try self.asm_.movReg64(dst, src);
            self.c.gpr_used |= regBit(dst);
            try self.c.vstack.append(self.c.allocator, .{ .gpr = dst });
        }

        pub fn emitMemBoundsCheck(self: *@This(), memarg: types.Instr.MemArg, access_width: u64) !void {
            const addr = self.c.popVVal();
            const mb = try self.c.emitMemBoundsCheck(addr, memarg, access_width, 0);
            const base_r = mb.base_reg orelse .r13;
            if (mb.ea) |ea| {
                if (ea == .rcx and base_r == .rax) {
                    try self.asm_.movReg64(temp_gpr, ea);
                    try self.asm_.movReg64(.rcx, base_r);
                    try self.asm_.movReg64(.rax, temp_gpr);
                } else if (base_r == .rax) {
                    try self.asm_.movReg64(.rcx, base_r);
                    if (ea != .rax) try self.asm_.movReg64(.rax, ea);
                } else {
                    if (ea != .rax) try self.asm_.movReg64(.rax, ea);
                    if (base_r != .rcx) try self.asm_.movReg64(.rcx, base_r);
                }
                if (mb.ea_disp != 0) try self.asm_.aluImm64(.add, .rax, @intCast(mb.ea_disp));
                self.c.releaseGpr(ea);
            } else {
                if (base_r != .rcx) try self.asm_.movReg64(.rcx, base_r);
                try self.asm_.movImm64(.rax, mb.ea_disp);
            }
            if (mb.base_reg) |br| self.c.releaseGpr(br);
        }
    };
}

/// Check if a SIMD instruction is eligible for `optimize_x86_64`, updating
/// `uses_mem0` for memory-accessing SIMD opcodes.
pub fn checkSimdEligible(
    mod: *const types.Module,
    mem0_usable: bool,
    instr: types.Instr,
    uses_mem0: *bool,
    checkMemFn: anytype,
) bool {
    switch (instr.imm) {
        .simd, .simd_v128, .simd_shuffle, .simd_lane => return true,
        .simd_memarg => |sm| return checkMemFn(mod, mem0_usable, sm.memarg.memory_index, uses_mem0),
        .simd_memarg_lane => |sml| return checkMemFn(mod, mem0_usable, sml.memarg.memory_index, uses_mem0),
        else => return false,
    }
}

fn isCommutativeSimdBinary(op: simd.Op) bool {
    return switch (op) {
        .v128_and,
        .v128_or,
        .v128_xor,
        .i8x16_add,
        .i8x16_add_sat_s,
        .i8x16_add_sat_u,
        .i8x16_min_s,
        .i8x16_min_u,
        .i8x16_max_s,
        .i8x16_max_u,
        .i8x16_avgr_u,
        .i8x16_eq,
        .i16x8_add,
        .i16x8_mul,
        .i16x8_add_sat_s,
        .i16x8_add_sat_u,
        .i16x8_min_s,
        .i16x8_min_u,
        .i16x8_max_s,
        .i16x8_max_u,
        .i16x8_avgr_u,
        .i16x8_eq,
        .i32x4_add,
        .i32x4_mul,
        .i32x4_min_s,
        .i32x4_min_u,
        .i32x4_max_s,
        .i32x4_max_u,
        .i32x4_eq,
        .i32x4_dot_i16x8_s,
        .i64x2_add,
        .i64x2_eq,
        => true,
        // Note: `f32x4_add`/`f32x4_mul`/`f64x2_add`/`f64x2_mul` are NOT swapped
        // on x86-64 SSE because NaN payload selection prefers the destination
        // operand; swapping is reserved for bit-exact integer/bitwise ops.
        else => false,
    };
}

fn emitBinaryV128(c: anytype, op: simd.Op) !void {
    var rhs_v = c.popVVal();
    var lhs_v = c.popVVal();
    if (isCommutativeSimdBinary(op) and (lhs_v == .const_v128 or lhs_v == .local_xmm) and rhs_v == .v128_xmm) {
        const tmp = lhs_v;
        lhs_v = rhs_v;
        rhs_v = tmp;
    }
    const lhs = try c.materializeV128(lhs_v, 0);
    const rhs_r = try c.readV128(rhs_v, xmmBit(lhs));
    const rhs = rhs_r.reg;
    switch (op) {
        .v128_and => try c.asm_.pand(lhs, rhs),
        .v128_or => try c.asm_.por(lhs, rhs),
        .v128_xor => try c.asm_.pxor(lhs, rhs),
        .i8x16_add => try c.asm_.paddb(lhs, rhs),
        .i8x16_sub => try c.asm_.psubb(lhs, rhs),
        .i8x16_add_sat_s => try c.asm_.paddsb(lhs, rhs),
        .i8x16_add_sat_u => try c.asm_.paddusb(lhs, rhs),
        .i8x16_sub_sat_s => try c.asm_.psubsb(lhs, rhs),
        .i8x16_sub_sat_u => try c.asm_.psubusb(lhs, rhs),
        .i8x16_min_s => try c.asm_.pminsb(lhs, rhs),
        .i8x16_min_u => try c.asm_.pminub(lhs, rhs),
        .i8x16_max_s => try c.asm_.pmaxsb(lhs, rhs),
        .i8x16_max_u => try c.asm_.pmaxub(lhs, rhs),
        .i8x16_avgr_u => try c.asm_.pavgb(lhs, rhs),
        .i8x16_eq => try c.asm_.pcmpeqb(lhs, rhs),
        .i8x16_gt_s => try c.asm_.pcmpgtb(lhs, rhs),
        .i16x8_add => try c.asm_.paddw(lhs, rhs),
        .i16x8_sub => try c.asm_.psubw(lhs, rhs),
        .i16x8_mul => try c.asm_.pmullw(lhs, rhs),
        .i16x8_add_sat_s => try c.asm_.paddsw(lhs, rhs),
        .i16x8_add_sat_u => try c.asm_.paddusw(lhs, rhs),
        .i16x8_sub_sat_s => try c.asm_.psubsw(lhs, rhs),
        .i16x8_sub_sat_u => try c.asm_.psubusw(lhs, rhs),
        .i16x8_min_s => try c.asm_.pminsw(lhs, rhs),
        .i16x8_min_u => try c.asm_.pminuw(lhs, rhs),
        .i16x8_max_s => try c.asm_.pmaxsw(lhs, rhs),
        .i16x8_max_u => try c.asm_.pmaxuw(lhs, rhs),
        .i16x8_avgr_u => try c.asm_.pavgw(lhs, rhs),
        .i16x8_eq => try c.asm_.pcmpeqw(lhs, rhs),
        .i16x8_gt_s => try c.asm_.pcmpgtw(lhs, rhs),
        .i32x4_add => try c.asm_.paddd(lhs, rhs),
        .i32x4_sub => try c.asm_.psubd(lhs, rhs),
        .i32x4_mul => try c.asm_.pmulld(lhs, rhs),
        .i32x4_min_s => try c.asm_.pminsd(lhs, rhs),
        .i32x4_min_u => try c.asm_.pminud(lhs, rhs),
        .i32x4_max_s => try c.asm_.pmaxsd(lhs, rhs),
        .i32x4_max_u => try c.asm_.pmaxud(lhs, rhs),
        .i32x4_eq => try c.asm_.pcmpeqd(lhs, rhs),
        .i32x4_gt_s => try c.asm_.pcmpgtd(lhs, rhs),
        .i32x4_dot_i16x8_s => try c.asm_.pmaddwd(lhs, rhs),
        .i64x2_add => try c.asm_.paddq(lhs, rhs),
        .i64x2_sub => try c.asm_.psubq(lhs, rhs),
        .i64x2_eq => try c.asm_.pcmpeqq(lhs, rhs),
        .i64x2_gt_s => try c.asm_.pcmpgtq(lhs, rhs),
        .f32x4_add => try c.asm_.addps(lhs, rhs),
        .f32x4_sub => try c.asm_.subps(lhs, rhs),
        .f32x4_mul => try c.asm_.mulps(lhs, rhs),
        .f32x4_div => try c.asm_.divps(lhs, rhs),
        .f64x2_add => try c.asm_.addpd(lhs, rhs),
        .f64x2_sub => try c.asm_.subpd(lhs, rhs),
        .f64x2_mul => try c.asm_.mulpd(lhs, rhs),
        .f64x2_div => try c.asm_.divpd(lhs, rhs),
        // Inverted / swapped integer comparisons in virtual-stack XMMs (#488 / #1245)
        .i8x16_ne => {
            try c.asm_.pcmpeqb(lhs, rhs);
            try c.asm_.pcmpeqd(temp_xmm, temp_xmm);
            try c.asm_.pxor(lhs, temp_xmm);
        },
        .i16x8_ne => {
            try c.asm_.pcmpeqw(lhs, rhs);
            try c.asm_.pcmpeqd(temp_xmm, temp_xmm);
            try c.asm_.pxor(lhs, temp_xmm);
        },
        .i32x4_ne => {
            try c.asm_.pcmpeqd(lhs, rhs);
            try c.asm_.pcmpeqd(temp_xmm, temp_xmm);
            try c.asm_.pxor(lhs, temp_xmm);
        },
        .i64x2_ne => {
            try c.asm_.pcmpeqq(lhs, rhs);
            try c.asm_.pcmpeqd(temp_xmm, temp_xmm);
            try c.asm_.pxor(lhs, temp_xmm);
        },
        .i8x16_lt_s => {
            try c.asm_.movdqa(temp_xmm, rhs);
            try c.asm_.pcmpgtb(temp_xmm, lhs);
            try c.asm_.movdqa(lhs, temp_xmm);
        },
        .i16x8_lt_s => {
            try c.asm_.movdqa(temp_xmm, rhs);
            try c.asm_.pcmpgtw(temp_xmm, lhs);
            try c.asm_.movdqa(lhs, temp_xmm);
        },
        .i32x4_lt_s => {
            try c.asm_.movdqa(temp_xmm, rhs);
            try c.asm_.pcmpgtd(temp_xmm, lhs);
            try c.asm_.movdqa(lhs, temp_xmm);
        },
        .i64x2_lt_s => {
            try c.asm_.movdqa(temp_xmm, rhs);
            try c.asm_.pcmpgtq(temp_xmm, lhs);
            try c.asm_.movdqa(lhs, temp_xmm);
        },
        .i8x16_le_s => {
            try c.asm_.pcmpgtb(lhs, rhs);
            try c.asm_.pcmpeqd(temp_xmm, temp_xmm);
            try c.asm_.pxor(lhs, temp_xmm);
        },
        .i16x8_le_s => {
            try c.asm_.pcmpgtw(lhs, rhs);
            try c.asm_.pcmpeqd(temp_xmm, temp_xmm);
            try c.asm_.pxor(lhs, temp_xmm);
        },
        .i32x4_le_s => {
            try c.asm_.pcmpgtd(lhs, rhs);
            try c.asm_.pcmpeqd(temp_xmm, temp_xmm);
            try c.asm_.pxor(lhs, temp_xmm);
        },
        .i64x2_le_s => {
            try c.asm_.pcmpgtq(lhs, rhs);
            try c.asm_.pcmpeqd(temp_xmm, temp_xmm);
            try c.asm_.pxor(lhs, temp_xmm);
        },
        .i8x16_ge_s => {
            try c.asm_.movdqa(temp_xmm, rhs);
            try c.asm_.pcmpgtb(temp_xmm, lhs);
            try c.asm_.pcmpeqd(lhs, lhs);
            try c.asm_.pxor(lhs, temp_xmm);
        },
        .i16x8_ge_s => {
            try c.asm_.movdqa(temp_xmm, rhs);
            try c.asm_.pcmpgtw(temp_xmm, lhs);
            try c.asm_.pcmpeqd(lhs, lhs);
            try c.asm_.pxor(lhs, temp_xmm);
        },
        .i32x4_ge_s => {
            try c.asm_.movdqa(temp_xmm, rhs);
            try c.asm_.pcmpgtd(temp_xmm, lhs);
            try c.asm_.pcmpeqd(lhs, lhs);
            try c.asm_.pxor(lhs, temp_xmm);
        },
        .i64x2_ge_s => {
            try c.asm_.movdqa(temp_xmm, rhs);
            try c.asm_.pcmpgtq(temp_xmm, lhs);
            try c.asm_.pcmpeqd(lhs, lhs);
            try c.asm_.pxor(lhs, temp_xmm);
        },
        // Unsigned integer comparisons via pminu/pmaxu + pcmpeq (zero sign-bias constants!) (#488 / #1247)
        .i8x16_le_u => {
            try c.asm_.movdqa(temp_xmm, lhs);
            try c.asm_.pminub(temp_xmm, rhs);
            try c.asm_.pcmpeqb(lhs, temp_xmm);
        },
        .i16x8_le_u => {
            try c.asm_.movdqa(temp_xmm, lhs);
            try c.asm_.pminuw(temp_xmm, rhs);
            try c.asm_.pcmpeqw(lhs, temp_xmm);
        },
        .i32x4_le_u => {
            try c.asm_.movdqa(temp_xmm, lhs);
            try c.asm_.pminud(temp_xmm, rhs);
            try c.asm_.pcmpeqd(lhs, temp_xmm);
        },
        .i8x16_ge_u => {
            try c.asm_.movdqa(temp_xmm, lhs);
            try c.asm_.pmaxub(temp_xmm, rhs);
            try c.asm_.pcmpeqb(lhs, temp_xmm);
        },
        .i16x8_ge_u => {
            try c.asm_.movdqa(temp_xmm, lhs);
            try c.asm_.pmaxuw(temp_xmm, rhs);
            try c.asm_.pcmpeqw(lhs, temp_xmm);
        },
        .i32x4_ge_u => {
            try c.asm_.movdqa(temp_xmm, lhs);
            try c.asm_.pmaxud(temp_xmm, rhs);
            try c.asm_.pcmpeqd(lhs, temp_xmm);
        },
        .i8x16_gt_u => {
            try c.asm_.movdqa(temp_xmm, lhs);
            try c.asm_.pminub(temp_xmm, rhs);
            try c.asm_.pcmpeqb(lhs, temp_xmm);
            try c.asm_.pcmpeqd(temp_xmm, temp_xmm);
            try c.asm_.pxor(lhs, temp_xmm);
        },
        .i16x8_gt_u => {
            try c.asm_.movdqa(temp_xmm, lhs);
            try c.asm_.pminuw(temp_xmm, rhs);
            try c.asm_.pcmpeqw(lhs, temp_xmm);
            try c.asm_.pcmpeqd(temp_xmm, temp_xmm);
            try c.asm_.pxor(lhs, temp_xmm);
        },
        .i32x4_gt_u => {
            try c.asm_.movdqa(temp_xmm, lhs);
            try c.asm_.pminud(temp_xmm, rhs);
            try c.asm_.pcmpeqd(lhs, temp_xmm);
            try c.asm_.pcmpeqd(temp_xmm, temp_xmm);
            try c.asm_.pxor(lhs, temp_xmm);
        },
        .i8x16_lt_u => {
            try c.asm_.movdqa(temp_xmm, lhs);
            try c.asm_.pmaxub(temp_xmm, rhs);
            try c.asm_.pcmpeqb(lhs, temp_xmm);
            try c.asm_.pcmpeqd(temp_xmm, temp_xmm);
            try c.asm_.pxor(lhs, temp_xmm);
        },
        .i16x8_lt_u => {
            try c.asm_.movdqa(temp_xmm, lhs);
            try c.asm_.pmaxuw(temp_xmm, rhs);
            try c.asm_.pcmpeqw(lhs, temp_xmm);
            try c.asm_.pcmpeqd(temp_xmm, temp_xmm);
            try c.asm_.pxor(lhs, temp_xmm);
        },
        .i32x4_lt_u => {
            try c.asm_.movdqa(temp_xmm, lhs);
            try c.asm_.pmaxud(temp_xmm, rhs);
            try c.asm_.pcmpeqd(lhs, temp_xmm);
            try c.asm_.pcmpeqd(temp_xmm, temp_xmm);
            try c.asm_.pxor(lhs, temp_xmm);
        },
        // Extending integer multiplies (#488 / #1247)
        .i16x8_extmul_low_i8x16_s => {
            try c.asm_.pmovsxbw(lhs, lhs);
            try c.asm_.pmovsxbw(temp_xmm, rhs);
            try c.asm_.pmullw(lhs, temp_xmm);
        },
        .i16x8_extmul_low_i8x16_u => {
            try c.asm_.pmovzxbw(lhs, lhs);
            try c.asm_.pmovzxbw(temp_xmm, rhs);
            try c.asm_.pmullw(lhs, temp_xmm);
        },
        .i16x8_extmul_high_i8x16_s => {
            try c.asm_.psrldqImm(lhs, 8);
            try c.asm_.pmovsxbw(lhs, lhs);
            try c.asm_.movdqa(temp_xmm, rhs);
            try c.asm_.psrldqImm(temp_xmm, 8);
            try c.asm_.pmovsxbw(temp_xmm, temp_xmm);
            try c.asm_.pmullw(lhs, temp_xmm);
        },
        .i16x8_extmul_high_i8x16_u => {
            try c.asm_.psrldqImm(lhs, 8);
            try c.asm_.pmovzxbw(lhs, lhs);
            try c.asm_.movdqa(temp_xmm, rhs);
            try c.asm_.psrldqImm(temp_xmm, 8);
            try c.asm_.pmovzxbw(temp_xmm, temp_xmm);
            try c.asm_.pmullw(lhs, temp_xmm);
        },
        .i32x4_extmul_low_i16x8_s => {
            try c.asm_.pmovsxwd(lhs, lhs);
            try c.asm_.pmovsxwd(temp_xmm, rhs);
            try c.asm_.pmulld(lhs, temp_xmm);
        },
        .i32x4_extmul_low_i16x8_u => {
            try c.asm_.pmovzxwd(lhs, lhs);
            try c.asm_.pmovzxwd(temp_xmm, rhs);
            try c.asm_.pmulld(lhs, temp_xmm);
        },
        .i32x4_extmul_high_i16x8_s => {
            try c.asm_.psrldqImm(lhs, 8);
            try c.asm_.pmovsxwd(lhs, lhs);
            try c.asm_.movdqa(temp_xmm, rhs);
            try c.asm_.psrldqImm(temp_xmm, 8);
            try c.asm_.pmovsxwd(temp_xmm, temp_xmm);
            try c.asm_.pmulld(lhs, temp_xmm);
        },
        .i32x4_extmul_high_i16x8_u => {
            try c.asm_.psrldqImm(lhs, 8);
            try c.asm_.pmovzxwd(lhs, lhs);
            try c.asm_.movdqa(temp_xmm, rhs);
            try c.asm_.psrldqImm(temp_xmm, 8);
            try c.asm_.pmovzxwd(temp_xmm, temp_xmm);
            try c.asm_.pmulld(lhs, temp_xmm);
        },
        .i64x2_extmul_low_i32x4_s => {
            try c.asm_.pshufd(lhs, lhs, 0x50);
            try c.asm_.pshufd(temp_xmm, rhs, 0x50);
            try c.asm_.pmuldq(lhs, temp_xmm);
        },
        .i64x2_extmul_low_i32x4_u => {
            try c.asm_.pshufd(lhs, lhs, 0x50);
            try c.asm_.pshufd(temp_xmm, rhs, 0x50);
            try c.asm_.pmuludq(lhs, temp_xmm);
        },
        .i64x2_extmul_high_i32x4_s => {
            // 0xFA = [2, 2, 3, 3]: places high two i32 lanes directly into even dword slots.
            try c.asm_.pshufd(lhs, lhs, 0xFA);
            try c.asm_.pshufd(temp_xmm, rhs, 0xFA);
            try c.asm_.pmuldq(lhs, temp_xmm);
        },
        .i64x2_extmul_high_i32x4_u => {
            try c.asm_.pshufd(lhs, lhs, 0xFA);
            try c.asm_.pshufd(temp_xmm, rhs, 0xFA);
            try c.asm_.pmuludq(lhs, temp_xmm);
        },
        .i16x8_q15mulr_sat_s => {
            try c.asm_.pmulhrsw(lhs, rhs);
            try emitLoadV128Imm(&c.asm_, temp_xmm, 0x8000_8000_8000_8000_8000_8000_8000_8000);
            try c.asm_.pcmpeqw(temp_xmm, lhs);
            try c.asm_.pxor(lhs, temp_xmm);
        },
        .i16x8_relaxed_q15mulr_s => try c.asm_.pmulhrsw(lhs, rhs),
        .i16x8_relaxed_dot_i8x16_i7x16_s => {
            // pmaddubsw(dst=u8/i7x16, src=i8x16): rhs holds i7x16, lhs holds i8x16.
            try c.asm_.movdqa(temp_xmm, rhs);
            try c.asm_.pmaddubsw(temp_xmm, lhs);
            try c.asm_.movdqa(lhs, temp_xmm);
        },
        // Packed float comparisons & relaxed min/max
        .f32x4_eq => try c.asm_.cmpps(lhs, rhs, 0),
        .f32x4_lt => try c.asm_.cmpps(lhs, rhs, 1),
        .f32x4_le => try c.asm_.cmpps(lhs, rhs, 2),
        .f32x4_ne => try c.asm_.cmpps(lhs, rhs, 4),
        .f32x4_gt => {
            try c.asm_.movdqa(temp_xmm, rhs);
            try c.asm_.cmpps(temp_xmm, lhs, 1);
            try c.asm_.movdqa(lhs, temp_xmm);
        },
        .f32x4_ge => {
            try c.asm_.movdqa(temp_xmm, rhs);
            try c.asm_.cmpps(temp_xmm, lhs, 2);
            try c.asm_.movdqa(lhs, temp_xmm);
        },
        .f64x2_eq => try c.asm_.cmppd(lhs, rhs, 0),
        .f64x2_lt => try c.asm_.cmppd(lhs, rhs, 1),
        .f64x2_le => try c.asm_.cmppd(lhs, rhs, 2),
        .f64x2_ne => try c.asm_.cmppd(lhs, rhs, 4),
        .f64x2_gt => {
            try c.asm_.movdqa(temp_xmm, rhs);
            try c.asm_.cmppd(temp_xmm, lhs, 1);
            try c.asm_.movdqa(lhs, temp_xmm);
        },
        .f64x2_ge => {
            try c.asm_.movdqa(temp_xmm, rhs);
            try c.asm_.cmppd(temp_xmm, lhs, 2);
            try c.asm_.movdqa(lhs, temp_xmm);
        },
        .f32x4_relaxed_min => {
            // Match interpreter & AArch64 pmin order: (b < a) ? b : a == minps(b, a).
            try c.asm_.movdqa(temp_xmm, rhs);
            try c.asm_.minps(temp_xmm, lhs);
            try c.asm_.movdqa(lhs, temp_xmm);
        },
        .f32x4_relaxed_max => {
            try c.asm_.movdqa(temp_xmm, rhs);
            try c.asm_.maxps(temp_xmm, lhs);
            try c.asm_.movdqa(lhs, temp_xmm);
        },
        .f64x2_relaxed_min => {
            try c.asm_.movdqa(temp_xmm, rhs);
            try c.asm_.minpd(temp_xmm, lhs);
            try c.asm_.movdqa(lhs, temp_xmm);
        },
        .f64x2_relaxed_max => {
            try c.asm_.movdqa(temp_xmm, rhs);
            try c.asm_.maxpd(temp_xmm, lhs);
            try c.asm_.movdqa(lhs, temp_xmm);
        },
        // Narrowing & relaxed swizzle
        .i8x16_narrow_i16x8_s => try c.asm_.packsswb(lhs, rhs),
        .i8x16_narrow_i16x8_u => try c.asm_.packuswb(lhs, rhs),
        .i16x8_narrow_i32x4_s => try c.asm_.packssdw(lhs, rhs),
        .i16x8_narrow_i32x4_u => try c.asm_.packusdw(lhs, rhs),
        .i8x16_relaxed_swizzle => {
            // Unsigned saturating add of 0x70 preserves low 4 bits for 0..15 with
            // bit 7 clear (selecting lhs[idx]) and sets bit 7 for all 16..255 (zeroing).
            try emitLoadV128Imm(&c.asm_, temp_xmm, 0x7070_7070_7070_7070_7070_7070_7070_7070);
            try c.asm_.paddusb(temp_xmm, rhs);
            try c.asm_.pshufb(lhs, temp_xmm);
        },
        else => unreachable,
    }
    if (rhs_r.owned) c.releaseXmm(rhs);
    try c.vstack.append(c.allocator, .{ .v128_xmm = lhs });
}

/// Compile any WebAssembly fixed-width or relaxed SIMD128 instruction (`0xfd`).
pub fn compileSimd(c: anytype, instr: types.Instr) !void {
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
        // ---- Pure virtual constant (zero code emitted!) -------------------
        .v128_const => {
            try c.vstack.append(c.allocator, .{ .const_v128 = instr.imm.simd_v128.bits });
        },

        // ---- Register-allocated loads & stores (cached mem0 / multi-mem / mem64) --
        .v128_load => {
            const addr = c.popVVal();
            const mb = try c.emitMemBoundsCheck(addr, instr.imm.simd_memarg.memarg, 16, 0);
            const dst = try c.allocXmm();
            try c.asm_.loadDqu(dst, mb.mem);
            if (mb.ea) |ea| c.releaseGpr(ea);
            if (mb.base_reg) |br| c.releaseGpr(br);
            try c.vstack.append(c.allocator, .{ .v128_xmm = dst });
        },
        .v128_store => {
            const val = c.popVVal();
            const addr = c.popVVal();
            const mb = try c.emitMemBoundsCheck(addr, instr.imm.simd_memarg.memarg, 16, 0);
            const vr = try c.readV128(val, 0);
            try c.asm_.storeDqu(mb.mem, vr.reg);
            if (vr.owned) c.releaseXmm(vr.reg);
            if (mb.ea) |ea| c.releaseGpr(ea);
            if (mb.base_reg) |br| c.releaseGpr(br);
        },
        .v128_load32_zero => {
            const addr = c.popVVal();
            const mb = try c.emitMemBoundsCheck(addr, instr.imm.simd_memarg.memarg, 4, 0);
            // Allocate destination XMM before touching `temp_gpr` (`r11`), since
            // `allocXmm()` spilling can clobber `temp_gpr` (#229).
            const dst = try c.allocXmm();
            try c.asm_.load32(temp_gpr, mb.mem);
            if (mb.ea) |ea| c.releaseGpr(ea);
            if (mb.base_reg) |br| c.releaseGpr(br);
            try c.asm_.movdFromGpr(dst, temp_gpr);
            try c.vstack.append(c.allocator, .{ .v128_xmm = dst });
        },
        .v128_load64_zero => {
            const addr = c.popVVal();
            const mb = try c.emitMemBoundsCheck(addr, instr.imm.simd_memarg.memarg, 8, 0);
            const dst = try c.allocXmm();
            try c.asm_.load64(temp_gpr, mb.mem);
            if (mb.ea) |ea| c.releaseGpr(ea);
            if (mb.base_reg) |br| c.releaseGpr(br);
            try c.asm_.movqFromGpr(dst, temp_gpr);
            try c.vstack.append(c.allocator, .{ .v128_xmm = dst });
        },
        .v128_load8_splat => {
            const addr = c.popVVal();
            const mb = try c.emitMemBoundsCheck(addr, instr.imm.simd_memarg.memarg, 1, 0);
            const dst = try c.allocXmm();
            try c.asm_.load8ZeroExt(temp_gpr, mb.mem);
            if (mb.ea) |ea| c.releaseGpr(ea);
            if (mb.base_reg) |br| c.releaseGpr(br);
            try c.asm_.movdFromGpr(dst, temp_gpr);
            try c.asm_.pxor(temp_xmm, temp_xmm);
            try c.asm_.pshufb(dst, temp_xmm);
            try c.vstack.append(c.allocator, .{ .v128_xmm = dst });
        },
        .v128_load16_splat => {
            const addr = c.popVVal();
            const mb = try c.emitMemBoundsCheck(addr, instr.imm.simd_memarg.memarg, 2, 0);
            const dst = try c.allocXmm();
            try c.asm_.load16ZeroExt(temp_gpr, mb.mem);
            if (mb.ea) |ea| c.releaseGpr(ea);
            if (mb.base_reg) |br| c.releaseGpr(br);
            try c.asm_.movdFromGpr(dst, temp_gpr);
            try c.asm_.pshuflw(dst, dst, 0);
            try c.asm_.pshufd(dst, dst, 0);
            try c.vstack.append(c.allocator, .{ .v128_xmm = dst });
        },
        .v128_load32_splat => {
            const addr = c.popVVal();
            const mb = try c.emitMemBoundsCheck(addr, instr.imm.simd_memarg.memarg, 4, 0);
            const dst = try c.allocXmm();
            try c.asm_.load32(temp_gpr, mb.mem);
            if (mb.ea) |ea| c.releaseGpr(ea);
            if (mb.base_reg) |br| c.releaseGpr(br);
            try c.asm_.movdFromGpr(dst, temp_gpr);
            try c.asm_.pshufd(dst, dst, 0);
            try c.vstack.append(c.allocator, .{ .v128_xmm = dst });
        },
        .v128_load64_splat => {
            const addr = c.popVVal();
            const mb = try c.emitMemBoundsCheck(addr, instr.imm.simd_memarg.memarg, 8, 0);
            const dst = try c.allocXmm();
            try c.asm_.load64(temp_gpr, mb.mem);
            if (mb.ea) |ea| c.releaseGpr(ea);
            if (mb.base_reg) |br| c.releaseGpr(br);
            try c.asm_.movqFromGpr(dst, temp_gpr);
            try c.asm_.punpcklqdq(dst, dst);
            try c.vstack.append(c.allocator, .{ .v128_xmm = dst });
        },
        .v128_load8x8_s,
        .v128_load8x8_u,
        .v128_load16x4_s,
        .v128_load16x4_u,
        .v128_load32x2_s,
        .v128_load32x2_u,
        => {
            const addr = c.popVVal();
            const mb = try c.emitMemBoundsCheck(addr, instr.imm.simd_memarg.memarg, 8, 0);
            const dst = try c.allocXmm();
            try c.asm_.load64(temp_gpr, mb.mem);
            if (mb.ea) |ea| c.releaseGpr(ea);
            if (mb.base_reg) |br| c.releaseGpr(br);
            try c.asm_.movqFromGpr(dst, temp_gpr);
            switch (op) {
                .v128_load8x8_s => try c.asm_.pmovsxbw(dst, dst),
                .v128_load8x8_u => try c.asm_.pmovzxbw(dst, dst),
                .v128_load16x4_s => try c.asm_.pmovsxwd(dst, dst),
                .v128_load16x4_u => try c.asm_.pmovzxwd(dst, dst),
                .v128_load32x2_s => try c.asm_.pmovsxdq(dst, dst),
                .v128_load32x2_u => try c.asm_.pmovzxdq(dst, dst),
                else => unreachable,
            }
            try c.vstack.append(c.allocator, .{ .v128_xmm = dst });
        },
        .v128_load8_lane,
        .v128_load16_lane,
        .v128_load32_lane,
        .v128_load64_lane,
        => {
            const sml = instr.imm.simd_memarg_lane;
            const width: u64 = switch (op) {
                .v128_load8_lane => 1,
                .v128_load16_lane => 2,
                .v128_load32_lane => 4,
                .v128_load64_lane => 8,
                else => unreachable,
            };
            const vec_v = c.popVVal();
            const addr_v = c.popVVal();
            const mb = try c.emitMemBoundsCheck(addr_v, sml.memarg, width, 0);
            var keep: u16 = 0;
            if (mb.ea) |ea| keep |= regBit(ea);
            if (mb.base_reg) |br| keep |= regBit(br);
            const val_gpr = try c.allocGprExcluding(keep);
            switch (op) {
                .v128_load8_lane => try c.asm_.load8ZeroExt(val_gpr, mb.mem),
                .v128_load16_lane => try c.asm_.load16ZeroExt(val_gpr, mb.mem),
                .v128_load32_lane => try c.asm_.load32(val_gpr, mb.mem),
                .v128_load64_lane => try c.asm_.load64(val_gpr, mb.mem),
                else => unreachable,
            }
            if (mb.ea) |ea| c.releaseGpr(ea);
            if (mb.base_reg) |br| c.releaseGpr(br);
            const x = try c.materializeV128(vec_v, 0);
            switch (op) {
                .v128_load8_lane => try c.asm_.pinsrb(x, val_gpr, sml.lane),
                .v128_load16_lane => try c.asm_.pinsrw(x, val_gpr, sml.lane),
                .v128_load32_lane => try c.asm_.pinsrd(x, val_gpr, sml.lane),
                .v128_load64_lane => try c.asm_.pinsrq(x, val_gpr, sml.lane),
                else => unreachable,
            }
            c.releaseGpr(val_gpr);
            try c.vstack.append(c.allocator, .{ .v128_xmm = x });
        },
        .v128_store8_lane,
        .v128_store16_lane,
        .v128_store32_lane,
        .v128_store64_lane,
        => {
            const sml = instr.imm.simd_memarg_lane;
            const width: u64 = switch (op) {
                .v128_store8_lane => 1,
                .v128_store16_lane => 2,
                .v128_store32_lane => 4,
                .v128_store64_lane => 8,
                else => unreachable,
            };
            const vec_v = c.popVVal();
            const addr_v = c.popVVal();
            const mb = try c.emitMemBoundsCheck(addr_v, sml.memarg, width, 0);
            const vr = try c.readV128(vec_v, 0);
            switch (op) {
                .v128_store8_lane => {
                    try c.asm_.pextrb(temp_gpr, vr.reg, sml.lane);
                    try c.asm_.store8(mb.mem, temp_gpr);
                },
                .v128_store16_lane => {
                    try c.asm_.pextrw(temp_gpr, vr.reg, sml.lane);
                    try c.asm_.store16(mb.mem, temp_gpr);
                },
                .v128_store32_lane => {
                    try c.asm_.pextrd(temp_gpr, vr.reg, sml.lane);
                    try c.asm_.store32(mb.mem, temp_gpr);
                },
                .v128_store64_lane => {
                    try c.asm_.pextrq(temp_gpr, vr.reg, sml.lane);
                    try c.asm_.store64(mb.mem, temp_gpr);
                },
                else => unreachable,
            }
            if (vr.owned) c.releaseXmm(vr.reg);
            if (mb.ea) |ea| c.releaseGpr(ea);
            if (mb.base_reg) |br| c.releaseGpr(br);
        },

        // ---- Register-allocated bitwise & select ops ----------------------
        .v128_not => {
            const v = c.popVVal();
            if (v == .const_v128) {
                try c.vstack.append(c.allocator, .{ .const_v128 = ~v.const_v128 });
                return;
            }
            const x = try c.materializeV128(v, 0);
            try c.asm_.pcmpeqd(temp_xmm, temp_xmm);
            try c.asm_.pxor(x, temp_xmm);
            try c.vstack.append(c.allocator, .{ .v128_xmm = x });
        },
        .v128_andnot => {
            const rhs_v = c.popVVal();
            const lhs_v = c.popVVal();
            const rhs = try c.materializeV128(rhs_v, 0);
            const lhs = try c.materializeV128(lhs_v, xmmBit(rhs));
            // x86 PANDN dst, src computes (~dst) & src => (~rhs) & lhs == lhs & ~rhs.
            try c.asm_.pandn(rhs, lhs);
            c.releaseXmm(lhs);
            try c.vstack.append(c.allocator, .{ .v128_xmm = rhs });
        },
        .v128_bitselect => {
            const c_v = c.popVVal();
            const b_v = c.popVVal();
            const a_v = c.popVVal();
            const a = try c.materializeV128(a_v, 0);
            const b = try c.materializeV128(b_v, xmmBit(a));
            const mask = try c.materializeV128(c_v, xmmBit(a) | xmmBit(b));
            try c.asm_.pand(a, mask);
            try c.asm_.pandn(mask, b);
            try c.asm_.por(a, mask);
            c.releaseXmm(b);
            c.releaseXmm(mask);
            try c.vstack.append(c.allocator, .{ .v128_xmm = a });
        },
        .v128_any_true => {
            const v = c.popVVal();
            if (v == .const_v128) {
                try c.vstack.append(c.allocator, .{ .const_i32 = if (v.const_v128 != 0) 1 else 0 });
                return;
            }
            const x = try c.materializeV128(v, 0);
            try c.materializeFlags();
            try c.asm_.ptest(x, x);
            c.releaseXmm(x);
            try c.vstack.append(c.allocator, .{ .flags = .ne });
        },

        // ---- Register-allocated 2-operand vector ALU & FP ops -------------
        .v128_and,
        .v128_or,
        .v128_xor,
        .i8x16_add,
        .i8x16_sub,
        .i8x16_add_sat_s,
        .i8x16_add_sat_u,
        .i8x16_sub_sat_s,
        .i8x16_sub_sat_u,
        .i8x16_min_s,
        .i8x16_min_u,
        .i8x16_max_s,
        .i8x16_max_u,
        .i8x16_avgr_u,
        .i8x16_eq,
        .i8x16_gt_s,
        .i16x8_add,
        .i16x8_sub,
        .i16x8_mul,
        .i16x8_add_sat_s,
        .i16x8_add_sat_u,
        .i16x8_sub_sat_s,
        .i16x8_sub_sat_u,
        .i16x8_min_s,
        .i16x8_min_u,
        .i16x8_max_s,
        .i16x8_max_u,
        .i16x8_avgr_u,
        .i16x8_eq,
        .i16x8_gt_s,
        .i32x4_add,
        .i32x4_sub,
        .i32x4_mul,
        .i32x4_min_s,
        .i32x4_min_u,
        .i32x4_max_s,
        .i32x4_max_u,
        .i32x4_eq,
        .i32x4_gt_s,
        .i32x4_dot_i16x8_s,
        .i64x2_add,
        .i64x2_sub,
        .i64x2_eq,
        .i64x2_gt_s,
        .f32x4_add,
        .f32x4_sub,
        .f32x4_mul,
        .f32x4_div,
        .f64x2_add,
        .f64x2_sub,
        .f64x2_mul,
        .f64x2_div,
        .i8x16_ne,
        .i16x8_ne,
        .i32x4_ne,
        .i64x2_ne,
        .i8x16_lt_s,
        .i16x8_lt_s,
        .i32x4_lt_s,
        .i64x2_lt_s,
        .i8x16_le_s,
        .i16x8_le_s,
        .i32x4_le_s,
        .i64x2_le_s,
        .i8x16_ge_s,
        .i16x8_ge_s,
        .i32x4_ge_s,
        .i64x2_ge_s,
        .i8x16_lt_u,
        .i8x16_gt_u,
        .i8x16_le_u,
        .i8x16_ge_u,
        .i16x8_lt_u,
        .i16x8_gt_u,
        .i16x8_le_u,
        .i16x8_ge_u,
        .i32x4_lt_u,
        .i32x4_gt_u,
        .i32x4_le_u,
        .i32x4_ge_u,
        .i16x8_extmul_low_i8x16_s,
        .i16x8_extmul_low_i8x16_u,
        .i16x8_extmul_high_i8x16_s,
        .i16x8_extmul_high_i8x16_u,
        .i32x4_extmul_low_i16x8_s,
        .i32x4_extmul_low_i16x8_u,
        .i32x4_extmul_high_i16x8_s,
        .i32x4_extmul_high_i16x8_u,
        .i64x2_extmul_low_i32x4_s,
        .i64x2_extmul_low_i32x4_u,
        .i64x2_extmul_high_i32x4_s,
        .i64x2_extmul_high_i32x4_u,
        .i16x8_q15mulr_sat_s,
        .i16x8_relaxed_q15mulr_s,
        .i16x8_relaxed_dot_i8x16_i7x16_s,
        .f32x4_eq,
        .f32x4_lt,
        .f32x4_le,
        .f32x4_ne,
        .f32x4_gt,
        .f32x4_ge,
        .f64x2_eq,
        .f64x2_lt,
        .f64x2_le,
        .f64x2_ne,
        .f64x2_gt,
        .f64x2_ge,
        .f32x4_relaxed_min,
        .f32x4_relaxed_max,
        .f64x2_relaxed_min,
        .f64x2_relaxed_max,
        .i8x16_narrow_i16x8_s,
        .i8x16_narrow_i16x8_u,
        .i16x8_narrow_i32x4_s,
        .i16x8_narrow_i32x4_u,
        .i8x16_relaxed_swizzle,
        => try emitBinaryV128(c, op),

        // Wasm pmin(a,b) = (b < a) ? b : a == x86 MINP{S,D}(b, a);
        // Wasm pmax(a,b) = (a < b) ? b : a == x86 MAXP{S,D}(b, a).
        .f32x4_pmin, .f32x4_pmax, .f64x2_pmin, .f64x2_pmax => {
            const rhs_v = c.popVVal();
            const lhs_v = c.popVVal();
            const b = try c.materializeV128(rhs_v, 0);
            const a_r = try c.readV128(lhs_v, xmmBit(b));
            switch (op) {
                .f32x4_pmin => try c.asm_.minps(b, a_r.reg),
                .f32x4_pmax => try c.asm_.maxps(b, a_r.reg),
                .f64x2_pmin => try c.asm_.minpd(b, a_r.reg),
                .f64x2_pmax => try c.asm_.maxpd(b, a_r.reg),
                else => unreachable,
            }
            if (a_r.owned) c.releaseXmm(a_r.reg);
            try c.vstack.append(c.allocator, .{ .v128_xmm = b });
        },

        .i8x16_swizzle => {
            const idx_v = c.popVVal();
            const val_v = c.popVVal();
            const idx = try c.materializeV128(idx_v, 0);
            const val = try c.materializeV128(val_v, xmmBit(idx));
            // Saturating unsigned add of 0x70 turns 16..255 into 0x80..0xFF (zeroed by PSHUFB)
            // while preserving low 4 bits of 0..15 unchanged (0x70..0x7F).
            try emitLoadV128Imm(&c.asm_, temp_xmm, 0x7070_7070_7070_7070_7070_7070_7070_7070);
            try c.asm_.paddusb(idx, temp_xmm);
            try c.asm_.pshufb(val, idx);
            c.releaseXmm(idx);
            try c.vstack.append(c.allocator, .{ .v128_xmm = val });
        },
        .i8x16_shuffle => {
            const lanes = instr.imm.simd_shuffle.lanes;
            const rhs_v = c.popVVal();
            const lhs_v = c.popVVal();
            var uses_a = false;
            var uses_b = false;
            var is_id_a = true;
            var is_id_b = true;
            var mask_a: [16]u8 = undefined;
            var mask_b: [16]u8 = undefined;
            for (lanes, 0..) |l, i| {
                if (l < 16) {
                    uses_a = true;
                    mask_a[i] = l;
                    mask_b[i] = 0x80;
                    if (l != i) is_id_a = false;
                    is_id_b = false;
                } else {
                    uses_b = true;
                    mask_a[i] = 0x80;
                    mask_b[i] = l - 16;
                    is_id_a = false;
                    if (l - 16 != i) is_id_b = false;
                }
            }
            if (!uses_b) {
                if (rhs_v == .v128_xmm) c.releaseXmm(rhs_v.v128_xmm);
                if (is_id_a) {
                    try c.vstack.append(c.allocator, lhs_v);
                    return;
                }
                const a = try c.materializeV128(lhs_v, 0);
                try emitLoadV128Imm(&c.asm_, temp_xmm, @bitCast(mask_a));
                try c.asm_.pshufb(a, temp_xmm);
                try c.vstack.append(c.allocator, .{ .v128_xmm = a });
            } else if (!uses_a) {
                if (lhs_v == .v128_xmm) c.releaseXmm(lhs_v.v128_xmm);
                if (is_id_b) {
                    try c.vstack.append(c.allocator, rhs_v);
                    return;
                }
                const b = try c.materializeV128(rhs_v, 0);
                try emitLoadV128Imm(&c.asm_, temp_xmm, @bitCast(mask_b));
                try c.asm_.pshufb(b, temp_xmm);
                try c.vstack.append(c.allocator, .{ .v128_xmm = b });
            } else {
                const a = try c.materializeV128(lhs_v, 0);
                const b = try c.materializeV128(rhs_v, xmmBit(a));
                try emitLoadV128Imm(&c.asm_, temp_xmm, @bitCast(mask_a));
                try c.asm_.pshufb(a, temp_xmm);
                try emitLoadV128Imm(&c.asm_, temp_xmm, @bitCast(mask_b));
                try c.asm_.pshufb(b, temp_xmm);
                try c.asm_.por(a, b);
                c.releaseXmm(b);
                try c.vstack.append(c.allocator, .{ .v128_xmm = a });
            }
        },
        .i64x2_mul => {
            const rhs_v = c.popVVal();
            const lhs_v = c.popVVal();
            const a = try c.materializeV128(lhs_v, 0);
            const br = try c.readV128(rhs_v, xmmBit(a));
            const b_mask: u16 = if (br.owned) xmmBit(br.reg) else 0;
            const t1 = try c.allocXmmExcluding(xmmBit(a) | b_mask);
            // 64x64->64 lane multiply via 3x PMULUDQ:
            // lo = a_lo * b_lo; cross = ((a_hi * b_lo) + (a_lo * b_hi)) << 32; res = lo + cross.
            try c.asm_.movdqa(t1, a);
            try c.asm_.psrlqImm(t1, 32);
            try c.asm_.pmuludq(t1, br.reg);
            try c.asm_.movdqa(temp_xmm, br.reg);
            try c.asm_.psrlqImm(temp_xmm, 32);
            try c.asm_.pmuludq(temp_xmm, a);
            try c.asm_.paddq(t1, temp_xmm);
            try c.asm_.psllqImm(t1, 32);
            try c.asm_.pmuludq(a, br.reg);
            try c.asm_.paddq(a, t1);
            c.releaseXmm(t1);
            if (br.owned) c.releaseXmm(br.reg);
            try c.vstack.append(c.allocator, .{ .v128_xmm = a });
        },
        // ---- Relaxed SIMD FMA, laneselect, and dot-add in XMM (#488 / #1247) --
        .f32x4_relaxed_madd, .f64x2_relaxed_madd => {
            const c_v = c.popVVal();
            const b_v = c.popVVal();
            const a_v = c.popVVal();
            const a = try c.materializeV128(a_v, 0);
            const br = try c.readV128(b_v, xmmBit(a));
            if (op == .f32x4_relaxed_madd) try c.asm_.mulps(a, br.reg) else try c.asm_.mulpd(a, br.reg);
            if (br.owned) c.releaseXmm(br.reg);
            const cr = try c.readV128(c_v, xmmBit(a));
            if (op == .f32x4_relaxed_madd) try c.asm_.addps(a, cr.reg) else try c.asm_.addpd(a, cr.reg);
            if (cr.owned) c.releaseXmm(cr.reg);
            try c.vstack.append(c.allocator, .{ .v128_xmm = a });
        },
        .f32x4_relaxed_nmadd, .f64x2_relaxed_nmadd => {
            const c_v = c.popVVal();
            const b_v = c.popVVal();
            const a_v = c.popVVal();
            const a = try c.materializeV128(a_v, 0);
            const br = try c.readV128(b_v, xmmBit(a));
            if (op == .f32x4_relaxed_nmadd) try c.asm_.mulps(a, br.reg) else try c.asm_.mulpd(a, br.reg);
            if (br.owned) c.releaseXmm(br.reg);
            const cv = try c.materializeV128(c_v, xmmBit(a));
            if (op == .f32x4_relaxed_nmadd) try c.asm_.subps(cv, a) else try c.asm_.subpd(cv, a);
            c.releaseXmm(a);
            try c.vstack.append(c.allocator, .{ .v128_xmm = cv });
        },
        .i32x4_relaxed_dot_i8x16_i7x16_add_s => {
            const acc_v = c.popVVal();
            const rhs_v = c.popVVal();
            const lhs_v = c.popVVal();
            const r = try c.materializeV128(rhs_v, 0);
            const lr = try c.readV128(lhs_v, xmmBit(r));
            try c.asm_.pmaddubsw(r, lr.reg);
            if (lr.owned) c.releaseXmm(lr.reg);
            try emitLoadV128Imm(&c.asm_, temp_xmm, 0x0001_0001_0001_0001_0001_0001_0001_0001);
            try c.asm_.pmaddwd(r, temp_xmm);
            const accr = try c.readV128(acc_v, xmmBit(r));
            try c.asm_.paddd(r, accr.reg);
            if (accr.owned) c.releaseXmm(accr.reg);
            try c.vstack.append(c.allocator, .{ .v128_xmm = r });
        },
        .i8x16_relaxed_laneselect => {
            // pblendvb(dst=right, src=left) uses implicit xmm0 byte-MSB mask:
            // dst = (msb(xmm0) ? left : right).
            const mask_v = c.popVVal();
            const right_v = c.popVVal();
            const left_v = c.popVVal();
            const right = try c.materializeV128(right_v, xmmBit(.xmm0));
            const left_r = try c.readV128(left_v, xmmBit(.xmm0) | xmmBit(right));
            const mask_in_xmm0 = (mask_v == .v128_xmm and mask_v.v128_xmm == .xmm0);
            if (!mask_in_xmm0) {
                var keep: u16 = xmmBit(right);
                if (left_r.owned) keep |= xmmBit(left_r.reg);
                if (mask_v == .v128_xmm) keep |= xmmBit(mask_v.v128_xmm);
                try c.evictXmm(.xmm0, keep);
                try c.loadV128IntoExactXmm(mask_v, .xmm0);
            }
            try c.asm_.pblendvb(right, left_r.reg);
            if (mask_in_xmm0) c.releaseXmm(.xmm0);
            if (left_r.owned) c.releaseXmm(left_r.reg);
            try c.vstack.append(c.allocator, .{ .v128_xmm = right });
        },
        .i16x8_relaxed_laneselect,
        .i32x4_relaxed_laneselect,
        .i64x2_relaxed_laneselect,
        => {
            // Lower multi-byte lane relaxed_laneselect to v128.bitselect:
            // (left & mask) | (right & ~mask).
            const mask_v = c.popVVal();
            const right_v = c.popVVal();
            const left_v = c.popVVal();
            const mask = try c.materializeV128(mask_v, 0);
            const left = try c.materializeV128(left_v, xmmBit(mask));
            const right_r = try c.readV128(right_v, xmmBit(mask) | xmmBit(left));
            try c.asm_.pand(left, mask);
            try c.asm_.pandn(mask, right_r.reg);
            try c.asm_.por(left, mask);
            c.releaseXmm(mask);
            if (right_r.owned) c.releaseXmm(right_r.reg);
            try c.vstack.append(c.allocator, .{ .v128_xmm = left });
        },

        // ---- Register-allocated integer/float unary, rounding, widen, convert --
        .i8x16_abs,
        .i16x8_abs,
        .i32x4_abs,
        .i64x2_abs,
        .i8x16_neg,
        .i16x8_neg,
        .i32x4_neg,
        .i64x2_neg,
        .i16x8_extadd_pairwise_i8x16_s,
        .i16x8_extadd_pairwise_i8x16_u,
        .i32x4_extadd_pairwise_i16x8_s,
        .i32x4_extadd_pairwise_i16x8_u,
        .f32x4_abs,
        .f32x4_neg,
        .f64x2_abs,
        .f64x2_neg,
        .f32x4_sqrt,
        .f64x2_sqrt,
        .f32x4_ceil,
        .f32x4_floor,
        .f32x4_trunc,
        .f32x4_nearest,
        .f64x2_ceil,
        .f64x2_floor,
        .f64x2_trunc,
        .f64x2_nearest,
        .i16x8_extend_low_i8x16_s,
        .i16x8_extend_low_i8x16_u,
        .i16x8_extend_high_i8x16_s,
        .i16x8_extend_high_i8x16_u,
        .i32x4_extend_low_i16x8_s,
        .i32x4_extend_low_i16x8_u,
        .i32x4_extend_high_i16x8_s,
        .i32x4_extend_high_i16x8_u,
        .i64x2_extend_low_i32x4_s,
        .i64x2_extend_low_i32x4_u,
        .i64x2_extend_high_i32x4_s,
        .i64x2_extend_high_i32x4_u,
        .f32x4_convert_i32x4_s,
        .f64x2_convert_low_i32x4_s,
        .f64x2_promote_low_f32x4,
        .f32x4_demote_f64x2_zero,
        => {
            const v = c.popVVal();
            const x = try c.materializeV128(v, 0);
            switch (op) {
                .i8x16_abs => try c.asm_.pabsb(x, x),
                .i16x8_abs => try c.asm_.pabsw(x, x),
                .i32x4_abs => try c.asm_.pabsd(x, x),
                .i64x2_abs => {
                    try c.asm_.pxor(temp_xmm, temp_xmm);
                    try c.asm_.pcmpgtq(temp_xmm, x);
                    try c.asm_.pxor(x, temp_xmm);
                    try c.asm_.psubq(x, temp_xmm);
                },
                .i16x8_extadd_pairwise_i8x16_u => {
                    try emitLoadV128Imm(&c.asm_, temp_xmm, 0x0101_0101_0101_0101_0101_0101_0101_0101);
                    try c.asm_.pmaddubsw(x, temp_xmm);
                },
                .i16x8_extadd_pairwise_i8x16_s => {
                    try emitLoadV128Imm(&c.asm_, temp_xmm, 0x0101_0101_0101_0101_0101_0101_0101_0101);
                    try c.asm_.pmaddubsw(temp_xmm, x);
                    try c.asm_.movdqa(x, temp_xmm);
                },
                .i32x4_extadd_pairwise_i16x8_s => {
                    try emitLoadV128Imm(&c.asm_, temp_xmm, 0x0001_0001_0001_0001_0001_0001_0001_0001);
                    try c.asm_.pmaddwd(x, temp_xmm);
                },
                .i32x4_extadd_pairwise_i16x8_u => {
                    try emitLoadV128Imm(&c.asm_, temp_xmm, 0x8000_8000_8000_8000_8000_8000_8000_8000);
                    try c.asm_.pxor(x, temp_xmm);
                    try emitLoadV128Imm(&c.asm_, temp_xmm, 0x0001_0001_0001_0001_0001_0001_0001_0001);
                    try c.asm_.pmaddwd(x, temp_xmm);
                    try emitLoadV128Imm(&c.asm_, temp_xmm, 0x0001_0000_0001_0000_0001_0000_0001_0000);
                    try c.asm_.paddd(x, temp_xmm);
                },
                .i8x16_neg => {
                    try c.asm_.pxor(temp_xmm, temp_xmm);
                    try c.asm_.psubb(temp_xmm, x);
                    try c.asm_.movdqa(x, temp_xmm);
                },
                .i16x8_neg => {
                    try c.asm_.pxor(temp_xmm, temp_xmm);
                    try c.asm_.psubw(temp_xmm, x);
                    try c.asm_.movdqa(x, temp_xmm);
                },
                .i32x4_neg => {
                    try c.asm_.pxor(temp_xmm, temp_xmm);
                    try c.asm_.psubd(temp_xmm, x);
                    try c.asm_.movdqa(x, temp_xmm);
                },
                .i64x2_neg => {
                    try c.asm_.pxor(temp_xmm, temp_xmm);
                    try c.asm_.psubq(temp_xmm, x);
                    try c.asm_.movdqa(x, temp_xmm);
                },
                .f32x4_abs => {
                    try emitLoadV128Imm(&c.asm_, temp_xmm, 0x7fff_ffff_7fff_ffff_7fff_ffff_7fff_ffff);
                    try c.asm_.pand(x, temp_xmm);
                },
                .f32x4_neg => {
                    try emitLoadV128Imm(&c.asm_, temp_xmm, 0x8000_0000_8000_0000_8000_0000_8000_0000);
                    try c.asm_.pxor(x, temp_xmm);
                },
                .f64x2_abs => {
                    try emitLoadV128Imm(&c.asm_, temp_xmm, 0x7fff_ffff_ffff_ffff_7fff_ffff_ffff_ffff);
                    try c.asm_.pand(x, temp_xmm);
                },
                .f64x2_neg => {
                    try emitLoadV128Imm(&c.asm_, temp_xmm, 0x8000_0000_0000_0000_8000_0000_0000_0000);
                    try c.asm_.pxor(x, temp_xmm);
                },
                .f32x4_sqrt => try c.asm_.sqrtps(x, x),
                .f64x2_sqrt => try c.asm_.sqrtpd(x, x),
                .f32x4_ceil => try c.asm_.roundps(x, x, .ceil),
                .f32x4_floor => try c.asm_.roundps(x, x, .floor),
                .f32x4_trunc => try c.asm_.roundps(x, x, .trunc),
                .f32x4_nearest => try c.asm_.roundps(x, x, .nearest),
                .f64x2_ceil => try c.asm_.roundpd(x, x, .ceil),
                .f64x2_floor => try c.asm_.roundpd(x, x, .floor),
                .f64x2_trunc => try c.asm_.roundpd(x, x, .trunc),
                .f64x2_nearest => try c.asm_.roundpd(x, x, .nearest),
                .i16x8_extend_low_i8x16_s => try c.asm_.pmovsxbw(x, x),
                .i16x8_extend_low_i8x16_u => try c.asm_.pmovzxbw(x, x),
                .i16x8_extend_high_i8x16_s => {
                    try c.asm_.psrldqImm(x, 8);
                    try c.asm_.pmovsxbw(x, x);
                },
                .i16x8_extend_high_i8x16_u => {
                    try c.asm_.psrldqImm(x, 8);
                    try c.asm_.pmovzxbw(x, x);
                },
                .i32x4_extend_low_i16x8_s => try c.asm_.pmovsxwd(x, x),
                .i32x4_extend_low_i16x8_u => try c.asm_.pmovzxwd(x, x),
                .i32x4_extend_high_i16x8_s => {
                    try c.asm_.psrldqImm(x, 8);
                    try c.asm_.pmovsxwd(x, x);
                },
                .i32x4_extend_high_i16x8_u => {
                    try c.asm_.psrldqImm(x, 8);
                    try c.asm_.pmovzxwd(x, x);
                },
                .i64x2_extend_low_i32x4_s => try c.asm_.pmovsxdq(x, x),
                .i64x2_extend_low_i32x4_u => try c.asm_.pmovzxdq(x, x),
                .i64x2_extend_high_i32x4_s => {
                    try c.asm_.psrldqImm(x, 8);
                    try c.asm_.pmovsxdq(x, x);
                },
                .i64x2_extend_high_i32x4_u => {
                    try c.asm_.psrldqImm(x, 8);
                    try c.asm_.pmovzxdq(x, x);
                },
                .f32x4_convert_i32x4_s => try c.asm_.cvtdq2ps(x, x),
                .f64x2_convert_low_i32x4_s => try c.asm_.cvtdq2pd(x, x),
                .f64x2_promote_low_f32x4 => try c.asm_.cvtps2pd(x, x),
                .f32x4_demote_f64x2_zero => try c.asm_.cvtpd2ps(x, x),
                else => unreachable,
            }
            try c.vstack.append(c.allocator, .{ .v128_xmm = x });
        },

        // ---- Register-allocated immediate & dynamic vector shifts ---------
        .i16x8_shl,
        .i16x8_shr_s,
        .i16x8_shr_u,
        .i32x4_shl,
        .i32x4_shr_s,
        .i32x4_shr_u,
        .i64x2_shl,
        .i64x2_shr_u,
        => {
            const cnt_v = c.popVVal();
            const vec_v = c.popVVal();
            const x = try c.materializeV128(vec_v, 0);
            const mask: u8 = switch (op) {
                .i16x8_shl, .i16x8_shr_s, .i16x8_shr_u => 15,
                .i32x4_shl, .i32x4_shr_s, .i32x4_shr_u => 31,
                .i64x2_shl, .i64x2_shr_u => 63,
                else => unreachable,
            };
            if (cnt_v == .const_i32) {
                const shift: u8 = @as(u8, @truncate(@as(u32, @bitCast(cnt_v.const_i32)))) & mask;
                if (shift != 0) {
                    switch (op) {
                        .i16x8_shl => try c.asm_.psllwImm(x, shift),
                        .i16x8_shr_s => try c.asm_.psrawImm(x, shift),
                        .i16x8_shr_u => try c.asm_.psrlwImm(x, shift),
                        .i32x4_shl => try c.asm_.pslldImm(x, shift),
                        .i32x4_shr_s => try c.asm_.psradImm(x, shift),
                        .i32x4_shr_u => try c.asm_.psrldImm(x, shift),
                        .i64x2_shl => try c.asm_.psllqImm(x, shift),
                        .i64x2_shr_u => try c.asm_.psrlqImm(x, shift),
                        else => unreachable,
                    }
                }
            } else {
                try c.materializeFlags();
                const r = try c.readGpr(cnt_v, 0);
                try c.asm_.movReg32(temp_gpr, r.reg);
                if (r.owned) c.releaseGpr(r.reg);
                try c.asm_.aluImm32(.and_, temp_gpr, mask);
                try c.asm_.movdFromGpr(temp_xmm, temp_gpr);
                switch (op) {
                    .i16x8_shl => try c.asm_.psllwReg(x, temp_xmm),
                    .i16x8_shr_s => try c.asm_.psrawReg(x, temp_xmm),
                    .i16x8_shr_u => try c.asm_.psrlwReg(x, temp_xmm),
                    .i32x4_shl => try c.asm_.pslldReg(x, temp_xmm),
                    .i32x4_shr_s => try c.asm_.psradReg(x, temp_xmm),
                    .i32x4_shr_u => try c.asm_.psrldReg(x, temp_xmm),
                    .i64x2_shl => try c.asm_.psllqReg(x, temp_xmm),
                    .i64x2_shr_u => try c.asm_.psrlqReg(x, temp_xmm),
                    else => unreachable,
                }
            }
            try c.vstack.append(c.allocator, .{ .v128_xmm = x });
        },

        // ---- Fused `all_true` -> .flags (zero GPR materialization before br_if!) --
        .i8x16_all_true, .i16x8_all_true, .i32x4_all_true, .i64x2_all_true => {
            const v = c.popVVal();
            const xr = try c.readV128(v, 0);
            try c.materializeFlags();
            try c.asm_.pxor(temp_xmm, temp_xmm);
            switch (op) {
                .i8x16_all_true => try c.asm_.pcmpeqb(temp_xmm, xr.reg),
                .i16x8_all_true => try c.asm_.pcmpeqw(temp_xmm, xr.reg),
                .i32x4_all_true => try c.asm_.pcmpeqd(temp_xmm, xr.reg),
                .i64x2_all_true => try c.asm_.pcmpeqq(temp_xmm, xr.reg),
                else => unreachable,
            }
            try c.asm_.ptest(temp_xmm, temp_xmm);
            if (xr.owned) c.releaseXmm(xr.reg);
            try c.vstack.append(c.allocator, .{ .flags = .e });
        },

        // ---- Register-allocated splats (constant-folding scalar constants) --
        .i8x16_splat => {
            const v = c.popVVal();
            if (v == .const_i32) {
                try c.vstack.append(c.allocator, .{ .const_v128 = splatBitsForSimdOp(.i8x16_splat, @as(u32, @bitCast(v.const_i32))).? });
                return;
            }
            const r = try c.readGpr(v, 0);
            const dst = try c.allocXmm();
            try c.asm_.movdFromGpr(dst, r.reg);
            if (r.owned) c.releaseGpr(r.reg);
            try c.asm_.pxor(temp_xmm, temp_xmm);
            try c.asm_.pshufb(dst, temp_xmm);
            try c.vstack.append(c.allocator, .{ .v128_xmm = dst });
        },
        .i16x8_splat => {
            const v = c.popVVal();
            if (v == .const_i32) {
                try c.vstack.append(c.allocator, .{ .const_v128 = splatBitsForSimdOp(.i16x8_splat, @as(u32, @bitCast(v.const_i32))).? });
                return;
            }
            const r = try c.readGpr(v, 0);
            const dst = try c.allocXmm();
            try c.asm_.movdFromGpr(dst, r.reg);
            if (r.owned) c.releaseGpr(r.reg);
            try c.asm_.pshuflw(dst, dst, 0);
            try c.asm_.pshufd(dst, dst, 0);
            try c.vstack.append(c.allocator, .{ .v128_xmm = dst });
        },
        .i32x4_splat => {
            const v = c.popVVal();
            if (v == .const_i32) {
                try c.vstack.append(c.allocator, .{ .const_v128 = splatBitsForSimdOp(.i32x4_splat, @as(u32, @bitCast(v.const_i32))).? });
                return;
            }
            const r = try c.readGpr(v, 0);
            const dst = try c.allocXmm();
            try c.asm_.movdFromGpr(dst, r.reg);
            if (r.owned) c.releaseGpr(r.reg);
            try c.asm_.pshufd(dst, dst, 0);
            try c.vstack.append(c.allocator, .{ .v128_xmm = dst });
        },
        .i64x2_splat => {
            const v = c.popVVal();
            if (v == .const_i64) {
                try c.vstack.append(c.allocator, .{ .const_v128 = splatBitsForSimdOp(.i64x2_splat, @bitCast(v.const_i64)).? });
                return;
            }
            const r = try c.readGpr(v, 0);
            const dst = try c.allocXmm();
            try c.asm_.movqFromGpr(dst, r.reg);
            if (r.owned) c.releaseGpr(r.reg);
            try c.asm_.punpcklqdq(dst, dst);
            try c.vstack.append(c.allocator, .{ .v128_xmm = dst });
        },
        .f32x4_splat => {
            const v = c.popVVal();
            if (v == .const_f32) {
                try c.vstack.append(c.allocator, .{ .const_v128 = splatBitsForSimdOp(.f32x4_splat, v.const_f32).? });
                return;
            }
            const dst = try c.materializeXmm(v, false, 0);
            try c.asm_.pshufd(dst, dst, 0);
            try c.vstack.append(c.allocator, .{ .v128_xmm = dst });
        },
        .f64x2_splat => {
            const v = c.popVVal();
            if (v == .const_f64) {
                try c.vstack.append(c.allocator, .{ .const_v128 = splatBitsForSimdOp(.f64x2_splat, v.const_f64).? });
                return;
            }
            const dst = try c.materializeXmm(v, true, 0);
            try c.asm_.punpcklqdq(dst, dst);
            try c.vstack.append(c.allocator, .{ .v128_xmm = dst });
        },

        // ---- Register-allocated bitmasks & lane extract/replace -----------
        .i8x16_bitmask => {
            const v = c.popVVal();
            const x = try c.materializeV128(v, 0);
            const dst = try c.allocGpr();
            try c.asm_.pmovmskb(dst, x);
            c.releaseXmm(x);
            try c.vstack.append(c.allocator, .{ .gpr = dst });
        },
        .i16x8_bitmask => {
            const v = c.popVVal();
            const x = try c.materializeV128(v, 0);
            const dst = try c.allocGpr();
            try c.asm_.packsswb(x, x);
            try c.asm_.pmovmskb(dst, x);
            try c.asm_.aluImm32(.and_, dst, 0xff);
            c.releaseXmm(x);
            try c.vstack.append(c.allocator, .{ .gpr = dst });
        },
        .i32x4_bitmask => {
            const v = c.popVVal();
            const x = try c.materializeV128(v, 0);
            const dst = try c.allocGpr();
            try c.asm_.movmskps(dst, x);
            c.releaseXmm(x);
            try c.vstack.append(c.allocator, .{ .gpr = dst });
        },
        .i64x2_bitmask => {
            const v = c.popVVal();
            const x = try c.materializeV128(v, 0);
            const dst = try c.allocGpr();
            try c.asm_.movmskpd(dst, x);
            c.releaseXmm(x);
            try c.vstack.append(c.allocator, .{ .gpr = dst });
        },
        .i8x16_extract_lane_s => {
            const v = c.popVVal();
            const xr = try c.readV128(v, 0);
            const dst = try c.allocGpr();
            try c.asm_.pextrb(dst, xr.reg, instr.imm.simd_lane.lane);
            if (xr.owned) c.releaseXmm(xr.reg);
            try c.asm_.movsxByteTo64(dst, dst);
            try c.asm_.movReg32(dst, dst);
            try c.vstack.append(c.allocator, .{ .gpr = dst });
        },
        .i8x16_extract_lane_u => {
            const v = c.popVVal();
            const xr = try c.readV128(v, 0);
            const dst = try c.allocGpr();
            try c.asm_.pextrb(dst, xr.reg, instr.imm.simd_lane.lane);
            if (xr.owned) c.releaseXmm(xr.reg);
            try c.vstack.append(c.allocator, .{ .gpr = dst });
        },
        .i16x8_extract_lane_s => {
            const v = c.popVVal();
            const xr = try c.readV128(v, 0);
            const dst = try c.allocGpr();
            try c.asm_.pextrw(dst, xr.reg, instr.imm.simd_lane.lane);
            if (xr.owned) c.releaseXmm(xr.reg);
            try c.asm_.movsxWordTo64(dst, dst);
            try c.asm_.movReg32(dst, dst);
            try c.vstack.append(c.allocator, .{ .gpr = dst });
        },
        .i16x8_extract_lane_u => {
            const v = c.popVVal();
            const xr = try c.readV128(v, 0);
            const dst = try c.allocGpr();
            try c.asm_.pextrw(dst, xr.reg, instr.imm.simd_lane.lane);
            if (xr.owned) c.releaseXmm(xr.reg);
            try c.vstack.append(c.allocator, .{ .gpr = dst });
        },
        .i8x16_replace_lane => {
            const scalar_v = c.popVVal();
            const vec_v = c.popVVal();
            const x = try c.materializeV128(vec_v, 0);
            const r = try c.readGpr(scalar_v, 0);
            try c.asm_.pinsrb(x, r.reg, instr.imm.simd_lane.lane);
            if (r.owned) c.releaseGpr(r.reg);
            try c.vstack.append(c.allocator, .{ .v128_xmm = x });
        },
        .i16x8_replace_lane => {
            const scalar_v = c.popVVal();
            const vec_v = c.popVVal();
            const x = try c.materializeV128(vec_v, 0);
            const r = try c.readGpr(scalar_v, 0);
            try c.asm_.pinsrw(x, r.reg, instr.imm.simd_lane.lane);
            if (r.owned) c.releaseGpr(r.reg);
            try c.vstack.append(c.allocator, .{ .v128_xmm = x });
        },
        .i32x4_extract_lane => {
            const v = c.popVVal();
            const x = try c.materializeV128(v, 0);
            const dst = try c.allocGpr();
            const lane = instr.imm.simd_lane.lane;
            if (lane == 0) {
                try c.asm_.movdToGpr(dst, x);
            } else {
                try c.asm_.pextrd(dst, x, lane);
            }
            c.releaseXmm(x);
            try c.vstack.append(c.allocator, .{ .gpr = dst });
        },
        .i64x2_extract_lane => {
            const v = c.popVVal();
            const x = try c.materializeV128(v, 0);
            const dst = try c.allocGpr();
            const lane = instr.imm.simd_lane.lane;
            if (lane == 0) {
                try c.asm_.movqToGpr(dst, x);
            } else {
                try c.asm_.pextrq(dst, x, lane);
            }
            c.releaseXmm(x);
            try c.vstack.append(c.allocator, .{ .gpr = dst });
        },
        .i32x4_replace_lane => {
            const scalar_v = c.popVVal();
            const vec_v = c.popVVal();
            const x = try c.materializeV128(vec_v, 0);
            const r = try c.readGpr(scalar_v, 0);
            try c.asm_.pinsrd(x, r.reg, instr.imm.simd_lane.lane);
            if (r.owned) c.releaseGpr(r.reg);
            try c.vstack.append(c.allocator, .{ .v128_xmm = x });
        },
        .i64x2_replace_lane => {
            const scalar_v = c.popVVal();
            const vec_v = c.popVVal();
            const x = try c.materializeV128(vec_v, 0);
            const r = try c.readGpr(scalar_v, 0);
            try c.asm_.pinsrq(x, r.reg, instr.imm.simd_lane.lane);
            if (r.owned) c.releaseGpr(r.reg);
            try c.vstack.append(c.allocator, .{ .v128_xmm = x });
        },
        .f32x4_extract_lane => {
            const v = c.popVVal();
            const x = try c.materializeV128(v, 0);
            const lane = instr.imm.simd_lane.lane;
            if (lane != 0) try c.asm_.pshufd(x, x, lane);
            try c.vstack.append(c.allocator, .{ .fpr = .{ .reg = x, .is_f64 = false } });
        },
        .f64x2_extract_lane => {
            const v = c.popVVal();
            const x = try c.materializeV128(v, 0);
            if (instr.imm.simd_lane.lane != 0) try c.asm_.punpckhqdq(x, x);
            try c.vstack.append(c.allocator, .{ .fpr = .{ .reg = x, .is_f64 = true } });
        },
        .f32x4_replace_lane => {
            const scalar_v = c.popVVal();
            const vec_v = c.popVVal();
            const x = try c.materializeV128(vec_v, 0);
            const r = try c.readGpr(scalar_v, 0);
            try c.asm_.pinsrd(x, r.reg, instr.imm.simd_lane.lane);
            if (r.owned) c.releaseGpr(r.reg);
            try c.vstack.append(c.allocator, .{ .v128_xmm = x });
        },
        .f64x2_replace_lane => {
            const scalar_v = c.popVVal();
            const vec_v = c.popVVal();
            const x = try c.materializeV128(vec_v, 0);
            const sr = try c.readXmm(scalar_v, true, xmmBit(x));
            if (instr.imm.simd_lane.lane == 0) {
                try c.asm_.movsdReg(x, sr.reg);
            } else {
                try c.asm_.punpcklqdq(x, sr.reg);
            }
            if (sr.owned) c.releaseXmm(sr.reg);
            try c.vstack.append(c.allocator, .{ .v128_xmm = x });
        },

        // ---- Full 256-opcode SIMD128 + Relaxed SIMD coverage --------------
        else => {
            try c.spillAll();
            var adapter = SimdFallbackAdapter(@TypeOf(c)){
                .c = c,
                .asm_ = &c.asm_,
            };
            baseline_simd.compileSimd(&adapter, instr) catch |err| switch (err) {
                error.UnsupportedOpcode => return error.Ineligible,
                error.OutOfMemory => return error.OutOfMemory,
                error.NoSpace => return error.NoSpace,
                error.CodeTooLarge => return error.CodeTooLarge,
                else => return error.Ineligible,
            };
        },
    }
}
