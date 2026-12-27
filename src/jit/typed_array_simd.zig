//! Native AArch64 NEON and x86-64 SSE2/SSE4.1 vectorized TypedArray loop
//! kernels with fail-closed detach, resizable-bounds, and overlap guards
//! (#472 / #484 / #485 / #500 / #491 / #1251).
//!
//! Covers all 11 ECMAScript TypedArray element kinds (`ElementKind`) and lowers
//! unit-stride loop kernels proven safe by `bounds_check.zig` directly to
//! 128-bit NEON (`darwin_aarch64`, `linux_aarch64`, `windows_aarch64`) and
//! 128-bit SSE2/SSE4.1 (`linux_x86_64` with CET IBT, `darwin_x86_64`,
//! `windows_x86_64`) machine code verified through `ArtifactEnvelope.verify()`:
//! - Preheader native guards (emitted inline in every kernel):
//!   1. Detached backing buffer check -> `Status.trap_detached`
//!   2. Strict shared-atomic bailout -> `Status.fallback_scalar`
//!   3. Overflow-free resizable/growable length check (`len > byte_len >> shift`)
//!      -> `Status.trap_out_of_bounds`
//!   4. Overflow-free partial-overlap guard (`dst != src && |dst - src| < total_bytes`)
//!      -> `Status.fallback_overlap` (in-place `dst == src` remains vectorized!)
//! - Vectorized 128-bit main loop + exact scalar tail for any length `0..N`:
//!   - `fill` (`i8`/`u8`/`u8_clamped`, `i16`/`u16`, `i32`/`u32`/`f32`, `f64`/`bigint64`/`biguint64`)
//!   - `copy` (all 11 element kinds)
//!   - `add_vec`, `sub_vec`, `mul_vec` (`i32`, `f32`, `f64`)
//!   - `scale_add` (`dst[i] = a[i] * scale + bias` for `f32`/`f64`, using
//!     separate `fmul`+`fadd` — never fused FMA — for bit-exact JS IEEE-754 rounding)
//!   - `sum_i32` (associative wrapping 32-bit 4-wide NEON `ADD.4S`+`ADDV` / SSE2 `PADDD` reduction)

const std = @import("std");
const builtin = @import("builtin");
const aarch64 = @import("aarch64.zig");
const x86_64 = @import("x86_64.zig");
const backend_contract = @import("backend_contract.zig");
const executable_memory = @import("executable_memory.zig");
const observability = @import("native_observability.zig");

pub const TargetAbi = backend_contract.TargetAbi;
pub const MitigationPolicy = backend_contract.MitigationPolicy;

pub const ElementKind = enum(u8) {
    i8,
    u8,
    u8_clamped,
    i16,
    u16,
    i32,
    u32,
    f32,
    f64,
    bigint64,
    biguint64,

    pub fn byteWidth(self: ElementKind) u8 {
        return switch (self) {
            .i8, .u8, .u8_clamped => 1,
            .i16, .u16 => 2,
            .i32, .u32, .f32 => 4,
            .f64, .bigint64, .biguint64 => 8,
        };
    }

    pub fn log2Width(self: ElementKind) u3 {
        return switch (self) {
            .i8, .u8, .u8_clamped => 0,
            .i16, .u16 => 1,
            .i32, .u32, .f32 => 2,
            .f64, .bigint64, .biguint64 => 3,
        };
    }

    pub fn vectorLanes128(self: ElementKind) u8 {
        return @as(u8, 16) / self.byteWidth();
    }

    pub fn isFloat(self: ElementKind) bool {
        return self == .f32 or self == .f64;
    }

    pub fn isBigInt(self: ElementKind) bool {
        return self == .bigint64 or self == .biguint64;
    }

    /// Wrapping integer addition is strictly associative & commutative across
    /// SIMD lanes; IEEE-754 floating-point addition is NOT associative and
    /// requires sequential ordering when bit-exact JS semantics are required.
    pub fn hasAssociativeAdd(self: ElementKind) bool {
        return !self.isFloat() and self != .u8_clamped;
    }
};

/// ECMAScript `ToUint8Clamp` (7.1.12): round-half-to-even, clamp to `[0, 255]`,
/// `NaN` -> `0`.
pub fn toUint8Clamp(x: f64) u8 {
    if (std.math.isNan(x) or x <= 0.0) return 0;
    if (x >= 255.0) return 255;
    const f = @floor(x);
    if (f + 0.5 < x) return @intFromFloat(f + 1.0);
    if (x < f + 0.5) return @intFromFloat(f);
    const fi: u32 = @intFromFloat(f);
    return @intCast(if ((fi & 1) == 1) fi + 1 else fi);
}

pub const KernelOp = enum(u8) {
    fill,
    copy,
    add_vec,
    sub_vec,
    mul_vec,
    add_clamped,
    sub_clamped,
    bit_and,
    bit_or,
    bit_xor,
    scale_add,
    sum_i32,
    sum_i64,
    dot_i32,
    min_i32,
    max_i32,
    min_u32,
    max_u32,

    pub fn isReduction(self: KernelOp) bool {
        return switch (self) {
            .sum_i32, .sum_i64, .dot_i32, .min_i32, .max_i32, .min_u32, .max_u32 => true,
            else => false,
        };
    }

    pub fn readsB(self: KernelOp) bool {
        return switch (self) {
            .add_vec, .sub_vec, .mul_vec, .add_clamped, .sub_clamped, .bit_and, .bit_or, .bit_xor, .dot_i32 => true,
            else => false,
        };
    }
};

pub const Status = enum(u64) {
    ok = 0,
    fallback_scalar = 1,
    trap_detached = 2,
    trap_out_of_bounds = 3,
    fallback_overlap = 4,
    fallback_empty = 5,
};

pub const flag_detached: u64 = 1 << 0;
pub const flag_shared_strict_atomic: u64 = 1 << 1;

/// ABI-neutral single-pointer argument block (`fn (*KernelArgs) callconv(.c) u64`)
/// identical across System V, Darwin ARM64, Windows x64, and Windows ARM64.
pub const KernelArgs = extern struct {
    dst: usize = 0,
    src_a: usize = 0,
    src_b: usize = 0,
    len: usize = 0,
    dst_byte_len: usize = 0,
    src_a_byte_len: usize = 0,
    src_b_byte_len: usize = 0,
    imm0: u64 = 0,
    imm1: u64 = 0,
    flags: u64 = 0,
    out_result: u64 = 0,
};

pub const KernelFn = *const fn (*KernelArgs) callconv(.c) u64;

pub const CompileError = std.mem.Allocator.Error || backend_contract.VerificationError || error{
    UnsupportedKernel,
    UnsupportedTarget,
    CodeTooLarge,
    InvalidBranch,
    BranchOutOfRange,
    InvalidOffset,
    InvalidPatchSite,
    NoSpace,
};

pub const CompiledKernel = struct {
    allocator: std.mem.Allocator,
    op: KernelOp,
    elem: ElementKind,
    abi: TargetAbi,
    mitigations: MitigationPolicy,
    unwind: observability.UnwindPlan,
    code: []u8,

    pub fn deinit(self: *CompiledKernel) void {
        self.allocator.free(self.code);
        self.code = &.{};
    }

    pub fn envelope(self: *const CompiledKernel) backend_contract.ArtifactEnvelope {
        return .{
            .kind = .optimizer,
            .abi = self.abi,
            .mitigations = self.mitigations,
            .code = self.code,
            .unwind = self.unwind,
        };
    }

    pub fn requiresSse41(op: KernelOp, elem: ElementKind) bool {
        return switch (op) {
            .mul_vec => elem == .i32,
            .dot_i32, .min_i32, .max_i32, .min_u32, .max_u32 => true,
            else => false,
        };
    }

    fn hostSupportsRequiredIsa(op: KernelOp, elem: ElementKind) bool {
        if (comptime builtin.cpu.arch != .x86_64) return true;
        if (!requiresSse41(op, elem)) return true;
        var ecx: u32 = 0;
        asm volatile ("cpuid"
            : [ecx] "={ecx}" (ecx),
            : [eax] "{eax}" (@as(u32, 1)),
            : .{ .eax = true, .ebx = true, .edx = true });
        // Bit 19 = SSE4.1 (`pmulld`/`pminsd`/`pmaxsd`/`pminud`/`pmaxud`, #189).
        return (ecx & (@as(u32, 1) << 19)) != 0;
    }

    pub fn publishHost(self: *const CompiledKernel) !PublishedKernel {
        const host = TargetAbi.host() orelse return error.UnsupportedTarget;
        if (host != self.abi) return error.UnsupportedTarget;
        if (!hostSupportsRequiredIsa(self.op, self.elem)) return error.UnsupportedTarget;
        const pub_art = try self.envelope().publishVerified();
        return .{
            .memory = pub_art.memory,
            .entry = @ptrCast(@alignCast(pub_art.memory.executableBytes().ptr)),
        };
    }
};

pub const PublishedKernel = struct {
    memory: executable_memory.Memory,
    entry: KernelFn,

    pub fn deinit(self: *PublishedKernel) void {
        self.memory.deinit();
    }

    pub fn call(self: *const PublishedKernel, args: *KernelArgs) Status {
        const raw = self.entry(args);
        return @enumFromInt(raw);
    }
};

pub fn isSupportedKernel(op: KernelOp, elem: ElementKind) bool {
    return switch (op) {
        .fill, .copy => true,
        .add_vec, .sub_vec => elem == .i32 or elem == .f32 or elem == .f64 or elem == .bigint64 or elem == .biguint64,
        .mul_vec => elem == .i32 or elem == .f32 or elem == .f64,
        .add_clamped, .sub_clamped => elem == .u8_clamped,
        .bit_and, .bit_or, .bit_xor => !elem.isFloat() and elem != .u8_clamped,
        .scale_add => elem == .f32 or elem == .f64,
        .sum_i32, .dot_i32, .min_i32, .max_i32 => elem == .i32,
        .min_u32, .max_u32 => elem == .u32,
        .sum_i64 => elem == .bigint64 or elem == .biguint64,
    };
}

pub fn compile(
    allocator: std.mem.Allocator,
    op: KernelOp,
    elem: ElementKind,
    abi: TargetAbi,
    mitigations: MitigationPolicy,
) CompileError!CompiledKernel {
    if (!isSupportedKernel(op, elem)) return error.UnsupportedKernel;
    try mitigations.verify(abi);
    return switch (abi.isa()) {
        .aarch64 => compileAarch64(allocator, op, elem, abi, mitigations),
        .x86_64 => compileX86_64(allocator, op, elem, abi, mitigations),
    };
}

// ===========================================================================
// AArch64 NEON Backend (UnwindPlan.aarch64_leaf, caller-saved only)
// ===========================================================================
// Register plan:
//   x0  : *KernelArgs (preserved across loop; overwritten with Status on return)
//   x1  : dst ptr
//   x2  : src_a ptr
//   x3  : src_b ptr
//   x4  : remaining element count `len`
//   x5  : total_bytes (len << log2Width)
//   x6  : imm0
//   x7  : imm1
//   x9..x14 : scratch / loop counters
//   v0..v5  : 128-bit NEON vectors (all caller-saved!)

fn emitLsrImm64(a: *aarch64.Assembler, rd: u5, rn: u5, shift: u6) !void {
    // UBFM Xd, Xn, #shift, #63
    try a.emit32(@as(u32, 0xd340_fc00) | (@as(u32, shift) << 16) | (@as(u32, rn) << 5) | rd);
}

fn emitLslImm64(a: *aarch64.Assembler, rd: u5, rn: u5, shift: u6) !void {
    if (shift == 0) {
        if (rd != rn) try a.moveRegister64(rd, rn);
        return;
    }
    const immr: u6 = @intCast((@as(u7, 64) - shift) & 63);
    const imms: u6 = @intCast(63 - shift);
    // UBFM Xd, Xn, #(-shift mod 64), #(63 - shift)
    try a.emit32(@as(u32, 0xd340_0000) | (@as(u32, immr) << 16) | (@as(u32, imms) << 10) | (@as(u32, rn) << 5) | rd);
}

fn emitTstImmBit64(a: *aarch64.Assembler, rn: u5, bit_pos: u6) !void {
    // TST Xn, #(1 << bit_pos) via ANDS XZR, Xn, #bitmask (N=1, immr=(64-bit_pos)&63, imms=0)
    const immr: u6 = @intCast((@as(u7, 64) - bit_pos) & 63);
    try a.emit32(@as(u32, 0xf240_001f) | (@as(u32, immr) << 16) | (@as(u32, rn) << 5));
}

fn emitSubsReg64(a: *aarch64.Assembler, rd: u5, rn: u5, rm: u5) !void {
    try a.emit32(@as(u32, 0xeb00_0000) | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rd);
}

fn emitNeg64(a: *aarch64.Assembler, rd: u5, rm: u5) !void {
    // SUB Xd, XZR, Xm
    try a.emit32(@as(u32, 0xcb00_03e0) | (@as(u32, rm) << 16) | rd);
}

fn emitAarch64BoundsGuard(a: *aarch64.Assembler, byte_len_off: u15, shift: u3, trap_oob: *std.ArrayListUnmanaged(usize), alloc: std.mem.Allocator) !void {
    try a.load64(9, 0, byte_len_off);
    if (shift != 0) try emitLsrImm64(a, 9, 9, shift);
    try a.compareRegister64(4, 9); // cmp len, max_elems
    try trap_oob.append(alloc, try a.branchConditionPlaceholder(.hi));
}

fn emitAarch64OverlapGuard(a: *aarch64.Assembler, src_reg: u5, overlap_branches: *std.ArrayListUnmanaged(usize), alloc: std.mem.Allocator) !void {
    // If dst == src: allowed (in-place). Else if |dst - src| < total_bytes: fallback_overlap.
    try emitSubsReg64(a, 9, 1, src_reg); // x9 = dst - src, sets flags
    const same = try a.branchConditionPlaceholder(.eq);
    const non_neg = try a.branchConditionPlaceholder(.hs); // dst >= src -> x9 >= 0
    try emitNeg64(a, 9, 9);
    try a.patchConditionBranch(non_neg, a.position());
    try a.compareRegister64(9, 5); // cmp |dst - src|, total_bytes
    try overlap_branches.append(alloc, try a.branchConditionPlaceholder(.lo));
    try a.patchConditionBranch(same, a.position());
}

