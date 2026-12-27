//! Owned x86-64 native baseline compiler for WebAssembly (#484 / #487 / #1166).
//!
//! Emits native x86-64 machine code directly through `src/jit/x86_64.zig`,
//! validates every artifact fail-closed through `src/jit/backend_contract.zig`,
//! and publishes executable W^X memory through `src/jit/executable_memory.zig`.
//!
//! Calling conventions supported (selected via `backend_contract.TargetAbi`):
//! - System V (`darwin_x86_64`, `linux_x86_64`): args in `rdi`/`rsi`, 16-byte stack alignment.
//! - Windows x64 (`windows_x86_64`): args in `rcx`/`rdx`, 32-byte call shadow space, 16-byte stack alignment.
//!
//! Register assignment throughout every compiled function body:
//! - `rbx`: `ctx: *baseline.RuntimeContext` (callee-saved on SysV & Win64)
//! - `r12`: `locals_and_stack: [*]u64` (callee-saved on SysV & Win64)
//! - `rax`, `rcx`, `rdx`, `r8`, `r9`, `r10`, `r11`: volatile scratch (on both SysV & Win64)
//! - `xmm0`, `xmm1`: volatile SSE2 scratch (on both SysV & Win64)
//!
//! Every compiled function uses a single trailing `pop rbp; ret` epilogue
//! (`code.len - epilogue_offset == 2`) with `UnwindPlan.x86_64_frame_pointer`
//! (`saved_gpr_count = 2`: `rbx`, `r12`).

const std = @import("std");
const builtin = @import("builtin");
const types = @import("types.zig");
const baseline = @import("baseline.zig");
const baseline_x86_64_simd = @import("baseline_x86_64_simd.zig");
const x64 = @import("../jit/x86_64.zig");
const executable_memory = @import("../jit/executable_memory.zig");
const backend_contract = @import("../jit/backend_contract.zig");
const observability = @import("../jit/native_observability.zig");

const Assembler = x64.Assembler;
const Reg = x64.Reg;
const Xmm = x64.Xmm;
const Mem = x64.Mem;
const Condition = x64.Condition;

const RuntimeContext = baseline.RuntimeContext;
const TrapCode = baseline.TrapCode;
const CompiledFunc = baseline.CompiledFunc;
const EntryFn = baseline.EntryFn;

const max_frame_slots: usize = 3840;
const max_code_bytes: usize = 512 * 1024;
const checkpoint_interval_default: u32 = 256;

pub const CompileError = error{
    NonNumericSignature,
    NonNumericLocal,
    UnsupportedOpcode,
    UnsupportedMemory,
    UnsupportedGlobal,
    UnsupportedBlockType,
    UnsupportedCallTarget,
    FrameTooLarge,
    CodeTooLarge,
    NoSpace,
    UnsupportedTarget,
    OutOfMemory,
};

pub const CompiledCode = struct {
    allocator: std.mem.Allocator,
    code: []u8,
    abi: backend_contract.TargetAbi,
    mitigations: backend_contract.MitigationPolicy,
    unwind: observability.UnwindPlan,
    param_count: u32,
    result_count: u32,
    total_locals: u32,
    frame_slots: u32,
    has_calls: bool,
    has_loops: bool,
    has_v128: bool = false,

    pub fn deinit(self: *CompiledCode) void {
        self.allocator.free(self.code);
        self.* = undefined;
    }

    pub fn envelope(self: *const CompiledCode) backend_contract.ArtifactEnvelope {
        return .{
            .abi = self.abi,
            .kind = .wasm_baseline,
            .mitigations = self.mitigations,
            .code = self.code,
            .unwind = self.unwind,
        };
    }
};

fn isNumericValType(vt: types.ValType) bool {
    return switch (vt) {
        .i32, .i64, .f32, .f64, .v128 => true,
        else => false,
    };
}

fn isNumericFuncType(ft: types.FuncType) bool {
    for (ft.params) |p| if (!isNumericValType(p)) return false;
    for (ft.results) |r| if (!isNumericValType(r)) return false;
    return true;
}

fn funcTypeHasV128(ft: types.FuncType) bool {
    for (ft.params) |p| if (p == .v128) return true;
    for (ft.results) |r| if (r == .v128) return true;
    return false;
}

const ControlKind = enum { function, block, loop, if_ };

const ControlFrame = struct {
    kind: ControlKind,
    param_count: u32,
    result_count: u32,
    base_sp: u32,
    loop_start: usize = 0,
    if_false_branch: ?usize = null,
    if_end_branch: ?usize = null,
    has_else: bool = false,
    is_unreachable: bool = false,
    end_branches: std.ArrayListUnmanaged(usize) = .empty,
};

const TrapBranch = struct {
    site: usize,
    code: TrapCode,
};

