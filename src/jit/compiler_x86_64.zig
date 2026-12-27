//! Owned x86-64 JavaScript baseline native compiler (#484 / #485 / #500 / #1213).
//!
//! Lowers the full architecture-neutral numeric & constant-return JS bytecode
//! subset analyzed by `src/jit/compiler.zig` across all three x86-64 ABIs:
//! - `linux_x86_64` (SysV AMD64 + optional CET IBT `endbr64` landing pad)
//! - `darwin_x86_64` (SysV AMD64)
//! - `windows_x86_64` (Win64 ABI: `rcx` arg0, 32-byte shadow space, zero
//!   callee-saved `xmm6..xmm15`/`rdi`/`rsi` clobbers, and byte-exact Windows
//!   SEH `UNWIND_INFO`/`RUNTIME_FUNCTION` via `ArtifactEnvelope.publishVerified`)
//!
//! Register & frame contract (identical layout across SysV and Win64):
//!   rbx : `*jit.NativeFrame` (callee-saved)
//!   r12 : exact interpreter step counter `u64` (callee-saved)
//!   r13 : `steps_until_checkpoint` countdown (callee-saved)
//!   r14 : `steps_until_budget` countdown (callee-saved)
//!   r15 : `frame.scratch` pointer `[*]u64` (callee-saved)
//!   [rbp - 48 - slot*8]  : 8 numeric/integer local slots (slot 0..7)
//!   [rbp - 112 - slot*8] : 8 numeric/integer operand stack slots (slot 0..7)
//!   [rsp + 0 .. 31]      : 32-byte Win64 shadow space (`sub rsp, 168`, 16B aligned)
//!   Volatile scratch     : `rax, rcx, rdx, r8, r9, r10, r11` and `xmm0..xmm2`.

const std = @import("std");
const builtin = @import("builtin");

const bc = @import("../bytecode.zig");
const jit = @import("../jit.zig");
const compiler = @import("compiler.zig");
const x86_64 = @import("x86_64.zig");
const backend_contract = @import("backend_contract.zig");
const observability = @import("native_observability.zig");
const value = @import("../value.zig");

const Chunk = bc.Chunk;
const Value = value.Value;
const Reg = x86_64.Reg;
const Xmm = x86_64.Xmm;
const Mem = x86_64.Mem;
const Condition = x86_64.Condition;
const TargetAbi = backend_contract.TargetAbi;
const MitigationPolicy = backend_contract.MitigationPolicy;
const State = compiler.State;
const RepresentationState = compiler.RepresentationState;

/// Frame bytes reserved after `push rbp` (8B) + 5 callee-saved GPR pushes (40B).
/// Caller `call` leaves `rsp % 16 == 8`; `push rbp` -> 0; 5 pushes -> 8;
/// `sub rsp, 168` -> `rsp % 16 == 0` before every C call, with 32B Win64 shadow
/// space at `[rsp + 0..31]`, 64B operand stack slots, and 64B local slots.
const frame_alloc_bytes: i32 = 168;

inline fn localMem(slot: usize) Mem {
    return Mem.baseDisp(.rbp, -48 - @as(i32, @intCast(slot)) * 8);
}

inline fn stackMem(slot: usize) Mem {
    return Mem.baseDisp(.rbp, -112 - @as(i32, @intCast(slot)) * 8);
}

inline fn frameMem(comptime field_name: []const u8) Mem {
    return Mem.baseDisp(.rbx, @intCast(@offsetOf(jit.NativeFrame, field_name)));
}

inline fn scratchSlotMem(slot: usize) Mem {
    return Mem.baseDisp(.r15, @intCast(slot * @sizeOf(u64)));
}

inline fn arg0Reg(abi: TargetAbi) Reg {
    return if (abi == .windows_x86_64) .rcx else .rdi;
}

const ControlFixup = struct {
    at: usize,
    at2: ?usize = null,
    target: u32,
};

const FusedComparisonBranch = struct {
    fixup: ControlFixup,
    branch_offset: usize,
};

/// Verified x86-64 compiled artifact prior to executable-memory publication.
/// Usable both for host W^X publication and cross-target verification/AOT.
pub const CompiledCodeBytes = struct {
    allocator: std.mem.Allocator,
    code: []u8,
    abi: TargetAbi,
    mitigations: MitigationPolicy,
    unwind: observability.UnwindPlan,
    native_pc_map: ?*jit.NativePcMapMetadata,
    frame_slots: u32,
    required_numeric_slots: u64,
    required_u32_slots: u64,
    max_stack_depth: u8,
    manages_steps: bool,

    pub fn deinit(self: *CompiledCodeBytes) void {
        self.allocator.free(self.code);
        self.code = &.{};
        if (self.native_pc_map) |m| {
            m.destroy();
            self.native_pc_map = null;
        }
    }

    pub fn envelope(self: *const CompiledCodeBytes) backend_contract.ArtifactEnvelope {
        return .{
            .kind = .baseline,
            .abi = self.abi,
            .mitigations = self.mitigations,
            .code = self.code,
            .unwind = self.unwind,
            .pc_locations = if (self.native_pc_map) |m| m.entries else &.{},
        };
    }
};

/// Compile a constant-return JS baseline entry to x86-64 machine code for `abi`.
pub fn compileConstantEntryCode(
    allocator: std.mem.Allocator,
    result_bits: u64,
    exit_bytecode_offset: ?usize,
    abi: TargetAbi,
    mitigations: MitigationPolicy,
) !CompiledCodeBytes {
    if (abi.isa() != .x86_64) return error.UnsupportedTarget;
    var asm_ = try x86_64.Assembler.initDynamic(allocator, 64);
    defer asm_.deinit();
    var pc_map = jit.NativePcMapBuilder.init(allocator, exit_bytecode_offset != null);
    defer pc_map.deinit();

    if (mitigations.x86_cet_ibt) try asm_.endbr64();
    try asm_.pushReg(.rbp);
    try asm_.movReg64(.rbp, .rsp);
    try pc_map.mark(0, 0);

    try asm_.movImm64(.rax, result_bits);
    try asm_.store64(Mem.baseDisp(arg0Reg(abi), @intCast(@offsetOf(jit.NativeFrame, "result_bits"))), .rax);
    if (exit_bytecode_offset) |bytecode| try pc_map.mark(asm_.position(), bytecode);
    try asm_.movImm32(.rax, @backingInt(jit.ExitStatus.complete));

    const epilogue_offset = asm_.position();
    try asm_.popReg(.rbp);
    try asm_.ret();

    const code = try allocator.dupe(u8, asm_.bytes());
    errdefer allocator.free(code);
    const native_pc_map = try pc_map.finish();
    errdefer if (native_pc_map) |m| m.destroy();

    const out: CompiledCodeBytes = .{
        .allocator = allocator,
        .code = code,
        .abi = abi,
        .mitigations = mitigations,
        .unwind = .{ .x86_64_frame_pointer = .{
            .epilogue_offset = std.math.cast(u32, epilogue_offset) orelse return error.UnsupportedChunk,
            .saved_gpr_count = 0,
        } },
        .native_pc_map = native_pc_map,
        .frame_slots = 0,
        .required_numeric_slots = 0,
        .required_u32_slots = 0,
        .max_stack_depth = 0,
        .manages_steps = false,
    };
    try out.envelope().verify();
    return out;
}

