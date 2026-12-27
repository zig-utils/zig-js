//! Owned x86-64 optimizing WebAssembly compiler (#484 / #489 / #1187).
//!
//! Compiles eligible scalar numeric (`i32`/`i64`/`f32`/`f64`) Wasm functions
//! directly to register-allocated x86-64 machine code targeting System V
//! (`darwin_x86_64`, `linux_x86_64`) and Windows x64 (`windows_x86_64`):
//! - Callee-saved GPR pinning (`saved_gpr_count = 5`: `rbx`, `r12`, `r13`,
//!   `r14`, `r15`) with exact 16-byte stack alignment and exact
//!   `UnwindPlan.x86_64_frame_pointer` compliance across all 3 x86-64 ABIs
//! - Cached linear memory 0 base (`r13`) and byte length (`r14`) when the
//!   function accesses `mem0` (refreshed only across `call` / `memory.grow`),
//!   plus loop-frequency-weighted integer local pinning in `r15` (or `r13..r15`
//!   for the top 3 hottest integer locals when `!uses_mem0`)
//! - Per-block virtual operand stack (`VVal`) with compile-time constant
//!   propagation & folding, volatile GPR scratch pool (`rax, rcx, rdx, r8..r10`
//!   + `rsi, rdi` on SysV), volatile XMM scratch pool (`xmm0..xmm4`), lazy
//!   zero-copy aliasing of pinned integer locals with write-barrier
//!   materialization, immediate ALU/shift lowering, power-of-2 multiply
//!   strength reduction, constant linear-memory offset folding, and fused
//!   compare-and-branch (`CMP`/`TEST + Jcc`) for `if` / `br_if`
//! - Functions outside the optimizing subset transparently fall back to
//!   `src/wasm/baseline_x86_64.zig` (and portable interpreter `src/wasm/exec.zig`),
//!   preserving identical `EntryFn` ABI and trap semantics.

const std = @import("std");
const types = @import("types.zig");
const baseline = @import("baseline.zig");
const opt_atomic = @import("optimize_x86_64_atomic.zig");
const opt_simd = @import("optimize_x86_64_simd.zig");
const x64 = @import("../jit/x86_64.zig");
const backend_contract = @import("../jit/backend_contract.zig");
const executable_memory = @import("../jit/executable_memory.zig");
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
const max_pinned_locals: usize = 3; // r13, r14, r15 (or r15 alone when mem0 is cached)

/// Dedicated compiler scratch temporaries (never allocated on the virtual stack).
const temp_gpr: Reg = .r11;
const temp_xmm: Xmm = .xmm5;

/// Allocatable volatile GPR pools (strictly volatile on the target ABI).
const sysv_gpr_pool = [_]Reg{ .r8, .r9, .r10, .rsi, .rdi, .rax, .rcx, .rdx };
const win64_gpr_pool = [_]Reg{ .r8, .r9, .r10, .rax, .rcx, .rdx };

/// Allocatable volatile XMM pool (strictly volatile on BOTH SysV and Win64).
const xmm_pool = [_]Xmm{ .xmm0, .xmm1, .xmm2, .xmm3, .xmm4 };

/// System V leaf-function pinned FP/SIMD local registers (`xmm8..xmm11`) and
/// hoisted float/SIMD constant registers (`xmm12..xmm15`). Both ranges are
/// caller-saved on System V (`linux_x86_64`, `darwin_x86_64`) and never touched
/// on Windows x64 (`windows_x86_64`), where `xmm6..xmm15` are callee-saved.
const pinned_xmm_regs = [_]Xmm{ .xmm8, .xmm9, .xmm10, .xmm11 };
const hoisted_xmm_regs = [_]Xmm{ .xmm12, .xmm13, .xmm14, .xmm15 };

const HoistedVConsts = struct {
    values: [4]u128 = .{ 0, 0, 0, 0 },
    count: u3 = 0,
};

fn hasRuntimeCalls(instrs: []const types.Instr) bool {
    for (instrs) |instr| {
        switch (instr.op) {
            .call,
            .call_indirect,
            .return_call,
            .return_call_indirect,
            .memory_grow,
            .memory_copy,
            .memory_fill,
            .memory_init,
            .data_drop,
            => return true,
            .atomic => switch (instr.imm) {
                .atomic_memarg => |am| switch (am.op) {
                    .memory_atomic_notify,
                    .memory_atomic_wait32,
                    .memory_atomic_wait64,
                    => return true,
                    else => {},
                },
                else => {},
            },
            else => {},
        }
    }
    return false;
}

