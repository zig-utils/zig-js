//! Cross-target WebAssembly AOT compilation, deterministic `ZJSB` artifact
//! packaging, and fail-closed zero-compile Instance loader (#499 / #1168).
//!
//! Offline compilation (`compileModule`) emits raw machine code for any
//! declared `backend_contract.TargetAbi` (`darwin_aarch64`, `linux_aarch64`,
//! `darwin_x86_64`, `linux_x86_64`, `windows_x86_64`) without allocating or
//! mapping executable memory, verifies every function via
//! `backend_contract.ArtifactEnvelope.verify()`, and encodes a deterministic
//! SHA-256-protected `ZJSB` (`.wasm_aot`) container via `src/artifact_format.zig`.
//!
//! Runtime loading (`loadIntoInstance`) verifies magic, version, SHA-256
//! integrity, `CompatibilityKey` (semantics version, Wasm feature flags, exact
//! host `TargetAbi`, CPU feature subset, canonical module fingerprint),
//! resource limits, and every function's `ArtifactEnvelope` BEFORE mapping any
//! W^X executable memory or installing into `wasm.Instance`.

const std = @import("std");
const builtin = @import("builtin");
const types = @import("types.zig");
const exec = @import("exec.zig");
const baseline = @import("baseline.zig");
const baseline_x86_64 = @import("baseline_x86_64.zig");
const optimize = @import("optimize.zig");
const optimize_x86_64 = @import("optimize_x86_64.zig");
const artifact_format = @import("../artifact_format.zig");
const backend_contract = @import("../jit/backend_contract.zig");
const executable_memory = @import("../jit/executable_memory.zig");
const observability = @import("../jit/native_observability.zig");

pub const semantics_version: u32 = 1;

/// Stable wire CPU feature bitmask encoded into `CompatibilityKey.cpu_features`
/// so AOT artifacts can opt into ISA extensions (ARMv8.1-A LSE atomics,
/// ARMv8.2-A DotProd `SDOT`, x86-64 SSSE3/SSE4.1/SSE4.2/POPCNT) and fail closed
/// on hosts lacking them (#499 / #1204).
pub const CpuFeature = struct {
    pub const aarch64_lse: u64 = 1 << 0;
    pub const aarch64_dotprod: u64 = 1 << 1;
    pub const x86_64_ssse3: u64 = 1 << 2;
    pub const x86_64_sse4_1: u64 = 1 << 3;
    pub const x86_64_sse4_2: u64 = 1 << 4;
    pub const x86_64_popcnt: u64 = 1 << 5;
};

/// Returns the `CpuFeature` bitmask supported by the current host CPU.
pub fn hostCpuFeatures() u64 {
    var mask: u64 = 0;
    if (optimize.host_has_lse) mask |= CpuFeature.aarch64_lse;
    if (optimize.host_has_dotprod) mask |= CpuFeature.aarch64_dotprod;
    if (comptime builtin.cpu.arch == .x86_64) {
        var ecx: u32 = 0;
        asm volatile ("cpuid"
            : [ecx] "={ecx}" (ecx),
            : [eax] "{eax}" (@as(u32, 1)),
            : .{ .eax = true, .ebx = true, .edx = true });
        if ((ecx & (@as(u32, 1) << 9)) != 0) mask |= CpuFeature.x86_64_ssse3;
        if ((ecx & (@as(u32, 1) << 19)) != 0) mask |= CpuFeature.x86_64_sse4_1;
        if ((ecx & (@as(u32, 1) << 20)) != 0) mask |= CpuFeature.x86_64_sse4_2;
        if ((ecx & (@as(u32, 1) << 23)) != 0) mask |= CpuFeature.x86_64_popcnt;
    }
    return mask;
}

const fields_per_func: usize = 11;

pub const CompileOptions = struct {
    target_abi: backend_contract.TargetAbi,
    cpu_features: u64 = 0,
    mitigations: backend_contract.MitigationPolicy = .{},
    enable_optimize: bool = true,
    limits: artifact_format.ResourceLimits = .{},
};

pub const LoadReport = struct {
    loaded_functions: usize,
    optimized_functions: usize,
    code_bytes: usize,
    sha256: [32]u8,
};

pub const AotError = artifact_format.CodecError || error{
    PolicyRestricted,
    CodeBudgetExceeded,
    MalformedAotMetadata,
    UnsupportedTarget,
};

/// Encode `types.Features` into a stable, deterministic 64-bit wire bitmask.
pub fn featureFlags(f: types.Features) u64 {
    var mask: u64 = 0;
    if (f.sign_extension_ops) mask |= 1 << 0;
    if (f.nontrapping_float_to_int) mask |= 1 << 1;
    if (f.multi_value) mask |= 1 << 2;
    if (f.reference_types) mask |= 1 << 3;
    if (f.bulk_memory) mask |= 1 << 4;
    if (f.fixed_width_simd) mask |= 1 << 5;
    if (f.relaxed_simd) mask |= 1 << 6;
    if (f.threads) mask |= 1 << 7;
    if (f.tail_calls) mask |= 1 << 8;
    if (f.typed_function_references) mask |= 1 << 9;
    if (f.gc) mask |= 1 << 10;
    if (f.exception_handling) mask |= 1 << 11;
    if (f.memory64) mask |= 1 << 12;
    if (f.multi_memory) mask |= 1 << 13;
    return mask;
}

/// Encode `types.Features` together with the required `MitigationPolicy`
/// into the 64-bit `CompatibilityKey.feature_flags` bitmask (#273).
/// When `mitigations == .{}`, bits 32..39 are zero and the mask equals
/// `featureFlags(f)`.
pub fn featureFlagsWithMitigations(f: types.Features, mitigations: backend_contract.MitigationPolicy) u64 {
    const mit_bits: u8 = @bitCast(mitigations);
    return featureFlags(f) | (@as(u64, mit_bits) << 32);
}

fn hashU32(h: *std.crypto.hash.sha2.Sha256, v: u32) void {
    var buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &buf, v, .little);
    h.update(&buf);
}

fn hashU64(h: *std.crypto.hash.sha2.Sha256, v: u64) void {
    var buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &buf, v, .little);
    h.update(&buf);
}

fn hashBytes(h: *std.crypto.hash.sha2.Sha256, bytes: []const u8) void {
    hashU32(h, @intCast(bytes.len));
    h.update(bytes);
}

fn hashBlockType(h: *std.crypto.hash.sha2.Sha256, bt: types.BlockType) void {
    hashU32(h, @intFromEnum(std.meta.activeTag(bt)));
    switch (bt) {
        .empty => {},
        .value => |vt| hashU64(h, @intFromEnum(vt)),
        .explicit_value => |vals| {
            hashU32(h, @intCast(vals.len));
            for (vals) |vt| hashU64(h, @intFromEnum(vt));
        },
        .type_index => |idx| hashU32(h, idx),
    }
}

fn hashStorageType(h: *std.crypto.hash.sha2.Sha256, st: types.StorageType) void {
    hashU32(h, @intFromEnum(std.meta.activeTag(st)));
    switch (st) {
        .value => |vt| hashU64(h, @intFromEnum(vt)),
        .i8, .i16 => {},
    }
}

fn hashTableType(h: *std.crypto.hash.sha2.Sha256, tt: types.TableType) void {
    hashU64(h, @intFromEnum(tt.elem));
    hashU64(h, tt.limits.min);
    h.update(&.{@intFromBool(tt.limits.max != null)});
    hashU64(h, tt.limits.max orelse 0);
    h.update(&.{ @intFromBool(tt.address == .i64), @intFromBool(tt.init != null) });
    if (tt.init) |init_expr| hashConstExpr(h, init_expr);
}

fn hashMemType(h: *std.crypto.hash.sha2.Sha256, m: types.MemType) void {
    hashU64(h, m.limits.min);
    h.update(&.{@intFromBool(m.limits.max != null)});
    hashU64(h, m.limits.max orelse 0);
    h.update(&.{ @intFromBool(m.shared), @intFromBool(m.address == .i64) });
}

fn hashInstr(h: *std.crypto.hash.sha2.Sha256, instr: types.Instr) void {
    hashU32(h, @intFromEnum(instr.op));
    hashU32(h, @intFromEnum(std.meta.activeTag(instr.imm)));
    switch (instr.imm) {
        .none => {},
        .idx => |v| hashU32(h, v),
        .type => |vt| hashU64(h, @intFromEnum(vt)),
        .typed_select_invalid_arity => |c| hashU32(h, c),
        .i32 => |v| hashU32(h, @bitCast(v)),
        .i64 => |v| hashU64(h, @bitCast(v)),
        .f32 => |v| hashU32(h, v),
        .f64 => |v| hashU64(h, v),
        .memarg => |m| {
            hashU64(h, m.offset);
            hashU32(h, m.align_);
            hashU32(h, m.memory_index);
        },
        .call_indirect => |ci| {
            hashU32(h, ci.type_index);
            hashU32(h, ci.table_index);
        },
        .block => |b| {
            hashBlockType(h, b.type);
            hashU32(h, b.else_pc);
            hashU32(h, b.end_pc);
        },
        .try_table => |tt| {
            hashBlockType(h, tt.block.type);
            hashU32(h, tt.block.else_pc);
            hashU32(h, tt.block.end_pc);
            hashU32(h, @intCast(tt.catches.len));
            for (tt.catches) |c| {
                hashU32(h, @intFromEnum(std.meta.activeTag(c)));
                switch (c) {
                    .catch_tag, .catch_ref => |t| {
                        hashU32(h, t.tag_index);
                        hashU32(h, t.label_index);
                    },
                    .catch_all, .catch_all_ref => |l| hashU32(h, l),
                }
            }
        },
        .br_table => |bt| {
            hashU32(h, @intCast(bt.targets.len));
            for (bt.targets) |t| hashU32(h, t);
            hashU32(h, bt.default);
        },
        .indices => |ix| {
            hashU32(h, ix.first);
            hashU32(h, ix.second);
        },
        .simd => |op| hashU32(h, @intFromEnum(op)),
        .simd_v128 => |sv| {
            hashU32(h, @intFromEnum(sv.op));
            hashU64(h, @truncate(sv.bits));
            hashU64(h, @truncate(sv.bits >> 64));
        },
        .simd_shuffle => |ss| {
            hashU32(h, @intFromEnum(ss.op));
            h.update(&ss.lanes);
        },
        .simd_lane => |sl| {
            hashU32(h, @intFromEnum(sl.op));
            h.update(&.{sl.lane});
        },
        .simd_memarg => |sm| {
            hashU32(h, @intFromEnum(sm.op));
            hashU64(h, sm.memarg.offset);
            hashU32(h, sm.memarg.align_);
            hashU32(h, sm.memarg.memory_index);
        },
        .simd_memarg_lane => |sml| {
            hashU32(h, @intFromEnum(sml.op));
            hashU64(h, sml.memarg.offset);
            hashU32(h, sml.memarg.align_);
            hashU32(h, sml.memarg.memory_index);
            h.update(&.{sml.lane});
        },
        .atomic => |op| hashU32(h, @intFromEnum(op)),
        .atomic_memarg => |am| {
            hashU32(h, @intFromEnum(am.op));
            hashU64(h, am.memarg.offset);
            hashU32(h, am.memarg.align_);
            hashU32(h, am.memarg.memory_index);
        },
        .gc => |op| hashU32(h, @intFromEnum(op)),
        .gc_type => |gt| {
            hashU32(h, @intFromEnum(gt.op));
            hashU32(h, gt.type_index);
        },
        .gc_type_field => |gtf| {
            hashU32(h, @intFromEnum(gtf.op));
            hashU32(h, gtf.type_index);
            hashU32(h, gtf.field_index);
        },
        .gc_two_indices => |gti| {
            hashU32(h, @intFromEnum(gti.op));
            hashU32(h, gti.first);
            hashU32(h, gti.second);
        },
        .gc_heap => |gh| {
            hashU32(h, @intFromEnum(gh.op));
            hashU64(h, @intFromEnum(gh.heap));
        },
        .gc_cast_branch => |gcb| {
            hashU32(h, @intFromEnum(gcb.op));
            h.update(&.{ @intFromBool(gcb.source_nullable), @intFromBool(gcb.target_nullable) });
            hashU32(h, gcb.label_index);
            hashU64(h, @intFromEnum(gcb.source_heap));
            hashU64(h, @intFromEnum(gcb.target_heap));
        },
    }
}

