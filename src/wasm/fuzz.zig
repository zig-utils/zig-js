//! Owned seeded 3-tier WebAssembly semantic differential fuzzer (#491 / #1162).
//!
//! Deterministically generates valid WebAssembly binary modules covering:
//! - Scalar (`i32`/`i64`/`f32`/`f64`) arithmetic, conversions, register-spill
//!   stress (>6 GPR locals, >8 FPR locals, deep expression trees), local alias
//!   write-barriers, structured control (`block`, `if`/`else`, bounded `loop`,
//!   `br_if`, `br_table`, `select`), globals, linear memory 0, direct `call`,
//!   and `return_call`.
//! - Fixed-width SIMD128 & relaxed SIMD (`v128` locals >8, loads/stores, FMA,
//!   dot, swizzle, shuffle, bitselect, shifts, narrow/extend, bitmasks, loops).
//! - Shared linear memory 0 + atomic loads, stores, RMW (`add`/`sub`/`and`/
//!   `or`/`xor`/`xchg`), `cmpxchg`, `fence`, `memory.size`, and exact
//!   OOB-vs-unaligned trap precedence.
//!
//! Every generated module is executed in lockstep across all three tiers:
//! 1. Portable interpreter (`enable_native_baseline = false`)
//! 2. Native baseline only (`enable_native_baseline = true, enable_native_optimize = false`)
//! 3. Native optimizing tier (`enable_native_baseline = true, enable_native_optimize = true`)
//! comparing return values, traps & diagnostic messages, final linear memory
//! bytes, and final global values bit-for-bit.

const std = @import("std");
const types = @import("types.zig");
const decode = @import("decode.zig");
const validate = @import("validate.zig");
const exec = @import("exec.zig");
const baseline = @import("baseline.zig");
const baseline_x86_64 = @import("baseline_x86_64.zig");
const optimize_x86_64 = @import("optimize_x86_64.zig");
const aot = @import("aot.zig");
const backend_contract = @import("../jit/backend_contract.zig");

const WasmBuf = struct {
    out: std.ArrayListUnmanaged(u8) = .empty,
    alloc: std.mem.Allocator,

    fn init(alloc: std.mem.Allocator) WasmBuf {
        return .{ .alloc = alloc };
    }
    fn deinit(self: *WasmBuf) void {
        self.out.deinit(self.alloc);
    }
    fn byte(self: *WasmBuf, b: u8) !void {
        try self.out.append(self.alloc, b);
    }
    fn slice(self: *WasmBuf, s: []const u8) !void {
        try self.out.appendSlice(self.alloc, s);
    }
    fn uleb(self: *WasmBuf, v_in: u32) !void {
        var v = v_in;
        while (true) {
            var b: u8 = @intCast(v & 0x7f);
            v >>= 7;
            if (v != 0) b |= 0x80;
            try self.byte(b);
            if (v == 0) break;
        }
    }
    fn sleb32(self: *WasmBuf, v_in: i32) !void {
        var v = v_in;
        while (true) {
            var b: u8 = @intCast(v & 0x7f);
            v >>= 7;
            const done = (v == 0 and (b & 0x40) == 0) or (v == -1 and (b & 0x40) != 0);
            if (!done) b |= 0x80;
            try self.byte(b);
            if (done) break;
        }
    }
    fn sleb64(self: *WasmBuf, v_in: i64) !void {
        var v = v_in;
        while (true) {
            var b: u8 = @intCast(v & 0x7f);
            v >>= 7;
            const done = (v == 0 and (b & 0x40) == 0) or (v == -1 and (b & 0x40) != 0);
            if (!done) b |= 0x80;
            try self.byte(b);
            if (done) break;
        }
    }
    fn simdOp(self: *WasmBuf, subop: u32) !void {
        try self.byte(0xfd);
        try self.uleb(subop);
    }
    fn atomicOp(self: *WasmBuf, subop: u32) !void {
        try self.byte(0xfe);
        try self.uleb(subop);
    }
    fn section(self: *WasmBuf, id: u8, payload: []const u8) !void {
        try self.byte(id);
        try self.uleb(@intCast(payload.len));
        try self.slice(payload);
    }
    fn emitBody(self: *WasmBuf, body: []const u8) !void {
        try self.uleb(@intCast(body.len));
        try self.slice(body);
    }
};

fn emitI32Expr(b: *WasmBuf, rng: std.Random, depth: u8, num_i32_locals: u32, num_i64_locals: u32, num_f64_locals: u32) !void {
    if (depth == 0) {
        switch (rng.uintLessThan(u8, 4)) {
            0 => {
                try b.byte(0x20); // local.get
                try b.uleb(rng.uintLessThan(u32, num_i32_locals));
            },
            1 => {
                try b.byte(0x41); // i32.const
                const choices = [_]i32{ 0, 1, -1, 2, 4, 8, 16, 42, -17, 1024, 0x7fff_ffff, -2147483648 };
                try b.sleb32(choices[rng.uintLessThan(usize, choices.len)]);
            },
            2 => {
                try b.slice(&.{ 0x23, 0 }); // global.get 0 (i32)
            },
            else => {
                // Bounded linear memory 0 load (mostly in-bounds with non-zero memarg.offset, occasionally OOB!)
                const is_oob = rng.uintLessThan(u8, 25) == 0;
                const off: u32 = if (is_oob) 0 else rng.uintLessThan(u32, 5) * 4;
                const addr: i32 = if (is_oob) 65534 else @intCast(rng.uintLessThan(u32, 220));
                if (!is_oob and rng.boolean()) {
                    // Dynamic base local masked into [0..192] + non-zero memarg.offset
                    try b.byte(0x20);
                    try b.uleb(rng.uintLessThan(u32, num_i32_locals));
                    try b.slice(&.{ 0x41, 0x7c, 0x71 }); // & 124
                } else {
                    try b.byte(0x41);
                    try b.sleb32(addr);
                }
                const load_ops = [_]u8{ 0x28, 0x2c, 0x2d, 0x2e, 0x2f };
                try b.byte(load_ops[rng.uintLessThan(usize, load_ops.len)]);
                try b.byte(0);
                try b.uleb(off);
            },
        }
        return;
    }

    switch (rng.uintLessThan(u8, 14)) {
        0...3 => {
            // Binary i32 ALU (including occasional div/rem for real trap coverage)
            try emitI32Expr(b, rng, depth - 1, num_i32_locals, num_i64_locals, num_f64_locals);
            try emitI32Expr(b, rng, depth - 1, num_i32_locals, num_i64_locals, num_f64_locals);
            const ops = [_]u8{
                0x6a, 0x6b, 0x6c, // add, sub, mul
                0x71, 0x72, 0x73, // and, or, xor
                0x74, 0x75, 0x76, 0x77, 0x78, // shl, shr_s, shr_u, rotl, rotr
                0x6d, 0x6e, 0x6f, 0x70, // div_s, div_u, rem_s, rem_u
            };
            try b.byte(ops[rng.uintLessThan(usize, ops.len)]);
        },
        12 => {
            // Constant non-power-of-2 i32 div/rem (exercises Granlund-Montgomery constant division!)
            try emitI32Expr(b, rng, depth - 1, num_i32_locals, num_i64_locals, num_f64_locals);
            const cdivs = [_]i32{ 3, 5, 7, -7, 10, -10, 13, 100, -100 };
            try b.byte(0x41);
            try b.sleb32(cdivs[rng.uintLessThan(usize, cdivs.len)]);
            const dops = [_]u8{ 0x6d, 0x6e, 0x6f, 0x70 };
            try b.byte(dops[rng.uintLessThan(usize, dops.len)]);
        },
        13 => {
            // Fused compare + select (and typed_select)
            try emitI32Expr(b, rng, depth - 1, num_i32_locals, num_i64_locals, num_f64_locals);
            try emitI32Expr(b, rng, depth - 1, num_i32_locals, num_i64_locals, num_f64_locals);
            try emitI32Expr(b, rng, depth - 1, num_i32_locals, num_i64_locals, num_f64_locals);
            try emitI32Expr(b, rng, depth - 1, num_i32_locals, num_i64_locals, num_f64_locals);
            const cmps = [_]u8{ 0x46, 0x47, 0x48, 0x49, 0x4a, 0x4b, 0x4c, 0x4d, 0x4e, 0x4f };
            try b.byte(cmps[rng.uintLessThan(usize, cmps.len)]);
            try b.byte(0x1b); // select
        },
        4 => {
            // i32 comparison
            try emitI32Expr(b, rng, depth - 1, num_i32_locals, num_i64_locals, num_f64_locals);
            try emitI32Expr(b, rng, depth - 1, num_i32_locals, num_i64_locals, num_f64_locals);
            const cmps = [_]u8{ 0x46, 0x47, 0x48, 0x49, 0x4a, 0x4b, 0x4c, 0x4d, 0x4e, 0x4f };
            try b.byte(cmps[rng.uintLessThan(usize, cmps.len)]);
        },
        5 => {
            // Unary i32 bitops + sign extensions
            try emitI32Expr(b, rng, depth - 1, num_i32_locals, num_i64_locals, num_f64_locals);
            const uops = [_]u8{ 0x45, 0x67, 0x68, 0x69, 0xc0, 0xc1 };
            try b.byte(uops[rng.uintLessThan(usize, uops.len)]);
        },
        6 => {
            // Alias write-barrier stress: push local.get k, mutate local k, combine!
            const lidx = rng.uintLessThan(u32, num_i32_locals);
            try b.byte(0x20);
            try b.uleb(lidx);
            try emitI32Expr(b, rng, depth - 1, num_i32_locals, num_i64_locals, num_f64_locals);
            try b.byte(0x22); // local.tee
            try b.uleb(lidx);
            try b.byte(0x6b); // sub (order-sensitive!)
        },
        7 => {
            // select(a, b, cond)
            try emitI32Expr(b, rng, depth - 1, num_i32_locals, num_i64_locals, num_f64_locals);
            try emitI32Expr(b, rng, depth - 1, num_i32_locals, num_i64_locals, num_f64_locals);
            try emitI32Expr(b, rng, depth - 1, num_i32_locals, num_i64_locals, num_f64_locals);
            try b.byte(0x1b);
        },
        8 => {
            // Fused compare + if (i32) else end
            try emitI32Expr(b, rng, depth - 1, num_i32_locals, num_i64_locals, num_f64_locals);
            try emitI32Expr(b, rng, depth - 1, num_i32_locals, num_i64_locals, num_f64_locals);
            const cmps = [_]u8{ 0x46, 0x47, 0x48, 0x49, 0x4a, 0x4e };
            try b.byte(cmps[rng.uintLessThan(usize, cmps.len)]);
            try b.slice(&.{ 0x04, 0x7f });
            try emitI32Expr(b, rng, depth - 1, num_i32_locals, num_i64_locals, num_f64_locals);
            try b.byte(0x05);
            try emitI32Expr(b, rng, depth - 1, num_i32_locals, num_i64_locals, num_f64_locals);
            try b.byte(0x0b);
        },
        9 => {
            // i64 computation (including constant div/rem) wrapped to i32 (i64 locals live at indices 8..10)
            const l64 = 8 + rng.uintLessThan(u32, num_i64_locals);
            try b.byte(0x20);
            try b.uleb(l64);
            if (rng.uintLessThan(u8, 3) == 0) {
                const cdivs64 = [_]i64{ 3, 5, 7, -7, 10, -10, 100 };
                try b.byte(0x42);
                try b.sleb64(cdivs64[rng.uintLessThan(usize, cdivs64.len)]);
                const dops64 = [_]u8{ 0x7f, 0x80, 0x81, 0x82 }; // div_s, div_u, rem_s, rem_u
                try b.byte(dops64[rng.uintLessThan(usize, dops64.len)]);
            } else {
                try emitI32Expr(b, rng, depth - 1, num_i32_locals, num_i64_locals, num_f64_locals);
                try b.byte(if (rng.boolean()) 0xac else 0xad); // i64.extend_i32_s / u
                const ops64 = [_]u8{ 0x7c, 0x7d, 0x7e, 0x83, 0x84, 0x85, 0x86, 0x87, 0x88, 0x89, 0x8a };
                try b.byte(ops64[rng.uintLessThan(usize, ops64.len)]);
            }
            try b.byte(0x22); // local.tee l64
            try b.uleb(l64);
            try b.byte(0xa7); // i32.wrap_i64
        },
        10 => {
            // f64 computation + comparison / trunc_sat into i32 (f64 locals live at indices 11..19)
            const lf = 11 + rng.uintLessThan(u32, num_f64_locals);
            try b.byte(0x20);
            try b.uleb(lf);
            try emitI32Expr(b, rng, depth - 1, num_i32_locals, num_i64_locals, num_f64_locals);
            try b.byte(0xb7); // f64.convert_i32_s
            const fops = [_]u8{ 0xa0, 0xa1, 0xa2, 0xa3, 0xa4, 0xa5, 0xa6 };
            try b.byte(fops[rng.uintLessThan(usize, fops.len)]);
            try b.byte(0x22); // local.tee lf
            try b.uleb(lf);
            try b.slice(&.{ 0xfc, 0x02 }); // i32.trunc_sat_f64_s
        },
        else => {
            // Direct helper call (func 1: (i32, i32) -> (i32))
            try emitI32Expr(b, rng, depth - 1, num_i32_locals, num_i64_locals, num_f64_locals);
            try emitI32Expr(b, rng, depth - 1, num_i32_locals, num_i64_locals, num_f64_locals);
            try b.slice(&.{ 0x10, 1 });
        },
    }
}