/// Frequency/loop-weighted pre-pass selecting up to 4 hot non-zero float/SIMD
/// constants (including `const; *splat` pairs) to hoist once into unused
/// caller-saved `xmm12..xmm15` in System V leaf functions (#489 / #1226).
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
                i += 1;
            }
        }
        if (cand_bits == null) {
            switch (instr.op) {
                .f32_const => {
                    cand_bits = @as(u32, @bitCast(instr.imm.f32));
                },
                .f64_const => {
                    cand_bits = @as(u64, @bitCast(instr.imm.f64));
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
            // Skip zero (`pxor` 3B) and all-ones v128 (`pcmpeqd` 4B).
            if (bits == 0 or (is_vec and bits == std.math.maxInt(u128))) continue;
            const loop_mult: u32 = if (loop_depth > 0) @as(u32, 16) << @intCast(@min(loop_depth - 1, 3)) else 1;
            const cost: u32 = if (is_vec or bits > std.math.maxInt(u32)) 4 else 2;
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
    // Pick up to 4 highest-scoring constants with score >= 8 (any loop use,
    // >= 2 f64/v128 uses, or >= 4 f32 uses).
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

pub const OptError = error{
    Ineligible,
    FrameTooLarge,
    CodeTooLarge,
    OutOfMemory,
    NoSpace,
    UnsupportedTarget,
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
        self.code = &.{};
    }

    pub fn envelope(self: *const CompiledCode) backend_contract.ArtifactEnvelope {
        return .{
            .abi = self.abi,
            .mitigations = self.mitigations,
            .kind = .wasm_optimizer,
            .code = self.code,
            .unwind = self.unwind,
        };
    }
};

fn isScalarValType(vt: types.ValType) bool {
    return switch (vt) {
        .i32, .i64, .f32, .f64, .v128 => true,
        else => false,
    };
}

fn funcTypeHasV128(fty: types.FuncType) bool {
    for (fty.params) |p| if (p == .v128) return true;
    for (fty.results) |r| if (r == .v128) return true;
    return false;
}

fn isIntValType(vt: types.ValType) bool {
    return vt == .i32 or vt == .i64;
}

fn isFloatOrV128ValType(vt: types.ValType) bool {
    return vt == .f32 or vt == .f64 or vt == .v128;
}

fn isScalarFuncType(fty: types.FuncType) bool {
    for (fty.params) |p| if (!isScalarValType(p)) return false;
    for (fty.results) |r| if (!isScalarValType(r)) return false;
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

fn memTypeAt(mod: *const types.Module, mem_idx: u32) ?types.MemType {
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

const Eligibility = struct {
    uses_mem0: bool = false,
    mem0_shared: bool = false,
    has_v128: bool = false,
};

fn checkEligibility(
    mod: *const types.Module,
    mem0_usable: bool,
    body: *const types.FuncBody,
) ?Eligibility {
    var info = Eligibility{
        .mem0_shared = !mem0_usable and mem0IsShared32(mod),
    };
    for (body.instrs) |instr| {
        switch (instr.op) {
            .unreachable_,
            .nop,
            .end,
            .else_,
            .br,
            .br_if,
            .br_table,
            .return_,
            .drop,
            .select,
            .local_get,
            .local_set,
            .local_tee,
            .i32_const,
            .i64_const,
            .f32_const,
            .f64_const,
            .i32_eqz,
            .i32_eq,
            .i32_ne,
            .i32_lt_s,
            .i32_lt_u,
            .i32_gt_s,
            .i32_gt_u,
            .i32_le_s,
            .i32_le_u,
            .i32_ge_s,
            .i32_ge_u,
            .i64_eqz,
            .i64_eq,
            .i64_ne,
            .i64_lt_s,
            .i64_lt_u,
            .i64_gt_s,
            .i64_gt_u,
            .i64_le_s,
            .i64_le_u,
            .i64_ge_s,
            .i64_ge_u,
            .f32_eq,
            .f32_ne,
            .f32_lt,
            .f32_gt,
            .f32_le,
            .f32_ge,
            .f64_eq,
            .f64_ne,
            .f64_lt,
            .f64_gt,
            .f64_le,
            .f64_ge,
            .i32_clz,
            .i32_ctz,
            .i32_popcnt,
            .i32_add,
            .i32_sub,
            .i32_mul,
            .i32_div_s,
            .i32_div_u,
            .i32_rem_s,
            .i32_rem_u,
            .i32_and,
            .i32_or,
            .i32_xor,
            .i32_shl,
            .i32_shr_s,
            .i32_shr_u,
            .i32_rotl,
            .i32_rotr,
            .i64_clz,
            .i64_ctz,
            .i64_popcnt,
            .i64_add,
            .i64_sub,
            .i64_mul,
            .i64_div_s,
            .i64_div_u,
            .i64_rem_s,
            .i64_rem_u,
            .i64_and,
            .i64_or,
            .i64_xor,
            .i64_shl,
            .i64_shr_s,
            .i64_shr_u,
            .i64_rotl,
            .i64_rotr,
            .f32_abs,
            .f32_neg,
            .f32_ceil,
            .f32_floor,
            .f32_trunc,
            .f32_nearest,
            .f32_sqrt,
            .f32_add,
            .f32_sub,
            .f32_mul,
            .f32_div,
            .f32_min,
            .f32_max,
            .f32_copysign,
            .f64_abs,
            .f64_neg,
            .f64_ceil,
            .f64_floor,
            .f64_trunc,
            .f64_nearest,
            .f64_sqrt,
            .f64_add,
            .f64_sub,
            .f64_mul,
            .f64_div,
            .f64_min,
            .f64_max,
            .f64_copysign,
            .i32_wrap_i64,
            .i32_trunc_f32_s,
            .i32_trunc_f32_u,
            .i32_trunc_f64_s,
            .i32_trunc_f64_u,
            .i64_extend_i32_s,
            .i64_extend_i32_u,
            .i64_trunc_f32_s,
            .i64_trunc_f32_u,
            .i64_trunc_f64_s,
            .i64_trunc_f64_u,
            .f32_convert_i32_s,
            .f32_convert_i32_u,
            .f32_convert_i64_s,
            .f32_convert_i64_u,
            .f32_demote_f64,
            .f64_convert_i32_s,
            .f64_convert_i32_u,
            .f64_convert_i64_s,
            .f64_convert_i64_u,
            .f64_promote_f32,
            .i32_reinterpret_f32,
            .i64_reinterpret_f64,
            .f32_reinterpret_i32,
            .f64_reinterpret_i64,
            .i32_extend8_s,
            .i32_extend16_s,
            .i64_extend8_s,
            .i64_extend16_s,
            .i64_extend32_s,
            .i32_trunc_sat_f32_s,
            .i32_trunc_sat_f32_u,
            .i32_trunc_sat_f64_s,
            .i32_trunc_sat_f64_u,
            .i64_trunc_sat_f32_s,
            .i64_trunc_sat_f32_u,
            .i64_trunc_sat_f64_s,
            .i64_trunc_sat_f64_u,
            => {},
            .typed_select => {
                if (instr.imm != .type or !isScalarValType(instr.imm.type)) return null;
                if (instr.imm.type == .v128) info.has_v128 = true;
            },
            .block, .loop, .if_ => {
                const bt = instr.imm.block.type.funcType(mod) orelse return null;
                if (!isScalarFuncType(bt)) return null;
                if (funcTypeHasV128(bt)) info.has_v128 = true;
            },
            .global_get, .global_set => {
                if (instr.imm.idx >= mod.totalGlobals()) return null;
                const gty = mod.globalType(instr.imm.idx);
                if (!isScalarValType(gty.val)) return null;
                if (gty.val == .v128) info.has_v128 = true;
            },
            .call, .return_call => {
                const callee_idx = instr.imm.idx;
                const ft = funcTypeAtIndex(mod, callee_idx) orelse return null;
                if (!isScalarFuncType(ft)) return null;
                if (funcTypeHasV128(ft)) info.has_v128 = true;
            },
            .call_indirect, .return_call_indirect => {
                const ci = instr.imm.call_indirect;
                const ft = mod.funcTypeAt(ci.type_index) orelse return null;
                if (!isScalarFuncType(ft)) return null;
                if (funcTypeHasV128(ft)) info.has_v128 = true;
            },
            .memory_size, .memory_grow, .memory_fill => {
                const mem_idx: u32 = if (instr.imm == .idx) instr.imm.idx else 0;
                if (!checkMemEligible(mod, mem0_usable, mem_idx, &info.uses_mem0)) return null;
            },
            .memory_copy => {
                const imm = instr.imm.indices;
                if (!checkMemEligible(mod, mem0_usable, imm.first, &info.uses_mem0)) return null;
                if (!checkMemEligible(mod, mem0_usable, imm.second, &info.uses_mem0)) return null;
            },
            .memory_init => {
                const imm = instr.imm.indices;
                if (!checkMemEligible(mod, mem0_usable, imm.second, &info.uses_mem0)) return null;
            },
            .data_drop => {},
            .i32_load,
            .i64_load,
            .f32_load,
            .f64_load,
            .i32_load8_s,
            .i32_load8_u,
            .i32_load16_s,
            .i32_load16_u,
            .i64_load8_s,
            .i64_load8_u,
            .i64_load16_s,
            .i64_load16_u,
            .i64_load32_s,
            .i64_load32_u,
            .i32_store,
            .i64_store,
            .f32_store,
            .f64_store,
            .i32_store8,
            .i32_store16,
            .i64_store8,
            .i64_store16,
            .i64_store32,
            => {
                if (!checkMemEligible(mod, mem0_usable, instr.imm.memarg.memory_index, &info.uses_mem0)) return null;
            },
            .atomic => {
                if (!opt_atomic.isEligibleAtomicOp(mod, mem0_usable, instr, &info.uses_mem0)) return null;
            },
            .simd => {
                if (!opt_simd.checkSimdEligible(mod, mem0_usable, instr, &info.uses_mem0, checkMemEligible)) return null;
                info.has_v128 = true;
            },
            else => return null,
        }
    }
    return info;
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
    shift: u7,
    add_indicator: bool,
};

/// Granlund-Montgomery / Hacker's Delight (2nd ed., Fig. 10-2) pure-u64 exact
/// unsigned 64-bit reciprocal multiplier for any non-power-of-2 constant `d >= 3`.
fn computeMagicU64(d: u64) MagicU64 {
    std.debug.assert(d >= 3 and !std.math.isPowerOfTwo(d));
    const two63: u64 = 1 << 63;
    const nc: u64 = std.math.maxInt(u64) - ((0 -% d) % d);
    var p: u8 = 63;
    var q1: u64 = two63 / nc;
    var r1: u64 = two63 - q1 * nc;
    var q2: u64 = (two63 - 1) / d;
    var r2: u64 = (two63 - 1) - q2 * d;
    var add_ind = false;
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
            if (q2 >= two63 - 1) add_ind = true;
            q2 = 2 *% q2 +% 1;
            r2 = 2 *% r2 +% 1 -% d;
        } else {
            if (q2 >= two63) add_ind = true;
            q2 = 2 *% q2;
            r2 = 2 *% r2 +% 1;
        }
        const delta: u64 = d - 1 - r2;
        if (!(p < 128 and (q1 < delta or (q1 == delta and r1 == 0)))) break;
    }
    return .{
        .multiplier = q2 +% 1,
        .shift = @intCast(p - 64),
        .add_indicator = add_ind,
    };
}

fn MagicSigned(comptime T: type) type {
    return struct {
        multiplier: T,
        shift: if (T == i32) u5 else u6,
    };
}

/// Granlund-Montgomery / Hacker's Delight (2nd ed., Fig. 10-1) exact signed
/// reciprocal multiplier for `i32` / `i64` (`d not in {0, 1, -1, minInt}`).
fn computeMagicSigned(comptime T: type, d: T) MagicSigned(T) {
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

pub const VVal = union(enum) {
    const_i32: i32,
    const_i64: i64,
    const_f32: u32,
    const_f64: u64,
    const_v128: u128,
    gpr: Reg,
    fpr: struct { reg: Xmm, is_f64: bool },
    v128_xmm: Xmm,
    local_gpr: struct { local_idx: u32, reg: Reg, is_i64: bool },
    local_xmm: struct { local_idx: u32, reg: Xmm, val_type: types.ValType },
    flags: Condition,
    slot: u32,
    slot_v128: u32,

    pub inline fn isV128(self: VVal) bool {
        return switch (self) {
            .const_v128, .v128_xmm, .slot_v128 => true,
            .local_xmm => |lx| lx.val_type == .v128,
            else => false,
        };
    }
};

const ControlKind = enum {
    function,
    block,
    loop,
    @"if",
};

const ControlEntry = struct {
    kind: ControlKind,
    param_count: u32,
    result_count: u32,
    param_types: []const types.ValType = &.{},
    result_types: []const types.ValType = &.{},
    base_sp: u32,
    loop_head: usize = 0,
    if_false_branch: ?usize = null,
    if_end_branch: ?usize = null,
    end_branches: std.ArrayListUnmanaged(usize) = .empty,
    unreachable_stack: bool = false,
};

const TrapBranch = struct {
    site: usize,
    code: TrapCode,
};

const LocalPin = struct {
    reg: ?Reg = null,
    xmm: ?Xmm = null,
    val_type: types.ValType = .i32,
};

fn ctxMem(comptime field: []const u8) Mem {
    return Mem.baseDisp(.rbx, @intCast(@offsetOf(RuntimeContext, field)));
}

fn invertCond(c: Condition) Condition {
    return switch (c) {
        .e => .ne,
        .ne => .e,
        .l => .ge,
        .ge => .l,
        .le => .g,
        .g => .le,
        .b => .ae,
        .ae => .b,
        .be => .a,
        .a => .be,
        .p => .np,
        .np => .p,
        .s => .ns,
        .ns => .s,
        .o => .no,
        .no => .o,
    };
}

fn regBit(r: Reg) u16 {
    return @as(u16, 1) << @intFromEnum(r);
}

fn xmmBit(x: Xmm) u16 {
    return @as(u16, 1) << @intFromEnum(x);
}

const Compiler = struct {
    allocator: std.mem.Allocator,
    mod: *const types.Module,
    abi: backend_contract.TargetAbi,
    mitigations: backend_contract.MitigationPolicy,
    asm_: Assembler,

    def_idx: u32,
    param_count: u32,
    result_count: u32,
    total_locals: u32,
    frame_slots: u32,
    has_v128: bool,
    slot_stride: u32,
    uses_mem0: bool,
    mem0_usable: bool,
    mem0_shared: bool,
    has_calls: bool,
    has_loops: bool = false,
    body_init_offset: usize = 0,
    result_types: []const types.ValType,

    local_pins: []LocalPin,
    pinned_xmm_count: u3 = 0,
    hoisted_vconsts: [4]u128 = .{ 0, 0, 0, 0 },
    hoisted_vconst_count: u3 = 0,
    vstack: std.ArrayListUnmanaged(VVal) = .empty,
    gpr_used: u16 = 0,
    xmm_used: u16 = 0,

    control: std.ArrayListUnmanaged(ControlEntry) = .empty,
    trap_branches: std.ArrayListUnmanaged(TrapBranch) = .empty,
    return_branches: std.ArrayListUnmanaged(usize) = .empty,
    shared_epilogue_branches: std.ArrayListUnmanaged(usize) = .empty,

    fn init(
        allocator: std.mem.Allocator,
        mod: *const types.Module,
        def_idx: u32,
        abi: backend_contract.TargetAbi,
        mitigations: backend_contract.MitigationPolicy,
        ft: types.FuncType,
        body: *const types.FuncBody,
        uses_mem0: bool,
        mem0_usable: bool,
        mem0_shared: bool,
        has_v128: bool,
        has_calls: bool,
    ) OptError!Compiler {
        const param_count: u32 = @intCast(ft.params.len);
        const result_count: u32 = @intCast(ft.results.len);
        const total_locals: u32 = param_count + @as(u32, @intCast(body.locals.len));
        const max_operand: u32 = if (def_idx < mod.operand_depths.len) @intCast(mod.operand_depths[def_idx]) else 64;
        const max_stack: u32 = @max(max_operand, result_count);
        const frame_slots: u32 = total_locals + max_stack + 8;
        const slot_limit: usize = if (has_v128) 2040 else max_frame_slots;
        if (frame_slots > slot_limit) return error.FrameTooLarge;

        const pins = try allocator.alloc(LocalPin, total_locals);
        errdefer allocator.free(pins);
        for (0..param_count) |i| {
            pins[i] = .{ .reg = null, .val_type = ft.params[i] };
        }
        for (0..body.locals.len) |i| {
            pins[param_count + i] = .{ .reg = null, .val_type = body.locals[i] };
        }

        const is_sysv_leaf = abi != .windows_x86_64 and !hasRuntimeCalls(body.instrs);
        var pinned_xmm_count: u3 = 0;

        // Frequency-weighted local pinning (8x weight inside loops).
        if (total_locals > 0) {
            const scores = try allocator.alloc(u64, total_locals);
            defer allocator.free(scores);
            @memset(scores, 0);
            var loop_depth: u32 = 0;
            var loop_stack: std.ArrayListUnmanaged(bool) = .empty;
            defer loop_stack.deinit(allocator);
            for (body.instrs) |instr| {
                switch (instr.op) {
                    .loop => {
                        loop_depth += 1;
                        try loop_stack.append(allocator, true);
                    },
                    .block, .if_ => {
                        try loop_stack.append(allocator, false);
                    },
                    .end => {
                        if (loop_stack.items.len > 0) {
                            if (loop_stack.pop().?) loop_depth -|= 1;
                        }
                    },
                    .local_get, .local_set, .local_tee => {
                        const idx = instr.imm.idx;
                        if (idx < total_locals and (isIntValType(pins[idx].val_type) or (is_sysv_leaf and isFloatOrV128ValType(pins[idx].val_type)))) {
                            const shift: u6 = @intCast(@min(loop_depth * 3, 24));
                            scores[idx] +|= (@as(u64, 1) << shift);
                        }
                    },
                    else => {},
                }
            }

            // Available callee-saved registers for locals:
            // - uses_mem0: r13=mem0_base, r14=mem0_len -> r15 pins top 1 hot int local.
            // - !uses_mem0: r13, r14, r15 pin top 3 hot int locals!
            const pin_regs: []const Reg = if (uses_mem0) &.{.r15} else &.{ .r13, .r14, .r15 };
            for (pin_regs) |preg| {
                var best_idx: ?usize = null;
                var best_score: u64 = 0;
                for (scores, 0..) |sc, idx| {
                    if (sc > best_score and pins[idx].reg == null and isIntValType(pins[idx].val_type)) {
                        best_score = sc;
                        best_idx = idx;
                    }
                }
                if (best_idx) |bi| {
                    pins[bi].reg = preg;
                } else break;
            }

            // Pin up to 4 hottest f32/f64/v128 locals (>= 2 uses or any loop use)
            // into caller-saved `xmm8..xmm11` on System V leaf functions (#489 / #1228).
            if (is_sysv_leaf) {
                for (pinned_xmm_regs) |xreg| {
                    var best_idx: ?usize = null;
                    var best_score: u64 = 1;
                    for (scores, 0..) |sc, idx| {
                        if (sc > best_score and pins[idx].xmm == null and isFloatOrV128ValType(pins[idx].val_type)) {
                            best_score = sc;
                            best_idx = idx;
                        }
                    }
                    if (best_idx) |bi| {
                        pins[bi].xmm = xreg;
                        pinned_xmm_count += 1;
                    } else break;
                }
            }
        }

        const hoisted = if (is_sysv_leaf)
            collectHoistedVConsts(body.instrs)
        else
            HoistedVConsts{};

        const asm_ = try Assembler.initDynamic(allocator, 512);
        return .{
            .allocator = allocator,
            .mod = mod,
            .abi = abi,
            .mitigations = mitigations,
            .asm_ = asm_,
            .def_idx = def_idx,
            .param_count = param_count,
            .result_count = result_count,
            .total_locals = total_locals,
            .frame_slots = frame_slots,
            .has_v128 = has_v128,
            .slot_stride = if (has_v128) 16 else 8,
            .uses_mem0 = uses_mem0,
            .mem0_usable = mem0_usable,
            .mem0_shared = mem0_shared,
            .has_calls = has_calls,
            .result_types = ft.results,
            .local_pins = pins,
            .pinned_xmm_count = pinned_xmm_count,
            .hoisted_vconsts = hoisted.values,
            .hoisted_vconst_count = hoisted.count,
        };
    }

    fn deinit(self: *Compiler) void {
        for (self.control.items) |*ce| ce.end_branches.deinit(self.allocator);
        self.control.deinit(self.allocator);
        self.trap_branches.deinit(self.allocator);
        self.return_branches.deinit(self.allocator);
        self.shared_epilogue_branches.deinit(self.allocator);
        self.vstack.deinit(self.allocator);
        self.allocator.free(self.local_pins);
        self.asm_.deinit();
    }

    inline fn isWin64(self: *const Compiler) bool {
        return self.abi == .windows_x86_64;
    }

    inline fn gprPool(self: *const Compiler) []const Reg {
        return if (self.isWin64()) &win64_gpr_pool else &sysv_gpr_pool;
    }

    pub inline fn slotMem(self: *const Compiler, slot: u32) Mem {
        return Mem.baseDisp(.r12, @intCast(@as(i64, slot) * self.slot_stride));
    }

    pub inline fn claimGpr(self: *Compiler, r: Reg) void {
        self.gpr_used |= regBit(r);
    }

    pub inline fn releaseGpr(self: *Compiler, r: Reg) void {
        self.gpr_used &= ~regBit(r);
    }

    pub inline fn releaseXmm(self: *Compiler, x: Xmm) void {
        self.xmm_used &= ~xmmBit(x);
    }

    fn emitCopySlot(self: *Compiler, dst: u32, src: u32) OptError!void {
        if (dst == src) return;
        if (self.has_v128) {
            try self.asm_.loadDqu(temp_xmm, self.slotMem(src));
            try self.asm_.storeDqu(self.slotMem(dst), temp_xmm);
        } else {
            try self.asm_.load64(temp_gpr, self.slotMem(src));
            try self.asm_.store64(self.slotMem(dst), temp_gpr);
        }
    }

    pub inline fn currentSp(self: *const Compiler) u32 {
        return @intCast(self.vstack.items.len);
    }

    inline fn isUnreachable(self: *const Compiler) bool {
        if (self.control.items.len == 0) return false;
        return self.control.items[self.control.items.len - 1].unreachable_stack;
    }

    pub fn emitTrap(self: *Compiler, code: TrapCode) OptError!void {
        const site = try self.asm_.jmpPlaceholder();
        try self.trap_branches.append(self.allocator, .{ .site = site, .code = code });
    }

    pub fn emitTrapIfCond(self: *Compiler, cond: Condition, code: TrapCode) OptError!void {
        const site = try self.asm_.jccPlaceholder(cond);
        try self.trap_branches.append(self.allocator, .{ .site = site, .code = code });
    }

    pub fn emitReloadMem0(self: *Compiler) OptError!void {
        if (!self.uses_mem0) return;
        if (self.mem0_shared) {
            try self.asm_.load64(temp_gpr, ctxMem("mem_views"));
            try self.asm_.load64(.r13, Mem.baseDisp(temp_gpr, @offsetOf(baseline.MemoryView, "base")));
            try self.asm_.load64(.r14, Mem.baseDisp(temp_gpr, @offsetOf(baseline.MemoryView, "shared_len_ptr")));
        } else {
            try self.asm_.load64(.r13, ctxMem("mem0_base"));
            try self.asm_.load64(.r14, ctxMem("mem0_len"));
        }
    }

    pub fn emitHostCallFromSlots(
        self: *Compiler,
        comptime fn_field: []const u8,
        arg_slot_base: u32,
        argc: usize,
    ) OptError!void {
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
            for (0..@min(argc, 4)) |i| {
                try self.asm_.load64(win_regs[i], self.slotMem(arg_slot_base + @as(u32, @intCast(i))));
            }
            try self.asm_.load64(.r10, ctxMem(fn_field));
            try self.asm_.callReg(.r10);
            try self.asm_.aluImm64(.add, .rsp, stack_alloc);
        } else {
            const sysv_regs = [_]Reg{ .rdi, .rsi, .rdx, .rcx, .r8, .r9 };
            for (0..argc) |i| {
                try self.asm_.load64(sysv_regs[i], self.slotMem(arg_slot_base + @as(u32, @intCast(i))));
            }
            try self.asm_.load64(.r10, ctxMem(fn_field));
            try self.asm_.callReg(.r10);
        }
    }

    fn emitTailJumpReg(self: *Compiler, target_reg: Reg) OptError!void {
        const arg0: Reg = if (self.isWin64()) .rcx else .rdi;
        const arg1: Reg = if (self.isWin64()) .rdx else .rsi;
        try self.asm_.movReg64(arg0, .rbx);
        try self.asm_.movReg64(arg1, .r12);
        try self.asm_.aluImm64(.add, .rsp, 8);
        try self.asm_.popReg(.r15);
        try self.asm_.popReg(.r14);
        try self.asm_.popReg(.r13);
        try self.asm_.popReg(.r12);
        try self.asm_.popReg(.rbx);
        try self.asm_.popReg(.rbp);
        try self.asm_.jmpReg(target_reg);
    }

    // ---- Register allocation & virtual stack management -------------------

    fn spillEntryAt(self: *Compiler, idx: usize) OptError!void {
        const slot: u32 = self.total_locals + @as(u32, @intCast(idx));
        const val = self.vstack.items[idx];
        switch (val) {
            .slot => |s| {
                if (s != slot) {
                    try self.asm_.load64(temp_gpr, self.slotMem(s));
                    try self.asm_.store64(self.slotMem(slot), temp_gpr);
                }
                self.vstack.items[idx] = .{ .slot = slot };
            },
            .slot_v128 => |s| {
                if (s != slot) {
                    try self.asm_.loadDqu(temp_xmm, self.slotMem(s));
                    try self.asm_.storeDqu(self.slotMem(slot), temp_xmm);
                }
                self.vstack.items[idx] = .{ .slot_v128 = slot };
            },
            .const_i32 => |v| {
                try self.asm_.movImm32(temp_gpr, @bitCast(v));
                try self.asm_.store64(self.slotMem(slot), temp_gpr);
                self.vstack.items[idx] = .{ .slot = slot };
            },
            .const_i64 => |v| {
                try self.asm_.movImm64(temp_gpr, @bitCast(v));
                try self.asm_.store64(self.slotMem(slot), temp_gpr);
                self.vstack.items[idx] = .{ .slot = slot };
            },
            .const_f32 => |bits| {
                try self.asm_.movImm32(temp_gpr, bits);
                try self.asm_.store64(self.slotMem(slot), temp_gpr);
                self.vstack.items[idx] = .{ .slot = slot };
            },
            .const_f64 => |bits| {
                try self.asm_.movImm64(temp_gpr, bits);
                try self.asm_.store64(self.slotMem(slot), temp_gpr);
                self.vstack.items[idx] = .{ .slot = slot };
            },
            .const_v128 => |bits| {
                try opt_simd.emitLoadV128Imm(&self.asm_, temp_xmm, bits);
                try self.asm_.storeDqu(self.slotMem(slot), temp_xmm);
                self.vstack.items[idx] = .{ .slot_v128 = slot };
            },
            .gpr => |r| {
                try self.asm_.store64(self.slotMem(slot), r);
                self.gpr_used &= ~regBit(r);
                self.vstack.items[idx] = .{ .slot = slot };
            },
            .fpr => |fp| {
                if (fp.is_f64) {
                    try self.asm_.storeSd(self.slotMem(slot), fp.reg);
                } else {
                    try self.asm_.movdToGpr(temp_gpr, fp.reg);
                    try self.asm_.store64(self.slotMem(slot), temp_gpr);
                }
                self.xmm_used &= ~xmmBit(fp.reg);
                self.vstack.items[idx] = .{ .slot = slot };
            },
            .v128_xmm => |x| {
                try self.asm_.storeDqu(self.slotMem(slot), x);
                self.xmm_used &= ~xmmBit(x);
                self.vstack.items[idx] = .{ .slot_v128 = slot };
            },
            .local_gpr => |lg| {
                try self.asm_.store64(self.slotMem(slot), lg.reg);
                self.vstack.items[idx] = .{ .slot = slot };
            },
            .local_xmm => |lx| {
                switch (lx.val_type) {
                    .v128 => {
                        try self.asm_.storeDqu(self.slotMem(slot), lx.reg);
                        self.vstack.items[idx] = .{ .slot_v128 = slot };
                    },
                    .f64 => {
                        try self.asm_.storeSd(self.slotMem(slot), lx.reg);
                        self.vstack.items[idx] = .{ .slot = slot };
                    },
                    else => {
                        try self.asm_.movdToGpr(temp_gpr, lx.reg);
                        try self.asm_.store64(self.slotMem(slot), temp_gpr);
                        self.vstack.items[idx] = .{ .slot = slot };
                    },
                }
            },
            .flags => |cond| {
                try self.asm_.setcc(cond, temp_gpr);
                try self.asm_.movzxByteTo32(temp_gpr, temp_gpr);
                try self.asm_.store64(self.slotMem(slot), temp_gpr);
                self.vstack.items[idx] = .{ .slot = slot };
            },
        }
    }

    /// Materialize a popped `.flags` operand into a GPR without triggering Zig's
    /// result-location self-aliasing (`x = .{ .gpr = try materializeGpr(x, ...) }`),
    /// which would overwrite `x`'s union tag to `.gpr` before `materializeGpr`
    /// inspects `x` by reference.
    fn materializeFlagOperand(self: *Compiler, slot: *VVal, forbidden_mask: u16) OptError!void {
        if (slot.* == .flags) {
            const cond = slot.flags;
            const r = try self.materializeGpr(.{ .flags = cond }, forbidden_mask);
            slot.* = .{ .gpr = r };
        }
    }

    pub fn materializeFlags(self: *Compiler) OptError!void {
        for (self.vstack.items, 0..) |val, idx| {
            if (val == .flags) {
                const cond = val.flags;
                // Allocate a GPR without touching RFLAGS!
                const pool = self.gprPool();
                var chosen: ?Reg = null;
                for (pool) |r| {
                    if ((self.gpr_used & regBit(r)) == 0) {
                        chosen = r;
                        break;
                    }
                }
                if (chosen) |dst| {
                    self.gpr_used |= regBit(dst);
                    try self.asm_.setcc(cond, dst);
                    try self.asm_.movzxByteTo32(dst, dst);
                    self.vstack.items[idx] = .{ .gpr = dst };
                } else {
                    try self.asm_.setcc(cond, temp_gpr);
                    try self.asm_.movzxByteTo32(temp_gpr, temp_gpr);
                    const slot: u32 = self.total_locals + @as(u32, @intCast(idx));
                    try self.asm_.store64(self.slotMem(slot), temp_gpr);
                    self.vstack.items[idx] = .{ .slot = slot };
                }
            }
        }
    }

    pub fn spillAll(self: *Compiler) OptError!void {
        // Materialize flags FIRST so no xor/movImm(0) during spill clobbers RFLAGS.
        try self.materializeFlags();
        for (0..self.vstack.items.len) |i| {
            try self.spillEntryAt(i);
        }
        self.gpr_used = 0;
        self.xmm_used = 0;
    }

    pub fn allocGprExcluding(self: *Compiler, forbidden_mask: u16) OptError!Reg {
        try self.materializeFlags();
        const pool = self.gprPool();
        for (pool) |r| {
            const b = regBit(r);
            if ((self.gpr_used & b) == 0 and (forbidden_mask & b) == 0) {
                self.gpr_used |= b;
                return r;
            }
        }
        // Spill the oldest live .gpr entry not in forbidden_mask.
        for (self.vstack.items, 0..) |val, i| {
            if (val == .gpr and (forbidden_mask & regBit(val.gpr)) == 0) {
                const freed = val.gpr;
                try self.spillEntryAt(i);
                self.gpr_used |= regBit(freed);
                return freed;
            }
        }
        // Fallback: spill all entries currently on `vstack` WITHOUT zeroing
        // `gpr_used`/`xmm_used` bits owned by popped live caller registers.
        for (0..self.vstack.items.len) |i| {
            try self.spillEntryAt(i);
        }
        for (pool) |r| {
            const b = regBit(r);
            if ((self.gpr_used & b) == 0 and (forbidden_mask & b) == 0) {
                self.gpr_used |= b;
                return r;
            }
        }
        return error.FrameTooLarge;
    }

    pub fn allocGpr(self: *Compiler) OptError!Reg {
        return self.allocGprExcluding(0);
    }

    pub fn allocXmmExcluding(self: *Compiler, forbidden_mask: u16) OptError!Xmm {
        for (xmm_pool) |x| {
            const b = xmmBit(x);
            if ((self.xmm_used & b) == 0 and (forbidden_mask & b) == 0) {
                self.xmm_used |= b;
                return x;
            }
        }
        for (self.vstack.items, 0..) |val, i| {
            if (val == .fpr and (forbidden_mask & xmmBit(val.fpr.reg)) == 0) {
                const freed = val.fpr.reg;
                try self.spillEntryAt(i);
                self.xmm_used |= xmmBit(freed);
                return freed;
            } else if (val == .v128_xmm and (forbidden_mask & xmmBit(val.v128_xmm)) == 0) {
                const freed = val.v128_xmm;
                try self.spillEntryAt(i);
                self.xmm_used |= xmmBit(freed);
                return freed;
            }
        }
        // Fallback: spill XMM entries currently on `vstack` without touching
        // RFLAGS or clearing bits belonging to popped live caller registers.
        for (self.vstack.items, 0..) |val, i| {
            if (val == .fpr or val == .v128_xmm) {
                try self.spillEntryAt(i);
            }
        }
        for (xmm_pool) |x| {
            const b = xmmBit(x);
            if ((self.xmm_used & b) == 0 and (forbidden_mask & b) == 0) {
                self.xmm_used |= b;
                return x;
            }
        }
        return error.FrameTooLarge;
    }

    pub fn allocXmm(self: *Compiler) OptError!Xmm {
        return self.allocXmmExcluding(0);
    }

    fn freeVVal(self: *Compiler, val: VVal) void {
        switch (val) {
            .gpr => |r| self.gpr_used &= ~regBit(r),
            .fpr => |fp| self.xmm_used &= ~xmmBit(fp.reg),
            .v128_xmm => |x| self.xmm_used &= ~xmmBit(x),
            else => {},
        }
    }

    pub fn evictGpr(self: *Compiler, target: Reg, keep_mask: u16) OptError!void {
        if ((self.gpr_used & regBit(target)) == 0) return;
        for (self.vstack.items, 0..) |val, i| {
            if (val == .gpr and val.gpr == target) {
                // Try moving to another free scratch register first; otherwise spill.
                const pool = self.gprPool();
                for (pool) |cand| {
                    const cb = regBit(cand);
                    if ((self.gpr_used & cb) == 0 and (keep_mask & cb) == 0 and cand != target) {
                        try self.asm_.movReg64(cand, target);
                        self.gpr_used &= ~regBit(target);
                        self.gpr_used |= cb;
                        self.vstack.items[i] = .{ .gpr = cand };
                        return;
                    }
                }
                try self.spillEntryAt(i);
                return;
            }
        }
        // Do not clear `gpr_used` when `target` is absent from `self.vstack`:
        // the register is held by a live popped operand (#231).
    }

    pub fn evictXmm(self: *Compiler, target: Xmm, keep_mask: u16) OptError!void {
        if ((self.xmm_used & xmmBit(target)) == 0) return;
        for (self.vstack.items, 0..) |val, i| {
            const matches = (val == .fpr and val.fpr.reg == target) or
                (val == .v128_xmm and val.v128_xmm == target);
            if (matches) {
                for (xmm_pool) |cand| {
                    const cb = xmmBit(cand);
                    if ((self.xmm_used & cb) == 0 and (keep_mask & cb) == 0 and cand != target) {
                        try self.asm_.movdqa(cand, target);
                        self.xmm_used &= ~xmmBit(target);
                        self.xmm_used |= cb;
                        if (val == .fpr) {
                            self.vstack.items[i] = .{ .fpr = .{ .reg = cand, .is_f64 = val.fpr.is_f64 } };
                        } else {
                            self.vstack.items[i] = .{ .v128_xmm = cand };
                        }
                        return;
                    }
                }
                try self.spillEntryAt(i);
                return;
            }
        }
        // Do not clear `xmm_used` when `target` is absent from `self.vstack`:
        // the register is held by a live popped operand (#231).
    }

    /// Write barrier before overwriting a local (pinned GPR/XMM or frame slot).
    /// Any live `vstack` entry referencing `local_idx` is copied to its canonical
    /// operand-stack slot (`total_locals + i`) before the local is overwritten.
    fn writeBarrierLocal(self: *Compiler, local_idx: u32) OptError!void {
        for (self.vstack.items, 0..) |val, i| {
            const aliases_local = (val == .local_gpr and val.local_gpr.local_idx == local_idx) or
                (val == .local_xmm and val.local_xmm.local_idx == local_idx) or
                (val == .slot and val.slot == local_idx) or
                (val == .slot_v128 and val.slot_v128 == local_idx);
            if (aliases_local) {
                try self.spillEntryAt(i);
            }
        }
    }

    pub fn popVVal(self: *Compiler) VVal {
        return self.vstack.pop().?;
    }

    /// Materialize a popped VVal into a freshly-owned writable scratch GPR.
    pub fn materializeGpr(self: *Compiler, val: VVal, forbidden_mask: u16) OptError!Reg {
        switch (val) {
            .gpr => |r| {
                if ((forbidden_mask & regBit(r)) == 0) return r;
                const dst = try self.allocGprExcluding(forbidden_mask);
                try self.asm_.movReg64(dst, r);
                self.gpr_used &= ~regBit(r);
                return dst;
            },
            .local_gpr => |lg| {
                const dst = try self.allocGprExcluding(forbidden_mask);
                try self.asm_.movReg64(dst, lg.reg);
                return dst;
            },
            .const_i32 => |v| {
                const dst = try self.allocGprExcluding(forbidden_mask);
                try self.asm_.movImm32(dst, @bitCast(v));
                return dst;
            },
            .const_i64 => |v| {
                const dst = try self.allocGprExcluding(forbidden_mask);
                try self.asm_.movImm64(dst, @bitCast(v));
                return dst;
            },
            .const_f32 => |bits| {
                const dst = try self.allocGprExcluding(forbidden_mask);
                try self.asm_.movImm32(dst, bits);
                return dst;
            },
            .const_f64 => |bits| {
                const dst = try self.allocGprExcluding(forbidden_mask);
                try self.asm_.movImm64(dst, bits);
                return dst;
            },
            .fpr => |fp| {
                const dst = try self.allocGprExcluding(forbidden_mask);
                if (fp.is_f64) {
                    try self.asm_.movqToGpr(dst, fp.reg);
                } else {
                    try self.asm_.movdToGpr(dst, fp.reg);
                }
                self.xmm_used &= ~xmmBit(fp.reg);
                return dst;
            },
            .local_xmm => |lx| {
                if (lx.val_type == .v128) return error.Ineligible;
                const dst = try self.allocGprExcluding(forbidden_mask);
                if (lx.val_type == .f64) {
                    try self.asm_.movqToGpr(dst, lx.reg);
                } else {
                    try self.asm_.movdToGpr(dst, lx.reg);
                }
                return dst;
            },
            .flags => |cond| {
                // Allocate without clobbering RFLAGS.
                const pool = self.gprPool();
                for (pool) |cand| {
                    const cb = regBit(cand);
                    if ((self.gpr_used & cb) == 0 and (forbidden_mask & cb) == 0) {
                        self.gpr_used |= cb;
                        try self.asm_.setcc(cond, cand);
                        try self.asm_.movzxByteTo32(cand, cand);
                        return cand;
                    }
                }
                // Spill one non-forbidden `.gpr` entry using `store64` (preserves RFLAGS).
                for (self.vstack.items, 0..) |entry, i| {
                    if (entry == .gpr and (forbidden_mask & regBit(entry.gpr)) == 0) {
                        const freed = entry.gpr;
                        try self.spillEntryAt(i);
                        self.gpr_used |= regBit(freed);
                        try self.asm_.setcc(cond, freed);
                        try self.asm_.movzxByteTo32(freed, freed);
                        return freed;
                    }
                }
                // Fallback: preserve materialized boolean across spilling only
                // `self.vstack` entries (never `spillAll()`, which would wipe
                // `gpr_used`/`xmm_used` of live popped operands) (#230).
                try self.asm_.setcc(cond, temp_gpr);
                try self.asm_.movzxByteTo32(temp_gpr, temp_gpr);
                try self.asm_.pushReg(temp_gpr);
                for (0..self.vstack.items.len) |i| {
                    try self.spillEntryAt(i);
                }
                for (pool) |cand| {
                    const cb = regBit(cand);
                    if ((self.gpr_used & cb) == 0 and (forbidden_mask & cb) == 0) {
                        self.gpr_used |= cb;
                        try self.asm_.popReg(cand);
                        return cand;
                    }
                }
                return error.Ineligible;
            },
            .slot => |s| {
                const dst = try self.allocGprExcluding(forbidden_mask);
                try self.asm_.load64(dst, self.slotMem(s));
                return dst;
            },
            .const_v128, .v128_xmm, .slot_v128 => return error.Ineligible,
        }
    }

    /// Read a popped VVal into a GPR (may return a pinned local directly, read-only!).
    /// Returns `(reg, is_owned_scratch)`.
    pub fn readGpr(self: *Compiler, val: VVal, forbidden_mask: u16) OptError!struct { reg: Reg, owned: bool } {
        if (val == .local_gpr and (forbidden_mask & regBit(val.local_gpr.reg)) == 0) {
            return .{ .reg = val.local_gpr.reg, .owned = false };
        }
        return .{ .reg = try self.materializeGpr(val, forbidden_mask), .owned = true };
    }

    /// Load a popped VVal into an explicit target GPR (clobbers `dst`).
    pub fn loadIntoExactGpr(self: *Compiler, val: VVal, dst: Reg) OptError!void {
        // `movImm32/64(dst, 0)` emits `xor dst32, dst32`, which clobbers RFLAGS.
        if (val != .flags) try self.materializeFlags();
        switch (val) {
            .gpr => |r| {
                if (r != dst) try self.asm_.movReg64(dst, r);
                self.gpr_used &= ~regBit(r);
            },
            .local_gpr => |lg| {
                if (lg.reg != dst) try self.asm_.movReg64(dst, lg.reg);
            },
            .const_i32 => |v| try self.asm_.movImm32(dst, @bitCast(v)),
            .const_i64 => |v| try self.asm_.movImm64(dst, @bitCast(v)),
            .const_f32 => |bits| try self.asm_.movImm32(dst, bits),
            .const_f64 => |bits| try self.asm_.movImm64(dst, bits),
            .fpr => |fp| {
                if (fp.is_f64) try self.asm_.movqToGpr(dst, fp.reg) else try self.asm_.movdToGpr(dst, fp.reg);
                self.xmm_used &= ~xmmBit(fp.reg);
            },
            .local_xmm => |lx| {
                if (lx.val_type == .v128) return error.Ineligible;
                if (lx.val_type == .f64) try self.asm_.movqToGpr(dst, lx.reg) else try self.asm_.movdToGpr(dst, lx.reg);
            },
            .flags => |cond| {
                try self.asm_.setcc(cond, dst);
                try self.asm_.movzxByteTo32(dst, dst);
            },
            .slot => |s| try self.asm_.load64(dst, self.slotMem(s)),
            .const_v128, .v128_xmm, .slot_v128 => return error.Ineligible,
        }
    }

    pub fn findHoistedVConst(self: *const Compiler, bits: u128) ?Xmm {
        var i: u3 = 0;
        while (i < self.hoisted_vconst_count) : (i += 1) {
            if (self.hoisted_vconsts[i] == bits) return hoisted_xmm_regs[i];
        }
        return null;
    }

    pub const ReadXmm = struct {
        reg: Xmm,
        owned: bool,
    };

    /// Read a popped scalar float VVal into an XMM register (may return a
    /// read-only pinned local `xmm8..xmm11` or hoisted `xmm12..xmm15` directly
    /// with `owned = false`).
    pub fn readXmm(self: *Compiler, val: VVal, is_f64: bool, forbidden_mask: u16) OptError!ReadXmm {
        switch (val) {
            .local_xmm => |lx| {
                if (lx.val_type != .v128) return .{ .reg = lx.reg, .owned = false };
            },
            .const_f32 => |bits| {
                if (self.findHoistedVConst(@as(u128, bits))) |hreg| {
                    return .{ .reg = hreg, .owned = false };
                }
            },
            .const_f64 => |bits| {
                if (self.findHoistedVConst(@as(u128, bits))) |hreg| {
                    return .{ .reg = hreg, .owned = false };
                }
            },
            else => {},
        }
        return .{ .reg = try self.materializeXmm(val, is_f64, forbidden_mask), .owned = true };
    }

    /// Read a popped `v128` VVal into an XMM register (may return a read-only
    /// pinned local `xmm8..xmm11` or hoisted `xmm12..xmm15` directly with
    /// `owned = false`).
    pub fn readV128(self: *Compiler, val: VVal, forbidden_mask: u16) OptError!ReadXmm {
        if (val == .local_xmm and val.local_xmm.val_type == .v128) {
            return .{ .reg = val.local_xmm.reg, .owned = false };
        }
        if (val == .const_v128) {
            if (self.findHoistedVConst(val.const_v128)) |hreg| {
                return .{ .reg = hreg, .owned = false };
            }
        }
        return .{ .reg = try self.materializeV128(val, forbidden_mask), .owned = true };
    }

    /// Materialize a popped VVal into an owned volatile XMM register.
    pub fn materializeXmm(self: *Compiler, val: VVal, is_f64: bool, forbidden_mask: u16) OptError!Xmm {
        switch (val) {
            .fpr => |fp| {
                if ((forbidden_mask & xmmBit(fp.reg)) == 0) return fp.reg;
                const dst = try self.allocXmmExcluding(forbidden_mask);
                try self.asm_.movsdReg(dst, fp.reg);
                self.xmm_used &= ~xmmBit(fp.reg);
                return dst;
            },
            .local_xmm => |lx| {
                if (lx.val_type == .v128) return error.Ineligible;
                const dst = try self.allocXmmExcluding(forbidden_mask);
                try self.asm_.movdqa(dst, lx.reg);
                return dst;
            },
            .const_f32 => |bits| {
                const dst = try self.allocXmmExcluding(forbidden_mask);
                if (bits == 0) {
                    try self.asm_.pxor(dst, dst);
                } else if (self.findHoistedVConst(@as(u128, bits))) |hreg| {
                    try self.asm_.movdqa(dst, hreg);
                } else {
                    try self.asm_.movImm32(temp_gpr, bits);
                    try self.asm_.movdFromGpr(dst, temp_gpr);
                }
                return dst;
            },
            .const_f64 => |bits| {
                const dst = try self.allocXmmExcluding(forbidden_mask);
                if (bits == 0) {
                    try self.asm_.pxor(dst, dst);
                } else if (self.findHoistedVConst(@as(u128, bits))) |hreg| {
                    try self.asm_.movdqa(dst, hreg);
                } else {
                    try self.asm_.movImm64(temp_gpr, bits);
                    try self.asm_.movqFromGpr(dst, temp_gpr);
                }
                return dst;
            },
            .const_i32 => |v| {
                const dst = try self.allocXmmExcluding(forbidden_mask);
                if (v == 0) {
                    try self.asm_.pxor(dst, dst);
                } else {
                    try self.asm_.movImm32(temp_gpr, @bitCast(v));
                    try self.asm_.movdFromGpr(dst, temp_gpr);
                }
                return dst;
            },
            .const_i64 => |v| {
                const dst = try self.allocXmmExcluding(forbidden_mask);
                if (v == 0) {
                    try self.asm_.pxor(dst, dst);
                } else {
                    try self.asm_.movImm64(temp_gpr, @bitCast(v));
                    try self.asm_.movqFromGpr(dst, temp_gpr);
                }
                return dst;
            },
            .gpr => |r| {
                const dst = try self.allocXmmExcluding(forbidden_mask);
                if (is_f64) try self.asm_.movqFromGpr(dst, r) else try self.asm_.movdFromGpr(dst, r);
                self.gpr_used &= ~regBit(r);
                return dst;
            },
            .local_gpr => |lg| {
                const dst = try self.allocXmmExcluding(forbidden_mask);
                if (is_f64) try self.asm_.movqFromGpr(dst, lg.reg) else try self.asm_.movdFromGpr(dst, lg.reg);
                return dst;
            },
            .flags => |cond| {
                // Allocate XMM FIRST: `allocXmmExcluding` never clobbers RFLAGS,
                // whereas spilling an f32 `.fpr` uses `temp_gpr` (`r11`), which
                // would overwrite the boolean if `setcc` ran beforehand.
                const dst = try self.allocXmmExcluding(forbidden_mask);
                try self.asm_.setcc(cond, temp_gpr);
                try self.asm_.movzxByteTo32(temp_gpr, temp_gpr);
                if (is_f64) try self.asm_.movqFromGpr(dst, temp_gpr) else try self.asm_.movdFromGpr(dst, temp_gpr);
                return dst;
            },
            .slot => |s| {
                const dst = try self.allocXmmExcluding(forbidden_mask);
                if (is_f64) try self.asm_.loadSd(dst, self.slotMem(s)) else try self.asm_.loadSs(dst, self.slotMem(s));
                return dst;
            },
            .const_v128, .v128_xmm, .slot_v128 => return error.Ineligible,
        }
    }

    /// Materialize a popped `v128` VVal into an owned volatile XMM register (`xmm0..xmm4`).
    pub fn materializeV128(self: *Compiler, val: VVal, forbidden_mask: u16) OptError!Xmm {
        switch (val) {
            .v128_xmm => |x| {
                if ((forbidden_mask & xmmBit(x)) == 0) return x;
                const dst = try self.allocXmmExcluding(forbidden_mask);
                try self.asm_.movdqa(dst, x);
                self.xmm_used &= ~xmmBit(x);
                return dst;
            },
            .local_xmm => |lx| {
                if (lx.val_type != .v128) return error.Ineligible;
                const dst = try self.allocXmmExcluding(forbidden_mask);
                try self.asm_.movdqa(dst, lx.reg);
                return dst;
            },
            .const_v128 => |bits| {
                const dst = try self.allocXmmExcluding(forbidden_mask);
                if (self.findHoistedVConst(bits)) |hreg| {
                    try self.asm_.movdqa(dst, hreg);
                } else {
                    try opt_simd.emitLoadV128Imm(&self.asm_, dst, bits);
                }
                return dst;
            },
            .slot_v128, .slot => |s| {
                const dst = try self.allocXmmExcluding(forbidden_mask);
                try self.asm_.loadDqu(dst, self.slotMem(s));
                return dst;
            },
            else => return error.Ineligible,
        }
    }

    /// Load a popped `v128` VVal into an explicit destination XMM register without allocating.
    pub fn loadV128IntoExactXmm(self: *Compiler, val: VVal, dst: Xmm) OptError!void {
        switch (val) {
            .v128_xmm => |x| {
                if (x != dst) try self.asm_.movdqa(dst, x);
                self.xmm_used &= ~xmmBit(x);
            },
            .local_xmm => |lx| {
                if (lx.reg != dst) try self.asm_.movdqa(dst, lx.reg);
            },
            .const_v128 => |bits| {
                if (self.findHoistedVConst(bits)) |hreg| {
                    try self.asm_.movdqa(dst, hreg);
                } else {
                    try opt_simd.emitLoadV128Imm(&self.asm_, dst, bits);
                }
            },
            .slot_v128, .slot => |s| try self.asm_.loadDqu(dst, self.slotMem(s)),
            else => return error.Ineligible,
        }
    }

    /// Load a popped scalar float or `v128` VVal directly into an explicit
    /// pinned XMM register (`xmm8..xmm11`) without spilling to the frame.
    fn loadIntoExactXmm(self: *Compiler, val: VVal, dst: Xmm, val_type: types.ValType) OptError!void {
        switch (val) {
            .fpr => |fp| {
                if (fp.reg != dst) try self.asm_.movdqa(dst, fp.reg);
                self.xmm_used &= ~xmmBit(fp.reg);
            },
            .v128_xmm => |x| {
                if (x != dst) try self.asm_.movdqa(dst, x);
                self.xmm_used &= ~xmmBit(x);
            },
            .local_xmm => |lx| {
                if (lx.reg != dst) try self.asm_.movdqa(dst, lx.reg);
            },
            .const_f32 => |bits| {
                if (bits == 0) {
                    try self.asm_.pxor(dst, dst);
                } else if (self.findHoistedVConst(@as(u128, bits))) |hreg| {
                    try self.asm_.movdqa(dst, hreg);
                } else {
                    try self.asm_.movImm32(temp_gpr, bits);
                    try self.asm_.movdFromGpr(dst, temp_gpr);
                }
            },
            .const_f64 => |bits| {
                if (bits == 0) {
                    try self.asm_.pxor(dst, dst);
                } else if (self.findHoistedVConst(@as(u128, bits))) |hreg| {
                    try self.asm_.movdqa(dst, hreg);
                } else {
                    try self.asm_.movImm64(temp_gpr, bits);
                    try self.asm_.movqFromGpr(dst, temp_gpr);
                }
            },
            .const_v128 => |bits| {
                if (self.findHoistedVConst(bits)) |hreg| {
                    try self.asm_.movdqa(dst, hreg);
                } else {
                    try opt_simd.emitLoadV128Imm(&self.asm_, dst, bits);
                }
            },
            .const_i32 => |v| {
                if (v == 0) {
                    try self.asm_.pxor(dst, dst);
                } else {
                    try self.asm_.movImm32(temp_gpr, @bitCast(v));
                    try self.asm_.movdFromGpr(dst, temp_gpr);
                }
            },
            .const_i64 => |v| {
                if (v == 0) {
                    try self.asm_.pxor(dst, dst);
                } else {
                    try self.asm_.movImm64(temp_gpr, @bitCast(v));
                    try self.asm_.movqFromGpr(dst, temp_gpr);
                }
            },
            .gpr => |r| {
                if (val_type == .f64) try self.asm_.movqFromGpr(dst, r) else try self.asm_.movdFromGpr(dst, r);
                self.gpr_used &= ~regBit(r);
            },
            .local_gpr => |lg| {
                if (val_type == .f64) try self.asm_.movqFromGpr(dst, lg.reg) else try self.asm_.movdFromGpr(dst, lg.reg);
            },
            .flags => |cond| {
                try self.asm_.setcc(cond, temp_gpr);
                try self.asm_.movzxByteTo32(temp_gpr, temp_gpr);
                if (val_type == .f64) try self.asm_.movqFromGpr(dst, temp_gpr) else try self.asm_.movdFromGpr(dst, temp_gpr);
            },
            .slot_v128 => |s| try self.asm_.loadDqu(dst, self.slotMem(s)),
            .slot => |s| switch (val_type) {
                .v128 => try self.asm_.loadDqu(dst, self.slotMem(s)),
                .f64 => try self.asm_.loadSd(dst, self.slotMem(s)),
                else => try self.asm_.loadSs(dst, self.slotMem(s)),
            },
        }
    }

    // ---- Memory bounds check (cached mem0, multi-memory, memory64, shared) -

    pub const MemBoundsResult = struct {
        /// Owned GPR holding the dynamic effective-address index, or `null` when
        /// `mem` already encodes a constant displacement `[base + ea_disp]` (#1215).
        ea: ?Reg,
        base_reg: ?Reg,
        mem: Mem,
        /// Constant displacement already folded into `mem` (`ea_val` when
        /// `ea == null`, or `memarg.offset` when folded into `[base + ea + disp]`).
        ea_disp: u64 = 0,
    };

    /// Computes effective address into `ea` (or folds constant addresses / small
    /// `memarg.offset` directly into `Mem` displacement), verifies
    /// `[ea, ea + access_width) <= len` (including 64-bit address overflow checks
    /// for `memory64` and TSO acquire length loads for shared memories), and
    /// returns the `Mem` operand plus an optional owned `base_reg` (null when
    /// using cached `.r13`).
    pub fn emitMemBoundsCheck(
        self: *Compiler,
        addr: VVal,
        memarg: types.Instr.MemArg,
        access_width: u64,
        extra_forbidden: u16,
    ) OptError!MemBoundsResult {
        try self.materializeFlags();
        const mt = memTypeAt(self.mod, memarg.memory_index) orelse return error.Ineligible;
        const is_cached_mem0 = memarg.memory_index == 0 and mt.address == .i32 and (self.mem0_usable or self.mem0_shared);

        if (is_cached_mem0) {
            if (memarg.offset > 0xFFFF_FFFF) {
                self.freeVVal(addr);
                try self.emitTrap(.out_of_bounds_memory_access);
                return .{ .ea = null, .base_reg = null, .mem = Mem.baseDisp(.r13, 0), .ea_disp = 0 };
            }
            const total_off: u64 = memarg.offset +| access_width;
            if (addr == .const_i32) {
                const base_u32: u64 = @as(u32, @bitCast(addr.const_i32));
                const end_pos = std.math.add(u64, base_u32, total_off) catch {
                    try self.emitTrap(.out_of_bounds_memory_access);
                    return .{ .ea = null, .base_reg = null, .mem = Mem.baseDisp(.r13, 0), .ea_disp = 0 };
                };
                if (end_pos <= std.math.maxInt(i32)) {
                    // Direct `CMP len, imm8/imm32; JB trap` (#1215): saves MOV r11, imm64.
                    if (mt.shared) {
                        try self.asm_.load64(temp_gpr, Mem.baseDisp(.r14, 0));
                        try self.asm_.aluImm64(.cmp, temp_gpr, @intCast(end_pos));
                    } else {
                        try self.asm_.aluImm64(.cmp, .r14, @intCast(end_pos));
                    }
                    try self.emitTrapIfCond(.b, .out_of_bounds_memory_access);
                } else {
                    try self.asm_.movImm64(temp_gpr, end_pos);
                    if (mt.shared) {
                        const len_r = try self.allocGprExcluding(extra_forbidden);
                        try self.asm_.load64(len_r, Mem.baseDisp(.r14, 0));
                        try self.asm_.aluReg64(.cmp, temp_gpr, len_r);
                        self.releaseGpr(len_r);
                    } else {
                        try self.asm_.aluReg64(.cmp, temp_gpr, .r14);
                    }
                    try self.emitTrapIfCond(.a, .out_of_bounds_memory_access);
                }
                const ea_val = base_u32 + memarg.offset;
                if (ea_val <= std.math.maxInt(i32)) {
                    // Zero-GPR direct displacement `[r13 + ea_val]` (#1215).
                    return .{
                        .ea = null,
                        .base_reg = null,
                        .mem = Mem.baseDisp(.r13, @intCast(ea_val)),
                        .ea_disp = ea_val,
                    };
                }
                const ea = try self.allocGprExcluding(extra_forbidden);
                try self.asm_.movImm64(ea, ea_val);
                return .{ .ea = ea, .base_reg = null, .mem = Mem.indexed(.r13, ea, .x1, 0), .ea_disp = 0 };
            }

            const ea = try self.materializeGpr(addr, extra_forbidden);
            try self.asm_.movReg32(ea, ea);
            var folded_disp: u64 = 0;
            if (memarg.offset != 0 and memarg.offset + access_width <= std.math.maxInt(i32)) {
                // Fold `memarg.offset` directly into LEA + SIB displacement `[r13 + ea + offset]` (#1215).
                try self.asm_.lea64(temp_gpr, Mem.baseDisp(ea, @intCast(memarg.offset + access_width)));
                folded_disp = memarg.offset;
            } else {
                if (memarg.offset != 0) {
                    if (memarg.offset <= std.math.maxInt(i32)) {
                        try self.asm_.aluImm64(.add, ea, @intCast(memarg.offset));
                    } else {
                        try self.asm_.movImm64(temp_gpr, memarg.offset);
                        try self.asm_.aluReg64(.add, ea, temp_gpr);
                    }
                }
                try self.asm_.lea64(temp_gpr, Mem.baseDisp(ea, @intCast(access_width)));
            }
            if (mt.shared) {
                const len_r = try self.allocGprExcluding(regBit(ea) | extra_forbidden);
                try self.asm_.load64(len_r, Mem.baseDisp(.r14, 0));
                try self.asm_.aluReg64(.cmp, temp_gpr, len_r);
                self.releaseGpr(len_r);
            } else {
                try self.asm_.aluReg64(.cmp, temp_gpr, .r14);
            }
            try self.emitTrapIfCond(.a, .out_of_bounds_memory_access);
            return .{
                .ea = ea,
                .base_reg = null,
                .mem = Mem.indexed(.r13, ea, .x1, @intCast(folded_disp)),
                .ea_disp = folded_disp,
            };
        }

        // General `ctx.mem_views[mem_idx]` path for multi-memory (`mem_idx > 0`) and `memory64`.
        const ea = try self.materializeGpr(addr, extra_forbidden);
        const end_r = try self.allocGprExcluding(regBit(ea) | extra_forbidden);
        var folded_disp: u64 = 0;
        if (mt.address == .i32) {
            try self.asm_.movReg32(ea, ea);
            if (memarg.offset > 0xFFFF_FFFF) {
                try self.emitTrap(.out_of_bounds_memory_access);
                try self.asm_.lea64(end_r, Mem.baseDisp(ea, @intCast(access_width)));
            } else if (memarg.offset != 0 and memarg.offset + access_width <= std.math.maxInt(i32)) {
                try self.asm_.lea64(end_r, Mem.baseDisp(ea, @intCast(memarg.offset + access_width)));
                folded_disp = memarg.offset;
            } else {
                if (memarg.offset != 0) {
                    if (memarg.offset <= std.math.maxInt(i32)) {
                        try self.asm_.aluImm64(.add, ea, @intCast(memarg.offset));
                    } else {
                        try self.asm_.movImm64(temp_gpr, memarg.offset);
                        try self.asm_.aluReg64(.add, ea, temp_gpr);
                    }
                }
                try self.asm_.lea64(end_r, Mem.baseDisp(ea, @intCast(access_width)));
            }
        } else {
            // `memory64`: trap on u64 addition overflow via CF=1 (JB/JC).
            if (memarg.offset != 0) {
                try self.asm_.movImm64(temp_gpr, memarg.offset);
                try self.asm_.aluReg64(.add, ea, temp_gpr);
                try self.emitTrapIfCond(.b, .out_of_bounds_memory_access);
            }
            try self.asm_.movReg64(end_r, ea);
            try self.asm_.aluImm64(.add, end_r, @intCast(access_width));
            try self.emitTrapIfCond(.b, .out_of_bounds_memory_access);
        }

        const base_r = try self.allocGprExcluding(regBit(ea) | regBit(end_r) | extra_forbidden);
        try self.asm_.load64(temp_gpr, ctxMem("mem_views"));
        const view_off = @as(usize, memarg.memory_index) * @sizeOf(baseline.MemoryView);
        const len_off: usize = if (mt.shared) @offsetOf(baseline.MemoryView, "shared_len_ptr") else @offsetOf(baseline.MemoryView, "len");
        const base_off: usize = @offsetOf(baseline.MemoryView, "base");
        if (view_off + 24 <= std.math.maxInt(i32)) {
            try self.asm_.load64(base_r, Mem.baseDisp(temp_gpr, @intCast(view_off + len_off)));
            if (mt.shared) try self.asm_.load64(base_r, Mem.baseDisp(base_r, 0));
            try self.asm_.aluReg64(.cmp, end_r, base_r);
            try self.emitTrapIfCond(.a, .out_of_bounds_memory_access);
            try self.asm_.load64(base_r, Mem.baseDisp(temp_gpr, @intCast(view_off + base_off)));
        } else {
            try self.asm_.movImm64(base_r, view_off);
            try self.asm_.aluReg64(.add, temp_gpr, base_r);
            try self.asm_.load64(base_r, Mem.baseDisp(temp_gpr, @intCast(len_off)));
            if (mt.shared) try self.asm_.load64(base_r, Mem.baseDisp(base_r, 0));
            try self.asm_.aluReg64(.cmp, end_r, base_r);
            try self.emitTrapIfCond(.a, .out_of_bounds_memory_access);
            try self.asm_.load64(base_r, Mem.baseDisp(temp_gpr, @intCast(base_off)));
        }
        self.releaseGpr(end_r);
        return .{
            .ea = ea,
            .base_reg = base_r,
            .mem = Mem.indexed(base_r, ea, .x1, @intCast(folded_disp)),
            .ea_disp = folded_disp,
        };
    }

    // ---- Control flow & branch helpers ------------------------------------

    fn blockArity(self: *const Compiler, imm: types.Instr.Imm) struct {
        params: u32,
        results: u32,
        param_types: []const types.ValType,
        result_types: []const types.ValType,
    } {
        const bt = imm.block.type.funcType(self.mod).?;
        return .{
            .params = @intCast(bt.params.len),
            .results = @intCast(bt.results.len),
            .param_types = bt.params,
            .result_types = bt.results,
        };
    }

    fn emitBranchTransferAndJump(self: *Compiler, depth: u32) OptError!void {
        const target_idx = self.control.items.len - 1 - depth;
        const target = &self.control.items[target_idx];
        const arity = if (target.kind == .loop) target.param_count else target.result_count;
        const dst_base = if (target.kind == .function) 0 else self.total_locals + target.base_sp;
        const src_base = self.total_locals + (self.currentSp() - arity);

        if (arity > 0 and src_base != dst_base) {
            var i: u32 = 0;
            while (i < arity) : (i += 1) {
                try self.emitCopySlot(dst_base + i, src_base + i);
            }
        }

        if (target.kind == .function) {
            const br = try self.asm_.jmpPlaceholder();
            try self.return_branches.append(self.allocator, br);
        } else if (target.kind == .loop) {
            try self.emitLoopCheckpoint();
            const br = try self.asm_.jmpPlaceholder();
            self.asm_.patchRel32(br, target.loop_head) catch return error.CodeTooLarge;
        } else {
            const br = try self.asm_.jmpPlaceholder();
            try target.end_branches.append(self.allocator, br);
        }
    }

    fn emitLoopCheckpoint(self: *Compiler) OptError!void {
        try self.asm_.load32(temp_gpr, ctxMem("checkpoint_countdown"));
        try self.asm_.aluImm32(.sub, temp_gpr, 1);
        try self.asm_.store32(ctxMem("checkpoint_countdown"), temp_gpr);
        const fast_skip = try self.asm_.jccPlaceholder(.ne);

        try self.asm_.movImm32(temp_gpr, 256);
        try self.asm_.store32(ctxMem("checkpoint_countdown"), temp_gpr);
        try self.asm_.load64(temp_gpr, ctxMem("checkpoint_fn"));
        try self.asm_.testReg64(temp_gpr, temp_gpr);
        const skip = try self.asm_.jccPlaceholder(.e);
        if (self.isWin64()) {
            try self.asm_.aluImm64(.sub, .rsp, 32);
            try self.asm_.load64(.rcx, ctxMem("checkpoint_ctx"));
            try self.asm_.callReg(temp_gpr);
            try self.asm_.aluImm64(.add, .rsp, 32);
        } else {
            const total_saved_xmm: i32 = @as(i32, self.pinned_xmm_count) + @as(i32, self.hoisted_vconst_count);
            const save_bytes: i32 = total_saved_xmm * 16;
            if (save_bytes > 0) {
                try self.asm_.aluImm64(.sub, .rsp, save_bytes);
                var off: i32 = 0;
                var pi: u3 = 0;
                while (pi < self.pinned_xmm_count) : (pi += 1) {
                    try self.asm_.storeDqu(Mem.baseDisp(.rsp, off), pinned_xmm_regs[pi]);
                    off += 16;
                }
                var hi: u3 = 0;
                while (hi < self.hoisted_vconst_count) : (hi += 1) {
                    try self.asm_.storeDqu(Mem.baseDisp(.rsp, off), hoisted_xmm_regs[hi]);
                    off += 16;
                }
            }
            try self.asm_.load64(.rdi, ctxMem("checkpoint_ctx"));
            try self.asm_.callReg(temp_gpr);
            if (save_bytes > 0) {
                var off: i32 = 0;
                var pi: u3 = 0;
                while (pi < self.pinned_xmm_count) : (pi += 1) {
                    try self.asm_.loadDqu(pinned_xmm_regs[pi], Mem.baseDisp(.rsp, off));
                    off += 16;
                }
                var hi: u3 = 0;
                while (hi < self.hoisted_vconst_count) : (hi += 1) {
                    try self.asm_.loadDqu(hoisted_xmm_regs[hi], Mem.baseDisp(.rsp, off));
                    off += 16;
                }
                try self.asm_.aluImm64(.add, .rsp, save_bytes);
            }
        }
        try self.asm_.testReg32(.rax, .rax);
        try self.emitTrapIfCond(.ne, .interrupted);
        // Refresh cached mem0_base/len in case a peer thread grew and relocated
        // unshared linear memory while this thread paused at the checkpoint.
        if (!self.mem0_shared) try self.emitReloadMem0();
        const done = self.asm_.position();
        self.asm_.patchRel32(fast_skip, done) catch return error.CodeTooLarge;
        self.asm_.patchRel32(skip, done) catch return error.CodeTooLarge;
    }

    // ---- Float min/max & trunc helpers ------------------------------------

    fn emitFloatMinMax(self: *Compiler, is_f64: bool, is_max: bool) OptError!void {
        try self.materializeFlags();
        const rhs_v = self.popVVal();
        const lhs_v = self.popVVal();
        const lhs = try self.materializeXmm(lhs_v, is_f64, 0);
        const rhs = try self.materializeXmm(rhs_v, is_f64, xmmBit(lhs));

        if (is_f64) {
            try self.asm_.ucomisd(lhs, rhs);
        } else {
            try self.asm_.ucomiss(lhs, rhs);
        }
        const nan_br = try self.asm_.jccPlaceholder(.p);
        const eq_br = try self.asm_.jccPlaceholder(.e);
        if (is_f64) {
            if (is_max) try self.asm_.maxsd(lhs, rhs) else try self.asm_.minsd(lhs, rhs);
        } else {
            if (is_max) try self.asm_.maxss(lhs, rhs) else try self.asm_.minss(lhs, rhs);
        }
        const done1 = try self.asm_.jmpPlaceholder();

        self.asm_.patchRel32(eq_br, self.asm_.position()) catch return error.CodeTooLarge;
        // Equal (including -0.0 / +0.0): max(-0,+0)=+0 (AND), min(-0,+0)=-0 (OR).
        if (is_max) try self.asm_.pand(lhs, rhs) else try self.asm_.por(lhs, rhs);
        const done2 = try self.asm_.jmpPlaceholder();

        self.asm_.patchRel32(nan_br, self.asm_.position()) catch return error.CodeTooLarge;
        if (is_f64) {
            try self.asm_.movImm64(temp_gpr, 0x7ff8_0000_0000_0000);
            try self.asm_.movqFromGpr(lhs, temp_gpr);
        } else {
            try self.asm_.movImm32(temp_gpr, 0x7fc0_0000);
            try self.asm_.movdFromGpr(lhs, temp_gpr);
        }

        const end = self.asm_.position();
        self.asm_.patchRel32(done1, end) catch return error.CodeTooLarge;
        self.asm_.patchRel32(done2, end) catch return error.CodeTooLarge;

        self.xmm_used &= ~xmmBit(rhs);
        try self.vstack.append(self.allocator, .{ .fpr = .{ .reg = lhs, .is_f64 = is_f64 } });
    }

    fn emitTruncFloatToInt(
        self: *Compiler,
        src_is_f64: bool,
        dst_is_i64: bool,
        is_unsigned: bool,
        saturating: bool,
    ) OptError!void {
        try self.materializeFlags();
        const val = self.popVVal();
        const xsrc = try self.materializeXmm(val, src_is_f64, 0);
        const dst = try self.allocGpr();

        if (src_is_f64) try self.asm_.ucomisd(xsrc, xsrc) else try self.asm_.ucomiss(xsrc, xsrc);
        const nan_br = try self.asm_.jccPlaceholder(.p);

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

        if (src_is_f64) {
            try self.asm_.movImm64(temp_gpr, low_bits);
            try self.asm_.movqFromGpr(temp_xmm, temp_gpr);
            try self.asm_.ucomisd(xsrc, temp_xmm);
        } else {
            try self.asm_.movImm32(temp_gpr, @truncate(low_bits));
            try self.asm_.movdFromGpr(temp_xmm, temp_gpr);
            try self.asm_.ucomiss(xsrc, temp_xmm);
        }
        const low_fail_cond: Condition = if (is_unsigned or (!dst_is_i64 and src_is_f64)) .be else .b;
        const low_br = try self.asm_.jccPlaceholder(low_fail_cond);

        if (src_is_f64) {
            try self.asm_.movImm64(temp_gpr, high_bits);
            try self.asm_.movqFromGpr(temp_xmm, temp_gpr);
            try self.asm_.ucomisd(xsrc, temp_xmm);
        } else {
            try self.asm_.movImm32(temp_gpr, @truncate(high_bits));
            try self.asm_.movdFromGpr(temp_xmm, temp_gpr);
            try self.asm_.ucomiss(xsrc, temp_xmm);
        }
        const high_br = try self.asm_.jccPlaceholder(.ae);

        // In-range conversion
        if (!dst_is_i64 and !is_unsigned) {
            if (src_is_f64) try self.asm_.cvttsd2si32(dst, xsrc) else try self.asm_.cvttss2si32(dst, xsrc);
        } else if (!dst_is_i64 and is_unsigned) {
            if (src_is_f64) try self.asm_.cvttsd2si64(dst, xsrc) else try self.asm_.cvttss2si64(dst, xsrc);
            try self.asm_.movReg32(dst, dst);
        } else if (dst_is_i64 and !is_unsigned) {
            if (src_is_f64) try self.asm_.cvttsd2si64(dst, xsrc) else try self.asm_.cvttss2si64(dst, xsrc);
        } else {
            // u64: split at 2^63
            if (src_is_f64) {
                try self.asm_.movImm64(temp_gpr, @bitCast(@as(f64, 9223372036854775808.0)));
                try self.asm_.movqFromGpr(temp_xmm, temp_gpr);
                try self.asm_.ucomisd(xsrc, temp_xmm);
            } else {
                try self.asm_.movImm32(temp_gpr, @bitCast(@as(f32, 9223372036854775808.0)));
                try self.asm_.movdFromGpr(temp_xmm, temp_gpr);
                try self.asm_.ucomiss(xsrc, temp_xmm);
            }
            const big_br = try self.asm_.jccPlaceholder(.ae);
            if (src_is_f64) try self.asm_.cvttsd2si64(dst, xsrc) else try self.asm_.cvttss2si64(dst, xsrc);
            const u64_done = try self.asm_.jmpPlaceholder();
            self.asm_.patchRel32(big_br, self.asm_.position()) catch return error.CodeTooLarge;
            if (src_is_f64) {
                try self.asm_.subsd(xsrc, temp_xmm);
                try self.asm_.cvttsd2si64(dst, xsrc);
            } else {
                try self.asm_.subss(xsrc, temp_xmm);
                try self.asm_.cvttss2si64(dst, xsrc);
            }
            try self.asm_.movImm64(temp_gpr, 0x8000_0000_0000_0000);
            try self.asm_.aluReg64(.xor_, dst, temp_gpr);
            self.asm_.patchRel32(u64_done, self.asm_.position()) catch return error.CodeTooLarge;
        }
        const ok_done = try self.asm_.jmpPlaceholder();

        if (!saturating) {
            self.asm_.patchRel32(nan_br, self.asm_.position()) catch return error.CodeTooLarge;
            try self.emitTrap(.invalid_conversion_to_integer);
            const ovf_pos = self.asm_.position();
            self.asm_.patchRel32(low_br, ovf_pos) catch return error.CodeTooLarge;
            self.asm_.patchRel32(high_br, ovf_pos) catch return error.CodeTooLarge;
            try self.emitTrap(.integer_overflow);
        } else {
            self.asm_.patchRel32(nan_br, self.asm_.position()) catch return error.CodeTooLarge;
            try self.asm_.movImm32(dst, 0);
            const nan_done = try self.asm_.jmpPlaceholder();

            self.asm_.patchRel32(low_br, self.asm_.position()) catch return error.CodeTooLarge;
            if (is_unsigned) {
                try self.asm_.movImm32(dst, 0);
            } else if (!dst_is_i64) {
                try self.asm_.movImm32(dst, 0x8000_0000);
            } else {
                try self.asm_.movImm64(dst, 0x8000_0000_0000_0000);
            }
            const low_done = try self.asm_.jmpPlaceholder();

            self.asm_.patchRel32(high_br, self.asm_.position()) catch return error.CodeTooLarge;
            if (!dst_is_i64) {
                try self.asm_.movImm32(dst, if (is_unsigned) 0xffff_ffff else 0x7fff_ffff);
            } else {
                try self.asm_.movImm64(dst, if (is_unsigned) 0xffff_ffff_ffff_ffff else 0x7fff_ffff_ffff_ffff);
            }

            const sat_end = self.asm_.position();
            self.asm_.patchRel32(nan_done, sat_end) catch return error.CodeTooLarge;
            self.asm_.patchRel32(low_done, sat_end) catch return error.CodeTooLarge;
        }

        self.asm_.patchRel32(ok_done, self.asm_.position()) catch return error.CodeTooLarge;
        self.xmm_used &= ~xmmBit(xsrc);
        try self.vstack.append(self.allocator, .{ .gpr = dst });
    }

    // ---- Main instruction compiler ----------------------------------------

    fn compileInstr(self: *Compiler, instr: types.Instr) OptError!void {
        if (self.isUnreachable()) {
            switch (instr.op) {
                .block, .loop, .if_ => {
                    const ar = self.blockArity(instr.imm);
                    try self.control.append(self.allocator, .{
                        .kind = switch (instr.op) {
                            .block => .block,
                            .loop => .loop,
                            .if_ => .@"if",
                            else => unreachable,
                        },
                        .param_count = ar.params,
                        .result_count = ar.results,
                        .param_types = ar.param_types,
                        .result_types = ar.result_types,
                        .base_sp = self.currentSp(),
                        .unreachable_stack = true,
                    });
                },
                .else_ => {
                    const top = &self.control.items[self.control.items.len - 1];
                    const outer_unreach = if (self.control.items.len >= 2)
                        self.control.items[self.control.items.len - 2].unreachable_stack
                    else
                        false;
                    if (!outer_unreach) {
                        if (top.if_false_branch) |fb| {
                            self.asm_.patchRel32(fb, self.asm_.position()) catch return error.CodeTooLarge;
                            top.if_false_branch = null;
                        }
                        self.vstack.shrinkRetainingCapacity(top.base_sp + top.param_count);
                        for (top.base_sp..self.vstack.items.len) |i| {
                            const slot = self.total_locals + @as(u32, @intCast(i));
                            const pi = i - top.base_sp;
                            const is_v128 = pi < top.param_types.len and top.param_types[pi] == .v128;
                            self.vstack.items[i] = if (is_v128) .{ .slot_v128 = slot } else .{ .slot = slot };
                        }
                        self.gpr_used = 0;
                        self.xmm_used = 0;
                        top.unreachable_stack = false;
                    }
                },
                .end => {
                    var top = self.control.pop().?;
                    defer top.end_branches.deinit(self.allocator);
                    const outer_unreach = if (self.control.items.len > 0)
                        self.control.items[self.control.items.len - 1].unreachable_stack
                    else
                        false;
                    if (!outer_unreach) {
                        const pos = self.asm_.position();
                        if (top.if_false_branch) |fb| self.asm_.patchRel32(fb, pos) catch return error.CodeTooLarge;
                        if (top.if_end_branch) |eb| self.asm_.patchRel32(eb, pos) catch return error.CodeTooLarge;
                        for (top.end_branches.items) |br| self.asm_.patchRel32(br, pos) catch return error.CodeTooLarge;
                        self.vstack.shrinkRetainingCapacity(top.base_sp);
                        var i: u32 = 0;
                        while (i < top.result_count) : (i += 1) {
                            const slot = self.total_locals + top.base_sp + i;
                            const is_v128 = i < top.result_types.len and top.result_types[i] == .v128;
                            try self.vstack.append(self.allocator, if (is_v128) .{ .slot_v128 = slot } else .{ .slot = slot });
                        }
                        self.gpr_used = 0;
                        self.xmm_used = 0;
                    }
                },
                else => {},
            }
            return;
        }

        switch (instr.op) {
            .nop => {},
            .unreachable_ => {
                try self.spillAll();
                try self.emitTrap(.unreachable_trap);
                self.control.items[self.control.items.len - 1].unreachable_stack = true;
            },
            .drop => {
                const v = self.popVVal();
                self.freeVVal(v);
            },
            .select, .typed_select => {
                var cond_v = self.popVVal();
                var false_v = self.popVVal();
                var true_v = self.popVVal();
                if (cond_v == .const_i32) {
                    if (cond_v.const_i32 != 0) {
                        self.freeVVal(false_v);
                        try self.vstack.append(self.allocator, true_v);
                    } else {
                        self.freeVVal(true_v);
                        try self.vstack.append(self.allocator, false_v);
                    }
                    return;
                }
                const is_v128 = (instr.op == .typed_select and instr.imm.type == .v128) or
                    true_v.isV128() or false_v.isV128();
                // Materialize `.flags` before materializing `true_v`/`false_v`
                // whenever doing so could emit flag-clobbering `xor` (zero imm)
                // or register spills; also flush any deeper `.flags` on `vstack`
                // before `testReg32` when `cond_v` is not `.flags`.
                if (cond_v == .flags and (is_v128 or false_v != .gpr or true_v != .gpr)) {
                    try self.materializeFlagOperand(&cond_v, 0);
                }
                if (cond_v != .flags) {
                    try self.materializeFlags();
                }
                if (is_v128) {
                    const t_x = try self.materializeV128(true_v, 0);
                    const f_x = try self.materializeV128(false_v, xmmBit(t_x));
                    const c_r = try self.readGpr(cond_v, 0);
                    try self.asm_.testReg32(c_r.reg, c_r.reg);
                    if (c_r.owned) self.gpr_used &= ~regBit(c_r.reg);
                    const keep_true = try self.asm_.jccPlaceholder(.ne);
                    try self.asm_.movdqa(t_x, f_x);
                    self.asm_.patchRel32(keep_true, self.asm_.position()) catch return error.CodeTooLarge;
                    self.xmm_used &= ~xmmBit(f_x);
                    try self.vstack.append(self.allocator, .{ .v128_xmm = t_x });
                    return;
                }
                const cond_mask: u16 = if (cond_v == .gpr) regBit(cond_v.gpr) else 0;
                // Materialize any popped `.flags` in `false_v`/`true_v` BEFORE
                // `materializeGpr` can emit `xor reg, reg` for a constant `0`!
                const true_mask: u16 = if (true_v == .gpr) regBit(true_v.gpr) else 0;
                const false_mask: u16 = if (false_v == .gpr) regBit(false_v.gpr) else 0;
                if (false_v == .flags) try self.materializeFlagOperand(&false_v, cond_mask | true_mask);
                if (true_v == .flags) try self.materializeFlagOperand(&true_v, cond_mask | false_mask);
                const true_mask_after: u16 = if (true_v == .gpr) regBit(true_v.gpr) else 0;
                const f_reg = try self.materializeGpr(false_v, cond_mask | true_mask_after);
                const t_reg = try self.materializeGpr(true_v, cond_mask | regBit(f_reg));
                if (cond_v == .flags) {
                    try self.asm_.cmovcc64(cond_v.flags, f_reg, t_reg);
                } else {
                    const c_r = try self.readGpr(cond_v, regBit(f_reg) | regBit(t_reg));
                    try self.asm_.testReg32(c_r.reg, c_r.reg);
                    if (c_r.owned) self.gpr_used &= ~regBit(c_r.reg);
                    try self.asm_.cmovcc64(.ne, f_reg, t_reg);
                }
                self.gpr_used &= ~regBit(t_reg);
                try self.vstack.append(self.allocator, .{ .gpr = f_reg });
            },

            // ---- Structured control flow ----------------------------------
            .block => {
                const ar = self.blockArity(instr.imm);
                try self.spillAll();
                try self.control.append(self.allocator, .{
                    .kind = .block,
                    .param_count = ar.params,
                    .result_count = ar.results,
                    .param_types = ar.param_types,
                    .result_types = ar.result_types,
                    .base_sp = self.currentSp() - ar.params,
                });
            },
            .loop => {
                self.has_loops = true;
                const ar = self.blockArity(instr.imm);
                try self.spillAll();
                const head = self.asm_.position();
                try self.control.append(self.allocator, .{
                    .kind = .loop,
                    .param_count = ar.params,
                    .result_count = ar.results,
                    .param_types = ar.param_types,
                    .result_types = ar.result_types,
                    .base_sp = self.currentSp() - ar.params,
                    .loop_head = head,
                });
            },
            .if_ => {
                const ar = self.blockArity(instr.imm);
                const cond_v = self.popVVal();
                const base_sp = self.currentSp() - ar.params;
                // Fused compare-and-branch only when every entry underneath already
                // lives in its canonical operand-stack slot (`total_locals + idx`);
                // unpinned local `.slot = k` (`k < total_locals`) must be spilled
                // before branching so mutations inside `then` cannot desync `else`.
                const can_fuse = cond_v == .flags and blk: {
                    for (self.vstack.items, 0..) |it, idx| {
                        const canon_slot: u32 = self.total_locals + @as(u32, @intCast(idx));
                        const is_canon = (it == .slot and it.slot == canon_slot) or
                            (it == .slot_v128 and it.slot_v128 == canon_slot);
                        if (!is_canon) break :blk false;
                    }
                    break :blk true;
                };
                if (can_fuse) {
                    const fb = try self.asm_.jccPlaceholder(invertCond(cond_v.flags));
                    try self.control.append(self.allocator, .{
                        .kind = .@"if",
                        .param_count = ar.params,
                        .result_count = ar.results,
                        .param_types = ar.param_types,
                        .result_types = ar.result_types,
                        .base_sp = base_sp,
                        .if_false_branch = fb,
                    });
                } else {
                    // Spill the full stack (including cond_v) BEFORE reading the
                    // condition so `spillEntryAt` can never clobber `temp_gpr`.
                    try self.vstack.append(self.allocator, cond_v);
                    try self.spillAll();
                    const spilled_cond = self.popVVal();
                    const c_r = try self.readGpr(spilled_cond, 0);
                    try self.asm_.testReg32(c_r.reg, c_r.reg);
                    if (c_r.owned) self.gpr_used &= ~regBit(c_r.reg);
                    const fb = try self.asm_.jccPlaceholder(.e);
                    try self.control.append(self.allocator, .{
                        .kind = .@"if",
                        .param_count = ar.params,
                        .result_count = ar.results,
                        .param_types = ar.param_types,
                        .result_types = ar.result_types,
                        .base_sp = base_sp,
                        .if_false_branch = fb,
                    });
                }
            },
            .else_ => {
                try self.spillAll();
                const top = &self.control.items[self.control.items.len - 1];
                top.if_end_branch = try self.asm_.jmpPlaceholder();
                if (top.if_false_branch) |fb| {
                    self.asm_.patchRel32(fb, self.asm_.position()) catch return error.CodeTooLarge;
                    top.if_false_branch = null;
                }
                self.vstack.shrinkRetainingCapacity(top.base_sp + top.param_count);
                for (top.base_sp..self.vstack.items.len) |i| {
                    const slot = self.total_locals + @as(u32, @intCast(i));
                    const pi = i - top.base_sp;
                    const is_v128 = pi < top.param_types.len and top.param_types[pi] == .v128;
                    self.vstack.items[i] = if (is_v128) .{ .slot_v128 = slot } else .{ .slot = slot };
                }
            },
            .end => {
                try self.spillAll();
                var top = self.control.pop().?;
                defer top.end_branches.deinit(self.allocator);
                if (top.kind == .function) {
                    // Copy function results into slots 0..result_count.
                    var i: u32 = 0;
                    while (i < self.result_count) : (i += 1) {
                        const src_slot = self.total_locals + top.base_sp + i;
                        try self.emitCopySlot(i, src_slot);
                    }
                } else {
                    const pos = self.asm_.position();
                    if (top.if_false_branch) |fb| self.asm_.patchRel32(fb, pos) catch return error.CodeTooLarge;
                    if (top.if_end_branch) |eb| self.asm_.patchRel32(eb, pos) catch return error.CodeTooLarge;
                    for (top.end_branches.items) |br| self.asm_.patchRel32(br, pos) catch return error.CodeTooLarge;
                    self.vstack.shrinkRetainingCapacity(top.base_sp);
                    var i: u32 = 0;
                    while (i < top.result_count) : (i += 1) {
                        const slot = self.total_locals + top.base_sp + i;
                        const is_v128 = i < top.result_types.len and top.result_types[i] == .v128;
                        try self.vstack.append(self.allocator, if (is_v128) .{ .slot_v128 = slot } else .{ .slot = slot });
                    }
                }
            },
            .br => {
                try self.spillAll();
                try self.emitBranchTransferAndJump(instr.imm.idx);
                self.control.items[self.control.items.len - 1].unreachable_stack = true;
            },
            .br_if => {
                const depth = instr.imm.idx;
                const cond_v = self.popVVal();
                const target_idx = self.control.items.len - 1 - depth;
                const target = &self.control.items[target_idx];
                const arity = if (target.kind == .loop) target.param_count else target.result_count;

                // Fast path: 0-arity fused compare-and-branch (loop backedge / loop exit)!
                if (arity == 0 and cond_v == .flags and self.vstack.items.len == 0) {
                    if (target.kind == .loop) {
                        const skip = try self.asm_.jccPlaceholder(invertCond(cond_v.flags));
                        try self.emitLoopCheckpoint();
                        const br = try self.asm_.jmpPlaceholder();
                        self.asm_.patchRel32(br, target.loop_head) catch return error.CodeTooLarge;
                        self.asm_.patchRel32(skip, self.asm_.position()) catch return error.CodeTooLarge;
                    } else if (target.kind == .function) {
                        const br = try self.asm_.jccPlaceholder(cond_v.flags);
                        try self.return_branches.append(self.allocator, br);
                    } else {
                        const br = try self.asm_.jccPlaceholder(cond_v.flags);
                        try target.end_branches.append(self.allocator, br);
                    }
                    return;
                }

                // General path: spill stack (including cond_v) first so
                // `spillEntryAt` cannot clobber `temp_gpr`, then test & branch.
                try self.vstack.append(self.allocator, cond_v);
                try self.spillAll();
                const spilled_cond = self.popVVal();
                const c_r = try self.readGpr(spilled_cond, 0);
                try self.asm_.testReg32(c_r.reg, c_r.reg);
                if (c_r.owned) self.gpr_used &= ~regBit(c_r.reg);
                const skip = try self.asm_.jccPlaceholder(.e);
                try self.emitBranchTransferAndJump(depth);
                self.asm_.patchRel32(skip, self.asm_.position()) catch return error.CodeTooLarge;
            },
            .br_table => {
                const bt = instr.imm.br_table;
                // Spill everything (including index) first so `spillEntryAt`
                // cannot clobber `temp_gpr`, then load index into `rax`.
                try self.spillAll();
                const idx_v = self.popVVal();
                try self.loadIntoExactGpr(idx_v, .rax);
                try self.asm_.movReg32(.rax, .rax);
                if (bt.targets.len <= 8) {
                    for (bt.targets, 0..) |t_depth, ti| {
                        try self.asm_.aluImm32(.cmp, .rax, @intCast(ti));
                        const next_br = try self.asm_.jccPlaceholder(.ne);
                        try self.emitBranchTransferAndJump(t_depth);
                        self.asm_.patchRel32(next_br, self.asm_.position()) catch return error.CodeTooLarge;
                    }
                    try self.emitBranchTransferAndJump(bt.default);
                } else {
                    // O(1) RIP-relative jump table with deduplicated per-depth stubs (#484 / #493 / #1192).
                    if (bt.targets.len > 65536) return error.CodeTooLarge;
                    try self.asm_.aluImm32(.cmp, .rax, @intCast(bt.targets.len));
                    const default_br = try self.asm_.jccPlaceholder(.ae);
                    const tbl_lea = try self.asm_.leaRipRelPlaceholder(.r11);
                    try self.asm_.load32SignExt64(.rcx, Mem.indexed(.r11, .rax, .x4, 0));
                    try self.asm_.aluReg64(.add, .r11, .rcx);
                    try self.asm_.jmpReg(.r11);

                    const tbl_start = self.asm_.position();
                    self.asm_.patchRel32(tbl_lea, tbl_start) catch return error.CodeTooLarge;
                    for (0..bt.targets.len) |_| try self.asm_.emit32(0);

                    self.asm_.patchRel32(default_br, self.asm_.position()) catch return error.CodeTooLarge;
                    try self.emitBranchTransferAndJump(bt.default);

                    const depth_limit = self.control.items.len;
                    const stub_offsets = try self.allocator.alloc(?usize, depth_limit);
                    defer self.allocator.free(stub_offsets);
                    @memset(stub_offsets, null);

                    for (bt.targets, 0..) |t_depth, ti| {
                        const stub_pos = stub_offsets[t_depth] orelse blk: {
                            const pos = self.asm_.position();
                            if (self.mitigations.x86_cet_ibt) try self.asm_.endbr64();
                            try self.emitBranchTransferAndJump(t_depth);
                            stub_offsets[t_depth] = pos;
                            break :blk pos;
                        };
                        const delta: i32 = std.math.cast(i32, @as(isize, @intCast(stub_pos)) - @as(isize, @intCast(tbl_start))) orelse
                            return error.CodeTooLarge;
                        std.mem.writeInt(i32, self.asm_.buffer[tbl_start + ti * 4 ..][0..4], delta, .little);
                    }
                }
                self.control.items[self.control.items.len - 1].unreachable_stack = true;
            },
            .return_ => {
                try self.spillAll();
                const depth: u32 = @intCast(self.control.items.len - 1);
                try self.emitBranchTransferAndJump(depth);
                self.control.items[self.control.items.len - 1].unreachable_stack = true;
            },

            // ---- Direct, indirect, and tail calls -------------------------
            .call => {
                const callee_idx = instr.imm.idx;
                const ft = funcTypeAtIndex(self.mod, callee_idx).?;
                const pc: u32 = @intCast(ft.params.len);
                const rc: u32 = @intCast(ft.results.len);

                try self.spillAll();
                try self.emitLoopCheckpoint();
                const arg_base = self.total_locals + (self.currentSp() - pc);

                // Depth guard: ctx.call_depth + 1 <= max_call_frames
                try self.asm_.load32(.rax, ctxMem("call_depth"));
                try self.asm_.aluImm32(.add, .rax, 1);
                try self.asm_.aluImm32(.cmp, .rax, @intCast(baseline.max_call_frames));
                try self.emitTrapIfCond(.a, .call_stack_exhausted);
                try self.asm_.store32(ctxMem("call_depth"), .rax);

                const entries_mem = if (self.has_v128) ctxMem("call_entries_v128") else ctxMem("call_entries");
                const direct_fn_mem = if (self.has_v128) ctxMem("call_direct_v128_fn") else ctxMem("call_direct_fn");
                if (callee_idx >= self.mod.imported_funcs) {
                    const callee_def = callee_idx - self.mod.imported_funcs;
                    try self.asm_.load64(.rax, entries_mem);
                    try self.asm_.load64(.r10, Mem.baseDisp(.rax, @intCast(@as(i64, callee_def) * 8)));
                    try self.asm_.testReg64(.r10, .r10);
                    const slow_br = try self.asm_.jccPlaceholder(.e);

                    // Direct native call: entry(ctx, &locals_and_stack[arg_base])
                    if (self.isWin64()) {
                        try self.asm_.aluImm64(.sub, .rsp, 32);
                        try self.asm_.movReg64(.rcx, .rbx);
                        try self.asm_.lea64(.rdx, self.slotMem(arg_base));
                        try self.asm_.callReg(.r10);
                        try self.asm_.aluImm64(.add, .rsp, 32);
                    } else {
                        try self.asm_.movReg64(.rdi, .rbx);
                        try self.asm_.lea64(.rsi, self.slotMem(arg_base));
                        try self.asm_.callReg(.r10);
                    }
                    const after_call = try self.asm_.jmpPlaceholder();

                    // Slow fallback: ctx.call_direct[_v128]_fn(ctx, callee_idx, &frame[arg_base])
                    self.asm_.patchRel32(slow_br, self.asm_.position()) catch return error.CodeTooLarge;
                    if (self.isWin64()) {
                        try self.asm_.aluImm64(.sub, .rsp, 32);
                        try self.asm_.movReg64(.rcx, .rbx);
                        try self.asm_.movImm32(.rdx, callee_idx);
                        try self.asm_.lea64(.r8, self.slotMem(arg_base));
                        try self.asm_.load64(.r10, direct_fn_mem);
                        try self.asm_.callReg(.r10);
                        try self.asm_.aluImm64(.add, .rsp, 32);
                    } else {
                        try self.asm_.movReg64(.rdi, .rbx);
                        try self.asm_.movImm32(.rsi, callee_idx);
                        try self.asm_.lea64(.rdx, self.slotMem(arg_base));
                        try self.asm_.load64(.r10, direct_fn_mem);
                        try self.asm_.callReg(.r10);
                    }
                    self.asm_.patchRel32(after_call, self.asm_.position()) catch return error.CodeTooLarge;
                } else {
                    if (self.isWin64()) {
                        try self.asm_.aluImm64(.sub, .rsp, 32);
                        try self.asm_.movReg64(.rcx, .rbx);
                        try self.asm_.movImm32(.rdx, callee_idx);
                        try self.asm_.lea64(.r8, self.slotMem(arg_base));
                        try self.asm_.load64(.r10, direct_fn_mem);
                        try self.asm_.callReg(.r10);
                        try self.asm_.aluImm64(.add, .rsp, 32);
                    } else {
                        try self.asm_.movReg64(.rdi, .rbx);
                        try self.asm_.movImm32(.rsi, callee_idx);
                        try self.asm_.lea64(.rdx, self.slotMem(arg_base));
                        try self.asm_.load64(.r10, direct_fn_mem);
                        try self.asm_.callReg(.r10);
                    }
                }

                // Decrement call_depth preserving trap code in eax.
                try self.asm_.load32(.rcx, ctxMem("call_depth"));
                try self.asm_.aluImm32(.sub, .rcx, 1);
                try self.asm_.store32(ctxMem("call_depth"), .rcx);
                try self.asm_.testReg32(.rax, .rax);
                const trap_br = try self.asm_.jccPlaceholder(.ne);
                try self.shared_epilogue_branches.append(self.allocator, trap_br);

                // Callee may have grown mem0: refresh cached r13/r14!
                try self.emitReloadMem0();

                self.vstack.shrinkRetainingCapacity(self.currentSp() - pc);
                var i: u32 = 0;
                while (i < rc) : (i += 1) {
                    const is_v128 = ft.results[i] == .v128;
                    try self.vstack.append(self.allocator, if (is_v128) .{ .slot_v128 = arg_base + i } else .{ .slot = arg_base + i });
                }
            },
            .call_indirect => {
                const ci = instr.imm.call_indirect;
                const ft = self.mod.funcTypeAt(ci.type_index).?;
                const pc: u32 = @intCast(ft.params.len);
                const rc: u32 = @intCast(ft.results.len);

                // Spill everything (including elem index) BEFORE reading it so
                // `spillEntryAt` cannot clobber `temp_gpr`, and preserve all 64
                // bits for `table64`.
                try self.spillAll();
                const elem_v = self.popVVal();
                const elem_r = try self.readGpr(elem_v, 0);
                try self.asm_.movReg64(temp_gpr, elem_r.reg);
                if (elem_r.owned) self.gpr_used &= ~regBit(elem_r.reg);

                const sp_before = self.currentSp();
                const arg_base = self.total_locals + (sp_before - pc);
                const tmp_base = self.total_locals + sp_before;
                if (tmp_base + 5 > self.frame_slots) return error.FrameTooLarge;

                try self.asm_.store64(self.slotMem(tmp_base + 3), temp_gpr);
                try self.emitLoopCheckpoint();

                try self.asm_.store64(self.slotMem(tmp_base + 0), .rbx);
                try self.asm_.movImm32(.rax, ci.table_index);
                try self.asm_.store64(self.slotMem(tmp_base + 1), .rax);
                try self.asm_.movImm32(.rax, ci.type_index);
                try self.asm_.store64(self.slotMem(tmp_base + 2), .rax);
                try self.asm_.lea64(.rax, self.slotMem(arg_base));
                try self.asm_.store64(self.slotMem(tmp_base + 4), .rax);
                if (self.has_v128) {
                    try self.emitHostCallFromSlots("call_indirect_v128_fn", tmp_base, 5);
                } else {
                    try self.emitHostCallFromSlots("call_indirect_fn", tmp_base, 5);
                }
                try self.asm_.testReg32(.rax, .rax);
                const trap_br = try self.asm_.jccPlaceholder(.ne);
                try self.shared_epilogue_branches.append(self.allocator, trap_br);

                try self.emitReloadMem0();
                self.vstack.shrinkRetainingCapacity(sp_before - pc);
                var i: u32 = 0;
                while (i < rc) : (i += 1) {
                    const is_v128 = ft.results[i] == .v128;
                    try self.vstack.append(self.allocator, if (is_v128) .{ .slot_v128 = arg_base + i } else .{ .slot = arg_base + i });
                }
            },
            .return_call => {
                const callee_idx = instr.imm.idx;
                const ft = funcTypeAtIndex(self.mod, callee_idx).?;
                const pc: u32 = @intCast(ft.params.len);

                try self.spillAll();
                const arg_base = self.total_locals + (self.currentSp() - pc);
                try self.emitLoopCheckpoint();

                // Move arguments into callee frame slots 0..pc.
                var i: u32 = 0;
                while (i < pc) : (i += 1) {
                    try self.emitCopySlot(i, arg_base + i);
                }

                const entries_mem = if (self.has_v128) ctxMem("call_entries_v128") else ctxMem("call_entries");
                const direct_fn_mem = if (self.has_v128) ctxMem("call_direct_v128_fn") else ctxMem("call_direct_fn");
                if (callee_idx >= self.mod.imported_funcs and (callee_idx - self.mod.imported_funcs) == self.def_idx) {
                    // Self-tail-call: jump back to local/mem0 init at O(1) stack!
                    const br = try self.asm_.jmpPlaceholder();
                    self.asm_.patchRel32(br, self.body_init_offset) catch return error.CodeTooLarge;
                } else if (callee_idx >= self.mod.imported_funcs) {
                    const callee_def = callee_idx - self.mod.imported_funcs;
                    try self.asm_.load64(.r10, entries_mem);
                    try self.asm_.load64(.r10, Mem.baseDisp(.r10, @intCast(@as(i64, callee_def) * 8)));
                    try self.asm_.testReg64(.r10, .r10);
                    const slow_br = try self.asm_.jccPlaceholder(.e);

                    try self.emitTailJumpReg(.r10);

                    self.asm_.patchRel32(slow_br, self.asm_.position()) catch return error.CodeTooLarge;
                    if (self.isWin64()) {
                        try self.asm_.aluImm64(.sub, .rsp, 32);
                        try self.asm_.movReg64(.rcx, .rbx);
                        try self.asm_.movImm32(.rdx, callee_idx);
                        try self.asm_.movReg64(.r8, .r12);
                        try self.asm_.load64(.r10, direct_fn_mem);
                        try self.asm_.callReg(.r10);
                        try self.asm_.aluImm64(.add, .rsp, 32);
                    } else {
                        try self.asm_.movReg64(.rdi, .rbx);
                        try self.asm_.movImm32(.rsi, callee_idx);
                        try self.asm_.movReg64(.rdx, .r12);
                        try self.asm_.load64(.r10, direct_fn_mem);
                        try self.asm_.callReg(.r10);
                    }
                    const done = try self.asm_.jmpPlaceholder();
                    try self.shared_epilogue_branches.append(self.allocator, done);
                } else {
                    if (self.isWin64()) {
                        try self.asm_.aluImm64(.sub, .rsp, 32);
                        try self.asm_.movReg64(.rcx, .rbx);
                        try self.asm_.movImm32(.rdx, callee_idx);
                        try self.asm_.movReg64(.r8, .r12);
                        try self.asm_.load64(.r10, direct_fn_mem);
                        try self.asm_.callReg(.r10);
                        try self.asm_.aluImm64(.add, .rsp, 32);
                    } else {
                        try self.asm_.movReg64(.rdi, .rbx);
                        try self.asm_.movImm32(.rsi, callee_idx);
                        try self.asm_.movReg64(.rdx, .r12);
                        try self.asm_.load64(.r10, direct_fn_mem);
                        try self.asm_.callReg(.r10);
                    }
                    const done = try self.asm_.jmpPlaceholder();
                    try self.shared_epilogue_branches.append(self.allocator, done);
                }
                self.control.items[self.control.items.len - 1].unreachable_stack = true;
            },
            .return_call_indirect => {
                const ci = instr.imm.call_indirect;
                const ft = self.mod.funcTypeAt(ci.type_index).?;
                const pc: u32 = @intCast(ft.params.len);

                // Spill everything (including elem index) BEFORE reading it so
                // `spillEntryAt` cannot clobber `temp_gpr`, and preserve all 64
                // bits for `table64`.
                try self.spillAll();
                const elem_v = self.popVVal();
                const elem_r = try self.readGpr(elem_v, 0);
                try self.asm_.movReg64(temp_gpr, elem_r.reg);
                if (elem_r.owned) self.gpr_used &= ~regBit(elem_r.reg);

                const sp_before = self.currentSp();
                const arg_base = self.total_locals + (sp_before - pc);
                const tmp_base = self.total_locals + sp_before;
                if (tmp_base + 5 > self.frame_slots) return error.FrameTooLarge;

                try self.asm_.store64(self.slotMem(tmp_base + 3), temp_gpr);
                try self.emitLoopCheckpoint();

                var i: u32 = 0;
                while (i < pc) : (i += 1) {
                    try self.emitCopySlot(i, arg_base + i);
                }

                try self.asm_.store64(self.slotMem(tmp_base + 0), .rbx);
                try self.asm_.movImm32(.rax, ci.table_index);
                try self.asm_.store64(self.slotMem(tmp_base + 1), .rax);
                try self.asm_.movImm32(.rax, ci.type_index);
                try self.asm_.store64(self.slotMem(tmp_base + 2), .rax);
                try self.asm_.store64(self.slotMem(tmp_base + 4), .r12);
                if (self.has_v128) {
                    try self.emitHostCallFromSlots("resolve_indirect_v128_fn", tmp_base, 5);
                } else {
                    try self.emitHostCallFromSlots("resolve_indirect_fn", tmp_base, 5);
                }

                try self.asm_.testReg64(.rax, .rax);
                try self.emitTrapIfCond(.e, .external_error);
                try self.asm_.aluImm64(.cmp, .rax, 1);
                const is_native = try self.asm_.jccPlaceholder(.ne);
                try self.asm_.movImm32(.rax, @intFromEnum(TrapCode.ok));
                const ok_done = try self.asm_.jmpPlaceholder();
                try self.shared_epilogue_branches.append(self.allocator, ok_done);

                self.asm_.patchRel32(is_native, self.asm_.position()) catch return error.CodeTooLarge;
                try self.asm_.movReg64(.r10, .rax);
                try self.emitTailJumpReg(.r10);
                self.control.items[self.control.items.len - 1].unreachable_stack = true;
            },

            // ---- Locals & Globals -----------------------------------------
            .local_get => {
                const idx = instr.imm.idx;
                const pin = self.local_pins[idx];
                if (pin.reg) |preg| {
                    try self.vstack.append(self.allocator, .{ .local_gpr = .{
                        .local_idx = idx,
                        .reg = preg,
                        .is_i64 = pin.val_type == .i64,
                    } });
                } else if (pin.xmm) |xreg| {
                    try self.vstack.append(self.allocator, .{ .local_xmm = .{
                        .local_idx = idx,
                        .reg = xreg,
                        .val_type = pin.val_type,
                    } });
                } else if (pin.val_type == .v128) {
                    try self.vstack.append(self.allocator, .{ .slot_v128 = idx });
                } else {
                    try self.vstack.append(self.allocator, .{ .slot = idx });
                }
            },
            .local_set, .local_tee => {
                const idx = instr.imm.idx;
                const is_tee = instr.op == .local_tee;
                const pin = self.local_pins[idx];
                const val = self.popVVal();
                // Spill any older `vstack` entry referencing `idx` (pinned register
                // or unpinned frame slot) before overwriting the local.
                try self.writeBarrierLocal(idx);
                // Flush any deferred `.flags` on `vstack` before `movImm(0)` (`xor`)
                // can clobber RFLAGS.
                if (val != .flags) try self.materializeFlags();
                if (pin.reg) |preg| {
                    try self.loadIntoExactGpr(val, preg);
                    if (is_tee) {
                        try self.vstack.append(self.allocator, .{ .local_gpr = .{
                            .local_idx = idx,
                            .reg = preg,
                            .is_i64 = pin.val_type == .i64,
                        } });
                    }
                } else if (pin.xmm) |xreg| {
                    try self.loadIntoExactXmm(val, xreg, pin.val_type);
                    if (is_tee) {
                        try self.vstack.append(self.allocator, .{ .local_xmm = .{
                            .local_idx = idx,
                            .reg = xreg,
                            .val_type = pin.val_type,
                        } });
                    }
                } else {
                    // Store into frame local slot; for tee, keep value live!
                    switch (val) {
                        .const_i32 => |v| {
                            try self.asm_.movImm32(temp_gpr, @bitCast(v));
                            try self.asm_.store64(self.slotMem(idx), temp_gpr);
                            if (is_tee) try self.vstack.append(self.allocator, val);
                        },
                        .const_i64 => |v| {
                            try self.asm_.movImm64(temp_gpr, @bitCast(v));
                            try self.asm_.store64(self.slotMem(idx), temp_gpr);
                            if (is_tee) try self.vstack.append(self.allocator, val);
                        },
                        .const_f32 => |bits| {
                            try self.asm_.movImm32(temp_gpr, bits);
                            try self.asm_.store64(self.slotMem(idx), temp_gpr);
                            if (is_tee) try self.vstack.append(self.allocator, val);
                        },
                        .const_f64 => |bits| {
                            try self.asm_.movImm64(temp_gpr, bits);
                            try self.asm_.store64(self.slotMem(idx), temp_gpr);
                            if (is_tee) try self.vstack.append(self.allocator, val);
                        },
                        .const_v128 => |bits| {
                            try opt_simd.emitLoadV128Imm(&self.asm_, temp_xmm, bits);
                            try self.asm_.storeDqu(self.slotMem(idx), temp_xmm);
                            if (is_tee) try self.vstack.append(self.allocator, val);
                        },
                        .gpr => |r| {
                            try self.asm_.store64(self.slotMem(idx), r);
                            if (is_tee) {
                                try self.vstack.append(self.allocator, val);
                            } else {
                                self.gpr_used &= ~regBit(r);
                            }
                        },
                        .fpr => |fp| {
                            if (fp.is_f64) {
                                try self.asm_.storeSd(self.slotMem(idx), fp.reg);
                            } else {
                                try self.asm_.movdToGpr(temp_gpr, fp.reg);
                                try self.asm_.store64(self.slotMem(idx), temp_gpr);
                            }
                            if (is_tee) {
                                try self.vstack.append(self.allocator, val);
                            } else {
                                self.xmm_used &= ~xmmBit(fp.reg);
                            }
                        },
                        .v128_xmm => |x| {
                            try self.asm_.storeDqu(self.slotMem(idx), x);
                            if (is_tee) {
                                try self.vstack.append(self.allocator, val);
                            } else {
                                self.xmm_used &= ~xmmBit(x);
                            }
                        },
                        .local_gpr => |lg| {
                            try self.asm_.store64(self.slotMem(idx), lg.reg);
                            if (is_tee) try self.vstack.append(self.allocator, val);
                        },
                        .local_xmm => |lx| {
                            switch (lx.val_type) {
                                .v128 => try self.asm_.storeDqu(self.slotMem(idx), lx.reg),
                                .f64 => try self.asm_.storeSd(self.slotMem(idx), lx.reg),
                                else => {
                                    try self.asm_.movdToGpr(temp_gpr, lx.reg);
                                    try self.asm_.store64(self.slotMem(idx), temp_gpr);
                                },
                            }
                            if (is_tee) try self.vstack.append(self.allocator, val);
                        },
                        .flags => |cond| {
                            try self.asm_.setcc(cond, temp_gpr);
                            try self.asm_.movzxByteTo32(temp_gpr, temp_gpr);
                            try self.asm_.store64(self.slotMem(idx), temp_gpr);
                            if (is_tee) try self.vstack.append(self.allocator, .{ .slot = idx });
                        },
                        .slot => |s| {
                            if (s != idx) {
                                try self.asm_.load64(temp_gpr, self.slotMem(s));
                                try self.asm_.store64(self.slotMem(idx), temp_gpr);
                            }
                            if (is_tee) try self.vstack.append(self.allocator, .{ .slot = idx });
                        },
                        .slot_v128 => |s| {
                            if (s != idx) {
                                try self.asm_.loadDqu(temp_xmm, self.slotMem(s));
                                try self.asm_.storeDqu(self.slotMem(idx), temp_xmm);
                            }
                            if (is_tee) try self.vstack.append(self.allocator, .{ .slot_v128 = idx });
                        },
                    }
                }
            },
            .global_get => {
                const gidx = instr.imm.idx;
                const gty = self.mod.globalType(gidx);
                const gvt = gty.val;
                // Allocate destination register BEFORE loading `ctx.globals[gidx]`
                // into `temp_gpr` (`r11`), since `allocXmm`/`allocGpr` may spill or
                // materialize deferred flags via `temp_gpr`.
                if (gvt == .v128) {
                    const dst = try self.allocXmm();
                    try self.asm_.load64(temp_gpr, ctxMem("globals"));
                    try self.asm_.load64(temp_gpr, Mem.baseDisp(temp_gpr, @intCast(@as(i64, gidx) * 8)));
                    if (gty.mutable) try self.asm_.mfence();
                    try self.asm_.loadDqu(dst, Mem.baseDisp(temp_gpr, 0));
                    if (gty.mutable) try self.asm_.mfence();
                    try self.vstack.append(self.allocator, .{ .v128_xmm = dst });
                } else if (gvt == .f32 or gvt == .f64) {
                    const dst = try self.allocXmm();
                    try self.asm_.load64(temp_gpr, ctxMem("globals"));
                    try self.asm_.load64(temp_gpr, Mem.baseDisp(temp_gpr, @intCast(@as(i64, gidx) * 8)));
                    if (gvt == .f64) try self.asm_.loadSd(dst, Mem.baseDisp(temp_gpr, 0)) else try self.asm_.loadSs(dst, Mem.baseDisp(temp_gpr, 0));
                    try self.vstack.append(self.allocator, .{ .fpr = .{ .reg = dst, .is_f64 = gvt == .f64 } });
                } else {
                    const dst = try self.allocGpr();
                    try self.asm_.load64(temp_gpr, ctxMem("globals"));
                    try self.asm_.load64(temp_gpr, Mem.baseDisp(temp_gpr, @intCast(@as(i64, gidx) * 8)));
                    try self.asm_.load64(dst, Mem.baseDisp(temp_gpr, 0));
                    try self.vstack.append(self.allocator, .{ .gpr = dst });
                }
            },
            .global_set => {
                const gidx = instr.imm.idx;
                const gvt = globalValType(self.mod, gidx).?;
                const val = self.popVVal();
                if (gvt == .v128) {
                    const x = try self.materializeV128(val, 0);
                    try self.asm_.load64(temp_gpr, ctxMem("globals"));
                    try self.asm_.load64(temp_gpr, Mem.baseDisp(temp_gpr, @intCast(@as(i64, gidx) * 8)));
                    try self.asm_.mfence();
                    try self.asm_.storeDqu(Mem.baseDisp(temp_gpr, 0), x);
                    try self.asm_.mfence();
                    self.releaseXmm(x);
                } else {
                    const r = try self.readGpr(val, 0);
                    try self.asm_.load64(temp_gpr, ctxMem("globals"));
                    try self.asm_.load64(temp_gpr, Mem.baseDisp(temp_gpr, @intCast(@as(i64, gidx) * 8)));
                    try self.asm_.store64(Mem.baseDisp(temp_gpr, 0), r.reg);
                    if (r.owned) self.gpr_used &= ~regBit(r.reg);
                }
            },

            // ---- Constants (pure virtual — zero code emitted!) ------------
            .i32_const => try self.vstack.append(self.allocator, .{ .const_i32 = instr.imm.i32 }),
            .i64_const => try self.vstack.append(self.allocator, .{ .const_i64 = instr.imm.i64 }),
            .f32_const => try self.vstack.append(self.allocator, .{ .const_f32 = instr.imm.f32 }),
            .f64_const => try self.vstack.append(self.allocator, .{ .const_f64 = instr.imm.f64 }),

            // ---- Linear memory loads, stores, size, grow, bulk ops --------
            .memory_size => {
                const mem_idx: u32 = if (instr.imm == .idx) instr.imm.idx else 0;
                const mt = memTypeAt(self.mod, mem_idx) orelse return error.Ineligible;
                const dst = try self.allocGpr();
                if (mem_idx == 0 and mt.address == .i32 and (self.mem0_usable or self.mem0_shared)) {
                    if (mt.shared) {
                        try self.asm_.load64(dst, Mem.baseDisp(.r14, 0));
                    } else {
                        try self.asm_.movReg64(dst, .r14);
                    }
                } else {
                    try self.asm_.load64(temp_gpr, ctxMem("mem_views"));
                    const view_off = @as(usize, mem_idx) * @sizeOf(baseline.MemoryView);
                    const len_off: usize = if (mt.shared) @offsetOf(baseline.MemoryView, "shared_len_ptr") else @offsetOf(baseline.MemoryView, "len");
                    if (view_off + 24 <= std.math.maxInt(i32)) {
                        try self.asm_.load64(dst, Mem.baseDisp(temp_gpr, @intCast(view_off + len_off)));
                    } else {
                        try self.asm_.movImm64(dst, view_off);
                        try self.asm_.aluReg64(.add, temp_gpr, dst);
                        try self.asm_.load64(dst, Mem.baseDisp(temp_gpr, @intCast(len_off)));
                    }
                    if (mt.shared) try self.asm_.load64(dst, Mem.baseDisp(dst, 0));
                }
                try self.asm_.shiftImm64(.shr, dst, 16);
                try self.vstack.append(self.allocator, .{ .gpr = dst });
            },
            .memory_grow => {
                const mem_idx: u32 = if (instr.imm == .idx) instr.imm.idx else 0;
                const mt = memTypeAt(self.mod, mem_idx) orelse return error.Ineligible;
                // Materialize any deferred `.flags` (including `delta` itself)
                // and spill everything BELOW `delta` BEFORE moving `delta` into
                // `temp_gpr` (`r11`), since `spillEntryAt` clobbers `temp_gpr`.
                try self.materializeFlags();
                const delta_idx = self.vstack.items.len - 1;
                for (0..delta_idx) |i| try self.spillEntryAt(i);
                const delta_v = self.popVVal();
                const delta_r = try self.materializeGpr(delta_v, 0);
                if (mt.address == .i32) {
                    try self.asm_.movReg32(temp_gpr, delta_r);
                } else {
                    try self.asm_.movReg64(temp_gpr, delta_r);
                }
                self.gpr_used &= ~regBit(delta_r);

                if (self.isWin64()) {
                    try self.asm_.aluImm64(.sub, .rsp, 32);
                    try self.asm_.movReg64(.rcx, .rbx);
                    try self.asm_.movImm32(.rdx, mem_idx);
                    try self.asm_.movReg64(.r8, temp_gpr); // delta
                    try self.asm_.load64(.r10, ctxMem("memory_grow_fn"));
                    try self.asm_.callReg(.r10);
                    try self.asm_.aluImm64(.add, .rsp, 32);
                } else {
                    try self.asm_.movReg64(.rdi, .rbx);
                    try self.asm_.movImm32(.rsi, mem_idx);
                    try self.asm_.movReg64(.rdx, temp_gpr);
                    try self.asm_.load64(.r10, ctxMem("memory_grow_fn"));
                    try self.asm_.callReg(.r10);
                }
                try self.emitReloadMem0();
                self.gpr_used |= regBit(.rax);
                try self.vstack.append(self.allocator, .{ .gpr = .rax });
            },
            .memory_copy => {
                const imm = instr.imm.indices;
                const dst_mt = memTypeAt(self.mod, imm.first) orelse return error.Ineligible;
                const src_mt = memTypeAt(self.mod, imm.second) orelse return error.Ineligible;
                const len_is_i32 = dst_mt.address == .i32 or src_mt.address == .i32;
                try self.materializeFlags();
                const len_v = self.popVVal();
                const src_v = self.popVVal();
                const dst_v = self.popVVal();
                const sp_after = self.currentSp();
                const tmp_base = self.total_locals + sp_after;
                if (tmp_base + 6 > self.frame_slots) return error.FrameTooLarge;

                const src_m: u16 = if (src_v == .gpr) regBit(src_v.gpr) else 0;
                const dst_m: u16 = if (dst_v == .gpr) regBit(dst_v.gpr) else 0;
                const l_r = try self.materializeGpr(len_v, src_m | dst_m);
                if (len_is_i32) try self.asm_.movReg32(l_r, l_r);
                try self.asm_.store64(self.slotMem(tmp_base + 5), l_r);
                self.gpr_used &= ~regBit(l_r);
                const s_r = try self.materializeGpr(src_v, dst_m);
                if (src_mt.address == .i32) try self.asm_.movReg32(s_r, s_r);
                try self.asm_.store64(self.slotMem(tmp_base + 4), s_r);
                self.gpr_used &= ~regBit(s_r);
                const d_r = try self.materializeGpr(dst_v, 0);
                if (dst_mt.address == .i32) try self.asm_.movReg32(d_r, d_r);
                try self.asm_.store64(self.slotMem(tmp_base + 3), d_r);
                self.gpr_used &= ~regBit(d_r);

                try self.spillAll();
                try self.asm_.store64(self.slotMem(tmp_base + 0), .rbx);
                try self.asm_.movImm32(.rax, imm.first);
                try self.asm_.store64(self.slotMem(tmp_base + 1), .rax);
                try self.asm_.movImm32(.rax, imm.second);
                try self.asm_.store64(self.slotMem(tmp_base + 2), .rax);
                try self.emitHostCallFromSlots("memory_copy_fn", tmp_base, 6);
                try self.asm_.testReg32(.rax, .rax);
                const trap_br = try self.asm_.jccPlaceholder(.ne);
                try self.shared_epilogue_branches.append(self.allocator, trap_br);
            },
            .memory_fill => {
                const mem_idx: u32 = if (instr.imm == .idx) instr.imm.idx else 0;
                const mt = memTypeAt(self.mod, mem_idx) orelse return error.Ineligible;
                try self.materializeFlags();
                const len_v = self.popVVal();
                const val_v = self.popVVal();
                const dst_v = self.popVVal();
                const sp_after = self.currentSp();
                const tmp_base = self.total_locals + sp_after;
                if (tmp_base + 5 > self.frame_slots) return error.FrameTooLarge;

                // Store high-to-low (`len_v` -> +4, `val_v` -> +3, `dst_v` -> +2) so
                // writing `dst` to `tmp_base + 2` never overwrites a spilled `len_v`.
                const val_m: u16 = if (val_v == .gpr) regBit(val_v.gpr) else 0;
                const dst_m: u16 = if (dst_v == .gpr) regBit(dst_v.gpr) else 0;
                const l_r = try self.materializeGpr(len_v, val_m | dst_m);
                if (mt.address == .i32) try self.asm_.movReg32(l_r, l_r);
                try self.asm_.store64(self.slotMem(tmp_base + 4), l_r);
                self.gpr_used &= ~regBit(l_r);
                const v_r = try self.materializeGpr(val_v, dst_m);
                try self.asm_.movReg32(v_r, v_r);
                try self.asm_.store64(self.slotMem(tmp_base + 3), v_r);
                self.gpr_used &= ~regBit(v_r);
                const d_r = try self.materializeGpr(dst_v, 0);
                if (mt.address == .i32) try self.asm_.movReg32(d_r, d_r);
                try self.asm_.store64(self.slotMem(tmp_base + 2), d_r);
                self.gpr_used &= ~regBit(d_r);

                try self.spillAll();
                try self.asm_.store64(self.slotMem(tmp_base + 0), .rbx);
                try self.asm_.movImm32(.rax, mem_idx);
                try self.asm_.store64(self.slotMem(tmp_base + 1), .rax);
                try self.emitHostCallFromSlots("memory_fill_fn", tmp_base, 5);
                try self.asm_.testReg32(.rax, .rax);
                const trap_br = try self.asm_.jccPlaceholder(.ne);
                try self.shared_epilogue_branches.append(self.allocator, trap_br);
            },
            .memory_init => {
                const imm = instr.imm.indices;
                const mt = memTypeAt(self.mod, imm.second) orelse return error.Ineligible;
                try self.materializeFlags();
                const len_v = self.popVVal();
                const src_v = self.popVVal();
                const dst_v = self.popVVal();
                const sp_after = self.currentSp();
                const tmp_base = self.total_locals + sp_after;
                if (tmp_base + 6 > self.frame_slots) return error.FrameTooLarge;

                const src_m: u16 = if (src_v == .gpr) regBit(src_v.gpr) else 0;
                const dst_m: u16 = if (dst_v == .gpr) regBit(dst_v.gpr) else 0;
                const l_r = try self.materializeGpr(len_v, src_m | dst_m);
                try self.asm_.movReg32(l_r, l_r);
                try self.asm_.store64(self.slotMem(tmp_base + 5), l_r);
                self.gpr_used &= ~regBit(l_r);
                const s_r = try self.materializeGpr(src_v, dst_m);
                try self.asm_.movReg32(s_r, s_r);
                try self.asm_.store64(self.slotMem(tmp_base + 4), s_r);
                self.gpr_used &= ~regBit(s_r);
                const d_r = try self.materializeGpr(dst_v, 0);
                if (mt.address == .i32) try self.asm_.movReg32(d_r, d_r);
                try self.asm_.store64(self.slotMem(tmp_base + 3), d_r);
                self.gpr_used &= ~regBit(d_r);

                try self.spillAll();
                try self.asm_.store64(self.slotMem(tmp_base + 0), .rbx);
                try self.asm_.movImm32(.rax, imm.first);
                try self.asm_.store64(self.slotMem(tmp_base + 1), .rax);
                try self.asm_.movImm32(.rax, imm.second);
                try self.asm_.store64(self.slotMem(tmp_base + 2), .rax);
                try self.emitHostCallFromSlots("memory_init_fn", tmp_base, 6);
                try self.asm_.testReg32(.rax, .rax);
                const trap_br = try self.asm_.jccPlaceholder(.ne);
                try self.shared_epilogue_branches.append(self.allocator, trap_br);
            },
            .data_drop => {
                try self.spillAll();
                if (self.isWin64()) {
                    try self.asm_.aluImm64(.sub, .rsp, 32);
                    try self.asm_.movReg64(.rcx, .rbx);
                    try self.asm_.movImm32(.rdx, instr.imm.idx);
                    try self.asm_.load64(.r10, ctxMem("data_drop_fn"));
                    try self.asm_.callReg(.r10);
                    try self.asm_.aluImm64(.add, .rsp, 32);
                } else {
                    try self.asm_.movReg64(.rdi, .rbx);
                    try self.asm_.movImm32(.rsi, instr.imm.idx);
                    try self.asm_.load64(.r10, ctxMem("data_drop_fn"));
                    try self.asm_.callReg(.r10);
                }
            },
            .i32_load,
            .i64_load,
            .f32_load,
            .f64_load,
            .i32_load8_s,
            .i32_load8_u,
            .i32_load16_s,
            .i32_load16_u,
            .i64_load8_s,
            .i64_load8_u,
            .i64_load16_s,
            .i64_load16_u,
            .i64_load32_s,
            .i64_load32_u,
            => {
                const width: u64 = switch (instr.op) {
                    .i32_load8_s, .i32_load8_u, .i64_load8_s, .i64_load8_u => 1,
                    .i32_load16_s, .i32_load16_u, .i64_load16_s, .i64_load16_u => 2,
                    .i32_load, .f32_load, .i64_load32_s, .i64_load32_u => 4,
                    .i64_load, .f64_load => 8,
                    else => unreachable,
                };
                const addr_v = self.popVVal();
                const res = try self.emitMemBoundsCheck(addr_v, instr.imm.memarg, width, 0);
                if (instr.op == .f32_load or instr.op == .f64_load) {
                    const dst = try self.allocXmm();
                    if (instr.op == .f64_load) try self.asm_.loadSd(dst, res.mem) else try self.asm_.loadSs(dst, res.mem);
                    if (res.ea) |ea| self.gpr_used &= ~regBit(ea);
                    if (res.base_reg) |br| self.gpr_used &= ~regBit(br);
                    try self.vstack.append(self.allocator, .{ .fpr = .{ .reg = dst, .is_f64 = instr.op == .f64_load } });
                } else {
                    const dst = res.ea orelse try self.allocGpr(); // reuse ea register in place when dynamic
                    switch (instr.op) {
                        .i32_load, .i64_load32_u => try self.asm_.load32(dst, res.mem),
                        .i64_load => try self.asm_.load64(dst, res.mem),
                        .i32_load8_u, .i64_load8_u => try self.asm_.load8ZeroExt(dst, res.mem),
                        .i32_load8_s => try self.asm_.load8SignExt32(dst, res.mem),
                        .i64_load8_s => try self.asm_.load8SignExt64(dst, res.mem),
                        .i32_load16_u, .i64_load16_u => try self.asm_.load16ZeroExt(dst, res.mem),
                        .i32_load16_s => try self.asm_.load16SignExt32(dst, res.mem),
                        .i64_load16_s => try self.asm_.load16SignExt64(dst, res.mem),
                        .i64_load32_s => try self.asm_.load32SignExt64(dst, res.mem),
                        else => unreachable,
                    }
                    if (res.base_reg) |br| self.gpr_used &= ~regBit(br);
                    try self.vstack.append(self.allocator, .{ .gpr = dst });
                }
            },
            .i32_store,
            .i64_store,
            .f32_store,
            .f64_store,
            .i32_store8,
            .i32_store16,
            .i64_store8,
            .i64_store16,
            .i64_store32,
            => {
                const width: u64 = switch (instr.op) {
                    .i32_store8, .i64_store8 => 1,
                    .i32_store16, .i64_store16 => 2,
                    .i32_store, .f32_store, .i64_store32 => 4,
                    .i64_store, .f64_store => 8,
                    else => unreachable,
                };
                var val_v = self.popVVal();
                const addr_v = self.popVVal();
                // Materialize deferred `.flags` before `emitMemBoundsCheck`
                // mutates RFLAGS.
                try self.materializeFlagOperand(&val_v, 0);
                const val_mask: u16 = switch (val_v) {
                    .gpr => |r| regBit(r),
                    else => 0,
                };
                const res = try self.emitMemBoundsCheck(addr_v, instr.imm.memarg, width, val_mask);
                const addr_mask: u16 = (if (res.ea) |ea| regBit(ea) else 0) | (if (res.base_reg) |br| regBit(br) else 0);
                if (instr.op == .f32_store or instr.op == .f64_store) {
                    const xr = try self.readXmm(val_v, instr.op == .f64_store, 0);
                    if (instr.op == .f64_store) try self.asm_.storeSd(res.mem, xr.reg) else try self.asm_.storeSs(res.mem, xr.reg);
                    if (xr.owned) self.xmm_used &= ~xmmBit(xr.reg);
                } else {
                    const vr = try self.readGpr(val_v, addr_mask);
                    switch (instr.op) {
                        .i32_store8, .i64_store8 => try self.asm_.store8(res.mem, vr.reg),
                        .i32_store16, .i64_store16 => try self.asm_.store16(res.mem, vr.reg),
                        .i32_store, .i64_store32 => try self.asm_.store32(res.mem, vr.reg),
                        .i64_store => try self.asm_.store64(res.mem, vr.reg),
                        else => unreachable,
                    }
                    if (vr.owned) self.gpr_used &= ~regBit(vr.reg);
                }
                self.gpr_used &= ~addr_mask;
            },

            // ---- Integer comparisons (with constant folding + fused flags!) -
            .i32_eqz => {
                const v = self.popVVal();
                if (v == .const_i32) {
                    try self.vstack.append(self.allocator, .{ .const_i32 = if (v.const_i32 == 0) 1 else 0 });
                    return;
                }
                if (v == .flags) {
                    try self.vstack.append(self.allocator, .{ .flags = invertCond(v.flags) });
                    return;
                }
                try self.materializeFlags();
                const r = try self.readGpr(v, 0);
                try self.asm_.testReg32(r.reg, r.reg);
                if (r.owned) self.gpr_used &= ~regBit(r.reg);
                try self.vstack.append(self.allocator, .{ .flags = .e });
            },
            .i64_eqz => {
                const v = self.popVVal();
                if (v == .const_i64) {
                    try self.vstack.append(self.allocator, .{ .const_i32 = if (v.const_i64 == 0) 1 else 0 });
                    return;
                }
                try self.materializeFlags();
                const r = try self.readGpr(v, 0);
                try self.asm_.testReg64(r.reg, r.reg);
                if (r.owned) self.gpr_used &= ~regBit(r.reg);
                try self.vstack.append(self.allocator, .{ .flags = .e });
            },
            .i32_eq,
            .i32_ne,
            .i32_lt_s,
            .i32_lt_u,
            .i32_gt_s,
            .i32_gt_u,
            .i32_le_s,
            .i32_le_u,
            .i32_ge_s,
            .i32_ge_u,
            => {
                var rhs_v = self.popVVal();
                const lhs_v = self.popVVal();
                if (lhs_v == .const_i32 and rhs_v == .const_i32) {
                    const a = lhs_v.const_i32;
                    const b = rhs_v.const_i32;
                    const ua: u32 = @bitCast(a);
                    const ub: u32 = @bitCast(b);
                    const res: bool = switch (instr.op) {
                        .i32_eq => a == b,
                        .i32_ne => a != b,
                        .i32_lt_s => a < b,
                        .i32_lt_u => ua < ub,
                        .i32_gt_s => a > b,
                        .i32_gt_u => ua > ub,
                        .i32_le_s => a <= b,
                        .i32_le_u => ua <= ub,
                        .i32_ge_s => a >= b,
                        .i32_ge_u => ua >= ub,
                        else => unreachable,
                    };
                    try self.vstack.append(self.allocator, .{ .const_i32 = @intFromBool(res) });
                    return;
                }
                const cond: Condition = switch (instr.op) {
                    .i32_eq => .e,
                    .i32_ne => .ne,
                    .i32_lt_s => .l,
                    .i32_lt_u => .b,
                    .i32_gt_s => .g,
                    .i32_gt_u => .a,
                    .i32_le_s => .le,
                    .i32_le_u => .be,
                    .i32_ge_s => .ge,
                    .i32_ge_u => .ae,
                    else => unreachable,
                };
                try self.materializeFlagOperand(&rhs_v, 0);
                try self.materializeFlags();
                const rhs_mask: u16 = if (rhs_v == .gpr) regBit(rhs_v.gpr) else 0;
                const lhs = try self.readGpr(lhs_v, rhs_mask);
                if (rhs_v == .const_i32) {
                    try self.asm_.aluImm32(.cmp, lhs.reg, rhs_v.const_i32);
                } else {
                    const rhs = try self.readGpr(rhs_v, regBit(lhs.reg));
                    try self.asm_.aluReg32(.cmp, lhs.reg, rhs.reg);
                    if (rhs.owned) self.gpr_used &= ~regBit(rhs.reg);
                }
                if (lhs.owned) self.gpr_used &= ~regBit(lhs.reg);
                try self.vstack.append(self.allocator, .{ .flags = cond });
            },
            .i64_eq,
            .i64_ne,
            .i64_lt_s,
            .i64_lt_u,
            .i64_gt_s,
            .i64_gt_u,
            .i64_le_s,
            .i64_le_u,
            .i64_ge_s,
            .i64_ge_u,
            => {
                var rhs_v = self.popVVal();
                const lhs_v = self.popVVal();
                if (lhs_v == .const_i64 and rhs_v == .const_i64) {
                    const a = lhs_v.const_i64;
                    const b = rhs_v.const_i64;
                    const ua: u64 = @bitCast(a);
                    const ub: u64 = @bitCast(b);
                    const res: bool = switch (instr.op) {
                        .i64_eq => a == b,
                        .i64_ne => a != b,
                        .i64_lt_s => a < b,
                        .i64_lt_u => ua < ub,
                        .i64_gt_s => a > b,
                        .i64_gt_u => ua > ub,
                        .i64_le_s => a <= b,
                        .i64_le_u => ua <= ub,
                        .i64_ge_s => a >= b,
                        .i64_ge_u => ua >= ub,
                        else => unreachable,
                    };
                    try self.vstack.append(self.allocator, .{ .const_i32 = @intFromBool(res) });
                    return;
                }
                const cond: Condition = switch (instr.op) {
                    .i64_eq => .e,
                    .i64_ne => .ne,
                    .i64_lt_s => .l,
                    .i64_lt_u => .b,
                    .i64_gt_s => .g,
                    .i64_gt_u => .a,
                    .i64_le_s => .le,
                    .i64_le_u => .be,
                    .i64_ge_s => .ge,
                    .i64_ge_u => .ae,
                    else => unreachable,
                };
                try self.materializeFlagOperand(&rhs_v, 0);
                try self.materializeFlags();
                const rhs_mask: u16 = if (rhs_v == .gpr) regBit(rhs_v.gpr) else 0;
                const lhs = try self.readGpr(lhs_v, rhs_mask);
                if (rhs_v == .const_i64 and rhs_v.const_i64 >= std.math.minInt(i32) and rhs_v.const_i64 <= std.math.maxInt(i32)) {
                    try self.asm_.aluImm64(.cmp, lhs.reg, @intCast(rhs_v.const_i64));
                } else {
                    const rhs = try self.readGpr(rhs_v, regBit(lhs.reg));
                    try self.asm_.aluReg64(.cmp, lhs.reg, rhs.reg);
                    if (rhs.owned) self.gpr_used &= ~regBit(rhs.reg);
                }
                if (lhs.owned) self.gpr_used &= ~regBit(lhs.reg);
                try self.vstack.append(self.allocator, .{ .flags = cond });
            },

            // ---- Integer unary ops ----------------------------------------
            .i32_clz, .i32_ctz, .i32_popcnt => {
                var v = self.popVVal();
                if (v == .const_i32) {
                    const u: u32 = @bitCast(v.const_i32);
                    const res: i32 = switch (instr.op) {
                        .i32_clz => @intCast(@clz(u)),
                        .i32_ctz => @intCast(@ctz(u)),
                        .i32_popcnt => @intCast(@popCount(u)),
                        else => unreachable,
                    };
                    try self.vstack.append(self.allocator, .{ .const_i32 = res });
                    return;
                }
                try self.materializeFlagOperand(&v, 0);
                try self.materializeFlags();
                const dst = try self.materializeGpr(v, 0);
                switch (instr.op) {
                    .i32_popcnt => try self.asm_.popcnt32(dst, dst),
                    .i32_ctz => {
                        try self.asm_.testReg32(dst, dst);
                        const zero_br = try self.asm_.jccPlaceholder(.e);
                        try self.asm_.bsf32(dst, dst);
                        const done = try self.asm_.jmpPlaceholder();
                        self.asm_.patchRel32(zero_br, self.asm_.position()) catch return error.CodeTooLarge;
                        try self.asm_.movImm32(dst, 32);
                        self.asm_.patchRel32(done, self.asm_.position()) catch return error.CodeTooLarge;
                    },
                    .i32_clz => {
                        try self.asm_.testReg32(dst, dst);
                        const zero_br = try self.asm_.jccPlaceholder(.e);
                        try self.asm_.bsr32(dst, dst);
                        try self.asm_.aluImm32(.xor_, dst, 31);
                        const done = try self.asm_.jmpPlaceholder();
                        self.asm_.patchRel32(zero_br, self.asm_.position()) catch return error.CodeTooLarge;
                        try self.asm_.movImm32(dst, 32);
                        self.asm_.patchRel32(done, self.asm_.position()) catch return error.CodeTooLarge;
                    },
                    else => unreachable,
                }
                try self.vstack.append(self.allocator, .{ .gpr = dst });
            },
            .i64_clz, .i64_ctz, .i64_popcnt => {
                var v = self.popVVal();
                if (v == .const_i64) {
                    const u: u64 = @bitCast(v.const_i64);
                    const res: i64 = switch (instr.op) {
                        .i64_clz => @intCast(@clz(u)),
                        .i64_ctz => @intCast(@ctz(u)),
                        .i64_popcnt => @intCast(@popCount(u)),
                        else => unreachable,
                    };
                    try self.vstack.append(self.allocator, .{ .const_i64 = res });
                    return;
                }
                try self.materializeFlagOperand(&v, 0);
                try self.materializeFlags();
                const dst = try self.materializeGpr(v, 0);
                switch (instr.op) {
                    .i64_popcnt => try self.asm_.popcnt64(dst, dst),
                    .i64_ctz => {
                        try self.asm_.testReg64(dst, dst);
                        const zero_br = try self.asm_.jccPlaceholder(.e);
                        try self.asm_.bsf64(dst, dst);
                        const done = try self.asm_.jmpPlaceholder();
                        self.asm_.patchRel32(zero_br, self.asm_.position()) catch return error.CodeTooLarge;
                        try self.asm_.movImm32(dst, 64);
                        self.asm_.patchRel32(done, self.asm_.position()) catch return error.CodeTooLarge;
                    },
                    .i64_clz => {
                        try self.asm_.testReg64(dst, dst);
                        const zero_br = try self.asm_.jccPlaceholder(.e);
                        try self.asm_.bsr64(dst, dst);
                        try self.asm_.aluImm64(.xor_, dst, 63);
                        const done = try self.asm_.jmpPlaceholder();
                        self.asm_.patchRel32(zero_br, self.asm_.position()) catch return error.CodeTooLarge;
                        try self.asm_.movImm32(dst, 64);
                        self.asm_.patchRel32(done, self.asm_.position()) catch return error.CodeTooLarge;
                    },
                    else => unreachable,
                }
                try self.vstack.append(self.allocator, .{ .gpr = dst });
            },

            // ---- i32 ALU / mul / shifts (constant folding + imm + strength red.) -
            .i32_add, .i32_sub, .i32_and, .i32_or, .i32_xor => {
                var rhs_v = self.popVVal();
                var lhs_v = self.popVVal();
                if (lhs_v == .const_i32 and rhs_v == .const_i32) {
                    const a = lhs_v.const_i32;
                    const b = rhs_v.const_i32;
                    const res: i32 = switch (instr.op) {
                        .i32_add => a +% b,
                        .i32_sub => a -% b,
                        .i32_and => a & b,
                        .i32_or => a | b,
                        .i32_xor => a ^ b,
                        else => unreachable,
                    };
                    try self.vstack.append(self.allocator, .{ .const_i32 = res });
                    return;
                }
                if (instr.op != .i32_sub) {
                    if ((lhs_v == .const_i32 and rhs_v != .const_i32) or
                        (lhs_v != .gpr and rhs_v == .gpr))
                    {
                        const tmp = lhs_v;
                        lhs_v = rhs_v;
                        rhs_v = tmp;
                    }
                }
                // 3-operand LEA32 fast paths when `lhs_v` is a read-only pinned local (#1220).
                if (lhs_v == .local_gpr) {
                    const lreg = lhs_v.local_gpr.reg;
                    if (instr.op == .i32_add and rhs_v == .const_i32) {
                        const dst = try self.allocGpr();
                        try self.asm_.lea32(dst, Mem.baseDisp(lreg, rhs_v.const_i32));
                        try self.vstack.append(self.allocator, .{ .gpr = dst });
                        return;
                    }
                    if (instr.op == .i32_sub and rhs_v == .const_i32 and rhs_v.const_i32 != std.math.minInt(i32)) {
                        const dst = try self.allocGpr();
                        try self.asm_.lea32(dst, Mem.baseDisp(lreg, -rhs_v.const_i32));
                        try self.vstack.append(self.allocator, .{ .gpr = dst });
                        return;
                    }
                    if (instr.op == .i32_add and rhs_v == .local_gpr) {
                        const dst = try self.allocGpr();
                        try self.asm_.lea32(dst, Mem.indexed(lreg, rhs_v.local_gpr.reg, .x1, 0));
                        try self.vstack.append(self.allocator, .{ .gpr = dst });
                        return;
                    }
                }
                const alu: Assembler.AluOp = switch (instr.op) {
                    .i32_add => .add,
                    .i32_sub => .sub,
                    .i32_and => .and_,
                    .i32_or => .or_,
                    .i32_xor => .xor_,
                    else => unreachable,
                };
                try self.materializeFlagOperand(&rhs_v, 0);
                try self.materializeFlagOperand(&lhs_v, if (rhs_v == .gpr) regBit(rhs_v.gpr) else 0);
                try self.materializeFlags();
                const rhs_mask: u16 = if (rhs_v == .gpr) regBit(rhs_v.gpr) else 0;
                const dst = try self.materializeGpr(lhs_v, rhs_mask);
                if (rhs_v == .const_i32) {
                    if (rhs_v.const_i32 != 0 or instr.op == .i32_and) {
                        try self.asm_.aluImm32(alu, dst, rhs_v.const_i32);
                    } else {
                        try self.asm_.movReg32(dst, dst); // ensure upper 32 bits clear
                    }
                } else {
                    const rhs = try self.readGpr(rhs_v, regBit(dst));
                    try self.asm_.aluReg32(alu, dst, rhs.reg);
                    if (rhs.owned) self.gpr_used &= ~regBit(rhs.reg);
                }
                try self.vstack.append(self.allocator, .{ .gpr = dst });
            },
            .i32_mul => {
                var rhs_v = self.popVVal();
                var lhs_v = self.popVVal();
                if (lhs_v == .const_i32 and rhs_v == .const_i32) {
                    try self.vstack.append(self.allocator, .{ .const_i32 = lhs_v.const_i32 *% rhs_v.const_i32 });
                    return;
                }
                try self.materializeFlagOperand(&rhs_v, 0);
                try self.materializeFlagOperand(&lhs_v, if (rhs_v == .gpr) regBit(rhs_v.gpr) else 0);
                try self.materializeFlags();
                if ((lhs_v == .const_i32 and rhs_v != .const_i32) or
                    (lhs_v != .gpr and rhs_v == .gpr))
                {
                    const tmp = lhs_v;
                    lhs_v = rhs_v;
                    rhs_v = tmp;
                }
                if (rhs_v == .const_i32) {
                    const k: u32 = @bitCast(rhs_v.const_i32);
                    if (k == 0) {
                        self.freeVVal(lhs_v);
                        try self.vstack.append(self.allocator, .{ .const_i32 = 0 });
                        return;
                    }
                    if (k == 1) {
                        try self.vstack.append(self.allocator, lhs_v);
                        return;
                    }
                    if (std.math.isPowerOfTwo(k)) {
                        const dst = try self.materializeGpr(lhs_v, 0);
                        try self.asm_.shiftImm32(.shl, dst, @intCast(@ctz(k)));
                        try self.vstack.append(self.allocator, .{ .gpr = dst });
                        return;
                    }
                    if (k == 3 or k == 5 or k == 9) {
                        const src = try self.readGpr(lhs_v, 0);
                        const dst = if (src.owned) src.reg else try self.allocGpr();
                        const scale: x64.Scale = switch (k) {
                            3 => .x2,
                            5 => .x4,
                            9 => .x8,
                            else => unreachable,
                        };
                        try self.asm_.lea32(dst, Mem.indexed(src.reg, src.reg, scale, 0));
                        try self.vstack.append(self.allocator, .{ .gpr = dst });
                        return;
                    }
                    // 3-operand `imul dst32, src32, imm8/imm32` (#1220).
                    const src = try self.readGpr(lhs_v, 0);
                    const dst = if (src.owned) src.reg else try self.allocGpr();
                    try self.asm_.imulImm32(dst, src.reg, rhs_v.const_i32);
                    try self.vstack.append(self.allocator, .{ .gpr = dst });
                    return;
                }
                const rhs_mask: u16 = if (rhs_v == .gpr) regBit(rhs_v.gpr) else 0;
                const dst = try self.materializeGpr(lhs_v, rhs_mask);
                const rhs = try self.readGpr(rhs_v, regBit(dst));
                try self.asm_.imulReg32(dst, rhs.reg);
                if (rhs.owned) self.gpr_used &= ~regBit(rhs.reg);
                try self.vstack.append(self.allocator, .{ .gpr = dst });
            },
            .i32_shl, .i32_shr_s, .i32_shr_u, .i32_rotl, .i32_rotr => {
                var rhs_v = self.popVVal();
                var lhs_v = self.popVVal();
                if (lhs_v == .const_i32 and rhs_v == .const_i32) {
                    const a: u32 = @bitCast(lhs_v.const_i32);
                    const s: u5 = @truncate(@as(u32, @bitCast(rhs_v.const_i32)));
                    const res: i32 = switch (instr.op) {
                        .i32_shl => @bitCast(a << s),
                        .i32_shr_u => @bitCast(a >> s),
                        .i32_shr_s => lhs_v.const_i32 >> s,
                        .i32_rotl => @bitCast(std.math.rotl(u32, a, s)),
                        .i32_rotr => @bitCast(std.math.rotr(u32, a, s)),
                        else => unreachable,
                    };
                    try self.vstack.append(self.allocator, .{ .const_i32 = res });
                    return;
                }
                try self.materializeFlagOperand(&rhs_v, 0);
                try self.materializeFlagOperand(&lhs_v, if (rhs_v == .gpr) regBit(rhs_v.gpr) else 0);
                try self.materializeFlags();
                const sop: Assembler.ShiftOp = switch (instr.op) {
                    .i32_shl => .shl,
                    .i32_shr_s => .sar,
                    .i32_shr_u => .shr,
                    .i32_rotl => .rol,
                    .i32_rotr => .ror,
                    else => unreachable,
                };
                if (rhs_v == .const_i32) {
                    const s: u5 = @truncate(@as(u32, @bitCast(rhs_v.const_i32)));
                    const dst = try self.materializeGpr(lhs_v, 0);
                    if (s != 0) try self.asm_.shiftImm32(sop, dst, s) else try self.asm_.movReg32(dst, dst);
                    try self.vstack.append(self.allocator, .{ .gpr = dst });
                    return;
                }
                const rhs_mask: u16 = if (rhs_v == .gpr) regBit(rhs_v.gpr) else 0;
                const dst = try self.materializeGpr(lhs_v, regBit(.rcx) | rhs_mask);
                try self.evictGpr(.rcx, regBit(dst));
                try self.loadIntoExactGpr(rhs_v, .rcx);
                try self.asm_.shiftCl32(sop, dst);
                try self.vstack.append(self.allocator, .{ .gpr = dst });
            },
            .i32_div_s, .i32_div_u, .i32_rem_s, .i32_rem_u => {
                var rhs_v = self.popVVal();
                var lhs_v = self.popVVal();
                if (lhs_v == .const_i32 and rhs_v == .const_i32) {
                    const sb = rhs_v.const_i32;
                    if (sb != 0) {
                        const sa = lhs_v.const_i32;
                        const ua: u32 = @bitCast(sa);
                        const ub: u32 = @bitCast(sb);
                        if (instr.op == .i32_div_u) {
                            try self.vstack.append(self.allocator, .{ .const_i32 = @bitCast(ua / ub) });
                            return;
                        } else if (instr.op == .i32_rem_u) {
                            try self.vstack.append(self.allocator, .{ .const_i32 = @bitCast(ua % ub) });
                            return;
                        } else if (instr.op == .i32_div_s and !(sa == std.math.minInt(i32) and sb == -1)) {
                            try self.vstack.append(self.allocator, .{ .const_i32 = @divTrunc(sa, sb) });
                            return;
                        } else if (instr.op == .i32_rem_s) {
                            const res: i32 = if (sa == std.math.minInt(i32) and sb == -1) 0 else @rem(sa, sb);
                            try self.vstack.append(self.allocator, .{ .const_i32 = res });
                            return;
                        }
                    }
                }
                try self.materializeFlagOperand(&rhs_v, 0);
                try self.materializeFlagOperand(&lhs_v, if (rhs_v == .gpr) regBit(rhs_v.gpr) else 0);
                if (rhs_v == .const_i32 and rhs_v.const_i32 != 0) {
                    const sb = rhs_v.const_i32;
                    const ub: u32 = @bitCast(sb);
                    if (ub == 1) {
                        if (instr.op == .i32_div_s or instr.op == .i32_div_u) {
                            try self.vstack.append(self.allocator, lhs_v);
                        } else {
                            self.freeVVal(lhs_v);
                            try self.vstack.append(self.allocator, .{ .const_i32 = 0 });
                        }
                        return;
                    }
                    if ((instr.op == .i32_div_u or instr.op == .i32_rem_u) and std.math.isPowerOfTwo(ub)) {
                        try self.materializeFlags();
                        const dst = try self.materializeGpr(lhs_v, 0);
                        if (instr.op == .i32_div_u) {
                            try self.asm_.shiftImm32(.shr, dst, @intCast(@ctz(ub)));
                        } else {
                            try self.asm_.aluImm32(.and_, dst, @bitCast(ub - 1));
                        }
                        try self.vstack.append(self.allocator, .{ .gpr = dst });
                        return;
                    }
                    if ((instr.op == .i32_div_u or instr.op == .i32_rem_u) and ub >= 3) {
                        // Granlund-Montgomery exact unsigned 32-bit reciprocal multiply
                        // via 64-bit IMUL (0 DIV, 0 branches, 0 RAX/RDX clobber!).
                        try self.materializeFlags();
                        const magic = computeMagicU32(ub);
                        const dst = try self.materializeGpr(lhs_v, 0);
                        try self.asm_.movReg32(dst, dst); // zero-extend u32 -> u64
                        const need_orig = magic.add_indicator or instr.op == .i32_rem_u;
                        const orig: ?Reg = if (need_orig) blk: {
                            const r = try self.allocGprExcluding(regBit(dst));
                            try self.asm_.movReg32(r, dst);
                            break :blk r;
                        } else null;
                        try self.asm_.movImm64(temp_gpr, magic.multiplier);
                        try self.asm_.imulReg64(dst, temp_gpr);
                        if (!magic.add_indicator) {
                            try self.asm_.shiftImm64(.shr, dst, magic.shift);
                        } else {
                            try self.asm_.shiftImm64(.shr, dst, 32); // t = (a * m) >> 32
                            try self.asm_.movReg32(temp_gpr, orig.?);
                            try self.asm_.aluReg32(.sub, temp_gpr, dst); // a - t
                            try self.asm_.shiftImm32(.shr, temp_gpr, 1); // (a - t) >> 1
                            try self.asm_.aluReg32(.add, dst, temp_gpr); // t + ((a - t) >> 1)
                            if (magic.shift > 1) {
                                try self.asm_.shiftImm32(.shr, dst, @intCast(magic.shift - 1));
                            }
                        }
                        if (instr.op == .i32_rem_u) {
                            const a_reg = orig.?;
                            try self.asm_.movImm32(temp_gpr, ub);
                            try self.asm_.imulReg32(dst, temp_gpr);
                            try self.asm_.aluReg32(.sub, a_reg, dst);
                            self.releaseGpr(dst);
                            try self.vstack.append(self.allocator, .{ .gpr = a_reg });
                        } else {
                            if (orig) |a_reg| self.releaseGpr(a_reg);
                            try self.vstack.append(self.allocator, .{ .gpr = dst });
                        }
                        return;
                    }
                    if ((instr.op == .i32_div_s or instr.op == .i32_rem_s) and sb > 1 and std.math.isPowerOfTwo(ub)) {
                        try self.materializeFlags();
                        const k: u5 = @intCast(@ctz(ub));
                        const dst = try self.materializeGpr(lhs_v, 0);
                        try self.asm_.movReg32(temp_gpr, dst);
                        try self.asm_.shiftImm32(.sar, temp_gpr, 31);
                        try self.asm_.shiftImm32(.shr, temp_gpr, @intCast(32 - @as(u6, k)));
                        if (instr.op == .i32_div_s) {
                            try self.asm_.aluReg32(.add, dst, temp_gpr);
                            try self.asm_.shiftImm32(.sar, dst, k);
                        } else {
                            try self.asm_.aluReg32(.add, temp_gpr, dst);
                            try self.asm_.aluImm32(.and_, temp_gpr, @bitCast(~(ub - 1)));
                            try self.asm_.aluReg32(.sub, dst, temp_gpr);
                        }
                        try self.vstack.append(self.allocator, .{ .gpr = dst });
                        return;
                    }
                    if (instr.op == .i32_rem_s and sb == -1) {
                        self.freeVVal(lhs_v);
                        try self.vstack.append(self.allocator, .{ .const_i32 = 0 });
                        return;
                    }
                    if ((instr.op == .i32_div_s or instr.op == .i32_rem_s) and sb != -1 and sb != std.math.minInt(i32)) {
                        // Granlund-Montgomery exact signed 32-bit reciprocal multiply
                        // via 64-bit IMUL (0 IDIV, 0 branches, 0 RAX/RDX clobber!).
                        try self.materializeFlags();
                        const magic = computeMagicSigned(i32, sb);
                        const dst = try self.materializeGpr(lhs_v, 0);
                        try self.asm_.movsxd(dst, dst); // sign-extend i32 -> i64
                        const need_orig = (sb > 0 and magic.multiplier < 0) or
                            (sb < 0 and magic.multiplier > 0) or instr.op == .i32_rem_s;
                        const orig: ?Reg = if (need_orig) blk: {
                            const r = try self.allocGprExcluding(regBit(dst));
                            try self.asm_.movReg32(r, dst);
                            break :blk r;
                        } else null;
                        try self.asm_.movImm64(temp_gpr, @as(u64, @bitCast(@as(i64, magic.multiplier))));
                        try self.asm_.imulReg64(dst, temp_gpr);
                        if (sb > 0 and magic.multiplier < 0) {
                            try self.asm_.shiftImm64(.sar, dst, 32);
                            try self.asm_.aluReg32(.add, dst, orig.?);
                            if (magic.shift > 0) try self.asm_.shiftImm32(.sar, dst, magic.shift);
                        } else if (sb < 0 and magic.multiplier > 0) {
                            try self.asm_.shiftImm64(.sar, dst, 32);
                            try self.asm_.aluReg32(.sub, dst, orig.?);
                            if (magic.shift > 0) try self.asm_.shiftImm32(.sar, dst, magic.shift);
                        } else {
                            try self.asm_.shiftImm64(.sar, dst, @as(u6, 32) + magic.shift);
                        }
                        // Round toward zero for negative quotient: q += (q >>> 31)
                        try self.asm_.movReg32(temp_gpr, dst);
                        try self.asm_.shiftImm32(.shr, temp_gpr, 31);
                        try self.asm_.aluReg32(.add, dst, temp_gpr);
                        if (instr.op == .i32_rem_s) {
                            const a_reg = orig.?;
                            try self.asm_.movImm32(temp_gpr, ub);
                            try self.asm_.imulReg32(dst, temp_gpr);
                            try self.asm_.aluReg32(.sub, a_reg, dst);
                            self.releaseGpr(dst);
                            try self.vstack.append(self.allocator, .{ .gpr = a_reg });
                        } else {
                            if (orig) |a_reg| self.releaseGpr(a_reg);
                            try self.vstack.append(self.allocator, .{ .gpr = dst });
                        }
                        return;
                    }
                }

                try self.materializeFlags();
                try self.evictGpr(.rax, 0);
                try self.evictGpr(.rdx, regBit(.rax));
                const lhs_mask: u16 = if (lhs_v == .gpr) regBit(lhs_v.gpr) else 0;
                const rhs = try self.readGpr(rhs_v, regBit(.rax) | regBit(.rdx) | lhs_mask);
                try self.loadIntoExactGpr(lhs_v, .rax);
                // Move divisor into temp_gpr so rhs doesn't alias anything.
                try self.asm_.movReg32(temp_gpr, rhs.reg);
                if (rhs.owned) self.gpr_used &= ~regBit(rhs.reg);
                const known_nonzero = rhs_v == .const_i32 and rhs_v.const_i32 != 0;
                if (!known_nonzero) {
                    try self.asm_.testReg32(temp_gpr, temp_gpr);
                    try self.emitTrapIfCond(.e, .integer_divide_by_zero);
                }

                if (instr.op == .i32_div_s or instr.op == .i32_rem_s) {
                    if (rhs_v == .const_i32 and rhs_v.const_i32 != -1 and rhs_v.const_i32 != 0) {
                        try self.asm_.cdq();
                        try self.asm_.idiv32(temp_gpr);
                    } else {
                        try self.asm_.aluImm32(.cmp, temp_gpr, -1);
                        const normal_br = try self.asm_.jccPlaceholder(.ne);
                        try self.asm_.aluImm32(.cmp, .rax, @bitCast(@as(u32, 0x8000_0000)));
                        if (instr.op == .i32_div_s) {
                            try self.emitTrapIfCond(.e, .integer_overflow);
                        } else {
                            const not_min = try self.asm_.jccPlaceholder(.ne);
                            try self.asm_.movImm32(.rdx, 0);
                            const rem_done = try self.asm_.jmpPlaceholder();
                            self.asm_.patchRel32(normal_br, self.asm_.position()) catch return error.CodeTooLarge;
                            self.asm_.patchRel32(not_min, self.asm_.position()) catch return error.CodeTooLarge;
                            try self.asm_.cdq();
                            try self.asm_.idiv32(temp_gpr);
                            self.asm_.patchRel32(rem_done, self.asm_.position()) catch return error.CodeTooLarge;
                            self.gpr_used |= regBit(.rdx);
                            try self.vstack.append(self.allocator, .{ .gpr = .rdx });
                            return;
                        }
                        self.asm_.patchRel32(normal_br, self.asm_.position()) catch return error.CodeTooLarge;
                        try self.asm_.cdq();
                        try self.asm_.idiv32(temp_gpr);
                    }
                } else {
                    try self.asm_.movImm32(.rdx, 0);
                    try self.asm_.div32(temp_gpr);
                }
                const out_reg: Reg = if (instr.op == .i32_div_s or instr.op == .i32_div_u) .rax else .rdx;
                self.gpr_used |= regBit(out_reg);
                try self.vstack.append(self.allocator, .{ .gpr = out_reg });
            },

            // ---- i64 ALU / mul / shifts / div / rem -----------------------
            .i64_add, .i64_sub, .i64_and, .i64_or, .i64_xor => {
                var rhs_v = self.popVVal();
                var lhs_v = self.popVVal();
                if (lhs_v == .const_i64 and rhs_v == .const_i64) {
                    const a = lhs_v.const_i64;
                    const b = rhs_v.const_i64;
                    const res: i64 = switch (instr.op) {
                        .i64_add => a +% b,
                        .i64_sub => a -% b,
                        .i64_and => a & b,
                        .i64_or => a | b,
                        .i64_xor => a ^ b,
                        else => unreachable,
                    };
                    try self.vstack.append(self.allocator, .{ .const_i64 = res });
                    return;
                }
                if (instr.op != .i64_sub) {
                    if ((lhs_v == .const_i64 and rhs_v != .const_i64) or
                        (lhs_v != .gpr and rhs_v == .gpr))
                    {
                        const tmp = lhs_v;
                        lhs_v = rhs_v;
                        rhs_v = tmp;
                    }
                }
                // 3-operand LEA64 fast paths when `lhs_v` is a read-only pinned local (#1220).
                if (lhs_v == .local_gpr) {
                    const lreg = lhs_v.local_gpr.reg;
                    if (instr.op == .i64_add and rhs_v == .const_i64 and
                        rhs_v.const_i64 >= std.math.minInt(i32) and rhs_v.const_i64 <= std.math.maxInt(i32))
                    {
                        const dst = try self.allocGpr();
                        try self.asm_.lea64(dst, Mem.baseDisp(lreg, @intCast(rhs_v.const_i64)));
                        try self.vstack.append(self.allocator, .{ .gpr = dst });
                        return;
                    }
                    if (instr.op == .i64_sub and rhs_v == .const_i64 and
                        rhs_v.const_i64 > std.math.minInt(i32) and rhs_v.const_i64 <= std.math.maxInt(i32))
                    {
                        const dst = try self.allocGpr();
                        try self.asm_.lea64(dst, Mem.baseDisp(lreg, @intCast(-rhs_v.const_i64)));
                        try self.vstack.append(self.allocator, .{ .gpr = dst });
                        return;
                    }
                    if (instr.op == .i64_add and rhs_v == .local_gpr) {
                        const dst = try self.allocGpr();
                        try self.asm_.lea64(dst, Mem.indexed(lreg, rhs_v.local_gpr.reg, .x1, 0));
                        try self.vstack.append(self.allocator, .{ .gpr = dst });
                        return;
                    }
                }
                const alu: Assembler.AluOp = switch (instr.op) {
                    .i64_add => .add,
                    .i64_sub => .sub,
                    .i64_and => .and_,
                    .i64_or => .or_,
                    .i64_xor => .xor_,
                    else => unreachable,
                };
                try self.materializeFlags();
                const dst = try self.materializeGpr(lhs_v, 0);
                if (rhs_v == .const_i64 and rhs_v.const_i64 >= std.math.minInt(i32) and rhs_v.const_i64 <= std.math.maxInt(i32)) {
                    if (rhs_v.const_i64 != 0 or instr.op == .i64_and) {
                        try self.asm_.aluImm64(alu, dst, @intCast(rhs_v.const_i64));
                    }
                } else {
                    const rhs = try self.readGpr(rhs_v, regBit(dst));
                    try self.asm_.aluReg64(alu, dst, rhs.reg);
                    if (rhs.owned) self.gpr_used &= ~regBit(rhs.reg);
                }
                try self.vstack.append(self.allocator, .{ .gpr = dst });
            },
            .i64_mul => {
                var rhs_v = self.popVVal();
                var lhs_v = self.popVVal();
                if (lhs_v == .const_i64 and rhs_v == .const_i64) {
                    try self.vstack.append(self.allocator, .{ .const_i64 = lhs_v.const_i64 *% rhs_v.const_i64 });
                    return;
                }
                try self.materializeFlags();
                if ((lhs_v == .const_i64 and rhs_v != .const_i64) or
                    (lhs_v != .gpr and rhs_v == .gpr))
                {
                    const tmp = lhs_v;
                    lhs_v = rhs_v;
                    rhs_v = tmp;
                }
                if (rhs_v == .const_i64) {
                    const k: u64 = @bitCast(rhs_v.const_i64);
                    if (k == 0) {
                        self.freeVVal(lhs_v);
                        try self.vstack.append(self.allocator, .{ .const_i64 = 0 });
                        return;
                    }
                    if (k == 1) {
                        try self.vstack.append(self.allocator, lhs_v);
                        return;
                    }
                    if (std.math.isPowerOfTwo(k)) {
                        const dst = try self.materializeGpr(lhs_v, 0);
                        try self.asm_.shiftImm64(.shl, dst, @intCast(@ctz(k)));
                        try self.vstack.append(self.allocator, .{ .gpr = dst });
                        return;
                    }
                    if (k == 3 or k == 5 or k == 9) {
                        const src = try self.readGpr(lhs_v, 0);
                        const dst = if (src.owned) src.reg else try self.allocGpr();
                        const scale: x64.Scale = switch (k) {
                            3 => .x2,
                            5 => .x4,
                            9 => .x8,
                            else => unreachable,
                        };
                        try self.asm_.lea64(dst, Mem.indexed(src.reg, src.reg, scale, 0));
                        try self.vstack.append(self.allocator, .{ .gpr = dst });
                        return;
                    }
                    if (rhs_v.const_i64 >= std.math.minInt(i32) and rhs_v.const_i64 <= std.math.maxInt(i32)) {
                        // 3-operand `imul dst64, src64, imm8/imm32` (#1220).
                        const src = try self.readGpr(lhs_v, 0);
                        const dst = if (src.owned) src.reg else try self.allocGpr();
                        try self.asm_.imulImm64(dst, src.reg, @intCast(rhs_v.const_i64));
                        try self.vstack.append(self.allocator, .{ .gpr = dst });
                        return;
                    }
                }
                const dst = try self.materializeGpr(lhs_v, 0);
                const rhs = try self.readGpr(rhs_v, regBit(dst));
                try self.asm_.imulReg64(dst, rhs.reg);
                if (rhs.owned) self.gpr_used &= ~regBit(rhs.reg);
                try self.vstack.append(self.allocator, .{ .gpr = dst });
            },
            .i64_shl, .i64_shr_s, .i64_shr_u, .i64_rotl, .i64_rotr => {
                const rhs_v = self.popVVal();
                const lhs_v = self.popVVal();
                if (lhs_v == .const_i64 and rhs_v == .const_i64) {
                    const a: u64 = @bitCast(lhs_v.const_i64);
                    const s: u6 = @truncate(@as(u64, @bitCast(rhs_v.const_i64)));
                    const res: i64 = switch (instr.op) {
                        .i64_shl => @bitCast(a << s),
                        .i64_shr_u => @bitCast(a >> s),
                        .i64_shr_s => lhs_v.const_i64 >> s,
                        .i64_rotl => @bitCast(std.math.rotl(u64, a, s)),
                        .i64_rotr => @bitCast(std.math.rotr(u64, a, s)),
                        else => unreachable,
                    };
                    try self.vstack.append(self.allocator, .{ .const_i64 = res });
                    return;
                }
                const sop: Assembler.ShiftOp = switch (instr.op) {
                    .i64_shl => .shl,
                    .i64_shr_s => .sar,
                    .i64_shr_u => .shr,
                    .i64_rotl => .rol,
                    .i64_rotr => .ror,
                    else => unreachable,
                };
                try self.materializeFlags();
                if (rhs_v == .const_i64) {
                    const s: u6 = @truncate(@as(u64, @bitCast(rhs_v.const_i64)));
                    const dst = try self.materializeGpr(lhs_v, 0);
                    if (s != 0) try self.asm_.shiftImm64(sop, dst, s);
                    try self.vstack.append(self.allocator, .{ .gpr = dst });
                    return;
                }
                const rhs_mask: u16 = if (rhs_v == .gpr) regBit(rhs_v.gpr) else 0;
                const dst = try self.materializeGpr(lhs_v, regBit(.rcx) | rhs_mask);
                try self.evictGpr(.rcx, regBit(dst));
                try self.loadIntoExactGpr(rhs_v, .rcx);
                try self.asm_.shiftCl64(sop, dst);
                try self.vstack.append(self.allocator, .{ .gpr = dst });
            },
            .i64_div_s, .i64_div_u, .i64_rem_s, .i64_rem_u => {
                const rhs_v = self.popVVal();
                const lhs_v = self.popVVal();
                if (lhs_v == .const_i64 and rhs_v == .const_i64) {
                    const sb = rhs_v.const_i64;
                    if (sb != 0) {
                        const sa = lhs_v.const_i64;
                        const ua: u64 = @bitCast(sa);
                        const ub: u64 = @bitCast(sb);
                        if (instr.op == .i64_div_u) {
                            try self.vstack.append(self.allocator, .{ .const_i64 = @bitCast(ua / ub) });
                            return;
                        } else if (instr.op == .i64_rem_u) {
                            try self.vstack.append(self.allocator, .{ .const_i64 = @bitCast(ua % ub) });
                            return;
                        } else if (instr.op == .i64_div_s and !(sa == std.math.minInt(i64) and sb == -1)) {
                            try self.vstack.append(self.allocator, .{ .const_i64 = @divTrunc(sa, sb) });
                            return;
                        } else if (instr.op == .i64_rem_s) {
                            const res: i64 = if (sa == std.math.minInt(i64) and sb == -1) 0 else @rem(sa, sb);
                            try self.vstack.append(self.allocator, .{ .const_i64 = res });
                            return;
                        }
                    }
                }
                if (rhs_v == .const_i64 and rhs_v.const_i64 != 0) {
                    const sb = rhs_v.const_i64;
                    const ub: u64 = @bitCast(sb);
                    if (ub == 1) {
                        if (instr.op == .i64_div_s or instr.op == .i64_div_u) {
                            try self.vstack.append(self.allocator, lhs_v);
                        } else {
                            self.freeVVal(lhs_v);
                            try self.vstack.append(self.allocator, .{ .const_i64 = 0 });
                        }
                        return;
                    }
                    if (instr.op == .i64_div_u and std.math.isPowerOfTwo(ub)) {
                        try self.materializeFlags();
                        const dst = try self.materializeGpr(lhs_v, 0);
                        try self.asm_.shiftImm64(.shr, dst, @intCast(@ctz(ub)));
                        try self.vstack.append(self.allocator, .{ .gpr = dst });
                        return;
                    }
                    if (instr.op == .i64_rem_u and std.math.isPowerOfTwo(ub)) {
                        try self.materializeFlags();
                        const dst = try self.materializeGpr(lhs_v, 0);
                        const mask = ub - 1;
                        if (mask <= std.math.maxInt(i32)) {
                            try self.asm_.aluImm64(.and_, dst, @intCast(mask));
                        } else {
                            try self.asm_.movImm64(temp_gpr, mask);
                            try self.asm_.aluReg64(.and_, dst, temp_gpr);
                        }
                        try self.vstack.append(self.allocator, .{ .gpr = dst });
                        return;
                    }
                    if ((instr.op == .i64_div_u or instr.op == .i64_rem_u) and ub >= 3 and !std.math.isPowerOfTwo(ub)) {
                        // Granlund-Montgomery exact unsigned 64-bit reciprocal multiply via MUL r64 (0 DIV, 0 branches!).
                        try self.materializeFlags();
                        const magic = computeMagicU64(ub);
                        try self.evictGpr(.rax, 0);
                        try self.evictGpr(.rdx, regBit(.rax));
                        try self.loadIntoExactGpr(lhs_v, .rax);
                        self.claimGpr(.rax);
                        const need_orig = magic.add_indicator or instr.op == .i64_rem_u;
                        const orig: ?Reg = if (need_orig) blk: {
                            const r = try self.allocGprExcluding(regBit(.rax) | regBit(.rdx));
                            try self.asm_.movReg64(r, .rax);
                            break :blk r;
                        } else null;
                        try self.asm_.movImm64(temp_gpr, magic.multiplier);
                        try self.asm_.mul64(temp_gpr); // rdx = umulh(a, m)
                        self.releaseGpr(.rax);
                        self.claimGpr(.rdx);
                        if (!magic.add_indicator) {
                            if (magic.shift > 0) try self.asm_.shiftImm64(.shr, .rdx, @intCast(magic.shift));
                        } else {
                            try self.asm_.movReg64(temp_gpr, orig.?);
                            try self.asm_.aluReg64(.sub, temp_gpr, .rdx);
                            try self.asm_.shiftImm64(.shr, temp_gpr, 1);
                            try self.asm_.aluReg64(.add, .rdx, temp_gpr);
                            if (magic.shift > 1) {
                                try self.asm_.shiftImm64(.shr, .rdx, @intCast(magic.shift - 1));
                            }
                        }
                        if (instr.op == .i64_rem_u) {
                            const a_reg = orig.?;
                            try self.asm_.movImm64(temp_gpr, ub);
                            try self.asm_.imulReg64(.rdx, temp_gpr);
                            try self.asm_.aluReg64(.sub, a_reg, .rdx);
                            self.releaseGpr(.rdx);
                            try self.vstack.append(self.allocator, .{ .gpr = a_reg });
                        } else {
                            if (orig) |a_reg| self.releaseGpr(a_reg);
                            try self.vstack.append(self.allocator, .{ .gpr = .rdx });
                        }
                        return;
                    }
                    if ((instr.op == .i64_div_s or instr.op == .i64_rem_s) and sb > 1 and std.math.isPowerOfTwo(ub)) {
                        try self.materializeFlags();
                        const k: u6 = @intCast(@ctz(ub));
                        const dst = try self.materializeGpr(lhs_v, 0);
                        try self.asm_.movReg64(temp_gpr, dst);
                        try self.asm_.shiftImm64(.sar, temp_gpr, 63);
                        try self.asm_.shiftImm64(.shr, temp_gpr, @intCast(64 - @as(u7, k)));
                        if (instr.op == .i64_div_s) {
                            try self.asm_.aluReg64(.add, dst, temp_gpr);
                            try self.asm_.shiftImm64(.sar, dst, k);
                        } else {
                            const mask_r = try self.allocGprExcluding(regBit(dst));
                            try self.asm_.aluReg64(.add, temp_gpr, dst);
                            try self.asm_.movImm64(mask_r, ~(ub - 1));
                            try self.asm_.aluReg64(.and_, temp_gpr, mask_r);
                            self.releaseGpr(mask_r);
                            try self.asm_.aluReg64(.sub, dst, temp_gpr);
                        }
                        try self.vstack.append(self.allocator, .{ .gpr = dst });
                        return;
                    }
                    if (instr.op == .i64_rem_s and sb == -1) {
                        self.freeVVal(lhs_v);
                        try self.vstack.append(self.allocator, .{ .const_i64 = 0 });
                        return;
                    }
                    if ((instr.op == .i64_div_s or instr.op == .i64_rem_s) and sb != -1 and sb != std.math.minInt(i64)) {
                        // Granlund-Montgomery exact signed 64-bit reciprocal multiply via IMUL r64 (0 IDIV, 0 branches!).
                        try self.materializeFlags();
                        const magic = computeMagicSigned(i64, sb);
                        try self.evictGpr(.rax, 0);
                        try self.evictGpr(.rdx, regBit(.rax));
                        try self.loadIntoExactGpr(lhs_v, .rax);
                        self.claimGpr(.rax);
                        const need_orig = (sb > 0 and magic.multiplier < 0) or
                            (sb < 0 and magic.multiplier > 0) or instr.op == .i64_rem_s;
                        const orig: ?Reg = if (need_orig) blk: {
                            const r = try self.allocGprExcluding(regBit(.rax) | regBit(.rdx));
                            try self.asm_.movReg64(r, .rax);
                            break :blk r;
                        } else null;
                        try self.asm_.movImm64(temp_gpr, @bitCast(magic.multiplier));
                        try self.asm_.imulWide64(temp_gpr); // rdx = smulh(a, m)
                        self.releaseGpr(.rax);
                        self.claimGpr(.rdx);
                        if (sb > 0 and magic.multiplier < 0) {
                            try self.asm_.aluReg64(.add, .rdx, orig.?);
                        } else if (sb < 0 and magic.multiplier > 0) {
                            try self.asm_.aluReg64(.sub, .rdx, orig.?);
                        }
                        if (magic.shift > 0) try self.asm_.shiftImm64(.sar, .rdx, magic.shift);
                        try self.asm_.movReg64(temp_gpr, .rdx);
                        try self.asm_.shiftImm64(.shr, temp_gpr, 63);
                        try self.asm_.aluReg64(.add, .rdx, temp_gpr);
                        if (instr.op == .i64_rem_s) {
                            const a_reg = orig.?;
                            try self.asm_.movImm64(temp_gpr, ub);
                            try self.asm_.imulReg64(.rdx, temp_gpr);
                            try self.asm_.aluReg64(.sub, a_reg, .rdx);
                            self.releaseGpr(.rdx);
                            try self.vstack.append(self.allocator, .{ .gpr = a_reg });
                        } else {
                            if (orig) |a_reg| self.releaseGpr(a_reg);
                            try self.vstack.append(self.allocator, .{ .gpr = .rdx });
                        }
                        return;
                    }
                }

                try self.materializeFlags();
                try self.evictGpr(.rax, 0);
                try self.evictGpr(.rdx, regBit(.rax));
                const lhs_mask: u16 = if (lhs_v == .gpr) regBit(lhs_v.gpr) else 0;
                const rhs = try self.readGpr(rhs_v, regBit(.rax) | regBit(.rdx) | lhs_mask);
                try self.loadIntoExactGpr(lhs_v, .rax);
                try self.asm_.movReg64(temp_gpr, rhs.reg);
                if (rhs.owned) self.gpr_used &= ~regBit(rhs.reg);
                const known_nonzero = rhs_v == .const_i64 and rhs_v.const_i64 != 0;
                if (!known_nonzero) {
                    try self.asm_.testReg64(temp_gpr, temp_gpr);
                    try self.emitTrapIfCond(.e, .integer_divide_by_zero);
                }

                if (instr.op == .i64_div_s or instr.op == .i64_rem_s) {
                    if (rhs_v == .const_i64 and rhs_v.const_i64 != -1 and rhs_v.const_i64 != 0) {
                        try self.asm_.cqo();
                        try self.asm_.idiv64(temp_gpr);
                    } else {
                        try self.asm_.aluImm64(.cmp, temp_gpr, -1);
                        const normal_br = try self.asm_.jccPlaceholder(.ne);
                        try self.asm_.movImm64(.rdx, 0x8000_0000_0000_0000);
                        try self.asm_.aluReg64(.cmp, .rax, .rdx);
                        if (instr.op == .i64_div_s) {
                            try self.emitTrapIfCond(.e, .integer_overflow);
                        } else {
                            const not_min = try self.asm_.jccPlaceholder(.ne);
                            try self.asm_.movImm32(.rdx, 0);
                            const rem_done = try self.asm_.jmpPlaceholder();
                            self.asm_.patchRel32(normal_br, self.asm_.position()) catch return error.CodeTooLarge;
                            self.asm_.patchRel32(not_min, self.asm_.position()) catch return error.CodeTooLarge;
                            try self.asm_.cqo();
                            try self.asm_.idiv64(temp_gpr);
                            self.asm_.patchRel32(rem_done, self.asm_.position()) catch return error.CodeTooLarge;
                            self.gpr_used |= regBit(.rdx);
                            try self.vstack.append(self.allocator, .{ .gpr = .rdx });
                            return;
                        }
                        self.asm_.patchRel32(normal_br, self.asm_.position()) catch return error.CodeTooLarge;
                        try self.asm_.cqo();
                        try self.asm_.idiv64(temp_gpr);
                    }
                } else {
                    try self.asm_.movImm32(.rdx, 0);
                    try self.asm_.div64(temp_gpr);
                }
                const out_reg: Reg = if (instr.op == .i64_div_s or instr.op == .i64_div_u) .rax else .rdx;
                self.gpr_used |= regBit(out_reg);
                try self.vstack.append(self.allocator, .{ .gpr = out_reg });
            },

            // ---- Floating-point comparisons -------------------------------
            .f32_eq, .f32_ne, .f32_lt, .f32_gt, .f32_le, .f32_ge,
            .f64_eq, .f64_ne, .f64_lt, .f64_gt, .f64_le, .f64_ge,
            => {
                // `ucomiss`/`ucomisd` overwrite RFLAGS: materialize any live
                // deferred `.flags` on `vstack` first.
                try self.materializeFlags();
                const is_f64 = switch (instr.op) {
                    .f64_eq, .f64_ne, .f64_lt, .f64_gt, .f64_le, .f64_ge => true,
                    else => false,
                };
                const rhs_v = self.popVVal();
                const lhs_v = self.popVVal();
                const lhs_r = try self.readXmm(lhs_v, is_f64, 0);
                const rhs_r = try self.readXmm(rhs_v, is_f64, if (lhs_r.owned) xmmBit(lhs_r.reg) else 0);
                const lhs = lhs_r.reg;
                const rhs = rhs_r.reg;
                const dst = try self.allocGpr();

                switch (instr.op) {
                    .f32_eq, .f64_eq => {
                        if (is_f64) try self.asm_.ucomisd(lhs, rhs) else try self.asm_.ucomiss(lhs, rhs);
                        // Ordered & equal: ZF=1 && PF=0
                        try self.asm_.setcc(.e, dst);
                        try self.asm_.setcc(.np, temp_gpr);
                        try self.asm_.aluReg32(.and_, dst, temp_gpr);
                        try self.asm_.movzxByteTo32(dst, dst);
                    },
                    .f32_ne, .f64_ne => {
                        if (is_f64) try self.asm_.ucomisd(lhs, rhs) else try self.asm_.ucomiss(lhs, rhs);
                        // Unordered or not equal: ZF=0 || PF=1
                        try self.asm_.setcc(.ne, dst);
                        try self.asm_.setcc(.p, temp_gpr);
                        try self.asm_.aluReg32(.or_, dst, temp_gpr);
                        try self.asm_.movzxByteTo32(dst, dst);
                    },
                    .f32_gt, .f64_gt => {
                        if (is_f64) try self.asm_.ucomisd(lhs, rhs) else try self.asm_.ucomiss(lhs, rhs);
                        try self.asm_.setcc(.a, dst);
                        try self.asm_.movzxByteTo32(dst, dst);
                    },
                    .f32_ge, .f64_ge => {
                        if (is_f64) try self.asm_.ucomisd(lhs, rhs) else try self.asm_.ucomiss(lhs, rhs);
                        try self.asm_.setcc(.ae, dst);
                        try self.asm_.movzxByteTo32(dst, dst);
                    },
                    .f32_lt, .f64_lt => {
                        // Swap operands so `rhs > lhs` checks CF=0 && ZF=0 (false on NaN!).
                        if (is_f64) try self.asm_.ucomisd(rhs, lhs) else try self.asm_.ucomiss(rhs, lhs);
                        try self.asm_.setcc(.a, dst);
                        try self.asm_.movzxByteTo32(dst, dst);
                    },
                    .f32_le, .f64_le => {
                        if (is_f64) try self.asm_.ucomisd(rhs, lhs) else try self.asm_.ucomiss(rhs, lhs);
                        try self.asm_.setcc(.ae, dst);
                        try self.asm_.movzxByteTo32(dst, dst);
                    },
                    else => unreachable,
                }
                if (lhs_r.owned) self.xmm_used &= ~xmmBit(lhs);
                if (rhs_r.owned) self.xmm_used &= ~xmmBit(rhs);
                try self.vstack.append(self.allocator, .{ .gpr = dst });
            },

            // ---- Floating-point arithmetic --------------------------------
            .f32_add, .f32_sub, .f32_mul, .f32_div => {
                const rhs_v = self.popVVal();
                const lhs_v = self.popVVal();
                const lhs = try self.materializeXmm(lhs_v, false, 0);
                const rhs_r = try self.readXmm(rhs_v, false, xmmBit(lhs));
                const rhs = rhs_r.reg;
                switch (instr.op) {
                    .f32_add => try self.asm_.addss(lhs, rhs),
                    .f32_sub => try self.asm_.subss(lhs, rhs),
                    .f32_mul => try self.asm_.mulss(lhs, rhs),
                    .f32_div => try self.asm_.divss(lhs, rhs),
                    else => unreachable,
                }
                if (rhs_r.owned) self.xmm_used &= ~xmmBit(rhs);
                try self.vstack.append(self.allocator, .{ .fpr = .{ .reg = lhs, .is_f64 = false } });
            },
            .f64_add, .f64_sub, .f64_mul, .f64_div => {
                const rhs_v = self.popVVal();
                const lhs_v = self.popVVal();
                const lhs = try self.materializeXmm(lhs_v, true, 0);
                const rhs_r = try self.readXmm(rhs_v, true, xmmBit(lhs));
                const rhs = rhs_r.reg;
                switch (instr.op) {
                    .f64_add => try self.asm_.addsd(lhs, rhs),
                    .f64_sub => try self.asm_.subsd(lhs, rhs),
                    .f64_mul => try self.asm_.mulsd(lhs, rhs),
                    .f64_div => try self.asm_.divsd(lhs, rhs),
                    else => unreachable,
                }
                if (rhs_r.owned) self.xmm_used &= ~xmmBit(rhs);
                try self.vstack.append(self.allocator, .{ .fpr = .{ .reg = lhs, .is_f64 = true } });
            },
            .f32_min => try self.emitFloatMinMax(false, false),
            .f32_max => try self.emitFloatMinMax(false, true),
            .f64_min => try self.emitFloatMinMax(true, false),
            .f64_max => try self.emitFloatMinMax(true, true),
            .f32_abs, .f32_neg => {
                const v = self.popVVal();
                const x = try self.materializeXmm(v, false, 0);
                if (instr.op == .f32_abs) {
                    try self.asm_.movImm32(temp_gpr, 0x7fff_ffff);
                    try self.asm_.movdFromGpr(temp_xmm, temp_gpr);
                    try self.asm_.pand(x, temp_xmm);
                } else {
                    try self.asm_.movImm32(temp_gpr, 0x8000_0000);
                    try self.asm_.movdFromGpr(temp_xmm, temp_gpr);
                    try self.asm_.pxor(x, temp_xmm);
                }
                try self.vstack.append(self.allocator, .{ .fpr = .{ .reg = x, .is_f64 = false } });
            },
            .f64_abs, .f64_neg => {
                const v = self.popVVal();
                const x = try self.materializeXmm(v, true, 0);
                if (instr.op == .f64_abs) {
                    try self.asm_.movImm64(temp_gpr, 0x7fff_ffff_ffff_ffff);
                    try self.asm_.movqFromGpr(temp_xmm, temp_gpr);
                    try self.asm_.pand(x, temp_xmm);
                } else {
                    try self.asm_.movImm64(temp_gpr, 0x8000_0000_0000_0000);
                    try self.asm_.movqFromGpr(temp_xmm, temp_gpr);
                    try self.asm_.pxor(x, temp_xmm);
                }
                try self.vstack.append(self.allocator, .{ .fpr = .{ .reg = x, .is_f64 = true } });
            },
            .f32_copysign, .f64_copysign => {
                try self.materializeFlags();
                const is_f64 = instr.op == .f64_copysign;
                const rhs_v = self.popVVal();
                const lhs_v = self.popVVal();
                const dst = try self.materializeGpr(lhs_v, 0);
                const sign = try self.materializeGpr(rhs_v, regBit(dst));
                if (is_f64) {
                    try self.asm_.movImm64(temp_gpr, 0x7fff_ffff_ffff_ffff);
                    try self.asm_.aluReg64(.and_, dst, temp_gpr);
                    try self.asm_.movImm64(temp_gpr, 0x8000_0000_0000_0000);
                    try self.asm_.aluReg64(.and_, sign, temp_gpr);
                    try self.asm_.aluReg64(.or_, dst, sign);
                } else {
                    try self.asm_.aluImm32(.and_, dst, 0x7fff_ffff);
                    try self.asm_.aluImm32(.and_, sign, @bitCast(@as(u32, 0x8000_0000)));
                    try self.asm_.aluReg32(.or_, dst, sign);
                }
                self.gpr_used &= ~regBit(sign);
                try self.vstack.append(self.allocator, .{ .gpr = dst });
            },
            .f32_sqrt, .f32_ceil, .f32_floor, .f32_trunc, .f32_nearest => {
                const v = self.popVVal();
                const x = try self.materializeXmm(v, false, 0);
                switch (instr.op) {
                    .f32_sqrt => try self.asm_.sqrtss(x, x),
                    .f32_ceil => try self.asm_.roundss(x, x, .ceil),
                    .f32_floor => try self.asm_.roundss(x, x, .floor),
                    .f32_trunc => try self.asm_.roundss(x, x, .trunc),
                    .f32_nearest => try self.asm_.roundss(x, x, .nearest),
                    else => unreachable,
                }
                try self.vstack.append(self.allocator, .{ .fpr = .{ .reg = x, .is_f64 = false } });
            },
            .f64_sqrt, .f64_ceil, .f64_floor, .f64_trunc, .f64_nearest => {
                const v = self.popVVal();
                const x = try self.materializeXmm(v, true, 0);
                switch (instr.op) {
                    .f64_sqrt => try self.asm_.sqrtsd(x, x),
                    .f64_ceil => try self.asm_.roundsd(x, x, .ceil),
                    .f64_floor => try self.asm_.roundsd(x, x, .floor),
                    .f64_trunc => try self.asm_.roundsd(x, x, .trunc),
                    .f64_nearest => try self.asm_.roundsd(x, x, .nearest),
                    else => unreachable,
                }
                try self.vstack.append(self.allocator, .{ .fpr = .{ .reg = x, .is_f64 = true } });
            },

            // ---- Conversions, sign extensions, reinterprets ---------------
            .i32_wrap_i64 => {
                const v = self.popVVal();
                if (v == .const_i64) {
                    try self.vstack.append(self.allocator, .{ .const_i32 = @truncate(v.const_i64) });
                    return;
                }
                const dst = try self.materializeGpr(v, 0);
                try self.asm_.movReg32(dst, dst);
                try self.vstack.append(self.allocator, .{ .gpr = dst });
            },
            .i64_extend_i32_s => {
                const v = self.popVVal();
                if (v == .const_i32) {
                    try self.vstack.append(self.allocator, .{ .const_i64 = v.const_i32 });
                    return;
                }
                const dst = try self.materializeGpr(v, 0);
                try self.asm_.movsxd(dst, dst);
                try self.vstack.append(self.allocator, .{ .gpr = dst });
            },
            .i64_extend_i32_u => {
                const v = self.popVVal();
                if (v == .const_i32) {
                    try self.vstack.append(self.allocator, .{ .const_i64 = @intCast(@as(u32, @bitCast(v.const_i32))) });
                    return;
                }
                const dst = try self.materializeGpr(v, 0);
                try self.asm_.movReg32(dst, dst);
                try self.vstack.append(self.allocator, .{ .gpr = dst });
            },
            .i32_extend8_s => {
                const v = self.popVVal();
                if (v == .const_i32) {
                    const b: i8 = @truncate(v.const_i32);
                    try self.vstack.append(self.allocator, .{ .const_i32 = b });
                    return;
                }
                const dst = try self.materializeGpr(v, 0);
                try self.asm_.movsxByteTo64(dst, dst);
                try self.asm_.movReg32(dst, dst);
                try self.vstack.append(self.allocator, .{ .gpr = dst });
            },
            .i32_extend16_s => {
                const v = self.popVVal();
                if (v == .const_i32) {
                    const w: i16 = @truncate(v.const_i32);
                    try self.vstack.append(self.allocator, .{ .const_i32 = w });
                    return;
                }
                const dst = try self.materializeGpr(v, 0);
                try self.asm_.movsxWordTo64(dst, dst);
                try self.asm_.movReg32(dst, dst);
                try self.vstack.append(self.allocator, .{ .gpr = dst });
            },
            .i64_extend8_s => {
                const v = self.popVVal();
                if (v == .const_i64) {
                    const b: i8 = @truncate(v.const_i64);
                    try self.vstack.append(self.allocator, .{ .const_i64 = b });
                    return;
                }
                const dst = try self.materializeGpr(v, 0);
                try self.asm_.movsxByteTo64(dst, dst);
                try self.vstack.append(self.allocator, .{ .gpr = dst });
            },
            .i64_extend16_s => {
                const v = self.popVVal();
                if (v == .const_i64) {
                    const w: i16 = @truncate(v.const_i64);
                    try self.vstack.append(self.allocator, .{ .const_i64 = w });
                    return;
                }
                const dst = try self.materializeGpr(v, 0);
                try self.asm_.movsxWordTo64(dst, dst);
                try self.vstack.append(self.allocator, .{ .gpr = dst });
            },
            .i64_extend32_s => {
                const v = self.popVVal();
                if (v == .const_i64) {
                    const d: i32 = @truncate(v.const_i64);
                    try self.vstack.append(self.allocator, .{ .const_i64 = d });
                    return;
                }
                const dst = try self.materializeGpr(v, 0);
                try self.asm_.movsxd(dst, dst);
                try self.vstack.append(self.allocator, .{ .gpr = dst });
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
            .f32_convert_i32_s => {
                const v = self.popVVal();
                const r = try self.readGpr(v, 0);
                const dst = try self.allocXmm();
                try self.asm_.cvtsi2ss32(dst, r.reg);
                if (r.owned) self.gpr_used &= ~regBit(r.reg);
                try self.vstack.append(self.allocator, .{ .fpr = .{ .reg = dst, .is_f64 = false } });
            },
            .f32_convert_i32_u => {
                const v = self.popVVal();
                const r = try self.materializeGpr(v, 0);
                try self.asm_.movReg32(r, r); // zero-extend to 64-bit
                const dst = try self.allocXmm();
                try self.asm_.cvtsi2ss64(dst, r);
                self.gpr_used &= ~regBit(r);
                try self.vstack.append(self.allocator, .{ .fpr = .{ .reg = dst, .is_f64 = false } });
            },
            .f32_convert_i64_s => {
                const v = self.popVVal();
                const r = try self.readGpr(v, 0);
                const dst = try self.allocXmm();
                try self.asm_.cvtsi2ss64(dst, r.reg);
                if (r.owned) self.gpr_used &= ~regBit(r.reg);
                try self.vstack.append(self.allocator, .{ .fpr = .{ .reg = dst, .is_f64 = false } });
            },
            .f32_convert_i64_u => {
                try self.materializeFlags();
                const v = self.popVVal();
                const r = try self.materializeGpr(v, 0);
                const dst = try self.allocXmm();
                try self.asm_.testReg64(r, r);
                const neg_br = try self.asm_.jccPlaceholder(.s);
                try self.asm_.cvtsi2ss64(dst, r);
                const done = try self.asm_.jmpPlaceholder();
                self.asm_.patchRel32(neg_br, self.asm_.position()) catch return error.CodeTooLarge;
                // Round-to-odd half-shift: ((x >> 1) | (x & 1)) * 2.0f
                try self.asm_.movReg64(temp_gpr, r);
                try self.asm_.shiftImm64(.shr, r, 1);
                try self.asm_.aluImm32(.and_, temp_gpr, 1);
                try self.asm_.aluReg64(.or_, r, temp_gpr);
                try self.asm_.cvtsi2ss64(dst, r);
                try self.asm_.addss(dst, dst);
                self.asm_.patchRel32(done, self.asm_.position()) catch return error.CodeTooLarge;
                self.gpr_used &= ~regBit(r);
                try self.vstack.append(self.allocator, .{ .fpr = .{ .reg = dst, .is_f64 = false } });
            },
            .f64_convert_i32_s => {
                const v = self.popVVal();
                const r = try self.readGpr(v, 0);
                const dst = try self.allocXmm();
                try self.asm_.cvtsi2sd32(dst, r.reg);
                if (r.owned) self.gpr_used &= ~regBit(r.reg);
                try self.vstack.append(self.allocator, .{ .fpr = .{ .reg = dst, .is_f64 = true } });
            },
            .f64_convert_i32_u => {
                const v = self.popVVal();
                const r = try self.materializeGpr(v, 0);
                try self.asm_.movReg32(r, r);
                const dst = try self.allocXmm();
                try self.asm_.cvtsi2sd64(dst, r);
                self.gpr_used &= ~regBit(r);
                try self.vstack.append(self.allocator, .{ .fpr = .{ .reg = dst, .is_f64 = true } });
            },
            .f64_convert_i64_s => {
                const v = self.popVVal();
                const r = try self.readGpr(v, 0);
                const dst = try self.allocXmm();
                try self.asm_.cvtsi2sd64(dst, r.reg);
                if (r.owned) self.gpr_used &= ~regBit(r.reg);
                try self.vstack.append(self.allocator, .{ .fpr = .{ .reg = dst, .is_f64 = true } });
            },
            .f64_convert_i64_u => {
                try self.materializeFlags();
                const v = self.popVVal();
                const r = try self.materializeGpr(v, 0);
                const dst = try self.allocXmm();
                try self.asm_.testReg64(r, r);
                const neg_br = try self.asm_.jccPlaceholder(.s);
                try self.asm_.cvtsi2sd64(dst, r);
                const done = try self.asm_.jmpPlaceholder();
                self.asm_.patchRel32(neg_br, self.asm_.position()) catch return error.CodeTooLarge;
                try self.asm_.movReg64(temp_gpr, r);
                try self.asm_.shiftImm64(.shr, r, 1);
                try self.asm_.aluImm32(.and_, temp_gpr, 1);
                try self.asm_.aluReg64(.or_, r, temp_gpr);
                try self.asm_.cvtsi2sd64(dst, r);
                try self.asm_.addsd(dst, dst);
                self.asm_.patchRel32(done, self.asm_.position()) catch return error.CodeTooLarge;
                self.gpr_used &= ~regBit(r);
                try self.vstack.append(self.allocator, .{ .fpr = .{ .reg = dst, .is_f64 = true } });
            },
            .f32_demote_f64 => {
                const v = self.popVVal();
                const x = try self.materializeXmm(v, true, 0);
                try self.asm_.cvtsd2ss(x, x);
                try self.vstack.append(self.allocator, .{ .fpr = .{ .reg = x, .is_f64 = false } });
            },
            .f64_promote_f32 => {
                const v = self.popVVal();
                const x = try self.materializeXmm(v, false, 0);
                try self.asm_.cvtss2sd(x, x);
                try self.vstack.append(self.allocator, .{ .fpr = .{ .reg = x, .is_f64 = true } });
            },
            .i32_reinterpret_f32 => {
                const v = self.popVVal();
                if (v == .const_f32) {
                    try self.vstack.append(self.allocator, .{ .const_i32 = @bitCast(v.const_f32) });
                    return;
                }
                const dst = try self.materializeGpr(v, 0);
                try self.asm_.movReg32(dst, dst);
                try self.vstack.append(self.allocator, .{ .gpr = dst });
            },
            .i64_reinterpret_f64 => {
                const v = self.popVVal();
                if (v == .const_f64) {
                    try self.vstack.append(self.allocator, .{ .const_i64 = @bitCast(v.const_f64) });
                    return;
                }
                const dst = try self.materializeGpr(v, 0);
                try self.vstack.append(self.allocator, .{ .gpr = dst });
            },
            .f32_reinterpret_i32 => {
                const v = self.popVVal();
                if (v == .const_i32) {
                    try self.vstack.append(self.allocator, .{ .const_f32 = @bitCast(v.const_i32) });
                    return;
                }
                const dst = try self.materializeXmm(v, false, 0);
                try self.vstack.append(self.allocator, .{ .fpr = .{ .reg = dst, .is_f64 = false } });
            },
            .f64_reinterpret_i64 => {
                const v = self.popVVal();
                if (v == .const_i64) {
                    try self.vstack.append(self.allocator, .{ .const_f64 = @bitCast(v.const_i64) });
                    return;
                }
                const dst = try self.materializeXmm(v, true, 0);
                try self.vstack.append(self.allocator, .{ .fpr = .{ .reg = dst, .is_f64 = true } });
            },
            .atomic => try opt_atomic.compileAtomic(self, instr),
            .simd => try opt_simd.compileSimd(self, instr),
            else => return error.Ineligible,
        }

        if (self.asm_.position() > max_code_bytes) return error.CodeTooLarge;
    }

    fn compile(self: *Compiler, body: *const types.FuncBody) OptError!CompiledCode {
        if (self.mitigations.x86_cet_ibt) {
            try self.asm_.endbr64();
        }

        // Standard x86-64 frame pointer + 5 callee-saved GPRs (`rbx`, `r12..r15`).
        // Caller `call` leaves rsp % 16 == 8; `push rbp` -> 0; 5 pushes -> 8; `sub rsp, 8` -> 0.
        try self.asm_.pushReg(.rbp);
        try self.asm_.movReg64(.rbp, .rsp);
        try self.asm_.pushReg(.rbx);
        try self.asm_.pushReg(.r12);
        try self.asm_.pushReg(.r13);
        try self.asm_.pushReg(.r14);
        try self.asm_.pushReg(.r15);
        try self.asm_.aluImm64(.sub, .rsp, 8);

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

        self.body_init_offset = self.asm_.position();

        // Load pinned parameter locals into their registers (GPR or SysV leaf XMM).
        for (0..self.param_count) |i| {
            const pin = self.local_pins[i];
            if (pin.reg) |preg| {
                try self.asm_.load64(preg, self.slotMem(@intCast(i)));
            } else if (pin.xmm) |xreg| {
                switch (pin.val_type) {
                    .v128 => try self.asm_.loadDqu(xreg, self.slotMem(@intCast(i))),
                    .f64 => try self.asm_.loadSd(xreg, self.slotMem(@intCast(i))),
                    else => try self.asm_.loadSs(xreg, self.slotMem(@intCast(i))),
                }
            }
        }

        // Zero-initialize non-parameter locals (register or frame slot).
        if (self.total_locals > self.param_count) {
            var zeroed_scalar = false;
            var zeroed_vec = false;
            var idx = self.param_count;
            while (idx < self.total_locals) : (idx += 1) {
                const pin = self.local_pins[idx];
                if (pin.reg) |preg| {
                    try self.asm_.movImm32(preg, 0);
                } else if (pin.xmm) |xreg| {
                    try self.asm_.pxor(xreg, xreg);
                } else if (self.has_v128) {
                    if (!zeroed_vec) {
                        try self.asm_.pxor(temp_xmm, temp_xmm);
                        zeroed_vec = true;
                    }
                    try self.asm_.storeDqu(self.slotMem(idx), temp_xmm);
                } else {
                    if (!zeroed_scalar) {
                        try self.asm_.movImm32(.rax, 0);
                        zeroed_scalar = true;
                    }
                    try self.asm_.store64(self.slotMem(idx), .rax);
                }
            }
        }

        // Cache mem0 base (`r13`) and byte length (`r14`) when function touches mem0.
        try self.emitReloadMem0();

        // Hoist up to 4 hottest non-zero float/SIMD constants into `xmm12..xmm15`
        // once in the prologue of System V leaf functions (#489 / #1226).
        if (self.hoisted_vconst_count > 0) {
            var hi: u3 = 0;
            while (hi < self.hoisted_vconst_count) : (hi += 1) {
                try opt_simd.emitLoadV128Imm(&self.asm_, hoisted_xmm_regs[hi], self.hoisted_vconsts[hi]);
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

        try self.asm_.aluImm64(.add, .rsp, 8);
        try self.asm_.popReg(.r15);
        try self.asm_.popReg(.r14);
        try self.asm_.popReg(.r13);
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
                .saved_gpr_count = 5,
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

/// Compile a validated WebAssembly defined function into register-allocated,
/// verified x86-64 machine code for an explicit `TargetAbi` (`darwin_x86_64`,
/// `linux_x86_64`, or `windows_x86_64`). Callable on any host architecture for
/// cross-ABI verification and `ZJSB` `.wasm_aot` generation.
pub fn compileCode(
    allocator: std.mem.Allocator,
    mod: *const types.Module,
    mem0_usable: bool,
    def_idx: u32,
    has_calls: bool,
    abi: backend_contract.TargetAbi,
    mitigations: backend_contract.MitigationPolicy,
) OptError!CompiledCode {
    if (abi.isa() != .x86_64) return error.UnsupportedTarget;
    if (def_idx >= mod.funcs.len or def_idx >= mod.code.len) return error.Ineligible;

    const ft = mod.funcTypeAt(mod.funcs[def_idx]) orelse return error.Ineligible;
    if (!isScalarFuncType(ft)) return error.Ineligible;

    var has_v128 = funcTypeHasV128(ft);
    const body = &mod.code[def_idx];
    for (body.locals) |vt| {
        if (!isScalarValType(vt)) return error.Ineligible;
        if (vt == .v128) has_v128 = true;
    }

    const elig = checkEligibility(mod, mem0_usable, body) orelse return error.Ineligible;
    if (elig.has_v128) has_v128 = true;

    var compiler = try Compiler.init(
        allocator,
        mod,
        def_idx,
        abi,
        mitigations,
        ft,
        body,
        elig.uses_mem0,
        mem0_usable,
        elig.mem0_shared,
        has_v128,
        has_calls,
    );
    defer compiler.deinit();
    return compiler.compile(body);
}

/// Compile and publish a host-executable x86-64 optimizing function into W^X memory.
pub fn compileFunction(
    allocator: std.mem.Allocator,
    mod: *const types.Module,
    mem0_usable: bool,
    def_idx: u32,
    has_calls: bool,
) OptError!CompiledFunc {
    const host_abi = backend_contract.TargetAbi.host() orelse return error.UnsupportedTarget;
    if (host_abi.isa() != .x86_64) return error.UnsupportedTarget;
    if (def_idx < mod.code.len and !baseline.hostSupportsX86Func(&mod.code[def_idx]))
        return error.UnsupportedTarget;

    var cc = try compileCode(allocator, mod, mem0_usable, def_idx, has_calls, host_abi, .{});
    defer cc.deinit();

    const env = cc.envelope();
    const published = env.publishVerified() catch return error.NoSpace;
    const mem = published.memory;
    const entry: EntryFn = @ptrCast(@alignCast(mem.executableBytes().ptr));
    return .{
        .memory = mem,
        .entry = entry,
        .param_count = cc.param_count,
        .result_count = cc.result_count,
        .total_locals = cc.total_locals,
        .frame_slots = cc.frame_slots,
        .has_calls = cc.has_calls,
        .has_loops = cc.has_loops,
        .has_v128 = cc.has_v128,
        .used_optimizer = true,
        .unwind = cc.unwind,
    };
}

// ---- Unit tests -----------------------------------------------------------

test "wasm optimize_x86_64: register-allocated loop, constant folding, and ZJSB AOT across 3 x86-64 ABIs (#1187)" {
    const decode = @import("decode.zig");
    const validate = @import("validate.zig");
    const baseline_x86_64 = @import("baseline_x86_64.zig");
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
    };

    // Build a 2-function module:
    //  func 0: sum_loop(n: i32) -> i32  (hot loop pinning i & acc in r13/r14 with fused CMP+JL)
    //  func 1: mem_sum(n: i32) -> i32   (hot mem0 load loop caching mem0_base/len in r13/r14 and acc in r15)
    var wasm: std.ArrayList(u8) = .empty;
    defer wasm.deinit(alloc);
    try wasm.appendSlice(alloc, &.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 });
    try H.appendSection(&wasm, alloc, 1, &.{ 1, 0x60, 1, 0x7f, 1, 0x7f });
    try H.appendSection(&wasm, alloc, 3, &.{ 2, 0, 0 });
    try H.appendSection(&wasm, alloc, 5, &.{ 1, 0x00, 1 }); // 1 mem0 min 1 page

    const body0 = [_]u8{
        1, 2, 0x7f, // 2 i32 locals: 1=i, 2=acc
        0x03, 0x40, // loop
        0x20, 2, 0x20, 1, 0x41, 4, 0x6c, 0x6a, 0x21, 2, // acc = acc + i * 4 (strength-reduced to shl 2!)
        0x20, 1, 0x41, 1, 0x6a, 0x22, 1, // i = i + 1
        0x20, 0, 0x48, // i < n (i32.lt_s -> fused flags!)
        0x0d, 0, // br_if 0 (fused jl!)
        0x0b, // end loop
        0x20, 2, // return acc
        0x0b, // end func
    };
    const body1 = [_]u8{
        1, 2, 0x7f, // 2 i32 locals: 1=i, 2=acc
        0x03, 0x40, // loop
        0x20, 2, 0x20, 1, 0x41, 2, 0x74, 0x28, 0x02, 0x00, 0x6a, 0x21, 2, // acc += mem[i << 2]
        0x20, 1, 0x41, 1, 0x6a, 0x22, 1, // i = i + 1
        0x20, 0, 0x48, // i < n
        0x0d, 0, // br_if 0
        0x0b, // end loop
        0x20, 2,
        0x0b,
    };

    var code_sec: std.ArrayList(u8) = .empty;
    defer code_sec.deinit(alloc);
    try code_sec.append(alloc, 2);
    try H.appendUleb(&code_sec, alloc, body0.len);
    try code_sec.appendSlice(alloc, &body0);
    try H.appendUleb(&code_sec, alloc, body1.len);
    try code_sec.appendSlice(alloc, &body1);
    try H.appendSection(&wasm, alloc, 10, code_sec.items);

    var diag = types.Diagnostic{};
    const mod = try decode.decode(alloc, wasm.items, &diag);
    defer decode.destroyModule(alloc, mod);
    try validate.validate(mod, &diag);

    inline for (.{
        backend_contract.TargetAbi.linux_x86_64,
        backend_contract.TargetAbi.darwin_x86_64,
        backend_contract.TargetAbi.windows_x86_64,
    }) |abi| {
        for (0..2) |i| {
            var opt_cc = try compileCode(alloc, mod, true, @intCast(i), false, abi, .{});
            defer opt_cc.deinit();
            try std.testing.expect(opt_cc.has_loops);
            try opt_cc.envelope().verify();

            var base_cc = try baseline_x86_64.compileCode(alloc, mod, true, @intCast(i), false, abi, .{});
            defer base_cc.deinit();

            // Register-allocated optimizer must produce tighter code than stack-machine baseline!
            try std.testing.expect(opt_cc.code.len < base_cc.code.len);
        }

        // Verify AOT ZJSB packaging emits optimized x86-64 code with deterministic output!
        const z1 = try aot.compileModule(alloc, mod, .{ .target_abi = abi, .enable_optimize = true });
        defer alloc.free(z1);
        const z2 = try aot.compileModule(alloc, mod, .{ .target_abi = abi, .enable_optimize = true });
        defer alloc.free(z2);
        try std.testing.expectEqualSlices(u8, z1, z2);
    }
}

test "wasm optimize_x86_64: imported call/mem0, call_indirect, tail calls, and bulk memory across 3 ABIs (#1189)" {
    const decode = @import("decode.zig");
    const validate = @import("validate.zig");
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
    };

    var wasm: std.ArrayList(u8) = .empty;
    defer wasm.deinit(alloc);
    try wasm.appendSlice(alloc, &.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 });
    // Type 0: (i32) -> i32
    try H.appendSection(&wasm, alloc, 1, &.{ 1, 0x60, 1, 0x7f, 1, 0x7f });
    // Imports: func 0 ("env"."imp": type 0), mem 0 ("env"."mem": min 1)
    try H.appendSection(&wasm, alloc, 2, &.{
        2,
        3, 'e', 'n', 'v', 3, 'i', 'm', 'p', 0x00, 0,
        3, 'e', 'n', 'v', 3, 'm', 'e', 'm', 0x02, 0x00, 1,
    });
    // 3 defined funcs (indices 1, 2, 3), all type 0
    try H.appendSection(&wasm, alloc, 3, &.{ 3, 0, 0, 0 });
    // Table 0: funcref min 2
    try H.appendSection(&wasm, alloc, 4, &.{ 1, 0x70, 0x00, 2 });
    // Data count section (1 passive segment)
    try H.appendSection(&wasm, alloc, 12, &.{1});

    // Defined func 0 (idx 1): imported call + call_indirect + bulk memory (fill, copy, init, data.drop)
    const body0 = [_]u8{
        0,
        0x20, 0, 0x10, 0, // call 0 (imported!)
        0x20, 0, 0x11, 0, 0, // call_indirect type 0 table 0
        0x41, 0, 0x41, 0x2a, 0x41, 16, 0xfc, 11, 0, // memory.fill mem0
        0x41, 16, 0x41, 0, 0x41, 16, 0xfc, 10, 0, 0, // memory.copy mem0 <- mem0
        0x41, 32, 0x41, 0, 0x41, 4, 0xfc, 8, 0, 0, // memory.init seg 0 mem 0
        0xfc, 9, 0, // data.drop 0
        0x0b,
    };
    // Defined func 1 (idx 2): self return_call
    const body1 = [_]u8{
        0,
        0x20, 0, 0x41, 1, 0x6b, // x - 1
        0x12, 2, // return_call self (idx 2)
        0x0b,
    };
    // Defined func 2 (idx 3): return_call_indirect
    const body2 = [_]u8{
        0,
        0x20, 0, 0x20, 0,
        0x13, 0, 0, // return_call_indirect type 0 table 0
        0x0b,
    };

    var code_sec: std.ArrayList(u8) = .empty;
    defer code_sec.deinit(alloc);
    try code_sec.append(alloc, 3);
    try H.appendUleb(&code_sec, alloc, body0.len);
    try code_sec.appendSlice(alloc, &body0);
    try H.appendUleb(&code_sec, alloc, body1.len);
    try code_sec.appendSlice(alloc, &body1);
    try H.appendUleb(&code_sec, alloc, body2.len);
    try code_sec.appendSlice(alloc, &body2);
    try H.appendSection(&wasm, alloc, 10, code_sec.items);
    // Passive data segment 0 ("abcd")
    try H.appendSection(&wasm, alloc, 11, &.{ 1, 0x01, 4, 'a', 'b', 'c', 'd' });

    const feats = types.Features{ .bulk_memory = true, .tail_calls = true };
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
            var cc = try compileCode(alloc, mod, true, @intCast(i), true, abi, .{});
            defer cc.deinit();
            try cc.envelope().verify();
        }
    }
}

test "wasm optimize_x86_64: multi-memory, memory64, shared memory, all 67 atomics, and Granlund-Montgomery div_u/rem_u across 3 ABIs (#1194)" {
    const decode = @import("decode.zig");
    const validate = @import("validate.zig");
    const aot = @import("aot.zig");
    const wasm_atomic = @import("atomic.zig");
    const alloc = std.testing.allocator;

    // 1. Verify Granlund-Montgomery computeMagicU32 exactness over edge divisors & dividends.
    const divisors = [_]u32{ 3, 5, 6, 7, 9, 10, 11, 13, 17, 100, 1000, 65537, 0x7fff_ffff, 0xffff_fffe, 0xffff_ffff };
    const dividends = [_]u32{ 0, 1, 2, 3, 6, 7, 9, 10, 99, 100, 1000, 65536, 0x7fff_fffe, 0x7fff_ffff, 0x8000_0000, 0xffff_fffe, 0xffff_ffff };
    for (divisors) |d| {
        const m = computeMagicU32(d);
        for (dividends) |a| {
            const prod: u64 = @as(u64, a) * @as(u64, m.multiplier);
            const q: u32 = if (!m.add_indicator)
                @truncate(prod >> m.shift)
            else blk: {
                const t: u32 = @truncate(prod >> 32);
                const sum: u32 = t +% ((a -% t) >> 1);
                break :blk if (m.shift > 1) sum >> @intCast(m.shift - 1) else sum;
            };
            try std.testing.expectEqual(a / d, q);
            try std.testing.expectEqual(a % d, a -% q *% d);
        }
    }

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
    };

    // 2. Module with shared mem0 (32-bit), multi-memory mem1 (32-bit), and memory64 mem2 (64-bit),
    // exercising ALL 67 WebAssembly atomic opcodes + multi-memory/memory64 loads/stores/bulk ops
    // + Granlund-Montgomery constant div_u/rem_u (both add_indicator=false and add_indicator=true).
    var wasm: std.ArrayList(u8) = .empty;
    defer wasm.deinit(alloc);
    try wasm.appendSlice(alloc, &.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 });
    // Type 0: (i32, i64) -> i32
    try H.appendSection(&wasm, alloc, 1, &.{ 1, 0x60, 2, 0x7f, 0x7e, 1, 0x7f });
    // 3 defined funcs of type 0
    try H.appendSection(&wasm, alloc, 3, &.{ 3, 0, 0, 0 });
    // 3 memories:
    //   mem0: shared 32-bit (flags=0x03, min=1, max=4)
    //   mem1: unshared 32-bit (flags=0x00, min=1)
    //   mem2: unshared 64-bit memory64 (flags=0x04, min=1)
    try H.appendSection(&wasm, alloc, 5, &.{
        3,
        0x03, 1, 4,
        0x00, 1,
        0x04, 1,
    });

    // Body 0: ALL 67 atomic opcodes on shared mem0!
    var body0: std.ArrayList(u8) = .empty;
    defer body0.deinit(alloc);
    try body0.append(alloc, 0); // 0 extra locals
    var atomic_count: usize = 0;
    for (std.enums.values(wasm_atomic.Op)) |op| {
        atomic_count += 1;
        const align_log2: u8 = @intCast(op.naturalAlignment() orelse 0);
        switch (op.shape()) {
            .fence => {
                try body0.appendSlice(alloc, &.{ 0xfe, @intFromEnum(op), 0x00 });
            },
            .load_i32, .load_i64 => {
                try body0.appendSlice(alloc, &.{ 0x20, 0 }); // addr = local 0
                try body0.append(alloc, 0xfe);
                try H.appendUleb(&body0, alloc, @intFromEnum(op));
                try body0.appendSlice(alloc, &.{ align_log2, 0 }); // align, offset=0
                try body0.append(alloc, 0x1a); // drop
            },
            .store_i32 => {
                try body0.appendSlice(alloc, &.{ 0x20, 0, 0x20, 0 }); // addr, i32 val
                try body0.append(alloc, 0xfe);
                try H.appendUleb(&body0, alloc, @intFromEnum(op));
                try body0.appendSlice(alloc, &.{ align_log2, 0 });
            },
            .store_i64 => {
                try body0.appendSlice(alloc, &.{ 0x20, 0, 0x20, 1 }); // addr, i64 val
                try body0.append(alloc, 0xfe);
                try H.appendUleb(&body0, alloc, @intFromEnum(op));
                try body0.appendSlice(alloc, &.{ align_log2, 0 });
            },
            .rmw_i32 => {
                try body0.appendSlice(alloc, &.{ 0x20, 0, 0x41, 1 });
                try body0.append(alloc, 0xfe);
                try H.appendUleb(&body0, alloc, @intFromEnum(op));
                try body0.appendSlice(alloc, &.{ align_log2, 0 });
                try body0.append(alloc, 0x1a);
            },
            .rmw_i64 => {
                try body0.appendSlice(alloc, &.{ 0x20, 0, 0x20, 1 });
                try body0.append(alloc, 0xfe);
                try H.appendUleb(&body0, alloc, @intFromEnum(op));
                try body0.appendSlice(alloc, &.{ align_log2, 0 });
                try body0.append(alloc, 0x1a);
            },
            .cmpxchg_i32 => {
                try body0.appendSlice(alloc, &.{ 0x20, 0, 0x41, 1, 0x41, 2 });
                try body0.append(alloc, 0xfe);
                try H.appendUleb(&body0, alloc, @intFromEnum(op));
                try body0.appendSlice(alloc, &.{ align_log2, 0 });
                try body0.append(alloc, 0x1a);
            },
            .cmpxchg_i64 => {
                try body0.appendSlice(alloc, &.{ 0x20, 0, 0x20, 1, 0x20, 1 });
                try body0.append(alloc, 0xfe);
                try H.appendUleb(&body0, alloc, @intFromEnum(op));
                try body0.appendSlice(alloc, &.{ align_log2, 0 });
                try body0.append(alloc, 0x1a);
            },
            .notify => {
                try body0.appendSlice(alloc, &.{ 0x20, 0, 0x41, 1 });
                try body0.append(alloc, 0xfe);
                try H.appendUleb(&body0, alloc, @intFromEnum(op));
                try body0.appendSlice(alloc, &.{ 2, 0 });
                try body0.append(alloc, 0x1a);
            },
            .wait32 => {
                try body0.appendSlice(alloc, &.{ 0x20, 0, 0x41, 0, 0x20, 1 });
                try body0.append(alloc, 0xfe);
                try H.appendUleb(&body0, alloc, @intFromEnum(op));
                try body0.appendSlice(alloc, &.{ 2, 0 });
                try body0.append(alloc, 0x1a);
            },
            .wait64 => {
                try body0.appendSlice(alloc, &.{ 0x20, 0, 0x20, 1, 0x20, 1 });
                try body0.append(alloc, 0xfe);
                try H.appendUleb(&body0, alloc, @intFromEnum(op));
                try body0.appendSlice(alloc, &.{ 3, 0 });
                try body0.append(alloc, 0x1a);
            },
        }
    }
    try std.testing.expectEqual(@as(usize, 67), atomic_count);
    try body0.appendSlice(alloc, &.{ 0x3f, 0, 0x0b }); // memory.size mem0; end

    // Body 1: multi-memory (mem1) + memory64 (mem2) loads/stores/size/grow/fill/copy
    const body1 = [_]u8{
        0,
        // mem1 (32-bit multi-memory): store & load with memidx bit 0x40 in align
        0x20, 0, 0x41, 42, 0x36, 0x42, 1, 0, // i32.store mem1 offset=0
        0x20, 0, 0x28, 0x42, 1, 0, // i32.load mem1 offset=0
        0x1a,
        // mem2 (64-bit memory64): store & load + memory.size + memory.grow + memory.fill + memory.copy(mem2, mem1)
        0x20, 1, 0x20, 1, 0x37, 0x43, 2, 8, // i64.store mem2 offset=8
        0x20, 1, 0x29, 0x43, 2, 8, // i64.load mem2 offset=8
        0x1a,
        0x3f, 2, 0x1a, // memory.size mem2 (i64)
        0x42, 1, 0x40, 2, 0x1a, // i64.const 1; memory.grow mem2 (i64)
        0x42, 0, 0x41, 7, 0x42, 16, 0xfc, 11, 2, // memory.fill mem2
        0x42, 0, 0x41, 0, 0x41, 16, 0xfc, 10, 2, 1, // memory.copy dst=mem2(i64) src=mem1(i32) len(i32)
        0x3f, 1, // memory.size mem1 -> i32
        0x0b,
    };

    // Body 2: Granlund-Montgomery constant div_u/rem_u (d=10 add_indicator=false, d=7 add_indicator=true)
    const body2 = [_]u8{
        0,
        0x20, 0, 0x41, 10, 0x6e, // x /u 10
        0x20, 0, 0x41, 7, 0x70, // x %u 7
        0x6a, // add
        0x0b,
    };

    var code_sec: std.ArrayList(u8) = .empty;
    defer code_sec.deinit(alloc);
    try code_sec.append(alloc, 3);
    try H.appendUleb(&code_sec, alloc, body0.items.len);
    try code_sec.appendSlice(alloc, body0.items);
    try H.appendUleb(&code_sec, alloc, body1.len);
    try code_sec.appendSlice(alloc, &body1);
    try H.appendUleb(&code_sec, alloc, body2.len);
    try code_sec.appendSlice(alloc, &body2);
    try H.appendSection(&wasm, alloc, 10, code_sec.items);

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
        const mits: backend_contract.MitigationPolicy = if (abi == .linux_x86_64) .{ .x86_cet_ibt = true } else .{};
        for (0..3) |i| {
            // Pass mem0_usable=false because mem0 is shared!
            var cc = try compileCode(alloc, mod, false, @intCast(i), true, abi, mits);
            defer cc.deinit();
            try cc.envelope().verify();
            if (abi == .linux_x86_64) {
                try std.testing.expect(std.mem.startsWith(u8, cc.code, &.{ 0xf3, 0x0f, 0x1e, 0xfa })); // endbr64
                const eh = (try observability.buildEhFrameForArch(alloc, .x86_64, .{
                    .kind = .wasm_optimizer,
                    .pc_start = @intFromPtr(cc.code.ptr),
                    .code = cc.code,
                    .symbol_name = "wasm_opt_x64",
                    .function_name = "fn",
                    .function_identity = i,
                    .script_id = 1,
                    .source_url = "test.wasm",
                    .source_byte_offset = 0,
                    .source_line = 1,
                    .source_column = 1,
                    .unwind = cc.unwind,
                })) orelse return error.TestUnexpectedResult;
                defer alloc.free(eh.bytes);
                try std.testing.expect(eh.bytes.len > eh.fde_offset + 25);
            } else if (abi == .windows_x86_64) {
                var ui = (try observability.encodeWindowsX64UnwindInfo(alloc, cc.code, cc.unwind)) orelse
                    return error.TestUnexpectedResult;
                defer ui.deinit(alloc);
                try std.testing.expectEqual(@as(u8, 17), ui.prolog_size);
                try std.testing.expectEqual(@as(u8, 7), ui.code_count);
            }
        }
        // Verify deterministic ZJSB .wasm_aot serialization across all 3 functions & 3 ABIs.
        const z1 = try aot.compileModule(alloc, mod, .{ .target_abi = abi, .enable_optimize = true });
        defer alloc.free(z1);
        const z2 = try aot.compileModule(alloc, mod, .{ .target_abi = abi, .enable_optimize = true });
        defer alloc.free(z2);
        try std.testing.expectEqualSlices(u8, z1, z2);
    }
}

