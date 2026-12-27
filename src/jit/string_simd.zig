//! Native AArch64 NEON and x86-64 SSE2/SSE4.1 vectorized kernels for owned
//! string and JSON scanning, validation, search, and ASCII case pipelines
//! (#473 / #472 / #484 / #485 / #500 / #491 / #1264).
//!
//! Supported across all six target ABIs (`darwin_aarch64`, `linux_aarch64`,
//! `windows_aarch64`, `linux_x86_64`, `darwin_x86_64`, `windows_x86_64`) via a
//! uniform single-pointer C ABI (`fn (*StringKernelArgs) callconv(.c) u64`)
//! with BTI / CET IBT mitigations, strictly volatile registers (zero
//! callee-saved GPR/SIMD clobbers), and overflow-free slice bounds guards:
//!
//! - `is_ascii`: 16B/iter SIMD ASCII validation returning `len` if pure ASCII
//!   or the exact byte index of the first non-ASCII byte (`>= 0x80`).
//! - `json_scan_unescaped_prefix`: 16B/iter SIMD JSON escape scanner returning
//!   the exact byte offset of the first character requiring JSON escaping
//!   (`< 0x20`, `'"'`, `'\\'`, plus optional `>= 0x80` under `flag_strict_ascii`).
//! - `index_of_byte`: 16B/iter SIMD single-byte search from `start`, returning
//!   the first matching index or `not_found`.
//! - `index_of_substring`: 16B/iter SIMD first+last-byte prefilter (Wojciech
//!   Muła algorithm) with exact interior verification for `needle_len >= 2`,
//!   plus exact fast paths for `needle_len == 0` and `needle_len == 1`.
//! - `ascii_to_lower` / `ascii_to_upper`: 16B/iter branchless SIMD ASCII case
//!   transform (disjoint or in-place `dst == src`), with optional
//!   `flag_strict_ascii` bailout returning `Status.fallback_non_ascii` and the
//!   exact index of the first non-ASCII byte without overwriting the faulting
//!   chunk.
//! - `count_utf8_codepoints_bmp`: 16B/iter SIMD UTF-8 codepoint / UTF-16
//!   code-unit counter via continuation-byte masking (`(b & 0xC0) != 0x80`)
//!   with exact `Status.fallback_non_bmp` bailout on 4-byte surrogate-pair
//!   lead bytes (`>= 0xF0`).

const std = @import("std");
const aarch64 = @import("aarch64.zig");
const x86_64 = @import("x86_64.zig");
const backend_contract = @import("backend_contract.zig");
const executable_memory = @import("executable_memory.zig");
const observability = @import("native_observability.zig");

pub const TargetAbi = backend_contract.TargetAbi;
pub const MitigationPolicy = backend_contract.MitigationPolicy;

pub const not_found: u64 = std.math.maxInt(u64);

/// Optional flag bits in `StringKernelArgs.flags`.
pub const flag_strict_ascii: u64 = 1 << 0;

pub const StringOp = enum(u8) {
    is_ascii,
    json_scan_unescaped_prefix,
    index_of_byte,
    index_of_substring,
    ascii_to_lower,
    ascii_to_upper,
    count_utf8_codepoints_bmp,
};

pub const Status = enum(u64) {
    ok = 0,
    fallback_non_ascii = 1,
    fallback_non_bmp = 2,
    trap_out_of_bounds = 3,
    fallback_overlap = 4,
};

/// ABI-neutral single-pointer argument block (`fn (*StringKernelArgs) callconv(.c) u64`).
pub const StringKernelArgs = extern struct {
    src: usize = 0,
    len: usize = 0,
    dst: usize = 0,
    needle: usize = 0,
    needle_len: usize = 0,
    start: usize = 0,
    needle_byte: u64 = 0,
    flags: u64 = 0,
    out_value: u64 = 0,
};

pub const StringKernelFn = *const fn (*StringKernelArgs) callconv(.c) u64;

pub const CompileError = std.mem.Allocator.Error || backend_contract.VerificationError || error{
    UnsupportedTarget,
    CodeTooLarge,
    InvalidBranch,
    BranchOutOfRange,
    InvalidOffset,
    InvalidPatchSite,
    NoSpace,
};

pub const CompiledStringKernel = struct {
    allocator: std.mem.Allocator,
    op: StringOp,
    abi: TargetAbi,
    mitigations: MitigationPolicy,
    unwind: observability.UnwindPlan,
    code: []u8,

    pub fn deinit(self: *CompiledStringKernel) void {
        self.allocator.free(self.code);
        self.code = &.{};
    }

    pub fn envelope(self: *const CompiledStringKernel) backend_contract.ArtifactEnvelope {
        return .{
            .kind = .optimizer,
            .abi = self.abi,
            .mitigations = self.mitigations,
            .code = self.code,
            .unwind = self.unwind,
        };
    }

    pub fn publishHost(self: *const CompiledStringKernel) !PublishedStringKernel {
        const host = TargetAbi.host() orelse return error.UnsupportedTarget;
        if (host != self.abi) return error.UnsupportedTarget;
        const pub_art = try self.envelope().publishVerified();
        return .{
            .memory = pub_art.memory,
            .entry = @ptrCast(@alignCast(pub_art.memory.executableBytes().ptr)),
        };
    }
};

pub const PublishedStringKernel = struct {
    memory: executable_memory.Memory,
    entry: StringKernelFn,

    pub fn deinit(self: *PublishedStringKernel) void {
        self.memory.deinit();
    }

    pub fn call(self: *const PublishedStringKernel, args: *StringKernelArgs) Status {
        return @enumFromInt(self.entry(args));
    }
};

pub fn compile(
    allocator: std.mem.Allocator,
    op: StringOp,
    abi: TargetAbi,
    mitigations: MitigationPolicy,
) CompileError!CompiledStringKernel {
    return switch (abi.isa()) {
        .aarch64 => compileAarch64(allocator, op, abi, mitigations),
        .x86_64 => compileX86_64(allocator, op, abi, mitigations),
    };
}

// ===========================================================================
// AArch64 NEON backend (`aarch64_leaf`, strictly caller-saved x0..x15, v0..v7)
// ===========================================================================

fn emitA64LdrQ(a: *aarch64.Assembler, vt: u5, rn: u5) !void {
    try a.emit32(@as(u32, 0x3dc0_0000) | (@as(u32, rn) << 5) | vt);
}

fn emitA64StrQ(a: *aarch64.Assembler, vt: u5, rn: u5) !void {
    try a.emit32(@as(u32, 0x3d80_0000) | (@as(u32, rn) << 5) | vt);
}

fn emitA64StrB(a: *aarch64.Assembler, wt: u5, rn: u5) !void {
    try a.emit32(@as(u32, 0x3900_0000) | (@as(u32, rn) << 5) | wt);
}

fn emitA64Dup16B(a: *aarch64.Assembler, vd: u5, rn: u5) !void {
    try a.emit32(@as(u32, 0x4e01_0c00) | (@as(u32, rn) << 5) | vd);
}

fn emitA64Cmeq16B(a: *aarch64.Assembler, vd: u5, vn: u5, vm: u5) !void {
    try a.emit32(@as(u32, 0x6e20_8c00) | (@as(u32, vm) << 16) | (@as(u32, vn) << 5) | vd);
}

fn emitA64Cmhi16B(a: *aarch64.Assembler, vd: u5, vn: u5, vm: u5) !void {
    try a.emit32(@as(u32, 0x6e20_3400) | (@as(u32, vm) << 16) | (@as(u32, vn) << 5) | vd);
}

fn emitA64Cmhs16B(a: *aarch64.Assembler, vd: u5, vn: u5, vm: u5) !void {
    try a.emit32(@as(u32, 0x6e20_3c00) | (@as(u32, vm) << 16) | (@as(u32, vn) << 5) | vd);
}

fn emitA64Cmgt16B(a: *aarch64.Assembler, vd: u5, vn: u5, vm: u5) !void {
    try a.emit32(@as(u32, 0x4e20_3400) | (@as(u32, vm) << 16) | (@as(u32, vn) << 5) | vd);
}

fn emitA64Orr16B(a: *aarch64.Assembler, vd: u5, vn: u5, vm: u5) !void {
    try a.emit32(@as(u32, 0x4ea0_1c00) | (@as(u32, vm) << 16) | (@as(u32, vn) << 5) | vd);
}

fn emitA64And16B(a: *aarch64.Assembler, vd: u5, vn: u5, vm: u5) !void {
    try a.emit32(@as(u32, 0x4e20_1c00) | (@as(u32, vm) << 16) | (@as(u32, vn) << 5) | vd);
}

fn emitA64Eor16B(a: *aarch64.Assembler, vd: u5, vn: u5, vm: u5) !void {
    try a.emit32(@as(u32, 0x6e20_1c00) | (@as(u32, vm) << 16) | (@as(u32, vn) << 5) | vd);
}

fn emitA64Sub16B(a: *aarch64.Assembler, vd: u5, vn: u5, vm: u5) !void {
    try a.emit32(@as(u32, 0x6e20_8400) | (@as(u32, vm) << 16) | (@as(u32, vn) << 5) | vd);
}

fn emitA64UaddlvH16B(a: *aarch64.Assembler, vd: u5, vn: u5) !void {
    try a.emit32(@as(u32, 0x6e30_3800) | (@as(u32, vn) << 5) | vd);
}

fn emitA64UmovH0(a: *aarch64.Assembler, wd: u5, vn: u5) !void {
    try a.emit32(@as(u32, 0x0e02_3c00) | (@as(u32, vn) << 5) | wd);
}

/// `SHRN Vd.8B, Vn.8H, #4`: compresses 16 byte-masks (`0x00`/`0xFF`) into 16
/// 4-bit nibbles (`0x0`/`0xF`) in `Dd`.
fn emitA64Shrn8B4(a: *aarch64.Assembler, vd: u5, vn: u5) !void {
    try a.emit32(@as(u32, 0x0f0c_8400) | (@as(u32, vn) << 5) | vd);
}

fn emitA64Rbit64(a: *aarch64.Assembler, rd: u5, rn: u5) !void {
    try a.emit32(@as(u32, 0xdac0_0000) | (@as(u32, rn) << 5) | rd);
}

fn emitA64Clz64(a: *aarch64.Assembler, rd: u5, rn: u5) !void {
    try a.emit32(@as(u32, 0xdac0_1000) | (@as(u32, rn) << 5) | rd);
}

fn emitA64LsrImm64(a: *aarch64.Assembler, rd: u5, rn: u5, shift: u6) !void {
    try a.emit32(@as(u32, 0xd340_fc00) | (@as(u32, shift) << 16) | (@as(u32, rn) << 5) | rd);
}

fn emitA64TstBit64(a: *aarch64.Assembler, rn: u5, bit_pos: u6) !void {
    const immr: u6 = @intCast((@as(u7, 64) - bit_pos) & 63);
    try a.emit32(@as(u32, 0xf240_001f) | (@as(u32, immr) << 16) | (@as(u32, rn) << 5));
}

fn emitA64Ctz64FromNibbles(a: *aarch64.Assembler, rd: u5, rn: u5) !void {
    try emitA64Rbit64(a, rd, rn);
    try emitA64Clz64(a, rd, rd);
    try emitA64LsrImm64(a, rd, rd, 2);
}