fn hashConstExpr(h: *std.crypto.hash.sha2.Sha256, expr: types.ConstExpr) void {
    hashU32(h, @intFromEnum(std.meta.activeTag(expr)));
    switch (expr) {
        .i32 => |v| hashU32(h, @bitCast(v)),
        .i64 => |v| hashU64(h, @bitCast(v)),
        .f32 => |v| hashU32(h, v),
        .f64 => |v| hashU64(h, v),
        .v128 => |v| {
            hashU64(h, @truncate(v));
            hashU64(h, @truncate(v >> 64));
        },
        .global => |idx| hashU32(h, idx),
        .ref_null => |vt| hashU64(h, @intFromEnum(vt)),
        .ref_func => |idx| hashU32(h, idx),
        .extended => |ext| {
            hashU32(h, @intCast(ext.instrs.len));
            for (ext.instrs) |instr| hashInstr(h, instr);
        },
    }
}

/// Deterministic, address-independent 16-byte canonical fingerprint of a
/// validated WebAssembly module's types, imports, tables, memories, globals,
/// tags, exports, segments, and code.
pub fn moduleFingerprint(mod: *const types.Module) [16]u8 {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update("zig-js:wasm-mod:v2");
    hashU64(&h, featureFlags(mod.features));
    hashU32(&h, mod.imported_funcs);
    hashU32(&h, mod.imported_tables);
    hashU32(&h, mod.imported_mems);
    hashU32(&h, mod.imported_globals);
    hashU32(&h, mod.imported_tags);
    hashU32(&h, @intCast(mod.types.len));
    hashU32(&h, @intCast(mod.rec_groups.len));
    hashU32(&h, @intCast(mod.imports.len));
    hashU32(&h, @intCast(mod.funcs.len));
    hashU32(&h, @intCast(mod.tables.len));
    hashU32(&h, @intCast(mod.mems.len));
    hashU32(&h, @intCast(mod.globals.len));
    hashU32(&h, @intCast(mod.tags.len));
    hashU32(&h, @intCast(mod.exports.len));
    hashU32(&h, @intCast(mod.elems.len));
    hashU32(&h, @intCast(mod.datas.len));
    h.update(&.{@intFromBool(mod.start != null)});
    hashU32(&h, mod.start orelse 0);
    h.update(&.{@intFromBool(mod.data_count != null)});
    hashU32(&h, mod.data_count orelse 0);

    for (mod.rec_groups) |rg| {
        hashU32(&h, rg.start);
        hashU32(&h, rg.len);
    }
    for (mod.types) |def| {
        hashU32(&h, def.rec_group);
        hashU32(&h, def.rec_index);
        h.update(&.{@intFromBool(def.subtype.final)});
        hashU32(&h, @intCast(def.subtype.supertypes.len));
        for (def.subtype.supertypes) |sup| hashU32(&h, sup);
        hashU32(&h, @intFromEnum(std.meta.activeTag(def.subtype.composite)));
        switch (def.subtype.composite) {
            .func => |ft| {
                hashU32(&h, @intCast(ft.params.len));
                for (ft.params) |p| hashU64(&h, @intFromEnum(p));
                hashU32(&h, @intCast(ft.results.len));
                for (ft.results) |r| hashU64(&h, @intFromEnum(r));
            },
            .struct_ => |st| {
                hashU32(&h, @intCast(st.fields.len));
                for (st.fields) |f| {
                    hashStorageType(&h, f.storage);
                    h.update(&.{@intFromBool(f.mutable)});
                }
            },
            .array => |arr| {
                hashStorageType(&h, arr.field.storage);
                h.update(&.{@intFromBool(arr.field.mutable)});
            },
        }
    }
    for (mod.imports) |imp| {
        hashBytes(&h, imp.module);
        hashBytes(&h, imp.name);
        hashU32(&h, @intFromEnum(std.meta.activeTag(imp.desc)));
        switch (imp.desc) {
            .func => |type_idx| hashU32(&h, type_idx),
            .table => |tt| hashTableType(&h, tt),
            .mem => |mt| hashMemType(&h, mt),
            .global => |gt| {
                hashU64(&h, @intFromEnum(gt.val));
                h.update(&.{@intFromBool(gt.mutable)});
            },
            .tag => |tag| hashU32(&h, tag.type_index),
        }
    }
    for (mod.funcs) |type_idx| {
        hashU32(&h, type_idx);
    }
    for (mod.tables) |tt| hashTableType(&h, tt);
    for (mod.mems) |m| hashMemType(&h, m);
    for (mod.globals) |g| {
        hashU64(&h, @intFromEnum(g.type.val));
        h.update(&.{@intFromBool(g.type.mutable)});
        hashConstExpr(&h, g.init);
    }
    for (mod.tags) |t| hashU32(&h, t.type_index);
    for (mod.exports) |exp| {
        hashBytes(&h, exp.name);
        h.update(&.{@intFromEnum(exp.kind)});
        hashU32(&h, exp.index);
    }
    for (mod.elems) |el| {
        hashU64(&h, @intFromEnum(el.type));
        hashU32(&h, @intFromEnum(std.meta.activeTag(el.mode)));
        switch (el.mode) {
            .passive, .declarative => {},
            .active => |act| {
                hashU32(&h, act.table);
                hashConstExpr(&h, act.offset);
            },
        }
        hashU32(&h, @intCast(el.init.len));
        for (el.init) |init_expr| hashConstExpr(&h, init_expr);
    }
    for (mod.datas) |d| {
        hashU32(&h, @intFromEnum(std.meta.activeTag(d.mode)));
        switch (d.mode) {
            .passive => {},
            .active => |act| {
                hashU32(&h, act.mem);
                hashConstExpr(&h, act.offset);
            },
        }
        hashBytes(&h, d.bytes);
    }
    for (mod.code) |body| {
        hashU32(&h, @intCast(body.locals.len));
        for (body.locals) |vt| hashU64(&h, @intFromEnum(vt));
        hashU32(&h, @intCast(body.instrs.len));
        for (body.instrs) |instr| hashInstr(&h, instr);
    }
    var full: [32]u8 = undefined;
    h.final(&full);
    return full[0..16].*;
}

fn moduleMem0Usable(mod: *const types.Module) bool {
    if (mod.totalMems() == 0) return false;
    const m0 = mod.memoryType(0);
    return m0.address == .i32 and !m0.shared;
}

fn funcRequiredX86Features(body: *const types.FuncBody) u64 {
    return baseline.funcRequiredX86Features(body);
}

fn funcNeedsV128(mod: *const types.Module, fty: types.FuncType, body: *const types.FuncBody) bool {
    return baseline.funcNeedsV128(mod, fty, body);
}

fn funcHasCalls(body: *const types.FuncBody) bool {
    for (body.instrs) |instr| {
        if (instr.op == .call or instr.op == .call_indirect or instr.op == .return_call or instr.op == .return_call_indirect)
            return true;
    }
    return false;
}