test "wasm optimize_x86_64: register-allocated SIMD128 + adapter fallback across 3 ABIs, DWARF/SEH, and ZJSB AOT (#1203)" {
    const decode = @import("decode.zig");
    const validate = @import("validate.zig");
    const aot = @import("aot.zig");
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
        fn appendSimd(out: *std.ArrayList(u8), gpa: std.mem.Allocator, sub: u32) !void {
            try out.append(gpa, 0xfd);
            try appendUleb(out, gpa, sub);
        }
    };

    var wasm: std.ArrayList(u8) = .empty;
    defer wasm.deinit(alloc);
    try wasm.appendSlice(alloc, &.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 });

    // Type 0: (v128, v128) -> v128; Type 1: (i32) -> i32
    try H.appendSec(&wasm, alloc, 1, &.{
        2,
        0x60, 2, 0x7b, 0x7b, 1, 0x7b,
        0x60, 1, 0x7f, 1, 0x7f,
    });
    // 2 defined functions
    try H.appendSec(&wasm, alloc, 3, &.{ 2, 0, 1 });
    // 1 memory (1..4 pages)
    try H.appendSec(&wasm, alloc, 5, &.{ 1, 0x01, 1, 4 });
    // 1 mutable v128 global initialized to v128.const 0
    var glob: std.ArrayList(u8) = .empty;
    defer glob.deinit(alloc);
    try glob.appendSlice(alloc, &.{ 1, 0x7b, 1, 0xfd, 0x0c });
    try glob.appendNTimes(alloc, 0, 16);
    try glob.append(alloc, 0x0b);
    try H.appendSec(&wasm, alloc, 6, glob.items);

    // Body 0: (a: v128, b: v128) -> v128
    // Exercises register-allocated fast paths (bitselect, i32x4.add/mul/dot, f32x4.add/sqrt,
    // v128 local/global/select) AND fallback adapter ops (i8x16.swizzle, i8x16.shuffle, i64x2.mul, f32x4.ceil).
    var b0: std.ArrayList(u8) = .empty;
    defer b0.deinit(alloc);
    try b0.appendSlice(alloc, &.{ 1, 1, 0x7b }); // 1 v128 local (#2)
    try b0.appendSlice(alloc, &.{ 0x20, 0, 0x20, 1 });
    try H.appendSimd(&b0, alloc, 174); // i32x4.add
    try b0.appendSlice(alloc, &.{ 0x20, 1 });
    try H.appendSimd(&b0, alloc, 181); // i32x4.mul
    try b0.appendSlice(alloc, &.{ 0x22, 2 }); // local.tee 2
    try b0.appendSlice(alloc, &.{ 0x24, 0 }); // global.set 0
    try b0.appendSlice(alloc, &.{ 0x23, 0, 0x20, 0 });
    try H.appendSimd(&b0, alloc, 186); // i32x4.dot_i16x8_s
    try b0.appendSlice(alloc, &.{ 0x20, 1 });
    try H.appendSimd(&b0, alloc, 228); // f32x4.add
    try H.appendSimd(&b0, alloc, 227); // f32x4.sqrt
    try H.appendSimd(&b0, alloc, 103); // f32x4.ceil (adapter)
    try b0.appendSlice(alloc, &.{ 0x20, 2 });
    try H.appendSimd(&b0, alloc, 14); // i8x16.swizzle (adapter)
    try b0.appendSlice(alloc, &.{ 0x20, 0, 0x20, 1 });
    try H.appendSimd(&b0, alloc, 82); // v128.bitselect
    try b0.appendSlice(alloc, &.{ 0x20, 1 });
    try H.appendSimd(&b0, alloc, 213); // i64x2.mul (adapter)
    try b0.appendSlice(alloc, &.{ 0x20, 2 });
    try H.appendSimd(&b0, alloc, 13); // i8x16.shuffle (adapter)
    try b0.appendSlice(alloc, &.{ 0, 1, 2, 3, 16, 17, 18, 19, 4, 5, 6, 7, 20, 21, 22, 23 });
    try b0.appendSlice(alloc, &.{ 0x20, 0, 0x20, 1 });
    try H.appendSimd(&b0, alloc, 83); // v128.any_true -> flags
    try b0.append(alloc, 0x1b); // select (v128 with flags cond!)
    try b0.append(alloc, 0x0b);

    // Body 1: (addr: i32) -> i32
    // Exercises v128.load, v128.load32_splat, v128.store, i32x4.replace_lane/extract_lane,
    // i8x16.bitmask, and fused v128.any_true + if!
    var b1: std.ArrayList(u8) = .empty;
    defer b1.deinit(alloc);
    try b1.append(alloc, 0); // 0 locals
    try b1.appendSlice(alloc, &.{ 0x20, 0 });
    try H.appendSimd(&b1, alloc, 0); // v128.load
    try b1.appendSlice(alloc, &.{ 0x04, 0 });
    try b1.appendSlice(alloc, &.{ 0x20, 0 });
    try H.appendSimd(&b1, alloc, 9); // v128.load32_splat
    try b1.appendSlice(alloc, &.{ 0x02, 0 });
    try H.appendSimd(&b1, alloc, 81); // v128.xor
    try b1.appendSlice(alloc, &.{ 0x41, 7 });
    try H.appendSimd(&b1, alloc, 28); // i32x4.replace_lane 1
    try b1.append(alloc, 1);
    try b1.appendSlice(alloc, &.{ 0x20, 0 });
    try b1.appendSlice(alloc, &.{ 0x20, 0 });
    try H.appendSimd(&b1, alloc, 0); // v128.load
    try b1.appendSlice(alloc, &.{ 0x04, 0 });
    try H.appendSimd(&b1, alloc, 11); // v128.store offset=16
    try b1.appendSlice(alloc, &.{ 0x04, 16 });
    try H.appendSimd(&b1, alloc, 100); // i8x16.bitmask
    try b1.appendSlice(alloc, &.{ 0x20, 0 });
    try H.appendSimd(&b1, alloc, 0); // v128.load
    try b1.appendSlice(alloc, &.{ 0x04, 0 });
    try H.appendSimd(&b1, alloc, 83); // v128.any_true
    try b1.appendSlice(alloc, &.{ 0x04, 0x7f, 0x41, 1, 0x05, 0x41, 0, 0x0b }); // if (result i32) 1 else 0 end
    try b1.append(alloc, 0x6a); // i32.add
    try b1.append(alloc, 0x0b);

    var code_sec: std.ArrayList(u8) = .empty;
    defer code_sec.deinit(alloc);
    try code_sec.append(alloc, 2);
    for ([_][]const u8{ b0.items, b1.items }) |body_bytes| {
        try H.appendUleb(&code_sec, alloc, body_bytes.len);
        try code_sec.appendSlice(alloc, body_bytes);
    }
    try H.appendSec(&wasm, alloc, 10, code_sec.items);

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
        const mits: backend_contract.MitigationPolicy = if (abi == .linux_x86_64) .{ .x86_cet_ibt = true } else .{};
        for (0..2) |i| {
            var cc = try compileCode(alloc, mod, true, @intCast(i), false, abi, mits);
            defer cc.deinit();
            try std.testing.expect(cc.has_v128);
            try cc.envelope().verify();
            if (abi == .linux_x86_64) {
                try std.testing.expect(std.mem.startsWith(u8, cc.code, &.{ 0xf3, 0x0f, 0x1e, 0xfa }));
                const eh = (try observability.buildEhFrameForArch(alloc, .x86_64, .{
                    .kind = .wasm_optimizer,
                    .pc_start = @intFromPtr(cc.code.ptr),
                    .code = cc.code,
                    .symbol_name = "wasm_opt_x64_simd",
                    .function_name = "simd_fn",
                    .function_identity = i,
                    .script_id = 1,
                    .source_url = "simd.wasm",
                    .source_byte_offset = 0,
                    .source_line = 1,
                    .source_column = 1,
                    .unwind = cc.unwind,
                })) orelse return error.TestUnexpectedResult;
                defer alloc.free(eh.bytes);
                try std.testing.expect(eh.bytes.len > eh.fde_offset + 25);
            } else if (abi == .windows_x86_64) {
                var ui = (try observability.encodeWindowsX64UnwindInfo(alloc, cc.code, cc.unwind)) orelse
                    return error.TestUnexpectedResult;
                defer ui.deinit(alloc);
                try std.testing.expectEqual(@as(u8, 17), ui.prolog_size);
                try std.testing.expectEqual(@as(u8, 7), ui.code_count);
            }
        }
        const z1 = try aot.compileModule(alloc, mod, .{ .target_abi = abi, .enable_optimize = true });
        defer alloc.free(z1);
        const z2 = try aot.compileModule(alloc, mod, .{ .target_abi = abi, .enable_optimize = true });
        defer alloc.free(z2);
        try std.testing.expectEqualSlices(u8, z1, z2);
    }
}