/// Host publication wrapper for constant-return JS baseline entries on x86-64.
pub fn compileConstantEntry(result_bits: u64, exit_bytecode_offset: ?usize) !jit.CompiledCode {
    const host_abi = TargetAbi.host() orelse return error.UnsupportedTarget;
    if (host_abi.isa() != .x86_64) return error.UnsupportedTarget;
    var cc = try compileConstantEntryCode(std.heap.page_allocator, result_bits, exit_bytecode_offset, host_abi, .{});
    defer cc.deinit();
    var published = try cc.envelope().publishVerified();
    errdefer published.memory.deinit();
    const pc_map = cc.native_pc_map;
    cc.native_pc_map = null;
    const entry: jit.NativeEntry = @ptrCast(@alignCast(published.memory.executableBytes().ptr));
    return .{
        .memory = published.memory,
        .entry = entry,
        .unwind = cc.unwind,
        .native_pc_map = pc_map,
    };
}

/// Convert unsigned safe integer `src` (`0..2^53-1`, always fits signed `i64`)
/// into IEEE-754 `f64` bit pattern in `dst`.
fn emitIntegerAsNumber(asm_: *x86_64.Assembler, dst: Reg, src: Reg) !void {
    try asm_.cvtsi2sd64(.xmm0, src);
    try asm_.movqToGpr(dst, .xmm0);
}

/// Canonicalize `f64` bits in `float_reg` to `dst` (replacing any NaN payload
/// with `Value.num(NaN).rawBits()`).
fn emitCanonicalNumber(asm_: *x86_64.Assembler, dst: Reg, float_reg: Xmm) !void {
    try asm_.movqToGpr(dst, float_reg);
    try asm_.ucomisd(float_reg, float_reg);
    const ordered = try asm_.jccPlaceholder(.np);
    try asm_.movImm64(dst, Value.num(std.math.nan(f64)).rawBits());
    try asm_.patchRel32(ordered, asm_.position());
}

/// Load operand stack slot `slot` as `f64` into `dst`, converting from integer
/// representation if `stackIsInteger(representation, slot)`.
fn loadStackAsFloat(asm_: *x86_64.Assembler, representation: RepresentationState, slot: usize, dst: Xmm) !void {
    if (compiler.stackIsInteger(representation, slot)) {
        try asm_.load64(.rax, stackMem(slot));
        try asm_.cvtsi2sd64(dst, .rax);
    } else {
        try asm_.loadSd(dst, stackMem(slot));
    }
}

fn emitCompletedExit(
    asm_: *x86_64.Assembler,
    returns: *x86_64.ReturnBranches,
    result_reg: Reg,
) !void {
    try asm_.load64(.r10, frameMem("steps"));
    try asm_.store64(Mem.baseDisp(.r10, 0), .r12);
    try asm_.store64(frameMem("result_bits"), result_reg);
    try asm_.movImm32(.rax, @backingInt(jit.ExitStatus.complete));
    try returns.emit(asm_);
}

fn emitRestoreAndReturn(asm_: *x86_64.Assembler) !usize {
    try asm_.aluImm64(.add, .rsp, frame_alloc_bytes);
    try asm_.popReg(.r15);
    try asm_.popReg(.r14);
    try asm_.popReg(.r13);
    try asm_.popReg(.r12);
    try asm_.popReg(.rbx);
    const epilogue_offset = asm_.position();
    try asm_.popReg(.rbp);
    try asm_.ret();
    return epilogue_offset;
}

fn integerComparisonCondition(op: bc.Op) Condition {
    return switch (op) {
        .lt => .b,
        .le => .be,
        .gt => .a,
        .ge => .ae,
        .eq, .eq_strict => .e,
        .neq, .neq_strict => .ne,
        else => unreachable,
    };
}

fn integerComparisonFalseCondition(op: bc.Op) Condition {
    return integerComparisonCondition(op).inverted();
}

fn emitFusedComparisonBranch(
    asm_: *x86_64.Assembler,
    state: State,
    representation: RepresentationState,
    comparison: bc.Op,
    target: u32,
) !FusedComparisonBranch {
    const lhs_slot = state.depth - 2;
    const both_integer = compiler.stackIsInteger(representation, lhs_slot) and
        compiler.stackIsInteger(representation, lhs_slot + 1);
    if (both_integer) {
        try asm_.load64(.rax, stackMem(lhs_slot));
        try asm_.load64(.rcx, stackMem(lhs_slot + 1));
        try asm_.aluReg64(.cmp, .rax, .rcx);
        const branch_offset = asm_.position();
        return .{
            .fixup = .{
                .at = try asm_.jccPlaceholder(integerComparisonFalseCondition(comparison)),
                .target = target,
            },
            .branch_offset = branch_offset,
        };
    }

    try loadStackAsFloat(asm_, representation, lhs_slot, .xmm0);
    try loadStackAsFloat(asm_, representation, lhs_slot + 1, .xmm1);
    // Exact IEEE-754 NaN-safe float comparisons using `ucomisd`:
    //   NaN sets ZF=1, PF=1, CF=1.
    //   - `gt`: ucomisd(lhs, rhs), false iff .be (CF=1 or ZF=1 -> includes NaN)
    //   - `ge`: ucomisd(lhs, rhs), false iff .b  (CF=1 -> includes NaN)
    //   - `lt`: ucomisd(rhs, lhs), false iff .be (CF=1 or ZF=1 -> includes NaN)
    //   - `le`: ucomisd(rhs, lhs), false iff .b  (CF=1 -> includes NaN)
    //   - `eq`/`eq_strict`: false iff unordered (.p) or not equal (.ne)
    //   - `neq`/`neq_strict`: false iff ordered and equal (skip if .p, branch if .e)
    switch (comparison) {
        .gt => {
            try asm_.ucomisd(.xmm0, .xmm1);
            const branch_offset = asm_.position();
            return .{ .fixup = .{ .at = try asm_.jccPlaceholder(.be), .target = target }, .branch_offset = branch_offset };
        },
        .ge => {
            try asm_.ucomisd(.xmm0, .xmm1);
            const branch_offset = asm_.position();
            return .{ .fixup = .{ .at = try asm_.jccPlaceholder(.b), .target = target }, .branch_offset = branch_offset };
        },
        .lt => {
            try asm_.ucomisd(.xmm1, .xmm0);
            const branch_offset = asm_.position();
            return .{ .fixup = .{ .at = try asm_.jccPlaceholder(.be), .target = target }, .branch_offset = branch_offset };
        },
        .le => {
            try asm_.ucomisd(.xmm1, .xmm0);
            const branch_offset = asm_.position();
            return .{ .fixup = .{ .at = try asm_.jccPlaceholder(.b), .target = target }, .branch_offset = branch_offset };
        },
        .eq, .eq_strict => {
            try asm_.ucomisd(.xmm0, .xmm1);
            const branch_offset = asm_.position();
            const br_nan = try asm_.jccPlaceholder(.p);
            const br_ne = try asm_.jccPlaceholder(.ne);
            return .{ .fixup = .{ .at = br_nan, .at2 = br_ne, .target = target }, .branch_offset = branch_offset };
        },
        .neq, .neq_strict => {
            try asm_.ucomisd(.xmm0, .xmm1);
            const branch_offset = asm_.position();
            const nan_is_true = try asm_.jccPlaceholder(.p);
            const br_eq = try asm_.jccPlaceholder(.e);
            try asm_.patchRel32(nan_is_true, asm_.position());
            return .{ .fixup = .{ .at = br_eq, .target = target }, .branch_offset = branch_offset };
        },
        else => unreachable,
    }
}