fn compileAarch64(
    allocator: std.mem.Allocator,
    op: StringOp,
    abi: TargetAbi,
    mitigations: MitigationPolicy,
) CompileError!CompiledStringKernel {
    var a = try aarch64.Assembler.initDynamic(allocator, 384);
    defer a.deinit();

    var ret_branches = aarch64.ReturnBranches.init(allocator);
    defer ret_branches.deinit();
    var br_oob: std.ArrayListUnmanaged(usize) = .empty;
    defer br_oob.deinit(allocator);
    var br_non_ascii: std.ArrayListUnmanaged(usize) = .empty;
    defer br_non_ascii.deinit(allocator);
    var br_non_bmp: std.ArrayListUnmanaged(usize) = .empty;
    defer br_non_bmp.deinit(allocator);
    var br_overlap: std.ArrayListUnmanaged(usize) = .empty;
    defer br_overlap.deinit(allocator);

    if (mitigations.aarch64_bti) try a.emit32(0xd503_245f); // BTI c

    // Common loads: x1 = src, x2 = len, x3 = start, x9 = flags.
    try a.load64(1, 0, @offsetOf(StringKernelArgs, "src"));
    try a.load64(2, 0, @offsetOf(StringKernelArgs, "len"));
    try a.load64(3, 0, @offsetOf(StringKernelArgs, "start"));
    try a.load64(9, 0, @offsetOf(StringKernelArgs, "flags"));

    switch (op) {
        .is_ascii => {
            // Check start <= len.
            try a.compareRegister64(3, 2);
            try br_oob.append(allocator, try a.branchConditionPlaceholder(.hi));

            // x4 = ptr = src + start, x5 = idx = start, x6 = rem = len - start
            try a.addRegister64(4, 1, 3);
            try a.moveRegister64(5, 3);
            try a.subtractRegister64(6, 2, 3);

            // v1 = splat(0x80)
            try a.movImmediate32(10, 0x80);
            try emitA64Dup16B(&a, 1, 10);

            const vec_loop = a.position();
            try a.compareImmediate64(6, 16);
            const to_tail = try a.branchConditionPlaceholder(.lo);
            try emitA64LdrQ(&a, 0, 4);
            try emitA64Cmhs16B(&a, 2, 0, 1); // byte >= 0x80 -> 0xFF
            try emitA64Shrn8B4(&a, 2, 2);
            try a.moveRegisterFromFloat64(10, 2);
            const hit_vec = try a.branchNotZero64Placeholder(10);
            try a.addImmediate64(4, 4, 16);
            try a.addImmediate64(5, 5, 16);
            try a.subtractImmediate64(6, 6, 16);
            try a.patchBranch(try a.branchPlaceholder(), vec_loop);

            try a.patchCompareBranch(hit_vec, a.position());
            try emitA64Ctz64FromNibbles(&a, 10, 10);
            try a.addRegister64(5, 5, 10);
            try a.store64(5, 0, @offsetOf(StringKernelArgs, "out_value"));
            try a.movImmediate32(0, @intFromEnum(Status.ok));
            try ret_branches.emit(&a);

            try a.patchConditionBranch(to_tail, a.position());
            const tail_loop = a.position();
            const tail_done = try a.branchZero64Placeholder(6);
            try a.load8(10, 4, 0);
            try a.compareImmediate32(10, 0x80);
            const hit_tail = try a.branchConditionPlaceholder(.hs);
            try a.addImmediate64(4, 4, 1);
            try a.addImmediate64(5, 5, 1);
            try a.subtractImmediate64(6, 6, 1);
            try a.patchBranch(try a.branchPlaceholder(), tail_loop);

            try a.patchConditionBranch(hit_tail, a.position());
            try a.patchCompareBranch(tail_done, a.position());
            try a.store64(5, 0, @offsetOf(StringKernelArgs, "out_value"));
            try a.movImmediate32(0, @intFromEnum(Status.ok));
            try ret_branches.emit(&a);
        },

        .json_scan_unescaped_prefix => {
            try a.compareRegister64(3, 2);
            try br_oob.append(allocator, try a.branchConditionPlaceholder(.hi));

            try a.addRegister64(4, 1, 3);
            try a.moveRegister64(5, 3);
            try a.subtractRegister64(6, 2, 3);

            // v1 = 0x20, v2 = '"', v3 = '\\', v4 = 0x80
            try a.movImmediate32(10, 0x20);
            try emitA64Dup16B(&a, 1, 10);
            try a.movImmediate32(10, '"');
            try emitA64Dup16B(&a, 2, 10);
            try a.movImmediate32(10, '\\');
            try emitA64Dup16B(&a, 3, 10);
            try a.movImmediate32(10, 0x80);
            try emitA64Dup16B(&a, 4, 10);

            const vec_loop = a.position();
            try a.compareImmediate64(6, 16);
            const to_tail = try a.branchConditionPlaceholder(.lo);
            try emitA64LdrQ(&a, 0, 4);
            try emitA64Cmhi16B(&a, 5, 1, 0); // 0x20 > b  <=> b < 0x20
            try emitA64Cmeq16B(&a, 6, 0, 2); // b == '"'
            try emitA64Orr16B(&a, 5, 5, 6);
            try emitA64Cmeq16B(&a, 6, 0, 3); // b == '\\'
            try emitA64Orr16B(&a, 5, 5, 6);
            try emitA64TstBit64(&a, 9, 0); // flag_strict_ascii
            const skip_ascii_vec = try a.branchConditionPlaceholder(.eq);
            try emitA64Cmhs16B(&a, 6, 0, 4); // b >= 0x80
            try emitA64Orr16B(&a, 5, 5, 6);
            try a.patchConditionBranch(skip_ascii_vec, a.position());

            try emitA64Shrn8B4(&a, 5, 5);
            try a.moveRegisterFromFloat64(10, 5);
            const hit_vec = try a.branchNotZero64Placeholder(10);
            try a.addImmediate64(4, 4, 16);
            try a.addImmediate64(5, 5, 16);
            try a.subtractImmediate64(6, 6, 16);
            try a.patchBranch(try a.branchPlaceholder(), vec_loop);

            try a.patchCompareBranch(hit_vec, a.position());
            try emitA64Ctz64FromNibbles(&a, 10, 10);
            try a.addRegister64(5, 5, 10);
            try a.store64(5, 0, @offsetOf(StringKernelArgs, "out_value"));
            try a.movImmediate32(0, @intFromEnum(Status.ok));
            try ret_branches.emit(&a);

            try a.patchConditionBranch(to_tail, a.position());
            const tail_loop = a.position();
            const tail_done = try a.branchZero64Placeholder(6);
            try a.load8(10, 4, 0);
            try a.compareImmediate32(10, 0x20);
            const hit_ctrl = try a.branchConditionPlaceholder(.lo);
            try a.compareImmediate32(10, '"');
            const hit_quot = try a.branchConditionPlaceholder(.eq);
            try a.compareImmediate32(10, '\\');
            const hit_bslh = try a.branchConditionPlaceholder(.eq);
            try emitA64TstBit64(&a, 9, 0);
            const skip_ascii_tail = try a.branchConditionPlaceholder(.eq);
            try a.compareImmediate32(10, 0x80);
            const hit_hi = try a.branchConditionPlaceholder(.hs);
            try a.patchConditionBranch(skip_ascii_tail, a.position());
            try a.addImmediate64(4, 4, 1);
            try a.addImmediate64(5, 5, 1);
            try a.subtractImmediate64(6, 6, 1);
            try a.patchBranch(try a.branchPlaceholder(), tail_loop);

            const done_pos = a.position();
            try a.patchCompareBranch(tail_done, done_pos);
            try a.patchConditionBranch(hit_ctrl, done_pos);
            try a.patchConditionBranch(hit_quot, done_pos);
            try a.patchConditionBranch(hit_bslh, done_pos);
            try a.patchConditionBranch(hit_hi, done_pos);
            try a.store64(5, 0, @offsetOf(StringKernelArgs, "out_value"));
            try a.movImmediate32(0, @intFromEnum(Status.ok));
            try ret_branches.emit(&a);
        },

        .index_of_byte => {
            // Default out_value = not_found.
            try a.movImmediate64(10, not_found);
            try a.store64(10, 0, @offsetOf(StringKernelArgs, "out_value"));

            // If start >= len -> return ok with not_found.
            try a.compareRegister64(3, 2);
            const empty_ret = try a.branchConditionPlaceholder(.hs);

            try a.load64(7, 0, @offsetOf(StringKernelArgs, "needle_byte"));
            // Mask to low byte.
            try a.movImmediate32(10, 0xff);
            try a.andRegister32(7, 7, 10);
            try emitA64Dup16B(&a, 1, 7);

            try a.addRegister64(4, 1, 3);
            try a.moveRegister64(5, 3);
            try a.subtractRegister64(6, 2, 3);

            const vec_loop = a.position();
            try a.compareImmediate64(6, 16);
            const to_tail = try a.branchConditionPlaceholder(.lo);
            try emitA64LdrQ(&a, 0, 4);
            try emitA64Cmeq16B(&a, 2, 0, 1);
            try emitA64Shrn8B4(&a, 2, 2);
            try a.moveRegisterFromFloat64(10, 2);
            const hit_vec = try a.branchNotZero64Placeholder(10);
            try a.addImmediate64(4, 4, 16);
            try a.addImmediate64(5, 5, 16);
            try a.subtractImmediate64(6, 6, 16);
            try a.patchBranch(try a.branchPlaceholder(), vec_loop);

            try a.patchCompareBranch(hit_vec, a.position());
            try emitA64Ctz64FromNibbles(&a, 10, 10);
            try a.addRegister64(5, 5, 10);
            try a.store64(5, 0, @offsetOf(StringKernelArgs, "out_value"));
            try a.movImmediate32(0, @intFromEnum(Status.ok));
            try ret_branches.emit(&a);

            try a.patchConditionBranch(to_tail, a.position());
            const tail_loop = a.position();
            const tail_miss = try a.branchZero64Placeholder(6);
            try a.load8(10, 4, 0);
            try a.compareRegister64(10, 7);
            const hit_tail = try a.branchConditionPlaceholder(.eq);
            try a.addImmediate64(4, 4, 1);
            try a.addImmediate64(5, 5, 1);
            try a.subtractImmediate64(6, 6, 1);
            try a.patchBranch(try a.branchPlaceholder(), tail_loop);

            try a.patchConditionBranch(hit_tail, a.position());
            try a.store64(5, 0, @offsetOf(StringKernelArgs, "out_value"));
            try a.patchCompareBranch(tail_miss, a.position());
            try a.patchConditionBranch(empty_ret, a.position());
            try a.movImmediate32(0, @intFromEnum(Status.ok));
            try ret_branches.emit(&a);
        },

        .index_of_substring => {
            // x7 = needle, x8 = needle_len.
            try a.load64(7, 0, @offsetOf(StringKernelArgs, "needle"));
            try a.load64(8, 0, @offsetOf(StringKernelArgs, "needle_len"));

            // Default out_value = not_found.
            try a.movImmediate64(10, not_found);
            try a.store64(10, 0, @offsetOf(StringKernelArgs, "out_value"));

            // Empty needle matches at min(start, len).
            const non_empty_needle = try a.branchNotZero64Placeholder(8);
            try a.compareRegister64(3, 2);
            const clamp_to_len = try a.branchConditionPlaceholder(.hi);
            try a.store64(3, 0, @offsetOf(StringKernelArgs, "out_value"));
            try a.movImmediate32(0, @intFromEnum(Status.ok));
            try ret_branches.emit(&a);
            try a.patchConditionBranch(clamp_to_len, a.position());
            try a.store64(2, 0, @offsetOf(StringKernelArgs, "out_value"));
            try a.movImmediate32(0, @intFromEnum(Status.ok));
            try ret_branches.emit(&a);

            try a.patchCompareBranch(non_empty_needle, a.position());
            // Overflow-free check: start > len || needle_len > len - start -> not_found.
            try a.compareRegister64(3, 2);
            const miss_start = try a.branchConditionPlaceholder(.hi);
            try a.subtractRegister64(10, 2, 3); // avail = len - start
            try a.compareRegister64(8, 10);
            const miss_len = try a.branchConditionPlaceholder(.hi);

            // Number of candidate start positions: x6 = (avail - needle_len) + 1 >= 1
            try a.subtractRegister64(6, 10, 8);
            try a.addImmediate64(6, 6, 1);

            // x4 = ptr_first = src + start, x5 = idx = start
            try a.addRegister64(4, 1, 3);
            try a.moveRegister64(5, 3);

            // x14 = last_off = needle_len - 1, x15 = ptr_last = ptr_first + last_off
            try a.subtractImmediate64(14, 8, 1);
            try a.addRegister64(15, 4, 14);

            // v1 = splat(needle[0]), v2 = splat(needle[last_off])
            try a.load8(11, 7, 0);
            try emitA64Dup16B(&a, 1, 11);
            try a.addRegister64(12, 7, 14);
            try a.load8(12, 12, 0);
            try emitA64Dup16B(&a, 2, 12);

            // 16-wide Wojciech Mula prefilter loop: requires >= 16 candidate positions
            // (so both [ptr_first..+16] and [ptr_last..+16] are strictly in-bounds!).
            const vec_loop = a.position();
            try a.compareImmediate64(6, 16);
            const to_tail = try a.branchConditionPlaceholder(.lo);

            try emitA64LdrQ(&a, 0, 4);
            try emitA64Cmeq16B(&a, 3, 0, 1);
            try emitA64LdrQ(&a, 4, 15);
            try emitA64Cmeq16B(&a, 5, 4, 2);
            try emitA64And16B(&a, 3, 3, 5);
            try emitA64Shrn8B4(&a, 3, 3);
            try a.moveRegisterFromFloat64(10, 3); // x10 = 64-bit nibble mask
            const no_cand = try a.branchZero64Placeholder(10);

            // Iterate set nibbles in x10.
            const cand_loop = a.position();
            try emitA64Ctz64FromNibbles(&a, 11, 10); // x11 = lane in 0..15
            // Verify interior bytes [1 .. last_off) at ptr_first + lane.
            // If needle_len <= 2, first & last already matched!
            try a.compareImmediate64(8, 2);
            const matched_short = try a.branchConditionPlaceholder(.ls);

            try a.movImmediate32(12, 1); // k = 1
            try a.addRegister64(13, 4, 11); // cand_ptr = ptr_first + lane
            const verify_loop = a.position();
            try a.addRegister64(3, 13, 12);
            try a.load8(3, 3, 0);
            try a.addRegister64(9, 7, 12);
            try a.load8(9, 9, 0);
            try a.compareRegister64(3, 9);
            const cand_mismatch = try a.branchConditionPlaceholder(.ne);
            try a.addImmediate64(12, 12, 1);
            try a.compareRegister64(12, 14); // k < last_off
            try a.patchConditionBranch(try a.branchConditionPlaceholder(.lo), verify_loop);

            // Found at idx + lane!
            try a.patchConditionBranch(matched_short, a.position());
            try a.addRegister64(5, 5, 11);
            try a.store64(5, 0, @offsetOf(StringKernelArgs, "out_value"));
            try a.movImmediate32(0, @intFromEnum(Status.ok));
            try ret_branches.emit(&a);

            // Clear lowest matched nibble: shift_bits = lane * 4, x10 &= ~(0xF << shift_bits)
            try a.patchConditionBranch(cand_mismatch, a.position());
            try a.addRegister64(11, 11, 11);
            try a.addRegister64(11, 11, 11); // x11 = lane * 4
            try a.movImmediate32(12, 0xf);
            // LSLV X12, X12, X11: 0x9AC0_2000 | (rm << 16) | (rn << 5) | rd
            try a.emit32(@as(u32, 0x9ac0_2000) | (@as(u32, 11) << 16) | (@as(u32, 12) << 5) | 12);
            // BIC X10, X10, X12: 0x8A20_0000 | (rm << 16) | (rn << 5) | rd
            try a.emit32(@as(u32, 0x8a20_0000) | (@as(u32, 12) << 16) | (@as(u32, 10) << 5) | 10);
            try a.patchCompareBranch(try a.branchNotZero64Placeholder(10), cand_loop);

            try a.patchCompareBranch(no_cand, a.position());
            try a.addImmediate64(4, 4, 16);
            try a.addImmediate64(15, 15, 16);
            try a.addImmediate64(5, 5, 16);
            try a.subtractImmediate64(6, 6, 16);
            try a.patchBranch(try a.branchPlaceholder(), vec_loop);

            // Scalar tail for remaining < 16 candidate positions.
            try a.patchConditionBranch(to_tail, a.position());
            try a.load8(11, 7, 0); // first_byte
            try a.addRegister64(12, 7, 14);
            try a.load8(12, 12, 0); // last_byte

            const tail_loop = a.position();
            const tail_done = try a.branchZero64Placeholder(6);
            try a.load8(3, 4, 0);
            try a.compareRegister64(3, 11);
            const tail_next1 = try a.branchConditionPlaceholder(.ne);
            try a.load8(3, 15, 0);
            try a.compareRegister64(3, 12);
            const tail_next2 = try a.branchConditionPlaceholder(.ne);

            try a.compareImmediate64(8, 2);
            const tail_hit_short = try a.branchConditionPlaceholder(.ls);
            try a.movImmediate32(13, 1);
            const tail_verify = a.position();
            try a.addRegister64(3, 4, 13);
            try a.load8(3, 3, 0);
            try a.addRegister64(9, 7, 13);
            try a.load8(9, 9, 0);
            try a.compareRegister64(3, 9);
            const tail_next3 = try a.branchConditionPlaceholder(.ne);
            try a.addImmediate64(13, 13, 1);
            try a.compareRegister64(13, 14);
            try a.patchConditionBranch(try a.branchConditionPlaceholder(.lo), tail_verify);

            try a.patchConditionBranch(tail_hit_short, a.position());
            try a.store64(5, 0, @offsetOf(StringKernelArgs, "out_value"));
            try a.movImmediate32(0, @intFromEnum(Status.ok));
            try ret_branches.emit(&a);

            const tail_step = a.position();
            try a.patchConditionBranch(tail_next1, tail_step);
            try a.patchConditionBranch(tail_next2, tail_step);
            try a.patchConditionBranch(tail_next3, tail_step);
            try a.addImmediate64(4, 4, 1);
            try a.addImmediate64(15, 15, 1);
            try a.addImmediate64(5, 5, 1);
            try a.subtractImmediate64(6, 6, 1);
            try a.patchBranch(try a.branchPlaceholder(), tail_loop);

            const miss_pos = a.position();
            try a.patchCompareBranch(tail_done, miss_pos);
            try a.patchConditionBranch(miss_start, miss_pos);
            try a.patchConditionBranch(miss_len, miss_pos);
            try a.movImmediate32(0, @intFromEnum(Status.ok));
            try ret_branches.emit(&a);
        },

        .ascii_to_lower, .ascii_to_upper => {
            const base_letter: u12 = if (op == .ascii_to_lower) 'A' else 'a';
            // Honor `args.start`: check `start <= len`, then operate on `[start..len]`.
            try a.compareRegister64(3, 2);
            try br_oob.append(allocator, try a.branchConditionPlaceholder(.hi));
            try a.load64(7, 0, @offsetOf(StringKernelArgs, "dst"));
            // x4 = src + start, x7 = dst, x5 = idx = start, x6 = rem = len - start
            try a.addRegister64(4, 1, 3);
            try a.moveRegister64(5, 3);
            try a.subtractRegister64(6, 2, 3);

            // Null-pointer guards when rem > 0.
            const skip_null_chk = try a.branchZero64Placeholder(6);
            try a.compareImmediate64(1, 0);
            try br_oob.append(allocator, try a.branchConditionPlaceholder(.eq));
            try a.compareImmediate64(7, 0);
            try br_oob.append(allocator, try a.branchConditionPlaceholder(.eq));
            try a.patchCompareBranch(skip_null_chk, a.position());

            // Allow only exact in-place (`dst == src`) or disjoint ranges
            // (`|dst - src| >= len`); reject all partial overlaps (both forward
            // and backward) so `flag_strict_ascii` bailout never corrupts `src`.
            try a.compareRegister64(7, 4);
            const same_ptr = try a.branchConditionPlaceholder(.eq);
            const dst_lt_src = try a.branchConditionPlaceholder(.lo);
            try a.subtractRegister64(10, 7, 4);
            const check_dist = try a.branchPlaceholder();
            try a.patchConditionBranch(dst_lt_src, a.position());
            try a.subtractRegister64(10, 4, 7);
            try a.patchBranch(check_dist, a.position());
            try a.compareRegister64(10, 6);
            try br_overlap.append(allocator, try a.branchConditionPlaceholder(.lo));
            try a.patchConditionBranch(same_ptr, a.position());

            // v1 = splat(base_letter), v2 = splat(26), v3 = splat(0x20), v4 = splat(0x80)
            try a.movImmediate32(10, base_letter);
            try emitA64Dup16B(&a, 1, 10);
            try a.movImmediate32(10, 26);
            try emitA64Dup16B(&a, 2, 10);
            try a.movImmediate32(10, 0x20);
            try emitA64Dup16B(&a, 3, 10);
            try a.movImmediate32(10, 0x80);
            try emitA64Dup16B(&a, 4, 10);

            const vec_loop = a.position();
            try a.compareImmediate64(6, 16);
            const to_tail = try a.branchConditionPlaceholder(.lo);
            try emitA64LdrQ(&a, 0, 4);

            try emitA64TstBit64(&a, 9, 0); // flag_strict_ascii
            const skip_ascii_vec = try a.branchConditionPlaceholder(.eq);
            try emitA64Cmhs16B(&a, 5, 0, 4); // b >= 0x80
            try emitA64Shrn8B4(&a, 5, 5);
            try a.moveRegisterFromFloat64(10, 5);
            const bail_vec = try a.branchNotZero64Placeholder(10);
            try a.patchConditionBranch(skip_ascii_vec, a.position());

            try emitA64Sub16B(&a, 5, 0, 1); // b - base_letter
            try emitA64Cmhi16B(&a, 5, 2, 5); // 26 > (b - base_letter) unsigned
            try emitA64And16B(&a, 5, 5, 3); // mask & 0x20
            try emitA64Eor16B(&a, 0, 0, 5); // flip bit 5
            try emitA64StrQ(&a, 0, 7);

            try a.addImmediate64(4, 4, 16);
            try a.addImmediate64(7, 7, 16);
            try a.addImmediate64(5, 5, 16);
            try a.subtractImmediate64(6, 6, 16);
            try a.patchBranch(try a.branchPlaceholder(), vec_loop);

            try a.patchCompareBranch(bail_vec, a.position());
            try emitA64Ctz64FromNibbles(&a, 10, 10);
            try a.addRegister64(5, 5, 10);
            try a.store64(5, 0, @offsetOf(StringKernelArgs, "out_value"));
            try br_non_ascii.append(allocator, try a.branchPlaceholder());

            try a.patchConditionBranch(to_tail, a.position());
            const tail_loop = a.position();
            const tail_done = try a.branchZero64Placeholder(6);
            try a.load8(10, 4, 0);
            try emitA64TstBit64(&a, 9, 0);
            const skip_ascii_tail = try a.branchConditionPlaceholder(.eq);
            try a.compareImmediate32(10, 0x80);
            const bail_tail = try a.branchConditionPlaceholder(.hs);
            try a.patchConditionBranch(skip_ascii_tail, a.position());

            try a.subtractImmediate32(11, 10, base_letter);
            try a.movImmediate32(12, 0xff);
            try a.andRegister32(11, 11, 12);
            try a.compareImmediate32(11, 26);
            const skip_flip = try a.branchConditionPlaceholder(.hs);
            try a.movImmediate32(12, 0x20);
            try a.eorRegister32(10, 10, 12);
            try a.patchConditionBranch(skip_flip, a.position());
            try emitA64StrB(&a, 10, 7);

            try a.addImmediate64(4, 4, 1);
            try a.addImmediate64(7, 7, 1);
            try a.addImmediate64(5, 5, 1);
            try a.subtractImmediate64(6, 6, 1);
            try a.patchBranch(try a.branchPlaceholder(), tail_loop);

            try a.patchConditionBranch(bail_tail, a.position());
            try a.store64(5, 0, @offsetOf(StringKernelArgs, "out_value"));
            try br_non_ascii.append(allocator, try a.branchPlaceholder());

            try a.patchCompareBranch(tail_done, a.position());
            try a.subtractRegister64(10, 2, 3); // rem = len - start
            try a.store64(10, 0, @offsetOf(StringKernelArgs, "out_value"));
            try a.movImmediate32(0, @intFromEnum(Status.ok));
            try ret_branches.emit(&a);
        },

        .count_utf8_codepoints_bmp => {
            // Honor `args.start`: require `start <= len`.
            try a.compareRegister64(3, 2);
            try br_oob.append(allocator, try a.branchConditionPlaceholder(.hi));
            // x4 = src + start, x5 = idx = start, x6 = rem = len - start, x7 = count = 0, x8 = state = 0
            try a.addRegister64(4, 1, 3);
            try a.moveRegister64(5, 3);
            try a.subtractRegister64(6, 2, 3);
            try a.movImmediate32(7, 0);
            try a.movImmediate32(8, 0);

            // v1 = splat(0x80) for 16-byte pure-ASCII SIMD fast path.
            try a.movImmediate32(10, 0x80);
            try emitA64Dup16B(&a, 1, 10);

            const vec_loop = a.position();
            // Pure-ASCII 16-byte fast path applies whenever state == 0 and rem >= 16.
            const need_cont = try a.branchNotZero64Placeholder(8);
            try a.compareImmediate64(6, 16);
            const to_scalar = try a.branchConditionPlaceholder(.lo);
            try emitA64LdrQ(&a, 0, 4);
            try emitA64Cmhs16B(&a, 2, 0, 1); // byte >= 0x80
            try emitA64Shrn8B4(&a, 2, 2);
            try a.moveRegisterFromFloat64(10, 2);
            const has_non_ascii = try a.branchNotZero64Placeholder(10);

            try a.addImmediate64(7, 7, 16);
            try a.addImmediate64(4, 4, 16);
            try a.addImmediate64(5, 5, 16);
            try a.subtractImmediate64(6, 6, 16);
            try a.patchBranch(try a.branchPlaceholder(), vec_loop);

            // Exact RFC-3629 BMP UTF-8 state machine:
            //   state 0: expecting lead byte
            //   state 1: expecting 1 normal continuation (0x80..0xBF) -> 0
            //   state 2: expecting 2 normal continuations (0x80..0xBF) -> 1
            //   state 3: 1st byte after 0xE0 -> require 0xA0..0xBF -> 1
            //   state 4: 1st byte after 0xED -> require 0x80..0x9F -> 1
            const scalar_pos = a.position();
            try a.patchCompareBranch(need_cont, scalar_pos);
            try a.patchConditionBranch(to_scalar, scalar_pos);
            try a.patchCompareBranch(has_non_ascii, scalar_pos);
            const end_check = try a.branchZero64Placeholder(6);
            try a.load8(10, 4, 0);
            const expect_lead = try a.branchZero64Placeholder(8);

            // state > 0: check E0 (3) / ED (4) / normal (1 or 2).
            try a.compareImmediate32(8, 3);
            const is_e0_cont = try a.branchConditionPlaceholder(.eq);
            try a.compareImmediate32(8, 4);
            const is_ed_cont = try a.branchConditionPlaceholder(.eq);
            try a.movImmediate32(11, 0xc0);
            try a.andRegister32(11, 10, 11);
            try a.compareImmediate32(11, 0x80);
            const bail_bad_cont = try a.branchConditionPlaceholder(.ne);
            try a.subtractImmediate64(8, 8, 1);
            const adv_after_cont = try a.branchPlaceholder();

            try a.patchConditionBranch(is_e0_cont, a.position());
            try a.compareImmediate32(10, 0xa0);
            const bail_e0_lo = try a.branchConditionPlaceholder(.lo);
            try a.compareImmediate32(10, 0xc0);
            const bail_e0_hi = try a.branchConditionPlaceholder(.hs);
            try a.movImmediate32(8, 1);
            const adv_after_e0 = try a.branchPlaceholder();

            try a.patchConditionBranch(is_ed_cont, a.position());
            try a.compareImmediate32(10, 0x80);
            const bail_ed_lo = try a.branchConditionPlaceholder(.lo);
            try a.compareImmediate32(10, 0xa0);
            const bail_ed_hi = try a.branchConditionPlaceholder(.hs);
            try a.movImmediate32(8, 1);
            const adv_after_ed = try a.branchPlaceholder();

            // state == 0: dispatch ASCII / 2-byte / 0xE0 / 0xED / other 3-byte / invalid.
            try a.patchCompareBranch(expect_lead, a.position());
            try a.compareImmediate32(10, 0x80);
            const is_ascii_b = try a.branchConditionPlaceholder(.lo);
            try a.compareImmediate32(10, 0xc2);
            const bail_low = try a.branchConditionPlaceholder(.lo);
            try a.compareImmediate32(10, 0xe0);
            const is_lead2 = try a.branchConditionPlaceholder(.lo);
            const is_lead_e0 = try a.branchConditionPlaceholder(.eq);
            try a.compareImmediate32(10, 0xed);
            const is_lead_ed = try a.branchConditionPlaceholder(.eq);
            try a.compareImmediate32(10, 0xf0);
            const bail_f0 = try a.branchConditionPlaceholder(.hs);
            try a.movImmediate32(8, 2);
            const to_count_3 = try a.branchPlaceholder();

            try a.patchConditionBranch(is_lead_e0, a.position());
            try a.movImmediate32(8, 3);
            const to_count_e0 = try a.branchPlaceholder();

            try a.patchConditionBranch(is_lead_ed, a.position());
            try a.movImmediate32(8, 4);
            const to_count_ed = try a.branchPlaceholder();

            try a.patchConditionBranch(is_lead2, a.position());
            try a.movImmediate32(8, 1);

            const count_inc = a.position();
            try a.patchConditionBranch(is_ascii_b, count_inc);
            try a.patchBranch(to_count_3, count_inc);
            try a.patchBranch(to_count_e0, count_inc);
            try a.patchBranch(to_count_ed, count_inc);
            try a.addImmediate64(7, 7, 1);

            const adv_one = a.position();
            try a.patchBranch(adv_after_cont, adv_one);
            try a.patchBranch(adv_after_e0, adv_one);
            try a.patchBranch(adv_after_ed, adv_one);
            try a.addImmediate64(4, 4, 1);
            try a.addImmediate64(5, 5, 1);
            try a.subtractImmediate64(6, 6, 1);
            try a.patchBranch(try a.branchPlaceholder(), vec_loop);

            // End of buffer: reject truncated multi-byte sequence if state != 0.
            try a.patchCompareBranch(end_check, a.position());
            const bail_trunc = try a.branchNotZero64Placeholder(8);
            try a.store64(7, 0, @offsetOf(StringKernelArgs, "out_value"));
            try a.movImmediate32(0, @intFromEnum(Status.ok));
            try ret_branches.emit(&a);

            const bail_pos = a.position();
            try a.patchConditionBranch(bail_bad_cont, bail_pos);
            try a.patchConditionBranch(bail_e0_lo, bail_pos);
            try a.patchConditionBranch(bail_e0_hi, bail_pos);
            try a.patchConditionBranch(bail_ed_lo, bail_pos);
            try a.patchConditionBranch(bail_ed_hi, bail_pos);
            try a.patchConditionBranch(bail_low, bail_pos);
            try a.patchConditionBranch(bail_f0, bail_pos);
            try a.patchCompareBranch(bail_trunc, bail_pos);
            try a.store64(5, 0, @offsetOf(StringKernelArgs, "out_value"));
            try br_non_bmp.append(allocator, try a.branchPlaceholder());
        },
    }

    if (br_oob.items.len != 0) {
        const pos = a.position();
        for (br_oob.items) |br| try a.patchConditionBranch(br, pos);
        try a.movImmediate32(0, @intFromEnum(Status.trap_out_of_bounds));
        try ret_branches.emit(&a);
    }
    if (br_non_ascii.items.len != 0) {
        const pos = a.position();
        for (br_non_ascii.items) |br| try a.patchBranch(br, pos);
        try a.movImmediate32(0, @intFromEnum(Status.fallback_non_ascii));
        try ret_branches.emit(&a);
    }
    if (br_non_bmp.items.len != 0) {
        const pos = a.position();
        for (br_non_bmp.items) |br| try a.patchBranch(br, pos);
        try a.movImmediate32(0, @intFromEnum(Status.fallback_non_bmp));
        try ret_branches.emit(&a);
    }
    if (br_overlap.items.len != 0) {
        const pos = a.position();
        for (br_overlap.items) |br| try a.patchConditionBranch(br, pos);
        try a.movImmediate32(0, @intFromEnum(Status.fallback_overlap));
        try ret_branches.emit(&a);
    }

    try ret_branches.patchAll(&a, a.position());
    try a.ret();

    const owned = try allocator.dupe(u8, a.bytes());
    const out = CompiledStringKernel{
        .allocator = allocator,
        .op = op,
        .abi = abi,
        .mitigations = mitigations,
        .unwind = .aarch64_leaf,
        .code = owned,
    };
    errdefer allocator.free(owned);
    try out.envelope().verify();
    return out;
}