fn buildScalarModule(alloc: std.mem.Allocator, seed: u64) ![]u8 {
    var prng = std.Random.DefaultPrng.init(seed);
    const rng = prng.random();

    var mod = WasmBuf.init(alloc);
    errdefer mod.deinit();
    try mod.slice(&.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 });

    // Types: 0: (i32, i32) -> (i32)
    try mod.section(1, &.{ 1, 0x60, 2, 0x7f, 0x7f, 1, 0x7f });
    // 2 functions: 0 = entry, 1 = helper (both type 0)
    try mod.section(3, &.{ 2, 0, 0 });
    // 1 funcref table of size 2 for return_call_indirect fuzzing
    try mod.section(4, &.{ 1, 0x70, 0x01, 2, 2 });
    // 1 memory: 1 page
    try mod.section(5, &.{ 1, 0x00, 1 });
    // 2 mutable globals: g0: i32 = 7, g1: f64 = 1.5
    try mod.section(6, &.{
        2,
        0x7f, 0x01, 0x41, 7, 0x0b,
        0x7c, 0x01, 0x44, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xf8, 0x3f, 0x0b,
    });
    // Active elem segment: table 0[0..2] = [func 1, func 1]
    try mod.section(9, &.{ 1, 0x00, 0x41, 0, 0x0b, 2, 1, 1 });

    var code = WasmBuf.init(alloc);
    defer code.deinit();
    try code.uleb(2);

    // Func 0: 8 i32 locals (2 params + 6), 3 i64 locals, 9 f64 locals (stresses BOTH GPR & FPR spilling!)
    {
        var b = WasmBuf.init(alloc);
        defer b.deinit();
        try b.slice(&.{ 3, 6, 0x7f, 3, 0x7e, 9, 0x7c });

        // Initialize a couple of memory stores and globals + bounded loop (<= 8 iters) + br_table
        const n_stmts: usize = 3 + rng.uintLessThan(usize, 5);
        for (0..n_stmts) |_| {
            switch (rng.uintLessThan(u8, 5)) {
                0 => {
                    // i32.store in mem[0..200] with non-zero memarg.offset
                    const off: u32 = rng.uintLessThan(u32, 4) * 4;
                    try b.byte(0x41);
                    try b.sleb32(@intCast(rng.uintLessThan(u32, 46) * 4));
                    try emitI32Expr(&b, rng, 2, 8, 3, 9);
                    try b.slice(&.{ 0x36, 2 });
                    try b.uleb(off);
                },
                1 => {
                    // global.set 0
                    try emitI32Expr(&b, rng, 2, 8, 3, 9);
                    try b.slice(&.{ 0x24, 0 });
                },
                2 => {
                    // bounded loop using local 7 as counter (max 6 iterations)
                    try b.slice(&.{ 0x41, 0, 0x21, 7 });
                    try b.slice(&.{ 0x03, 0x40 });
                    try emitI32Expr(&b, rng, 1, 7, 3, 9);
                    try b.byte(0x21);
                    try b.uleb(2 + rng.uintLessThan(u32, 5));
                    try b.slice(&.{ 0x20, 7, 0x41, 1, 0x6a, 0x22, 7, 0x41, 6, 0x48, 0x0d, 0, 0x0b });
                },
                3 => {
                    // br_table over 3 cases updating local 3
                    try b.slice(&.{ 0x02, 0x40, 0x02, 0x40, 0x02, 0x40, 0x02, 0x40 });
                    try emitI32Expr(&b, rng, 1, 8, 3, 9);
                    try b.slice(&.{ 0x41, 3, 0x71 }); // & 3
                    try b.slice(&.{ 0x0e, 2, 0, 1, 2 });
                    try b.slice(&.{ 0x0b, 0x20, 3, 0x41, 11, 0x6a, 0x21, 3, 0x0c, 2 });
                    try b.slice(&.{ 0x0b, 0x20, 3, 0x41, 23, 0x73, 0x21, 3, 0x0c, 1 });
                    try b.slice(&.{ 0x0b, 0x20, 3, 0x41, 37, 0x6b, 0x21, 3, 0x0b });
                },
                else => {
                    // f64.store + f64.load + global.set 1
                    const foff: i32 = @intCast(256 + rng.uintLessThan(u32, 16) * 8);
                    try b.byte(0x41);
                    try b.sleb32(foff);
                    try b.byte(0x20);
                    try b.uleb(11 + rng.uintLessThan(u32, 9));
                    try b.slice(&.{ 0x23, 1, 0xa0 }); // + g1
                    try b.slice(&.{ 0x39, 3, 0 }); // f64.store
                    try b.byte(0x41);
                    try b.sleb32(foff);
                    try b.slice(&.{ 0x2b, 3, 0, 0x24, 1 }); // f64.load -> g1
                },
            }
        }
        try emitI32Expr(&b, rng, 3, 8, 3, 9);
        try b.byte(0x0b);
        try code.emitBody(b.out.items);
    }

    // Func 1: helper(a, b) -> i32 (exercises self return_call, return_call_indirect, and straight-line!)
    {
        var b = WasmBuf.init(alloc);
        defer b.deinit();
        try b.byte(0);
        switch (rng.uintLessThan(u8, 3)) {
            0 => {
                // Bounded self tail recursion: if (b <= 0) return a; return_call 1(a ^ b, b - 1)
                try b.slice(&.{
                    0x20, 1, 0x41, 0x07, 0x71, 0x21, 1, // clamp b = b & 7
                    0x20, 1, 0x45, 0x04, 0x40, 0x20, 0, 0x0f, 0x0b,
                    0x20, 0, 0x20, 1, 0x73,
                    0x20, 1, 0x41, 1, 0x6b,
                    0x12, 1, 0x0b,
                });
            },
            1 => {
                // Bounded indirect tail recursion via table 0: return_call_indirect type=0 table=0
                try b.slice(&.{
                    0x20, 1, 0x41, 0x07, 0x71, 0x21, 1, // clamp b = b & 7
                    0x20, 1, 0x45, 0x04, 0x40, 0x20, 0, 0x0f, 0x0b,
                    0x20, 0, 0x20, 1, 0x6a,
                    0x20, 1, 0x41, 1, 0x6b,
                    0x20, 1, 0x41, 1, 0x71, // table idx = b & 1 (both slots point to func 1)
                    0x13, 0, 0, 0x0b,
                });
            },
            else => {
                try b.slice(&.{ 0x20, 0, 0x41, 5, 0x6c, 0x20, 1, 0x6a, 0x41, 13, 0x73, 0x0b });
            },
        }
        try code.emitBody(b.out.items);
    }

    try mod.section(10, code.out.items);
    return mod.out.toOwnedSlice(alloc);
}

fn buildSimdModule(alloc: std.mem.Allocator, seed: u64) ![]u8 {
    var prng = std.Random.DefaultPrng.init(seed);
    const rng = prng.random();

    var mod = WasmBuf.init(alloc);
    errdefer mod.deinit();
    try mod.slice(&.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 });
    // Type 0: (v128, v128) -> (v128)
    try mod.section(1, &.{ 1, 0x60, 2, 0x7b, 0x7b, 1, 0x7b });
    try mod.section(3, &.{ 1, 0 });
    try mod.section(5, &.{ 1, 0x00, 1 });
    {
        var g = WasmBuf.init(alloc);
        defer g.deinit();
        try g.slice(&.{ 1, 0x7b, 0x01 });
        try g.simdOp(0x0c);
        const z: [16]u8 = @splat(0);
        try g.slice(&z);
        try g.byte(0x0b);
        try mod.section(6, g.out.items);
    }

    var code = WasmBuf.init(alloc);
    defer code.deinit();
    try code.uleb(1);

    // 10 v128 locals (2 params + 8 -> stresses q16..q23 pinned + spilled v128 locals!) + 1 i32 loop counter (local 10)
    var b = WasmBuf.init(alloc);
    defer b.deinit();
    try b.slice(&.{ 2, 8, 0x7b, 1, 0x7f });

    // Seed locals 2..9 from params/const
    for (2..10) |li| {
        if (rng.boolean()) {
            try b.simdOp(0x0c);
            var bytes16: [16]u8 = undefined;
            rng.bytes(&bytes16);
            try b.slice(&bytes16);
        } else {
            try b.slice(&.{ 0x20, @intCast(li & 1) });
        }
        try b.byte(0x21);
        try b.uleb(@intCast(li));
    }

    const bin_ops = [_]u32{
        0x4e, 0x4f, 0x50, 0x51, // and, andnot, or, xor
        0x0e, // i8x16.swizzle
        0x6e, 0x71, 0x6f, 0x70, // i8x16 add, sub, add_sat_s/u
        0x8e, 0x91, 0x95, // i16x8 add, sub, mul
        0xae, 0xb1, 0xb5, 0xba, // i32x4 add, sub, mul, dot_i16x8_s
        0xce, 0xd1, 0xd5, // i64x2 add, sub, mul
        0x65, 0x66, 0x85, 0x86, // narrow
        0x9c, 0x9d, 0xbc, 0xbd, // extmul
        0x23, 0x24, 0x37, 0x38, // eq, ne
        0xe4, 0xe5, 0xe6, 0xea, 0xeb, // f32x4 add, sub, mul, pmin, pmax
    };
    const unary_ops = [_]u32{
        0x4d, // v128.not
        0x60, 0x61, 0x62, // i8x16 abs, neg, popcnt
        0x80, 0x81, 0xa0, 0xa1, 0xc0, 0xc1, // abs, neg
        0x87, 0x88, 0xa7, 0xa8, 0xc7, 0xc8, // extend
        0x7c, 0x7d, 0x9c - 0x9c + 0x7e, // extadd_pairwise
        0xe0, 0xe1, // f32x4 abs, neg
    };

    // Bounded loop of 4 iterations doing random SIMD ops + memory + FMA + bitselect + shuffle
    try b.slice(&.{ 0x41, 0, 0x21, 10, 0x03, 0x40 });
    const n_ops: usize = 5 + rng.uintLessThan(usize, 6);
    for (0..n_ops) |_| {
        const dst = rng.uintLessThan(u32, 10);
        const s1 = rng.uintLessThan(u32, 10);
        const s2 = rng.uintLessThan(u32, 10);
        const s3 = rng.uintLessThan(u32, 10);
        switch (rng.uintLessThan(u8, 8)) {
            0...2 => {
                try b.byte(0x20);
                try b.uleb(s1);
                try b.byte(0x20);
                try b.uleb(s2);
                try b.simdOp(bin_ops[rng.uintLessThan(usize, bin_ops.len)]);
                try b.byte(0x21);
                try b.uleb(dst);
            },
            3 => {
                try b.byte(0x20);
                try b.uleb(s1);
                try b.simdOp(unary_ops[rng.uintLessThan(usize, unary_ops.len)]);
                try b.byte(0x21);
                try b.uleb(dst);
            },
            4 => {
                // bitselect or relaxed_madd (tests 3-operand register aliasing!)
                try b.byte(0x20);
                try b.uleb(s1);
                try b.byte(0x20);
                try b.uleb(s2);
                try b.byte(0x20);
                try b.uleb(s3);
                try b.simdOp(if (rng.boolean()) 0x52 else 0x105);
                try b.byte(0x21);
                try b.uleb(dst);
            },
            5 => {
                // i8x16.shuffle
                try b.byte(0x20);
                try b.uleb(s1);
                try b.byte(0x20);
                try b.uleb(s2);
                try b.simdOp(0x0d);
                for (0..16) |_| try b.byte(rng.uintLessThan(u8, 32));
                try b.byte(0x21);
                try b.uleb(dst);
            },
            6 => {
                // v128.store + v128.load + global.set/get
                const off: i32 = @intCast(rng.uintLessThan(u32, 16) * 16);
                try b.byte(0x41);
                try b.sleb32(off);
                try b.byte(0x20);
                try b.uleb(s1);
                try b.simdOp(0x0b); // v128.store
                try b.slice(&.{ 0, 0 });
                try b.byte(0x41);
                try b.sleb32(off);
                try b.simdOp(0x00); // v128.load
                try b.slice(&.{ 0, 0 });
                try b.slice(&.{ 0x24, 0, 0x23, 0 });
                try b.byte(0x21);
                try b.uleb(dst);
            },
            else => {
                // shift + typed_select v128 + bitmask
                try b.byte(0x20);
                try b.uleb(s1);
                try b.byte(0x20);
                try b.uleb(s2);
                try b.byte(0x20);
                try b.uleb(s3);
                try b.simdOp(0x64); // i8x16.bitmask -> i32 cond
                try b.slice(&.{ 0x1c, 1, 0x7b }); // typed_select v128
                try b.byte(0x41);
                try b.sleb32(@intCast(rng.uintLessThan(u32, 16)));
                try b.simdOp(0xab); // i32x4.shl
                try b.byte(0x21);
                try b.uleb(dst);
            },
        }
    }
    try b.slice(&.{ 0x20, 10, 0x41, 1, 0x6a, 0x22, 10, 0x41, 4, 0x48, 0x0d, 0, 0x0b });
    // Combine locals 0, 2, 8 (pinned + spilled) via xor
    try b.slice(&.{ 0x20, 0, 0x20, 2 });
    try b.simdOp(0x51);
    try b.slice(&.{ 0x20, 8 });
    try b.simdOp(0x51);
    try b.byte(0x0b);

    try code.emitBody(b.out.items);
    try mod.section(10, code.out.items);
    return mod.out.toOwnedSlice(alloc);
}