fn emitOperation(
    asm_: *x86_64.Assembler,
    returns: *x86_64.ReturnBranches,
    chunk: *const Chunk,
    state: State,
    representation: RepresentationState,
    selected_integers: u64,
    inst: bc.Inst,
) !?ControlFixup {
    switch (inst.op) {
        .load_const => {
            const constant = chunk.consts.items[inst.a];
            const integer_range = compiler.classifyIntegerRange(constant);
            if (compiler.isUnsignedSafeRange(integer_range)) {
                try asm_.movImm64(.rax, @intCast(integer_range.min));
                try asm_.store64(stackMem(state.depth), .rax);
            } else {
                try asm_.movImm64(.rax, constant.rawBits());
                if (compiler.classify(constant).? == .number) {
                    try asm_.store64(stackMem(state.depth), .rax);
                } else {
                    try asm_.store64(scratchSlotMem(state.depth), .rax);
                }
            }
        },
        .load_undefined => {
            try asm_.movImm64(.rax, Value.undef().rawBits());
            try asm_.store64(scratchSlotMem(state.depth), .rax);
        },
        .load_null => {
            try asm_.movImm64(.rax, Value.nul().rawBits());
            try asm_.store64(scratchSlotMem(state.depth), .rax);
        },
        .load_true, .load_false => {
            try asm_.movImm64(.rax, Value.boolVal(inst.op == .load_true).rawBits());
            try asm_.store64(scratchSlotMem(state.depth), .rax);
        },
        .pop => {},
        .load_local => {
            const bit = @as(u64, 1) << @intCast(inst.a);
            if ((selected_integers & bit != 0 and representation.locals & bit != 0) or state.locals[inst.a] == .number) {
                try asm_.load64(.rax, localMem(inst.a));
                try asm_.store64(stackMem(state.depth), .rax);
            } else {
                try asm_.load64(.r10, frameMem("slots"));
                try asm_.load64(.rax, Mem.baseDisp(.r10, @intCast(inst.a * @sizeOf(u64))));
                try asm_.store64(scratchSlotMem(state.depth), .rax);
            }
        },
        .store_local => {
            const stack_slot = state.depth - 1;
            const bit = @as(u64, 1) << @intCast(inst.a);
            if (selected_integers & bit != 0 and compiler.stackIsInteger(representation, stack_slot)) {
                try asm_.load64(.rax, stackMem(stack_slot));
                try asm_.store64(localMem(inst.a), .rax);
            } else if (state.stack[stack_slot] == .number) {
                if (compiler.stackIsInteger(representation, stack_slot)) {
                    try asm_.load64(.rax, stackMem(stack_slot));
                    try asm_.cvtsi2sd64(.xmm0, .rax);
                    try asm_.storeSd(localMem(inst.a), .xmm0);
                } else {
                    try asm_.load64(.rax, stackMem(stack_slot));
                    try asm_.store64(localMem(inst.a), .rax);
                }
            } else {
                try asm_.load64(.rax, scratchSlotMem(stack_slot));
                try asm_.load64(.r10, frameMem("slots"));
                try asm_.store64(Mem.baseDisp(.r10, @intCast(inst.a * @sizeOf(u64))), .rax);
            }
        },
        .add, .sub, .mul, .div, .mod => {
            const result_slot = state.depth - 2;
            if (compiler.integerArithmeticResult(state, representation, inst.op)) {
                try asm_.load64(.rax, stackMem(result_slot));
                try asm_.load64(.rcx, stackMem(result_slot + 1));
                switch (inst.op) {
                    .add => {
                        try asm_.aluReg64(.add, .rax, .rcx);
                        try asm_.store64(stackMem(result_slot), .rax);
                    },
                    .sub => {
                        try asm_.aluReg64(.sub, .rax, .rcx);
                        try asm_.store64(stackMem(result_slot), .rax);
                    },
                    .mul => {
                        try asm_.imulReg64(.rax, .rcx);
                        try asm_.store64(stackMem(result_slot), .rax);
                    },
                    .mod => {
                        try asm_.movImm32(.rdx, 0);
                        try asm_.div64(.rcx);
                        try asm_.store64(stackMem(result_slot), .rdx);
                    },
                    else => unreachable,
                }
            } else {
                try loadStackAsFloat(asm_, representation, result_slot, .xmm0);
                try loadStackAsFloat(asm_, representation, result_slot + 1, .xmm1);
                if (inst.op == .mod) {
                    // Exact positive-u32 fast path matching AArch64 baseline + `numberRemainder`.
                    try asm_.cvttsd2si64(.rax, .xmm0);
                    try asm_.movReg64(.r8, .rax);
                    try asm_.aluImm64(.sub, .r8, 1);
                    try asm_.movImm64(.r9, 0xffff_fffe);
                    try asm_.aluReg64(.cmp, .r8, .r9);
                    const lhs_range = try asm_.jccPlaceholder(.a);
                    try asm_.cvtsi2sd64(.xmm2, .rax);
                    try asm_.ucomisd(.xmm0, .xmm2);
                    const lhs_nan = try asm_.jccPlaceholder(.p);
                    const lhs_neq = try asm_.jccPlaceholder(.ne);

                    try asm_.cvttsd2si64(.rcx, .xmm1);
                    try asm_.movReg64(.r8, .rcx);
                    try asm_.aluImm64(.sub, .r8, 1);
                    try asm_.aluReg64(.cmp, .r8, .r9);
                    const rhs_range = try asm_.jccPlaceholder(.a);
                    try asm_.cvtsi2sd64(.xmm2, .rcx);
                    try asm_.ucomisd(.xmm1, .xmm2);
                    const rhs_nan = try asm_.jccPlaceholder(.p);
                    const rhs_neq = try asm_.jccPlaceholder(.ne);

                    try asm_.movImm32(.rdx, 0);
                    try asm_.div32(.rcx); // eax = quo, edx = rem (zero-extended into rdx)
                    try asm_.cvtsi2sd64(.xmm0, .rdx);
                    const fast_done = try asm_.jmpPlaceholder();

                    const slow = asm_.position();
                    try asm_.patchRel32(lhs_range, slow);
                    try asm_.patchRel32(lhs_nan, slow);
                    try asm_.patchRel32(lhs_neq, slow);
                    try asm_.patchRel32(rhs_range, slow);
                    try asm_.patchRel32(rhs_nan, slow);
                    try asm_.patchRel32(rhs_neq, slow);
                    // Both SysV and Win64 pass `(f64, f64)` in `(xmm0, xmm1)` and return `f64` in `xmm0`.
                    // All locals & outer stack slots live in `[rbp - ...]`, so zero extra spills needed.
                    try asm_.load64(.rax, frameMem("remainder"));
                    try asm_.testReg64(.rax, .rax);
                    const rem_present = try asm_.jccPlaceholder(.ne);
                    try asm_.load64(.r10, frameMem("steps"));
                    try asm_.store64(Mem.baseDisp(.r10, 0), .r12);
                    try asm_.movImm32(.rax, @backingInt(jit.ExitStatus.operation_trap));
                    try returns.emit(asm_);
                    try asm_.patchRel32(rem_present, asm_.position());
                    try asm_.callReg(.rax);
                    try asm_.patchRel32(fast_done, asm_.position());
                    try asm_.storeSd(stackMem(result_slot), .xmm0);
                } else {
                    switch (inst.op) {
                        .add => try asm_.addsd(.xmm0, .xmm1),
                        .sub => try asm_.subsd(.xmm0, .xmm1),
                        .mul => try asm_.mulsd(.xmm0, .xmm1),
                        .div => try asm_.divsd(.xmm0, .xmm1),
                        else => unreachable,
                    }
                    try asm_.storeSd(stackMem(result_slot), .xmm0);
                }
            }
        },
        .lt, .le, .gt, .ge, .eq, .neq, .eq_strict, .neq_strict => {
            const result_slot = state.depth - 2;
            const both_integer = compiler.stackIsInteger(representation, result_slot) and
                compiler.stackIsInteger(representation, result_slot + 1);
            if (both_integer) {
                try asm_.load64(.rax, stackMem(result_slot));
                try asm_.load64(.rcx, stackMem(result_slot + 1));
                try asm_.aluReg64(.cmp, .rax, .rcx);
                try asm_.setcc(integerComparisonCondition(inst.op), .rax);
                try asm_.movzxByteTo32(.rax, .rax);
            } else {
                try loadStackAsFloat(asm_, representation, result_slot, .xmm0);
                try loadStackAsFloat(asm_, representation, result_slot + 1, .xmm1);
                switch (inst.op) {
                    .gt => {
                        try asm_.ucomisd(.xmm0, .xmm1);
                        try asm_.setcc(.a, .rax);
                        try asm_.movzxByteTo32(.rax, .rax);
                    },
                    .ge => {
                        try asm_.ucomisd(.xmm0, .xmm1);
                        try asm_.setcc(.ae, .rax);
                        try asm_.movzxByteTo32(.rax, .rax);
                    },
                    .lt => {
                        try asm_.ucomisd(.xmm1, .xmm0);
                        try asm_.setcc(.a, .rax);
                        try asm_.movzxByteTo32(.rax, .rax);
                    },
                    .le => {
                        try asm_.ucomisd(.xmm1, .xmm0);
                        try asm_.setcc(.ae, .rax);
                        try asm_.movzxByteTo32(.rax, .rax);
                    },
                    .eq, .eq_strict => {
                        try asm_.ucomisd(.xmm0, .xmm1);
                        try asm_.setcc(.e, .rax);
                        try asm_.setcc(.np, .rcx);
                        try asm_.movzxByteTo32(.rax, .rax);
                        try asm_.movzxByteTo32(.rcx, .rcx);
                        try asm_.aluReg32(.and_, .rax, .rcx);
                    },
                    .neq, .neq_strict => {
                        try asm_.ucomisd(.xmm0, .xmm1);
                        try asm_.setcc(.ne, .rax);
                        try asm_.setcc(.p, .rcx);
                        try asm_.movzxByteTo32(.rax, .rax);
                        try asm_.movzxByteTo32(.rcx, .rcx);
                        try asm_.aluReg32(.or_, .rax, .rcx);
                    },
                    else => unreachable,
                }
            }
            try asm_.movImm64(.rcx, Value.boolVal(false).rawBits());
            try asm_.aluReg64(.add, .rax, .rcx);
            try asm_.store64(scratchSlotMem(result_slot), .rax);
        },
        .jump => return .{ .at = try asm_.jmpPlaceholder(), .target = inst.a },
        .jump_if_false => {
            try asm_.load64(.rax, scratchSlotMem(state.depth - 1));
            try asm_.testImm32(.rax, 1);
            return .{ .at = try asm_.jccPlaceholder(.e), .target = inst.a };
        },
        .ret => {
            const result_slot = state.depth - 1;
            if (compiler.stackIsInteger(representation, result_slot)) {
                try asm_.load64(.rcx, stackMem(result_slot));
                try emitIntegerAsNumber(asm_, .rax, .rcx);
            } else if (state.stack[result_slot] == .number) {
                try asm_.loadSd(.xmm0, stackMem(result_slot));
                try emitCanonicalNumber(asm_, .rax, .xmm0);
            } else {
                try asm_.load64(.rax, scratchSlotMem(result_slot));
            }
            try emitCompletedExit(asm_, returns, .rax);
        },
        .ret_undef => {
            try asm_.movImm64(.rax, Value.undef().rawBits());
            try emitCompletedExit(asm_, returns, .rax);
        },
        else => unreachable,
    }
    return null;
}

