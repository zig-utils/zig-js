//! Deterministic seeded JS bytecode generator and optimizer-pipeline semantic
//! differential fuzzer (#491 / #469 / #468 / #470 / #472 / #461 / #1244).
//!
//! Generates structurally diverse, stack-balanced `bc.Chunk` programs across
//! four families (arithmetic/diamonds/throw, counted single & nested loops with
//! LICM/IV/BCE, scalar-replaceable & escaping object/array literals, and
//! try/catch + multi-entry control flow), runs every generated program through
//! ALL SEVEN optimizer analyses and independent verifiers:
//!   1. `optimizer.build` + `Plan.verify(.function)`
//!   2. `representation.analyze` + `RepresentationPlan.verify`
//!   3. `escape_analysis.analyze` + `EscapePlan.verify`
//!   4. `scalar_replacement.analyze` + `ScalarReplacementPlan.verify`
//!   5. `bounds_check.analyze` + `BoundsCheckPlan.verify`
//!   6. `licm.analyze` + `LicmPlan.verify`
//!   7. `cost_model.analyze` + `CostLayoutPlan.verify` (AArch64 & x86-64)
//!
//! Also runs a deterministic reference bytecode stack-machine evaluator to
//! differentially verify runtime semantic equivalence for forwarded loads,
//! eliminated bounds checks, and strength-reduced affine IV accumulators.

const std = @import("std");
const optimizer = @import("optimizer.zig");
const representation = @import("representation.zig");
const escape_analysis = @import("escape_analysis.zig");
const scalar_replacement = @import("scalar_replacement.zig");
const bounds_check = @import("bounds_check.zig");
const licm = @import("licm.zig");
const load_store_forwarding = @import("load_store_forwarding.zig");
const cost_model = @import("cost_model.zig");
const regalloc = @import("regalloc.zig");
const inlining = @import("inlining.zig");
const bytecode_superops = @import("../bytecode_superops.zig");
const bc = @import("../bytecode.zig");
const RuntimeValue = @import("../value.zig").Value;

pub const ProgramFamily = enum(u8) {
    diamond_arith_throw = 0,
    counted_loop_bce_licm = 1,
    nested_loop_licm = 2,
    object_array_sra = 3,
    try_catch_and_multi_entry = 4,
};

pub const FuzzSummary = struct {
    programs_tested: u32 = 0,
    verifications_passed: u32 = 0,
    differential_execs_checked: u32 = 0,
    total_constants_folded: u32 = 0,
    total_gvn_eliminated: u32 = 0,
    total_gc_roots_elided: u32 = 0,
    total_allocs_eliminated: u32 = 0,
    total_loads_forwarded: u32 = 0,
    total_bounds_checks_eliminated: u32 = 0,
    total_licm_ops_hoisted: u32 = 0,
    total_licm_guards_hoisted: u32 = 0,
    total_strength_reductions: u32 = 0,
    total_lsf_forwarded: u32 = 0,
    total_lsf_guards_eliminated: u32 = 0,
    total_ra_intervals: u32 = 0,
    total_ra_safepoints: u32 = 0,
    total_ra_edge_moves: u32 = 0,
    total_superops_matched: u32 = 0,
    total_superop_diff_checks: u32 = 0,
    total_inlining_summaries: u32 = 0,
    total_inlining_plans_verified: u32 = 0,
};

fn emitStorePop(chunk: *bc.Chunk, slot: u32) !void {
    _ = try chunk.emit(.store_local, slot);
    _ = try chunk.emit(.pop, 0);
}