// ===========================================================================
// x86-64 SSE2/SSE4.1 backend (`x86_64_frame_pointer`, strictly volatile regs)
// ===========================================================================
//
// Volatile register contract (identical on SysV AMD64 & Win64):
//   r8  : *StringKernelArgs (preserved across body; never clobbers rdi/rsi on Win64)
//   rax, rcx, rdx, r9, r10, r11 : volatile scratch GPRs
//   xmm0..xmm5 : volatile 128-bit SSE2 registers (Win64 preserves xmm6..xmm15)

const XReg = x86_64.Reg;
const Xmm = x86_64.Xmm;
const XMem = x86_64.Mem;

inline fn argsMem(comptime field: []const u8) XMem {
    return XMem.baseDisp(.r8, @intCast(@offsetOf(StringKernelArgs, field)));
}

/// Broadcasts low byte of `src_gpr` (or an immediate byte) into all 16 lanes of `dst_xmm`
/// using baseline SSE2 (`movd` + `punpcklbw` + `punpcklwd` + `pshufd(0)`).
fn emitX64SplatByteImm(a: *x86_64.Assembler, dst: Xmm, byte_val: u8) !void {
    const rep32: u32 = @as(u32, byte_val) * 0x0101_0101;
    try a.movImm32(.rax, rep32);
    try a.movdFromGpr(dst, .rax);
    try a.pshufd(dst, dst, 0x00);
}

