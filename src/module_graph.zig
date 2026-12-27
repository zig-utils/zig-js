//! Iterative cyclic ES module graph linker, TLA (`[[AsyncEvaluation]]`)
//! dependency scheduler, and bounded thread-safe `ModuleGraphCache`
//! (#474 / #496 / #499 / #480 / #493 / #1277).
//!
//! Connects verified `DecodedModuleArtifact` metadata (`src/bytecode_artifact.zig`)
//! into a statically linked, complexity-bounded, immutable `LinkedGraph`:
//! - Iterative Tarjan SCC linker (zero recursion stack overflow on deep chains)
//! - Exact ECMA-262 16.2.1.6.3 `ResolveExport` (local, indirect, cyclic `export *`,
//!   `"default"` exclusion from `export *`, diamond convergence, ambiguity errors)
//! - Pre-resolved O(1) `ResolvedImportBinding` tables per module
//! - Exact UTF-16-code-unit-sorted `ModuleNamespaceLayout` (`orderUtf16`, handling
//!   supplementary surrogates `0xD800..0xDFFF` sorting before `U+E000..0xFFFF`)
//! - Exact ECMA-262 16.2.1.5.3 TLA propagation & deterministic `EvaluationDriver`
//! - Bounded, LRU-evicted, memory-byte-budgeted, thread-safe `ModuleGraphCache`

const std = @import("std");
const bytecode_artifact = @import("bytecode_artifact.zig");

pub const GraphError = error{
    OutOfMemory,
    EmptyGraph,
    DuplicateSpecifier,
    DuplicateImportBinding,
    DuplicateExportName,
    UnresolvedModuleRequest,
    InvalidRequestIndex,
    UnresolvedExport,
    AmbiguousExport,
    GraphLimitExceeded,
    ResolveBudgetExceeded,
};

/// Hard adversarial complexity limits enforced before and during linking (#493 / #480).
pub const GraphLimits = struct {
    max_modules: usize = 4096,
    max_edges: usize = 32768,
    max_resolve_steps: usize = 65536,
    max_namespace_exports: usize = 65536,
};

/// Lightweight input node describing one module's static import/export graph.
/// Can be constructed directly from a `bytecode_artifact.DecodedModuleArtifact`
/// via `ModuleInput.fromArtifact(...)` or from raw `ModuleMetadata`.
pub const ModuleInput = struct {
    specifier: []const u8,
    is_async: bool = false,
    requested_modules: []const bytecode_artifact.ModuleRequest = &.{},
    import_entries: []const bytecode_artifact.ImportEntry = &.{},
    local_exports: []const bytecode_artifact.LocalExportEntry = &.{},
    indirect_exports: []const bytecode_artifact.IndirectExportEntry = &.{},
    star_exports: []const u32 = &.{},
    /// Optional content digest (e.g. `DecodedModuleArtifact.sha256`) folded into
    /// `computeGraphDigest` for `ModuleGraphCache`.
    content_sha256: [32]u8 = @splat(0),

    pub fn fromArtifact(art: *const bytecode_artifact.DecodedModuleArtifact) ModuleInput {
        return .{
            .specifier = art.specifier,
            .is_async = art.is_async,
            .requested_modules = art.requested_modules,
            .import_entries = art.import_entries,
            .local_exports = art.local_exports,
            .indirect_exports = art.indirect_exports,
            .star_exports = art.star_exports,
            .content_sha256 = art.sha256,
        };
    }
};

/// Exact UTF-16 code-unit order comparison over valid UTF-8 strings
/// (ECMA-262 10.4.6.12 `ModuleNamespaceCreate` sorting requirement).
/// Decodes UTF-8 code points on the fly with zero heap allocation so
/// supplementary code points (`U+10000..`, encoded as UTF-16 surrogates
/// `0xD800..0xDFFF`) sort before BMP `U+E000..0xFFFF`.
pub fn orderUtf16(a: []const u8, b: []const u8) std.math.Order {
    const Iter = struct {
        bytes: []const u8,
        pos: usize = 0,
        pending_low: u16 = 0,

        fn next(self: *@This()) ?u16 {
            if (self.pending_low != 0) {
                const lo = self.pending_low;
                self.pending_low = 0;
                return lo;
            }
            if (self.pos >= self.bytes.len) return null;
            const b0 = self.bytes[self.pos];
            if (b0 < 0x80) {
                self.pos += 1;
                return b0;
            }
            const seq_len = std.unicode.utf8ByteSequenceLength(b0) catch {
                self.pos += 1;
                return b0;
            };
            if (self.pos + seq_len > self.bytes.len) {
                self.pos += 1;
                return b0;
            }
            // WTF-8 lone surrogates (0xED 0xA0..0xBF 0x80..0xBF -> U+D800..U+DFFF)
            // are rejected by strict UTF-8 decoding; decode directly to their UTF-16 code unit.
            if (seq_len == 3 and b0 == 0xED) {
                const b1 = self.bytes[self.pos + 1];
                const b2 = self.bytes[self.pos + 2];
                if (b1 >= 0xA0 and b1 <= 0xBF and (b2 & 0xC0) == 0x80) {
                    self.pos += 3;
                    return (@as(u16, 0xD000)) | (@as(u16, b1 & 0x3F) << 6) | @as(u16, b2 & 0x3F);
                }
            }
            const cp = std.unicode.utf8Decode(self.bytes[self.pos..][0..seq_len]) catch {
                self.pos += 1;
                return b0;
            };
            self.pos += seq_len;
            if (cp <= 0xFFFF) return @intCast(cp);
            const adj = cp - 0x10000;
            self.pending_low = @intCast(0xDC00 | (adj & 0x3FF));
            return @intCast(0xD800 | (adj >> 10));
        }
    };

    var ia = Iter{ .bytes = a };
    var ib = Iter{ .bytes = b };
    while (true) {
        const ua = ia.next();
        const ub = ib.next();
        if (ua == null and ub == null) return .eq;
        if (ua == null) return .lt;
        if (ub == null) return .gt;
        if (ua.? != ub.?) return std.math.order(ua.?, ub.?);
    }
}

pub const ResolvedBinding = struct {
    module_idx: u32,
    local_name: []const u8,
    is_namespace: bool = false,
};

pub const ResolveExportResult = union(enum) {
    found: ResolvedBinding,
    not_found,
    ambiguous,
};

pub const ResolvedImportBinding = struct {
    local_name: []const u8,
    kind: bytecode_artifact.ImportKind,
    target_module_idx: u32,
    /// Target binding's local identifier for `.named`/`.default`; empty for `.namespace`.
    target_local_name: []const u8,
};

pub const NamespaceExportSlot = struct {
    export_name: []const u8,
    target_module_idx: u32,
    target_local_name: []const u8,
    is_namespace: bool = false,
};

/// Immutable, UTF-16-sorted Module Namespace Exotic Object export table
/// (`ECMA-262 10.4.6.12`), supporting O(log K) lookup and O(1) indexed access.
pub const ModuleNamespaceLayout = struct {
    slots: []const NamespaceExportSlot,

    pub fn lookup(self: *const ModuleNamespaceLayout, export_name: []const u8) ?NamespaceExportSlot {
        var lo: usize = 0;
        var hi: usize = self.slots.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            switch (orderUtf16(self.slots[mid].export_name, export_name)) {
                .lt => lo = mid + 1,
                .gt => hi = mid,
                .eq => return self.slots[mid],
            }
        }
        return null;
    }
};

pub const LinkedModule = struct {
    specifier: []const u8,
    is_async: bool,
    /// True when this module has top-level `await` OR transitively depends on
    /// an async module / async SCC (`[[AsyncEvaluation]]`).
    async_evaluation: bool,
    /// Strongly connected component index (in reverse topological order:
    /// dependency SCCs have strictly smaller `scc_id`).
    scc_id: u32,
    /// Canonical cycle root (`[[CycleRoot]]` — minimum DFS index in SCC).
    cycle_root: u32,
    /// Position in deterministic post-order evaluation sequence.
    eval_order: u32,
    /// Direct dependency module indices matching `requested_modules`.
    dependencies: []const u32,
    /// Resolved static imports in declaration order.
    imports: []const ResolvedImportBinding,
    /// UTF-16-sorted namespace export layout (omitting `"default"` and ambiguous star exports).
    namespace: ModuleNamespaceLayout,
    /// Number of distinct async dependency modules that must settle before this
    /// module can execute (computed across distinct SCCs for TLA scheduling).
    initial_pending_async_deps: u32,
    /// Dependent modules waiting on this module's async completion, sorted by `eval_order`.
    async_parents: []const u32,
    /// Number of distinct non-back-edge dependencies (sync + async) that must
    /// finish before `EvaluationDriver` marks this module `.ready`.
    initial_pending_eval_deps: u32,
    /// Dependents unblocked by this module finishing in `EvaluationDriver`, sorted by `eval_order`.
    eval_parents: []const u32,
    /// Reverse adjacency of `dependencies` (all modules directly depending on this one)
    /// for O(V + E) transitive rejection propagation.
    dependents: []const u32,
};