fn buildAtomicModule(alloc: std.mem.Allocator, seed: u64) ![]u8 {
    var prng = std.Random.DefaultPrng.init(seed);
    const rng = prng.random();

    var mod = WasmBuf.init(alloc);
    errdefer mod.deinit();
    try mod.slice(&.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 });
    try mod.section(1, &.{ 1, 0x60, 2, 0x7f, 0x7f, 1, 0x7f });
    try mod.section(3, &.{ 1, 0 });
    // Shared memory 0: min=1, max=2 (flags=0x03)
    try mod.section(5, &.{ 1, 0x03, 1, 2 });

    var code = WasmBuf.init(alloc);
    defer code.deinit();
    try code.uleb(1);

    var b = WasmBuf.init(alloc);
    defer b.deinit();
    // locals: 2..5 = i32, 6 = i64
    try b.slice(&.{ 2, 4, 0x7f, 1, 0x7e });

    const n_ops: usize = 5 + rng.uintLessThan(usize, 6);
    for (0..n_ops) |_| {
        // Occasionally inject unaligned or OOB address to test exact trap precedence!
        const addr: i32 = switch (rng.uintLessThan(u8, 20)) {
            0 => 65535, // OOB + unaligned -> MUST trap "out of bounds memory access"!
            1 => 3, // in-bounds unaligned -> MUST trap "unaligned atomic"!
            else => @intCast(rng.uintLessThan(u32, 32) * 8),
        };
        const val: i32 = @intCast(rng.uintLessThan(u32, 100));
        switch (rng.uintLessThan(u8, 6)) {
            0 => {
                // i32.atomic.rmw.{add,sub,and,or,xor,xchg}
                const rmw_ops = [_]u32{ 0x1e, 0x25, 0x2c, 0x33, 0x3a, 0x41 };
                try b.byte(0x41);
                try b.sleb32(addr);
                try b.byte(0x41);
                try b.sleb32(val);
                try b.atomicOp(rmw_ops[rng.uintLessThan(usize, rmw_ops.len)]);
                try b.slice(&.{ 2, 0 });
                try b.slice(&.{ 0x20, 2, 0x6a, 0x21, 2 });
            },
            1 => {
                // i32.atomic.rmw.cmpxchg (aliases local 2 -> stresses retry register preservation!)
                try b.byte(0x41);
                try b.sleb32(addr);
                try b.slice(&.{ 0x20, 2, 0x41 });
                try b.sleb32(val);
                try b.atomicOp(0x48);
                try b.slice(&.{ 2, 0, 0x21, 2 });
            },
            2 => {
                // i32.atomic.store + i32.atomic.load
                try b.byte(0x41);
                try b.sleb32(addr);
                try b.slice(&.{ 0x20, 0, 0x41 });
                try b.sleb32(val);
                try b.byte(0x6a);
                try b.atomicOp(0x17);
                try b.slice(&.{ 2, 0 });
                try b.byte(0x41);
                try b.sleb32(addr);
                try b.atomicOp(0x10);
                try b.slice(&.{ 2, 0, 0x20, 3, 0x73, 0x21, 3 });
            },
            3 => {
                // i64.atomic.rmw.add + i64.atomic.rmw.cmpxchg
                try b.byte(0x41);
                try b.sleb32(addr);
                try b.byte(0x42);
                try b.sleb64(val);
                try b.atomicOp(0x1f);
                try b.slice(&.{ 3, 0, 0x22, 6, 0xa7, 0x20, 2, 0x6a, 0x21, 2 });
            },
            4 => {
                // sub-width i32.atomic.rmw8.add_u / cmpxchg16_u
                try b.byte(0x41);
                try b.sleb32(addr);
                try b.byte(0x41);
                try b.sleb32(val);
                try b.atomicOp(0x20); // rmw8.add_u
                try b.slice(&.{ 0, 0, 0x20, 2, 0x6a, 0x21, 2 });
            },
            else => {
                // atomic.fence + memory.size
                try b.atomicOp(0x03);
                try b.byte(0x00);
                try b.slice(&.{ 0x3f, 0, 0x20, 2, 0x6a, 0x21, 2 });
            },
        }
    }
    try b.slice(&.{ 0x20, 2, 0x20, 3, 0x6a, 0x0b });
    try code.emitBody(b.out.items);
    try mod.section(10, code.out.items);
    return mod.out.toOwnedSlice(alloc);
}

fn verify3Tier(
    alloc: std.mem.Allocator,
    wasm_bytes: []const u8,
    features: types.Features,
    args: []const exec.ValueSlot,
    is_vec_result: bool,
    seed: u64,
) !struct { base_compiled: usize, opt_compiled: usize } {
    var diag = types.Diagnostic{};
    const mod = try decode.decodeWithFeatures(alloc, wasm_bytes, features, &diag);
    defer decode.destroyModule(alloc, mod);
    try validate.validate(mod, &diag);

    const ii = try exec.instantiate(alloc, mod, .{}, &diag);
    defer exec.destroyInstance(alloc, ii);
    ii.enable_native_baseline = false;

    const bi = try exec.instantiate(alloc, mod, .{}, &diag);
    defer exec.destroyInstance(alloc, bi);
    bi.enable_native_baseline = true;
    bi.enable_native_optimize = false;

    const oi = try exec.instantiate(alloc, mod, .{}, &diag);
    defer exec.destroyInstance(alloc, oi);
    oi.enable_native_baseline = true;
    oi.enable_native_optimize = true;

    // Seed ALL linear memories identically across all 3 instances
    for (ii.mems, bi.mems, oi.mems, 0..) |im, bm, om, mem_idx| {
        const init_len = @min(@as(usize, 512), im.bytes().len);
        for (0..init_len) |k| {
            const v: u8 = @truncate(seed +% k * 19 +% mem_idx * 53 +% 7);
            im.bytes()[k] = v;
            bm.bytes()[k] = v;
            om.bytes()[k] = v;
        }
    }

    var ir = [_]exec.ValueSlot{if (is_vec_result) .{ .vector = 0 } else .{ .numeric = 0 }};
    var br = [_]exec.ValueSlot{if (is_vec_result) .{ .vector = 0 } else .{ .numeric = 0 }};
    var or_ = [_]exec.ValueSlot{if (is_vec_result) .{ .vector = 0 } else .{ .numeric = 0 }};
    var idiag = types.Diagnostic{};
    var bdiag = types.Diagnostic{};
    var odiag = types.Diagnostic{};

    const res_i = exec.callFuncInstSlots(ii.funcs[0], args, &ir, &idiag);
    const res_b = exec.callFuncInstSlots(bi.funcs[0], args, &br, &bdiag);
    const res_o = exec.callFuncInstSlots(oi.funcs[0], args, &or_, &odiag);

    if (res_i) |_| {
        try res_b;
        try res_o;
        if (is_vec_result) {
            try std.testing.expectEqual(ir[0].vectorBits(), br[0].vectorBits());
            try std.testing.expectEqual(ir[0].vectorBits(), or_[0].vectorBits());
        } else {
            try std.testing.expectEqual(ir[0].numericBits(), br[0].numericBits());
            try std.testing.expectEqual(ir[0].numericBits(), or_[0].numericBits());
        }
    } else |ierr| {
        try std.testing.expectError(ierr, res_b);
        try std.testing.expectError(ierr, res_o);
        try std.testing.expectEqualStrings(idiag.message(), bdiag.message());
        try std.testing.expectEqualStrings(idiag.message(), odiag.message());
    }

    // Verify exact final linear memory sizes & bytes & globals match across all 3 tiers!
    for (ii.mems, bi.mems, oi.mems) |im, bm, om| {
        try std.testing.expectEqual(im.bytes().len, bm.bytes().len);
        try std.testing.expectEqual(im.bytes().len, om.bytes().len);
        const cmp_len = @min(@as(usize, 512), im.bytes().len);
        try std.testing.expectEqualSlices(u8, im.bytes()[0..cmp_len], bm.bytes()[0..cmp_len]);
        try std.testing.expectEqualSlices(u8, im.bytes()[0..cmp_len], om.bytes()[0..cmp_len]);
    }
    for (ii.globals, bi.globals, oi.globals) |ig, bg, og| {
        if (ig.type.val == .v128) {
            try std.testing.expectEqual(ig.value.vectorBits(), bg.value.vectorBits());
            try std.testing.expectEqual(ig.value.vectorBits(), og.value.vectorBits());
        } else {
            try std.testing.expectEqual(ig.value.numericBits(), bg.value.numericBits());
            try std.testing.expectEqual(ig.value.numericBits(), og.value.numericBits());
        }
    }

    const bs = bi.nativeBaselineStats();
    const os = oi.nativeBaselineStats();
    try std.testing.expectEqual(@as(usize, 0), bs.rejected_functions);
    try std.testing.expectEqual(@as(usize, 0), os.rejected_functions);
    return .{ .base_compiled = bs.compiled_functions, .opt_compiled = os.optimized_functions };
}

test "wasm 3-tier differential fuzz: 120 seeded scalar/FP/control/spill/call programs (#491 / #1162)" {
    if (!baseline.supported) return;
    const alloc = std.testing.allocator;
    var total_base: usize = 0;
    var total_opt: usize = 0;
    for (0..120) |seed| {
        const bytes = try buildScalarModule(alloc, 0x51a1_0000 + seed);
        defer alloc.free(bytes);
        const a0: u64 = @as(u32, @truncate(seed *% 73 +% 5));
        const a1: u64 = @as(u32, @truncate(seed *% 19 +% 3));
        const counts = try verify3Tier(alloc, bytes, .{
            .tail_calls = true,
            .nontrapping_float_to_int = true,
            .sign_extension_ops = true,
        }, &.{ .{ .numeric = a0 }, .{ .numeric = a1 } }, false, seed);
        total_base += counts.base_compiled;
        total_opt += counts.opt_compiled;
    }
    try std.testing.expect(total_base >= 120);
    try std.testing.expect(total_opt >= 120);
}

test "wasm 3-tier differential fuzz: 80 seeded SIMD128 & relaxed SIMD programs (#491 / #1162)" {
    if (!baseline.supported) return;
    const alloc = std.testing.allocator;
    var total_base: usize = 0;
    var total_opt: usize = 0;
    for (0..80) |seed| {
        const bytes = try buildSimdModule(alloc, 0x51ad_0000 + seed);
        defer alloc.free(bytes);
        const v0: u128 = (@as(u128, seed *% 0x0102_0304_0506_0708) << 64) | 0x3f80_0000_4000_0000;
        const v1: u128 = (@as(u128, 0xbf00_0000_3f00_0000) << 64) | (seed *% 0x1122_3344_5566_7788);
        const counts = try verify3Tier(alloc, bytes, .{
            .fixed_width_simd = true,
            .relaxed_simd = true,
            .reference_types = true,
        }, &.{ .{ .vector = v0 }, .{ .vector = v1 } }, true, seed);
        total_base += counts.base_compiled;
        total_opt += counts.opt_compiled;
    }
    try std.testing.expectEqual(@as(usize, 80), total_base);
    try std.testing.expectEqual(@as(usize, 80), total_opt);
}

test "wasm 3-tier differential fuzz: 60 seeded shared-memory atomic programs (#491 / #1162)" {
    if (!baseline.supported) return;
    const alloc = std.testing.allocator;
    var total_base: usize = 0;
    var total_opt: usize = 0;
    for (0..60) |seed| {
        const bytes = try buildAtomicModule(alloc, 0xa70c_0000 + seed);
        defer alloc.free(bytes);
        const a0: u64 = @as(u32, @truncate(seed *% 29 +% 11));
        const a1: u64 = @as(u32, @truncate(seed *% 13 +% 2));
        const counts = try verify3Tier(alloc, bytes, .{ .threads = true }, &.{ .{ .numeric = a0 }, .{ .numeric = a1 } }, false, seed);
        total_base += counts.base_compiled;
        total_opt += counts.opt_compiled;
    }
    try std.testing.expectEqual(@as(usize, 60), total_base);
    try std.testing.expectEqual(@as(usize, 60), total_opt);
}