fn compileAarch64(
    allocator: std.mem.Allocator,
    op: KernelOp,
    elem: ElementKind,
    abi: TargetAbi,
    mitigations: MitigationPolicy,
) CompileError!CompiledKernel {
    var a = try aarch64.Assembler.initDynamic(allocator, 256);
    defer a.deinit();

    var ret_branches = aarch64.ReturnBranches.init(allocator);
    defer ret_branches.deinit();
    var trap_detached: std.ArrayListUnmanaged(usize) = .empty;
    defer trap_detached.deinit(allocator);
    var trap_oob: std.ArrayListUnmanaged(usize) = .empty;
    defer trap_oob.deinit(allocator);
    var fallback_scalar: std.ArrayListUnmanaged(usize) = .empty;
    defer fallback_scalar.deinit(allocator);
    var fallback_overlap: std.ArrayListUnmanaged(usize) = .empty;
    defer fallback_overlap.deinit(allocator);

    if (mitigations.aarch64_bti) try a.emit32(0xd503_245f); // BTI c

    // Load flags & check detached / strict-atomic bailout.
    try a.load64(9, 0, @offsetOf(KernelArgs, "flags"));
    try emitTstImmBit64(&a, 9, 0); // flag_detached
    try trap_detached.append(allocator, try a.branchConditionPlaceholder(.ne));
    try emitTstImmBit64(&a, 9, 1); // flag_shared_strict_atomic
    try fallback_scalar.append(allocator, try a.branchConditionPlaceholder(.ne));

    // Load pointers & len.
    try a.load64(1, 0, @offsetOf(KernelArgs, "dst"));
    try a.load64(2, 0, @offsetOf(KernelArgs, "src_a"));
    try a.load64(3, 0, @offsetOf(KernelArgs, "src_b"));
    try a.load64(4, 0, @offsetOf(KernelArgs, "len"));
    try a.load64(6, 0, @offsetOf(KernelArgs, "imm0"));
    try a.load64(7, 0, @offsetOf(KernelArgs, "imm1"));

    const shift = elem.log2Width();
    const writes_dst = !op.isReduction();
    const reads_a = op != .fill;
    const reads_b = op.readsB();

    // Preheader bounds guards (overflow-free: len > (byte_len >> shift)).
    if (writes_dst) try emitAarch64BoundsGuard(&a, @offsetOf(KernelArgs, "dst_byte_len"), shift, &trap_oob, allocator);
    if (reads_a) try emitAarch64BoundsGuard(&a, @offsetOf(KernelArgs, "src_a_byte_len"), shift, &trap_oob, allocator);
    if (reads_b) try emitAarch64BoundsGuard(&a, @offsetOf(KernelArgs, "src_b_byte_len"), shift, &trap_oob, allocator);

    // Zero-length fast exit (after detach/bounds checks!).
    var zero_len_branch: ?usize = null;
    var empty_minmax_branch: ?usize = null;
    if (!op.isReduction()) {
        zero_len_branch = try a.branchZero64Placeholder(4);
    } else if (op == .min_i32 or op == .max_i32 or op == .min_u32 or op == .max_u32) {
        // Zero-length min/max has no identity element; return distinct fallback_empty (#190).
        empty_minmax_branch = try a.branchZero64Placeholder(4);
    }

    // Null-pointer guards when len > 0 (after zero-length early exits).
    const skip_null_chk = try a.branchZero64Placeholder(4);
    if (writes_dst) {
        try a.compareImmediate64(1, 0);
        try trap_oob.append(allocator, try a.branchConditionPlaceholder(.eq));
    }
    if (reads_a) {
        try a.compareImmediate64(2, 0);
        try trap_oob.append(allocator, try a.branchConditionPlaceholder(.eq));
    }
    if (reads_b) {
        try a.compareImmediate64(3, 0);
        try trap_oob.append(allocator, try a.branchConditionPlaceholder(.eq));
    }
    try a.patchCompareBranch(skip_null_chk, a.position());

    // total_bytes = len << shift (guaranteed not to overflow after bounds check).
    try emitLslImm64(&a, 5, 4, shift);

    // Preheader overlap guards (only when writing dst AND reading src).
    if (writes_dst and reads_a) try emitAarch64OverlapGuard(&a, 2, &fallback_overlap, allocator);
    if (writes_dst and reads_b) try emitAarch64OverlapGuard(&a, 3, &fallback_overlap, allocator);

    const lanes: u12 = elem.vectorLanes128();

    switch (op) {
        .fill => {
            // Broadcast fill value in x6 into v0 (128-bit).
            switch (elem.byteWidth()) {
                1 => try a.emit32(0x4e01_0c00 | (6 << 5) | 0), // DUP V0.16B, W6
                2 => try a.emit32(0x4e02_0c00 | (6 << 5) | 0), // DUP V0.8H, W6
                4 => try a.emit32(0x4e04_0c00 | (6 << 5) | 0), // DUP V0.4S, W6
                8 => try a.emit32(0x4e08_0c00 | (6 << 5) | 0), // DUP V0.2D, X6
                else => unreachable,
            }
            // Vector loop: while len >= lanes: STR Q0, [x1], #16; len -= lanes
            try a.compareImmediate64(4, lanes);
            const skip_vec = try a.branchConditionPlaceholder(.lo);
            const vec_loop = a.position();
            try a.emit32(0x3c81_0400 | (1 << 5) | 0); // STR Q0, [x1], #16
            try a.subtractImmediate64(4, 4, lanes);
            try a.compareImmediate64(4, lanes);
            const back_vec = try a.branchConditionPlaceholder(.hs);
            try a.patchConditionBranch(back_vec, vec_loop);
            try a.patchConditionBranch(skip_vec, a.position());

            // Scalar tail: while len != 0
            const skip_tail = try a.branchZero64Placeholder(4);
            const tail_loop = a.position();
            switch (elem.byteWidth()) {
                1 => try a.emit32(0x3800_1400 | (1 << 5) | 6), // STRB W6, [x1], #1
                2 => try a.emit32(0x7800_2400 | (1 << 5) | 6), // STRH W6, [x1], #2
                4 => try a.emit32(0xb800_4400 | (1 << 5) | 6), // STR  W6, [x1], #4
                8 => try a.emit32(0xf800_8400 | (1 << 5) | 6), // STR  X6, [x1], #8
                else => unreachable,
            }
            try a.subtractImmediateSetFlags64(4, 4, 1);
            const back_tail = try a.branchConditionPlaceholder(.ne);
            try a.patchConditionBranch(back_tail, tail_loop);
            try a.patchCompareBranch(skip_tail, a.position());
        },
        .copy => {
            // Bulk 16-byte NEON copy over `total_bytes` (x5).
            try a.compareImmediate64(5, 16);
            const skip_vec = try a.branchConditionPlaceholder(.lo);
            const vec_loop = a.position();
            try a.emit32(0x3cc1_0400 | (2 << 5) | 0); // LDR Q0, [x2], #16
            try a.emit32(0x3c81_0400 | (1 << 5) | 0); // STR Q0, [x1], #16
            try a.subtractImmediate64(5, 5, 16);
            try a.compareImmediate64(5, 16);
            const back_vec = try a.branchConditionPlaceholder(.hs);
            try a.patchConditionBranch(back_vec, vec_loop);
            try a.patchConditionBranch(skip_vec, a.position());

            const skip_tail = try a.branchZero64Placeholder(5);
            const tail_loop = a.position();
            try a.emit32(0x3840_1400 | (2 << 5) | 9); // LDRB W9, [x2], #1
            try a.emit32(0x3800_1400 | (1 << 5) | 9); // STRB W9, [x1], #1
            try a.subtractImmediateSetFlags64(5, 5, 1);
            const back_tail = try a.branchConditionPlaceholder(.ne);
            try a.patchConditionBranch(back_tail, tail_loop);
            try a.patchCompareBranch(skip_tail, a.position());
        },
        .add_vec, .sub_vec, .mul_vec => {
            try a.compareImmediate64(4, lanes);
            const skip_vec = try a.branchConditionPlaceholder(.lo);
            const vec_loop = a.position();
            try a.emit32(0x3cc1_0400 | (2 << 5) | 0); // LDR Q0, [x2], #16
            try a.emit32(0x3cc1_0400 | (3 << 5) | 1); // LDR Q1, [x3], #16
            const vec_op: u32 = switch (elem) {
                .i32 => switch (op) {
                    .add_vec => 0x4ea0_8400, // ADD V0.4S, V0.4S, V1.4S
                    .sub_vec => 0x6ea0_8400, // SUB V0.4S, V0.4S, V1.4S
                    .mul_vec => 0x4ea0_9c00, // MUL V0.4S, V0.4S, V1.4S
                    else => unreachable,
                },
                .f32 => switch (op) {
                    .add_vec => 0x4e20_d400, // FADD V0.4S, V0.4S, V1.4S
                    .sub_vec => 0x4ea0_d400, // FSUB V0.4S, V0.4S, V1.4S
                    .mul_vec => 0x6e20_dc00, // FMUL V0.4S, V0.4S, V1.4S
                    else => unreachable,
                },
                .f64 => switch (op) {
                    .add_vec => 0x4e60_d400, // FADD V0.2D, V0.2D, V1.2D
                    .sub_vec => 0x4ee0_d400, // FSUB V0.2D, V0.2D, V1.2D
                    .mul_vec => 0x6e60_dc00, // FMUL V0.2D, V0.2D, V1.2D
                    else => unreachable,
                },
                .bigint64, .biguint64 => switch (op) {
                    .add_vec => 0x4ee0_8400, // ADD V0.2D, V0.2D, V1.2D
                    .sub_vec => 0x6ee0_8400, // SUB V0.2D, V0.2D, V1.2D
                    else => unreachable,
                },
                else => unreachable,
            };
            try a.emit32(vec_op | (1 << 16) | (0 << 5) | 0);
            try a.emit32(0x3c81_0400 | (1 << 5) | 0); // STR Q0, [x1], #16
            try a.subtractImmediate64(4, 4, lanes);
            try a.compareImmediate64(4, lanes);
            const back_vec = try a.branchConditionPlaceholder(.hs);
            try a.patchConditionBranch(back_vec, vec_loop);
            try a.patchConditionBranch(skip_vec, a.position());

            const skip_tail = try a.branchZero64Placeholder(4);
            const tail_loop = a.position();
            switch (elem) {
                .i32 => {
                    try a.emit32(0xb840_4400 | (2 << 5) | 9); // LDR W9, [x2], #4
                    try a.emit32(0xb840_4400 | (3 << 5) | 10); // LDR W10, [x3], #4
                    switch (op) {
                        .add_vec => try a.emit32(0x0b00_0000 | (10 << 16) | (9 << 5) | 9),
                        .sub_vec => try a.emit32(0x4b00_0000 | (10 << 16) | (9 << 5) | 9),
                        .mul_vec => try a.emit32(0x1b00_7c00 | (10 << 16) | (9 << 5) | 9),
                        else => unreachable,
                    }
                    try a.emit32(0xb800_4400 | (1 << 5) | 9); // STR W9, [x1], #4
                },
                .f32 => {
                    try a.emit32(0xbc40_4400 | (2 << 5) | 0); // LDR S0, [x2], #4
                    try a.emit32(0xbc40_4400 | (3 << 5) | 1); // LDR S1, [x3], #4
                    switch (op) {
                        .add_vec => try a.emit32(0x1e20_2800 | (1 << 16) | (0 << 5) | 0),
                        .sub_vec => try a.emit32(0x1e20_3800 | (1 << 16) | (0 << 5) | 0),
                        .mul_vec => try a.emit32(0x1e20_0800 | (1 << 16) | (0 << 5) | 0),
                        else => unreachable,
                    }
                    try a.emit32(0xbc00_4400 | (1 << 5) | 0); // STR S0, [x1], #4
                },
                .f64 => {
                    try a.emit32(0xfc40_8400 | (2 << 5) | 0); // LDR D0, [x2], #8
                    try a.emit32(0xfc40_8400 | (3 << 5) | 1); // LDR D1, [x3], #8
                    switch (op) {
                        .add_vec => try a.emit32(0x1e60_2800 | (1 << 16) | (0 << 5) | 0),
                        .sub_vec => try a.emit32(0x1e60_3800 | (1 << 16) | (0 << 5) | 0),
                        .mul_vec => try a.emit32(0x1e60_0800 | (1 << 16) | (0 << 5) | 0),
                        else => unreachable,
                    }
                    try a.emit32(0xfc00_8400 | (1 << 5) | 0); // STR D0, [x1], #8
                },
                .bigint64, .biguint64 => {
                    try a.emit32(0xf840_8400 | (2 << 5) | 9); // LDR X9, [x2], #8
                    try a.emit32(0xf840_8400 | (3 << 5) | 10); // LDR X10, [x3], #8
                    switch (op) {
                        .add_vec => try a.emit32(0x8b00_0000 | (10 << 16) | (9 << 5) | 9),
                        .sub_vec => try a.emit32(0xcb00_0000 | (10 << 16) | (9 << 5) | 9),
                        else => unreachable,
                    }
                    try a.emit32(0xf800_8400 | (1 << 5) | 9); // STR X9, [x1], #8
                },
                else => unreachable,
            }
            try a.subtractImmediateSetFlags64(4, 4, 1);
            const back_tail = try a.branchConditionPlaceholder(.ne);
            try a.patchConditionBranch(back_tail, tail_loop);
            try a.patchCompareBranch(skip_tail, a.position());
        },
        .add_clamped, .sub_clamped => {
            // Uint8ClampedArray: 16-wide unsigned saturating NEON UQADD.16B / UQSUB.16B!
            try a.compareImmediate64(4, 16);
            const skip_vec = try a.branchConditionPlaceholder(.lo);
            const vec_loop = a.position();
            try a.emit32(0x3cc1_0400 | (2 << 5) | 0); // LDR Q0, [x2], #16
            try a.emit32(0x3cc1_0400 | (3 << 5) | 1); // LDR Q1, [x3], #16
            const sat_op: u32 = if (op == .add_clamped) 0x6e20_0c00 else 0x6e20_2c00;
            try a.emit32(sat_op | (1 << 16) | (0 << 5) | 0);
            try a.emit32(0x3c81_0400 | (1 << 5) | 0); // STR Q0, [x1], #16
            try a.subtractImmediate64(4, 4, 16);
            try a.compareImmediate64(4, 16);
            const back_vec = try a.branchConditionPlaceholder(.hs);
            try a.patchConditionBranch(back_vec, vec_loop);
            try a.patchConditionBranch(skip_vec, a.position());

            const skip_tail = try a.branchZero64Placeholder(4);
            try a.movImmediate32(11, 255);
            const tail_loop = a.position();
            try a.emit32(0x3840_1400 | (2 << 5) | 9); // LDRB W9, [x2], #1
            try a.emit32(0x3840_1400 | (3 << 5) | 10); // LDRB W10, [x3], #1
            if (op == .add_clamped) {
                try a.emit32(0x0b00_0000 | (10 << 16) | (9 << 5) | 9); // ADD W9, W9, W10
                try a.emit32(0x7103_fc00 | (9 << 5) | 31); // CMP W9, #255
                try a.emit32(0x1a89_8169); // CSEL W9, W11, W9, HI
            } else {
                try a.emit32(0x6b00_0000 | (10 << 16) | (9 << 5) | 9); // SUBS W9, W9, W10
                try a.emit32(0x1a89_33e9); // CSEL W9, WZR, W9, LO
            }
            try a.emit32(0x3800_1400 | (1 << 5) | 9); // STRB W9, [x1], #1
            try a.subtractImmediateSetFlags64(4, 4, 1);
            const back_tail = try a.branchConditionPlaceholder(.ne);
            try a.patchConditionBranch(back_tail, tail_loop);
            try a.patchCompareBranch(skip_tail, a.position());
        },
        .bit_and, .bit_or, .bit_xor => {
            // Byte-width-independent 16-byte NEON bitwise loop over total_bytes (x5) + byte tail!
            try a.compareImmediate64(5, 16);
            const skip_vec = try a.branchConditionPlaceholder(.lo);
            const vec_loop = a.position();
            try a.emit32(0x3cc1_0400 | (2 << 5) | 0); // LDR Q0, [x2], #16
            try a.emit32(0x3cc1_0400 | (3 << 5) | 1); // LDR Q1, [x3], #16
            const bit_vec_op: u32 = switch (op) {
                .bit_and => 0x4e20_1c00, // AND V0.16B, V0.16B, V1.16B
                .bit_or => 0x4ea0_1c00, // ORR V0.16B, V0.16B, V1.16B
                .bit_xor => 0x6e20_1c00, // EOR V0.16B, V0.16B, V1.16B
                else => unreachable,
            };
            try a.emit32(bit_vec_op | (1 << 16) | (0 << 5) | 0);
            try a.emit32(0x3c81_0400 | (1 << 5) | 0); // STR Q0, [x1], #16
            try a.subtractImmediate64(5, 5, 16);
            try a.compareImmediate64(5, 16);
            const back_vec = try a.branchConditionPlaceholder(.hs);
            try a.patchConditionBranch(back_vec, vec_loop);
            try a.patchConditionBranch(skip_vec, a.position());

            const skip_tail = try a.branchZero64Placeholder(5);
            const tail_loop = a.position();
            try a.emit32(0x3840_1400 | (2 << 5) | 9); // LDRB W9, [x2], #1
            try a.emit32(0x3840_1400 | (3 << 5) | 10); // LDRB W10, [x3], #1
            const bit_scalar_op: u32 = switch (op) {
                .bit_and => 0x8a00_0000, // AND X9, X9, X10
                .bit_or => 0xaa00_0000, // ORR X9, X9, X10
                .bit_xor => 0xca00_0000, // EOR X9, X9, X10
                else => unreachable,
            };
            try a.emit32(bit_scalar_op | (10 << 16) | (9 << 5) | 9);
            try a.emit32(0x3800_1400 | (1 << 5) | 9); // STRB W9, [x1], #1
            try a.subtractImmediateSetFlags64(5, 5, 1);
            const back_tail = try a.branchConditionPlaceholder(.ne);
            try a.patchConditionBranch(back_tail, tail_loop);
            try a.patchCompareBranch(skip_tail, a.position());
        },
        .scale_add => {
            // Broadcast scale (x6) -> v2, bias (x7) -> v3.
            if (elem == .f32) {
                try a.emit32(0x4e04_0c00 | (6 << 5) | 2); // DUP V2.4S, W6
                try a.emit32(0x4e04_0c00 | (7 << 5) | 3); // DUP V3.4S, W7
            } else {
                try a.emit32(0x4e08_0c00 | (6 << 5) | 2); // DUP V2.2D, X6
                try a.emit32(0x4e08_0c00 | (7 << 5) | 3); // DUP V3.2D, X7
            }
            try a.compareImmediate64(4, lanes);
            const skip_vec = try a.branchConditionPlaceholder(.lo);
            const vec_loop = a.position();
            try a.emit32(0x3cc1_0400 | (2 << 5) | 0); // LDR Q0, [x2], #16
            if (elem == .f32) {
                // Separate FMUL + FADD (never fused FMLA) for bit-exact JS rounding!
                try a.emit32(0x6e20_dc00 | (2 << 16) | (0 << 5) | 0); // FMUL V0.4S, V0.4S, V2.4S
                try a.emit32(0x4e20_d400 | (3 << 16) | (0 << 5) | 0); // FADD V0.4S, V0.4S, V3.4S
            } else {
                try a.emit32(0x6e60_dc00 | (2 << 16) | (0 << 5) | 0); // FMUL V0.2D, V0.2D, V2.2D
                try a.emit32(0x4e60_d400 | (3 << 16) | (0 << 5) | 0); // FADD V0.2D, V0.2D, V3.2D
            }
            try a.emit32(0x3c81_0400 | (1 << 5) | 0); // STR Q0, [x1], #16
            try a.subtractImmediate64(4, 4, lanes);
            try a.compareImmediate64(4, lanes);
            const back_vec = try a.branchConditionPlaceholder(.hs);
            try a.patchConditionBranch(back_vec, vec_loop);
            try a.patchConditionBranch(skip_vec, a.position());

            const skip_tail = try a.branchZero64Placeholder(4);
            const tail_loop = a.position();
            if (elem == .f32) {
                try a.emit32(0xbc40_4400 | (2 << 5) | 0); // LDR S0, [x2], #4
                try a.emit32(0x1e20_0800 | (2 << 16) | (0 << 5) | 0); // FMUL S0, S0, S2
                try a.emit32(0x1e20_2800 | (3 << 16) | (0 << 5) | 0); // FADD S0, S0, S3
                try a.emit32(0xbc00_4400 | (1 << 5) | 0); // STR S0, [x1], #4
            } else {
                try a.emit32(0xfc40_8400 | (2 << 5) | 0); // LDR D0, [x2], #8
                try a.emit32(0x1e60_0800 | (2 << 16) | (0 << 5) | 0); // FMUL D0, D0, D2
                try a.emit32(0x1e60_2800 | (3 << 16) | (0 << 5) | 0); // FADD D0, D0, D3
                try a.emit32(0xfc00_8400 | (1 << 5) | 0); // STR D0, [x1], #8
            }
            try a.subtractImmediateSetFlags64(4, 4, 1);
            const back_tail = try a.branchConditionPlaceholder(.ne);
            try a.patchConditionBranch(back_tail, tail_loop);
            try a.patchCompareBranch(skip_tail, a.position());
        },
        .sum_i32 => {
            // v0 = 0 (4-lane wrapping i32 accumulator)
            try a.emit32(0x6e20_1c00 | (0 << 16) | (0 << 5) | 0); // EOR V0.16B, V0.16B, V0.16B
            try a.compareImmediate64(4, 4);
            const skip_vec = try a.branchConditionPlaceholder(.lo);
            const vec_loop = a.position();
            try a.emit32(0x3cc1_0400 | (2 << 5) | 1); // LDR Q1, [x2], #16
            try a.emit32(0x4ea0_8400 | (1 << 16) | (0 << 5) | 0); // ADD V0.4S, V0.4S, V1.4S
            try a.subtractImmediate64(4, 4, 4);
            try a.compareImmediate64(4, 4);
            const back_vec = try a.branchConditionPlaceholder(.hs);
            try a.patchConditionBranch(back_vec, vec_loop);
            try a.patchConditionBranch(skip_vec, a.position());

            // Horizontal sum across 4 lanes: ADDV S0, V0.4S; UMOV W9, V0.S[0]
            try a.emit32(0x4eb1_b800 | (0 << 5) | 0);
            try a.emit32(0x0e04_3c00 | (0 << 5) | 9);

            const skip_tail = try a.branchZero64Placeholder(4);
            const tail_loop = a.position();
            try a.emit32(0xb840_4400 | (2 << 5) | 10); // LDR W10, [x2], #4
            try a.emit32(0x0b00_0000 | (10 << 16) | (9 << 5) | 9); // ADD W9, W9, W10
            try a.subtractImmediateSetFlags64(4, 4, 1);
            const back_tail = try a.branchConditionPlaceholder(.ne);
            try a.patchConditionBranch(back_tail, tail_loop);
            try a.patchCompareBranch(skip_tail, a.position());

            try a.store64(9, 0, @offsetOf(KernelArgs, "out_result"));
        },
        .sum_i64 => {
            try a.emit32(0x6e20_1c00 | (0 << 16) | (0 << 5) | 0); // EOR V0.16B, V0.16B, V0.16B
            try a.compareImmediate64(4, 2);
            const skip_vec = try a.branchConditionPlaceholder(.lo);
            const vec_loop = a.position();
            try a.emit32(0x3cc1_0400 | (2 << 5) | 1); // LDR Q1, [x2], #16
            try a.emit32(0x4ee0_8400 | (1 << 16) | (0 << 5) | 0); // ADD V0.2D, V0.2D, V1.2D
            try a.subtractImmediate64(4, 4, 2);
            try a.compareImmediate64(4, 2);
            const back_vec = try a.branchConditionPlaceholder(.hs);
            try a.patchConditionBranch(back_vec, vec_loop);
            try a.patchConditionBranch(skip_vec, a.position());

            // ADDP D0, V0.2D; FMOV X9, D0
            try a.emit32(0x5ef1_b800 | (0 << 5) | 0);
            try a.emit32(0x9e66_0000 | (0 << 5) | 9);

            const skip_tail = try a.branchZero64Placeholder(4);
            const tail_loop = a.position();
            try a.emit32(0xf840_8400 | (2 << 5) | 10); // LDR X10, [x2], #8
            try a.emit32(0x8b00_0000 | (10 << 16) | (9 << 5) | 9); // ADD X9, X9, X10
            try a.subtractImmediateSetFlags64(4, 4, 1);
            const back_tail = try a.branchConditionPlaceholder(.ne);
            try a.patchConditionBranch(back_tail, tail_loop);
            try a.patchCompareBranch(skip_tail, a.position());

            try a.store64(9, 0, @offsetOf(KernelArgs, "out_result"));
        },
        .dot_i32 => {
            try a.emit32(0x6e20_1c00 | (0 << 16) | (0 << 5) | 0); // EOR V0.16B, V0.16B, V0.16B
            try a.compareImmediate64(4, 4);
            const skip_vec = try a.branchConditionPlaceholder(.lo);
            const vec_loop = a.position();
            try a.emit32(0x3cc1_0400 | (2 << 5) | 1); // LDR Q1, [x2], #16
            try a.emit32(0x3cc1_0400 | (3 << 5) | 2); // LDR Q2, [x3], #16
            try a.emit32(0x4ea0_9400 | (2 << 16) | (1 << 5) | 0); // MLA V0.4S, V1.4S, V2.4S
            try a.subtractImmediate64(4, 4, 4);
            try a.compareImmediate64(4, 4);
            const back_vec = try a.branchConditionPlaceholder(.hs);
            try a.patchConditionBranch(back_vec, vec_loop);
            try a.patchConditionBranch(skip_vec, a.position());

            // ADDV S0, V0.4S; UMOV W9, V0.S[0]
            try a.emit32(0x4eb1_b800 | (0 << 5) | 0);
            try a.emit32(0x0e04_3c00 | (0 << 5) | 9);

            const skip_tail = try a.branchZero64Placeholder(4);
            const tail_loop = a.position();
            try a.emit32(0xb840_4400 | (2 << 5) | 10); // LDR W10, [x2], #4
            try a.emit32(0xb840_4400 | (3 << 5) | 11); // LDR W11, [x3], #4
            // MADD W9, W10, W11, W9: 0x1b00_0000 | (11<<16) | (9<<10) | (10<<5) | 9
            try a.emit32(0x1b00_0000 | (11 << 16) | (9 << 10) | (10 << 5) | 9);
            try a.subtractImmediateSetFlags64(4, 4, 1);
            const back_tail = try a.branchConditionPlaceholder(.ne);
            try a.patchConditionBranch(back_tail, tail_loop);
            try a.patchCompareBranch(skip_tail, a.position());

            try a.store64(9, 0, @offsetOf(KernelArgs, "out_result"));
        },
        .min_i32, .max_i32, .min_u32, .max_u32 => {
            const identity: u32 = switch (op) {
                .min_i32 => @bitCast(@as(i32, std.math.maxInt(i32))),
                .max_i32 => @bitCast(@as(i32, std.math.minInt(i32))),
                .min_u32 => std.math.maxInt(u32),
                .max_u32 => 0,
                else => unreachable,
            };
            try a.movImmediate32(9, @truncate(identity));
            const hi16: u16 = @truncate(identity >> 16);
            if (hi16 != 0) try a.emit32(0x72a0_0000 | (@as(u32, hi16) << 5) | 9); // MOVK W9, #hi16, LSL #16
            try a.emit32(0x4e04_0c00 | (9 << 5) | 0); // DUP V0.4S, W9
            try a.compareImmediate64(4, 4);
            const skip_vec = try a.branchConditionPlaceholder(.lo);
            const vec_loop = a.position();
            try a.emit32(0x3cc1_0400 | (2 << 5) | 1); // LDR Q1, [x2], #16
            const mm_vec_op: u32 = switch (op) {
                .min_i32 => 0x4ea0_6c00, // SMIN V0.4S, V0.4S, V1.4S
                .max_i32 => 0x4ea0_6400, // SMAX V0.4S, V0.4S, V1.4S
                .min_u32 => 0x6ea0_6c00, // UMIN V0.4S, V0.4S, V1.4S
                .max_u32 => 0x6ea0_6400, // UMAX V0.4S, V0.4S, V1.4S
                else => unreachable,
            };
            try a.emit32(mm_vec_op | (1 << 16) | (0 << 5) | 0);
            try a.subtractImmediate64(4, 4, 4);
            try a.compareImmediate64(4, 4);
            const back_vec = try a.branchConditionPlaceholder(.hs);
            try a.patchConditionBranch(back_vec, vec_loop);
            try a.patchConditionBranch(skip_vec, a.position());

            // Across-lanes reduction -> W9
            const mm_across: u32 = switch (op) {
                .min_i32 => 0x4eb1_a800, // SMINV S0, V0.4S
                .max_i32 => 0x4eb0_a800, // SMAXV S0, V0.4S
                .min_u32 => 0x6eb1_a800, // UMINV S0, V0.4S
                .max_u32 => 0x6eb0_a800, // UMAXV S0, V0.4S
                else => unreachable,
            };
            try a.emit32(mm_across | (0 << 5) | 0);
            try a.emit32(0x0e04_3c00 | (0 << 5) | 9); // UMOV W9, V0.S[0]

            const skip_tail = try a.branchZero64Placeholder(4);
            const tail_loop = a.position();
            try a.emit32(0xb840_4400 | (2 << 5) | 10); // LDR W10, [x2], #4
            try a.emit32(0x6b00_001f | (9 << 16) | (10 << 5)); // CMP W10, W9
            const csel_cond: u32 = switch (op) {
                .min_i32 => 0b1011, // LT
                .max_i32 => 0b1100, // GT
                .min_u32 => 0b0011, // LO
                .max_u32 => 0b1000, // HI
                else => unreachable,
            };
            try a.emit32(0x1a89_0149 | (csel_cond << 12)); // CSEL W9, W10, W9, cond
            try a.subtractImmediateSetFlags64(4, 4, 1);
            const back_tail = try a.branchConditionPlaceholder(.ne);
            try a.patchConditionBranch(back_tail, tail_loop);
            try a.patchCompareBranch(skip_tail, a.position());

            try a.store64(9, 0, @offsetOf(KernelArgs, "out_result"));
        },
    }

    if (zero_len_branch) |zb| try a.patchCompareBranch(zb, a.position());
    try a.movImmediate32(0, @intCast(@intFromEnum(Status.ok)));
    try ret_branches.emit(&a);

    if (empty_minmax_branch) |eb| {
        try a.patchCompareBranch(eb, a.position());
        try a.movImmediate32(0, @intCast(@intFromEnum(Status.fallback_empty)));
        try ret_branches.emit(&a);
    }

    // Cold guard bailout stubs:
    if (trap_detached.items.len > 0) {
        const pos = a.position();
        for (trap_detached.items) |br| try a.patchConditionBranch(br, pos);
        try a.movImmediate32(0, @intCast(@intFromEnum(Status.trap_detached)));
        try ret_branches.emit(&a);
    }
    if (fallback_scalar.items.len > 0) {
        const pos = a.position();
        for (fallback_scalar.items) |br| try a.patchConditionBranch(br, pos);
        try a.movImmediate32(0, @intCast(@intFromEnum(Status.fallback_scalar)));
        try ret_branches.emit(&a);
    }
    if (trap_oob.items.len > 0) {
        const pos = a.position();
        for (trap_oob.items) |br| try a.patchConditionBranch(br, pos);
        try a.movImmediate32(0, @intCast(@intFromEnum(Status.trap_out_of_bounds)));
        try ret_branches.emit(&a);
    }
    if (fallback_overlap.items.len > 0) {
        const pos = a.position();
        for (fallback_overlap.items) |br| try a.patchConditionBranch(br, pos);
        try a.movImmediate32(0, @intCast(@intFromEnum(Status.fallback_overlap)));
        try ret_branches.emit(&a);
    }

    try ret_branches.patchAll(&a, a.position());
    try a.ret();

    const code = try allocator.dupe(u8, a.bytes());
    errdefer allocator.free(code);
    const out = CompiledKernel{
        .allocator = allocator,
        .op = op,
        .elem = elem,
        .abi = abi,
        .mitigations = mitigations,
        .unwind = .aarch64_leaf,
        .code = code,
    };
    try out.envelope().verify();
    return out;
}