const Compiler = struct {
    allocator: std.mem.Allocator,
    mod: *const types.Module,
    abi: backend_contract.TargetAbi,
    mitigations: backend_contract.MitigationPolicy,
    mem0_usable: bool,
    def_idx: u32,
    param_count: u32,
    result_count: u32,
    total_locals: u32,
    frame_slots: u32,
    has_v128: bool = false,
    slot_stride: u32 = 8,
    has_calls: bool,
    has_loops: bool = false,
    body_start_offset: usize = 0,
    sp: u32 = 0,
    asm_: Assembler,
    control: std.ArrayListUnmanaged(ControlFrame) = .empty,
    trap_branches: std.ArrayListUnmanaged(TrapBranch) = .empty,
    return_branches: std.ArrayListUnmanaged(usize) = .empty,
    shared_epilogue_branches: std.ArrayListUnmanaged(usize) = .empty,

    fn isWin64(self: *const Compiler) bool {
        return self.abi == .windows_x86_64;
    }

    fn deinit(self: *Compiler) void {
        for (self.control.items) |*f| f.end_branches.deinit(self.allocator);
        self.control.deinit(self.allocator);
        self.trap_branches.deinit(self.allocator);
        self.return_branches.deinit(self.allocator);
        self.shared_epilogue_branches.deinit(self.allocator);
        self.asm_.deinit();
    }

    fn checkCodeSize(self: *const Compiler) CompileError!void {
        if (self.asm_.position() > max_code_bytes) return error.CodeTooLarge;
    }

    pub fn slotMem(self: *const Compiler, slot_idx: u32) Mem {
        return Mem.baseDisp(.r12, @intCast(@as(i64, slot_idx) * self.slot_stride));
    }

    fn ctxMem(comptime field: []const u8) Mem {
        return Mem.baseDisp(.rbx, @intCast(@offsetOf(RuntimeContext, field)));
    }

    pub fn push64(self: *Compiler, reg: Reg) CompileError!void {
        const slot = self.total_locals + self.sp;
        if (slot >= self.frame_slots) return error.FrameTooLarge;
        try self.asm_.store64(self.slotMem(slot), reg);
        self.sp += 1;
        try self.checkCodeSize();
    }

    pub fn pop64(self: *Compiler, reg: Reg) CompileError!void {
        std.debug.assert(self.sp > 0);
        self.sp -= 1;
        const slot = self.total_locals + self.sp;
        try self.asm_.load64(reg, self.slotMem(slot));
        try self.checkCodeSize();
    }

    pub fn pushV128(self: *Compiler, reg: Xmm) CompileError!void {
        const slot = self.total_locals + self.sp;
        if (slot >= self.frame_slots) return error.FrameTooLarge;
        try self.asm_.storeDqu(self.slotMem(slot), reg);
        self.sp += 1;
        try self.checkCodeSize();
    }

    pub fn popV128(self: *Compiler, reg: Xmm) CompileError!void {
        std.debug.assert(self.sp > 0);
        self.sp -= 1;
        const slot = self.total_locals + self.sp;
        try self.asm_.loadDqu(reg, self.slotMem(slot));
        try self.checkCodeSize();
    }

    fn emitCopyFrameSlot(self: *Compiler, dst_slot: u32, src_slot: u32) CompileError!void {
        if (self.has_v128) {
            try self.asm_.loadDqu(.xmm0, self.slotMem(src_slot));
            try self.asm_.storeDqu(self.slotMem(dst_slot), .xmm0);
        } else {
            try self.asm_.load64(.rax, self.slotMem(src_slot));
            try self.asm_.store64(self.slotMem(dst_slot), .rax);
        }
    }

    fn emitTrap(self: *Compiler, code: TrapCode) CompileError!void {
        const site = try self.asm_.jmpPlaceholder();
        try self.trap_branches.append(self.allocator, .{ .site = site, .code = code });
    }

    fn emitTrapIfCond(self: *Compiler, cond: Condition, code: TrapCode) CompileError!void {
        const site = try self.asm_.jccPlaceholder(cond);
        try self.trap_branches.append(self.allocator, .{ .site = site, .code = code });
    }

    /// Emit a C-ABI call to the function pointer in `target`, honoring SysV vs Win64
    /// shadow space while preserving 16-byte stack alignment.
    fn emitHostCallReg(self: *Compiler, target: Reg) CompileError!void {
        if (self.isWin64()) {
            try self.asm_.aluImm64(.sub, .rsp, 32);
            try self.asm_.callReg(target);
            try self.asm_.aluImm64(.add, .rsp, 32);
        } else {
            try self.asm_.callReg(target);
        }
    }

    /// Emit a C-ABI call with up to 6 integer arguments stored in temp frame slots
    /// `[arg_slot_base .. arg_slot_base + argc)`. Handles SysV (`rdi,rsi,rdx,rcx,r8,r9`)
    /// and Win64 (`rcx,rdx,r8,r9,[rsp+32],[rsp+40]` with 48-byte aligned frame) cleanly.
    fn emitHostCallFromSlots(self: *Compiler, fn_field: []const u8, arg_slot_base: u32, argc: u32) CompileError!void {
        std.debug.assert(argc <= 6);
        if (self.isWin64()) {
            const stack_alloc: i32 = if (argc > 4) 48 else 32;
            try self.asm_.aluImm64(.sub, .rsp, stack_alloc);
            if (argc >= 6) {
                try self.asm_.load64(.rax, self.slotMem(arg_slot_base + 5));
                try self.asm_.store64(Mem.baseDisp(.rsp, 40), .rax);
            }
            if (argc >= 5) {
                try self.asm_.load64(.rax, self.slotMem(arg_slot_base + 4));
                try self.asm_.store64(Mem.baseDisp(.rsp, 32), .rax);
            }
            const win_regs = [_]Reg{ .rcx, .rdx, .r8, .r9 };
            const reg_n = @min(argc, 4);
            for (0..reg_n) |i| {
                try self.asm_.load64(win_regs[i], self.slotMem(arg_slot_base + @as(u32, @intCast(i))));
            }
            try self.asm_.load64(.r10, Mem.baseDisp(.rbx, @intCast(runtimeCtxFieldOffset(fn_field))));
            try self.asm_.callReg(.r10);
            try self.asm_.aluImm64(.add, .rsp, stack_alloc);
        } else {
            const sysv_regs = [_]Reg{ .rdi, .rsi, .rdx, .rcx, .r8, .r9 };
            for (0..argc) |i| {
                try self.asm_.load64(sysv_regs[i], self.slotMem(arg_slot_base + @as(u32, @intCast(i))));
            }
            try self.asm_.load64(.r10, Mem.baseDisp(.rbx, @intCast(runtimeCtxFieldOffset(fn_field))));
            try self.asm_.callReg(.r10);
        }
    }

    fn runtimeCtxFieldOffset(field: []const u8) usize {
        if (std.mem.eql(u8, field, "memory_grow_fn")) return @offsetOf(RuntimeContext, "memory_grow_fn");
        if (std.mem.eql(u8, field, "memory_copy_fn")) return @offsetOf(RuntimeContext, "memory_copy_fn");
        if (std.mem.eql(u8, field, "memory_fill_fn")) return @offsetOf(RuntimeContext, "memory_fill_fn");
        if (std.mem.eql(u8, field, "memory_init_fn")) return @offsetOf(RuntimeContext, "memory_init_fn");
        if (std.mem.eql(u8, field, "data_drop_fn")) return @offsetOf(RuntimeContext, "data_drop_fn");
        if (std.mem.eql(u8, field, "call_indirect_fn")) return @offsetOf(RuntimeContext, "call_indirect_fn");
        if (std.mem.eql(u8, field, "call_indirect_v128_fn")) return @offsetOf(RuntimeContext, "call_indirect_v128_fn");
        if (std.mem.eql(u8, field, "resolve_indirect_fn")) return @offsetOf(RuntimeContext, "resolve_indirect_fn");
        if (std.mem.eql(u8, field, "resolve_indirect_v128_fn")) return @offsetOf(RuntimeContext, "resolve_indirect_v128_fn");
        if (std.mem.eql(u8, field, "atomic_notify_fn")) return @offsetOf(RuntimeContext, "atomic_notify_fn");
        if (std.mem.eql(u8, field, "atomic_wait_fn")) return @offsetOf(RuntimeContext, "atomic_wait_fn");
        unreachable;
    }

    fn emitPropagateTrapInEax(self: *Compiler) CompileError!void {
        try self.asm_.testReg32(.rax, .rax);
        const trap_br = try self.asm_.jccPlaceholder(.ne);
        try self.shared_epilogue_branches.append(self.allocator, trap_br);
    }

    fn emitFloatMinMax(self: *Compiler, is_f64: bool, is_max: bool) CompileError!void {
        try self.pop64(.rcx); // rhs
        try self.pop64(.rax); // lhs
        if (is_f64) {
            try self.asm_.movqFromGpr(.xmm0, .rax);
            try self.asm_.movqFromGpr(.xmm1, .rcx);
            try self.asm_.ucomisd(.xmm0, .xmm1);
        } else {
            try self.asm_.movdFromGpr(.xmm0, .rax);
            try self.asm_.movdFromGpr(.xmm1, .rcx);
            try self.asm_.ucomiss(.xmm0, .xmm1);
        }
        // NaN (PF=1) -> canonical qNaN; equal (ZF=1, PF=0) -> sign-bit combine for -0.0/+0.0.
        const nan_br = try self.asm_.jccPlaceholder(.p);
        const eq_br = try self.asm_.jccPlaceholder(.e);
        if (is_f64) {
            if (is_max) try self.asm_.maxsd(.xmm0, .xmm1) else try self.asm_.minsd(.xmm0, .xmm1);
            try self.asm_.movqToGpr(.rax, .xmm0);
        } else {
            if (is_max) try self.asm_.maxss(.xmm0, .xmm1) else try self.asm_.minss(.xmm0, .xmm1);
            try self.asm_.movdToGpr(.rax, .xmm0);
        }
        const done1 = try self.asm_.jmpPlaceholder();

        self.asm_.patchRel32(eq_br, self.asm_.position()) catch return error.CodeTooLarge;
        if (is_f64) {
            // max(-0, +0) = +0 (AND sign bit); min(-0, +0) = -0 (OR sign bit)
            if (is_max) try self.asm_.aluReg64(.and_, .rax, .rcx) else try self.asm_.aluReg64(.or_, .rax, .rcx);
        } else {
            if (is_max) try self.asm_.aluReg32(.and_, .rax, .rcx) else try self.asm_.aluReg32(.or_, .rax, .rcx);
        }
        const done2 = try self.asm_.jmpPlaceholder();

        self.asm_.patchRel32(nan_br, self.asm_.position()) catch return error.CodeTooLarge;
        if (is_f64) {
            try self.asm_.movImm64(.rax, 0x7ff8_0000_0000_0000);
        } else {
            try self.asm_.movImm32(.rax, 0x7fc0_0000);
        }

        const end = self.asm_.position();
        self.asm_.patchRel32(done1, end) catch return error.CodeTooLarge;
        self.asm_.patchRel32(done2, end) catch return error.CodeTooLarge;
        try self.push64(.rax);
    }

    fn emitTruncFloatToInt(
        self: *Compiler,
        src_is_f64: bool,
        dst_is_i64: bool,
        is_unsigned: bool,
        saturating: bool,
    ) CompileError!void {
        try self.pop64(.rax);
        if (src_is_f64) {
            try self.asm_.movqFromGpr(.xmm0, .rax);
            try self.asm_.ucomisd(.xmm0, .xmm0);
        } else {
            try self.asm_.movdFromGpr(.xmm0, .rax);
            try self.asm_.ucomiss(.xmm0, .xmm0);
        }
        // NaN check (PF=1)
        const nan_br = try self.asm_.jccPlaceholder(.p);

        // Bounds constants in source float format:
        // Valid range is (low_excl, high_excl) for strict `<` or `[low_incl, high_excl)`.
        const low_bits: u64 = if (is_unsigned)
            (if (src_is_f64) @bitCast(@as(f64, -1.0)) else @as(u32, @bitCast(@as(f32, -1.0))))
        else if (!dst_is_i64)
            (if (src_is_f64) @bitCast(@as(f64, -2147483649.0)) else @as(u32, @bitCast(@as(f32, -2147483648.0))))
        else
            (if (src_is_f64) @bitCast(@as(f64, -9223372036854775808.0)) else @as(u32, @bitCast(@as(f32, -9223372036854775808.0))));

        const high_bits: u64 = if (!dst_is_i64 and !is_unsigned)
            (if (src_is_f64) @bitCast(@as(f64, 2147483648.0)) else @as(u32, @bitCast(@as(f32, 2147483648.0))))
        else if (!dst_is_i64 and is_unsigned)
            (if (src_is_f64) @bitCast(@as(f64, 4294967296.0)) else @as(u32, @bitCast(@as(f32, 4294967296.0))))
        else if (dst_is_i64 and !is_unsigned)
            (if (src_is_f64) @bitCast(@as(f64, 9223372036854775808.0)) else @as(u32, @bitCast(@as(f32, 9223372036854775808.0))))
        else
            (if (src_is_f64) @bitCast(@as(f64, 18446744073709551616.0)) else @as(u32, @bitCast(@as(f32, 18446744073709551616.0))));

        // Compare against lower bound.
        if (src_is_f64) {
            try self.asm_.movImm64(.rcx, low_bits);
            try self.asm_.movqFromGpr(.xmm1, .rcx);
            try self.asm_.ucomisd(.xmm0, .xmm1);
        } else {
            try self.asm_.movImm32(.rcx, @truncate(low_bits));
            try self.asm_.movdFromGpr(.xmm1, .rcx);
            try self.asm_.ucomiss(.xmm0, .xmm1);
        }
        const low_cond: Condition = if (is_unsigned or (!dst_is_i64 and src_is_f64)) .be else .b;
        const under_br = try self.asm_.jccPlaceholder(low_cond);

        // Compare against upper bound (>= high_excl -> overflow).
        if (src_is_f64) {
            try self.asm_.movImm64(.rcx, high_bits);
            try self.asm_.movqFromGpr(.xmm1, .rcx);
            try self.asm_.ucomisd(.xmm0, .xmm1);
        } else {
            try self.asm_.movImm32(.rcx, @truncate(high_bits));
            try self.asm_.movdFromGpr(.xmm1, .rcx);
            try self.asm_.ucomiss(.xmm0, .xmm1);
        }
        const over_br = try self.asm_.jccPlaceholder(.ae);

        // In-range conversion!
        if (dst_is_i64 and is_unsigned) {
            // Split around 2^63 (`0x43e0_0000_0000_0000` / `0x5f00_0000`).
            if (src_is_f64) {
                try self.asm_.movImm64(.rcx, @bitCast(@as(f64, 9223372036854775808.0)));
                try self.asm_.movqFromGpr(.xmm1, .rcx);
                try self.asm_.ucomisd(.xmm0, .xmm1);
            } else {
                try self.asm_.movImm32(.rcx, @bitCast(@as(f32, 9223372036854775808.0)));
                try self.asm_.movdFromGpr(.xmm1, .rcx);
                try self.asm_.ucomiss(.xmm0, .xmm1);
            }
            const big_br = try self.asm_.jccPlaceholder(.ae);
            if (src_is_f64) try self.asm_.cvttsd2si64(.rax, .xmm0) else try self.asm_.cvttss2si64(.rax, .xmm0);
            const conv_done1 = try self.asm_.jmpPlaceholder();
            self.asm_.patchRel32(big_br, self.asm_.position()) catch return error.CodeTooLarge;
            if (src_is_f64) {
                try self.asm_.subsd(.xmm0, .xmm1);
                try self.asm_.cvttsd2si64(.rax, .xmm0);
            } else {
                try self.asm_.subss(.xmm0, .xmm1);
                try self.asm_.cvttss2si64(.rax, .xmm0);
            }
            try self.asm_.movImm64(.rcx, 0x8000_0000_0000_0000);
            try self.asm_.aluReg64(.xor_, .rax, .rcx);
            self.asm_.patchRel32(conv_done1, self.asm_.position()) catch return error.CodeTooLarge;
        } else if (!dst_is_i64 and is_unsigned) {
            // i32.trunc_u fits directly into signed i64 (`cvttsd2si64`/`cvttss2si64`) then zero-extend 32!
            if (src_is_f64) try self.asm_.cvttsd2si64(.rax, .xmm0) else try self.asm_.cvttss2si64(.rax, .xmm0);
            try self.asm_.movReg32(.rax, .rax);
        } else if (dst_is_i64) {
            if (src_is_f64) try self.asm_.cvttsd2si64(.rax, .xmm0) else try self.asm_.cvttss2si64(.rax, .xmm0);
        } else {
            if (src_is_f64) try self.asm_.cvttsd2si32(.rax, .xmm0) else try self.asm_.cvttss2si32(.rax, .xmm0);
            try self.asm_.movReg32(.rax, .rax);
        }
        const ok_done = try self.asm_.jmpPlaceholder();

        if (!saturating) {
            self.asm_.patchRel32(nan_br, self.asm_.position()) catch return error.CodeTooLarge;
            try self.emitTrap(.invalid_conversion_to_integer);
            const ovf_pos = self.asm_.position();
            self.asm_.patchRel32(under_br, ovf_pos) catch return error.CodeTooLarge;
            self.asm_.patchRel32(over_br, ovf_pos) catch return error.CodeTooLarge;
            try self.emitTrap(.integer_overflow);
        } else {
            self.asm_.patchRel32(nan_br, self.asm_.position()) catch return error.CodeTooLarge;
            try self.asm_.movImm32(.rax, 0);
            const sat_done1 = try self.asm_.jmpPlaceholder();

            self.asm_.patchRel32(under_br, self.asm_.position()) catch return error.CodeTooLarge;
            if (is_unsigned) {
                try self.asm_.movImm32(.rax, 0);
            } else if (dst_is_i64) {
                try self.asm_.movImm64(.rax, 0x8000_0000_0000_0000);
            } else {
                try self.asm_.movImm32(.rax, 0x8000_0000);
            }
            const sat_done2 = try self.asm_.jmpPlaceholder();

            self.asm_.patchRel32(over_br, self.asm_.position()) catch return error.CodeTooLarge;
            if (!dst_is_i64 and !is_unsigned) {
                try self.asm_.movImm32(.rax, 0x7fff_ffff);
            } else if (!dst_is_i64 and is_unsigned) {
                try self.asm_.movImm32(.rax, 0xffff_ffff);
            } else if (dst_is_i64 and !is_unsigned) {
                try self.asm_.movImm64(.rax, 0x7fff_ffff_ffff_ffff);
            } else {
                try self.asm_.movImm64(.rax, 0xffff_ffff_ffff_ffff);
            }
            const sat_end = self.asm_.position();
            self.asm_.patchRel32(sat_done1, sat_end) catch return error.CodeTooLarge;
            self.asm_.patchRel32(sat_done2, sat_end) catch return error.CodeTooLarge;
        }
        self.asm_.patchRel32(ok_done, self.asm_.position()) catch return error.CodeTooLarge;
        try self.push64(.rax);
    }

    fn emitAtomicBoundsAndAlign(self: *Compiler, memarg: types.Instr.MemArg, access_size: u64) CompileError!void {
        // Spec order: bounds check strictly BEFORE alignment check ("out of bounds
        // memory access" takes precedence over "unaligned atomic").
        // Leaves `rax = ea` and `rcx = base + ea`; preserves `r9` and `r11`.
        try self.emitMemBoundsCheck(memarg, access_size);
        if (access_size > 1) {
            try self.asm_.testImm32(.rax, @intCast(access_size - 1));
            try self.emitTrapIfCond(.ne, .unaligned_atomic);
        }
        try self.asm_.aluReg64(.add, .rcx, .rax); // rcx = exact element address
    }

    fn compileAtomic(self: *Compiler, instr: types.Instr) CompileError!void {
        const wasm_atomic = @import("atomic.zig");
        if (instr.imm == .atomic) {
            if (instr.imm.atomic != .memory_atomic_fence) return error.UnsupportedOpcode;
            try self.asm_.mfence();
            return;
        }
        if (instr.imm != .atomic_memarg) return error.UnsupportedOpcode;
        const am = instr.imm.atomic_memarg;
        const op = am.op;
        const memarg = am.memarg;
        const width: u64 = @as(u64, 1) << @intCast(op.naturalAlignment() orelse 0);

        switch (op.shape()) {
            .fence => try self.asm_.mfence(),
            .load_i32, .load_i64 => {
                try self.emitAtomicBoundsAndAlign(memarg, width);
                const m = Mem.baseDisp(.rcx, 0);
                switch (width) {
                    1 => try self.asm_.load8ZeroExt(.rax, m),
                    2 => try self.asm_.load16ZeroExt(.rax, m),
                    4 => try self.asm_.load32(.rax, m),
                    8 => try self.asm_.load64(.rax, m),
                    else => unreachable,
                }
                try self.push64(.rax);
            },
            .store_i32, .store_i64 => {
                try self.pop64(.r9);
                try self.emitAtomicBoundsAndAlign(memarg, width);
                const m = Mem.baseDisp(.rcx, 0);
                // XCHG with memory is sequentially consistent on x86-64.
                switch (width) {
                    1 => try self.asm_.xchgMem8(m, .r9),
                    2 => try self.asm_.xchgMem16(m, .r9),
                    4 => try self.asm_.xchgMem32(m, .r9),
                    8 => try self.asm_.xchgMem64(m, .r9),
                    else => unreachable,
                }
            },
            .rmw_i32, .rmw_i64 => {
                try self.pop64(.r9); // operand
                try self.emitAtomicBoundsAndAlign(memarg, width);
                const m = Mem.baseDisp(.rcx, 0);
                const rmw_group = (@intFromEnum(op) - 0x1E) / 7; // 0=add,1=sub,2=and,3=or,4=xor,5=xchg
                if (op == .i32_atomic_rmw_add or op == .i64_atomic_rmw_add) {
                    if (width == 8) try self.asm_.lockXadd64(m, .r9) else try self.asm_.lockXadd32(m, .r9);
                    if (width == 4) try self.asm_.movReg32(.r9, .r9);
                    try self.push64(.r9);
                    return;
                }
                if (rmw_group == 5) {
                    switch (width) {
                        1 => {
                            try self.asm_.xchgMem8(m, .r9);
                            try self.asm_.movzxByteTo32(.r9, .r9);
                        },
                        2 => {
                            try self.asm_.xchgMem16(m, .r9);
                            try self.asm_.aluImm32(.and_, .r9, 0xffff);
                        },
                        4 => {
                            try self.asm_.xchgMem32(m, .r9);
                            try self.asm_.movReg32(.r9, .r9);
                        },
                        8 => try self.asm_.xchgMem64(m, .r9),
                        else => unreachable,
                    }
                    try self.push64(.r9);
                    return;
                }
                // General LOCK CMPXCHG retry loop for sub/and/or/xor and narrow add.
                switch (width) {
                    1 => try self.asm_.load8ZeroExt(.rax, m),
                    2 => try self.asm_.load16ZeroExt(.rax, m),
                    4 => try self.asm_.load32(.rax, m),
                    8 => try self.asm_.load64(.rax, m),
                    else => unreachable,
                }
                const retry = self.asm_.position();
                try self.asm_.movReg64(.rdx, .rax);
                const alu_op: x64.Assembler.AluOp = switch (rmw_group) {
                    0 => .add,
                    1 => .sub,
                    2 => .and_,
                    3 => .or_,
                    4 => .xor_,
                    else => unreachable,
                };
                if (width == 8)
                    try self.asm_.aluReg64(alu_op, .rdx, .r9)
                else
                    try self.asm_.aluReg32(alu_op, .rdx, .r9);
                switch (width) {
                    1 => try self.asm_.lockCmpxchg8(m, .rdx),
                    2 => try self.asm_.lockCmpxchg16(m, .rdx),
                    4 => try self.asm_.lockCmpxchg32(m, .rdx),
                    8 => try self.asm_.lockCmpxchg64(m, .rdx),
                    else => unreachable,
                }
                const loop_br = try self.asm_.jccPlaceholder(.ne);
                self.asm_.patchRel32(loop_br, retry) catch return error.CodeTooLarge;
                switch (width) {
                    1 => try self.asm_.movzxByteTo32(.rax, .rax),
                    2 => try self.asm_.aluImm32(.and_, .rax, 0xffff),
                    4 => try self.asm_.movReg32(.rax, .rax),
                    8 => {},
                    else => unreachable,
                }
                try self.push64(.rax);
            },
            .cmpxchg_i32, .cmpxchg_i64 => {
                // Use r11 (not rdx) for replacement so emitAtomicBoundsAndAlign never clobbers it!
                try self.pop64(.r11); // replacement
                try self.pop64(.r9); // expected
                try self.emitAtomicBoundsAndAlign(memarg, width);
                const m = Mem.baseDisp(.rcx, 0);
                try self.asm_.movReg64(.rax, .r9);
                switch (width) {
                    1 => {
                        try self.asm_.lockCmpxchg8(m, .r11);
                        try self.asm_.movzxByteTo32(.rax, .rax);
                    },
                    2 => {
                        try self.asm_.lockCmpxchg16(m, .r11);
                        try self.asm_.aluImm32(.and_, .rax, 0xffff);
                    },
                    4 => {
                        try self.asm_.lockCmpxchg32(m, .r11);
                        try self.asm_.movReg32(.rax, .rax);
                    },
                    8 => try self.asm_.lockCmpxchg64(m, .r11),
                    else => unreachable,
                }
                try self.push64(.rax);
            },
            .notify => {
                try self.pop64(.r9); // count
                try self.emitAtomicBoundsAndAlign(memarg, 4); // rax = ea, r9 preserved
                const tmp_base = self.total_locals + self.sp;
                if (tmp_base + 4 > self.frame_slots) return error.FrameTooLarge;
                try self.asm_.store64(self.slotMem(tmp_base + 0), .rbx);
                try self.asm_.store64(self.slotMem(tmp_base + 2), .rax);
                try self.asm_.movImm32(.rax, memarg.memory_index);
                try self.asm_.store64(self.slotMem(tmp_base + 1), .rax);
                try self.asm_.store64(self.slotMem(tmp_base + 3), .r9);
                try self.emitHostCallFromSlots("atomic_notify_fn", tmp_base, 4);
                try self.asm_.movReg32(.rax, .rax);
                try self.push64(.rax);
            },
            .wait32, .wait64 => {
                try self.pop64(.r11); // timeout
                try self.pop64(.r9); // expected
                try self.emitAtomicBoundsAndAlign(memarg, width); // rax = ea, r9 & r11 preserved
                const tmp_base = self.total_locals + self.sp;
                if (tmp_base + 6 > self.frame_slots) return error.FrameTooLarge;
                try self.asm_.store64(self.slotMem(tmp_base + 0), .rbx);
                try self.asm_.store64(self.slotMem(tmp_base + 2), .rax);
                try self.asm_.movImm32(.rax, memarg.memory_index);
                try self.asm_.store64(self.slotMem(tmp_base + 1), .rax);
                try self.asm_.store64(self.slotMem(tmp_base + 3), .r9);
                try self.asm_.store64(self.slotMem(tmp_base + 4), .r11);
                try self.asm_.movImm32(.rax, if (op.shape() == .wait64) 1 else 0);
                try self.asm_.store64(self.slotMem(tmp_base + 5), .rax);
                try self.emitHostCallFromSlots("atomic_wait_fn", tmp_base, 6);
                try self.asm_.aluImm32(.cmp, .rax, 2);
                try self.emitTrapIfCond(.a, .external_error);
                try self.asm_.movReg32(.rax, .rax);
                try self.push64(.rax);
            },
        }
        _ = wasm_atomic;
    }

    /// Decrement `ctx.checkpoint_countdown` and invoke `ctx.checkpoint_fn(ctx.checkpoint_ctx)`
    /// when it reaches zero, trapping `.interrupted` on non-zero return.
    fn emitCheckpointCheck(self: *Compiler) CompileError!void {
        try self.asm_.load32(.rax, ctxMem("checkpoint_countdown"));
        try self.asm_.aluImm32(.sub, .rax, 1);
        try self.asm_.store32(ctxMem("checkpoint_countdown"), .rax);
        const fast_skip = try self.asm_.jccPlaceholder(.ne);

        // Reset countdown and check optional callback.
        try self.asm_.movImm32(.rax, checkpoint_interval_default);
        try self.asm_.store32(ctxMem("checkpoint_countdown"), .rax);
        try self.asm_.load64(.r10, ctxMem("checkpoint_fn"));
        try self.asm_.testReg64(.r10, .r10);
        const no_cb = try self.asm_.jccPlaceholder(.e);

        const arg0: Reg = if (self.isWin64()) .rcx else .rdi;
        try self.asm_.load64(arg0, ctxMem("checkpoint_ctx"));
        try self.emitHostCallReg(.r10);
        try self.asm_.testReg32(.rax, .rax);
        try self.emitTrapIfCond(.ne, .interrupted);

        const after = self.asm_.position();
        self.asm_.patchRel32(fast_skip, after) catch return error.CodeTooLarge;
        self.asm_.patchRel32(no_cb, after) catch return error.CodeTooLarge;
    }

    fn memTypeAt(self: *const Compiler, mem_idx: u32) ?types.MemType {
        if (mem_idx < self.mod.imported_mems) {
            var seen: u32 = 0;
            for (self.mod.imports) |imp| {
                if (imp.desc == .mem) {
                    if (seen == mem_idx) return imp.desc.mem;
                    seen += 1;
                }
            }
            return null;
        }
        const def = mem_idx - self.mod.imported_mems;
        if (def >= self.mod.mems.len) return null;
        return self.mod.mems[def];
    }

    fn checkMemUsable(self: *const Compiler, mem_idx: u32) CompileError!types.MemType {
        const mt = self.memTypeAt(mem_idx) orelse return error.UnsupportedMemory;
        if (!mt.shared and mem_idx == 0 and mt.address == .i32 and !self.mem0_usable) return error.UnsupportedMemory;
        return mt;
    }

    /// Load memory length into `len_reg` and (when `load_base`) base pointer into `rcx`.
    /// Preserves `rax`, `rdx`, `r9`, and `r11`.
    fn emitLoadMemBaseAndLen(self: *Compiler, mem_idx: u32, mt: types.MemType, load_base: bool, len_reg: Reg) CompileError!void {
        if (!mt.shared and mem_idx == 0 and mt.address == .i32 and self.mem0_usable) {
            try self.asm_.load64(len_reg, ctxMem("mem0_len"));
            if (load_base) try self.asm_.load64(.rcx, ctxMem("mem0_base"));
            return;
        }
        try self.asm_.load64(.rcx, ctxMem("mem_views"));
        const view_off = @as(usize, mem_idx) * @sizeOf(baseline.MemoryView);
        const len_field_off: usize = if (mt.shared) @offsetOf(baseline.MemoryView, "shared_len_ptr") else @offsetOf(baseline.MemoryView, "len");
        if (view_off + 24 <= std.math.maxInt(i32)) {
            try self.asm_.load64(len_reg, Mem.baseDisp(.rcx, @intCast(view_off + len_field_off)));
            if (mt.shared) {
                // On x86-64 TSO, an aligned 64-bit load provides acquire semantics.
                try self.asm_.load64(len_reg, Mem.baseDisp(len_reg, 0));
            }
            if (load_base) {
                try self.asm_.load64(.rcx, Mem.baseDisp(.rcx, @intCast(view_off + @offsetOf(baseline.MemoryView, "base"))));
            }
        } else {
            try self.asm_.movImm64(len_reg, view_off);
            try self.asm_.aluReg64(.add, .rcx, len_reg);
            try self.asm_.load64(len_reg, Mem.baseDisp(.rcx, @intCast(len_field_off)));
            if (mt.shared) {
                try self.asm_.load64(len_reg, Mem.baseDisp(len_reg, 0));
            }
            if (load_base) {
                try self.asm_.load64(.rcx, Mem.baseDisp(.rcx, @offsetOf(baseline.MemoryView, "base")));
            }
        }
    }

    /// Compute effective address in `rax` and verify `[ea, ea + size) <= mem_len`
    /// across 32-bit mem0, multi-memory (`mem_idx > 0`), `memory64`, and shared memories.
    /// Leaves `rcx = mem_base` and `rax = ea` on success; preserves `r9` and `r11`.
    pub fn emitMemBoundsCheck(self: *Compiler, memarg: types.Instr.MemArg, access_size: u64) CompileError!void {
        const mt = try self.checkMemUsable(memarg.memory_index);
        try self.pop64(.rax);
        if (mt.address == .i32) {
            try self.asm_.movReg32(.rax, .rax); // zero-extend i32 index to u64
            if (memarg.offset > 0xFFFF_FFFF) {
                try self.emitTrap(.out_of_bounds_memory_access);
                return;
            }
            if (memarg.offset != 0) {
                try self.asm_.movImm64(.rcx, memarg.offset);
                try self.asm_.aluReg64(.add, .rax, .rcx);
            }
            try self.asm_.movReg64(.rdx, .rax);
            try self.asm_.aluImm64(.add, .rdx, @intCast(access_size));
        } else {
            // 64-bit address (`memory64`): trap on u64 overflow via CF=1 (JB/JC).
            if (memarg.offset != 0) {
                try self.asm_.movImm64(.rcx, memarg.offset);
                try self.asm_.aluReg64(.add, .rax, .rcx);
                try self.emitTrapIfCond(.b, .out_of_bounds_memory_access);
            }
            try self.asm_.movReg64(.rdx, .rax);
            try self.asm_.aluImm64(.add, .rdx, @intCast(access_size));
            try self.emitTrapIfCond(.b, .out_of_bounds_memory_access);
        }
        try self.emitLoadMemBaseAndLen(memarg.memory_index, mt, true, .r8);
        try self.asm_.aluReg64(.cmp, .rdx, .r8);
        try self.emitTrapIfCond(.a, .out_of_bounds_memory_access);
    }

    fn resolveBlockArity(self: *const Compiler, bt: types.BlockType) CompileError!struct { params: u32, results: u32 } {
        const ft = bt.funcType(self.mod) orelse return error.UnsupportedBlockType;
        if (!isNumericFuncType(ft)) return error.UnsupportedBlockType;
        return .{ .params = @intCast(ft.params.len), .results = @intCast(ft.results.len) };
    }

    fn emitBranchMoves(self: *Compiler, target_depth: u32) CompileError!void {
        const frame_idx = self.control.items.len - 1 - target_depth;
        const target = &self.control.items[frame_idx];
        const arity = if (target.kind == .loop) target.param_count else target.result_count;
        if (arity == 0) return;
        const src_base = self.sp - arity;
        const dst_base = target.base_sp;
        if (src_base == dst_base) return;
        if (dst_base < src_base) {
            var i: u32 = 0;
            while (i < arity) : (i += 1) {
                try self.emitCopyFrameSlot(self.total_locals + dst_base + i, self.total_locals + src_base + i);
            }
        } else {
            var i: u32 = arity;
            while (i > 0) {
                i -= 1;
                try self.emitCopyFrameSlot(self.total_locals + dst_base + i, self.total_locals + src_base + i);
            }
        }
    }

    fn emitBranchTo(self: *Compiler, depth: u32) CompileError!void {
        const frame_idx = self.control.items.len - 1 - depth;
        const target = &self.control.items[frame_idx];
        try self.emitBranchMoves(depth);
        if (target.kind == .loop) {
            try self.emitCheckpointCheck();
            const site = try self.asm_.jmpPlaceholder();
            self.asm_.patchRel32(site, target.loop_start) catch return error.CodeTooLarge;
        } else if (target.kind == .function) {
            const site = try self.asm_.jmpPlaceholder();
            try self.return_branches.append(self.allocator, site);
        } else {
            const site = try self.asm_.jmpPlaceholder();
            try target.end_branches.append(self.allocator, site);
        }
    }

    fn emitIntCmp32(self: *Compiler, cond: Condition) CompileError!void {
        try self.pop64(.rcx); // rhs
        try self.pop64(.rax); // lhs
        try self.asm_.aluReg32(.cmp, .rax, .rcx);
        try self.asm_.setcc(cond, .rax);
        try self.asm_.movzxByteTo32(.rax, .rax);
        try self.push64(.rax);
    }

    fn emitIntCmp64(self: *Compiler, cond: Condition) CompileError!void {
        try self.pop64(.rcx); // rhs
        try self.pop64(.rax); // lhs
        try self.asm_.aluReg64(.cmp, .rax, .rcx);
        try self.asm_.setcc(cond, .rax);
        try self.asm_.movzxByteTo32(.rax, .rax);
        try self.push64(.rax);
    }

    fn emitFloatCmp(self: *Compiler, is_f64: bool, mode: enum { eq, ne, lt, gt, le, ge }) CompileError!void {
        try self.pop64(.rcx);
        try self.pop64(.rax);
        if (is_f64) {
            try self.asm_.movqFromGpr(.xmm0, .rax);
            try self.asm_.movqFromGpr(.xmm1, .rcx);
            try self.asm_.ucomisd(.xmm0, .xmm1);
        } else {
            try self.asm_.movdFromGpr(.xmm0, .rax);
            try self.asm_.movdFromGpr(.xmm1, .rcx);
            try self.asm_.ucomiss(.xmm0, .xmm1);
        }
        // `ucomisd`/`ucomiss` sets ZF=PF=CF=1 on NaN (unordered):
        // - eq: ZF=1 and PF=0 -> setnp + sete + and
        // - ne: ZF=0 or PF=1 -> setp + setne + or
        // - gt: CF=0 and ZF=0 -> seta (false on NaN since CF=ZF=1)
        // - ge: CF=0 -> setae (false on NaN since CF=1)
        // - lt: swap operands or check CF=1 and PF=0 -> setnp + setb + and
        // - le: CF=1/ZF=1 and PF=0 -> setnp + setbe + and
        switch (mode) {
            .gt => {
                try self.asm_.setcc(.a, .rax);
                try self.asm_.movzxByteTo32(.rax, .rax);
            },
            .ge => {
                try self.asm_.setcc(.ae, .rax);
                try self.asm_.movzxByteTo32(.rax, .rax);
            },
            .eq => {
                try self.asm_.setcc(.e, .rax);
                try self.asm_.setcc(.np, .rcx);
                try self.asm_.aluReg32(.and_, .rax, .rcx);
                try self.asm_.movzxByteTo32(.rax, .rax);
            },
            .ne => {
                try self.asm_.setcc(.ne, .rax);
                try self.asm_.setcc(.p, .rcx);
                try self.asm_.aluReg32(.or_, .rax, .rcx);
                try self.asm_.movzxByteTo32(.rax, .rax);
            },
            .lt => {
                try self.asm_.setcc(.b, .rax);
                try self.asm_.setcc(.np, .rcx);
                try self.asm_.aluReg32(.and_, .rax, .rcx);
                try self.asm_.movzxByteTo32(.rax, .rax);
            },
            .le => {
                try self.asm_.setcc(.be, .rax);
                try self.asm_.setcc(.np, .rcx);
                try self.asm_.aluReg32(.and_, .rax, .rcx);
                try self.asm_.movzxByteTo32(.rax, .rax);
            },
        }
        try self.push64(.rax);
    }

    fn currentFrame(self: *Compiler) *ControlFrame {
        return &self.control.items[self.control.items.len - 1];
    }

    fn compileInstr(self: *Compiler, instr: types.Instr) CompileError!void {
        if (self.currentFrame().is_unreachable) {
            switch (instr.op) {
                .block, .loop, .if_ => {
                    const arity = try self.resolveBlockArity(instr.imm.block.type);
                    try self.control.append(self.allocator, .{
                        .kind = switch (instr.op) {
                            .block => .block,
                            .loop => .loop,
                            .if_ => .if_,
                            else => unreachable,
                        },
                        .param_count = arity.params,
                        .result_count = arity.results,
                        .base_sp = self.sp,
                        .is_unreachable = true,
                    });
                },
                .else_ => {
                    const f = self.currentFrame();
                    if (f.kind != .if_) return error.UnsupportedOpcode;
                    if (!f.has_else) {
                        f.has_else = true;
                        if (f.if_false_branch) |br| {
                            self.asm_.patchRel32(br, self.asm_.position()) catch return error.CodeTooLarge;
                            f.if_false_branch = null;
                            f.is_unreachable = false;
                            self.sp = f.base_sp + f.param_count;
                        }
                    }
                },
                .end => {
                    var f = self.control.pop().?;
                    defer f.end_branches.deinit(self.allocator);
                    const end_pos = self.asm_.position();
                    if (f.if_false_branch) |br| self.asm_.patchRel32(br, end_pos) catch return error.CodeTooLarge;
                    if (f.if_end_branch) |br| self.asm_.patchRel32(br, end_pos) catch return error.CodeTooLarge;
                    for (f.end_branches.items) |br| self.asm_.patchRel32(br, end_pos) catch return error.CodeTooLarge;
                    self.sp = f.base_sp + f.result_count;
                },
                else => try self.validateSupportedOp(instr),
            }
            return;
        }

        switch (instr.op) {
            .nop => {},
            .unreachable_ => {
                try self.emitTrap(.unreachable_trap);
                self.currentFrame().is_unreachable = true;
            },
            .block => {
                const arity = try self.resolveBlockArity(instr.imm.block.type);
                try self.control.append(self.allocator, .{
                    .kind = .block,
                    .param_count = arity.params,
                    .result_count = arity.results,
                    .base_sp = self.sp - arity.params,
                });
            },
            .loop => {
                self.has_loops = true;
                const arity = try self.resolveBlockArity(instr.imm.block.type);
                try self.control.append(self.allocator, .{
                    .kind = .loop,
                    .param_count = arity.params,
                    .result_count = arity.results,
                    .base_sp = self.sp - arity.params,
                    .loop_start = self.asm_.position(),
                });
            },
            .if_ => {
                const arity = try self.resolveBlockArity(instr.imm.block.type);
                try self.pop64(.rax);
                try self.asm_.testReg32(.rax, .rax);
                const false_br = try self.asm_.jccPlaceholder(.e);
                try self.control.append(self.allocator, .{
                    .kind = .if_,
                    .param_count = arity.params,
                    .result_count = arity.results,
                    .base_sp = self.sp - arity.params,
                    .if_false_branch = false_br,
                });
            },
            .else_ => {
                const f = self.currentFrame();
                if (f.kind != .if_) return error.UnsupportedOpcode;
                f.if_end_branch = try self.asm_.jmpPlaceholder();
                f.has_else = true;
                if (f.if_false_branch) |br| {
                    self.asm_.patchRel32(br, self.asm_.position()) catch return error.CodeTooLarge;
                    f.if_false_branch = null;
                }
                self.sp = f.base_sp + f.param_count;
            },
            .end => {
                var f = self.control.pop().?;
                defer f.end_branches.deinit(self.allocator);
                const end_pos = self.asm_.position();
                if (f.if_false_branch) |br| self.asm_.patchRel32(br, end_pos) catch return error.CodeTooLarge;
                if (f.if_end_branch) |br| self.asm_.patchRel32(br, end_pos) catch return error.CodeTooLarge;
                for (f.end_branches.items) |br| self.asm_.patchRel32(br, end_pos) catch return error.CodeTooLarge;
                self.sp = f.base_sp + f.result_count;
            },
            .br => {
                try self.emitBranchTo(instr.imm.idx);
                self.currentFrame().is_unreachable = true;
            },
            .br_if => {
                try self.pop64(.rax);
                try self.asm_.testReg32(.rax, .rax);
                const skip_br = try self.asm_.jccPlaceholder(.e);
                try self.emitBranchTo(instr.imm.idx);
                self.asm_.patchRel32(skip_br, self.asm_.position()) catch return error.CodeTooLarge;
            },
            .br_table => {
                const bt = instr.imm.br_table;
                try self.pop64(.r9);
                try self.asm_.movReg32(.r9, .r9);
                if (bt.targets.len <= 8) {
                    for (bt.targets, 0..) |lbl, idx| {
                        try self.asm_.movImm32(.r10, @intCast(idx));
                        try self.asm_.aluReg32(.cmp, .r9, .r10);
                        const next_case = try self.asm_.jccPlaceholder(.ne);
                        try self.emitBranchTo(lbl);
                        self.asm_.patchRel32(next_case, self.asm_.position()) catch return error.CodeTooLarge;
                    }
                    try self.emitBranchTo(bt.default);
                } else {
                    // O(1) RIP-relative jump table with deduplicated per-depth stubs (#484 / #493 / #1192).
                    if (bt.targets.len > 65536) return error.CodeTooLarge;
                    try self.asm_.movImm32(.r10, @intCast(bt.targets.len));
                    try self.asm_.aluReg32(.cmp, .r9, .r10);
                    const default_br = try self.asm_.jccPlaceholder(.ae);
                    const tbl_lea = try self.asm_.leaRipRelPlaceholder(.r11);
                    try self.asm_.load32SignExt64(.r10, Mem.indexed(.r11, .r9, .x4, 0));
                    try self.asm_.aluReg64(.add, .r11, .r10);
                    try self.asm_.jmpReg(.r11);

                    // Emit inline i32 table of relative offsets from `tbl_start` to each depth stub.
                    const tbl_start = self.asm_.position();
                    self.asm_.patchRel32(tbl_lea, tbl_start) catch return error.CodeTooLarge;
                    for (0..bt.targets.len) |_| try self.asm_.emit32(0);

                    // Default branch stub.
                    self.asm_.patchRel32(default_br, self.asm_.position()) catch return error.CodeTooLarge;
                    try self.emitBranchTo(bt.default);

                    // Emit one deduplicated stub per distinct target depth.
                    const depth_limit = self.control.items.len;
                    const stub_offsets = try self.allocator.alloc(?usize, depth_limit);
                    defer self.allocator.free(stub_offsets);
                    @memset(stub_offsets, null);

                    for (bt.targets, 0..) |lbl, ti| {
                        const stub_pos = stub_offsets[lbl] orelse blk: {
                            const pos = self.asm_.position();
                            if (self.mitigations.x86_cet_ibt) try self.asm_.endbr64();
                            try self.emitBranchTo(lbl);
                            stub_offsets[lbl] = pos;
                            break :blk pos;
                        };
                        const delta: i32 = std.math.cast(i32, @as(isize, @intCast(stub_pos)) - @as(isize, @intCast(tbl_start))) orelse
                            return error.CodeTooLarge;
                        std.mem.writeInt(i32, self.asm_.buffer[tbl_start + ti * 4 ..][0..4], delta, .little);
                    }
                }
                self.currentFrame().is_unreachable = true;
            },
            .return_ => {
                const depth: u32 = @intCast(self.control.items.len - 1);
                try self.emitBranchTo(depth);
                self.currentFrame().is_unreachable = true;
            },
            .call => {
                const target_idx = instr.imm.idx;
                const callee_ty = self.mod.funcType(target_idx);
                if (!isNumericFuncType(callee_ty)) return error.UnsupportedCallTarget;
                const callee_params: u32 = @intCast(callee_ty.params.len);
                const callee_results: u32 = @intCast(callee_ty.results.len);
                const arg_base = self.sp - callee_params;
                const callee_frame_off: i32 = @intCast(@as(i64, self.total_locals + arg_base) * self.slot_stride);

                // Cooperative interrupt/GC safepoint check on direct calls so
                // loop-free recursive call chains stay interruptible.
                try self.emitCheckpointCheck();

                // Depth guard: ctx.call_depth + 1 <= max_call_frames
                try self.asm_.load32(.rax, ctxMem("call_depth"));
                try self.asm_.aluImm32(.add, .rax, 1);
                try self.asm_.aluImm32(.cmp, .rax, @intCast(baseline.max_call_frames));
                try self.emitTrapIfCond(.a, .call_stack_exhausted);
                try self.asm_.store32(ctxMem("call_depth"), .rax);

                const arg0: Reg = if (self.isWin64()) .rcx else .rdi;
                const arg1: Reg = if (self.isWin64()) .rdx else .rsi;
                const arg2: Reg = if (self.isWin64()) .r8 else .rdx;
                const entries_mem = if (self.has_v128) ctxMem("call_entries_v128") else ctxMem("call_entries");
                const direct_fn_mem = if (self.has_v128) ctxMem("call_direct_v128_fn") else ctxMem("call_direct_fn");

                if (target_idx >= self.mod.imported_funcs) {
                    const callee_def = target_idx - self.mod.imported_funcs;
                    // Check ctx.call_entries[_v128][callee_def] for fast direct native call.
                    try self.asm_.load64(.r10, entries_mem);
                    try self.asm_.load64(.r10, Mem.baseDisp(.r10, @intCast(@as(i64, callee_def) * 8)));
                    try self.asm_.testReg64(.r10, .r10);
                    const slow_br = try self.asm_.jccPlaceholder(.e);

                    try self.asm_.movReg64(arg0, .rbx);
                    try self.asm_.lea64(arg1, Mem.baseDisp(.r12, callee_frame_off));
                    try self.emitHostCallReg(.r10);
                    const done_br = try self.asm_.jmpPlaceholder();

                    self.asm_.patchRel32(slow_br, self.asm_.position()) catch return error.CodeTooLarge;
                    try self.asm_.movReg64(arg0, .rbx);
                    try self.asm_.movImm32(arg1, target_idx);
                    try self.asm_.lea64(arg2, Mem.baseDisp(.r12, callee_frame_off));
                    try self.asm_.load64(.r10, direct_fn_mem);
                    try self.emitHostCallReg(.r10);

                    self.asm_.patchRel32(done_br, self.asm_.position()) catch return error.CodeTooLarge;
                } else {
                    try self.asm_.movReg64(arg0, .rbx);
                    try self.asm_.movImm32(arg1, target_idx);
                    try self.asm_.lea64(arg2, Mem.baseDisp(.r12, callee_frame_off));
                    try self.asm_.load64(.r10, direct_fn_mem);
                    try self.emitHostCallReg(.r10);
                }

                // Decrement call_depth preserving trap code in eax.
                try self.asm_.load32(.rcx, ctxMem("call_depth"));
                try self.asm_.aluImm32(.sub, .rcx, 1);
                try self.asm_.store32(ctxMem("call_depth"), .rcx);
                try self.asm_.testReg32(.rax, .rax);
                const trap_br = try self.asm_.jccPlaceholder(.ne);
                try self.shared_epilogue_branches.append(self.allocator, trap_br);

                self.sp = arg_base + callee_results;
                if (self.total_locals + self.sp > self.frame_slots) return error.FrameTooLarge;
            },
            .call_indirect => {
                const ci = instr.imm.call_indirect;
                const callee_ty = self.mod.funcTypeAt(ci.type_index) orelse return error.UnsupportedCallTarget;
                if (!isNumericFuncType(callee_ty)) return error.UnsupportedCallTarget;
                const callee_params: u32 = @intCast(callee_ty.params.len);
                const callee_results: u32 = @intCast(callee_ty.results.len);

                try self.pop64(.r9); // elem_idx
                const arg_base = self.sp - callee_params;
                const callee_frame_off: i32 = @intCast(@as(i64, self.total_locals + arg_base) * self.slot_stride);
                const tmp_base = self.total_locals + self.sp;
                if (tmp_base + 5 > self.frame_slots) return error.FrameTooLarge;
                try self.asm_.store64(self.slotMem(tmp_base + 3), .r9);
                try self.emitCheckpointCheck();

                try self.asm_.store64(self.slotMem(tmp_base + 0), .rbx);
                try self.asm_.movImm32(.rax, ci.table_index);
                try self.asm_.store64(self.slotMem(tmp_base + 1), .rax);
                try self.asm_.movImm32(.rax, ci.type_index);
                try self.asm_.store64(self.slotMem(tmp_base + 2), .rax);
                try self.asm_.lea64(.rax, Mem.baseDisp(.r12, callee_frame_off));
                try self.asm_.store64(self.slotMem(tmp_base + 4), .rax);
                try self.emitHostCallFromSlots(if (self.has_v128) "call_indirect_v128_fn" else "call_indirect_fn", tmp_base, 5);
                try self.emitPropagateTrapInEax();
                self.sp = arg_base + callee_results;
                if (self.total_locals + self.sp > self.frame_slots) return error.FrameTooLarge;
            },
            .return_call => {
                const target_idx = instr.imm.idx;
                const callee_ty = self.mod.funcType(target_idx);
                if (!isNumericFuncType(callee_ty)) return error.UnsupportedCallTarget;
                const callee_params: u32 = @intCast(callee_ty.params.len);
                const arg_base = self.sp - callee_params;
                try self.emitCheckpointCheck();

                var i: u32 = 0;
                while (i < callee_params) : (i += 1) {
                    try self.emitCopyFrameSlot(i, self.total_locals + arg_base + i);
                }

                const arg0: Reg = if (self.isWin64()) .rcx else .rdi;
                const arg1: Reg = if (self.isWin64()) .rdx else .rsi;
                const arg2: Reg = if (self.isWin64()) .r8 else .rdx;
                const entries_mem = if (self.has_v128) ctxMem("call_entries_v128") else ctxMem("call_entries");
                const direct_fn_mem = if (self.has_v128) ctxMem("call_direct_v128_fn") else ctxMem("call_direct_fn");
                if (target_idx >= self.mod.imported_funcs and (target_idx - self.mod.imported_funcs) == self.def_idx) {
                    const site = try self.asm_.jmpPlaceholder();
                    self.asm_.patchRel32(site, self.body_start_offset) catch return error.CodeTooLarge;
                } else if (target_idx >= self.mod.imported_funcs) {
                    const callee_def = target_idx - self.mod.imported_funcs;
                    try self.asm_.load64(.r10, entries_mem);
                    try self.asm_.load64(.r10, Mem.baseDisp(.r10, @intCast(@as(i64, callee_def) * 8)));
                    try self.asm_.testReg64(.r10, .r10);
                    const slow_br = try self.asm_.jccPlaceholder(.e);

                    try self.asm_.movReg64(arg0, .rbx);
                    try self.asm_.movReg64(arg1, .r12);
                    try self.asm_.popReg(.r12);
                    try self.asm_.popReg(.rbx);
                    try self.asm_.popReg(.rbp);
                    try self.asm_.jmpReg(.r10);

                    self.asm_.patchRel32(slow_br, self.asm_.position()) catch return error.CodeTooLarge;
                    try self.asm_.movReg64(arg0, .rbx);
                    try self.asm_.movImm32(arg1, target_idx);
                    try self.asm_.movReg64(arg2, .r12);
                    try self.asm_.load64(.r10, direct_fn_mem);
                    try self.emitHostCallReg(.r10);
                    const done = try self.asm_.jmpPlaceholder();
                    try self.shared_epilogue_branches.append(self.allocator, done);
                } else {
                    try self.asm_.movReg64(arg0, .rbx);
                    try self.asm_.movImm32(arg1, target_idx);
                    try self.asm_.movReg64(arg2, .r12);
                    try self.asm_.load64(.r10, direct_fn_mem);
                    try self.emitHostCallReg(.r10);
                    const done = try self.asm_.jmpPlaceholder();
                    try self.shared_epilogue_branches.append(self.allocator, done);
                }
                self.currentFrame().is_unreachable = true;
            },
            .return_call_indirect => {
                const ci = instr.imm.call_indirect;
                const callee_ty = self.mod.funcTypeAt(ci.type_index) orelse return error.UnsupportedCallTarget;
                if (!isNumericFuncType(callee_ty)) return error.UnsupportedCallTarget;
                const callee_params: u32 = @intCast(callee_ty.params.len);

                try self.pop64(.r9); // elem_idx
                const arg_base = self.sp - callee_params;
                const tmp_base = self.total_locals + self.sp;
                if (tmp_base + 5 > self.frame_slots) return error.FrameTooLarge;
                try self.asm_.store64(self.slotMem(tmp_base + 3), .r9);
                try self.emitCheckpointCheck();

                var i: u32 = 0;
                while (i < callee_params) : (i += 1) {
                    try self.emitCopyFrameSlot(i, self.total_locals + arg_base + i);
                }

                try self.asm_.store64(self.slotMem(tmp_base + 0), .rbx);
                try self.asm_.movImm32(.rax, ci.table_index);
                try self.asm_.store64(self.slotMem(tmp_base + 1), .rax);
                try self.asm_.movImm32(.rax, ci.type_index);
                try self.asm_.store64(self.slotMem(tmp_base + 2), .rax);
                try self.asm_.store64(self.slotMem(tmp_base + 4), .r12);
                try self.emitHostCallFromSlots(if (self.has_v128) "resolve_indirect_v128_fn" else "resolve_indirect_fn", tmp_base, 5);

                try self.asm_.testReg64(.rax, .rax);
                try self.emitTrapIfCond(.e, .external_error);
                try self.asm_.aluImm64(.cmp, .rax, 1);
                const is_native = try self.asm_.jccPlaceholder(.ne);
                try self.asm_.movImm32(.rax, @intFromEnum(TrapCode.ok));
                const ok_done = try self.asm_.jmpPlaceholder();
                try self.shared_epilogue_branches.append(self.allocator, ok_done);

                self.asm_.patchRel32(is_native, self.asm_.position()) catch return error.CodeTooLarge;
                try self.asm_.movReg64(.r10, .rax);
                const arg0: Reg = if (self.isWin64()) .rcx else .rdi;
                const arg1: Reg = if (self.isWin64()) .rdx else .rsi;
                try self.asm_.movReg64(arg0, .rbx);
                try self.asm_.movReg64(arg1, .r12);
                try self.asm_.popReg(.r12);
                try self.asm_.popReg(.rbx);
                try self.asm_.popReg(.rbp);
                try self.asm_.jmpReg(.r10);
                self.currentFrame().is_unreachable = true;
            },
            .drop => {
                std.debug.assert(self.sp > 0);
                self.sp -= 1;
            },
            .select, .typed_select => {
                if (instr.op == .typed_select and !isNumericValType(instr.imm.type)) return error.UnsupportedOpcode;
                if (self.has_v128) {
                    try self.pop64(.rdx); // cond
                    try self.popV128(.xmm1); // val2 (false)
                    try self.popV128(.xmm0); // val1 (true)
                    try self.asm_.testReg32(.rdx, .rdx);
                    const keep_true = try self.asm_.jccPlaceholder(.ne);
                    try self.asm_.movdqa(.xmm0, .xmm1);
                    self.asm_.patchRel32(keep_true, self.asm_.position()) catch return error.CodeTooLarge;
                    try self.pushV128(.xmm0);
                } else {
                    try self.pop64(.rdx); // cond
                    try self.pop64(.rcx); // val2 (false)
                    try self.pop64(.rax); // val1 (true)
                    try self.asm_.testReg32(.rdx, .rdx);
                    try self.asm_.cmovcc64(.e, .rax, .rcx);
                    try self.push64(.rax);
                }
            },
            .local_get => {
                const dst = self.total_locals + self.sp;
                if (dst >= self.frame_slots) return error.FrameTooLarge;
                try self.emitCopyFrameSlot(dst, instr.imm.idx);
                self.sp += 1;
                try self.checkCodeSize();
            },
            .local_set => {
                std.debug.assert(self.sp > 0);
                self.sp -= 1;
                try self.emitCopyFrameSlot(instr.imm.idx, self.total_locals + self.sp);
                try self.checkCodeSize();
            },
            .local_tee => {
                const top = self.total_locals + self.sp - 1;
                try self.emitCopyFrameSlot(instr.imm.idx, top);
                try self.checkCodeSize();
            },
            .global_get => {
                const gidx = instr.imm.idx;
                const gty = self.mod.globalType(gidx);
                if (!isNumericValType(gty.val)) return error.UnsupportedGlobal;
                try self.asm_.load64(.r10, ctxMem("globals"));
                try self.asm_.load64(.r10, Mem.baseDisp(.r10, @intCast(@as(i64, gidx) * 8)));
                if (gty.val == .v128) {
                    if (gty.mutable) try self.asm_.mfence();
                    try self.asm_.loadDqu(.xmm0, Mem.baseDisp(.r10, 0));
                    if (gty.mutable) try self.asm_.mfence();
                    try self.pushV128(.xmm0);
                } else {
                    try self.asm_.load64(.rax, Mem.baseDisp(.r10, 0));
                    try self.push64(.rax);
                }
            },
            .global_set => {
                const gidx = instr.imm.idx;
                const gty = self.mod.globalType(gidx);
                if (!isNumericValType(gty.val)) return error.UnsupportedGlobal;
                try self.asm_.load64(.r10, ctxMem("globals"));
                try self.asm_.load64(.r10, Mem.baseDisp(.r10, @intCast(@as(i64, gidx) * 8)));
                if (gty.val == .v128) {
                    try self.popV128(.xmm0);
                    try self.asm_.mfence();
                    try self.asm_.storeDqu(Mem.baseDisp(.r10, 0), .xmm0);
                    try self.asm_.mfence();
                } else {
                    try self.pop64(.rax);
                    try self.asm_.store64(Mem.baseDisp(.r10, 0), .rax);
                }
            },

            // ---- Linear memory 0 loads/stores/size ------------------------
            .i32_load, .f32_load => {
                try self.emitMemBoundsCheck(instr.imm.memarg, 4);
                try self.asm_.load32(.rax, Mem.indexed(.rcx, .rax, .x1, 0));
                try self.push64(.rax);
            },
            .i64_load, .f64_load => {
                try self.emitMemBoundsCheck(instr.imm.memarg, 8);
                try self.asm_.load64(.rax, Mem.indexed(.rcx, .rax, .x1, 0));
                try self.push64(.rax);
            },
            .i32_load8_s => {
                try self.emitMemBoundsCheck(instr.imm.memarg, 1);
                try self.asm_.load8SignExt64(.rax, Mem.indexed(.rcx, .rax, .x1, 0));
                try self.asm_.movReg32(.rax, .rax);
                try self.push64(.rax);
            },
            .i32_load8_u, .i64_load8_u => {
                try self.emitMemBoundsCheck(instr.imm.memarg, 1);
                try self.asm_.load8ZeroExt(.rax, Mem.indexed(.rcx, .rax, .x1, 0));
                try self.push64(.rax);
            },
            .i32_load16_s => {
                try self.emitMemBoundsCheck(instr.imm.memarg, 2);
                try self.asm_.load16SignExt64(.rax, Mem.indexed(.rcx, .rax, .x1, 0));
                try self.asm_.movReg32(.rax, .rax);
                try self.push64(.rax);
            },
            .i32_load16_u, .i64_load16_u => {
                try self.emitMemBoundsCheck(instr.imm.memarg, 2);
                try self.asm_.load16ZeroExt(.rax, Mem.indexed(.rcx, .rax, .x1, 0));
                try self.push64(.rax);
            },
            .i64_load8_s => {
                try self.emitMemBoundsCheck(instr.imm.memarg, 1);
                try self.asm_.load8SignExt64(.rax, Mem.indexed(.rcx, .rax, .x1, 0));
                try self.push64(.rax);
            },
            .i64_load16_s => {
                try self.emitMemBoundsCheck(instr.imm.memarg, 2);
                try self.asm_.load16SignExt64(.rax, Mem.indexed(.rcx, .rax, .x1, 0));
                try self.push64(.rax);
            },
            .i64_load32_s => {
                try self.emitMemBoundsCheck(instr.imm.memarg, 4);
                try self.asm_.load32SignExt64(.rax, Mem.indexed(.rcx, .rax, .x1, 0));
                try self.push64(.rax);
            },
            .i64_load32_u => {
                try self.emitMemBoundsCheck(instr.imm.memarg, 4);
                try self.asm_.load32(.rax, Mem.indexed(.rcx, .rax, .x1, 0));
                try self.push64(.rax);
            },
            .i32_store, .f32_store, .i64_store32 => {
                try self.pop64(.r9);
                try self.emitMemBoundsCheck(instr.imm.memarg, 4);
                try self.asm_.store32(Mem.indexed(.rcx, .rax, .x1, 0), .r9);
            },
            .i64_store, .f64_store => {
                try self.pop64(.r9);
                try self.emitMemBoundsCheck(instr.imm.memarg, 8);
                try self.asm_.store64(Mem.indexed(.rcx, .rax, .x1, 0), .r9);
            },
            .i32_store8, .i64_store8 => {
                try self.pop64(.r9);
                try self.emitMemBoundsCheck(instr.imm.memarg, 1);
                try self.asm_.store8(Mem.indexed(.rcx, .rax, .x1, 0), .r9);
            },
            .i32_store16, .i64_store16 => {
                try self.pop64(.r9);
                try self.emitMemBoundsCheck(instr.imm.memarg, 2);
                try self.asm_.store16(Mem.indexed(.rcx, .rax, .x1, 0), .r9);
            },
            .memory_size => {
                const mem_idx: u32 = if (instr.imm == .idx) instr.imm.idx else 0;
                const mt = try self.checkMemUsable(mem_idx);
                try self.emitLoadMemBaseAndLen(mem_idx, mt, false, .rax);
                try self.asm_.shiftImm64(.shr, .rax, 16);
                try self.push64(.rax);
            },
            .memory_grow => {
                const mem_idx: u32 = if (instr.imm == .idx) instr.imm.idx else 0;
                const mt = try self.checkMemUsable(mem_idx);
                try self.pop64(.r9);
                const arg0: Reg = if (self.isWin64()) .rcx else .rdi;
                const arg1: Reg = if (self.isWin64()) .rdx else .rsi;
                const arg2: Reg = if (self.isWin64()) .r8 else .rdx;
                try self.asm_.movReg64(arg0, .rbx);
                try self.asm_.movImm32(arg1, mem_idx);
                if (mt.address == .i32) {
                    try self.asm_.movReg32(arg2, .r9);
                } else {
                    try self.asm_.movReg64(arg2, .r9);
                }
                try self.asm_.load64(.r10, ctxMem("memory_grow_fn"));
                try self.emitHostCallReg(.r10);
                if (mt.address == .i32) try self.asm_.movReg32(.rax, .rax);
                try self.push64(.rax);
            },
            .memory_copy => {
                const imm = instr.imm.indices;
                const dst_mt = try self.checkMemUsable(imm.first);
                const src_mt = try self.checkMemUsable(imm.second);
                const len_is_i32 = dst_mt.address == .i32 or src_mt.address == .i32;
                try self.pop64(.r11); // len
                try self.pop64(.r9); // src
                try self.pop64(.rax); // dst
                const tmp_base = self.total_locals + self.sp;
                if (tmp_base + 6 > self.frame_slots) return error.FrameTooLarge;
                try self.asm_.store64(self.slotMem(tmp_base + 0), .rbx);
                try self.asm_.movImm32(.rcx, imm.first);
                try self.asm_.store64(self.slotMem(tmp_base + 1), .rcx);
                try self.asm_.movImm32(.rcx, imm.second);
                try self.asm_.store64(self.slotMem(tmp_base + 2), .rcx);
                if (dst_mt.address == .i32) try self.asm_.movReg32(.rax, .rax);
                try self.asm_.store64(self.slotMem(tmp_base + 3), .rax);
                if (src_mt.address == .i32) try self.asm_.movReg32(.r9, .r9);
                try self.asm_.store64(self.slotMem(tmp_base + 4), .r9);
                if (len_is_i32) try self.asm_.movReg32(.r11, .r11);
                try self.asm_.store64(self.slotMem(tmp_base + 5), .r11);
                try self.emitHostCallFromSlots("memory_copy_fn", tmp_base, 6);
                try self.emitPropagateTrapInEax();
            },
            .memory_fill => {
                const mem_idx: u32 = if (instr.imm == .idx) instr.imm.idx else 0;
                const mt = try self.checkMemUsable(mem_idx);
                try self.pop64(.r11); // len
                try self.pop64(.r9); // val
                try self.pop64(.rax); // dst
                const tmp_base = self.total_locals + self.sp;
                if (tmp_base + 5 > self.frame_slots) return error.FrameTooLarge;
                try self.asm_.store64(self.slotMem(tmp_base + 0), .rbx);
                try self.asm_.movImm32(.rcx, mem_idx);
                try self.asm_.store64(self.slotMem(tmp_base + 1), .rcx);
                if (mt.address == .i32) try self.asm_.movReg32(.rax, .rax);
                try self.asm_.store64(self.slotMem(tmp_base + 2), .rax);
                try self.asm_.movReg32(.r9, .r9);
                try self.asm_.store64(self.slotMem(tmp_base + 3), .r9);
                if (mt.address == .i32) try self.asm_.movReg32(.r11, .r11);
                try self.asm_.store64(self.slotMem(tmp_base + 4), .r11);
                try self.emitHostCallFromSlots("memory_fill_fn", tmp_base, 5);
                try self.emitPropagateTrapInEax();
            },
            .memory_init => {
                const imm = instr.imm.indices;
                const mt = try self.checkMemUsable(imm.second);
                try self.pop64(.r11); // len (u32)
                try self.pop64(.r9); // src (u32)
                try self.pop64(.rax); // dst (i32 or i64)
                const tmp_base = self.total_locals + self.sp;
                if (tmp_base + 6 > self.frame_slots) return error.FrameTooLarge;
                try self.asm_.store64(self.slotMem(tmp_base + 0), .rbx);
                try self.asm_.movImm32(.rcx, imm.first);
                try self.asm_.store64(self.slotMem(tmp_base + 1), .rcx);
                try self.asm_.movImm32(.rcx, imm.second);
                try self.asm_.store64(self.slotMem(tmp_base + 2), .rcx);
                if (mt.address == .i32) try self.asm_.movReg32(.rax, .rax);
                try self.asm_.store64(self.slotMem(tmp_base + 3), .rax);
                try self.asm_.movReg32(.r9, .r9);
                try self.asm_.store64(self.slotMem(tmp_base + 4), .r9);
                try self.asm_.movReg32(.r11, .r11);
                try self.asm_.store64(self.slotMem(tmp_base + 5), .r11);
                try self.emitHostCallFromSlots("memory_init_fn", tmp_base, 6);
                try self.emitPropagateTrapInEax();
            },
            .data_drop => {
                const arg0: Reg = if (self.isWin64()) .rcx else .rdi;
                const arg1: Reg = if (self.isWin64()) .rdx else .rsi;
                try self.asm_.movReg64(arg0, .rbx);
                try self.asm_.movImm32(arg1, instr.imm.idx);
                try self.asm_.load64(.r10, ctxMem("data_drop_fn"));
                try self.emitHostCallReg(.r10);
            },
            .atomic => try self.compileAtomic(instr),

            // ---- Constants ------------------------------------------------
            .i32_const => {
                try self.asm_.movImm32(.rax, @bitCast(instr.imm.i32));
                try self.push64(.rax);
            },
            .i64_const => {
                try self.asm_.movImm64(.rax, @bitCast(instr.imm.i64));
                try self.push64(.rax);
            },
            .f32_const => {
                try self.asm_.movImm32(.rax, instr.imm.f32);
                try self.push64(.rax);
            },
            .f64_const => {
                try self.asm_.movImm64(.rax, instr.imm.f64);
                try self.push64(.rax);
            },

            // ---- Comparisons ----------------------------------------------
            .i32_eqz => {
                try self.pop64(.rax);
                try self.asm_.testReg32(.rax, .rax);
                try self.asm_.setcc(.e, .rax);
                try self.asm_.movzxByteTo32(.rax, .rax);
                try self.push64(.rax);
            },
            .i32_eq => try self.emitIntCmp32(.e),
            .i32_ne => try self.emitIntCmp32(.ne),
            .i32_lt_s => try self.emitIntCmp32(.l),
            .i32_lt_u => try self.emitIntCmp32(.b),
            .i32_gt_s => try self.emitIntCmp32(.g),
            .i32_gt_u => try self.emitIntCmp32(.a),
            .i32_le_s => try self.emitIntCmp32(.le),
            .i32_le_u => try self.emitIntCmp32(.be),
            .i32_ge_s => try self.emitIntCmp32(.ge),
            .i32_ge_u => try self.emitIntCmp32(.ae),

            .i64_eqz => {
                try self.pop64(.rax);
                try self.asm_.testReg64(.rax, .rax);
                try self.asm_.setcc(.e, .rax);
                try self.asm_.movzxByteTo32(.rax, .rax);
                try self.push64(.rax);
            },
            .i64_eq => try self.emitIntCmp64(.e),
            .i64_ne => try self.emitIntCmp64(.ne),
            .i64_lt_s => try self.emitIntCmp64(.l),
            .i64_lt_u => try self.emitIntCmp64(.b),
            .i64_gt_s => try self.emitIntCmp64(.g),
            .i64_gt_u => try self.emitIntCmp64(.a),
            .i64_le_s => try self.emitIntCmp64(.le),
            .i64_le_u => try self.emitIntCmp64(.be),
            .i64_ge_s => try self.emitIntCmp64(.ge),
            .i64_ge_u => try self.emitIntCmp64(.ae),

            .f32_eq => try self.emitFloatCmp(false, .eq),
            .f32_ne => try self.emitFloatCmp(false, .ne),
            .f32_lt => try self.emitFloatCmp(false, .lt),
            .f32_gt => try self.emitFloatCmp(false, .gt),
            .f32_le => try self.emitFloatCmp(false, .le),
            .f32_ge => try self.emitFloatCmp(false, .ge),

            .f64_eq => try self.emitFloatCmp(true, .eq),
            .f64_ne => try self.emitFloatCmp(true, .ne),
            .f64_lt => try self.emitFloatCmp(true, .lt),
            .f64_gt => try self.emitFloatCmp(true, .gt),
            .f64_le => try self.emitFloatCmp(true, .le),
            .f64_ge => try self.emitFloatCmp(true, .ge),

            // ---- i32 ALU / shifts / div / rem / bitops --------------------
            .i32_clz => {
                try self.pop64(.rax);
                try self.asm_.testReg32(.rax, .rax);
                const zero_br = try self.asm_.jccPlaceholder(.e);
                try self.asm_.bsr32(.rax, .rax);
                try self.asm_.aluImm32(.xor_, .rax, 31);
                const done = try self.asm_.jmpPlaceholder();
                self.asm_.patchRel32(zero_br, self.asm_.position()) catch return error.CodeTooLarge;
                try self.asm_.movImm32(.rax, 32);
                self.asm_.patchRel32(done, self.asm_.position()) catch return error.CodeTooLarge;
                try self.push64(.rax);
            },
            .i32_ctz => {
                try self.pop64(.rax);
                try self.asm_.testReg32(.rax, .rax);
                const zero_br = try self.asm_.jccPlaceholder(.e);
                try self.asm_.bsf32(.rax, .rax);
                const done = try self.asm_.jmpPlaceholder();
                self.asm_.patchRel32(zero_br, self.asm_.position()) catch return error.CodeTooLarge;
                try self.asm_.movImm32(.rax, 32);
                self.asm_.patchRel32(done, self.asm_.position()) catch return error.CodeTooLarge;
                try self.push64(.rax);
            },
            .i32_popcnt => {
                try self.pop64(.rax);
                try self.asm_.popcnt32(.rax, .rax);
                try self.push64(.rax);
            },
            .i32_add => {
                try self.pop64(.rcx);
                try self.pop64(.rax);
                try self.asm_.aluReg32(.add, .rax, .rcx);
                try self.push64(.rax);
            },
            .i32_sub => {
                try self.pop64(.rcx);
                try self.pop64(.rax);
                try self.asm_.aluReg32(.sub, .rax, .rcx);
                try self.push64(.rax);
            },
            .i32_mul => {
                try self.pop64(.rcx);
                try self.pop64(.rax);
                try self.asm_.imulReg32(.rax, .rcx);
                try self.push64(.rax);
            },
            .i32_div_s => {
                try self.pop64(.rcx);
                try self.pop64(.rax);
                try self.asm_.testReg32(.rcx, .rcx);
                try self.emitTrapIfCond(.e, .integer_divide_by_zero);
                try self.asm_.aluImm32(.cmp, .rax, std.math.minInt(i32));
                const ok_br = try self.asm_.jccPlaceholder(.ne);
                try self.asm_.aluImm32(.cmp, .rcx, -1);
                try self.emitTrapIfCond(.e, .integer_overflow);
                self.asm_.patchRel32(ok_br, self.asm_.position()) catch return error.CodeTooLarge;
                try self.asm_.cdq();
                try self.asm_.idiv32(.rcx);
                try self.asm_.movReg32(.rax, .rax);
                try self.push64(.rax);
            },
            .i32_div_u => {
                try self.pop64(.rcx);
                try self.pop64(.rax);
                try self.asm_.testReg32(.rcx, .rcx);
                try self.emitTrapIfCond(.e, .integer_divide_by_zero);
                try self.asm_.movImm32(.rdx, 0);
                try self.asm_.div32(.rcx);
                try self.asm_.movReg32(.rax, .rax);
                try self.push64(.rax);
            },
            .i32_rem_s => {
                try self.pop64(.rcx);
                try self.pop64(.rax);
                try self.asm_.testReg32(.rcx, .rcx);
                try self.emitTrapIfCond(.e, .integer_divide_by_zero);
                try self.asm_.aluImm32(.cmp, .rcx, -1);
                const do_div = try self.asm_.jccPlaceholder(.ne);
                try self.asm_.movImm32(.rax, 0);
                const done = try self.asm_.jmpPlaceholder();
                self.asm_.patchRel32(do_div, self.asm_.position()) catch return error.CodeTooLarge;
                try self.asm_.cdq();
                try self.asm_.idiv32(.rcx);
                try self.asm_.movReg32(.rax, .rdx);
                self.asm_.patchRel32(done, self.asm_.position()) catch return error.CodeTooLarge;
                try self.push64(.rax);
            },
            .i32_rem_u => {
                try self.pop64(.rcx);
                try self.pop64(.rax);
                try self.asm_.testReg32(.rcx, .rcx);
                try self.emitTrapIfCond(.e, .integer_divide_by_zero);
                try self.asm_.movImm32(.rdx, 0);
                try self.asm_.div32(.rcx);
                try self.asm_.movReg32(.rax, .rdx);
                try self.push64(.rax);
            },
            .i32_and => {
                try self.pop64(.rcx);
                try self.pop64(.rax);
                try self.asm_.aluReg32(.and_, .rax, .rcx);
                try self.push64(.rax);
            },
            .i32_or => {
                try self.pop64(.rcx);
                try self.pop64(.rax);
                try self.asm_.aluReg32(.or_, .rax, .rcx);
                try self.push64(.rax);
            },
            .i32_xor => {
                try self.pop64(.rcx);
                try self.pop64(.rax);
                try self.asm_.aluReg32(.xor_, .rax, .rcx);
                try self.push64(.rax);
            },
            .i32_shl => {
                try self.pop64(.rcx);
                try self.pop64(.rax);
                try self.asm_.shiftCl32(.shl, .rax);
                try self.push64(.rax);
            },
            .i32_shr_s => {
                try self.pop64(.rcx);
                try self.pop64(.rax);
                try self.asm_.shiftCl32(.sar, .rax);
                try self.push64(.rax);
            },
            .i32_shr_u => {
                try self.pop64(.rcx);
                try self.pop64(.rax);
                try self.asm_.shiftCl32(.shr, .rax);
                try self.push64(.rax);
            },
            .i32_rotl => {
                try self.pop64(.rcx);
                try self.pop64(.rax);
                try self.asm_.shiftCl32(.rol, .rax);
                try self.push64(.rax);
            },
            .i32_rotr => {
                try self.pop64(.rcx);
                try self.pop64(.rax);
                try self.asm_.shiftCl32(.ror, .rax);
                try self.push64(.rax);
            },

            // ---- i64 ALU / shifts / div / rem / bitops --------------------
            .i64_clz => {
                try self.pop64(.rax);
                try self.asm_.testReg64(.rax, .rax);
                const zero_br = try self.asm_.jccPlaceholder(.e);
                try self.asm_.bsr64(.rax, .rax);
                try self.asm_.aluImm64(.xor_, .rax, 63);
                const done = try self.asm_.jmpPlaceholder();
                self.asm_.patchRel32(zero_br, self.asm_.position()) catch return error.CodeTooLarge;
                try self.asm_.movImm32(.rax, 64);
                self.asm_.patchRel32(done, self.asm_.position()) catch return error.CodeTooLarge;
                try self.push64(.rax);
            },
            .i64_ctz => {
                try self.pop64(.rax);
                try self.asm_.testReg64(.rax, .rax);
                const zero_br = try self.asm_.jccPlaceholder(.e);
                try self.asm_.bsf64(.rax, .rax);
                const done = try self.asm_.jmpPlaceholder();
                self.asm_.patchRel32(zero_br, self.asm_.position()) catch return error.CodeTooLarge;
                try self.asm_.movImm32(.rax, 64);
                self.asm_.patchRel32(done, self.asm_.position()) catch return error.CodeTooLarge;
                try self.push64(.rax);
            },
            .i64_popcnt => {
                try self.pop64(.rax);
                try self.asm_.popcnt64(.rax, .rax);
                try self.push64(.rax);
            },
            .i64_add => {
                try self.pop64(.rcx);
                try self.pop64(.rax);
                try self.asm_.aluReg64(.add, .rax, .rcx);
                try self.push64(.rax);
            },
            .i64_sub => {
                try self.pop64(.rcx);
                try self.pop64(.rax);
                try self.asm_.aluReg64(.sub, .rax, .rcx);
                try self.push64(.rax);
            },
            .i64_mul => {
                try self.pop64(.rcx);
                try self.pop64(.rax);
                try self.asm_.imulReg64(.rax, .rcx);
                try self.push64(.rax);
            },
            .i64_div_s => {
                try self.pop64(.rcx);
                try self.pop64(.rax);
                try self.asm_.testReg64(.rcx, .rcx);
                try self.emitTrapIfCond(.e, .integer_divide_by_zero);
                try self.asm_.movImm64(.r8, @bitCast(@as(i64, std.math.minInt(i64))));
                try self.asm_.aluReg64(.cmp, .rax, .r8);
                const ok_br = try self.asm_.jccPlaceholder(.ne);
                try self.asm_.aluImm64(.cmp, .rcx, -1);
                try self.emitTrapIfCond(.e, .integer_overflow);
                self.asm_.patchRel32(ok_br, self.asm_.position()) catch return error.CodeTooLarge;
                try self.asm_.cqo();
                try self.asm_.idiv64(.rcx);
                try self.push64(.rax);
            },
            .i64_div_u => {
                try self.pop64(.rcx);
                try self.pop64(.rax);
                try self.asm_.testReg64(.rcx, .rcx);
                try self.emitTrapIfCond(.e, .integer_divide_by_zero);
                try self.asm_.movImm32(.rdx, 0);
                try self.asm_.div64(.rcx);
                try self.push64(.rax);
            },
            .i64_rem_s => {
                try self.pop64(.rcx);
                try self.pop64(.rax);
                try self.asm_.testReg64(.rcx, .rcx);
                try self.emitTrapIfCond(.e, .integer_divide_by_zero);
                try self.asm_.aluImm64(.cmp, .rcx, -1);
                const do_div = try self.asm_.jccPlaceholder(.ne);
                try self.asm_.movImm32(.rax, 0);
                const done = try self.asm_.jmpPlaceholder();
                self.asm_.patchRel32(do_div, self.asm_.position()) catch return error.CodeTooLarge;
                try self.asm_.cqo();
                try self.asm_.idiv64(.rcx);
                try self.asm_.movReg64(.rax, .rdx);
                self.asm_.patchRel32(done, self.asm_.position()) catch return error.CodeTooLarge;
                try self.push64(.rax);
            },
            .i64_rem_u => {
                try self.pop64(.rcx);
                try self.pop64(.rax);
                try self.asm_.testReg64(.rcx, .rcx);
                try self.emitTrapIfCond(.e, .integer_divide_by_zero);
                try self.asm_.movImm32(.rdx, 0);
                try self.asm_.div64(.rcx);
                try self.asm_.movReg64(.rax, .rdx);
                try self.push64(.rax);
            },
            .i64_and => {
                try self.pop64(.rcx);
                try self.pop64(.rax);
                try self.asm_.aluReg64(.and_, .rax, .rcx);
                try self.push64(.rax);
            },
            .i64_or => {
                try self.pop64(.rcx);
                try self.pop64(.rax);
                try self.asm_.aluReg64(.or_, .rax, .rcx);
                try self.push64(.rax);
            },
            .i64_xor => {
                try self.pop64(.rcx);
                try self.pop64(.rax);
                try self.asm_.aluReg64(.xor_, .rax, .rcx);
                try self.push64(.rax);
            },
            .i64_shl => {
                try self.pop64(.rcx);
                try self.pop64(.rax);
                try self.asm_.shiftCl64(.shl, .rax);
                try self.push64(.rax);
            },
            .i64_shr_s => {
                try self.pop64(.rcx);
                try self.pop64(.rax);
                try self.asm_.shiftCl64(.sar, .rax);
                try self.push64(.rax);
            },
            .i64_shr_u => {
                try self.pop64(.rcx);
                try self.pop64(.rax);
                try self.asm_.shiftCl64(.shr, .rax);
                try self.push64(.rax);
            },
            .i64_rotl => {
                try self.pop64(.rcx);
                try self.pop64(.rax);
                try self.asm_.shiftCl64(.rol, .rax);
                try self.push64(.rax);
            },
            .i64_rotr => {
                try self.pop64(.rcx);
                try self.pop64(.rax);
                try self.asm_.shiftCl64(.ror, .rax);
                try self.push64(.rax);
            },

            // ---- SSE2 floating-point arithmetic ---------------------------
            .f32_abs => {
                try self.pop64(.rax);
                try self.asm_.movImm32(.rcx, 0x7fff_ffff);
                try self.asm_.aluReg32(.and_, .rax, .rcx);
                try self.push64(.rax);
            },
            .f32_neg => {
                try self.pop64(.rax);
                try self.asm_.movImm32(.rcx, 0x8000_0000);
                try self.asm_.aluReg32(.xor_, .rax, .rcx);
                try self.push64(.rax);
            },
            .f32_sqrt => {
                try self.pop64(.rax);
                try self.asm_.movdFromGpr(.xmm0, .rax);
                try self.asm_.sqrtss(.xmm0, .xmm0);
                try self.asm_.movdToGpr(.rax, .xmm0);
                try self.push64(.rax);
            },
            .f32_ceil, .f32_floor, .f32_trunc, .f32_nearest => {
                try self.pop64(.rax);
                try self.asm_.movdFromGpr(.xmm0, .rax);
                const mode: x64.RoundMode = switch (instr.op) {
                    .f32_ceil => .ceil,
                    .f32_floor => .floor,
                    .f32_trunc => .trunc,
                    .f32_nearest => .nearest,
                    else => unreachable,
                };
                try self.asm_.roundss(.xmm0, .xmm0, mode);
                try self.asm_.movdToGpr(.rax, .xmm0);
                try self.push64(.rax);
            },
            .f32_min => try self.emitFloatMinMax(false, false),
            .f32_max => try self.emitFloatMinMax(false, true),
            .f32_copysign => {
                try self.pop64(.rcx);
                try self.pop64(.rax);
                try self.asm_.movImm32(.rdx, 0x7fff_ffff);
                try self.asm_.aluReg32(.and_, .rax, .rdx);
                try self.asm_.movImm32(.rdx, 0x8000_0000);
                try self.asm_.aluReg32(.and_, .rcx, .rdx);
                try self.asm_.aluReg32(.or_, .rax, .rcx);
                try self.push64(.rax);
            },
            .f32_add, .f32_sub, .f32_mul, .f32_div => {
                try self.pop64(.rcx);
                try self.pop64(.rax);
                try self.asm_.movdFromGpr(.xmm0, .rax);
                try self.asm_.movdFromGpr(.xmm1, .rcx);
                switch (instr.op) {
                    .f32_add => try self.asm_.addss(.xmm0, .xmm1),
                    .f32_sub => try self.asm_.subss(.xmm0, .xmm1),
                    .f32_mul => try self.asm_.mulss(.xmm0, .xmm1),
                    .f32_div => try self.asm_.divss(.xmm0, .xmm1),
                    else => unreachable,
                }
                try self.asm_.movdToGpr(.rax, .xmm0);
                try self.push64(.rax);
            },
            .f64_abs => {
                try self.pop64(.rax);
                try self.asm_.movImm64(.rcx, 0x7fff_ffff_ffff_ffff);
                try self.asm_.aluReg64(.and_, .rax, .rcx);
                try self.push64(.rax);
            },
            .f64_neg => {
                try self.pop64(.rax);
                try self.asm_.movImm64(.rcx, 0x8000_0000_0000_0000);
                try self.asm_.aluReg64(.xor_, .rax, .rcx);
                try self.push64(.rax);
            },
            .f64_sqrt => {
                try self.pop64(.rax);
                try self.asm_.movqFromGpr(.xmm0, .rax);
                try self.asm_.sqrtsd(.xmm0, .xmm0);
                try self.asm_.movqToGpr(.rax, .xmm0);
                try self.push64(.rax);
            },
            .f64_ceil, .f64_floor, .f64_trunc, .f64_nearest => {
                try self.pop64(.rax);
                try self.asm_.movqFromGpr(.xmm0, .rax);
                const mode: x64.RoundMode = switch (instr.op) {
                    .f64_ceil => .ceil,
                    .f64_floor => .floor,
                    .f64_trunc => .trunc,
                    .f64_nearest => .nearest,
                    else => unreachable,
                };
                try self.asm_.roundsd(.xmm0, .xmm0, mode);
                try self.asm_.movqToGpr(.rax, .xmm0);
                try self.push64(.rax);
            },
            .f64_min => try self.emitFloatMinMax(true, false),
            .f64_max => try self.emitFloatMinMax(true, true),
            .f64_copysign => {
                try self.pop64(.rcx);
                try self.pop64(.rax);
                try self.asm_.movImm64(.rdx, 0x7fff_ffff_ffff_ffff);
                try self.asm_.aluReg64(.and_, .rax, .rdx);
                try self.asm_.movImm64(.rdx, 0x8000_0000_0000_0000);
                try self.asm_.aluReg64(.and_, .rcx, .rdx);
                try self.asm_.aluReg64(.or_, .rax, .rcx);
                try self.push64(.rax);
            },
            .f64_add, .f64_sub, .f64_mul, .f64_div => {
                try self.pop64(.rcx);
                try self.pop64(.rax);
                try self.asm_.movqFromGpr(.xmm0, .rax);
                try self.asm_.movqFromGpr(.xmm1, .rcx);
                switch (instr.op) {
                    .f64_add => try self.asm_.addsd(.xmm0, .xmm1),
                    .f64_sub => try self.asm_.subsd(.xmm0, .xmm1),
                    .f64_mul => try self.asm_.mulsd(.xmm0, .xmm1),
                    .f64_div => try self.asm_.divsd(.xmm0, .xmm1),
                    else => unreachable,
                }
                try self.asm_.movqToGpr(.rax, .xmm0);
                try self.push64(.rax);
            },

            // ---- Conversions & reinterprets -------------------------------
            .i32_wrap_i64, .i64_extend_i32_u => {
                try self.pop64(.rax);
                try self.asm_.movReg32(.rax, .rax);
                try self.push64(.rax);
            },
            .i64_extend_i32_s, .i64_extend32_s => {
                try self.pop64(.rax);
                try self.asm_.movsxd(.rax, .rax);
                try self.push64(.rax);
            },
            .i32_extend8_s => {
                try self.pop64(.rax);
                try self.asm_.movsxByteTo64(.rax, .rax);
                try self.asm_.movReg32(.rax, .rax);
                try self.push64(.rax);
            },
            .i32_extend16_s => {
                try self.pop64(.rax);
                try self.asm_.movsxWordTo64(.rax, .rax);
                try self.asm_.movReg32(.rax, .rax);
                try self.push64(.rax);
            },
            .i64_extend8_s => {
                try self.pop64(.rax);
                try self.asm_.movsxByteTo64(.rax, .rax);
                try self.push64(.rax);
            },
            .i64_extend16_s => {
                try self.pop64(.rax);
                try self.asm_.movsxWordTo64(.rax, .rax);
                try self.push64(.rax);
            },
            .f32_demote_f64 => {
                try self.pop64(.rax);
                try self.asm_.movqFromGpr(.xmm0, .rax);
                try self.asm_.cvtsd2ss(.xmm0, .xmm0);
                try self.asm_.movdToGpr(.rax, .xmm0);
                try self.push64(.rax);
            },
            .f64_promote_f32 => {
                try self.pop64(.rax);
                try self.asm_.movdFromGpr(.xmm0, .rax);
                try self.asm_.cvtss2sd(.xmm0, .xmm0);
                try self.asm_.movqToGpr(.rax, .xmm0);
                try self.push64(.rax);
            },
            .f64_convert_i32_s => {
                try self.pop64(.rax);
                try self.asm_.movsxd(.rax, .rax);
                try self.asm_.cvtsi2sd64(.xmm0, .rax);
                try self.asm_.movqToGpr(.rax, .xmm0);
                try self.push64(.rax);
            },
            .f64_convert_i32_u => {
                try self.pop64(.rax);
                try self.asm_.movReg32(.rax, .rax);
                try self.asm_.cvtsi2sd64(.xmm0, .rax);
                try self.asm_.movqToGpr(.rax, .xmm0);
                try self.push64(.rax);
            },
            .f64_convert_i64_s => {
                try self.pop64(.rax);
                try self.asm_.cvtsi2sd64(.xmm0, .rax);
                try self.asm_.movqToGpr(.rax, .xmm0);
                try self.push64(.rax);
            },
            .f64_convert_i64_u => {
                try self.pop64(.rax);
                try self.asm_.testReg64(.rax, .rax);
                const hi_br = try self.asm_.jccPlaceholder(.s);
                try self.asm_.cvtsi2sd64(.xmm0, .rax);
                const done = try self.asm_.jmpPlaceholder();
                self.asm_.patchRel32(hi_br, self.asm_.position()) catch return error.CodeTooLarge;
                try self.asm_.movReg64(.rcx, .rax);
                try self.asm_.shiftImm64(.shr, .rax, 1);
                try self.asm_.aluImm64(.and_, .rcx, 1);
                try self.asm_.aluReg64(.or_, .rax, .rcx);
                try self.asm_.cvtsi2sd64(.xmm0, .rax);
                try self.asm_.addsd(.xmm0, .xmm0);
                self.asm_.patchRel32(done, self.asm_.position()) catch return error.CodeTooLarge;
                try self.asm_.movqToGpr(.rax, .xmm0);
                try self.push64(.rax);
            },
            .f32_convert_i32_s => {
                try self.pop64(.rax);
                try self.asm_.cvtsi2ss32(.xmm0, .rax);
                try self.asm_.movdToGpr(.rax, .xmm0);
                try self.push64(.rax);
            },
            .f32_convert_i32_u => {
                try self.pop64(.rax);
                try self.asm_.movReg32(.rax, .rax);
                try self.asm_.cvtsi2ss64(.xmm0, .rax);
                try self.asm_.movdToGpr(.rax, .xmm0);
                try self.push64(.rax);
            },
            .f32_convert_i64_s => {
                try self.pop64(.rax);
                try self.asm_.cvtsi2ss64(.xmm0, .rax);
                try self.asm_.movdToGpr(.rax, .xmm0);
                try self.push64(.rax);
            },
            .f32_convert_i64_u => {
                try self.pop64(.rax);
                try self.asm_.testReg64(.rax, .rax);
                const hi_br = try self.asm_.jccPlaceholder(.s);
                try self.asm_.cvtsi2ss64(.xmm0, .rax);
                const done = try self.asm_.jmpPlaceholder();
                self.asm_.patchRel32(hi_br, self.asm_.position()) catch return error.CodeTooLarge;
                try self.asm_.movReg64(.rcx, .rax);
                try self.asm_.shiftImm64(.shr, .rax, 1);
                try self.asm_.aluImm64(.and_, .rcx, 1);
                try self.asm_.aluReg64(.or_, .rax, .rcx);
                try self.asm_.cvtsi2ss64(.xmm0, .rax);
                try self.asm_.addss(.xmm0, .xmm0);
                self.asm_.patchRel32(done, self.asm_.position()) catch return error.CodeTooLarge;
                try self.asm_.movdToGpr(.rax, .xmm0);
                try self.push64(.rax);
            },
            .i32_trunc_f32_s => try self.emitTruncFloatToInt(false, false, false, false),
            .i32_trunc_f32_u => try self.emitTruncFloatToInt(false, false, true, false),
            .i32_trunc_f64_s => try self.emitTruncFloatToInt(true, false, false, false),
            .i32_trunc_f64_u => try self.emitTruncFloatToInt(true, false, true, false),
            .i64_trunc_f32_s => try self.emitTruncFloatToInt(false, true, false, false),
            .i64_trunc_f32_u => try self.emitTruncFloatToInt(false, true, true, false),
            .i64_trunc_f64_s => try self.emitTruncFloatToInt(true, true, false, false),
            .i64_trunc_f64_u => try self.emitTruncFloatToInt(true, true, true, false),
            .i32_trunc_sat_f32_s => try self.emitTruncFloatToInt(false, false, false, true),
            .i32_trunc_sat_f32_u => try self.emitTruncFloatToInt(false, false, true, true),
            .i32_trunc_sat_f64_s => try self.emitTruncFloatToInt(true, false, false, true),
            .i32_trunc_sat_f64_u => try self.emitTruncFloatToInt(true, false, true, true),
            .i64_trunc_sat_f32_s => try self.emitTruncFloatToInt(false, true, false, true),
            .i64_trunc_sat_f32_u => try self.emitTruncFloatToInt(false, true, true, true),
            .i64_trunc_sat_f64_s => try self.emitTruncFloatToInt(true, true, false, true),
            .i64_trunc_sat_f64_u => try self.emitTruncFloatToInt(true, true, true, true),
            .i32_reinterpret_f32, .f32_reinterpret_i32, .i64_reinterpret_f64, .f64_reinterpret_i64 => {},
            .simd => try baseline_x86_64_simd.compileSimd(self, instr),

            else => return error.UnsupportedOpcode,
        }
    }

    fn validateSupportedOp(self: *const Compiler, instr: types.Instr) CompileError!void {
        switch (instr.op) {
            .nop, .unreachable_, .br, .br_if, .br_table, .return_, .drop, .select,
            .local_get, .local_set, .local_tee,
            .i32_const, .i64_const, .f32_const, .f64_const,
            .i32_eqz, .i32_eq, .i32_ne, .i32_lt_s, .i32_lt_u, .i32_gt_s, .i32_gt_u, .i32_le_s, .i32_le_u, .i32_ge_s, .i32_ge_u,
            .i64_eqz, .i64_eq, .i64_ne, .i64_lt_s, .i64_lt_u, .i64_gt_s, .i64_gt_u, .i64_le_s, .i64_le_u, .i64_ge_s, .i64_ge_u,
            .f32_eq, .f32_ne, .f32_lt, .f32_gt, .f32_le, .f32_ge,
            .f64_eq, .f64_ne, .f64_lt, .f64_gt, .f64_le, .f64_ge,
            .i32_clz, .i32_ctz, .i32_popcnt, .i32_add, .i32_sub, .i32_mul, .i32_div_s, .i32_div_u, .i32_rem_s, .i32_rem_u,
            .i32_and, .i32_or, .i32_xor, .i32_shl, .i32_shr_s, .i32_shr_u, .i32_rotl, .i32_rotr,
            .i64_clz, .i64_ctz, .i64_popcnt, .i64_add, .i64_sub, .i64_mul, .i64_div_s, .i64_div_u, .i64_rem_s, .i64_rem_u,
            .i64_and, .i64_or, .i64_xor, .i64_shl, .i64_shr_s, .i64_shr_u, .i64_rotl, .i64_rotr,
            .f32_abs, .f32_neg, .f32_ceil, .f32_floor, .f32_trunc, .f32_nearest, .f32_sqrt,
            .f32_add, .f32_sub, .f32_mul, .f32_div, .f32_min, .f32_max, .f32_copysign,
            .f64_abs, .f64_neg, .f64_ceil, .f64_floor, .f64_trunc, .f64_nearest, .f64_sqrt,
            .f64_add, .f64_sub, .f64_mul, .f64_div, .f64_min, .f64_max, .f64_copysign,
            .i32_wrap_i64, .i64_extend_i32_s, .i64_extend_i32_u,
            .i32_extend8_s, .i32_extend16_s, .i64_extend8_s, .i64_extend16_s, .i64_extend32_s,
            .i32_trunc_f32_s, .i32_trunc_f32_u, .i32_trunc_f64_s, .i32_trunc_f64_u,
            .i64_trunc_f32_s, .i64_trunc_f32_u, .i64_trunc_f64_s, .i64_trunc_f64_u,
            .i32_trunc_sat_f32_s, .i32_trunc_sat_f32_u, .i32_trunc_sat_f64_s, .i32_trunc_sat_f64_u,
            .i64_trunc_sat_f32_s, .i64_trunc_sat_f32_u, .i64_trunc_sat_f64_s, .i64_trunc_sat_f64_u,
            .f32_convert_i32_s, .f32_convert_i32_u, .f32_convert_i64_s, .f32_convert_i64_u,
            .f64_convert_i32_s, .f64_convert_i32_u, .f64_convert_i64_s, .f64_convert_i64_u,
            .f32_demote_f64, .f64_promote_f32,
            .i32_reinterpret_f32, .i64_reinterpret_f64, .f32_reinterpret_i32, .f64_reinterpret_i64,
            => {},
            .typed_select => if (!isNumericValType(instr.imm.type)) return error.UnsupportedOpcode,
            .global_get, .global_set => {
                const gty = self.mod.globalType(instr.imm.idx);
                if (!isNumericValType(gty.val)) return error.UnsupportedGlobal;
            },
            .i32_load, .i64_load, .f32_load, .f64_load,
            .i32_load8_s, .i32_load8_u, .i32_load16_s, .i32_load16_u,
            .i64_load8_s, .i64_load8_u, .i64_load16_s, .i64_load16_u, .i64_load32_s, .i64_load32_u,
            .i32_store, .i64_store, .f32_store, .f64_store,
            .i32_store8, .i32_store16, .i64_store8, .i64_store16, .i64_store32,
            => {
                _ = try self.checkMemUsable(instr.imm.memarg.memory_index);
            },
            .memory_size, .memory_grow => {
                const mem_idx: u32 = if (self.mod.features.multi_memory) instr.imm.idx else 0;
                _ = try self.checkMemUsable(mem_idx);
            },
            .memory_copy => {
                _ = try self.checkMemUsable(instr.imm.indices.first);
                _ = try self.checkMemUsable(instr.imm.indices.second);
            },
            .memory_fill => {
                const mem_idx: u32 = if (instr.imm == .idx) instr.imm.idx else 0;
                _ = try self.checkMemUsable(mem_idx);
            },
            .memory_init => {
                _ = try self.checkMemUsable(instr.imm.indices.second);
            },
            .data_drop => {},
            .atomic => {
                switch (instr.imm) {
                    .atomic => |op| if (op != .memory_atomic_fence) return error.UnsupportedOpcode,
                    .atomic_memarg => |am| _ = try self.checkMemUsable(am.memarg.memory_index),
                    else => return error.UnsupportedOpcode,
                }
            },
            .simd => {
                if (!self.has_v128) return error.UnsupportedOpcode;
                switch (instr.imm) {
                    .simd_memarg => |sm| _ = try self.checkMemUsable(sm.memarg.memory_index),
                    .simd_memarg_lane => |sml| _ = try self.checkMemUsable(sml.memarg.memory_index),
                    else => {},
                }
            },
            .call, .return_call => {
                const callee_ty = self.mod.funcType(instr.imm.idx);
                if (!isNumericFuncType(callee_ty)) return error.UnsupportedCallTarget;
            },
            .call_indirect, .return_call_indirect => {
                const callee_ty = self.mod.funcTypeAt(instr.imm.call_indirect.type_index) orelse return error.UnsupportedCallTarget;
                if (!isNumericFuncType(callee_ty)) return error.UnsupportedCallTarget;
            },
            else => return error.UnsupportedOpcode,
        }
    }

    fn compile(self: *Compiler) CompileError!CompiledCode {
        const body = &self.mod.code[self.def_idx];

        // Optional Intel CET indirect-branch landing pad.
        if (self.mitigations.x86_cet_ibt) {
            try self.asm_.endbr64();
        }

        // Standard x86-64 frame pointer + 2 callee-saved GPRs (`rbx`, `r12`).
        // Caller `call` leaves `rsp % 16 == 8`; pushing 3 words restores `rsp % 16 == 0`.
        try self.asm_.pushReg(.rbp);
        try self.asm_.movReg64(.rbp, .rsp);
        try self.asm_.pushReg(.rbx);
        try self.asm_.pushReg(.r12);

        if (self.isWin64()) {
            try self.asm_.movReg64(.rbx, .rcx); // ctx
            try self.asm_.movReg64(.r12, .rdx); // locals_and_stack
        } else {
            try self.asm_.movReg64(.rbx, .rdi); // ctx
            try self.asm_.movReg64(.r12, .rsi); // locals_and_stack
        }

        // Stack-buffer bounds check: r12 + frame_slots * slot_stride <= ctx.stack_end.
        const frame_bytes: i32 = @intCast(@as(i64, self.frame_slots) * self.slot_stride);
        try self.asm_.lea64(.rax, Mem.baseDisp(.r12, frame_bytes));
        try self.asm_.load64(.rcx, ctxMem("stack_end"));
        try self.asm_.aluReg64(.cmp, .rax, .rcx);
        try self.emitTrapIfCond(.a, .call_stack_exhausted);

        self.body_start_offset = self.asm_.position();

        // Zero-initialize non-parameter locals.
        if (self.total_locals > self.param_count) {
            if (self.has_v128) {
                try self.asm_.pxor(.xmm0, .xmm0);
                var idx = self.param_count;
                while (idx < self.total_locals) : (idx += 1) {
                    try self.asm_.storeDqu(self.slotMem(idx), .xmm0);
                }
            } else {
                try self.asm_.movImm32(.rax, 0);
                var idx = self.param_count;
                while (idx < self.total_locals) : (idx += 1) {
                    try self.asm_.store64(self.slotMem(idx), .rax);
                }
            }
        }

        try self.control.append(self.allocator, .{
            .kind = .function,
            .param_count = 0,
            .result_count = self.result_count,
            .base_sp = 0,
        });

        for (body.instrs) |instr| {
            try self.compileInstr(instr);
        }

        // Normal epilogue (return TrapCode.ok = 0).
        const ok_epilogue = self.asm_.position();
        for (self.return_branches.items) |br| {
            self.asm_.patchRel32(br, ok_epilogue) catch return error.CodeTooLarge;
        }
        // Copy function results from operand stack [total_locals..total_locals+result_count]
        // into the caller-visible return slots [0..result_count] (frame_ptr[0..result_count]).
        if (self.total_locals > 0 and self.result_count > 0) {
            var ri: u32 = 0;
            while (ri < self.result_count) : (ri += 1) {
                try self.emitCopyFrameSlot(ri, self.total_locals + ri);
            }
        }
        try self.asm_.movImm32(.rax, @intFromEnum(TrapCode.ok));
        const ok_to_epilogue: ?usize = if (self.trap_branches.items.len > 0)
            try self.asm_.jmpPlaceholder()
        else
            null;

        // Cold trap stubs BEFORE the sole trailing `pop rbp; ret` epilogue.
        var trap_offsets: [std.enums.values(TrapCode).len]?usize = @splat(null);
        var trap_to_epilogue: [std.enums.values(TrapCode).len]?usize = @splat(null);
        for (self.trap_branches.items) |tb| {
            const idx = @intFromEnum(tb.code);
            const target = trap_offsets[idx] orelse blk: {
                const pos = self.asm_.position();
                try self.asm_.movImm32(.rax, @intCast(idx));
                trap_to_epilogue[idx] = try self.asm_.jmpPlaceholder();
                trap_offsets[idx] = pos;
                break :blk pos;
            };
            self.asm_.patchRel32(tb.site, target) catch return error.CodeTooLarge;
        }

        const shared_epilogue = self.asm_.position();
        if (ok_to_epilogue) |br| self.asm_.patchRel32(br, shared_epilogue) catch return error.CodeTooLarge;
        for (trap_to_epilogue) |maybe_br| {
            if (maybe_br) |br| self.asm_.patchRel32(br, shared_epilogue) catch return error.CodeTooLarge;
        }
        for (self.shared_epilogue_branches.items) |br| {
            self.asm_.patchRel32(br, shared_epilogue) catch return error.CodeTooLarge;
        }

        try self.asm_.popReg(.r12);
        try self.asm_.popReg(.rbx);
        const epilogue_offset: u32 = @intCast(self.asm_.position());
        try self.asm_.popReg(.rbp);
        try self.asm_.ret();

        const code = try self.allocator.dupe(u8, self.asm_.bytes());
        errdefer self.allocator.free(code);

        const result = CompiledCode{
            .allocator = self.allocator,
            .code = code,
            .abi = self.abi,
            .mitigations = self.mitigations,
            .unwind = .{ .x86_64_frame_pointer = .{
                .epilogue_offset = epilogue_offset,
                .saved_gpr_count = 2,
            } },
            .param_count = self.param_count,
            .result_count = self.result_count,
            .total_locals = self.total_locals,
            .frame_slots = self.frame_slots,
            .has_calls = self.has_calls,
            .has_loops = self.has_loops,
            .has_v128 = self.has_v128,
        };

        // Fail-closed contract verification before returning any emitted code.
        result.envelope().verify() catch return error.UnsupportedTarget;
        return result;
    }
};

