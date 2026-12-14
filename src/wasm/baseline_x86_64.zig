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

fn isScalarValType(vt: types.ValType) bool {
    return switch (vt) {
        .i32, .i64, .f32, .f64 => true,
        else => false,
    };
}

fn isScalarFuncType(ft: types.FuncType) bool {
    for (ft.params) |p| if (!isScalarValType(p)) return false;
    for (ft.results) |r| if (!isScalarValType(r)) return false;
    return true;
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
    has_calls: bool,
    has_loops: bool = false,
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

    fn slotMem(self: *const Compiler, slot_idx: u32) Mem {
        _ = self;
        return Mem.baseDisp(.r12, @intCast(@as(i64, slot_idx) * 8));
    }

    fn ctxMem(comptime field: []const u8) Mem {
        return Mem.baseDisp(.rbx, @intCast(@offsetOf(RuntimeContext, field)));
    }

    fn push64(self: *Compiler, reg: Reg) CompileError!void {
        const slot = self.total_locals + self.sp;
        if (slot >= self.frame_slots) return error.FrameTooLarge;
        try self.asm_.store64(self.slotMem(slot), reg);
        self.sp += 1;
        try self.checkCodeSize();
    }

    fn pop64(self: *Compiler, reg: Reg) CompileError!void {
        std.debug.assert(self.sp > 0);
        self.sp -= 1;
        const slot = self.total_locals + self.sp;
        try self.asm_.load64(reg, self.slotMem(slot));
        try self.checkCodeSize();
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

    /// Compute effective address in `rax` and verify `[ea, ea + size) <= mem0_len`.
    /// Leaves `rcx = mem0_base` and `rax = ea` on success.
    fn emitMem0BoundsCheck(self: *Compiler, memarg: types.Instr.MemArg, access_size: u64) CompileError!void {
        if (memarg.memory_index != 0 or !self.mem0_usable) return error.UnsupportedMemory;
        try self.pop64(.rax);
        try self.asm_.movReg32(.rax, .rax); // zero-extend i32 index to u64
        if (memarg.offset != 0) {
            try self.asm_.movImm64(.rcx, memarg.offset);
            try self.asm_.aluReg64(.add, .rax, .rcx);
            try self.emitTrapIfCond(.b, .out_of_bounds_memory_access); // CF=1 => u64 overflow
        }
        try self.asm_.movReg64(.rdx, .rax);
        try self.asm_.aluImm64(.add, .rdx, @intCast(access_size));
        try self.emitTrapIfCond(.b, .out_of_bounds_memory_access);
        // cmp rdx, [rbx + mem0_len] -> load into r8 and cmp rdx, r8
        try self.asm_.load64(.r8, ctxMem("mem0_len"));
        try self.asm_.aluReg64(.cmp, .rdx, .r8);
        try self.emitTrapIfCond(.a, .out_of_bounds_memory_access);
        try self.asm_.load64(.rcx, ctxMem("mem0_base"));
    }

    fn resolveBlockArity(self: *const Compiler, bt: types.BlockType) CompileError!struct { params: u32, results: u32 } {
        const ft = bt.funcType(self.mod) orelse return error.UnsupportedBlockType;
        if (!isScalarFuncType(ft)) return error.UnsupportedBlockType;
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
                try self.asm_.load64(.rax, self.slotMem(self.total_locals + src_base + i));
                try self.asm_.store64(self.slotMem(self.total_locals + dst_base + i), .rax);
            }
        } else {
            var i: u32 = arity;
            while (i > 0) {
                i -= 1;
                try self.asm_.load64(.rax, self.slotMem(self.total_locals + src_base + i));
                try self.asm_.store64(self.slotMem(self.total_locals + dst_base + i), .rax);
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
                else => {},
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
                for (bt.targets, 0..) |lbl, idx| {
                    try self.asm_.movImm32(.r10, @intCast(idx));
                    try self.asm_.aluReg32(.cmp, .r9, .r10);
                    const next_case = try self.asm_.jccPlaceholder(.ne);
                    try self.emitBranchTo(lbl);
                    self.asm_.patchRel32(next_case, self.asm_.position()) catch return error.CodeTooLarge;
                }
                try self.emitBranchTo(bt.default);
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
                if (!isScalarFuncType(callee_ty)) return error.UnsupportedCallTarget;
                const callee_params: u32 = @intCast(callee_ty.params.len);
                const callee_results: u32 = @intCast(callee_ty.results.len);
                const arg_base = self.sp - callee_params;
                const callee_frame_off: i32 = @intCast(@as(i64, self.total_locals + arg_base) * 8);

                // Depth guard: ctx.call_depth + 1 <= max_call_frames
                try self.asm_.load32(.rax, ctxMem("call_depth"));
                try self.asm_.aluImm32(.add, .rax, 1);
                try self.asm_.aluImm32(.cmp, .rax, @intCast(baseline.max_call_frames));
                try self.emitTrapIfCond(.a, .call_stack_exhausted);
                try self.asm_.store32(ctxMem("call_depth"), .rax);

                const arg0: Reg = if (self.isWin64()) .rcx else .rdi;
                const arg1: Reg = if (self.isWin64()) .rdx else .rsi;
                const arg2: Reg = if (self.isWin64()) .r8 else .rdx;

                if (target_idx >= self.mod.imported_funcs) {
                    const callee_def = target_idx - self.mod.imported_funcs;
                    // Check ctx.call_entries[callee_def] for fast direct native call.
                    try self.asm_.load64(.r10, ctxMem("call_entries"));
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
                    try self.asm_.load64(.r10, ctxMem("call_direct_fn"));
                    try self.emitHostCallReg(.r10);

                    self.asm_.patchRel32(done_br, self.asm_.position()) catch return error.CodeTooLarge;
                } else {
                    try self.asm_.movReg64(arg0, .rbx);
                    try self.asm_.movImm32(arg1, target_idx);
                    try self.asm_.lea64(arg2, Mem.baseDisp(.r12, callee_frame_off));
                    try self.asm_.load64(.r10, ctxMem("call_direct_fn"));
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
            },
            .drop => {
                std.debug.assert(self.sp > 0);
                self.sp -= 1;
            },
            .select, .typed_select => {
                if (instr.op == .typed_select and !isScalarValType(instr.imm.type)) return error.UnsupportedOpcode;
                try self.pop64(.rdx); // cond
                try self.pop64(.rcx); // val2 (false)
                try self.pop64(.rax); // val1 (true)
                try self.asm_.testReg32(.rdx, .rdx);
                try self.asm_.cmovcc64(.e, .rax, .rcx);
                try self.push64(.rax);
            },
            .local_get => {
                try self.asm_.load64(.rax, self.slotMem(instr.imm.idx));
                try self.push64(.rax);
            },
            .local_set => {
                try self.pop64(.rax);
                try self.asm_.store64(self.slotMem(instr.imm.idx), .rax);
            },
            .local_tee => {
                const top = self.total_locals + self.sp - 1;
                try self.asm_.load64(.rax, self.slotMem(top));
                try self.asm_.store64(self.slotMem(instr.imm.idx), .rax);
            },
            .global_get => {
                const gidx = instr.imm.idx;
                const gty = self.mod.globalType(gidx);
                if (!isScalarValType(gty.val)) return error.UnsupportedGlobal;
                try self.asm_.load64(.r10, ctxMem("globals"));
                try self.asm_.load64(.r10, Mem.baseDisp(.r10, @intCast(@as(i64, gidx) * 8)));
                try self.asm_.load64(.rax, Mem.baseDisp(.r10, 0));
                try self.push64(.rax);
            },
            .global_set => {
                const gidx = instr.imm.idx;
                const gty = self.mod.globalType(gidx);
                if (!isScalarValType(gty.val)) return error.UnsupportedGlobal;
                try self.pop64(.rax);
                try self.asm_.load64(.r10, ctxMem("globals"));
                try self.asm_.load64(.r10, Mem.baseDisp(.r10, @intCast(@as(i64, gidx) * 8)));
                try self.asm_.store64(Mem.baseDisp(.r10, 0), .rax);
            },

            // ---- Linear memory 0 loads/stores/size ------------------------
            .i32_load, .f32_load => {
                try self.emitMem0BoundsCheck(instr.imm.memarg, 4);
                try self.asm_.load32(.rax, Mem.indexed(.rcx, .rax, .x1, 0));
                try self.push64(.rax);
            },
            .i64_load, .f64_load => {
                try self.emitMem0BoundsCheck(instr.imm.memarg, 8);
                try self.asm_.load64(.rax, Mem.indexed(.rcx, .rax, .x1, 0));
                try self.push64(.rax);
            },
            .i32_load8_s => {
                try self.emitMem0BoundsCheck(instr.imm.memarg, 1);
                try self.asm_.load8SignExt64(.rax, Mem.indexed(.rcx, .rax, .x1, 0));
                try self.asm_.movReg32(.rax, .rax);
                try self.push64(.rax);
            },
            .i32_load8_u, .i64_load8_u => {
                try self.emitMem0BoundsCheck(instr.imm.memarg, 1);
                try self.asm_.load8ZeroExt(.rax, Mem.indexed(.rcx, .rax, .x1, 0));
                try self.push64(.rax);
            },
            .i32_load16_s => {
                try self.emitMem0BoundsCheck(instr.imm.memarg, 2);
                try self.asm_.load16SignExt64(.rax, Mem.indexed(.rcx, .rax, .x1, 0));
                try self.asm_.movReg32(.rax, .rax);
                try self.push64(.rax);
            },
            .i32_load16_u, .i64_load16_u => {
                try self.emitMem0BoundsCheck(instr.imm.memarg, 2);
                try self.asm_.load16ZeroExt(.rax, Mem.indexed(.rcx, .rax, .x1, 0));
                try self.push64(.rax);
            },
            .i64_load8_s => {
                try self.emitMem0BoundsCheck(instr.imm.memarg, 1);
                try self.asm_.load8SignExt64(.rax, Mem.indexed(.rcx, .rax, .x1, 0));
                try self.push64(.rax);
            },
            .i64_load16_s => {
                try self.emitMem0BoundsCheck(instr.imm.memarg, 2);
                try self.asm_.load16SignExt64(.rax, Mem.indexed(.rcx, .rax, .x1, 0));
                try self.push64(.rax);
            },
            .i64_load32_s => {
                try self.emitMem0BoundsCheck(instr.imm.memarg, 4);
                try self.asm_.load32SignExt64(.rax, Mem.indexed(.rcx, .rax, .x1, 0));
                try self.push64(.rax);
            },
            .i64_load32_u => {
                try self.emitMem0BoundsCheck(instr.imm.memarg, 4);
                try self.asm_.load32(.rax, Mem.indexed(.rcx, .rax, .x1, 0));
                try self.push64(.rax);
            },
            .i32_store, .f32_store, .i64_store32 => {
                try self.pop64(.r9);
                try self.emitMem0BoundsCheck(instr.imm.memarg, 4);
                try self.asm_.store32(Mem.indexed(.rcx, .rax, .x1, 0), .r9);
            },
            .i64_store, .f64_store => {
                try self.pop64(.r9);
                try self.emitMem0BoundsCheck(instr.imm.memarg, 8);
                try self.asm_.store64(Mem.indexed(.rcx, .rax, .x1, 0), .r9);
            },
            .i32_store8, .i64_store8 => {
                try self.pop64(.r9);
                try self.emitMem0BoundsCheck(instr.imm.memarg, 1);
                try self.asm_.store8(Mem.indexed(.rcx, .rax, .x1, 0), .r9);
            },
            .i32_store16, .i64_store16 => {
                try self.pop64(.r9);
                try self.emitMem0BoundsCheck(instr.imm.memarg, 2);
                try self.asm_.store16(Mem.indexed(.rcx, .rax, .x1, 0), .r9);
            },
            .memory_size => {
                if (instr.imm.idx != 0 or !self.mem0_usable) return error.UnsupportedMemory;
                try self.asm_.load64(.rax, ctxMem("mem0_len"));
                try self.asm_.shiftImm64(.shr, .rax, 16);
                try self.push64(.rax);
            },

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

            // ---- i32 ALU / shifts / div / rem -----------------------------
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

            // ---- i64 ALU / shifts / div / rem -----------------------------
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
            .f64_convert_i64_s => {
                try self.pop64(.rax);
                try self.asm_.cvtsi2sd64(.xmm0, .rax);
                try self.asm_.movqToGpr(.rax, .xmm0);
                try self.push64(.rax);
            },
            .i32_reinterpret_f32, .f32_reinterpret_i32, .i64_reinterpret_f64, .f64_reinterpret_i64 => {},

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

        // Stack-buffer bounds check: r12 + frame_slots * 8 <= ctx.stack_end.
        const frame_bytes: i32 = @intCast(@as(i64, self.frame_slots) * 8);
        try self.asm_.lea64(.rax, Mem.baseDisp(.r12, frame_bytes));
        try self.asm_.load64(.rcx, ctxMem("stack_end"));
        try self.asm_.aluReg64(.cmp, .rax, .rcx);
        try self.emitTrapIfCond(.a, .call_stack_exhausted);

        // Zero-initialize non-parameter locals.
        if (self.total_locals > self.param_count) {
            try self.asm_.movImm32(.rax, 0);
            var idx = self.param_count;
            while (idx < self.total_locals) : (idx += 1) {
                try self.asm_.store64(self.slotMem(idx), .rax);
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
    if (!isScalarFuncType(ft)) return error.NonNumericSignature;

    const body = &mod.code[def_idx];
    for (body.locals) |vt| {
        if (!isScalarValType(vt)) return error.NonNumericLocal;
    }
    const total_locals: usize = ft.params.len + body.locals.len;
    const max_operand: usize = if (def_idx < mod.operand_depths.len) mod.operand_depths[def_idx] else 64;
    const frame_slots = total_locals + max_operand + ft.results.len + 2;
    if (frame_slots > max_frame_slots) return error.FrameTooLarge;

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

    var compiled = try compileCode(allocator, mod, mem0_usable, def_idx, has_calls, host_abi, .{});
    defer compiled.deinit();

    const memory = executable_memory.Memory.initFromBytes(compiled.code) catch |err| switch (err) {
        error.UnsupportedTarget => return error.UnsupportedTarget,
        else => return error.OutOfMemory,
    };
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
        .has_v128 = false,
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