/// Immutable, statically linked ES module graph owned by a heap-allocated arena.
/// Safe to share read-only across concurrent `EvaluationDriver`s on multiple threads.
pub const LinkedGraph = struct {
    allocator: std.mem.Allocator,
    arena: *std.heap.ArenaAllocator,
    root_module_idx: u32,
    modules: []LinkedModule,
    /// Post-order evaluation sequence of module indices (`0..modules.len`).
    eval_sequence: []u32,
    /// Members of each strongly connected component indexed by `scc_id`.
    scc_members: []const []const u32,
    scc_count: u32,
    has_cycles: bool,
    has_async_modules: bool,
    estimated_bytes: usize,
    total_edges: usize = 0,
    peak_resolve_steps: usize = 0,
    peak_namespace_exports: usize = 0,

    pub fn deinit(self: *LinkedGraph) void {
        self.arena.deinit();
        self.allocator.destroy(self.arena);
        self.* = undefined;
    }

    pub fn estimatedBytes(self: *const LinkedGraph) usize {
        return self.estimated_bytes;
    }

    pub fn findModule(self: *const LinkedGraph, specifier: []const u8) ?u32 {
        for (self.modules, 0..) |m, idx| {
            if (std.mem.eql(u8, m.specifier, specifier)) return @intCast(idx);
        }
        return null;
    }
};

const ResolveKey = struct {
    mod_idx: u32,
    export_name: []const u8,
};

const ResolveKeyContext = struct {
    pub fn hash(_: @This(), k: ResolveKey) u64 {
        var h = std.hash.Wyhash.init(0x517cc1b727220a95);
        var buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &buf, k.mod_idx, .little);
        h.update(&buf);
        h.update(k.export_name);
        return h.final();
    }

    pub fn eql(_: @This(), a: ResolveKey, b: ResolveKey) bool {
        return a.mod_idx == b.mod_idx and std.mem.eql(u8, a.export_name, b.export_name);
    }
};

/// Iterative ECMA-262 16.2.1.6.3 `ResolveExport(module, exportName, resolveSet)`
/// with hard step budget (`limits.max_resolve_steps`) and zero recursion.
fn resolveExportIterative(
    scratch: std.mem.Allocator,
    inputs: []const ModuleInput,
    dep_lists: []const []const u32,
    start_mod: u32,
    start_name: []const u8,
    limits: GraphLimits,
    peak_steps: *usize,
) GraphError!ResolveExportResult {
    var resolve_set = std.HashMapUnmanaged(ResolveKey, void, ResolveKeyContext, 80).empty;
    defer resolve_set.deinit(scratch);

    var worklist: std.ArrayListUnmanaged(ResolveKey) = .empty;
    defer worklist.deinit(scratch);

    try worklist.append(scratch, .{ .mod_idx = start_mod, .export_name = start_name });

    var resolved: ?ResolvedBinding = null;
    var steps: usize = 0;

    while (worklist.pop()) |item| {
        steps += 1;
        if (steps > peak_steps.*) peak_steps.* = steps;
        if (steps > limits.max_resolve_steps) return error.ResolveBudgetExceeded;

        const gop = try resolve_set.getOrPut(scratch, item);
        if (gop.found_existing) continue;

        const mod = &inputs[item.mod_idx];

        // 1. Local exports take immediate precedence.
        var matched_local: ?[]const u8 = null;
        for (mod.local_exports) |le| {
            if (std.mem.eql(u8, le.export_name, item.export_name)) {
                matched_local = le.local_name;
                break;
            }
        }
        if (matched_local) |local_name| {
            const candidate = ResolvedBinding{ .module_idx = item.mod_idx, .local_name = local_name };
            if (resolved) |prev| {
                if (prev.is_namespace != candidate.is_namespace or
                    prev.module_idx != candidate.module_idx or
                    !std.mem.eql(u8, prev.local_name, candidate.local_name))
                {
                    return .ambiguous;
                }
            } else {
                resolved = candidate;
            }
            continue;
        }

        // 2. Indirect re-exports (`export { a as b } from "./dep"` and `export * as ns from "./dep"`).
        var matched_indirect: ?bytecode_artifact.IndirectExportEntry = null;
        for (mod.indirect_exports) |ie| {
            if (std.mem.eql(u8, ie.export_name, item.export_name)) {
                matched_indirect = ie;
                break;
            }
        }
        if (matched_indirect) |ie| {
            const dep_idx = dep_lists[item.mod_idx][ie.module_request_index];
            if (ie.is_namespace) {
                const candidate = ResolvedBinding{ .module_idx = dep_idx, .local_name = "", .is_namespace = true };
                if (resolved) |prev| {
                    if (!prev.is_namespace or prev.module_idx != candidate.module_idx) {
                        return .ambiguous;
                    }
                } else {
                    resolved = candidate;
                }
            } else {
                try worklist.append(scratch, .{ .mod_idx = dep_idx, .export_name = ie.import_name });
            }
            continue;
        }

        // 3. Per ECMA-262 16.2.1.6.3 step 9: `"default"` never passes through `export *`.
        if (std.mem.eql(u8, item.export_name, "default")) continue;

        // 4. Star re-exports (`export * from "./dep"`).
        for (mod.star_exports) |req_idx| {
            const dep_idx = dep_lists[item.mod_idx][req_idx];
            try worklist.append(scratch, .{ .mod_idx = dep_idx, .export_name = item.export_name });
        }
    }

    return if (resolved) |b| .{ .found = b } else .not_found;
}