fn emitX64SplatByteReg(a: *x86_64.Assembler, dst: Xmm, src_gpr: XReg) !void {
    try a.movReg32(.rax, src_gpr);
    try a.aluImm32(.and_, .rax, 0xff);
    // Multiply by 0x01010101 via shifts+ors to avoid extra scratch regs:
    // rax |= rax << 8; rax |= rax << 16
    try a.movReg32(.r11, .rax);
    try a.shiftImm32(.shl, .r11, 8);
    try a.aluReg32(.or_, .rax, .r11);
    try a.movReg32(.r11, .rax);
    try a.shiftImm32(.shl, .r11, 16);
    try a.aluReg32(.or_, .rax, .r11);
    try a.movdFromGpr(dst, .rax);
    try a.pshufd(dst, dst, 0x00);
}

/// Branchless 16-bit SWAR popcount on `.rax` (clobbers `.r11`, baseline x86-64 SSE2).
fn emitX64Popcnt16(a: *x86_64.Assembler) !void {
    // x = x - ((x >> 1) & 0x5555)
    try a.movReg32(.r11, .rax);
    try a.shiftImm32(.shr, .r11, 1);
    try a.aluImm32(.and_, .r11, 0x5555);
    try a.aluReg32(.sub, .rax, .r11);
    // x = (x & 0x3333) + ((x >> 2) & 0x3333)
    try a.movReg32(.r11, .rax);
    try a.shiftImm32(.shr, .r11, 2);
    try a.aluImm32(.and_, .rax, 0x3333);
    try a.aluImm32(.and_, .r11, 0x3333);
    try a.aluReg32(.add, .rax, .r11);
    // x = (x + (x >> 4)) & 0x0F0F
    try a.movReg32(.r11, .rax);
    try a.shiftImm32(.shr, .r11, 4);
    try a.aluReg32(.add, .rax, .r11);
    try a.aluImm32(.and_, .rax, 0x0f0f);
    // x = (x + (x >> 8)) & 0x1F
    try a.movReg32(.r11, .rax);
    try a.shiftImm32(.shr, .r11, 8);
    try a.aluReg32(.add, .rax, .r11);
    try a.aluImm32(.and_, .rax, 0x1f);
}