/// Offline cross-target AOT compiler: compiles all eligible defined functions
/// of `mod` for `opts.target_abi` without mapping executable memory and packs
/// them into a deterministic SHA-256-verified `ZJSB` `.wasm_aot` container.
pub fn compileModule(
    allocator: std.mem.Allocator,
    mod: *const types.Module,
    opts: CompileOptions,
) AotError![]u8 {
    const mem0_usable = moduleMem0Usable(mod);
    const isa = opts.target_abi.isa();

    var code_blob: std.ArrayListUnmanaged(u8) = .empty;
    defer code_blob.deinit(allocator);
    var constants: std.ArrayListUnmanaged(artifact_format.Constant) = .empty;
    defer constants.deinit(allocator);
    var strings: std.ArrayListUnmanaged([]const u8) = .empty;
    defer strings.deinit(allocator);

    // Record exported function names deterministically in the string table.
    for (mod.exports) |exp| {
        if (exp.kind == .func and std.unicode.utf8ValidateSlice(exp.name)) {
            try strings.append(allocator, exp.name);
        }
    }

    var required_x86_features: u64 = 0;

    for (0..mod.funcs.len) |i| {
        const def_idx: u32 = @intCast(i);
        const has_calls = funcHasCalls(&mod.code[def_idx]);

        var maybe_cc: ?baseline.CompiledCode = null;
        if (isa == .aarch64) {
            const use_lse = (opts.cpu_features & CpuFeature.aarch64_lse) != 0;
            const use_dotprod = (opts.cpu_features & CpuFeature.aarch64_dotprod) != 0;
            if (opts.enable_optimize) {
                maybe_cc = optimize.compileAArch64CodeWithFeatures(
                    allocator,
                    mod,
                    mem0_usable,
                    def_idx,
                    has_calls,
                    use_lse,
                    use_dotprod,
                ) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => null,
                };
            }
            if (maybe_cc == null) {
                maybe_cc = baseline.compileAArch64CodeWithLse(
                    allocator,
                    mod,
                    mem0_usable,
                    def_idx,
                    has_calls,
                    use_lse,
                ) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => null,
                };
            }
        } else {
            // When an explicit non-zero target `opts.cpu_features` mask is
            // provided, skip functions requiring x86-64 extensions outside it.
            // A zero mask leaves compilation unconstrained and records required
            // features in the artifact for load-time host CPUID verification.
            const fn_req_x86 = funcRequiredX86Features(&mod.code[def_idx]);
            if (opts.cpu_features != 0 and (fn_req_x86 & ~opts.cpu_features) != 0) continue;

            if (opts.enable_optimize) {
                const x64_opt: ?optimize_x86_64.CompiledCode = optimize_x86_64.compileCode(
                    allocator,
                    mod,
                    mem0_usable,
                    def_idx,
                    has_calls,
                    opts.target_abi,
                    opts.mitigations,
                ) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => null,
                };
                if (x64_opt) |xo| {
                    maybe_cc = .{
                        .allocator = xo.allocator,
                        .code = xo.code,
                        .param_count = xo.param_count,
                        .result_count = xo.result_count,
                        .total_locals = xo.total_locals,
                        .frame_slots = xo.frame_slots,
                        .has_calls = xo.has_calls,
                        .has_loops = xo.has_loops,
                        .has_v128 = xo.has_v128,
                        .used_optimizer = true,
                        .unwind = xo.unwind,
                    };
                }
            }
            if (maybe_cc == null) {
                const x64_res: ?baseline_x86_64.CompiledCode = baseline_x86_64.compileCode(
                    allocator,
                    mod,
                    mem0_usable,
                    def_idx,
                    has_calls,
                    opts.target_abi,
                    opts.mitigations,
                ) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => null,
                };
                if (x64_res) |xc| {
                    maybe_cc = .{
                        .allocator = xc.allocator,
                        .code = xc.code,
                        .param_count = xc.param_count,
                        .result_count = xc.result_count,
                        .total_locals = xc.total_locals,
                        .frame_slots = xc.frame_slots,
                        .has_calls = xc.has_calls,
                        .has_loops = xc.has_loops,
                        .has_v128 = xc.has_v128,
                        .used_optimizer = false,
                        .unwind = xc.unwind,
                    };
                }
            }
        }

        if (maybe_cc) |*cc| {
            defer cc.deinit();

            if (isa == .x86_64) {
                required_x86_features |= funcRequiredX86Features(&mod.code[def_idx]);
            }

            // Fail-closed contract verification on every function before packaging.
            const env = backend_contract.ArtifactEnvelope{
                .abi = opts.target_abi,
                .mitigations = opts.mitigations,
                .kind = if (cc.used_optimizer) .wasm_optimizer else .wasm_baseline,
                .code = cc.code,
                .unwind = cc.unwind,
            };
            env.verify() catch return error.MalformedAotMetadata;

            // Pad to 16-byte function entry alignment cleanly (NOP/zero pad never executed).
            while ((code_blob.items.len % 16) != 0) try code_blob.append(allocator, 0);
            const code_off: u32 = @intCast(code_blob.items.len);
            const code_len: u32 = @intCast(cc.code.len);
            try code_blob.appendSlice(allocator, cc.code);

            const flags_bits: u32 =
                (@as(u32, @intFromBool(cc.has_calls))) |
                (@as(u32, @intFromBool(cc.has_loops)) << 1) |
                (@as(u32, @intFromBool(cc.has_v128)) << 2) |
                (@as(u32, @intFromBool(cc.used_optimizer)) << 3);

            var unwind_kind: u32 = 0;
            var epilogue_off: u32 = 0;
            var saved_packed: u32 = 0;
            switch (cc.unwind) {
                .aarch64_frame_pointer => |f| {
                    unwind_kind = 1;
                    epilogue_off = f.epilogue_offset;
                    saved_packed = @as(u32, f.saved_gpr_count) | (@as(u32, f.saved_float_count) << 8);
                },
                .x86_64_frame_pointer => |f| {
                    unwind_kind = 2;
                    epilogue_off = f.epilogue_offset;
                    saved_packed = @as(u32, f.saved_gpr_count);
                },
                else => return error.MalformedAotMetadata,
            }

            const meta = [fields_per_func]u32{
                def_idx,
                code_off,
                code_len,
                cc.param_count,
                cc.result_count,
                cc.total_locals,
                cc.frame_slots,
                flags_bits,
                unwind_kind,
                epilogue_off,
                saved_packed,
            };
            for (meta) |m| {
                try constants.append(allocator, .{ .i32_val = @bitCast(m) });
            }
        }
    }

    const compat = artifact_format.CompatibilityKey{
        .engine_semantics_version = semantics_version,
        .feature_flags = featureFlagsWithMitigations(mod.features, opts.mitigations),
        .target_abi = opts.target_abi,
        .cpu_features = opts.cpu_features | required_x86_features,
        .deps_fingerprint = moduleFingerprint(mod),
    };
    return try artifact_format.encode(allocator, .{
        .kind = .wasm_aot,
        .compat = compat,
        .strings = strings.items,
        .constants = constants.items,
        .code = code_blob.items,
    }, opts.limits);
}

fn readConstU32(c: artifact_format.Constant) AotError!u32 {
    return switch (c) {
        .i32_val => |v| @bitCast(v),
        else => error.MalformedAotMetadata,
    };
}

fn computeCompatDigest(compat: artifact_format.CompatibilityKey) [32]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var u32_buf: [4]u8 = undefined;
    var u64_buf: [8]u8 = undefined;
    std.mem.writeInt(u32, &u32_buf, compat.engine_semantics_version, .little);
    hasher.update(&u32_buf);
    std.mem.writeInt(u64, &u64_buf, compat.feature_flags, .little);
    hasher.update(&u64_buf);
    if (compat.target_abi) |abi| {
        hasher.update(&.{1});
        std.mem.writeInt(u32, &u32_buf, @intFromEnum(abi), .little);
        hasher.update(&u32_buf);
    } else {
        hasher.update(&.{0});
    }
    std.mem.writeInt(u64, &u64_buf, compat.cpu_features, .little);
    hasher.update(&u64_buf);
    hasher.update(&compat.deps_fingerprint);
    return hasher.finalResult();
}

const PackedFuncMeta = struct {
    def_idx: u32,
    code_off: u32,
    code_len: u32,
    param_count: u32,
    result_count: u32,
    total_locals: u32,
    frame_slots: u32,
    has_calls: bool,
    has_loops: bool,
    has_v128: bool,
    used_optimizer: bool,
    unwind: observability.UnwindPlan,
};