/// Link a static ES module graph rooted at `root_idx` into an immutable,
/// complexity-bounded `LinkedGraph` (#474 / #493 / #1277).
pub fn linkGraph(
    allocator: std.mem.Allocator,
    inputs: []const ModuleInput,
    root_idx: u32,
    limits: GraphLimits,
) GraphError!LinkedGraph {
    if (inputs.len == 0 or root_idx >= inputs.len) return error.EmptyGraph;
    if (inputs.len > limits.max_modules) return error.GraphLimitExceeded;

    var scratch_arena = std.heap.ArenaAllocator.init(allocator);
    defer scratch_arena.deinit();
    const scratch = scratch_arena.allocator();

    // 1. Index specifiers & verify uniqueness.
    var spec_map = std.StringHashMapUnmanaged(u32).empty;
    try spec_map.ensureTotalCapacity(scratch, @intCast(inputs.len));
    for (inputs, 0..) |inp, i| {
        const gop = spec_map.getOrPutAssumeCapacity(inp.specifier);
        if (gop.found_existing) return error.DuplicateSpecifier;
        gop.value_ptr.* = @intCast(i);
    }

    // 2. Resolve dependency edges and enforce `limits.max_edges` + request bounds.
    const dep_lists = try scratch.alloc([]u32, inputs.len);
    var total_edges: usize = 0;
    for (inputs, 0..) |inp, i| {
        total_edges = std.math.add(usize, total_edges, inp.requested_modules.len) catch return error.GraphLimitExceeded;
        if (total_edges > limits.max_edges) return error.GraphLimitExceeded;

        const deps = try scratch.alloc(u32, inp.requested_modules.len);
        for (inp.requested_modules, 0..) |req, r_i| {
            deps[r_i] = spec_map.get(req.specifier) orelse return error.UnresolvedModuleRequest;
        }
        dep_lists[i] = deps;

        var import_locals = std.StringHashMapUnmanaged(void).empty;
        for (inp.import_entries) |ie| {
            if (ie.module_request_index >= inp.requested_modules.len) return error.InvalidRequestIndex;
            const gop = try import_locals.getOrPut(scratch, ie.local_name);
            if (gop.found_existing) return error.DuplicateImportBinding;
        }
        var export_names = std.StringHashMapUnmanaged(void).empty;
        for (inp.local_exports) |le| {
            const gop = try export_names.getOrPut(scratch, le.export_name);
            if (gop.found_existing) return error.DuplicateExportName;
        }
        for (inp.indirect_exports) |ie| {
            if (ie.module_request_index >= inp.requested_modules.len) return error.InvalidRequestIndex;
            const gop = try export_names.getOrPut(scratch, ie.export_name);
            if (gop.found_existing) return error.DuplicateExportName;
        }
        for (inp.star_exports) |req_idx| {
            if (req_idx >= inp.requested_modules.len) return error.InvalidRequestIndex;
        }
    }

    // 3. Iterative Tarjan SCC starting from `root_idx` (and visiting any
    //    disconnected modules deterministically so every index has a valid SCC).
    const n = inputs.len;
    const unvisited: u32 = std.math.maxInt(u32);
    const dfs_index = try scratch.alloc(u32, n);
    const lowlink = try scratch.alloc(u32, n);
    const on_stack = try scratch.alloc(bool, n);
    const scc_id = try scratch.alloc(u32, n);
    const cycle_root = try scratch.alloc(u32, n);
    const eval_order = try scratch.alloc(u32, n);
    @memset(dfs_index, unvisited);
    @memset(lowlink, unvisited);
    @memset(on_stack, false);
    @memset(scc_id, unvisited);
    @memset(cycle_root, 0);
    @memset(eval_order, 0);

    var tarjan_stack: std.ArrayListUnmanaged(u32) = .empty;
    try tarjan_stack.ensureTotalCapacity(scratch, n);

    const DfsFrame = struct { u: u32, edge_idx: usize };
    var dfs_stack: std.ArrayListUnmanaged(DfsFrame) = .empty;
    try dfs_stack.ensureTotalCapacity(scratch, n);

    var eval_seq: std.ArrayListUnmanaged(u32) = .empty;
    try eval_seq.ensureTotalCapacity(scratch, n);

    var next_dfs_idx: u32 = 0;
    var next_scc: u32 = 0;
    var has_cycles = false;

    // Visit `root_idx` first, then any remaining indices in ascending order.
    var seed_order = try scratch.alloc(u32, n);
    seed_order[0] = root_idx;
    var seed_pos: usize = 1;
    for (0..n) |i| {
        const idx: u32 = @intCast(i);
        if (idx != root_idx) {
            seed_order[seed_pos] = idx;
            seed_pos += 1;
        }
    }

    for (seed_order) |seed| {
        if (dfs_index[seed] != unvisited) continue;
        dfs_index[seed] = next_dfs_idx;
        lowlink[seed] = next_dfs_idx;
        next_dfs_idx += 1;
        tarjan_stack.appendAssumeCapacity(seed);
        on_stack[seed] = true;
        dfs_stack.appendAssumeCapacity(.{ .u = seed, .edge_idx = 0 });

        while (dfs_stack.items.len > 0) {
            const top = &dfs_stack.items[dfs_stack.items.len - 1];
            const u = top.u;
            const deps = dep_lists[u];
            if (top.edge_idx < deps.len) {
                const v = deps[top.edge_idx];
                top.edge_idx += 1;
                if (dfs_index[v] == unvisited) {
                    dfs_index[v] = next_dfs_idx;
                    lowlink[v] = next_dfs_idx;
                    next_dfs_idx += 1;
                    tarjan_stack.appendAssumeCapacity(v);
                    on_stack[v] = true;
                    dfs_stack.appendAssumeCapacity(.{ .u = v, .edge_idx = 0 });
                } else if (on_stack[v]) {
                    if (dfs_index[v] < lowlink[u]) lowlink[u] = dfs_index[v];
                    has_cycles = true;
                }
            } else {
                _ = dfs_stack.pop();
                // Record exact post-order evaluation sequence.
                eval_order[u] = @intCast(eval_seq.items.len);
                eval_seq.appendAssumeCapacity(u);

                // Propagate lowlink to parent DFS frame if present.
                if (dfs_stack.items.len > 0) {
                    const parent = dfs_stack.items[dfs_stack.items.len - 1].u;
                    if (lowlink[u] < lowlink[parent]) lowlink[parent] = lowlink[u];
                }

                // If `u` is the root of an SCC, pop the entire component.
                if (lowlink[u] == dfs_index[u]) {
                    const cur_scc = next_scc;
                    next_scc += 1;
                    var comp_count: usize = 0;
                    while (true) {
                        const w = tarjan_stack.pop().?;
                        on_stack[w] = false;
                        scc_id[w] = cur_scc;
                        cycle_root[w] = u;
                        comp_count += 1;
                        if (w == u) break;
                    }
                    if (comp_count > 1) has_cycles = true;
                }
            }
        }
    }

    // 4. Propagate TLA (`[[AsyncEvaluation]]`) across SCCs in reverse
    //    topological order (Tarjan SCC IDs `0..next_scc-1` already have all
    //    dependency SCCs before dependent SCCs!).
    const scc_is_async = try scratch.alloc(bool, next_scc);
    @memset(scc_is_async, false);
    const scc_members = try scratch.alloc(std.ArrayListUnmanaged(u32), next_scc);
    @memset(scc_members, .empty);
    for (0..n) |i| {
        try scc_members[scc_id[i]].append(scratch, @intCast(i));
    }

    var has_async_modules = false;
    for (0..next_scc) |s| {
        var async_scc = false;
        for (scc_members[s].items) |u| {
            if (inputs[u].is_async) async_scc = true;
            for (dep_lists[u]) |v| {
                if (scc_id[v] != s and scc_is_async[scc_id[v]]) {
                    async_scc = true;
                }
            }
        }
        scc_is_async[s] = async_scc;
        if (async_scc) has_async_modules = true;
    }

    // Build async parent / pending dependency edges per ECMA-262 16.2.1.5.3:
    // - Across SCCs: `u` waits on `cycle_root[v]` of each unique async
    //   dependency SCC so external dependents never unblock before the entire
    //   cyclic TLA SCC finishes settling at its cycle root.
    // - Inside an async SCC: `u` waits on non-back-edge dependencies `v`
    //   (`eval_order[v] < eval_order[u]`) and the SCC's `cycle_root` waits on
    //   every non-root member of its SCC, keeping the wait graph strictly acyclic.
    const pending_async = try scratch.alloc(u32, n);
    @memset(pending_async, 0);
    const async_parents_lists = try scratch.alloc(std.ArrayListUnmanaged(u32), n);
    @memset(async_parents_lists, .empty);
    const pending_eval = try scratch.alloc(u32, n);
    @memset(pending_eval, 0);
    const eval_parents_lists = try scratch.alloc(std.ArrayListUnmanaged(u32), n);
    @memset(eval_parents_lists, .empty);
    const dependents_lists = try scratch.alloc(std.ArrayListUnmanaged(u32), n);
    @memset(dependents_lists, .empty);

    const seen_dep = try scratch.alloc(u32, n);
    @memset(seen_dep, unvisited);
    const seen_eval_dep = try scratch.alloc(u32, n);
    @memset(seen_eval_dep, unvisited);
    const seen_rev_dep = try scratch.alloc(u32, n);
    @memset(seen_rev_dep, unvisited);
    for (0..n) |u_usize| {
        const u: u32 = @intCast(u_usize);
        for (dep_lists[u]) |v| {
            // Exact reverse adjacency for O(V + E) rejection propagation.
            if (seen_rev_dep[v] != u) {
                seen_rev_dep[v] = u;
                try dependents_lists[v].append(scratch, u);
            }
            // Evaluation readiness gate: redirect cross-SCC edges into any
            // multi-node SCC (sync or async) to `cycle_root[v]` so external
            // dependents never become `.ready` before the entire cycle finishes.
            const eval_target_opt: ?u32 = if (scc_id[v] != scc_id[u])
                cycle_root[v]
            else if (eval_order[v] < eval_order[u])
                v
            else
                null;
            if (eval_target_opt) |et| {
                if (seen_eval_dep[et] != u) {
                    seen_eval_dep[et] = u;
                    pending_eval[u] += 1;
                    try eval_parents_lists[et].append(scratch, u);
                }
            }
            if (!scc_is_async[scc_id[v]]) continue;
            const target: u32 = if (scc_id[v] != scc_id[u])
                cycle_root[v]
            else blk: {
                if (eval_order[v] >= eval_order[u]) continue;
                break :blk v;
            };
            if (seen_dep[target] == u) continue;
            seen_dep[target] = u;
            pending_async[u] += 1;
            try async_parents_lists[target].append(scratch, u);
        }
        // Ensure the cycle root of any multi-node SCC waits on every non-root
        // member in its SCC so external dependents waiting on `cycle_root`
        // observe all SCC exports initialized (sync and async cycles alike).
        if (cycle_root[u] == u and scc_members[scc_id[u]].items.len > 1) {
            const is_async_scc = scc_is_async[scc_id[u]];
            for (scc_members[scc_id[u]].items) |member| {
                if (member == u) continue;
                if (is_async_scc and seen_dep[member] != u) {
                    seen_dep[member] = u;
                    pending_async[u] += 1;
                    try async_parents_lists[member].append(scratch, u);
                }
                if (seen_eval_dep[member] != u) {
                    seen_eval_dep[member] = u;
                    pending_eval[u] += 1;
                    try eval_parents_lists[member].append(scratch, u);
                }
            }
        }
    }

    // Sort each module's `async_parents` and `eval_parents` by deterministic `eval_order`.
    const EvalOrderSort = struct {
        order: []const u32,
        fn lessThan(ctx: @This(), a: u32, b: u32) bool {
            return ctx.order[a] < ctx.order[b];
        }
    };
    for (async_parents_lists) |*plist| {
        std.mem.sort(u32, plist.items, EvalOrderSort{ .order = eval_order }, EvalOrderSort.lessThan);
    }
    for (eval_parents_lists) |*plist| {
        std.mem.sort(u32, plist.items, EvalOrderSort{ .order = eval_order }, EvalOrderSort.lessThan);
    }

    // 5. Allocate final graph arena and resolve every static import + namespace.
    const out_arena = try allocator.create(std.heap.ArenaAllocator);
    out_arena.* = std.heap.ArenaAllocator.init(allocator);
    errdefer {
        out_arena.deinit();
        allocator.destroy(out_arena);
    }
    const ga = out_arena.allocator();

    const linked_mods = try ga.alloc(LinkedModule, n);
    const final_eval_seq = try ga.dupe(u32, eval_seq.items);

    const visited_star = try scratch.alloc(u32, n);
    @memset(visited_star, unvisited);
    var peak_resolve_steps: usize = 0;
    var peak_namespace_exports: usize = 0;

    for (inputs, 0..) |inp, u_usize| {
        const u: u32 = @intCast(u_usize);

        // 5a. Resolve every `ImportEntry`.
        const imports = try ga.alloc(ResolvedImportBinding, inp.import_entries.len);
        for (inp.import_entries, 0..) |ie, ii| {
            const dep_idx = dep_lists[u][ie.module_request_index];
            switch (ie.kind) {
                .namespace => {
                    imports[ii] = .{
                        .local_name = try ga.dupe(u8, ie.local_name),
                        .kind = .namespace,
                        .target_module_idx = dep_idx,
                        .target_local_name = "",
                    };
                },
                .default, .named => {
                    const lookup_name = if (ie.kind == .default) "default" else ie.import_name;
                    const res = try resolveExportIterative(scratch, inputs, dep_lists, dep_idx, lookup_name, limits, &peak_resolve_steps);
                    switch (res) {
                        .found => |binding| {
                            imports[ii] = .{
                                .local_name = try ga.dupe(u8, ie.local_name),
                                .kind = if (binding.is_namespace) .namespace else ie.kind,
                                .target_module_idx = binding.module_idx,
                                .target_local_name = if (binding.is_namespace) "" else try ga.dupe(u8, binding.local_name),
                            };
                        },
                        .not_found => return error.UnresolvedExport,
                        .ambiguous => return error.AmbiguousExport,
                    }
                },
            }
        }

        // 5a-2. Validate every `IndirectExportEntry` (`export { a as b } from "./dep"`)
        //       per ECMA-262 16.2.1.6.4 step 1.
        for (inp.indirect_exports) |ie| {
            if (ie.is_namespace) continue;
            const dep_idx = dep_lists[u][ie.module_request_index];
            const res = try resolveExportIterative(scratch, inputs, dep_lists, dep_idx, ie.import_name, limits, &peak_resolve_steps);
            switch (res) {
                .found => {},
                .not_found => return error.UnresolvedExport,
                .ambiguous => return error.AmbiguousExport,
            }
        }

        // 5b. Collect exported names iteratively (ECMA-262 16.2.1.6.2 `GetExportedNames`)
        //     and build UTF-16-sorted `ModuleNamespaceLayout` (10.4.6.12).
        var candidate_names = std.StringHashMapUnmanaged(void).empty;
        var star_queue: std.ArrayListUnmanaged(u32) = .empty;
        try star_queue.append(scratch, u);
        visited_star[u] = u;

        while (star_queue.pop()) |cur| {
            const cmod = &inputs[cur];
            const is_origin = (cur == u);
            for (cmod.local_exports) |le| {
                if (!is_origin and std.mem.eql(u8, le.export_name, "default")) continue;
                try candidate_names.put(scratch, le.export_name, {});
                if (candidate_names.count() > limits.max_namespace_exports) return error.GraphLimitExceeded;
            }
            for (cmod.indirect_exports) |ie| {
                if (!is_origin and std.mem.eql(u8, ie.export_name, "default")) continue;
                try candidate_names.put(scratch, ie.export_name, {});
                if (candidate_names.count() > limits.max_namespace_exports) return error.GraphLimitExceeded;
            }
            for (cmod.star_exports) |req_idx| {
                const next_dep = dep_lists[cur][req_idx];
                if (visited_star[next_dep] != u) {
                    visited_star[next_dep] = u;
                    try star_queue.append(scratch, next_dep);
                }
            }
        }
        if (candidate_names.count() > peak_namespace_exports) {
            peak_namespace_exports = candidate_names.count();
        }

        var ns_slots: std.ArrayListUnmanaged(NamespaceExportSlot) = .empty;
        var it = candidate_names.keyIterator();
        while (it.next()) |name_ptr| {
            const exp_name = name_ptr.*;
            const res = try resolveExportIterative(scratch, inputs, dep_lists, u, exp_name, limits, &peak_resolve_steps);
            switch (res) {
                .found => |binding| {
                    try ns_slots.append(ga, .{
                        .export_name = try ga.dupe(u8, exp_name),
                        .target_module_idx = binding.module_idx,
                        .target_local_name = if (binding.is_namespace) "" else try ga.dupe(u8, binding.local_name),
                        .is_namespace = binding.is_namespace,
                    });
                },
                // Per ECMA-262 10.4.6.12 step 4: ambiguous or unresolvable star
                // exports are excluded from the namespace exotic object.
                .not_found, .ambiguous => {},
            }
        }

        const NsSort = struct {
            fn lessThan(_: void, a: NamespaceExportSlot, b: NamespaceExportSlot) bool {
                return orderUtf16(a.export_name, b.export_name) == .lt;
            }
        };
        std.mem.sort(NamespaceExportSlot, ns_slots.items, {}, NsSort.lessThan);

        linked_mods[u] = .{
            .specifier = try ga.dupe(u8, inp.specifier),
            .is_async = inp.is_async,
            .async_evaluation = scc_is_async[scc_id[u]],
            .scc_id = scc_id[u],
            .cycle_root = cycle_root[u],
            .eval_order = eval_order[u],
            .dependencies = try ga.dupe(u32, dep_lists[u]),
            .imports = imports,
            .namespace = .{ .slots = ns_slots.items },
            .initial_pending_async_deps = pending_async[u],
            .async_parents = try ga.dupe(u32, async_parents_lists[u].items),
            .initial_pending_eval_deps = pending_eval[u],
            .eval_parents = try ga.dupe(u32, eval_parents_lists[u].items),
            .dependents = try ga.dupe(u32, dependents_lists[u].items),
        };
    }

    const final_scc_members = try ga.alloc([]const u32, next_scc);
    for (0..next_scc) |s| {
        final_scc_members[s] = try ga.dupe(u32, scc_members[s].items);
    }

    const est_bytes = @sizeOf(LinkedGraph) + @sizeOf(std.heap.ArenaAllocator) + out_arena.queryCapacity();
    return .{
        .allocator = allocator,
        .arena = out_arena,
        .root_module_idx = root_idx,
        .modules = linked_mods,
        .eval_sequence = final_eval_seq,
        .scc_members = final_scc_members,
        .scc_count = next_scc,
        .has_cycles = has_cycles,
        .has_async_modules = has_async_modules,
        .estimated_bytes = est_bytes,
        .total_edges = total_edges,
        .peak_resolve_steps = peak_resolve_steps,
        .peak_namespace_exports = peak_namespace_exports,
    };
}