fn compileX86_64(
    allocator: std.mem.Allocator,
    op: StringOp,
    abi: TargetAbi,
    mitigations: MitigationPolicy,
) CompileError!CompiledStringKernel {
    var a = try x86_64.Assembler.initDynamic(allocator, 384);
    defer a.deinit();

    var ret_branches = x86_64.ReturnBranches.init(allocator);
    defer ret_branches.deinit();
    var br_oob: std.ArrayListUnmanaged(usize) = .empty;
    defer br_oob.deinit(allocator);
    var br_non_ascii: std.ArrayListUnmanaged(usize) = .empty;
    defer br_non_ascii.deinit(allocator);
    var br_non_bmp: std.ArrayListUnmanaged(usize) = .empty;
    defer br_non_bmp.deinit(allocator);

    if (mitigations.x86_cet_ibt) try a.endbr64();
    try a.pushReg(.rbp);
    try a.movReg64(.rbp, .rsp);

    const arg0: XReg = if (abi == .windows_x86_64) .rcx else .rdi;
    try a.movReg64(.r8, arg0);

    switch (op) {
        .is_ascii => {
            // rcx = start, rdx = len
            try a.load64(.rcx, argsMem("start"));
            try a.load64(.rdx, argsMem("len"));
            try a.aluReg64(.cmp, .rcx, .rdx);
            try br_oob.append(allocator, try a.jccPlaceholder(.a));

            // r9 = ptr = src + start, r10 = rem = len - start, rcx = idx = start
            try a.load64(.r9, argsMem("src"));
            try a.aluReg64(.add, .r9, .rcx);
            try a.movReg64(.r10, .rdx);
            try a.aluReg64(.sub, .r10, .rcx);

            const vec_loop = a.position();
            try a.aluImm64(.cmp, .r10, 16);
            const to_tail = try a.jccPlaceholder(.b);
            try a.loadDqu(.xmm0, XMem.baseDisp(.r9, 0));
            try a.pmovmskb(.rax, .xmm0);
            try a.testReg32(.rax, .rax);
            const hit_vec = try a.jccPlaceholder(.ne);
            try a.aluImm64(.add, .r9, 16);
            try a.aluImm64(.add, .rcx, 16);
            try a.aluImm64(.sub, .r10, 16);
            try a.patchRel32(try a.jmpPlaceholder(), vec_loop);

            try a.patchRel32(hit_vec, a.position());
            try a.bsf32(.rax, .rax);
            try a.aluReg64(.add, .rcx, .rax);
            try a.store64(argsMem("out_value"), .rcx);
            try a.movImm32(.rax, @intFromEnum(Status.ok));
            try ret_branches.emit(&a);

            try a.patchRel32(to_tail, a.position());
            const tail_loop = a.position();
            try a.testReg64(.r10, .r10);
            const tail_done = try a.jccPlaceholder(.e);
            try a.load8ZeroExt(.rax, XMem.baseDisp(.r9, 0));
            try a.aluImm32(.cmp, .rax, 0x80);
            const hit_tail = try a.jccPlaceholder(.ae);
            try a.aluImm64(.add, .r9, 1);
            try a.aluImm64(.add, .rcx, 1);
            try a.aluImm64(.sub, .r10, 1);
            try a.patchRel32(try a.jmpPlaceholder(), tail_loop);

            const done_pos = a.position();
            try a.patchRel32(tail_done, done_pos);
            try a.patchRel32(hit_tail, done_pos);
            try a.store64(argsMem("out_value"), .rcx);
            try a.movImm32(.rax, @intFromEnum(Status.ok));
            try ret_branches.emit(&a);
        },

        .json_scan_unescaped_prefix => {
            try a.load64(.rcx, argsMem("start"));
            try a.load64(.rdx, argsMem("len"));
            try a.aluReg64(.cmp, .rcx, .rdx);
            try br_oob.append(allocator, try a.jccPlaceholder(.a));

            try a.load64(.r9, argsMem("src"));
            try a.aluReg64(.add, .r9, .rcx);
            try a.movReg64(.r10, .rdx);
            try a.aluReg64(.sub, .r10, .rcx);

            // xmm2 = splat(0x80), xmm3 = splat(0xA0 = 0x20^0x80), xmm4 = '"', xmm5 = '\\'
            try emitX64SplatByteImm(&a, .xmm2, 0x80);
            try emitX64SplatByteImm(&a, .xmm3, 0xa0);
            try emitX64SplatByteImm(&a, .xmm4, '"');
            try emitX64SplatByteImm(&a, .xmm5, '\\');

            const vec_loop = a.position();
            try a.aluImm64(.cmp, .r10, 16);
            const to_tail = try a.jccPlaceholder(.b);

            // Single unaligned load per 16-byte iteration (strictly volatile xmm0..xmm5):
            // 1) quote & backslash
            try a.loadDqu(.xmm0, XMem.baseDisp(.r9, 0));
            try a.movdqa(.xmm1, .xmm0);
            try a.pcmpeqb(.xmm1, .xmm4); // '"'
            try a.pmovmskb(.rdx, .xmm1);

            try a.movdqa(.xmm1, .xmm0);
            try a.pcmpeqb(.xmm1, .xmm5); // '\\'
            try a.pmovmskb(.rax, .xmm1);
            try a.aluReg32(.or_, .rdx, .rax);

            // 2) optional flag_strict_ascii: MSB of raw xmm0 directly!
            try a.load64(.rax, argsMem("flags"));
            try a.aluImm64(.and_, .rax, flag_strict_ascii);
            const skip_ascii_vec = try a.jccPlaceholder(.e);
            try a.pmovmskb(.rax, .xmm0);
            try a.aluReg32(.or_, .rdx, .rax);
            try a.patchRel32(skip_ascii_vec, a.position());

            // 3) ctrl: (0x20 ^ 0x80) > (b ^ 0x80) signed <=> b < 0x20 unsigned (consumes xmm0 last).
            try a.pxor(.xmm0, .xmm2);
            try a.movdqa(.xmm1, .xmm3);
            try a.pcmpgtb(.xmm1, .xmm0);
            try a.pmovmskb(.rax, .xmm1);
            try a.aluReg32(.or_, .rdx, .rax);

            try a.testReg32(.rdx, .rdx);
            const hit_vec = try a.jccPlaceholder(.ne);
            try a.aluImm64(.add, .r9, 16);
            try a.aluImm64(.add, .rcx, 16);
            try a.aluImm64(.sub, .r10, 16);
            try a.patchRel32(try a.jmpPlaceholder(), vec_loop);

            try a.patchRel32(hit_vec, a.position());
            try a.bsf32(.rax, .rdx);
            try a.aluReg64(.add, .rcx, .rax);
            try a.store64(argsMem("out_value"), .rcx);
            try a.movImm32(.rax, @intFromEnum(Status.ok));
            try ret_branches.emit(&a);

            try a.patchRel32(to_tail, a.position());
            const tail_loop = a.position();
            try a.testReg64(.r10, .r10);
            const tail_done = try a.jccPlaceholder(.e);
            try a.load8ZeroExt(.rax, XMem.baseDisp(.r9, 0));
            try a.aluImm32(.cmp, .rax, 0x20);
            const hit_ctrl = try a.jccPlaceholder(.b);
            try a.aluImm32(.cmp, .rax, '"');
            const hit_quot = try a.jccPlaceholder(.e);
            try a.aluImm32(.cmp, .rax, '\\');
            const hit_bslh = try a.jccPlaceholder(.e);
            try a.load64(.rdx, argsMem("flags"));
            try a.aluImm64(.and_, .rdx, flag_strict_ascii);
            const skip_ascii_tail = try a.jccPlaceholder(.e);
            try a.aluImm32(.cmp, .rax, 0x80);
            const hit_hi = try a.jccPlaceholder(.ae);
            try a.patchRel32(skip_ascii_tail, a.position());
            try a.aluImm64(.add, .r9, 1);
            try a.aluImm64(.add, .rcx, 1);
            try a.aluImm64(.sub, .r10, 1);
            try a.patchRel32(try a.jmpPlaceholder(), tail_loop);

            const done_pos = a.position();
            try a.patchRel32(tail_done, done_pos);
            try a.patchRel32(hit_ctrl, done_pos);
            try a.patchRel32(hit_quot, done_pos);
            try a.patchRel32(hit_bslh, done_pos);
            try a.patchRel32(hit_hi, done_pos);
            try a.store64(argsMem("out_value"), .rcx);
            try a.movImm32(.rax, @intFromEnum(Status.ok));
            try ret_branches.emit(&a);
        },

        .index_of_byte => {
            try a.movImm64(.rax, not_found);
            try a.store64(argsMem("out_value"), .rax);

            try a.load64(.rcx, argsMem("start"));
            try a.load64(.rdx, argsMem("len"));
            try a.aluReg64(.cmp, .rcx, .rdx);
            const empty_ret = try a.jccPlaceholder(.ae);

            try a.load64(.r9, argsMem("src"));
            try a.aluReg64(.add, .r9, .rcx);
            try a.movReg64(.r10, .rdx);
            try a.aluReg64(.sub, .r10, .rcx);

            try a.load64(.rdx, argsMem("needle_byte"));
            try a.aluImm32(.and_, .rdx, 0xff);
            try emitX64SplatByteReg(&a, .xmm1, .rdx);

            const vec_loop = a.position();
            try a.aluImm64(.cmp, .r10, 16);
            const to_tail = try a.jccPlaceholder(.b);
            try a.loadDqu(.xmm0, XMem.baseDisp(.r9, 0));
            try a.pcmpeqb(.xmm0, .xmm1);
            try a.pmovmskb(.rax, .xmm0);
            try a.testReg32(.rax, .rax);
            const hit_vec = try a.jccPlaceholder(.ne);
            try a.aluImm64(.add, .r9, 16);
            try a.aluImm64(.add, .rcx, 16);
            try a.aluImm64(.sub, .r10, 16);
            try a.patchRel32(try a.jmpPlaceholder(), vec_loop);

            try a.patchRel32(hit_vec, a.position());
            try a.bsf32(.rax, .rax);
            try a.aluReg64(.add, .rcx, .rax);
            try a.store64(argsMem("out_value"), .rcx);
            try a.movImm32(.rax, @intFromEnum(Status.ok));
            try ret_branches.emit(&a);

            try a.patchRel32(to_tail, a.position());
            const tail_loop = a.position();
            try a.testReg64(.r10, .r10);
            const tail_miss = try a.jccPlaceholder(.e);
            try a.load8ZeroExt(.rax, XMem.baseDisp(.r9, 0));
            try a.aluReg32(.cmp, .rax, .rdx);
            const hit_tail = try a.jccPlaceholder(.e);
            try a.aluImm64(.add, .r9, 1);
            try a.aluImm64(.add, .rcx, 1);
            try a.aluImm64(.sub, .r10, 1);
            try a.patchRel32(try a.jmpPlaceholder(), tail_loop);

            try a.patchRel32(hit_tail, a.position());
            try a.store64(argsMem("out_value"), .rcx);
            try a.patchRel32(tail_miss, a.position());
            try a.patchRel32(empty_ret, a.position());
            try a.movImm32(.rax, @intFromEnum(Status.ok));
            try ret_branches.emit(&a);
        },

        .index_of_substring => {
            try a.movImm64(.rax, not_found);
            try a.store64(argsMem("out_value"), .rax);

            try a.load64(.rcx, argsMem("start"));
            try a.load64(.rdx, argsMem("len"));
            try a.load64(.r11, argsMem("needle_len"));

            // Empty needle -> min(start, len).
            try a.testReg64(.r11, .r11);
            const non_empty = try a.jccPlaceholder(.ne);
            try a.aluReg64(.cmp, .rcx, .rdx);
            const clamp = try a.jccPlaceholder(.a);
            try a.store64(argsMem("out_value"), .rcx);
            try a.movImm32(.rax, @intFromEnum(Status.ok));
            try ret_branches.emit(&a);
            try a.patchRel32(clamp, a.position());
            try a.store64(argsMem("out_value"), .rdx);
            try a.movImm32(.rax, @intFromEnum(Status.ok));
            try ret_branches.emit(&a);

            try a.patchRel32(non_empty, a.position());
            try a.aluReg64(.cmp, .rcx, .rdx);
            const miss_start = try a.jccPlaceholder(.a);
            try a.aluReg64(.sub, .rdx, .rcx); // avail = len - start
            try a.aluReg64(.cmp, .r11, .rdx);
            const miss_len = try a.jccPlaceholder(.a);

            // r10 = num_candidates = (avail - needle_len) + 1 >= 1
            try a.movReg64(.r10, .rdx);
            try a.aluReg64(.sub, .r10, .r11);
            try a.aluImm64(.add, .r10, 1);

            // xmm2 = splat(needle[0]), xmm3 = splat(needle[needle_len - 1])
            try a.load64(.rdx, argsMem("needle"));
            try a.load8ZeroExt(.rax, XMem.baseDisp(.rdx, 0));
            try emitX64SplatByteReg(&a, .xmm2, .rax);
            // Reload `needle_len` because `emitX64SplatByteReg` clobbers `.r11`.
            try a.load64(.r11, argsMem("needle_len"));
            try a.movReg64(.r9, .rdx);
            try a.aluReg64(.add, .r9, .r11);
            try a.aluImm64(.sub, .r9, 1);
            try a.load8ZeroExt(.rax, XMem.baseDisp(.r9, 0));
            try emitX64SplatByteReg(&a, .xmm3, .rax);

            // r9 = ptr_first = src + start, rcx = idx = start
            try a.load64(.r9, argsMem("src"));
            try a.aluReg64(.add, .r9, .rcx);

            // Save ptr_first / idx / rem via volatile regs and reload needle_len / needle from argsMem on candidate verification.
            const vec_loop = a.position();
            try a.aluImm64(.cmp, .r10, 16);
            const to_tail = try a.jccPlaceholder(.b);

            try a.loadDqu(.xmm0, XMem.baseDisp(.r9, 0));
            try a.pcmpeqb(.xmm0, .xmm2);
            // Compute ptr_last = r9 + (needle_len - 1) in rdx
            try a.load64(.rdx, argsMem("needle_len"));
            try a.aluImm64(.sub, .rdx, 1);
            try a.aluReg64(.add, .rdx, .r9);
            try a.loadDqu(.xmm1, XMem.baseDisp(.rdx, 0));
            try a.pcmpeqb(.xmm1, .xmm3);
            try a.pand(.xmm0, .xmm1);
            try a.pmovmskb(.rdx, .xmm0); // rdx = 16-bit candidate mask
            try a.testReg32(.rdx, .rdx);
            const no_cand = try a.jccPlaceholder(.e);

            // Verify candidates in rdx (keep rdx = mask, r8 = args, r9 = ptr_first, r10 = rem, rcx = idx).
            // Use rax, r11, xmm4 (stash rdx), xmm5 (stash rcx) to verify interior bytes without touching stack!
            const cand_loop = a.position();
            try a.bsf32(.rax, .rdx); // rax = lane 0..15
            try a.load64(.r11, argsMem("needle_len"));
            try a.aluImm64(.cmp, .r11, 2);
            const hit_short = try a.jccPlaceholder(.be);

            // Stash rdx -> xmm4, rcx -> xmm5 so we can use rcx (k) and rdx (needle_ptr) freely!
            try a.movqFromGpr(.xmm4, .rdx);
            try a.movqFromGpr(.xmm5, .rcx);
            // rcx = k = 1; r11 = last_off = needle_len - 1; rdx = needle
            try a.aluImm64(.sub, .r11, 1);
            try a.load64(.rdx, argsMem("needle"));
            try a.movImm32(.rcx, 1);
            // Advance r9 temporarily by lane (and restore after) -> even cleaner: compute cand_ptr into xmm0/mem? No, add rax to r9 and subtract rax after!
            try a.aluReg64(.add, .r9, .rax);
            try a.movqFromGpr(.xmm0, .rax); // stash lane in xmm0
            const verify_loop = a.position();
            // Compare byte at r9 + rcx vs rdx + rcx (use base+index via temp add or SIB? Keep simple: r9+rcx vs rdx+rcx via temp r9+1/rdx+1? Better: increment both r9 and rdx? No, track k in rcx and restore!)
            // Actually, XMem supports base+index? Let's check: XMem.baseDisp only, so advance ptrs with rcx countdown!
            // Countdown: r11 = interior_len = needle_len - 2 (>= 1). Advance rcx_ptr = r9 + 1 and rdx = needle + 1!
            try a.aluImm64(.sub, .r11, 1); // remaining = last_off - 1 = needle_len - 2
            try a.movReg64(.rcx, .r9);
            try a.aluImm64(.add, .rcx, 1);
            try a.aluImm64(.add, .rdx, 1);
            const inner_loop = a.position();
            try a.load8ZeroExt(.rax, XMem.baseDisp(.rcx, 0));
            try a.movqFromGpr(.xmm1, .r11); // stash count? No, compare against load8 in r11? Wait: we have rcx, rdx, r11, rax!
            // Need 1 byte from [rcx] and 1 byte from [rdx]: store [rcx] in rax, shift or use xmm1?
            // Use `movqToGpr` not needed — load [rdx] into r11 after stashing count in xmm1!
            try a.load8ZeroExt(.r11, XMem.baseDisp(.rdx, 0));
            try a.aluReg32(.cmp, .rax, .r11);
            const inner_mismatch = try a.jccPlaceholder(.ne);
            try a.movqToGpr(.r11, .xmm1);
            try a.aluImm64(.add, .rcx, 1);
            try a.aluImm64(.add, .rdx, 1);
            try a.aluImm64(.sub, .r11, 1);
            try a.patchRel32(try a.jccPlaceholder(.ne), inner_loop);

            // Matched! Restore idx from xmm5, lane from xmm0.
            try a.movqToGpr(.rcx, .xmm5);
            try a.movqToGpr(.rax, .xmm0);
            try a.patchRel32(hit_short, a.position());
            try a.aluReg64(.add, .rcx, .rax);
            try a.store64(argsMem("out_value"), .rcx);
            try a.movImm32(.rax, @intFromEnum(Status.ok));
            try ret_branches.emit(&a);

            try a.patchRel32(inner_mismatch, a.position());
            try a.movqToGpr(.rax, .xmm0); // lane
            try a.aluReg64(.sub, .r9, .rax); // restore r9 = ptr_first
            try a.movqToGpr(.rdx, .xmm4); // restore mask
            try a.movqToGpr(.rcx, .xmm5); // restore idx
            // Clear lowest set bit in rdx: rdx &= (rdx - 1)
            try a.movReg32(.rax, .rdx);
            try a.aluImm32(.sub, .rax, 1);
            try a.aluReg32(.and_, .rdx, .rax);
            try a.testReg32(.rdx, .rdx);
            try a.patchRel32(try a.jccPlaceholder(.ne), cand_loop);

            try a.patchRel32(no_cand, a.position());
            try a.aluImm64(.add, .r9, 16);
            try a.aluImm64(.add, .rcx, 16);
            try a.aluImm64(.sub, .r10, 16);
            try a.patchRel32(try a.jmpPlaceholder(), vec_loop);

            // Scalar tail for remaining < 16 candidates.
            try a.patchRel32(to_tail, a.position());
            const tail_loop = a.position();
            try a.testReg64(.r10, .r10);
            const tail_done = try a.jccPlaceholder(.e);

            // Compare all needle_len bytes at r9 vs needle.
            try a.movqFromGpr(.xmm5, .rcx); // stash idx
            try a.movReg64(.rcx, .r9);
            try a.load64(.rdx, argsMem("needle"));
            try a.load64(.r11, argsMem("needle_len"));
            const tail_cmp = a.position();
            try a.load8ZeroExt(.rax, XMem.baseDisp(.rcx, 0));
            try a.movqFromGpr(.xmm1, .r11);
            try a.load8ZeroExt(.r11, XMem.baseDisp(.rdx, 0));
            try a.aluReg32(.cmp, .rax, .r11);
            const tail_mismatch = try a.jccPlaceholder(.ne);
            try a.movqToGpr(.r11, .xmm1);
            try a.aluImm64(.add, .rcx, 1);
            try a.aluImm64(.add, .rdx, 1);
            try a.aluImm64(.sub, .r11, 1);
            try a.patchRel32(try a.jccPlaceholder(.ne), tail_cmp);

            // Matched in tail!
            try a.movqToGpr(.rcx, .xmm5);
            try a.store64(argsMem("out_value"), .rcx);
            try a.movImm32(.rax, @intFromEnum(Status.ok));
            try ret_branches.emit(&a);

            try a.patchRel32(tail_mismatch, a.position());
            try a.movqToGpr(.rcx, .xmm5);
            try a.aluImm64(.add, .r9, 1);
            try a.aluImm64(.add, .rcx, 1);
            try a.aluImm64(.sub, .r10, 1);
            try a.patchRel32(try a.jmpPlaceholder(), tail_loop);

            const miss_pos = a.position();
            try a.patchRel32(tail_done, miss_pos);
            try a.patchRel32(miss_start, miss_pos);
            try a.patchRel32(miss_len, miss_pos);
            try a.movImm32(.rax, @intFromEnum(Status.ok));
            try ret_branches.emit(&a);
            _ = verify_loop;
        },

        .ascii_to_lower, .ascii_to_upper => {
            const base_letter: u8 = if (op == .ascii_to_lower) 'A' else 'a';
            const bias_add: u8 = 0x80 - base_letter; // 0x3F for 'A', 0x1F for 'a'
            const thresh_signed: u8 = 0x9a; // -102i8: (-102 > b + bias) iff b in [base..base+25]

            try a.load64(.r9, argsMem("src"));
            try a.load64(.rdx, argsMem("dst"));
            try a.load64(.r10, argsMem("len"));
            try a.load64(.rcx, argsMem("start"));
            try a.aluReg64(.cmp, .rcx, .r10);
            try br_oob.append(allocator, try a.jccPlaceholder(.a));
            try a.aluReg64(.sub, .r10, .rcx); // rem = len - start
            try a.testReg64(.r10, .r10);
            const skip_null_chk = try a.jccPlaceholder(.e);
            try a.testReg64(.r9, .r9);
            try br_oob.append(allocator, try a.jccPlaceholder(.e));
            try a.testReg64(.rdx, .rdx);
            try br_oob.append(allocator, try a.jccPlaceholder(.e));
            try a.patchRel32(skip_null_chk, a.position());
            try a.aluReg64(.add, .r9, .rcx); // src + start

            // Allow only exact in-place (`dst == src`) or disjoint ranges
            // (`|dst - src| >= len`); reject all partial overlaps (both forward
            // and backward) so `flag_strict_ascii` bailout never corrupts `src`.
            try a.aluReg64(.cmp, .rdx, .r9);
            const same_ptr = try a.jccPlaceholder(.e);
            const dst_lt_src = try a.jccPlaceholder(.b);
            try a.movReg64(.rax, .rdx);
            try a.aluReg64(.sub, .rax, .r9);
            const check_dist = try a.jmpPlaceholder();
            try a.patchRel32(dst_lt_src, a.position());
            try a.movReg64(.rax, .r9);
            try a.aluReg64(.sub, .rax, .rdx);
            try a.patchRel32(check_dist, a.position());
            try a.aluReg64(.cmp, .rax, .r10);
            const hit_overlap = try a.jccPlaceholder(.b);
            try a.patchRel32(same_ptr, a.position());

            // xmm2 = splat(bias_add), xmm3 = splat(0x9A), xmm4 = splat(0x20)
            try emitX64SplatByteImm(&a, .xmm2, bias_add);
            try emitX64SplatByteImm(&a, .xmm3, thresh_signed);
            try emitX64SplatByteImm(&a, .xmm4, 0x20);

            const vec_loop = a.position();
            try a.aluImm64(.cmp, .r10, 16);
            const to_tail = try a.jccPlaceholder(.b);
            try a.loadDqu(.xmm0, XMem.baseDisp(.r9, 0));

            try a.load64(.rax, argsMem("flags"));
            try a.aluImm64(.and_, .rax, flag_strict_ascii);
            const skip_ascii_vec = try a.jccPlaceholder(.e);
            try a.pmovmskb(.rax, .xmm0);
            try a.testReg32(.rax, .rax);
            const bail_vec = try a.jccPlaceholder(.ne);
            try a.patchRel32(skip_ascii_vec, a.position());

            try a.movdqa(.xmm1, .xmm0);
            try a.paddb(.xmm1, .xmm2);
            try a.movdqa(.xmm5, .xmm3);
            try a.pcmpgtb(.xmm5, .xmm1); // 0xFF iff in [base..base+25]
            try a.pand(.xmm5, .xmm4); // 0x20 iff in range
            try a.pxor(.xmm0, .xmm5); // flip bit 5
            try a.storeDqu(XMem.baseDisp(.rdx, 0), .xmm0);

            try a.aluImm64(.add, .r9, 16);
            try a.aluImm64(.add, .rdx, 16);
            try a.aluImm64(.add, .rcx, 16);
            try a.aluImm64(.sub, .r10, 16);
            try a.patchRel32(try a.jmpPlaceholder(), vec_loop);

            try a.patchRel32(bail_vec, a.position());
            try a.bsf32(.rax, .rax);
            try a.aluReg64(.add, .rcx, .rax);
            try a.store64(argsMem("out_value"), .rcx);
            try br_non_ascii.append(allocator, try a.jmpPlaceholder());

            try a.patchRel32(to_tail, a.position());
            const tail_loop = a.position();
            try a.testReg64(.r10, .r10);
            const tail_done = try a.jccPlaceholder(.e);
            try a.load8ZeroExt(.rax, XMem.baseDisp(.r9, 0));
            try a.load64(.r11, argsMem("flags"));
            try a.aluImm64(.and_, .r11, flag_strict_ascii);
            const skip_ascii_tail = try a.jccPlaceholder(.e);
            try a.aluImm32(.cmp, .rax, 0x80);
            const bail_tail = try a.jccPlaceholder(.ae);
            try a.patchRel32(skip_ascii_tail, a.position());

            try a.movReg32(.r11, .rax);
            try a.aluImm32(.sub, .r11, base_letter);
            try a.aluImm32(.and_, .r11, 0xff);
            try a.aluImm32(.cmp, .r11, 26);
            const skip_flip = try a.jccPlaceholder(.ae);
            try a.aluImm32(.xor_, .rax, 0x20);
            try a.patchRel32(skip_flip, a.position());
            try a.store8(XMem.baseDisp(.rdx, 0), .rax);

            try a.aluImm64(.add, .r9, 1);
            try a.aluImm64(.add, .rdx, 1);
            try a.aluImm64(.add, .rcx, 1);
            try a.aluImm64(.sub, .r10, 1);
            try a.patchRel32(try a.jmpPlaceholder(), tail_loop);

            try a.patchRel32(bail_tail, a.position());
            try a.store64(argsMem("out_value"), .rcx);
            try br_non_ascii.append(allocator, try a.jmpPlaceholder());

            try a.patchRel32(tail_done, a.position());
            try a.load64(.rax, argsMem("len"));
            try a.load64(.rcx, argsMem("start"));
            try a.aluReg64(.sub, .rax, .rcx);
            try a.store64(argsMem("out_value"), .rax);
            try a.movImm32(.rax, @intFromEnum(Status.ok));
            try ret_branches.emit(&a);

            try a.patchRel32(hit_overlap, a.position());
            try a.movImm32(.rax, @intFromEnum(Status.fallback_overlap));
            try ret_branches.emit(&a);
        },

        .count_utf8_codepoints_bmp => {
            try a.load64(.r9, argsMem("src"));
            try a.load64(.r10, argsMem("len"));
            try a.load64(.rcx, argsMem("start"));
            try a.aluReg64(.cmp, .rcx, .r10);
            try br_oob.append(allocator, try a.jccPlaceholder(.a));
            try a.aluReg64(.add, .r9, .rcx); // src + start
            try a.aluReg64(.sub, .r10, .rcx); // rem = len - start
            try a.movImm32(.rdx, 0); // count = 0
            try a.movImm32(.r11, 0); // state = 0

            const vec_loop = a.position();
            // Pure-ASCII 16-byte SIMD fast path whenever state == 0 and rem >= 16.
            try a.testReg64(.r11, .r11);
            const need_cont = try a.jccPlaceholder(.ne);
            try a.aluImm64(.cmp, .r10, 16);
            const to_scalar = try a.jccPlaceholder(.b);
            try a.loadDqu(.xmm0, XMem.baseDisp(.r9, 0));
            try a.pmovmskb(.rax, .xmm0);
            try a.testReg32(.rax, .rax);
            const has_non_ascii = try a.jccPlaceholder(.ne);

            try a.aluImm64(.add, .rdx, 16);
            try a.aluImm64(.add, .r9, 16);
            try a.aluImm64(.add, .rcx, 16);
            try a.aluImm64(.sub, .r10, 16);
            try a.patchRel32(try a.jmpPlaceholder(), vec_loop);

            // Exact RFC-3629 BMP UTF-8 state machine (states 0..4, validating
            // 0xE0 second byte 0xA0..0xBF and 0xED second byte 0x80..0x9F).
            const scalar_pos = a.position();
            try a.patchRel32(need_cont, scalar_pos);
            try a.patchRel32(to_scalar, scalar_pos);
            try a.patchRel32(has_non_ascii, scalar_pos);
            try a.testReg64(.r10, .r10);
            const end_check = try a.jccPlaceholder(.e);
            try a.load8ZeroExt(.rax, XMem.baseDisp(.r9, 0));
            try a.testReg64(.r11, .r11);
            const expect_lead = try a.jccPlaceholder(.e);

            try a.aluImm64(.cmp, .r11, 3);
            const is_e0_cont = try a.jccPlaceholder(.e);
            try a.aluImm64(.cmp, .r11, 4);
            const is_ed_cont = try a.jccPlaceholder(.e);
            try a.aluImm32(.and_, .rax, 0xc0);
            try a.aluImm32(.cmp, .rax, 0x80);
            const bail_bad_cont = try a.jccPlaceholder(.ne);
            try a.aluImm64(.sub, .r11, 1);
            const adv_after_cont = try a.jmpPlaceholder();

            try a.patchRel32(is_e0_cont, a.position());
            try a.aluImm32(.cmp, .rax, 0xa0);
            const bail_e0_lo = try a.jccPlaceholder(.b);
            try a.aluImm32(.cmp, .rax, 0xc0);
            const bail_e0_hi = try a.jccPlaceholder(.ae);
            try a.movImm32(.r11, 1);
            const adv_after_e0 = try a.jmpPlaceholder();

            try a.patchRel32(is_ed_cont, a.position());
            try a.aluImm32(.cmp, .rax, 0x80);
            const bail_ed_lo = try a.jccPlaceholder(.b);
            try a.aluImm32(.cmp, .rax, 0xa0);
            const bail_ed_hi = try a.jccPlaceholder(.ae);
            try a.movImm32(.r11, 1);
            const adv_after_ed = try a.jmpPlaceholder();

            // state == 0: dispatch ASCII / 2-byte / 0xE0 / 0xED / other 3-byte / invalid.
            try a.patchRel32(expect_lead, a.position());
            try a.aluImm32(.cmp, .rax, 0x80);
            const is_ascii_b = try a.jccPlaceholder(.b);
            try a.aluImm32(.cmp, .rax, 0xc2);
            const bail_low = try a.jccPlaceholder(.b);
            try a.aluImm32(.cmp, .rax, 0xe0);
            const is_lead2 = try a.jccPlaceholder(.b);
            const is_lead_e0 = try a.jccPlaceholder(.e);
            try a.aluImm32(.cmp, .rax, 0xed);
            const is_lead_ed = try a.jccPlaceholder(.e);
            try a.aluImm32(.cmp, .rax, 0xf0);
            const bail_f0 = try a.jccPlaceholder(.ae);
            try a.movImm32(.r11, 2);
            const to_count_3 = try a.jmpPlaceholder();

            try a.patchRel32(is_lead_e0, a.position());
            try a.movImm32(.r11, 3);
            const to_count_e0 = try a.jmpPlaceholder();

            try a.patchRel32(is_lead_ed, a.position());
            try a.movImm32(.r11, 4);
            const to_count_ed = try a.jmpPlaceholder();

            try a.patchRel32(is_lead2, a.position());
            try a.movImm32(.r11, 1);

            const count_inc = a.position();
            try a.patchRel32(is_ascii_b, count_inc);
            try a.patchRel32(to_count_3, count_inc);
            try a.patchRel32(to_count_e0, count_inc);
            try a.patchRel32(to_count_ed, count_inc);
            try a.aluImm64(.add, .rdx, 1);

            const adv_one = a.position();
            try a.patchRel32(adv_after_cont, adv_one);
            try a.patchRel32(adv_after_e0, adv_one);
            try a.patchRel32(adv_after_ed, adv_one);
            try a.aluImm64(.add, .r9, 1);
            try a.aluImm64(.add, .rcx, 1);
            try a.aluImm64(.sub, .r10, 1);
            try a.patchRel32(try a.jmpPlaceholder(), vec_loop);

            // End of buffer: reject truncated trailing sequence if state != 0.
            try a.patchRel32(end_check, a.position());
            try a.testReg64(.r11, .r11);
            const bail_trunc = try a.jccPlaceholder(.ne);
            try a.store64(argsMem("out_value"), .rdx);
            try a.movImm32(.rax, @intFromEnum(Status.ok));
            try ret_branches.emit(&a);

            const bail_pos = a.position();
            try a.patchRel32(bail_bad_cont, bail_pos);
            try a.patchRel32(bail_e0_lo, bail_pos);
            try a.patchRel32(bail_e0_hi, bail_pos);
            try a.patchRel32(bail_ed_lo, bail_pos);
            try a.patchRel32(bail_ed_hi, bail_pos);
            try a.patchRel32(bail_low, bail_pos);
            try a.patchRel32(bail_f0, bail_pos);
            try a.patchRel32(bail_trunc, bail_pos);
            try a.store64(argsMem("out_value"), .rcx);
            try br_non_bmp.append(allocator, try a.jmpPlaceholder());
        },
    }

    if (br_oob.items.len != 0) {
        const pos = a.position();
        for (br_oob.items) |br| try a.patchRel32(br, pos);
        try a.movImm32(.rax, @intFromEnum(Status.trap_out_of_bounds));
        try ret_branches.emit(&a);
    }
    if (br_non_ascii.items.len != 0) {
        const pos = a.position();
        for (br_non_ascii.items) |br| try a.patchRel32(br, pos);
        try a.movImm32(.rax, @intFromEnum(Status.fallback_non_ascii));
        try ret_branches.emit(&a);
    }
    if (br_non_bmp.items.len != 0) {
        const pos = a.position();
        for (br_non_bmp.items) |br| try a.patchRel32(br, pos);
        try a.movImm32(.rax, @intFromEnum(Status.fallback_non_bmp));
        try ret_branches.emit(&a);
    }

    const epilogue_offset = a.position();
    try ret_branches.patchAll(&a, epilogue_offset);
    try a.popReg(.rbp);
    try a.ret();

    const owned = try allocator.dupe(u8, a.bytes());
    errdefer allocator.free(owned);
    const out = CompiledStringKernel{
        .allocator = allocator,
        .op = op,
        .abi = abi,
        .mitigations = mitigations,
        .unwind = .{ .x86_64_frame_pointer = .{
            .epilogue_offset = std.math.cast(u32, epilogue_offset) orelse return error.CodeTooLarge,
            .saved_gpr_count = 0,
        } },
        .code = owned,
    };
    try out.envelope().verify();
    return out;
}