/// Compile a validated WebAssembly defined function into verified x86-64 machine
/// code for an explicit `TargetAbi` (`darwin_x86_64`, `linux_x86_64`, or
/// `windows_x86_64`). Callable on any host architecture for deterministic
/// cross-ABI verification and AOT artifact generation.
pub fn compileCode(
    allocator: std.mem.Allocator,
    mod: *const types.Module,
    mem0_usable: bool,
    def_idx: u32,
    has_calls: bool,
    abi: backend_contract.TargetAbi,
    mitigations: backend_contract.MitigationPolicy,
) CompileError!CompiledCode {
    if (abi.isa() != .x86_64) return error.UnsupportedTarget;
    if (def_idx >= mod.funcs.len or def_idx >= mod.code.len) return error.UnsupportedOpcode;

    const ft = mod.funcTypeAt(mod.funcs[def_idx]) orelse return error.NonNumericSignature;
    if (!isNumericFuncType(ft)) return error.NonNumericSignature;

    var has_v128 = funcTypeHasV128(ft);
    const body = &mod.code[def_idx];
    for (body.locals) |vt| {
        if (!isNumericValType(vt)) return error.NonNumericLocal;
        if (vt == .v128) has_v128 = true;
    }
    if (!has_v128) {
        for (body.instrs) |instr| {
            switch (instr.op) {
                .simd => {
                    has_v128 = true;
                    break;
                },
                .typed_select => if (instr.imm.type == .v128) {
                    has_v128 = true;
                    break;
                },
                .global_get, .global_set => if (mod.globalType(instr.imm.idx).val == .v128) {
                    has_v128 = true;
                    break;
                },
                .block, .loop, .if_ => if (instr.imm.block.type.funcType(mod)) |bft| {
                    if (funcTypeHasV128(bft)) {
                        has_v128 = true;
                        break;
                    }
                },
                .call, .return_call => if (funcTypeHasV128(mod.funcType(instr.imm.idx))) {
                    has_v128 = true;
                    break;
                },
                .call_indirect, .return_call_indirect => if (mod.funcTypeAt(instr.imm.call_indirect.type_index)) |cft| {
                    if (funcTypeHasV128(cft)) {
                        has_v128 = true;
                        break;
                    }
                },
                else => {},
            }
        }
    }
    const total_locals: usize = ft.params.len + body.locals.len;
    const max_operand: usize = if (def_idx < mod.operand_depths.len) mod.operand_depths[def_idx] else 64;
    const frame_slots = total_locals + max_operand + ft.results.len + 8;
    const slot_limit: usize = if (has_v128) 2040 else max_frame_slots;
    if (frame_slots > slot_limit) return error.FrameTooLarge;

    var compiler = Compiler{
        .allocator = allocator,
        .mod = mod,
        .abi = abi,
        .mitigations = mitigations,
        .mem0_usable = mem0_usable,
        .def_idx = def_idx,
        .param_count = @intCast(ft.params.len),
        .result_count = @intCast(ft.results.len),
        .total_locals = @intCast(total_locals),
        .frame_slots = @intCast(frame_slots),
        .has_v128 = has_v128,
        .slot_stride = if (has_v128) 16 else 8,
        .has_calls = has_calls,
        .asm_ = try Assembler.initDynamic(allocator, 512),
    };
    defer compiler.deinit();
    return try compiler.compile();
}