/// Per-realm dynamic evaluation state machine driven over a shared immutable
/// `LinkedGraph` (ECMA-262 16.2.1.5.3 TLA `[[AsyncEvaluation]]` scheduling).
pub const EvaluationDriver = struct {
    pub const State = enum(u8) {
        pending,
        ready,
        evaluating_async,
        evaluated,
        rejected,
    };

    allocator: std.mem.Allocator,
    graph: *const LinkedGraph,
    states: []State,
    pending_deps: []u32,
    reject_queue: []u32,
    completed_count: usize = 0,

    pub fn init(allocator: std.mem.Allocator, graph: *const LinkedGraph) std.mem.Allocator.Error!EvaluationDriver {
        const n = graph.modules.len;
        const states = try allocator.alloc(State, n);
        errdefer allocator.free(states);
        const pending_deps = try allocator.alloc(u32, n);
        errdefer allocator.free(pending_deps);
        const reject_queue = try allocator.alloc(u32, n);

        for (graph.modules, 0..) |m, i| {
            pending_deps[i] = m.initial_pending_eval_deps;
            states[i] = if (m.initial_pending_eval_deps == 0) .ready else .pending;
        }
        return .{
            .allocator = allocator,
            .graph = graph,
            .states = states,
            .pending_deps = pending_deps,
            .reject_queue = reject_queue,
        };
    }

    pub fn deinit(self: *EvaluationDriver) void {
        self.allocator.free(self.states);
        self.allocator.free(self.pending_deps);
        self.allocator.free(self.reject_queue);
        self.* = undefined;
    }

    pub fn stateOf(self: *const EvaluationDriver, mod_idx: u32) State {
        return self.states[mod_idx];
    }

    pub fn isComplete(self: *const EvaluationDriver) bool {
        return self.completed_count == self.graph.modules.len;
    }

    /// Collect all currently `.ready` modules in exact deterministic post-order
    /// (`graph.eval_sequence`).
    pub fn collectReady(self: *const EvaluationDriver, out: []u32) usize {
        var count: usize = 0;
        for (self.graph.eval_sequence) |mod_idx| {
            if (self.states[mod_idx] == .ready) {
                if (count >= out.len) break;
                out[count] = mod_idx;
                count += 1;
            }
        }
        return count;
    }

    /// Mark an async module as having suspended on a top-level `await`.
    pub fn markSuspended(self: *EvaluationDriver, mod_idx: u32) void {
        std.debug.assert(self.states[mod_idx] == .ready);
        self.states[mod_idx] = .evaluating_async;
    }

    /// Mark a module as fulfilled (synchronous completion or settled TLA),
    /// unblocking waiting `async_parents` whose `pending_deps` reach 0.
    /// Returns the number of newly unblocked parent modules.
    pub fn markFulfilled(self: *EvaluationDriver, mod_idx: u32) usize {
        if (self.states[mod_idx] == .evaluated or self.states[mod_idx] == .rejected) return 0;
        self.states[mod_idx] = .evaluated;
        self.completed_count += 1;

        var unblocked: usize = 0;
        for (self.graph.modules[mod_idx].eval_parents) |parent_idx| {
            if (self.states[parent_idx] != .pending) continue;
            if (self.pending_deps[parent_idx] > 0) {
                self.pending_deps[parent_idx] -= 1;
            }
            if (self.pending_deps[parent_idx] == 0) {
                self.states[parent_idx] = .ready;
                unblocked += 1;
            }
        }
        return unblocked;
    }

    /// Mark a module as rejected and transitively reject all dependent modules
    /// (`ECMA-262 AsyncModuleExecutionRejected`) in O(V + E) using precomputed
    /// reverse adjacency and SCC member lists.
    /// Returns the total number of modules transitioned to `.rejected`.
    pub fn markRejected(self: *EvaluationDriver, mod_idx: u32) std.mem.Allocator.Error!usize {
        if (self.states[mod_idx] == .rejected or self.states[mod_idx] == .evaluated) return 0;

        // Preallocated queue guarantees infallible, duplicate-free O(V + E)
        // transitive rejection without corrupting state mid-traversal.
        var head: usize = 0;
        var tail: usize = 0;
        self.states[mod_idx] = .rejected;
        self.completed_count += 1;
        self.reject_queue[tail] = mod_idx;
        tail += 1;
        var newly_rejected: usize = 1;

        while (head < tail) {
            const cur = self.reject_queue[head];
            head += 1;
            const cur_mod = &self.graph.modules[cur];
            for (cur_mod.async_parents) |parent_idx| {
                if (self.states[parent_idx] != .rejected and self.states[parent_idx] != .evaluated) {
                    self.states[parent_idx] = .rejected;
                    self.completed_count += 1;
                    self.reject_queue[tail] = parent_idx;
                    tail += 1;
                    newly_rejected += 1;
                }
            }
            for (cur_mod.eval_parents) |eval_parent| {
                if (self.states[eval_parent] != .rejected and self.states[eval_parent] != .evaluated) {
                    self.states[eval_parent] = .rejected;
                    self.completed_count += 1;
                    self.reject_queue[tail] = eval_parent;
                    tail += 1;
                    newly_rejected += 1;
                }
            }
            for (cur_mod.dependents) |dep_parent| {
                if (self.states[dep_parent] != .rejected and self.states[dep_parent] != .evaluated) {
                    self.states[dep_parent] = .rejected;
                    self.completed_count += 1;
                    self.reject_queue[tail] = dep_parent;
                    tail += 1;
                    newly_rejected += 1;
                }
            }
            // Per ECMA-262 AsyncModuleExecutionRejected, rejecting a module in
            // an async cycle also rejects any uncompleted members of the same SCC.
            if (cur_mod.async_evaluation) {
                for (self.graph.scc_members[cur_mod.scc_id]) |member| {
                    if (self.states[member] != .rejected and self.states[member] != .evaluated) {
                        self.states[member] = .rejected;
                        self.completed_count += 1;
                        self.reject_queue[tail] = member;
                        tail += 1;
                        newly_rejected += 1;
                    }
                }
            }
        }
        return newly_rejected;
    }
};