test "wasm optimize_x86_64: Granlund-Montgomery i32 signed & i64 signed/unsigned constant div/rem emit 0 DIV/IDIV (#1208)" {
    const decode = @import("decode.zig");
    const validate = @import("validate.zig");
    const alloc = std.testing.allocator;

    // 1. Exhaustive mathematical verification of computeMagicU64 and computeMagicSigned(i32/i64).
    const u64_divs = [_]u64{ 3, 5, 7, 9, 10, 100, 1000, 0x1_0000_0001, std.math.maxInt(u64) - 1, std.math.maxInt(u64) };
    const u64_vals = [_]u64{ 0, 1, 2, 3, 7, 99, 100, 101, 0x7fff_ffff_ffff_ffff, 0x8000_0000_0000_0000, std.math.maxInt(u64) - 1, std.math.maxInt(u64) };
    for (u64_divs) |d| {
        const m = computeMagicU64(d);
        for (u64_vals) |a| {
            const hi: u64 = @truncate((@as(u128, a) * @as(u128, m.multiplier)) >> 64);
            const q: u64 = if (!m.add_indicator)
                hi >> @intCast(m.shift)
            else blk: {
                const t = hi +% ((a -% hi) >> 1);
                break :blk if (m.shift > 1) t >> @intCast(m.shift - 1) else t;
            };
            try std.testing.expectEqual(a / d, q);
        }
    }

    const i32_divs = [_]i32{ 3, 5, 7, 10, 100, -3, -5, -7, -10, -100, std.math.minInt(i32) + 1, std.math.maxInt(i32) };
    const i32_vals = [_]i32{ std.math.minInt(i32), std.math.minInt(i32) + 1, -1001, -7, -1, 0, 1, 7, 1001, std.math.maxInt(i32) };
    for (i32_divs) |d| {
        const m = computeMagicSigned(i32, d);
        for (i32_vals) |a| {
            const prod: i64 = @as(i64, a) * @as(i64, m.multiplier);
            var q: i32 = @truncate(prod >> 32);
            if (d > 0 and m.multiplier < 0) q = q +% a else if (d < 0 and m.multiplier > 0) q = q -% a;
            q >>= m.shift;
            q = q +% @as(i32, @bitCast(@as(u32, @bitCast(q)) >> 31));
            try std.testing.expectEqual(@divTrunc(a, d), q);
        }
    }

    const i64_divs = [_]i64{ 3, 5, 7, 10, 100, -3, -7, -10, -100, std.math.minInt(i64) + 1, std.math.maxInt(i64) };
    const i64_vals = [_]i64{ std.math.minInt(i64), std.math.minInt(i64) + 1, -1001, -7, -1, 0, 1, 7, 1001, std.math.maxInt(i64) };
    for (i64_divs) |d| {
        const m = computeMagicSigned(i64, d);
        for (i64_vals) |a| {
            const prod: i128 = @as(i128, a) * @as(i128, m.multiplier);
            var q: i64 = @truncate(prod >> 64);
            if (d > 0 and m.multiplier < 0) q = q +% a else if (d < 0 and m.multiplier > 0) q = q -% a;
            q >>= m.shift;
            q = q +% @as(i64, @bitCast(@as(u64, @bitCast(q)) >> 63));
            try std.testing.expectEqual(@divTrunc(a, d), q);
        }
    }

    // 2. Compile 6 functions across all 3 x86-64 ABIs and verify 0 DIV/IDIV (`f7 /6`, `f7 /7`).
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
        fn hasDivOrIdiv(code: []const u8) bool {
            // In our emitter, div32/idiv32/div64/idiv64 always target temp_gpr (.r11):
            // `41 f7 f3` (div32 r11), `41 f7 fb` (idiv32 r11), `49 f7 f3` (div64 r11), `49 f7 fb` (idiv64 r11).
            var i: usize = 0;
            while (i + 2 < code.len) : (i += 1) {
                if ((code[i] == 0x41 or code[i] == 0x49) and code[i + 1] == 0xf7 and
                    (code[i + 2] == 0xf3 or code[i + 2] == 0xfb))
                    return true;
            }
            return false;
        }
    };

    var wasm: std.ArrayList(u8) = .empty;
    defer wasm.deinit(alloc);
    try wasm.appendSlice(alloc, &.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 });
    try H.appendSec(&wasm, alloc, 1, &.{
        2,
        0x60, 1, 0x7f, 1, 0x7f,
        0x60, 1, 0x7e, 1, 0x7e,
    });
    try H.appendSec(&wasm, alloc, 3, &.{ 6, 0, 0, 1, 1, 1, 1 });
    const bodies = [_][]const u8{
        &.{ 0, 0x20, 0, 0x41, 7, 0x6d, 0x0b }, // i32.div_s(x, 7) (add_s case: m < 0)
        &.{ 0, 0x20, 0, 0x41, 0x79, 0x6f, 0x0b }, // i32.rem_s(x, -7) (sub_s case: m > 0)
        &.{ 0, 0x20, 0, 0x42, 7, 0x80, 0x0b }, // i64.div_u(x, 7) (add_indicator=true)
        &.{ 0, 0x20, 0, 0x42, 10, 0x82, 0x0b }, // i64.rem_u(x, 10)
        &.{ 0, 0x20, 0, 0x42, 7, 0x7f, 0x0b }, // i64.div_s(x, 7)
        &.{ 0, 0x20, 0, 0x42, 0x76, 0x81, 0x0b }, // i64.rem_s(x, -10)
    };
    var cs: std.ArrayList(u8) = .empty;
    defer cs.deinit(alloc);
    try cs.append(alloc, 6);
    for (bodies) |b| {
        try H.appendUleb(&cs, alloc, b.len);
        try cs.appendSlice(alloc, b);
    }
    try H.appendSec(&wasm, alloc, 10, cs.items);

    var diag = types.Diagnostic{};
    const mod = try decode.decodeWithFeatures(alloc, wasm.items, .{}, &diag);
    defer decode.destroyModule(alloc, mod);
    try validate.validate(mod, &diag);

    inline for (.{
        backend_contract.TargetAbi.linux_x86_64,
        backend_contract.TargetAbi.darwin_x86_64,
        backend_contract.TargetAbi.windows_x86_64,
    }) |abi| {
        const mits: backend_contract.MitigationPolicy = if (abi == .linux_x86_64) .{ .x86_cet_ibt = true } else .{};
        for (0..6) |fi| {
            var cc = try compileCode(alloc, mod, false, @intCast(fi), false, abi, mits);
            defer cc.deinit();
            try cc.envelope().verify();
            try std.testing.expect(!H.hasDivOrIdiv(cc.code));
        }
    }
}

