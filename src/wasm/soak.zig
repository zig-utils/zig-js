//! Deterministic WebAssembly adversarial complexity growth-series (#493) and
//! multi-phase long-running memory/code/symbol plateau soak witnesses (#492 / #480 / #1170).

const std = @import("std");
const builtin = @import("builtin");
const types = @import("types.zig");
const decode = @import("decode.zig");
const validate = @import("validate.zig");
const exec = @import("exec.zig");
const baseline = @import("baseline.zig");
const baseline_x86_64 = @import("baseline_x86_64.zig");
const optimize_x86_64 = @import("optimize_x86_64.zig");
const aot = @import("aot.zig");
const backend_contract = @import("../jit/backend_contract.zig");
const executable_memory = @import("../jit/executable_memory.zig");
const gdb_jit = @import("../jit/gdb_jit.zig");

fn appendUleb(buf: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator, value: usize) !void {
    var v = value;
    while (true) {
        var byte: u8 = @intCast(v & 0x7f);
        v >>= 7;
        if (v != 0) byte |= 0x80;
        try buf.append(alloc, byte);
        if (v == 0) break;
    }
}

fn wrapSingleFuncModule(alloc: std.mem.Allocator, body: []const u8) ![]u8 {
    var sec_code: std.ArrayListUnmanaged(u8) = .empty;
    defer sec_code.deinit(alloc);
    try sec_code.append(alloc, 1); // 1 function body
    try appendUleb(&sec_code, alloc, body.len);
    try sec_code.appendSlice(alloc, body);

    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, &.{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x06, 0x01, 0x60, 0x01, 0x7f, 0x01, 0x7f, // (i32) -> i32
        0x03, 0x02, 0x01, 0x00,
        0x0a,
    });
    try appendUleb(&out, alloc, sec_code.items.len);
    try out.appendSlice(alloc, sec_code.items);
    return try out.toOwnedSlice(alloc);
}

/// Build an arithmetic chain of `n` `i32.const 1; i32.add` steps (2*n ops).
fn buildLinearChainModule(alloc: std.mem.Allocator, n: usize) ![]u8 {
    var body: std.ArrayListUnmanaged(u8) = .empty;
    defer body.deinit(alloc);
    try body.appendSlice(alloc, &.{ 0x00, 0x20, 0x00 }); // 0 locals; local.get 0
    for (0..n) |_| {
        try body.appendSlice(alloc, &.{ 0x41, 0x01, 0x6a }); // i32.const 1; i32.add
    }
    try body.append(alloc, 0x0b);
    return try wrapSingleFuncModule(alloc, body.items);
}

/// Build `depth` nested structured `block (result i32)` frames.
fn buildNestedBlocksModule(alloc: std.mem.Allocator, depth: usize) ![]u8 {
    var body: std.ArrayListUnmanaged(u8) = .empty;
    defer body.deinit(alloc);
    try body.append(alloc, 0x00); // 0 locals
    for (0..depth) |_| {
        try body.appendSlice(alloc, &.{ 0x02, 0x7f }); // block (result i32)
    }
    try body.appendSlice(alloc, &.{ 0x20, 0x00, 0x41, 0x07, 0x6a }); // local.get 0 + 7
    for (0..depth) |_| {
        try body.append(alloc, 0x0b);
    }
    try body.append(alloc, 0x0b);
    return try wrapSingleFuncModule(alloc, body.items);
}

/// Build a `br_table` function with `targets` entries mapping to 4 distinct blocks.
fn buildBrTableModule(alloc: std.mem.Allocator, targets: usize) ![]u8 {
    var body: std.ArrayListUnmanaged(u8) = .empty;
    defer body.deinit(alloc);
    try body.appendSlice(alloc, &.{
        0x00,
        0x02, 0x40,
        0x02, 0x40,
        0x02, 0x40,
        0x02, 0x40,
        0x20, 0x00,
        0x0e,
    });
    try appendUleb(&body, alloc, targets);
    for (0..targets) |i| try body.append(alloc, @intCast(i % 4));
    try body.appendSlice(alloc, &.{
        0x03, // default -> outer block
        0x0b, 0x41, 0x01, 0x0f,
        0x0b, 0x41, 0x02, 0x0f,
        0x0b, 0x41, 0x03, 0x0f,
        0x0b, 0x41, 0x04, 0x0b,
    });
    return try wrapSingleFuncModule(alloc, body.items);
}