/// Compute a deterministic SHA-256 cache key over all module inputs and `root_idx`.
pub fn computeGraphDigest(inputs: []const ModuleInput, root_idx: u32) [32]u8 {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update("zig-js:module_graph:v1:");
    var u32_buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &u32_buf, root_idx, .little);
    h.update(&u32_buf);
    std.mem.writeInt(u32, &u32_buf, @intCast(inputs.len), .little);
    h.update(&u32_buf);

    for (inputs) |inp| {
        std.mem.writeInt(u32, &u32_buf, @intCast(inp.specifier.len), .little);
        h.update(&u32_buf);
        h.update(inp.specifier);
        h.update(&.{@intFromBool(inp.is_async)});
        h.update(&inp.content_sha256);

        std.mem.writeInt(u32, &u32_buf, @intCast(inp.requested_modules.len), .little);
        h.update(&u32_buf);
        for (inp.requested_modules) |req| {
            std.mem.writeInt(u32, &u32_buf, @intCast(req.specifier.len), .little);
            h.update(&u32_buf);
            h.update(req.specifier);
            std.mem.writeInt(u32, &u32_buf, @intCast(req.attributes.len), .little);
            h.update(&u32_buf);
            for (req.attributes) |attr| {
                std.mem.writeInt(u32, &u32_buf, @intCast(attr.key.len), .little);
                h.update(&u32_buf);
                h.update(attr.key);
                std.mem.writeInt(u32, &u32_buf, @intCast(attr.value.len), .little);
                h.update(&u32_buf);
                h.update(attr.value);
            }
        }
        std.mem.writeInt(u32, &u32_buf, @intCast(inp.import_entries.len), .little);
        h.update(&u32_buf);
        for (inp.import_entries) |ie| {
            std.mem.writeInt(u32, &u32_buf, ie.module_request_index, .little);
            h.update(&u32_buf);
            h.update(&.{@intFromEnum(ie.kind)});
            std.mem.writeInt(u32, &u32_buf, @intCast(ie.import_name.len), .little);
            h.update(&u32_buf);
            h.update(ie.import_name);
            std.mem.writeInt(u32, &u32_buf, @intCast(ie.local_name.len), .little);
            h.update(&u32_buf);
            h.update(ie.local_name);
        }
        std.mem.writeInt(u32, &u32_buf, @intCast(inp.local_exports.len), .little);
        h.update(&u32_buf);
        for (inp.local_exports) |le| {
            std.mem.writeInt(u32, &u32_buf, @intCast(le.export_name.len), .little);
            h.update(&u32_buf);
            h.update(le.export_name);
            std.mem.writeInt(u32, &u32_buf, @intCast(le.local_name.len), .little);
            h.update(&u32_buf);
            h.update(le.local_name);
        }
        std.mem.writeInt(u32, &u32_buf, @intCast(inp.indirect_exports.len), .little);
        h.update(&u32_buf);
        for (inp.indirect_exports) |ie| {
            std.mem.writeInt(u32, &u32_buf, ie.module_request_index, .little);
            h.update(&u32_buf);
            h.update(&.{@intFromBool(ie.is_namespace)});
            std.mem.writeInt(u32, &u32_buf, @intCast(ie.import_name.len), .little);
            h.update(&u32_buf);
            h.update(ie.import_name);
            std.mem.writeInt(u32, &u32_buf, @intCast(ie.export_name.len), .little);
            h.update(&u32_buf);
            h.update(ie.export_name);
        }
        std.mem.writeInt(u32, &u32_buf, @intCast(inp.star_exports.len), .little);
        h.update(&u32_buf);
        for (inp.star_exports) |se| {
            std.mem.writeInt(u32, &u32_buf, se, .little);
            h.update(&u32_buf);
        }
    }
    return h.finalResult();
}

