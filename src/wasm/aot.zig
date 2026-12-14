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
/// ARMv8.2-A DotProd `SDOT`) and fail closed on hosts lacking them (#499 / #1204).
pub const CpuFeature = struct {
    pub const aarch64_lse: u64 = 1 << 0;
    pub const aarch64_dotprod: u64 = 1 << 1;
};

/// Returns the `CpuFeature` bitmask supported by the current host CPU.
pub fn hostCpuFeatures() u64 {
    var mask: u64 = 0;
    if (optimize.host_has_lse) mask |= CpuFeature.aarch64_lse;
    if (optimize.host_has_dotprod) mask |= CpuFeature.aarch64_dotprod;
    return mask;
}

const fields_per_func: usize = 11;

pub const CompileOptions = struct {
    target_abi: backend_contract.TargetAbi,
    cpu_features: u64 = 0,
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

/// Deterministic, address-independent 16-byte canonical fingerprint of a
/// validated WebAssembly module's types, imports, globals, memories, and code.
pub fn moduleFingerprint(mod: *const types.Module) [16]u8 {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update("zig-js:wasm-mod:v1");
    hashU64(&h, featureFlags(mod.features));
    hashU32(&h, mod.imported_funcs);
    hashU32(&h, mod.imported_tables);
    hashU32(&h, mod.imported_mems);
    hashU32(&h, mod.imported_globals);
    hashU32(&h, @intCast(mod.funcs.len));
    hashU32(&h, @intCast(mod.mems.len));
    hashU32(&h, @intCast(mod.globals.len));
    hashU32(&h, @intCast(mod.exports.len));

    for (mod.funcs) |type_idx| {
        hashU32(&h, type_idx);
        if (mod.funcTypeAt(type_idx)) |ft| {
            hashU32(&h, @intCast(ft.params.len));
            for (ft.params) |p| hashU64(&h, @intFromEnum(p));
            hashU32(&h, @intCast(ft.results.len));
            for (ft.results) |r| hashU64(&h, @intFromEnum(r));
        }
    }
    for (mod.mems) |m| {
        hashU64(&h, m.limits.min);
        hashU64(&h, m.limits.max orelse std.math.maxInt(u64));
        h.update(&.{ @intFromBool(m.shared), @intFromBool(m.address == .i64) });
    }
    for (mod.globals) |g| {
        hashU64(&h, @intFromEnum(g.type.val));
        h.update(&.{@intFromBool(g.type.mutable)});
    }
    for (mod.code) |body| {
        hashU32(&h, @intCast(body.locals.len));
        for (body.locals) |vt| hashU64(&h, @intFromEnum(vt));
        hashU32(&h, @intCast(body.instrs.len));
        for (body.instrs) |instr| {
            hashU32(&h, @intFromEnum(instr.op));
            switch (instr.imm) {
                .none => {},
                .idx => |v| hashU32(&h, v),
                .type => |vt| hashU64(&h, @intFromEnum(vt)),
                .i32 => |v| hashU32(&h, @bitCast(v)),
                .i64 => |v| hashU64(&h, @bitCast(v)),
                .f32 => |v| hashU32(&h, v),
                .f64 => |v| hashU64(&h, v),
                .memarg => |m| {
                    hashU64(&h, m.offset);
                    hashU32(&h, m.align_);
                    hashU32(&h, m.memory_index);
                },
                .call_indirect => |ci| {
                    hashU32(&h, ci.type_index);
                    hashU32(&h, ci.table_index);
                },
                .br_table => |bt| {
                    hashU32(&h, @intCast(bt.targets.len));
                    for (bt.targets) |t| hashU32(&h, t);
                    hashU32(&h, bt.default);
                },
                .simd => |op| hashU32(&h, @intFromEnum(op)),
                .simd_v128 => |sv| {
                    hashU32(&h, @intFromEnum(sv.op));
                    hashU64(&h, @truncate(sv.bits));
                    hashU64(&h, @truncate(sv.bits >> 64));
                },
                .simd_shuffle => |ss| {
                    hashU32(&h, @intFromEnum(ss.op));
                    h.update(&ss.lanes);
                },
                .simd_lane => |sl| {
                    hashU32(&h, @intFromEnum(sl.op));
                    h.update(&.{sl.lane});
                },
                .simd_memarg => |sm| {
                    hashU32(&h, @intFromEnum(sm.op));
                    hashU64(&h, sm.memarg.offset);
                    hashU32(&h, sm.memarg.align_);
                    hashU32(&h, sm.memarg.memory_index);
                },
                .simd_memarg_lane => |sml| {
                    hashU32(&h, @intFromEnum(sml.op));
                    hashU64(&h, sml.memarg.offset);
                    hashU32(&h, sml.memarg.align_);
                    hashU32(&h, sml.memarg.memory_index);
                    h.update(&.{sml.lane});
                },
                .atomic => |op| hashU32(&h, @intFromEnum(op)),
                .atomic_memarg => |am| {
                    hashU32(&h, @intFromEnum(am.op));
                    hashU64(&h, am.memarg.offset);
                    hashU32(&h, am.memarg.align_);
                    hashU32(&h, am.memarg.memory_index);
                },
                else => hashU32(&h, @intFromEnum(std.meta.activeTag(instr.imm))),
            }
        }
    }
    var full: [32]u8 = undefined;
    h.final(&full);
    return full[0..16].*;
}

fn moduleMem0Usable(mod: *const types.Module) bool {
    if (mod.imported_mems > 0) return false;
    if (mod.mems.len == 0) return false;
    const m0 = mod.mems[0];
    return m0.address == .i32 and !m0.shared;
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
            if (opts.enable_optimize) {
                const x64_opt: ?optimize_x86_64.CompiledCode = optimize_x86_64.compileCode(
                    allocator,
                    mod,
                    mem0_usable,
                    def_idx,
                    has_calls,
                    opts.target_abi,
                    .{},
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
                    .{},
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

            // Fail-closed contract verification on every function before packaging.
            const env = backend_contract.ArtifactEnvelope{
                .abi = opts.target_abi,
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
        .feature_flags = featureFlags(mod.features),
        .target_abi = opts.target_abi,
        .cpu_features = opts.cpu_features,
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

/// Fail-closed AOT loader: verifies container integrity, compatibility key,
/// module fingerprint, host ABI, CPU features, and every function's
/// `ArtifactEnvelope` BEFORE mapping any W^X executable memory, then installs
/// every function into `inst` for zero-compile native execution.
pub fn loadIntoInstance(
    allocator: std.mem.Allocator,
    inst: *exec.Instance,
    bytes: []const u8,
    host_cpu_features: u64,
    limits: artifact_format.ResourceLimits,
) AotError!LoadReport {
    const host_abi = backend_contract.TargetAbi.host() orelse return error.TargetMismatch;
    if (!baseline.supported) return error.UnsupportedTarget;
    if (executable_memory.runtimePolicy() == .restricted_no_jit) return error.PolicyRestricted;

    const expected = artifact_format.CompatibilityKey{
        .engine_semantics_version = semantics_version,
        .feature_flags = featureFlags(inst.module.features),
        .target_abi = host_abi,
        .cpu_features = host_cpu_features,
        .deps_fingerprint = moduleFingerprint(inst.module),
    };
    var decoded = try artifact_format.decodeVerified(allocator, bytes, expected, limits);
    defer decoded.deinit();
    if (decoded.kind != .wasm_aot) return error.InvalidArtifactKind;
    if ((decoded.constants.len % fields_per_func) != 0) return error.MalformedAotMetadata;

    const fn_count = decoded.constants.len / fields_per_func;
    const ParsedFn = struct {
        def_idx: u32,
        code_off: u32,
        code_len: u32,
        cc: baseline.CompiledCode,
    };
    var parsed = try allocator.alloc(ParsedFn, fn_count);
    defer allocator.free(parsed);

    // Phase 1: validate ALL descriptors, code slices, and backend contracts
    // BEFORE touching executable memory or mutating Instance state!
    var prev_def: ?u32 = null;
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

        if (def_idx >= inst.module.funcs.len) return error.MalformedAotMetadata;
        if (prev_def) |p| if (def_idx <= p) return error.MalformedAotMetadata;
        prev_def = def_idx;

        const end_off = std.math.add(usize, code_off, code_len) catch return error.MalformedAotMetadata;
        if (end_off > decoded.code.len or code_len == 0) return error.MalformedAotMetadata;
        const fn_code = decoded.code[code_off..end_off];

        const unwind: observability.UnwindPlan = switch (unwind_kind) {
            1 => .{ .aarch64_frame_pointer = .{
                .epilogue_offset = epilogue_off,
                .saved_gpr_count = @truncate(saved_packed & 0xff),
                .saved_float_count = @truncate((saved_packed >> 8) & 0xff),
            } },
            2 => .{ .x86_64_frame_pointer = .{
                .epilogue_offset = epilogue_off,
                .saved_gpr_count = @truncate(saved_packed & 0xff),
            } },
            else => return error.MalformedAotMetadata,
        };
        const used_opt = (flags_bits & 8) != 0;
        const env = backend_contract.ArtifactEnvelope{
            .abi = host_abi,
            .kind = if (used_opt) .wasm_optimizer else .wasm_baseline,
            .code = fn_code,
            .unwind = unwind,
        };
        env.verify() catch return error.MalformedAotMetadata;

        total_code_bytes = std.math.add(usize, total_code_bytes, code_len) catch return error.CodeBudgetExceeded;
        if (total_code_bytes > inst.native_code_budget_bytes) return error.CodeBudgetExceeded;

        parsed[idx] = .{
            .def_idx = def_idx,
            .code_off = code_off,
            .code_len = code_len,
            .cc = .{
                .allocator = allocator,
                .code = fn_code,
                .param_count = param_count,
                .result_count = result_count,
                .total_locals = total_locals,
                .frame_slots = frame_slots,
                .has_calls = (flags_bits & 1) != 0,
                .has_loops = (flags_bits & 2) != 0,
                .has_v128 = (flags_bits & 4) != 0,
                .used_optimizer = used_opt,
                .unwind = unwind,
            },
        };
    }

    // Phase 2: install every verified function into Instance's baseline.Store.
    const store = (try inst.ensureNativeBaselineStore()) orelse return error.UnsupportedTarget;
    var loaded: usize = 0;
    var optimized: usize = 0;
    var installed_bytes: usize = 0;
    for (parsed) |*p| {
        try store.installPrecompiled(inst.module, p.def_idx, &p.cc);
        loaded += 1;
        if (p.cc.used_optimizer) optimized += 1;
        installed_bytes += p.code_len;
    }

    return .{
        .loaded_functions = loaded,
        .optimized_functions = optimized,
        .code_bytes = installed_bytes,
        .sha256 = decoded.sha256,
    };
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