/// Refcounted, verified, read-only executable Wasm AOT code module shared
/// across any number of isolated `wasm.Instance`s (#480 / #499 / #1275).
///
/// On macOS and Linux, all functions in the artifact are packed into ONE
/// contiguous W^X executable mapping (1 `mmap` + 1 W^X transition + 1 icache
/// flush regardless of function count). On Windows, each function is published
/// via `ArtifactEnvelope.publishVerified()` so Windows SEH `RUNTIME_FUNCTION`
/// unwind tables remain registered per function, while still sharing those
/// mappings across all `Instance`s.
pub const SharedAotModule = struct {
    allocator: std.mem.Allocator,
    compat_digest: [32]u8,
    module_fingerprint: [16]u8,
    feature_flags: u64,
    raw_sha256: [32]u8,
    payload_sha256: [32]u8,
    /// Single packed RX mapping on macOS/Linux (`null` when `funcs.len == 0`
    /// or on Windows where `per_func_memories` holds SEH-registered mappings).
    packed_memory: ?executable_memory.Memory = null,
    /// Per-function SEH-registered RX mappings on Windows (`&.{}` elsewhere).
    per_func_memories: []executable_memory.Memory = &.{},
    funcs: []PackedFuncMeta,
    code_bytes: usize,
    packed_code_bytes: usize = 0,
    string_count: usize = 0,
    string_bytes: usize = 0,
    handler_count: usize = 0,
    source_loc_count: usize = 0,
    refcount: std.atomic.Value(usize),

    fn retain(self: *SharedAotModule) void {
        const prev = self.refcount.fetchAdd(1, .acq_rel);
        std.debug.assert(prev > 0);
    }

    fn release(self: *SharedAotModule) void {
        if (self.refcount.fetchSub(1, .acq_rel) == 1) {
            const alloc = self.allocator;
            if (self.packed_memory) |*mem| mem.deinit();
            for (self.per_func_memories) |*mem| mem.deinit();
            if (self.per_func_memories.len != 0) alloc.free(self.per_func_memories);
            alloc.free(self.funcs);
            alloc.destroy(self);
        }
    }

    fn releaseErased(raw: *anyopaque) void {
        const self: *SharedAotModule = @ptrCast(@alignCast(raw));
        self.release();
    }

    fn codeSliceAt(self: *const SharedAotModule, idx: usize) []const u8 {
        const f = self.funcs[idx];
        if (self.packed_memory) |*mem| {
            return mem.executableBytes()[f.code_off .. f.code_off + f.code_len];
        }
        return self.per_func_memories[idx].executableBytes();
    }

    /// Fail-closed verifier and W^X publisher: validates SHA-256 integrity,
    /// `CompatibilityKey`, module fingerprint, host ABI, CPU features, code
    /// budget, and every function's `ArtifactEnvelope` BEFORE mapping any W^X
    /// executable memory.
    pub fn publishFromBytes(
        allocator: std.mem.Allocator,
        mod: *const types.Module,
        bytes: []const u8,
        host_cpu_features: u64,
        limits: artifact_format.ResourceLimits,
        max_code_bytes: ?usize,
    ) AotError!*SharedAotModule {
        return publishFromBytesWithMitigations(
            allocator,
            mod,
            bytes,
            host_cpu_features,
            .{},
            limits,
            max_code_bytes,
        );
    }

    pub fn publishFromBytesWithMitigations(
        allocator: std.mem.Allocator,
        mod: *const types.Module,
        bytes: []const u8,
        host_cpu_features: u64,
        mitigations: backend_contract.MitigationPolicy,
        limits: artifact_format.ResourceLimits,
        max_code_bytes: ?usize,
    ) AotError!*SharedAotModule {
        const host_abi = backend_contract.TargetAbi.host() orelse return error.TargetMismatch;
        if (!baseline.supported) return error.UnsupportedTarget;
        if (executable_memory.runtimePolicy() == .restricted_no_jit) return error.PolicyRestricted;

        const expected = artifact_format.CompatibilityKey{
            .engine_semantics_version = semantics_version,
            .feature_flags = featureFlagsWithMitigations(mod.features, mitigations),
            .target_abi = host_abi,
            .cpu_features = host_cpu_features,
            .deps_fingerprint = moduleFingerprint(mod),
        };
        var decoded = try artifact_format.decodeVerified(allocator, bytes, expected, limits);
        defer decoded.deinit();
        if (decoded.kind != .wasm_aot) return error.InvalidArtifactKind;
        if ((decoded.constants.len % fields_per_func) != 0) return error.MalformedAotMetadata;
        if (max_code_bytes) |cap| {
            if (decoded.code.len > cap) return error.CodeBudgetExceeded;
        }

        const fn_count = decoded.constants.len / fields_per_func;
        const funcs = try allocator.alloc(PackedFuncMeta, fn_count);
        errdefer allocator.free(funcs);

        // Phase 1: validate ALL descriptors, module signatures, code bounds,
        // alignment, and backend contracts BEFORE touching executable memory!
        var prev_def: ?u32 = null;
        var prev_end_off: usize = 0;
        var total_code_bytes: usize = 0;
        for (0..fn_count) |idx| {
            const base = idx * fields_per_func;
            const def_idx = try readConstU32(decoded.constants[base + 0]);
            const code_off = try readConstU32(decoded.constants[base + 1]);
            const code_len = try readConstU32(decoded.constants[base + 2]);
            const param_count = try readConstU32(decoded.constants[base + 3]);
            const result_count = try readConstU32(decoded.constants[base + 4]);
            const total_locals = try readConstU32(decoded.constants[base + 5]);
            const frame_slots = try readConstU32(decoded.constants[base + 6]);
            const flags_bits = try readConstU32(decoded.constants[base + 7]);
            const unwind_kind = try readConstU32(decoded.constants[base + 8]);
            const epilogue_off = try readConstU32(decoded.constants[base + 9]);
            const saved_packed = try readConstU32(decoded.constants[base + 10]);

            if (def_idx >= mod.funcs.len or def_idx >= mod.code.len) return error.MalformedAotMetadata;
            if (prev_def) |p| if (def_idx <= p) return error.MalformedAotMetadata;
            prev_def = def_idx;

            if ((flags_bits & ~@as(u32, 0xF)) != 0) return error.MalformedAotMetadata;
            const fty = mod.funcTypeAt(mod.funcs[def_idx]) orelse return error.MalformedAotMetadata;
            const body = &mod.code[def_idx];
            if (param_count != fty.params.len or result_count != fty.results.len) return error.MalformedAotMetadata;
            const expected_locals = std.math.add(u32, param_count, @as(u32, @intCast(body.locals.len))) catch
                return error.MalformedAotMetadata;
            if (total_locals != expected_locals) return error.MalformedAotMetadata;
            const operand_depth: u32 = if (def_idx < mod.operand_depths.len) mod.operand_depths[def_idx] else 0;
            const needed_stack = std.math.add(u32, total_locals, operand_depth) catch
                return error.MalformedAotMetadata;
            const min_slots = @max(needed_stack, @max(param_count, result_count));
            const has_calls = (flags_bits & 1) != 0;
            if (!has_calls and baseline.funcBodyHasCalls(body)) return error.MalformedAotMetadata;
            const has_v128 = (flags_bits & 4) != 0;
            const max_slots: u32 = if (has_v128) @intCast(baseline.max_frame_slots_v128) else @intCast(baseline.max_frame_slots);
            if (frame_slots < min_slots or frame_slots > max_slots) return error.MalformedAotMetadata;
            if (!has_v128 and funcNeedsV128(mod, fty, body)) return error.MalformedAotMetadata;

            // Enforce exact 16-byte zero-padded packing so unverified executable
            // bytes cannot be smuggled into inter-function gaps.
            const expected_off = std.mem.alignForward(usize, prev_end_off, 16);
            if (code_off != expected_off) return error.MalformedAotMetadata;
            const end_off = std.math.add(usize, code_off, code_len) catch return error.MalformedAotMetadata;
            if (end_off > decoded.code.len or code_len == 0) return error.MalformedAotMetadata;
            for (decoded.code[prev_end_off..code_off]) |pad_byte| {
                if (pad_byte != 0) return error.MalformedAotMetadata;
            }
            prev_end_off = end_off;
            const fn_code = decoded.code[code_off..end_off];

            const unwind: observability.UnwindPlan = switch (unwind_kind) {
                1 => blk: {
                    if ((saved_packed >> 16) != 0) return error.MalformedAotMetadata;
                    break :blk .{ .aarch64_frame_pointer = .{
                        .epilogue_offset = epilogue_off,
                        .saved_gpr_count = @truncate(saved_packed & 0xff),
                        .saved_float_count = @truncate((saved_packed >> 8) & 0xff),
                    } };
                },
                2 => blk: {
                    if ((saved_packed >> 8) != 0) return error.MalformedAotMetadata;
                    break :blk .{ .x86_64_frame_pointer = .{
                        .epilogue_offset = epilogue_off,
                        .saved_gpr_count = @truncate(saved_packed & 0xff),
                    } };
                },
                else => return error.MalformedAotMetadata,
            };
            const used_opt = (flags_bits & 8) != 0;
            const env = backend_contract.ArtifactEnvelope{
                .abi = host_abi,
                .mitigations = mitigations,
                .kind = if (used_opt) .wasm_optimizer else .wasm_baseline,
                .code = fn_code,
                .unwind = unwind,
            };
            env.verify() catch return error.MalformedAotMetadata;

            total_code_bytes = std.math.add(usize, total_code_bytes, code_len) catch return error.CodeBudgetExceeded;
            if (max_code_bytes) |cap| {
                if (total_code_bytes > cap) return error.CodeBudgetExceeded;
            }

            funcs[idx] = .{
                .def_idx = def_idx,
                .code_off = code_off,
                .code_len = code_len,
                .param_count = param_count,
                .result_count = result_count,
                .total_locals = total_locals,
                .frame_slots = frame_slots,
                .has_calls = (flags_bits & 1) != 0,
                .has_loops = (flags_bits & 2) != 0,
                .has_v128 = (flags_bits & 4) != 0,
                .used_optimizer = used_opt,
                .unwind = unwind,
            };
        }

        // Reject trailing unverified executable bytes beyond the last function.
        if (prev_end_off != decoded.code.len) {
            if (fn_count == 0 or decoded.code.len - prev_end_off >= 16) return error.MalformedAotMetadata;
            for (decoded.code[prev_end_off..]) |pad_byte| {
                if (pad_byte != 0) return error.MalformedAotMetadata;
            }
        }

        // Phase 2: publish verified machine code into W^X executable memory.
        var packed_mem: ?executable_memory.Memory = null;
        errdefer if (packed_mem) |*m| m.deinit();
        var per_func_mems: []executable_memory.Memory = &.{};
        var per_func_init: usize = 0;
        errdefer {
            for (per_func_mems[0..per_func_init]) |*m| m.deinit();
            if (per_func_mems.len != 0) allocator.free(per_func_mems);
        }

        if (fn_count > 0) {
            if (comptime builtin.os.tag == .windows) {
                per_func_mems = try allocator.alloc(executable_memory.Memory, fn_count);
                for (funcs, 0..) |f, idx| {
                    const fn_code = decoded.code[f.code_off .. f.code_off + f.code_len];
                    const env = backend_contract.ArtifactEnvelope{
                        .abi = host_abi,
                        .kind = if (f.used_optimizer) .wasm_optimizer else .wasm_baseline,
                        .code = fn_code,
                        .unwind = f.unwind,
                    };
                    const pub_res = env.publishVerified() catch |err| switch (err) {
                        error.UnsupportedTarget, error.ProfileMismatch => return error.UnsupportedTarget,
                        error.JitPolicyRestricted => return error.PolicyRestricted,
                        error.CodeBudgetExceeded => return error.CodeBudgetExceeded,
                        else => return error.OutOfMemory,
                    };
                    per_func_mems[idx] = pub_res.memory;
                    per_func_init += 1;
                }
            } else {
                var mem = executable_memory.Memory.init(decoded.code.len) catch |err| switch (err) {
                    error.UnsupportedTarget => return error.UnsupportedTarget,
                    error.JitPolicyRestricted => return error.PolicyRestricted,
                    error.CodeBudgetExceeded => return error.CodeBudgetExceeded,
                    else => return error.OutOfMemory,
                };
                errdefer mem.deinit();
                @memcpy(mem.writableBytes()[0..decoded.code.len], decoded.code);
                mem.publish(decoded.code.len) catch return error.OutOfMemory;
                packed_mem = mem;
            }
        }

        var raw_sha256: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &raw_sha256, .{});

        var total_string_bytes: usize = 0;
        for (decoded.strings) |s| total_string_bytes += s.len;

        const shared = try allocator.create(SharedAotModule);
        shared.* = .{
            .allocator = allocator,
            .compat_digest = computeCompatDigest(expected),
            .module_fingerprint = expected.deps_fingerprint,
            .feature_flags = expected.feature_flags,
            .raw_sha256 = raw_sha256,
            .payload_sha256 = decoded.sha256,
            .packed_memory = packed_mem,
            .per_func_memories = per_func_mems,
            .funcs = funcs,
            .code_bytes = total_code_bytes,
            .packed_code_bytes = decoded.code.len,
            .string_count = decoded.strings.len,
            .string_bytes = total_string_bytes,
            .handler_count = decoded.handlers.len,
            .source_loc_count = decoded.source_locs.len,
            .refcount = .init(1),
        };
        return shared;
    }

    pub fn installIntoInstance(
        self: *SharedAotModule,
        allocator: std.mem.Allocator,
        inst: *exec.Instance,
    ) AotError!LoadReport {
        if (!baseline.supported) return error.UnsupportedTarget;
        if (executable_memory.runtimePolicy() == .restricted_no_jit) return error.PolicyRestricted;
        if (!std.mem.eql(u8, &self.module_fingerprint, &moduleFingerprint(inst.module)))
            return error.DependencyRevisionMismatch;
        if (self.feature_flags != featureFlags(inst.module.features))
            return error.FeatureFlagsMismatch;

        const store = (try inst.ensureNativeBaselineStore()) orelse return error.UnsupportedTarget;
        const entries = try allocator.alloc(baseline.SharedPrecompiledEntry, self.funcs.len);
        defer allocator.free(entries);

        for (self.funcs, 0..) |f, idx| {
            entries[idx] = .{
                .def_idx = f.def_idx,
                .code_slice = self.codeSliceAt(idx),
                .param_count = f.param_count,
                .result_count = f.result_count,
                .total_locals = f.total_locals,
                .frame_slots = f.frame_slots,
                .has_calls = f.has_calls,
                .has_loops = f.has_loops,
                .has_v128 = f.has_v128,
                .used_optimizer = f.used_optimizer,
                .unwind = f.unwind,
            };
        }

        // Retain one reference for `store`; if `installSharedPrecompiledBatch`
        // fails, release that reference immediately (errdefer).
        self.retain();
        errdefer self.release();
        const owner = baseline.SharedCodeOwner{
            .ctx = @ptrCast(self),
            .release = releaseErased,
        };
        const rep = try store.installSharedPrecompiledBatch(inst.module, entries, owner);
        return .{
            .loaded_functions = rep.loaded_functions,
            .optimized_functions = rep.optimized_functions,
            .code_bytes = rep.code_bytes,
            .sha256 = self.payload_sha256,
        };
    }
};

