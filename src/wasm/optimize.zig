//! Owned AArch64 optimizing WebAssembly compiler (#489 / #1155 / #1156).
//!
//! Compiles eligible scalar numeric (`i32`/`i64`/`f32`/`f64`) Wasm functions
//! directly to optimized AArch64 machine code using:
//! - Independent callee-saved register allocation for up to 6 integer locals
//!   (`x21..x26`) AND up to 8 floating-point locals (`d8..d15`) simultaneously
//! - Cached linear memory 0 base/length (`x27` = `mem0_base`, `x28` = `mem0_len`)
//!   refreshed only across effectful calls / `memory.grow`
//! - Per-block virtual operand stack with constant propagation/folding,
//!   immediate ALU/shift lowering, power-of-2 multiply strength reduction,
//!   lazy GPR & FPR local-register aliasing (with write-barrier materialization),
//!   11-register integer scratch pool (`x0..x7, x11..x13`), and 16-register FP
//!   scratch pool (`d0..d7, d16..d23`)
//! - Fused integer & float compare-and-branch (`CMP`/`FCMP + B.<cond>`) for `if`/`br_if`
//! - Direct ALU/FP/load-to-local destination fusion (`op; local.set k`)
//! - O(1)-stack `return_call`, `br_table`, `call_indirect`, and `memory.grow`
//! - Zero-store cooperative checkpoint fast path (`LDR checkpoint_fn; CBZ`)
//!
//! Functions outside the optimizing subset (e.g. Wasm GC/reference types,
//! exception handling, non-leaf SIMD) transparently fall back to the baseline
//! native compiler (`src/wasm/baseline.zig`) or portable interpreter
//! (`src/wasm/exec.zig`), keeping identical `EntryFn` ABI and trap semantics.

const std = @import("std");
const builtin = @import("builtin");
const types = @import("types.zig");
const baseline = @import("baseline.zig");
const opt_simd = @import("optimize_simd.zig");
const opt_atomic = @import("optimize_atomic.zig");
const aarch64 = @import("../jit/aarch64.zig");
const executable_memory = @import("../jit/executable_memory.zig");

const Assembler = aarch64.Assembler;
const Condition = aarch64.Condition;
const RuntimeContext = baseline.RuntimeContext;
const TrapCode = baseline.TrapCode;
const CompiledFunc = baseline.CompiledFunc;
const EntryFn = baseline.EntryFn;

const max_pinned_gpr_locals: u32 = 6; // x21..x26
const max_pinned_fpr_locals: u32 = 8; // d8..d15
const max_pinned_vpr_locals: u32 = 8; // q16..q23 (leaf SIMD kernels only)
const max_frame_slots: usize = 3840;
const max_code_bytes: usize = 512 * 1024;
const scratch_pool = [_]u5{ 0, 1, 2, 3, 4, 5, 6, 7, 11, 12, 13 };
const scratch_mask_all: u32 = blk: {
    var m: u32 = 0;
    for (scratch_pool) |r| m |= (@as(u32, 1) << r);
    break :blk m;
};
// Caller-saved FP/SIMD scratch registers (`v28..v31` reserved as compiler temps).
const fscratch_pool = [_]u5{ 0, 1, 2, 3, 4, 5, 6, 7, 16, 17, 18, 19, 20, 21, 22, 23 };
const vscratch_pool = [_]u5{ 0, 1, 2, 3, 4, 5, 6, 7 };
const fscratch_mask_all: u32 = blk: {
    var m: u32 = 0;
    for (fscratch_pool) |r| m |= (@as(u32, 1) << r);
    break :blk m;
};

pub const OptError = error{
    Ineligible,
    FrameTooLarge,
    CodeTooLarge,
    OutOfMemory,
    NoSpace,
    UnsupportedTarget,
};

fn isScalarValType(vt: types.ValType) bool {
    return switch (vt) {
        .i32, .i64, .f32, .f64 => true,
        else => false,
    };
}

fn isNumericValType(vt: types.ValType) bool {
    return switch (vt) {
        .i32, .i64, .f32, .f64, .v128 => true,
        else => false,
    };
}

fn isFloatValType(vt: types.ValType) bool {
    return vt == .f32 or vt == .f64;
}

fn isNumericFuncType(fty: types.FuncType, has_v128: *bool) bool {
    for (fty.params) |p| {
        if (!isNumericValType(p)) return false;
        if (p == .v128) has_v128.* = true;
    }
    for (fty.results) |r| {
        if (!isNumericValType(r)) return false;
        if (r == .v128) has_v128.* = true;
    }
    return true;
}

fn funcTypeAtIndex(mod: *const types.Module, func_idx: u32) ?types.FuncType {
    if (func_idx < mod.imported_funcs) {
        var seen: u32 = 0;
        for (mod.imports) |imp| {
            if (imp.desc == .func) {
                if (seen == func_idx) return mod.funcTypeAt(imp.desc.func);
                seen += 1;
            }
        }
        return null;
    }
    const def = func_idx - mod.imported_funcs;
    if (def >= mod.funcs.len) return null;
    return mod.funcTypeAt(mod.funcs[def]);
}

fn globalValType(mod: *const types.Module, global_idx: u32) ?types.ValType {
    if (global_idx < mod.imported_globals) {
        var seen: u32 = 0;
        for (mod.imports) |imp| {
            if (imp.desc == .global) {
                if (seen == global_idx) return imp.desc.global.val;
                seen += 1;
            }
        }
        return null;
    }
    const def = global_idx - mod.imported_globals;
    if (def >= mod.globals.len) return null;
    return mod.globals[def].type.val;
}

const Eligibility = struct {
    uses_mem0: bool = false,
    mem0_shared: bool = false,
    has_v128: bool = false,
    has_calls_or_grow: bool = false,
};

pub fn memTypeAt(mod: *const types.Module, mem_idx: u32) ?types.MemType {
    if (mem_idx < mod.imported_mems) {
        var seen: u32 = 0;
        for (mod.imports) |imp| {
            if (imp.desc == .mem) {
                if (seen == mem_idx) return imp.desc.mem;
                seen += 1;
            }
        }
        return null;
    }
    const def = mem_idx - mod.imported_mems;
    if (def >= mod.mems.len) return null;
    return mod.mems[def];
}

pub fn checkMemEligible(mod: *const types.Module, mem0_usable: bool, mem_idx: u32, uses_mem0: *bool) bool {
    const mt = memTypeAt(mod, mem_idx) orelse return false;
    if (!mt.shared and mem_idx == 0 and mt.address == .i32 and !mem0_usable) return false;
    if (mem_idx == 0 and mt.address == .i32) uses_mem0.* = true;
    return true;
}

fn mem0IsShared32(mod: *const types.Module) bool {
    const mt = memTypeAt(mod, 0) orelse return false;
    return mt.address == .i32 and mt.shared;
}

/// Pre-scan eligibility so unsupported functions fall straight to baseline
/// without allocating an assembler or emitting partial code.
fn checkEligibility(mod: *const types.Module, mem0_usable: bool, def_idx: u32) ?Eligibility {
    var elig = Eligibility{
        .mem0_shared = !mem0_usable and mem0IsShared32(mod),
    };
    const fty = mod.funcTypeAt(mod.funcs[def_idx]) orelse return null;
    if (!isNumericFuncType(fty, &elig.has_v128)) return null;
    const body = &mod.code[def_idx];
    for (body.locals) |l| {
        if (!isNumericValType(l)) return null;
        if (l == .v128) elig.has_v128 = true;
    }

    var has_calls_or_grow = false;
    for (body.instrs) |instr| {
        switch (instr.op) {
            .nop, .unreachable_, .else_, .end, .br, .br_if, .return_, .drop, .select,
            .local_get, .local_set, .local_tee,
            .i32_const, .i64_const, .f32_const, .f64_const,
            .i32_eqz, .i32_eq, .i32_ne, .i32_lt_s, .i32_lt_u, .i32_gt_s, .i32_gt_u, .i32_le_s, .i32_le_u, .i32_ge_s, .i32_ge_u,
            .i64_eqz, .i64_eq, .i64_ne, .i64_lt_s, .i64_lt_u, .i64_gt_s, .i64_gt_u, .i64_le_s, .i64_le_u, .i64_ge_s, .i64_ge_u,
            .f32_eq, .f32_ne, .f32_lt, .f32_gt, .f32_le, .f32_ge,
            .f64_eq, .f64_ne, .f64_lt, .f64_gt, .f64_le, .f64_ge,
            .i32_clz, .i32_ctz, .i32_popcnt,
            .i32_add, .i32_sub, .i32_mul, .i32_div_s, .i32_div_u, .i32_rem_s, .i32_rem_u,
            .i32_and, .i32_or, .i32_xor, .i32_shl, .i32_shr_s, .i32_shr_u, .i32_rotl, .i32_rotr,
            .i64_clz, .i64_ctz, .i64_popcnt,
            .i64_add, .i64_sub, .i64_mul, .i64_div_s, .i64_div_u, .i64_rem_s, .i64_rem_u,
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
            .simd => {
                elig.has_v128 = true;
                if (!opt_simd.isEligibleSimdOp(mod, mem0_usable, instr, &elig.uses_mem0)) return null;
            },
            .atomic => {
                if (!opt_atomic.isEligibleAtomicOp(mod, mem0_usable, instr, &elig.uses_mem0, &has_calls_or_grow)) return null;
            },
            .br_table => {
                if (instr.imm.br_table.targets.len > 65536) return null;
            },
            .block, .loop, .if_ => {
                const bt = instr.imm.block.type.funcType(mod) orelse return null;
                if (!isNumericFuncType(bt, &elig.has_v128)) return null;
            },
            .typed_select => {
                if (!isNumericValType(instr.imm.type)) return null;
                if (instr.imm.type == .v128) elig.has_v128 = true;
            },
            .global_get, .global_set => {
                if (instr.imm.idx >= mod.totalGlobals()) return null;
                const gty = mod.globalType(instr.imm.idx);
                if (!isNumericValType(gty.val)) return null;
                if (gty.val == .v128) elig.has_v128 = true;
            },
            .i32_load, .i64_load, .f32_load, .f64_load,
            .i32_load8_s, .i32_load8_u, .i32_load16_s, .i32_load16_u,
            .i64_load8_s, .i64_load8_u, .i64_load16_s, .i64_load16_u, .i64_load32_s, .i64_load32_u,
            .i32_store, .i64_store, .f32_store, .f64_store,
            .i32_store8, .i32_store16, .i64_store8, .i64_store16, .i64_store32,
            => {
                if (!checkMemEligible(mod, mem0_usable, instr.imm.memarg.memory_index, &elig.uses_mem0)) return null;
            },
            .memory_size => {
                const mem_idx: u32 = if (mod.features.multi_memory and instr.imm == .idx) instr.imm.idx else 0;
                if (!checkMemEligible(mod, mem0_usable, mem_idx, &elig.uses_mem0)) return null;
            },
            .memory_grow => {
                const mem_idx: u32 = if (mod.features.multi_memory and instr.imm == .idx) instr.imm.idx else 0;
                if (!checkMemEligible(mod, mem0_usable, mem_idx, &elig.uses_mem0)) return null;
                has_calls_or_grow = true;
            },
            .memory_copy => {
                const immediate = instr.imm.indices;
                if (!checkMemEligible(mod, mem0_usable, immediate.first, &elig.uses_mem0)) return null;
                if (!checkMemEligible(mod, mem0_usable, immediate.second, &elig.uses_mem0)) return null;
                has_calls_or_grow = true;
            },
            .memory_fill => {
                const mem_idx: u32 = if (instr.imm == .idx) instr.imm.idx else 0;
                if (!checkMemEligible(mod, mem0_usable, mem_idx, &elig.uses_mem0)) return null;
                has_calls_or_grow = true;
            },
            .memory_init => {
                if (!checkMemEligible(mod, mem0_usable, instr.imm.indices.second, &elig.uses_mem0)) return null;
                has_calls_or_grow = true;
            },
            .data_drop => {
                has_calls_or_grow = true;
            },
            .call, .return_call => {
                const cty = funcTypeAtIndex(mod, instr.imm.idx) orelse return null;
                if (!isNumericFuncType(cty, &elig.has_v128)) return null;
                has_calls_or_grow = true;
            },
            .call_indirect, .return_call_indirect => {
                const cty = mod.funcTypeAt(instr.imm.call_indirect.type_index) orelse return null;
                if (!isNumericFuncType(cty, &elig.has_v128)) return null;
                has_calls_or_grow = true;
            },
            else => return null,
        }
    }
    elig.has_calls_or_grow = has_calls_or_grow;
    return elig;
}

const HoistedVConsts = struct {
    values: [4]u128 = .{ 0, 0, 0, 0 },
    count: u3 = 0,
};

fn isCheapScalarOrVecConst(bits: u128, is_vec: bool, is_f64: bool) bool {
    if (bits == 0) return true;
    if (!is_vec) {
        if (!is_f64) return opt_simd.encodeFmovImm8F32(@truncate(bits)) != null;
        return opt_simd.encodeFmovImm8F64(@truncate(bits)) != null;
    }
    const b0: u8 = @truncate(bits);
    if (bits == @as(u128, b0) * 0x0101_0101_0101_0101_0101_0101_0101_0101) return true;
    const lo: u64 = @truncate(bits);
    const hi: u64 = @truncate(bits >> 64);
    if (hi != lo) return false;
    const w0: u32 = @truncate(lo);
    if (lo == (@as(u64, w0) | (@as(u64, w0) << 32))) {
        const h0: u16 = @truncate(w0);
        if (w0 == (@as(u32, h0) | (@as(u32, h0) << 16)) and h0 <= 255) return true;
        if (w0 <= 255) return true;
        return opt_simd.encodeFmovImm8F32(w0) != null;
    }
    return opt_simd.encodeFmovImm8F64(lo) != null;
}

/// Frequency/loop-weighted pre-pass selecting up to 4 hot float/SIMD constants
/// to hoist once into unused caller-saved NEON registers `q24..q27` in leaf
/// functions (#1209). Multi-instruction constants outrank 1-inst immediates so
/// expensive constants (e.g. `f32x4.splat(0.99975)` / `f32.const 0.99975`) win
/// registers first, while remaining free slots absorb cheaper loop constants.
fn collectHoistedVConsts(instrs: []const types.Instr) HoistedVConsts {
    const Cand = struct { bits: u128, score: u32 };
    var cands: [24]Cand = undefined;
    var cand_len: usize = 0;

    var is_loop_stack: [64]bool = undefined;
    var depth: usize = 0;
    var loop_depth: u32 = 0;

    var i: usize = 0;
    while (i < instrs.len) : (i += 1) {
        const instr = instrs[i];
        switch (instr.op) {
            .block, .if_ => {
                if (depth < is_loop_stack.len) is_loop_stack[depth] = false;
                depth += 1;
            },
            .loop => {
                if (depth < is_loop_stack.len) is_loop_stack[depth] = true;
                depth += 1;
                loop_depth += 1;
            },
            .end => {
                if (depth > 0) {
                    depth -= 1;
                    if (depth < is_loop_stack.len and is_loop_stack[depth] and loop_depth > 0) {
                        loop_depth -= 1;
                    }
                }
            },
            else => {},
        }

        var cand_bits: ?u128 = null;
        var is_vec = false;
        var is_f64 = false;
        // Recognize `const; *splat` pairs first so we hoist the exact 128-bit splat vector.
        if ((instr.op == .i32_const or instr.op == .i64_const or instr.op == .f32_const or instr.op == .f64_const) and
            i + 1 < instrs.len and instrs[i + 1].op == .simd and instrs[i + 1].imm == .simd)
        {
            const raw: u64 = switch (instr.op) {
                .i32_const => @as(u32, @bitCast(instr.imm.i32)),
                .i64_const => @bitCast(instr.imm.i64),
                .f32_const => @as(u32, @bitCast(instr.imm.f32)),
                .f64_const => @bitCast(instr.imm.f64),
                else => unreachable,
            };
            if (opt_simd.splatBitsForSimdOp(instrs[i + 1].imm.simd, raw)) |bits| {
                cand_bits = bits;
                is_vec = true;
                i += 1; // consume the splat so the scalar const isn't double-counted
            }
        }
        if (cand_bits == null) {
            switch (instr.op) {
                .f32_const => {
                    cand_bits = @as(u32, @bitCast(instr.imm.f32));
                    is_vec = false;
                    is_f64 = false;
                },
                .f64_const => {
                    cand_bits = @as(u64, @bitCast(instr.imm.f64));
                    is_vec = false;
                    is_f64 = true;
                },
                .simd => {
                    if (instr.imm == .simd_v128) {
                        cand_bits = instr.imm.simd_v128.bits;
                        is_vec = true;
                    }
                },
                else => {},
            }
        }
        if (cand_bits) |bits| {
            const loop_mult: u32 = if (loop_depth > 0) @as(u32, 16) << @intCast(@min(loop_depth - 1, 3)) else 1;
            const cost: u32 = if (isCheapScalarOrVecConst(bits, is_vec, is_f64)) 1 else 4;
            const add_score = loop_mult * cost;
            var found = false;
            for (cands[0..cand_len]) |*c| {
                if (c.bits == bits) {
                    c.score +|= add_score;
                    found = true;
                    break;
                }
            }
            if (!found and cand_len < cands.len) {
                cands[cand_len] = .{ .bits = bits, .score = add_score };
                cand_len += 1;
            }
        }
    }

    var out = HoistedVConsts{};
    // Pick up to 4 highest-scoring constants with score >= 8 (any loop use, or >=2 expensive uses).
    var picked: [24]bool = @splat(false);
    while (out.count < 4) {
        var best_idx: ?usize = null;
        var best_score: u32 = 7;
        for (cands[0..cand_len], 0..) |c, idx| {
            if (!picked[idx] and c.score > best_score) {
                best_score = c.score;
                best_idx = idx;
            }
        }
        const bi = best_idx orelse break;
        picked[bi] = true;
        out.values[out.count] = cands[bi].bits;
        out.count += 1;
    }
    return out;
}

const LocalLoc = union(enum) {
    gpr: u5, // callee-saved x21..x26
    fpr: u5, // callee-saved d8..d15
    vpr: u5, // leaf-kernel q16..q23
    frame: u32, // [x20 + local_idx * slot_stride]
};

const VItem = union(enum) {
    const_u64: u64,
    /// Lazy alias of pinned integer local `local_idx` in GPR `x21..x26`.
    local_reg: u32,
    /// Lazy alias of pinned float local `local_idx` in FPR `d8..d15`.
    flocal_reg: u32,
    /// Lazy alias of pinned v128 local `local_idx` in VPR `q16..q23`.
    vlocal_reg: u32,
    /// Allocated integer scratch register from `scratch_pool`.
    reg: u5,
    /// Allocated FP scratch register from `fscratch_pool` (f32 has upper 32 bits zero).
    freg: u5,
    /// Allocated 128-bit vector scratch register from `vscratch_pool` (`q0..q7`).
    vreg: u5,
    /// Hoisted read-only 128-bit vector constant in `q24..q27` (never freed or overwritten).
    vconst_reg: u5,
    /// Value residing in frame slot `total_locals + slot`.
    spill: u32,
    /// 128-bit `v128` value residing in frame slot `total_locals + slot`.
    vspill: u32,
};

const BlockKind = enum { function, block, loop, if_ };

const ControlFrame = struct {
    kind: BlockKind,
    param_count: u32,
    result_count: u32,
    param_types: []const types.ValType = &.{},
    result_types: []const types.ValType = &.{},
    base_sp: u32,
    loop_start: usize = 0,
    if_false_branch: ?usize = null,
    if_false_is_cond: bool = false,
    else_skip_branch: ?usize = null,
    end_branches: std.ArrayListUnmanaged(usize) = .empty,
    outer_unreachable: bool = false,
    is_unreachable: bool = false,

    fn branchArity(self: *const ControlFrame) u32 {
        return if (self.kind == .loop) self.param_count else self.result_count;
    }

    fn deinit(self: *ControlFrame, alloc: std.mem.Allocator) void {
        self.end_branches.deinit(alloc);
    }
};

const TrapBranch = struct {
    at: usize,
    kind: enum { unconditional, condition, compare },
    code: TrapCode,
};

const CheckpointStub = struct {
    at: usize,
    resume_target: usize,
};

/// Whether the live host AArch64 CPU guarantees ARMv8.1-A LSE single-instruction
/// atomics (`LDADDAL`/`LDCLRAL`/`LDEORAL`/`LDSETAL`/`SWPAL`/`CASAL`). Every
/// Apple Silicon (`darwin_aarch64`) host unconditionally supports LSE.
pub const host_has_lse: bool = builtin.cpu.arch == .aarch64 and
    (builtin.os.tag == .macos or std.Target.aarch64.featureSetHas(builtin.cpu.features, .lse));

/// Whether the live host AArch64 CPU guarantees ARMv8.2-A DotProd (`SDOT`/`UDOT`).
/// Every Apple Silicon (`darwin_aarch64`) host unconditionally supports DotProd.
pub const host_has_dotprod: bool = builtin.cpu.arch == .aarch64 and
    (builtin.os.tag == .macos or std.Target.aarch64.featureSetHas(builtin.cpu.features, .dotprod));