pub const CacheConfig = struct {
    max_graphs: usize = 32,
    max_bytes: usize = 16 * 1024 * 1024,
};

pub const CacheStats = struct {
    hits: u64 = 0,
    misses: u64 = 0,
    evictions: u64 = 0,
    uncached_oversize: u64 = 0,
    current_graphs: usize = 0,
    current_bytes: usize = 0,
    peak_bytes: usize = 0,
};

const CacheEntry = struct {
    allocator: std.mem.Allocator,
    digest: [32]u8,
    estimated_bytes: usize,
    graph: LinkedGraph,
    refcount: std.atomic.Value(usize),
    next_evicted: ?*CacheEntry = null,

    fn retain(self: *CacheEntry) void {
        const prev = self.refcount.fetchAdd(1, .acq_rel);
        std.debug.assert(prev > 0);
    }

    fn release(self: *CacheEntry) void {
        if (self.refcount.fetchSub(1, .acq_rel) == 1) {
            const alloc = self.allocator;
            self.graph.deinit();
            alloc.destroy(self);
        }
    }
};

/// Refcounted handle to a linked immutable `LinkedGraph`. Safe to hold and
/// drive `EvaluationDriver` instances even after LRU eviction or `cache.deinit()`.
pub const LinkedGraphHandle = struct {
    entry: *CacheEntry,

    pub fn graph(self: LinkedGraphHandle) *const LinkedGraph {
        return &self.entry.graph;
    }

    pub fn retain(self: LinkedGraphHandle) LinkedGraphHandle {
        self.entry.retain();
        return self;
    }

    pub fn release(self: LinkedGraphHandle) void {
        self.entry.release();
    }
};

/// Bounded, LRU-evicted, memory-byte-budgeted, thread-safe, refcounted cache
/// of statically linked `LinkedGraph`s (#474 / #480 / #1277).
pub const ModuleGraphCache = struct {
    allocator: std.mem.Allocator,
    config: CacheConfig,
    mutex: std.atomic.Mutex = .unlocked,
    entries: std.ArrayListUnmanaged(*CacheEntry) = .empty,
    current_bytes: usize = 0,
    peak_bytes: usize = 0,
    hits: u64 = 0,
    misses: u64 = 0,
    evictions: u64 = 0,
    uncached_oversize: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, config: CacheConfig) ModuleGraphCache {
        return .{ .allocator = allocator, .config = config };
    }

    fn lock(self: *ModuleGraphCache) void {
        while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
    }

    fn unlock(self: *ModuleGraphCache) void {
        self.mutex.unlock();
    }

    fn promoteToMruLocked(self: *ModuleGraphCache, idx: usize) void {
        if (idx == 0) return;
        const entry = self.entries.items[idx];
        var i = idx;
        while (i > 0) : (i -= 1) {
            self.entries.items[i] = self.entries.items[i - 1];
        }
        self.entries.items[0] = entry;
    }

    pub fn clear(self: *ModuleGraphCache) void {
        while (true) {
            var batch: [32]*CacheEntry = undefined;
            var batch_len: usize = 0;

            self.lock();
            while (self.entries.items.len > 0 and batch_len < batch.len) {
                const entry = self.entries.pop().?;
                self.current_bytes -= entry.estimated_bytes;
                batch[batch_len] = entry;
                batch_len += 1;
            }
            self.unlock();

            for (batch[0..batch_len]) |entry| entry.release();
            if (batch_len == 0) break;
        }
    }

    pub fn deinit(self: *ModuleGraphCache) void {
        self.clear();
        self.lock();
        self.entries.deinit(self.allocator);
        self.unlock();
    }

    pub fn stats(self: *ModuleGraphCache) CacheStats {
        self.lock();
        defer self.unlock();
        return .{
            .hits = self.hits,
            .misses = self.misses,
            .evictions = self.evictions,
            .uncached_oversize = self.uncached_oversize,
            .current_graphs = self.entries.items.len,
            .current_bytes = self.current_bytes,
            .peak_bytes = self.peak_bytes,
        };
    }

    fn checkGraphLimits(graph: *const LinkedGraph, limits: GraphLimits) GraphError!void {
        if (graph.modules.len > limits.max_modules or
            graph.total_edges > limits.max_edges or
            graph.peak_namespace_exports > limits.max_namespace_exports)
            return error.GraphLimitExceeded;
        if (graph.peak_resolve_steps > limits.max_resolve_steps)
            return error.ResolveBudgetExceeded;
    }

    pub fn getOrLink(
        self: *ModuleGraphCache,
        inputs: []const ModuleInput,
        root_idx: u32,
        limits: GraphLimits,
    ) GraphError!LinkedGraphHandle {
        if (inputs.len == 0 or root_idx >= inputs.len) return error.EmptyGraph;
        if (inputs.len > limits.max_modules) return error.GraphLimitExceeded;

        const digest = computeGraphDigest(inputs, root_idx);

        // Fast path: check cache under lock.
        {
            self.lock();
            defer self.unlock();
            for (self.entries.items, 0..) |entry, idx| {
                if (std.mem.eql(u8, &entry.digest, &digest)) {
                    try checkGraphLimits(&entry.graph, limits);
                    self.promoteToMruLocked(idx);
                    entry.retain();
                    self.hits += 1;
                    return .{ .entry = entry };
                }
            }
        }

        // Slow path: link outside lock.
        var linked = try linkGraph(self.allocator, inputs, root_idx, limits);
        errdefer linked.deinit();

        const new_entry = try self.allocator.create(CacheEntry);
        errdefer self.allocator.destroy(new_entry);
        const est_bytes = linked.estimatedBytes();
        new_entry.* = .{
            .allocator = self.allocator,
            .digest = digest,
            .estimated_bytes = est_bytes,
            .graph = linked,
            .refcount = .init(1),
        };

        var evicted_head: ?*CacheEntry = null;
        var duplicate_to_drop: ?*CacheEntry = null;
        var result_entry: *CacheEntry = new_entry;

        {
            self.lock();
            defer self.unlock();
            self.misses += 1;

            var found_existing: ?usize = null;
            for (self.entries.items, 0..) |entry, idx| {
                if (std.mem.eql(u8, &entry.digest, &digest)) {
                    found_existing = idx;
                    break;
                }
            }

            if (found_existing) |idx| {
                const existing = self.entries.items[idx];
                self.promoteToMruLocked(idx);
                existing.retain();
                result_entry = existing;
                duplicate_to_drop = new_entry;
            } else if (self.config.max_graphs == 0 or est_bytes > self.config.max_bytes) {
                self.uncached_oversize += 1;
            } else {
                if (self.entries.ensureTotalCapacity(self.allocator, @min(self.config.max_graphs, self.entries.items.len + 1))) |_| {
                    while (self.entries.items.len > 0 and
                        (self.entries.items.len >= self.config.max_graphs or
                            est_bytes > self.config.max_bytes - self.current_bytes))
                    {
                        const victim = self.entries.pop().?;
                        self.current_bytes -= victim.estimated_bytes;
                        self.evictions += 1;
                        victim.next_evicted = evicted_head;
                        evicted_head = victim;
                    }

                    self.entries.appendAssumeCapacity(new_entry);
                    var i: usize = self.entries.items.len - 1;
                    while (i > 0) : (i -= 1) {
                        self.entries.items[i] = self.entries.items[i - 1];
                    }
                    self.entries.items[0] = new_entry;

                    new_entry.retain();
                    self.current_bytes += est_bytes;
                    if (self.current_bytes > self.peak_bytes) {
                        self.peak_bytes = self.current_bytes;
                    }
                } else |_| {
                    self.uncached_oversize += 1;
                }
            }
        }

        if (duplicate_to_drop) |dup| dup.release();
        while (evicted_head) |victim| {
            evicted_head = victim.next_evicted;
            victim.next_evicted = null;
            victim.release();
        }

        return .{ .entry = result_entry };
    }
};