/// Refcounted handle to a verified, already-published `SharedAotModule`.
/// Safe to hold, share across threads, and install into isolated `wasm.Instance`s
/// even after the originating `WasmAotCache` evicts the entry or calls `deinit()`.
pub const SharedAotHandle = struct {
    module: *SharedAotModule,

    pub fn retain(self: SharedAotHandle) SharedAotHandle {
        self.module.retain();
        return self;
    }

    pub fn release(self: SharedAotHandle) void {
        self.module.release();
    }

    pub fn codeBytes(self: SharedAotHandle) usize {
        return self.module.code_bytes;
    }

    pub fn functionCount(self: SharedAotHandle) usize {
        return self.module.funcs.len;
    }

    pub fn sha256(self: SharedAotHandle) [32]u8 {
        return self.module.payload_sha256;
    }

    pub fn installIntoInstance(
        self: SharedAotHandle,
        allocator: std.mem.Allocator,
        inst: *exec.Instance,
    ) AotError!LoadReport {
        return self.module.installIntoInstance(allocator, inst);
    }
};

/// Configuration for the bounded process-shared `WasmAotCache` (#480 / #499 / #1275).
pub const CacheConfig = struct {
    max_modules: usize = 16,
    max_code_bytes: usize = 32 * 1024 * 1024,
};

pub const CacheStats = struct {
    hits: u64 = 0,
    misses: u64 = 0,
    evictions: u64 = 0,
    uncached_oversize: u64 = 0,
    current_modules: usize = 0,
    current_code_bytes: usize = 0,
    peak_code_bytes: usize = 0,
    installations: u64 = 0,
};

/// Bounded, LRU-evicted, executable-byte-budgeted, thread-safe, refcounted
/// cache of packed `SharedAotModule`s (#480 / #486 / #499 / #1275).
///
/// Synchronization ruling (`docs/threads/bindings.md`):
/// - `entries`, `current_code_bytes`, `peak_code_bytes`, `hits`, `misses`,
///   `evictions`, and `uncached_oversize` are strictly protected by `mutex`.
/// - Artifact verification, W^X publication, and unmapping happen OUTSIDE
///   `mutex` so concurrent cold loads never serialize and hostile inputs never
///   pollute or hold the cache.
pub const WasmAotCache = struct {
    allocator: std.mem.Allocator,
    config: CacheConfig,
    mutex: std.atomic.Mutex = .unlocked,
    /// Ordered MRU (index 0) to LRU (index `len - 1`).
    entries: std.ArrayListUnmanaged(*SharedAotModule) = .empty,
    current_code_bytes: usize = 0,
    peak_code_bytes: usize = 0,
    hits: u64 = 0,
    misses: u64 = 0,
    evictions: u64 = 0,
    uncached_oversize: u64 = 0,
    installations: std.atomic.Value(u64) = .init(0),

    pub fn init(allocator: std.mem.Allocator, config: CacheConfig) WasmAotCache {
        return .{
            .allocator = allocator,
            .config = config,
        };
    }

    fn lock(self: *WasmAotCache) void {
        while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
    }

    fn unlock(self: *WasmAotCache) void {
        self.mutex.unlock();
    }

    fn promoteToMruLocked(self: *WasmAotCache, idx: usize) void {
        if (idx == 0) return;
        const entry = self.entries.items[idx];
        var i = idx;
        while (i > 0) : (i -= 1) {
            self.entries.items[i] = self.entries.items[i - 1];
        }
        self.entries.items[0] = entry;
    }

    pub fn clear(self: *WasmAotCache) void {
        while (true) {
            var batch: [32]*SharedAotModule = undefined;
            var batch_len: usize = 0;

            self.lock();
            while (self.entries.items.len > 0 and batch_len < batch.len) {
                const entry = self.entries.pop().?;
                self.current_code_bytes -= entry.code_bytes;
                batch[batch_len] = entry;
                batch_len += 1;
            }
            self.unlock();

            for (batch[0..batch_len]) |entry| entry.release();
            if (batch_len == 0) break;
        }
    }

    pub fn deinit(self: *WasmAotCache) void {
        self.clear();
        self.lock();
        self.entries.deinit(self.allocator);
        self.unlock();
    }

    pub fn stats(self: *WasmAotCache) CacheStats {
        self.lock();
        defer self.unlock();
        return .{
            .hits = self.hits,
            .misses = self.misses,
            .evictions = self.evictions,
            .uncached_oversize = self.uncached_oversize,
            .current_modules = self.entries.items.len,
            .current_code_bytes = self.current_code_bytes,
            .peak_code_bytes = self.peak_code_bytes,
            .installations = self.installations.load(.monotonic),
        };
    }

    /// Acquire a verified, already-published `SharedAotHandle` for `bytes`.
    pub fn getOrPublish(
        self: *WasmAotCache,
        mod: *const types.Module,
        bytes: []const u8,
        host_cpu_features: u64,
        limits: artifact_format.ResourceLimits,
    ) AotError!SharedAotHandle {
        return self.getOrPublishWithBudget(mod, bytes, host_cpu_features, limits, null);
    }

    fn getOrPublishWithBudget(
        self: *WasmAotCache,
        mod: *const types.Module,
        bytes: []const u8,
        host_cpu_features: u64,
        limits: artifact_format.ResourceLimits,
        max_code_bytes: ?usize,
    ) AotError!SharedAotHandle {
        const host_abi = backend_contract.TargetAbi.host() orelse return error.TargetMismatch;
        if (!baseline.supported) return error.UnsupportedTarget;
        if (executable_memory.runtimePolicy() == .restricted_no_jit) return error.PolicyRestricted;

        const expected = artifact_format.CompatibilityKey{
            .engine_semantics_version = semantics_version,
            .feature_flags = featureFlags(mod.features),
            .target_abi = host_abi,
            .cpu_features = host_cpu_features,
            .deps_fingerprint = moduleFingerprint(mod),
        };
        const compat_digest = computeCompatDigest(expected);
        var raw_sha256: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &raw_sha256, .{});

        // Fast path: check cache under lock.
        {
            self.lock();
            defer self.unlock();
            for (self.entries.items, 0..) |entry, idx| {
                if (std.mem.eql(u8, &entry.compat_digest, &compat_digest) and
                    std.mem.eql(u8, &entry.raw_sha256, &raw_sha256))
                {
                    if (bytes.len > limits.max_artifact_bytes or
                        entry.packed_code_bytes > limits.max_code_bytes or
                        entry.code_bytes > limits.max_code_bytes or
                        entry.funcs.len * fields_per_func > limits.max_constants or
                        entry.string_count > limits.max_strings or
                        entry.string_bytes > limits.max_string_bytes or
                        entry.handler_count > limits.max_handlers or
                        entry.source_loc_count > limits.max_source_locs)
                        return error.ResourceLimitExceeded;
                    if (max_code_bytes) |cap| {
                        if (entry.packed_code_bytes > cap or entry.code_bytes > cap) return error.CodeBudgetExceeded;
                    }
                    self.promoteToMruLocked(idx);
                    entry.retain();
                    self.hits += 1;
                    return .{ .module = entry };
                }
            }
        }

        // Slow path: verify & publish outside lock.
        const published = try SharedAotModule.publishFromBytes(
            self.allocator,
            mod,
            bytes,
            host_cpu_features,
            limits,
            max_code_bytes,
        );

        var duplicate_to_drop: ?*SharedAotModule = null;
        var result: *SharedAotModule = published;
        var counted_miss = false;

        while (true) {
            var evicted_batch: [32]*SharedAotModule = undefined;
            var evicted_len: usize = 0;
            var need_more_evictions = false;

            {
                self.lock();
                defer self.unlock();
                if (!counted_miss) {
                    self.misses += 1;
                    counted_miss = true;
                }

                var found_existing: ?usize = null;
                for (self.entries.items, 0..) |entry, idx| {
                    if (std.mem.eql(u8, &entry.compat_digest, &compat_digest) and
                        std.mem.eql(u8, &entry.raw_sha256, &raw_sha256))
                    {
                        found_existing = idx;
                        break;
                    }
                }

                if (found_existing) |idx| {
                    const existing = self.entries.items[idx];
                    self.promoteToMruLocked(idx);
                    existing.retain();
                    result = existing;
                    duplicate_to_drop = published;
                } else if (self.config.max_modules == 0 or published.code_bytes > self.config.max_code_bytes) {
                    self.uncached_oversize += 1;
                } else {
                    const target_cap = @min(self.config.max_modules, self.entries.items.len + 1);
                    if (self.entries.ensureTotalCapacity(self.allocator, target_cap)) |_| {
                        while (self.entries.items.len > 0 and
                            (self.entries.items.len >= self.config.max_modules or
                                published.code_bytes > self.config.max_code_bytes - self.current_code_bytes))
                        {
                            if (evicted_len == evicted_batch.len) {
                                need_more_evictions = true;
                                break;
                            }
                            const victim = self.entries.pop().?;
                            self.current_code_bytes -= victim.code_bytes;
                            self.evictions += 1;
                            evicted_batch[evicted_len] = victim;
                            evicted_len += 1;
                        }

                        if (!need_more_evictions) {
                            self.entries.appendAssumeCapacity(published);
                            var i: usize = self.entries.items.len - 1;
                            while (i > 0) : (i -= 1) {
                                self.entries.items[i] = self.entries.items[i - 1];
                            }
                            self.entries.items[0] = published;

                            published.retain(); // 1 for cache + 1 for caller
                            self.current_code_bytes += published.code_bytes;
                            if (self.current_code_bytes > self.peak_code_bytes) {
                                self.peak_code_bytes = self.current_code_bytes;
                            }
                        }
                    } else |_| {
                        self.uncached_oversize += 1;
                    }
                }
            }

            // Always unmap/release evicted victims OUTSIDE the spinlock.
            for (evicted_batch[0..evicted_len]) |victim| victim.release();
            if (!need_more_evictions) break;
        }

        if (duplicate_to_drop) |dup| dup.release();

        return .{ .module = result };
    }

    /// Load a cached or freshly published `SharedAotModule` into `inst`,
    /// sharing one RX mapping across all instances of the same artifact.
    pub fn loadIntoInstance(
        self: *WasmAotCache,
        inst: *exec.Instance,
        bytes: []const u8,
        host_cpu_features: u64,
        limits: artifact_format.ResourceLimits,
    ) AotError!LoadReport {
        const handle = try self.getOrPublishWithBudget(
            inst.module,
            bytes,
            host_cpu_features,
            limits,
            inst.native_code_budget_bytes,
        );
        defer handle.release();
        const rep = try handle.installIntoInstance(self.allocator, inst);
        _ = self.installations.fetchAdd(1, .monotonic);
        return rep;
    }
};