const OptCompiler = struct {
    allocator: std.mem.Allocator,
    mod: *const types.Module,
    def_idx: u32,
    asm_: Assembler,
    param_count: u32,
    result_count: u32,
    total_locals: u32,
    local_locs: []LocalLoc,
    pinned_gpr_count: u32,
    pinned_fpr_count: u32,
    pinned_vpr_count: u32,
    has_v128: bool,
    slot_stride: u32,
    uses_mem0: bool,
    mem0_shared: bool,
    frame_slots: u32,
    has_calls: bool,
    has_lse: bool = false,
    has_dotprod: bool = false,
    has_loops: bool = false,
    hoisted_vconsts: [4]u128 = .{ 0, 0, 0, 0 },
    hoisted_vconst_count: u3 = 0,
    body_start_offset: usize = 0,

    vstack: std.ArrayListUnmanaged(VItem) = .empty,
    reg_used: u32 = 0,
    freg_used: u32 = 0,
    control: std.ArrayListUnmanaged(ControlFrame) = .empty,
    trap_branches: std.ArrayListUnmanaged(TrapBranch) = .empty,
    checkpoint_stubs: std.ArrayListUnmanaged(CheckpointStub) = .empty,
    return_branches: std.ArrayListUnmanaged(usize) = .empty,
    shared_epilogue_branches: std.ArrayListUnmanaged(usize) = .empty,
    shared_epilogue_uncond_branches: std.ArrayListUnmanaged(usize) = .empty,
    /// Callee-saved GPR pairs above (x19, x20) and FP pairs (d8..d15):
    save_pair_21_22: bool = false,
    save_pair_23_24: bool = false,
    save_pair_25_26: bool = false,
    save_pair_27_28: bool = false,
    save_fpair_8_9: bool = false,
    save_fpair_10_11: bool = false,
    save_fpair_12_13: bool = false,
    save_fpair_14_15: bool = false,

    fn deinit(self: *OptCompiler) void {
        for (self.control.items) |*f| f.deinit(self.allocator);
        self.control.deinit(self.allocator);
        self.vstack.deinit(self.allocator);
        self.trap_branches.deinit(self.allocator);
        self.checkpoint_stubs.deinit(self.allocator);
        self.return_branches.deinit(self.allocator);
        self.shared_epilogue_branches.deinit(self.allocator);
        self.shared_epilogue_uncond_branches.deinit(self.allocator);
        self.asm_.deinit();
    }

    pub inline fn emit32(self: *OptCompiler, inst: u32) OptError!void {
        if (self.asm_.offset >= max_code_bytes) return error.CodeTooLarge;
        try self.asm_.emit32(inst);
    }

    pub fn findHoistedVConst(self: *const OptCompiler, bits: u128) ?u5 {
        var i: u3 = 0;
        while (i < self.hoisted_vconst_count) : (i += 1) {
            if (self.hoisted_vconsts[i] == bits) return @as(u5, 24) + i;
        }
        return null;
    }

    pub inline fn pinnedGpr(self: *const OptCompiler, local_idx: u32) u5 {
        return self.local_locs[local_idx].gpr;
    }

    pub inline fn pinnedFpr(self: *const OptCompiler, local_idx: u32) u5 {
        return self.local_locs[local_idx].fpr;
    }

    pub inline fn pinnedVpr(self: *const OptCompiler, local_idx: u32) u5 {
        return self.local_locs[local_idx].vpr;
    }

    fn slotByteOffset(self: *const OptCompiler, slot_idx: u32) OptError!u15 {
        const off = @as(usize, slot_idx) * self.slot_stride;
        if (off > 32760) return error.FrameTooLarge;
        return @intCast(off);
    }

    fn loadFrameSlot(self: *OptCompiler, rd: u5, slot_idx: u32) OptError!void {
        const off = try self.slotByteOffset(slot_idx);
        self.asm_.load64(rd, 20, off) catch return error.FrameTooLarge;
    }

    fn storeFrameSlot(self: *OptCompiler, rs: u5, slot_idx: u32) OptError!void {
        const off = try self.slotByteOffset(slot_idx);
        self.asm_.store64(rs, 20, off) catch return error.FrameTooLarge;
    }

    fn loadFrameFloat64(self: *OptCompiler, fd: u5, slot_idx: u32) OptError!void {
        const off = try self.slotByteOffset(slot_idx);
        self.asm_.loadFloat64(fd, 20, off) catch return error.FrameTooLarge;
    }

    fn storeFrameFloat64(self: *OptCompiler, fs: u5, slot_idx: u32) OptError!void {
        const off = try self.slotByteOffset(slot_idx);
        self.asm_.storeFloat64(fs, 20, off) catch return error.FrameTooLarge;
    }

    fn loadFrameVec128(self: *OptCompiler, vd: u5, slot_idx: u32) OptError!void {
        std.debug.assert(self.has_v128);
        if (slot_idx > 4095) return error.FrameTooLarge;
        // LDR Qt, [X20, #(slot_idx * 16)]
        try self.emit32(@as(u32, 0x3dc0_0000) | (@as(u32, slot_idx) << 10) | (20 << 5) | vd);
    }

    fn storeFrameVec128(self: *OptCompiler, vs: u5, slot_idx: u32) OptError!void {
        std.debug.assert(self.has_v128);
        if (slot_idx > 4095) return error.FrameTooLarge;
        // STR Qt, [X20, #(slot_idx * 16)]
        try self.emit32(@as(u32, 0x3d80_0000) | (@as(u32, slot_idx) << 10) | (20 << 5) | vs);
    }

    fn emitFmovSFromW(self: *OptCompiler, fd: u5, rn: u5) OptError!void {
        try self.emit32(0x1e27_0000 | (@as(u32, rn) << 5) | fd);
    }

    fn emitFmovWFromS(self: *OptCompiler, rd: u5, fn_: u5) OptError!void {
        try self.emit32(0x1e26_0000 | (@as(u32, fn_) << 5) | rd);
    }

    fn emitFmovD(self: *OptCompiler, fd: u5, fn_: u5) OptError!void {
        try self.emit32(0x1e60_4000 | (@as(u32, fn_) << 5) | fd);
    }

    fn emitFcmp32(self: *OptCompiler, fn_: u5, fm: u5) OptError!void {
        try self.emit32(0x1e20_2000 | (@as(u32, fm) << 16) | (@as(u32, fn_) << 5));
    }

    fn emitFcsel64(self: *OptCompiler, fd: u5, fn_: u5, fm: u5, cond: Condition) OptError!void {
        try self.emit32(0x1e60_0c00 | (@as(u32, fm) << 16) | (@as(u32, @intFromEnum(cond)) << 12) | (@as(u32, fn_) << 5) | fd);
    }

    fn loadCtxU32(self: *OptCompiler, wt: u5, byte_off: u14) OptError!void {
        try self.emit32(0xb940_0000 | (@as(u32, byte_off >> 2) << 10) | (19 << 5) | wt);
    }

    fn storeCtxU32(self: *OptCompiler, wt: u5, byte_off: u14) OptError!void {
        try self.emit32(0xb900_0000 | (@as(u32, byte_off >> 2) << 10) | (19 << 5) | wt);
    }

    inline fn isScratch(r: u5) bool {
        return (scratch_mask_all & (@as(u32, 1) << r)) != 0;
    }

    inline fn isFScratch(r: u5) bool {
        return (fscratch_mask_all & (@as(u32, 1) << r)) != 0;
    }

    pub fn freeReg(self: *OptCompiler, r: u5) void {
        if (isScratch(r)) self.reg_used &= ~(@as(u32, 1) << r);
    }

    pub fn freeFReg(self: *OptCompiler, r: u5) void {
        if (isFScratch(r)) self.freg_used &= ~(@as(u32, 1) << r);
    }

    pub fn allocReg(self: *OptCompiler) OptError!u5 {
        for (scratch_pool) |r| {
            const bit = @as(u32, 1) << r;
            if ((self.reg_used & bit) == 0) {
                self.reg_used |= bit;
                return r;
            }
        }
        for (self.vstack.items, 0..) |*item, idx| {
            if (item.* == .reg) {
                const r = item.reg;
                try self.storeFrameSlot(r, self.total_locals + @as(u32, @intCast(idx)));
                item.* = .{ .spill = @intCast(idx) };
                return r;
            }
        }
        return error.FrameTooLarge;
    }

    pub fn allocFReg(self: *OptCompiler) OptError!u5 {
        const pool: []const u5 = if (self.has_v128) &vscratch_pool else &fscratch_pool;
        for (pool) |r| {
            const bit = @as(u32, 1) << r;
            if ((self.freg_used & bit) == 0) {
                self.freg_used |= bit;
                return r;
            }
        }
        for (self.vstack.items, 0..) |*item, idx| {
            if (item.* == .freg) {
                const r = item.freg;
                try self.storeFrameFloat64(r, self.total_locals + @as(u32, @intCast(idx)));
                item.* = .{ .spill = @intCast(idx) };
                return r;
            } else if (item.* == .vreg) {
                const r = item.vreg;
                try self.storeFrameVec128(r, self.total_locals + @as(u32, @intCast(idx)));
                item.* = .{ .vspill = @intCast(idx) };
                return r;
            }
        }
        return error.FrameTooLarge;
    }

    pub fn allocVReg(self: *OptCompiler) OptError!u5 {
        for (vscratch_pool) |r| {
            const bit = @as(u32, 1) << r;
            if ((self.freg_used & bit) == 0) {
                self.freg_used |= bit;
                return r;
            }
        }
        for (self.vstack.items, 0..) |*item, idx| {
            if (item.* == .vreg) {
                const r = item.vreg;
                try self.storeFrameVec128(r, self.total_locals + @as(u32, @intCast(idx)));
                item.* = .{ .vspill = @intCast(idx) };
                return r;
            } else if (item.* == .freg) {
                const r = item.freg;
                try self.storeFrameFloat64(r, self.total_locals + @as(u32, @intCast(idx)));
                item.* = .{ .spill = @intCast(idx) };
                return r;
            }
        }
        return error.FrameTooLarge;
    }

    pub fn emitZeroExt32(self: *OptCompiler, rd: u5, rn: u5) OptError!void {
        try self.emit32(0x2a00_03e0 | (@as(u32, rn) << 16) | rd);
    }

    fn emitCmp32(self: *OptCompiler, rn: u5, rm: u5) OptError!void {
        try self.emit32(0x6b00_001f | (@as(u32, rm) << 16) | (@as(u32, rn) << 5));
    }

    fn emitCsel64(self: *OptCompiler, rd: u5, rn: u5, rm: u5, cond: Condition) OptError!void {
        try self.emit32(0x9a80_0000 | (@as(u32, rm) << 16) | (@as(u32, @intFromEnum(cond)) << 12) | (@as(u32, rn) << 5) | rd);
    }

    pub fn emitTrap(self: *OptCompiler, code: TrapCode) OptError!void {
        const at = try self.asm_.branchPlaceholder();
        try self.trap_branches.append(self.allocator, .{ .at = at, .kind = .unconditional, .code = code });
    }

    pub fn emitTrapIfCond(self: *OptCompiler, cond: Condition, code: TrapCode) OptError!void {
        const at = try self.asm_.branchConditionPlaceholder(cond);
        try self.trap_branches.append(self.allocator, .{ .at = at, .kind = .condition, .code = code });
    }

    fn emitTrapIfZero32(self: *OptCompiler, rt: u5, code: TrapCode) OptError!void {
        const at = try self.asm_.branchZero32Placeholder(rt);
        try self.trap_branches.append(self.allocator, .{ .at = at, .kind = .compare, .code = code });
    }

    fn emitTrapIfZero64(self: *OptCompiler, rt: u5, code: TrapCode) OptError!void {
        const at = try self.asm_.branchZero64Placeholder(rt);
        try self.trap_branches.append(self.allocator, .{ .at = at, .kind = .compare, .code = code });
    }

    /// Out-of-line checkpoint check: hot path is 2 instructions (`LDR; CBNZ`)
    /// with 0 taken branches and 0 cold code polluting the hot loop I-cache.
    fn emitCheckpointCheck(self: *OptCompiler) OptError!void {
        std.debug.assert(self.reg_used == 0 and self.freg_used == 0);
        self.asm_.load64(9, 19, @offsetOf(RuntimeContext, "checkpoint_fn")) catch return error.FrameTooLarge;
        const at = try self.asm_.branchNotZero64Placeholder(9);
        const resume_pos = self.asm_.position();
        try self.checkpoint_stubs.append(self.allocator, .{ .at = at, .resume_target = resume_pos });
    }

    /// Out-of-line loop back-edge checkpoint + branch: hot path is 3
    /// instructions (`LDR; CBNZ cold_stub; B loop_start`) with only 1 taken
    /// branch per iteration instead of 2 taken branches + ~18 inline cold ops.
    fn emitLoopBackEdge(self: *OptCompiler, loop_start: usize) OptError!void {
        std.debug.assert(self.reg_used == 0 and self.freg_used == 0);
        self.asm_.load64(9, 19, @offsetOf(RuntimeContext, "checkpoint_fn")) catch return error.FrameTooLarge;
        const at = try self.asm_.branchNotZero64Placeholder(9);
        try self.checkpoint_stubs.append(self.allocator, .{ .at = at, .resume_target = loop_start });
        const br_at = try self.asm_.branchPlaceholder();
        self.asm_.patchBranch(br_at, loop_start) catch return error.CodeTooLarge;
    }

    /// Reload cached `mem0_base` (`x27`) and `mem0_len` (`x28`) after any host
    /// call or blocking wait that may allow a peer thread to grow/relocate
    /// unshared linear memory 0.
    pub fn emitReloadMem0(self: *OptCompiler) OptError!void {
        if (!self.uses_mem0 or self.mem0_shared) return;
        self.asm_.load64(27, 19, @offsetOf(RuntimeContext, "mem0_base")) catch return error.FrameTooLarge;
        self.asm_.load64(28, 19, @offsetOf(RuntimeContext, "mem0_len")) catch return error.FrameTooLarge;
    }

    /// Emit one shared cold checkpoint handler + 2-instruction per-site stubs
    /// before the trap stubs so `.interrupted` shares the cold trap table.
    fn emitCheckpointColdTail(self: *OptCompiler) OptError!void {
        if (self.checkpoint_stubs.items.len == 0) return;
        const helper_pos = self.asm_.position();
        try self.loadCtxU32(10, @offsetOf(RuntimeContext, "checkpoint_countdown"));
        try self.asm_.subtractImmediate32(10, 10, 1);
        try self.storeCtxU32(10, @offsetOf(RuntimeContext, "checkpoint_countdown"));
        const skip_call = try self.asm_.branchNotZero32Placeholder(10);
        // Preserve caller-saved pinned v128 locals (q16..q23), hoisted constants (q24..q27),
        // and resume PC (x14) across C callback.
        const save_q16_17 = self.pinned_vpr_count >= 1;
        const save_q18_19 = self.pinned_vpr_count >= 3;
        const save_q20_21 = self.pinned_vpr_count >= 5;
        const save_q22_23 = self.pinned_vpr_count >= 7;
        const save_q24_25 = self.hoisted_vconst_count >= 1;
        const save_q26_27 = self.hoisted_vconst_count >= 3;
        if (save_q16_17) try self.emit32(@as(u32, 0xadbf_03e0) | (17 << 10) | 16); // STP Q16, Q17, [SP, #-32]!
        if (save_q18_19) try self.emit32(@as(u32, 0xadbf_03e0) | (19 << 10) | 18);
        if (save_q20_21) try self.emit32(@as(u32, 0xadbf_03e0) | (21 << 10) | 20);
        if (save_q22_23) try self.emit32(@as(u32, 0xadbf_03e0) | (23 << 10) | 22);
        if (save_q24_25) try self.emit32(@as(u32, 0xadbf_03e0) | (25 << 10) | 24); // STP Q24, Q25, [SP, #-32]!
        if (save_q26_27) try self.emit32(@as(u32, 0xadbf_03e0) | (27 << 10) | 26); // STP Q26, Q27, [SP, #-32]!
        try self.asm_.pushPair(14, 15);
        try self.asm_.movImmediate32(10, 256);
        try self.storeCtxU32(10, @offsetOf(RuntimeContext, "checkpoint_countdown"));
        self.asm_.load64(0, 19, @offsetOf(RuntimeContext, "checkpoint_ctx")) catch return error.FrameTooLarge;
        try self.asm_.branchLinkRegister(9);
        try self.asm_.popPair(14, 15);
        if (save_q26_27) try self.emit32(@as(u32, 0xacc1_03e0) | (27 << 10) | 26); // LDP Q26, Q27, [SP], #32
        if (save_q24_25) try self.emit32(@as(u32, 0xacc1_03e0) | (25 << 10) | 24); // LDP Q24, Q25, [SP], #32
        if (save_q22_23) try self.emit32(@as(u32, 0xacc1_03e0) | (23 << 10) | 22); // LDP Q22, Q23, [SP], #32
        if (save_q20_21) try self.emit32(@as(u32, 0xacc1_03e0) | (21 << 10) | 20);
        if (save_q18_19) try self.emit32(@as(u32, 0xacc1_03e0) | (19 << 10) | 18);
        if (save_q16_17) try self.emit32(@as(u32, 0xacc1_03e0) | (17 << 10) | 16);
        try self.asm_.compareImmediate32(0, 0);
        try self.emitTrapIfCond(.ne, .interrupted);
        // Refresh cached mem0_base/len in case a peer thread grew and relocated
        // unshared linear memory while this thread paused at the checkpoint.
        if (self.uses_mem0 and !self.mem0_shared) {
            self.asm_.load64(27, 19, @offsetOf(RuntimeContext, "mem0_base")) catch return error.FrameTooLarge;
            self.asm_.load64(28, 19, @offsetOf(RuntimeContext, "mem0_len")) catch return error.FrameTooLarge;
        }
        const done_pos = self.asm_.position();
        self.asm_.patchCompareBranch(skip_call, done_pos) catch return error.CodeTooLarge;
        try self.emit32(0xd61f_0000 | (14 << 5)); // BR X14

        for (self.checkpoint_stubs.items) |stub| {
            const stub_pos = self.asm_.position();
            self.asm_.patchCompareBranch(stub.at, stub_pos) catch return error.CodeTooLarge;
            // ADR X14, stub.resume_target
            const delta: isize = @as(isize, @intCast(stub.resume_target)) - @as(isize, @intCast(stub_pos));
            const imm21 = std.math.cast(i21, delta) orelse return error.CodeTooLarge;
            const bits: u21 = @bitCast(imm21);
            const immlo: u32 = bits & 0x3;
            const immhi: u32 = bits >> 2;
            try self.emit32(0x1000_0000 | (immlo << 29) | (immhi << 5) | 14);
            const br_at = try self.asm_.branchPlaceholder();
            self.asm_.patchBranch(br_at, helper_pos) catch return error.CodeTooLarge;
        }
    }

    /// Ensure no item on `vstack` lazily references pinned local `local_idx`
    /// before overwriting its register.
    fn materializeLocalAliases(self: *OptCompiler, local_idx: u32) OptError!void {
        for (self.vstack.items) |*item| {
            if (item.* == .local_reg and item.local_reg == local_idx) {
                const r = try self.allocReg();
                try self.asm_.moveRegister64(r, self.pinnedGpr(local_idx));
                item.* = .{ .reg = r };
            } else if (item.* == .flocal_reg and item.flocal_reg == local_idx) {
                const fr = try self.allocFReg();
                try self.emitFmovD(fr, self.pinnedFpr(local_idx));
                item.* = .{ .freg = fr };
            } else if (item.* == .vlocal_reg and item.vlocal_reg == local_idx) {
                const vr = try self.allocVReg();
                try opt_simd.emitMovVec(self, vr, self.pinnedVpr(local_idx));
                item.* = .{ .vreg = vr };
            }
        }
    }

    /// Materialize any `VItem` into a readable GPR (`owned == true` -> caller calls `freeReg`).
    pub fn materializeRead(self: *OptCompiler, item: VItem) OptError!struct { reg: u5, owned: bool } {
        return switch (item) {
            .reg => |r| .{ .reg = r, .owned = true },
            .local_reg => |idx| .{ .reg = self.pinnedGpr(idx), .owned = false },
            .freg => |fr| blk: {
                const r = try self.allocReg();
                try self.asm_.moveRegisterFromFloat64(r, fr);
                self.freeFReg(fr);
                break :blk .{ .reg = r, .owned = true };
            },
            .flocal_reg => |idx| blk: {
                const r = try self.allocReg();
                try self.asm_.moveRegisterFromFloat64(r, self.pinnedFpr(idx));
                break :blk .{ .reg = r, .owned = true };
            },
            .vreg, .vlocal_reg, .vconst_reg, .vspill => return error.Ineligible,
            .const_u64 => |val| blk: {
                const r = try self.allocReg();
                try self.asm_.movImmediate64(r, val);
                break :blk .{ .reg = r, .owned = true };
            },
            .spill => |slot| blk: {
                const r = try self.allocReg();
                try self.loadFrameSlot(r, self.total_locals + slot);
                break :blk .{ .reg = r, .owned = true };
            },
        };
    }

    const ReadReg = struct { reg: u5, owned: bool };

    /// Materialize any `VItem` into a readable FPR (`owned == true` -> caller calls `freeFReg`).
    fn materializeReadFloat(self: *OptCompiler, item: VItem) OptError!ReadReg {
        return self.materializeReadFloatTyped(item, null);
    }

    fn materializeReadFloatTyped(self: *OptCompiler, item: VItem, is_f64: ?bool) OptError!ReadReg {
        return switch (item) {
            .freg => |fr| .{ .reg = fr, .owned = true },
            .flocal_reg => |idx| .{ .reg = self.pinnedFpr(idx), .owned = false },
            .reg => |r| blk: {
                const fr = try self.allocFReg();
                try self.asm_.moveFloatFromRegister64(fr, r);
                self.freeReg(r);
                break :blk .{ .reg = fr, .owned = true };
            },
            .local_reg => |idx| blk: {
                const fr = try self.allocFReg();
                try self.asm_.moveFloatFromRegister64(fr, self.pinnedGpr(idx));
                break :blk .{ .reg = fr, .owned = true };
            },
            .vreg, .vlocal_reg, .vconst_reg, .vspill => return error.Ineligible,
            .const_u64 => |val| blk: {
                if (self.findHoistedVConst(@as(u128, val))) |vr| {
                    break :blk .{ .reg = vr, .owned = false };
                }
                const fr = try self.allocFReg();
                if (val == 0) {
                    try self.emit32(@as(u32, 0x9e67_03e0) | fr);
                } else if (is_f64 == false) {
                    if (opt_simd.encodeFmovImm8F32(@truncate(val))) |imm8| {
                        try self.emit32(@as(u32, 0x1e20_1000) | (@as(u32, imm8) << 13) | fr); // FMOV Sd, #imm8
                    } else {
                        try self.asm_.movImmediate64(9, @as(u32, @truncate(val)));
                        try self.emitFmovSFromW(fr, 9);
                    }
                } else if (is_f64 == true) {
                    if (opt_simd.encodeFmovImm8F64(val)) |imm8| {
                        try self.emit32(@as(u32, 0x1e60_1000) | (@as(u32, imm8) << 13) | fr); // FMOV Dd, #imm8
                    } else {
                        try self.asm_.movImmediate64(9, val);
                        try self.asm_.moveFloatFromRegister64(fr, 9);
                    }
                } else {
                    try self.asm_.movImmediate64(9, val);
                    try self.asm_.moveFloatFromRegister64(fr, 9);
                }
                break :blk .{ .reg = fr, .owned = true };
            },
            .spill => |slot| blk: {
                const fr = try self.allocFReg();
                try self.loadFrameFloat64(fr, self.total_locals + slot);
                break :blk .{ .reg = fr, .owned = true };
            },
        };
    }

    /// Materialize a `v128` `VItem` into a readable 128-bit V-register (`owned == true` -> caller calls `freeFReg`).
    pub fn materializeReadVec(self: *OptCompiler, item: VItem) OptError!struct { reg: u5, owned: bool } {
        return switch (item) {
            .vreg => |vr| .{ .reg = vr, .owned = true },
            .vlocal_reg => |idx| .{ .reg = self.pinnedVpr(idx), .owned = false },
            .vconst_reg => |vr| .{ .reg = vr, .owned = false },
            .vspill, .spill => |slot| blk: {
                const vr = try self.allocVReg();
                try self.loadFrameVec128(vr, self.total_locals + slot);
                break :blk .{ .reg = vr, .owned = true };
            },
            else => return error.Ineligible,
        };
    }

    /// Materialize a `v128` `VItem` into a specific target V-register `dst`, releasing owned scratch reg.
    fn materializeIntoVec(self: *OptCompiler, item: VItem, dst: u5) OptError!void {
        switch (item) {
            .vreg => |vr| {
                try opt_simd.emitMovVec(self, dst, vr);
                self.freeFReg(vr);
            },
            .vlocal_reg => |idx| try opt_simd.emitMovVec(self, dst, self.pinnedVpr(idx)),
            .vconst_reg => |vr| try opt_simd.emitMovVec(self, dst, vr),
            .vspill, .spill => |slot| try self.loadFrameVec128(dst, self.total_locals + slot),
            else => return error.Ineligible,
        }
    }

    /// Materialize any scalar `VItem` into a specific target GPR `dst`, releasing owned scratch reg.
    pub fn materializeInto(self: *OptCompiler, item: VItem, dst: u5) OptError!void {
        switch (item) {
            .reg => |r| {
                if (r != dst) try self.asm_.moveRegister64(dst, r);
                self.freeReg(r);
            },
            .local_reg => |idx| {
                const src = self.pinnedGpr(idx);
                if (src != dst) try self.asm_.moveRegister64(dst, src);
            },
            .freg => |fr| {
                try self.asm_.moveRegisterFromFloat64(dst, fr);
                self.freeFReg(fr);
            },
            .flocal_reg => |idx| {
                try self.asm_.moveRegisterFromFloat64(dst, self.pinnedFpr(idx));
            },
            .vreg, .vlocal_reg, .vconst_reg, .vspill => return error.Ineligible,
            .const_u64 => |val| try self.asm_.movImmediate64(dst, val),
            .spill => |slot| try self.loadFrameSlot(dst, self.total_locals + slot),
        }
    }

    /// Materialize any scalar `VItem` into a specific target FPR `dst`, releasing owned scratch reg.
    fn materializeIntoFloat(self: *OptCompiler, item: VItem, dst: u5) OptError!void {
        switch (item) {
            .freg => |fr| {
                if (fr != dst) try self.emitFmovD(dst, fr);
                self.freeFReg(fr);
            },
            .flocal_reg => |idx| {
                const src = self.pinnedFpr(idx);
                if (src != dst) try self.emitFmovD(dst, src);
            },
            .reg => |r| {
                try self.asm_.moveFloatFromRegister64(dst, r);
                self.freeReg(r);
            },
            .local_reg => |idx| {
                try self.asm_.moveFloatFromRegister64(dst, self.pinnedGpr(idx));
            },
            .vreg, .vlocal_reg, .vconst_reg, .vspill => return error.Ineligible,
            .const_u64 => |val| {
                if (self.findHoistedVConst(@as(u128, val))) |vr| {
                    try self.emitFmovD(dst, vr);
                } else if (val == 0) {
                    try self.emit32(@as(u32, 0x9e67_03e0) | dst);
                } else {
                    try self.asm_.movImmediate64(9, val);
                    try self.asm_.moveFloatFromRegister64(dst, 9);
                }
            },
            .spill => |slot| try self.loadFrameFloat64(dst, self.total_locals + slot),
        }
    }

    fn isVecItem(item: VItem) bool {
        return switch (item) {
            .vreg, .vlocal_reg, .vconst_reg, .vspill => true,
            else => false,
        };
    }

    /// Store any `VItem` (scalar or 128-bit `v128`) into frame slot `dst_slot`,
    /// preserving all 128 bits for `.vspill` moves (and `.spill` when `has_v128`).
    fn storeItemToSlot(self: *OptCompiler, item: VItem, dst_slot: u32) OptError!void {
        switch (item) {
            .vspill => |s| {
                const src_slot = self.total_locals + s;
                if (src_slot != dst_slot) {
                    try self.loadFrameVec128(28, src_slot);
                    try self.storeFrameVec128(28, dst_slot);
                }
            },
            .spill => |s| {
                const src_slot = self.total_locals + s;
                if (src_slot != dst_slot) {
                    if (self.has_v128) {
                        try self.loadFrameVec128(28, src_slot);
                        try self.storeFrameVec128(28, dst_slot);
                    } else {
                        try self.loadFrameSlot(9, src_slot);
                        try self.storeFrameSlot(9, dst_slot);
                    }
                }
            },
            .reg => |r| {
                try self.storeFrameSlot(r, dst_slot);
                self.freeReg(r);
            },
            .local_reg => |lidx| try self.storeFrameSlot(self.pinnedGpr(lidx), dst_slot),
            .freg => |fr| {
                try self.storeFrameFloat64(fr, dst_slot);
                self.freeFReg(fr);
            },
            .flocal_reg => |lidx| try self.storeFrameFloat64(self.pinnedFpr(lidx), dst_slot),
            .vreg => |vr| {
                try self.storeFrameVec128(vr, dst_slot);
                self.freeFReg(vr);
            },
            .vlocal_reg => |lidx| try self.storeFrameVec128(self.pinnedVpr(lidx), dst_slot),
            .vconst_reg => |vr| try self.storeFrameVec128(vr, dst_slot),
            .const_u64 => |val| {
                try self.asm_.movImmediate64(9, val);
                try self.storeFrameSlot(9, dst_slot);
            },
        }
    }

    /// Flush all items in `vstack[0..count]` to their canonical frame slots
    /// `[total_locals + i]` and release their scratch registers.
    pub fn flushPrefix(self: *OptCompiler, count: usize) OptError!void {
        for (self.vstack.items[0..count], 0..) |*item, i| {
            const slot: u32 = @intCast(i);
            const is_vec = isVecItem(item.*);
            if ((item.* == .spill and item.spill == slot) or (item.* == .vspill and item.vspill == slot)) continue;
            try self.storeItemToSlot(item.*, self.total_locals + slot);
            item.* = if (is_vec) .{ .vspill = slot } else .{ .spill = slot };
        }
    }

    fn flushAll(self: *OptCompiler) OptError!void {
        try self.flushPrefix(self.vstack.items.len);
        std.debug.assert(self.reg_used == 0 and self.freg_used == 0);
    }

    fn clearVStackToSpills(self: *OptCompiler, base_sp: u32, trailing_types: []const types.ValType) OptError!void {
        self.reg_used = 0;
        self.freg_used = 0;
        const prev_len = self.vstack.items.len;
        const keep_len = @min(base_sp, prev_len);
        for (self.vstack.items[0..keep_len], 0..) |*item, i| {
            const slot: u32 = @intCast(i);
            item.* = if (isVecItem(item.*)) .{ .vspill = slot } else .{ .spill = slot };
        }
        self.vstack.items.len = keep_len;
        var i: u32 = @intCast(keep_len);
        while (i < base_sp) : (i += 1) {
            try self.vstack.append(self.allocator, .{ .spill = i });
        }
        for (trailing_types, 0..) |vt, ti| {
            const slot: u32 = base_sp + @as(u32, @intCast(ti));
            try self.vstack.append(self.allocator, if (vt == .v128) .{ .vspill = slot } else .{ .spill = slot });
        }
    }

    pub fn pushItem(self: *OptCompiler, item: VItem) OptError!void {
        if (self.total_locals + self.vstack.items.len >= self.frame_slots) return error.FrameTooLarge;
        try self.vstack.append(self.allocator, item);
    }

    pub fn popItem(self: *OptCompiler) VItem {
        return self.vstack.pop().?;
    }

    fn currentFrame(self: *OptCompiler) *ControlFrame {
        return &self.control.items[self.control.items.len - 1];
    }

    fn emitBranchValuesAndJump(self: *OptCompiler, depth: u32) OptError!void {
        std.debug.assert(depth < self.control.items.len);
        const target_idx = self.control.items.len - 1 - depth;
        const target = &self.control.items[target_idx];
        const arity = target.branchArity();
        const cur_sp: u32 = @intCast(self.vstack.items.len);

        if (target.kind == .function) {
            var i: u32 = 0;
            while (i < arity) : (i += 1) {
                const item = self.vstack.items[cur_sp - arity + i];
                try self.storeItemToSlot(item, i);
            }
            const br_at = try self.asm_.branchPlaceholder();
            try self.return_branches.append(self.allocator, br_at);
            return;
        }
        // Copy top `arity` values to `target.base_sp .. target.base_sp + arity` as spilled frame slots.
        // Because `target.base_sp <= cur_sp - arity`, low-to-high is overlap-safe.
        var i: u32 = 0;
        while (i < arity) : (i += 1) {
            const item = self.vstack.items[cur_sp - arity + i];
            const dst_slot = self.total_locals + target.base_sp + i;
            if ((item == .spill and item.spill == target.base_sp + i) or
                (item == .vspill and item.vspill == target.base_sp + i)) continue;
            try self.storeItemToSlot(item, dst_slot);
        }
        if (target.kind == .loop) {
            // Release all live regs before checkpoint check (we are unconditionally jumping!).
            self.reg_used = 0;
            self.freg_used = 0;
            try self.emitLoopBackEdge(target.loop_start);
        } else {
            const br_at = try self.asm_.branchPlaceholder();
            try self.control.items[target_idx].end_branches.append(self.allocator, br_at);
        }
    }

    /// Emit `CMP` for a binary comparison (or `CMP #0` for `eqz`), returning the
    /// AArch64 `Condition` that is TRUE when the Wasm comparison is true.
    fn emitCompareFlags(self: *OptCompiler, cmp_op: types.Op) OptError!Condition {
        const arity = compareArity(cmp_op);
        const b_item: VItem = if (arity == 2) self.popItem() else .{ .const_u64 = 0 };
        const a_item = self.popItem();
        return self.emitCompareFlagsFromItems(cmp_op, a_item, b_item);
    }

    fn emitCompareFlagsFromItems(self: *OptCompiler, cmp_op: types.Op, a_in: VItem, b_in: VItem) OptError!Condition {
        switch (cmp_op) {
            .i32_eqz => {
                const ar = try self.materializeRead(a_in);
                defer if (ar.owned) self.freeReg(ar.reg);
                try self.asm_.compareImmediate32(ar.reg, 0);
                return .eq;
            },
            .i64_eqz => {
                const ar = try self.materializeRead(a_in);
                defer if (ar.owned) self.freeReg(ar.reg);
                try self.asm_.compareImmediate64(ar.reg, 0);
                return .eq;
            },
            .i32_eq, .i32_ne, .i32_lt_s, .i32_lt_u, .i32_gt_s, .i32_gt_u, .i32_le_s, .i32_le_u, .i32_ge_s, .i32_ge_u => {
                var b = b_in;
                var a = a_in;
                var eff_op = cmp_op;
                if (a == .const_u64 and b != .const_u64) {
                    const tmp = a;
                    a = b;
                    b = tmp;
                    eff_op = switch (cmp_op) {
                        .i32_eq => .i32_eq,
                        .i32_ne => .i32_ne,
                        .i32_lt_s => .i32_gt_s,
                        .i32_gt_s => .i32_lt_s,
                        .i32_le_s => .i32_ge_s,
                        .i32_ge_s => .i32_le_s,
                        .i32_lt_u => .i32_gt_u,
                        .i32_gt_u => .i32_lt_u,
                        .i32_le_u => .i32_ge_u,
                        .i32_ge_u => .i32_le_u,
                        else => unreachable,
                    };
                }
                const ar = try self.materializeRead(a);
                defer if (ar.owned) self.freeReg(ar.reg);
                if (b == .const_u64) {
                    const bv: u32 = @truncate(b.const_u64);
                    const neg: u32 = 0 -% bv;
                    if (bv <= 4095) {
                        try self.asm_.compareImmediate32(ar.reg, @intCast(bv));
                    } else if (neg <= 4095) {
                        // CMN Wa, #neg (ADDS WZR, Wa, #neg — identical N/Z/C/V to CMP Wa, #-neg for 1..4095)
                        try self.emit32(@as(u32, 0x3100_001f) | (@as(u32, neg) << 10) | (@as(u32, ar.reg) << 5));
                    } else {
                        const br = try self.materializeRead(b);
                        defer if (br.owned) self.freeReg(br.reg);
                        try self.emitCmp32(ar.reg, br.reg);
                    }
                } else {
                    const br = try self.materializeRead(b);
                    defer if (br.owned) self.freeReg(br.reg);
                    try self.emitCmp32(ar.reg, br.reg);
                }
                return switch (eff_op) {
                    .i32_eq => .eq,
                    .i32_ne => .ne,
                    .i32_lt_s => .lt,
                    .i32_lt_u => .lo,
                    .i32_gt_s => .gt,
                    .i32_gt_u => .hi,
                    .i32_le_s => .le,
                    .i32_le_u => .ls,
                    .i32_ge_s => .ge,
                    .i32_ge_u => .hs,
                    else => unreachable,
                };
            },
            .i64_eq, .i64_ne, .i64_lt_s, .i64_lt_u, .i64_gt_s, .i64_gt_u, .i64_le_s, .i64_le_u, .i64_ge_s, .i64_ge_u => {
                var b = b_in;
                var a = a_in;
                var eff_op = cmp_op;
                if (a == .const_u64 and b != .const_u64) {
                    const tmp = a;
                    a = b;
                    b = tmp;
                    eff_op = switch (cmp_op) {
                        .i64_eq => .i64_eq,
                        .i64_ne => .i64_ne,
                        .i64_lt_s => .i64_gt_s,
                        .i64_gt_s => .i64_lt_s,
                        .i64_le_s => .i64_ge_s,
                        .i64_ge_s => .i64_le_s,
                        .i64_lt_u => .i64_gt_u,
                        .i64_gt_u => .i64_lt_u,
                        .i64_le_u => .i64_ge_u,
                        .i64_ge_u => .i64_le_u,
                        else => unreachable,
                    };
                }
                const ar = try self.materializeRead(a);
                defer if (ar.owned) self.freeReg(ar.reg);
                if (b == .const_u64) {
                    const bv = b.const_u64;
                    const neg = 0 -% bv;
                    if (bv <= 4095) {
                        try self.asm_.compareImmediate64(ar.reg, @intCast(bv));
                    } else if (neg <= 4095) {
                        // CMN Xa, #neg (ADDS XZR, Xa, #neg)
                        try self.emit32(@as(u32, 0xb100_001f) | (@as(u32, @intCast(neg)) << 10) | (@as(u32, ar.reg) << 5));
                    } else {
                        const br = try self.materializeRead(b);
                        defer if (br.owned) self.freeReg(br.reg);
                        try self.asm_.compareRegister64(ar.reg, br.reg);
                    }
                } else {
                    const br = try self.materializeRead(b);
                    defer if (br.owned) self.freeReg(br.reg);
                    try self.asm_.compareRegister64(ar.reg, br.reg);
                }
                return switch (eff_op) {
                    .i64_eq => .eq,
                    .i64_ne => .ne,
                    .i64_lt_s => .lt,
                    .i64_lt_u => .lo,
                    .i64_gt_s => .gt,
                    .i64_gt_u => .hi,
                    .i64_le_s => .le,
                    .i64_le_u => .ls,
                    .i64_ge_s => .ge,
                    .i64_ge_u => .hs,
                    else => unreachable,
                };
            },
            .f32_eq, .f32_ne, .f32_lt, .f32_gt, .f32_le, .f32_ge => {
                const ar = try self.materializeReadFloat(a_in);
                defer if (ar.owned) self.freeFReg(ar.reg);
                const br = try self.materializeReadFloat(b_in);
                defer if (br.owned) self.freeFReg(br.reg);
                try self.emitFcmp32(ar.reg, br.reg);
                return switch (cmp_op) {
                    .f32_eq => .eq,
                    .f32_ne => .ne,
                    .f32_lt => .mi,
                    .f32_gt => .gt,
                    .f32_le => .ls,
                    .f32_ge => .ge,
                    else => unreachable,
                };
            },
            .f64_eq, .f64_ne, .f64_lt, .f64_gt, .f64_le, .f64_ge => {
                const ar = try self.materializeReadFloat(a_in);
                defer if (ar.owned) self.freeFReg(ar.reg);
                const br = try self.materializeReadFloat(b_in);
                defer if (br.owned) self.freeFReg(br.reg);
                try self.asm_.compareFloat64(ar.reg, br.reg);
                return switch (cmp_op) {
                    .f64_eq => .eq,
                    .f64_ne => .ne,
                    .f64_lt => .mi,
                    .f64_gt => .gt,
                    .f64_le => .ls,
                    .f64_ge => .ge,
                    else => unreachable,
                };
            },
            else => unreachable,
        }
    }

    const SelectCondSource = union(enum) {
        value: VItem,
        compare: struct { op: types.Op, lhs: VItem, rhs: VItem },
    };

    fn emitSelectCondFlags(self: *OptCompiler, src: SelectCondSource) OptError!Condition {
        return switch (src) {
            .value => |c_item| blk: {
                const cr = try self.materializeRead(c_item);
                defer if (cr.owned) self.freeReg(cr.reg);
                try self.asm_.compareImmediate32(cr.reg, 0);
                break :blk .ne;
            },
            .compare => |cmp| try self.emitCompareFlagsFromItems(cmp.op, cmp.lhs, cmp.rhs),
        };
    }

    /// Lower `select` / `typed_select` (either standalone or fused with a preceding
    /// comparison) into branchless `CSEL` (int), `FCSEL` (float), or NEON
    /// `CSETM + DUP.2D + BSL` (`v128`), with optional trailing pinned `local.set` fusion (#1206).
    fn emitSelectCommon(
        self: *OptCompiler,
        select_instr: types.Instr,
        a_item: VItem,
        b_item: VItem,
        cond_src: SelectCondSource,
        instrs: []const types.Instr,
        pc: *usize,
        select_pc: usize,
    ) OptError!void {
        const is_vec_select = (a_item == .vreg or a_item == .vlocal_reg or a_item == .vconst_reg or a_item == .vspill or
            b_item == .vreg or b_item == .vlocal_reg or b_item == .vconst_reg or b_item == .vspill) or
            (select_instr.op == .typed_select and select_instr.imm.type == .v128);
        if (is_vec_select) {
            const ar = try self.materializeReadVec(a_item);
            const br = try self.materializeReadVec(b_item);
            const fused = try self.tryFuseDestVprLocal(instrs, select_pc);
            const dst = if (fused) |k|
                self.pinnedVpr(k)
            else if (ar.owned)
                ar.reg
            else if (br.owned)
                br.reg
            else
                try self.allocVReg();
            const cond = try self.emitSelectCondFlags(cond_src);
            // Branchless NEON select: CSETM X9, cond -> DUP Vm.2D, X9 -> BSL Vm.16B, Va.16B, Vb.16B
            try self.emit32(@as(u32, 0xda9f_03e0) | (@as(u32, @intFromEnum(invertCond(cond))) << 12) | 9);
            if (dst != ar.reg and dst != br.reg) {
                try self.emit32(@as(u32, 0x4e08_0c00) | (9 << 5) | dst); // DUP Vdst.2D, X9
                try self.emit32(@as(u32, 0x6e60_1c00) | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 5) | dst); // BSL Vdst, Va, Vb
            } else {
                try self.emit32(@as(u32, 0x4e08_0c00) | (9 << 5) | 28); // DUP V28.2D, X9
                try self.emit32(@as(u32, 0x6e60_1c00) | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 5) | 28); // BSL V28, Va, Vb
                try opt_simd.emitMovVec(self, dst, 28);
            }
            if (ar.owned and ar.reg != dst) self.freeFReg(ar.reg);
            if (br.owned and br.reg != dst) self.freeFReg(br.reg);
            if (fused != null) {
                pc.* = select_pc + 1;
            } else {
                pc.* = select_pc;
                try self.pushItem(.{ .vreg = dst });
            }
            return;
        }
        const is_fp_select = (a_item == .freg or a_item == .flocal_reg or b_item == .freg or b_item == .flocal_reg);
        if (is_fp_select) {
            const ar = try self.materializeReadFloat(a_item);
            const br = try self.materializeReadFloat(b_item);
            const fused = try self.tryFuseDestFloatLocal(instrs, select_pc);
            const dst = if (fused) |k|
                self.pinnedFpr(k)
            else if (ar.owned)
                ar.reg
            else if (br.owned)
                br.reg
            else
                try self.allocFReg();
            const cond = try self.emitSelectCondFlags(cond_src);
            try self.emitFcsel64(dst, ar.reg, br.reg, cond);
            if (ar.owned and ar.reg != dst) self.freeFReg(ar.reg);
            if (br.owned and br.reg != dst) self.freeFReg(br.reg);
            if (fused != null) {
                pc.* = select_pc + 1;
            } else {
                pc.* = select_pc;
                try self.pushItem(.{ .freg = dst });
            }
            return;
        }
        const ar = try self.materializeRead(a_item);
        const br = try self.materializeRead(b_item);
        const fused = try self.tryFuseDestLocal(instrs, select_pc);
        const dst = if (fused) |k|
            self.pinnedGpr(k)
        else if (ar.owned)
            ar.reg
        else if (br.owned)
            br.reg
        else
            try self.allocReg();
        const cond = try self.emitSelectCondFlags(cond_src);
        try self.emitCsel64(dst, ar.reg, br.reg, cond);
        if (ar.owned and ar.reg != dst) self.freeReg(ar.reg);
        if (br.owned and br.reg != dst) self.freeReg(br.reg);
        if (fused != null) {
            pc.* = select_pc + 1;
        } else {
            pc.* = select_pc;
            try self.pushItem(.{ .reg = dst });
        }
    }

    fn invertCond(cond: Condition) Condition {
        return @enumFromInt(@intFromEnum(cond) ^ 1);
    }

    fn isFusableCompare(op: types.Op) bool {
        return switch (op) {
            .i32_eqz, .i32_eq, .i32_ne, .i32_lt_s, .i32_lt_u, .i32_gt_s, .i32_gt_u, .i32_le_s, .i32_le_u, .i32_ge_s, .i32_ge_u,
            .i64_eqz, .i64_eq, .i64_ne, .i64_lt_s, .i64_lt_u, .i64_gt_s, .i64_gt_u, .i64_le_s, .i64_le_u, .i64_ge_s, .i64_ge_u,
            .f32_eq, .f32_ne, .f32_lt, .f32_gt, .f32_le, .f32_ge,
            .f64_eq, .f64_ne, .f64_lt, .f64_gt, .f64_le, .f64_ge,
            => true,
            else => false,
        };
    }

    fn compareArity(op: types.Op) usize {
        return if (op == .i32_eqz or op == .i64_eqz) 1 else 2;
    }

    /// Check if `pc + 1` is `local.set k` targeting a pinned GPR local `k`.
    pub fn tryFuseDestLocal(self: *OptCompiler, instrs: []const types.Instr, pc: usize) OptError!?u32 {
        if (pc + 1 >= instrs.len) return null;
        if (instrs[pc + 1].op != .local_set) return null;
        const k = instrs[pc + 1].imm.idx;
        if (k >= self.local_locs.len or self.local_locs[k] != .gpr) return null;
        try self.materializeLocalAliases(k);
        return k;
    }

    /// Check if `pc + 1` is `local.set k` targeting a pinned FPR local `k`.
    fn tryFuseDestFloatLocal(self: *OptCompiler, instrs: []const types.Instr, pc: usize) OptError!?u32 {
        if (pc + 1 >= instrs.len) return null;
        if (instrs[pc + 1].op != .local_set) return null;
        const k = instrs[pc + 1].imm.idx;
        if (k >= self.local_locs.len or self.local_locs[k] != .fpr) return null;
        try self.materializeLocalAliases(k);
        return k;
    }

    /// Check if `pc + 1` is `local.set k` targeting a pinned VPR (`v128`) local `k`.
    pub fn tryFuseDestVprLocal(self: *OptCompiler, instrs: []const types.Instr, pc: usize) OptError!?u32 {
        if (pc + 1 >= instrs.len) return null;
        if (instrs[pc + 1].op != .local_set) return null;
        const k = instrs[pc + 1].imm.idx;
        if (k >= self.local_locs.len or self.local_locs[k] != .vpr) return null;
        try self.materializeLocalAliases(k);
        return k;
    }

    fn emitLoadMemLenFromViews(self: *OptCompiler, mem_idx: u32, mt: types.MemType, len_reg: u5) OptError!void {
        self.asm_.load64(16, 19, @offsetOf(RuntimeContext, "mem_views")) catch return error.FrameTooLarge;
        const view_off = @as(usize, mem_idx) * @sizeOf(baseline.MemoryView);
        const len_field_off: usize = if (mt.shared) @offsetOf(baseline.MemoryView, "shared_len_ptr") else @offsetOf(baseline.MemoryView, "len");
        if (view_off + 16 <= 32760) {
            self.asm_.load64(len_reg, 16, @intCast(view_off + len_field_off)) catch return error.FrameTooLarge;
        } else {
            try self.asm_.movImmediate64(14, view_off);
            try self.asm_.addRegister64(16, 16, 14);
            self.asm_.load64(len_reg, 16, @intCast(len_field_off)) catch return error.FrameTooLarge;
        }
        if (mt.shared) {
            // LDAR Xlen, [Xlen]
            try self.emit32(@as(u32, 0xc8df_fc00) | (@as(u32, len_reg) << 5) | len_reg);
        }
    }

    /// Perform linear-memory bounds check for any valid `memarg` (32-bit mem0,
    /// multi-memory `mem_idx > 0`, or 64-bit `memory64`, shared or unshared).
    /// Leaves the effective byte offset `ea` in `x9`, clobbers `x10`/`x14` (and
    /// `x16` when loading from `ctx.mem_views`), and returns the register holding
    /// the memory's base pointer (`x27` for cached 32-bit mem0, `x16` otherwise).
    pub const MemCheckResult = struct {
        base_reg: u5,
        /// When non-null, `x9` was NOT materialized because `ea` is a compile-time
        /// constant already validated against `mem0_len` via immediate `CMP`.
        const_ea: ?u64 = null,
    };

    /// Emit linear-memory bounds check; when `addr` is a compile-time constant
    /// on cached 32-bit `mem0` with `ea + access_size <= 4095`, validates via
    /// immediate `CMP mem0_len, #end_pos; B.LO trap` without touching `x9`/`x10`.
    pub fn emitMemBoundsCheckFast(self: *OptCompiler, memarg: types.Instr.MemArg, access_size: u64) OptError!MemCheckResult {
        const mt = memTypeAt(self.mod, memarg.memory_index) orelse return error.Ineligible;
        const addr_item = self.popItem();
        const use_cached_mem0 = memarg.memory_index == 0 and mt.address == .i32;

        if (mt.address == .i32 and use_cached_mem0 and addr_item == .const_u64 and memarg.offset <= 0xFFFF_FFFF) {
            const ea: u64 = @as(u64, @as(u32, @truncate(addr_item.const_u64))) + memarg.offset;
            const end_pos: u64 = ea + access_size;
            if (end_pos <= 4095) {
                if (self.mem0_shared) {
                    // Lock-free synchronized length read: LDAR X14, [X28]
                    try self.emit32(@as(u32, 0xc8df_fc00) | (28 << 5) | 14);
                    try self.asm_.compareImmediate64(14, @intCast(end_pos));
                } else {
                    try self.asm_.compareImmediate64(28, @intCast(end_pos));
                }
                try self.emitTrapIfCond(.lo, .out_of_bounds_memory_access);
                return .{ .base_reg = 27, .const_ea = ea };
            }
        }

        const byte_fast = mt.address == .i32 and access_size == 1;
        if (mt.address == .i32) {
            if (memarg.offset > 0xFFFF_FFFF) {
                if (addr_item == .reg) self.freeReg(addr_item.reg);
                try self.emitTrap(.out_of_bounds_memory_access);
                try self.asm_.movImmediate64(9, 0);
                return .{ .base_reg = if (use_cached_mem0) 27 else 16 };
            }
            if (addr_item == .const_u64) {
                const ea: u64 = @as(u64, @as(u32, @truncate(addr_item.const_u64))) + memarg.offset;
                try self.asm_.movImmediate64(9, ea);
            } else {
                switch (addr_item) {
                    .reg => |r| {
                        try self.emitZeroExt32(9, r);
                        self.freeReg(r);
                    },
                    .local_reg => |idx| {
                        try self.emitZeroExt32(9, self.pinnedGpr(idx));
                    },
                    else => {
                        try self.materializeInto(addr_item, 9);
                        try self.emitZeroExt32(9, 9);
                    },
                }
                if (memarg.offset != 0) {
                    if (memarg.offset <= 4095) {
                        try self.asm_.addImmediate64(9, 9, @intCast(memarg.offset));
                    } else {
                        try self.asm_.movImmediate64(10, memarg.offset);
                        try self.asm_.addRegister64(9, 9, 10);
                    }
                }
            }
            // For access_size == 1, `ea + 1 <= len` is identical to `ea < len` (CMP X9, len; B.HS trap),
            // saving the `ADD X10, X9, #1` instruction on every byte load/store!
            if (!byte_fast) {
                // x10 = eff_end = x9 + access_size
                try self.asm_.addImmediate64(10, 9, @intCast(access_size));
            }
        } else {
            // 64-bit address (`memory64`): trap on u64 overflow via ADDS + B.CS.
            if (addr_item == .const_u64) {
                const ea_ov = @addWithOverflow(addr_item.const_u64, memarg.offset);
                const end_ov = @addWithOverflow(ea_ov[0], access_size);
                if (ea_ov[1] != 0 or end_ov[1] != 0) {
                    try self.emitTrap(.out_of_bounds_memory_access);
                    try self.asm_.movImmediate64(9, 0);
                    return .{ .base_reg = 16 };
                }
                try self.asm_.movImmediate64(9, ea_ov[0]);
                try self.asm_.movImmediate64(10, end_ov[0]);
            } else {
                try self.materializeInto(addr_item, 9);
                if (memarg.offset != 0) {
                    if (memarg.offset <= 4095) {
                        // ADDS X9, X9, #imm12
                        try self.emit32(0xb100_0000 | (@as(u32, @intCast(memarg.offset)) << 10) | (9 << 5) | 9);
                    } else {
                        try self.asm_.movImmediate64(10, memarg.offset);
                        // ADDS X9, X9, X10
                        try self.emit32(0xab00_0000 | (10 << 16) | (9 << 5) | 9);
                    }
                    try self.emitTrapIfCond(.hs, .out_of_bounds_memory_access);
                }
                // ADDS X10, X9, #access_size
                try self.emit32(0xb100_0000 | (@as(u32, @intCast(access_size)) << 10) | (9 << 5) | 10);
                try self.emitTrapIfCond(.hs, .out_of_bounds_memory_access);
            }
        }

        const cmp_reg: u5 = if (byte_fast) 9 else 10;
        const oob_cond: Condition = if (byte_fast) .hs else .hi;
        if (use_cached_mem0) {
            if (self.mem0_shared) {
                // Lock-free synchronized length read: LDAR X14, [X28]
                try self.emit32(@as(u32, 0xc8df_fc00) | (28 << 5) | 14);
                try self.asm_.compareRegister64(cmp_reg, 14);
            } else {
                // Compare against cached mem0_len in x28!
                try self.asm_.compareRegister64(cmp_reg, 28);
            }
            try self.emitTrapIfCond(oob_cond, .out_of_bounds_memory_access);
            return .{ .base_reg = 27 };
        }

        // Load base into x16 and length into x14 from ctx.mem_views[mem_idx].
        self.asm_.load64(16, 19, @offsetOf(RuntimeContext, "mem_views")) catch return error.FrameTooLarge;
        const view_off = @as(usize, memarg.memory_index) * @sizeOf(baseline.MemoryView);
        const len_field_off: usize = if (mt.shared) @offsetOf(baseline.MemoryView, "shared_len_ptr") else @offsetOf(baseline.MemoryView, "len");
        if (view_off + 16 <= 32760) {
            self.asm_.load64(14, 16, @intCast(view_off + len_field_off)) catch return error.FrameTooLarge;
            if (mt.shared) {
                try self.emit32(@as(u32, 0xc8df_fc00) | (14 << 5) | 14);
            }
            self.asm_.load64(16, 16, @intCast(view_off + @offsetOf(baseline.MemoryView, "base"))) catch return error.FrameTooLarge;
        } else {
            try self.asm_.movImmediate64(14, view_off);
            try self.asm_.addRegister64(16, 16, 14);
            self.asm_.load64(14, 16, @intCast(len_field_off)) catch return error.FrameTooLarge;
            if (mt.shared) {
                try self.emit32(@as(u32, 0xc8df_fc00) | (14 << 5) | 14);
            }
            self.asm_.load64(16, 16, @offsetOf(baseline.MemoryView, "base")) catch return error.FrameTooLarge;
        }
        try self.asm_.compareRegister64(cmp_reg, 14);
        try self.emitTrapIfCond(oob_cond, .out_of_bounds_memory_access);
        return .{ .base_reg = 16 };
    }

    pub fn emitMemBoundsCheck(self: *OptCompiler, memarg: types.Instr.MemArg, access_size: u64) OptError!u5 {
        const res = try self.emitMemBoundsCheckFast(memarg, access_size);
        if (res.const_ea) |ea| try self.asm_.movImmediate64(9, ea);
        return res.base_reg;
    }

    fn emitMemAccess(self: *OptCompiler, check: MemCheckResult, access_size: u64, reg_base: u32, rt: u5) OptError!void {
        if (check.const_ea) |ea| {
            if ((ea % access_size) == 0 and (ea / access_size) <= 4095) {
                const imm12: u32 = @intCast(ea / access_size);
                const imm_base: u32 = (reg_base & 0xffc0_0000) | 0x0100_0000;
                try self.emit32(imm_base | (imm12 << 10) | (@as(u32, check.base_reg) << 5) | rt);
                return;
            }
            try self.asm_.movImmediate64(9, ea);
        }
        try self.emit32(reg_base | (9 << 16) | (@as(u32, check.base_reg) << 5) | rt);
    }

    fn emitMemLoad(self: *OptCompiler, memarg: types.Instr.MemArg, access_size: u64, ldr_base: u32, instrs: []const types.Instr, pc: *usize) OptError!void {
        const check = try self.emitMemBoundsCheckFast(memarg, access_size);
        if (try self.tryFuseDestLocal(instrs, pc.*)) |k| {
            const rd = self.pinnedGpr(k);
            try self.emitMemAccess(check, access_size, ldr_base, rd);
            pc.* += 1;
            return;
        }
        const rd = try self.allocReg();
        try self.emitMemAccess(check, access_size, ldr_base, rd);
        try self.pushItem(.{ .reg = rd });
    }

    fn emitMemFloatLoad(self: *OptCompiler, memarg: types.Instr.MemArg, access_size: u64, ldr_base: u32, instrs: []const types.Instr, pc: *usize) OptError!void {
        const check = try self.emitMemBoundsCheckFast(memarg, access_size);
        if (try self.tryFuseDestFloatLocal(instrs, pc.*)) |k| {
            const fd = self.pinnedFpr(k);
            try self.emitMemAccess(check, access_size, ldr_base, fd);
            pc.* += 1;
            return;
        }
        const fd = try self.allocFReg();
        try self.emitMemAccess(check, access_size, ldr_base, fd);
        try self.pushItem(.{ .freg = fd });
    }

    fn emitMemStore(self: *OptCompiler, memarg: types.Instr.MemArg, access_size: u64, str_base: u32) OptError!void {
        const val_item = self.popItem();
        const vr = try self.materializeRead(val_item);
        defer if (vr.owned) self.freeReg(vr.reg);
        const check = try self.emitMemBoundsCheckFast(memarg, access_size);
        try self.emitMemAccess(check, access_size, str_base, vr.reg);
    }

    fn emitMemFloatStore(self: *OptCompiler, memarg: types.Instr.MemArg, access_size: u64, str_base: u32) OptError!void {
        const val_item = self.popItem();
        const vr = try self.materializeReadFloat(val_item);
        defer if (vr.owned) self.freeFReg(vr.reg);
        const check = try self.emitMemBoundsCheckFast(memarg, access_size);
        try self.emitMemAccess(check, access_size, str_base, vr.reg);
    }

    fn emitRestoreCalleeSaved(self: *OptCompiler) OptError!void {
        if (self.save_fpair_14_15) try self.asm_.popFloatPair64(14, 15);
        if (self.save_fpair_12_13) try self.asm_.popFloatPair64(12, 13);
        if (self.save_fpair_10_11) try self.asm_.popFloatPair64(10, 11);
        if (self.save_fpair_8_9) try self.asm_.popFloatPair64(8, 9);
        if (self.save_pair_27_28) try self.asm_.popPair(27, 28);
        if (self.save_pair_25_26) try self.asm_.popPair(25, 26);
        if (self.save_pair_23_24) try self.asm_.popPair(23, 24);
        if (self.save_pair_21_22) try self.asm_.popPair(21, 22);
        try self.asm_.popPair(19, 20);
        try self.asm_.popPair(29, 30);
    }

    fn compile(self: *OptCompiler) OptError!baseline.CompiledCode {
        const body = &self.mod.code[self.def_idx];
        self.save_pair_21_22 = self.pinned_gpr_count >= 1;
        self.save_pair_23_24 = self.pinned_gpr_count >= 3;
        self.save_pair_25_26 = self.pinned_gpr_count >= 5;
        self.save_pair_27_28 = self.uses_mem0;
        self.save_fpair_8_9 = self.pinned_fpr_count >= 1;
        self.save_fpair_10_11 = self.pinned_fpr_count >= 3;
        self.save_fpair_12_13 = self.pinned_fpr_count >= 5;
        self.save_fpair_14_15 = self.pinned_fpr_count >= 7;

        // Prologue: save fp/lr, x19/x20, and only the callee-saved GPR & FP pairs we use.
        try self.asm_.pushPair(29, 30);
        try self.asm_.establishFramePointer();
        try self.asm_.pushPair(19, 20);
        if (self.save_pair_21_22) try self.asm_.pushPair(21, 22);
        if (self.save_pair_23_24) try self.asm_.pushPair(23, 24);
        if (self.save_pair_25_26) try self.asm_.pushPair(25, 26);
        if (self.save_pair_27_28) try self.asm_.pushPair(27, 28);
        if (self.save_fpair_8_9) try self.asm_.pushFloatPair64(8, 9);
        if (self.save_fpair_10_11) try self.asm_.pushFloatPair64(10, 11);
        if (self.save_fpair_12_13) try self.asm_.pushFloatPair64(12, 13);
        if (self.save_fpair_14_15) try self.asm_.pushFloatPair64(14, 15);

        try self.asm_.moveRegister64(19, 0); // x19 = ctx
        try self.asm_.moveRegister64(20, 1); // x20 = frame_base

        // Stack-buffer bounds check: x20 + frame_slots * slot_stride <= ctx.stack_end.
        const frame_bytes: u64 = @as(u64, self.frame_slots) * self.slot_stride;
        if (frame_bytes <= 4095) {
            try self.asm_.addImmediate64(9, 20, @intCast(frame_bytes));
        } else {
            try self.asm_.movImmediate64(9, frame_bytes);
            try self.asm_.addRegister64(9, 20, 9);
        }
        self.asm_.load64(10, 19, @offsetOf(RuntimeContext, "stack_end")) catch return error.FrameTooLarge;
        try self.asm_.compareRegister64(9, 10);
        try self.emitTrapIfCond(.hi, .call_stack_exhausted);

        // Cache mem0_base in x27 and mem0_len (or shared_len_ptr) in x28 once!
        if (self.uses_mem0) {
            if (self.mem0_shared) {
                self.asm_.load64(9, 19, @offsetOf(RuntimeContext, "mem_views")) catch return error.FrameTooLarge;
                self.asm_.load64(27, 9, @offsetOf(baseline.MemoryView, "base")) catch return error.FrameTooLarge;
                self.asm_.load64(28, 9, @offsetOf(baseline.MemoryView, "shared_len_ptr")) catch return error.FrameTooLarge;
            } else {
                self.asm_.load64(27, 19, @offsetOf(RuntimeContext, "mem0_base")) catch return error.FrameTooLarge;
                self.asm_.load64(28, 19, @offsetOf(RuntimeContext, "mem0_len")) catch return error.FrameTooLarge;
            }
        }

        // Materialize leaf-function loop-invariant float/SIMD constants once into q24..q27 (#1209).
        if (self.hoisted_vconst_count > 0) {
            var hi: u3 = 0;
            while (hi < self.hoisted_vconst_count) : (hi += 1) {
                const reg: u5 = @as(u5, 24) + hi;
                const bits = self.hoisted_vconsts[hi];
                if (bits <= std.math.maxInt(u64)) {
                    const v64: u64 = @truncate(bits);
                    if (v64 == 0) {
                        try self.emit32(@as(u32, 0x9e67_03e0) | reg); // FMOV Dd, XZR (zeroes all 128b)
                    } else if (v64 <= std.math.maxInt(u32) and opt_simd.encodeFmovImm8F32(@truncate(v64)) != null) {
                        const imm8 = opt_simd.encodeFmovImm8F32(@truncate(v64)).?;
                        try self.emit32(@as(u32, 0x1e20_1000) | (@as(u32, imm8) << 13) | reg); // FMOV Sd, #imm8 (zeroes [127:32])
                    } else if (opt_simd.encodeFmovImm8F64(v64)) |imm8| {
                        try self.emit32(@as(u32, 0x1e60_1000) | (@as(u32, imm8) << 13) | reg); // FMOV Dd, #imm8 (zeroes [127:64])
                    } else {
                        try self.asm_.movImmediate64(9, v64);
                        try self.asm_.moveFloatFromRegister64(reg, 9);
                    }
                } else {
                    try opt_simd.emitLoadV128Const(self, reg, bits);
                }
            }
        }

        // Self tail-call entry point (reloads pinned params & re-zeros non-param locals in O(1) stack).
        self.body_start_offset = self.asm_.position();

        var need_zero_reg = false;
        for (self.local_locs, 0..) |loc, i| {
            const idx: u32 = @intCast(i);
            switch (loc) {
                .gpr => |r| {
                    if (idx < self.param_count) {
                        try self.loadFrameSlot(r, idx);
                    } else {
                        try self.asm_.movImmediate64(r, 0);
                    }
                },
                .fpr => |fr| {
                    if (idx < self.param_count) {
                        try self.loadFrameFloat64(fr, idx);
                    } else {
                        // FMOV Dd, XZR
                        try self.emit32(@as(u32, 0x9e67_03e0) | fr);
                    }
                },
                .vpr => |vr| {
                    if (idx < self.param_count) {
                        try self.loadFrameVec128(vr, idx);
                    } else {
                        try opt_simd.emitZeroVec(self, vr);
                    }
                },
                .frame => {
                    if (idx >= self.param_count) need_zero_reg = true;
                },
            }
        }
        if (need_zero_reg) {
            if (self.has_v128) {
                try opt_simd.emitZeroVec(self, 28);
                for (self.local_locs, 0..) |loc, i| {
                    const idx: u32 = @intCast(i);
                    if (loc == .frame and idx >= self.param_count) {
                        try self.storeFrameVec128(28, idx);
                    }
                }
            } else {
                try self.asm_.movImmediate64(9, 0);
                for (self.local_locs, 0..) |loc, i| {
                    const idx: u32 = @intCast(i);
                    if (loc == .frame and idx >= self.param_count) {
                        try self.storeFrameSlot(9, idx);
                    }
                }
            }
        }

        try self.control.append(self.allocator, .{
            .kind = .function,
            .param_count = 0,
            .result_count = self.result_count,
            .base_sp = 0,
        });

        var pc: usize = 0;
        while (pc < body.instrs.len) : (pc += 1) {
            try self.compileInstr(body.instrs, &pc);
        }

        // Normal epilogue (return TrapCode.ok = 0).
        const ok_epilogue = self.asm_.position();
        for (self.return_branches.items) |br_at| {
            self.asm_.patchBranch(br_at, ok_epilogue) catch return error.CodeTooLarge;
        }
        try self.asm_.movImmediate32(0, @intFromEnum(TrapCode.ok));
        const ok_to_epilogue: ?usize = if (self.trap_branches.items.len > 0 or self.checkpoint_stubs.items.len > 0)
            try self.asm_.branchPlaceholder()
        else
            null;

        // Emit cold out-of-line checkpoint handler + stubs BEFORE trap stubs so
        // its `.interrupted` trap joins the deduplicated trap table.
        try self.emitCheckpointColdTail();

        // Emit cold trap stubs BEFORE the sole final epilogue so
        // `code.len - epilogue_offset == 8` holds for DWARF .eh_frame /
        // LLDB / libunwind registration (#501 / #1165).
        var trap_offsets: [std.enums.values(TrapCode).len]?usize = @splat(null);
        var trap_to_epilogue: [std.enums.values(TrapCode).len]?usize = @splat(null);
        for (self.trap_branches.items) |tb| {
            const t_idx = @intFromEnum(tb.code);
            const target = trap_offsets[t_idx] orelse blk: {
                const pos = self.asm_.position();
                try self.asm_.movImmediate32(0, @intCast(t_idx));
                trap_to_epilogue[t_idx] = try self.asm_.branchPlaceholder();
                trap_offsets[t_idx] = pos;
                break :blk pos;
            };
            switch (tb.kind) {
                .unconditional => self.asm_.patchBranch(tb.at, target) catch return error.CodeTooLarge,
                .condition => self.asm_.patchConditionBranch(tb.at, target) catch return error.CodeTooLarge,
                .compare => self.asm_.patchCompareBranch(tb.at, target) catch return error.CodeTooLarge,
            }
        }

        const shared_epilogue = self.asm_.position();
        if (ok_to_epilogue) |br_at| {
            self.asm_.patchBranch(br_at, shared_epilogue) catch return error.CodeTooLarge;
        }
        for (trap_to_epilogue) |maybe_br| {
            if (maybe_br) |br_at| {
                self.asm_.patchBranch(br_at, shared_epilogue) catch return error.CodeTooLarge;
            }
        }
        for (self.shared_epilogue_branches.items) |br_at| {
            self.asm_.patchCompareBranch(br_at, shared_epilogue) catch return error.CodeTooLarge;
        }
        for (self.shared_epilogue_uncond_branches.items) |br_at| {
            self.asm_.patchBranch(br_at, shared_epilogue) catch return error.CodeTooLarge;
        }
        try self.emitRestoreCalleeSaved();
        // `emitRestoreCalleeSaved` ends with `ldp x29, x30, [sp], #16` (4 bytes),
        // immediately followed by the function's sole `ret` (4 bytes).
        const epilogue_offset: u32 = @intCast(self.asm_.position() - 4);
        try self.asm_.ret();

        // Compute exact DWARF unwind register counts. When `x27/x28` is pushed
        // without all preceding pairs `x21..x26`, keep the frame-pointer chain
        // exact with 0 declared callee-saved pairs so CFA slot offsets never lie.
        const gprs_contiguous = !self.save_pair_27_28 or self.save_pair_25_26;
        const saved_gpr_count: u8 = if (gprs_contiguous)
            @as(u8, 2) +
                (if (self.save_pair_21_22) @as(u8, 2) else 0) +
                (if (self.save_pair_23_24) @as(u8, 2) else 0) +
                (if (self.save_pair_25_26) @as(u8, 2) else 0) +
                (if (self.save_pair_27_28) @as(u8, 2) else 0)
        else
            0;
        const saved_float_count: u8 = if (gprs_contiguous)
            (if (self.save_fpair_8_9) @as(u8, 2) else 0) +
                (if (self.save_fpair_10_11) @as(u8, 2) else 0) +
                (if (self.save_fpair_12_13) @as(u8, 2) else 0) +
                (if (self.save_fpair_14_15) @as(u8, 2) else 0)
        else
            0;

        const code = try self.allocator.dupe(u8, self.asm_.bytes());
        return .{
            .allocator = self.allocator,
            .code = code,
            .param_count = self.param_count,
            .result_count = self.result_count,
            .total_locals = self.total_locals,
            .frame_slots = self.frame_slots,
            .has_calls = self.has_calls,
            .has_loops = self.has_loops,
            .has_v128 = self.has_v128,
            .used_optimizer = true,
            .unwind = .{ .aarch64_frame_pointer = .{
                .epilogue_offset = epilogue_offset,
                .saved_gpr_count = saved_gpr_count,
                .saved_float_count = saved_float_count,
            } },
        };
    }

    fn compileInstr(self: *OptCompiler, instrs: []const types.Instr, pc: *usize) OptError!void {
        const instr = instrs[pc.*];

        // Dead / unreachable code tracking.
        if (self.currentFrame().is_unreachable) {
            switch (instr.op) {
                .block, .loop, .if_ => {
                    const bt = instr.imm.block.type.funcType(self.mod) orelse return error.Ineligible;
                    try self.control.append(self.allocator, .{
                        .kind = switch (instr.op) {
                            .block => .block,
                            .loop => .loop,
                            .if_ => .if_,
                            else => unreachable,
                        },
                        .param_count = @intCast(bt.params.len),
                        .result_count = @intCast(bt.results.len),
                        .base_sp = @intCast(self.vstack.items.len),
                        .outer_unreachable = true,
                        .is_unreachable = true,
                    });
                    return;
                },
                .else_ => {
                    const frame = self.currentFrame();
                    if (!frame.outer_unreachable) {
                        if (frame.if_false_branch) |fb| {
                            if (frame.if_false_is_cond)
                                self.asm_.patchConditionBranch(fb, self.asm_.position()) catch return error.CodeTooLarge
                            else
                                self.asm_.patchCompareBranch(fb, self.asm_.position()) catch return error.CodeTooLarge;
                            frame.if_false_branch = null;
                        }
                        frame.is_unreachable = false;
                        try self.clearVStackToSpills(frame.base_sp, frame.param_types);
                    }
                    return;
                },
                .end => {
                    try self.compileEnd();
                    return;
                },
                else => return,
            }
        }

        // ---- Peephole fusion: compare immediately followed by `if` or `br_if` ----
        if (isFusableCompare(instr.op) and pc.* + 1 < instrs.len) {
            const next = instrs[pc.* + 1];
            const arity = compareArity(instr.op);
            if (next.op == .if_) {
                // Flush items below the compared operands BEFORE branching!
                try self.flushPrefix(self.vstack.items.len - arity);
                const cond = try self.emitCompareFlags(instr.op);
                std.debug.assert(self.reg_used == 0 and self.freg_used == 0);
                const bt = next.imm.block.type.funcType(self.mod) orelse return error.Ineligible;
                const base_sp: u32 = @intCast(self.vstack.items.len - bt.params.len);
                const false_br = try self.asm_.branchConditionPlaceholder(invertCond(cond));
                try self.control.append(self.allocator, .{
                    .kind = .if_,
                    .param_count = @intCast(bt.params.len),
                    .result_count = @intCast(bt.results.len),
                    .param_types = bt.params,
                    .result_types = bt.results,
                    .base_sp = base_sp,
                    .if_false_branch = false_br,
                    .if_false_is_cond = true,
                });
                pc.* += 1;
                return;
            }
            if (next.op == .br_if) {
                const depth = next.imm.idx;
                const target_idx = self.control.items.len - 1 - depth;
                const target = &self.control.items[target_idx];
                if (target.branchArity() == 0) {
                    // Flush items below the compared operands BEFORE the conditional branch!
                    try self.flushPrefix(self.vstack.items.len - arity);
                    const cond = try self.emitCompareFlags(instr.op);
                    std.debug.assert(self.reg_used == 0 and self.freg_used == 0);
                    const skip = try self.asm_.branchConditionPlaceholder(invertCond(cond));
                    if (target.kind == .loop) {
                        try self.emitLoopBackEdge(target.loop_start);
                    } else if (target.kind == .function) {
                        const br_at = try self.asm_.branchPlaceholder();
                        try self.return_branches.append(self.allocator, br_at);
                    } else {
                        const br_at = try self.asm_.branchPlaceholder();
                        try self.control.items[target_idx].end_branches.append(self.allocator, br_at);
                    }
                    self.asm_.patchConditionBranch(skip, self.asm_.position()) catch return error.CodeTooLarge;
                    pc.* += 1;
                    return;
                }
            }
        }

        switch (instr.op) {
            .nop => {},
            .unreachable_ => {
                self.reg_used = 0;
                self.freg_used = 0;
                try self.emitTrap(.unreachable_trap);
                self.currentFrame().is_unreachable = true;
            },
            .block => {
                try self.flushAll();
                const bt = instr.imm.block.type.funcType(self.mod) orelse return error.Ineligible;
                try self.control.append(self.allocator, .{
                    .kind = .block,
                    .param_count = @intCast(bt.params.len),
                    .result_count = @intCast(bt.results.len),
                    .param_types = bt.params,
                    .result_types = bt.results,
                    .base_sp = @intCast(self.vstack.items.len - bt.params.len),
                });
            },
            .loop => {
                self.has_loops = true;
                try self.flushAll();
                const bt = instr.imm.block.type.funcType(self.mod) orelse return error.Ineligible;
                try self.control.append(self.allocator, .{
                    .kind = .loop,
                    .param_count = @intCast(bt.params.len),
                    .result_count = @intCast(bt.results.len),
                    .param_types = bt.params,
                    .result_types = bt.results,
                    .base_sp = @intCast(self.vstack.items.len - bt.params.len),
                    .loop_start = self.asm_.position(),
                });
            },
            .if_ => {
                try self.flushPrefix(self.vstack.items.len - 1);
                const cond_item = self.popItem();
                const cr = try self.materializeRead(cond_item);
                const false_br = try self.asm_.branchZero32Placeholder(cr.reg);
                if (cr.owned) self.freeReg(cr.reg);
                const bt = instr.imm.block.type.funcType(self.mod) orelse return error.Ineligible;
                try self.control.append(self.allocator, .{
                    .kind = .if_,
                    .param_count = @intCast(bt.params.len),
                    .result_count = @intCast(bt.results.len),
                    .param_types = bt.params,
                    .result_types = bt.results,
                    .base_sp = @intCast(self.vstack.items.len - bt.params.len),
                    .if_false_branch = false_br,
                    .if_false_is_cond = false,
                });
            },
            .else_ => {
                try self.flushAll();
                const frame = self.currentFrame();
                frame.else_skip_branch = try self.asm_.branchPlaceholder();
                if (frame.if_false_branch) |fb| {
                    if (frame.if_false_is_cond)
                        self.asm_.patchConditionBranch(fb, self.asm_.position()) catch return error.CodeTooLarge
                    else
                        self.asm_.patchCompareBranch(fb, self.asm_.position()) catch return error.CodeTooLarge;
                    frame.if_false_branch = null;
                }
                try self.clearVStackToSpills(frame.base_sp, frame.param_types);
            },
            .end => try self.compileEnd(),
            .br => {
                try self.emitBranchValuesAndJump(instr.imm.idx);
                self.reg_used = 0;
                self.freg_used = 0;
                self.currentFrame().is_unreachable = true;
            },
            .br_if => {
                try self.flushPrefix(self.vstack.items.len - 1);
                const cond_item = self.popItem();
                const cr = try self.materializeRead(cond_item);
                const skip = try self.asm_.branchZero32Placeholder(cr.reg);
                if (cr.owned) self.freeReg(cr.reg);
                try self.emitBranchValuesAndJump(instr.imm.idx);
                self.asm_.patchCompareBranch(skip, self.asm_.position()) catch return error.CodeTooLarge;
            },
            .br_table => {
                try self.flushPrefix(self.vstack.items.len - 1);
                const idx_item = self.popItem();
                try self.materializeInto(idx_item, 10); // w10 = table index
                const bt = instr.imm.br_table;
                if (bt.targets.len <= 8) {
                    for (bt.targets, 0..) |label_depth, ti| {
                        try self.asm_.compareImmediate32(10, @intCast(ti));
                        const next_case = try self.asm_.branchConditionPlaceholder(.ne);
                        try self.emitBranchValuesAndJump(label_depth);
                        self.asm_.patchConditionBranch(next_case, self.asm_.position()) catch return error.CodeTooLarge;
                    }
                    try self.emitBranchValuesAndJump(bt.default);
                } else {
                    // O(1) PC-relative jump table with deduplicated per-depth stubs (#489 / #493 / #1169).
                    const len_u32: u32 = @intCast(bt.targets.len);
                    if (len_u32 <= 4095) {
                        try self.asm_.compareImmediate32(10, @intCast(len_u32));
                    } else {
                        try self.asm_.movImmediate64(9, len_u32);
                        try self.emitCmp32(10, 9);
                    }
                    const default_br = try self.asm_.branchConditionPlaceholder(.hs);
                    // ADR X11, .+16 (points directly at table_base right after BR X11)
                    try self.emit32(0x1000_0000 | (4 << 5) | 11);
                    // LDRSW X12, [X11, W10, UXTW #2]
                    try self.emit32(0xb8a0_5800 | (10 << 16) | (11 << 5) | 12);
                    try self.asm_.addRegister64(11, 11, 12);
                    try self.emit32(0xd61f_0000 | (11 << 5)); // BR X11

                    const table_base = self.asm_.position();
                    const table_bytes = bt.targets.len * 4;
                    if (table_base + table_bytes > max_code_bytes) return error.CodeTooLarge;
                    for (0..bt.targets.len) |_| try self.emit32(0);

                    // Emit default stub first and deduplicate distinct target depths in O(T).
                    const stub_offsets = try self.allocator.alloc(?usize, self.control.items.len);
                    defer self.allocator.free(stub_offsets);
                    @memset(stub_offsets, null);

                    const default_pos = self.asm_.position();
                    self.asm_.patchConditionBranch(default_br, default_pos) catch return error.CodeTooLarge;
                    stub_offsets[bt.default] = default_pos;
                    try self.emitBranchValuesAndJump(bt.default);

                    for (bt.targets, 0..) |label_depth, ti| {
                        const stub_pos = stub_offsets[label_depth] orelse blk: {
                            const pos = self.asm_.position();
                            stub_offsets[label_depth] = pos;
                            try self.emitBranchValuesAndJump(label_depth);
                            break :blk pos;
                        };
                        const rel_bytes: isize = @as(isize, @intCast(stub_pos)) - @as(isize, @intCast(table_base));
                        const rel_i32 = std.math.cast(i32, rel_bytes) orelse return error.CodeTooLarge;
                        std.mem.writeInt(i32, self.asm_.buffer[table_base + ti * 4 ..][0..4], rel_i32, .little);
                    }
                }
                self.reg_used = 0;
                self.freg_used = 0;
                self.currentFrame().is_unreachable = true;
            },
            .return_ => {
                try self.emitBranchValuesAndJump(@intCast(self.control.items.len - 1));
                self.reg_used = 0;
                self.freg_used = 0;
                self.currentFrame().is_unreachable = true;
            },
            .call => {
                const target_idx = instr.imm.idx;
                const callee_ty = funcTypeAtIndex(self.mod, target_idx) orelse return error.Ineligible;
                const callee_params: u32 = @intCast(callee_ty.params.len);
                const callee_results: u32 = @intCast(callee_ty.results.len);
                const arg_base: u32 = @intCast(self.vstack.items.len - callee_params);

                // Flush everything on vstack (operands below + args into contiguous frame slots).
                try self.flushAll();
                self.vstack.items.len = arg_base;

                try self.emitCheckpointCheck();
                try self.loadCtxU32(9, @offsetOf(RuntimeContext, "call_depth"));
                try self.asm_.compareImmediate32(9, baseline.max_call_frames);
                try self.emitTrapIfCond(.hs, .call_stack_exhausted);
                try self.emit32(0x1100_0400 | (9 << 5) | 9); // ADD W9, W9, #1
                try self.storeCtxU32(9, @offsetOf(RuntimeContext, "call_depth"));

                const arg_byte_off: u64 = @as(u64, self.total_locals + arg_base) * self.slot_stride;
                const entries_off: u15 = if (self.has_v128) @offsetOf(RuntimeContext, "call_entries_v128") else @offsetOf(RuntimeContext, "call_entries");
                const direct_fn_off: u15 = if (self.has_v128) @offsetOf(RuntimeContext, "call_direct_v128_fn") else @offsetOf(RuntimeContext, "call_direct_fn");
                if (target_idx >= self.mod.imported_funcs) {
                    const callee_def = target_idx - self.mod.imported_funcs;
                    if (callee_def == self.def_idx) {
                        try self.asm_.moveRegister64(0, 19);
                        try self.emitSlotPtr(1, arg_byte_off);
                        const bl_at = self.asm_.position();
                        const disp_bytes: isize = -@as(isize, @intCast(bl_at));
                        const disp_words: i32 = @intCast(@divExact(disp_bytes, 4));
                        try self.emit32(0x9400_0000 | (@as(u32, @bitCast(disp_words)) & 0x03ff_ffff));
                    } else {
                        self.asm_.load64(9, 19, entries_off) catch return error.FrameTooLarge;
                        const entry_off = @as(usize, callee_def) * 8;
                        if (entry_off <= 32760) {
                            self.asm_.load64(9, 9, @intCast(entry_off)) catch return error.FrameTooLarge;
                        } else {
                            try self.asm_.movImmediate64(10, entry_off);
                            try self.asm_.addRegister64(9, 9, 10);
                            self.asm_.load64(9, 9, 0) catch return error.FrameTooLarge;
                        }
                        const slow_br = try self.asm_.branchZero64Placeholder(9);
                        try self.asm_.moveRegister64(0, 19);
                        try self.emitSlotPtr(1, arg_byte_off);
                        try self.asm_.branchLinkRegister(9);
                        const done_br = try self.asm_.branchPlaceholder();

                        self.asm_.patchCompareBranch(slow_br, self.asm_.position()) catch return error.CodeTooLarge;
                        try self.asm_.moveRegister64(0, 19);
                        try self.asm_.movImmediate64(1, target_idx);
                        try self.emitSlotPtr(2, arg_byte_off);
                        self.asm_.load64(9, 19, direct_fn_off) catch return error.FrameTooLarge;
                        try self.asm_.branchLinkRegister(9);

                        self.asm_.patchBranch(done_br, self.asm_.position()) catch return error.CodeTooLarge;
                    }
                } else {
                    try self.asm_.moveRegister64(0, 19);
                    try self.asm_.movImmediate64(1, target_idx);
                    try self.emitSlotPtr(2, arg_byte_off);
                    self.asm_.load64(9, 19, direct_fn_off) catch return error.FrameTooLarge;
                    try self.asm_.branchLinkRegister(9);
                }

                // call_depth -= 1
                try self.loadCtxU32(9, @offsetOf(RuntimeContext, "call_depth"));
                try self.asm_.subtractImmediate32(9, 9, 1);
                try self.storeCtxU32(9, @offsetOf(RuntimeContext, "call_depth"));

                // Propagate trap code in w0 -> jump directly to shared_epilogue!
                const trap_br = try self.asm_.branchNotZero32Placeholder(0);
                try self.shared_epilogue_branches.append(self.allocator, trap_br);

                // Refresh cached mem0_base/len in case callee grew memory 0.
                if (self.uses_mem0 and !self.mem0_shared) {
                    self.asm_.load64(27, 19, @offsetOf(RuntimeContext, "mem0_base")) catch return error.FrameTooLarge;
                    self.asm_.load64(28, 19, @offsetOf(RuntimeContext, "mem0_len")) catch return error.FrameTooLarge;
                }

                var r: u32 = 0;
                while (r < callee_results) : (r += 1) {
                    const is_vec = callee_ty.results[r] == .v128;
                    try self.pushItem(if (is_vec) .{ .vspill = arg_base + r } else .{ .spill = arg_base + r });
                }
            },
            .call_indirect => {
                const ci = instr.imm.call_indirect;
                const callee_ty = self.mod.funcTypeAt(ci.type_index) orelse return error.Ineligible;
                const callee_params: u32 = @intCast(callee_ty.params.len);
                const callee_results: u32 = @intCast(callee_ty.results.len);

                try self.flushPrefix(self.vstack.items.len - 1);
                const elem_item = self.popItem();
                const arg_base: u32 = @intCast(self.vstack.items.len - callee_params);
                self.vstack.items.len = arg_base;

                try self.materializeInto(elem_item, 10); // w10 = elem_idx (Wait: checkpoint uses x10!)
                // Store elem_idx into temp slot above arg_base? No, check checkpoint BEFORE popping?
                // Even cleaner: materialize elem_idx into x3 AFTER checkpoint!
                // Wait: elem_item was already popped above; move into frame scratch or just store at [x20 + (total_locals + arg_base + callee_params)*8]!
                try self.storeFrameSlot(10, self.total_locals + arg_base + callee_params);
                try self.emitCheckpointCheck();
                try self.loadFrameSlot(3, self.total_locals + arg_base + callee_params);

                const arg_byte_off: u64 = @as(u64, self.total_locals + arg_base) * self.slot_stride;
                const indirect_fn_off: u15 = if (self.has_v128) @offsetOf(RuntimeContext, "call_indirect_v128_fn") else @offsetOf(RuntimeContext, "call_indirect_fn");
                try self.asm_.moveRegister64(0, 19);
                try self.asm_.movImmediate64(1, ci.table_index);
                try self.asm_.movImmediate64(2, ci.type_index);
                try self.emitSlotPtr(4, arg_byte_off);
                self.asm_.load64(9, 19, indirect_fn_off) catch return error.FrameTooLarge;
                try self.asm_.branchLinkRegister(9);

                const trap_br = try self.asm_.branchNotZero32Placeholder(0);
                try self.shared_epilogue_branches.append(self.allocator, trap_br);

                if (self.uses_mem0 and !self.mem0_shared) {
                    self.asm_.load64(27, 19, @offsetOf(RuntimeContext, "mem0_base")) catch return error.FrameTooLarge;
                    self.asm_.load64(28, 19, @offsetOf(RuntimeContext, "mem0_len")) catch return error.FrameTooLarge;
                }

                var r: u32 = 0;
                while (r < callee_results) : (r += 1) {
                    const is_vec = callee_ty.results[r] == .v128;
                    try self.pushItem(if (is_vec) .{ .vspill = arg_base + r } else .{ .spill = arg_base + r });
                }
            },
            .return_call => {
                const target_idx = instr.imm.idx;
                const callee_ty = funcTypeAtIndex(self.mod, target_idx) orelse return error.Ineligible;
                const callee_params: u32 = @intCast(callee_ty.params.len);
                const arg_base: u32 = @intCast(self.vstack.items.len - callee_params);

                try self.flushAll();
                try self.emitCheckpointCheck();

                // Copy args into current frame base [0 .. callee_params) (overlap-safe low-to-high).
                var i: u32 = 0;
                while (i < callee_params) : (i += 1) {
                    if (self.has_v128) {
                        try self.loadFrameVec128(28, self.total_locals + arg_base + i);
                        try self.storeFrameVec128(28, i);
                    } else {
                        try self.loadFrameSlot(9, self.total_locals + arg_base + i);
                        try self.storeFrameSlot(9, i);
                    }
                }

                const entries_off: u15 = if (self.has_v128) @offsetOf(RuntimeContext, "call_entries_v128") else @offsetOf(RuntimeContext, "call_entries");
                const direct_fn_off: u15 = if (self.has_v128) @offsetOf(RuntimeContext, "call_direct_v128_fn") else @offsetOf(RuntimeContext, "call_direct_fn");
                if (target_idx >= self.mod.imported_funcs) {
                    const callee_def = target_idx - self.mod.imported_funcs;
                    if (callee_def == self.def_idx) {
                        const br_at = try self.asm_.branchPlaceholder();
                        self.asm_.patchBranch(br_at, self.body_start_offset) catch return error.CodeTooLarge;
                    } else {
                        self.asm_.load64(9, 19, entries_off) catch return error.FrameTooLarge;
                        const entry_off = @as(usize, callee_def) * 8;
                        if (entry_off <= 32760) {
                            self.asm_.load64(9, 9, @intCast(entry_off)) catch return error.FrameTooLarge;
                        } else {
                            try self.asm_.movImmediate64(10, entry_off);
                            try self.asm_.addRegister64(9, 9, 10);
                            self.asm_.load64(9, 9, 0) catch return error.FrameTooLarge;
                        }
                        const slow_br = try self.asm_.branchZero64Placeholder(9);
                        try self.asm_.moveRegister64(0, 19);
                        try self.asm_.moveRegister64(1, 20);
                        try self.emitRestoreCalleeSaved();
                        try self.emit32(0xd61f_0000 | (9 << 5)); // BR X9

                        self.asm_.patchCompareBranch(slow_br, self.asm_.position()) catch return error.CodeTooLarge;
                        try self.asm_.moveRegister64(0, 19);
                        try self.asm_.movImmediate64(1, target_idx);
                        try self.asm_.moveRegister64(2, 20);
                        self.asm_.load64(9, 19, direct_fn_off) catch return error.FrameTooLarge;
                        try self.asm_.branchLinkRegister(9);
                        const done_br = try self.asm_.branchPlaceholder();
                        try self.shared_epilogue_uncond_branches.append(self.allocator, done_br);
                    }
                } else {
                    try self.asm_.moveRegister64(0, 19);
                    try self.asm_.movImmediate64(1, target_idx);
                    try self.asm_.moveRegister64(2, 20);
                    self.asm_.load64(9, 19, direct_fn_off) catch return error.FrameTooLarge;
                    try self.asm_.branchLinkRegister(9);
                    const done_br = try self.asm_.branchPlaceholder();
                    try self.shared_epilogue_uncond_branches.append(self.allocator, done_br);
                }

                self.reg_used = 0;
                self.freg_used = 0;
                self.currentFrame().is_unreachable = true;
            },
            .return_call_indirect => {
                const ci = instr.imm.call_indirect;
                const callee_ty = self.mod.funcTypeAt(ci.type_index) orelse return error.Ineligible;
                const callee_params: u32 = @intCast(callee_ty.params.len);

                try self.flushAll();
                const elem_item = self.popItem();
                const arg_base: u32 = @intCast(self.vstack.items.len - callee_params);
                try self.materializeInto(elem_item, 10);
                // Preserve elem_idx across checkpoint and arg copy in slot above args.
                const elem_slot = self.total_locals + arg_base + callee_params;
                try self.storeFrameSlot(10, elem_slot);
                try self.emitCheckpointCheck();

                // Copy args into current frame base [0 .. callee_params).
                var i: u32 = 0;
                while (i < callee_params) : (i += 1) {
                    if (self.has_v128) {
                        try self.loadFrameVec128(28, self.total_locals + arg_base + i);
                        try self.storeFrameVec128(28, i);
                    } else {
                        try self.loadFrameSlot(9, self.total_locals + arg_base + i);
                        try self.storeFrameSlot(9, i);
                    }
                }

                // Resolve via runtimeResolveIndirect[_v128](ctx, table_idx, type_idx, elem_idx, x20) -> usize
                //   0 => trap/error in bridge (return TrapCode.external_error)
                //   1 => executed via bridge cleanly (return TrapCode.ok)
                //  >1 => aligned native EntryFn pointer -> O(1) tail jump via BR X9
                const resolve_off: u15 = if (self.has_v128) @offsetOf(RuntimeContext, "resolve_indirect_v128_fn") else @offsetOf(RuntimeContext, "resolve_indirect_fn");
                try self.asm_.moveRegister64(0, 19);
                try self.asm_.movImmediate64(1, ci.table_index);
                try self.asm_.movImmediate64(2, ci.type_index);
                try self.loadFrameSlot(3, elem_slot);
                try self.asm_.moveRegister64(4, 20);
                self.asm_.load64(9, 19, resolve_off) catch return error.FrameTooLarge;
                try self.asm_.branchLinkRegister(9);

                const non_zero = try self.asm_.branchNotZero64Placeholder(0);
                try self.asm_.movImmediate32(0, @intFromEnum(TrapCode.external_error));
                const err_br = try self.asm_.branchPlaceholder();
                try self.shared_epilogue_uncond_branches.append(self.allocator, err_br);
                self.asm_.patchCompareBranch(non_zero, self.asm_.position()) catch return error.CodeTooLarge;

                try self.asm_.compareImmediate64(0, 1);
                const is_native = try self.asm_.branchConditionPlaceholder(.ne);
                try self.asm_.movImmediate32(0, @intFromEnum(TrapCode.ok));
                const ok_br = try self.asm_.branchPlaceholder();
                try self.shared_epilogue_uncond_branches.append(self.allocator, ok_br);
                self.asm_.patchConditionBranch(is_native, self.asm_.position()) catch return error.CodeTooLarge;

                try self.asm_.moveRegister64(9, 0);
                try self.asm_.moveRegister64(0, 19);
                try self.asm_.moveRegister64(1, 20);
                try self.emitRestoreCalleeSaved();
                try self.emit32(0xd61f_0000 | (9 << 5)); // BR X9

                self.reg_used = 0;
                self.freg_used = 0;
                self.currentFrame().is_unreachable = true;
            },
            .memory_copy => {
                const immediate = instr.imm.indices;
                try self.flushAll();
                const len_item = self.popItem();
                const src_item = self.popItem();
                const dst_item = self.popItem();
                try self.materializeInto(len_item, 5);
                try self.materializeInto(src_item, 4);
                try self.materializeInto(dst_item, 3);
                try self.asm_.moveRegister64(0, 19);
                try self.asm_.movImmediate64(1, immediate.first);
                try self.asm_.movImmediate64(2, immediate.second);
                self.asm_.load64(9, 19, @offsetOf(RuntimeContext, "memory_copy_fn")) catch return error.FrameTooLarge;
                try self.asm_.branchLinkRegister(9);
                const trap_br = try self.asm_.branchNotZero32Placeholder(0);
                try self.shared_epilogue_branches.append(self.allocator, trap_br);
            },
            .memory_fill => {
                const mem_idx: u32 = if (instr.imm == .idx) instr.imm.idx else 0;
                try self.flushAll();
                const len_item = self.popItem();
                const val_item = self.popItem();
                const dst_item = self.popItem();
                try self.materializeInto(len_item, 4);
                try self.materializeInto(val_item, 3);
                try self.materializeInto(dst_item, 2);
                try self.asm_.moveRegister64(0, 19);
                try self.asm_.movImmediate64(1, mem_idx);
                self.asm_.load64(9, 19, @offsetOf(RuntimeContext, "memory_fill_fn")) catch return error.FrameTooLarge;
                try self.asm_.branchLinkRegister(9);
                const trap_br = try self.asm_.branchNotZero32Placeholder(0);
                try self.shared_epilogue_branches.append(self.allocator, trap_br);
            },
            .memory_init => {
                const immediate = instr.imm.indices;
                try self.flushAll();
                const len_item = self.popItem();
                const src_item = self.popItem();
                const dst_item = self.popItem();
                try self.materializeInto(len_item, 5);
                try self.materializeInto(src_item, 4);
                try self.materializeInto(dst_item, 3);
                try self.asm_.moveRegister64(0, 19);
                try self.asm_.movImmediate64(1, immediate.first);
                try self.asm_.movImmediate64(2, immediate.second);
                self.asm_.load64(9, 19, @offsetOf(RuntimeContext, "memory_init_fn")) catch return error.FrameTooLarge;
                try self.asm_.branchLinkRegister(9);
                const trap_br = try self.asm_.branchNotZero32Placeholder(0);
                try self.shared_epilogue_branches.append(self.allocator, trap_br);
            },
            .data_drop => {
                try self.flushAll();
                try self.asm_.moveRegister64(0, 19);
                try self.asm_.movImmediate64(1, instr.imm.idx);
                self.asm_.load64(9, 19, @offsetOf(RuntimeContext, "data_drop_fn")) catch return error.FrameTooLarge;
                try self.asm_.branchLinkRegister(9);
            },
            .drop => {
                const item = self.popItem();
                switch (item) {
                    .reg => |r| self.freeReg(r),
                    .freg, .vreg => |fr| self.freeFReg(fr),
                    else => {},
                }
            },
            .select, .typed_select => {
                const c_item = self.popItem();
                const b_item = self.popItem();
                const a_item = self.popItem();
                if (c_item == .const_u64) {
                    if (@as(u32, @truncate(c_item.const_u64)) != 0) {
                        switch (b_item) {
                            .reg => |r| self.freeReg(r),
                            .freg, .vreg => |fr| self.freeFReg(fr),
                            else => {},
                        }
                        try self.pushItem(a_item);
                    } else {
                        switch (a_item) {
                            .reg => |r| self.freeReg(r),
                            .freg, .vreg => |fr| self.freeFReg(fr),
                            else => {},
                        }
                        try self.pushItem(b_item);
                    }
                    return;
                }
                try self.emitSelectCommon(instr, a_item, b_item, .{ .value = c_item }, instrs, pc, pc.*);
            },
            .local_get => {
                const lidx = instr.imm.idx;
                switch (self.local_locs[lidx]) {
                    .gpr => try self.pushItem(.{ .local_reg = lidx }),
                    .fpr => try self.pushItem(.{ .flocal_reg = lidx }),
                    .vpr => try self.pushItem(.{ .vlocal_reg = lidx }),
                    .frame => {
                        const fty = self.mod.funcTypeAt(self.mod.funcs[self.def_idx]).?;
                        const body = &self.mod.code[self.def_idx];
                        const vt = if (lidx < self.param_count) fty.params[lidx] else body.locals[lidx - self.param_count];
                        if (vt == .v128) {
                            const vd = try self.allocVReg();
                            try self.loadFrameVec128(vd, lidx);
                            try self.pushItem(.{ .vreg = vd });
                        } else if (isFloatValType(vt)) {
                            const fd = try self.allocFReg();
                            try self.loadFrameFloat64(fd, lidx);
                            try self.pushItem(.{ .freg = fd });
                        } else {
                            const rd = try self.allocReg();
                            try self.loadFrameSlot(rd, lidx);
                            try self.pushItem(.{ .reg = rd });
                        }
                    },
                }
            },
            .local_set => {
                const lidx = instr.imm.idx;
                const val = self.popItem();
                switch (self.local_locs[lidx]) {
                    .gpr => |r| {
                        try self.materializeLocalAliases(lidx);
                        try self.materializeInto(val, r);
                    },
                    .fpr => |fr| {
                        try self.materializeLocalAliases(lidx);
                        try self.materializeIntoFloat(val, fr);
                    },
                    .vpr => |vr| {
                        try self.materializeLocalAliases(lidx);
                        try self.materializeIntoVec(val, vr);
                    },
                    .frame => try self.storeItemToSlot(val, lidx),
                }
            },
            .local_tee => {
                const lidx = instr.imm.idx;
                const val = self.popItem();
                switch (self.local_locs[lidx]) {
                    .gpr => |r| {
                        try self.materializeLocalAliases(lidx);
                        try self.materializeInto(val, r);
                        try self.pushItem(.{ .local_reg = lidx });
                    },
                    .fpr => |fr| {
                        try self.materializeLocalAliases(lidx);
                        try self.materializeIntoFloat(val, fr);
                        try self.pushItem(.{ .flocal_reg = lidx });
                    },
                    .vpr => |vr| {
                        try self.materializeLocalAliases(lidx);
                        try self.materializeIntoVec(val, vr);
                        try self.pushItem(.{ .vlocal_reg = lidx });
                    },
                    .frame => {
                        const fty = self.mod.funcTypeAt(self.mod.funcs[self.def_idx]).?;
                        const body = &self.mod.code[self.def_idx];
                        const vt = if (lidx < self.param_count) fty.params[lidx] else body.locals[lidx - self.param_count];
                        if (vt == .v128 or val == .vconst_reg or val == .vreg or val == .vlocal_reg) {
                            if (val == .vconst_reg) {
                                try self.storeFrameVec128(val.vconst_reg, lidx);
                                try self.pushItem(val);
                            } else {
                                const vr = try self.allocVReg();
                                try self.materializeIntoVec(val, vr);
                                try self.storeFrameVec128(vr, lidx);
                                try self.pushItem(.{ .vreg = vr });
                            }
                        } else if (val == .freg or val == .flocal_reg) {
                            const fr = try self.allocFReg();
                            try self.materializeIntoFloat(val, fr);
                            try self.storeFrameFloat64(fr, lidx);
                            try self.pushItem(.{ .freg = fr });
                        } else {
                            const r = try self.allocReg();
                            try self.materializeInto(val, r);
                            try self.storeFrameSlot(r, lidx);
                            try self.pushItem(.{ .reg = r });
                        }
                    },
                }
            },
            .global_get => {
                const gidx = instr.imm.idx;
                const gty = self.mod.globalType(gidx);
                const gvt = gty.val;
                self.asm_.load64(9, 19, @offsetOf(RuntimeContext, "globals")) catch return error.FrameTooLarge;
                const goff = @as(usize, gidx) * 8;
                if (goff <= 32760) {
                    self.asm_.load64(9, 9, @intCast(goff)) catch return error.FrameTooLarge;
                } else {
                    try self.asm_.movImmediate64(10, goff);
                    try self.asm_.addRegister64(9, 9, 10);
                    self.asm_.load64(9, 9, 0) catch return error.FrameTooLarge;
                }
                if (gvt == .v128) {
                    const vd = try self.allocVReg();
                    if (gty.mutable) {
                        // Mutable v128 global: DMB ISH; LDR Qd, [X9]; DMB ISH (#270)
                        try self.emit32(0xd503_3bbf);
                        try self.emit32(@as(u32, 0x3dc0_0000) | (9 << 5) | vd);
                        try self.emit32(0xd503_3bbf);
                    } else {
                        // Immutable v128 global: LDR Qd, [X9]
                        try self.emit32(@as(u32, 0x3dc0_0000) | (9 << 5) | vd);
                    }
                    try self.pushItem(.{ .vreg = vd });
                } else if (isFloatValType(gvt)) {
                    const fd = try self.allocFReg();
                    if (gty.mutable) {
                        // LDAR X10, [X9]; FMOV Dfd, X10 (#270)
                        try self.emit32(@as(u32, 0xc8df_fc00) | (9 << 5) | 10);
                        try self.emit32(@as(u32, 0x9e67_0000) | (10 << 5) | fd);
                    } else {
                        self.asm_.loadFloat64(fd, 9, 0) catch return error.FrameTooLarge;
                    }
                    try self.pushItem(.{ .freg = fd });
                } else {
                    const rd = try self.allocReg();
                    if (gty.mutable) {
                        // LDAR Xrd, [X9] (#270)
                        try self.emit32(@as(u32, 0xc8df_fc00) | (9 << 5) | rd);
                    } else {
                        self.asm_.load64(rd, 9, 0) catch return error.FrameTooLarge;
                    }
                    try self.pushItem(.{ .reg = rd });
                }
            },
            .global_set => {
                const gidx = instr.imm.idx;
                const gty = self.mod.globalType(gidx);
                const gvt = gty.val;
                const val = self.popItem();
                self.asm_.load64(9, 19, @offsetOf(RuntimeContext, "globals")) catch return error.FrameTooLarge;
                const goff = @as(usize, gidx) * 8;
                if (goff <= 32760) {
                    self.asm_.load64(9, 9, @intCast(goff)) catch return error.FrameTooLarge;
                } else {
                    try self.asm_.movImmediate64(10, goff);
                    try self.asm_.addRegister64(9, 9, 10);
                    self.asm_.load64(9, 9, 0) catch return error.FrameTooLarge;
                }
                if (gvt == .v128) {
                    const vr = try self.materializeReadVec(val);
                    defer if (vr.owned) self.freeFReg(vr.reg);
                    // Mutable v128 global: DMB ISH; STR Qvr, [X9]; DMB ISH (#270)
                    try self.emit32(0xd503_3bbf);
                    try self.emit32(@as(u32, 0x3d80_0000) | (9 << 5) | vr.reg);
                    try self.emit32(0xd503_3bbf);
                } else if (val == .freg or val == .flocal_reg) {
                    const vr = try self.materializeReadFloat(val);
                    defer if (vr.owned) self.freeFReg(vr.reg);
                    // FMOV X10, Dvr; STLR X10, [X9] (#270)
                    try self.emit32(@as(u32, 0x9e66_0000) | (@as(u32, vr.reg) << 5) | 10);
                    try self.emit32(@as(u32, 0xc89f_fc00) | (9 << 5) | 10);
                } else {
                    const vr = try self.materializeRead(val);
                    defer if (vr.owned) self.freeReg(vr.reg);
                    // STLR Xvr, [X9] (#270)
                    try self.emit32(@as(u32, 0xc89f_fc00) | (9 << 5) | vr.reg);
                }
            },

            // ---- Linear memory (cached x27/x28 for 32-bit mem0, mem_views for multi-memory/memory64) ----
            .i32_load => try self.emitMemLoad(instr.imm.memarg, 4, 0xb860_6800, instrs, pc),
            .i64_load => try self.emitMemLoad(instr.imm.memarg, 8, 0xf860_6800, instrs, pc),
            .f32_load => try self.emitMemFloatLoad(instr.imm.memarg, 4, 0xbc60_6800, instrs, pc),
            .f64_load => try self.emitMemFloatLoad(instr.imm.memarg, 8, 0xfc60_6800, instrs, pc),
            .i32_load8_s => try self.emitMemLoad(instr.imm.memarg, 1, 0x38e0_6800, instrs, pc),
            .i32_load8_u => try self.emitMemLoad(instr.imm.memarg, 1, 0x3860_6800, instrs, pc),
            .i32_load16_s => try self.emitMemLoad(instr.imm.memarg, 2, 0x78e0_6800, instrs, pc),
            .i32_load16_u => try self.emitMemLoad(instr.imm.memarg, 2, 0x7860_6800, instrs, pc),
            .i64_load8_s => try self.emitMemLoad(instr.imm.memarg, 1, 0x38a0_6800, instrs, pc),
            .i64_load8_u => try self.emitMemLoad(instr.imm.memarg, 1, 0x3860_6800, instrs, pc),
            .i64_load16_s => try self.emitMemLoad(instr.imm.memarg, 2, 0x78a0_6800, instrs, pc),
            .i64_load16_u => try self.emitMemLoad(instr.imm.memarg, 2, 0x7860_6800, instrs, pc),
            .i64_load32_s => try self.emitMemLoad(instr.imm.memarg, 4, 0xb8a0_6800, instrs, pc),
            .i64_load32_u => try self.emitMemLoad(instr.imm.memarg, 4, 0xb860_6800, instrs, pc),
            .i32_store, .i64_store32 => try self.emitMemStore(instr.imm.memarg, 4, 0xb820_6800),
            .i64_store => try self.emitMemStore(instr.imm.memarg, 8, 0xf820_6800),
            .f32_store => try self.emitMemFloatStore(instr.imm.memarg, 4, 0xbc20_6800),
            .f64_store => try self.emitMemFloatStore(instr.imm.memarg, 8, 0xfc20_6800),
            .i32_store8, .i64_store8 => try self.emitMemStore(instr.imm.memarg, 1, 0x3820_6800),
            .i32_store16, .i64_store16 => try self.emitMemStore(instr.imm.memarg, 2, 0x7820_6800),
            .memory_size => {
                const mem_idx: u32 = if (self.mod.features.multi_memory and instr.imm == .idx) instr.imm.idx else 0;
                const mt = memTypeAt(self.mod, mem_idx) orelse return error.Ineligible;
                const rd = try self.allocReg();
                if (mem_idx == 0 and mt.address == .i32) {
                    if (self.mem0_shared) {
                        // LDAR Xd, [X28]; LSR Xd, Xd, #16
                        try self.emit32(@as(u32, 0xc8df_fc00) | (28 << 5) | rd);
                        try self.emit32(@as(u32, 0xd350_fc00) | (@as(u32, rd) << 5) | rd);
                    } else {
                        // LSR Xd, X28, #16
                        try self.emit32(@as(u32, 0xd350_fc00) | (@as(u32, 28) << 5) | rd);
                    }
                } else {
                    try self.emitLoadMemLenFromViews(mem_idx, mt, rd);
                    // LSR Xd, Xd, #16
                    try self.emit32(@as(u32, 0xd350_fc00) | (@as(u32, rd) << 5) | rd);
                }
                try self.pushItem(.{ .reg = rd });
            },
            .memory_grow => {
                const mem_idx: u32 = if (self.mod.features.multi_memory and instr.imm == .idx) instr.imm.idx else 0;
                const mt = memTypeAt(self.mod, mem_idx) orelse return error.Ineligible;
                // Flush scratch regs below delta before calling C runtime helper!
                try self.flushPrefix(self.vstack.items.len - 1);
                const delta = self.popItem();
                try self.materializeInto(delta, 2);
                if (mt.address == .i32) try self.emitZeroExt32(2, 2);
                try self.asm_.moveRegister64(0, 19);
                try self.asm_.movImmediate64(1, mem_idx);
                self.asm_.load64(9, 19, @offsetOf(RuntimeContext, "memory_grow_fn")) catch return error.FrameTooLarge;
                try self.asm_.branchLinkRegister(9);
                if (mt.address == .i32) try self.emitZeroExt32(0, 0);
                // Refresh cached mem0_base/len for unshared 32-bit mem0 (shared base/len_ptr are immutable!).
                if (self.uses_mem0 and !self.mem0_shared) {
                    self.asm_.load64(27, 19, @offsetOf(RuntimeContext, "mem0_base")) catch return error.FrameTooLarge;
                    self.asm_.load64(28, 19, @offsetOf(RuntimeContext, "mem0_len")) catch return error.FrameTooLarge;
                }
                // Reserve x0 as the allocated result scratch register!
                std.debug.assert((self.reg_used & 1) == 0);
                self.reg_used |= 1;
                try self.pushItem(.{ .reg = 0 });
            },

            // ---- Constants (zero code emitted!) ----
            .i32_const => try self.pushItem(.{ .const_u64 = @as(u32, @bitCast(instr.imm.i32)) }),
            .i64_const => try self.pushItem(.{ .const_u64 = @bitCast(instr.imm.i64) }),
            .f32_const => try self.pushItem(.{ .const_u64 = @as(u32, @bitCast(instr.imm.f32)) }),
            .f64_const => try self.pushItem(.{ .const_u64 = @bitCast(instr.imm.f64) }),

            // ---- Comparisons (fused cmp+select, constant folding, dest-local fusion!) ----
            .i32_eqz, .i64_eqz => {
                if (self.vstack.items[self.vstack.items.len - 1] == .const_u64) {
                    const v = self.popItem().const_u64;
                    const is_zero: u64 = if (instr.op == .i32_eqz)
                        @intFromBool(@as(u32, @truncate(v)) == 0)
                    else
                        @intFromBool(v == 0);
                    try self.pushItem(.{ .const_u64 = is_zero });
                    return;
                }
                if (pc.* + 1 < instrs.len and (instrs[pc.* + 1].op == .select or instrs[pc.* + 1].op == .typed_select)) {
                    const cmp_a = self.popItem();
                    const b_item = self.popItem();
                    const a_item = self.popItem();
                    try self.emitSelectCommon(
                        instrs[pc.* + 1],
                        a_item,
                        b_item,
                        .{ .compare = .{ .op = instr.op, .lhs = cmp_a, .rhs = .{ .const_u64 = 0 } } },
                        instrs,
                        pc,
                        pc.* + 1,
                    );
                    return;
                }
                const cmp_a = self.popItem();
                const fused = try self.tryFuseDestLocal(instrs, pc.*);
                const cond = try self.emitCompareFlagsFromItems(instr.op, cmp_a, .{ .const_u64 = 0 });
                const rd = if (fused) |k| self.pinnedGpr(k) else try self.allocReg();
                try self.asm_.conditionalSet32(rd, cond);
                if (fused != null) pc.* += 1 else try self.pushItem(.{ .reg = rd });
            },
            .i32_eq, .i32_ne, .i32_lt_s, .i32_lt_u, .i32_gt_s, .i32_gt_u, .i32_le_s, .i32_le_u, .i32_ge_s, .i32_ge_u,
            .i64_eq, .i64_ne, .i64_lt_s, .i64_lt_u, .i64_gt_s, .i64_gt_u, .i64_le_s, .i64_le_u, .i64_ge_s, .i64_ge_u,
            .f32_eq, .f32_ne, .f32_lt, .f32_gt, .f32_le, .f32_ge,
            .f64_eq, .f64_ne, .f64_lt, .f64_gt, .f64_le, .f64_ge,
            => {
                if (pc.* + 1 < instrs.len and (instrs[pc.* + 1].op == .select or instrs[pc.* + 1].op == .typed_select)) {
                    const cmp_b = self.popItem();
                    const cmp_a = self.popItem();
                    const b_item = self.popItem();
                    const a_item = self.popItem();
                    try self.emitSelectCommon(
                        instrs[pc.* + 1],
                        a_item,
                        b_item,
                        .{ .compare = .{ .op = instr.op, .lhs = cmp_a, .rhs = cmp_b } },
                        instrs,
                        pc,
                        pc.* + 1,
                    );
                    return;
                }
                const cmp_b = self.popItem();
                const cmp_a = self.popItem();
                const fused = try self.tryFuseDestLocal(instrs, pc.*);
                const cond = try self.emitCompareFlagsFromItems(instr.op, cmp_a, cmp_b);
                const rd = if (fused) |k| self.pinnedGpr(k) else try self.allocReg();
                try self.asm_.conditionalSet32(rd, cond);
                if (fused != null) pc.* += 1 else try self.pushItem(.{ .reg = rd });
            },

            // ---- i32 ALU (constant folding + immediate + strength reduction + dest-local fusion!) ----
            .i32_add => try self.emitIntBin32(.add, instrs, pc),
            .i32_sub => try self.emitIntBin32(.sub, instrs, pc),
            .i32_mul => try self.emitIntBin32(.mul, instrs, pc),
            .i32_and => try self.emitIntBin32(.bit_and, instrs, pc),
            .i32_or => try self.emitIntBin32(.bit_or, instrs, pc),
            .i32_xor => try self.emitIntBin32(.bit_xor, instrs, pc),
            .i32_shl => try self.emitIntBin32(.shl, instrs, pc),
            .i32_shr_s => try self.emitIntBin32(.shr_s, instrs, pc),
            .i32_shr_u => try self.emitIntBin32(.shr_u, instrs, pc),
            .i32_rotl => try self.emitIntBin32(.rotl, instrs, pc),
            .i32_rotr => try self.emitIntBin32(.rotr, instrs, pc),

            // ---- i64 ALU ----
            .i64_add => try self.emitIntBin64(.add, instrs, pc),
            .i64_sub => try self.emitIntBin64(.sub, instrs, pc),
            .i64_mul => try self.emitIntBin64(.mul, instrs, pc),
            .i64_and => try self.emitIntBin64(.bit_and, instrs, pc),
            .i64_or => try self.emitIntBin64(.bit_or, instrs, pc),
            .i64_xor => try self.emitIntBin64(.bit_xor, instrs, pc),
            .i64_shl => try self.emitIntBin64(.shl, instrs, pc),
            .i64_shr_s => try self.emitIntBin64(.shr_s, instrs, pc),
            .i64_shr_u => try self.emitIntBin64(.shr_u, instrs, pc),
            .i64_rotl => try self.emitIntBin64(.rotl, instrs, pc),
            .i64_rotr => try self.emitIntBin64(.rotr, instrs, pc),

            // ---- Div / Rem (constant folding, strength reduction, trap elision, dest-local fusion) ----
            .i32_div_s, .i32_div_u, .i32_rem_s, .i32_rem_u => try self.emitDivRem32(instr.op, instrs, pc),
            .i64_div_s, .i64_div_u, .i64_rem_s, .i64_rem_u => try self.emitDivRem64(instr.op, instrs, pc),

            // ---- Unary bitops & conversions ----
            .i32_clz => try self.emitUnaryInt(0x5ac0_1000, false),
            .i32_ctz => {
                const a = self.popItem();
                const ar = try self.materializeRead(a);
                const rd = if (ar.owned) ar.reg else try self.allocReg();
                try self.emit32(0x5ac0_0000 | (@as(u32, ar.reg) << 5) | rd); // RBIT Wd, Wn
                try self.emit32(0x5ac0_1000 | (@as(u32, rd) << 5) | rd); // CLZ Wd, Wd
                try self.pushItem(.{ .reg = rd });
            },
            .i32_popcnt => {
                const a = self.popItem();
                const ar = try self.materializeRead(a);
                const rd = if (ar.owned) ar.reg else try self.allocReg();
                try self.emitZeroExt32(rd, ar.reg);
                try self.asm_.moveFloatFromRegister64(28, rd);
                try self.emit32(@as(u32, 0x0e20_5800) | (28 << 5) | 28); // CNT V28.8B, V28.8B
                try self.emit32(@as(u32, 0x0e31_b800) | (28 << 5) | 28); // ADDV B28, V28.8B
                try self.asm_.moveRegisterFromFloat64(rd, 28);
                try self.pushItem(.{ .reg = rd });
            },
            .i64_clz => try self.emitUnaryInt(0xdac0_1000, true),
            .i64_ctz => {
                const a = self.popItem();
                const ar = try self.materializeRead(a);
                const rd = if (ar.owned) ar.reg else try self.allocReg();
                try self.emit32(0xdac0_0000 | (@as(u32, ar.reg) << 5) | rd); // RBIT Xd, Xn
                try self.emit32(0xdac0_1000 | (@as(u32, rd) << 5) | rd); // CLZ Xd, Xd
                try self.pushItem(.{ .reg = rd });
            },
            .i64_popcnt => {
                const a = self.popItem();
                const ar = try self.materializeRead(a);
                const rd = if (ar.owned) ar.reg else try self.allocReg();
                try self.asm_.moveFloatFromRegister64(28, ar.reg);
                try self.emit32(@as(u32, 0x0e20_5800) | (28 << 5) | 28);
                try self.emit32(@as(u32, 0x0e31_b800) | (28 << 5) | 28);
                try self.asm_.moveRegisterFromFloat64(rd, 28);
                try self.pushItem(.{ .reg = rd });
            },
            // ---- f32 unary & binary (FP register-allocated + dest-local fusion!) ----
            .f32_abs => try self.emitFloatUnary(0x1e20_c000, instrs, pc),
            .f32_neg => try self.emitFloatUnary(0x1e21_4000, instrs, pc),
            .f32_sqrt => try self.emitFloatUnary(0x1e21_c000, instrs, pc),
            .f32_nearest => try self.emitFloatUnary(0x1e24_4000, instrs, pc),
            .f32_ceil => try self.emitFloatUnary(0x1e24_c000, instrs, pc),
            .f32_floor => try self.emitFloatUnary(0x1e25_4000, instrs, pc),
            .f32_trunc => try self.emitFloatUnary(0x1e25_c000, instrs, pc),
            .f32_add => try self.emitFloatBin(0x1e20_2800, instrs, pc),
            .f32_sub => try self.emitFloatBin(0x1e20_3800, instrs, pc),
            .f32_mul => try self.emitFloatBin(0x1e20_0800, instrs, pc),
            .f32_div => try self.emitFloatBin(0x1e20_1800, instrs, pc),
            .f32_min => try self.emitFloatBin(0x1e20_5800, instrs, pc),
            .f32_max => try self.emitFloatBin(0x1e20_4800, instrs, pc),
            .f32_copysign => try self.emitFloatCopysign(false),
            // ---- f64 unary & binary (FP register-allocated + dest-local fusion!) ----
            .f64_abs => try self.emitFloatUnary(0x1e60_c000, instrs, pc),
            .f64_neg => try self.emitFloatUnary(0x1e61_4000, instrs, pc),
            .f64_sqrt => try self.emitFloatUnary(0x1e61_c000, instrs, pc),
            .f64_nearest => try self.emitFloatUnary(0x1e64_4000, instrs, pc),
            .f64_ceil => try self.emitFloatUnary(0x1e64_c000, instrs, pc),
            .f64_floor => try self.emitFloatUnary(0x1e65_4000, instrs, pc),
            .f64_trunc => try self.emitFloatUnary(0x1e65_c000, instrs, pc),
            .f64_add => try self.emitFloatBin(0x1e60_2800, instrs, pc),
            .f64_sub => try self.emitFloatBin(0x1e60_3800, instrs, pc),
            .f64_mul => try self.emitFloatBin(0x1e60_0800, instrs, pc),
            .f64_div => try self.emitFloatBin(0x1e60_1800, instrs, pc),
            .f64_min => try self.emitFloatBin(0x1e60_5800, instrs, pc),
            .f64_max => try self.emitFloatBin(0x1e60_4800, instrs, pc),
            .f64_copysign => try self.emitFloatCopysign(true),

            // ---- Int <-> Float conversions & reinterprets ----
            .i32_trunc_f32_s => try self.emitTruncFloatToInt(false, false, true, @as(u32, @bitCast(@as(f32, -2147483648.0))), true, @as(u32, @bitCast(@as(f32, 2147483648.0)))),
            .i32_trunc_f32_u => try self.emitTruncFloatToInt(false, false, false, @as(u32, @bitCast(@as(f32, -1.0))), false, @as(u32, @bitCast(@as(f32, 4294967296.0)))),
            .i32_trunc_f64_s => try self.emitTruncFloatToInt(true, false, true, @bitCast(@as(f64, -2147483649.0)), false, @bitCast(@as(f64, 2147483648.0))),
            .i32_trunc_f64_u => try self.emitTruncFloatToInt(true, false, false, @bitCast(@as(f64, -1.0)), false, @bitCast(@as(f64, 4294967296.0))),
            .i64_trunc_f32_s => try self.emitTruncFloatToInt(false, true, true, @as(u32, @bitCast(@as(f32, -9223372036854775808.0))), true, @as(u32, @bitCast(@as(f32, 9223372036854775808.0)))),
            .i64_trunc_f32_u => try self.emitTruncFloatToInt(false, true, false, @as(u32, @bitCast(@as(f32, -1.0))), false, @as(u32, @bitCast(@as(f32, 18446744073709551616.0)))),
            .i64_trunc_f64_s => try self.emitTruncFloatToInt(true, true, true, @bitCast(@as(f64, -9223372036854775808.0)), true, @bitCast(@as(f64, 9223372036854775808.0))),
            .i64_trunc_f64_u => try self.emitTruncFloatToInt(true, true, false, @bitCast(@as(f64, -1.0)), false, @bitCast(@as(f64, 18446744073709551616.0))),
            .i32_trunc_sat_f32_s, .i32_trunc_sat_f32_u, .i64_trunc_sat_f32_s, .i64_trunc_sat_f32_u,
            .i32_trunc_sat_f64_s, .i32_trunc_sat_f64_u, .i64_trunc_sat_f64_s, .i64_trunc_sat_f64_u,
            => {
                const a = self.popItem();
                const ar = try self.materializeReadFloat(a);
                defer if (ar.owned) self.freeFReg(ar.reg);
                const rd = try self.allocReg();
                const base: u32 = switch (instr.op) {
                    .i32_trunc_sat_f32_s => 0x1e38_0000,
                    .i32_trunc_sat_f32_u => 0x1e39_0000,
                    .i64_trunc_sat_f32_s => 0x9e38_0000,
                    .i64_trunc_sat_f32_u => 0x9e39_0000,
                    .i32_trunc_sat_f64_s => 0x1e78_0000,
                    .i32_trunc_sat_f64_u => 0x1e79_0000,
                    .i64_trunc_sat_f64_s => 0x9e78_0000,
                    .i64_trunc_sat_f64_u => 0x9e79_0000,
                    else => unreachable,
                };
                try self.emit32(base | (@as(u32, ar.reg) << 5) | rd);
                try self.pushItem(.{ .reg = rd });
            },
            .f32_convert_i32_s, .f32_convert_i32_u, .f32_convert_i64_s, .f32_convert_i64_u,
            .f64_convert_i32_s, .f64_convert_i32_u, .f64_convert_i64_s, .f64_convert_i64_u,
            => {
                const a = self.popItem();
                const ar = try self.materializeRead(a);
                defer if (ar.owned) self.freeReg(ar.reg);
                const fd = try self.allocFReg();
                const base: u32 = switch (instr.op) {
                    .f32_convert_i32_s => 0x1e22_0000,
                    .f32_convert_i32_u => 0x1e23_0000,
                    .f32_convert_i64_s => 0x9e22_0000,
                    .f32_convert_i64_u => 0x9e23_0000,
                    .f64_convert_i32_s => 0x1e62_0000,
                    .f64_convert_i32_u => 0x1e63_0000,
                    .f64_convert_i64_s => 0x9e62_0000,
                    .f64_convert_i64_u => 0x9e63_0000,
                    else => unreachable,
                };
                try self.emit32(base | (@as(u32, ar.reg) << 5) | fd);
                try self.pushItem(.{ .freg = fd });
            },
            .f32_demote_f64 => try self.emitFloatUnary(0x1e62_4000, instrs, pc),
            .f64_promote_f32 => try self.emitFloatUnary(0x1e22_c000, instrs, pc),
            .i32_reinterpret_f32 => {
                const a = self.popItem();
                if (a == .const_u64) {
                    try self.pushItem(.{ .const_u64 = @as(u32, @truncate(a.const_u64)) });
                } else {
                    const ar = try self.materializeRead(a);
                    const rd = if (ar.owned) ar.reg else try self.allocReg();
                    try self.emitZeroExt32(rd, ar.reg);
                    try self.pushItem(.{ .reg = rd });
                }
            },
            .f32_reinterpret_i32 => {
                const a = self.popItem();
                if (a == .const_u64) {
                    try self.pushItem(.{ .const_u64 = @as(u32, @truncate(a.const_u64)) });
                } else {
                    const ar = try self.materializeRead(a);
                    defer if (ar.owned) self.freeReg(ar.reg);
                    const fd = try self.allocFReg();
                    try self.emitFmovSFromW(fd, ar.reg);
                    try self.pushItem(.{ .freg = fd });
                }
            },
            .i64_reinterpret_f64 => {
                const a = self.popItem();
                if (a == .const_u64) {
                    try self.pushItem(a);
                } else {
                    const ar = try self.materializeRead(a);
                    const rd = if (ar.owned) ar.reg else blk: {
                        const r = try self.allocReg();
                        try self.asm_.moveRegister64(r, ar.reg);
                        break :blk r;
                    };
                    try self.pushItem(.{ .reg = rd });
                }
            },
            .f64_reinterpret_i64 => {
                const a = self.popItem();
                if (a == .const_u64) {
                    try self.pushItem(a);
                } else {
                    const ar = try self.materializeReadFloat(a);
                    const fd = if (ar.owned) ar.reg else blk: {
                        const fr = try self.allocFReg();
                        try self.emitFmovD(fr, ar.reg);
                        break :blk fr;
                    };
                    try self.pushItem(.{ .freg = fd });
                }
            },
            .i32_wrap_i64 => {
                const a = self.popItem();
                if (a == .const_u64) {
                    try self.pushItem(.{ .const_u64 = @as(u32, @truncate(a.const_u64)) });
                    return;
                }
                const ar = try self.materializeRead(a);
                const rd = if (ar.owned) ar.reg else try self.allocReg();
                try self.emitZeroExt32(rd, ar.reg);
                try self.pushItem(.{ .reg = rd });
            },
            .i64_extend_i32_u => {
                const a = self.popItem();
                if (a == .const_u64) {
                    try self.pushItem(.{ .const_u64 = @as(u32, @truncate(a.const_u64)) });
                    return;
                }
                const ar = try self.materializeRead(a);
                const rd = if (ar.owned) ar.reg else try self.allocReg();
                try self.emitZeroExt32(rd, ar.reg);
                try self.pushItem(.{ .reg = rd });
            },
            .i64_extend_i32_s => {
                const a = self.popItem();
                if (a == .const_u64) {
                    const s: i64 = @as(i32, @bitCast(@as(u32, @truncate(a.const_u64))));
                    try self.pushItem(.{ .const_u64 = @bitCast(s) });
                    return;
                }
                const ar = try self.materializeRead(a);
                const rd = if (ar.owned) ar.reg else try self.allocReg();
                try self.emit32(0x9340_7c00 | (@as(u32, ar.reg) << 5) | rd); // SXTW Xd, Wn
                try self.pushItem(.{ .reg = rd });
            },
            .i32_extend8_s => try self.emitUnaryInt(0x1300_1c00, false), // SXTB Wd, Wn
            .i32_extend16_s => try self.emitUnaryInt(0x1300_3c00, false), // SXTH Wd, Wn
            .i64_extend8_s => try self.emitUnaryInt(0x9340_1c00, true), // SXTB Xd, Xn
            .i64_extend16_s => try self.emitUnaryInt(0x9340_3c00, true), // SXTH Xd, Xn
            .i64_extend32_s => try self.emitUnaryInt(0x9340_7c00, true), // SXTW Xd, Xn
            .simd => try opt_simd.compileSimd(self, instrs, pc),
            .atomic => try opt_atomic.compileAtomic(self, instrs, pc),
            else => return error.Ineligible,
        }
    }

    const LogicalImm = struct {
        n: u1,
        immr: u6,
        imms: u6,
    };

    /// Encode a 32-bit or 64-bit ARMv8-A logical bitmask immediate (`AND`/`ORR`/`EOR`).
    fn encodeLogicalImm(val_in: u64, comptime reg_bits: u7) ?LogicalImm {
        const full_mask: u64 = if (reg_bits == 64) std.math.maxInt(u64) else std.math.maxInt(u32);
        var val = val_in & full_mask;
        if (val == 0 or val == full_mask) return null;

        var size: u7 = reg_bits;
        while (size > 2) {
            const half: u6 = @intCast(size / 2);
            const half_mask: u64 = (@as(u64, 1) << half) - 1;
            const lo = val & half_mask;
            const hi = (val >> half) & half_mask;
            if (lo == hi) {
                val = lo;
                size = half;
            } else break;
        }

        const mask: u64 = if (size == 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(size)) - 1;
        const elem = val & mask;
        var start: u7 = 0;
        var norm: u64 = 0;
        if ((elem & 1) == 0) {
            start = @intCast(@ctz(elem));
            norm = elem >> @intCast(start);
        } else {
            const inv = (~elem) & mask;
            const first_zero: u7 = @intCast(@ctz(inv));
            const rest = elem >> @intCast(first_zero);
            if (rest == 0) {
                start = 0;
                norm = elem;
            } else {
                const next_one: u7 = @intCast(@ctz(rest));
                start = first_zero + next_one;
                const sh_r: u6 = @intCast(start);
                const sh_l: u6 = @intCast(size - start);
                norm = ((elem >> sh_r) | (elem << sh_l)) & mask;
            }
        }
        if ((norm & (norm +% 1)) != 0) return null;
        const ones: u7 = @intCast(@popCount(norm));
        const immr: u6 = @intCast((size - start) % size);
        const n: u1 = if (size == 64) 1 else 0;
        const imms: u6 = if (size == 64)
            @intCast(ones - 1)
        else
            @as(u6, @truncate(~(@as(u8, size) * 2 - 1))) | @as(u6, @intCast(ones - 1));
        return .{ .n = n, .immr = immr, .imms = imms };
    }

    const BinOp = enum { add, sub, mul, bit_and, bit_or, bit_xor, shl, shr_s, shr_u, rotl, rotr };

    fn isCommutative(comptime op: BinOp) bool {
        return switch (op) {
            .add, .mul, .bit_and, .bit_or, .bit_xor => true,
            else => false,
        };
    }

    fn emitIntBin32(self: *OptCompiler, comptime op: BinOp, instrs: []const types.Instr, pc: *usize) OptError!void {
        var b = self.popItem();
        var a = self.popItem();

        // Constant folding when both operands are compile-time constants!
        if (a == .const_u64 and b == .const_u64) {
            const av: u32 = @truncate(a.const_u64);
            const bv: u32 = @truncate(b.const_u64);
            const sh: u5 = @truncate(bv);
            const res: u32 = switch (op) {
                .add => av +% bv,
                .sub => av -% bv,
                .mul => av *% bv,
                .bit_and => av & bv,
                .bit_or => av | bv,
                .bit_xor => av ^ bv,
                .shl => av << sh,
                .shr_s => @bitCast(@as(i32, @bitCast(av)) >> sh),
                .shr_u => av >> sh,
                .rotl => std.math.rotl(u32, av, sh),
                .rotr => std.math.rotr(u32, av, sh),
            };
            try self.pushItem(.{ .const_u64 = res });
            return;
        }

        // Canonicalize commutative ops so any single constant sits on RHS `b`.
        if (comptime isCommutative(op)) {
            if (a == .const_u64 and b != .const_u64) {
                const tmp = a;
                a = b;
                b = tmp;
            }
        }

        // Fused multiply-add / multiply-subtract (`c + a * b` -> MADD, `c - a * b` -> MSUB)
        // when neither operand is a strength-reducible power-of-2 / 2^k+1 constant.
        if (op == .mul and pc.* + 1 < instrs.len and self.vstack.items.len > self.control.items[self.control.items.len - 1].base_sp) {
            const next_op = instrs[pc.* + 1].op;
            const is_madd = next_op == .i32_add;
            const is_msub = next_op == .i32_sub;
            if ((is_madd or is_msub) and !(b == .const_u64 and blk: {
                const imm32: u32 = @truncate(b.const_u64);
                break :blk imm32 == 0 or (imm32 & (imm32 - 1)) == 0 or (imm32 > 2 and std.math.isPowerOfTwo(imm32 - 1));
            })) {
                const c = self.popItem();
                const ar = try self.materializeRead(a);
                const br = try self.materializeRead(b);
                const cr = try self.materializeRead(c);
                const fused_local = try self.tryFuseDestLocal(instrs, pc.* + 1);
                const dst: u5 = if (fused_local) |k|
                    self.pinnedGpr(k)
                else if (cr.owned)
                    cr.reg
                else if (ar.owned)
                    ar.reg
                else if (br.owned)
                    br.reg
                else
                    try self.allocReg();
                // MADD Wd, Wa, Wb, Wc (0x1b00_0000) / MSUB Wd, Wa, Wb, Wc (0x1b00_8000)
                const base: u32 = if (is_madd) 0x1b00_0000 else 0x1b00_8000;
                try self.emit32(base | (@as(u32, br.reg) << 16) | (@as(u32, cr.reg) << 10) | (@as(u32, ar.reg) << 5) | dst);
                if (ar.owned and ar.reg != dst) self.freeReg(ar.reg);
                if (br.owned and br.reg != dst) self.freeReg(br.reg);
                if (cr.owned and cr.reg != dst) self.freeReg(cr.reg);
                if (fused_local != null) {
                    pc.* += 2;
                } else {
                    pc.* += 1;
                    try self.pushItem(.{ .reg = dst });
                }
                return;
            }
        }

        // Fused 32-bit shifted-register ALU: `c <op> (a <shift> #k)` -> 1 instruction!
        if ((op == .shl or op == .shr_u or op == .shr_s) and b == .const_u64 and pc.* + 1 < instrs.len and self.vstack.items.len > self.control.items[self.control.items.len - 1].base_sp) {
            const sh: u5 = @truncate(b.const_u64);
            const next_op = instrs[pc.* + 1].op;
            const alu_base: ?u32 = switch (next_op) {
                .i32_add => 0x0b00_0000,
                .i32_sub => 0x4b00_0000,
                .i32_and => 0x0a00_0000,
                .i32_or => 0x2a00_0000,
                .i32_xor => 0x4a00_0000,
                else => null,
            };
            if (alu_base) |base| {
                const c = self.popItem();
                const ar = try self.materializeRead(a);
                const cr = try self.materializeRead(c);
                const fused_local = try self.tryFuseDestLocal(instrs, pc.* + 1);
                const dst: u5 = if (fused_local) |k|
                    self.pinnedGpr(k)
                else if (cr.owned)
                    cr.reg
                else if (ar.owned)
                    ar.reg
                else
                    try self.allocReg();
                const shift_code: u32 = switch (op) {
                    .shl => 0,
                    .shr_u => 1,
                    .shr_s => 2,
                    else => unreachable,
                };
                try self.emit32(base | (shift_code << 22) | (@as(u32, ar.reg) << 16) | (@as(u32, sh) << 10) | (@as(u32, cr.reg) << 5) | dst);
                if (ar.owned and ar.reg != dst) self.freeReg(ar.reg);
                if (cr.owned and cr.reg != dst) self.freeReg(cr.reg);
                if (fused_local != null) {
                    pc.* += 2;
                } else {
                    pc.* += 1;
                    try self.pushItem(.{ .reg = dst });
                }
                return;
            }
        }

        // Check destination fusion (`op; local.set k` for pinned k < 6).
        const fused_local = try self.tryFuseDestLocal(instrs, pc.*);

        const ar = try self.materializeRead(a);
        const dst: u5 = if (fused_local) |k|
            self.pinnedGpr(k)
        else if (ar.owned)
            ar.reg
        else if (b == .reg)
            b.reg
        else
            try self.allocReg();

        // Immediate & strength-reduction fast paths when `b` is a constant!
        if (b == .const_u64) {
            const imm32: u32 = @truncate(b.const_u64);
            const neg32: u32 = 0 -% imm32;
            const sh: u5 = @truncate(imm32);
            var handled = true;
            switch (op) {
                .add => {
                    if (imm32 <= 4095) {
                        try self.emit32(0x1100_0000 | (@as(u32, imm32) << 10) | (@as(u32, ar.reg) << 5) | dst);
                    } else if (neg32 <= 4095) {
                        // Countdown loop pattern `i + (-k)` -> single SUB Wd, Wa, #k!
                        try self.emit32(0x5100_0000 | (@as(u32, neg32) << 10) | (@as(u32, ar.reg) << 5) | dst);
                    } else handled = false;
                },
                .sub => {
                    if (imm32 <= 4095) {
                        try self.emit32(0x5100_0000 | (@as(u32, imm32) << 10) | (@as(u32, ar.reg) << 5) | dst);
                    } else if (neg32 <= 4095) {
                        try self.emit32(0x1100_0000 | (@as(u32, neg32) << 10) | (@as(u32, ar.reg) << 5) | dst);
                    } else handled = false;
                },
                .mul => {
                    if (imm32 == 0) {
                        try self.asm_.movImmediate64(dst, 0);
                    } else if ((imm32 & (imm32 - 1)) == 0) {
                        const pow: u5 = @intCast(@ctz(imm32));
                        if (pow == 0) {
                            try self.emitZeroExt32(dst, ar.reg);
                        } else {
                            // LSL Wd, Wn, #pow => UBFM Wd, Wn, #(32-pow), #(31-pow)
                            const immr: u32 = @as(u32, 32) - pow;
                            const imms: u32 = @as(u32, 31) - pow;
                            try self.emit32(0x5300_0000 | (immr << 16) | (imms << 10) | (@as(u32, ar.reg) << 5) | dst);
                        }
                    } else if (imm32 > 2 and std.math.isPowerOfTwo(imm32 - 1)) {
                        // `a * (2^k + 1)` (*3, *5, *9, *17, ...) -> single-cycle ADD Wd, Wa, Wa, LSL #k!
                        const pow: u5 = @intCast(@ctz(imm32 - 1));
                        try self.emit32(0x0b00_0000 | (@as(u32, ar.reg) << 16) | (@as(u32, pow) << 10) | (@as(u32, ar.reg) << 5) | dst);
                    } else handled = false;
                },
                .bit_and => {
                    if (imm32 == 0) {
                        try self.asm_.movImmediate64(dst, 0);
                    } else if (imm32 == std.math.maxInt(u32)) {
                        try self.emitZeroExt32(dst, ar.reg);
                    } else if (encodeLogicalImm(imm32, 32)) |enc| {
                        try self.emit32(0x1200_0000 | (@as(u32, enc.immr) << 16) | (@as(u32, enc.imms) << 10) | (@as(u32, ar.reg) << 5) | dst);
                    } else handled = false;
                },
                .bit_or => {
                    if (imm32 == 0) {
                        try self.emitZeroExt32(dst, ar.reg);
                    } else if (imm32 == std.math.maxInt(u32)) {
                        try self.asm_.movImmediate64(dst, std.math.maxInt(u32));
                    } else if (encodeLogicalImm(imm32, 32)) |enc| {
                        try self.emit32(0x3200_0000 | (@as(u32, enc.immr) << 16) | (@as(u32, enc.imms) << 10) | (@as(u32, ar.reg) << 5) | dst);
                    } else handled = false;
                },
                .bit_xor => {
                    if (imm32 == 0) {
                        try self.emitZeroExt32(dst, ar.reg);
                    } else if (imm32 == std.math.maxInt(u32)) {
                        // MVN Wd, Wa (ORN Wd, WZR, Wa)
                        try self.emit32(0x2a20_03e0 | (@as(u32, ar.reg) << 16) | dst);
                    } else if (encodeLogicalImm(imm32, 32)) |enc| {
                        try self.emit32(0x5200_0000 | (@as(u32, enc.immr) << 16) | (@as(u32, enc.imms) << 10) | (@as(u32, ar.reg) << 5) | dst);
                    } else handled = false;
                },
                .shl => {
                    if (sh == 0) {
                        try self.emitZeroExt32(dst, ar.reg);
                    } else {
                        const immr: u32 = @as(u32, 32) - sh;
                        const imms: u32 = @as(u32, 31) - sh;
                        try self.emit32(0x5300_0000 | (immr << 16) | (imms << 10) | (@as(u32, ar.reg) << 5) | dst);
                    }
                },
                .shr_u => {
                    // LSR Wd, Wn, #sh => UBFM Wd, Wn, #sh, #31
                    try self.emit32(0x5300_7c00 | (@as(u32, sh) << 16) | (@as(u32, ar.reg) << 5) | dst);
                },
                .shr_s => {
                    // ASR Wd, Wn, #sh => SBFM Wd, Wn, #sh, #31
                    try self.emit32(0x1300_7c00 | (@as(u32, sh) << 16) | (@as(u32, ar.reg) << 5) | dst);
                },
                .rotr => {
                    // EXTR Wd, Wn, Wn, #sh
                    try self.emit32(0x1380_0000 | (@as(u32, ar.reg) << 16) | (@as(u32, sh) << 10) | (@as(u32, ar.reg) << 5) | dst);
                },
                .rotl => {
                    const rsh: u5 = @truncate(@as(u32, 32) -% sh);
                    try self.emit32(0x1380_0000 | (@as(u32, ar.reg) << 16) | (@as(u32, rsh) << 10) | (@as(u32, ar.reg) << 5) | dst);
                },
            }
            if (handled) {
                if (ar.owned and ar.reg != dst) self.freeReg(ar.reg);
                if (fused_local != null) {
                    pc.* += 1;
                } else {
                    try self.pushItem(.{ .reg = dst });
                }
                return;
            }
        }

        const br = try self.materializeRead(b);
        switch (op) {
            .add => try self.emit32(0x0b00_0000 | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 5) | dst),
            .sub => try self.emit32(0x4b00_0000 | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 5) | dst),
            .mul => try self.emit32(0x1b00_7c00 | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 5) | dst),
            .bit_and => try self.emit32(0x0a00_0000 | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 5) | dst),
            .bit_or => try self.emit32(0x2a00_0000 | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 5) | dst),
            .bit_xor => try self.emit32(0x4a00_0000 | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 5) | dst),
            .shl => try self.emit32(0x1ac0_2000 | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 5) | dst),
            .shr_s => try self.emit32(0x1ac0_2800 | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 5) | dst),
            .shr_u => try self.emit32(0x1ac0_2400 | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 5) | dst),
            .rotr => try self.emit32(0x1ac0_2c00 | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 5) | dst),
            .rotl => {
                // W9 = -Wb; RORV Wd, Wa, W9
                try self.emit32(0x4b00_03e9 | (@as(u32, br.reg) << 16));
                try self.emit32(0x1ac0_2c00 | (9 << 16) | (@as(u32, ar.reg) << 5) | dst);
            },
        }
        if (ar.owned and ar.reg != dst) self.freeReg(ar.reg);
        if (br.owned and br.reg != dst) self.freeReg(br.reg);
        if (fused_local != null) {
            pc.* += 1;
        } else {
            try self.pushItem(.{ .reg = dst });
        }
    }

    fn emitIntBin64(self: *OptCompiler, comptime op: BinOp, instrs: []const types.Instr, pc: *usize) OptError!void {
        var b = self.popItem();
        var a = self.popItem();

        if (a == .const_u64 and b == .const_u64) {
            const av = a.const_u64;
            const bv = b.const_u64;
            const sh: u6 = @truncate(bv);
            const res: u64 = switch (op) {
                .add => av +% bv,
                .sub => av -% bv,
                .mul => av *% bv,
                .bit_and => av & bv,
                .bit_or => av | bv,
                .bit_xor => av ^ bv,
                .shl => av << sh,
                .shr_s => @bitCast(@as(i64, @bitCast(av)) >> sh),
                .shr_u => av >> sh,
                .rotl => std.math.rotl(u64, av, sh),
                .rotr => std.math.rotr(u64, av, sh),
            };
            try self.pushItem(.{ .const_u64 = res });
            return;
        }

        if (comptime isCommutative(op)) {
            if (a == .const_u64 and b != .const_u64) {
                const tmp = a;
                a = b;
                b = tmp;
            }
        }

        // Fused 64-bit MADD / MSUB (`c + a * b`, `c - a * b`)
        if (op == .mul and pc.* + 1 < instrs.len and self.vstack.items.len > self.control.items[self.control.items.len - 1].base_sp) {
            const next_op = instrs[pc.* + 1].op;
            const is_madd = next_op == .i64_add;
            const is_msub = next_op == .i64_sub;
            if ((is_madd or is_msub) and !(b == .const_u64 and blk: {
                const imm = b.const_u64;
                break :blk imm == 0 or (imm & (imm - 1)) == 0 or (imm > 2 and std.math.isPowerOfTwo(imm - 1));
            })) {
                const c = self.popItem();
                const ar = try self.materializeRead(a);
                const br = try self.materializeRead(b);
                const cr = try self.materializeRead(c);
                const fused_local = try self.tryFuseDestLocal(instrs, pc.* + 1);
                const dst: u5 = if (fused_local) |k|
                    self.pinnedGpr(k)
                else if (cr.owned)
                    cr.reg
                else if (ar.owned)
                    ar.reg
                else if (br.owned)
                    br.reg
                else
                    try self.allocReg();
                const base: u32 = if (is_madd) 0x9b00_0000 else 0x9b00_8000;
                try self.emit32(base | (@as(u32, br.reg) << 16) | (@as(u32, cr.reg) << 10) | (@as(u32, ar.reg) << 5) | dst);
                if (ar.owned and ar.reg != dst) self.freeReg(ar.reg);
                if (br.owned and br.reg != dst) self.freeReg(br.reg);
                if (cr.owned and cr.reg != dst) self.freeReg(cr.reg);
                if (fused_local != null) {
                    pc.* += 2;
                } else {
                    pc.* += 1;
                    try self.pushItem(.{ .reg = dst });
                }
                return;
            }
        }

        // Fused 64-bit shifted-register ALU: `c <op> (a <shift> #k)` -> 1 instruction!
        if ((op == .shl or op == .shr_u or op == .shr_s) and b == .const_u64 and pc.* + 1 < instrs.len and self.vstack.items.len > self.control.items[self.control.items.len - 1].base_sp) {
            const sh: u6 = @truncate(b.const_u64);
            const next_op = instrs[pc.* + 1].op;
            const alu_base: ?u32 = switch (next_op) {
                .i64_add => 0x8b00_0000,
                .i64_sub => 0xcb00_0000,
                .i64_and => 0x8a00_0000,
                .i64_or => 0xaa00_0000,
                .i64_xor => 0xca00_0000,
                else => null,
            };
            if (alu_base) |base| {
                const c = self.popItem();
                const ar = try self.materializeRead(a);
                const cr = try self.materializeRead(c);
                const fused_local = try self.tryFuseDestLocal(instrs, pc.* + 1);
                const dst: u5 = if (fused_local) |k|
                    self.pinnedGpr(k)
                else if (cr.owned)
                    cr.reg
                else if (ar.owned)
                    ar.reg
                else
                    try self.allocReg();
                const shift_code: u32 = switch (op) {
                    .shl => 0,
                    .shr_u => 1,
                    .shr_s => 2,
                    else => unreachable,
                };
                try self.emit32(base | (shift_code << 22) | (@as(u32, ar.reg) << 16) | (@as(u32, sh) << 10) | (@as(u32, cr.reg) << 5) | dst);
                if (ar.owned and ar.reg != dst) self.freeReg(ar.reg);
                if (cr.owned and cr.reg != dst) self.freeReg(cr.reg);
                if (fused_local != null) {
                    pc.* += 2;
                } else {
                    pc.* += 1;
                    try self.pushItem(.{ .reg = dst });
                }
                return;
            }
        }

        const fused_local = try self.tryFuseDestLocal(instrs, pc.*);

        const ar = try self.materializeRead(a);
        const dst: u5 = if (fused_local) |k|
            self.pinnedGpr(k)
        else if (ar.owned)
            ar.reg
        else if (b == .reg)
            b.reg
        else
            try self.allocReg();

        if (b == .const_u64) {
            const imm = b.const_u64;
            const neg = 0 -% imm;
            const sh: u6 = @truncate(imm);
            var handled = true;
            switch (op) {
                .add => {
                    if (imm <= 4095) {
                        try self.asm_.addImmediate64(dst, ar.reg, @intCast(imm));
                    } else if (neg <= 4095) {
                        try self.asm_.subtractImmediate64(dst, ar.reg, @intCast(neg));
                    } else handled = false;
                },
                .sub => {
                    if (imm <= 4095) {
                        try self.asm_.subtractImmediate64(dst, ar.reg, @intCast(imm));
                    } else if (neg <= 4095) {
                        try self.asm_.addImmediate64(dst, ar.reg, @intCast(neg));
                    } else handled = false;
                },
                .mul => {
                    if (imm == 0) {
                        try self.asm_.movImmediate64(dst, 0);
                    } else if ((imm & (imm - 1)) == 0) {
                        const pow: u6 = @intCast(@ctz(imm));
                        if (pow == 0) {
                            if (dst != ar.reg) try self.asm_.moveRegister64(dst, ar.reg);
                        } else {
                            const immr: u32 = @as(u32, 64) - pow;
                            const imms: u32 = @as(u32, 63) - pow;
                            try self.emit32(0xd340_0000 | (immr << 16) | (imms << 10) | (@as(u32, ar.reg) << 5) | dst);
                        }
                    } else if (imm > 2 and std.math.isPowerOfTwo(imm - 1)) {
                        const pow: u6 = @intCast(@ctz(imm - 1));
                        try self.emit32(0x8b00_0000 | (@as(u32, ar.reg) << 16) | (@as(u32, pow) << 10) | (@as(u32, ar.reg) << 5) | dst);
                    } else handled = false;
                },
                .bit_and => {
                    if (imm == 0) {
                        try self.asm_.movImmediate64(dst, 0);
                    } else if (imm == std.math.maxInt(u64)) {
                        if (dst != ar.reg) try self.asm_.moveRegister64(dst, ar.reg);
                    } else if (encodeLogicalImm(imm, 64)) |enc| {
                        try self.emit32(0x9200_0000 | (@as(u32, enc.n) << 22) | (@as(u32, enc.immr) << 16) | (@as(u32, enc.imms) << 10) | (@as(u32, ar.reg) << 5) | dst);
                    } else handled = false;
                },
                .bit_or => {
                    if (imm == 0) {
                        if (dst != ar.reg) try self.asm_.moveRegister64(dst, ar.reg);
                    } else if (imm == std.math.maxInt(u64)) {
                        try self.asm_.movImmediate64(dst, std.math.maxInt(u64));
                    } else if (encodeLogicalImm(imm, 64)) |enc| {
                        try self.emit32(0xb200_0000 | (@as(u32, enc.n) << 22) | (@as(u32, enc.immr) << 16) | (@as(u32, enc.imms) << 10) | (@as(u32, ar.reg) << 5) | dst);
                    } else handled = false;
                },
                .bit_xor => {
                    if (imm == 0) {
                        if (dst != ar.reg) try self.asm_.moveRegister64(dst, ar.reg);
                    } else if (imm == std.math.maxInt(u64)) {
                        // MVN Xd, Xa (ORN Xd, XZR, Xa)
                        try self.emit32(0xaa20_03e0 | (@as(u32, ar.reg) << 16) | dst);
                    } else if (encodeLogicalImm(imm, 64)) |enc| {
                        try self.emit32(0xd200_0000 | (@as(u32, enc.n) << 22) | (@as(u32, enc.immr) << 16) | (@as(u32, enc.imms) << 10) | (@as(u32, ar.reg) << 5) | dst);
                    } else handled = false;
                },
                .shl => {
                    if (sh == 0) {
                        if (dst != ar.reg) try self.asm_.moveRegister64(dst, ar.reg);
                    } else {
                        const immr: u32 = @as(u32, 64) - sh;
                        const imms: u32 = @as(u32, 63) - sh;
                        try self.emit32(0xd340_0000 | (immr << 16) | (imms << 10) | (@as(u32, ar.reg) << 5) | dst);
                    }
                },
                .shr_u => {
                    try self.emit32(0xd340_fc00 | (@as(u32, sh) << 16) | (@as(u32, ar.reg) << 5) | dst);
                },
                .shr_s => {
                    try self.emit32(0x9340_fc00 | (@as(u32, sh) << 16) | (@as(u32, ar.reg) << 5) | dst);
                },
                .rotr => {
                    try self.emit32(0x93c0_0000 | (@as(u32, ar.reg) << 16) | (@as(u32, sh) << 10) | (@as(u32, ar.reg) << 5) | dst);
                },
                .rotl => {
                    const rsh: u6 = @truncate(@as(u64, 64) -% sh);
                    try self.emit32(0x93c0_0000 | (@as(u32, ar.reg) << 16) | (@as(u32, rsh) << 10) | (@as(u32, ar.reg) << 5) | dst);
                },
            }
            if (handled) {
                if (ar.owned and ar.reg != dst) self.freeReg(ar.reg);
                if (fused_local != null) {
                    pc.* += 1;
                } else {
                    try self.pushItem(.{ .reg = dst });
                }
                return;
            }
        }

        const br = try self.materializeRead(b);
        switch (op) {
            .add => try self.asm_.addRegister64(dst, ar.reg, br.reg),
            .sub => try self.asm_.subtractRegister64(dst, ar.reg, br.reg),
            .mul => try self.asm_.multiply64(dst, ar.reg, br.reg),
            .bit_and => try self.emit32(0x8a00_0000 | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 5) | dst),
            .bit_or => try self.emit32(0xaa00_0000 | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 5) | dst),
            .bit_xor => try self.emit32(0xca00_0000 | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 5) | dst),
            .shl => try self.emit32(0x9ac0_2000 | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 5) | dst),
            .shr_s => try self.emit32(0x9ac0_2800 | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 5) | dst),
            .shr_u => try self.emit32(0x9ac0_2400 | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 5) | dst),
            .rotr => try self.emit32(0x9ac0_2c00 | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 5) | dst),
            .rotl => {
                try self.emit32(0xcb00_03e9 | (@as(u32, br.reg) << 16));
                try self.emit32(0x9ac0_2c00 | (9 << 16) | (@as(u32, ar.reg) << 5) | dst);
            },
        }
        if (ar.owned and ar.reg != dst) self.freeReg(ar.reg);
        if (br.owned and br.reg != dst) self.freeReg(br.reg);
        if (fused_local != null) {
            pc.* += 1;
        } else {
            try self.pushItem(.{ .reg = dst });
        }
    }

    const MagicU32 = struct {
        multiplier: u32,
        shift: u6,
        add_indicator: bool,
    };

    /// Granlund-Montgomery / Hacker's Delight (2nd ed., Fig. 10-2) exact unsigned
    /// 32-bit reciprocal multiplier for any non-power-of-2 constant `d >= 3`.
    fn computeMagicU32(d: u32) MagicU32 {
        std.debug.assert(d >= 3 and !std.math.isPowerOfTwo(d));
        const two32: u64 = 1 << 32;
        const d64: u64 = d;
        const nc: u64 = (two32 - 1) - (two32 % d64);
        var p: u7 = 32;
        while (true) : (p += 1) {
            const two_p: u128 = @as(u128, 1) << p;
            const rem: u128 = (two_p - 1) % d64;
            const delta: u128 = d64 - 1 - rem;
            if (two_p > @as(u128, nc) * delta) {
                const m: u128 = (two_p + delta) / d64;
                if (m < two32) {
                    return .{
                        .multiplier = @intCast(m),
                        .shift = @intCast(p),
                        .add_indicator = false,
                    };
                }
                return .{
                    .multiplier = @intCast(m - two32),
                    .shift = @intCast(p - 32),
                    .add_indicator = true,
                };
            }
        }
    }

    const MagicU64 = struct {
        multiplier: u64,
        shift: u7, // 0..63 when !add_indicator, 1..64 when add_indicator
        add_indicator: bool,
    };

    /// Granlund-Montgomery / Hacker's Delight (2nd ed., Fig. 10-2) pure-u64
    /// exact unsigned 64-bit reciprocal multiplier for any non-power-of-2 `d >= 3`.
    fn computeMagicU64(d: u64) MagicU64 {
        std.debug.assert(d >= 3 and !std.math.isPowerOfTwo(d));
        const two63: u64 = 1 << 63;
        const nc: u64 = std.math.maxInt(u64) - ((0 -% d) % d);
        var p: u8 = 63;
        var q1: u64 = two63 / nc;
        var r1: u64 = two63 - q1 * nc;
        var q2: u64 = (two63 - 1) / d;
        var r2: u64 = (two63 - 1) - q2 * d;
        var add_indicator = false;
        while (true) {
            p += 1;
            if (r1 >= nc - r1) {
                q1 = 2 *% q1 +% 1;
                r1 = 2 *% r1 -% nc;
            } else {
                q1 = 2 *% q1;
                r1 = 2 *% r1;
            }
            if (r2 + 1 >= d - r2) {
                if (q2 >= two63 - 1) add_indicator = true;
                q2 = 2 *% q2 +% 1;
                r2 = 2 *% r2 +% 1 -% d;
            } else {
                if (q2 >= two63) add_indicator = true;
                q2 = 2 *% q2;
                r2 = 2 *% r2 +% 1;
            }
            const delta: u64 = d - 1 - r2;
            if (!(p < 128 and (q1 < delta or (q1 == delta and r1 == 0)))) break;
        }
        return .{
            .multiplier = q2 +% 1,
            .shift = @intCast(p - 64),
            .add_indicator = add_indicator,
        };
    }

    /// Granlund-Montgomery / Hacker's Delight (2nd ed., Fig. 10-1) exact signed
    /// 32-bit or 64-bit reciprocal multiplier for any `|d| >= 2` with `d != minInt(T)`.
    fn computeMagicSigned(comptime T: type, d: T) struct { multiplier: T, shift: std.math.Log2Int(T) } {
        const W = @bitSizeOf(T);
        const U = if (T == i32) u32 else u64;
        std.debug.assert(d != 0 and d != 1 and d != -1 and d != std.math.minInt(T));
        const two_wm1: U = @as(U, 1) << (W - 1);
        const ad: U = @intCast(@abs(d));
        const t: U = two_wm1 +% (@as(U, @bitCast(d)) >> (W - 1));
        const anc: U = t - 1 - (t % ad);
        var p: u8 = W - 1;
        var q1: U = two_wm1 / anc;
        var r1: U = two_wm1 - q1 * anc;
        var q2: U = two_wm1 / ad;
        var r2: U = two_wm1 - q2 * ad;
        while (true) {
            p += 1;
            q1 = 2 *% q1;
            r1 = 2 *% r1;
            if (r1 >= anc) {
                q1 +%= 1;
                r1 -= anc;
            }
            q2 = 2 *% q2;
            r2 = 2 *% r2;
            if (r2 >= ad) {
                q2 +%= 1;
                r2 -= ad;
            }
            const delta: U = ad - r2;
            if (!(q1 < delta or (q1 == delta and r1 == 0))) break;
        }
        const m_u: U = q2 +% 1;
        const m: T = if (d < 0) -%@as(T, @bitCast(m_u)) else @bitCast(m_u);
        return .{ .multiplier = m, .shift = @intCast(p - W) };
    }

    fn emitDivRem32(self: *OptCompiler, op: types.Op, instrs: []const types.Instr, pc: *usize) OptError!void {
        const b = self.popItem();
        const a = self.popItem();

        // Compile-time constant folding when safe (never fold trapping cases!).
        if (a == .const_u64 and b == .const_u64) {
            const av: u32 = @truncate(a.const_u64);
            const bv: u32 = @truncate(b.const_u64);
            if (bv != 0) {
                const sa: i32 = @bitCast(av);
                const sb: i32 = @bitCast(bv);
                if (op == .i32_div_u) {
                    try self.pushItem(.{ .const_u64 = av / bv });
                    return;
                } else if (op == .i32_rem_u) {
                    try self.pushItem(.{ .const_u64 = av % bv });
                    return;
                } else if (op == .i32_div_s and !(sa == std.math.minInt(i32) and sb == -1)) {
                    const res: u32 = @bitCast(@divTrunc(sa, sb));
                    try self.pushItem(.{ .const_u64 = res });
                    return;
                } else if (op == .i32_rem_s) {
                    const res: u32 = if (sa == std.math.minInt(i32) and sb == -1) 0 else @bitCast(@rem(sa, sb));
                    try self.pushItem(.{ .const_u64 = res });
                    return;
                }
            }
        }

        // Constant non-zero divisor strength reduction & trap elimination (#1190).
        if (b == .const_u64) {
            const bv: u32 = @truncate(b.const_u64);
            const sb: i32 = @bitCast(bv);
            if (bv == 1) {
                if (op == .i32_div_u or op == .i32_div_s) {
                    try self.pushItem(a);
                } else {
                    if (a == .reg) self.freeReg(a.reg) else if (a == .freg) self.freeFReg(a.freg);
                    try self.pushItem(.{ .const_u64 = 0 });
                }
                return;
            }
            if (bv != 0) {
                const ar = try self.materializeRead(a);
                const fused_local = try self.tryFuseDestLocal(instrs, pc.*);
                const dst = if (fused_local) |k|
                    self.pinnedGpr(k)
                else if (ar.owned)
                    ar.reg
                else
                    try self.allocReg();

                if ((op == .i32_div_u or op == .i32_rem_u) and std.math.isPowerOfTwo(bv)) {
                    const k: u5 = @intCast(@ctz(bv));
                    if (op == .i32_div_u) {
                        // LSR Wd, Wa, #k (UBFM Wd, Wa, #k, #31)
                        try self.emit32(0x5300_7c00 | (@as(u32, k) << 16) | (@as(u32, ar.reg) << 5) | dst);
                    } else {
                        // AND Wd, Wa, #(2^k - 1) (N=0, immr=0, imms=k-1)
                        try self.emit32(0x1200_0000 | (@as(u32, k - 1) << 10) | (@as(u32, ar.reg) << 5) | dst);
                    }
                    if (ar.owned and ar.reg != dst) self.freeReg(ar.reg);
                    if (fused_local != null) pc.* += 1 else try self.pushItem(.{ .reg = dst });
                    return;
                }

                if ((op == .i32_div_u or op == .i32_rem_u) and bv >= 3) {
                    // Granlund-Montgomery exact unsigned reciprocal multiply (0 branches, 0 UDIV!).
                    const magic = computeMagicU32(bv);
                    const q_reg: u5 = if (op == .i32_div_u) dst else 9;
                    try self.asm_.movImmediate64(9, magic.multiplier);
                    // UMULL X9, Wa, W9 (UMADDL X9, Wa, W9, XZR)
                    try self.emit32(0x9ba0_7c00 | (9 << 16) | (@as(u32, ar.reg) << 5) | 9);
                    if (!magic.add_indicator) {
                        // LSR Xq, X9, #shift (32 <= shift <= 63 -> upper 32 bits zeroed)
                        try self.emit32(0xd340_fc00 | (@as(u32, magic.shift) << 16) | (9 << 5) | q_reg);
                    } else {
                        // t = X9 >> 32; q = (t + ((a - t) >> 1)) >> (shift - 1)
                        try self.emit32(0xd340_fc00 | (32 << 16) | (9 << 5) | 9); // LSR X9, X9, #32
                        try self.emit32(0x4b00_0000 | (9 << 16) | (@as(u32, ar.reg) << 5) | 10); // SUB W10, Wa, W9
                        try self.emit32(0x0b40_0000 | (10 << 16) | (1 << 10) | (9 << 5) | 9); // ADD W9, W9, W10, LSR #1
                        if (magic.shift > 1) {
                            const s: u5 = @intCast(magic.shift - 1);
                            try self.emit32(0x5300_7c00 | (@as(u32, s) << 16) | (9 << 5) | q_reg); // LSR Wq, W9, #(shift-1)
                        } else if (q_reg != 9) {
                            try self.emitZeroExt32(q_reg, 9);
                        }
                    }
                    if (op == .i32_rem_u) {
                        try self.asm_.movImmediate64(10, bv);
                        // MSUB Wd, W9, W10, Wa => Wa - q * d
                        try self.emit32(0x1b00_8000 | (10 << 16) | (@as(u32, ar.reg) << 10) | (9 << 5) | dst);
                    }
                    if (ar.owned and ar.reg != dst) self.freeReg(ar.reg);
                    if (fused_local != null) pc.* += 1 else try self.pushItem(.{ .reg = dst });
                    return;
                }

                if ((op == .i32_div_s or op == .i32_rem_s) and sb > 1 and std.math.isPowerOfTwo(bv)) {
                    // Exact branchless signed power-of-2 division / remainder (1 <= k <= 30).
                    const k: u5 = @intCast(@ctz(bv));
                    const lsr_amt: u5 = @intCast(32 - @as(u6, k));
                    // ASR W9, Wa, #31 (0 if a >= 0, 0xFFFF_FFFF if a < 0)
                    try self.emit32(0x1300_7c00 | (31 << 16) | (@as(u32, ar.reg) << 5) | 9);
                    // ADD W9, Wa, W9, LSR #(32 - k) => a + (a < 0 ? 2^k - 1 : 0)
                    try self.emit32(0x0b40_0000 | (9 << 16) | (@as(u32, lsr_amt) << 10) | (@as(u32, ar.reg) << 5) | 9);
                    if (op == .i32_div_s) {
                        // ASR Wd, W9, #k
                        try self.emit32(0x1300_7c00 | (@as(u32, k) << 16) | (9 << 5) | dst);
                    } else {
                        // AND W9, W9, #-(2^k) (N=0, immr=32-k, imms=31-k)
                        try self.emit32(0x1200_0000 | (@as(u32, lsr_amt) << 16) | (@as(u32, lsr_amt - 1) << 10) | (9 << 5) | 9);
                        // SUB Wd, Wa, W9
                        try self.emit32(0x4b00_0000 | (9 << 16) | (@as(u32, ar.reg) << 5) | dst);
                    }
                    if (ar.owned and ar.reg != dst) self.freeReg(ar.reg);
                    if (fused_local != null) pc.* += 1 else try self.pushItem(.{ .reg = dst });
                    return;
                }

                if ((op == .i32_div_s or op == .i32_rem_s) and sb != -1 and sb != std.math.minInt(i32)) {
                    // Granlund-Montgomery exact signed 32-bit reciprocal multiply (0 branches, 0 SDIV!).
                    const magic = computeMagicSigned(i32, sb);
                    const q_reg: u5 = if (op == .i32_div_s) dst else 9;
                    try self.asm_.movImmediate64(9, @as(u32, @bitCast(magic.multiplier)));
                    // SMULL X9, Wa, W9 (SMADDL X9, Wa, W9, XZR)
                    try self.emit32(0x9b20_7c00 | (9 << 16) | (@as(u32, ar.reg) << 5) | 9);
                    if (sb > 0 and magic.multiplier < 0) {
                        // ASR X9, X9, #32; ADD W9, W9, Wa; [ASR W9, W9, #s]
                        try self.emit32(0x9340_fc00 | (32 << 16) | (9 << 5) | 9);
                        try self.emit32(0x0b00_0000 | (@as(u32, ar.reg) << 16) | (9 << 5) | 9);
                        if (magic.shift > 0) {
                            try self.emit32(0x1300_7c00 | (@as(u32, magic.shift) << 16) | (9 << 5) | 9);
                        }
                    } else if (sb < 0 and magic.multiplier > 0) {
                        // ASR X9, X9, #32; SUB W9, W9, Wa; [ASR W9, W9, #s]
                        try self.emit32(0x9340_fc00 | (32 << 16) | (9 << 5) | 9);
                        try self.emit32(0x4b00_0000 | (@as(u32, ar.reg) << 16) | (9 << 5) | 9);
                        if (magic.shift > 0) {
                            try self.emit32(0x1300_7c00 | (@as(u32, magic.shift) << 16) | (9 << 5) | 9);
                        }
                    } else {
                        // Fuse ASR #32 + ASR #s into a single 64-bit ASR #(32 + s)!
                        const total_shift: u6 = @as(u6, 32) + magic.shift;
                        try self.emit32(0x9340_fc00 | (@as(u32, total_shift) << 16) | (9 << 5) | 9);
                    }
                    // ADD Wq, W9, W9, LSR #31 (round toward zero for negative quotient; also zero-extends Xq)
                    try self.emit32(@as(u32, 0x0b40_0000) | (9 << 16) | (31 << 10) | (9 << 5) | q_reg);
                    if (op == .i32_rem_s) {
                        try self.asm_.movImmediate64(10, bv);
                        // MSUB Wd, W9, W10, Wa => Wa - q * d
                        try self.emit32(0x1b00_8000 | (10 << 16) | (@as(u32, ar.reg) << 10) | (9 << 5) | dst);
                    }
                    if (ar.owned and ar.reg != dst) self.freeReg(ar.reg);
                    if (fused_local != null) pc.* += 1 else try self.pushItem(.{ .reg = dst });
                    return;
                }

                if ((op == .i32_div_s or op == .i32_rem_s) and sb != -1) {
                    // sb == minInt(i32): elide BOTH div-by-zero and INT_MIN/-1 guards.
                    try self.asm_.movImmediate64(10, bv);
                    if (op == .i32_div_s) {
                        try self.emit32(0x1ac0_0c00 | (10 << 16) | (@as(u32, ar.reg) << 5) | dst); // SDIV Wd
                    } else {
                        try self.emit32(0x1ac0_0c00 | (10 << 16) | (@as(u32, ar.reg) << 5) | 9); // SDIV W9
                        try self.emit32(0x1b00_8000 | (10 << 16) | (@as(u32, ar.reg) << 10) | (9 << 5) | dst); // MSUB Wd
                    }
                    if (ar.owned and ar.reg != dst) self.freeReg(ar.reg);
                    if (fused_local != null) pc.* += 1 else try self.pushItem(.{ .reg = dst });
                    return;
                }

                // Fall through for sb == -1 with already-materialized `ar`? Simply undo by handling sb == -1 directly:
                if (op == .i32_div_s) {
                    try self.asm_.movImmediate64(9, 0x8000_0000);
                    try self.emitCmp32(ar.reg, 9);
                    try self.emitTrapIfCond(.eq, .integer_overflow);
                    // NEG Wd, Wa (SUB Wd, WZR, Wa)
                    try self.emit32(0x4b00_0000 | (@as(u32, ar.reg) << 16) | (31 << 5) | dst);
                } else {
                    // a % -1 == 0 for ALL i32 (including INT32_MIN)!
                    try self.asm_.movImmediate64(dst, 0);
                }
                if (ar.owned and ar.reg != dst) self.freeReg(ar.reg);
                if (fused_local != null) pc.* += 1 else try self.pushItem(.{ .reg = dst });
                return;
            }
        }

        const ar = try self.materializeRead(a);
        const br = try self.materializeRead(b);
        const fused_local = try self.tryFuseDestLocal(instrs, pc.*);
        const dst = if (fused_local) |k|
            self.pinnedGpr(k)
        else if (ar.owned)
            ar.reg
        else if (br.owned)
            br.reg
        else
            try self.allocReg();
        try self.emitTrapIfZero32(br.reg, .integer_divide_by_zero);
        if (op == .i32_div_s or op == .i32_rem_s) {
            try self.asm_.movImmediate64(9, 0x8000_0000);
            try self.emitCmp32(ar.reg, 9);
            const not_min = try self.asm_.branchConditionPlaceholder(.ne);
            try self.asm_.movImmediate64(10, 0xffff_ffff);
            try self.emitCmp32(br.reg, 10);
            if (op == .i32_div_s) {
                try self.emitTrapIfCond(.eq, .integer_overflow);
                self.asm_.patchConditionBranch(not_min, self.asm_.position()) catch return error.CodeTooLarge;
                try self.emit32(0x1ac0_0c00 | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 5) | dst); // SDIV Wd
            } else {
                const not_neg1 = try self.asm_.branchConditionPlaceholder(.ne);
                try self.asm_.movImmediate64(dst, 0);
                const done = try self.asm_.branchPlaceholder();
                const normal = self.asm_.position();
                self.asm_.patchConditionBranch(not_min, normal) catch return error.CodeTooLarge;
                self.asm_.patchConditionBranch(not_neg1, normal) catch return error.CodeTooLarge;
                try self.emit32(0x1ac0_0c00 | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 5) | 9); // SDIV W9
                try self.emit32(0x1b00_8000 | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 10) | (9 << 5) | dst); // MSUB Wd, W9, Wb, Wa
                self.asm_.patchBranch(done, self.asm_.position()) catch return error.CodeTooLarge;
            }
        } else if (op == .i32_div_u) {
            try self.emit32(0x1ac0_0800 | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 5) | dst); // UDIV Wd
        } else {
            try self.emit32(0x1ac0_0800 | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 5) | 9); // UDIV W9
            try self.emit32(0x1b00_8000 | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 10) | (9 << 5) | dst); // MSUB Wd
        }
        if (ar.owned and ar.reg != dst) self.freeReg(ar.reg);
        if (br.owned and br.reg != dst) self.freeReg(br.reg);
        if (fused_local != null) pc.* += 1 else try self.pushItem(.{ .reg = dst });
    }

    fn emitDivRem64(self: *OptCompiler, op: types.Op, instrs: []const types.Instr, pc: *usize) OptError!void {
        const b = self.popItem();
        const a = self.popItem();

        // Compile-time constant folding when safe.
        if (a == .const_u64 and b == .const_u64) {
            const av = a.const_u64;
            const bv = b.const_u64;
            if (bv != 0) {
                const sa: i64 = @bitCast(av);
                const sb: i64 = @bitCast(bv);
                if (op == .i64_div_u) {
                    try self.pushItem(.{ .const_u64 = av / bv });
                    return;
                } else if (op == .i64_rem_u) {
                    try self.pushItem(.{ .const_u64 = av % bv });
                    return;
                } else if (op == .i64_div_s and !(sa == std.math.minInt(i64) and sb == -1)) {
                    try self.pushItem(.{ .const_u64 = @bitCast(@divTrunc(sa, sb)) });
                    return;
                } else if (op == .i64_rem_s) {
                    const res: u64 = if (sa == std.math.minInt(i64) and sb == -1) 0 else @bitCast(@rem(sa, sb));
                    try self.pushItem(.{ .const_u64 = res });
                    return;
                }
            }
        }

        // Constant non-zero divisor strength reduction & trap elimination (#1190).
        if (b == .const_u64) {
            const bv = b.const_u64;
            const sb: i64 = @bitCast(bv);
            if (bv == 1) {
                if (op == .i64_div_u or op == .i64_div_s) {
                    try self.pushItem(a);
                } else {
                    if (a == .reg) self.freeReg(a.reg) else if (a == .freg) self.freeFReg(a.freg);
                    try self.pushItem(.{ .const_u64 = 0 });
                }
                return;
            }
            if (bv != 0) {
                const ar = try self.materializeRead(a);
                const fused_local = try self.tryFuseDestLocal(instrs, pc.*);
                const dst = if (fused_local) |k|
                    self.pinnedGpr(k)
                else if (ar.owned)
                    ar.reg
                else
                    try self.allocReg();

                if ((op == .i64_div_u or op == .i64_rem_u) and std.math.isPowerOfTwo(bv)) {
                    const k: u6 = @intCast(@ctz(bv));
                    if (op == .i64_div_u) {
                        // LSR Xd, Xa, #k (UBFM Xd, Xa, #k, #63)
                        try self.emit32(0xd340_fc00 | (@as(u32, k) << 16) | (@as(u32, ar.reg) << 5) | dst);
                    } else {
                        // AND Xd, Xa, #(2^k - 1) (N=1, immr=0, imms=k-1)
                        try self.emit32(0x9240_0000 | (@as(u32, k - 1) << 10) | (@as(u32, ar.reg) << 5) | dst);
                    }
                    if (ar.owned and ar.reg != dst) self.freeReg(ar.reg);
                    if (fused_local != null) pc.* += 1 else try self.pushItem(.{ .reg = dst });
                    return;
                }

                if ((op == .i64_div_s or op == .i64_rem_s) and sb > 1 and std.math.isPowerOfTwo(bv)) {
                    // Exact branchless 64-bit signed power-of-2 division / remainder (1 <= k <= 62).
                    const k: u6 = @intCast(@ctz(bv));
                    const lsr_amt: u6 = @intCast(64 - @as(u7, k));
                    // ASR X9, Xa, #63
                    try self.emit32(0x9340_fc00 | (63 << 16) | (@as(u32, ar.reg) << 5) | 9);
                    // ADD X9, Xa, X9, LSR #(64 - k)
                    try self.emit32(0x8b40_0000 | (9 << 16) | (@as(u32, lsr_amt) << 10) | (@as(u32, ar.reg) << 5) | 9);
                    if (op == .i64_div_s) {
                        // ASR Xd, X9, #k
                        try self.emit32(0x9340_fc00 | (@as(u32, k) << 16) | (9 << 5) | dst);
                    } else {
                        // AND X9, X9, #-(2^k) (N=1, immr=64-k, imms=63-k)
                        try self.emit32(0x9240_0000 | (@as(u32, lsr_amt) << 16) | (@as(u32, lsr_amt - 1) << 10) | (9 << 5) | 9);
                        // SUB Xd, Xa, X9
                        try self.emit32(0xcb00_0000 | (9 << 16) | (@as(u32, ar.reg) << 5) | dst);
                    }
                    if (ar.owned and ar.reg != dst) self.freeReg(ar.reg);
                    if (fused_local != null) pc.* += 1 else try self.pushItem(.{ .reg = dst });
                    return;
                }

                if ((op == .i64_div_u or op == .i64_rem_u) and bv >= 3) {
                    // Granlund-Montgomery exact unsigned 64-bit reciprocal multiply via UMULH (0 branches, 0 UDIV!).
                    const magic = computeMagicU64(bv);
                    const q_reg: u5 = if (op == .i64_div_u) dst else 9;
                    try self.asm_.movImmediate64(9, magic.multiplier);
                    if (!magic.add_indicator) {
                        if (magic.shift == 0) {
                            // UMULH Xq, Xa, X9
                            try self.emit32(0x9bc0_7c00 | (9 << 16) | (@as(u32, ar.reg) << 5) | q_reg);
                        } else {
                            // UMULH X9, Xa, X9; LSR Xq, X9, #shift
                            try self.emit32(0x9bc0_7c00 | (9 << 16) | (@as(u32, ar.reg) << 5) | 9);
                            const sh: u6 = @intCast(magic.shift);
                            try self.emit32(0xd340_fc00 | (@as(u32, sh) << 16) | (9 << 5) | q_reg);
                        }
                    } else {
                        // t = UMULH(a, m); q = (t + ((a - t) >> 1)) >> (shift - 1)
                        try self.emit32(0x9bc0_7c00 | (9 << 16) | (@as(u32, ar.reg) << 5) | 9); // UMULH X9, Xa, X9
                        try self.emit32(0xcb00_0000 | (9 << 16) | (@as(u32, ar.reg) << 5) | 10); // SUB X10, Xa, X9
                        try self.emit32(0x8b40_0000 | (10 << 16) | (1 << 10) | (9 << 5) | 9); // ADD X9, X9, X10, LSR #1
                        if (magic.shift > 1) {
                            const sh: u6 = @intCast(magic.shift - 1);
                            try self.emit32(0xd340_fc00 | (@as(u32, sh) << 16) | (9 << 5) | q_reg); // LSR Xq, X9, #(shift-1)
                        } else if (q_reg != 9) {
                            try self.asm_.moveRegister64(q_reg, 9);
                        }
                    }
                    if (op == .i64_rem_u) {
                        try self.asm_.movImmediate64(10, bv);
                        // MSUB Xd, X9, X10, Xa => Xa - q * d
                        try self.emit32(0x9b00_8000 | (10 << 16) | (@as(u32, ar.reg) << 10) | (9 << 5) | dst);
                    }
                    if (ar.owned and ar.reg != dst) self.freeReg(ar.reg);
                    if (fused_local != null) pc.* += 1 else try self.pushItem(.{ .reg = dst });
                    return;
                }

                if ((op == .i64_div_s or op == .i64_rem_s) and sb != -1 and sb != std.math.minInt(i64)) {
                    // Granlund-Montgomery exact signed 64-bit reciprocal multiply via SMULH (0 branches, 0 SDIV!).
                    const magic = computeMagicSigned(i64, sb);
                    const q_reg: u5 = if (op == .i64_div_s) dst else 9;
                    try self.asm_.movImmediate64(9, @bitCast(magic.multiplier));
                    // SMULH X9, Xa, X9
                    try self.emit32(0x9b40_7c00 | (9 << 16) | (@as(u32, ar.reg) << 5) | 9);
                    if (sb > 0 and magic.multiplier < 0) {
                        try self.emit32(0x8b00_0000 | (@as(u32, ar.reg) << 16) | (9 << 5) | 9); // ADD X9, X9, Xa
                    } else if (sb < 0 and magic.multiplier > 0) {
                        try self.emit32(0xcb00_0000 | (@as(u32, ar.reg) << 16) | (9 << 5) | 9); // SUB X9, X9, Xa
                    }
                    if (magic.shift > 0) {
                        try self.emit32(0x9340_fc00 | (@as(u32, magic.shift) << 16) | (9 << 5) | 9); // ASR X9, X9, #s
                    }
                    // ADD Xq, X9, X9, LSR #63 (round toward zero for negative quotient)
                    try self.emit32(@as(u32, 0x8b40_0000) | (9 << 16) | (63 << 10) | (9 << 5) | q_reg);
                    if (op == .i64_rem_s) {
                        try self.asm_.movImmediate64(10, bv);
                        // MSUB Xd, X9, X10, Xa => Xa - q * d
                        try self.emit32(0x9b00_8000 | (10 << 16) | (@as(u32, ar.reg) << 10) | (9 << 5) | dst);
                    }
                    if (ar.owned and ar.reg != dst) self.freeReg(ar.reg);
                    if (fused_local != null) pc.* += 1 else try self.pushItem(.{ .reg = dst });
                    return;
                }

                if (sb != -1) {
                    // sb == minInt(i64): elide BOTH guards.
                    try self.asm_.movImmediate64(10, bv);
                    if (op == .i64_div_s) {
                        try self.emit32(0x9ac0_0c00 | (10 << 16) | (@as(u32, ar.reg) << 5) | dst);
                    } else {
                        try self.emit32(0x9ac0_0c00 | (10 << 16) | (@as(u32, ar.reg) << 5) | 9);
                        try self.emit32(0x9b00_8000 | (10 << 16) | (@as(u32, ar.reg) << 10) | (9 << 5) | dst);
                    }
                    if (ar.owned and ar.reg != dst) self.freeReg(ar.reg);
                    if (fused_local != null) pc.* += 1 else try self.pushItem(.{ .reg = dst });
                    return;
                }

                // sb == -1
                if (op == .i64_div_s) {
                    try self.asm_.movImmediate64(9, 0x8000_0000_0000_0000);
                    try self.asm_.compareRegister64(ar.reg, 9);
                    try self.emitTrapIfCond(.eq, .integer_overflow);
                    // NEG Xd, Xa (SUB Xd, XZR, Xa)
                    try self.emit32(0xcb00_0000 | (@as(u32, ar.reg) << 16) | (31 << 5) | dst);
                } else {
                    try self.asm_.movImmediate64(dst, 0);
                }
                if (ar.owned and ar.reg != dst) self.freeReg(ar.reg);
                if (fused_local != null) pc.* += 1 else try self.pushItem(.{ .reg = dst });
                return;
            }
        }

        const ar = try self.materializeRead(a);
        const br = try self.materializeRead(b);
        const fused_local = try self.tryFuseDestLocal(instrs, pc.*);
        const dst = if (fused_local) |k|
            self.pinnedGpr(k)
        else if (ar.owned)
            ar.reg
        else if (br.owned)
            br.reg
        else
            try self.allocReg();
        try self.emitTrapIfZero64(br.reg, .integer_divide_by_zero);
        if (op == .i64_div_s or op == .i64_rem_s) {
            try self.asm_.movImmediate64(9, 0x8000_0000_0000_0000);
            try self.asm_.compareRegister64(ar.reg, 9);
            const not_min = try self.asm_.branchConditionPlaceholder(.ne);
            try self.asm_.movImmediate64(10, 0xffff_ffff_ffff_ffff);
            try self.asm_.compareRegister64(br.reg, 10);
            if (op == .i64_div_s) {
                try self.emitTrapIfCond(.eq, .integer_overflow);
                self.asm_.patchConditionBranch(not_min, self.asm_.position()) catch return error.CodeTooLarge;
                try self.emit32(0x9ac0_0c00 | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 5) | dst); // SDIV Xd
            } else {
                const not_neg1 = try self.asm_.branchConditionPlaceholder(.ne);
                try self.asm_.movImmediate64(dst, 0);
                const done = try self.asm_.branchPlaceholder();
                const normal = self.asm_.position();
                self.asm_.patchConditionBranch(not_min, normal) catch return error.CodeTooLarge;
                self.asm_.patchConditionBranch(not_neg1, normal) catch return error.CodeTooLarge;
                try self.emit32(0x9ac0_0c00 | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 5) | 9); // SDIV X9
                try self.emit32(0x9b00_8000 | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 10) | (9 << 5) | dst); // MSUB Xd
                self.asm_.patchBranch(done, self.asm_.position()) catch return error.CodeTooLarge;
            }
        } else if (op == .i64_div_u) {
            try self.emit32(0x9ac0_0800 | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 5) | dst); // UDIV Xd
        } else {
            try self.emit32(0x9ac0_0800 | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 5) | 9); // UDIV X9
            try self.emit32(0x9b00_8000 | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 10) | (9 << 5) | dst); // MSUB Xd
        }
        if (ar.owned and ar.reg != dst) self.freeReg(ar.reg);
        if (br.owned and br.reg != dst) self.freeReg(br.reg);
        if (fused_local != null) pc.* += 1 else try self.pushItem(.{ .reg = dst });
    }

    fn emitUnaryInt(self: *OptCompiler, base: u32, is64: bool) OptError!void {
        _ = is64;
        const a = self.popItem();
        const ar = try self.materializeRead(a);
        const rd = if (ar.owned) ar.reg else try self.allocReg();
        try self.emit32(base | (@as(u32, ar.reg) << 5) | rd);
        try self.pushItem(.{ .reg = rd });
    }

    fn emitFloatUnary(self: *OptCompiler, base: u32, instrs: []const types.Instr, pc: *usize) OptError!void {
        const a = self.popItem();
        const ar = try self.materializeReadFloat(a);
        const fused_local = try self.tryFuseDestFloatLocal(instrs, pc.*);
        const dst = if (fused_local) |k|
            self.pinnedFpr(k)
        else if (ar.owned)
            ar.reg
        else
            try self.allocFReg();
        try self.emit32(base | (@as(u32, ar.reg) << 5) | dst);
        if (ar.owned and ar.reg != dst) self.freeFReg(ar.reg);
        if (fused_local != null) {
            pc.* += 1;
        } else {
            try self.pushItem(.{ .freg = dst });
        }
    }

    fn emitFloatBin(self: *OptCompiler, base: u32, instrs: []const types.Instr, pc: *usize) OptError!void {
        const b = self.popItem();
        const a = self.popItem();
        const is_f64 = (base & (1 << 22)) != 0;
        const ar = try self.materializeReadFloatTyped(a, is_f64);
        const br = try self.materializeReadFloatTyped(b, is_f64);
        const fused_local = try self.tryFuseDestFloatLocal(instrs, pc.*);
        const dst = if (fused_local) |k|
            self.pinnedFpr(k)
        else if (ar.owned)
            ar.reg
        else if (br.owned)
            br.reg
        else
            try self.allocFReg();
        try self.emit32(base | (@as(u32, br.reg) << 16) | (@as(u32, ar.reg) << 5) | dst);
        if (ar.owned and ar.reg != dst) self.freeFReg(ar.reg);
        if (br.owned and br.reg != dst) self.freeFReg(br.reg);
        if (fused_local != null) {
            pc.* += 1;
        } else {
            try self.pushItem(.{ .freg = dst });
        }
    }

    fn emitFloatCopysign(self: *OptCompiler, is_f64: bool) OptError!void {
        const b = self.popItem();
        const a = self.popItem();
        try self.materializeInto(a, 9);
        try self.materializeInto(b, 10);
        const rd = try self.allocReg();
        if (is_f64) {
            try self.asm_.movImmediate64(rd, 0x7fff_ffff_ffff_ffff);
            try self.asm_.andRegister64(9, 9, rd);
            try self.asm_.movImmediate64(rd, 0x8000_0000_0000_0000);
            try self.asm_.andRegister64(10, 10, rd);
            try self.emit32(@as(u32, 0xaa00_0000) | (10 << 16) | (9 << 5) | rd); // ORR Xd, X9, X10
        } else {
            try self.asm_.movImmediate64(rd, 0x7fff_ffff);
            try self.asm_.andRegister32(9, 9, rd);
            try self.asm_.movImmediate64(rd, 0x8000_0000);
            try self.asm_.andRegister32(10, 10, rd);
            try self.asm_.orRegister32(rd, 9, 10);
        }
        const fd = try self.allocFReg();
        if (is_f64) {
            try self.asm_.moveFloatFromRegister64(fd, rd);
        } else {
            try self.emitFmovSFromW(fd, rd);
        }
        self.freeReg(rd);
        try self.pushItem(.{ .freg = fd });
    }

    fn emitTruncFloatToInt(
        self: *OptCompiler,
        is_f64: bool,
        is_i64: bool,
        is_signed: bool,
        lower_bits: u64,
        lower_inclusive: bool,
        upper_bits: u64,
    ) OptError!void {
        const a = self.popItem();
        const ar = try self.materializeReadFloat(a);
        defer if (ar.owned) self.freeFReg(ar.reg);
        const rd = try self.allocReg();
        if (is_f64) {
            try self.asm_.compareFloat64(ar.reg, ar.reg);
            try self.emitTrapIfCond(.vs, .invalid_conversion_to_integer);
            try self.asm_.movImmediate64(9, lower_bits);
            try self.asm_.moveFloatFromRegister64(29, 9);
            try self.asm_.compareFloat64(ar.reg, 29);
            try self.emitTrapIfCond(if (lower_inclusive) .mi else .ls, .integer_overflow);
            try self.asm_.movImmediate64(9, upper_bits);
            try self.asm_.moveFloatFromRegister64(29, 9);
            try self.asm_.compareFloat64(ar.reg, 29);
            try self.emitTrapIfCond(.ge, .integer_overflow);
            const base: u32 = if (is_i64)
                (if (is_signed) 0x9e78_0000 else 0x9e79_0000)
            else
                (if (is_signed) 0x1e78_0000 else 0x1e79_0000);
            try self.emit32(base | (@as(u32, ar.reg) << 5) | rd);
        } else {
            try self.emitFcmp32(ar.reg, ar.reg);
            try self.emitTrapIfCond(.vs, .invalid_conversion_to_integer);
            try self.asm_.movImmediate64(9, lower_bits);
            try self.emitFmovSFromW(29, 9);
            try self.emitFcmp32(ar.reg, 29);
            try self.emitTrapIfCond(if (lower_inclusive) .mi else .ls, .integer_overflow);
            try self.asm_.movImmediate64(9, upper_bits);
            try self.emitFmovSFromW(29, 9);
            try self.emitFcmp32(ar.reg, 29);
            try self.emitTrapIfCond(.ge, .integer_overflow);
            const base: u32 = if (is_i64)
                (if (is_signed) 0x9e38_0000 else 0x9e39_0000)
            else
                (if (is_signed) 0x1e38_0000 else 0x1e39_0000);
            try self.emit32(base | (@as(u32, ar.reg) << 5) | rd);
        }
        try self.pushItem(.{ .reg = rd });
    }

    fn emitSlotPtr(self: *OptCompiler, dst: u5, byte_off: u64) OptError!void {
        if (byte_off <= 4095) {
            try self.asm_.addImmediate64(dst, 20, @intCast(byte_off));
        } else {
            try self.asm_.movImmediate64(dst, byte_off);
            try self.asm_.addRegister64(dst, 20, dst);
        }
    }

    fn compileEnd(self: *OptCompiler) OptError!void {
        var frame = self.control.pop().?;
        defer frame.deinit(self.allocator);
        if (frame.kind == .function) {
            if (!frame.is_unreachable) {
                const cur_sp: u32 = @intCast(self.vstack.items.len);
                var i: u32 = 0;
                while (i < frame.result_count) : (i += 1) {
                    const item = self.vstack.items[cur_sp - frame.result_count + i];
                    try self.storeItemToSlot(item, i);
                }
            }
            self.reg_used = 0;
            self.freg_used = 0;
            return;
        }
        if (!frame.is_unreachable) {
            try self.flushAll();
        }
        const end_pos = self.asm_.position();
        if (frame.if_false_branch) |fb| {
            if (frame.if_false_is_cond)
                self.asm_.patchConditionBranch(fb, end_pos) catch return error.CodeTooLarge
            else
                self.asm_.patchCompareBranch(fb, end_pos) catch return error.CodeTooLarge;
        }
        if (frame.else_skip_branch) |es| {
            self.asm_.patchBranch(es, end_pos) catch return error.CodeTooLarge;
        }
        for (frame.end_branches.items) |br_at| {
            self.asm_.patchBranch(br_at, end_pos) catch return error.CodeTooLarge;
        }
        try self.clearVStackToSpills(frame.base_sp, frame.result_types);
    }
};