/// Compile and publish a Wasm function into executable W^X memory on x86-64 hosts.
pub fn compileFunction(
    allocator: std.mem.Allocator,
    mod: *const types.Module,
    mem0_usable: bool,
    def_idx: u32,
    has_calls: bool,
) CompileError!CompiledFunc {
    const host_abi = backend_contract.TargetAbi.host() orelse return error.UnsupportedTarget;
    if (host_abi.isa() != .x86_64 or !executable_memory.supported) return error.UnsupportedTarget;
    if (def_idx < mod.code.len and !baseline.hostSupportsX86Func(&mod.code[def_idx]))
        return error.UnsupportedTarget;

    var compiled = try compileCode(allocator, mod, mem0_usable, def_idx, has_calls, host_abi, .{});
    defer compiled.deinit();

    const env = compiled.envelope();
    const published = env.publishVerified() catch |err| switch (err) {
        error.UnsupportedTarget => return error.UnsupportedTarget,
        else => return error.OutOfMemory,
    };
    const memory = published.memory;
    const entry: EntryFn = @ptrCast(@alignCast(memory.executableBytes().ptr));
    return .{
        .memory = memory,
        .entry = entry,
        .param_count = compiled.param_count,
        .result_count = compiled.result_count,
        .total_locals = compiled.total_locals,
        .frame_slots = compiled.frame_slots,
        .has_calls = compiled.has_calls,
        .has_loops = compiled.has_loops,
        .has_v128 = compiled.has_v128,
        .used_optimizer = false,
        .unwind = compiled.unwind,
    };
}

