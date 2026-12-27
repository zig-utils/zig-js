//! Portable, versioned, SHA-256-verified JS bytecode artifact codec (#499 / #498 / #1218).
//!
//! Connects `src/artifact_format.zig` (`ZJSB` `.js_bytecode` container) end-to-end
//! to `bc.Chunk` (`src/bytecode.zig`):
//! - Deterministic `encodeChunk(...)`: serializes all portable `bc.Chunk` state
//!   (instructions, primitive/string constants, deduplicated UTF-8 names & debug
//!   local names, parameter/rest/arguments/mapped/lexical/uncaptured layouts,
//!   `environment_declarations`, `binding_reference_plans`, `direct_eval_plans`,
//!   `call_sites`, and `evaluation_sites`) into a portable `ZJSB` `.js_bytecode`
//!   artifact (`target_abi = null`, `cpu_features = 0`).
//! - Refuses raw heap objects (`error.UnsupportedConstant`) and AST-coupled chunk
//!   tables (`fns`, `patterns`, `classes`, `templates`, `debug_sites`:
//!   `error.UnsupportedAstDependency`) rather than ever serializing a raw pointer.
//! - Folds a comptime SHA-256 fingerprint of every `bc.Op` enum name & numeric
//!   tag into `defaultCompatibilityKey(...)` so any ISA change fails closed.
//! - Fail-closed `decodeChunk(...)`: validates `ZJSB` header, SHA-256,
//!   `CompatibilityKey`, UTF-8, and `ResourceLimits` BEFORE allocating chunk
//!   tables; then validates every opcode tag, jump/handler target PC bound,
//!   constant/name/local/scratch/plan operand index bound, parameter/slot index
//!   bound, and sorted `call_sites`/`evaluation_sites` spans; finally calls
//!   `Chunk.finalize()` to allocate fresh realm-isolated `InlineCache` and
//!   `OptimizerBinaryProfile` tables.

const std = @import("std");
const artifact_format = @import("artifact_format.zig");
const bc = @import("bytecode.zig");
const value = @import("value.zig");

const Value = value.Value;

pub const semantics_version: u32 = 1;
pub const payload_version: u16 = 1;

pub const BytecodeArtifactError = artifact_format.CodecError || error{
    UnsupportedConstant,
    UnsupportedAstDependency,
    NonPortableCompatibilityKey,
    MalformedBytecodePayload,
    InvalidOpcode,
    InvalidJumpTarget,
    InvalidOperandIndex,
    InvalidSlotMetadata,
    InvalidSiteTable,
    InvalidSourceLoc,
    InvalidModuleMetadata,
    InvalidModuleRequestIndex,
    DuplicateExportName,
    DuplicateImportBinding,
    StringMaterializerRequired,
};

/// Deterministic 16-byte fingerprint of the `bc.Op` instruction set (every
/// variant name and numeric tag in declaration order). Any opcode addition,
/// removal, rename, or renumbering changes this fingerprint at comptime.
pub const opcode_schema_fingerprint: [16]u8 = blk: {
    @setEvalBranchQuota(1_000_000);
    const info = @typeInfo(bc.Op).@"enum";
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update("zig-js:bc.Op:v1:");
    for (info.field_names, info.field_values) |name, tag| {
        hasher.update(name);
        hasher.update("=");
        var tag_buf: [2]u8 = undefined;
        std.mem.writeInt(u16, &tag_buf, @intCast(tag), .little);
        hasher.update(&tag_buf);
        hasher.update(";");
    }
    const digest = hasher.finalResult();
    break :blk digest[0..16].*;
};

/// Construct a portable `CompatibilityKey` pinned to the current bytecode ISA
/// schema and caller-supplied `feature_flags`.
pub fn defaultCompatibilityKey(feature_flags: u64) artifact_format.CompatibilityKey {
    return .{
        .engine_semantics_version = semantics_version,
        .feature_flags = feature_flags,
        .target_abi = null,
        .cpu_features = 0,
        .deps_fingerprint = opcode_schema_fingerprint,
    };
}

/// Optional callback used by `decodeChunk` to intern/allocate GC-managed
/// `StringCell` constants into a live realm. When `null`, `decodeChunk`
/// allocates string constants directly in `chunk_arena` via `Value.strAlloc`.
pub const StringMaterializer = struct {
    ctx: ?*anyopaque = null,
    materialize: *const fn (ctx: ?*anyopaque, utf8: []const u8) std.mem.Allocator.Error!Value,
};

const StringPoolBuilder = struct {
    allocator: std.mem.Allocator,
    list: std.ArrayListUnmanaged([]const u8) = .empty,
    index: std.StringHashMapUnmanaged(u32) = .empty,
    owned: std.ArrayListUnmanaged([]u8) = .empty,

    fn deinit(self: *StringPoolBuilder) void {
        for (self.owned.items) |buf| self.allocator.free(buf);
        self.owned.deinit(self.allocator);
        self.list.deinit(self.allocator);
        self.index.deinit(self.allocator);
    }

    fn intern(self: *StringPoolBuilder, s: []const u8) !u32 {
        if (!artifact_format.isValidWtf8(s)) return error.InvalidUtf8;
        if (self.index.get(s)) |existing| return existing;
        const idx = std.math.cast(u32, self.list.items.len) orelse return error.ResourceLimitExceeded;
        try self.list.append(self.allocator, s);
        try self.index.put(self.allocator, s, idx);
        return idx;
    }

    fn internOwned(self: *StringPoolBuilder, s: []u8) !u32 {
        var owned_transferred = false;
        errdefer if (!owned_transferred) self.allocator.free(s);
        if (!artifact_format.isValidWtf8(s)) return error.InvalidUtf8;
        if (self.index.get(s)) |existing| {
            self.allocator.free(s);
            owned_transferred = true;
            return existing;
        }
        const idx = std.math.cast(u32, self.list.items.len) orelse return error.ResourceLimitExceeded;
        try self.owned.append(self.allocator, s);
        owned_transferred = true;
        try self.list.append(self.allocator, s);
        try self.index.put(self.allocator, s, idx);
        return idx;
    }
};

fn writeU8(out: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator, v: u8) !void {
    try out.append(alloc, v);
}

fn writeU16(out: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator, v: u16) !void {
    var buf: [2]u8 = undefined;
    std.mem.writeInt(u16, &buf, v, .little);
    try out.appendSlice(alloc, &buf);
}

fn writeU32(out: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator, v: u32) !void {
    var buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &buf, v, .little);
    try out.appendSlice(alloc, &buf);
}

fn writeOptU32(out: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator, v: ?u32) !void {
    if (v) |inner| {
        try writeU8(out, alloc, 1);
        try writeU32(out, alloc, inner);
    } else {
        try writeU8(out, alloc, 0);
    }
}

fn writeU32Slice(out: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator, slice: []const u32) !void {
    try writeU32(out, alloc, std.math.cast(u32, slice.len) orelse return error.ResourceLimitExceeded);
    for (slice) |item| try writeU32(out, alloc, item);
}

const Reader = struct {
    data: []const u8,
    pos: usize = 0,

    fn readU8(self: *Reader) BytecodeArtifactError!u8 {
        if (self.data.len - self.pos < 1) return error.MalformedBytecodePayload;
        const v = self.data[self.pos];
        self.pos += 1;
        return v;
    }

    fn readU16(self: *Reader) BytecodeArtifactError!u16 {
        if (self.data.len - self.pos < 2) return error.MalformedBytecodePayload;
        const v = std.mem.readInt(u16, self.data[self.pos..][0..2], .little);
        self.pos += 2;
        return v;
    }

    fn readU32(self: *Reader) BytecodeArtifactError!u32 {
        if (self.data.len - self.pos < 4) return error.MalformedBytecodePayload;
        const v = std.mem.readInt(u32, self.data[self.pos..][0..4], .little);
        self.pos += 4;
        return v;
    }

    fn readBool(self: *Reader) BytecodeArtifactError!bool {
        return switch (try self.readU8()) {
            0 => false,
            1 => true,
            else => error.MalformedBytecodePayload,
        };
    }

    fn readOptU32(self: *Reader) BytecodeArtifactError!?u32 {
        return switch (try self.readU8()) {
            0 => null,
            1 => try self.readU32(),
            else => error.MalformedBytecodePayload,
        };
    }

    fn readU32Slice(self: *Reader, arena: std.mem.Allocator, max_items: usize) BytecodeArtifactError![]const u32 {
        const len = try self.readU32();
        if (len == 0) return &.{};
        if (len > max_items or @as(usize, len) * 4 > self.data.len - self.pos)
            return error.MalformedBytecodePayload;
        const dst = try arena.alloc(u32, len);
        for (dst) |*item| item.* = try self.readU32();
        return dst;
    }
};

fn strAt(strings: []const []u8, idx: u32) BytecodeArtifactError![]const u8 {
    if (idx >= strings.len) return error.InvalidOperandIndex;
    return strings[idx];
}

fn dupeStr(arena: std.mem.Allocator, s: []const u8) ![]const u8 {
    if (s.len == 0) return "";
    return try arena.dupe(u8, s);
}

/// Encode a portable `bc.Chunk` into a deterministic, SHA-256-protected `ZJSB`
/// (`.js_bytecode`) byte slice owned by `allocator`.
pub fn encodeChunk(
    allocator: std.mem.Allocator,
    chunk: *const bc.Chunk,
    compat: artifact_format.CompatibilityKey,
    limits: artifact_format.ResourceLimits,
) BytecodeArtifactError![]u8 {
    return encodeChunkWithSourceMap(allocator, chunk, &.{}, compat, limits);
}

/// Validate a portable source-location table against `code_len`: PCs must be
/// strictly increasing and `< code_len`, and 1-based `line` / `column` must be
/// non-zero.
pub fn validateSourceLocs(source_locs: []const artifact_format.SourceLoc, code_len: usize) BytecodeArtifactError!void {
    for (source_locs, 0..) |loc, i| {
        if (loc.pc >= code_len or loc.line == 0 or loc.column == 0) return error.InvalidSourceLoc;
        if (i != 0 and source_locs[i - 1].pc >= loc.pc) return error.InvalidSourceLoc;
    }
}