/// Generate a valid, stack-balanced `bc.Chunk` from `seed` and `family`.
pub fn generateChunk(
    arena: std.mem.Allocator,
    seed: u64,
    family: ProgramFamily,
) !bc.Chunk {
    var prng = std.Random.DefaultPrng.init(seed);
    const rng = prng.random();

    switch (family) {
        .diamond_arith_throw => {
            // function(a, b, cond) with arithmetic chains, GVN pairs, diamond branch, optional throw.
            var chunk = bc.Chunk.init(arena);
            chunk.param_count = 3; // 0: a, 1: b, 2: cond
            chunk.local_count = 6; // 3: pa, 4: pb, 5: res
            const k1: f64 = @floatFromInt(rng.intRangeAtMost(i32, 1, 15));
            const k2: f64 = @floatFromInt(rng.intRangeAtMost(i32, 1, 15));
            const c1 = try chunk.addConst(RuntimeValue.num(k1));
            const c2 = try chunk.addConst(RuntimeValue.num(k2));

            // pa = a - k1, pb = b - k2 (known numeric primitives)
            _ = try chunk.emit(.load_local, 0);
            _ = try chunk.emit(.load_const, c1);
            _ = try chunk.emit(.sub, 0);
            try emitStorePop(&chunk, 3);
            _ = try chunk.emit(.load_local, 1);
            _ = try chunk.emit(.load_const, c2);
            _ = try chunk.emit(.sub, 0);
            try emitStorePop(&chunk, 4);

            // Common subexpression `pa * pb` twice for GVN + constant fold `k1 + k2`.
            _ = try chunk.emit(.load_local, 3);
            _ = try chunk.emit(.load_local, 4);
            _ = try chunk.emit(.mul, 0);
            _ = try chunk.emit(.load_local, 3);
            _ = try chunk.emit(.load_local, 4);
            _ = try chunk.emit(.mul, 0);
            _ = try chunk.emit(.add, 0);
            _ = try chunk.emit(.load_const, c1);
            _ = try chunk.emit(.load_const, c2);
            _ = try chunk.emit(.add, 0);
            _ = try chunk.emit(.add, 0);
            try emitStorePop(&chunk, 5);

            _ = try chunk.emit(.load_local, 2);
            const else_jmp = try chunk.emit(.jump_if_false, 0);
            if (rng.boolean()) {
                // Cold throw arm
                _ = try chunk.emit(.load_const, c1);
                _ = try chunk.emit(.throw_op, 0);
            } else {
                _ = try chunk.emit(.load_local, 5);
                _ = try chunk.emit(.load_const, c1);
                _ = try chunk.emit(.add, 0);
                try emitStorePop(&chunk, 5);
            }
            const end_jmp = try chunk.emit(.jump, 0);
            chunk.patchToHere(else_jmp);
            // Cross-block common subexpression `pa * pb` dominated by block 0 -> triggers dominator-tree GVN!
            _ = try chunk.emit(.load_local, 5);
            _ = try chunk.emit(.load_local, 3);
            _ = try chunk.emit(.load_local, 4);
            _ = try chunk.emit(.mul, 0);
            _ = try chunk.emit(.sub, 0);
            try emitStorePop(&chunk, 5);

            chunk.patchToHere(end_jmp);
            _ = try chunk.emit(.load_local, 5);
            _ = try chunk.emit(.ret, 0);
            return chunk;
        },

        .counted_loop_bce_licm => {
            // function(arr, rawBase, fn) covering all 6 loop sub-variants uniformly:
            // clean ascending .length guard-hoist, ascending BCE, countdown BCE, and tainted controls.
            const mode = rng.intRangeAtMost(u8, 0, 5);
            const countdown = (mode == 2 or mode == 5);
            const tainted = (mode == 4 or mode == 5);
            const read_elem = (mode == 1 or mode == 2 or mode == 4);
            const stride_val: i32 = switch (rng.intRangeAtMost(u8, 0, 3)) {
                0 => 2,
                1 => 4,
                2 => 8,
                else => 16,
            };
            const step_val: i32 = if (countdown) -1 else 1;

            var chunk = bc.Chunk.init(arena);
            chunk.param_count = 3; // 0: arr, 1: rawBase, 2: fn
            chunk.local_count = 7; // 3: i, 4: sum, 5: base, 6: inv
            const c0 = try chunk.addConst(RuntimeValue.num(0));
            const c1 = try chunk.addConst(RuntimeValue.num(1));
            const c_stride = try chunk.addConst(RuntimeValue.num(@floatFromInt(stride_val)));
            const nlen = try chunk.addName("length");

            _ = try chunk.emit(.load_local, 1);
            _ = try chunk.emit(.load_const, c0);
            _ = try chunk.emit(.sub, 0);
            try emitStorePop(&chunk, 5); // base (numeric)
            _ = try chunk.emit(.load_local, 5);
            _ = try chunk.emit(.load_const, c1);
            _ = try chunk.emit(.add, 0);
            try emitStorePop(&chunk, 6); // inv (numeric)
            _ = try chunk.emit(.load_const, c0);
            try emitStorePop(&chunk, 4); // sum = 0

            if (countdown) {
                _ = try chunk.emit(.load_local, 0);
                _ = try chunk.emit(.get_prop, nlen);
                _ = try chunk.emit(.load_const, c1);
                _ = try chunk.emit(.sub, 0);
                try emitStorePop(&chunk, 3); // i = arr.length - 1
            } else {
                _ = try chunk.emit(.load_const, c0);
                try emitStorePop(&chunk, 3); // i = 0
            }

            const hdr = chunk.code.items.len;
            if (countdown) {
                _ = try chunk.emit(.load_local, 3);
                _ = try chunk.emit(.load_const, c0);
                _ = try chunk.emit(.ge, 0);
            } else {
                _ = try chunk.emit(.load_local, 3);
                _ = try chunk.emit(.load_local, 0);
                _ = try chunk.emit(.get_prop, nlen);
                _ = try chunk.emit(.lt, 0);
            }
            const exit_jmp = try chunk.emit(.jump_if_false, 0);

            // Body: sum += [arr[i] +] (i * stride + base) + (base * inv)
            _ = try chunk.emit(.load_local, 4);
            if (read_elem) {
                _ = try chunk.emit(.load_local, 0);
                _ = try chunk.emit(.load_local, 3);
                _ = try chunk.emit(.get_index, 0);
                _ = try chunk.emit(.add, 0);
            }
            _ = try chunk.emit(.load_local, 3);
            _ = try chunk.emit(.load_const, c_stride);
            _ = try chunk.emit(.mul, 0);
            _ = try chunk.emit(.load_local, 5);
            _ = try chunk.emit(.add, 0);
            _ = try chunk.emit(.add, 0);
            _ = try chunk.emit(.load_local, 5);
            _ = try chunk.emit(.load_local, 6);
            _ = try chunk.emit(.mul, 0); // pure loop invariant
            _ = try chunk.emit(.add, 0);
            try emitStorePop(&chunk, 4);

            if (tainted) {
                _ = try chunk.emit(.load_local, 2);
                _ = try chunk.emit(.call, 0);
                _ = try chunk.emit(.pop, 0);
            }

            _ = try chunk.emit(.load_local, 3);
            _ = try chunk.emit(.load_const, c1);
            if (step_val > 0) {
                _ = try chunk.emit(.add, 0);
            } else {
                _ = try chunk.emit(.sub, 0);
            }
            try emitStorePop(&chunk, 3);
            _ = try chunk.emit(.jump, @intCast(hdr));

            chunk.patchToHere(exit_jmp);
            _ = try chunk.emit(.load_local, 4);
            _ = try chunk.emit(.ret, 0);
            return chunk;
        },

        .nested_loop_licm => {
            var chunk = bc.Chunk.init(arena);
            chunk.param_count = 4; // 0: n, 1: m, 2: a, 3: b
            chunk.local_count = 9; // 4: i, 5: j, 6: sum, 7: pa, 8: pb
            const c0 = try chunk.addConst(RuntimeValue.num(0));
            const c1 = try chunk.addConst(RuntimeValue.num(1));
            const ck = try chunk.addConst(RuntimeValue.num(@floatFromInt(rng.intRangeAtMost(i32, 2, 11))));

            _ = try chunk.emit(.load_const, c0);
            try emitStorePop(&chunk, 4);
            _ = try chunk.emit(.load_const, c0);
            try emitStorePop(&chunk, 6);
            _ = try chunk.emit(.load_local, 2);
            _ = try chunk.emit(.load_const, ck);
            _ = try chunk.emit(.sub, 0);
            try emitStorePop(&chunk, 7);
            _ = try chunk.emit(.load_local, 3);
            _ = try chunk.emit(.load_const, c1);
            _ = try chunk.emit(.sub, 0);
            try emitStorePop(&chunk, 8);

            const outer_hdr = chunk.code.items.len;
            _ = try chunk.emit(.load_local, 4);
            _ = try chunk.emit(.load_local, 0);
            _ = try chunk.emit(.lt, 0);
            const outer_exit = try chunk.emit(.jump_if_false, 0);

            _ = try chunk.emit(.load_const, c0);
            try emitStorePop(&chunk, 5);

            const inner_hdr = chunk.code.items.len;
            _ = try chunk.emit(.load_local, 5);
            _ = try chunk.emit(.load_local, 1);
            _ = try chunk.emit(.lt, 0);
            const inner_exit = try chunk.emit(.jump_if_false, 0);

            // Inner invariant chain: (pa * pb) + ck
            _ = try chunk.emit(.load_local, 6);
            _ = try chunk.emit(.load_local, 7);
            _ = try chunk.emit(.load_local, 8);
            _ = try chunk.emit(.mul, 0);
            _ = try chunk.emit(.load_const, ck);
            _ = try chunk.emit(.add, 0);
            _ = try chunk.emit(.add, 0);
            try emitStorePop(&chunk, 6);

            _ = try chunk.emit(.load_local, 5);
            _ = try chunk.emit(.load_const, c1);
            _ = try chunk.emit(.add, 0);
            try emitStorePop(&chunk, 5);
            _ = try chunk.emit(.jump, @intCast(inner_hdr));

            chunk.patchToHere(inner_exit);
            _ = try chunk.emit(.load_local, 4);
            _ = try chunk.emit(.load_const, c1);
            _ = try chunk.emit(.add, 0);
            try emitStorePop(&chunk, 4);
            _ = try chunk.emit(.jump, @intCast(outer_hdr));

            chunk.patchToHere(outer_exit);
            _ = try chunk.emit(.load_local, 6);
            _ = try chunk.emit(.ret, 0);
            return chunk;
        },

        .object_array_sra => {
            const variant = rng.intRangeAtMost(u8, 0, 3);
            var chunk = bc.Chunk.init(arena);
            chunk.param_count = 2; // 0: a, 1: b
            chunk.local_count = 4; // 2: container, 3: tmp
            const c0 = try chunk.addConst(RuntimeValue.num(0));
            const c1 = try chunk.addConst(RuntimeValue.num(1));
            const c_upd = try chunk.addConst(RuntimeValue.num(@floatFromInt(rng.intRangeAtMost(i32, 10, 99))));
            const nx = try chunk.addName("x");
            const ny = try chunk.addName("y");
            const nlen = try chunk.addName("length");
            const nproto = try chunk.addName("__proto__");

            if (variant == 0) {
                // Non-escaping object literal with init, read, update, read!
                _ = try chunk.emit(.new_object, 0);
                _ = try chunk.emit(.load_local, 0);
                _ = try chunk.emit(.init_prop, nx);
                _ = try chunk.emit(.load_local, 1);
                _ = try chunk.emit(.init_prop, ny);
                try emitStorePop(&chunk, 2);

                _ = try chunk.emit(.load_local, 2);
                _ = try chunk.emit(.get_prop, nx);
                try emitStorePop(&chunk, 3);

                _ = try chunk.emit(.load_local, 2);
                _ = try chunk.emit(.load_const, c_upd);
                _ = try chunk.emit(.set_prop, nx);
                _ = try chunk.emit(.pop, 0);

                _ = try chunk.emit(.load_local, 3);
                _ = try chunk.emit(.load_local, 2);
                _ = try chunk.emit(.get_prop, nx);
                _ = try chunk.emit(.add, 0);
                _ = try chunk.emit(.load_local, 2);
                _ = try chunk.emit(.get_prop, ny);
                _ = try chunk.emit(.add, 0);
                _ = try chunk.emit(.ret, 0);
            } else if (variant == 1) {
                // Non-escaping array literal with append, set_index, get_index, .length!
                _ = try chunk.emit(.new_array, 0);
                _ = try chunk.emit(.load_local, 0);
                _ = try chunk.emit(.array_append, 0);
                _ = try chunk.emit(.load_local, 1);
                _ = try chunk.emit(.array_append, 0);
                try emitStorePop(&chunk, 2);

                _ = try chunk.emit(.load_local, 2);
                _ = try chunk.emit(.load_const, c0);
                _ = try chunk.emit(.load_const, c_upd);
                _ = try chunk.emit(.set_index, 0);
                _ = try chunk.emit(.pop, 0);

                _ = try chunk.emit(.load_local, 2);
                _ = try chunk.emit(.load_const, c0);
                _ = try chunk.emit(.get_index, 0);
                _ = try chunk.emit(.load_local, 2);
                _ = try chunk.emit(.load_const, c1);
                _ = try chunk.emit(.get_index, 0);
                _ = try chunk.emit(.add, 0);
                _ = try chunk.emit(.load_local, 2);
                _ = try chunk.emit(.get_prop, nlen);
                _ = try chunk.emit(.add, 0);
                _ = try chunk.emit(.ret, 0);
            } else if (variant == 2) {
                // Hostile `__proto__` object (must fail closed!)
                _ = try chunk.emit(.new_object, 0);
                _ = try chunk.emit(.load_local, 0);
                _ = try chunk.emit(.init_prop, nproto);
                try emitStorePop(&chunk, 2);
                _ = try chunk.emit(.load_local, 2);
                _ = try chunk.emit(.get_prop, nproto);
                _ = try chunk.emit(.ret, 0);
            } else {
                // Escaping returned object (must fail closed!)
                _ = try chunk.emit(.new_object, 0);
                _ = try chunk.emit(.load_local, 0);
                _ = try chunk.emit(.init_prop, nx);
                try emitStorePop(&chunk, 2);
                _ = try chunk.emit(.load_local, 2);
                _ = try chunk.emit(.ret, 0);
            }
            return chunk;
        },

        .try_catch_and_multi_entry => {
            var chunk = bc.Chunk.init(arena);
            chunk.param_count = 3; // 0: cond, 1: n, 2: fn
            chunk.local_count = 5; // 3: i, 4: acc
            const c0 = try chunk.addConst(RuntimeValue.num(0));
            const c1 = try chunk.addConst(RuntimeValue.num(1));
            const c7 = try chunk.addConst(RuntimeValue.num(7));

            if (rng.boolean()) {
                // Try/catch around a call
                const push_h = try chunk.emitAB(.push_handler, 0, optimizer.Block.none);
                _ = try chunk.emit(.load_local, 2);
                _ = try chunk.emit(.call, 0);
                _ = try chunk.emit(.pop_handler, 0);
                _ = try chunk.emit(.ret, 0);

                const catch_pc: u32 = @intCast(chunk.code.items.len);
                chunk.code.items[push_h].a = catch_pc;
                _ = try chunk.emit(.pop, 0); // discard caught exception
                _ = try chunk.emit(.load_const, c7);
                _ = try chunk.emit(.ret, 0);
            } else {
                // Multi-entry loop header (no unique preheader -> LICM must fail closed!)
                _ = try chunk.emit(.load_const, c0);
                try emitStorePop(&chunk, 4);
                _ = try chunk.emit(.load_local, 0);
                const else_j = try chunk.emit(.jump_if_false, 0);
                _ = try chunk.emit(.load_const, c0);
                try emitStorePop(&chunk, 3);
                const to_hdr = try chunk.emit(.jump, 0);
                chunk.patchToHere(else_j);
                _ = try chunk.emit(.load_const, c1);
                try emitStorePop(&chunk, 3);

                chunk.patchToHere(to_hdr);
                const hdr = chunk.code.items.len;
                _ = try chunk.emit(.load_local, 3);
                _ = try chunk.emit(.load_local, 1);
                _ = try chunk.emit(.lt, 0);
                const exit_j = try chunk.emit(.jump_if_false, 0);

                _ = try chunk.emit(.load_local, 4);
                _ = try chunk.emit(.load_local, 3);
                _ = try chunk.emit(.add, 0);
                try emitStorePop(&chunk, 4);
                _ = try chunk.emit(.load_local, 3);
                _ = try chunk.emit(.load_const, c1);
                _ = try chunk.emit(.add, 0);
                try emitStorePop(&chunk, 3);
                _ = try chunk.emit(.jump, @intCast(hdr));

                chunk.patchToHere(exit_j);
                _ = try chunk.emit(.load_local, 4);
                _ = try chunk.emit(.ret, 0);
            }
            return chunk;
        },
    }
}