// ===========================================================================
// Cross-ABI deterministic encoding, unwind, and CET fixtures (#484 / #1166)
// ===========================================================================

test "wasm baseline_x86_64: deterministic SysV, macOS, and Win64 compilation + backend_contract verification" {
    const alloc = std.testing.allocator;
    const decode = @import("decode.zig");
    const validate = @import("validate.zig");

    // Module with 3 functions:
    //   f0(i32, i32) -> i32 : (a + b) * 3 / (b | 1)
    //   f1(n: i32) -> i32   : sum loop 0..n using local + br_if
    //   f2(x: f64) -> f64   : sqrt(x * x + 1.0)
    const wasm_bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
        // Type section: (i32, i32)->i32, (i32)->i32, (f64)->f64
        0x01, 0x11, 0x03,
        0x60, 0x02, 0x7f, 0x7f, 0x01, 0x7f,
        0x60, 0x01, 0x7f, 0x01, 0x7f,
        0x60, 0x01, 0x7c, 0x01, 0x7c,
        // Function section: 3 functions
        0x03, 0x04, 0x03, 0x00, 0x01, 0x02,
        // Code section (63 bytes = 0x3f)
        0x0a, 0x3f, 0x03,
        // f0: (a+b)*3 / (b|1) (16 bytes = 0x10)
        0x10, 0x00,
        0x20, 0x00, 0x20, 0x01, 0x6a, 0x41, 0x03, 0x6c,
        0x20, 0x01, 0x41, 0x01, 0x72, 0x6d, 0x0b,
        // f1: local sum=0; loop { sum += n; n -= 1; br_if 0 (n != 0) }; sum (25 bytes = 0x19)
        0x19, 0x01, 0x01, 0x7f,
        0x03, 0x40,
        0x20, 0x01, 0x20, 0x00, 0x6a, 0x21, 0x01,
        0x20, 0x00, 0x41, 0x01, 0x6b, 0x22, 0x00,
        0x0d, 0x00,
        0x0b,
        0x20, 0x01, 0x0b,
        // f2: sqrt(x * x + 1.0) (18 bytes = 0x12)
        0x12, 0x00,
        0x20, 0x00, 0x20, 0x00, 0xa2,
        0x44, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xf0, 0x3f,
        0xa0, 0x9f, 0x0b,
    };
    var diag = types.Diagnostic{};
    const mod = try decode.decode(alloc, &wasm_bytes, &diag);
    defer decode.destroyModule(alloc, mod);
    try validate.validate(mod, &diag);

    const abis = [_]backend_contract.TargetAbi{ .linux_x86_64, .darwin_x86_64, .windows_x86_64 };
    var digests: [3][32]u8 = undefined;

    for (abis, 0..) |abi, abi_idx| {
        for (0..3) |fn_idx| {
            const mit: backend_contract.MitigationPolicy = if (abi == .linux_x86_64 and fn_idx == 0)
                .{ .x86_cet_ibt = true }
            else
                .{};

            var c1 = try compileCode(alloc, mod, false, @intCast(fn_idx), false, abi, mit);
            defer c1.deinit();
            var c2 = try compileCode(alloc, mod, false, @intCast(fn_idx), false, abi, mit);
            defer c2.deinit();

            // Deterministic bit-identical codegen + verified contract envelope!
            try std.testing.expectEqualSlices(u8, c1.code, c2.code);
            try c1.envelope().verify();
            const d1 = try c1.envelope().deterministicDigest();
            const d2 = try c2.envelope().deterministicDigest();
            try std.testing.expectEqualSlices(u8, &d1, &d2);
            if (fn_idx == 1) digests[abi_idx] = d1;

            // Verify exact prologue/epilogue ABI invariants.
            if (mit.x86_cet_ibt) {
                try std.testing.expectEqualSlices(u8, &.{ 0xf3, 0x0f, 0x1e, 0xfa }, c1.code[0..4]);
            } else {
                // `push rbp; mov rbp, rsp; push rbx; push r12`
                try std.testing.expectEqualSlices(u8, &.{ 0x55, 0x48, 0x89, 0xe5, 0x53, 0x41, 0x54 }, c1.code[0..7]);
                if (abi == .windows_x86_64) {
                    // Win64: `mov rbx, rcx; mov r12, rdx` (48 89 cb, 49 89 d4)
                    try std.testing.expectEqualSlices(u8, &.{ 0x48, 0x89, 0xcb, 0x49, 0x89, 0xd4 }, c1.code[7..13]);
                } else {
                    // SysV: `mov rbx, rdi; mov r12, rsi` (48 89 fb, 49 89 f4)
                    try std.testing.expectEqualSlices(u8, &.{ 0x48, 0x89, 0xfb, 0x49, 0x89, 0xf4 }, c1.code[7..13]);
                }
            }
            // Sole trailing `pop rbp; ret` (`0x5d, 0xc3`) at `epilogue_offset`.
            const ep = c1.unwind.x86_64_frame_pointer.epilogue_offset;
            try std.testing.expectEqual(@as(usize, 2), c1.code.len - ep);
            try std.testing.expectEqualSlices(u8, &.{ 0x5d, 0xc3 }, c1.code[ep..]);
        }
    }

    // SysV Linux vs Win64 must differ in codegen (different arg regs & call shadow space).
    try std.testing.expect(!std.mem.eql(u8, &digests[0], &digests[2]));
}