// ===========================================================================
// Tests (#474 / #493 / #480 / #1277)
// ===========================================================================

test "module_graph: cyclic export*, diamond convergence, ambiguity detection, and UTF-16 namespace sort (#474 / #1277)" {
    const alloc = std.testing.allocator;

    // Graph:
    //   0 (entry): imports { shared, indirectX, * as ns } from 1; exports default, "\u{10000}", "\uE000"
    //   1 (hub):   export * from 2; export * from 3; export { val as indirectX } from 4;
    //   2 (left):  export * from 4; export * from 3; export const dup = 1; export default 99;
    //   3 (right): export * from 4; export * from 2; export const dup = 2;
    //   4 (leaf):  export const shared = 42; export const val = 7;
    //
    // Semantics verified:
    // - `shared` reaches leaf 4 through BOTH left (2) and right (3) -> converges (NOT ambiguous!).
    // - `dup` resolves to 2.dup AND 3.dup -> ambiguous (omitted from hub's namespace, error if imported!).
    // - `default` in 2 is NOT forwarded via `export *` to 1.
    // - Cyclic `export *` between 2 and 3 terminates cleanly.
    // - Supplementary `\u{10000}` (0xD800 0xDC00) sorts BEFORE BMP `\uE000` (0xE000) in UTF-16 order!
    const inputs = [_]ModuleInput{
        .{
            .specifier = "entry.js",
            .requested_modules = &.{.{ .specifier = "hub.js" }},
            .import_entries = &.{
                .{ .module_request_index = 0, .kind = .named, .import_name = "shared", .local_name = "s" },
                .{ .module_request_index = 0, .kind = .named, .import_name = "indirectX", .local_name = "ix" },
                .{ .module_request_index = 0, .kind = .namespace, .local_name = "ns" },
            },
            .local_exports = &.{
                .{ .export_name = "\u{E000}", .local_name = "pua" },
                .{ .export_name = "\u{10000}", .local_name = "astral" },
                .{ .export_name = "default", .local_name = "*default*" },
            },
        },
        .{
            .specifier = "hub.js",
            .requested_modules = &.{
                .{ .specifier = "left.js" },
                .{ .specifier = "right.js" },
                .{ .specifier = "leaf.js" },
            },
            .indirect_exports = &.{
                .{ .module_request_index = 2, .import_name = "val", .export_name = "indirectX" },
            },
            .star_exports = &.{ 0, 1 },
        },
        .{
            .specifier = "left.js",
            .requested_modules = &.{
                .{ .specifier = "leaf.js" },
                .{ .specifier = "right.js" },
            },
            .local_exports = &.{
                .{ .export_name = "dup", .local_name = "dup_left" },
                .{ .export_name = "default", .local_name = "def_left" },
            },
            .star_exports = &.{ 0, 1 },
        },
        .{
            .specifier = "right.js",
            .requested_modules = &.{
                .{ .specifier = "leaf.js" },
                .{ .specifier = "left.js" },
            },
            .local_exports = &.{
                .{ .export_name = "dup", .local_name = "dup_right" },
            },
            .star_exports = &.{ 0, 1 },
        },
        .{
            .specifier = "leaf.js",
            .local_exports = &.{
                .{ .export_name = "shared", .local_name = "shared_leaf" },
                .{ .export_name = "val", .local_name = "val_leaf" },
            },
        },
    };

    var g = try linkGraph(alloc, &inputs, 0, .{});
    defer g.deinit();

    try std.testing.expect(g.has_cycles);
    try std.testing.expect(!g.has_async_modules);
    try std.testing.expectEqual(@as(u32, g.modules[2].scc_id), g.modules[3].scc_id);
    try std.testing.expect(g.modules[4].eval_order < g.modules[1].eval_order);
    try std.testing.expect(g.modules[1].eval_order < g.modules[0].eval_order);

    // Diamond import resolved cleanly to leaf (4).
    const entry_imports = g.modules[0].imports;
    try std.testing.expectEqual(@as(u32, 4), entry_imports[0].target_module_idx);
    try std.testing.expectEqualStrings("shared_leaf", entry_imports[0].target_local_name);
    try std.testing.expectEqual(@as(u32, 4), entry_imports[1].target_module_idx);
    try std.testing.expectEqualStrings("val_leaf", entry_imports[1].target_local_name);
    try std.testing.expectEqual(bytecode_artifact.ImportKind.namespace, entry_imports[2].kind);
    try std.testing.expectEqual(@as(u32, 1), entry_imports[2].target_module_idx);

    // Hub's namespace omits `dup` (ambiguous) and `default` (excluded from export *).
    const hub_ns = g.modules[1].namespace;
    try std.testing.expect(hub_ns.lookup("dup") == null);
    try std.testing.expect(hub_ns.lookup("default") == null);
    try std.testing.expectEqual(@as(u32, 4), hub_ns.lookup("shared").?.target_module_idx);
    try std.testing.expectEqual(@as(u32, 4), hub_ns.lookup("val").?.target_module_idx);
    try std.testing.expectEqual(@as(u32, 4), hub_ns.lookup("indirectX").?.target_module_idx);

    // Entry's namespace sorts `\u{10000}` BEFORE `\uE000` in exact UTF-16 order!
    const entry_ns = g.modules[0].namespace;
    try std.testing.expectEqual(@as(usize, 3), entry_ns.slots.len);
    try std.testing.expectEqualStrings("default", entry_ns.slots[0].export_name);
    try std.testing.expectEqualStrings("\u{10000}", entry_ns.slots[1].export_name);
    try std.testing.expectEqualStrings("\u{E000}", entry_ns.slots[2].export_name);

    // Importing an ambiguous export (`dup`) from hub must fail closed with error.AmbiguousExport.
    var bad_inputs = inputs;
    bad_inputs[0].import_entries = &.{
        .{ .module_request_index = 0, .kind = .named, .import_name = "dup", .local_name = "bad" },
    };
    try std.testing.expectError(error.AmbiguousExport, linkGraph(alloc, &bad_inputs, 0, .{}));

    // Importing `"default"` through `export *` must fail closed with error.UnresolvedExport.
    bad_inputs[0].import_entries = &.{
        .{ .module_request_index = 0, .kind = .default, .local_name = "badDef" },
    };
    try std.testing.expectError(error.UnresolvedExport, linkGraph(alloc, &bad_inputs, 0, .{}));
}