/// Binary-search a validated sorted `source_locs` table for the latest entry with
/// `entry.pc <= pc` (standard stack-trace / debugger line-map lookup in O(log N)).
pub fn lookupSourceLoc(source_locs: []const artifact_format.SourceLoc, pc: u32) ?artifact_format.SourceLoc {
    if (source_locs.len == 0) return null;
    var lo: usize = 0;
    var hi: usize = source_locs.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (source_locs[mid].pc <= pc) {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    return if (lo == 0) null else source_locs[lo - 1];
}

/// Encode a portable `bc.Chunk` together with a validated sorted `SourceLoc`
/// table into a deterministic, SHA-256-protected `ZJSB` (`.js_bytecode`) blob.
pub fn encodeChunkWithSourceMap(
    allocator: std.mem.Allocator,
    chunk: *const bc.Chunk,
    source_locs: []const artifact_format.SourceLoc,
    compat: artifact_format.CompatibilityKey,
    limits: artifact_format.ResourceLimits,
) BytecodeArtifactError![]u8 {
    if (compat.target_abi != null or compat.cpu_features != 0)
        return error.NonPortableCompatibilityKey;

    try validateSourceLocs(source_locs, chunk.code.items.len);

    // Never serialize raw AST pointers or nested AST-bound function templates.
    if (chunk.fns.items.len != 0 or chunk.patterns.items.len != 0 or
        chunk.classes.items.len != 0 or chunk.templates.items.len != 0)
        return error.UnsupportedAstDependency;

    var pool = StringPoolBuilder{ .allocator = allocator };
    defer pool.deinit();

    // 1. Convert constant pool (primitives + UTF-8 string refs only; reject raw objects).
    const consts = try allocator.alloc(artifact_format.Constant, chunk.consts.items.len);
    defer allocator.free(consts);
    for (chunk.consts.items, 0..) |v, i| {
        if (v.isUndefined()) {
            consts[i] = .undef;
        } else if (v.isNull()) {
            consts[i] = .null_val;
        } else if (v.isBoolean()) {
            consts[i] = .{ .bool_val = v.asBool() };
        } else if (v.isNumber()) {
            const canonical = Value.num(v.asNum());
            consts[i] = .{ .f64_bits = canonical.rawBits() };
        } else if (v.isString()) {
            const wtf8 = try v.asWtf8Owned(allocator);
            const s_idx = try pool.internOwned(wtf8);
            consts[i] = .{ .string_ref = s_idx };
        } else {
            return error.UnsupportedConstant;
        }
    }

    // 2. Serialize portable Chunk metadata + instruction stream into `code` payload.
    var payload: std.ArrayListUnmanaged(u8) = .empty;
    defer payload.deinit(allocator);

    try writeU16(&payload, allocator, payload_version);
    const flags: u8 =
        (@as(u8, @intFromBool(chunk.inline_calls_safe)) << 0) |
        (@as(u8, @intFromBool(chunk.is_derived_constructor)) << 1) |
        (@as(u8, @intFromBool(chunk.has_non_simple_parameters)) << 2) |
        (@as(u8, @intFromBool(chunk.program_repeats_environments)) << 3) |
        (@as(u8, @intFromBool(chunk.environment_declarations.is_script)) << 4);
    try writeU8(&payload, allocator, flags);
    try writeU8(&payload, allocator, 0); // reserved

    try writeU32(&payload, allocator, chunk.param_count);
    try writeU32(&payload, allocator, chunk.local_count);
    try writeU32(&payload, allocator, chunk.scratch_count);
    try writeOptU32(&payload, allocator, chunk.rest_parameter_index);
    try writeOptU32(&payload, allocator, chunk.arguments_slot);
    try writeOptU32(&payload, allocator, chunk.parameter_direct_eval_plan);

    try writeU32Slice(&payload, allocator, chunk.parameter_slots);
    try writeU32Slice(&payload, allocator, chunk.destructuring_parameter_indices);
    try writeU32Slice(&payload, allocator, chunk.default_parameter_indices);
    try writeU32Slice(&payload, allocator, chunk.mapped_parameter_indices);
    try writeU32Slice(&payload, allocator, chunk.lexical_slots);
    try writeU32Slice(&payload, allocator, chunk.frame_capture_layout.uncaptured_slots);

    // Names pool indices
    try writeU32(&payload, allocator, std.math.cast(u32, chunk.names.items.len) orelse return error.ResourceLimitExceeded);
    for (chunk.names.items) |name| try writeU32(&payload, allocator, try pool.intern(name));

    // Debug local names
    try writeU32(&payload, allocator, std.math.cast(u32, chunk.debug_local_names.len) orelse return error.ResourceLimitExceeded);
    for (chunk.debug_local_names) |name| try writeU32(&payload, allocator, try pool.intern(name));

    // Environment declarations
    const ed = chunk.environment_declarations;
    try writeU32(&payload, allocator, std.math.cast(u32, ed.lexical.len) orelse return error.ResourceLimitExceeded);
    for (ed.lexical) |lex| {
        try writeU32(&payload, allocator, try pool.intern(lex.name));
        try writeU8(&payload, allocator, @intFromBool(lex.immutable));
    }
    try writeU32(&payload, allocator, std.math.cast(u32, ed.functions.len) orelse return error.ResourceLimitExceeded);
    for (ed.functions) |fn_name| try writeU32(&payload, allocator, try pool.intern(fn_name));
    try writeU32(&payload, allocator, std.math.cast(u32, ed.variables.len) orelse return error.ResourceLimitExceeded);
    for (ed.variables) |var_name| try writeU32(&payload, allocator, try pool.intern(var_name));
    try writeU32(&payload, allocator, std.math.cast(u32, ed.annex_b.len) orelse return error.ResourceLimitExceeded);
    for (ed.annex_b) |ab| {
        try writeU32(&payload, allocator, try pool.intern(ab.name));
        try writeU8(&payload, allocator, @intFromBool(ab.create_binding));
    }

    // Binding reference plans
    try writeU32(&payload, allocator, std.math.cast(u32, chunk.binding_reference_plans.items.len) orelse return error.ResourceLimitExceeded);
    for (chunk.binding_reference_plans.items) |plan| {
        try writeU32(&payload, allocator, plan.name_index);
        try writeU32(&payload, allocator, plan.environment_depth);
        try writeOptU32(&payload, allocator, plan.direct_eval_frame_depth);
        try writeU16(&payload, allocator, @intFromEnum(plan.fallback.op));
        try writeU32(&payload, allocator, plan.fallback.a);
        try writeU32(&payload, allocator, plan.fallback.b);
    }

    // Direct eval plans
    try writeU32(&payload, allocator, std.math.cast(u32, chunk.direct_eval_plans.items.len) orelse return error.ResourceLimitExceeded);
    for (chunk.direct_eval_plans.items) |plan| {
        try writeU32(&payload, allocator, plan.current_environment_depth);
        try writeU32(&payload, allocator, std.math.cast(u32, plan.scopes.len) orelse return error.ResourceLimitExceeded);
        for (plan.scopes) |scope| {
            try writeU8(&payload, allocator, @intFromEnum(scope.kind));
            const sflags: u8 =
                (@as(u8, @intFromBool(scope.declaration_target)) << 0) |
                (@as(u8, @intFromBool(scope.is_catch_param)) << 1);
            try writeU8(&payload, allocator, sflags);
            try writeU32(&payload, allocator, scope.frame_depth);
            try writeU32(&payload, allocator, scope.environment_depth);
            try writeU32(&payload, allocator, std.math.cast(u32, scope.bindings.len) orelse return error.ResourceLimitExceeded);
            for (scope.bindings) |binding| {
                try writeU32(&payload, allocator, try pool.intern(binding.name));
                try writeU32(&payload, allocator, binding.slot);
                const bflags: u8 =
                    (@as(u8, @intFromBool(binding.lexical)) << 0) |
                    (@as(u8, @intFromBool(binding.immutable)) << 1) |
                    (@as(u8, @intFromBool(binding.tdz_checked)) << 2) |
                    (@as(u8, @intFromBool(binding.mapped_parameter)) << 3);
                try writeU8(&payload, allocator, bflags);
            }
        }
        try writeU32(&payload, allocator, std.math.cast(u32, plan.frame_boundaries.len) orelse return error.ResourceLimitExceeded);
        for (plan.frame_boundaries) |fb| {
            try writeU32(&payload, allocator, fb.child_frame_depth);
            try writeU32(&payload, allocator, fb.environment_depth);
        }
    }

    // Call sites & evaluation sites
    try writeU32(&payload, allocator, std.math.cast(u32, chunk.call_sites.items.len) orelse return error.ResourceLimitExceeded);
    for (chunk.call_sites.items) |entry| {
        try writeU32(&payload, allocator, entry.instruction);
        try writeU32(&payload, allocator, try pool.intern(entry.span.text));
        try writeU32(&payload, allocator, entry.span.callee_len);
        try writeU8(&payload, allocator, @intFromEnum(entry.span.kind));
    }
    try writeU32(&payload, allocator, std.math.cast(u32, chunk.evaluation_sites.items.len) orelse return error.ResourceLimitExceeded);
    for (chunk.evaluation_sites.items) |entry| {
        try writeU32(&payload, allocator, entry.instruction);
        try writeU32(&payload, allocator, try pool.intern(entry.span.text));
    }

    // Canonical instruction stream: 10 bytes per instruction (u16 op, u32 a, u32 b)
    try writeU32(&payload, allocator, std.math.cast(u32, chunk.code.items.len) orelse return error.ResourceLimitExceeded);
    for (chunk.code.items) |inst| {
        try writeU16(&payload, allocator, @intFromEnum(inst.op));
        try writeU32(&payload, allocator, inst.a);
        try writeU32(&payload, allocator, inst.b);
    }

    return try artifact_format.encode(allocator, .{
        .kind = .js_bytecode,
        .compat = compat,
        .strings = pool.list.items,
        .constants = consts,
        .code = payload.items,
        .source_locs = source_locs,
    }, limits);
}

pub const max_chunk_slots: u32 = 65536;

/// Validate every decoded instruction's opcode operands and structural chunk
/// invariants so hostile or corrupted artifacts can never publish out-of-bounds
/// jump targets, pool indices, or slot references.
pub fn validateChunk(chunk: *const bc.Chunk) BytecodeArtifactError!void {
    const code_len = chunk.code.items.len;
    const const_len = chunk.consts.items.len;
    const name_len = chunk.names.items.len;
    const local_count = chunk.local_count;
    const scratch_count = chunk.scratch_count;
    const binding_plan_len = chunk.binding_reference_plans.items.len;
    const eval_plan_len = chunk.direct_eval_plans.items.len;

    if (local_count > max_chunk_slots or scratch_count > max_chunk_slots)
        return error.ResourceLimitExceeded;
    if (chunk.debug_sites.items.len != 0)
        return error.UnsupportedAstDependency;
    if (chunk.param_count > local_count) return error.InvalidSlotMetadata;
    if (chunk.rest_parameter_index) |ri| {
        if (ri >= chunk.parameter_slots.len) return error.InvalidSlotMetadata;
    }
    if (chunk.arguments_slot) |as| {
        if (as >= local_count) return error.InvalidSlotMetadata;
    }
    if (chunk.parameter_direct_eval_plan) |ep| {
        if (ep >= eval_plan_len) return error.InvalidSlotMetadata;
    }
    for (chunk.parameter_slots) |slot| if (slot >= local_count) return error.InvalidSlotMetadata;
    for (chunk.destructuring_parameter_indices) |idx| if (idx >= chunk.parameter_slots.len) return error.InvalidSlotMetadata;
    for (chunk.default_parameter_indices) |idx| if (idx >= chunk.parameter_slots.len) return error.InvalidSlotMetadata;
    if (chunk.mapped_parameter_indices.len != 0 and chunk.mapped_parameter_indices.len > local_count)
        return error.InvalidSlotMetadata;
    for (chunk.mapped_parameter_indices) |param_idx| {
        if (param_idx != std.math.maxInt(u32) and param_idx >= chunk.param_count)
            return error.InvalidSlotMetadata;
    }
    for (chunk.lexical_slots) |slot| if (slot >= local_count) return error.InvalidSlotMetadata;
    for (chunk.frame_capture_layout.uncaptured_slots) |slot| if (slot >= local_count) return error.InvalidSlotMetadata;
    if (chunk.debug_local_names.len != 0 and chunk.debug_local_names.len > local_count)
        return error.InvalidSlotMetadata;

    const max_upval_depth: u32 = 1024;
    var total_env_enters: u32 = 0;
    var total_class_strict_enters: u32 = 0;
    var total_handler_pushes: u32 = 0;
    var total_push_completions: u32 = 0;
    var has_init_declarations = false;
    for (chunk.code.items) |inst| {
        switch (inst.op) {
            .enter_block => {
                total_env_enters +|= 1;
                if ((inst.a & bc.block_environment_class) != 0) total_class_strict_enters +|= 1;
            },
            .enter_with => total_env_enters +|= 1,
            .push_handler, .push_handler_catch, .push_handler_outer => total_handler_pushes +|= 1,
            .push_completion => total_push_completions +|= 1,
            .init_declarations => has_init_declarations = true,
            else => {},
        }
    }

    for (chunk.binding_reference_plans.items) |plan| {
        if (plan.name_index >= name_len) return error.InvalidOperandIndex;
        if (plan.environment_depth != bc.delete_name_full_environment_depth and plan.environment_depth > total_env_enters)
            return error.InvalidOperandIndex;
        if (plan.direct_eval_frame_depth) |d| {
            if (d > max_upval_depth) return error.InvalidOperandIndex;
        }
        switch (plan.fallback.op) {
            .load_var, .store_var => {
                if (plan.environment_depth != bc.delete_name_full_environment_depth or plan.fallback.a >= name_len)
                    return error.InvalidOperandIndex;
            },
            .load_local,
            .load_local_mapped,
            .load_local_lexical,
            .store_local,
            .store_local_mapped,
            .store_local_lexical,
            => if (plan.fallback.a >= local_count) return error.InvalidOperandIndex,
            .load_upval,
            .load_upval_mapped,
            .load_upval_lexical,
            .store_upval,
            .store_upval_mapped,
            .store_upval_lexical,
            => {
                const slot = if (plan.fallback.op == .store_upval_lexical)
                    plan.fallback.b & ~(@as(u32, 1) << 31)
                else
                    plan.fallback.b;
                if (plan.fallback.a > max_upval_depth or slot >= max_chunk_slots) return error.InvalidOperandIndex;
                // Serialized function-template chunks (e.g. realm snapshots) may
                // reference enclosing parent frames (`a > 0`); validate depth-0 slots.
                if (plan.fallback.a == 0 and slot >= local_count) return error.InvalidOperandIndex;
            },
            else => return error.InvalidOperandIndex,
        }
    }
    for (chunk.direct_eval_plans.items) |plan| {
        if (plan.current_environment_depth > total_env_enters) return error.InvalidSlotMetadata;
        for (plan.scopes) |scope| {
            if (scope.frame_depth > max_upval_depth or scope.environment_depth > total_env_enters)
                return error.InvalidSlotMetadata;
            for (scope.bindings) |binding| {
                if (binding.slot >= max_chunk_slots) return error.InvalidSlotMetadata;
                if (scope.frame_depth == 0 and binding.slot >= local_count) return error.InvalidSlotMetadata;
            }
        }
        for (plan.frame_boundaries) |fb| {
            if (fb.child_frame_depth > max_upval_depth or fb.environment_depth > total_env_enters)
                return error.InvalidSlotMetadata;
        }
    }

    // Verify call_sites & evaluation_sites are strictly sorted and in-bounds.
    for (chunk.call_sites.items, 0..) |entry, i| {
        if (entry.instruction >= code_len) return error.InvalidSiteTable;
        if (entry.span.callee_len > entry.span.text.len) return error.InvalidSiteTable;
        if (i != 0 and chunk.call_sites.items[i - 1].instruction >= entry.instruction)
            return error.InvalidSiteTable;
    }
    for (chunk.evaluation_sites.items, 0..) |entry, i| {
        if (entry.instruction >= code_len) return error.InvalidSiteTable;
        if (i != 0 and chunk.evaluation_sites.items[i - 1].instruction >= entry.instruction)
            return error.InvalidSiteTable;
    }

    const handler_none = std.math.maxInt(u32);
    for (chunk.code.items) |inst| {
        switch (inst.op) {
            // AST-dependent opcodes cannot execute from a portable AST-free artifact.
            .make_closure,
            .bind_pattern,
            .eval_class,
            .prepare_class_private_environment,
            .template_object,
            => return error.UnsupportedAstDependency,

            .load_const, .throw_type_error => if (inst.a >= const_len) return error.InvalidOperandIndex,

            .load_bigint,
            .load_var,
            .load_var_or_undef,
            .store_var,
            .name_anon,
            .init_class_field,
            .init_private_field,
            .get_prop,
            .get_private_name,
            .super_get,
            .super_get_from,
            .import_call,
            .set_prop,
            .set_private_name,
            .private_in,
            .private_name_in,
            .call_method,
            .tail_call_method,
            => if (inst.a >= name_len) return error.InvalidOperandIndex,

            .def_var => {
                if (inst.a >= name_len or inst.b > 3) return error.InvalidOperandIndex;
            },

            .init_prop => {
                if (inst.a >= name_len) return error.InvalidOperandIndex;
                if ((inst.b & ~(bc.literal_function_method | bc.literal_function_anonymous)) != 0)
                    return error.InvalidOperandIndex;
            },

            .def_lex => {
                if (inst.a >= name_len or inst.b == 0 or inst.b > 4) return error.InvalidOperandIndex;
            },

            .super_set_from, .delete_prop => {
                if (inst.a >= name_len or inst.b > 1) return error.InvalidOperandIndex;
            },

            .super_set_index_from, .delete_index => {
                if (inst.a > 1) return error.InvalidOperandIndex;
            },

            .delete_name => {
                if (inst.a >= name_len) return error.InvalidOperandIndex;
                if (inst.b != bc.delete_name_full_environment_depth and
                    (inst.b & bc.delete_name_frame_limit_flag) == 0 and
                    inst.b > total_env_enters)
                    return error.InvalidOperandIndex;
            },

            .init_prop_computed => {
                if ((inst.a & ~(bc.literal_function_method | bc.literal_function_anonymous)) != 0)
                    return error.InvalidOperandIndex;
            },

            .enter_block => {
                if ((inst.a & ~(bc.block_environment_simple_catch | bc.block_environment_class)) != 0)
                    return error.InvalidOperandIndex;
            },

            .dispose_scope => {
                if (inst.a > 1) return error.InvalidOperandIndex;
            },

            .register_disposable => {
                if (inst.a > 1 or inst.b > total_env_enters) return error.InvalidOperandIndex;
            },

            .make_regex => if (inst.a >= name_len or inst.b >= name_len) return error.InvalidOperandIndex,

            .copy_annex_b => {
                if (!has_init_declarations or inst.a >= chunk.environment_declarations.annex_b.len)
                    return error.InvalidOperandIndex;
            },

            .resolve_binding_ref,
            .clear_binding_ref,
            .store_binding_ref,
            => if (inst.a >= binding_plan_len) return error.InvalidOperandIndex,

            .load_binding_ref => {
                if (inst.a >= binding_plan_len) return error.InvalidOperandIndex;
                if ((inst.b & ~(bc.binding_ref_load_retain | bc.binding_ref_load_with_base | bc.binding_ref_load_allow_unresolvable)) != 0)
                    return error.InvalidOperandIndex;
            },

            .call_eval_activation,
            .call_eval_activation_with_this,
            .tail_call_eval_activation,
            .tail_call_eval_activation_with_this,
            => if (inst.b >= eval_plan_len) return error.InvalidOperandIndex,

            .call_eval_activation_spread,
            .call_eval_activation_with_this_spread,
            .tail_call_eval_activation_spread,
            .tail_call_eval_activation_with_this_spread,
            => if (inst.a >= eval_plan_len) return error.InvalidOperandIndex,

            .init_local_lexical,
            .load_local,
            .load_local_mapped,
            .load_local_lexical,
            .store_local,
            .store_local_mapped,
            .collect_rest_parameter,
            .super_construct_default,
            => if (inst.a >= local_count) return error.InvalidOperandIndex,

            .store_local_lexical => {
                if (inst.a >= local_count or inst.b > 1) return error.InvalidOperandIndex;
            },

            .load_upval,
            .load_upval_mapped,
            .load_upval_lexical,
            .store_upval,
            .store_upval_mapped,
            .store_upval_lexical,
            => {
                const slot = if (inst.op == .store_upval_lexical)
                    inst.b & ~(@as(u32, 1) << 31)
                else
                    inst.b;
                if (chunk.environment_declarations.is_script and local_count == 0)
                    return error.InvalidOperandIndex;
                if (inst.a > max_upval_depth or slot >= max_chunk_slots)
                    return error.InvalidOperandIndex;
                if (inst.a == 0 and slot >= local_count) return error.InvalidOperandIndex;
            },

            .require_object_coercible => {
                if (inst.b != 0 and inst.b - 1 >= name_len) return error.InvalidOperandIndex;
            },

            .scratch_store,
            .scratch_load,
            => if (inst.a >= scratch_count) return error.InvalidOperandIndex,

            .jump,
            .jump_if_false,
            .jump_if_true_peek,
            .jump_if_false_peek,
            .jump_if_nullish_peek,
            .jump_if_not_nullish_peek,
            => if (inst.a > code_len) return error.InvalidJumpTarget,

            .jump_env => {
                if (inst.a > code_len) return error.InvalidJumpTarget;
                if (inst.b > total_env_enters) return error.InvalidOperandIndex;
            },

            .abrupt_break,
            .abrupt_continue,
            => {
                if (inst.a > code_len or inst.a >= (1 << 20)) return error.InvalidJumpTarget;
                const to_pop: u32 = inst.b >> 21;
                const env_depth: u32 = (inst.b >> 10) & ((1 << 11) - 1);
                const drop_records: u32 = inst.b & ((1 << 10) - 1);
                if (to_pop > total_handler_pushes or env_depth > total_env_enters or drop_records > total_handler_pushes)
                    return error.InvalidOperandIndex;
            },

            .exit_block => {
                if (total_env_enters == 0) return error.InvalidOperandIndex;
                if ((inst.a & ~(bc.block_environment_simple_catch | bc.block_environment_class)) != 0)
                    return error.InvalidOperandIndex;
                if ((inst.a & bc.block_environment_class) != 0 and total_class_strict_enters == 0)
                    return error.InvalidOperandIndex;
            },

            .exit_with => {
                if (total_env_enters == 0) return error.InvalidOperandIndex;
            },

            .pop_handler => {
                if (total_handler_pushes == 0) return error.InvalidOperandIndex;
            },

            .push_completion => {
                if (inst.a > 4) return error.InvalidOperandIndex;
            },

            .end_finally,
            .dispose_scope_completion,
            .dispose_seed_completion,
            => {
                if (total_handler_pushes == 0 and total_push_completions == 0)
                    return error.InvalidOperandIndex;
            },

            .push_handler,
            .push_handler_catch,
            .push_handler_outer,
            => {
                if (inst.a != handler_none and inst.a > code_len) return error.InvalidJumpTarget;
                if (inst.b != handler_none and inst.b > code_len) return error.InvalidJumpTarget;
                if (inst.a == handler_none and inst.b == handler_none) return error.InvalidJumpTarget;
            },

            .throw_not_a_reference => {
                if (std.enums.fromInt(bc.NotAReference, std.math.cast(u8, inst.a) orelse return error.InvalidOperandIndex) == null)
                    return error.InvalidOperandIndex;
            },

            else => {},
        }
    }
}

const StackEffect = struct {
    required: u32,
    pops: u32,
    pushes: u32,
    falls_through: bool = true,
};

fn opcodeStackEffect(inst: bc.Inst) BytecodeArtifactError!StackEffect {
    return switch (inst.op) {
        .load_const,
        .load_bigint,
        .load_undefined,
        .load_null,
        .load_true,
        .load_false,
        .load_var,
        .load_var_or_undef,
        .load_local,
        .load_local_mapped,
        .load_local_lexical,
        .load_upval,
        .load_upval_mapped,
        .load_upval_lexical,
        .load_this,
        .load_new_target,
        .load_super_constructor,
        .load_import_meta,
        .new_object,
        .new_array,
        .super_get,
        .super_base,
        .make_regex,
        .delete_name,
        .scratch_load,
        => .{ .required = 0, .pops = 0, .pushes = 1 },

        .load_binding_ref => .{
            .required = 0,
            .pops = 0,
            .pushes = if (inst.b & bc.binding_ref_load_with_base != 0) 2 else 1,
        },

        .push_completion => .{ .required = 0, .pops = 0, .pushes = 2 },

        .dispose_scope => .{
            .required = 0,
            .pops = 0,
            .pushes = if (inst.a == 1) 2 else 0,
        },

        .nop,
        .init_declarations,
        .copy_annex_b,
        .resolve_binding_ref,
        .clear_binding_ref,
        .init_local_lexical,
        .enter_field_initializers,
        .exit_field_initializers,
        .collect_rest_parameter,
        .check_super_this,
        .enter_block,
        .exit_block,
        .exit_with,
        .pop_handler,
        .push_handler,
        .push_handler_outer,
        => .{ .required = 0, .pops = 0, .pushes = 0 },

        .push_handler_catch => .{ .required = 1, .pops = 0, .pushes = 0 },

        .jump, .jump_env => .{ .required = 0, .pops = 0, .pushes = 0, .falls_through = false },
        .abrupt_break, .abrupt_continue, .ret_undef, .halt, .delete_super, .throw_not_a_reference, .throw_type_error => .{
            .required = 0,
            .pops = 0,
            .pushes = 0,
            .falls_through = false,
        },

        .pop,
        .set_acc,
        .def_var,
        .def_lex,
        .store_binding_ref,
        .require_object_coercible,
        .jump_if_false,
        .enter_with,
        .register_disposable,
        .dispose_record_error,
        .iter_close,
        .scratch_store,
        => .{ .required = 1, .pops = 1, .pushes = 0 },

        .ret, .abrupt_return, .throw_op => .{ .required = 1, .pops = 1, .pushes = 0, .falls_through = false },

        .dup => .{ .required = 1, .pops = 0, .pushes = 1 },
        .swap => .{ .required = 2, .pops = 0, .pushes = 0 },

        .store_var,
        .store_local,
        .store_local_mapped,
        .store_local_lexical,
        .store_upval,
        .store_upval_mapped,
        .store_upval_lexical,
        .neg,
        .pos,
        .not,
        .typeof_op,
        .bit_not,
        .void_op,
        .to_string,
        .to_numeric,
        .inc,
        .dec,
        .to_property_key,
        .name_anon,
        .jump_if_true_peek,
        .jump_if_false_peek,
        .jump_if_nullish_peek,
        .jump_if_not_nullish_peek,
        .array_append_hole,
        .get_prop,
        .get_private_name,
        .super_get_index,
        .super_get_from,
        .init_private_field,
        .delete_prop,
        .private_in,
        .private_name_in,
        .super_construct_default,
        .gen_yield,
        .await_op,
        .assert_iter_result,
        .iter_of,
        .async_iter_of,
        => .{ .required = 1, .pops = 1, .pushes = 1 },

        .add,
        .sub,
        .mul,
        .div,
        .mod,
        .pow,
        .lt,
        .le,
        .gt,
        .ge,
        .eq,
        .neq,
        .eq_strict,
        .neq_strict,
        .in_op,
        .bit_and,
        .bit_or,
        .bit_xor,
        .shl,
        .shr,
        .ushr,
        .init_prop,
        .init_proto,
        .init_spread,
        .array_append,
        .array_spread,
        .super_get_index_from,
        .import_call,
        .get_index,
        .set_prop,
        .set_private_name,
        .init_class_field,
        .super_set_from,
        .delete_index,
        .instance_of,
        .call_spread,
        .call_eval_spread,
        .call_eval_activation_spread,
        .new_spread,
        .super_construct_spread,
        .iter_materialize,
        => .{ .required = 2, .pops = 2, .pushes = 1 },

        .tail_call_spread, .tail_call_eval_activation_spread => .{ .required = 2, .pops = 2, .pushes = 1, .falls_through = false },

        .init_prop_computed,
        .init_getter,
        .init_setter,
        .set_index,
        .super_set_index_from,
        .call_eval_with_this_spread,
        .call_eval_activation_with_this_spread,
        .call_with_this_spread,
        => .{ .required = 3, .pops = 3, .pushes = 1 },

        .tail_call_with_this_spread, .tail_call_eval_activation_with_this_spread => .{
            .required = 3,
            .pops = 3,
            .pushes = 1,
            .falls_through = false,
        },

        .object_rest,
        .call,
        .call_eval,
        .call_eval_activation,
        .new_call,
        .super_construct,
        => blk: {
            if (inst.a >= max_chunk_slots) return error.InvalidOperandIndex;
            break :blk .{ .required = inst.a + 1, .pops = inst.a + 1, .pushes = 1 };
        },

        .tail_call, .tail_call_eval, .tail_call_eval_activation => blk: {
            if (inst.a >= max_chunk_slots) return error.InvalidOperandIndex;
            break :blk .{ .required = inst.a + 1, .pops = inst.a + 1, .pushes = 1, .falls_through = false };
        },

        .call_method => blk: {
            if (inst.b >= max_chunk_slots) return error.InvalidOperandIndex;
            break :blk .{ .required = inst.b + 1, .pops = inst.b + 1, .pushes = 1 };
        },

        .tail_call_method => blk: {
            if (inst.b >= max_chunk_slots) return error.InvalidOperandIndex;
            break :blk .{ .required = inst.b + 1, .pops = inst.b + 1, .pushes = 1, .falls_through = false };
        },

        .call_with_this, .call_eval_with_this, .call_eval_activation_with_this => blk: {
            if (inst.a >= max_chunk_slots) return error.InvalidOperandIndex;
            break :blk .{ .required = inst.a + 2, .pops = inst.a + 2, .pushes = 1 };
        },

        .tail_call_with_this, .tail_call_eval_with_this, .tail_call_eval_activation_with_this => blk: {
            if (inst.a >= max_chunk_slots) return error.InvalidOperandIndex;
            break :blk .{ .required = inst.a + 2, .pops = inst.a + 2, .pushes = 1, .falls_through = false };
        },

        .gen_yield_star, .iter_of_record, .async_iter_close, .prepare_class_heritage => .{ .required = 1, .pops = 1, .pushes = 2 },
        .async_iter_close_completion => .{ .required = 3, .pops = 1, .pushes = 2 },
        .iter_close_completion => .{ .required = 3, .pops = 1, .pushes = 0 },
        .iter_step => .{ .required = 2, .pops = 2, .pushes = 3 },
        .enum_keys => .{ .required = 1, .pops = 1, .pushes = 3 },
        .enum_next => .{ .required = 3, .pops = 0, .pushes = 3 },
        .enum_end_completion => .{ .required = 5, .pops = 3, .pushes = 0 },
        .dispose_scope_completion, .dispose_seed_completion => .{ .required = 2, .pops = 0, .pushes = 0 },
        .end_finally => .{ .required = 2, .pops = 2, .pushes = 0 },

        .make_closure,
        .bind_pattern,
        .eval_class,
        .prepare_class_private_environment,
        .template_object,
        => return error.UnsupportedAstDependency,
    };
}

/// Abstract operand-stack depth verification: proves no reachable instruction
/// can underflow the operand stack (`stack.pop().?` or negative index).
fn verifyAbstractStack(scratch_allocator: std.mem.Allocator, chunk: *const bc.Chunk) BytecodeArtifactError!void {
    const code = chunk.code.items;
    if (code.len == 0) return;

    const min_depth = try scratch_allocator.alloc(?u32, code.len);
    defer scratch_allocator.free(min_depth);
    @memset(min_depth, null);

    var worklist: std.ArrayListUnmanaged(u32) = .empty;
    defer worklist.deinit(scratch_allocator);

    min_depth[0] = 0;
    try worklist.append(scratch_allocator, 0);

    const handler_none = std.math.maxInt(u32);
    while (worklist.pop()) |pc| {
        const cur_depth = min_depth[pc].?;
        const inst = code[pc];
        const eff = try opcodeStackEffect(inst);
        if (cur_depth < eff.required) return error.MalformedBytecodePayload;
        const after_pop = cur_depth - eff.pops;
        const next_depth = std.math.add(u32, after_pop, eff.pushes) catch return error.ResourceLimitExceeded;
        if (next_depth > max_chunk_slots) return error.ResourceLimitExceeded;

        // Helper closure-style target enqueue (monotone decreasing minimum depth).
        const targets: [3]?struct { target: u32, depth: u32 } = blk: {
            var list: [3]?struct { target: u32, depth: u32 } = .{ null, null, null };
            var n: usize = 0;
            if (eff.falls_through and pc + 1 < code.len) {
                list[n] = .{ .target = pc + 1, .depth = next_depth };
                n += 1;
            }
            switch (inst.op) {
                .jump,
                .jump_env,
                .jump_if_false,
                .jump_if_true_peek,
                .jump_if_false_peek,
                .jump_if_nullish_peek,
                .jump_if_not_nullish_peek,
                => if (inst.a < code.len) {
                    list[n] = .{ .target = inst.a, .depth = next_depth };
                    n += 1;
                },
                .push_handler, .push_handler_catch, .push_handler_outer => {
                    const base = cur_depth - @intFromBool(inst.op == .push_handler_catch);
                    if (inst.a != handler_none and inst.a < code.len) {
                        list[n] = .{ .target = inst.a, .depth = base + 1 };
                        n += 1;
                    }
                    if (inst.b != handler_none and inst.b < code.len) {
                        list[n] = .{ .target = inst.b, .depth = base + 2 };
                        n += 1;
                    }
                },
                else => {},
            }
            break :blk list;
        };

        for (targets) |maybe_edge| {
            const edge = maybe_edge orelse continue;
            if (min_depth[edge.target]) |existing| {
                if (edge.depth >= existing) continue;
            }
            min_depth[edge.target] = edge.depth;
            try worklist.append(scratch_allocator, edge.target);
        }
    }
}

pub const DecodedChunkWithSourceMap = struct {
    chunk: bc.Chunk,
    source_locs: []const artifact_format.SourceLoc,

    pub fn lookupSourceLoc(self: *const DecodedChunkWithSourceMap, pc: u32) ?artifact_format.SourceLoc {
        return @import("bytecode_artifact.zig").lookupSourceLoc(self.source_locs, pc);
    }
};

/// Fail-closed decoder: verifies `ZJSB` container integrity, `CompatibilityKey`,
/// UTF-8, and `ResourceLimits` BEFORE allocating `bc.Chunk` tables into
/// `chunk_arena`, validates every opcode/operand/jump/slot invariant, and calls
/// `Chunk.finalize()` to allocate fresh realm-isolated inline caches.
pub fn decodeChunk(
    scratch_allocator: std.mem.Allocator,
    chunk_arena: std.mem.Allocator,
    bytes: []const u8,
    expected_compat: artifact_format.CompatibilityKey,
    limits: artifact_format.ResourceLimits,
    string_materializer: ?StringMaterializer,
) BytecodeArtifactError!bc.Chunk {
    const res = try decodeChunkWithSourceMap(scratch_allocator, chunk_arena, bytes, expected_compat, limits, string_materializer);
    return res.chunk;
}

/// Fail-closed decoder returning both the finalized `bc.Chunk` and its
/// validated portable `SourceLoc` table allocated in `chunk_arena`.
pub fn decodeChunkWithSourceMap(
    scratch_allocator: std.mem.Allocator,
    chunk_arena: std.mem.Allocator,
    bytes: []const u8,
    expected_compat: artifact_format.CompatibilityKey,
    limits: artifact_format.ResourceLimits,
    string_materializer: ?StringMaterializer,
) BytecodeArtifactError!DecodedChunkWithSourceMap {
    if (expected_compat.target_abi != null or expected_compat.cpu_features != 0)
        return error.NonPortableCompatibilityKey;

    var decoded = try artifact_format.decodeVerified(scratch_allocator, bytes, expected_compat, limits);
    defer decoded.deinit();

    if (decoded.kind != .js_bytecode) return error.InvalidArtifactKind;
    if (decoded.handlers.len != 0) return error.MalformedBytecodePayload;

    var r = Reader{ .data = decoded.code };
    const pver = try r.readU16();
    if (pver != payload_version) return error.UnsupportedFormatVersion;
    const flags = try r.readU8();
    const reserved = try r.readU8();
    if (reserved != 0 or (flags & ~@as(u8, 0x1f)) != 0) return error.MalformedBytecodePayload;

    // Decode into a temporary arena first and validate completely BEFORE
    // materializing arrays or GC StringCells into the caller's live arena.
    var stage_arena = std.heap.ArenaAllocator.init(scratch_allocator);
    defer stage_arena.deinit();
    const stage_alloc = stage_arena.allocator();

    var staged = bc.Chunk.init(stage_alloc);
    staged.inline_calls_safe = (flags & (1 << 0)) != 0;
    staged.is_derived_constructor = (flags & (1 << 1)) != 0;
    staged.has_non_simple_parameters = (flags & (1 << 2)) != 0;
    staged.program_repeats_environments = (flags & (1 << 3)) != 0;
    staged.environment_declarations.is_script = (flags & (1 << 4)) != 0;

    staged.param_count = try r.readU32();
    staged.local_count = try r.readU32();
    staged.scratch_count = try r.readU32();
    staged.rest_parameter_index = try r.readOptU32();
    staged.arguments_slot = try r.readOptU32();
    staged.parameter_direct_eval_plan = try r.readOptU32();

    const max_slots: usize = 65536;
    staged.parameter_slots = try r.readU32Slice(stage_alloc, max_slots);
    staged.destructuring_parameter_indices = try r.readU32Slice(stage_alloc, max_slots);
    staged.default_parameter_indices = try r.readU32Slice(stage_alloc, max_slots);
    staged.mapped_parameter_indices = try r.readU32Slice(stage_alloc, max_slots);
    staged.lexical_slots = try r.readU32Slice(stage_alloc, max_slots);
    staged.frame_capture_layout = .{ .uncaptured_slots = try r.readU32Slice(stage_alloc, max_slots) };

    // Names
    const name_count = try r.readU32();
    if (name_count > limits.max_strings or @as(usize, name_count) * 4 > r.data.len - r.pos)
        return error.MalformedBytecodePayload;
    try staged.names.ensureTotalCapacity(stage_alloc, name_count);
    for (0..name_count) |_| {
        staged.names.appendAssumeCapacity(try strAt(decoded.strings, try r.readU32()));
    }

    // Debug local names
    const dbg_name_count = try r.readU32();
    if (dbg_name_count > max_slots or @as(usize, dbg_name_count) * 4 > r.data.len - r.pos)
        return error.MalformedBytecodePayload;
    if (dbg_name_count != 0) {
        const dbg_names = try stage_alloc.alloc([]const u8, dbg_name_count);
        for (dbg_names) |*slot_name| {
            slot_name.* = try strAt(decoded.strings, try r.readU32());
        }
        staged.debug_local_names = dbg_names;
    }

    // Environment declarations
    const lex_count = try r.readU32();
    if (lex_count > limits.max_strings or @as(usize, lex_count) * 5 > r.data.len - r.pos)
        return error.MalformedBytecodePayload;
    if (lex_count != 0) {
        const lexs = try stage_alloc.alloc(bc.EnvironmentDeclarations.Lexical, lex_count);
        for (lexs) |*entry| {
            entry.* = .{
                .name = try strAt(decoded.strings, try r.readU32()),
                .immutable = try r.readBool(),
            };
        }
        staged.environment_declarations.lexical = lexs;
    }
    const fn_decl_count = try r.readU32();
    if (fn_decl_count > limits.max_strings or @as(usize, fn_decl_count) * 4 > r.data.len - r.pos)
        return error.MalformedBytecodePayload;
    if (fn_decl_count != 0) {
        const fn_decls = try stage_alloc.alloc([]const u8, fn_decl_count);
        for (fn_decls) |*entry| entry.* = try strAt(decoded.strings, try r.readU32());
        staged.environment_declarations.functions = fn_decls;
    }
    const var_decl_count = try r.readU32();
    if (var_decl_count > limits.max_strings or @as(usize, var_decl_count) * 4 > r.data.len - r.pos)
        return error.MalformedBytecodePayload;
    if (var_decl_count != 0) {
        const var_decls = try stage_alloc.alloc([]const u8, var_decl_count);
        for (var_decls) |*entry| entry.* = try strAt(decoded.strings, try r.readU32());
        staged.environment_declarations.variables = var_decls;
    }
    const ab_count = try r.readU32();
    if (ab_count > limits.max_strings or @as(usize, ab_count) * 5 > r.data.len - r.pos)
        return error.MalformedBytecodePayload;
    if (ab_count != 0) {
        const abs = try stage_alloc.alloc(bc.EnvironmentDeclarations.AnnexB, ab_count);
        for (abs) |*entry| {
            entry.* = .{
                .name = try strAt(decoded.strings, try r.readU32()),
                .create_binding = try r.readBool(),
            };
        }
        staged.environment_declarations.annex_b = abs;
    }

    // Binding reference plans
    const brp_count = try r.readU32();
    if (brp_count > max_slots or @as(usize, brp_count) * 19 > r.data.len - r.pos)
        return error.MalformedBytecodePayload;
    try staged.binding_reference_plans.ensureTotalCapacity(stage_alloc, brp_count);
    for (0..brp_count) |_| {
        const name_index = try r.readU32();
        const env_depth = try r.readU32();
        const eval_depth = try r.readOptU32();
        const fb_raw_op = try r.readU16();
        const fb_op = std.enums.fromInt(bc.Op, std.math.cast(u8, fb_raw_op) orelse return error.InvalidOpcode) orelse
            return error.InvalidOpcode;
        const fb_a = try r.readU32();
        const fb_b = try r.readU32();
        staged.binding_reference_plans.appendAssumeCapacity(.{
            .name_index = name_index,
            .environment_depth = env_depth,
            .direct_eval_frame_depth = eval_depth,
            .fallback = .{ .op = fb_op, .a = fb_a, .b = fb_b },
        });
    }

    // Direct eval plans
    const dep_count = try r.readU32();
    if (dep_count > max_slots or @as(usize, dep_count) * 12 > r.data.len - r.pos)
        return error.MalformedBytecodePayload;
    try staged.direct_eval_plans.ensureTotalCapacity(stage_alloc, dep_count);
    for (0..dep_count) |_| {
        const cur_env_depth = try r.readU32();
        const scope_count = try r.readU32();
        if (scope_count > max_slots or @as(usize, scope_count) * 14 > r.data.len - r.pos)
            return error.MalformedBytecodePayload;
        const scopes = try stage_alloc.alloc(bc.DirectEvalScope, scope_count);
        for (scopes) |*scope| {
            const raw_kind = try r.readU8();
            const kind = std.enums.fromInt(bc.DirectEvalScopeKind, raw_kind) orelse return error.MalformedBytecodePayload;
            const sflags = try r.readU8();
            if ((sflags & ~@as(u8, 0x03)) != 0) return error.MalformedBytecodePayload;
            const frame_depth = try r.readU32();
            const env_depth = try r.readU32();
            const binding_count = try r.readU32();
            if (binding_count > max_slots or @as(usize, binding_count) * 9 > r.data.len - r.pos)
                return error.MalformedBytecodePayload;
            const bindings = try stage_alloc.alloc(bc.DirectEvalBinding, binding_count);
            for (bindings) |*binding| {
                const bname = try strAt(decoded.strings, try r.readU32());
                const bslot = try r.readU32();
                const bflags = try r.readU8();
                if ((bflags & ~@as(u8, 0x0f)) != 0) return error.MalformedBytecodePayload;
                binding.* = .{
                    .name = bname,
                    .slot = bslot,
                    .lexical = (bflags & (1 << 0)) != 0,
                    .immutable = (bflags & (1 << 1)) != 0,
                    .tdz_checked = (bflags & (1 << 2)) != 0,
                    .mapped_parameter = (bflags & (1 << 3)) != 0,
                };
            }
            scope.* = .{
                .bindings = bindings,
                .kind = kind,
                .declaration_target = (sflags & (1 << 0)) != 0,
                .is_catch_param = (sflags & (1 << 1)) != 0,
                .frame_depth = frame_depth,
                .environment_depth = env_depth,
            };
        }
        const fb_count = try r.readU32();
        if (fb_count > max_slots or @as(usize, fb_count) * 8 > r.data.len - r.pos)
            return error.MalformedBytecodePayload;
        const boundaries = if (fb_count == 0)
            &[_]bc.DirectEvalFrameBoundary{}
        else blk: {
            const b = try stage_alloc.alloc(bc.DirectEvalFrameBoundary, fb_count);
            for (b) |*entry| {
                entry.* = .{
                    .child_frame_depth = try r.readU32(),
                    .environment_depth = try r.readU32(),
                };
            }
            break :blk b;
        };
        staged.direct_eval_plans.appendAssumeCapacity(.{
            .scopes = scopes,
            .frame_boundaries = boundaries,
            .current_environment_depth = cur_env_depth,
        });
    }

    // Call sites & evaluation sites
    const cs_count = try r.readU32();
    if (cs_count > limits.max_source_locs or @as(usize, cs_count) * 13 > r.data.len - r.pos)
        return error.MalformedBytecodePayload;
    try staged.call_sites.ensureTotalCapacity(stage_alloc, cs_count);
    for (0..cs_count) |_| {
        const inst_idx = try r.readU32();
        const text = try strAt(decoded.strings, try r.readU32());
        const callee_len = try r.readU32();
        const raw_kind = try r.readU8();
        const kind = std.enums.fromInt(bc.CallSiteSpan.Kind, raw_kind) orelse return error.MalformedBytecodePayload;
        staged.call_sites.appendAssumeCapacity(.{
            .instruction = inst_idx,
            .span = .{ .text = text, .callee_len = callee_len, .kind = kind },
        });
    }
    const es_count = try r.readU32();
    if (es_count > limits.max_source_locs or @as(usize, es_count) * 8 > r.data.len - r.pos)
        return error.MalformedBytecodePayload;
    try staged.evaluation_sites.ensureTotalCapacity(stage_alloc, es_count);
    for (0..es_count) |_| {
        const inst_idx = try r.readU32();
        const text = try strAt(decoded.strings, try r.readU32());
        staged.evaluation_sites.appendAssumeCapacity(.{
            .instruction = inst_idx,
            .span = .{ .text = text },
        });
    }

    // Instruction stream
    const inst_count = try r.readU32();
    if (@as(usize, inst_count) * 10 != r.data.len - r.pos) return error.MalformedBytecodePayload;
    try staged.code.ensureTotalCapacity(stage_alloc, inst_count);
    for (0..inst_count) |_| {
        const raw_op = try r.readU16();
        const op = std.enums.fromInt(bc.Op, std.math.cast(u8, raw_op) orelse return error.InvalidOpcode) orelse
            return error.InvalidOpcode;
        const a = try r.readU32();
        const b = try r.readU32();
        staged.code.appendAssumeCapacity(.{ .op = op, .a = a, .b = b });
    }

    // Validate constant string indices before touching chunk_arena / GC.
    try staged.consts.ensureTotalCapacity(stage_alloc, decoded.constants.len);
    for (decoded.constants) |c| {
        if (c == .string_ref) _ = try strAt(decoded.strings, c.string_ref);
        staged.consts.appendAssumeCapacity(Value.undef());
    }

    // Run full validation + abstract stack verification before allocating
    // anything in the caller's live arena or materializing GC StringCells.
    try validateChunk(&staged);
    try verifyAbstractStack(scratch_allocator, &staged);
    try validateSourceLocs(decoded.source_locs, staged.code.items.len);

    // Validation succeeded: materialize into `chunk_arena`.
    var chunk = bc.Chunk.init(chunk_arena);
    chunk.inline_calls_safe = staged.inline_calls_safe;
    chunk.is_derived_constructor = staged.is_derived_constructor;
    chunk.has_non_simple_parameters = staged.has_non_simple_parameters;
    chunk.program_repeats_environments = staged.program_repeats_environments;
    chunk.environment_declarations.is_script = staged.environment_declarations.is_script;
    chunk.param_count = staged.param_count;
    chunk.local_count = staged.local_count;
    chunk.scratch_count = staged.scratch_count;
    chunk.rest_parameter_index = staged.rest_parameter_index;
    chunk.arguments_slot = staged.arguments_slot;
    chunk.parameter_direct_eval_plan = staged.parameter_direct_eval_plan;

    chunk.parameter_slots = if (staged.parameter_slots.len == 0) &.{} else try chunk_arena.dupe(u32, staged.parameter_slots);
    chunk.destructuring_parameter_indices = if (staged.destructuring_parameter_indices.len == 0) &.{} else try chunk_arena.dupe(u32, staged.destructuring_parameter_indices);
    chunk.default_parameter_indices = if (staged.default_parameter_indices.len == 0) &.{} else try chunk_arena.dupe(u32, staged.default_parameter_indices);
    chunk.mapped_parameter_indices = if (staged.mapped_parameter_indices.len == 0) &.{} else try chunk_arena.dupe(u32, staged.mapped_parameter_indices);
    chunk.lexical_slots = if (staged.lexical_slots.len == 0) &.{} else try chunk_arena.dupe(u32, staged.lexical_slots);
    chunk.frame_capture_layout = .{
        .uncaptured_slots = if (staged.frame_capture_layout.uncaptured_slots.len == 0) &.{} else try chunk_arena.dupe(u32, staged.frame_capture_layout.uncaptured_slots),
    };

    try chunk.names.ensureTotalCapacity(chunk_arena, staged.names.items.len);
    for (staged.names.items) |s| chunk.names.appendAssumeCapacity(try dupeStr(chunk_arena, s));

    if (staged.debug_local_names.len != 0) {
        const dbg_names = try chunk_arena.alloc([]const u8, staged.debug_local_names.len);
        for (staged.debug_local_names, 0..) |s, idx| dbg_names[idx] = try dupeStr(chunk_arena, s);
        chunk.debug_local_names = dbg_names;
    }

    if (staged.environment_declarations.lexical.len != 0) {
        const lexs = try chunk_arena.alloc(bc.EnvironmentDeclarations.Lexical, staged.environment_declarations.lexical.len);
        for (staged.environment_declarations.lexical, 0..) |entry, idx| {
            lexs[idx] = .{ .name = try dupeStr(chunk_arena, entry.name), .immutable = entry.immutable };
        }
        chunk.environment_declarations.lexical = lexs;
    }
    if (staged.environment_declarations.functions.len != 0) {
        const fn_decls = try chunk_arena.alloc([]const u8, staged.environment_declarations.functions.len);
        for (staged.environment_declarations.functions, 0..) |s, idx| fn_decls[idx] = try dupeStr(chunk_arena, s);
        chunk.environment_declarations.functions = fn_decls;
    }
    if (staged.environment_declarations.variables.len != 0) {
        const var_decls = try chunk_arena.alloc([]const u8, staged.environment_declarations.variables.len);
        for (staged.environment_declarations.variables, 0..) |s, idx| var_decls[idx] = try dupeStr(chunk_arena, s);
        chunk.environment_declarations.variables = var_decls;
    }
    if (staged.environment_declarations.annex_b.len != 0) {
        const abs = try chunk_arena.alloc(bc.EnvironmentDeclarations.AnnexB, staged.environment_declarations.annex_b.len);
        for (staged.environment_declarations.annex_b, 0..) |entry, idx| {
            abs[idx] = .{ .name = try dupeStr(chunk_arena, entry.name), .create_binding = entry.create_binding };
        }
        chunk.environment_declarations.annex_b = abs;
    }

    try chunk.binding_reference_plans.ensureTotalCapacity(chunk_arena, staged.binding_reference_plans.items.len);
    chunk.binding_reference_plans.appendSliceAssumeCapacity(staged.binding_reference_plans.items);

    try chunk.direct_eval_plans.ensureTotalCapacity(chunk_arena, staged.direct_eval_plans.items.len);
    for (staged.direct_eval_plans.items) |plan| {
        const scopes = try chunk_arena.alloc(bc.DirectEvalScope, plan.scopes.len);
        for (plan.scopes, 0..) |scope, si| {
            const bindings = try chunk_arena.alloc(bc.DirectEvalBinding, scope.bindings.len);
            for (scope.bindings, 0..) |b, bi| {
                bindings[bi] = .{
                    .name = try dupeStr(chunk_arena, b.name),
                    .slot = b.slot,
                    .lexical = b.lexical,
                    .immutable = b.immutable,
                    .tdz_checked = b.tdz_checked,
                    .mapped_parameter = b.mapped_parameter,
                };
            }
            scopes[si] = .{
                .bindings = bindings,
                .kind = scope.kind,
                .declaration_target = scope.declaration_target,
                .is_catch_param = scope.is_catch_param,
                .frame_depth = scope.frame_depth,
                .environment_depth = scope.environment_depth,
            };
        }
        const boundaries = if (plan.frame_boundaries.len == 0)
            &[_]bc.DirectEvalFrameBoundary{}
        else
            try chunk_arena.dupe(bc.DirectEvalFrameBoundary, plan.frame_boundaries);
        chunk.direct_eval_plans.appendAssumeCapacity(.{
            .scopes = scopes,
            .frame_boundaries = boundaries,
            .current_environment_depth = plan.current_environment_depth,
        });
    }

    try chunk.call_sites.ensureTotalCapacity(chunk_arena, staged.call_sites.items.len);
    for (staged.call_sites.items) |entry| {
        chunk.call_sites.appendAssumeCapacity(.{
            .instruction = entry.instruction,
            .span = .{
                .text = try dupeStr(chunk_arena, entry.span.text),
                .callee_len = entry.span.callee_len,
                .kind = entry.span.kind,
            },
        });
    }
    try chunk.evaluation_sites.ensureTotalCapacity(chunk_arena, staged.evaluation_sites.items.len);
    for (staged.evaluation_sites.items) |entry| {
        chunk.evaluation_sites.appendAssumeCapacity(.{
            .instruction = entry.instruction,
            .span = .{ .text = try dupeStr(chunk_arena, entry.span.text) },
        });
    }

    try chunk.code.ensureTotalCapacity(chunk_arena, staged.code.items.len);
    chunk.code.appendSliceAssumeCapacity(staged.code.items);

    try chunk.consts.ensureTotalCapacity(chunk_arena, decoded.constants.len);
    for (decoded.constants) |c| {
        const v: Value = switch (c) {
            .undef => Value.undef(),
            .null_val => Value.nul(),
            .bool_val => |b| Value.boolVal(b),
            .i32_val => |i| Value.num(@floatFromInt(i)),
            .f64_bits => |bits| Value.num(@bitCast(bits)),
            .string_ref => |s_idx| blk: {
                const utf8 = try strAt(decoded.strings, s_idx);
                if (string_materializer) |mat| {
                    break :blk try mat.materialize(mat.ctx, utf8);
                }
                break :blk try Value.strAlloc(chunk_arena, utf8);
            },
        };
        chunk.consts.appendAssumeCapacity(v);
    }

    const source_locs = if (decoded.source_locs.len == 0)
        &[_]artifact_format.SourceLoc{}
    else
        try chunk_arena.dupe(artifact_format.SourceLoc, decoded.source_locs);
    try chunk.finalize();
    return .{
        .chunk = chunk,
        .source_locs = source_locs,
    };
}

// ============================================================================
// Portable ES Module Artifact & Compile-Once / Load-Many Codec (#499 / #1242)
// ============================================================================

pub const module_payload_version: u16 = 1;

pub const ImportAttribute = struct {
    key: []const u8,
    value: []const u8,
};

pub const ModuleRequest = struct {
    specifier: []const u8,
    attributes: []const ImportAttribute = &.{},
};

pub const ImportKind = enum(u8) {
    named = 0,
    default = 1,
    namespace = 2,
};

pub const ImportEntry = struct {
    module_request_index: u32,
    kind: ImportKind,
    /// Imported binding name for `.named`; ignored/empty for `.default` and `.namespace`.
    import_name: []const u8 = "",
    local_name: []const u8,
};

pub const LocalExportEntry = struct {
    export_name: []const u8,
    local_name: []const u8,
};

pub const IndirectExportEntry = struct {
    module_request_index: u32,
    /// Imported binding name (or `"default"`). Empty when `is_namespace` is true
    /// (`export * as ns from "./dep"`). Never literal `"*"`.
    import_name: []const u8 = "",
    export_name: []const u8,
    /// True for `export * as export_name from "./dep"` (`~all~` namespace re-export).
    is_namespace: bool = false,
};

pub const ModuleMetadata = struct {
    specifier: []const u8,
    is_async: bool = false,
    requested_modules: []const ModuleRequest = &.{},
    import_entries: []const ImportEntry = &.{},
    local_exports: []const LocalExportEntry = &.{},
    indirect_exports: []const IndirectExportEntry = &.{},
    star_exports: []const u32 = &.{},
    source_locs: []const artifact_format.SourceLoc = &.{},
};

pub const MaterializedModule = struct {
    specifier: []const u8,
    is_async: bool,
    chunk: bc.Chunk,
    source_locs: []const artifact_format.SourceLoc,

    pub fn lookupSourceLoc(self: *const MaterializedModule, pc: u32) ?artifact_format.SourceLoc {
        return @import("bytecode_artifact.zig").lookupSourceLoc(self.source_locs, pc);
    }
};

/// Immutable, shareable, already-verified ES module artifact (`ZJSB` `.js_module`).
/// Safe to hold read-only across repeated `materializeIntoRealm(...)` calls
/// (compile-once, load-many) with zero shared mutable inline-cache or GC state.
pub const DecodedModuleArtifact = struct {
    allocator: std.mem.Allocator,
    compat: artifact_format.CompatibilityKey,
    sha256: [32]u8,
    specifier: []const u8,
    is_async: bool,
    requested_modules: []ModuleRequest,
    import_entries: []ImportEntry,
    local_exports: []LocalExportEntry,
    indirect_exports: []IndirectExportEntry,
    star_exports: []u32,
    source_locs: []artifact_format.SourceLoc,
    /// Verified embedded `.js_bytecode` ZJSB blob materialized fresh per realm.
    embedded_chunk_zjsb: []u8,
    /// Backing UTF-8 strings owned by this artifact (sliced by metadata tables).
    owned_strings: [][]u8,
    owned_attr_slices: [][]ImportAttribute,

    pub fn deinit(self: *DecodedModuleArtifact) void {
        for (self.owned_attr_slices) |s| self.allocator.free(s);
        self.allocator.free(self.owned_attr_slices);
        for (self.owned_strings) |s| self.allocator.free(s);
        self.allocator.free(self.owned_strings);
        self.allocator.free(self.requested_modules);
        self.allocator.free(self.import_entries);
        self.allocator.free(self.local_exports);
        self.allocator.free(self.indirect_exports);
        self.allocator.free(self.star_exports);
        self.allocator.free(self.source_locs);
        self.allocator.free(self.embedded_chunk_zjsb);
        self.* = undefined;
    }

    pub fn lookupSourceLoc(self: *const DecodedModuleArtifact, pc: u32) ?artifact_format.SourceLoc {
        return @import("bytecode_artifact.zig").lookupSourceLoc(self.source_locs, pc);
    }

    /// Materialize a fresh, realm-isolated `bc.Chunk` (with fresh `InlineCache`
    /// and `OptimizerBinaryProfile` tables) + `source_locs` into `realm_arena`.
    pub fn materializeIntoRealm(
        self: *const DecodedModuleArtifact,
        scratch_allocator: std.mem.Allocator,
        realm_arena: std.mem.Allocator,
        limits: artifact_format.ResourceLimits,
        string_materializer: ?StringMaterializer,
    ) BytecodeArtifactError!MaterializedModule {
        const dec = try decodeChunkWithSourceMap(
            scratch_allocator,
            realm_arena,
            self.embedded_chunk_zjsb,
            self.compat,
            limits,
            string_materializer,
        );
        return .{
            .specifier = try dupeStr(realm_arena, self.specifier),
            .is_async = self.is_async,
            .chunk = dec.chunk,
            .source_locs = dec.source_locs,
        };
    }
};

fn validateModuleMetadata(
    allocator: std.mem.Allocator,
    meta: ModuleMetadata,
    code_len: usize,
) BytecodeArtifactError!void {
    if (meta.specifier.len == 0 or !artifact_format.isValidWtf8(meta.specifier))
        return error.InvalidModuleMetadata;
    try validateSourceLocs(meta.source_locs, code_len);

    // Requested modules + duplicate attribute-key check per request.
    var attr_keys: std.StringHashMapUnmanaged(void) = .empty;
    defer attr_keys.deinit(allocator);
    for (meta.requested_modules) |req| {
        if (req.specifier.len == 0 or !artifact_format.isValidWtf8(req.specifier))
            return error.InvalidModuleMetadata;
        attr_keys.clearRetainingCapacity();
        for (req.attributes) |attr| {
            if (attr.key.len == 0 or !artifact_format.isValidWtf8(attr.key) or !artifact_format.isValidWtf8(attr.value))
                return error.InvalidModuleMetadata;
            const gop = try attr_keys.getOrPut(allocator, attr.key);
            if (gop.found_existing) return error.InvalidModuleMetadata;
        }
    }

    // Import entries: valid module request index + unique local bindings.
    var import_locals: std.StringHashMapUnmanaged(void) = .empty;
    defer import_locals.deinit(allocator);
    for (meta.import_entries) |imp| {
        if (imp.module_request_index >= meta.requested_modules.len)
            return error.InvalidModuleRequestIndex;
        if (imp.local_name.len == 0 or !artifact_format.isValidWtf8(imp.local_name))
            return error.InvalidModuleMetadata;
        switch (imp.kind) {
            .named => {
                if (imp.import_name.len == 0 or !artifact_format.isValidWtf8(imp.import_name))
                    return error.InvalidModuleMetadata;
            },
            .default, .namespace => {
                if (imp.import_name.len != 0) return error.InvalidModuleMetadata;
            },
        }
        const gop = try import_locals.getOrPut(allocator, imp.local_name);
        if (gop.found_existing) return error.DuplicateImportBinding;
    }

    // Exports: unique export names across local_exports and indirect_exports (ECMA-262 16.2.1.1).
    var export_names: std.StringHashMapUnmanaged(void) = .empty;
    defer export_names.deinit(allocator);
    for (meta.local_exports) |exp| {
        if (exp.export_name.len == 0 or exp.local_name.len == 0 or
            !artifact_format.isValidWtf8(exp.export_name) or !artifact_format.isValidWtf8(exp.local_name))
            return error.InvalidModuleMetadata;
        const gop = try export_names.getOrPut(allocator, exp.export_name);
        if (gop.found_existing) return error.DuplicateExportName;
    }
    for (meta.indirect_exports) |exp| {
        if (exp.module_request_index >= meta.requested_modules.len)
            return error.InvalidModuleRequestIndex;
        if (exp.export_name.len == 0 or !artifact_format.isValidWtf8(exp.export_name))
            return error.InvalidModuleMetadata;
        if (exp.is_namespace) {
            if (exp.import_name.len != 0) return error.InvalidModuleMetadata;
        } else {
            if (exp.import_name.len == 0 or !artifact_format.isValidWtf8(exp.import_name) or
                std.mem.eql(u8, exp.import_name, "*"))
                return error.InvalidModuleMetadata;
        }
        const gop = try export_names.getOrPut(allocator, exp.export_name);
        if (gop.found_existing) return error.DuplicateExportName;
    }
    for (meta.star_exports) |req_idx| {
        if (req_idx >= meta.requested_modules.len) return error.InvalidModuleRequestIndex;
    }
}

/// Deterministically encode a validated ES module (metadata + portable source
/// map + embedded `.js_bytecode` chunk) into a SHA-256-protected `ZJSB`
/// (`.js_module`) artifact owned by `allocator`.
pub fn encodeModuleArtifact(
    allocator: std.mem.Allocator,
    chunk: *const bc.Chunk,
    meta: ModuleMetadata,
    compat: artifact_format.CompatibilityKey,
    limits: artifact_format.ResourceLimits,
) BytecodeArtifactError![]u8 {
    if (compat.target_abi != null or compat.cpu_features != 0)
        return error.NonPortableCompatibilityKey;

    try validateModuleMetadata(allocator, meta, chunk.code.items.len);

    // Encode embedded chunk + source map first (validates AST-free & constant rules).
    const chunk_zjsb = try encodeChunkWithSourceMap(allocator, chunk, meta.source_locs, compat, limits);
    defer allocator.free(chunk_zjsb);

    var pool = StringPoolBuilder{ .allocator = allocator };
    defer pool.deinit();

    var payload: std.ArrayListUnmanaged(u8) = .empty;
    defer payload.deinit(allocator);

    try writeU16(&payload, allocator, module_payload_version);
    try writeU8(&payload, allocator, @intFromBool(meta.is_async));
    try writeU8(&payload, allocator, 0); // reserved
    try writeU32(&payload, allocator, try pool.intern(meta.specifier));

    // Requested modules + attributes
    try writeU32(&payload, allocator, std.math.cast(u32, meta.requested_modules.len) orelse return error.ResourceLimitExceeded);
    for (meta.requested_modules) |req| {
        try writeU32(&payload, allocator, try pool.intern(req.specifier));
        try writeU32(&payload, allocator, std.math.cast(u32, req.attributes.len) orelse return error.ResourceLimitExceeded);
        for (req.attributes) |attr| {
            try writeU32(&payload, allocator, try pool.intern(attr.key));
            try writeU32(&payload, allocator, try pool.intern(attr.value));
        }
    }

    // Import entries
    try writeU32(&payload, allocator, std.math.cast(u32, meta.import_entries.len) orelse return error.ResourceLimitExceeded);
    for (meta.import_entries) |imp| {
        try writeU32(&payload, allocator, imp.module_request_index);
        try writeU8(&payload, allocator, @intFromEnum(imp.kind));
        try writeU32(&payload, allocator, try pool.intern(imp.import_name));
        try writeU32(&payload, allocator, try pool.intern(imp.local_name));
    }

    // Local exports
    try writeU32(&payload, allocator, std.math.cast(u32, meta.local_exports.len) orelse return error.ResourceLimitExceeded);
    for (meta.local_exports) |exp| {
        try writeU32(&payload, allocator, try pool.intern(exp.export_name));
        try writeU32(&payload, allocator, try pool.intern(exp.local_name));
    }

    // Indirect exports (`is_namespace` encodes as sentinel `"*"` on the wire,
    // which is forbidden for non-namespace `import_name`).
    try writeU32(&payload, allocator, std.math.cast(u32, meta.indirect_exports.len) orelse return error.ResourceLimitExceeded);
    for (meta.indirect_exports) |exp| {
        try writeU32(&payload, allocator, exp.module_request_index);
        try writeU32(&payload, allocator, try pool.intern(if (exp.is_namespace) "*" else exp.import_name));
        try writeU32(&payload, allocator, try pool.intern(exp.export_name));
    }

    // Star exports
    try writeU32Slice(&payload, allocator, meta.star_exports);

    // Embedded validated `.js_bytecode` ZJSB blob
    try writeU32(&payload, allocator, std.math.cast(u32, chunk_zjsb.len) orelse return error.ResourceLimitExceeded);
    try payload.appendSlice(allocator, chunk_zjsb);

    return try artifact_format.encode(allocator, .{
        .kind = .js_module,
        .compat = compat,
        .strings = pool.list.items,
        .code = payload.items,
        .source_locs = meta.source_locs,
    }, limits);
}

/// Fail-closed decoder for `ZJSB` `.js_module` artifacts. Verifies container
/// SHA-256, `CompatibilityKey`, `ResourceLimits`, module import/export graph
/// invariants, source-location monotonicity & PC bounds, AND embedded bytecode
/// validity before returning an immutable shareable `DecodedModuleArtifact`.
pub fn decodeModuleArtifact(
    allocator: std.mem.Allocator,
    bytes: []const u8,
    expected_compat: artifact_format.CompatibilityKey,
    limits: artifact_format.ResourceLimits,
) BytecodeArtifactError!DecodedModuleArtifact {
    if (expected_compat.target_abi != null or expected_compat.cpu_features != 0)
        return error.NonPortableCompatibilityKey;

    var decoded = try artifact_format.decodeVerified(allocator, bytes, expected_compat, limits);
    defer decoded.deinit();

    if (decoded.kind != .js_module) return error.InvalidArtifactKind;
    if (decoded.handlers.len != 0 or decoded.constants.len != 0) return error.MalformedBytecodePayload;

    var r = Reader{ .data = decoded.code };
    const mver = try r.readU16();
    if (mver != module_payload_version) return error.UnsupportedFormatVersion;
    const is_async = try r.readBool();
    const reserved = try r.readU8();
    if (reserved != 0) return error.MalformedBytecodePayload;

    const spec_idx = try r.readU32();
    if (spec_idx >= decoded.strings.len) return error.InvalidOperandIndex;

    // Duplicate string pool so the returned `DecodedModuleArtifact` owns its strings cleanly.
    const owned_strings = try allocator.alloc([]u8, decoded.strings.len);
    var duped_str_count: usize = 0;
    errdefer {
        for (owned_strings[0..duped_str_count]) |s| allocator.free(s);
        allocator.free(owned_strings);
    }
    for (decoded.strings, 0..) |s, i| {
        owned_strings[i] = try allocator.dupe(u8, s);
        duped_str_count = i + 1;
    }

    const specifier = owned_strings[spec_idx];

    // Requested modules + attributes
    const req_count = try r.readU32();
    if (req_count > limits.max_strings or @as(usize, req_count) * 8 > r.data.len - r.pos)
        return error.MalformedBytecodePayload;
    const requested_modules = try allocator.alloc(ModuleRequest, req_count);
    errdefer allocator.free(requested_modules);
    var owned_attr_slices: std.ArrayListUnmanaged([]ImportAttribute) = .empty;
    errdefer {
        for (owned_attr_slices.items) |s| allocator.free(s);
        owned_attr_slices.deinit(allocator);
    }
    for (requested_modules) |*req| {
        const s_idx = try r.readU32();
        if (s_idx >= owned_strings.len) return error.InvalidOperandIndex;
        const attr_count = try r.readU32();
        if (attr_count > limits.max_strings or @as(usize, attr_count) * 8 > r.data.len - r.pos)
            return error.MalformedBytecodePayload;
        if (attr_count == 0) {
            req.* = .{ .specifier = owned_strings[s_idx], .attributes = &.{} };
        } else {
            const attrs = try allocator.alloc(ImportAttribute, attr_count);
            errdefer allocator.free(attrs);
            for (attrs) |*a| {
                const k_idx = try r.readU32();
                const v_idx = try r.readU32();
                if (k_idx >= owned_strings.len or v_idx >= owned_strings.len) return error.InvalidOperandIndex;
                a.* = .{ .key = owned_strings[k_idx], .value = owned_strings[v_idx] };
            }
            try owned_attr_slices.append(allocator, attrs);
            req.* = .{ .specifier = owned_strings[s_idx], .attributes = attrs };
        }
    }

    // Import entries
    const imp_count = try r.readU32();
    if (imp_count > limits.max_strings or @as(usize, imp_count) * 13 > r.data.len - r.pos)
        return error.MalformedBytecodePayload;
    const import_entries = try allocator.alloc(ImportEntry, imp_count);
    errdefer allocator.free(import_entries);
    for (import_entries) |*imp| {
        const req_idx = try r.readU32();
        const kind = std.enums.fromInt(ImportKind, try r.readU8()) orelse return error.InvalidModuleMetadata;
        const iname_idx = try r.readU32();
        const lname_idx = try r.readU32();
        if (iname_idx >= owned_strings.len or lname_idx >= owned_strings.len) return error.InvalidOperandIndex;
        imp.* = .{
            .module_request_index = req_idx,
            .kind = kind,
            .import_name = owned_strings[iname_idx],
            .local_name = owned_strings[lname_idx],
        };
    }

    // Local exports
    const lexp_count = try r.readU32();
    if (lexp_count > limits.max_strings or @as(usize, lexp_count) * 8 > r.data.len - r.pos)
        return error.MalformedBytecodePayload;
    const local_exports = try allocator.alloc(LocalExportEntry, lexp_count);
    errdefer allocator.free(local_exports);
    for (local_exports) |*exp| {
        const ename_idx = try r.readU32();
        const lname_idx = try r.readU32();
        if (ename_idx >= owned_strings.len or lname_idx >= owned_strings.len) return error.InvalidOperandIndex;
        exp.* = .{ .export_name = owned_strings[ename_idx], .local_name = owned_strings[lname_idx] };
    }

    // Indirect exports
    const iexp_count = try r.readU32();
    if (iexp_count > limits.max_strings or @as(usize, iexp_count) * 12 > r.data.len - r.pos)
        return error.MalformedBytecodePayload;
    const indirect_exports = try allocator.alloc(IndirectExportEntry, iexp_count);
    errdefer allocator.free(indirect_exports);
    for (indirect_exports) |*exp| {
        const req_idx = try r.readU32();
        const iname_idx = try r.readU32();
        const ename_idx = try r.readU32();
        if (iname_idx >= owned_strings.len or ename_idx >= owned_strings.len) return error.InvalidOperandIndex;
        const raw_iname = owned_strings[iname_idx];
        const is_ns = std.mem.eql(u8, raw_iname, "*");
        exp.* = .{
            .module_request_index = req_idx,
            .import_name = if (is_ns) "" else raw_iname,
            .export_name = owned_strings[ename_idx],
            .is_namespace = is_ns,
        };
    }

    // Star exports
    const sexp_count = try r.readU32();
    if (sexp_count > limits.max_strings or @as(usize, sexp_count) * 4 > r.data.len - r.pos)
        return error.MalformedBytecodePayload;
    const star_exports = try allocator.alloc(u32, sexp_count);
    errdefer allocator.free(star_exports);
    for (star_exports) |*req_idx| req_idx.* = try r.readU32();

    // Embedded `.js_bytecode` ZJSB blob
    const blob_len = try r.readU32();
    if (blob_len == 0 or blob_len != r.data.len - r.pos) return error.MalformedBytecodePayload;
    const embedded_chunk_zjsb = try allocator.dupe(u8, r.data[r.pos .. r.pos + blob_len]);
    errdefer allocator.free(embedded_chunk_zjsb);

    // Pre-validate the embedded bytecode chunk in a disposable scratch arena BEFORE publishing!
    var verify_arena = std.heap.ArenaAllocator.init(allocator);
    defer verify_arena.deinit();
    const verified_chunk = try decodeChunkWithSourceMap(
        allocator,
        verify_arena.allocator(),
        embedded_chunk_zjsb,
        expected_compat,
        limits,
        null,
    );

    const source_locs = try allocator.dupe(artifact_format.SourceLoc, decoded.source_locs);
    errdefer allocator.free(source_locs);
    // Reject outer vs embedded source_locs divergence so callers always see
    // one consistent source map for the module.
    if (source_locs.len != verified_chunk.source_locs.len) return error.InvalidModuleMetadata;
    for (source_locs, verified_chunk.source_locs) |outer_loc, inner_loc| {
        if (!std.meta.eql(outer_loc, inner_loc)) return error.InvalidModuleMetadata;
    }

    try validateModuleMetadata(allocator, .{
        .specifier = specifier,
        .is_async = is_async,
        .requested_modules = requested_modules,
        .import_entries = import_entries,
        .local_exports = local_exports,
        .indirect_exports = indirect_exports,
        .star_exports = star_exports,
        .source_locs = source_locs,
    }, verified_chunk.chunk.code.items.len);

    return .{
        .allocator = allocator,
        .compat = decoded.compat,
        .sha256 = decoded.sha256,
        .specifier = specifier,
        .is_async = is_async,
        .requested_modules = requested_modules,
        .import_entries = import_entries,
        .local_exports = local_exports,
        .indirect_exports = indirect_exports,
        .star_exports = star_exports,
        .source_locs = source_locs,
        .embedded_chunk_zjsb = embedded_chunk_zjsb,
        .owned_strings = owned_strings,
        .owned_attr_slices = try owned_attr_slices.toOwnedSlice(allocator),
    };
}

test "bytecode_artifact: deterministic ZJSB round-trip, realm isolation, and full metadata fidelity (#499 / #1218)" {
    const alloc = std.testing.allocator;
    var src_arena = std.heap.ArenaAllocator.init(alloc);
    defer src_arena.deinit();
    const sa = src_arena.allocator();

    var orig = bc.Chunk.init(sa);
    orig.param_count = 2;
    orig.local_count = 4;
    orig.scratch_count = 2;
    orig.is_derived_constructor = false;
    orig.has_non_simple_parameters = true;
    orig.parameter_slots = try sa.dupe(u32, &.{ 0, 1 });
    orig.default_parameter_indices = try sa.dupe(u32, &.{1});
    orig.rest_parameter_index = 1;
    orig.arguments_slot = 2;
    orig.lexical_slots = try sa.dupe(u32, &.{3});
    orig.frame_capture_layout = .{ .uncaptured_slots = try sa.dupe(u32, &.{2}) };
    orig.debug_local_names = try sa.dupe([]const u8, &.{ "a", "b", "arguments", "tmp" });
    orig.environment_declarations = .{
        .lexical = try sa.dupe(bc.EnvironmentDeclarations.Lexical, &.{.{ .name = "x", .immutable = true }}),
        .variables = try sa.dupe([]const u8, &.{"v"}),
        .annex_b = try sa.dupe(bc.EnvironmentDeclarations.AnnexB, &.{.{ .name = "f", .create_binding = true }}),
        .is_script = true,
    };

    const k_undef = try orig.addConst(Value.undef());
    const k_null = try orig.addConst(Value.nul());
    const k_bool = try orig.addConst(Value.boolVal(true));
    const k_neg0 = try orig.addConst(Value.num(-0.0));
    const k_nan = try orig.addConst(Value.num(std.math.nan(f64)));
    const k_str = try orig.addConst(try Value.strAlloc(sa, "hello-world"));
    const n_prop = try orig.addName("length");
    const n_call = try orig.addName("fn");
    try orig.binding_reference_plans.append(sa, .{
        .name_index = n_call,
        .environment_depth = 1,
        .direct_eval_frame_depth = 0,
        .fallback = .{ .op = .load_local, .a = 0, .b = 0 },
    });

    _ = try orig.emit(.load_const, k_undef);
    _ = try orig.emit(.load_const, k_null);
    _ = try orig.emit(.load_const, k_bool);
    _ = try orig.emit(.load_const, k_neg0);
    _ = try orig.emit(.load_const, k_nan);
    _ = try orig.emit(.load_const, k_str);
    _ = try orig.emit(.load_local, 0);
    const get_pc = try orig.emit(.get_prop, n_prop);
    const call_pc = try orig.emitAB(.call_method, n_call, 1);
    _ = try orig.emit(.scratch_store, 1);
    _ = try orig.emit(.scratch_load, 1);
    const jmp_pc = try orig.emit(.jump_if_false, 0);
    _ = try orig.emit(.ret, 0);
    orig.code.items[jmp_pc].a = @intCast(orig.code.items.len);
    _ = try orig.emit(.ret_undef, 0);
    try orig.recordEvaluationSite(get_pc, .{ .text = "a.length" });
    try orig.recordCallSite(call_pc, .{ .text = "a.fn(1)", .callee_len = 4, .kind = .call });
    try orig.finalize();

    const compat = defaultCompatibilityKey(0x55aa);
    const bytes1 = try encodeChunk(alloc, &orig, compat, .{});
    defer alloc.free(bytes1);
    const bytes2 = try encodeChunk(alloc, &orig, compat, .{});
    defer alloc.free(bytes2);
    try std.testing.expectEqualSlices(u8, bytes1, bytes2);

    // Decode into two independent realm arenas to prove mutable IC/profile isolation.
    var arena_a = std.heap.ArenaAllocator.init(alloc);
    defer arena_a.deinit();
    var arena_b = std.heap.ArenaAllocator.init(alloc);
    defer arena_b.deinit();

    const dec_a = try decodeChunk(alloc, arena_a.allocator(), bytes1, compat, .{}, null);
    const dec_b = try decodeChunk(alloc, arena_b.allocator(), bytes1, compat, .{}, null);

    try std.testing.expectEqual(orig.param_count, dec_a.param_count);
    try std.testing.expectEqual(orig.local_count, dec_a.local_count);
    try std.testing.expectEqual(orig.scratch_count, dec_a.scratch_count);
    try std.testing.expectEqual(orig.rest_parameter_index, dec_a.rest_parameter_index);
    try std.testing.expectEqual(orig.arguments_slot, dec_a.arguments_slot);
    try std.testing.expectEqualSlices(u32, orig.parameter_slots, dec_a.parameter_slots);
    try std.testing.expectEqualSlices(u32, orig.lexical_slots, dec_a.lexical_slots);
    try std.testing.expectEqual(orig.code.items.len, dec_a.code.items.len);
    for (orig.code.items, dec_a.code.items) |expected_inst, actual_inst| {
        try std.testing.expectEqual(expected_inst, actual_inst);
    }
    try std.testing.expectEqual(orig.consts.items.len, dec_a.consts.items.len);
    try std.testing.expect(dec_a.consts.items[0].isUndefined());
    try std.testing.expect(dec_a.consts.items[1].isNull());
    try std.testing.expect(dec_a.consts.items[2].asBool());
    try std.testing.expectEqual(@as(u64, @bitCast(@as(f64, -0.0))), dec_a.consts.items[3].rawBits());
    try std.testing.expect(std.math.isNan(dec_a.consts.items[4].asNum()));
    try std.testing.expectEqualStrings("hello-world", dec_a.consts.items[5].asStr());
    try std.testing.expectEqualStrings("a.fn(1)", dec_a.callSiteAt(@intCast(call_pc)).?.text);
    try std.testing.expectEqualStrings("a.length", dec_a.evaluationSiteAt(@intCast(get_pc)).?.text);

    // Realm isolation: fresh IC tables live in distinct arenas.
    try std.testing.expect(dec_a.ics.len == 1 and dec_b.ics.len == 1);
    try std.testing.expect(@intFromPtr(dec_a.ics.ptr) != @intFromPtr(dec_b.ics.ptr));
    dec_a.ics[0].slot = 42;
    try std.testing.expectEqual(@as(u32, 0), dec_b.ics[0].slot);
}

test "bytecode_artifact: hostile decoder fails closed on corruption, mismatches, OOB operands, and raw objects (#499 / #1218)" {
    const alloc = std.testing.allocator;
    var src_arena = std.heap.ArenaAllocator.init(alloc);
    defer src_arena.deinit();
    const sa = src_arena.allocator();

    // 1. Refuse raw heap Object constant at encode time.
    {
        var bad = bc.Chunk.init(sa);
        var obj: value.Object = .{};
        _ = try bad.addConst(Value.obj(&obj));
        _ = try bad.emit(.ret_undef, 0);
        try std.testing.expectError(error.UnsupportedConstant, encodeChunk(alloc, &bad, defaultCompatibilityKey(0), .{}));
    }

    // 2. Build valid baseline artifact and test hostile mutations.
    var good = bc.Chunk.init(sa);
    good.local_count = 1;
    _ = try good.addConst(Value.num(7));
    _ = try good.emit(.load_const, 0);
    _ = try good.emit(.store_local, 0);
    _ = try good.emit(.ret, 0);
    const compat = defaultCompatibilityKey(1);
    const bytes = try encodeChunk(alloc, &good, compat, .{});
    defer alloc.free(bytes);

    var dec_arena = std.heap.ArenaAllocator.init(alloc);
    defer dec_arena.deinit();

    // Bit-flipped payload -> SHA-256 reject.
    const flipped = try alloc.dupe(u8, bytes);
    defer alloc.free(flipped);
    flipped[flipped.len - 1] ^= 0x01;
    try std.testing.expectError(error.IntegrityCheckFailed, decodeChunk(alloc, dec_arena.allocator(), flipped, compat, .{}, null));

    // Wrong feature flags / wrong semantics version / wrong deps fingerprint.
    try std.testing.expectError(error.FeatureFlagsMismatch, decodeChunk(alloc, dec_arena.allocator(), bytes, defaultCompatibilityKey(2), .{}, null));
    var wrong_ver = compat;
    wrong_ver.engine_semantics_version += 1;
    try std.testing.expectError(error.SemanticsVersionMismatch, decodeChunk(alloc, dec_arena.allocator(), bytes, wrong_ver, .{}, null));
    var wrong_deps = compat;
    wrong_deps.deps_fingerprint[0] ^= 0xff;
    try std.testing.expectError(error.DependencyRevisionMismatch, decodeChunk(alloc, dec_arena.allocator(), bytes, wrong_deps, .{}, null));

    // Resource limits enforced before allocation.
    try std.testing.expectError(error.ResourceLimitExceeded, decodeChunk(alloc, dec_arena.allocator(), bytes, compat, .{ .max_artifact_bytes = 32 }, null));

    // Re-signed hostile bytecode with out-of-bounds jump target and out-of-bounds local slot -> rejected by validateChunk!
    var bad_jmp = bc.Chunk.init(sa);
    bad_jmp.local_count = 1;
    _ = try bad_jmp.emit(.jump, 99);
    const bad_jmp_bytes = try encodeChunk(alloc, &bad_jmp, compat, .{});
    defer alloc.free(bad_jmp_bytes);
    try std.testing.expectError(error.InvalidJumpTarget, decodeChunk(alloc, dec_arena.allocator(), bad_jmp_bytes, compat, .{}, null));

    var bad_local = bc.Chunk.init(sa);
    bad_local.local_count = 1;
    _ = try bad_local.emit(.load_local, 5);
    const bad_local_bytes = try encodeChunk(alloc, &bad_local, compat, .{});
    defer alloc.free(bad_local_bytes);
    try std.testing.expectError(error.InvalidOperandIndex, decodeChunk(alloc, dec_arena.allocator(), bad_local_bytes, compat, .{}, null));
}

test "bytecode_artifact: portable source-location map round-trip, O(log N) lookup, and fail-closed validation (#499 / #1242)" {
    const alloc = std.testing.allocator;
    var src_arena = std.heap.ArenaAllocator.init(alloc);
    defer src_arena.deinit();
    const sa = src_arena.allocator();

    var chunk = bc.Chunk.init(sa);
    chunk.local_count = 1;
    const k1 = try chunk.addConst(Value.num(10));
    const k2 = try chunk.addConst(Value.num(20));
    _ = try chunk.emit(.load_const, k1); // pc 0
    _ = try chunk.emit(.load_const, k2); // pc 1
    _ = try chunk.emit(.add, 0); // pc 2
    _ = try chunk.emit(.store_local, 0); // pc 3
    _ = try chunk.emit(.ret, 0); // pc 4

    const locs = [_]artifact_format.SourceLoc{
        .{ .pc = 1, .byte_offset = 12, .line = 2, .column = 5 },
        .{ .pc = 3, .byte_offset = 28, .line = 3, .column = 1 },
        .{ .pc = 4, .byte_offset = 40, .line = 4, .column = 3 },
    };
    const compat = defaultCompatibilityKey(0x1234);
    const bytes = try encodeChunkWithSourceMap(alloc, &chunk, &locs, compat, .{});
    defer alloc.free(bytes);

    var dec_arena = std.heap.ArenaAllocator.init(alloc);
    defer dec_arena.deinit();
    const dec = try decodeChunkWithSourceMap(alloc, dec_arena.allocator(), bytes, compat, .{}, null);

    try std.testing.expectEqual(@as(usize, 3), dec.source_locs.len);
    try std.testing.expect(dec.lookupSourceLoc(0) == null);
    try std.testing.expectEqual(@as(u32, 2), dec.lookupSourceLoc(1).?.line);
    try std.testing.expectEqual(@as(u32, 2), dec.lookupSourceLoc(2).?.line);
    try std.testing.expectEqual(@as(u32, 3), dec.lookupSourceLoc(3).?.line);
    try std.testing.expectEqual(@as(u32, 4), dec.lookupSourceLoc(4).?.line);
    try std.testing.expectEqual(@as(u32, 4), dec.lookupSourceLoc(99).?.line);

    // Reject out-of-bounds PC, non-monotonic PC, and zero line/column.
    const oob_locs = [_]artifact_format.SourceLoc{.{ .pc = 5, .byte_offset = 0, .line = 1, .column = 1 }};
    try std.testing.expectError(error.InvalidSourceLoc, encodeChunkWithSourceMap(alloc, &chunk, &oob_locs, compat, .{}));

    const unsorted_locs = [_]artifact_format.SourceLoc{
        .{ .pc = 2, .byte_offset = 10, .line = 2, .column = 1 },
        .{ .pc = 2, .byte_offset = 14, .line = 3, .column = 1 },
    };
    try std.testing.expectError(error.InvalidSourceLoc, encodeChunkWithSourceMap(alloc, &chunk, &unsorted_locs, compat, .{}));

    const zero_line = [_]artifact_format.SourceLoc{.{ .pc = 0, .byte_offset = 0, .line = 0, .column = 1 }};
    try std.testing.expectError(error.InvalidSourceLoc, encodeChunkWithSourceMap(alloc, &chunk, &zero_line, compat, .{}));
}

test "bytecode_artifact: deterministic ES module round-trip, compile-once/load-many isolation, and hostile rejection (#499 / #1242)" {
    const alloc = std.testing.allocator;
    var src_arena = std.heap.ArenaAllocator.init(alloc);
    defer src_arena.deinit();
    const sa = src_arena.allocator();

    var chunk = bc.Chunk.init(sa);
    chunk.local_count = 2;
    const k_msg = try chunk.addConst(try Value.strAlloc(sa, "module-ok"));
    const n_val = try chunk.addName("value");
    _ = try chunk.emit(.load_const, k_msg);
    _ = try chunk.emit(.load_local, 0);
    _ = try chunk.emit(.get_prop, n_val);
    _ = try chunk.emit(.pop, 0);
    _ = try chunk.emit(.ret, 0);

    const attrs = [_]ImportAttribute{.{ .key = "type", .value = "json" }};
    const reqs = [_]ModuleRequest{
        .{ .specifier = "./dep.js" },
        .{ .specifier = "./config.json", .attributes = &attrs },
    };
    const imps = [_]ImportEntry{
        .{ .module_request_index = 0, .kind = .named, .import_name = "foo", .local_name = "localFoo" },
        .{ .module_request_index = 1, .kind = .default, .local_name = "cfg" },
        .{ .module_request_index = 0, .kind = .namespace, .local_name = "depNs" },
    };
    const lexps = [_]LocalExportEntry{
        .{ .export_name = "default", .local_name = "localFoo" },
    };
    const iexps = [_]IndirectExportEntry{
        .{ .module_request_index = 0, .import_name = "bar", .export_name = "reexportedBar" },
    };
    const sexps = [_]u32{0};
    const locs = [_]artifact_format.SourceLoc{
        .{ .pc = 0, .byte_offset = 0, .line = 1, .column = 1 },
        .{ .pc = 2, .byte_offset = 24, .line = 3, .column = 7 },
    };

    const meta = ModuleMetadata{
        .specifier = "app/entry.mjs",
        .is_async = true,
        .requested_modules = &reqs,
        .import_entries = &imps,
        .local_exports = &lexps,
        .indirect_exports = &iexps,
        .star_exports = &sexps,
        .source_locs = &locs,
    };

    const compat = defaultCompatibilityKey(0x77);
    const mod_bytes1 = try encodeModuleArtifact(alloc, &chunk, meta, compat, .{});
    defer alloc.free(mod_bytes1);
    const mod_bytes2 = try encodeModuleArtifact(alloc, &chunk, meta, compat, .{});
    defer alloc.free(mod_bytes2);
    try std.testing.expectEqualSlices(u8, mod_bytes1, mod_bytes2);

    // Compile-once: decode one shared immutable DecodedModuleArtifact.
    var shared = try decodeModuleArtifact(alloc, mod_bytes1, compat, .{});
    defer shared.deinit();

    try std.testing.expectEqualStrings("app/entry.mjs", shared.specifier);
    try std.testing.expect(shared.is_async);
    try std.testing.expectEqual(@as(usize, 2), shared.requested_modules.len);
    try std.testing.expectEqualStrings("json", shared.requested_modules[1].attributes[0].value);
    try std.testing.expectEqual(@as(usize, 3), shared.import_entries.len);
    try std.testing.expectEqual(ImportKind.namespace, shared.import_entries[2].kind);
    try std.testing.expectEqual(@as(usize, 1), shared.local_exports.len);
    try std.testing.expectEqual(@as(usize, 1), shared.indirect_exports.len);
    try std.testing.expectEqual(@as(usize, 1), shared.star_exports.len);
    try std.testing.expectEqual(@as(u32, 3), shared.lookupSourceLoc(2).?.line);

    // Load-many: materialize into two independent realm arenas and prove IC isolation.
    var realm_a = std.heap.ArenaAllocator.init(alloc);
    defer realm_a.deinit();
    var realm_b = std.heap.ArenaAllocator.init(alloc);
    defer realm_b.deinit();

    const mat_a = try shared.materializeIntoRealm(alloc, realm_a.allocator(), .{}, null);
    const mat_b = try shared.materializeIntoRealm(alloc, realm_b.allocator(), .{}, null);
    try std.testing.expectEqualStrings("app/entry.mjs", mat_a.specifier);
    try std.testing.expect(mat_a.chunk.ics.len == 1 and mat_b.chunk.ics.len == 1);
    try std.testing.expect(@intFromPtr(mat_a.chunk.ics.ptr) != @intFromPtr(mat_b.chunk.ics.ptr));
    mat_a.chunk.ics[0].slot = 99;
    try std.testing.expectEqual(@as(u32, 0), mat_b.chunk.ics[0].slot);

    // Cross-kind rejection: `.js_module` rejected by `decodeChunk` and `.js_bytecode` rejected by `decodeModuleArtifact`.
    try std.testing.expectError(error.InvalidArtifactKind, decodeChunk(alloc, realm_a.allocator(), mod_bytes1, compat, .{}, null));
    const plain_bytes = try encodeChunk(alloc, &chunk, compat, .{});
    defer alloc.free(plain_bytes);
    try std.testing.expectError(error.InvalidArtifactKind, decodeModuleArtifact(alloc, plain_bytes, compat, .{}));

    // Bit-flipped SHA-256 rejection.
    const corrupt = try alloc.dupe(u8, mod_bytes1);
    defer alloc.free(corrupt);
    corrupt[corrupt.len - 1] ^= 0x80;
    try std.testing.expectError(error.IntegrityCheckFailed, decodeModuleArtifact(alloc, corrupt, compat, .{}));

    // Duplicate export name across local + indirect exports -> DuplicateExportName.
    var dup_exp = meta;
    const dup_indirect = [_]IndirectExportEntry{
        .{ .module_request_index = 0, .import_name = "x", .export_name = "default" },
    };
    dup_exp.indirect_exports = &dup_indirect;
    try std.testing.expectError(error.DuplicateExportName, encodeModuleArtifact(alloc, &chunk, dup_exp, compat, .{}));

    // Duplicate import local binding -> DuplicateImportBinding.
    var dup_imp = meta;
    const dup_imports = [_]ImportEntry{
        .{ .module_request_index = 0, .kind = .named, .import_name = "a", .local_name = "dup" },
        .{ .module_request_index = 0, .kind = .named, .import_name = "b", .local_name = "dup" },
    };
    dup_imp.import_entries = &dup_imports;
    try std.testing.expectError(error.DuplicateImportBinding, encodeModuleArtifact(alloc, &chunk, dup_imp, compat, .{}));

    // Out-of-bounds module_request_index -> InvalidModuleRequestIndex.
    var oob_req = meta;
    const bad_star = [_]u32{5};
    oob_req.star_exports = &bad_star;
    try std.testing.expectError(error.InvalidModuleRequestIndex, encodeModuleArtifact(alloc, &chunk, oob_req, compat, .{}));

    // Hostile OOB jump embedded inside module chunk -> rejected at decodeModuleArtifact time!
    var bad_chunk = bc.Chunk.init(sa);
    _ = try bad_chunk.emit(.jump, 999);
    const bad_mod = try encodeModuleArtifact(alloc, &bad_chunk, .{ .specifier = "bad.mjs" }, compat, .{});
    defer alloc.free(bad_mod);
    try std.testing.expectError(error.InvalidJumpTarget, decodeModuleArtifact(alloc, bad_mod, compat, .{}));
}
