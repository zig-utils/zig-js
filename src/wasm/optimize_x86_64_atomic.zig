//! Register-allocated x86-64 lowering for all 67 WebAssembly threads/atomic
//! opcodes (`0xfe`, #484 / #489 / #490 / #1194).
//!
//! Invoked directly by `Compiler` in `src/wasm/optimize_x86_64.zig` across
//! System V (`darwin_x86_64`, `linux_x86_64`) and Windows x64 (`windows_x86_64`)
//! for 32-bit `mem0`, multi-memory, `memory64`, and shared memories.
//!
//! Lowers:
//! - `memory.atomic.fence` -> `MFENCE`
//! - Atomic loads (8/16/32/64-bit) -> bounds check + natural alignment check + TSO load
//! - Atomic stores (8/16/32/64-bit) -> sequentially-consistent `XCHG [mem], reg`
//! - Atomic RMWs -> `LOCK XADD` (32/64-bit add), `XCHG` (xchg), and `LOCK CMPXCHG`
//!   retry loops (`sub`/`and`/`or`/`xor` and narrow 8/16-bit `add`)
//! - Atomic `cmpxchg` -> `LOCK CMPXCHG` (8/16/32/64-bit)
//! - `memory.atomic.notify`, `memory.atomic.wait32`, `memory.atomic.wait64` ->
//!   bounds + alignment checks (strictly OOB before `unaligned_atomic`) + ABI host call.

const std = @import("std");
const types = @import("types.zig");
const wasm_atomic = @import("atomic.zig");
const x64 = @import("../jit/x86_64.zig");
const opt_x64 = @import("optimize_x86_64.zig");

const Reg = x64.Reg;
const Mem = x64.Mem;
const VVal = opt_x64.VVal;
const temp_gpr: Reg = .r11;

inline fn regBit(r: Reg) u16 {
    return @as(u16, 1) << @intFromEnum(r);
}

inline fn vvalGprMask(v: VVal) u16 {
    return switch (v) {
        .gpr => |r| regBit(r),
        else => 0,
    };
}

/// Validate whether an `.atomic` instruction is eligible for the x86-64 optimizing tier.
pub fn isEligibleAtomicOp(
    mod: *const types.Module,
    mem0_usable: bool,
    instr: types.Instr,
    uses_mem0: *bool,
) bool {
    switch (instr.imm) {
        .atomic => |op| return op == .memory_atomic_fence,
        .atomic_memarg => |am| return opt_x64.checkMemEligible(mod, mem0_usable, am.memarg.memory_index, uses_mem0),
        else => return false,
    }
}

/// Perform spec-ordered bounds check then natural alignment check, compute exact
/// element pointer `base + ea` into a single owned GPR avoiding `forbidden_mask`,
/// and release any temporary `mem_views` base register.
fn emitAtomicPtr(
    c: anytype,
    addr_v: VVal,
    memarg: types.Instr.MemArg,
    width: u64,
    forbidden_mask: u16,
) !Reg {
    const res = try c.emitMemBoundsCheck(addr_v, memarg, width, forbidden_mask);
    // Spec order: OOB trap strictly before natural alignment trap.
    if (res.ea) |ea| {
        if (res.ea_disp != 0) try c.asm_.lea64(ea, Mem.baseDisp(ea, @intCast(res.ea_disp)));
        if (width > 1) {
            try c.asm_.testImm32(ea, @intCast(width - 1));
            try c.emitTrapIfCond(.ne, .unaligned_atomic);
        }
        const base_reg: Reg = res.base_reg orelse .r13;
        try c.asm_.aluReg64(.add, ea, base_reg);
        if (res.base_reg) |br| c.releaseGpr(br);

        if ((forbidden_mask & regBit(ea)) != 0) {
            const ptr = try c.allocGprExcluding(forbidden_mask);
            try c.asm_.movReg64(ptr, ea);
            c.releaseGpr(ea);
            return ptr;
        }
        return ea;
    }
    // Constant effective address: static alignment check + single `LEA ptr, [base + ea_disp]` (#1215).
    if (width > 1 and (res.ea_disp & (width - 1)) != 0) {
        try c.emitTrap(.unaligned_atomic);
    }
    const ptr = try c.allocGprExcluding(forbidden_mask);
    try c.asm_.lea64(ptr, res.mem);
    if (res.base_reg) |br| c.releaseGpr(br);
    return ptr;
}