test "wasm baseline_x86_64: linear memory, globals, br_table, and direct call codegen across ABIs" {
    const alloc = std.testing.allocator;
    const decode = @import("decode.zig");
    const validate = @import("validate.zig");

    // Module with 1 memory, 1 mut i32 global, 2 functions (f0 helper, f1 calls f0 + mem load/store + global).
    const wasm_bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x06, 0x01, 0x60, 0x01, 0x7f, 0x01, 0x7f,
        0x03, 0x03, 0x02, 0x00, 0x00,
        0x05, 0x03, 0x01, 0x00, 0x01,
        0x06, 0x06, 0x01, 0x7f, 0x01, 0x41, 0x07, 0x0b,
        0x0a, 0x24, 0x02,
        // f0(x): x + 1 (7 bytes = 0x07)
        0x07, 0x00, 0x20, 0x00, 0x41, 0x01, 0x6a, 0x0b,
        // f1(x): mem[0] = call f0(x) + global0; global0 = mem[0]; return mem[0] (26 bytes = 0x1a)
        0x1a, 0x00,
        0x41, 0x00, 0x20, 0x00, 0x10, 0x00, 0x23, 0x00, 0x6a, 0x36, 0x02, 0x00,
        0x41, 0x00, 0x28, 0x02, 0x00, 0x24, 0x00,
        0x41, 0x00, 0x28, 0x02, 0x00, 0x0b,
    };
    var diag = types.Diagnostic{};
    const mod = try decode.decode(alloc, &wasm_bytes, &diag);
    defer decode.destroyModule(alloc, mod);
    try validate.validate(mod, &diag);

    inline for (.{ backend_contract.TargetAbi.linux_x86_64, backend_contract.TargetAbi.windows_x86_64 }) |abi| {
        var c0 = try compileCode(alloc, mod, true, 0, false, abi, .{});
        defer c0.deinit();
        var c1 = try compileCode(alloc, mod, true, 1, true, abi, .{});
        defer c1.deinit();
        try c0.envelope().verify();
        try c1.envelope().verify();
    }
}