/// Fail-closed AOT loader: verifies container integrity, compatibility key,
/// module fingerprint, host ABI, CPU features, code budget, and every
/// function's `ArtifactEnvelope` BEFORE mapping any W^X executable memory,
/// then packs all functions into ONE shared RX mapping (macOS/Linux) and
/// installs them into `inst` for zero-compile native execution.
pub fn loadIntoInstance(
    allocator: std.mem.Allocator,
    inst: *exec.Instance,
    bytes: []const u8,
    host_cpu_features: u64,
    limits: artifact_format.ResourceLimits,
) AotError!LoadReport {
    const shared = try SharedAotModule.publishFromBytes(
        allocator,
        inst.module,
        bytes,
        host_cpu_features,
        limits,
        inst.native_code_budget_bytes,
    );
    defer shared.release();
    return shared.installIntoInstance(allocator, inst);
}

// ===========================================================================
// End-to-end AOT packaging, cross-target compilation, execution, and hostile
// rejection tests (#499 / #1168)
// ===========================================================================

test "wasm aot: 5-target offline cross-ABI compilation (even under restricted_no_jit)" {
    const alloc = std.testing.allocator;
    const decode = @import("decode.zig");
    const validate = @import("validate.zig");

    // 2-function module: f0(x)=x*3+1, f1(n)=sum(1..n)
    const wasm_bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x06, 0x01, 0x60, 0x01, 0x7f, 0x01, 0x7f,
        0x03, 0x03, 0x02, 0x00, 0x00,
        0x07, 0x0c, 0x02,
        0x02, 'f', '0', 0x00, 0x00,
        0x03, 's', 'u', 'm', 0x00, 0x01,
        0x0a, 0x26, 0x02,
        0x0a, 0x00, 0x20, 0x00, 0x41, 0x03, 0x6c, 0x41, 0x01, 0x6a, 0x0b,
        0x19, 0x01, 0x01, 0x7f,
        0x03, 0x40,
        0x20, 0x01, 0x20, 0x00, 0x6a, 0x21, 0x01,
        0x20, 0x00, 0x41, 0x01, 0x6b, 0x22, 0x00,
        0x0d, 0x00,
        0x0b,
        0x20, 0x01, 0x0b,
    };
    var diag = types.Diagnostic{};
    const mod = try decode.decode(alloc, &wasm_bytes, &diag);
    defer decode.destroyModule(alloc, mod);
    try validate.validate(mod, &diag);

    const acct_before = executable_memory.accountingSnapshot();
    defer executable_memory.setRuntimePolicy(.allow_native);
    executable_memory.setRuntimePolicy(.restricted_no_jit);

    const all_abis = [_]backend_contract.TargetAbi{
        .darwin_aarch64,
        .linux_aarch64,
        .darwin_x86_64,
        .linux_x86_64,
        .windows_x86_64,
    };
    for (all_abis) |abi| {
        const a1 = try compileModule(alloc, mod, .{ .target_abi = abi });
        defer alloc.free(a1);
        const a2 = try compileModule(alloc, mod, .{ .target_abi = abi });
        defer alloc.free(a2);
        try std.testing.expectEqualSlices(u8, a1, a2);
    }

    // Offline AOT compilation allocated ZERO executable mappings!
    const acct_after = executable_memory.accountingSnapshot();
    try std.testing.expectEqual(acct_before.live_mappings, acct_after.live_mappings);
    try std.testing.expectEqual(acct_before.total_publications, acct_after.total_publications);
}

test "wasm aot: host round-trip zero-compile execution, differential oracle, and hostile rejection (#499 / #1168)" {
    if (!baseline.supported) return;
    const host_abi = backend_contract.TargetAbi.host() orelse return;
    const alloc = std.testing.allocator;
    const decode = @import("decode.zig");
    const validate = @import("validate.zig");

    const wasm_bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x06, 0x01, 0x60, 0x01, 0x7f, 0x01, 0x7f,
        0x03, 0x03, 0x02, 0x00, 0x00,
        0x07, 0x0c, 0x02,
        0x02, 'f', '0', 0x00, 0x00,
        0x03, 's', 'u', 'm', 0x00, 0x01,
        0x0a, 0x26, 0x02,
        0x0a, 0x00, 0x20, 0x00, 0x41, 0x03, 0x6c, 0x41, 0x01, 0x6a, 0x0b,
        0x19, 0x01, 0x01, 0x7f,
        0x03, 0x40,
        0x20, 0x01, 0x20, 0x00, 0x6a, 0x21, 0x01,
        0x20, 0x00, 0x41, 0x01, 0x6b, 0x22, 0x00,
        0x0d, 0x00,
        0x0b,
        0x20, 0x01, 0x0b,
    };
    const other_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x06, 0x01, 0x60, 0x01, 0x7f, 0x01, 0x7f,
        0x03, 0x02, 0x01, 0x00,
        0x0a, 0x09, 0x01,
        0x07, 0x00, 0x20, 0x00, 0x41, 0x07, 0x6a, 0x0b,
    };
    var diag = types.Diagnostic{};
    const mod = try decode.decode(alloc, &wasm_bytes, &diag);
    defer decode.destroyModule(alloc, mod);
    try validate.validate(mod, &diag);
    const other_mod = try decode.decode(alloc, &other_wasm, &diag);
    defer decode.destroyModule(alloc, other_mod);
    try validate.validate(other_mod, &diag);

    const aot_bytes = try compileModule(alloc, mod, .{ .target_abi = host_abi, .cpu_features = 0b101 });
    defer alloc.free(aot_bytes);

    const wrong_abi: backend_contract.TargetAbi = if (host_abi == .linux_x86_64) .darwin_aarch64 else .linux_x86_64;
    const wrong_abi_bytes = try compileModule(alloc, mod, .{ .target_abi = wrong_abi });
    defer alloc.free(wrong_abi_bytes);

    const acct_before = executable_memory.accountingSnapshot();

    // 1. Load into fresh Instance and execute differentially vs portable interpreter!
    {
        const aot_inst = try exec.instantiate(alloc, mod, .{}, &diag);
        defer exec.destroyInstance(alloc, aot_inst);
        const interp_inst = try exec.instantiate(alloc, mod, .{}, &diag);
        defer exec.destroyInstance(alloc, interp_inst);
        interp_inst.enable_native_baseline = false;

        const report = try loadIntoInstance(alloc, aot_inst, aot_bytes, 0b111, .{});
        try std.testing.expectEqual(@as(usize, 2), report.loaded_functions);
        try std.testing.expect(report.code_bytes > 0);

        const st = aot_inst.nativeBaselineStats();
        try std.testing.expectEqual(@as(usize, 2), st.aot_loaded_functions);
        try std.testing.expectEqual(@as(usize, 2), st.compiled_functions);
        try std.testing.expectEqual(@as(usize, 2), st.published_symbols);

        const inputs = [_]u64{ 1, 2, 7, 100, 1000 };
        for (inputs) |inp| {
            var out_aot = [_]u64{0};
            var out_interp = [_]u64{0};
            try exec.invoke(aot_inst, 0, &.{inp}, &out_aot, &diag);
            try exec.invoke(interp_inst, 0, &.{inp}, &out_interp, &diag);
            try std.testing.expectEqual(out_interp[0], out_aot[0]);

            try exec.invoke(aot_inst, 1, &.{inp}, &out_aot, &diag);
            try exec.invoke(interp_inst, 1, &.{inp}, &out_interp, &diag);
            try std.testing.expectEqual(out_interp[0], out_aot[0]);
        }

        // Zero additional compilations occurred at invoke time!
        const st_after = aot_inst.nativeBaselineStats();
        try std.testing.expectEqual(@as(usize, 2), st_after.compiled_functions);
        try std.testing.expectEqual(@as(usize, 10), st_after.native_entries);
    }

    // 2. Hostile rejections leave zero executable mappings allocated!
    {
        const inst = try exec.instantiate(alloc, mod, .{}, &diag);
        defer exec.destroyInstance(alloc, inst);
        const other_inst = try exec.instantiate(alloc, other_mod, .{}, &diag);
        defer exec.destroyInstance(alloc, other_inst);

        // Wrong TargetAbi
        try std.testing.expectError(error.TargetMismatch, loadIntoInstance(alloc, inst, wrong_abi_bytes, 0b111, .{}));
        // Missing CPU feature bit
        try std.testing.expectError(error.CpuFeaturesUnsupported, loadIntoInstance(alloc, inst, aot_bytes, 0b001, .{}));
        // Wrong Wasm module fingerprint
        try std.testing.expectError(error.DependencyRevisionMismatch, loadIntoInstance(alloc, other_inst, aot_bytes, 0b111, .{}));
        // Tampered code byte
        const tampered = try alloc.dupe(u8, aot_bytes);
        defer alloc.free(tampered);
        tampered[tampered.len - 1] ^= 0x80;
        try std.testing.expectError(error.IntegrityCheckFailed, loadIntoInstance(alloc, inst, tampered, 0b111, .{}));
        // Restricted-JIT policy
        defer executable_memory.setRuntimePolicy(.allow_native);
        executable_memory.setRuntimePolicy(.restricted_no_jit);
        try std.testing.expectError(error.PolicyRestricted, loadIntoInstance(alloc, inst, aot_bytes, 0b111, .{}));
    }

    const acct_after = executable_memory.accountingSnapshot();
    try std.testing.expectEqual(acct_before.live_mappings, acct_after.live_mappings);
    try std.testing.expectEqual(acct_before.live_code_bytes, acct_after.live_code_bytes);
}