/// Build a seeded multi-memory + memory64 + bulk-memory + atomic module:
/// - mem0: i32 (min 1, max 2)
/// - mem1: i64 memory64 (min 1, max 2)
/// - passive data segment 0 (16 bytes)
/// - func 0: (i64, i32) -> i32 combining memory64 loads/stores, wraparound/OOB traps,
///   memory.size, memory.grow, memory.init, memory.fill, cross-memory memory.copy,
///   and memory64 hardware atomics.
fn buildMultiMem64Module(alloc: std.mem.Allocator, seed: u64) ![]u8 {
    var prng = std.Random.DefaultPrng.init(seed);
    const rng = prng.random();

    var mod = WasmBuf.init(alloc);
    defer mod.deinit();
    try mod.slice(&.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 });

    // Type 0: (i64, i32) -> i32
    try mod.section(1, &.{ 1, 0x60, 2, 0x7e, 0x7f, 1, 0x7f });
    // Func 0 -> type 0
    try mod.section(3, &.{ 1, 0 });
    // 2 memories: mem0 i32 [1,2], mem1 memory64 [1,2]
    try mod.section(5, &.{ 2, 0x01, 1, 2, 0x05, 1, 2 });
    // DataCount section: 1 passive segment
    try mod.section(12, &.{1});

    var body = WasmBuf.init(alloc);
    defer body.deinit();
    // 1 extra i32 accumulator local (local 2)
    try body.slice(&.{ 1, 1, 0x7f });

    const ops_count: usize = 6 + rng.uintLessThan(usize, 8);
    for (0..ops_count) |_| {
        switch (rng.uintLessThan(u8, 8)) {
            0 => {
                // memory64 store + load on mem1 (occasional u64 wraparound or OOB trap!)
                const kind = rng.uintLessThan(u8, 12);
                const addr: i64 = if (kind == 0) -4 else if (kind == 1) 65535 else @intCast((rng.uintLessThan(u32, 60)) * 4);
                const off: u32 = if (kind == 0) 16 else rng.uintLessThan(u32, 16);
                try body.byte(0x42); // i64.const addr
                try body.sleb64(addr);
                try body.slice(&.{ 0x20, 1 }); // local.get 1
                try body.slice(&.{ 0x36, 0x42, 1 }); // i32.store mem=1
                try body.uleb(off);

                try body.byte(0x42);
                try body.sleb64(addr);
                try body.slice(&.{ 0x28, 0x42, 1 }); // i32.load mem=1
                try body.uleb(off);
                try body.slice(&.{ 0x20, 2, 0x6a, 0x21, 2 }); // acc += loaded
            },
            1 => {
                // Dynamic memory64 load from local 0 (masked or occasional full-range)
                try body.slice(&.{ 0x20, 0 }); // local.get 0 (i64)
                if (rng.uintLessThan(u8, 10) != 0) {
                    try body.slice(&.{ 0x42, 0x7c, 0x83 }); // i64.const 124; i64.and
                }
                try body.slice(&.{ 0x28, 0x42, 1, 8 }); // i32.load mem=1 offset=8
                try body.slice(&.{ 0x20, 2, 0x73, 0x21, 2 }); // acc ^= loaded
            },
            2 => {
                // memory.size on mem0 (i32) and mem1 (i64 -> wrap_i64)
                try body.slice(&.{ 0x3f, 0 }); // memory.size 0
                try body.slice(&.{ 0x3f, 1, 0xa7 }); // memory.size 1; i32.wrap_i64
                try body.slice(&.{ 0x6a, 0x20, 2, 0x6a, 0x21, 2 });
            },
            3 => {
                // memory.grow on mem1 (delta 0, 1, or 2 -> tests success and -1 u64 max)
                const delta: i64 = @intCast(rng.uintLessThan(u8, 3));
                try body.byte(0x42);
                try body.sleb64(delta);
                try body.slice(&.{ 0x40, 1, 0xa7 }); // memory.grow 1; i32.wrap_i64
                try body.slice(&.{ 0x20, 2, 0x6a, 0x21, 2 });
            },
            4 => {
                // memory.init seg=0 -> mem1, then read back
                const dst: i64 = @intCast(rng.uintLessThan(u32, 200));
                try body.byte(0x42);
                try body.sleb64(dst);
                try body.slice(&.{ 0x41, 0, 0x41, 8, 0xfc, 8, 0, 1 }); // memory.init seg=0 mem=1
                try body.byte(0x42);
                try body.sleb64(dst);
                try body.slice(&.{ 0x28, 0x42, 1, 0, 0x20, 2, 0x6a, 0x21, 2 });
            },
            5 => {
                // memory.fill on mem1 + cross-memory memory.copy (mem1 -> mem0)
                const dst1: i64 = @intCast(rng.uintLessThan(u32, 200));
                const dst0: i32 = @intCast(rng.uintLessThan(u32, 200));
                try body.byte(0x42);
                try body.sleb64(dst1);
                try body.slice(&.{ 0x20, 1, 0x42, 8, 0xfc, 11, 1 }); // memory.fill mem=1
                try body.byte(0x41);
                try body.sleb32(dst0);
                try body.byte(0x42);
                try body.sleb64(dst1);
                try body.slice(&.{ 0x41, 8, 0xfc, 10, 0, 1 }); // memory.copy dst=0 src=1 len=8
                try body.byte(0x41);
                try body.sleb32(dst0);
                try body.slice(&.{ 0x28, 0x02, 0, 0x20, 2, 0x6a, 0x21, 2 });
            },
            6 => {
                // Cross-memory copy mem0 -> mem1 + mem1 load
                const dst1: i64 = @intCast(rng.uintLessThan(u32, 200));
                const src0: i32 = @intCast(rng.uintLessThan(u32, 200));
                try body.byte(0x42);
                try body.sleb64(dst1);
                try body.byte(0x41);
                try body.sleb32(src0);
                try body.slice(&.{ 0x41, 8, 0xfc, 10, 1, 0 }); // memory.copy dst=1 src=0 len=8
                try body.byte(0x42);
                try body.sleb64(dst1);
                try body.slice(&.{ 0x28, 0x42, 1, 0, 0x20, 2, 0x73, 0x21, 2 });
            },
            else => {
                // Atomic RMW/cmpxchg on mem1 (memory64), occasional unaligned or OOB trap
                const kind = rng.uintLessThan(u8, 12);
                const addr: i64 = if (kind == 0) 65533 else if (kind == 1) 13 else @intCast((rng.uintLessThan(u32, 60)) * 4);
                try body.byte(0x42);
                try body.sleb64(addr);
                if (rng.boolean()) {
                    try body.slice(&.{ 0x20, 1 });
                    try body.atomicOp(0x1e); // i32.atomic.rmw.add
                    try body.slice(&.{ 0x42, 1, 0 }); // mem=1 offset=0
                } else {
                    try body.slice(&.{ 0x20, 2, 0x20, 1 });
                    try body.atomicOp(0x48); // i32.atomic.rmw.cmpxchg
                    try body.slice(&.{ 0x42, 1, 0 }); // mem=1 offset=0
                }
                try body.slice(&.{ 0x20, 2, 0x6a, 0x21, 2 });
            },
        }
    }

    try body.slice(&.{ 0x20, 2, 0x0b });

    var code_sec = WasmBuf.init(alloc);
    defer code_sec.deinit();
    try code_sec.uleb(1);
    try code_sec.emitBody(body.out.items);
    try mod.section(10, code_sec.out.items);

    // Passive data segment 0: 16 deterministic bytes
    try mod.section(11, &.{ 1, 0x01, 16, 0x10, 0x21, 0x32, 0x43, 0x54, 0x65, 0x76, 0x87, 0x98, 0xa9, 0xba, 0xcb, 0xdc, 0xed, 0xfe, 0x0f });

    return mod.out.toOwnedSlice(alloc);
}

test "wasm 3-tier differential fuzz: 60 seeded multi-memory, memory64, bulk & atomic programs (#491 / #1184)" {
    if (!baseline.supported) return;
    const alloc = std.testing.allocator;
    const features = types.Features{
        .bulk_memory = true,
        .multi_memory = true,
        .memory64 = true,
        .threads = true,
    };
    var total_base: usize = 0;
    var total_opt: usize = 0;
    for (0..60) |seed| {
        const bytes = try buildMultiMem64Module(alloc, 0x6464_0000 + seed);
        defer alloc.free(bytes);
        const a0: u64 = if (seed % 11 == 0) std.math.maxInt(u64) - 2 else (seed *% 16) % 256;
        const a1: u64 = @as(u32, @truncate(seed *% 37 +% 9));
        const counts = try verify3Tier(alloc, bytes, features, &.{ .{ .numeric = a0 }, .{ .numeric = a1 } }, false, seed);
        total_base += counts.base_compiled;
        total_opt += counts.opt_compiled;
    }
    try std.testing.expectEqual(@as(usize, 60), total_base);
    try std.testing.expectEqual(@as(usize, 60), total_opt);
}

test "wasm 4-tier AOT + x86-64 3-ABI differential fuzz: 40 seeded scalar & multi-memory64 programs (#491 / #1184)" {
    if (!baseline.supported) return;
    const host_abi = backend_contract.TargetAbi.host() orelse return;
    const alloc = std.testing.allocator;

    const x64_abis = [_]backend_contract.TargetAbi{
        .linux_x86_64,
        .darwin_x86_64,
        .windows_x86_64,
    };

    for (0..40) |seed| {
        const is_mem64 = (seed & 1) == 1;
        const bytes = if (is_mem64)
            try buildMultiMem64Module(alloc, 0xa070_0000 + seed)
        else
            try buildScalarModule(alloc, 0xa070_0000 + seed);
        defer alloc.free(bytes);

        const features: types.Features = if (is_mem64) .{
            .bulk_memory = true,
            .multi_memory = true,
            .memory64 = true,
            .threads = true,
        } else .{
            .tail_calls = true,
            .nontrapping_float_to_int = true,
            .sign_extension_ops = true,
        };

        var diag = types.Diagnostic{};
        const mod = try decode.decodeWithFeatures(alloc, bytes, features, &diag);
        defer decode.destroyModule(alloc, mod);
        try validate.validate(mod, &diag);

        // 1. Offline AOT compile + ZJSB verification across ALL 3 x86-64 ABIs (both baseline & optimizer)!
        for (x64_abis) |abi| {
            const x64_base = try aot.compileModule(alloc, mod, .{
                .target_abi = abi,
                .enable_optimize = false,
            });
            defer alloc.free(x64_base);
            try std.testing.expect(x64_base.len > 64);

            const x64_opt = try aot.compileModule(alloc, mod, .{
                .target_abi = abi,
                .enable_optimize = true,
            });
            defer alloc.free(x64_opt);
            try std.testing.expect(x64_opt.len > 64);
        }

        // 2. Host AOT compile -> ZJSB -> loadIntoInstance -> differential execution vs portable interpreter!
        const host_zjsb = try aot.compileModule(alloc, mod, .{
            .target_abi = host_abi,
            .enable_optimize = true,
        });
        defer alloc.free(host_zjsb);

        const ii = try exec.instantiate(alloc, mod, .{}, &diag);
        defer exec.destroyInstance(alloc, ii);
        ii.enable_native_baseline = false;

        const ai = try exec.instantiate(alloc, mod, .{}, &diag);
        defer exec.destroyInstance(alloc, ai);
        const report = try aot.loadIntoInstance(alloc, ai, host_zjsb, aot.hostCpuFeatures(), .{});
        try std.testing.expectEqual(mod.funcs.len, report.loaded_functions);

        for (ii.mems, ai.mems, 0..) |im, am, mem_idx| {
            const init_len = @min(@as(usize, 512), im.bytes().len);
            for (0..init_len) |k| {
                const v: u8 = @truncate(seed +% k * 19 +% mem_idx * 53 +% 7);
                im.bytes()[k] = v;
                am.bytes()[k] = v;
            }
        }

        const a0: u64 = if (is_mem64) (seed *% 16) % 256 else @as(u32, @truncate(seed *% 73 +% 5));
        const a1: u64 = @as(u32, @truncate(seed *% 19 +% 3));
        const args = [_]exec.ValueSlot{ .{ .numeric = a0 }, .{ .numeric = a1 } };
        var ir = [_]exec.ValueSlot{.{ .numeric = 0 }};
        var ar = [_]exec.ValueSlot{.{ .numeric = 0 }};
        var idiag = types.Diagnostic{};
        var adiag = types.Diagnostic{};

        const res_i = exec.callFuncInstSlots(ii.funcs[0], &args, &ir, &idiag);
        const res_a = exec.callFuncInstSlots(ai.funcs[0], &args, &ar, &adiag);
        if (res_i) |_| {
            try res_a;
            try std.testing.expectEqual(ir[0].numericBits(), ar[0].numericBits());
        } else |ierr| {
            try std.testing.expectError(ierr, res_a);
            try std.testing.expectEqualStrings(idiag.message(), adiag.message());
        }
        for (ii.mems, ai.mems) |im, am| {
            try std.testing.expectEqual(im.bytes().len, am.bytes().len);
            const cmp_len = @min(@as(usize, 512), im.bytes().len);
            try std.testing.expectEqualSlices(u8, im.bytes()[0..cmp_len], am.bytes()[0..cmp_len]);
        }
    }
}

