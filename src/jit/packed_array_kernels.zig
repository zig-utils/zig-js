//! Native AArch64 NEON and x86-64 SSE2/SSE4.1 vectorized kernels for packed
//! dense NaN-boxed JavaScript `Array` elements (`[]u64` / `nanbox.NanBox`) with
//! fail-closed hole, prototype, exotic, write-barrier, and bounds guards
//! (#472 / #470 / #484 / #485 / #500 / #491 / #1263).
//!
//! Operates directly on zig-js's canonical 8-byte NaN-boxed representation
//! (`nanbox.BOX_MASK = 0xFFF8_0000_0000_0000`, `CANON_NAN = 0x7FF8_0000_0000_0000`,
//! `Tag.object = 1`, `Tag.string = 2`, `Tag.boolean = 3`, `Tag.undefined = 4`,
//! `Tag.null = 5`):
//! - `index_of`: ECMAScript Strict Equality (`===`) search over `[start, end)`
//!   (O(1) `not_found` for `NaN`, 2-wide zero-sign-agnostic `+0.0`/`-0.0` scan,
//!   2-wide exact 64-bit scan for finite numbers/booleans/null/undefined/object
//!   identity, fail-closed string bailout).
//! - `includes`: ECMAScript `SameValueZero` search over `[start, end)` (matches
//!   `CANON_NAN`, matches `+0.0`/`-0.0`, string bailout).
//! - `fill_packed`: 2-wide 128-bit fill over `[start, end)` with write-barrier
//!   guard for managed pointer writes while keeping primitive fills vectorized.
//! - `validate_all_numbers`: 2-wide SIMD NaN-box tag verifier proving every
//!   element in `[start, end)` is an unboxed IEEE-754 `f64` (`bits < BOX_MASK`).
//! - `sum_packed_numbers`: exact left-to-right IEEE-754 `f64` reduction with
//!   per-element NaN-box guard returning the exact failing index on deopt.

const std = @import("std");
const builtin = @import("builtin");
const aarch64 = @import("aarch64.zig");
const x86_64 = @import("x86_64.zig");
const backend_contract = @import("backend_contract.zig");
const executable_memory = @import("executable_memory.zig");
const observability = @import("native_observability.zig");

pub const TargetAbi = backend_contract.TargetAbi;
pub const MitigationPolicy = backend_contract.MitigationPolicy;

/// Canonical NaN-box bit constants matching `src/nanbox.zig` & `src/value.zig`.
pub const BOX_MASK: u64 = 0xFFF8_0000_0000_0000;
pub const CANON_NAN: u64 = 0x7FF8_0000_0000_0000;
pub const TAG_MASK: u64 = 0xFFFF_0000_0000_0000;
pub const TAG_OBJECT_PREFIX: u64 = 0xFFF9_0000_0000_0000; // BOX_MASK | (1 << 48)
pub const TAG_STRING_PREFIX: u64 = 0xFFFA_0000_0000_0000; // BOX_MASK | (2 << 48)
pub const TAG_BOOLEAN_PREFIX: u64 = 0xFFFB_0000_0000_0000; // BOX_MASK | (3 << 48)
pub const UNDEFINED_BITS: u64 = 0xFFFC_0000_0000_0000; // BOX_MASK | (4 << 48)
pub const NULL_BITS: u64 = 0xFFFD_0000_0000_0000; // BOX_MASK | (5 << 48)

pub const not_found: u64 = std.math.maxInt(u64);

pub const flag_has_holes: u64 = 1 << 0;
pub const flag_proto_dirty: u64 = 1 << 1;
pub const flag_has_accessors_or_proxy: u64 = 1 << 2;
pub const flag_gc_write_barrier_needed: u64 = 1 << 3;
/// Caller sets this when `needle_or_init` requires value equality rather than
/// raw bit/pointer identity (e.g. an object-tagged BigInt primitive).
pub const flag_needle_value_eq_needed: u64 = 1 << 4;

pub const ArrayOp = enum(u8) {
    index_of,
    includes,
    fill_packed,
    validate_all_numbers,
    sum_packed_numbers,
};

pub const Status = enum(u64) {
    ok = 0,
    fallback_holes = 1,
    fallback_proto_dirty = 2,
    fallback_exotic = 3,
    fallback_write_barrier = 4,
    fallback_string_eq = 5,
    fallback_non_number = 6,
    trap_out_of_bounds = 7,
};

/// ABI-neutral single-pointer argument block (`fn (*ArrayKernelArgs) callconv(.c) u64`).
pub const ArrayKernelArgs = extern struct {
    elements: usize = 0,
    len: usize = 0,
    capacity: usize = 0,
    start: usize = 0,
    end: usize = 0,
    needle_or_init: u64 = 0,
    flags: u64 = 0,
    out_value: u64 = 0,
};

pub const ArrayKernelFn = *const fn (*ArrayKernelArgs) callconv(.c) u64;

pub const CompileError = std.mem.Allocator.Error || backend_contract.VerificationError || error{
    UnsupportedTarget,
    CodeTooLarge,
    InvalidBranch,
    BranchOutOfRange,
    InvalidOffset,
    InvalidPatchSite,
    NoSpace,
};

pub const CompiledArrayKernel = struct {
    allocator: std.mem.Allocator,
    op: ArrayOp,
    abi: TargetAbi,
    mitigations: MitigationPolicy,
    unwind: observability.UnwindPlan,
    code: []u8,

    pub fn deinit(self: *CompiledArrayKernel) void {
        self.allocator.free(self.code);
        self.code = &.{};
    }

    pub fn envelope(self: *const CompiledArrayKernel) backend_contract.ArtifactEnvelope {
        return .{
            .kind = .optimizer,
            .abi = self.abi,
            .mitigations = self.mitigations,
            .code = self.code,
            .unwind = self.unwind,
        };
    }

    fn hostSupportsRequiredIsa(op: ArrayOp) bool {
        if (comptime builtin.cpu.arch != .x86_64) return true;
        // `fill_packed` and `sum_packed_numbers` use baseline SSE2 only;
        // only `index_of`/`includes`/`validate_all_numbers` require SSE4.1 (`pcmpeqq`).
        switch (op) {
            .fill_packed, .sum_packed_numbers => return true,
            .index_of, .includes, .validate_all_numbers => {},
        }
        var ecx: u32 = 0;
        asm volatile ("cpuid"
            : [ecx] "={ecx}" (ecx),
            : [eax] "{eax}" (@as(u32, 1)),
            : .{ .eax = true, .ebx = true, .edx = true });
        // Bit 19 = SSE4.1 (`pcmpeqq`).
        return (ecx & (@as(u32, 1) << 19)) != 0;
    }

    pub fn publishHost(self: *const CompiledArrayKernel) !PublishedArrayKernel {
        const host = TargetAbi.host() orelse return error.UnsupportedTarget;
        if (host != self.abi) return error.UnsupportedTarget;
        if (!hostSupportsRequiredIsa(self.op)) return error.UnsupportedTarget;
        const pub_art = try self.envelope().publishVerified();
        return .{
            .memory = pub_art.memory,
            .entry = @ptrCast(@alignCast(pub_art.memory.executableBytes().ptr)),
        };
    }
};

pub const PublishedArrayKernel = struct {
    memory: executable_memory.Memory,
    entry: ArrayKernelFn,

    pub fn deinit(self: *PublishedArrayKernel) void {
        self.memory.deinit();
    }

    pub fn call(self: *const PublishedArrayKernel, args: *ArrayKernelArgs) Status {
        return @enumFromInt(self.entry(args));
    }
};