/// Minimal deterministic stack-machine reference evaluator for differential
/// verification of SRA forwarded loads, BCE in-bounds proofs, and LICM affine
/// strength reductions on numeric/object/array bytecode programs.
const RefEval = struct {
    const Obj = struct {
        props: std.AutoHashMapUnmanaged(u32, Val) = .empty,
    };
    const Arr = struct {
        elems: std.ArrayListUnmanaged(Val) = .empty,
    };
    const Val = union(enum) {
        num: f64,
        boolean: bool,
        undef,
        obj: usize,
        arr: usize,

        fn asNum(self: Val) f64 {
            return switch (self) {
                .num => |n| n,
                .boolean => |b| if (b) 1.0 else 0.0,
                else => std.math.nan(f64),
            };
        }
        fn truthy(self: Val) bool {
            return switch (self) {
                .num => |n| n != 0.0 and !std.math.isNan(n),
                .boolean => |b| b,
                .undef => false,
                .obj, .arr => true,
            };
        }
        fn bitsEqual(a: Val, b: Val) bool {
            if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
            return switch (a) {
                .num => |x| @as(u64, @bitCast(x)) == @as(u64, @bitCast(b.num)),
                .boolean => |x| x == b.boolean,
                .undef => true,
                .obj => |x| x == b.obj,
                .arr => |x| x == b.arr,
            };
        }
    };

    /// Execute `chunk` while differentially asserting:
    /// - Every `bounds_check` eliminated `get_index` executes strictly in-bounds (`0 <= idx < arr.len`).
    /// - Every `scalar_replacement` `array_length_const` matches runtime `arr.elems.len`.
    /// - Every `licm` `AffineStrengthReduction` (`iv * stride + base`) matches a running
    ///   strength-reduced accumulator (`acc = init_iv * stride + base; acc += delta_per_iter`).
    fn runAndVerify(
        allocator: std.mem.Allocator,
        chunk: *const bc.Chunk,
        plan: *const optimizer.Plan,
        sra: *const scalar_replacement.ScalarReplacementPlan,
        bce: *const bounds_check.BoundsCheckPlan,
        licm_plan: *const licm.LicmPlan,
        initial_locals: []const Val,
        initial_arr_elems: []const f64,
    ) !Val {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const a = arena.allocator();

        var objs: std.ArrayListUnmanaged(Obj) = .empty;
        var arrs: std.ArrayListUnmanaged(Arr) = .empty;

        // Pre-populate array 0 if requested.
        var arr0 = Arr{};
        for (initial_arr_elems) |e| try arr0.elems.append(a, .{ .num = e });
        try arrs.append(a, arr0);

        const locals = try a.alloc(Val, @max(chunk.local_count, initial_locals.len));
        @memset(locals, .undef);
        for (initial_locals, 0..) |v, i| locals[i] = v;

        var stack: std.ArrayListUnmanaged(Val) = .empty;

        // Map `pc -> eliminated bounds check` & `pc -> array_length_const` & `pc -> strength reduction`.
        const n_code = chunk.code.items.len;
        const bce_elim_pc = try a.alloc(bool, n_code);
        @memset(bce_elim_pc, false);
        for (bce.accesses) |acc| {
            if (acc.status.isEliminated()) {
                const origin = plan.graph.nodes[acc.node_id].origin;
                if (origin < n_code) bce_elim_pc[origin] = true;
            }
        }

        const len_const_pc = try a.alloc(?u32, n_code);
        @memset(len_const_pc, null);
        for (sra.forwarded_loads) |fl| {
            if (fl.kind == .array_length_const) {
                const origin = plan.graph.nodes[fl.load_node].origin;
                if (origin < n_code) len_const_pc[origin] = fl.const_length;
            }
        }

        // Track strength-reduction running accumulator per `sr.target_node` PC!
        const SrTracker = struct {
            initialized: bool = false,
            expected: f64 = 0,
            delta: f64 = 0,
        };
        const sr_trackers = try a.alloc(?SrTracker, n_code);
        @memset(sr_trackers, null);
        for (licm_plan.strength_reductions) |sr| {
            const origin = plan.graph.nodes[sr.target_node].origin;
            if (origin < n_code) {
                sr_trackers[origin] = .{ .delta = @floatFromInt(sr.delta_per_iter) };
            }
        }

        var pc: usize = 0;
        var steps: usize = 0;
        while (pc < n_code and steps < 50_000) : (steps += 1) {
            const inst = chunk.code.items[pc];
            switch (inst.op) {
                .load_const => {
                    const rv = chunk.consts.items[inst.a];
                    const v: Val = if (rv.isNumber()) .{ .num = rv.asNum() } else if (rv.isBoolean()) .{ .boolean = rv.asBool() } else .undef;
                    try stack.append(a, v);
                    pc += 1;
                },
                .load_local => {
                    try stack.append(a, locals[inst.a]);
                    pc += 1;
                },
                .store_local => {
                    locals[inst.a] = stack.items[stack.items.len - 1];
                    pc += 1;
                },
                .pop => {
                    _ = stack.pop();
                    pc += 1;
                },
                .add => {
                    const rhs = stack.pop().?;
                    const lhs = stack.pop().?;
                    const res = lhs.asNum() + rhs.asNum();
                    if (sr_trackers[pc]) |*tr| {
                        if (!tr.initialized) {
                            tr.expected = res;
                            tr.initialized = true;
                        } else {
                            tr.expected += tr.delta;
                            if (@as(u64, @bitCast(tr.expected)) != @as(u64, @bitCast(res)))
                                return error.StrengthReductionMismatch;
                        }
                    }
                    try stack.append(a, .{ .num = res });
                    pc += 1;
                },
                .sub => {
                    const rhs = stack.pop().?;
                    const lhs = stack.pop().?;
                    const res = lhs.asNum() - rhs.asNum();
                    try stack.append(a, .{ .num = res });
                    pc += 1;
                },
                .mul => {
                    const rhs = stack.pop().?;
                    const lhs = stack.pop().?;
                    const res = lhs.asNum() * rhs.asNum();
                    if (sr_trackers[pc]) |*tr| {
                        if (!tr.initialized) {
                            tr.expected = res;
                            tr.initialized = true;
                        } else {
                            tr.expected += tr.delta;
                            if (@as(u64, @bitCast(tr.expected)) != @as(u64, @bitCast(res)))
                                return error.StrengthReductionMismatch;
                        }
                    }
                    try stack.append(a, .{ .num = res });
                    pc += 1;
                },
                .lt => {
                    const rhs = stack.pop().?;
                    const lhs = stack.pop().?;
                    try stack.append(a, .{ .boolean = lhs.asNum() < rhs.asNum() });
                    pc += 1;
                },
                .ge => {
                    const rhs = stack.pop().?;
                    const lhs = stack.pop().?;
                    try stack.append(a, .{ .boolean = lhs.asNum() >= rhs.asNum() });
                    pc += 1;
                },
                .jump => {
                    pc = inst.a;
                },
                .jump_if_false => {
                    const cond = stack.pop().?;
                    if (!cond.truthy()) pc = inst.a else pc += 1;
                },
                .new_object => {
                    const oid = objs.items.len;
                    try objs.append(a, .{});
                    try stack.append(a, .{ .obj = oid });
                    pc += 1;
                },
                .init_prop => {
                    const val = stack.pop().?;
                    const recv = stack.items[stack.items.len - 1];
                    try objs.items[recv.obj].props.put(a, inst.a, val);
                    pc += 1;
                },
                .set_prop => {
                    const val = stack.pop().?;
                    const recv = stack.pop().?;
                    try objs.items[recv.obj].props.put(a, inst.a, val);
                    try stack.append(a, val);
                    pc += 1;
                },
                .get_prop => {
                    const recv = stack.pop().?;
                    const name = chunk.names.items[inst.a];
                    switch (recv) {
                        .obj => |oid| {
                            const v = objs.items[oid].props.get(inst.a) orelse .undef;
                            try stack.append(a, v);
                        },
                        .arr => |aid| {
                            if (std.mem.eql(u8, name, "length")) {
                                const actual_len: u32 = @intCast(arrs.items[aid].elems.items.len);
                                if (len_const_pc[pc]) |expected_len| {
                                    if (actual_len != expected_len) return error.SraLengthMismatch;
                                }
                                try stack.append(a, .{ .num = @floatFromInt(actual_len) });
                            } else {
                                try stack.append(a, .undef);
                            }
                        },
                        else => try stack.append(a, .undef),
                    }
                    pc += 1;
                },
                .new_array => {
                    const aid = arrs.items.len;
                    try arrs.append(a, .{});
                    try stack.append(a, .{ .arr = aid });
                    pc += 1;
                },
                .array_append => {
                    const val = stack.pop().?;
                    const recv = stack.items[stack.items.len - 1];
                    try arrs.items[recv.arr].elems.append(a, val);
                    pc += 1;
                },
                .get_index => {
                    const idx_v = stack.pop().?;
                    const recv = stack.pop().?;
                    const idx_f = idx_v.asNum();
                    const arr = &arrs.items[recv.arr];
                    const in_bounds = std.math.isFinite(idx_f) and @trunc(idx_f) == idx_f and
                        idx_f >= 0 and idx_f < @as(f64, @floatFromInt(arr.elems.items.len));
                    if (bce_elim_pc[pc] and !in_bounds) return error.BceEliminatedOobAccess;
                    const v: Val = if (in_bounds) arr.elems.items[@intFromFloat(idx_f)] else .undef;
                    try stack.append(a, v);
                    pc += 1;
                },
                .set_index => {
                    const val = stack.pop().?;
                    const idx_v = stack.pop().?;
                    const recv = stack.pop().?;
                    const idx_f = idx_v.asNum();
                    const arr = &arrs.items[recv.arr];
                    const in_bounds = std.math.isFinite(idx_f) and @trunc(idx_f) == idx_f and
                        idx_f >= 0 and idx_f < @as(f64, @floatFromInt(arr.elems.items.len));
                    if (bce_elim_pc[pc] and !in_bounds) return error.BceEliminatedOobAccess;
                    if (in_bounds) arr.elems.items[@intFromFloat(idx_f)] = val;
                    try stack.append(a, val);
                    pc += 1;
                },
                .ret => return stack.pop().?,
                .ret_undef => return .undef,
                .call => {
                    // Simulated opaque no-op call for tainted-loop execution
                    _ = stack.pop();
                    try stack.append(a, .undef);
                    pc += 1;
                },
                .throw_op => return .undef,
                else => return .undef,
            }
        }
        return .undef;
    }
};