// ===========================================================================
// x86-64 SSE2/SSE4.1 Backend (UnwindPlan.x86_64_frame_pointer, saved_gpr=0)
// ===========================================================================
// Strictly volatile registers on BOTH SysV (`linux_x86_64`, `darwin_x86_64`)
// and Win64 (`windows_x86_64`):
//   r11 : *KernelArgs (copied from `rdi` on SysV or `rcx` on Win64)
//   r8  : dst ptr
//   r9  : src_a ptr
//   r10 : src_b ptr
//   rcx : remaining element count `len`
//   rdx : total_bytes (len << shift)
//   rax : scratch / return status
//   xmm0..xmm3 : volatile 128-bit SIMD regs (volatile on BOTH SysV & Win64!)

fn argMem(comptime field: []const u8) x86_64.Mem {
    return x86_64.Mem.baseDisp(.r11, @intCast(@offsetOf(KernelArgs, field)));
}

fn emitX64BoundsGuard(
    asm_: *x86_64.Assembler,
    comptime field: []const u8,
    shift: u3,
    trap_oob: *std.ArrayListUnmanaged(usize),
    alloc: std.mem.Allocator,
) !void {
    try asm_.load64(.rax, argMem(field));
    if (shift != 0) try asm_.shiftImm64(.shr, .rax, shift);
    try asm_.aluReg64(.cmp, .rcx, .rax); // cmp len, max_elems
    try trap_oob.append(alloc, try asm_.jccPlaceholder(.a));
}

fn emitX64OverlapGuard(
    asm_: *x86_64.Assembler,
    src_reg: x86_64.Reg,
    overlap_branches: *std.ArrayListUnmanaged(usize),
    alloc: std.mem.Allocator,
) !void {
    try asm_.movReg64(.rax, .r8); // dst
    try asm_.aluReg64(.sub, .rax, src_reg); // rax = dst - src
    const same = try asm_.jccPlaceholder(.e);
    const non_neg = try asm_.jccPlaceholder(.ae);
    try asm_.neg64(.rax);
    try asm_.patchRel32(non_neg, asm_.position());
    try asm_.aluReg64(.cmp, .rax, .rdx); // cmp |dst - src|, total_bytes
    try overlap_branches.append(alloc, try asm_.jccPlaceholder(.b));
    try asm_.patchRel32(same, asm_.position());
}