/// Host-agnostic AArch64 optimizing Wasm codegen (produces portable ARMv8.0-A
/// raw machine code without mapping executable memory; safe for offline AOT).
pub fn compileAArch64Code(
    gpa: std.mem.Allocator,
    mod: *const types.Module,
    mem0_usable: bool,
    def_idx: u32,
    has_calls: bool,
) OptError!baseline.CompiledCode {
    return compileAArch64CodeWithLse(gpa, mod, mem0_usable, def_idx, has_calls, false);
}

/// Host-agnostic AArch64 optimizing Wasm codegen with explicit ARMv8.1-A LSE
/// hardware atomic selection (`has_lse = true` emits `LDADDAL`/`SWPAL`/`CASAL`).
pub fn compileAArch64CodeWithLse(
    gpa: std.mem.Allocator,
    mod: *const types.Module,
    mem0_usable: bool,
    def_idx: u32,
    has_calls: bool,
    has_lse: bool,
) OptError!baseline.CompiledCode {
    return compileAArch64CodeWithFeatures(gpa, mod, mem0_usable, def_idx, has_calls, has_lse, false);
}

/// Host-agnostic AArch64 optimizing Wasm codegen with explicit ISA extensions.
pub fn compileAArch64CodeWithFeatures(
    gpa: std.mem.Allocator,
    mod: *const types.Module,
    mem0_usable: bool,
    def_idx: u32,
    has_calls: bool,
    has_lse: bool,
    has_dotprod: bool,
) OptError!baseline.CompiledCode {
    const elig = checkEligibility(mod, mem0_usable, def_idx) orelse return error.Ineligible;
    const fty = mod.funcTypeAt(mod.funcs[def_idx]).?;
    const body = &mod.code[def_idx];

    const param_count: u32 = @intCast(fty.params.len);
    const result_count: u32 = @intCast(fty.results.len);
    const total_locals: u32 = param_count + @as(u32, @intCast(body.locals.len));
    const max_stack: u32 = if (def_idx < mod.operand_depths.len) mod.operand_depths[def_idx] else 64;
    const min_slots = @max(total_locals + max_stack + 4, result_count);
    const slot_stride: u32 = if (elig.has_v128) 16 else 8;
    const max_slots_for_stride: usize = if (elig.has_v128) baseline.max_frame_slots_v128 else max_frame_slots;
    if (min_slots > max_slots_for_stride) return error.FrameTooLarge;

    const local_locs: []LocalLoc = if (total_locals > 0) try gpa.alloc(LocalLoc, total_locals) else &.{};
    defer if (local_locs.len > 0) gpa.free(local_locs);
    var pinned_gpr: u32 = 0;
    var pinned_fpr: u32 = 0;
    var pinned_vpr: u32 = 0;
    for (0..total_locals) |i| {
        const vt: types.ValType = if (i < param_count) fty.params[i] else body.locals[i - param_count];
        if (vt == .v128) {
            // Pin v128 locals in caller-saved q16..q23 only for leaf functions;
            // non-leaf SIMD functions keep v128 locals in 16-byte frame slots so
            // they survive calls, memory.grow, bulk-memory, and atomic wait/notify (#1258).
            if (!elig.has_calls_or_grow and pinned_vpr < max_pinned_vpr_locals) {
                local_locs[i] = .{ .vpr = @intCast(16 + pinned_vpr) };
                pinned_vpr += 1;
            } else {
                local_locs[i] = .{ .frame = @intCast(i) };
            }
        } else if (isFloatValType(vt)) {
            if (pinned_fpr < max_pinned_fpr_locals) {
                local_locs[i] = .{ .fpr = @intCast(8 + pinned_fpr) };
                pinned_fpr += 1;
            } else {
                local_locs[i] = .{ .frame = @intCast(i) };
            }
        } else {
            if (pinned_gpr < max_pinned_gpr_locals) {
                local_locs[i] = .{ .gpr = @intCast(21 + pinned_gpr) };
                pinned_gpr += 1;
            } else {
                local_locs[i] = .{ .frame = @intCast(i) };
            }
        }
    }

    const hoisted = if (!elig.has_calls_or_grow) collectHoistedVConsts(body.instrs) else HoistedVConsts{};

    var compiler = OptCompiler{
        .allocator = gpa,
        .mod = mod,
        .def_idx = def_idx,
        .asm_ = try Assembler.initDynamic(gpa, @max(body.instrs.len * 12, 256)),
        .param_count = param_count,
        .result_count = result_count,
        .total_locals = total_locals,
        .local_locs = local_locs,
        .pinned_gpr_count = pinned_gpr,
        .pinned_fpr_count = pinned_fpr,
        .pinned_vpr_count = pinned_vpr,
        .has_v128 = elig.has_v128,
        .slot_stride = slot_stride,
        .uses_mem0 = elig.uses_mem0,
        .mem0_shared = elig.mem0_shared,
        .frame_slots = min_slots,
        .has_calls = has_calls,
        .has_lse = has_lse,
        .has_dotprod = has_dotprod,
        .hoisted_vconsts = hoisted.values,
        .hoisted_vconst_count = hoisted.count,
    };
    defer compiler.deinit();
    return try compiler.compile();
}