test "wasm x86-64 3-ABI fuzz: 60 seeded scalar, multi-memory64, atomic & SIMD128 programs across baseline, optimizer & ZJSB AOT (#491 / #1197)" {
    const alloc = std.testing.allocator;
    const x64_abis = [_]backend_contract.TargetAbi{
        .linux_x86_64,
        .darwin_x86_64,
        .windows_x86_64,
    };

    var total_base_funcs: usize = 0;
    var total_opt_funcs: usize = 0;

    for (0..60) |seed| {
        const kind = seed % 4;
        const bytes = switch (kind) {
            0 => try buildScalarModule(alloc, 0x8664_0000 + seed),
            1 => try buildMultiMem64Module(alloc, 0x8664_1000 + seed),
            2 => try buildAtomicModule(alloc, 0x8664_2000 + seed),
            else => try buildSimdModule(alloc, 0x8664_3000 + seed),
        };
        defer alloc.free(bytes);

        const features: types.Features = switch (kind) {
            0 => .{ .tail_calls = true, .nontrapping_float_to_int = true, .sign_extension_ops = true },
            1 => .{ .bulk_memory = true, .multi_memory = true, .memory64 = true, .threads = true },
            2 => .{ .threads = true },
            else => .{ .fixed_width_simd = true, .relaxed_simd = true, .reference_types = true },
        };

        var diag = types.Diagnostic{};
        const mod = try decode.decodeWithFeatures(alloc, bytes, features, &diag);
        defer decode.destroyModule(alloc, mod);
        try validate.validate(mod, &diag);

        // mem0 is usable iff mem0 exists, is 32-bit, and is unshared.
        const mem0_usable = mod.mems.len > 0 and mod.mems[0].address == .i32 and !mod.mems[0].shared;
        const opt_expected = true; // All 4 families (scalar, mem64, atomic, AND SIMD128) optimize 100%!

        for (x64_abis) |abi| {
            const mits: backend_contract.MitigationPolicy = if (abi == .linux_x86_64) .{ .x86_cet_ibt = true } else .{};
            for (0..mod.funcs.len) |def_idx| {
                var base_cc = try baseline_x86_64.compileCode(alloc, mod, mem0_usable, @intCast(def_idx), true, abi, mits);
                defer base_cc.deinit();
                try base_cc.envelope().verify();
                if (abi == .linux_x86_64) {
                    try std.testing.expect(std.mem.startsWith(u8, base_cc.code, &.{ 0xf3, 0x0f, 0x1e, 0xfa }));
                }
                total_base_funcs += 1;

                if (opt_expected) {
                    var opt_cc = try optimize_x86_64.compileCode(alloc, mod, mem0_usable, @intCast(def_idx), true, abi, mits);
                    defer opt_cc.deinit();
                    try opt_cc.envelope().verify();
                    if (abi == .linux_x86_64) {
                        try std.testing.expect(std.mem.startsWith(u8, opt_cc.code, &.{ 0xf3, 0x0f, 0x1e, 0xfa }));
                    }
                    total_opt_funcs += 1;
                }
            }

            // Deterministic ZJSB .wasm_aot round-trip across all 3 ABIs on every 5th seed.
            if (seed % 5 == 0) {
                const z1 = try aot.compileModule(alloc, mod, .{ .target_abi = abi, .enable_optimize = true });
                defer alloc.free(z1);
                const z2 = try aot.compileModule(alloc, mod, .{ .target_abi = abi, .enable_optimize = true });
                defer alloc.free(z2);
                try std.testing.expectEqualSlices(u8, z1, z2);
            }
        }
    }

    try std.testing.expect(total_base_funcs >= 180);
    try std.testing.expect(total_opt_funcs >= 135);
}

/// Build a leaf function with a 40-iteration loop repeatedly consuming 4+ hot
/// float/SIMD loop-invariant constants (exercising AArch64 `q24..q27` constant
/// hoisting + cooperative checkpoint register preservation, #1209 / #1217).
fn buildHoistedFloatLoopModule(alloc: std.mem.Allocator, seed: u64) ![]u8 {
    var prng = std.Random.DefaultPrng.init(seed);
    const rng = prng.random();

    var mod = WasmBuf.init(alloc);
    defer mod.deinit();
    try mod.slice(&.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 });
    // Type 0: (v128, v128) -> (v128)
    try mod.section(1, &.{ 1, 0x60, 2, 0x7b, 0x7b, 1, 0x7b });
    try mod.section(3, &.{ 1, 0 });
    try mod.section(5, &.{ 1, 0x00, 1 });

    var b = WasmBuf.init(alloc);
    defer b.deinit();
    // Locals: 2 params (v128) + 1 i32 counter (local 2) + 2 f64 accs (locals 3, 4) + 1 f32 acc (local 5)
    try b.slice(&.{ 3, 1, 0x7f, 2, 0x7c, 1, 0x7d });

    // Pick 4 deterministic non-trivial constants (repeated inside loop so they hoist into q24..q27!)
    var c_v0: [16]u8 = undefined;
    var c_v1: [16]u8 = undefined;
    for (0..4) |lane| {
        const f0: f32 = @as(f32, @floatFromInt(1 + rng.uintLessThan(u32, 7))) * 0.25;
        const f1: f32 = @as(f32, @floatFromInt(1 + rng.uintLessThan(u32, 7))) * -0.125;
        std.mem.writeInt(u32, c_v0[lane * 4 ..][0..4], @bitCast(f0), .little);
        std.mem.writeInt(u32, c_v1[lane * 4 ..][0..4], @bitCast(f1), .little);
    }
    const c_f64: f64 = @as(f64, @floatFromInt(3 + rng.uintLessThan(u32, 13))) / 17.0;
    const c_f32: f32 = @as(f32, @floatFromInt(5 + rng.uintLessThan(u32, 11))) / 13.0;
    var f64_bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &f64_bytes, @bitCast(c_f64), .little);
    var f32_bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &f32_bytes, @bitCast(c_f32), .little);

    // counter = 600 (triggers >= 3 live cooperative checkpoint callbacks mid-loop!)
    try b.byte(0x41);
    try b.sleb32(600);
    try b.slice(&.{ 0x21, 2 });
    // loop
    try b.slice(&.{ 0x03, 0x40 });
    // local0 = f32x4.add(f32x4.mul(local0, c_v0), c_v1)
    try b.slice(&.{ 0x20, 0 });
    try b.simdOp(0x0c);
    try b.slice(&c_v0);
    try b.simdOp(0xe6); // f32x4.mul
    try b.simdOp(0x0c);
    try b.slice(&c_v1);
    try b.simdOp(0xe4); // f32x4.add
    try b.slice(&.{ 0x21, 0 });
    // local1 = f32x4.add(local1, f32x4.splat(c_f32))
    try b.slice(&.{ 0x20, 1 });
    try b.byte(0x43);
    try b.slice(&f32_bytes);
    try b.simdOp(0x13); // f32x4.splat
    try b.simdOp(0xe4); // f32x4.add
    try b.slice(&.{ 0x21, 1 });
    // local3 = f64.add(local3, c_f64); local5 = f32.add(local5, c_f32)
    try b.slice(&.{ 0x20, 3, 0x44 });
    try b.slice(&f64_bytes);
    try b.slice(&.{ 0xa0, 0x21, 3 });
    try b.slice(&.{ 0x20, 5, 0x43 });
    try b.slice(&f32_bytes);
    try b.slice(&.{ 0x92, 0x21, 5 });
    // counter -= 1; br_if 0
    try b.slice(&.{ 0x20, 2, 0x41, 1, 0x6b, 0x22, 2, 0x0d, 0, 0x0b });
    // Mix scalar accumulators into final v128 result so any clobber is observable!
    try b.slice(&.{ 0x20, 0, 0x20, 1 });
    try b.simdOp(0xe4); // f32x4.add
    try b.slice(&.{ 0x20, 5 });
    try b.simdOp(0x13); // f32x4.splat
    try b.simdOp(0xe4); // f32x4.add
    try b.slice(&.{ 0x20, 3, 0xb6 }); // f32.demote_f64
    try b.simdOp(0x13); // f32x4.splat
    try b.simdOp(0xe4); // f32x4.add
    try b.byte(0x0b);

    var code = WasmBuf.init(alloc);
    defer code.deinit();
    try code.uleb(1);
    try code.emitBody(b.out.items);
    try mod.section(10, code.out.items);
    return mod.out.toOwnedSlice(alloc);
}

test "wasm 3-tier differential fuzz: 40 seeded leaf float/SIMD loop constant-hoisting + live checkpoint programs (#491 / #1217)" {
    if (!baseline.supported) return;
    const alloc = std.testing.allocator;
    const HookState = struct {
        hits: usize = 0,
        fn enter(_: *anyopaque, _: *@import("../value.zig").WasmExecutionRoots) error{OutOfMemory}!void {}
        fn leave(_: *anyopaque, _: *@import("../value.zig").WasmExecutionRoots) void {}
        fn cb(ctx: *anyopaque, _: *@import("../value.zig").WasmExecutionRoots) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.hits += 1;
        }
    };

    for (0..40) |seed| {
        const bytes = try buildHoistedFloatLoopModule(alloc, 0x9247_0000 + seed);
        defer alloc.free(bytes);
        var diag = types.Diagnostic{};
        const mod = try decode.decodeWithFeatures(alloc, bytes, .{ .fixed_width_simd = true }, &diag);
        defer decode.destroyModule(alloc, mod);
        try validate.validate(mod, &diag);

        const ii = try exec.instantiate(alloc, mod, .{}, &diag);
        defer exec.destroyInstance(alloc, ii);
        ii.enable_native_baseline = false;

        const bi = try exec.instantiate(alloc, mod, .{}, &diag);
        defer exec.destroyInstance(alloc, bi);
        bi.enable_native_baseline = true;
        bi.enable_native_optimize = false;

        var hook_state = HookState{};
        const oi = try exec.instantiate(alloc, mod, .{}, &diag);
        defer exec.destroyInstance(alloc, oi);
        oi.enable_native_baseline = true;
        oi.enable_native_optimize = true;
        oi.root_hooks = .{
            .ctx = &hook_state,
            .enter = HookState.enter,
            .leave = HookState.leave,
            .checkpoint = HookState.cb,
            .checkpoint_interval = 4,
        };

        const v0: u128 = (@as(u128, 0x3f80_0000_3f00_0000) << 64) | 0x4000_0000_3e80_0000;
        const v1: u128 = (@as(u128, 0xbf00_0000_3f40_0000) << 64) | 0x3f80_0000_bf80_0000;
        const args = [_]exec.ValueSlot{ .{ .vector = v0 }, .{ .vector = v1 } };
        var ir = [_]exec.ValueSlot{.{ .vector = 0 }};
        var br = [_]exec.ValueSlot{.{ .vector = 0 }};
        var or_ = [_]exec.ValueSlot{.{ .vector = 0 }};
        var idiag = types.Diagnostic{};
        var bdiag = types.Diagnostic{};
        var odiag = types.Diagnostic{};

        try exec.callFuncInstSlots(ii.funcs[0], &args, &ir, &idiag);
        try exec.callFuncInstSlots(bi.funcs[0], &args, &br, &bdiag);
        try exec.callFuncInstSlots(oi.funcs[0], &args, &or_, &odiag);

        try std.testing.expectEqual(ir[0].vectorBits(), br[0].vectorBits());
        try std.testing.expectEqual(ir[0].vectorBits(), or_[0].vectorBits());
        try std.testing.expect(hook_state.hits >= 3);
        try std.testing.expectEqual(@as(usize, 1), oi.nativeBaselineStats().optimized_functions);
    }
}