fn compileX86_64(
    allocator: std.mem.Allocator,
    op: KernelOp,
    elem: ElementKind,
    abi: TargetAbi,
    mitigations: MitigationPolicy,
) CompileError!CompiledKernel {
    var asm_ = try x86_64.Assembler.initDynamic(allocator, 256);
    defer asm_.deinit();

    var ret_branches = x86_64.ReturnBranches.init(allocator);
    defer ret_branches.deinit();
    var trap_detached: std.ArrayListUnmanaged(usize) = .empty;
    defer trap_detached.deinit(allocator);
    var trap_oob: std.ArrayListUnmanaged(usize) = .empty;
    defer trap_oob.deinit(allocator);
    var fallback_scalar: std.ArrayListUnmanaged(usize) = .empty;
    defer fallback_scalar.deinit(allocator);
    var fallback_overlap: std.ArrayListUnmanaged(usize) = .empty;
    defer fallback_overlap.deinit(allocator);

    if (mitigations.x86_cet_ibt) try asm_.endbr64();
    try asm_.pushReg(.rbp);
    try asm_.movReg64(.rbp, .rsp);

    const arg0: x86_64.Reg = if (abi == .windows_x86_64) .rcx else .rdi;
    try asm_.movReg64(.r11, arg0);

    // Check flags: detached (bit 0), shared_strict_atomic (bit 1).
    try asm_.load64(.rax, argMem("flags"));
    try asm_.aluImm64(.and_, .rax, flag_detached);
    try asm_.testReg64(.rax, .rax);
    try trap_detached.append(allocator, try asm_.jccPlaceholder(.ne));

    try asm_.load64(.rax, argMem("flags"));
    try asm_.aluImm64(.and_, .rax, flag_shared_strict_atomic);
    try asm_.testReg64(.rax, .rax);
    try fallback_scalar.append(allocator, try asm_.jccPlaceholder(.ne));

    try asm_.load64(.r8, argMem("dst"));
    try asm_.load64(.r9, argMem("src_a"));
    try asm_.load64(.r10, argMem("src_b"));
    try asm_.load64(.rcx, argMem("len"));

    const shift = elem.log2Width();
    const writes_dst = !op.isReduction();
    const reads_a = op != .fill;
    const reads_b = op.readsB();

    if (writes_dst) try emitX64BoundsGuard(&asm_, "dst_byte_len", shift, &trap_oob, allocator);
    if (reads_a) try emitX64BoundsGuard(&asm_, "src_a_byte_len", shift, &trap_oob, allocator);
    if (reads_b) try emitX64BoundsGuard(&asm_, "src_b_byte_len", shift, &trap_oob, allocator);

    var zero_len_branch: ?usize = null;
    var empty_minmax_branch: ?usize = null;
    if (!op.isReduction()) {
        try asm_.testReg64(.rcx, .rcx);
        zero_len_branch = try asm_.jccPlaceholder(.e);
    } else if (op == .min_i32 or op == .max_i32 or op == .min_u32 or op == .max_u32) {
        // Zero-length min/max has no identity element; return distinct fallback_empty (#190).
        try asm_.testReg64(.rcx, .rcx);
        empty_minmax_branch = try asm_.jccPlaceholder(.e);
    }

    // Null-pointer guards when len > 0 (after zero-length early exits).
    try asm_.testReg64(.rcx, .rcx);
    const skip_null_chk = try asm_.jccPlaceholder(.e);
    if (writes_dst) {
        try asm_.testReg64(.r8, .r8);
        try trap_oob.append(allocator, try asm_.jccPlaceholder(.e));
    }
    if (reads_a) {
        try asm_.testReg64(.r9, .r9);
        try trap_oob.append(allocator, try asm_.jccPlaceholder(.e));
    }
    if (reads_b) {
        try asm_.testReg64(.r10, .r10);
        try trap_oob.append(allocator, try asm_.jccPlaceholder(.e));
    }
    try asm_.patchRel32(skip_null_chk, asm_.position());

    // rdx = total_bytes = len << shift
    try asm_.movReg64(.rdx, .rcx);
    if (shift != 0) try asm_.shiftImm64(.shl, .rdx, shift);

    if (writes_dst and reads_a) try emitX64OverlapGuard(&asm_, .r9, &fallback_overlap, allocator);
    if (writes_dst and reads_b) try emitX64OverlapGuard(&asm_, .r10, &fallback_overlap, allocator);

    const lanes: i32 = elem.vectorLanes128();

    switch (op) {
        .fill => {
            try asm_.load64(.rax, argMem("imm0"));
            switch (elem.byteWidth()) {
                1 => {
                    // Pure baseline SSE2 byte broadcast (avoids SSSE3 `pshufb`, #189).
                    try asm_.aluImm32(.and_, .rax, 0xff);
                    try asm_.movReg32(.rdx, .rax);
                    try asm_.shiftImm64(.shl, .rdx, 8);
                    try asm_.aluReg32(.or_, .rax, .rdx);
                    try asm_.movdFromGpr(.xmm0, .rax);
                    try asm_.pshuflw(.xmm0, .xmm0, 0);
                    try asm_.pshufd(.xmm0, .xmm0, 0);
                },
                2 => {
                    try asm_.movdFromGpr(.xmm0, .rax);
                    try asm_.pshuflw(.xmm0, .xmm0, 0);
                    try asm_.pshufd(.xmm0, .xmm0, 0);
                },
                4 => {
                    try asm_.movdFromGpr(.xmm0, .rax);
                    try asm_.pshufd(.xmm0, .xmm0, 0);
                },
                8 => {
                    try asm_.movqFromGpr(.xmm0, .rax);
                    try asm_.punpcklqdq(.xmm0, .xmm0);
                },
                else => unreachable,
            }
            try asm_.aluImm64(.cmp, .rcx, lanes);
            const skip_vec = try asm_.jccPlaceholder(.b);
            const vec_loop = asm_.position();
            try asm_.storeDqu(x86_64.Mem.baseDisp(.r8, 0), .xmm0);
            try asm_.aluImm64(.add, .r8, 16);
            try asm_.aluImm64(.sub, .rcx, lanes);
            try asm_.aluImm64(.cmp, .rcx, lanes);
            const back_vec = try asm_.jccPlaceholder(.ae);
            try asm_.patchRel32(back_vec, vec_loop);
            try asm_.patchRel32(skip_vec, asm_.position());

            try asm_.testReg64(.rcx, .rcx);
            const skip_tail = try asm_.jccPlaceholder(.e);
            const tail_loop = asm_.position();
            switch (elem.byteWidth()) {
                1 => try asm_.store8(x86_64.Mem.baseDisp(.r8, 0), .rax),
                2 => try asm_.store16(x86_64.Mem.baseDisp(.r8, 0), .rax),
                4 => try asm_.store32(x86_64.Mem.baseDisp(.r8, 0), .rax),
                8 => try asm_.store64(x86_64.Mem.baseDisp(.r8, 0), .rax),
                else => unreachable,
            }
            try asm_.aluImm64(.add, .r8, elem.byteWidth());
            try asm_.aluImm64(.sub, .rcx, 1);
            const back_tail = try asm_.jccPlaceholder(.ne);
            try asm_.patchRel32(back_tail, tail_loop);
            try asm_.patchRel32(skip_tail, asm_.position());
        },
        .copy => {
            try asm_.aluImm64(.cmp, .rdx, 16);
            const skip_vec = try asm_.jccPlaceholder(.b);
            const vec_loop = asm_.position();
            try asm_.loadDqu(.xmm0, x86_64.Mem.baseDisp(.r9, 0));
            try asm_.storeDqu(x86_64.Mem.baseDisp(.r8, 0), .xmm0);
            try asm_.aluImm64(.add, .r9, 16);
            try asm_.aluImm64(.add, .r8, 16);
            try asm_.aluImm64(.sub, .rdx, 16);
            try asm_.aluImm64(.cmp, .rdx, 16);
            const back_vec = try asm_.jccPlaceholder(.ae);
            try asm_.patchRel32(back_vec, vec_loop);
            try asm_.patchRel32(skip_vec, asm_.position());

            try asm_.testReg64(.rdx, .rdx);
            const skip_tail = try asm_.jccPlaceholder(.e);
            const tail_loop = asm_.position();
            try asm_.load8ZeroExt(.rax, x86_64.Mem.baseDisp(.r9, 0));
            try asm_.store8(x86_64.Mem.baseDisp(.r8, 0), .rax);
            try asm_.aluImm64(.add, .r9, 1);
            try asm_.aluImm64(.add, .r8, 1);
            try asm_.aluImm64(.sub, .rdx, 1);
            const back_tail = try asm_.jccPlaceholder(.ne);
            try asm_.patchRel32(back_tail, tail_loop);
            try asm_.patchRel32(skip_tail, asm_.position());
        },
        .add_vec, .sub_vec, .mul_vec => {
            try asm_.aluImm64(.cmp, .rcx, lanes);
            const skip_vec = try asm_.jccPlaceholder(.b);
            const vec_loop = asm_.position();
            try asm_.loadDqu(.xmm0, x86_64.Mem.baseDisp(.r9, 0));
            try asm_.loadDqu(.xmm1, x86_64.Mem.baseDisp(.r10, 0));
            switch (elem) {
                .i32 => switch (op) {
                    .add_vec => try asm_.paddd(.xmm0, .xmm1),
                    .sub_vec => try asm_.psubd(.xmm0, .xmm1),
                    .mul_vec => try asm_.pmulld(.xmm0, .xmm1),
                    else => unreachable,
                },
                .f32 => switch (op) {
                    .add_vec => try asm_.addps(.xmm0, .xmm1),
                    .sub_vec => try asm_.subps(.xmm0, .xmm1),
                    .mul_vec => try asm_.mulps(.xmm0, .xmm1),
                    else => unreachable,
                },
                .f64 => switch (op) {
                    .add_vec => try asm_.addpd(.xmm0, .xmm1),
                    .sub_vec => try asm_.subpd(.xmm0, .xmm1),
                    .mul_vec => try asm_.mulpd(.xmm0, .xmm1),
                    else => unreachable,
                },
                .bigint64, .biguint64 => switch (op) {
                    .add_vec => try asm_.paddq(.xmm0, .xmm1),
                    .sub_vec => try asm_.psubq(.xmm0, .xmm1),
                    else => unreachable,
                },
                else => unreachable,
            }
            try asm_.storeDqu(x86_64.Mem.baseDisp(.r8, 0), .xmm0);
            try asm_.aluImm64(.add, .r9, 16);
            try asm_.aluImm64(.add, .r10, 16);
            try asm_.aluImm64(.add, .r8, 16);
            try asm_.aluImm64(.sub, .rcx, lanes);
            try asm_.aluImm64(.cmp, .rcx, lanes);
            const back_vec = try asm_.jccPlaceholder(.ae);
            try asm_.patchRel32(back_vec, vec_loop);
            try asm_.patchRel32(skip_vec, asm_.position());

            try asm_.testReg64(.rcx, .rcx);
            const skip_tail = try asm_.jccPlaceholder(.e);
            const tail_loop = asm_.position();
            switch (elem) {
                .i32 => {
                    try asm_.load32(.rax, x86_64.Mem.baseDisp(.r9, 0));
                    try asm_.load32(.rdx, x86_64.Mem.baseDisp(.r10, 0));
                    switch (op) {
                        .add_vec => try asm_.aluReg32(.add, .rax, .rdx),
                        .sub_vec => try asm_.aluReg32(.sub, .rax, .rdx),
                        .mul_vec => try asm_.imulReg32(.rax, .rdx),
                        else => unreachable,
                    }
                    try asm_.store32(x86_64.Mem.baseDisp(.r8, 0), .rax);
                },
                .f32 => {
                    try asm_.loadSs(.xmm0, x86_64.Mem.baseDisp(.r9, 0));
                    try asm_.loadSs(.xmm1, x86_64.Mem.baseDisp(.r10, 0));
                    switch (op) {
                        .add_vec => try asm_.addss(.xmm0, .xmm1),
                        .sub_vec => try asm_.subss(.xmm0, .xmm1),
                        .mul_vec => try asm_.mulss(.xmm0, .xmm1),
                        else => unreachable,
                    }
                    try asm_.storeSs(x86_64.Mem.baseDisp(.r8, 0), .xmm0);
                },
                .f64 => {
                    try asm_.loadSd(.xmm0, x86_64.Mem.baseDisp(.r9, 0));
                    try asm_.loadSd(.xmm1, x86_64.Mem.baseDisp(.r10, 0));
                    switch (op) {
                        .add_vec => try asm_.addsd(.xmm0, .xmm1),
                        .sub_vec => try asm_.subsd(.xmm0, .xmm1),
                        .mul_vec => try asm_.mulsd(.xmm0, .xmm1),
                        else => unreachable,
                    }
                    try asm_.storeSd(x86_64.Mem.baseDisp(.r8, 0), .xmm0);
                },
                .bigint64, .biguint64 => {
                    try asm_.load64(.rax, x86_64.Mem.baseDisp(.r9, 0));
                    try asm_.load64(.rdx, x86_64.Mem.baseDisp(.r10, 0));
                    switch (op) {
                        .add_vec => try asm_.aluReg64(.add, .rax, .rdx),
                        .sub_vec => try asm_.aluReg64(.sub, .rax, .rdx),
                        else => unreachable,
                    }
                    try asm_.store64(x86_64.Mem.baseDisp(.r8, 0), .rax);
                },
                else => unreachable,
            }
            try asm_.aluImm64(.add, .r9, elem.byteWidth());
            try asm_.aluImm64(.add, .r10, elem.byteWidth());
            try asm_.aluImm64(.add, .r8, elem.byteWidth());
            try asm_.aluImm64(.sub, .rcx, 1);
            const back_tail = try asm_.jccPlaceholder(.ne);
            try asm_.patchRel32(back_tail, tail_loop);
            try asm_.patchRel32(skip_tail, asm_.position());
        },
        .add_clamped, .sub_clamped => {
            try asm_.aluImm64(.cmp, .rcx, 16);
            const skip_vec = try asm_.jccPlaceholder(.b);
            const vec_loop = asm_.position();
            try asm_.loadDqu(.xmm0, x86_64.Mem.baseDisp(.r9, 0));
            try asm_.loadDqu(.xmm1, x86_64.Mem.baseDisp(.r10, 0));
            if (op == .add_clamped) try asm_.paddusb(.xmm0, .xmm1) else try asm_.psubusb(.xmm0, .xmm1);
            try asm_.storeDqu(x86_64.Mem.baseDisp(.r8, 0), .xmm0);
            try asm_.aluImm64(.add, .r9, 16);
            try asm_.aluImm64(.add, .r10, 16);
            try asm_.aluImm64(.add, .r8, 16);
            try asm_.aluImm64(.sub, .rcx, 16);
            try asm_.aluImm64(.cmp, .rcx, 16);
            const back_vec = try asm_.jccPlaceholder(.ae);
            try asm_.patchRel32(back_vec, vec_loop);
            try asm_.patchRel32(skip_vec, asm_.position());

            try asm_.testReg64(.rcx, .rcx);
            const skip_tail = try asm_.jccPlaceholder(.e);
            const tail_loop = asm_.position();
            try asm_.load8ZeroExt(.rax, x86_64.Mem.baseDisp(.r9, 0));
            try asm_.load8ZeroExt(.rdx, x86_64.Mem.baseDisp(.r10, 0));
            if (op == .add_clamped) {
                try asm_.aluReg32(.add, .rax, .rdx);
                try asm_.movImm32(.rdx, 255);
                try asm_.aluImm64(.cmp, .rax, 255);
                try asm_.cmovcc64(.a, .rax, .rdx);
            } else {
                // Clamp `a - b` (a, b in 0..255) to 0 without clobbering `.r11`
                // (`*KernelArgs` base register): `sub` produces a signed value in
                // [-255, 255], then zero `.rdx` and cmovl when negative.
                try asm_.aluReg64(.sub, .rax, .rdx);
                try asm_.movImm32(.rdx, 0);
                try asm_.testReg64(.rax, .rax);
                try asm_.cmovcc64(.l, .rax, .rdx);
            }
            try asm_.store8(x86_64.Mem.baseDisp(.r8, 0), .rax);
            try asm_.aluImm64(.add, .r9, 1);
            try asm_.aluImm64(.add, .r10, 1);
            try asm_.aluImm64(.add, .r8, 1);
            try asm_.aluImm64(.sub, .rcx, 1);
            const back_tail = try asm_.jccPlaceholder(.ne);
            try asm_.patchRel32(back_tail, tail_loop);
            try asm_.patchRel32(skip_tail, asm_.position());
        },
        .bit_and, .bit_or, .bit_xor => {
            try asm_.aluImm64(.cmp, .rdx, 16);
            const skip_vec = try asm_.jccPlaceholder(.b);
            const vec_loop = asm_.position();
            try asm_.loadDqu(.xmm0, x86_64.Mem.baseDisp(.r9, 0));
            try asm_.loadDqu(.xmm1, x86_64.Mem.baseDisp(.r10, 0));
            switch (op) {
                .bit_and => try asm_.pand(.xmm0, .xmm1),
                .bit_or => try asm_.por(.xmm0, .xmm1),
                .bit_xor => try asm_.pxor(.xmm0, .xmm1),
                else => unreachable,
            }
            try asm_.storeDqu(x86_64.Mem.baseDisp(.r8, 0), .xmm0);
            try asm_.aluImm64(.add, .r9, 16);
            try asm_.aluImm64(.add, .r10, 16);
            try asm_.aluImm64(.add, .r8, 16);
            try asm_.aluImm64(.sub, .rdx, 16);
            try asm_.aluImm64(.cmp, .rdx, 16);
            const back_vec = try asm_.jccPlaceholder(.ae);
            try asm_.patchRel32(back_vec, vec_loop);
            try asm_.patchRel32(skip_vec, asm_.position());

            try asm_.testReg64(.rdx, .rdx);
            const skip_tail = try asm_.jccPlaceholder(.e);
            const tail_loop = asm_.position();
            try asm_.load8ZeroExt(.rax, x86_64.Mem.baseDisp(.r9, 0));
            try asm_.load8ZeroExt(.rcx, x86_64.Mem.baseDisp(.r10, 0));
            switch (op) {
                .bit_and => try asm_.aluReg32(.and_, .rax, .rcx),
                .bit_or => try asm_.aluReg32(.or_, .rax, .rcx),
                .bit_xor => try asm_.aluReg32(.xor_, .rax, .rcx),
                else => unreachable,
            }
            try asm_.store8(x86_64.Mem.baseDisp(.r8, 0), .rax);
            try asm_.aluImm64(.add, .r9, 1);
            try asm_.aluImm64(.add, .r10, 1);
            try asm_.aluImm64(.add, .r8, 1);
            try asm_.aluImm64(.sub, .rdx, 1);
            const back_tail = try asm_.jccPlaceholder(.ne);
            try asm_.patchRel32(back_tail, tail_loop);
            try asm_.patchRel32(skip_tail, asm_.position());
        },
        .scale_add => {
            try asm_.load64(.rax, argMem("imm0"));
            if (elem == .f32) {
                try asm_.movdFromGpr(.xmm2, .rax);
                try asm_.pshufd(.xmm2, .xmm2, 0);
                try asm_.load64(.rax, argMem("imm1"));
                try asm_.movdFromGpr(.xmm3, .rax);
                try asm_.pshufd(.xmm3, .xmm3, 0);
            } else {
                try asm_.movqFromGpr(.xmm2, .rax);
                try asm_.punpcklqdq(.xmm2, .xmm2);
                try asm_.load64(.rax, argMem("imm1"));
                try asm_.movqFromGpr(.xmm3, .rax);
                try asm_.punpcklqdq(.xmm3, .xmm3);
            }
            try asm_.aluImm64(.cmp, .rcx, lanes);
            const skip_vec = try asm_.jccPlaceholder(.b);
            const vec_loop = asm_.position();
            try asm_.loadDqu(.xmm0, x86_64.Mem.baseDisp(.r9, 0));
            if (elem == .f32) {
                try asm_.mulps(.xmm0, .xmm2);
                try asm_.addps(.xmm0, .xmm3);
            } else {
                try asm_.mulpd(.xmm0, .xmm2);
                try asm_.addpd(.xmm0, .xmm3);
            }
            try asm_.storeDqu(x86_64.Mem.baseDisp(.r8, 0), .xmm0);
            try asm_.aluImm64(.add, .r9, 16);
            try asm_.aluImm64(.add, .r8, 16);
            try asm_.aluImm64(.sub, .rcx, lanes);
            try asm_.aluImm64(.cmp, .rcx, lanes);
            const back_vec = try asm_.jccPlaceholder(.ae);
            try asm_.patchRel32(back_vec, vec_loop);
            try asm_.patchRel32(skip_vec, asm_.position());

            try asm_.testReg64(.rcx, .rcx);
            const skip_tail = try asm_.jccPlaceholder(.e);
            const tail_loop = asm_.position();
            if (elem == .f32) {
                try asm_.loadSs(.xmm0, x86_64.Mem.baseDisp(.r9, 0));
                try asm_.mulss(.xmm0, .xmm2);
                try asm_.addss(.xmm0, .xmm3);
                try asm_.storeSs(x86_64.Mem.baseDisp(.r8, 0), .xmm0);
            } else {
                try asm_.loadSd(.xmm0, x86_64.Mem.baseDisp(.r9, 0));
                try asm_.mulsd(.xmm0, .xmm2);
                try asm_.addsd(.xmm0, .xmm3);
                try asm_.storeSd(x86_64.Mem.baseDisp(.r8, 0), .xmm0);
            }
            try asm_.aluImm64(.add, .r9, elem.byteWidth());
            try asm_.aluImm64(.add, .r8, elem.byteWidth());
            try asm_.aluImm64(.sub, .rcx, 1);
            const back_tail = try asm_.jccPlaceholder(.ne);
            try asm_.patchRel32(back_tail, tail_loop);
            try asm_.patchRel32(skip_tail, asm_.position());
        },
        .sum_i32 => {
            try asm_.pxor(.xmm0, .xmm0);
            try asm_.aluImm64(.cmp, .rcx, 4);
            const skip_vec = try asm_.jccPlaceholder(.b);
            const vec_loop = asm_.position();
            try asm_.loadDqu(.xmm1, x86_64.Mem.baseDisp(.r9, 0));
            try asm_.paddd(.xmm0, .xmm1);
            try asm_.aluImm64(.add, .r9, 16);
            try asm_.aluImm64(.sub, .rcx, 4);
            try asm_.aluImm64(.cmp, .rcx, 4);
            const back_vec = try asm_.jccPlaceholder(.ae);
            try asm_.patchRel32(back_vec, vec_loop);
            try asm_.patchRel32(skip_vec, asm_.position());

            // Horizontal 4-lane i32 reduction: [a,b,c,d] -> [a+c, b+d, ...] -> a+b+c+d
            try asm_.movdqa(.xmm1, .xmm0);
            try asm_.psrldqImm(.xmm1, 8);
            try asm_.paddd(.xmm0, .xmm1);
            try asm_.movdqa(.xmm1, .xmm0);
            try asm_.psrldqImm(.xmm1, 4);
            try asm_.paddd(.xmm0, .xmm1);
            try asm_.movdToGpr(.rax, .xmm0);

            try asm_.testReg64(.rcx, .rcx);
            const skip_tail = try asm_.jccPlaceholder(.e);
            const tail_loop = asm_.position();
            try asm_.load32(.rdx, x86_64.Mem.baseDisp(.r9, 0));
            try asm_.aluReg32(.add, .rax, .rdx);
            try asm_.aluImm64(.add, .r9, 4);
            try asm_.aluImm64(.sub, .rcx, 1);
            const back_tail = try asm_.jccPlaceholder(.ne);
            try asm_.patchRel32(back_tail, tail_loop);
            try asm_.patchRel32(skip_tail, asm_.position());

            try asm_.store64(argMem("out_result"), .rax);
        },
        .sum_i64 => {
            try asm_.pxor(.xmm0, .xmm0);
            try asm_.aluImm64(.cmp, .rcx, 2);
            const skip_vec = try asm_.jccPlaceholder(.b);
            const vec_loop = asm_.position();
            try asm_.loadDqu(.xmm1, x86_64.Mem.baseDisp(.r9, 0));
            try asm_.paddq(.xmm0, .xmm1);
            try asm_.aluImm64(.add, .r9, 16);
            try asm_.aluImm64(.sub, .rcx, 2);
            try asm_.aluImm64(.cmp, .rcx, 2);
            const back_vec = try asm_.jccPlaceholder(.ae);
            try asm_.patchRel32(back_vec, vec_loop);
            try asm_.patchRel32(skip_vec, asm_.position());

            try asm_.movdqa(.xmm1, .xmm0);
            try asm_.psrldqImm(.xmm1, 8);
            try asm_.paddq(.xmm0, .xmm1);
            try asm_.movqToGpr(.rax, .xmm0);

            try asm_.testReg64(.rcx, .rcx);
            const skip_tail = try asm_.jccPlaceholder(.e);
            const tail_loop = asm_.position();
            try asm_.load64(.rdx, x86_64.Mem.baseDisp(.r9, 0));
            try asm_.aluReg64(.add, .rax, .rdx);
            try asm_.aluImm64(.add, .r9, 8);
            try asm_.aluImm64(.sub, .rcx, 1);
            const back_tail = try asm_.jccPlaceholder(.ne);
            try asm_.patchRel32(back_tail, tail_loop);
            try asm_.patchRel32(skip_tail, asm_.position());

            try asm_.store64(argMem("out_result"), .rax);
        },
        .dot_i32 => {
            try asm_.pxor(.xmm0, .xmm0);
            try asm_.aluImm64(.cmp, .rcx, 4);
            const skip_vec = try asm_.jccPlaceholder(.b);
            const vec_loop = asm_.position();
            try asm_.loadDqu(.xmm1, x86_64.Mem.baseDisp(.r9, 0));
            try asm_.loadDqu(.xmm2, x86_64.Mem.baseDisp(.r10, 0));
            try asm_.pmulld(.xmm1, .xmm2);
            try asm_.paddd(.xmm0, .xmm1);
            try asm_.aluImm64(.add, .r9, 16);
            try asm_.aluImm64(.add, .r10, 16);
            try asm_.aluImm64(.sub, .rcx, 4);
            try asm_.aluImm64(.cmp, .rcx, 4);
            const back_vec = try asm_.jccPlaceholder(.ae);
            try asm_.patchRel32(back_vec, vec_loop);
            try asm_.patchRel32(skip_vec, asm_.position());

            try asm_.movdqa(.xmm1, .xmm0);
            try asm_.psrldqImm(.xmm1, 8);
            try asm_.paddd(.xmm0, .xmm1);
            try asm_.movdqa(.xmm1, .xmm0);
            try asm_.psrldqImm(.xmm1, 4);
            try asm_.paddd(.xmm0, .xmm1);
            try asm_.movdToGpr(.rax, .xmm0);

            try asm_.testReg64(.rcx, .rcx);
            const skip_tail = try asm_.jccPlaceholder(.e);
            const tail_loop = asm_.position();
            try asm_.load32(.rdx, x86_64.Mem.baseDisp(.r9, 0));
            try asm_.load32(.r8, x86_64.Mem.baseDisp(.r10, 0));
            try asm_.imulReg32(.rdx, .r8);
            try asm_.aluReg32(.add, .rax, .rdx);
            try asm_.aluImm64(.add, .r9, 4);
            try asm_.aluImm64(.add, .r10, 4);
            try asm_.aluImm64(.sub, .rcx, 1);
            const back_tail = try asm_.jccPlaceholder(.ne);
            try asm_.patchRel32(back_tail, tail_loop);
            try asm_.patchRel32(skip_tail, asm_.position());

            try asm_.store64(argMem("out_result"), .rax);
        },
        .min_i32, .max_i32, .min_u32, .max_u32 => {
            const identity: u32 = switch (op) {
                .min_i32 => @bitCast(@as(i32, std.math.maxInt(i32))),
                .max_i32 => @bitCast(@as(i32, std.math.minInt(i32))),
                .min_u32 => std.math.maxInt(u32),
                .max_u32 => 0,
                else => unreachable,
            };
            try asm_.movImm32(.rax, identity);
            try asm_.movdFromGpr(.xmm0, .rax);
            try asm_.pshufd(.xmm0, .xmm0, 0);
            try asm_.aluImm64(.cmp, .rcx, 4);
            const skip_vec = try asm_.jccPlaceholder(.b);
            const vec_loop = asm_.position();
            try asm_.loadDqu(.xmm1, x86_64.Mem.baseDisp(.r9, 0));
            switch (op) {
                .min_i32 => try asm_.pminsd(.xmm0, .xmm1),
                .max_i32 => try asm_.pmaxsd(.xmm0, .xmm1),
                .min_u32 => try asm_.pminud(.xmm0, .xmm1),
                .max_u32 => try asm_.pmaxud(.xmm0, .xmm1),
                else => unreachable,
            }
            try asm_.aluImm64(.add, .r9, 16);
            try asm_.aluImm64(.sub, .rcx, 4);
            try asm_.aluImm64(.cmp, .rcx, 4);
            const back_vec = try asm_.jccPlaceholder(.ae);
            try asm_.patchRel32(back_vec, vec_loop);
            try asm_.patchRel32(skip_vec, asm_.position());

            // Horizontal 4-lane reduction -> eax
            inline for (.{ 8, 4 }) |sh| {
                try asm_.movdqa(.xmm1, .xmm0);
                try asm_.psrldqImm(.xmm1, sh);
                switch (op) {
                    .min_i32 => try asm_.pminsd(.xmm0, .xmm1),
                    .max_i32 => try asm_.pmaxsd(.xmm0, .xmm1),
                    .min_u32 => try asm_.pminud(.xmm0, .xmm1),
                    .max_u32 => try asm_.pmaxud(.xmm0, .xmm1),
                    else => unreachable,
                }
            }
            try asm_.movdToGpr(.rax, .xmm0);

            try asm_.testReg64(.rcx, .rcx);
            const skip_tail = try asm_.jccPlaceholder(.e);
            const tail_loop = asm_.position();
            try asm_.load32(.rdx, x86_64.Mem.baseDisp(.r9, 0));
            try asm_.aluReg32(.cmp, .rdx, .rax);
            const cc: x86_64.Condition = switch (op) {
                .min_i32 => .l,
                .max_i32 => .g,
                .min_u32 => .b,
                .max_u32 => .a,
                else => unreachable,
            };
            try asm_.cmovcc64(cc, .rax, .rdx);
            try asm_.aluImm64(.add, .r9, 4);
            try asm_.aluImm64(.sub, .rcx, 1);
            const back_tail = try asm_.jccPlaceholder(.ne);
            try asm_.patchRel32(back_tail, tail_loop);
            try asm_.patchRel32(skip_tail, asm_.position());

            try asm_.store64(argMem("out_result"), .rax);
        },
    }

    if (zero_len_branch) |zb| try asm_.patchRel32(zb, asm_.position());
    try asm_.movImm32(.rax, @intCast(@intFromEnum(Status.ok)));
    try ret_branches.emit(&asm_);

    if (empty_minmax_branch) |eb| {
        try asm_.patchRel32(eb, asm_.position());
        try asm_.movImm32(.rax, @intCast(@intFromEnum(Status.fallback_empty)));
        try ret_branches.emit(&asm_);
    }

    if (trap_detached.items.len > 0) {
        const pos = asm_.position();
        for (trap_detached.items) |br| try asm_.patchRel32(br, pos);
        try asm_.movImm32(.rax, @intCast(@intFromEnum(Status.trap_detached)));
        try ret_branches.emit(&asm_);
    }
    if (fallback_scalar.items.len > 0) {
        const pos = asm_.position();
        for (fallback_scalar.items) |br| try asm_.patchRel32(br, pos);
        try asm_.movImm32(.rax, @intCast(@intFromEnum(Status.fallback_scalar)));
        try ret_branches.emit(&asm_);
    }
    if (trap_oob.items.len > 0) {
        const pos = asm_.position();
        for (trap_oob.items) |br| try asm_.patchRel32(br, pos);
        try asm_.movImm32(.rax, @intCast(@intFromEnum(Status.trap_out_of_bounds)));
        try ret_branches.emit(&asm_);
    }
    if (fallback_overlap.items.len > 0) {
        const pos = asm_.position();
        for (fallback_overlap.items) |br| try asm_.patchRel32(br, pos);
        try asm_.movImm32(.rax, @intCast(@intFromEnum(Status.fallback_overlap)));
        try ret_branches.emit(&asm_);
    }

    const epilogue_offset = asm_.position();
    try ret_branches.patchAll(&asm_, epilogue_offset);
    try asm_.popReg(.rbp);
    try asm_.ret();

    const code = try allocator.dupe(u8, asm_.bytes());
    errdefer allocator.free(code);
    const out = CompiledKernel{
        .allocator = allocator,
        .op = op,
        .elem = elem,
        .abi = abi,
        .mitigations = mitigations,
        .unwind = .{ .x86_64_frame_pointer = .{
            .epilogue_offset = std.math.cast(u32, epilogue_offset) orelse return error.CodeTooLarge,
            .saved_gpr_count = 0,
        } },
        .code = code,
    };
    try out.envelope().verify();
    return out;
}