test "wasm adversarial complexity: linear scaling across chain length, nested blocks, and 4096-entry br_table (#493 / #1170)" {
    if (!baseline.supported) return;
    const alloc = std.testing.allocator;
    var diag = types.Diagnostic{};

    // 1. Instruction-chain linear codegen scaling: N = 256 -> 1024 -> 4096 (16x input => <= 20x code bytes).
    const chain_ns = [_]usize{ 256, 1024, 4096 };
    var chain_code_bytes: [3]usize = undefined;
    for (chain_ns, 0..) |n, idx| {
        const wasm_bytes = try buildLinearChainModule(alloc, n);
        defer alloc.free(wasm_bytes);
        const mod = try decode.decode(alloc, wasm_bytes, &diag);
        defer decode.destroyModule(alloc, mod);
        try validate.validate(mod, &diag);

        const inst = try exec.instantiate(alloc, mod, .{}, &diag);
        defer exec.destroyInstance(alloc, inst);
        var out = [_]u64{0};
        try exec.invoke(inst, 0, &.{10}, &out, &diag);
        try std.testing.expectEqual(@as(u64, 10 + n), out[0]);
        const st = inst.nativeBaselineStats();
        try std.testing.expectEqual(@as(usize, 1), st.compiled_functions);
        chain_code_bytes[idx] = st.code_bytes;
    }
    try std.testing.expect(chain_code_bytes[2] <= chain_code_bytes[0] * 20);

    // 2. Deep structured block nesting: D = 32 -> 128 -> 512 (no stack overflow, linear code size).
    const depths = [_]usize{ 32, 128, 512 };
    var depth_code_bytes: [3]usize = undefined;
    for (depths, 0..) |d, idx| {
        const wasm_bytes = try buildNestedBlocksModule(alloc, d);
        defer alloc.free(wasm_bytes);
        const mod = try decode.decode(alloc, wasm_bytes, &diag);
        defer decode.destroyModule(alloc, mod);
        try validate.validate(mod, &diag);

        const inst = try exec.instantiate(alloc, mod, .{}, &diag);
        defer exec.destroyInstance(alloc, inst);
        var out = [_]u64{0};
        try exec.invoke(inst, 0, &.{35}, &out, &diag);
        try std.testing.expectEqual(@as(u64, 42), out[0]);
        depth_code_bytes[idx] = inst.nativeBaselineStats().code_bytes;
    }
    try std.testing.expect(depth_code_bytes[2] <= depth_code_bytes[0] * 20);

    // 3. Large br_table scaling: T = 64 -> 512 -> 4096 (O(1) PC-relative jump table => ~4 B/entry!).
    if (builtin.cpu.arch == .aarch64) {
        const table_sizes = [_]usize{ 64, 512, 4096 };
        var table_code_bytes: [3]usize = undefined;
        for (table_sizes, 0..) |t, idx| {
            const wasm_bytes = try buildBrTableModule(alloc, t);
            defer alloc.free(wasm_bytes);
            const mod = try decode.decode(alloc, wasm_bytes, &diag);
            defer decode.destroyModule(alloc, mod);
            try validate.validate(mod, &diag);

            const inst = try exec.instantiate(alloc, mod, .{}, &diag);
            defer exec.destroyInstance(alloc, inst);
            var out = [_]u64{0};
            try exec.invoke(inst, 0, &.{t - 1}, &out, &diag);
            try std.testing.expectEqual(@as(u64, ((t - 1) % 4) + 1), out[0]);
            try exec.invoke(inst, 0, &.{t + 100}, &out, &diag);
            try std.testing.expectEqual(@as(u64, 4), out[0]);
            const st = inst.nativeBaselineStats();
            try std.testing.expectEqual(@as(usize, 1), st.optimized_functions);
            table_code_bytes[idx] = st.code_bytes;
        }
        // 4096 entries * 4 bytes/entry = 16,384 B + small O(1) prologue/stubs (< 20 KiB total!).
        try std.testing.expect(table_code_bytes[2] < 20 * 1024);

        // Also verify AArch64 baseline tier (enable_native_optimize = false) uses O(1) jump table (#1193).
        const base_wasm = try buildBrTableModule(alloc, 4096);
        defer alloc.free(base_wasm);
        const base_mod = try decode.decode(alloc, base_wasm, &diag);
        defer decode.destroyModule(alloc, base_mod);
        try validate.validate(base_mod, &diag);

        const base_inst = try exec.instantiate(alloc, base_mod, .{}, &diag);
        defer exec.destroyInstance(alloc, base_inst);
        base_inst.enable_native_baseline = true;
        base_inst.enable_native_optimize = false;
        var base_out = [_]u64{0};
        try exec.invoke(base_inst, 0, &.{4095}, &base_out, &diag);
        try std.testing.expectEqual(@as(u64, (4095 % 4) + 1), base_out[0]);
        try exec.invoke(base_inst, 0, &.{5000}, &base_out, &diag);
        try std.testing.expectEqual(@as(u64, 4), base_out[0]);
        const bst = base_inst.nativeBaselineStats();
        try std.testing.expectEqual(@as(usize, 0), bst.optimized_functions);
        try std.testing.expect(bst.code_bytes < 20 * 1024);
    }

    // 4. Cross-ABI x86-64 O(1) br_table jump-table scaling (4096 targets < 20 KiB on all 3 ABIs, #1192).
    {
        const wasm_bytes = try buildBrTableModule(alloc, 4096);
        defer alloc.free(wasm_bytes);
        const mod = try decode.decode(alloc, wasm_bytes, &diag);
        defer decode.destroyModule(alloc, mod);
        try validate.validate(mod, &diag);

        inline for (.{
            backend_contract.TargetAbi.linux_x86_64,
            backend_contract.TargetAbi.darwin_x86_64,
            backend_contract.TargetAbi.windows_x86_64,
        }) |abi| {
            var bcc = try baseline_x86_64.compileCode(alloc, mod, false, 0, false, abi, .{});
            defer bcc.deinit();
            try bcc.envelope().verify();
            try std.testing.expect(bcc.code.len < 20 * 1024);

            var occ = try optimize_x86_64.compileCode(alloc, mod, false, 0, false, abi, .{ .x86_cet_ibt = true });
            defer occ.deinit();
            try occ.envelope().verify();
            try std.testing.expect(occ.code.len < 20 * 1024);
        }
    }
}