test "wasm aot: AArch64 LSE + DotProd CPU feature propagation and fail-closed gating (#1204)" {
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
    };

    var wasm: std.ArrayList(u8) = .empty;
    defer wasm.deinit(alloc);
    try wasm.appendSlice(alloc, &.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 });
    // Type 0: (i32, i32) -> i32 (atomic rmw add); Type 1: (v128, v128, v128) -> v128 (relaxed dot add)
    try H.appendSec(&wasm, alloc, 1, &.{
        2,
        0x60, 2, 0x7f, 0x7f, 1, 0x7f,
        0x60, 3, 0x7b, 0x7b, 0x7b, 1, 0x7b,
    });
    try H.appendSec(&wasm, alloc, 3, &.{ 2, 0, 1 });
    try H.appendSec(&wasm, alloc, 5, &.{ 1, 0x03, 1, 2 }); // shared memory

    // Body 0: i32.atomic.rmw.add(addr, delta)
    const b0 = [_]u8{ 0, 0x20, 0, 0x20, 1, 0xfe, 0x1e, 2, 0, 0x0b };
    // Body 1: i32x4.relaxed_dot_i8x16_i7x16_add_s(a, b, acc) (subop 275 = 0x93, 0x02)
    const b1 = [_]u8{ 0, 0x20, 0, 0x20, 1, 0x20, 2, 0xfd, 0x93, 0x02, 0x0b };
    var code_sec: std.ArrayList(u8) = .empty;
    defer code_sec.deinit(alloc);
    try code_sec.append(alloc, 2);
    try H.appendUleb(&code_sec, alloc, b0.len);
    try code_sec.appendSlice(alloc, &b0);
    try H.appendUleb(&code_sec, alloc, b1.len);
    try code_sec.appendSlice(alloc, &b1);
    try H.appendSec(&wasm, alloc, 10, code_sec.items);

    var diag = types.Diagnostic{};
    const feats = types.Features{ .threads = true, .fixed_width_simd = true, .relaxed_simd = true };
    const mod = try decode.decodeWithFeatures(alloc, wasm.items, feats, &diag);
    defer decode.destroyModule(alloc, mod);
    try validate.validate(mod, &diag);

    const portable = try compileModule(alloc, mod, .{
        .target_abi = .darwin_aarch64,
        .cpu_features = 0,
        .enable_optimize = true,
    });
    defer alloc.free(portable);

    const lse_dotprod = try compileModule(alloc, mod, .{
        .target_abi = .darwin_aarch64,
        .cpu_features = CpuFeature.aarch64_lse | CpuFeature.aarch64_dotprod,
        .enable_optimize = true,
    });
    defer alloc.free(lse_dotprod);

    // LSE + SDOT artifact must be strictly smaller than portable LL/SC + SMLAL2 artifact!
    try std.testing.expect(lse_dotprod.len < portable.len);

    // Live host execution & fail-closed feature gating on AArch64 hosts.
    const host_abi = backend_contract.TargetAbi.host() orelse return;
    if (host_abi != .darwin_aarch64 and host_abi != .linux_aarch64) return;
    const host_feats = hostCpuFeatures();

    const host_feat_bytes = try compileModule(alloc, mod, .{
        .target_abi = host_abi,
        .cpu_features = host_feats,
        .enable_optimize = true,
    });
    defer alloc.free(host_feat_bytes);

    const aot_inst = try exec.instantiate(alloc, mod, .{}, &diag);
    defer exec.destroyInstance(alloc, aot_inst);
    const int_inst = try exec.instantiate(alloc, mod, .{}, &diag);
    defer exec.destroyInstance(alloc, int_inst);
    int_inst.enable_native_baseline = false;

    // If host supports LSE or DotProd, loading with host_cpu_features=0 must fail closed!
    if (host_feats != 0) {
        try std.testing.expectError(
            error.CpuFeaturesUnsupported,
            loadIntoInstance(alloc, aot_inst, host_feat_bytes, 0, .{}),
        );
    }

    const rep = try loadIntoInstance(alloc, aot_inst, host_feat_bytes, host_feats, .{});
    try std.testing.expectEqual(@as(usize, 2), rep.loaded_functions);
    try std.testing.expectEqual(@as(usize, 2), rep.optimized_functions);

    // Execute atomic rmw add live via AOT-loaded LSE code vs interpreter!
    var out_aot = [_]u64{0};
    var out_int = [_]u64{0};
    try exec.invoke(aot_inst, 0, &.{ 0, 42 }, &out_aot, &diag);
    try exec.invoke(int_inst, 0, &.{ 0, 42 }, &out_int, &diag);
    try std.testing.expectEqual(out_int[0], out_aot[0]);
    try exec.invoke(aot_inst, 0, &.{ 0, 99 }, &out_aot, &diag);
    try exec.invoke(int_inst, 0, &.{ 0, 99 }, &out_int, &diag);
    try std.testing.expectEqual(@as(u64, 42), out_aot[0]);
    try std.testing.expectEqual(out_int[0], out_aot[0]);
}

fn buildFourFuncTestModule(alloc: std.mem.Allocator, k_mul: u8, k_add: u8) !*types.Module {
    const decode = @import("decode.zig");
    const validate = @import("validate.zig");
    // 4-function module:
    //   f0(x) = x * k_mul
    //   f1(x) = x + k_add
    //   f2(x) = x ^ 0x55
    //   f3(x) = (x * k_mul) + k_add
    const wasm_bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
        // Type section: 1 type (i32) -> (i32)
        0x01, 0x06, 0x01, 0x60, 0x01, 0x7f, 0x01, 0x7f,
        // Function section: 4 functions of type 0
        0x03, 0x05, 0x04, 0x00, 0x00, 0x00, 0x00,
        // Export section: f0..f3
        0x07, 0x15, 0x04,
        0x02, 'f',  '0',  0x00, 0x00,
        0x02, 'f',  '1',  0x00, 0x01,
        0x02, 'f',  '2',  0x00, 0x02,
        0x02, 'f',  '3',  0x00, 0x03,
        // Code section: 4 bodies
        0x0a, 0x24, 0x04,
        // f0: local.get 0; i32.const k_mul; i32.mul; end (7 bytes)
        0x07, 0x00, 0x20, 0x00, 0x41, k_mul, 0x6c, 0x0b,
        // f1: local.get 0; i32.const k_add; i32.add; end (7 bytes)
        0x07, 0x00, 0x20, 0x00, 0x41, k_add, 0x6a, 0x0b,
        // f2: local.get 0; i32.const 0x25; i32.xor; end (7 bytes)
        0x07, 0x00, 0x20, 0x00, 0x41, 0x25, 0x73, 0x0b,
        // f3: local.get 0; i32.const k_mul; i32.mul; i32.const k_add; i32.add; end (10 bytes)
        0x0a, 0x00, 0x20, 0x00, 0x41, k_mul, 0x6c, 0x41, k_add, 0x6a, 0x0b,
    };
    var diag = types.Diagnostic{};
    const mod = try decode.decode(alloc, &wasm_bytes, &diag);
    errdefer decode.destroyModule(alloc, mod);
    try validate.validate(mod, &diag);
    return mod;
}

test "wasm aot: single packed RX mapping per module with per-function observability PC lookup (#480 / #501 / #1275)" {
    if (!baseline.supported) return;
    const host_abi = backend_contract.TargetAbi.host() orelse return;
    const alloc = std.testing.allocator;
    const decode = @import("decode.zig");

    const mod = try buildFourFuncTestModule(alloc, 5, 11);
    defer decode.destroyModule(alloc, mod);

    const aot_bytes = try compileModule(alloc, mod, .{
        .target_abi = host_abi,
        .cpu_features = hostCpuFeatures(),
        .enable_optimize = true,
    });
    defer alloc.free(aot_bytes);

    const acct_before = executable_memory.accountingSnapshot();
    {
        var diag = types.Diagnostic{};
        const aot_inst = try exec.instantiate(alloc, mod, .{}, &diag);
        defer exec.destroyInstance(alloc, aot_inst);
        const int_inst = try exec.instantiate(alloc, mod, .{}, &diag);
        defer exec.destroyInstance(alloc, int_inst);
        int_inst.enable_native_baseline = false;

        const rep = try loadIntoInstance(alloc, aot_inst, aot_bytes, hostCpuFeatures(), .{});
        try std.testing.expectEqual(@as(usize, 4), rep.loaded_functions);

        // On macOS/Linux, all 4 functions share ONE packed W^X mapping!
        const acct_loaded = executable_memory.accountingSnapshot();
        if (builtin.os.tag != .windows) {
            try std.testing.expectEqual(acct_before.live_mappings + 1, acct_loaded.live_mappings);
            try std.testing.expectEqual(acct_before.total_publications + 1, acct_loaded.total_publications);
        }

        // Verify exact live execution parity across all 4 packed functions.
        const store = (try aot_inst.ensureNativeBaselineStore()).?;
        const expected_names = [_][]const u8{ "f0", "f1", "f2", "f3" };
        for (0..4) |fn_idx| {
            var out_aot = [_]u64{0};
            var out_int = [_]u64{0};
            try exec.invoke(aot_inst, @intCast(fn_idx), &.{17}, &out_aot, &diag);
            try exec.invoke(int_inst, @intCast(fn_idx), &.{17}, &out_int, &diag);
            try std.testing.expectEqual(out_int[0], out_aot[0]);

            // Signal-safe observability registry must resolve each individual
            // function's PC inside the shared packed RX segment (#501).
            const pc = store.call_entries[fn_idx];
            try std.testing.expect(pc != 0);
            var sym_buf: [128]u8 = undefined;
            var fn_buf: [64]u8 = undefined;
            var url_buf: [32]u8 = undefined;
            const snap = (try store.lookupNativePc(pc, .{
                .symbol_name = &sym_buf,
                .function_name = &fn_buf,
                .source_url = &url_buf,
            })) orelse return error.TestUnexpectedResult;
            try std.testing.expectEqualStrings(expected_names[fn_idx], snap.function_name);
        }
    }
    const acct_after = executable_memory.accountingSnapshot();
    try std.testing.expectEqual(acct_before.live_mappings, acct_after.live_mappings);
    try std.testing.expectEqual(acct_before.live_mapping_bytes, acct_after.live_mapping_bytes);
}