/// Run a deterministic seeded sweep across all five program families,
/// verifying all seven optimizer passes + reference differential execution.
pub fn runSeededSweep(allocator: std.mem.Allocator, base_seed: u64, iterations: u32) !FuzzSummary {
    var summary: FuzzSummary = .{};
    const families = [_]ProgramFamily{
        .diamond_arith_throw,
        .counted_loop_bce_licm,
        .nested_loop_licm,
        .object_array_sra,
        .try_catch_and_multi_entry,
    };

    for (0..iterations) |i| {
        const seed = base_seed +% @as(u64, i) *% 0x9e37_79b9_7f4a_7c15;
        const family = families[i % families.len];

        var chunk_arena = std.heap.ArenaAllocator.init(allocator);
        defer chunk_arena.deinit();
        var chunk = try generateChunk(chunk_arena.allocator(), seed, family);

        var plan = try optimizer.build(&chunk, allocator);
        defer plan.deinit();
        try plan.verifyForTesting(.function);

        var rep = try representation.analyze(&plan, allocator);
        defer rep.deinit();
        try rep.verify(&plan);

        var esc = try escape_analysis.analyze(&plan, allocator);
        defer esc.deinit();
        try esc.verify(&plan);

        var sra = try scalar_replacement.analyze(&plan, &esc, &chunk, allocator);
        defer sra.deinit();
        try sra.verify(&plan, &esc, &chunk);

        var bce = try bounds_check.analyze(&plan, &chunk, allocator);
        defer bce.deinit();
        try bce.verify(&plan, &chunk);

        var licm_plan = try licm.analyze(&plan, &chunk, allocator);
        defer licm_plan.deinit();
        try licm_plan.verify(&plan, &chunk);

        const target: cost_model.TargetRegisterBudget = if (i % 2 == 0) .aarch64 else .x86_64;
        var cm = try cost_model.analyze(&plan, &chunk, target, .{}, allocator);
        defer cm.deinit();
        try cm.verify(&plan);

        var lsf_st = try load_store_forwarding.analyze(&plan, &chunk, .single_threaded, allocator);
        defer lsf_st.deinit();
        try lsf_st.verify(&plan, &chunk, allocator);

        var lsf_nogil = try load_store_forwarding.analyze(&plan, &chunk, .shared_nogil_conservative, allocator);
        defer lsf_nogil.deinit();
        try lsf_nogil.verify(&plan, &chunk, allocator);

        const abis = [_]regalloc.TargetAbi{
            .darwin_aarch64,
            .linux_aarch64,
            .windows_aarch64,
            .darwin_x86_64,
            .linux_x86_64,
            .windows_x86_64,
        };
        var ra = try regalloc.allocate(&plan, &rep, &cm, &sra, abis[i % abis.len], allocator);
        defer ra.deinit();
        try ra.verify(&plan, &rep, allocator);

        // Stage 11: bounded bytecode superinstruction planner (#498 / #1269).
        var superop_budget = bytecode_superops.SuperOpBudget{ .max_bytes = 256 * 1024 };
        var superop_plan = try bytecode_superops.build(allocator, &chunk, .{ .budget = &superop_budget });
        defer {
            superop_plan.deinit();
            std.debug.assert(superop_budget.live_bytes.load(.acquire) == 0);
        }

        // Stage 12: interprocedural callee summary + guarded call inlining (#468 / #1249).
        const caller_id: u64 = @as(u64, i) + 1;
        _ = try inlining.analyzeCallee(allocator, caller_id, &chunk);
        summary.total_inlining_summaries += 1;

        // When the chunk contains a `.call` site, also exercise `planInlining`
        // + `InliningPlan.verify` with a clean helper callee (or self-recursion).
        var call_pc_opt: ?u32 = null;
        for (chunk.code.items, 0..) |inst, pc_idx| {
            if (inst.op == .call) {
                call_pc_opt = @intCast(pc_idx);
                break;
            }
        }
        if (call_pc_opt) |call_pc| {
            var helper_chunk = bc.Chunk.init(chunk_arena.allocator());
            helper_chunk.param_count = 1;
            helper_chunk.local_count = 1;
            const k1 = try helper_chunk.addConst(RuntimeValue.num(1));
            _ = try helper_chunk.emit(.load_local, 0);
            _ = try helper_chunk.emit(.load_const, k1);
            _ = try helper_chunk.emit(.add, 0);
            _ = try helper_chunk.emit(.ret, 0);
            const is_helper = (i & 1) == 0;
            const helper_id: u64 = if (is_helper) 999_000 + @as(u64, i) else caller_id;
            const target_chunk: *const bc.Chunk = if (is_helper) &helper_chunk else &chunk;
            const targets = [_]inlining.CalleeTarget{.{
                .callee_id = helper_id,
                .chunk = target_chunk,
                .function_name = if (is_helper) "fuzz_helper" else "fuzz_self",
                .realm_id = 1,
                .call_count = 100,
            }};
            const profiles = [_]inlining.CallSiteProfile{.{
                .caller_id = caller_id,
                .origin = call_pc,
                .targets = &targets,
            }};
            var iplan = try inlining.planInlining(allocator, caller_id, 1, &plan, &chunk, &profiles, .{});
            defer iplan.deinit();
            try iplan.verify(&plan);
            summary.total_inlining_plans_verified += 1;
        }

        summary.programs_tested += 1;
        summary.verifications_passed += 12;
        summary.total_constants_folded += cm.report.constants_folded;
        summary.total_gvn_eliminated += cm.report.gvn_eliminated;
        summary.total_gc_roots_elided += cm.report.gc_roots_elided;
        summary.total_allocs_eliminated += cm.report.allocations_eliminated;
        summary.total_loads_forwarded += cm.report.loads_forwarded;
        summary.total_bounds_checks_eliminated += cm.report.bounds_checks_eliminated;
        summary.total_licm_ops_hoisted += cm.report.licm_ops_hoisted;
        summary.total_licm_guards_hoisted += cm.report.licm_guards_hoisted;
        summary.total_strength_reductions += cm.report.affine_strength_reductions;
        summary.total_lsf_forwarded += lsf_st.totalForwarded();
        summary.total_lsf_guards_eliminated += lsf_st.stats.guards_eliminated;
        summary.total_ra_intervals += ra.stats.intervals_allocated;
        summary.total_ra_safepoints += ra.stats.safepoint_count;
        summary.total_ra_edge_moves += ra.stats.edge_moves_emitted;
        summary.total_superops_matched += @intCast(superop_plan.inventory.fused_sites);

        // Differential runtime execution verification on executable families!
        switch (family) {
            .diamond_arith_throw => {
                // Verify unfused bytecode vs superop plan across unlimited and tight step budgets!
                var base_locals = [_]RuntimeValue{ RuntimeValue.num(10), RuntimeValue.num(3), RuntimeValue.boolVal(false), RuntimeValue.undef(), RuntimeValue.undef(), RuntimeValue.undef() };
                var opt_locals = base_locals;
                for ([_]u64{ 10_000, 7 }) |budget_steps| {
                    base_locals = .{ RuntimeValue.num(10), RuntimeValue.num(3), RuntimeValue.boolVal(false), RuntimeValue.undef(), RuntimeValue.undef(), RuntimeValue.undef() };
                    opt_locals = base_locals;
                    const r_base = bytecode_superops.executeReference(&chunk, &base_locals, null, budget_steps);
                    const r_opt = bytecode_superops.executeReference(&chunk, &opt_locals, &superop_plan, budget_steps);
                    if (r_base.status != r_opt.status or r_base.steps != r_opt.steps or r_base.final_pc != r_opt.final_pc)
                        return error.SuperOpDifferentialMismatch;
                    if (r_base.status == .returned and r_base.value.rawBits() != r_opt.value.rawBits())
                        return error.SuperOpDifferentialMismatch;
                    summary.total_superop_diff_checks += 1;
                }
            },
            .counted_loop_bce_licm => {
                const elems = [_]f64{ 3.0, 5.0, 7.0, 11.0, 13.0 };
                const locals = [_]RefEval.Val{ .{ .arr = 0 }, .{ .num = 4.0 }, .undef };
                _ = try RefEval.runAndVerify(allocator, &chunk, &plan, &sra, &bce, &licm_plan, &locals, &elems);
                summary.differential_execs_checked += 1;
            },
            .object_array_sra => {
                const locals = [_]RefEval.Val{ .{ .num = 17.0 }, .{ .num = 23.0 } };
                _ = try RefEval.runAndVerify(allocator, &chunk, &plan, &sra, &bce, &licm_plan, &locals, &.{});
                summary.differential_execs_checked += 1;
            },
            .nested_loop_licm => {
                const locals = [_]RefEval.Val{ .{ .num = 4.0 }, .{ .num = 3.0 }, .{ .num = 9.0 }, .{ .num = 6.0 } };
                _ = try RefEval.runAndVerify(allocator, &chunk, &plan, &sra, &bce, &licm_plan, &locals, &.{});
                summary.differential_execs_checked += 1;

                // Also verify superop differential parity on nested loops!
                var base_l: [16]RuntimeValue = @splat(RuntimeValue.undef());
                base_l[0] = RuntimeValue.num(4);
                base_l[1] = RuntimeValue.num(3);
                base_l[2] = RuntimeValue.num(9);
                base_l[3] = RuntimeValue.num(6);
                var opt_l = base_l;
                const r_base = bytecode_superops.executeReference(&chunk, base_l[0..chunk.local_count], null, 100_000);
                const r_opt = bytecode_superops.executeReference(&chunk, opt_l[0..chunk.local_count], &superop_plan, 100_000);
                if (r_base.status != r_opt.status or r_base.steps != r_opt.steps or r_base.final_pc != r_opt.final_pc)
                    return error.SuperOpDifferentialMismatch;
                if (r_base.status == .returned and r_base.value.rawBits() != r_opt.value.rawBits())
                    return error.SuperOpDifferentialMismatch;
                summary.total_superop_diff_checks += 1;
            },
            else => {},
        }
    }

    return summary;
}