test "module_graph: TLA AsyncEvaluation scheduling, deterministic parent unblocking, and rejection propagation (#474 / #1277)" {
    const alloc = std.testing.allocator;

    // Graph:
    //   0 (app):     depends on 1 (tla_a), 2 (tla_b), 3 (sync_leaf)
    //   1 (tla_a):   is_async = true
    //   2 (tla_b):   is_async = true, depends on 3 (sync_leaf)
    //   3 (sync_leaf): sync
    const inputs = [_]ModuleInput{
        .{
            .specifier = "app.js",
            .requested_modules = &.{
                .{ .specifier = "tla_a.js" },
                .{ .specifier = "tla_b.js" },
                .{ .specifier = "sync_leaf.js" },
            },
        },
        .{ .specifier = "tla_a.js", .is_async = true },
        .{
            .specifier = "tla_b.js",
            .is_async = true,
            .requested_modules = &.{.{ .specifier = "sync_leaf.js" }},
        },
        .{ .specifier = "sync_leaf.js", .is_async = false },
    };

    var g = try linkGraph(alloc, &inputs, 0, .{});
    defer g.deinit();

    try std.testing.expect(g.has_async_modules);
    try std.testing.expect(g.modules[0].async_evaluation);
    try std.testing.expect(g.modules[1].async_evaluation);
    try std.testing.expect(g.modules[2].async_evaluation);
    try std.testing.expect(!g.modules[3].async_evaluation);
    try std.testing.expectEqual(@as(u32, 2), g.modules[0].initial_pending_async_deps);

    // 1. Fulfill path: sync_leaf and tla_a start ready; tla_b waits on sync_leaf;
    //    app waits until sync_leaf, tla_a, and tla_b all settle.
    var drv = try EvaluationDriver.init(alloc, &g);
    defer drv.deinit();

    var ready_buf: [8]u32 = undefined;
    try std.testing.expectEqual(@as(usize, 2), drv.collectReady(&ready_buf));
    try std.testing.expectEqual(EvaluationDriver.State.pending, drv.stateOf(0));
    try std.testing.expectEqual(EvaluationDriver.State.pending, drv.stateOf(2));

    try std.testing.expectEqual(@as(usize, 1), drv.markFulfilled(3)); // sync_leaf finishes -> unblocks tla_b
    try std.testing.expectEqual(EvaluationDriver.State.ready, drv.stateOf(2));
    drv.markSuspended(1);
    drv.markSuspended(2);
    try std.testing.expectEqual(@as(usize, 0), drv.markFulfilled(1)); // app still waits on tla_b
    try std.testing.expectEqual(EvaluationDriver.State.pending, drv.stateOf(0));
    try std.testing.expectEqual(@as(usize, 1), drv.markFulfilled(2)); // app unblocks!
    try std.testing.expectEqual(EvaluationDriver.State.ready, drv.stateOf(0));
    _ = drv.markFulfilled(0);
    try std.testing.expect(drv.isComplete());

    // 2. Reject path: rejecting tla_a transitively rejects app; tla_b remains pending on sync_leaf.
    var drv2 = try EvaluationDriver.init(alloc, &g);
    defer drv2.deinit();
    drv2.markSuspended(1);
    const rej = try drv2.markRejected(1);
    try std.testing.expectEqual(@as(usize, 2), rej);
    try std.testing.expectEqual(EvaluationDriver.State.rejected, drv2.stateOf(1));
    try std.testing.expectEqual(EvaluationDriver.State.rejected, drv2.stateOf(0));
    try std.testing.expectEqual(EvaluationDriver.State.pending, drv2.stateOf(2));
}

test "module_graph: iterative 2000-node deep chain avoids stack overflow and enforces GraphLimits (#493 / #1277)" {
    const alloc = std.testing.allocator;
    const depth: usize = 2000;

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    const inputs = try a.alloc(ModuleInput, depth);
    for (0..depth) |i| {
        const spec = try std.fmt.allocPrint(a, "m_{d}.js", .{i});
        const reqs = if (i + 1 < depth) blk: {
            const next_spec = try std.fmt.allocPrint(a, "m_{d}.js", .{i + 1});
            const r = try a.alloc(bytecode_artifact.ModuleRequest, 1);
            r[0] = .{ .specifier = next_spec };
            break :blk r;
        } else &[_]bytecode_artifact.ModuleRequest{};

        const stars = if (i + 1 < depth) &[_]u32{0} else &[_]u32{};
        const locals = if (i + 1 == depth) &[_]bytecode_artifact.LocalExportEntry{
            .{ .export_name = "leafVal", .local_name = "leafVal" },
        } else &[_]bytecode_artifact.LocalExportEntry{};

        inputs[i] = .{
            .specifier = spec,
            .requested_modules = reqs,
            .star_exports = stars,
            .local_exports = locals,
        };
    }

    // Tight max_resolve_steps budget must fail closed cleanly.
    try std.testing.expectError(
        error.ResolveBudgetExceeded,
        linkGraph(alloc, inputs, 0, .{ .max_modules = 4096, .max_edges = 4096, .max_resolve_steps = 50 }),
    );

    // Full 2000-deep chain links iteratively without recursion overflow!
    var g = try linkGraph(alloc, inputs, 0, .{ .max_modules = 4096, .max_edges = 4096, .max_resolve_steps = 65536 });
    defer g.deinit();

    try std.testing.expectEqual(depth, g.modules.len);
    try std.testing.expect(!g.has_cycles);
    try std.testing.expectEqual(@as(u32, depth - 1), g.eval_sequence[0]);
    try std.testing.expectEqual(@as(u32, 0), g.eval_sequence[depth - 1]);
    try std.testing.expectEqual(@as(u32, depth - 1), g.modules[0].namespace.lookup("leafVal").?.target_module_idx);
}

test "module_graph: bounded concurrent ModuleGraphCache LRU, oversize bypass, and TSan stress (#474 / #480 / #1277)" {
    const alloc = std.testing.allocator;

    const graphs = [3][2]ModuleInput{
        .{
            .{
                .specifier = "a0.js",
                .requested_modules = &.{.{ .specifier = "b0.js" }},
                .import_entries = &.{.{ .module_request_index = 0, .kind = .named, .import_name = "x", .local_name = "x" }},
            },
            .{ .specifier = "b0.js", .local_exports = &.{.{ .export_name = "x", .local_name = "x" }} },
        },
        .{
            .{
                .specifier = "a1.js",
                .requested_modules = &.{.{ .specifier = "b1.js" }},
                .import_entries = &.{.{ .module_request_index = 0, .kind = .named, .import_name = "y", .local_name = "y" }},
            },
            .{ .specifier = "b1.js", .local_exports = &.{.{ .export_name = "y", .local_name = "y" }} },
        },
        .{
            .{
                .specifier = "a2.js",
                .requested_modules = &.{.{ .specifier = "b2.js" }},
                .import_entries = &.{.{ .module_request_index = 0, .kind = .named, .import_name = "z", .local_name = "z" }},
            },
            .{ .specifier = "b2.js", .local_exports = &.{.{ .export_name = "z", .local_name = "z" }} },
        },
    };

    var cache = ModuleGraphCache.init(alloc, .{ .max_graphs = 2, .max_bytes = 4 * 1024 * 1024 });

    const Worker = struct {
        cache: *ModuleGraphCache,
        graphs: *const [3][2]ModuleInput,
        tid: usize,
        failed: std.atomic.Value(bool) = .init(false),

        fn run(self: *@This()) void {
            const t_alloc = std.heap.page_allocator;
            for (0..32) |iter| {
                const idx = (self.tid + iter) % 3;
                const handle = self.cache.getOrLink(&self.graphs[idx], 0, .{}) catch {
                    self.failed.store(true, .release);
                    return;
                };
                defer handle.release();

                var drv = EvaluationDriver.init(t_alloc, handle.graph()) catch {
                    self.failed.store(true, .release);
                    return;
                };
                defer drv.deinit();
                _ = drv.markFulfilled(1);
                _ = drv.markFulfilled(0);
                if (!drv.isComplete()) {
                    self.failed.store(true, .release);
                    return;
                }
            }
        }
    };

    var workers: [4]Worker = undefined;
    var threads: [4]std.Thread = undefined;
    for (0..4) |t| {
        workers[t] = .{ .cache = &cache, .graphs = &graphs, .tid = t };
        threads[t] = try std.Thread.spawn(.{}, Worker.run, .{&workers[t]});
    }
    for (&threads) |t| t.join();
    for (&workers) |*w| try std.testing.expect(!w.failed.load(.acquire));

    const st = cache.stats();
    try std.testing.expect(st.current_graphs <= 2);
    try std.testing.expect(st.hits + st.misses >= 4 * 32);

    // Detached handle survives cache.deinit() cleanly.
    const detached = try cache.getOrLink(&graphs[0], 0, .{});
    defer detached.release();
    cache.deinit();
    try std.testing.expectEqualStrings("a0.js", detached.graph().modules[0].specifier);

    // Oversize bypass does not exceed cache byte budget.
    var tiny = ModuleGraphCache.init(alloc, .{ .max_graphs = 4, .max_bytes = 32 });
    defer tiny.deinit();
    const h_over = try tiny.getOrLink(&graphs[0], 0, .{});
    defer h_over.release();
    try std.testing.expectEqual(@as(usize, 0), tiny.stats().current_graphs);
    try std.testing.expectEqual(@as(u64, 1), tiny.stats().uncached_oversize);
}