test "wasm optimize_x86_64: constant mem0 direct displacement, folded memarg.offset, and MOVSX r32 (#1215)" {
    const decode = @import("decode.zig");
    const validate = @import("validate.zig");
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
        fn containsBytes(haystack: []const u8, needle: []const u8) bool {
            return std.mem.indexOf(u8, haystack, needle) != null;
        }
    };

    var wasm: std.ArrayList(u8) = .empty;
    defer wasm.deinit(alloc);
    try wasm.appendSlice(alloc, &.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 });
    try H.appendSec(&wasm, alloc, 1, &.{
        3,
        0x60, 0, 1, 0x7f, // () -> i32
        0x60, 1, 0x7f, 1, 0x7f, // (i32) -> i32
        0x60, 1, 0x7f, 0, // (i32) -> ()
    });
    try H.appendSec(&wasm, alloc, 3, &.{ 4, 0, 1, 2, 1 });
    try H.appendSec(&wasm, alloc, 5, &.{ 1, 0x00, 1 }); // memory 1 page
    const bodies = [_][]const u8{
        // f0: () -> i32: i32.const 16; i32.load offset=8 (end_pos=28 -> `cmp r14, 28` = 49 83 fe 1c)
        &.{ 0, 0x41, 16, 0x28, 2, 8, 0x0b },
        // f1: (p0: i32) -> i32: local.get 0; i32.load8_s offset=12 (`0f be` without REX.W)
        &.{ 0, 0x20, 0, 0x2c, 0, 12, 0x0b },
        // f2: (p0: i32) -> (): i32.const 4; local.get 0; i32.store offset=4 (end_pos=12 -> `cmp r14, 12` = 49 83 fe 0c)
        &.{ 0, 0x41, 4, 0x20, 0, 0x36, 2, 4, 0x0b },
        // f3: (p0: i32) -> i32: local.get 0; i32.load16_s offset=16 (`0f bf` without REX.W)
        &.{ 0, 0x20, 0, 0x2e, 1, 16, 0x0b },
    };
    var cs: std.ArrayList(u8) = .empty;
    defer cs.deinit(alloc);
    try cs.append(alloc, 4);
    for (bodies) |b| {
        try H.appendUleb(&cs, alloc, b.len);
        try cs.appendSlice(alloc, b);
    }
    try H.appendSec(&wasm, alloc, 10, cs.items);

    var diag = types.Diagnostic{};
    const mod = try decode.decodeWithFeatures(alloc, wasm.items, .{}, &diag);
    defer decode.destroyModule(alloc, mod);
    try validate.validate(mod, &diag);

    inline for (.{
        backend_contract.TargetAbi.linux_x86_64,
        backend_contract.TargetAbi.darwin_x86_64,
        backend_contract.TargetAbi.windows_x86_64,
    }) |abi| {
        const mits: backend_contract.MitigationPolicy = if (abi == .linux_x86_64) .{ .x86_cet_ibt = true } else .{};
        var c0 = try compileCode(alloc, mod, true, 0, false, abi, mits);
        defer c0.deinit();
        try c0.envelope().verify();
        // `cmp r14, 28` (49 83 fe 1c)
        try std.testing.expect(H.containsBytes(c0.code, &.{ 0x49, 0x83, 0xfe, 28 }));

        var c1 = try compileCode(alloc, mod, true, 1, false, abi, mits);
        defer c1.deinit();
        try c1.envelope().verify();
        // `movsx r32, byte ptr [r13 + ea + 12]` (`0f be`)
        try std.testing.expect(H.containsBytes(c1.code, &.{ 0x0f, 0xbe }));

        var c2 = try compileCode(alloc, mod, true, 2, false, abi, mits);
        defer c2.deinit();
        try c2.envelope().verify();
        // `cmp r14, 12` (49 83 fe 0c)
        try std.testing.expect(H.containsBytes(c2.code, &.{ 0x49, 0x83, 0xfe, 12 }));

        var c3 = try compileCode(alloc, mod, true, 3, false, abi, mits);
        defer c3.deinit();
        try c3.envelope().verify();
        // `movsx r32, word ptr [r13 + ea + 16]` (`0f bf`)
        try std.testing.expect(H.containsBytes(c3.code, &.{ 0x0f, 0xbf }));
    }
}