// ===========================================================================
// Scalar reference oracles (used for exhaustive & fuzz verification)
// ===========================================================================

fn oracleIsAscii(buf: []const u8, start: usize) struct { status: Status, out: u64 } {
    if (start > buf.len) return .{ .status = .trap_out_of_bounds, .out = 0 };
    var i = start;
    while (i < buf.len) : (i += 1) {
        if (buf[i] >= 0x80) return .{ .status = .ok, .out = i };
    }
    return .{ .status = .ok, .out = buf.len };
}

fn oracleJsonScan(buf: []const u8, start: usize, strict_ascii: bool) struct { status: Status, out: u64 } {
    if (start > buf.len) return .{ .status = .trap_out_of_bounds, .out = 0 };
    var i = start;
    while (i < buf.len) : (i += 1) {
        const b = buf[i];
        if (b < 0x20 or b == '"' or b == '\\' or (strict_ascii and b >= 0x80)) {
            return .{ .status = .ok, .out = i };
        }
    }
    return .{ .status = .ok, .out = buf.len };
}

fn oracleIndexOfByte(buf: []const u8, start: usize, needle: u8) u64 {
    if (start >= buf.len) return not_found;
    for (buf[start..], start..) |b, i| {
        if (b == needle) return i;
    }
    return not_found;
}