pub const ShrinkReport = struct {
    original_inst_count: usize,
    shrunk_inst_count: usize,
    constants_simplified: usize,
    spans_removed: usize,
    attempts: usize,
};

fn isJumpOp(op: bc.Op) bool {
    return switch (op) {
        .jump,
        .jump_env,
        .jump_if_false,
        .jump_if_true_peek,
        .jump_if_false_peek,
        .jump_if_nullish_peek,
        .jump_if_not_nullish_peek,
        .abrupt_break,
        .abrupt_continue,
        => true,
        else => false,
    };
}

fn isHandlerPushOp(op: bc.Op) bool {
    return switch (op) {
        .push_handler, .push_handler_catch, .push_handler_outer => true,
        else => false,
    };
}

/// Compact out all `.nop` instructions from `src` while remapping every jump
/// and exception-handler PC target accurately.
fn compactChunkWithoutNops(arena: std.mem.Allocator, scratch: std.mem.Allocator, src: *const bc.Chunk) !bc.Chunk {
    const n = src.code.items.len;
    const pc_map = try scratch.alloc(u32, n + 1);
    defer scratch.free(pc_map);

    var out_pc: u32 = 0;
    for (src.code.items, 0..) |inst, i| {
        pc_map[i] = out_pc;
        if (inst.op != .nop) out_pc += 1;
    }
    pc_map[n] = out_pc;

    var dst = bc.Chunk.init(arena);
    dst.param_count = src.param_count;
    dst.local_count = src.local_count;
    dst.scratch_count = src.scratch_count;
    try dst.consts.appendSlice(arena, src.consts.items);
    try dst.names.appendSlice(arena, src.names.items);
    try dst.code.ensureTotalCapacity(arena, out_pc);

    const handler_none = std.math.maxInt(u32);
    for (src.code.items) |inst| {
        if (inst.op == .nop) continue;
        var copy = inst;
        if (isJumpOp(copy.op) and copy.a <= n) {
            copy.a = pc_map[copy.a];
        } else if (isHandlerPushOp(copy.op)) {
            if (copy.a != handler_none and copy.a <= n) copy.a = pc_map[copy.a];
            if (copy.b != handler_none and copy.b <= n) copy.b = pc_map[copy.b];
        }
        dst.code.appendAssumeCapacity(copy);
    }
    return dst;
}