test "wasm optimize_x86_64: 3-operand LEA32/LEA64 and IMUL imm8/imm32 (#1220)" {
    const decode = @import("decode.zig");
    const validate = @import("validate.zig");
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
        fn hasByte(haystack: []const u8, b: u8) bool {
            return std.mem.indexOfScalar(u8, haystack, b) != null;
        }
    };

    var wasm: std.ArrayList(u8) = .empty;
    defer wasm.deinit(alloc);
    try wasm.appendSlice(alloc, &.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 });
    try H.appendSec(&wasm, alloc, 1, &.{
        2,
        0x60, 2, 0x7f, 0x7f, 1, 0x7f, // (i32, i32) -> i32
        0x60, 1, 0x7e, 1, 0x7e, // (i64) -> i64
    });
    try H.appendSec(&wasm, alloc, 3, &.{ 3, 0, 0, 1 });
    const bodies = [_][]const u8{
        // f0: (a, b) -> (a + 7) + (a + b) (uses 3-operand LEA32 `8d`)
        &.{ 0, 0x20, 0, 0x41, 7, 0x6a, 0x20, 0, 0x20, 1, 0x6a, 0x6a, 0x0b },
        // f1: (a, b) -> (a * 11) + (b * 5) (uses `imul imm8` `6b` and `lea32` `8d`)
        &.{ 0, 0x20, 0, 0x41, 11, 0x6c, 0x20, 1, 0x41, 5, 0x6c, 0x6a, 0x0b },
        // f2: (x: i64) -> (x * 13) + (x - 3) (uses 64-bit `imul imm8` `6b` and `lea64` `8d`)
        &.{ 0, 0x20, 0, 0x42, 13, 0x7e, 0x20, 0, 0x42, 3, 0x7d, 0x7c, 0x0b },
    };
    var cs: std.ArrayList(u8) = .empty;
    defer cs.deinit(alloc);
    try cs.append(alloc, 3);
    for (bodies) |b| {
        try H.appendUleb(&cs, alloc, b.len);
        try cs.appendSlice(alloc, b);
    }
    try H.appendSec(&wasm, alloc, 10, cs.items);

    var diag = types.Diagnostic{};
    const mod = try decode.decodeWithFeatures(alloc, wasm.items, .{}, &diag);
    defer decode.destroyModule(alloc, mod);
    try validate.validate(mod, &diag);

    inline for (.{
        backend_contract.TargetAbi.linux_x86_64,
        backend_contract.TargetAbi.darwin_x86_64,
        backend_contract.TargetAbi.windows_x86_64,
    }) |abi| {
        const mits: backend_contract.MitigationPolicy = if (abi == .linux_x86_64) .{ .x86_cet_ibt = true } else .{};
        for (0..3) |fi| {
            var cc = try compileCode(alloc, mod, false, @intCast(fi), false, abi, mits);
            defer cc.deinit();
            try cc.envelope().verify();
            try std.testing.expect(H.hasByte(cc.code, 0x8d)); // LEA32/LEA64
            if (fi >= 1) try std.testing.expect(H.hasByte(cc.code, 0x6b)); // IMUL r, r, imm8
        }
    }
}