fn oracleIndexOfSubstring(buf: []const u8, needle: []const u8, start: usize) u64 {
    if (needle.len == 0) return @min(start, buf.len);
    if (start > buf.len or needle.len > buf.len - start) return not_found;
    if (std.mem.indexOfPos(u8, buf, start, needle)) |idx| return idx;
    return not_found;
}

fn oracleAsciiCase(src: []const u8, dst: []u8, to_lower: bool, strict_ascii: bool) struct { status: Status, out: u64 } {
    for (src, 0..) |b, i| {
        if (strict_ascii and b >= 0x80) return .{ .status = .fallback_non_ascii, .out = i };
        if (to_lower) {
            dst[i] = if (b >= 'A' and b <= 'Z') b | 0x20 else b;
        } else {
            dst[i] = if (b >= 'a' and b <= 'z') b & ~@as(u8, 0x20) else b;
        }
    }
    return .{ .status = .ok, .out = src.len };
}

fn oracleCountUtf8Bmp(buf: []const u8) struct { status: Status, out: u64 } {
    var count: u64 = 0;
    // state: 0 = lead, 1 = 1 cont, 2 = 2 conts, 3 = E0 2nd byte (A0..BF), 4 = ED 2nd byte (80..9F)
    var state: u8 = 0;
    for (buf, 0..) |b, i| {
        if (state == 3) {
            if (b < 0xa0 or b > 0xbf) return .{ .status = .fallback_non_bmp, .out = i };
            state = 1;
            continue;
        } else if (state == 4) {
            if (b < 0x80 or b > 0x9f) return .{ .status = .fallback_non_bmp, .out = i };
            state = 1;
            continue;
        } else if (state > 0) {
            if ((b & 0xc0) != 0x80) return .{ .status = .fallback_non_bmp, .out = i };
            state -= 1;
            continue;
        }
        if (b < 0x80) {
            count += 1;
        } else if (b < 0xc2) {
            return .{ .status = .fallback_non_bmp, .out = i };
        } else if (b < 0xe0) {
            count += 1;
            state = 1;
        } else if (b == 0xe0) {
            count += 1;
            state = 3;
        } else if (b == 0xed) {
            count += 1;
            state = 4;
        } else if (b >= 0xf0) {
            return .{ .status = .fallback_non_bmp, .out = i };
        } else {
            count += 1;
            state = 2;
        }
    }
    if (state != 0) return .{ .status = .fallback_non_bmp, .out = buf.len };
    return .{ .status = .ok, .out = count };
}

// ===========================================================================
// Tests: 6-ABI compilation + live W^X execution vs scalar oracles
// ===========================================================================

fn defaultMitigationsFor(abi: TargetAbi) MitigationPolicy {
    return switch (abi.isa()) {
        .aarch64 => .{ .aarch64_bti = abi == .linux_aarch64 },
        .x86_64 => .{ .x86_cet_ibt = abi == .linux_x86_64 },
    };
}

test "string_simd: compiles and verifies ArtifactEnvelope across all 6 ABIs and all 7 ops" {
    const abis = [_]TargetAbi{
        .darwin_aarch64,
        .linux_aarch64,
        .windows_aarch64,
        .linux_x86_64,
        .darwin_x86_64,
        .windows_x86_64,
    };
    const ops = std.meta.tags(StringOp);
    for (abis) |abi| {
        const mits = defaultMitigationsFor(abi);
        for (ops) |op| {
            var compiled = try compile(std.testing.allocator, op, abi, mits);
            defer compiled.deinit();
            try std.testing.expect(compiled.code.len > 0);
            try compiled.envelope().verify();
            if (mits.aarch64_bti) {
                try std.testing.expectEqualSlices(u8, &.{ 0x5f, 0x24, 0x03, 0xd5 }, compiled.code[0..4]);
            }
            if (mits.x86_cet_ibt) {
                try std.testing.expectEqualSlices(u8, &.{ 0xf3, 0x0f, 0x1e, 0xfa }, compiled.code[0..4]);
            }
        }
    }
}