/// Deterministic delta-debugging bytecode shrinker (#491 / #492 / #1282).
///
/// Given an initial failing `bc.Chunk` and a deterministic `predicate(ctx,
/// candidate)` that returns `true` when the failure still reproduces, reduces
/// the instruction stream by iteratively deleting contiguous instruction spans
/// (via `.nop` replacement + PC-remapped compaction) and simplifying numeric
/// constants toward `0`/`1`, guaranteeing every accepted candidate remains
/// `optimizer.build`-valid and still triggers `predicate`.
pub fn shrinkFailingChunk(
    allocator: std.mem.Allocator,
    out_arena: std.mem.Allocator,
    initial: *const bc.Chunk,
    ctx: anytype,
    comptime predicate: fn (@TypeOf(ctx), *const bc.Chunk) bool,
) !struct { chunk: bc.Chunk, report: ShrinkReport } {
    var report = ShrinkReport{
        .original_inst_count = initial.code.items.len,
        .shrunk_inst_count = initial.code.items.len,
        .constants_simplified = 0,
        .spans_removed = 0,
        .attempts = 0,
    };

    var best_arena = std.heap.ArenaAllocator.init(allocator);
    defer best_arena.deinit();
    var best = try compactChunkWithoutNops(best_arena.allocator(), allocator, initial);

    // Phase 1: ddmin-style descending span removal (granularity halving down to 1).
    var span: usize = @max(@as(usize, 1), best.code.items.len / 2);
    while (span >= 1) {
        var changed = false;
        var pos: usize = 0;
        while (pos < best.code.items.len) {
            const end = @min(pos + span, best.code.items.len);
            if (end <= pos) break;
            report.attempts += 1;

            var cand_arena = std.heap.ArenaAllocator.init(allocator);
            defer cand_arena.deinit();
            var masked = try compactChunkWithoutNops(cand_arena.allocator(), allocator, &best);
            for (pos..end) |k| masked.code.items[k] = .{ .op = .nop };

            var compact_arena = std.heap.ArenaAllocator.init(allocator);
            const compacted = compactChunkWithoutNops(compact_arena.allocator(), allocator, &masked) catch {
                compact_arena.deinit();
                pos += 1;
                continue;
            };

            // Candidate must stay structurally valid for `optimizer.build` AND reproduce the failure.
            var valid = false;
            if (compacted.code.items.len > 0) {
                if (optimizer.build(&compacted, allocator)) |*p| {
                    var plan_mut = p.*;
                    defer plan_mut.deinit();
                    if (plan_mut.verifyForTesting(.function)) |_| {
                        valid = true;
                    } else |_| {}
                } else |_| {}
            }

            if (valid and predicate(ctx, &compacted)) {
                best_arena.deinit();
                best_arena = compact_arena;
                best = compacted;
                report.spans_removed += 1;
                changed = true;
                // Stay at `pos` to greedily shrink the next span.
                continue;
            }
            compact_arena.deinit();
            pos += 1;
        }
        if (!changed) {
            if (span == 1) break;
            span /= 2;
        } else {
            span = @min(span, @max(@as(usize, 1), best.code.items.len / 2));
        }
    }

    // Phase 2: simplify numeric constants toward 0 or 1.
    for (0..best.consts.items.len) |ci| {
        const cur_v = best.consts.items[ci];
        if (!cur_v.isNumber()) continue;
        for ([_]f64{ 0.0, 1.0 }) |simple_num| {
            if (cur_v.asNum() == simple_num) break;
            report.attempts += 1;
            const saved = best.consts.items[ci];
            best.consts.items[ci] = RuntimeValue.num(simple_num);
            var valid = false;
            if (optimizer.build(&best, allocator)) |plan_val| {
                var plan_mut = plan_val;
                defer plan_mut.deinit();
                if (plan_mut.verifyForTesting(.function)) |_| {
                    valid = true;
                } else |_| {}
            } else |_| {}
            if (valid and predicate(ctx, &best)) {
                report.constants_simplified += 1;
                break;
            }
            best.consts.items[ci] = saved;
        }
    }

    const final_chunk = try compactChunkWithoutNops(out_arena, allocator, &best);
    report.shrunk_inst_count = final_chunk.code.items.len;
    return .{ .chunk = final_chunk, .report = report };
}