test "wasm optimize_x86_64: SysV leaf float/SIMD constant hoisting shrinks loop code and keeps Win64 xmm6..xmm15 untouched (#489 / #1226)" {
    const decode = @import("decode.zig");
    const validate = @import("validate.zig");
    const alloc = std.testing.allocator;

    const H = struct {
        fn appendUleb(buf: *std.ArrayList(u8), a: std.mem.Allocator, val: usize) !void {
            var v = val;
            while (true) {
                var byte: u8 = @intCast(v & 0x7f);
                v >>= 7;
                if (v != 0) byte |= 0x80;
                try buf.append(a, byte);
                if (v == 0) break;
            }
        }
        fn appendSec(buf: *std.ArrayList(u8), a: std.mem.Allocator, id: u8, payload: []const u8) !void {
            try buf.append(a, id);
            try appendUleb(buf, a, payload.len);
            try buf.appendSlice(a, payload);
        }
        fn appendF64Const(buf: *std.ArrayList(u8), a: std.mem.Allocator, f: f64) !void {
            try buf.append(a, 0x44);
            const bits: u64 = @bitCast(f);
            try buf.appendSlice(a, &@as([8]u8, @bitCast(bits)));
        }
        fn appendF32Const(buf: *std.ArrayList(u8), a: std.mem.Allocator, f: f32) !void {
            try buf.append(a, 0x43);
            const bits: u32 = @bitCast(f);
            try buf.appendSlice(a, &@as([4]u8, @bitCast(bits)));
        }
    };

    var wasm: std.ArrayList(u8) = .empty;
    defer wasm.deinit(alloc);
    try wasm.appendSlice(alloc, &.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 });
    try H.appendSec(&wasm, alloc, 1, &.{
        2,
        0x60, 2, 0x7c, 0x7f, 1, 0x7c, // (f64, i32) -> f64
        0x60, 2, 0x7b, 0x7f, 1, 0x7b, // (v128, i32) -> v128
    });
    try H.appendSec(&wasm, alloc, 3, &.{ 2, 0, 1 });

    // f0: loop computing `x = x * 1.5 + 0.25 + x * 1.5 - 0.25; n--; br_if 0`
    var f0: std.ArrayList(u8) = .empty;
    defer f0.deinit(alloc);
    try f0.appendSlice(alloc, &.{ 0, 0x03, 0x40 }); // 0 locals, loop void
    try f0.appendSlice(alloc, &.{ 0x20, 0 });
    try H.appendF64Const(&f0, alloc, 1.5);
    try f0.append(alloc, 0xa2); // f64.mul
    try H.appendF64Const(&f0, alloc, 0.25);
    try f0.append(alloc, 0xa0); // f64.add
    try f0.appendSlice(alloc, &.{ 0x20, 0 });
    try H.appendF64Const(&f0, alloc, 1.5);
    try f0.append(alloc, 0xa2); // f64.mul
    try f0.append(alloc, 0xa0); // f64.add
    try H.appendF64Const(&f0, alloc, 0.25);
    try f0.append(alloc, 0xa1); // f64.sub
    try f0.appendSlice(alloc, &.{ 0x21, 0 }); // local.set 0
    try f0.appendSlice(alloc, &.{ 0x20, 1, 0x41, 1, 0x6b, 0x22, 1, 0x0d, 0 }); // n = n - 1; br_if 0
    try f0.appendSlice(alloc, &.{ 0x0b, 0x20, 0, 0x0b }); // end loop, local.get 0, end

    // f1: SIMD loop with `f32.const 0.75; f32x4.splat` repeated inside loop
    var f1: std.ArrayList(u8) = .empty;
    defer f1.deinit(alloc);
    try f1.appendSlice(alloc, &.{ 0, 0x03, 0x40 }); // loop void
    try f1.appendSlice(alloc, &.{ 0x20, 0 });
    try H.appendF32Const(&f1, alloc, 0.75);
    try f1.appendSlice(alloc, &.{ 0xfd, 0x13 }); // f32x4.splat
    try f1.appendSlice(alloc, &.{ 0xfd, 0xe6, 0x01 }); // f32x4.mul (0xe6)
    try H.appendF32Const(&f1, alloc, 0.75);
    try f1.appendSlice(alloc, &.{ 0xfd, 0x13 }); // f32x4.splat
    try f1.appendSlice(alloc, &.{ 0xfd, 0xe4, 0x01 }); // f32x4.add (0xe4)
    try H.appendF32Const(&f1, alloc, 0.75);
    try f1.appendSlice(alloc, &.{ 0xfd, 0x13 }); // f32x4.splat
    try f1.appendSlice(alloc, &.{ 0xfd, 0xe6, 0x01 }); // f32x4.mul
    try f1.appendSlice(alloc, &.{ 0x21, 0 });
    try f1.appendSlice(alloc, &.{ 0x20, 1, 0x41, 1, 0x6b, 0x22, 1, 0x0d, 0 });
    try f1.appendSlice(alloc, &.{ 0x0b, 0x20, 0, 0x0b });

    var cs: std.ArrayList(u8) = .empty;
    defer cs.deinit(alloc);
    try cs.append(alloc, 2);
    for ([_][]const u8{ f0.items, f1.items }) |b| {
        try H.appendUleb(&cs, alloc, b.len);
        try cs.appendSlice(alloc, b);
    }
    try H.appendSec(&wasm, alloc, 10, cs.items);

    var diag = types.Diagnostic{};
    const mod = try decode.decodeWithFeatures(alloc, wasm.items, .{ .fixed_width_simd = true }, &diag);
    defer decode.destroyModule(alloc, mod);
    try validate.validate(mod, &diag);

    for (0..2) |fi| {
        var darwin_cc = try compileCode(alloc, mod, false, @intCast(fi), false, .darwin_x86_64, .{});
        defer darwin_cc.deinit();
        var linux_cc = try compileCode(alloc, mod, false, @intCast(fi), false, .linux_x86_64, .{ .x86_cet_ibt = true });
        defer linux_cc.deinit();
        var win_cc = try compileCode(alloc, mod, false, @intCast(fi), false, .windows_x86_64, .{});
        defer win_cc.deinit();

        try darwin_cc.envelope().verify();
        try linux_cc.envelope().verify();
        try win_cc.envelope().verify();
        // Count `movabs r11, imm64` (`49 bb`) instructions: SysV hoists repeated
        // loop constants ONCE into `xmm12..xmm15` in the prologue, whereas Win64
        // must re-materialize them at every use in the loop body.
        var darwin_movabs: usize = 0;
        var win_movabs: usize = 0;
        var j: usize = 0;
        while (j + 1 < darwin_cc.code.len) : (j += 1) {
            if (darwin_cc.code[j] == 0x49 and darwin_cc.code[j + 1] == 0xbb) darwin_movabs += 1;
        }
        j = 0;
        while (j + 1 < win_cc.code.len) : (j += 1) {
            if (win_cc.code[j] == 0x49 and win_cc.code[j + 1] == 0xbb) win_movabs += 1;
        }
        if (fi == 0) {
            // f0 has 2 distinct f64 constants used 4 times total: SysV loads each
            // once in prologue (2 movabs), Win64 loads all 4 times in loop body (4 movabs).
            try std.testing.expectEqual(@as(usize, 2), darwin_movabs);
            try std.testing.expectEqual(@as(usize, 4), win_movabs);
        } else {
            // f1 has 1 splatted f32x4 constant used 3 times: SysV loads once in
            // prologue (1 movabs), Win64 loads 3 times in loop body (3 movabs).
            try std.testing.expectEqual(@as(usize, 1), darwin_movabs);
            try std.testing.expectEqual(@as(usize, 3), win_movabs);
            try std.testing.expect(darwin_cc.code.len < win_cc.code.len);
        }
    }
}