test "string_simd: live is_ascii across all lengths, alignments, and byte positions" {
    const host = TargetAbi.host() orelse return error.SkipZigTest;
    var compiled = try compile(std.testing.allocator, .is_ascii, host, defaultMitigationsFor(host));
    defer compiled.deinit();
    var published = try compiled.publishHost();
    defer published.deinit();

    var storage: [300]u8 = undefined;
    @memset(&storage, 'a');

    // Out-of-bounds start guard.
    var oob = StringKernelArgs{ .src = @intFromPtr(&storage), .len = 10, .start = 11 };
    try std.testing.expectEqual(Status.trap_out_of_bounds, published.call(&oob));

    // Exhaustive lengths 0..65, alignments 0..15, and every single byte position.
    for (0..16) |align_off| {
        for (0..66) |len| {
            const slice = storage[align_off .. align_off + len];
            @memset(slice, 'x');
            var args = StringKernelArgs{ .src = @intFromPtr(slice.ptr), .len = len, .start = 0 };
            try std.testing.expectEqual(Status.ok, published.call(&args));
            try std.testing.expectEqual(@as(u64, len), args.out_value);

            for (0..len) |pos| {
                slice[pos] = 0x80;
                defer slice[pos] = 'x';
                var a2 = StringKernelArgs{ .src = @intFromPtr(slice.ptr), .len = len, .start = 0 };
                try std.testing.expectEqual(Status.ok, published.call(&a2));
                try std.testing.expectEqual(@as(u64, pos), a2.out_value);

                // Resume past the non-ASCII byte.
                var a3 = StringKernelArgs{ .src = @intFromPtr(slice.ptr), .len = len, .start = pos + 1 };
                try std.testing.expectEqual(Status.ok, published.call(&a3));
                try std.testing.expectEqual(@as(u64, len), a3.out_value);
            }
        }
    }
}

test "string_simd: live json_scan_unescaped_prefix across all 256 bytes, lengths, and strict_ascii" {
    const host = TargetAbi.host() orelse return error.SkipZigTest;
    var compiled = try compile(std.testing.allocator, .json_scan_unescaped_prefix, host, defaultMitigationsFor(host));
    defer compiled.deinit();
    var published = try compiled.publishHost();
    defer published.deinit();

    var buf: [280]u8 = undefined;

    // Test every single byte value 0..255 at every lane 0..33 in both modes.
    for ([_]bool{ false, true }) |strict| {
        const flags: u64 = if (strict) flag_strict_ascii else 0;
        for (0..256) |b_usize| {
            const b: u8 = @intCast(b_usize);
            for ([_]usize{ 0, 1, 7, 15, 16, 17, 31, 32, 33 }) |pos| {
                const len: usize = pos + 5;
                @memset(buf[0..len], 'A');
                buf[pos] = b;
                const expected = oracleJsonScan(buf[0..len], 0, strict);
                var args = StringKernelArgs{
                    .src = @intFromPtr(&buf),
                    .len = len,
                    .start = 0,
                    .flags = flags,
                };
                try std.testing.expectEqual(expected.status, published.call(&args));
                try std.testing.expectEqual(expected.out, args.out_value);
            }
        }
    }

    // OOB start trap.
    var oob = StringKernelArgs{ .src = @intFromPtr(&buf), .len = 8, .start = 9 };
    try std.testing.expectEqual(Status.trap_out_of_bounds, published.call(&oob));
}

test "string_simd: live index_of_byte exhaustive and alignment sweep" {
    const host = TargetAbi.host() orelse return error.SkipZigTest;
    var compiled = try compile(std.testing.allocator, .index_of_byte, host, defaultMitigationsFor(host));
    defer compiled.deinit();
    var published = try compiled.publishHost();
    defer published.deinit();

    var storage: [128]u8 = undefined;
    for (0..16) |off| {
        for (0..50) |len| {
            const slice = storage[off .. off + len];
            @memset(slice, '.');
            var miss = StringKernelArgs{
                .src = @intFromPtr(slice.ptr),
                .len = len,
                .start = 0,
                .needle_byte = ':',
            };
            try std.testing.expectEqual(Status.ok, published.call(&miss));
            try std.testing.expectEqual(not_found, miss.out_value);

            for (0..len) |pos| {
                slice[pos] = ':';
                defer slice[pos] = '.';
                var hit = StringKernelArgs{
                    .src = @intFromPtr(slice.ptr),
                    .len = len,
                    .start = 0,
                    .needle_byte = ':',
                };
                try std.testing.expectEqual(Status.ok, published.call(&hit));
                try std.testing.expectEqual(@as(u64, pos), hit.out_value);

                // Search starting past pos returns not_found.
                var past = StringKernelArgs{
                    .src = @intFromPtr(slice.ptr),
                    .len = len,
                    .start = pos + 1,
                    .needle_byte = ':',
                };
                try std.testing.expectEqual(Status.ok, published.call(&past));
                try std.testing.expectEqual(not_found, past.out_value);
            }
        }
    }
}

test "string_simd: live index_of_substring differential fuzz vs std.mem.indexOfPos" {
    const host = TargetAbi.host() orelse return error.SkipZigTest;
    var compiled = try compile(std.testing.allocator, .index_of_substring, host, defaultMitigationsFor(host));
    defer compiled.deinit();
    var published = try compiled.publishHost();
    defer published.deinit();

    // Targeted edge cases: empty needle, 1-byte, 2-byte, repeated prefix false positives,
    // boundary hits across 16-byte SIMD chunks, and start > len.
    const hay = "aaaaabaaaabaaaacaaaaabaaaabaaaacaaaaabaaaabaaaacXYZ!end";
    const needles = [_][]const u8{ "", "a", "b", "c", "aa", "ab", "aaac", "aaaabaaaac", "XYZ!", "end", "nope", hay };
    for (needles) |needle| {
        for (0..hay.len + 3) |start| {
            const expected = oracleIndexOfSubstring(hay, needle, start);
            var args = StringKernelArgs{
                .src = @intFromPtr(hay.ptr),
                .len = hay.len,
                .needle = @intFromPtr(needle.ptr),
                .needle_len = needle.len,
                .start = start,
            };
            try std.testing.expectEqual(Status.ok, published.call(&args));
            try std.testing.expectEqual(expected, args.out_value);
        }
    }

    // Seeded 400-case fuzz over small alphabets (high false-positive density!).
    var prng = std.Random.DefaultPrng.init(0x5712_64a1);
    const rng = prng.random();
    var hbuf: [256]u8 = undefined;
    var nbuf: [32]u8 = undefined;
    for (0..400) |_| {
        const hlen = rng.intRangeAtMost(usize, 0, 200);
        const nlen = rng.intRangeAtMost(usize, 0, 20);
        const alpha: u8 = if (rng.boolean()) 2 else 4;
        for (0..hlen) |i| hbuf[i] = 'a' + rng.uintLessThan(u8, alpha);
        for (0..nlen) |i| nbuf[i] = 'a' + rng.uintLessThan(u8, alpha);
        const start = rng.intRangeAtMost(usize, 0, hlen + 2);
        const expected = oracleIndexOfSubstring(hbuf[0..hlen], nbuf[0..nlen], start);
        var args = StringKernelArgs{
            .src = @intFromPtr(&hbuf),
            .len = hlen,
            .needle = @intFromPtr(&nbuf),
            .needle_len = nlen,
            .start = start,
        };
        try std.testing.expectEqual(Status.ok, published.call(&args));
        try std.testing.expectEqual(expected, args.out_value);
    }
}

test "string_simd: live ascii_to_lower and ascii_to_upper (disjoint, in-place, and strict_ascii bailout)" {
    const host = TargetAbi.host() orelse return error.SkipZigTest;
    var cl = try compile(std.testing.allocator, .ascii_to_lower, host, defaultMitigationsFor(host));
    defer cl.deinit();
    var pl = try cl.publishHost();
    defer pl.deinit();

    var cu = try compile(std.testing.allocator, .ascii_to_upper, host, defaultMitigationsFor(host));
    defer cu.deinit();
    var pu = try cu.publishHost();
    defer pu.deinit();

    // All 128 ASCII bytes + boundary chars '@', 'A', 'Z', '[', '`', 'a', 'z', '{'.
    var ascii_all: [128]u8 = undefined;
    for (0..128) |i| ascii_all[i] = @intCast(i);

    var out_low: [128]u8 = undefined;
    var exp_low: [128]u8 = undefined;
    const rl = oracleAsciiCase(&ascii_all, &exp_low, true, true);
    var al = StringKernelArgs{
        .src = @intFromPtr(&ascii_all),
        .dst = @intFromPtr(&out_low),
        .len = 128,
        .flags = flag_strict_ascii,
    };
    try std.testing.expectEqual(rl.status, pl.call(&al));
    try std.testing.expectEqual(rl.out, al.out_value);
    try std.testing.expectEqualSlices(u8, &exp_low, &out_low);

    // In-place upper transform on out_low!
    var exp_up: [128]u8 = undefined;
    const ru = oracleAsciiCase(&out_low, &exp_up, false, true);
    var au = StringKernelArgs{
        .src = @intFromPtr(&out_low),
        .dst = @intFromPtr(&out_low),
        .len = 128,
        .flags = flag_strict_ascii,
    };
    try std.testing.expectEqual(ru.status, pu.call(&au));
    try std.testing.expectEqual(ru.out, au.out_value);
    try std.testing.expectEqualSlices(u8, &exp_up, &out_low);

    // Non-ASCII bailout in strict mode at every position 0..35, and pass-through in non-strict mode.
    var src: [40]u8 = undefined;
    var dst: [40]u8 = undefined;
    var exp: [40]u8 = undefined;
    for (0..36) |pos| {
        const len: usize = pos + 3;
        for (0..len) |i| src[i] = @intCast('A' + (i % 26));
        src[pos] = 0xc3;

        var strict_args = StringKernelArgs{
            .src = @intFromPtr(&src),
            .dst = @intFromPtr(&dst),
            .len = len,
            .flags = flag_strict_ascii,
        };
        try std.testing.expectEqual(Status.fallback_non_ascii, pl.call(&strict_args));
        try std.testing.expectEqual(@as(u64, pos), strict_args.out_value);

        const exp_ns = oracleAsciiCase(src[0..len], exp[0..len], true, false);
        var ns_args = StringKernelArgs{
            .src = @intFromPtr(&src),
            .dst = @intFromPtr(&dst),
            .len = len,
            .flags = 0,
        };
        try std.testing.expectEqual(exp_ns.status, pl.call(&ns_args));
        try std.testing.expectEqual(exp_ns.out, ns_args.out_value);
        try std.testing.expectEqualSlices(u8, exp[0..len], dst[0..len]);
    }
}

test "string_simd: live count_utf8_codepoints_bmp across ASCII, 2/3-byte UTF-8, and 4-byte surrogate bailout" {
    const host = TargetAbi.host() orelse return error.SkipZigTest;
    var compiled = try compile(std.testing.allocator, .count_utf8_codepoints_bmp, host, defaultMitigationsFor(host));
    defer compiled.deinit();
    var published = try compiled.publishHost();
    defer published.deinit();

    const samples = [_][]const u8{
        "",
        "hello world",
        "0123456789abcdef",
        "caf\xc3\xa9 na\xc3\xafve \xe2\x82\xac\xe4\xb8\xad\xe6\x96\x87 — BMP UTF-8 string spanning multiple 16-byte SIMD lanes!",
        "emoji \xf0\x9f\x9a\x80 triggers exact non-BMP bailout",
        "\xf0\x90\x80\x80",
    };
    for (samples) |s| {
        const expected = oracleCountUtf8Bmp(s);
        var args = StringKernelArgs{ .src = @intFromPtr(s.ptr), .len = s.len };
        try std.testing.expectEqual(expected.status, published.call(&args));
        try std.testing.expectEqual(expected.out, args.out_value);
    }

    // Seeded 200-case fuzz across all byte patterns 0..255.
    var prng = std.Random.DefaultPrng.init(0x07f8_c0de);
    const rng = prng.random();
    var buf: [257]u8 = undefined;
    for (0..200) |iter| {
        const len = rng.intRangeAtMost(usize, 0, 257);
        const allow_non_bmp = (iter % 4 == 0);
        for (0..len) |i| {
            buf[i] = if (allow_non_bmp) rng.int(u8) else rng.uintLessThan(u8, 0xf0);
        }
        const expected = oracleCountUtf8Bmp(buf[0..len]);
        var args = StringKernelArgs{ .src = @intFromPtr(&buf), .len = len };
        try std.testing.expectEqual(expected.status, published.call(&args));
        try std.testing.expectEqual(expected.out, args.out_value);
    }
}