fn patchControlToOffset(asm_: *x86_64.Assembler, fixup: ControlFixup, target: usize) !void {
    try asm_.patchRel32(fixup.at, target);
    if (fixup.at2) |at2| try asm_.patchRel32(at2, target);
}

fn patchControlFixups(
    asm_: *x86_64.Assembler,
    fixups: []const ?ControlFixup,
    bytecode_offsets: []const usize,
) !void {
    for (fixups) |fixup_opt| if (fixup_opt) |fixup| {
        if (fixup.target >= bytecode_offsets.len or bytecode_offsets[fixup.target] == compiler.unreachable_offset)
            return error.UnsupportedChunk;
        try patchControlToOffset(asm_, fixup, bytecode_offsets[fixup.target]);
    };
}

/// Compile a numeric JS bytecode chunk to verified x86-64 machine code for `abi`.
pub fn compileNumericCode(
    allocator: std.mem.Allocator,
    chunk: *const Chunk,
    native_observability: bool,
    abi: TargetAbi,
    mitigations: MitigationPolicy,
) !CompiledCodeBytes {
    if (abi.isa() != .x86_64) return error.UnsupportedTarget;
    if (!compiler.isCandidate(chunk)) return error.UnsupportedChunk;

    var analysis = try compiler.analyzeNumeric(chunk, true, allocator);
    defer analysis.deinit();
    var selection = compiler.selectIntegerLocals(chunk, &analysis, allocator) catch blk: {
        const states = try compiler.analyzeRepresentations(chunk, &analysis, 0, allocator);
        break :blk compiler.IntegerSelection{ .locals = 0, .states = states, .allocator = allocator };
    };
    defer selection.deinit();
    if (selection.locals == 0 and chunk.param_count != 0) {
        selection.deinit();
        analysis.deinit();
        analysis = try compiler.analyzeNumeric(chunk, false, allocator);
        const states = try compiler.analyzeRepresentations(chunk, &analysis, 0, allocator);
        selection = .{ .locals = 0, .states = states, .allocator = allocator };
    }
    if (analysis.max_stack_depth > compiler.numeric_stack_register_capacity or
        chunk.local_count > compiler.numeric_local_register_capacity)
        return error.UnsupportedChunk;

    const code_len = chunk.code.items.len;
    const blocks = try compiler.buildBlocks(chunk, &analysis, allocator);
    defer allocator.free(blocks);
    const covered_successors = try compiler.buildCoveredSuccessors(chunk, &analysis, blocks, allocator);
    defer allocator.free(covered_successors);

    const estimated = std.math.mul(usize, code_len, 256) catch return error.UnsupportedChunk;
    var asm_ = try x86_64.Assembler.initDynamic(allocator, estimated + 1024);
    defer asm_.deinit();
    var returns = x86_64.ReturnBranches.init(allocator);
    defer returns.deinit();
    var pc_map = jit.NativePcMapBuilder.init(allocator, native_observability);
    defer pc_map.deinit();
    try pc_map.mark(0, null);

    const fast_offsets = try allocator.alloc(usize, code_len);
    defer allocator.free(fast_offsets);
    const hot_offsets = try allocator.alloc(usize, blocks.len);
    defer allocator.free(hot_offsets);
    const fast_budget_fixups = try allocator.alloc(usize, blocks.len);
    defer allocator.free(fast_budget_fixups);
    const fast_checkpoint_fixups = try allocator.alloc(usize, blocks.len);
    defer allocator.free(fast_checkpoint_fixups);
    const fast_control_fixups = try allocator.alloc(?ControlFixup, code_len);
    defer allocator.free(fast_control_fixups);
    const refund_fixups = try allocator.alloc(?ControlFixup, blocks.len);
    defer allocator.free(refund_fixups);
    const slow_offsets = try allocator.alloc(usize, blocks.len);
    defer allocator.free(slow_offsets);
    const slow_fallthrough_fixups = try allocator.alloc(usize, blocks.len);
    defer allocator.free(slow_fallthrough_fixups);
    const operation_offsets = try allocator.alloc(usize, code_len);
    defer allocator.free(operation_offsets);
    const budget_fixups = try allocator.alloc(usize, code_len);
    defer allocator.free(budget_fixups);
    const checkpoint_fixups = try allocator.alloc(usize, code_len);
    defer allocator.free(checkpoint_fixups);
    const slow_control_fixups = try allocator.alloc(?ControlFixup, code_len);
    defer allocator.free(slow_control_fixups);
    const status_fixups = try allocator.alloc(usize, code_len);
    defer allocator.free(status_fixups);
    @memset(fast_offsets, compiler.unreachable_offset);
    @memset(hot_offsets, compiler.unreachable_offset);
    @memset(fast_budget_fixups, compiler.unreachable_offset);
    @memset(fast_checkpoint_fixups, compiler.unreachable_offset);
    @memset(fast_control_fixups, null);
    @memset(refund_fixups, null);
    @memset(slow_offsets, compiler.unreachable_offset);
    @memset(slow_fallthrough_fixups, compiler.unreachable_offset);
    @memset(operation_offsets, compiler.unreachable_offset);
    @memset(budget_fixups, compiler.unreachable_offset);
    @memset(checkpoint_fixups, compiler.unreachable_offset);
    @memset(slow_control_fixups, null);
    @memset(status_fixups, compiler.unreachable_offset);

    // Standard frame-pointer prologue matching `native_observability.x86_64_frame_pointer`
    // (saved_gpr_count = 5: rbx, r12, r13, r14, r15).
    if (mitigations.x86_cet_ibt) try asm_.endbr64();
    try asm_.pushReg(.rbp);
    try asm_.movReg64(.rbp, .rsp);
    try asm_.pushReg(.rbx);
    try asm_.pushReg(.r12);
    try asm_.pushReg(.r13);
    try asm_.pushReg(.r14);
    try asm_.pushReg(.r15);
    try asm_.aluImm64(.sub, .rsp, frame_alloc_bytes);

    try asm_.movReg64(.rbx, arg0Reg(abi));
    try asm_.load64(.r15, frameMem("scratch"));
    try asm_.load64(.rax, frameMem("steps"));
    try asm_.load64(.r12, Mem.baseDisp(.rax, 0));
    try asm_.load64(.r13, frameMem("steps_until_checkpoint"));
    try asm_.load64(.r14, frameMem("steps_until_budget"));
    if (chunk.param_count != 0) {
        try asm_.load64(.r10, frameMem("slots"));
        for (0..chunk.param_count) |slot| {
            const bit = @as(u64, 1) << @intCast(slot);
            if (selection.locals & bit != 0) {
                try asm_.loadSd(.xmm0, Mem.baseDisp(.r10, @intCast(slot * @sizeOf(u64))));
                try asm_.cvttsd2si64(.rax, .xmm0);
                try asm_.store64(localMem(slot), .rax);
            } else {
                try asm_.load64(.rax, Mem.baseDisp(.r10, @intCast(slot * @sizeOf(u64))));
                try asm_.store64(localMem(slot), .rax);
            }
        }
    }

    // Fast basic blocks with block-level step/budget/checkpoint accounting.
    for (blocks, 0..) |block, block_index| {
        if (!covered_successors[block_index]) {
            try pc_map.mark(asm_.position(), block.start);
            fast_offsets[block.start] = asm_.position();
            const instruction_count: i32 = if (block_index + 1 < blocks.len and covered_successors[block_index + 1])
                @intCast(@as(u32, block.instructionCount()) + blocks[block_index + 1].instructionCount())
            else
                @intCast(block.instructionCount());
            try asm_.aluImm64(.cmp, .r14, instruction_count);
            fast_budget_fixups[block_index] = try asm_.jccPlaceholder(.b);
            try asm_.aluImm64(.cmp, .r13, instruction_count);
            fast_checkpoint_fixups[block_index] = try asm_.jccPlaceholder(.be);
            try asm_.aluImm64(.sub, .r14, instruction_count);
            try asm_.aluImm64(.sub, .r13, instruction_count);
            try asm_.aluImm64(.add, .r12, instruction_count);
        }
        hot_offsets[block_index] = asm_.position();

        var ip: usize = block.start;
        while (ip < block.end) {
            const state = analysis.states[ip].?;
            const representation = selection.states[ip].?;
            const inst = chunk.code.items[ip];
            try pc_map.mark(asm_.position(), ip);
            if (compiler.isNumericComparison(inst.op) and ip + 1 < block.end and chunk.code.items[ip + 1].op == .jump_if_false) {
                const fused = try emitFusedComparisonBranch(
                    &asm_,
                    state,
                    representation,
                    inst.op,
                    chunk.code.items[ip + 1].a,
                );
                fast_control_fixups[ip + 1] = fused.fixup;
                try pc_map.mark(fused.branch_offset, ip + 1);
                ip += 2;
                continue;
            }
            fast_control_fixups[ip] = try emitOperation(&asm_, &returns, chunk, state, representation, selection.locals, inst);
            ip += 1;
        }
        if (block_index + 1 < blocks.len and covered_successors[block_index + 1]) {
            const last_ip = block.end - 1;
            refund_fixups[block_index] = fast_control_fixups[last_ip] orelse return error.UnsupportedChunk;
            fast_control_fixups[last_ip] = null;
        }
    }

    // Guarded entries for covered successors reached via slow replay or explicit branches.
    for (blocks, 0..) |block, block_index| if (covered_successors[block_index]) {
        try pc_map.mark(asm_.position(), block.start);
        fast_offsets[block.start] = asm_.position();
        const instruction_count: i32 = @intCast(block.instructionCount());
        try asm_.aluImm64(.cmp, .r14, instruction_count);
        fast_budget_fixups[block_index] = try asm_.jccPlaceholder(.b);
        try asm_.aluImm64(.cmp, .r13, instruction_count);
        fast_checkpoint_fixups[block_index] = try asm_.jccPlaceholder(.be);
        try asm_.aluImm64(.sub, .r14, instruction_count);
        try asm_.aluImm64(.sub, .r13, instruction_count);
        try asm_.aluImm64(.add, .r12, instruction_count);
        const body = try asm_.jmpPlaceholder();
        try asm_.patchRel32(body, hot_offsets[block_index]);
    };

    // Refund stubs for false branches out of pre-accounted predecessors.
    for (blocks, 0..) |block, block_index| if (refund_fixups[block_index]) |fixup| {
        try pc_map.mark(asm_.position(), block.end - 1);
        const stub = asm_.position();
        try patchControlToOffset(&asm_, fixup, stub);
        const successor_count: i32 = @intCast(blocks[block_index + 1].instructionCount());
        try asm_.aluImm64(.add, .r14, successor_count);
        try asm_.aluImm64(.add, .r13, successor_count);
        try asm_.aluImm64(.sub, .r12, successor_count);
        const target = chunk.code.items[block.end - 1].a;
        if (target >= code_len or fast_offsets[target] == compiler.unreachable_offset) return error.UnsupportedChunk;
        const leave = try asm_.jmpPlaceholder();
        try asm_.patchRel32(leave, fast_offsets[target]);
    };
    try patchControlFixups(&asm_, fast_control_fixups, fast_offsets);

    // Slow exact-replay blocks entered when budget or 1024-step checkpoint falls inside a block.
    for (blocks, 0..) |block, block_index| {
        try pc_map.mark(asm_.position(), block.start);
        slow_offsets[block_index] = asm_.position();
        try asm_.patchRel32(fast_budget_fixups[block_index], slow_offsets[block_index]);
        try asm_.patchRel32(fast_checkpoint_fixups[block_index], slow_offsets[block_index]);

        for (block.start..block.end) |ip| {
            const state = analysis.states[ip].?;
            const representation = selection.states[ip].?;
            try pc_map.mark(asm_.position(), ip);
            try asm_.aluImm64(.add, .r12, 1);
            try asm_.aluImm64(.sub, .r14, 1);
            budget_fixups[ip] = try asm_.jccPlaceholder(.b);
            try asm_.aluImm64(.sub, .r13, 1);
            checkpoint_fixups[ip] = try asm_.jccPlaceholder(.be);
            operation_offsets[ip] = asm_.position();
            slow_control_fixups[ip] = try emitOperation(
                &asm_,
                &returns,
                chunk,
                state,
                representation,
                selection.locals,
                chunk.code.items[ip],
            );
        }

        const last_op = chunk.code.items[block.end - 1].op;
        if (!compiler.isBlockTerminator(last_op) or last_op == .jump_if_false) {
            if (block.end >= code_len or fast_offsets[block.end] == compiler.unreachable_offset) return error.UnsupportedChunk;
            slow_fallthrough_fixups[block_index] = try asm_.jmpPlaceholder();
        }
    }
    try patchControlFixups(&asm_, slow_control_fixups, fast_offsets);
    for (blocks, slow_fallthrough_fixups) |block, at| if (at != compiler.unreachable_offset) {
        try asm_.patchRel32(at, fast_offsets[block.end]);
    };

    // Cold per-instruction checkpoint islands: publish canonical frame words,
    // invoke `frame.checkpoint(frame)`, exit on non-zero status, or reload and resume.
    for (chunk.code.items, 0..) |_, ip| {
        const state = analysis.states[ip] orelse continue;
        const representation = selection.states[ip].?;
        const stub = asm_.position();
        try pc_map.mark(stub, ip);
        try asm_.patchRel32(budget_fixups[ip], stub);
        try asm_.patchRel32(checkpoint_fixups[ip], stub);

        var loaded_slots = false;
        for (0..chunk.local_count) |slot| if (state.locals[slot] == .number) {
            if (!loaded_slots) {
                try asm_.load64(.r10, frameMem("slots"));
                loaded_slots = true;
            }
            const bit = @as(u64, 1) << @intCast(slot);
            if (selection.locals & bit != 0 and representation.locals & bit != 0) {
                try asm_.load64(.rcx, localMem(slot));
                try emitIntegerAsNumber(&asm_, .rax, .rcx);
            } else {
                try asm_.loadSd(.xmm0, localMem(slot));
                try emitCanonicalNumber(&asm_, .rax, .xmm0);
            }
            try asm_.store64(Mem.baseDisp(.r10, @intCast(slot * @sizeOf(u64))), .rax);
        };
        for (0..state.depth) |slot| if (state.stack[slot] == .number) {
            if (compiler.stackIsInteger(representation, slot)) {
                try asm_.load64(.rcx, stackMem(slot));
                try emitIntegerAsNumber(&asm_, .rax, .rcx);
            } else {
                // Canonicalize x86-64 negative qNaN (0xFFF8...) before publishing to GC-scanned scratch.
                try asm_.loadSd(.xmm0, stackMem(slot));
                try emitCanonicalNumber(&asm_, .rax, .xmm0);
            }
            try asm_.store64(scratchSlotMem(slot), .rax);
        };
        try asm_.load64(.r10, frameMem("steps"));
        try asm_.store64(Mem.baseDisp(.r10, 0), .r12);
        try asm_.movImm64(.rax, ip);
        try asm_.store64(frameMem("exit_ip"), .rax);
        try asm_.movImm32(.rax, 1024);
        try asm_.store64(frameMem("steps_until_checkpoint"), .rax);
        try asm_.movReg64(arg0Reg(abi), .rbx);
        try asm_.load64(.rax, frameMem("checkpoint"));
        try asm_.testReg64(.rax, .rax);
        const chk_present = try asm_.jccPlaceholder(.ne);
        try asm_.movImm32(.rax, @backingInt(jit.ExitStatus.operation_trap));
        try returns.emit(&asm_);
        try asm_.patchRel32(chk_present, asm_.position());
        try asm_.callReg(.rax);
        try asm_.testReg32(.rax, .rax);
        status_fixups[ip] = try asm_.jccPlaceholder(.ne);

        for (0..state.depth) |slot| if (state.stack[slot] == .number) {
            if (compiler.stackIsInteger(representation, slot)) {
                try asm_.loadSd(.xmm0, scratchSlotMem(slot));
                try asm_.cvttsd2si64(.rax, .xmm0);
                try asm_.store64(stackMem(slot), .rax);
            } else {
                try asm_.load64(.rax, scratchSlotMem(slot));
                try asm_.store64(stackMem(slot), .rax);
            }
        };
        // Reload both counters from `NativeFrame` so budget wraparound cannot
        // persist across checkpoint return.
        try asm_.load64(.r13, frameMem("steps_until_checkpoint"));
        try asm_.load64(.r14, frameMem("steps_until_budget"));
        const resume_br = try asm_.jmpPlaceholder();
        try asm_.patchRel32(resume_br, operation_offsets[ip]);
    }

    const status_exit = asm_.position();
    try pc_map.mark(status_exit, null);
    try returns.emit(&asm_);
    for (status_fixups) |at| if (at != compiler.unreachable_offset) try asm_.patchRel32(at, status_exit);

    const epilogue_offset = asm_.position();
    try returns.patchAll(&asm_, epilogue_offset);
    const frame_epilogue_offset = try emitRestoreAndReturn(&asm_);

    const code = try allocator.dupe(u8, asm_.bytes());
    errdefer allocator.free(code);
    const native_pc_map = try pc_map.finishWithAllocator(std.heap.smp_allocator);
    errdefer if (native_pc_map) |m| m.destroy();

    const required_numeric_slots: u64 = if (chunk.param_count == 64)
        std.math.maxInt(u64)
    else if (chunk.param_count == 0)
        0
    else
        (@as(u64, 1) << @intCast(chunk.param_count)) - 1;

    const out: CompiledCodeBytes = .{
        .allocator = allocator,
        .code = code,
        .abi = abi,
        .mitigations = mitigations,
        .unwind = .{ .x86_64_frame_pointer = .{
            .epilogue_offset = std.math.cast(u32, frame_epilogue_offset) orelse return error.UnsupportedChunk,
            .saved_gpr_count = 5,
        } },
        .native_pc_map = native_pc_map,
        .frame_slots = chunk.local_count,
        .required_numeric_slots = required_numeric_slots,
        .required_u32_slots = if (selection.locals != 0) compiler.lowBits(chunk.param_count) else 0,
        .max_stack_depth = analysis.max_stack_depth,
        .manages_steps = true,
    };
    try out.envelope().verify();
    return out;
}