// ===========================================================================
// Native DataView Endian-Aware Unaligned Load / Store Kernels (#472 / #1254)
// ===========================================================================

pub const DataViewOp = enum(u8) {
    get,
    set,
};

/// ABI-neutral single-pointer argument block for native `DataView` get/set:
/// - `base`: pointer to the start of the `DataView` byte slice
/// - `byte_offset`: unsigned byte offset inside the `DataView` (may be unaligned
///   or arbitrarily large, e.g. `maxInt(u64)`; checked overflow-free!)
/// - `byte_length`: current resizable/growable `DataView` byteLength
/// - `flags`: `flag_detached` / `flag_shared_strict_atomic`
/// - `value_bits`: input bit-pattern on `set`, output canonical bit-pattern on `get`
///   (sign-extended to `i64` for signed ints; zero-extended for unsigned ints;
///   exact IEEE-754 bits preserving NaN payloads for `f32`/`f64`).
pub const DataViewArgs = extern struct {
    base: usize = 0,
    byte_offset: u64 = 0,
    byte_length: u64 = 0,
    flags: u64 = 0,
    value_bits: u64 = 0,
};

pub const DataViewFn = *const fn (*DataViewArgs) callconv(.c) u64;

pub const CompiledDataViewKernel = struct {
    allocator: std.mem.Allocator,
    op: DataViewOp,
    elem: ElementKind,
    little_endian: bool,
    abi: TargetAbi,
    mitigations: MitigationPolicy,
    unwind: observability.UnwindPlan,
    code: []u8,

    pub fn deinit(self: *CompiledDataViewKernel) void {
        self.allocator.free(self.code);
        self.code = &.{};
    }

    pub fn envelope(self: *const CompiledDataViewKernel) backend_contract.ArtifactEnvelope {
        return .{
            .kind = .optimizer,
            .abi = self.abi,
            .mitigations = self.mitigations,
            .code = self.code,
            .unwind = self.unwind,
        };
    }

    pub fn publishHost(self: *const CompiledDataViewKernel) !PublishedDataViewKernel {
        const host = TargetAbi.host() orelse return error.UnsupportedTarget;
        if (host != self.abi) return error.UnsupportedTarget;
        const pub_art = try self.envelope().publishVerified();
        return .{
            .memory = pub_art.memory,
            .entry = @ptrCast(@alignCast(pub_art.memory.executableBytes().ptr)),
        };
    }
};