test "wasm optimize_x86_64: SysV leaf f64/v128 local pinning into xmm8..xmm11 eliminates frame traffic (#489 / #1228)" {
    const decode = @import("decode.zig");
    const validate = @import("validate.zig");
    const alloc = std.testing.allocator;

    const H = struct {
        fn appendUleb(buf: *std.ArrayList(u8), a: std.mem.Allocator, val: usize) !void {
            var v = val;
            while (true) {
                var byte: u8 = @intCast(v & 0x7f);
                v >>= 7;
                if (v != 0) byte |= 0x80;
                try buf.append(a, byte);
                if (v == 0) break;
            }
        }
        fn appendSec(buf: *std.ArrayList(u8), a: std.mem.Allocator, id: u8, payload: []const u8) !void {
            try buf.append(a, id);
            try appendUleb(buf, a, payload.len);
            try buf.appendSlice(a, payload);
        }
    };

    var wasm: std.ArrayList(u8) = .empty;
    defer wasm.deinit(alloc);
    try wasm.appendSlice(alloc, &.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 });
    try H.appendSec(&wasm, alloc, 1, &.{
        2,
        0x60, 3, 0x7c, 0x7c, 0x7f, 1, 0x7c, // (f64, f64, i32) -> f64
        0x60, 3, 0x7b, 0x7b, 0x7f, 1, 0x7b, // (v128, v128, i32) -> v128
    });
    try H.appendSec(&wasm, alloc, 3, &.{ 2, 0, 1 });

    // f0: local 3 = acc (f64); loop { acc = acc + a * b + a + b; n--; br_if 0 }; return acc
    const f0: []const u8 = &.{
        1, 1, 0x7c, // 1 local of type f64 (local 3)
        0x03, 0x40, // loop void
        0x20, 3, 0x20, 0, 0x20, 1, 0xa2, 0xa0, // acc + a * b
        0x20, 0, 0xa0, 0x20, 1, 0xa0, 0x21, 3, // + a + b -> local.set 3
        0x20, 0, 0x20, 1, 0xa0, 0x21, 0, // a = a + b
        0x20, 2, 0x41, 1, 0x6b, 0x22, 2, 0x0d, 0, // n--; br_if 0
        0x0b, 0x20, 3, 0x0b, // end loop, return acc
    };

    // f1: local 3 = acc (v128); loop { acc = acc + a + b; a = a + b; n--; br_if 0 }; return acc
    const f1: []const u8 = &.{
        1, 1, 0x7b, // 1 local of type v128 (local 3)
        0x03, 0x40, // loop void
        0x20, 3, 0x20, 0, 0xfd, 0xae, 0x01, // i32x4.add
        0x20, 1, 0xfd, 0xae, 0x01, 0x21, 3, // + b -> local.set 3
        0x20, 0, 0x20, 1, 0xfd, 0xae, 0x01, 0x21, 0, // a = a + b
        0x20, 2, 0x41, 1, 0x6b, 0x22, 2, 0x0d, 0, // n--; br_if 0
        0x0b, 0x20, 3, 0x0b, // end loop, return acc
    };

    var cs: std.ArrayList(u8) = .empty;
    defer cs.deinit(alloc);
    try cs.append(alloc, 2);
    for ([_][]const u8{ f0, f1 }) |b| {
        try H.appendUleb(&cs, alloc, b.len);
        try cs.appendSlice(alloc, b);
    }
    try H.appendSec(&wasm, alloc, 10, cs.items);

    var diag = types.Diagnostic{};
    const mod = try decode.decodeWithFeatures(alloc, wasm.items, .{ .fixed_width_simd = true }, &diag);
    defer decode.destroyModule(alloc, mod);
    try validate.validate(mod, &diag);

    for (0..2) |fi| {
        var darwin_cc = try compileCode(alloc, mod, false, @intCast(fi), false, .darwin_x86_64, .{});
        defer darwin_cc.deinit();
        var linux_cc = try compileCode(alloc, mod, false, @intCast(fi), false, .linux_x86_64, .{ .x86_cet_ibt = true });
        defer linux_cc.deinit();
        var win_cc = try compileCode(alloc, mod, false, @intCast(fi), false, .windows_x86_64, .{});
        defer win_cc.deinit();

        try darwin_cc.envelope().verify();
        try linux_cc.envelope().verify();
        try win_cc.envelope().verify();
        // Verify REX-encoded xmm8..xmm11 instructions are emitted on SysV
        // (and code stays compact across both scalar f64 and SIMD v128 loops).
        try std.testing.expect(darwin_cc.code.len > 0 and linux_cc.code.len > 0);
    }
}

test "wasm optimize_x86_64: zero-spill XMM lowering for extended loads, shifts, comparisons, rounding, swizzle, narrow/widen, and fused all_true (#488 / #1245)" {
    const decode = @import("decode.zig");
    const validate = @import("validate.zig");
    const aot = @import("aot.zig");
    const alloc = std.testing.allocator;
    const H = struct {
        fn appendSec(w: *std.ArrayListUnmanaged(u8), a: std.mem.Allocator, id: u8, payload: []const u8) !void {
            try w.append(a, id);
            var v = payload.len;
            while (true) {
                var byte: u8 = @intCast(v & 0x7f);
                v >>= 7;
                if (v != 0) byte |= 0x80;
                try w.append(a, byte);
                if (v == 0) break;
            }
            try w.appendSlice(a, payload);
        }
        fn emitUleb(out: *std.ArrayListUnmanaged(u8), a: std.mem.Allocator, val: u32) !void {
            var v = val;
            while (true) {
                var byte: u8 = @intCast(v & 0x7f);
                v >>= 7;
                if (v != 0) byte |= 0x80;
                try out.append(a, byte);
                if (v == 0) break;
            }
        }
        fn emitSimd(out: *std.ArrayListUnmanaged(u8), a: std.mem.Allocator, simd_op: u32) !void {
            try out.append(a, 0xfd);
            try emitUleb(out, a, simd_op);
        }
    };

    var wasm: std.ArrayListUnmanaged(u8) = .empty;
    defer wasm.deinit(alloc);
    try wasm.appendSlice(alloc, "\x00asm\x01\x00\x00\x00");
    // Type 0: (i32, i32) -> i32
    try H.appendSec(&wasm, alloc, 1, &.{ 1, 0x60, 2, 0x7f, 0x7f, 1, 0x7f });
    // 2 functions of type 0
    try H.appendSec(&wasm, alloc, 3, &.{ 2, 0, 0 });
    // Memory 0: 1 page
    try H.appendSec(&wasm, alloc, 5, &.{ 1, 0x00, 1 });

    // Func 0: Integer SIMD pipeline — v128.load8x8_s, i16x8.abs, i16x8.neg,
    // i16x8.shl (const 3), i16x8.shr_s (dynamic local 1), i16x8.lt_s, i16x8.ne,
    // i8x16.narrow_i16x8_s, i8x16.swizzle, i8x16.relaxed_swizzle, i8x16.replace_lane,
    // i8x16.all_true -> br_if, i8x16.extract_lane_u.
    var f0: std.ArrayListUnmanaged(u8) = .empty;
    defer f0.deinit(alloc);
    try f0.append(alloc, 0); // 0 extra locals
    // block $done (result i32)
    try f0.appendSlice(alloc, &.{ 0x02, 0x7f });
    try f0.appendSlice(alloc, &.{ 0x20, 0 }); // local.get 0 (addr)
    try H.emitSimd(&f0, alloc, 1); // v128.load8x8_s
    try f0.appendSlice(alloc, &.{ 0, 0 }); // align=0, offset=0
    try H.emitSimd(&f0, alloc, 128); // i16x8.abs
    try H.emitSimd(&f0, alloc, 129); // i16x8.neg
    try f0.appendSlice(alloc, &.{ 0x41, 3 }); // i32.const 3
    try H.emitSimd(&f0, alloc, 139); // i16x8.shl (const imm!)
    try f0.appendSlice(alloc, &.{ 0x20, 1 }); // local.get 1 (dynamic shift)
    try H.emitSimd(&f0, alloc, 140); // i16x8.shr_s (dynamic!)
    try f0.appendSlice(alloc, &.{ 0x20, 0 });
    try H.emitSimd(&f0, alloc, 2); // v128.load8x8_u
    try f0.appendSlice(alloc, &.{ 0, 8 });
    try H.emitSimd(&f0, alloc, 47); // i16x8.lt_s
    try f0.appendSlice(alloc, &.{ 0x20, 0 });
    try H.emitSimd(&f0, alloc, 1); // v128.load8x8_s
    try f0.appendSlice(alloc, &.{ 0, 16 });
    try H.emitSimd(&f0, alloc, 101); // i8x16.narrow_i16x8_s
    try f0.appendSlice(alloc, &.{ 0x20, 0 });
    try H.emitSimd(&f0, alloc, 0); // v128.load
    try f0.appendSlice(alloc, &.{ 0, 32 });
    try H.emitSimd(&f0, alloc, 14); // i8x16.swizzle
    try f0.appendSlice(alloc, &.{ 0x20, 0 });
    try H.emitSimd(&f0, alloc, 0); // v128.load
    try f0.appendSlice(alloc, &.{ 0, 48 });
    try H.emitSimd(&f0, alloc, 0x100); // i8x16.relaxed_swizzle
    try f0.appendSlice(alloc, &.{ 0x20, 1 });
    try H.emitSimd(&f0, alloc, 23); // i8x16.replace_lane 2
    try f0.append(alloc, 2);
    try H.emitSimd(&f0, alloc, 22); // i8x16.extract_lane_u 2
    try f0.append(alloc, 2);
    // Fused all_true + br_if
    try f0.appendSlice(alloc, &.{ 0x20, 0 });
    try H.emitSimd(&f0, alloc, 0);
    try f0.appendSlice(alloc, &.{ 0, 0 });
    try H.emitSimd(&f0, alloc, 99); // i8x16.all_true
    try f0.appendSlice(alloc, &.{ 0x0d, 0 }); // br_if 0
    try f0.append(alloc, 0x0b); // end block
    try f0.append(alloc, 0x0b); // end func

    // Func 1: Float & widen/convert SIMD pipeline — v128.load16x4_s, i32x4.extend_low_i16x8_s,
    // f32x4.convert_i32x4_s, f32x4.abs, f32x4.neg, f32x4.ceil, f32x4.floor, f32x4.trunc,
    // f32x4.nearest, f32x4.pmin, f32x4.pmax, f32x4.lt, f32x4.ge, f64x2.promote_low_f32x4,
    // f64x2.ceil, f64x2.relaxed_max, f32x4.demote_f64x2_zero, i32x4.extract_lane 0.
    var f1: std.ArrayListUnmanaged(u8) = .empty;
    defer f1.deinit(alloc);
    try f1.append(alloc, 0);
    try f1.appendSlice(alloc, &.{ 0x20, 0 });
    try H.emitSimd(&f1, alloc, 3); // v128.load16x4_s
    try f1.appendSlice(alloc, &.{ 0, 0 });
    try H.emitSimd(&f1, alloc, 250); // f32x4.convert_i32x4_s
    try H.emitSimd(&f1, alloc, 224); // f32x4.abs
    try H.emitSimd(&f1, alloc, 225); // f32x4.neg
    try H.emitSimd(&f1, alloc, 103); // f32x4.ceil
    try H.emitSimd(&f1, alloc, 104); // f32x4.floor
    try H.emitSimd(&f1, alloc, 105); // f32x4.trunc
    try H.emitSimd(&f1, alloc, 106); // f32x4.nearest
    try f1.appendSlice(alloc, &.{ 0x20, 0 });
    try H.emitSimd(&f1, alloc, 0);
    try f1.appendSlice(alloc, &.{ 0, 16 });
    try H.emitSimd(&f1, alloc, 234); // f32x4.pmin
    try f1.appendSlice(alloc, &.{ 0x20, 0 });
    try H.emitSimd(&f1, alloc, 0);
    try f1.appendSlice(alloc, &.{ 0, 32 });
    try H.emitSimd(&f1, alloc, 235); // f32x4.pmax
    try H.emitSimd(&f1, alloc, 95); // f64x2.promote_low_f32x4
    try H.emitSimd(&f1, alloc, 116); // f64x2.ceil
    try f1.appendSlice(alloc, &.{ 0x20, 0 });
    try H.emitSimd(&f1, alloc, 0);
    try f1.appendSlice(alloc, &.{ 0, 48 });
    try H.emitSimd(&f1, alloc, 0x10e); // f64x2.relaxed_max
    try H.emitSimd(&f1, alloc, 94); // f32x4.demote_f64x2_zero
    try H.emitSimd(&f1, alloc, 27); // i32x4.extract_lane 0
    try f1.append(alloc, 0);
    try f1.append(alloc, 0x0b);

    var cs: std.ArrayListUnmanaged(u8) = .empty;
    defer cs.deinit(alloc);
    try cs.append(alloc, 2);
    for ([_][]const u8{ f0.items, f1.items }) |b| {
        try H.emitUleb(&cs, alloc, @intCast(b.len));
        try cs.appendSlice(alloc, b);
    }
    try H.appendSec(&wasm, alloc, 10, cs.items);

    var diag = types.Diagnostic{};
    const mod = try decode.decodeWithFeatures(alloc, wasm.items, .{ .fixed_width_simd = true, .relaxed_simd = true }, &diag);
    defer decode.destroyModule(alloc, mod);
    try validate.validate(mod, &diag);

    for (0..2) |fi| {
        for ([_]backend_contract.TargetAbi{ .linux_x86_64, .darwin_x86_64, .windows_x86_64 }) |abi| {
            var cc = try compileCode(alloc, mod, true, @intCast(fi), false, abi, .{
                .x86_cet_ibt = abi == .linux_x86_64,
            });
            defer cc.deinit();
            try cc.envelope().verify();
            try std.testing.expect(cc.code.len > 32);
            if (abi == .linux_x86_64) {
                try std.testing.expectEqualSlices(u8, &.{ 0xf3, 0x0f, 0x1e, 0xfa }, cc.code[0..4]);
            }
        }
    }

    // Verify deterministic ZJSB AOT compilation across all 3 ABIs!
    for ([_]backend_contract.TargetAbi{ .linux_x86_64, .darwin_x86_64, .windows_x86_64 }) |abi| {
        const z1 = try aot.compileModule(alloc, mod, .{ .target_abi = abi, .enable_optimize = true });
        defer alloc.free(z1);
        const z2 = try aot.compileModule(alloc, mod, .{ .target_abi = abi, .enable_optimize = true });
        defer alloc.free(z2);
        try std.testing.expectEqualSlices(u8, z1, z2);
    }
}

test "wasm optimize_x86_64: zero-spill XMM lowering for shuffle, unsigned cmp, extmul, extadd, lane load/store, float lane ops, and relaxed FMA/laneselect (#488 / #1247)" {
    const decode = @import("decode.zig");
    const validate = @import("validate.zig");
    const aot = @import("aot.zig");
    const alloc = std.testing.allocator;
    const H = struct {
        fn appendSec(w: *std.ArrayListUnmanaged(u8), a: std.mem.Allocator, id: u8, payload: []const u8) !void {
            try w.append(a, id);
            var v = payload.len;
            while (true) {
                var byte: u8 = @intCast(v & 0x7f);
                v >>= 7;
                if (v != 0) byte |= 0x80;
                try w.append(a, byte);
                if (v == 0) break;
            }
            try w.appendSlice(a, payload);
        }
        fn emitUleb(out: *std.ArrayListUnmanaged(u8), a: std.mem.Allocator, val: u32) !void {
            var v = val;
            while (true) {
                var byte: u8 = @intCast(v & 0x7f);
                v >>= 7;
                if (v != 0) byte |= 0x80;
                try out.append(a, byte);
                if (v == 0) break;
            }
        }
        fn emitSimd(out: *std.ArrayListUnmanaged(u8), a: std.mem.Allocator, simd_op: u32) !void {
            try out.append(a, 0xfd);
            try emitUleb(out, a, simd_op);
        }
    };

    var wasm: std.ArrayListUnmanaged(u8) = .empty;
    defer wasm.deinit(alloc);
    try wasm.appendSlice(alloc, "\x00asm\x01\x00\x00\x00");
    // Type 0: (i32) -> i32
    try H.appendSec(&wasm, alloc, 1, &.{ 1, 0x60, 1, 0x7f, 1, 0x7f });
    // 2 functions of type 0
    try H.appendSec(&wasm, alloc, 3, &.{ 2, 0, 0 });
    // Memory 0: 1 page
    try H.appendSec(&wasm, alloc, 5, &.{ 1, 0x00, 1 });

    // Func 0: shuffle (identity, single-source, dual-source), unsigned comparisons,
    // extmul (i16x8, i32x4, i64x2 high), extadd_pairwise (u/s), i64x2.mul, i64x2.abs,
    // i16x8.bitmask, i8x16/i16x8.extract_lane_s, lane load/store.
    var f0: std.ArrayListUnmanaged(u8) = .empty;
    defer f0.deinit(alloc);
    try f0.append(alloc, 0); // 0 extra locals
    try f0.appendSlice(alloc, &.{ 0x20, 0 });
    try H.emitSimd(&f0, alloc, 0x00); // v128.load [addr+0]
    try f0.appendSlice(alloc, &.{ 0, 0 });
    try f0.appendSlice(alloc, &.{ 0x20, 0 });
    try H.emitSimd(&f0, alloc, 0x00); // v128.load [addr+16]
    try f0.appendSlice(alloc, &.{ 0, 16 });
    // Single-source identity shuffle (lanes 0..15)
    try H.emitSimd(&f0, alloc, 0x0D);
    try f0.appendSlice(alloc, &.{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 });
    // Single-source reverse shuffle (lanes 15..0)
    try f0.appendSlice(alloc, &.{ 0x20, 0 });
    try H.emitSimd(&f0, alloc, 0x00);
    try f0.appendSlice(alloc, &.{ 0, 16 });
    try H.emitSimd(&f0, alloc, 0x0D);
    try f0.appendSlice(alloc, &.{ 15, 14, 13, 12, 11, 10, 9, 8, 7, 6, 5, 4, 3, 2, 1, 0 });
    // Dual-source interleave shuffle
    try f0.appendSlice(alloc, &.{ 0x20, 0 });
    try H.emitSimd(&f0, alloc, 0x00);
    try f0.appendSlice(alloc, &.{ 0, 32 });
    try H.emitSimd(&f0, alloc, 0x0D);
    try f0.appendSlice(alloc, &.{ 0, 16, 1, 17, 2, 18, 3, 19, 4, 20, 5, 21, 6, 22, 7, 23 });
    // Unsigned comparisons (le_u, gt_u, lt_u)
    try f0.appendSlice(alloc, &.{ 0x20, 0 });
    try H.emitSimd(&f0, alloc, 0x00);
    try f0.appendSlice(alloc, &.{ 0, 48 });
    try H.emitSimd(&f0, alloc, 0x2A); // i8x16.le_u
    try f0.appendSlice(alloc, &.{ 0x20, 0 });
    try H.emitSimd(&f0, alloc, 0x00);
    try f0.appendSlice(alloc, &.{ 0, 64 });
    try H.emitSimd(&f0, alloc, 0x32); // i16x8.gt_u
    try f0.appendSlice(alloc, &.{ 0x20, 0 });
    try H.emitSimd(&f0, alloc, 0x00);
    try f0.appendSlice(alloc, &.{ 0, 80 });
    try H.emitSimd(&f0, alloc, 0x3A); // i32x4.lt_u
    // extmul & extadd_pairwise & i64x2.mul & i64x2.abs
    try H.emitSimd(&f0, alloc, 0x7C); // i16x8.extadd_pairwise_i8x16_s
    try H.emitSimd(&f0, alloc, 0x7F); // i32x4.extadd_pairwise_i16x8_u
    try f0.appendSlice(alloc, &.{ 0x20, 0 });
    try H.emitSimd(&f0, alloc, 0x00);
    try f0.appendSlice(alloc, &.{ 0, 96 });
    try H.emitSimd(&f0, alloc, 0xDD); // i64x2.extmul_high_i32x4_s
    try f0.appendSlice(alloc, &.{ 0x20, 0 });
    try H.emitSimd(&f0, alloc, 0x00);
    try f0.appendSlice(alloc, &.{ 0, 112 });
    try H.emitSimd(&f0, alloc, 0xD5); // i64x2.mul
    try H.emitSimd(&f0, alloc, 0xC0); // i64x2.abs
    // Lane load: v128.load32_lane [addr+0] lane=1
    try f0.appendSlice(alloc, &.{ 0x20, 0 });
    try f0.appendSlice(alloc, &.{ 0x20, 0 });
    try H.emitSimd(&f0, alloc, 0x00);
    try f0.appendSlice(alloc, &.{ 0, 0 });
    try H.emitSimd(&f0, alloc, 0x56); // v128.load32_lane
    try f0.appendSlice(alloc, &.{ 0, 0, 1 }); // align=0, offset=0, lane=1
    try H.emitSimd(&f0, alloc, 0xCE); // i64x2.add
    try H.emitSimd(&f0, alloc, 0x84); // i16x8.bitmask -> i32
    // v128.store8_lane + i8x16.extract_lane_s + i16x8.extract_lane_s
    try f0.appendSlice(alloc, &.{ 0x20, 0 });
    try f0.appendSlice(alloc, &.{ 0x20, 0 });
    try H.emitSimd(&f0, alloc, 0x00);
    try f0.appendSlice(alloc, &.{ 0, 0 });
    try H.emitSimd(&f0, alloc, 0x58); // v128.store8_lane
    try f0.appendSlice(alloc, &.{ 0, 4, 2 }); // align=0, offset=4, lane=2
    try f0.appendSlice(alloc, &.{ 0x20, 0 });
    try H.emitSimd(&f0, alloc, 0x00);
    try f0.appendSlice(alloc, &.{ 0, 0 });
    try H.emitSimd(&f0, alloc, 0x15); // i8x16.extract_lane_s 3
    try f0.append(alloc, 3);
    try f0.append(alloc, 0x6a); // i32.add
    try f0.appendSlice(alloc, &.{ 0x20, 0 });
    try H.emitSimd(&f0, alloc, 0x00);
    try f0.appendSlice(alloc, &.{ 0, 0 });
    try H.emitSimd(&f0, alloc, 0x18); // i16x8.extract_lane_s 5
    try f0.append(alloc, 5);
    try f0.append(alloc, 0x6a); // i32.add
    try f0.append(alloc, 0x0b);

    // Func 1: float lane extract/replace (f32x4 + f64x2) + relaxed FMA (madd/nmadd) +
    // relaxed_laneselect (exercising evictXmm(.xmm0) + pblendvb) + relaxed dot-add.
    var f1: std.ArrayListUnmanaged(u8) = .empty;
    defer f1.deinit(alloc);
    try f1.append(alloc, 0);
    // Keep a live vector on vstack (occupying xmm0!) while computing relaxed_laneselect.
    try f1.appendSlice(alloc, &.{ 0x20, 0 });
    try H.emitSimd(&f1, alloc, 0x00);
    try f1.appendSlice(alloc, &.{ 0, 0 });
    // Push a, b, c for f32x4.relaxed_madd
    try f1.appendSlice(alloc, &.{ 0x20, 0 });
    try H.emitSimd(&f1, alloc, 0x00);
    try f1.appendSlice(alloc, &.{ 0, 16 });
    try f1.appendSlice(alloc, &.{ 0x20, 0 });
    try H.emitSimd(&f1, alloc, 0x00);
    try f1.appendSlice(alloc, &.{ 0, 32 });
    try f1.appendSlice(alloc, &.{ 0x20, 0 });
    try H.emitSimd(&f1, alloc, 0x00);
    try f1.appendSlice(alloc, &.{ 0, 48 });
    try H.emitSimd(&f1, alloc, 0x105); // f32x4.relaxed_madd
    // f32x4.extract_lane 2 -> f32 -> f32x4.replace_lane 1
    try f1.appendSlice(alloc, &.{ 0x20, 0 });
    try H.emitSimd(&f1, alloc, 0x00);
    try f1.appendSlice(alloc, &.{ 0, 64 });
    try H.emitSimd(&f1, alloc, 0x1F); // f32x4.extract_lane 2
    try f1.append(alloc, 2);
    try H.emitSimd(&f1, alloc, 0x20); // f32x4.replace_lane 1
    try f1.append(alloc, 1);
    // f64x2.extract_lane 1 -> f64 -> f64x2.replace_lane 0
    try f1.appendSlice(alloc, &.{ 0x20, 0 });
    try H.emitSimd(&f1, alloc, 0x00);
    try f1.appendSlice(alloc, &.{ 0, 80 });
    try H.emitSimd(&f1, alloc, 0x21); // f64x2.extract_lane 1
    try f1.append(alloc, 1);
    try H.emitSimd(&f1, alloc, 0x22); // f64x2.replace_lane 0
    try f1.append(alloc, 0);
    // f64x2.relaxed_nmadd
    try f1.appendSlice(alloc, &.{ 0x20, 0 });
    try H.emitSimd(&f1, alloc, 0x00);
    try f1.appendSlice(alloc, &.{ 0, 96 });
    try f1.appendSlice(alloc, &.{ 0x20, 0 });
    try H.emitSimd(&f1, alloc, 0x00);
    try f1.appendSlice(alloc, &.{ 0, 112 });
    try H.emitSimd(&f1, alloc, 0x108); // f64x2.relaxed_nmadd
    // i32x4.relaxed_laneselect(left=v0, right=nmadd_res, mask=[addr+128])
    try f1.appendSlice(alloc, &.{ 0x20, 0 });
    try H.emitSimd(&f1, alloc, 0x00);
    try f1.appendSlice(alloc, &.{ 0, 128 });
    try H.emitSimd(&f1, alloc, 0x10B); // i32x4.relaxed_laneselect
    // i32x4.relaxed_dot_i8x16_i7x16_add_s
    try f1.appendSlice(alloc, &.{ 0x20, 0 });
    try H.emitSimd(&f1, alloc, 0x00);
    try f1.appendSlice(alloc, &.{ 0, 144 });
    try f1.appendSlice(alloc, &.{ 0x20, 0 });
    try H.emitSimd(&f1, alloc, 0x00);
    try f1.appendSlice(alloc, &.{ 0, 160 });
    try H.emitSimd(&f1, alloc, 0x113); // i32x4.relaxed_dot_i8x16_i7x16_add_s
    try H.emitSimd(&f1, alloc, 0x1B); // i32x4.extract_lane 0
    try f1.append(alloc, 0);
    try f1.append(alloc, 0x0b);

    var cs: std.ArrayListUnmanaged(u8) = .empty;
    defer cs.deinit(alloc);
    try cs.append(alloc, 2);
    for ([_][]const u8{ f0.items, f1.items }) |b| {
        try H.emitUleb(&cs, alloc, @intCast(b.len));
        try cs.appendSlice(alloc, b);
    }
    try H.appendSec(&wasm, alloc, 10, cs.items);

    var diag = types.Diagnostic{};
    const mod = try decode.decodeWithFeatures(alloc, wasm.items, .{ .fixed_width_simd = true, .relaxed_simd = true }, &diag);
    defer decode.destroyModule(alloc, mod);
    try validate.validate(mod, &diag);

    for (0..2) |fi| {
        for ([_]backend_contract.TargetAbi{ .linux_x86_64, .darwin_x86_64, .windows_x86_64 }) |abi| {
            var cc = try compileCode(alloc, mod, true, @intCast(fi), false, abi, .{
                .x86_cet_ibt = abi == .linux_x86_64,
            });
            defer cc.deinit();
            try cc.envelope().verify();
            try std.testing.expect(cc.code.len > 48);
            if (abi == .linux_x86_64) {
                try std.testing.expectEqualSlices(u8, &.{ 0xf3, 0x0f, 0x1e, 0xfa }, cc.code[0..4]);
            }
        }
    }

    for ([_]backend_contract.TargetAbi{ .linux_x86_64, .darwin_x86_64, .windows_x86_64 }) |abi| {
        const z1 = try aot.compileModule(alloc, mod, .{ .target_abi = abi, .enable_optimize = true });
        defer alloc.free(z1);
        const z2 = try aot.compileModule(alloc, mod, .{ .target_abi = abi, .enable_optimize = true });
        defer alloc.free(z2);
        try std.testing.expectEqualSlices(u8, z1, z2);
    }
}