/// Attempt to compile and publish `def_idx` through the AArch64 optimizing compiler.
/// Returns `error.Ineligible` if the function uses features outside the
/// optimizing subset so the caller can cleanly compile via baseline.
pub fn compileFunction(
    gpa: std.mem.Allocator,
    mod: *const types.Module,
    mem0_usable: bool,
    def_idx: u32,
    has_calls: bool,
) OptError!CompiledFunc {
    if (!baseline.supported or builtin.cpu.arch != .aarch64) return error.UnsupportedTarget;
    var cc = try compileAArch64CodeWithFeatures(gpa, mod, mem0_usable, def_idx, has_calls, host_has_lse, host_has_dotprod);
    defer cc.deinit();
    const memory = executable_memory.Memory.initFromBytes(cc.code) catch |err| switch (err) {
        error.UnsupportedTarget => return error.UnsupportedTarget,
        else => return error.OutOfMemory,
    };
    const entry: EntryFn = @ptrCast(@alignCast(memory.executableBytes().ptr));
    return .{
        .memory = memory,
        .entry = entry,
        .param_count = cc.param_count,
        .result_count = cc.result_count,
        .total_locals = cc.total_locals,
        .frame_slots = cc.frame_slots,
        .has_calls = cc.has_calls,
        .has_loops = cc.has_loops,
        .has_v128 = cc.has_v128,
        .used_optimizer = cc.used_optimizer,
        .unwind = cc.unwind,
    };
}