pub const PublishedDataViewKernel = struct {
    memory: executable_memory.Memory,
    entry: DataViewFn,

    pub fn deinit(self: *PublishedDataViewKernel) void {
        self.memory.deinit();
    }

    pub fn call(self: *const PublishedDataViewKernel, args: *DataViewArgs) Status {
        return @enumFromInt(self.entry(args));
    }
};

pub fn isSupportedDataViewElement(elem: ElementKind) bool {
    // ECMA-262 DataView supports all 10 non-clamped element kinds.
    return elem != .u8_clamped;
}

pub fn compileDataView(
    allocator: std.mem.Allocator,
    op: DataViewOp,
    elem: ElementKind,
    little_endian: bool,
    abi: TargetAbi,
    mitigations: MitigationPolicy,
) CompileError!CompiledDataViewKernel {
    if (!isSupportedDataViewElement(elem)) return error.UnsupportedKernel;
    try mitigations.verify(abi);
    return switch (abi.isa()) {
        .aarch64 => compileDataViewAarch64(allocator, op, elem, little_endian, abi, mitigations),
        .x86_64 => compileDataViewX86_64(allocator, op, elem, little_endian, abi, mitigations),
    };
}

fn compileDataViewAarch64(
    allocator: std.mem.Allocator,
    op: DataViewOp,
    elem: ElementKind,
    little_endian: bool,
    abi: TargetAbi,
    mitigations: MitigationPolicy,
) CompileError!CompiledDataViewKernel {
    var a = try aarch64.Assembler.initDynamic(allocator, 128);
    defer a.deinit();

    var ret_branches = aarch64.ReturnBranches.init(allocator);
    defer ret_branches.deinit();
    var trap_detached: std.ArrayListUnmanaged(usize) = .empty;
    defer trap_detached.deinit(allocator);
    var fallback_scalar: std.ArrayListUnmanaged(usize) = .empty;
    defer fallback_scalar.deinit(allocator);
    var trap_oob: std.ArrayListUnmanaged(usize) = .empty;
    defer trap_oob.deinit(allocator);

    if (mitigations.aarch64_bti) try a.emit32(0xd503_245f); // BTI c

    // Guards: detached, strict shared-atomic, and overflow-free bounds check:
    //   if (byte_length < width) trap_oob;
    //   if (byte_offset > byte_length - width) trap_oob;
    try a.load64(9, 0, @offsetOf(DataViewArgs, "flags"));
    try emitTstImmBit64(&a, 9, 0);
    try trap_detached.append(allocator, try a.branchConditionPlaceholder(.ne));
    try emitTstImmBit64(&a, 9, 1);
    try fallback_scalar.append(allocator, try a.branchConditionPlaceholder(.ne));

    try a.load64(1, 0, @offsetOf(DataViewArgs, "base"));
    try a.load64(2, 0, @offsetOf(DataViewArgs, "byte_offset"));
    try a.load64(3, 0, @offsetOf(DataViewArgs, "byte_length"));

    const width: u12 = elem.byteWidth();
    try a.compareImmediate64(3, width);
    try trap_oob.append(allocator, try a.branchConditionPlaceholder(.lo));
    try a.compareImmediate64(1, 0);
    try trap_oob.append(allocator, try a.branchConditionPlaceholder(.eq));
    try a.subtractImmediate64(3, 3, width); // max_offset = byte_length - width (no underflow)
    try a.compareRegister64(2, 3); // cmp byte_offset, max_offset
    try trap_oob.append(allocator, try a.branchConditionPlaceholder(.hi));

    // x1 = base + byte_offset (guaranteed in-bounds for `width` bytes, may be unaligned!)
    try a.emit32(0x8b00_0000 | (2 << 16) | (1 << 5) | 1); // ADD X1, X1, X2

    switch (op) {
        .get => {
            switch (elem.byteWidth()) {
                1 => try a.emit32(0x3940_0000 | (1 << 5) | 9), // LDRB W9, [x1]
                2 => try a.emit32(0x7940_0000 | (1 << 5) | 9), // LDRH W9, [x1]
                4 => try a.emit32(0xb940_0000 | (1 << 5) | 9), // LDR  W9, [x1]
                8 => try a.emit32(0xf940_0000 | (1 << 5) | 9), // LDR  X9, [x1]
                else => unreachable,
            }
            if (!little_endian) {
                switch (elem.byteWidth()) {
                    1 => {},
                    2 => try a.emit32(0x5ac0_0400 | (9 << 5) | 9), // REV16 W9, W9
                    4 => try a.emit32(0x5ac0_0800 | (9 << 5) | 9), // REV   W9, W9
                    8 => try a.emit32(0xdac0_0c00 | (9 << 5) | 9), // REV   X9, X9
                    else => unreachable,
                }
            }
            // Canonical sign-extension for signed integers (keeps unsigned/f32/f64 zero-extended).
            switch (elem) {
                .i8 => try a.emit32(0x9340_1c00 | (9 << 5) | 9), // SXTB X9, W9
                .i16 => try a.emit32(0x9340_3c00 | (9 << 5) | 9), // SXTH X9, W9
                .i32 => try a.emit32(0x9340_7c00 | (9 << 5) | 9), // SXTW X9, W9
                else => {},
            }
            try a.store64(9, 0, @offsetOf(DataViewArgs, "value_bits"));
        },
        .set => {
            try a.load64(9, 0, @offsetOf(DataViewArgs, "value_bits"));
            if (!little_endian) {
                switch (elem.byteWidth()) {
                    1 => {},
                    2 => try a.emit32(0x5ac0_0400 | (9 << 5) | 9), // REV16 W9, W9
                    4 => try a.emit32(0x5ac0_0800 | (9 << 5) | 9), // REV   W9, W9
                    8 => try a.emit32(0xdac0_0c00 | (9 << 5) | 9), // REV   X9, X9
                    else => unreachable,
                }
            }
            switch (elem.byteWidth()) {
                1 => try a.emit32(0x3900_0000 | (1 << 5) | 9), // STRB W9, [x1]
                2 => try a.emit32(0x7900_0000 | (1 << 5) | 9), // STRH W9, [x1]
                4 => try a.emit32(0xb900_0000 | (1 << 5) | 9), // STR  W9, [x1]
                8 => try a.emit32(0xf900_0000 | (1 << 5) | 9), // STR  X9, [x1]
                else => unreachable,
            }
        },
    }

    try a.movImmediate32(0, @intCast(@intFromEnum(Status.ok)));
    try ret_branches.emit(&a);

    if (trap_detached.items.len > 0) {
        const pos = a.position();
        for (trap_detached.items) |br| try a.patchConditionBranch(br, pos);
        try a.movImmediate32(0, @intCast(@intFromEnum(Status.trap_detached)));
        try ret_branches.emit(&a);
    }
    if (fallback_scalar.items.len > 0) {
        const pos = a.position();
        for (fallback_scalar.items) |br| try a.patchConditionBranch(br, pos);
        try a.movImmediate32(0, @intCast(@intFromEnum(Status.fallback_scalar)));
        try ret_branches.emit(&a);
    }
    if (trap_oob.items.len > 0) {
        const pos = a.position();
        for (trap_oob.items) |br| try a.patchConditionBranch(br, pos);
        try a.movImmediate32(0, @intCast(@intFromEnum(Status.trap_out_of_bounds)));
        try ret_branches.emit(&a);
    }

    try ret_branches.patchAll(&a, a.position());
    try a.ret();

    const code = try allocator.dupe(u8, a.bytes());
    errdefer allocator.free(code);
    const out = CompiledDataViewKernel{
        .allocator = allocator,
        .op = op,
        .elem = elem,
        .little_endian = little_endian,
        .abi = abi,
        .mitigations = mitigations,
        .unwind = .aarch64_leaf,
        .code = code,
    };
    try out.envelope().verify();
    return out;
}

fn dvArgMem(comptime field: []const u8) x86_64.Mem {
    return x86_64.Mem.baseDisp(.r11, @intCast(@offsetOf(DataViewArgs, field)));
}

fn compileDataViewX86_64(
    allocator: std.mem.Allocator,
    op: DataViewOp,
    elem: ElementKind,
    little_endian: bool,
    abi: TargetAbi,
    mitigations: MitigationPolicy,
) CompileError!CompiledDataViewKernel {
    var asm_ = try x86_64.Assembler.initDynamic(allocator, 128);
    defer asm_.deinit();

    var ret_branches = x86_64.ReturnBranches.init(allocator);
    defer ret_branches.deinit();
    var trap_detached: std.ArrayListUnmanaged(usize) = .empty;
    defer trap_detached.deinit(allocator);
    var fallback_scalar: std.ArrayListUnmanaged(usize) = .empty;
    defer fallback_scalar.deinit(allocator);
    var trap_oob: std.ArrayListUnmanaged(usize) = .empty;
    defer trap_oob.deinit(allocator);

    if (mitigations.x86_cet_ibt) try asm_.endbr64();
    try asm_.pushReg(.rbp);
    try asm_.movReg64(.rbp, .rsp);

    const arg0: x86_64.Reg = if (abi == .windows_x86_64) .rcx else .rdi;
    try asm_.movReg64(.r11, arg0);

    try asm_.load64(.rax, dvArgMem("flags"));
    try asm_.aluImm64(.and_, .rax, flag_detached);
    try asm_.testReg64(.rax, .rax);
    try trap_detached.append(allocator, try asm_.jccPlaceholder(.ne));

    try asm_.load64(.rax, dvArgMem("flags"));
    try asm_.aluImm64(.and_, .rax, flag_shared_strict_atomic);
    try asm_.testReg64(.rax, .rax);
    try fallback_scalar.append(allocator, try asm_.jccPlaceholder(.ne));

    try asm_.load64(.r8, dvArgMem("base"));
    try asm_.load64(.rcx, dvArgMem("byte_offset"));
    try asm_.load64(.rdx, dvArgMem("byte_length"));

    const width: i32 = elem.byteWidth();
    try asm_.aluImm64(.cmp, .rdx, width);
    try trap_oob.append(allocator, try asm_.jccPlaceholder(.b));
    try asm_.testReg64(.r8, .r8);
    try trap_oob.append(allocator, try asm_.jccPlaceholder(.e));
    try asm_.aluImm64(.sub, .rdx, width); // max_offset = byte_length - width
    try asm_.aluReg64(.cmp, .rcx, .rdx); // cmp byte_offset, max_offset
    try trap_oob.append(allocator, try asm_.jccPlaceholder(.a));

    try asm_.aluReg64(.add, .r8, .rcx); // r8 = base + byte_offset

    switch (op) {
        .get => {
            switch (elem.byteWidth()) {
                1 => try asm_.load8ZeroExt(.rax, x86_64.Mem.baseDisp(.r8, 0)),
                2 => try asm_.load16ZeroExt(.rax, x86_64.Mem.baseDisp(.r8, 0)),
                4 => try asm_.load32(.rax, x86_64.Mem.baseDisp(.r8, 0)),
                8 => try asm_.load64(.rax, x86_64.Mem.baseDisp(.r8, 0)),
                else => unreachable,
            }
            if (!little_endian) {
                switch (elem.byteWidth()) {
                    1 => {},
                    2 => try asm_.emitBytes(&.{ 0x66, 0xc1, 0xc0, 0x08 }), // rol ax, 8
                    4 => try asm_.emitBytes(&.{ 0x0f, 0xc8 }), // bswap eax
                    8 => try asm_.emitBytes(&.{ 0x48, 0x0f, 0xc8 }), // bswap rax
                    else => unreachable,
                }
            }
            switch (elem) {
                .i8 => try asm_.emitBytes(&.{ 0x48, 0x0f, 0xbe, 0xc0 }), // movsx rax, al
                .i16 => try asm_.emitBytes(&.{ 0x48, 0x0f, 0xbf, 0xc0 }), // movsx rax, ax
                .i32 => try asm_.emitBytes(&.{ 0x48, 0x63, 0xc0 }), // movsxd rax, eax
                else => {},
            }
            try asm_.store64(dvArgMem("value_bits"), .rax);
        },
        .set => {
            try asm_.load64(.rax, dvArgMem("value_bits"));
            if (!little_endian) {
                switch (elem.byteWidth()) {
                    1 => {},
                    2 => try asm_.emitBytes(&.{ 0x66, 0xc1, 0xc0, 0x08 }), // rol ax, 8
                    4 => try asm_.emitBytes(&.{ 0x0f, 0xc8 }), // bswap eax
                    8 => try asm_.emitBytes(&.{ 0x48, 0x0f, 0xc8 }), // bswap rax
                    else => unreachable,
                }
            }
            switch (elem.byteWidth()) {
                1 => try asm_.store8(x86_64.Mem.baseDisp(.r8, 0), .rax),
                2 => try asm_.store16(x86_64.Mem.baseDisp(.r8, 0), .rax),
                4 => try asm_.store32(x86_64.Mem.baseDisp(.r8, 0), .rax),
                8 => try asm_.store64(x86_64.Mem.baseDisp(.r8, 0), .rax),
                else => unreachable,
            }
        },
    }

    try asm_.movImm32(.rax, @intCast(@intFromEnum(Status.ok)));
    try ret_branches.emit(&asm_);

    if (trap_detached.items.len > 0) {
        const pos = asm_.position();
        for (trap_detached.items) |br| try asm_.patchRel32(br, pos);
        try asm_.movImm32(.rax, @intCast(@intFromEnum(Status.trap_detached)));
        try ret_branches.emit(&asm_);
    }
    if (fallback_scalar.items.len > 0) {
        const pos = asm_.position();
        for (fallback_scalar.items) |br| try asm_.patchRel32(br, pos);
        try asm_.movImm32(.rax, @intCast(@intFromEnum(Status.fallback_scalar)));
        try ret_branches.emit(&asm_);
    }
    if (trap_oob.items.len > 0) {
        const pos = asm_.position();
        for (trap_oob.items) |br| try asm_.patchRel32(br, pos);
        try asm_.movImm32(.rax, @intCast(@intFromEnum(Status.trap_out_of_bounds)));
        try ret_branches.emit(&asm_);
    }

    const epilogue_offset = asm_.position();
    try ret_branches.patchAll(&asm_, epilogue_offset);
    try asm_.popReg(.rbp);
    try asm_.ret();

    const code = try allocator.dupe(u8, asm_.bytes());
    errdefer allocator.free(code);
    const out = CompiledDataViewKernel{
        .allocator = allocator,
        .op = op,
        .elem = elem,
        .little_endian = little_endian,
        .abi = abi,
        .mitigations = mitigations,
        .unwind = .{ .x86_64_frame_pointer = .{
            .epilogue_offset = std.math.cast(u32, epilogue_offset) orelse return error.CodeTooLarge,
            .saved_gpr_count = 0,
        } },
        .code = code,
    };
    try out.envelope().verify();
    return out;
}