pub fn compile(
    allocator: std.mem.Allocator,
    op: ArrayOp,
    abi: TargetAbi,
    mitigations: MitigationPolicy,
) CompileError!CompiledArrayKernel {
    try mitigations.verify(abi);
    return switch (abi.isa()) {
        .aarch64 => compileAarch64(allocator, op, abi, mitigations),
        .x86_64 => compileX86_64(allocator, op, abi, mitigations),
    };
}

// ===========================================================================
// AArch64 NEON Backend (UnwindPlan.aarch64_leaf, caller-saved registers only)
// ===========================================================================
// Registers:
//   x0  : *ArrayKernelArgs (overwritten with Status on return)
//   x1  : current element pointer (`elements + start * 8`)
//   x2  : current logical index `idx`
//   x3  : end index `end`
//   x4  : remaining elements `rem = end - start`
//   x5  : needle_or_init
//   x6  : scratch / constant (BOX_MASK / TAG_MASK)
//   x7, x9..x14 : scratch
//   v0..v3 : caller-saved 128-bit NEON registers

fn emitTstBit64(a: *aarch64.Assembler, rn: u5, bit_pos: u6) !void {
    const immr: u6 = @intCast((@as(u7, 64) - bit_pos) & 63);
    try a.emit32(@as(u32, 0xf240_001f) | (@as(u32, immr) << 16) | (@as(u32, rn) << 5));
}

fn emitLslImm64(a: *aarch64.Assembler, rd: u5, rn: u5, shift: u6) !void {
    const immr: u6 = @intCast((@as(u7, 64) - shift) & 63);
    const imms: u6 = @intCast(63 - shift);
    try a.emit32(@as(u32, 0xd340_0000) | (@as(u32, immr) << 16) | (@as(u32, imms) << 10) | (@as(u32, rn) << 5) | rd);
}