test "wasm optimize aarch64: 64-bit UMULH unsigned & 32/64-bit SMULL/SMULH signed magic div/rem exactness (#1195)" {
    const decode = @import("decode.zig");
    const validate = @import("validate.zig");
    const exec = @import("exec.zig");
    const alloc = std.testing.allocator;

    const H = struct {
        fn uleb(out: *std.ArrayList(u8), a: std.mem.Allocator, val: usize) !void {
            var v = val;
            while (true) {
                var b: u8 = @intCast(v & 0x7f);
                v >>= 7;
                if (v != 0) b |= 0x80;
                try out.append(a, b);
                if (v == 0) break;
            }
        }
        fn sleb32(out: *std.ArrayList(u8), a: std.mem.Allocator, val: i32) !void {
            var v = val;
            while (true) {
                var b: u8 = @intCast(v & 0x7f);
                v >>= 7;
                const done = (v == 0 and (b & 0x40) == 0) or (v == -1 and (b & 0x40) != 0);
                if (!done) b |= 0x80;
                try out.append(a, b);
                if (done) break;
            }
        }
        fn sleb64(out: *std.ArrayList(u8), a: std.mem.Allocator, val: i64) !void {
            var v = val;
            while (true) {
                var b: u8 = @intCast(v & 0x7f);
                v >>= 7;
                const done = (v == 0 and (b & 0x40) == 0) or (v == -1 and (b & 0x40) != 0);
                if (!done) b |= 0x80;
                try out.append(a, b);
                if (done) break;
            }
        }
        fn sec(out: *std.ArrayList(u8), a: std.mem.Allocator, id: u8, payload: []const u8) !void {
            try out.append(a, id);
            try uleb(out, a, payload.len);
            try out.appendSlice(a, payload);
        }
    };

    const u64_divs = [_]u64{
        3, 5, 6, 7, 9, 10, 11, 13, 100, 1000, 1_000_000_007,
        0x7fff_ffff_ffff_ffff, 0x8000_0000_0000_0001,
        0xffff_ffff_ffff_fffe, 0xffff_ffff_ffff_ffff,
    };
    const s32_divs = [_]i32{
        -2147483647, -1_000_000_007, -100, -10, -8, -7, -4, -3, -2,
        3, 5, 6, 7, 9, 10, 11, 13, 100, 1_000_000_007, 2147483647,
    };
    const s64_divs = [_]i64{
        -9223372036854775807, -1_000_000_007, -100, -10, -8, -7, -4, -3, -2,
        3, 5, 6, 7, 9, 10, 11, 13, 100, 1_000_000_007, 9223372036854775807,
    };

    const total_funcs = u64_divs.len * 2 + s32_divs.len * 2 + s64_divs.len * 2;

    var wasm: std.ArrayList(u8) = .empty;
    defer wasm.deinit(alloc);
    try wasm.appendSlice(alloc, &.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 });
    // Type 0: (i64) -> i64; Type 1: (i32) -> i32
    try H.sec(&wasm, alloc, 1, &.{ 2, 0x60, 1, 0x7e, 1, 0x7e, 0x60, 1, 0x7f, 1, 0x7f });

    var func_sec: std.ArrayList(u8) = .empty;
    defer func_sec.deinit(alloc);
    try H.uleb(&func_sec, alloc, total_funcs);
    for (0..u64_divs.len * 2) |_| try func_sec.append(alloc, 0);
    for (0..s32_divs.len * 2) |_| try func_sec.append(alloc, 1);
    for (0..s64_divs.len * 2) |_| try func_sec.append(alloc, 0);
    try H.sec(&wasm, alloc, 3, func_sec.items);

    var code_sec: std.ArrayList(u8) = .empty;
    defer code_sec.deinit(alloc);
    try H.uleb(&code_sec, alloc, total_funcs);

    for (u64_divs) |d| {
        inline for (.{ @as(u8, 0x80), @as(u8, 0x82) }) |op_byte| {
            var b: std.ArrayList(u8) = .empty;
            defer b.deinit(alloc);
            try b.appendSlice(alloc, &.{ 0, 0x20, 0, 0x42 });
            try H.sleb64(&b, alloc, @bitCast(d));
            try b.appendSlice(alloc, &.{ op_byte, 0x0b });
            try H.uleb(&code_sec, alloc, b.items.len);
            try code_sec.appendSlice(alloc, b.items);
        }
    }
    for (s32_divs) |d| {
        inline for (.{ @as(u8, 0x6d), @as(u8, 0x6f) }) |op_byte| {
            var b: std.ArrayList(u8) = .empty;
            defer b.deinit(alloc);
            try b.appendSlice(alloc, &.{ 0, 0x20, 0, 0x41 });
            try H.sleb32(&b, alloc, d);
            try b.appendSlice(alloc, &.{ op_byte, 0x0b });
            try H.uleb(&code_sec, alloc, b.items.len);
            try code_sec.appendSlice(alloc, b.items);
        }
    }
    for (s64_divs) |d| {
        inline for (.{ @as(u8, 0x7f), @as(u8, 0x81) }) |op_byte| {
            var b: std.ArrayList(u8) = .empty;
            defer b.deinit(alloc);
            try b.appendSlice(alloc, &.{ 0, 0x20, 0, 0x42 });
            try H.sleb64(&b, alloc, d);
            try b.appendSlice(alloc, &.{ op_byte, 0x0b });
            try H.uleb(&code_sec, alloc, b.items.len);
            try code_sec.appendSlice(alloc, b.items);
        }
    }
    try H.sec(&wasm, alloc, 10, code_sec.items);

    var diag = types.Diagnostic{};
    const mod = try decode.decode(alloc, wasm.items, &diag);
    defer decode.destroyModule(alloc, mod);
    try validate.validate(mod, &diag);

    // 1. Verify zero UDIV/SDIV instructions are emitted in any of the 110 functions!
    for (0..total_funcs) |fi| {
        var cc = try compileAArch64Code(alloc, mod, false, @intCast(fi), false);
        defer cc.deinit();
        var off: usize = 0;
        while (off + 4 <= cc.code.len) : (off += 4) {
            const insn = std.mem.readInt(u32, cc.code[off..][0..4], .little);
            // UDIV/SDIV 32/64-bit: (insn & 0x7fe0_f800) == 0x1ac0_0800
            try std.testing.expect((insn & 0x7fe0_f800) != 0x1ac0_0800);
        }
    }

    if (!baseline.supported) return;

    // 2. Execute live on AArch64 hardware and diff bit-for-bit against portable interpreter!
    const ref_inst = try exec.instantiate(alloc, mod, .{}, &diag);
    defer exec.destroyInstance(alloc, ref_inst);
    ref_inst.enable_native_baseline = false;

    const opt_inst = try exec.instantiate(alloc, mod, .{}, &diag);
    defer exec.destroyInstance(alloc, opt_inst);
    opt_inst.enable_native_baseline = true;
    opt_inst.enable_native_optimize = true;

    const u64_vals = [_]u64{
        0, 1, 2, 3, 7, 10, 99, 1000, 1_000_000_007,
        0x7fff_ffff_ffff_fffe, 0x7fff_ffff_ffff_ffff,
        0x8000_0000_0000_0000, 0x8000_0000_0000_0001,
        0xffff_ffff_ffff_fffe, 0xffff_ffff_ffff_ffff,
    };
    const s32_vals = [_]i32{
        std.math.minInt(i32), std.math.minInt(i32) + 1, -1_000_000_007,
        -100, -10, -7, -3, -2, -1, 0, 1, 2, 3, 7, 10, 100,
        1_000_000_007, std.math.maxInt(i32) - 1, std.math.maxInt(i32),
    };
    const s64_vals = [_]i64{
        std.math.minInt(i64), std.math.minInt(i64) + 1, -1_000_000_007,
        -100, -10, -7, -3, -2, -1, 0, 1, 2, 3, 7, 10, 100,
        1_000_000_007, std.math.maxInt(i64) - 1, std.math.maxInt(i64),
    };

    var ref_out = [_]u64{0};
    var opt_out = [_]u64{0};
    var fi: u32 = 0;

    for (0..u64_divs.len * 2) |_| {
        for (u64_vals) |v| {
            try exec.invoke(ref_inst, fi, &.{v}, &ref_out, &diag);
            try exec.invoke(opt_inst, fi, &.{v}, &opt_out, &diag);
            try std.testing.expectEqual(ref_out[0], opt_out[0]);
        }
        fi += 1;
    }
    for (0..s32_divs.len * 2) |_| {
        for (s32_vals) |v| {
            const arg: u64 = @as(u32, @bitCast(v));
            try exec.invoke(ref_inst, fi, &.{arg}, &ref_out, &diag);
            try exec.invoke(opt_inst, fi, &.{arg}, &opt_out, &diag);
            try std.testing.expectEqual(ref_out[0], opt_out[0]);
        }
        fi += 1;
    }
    for (0..s64_divs.len * 2) |_| {
        for (s64_vals) |v| {
            const arg: u64 = @bitCast(v);
            try exec.invoke(ref_inst, fi, &.{arg}, &ref_out, &diag);
            try exec.invoke(opt_inst, fi, &.{arg}, &opt_out, &diag);
            try std.testing.expectEqual(ref_out[0], opt_out[0]);
        }
        fi += 1;
    }
    try std.testing.expectEqual(@as(u32, @intCast(total_funcs)), opt_inst.nativeBaselineStats().optimized_functions);
}