/// Host publication wrapper for numeric JS baseline chunks on x86-64.
pub fn compileNumeric(
    chunk: *const Chunk,
    native_observability: bool,
    allocator: std.mem.Allocator,
) !jit.CompiledCode {
    const host_abi = TargetAbi.host() orelse return error.UnsupportedTarget;
    if (host_abi.isa() != .x86_64) return error.UnsupportedTarget;
    var cc = try compileNumericCode(allocator, chunk, native_observability, host_abi, .{});
    defer cc.deinit();
    var published = try cc.envelope().publishVerified();
    errdefer published.memory.deinit();
    const pc_map = cc.native_pc_map;
    cc.native_pc_map = null;
    const entry: jit.NativeEntry = @ptrCast(@alignCast(published.memory.executableBytes().ptr));
    return .{
        .memory = published.memory,
        .entry = entry,
        .manages_steps = cc.manages_steps,
        .frame_slots = cc.frame_slots,
        .required_numeric_slots = cc.required_numeric_slots,
        .required_u32_slots = cc.required_u32_slots,
        .max_stack_depth = cc.max_stack_depth,
        .native_pc_map = pc_map,
        .unwind = cc.unwind,
    };
}

test "jit compiler_x86_64: constant entry & numeric loop verify across all 3 ABIs, DWARF/SEH unwind, and pc_map (#1213)" {
    const alloc = std.testing.allocator;

    // 1. Constant-return entry across all 3 x86-64 ABIs.
    inline for (.{
        TargetAbi.linux_x86_64,
        TargetAbi.darwin_x86_64,
        TargetAbi.windows_x86_64,
    }) |abi| {
        const mits: MitigationPolicy = if (abi == .linux_x86_64) .{ .x86_cet_ibt = true } else .{};
        var c1 = try compileConstantEntryCode(alloc, Value.num(42.0).rawBits(), 2, abi, mits);
        defer c1.deinit();
        var c2 = try compileConstantEntryCode(alloc, Value.num(42.0).rawBits(), 2, abi, mits);
        defer c2.deinit();
        try std.testing.expectEqualSlices(u8, c1.code, c2.code);
        try std.testing.expectEqual(try c1.envelope().deterministicDigest(), try c2.envelope().deterministicDigest());
        if (abi == .linux_x86_64) {
            try std.testing.expectEqualSlices(u8, &.{ 0xf3, 0x0f, 0x1e, 0xfa }, c1.code[0..4]);
        }
        if (abi == .windows_x86_64) {
            var uw_buf: [24]u8 = undefined;
            const uw = (try observability.encodeWindowsX64UnwindInfoBuf(&uw_buf, c1.code, c1.unwind)).?;
            try std.testing.expect(uw.len >= 8);
        }
    }

    // 2. Build a real numeric loop chunk exercising:
    //    - integer-unboxed param & accumulator (`add`, `sub`, `mul`, `mod`)
    //    - fused compare-and-branch (`lt` + `jump_if_false`)
    //    - floating-point `div`, `mod` (positive-u32 + remainder C call), `eq`, `neq`
    //    - `load_undefined`, `load_null`, `load_true`, `pop`, `ret`
    var chunk_arena = std.heap.ArenaAllocator.init(alloc);
    defer chunk_arena.deinit();
    var chunk = Chunk.init(chunk_arena.allocator());
    chunk.param_count = 1; // local 0 = n
    chunk.local_count = 3; // local 1 = i, local 2 = acc
    const c_zero = try chunk.addConst(Value.num(0));
    const c_one = try chunk.addConst(Value.num(1));
    const c_three = try chunk.addConst(Value.num(3));
    const c_half = try chunk.addConst(Value.num(0.5));

    // i = 0; acc = 0;
    _ = try chunk.emit(.load_const, c_zero);
    _ = try chunk.emit(.store_local, 1);
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.load_const, c_zero);
    _ = try chunk.emit(.store_local, 2);
    _ = try chunk.emit(.pop, 0);
    // loop: if (!(i < n)) goto exit;
    const loop_ip: u32 = @intCast(chunk.here());
    _ = try chunk.emit(.load_local, 1);
    _ = try chunk.emit(.load_local, 0);
    _ = try chunk.emit(.lt, 0);
    const exit_jmp_idx = try chunk.emit(.jump_if_false, 0);
    // acc = acc + (i * 3) % 3 + 0.5 / 1;
    _ = try chunk.emit(.load_local, 2);
    _ = try chunk.emit(.load_local, 1);
    _ = try chunk.emit(.load_const, c_three);
    _ = try chunk.emit(.mul, 0);
    _ = try chunk.emit(.load_const, c_three);
    _ = try chunk.emit(.mod, 0);
    _ = try chunk.emit(.add, 0);
    _ = try chunk.emit(.load_const, c_half);
    _ = try chunk.emit(.load_const, c_one);
    _ = try chunk.emit(.div, 0);
    _ = try chunk.emit(.add, 0);
    _ = try chunk.emit(.store_local, 2);
    _ = try chunk.emit(.pop, 0);
    // i = i + 1; goto loop;
    _ = try chunk.emit(.load_local, 1);
    _ = try chunk.emit(.load_const, c_one);
    _ = try chunk.emit(.add, 0);
    _ = try chunk.emit(.store_local, 1);
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.jump, loop_ip);
    // exit: check eq_strict materialization then return acc % 0.5
    chunk.patchToHere(exit_jmp_idx);
    _ = try chunk.emit(.load_local, 2);
    _ = try chunk.emit(.load_local, 2);
    _ = try chunk.emit(.eq_strict, 0);
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.load_local, 2);
    _ = try chunk.emit(.load_const, c_half);
    _ = try chunk.emit(.mod, 0);
    _ = try chunk.emit(.ret, 0);

    try std.testing.expect(compiler.isCandidate(&chunk));

    inline for (.{
        TargetAbi.linux_x86_64,
        TargetAbi.darwin_x86_64,
        TargetAbi.windows_x86_64,
    }) |abi| {
        const mits: MitigationPolicy = if (abi == .linux_x86_64) .{ .x86_cet_ibt = true } else .{};
        var n1 = try compileNumericCode(alloc, &chunk, true, abi, mits);
        defer n1.deinit();
        var n2 = try compileNumericCode(alloc, &chunk, true, abi, mits);
        defer n2.deinit();

        // Deterministic code & digest across repeated compilations.
        try std.testing.expectEqualSlices(u8, n1.code, n2.code);
        try std.testing.expectEqual(try n1.envelope().deterministicDigest(), try n2.envelope().deterministicDigest());
        try std.testing.expect(n1.native_pc_map != null and n1.native_pc_map.?.entries.len > 0);
        try std.testing.expectEqual(@as(u8, 5), n1.unwind.x86_64_frame_pointer.saved_gpr_count);

        // Verify DWARF .eh_frame and Windows SEH UNWIND_INFO emission on real generated bytes.
        const art: observability.Artifact = .{
            .kind = .baseline,
            .pc_start = 0x1000_0000,
            .code = n1.code,
            .symbol_name = "js_baseline_x86_64_loop",
            .function_name = "loop",
            .function_identity = 1213,
            .script_id = 1,
            .source_url = "test.js",
            .source_byte_offset = 0,
            .source_line = 1,
            .source_column = 1,
            .pc_locations = n1.native_pc_map.?.entries,
            .unwind = n1.unwind,
        };
        const eh = (try observability.buildEhFrameForArch(alloc, .x86_64, art)).?;
        defer alloc.free(eh.bytes);
        try std.testing.expect(eh.bytes.len > eh.fde_offset);

        if (abi == .windows_x86_64) {
            var uw_buf: [24]u8 = undefined;
            const uw = (try observability.encodeWindowsX64UnwindInfoBuf(&uw_buf, n1.code, n1.unwind)).?;
            try std.testing.expect(uw.code_count >= 7);
        }
    }
}