// ---- Tests ------------------------------------------------------------------

test "optimizer_fuzz: 150-program deterministic seeded sweep verifies all 12 optimizer/inlining/superop passes across 6 ABIs (#491 / #1244 / #1282)" {
    const allocator = std.testing.allocator;
    const s1 = try runSeededSweep(allocator, 0x2026_1214_0491_1244, 150);
    // Determinism check: identical seed produces identical summary counts.
    const s2 = try runSeededSweep(allocator, 0x2026_1214_0491_1244, 150);
    try std.testing.expectEqual(s1, s2);

    // Non-zero denominator & active firing checks across EVERY pass!
    try std.testing.expectEqual(@as(u32, 150), s1.programs_tested);
    try std.testing.expectEqual(@as(u32, 150 * 12), s1.verifications_passed);
    try std.testing.expectEqual(@as(u32, 90), s1.differential_execs_checked);
    try std.testing.expect(s1.total_constants_folded > 0);
    try std.testing.expect(s1.total_gvn_eliminated > 0);
    try std.testing.expect(s1.total_gc_roots_elided > 0);
    try std.testing.expect(s1.total_allocs_eliminated > 0);
    try std.testing.expect(s1.total_loads_forwarded > 0);
    try std.testing.expect(s1.total_bounds_checks_eliminated > 0);
    try std.testing.expect(s1.total_licm_ops_hoisted > 0);
    try std.testing.expect(s1.total_licm_guards_hoisted > 0);
    try std.testing.expect(s1.total_strength_reductions > 0);
    try std.testing.expect(s1.total_lsf_forwarded > 0);
    try std.testing.expect(s1.total_lsf_guards_eliminated > 0);
    try std.testing.expect(s1.total_ra_intervals > 0);
    try std.testing.expect(s1.total_ra_safepoints > 0);
    try std.testing.expect(s1.total_ra_edge_moves > 0);
    try std.testing.expect(s1.total_superops_matched > 0);
    try std.testing.expect(s1.total_superop_diff_checks >= 90);
    try std.testing.expectEqual(@as(u32, 150), s1.total_inlining_summaries);
    try std.testing.expect(s1.total_inlining_plans_verified > 0);
}