test "wasm optimize aarch64: out-of-line checkpoint stubs, CMN/swapped compares, shifted-reg ALU, and byte mem0 bounds (#1196)" {
    const decode = @import("decode.zig");
    const validate = @import("validate.zig");
    const exec = @import("exec.zig");
    const alloc = std.testing.allocator;

    const H = struct {
        fn uleb(out: *std.ArrayList(u8), a: std.mem.Allocator, val: usize) !void {
            var v = val;
            while (true) {
                var b: u8 = @intCast(v & 0x7f);
                v >>= 7;
                if (v != 0) b |= 0x80;
                try out.append(a, b);
                if (v == 0) break;
            }
        }
        fn sleb32(out: *std.ArrayList(u8), a: std.mem.Allocator, val: i32) !void {
            var v = val;
            while (true) {
                var b: u8 = @intCast(v & 0x7f);
                v >>= 7;
                const done = (v == 0 and (b & 0x40) == 0) or (v == -1 and (b & 0x40) != 0);
                if (!done) b |= 0x80;
                try out.append(a, b);
                if (done) break;
            }
        }
        fn sec(out: *std.ArrayList(u8), a: std.mem.Allocator, id: u8, payload: []const u8) !void {
            try out.append(a, id);
            try uleb(out, a, payload.len);
            try out.appendSlice(a, payload);
        }
    };

    var wasm: std.ArrayList(u8) = .empty;
    defer wasm.deinit(alloc);
    try wasm.appendSlice(alloc, &.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 });
    // Type 0: (i32) -> i32; Type 1: (i32, i32) -> i32; Type 2: (i64, i64) -> i64
    try H.sec(&wasm, alloc, 1, &.{
        3,
        0x60, 1, 0x7f, 1, 0x7f,
        0x60, 2, 0x7f, 0x7f, 1, 0x7f,
        0x60, 2, 0x7e, 0x7e, 1, 0x7e,
    });
    // 5 funcs: f0(t0)=loop+cmn, f1(t0)=cmn+swapped cmp bitmask, f2(t1)=shifted32, f3(t2)=shifted64, f4(t0)=byte load
    try H.sec(&wasm, alloc, 3, &.{ 5, 0, 0, 1, 2, 0 });
    // 1 memory: 1 page (64 KiB)
    try H.sec(&wasm, alloc, 5, &.{ 1, 0x00, 1 });

    // f0(n): loop counting down to -1 with CMN (`n != -1`)
    const b0 = [_]u8{
        1, 1, 0x7f, // local 1 = count
        0x03, 0x40,
        0x20, 1, 0x41, 1, 0x6a, 0x21, 1, // count += 1
        0x20, 0, 0x41, 1, 0x6b, 0x22, 0, // n -= 1
        0x41, 0x7f, 0x47, 0x0d, 0, // n != -1 -> br_if 0
        0x0b,
        0x20, 1, 0x0b,
    };

    // f1(x): pack 10 comparisons (CMN with -1 & -4095, plus constant-on-LHS swapped compares) into a bitmask
    var b1: std.ArrayList(u8) = .empty;
    defer b1.deinit(alloc);
    try b1.appendSlice(alloc, &.{ 1, 1, 0x7f }); // local 1 = mask
    const ops = [_]u8{ 0x46, 0x47, 0x48, 0x49, 0x4a, 0x4b, 0x4c, 0x4d, 0x4e, 0x4f };
    for (ops, 0..) |op_b, idx| {
        // if (x <op> -1) mask |= (1 << idx)
        try b1.appendSlice(alloc, &.{ 0x20, 0, 0x41, 0x7f, op_b, 0x04, 0x40 });
        try b1.appendSlice(alloc, &.{ 0x20, 1, 0x41 });
        try H.sleb32(&b1, alloc, @as(i32, 1) << @intCast(idx));
        try b1.appendSlice(alloc, &.{ 0x72, 0x21, 1, 0x0b });
        // if (-4095 <op> x) mask |= (1 << (idx + 10))
        try b1.appendSlice(alloc, &.{ 0x41 });
        try H.sleb32(&b1, alloc, -4095);
        try b1.appendSlice(alloc, &.{ 0x20, 0, op_b, 0x04, 0x40 });
        try b1.appendSlice(alloc, &.{ 0x20, 1, 0x41 });
        try H.sleb32(&b1, alloc, @as(i32, 1) << @intCast(idx + 10));
        try b1.appendSlice(alloc, &.{ 0x72, 0x21, 1, 0x0b });
    }
    try b1.appendSlice(alloc, &.{ 0x20, 1, 0x0b });

    // f2(a, b): 32-bit shifted-register add/sub/and/or/xor with shl/shr_u/shr_s
    const b2 = [_]u8{
        0,
        0x20, 0, 0x20, 1, 0x41, 2, 0x74, 0x6a, // a + (b << 2)
        0x20, 1, 0x41, 3, 0x76, 0x6b, // - (b >>u 3)
        0x20, 0, 0x41, 5, 0x75, 0x73, // ^ (a >>s 5)
        0x20, 1, 0x41, 7, 0x74, 0x72, // | (b << 7)
        0x20, 0, 0x41, 1, 0x76, 0x71, // & (a >>u 1)
        0x0b,
    };

    // f3(a, b): 64-bit shifted-register add/sub/and/or/xor with shl/shr_u/shr_s
    const b3 = [_]u8{
        0,
        0x20, 0, 0x20, 1, 0x42, 3, 0x86, 0x7c, // a + (b << 3)
        0x20, 1, 0x42, 17, 0x88, 0x7d, // - (b >>u 17)
        0x20, 0, 0x42, 13, 0x87, 0x85, // ^ (a >>s 13)
        0x20, 1, 0x42, 35, 0x86, 0x84, // | (b << 35)
        0x20, 0, 0x42, 9, 0x88, 0x83, // & (a >>u 9)
        0x0b,
    };

    // f4(addr): byte load from mem0
    const b4 = [_]u8{
        0,
        0x20, 0, 0x2d, 0, 0, // i32.load8_u offset=0
        0x0b,
    };

    var code_sec: std.ArrayList(u8) = .empty;
    defer code_sec.deinit(alloc);
    try code_sec.append(alloc, 5);
    try H.uleb(&code_sec, alloc, b0.len);
    try code_sec.appendSlice(alloc, &b0);
    try H.uleb(&code_sec, alloc, b1.items.len);
    try code_sec.appendSlice(alloc, b1.items);
    try H.uleb(&code_sec, alloc, b2.len);
    try code_sec.appendSlice(alloc, &b2);
    try H.uleb(&code_sec, alloc, b3.len);
    try code_sec.appendSlice(alloc, &b3);
    try H.uleb(&code_sec, alloc, b4.len);
    try code_sec.appendSlice(alloc, &b4);
    try H.sec(&wasm, alloc, 10, code_sec.items);

    var diag = types.Diagnostic{};
    const mod = try decode.decode(alloc, wasm.items, &diag);
    defer decode.destroyModule(alloc, mod);
    try validate.validate(mod, &diag);

    if (!baseline.supported) return;

    const ref_inst = try exec.instantiate(alloc, mod, .{}, &diag);
    defer exec.destroyInstance(alloc, ref_inst);
    ref_inst.enable_native_baseline = false;

    const opt_inst = try exec.instantiate(alloc, mod, .{}, &diag);
    defer exec.destroyInstance(alloc, opt_inst);
    opt_inst.enable_native_baseline = true;
    opt_inst.enable_native_optimize = true;

    ref_inst.mems[0].bytes()[0] = 0x5a;
    opt_inst.mems[0].bytes()[0] = 0x5a;
    ref_inst.mems[0].bytes()[65535] = 0xc3;
    opt_inst.mems[0].bytes()[65535] = 0xc3;

    var ro = [_]u64{0};
    var oo = [_]u64{0};

    // 1. Hot loop + out-of-line checkpoint normal completion & interrupt trap!
    try exec.invoke(ref_inst, 0, &.{1000}, &ro, &diag);
    try exec.invoke(opt_inst, 0, &.{1000}, &oo, &diag);
    try std.testing.expectEqual(ro[0], oo[0]);

    const ChkState = struct {
        calls: u32 = 0,
        stop_at: u32 = 2,
        fn cb(ctx_ptr: ?*anyopaque) callconv(.c) u32 {
            const st: *@This() = @ptrCast(@alignCast(ctx_ptr.?));
            st.calls += 1;
            return if (st.calls >= st.stop_at) 1 else 0;
        }
    };
    var compiled_loop = switch (builtin.cpu.arch) {
        .aarch64 => try compileFunction(alloc, mod, true, 0, false),
        .x86_64 => try @import("optimize_x86_64.zig").compileFunction(alloc, mod, true, 0, false),
        else => return error.SkipZigTest,
    };
    defer compiled_loop.memory.deinit();
    var chk = ChkState{ .stop_at = 2 };
    var frame_buf: [32]u64 = @splat(0);
    frame_buf[0] = 100_000;
    var rctx = baseline.RuntimeContext{
        .mem0_base = opt_inst.mems[0].bytes().ptr,
        .mem0_len = opt_inst.mems[0].bytes().len,
        .stack_end = frame_buf[0..].ptr + frame_buf.len,
        .checkpoint_fn = &ChkState.cb,
        .checkpoint_ctx = @ptrCast(&chk),
        .checkpoint_countdown = 16,
    };
    const trap_code = compiled_loop.entry(&rctx, &frame_buf);
    try std.testing.expectEqual(@intFromEnum(TrapCode.interrupted), trap_code);
    try std.testing.expectEqual(@as(u32, 2), chk.calls);

    // Also verify out-of-line checkpoint runs cleanly to completion when callback returns 0!
    chk = .{ .stop_at = 9999 };
    frame_buf = @splat(0);
    frame_buf[0] = 600;
    rctx.checkpoint_countdown = 16;
    const ok_code = compiled_loop.entry(&rctx, &frame_buf);
    try std.testing.expectEqual(@intFromEnum(TrapCode.ok), ok_code);
    try std.testing.expectEqual(@as(u64, 601), frame_buf[0]);
    try std.testing.expect(chk.calls >= 3);

    // 2. CMN & swapped compares across edge values
    const cmp_vals = [_]i32{
        std.math.minInt(i32), -4096, -4095, -4094, -2, -1, 0, 1, 4095, 4096, std.math.maxInt(i32),
    };
    for (cmp_vals) |v| {
        const arg: u64 = @as(u32, @bitCast(v));
        try exec.invoke(ref_inst, 1, &.{arg}, &ro, &diag);
        try exec.invoke(opt_inst, 1, &.{arg}, &oo, &diag);
        try std.testing.expectEqual(ro[0], oo[0]);
    }

    // 3. Shifted-register 32-bit & 64-bit ALU fusion
    for ([_]u64{ 0, 1, 0x1234_5678, 0x8000_0000, 0xffff_ffff }) |a| {
        for ([_]u64{ 0, 7, 0x9abc_def0, 0xffff_ffff }) |b| {
            try exec.invoke(ref_inst, 2, &.{ a, b }, &ro, &diag);
            try exec.invoke(opt_inst, 2, &.{ a, b }, &oo, &diag);
            try std.testing.expectEqual(ro[0], oo[0]);

            const a64 = (a << 32) | b;
            const b64 = (b << 32) | a;
            try exec.invoke(ref_inst, 3, &.{ a64, b64 }, &ro, &diag);
            try exec.invoke(opt_inst, 3, &.{ a64, b64 }, &oo, &diag);
            try std.testing.expectEqual(ro[0], oo[0]);
        }
    }

    // 4. Byte mem0 bounds fast path: 0 & 65535 succeed; 65536 & 0xffff_ffff trap OOB
    for ([_]u64{ 0, 65535 }) |addr| {
        try exec.invoke(ref_inst, 4, &.{addr}, &ro, &diag);
        try exec.invoke(opt_inst, 4, &.{addr}, &oo, &diag);
        try std.testing.expectEqual(ro[0], oo[0]);
    }
    for ([_]u64{ 65536, 0xffff_ffff }) |addr| {
        try std.testing.expectError(error.Trap, exec.invoke(opt_inst, 4, &.{addr}, &oo, &diag));
    }
    try std.testing.expectEqual(@as(u32, 5), opt_inst.nativeBaselineStats().optimized_functions);
}