test "wasm 5-tier CPU-feature differential fuzz: 40 seeded atomic (LSE vs LL/SC) & SIMD (DotProd vs scalar) programs (#491 / #1217)" {
    if (!baseline.supported) return;
    const host_abi = backend_contract.TargetAbi.host() orelse return;
    const host_features = aot.hostCpuFeatures();
    const alloc = std.testing.allocator;

    for (0..40) |seed| {
        const is_simd = (seed & 1) == 1;
        const bytes = if (is_simd)
            try buildSimdModule(alloc, 0xfee7_0000 + seed)
        else
            try buildAtomicModule(alloc, 0xfee7_1000 + seed);
        defer alloc.free(bytes);

        const features: types.Features = if (is_simd) .{
            .fixed_width_simd = true,
            .relaxed_simd = true,
            .reference_types = true,
        } else .{
            .threads = true,
        };

        var diag = types.Diagnostic{};
        const mod = try decode.decodeWithFeatures(alloc, bytes, features, &diag);
        defer decode.destroyModule(alloc, mod);
        try validate.validate(mod, &diag);

        // Compile BOTH portable ISA (cpu_features=0: LL/SC atomics & scalar dot)
        // AND host ISA (cpu_features=host_features: LSE atomics & SDOT on Apple Silicon).
        const zjsb_portable = try aot.compileModule(alloc, mod, .{
            .target_abi = host_abi,
            .cpu_features = 0,
            .enable_optimize = true,
        });
        defer alloc.free(zjsb_portable);

        const zjsb_host = try aot.compileModule(alloc, mod, .{
            .target_abi = host_abi,
            .cpu_features = host_features,
            .enable_optimize = true,
        });
        defer alloc.free(zjsb_host);

        const ii = try exec.instantiate(alloc, mod, .{}, &diag);
        defer exec.destroyInstance(alloc, ii);
        ii.enable_native_baseline = false;

        const pi = try exec.instantiate(alloc, mod, .{}, &diag);
        defer exec.destroyInstance(alloc, pi);
        const portable_host_features = host_features & ~(aot.CpuFeature.aarch64_lse | aot.CpuFeature.aarch64_dotprod);
        const rep_p = try aot.loadIntoInstance(alloc, pi, zjsb_portable, portable_host_features, .{});
        try std.testing.expectEqual(mod.funcs.len, rep_p.loaded_functions);

        const hi = try exec.instantiate(alloc, mod, .{}, &diag);
        defer exec.destroyInstance(alloc, hi);
        const rep_h = try aot.loadIntoInstance(alloc, hi, zjsb_host, host_features, .{});
        try std.testing.expectEqual(mod.funcs.len, rep_h.loaded_functions);

        for (ii.mems, pi.mems, hi.mems, 0..) |im, pm, hm, mem_idx| {
            const init_len = @min(@as(usize, 512), im.bytes().len);
            for (0..init_len) |k| {
                const v: u8 = @truncate(seed +% k * 19 +% mem_idx * 53 +% 7);
                im.bytes()[k] = v;
                pm.bytes()[k] = v;
                hm.bytes()[k] = v;
            }
        }

        const args_vec = [_]exec.ValueSlot{
            .{ .vector = (@as(u128, seed *% 0x0102_0304_0506_0708) << 64) | 0x3f80_0000_4000_0000 },
            .{ .vector = (@as(u128, 0xbf00_0000_3f00_0000) << 64) | (seed *% 0x1122_3344_5566_7788) },
        };
        const args_num = [_]exec.ValueSlot{
            .{ .numeric = @as(u32, @truncate(seed *% 29 +% 11)) },
            .{ .numeric = @as(u32, @truncate(seed *% 13 +% 2)) },
        };
        const args: []const exec.ValueSlot = if (is_simd) &args_vec else &args_num;
        var ir = [_]exec.ValueSlot{if (is_simd) .{ .vector = 0 } else .{ .numeric = 0 }};
        var pr = [_]exec.ValueSlot{if (is_simd) .{ .vector = 0 } else .{ .numeric = 0 }};
        var hr = [_]exec.ValueSlot{if (is_simd) .{ .vector = 0 } else .{ .numeric = 0 }};
        var idiag = types.Diagnostic{};
        var pdiag = types.Diagnostic{};
        var hdiag = types.Diagnostic{};

        const res_i = exec.callFuncInstSlots(ii.funcs[0], args, &ir, &idiag);
        const res_p = exec.callFuncInstSlots(pi.funcs[0], args, &pr, &pdiag);
        const res_h = exec.callFuncInstSlots(hi.funcs[0], args, &hr, &hdiag);

        if (res_i) |_| {
            try res_p;
            try res_h;
            if (is_simd) {
                try std.testing.expectEqual(ir[0].vectorBits(), pr[0].vectorBits());
                try std.testing.expectEqual(ir[0].vectorBits(), hr[0].vectorBits());
            } else {
                try std.testing.expectEqual(ir[0].numericBits(), pr[0].numericBits());
                try std.testing.expectEqual(ir[0].numericBits(), hr[0].numericBits());
            }
        } else |ierr| {
            try std.testing.expectError(ierr, res_p);
            try std.testing.expectError(ierr, res_h);
            try std.testing.expectEqualStrings(idiag.message(), pdiag.message());
            try std.testing.expectEqualStrings(idiag.message(), hdiag.message());
        }

        for (ii.mems, pi.mems, hi.mems) |im, pm, hm| {
            const cmp_len = @min(@as(usize, 512), im.bytes().len);
            try std.testing.expectEqualSlices(u8, im.bytes()[0..cmp_len], pm.bytes()[0..cmp_len]);
            try std.testing.expectEqualSlices(u8, im.bytes()[0..cmp_len], hm.bytes()[0..cmp_len]);
        }
    }
}

/// Build a seeded 4-function non-leaf v128 SIMD module combining direct v128 &
/// scalar calls, call_indirect, self v128 return_call, local.tee of spilled
/// v128 results, memory.fill + memory.copy + memory.grow, v128 lane load/store,
/// shuffle, unsigned comparisons, extending multiplies, q15mulr, pairwise extadd,
/// and relaxed SIMD ops (#491 / #489 / #488 / #1261).
fn buildNonLeafSimdModule(alloc: std.mem.Allocator, seed: u64) ![]u8 {
    var prng = std.Random.DefaultPrng.init(seed);
    const rng = prng.random();

    var mod = WasmBuf.init(alloc);
    defer mod.deinit();
    try mod.slice(&.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 });

    // Types:
    //  0: (v128, v128) -> v128
    //  1: (i32) -> i32
    //  2: (i32, v128) -> v128
    //  3: (v128, v128) -> v128 (entry)
    try mod.section(1, &.{
        3,
        0x60, 2, 0x7b, 0x7b, 1, 0x7b, // type 0: (v128, v128) -> v128
        0x60, 1, 0x7f, 1, 0x7f, // type 1: (i32) -> i32
        0x60, 2, 0x7f, 0x7b, 1, 0x7b, // type 2: (i32, v128) -> v128
    });

    // Functions:
    //  0: entry(v128, v128) -> v128 (type 0: non-leaf SIMD caller with grow/bulk/calls)
    //  1: simd_mix(v128, v128) -> v128 (type 0: randomized SIMD128 & relaxed SIMD ops)
    //  2: scalar_helper(i32) -> i32 (type 1)
    //  3: tail_acc(n: i32, acc: v128) -> v128 (type 2: self v128 return_call)
    try mod.section(3, &.{ 4, 0, 0, 1, 2 });
    // Table 0: funcref, min=1 (slot 0 = func 1)
    try mod.section(4, &.{ 1, 0x70, 0x00, 1 });
    // Memory 0: min=1, max=4
    try mod.section(5, &.{ 1, 0x01, 1, 4 });
    // Element section: table 0, offset 0 -> [func 1]
    try mod.section(9, &.{ 1, 0x00, 0x41, 0x00, 0x0b, 1, 1 });

    // Func 1: simd_mix(p0, p1) -> v128 with randomized newly-lowered SIMD ops!
    var b1 = WasmBuf.init(alloc);
    defer b1.deinit();
    try b1.byte(0); // 0 locals
    try b1.slice(&.{ 0x20, 0, 0x20, 1 });
    const binary_ops = [_]u32{
        0xae, // i32x4.add
        0xb1, // i32x4.sub
        0xb5, // i32x4.mul
        0xd5, // i64x2.mul
        0x26, // i8x16.lt_u
        0x2a, // i8x16.le_u
        0x30, // i16x8.lt_u
        0x34, // i16x8.le_u
        0x3a, // i32x4.lt_u
        0x3e, // i32x4.le_u
        0x9c, // i16x8.extmul_low_i8x16_s
        0x9f, // i16x8.extmul_high_i8x16_u
        0xbc, // i32x4.extmul_low_i16x8_s
        0xbf, // i32x4.extmul_high_i16x8_u
        0xdc, // i64x2.extmul_low_i32x4_s
        0xdf, // i64x2.extmul_high_i32x4_u
        0x82, // i16x8.q15mulr_sat_s
    };
    const steps: u32 = 2 + (rng.int(u32) % 4);
    for (0..steps) |s| {
        const pick = rng.int(u32) % 5;
        if (pick == 0) {
            // i8x16.shuffle with seeded lanes
            try b1.simdOp(0x0d);
            for (0..16) |lane| {
                const mode = seed % 3;
                const idx: u8 = if (mode == 0)
                    @intCast(lane) // identity fast path
                else if (mode == 1)
                    @intCast((lane * 3 + rng.int(u8)) & 15) // single-source fast path
                else
                    rng.int(u8) & 31; // dual-source
                try b1.byte(idx);
            }
        } else if (pick == 1) {
            // i32x4.relaxed_laneselect(a, b, p0)
            try b1.slice(&.{ 0x20, 0 });
            try b1.simdOp(0x10b); // i32x4.relaxed_laneselect
        } else if (pick == 2) {
            // Pairwise extadd or i64x2.abs on lhs, then i32x4.add with rhs
            const unary_ops = [_]u32{ 0x7c, 0x7d, 0x7e, 0x7f, 0xc0 }; // extadd_pairwise* & i64x2.abs
            try b1.simdOp(unary_ops[rng.int(usize) % unary_ops.len]);
            try b1.simdOp(0xae); // i32x4.add
        } else {
            try b1.simdOp(binary_ops[rng.int(usize) % binary_ops.len]);
        }
        if (s + 1 < steps) {
            try b1.slice(&.{ 0x20, @intCast(s & 1) });
        }
    }
    try b1.byte(0x0b);

    // Func 2: scalar_helper(x: i32) -> i32
    var b2 = WasmBuf.init(alloc);
    defer b2.deinit();
    try b2.byte(0);
    try b2.slice(&.{ 0x20, 0, 0x41 });
    try b2.sleb32(@as(i32, @intCast(3 + (rng.int(u8) & 7))));
    try b2.slice(&.{ 0x6c, 0x41 });
    try b2.sleb32(@as(i32, @intCast(rng.int(u8))));
    try b2.slice(&.{ 0x6a, 0x0b });

    // Func 3: tail_acc(n: i32, acc: v128) -> v128 (self return_call with v128!)
    var b3 = WasmBuf.init(alloc);
    defer b3.deinit();
    try b3.byte(0);
    try b3.slice(&.{
        0x20, 0, 0x45, // i32.eqz(n)
        0x04, 0x40,
        0x20, 1, 0x0f, // return acc
        0x0b,
        0x20, 0, 0x41, 1, 0x6b, // n - 1
        0x20, 1, 0x20, 0,
    });
    try b3.simdOp(0x11); // i32x4.splat(n)
    try b3.simdOp(0xae); // i32x4.add
    try b3.slice(&.{ 0x12, 3, 0x0b }); // return_call 3

    // Func 0: entry(p0: v128, p1: v128) -> v128
    var b0 = WasmBuf.init(alloc);
    defer b0.deinit();
    try b0.slice(&.{ 1, 2, 0x7b }); // local 2, 3: v128 (live across calls/grow/bulk!)

    // local2 = call simd_mix(p0, p1)
    try b0.slice(&.{ 0x20, 0, 0x20, 1, 0x10, 1, 0x21, 2 });
    // s = call scalar_helper(i32x4.extract_lane 0 (local2))
    try b0.slice(&.{ 0x20, 2 });
    try b0.simdOp(0x1b); // i32x4.extract_lane
    try b0.byte(0);
    try b0.slice(&.{ 0x10, 2 });
    try b0.simdOp(0x11); // i32x4.splat(s)
    // local3 = local.tee 3 (call_indirect func 1 (splat(s), local2))
    try b0.slice(&.{ 0x20, 2, 0x41, 0, 0x11, 0, 0, 0x22, 3 });
    // memory.fill(0, seed & 0x7f, 32); memory.copy(64, 0, 32); memory.grow(1)
    try b0.slice(&.{ 0x41, 0, 0x41 });
    try b0.sleb32(@as(i32, @intCast(seed & 0x7f)));
    try b0.slice(&.{ 0x41, 32, 0xfc, 11, 0 });
    try b0.byte(0x41);
    try b0.sleb32(64);
    try b0.slice(&.{ 0x41, 0, 0x41, 32, 0xfc, 10, 0, 0 });
    try b0.slice(&.{ 0x41, 1, 0x40, 0, 0x1a }); // drop memory.grow(1)
    // v128.store(65536, local3); v128.store32_lane(65552, local2, lane=1)
    try b0.byte(0x41);
    try b0.sleb32(65536);
    try b0.slice(&.{ 0x20, 3 });
    try b0.simdOp(0x0b); // v128.store
    try b0.slice(&.{ 0, 0 });
    try b0.byte(0x41);
    try b0.sleb32(65552);
    try b0.slice(&.{ 0x20, 2 });
    try b0.simdOp(0x5a); // v128.store32_lane
    try b0.slice(&.{ 0, 0, 1 });
    // load back from 65536, load32_lane from 65552 into lane 2, add v128.load(64)
    try b0.byte(0x41);
    try b0.sleb32(65552);
    try b0.byte(0x41);
    try b0.sleb32(65536);
    try b0.simdOp(0x00); // v128.load
    try b0.slice(&.{ 0, 0 });
    try b0.simdOp(0x56); // v128.load32_lane
    try b0.slice(&.{ 0, 0, 2 });
    try b0.byte(0x41);
    try b0.sleb32(64);
    try b0.simdOp(0x00); // v128.load
    try b0.slice(&.{ 0, 0 });
    try b0.simdOp(0xae); // i32x4.add
    // Combine with call_indirect result still on stack, then return_call tail_acc(6, acc)!
    try b0.simdOp(0xae); // i32x4.add with local3 tee value
    try b0.slice(&.{ 0x21, 3, 0x41 });
    try b0.sleb32(@as(i32, @intCast(3 + (rng.int(u8) & 7))));
    try b0.slice(&.{ 0x20, 3, 0x12, 3, 0x0b }); // return_call tail_acc

    var code = WasmBuf.init(alloc);
    defer code.deinit();
    try code.uleb(4);
    try code.emitBody(b0.out.items);
    try code.emitBody(b1.out.items);
    try code.emitBody(b2.out.items);
    try code.emitBody(b3.out.items);
    try mod.section(10, code.out.items);
    return mod.out.toOwnedSlice(alloc);
}