test "optimizer_fuzz: deterministic bytecode shrinker minimizes failing reproducer while preserving validity (#491 / #492 / #1282)" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    // Generate a real 30+ instruction diamond_arith_throw chunk.
    const original = try generateChunk(arena.allocator(), 0x1234_5678_9abc_def0, .diamond_arith_throw);
    try std.testing.expect(original.code.items.len >= 20);

    // Simulated bug predicate: triggers whenever the chunk contains a `.mul`
    // instruction. The shrinker must strip unrelated arithmetic/branches down
    // to a tiny valid reproducer containing `.mul` and simplify constants!
    const Pred = struct {
        fn hasMul(_: @This(), chunk: *const bc.Chunk) bool {
            for (chunk.code.items) |inst| {
                if (inst.op == .mul) return true;
            }
            return false;
        }
    };

    const res = try shrinkFailingChunk(allocator, arena.allocator(), &original, Pred{}, Pred.hasMul);
    try std.testing.expect(Pred.hasMul(.{}, &res.chunk));
    try std.testing.expect(res.report.shrunk_inst_count <= 6);
    try std.testing.expect(res.report.shrunk_inst_count < res.report.original_inst_count / 3);
    try std.testing.expect(res.report.spans_removed > 0);
    try std.testing.expect(res.report.constants_simplified > 0);

    // Final shrunk reproducer must remain valid through `optimizer.build` + `verify`.
    var plan = try optimizer.build(&res.chunk, allocator);
    defer plan.deinit();
    try plan.verifyForTesting(.function);
}