test "wasm optimize AArch64: fused cmp+select+local.set and branchless NEON v128 select (#1206)" {
    if (!baseline.supported or builtin.cpu.arch != .aarch64) return error.SkipZigTest;
    const decode = @import("decode.zig");
    const validate = @import("validate.zig");
    const exec = @import("exec.zig");
    const alloc = std.testing.allocator;

    const H = struct {
        fn appendUleb(out: *std.ArrayList(u8), gpa: std.mem.Allocator, val: usize) !void {
            var v = val;
            while (true) {
                var byte: u8 = @intCast(v & 0x7f);
                v >>= 7;
                if (v != 0) byte |= 0x80;
                try out.append(gpa, byte);
                if (v == 0) break;
            }
        }
        fn appendSec(out: *std.ArrayList(u8), gpa: std.mem.Allocator, id: u8, payload: []const u8) !void {
            try out.append(gpa, id);
            try appendUleb(out, gpa, payload.len);
            try out.appendSlice(gpa, payload);
        }
        fn hasCset(code: []const u8) bool {
            var off: usize = 0;
            while (off + 4 <= code.len) : (off += 4) {
                const w = std.mem.readInt(u32, code[off..][0..4], .little);
                // CSET Wd, cond == CSINC Wd, WZR, WZR, inv(cond): 0x1a9f_07e0 | (cond<<12) | rd
                if ((w & 0x7fff_0fe0) == 0x1a9f_07e0) return true;
            }
            return false;
        }
        fn hasBsl(code: []const u8) bool {
            var off: usize = 0;
            while (off + 4 <= code.len) : (off += 4) {
                const w = std.mem.readInt(u32, code[off..][0..4], .little);
                if ((w & 0xffe0_fc00) == 0x6e60_1c00) return true; // BSL Vd.16B, Vn.16B, Vm.16B
            }
            return false;
        }
    };

    var wasm: std.ArrayList(u8) = .empty;
    defer wasm.deinit(alloc);
    try wasm.appendSlice(alloc, &.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 });

    // Type 0: (i32, i32) -> i32; Type 1: (i64, i64) -> i64
    // Type 2: (f64, f64) -> f64; Type 3: (i32, i32, i32) -> i32 (v128 select)
    try H.appendSec(&wasm, alloc, 1, &.{
        4,
        0x60, 2, 0x7f, 0x7f, 1, 0x7f,
        0x60, 2, 0x7e, 0x7e, 1, 0x7e,
        0x60, 2, 0x7c, 0x7c, 1, 0x7c,
        0x60, 3, 0x7f, 0x7f, 0x7f, 1, 0x7f,
    });
    try H.appendSec(&wasm, alloc, 3, &.{ 4, 0, 1, 2, 3 });

    // Func 0: i32 clamp/min + eqz select with local.set fusion
    const b0 = [_]u8{
        1, 1, 0x7f, // local 2: i32
        0x20, 0, 0x20, 1, 0x20, 0, 0x20, 1, 0x48, 0x1b, 0x21, 2, // l2 = select(a, b, a <s b)
        0x20, 2, 0x20, 0, 0x20, 1, 0x45, 0x1b, // select(l2, a, i32.eqz(b))
        0x0b,
    };
    // Func 1: i64 fused cmp+select
    const b1 = [_]u8{
        0,
        0x20, 0, 0x20, 1, 0x20, 0, 0x20, 1, 0x55, 0x1b, // select(a, b, a >s b)
        0x0b,
    };
    // Func 2: f64 fused cmp+select (incl. NaN ordering & const operand!)
    const b2 = [_]u8{
        1, 1, 0x7c, // local 2: f64
        0x20, 0, 0x20, 1, 0x20, 0, 0x20, 1, 0x63, 0x1b, 0x21, 2, // l2 = select(a, b, a < b)
        0x20, 2, 0x44, 0, 0, 0, 0, 0, 0, 0xf0, 0x3f, 0x20, 0, 0x20, 1, 0x61, 0x1b, // select(l2, 1.0, a == b)
        0x0b,
    };
    // Func 3: v128 branchless select (fused cmp + standalone select + local.set)
    const b3 = [_]u8{
        1, 1, 0x7b, // local 3: v128
        0x20, 0, 0xfd, 17, // i32x4.splat(a)
        0x20, 1, 0xfd, 17, // i32x4.splat(b)
        0x20, 2, 0x41, 0, 0x48, // c <s 0
        0x1b, 0x21, 3, // select; local.set 3
        0x20, 3, 0x20, 1, 0xfd, 17, 0x20, 2, 0x1b, // standalone v128 select with cond=c
        0xfd, 27, 0, // i32x4.extract_lane 0
        0x0b,
    };

    var code_sec: std.ArrayList(u8) = .empty;
    defer code_sec.deinit(alloc);
    try code_sec.append(alloc, 4);
    for ([_][]const u8{ &b0, &b1, &b2, &b3 }) |body| {
        try H.appendUleb(&code_sec, alloc, body.len);
        try code_sec.appendSlice(alloc, body);
    }
    try H.appendSec(&wasm, alloc, 10, code_sec.items);

    var diag = types.Diagnostic{};
    const mod = try decode.decodeWithFeatures(alloc, wasm.items, .{ .fixed_width_simd = true }, &diag);
    defer decode.destroyModule(alloc, mod);
    try validate.validate(mod, &diag);

    // Codegen assertions: 0 CSET in fused cmp+select functions, BSL present in v128 select!
    for (0..4) |fi| {
        var cc = try compileAArch64Code(alloc, mod, false, @intCast(fi), false);
        defer cc.deinit();
        try std.testing.expect(!H.hasCset(cc.code));
        if (fi == 3) try std.testing.expect(H.hasBsl(cc.code));
    }

    const opt_inst = try exec.instantiate(alloc, mod, .{}, &diag);
    defer exec.destroyInstance(alloc, opt_inst);
    opt_inst.enable_native_baseline = true;
    opt_inst.enable_native_optimize = true;

    const ref_inst = try exec.instantiate(alloc, mod, .{}, &diag);
    defer exec.destroyInstance(alloc, ref_inst);
    ref_inst.enable_native_baseline = false;

    var oo = [_]u64{0};
    var ro = [_]u64{0};
    const i32_vals = [_]i32{ std.math.minInt(i32), -5, -1, 0, 1, 42, std.math.maxInt(i32) };
    for (i32_vals) |a| {
        for (i32_vals) |b| {
            const ua: u64 = @as(u32, @bitCast(a));
            const ub: u64 = @as(u32, @bitCast(b));
            try exec.invoke(ref_inst, 0, &.{ ua, ub }, &ro, &diag);
            try exec.invoke(opt_inst, 0, &.{ ua, ub }, &oo, &diag);
            try std.testing.expectEqual(@as(u32, @truncate(ro[0])), @as(u32, @truncate(oo[0])));

            const sa: u64 = @bitCast(@as(i64, a) * 1_000_000_007);
            const sb: u64 = @bitCast(@as(i64, b) * 1_000_000_007);
            try exec.invoke(ref_inst, 1, &.{ sa, sb }, &ro, &diag);
            try exec.invoke(opt_inst, 1, &.{ sa, sb }, &oo, &diag);
            try std.testing.expectEqual(ro[0], oo[0]);

            for ([_]i32{ -1, 0, 1 }) |c| {
                const uc: u64 = @as(u32, @bitCast(c));
                try exec.invoke(ref_inst, 3, &.{ ua, ub, uc }, &ro, &diag);
                try exec.invoke(opt_inst, 3, &.{ ua, ub, uc }, &oo, &diag);
                try std.testing.expectEqual(@as(u32, @truncate(ro[0])), @as(u32, @truncate(oo[0])));
            }
        }
    }

    const f64_vals = [_]f64{ -std.math.inf(f64), -1.5, -0.0, 0.0, 1.5, std.math.inf(f64), std.math.nan(f64) };
    for (f64_vals) |a| {
        for (f64_vals) |b| {
            const ba: u64 = @bitCast(a);
            const bb: u64 = @bitCast(b);
            try exec.invoke(ref_inst, 2, &.{ ba, bb }, &ro, &diag);
            try exec.invoke(opt_inst, 2, &.{ ba, bb }, &oo, &diag);
            try std.testing.expectEqual(ro[0], oo[0]);
        }
    }
    try std.testing.expectEqual(@as(u32, 4), opt_inst.nativeBaselineStats().optimized_functions);
}