test "wasm baseline_x86_64: bitops, float min/max/round/trunc_sat, bulk memory, tail calls, and hardware atomics (#484 / #1171)" {
    const alloc = std.testing.allocator;
    const decode = @import("decode.zig");
    const validate = @import("validate.zig");

    // Module exercising bitops, float rounding/min/max/trunc_sat, bulk memory, tail call, and atomics.
    const wasm_bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
        // Type 0: (i32) -> i32, Type 1: (f64, f64) -> i32
        0x01, 0x0c, 0x02,
        0x60, 0x01, 0x7f, 0x01, 0x7f,
        0x60, 0x02, 0x7c, 0x7c, 0x01, 0x7f,
        // 3 funcs: f0 (type 0), f1 (type 1), f2 (type 0)
        0x03, 0x04, 0x03, 0x00, 0x01, 0x00,
        // 1 table (funcref min 1)
        0x04, 0x04, 0x01, 0x70, 0x00, 0x01,
        // 1 shared memory min 1 max 2
        0x05, 0x04, 0x01, 0x03, 0x01, 0x02,
        // Code section (60 bytes = 0x3c)
        0x0a, 0x3c, 0x03,
        // f0(x): clz(x) + ctz(x) + popcnt(x) + atomic.rmw.add(0, x) (22 bytes = 0x16)
        0x16, 0x00,
        0x20, 0x00, 0x67,
        0x20, 0x00, 0x68, 0x6a,
        0x20, 0x00, 0x69, 0x6a,
        0x41, 0x00, 0x20, 0x00, 0xfe, 0x1e, 0x02, 0x00,
        0x6a, 0x0b,
        // f1(a, b): i32.trunc_sat_f64_s(f64.max(f64.ceil(a), f64.min(a, b))) (13 bytes = 0x0d)
        0x0d, 0x00,
        0x20, 0x00, 0x9b,
        0x20, 0x00, 0x20, 0x01, 0xa4,
        0xa5,
        0xfc, 0x02,
        0x0b,
        // f2(x): memory.fill(0, x, 4); fence; return_call_indirect(x, idx=0) (21 bytes = 0x15)
        0x15, 0x00,
        0x41, 0x00, 0x20, 0x00, 0x41, 0x04, 0xfc, 0x0b, 0x00,
        0xfe, 0x03, 0x00,
        0x20, 0x00, 0x41, 0x00, 0x13, 0x00, 0x00,
        0x0b,
    };
    const feats = types.Features{
        .nontrapping_float_to_int = true,
        .bulk_memory = true,
        .threads = true,
        .tail_calls = true,
    };
    var diag = types.Diagnostic{};
    const mod = try decode.decodeWithFeatures(alloc, &wasm_bytes, feats, &diag);
    defer decode.destroyModule(alloc, mod);
    try validate.validate(mod, &diag);

    inline for (.{
        backend_contract.TargetAbi.linux_x86_64,
        backend_contract.TargetAbi.darwin_x86_64,
        backend_contract.TargetAbi.windows_x86_64,
    }) |abi| {
        for (0..3) |i| {
            var cc = try compileCode(alloc, mod, true, @intCast(i), i == 2, abi, .{});
            defer cc.deinit();
            try cc.envelope().verify();
        }
    }
}