fn compileAarch64(
    allocator: std.mem.Allocator,
    op: ArrayOp,
    abi: TargetAbi,
    mitigations: MitigationPolicy,
) CompileError!CompiledArrayKernel {
    var a = try aarch64.Assembler.initDynamic(allocator, 256);
    defer a.deinit();

    var ret_branches = aarch64.ReturnBranches.init(allocator);
    defer ret_branches.deinit();
    var br_holes: std.ArrayListUnmanaged(usize) = .empty;
    defer br_holes.deinit(allocator);
    var br_proto: std.ArrayListUnmanaged(usize) = .empty;
    defer br_proto.deinit(allocator);
    var br_exotic: std.ArrayListUnmanaged(usize) = .empty;
    defer br_exotic.deinit(allocator);
    var br_wb: std.ArrayListUnmanaged(usize) = .empty;
    defer br_wb.deinit(allocator);
    var br_str: std.ArrayListUnmanaged(usize) = .empty;
    defer br_str.deinit(allocator);
    var br_non_num: std.ArrayListUnmanaged(usize) = .empty;
    defer br_non_num.deinit(allocator);
    var br_oob: std.ArrayListUnmanaged(usize) = .empty;
    defer br_oob.deinit(allocator);

    if (mitigations.aarch64_bti) try a.emit32(0xd503_245f); // BTI c

    // 1. Preheader flags guards (holes, dirty prototype, accessors/proxy).
    try a.load64(9, 0, @offsetOf(ArrayKernelArgs, "flags"));
    try emitTstBit64(&a, 9, 0); // flag_has_holes
    try br_holes.append(allocator, try a.branchConditionPlaceholder(.ne));
    try emitTstBit64(&a, 9, 1); // flag_proto_dirty
    try br_proto.append(allocator, try a.branchConditionPlaceholder(.ne));
    try emitTstBit64(&a, 9, 2); // flag_has_accessors_or_proxy
    try br_exotic.append(allocator, try a.branchConditionPlaceholder(.ne));

    // 2. Load slice & overflow-free bounds check: len <= capacity && start <= end && end <= len.
    try a.load64(1, 0, @offsetOf(ArrayKernelArgs, "elements"));
    try a.load64(10, 0, @offsetOf(ArrayKernelArgs, "len"));
    try a.load64(11, 0, @offsetOf(ArrayKernelArgs, "capacity"));
    try a.load64(2, 0, @offsetOf(ArrayKernelArgs, "start"));
    try a.load64(3, 0, @offsetOf(ArrayKernelArgs, "end"));
    try a.load64(5, 0, @offsetOf(ArrayKernelArgs, "needle_or_init"));

    try a.compareRegister64(10, 11); // len > capacity -> OOB
    try br_oob.append(allocator, try a.branchConditionPlaceholder(.hi));
    // Guard `capacity` against `start << 3` overflow.
    try a.movImmediate64(12, std.math.maxInt(u64) >> 3);
    try a.compareRegister64(11, 12);
    try br_oob.append(allocator, try a.branchConditionPlaceholder(.hi));
    try a.compareRegister64(3, 10); // end > len -> OOB
    try br_oob.append(allocator, try a.branchConditionPlaceholder(.hi));
    try a.compareRegister64(2, 3); // start > end -> OOB
    try br_oob.append(allocator, try a.branchConditionPlaceholder(.hi));

    // rem (x4) = end - start; null-pointer guard when rem > 0; ptr (x1) = elements + (start << 3)
    try a.subtractRegister64(4, 3, 2);
    const skip_null_chk = try a.branchZero64Placeholder(4);
    try a.compareImmediate64(1, 0);
    try br_oob.append(allocator, try a.branchConditionPlaceholder(.eq));
    try a.patchCompareBranch(skip_null_chk, a.position());
    try emitLslImm64(&a, 12, 2, 3);
    try a.addRegister64(1, 1, 12);

    switch (op) {
        .index_of, .includes => {
            // Bail out if caller flagged value-equality needle (e.g. BigInt)
            // or if needle is a boxed string (top 16 bits == 0xFFFA).
            try emitTstBit64(&a, 9, 4); // flag_needle_value_eq_needed
            try br_str.append(allocator, try a.branchConditionPlaceholder(.ne));
            try a.movImmediate64(6, TAG_MASK);
            try a.andRegister64(12, 5, 6);
            try a.movImmediate64(7, TAG_STRING_PREFIX);
            try a.compareRegister64(12, 7);
            try br_str.append(allocator, try a.branchConditionPlaceholder(.eq));

            // Default out_value = not_found (maxInt(u64)).
            try a.movImmediate64(12, not_found);
            try a.store64(12, 0, @offsetOf(ArrayKernelArgs, "out_value"));

            // Detect ANY IEEE-754 NaN (canonical or non-canonical):
            //   bits < BOX_MASK && (bits << 1) > 0xFFE0_0000_0000_0000 (#188).
            const NAN_SHIFTED_INF: u64 = 0xffe0_0000_0000_0000;
            var nan_fast_done: ?usize = null;
            var nan_includes_hit: ?usize = null;
            try a.movImmediate64(6, BOX_MASK);
            try a.compareRegister64(5, 6);
            const needle_not_nan_box = try a.branchConditionPlaceholder(.hs);
            try emitLslImm64(&a, 12, 5, 1);
            try a.movImmediate64(7, NAN_SHIFTED_INF);
            try a.compareRegister64(12, 7);
            const needle_not_nan_exp = try a.branchConditionPlaceholder(.ls);
            if (op == .index_of) {
                // Strict equality (`===`): NaN never equals any value -> O(1) not_found.
                nan_fast_done = try a.branchPlaceholder();
            } else {
                // SameValueZero (`includes`): match ANY IEEE-754 NaN element.
                const nan_empty = try a.branchZero64Placeholder(4);
                const nan_loop = a.position();
                try a.emit32(0xf840_8400 | (1 << 5) | 9); // LDR X9, [x1], #8
                try a.compareRegister64(9, 6);
                const elem_not_nan_1 = try a.branchConditionPlaceholder(.hs);
                try emitLslImm64(&a, 10, 9, 1);
                try a.compareRegister64(10, 7);
                const elem_not_nan_2 = try a.branchConditionPlaceholder(.ls);
                try a.store64(2, 0, @offsetOf(ArrayKernelArgs, "out_value"));
                nan_includes_hit = try a.branchPlaceholder();
                const nan_next = a.position();
                try a.patchConditionBranch(elem_not_nan_1, nan_next);
                try a.patchConditionBranch(elem_not_nan_2, nan_next);
                try a.addImmediate64(2, 2, 1);
                try a.subtractImmediateSetFlags64(4, 4, 1);
                const nan_back = try a.branchConditionPlaceholder(.ne);
                try a.patchConditionBranch(nan_back, nan_loop);
                try a.patchCompareBranch(nan_empty, a.position());
                nan_fast_done = try a.branchPlaceholder();
            }
            const not_nan_needle = a.position();
            try a.patchConditionBranch(needle_not_nan_box, not_nan_needle);
            try a.patchConditionBranch(needle_not_nan_exp, not_nan_needle);

            const empty_done = try a.branchZero64Placeholder(4);

            // Check if needle is +0.0 or -0.0: (needle << 1) == 0.
            try emitLslImm64(&a, 12, 5, 1);
            const non_zero_path = try a.branchNotZero64Placeholder(12);

            // ---- Zero-matching path (+0.0 or -0.0) ----
            {
                try a.compareImmediate64(4, 2);
                const skip_vec = try a.branchConditionPlaceholder(.lo);
                const vec_loop = a.position();
                try a.emit32(0x3cc1_0400 | (1 << 5) | 0); // LDR Q0, [x1], #16
                try a.emit32(0x4f41_5400 | (0 << 5) | 0); // SHL V0.2D, V0.2D, #1
                try a.emit32(0x4ee0_9800 | (0 << 5) | 0); // CMEQ V0.2D, V0.2D, #0
                try a.emit32(0x4e08_3c00 | (0 << 5) | 9); // UMOV X9, V0.D[0]
                try a.emit32(0x4e18_3c00 | (0 << 5) | 10); // UMOV X10, V0.D[1]
                try a.emit32(0xaa00_0000 | (10 << 16) | (9 << 5) | 11); // ORR X11, X9, X10
                const found_vec = try a.branchNotZero64Placeholder(11);
                try a.addImmediate64(2, 2, 2);
                try a.subtractImmediate64(4, 4, 2);
                try a.compareImmediate64(4, 2);
                const back_vec = try a.branchConditionPlaceholder(.hs);
                try a.patchConditionBranch(back_vec, vec_loop);
                try a.patchConditionBranch(skip_vec, a.position());

                // Scalar tail (0 or 1 element)
                const skip_tail = try a.branchZero64Placeholder(4);
                try a.emit32(0xf840_8400 | (1 << 5) | 9); // LDR X9, [x1], #8
                try emitLslImm64(&a, 9, 9, 1);
                const miss_tail = try a.branchNotZero64Placeholder(9);
                try a.store64(2, 0, @offsetOf(ArrayKernelArgs, "out_value"));
                const tail_done = try a.branchPlaceholder();

                // Found in vector: if X9 != 0 => idx, else => idx + 1
                try a.patchCompareBranch(found_vec, a.position());
                const lane0_hit = try a.branchNotZero64Placeholder(9);
                try a.addImmediate64(2, 2, 1);
                try a.patchCompareBranch(lane0_hit, a.position());
                try a.store64(2, 0, @offsetOf(ArrayKernelArgs, "out_value"));

                try a.patchCompareBranch(skip_tail, a.position());
                try a.patchCompareBranch(miss_tail, a.position());
                try a.patchBranch(tail_done, a.position());
            }
            const zero_done = try a.branchPlaceholder();

            // ---- General exact 64-bit equality path ----
            try a.patchCompareBranch(non_zero_path, a.position());
            {
                try a.emit32(0x4e08_0c00 | (5 << 5) | 2); // DUP V2.2D, X5
                try a.compareImmediate64(4, 2);
                const skip_vec = try a.branchConditionPlaceholder(.lo);
                const vec_loop = a.position();
                try a.emit32(0x3cc1_0400 | (1 << 5) | 0); // LDR Q0, [x1], #16
                try a.emit32(0x6ee0_8c00 | (2 << 16) | (0 << 5) | 0); // CMEQ V0.2D, V0.2D, V2.2D
                try a.emit32(0x4e08_3c00 | (0 << 5) | 9); // UMOV X9, V0.D[0]
                try a.emit32(0x4e18_3c00 | (0 << 5) | 10); // UMOV X10, V0.D[1]
                try a.emit32(0xaa00_0000 | (10 << 16) | (9 << 5) | 11); // ORR X11, X9, X10
                const found_vec = try a.branchNotZero64Placeholder(11);
                try a.addImmediate64(2, 2, 2);
                try a.subtractImmediate64(4, 4, 2);
                try a.compareImmediate64(4, 2);
                const back_vec = try a.branchConditionPlaceholder(.hs);
                try a.patchConditionBranch(back_vec, vec_loop);
                try a.patchConditionBranch(skip_vec, a.position());

                const skip_tail = try a.branchZero64Placeholder(4);
                try a.emit32(0xf840_8400 | (1 << 5) | 9); // LDR X9, [x1], #8
                try a.compareRegister64(9, 5);
                const miss_tail = try a.branchConditionPlaceholder(.ne);
                try a.store64(2, 0, @offsetOf(ArrayKernelArgs, "out_value"));
                const tail_done = try a.branchPlaceholder();

                try a.patchCompareBranch(found_vec, a.position());
                const lane0_hit = try a.branchNotZero64Placeholder(9);
                try a.addImmediate64(2, 2, 1);
                try a.patchCompareBranch(lane0_hit, a.position());
                try a.store64(2, 0, @offsetOf(ArrayKernelArgs, "out_value"));

                try a.patchCompareBranch(skip_tail, a.position());
                try a.patchConditionBranch(miss_tail, a.position());
                try a.patchBranch(tail_done, a.position());
            }

            try a.patchBranch(zero_done, a.position());
            try a.patchCompareBranch(empty_done, a.position());
            if (nan_fast_done) |nb| try a.patchBranch(nb, a.position());
            if (nan_includes_hit) |nh| try a.patchBranch(nh, a.position());
        },
        .fill_packed => {
            // Write-barrier guard: only bail when BOTH gc write-barrier is active
            // AND fill value is a managed pointer (Tag.object=1 or Tag.string=2).
            try emitTstBit64(&a, 9, 3); // flag_gc_write_barrier_needed
            const no_wb = try a.branchConditionPlaceholder(.eq);
            try a.movImmediate64(6, TAG_MASK);
            try a.andRegister64(12, 5, 6);
            try a.movImmediate64(7, TAG_OBJECT_PREFIX);
            try a.compareRegister64(12, 7);
            try br_wb.append(allocator, try a.branchConditionPlaceholder(.eq));
            try a.movImmediate64(7, TAG_STRING_PREFIX);
            try a.compareRegister64(12, 7);
            try br_wb.append(allocator, try a.branchConditionPlaceholder(.eq));
            try a.patchConditionBranch(no_wb, a.position());

            const empty_done = try a.branchZero64Placeholder(4);
            try a.emit32(0x4e08_0c00 | (5 << 5) | 0); // DUP V0.2D, X5
            try a.compareImmediate64(4, 2);
            const skip_vec = try a.branchConditionPlaceholder(.lo);
            const vec_loop = a.position();
            try a.emit32(0x3c81_0400 | (1 << 5) | 0); // STR Q0, [x1], #16
            try a.subtractImmediate64(4, 4, 2);
            try a.compareImmediate64(4, 2);
            const back_vec = try a.branchConditionPlaceholder(.hs);
            try a.patchConditionBranch(back_vec, vec_loop);
            try a.patchConditionBranch(skip_vec, a.position());

            const skip_tail = try a.branchZero64Placeholder(4);
            try a.emit32(0xf800_8400 | (1 << 5) | 5); // STR X5, [x1], #8
            try a.patchCompareBranch(skip_tail, a.position());
            try a.patchCompareBranch(empty_done, a.position());
        },
        .validate_all_numbers => {
            try a.movImmediate64(6, BOX_MASK);
            try a.emit32(0x4e08_0c00 | (6 << 5) | 2); // DUP V2.2D, X6
            const empty_done = try a.branchZero64Placeholder(4);
            try a.compareImmediate64(4, 2);
            const skip_vec = try a.branchConditionPlaceholder(.lo);
            const vec_loop = a.position();
            try a.emit32(0x3cc1_0400 | (1 << 5) | 0); // LDR Q0, [x1], #16
            // Boxed iff unsigned lane >= BOX_MASK (CMHS V0.2D, V0.2D, V2.2D)
            try a.emit32(0x6ee0_3c00 | (2 << 16) | (0 << 5) | 0);
            try a.emit32(0x4e08_3c00 | (0 << 5) | 9); // UMOV X9, V0.D[0]
            try a.emit32(0x4e18_3c00 | (0 << 5) | 10); // UMOV X10, V0.D[1]
            try a.emit32(0xaa00_0000 | (10 << 16) | (9 << 5) | 11); // ORR X11, X9, X10
            const bail_vec = try a.branchNotZero64Placeholder(11);
            try a.addImmediate64(2, 2, 2);
            try a.subtractImmediate64(4, 4, 2);
            try a.compareImmediate64(4, 2);
            const back_vec = try a.branchConditionPlaceholder(.hs);
            try a.patchConditionBranch(back_vec, vec_loop);
            try a.patchConditionBranch(skip_vec, a.position());

            const skip_tail = try a.branchZero64Placeholder(4);
            try a.emit32(0xf840_8400 | (1 << 5) | 9); // LDR X9, [x1], #8
            try a.compareRegister64(9, 6);
            const bail_tail = try a.branchConditionPlaceholder(.hs);
            try a.patchCompareBranch(skip_tail, a.position());
            try a.patchCompareBranch(empty_done, a.position());
            const all_ok = try a.branchPlaceholder();

            // Record exact failing index on vector bailout!
            try a.patchCompareBranch(bail_vec, a.position());
            const lane0_bad = try a.branchNotZero64Placeholder(9);
            try a.addImmediate64(2, 2, 1);
            try a.patchCompareBranch(lane0_bad, a.position());
            try a.patchConditionBranch(bail_tail, a.position());
            try a.store64(2, 0, @offsetOf(ArrayKernelArgs, "out_value"));
            try br_non_num.append(allocator, try a.branchPlaceholder());

            try a.patchBranch(all_ok, a.position());
        },
        .sum_packed_numbers => {
            // Exact left-to-right IEEE-754 f64 accumulation seeded from `needle_or_init`,
            // guarding both `needle_or_init` and every element for unboxed number (`< BOX_MASK`).
            try a.movImmediate64(6, BOX_MASK);
            try a.compareRegister64(5, 6);
            const bail_init = try a.branchConditionPlaceholder(.hs);
            try a.emit32(0x9e67_0000 | (5 << 5) | 0); // FMOV D0, X5
            const empty_done = try a.branchZero64Placeholder(4);
            const loop_top = a.position();
            try a.emit32(0xf840_8400 | (1 << 5) | 9); // LDR X9, [x1], #8
            try a.compareRegister64(9, 6);
            const bail_box = try a.branchConditionPlaceholder(.hs);
            try a.emit32(0x9e67_0000 | (9 << 5) | 1); // FMOV D1, X9
            try a.emit32(0x1e60_2800 | (1 << 16) | (0 << 5) | 0); // FADD D0, D0, D1
            try a.addImmediate64(2, 2, 1);
            try a.subtractImmediateSetFlags64(4, 4, 1);
            const back = try a.branchConditionPlaceholder(.ne);
            try a.patchConditionBranch(back, loop_top);
            try a.patchCompareBranch(empty_done, a.position());
            try a.emit32(0x9e66_0000 | (0 << 5) | 9); // FMOV X9, D0
            // Canonicalize any negative quiet NaN (`>= BOX_MASK`) to `CANON_NAN`.
            try a.compareRegister64(9, 6);
            const ok_nan = try a.branchConditionPlaceholder(.lo);
            try a.movImmediate64(9, CANON_NAN);
            try a.patchConditionBranch(ok_nan, a.position());
            try a.store64(9, 0, @offsetOf(ArrayKernelArgs, "out_value"));
            const ok_br = try a.branchPlaceholder();

            try a.patchConditionBranch(bail_init, a.position());
            try a.movImmediate64(12, not_found);
            try a.store64(12, 0, @offsetOf(ArrayKernelArgs, "out_value"));
            try br_non_num.append(allocator, try a.branchPlaceholder());

            try a.patchConditionBranch(bail_box, a.position());
            try a.store64(2, 0, @offsetOf(ArrayKernelArgs, "out_value"));
            try br_non_num.append(allocator, try a.branchPlaceholder());

            try a.patchBranch(ok_br, a.position());
        },
    }

    try a.movImmediate32(0, @intCast(@intFromEnum(Status.ok)));
    try ret_branches.emit(&a);

    const stubs = [_]struct { list: *std.ArrayListUnmanaged(usize), status: Status, is_uncond: bool }{
        .{ .list = &br_holes, .status = .fallback_holes, .is_uncond = false },
        .{ .list = &br_proto, .status = .fallback_proto_dirty, .is_uncond = false },
        .{ .list = &br_exotic, .status = .fallback_exotic, .is_uncond = false },
        .{ .list = &br_wb, .status = .fallback_write_barrier, .is_uncond = false },
        .{ .list = &br_str, .status = .fallback_string_eq, .is_uncond = false },
        .{ .list = &br_non_num, .status = .fallback_non_number, .is_uncond = true },
        .{ .list = &br_oob, .status = .trap_out_of_bounds, .is_uncond = false },
    };
    for (stubs) |st| {
        if (st.list.items.len == 0) continue;
        const pos = a.position();
        for (st.list.items) |br| {
            if (st.is_uncond)
                try a.patchBranch(br, pos)
            else
                try a.patchConditionBranch(br, pos);
        }
        try a.movImmediate32(0, @intCast(@intFromEnum(st.status)));
        try ret_branches.emit(&a);
    }

    try ret_branches.patchAll(&a, a.position());
    try a.ret();

    const code = try allocator.dupe(u8, a.bytes());
    errdefer allocator.free(code);
    const out = CompiledArrayKernel{
        .allocator = allocator,
        .op = op,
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
// Strictly volatile registers on BOTH SysV & Win64:
//   r11 : *ArrayKernelArgs
//   r8  : current element pointer (`elements + start * 8`)
//   r9  : current logical index `idx`
//   rcx : remaining element count `rem`
//   r10 : needle_or_init
//   rax, rdx : scratch / return status
//   xmm0..xmm3 : volatile 128-bit SIMD regs

fn arrArgMem(comptime field: []const u8) x86_64.Mem {
    return x86_64.Mem.baseDisp(.r11, @intCast(@offsetOf(ArrayKernelArgs, field)));
}

fn compileX86_64(
    allocator: std.mem.Allocator,
    op: ArrayOp,
    abi: TargetAbi,
    mitigations: MitigationPolicy,
) CompileError!CompiledArrayKernel {
    var asm_ = try x86_64.Assembler.initDynamic(allocator, 256);
    defer asm_.deinit();

    var ret_branches = x86_64.ReturnBranches.init(allocator);
    defer ret_branches.deinit();
    var br_holes: std.ArrayListUnmanaged(usize) = .empty;
    defer br_holes.deinit(allocator);
    var br_proto: std.ArrayListUnmanaged(usize) = .empty;
    defer br_proto.deinit(allocator);
    var br_exotic: std.ArrayListUnmanaged(usize) = .empty;
    defer br_exotic.deinit(allocator);
    var br_wb: std.ArrayListUnmanaged(usize) = .empty;
    defer br_wb.deinit(allocator);
    var br_str: std.ArrayListUnmanaged(usize) = .empty;
    defer br_str.deinit(allocator);
    var br_non_num: std.ArrayListUnmanaged(usize) = .empty;
    defer br_non_num.deinit(allocator);
    var br_oob: std.ArrayListUnmanaged(usize) = .empty;
    defer br_oob.deinit(allocator);

    if (mitigations.x86_cet_ibt) try asm_.endbr64();
    try asm_.pushReg(.rbp);
    try asm_.movReg64(.rbp, .rsp);

    const arg0: x86_64.Reg = if (abi == .windows_x86_64) .rcx else .rdi;
    try asm_.movReg64(.r11, arg0);

    // Preheader flags checks
    try asm_.load64(.rax, arrArgMem("flags"));
    try asm_.aluImm64(.and_, .rax, flag_has_holes);
    try asm_.testReg64(.rax, .rax);
    try br_holes.append(allocator, try asm_.jccPlaceholder(.ne));

    try asm_.load64(.rax, arrArgMem("flags"));
    try asm_.aluImm64(.and_, .rax, flag_proto_dirty);
    try asm_.testReg64(.rax, .rax);
    try br_proto.append(allocator, try asm_.jccPlaceholder(.ne));

    try asm_.load64(.rax, arrArgMem("flags"));
    try asm_.aluImm64(.and_, .rax, flag_has_accessors_or_proxy);
    try asm_.testReg64(.rax, .rax);
    try br_exotic.append(allocator, try asm_.jccPlaceholder(.ne));

    // Overflow-free bounds checks: len <= capacity && end <= len && start <= end
    try asm_.load64(.rax, arrArgMem("len"));
    try asm_.load64(.rdx, arrArgMem("capacity"));
    try asm_.aluReg64(.cmp, .rax, .rdx);
    try br_oob.append(allocator, try asm_.jccPlaceholder(.a));
    // Guard `capacity` against `start << 3` overflow without clobbering
    // `r11` (which holds `arr_arg_base`).
    try asm_.movImm64(.rcx, std.math.maxInt(u64) >> 3);
    try asm_.aluReg64(.cmp, .rdx, .rcx);
    try br_oob.append(allocator, try asm_.jccPlaceholder(.a));

    try asm_.load64(.rcx, arrArgMem("end"));
    try asm_.aluReg64(.cmp, .rcx, .rax);
    try br_oob.append(allocator, try asm_.jccPlaceholder(.a));

    try asm_.load64(.r9, arrArgMem("start"));
    try asm_.aluReg64(.cmp, .r9, .rcx);
    try br_oob.append(allocator, try asm_.jccPlaceholder(.a));

    // rcx = rem = end - start; null-pointer guard when rem > 0; r8 = elements + (start << 3)
    try asm_.aluReg64(.sub, .rcx, .r9);
    try asm_.load64(.r8, arrArgMem("elements"));
    try asm_.testReg64(.rcx, .rcx);
    const skip_null_chk = try asm_.jccPlaceholder(.e);
    try asm_.testReg64(.r8, .r8);
    try br_oob.append(allocator, try asm_.jccPlaceholder(.e));
    try asm_.patchRel32(skip_null_chk, asm_.position());
    try asm_.movReg64(.rax, .r9);
    try asm_.shiftImm64(.shl, .rax, 3);
    try asm_.aluReg64(.add, .r8, .rax);
    try asm_.load64(.r10, arrArgMem("needle_or_init"));

    switch (op) {
        .index_of, .includes => {
            // Bail out if caller flagged value-equality needle (e.g. BigInt)
            // or if needle is a boxed string: (needle & TAG_MASK) == TAG_STRING_PREFIX
            try asm_.load64(.rax, arrArgMem("flags"));
            try asm_.aluImm64(.and_, .rax, flag_needle_value_eq_needed);
            try asm_.testReg64(.rax, .rax);
            try br_str.append(allocator, try asm_.jccPlaceholder(.ne));
            try asm_.movImm64(.rax, TAG_MASK);
            try asm_.aluReg64(.and_, .rax, .r10);
            try asm_.movImm64(.rdx, TAG_STRING_PREFIX);
            try asm_.aluReg64(.cmp, .rax, .rdx);
            try br_str.append(allocator, try asm_.jccPlaceholder(.e));

            // Default out_value = not_found
            try asm_.movImm64(.rax, not_found);
            try asm_.store64(arrArgMem("out_value"), .rax);

            // Detect ANY IEEE-754 NaN (canonical or non-canonical):
            //   bits < BOX_MASK && (bits << 1) > 0xFFE0_0000_0000_0000 (#188).
            const NAN_SHIFTED_INF: u64 = 0xffe0_0000_0000_0000;
            var nan_fast_done: ?usize = null;
            var nan_includes_hit: ?usize = null;
            try asm_.movImm64(.rdx, BOX_MASK);
            try asm_.aluReg64(.cmp, .r10, .rdx);
            const needle_not_nan_box = try asm_.jccPlaceholder(.ae);
            try asm_.movReg64(.rax, .r10);
            try asm_.shiftImm64(.shl, .rax, 1);
            try asm_.movImm64(.rdx, NAN_SHIFTED_INF);
            try asm_.aluReg64(.cmp, .rax, .rdx);
            const needle_not_nan_exp = try asm_.jccPlaceholder(.be);
            if (op == .index_of) {
                nan_fast_done = try asm_.jmpPlaceholder();
            } else {
                // SameValueZero (`includes`): match ANY IEEE-754 NaN element.
                try asm_.testReg64(.rcx, .rcx);
                const nan_empty = try asm_.jccPlaceholder(.e);
                try asm_.movImm64(.r10, BOX_MASK); // r10 no longer needed in NaN-only path
                const nan_loop = asm_.position();
                try asm_.load64(.rax, x86_64.Mem.baseDisp(.r8, 0));
                try asm_.aluReg64(.cmp, .rax, .r10);
                const elem_not_nan_1 = try asm_.jccPlaceholder(.ae);
                try asm_.shiftImm64(.shl, .rax, 1);
                try asm_.aluReg64(.cmp, .rax, .rdx);
                const elem_not_nan_2 = try asm_.jccPlaceholder(.be);
                try asm_.store64(arrArgMem("out_value"), .r9);
                nan_includes_hit = try asm_.jmpPlaceholder();
                const nan_next = asm_.position();
                try asm_.patchRel32(elem_not_nan_1, nan_next);
                try asm_.patchRel32(elem_not_nan_2, nan_next);
                try asm_.aluImm64(.add, .r8, 8);
                try asm_.aluImm64(.add, .r9, 1);
                try asm_.aluImm64(.sub, .rcx, 1);
                const nan_back = try asm_.jccPlaceholder(.ne);
                try asm_.patchRel32(nan_back, nan_loop);
                try asm_.patchRel32(nan_empty, asm_.position());
                nan_fast_done = try asm_.jmpPlaceholder();
            }
            const not_nan_needle = asm_.position();
            try asm_.patchRel32(needle_not_nan_box, not_nan_needle);
            try asm_.patchRel32(needle_not_nan_exp, not_nan_needle);

            try asm_.testReg64(.rcx, .rcx);
            const empty_done = try asm_.jccPlaceholder(.e);

            // Check if needle is +0.0 or -0.0: (r10 << 1) == 0
            try asm_.movReg64(.rax, .r10);
            try asm_.shiftImm64(.shl, .rax, 1);
            try asm_.testReg64(.rax, .rax);
            const non_zero_path = try asm_.jccPlaceholder(.ne);

            // Zero-matching path (+0.0 / -0.0)
            {
                try asm_.pxor(.xmm2, .xmm2);
                try asm_.aluImm64(.cmp, .rcx, 2);
                const skip_vec = try asm_.jccPlaceholder(.b);
                const vec_loop = asm_.position();
                try asm_.loadDqu(.xmm0, x86_64.Mem.baseDisp(.r8, 0));
                try asm_.psllqImm(.xmm0, 1);
                try asm_.pcmpeqq(.xmm0, .xmm2);
                try asm_.pmovmskb(.rax, .xmm0);
                try asm_.testReg32(.rax, .rax);
                const found_vec = try asm_.jccPlaceholder(.ne);
                try asm_.aluImm64(.add, .r8, 16);
                try asm_.aluImm64(.add, .r9, 2);
                try asm_.aluImm64(.sub, .rcx, 2);
                try asm_.aluImm64(.cmp, .rcx, 2);
                const back_vec = try asm_.jccPlaceholder(.ae);
                try asm_.patchRel32(back_vec, vec_loop);
                try asm_.patchRel32(skip_vec, asm_.position());

                try asm_.testReg64(.rcx, .rcx);
                const skip_tail = try asm_.jccPlaceholder(.e);
                try asm_.load64(.rax, x86_64.Mem.baseDisp(.r8, 0));
                try asm_.shiftImm64(.shl, .rax, 1);
                try asm_.testReg64(.rax, .rax);
                const miss_tail = try asm_.jccPlaceholder(.ne);
                try asm_.store64(arrArgMem("out_value"), .r9);
                const tail_done = try asm_.jmpPlaceholder();

                try asm_.patchRel32(found_vec, asm_.position());
                // Low byte of pmovmskb mask (bit 0) indicates lane 0 match.
                try asm_.aluImm32(.and_, .rax, 1);
                try asm_.testReg32(.rax, .rax);
                const lane0_hit = try asm_.jccPlaceholder(.ne);
                try asm_.aluImm64(.add, .r9, 1);
                try asm_.patchRel32(lane0_hit, asm_.position());
                try asm_.store64(arrArgMem("out_value"), .r9);

                try asm_.patchRel32(skip_tail, asm_.position());
                try asm_.patchRel32(miss_tail, asm_.position());
                try asm_.patchRel32(tail_done, asm_.position());
            }
            const zero_done = try asm_.jmpPlaceholder();

            // General exact 64-bit equality path
            try asm_.patchRel32(non_zero_path, asm_.position());
            {
                try asm_.movqFromGpr(.xmm2, .r10);
                try asm_.punpcklqdq(.xmm2, .xmm2);
                try asm_.aluImm64(.cmp, .rcx, 2);
                const skip_vec = try asm_.jccPlaceholder(.b);
                const vec_loop = asm_.position();
                try asm_.loadDqu(.xmm0, x86_64.Mem.baseDisp(.r8, 0));
                try asm_.pcmpeqq(.xmm0, .xmm2);
                try asm_.pmovmskb(.rax, .xmm0);
                try asm_.testReg32(.rax, .rax);
                const found_vec = try asm_.jccPlaceholder(.ne);
                try asm_.aluImm64(.add, .r8, 16);
                try asm_.aluImm64(.add, .r9, 2);
                try asm_.aluImm64(.sub, .rcx, 2);
                try asm_.aluImm64(.cmp, .rcx, 2);
                const back_vec = try asm_.jccPlaceholder(.ae);
                try asm_.patchRel32(back_vec, vec_loop);
                try asm_.patchRel32(skip_vec, asm_.position());

                try asm_.testReg64(.rcx, .rcx);
                const skip_tail = try asm_.jccPlaceholder(.e);
                try asm_.load64(.rax, x86_64.Mem.baseDisp(.r8, 0));
                try asm_.aluReg64(.cmp, .rax, .r10);
                const miss_tail = try asm_.jccPlaceholder(.ne);
                try asm_.store64(arrArgMem("out_value"), .r9);
                const tail_done = try asm_.jmpPlaceholder();

                try asm_.patchRel32(found_vec, asm_.position());
                try asm_.aluImm32(.and_, .rax, 1);
                try asm_.testReg32(.rax, .rax);
                const lane0_hit = try asm_.jccPlaceholder(.ne);
                try asm_.aluImm64(.add, .r9, 1);
                try asm_.patchRel32(lane0_hit, asm_.position());
                try asm_.store64(arrArgMem("out_value"), .r9);

                try asm_.patchRel32(skip_tail, asm_.position());
                try asm_.patchRel32(miss_tail, asm_.position());
                try asm_.patchRel32(tail_done, asm_.position());
            }

            try asm_.patchRel32(zero_done, asm_.position());
            try asm_.patchRel32(empty_done, asm_.position());
            if (nan_fast_done) |nb| try asm_.patchRel32(nb, asm_.position());
            if (nan_includes_hit) |nh| try asm_.patchRel32(nh, asm_.position());
        },
        .fill_packed => {
            try asm_.load64(.rax, arrArgMem("flags"));
            try asm_.aluImm64(.and_, .rax, flag_gc_write_barrier_needed);
            try asm_.testReg64(.rax, .rax);
            const no_wb = try asm_.jccPlaceholder(.e);
            try asm_.movImm64(.rax, TAG_MASK);
            try asm_.aluReg64(.and_, .rax, .r10);
            try asm_.movImm64(.rdx, TAG_OBJECT_PREFIX);
            try asm_.aluReg64(.cmp, .rax, .rdx);
            try br_wb.append(allocator, try asm_.jccPlaceholder(.e));
            try asm_.movImm64(.rdx, TAG_STRING_PREFIX);
            try asm_.aluReg64(.cmp, .rax, .rdx);
            try br_wb.append(allocator, try asm_.jccPlaceholder(.e));
            try asm_.patchRel32(no_wb, asm_.position());

            try asm_.testReg64(.rcx, .rcx);
            const empty_done = try asm_.jccPlaceholder(.e);
            try asm_.movqFromGpr(.xmm0, .r10);
            try asm_.punpcklqdq(.xmm0, .xmm0);
            try asm_.aluImm64(.cmp, .rcx, 2);
            const skip_vec = try asm_.jccPlaceholder(.b);
            const vec_loop = asm_.position();
            try asm_.storeDqu(x86_64.Mem.baseDisp(.r8, 0), .xmm0);
            try asm_.aluImm64(.add, .r8, 16);
            try asm_.aluImm64(.sub, .rcx, 2);
            try asm_.aluImm64(.cmp, .rcx, 2);
            const back_vec = try asm_.jccPlaceholder(.ae);
            try asm_.patchRel32(back_vec, vec_loop);
            try asm_.patchRel32(skip_vec, asm_.position());

            try asm_.testReg64(.rcx, .rcx);
            const skip_tail = try asm_.jccPlaceholder(.e);
            try asm_.store64(x86_64.Mem.baseDisp(.r8, 0), .r10);
            try asm_.patchRel32(skip_tail, asm_.position());
            try asm_.patchRel32(empty_done, asm_.position());
        },
        .validate_all_numbers => {
            try asm_.movImm64(.rdx, BOX_MASK);
            try asm_.movqFromGpr(.xmm2, .rdx);
            try asm_.punpcklqdq(.xmm2, .xmm2);
            try asm_.testReg64(.rcx, .rcx);
            const empty_done = try asm_.jccPlaceholder(.e);
            try asm_.aluImm64(.cmp, .rcx, 2);
            const skip_vec = try asm_.jccPlaceholder(.b);
            const vec_loop = asm_.position();
            try asm_.loadDqu(.xmm0, x86_64.Mem.baseDisp(.r8, 0));
            // Boxed iff (elem & BOX_MASK) == BOX_MASK
            try asm_.pand(.xmm0, .xmm2);
            try asm_.pcmpeqq(.xmm0, .xmm2);
            try asm_.pmovmskb(.rax, .xmm0);
            try asm_.testReg32(.rax, .rax);
            const bail_vec = try asm_.jccPlaceholder(.ne);
            try asm_.aluImm64(.add, .r8, 16);
            try asm_.aluImm64(.add, .r9, 2);
            try asm_.aluImm64(.sub, .rcx, 2);
            try asm_.aluImm64(.cmp, .rcx, 2);
            const back_vec = try asm_.jccPlaceholder(.ae);
            try asm_.patchRel32(back_vec, vec_loop);
            try asm_.patchRel32(skip_vec, asm_.position());

            try asm_.testReg64(.rcx, .rcx);
            const skip_tail = try asm_.jccPlaceholder(.e);
            try asm_.load64(.rax, x86_64.Mem.baseDisp(.r8, 0));
            try asm_.aluReg64(.cmp, .rax, .rdx);
            const bail_tail = try asm_.jccPlaceholder(.ae);
            try asm_.patchRel32(skip_tail, asm_.position());
            try asm_.patchRel32(empty_done, asm_.position());
            const all_ok = try asm_.jmpPlaceholder();

            try asm_.patchRel32(bail_vec, asm_.position());
            try asm_.aluImm32(.and_, .rax, 1);
            try asm_.testReg32(.rax, .rax);
            const lane0_bad = try asm_.jccPlaceholder(.ne);
            try asm_.aluImm64(.add, .r9, 1);
            try asm_.patchRel32(lane0_bad, asm_.position());
            try asm_.patchRel32(bail_tail, asm_.position());
            try asm_.store64(arrArgMem("out_value"), .r9);
            try br_non_num.append(allocator, try asm_.jmpPlaceholder());

            try asm_.patchRel32(all_ok, asm_.position());
        },
        .sum_packed_numbers => {
            try asm_.movImm64(.rdx, BOX_MASK);
            try asm_.aluReg64(.cmp, .r10, .rdx);
            const bail_init = try asm_.jccPlaceholder(.ae);
            try asm_.movqFromGpr(.xmm0, .r10);
            try asm_.testReg64(.rcx, .rcx);
            const empty_done = try asm_.jccPlaceholder(.e);
            const loop_top = asm_.position();
            try asm_.load64(.rax, x86_64.Mem.baseDisp(.r8, 0));
            try asm_.aluReg64(.cmp, .rax, .rdx);
            const bail_box = try asm_.jccPlaceholder(.ae);
            try asm_.movqFromGpr(.xmm1, .rax);
            try asm_.addsd(.xmm0, .xmm1);
            try asm_.aluImm64(.add, .r8, 8);
            try asm_.aluImm64(.add, .r9, 1);
            try asm_.aluImm64(.sub, .rcx, 1);
            const back = try asm_.jccPlaceholder(.ne);
            try asm_.patchRel32(back, loop_top);
            try asm_.patchRel32(empty_done, asm_.position());
            try asm_.movqToGpr(.rax, .xmm0);
            // Canonicalize x86-64 negative qNaN (0xFFF8...) so it never collides with BOX_MASK.
            try asm_.aluReg64(.cmp, .rax, .rdx);
            const ok_nan = try asm_.jccPlaceholder(.b);
            try asm_.movImm64(.rax, CANON_NAN);
            try asm_.patchRel32(ok_nan, asm_.position());
            try asm_.store64(arrArgMem("out_value"), .rax);
            const ok_br = try asm_.jmpPlaceholder();

            try asm_.patchRel32(bail_init, asm_.position());
            try asm_.movImm64(.rax, not_found);
            try asm_.store64(arrArgMem("out_value"), .rax);
            try br_non_num.append(allocator, try asm_.jmpPlaceholder());

            try asm_.patchRel32(bail_box, asm_.position());
            try asm_.store64(arrArgMem("out_value"), .r9);
            try br_non_num.append(allocator, try asm_.jmpPlaceholder());

            try asm_.patchRel32(ok_br, asm_.position());
        },
    }

    try asm_.movImm32(.rax, @intCast(@intFromEnum(Status.ok)));
    try ret_branches.emit(&asm_);

    const stubs = [_]struct { list: *std.ArrayListUnmanaged(usize), status: Status }{
        .{ .list = &br_holes, .status = .fallback_holes },
        .{ .list = &br_proto, .status = .fallback_proto_dirty },
        .{ .list = &br_exotic, .status = .fallback_exotic },
        .{ .list = &br_wb, .status = .fallback_write_barrier },
        .{ .list = &br_str, .status = .fallback_string_eq },
        .{ .list = &br_non_num, .status = .fallback_non_number },
        .{ .list = &br_oob, .status = .trap_out_of_bounds },
    };
    for (stubs) |st| {
        if (st.list.items.len == 0) continue;
        const pos = asm_.position();
        for (st.list.items) |br| try asm_.patchRel32(br, pos);
        try asm_.movImm32(.rax, @intCast(@intFromEnum(st.status)));
        try ret_branches.emit(&asm_);
    }

    const epilogue_offset = asm_.position();
    try ret_branches.patchAll(&asm_, epilogue_offset);
    try asm_.popReg(.rbp);
    try asm_.ret();

    const code = try allocator.dupe(u8, asm_.bytes());
    errdefer allocator.free(code);
    const out = CompiledArrayKernel{
        .allocator = allocator,
        .op = op,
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
// Tests: 6-ABI verification + live Apple Silicon execution differentials
// ===========================================================================

fn encodeNum(x: f64) u64 {
    if (std.math.isNan(x)) return CANON_NAN;
    return @bitCast(x);
}

test "packed_array_kernels: all 5 ops compile deterministically and verify across all 6 ABIs (#472 / #484 / #1263)" {
    const alloc = std.testing.allocator;
    const abis = [_]TargetAbi{
        .darwin_aarch64,
        .linux_aarch64,
        .windows_aarch64,
        .darwin_x86_64,
        .linux_x86_64,
        .windows_x86_64,
    };
    const ops = [_]ArrayOp{ .index_of, .includes, .fill_packed, .validate_all_numbers, .sum_packed_numbers };

    for (abis) |abi| {
        const mit: MitigationPolicy = switch (abi) {
            .linux_x86_64 => .{ .x86_cet_ibt = true },
            .linux_aarch64 => .{ .aarch64_bti = true },
            else => .{},
        };
        for (ops) |op| {
            var k1 = try compile(alloc, op, abi, mit);
            defer k1.deinit();
            var k2 = try compile(alloc, op, abi, mit);
            defer k2.deinit();
            try std.testing.expectEqualSlices(u8, k1.code, k2.code);
            try k1.envelope().verify();
        }
    }
}

test "packed_array_kernels: live native indexOf, includes, fill, validate_all_numbers, and sum_packed_numbers differentials (#472 / #491 / #1263)" {
    if (comptime !executable_memory.supported) return;
    const host_abi = TargetAbi.host() orelse return;
    const alloc = std.testing.allocator;

    var kc_io = try compile(alloc, .index_of, host_abi, .{});
    defer kc_io.deinit();
    var k_io = try kc_io.publishHost();
    defer k_io.deinit();

    var kc_inc = try compile(alloc, .includes, host_abi, .{});
    defer kc_inc.deinit();
    var k_inc = try kc_inc.publishHost();
    defer k_inc.deinit();

    var kc_fill = try compile(alloc, .fill_packed, host_abi, .{});
    defer kc_fill.deinit();
    var k_fill = try kc_fill.publishHost();
    defer k_fill.deinit();

    var kc_val = try compile(alloc, .validate_all_numbers, host_abi, .{});
    defer kc_val.deinit();
    var k_val = try kc_val.publishHost();
    defer k_val.deinit();

    var kc_sum = try compile(alloc, .sum_packed_numbers, host_abi, .{});
    defer kc_sum.deinit();
    var k_sum = try kc_sum.publishHost();
    defer k_sum.deinit();

    // 1. indexOf vs includes across +0.0/-0.0, NaN, Inf, bool, null, undefined, object identity, and odd/even positions!
    const fake_obj_a: u64 = TAG_OBJECT_PREFIX | 0x0000_1234_5678;
    const fake_obj_b: u64 = TAG_OBJECT_PREFIX | 0x0000_9999_0000;
    const fake_str: u64 = TAG_STRING_PREFIX | 0x0000_0000_4200;
    var elems = [_]u64{
        encodeNum(1.0),
        encodeNum(-0.0), // index 1: -0.0 must match +0.0 AND -0.0!
        TAG_BOOLEAN_PREFIX | 1, // index 2: true
        UNDEFINED_BITS, // index 3: undefined
        CANON_NAN, // index 4: NaN (matches includes, NEVER indexOf!)
        NULL_BITS, // index 5: null
        fake_obj_a, // index 6: object identity
        encodeNum(0.0), // index 7: +0.0 (after -0.0 at index 1!)
        encodeNum(std.math.inf(f64)), // index 8: +Inf
    };

    var args = ArrayKernelArgs{
        .elements = @intFromPtr(&elems),
        .len = elems.len,
        .capacity = elems.len,
        .start = 0,
        .end = elems.len,
    };

    // Searching +0.0 finds -0.0 at index 1 for BOTH indexOf and includes!
    args.needle_or_init = encodeNum(0.0);
    try std.testing.expectEqual(Status.ok, k_io.call(&args));
    try std.testing.expectEqual(@as(u64, 1), args.out_value);
    try std.testing.expectEqual(Status.ok, k_inc.call(&args));
    try std.testing.expectEqual(@as(u64, 1), args.out_value);

    // Searching -0.0 from start=2 finds +0.0 at index 7 (odd tail slot)!
    args.start = 2;
    args.needle_or_init = encodeNum(-0.0);
    try std.testing.expectEqual(Status.ok, k_io.call(&args));
    try std.testing.expectEqual(@as(u64, 7), args.out_value);
    args.start = 0;

    // Searching NaN: indexOf MUST return not_found, includes MUST return 4!
    args.needle_or_init = CANON_NAN;
    try std.testing.expectEqual(Status.ok, k_io.call(&args));
    try std.testing.expectEqual(not_found, args.out_value);
    try std.testing.expectEqual(Status.ok, k_inc.call(&args));
    try std.testing.expectEqual(@as(u64, 4), args.out_value);

    // Exact matches on odd/even indices (undefined=3, null=5, obj_a=6, +Inf=8, missing obj_b=not_found)
    args.needle_or_init = UNDEFINED_BITS;
    try std.testing.expectEqual(Status.ok, k_io.call(&args));
    try std.testing.expectEqual(@as(u64, 3), args.out_value);

    args.needle_or_init = NULL_BITS;
    try std.testing.expectEqual(Status.ok, k_io.call(&args));
    try std.testing.expectEqual(@as(u64, 5), args.out_value);

    args.needle_or_init = fake_obj_a;
    try std.testing.expectEqual(Status.ok, k_io.call(&args));
    try std.testing.expectEqual(@as(u64, 6), args.out_value);

    args.needle_or_init = fake_obj_b;
    try std.testing.expectEqual(Status.ok, k_io.call(&args));
    try std.testing.expectEqual(not_found, args.out_value);

    args.needle_or_init = encodeNum(std.math.inf(f64));
    try std.testing.expectEqual(Status.ok, k_io.call(&args));
    try std.testing.expectEqual(@as(u64, 8), args.out_value);

    // String needle MUST bail out fail-closed to string equality!
    args.needle_or_init = fake_str;
    try std.testing.expectEqual(Status.fallback_string_eq, k_io.call(&args));
    try std.testing.expectEqual(Status.fallback_string_eq, k_inc.call(&args));

    // Preheader guards: holes, proto_dirty, exotic, OOB
    args.needle_or_init = encodeNum(1.0);
    args.flags = flag_has_holes;
    try std.testing.expectEqual(Status.fallback_holes, k_io.call(&args));
    args.flags = flag_proto_dirty;
    try std.testing.expectEqual(Status.fallback_proto_dirty, k_io.call(&args));
    args.flags = flag_has_accessors_or_proxy;
    try std.testing.expectEqual(Status.fallback_exotic, k_io.call(&args));
    args.flags = 0;
    args.end = elems.len + 1;
    try std.testing.expectEqual(Status.trap_out_of_bounds, k_io.call(&args));

    // 2. fill_packed write-barrier guard (primitive succeeds during marking; object/string bails!)
    var fbuf: [19]u64 = @splat(0);
    var fargs = ArrayKernelArgs{
        .elements = @intFromPtr(&fbuf),
        .len = fbuf.len,
        .capacity = fbuf.len,
        .start = 3,
        .end = 16,
        .needle_or_init = encodeNum(42.5),
        .flags = flag_gc_write_barrier_needed,
    };
    try std.testing.expectEqual(Status.ok, k_fill.call(&fargs));
    for (0..3) |i| try std.testing.expectEqual(@as(u64, 0), fbuf[i]);
    for (3..16) |i| try std.testing.expectEqual(encodeNum(42.5), fbuf[i]);
    for (16..19) |i| try std.testing.expectEqual(@as(u64, 0), fbuf[i]);

    fargs.needle_or_init = fake_obj_a;
    try std.testing.expectEqual(Status.fallback_write_barrier, k_fill.call(&fargs));
    fargs.needle_or_init = fake_str;
    try std.testing.expectEqual(Status.fallback_write_barrier, k_fill.call(&fargs));

    // 3. validate_all_numbers + sum_packed_numbers across edge lengths 0..65 & mid-array boxed deopt!
    const lengths = [_]usize{ 0, 1, 2, 3, 4, 5, 7, 16, 17, 65 };
    for (lengths) |n| {
        const nums = try alloc.alloc(u64, @max(n, 1));
        defer alloc.free(nums);
        var expected_sum: f64 = -0.0;
        for (0..n) |i| {
            const v: f64 = if (i == 0) -0.0 else @as(f64, @floatFromInt(@as(i64, @intCast(i)) - 10)) * 0.375;
            nums[i] = encodeNum(v);
            expected_sum += v;
        }
        var nargs = ArrayKernelArgs{
            .elements = @intFromPtr(nums.ptr),
            .len = n,
            .capacity = n,
            .start = 0,
            .end = n,
            .needle_or_init = encodeNum(-0.0),
        };
        try std.testing.expectEqual(Status.ok, k_val.call(&nargs));
        try std.testing.expectEqual(Status.ok, k_sum.call(&nargs));
        try std.testing.expectEqual(@as(u64, @bitCast(expected_sum)), nargs.out_value);

        // Inject a boxed value at every critical position (even lane, odd lane, tail) -> exact failing index!
        if (n > 0) {
            const bad_pos = n - 1;
            nums[bad_pos] = UNDEFINED_BITS;
            try std.testing.expectEqual(Status.fallback_non_number, k_val.call(&nargs));
            try std.testing.expectEqual(@as(u64, bad_pos), nargs.out_value);
            try std.testing.expectEqual(Status.fallback_non_number, k_sum.call(&nargs));
            try std.testing.expectEqual(@as(u64, bad_pos), nargs.out_value);
        }
    }
}