// ===========================================================================
// Tests: 6-ABI envelope verification + live host SIMD vs scalar differentials
// ===========================================================================

test "typed_array_simd: ElementKind contract and ToUint8Clamp exact semantics (#472 / #1251)" {
    try std.testing.expectEqual(@as(u8, 1), ElementKind.u8_clamped.byteWidth());
    try std.testing.expectEqual(@as(u8, 16), ElementKind.i8.vectorLanes128());
    try std.testing.expectEqual(@as(u8, 8), ElementKind.i16.vectorLanes128());
    try std.testing.expectEqual(@as(u8, 4), ElementKind.f32.vectorLanes128());
    try std.testing.expectEqual(@as(u8, 2), ElementKind.f64.vectorLanes128());
    try std.testing.expect(ElementKind.bigint64.isBigInt());
    try std.testing.expect(ElementKind.biguint64.isBigInt());
    try std.testing.expect(ElementKind.i32.hasAssociativeAdd());
    try std.testing.expect(!ElementKind.f64.hasAssociativeAdd());
    try std.testing.expect(!ElementKind.f32.hasAssociativeAdd());

    // ECMA-262 7.1.12 ToUint8Clamp round-half-to-even + NaN/Inf clamping.
    try std.testing.expectEqual(@as(u8, 0), toUint8Clamp(std.math.nan(f64)));
    try std.testing.expectEqual(@as(u8, 0), toUint8Clamp(-1.5));
    try std.testing.expectEqual(@as(u8, 255), toUint8Clamp(300.0));
    try std.testing.expectEqual(@as(u8, 0), toUint8Clamp(0.5)); // half-to-even -> 0
    try std.testing.expectEqual(@as(u8, 2), toUint8Clamp(1.5)); // half-to-even -> 2
    try std.testing.expectEqual(@as(u8, 2), toUint8Clamp(2.5)); // half-to-even -> 2
    try std.testing.expectEqual(@as(u8, 4), toUint8Clamp(3.5)); // half-to-even -> 4
}

test "typed_array_simd: all kernels compile and verify deterministically across all 6 ABIs (#472 / #484 / #500 / #1251)" {
    const alloc = std.testing.allocator;
    const all_abis = [_]TargetAbi{
        .darwin_aarch64,
        .linux_aarch64,
        .windows_aarch64,
        .darwin_x86_64,
        .linux_x86_64,
        .windows_x86_64,
    };
    const specs = [_]struct { op: KernelOp, elem: ElementKind }{
        .{ .op = .fill, .elem = .u8 },
        .{ .op = .fill, .elem = .i16 },
        .{ .op = .fill, .elem = .i32 },
        .{ .op = .fill, .elem = .f64 },
        .{ .op = .copy, .elem = .u8 },
        .{ .op = .copy, .elem = .f64 },
        .{ .op = .add_vec, .elem = .i32 },
        .{ .op = .sub_vec, .elem = .f32 },
        .{ .op = .mul_vec, .elem = .f64 },
        .{ .op = .scale_add, .elem = .f32 },
        .{ .op = .scale_add, .elem = .f64 },
        .{ .op = .sum_i32, .elem = .i32 },
    };

    for (all_abis) |abi| {
        const mit: MitigationPolicy = switch (abi) {
            .linux_x86_64 => .{ .x86_cet_ibt = true },
            .linux_aarch64 => .{ .aarch64_bti = true },
            else => .{},
        };
        for (specs) |s| {
            var k1 = try compile(alloc, s.op, s.elem, abi, mit);
            defer k1.deinit();
            var k2 = try compile(alloc, s.op, s.elem, abi, mit);
            defer k2.deinit();
            try std.testing.expectEqualSlices(u8, k1.code, k2.code);
            try k1.envelope().verify();
            if (abi == .linux_x86_64) {
                try std.testing.expectEqualSlices(u8, &.{ 0xf3, 0x0f, 0x1e, 0xfa }, k1.code[0..4]);
            }
        }
    }
}

test "typed_array_simd: live native execution bit-exact differential vs scalar across edge lengths, IEEE-754 specials, and guards (#472 / #491 / #1251)" {
    if (comptime !executable_memory.supported) return;
    const host_abi = TargetAbi.host() orelse return;
    const alloc = std.testing.allocator;
    const lengths = [_]usize{ 0, 1, 2, 3, 4, 5, 7, 8, 15, 16, 17, 63, 64, 65, 257 };

    // 1. `add_vec` + `sub_vec` + `mul_vec` + `sum_i32` for Int32 (wrapping arithmetic, INT32_MIN/MAX)
    {
        var k_add_c = try compile(alloc, .add_vec, .i32, host_abi, .{});
        defer k_add_c.deinit();
        var k_add = try k_add_c.publishHost();
        defer k_add.deinit();

        var k_mul_c = try compile(alloc, .mul_vec, .i32, host_abi, .{});
        defer k_mul_c.deinit();
        var k_mul = try k_mul_c.publishHost();
        defer k_mul.deinit();

        var k_sum_c = try compile(alloc, .sum_i32, .i32, host_abi, .{});
        defer k_sum_c.deinit();
        var k_sum = try k_sum_c.publishHost();
        defer k_sum.deinit();

        for (lengths) |n| {
            const a = try alloc.alloc(i32, @max(n, 1));
            defer alloc.free(a);
            const b = try alloc.alloc(i32, @max(n, 1));
            defer alloc.free(b);
            const dst = try alloc.alloc(i32, @max(n, 1));
            defer alloc.free(dst);
            const ref = try alloc.alloc(i32, @max(n, 1));
            defer alloc.free(ref);

            var expected_sum: i32 = 0;
            for (0..n) |i| {
                const av: i32 = if (i % 7 == 0) std.math.minInt(i32) else if (i % 7 == 1) std.math.maxInt(i32) else @as(i32, @intCast(i * 131)) -% 5000;
                const bv: i32 = @as(i32, @intCast(i * 37)) -% 1234;
                a[i] = av;
                b[i] = bv;
                ref[i] = av +% bv;
                expected_sum +%= av;
            }

            var args = KernelArgs{
                .dst = @intFromPtr(dst.ptr),
                .src_a = @intFromPtr(a.ptr),
                .src_b = @intFromPtr(b.ptr),
                .len = n,
                .dst_byte_len = n * 4,
                .src_a_byte_len = n * 4,
                .src_b_byte_len = n * 4,
            };
            try std.testing.expectEqual(Status.ok, k_add.call(&args));
            try std.testing.expectEqualSlices(i32, ref[0..n], dst[0..n]);

            for (0..n) |i| ref[i] = a[i] *% b[i];
            try std.testing.expectEqual(Status.ok, k_mul.call(&args));
            try std.testing.expectEqualSlices(i32, ref[0..n], dst[0..n]);

            try std.testing.expectEqual(Status.ok, k_sum.call(&args));
            try std.testing.expectEqual(@as(u32, @bitCast(expected_sum)), @as(u32, @truncate(args.out_result)));
        }
    }

    // 2. `scale_add` for Float64 & Float32: bit-exact IEEE-754 parity (-0.0, +0.0, Inf, NaN, subnormals)!
    {
        var k_f64_c = try compile(alloc, .scale_add, .f64, host_abi, .{});
        defer k_f64_c.deinit();
        var k_f64 = try k_f64_c.publishHost();
        defer k_f64.deinit();

        const scale: f64 = 1.3333333333333333;
        const bias: f64 = -0.125;
        const specials = [_]f64{ 0.0, -0.0, 1.0, -1.0, 1e-308, std.math.inf(f64), -std.math.inf(f64), std.math.nan(f64) };

        for (lengths) |n| {
            const a = try alloc.alloc(f64, @max(n, 1));
            defer alloc.free(a);
            const dst = try alloc.alloc(f64, @max(n, 1));
            defer alloc.free(dst);
            const ref = try alloc.alloc(f64, @max(n, 1));
            defer alloc.free(ref);

            for (0..n) |i| {
                a[i] = if (i < specials.len) specials[i] else @as(f64, @floatFromInt(@as(i64, @intCast(i)) - 30)) * 0.37;
                ref[i] = (a[i] * scale) + bias;
            }
            var args = KernelArgs{
                .dst = @intFromPtr(dst.ptr),
                .src_a = @intFromPtr(a.ptr),
                .len = n,
                .dst_byte_len = n * 8,
                .src_a_byte_len = n * 8,
                .imm0 = @bitCast(scale),
                .imm1 = @bitCast(bias),
            };
            try std.testing.expectEqual(Status.ok, k_f64.call(&args));
            for (0..n) |i| {
                if (std.math.isNan(ref[i])) {
                    try std.testing.expect(std.math.isNan(dst[i]));
                } else {
                    // Bit-exact comparison (distinguishes -0.0 from +0.0 and checks exact ULP!).
                    try std.testing.expectEqual(@as(u64, @bitCast(ref[i])), @as(u64, @bitCast(dst[i])));
                }
            }

            // Also verify in-place `dst == src_a` (`a[i] = a[i] * scale + bias`) succeeds!
            args.dst = @intFromPtr(a.ptr);
            try std.testing.expectEqual(Status.ok, k_f64.call(&args));
            for (0..n) |i| {
                if (std.math.isNan(ref[i])) {
                    try std.testing.expect(std.math.isNan(a[i]));
                } else {
                    try std.testing.expectEqual(@as(u64, @bitCast(ref[i])), @as(u64, @bitCast(a[i])));
                }
            }
        }

        // Also live-test Float32 `sub_vec` & `scale_add` across vector + scalar tail (len=29).
        var k_f32_sub_c = try compile(alloc, .sub_vec, .f32, host_abi, .{});
        defer k_f32_sub_c.deinit();
        var k_f32_sub = try k_f32_sub_c.publishHost();
        defer k_f32_sub.deinit();

        var k_f32_sa_c = try compile(alloc, .scale_add, .f32, host_abi, .{});
        defer k_f32_sa_c.deinit();
        var k_f32_sa = try k_f32_sa_c.publishHost();
        defer k_f32_sa.deinit();

        var fa: [29]f32 = undefined;
        var fb: [29]f32 = undefined;
        var fdst: [29]f32 = undefined;
        for (0..29) |i| {
            fa[i] = @as(f32, @floatFromInt(@as(i32, @intCast(i)) - 14)) * 0.25;
            fb[i] = @as(f32, @floatFromInt(@as(i32, @intCast(i)))) * -0.5;
        }
        var f32_args = KernelArgs{
            .dst = @intFromPtr(&fdst),
            .src_a = @intFromPtr(&fa),
            .src_b = @intFromPtr(&fb),
            .len = 29,
            .dst_byte_len = 29 * 4,
            .src_a_byte_len = 29 * 4,
            .src_b_byte_len = 29 * 4,
            .imm0 = @as(u32, @bitCast(@as(f32, 2.5))),
            .imm1 = @as(u32, @bitCast(@as(f32, -1.25))),
        };
        try std.testing.expectEqual(Status.ok, k_f32_sub.call(&f32_args));
        for (0..29) |i| try std.testing.expectEqual(@as(u32, @bitCast(fa[i] - fb[i])), @as(u32, @bitCast(fdst[i])));

        try std.testing.expectEqual(Status.ok, k_f32_sa.call(&f32_args));
        for (0..29) |i| try std.testing.expectEqual(@as(u32, @bitCast(fa[i] * 2.5 + (-1.25))), @as(u32, @bitCast(fdst[i])));
    }

    // 3. `fill` (u8) & `copy` + fail-closed detach, out-of-bounds, strict-atomic, and overlap guards!
    {
        var k_fill_c = try compile(alloc, .fill, .u8, host_abi, .{});
        defer k_fill_c.deinit();
        var k_fill = try k_fill_c.publishHost();
        defer k_fill.deinit();

        var k_copy_c = try compile(alloc, .copy, .u8, host_abi, .{});
        defer k_copy_c.deinit();
        var k_copy = try k_copy_c.publishHost();
        defer k_copy.deinit();

        var buf: [64]u8 = undefined;
        var args = KernelArgs{
            .dst = @intFromPtr(&buf),
            .len = 37,
            .dst_byte_len = 64,
            .imm0 = 0xAB,
        };
        try std.testing.expectEqual(Status.ok, k_fill.call(&args));
        for (buf[0..37]) |b| try std.testing.expectEqual(@as(u8, 0xAB), b);

        // Detached guard:
        args.flags = flag_detached;
        try std.testing.expectEqual(Status.trap_detached, k_fill.call(&args));
        // Shared strict-atomic guard:
        args.flags = flag_shared_strict_atomic;
        try std.testing.expectEqual(Status.fallback_scalar, k_fill.call(&args));
        // Out-of-bounds (resized smaller than len):
        args.flags = 0;
        args.dst_byte_len = 36;
        try std.testing.expectEqual(Status.trap_out_of_bounds, k_fill.call(&args));

        // Partial overlap guard (`dst = &buf[4]`, `src = &buf[0]`, `len = 32` -> fallback_overlap!):
        var ov_args = KernelArgs{
            .dst = @intFromPtr(&buf[4]),
            .src_a = @intFromPtr(&buf[0]),
            .len = 32,
            .dst_byte_len = 60,
            .src_a_byte_len = 64,
        };
        try std.testing.expectEqual(Status.fallback_overlap, k_copy.call(&ov_args));
        // Non-overlapping (`dst = &buf[32]`, `src = &buf[0]`, `len = 32` -> ok!):
        ov_args.dst = @intFromPtr(&buf[32]);
        ov_args.dst_byte_len = 32;
        try std.testing.expectEqual(Status.ok, k_copy.call(&ov_args));
        for (buf[32..64]) |b| try std.testing.expectEqual(@as(u8, 0xAB), b);
    }
}

test "typed_array_simd: BigInt64, Uint8Clamped, bitwise, dot/min/max, and DataView compile & verify across all 6 ABIs (#472 / #1254)" {
    const alloc = std.testing.allocator;
    const all_abis = [_]TargetAbi{
        .darwin_aarch64,
        .linux_aarch64,
        .windows_aarch64,
        .darwin_x86_64,
        .linux_x86_64,
        .windows_x86_64,
    };
    const simd_specs = [_]struct { op: KernelOp, elem: ElementKind }{
        .{ .op = .add_vec, .elem = .bigint64 },
        .{ .op = .sub_vec, .elem = .biguint64 },
        .{ .op = .add_clamped, .elem = .u8_clamped },
        .{ .op = .sub_clamped, .elem = .u8_clamped },
        .{ .op = .bit_and, .elem = .u8 },
        .{ .op = .bit_or, .elem = .i32 },
        .{ .op = .bit_xor, .elem = .bigint64 },
        .{ .op = .sum_i64, .elem = .bigint64 },
        .{ .op = .dot_i32, .elem = .i32 },
        .{ .op = .min_i32, .elem = .i32 },
        .{ .op = .max_i32, .elem = .i32 },
        .{ .op = .min_u32, .elem = .u32 },
        .{ .op = .max_u32, .elem = .u32 },
    };
    const dv_elems = [_]ElementKind{ .i8, .u8, .i16, .u16, .i32, .u32, .f32, .f64, .bigint64, .biguint64 };

    for (all_abis) |abi| {
        const mit: MitigationPolicy = switch (abi) {
            .linux_x86_64 => .{ .x86_cet_ibt = true },
            .linux_aarch64 => .{ .aarch64_bti = true },
            else => .{},
        };
        for (simd_specs) |s| {
            var k1 = try compile(alloc, s.op, s.elem, abi, mit);
            defer k1.deinit();
            var k2 = try compile(alloc, s.op, s.elem, abi, mit);
            defer k2.deinit();
            try std.testing.expectEqualSlices(u8, k1.code, k2.code);
            try k1.envelope().verify();
        }
        for (dv_elems) |e| {
            for ([_]DataViewOp{ .get, .set }) |op| {
                for ([_]bool{ true, false }) |le| {
                    var dv1 = try compileDataView(alloc, op, e, le, abi, mit);
                    defer dv1.deinit();
                    var dv2 = try compileDataView(alloc, op, e, le, abi, mit);
                    defer dv2.deinit();
                    try std.testing.expectEqualSlices(u8, dv1.code, dv2.code);
                    try dv1.envelope().verify();
                }
            }
        }
        // u8_clamped is rejected for DataView fail-closed.
        try std.testing.expectError(error.UnsupportedKernel, compileDataView(alloc, .get, .u8_clamped, true, abi, mit));
    }
}