test "wasm soak: 64-cycle multi-phase tier/AOT/budget/observability plateau and exact teardown (#492 / #480 / #1170)" {
    if (!baseline.supported) return;
    const host_abi = backend_contract.TargetAbi.host() orelse return;
    const alloc = std.testing.allocator;
    var diag = types.Diagnostic{};

    const wasm_a = try buildLinearChainModule(alloc, 32);
    defer alloc.free(wasm_a);
    const wasm_b = try buildBrTableModule(alloc, 32);
    defer alloc.free(wasm_b);

    const mod_a = try decode.decode(alloc, wasm_a, &diag);
    defer decode.destroyModule(alloc, mod_a);
    try validate.validate(mod_a, &diag);
    const mod_b = try decode.decode(alloc, wasm_b, &diag);
    defer decode.destroyModule(alloc, mod_b);
    try validate.validate(mod_b, &diag);

    const aot_a = try aot.compileModule(alloc, mod_a, .{ .target_abi = host_abi });
    defer alloc.free(aot_a);

    const acct_start = executable_memory.accountingSnapshot();
    const gdb_start = gdb_jit.stats();

    var early_window_peak_code: usize = 0;
    var late_window_peak_code: usize = 0;
    var early_window_peak_gdb: usize = 0;
    var late_window_peak_gdb: usize = 0;

    // 64 deterministic rotation cycles across 4 distinct execution phases.
    const total_cycles: usize = 64;
    for (0..total_cycles) |cycle| {
        const phase = cycle % 4;
        switch (phase) {
            0 => {
                // Phase 0: Optimizing tier + real gdb_jit symbol/unwind publication.
                const inst = try exec.instantiate(alloc, mod_a, .{}, &diag);
                defer exec.destroyInstance(alloc, inst);
                inst.setNativeObservabilityPublisher(gdb_jit.publisher());
                var out = [_]u64{0};
                try exec.invoke(inst, 0, &.{cycle}, &out, &diag);
                try std.testing.expectEqual(@as(u64, cycle + 32), out[0]);

                const live_code = executable_memory.accountingSnapshot().live_code_bytes - acct_start.live_code_bytes;
                const live_gdb = gdb_jit.stats().live_registrations - gdb_start.live_registrations;
                if (cycle < 16) {
                    early_window_peak_code = @max(early_window_peak_code, live_code);
                    early_window_peak_gdb = @max(early_window_peak_gdb, live_gdb);
                } else if (cycle >= 48) {
                    late_window_peak_code = @max(late_window_peak_code, live_code);
                    late_window_peak_gdb = @max(late_window_peak_gdb, live_gdb);
                }
            },
            1 => {
                // Phase 1: Baseline tier (optimizer off) on br_table module.
                const inst = try exec.instantiate(alloc, mod_b, .{}, &diag);
                defer exec.destroyInstance(alloc, inst);
                inst.enable_native_optimize = false;
                var out = [_]u64{0};
                try exec.invoke(inst, 0, &.{cycle % 32}, &out, &diag);
                try std.testing.expectEqual(@as(u64, ((cycle % 32) % 4) + 1), out[0]);
            },
            2 => {
                // Phase 2: Zero-compile AOT load from verified ZJSB container.
                const inst = try exec.instantiate(alloc, mod_a, .{}, &diag);
                defer exec.destroyInstance(alloc, inst);
                const rep = try aot.loadIntoInstance(alloc, inst, aot_a, 0, .{});
                try std.testing.expectEqual(@as(usize, 1), rep.loaded_functions);
                var out = [_]u64{0};
                try exec.invoke(inst, 0, &.{100 + cycle}, &out, &diag);
                try std.testing.expectEqual(@as(u64, 132 + cycle), out[0]);
            },
            3 => {
                // Phase 3: Budget-pressure / restricted-JIT fallback to portable interpreter.
                defer executable_memory.setRuntimePolicy(.allow_native);
                executable_memory.setRuntimePolicy(.restricted_no_jit);
                const inst = try exec.instantiate(alloc, mod_a, .{}, &diag);
                defer exec.destroyInstance(alloc, inst);
                var out = [_]u64{0};
                try exec.invoke(inst, 0, &.{cycle}, &out, &diag);
                try std.testing.expectEqual(@as(u64, cycle + 32), out[0]);
                try std.testing.expectEqual(@as(usize, 0), inst.nativeBaselineStats().compiled_functions);
            },
            else => unreachable,
        }
    }

    // Strict plateau invariant: late window (cycles 48..63) has ZERO monotonic growth over early window (0..15).
    try std.testing.expect(early_window_peak_code > 0);
    try std.testing.expectEqual(early_window_peak_code, late_window_peak_code);
    try std.testing.expectEqual(early_window_peak_gdb, late_window_peak_gdb);

    // Exact teardown invariant: zero leaked executable mappings, code bytes, or GDB JIT registrations!
    const acct_end = executable_memory.accountingSnapshot();
    const gdb_end = gdb_jit.stats();
    try std.testing.expectEqual(acct_start.live_mappings, acct_end.live_mappings);
    try std.testing.expectEqual(acct_start.live_mapping_bytes, acct_end.live_mapping_bytes);
    try std.testing.expectEqual(acct_start.live_code_bytes, acct_end.live_code_bytes);
    try std.testing.expectEqual(gdb_start.live_registrations, gdb_end.live_registrations);
    try std.testing.expectEqual(gdb_start.live_symfile_bytes, gdb_end.live_symfile_bytes);
    try std.testing.expectEqual(gdb_start.live_unwind_bytes, gdb_end.live_unwind_bytes);
}