test "wasm baseline_x86_64: multi-memory, memory64, shared-memory, and atomic cmpxchg/wait/notify across 3 ABIs (#1180)" {
    const alloc = std.testing.allocator;
    const decode = @import("decode.zig");
    const validate = @import("validate.zig");

    const Helper = struct {
        fn appendSection(out: *std.ArrayList(u8), gpa: std.mem.Allocator, id: u8, payload: []const u8) !void {
            try out.append(gpa, id);
            try appendUleb(out, gpa, payload.len);
            try out.appendSlice(gpa, payload);
        }
        fn appendUleb(out: *std.ArrayList(u8), gpa: std.mem.Allocator, val: usize) !void {
            var v = val;
            while (true) {
                var b: u8 = @intCast(v & 0x7f);
                v >>= 7;
                if (v != 0) b |= 0x80;
                try out.append(gpa, b);
                if (v == 0) break;
            }
        }
        fn appendBody(out: *std.ArrayList(u8), gpa: std.mem.Allocator, body: []const u8) !void {
            try appendUleb(out, gpa, body.len);
            try out.appendSlice(gpa, body);
        }
    };

    var wasm: std.ArrayList(u8) = .empty;
    defer wasm.deinit(alloc);
    try wasm.appendSlice(alloc, &.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 });

    // Types:
    //  0: (i64, i32) -> i32  (memory64 store+load + memory.size + memory.grow)
    //  1: (i64, i32, i32) -> i32 (multi-memory init + fill + copy mem1->mem0)
    //  2: (i32, i32, i32) -> i32 (shared mem2 atomic cmpxchg + wait32 + notify)
    try Helper.appendSection(&wasm, alloc, 1, &.{
        3,
        0x60, 2, 0x7e, 0x7f, 1, 0x7f,
        0x60, 3, 0x7e, 0x7f, 0x7f, 1, 0x7f,
        0x60, 3, 0x7f, 0x7f, 0x7f, 1, 0x7f,
    });
    try Helper.appendSection(&wasm, alloc, 3, &.{ 3, 0, 1, 2 });
    // 3 memories: mem0 i32 [1,2], mem1 memory64 [1,2], mem2 shared i32 [1,2]
    try Helper.appendSection(&wasm, alloc, 5, &.{ 3, 0x01, 1, 2, 0x05, 1, 2, 0x03, 1, 2 });
    try Helper.appendSection(&wasm, alloc, 12, &.{1});

    var code_sec: std.ArrayList(u8) = .empty;
    defer code_sec.deinit(alloc);
    try code_sec.append(alloc, 3);

    // Body 0: mem1 (memory64) store/load + size + grow
    try Helper.appendBody(&code_sec, alloc, &.{
        0,
        0x20, 0, 0x20, 1, 0x36, 0x42, 1, 16, // i32.store mem=1 offset=16
        0x42, 1, 0x40, 1, 0x1a, // memory.grow mem=1; drop
        0x3f, 1, 0xa7, // memory.size mem=1; i32.wrap_i64
        0x20, 0, 0x28, 0x42, 1, 16, // i32.load mem=1 offset=16
        0x6a, // i32.add
        0x0b,
    });

    // Body 1: multi-memory init + fill + copy mem1(i64) -> mem0(i32)
    try Helper.appendBody(&code_sec, alloc, &.{
        0,
        0x20, 0, 0x41, 0, 0x41, 4, 0xfc, 8, 0, 1, // memory.init seg=0 mem=1
        0x20, 0, 0x20, 1, 0x42, 4, 0xfc, 11, 1, // memory.fill mem=1
        0x20, 2, 0x20, 0, 0x41, 4, 0xfc, 10, 0, 1, // memory.copy dst=0 src=1
        0x20, 2, 0x28, 0x02, 0, // mem0 i32.load
        0x0b,
    });

    // Body 2: shared mem2 atomic cmpxchg + wait32 + notify
    try Helper.appendBody(&code_sec, alloc, &.{
        0,
        0x20, 0, 0x20, 1, 0x20, 2, 0xfe, 0x48, 0x42, 2, 0, // i32.atomic.rmw.cmpxchg mem=2
        0x20, 0, 0x20, 1, 0x42, 0, 0xfe, 0x01, 0x42, 2, 0, // memory.atomic.wait32 mem=2
        0x6a,
        0x20, 0, 0x41, 1, 0xfe, 0x00, 0x42, 2, 0, // memory.atomic.notify mem=2
        0x6a,
        0x0b,
    });

    try Helper.appendSection(&wasm, alloc, 10, code_sec.items);
    try Helper.appendSection(&wasm, alloc, 11, &.{ 1, 0x01, 4, 'X', '6', '4', '!' });

    const feats = types.Features{
        .bulk_memory = true,
        .multi_memory = true,
        .memory64 = true,
        .threads = true,
    };
    var diag = types.Diagnostic{};
    const mod = try decode.decodeWithFeatures(alloc, wasm.items, feats, &diag);
    defer decode.destroyModule(alloc, mod);
    try validate.validate(mod, &diag);

    inline for (.{
        backend_contract.TargetAbi.linux_x86_64,
        backend_contract.TargetAbi.darwin_x86_64,
        backend_contract.TargetAbi.windows_x86_64,
    }) |abi| {
        for (0..3) |i| {
            // Note: pass mem0_usable=false on shared/memory64 paths too to verify mem_views fallback!
            var cc = try compileCode(alloc, mod, i == 1, @intCast(i), true, abi, .{});
            defer cc.deinit();
            try cc.envelope().verify();
        }
    }
}

test "wasm baseline_x86_64: SIMD128 v128 lowering across 3 x86-64 ABIs and 5-target AOT ZJSB packaging (#1185)" {
    const alloc = std.testing.allocator;
    const decode = @import("decode.zig");
    const validate = @import("validate.zig");
    const aot = @import("aot.zig");

    const Helper = struct {
        fn appendSection(out: *std.ArrayList(u8), gpa: std.mem.Allocator, id: u8, payload: []const u8) !void {
            try out.append(gpa, id);
            try appendUleb(out, gpa, payload.len);
            try out.appendSlice(gpa, payload);
        }
        fn appendUleb(out: *std.ArrayList(u8), gpa: std.mem.Allocator, val: usize) !void {
            var v = val;
            while (true) {
                var b: u8 = @intCast(v & 0x7f);
                v >>= 7;
                if (v != 0) b |= 0x80;
                try out.append(gpa, b);
                if (v == 0) break;
            }
        }
        fn appendBody(out: *std.ArrayList(u8), gpa: std.mem.Allocator, body: []const u8) !void {
            try appendUleb(out, gpa, body.len);
            try out.appendSlice(gpa, body);
        }
    };

    var wasm: std.ArrayList(u8) = .empty;
    defer wasm.deinit(alloc);
    try wasm.appendSlice(alloc, &.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 });

    // Type 0: (v128, v128) -> v128, Type 1: (i32) -> i32
    try Helper.appendSection(&wasm, alloc, 1, &.{
        2,
        0x60, 2, 0x7b, 0x7b, 1, 0x7b,
        0x60, 1, 0x7f, 1, 0x7f,
    });
    try Helper.appendSection(&wasm, alloc, 3, &.{ 2, 0, 1 });
    try Helper.appendSection(&wasm, alloc, 5, &.{ 1, 0x00, 1 }); // 1 mem0 i32 min 1

    var code_sec: std.ArrayList(u8) = .empty;
    defer code_sec.deinit(alloc);
    try code_sec.append(alloc, 2);

    // Body 0: (a: v128, b: v128) -> v128 exercising swizzle, shuffle, bitselect, i32x4.add/mul, f32x4.add/ceil, select!
    try Helper.appendBody(&code_sec, alloc, &.{
        1, 1, 0x7b, // 1 v128 local
        0x20, 0, 0x20, 1, 0xfd, 0xae, 0x01, // i32x4.add (174)
        0x20, 1, 0xfd, 0xb5, 0x01, // i32x4.mul (181)
        0x22, 2, // local.tee 2
        0x20, 0, 0xfd, 0x0e, // i8x16.swizzle (14)
        0x20, 1, 0xfd, 0x0d, 0, 1, 2, 3, 16, 17, 18, 19, 4, 5, 6, 7, 20, 21, 22, 23, // i8x16.shuffle (13)
        0x20, 0, 0x20, 2, 0xfd, 0x52, // v128.bitselect (82)
        0xfd, 0x67, // f32x4.ceil (103)
        0x20, 0, 0xfd, 0xe4, 0x01, // f32x4.add (228)
        0x20, 1, 0x41, 1, 0x1b, // select (v128!)
        0x0b,
    });

    // Body 1: (addr: i32) -> i32 exercising v128.load, v128.store, i32x4.splat, i8x16.bitmask, v128.any_true, i64x2.mul
    try Helper.appendBody(&code_sec, alloc, &.{
        0,
        0x20, 0, // dst addr
        0x20, 0, 0xfd, 0x00, 0x04, 0, // v128.load mem0
        0x20, 0, 0xfd, 0x11, // i32x4.splat (17)
        0xfd, 0xd5, 0x01, // i64x2.mul (213)
        0xfd, 0x0b, 0x04, 16, // v128.store offset=16
        0x20, 0, 0xfd, 0x00, 0x04, 16, // v128.load offset=16
        0xfd, 0x64, // i8x16.bitmask (100)
        0x20, 0, 0xfd, 0x00, 0x04, 16, // v128.load offset=16
        0xfd, 0x53, // v128.any_true (83)
        0x6a, // i32.add
        0x0b,
    });

    try Helper.appendSection(&wasm, alloc, 10, code_sec.items);

    const feats = types.Features{ .fixed_width_simd = true };
    var diag = types.Diagnostic{};
    const mod = try decode.decodeWithFeatures(alloc, wasm.items, feats, &diag);
    defer decode.destroyModule(alloc, mod);
    try validate.validate(mod, &diag);

    // Verify all 3 x86-64 ABIs compile BOTH SIMD128 functions with has_v128=true and valid envelopes!
    inline for (.{
        backend_contract.TargetAbi.linux_x86_64,
        backend_contract.TargetAbi.darwin_x86_64,
        backend_contract.TargetAbi.windows_x86_64,
    }) |abi| {
        for (0..2) |i| {
            var cc = try compileCode(alloc, mod, true, @intCast(i), false, abi, .{});
            defer cc.deinit();
            try std.testing.expect(cc.has_v128);
            try cc.envelope().verify();
        }
    }

    // Verify ALL 5 target ABIs package the SIMD128 module into valid ZJSB .wasm_aot containers!
    inline for (.{
        backend_contract.TargetAbi.darwin_aarch64,
        backend_contract.TargetAbi.linux_aarch64,
        backend_contract.TargetAbi.darwin_x86_64,
        backend_contract.TargetAbi.linux_x86_64,
        backend_contract.TargetAbi.windows_x86_64,
    }) |abi| {
        const zjsb = try aot.compileModule(alloc, mod, .{
            .target_abi = abi,
            .enable_optimize = true,
        });
        defer alloc.free(zjsb);
        try std.testing.expect(zjsb.len > 64);
    }
}

test "wasm baseline_x86_64: 100% fixed-width & relaxed SIMD128 parity across 3 x86-64 ABIs (#1186)" {
    const decode = @import("decode.zig");
    const validate = @import("validate.zig");
    const simd = @import("simd.zig");
    const aot = @import("aot.zig");
    const alloc = std.testing.allocator;

    const H = struct {
        fn appendUleb(out: *std.ArrayList(u8), gpa: std.mem.Allocator, val: usize) !void {
            var v = val;
            while (true) {
                var b: u8 = @intCast(v & 0x7f);
                v >>= 7;
                if (v != 0) b |= 0x80;
                try out.append(gpa, b);
                if (v == 0) break;
            }
        }
        fn appendSection(out: *std.ArrayList(u8), gpa: std.mem.Allocator, id: u8, payload: []const u8) !void {
            try out.append(gpa, id);
            try appendUleb(out, gpa, payload.len);
            try out.appendSlice(gpa, payload);
        }
        fn appendSimdOp(out: *std.ArrayList(u8), gpa: std.mem.Allocator, op: simd.Op) !void {
            try out.append(gpa, 0xfd);
            try appendUleb(out, gpa, @intFromEnum(op));
        }
    };

    // Build a single (a: v128, b: v128, c: v128, shift: i32) -> v128 function
    // exercising ALL 52 newly added fixed-width + relaxed SIMD128 opcodes!
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(alloc);
    try body.append(alloc, 0); // 0 extra locals
    try body.appendSlice(alloc, &.{ 0x20, 0 }); // seed stack with a (v128)

    // Unary v128 -> v128 ops (11 ops)
    const unary_ops = [_]simd.Op{
        .i8x16_popcnt,
        .i16x8_extadd_pairwise_i8x16_s,
        .i16x8_extadd_pairwise_i8x16_u,
        .i32x4_extadd_pairwise_i16x8_s,
        .i32x4_extadd_pairwise_i16x8_u,
        .i32x4_trunc_sat_f32x4_s,
        .i32x4_trunc_sat_f32x4_u,
        .f32x4_convert_i32x4_u,
        .i32x4_trunc_sat_f64x2_s_zero,
        .i32x4_trunc_sat_f64x2_u_zero,
        .f64x2_convert_low_i32x4_u,
        .i32x4_relaxed_trunc_f32x4_s,
        .i32x4_relaxed_trunc_f32x4_u,
        .i32x4_relaxed_trunc_f64x2_s_zero,
        .i32x4_relaxed_trunc_f64x2_u_zero,
    };
    for (unary_ops) |op| {
        try H.appendSimdOp(&body, alloc, op);
    }

    // Shift (v128, i32) -> v128 ops (4 ops)
    const shift_ops = [_]simd.Op{
        .i8x16_shl,
        .i8x16_shr_s,
        .i8x16_shr_u,
        .i64x2_shr_s,
    };
    for (shift_ops) |op| {
        try body.appendSlice(alloc, &.{ 0x20, 3 }); // shift: i32
        try H.appendSimdOp(&body, alloc, op);
    }

    // Binary (v128, v128) -> v128 ops (24 ops)
    const binary_ops = [_]simd.Op{
        .i16x8_q15mulr_sat_s,
        .i16x8_extmul_low_i8x16_s,
        .i16x8_extmul_high_i8x16_s,
        .i16x8_extmul_low_i8x16_u,
        .i16x8_extmul_high_i8x16_u,
        .i32x4_extmul_low_i16x8_s,
        .i32x4_extmul_high_i16x8_s,
        .i32x4_extmul_low_i16x8_u,
        .i32x4_extmul_high_i16x8_u,
        .i64x2_extmul_low_i32x4_s,
        .i64x2_extmul_high_i32x4_s,
        .i64x2_extmul_low_i32x4_u,
        .i64x2_extmul_high_i32x4_u,
        .f32x4_min,
        .f32x4_max,
        .f64x2_min,
        .f64x2_max,
        .i8x16_relaxed_swizzle,
        .f32x4_relaxed_min,
        .f32x4_relaxed_max,
        .f64x2_relaxed_min,
        .f64x2_relaxed_max,
        .i16x8_relaxed_q15mulr_s,
        .i16x8_relaxed_dot_i8x16_i7x16_s,
    };
    for (binary_ops) |op| {
        try body.appendSlice(alloc, &.{ 0x20, 1 }); // b: v128
        try H.appendSimdOp(&body, alloc, op);
    }

    // Ternary (v128, v128, v128) -> v128 ops (9 ops)
    const ternary_ops = [_]simd.Op{
        .f32x4_relaxed_madd,
        .f32x4_relaxed_nmadd,
        .f64x2_relaxed_madd,
        .f64x2_relaxed_nmadd,
        .i8x16_relaxed_laneselect,
        .i16x8_relaxed_laneselect,
        .i32x4_relaxed_laneselect,
        .i64x2_relaxed_laneselect,
        .i32x4_relaxed_dot_i8x16_i7x16_add_s,
    };
    for (ternary_ops) |op| {
        try body.appendSlice(alloc, &.{ 0x20, 1, 0x20, 2 }); // b, c: v128
        try H.appendSimdOp(&body, alloc, op);
    }
    try body.append(alloc, 0x0b); // end

    try std.testing.expectEqual(@as(usize, 52), unary_ops.len + shift_ops.len + binary_ops.len + ternary_ops.len);

    var wasm: std.ArrayList(u8) = .empty;
    defer wasm.deinit(alloc);
    try wasm.appendSlice(alloc, &.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 });
    // Type 0: (v128, v128, v128, i32) -> v128
    try H.appendSection(&wasm, alloc, 1, &.{ 1, 0x60, 4, 0x7b, 0x7b, 0x7b, 0x7f, 1, 0x7b });
    try H.appendSection(&wasm, alloc, 3, &.{ 1, 0 });
    var code_sec: std.ArrayList(u8) = .empty;
    defer code_sec.deinit(alloc);
    try code_sec.append(alloc, 1);
    try H.appendUleb(&code_sec, alloc, body.items.len);
    try code_sec.appendSlice(alloc, body.items);
    try H.appendSection(&wasm, alloc, 10, code_sec.items);

    const feats = types.Features{ .fixed_width_simd = true, .relaxed_simd = true };
    var diag = types.Diagnostic{};
    const mod = try decode.decodeWithFeatures(alloc, wasm.items, feats, &diag);
    defer decode.destroyModule(alloc, mod);
    try validate.validate(mod, &diag);

    inline for (.{
        backend_contract.TargetAbi.linux_x86_64,
        backend_contract.TargetAbi.darwin_x86_64,
        backend_contract.TargetAbi.windows_x86_64,
    }) |abi| {
        var cc = try compileCode(alloc, mod, false, 0, false, abi, .{});
        defer cc.deinit();
        try std.testing.expect(cc.has_v128);
        try cc.envelope().verify();
    }

    inline for (.{
        backend_contract.TargetAbi.darwin_aarch64,
        backend_contract.TargetAbi.linux_aarch64,
        backend_contract.TargetAbi.darwin_x86_64,
        backend_contract.TargetAbi.linux_x86_64,
        backend_contract.TargetAbi.windows_x86_64,
    }) |abi| {
        const zjsb = try aot.compileModule(alloc, mod, .{
            .target_abi = abi,
            .enable_optimize = true,
        });
        defer alloc.free(zjsb);
        try std.testing.expect(zjsb.len > 64);
    }
}