test "typed_array_simd: live native BigInt64, Uint8Clamped, bitwise, dot/min/max differentials across edge lengths (#472 / #491 / #1254)" {
    if (comptime !executable_memory.supported) return;
    const host_abi = TargetAbi.host() orelse return;
    const alloc = std.testing.allocator;
    const lengths = [_]usize{ 0, 1, 2, 3, 4, 5, 7, 15, 16, 17, 33, 64, 65, 257 };

    // 1. BigInt64 add_vec, sub_vec, sum_i64 (wrapping 64-bit with MIN/MAX boundaries)
    {
        var kc_add = try compile(alloc, .add_vec, .bigint64, host_abi, .{});
        defer kc_add.deinit();
        var k_add = try kc_add.publishHost();
        defer k_add.deinit();

        var kc_sub = try compile(alloc, .sub_vec, .bigint64, host_abi, .{});
        defer kc_sub.deinit();
        var k_sub = try kc_sub.publishHost();
        defer k_sub.deinit();

        var kc_sum = try compile(alloc, .sum_i64, .bigint64, host_abi, .{});
        defer kc_sum.deinit();
        var k_sum = try kc_sum.publishHost();
        defer k_sum.deinit();

        for (lengths) |n| {
            const a = try alloc.alloc(i64, @max(n, 1));
            defer alloc.free(a);
            const b = try alloc.alloc(i64, @max(n, 1));
            defer alloc.free(b);
            const dst = try alloc.alloc(i64, @max(n, 1));
            defer alloc.free(dst);
            const ref_add = try alloc.alloc(i64, @max(n, 1));
            defer alloc.free(ref_add);
            const ref_sub = try alloc.alloc(i64, @max(n, 1));
            defer alloc.free(ref_sub);

            var expected_sum: i64 = 0;
            for (0..n) |i| {
                a[i] = if (i % 5 == 0) std.math.minInt(i64) else if (i % 5 == 1) std.math.maxInt(i64) else @as(i64, @intCast(i)) *% 0x1000_0000_0003 -% 999_999;
                b[i] = @as(i64, @intCast(i)) *% -0x2000_0000_0007 +% 42;
                ref_add[i] = a[i] +% b[i];
                ref_sub[i] = a[i] -% b[i];
                expected_sum +%= a[i];
            }
            var args = KernelArgs{
                .dst = @intFromPtr(dst.ptr),
                .src_a = @intFromPtr(a.ptr),
                .src_b = @intFromPtr(b.ptr),
                .len = n,
                .dst_byte_len = n * 8,
                .src_a_byte_len = n * 8,
                .src_b_byte_len = n * 8,
            };
            try std.testing.expectEqual(Status.ok, k_add.call(&args));
            try std.testing.expectEqualSlices(i64, ref_add[0..n], dst[0..n]);

            try std.testing.expectEqual(Status.ok, k_sub.call(&args));
            try std.testing.expectEqualSlices(i64, ref_sub[0..n], dst[0..n]);

            try std.testing.expectEqual(Status.ok, k_sum.call(&args));
            try std.testing.expectEqual(@as(u64, @bitCast(expected_sum)), args.out_result);
        }
    }

    // 2. Uint8ClampedArray saturating add_clamped & sub_clamped bit-exact vs ToUint8Clamp(a ± b)!
    {
        var kc_add = try compile(alloc, .add_clamped, .u8_clamped, host_abi, .{});
        defer kc_add.deinit();
        var k_add = try kc_add.publishHost();
        defer k_add.deinit();

        var kc_sub = try compile(alloc, .sub_clamped, .u8_clamped, host_abi, .{});
        defer kc_sub.deinit();
        var k_sub = try kc_sub.publishHost();
        defer k_sub.deinit();

        for (lengths) |n| {
            const a = try alloc.alloc(u8, @max(n, 1));
            defer alloc.free(a);
            const b = try alloc.alloc(u8, @max(n, 1));
            defer alloc.free(b);
            const dst = try alloc.alloc(u8, @max(n, 1));
            defer alloc.free(dst);
            const ref_add = try alloc.alloc(u8, @max(n, 1));
            defer alloc.free(ref_add);
            const ref_sub = try alloc.alloc(u8, @max(n, 1));
            defer alloc.free(ref_sub);

            for (0..n) |i| {
                a[i] = @intCast((i * 37 + 13) & 0xff);
                b[i] = @intCast((i * 73 + 200) & 0xff);
                ref_add[i] = toUint8Clamp(@as(f64, @floatFromInt(a[i])) + @as(f64, @floatFromInt(b[i])));
                ref_sub[i] = toUint8Clamp(@as(f64, @floatFromInt(a[i])) - @as(f64, @floatFromInt(b[i])));
            }
            var args = KernelArgs{
                .dst = @intFromPtr(dst.ptr),
                .src_a = @intFromPtr(a.ptr),
                .src_b = @intFromPtr(b.ptr),
                .len = n,
                .dst_byte_len = n,
                .src_a_byte_len = n,
                .src_b_byte_len = n,
            };
            try std.testing.expectEqual(Status.ok, k_add.call(&args));
            try std.testing.expectEqualSlices(u8, ref_add[0..n], dst[0..n]);

            try std.testing.expectEqual(Status.ok, k_sub.call(&args));
            try std.testing.expectEqualSlices(u8, ref_sub[0..n], dst[0..n]);
        }
    }

    // 3. Bitwise bit_and / bit_or / bit_xor on Int32 + dot_i32 / min_i32 / max_i32 / min_u32 / max_u32!
    {
        var kc_and = try compile(alloc, .bit_and, .i32, host_abi, .{});
        defer kc_and.deinit();
        var k_and = try kc_and.publishHost();
        defer k_and.deinit();

        var kc_or = try compile(alloc, .bit_or, .i32, host_abi, .{});
        defer kc_or.deinit();
        var k_or = try kc_or.publishHost();
        defer k_or.deinit();

        var kc_xor = try compile(alloc, .bit_xor, .i32, host_abi, .{});
        defer kc_xor.deinit();
        var k_xor = try kc_xor.publishHost();
        defer k_xor.deinit();

        var kc_dot = try compile(alloc, .dot_i32, .i32, host_abi, .{});
        defer kc_dot.deinit();
        var k_dot = try kc_dot.publishHost();
        defer k_dot.deinit();

        var kc_min_i = try compile(alloc, .min_i32, .i32, host_abi, .{});
        defer kc_min_i.deinit();
        var k_min_i = try kc_min_i.publishHost();
        defer k_min_i.deinit();

        var kc_max_i = try compile(alloc, .max_i32, .i32, host_abi, .{});
        defer kc_max_i.deinit();
        var k_max_i = try kc_max_i.publishHost();
        defer k_max_i.deinit();

        var kc_min_u = try compile(alloc, .min_u32, .u32, host_abi, .{});
        defer kc_min_u.deinit();
        var k_min_u = try kc_min_u.publishHost();
        defer k_min_u.deinit();

        var kc_max_u = try compile(alloc, .max_u32, .u32, host_abi, .{});
        defer kc_max_u.deinit();
        var k_max_u = try kc_max_u.publishHost();
        defer k_max_u.deinit();

        for (lengths) |n| {
            const a = try alloc.alloc(i32, @max(n, 1));
            defer alloc.free(a);
            const b = try alloc.alloc(i32, @max(n, 1));
            defer alloc.free(b);
            const dst = try alloc.alloc(i32, @max(n, 1));
            defer alloc.free(dst);
            const ref = try alloc.alloc(i32, @max(n, 1));
            defer alloc.free(ref);

            var exp_dot: i32 = 0;
            var exp_min_i: i32 = std.math.maxInt(i32);
            var exp_max_i: i32 = std.math.minInt(i32);
            var exp_min_u: u32 = std.math.maxInt(u32);
            var exp_max_u: u32 = 0;
            for (0..n) |i| {
                a[i] = if (i == 3) std.math.minInt(i32) else if (i == 11) std.math.maxInt(i32) else @as(i32, @intCast(i * 199)) -% 4000;
                b[i] = @as(i32, @intCast(i * 53)) -% 777;
                exp_dot +%= a[i] *% b[i];
                if (a[i] < exp_min_i) exp_min_i = a[i];
                if (a[i] > exp_max_i) exp_max_i = a[i];
                const ua: u32 = @bitCast(a[i]);
                if (ua < exp_min_u) exp_min_u = ua;
                if (ua > exp_max_u) exp_max_u = ua;
            }
            var args = KernelArgs{
                .dst = @intFromPtr(dst.ptr),
                .src_a = @intFromPtr(a.ptr),
                .src_b = @intFromPtr(b.ptr),
                .len = n,
                .dst_byte_len = n * 4,
                .src_a_byte_len = n * 4,
                .src_b_byte_len = n * 4,
            };

            for (0..n) |i| ref[i] = a[i] & b[i];
            try std.testing.expectEqual(Status.ok, k_and.call(&args));
            try std.testing.expectEqualSlices(i32, ref[0..n], dst[0..n]);

            for (0..n) |i| ref[i] = a[i] | b[i];
            try std.testing.expectEqual(Status.ok, k_or.call(&args));
            try std.testing.expectEqualSlices(i32, ref[0..n], dst[0..n]);

            for (0..n) |i| ref[i] = a[i] ^ b[i];
            try std.testing.expectEqual(Status.ok, k_xor.call(&args));
            try std.testing.expectEqualSlices(i32, ref[0..n], dst[0..n]);

            try std.testing.expectEqual(Status.ok, k_dot.call(&args));
            try std.testing.expectEqual(@as(u32, @bitCast(exp_dot)), @as(u32, @truncate(args.out_result)));

            if (n == 0) {
                try std.testing.expectEqual(Status.fallback_empty, k_min_i.call(&args));
                try std.testing.expectEqual(Status.fallback_empty, k_max_i.call(&args));
                try std.testing.expectEqual(Status.fallback_empty, k_min_u.call(&args));
                try std.testing.expectEqual(Status.fallback_empty, k_max_u.call(&args));
            } else {
                try std.testing.expectEqual(Status.ok, k_min_i.call(&args));
                try std.testing.expectEqual(@as(u32, @bitCast(exp_min_i)), @as(u32, @truncate(args.out_result)));

                try std.testing.expectEqual(Status.ok, k_max_i.call(&args));
                try std.testing.expectEqual(@as(u32, @bitCast(exp_max_i)), @as(u32, @truncate(args.out_result)));

                try std.testing.expectEqual(Status.ok, k_min_u.call(&args));
                try std.testing.expectEqual(exp_min_u, @as(u32, @truncate(args.out_result)));

                try std.testing.expectEqual(Status.ok, k_max_u.call(&args));
                try std.testing.expectEqual(exp_max_u, @as(u32, @truncate(args.out_result)));
            }
        }
    }
}

test "typed_array_simd: live native DataView endianness, unaligned offsets, NaN payload parity, and overflow-free bounds guards (#472 / #491 / #1254)" {
    if (comptime !executable_memory.supported) return;
    const host_abi = TargetAbi.host() orelse return;
    const alloc = std.testing.allocator;

    const dv_elems = [_]ElementKind{ .i8, .u8, .i16, .u16, .i32, .u32, .f32, .f64, .bigint64, .biguint64 };
    const unaligned_offsets = [_]u64{ 0, 1, 3, 5, 7 };

    for (dv_elems) |elem| {
        const width: usize = elem.byteWidth();
        for ([_]bool{ true, false }) |le| {
            var kc_set = try compileDataView(alloc, .set, elem, le, host_abi, .{});
            defer kc_set.deinit();
            var k_set = try kc_set.publishHost();
            defer k_set.deinit();

            var kc_get = try compileDataView(alloc, .get, elem, le, host_abi, .{});
            defer kc_get.deinit();
            var k_get = try kc_get.publishHost();
            defer k_get.deinit();

            // Pick a distinctive non-palindromic bit pattern per type (including
            // negative signed values & custom signaling/quiet NaN payloads for f32/f64!).
            const raw_val: u64 = switch (elem) {
                .i8 => @bitCast(@as(i64, -77)), // 0xB3
                .u8 => 0xE5,
                .i16 => @bitCast(@as(i64, -12345)), // 0xCFC7
                .u16 => 0xBEEF,
                .i32 => @bitCast(@as(i64, -0x1234_5678)),
                .u32 => 0xDEAD_BEEF,
                .f32 => 0x7FC1_2345, // quiet NaN with non-canonical payload
                .f64 => 0x7FF8_1234_5678_9ABC, // quiet NaN with payload
                .bigint64 => @bitCast(@as(i64, -0x0123_4567_89AB_CDEF)),
                .biguint64 => 0xFEDC_BA98_7654_3210,
                .u8_clamped => unreachable,
            };

            for (unaligned_offsets) |off| {
                var mem_native: [32]u8 = @splat(0x55);
                var mem_ref: [32]u8 = @splat(0x55);

                // Reference write via std.mem.writeInt:
                const off_usize: usize = @intCast(off);
                const endian: std.builtin.Endian = if (le) .little else .big;
                switch (width) {
                    1 => mem_ref[off_usize] = @truncate(raw_val),
                    2 => std.mem.writeInt(u16, mem_ref[off_usize..][0..2], @truncate(raw_val), endian),
                    4 => std.mem.writeInt(u32, mem_ref[off_usize..][0..4], @truncate(raw_val), endian),
                    8 => std.mem.writeInt(u64, mem_ref[off_usize..][0..8], raw_val, endian),
                    else => unreachable,
                }

                // Native set:
                var set_args = DataViewArgs{
                    .base = @intFromPtr(&mem_native),
                    .byte_offset = off,
                    .byte_length = mem_native.len,
                    .value_bits = raw_val,
                };
                try std.testing.expectEqual(Status.ok, k_set.call(&set_args));
                try std.testing.expectEqualSlices(u8, &mem_ref, &mem_native);

                // Native get must reconstruct the exact canonical sign/zero-extended bits!
                var get_args = DataViewArgs{
                    .base = @intFromPtr(&mem_native),
                    .byte_offset = off,
                    .byte_length = mem_native.len,
                };
                try std.testing.expectEqual(Status.ok, k_get.call(&get_args));
                try std.testing.expectEqual(raw_val, get_args.value_bits);
            }

            // Fail-closed guard tests:
            var small_buf: [16]u8 = @splat(0);
            // 1. Exact last valid offset succeeds; 1 byte past traps OOB!
            var ok_last = DataViewArgs{
                .base = @intFromPtr(&small_buf),
                .byte_offset = small_buf.len - width,
                .byte_length = small_buf.len,
                .value_bits = 0x1234,
            };
            try std.testing.expectEqual(Status.ok, k_set.call(&ok_last));
            ok_last.byte_offset = small_buf.len - width + 1;
            try std.testing.expectEqual(Status.trap_out_of_bounds, k_set.call(&ok_last));

            // 2. Overflow-wraparound resistance: byte_offset = maxInt(u64) MUST trap OOB!
            ok_last.byte_offset = std.math.maxInt(u64);
            try std.testing.expectEqual(Status.trap_out_of_bounds, k_get.call(&ok_last));

            // 3. Buffer smaller than element width (resized down) MUST trap OOB!
            if (width > 1) {
                ok_last.byte_offset = 0;
                ok_last.byte_length = width - 1;
                try std.testing.expectEqual(Status.trap_out_of_bounds, k_get.call(&ok_last));
            }

            // 4. Detached & strict shared-atomic guards:
            ok_last.byte_offset = 0;
            ok_last.byte_length = small_buf.len;
            ok_last.flags = flag_detached;
            try std.testing.expectEqual(Status.trap_detached, k_get.call(&ok_last));
            ok_last.flags = flag_shared_strict_atomic;
            try std.testing.expectEqual(Status.fallback_scalar, k_get.call(&ok_last));
        }
    }
}