/// Emit register-allocated x86-64 machine code for any `.atomic` instruction.
pub fn compileAtomic(c: anytype, instr: types.Instr) !void {
    if (instr.imm == .atomic) {
        if (instr.imm.atomic != .memory_atomic_fence) return error.Ineligible;
        try c.asm_.mfence();
        return;
    }
    if (instr.imm != .atomic_memarg) return error.Ineligible;

    try c.materializeFlags();

    const am = instr.imm.atomic_memarg;
    const op = am.op;
    const memarg = am.memarg;
    const width: u64 = @as(u64, 1) << @intCast(op.naturalAlignment() orelse 0);

    switch (op.shape()) {
        .fence => try c.asm_.mfence(),
        .load_i32, .load_i64 => {
            const addr_v = c.popVVal();
            const ptr = try emitAtomicPtr(c, addr_v, memarg, width, 0);
            const m = Mem.baseDisp(ptr, 0);
            // Reuse `ptr` in-place for the loaded value (x86-64 TSO load has acquire semantics).
            switch (width) {
                1 => try c.asm_.load8ZeroExt(ptr, m),
                2 => try c.asm_.load16ZeroExt(ptr, m),
                4 => try c.asm_.load32(ptr, m),
                8 => try c.asm_.load64(ptr, m),
                else => unreachable,
            }
            try c.vstack.append(c.allocator, .{ .gpr = ptr });
        },
        .store_i32, .store_i64 => {
            const val_v = c.popVVal();
            const addr_v = c.popVVal();
            const ptr = try emitAtomicPtr(c, addr_v, memarg, width, vvalGprMask(val_v));
            // XCHG mutates its register operand; always materialize into an owned scratch GPR.
            const val_r = try c.materializeGpr(val_v, regBit(ptr));
            const m = Mem.baseDisp(ptr, 0);
            switch (width) {
                1 => try c.asm_.xchgMem8(m, val_r),
                2 => try c.asm_.xchgMem16(m, val_r),
                4 => try c.asm_.xchgMem32(m, val_r),
                8 => try c.asm_.xchgMem64(m, val_r),
                else => unreachable,
            }
            c.releaseGpr(val_r);
            c.releaseGpr(ptr);
        },
        .rmw_i32, .rmw_i64 => {
            const val_v = c.popVVal();
            const addr_v = c.popVVal();
            const rmw_group = (@intFromEnum(op) - 0x1E) / 7; // 0=add,1=sub,2=and,3=or,4=xor,5=xchg

            if (op == .i32_atomic_rmw_add or op == .i64_atomic_rmw_add) {
                const ptr = try emitAtomicPtr(c, addr_v, memarg, width, vvalGprMask(val_v));
                const val_r = try c.materializeGpr(val_v, regBit(ptr));
                const m = Mem.baseDisp(ptr, 0);
                if (width == 8) {
                    try c.asm_.lockXadd64(m, val_r);
                } else {
                    try c.asm_.lockXadd32(m, val_r);
                    try c.asm_.movReg32(val_r, val_r);
                }
                c.releaseGpr(ptr);
                try c.vstack.append(c.allocator, .{ .gpr = val_r });
                return;
            }

            if (rmw_group == 5) {
                const ptr = try emitAtomicPtr(c, addr_v, memarg, width, vvalGprMask(val_v));
                const val_r = try c.materializeGpr(val_v, regBit(ptr));
                const m = Mem.baseDisp(ptr, 0);
                switch (width) {
                    1 => {
                        try c.asm_.xchgMem8(m, val_r);
                        try c.asm_.movzxByteTo32(val_r, val_r);
                    },
                    2 => {
                        try c.asm_.xchgMem16(m, val_r);
                        try c.asm_.aluImm32(.and_, val_r, 0xffff);
                    },
                    4 => {
                        try c.asm_.xchgMem32(m, val_r);
                        try c.asm_.movReg32(val_r, val_r);
                    },
                    8 => try c.asm_.xchgMem64(m, val_r),
                    else => unreachable,
                }
                c.releaseGpr(ptr);
                try c.vstack.append(c.allocator, .{ .gpr = val_r });
                return;
            }

            // General LOCK CMPXCHG retry loop using RAX (expected/old) and R11 (new).
            const ptr = try emitAtomicPtr(c, addr_v, memarg, width, regBit(.rax) | vvalGprMask(val_v));
            const val = try c.readGpr(val_v, regBit(ptr) | regBit(.rax));
            const keep_mask = regBit(ptr) | (if (val.owned) regBit(val.reg) else 0);
            try c.evictGpr(.rax, keep_mask);
            c.claimGpr(.rax);

            const m = Mem.baseDisp(ptr, 0);
            switch (width) {
                1 => try c.asm_.load8ZeroExt(.rax, m),
                2 => try c.asm_.load16ZeroExt(.rax, m),
                4 => try c.asm_.load32(.rax, m),
                8 => try c.asm_.load64(.rax, m),
                else => unreachable,
            }
            const retry = c.asm_.position();
            try c.asm_.movReg64(.r11, .rax);
            const alu_op: x64.Assembler.AluOp = switch (rmw_group) {
                0 => .add,
                1 => .sub,
                2 => .and_,
                3 => .or_,
                4 => .xor_,
                else => unreachable,
            };
            if (width == 8) {
                try c.asm_.aluReg64(alu_op, .r11, val.reg);
            } else {
                try c.asm_.aluReg32(alu_op, .r11, val.reg);
            }
            switch (width) {
                1 => try c.asm_.lockCmpxchg8(m, .r11),
                2 => try c.asm_.lockCmpxchg16(m, .r11),
                4 => try c.asm_.lockCmpxchg32(m, .r11),
                8 => try c.asm_.lockCmpxchg64(m, .r11),
                else => unreachable,
            }
            const loop_br = try c.asm_.jccPlaceholder(.ne);
            c.asm_.patchRel32(loop_br, retry) catch return error.CodeTooLarge;
            switch (width) {
                1 => try c.asm_.movzxByteTo32(.rax, .rax),
                2 => try c.asm_.aluImm32(.and_, .rax, 0xffff),
                4 => try c.asm_.movReg32(.rax, .rax),
                8 => {},
                else => unreachable,
            }
            c.releaseGpr(ptr);
            if (val.owned) c.releaseGpr(val.reg);
            try c.vstack.append(c.allocator, .{ .gpr = .rax });
        },
        .cmpxchg_i32, .cmpxchg_i64 => {
            const rep_v = c.popVVal();
            const exp_v = c.popVVal();
            const addr_v = c.popVVal();
            const live_mask = vvalGprMask(rep_v) | vvalGprMask(exp_v);
            const ptr = try emitAtomicPtr(c, addr_v, memarg, width, regBit(.rax) | live_mask);
            const rep = try c.readGpr(rep_v, regBit(ptr) | regBit(.rax) | vvalGprMask(exp_v));
            const keep_mask = regBit(ptr) | (if (rep.owned) regBit(rep.reg) else 0);
            try c.evictGpr(.rax, keep_mask);
            try c.loadIntoExactGpr(exp_v, .rax);
            c.claimGpr(.rax);

            const m = Mem.baseDisp(ptr, 0);
            switch (width) {
                1 => {
                    try c.asm_.lockCmpxchg8(m, rep.reg);
                    try c.asm_.movzxByteTo32(.rax, .rax);
                },
                2 => {
                    try c.asm_.lockCmpxchg16(m, rep.reg);
                    try c.asm_.aluImm32(.and_, .rax, 0xffff);
                },
                4 => {
                    try c.asm_.lockCmpxchg32(m, rep.reg);
                    try c.asm_.movReg32(.rax, .rax);
                },
                8 => try c.asm_.lockCmpxchg64(m, rep.reg),
                else => unreachable,
            }
            c.releaseGpr(ptr);
            if (rep.owned) c.releaseGpr(rep.reg);
            try c.vstack.append(c.allocator, .{ .gpr = .rax });
        },
        .notify => {
            const count_v = c.popVVal();
            const addr_v = c.popVVal();
            const sp_after = c.currentSp();
            const tmp_base = c.total_locals + sp_after;
            if (tmp_base + 4 > c.frame_slots) return error.FrameTooLarge;

            const res = try c.emitMemBoundsCheck(addr_v, memarg, 4, vvalGprMask(count_v));
            if (res.base_reg) |br| c.releaseGpr(br);
            if (res.ea) |ea| {
                if (res.ea_disp != 0) try c.asm_.lea64(ea, Mem.baseDisp(ea, @intCast(res.ea_disp)));
                try c.asm_.testImm32(ea, 3);
                try c.emitTrapIfCond(.ne, .unaligned_atomic);
                try c.asm_.store64(c.slotMem(tmp_base + 2), ea);
                c.releaseGpr(ea);
            } else {
                if ((res.ea_disp & 3) != 0) try c.emitTrap(.unaligned_atomic);
                try c.asm_.movImm64(temp_gpr, res.ea_disp);
                try c.asm_.store64(c.slotMem(tmp_base + 2), temp_gpr);
            }

            const cnt_r = try c.materializeGpr(count_v, 0);
            try c.asm_.movReg32(cnt_r, cnt_r);
            try c.asm_.store64(c.slotMem(tmp_base + 3), cnt_r);
            c.releaseGpr(cnt_r);

            try c.spillAll();
            try c.asm_.store64(c.slotMem(tmp_base + 0), .rbx);
            try c.asm_.movImm32(.rax, memarg.memory_index);
            try c.asm_.store64(c.slotMem(tmp_base + 1), .rax);
            try c.emitHostCallFromSlots("atomic_notify_fn", tmp_base, 4);
            try c.asm_.aluImm32(.cmp, .rax, -1);
            try c.emitTrapIfCond(.e, .external_error);
            try c.asm_.movReg32(.rax, .rax);
            c.claimGpr(.rax);
            try c.vstack.append(c.allocator, .{ .gpr = .rax });
        },
        .wait32, .wait64 => {
            try c.materializeFlags();
            const timeout_v = c.popVVal();
            const exp_v = c.popVVal();
            const addr_v = c.popVVal();
            const sp_after = c.currentSp();
            const tmp_base = c.total_locals + sp_after;
            if (tmp_base + 6 > c.frame_slots) return error.FrameTooLarge;

            // Store operands high-to-low (`timeout_v` -> +4, `exp_v` -> +3, `ea` -> +2)
            // BEFORE writing `ea` to `tmp_base + 2` so a spilled `timeout_v` at
            // `slot(tmp_base + 2)` is never overwritten before it is read.
            const to_r = try c.materializeGpr(timeout_v, vvalGprMask(exp_v) | vvalGprMask(addr_v));
            try c.asm_.store64(c.slotMem(tmp_base + 4), to_r);
            c.releaseGpr(to_r);

            const exp_r = try c.materializeGpr(exp_v, vvalGprMask(addr_v));
            if (op.shape() == .wait32) try c.asm_.movReg32(exp_r, exp_r);
            try c.asm_.store64(c.slotMem(tmp_base + 3), exp_r);
            c.releaseGpr(exp_r);

            const res = try c.emitMemBoundsCheck(addr_v, memarg, width, 0);
            if (res.base_reg) |br| c.releaseGpr(br);
            if (res.ea) |ea| {
                if (res.ea_disp != 0) try c.asm_.lea64(ea, Mem.baseDisp(ea, @intCast(res.ea_disp)));
                try c.asm_.testImm32(ea, @intCast(width - 1));
                try c.emitTrapIfCond(.ne, .unaligned_atomic);
                try c.asm_.store64(c.slotMem(tmp_base + 2), ea);
                c.releaseGpr(ea);
            } else {
                if ((res.ea_disp & (width - 1)) != 0) try c.emitTrap(.unaligned_atomic);
                try c.asm_.movImm64(temp_gpr, res.ea_disp);
                try c.asm_.store64(c.slotMem(tmp_base + 2), temp_gpr);
            }

            try c.spillAll();
            try c.asm_.store64(c.slotMem(tmp_base + 0), .rbx);
            try c.asm_.movImm32(.rax, memarg.memory_index);
            try c.asm_.store64(c.slotMem(tmp_base + 1), .rax);
            try c.asm_.movImm32(.rax, if (op.shape() == .wait64) 1 else 0);
            try c.asm_.store64(c.slotMem(tmp_base + 5), .rax);
            try c.emitHostCallFromSlots("atomic_wait_fn", tmp_base, 6);
            try c.asm_.aluImm32(.cmp, .rax, 2);
            try c.emitTrapIfCond(.a, .external_error);
            // A peer thread may have grown and reallocated unshared `mem0`
            // while this thread blocked in `memory.atomic.wait*` on another memory.
            if (c.uses_mem0 and !c.mem0_shared) try c.emitReloadMem0();
            try c.asm_.movReg32(.rax, .rax);
            c.claimGpr(.rax);
            try c.vstack.append(c.allocator, .{ .gpr = .rax });
        },
    }
}