test "wasm optimize aarch64: non-leaf v128 SIMD with call, call_indirect, return_call, memory.grow, and bulk memory (#489 / #488 / #1258)" {
    if (!baseline.supported) return;
    const decode = @import("decode.zig");
    const validate = @import("validate.zig");
    const exec = @import("exec.zig");
    const alloc = std.testing.allocator;

    const H = struct {
        fn appendUleb(out: *std.ArrayList(u8), a: std.mem.Allocator, v_in: usize) !void {
            var v = v_in;
            while (true) {
                var byte: u8 = @intCast(v & 0x7f);
                v >>= 7;
                if (v != 0) byte |= 0x80;
                try out.append(a, byte);
                if (v == 0) break;
            }
        }
        fn appendSec(out: *std.ArrayList(u8), a: std.mem.Allocator, id: u8, payload: []const u8) !void {
            try out.append(a, id);
            try appendUleb(out, a, payload.len);
            try out.appendSlice(a, payload);
        }
    };

    var wasm: std.ArrayList(u8) = .empty;
    defer wasm.deinit(alloc);
    try wasm.appendSlice(alloc, &.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 });

    // Types:
    //  0: (v128, v128) -> v128
    //  1: (i32) -> i32
    //  2: (i32, v128) -> v128
    //  3: (i32, i32) -> i32
    try H.appendSec(&wasm, alloc, 1, &.{
        4,
        0x60, 2, 0x7b, 0x7b, 1, 0x7b, // type 0: (v128, v128) -> v128
        0x60, 1, 0x7f, 1, 0x7f, // type 1: (i32) -> i32
        0x60, 2, 0x7f, 0x7b, 1, 0x7b, // type 2: (i32, v128) -> v128
        0x60, 2, 0x7f, 0x7f, 1, 0x7f, // type 3: (i32, i32) -> i32
    });

    // Functions:
    //  0: v128_add(v128, v128) -> v128 (type 0, leaf v128 helper)
    //  1: scalar_mul3(i32) -> i32 (type 1, scalar helper)
    //  2: v128_tail_acc(n: i32, acc: v128) -> v128 (type 2, self return_call with v128!)
    //  3: v128_caller(a: i32, b: i32) -> i32 (type 3: calls func 0, func 1, call_indirect[0], return_call func 2 via wrapper!)
    //  4: v128_tail_indirect_wrap(a: i32, b: i32) -> i32 (type 3: tests return_call_indirect + v128)
    //  5: v128_mem_grow_bulk(a: i32, b: i32) -> i32 (type 3: v128 + memory.grow + memory.fill + memory.copy!)
    try H.appendSec(&wasm, alloc, 3, &.{ 6, 0, 1, 2, 3, 3, 3 });

    // Table 0: funcref, min=2 (slot 0 = func 0, slot 1 = func 3)
    try H.appendSec(&wasm, alloc, 4, &.{ 1, 0x70, 0x00, 2 });
    // Memory 0: min=1, max=4
    try H.appendSec(&wasm, alloc, 5, &.{ 1, 0x01, 1, 4 });
    // Element section: table 0, offset 0 -> [func 0, func 3]
    try H.appendSec(&wasm, alloc, 9, &.{ 1, 0x00, 0x41, 0x00, 0x0b, 2, 0, 3 });

    // Func 0: (v128, v128) -> v128: i32x4.add(p0, p1)
    const b0 = [_]u8{
        0,
        0x20, 0, 0x20, 1, 0xfd, 0xae, 0x01, // i32x4.add
        0x0b,
    };
    // Func 1: (i32) -> i32: p0 * 3 + 7
    const b1 = [_]u8{
        0,
        0x20, 0, 0x41, 3, 0x6c, 0x41, 7, 0x6a,
        0x0b,
    };
    // Func 2: (n: i32, acc: v128) -> v128: if n <= 0 return acc else return_call self(n - 1, i32x4.add(acc, splat(n)))
    const b2 = [_]u8{
        0,
        0x20, 0, 0x45, // i32.eqz(n)
        0x04, 0x40,
        0x20, 1, 0x0f, // return acc
        0x0b,
        0x20, 0, 0x41, 1, 0x6b, // n - 1
        0x20, 1, 0x20, 0, 0xfd, 17, // acc, i32x4.splat(n)
        0xfd, 0xae, 0x01, // i32x4.add
        0x12, 2, // return_call 2 (self v128 tail call!)
        0x0b,
    };
    // Func 3: (a: i32, b: i32) -> i32
    // Exercises: live v128 local across scalar call + v128 call + local.tee of returned v128 + call_indirect(v128) + call(v128_tail_acc)!
    const b3 = [_]u8{
        1, 2, 0x7b, // local 2, 3: v128
        0x20, 0, 0xfd, 17, 0x21, 2, // l2 = i32x4.splat(a)
        0x20, 1, 0x10, 1, // s = call scalar_mul3(b)  (l2 MUST survive across scalar call!)
        0xfd, 17, // i32x4.splat(s)
        0x20, 2, // push l2
        0x10, 0, // call v128_add(splat(s), l2)
        0x22, 3, // local.tee 3 (tests spilled v128 -> .frame local.tee!)
        0x20, 2, // arg1 = l2
        0x41, 0, // table elem 0 = func 0
        0x11, 0, 0, // call_indirect type 0, table 0 -> v128
        0x20, 3, // push l3
        0xfd, 0xae, 0x01, // i32x4.add
        0x21, 3, // l3 = sum
        0x41, 10, // n = 10
        0x20, 3, // acc = l3
        0x10, 2, // call v128_tail_acc(10, l3)
        0xfd, 27, 0, // i32x4.extract_lane 0
        0x0b,
    };
    // Func 4: (a: i32, b: i32) -> i32: computes v128 lane then return_call_indirect func 3!
    const b4 = [_]u8{
        1, 1, 0x7b, // local 2: v128
        0x20, 0, 0xfd, 17, 0x21, 2, // l2 = splat(a)
        0x20, 2, 0xfd, 27, 1, // a' = lane 1
        0x20, 1, 0x41, 1, 0x6a, // b + 1
        0x41, 1, // table elem 1 = func 3
        0x13, 3, 0, // return_call_indirect type 3, table 0
        0x0b,
    };
    // Func 5: (a: i32, b: i32) -> i32: v128 + memory.fill + memory.copy + memory.grow + v128.load from new page!
    const b5 = [_]u8{
        1, 1, 0x7b, // local 2: v128
        0x20, 0, 0xfd, 17, 0x21, 2, // l2 = splat(a) (must survive grow/fill/copy!)
        // memory.fill(0, b & 0xff, 32)
        0x41, 0, 0x20, 1, 0x41, 32, 0xfc, 11, 0,
        // memory.copy(64, 0, 32)  (SLEB128(64) = 0xc0, 0x00)
        0x41, 0xc0, 0x00, 0x41, 0, 0x41, 32, 0xfc, 10, 0, 0,
        // old_pages = memory.grow(1) (refreshes mem0_base & mem0_len!)
        0x41, 1, 0x40, 0, 0x1a, // drop old_pages
        // store l2 into new page at byte offset 65536 (0x10000 = SLEB 0x80 0x80 0x04)
        0x41, 0x80, 0x80, 0x04, 0x20, 2, 0xfd, 11, 0, 0, // v128.store align=0 offset=0
        // load back from 65536 and add v128.load(64)
        0x41, 0x80, 0x80, 0x04, 0xfd, 0, 0, 0, // v128.load
        0x41, 0xc0, 0x00, 0xfd, 0, 0, 0, // v128.load(64)
        0xfd, 0xae, 0x01, // i32x4.add
        0xfd, 27, 0, // i32x4.extract_lane 0
        0x0b,
    };

    var code_sec: std.ArrayList(u8) = .empty;
    defer code_sec.deinit(alloc);
    try code_sec.append(alloc, 6);
    for ([_][]const u8{ &b0, &b1, &b2, &b3, &b4, &b5 }) |body| {
        try H.appendUleb(&code_sec, alloc, body.len);
        try code_sec.appendSlice(alloc, body);
    }
    try H.appendSec(&wasm, alloc, 10, code_sec.items);

    var diag = types.Diagnostic{};
    const mod = try decode.decodeWithFeatures(alloc, wasm.items, .{
        .fixed_width_simd = true,
        .tail_calls = true,
        .bulk_memory = true,
    }, &diag);
    defer decode.destroyModule(alloc, mod);
    try validate.validate(mod, &diag);

    const opt_inst = try exec.instantiate(alloc, mod, .{}, &diag);
    defer exec.destroyInstance(alloc, opt_inst);
    opt_inst.enable_native_baseline = true;
    opt_inst.enable_native_optimize = true;

    const ref_inst = try exec.instantiate(alloc, mod, .{}, &diag);
    defer exec.destroyInstance(alloc, ref_inst);
    ref_inst.enable_native_baseline = false;

    var oo = [_]u64{0};
    var ro = [_]u64{0};
    for ([_]i32{ -7, 0, 5, 42 }) |a| {
        for ([_]i32{ 1, 9 }) |b| {
            const ua: u64 = @as(u32, @bitCast(a));
            const ub: u64 = @as(u32, @bitCast(b));
            // Func 3: v128 direct calls + call_indirect + local.tee + v128 tail-call
            try exec.invoke(ref_inst, 3, &.{ ua, ub }, &ro, &diag);
            try exec.invoke(opt_inst, 3, &.{ ua, ub }, &oo, &diag);
            try std.testing.expectEqual(@as(u32, @truncate(ro[0])), @as(u32, @truncate(oo[0])));
            // Func 4: v128 + return_call_indirect
            try exec.invoke(ref_inst, 4, &.{ ua, ub }, &ro, &diag);
            try exec.invoke(opt_inst, 4, &.{ ua, ub }, &oo, &diag);
            try std.testing.expectEqual(@as(u32, @truncate(ro[0])), @as(u32, @truncate(oo[0])));
        }
    }
    // Func 5: v128 + memory.fill + memory.copy + memory.grow + new-page v128.store/load
    try exec.invoke(ref_inst, 5, &.{ 1234, 0x11 }, &ro, &diag);
    try exec.invoke(opt_inst, 5, &.{ 1234, 0x11 }, &oo, &diag);
    try std.testing.expectEqual(@as(u32, @truncate(ro[0])), @as(u32, @truncate(oo[0])));

    // ALL 6 functions (including non-leaf v128 callers, tail-callers, and grow/bulk SIMD!) MUST be optimized!
    try std.testing.expectEqual(@as(u32, 6), opt_inst.nativeBaselineStats().optimized_functions);
}