test "wasm 4-tier + x86-64 3-ABI differential fuzz: 40 seeded non-leaf v128 SIMD + calls/tail-calls/grow/bulk-memory programs (#491 / #489 / #1261)" {
    if (!baseline.supported) return;
    const host_abi = backend_contract.TargetAbi.host() orelse return;
    const host_features = aot.hostCpuFeatures();
    const alloc = std.testing.allocator;
    const features = types.Features{
        .fixed_width_simd = true,
        .relaxed_simd = true,
        .bulk_memory = true,
        .tail_calls = true,
    };

    for (0..40) |seed| {
        const bytes = try buildNonLeafSimdModule(alloc, 0x1261_0000 + seed);
        defer alloc.free(bytes);

        var diag = types.Diagnostic{};
        const mod = try decode.decodeWithFeatures(alloc, bytes, features, &diag);
        defer decode.destroyModule(alloc, mod);
        try validate.validate(mod, &diag);

        // 1. Live 4-tier execution differential on host (interpreter, baseline, optimizing, ZJSB AOT).
        const ii = try exec.instantiate(alloc, mod, .{}, &diag);
        defer exec.destroyInstance(alloc, ii);
        ii.enable_native_baseline = false;

        const bi = try exec.instantiate(alloc, mod, .{}, &diag);
        defer exec.destroyInstance(alloc, bi);
        bi.enable_native_baseline = true;
        bi.enable_native_optimize = false;

        const oi = try exec.instantiate(alloc, mod, .{}, &diag);
        defer exec.destroyInstance(alloc, oi);
        oi.enable_native_baseline = true;
        oi.enable_native_optimize = true;

        const zjsb_host = try aot.compileModule(alloc, mod, .{
            .target_abi = host_abi,
            .cpu_features = host_features,
            .enable_optimize = true,
        });
        defer alloc.free(zjsb_host);
        const ai = try exec.instantiate(alloc, mod, .{}, &diag);
        defer exec.destroyInstance(alloc, ai);
        const load_rep = try aot.loadIntoInstance(alloc, ai, zjsb_host, host_features, .{});
        try std.testing.expectEqual(@as(usize, 4), load_rep.loaded_functions);

        const args = [_]exec.ValueSlot{
            .{ .vector = (@as(u128, seed *% 0x0102_0304_0506_0708 +% 0x1357) << 64) | 0x8000_0001_7fff_fffe },
            .{ .vector = (@as(u128, 0xdead_beef_cafe_babe ^ seed) << 64) | (seed *% 0x9e37_79b9_7f4a_7c15) },
        };
        var ir = [_]exec.ValueSlot{.{ .vector = 0 }};
        var br = [_]exec.ValueSlot{.{ .vector = 0 }};
        var or_ = [_]exec.ValueSlot{.{ .vector = 0 }};
        var ar = [_]exec.ValueSlot{.{ .vector = 0 }};
        var idiag = types.Diagnostic{};
        var bdiag = types.Diagnostic{};
        var odiag = types.Diagnostic{};
        var adiag = types.Diagnostic{};

        try exec.callFuncInstSlots(ii.funcs[0], &args, &ir, &idiag);
        try exec.callFuncInstSlots(bi.funcs[0], &args, &br, &bdiag);
        try exec.callFuncInstSlots(oi.funcs[0], &args, &or_, &odiag);
        try exec.callFuncInstSlots(ai.funcs[0], &args, &ar, &adiag);

        try std.testing.expectEqual(ir[0].vectorBits(), br[0].vectorBits());
        try std.testing.expectEqual(ir[0].vectorBits(), or_[0].vectorBits());
        try std.testing.expectEqual(ir[0].vectorBits(), ar[0].vectorBits());
        try std.testing.expectEqual(ii.mems[0].bytes().len, oi.mems[0].bytes().len);
        try std.testing.expectEqualSlices(u8, ii.mems[0].bytes()[65536..65568], oi.mems[0].bytes()[65536..65568]);
        try std.testing.expectEqualSlices(u8, ii.mems[0].bytes()[65536..65568], ai.mems[0].bytes()[65536..65568]);
        // Every non-leaf SIMD function MUST compile in the AArch64 optimizing tier!
        try std.testing.expectEqual(@as(u32, 4), oi.nativeBaselineStats().optimized_functions);

        // 2. Deterministic x86-64 optimizing tier + ZJSB AOT verification across all 3 x86-64 ABIs!
        const x64_abis = [_]backend_contract.TargetAbi{ .linux_x86_64, .darwin_x86_64, .windows_x86_64 };
        const abi = x64_abis[seed % x64_abis.len];
        const z1 = try aot.compileModule(alloc, mod, .{
            .target_abi = abi,
            .enable_optimize = true,
        });
        defer alloc.free(z1);
        const z2 = try aot.compileModule(alloc, mod, .{
            .target_abi = abi,
            .enable_optimize = true,
        });
        defer alloc.free(z2);
        try std.testing.expectEqualSlices(u8, z1, z2);
    }
}

/// Generate a valid multi-memory + memory64 + shared-atomics + SIMD + tail-call
/// WebAssembly module (#491 / #486 / #488 / #489 / #490 / #1283):
/// - mem0: ordinary 32-bit linear memory (`i32`, 1 page)
/// - mem1: 64-bit linear memory (`memory64`, `i64`, min 1, max 4 pages)
/// - mem2: 32-bit shared linear memory (`threads`, min 1, max 2 pages)
/// - func 0 (`entry`): orchestrates direct `call`, `memory.fill`/`memory.grow`
///   on `mem1`, `v128.store`/`v128.load` on `mem1`, cross-memory `memory.copy`
///   (`mem0` <- `mem2`), and `return_call` to `tail_atomic_acc`
/// - func 1 (`mem64_helper`): `i64.store`/`i64.load` + `v128.store`/`v128.load` on `mem1`
/// - func 2 (`tail_atomic_acc`): recursive `return_call` accumulating via
///   `i32.atomic.rmw.add` + `i32.atomic.rmw.cmpxchg` on `mem2`
fn buildMultiMem64AtomicModule(alloc: std.mem.Allocator, seed: u64) ![]u8 {
    var prng = std.Random.DefaultPrng.init(seed);
    const rng = prng.random();

    var mod = WasmBuf.init(alloc);
    defer mod.deinit();
    try mod.slice(&.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 });

    // Type section:
    //   0: (i32, i64) -> (i64)    (entry)
    //   1: (i64, i64) -> (i64)    (mem64_helper)
    //   2: (i32, i32) -> (i64)    (tail_atomic_acc)
    try mod.section(1, &.{
        3,
        0x60, 2, 0x7f, 0x7e, 1, 0x7e,
        0x60, 2, 0x7e, 0x7e, 1, 0x7e,
        0x60, 2, 0x7f, 0x7f, 1, 0x7e,
    });
    // Function section: 3 functions
    try mod.section(3, &.{ 3, 0, 1, 2 });
    // Memory section: 3 memories
    //   mem0: i32 min=1
    //   mem1: i64 min=1 max=4 (flag=0x05)
    //   mem2: i32 shared min=1 max=2 (flag=0x03)
    try mod.section(5, &.{
        3,
        0x00, 1,
        0x05, 1, 4,
        0x03, 1, 2,
    });

    const fill_byte: i32 = @intCast(1 + (rng.int(u8) & 0x3f));
    const add_step: i32 = @intCast(1 + (rng.int(u8) & 0x1f));
    const tail_iters: i32 = @intCast(2 + (rng.int(u8) & 5));
    const atomic_off: u32 = (@as(u32, rng.int(u8) & 0x0f)) * 4;
    const mem64_off: u32 = 64 + (@as(u32, rng.int(u8) & 0x07)) * 16;

    // Func 1: mem64_helper(addr: i64, val: i64) -> i64
    var b1 = WasmBuf.init(alloc);
    defer b1.deinit();
    try b1.byte(0); // 0 extra locals
    // mem1.i64.store(addr, val)
    try b1.slice(&.{ 0x20, 0, 0x20, 1, 0x37, 0x43, 1, 0 });
    // mem1.v128.store(addr + 16, i64x2.splat(val ^ 0x55))
    try b1.slice(&.{ 0x20, 0, 0x42, 16, 0x7c });
    try b1.slice(&.{ 0x20, 1, 0x42 });
    try b1.sleb64(0x55);
    try b1.byte(0x85); // i64.xor
    try b1.simdOp(0x12); // i64x2.splat
    try b1.simdOp(0x0b); // v128.store
    try b1.slice(&.{ 0x40, 1, 0 });
    // return mem1.i64.load(addr) + i64x2.extract_lane 1 (mem1.v128.load(addr + 16))
    try b1.slice(&.{ 0x20, 0, 0x29, 0x43, 1, 0 });
    try b1.slice(&.{ 0x20, 0, 0x42, 16, 0x7c });
    try b1.simdOp(0x00); // v128.load
    try b1.slice(&.{ 0x40, 1, 0 });
    try b1.simdOp(0x1d); // i64x2.extract_lane
    try b1.byte(1);
    try b1.slice(&.{ 0x7c, 0x0b }); // i64.add; end

    // Func 2: tail_atomic_acc(n: i32, delta: i32) -> i64
    var b2 = WasmBuf.init(alloc);
    defer b2.deinit();
    try b2.byte(0);
    // if (n == 0) return i64.extend_i32_u(mem2.i32.atomic.load(atomic_off))
    try b2.slice(&.{ 0x20, 0, 0x45, 0x04, 0x40 });
    try b2.byte(0x41);
    try b2.sleb32(@intCast(atomic_off));
    try b2.atomicOp(0x10); // i32.atomic.load
    try b2.slice(&.{ 0x42, 2, 0 });
    try b2.slice(&.{ 0xad, 0x0f, 0x0b }); // i64.extend_i32_u; return; end
    // drop mem2.i32.atomic.rmw.add(atomic_off, delta)
    try b2.byte(0x41);
    try b2.sleb32(@intCast(atomic_off));
    try b2.slice(&.{ 0x20, 1 });
    try b2.atomicOp(0x1e); // i32.atomic.rmw.add
    try b2.slice(&.{ 0x42, 2, 0 });
    try b2.byte(0x1a); // drop
    // return_call 2 (n - 1, delta + add_step)
    try b2.slice(&.{ 0x20, 0, 0x41, 1, 0x6b });
    try b2.slice(&.{ 0x20, 1, 0x41 });
    try b2.sleb32(add_step);
    try b2.slice(&.{ 0x6a, 0x12, 2, 0x0b });

    // Func 0: entry(x: i32, y: i64) -> i64
    var b0 = WasmBuf.init(alloc);
    defer b0.deinit();
    try b0.slice(&.{ 1, 1, 0x7e }); // local 2: i64

    // memory.fill(mem1, dst=mem64_off, val=fill_byte, len=32)
    try b0.byte(0x42);
    try b0.sleb64(@intCast(mem64_off));
    try b0.byte(0x41);
    try b0.sleb32(fill_byte);
    try b0.slice(&.{ 0x42, 32, 0xfc, 11, 1 });
    // drop memory.grow(mem1, 1)
    try b0.slice(&.{ 0x42, 1, 0x40, 1, 0x1a });
    // local2 = call mem64_helper(65536 + mem64_off, y)
    try b0.byte(0x42);
    try b0.sleb64(@intCast(65536 + mem64_off));
    try b0.slice(&.{ 0x20, 1, 0x10, 1, 0x21, 2 });
    // mem2.i32.atomic.rmw.cmpxchg(atomic_off, expected=0, repl=x) -> drop
    try b0.byte(0x41);
    try b0.sleb32(@intCast(atomic_off));
    try b0.slice(&.{ 0x41, 0, 0x20, 0 });
    try b0.atomicOp(0x48); // i32.atomic.rmw.cmpxchg
    try b0.slice(&.{ 0x42, 2, 0 });
    try b0.byte(0x1a);
    // cross-memory memory.copy(dst=mem0, src=mem2, dst_off=0, src_off=atomic_off, len=4)
    try b0.slice(&.{ 0x41, 0, 0x41 });
    try b0.sleb32(@intCast(atomic_off));
    try b0.slice(&.{ 0x41, 4, 0xfc, 10, 0, 2 });
    // local2 += i64.extend_i32_u(mem0.i32.load(0)) + call tail_atomic_acc(tail_iters, add_step)
    try b0.slice(&.{ 0x20, 2, 0x41, 0, 0x28, 2, 0, 0xad, 0x7c });
    try b0.byte(0x41);
    try b0.sleb32(tail_iters);
    try b0.byte(0x41);
    try b0.sleb32(add_step);
    try b0.slice(&.{ 0x10, 2, 0x7c, 0x0b });

    var code = WasmBuf.init(alloc);
    defer code.deinit();
    try code.uleb(3);
    try code.emitBody(b0.out.items);
    try code.emitBody(b1.out.items);
    try code.emitBody(b2.out.items);
    try mod.section(10, code.out.items);
    return mod.out.toOwnedSlice(alloc);
}