test "wasm aot: WasmAotCache shares one RX mapping across instances, enforces LRU & oversize bypass, and survives cache.deinit (#480 / #499 / #1275)" {
    if (!baseline.supported) return;
    const host_abi = backend_contract.TargetAbi.host() orelse return;
    const alloc = std.testing.allocator;
    const decode = @import("decode.zig");
    const host_feats = hostCpuFeatures();

    const mod_a = try buildFourFuncTestModule(alloc, 3, 7);
    defer decode.destroyModule(alloc, mod_a);
    const mod_b = try buildFourFuncTestModule(alloc, 5, 9);
    defer decode.destroyModule(alloc, mod_b);
    const mod_c = try buildFourFuncTestModule(alloc, 7, 13);
    defer decode.destroyModule(alloc, mod_c);

    const aot_a = try compileModule(alloc, mod_a, .{ .target_abi = host_abi, .cpu_features = host_feats });
    defer alloc.free(aot_a);
    const aot_b = try compileModule(alloc, mod_b, .{ .target_abi = host_abi, .cpu_features = host_feats });
    defer alloc.free(aot_b);
    const aot_c = try compileModule(alloc, mod_c, .{ .target_abi = host_abi, .cpu_features = host_feats });
    defer alloc.free(aot_c);

    const acct_before = executable_memory.accountingSnapshot();
    {
        var cache = WasmAotCache.init(alloc, .{ .max_modules = 2, .max_code_bytes = 4 * 1024 * 1024 });
        var diag = types.Diagnostic{};

        // Load mod_a into 4 independent instances -> ONLY 1 RX mapping published!
        var insts: [4]*exec.Instance = undefined;
        var insts_init: usize = 0;
        defer for (insts[0..insts_init]) |inst| exec.destroyInstance(alloc, inst);

        for (0..4) |i| {
            insts[i] = try exec.instantiate(alloc, mod_a, .{}, &diag);
            insts_init += 1;
            const rep = try cache.loadIntoInstance(insts[i], aot_a, host_feats, .{});
            try std.testing.expectEqual(@as(usize, 4), rep.loaded_functions);
        }
        if (builtin.os.tag != .windows) {
            const acct_4 = executable_memory.accountingSnapshot();
            try std.testing.expectEqual(acct_before.live_mappings + 1, acct_4.live_mappings);
            try std.testing.expectEqual(acct_before.total_publications + 1, acct_4.total_publications);
        }
        try std.testing.expectEqual(@as(u64, 1), cache.stats().misses);
        try std.testing.expectEqual(@as(u64, 3), cache.stats().hits);

        // Insert mod_b, then hit mod_a (retaining a detached handle across cache.deinit),
        // then insert mod_c -> must evict mod_b (LRU).
        const hb = try cache.getOrPublish(mod_b, aot_b, host_feats, .{});
        hb.release();
        const detached_a = try cache.getOrPublish(mod_a, aot_a, host_feats, .{});
        defer detached_a.release();
        const hc = try cache.getOrPublish(mod_c, aot_c, host_feats, .{});
        hc.release();

        const st = cache.stats();
        try std.testing.expectEqual(@as(usize, 2), st.current_modules);
        try std.testing.expectEqual(@as(u64, 1), st.evictions);
        try std.testing.expectEqual(@as(u64, 4), st.installations);

        // Destroy cache while all 4 instances and `detached_a` are still alive!
        cache.deinit();

        // All 4 surviving instances must still execute live via shared RX code.
        for (insts) |inst| {
            var out = [_]u64{0};
            try exec.invoke(inst, 3, &.{10}, &out, &diag);
            try std.testing.expectEqual(@as(u64, 37), out[0]); // 10*3 + 7
        }

        // Detached handle must still install into a fresh 5th instance and run!
        const inst5 = try exec.instantiate(alloc, mod_a, .{}, &diag);
        defer exec.destroyInstance(alloc, inst5);
        _ = try detached_a.installIntoInstance(alloc, inst5);
        var out5 = [_]u64{0};
        try exec.invoke(inst5, 3, &.{12}, &out5, &diag);
        try std.testing.expectEqual(@as(u64, 43), out5[0]); // 12*3 + 7

        // Oversize bypass: tiny max_code_bytes must succeed without polluting cache.
        var tiny = WasmAotCache.init(alloc, .{ .max_modules = 4, .max_code_bytes = 8 });
        defer tiny.deinit();
        const over_inst = try exec.instantiate(alloc, mod_a, .{}, &diag);
        defer exec.destroyInstance(alloc, over_inst);
        const over_rep = try tiny.loadIntoInstance(over_inst, aot_a, host_feats, .{});
        try std.testing.expectEqual(@as(usize, 4), over_rep.loaded_functions);
        try std.testing.expectEqual(@as(usize, 0), tiny.stats().current_modules);
        try std.testing.expectEqual(@as(u64, 1), tiny.stats().uncached_oversize);
    }

    // All shared RX mappings must be cleanly retired once instances + handles + cache exit.
    const acct_after = executable_memory.accountingSnapshot();
    try std.testing.expectEqual(acct_before.live_mappings, acct_after.live_mappings);
    try std.testing.expectEqual(acct_before.live_mapping_bytes, acct_after.live_mapping_bytes);
}

test "wasm aot: concurrent multi-threaded WasmAotCache loading, eviction, and live native execution (#480 / #486 / #1275)" {
    if (!baseline.supported) return;
    const host_abi = backend_contract.TargetAbi.host() orelse return;
    const alloc = std.testing.allocator;
    const decode = @import("decode.zig");
    const host_feats = hostCpuFeatures();

    const mods = [3]*types.Module{
        try buildFourFuncTestModule(alloc, 3, 5),
        try buildFourFuncTestModule(alloc, 7, 11),
        try buildFourFuncTestModule(alloc, 9, 13),
    };
    defer for (mods) |m| decode.destroyModule(alloc, m);

    const aots = [3][]u8{
        try compileModule(alloc, mods[0], .{ .target_abi = host_abi, .cpu_features = host_feats }),
        try compileModule(alloc, mods[1], .{ .target_abi = host_abi, .cpu_features = host_feats }),
        try compileModule(alloc, mods[2], .{ .target_abi = host_abi, .cpu_features = host_feats }),
    };
    defer for (aots) |b| alloc.free(b);

    const expected_muls = [3]u64{ 3, 7, 9 };
    const expected_adds = [3]u64{ 5, 11, 13 };

    const acct_before = executable_memory.accountingSnapshot();
    {
        // Tight cap (2 for 3 modules) forces continuous concurrent hits,
        // misses, deduplication races, and LRU evictions while threads execute
        // live shared RX code under TSan.
        var cache = WasmAotCache.init(alloc, .{ .max_modules = 2, .max_code_bytes = 4 * 1024 * 1024 });
        defer cache.deinit();

        const WorkerCtx = struct {
            cache: *WasmAotCache,
            mods: *const [3]*types.Module,
            aots: *const [3][]u8,
            host_feats: u64,
            tid: usize,
            failed: std.atomic.Value(bool) = .init(false),

            fn run(ctx: *@This()) void {
                const t_alloc = std.heap.page_allocator;
                var diag = types.Diagnostic{};
                for (0..12) |iter| {
                    const idx = (ctx.tid + iter) % 3;
                    const inst = exec.instantiate(t_alloc, ctx.mods[idx], .{}, &diag) catch {
                        ctx.failed.store(true, .release);
                        return;
                    };
                    defer exec.destroyInstance(t_alloc, inst);

                    _ = ctx.cache.loadIntoInstance(inst, ctx.aots[idx], ctx.host_feats, .{}) catch {
                        ctx.failed.store(true, .release);
                        return;
                    };
                    var out = [_]u64{0};
                    const x: u64 = @intCast(ctx.tid * 10 + iter + 1);
                    exec.invoke(inst, 3, &.{x}, &out, &diag) catch {
                        ctx.failed.store(true, .release);
                        return;
                    };
                    const want = x * expected_muls[idx] + expected_adds[idx];
                    if (out[0] != want) {
                        ctx.failed.store(true, .release);
                        return;
                    }
                }
            }
        };

        var ctxs: [4]WorkerCtx = undefined;
        var threads: [4]std.Thread = undefined;
        for (0..4) |t| {
            ctxs[t] = .{
                .cache = &cache,
                .mods = &mods,
                .aots = &aots,
                .host_feats = host_feats,
                .tid = t,
            };
            threads[t] = try std.Thread.spawn(.{}, WorkerCtx.run, .{&ctxs[t]});
        }
        for (&threads) |t| t.join();
        for (&ctxs) |*c_item| try std.testing.expect(!c_item.failed.load(.acquire));

        try std.testing.expectEqual(@as(u64, 4 * 12), cache.stats().installations);
        try std.testing.expect(cache.stats().current_modules <= 2);
    }

    const acct_after = executable_memory.accountingSnapshot();
    try std.testing.expectEqual(acct_before.live_mappings, acct_after.live_mappings);
    try std.testing.expectEqual(acct_before.live_mapping_bytes, acct_after.live_mapping_bytes);
}