pub const WasmShrinkReport = struct {
    original_stmts: usize,
    shrunk_stmts: usize,
    attempts: usize,
};

/// Deterministic ddmin-style shrinker for a stack-neutral Wasm statement list
/// wrapped in a validated `(i32) -> (i32)` module (#491 / #1283).
/// Each statement slice has stack effect `[] -> []` (e.g. `local.get 0; ...; local.set 0`),
/// guaranteeing every candidate binary stays 100% decode/validate-clean while
/// minimizing down to the smallest subset that still triggers `predicate`.
pub fn shrinkWasmStatementModule(
    alloc: std.mem.Allocator,
    stmts: []const []const u8,
    ctx: anytype,
    comptime predicate: fn (@TypeOf(ctx), []const u8) bool,
) !struct { wasm_bytes: []u8, report: WasmShrinkReport } {
    const buildFromActive = struct {
        fn build(a: std.mem.Allocator, all: []const []const u8, active: []const bool) ![]u8 {
            var m = WasmBuf.init(a);
            defer m.deinit();
            try m.slice(&.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 });
            try m.section(1, &.{ 1, 0x60, 1, 0x7f, 1, 0x7f });
            try m.section(3, &.{ 1, 0 });
            var body = WasmBuf.init(a);
            defer body.deinit();
            try body.byte(0); // 0 extra locals
            for (all, 0..) |s, idx| {
                if (active[idx]) try body.slice(s);
            }
            try body.slice(&.{ 0x20, 0, 0x0b }); // local.get 0; end
            var code = WasmBuf.init(a);
            defer code.deinit();
            try code.uleb(1);
            try code.emitBody(body.out.items);
            try m.section(10, code.out.items);
            return m.out.toOwnedSlice(a);
        }
    }.build;

    const active = try alloc.alloc(bool, stmts.len);
    defer alloc.free(active);
    @memset(active, true);

    var report = WasmShrinkReport{
        .original_stmts = stmts.len,
        .shrunk_stmts = stmts.len,
        .attempts = 0,
    };

    var active_count = stmts.len;
    var gran: usize = @max(@as(usize, 1), stmts.len / 2);
    while (gran >= 1 and active_count > 0) {
        var changed = false;
        var pos: usize = 0;
        while (pos < stmts.len) {
            // Collect up to `gran` currently active indices starting at `pos`.
            var toggled: [64]usize = undefined;
            var t_len: usize = 0;
            var scan = pos;
            while (scan < stmts.len and t_len < @min(gran, toggled.len)) : (scan += 1) {
                if (active[scan]) {
                    toggled[t_len] = scan;
                    t_len += 1;
                }
            }
            if (t_len == 0) break;
            pos = scan;

            for (toggled[0..t_len]) |idx| active[idx] = false;
            report.attempts += 1;
            const cand = try buildFromActive(alloc, stmts, active);
            defer alloc.free(cand);

            var diag = types.Diagnostic{};
            var valid = false;
            if (decode.decode(alloc, cand, &diag)) |mod| {
                defer decode.destroyModule(alloc, mod);
                if (validate.validate(mod, &diag)) |_| valid = true else |_| {}
            } else |_| {}

            if (valid and predicate(ctx, cand)) {
                active_count -= t_len;
                changed = true;
            } else {
                for (toggled[0..t_len]) |idx| active[idx] = true;
            }
        }
        if (!changed) {
            if (gran == 1) break;
            gran /= 2;
        } else {
            gran = @min(gran, @max(@as(usize, 1), active_count / 2));
        }
    }

    report.shrunk_stmts = active_count;
    return .{
        .wasm_bytes = try buildFromActive(alloc, stmts, active),
        .report = report,
    };
}

test "wasm 4-tier + WasmAotCache shared-RX differential fuzz: 32 seeded multi-memory + memory64 + shared-atomic + tail-call programs (#491 / #490 / #499 / #1283)" {
    if (!baseline.supported) return;
    const host_abi = backend_contract.TargetAbi.host() orelse return;
    const host_features = aot.hostCpuFeatures();
    const alloc = std.testing.allocator;
    const features = types.Features{
        .fixed_width_simd = true,
        .bulk_memory = true,
        .tail_calls = true,
        .threads = true,
        .memory64 = true,
        .multi_memory = true,
    };

    var aot_cache = aot.WasmAotCache.init(alloc, .{ .max_modules = 4, .max_code_bytes = 4 * 1024 * 1024 });
    defer aot_cache.deinit();

    for (0..32) |seed| {
        const bytes = try buildMultiMem64AtomicModule(alloc, 0x1283_0000 + seed);
        defer alloc.free(bytes);

        var diag = types.Diagnostic{};
        const mod = try decode.decodeWithFeatures(alloc, bytes, features, &diag);
        defer decode.destroyModule(alloc, mod);
        try validate.validate(mod, &diag);

        const ii = try exec.instantiate(alloc, mod, .{}, &diag);
        defer exec.destroyInstance(alloc, ii);
        ii.enable_native_baseline = false;

        const bi = try exec.instantiate(alloc, mod, .{}, &diag);
        defer exec.destroyInstance(alloc, bi);
        bi.enable_native_baseline = true;
        bi.enable_native_optimize = false;

        const oi = try exec.instantiate(alloc, mod, .{}, &diag);
        defer exec.destroyInstance(alloc, oi);
        oi.enable_native_baseline = true;
        oi.enable_native_optimize = true;

        // Compile host ZJSB AOT artifact and load into TWO isolated instances via WasmAotCache!
        const zjsb_host = try aot.compileModule(alloc, mod, .{
            .target_abi = host_abi,
            .cpu_features = host_features,
            .enable_optimize = true,
        });
        defer alloc.free(zjsb_host);

        const ai1 = try exec.instantiate(alloc, mod, .{}, &diag);
        defer exec.destroyInstance(alloc, ai1);
        const rep1 = try aot_cache.loadIntoInstance(ai1, zjsb_host, host_features, .{});
        try std.testing.expectEqual(@as(usize, 3), rep1.loaded_functions);

        const ai2 = try exec.instantiate(alloc, mod, .{}, &diag);
        defer exec.destroyInstance(alloc, ai2);
        const rep2 = try aot_cache.loadIntoInstance(ai2, zjsb_host, host_features, .{});
        try std.testing.expectEqual(@as(usize, 3), rep2.loaded_functions);

        const x_in: u64 = @intCast(11 + seed * 3);
        const y_in: u64 = 0x0102_0304_0506_0708 ^ (seed *% 0x9e37_79b9);
        var ir = [_]u64{0};
        var br = [_]u64{0};
        var or_ = [_]u64{0};
        var ar1 = [_]u64{0};
        var ar2 = [_]u64{0};

        try exec.invoke(ii, 0, &.{ x_in, y_in }, &ir, &diag);
        try exec.invoke(bi, 0, &.{ x_in, y_in }, &br, &diag);
        try exec.invoke(oi, 0, &.{ x_in, y_in }, &or_, &diag);
        try exec.invoke(ai1, 0, &.{ x_in, y_in }, &ar1, &diag);
        try exec.invoke(ai2, 0, &.{ x_in, y_in }, &ar2, &diag);

        try std.testing.expectEqual(ir[0], br[0]);
        try std.testing.expectEqual(ir[0], or_[0]);
        try std.testing.expectEqual(ir[0], ar1[0]);
        try std.testing.expectEqual(ir[0], ar2[0]);

        // Bit-exact comparison of ALL THREE memories across interpreter, optimizer, and both shared-RX AOT instances!
        for (0..3) |m_idx| {
            const im = ii.mems[m_idx].bytes();
            const om = oi.mems[m_idx].bytes();
            const am1 = ai1.mems[m_idx].bytes();
            const am2 = ai2.mems[m_idx].bytes();
            try std.testing.expectEqual(im.len, om.len);
            try std.testing.expectEqual(im.len, am1.len);
            try std.testing.expectEqual(im.len, am2.len);
            const check_head = @min(@as(usize, 256), im.len);
            try std.testing.expectEqualSlices(u8, im[0..check_head], om[0..check_head]);
            try std.testing.expectEqualSlices(u8, im[0..check_head], am1[0..check_head]);
            try std.testing.expectEqualSlices(u8, im[0..check_head], am2[0..check_head]);
        }

        // Deterministic x86-64 3-ABI AOT compilation check.
        const x64_abis = [_]backend_contract.TargetAbi{ .linux_x86_64, .darwin_x86_64, .windows_x86_64 };
        const abi = x64_abis[seed % x64_abis.len];
        const z1 = try aot.compileModule(alloc, mod, .{ .target_abi = abi, .enable_optimize = true });
        defer alloc.free(z1);
        const z2 = try aot.compileModule(alloc, mod, .{ .target_abi = abi, .enable_optimize = true });
        defer alloc.free(z2);
        try std.testing.expectEqualSlices(u8, z1, z2);
    }

    // Confirm WasmAotCache served at least 32 cache hits (second instance on every seed) and stayed bounded!
    const cst = aot_cache.stats();
    try std.testing.expect(cst.hits >= 32);
    try std.testing.expect(cst.current_modules <= 4);
}

test "wasm fuzz: deterministic Wasm statement-list shrinker minimizes failing reproducer (#491 / #1283)" {
    const alloc = std.testing.allocator;

    // 10 stack-neutral statements (`local.get 0; i32.const K; <op>; local.set 0`);
    // only statement #6 uses `i32.mul` (0x6c).
    const stmts = [_][]const u8{
        &.{ 0x20, 0, 0x41, 1, 0x6a, 0x21, 0 }, // x += 1
        &.{ 0x20, 0, 0x41, 2, 0x6b, 0x21, 0 }, // x -= 2
        &.{ 0x20, 0, 0x41, 3, 0x73, 0x21, 0 }, // x ^= 3
        &.{ 0x20, 0, 0x41, 4, 0x6a, 0x21, 0 }, // x += 4
        &.{ 0x20, 0, 0x41, 5, 0x6b, 0x21, 0 }, // x -= 5
        &.{ 0x20, 0, 0x41, 6, 0x73, 0x21, 0 }, // x ^= 6
        &.{ 0x20, 0, 0x41, 7, 0x6c, 0x21, 0 }, // x *= 7 (target trigger!)
        &.{ 0x20, 0, 0x41, 8, 0x6a, 0x21, 0 }, // x += 8
        &.{ 0x20, 0, 0x41, 9, 0x6b, 0x21, 0 }, // x -= 9
        &.{ 0x20, 0, 0x41, 10, 0x73, 0x21, 0 }, // x ^= 10
    };

    const Pred = struct {
        alloc: std.mem.Allocator,
        fn triggersOnMul(self: @This(), wasm_bytes: []const u8) bool {
            var diag = types.Diagnostic{};
            const mod = decode.decode(self.alloc, wasm_bytes, &diag) catch return false;
            defer decode.destroyModule(self.alloc, mod);
            for (mod.code[0].instrs) |instr| {
                if (instr.op == .i32_mul) return true;
            }
            return false;
        }
    };

    const res = try shrinkWasmStatementModule(alloc, &stmts, Pred{ .alloc = alloc }, Pred.triggersOnMul);
    defer alloc.free(res.wasm_bytes);

    try std.testing.expectEqual(@as(usize, 10), res.report.original_stmts);
    try std.testing.expectEqual(@as(usize, 1), res.report.shrunk_stmts);
    try std.testing.expect(Pred.triggersOnMul(.{ .alloc = alloc }, res.wasm_bytes));

    // Final shrunk Wasm binary must decode, validate, and execute cleanly (`5 * 7 == 35`).
    var diag = types.Diagnostic{};
    const mod = try decode.decode(alloc, res.wasm_bytes, &diag);
    defer decode.destroyModule(alloc, mod);
    try validate.validate(mod, &diag);
    const inst = try exec.instantiate(alloc, mod, .{}, &diag);
    defer exec.destroyInstance(alloc, inst);
    var out = [_]u64{0};
    try exec.invoke(inst, 0, &.{5}, &out, &diag);
    try std.testing.expectEqual(@as(u64, 35), out[0]);
}
