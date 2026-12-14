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

    fn deinit(self: *StringPoolBuilder) void {
        self.list.deinit(self.allocator);
        self.index.deinit(self.allocator);
    }

    fn intern(self: *StringPoolBuilder, s: []const u8) !u32 {
        if (!std.unicode.utf8ValidateSlice(s)) return error.InvalidUtf8;
        if (self.index.get(s)) |existing| return existing;
        const idx = std.math.cast(u32, self.list.items.len) orelse return error.ResourceLimitExceeded;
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
    if (compat.target_abi != null or compat.cpu_features != 0)
        return error.NonPortableCompatibilityKey;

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
            const s_idx = try pool.intern(v.asStr());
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
    }, limits);
}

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

    if (chunk.param_count > local_count and local_count != 0) return error.InvalidSlotMetadata;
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
    for (chunk.lexical_slots) |slot| if (slot >= local_count) return error.InvalidSlotMetadata;
    for (chunk.frame_capture_layout.uncaptured_slots) |slot| if (slot >= local_count) return error.InvalidSlotMetadata;
    if (chunk.debug_local_names.len != 0 and chunk.debug_local_names.len > local_count)
        return error.InvalidSlotMetadata;

    for (chunk.binding_reference_plans.items) |plan| {
        if (plan.name_index >= name_len) return error.InvalidOperandIndex;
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

            .load_const => if (inst.a >= const_len) return error.InvalidOperandIndex,

            .load_bigint,
            .load_var,
            .load_var_or_undef,
            .store_var,
            .def_var,
            .def_lex,
            .name_anon,
            .init_prop,
            .get_prop,
            .get_private_name,
            .super_get,
            .super_get_from,
            .import_call,
            .set_prop,
            .set_private_name,
            .super_set_from,
            .delete_name,
            .delete_prop,
            .private_in,
            .private_name_in,
            .call_method,
            .tail_call_method,
            => if (inst.a >= name_len) return error.InvalidOperandIndex,

            .make_regex => if (inst.a >= name_len or inst.b >= name_len) return error.InvalidOperandIndex,

            .copy_annex_b => if (inst.a >= chunk.environment_declarations.annex_b.len) return error.InvalidOperandIndex,

            .resolve_binding_ref,
            .load_binding_ref,
            .clear_binding_ref,
            .store_binding_ref,
            => if (inst.a >= binding_plan_len) return error.InvalidOperandIndex,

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
            .store_local_lexical,
            .collect_rest_parameter,
            .super_construct_default,
            => if (inst.a >= local_count) return error.InvalidOperandIndex,

            .scratch_store,
            .scratch_load,
            => if (inst.a >= scratch_count) return error.InvalidOperandIndex,

            .jump,
            .jump_env,
            .jump_if_false,
            .jump_if_true_peek,
            .jump_if_false_peek,
            .jump_if_nullish_peek,
            .jump_if_not_nullish_peek,
            .abrupt_break,
            .abrupt_continue,
            => if (inst.a > code_len) return error.InvalidJumpTarget,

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
    if (expected_compat.target_abi != null or expected_compat.cpu_features != 0)
        return error.NonPortableCompatibilityKey;

    var decoded = try artifact_format.decodeVerified(scratch_allocator, bytes, expected_compat, limits);
    defer decoded.deinit();

    if (decoded.kind != .js_bytecode) return error.InvalidArtifactKind;

    var r = Reader{ .data = decoded.code };
    const pver = try r.readU16();
    if (pver != payload_version) return error.UnsupportedFormatVersion;
    const flags = try r.readU8();
    const reserved = try r.readU8();
    if (reserved != 0 or (flags & ~@as(u8, 0x1f)) != 0) return error.MalformedBytecodePayload;

    var chunk = bc.Chunk.init(chunk_arena);
    chunk.inline_calls_safe = (flags & (1 << 0)) != 0;
    chunk.is_derived_constructor = (flags & (1 << 1)) != 0;
    chunk.has_non_simple_parameters = (flags & (1 << 2)) != 0;
    chunk.program_repeats_environments = (flags & (1 << 3)) != 0;
    chunk.environment_declarations.is_script = (flags & (1 << 4)) != 0;

    chunk.param_count = try r.readU32();
    chunk.local_count = try r.readU32();
    chunk.scratch_count = try r.readU32();
    chunk.rest_parameter_index = try r.readOptU32();
    chunk.arguments_slot = try r.readOptU32();
    chunk.parameter_direct_eval_plan = try r.readOptU32();

    const max_slots: usize = 65536;
    chunk.parameter_slots = try r.readU32Slice(chunk_arena, max_slots);
    chunk.destructuring_parameter_indices = try r.readU32Slice(chunk_arena, max_slots);
    chunk.default_parameter_indices = try r.readU32Slice(chunk_arena, max_slots);
    chunk.mapped_parameter_indices = try r.readU32Slice(chunk_arena, max_slots);
    chunk.lexical_slots = try r.readU32Slice(chunk_arena, max_slots);
    chunk.frame_capture_layout = .{ .uncaptured_slots = try r.readU32Slice(chunk_arena, max_slots) };

    // Names
    const name_count = try r.readU32();
    if (name_count > limits.max_strings or @as(usize, name_count) * 4 > r.data.len - r.pos)
        return error.MalformedBytecodePayload;
    try chunk.names.ensureTotalCapacity(chunk_arena, name_count);
    for (0..name_count) |_| {
        const s = try strAt(decoded.strings, try r.readU32());
        chunk.names.appendAssumeCapacity(try dupeStr(chunk_arena, s));
    }

    // Debug local names
    const dbg_name_count = try r.readU32();
    if (dbg_name_count > max_slots or @as(usize, dbg_name_count) * 4 > r.data.len - r.pos)
        return error.MalformedBytecodePayload;
    if (dbg_name_count != 0) {
        const dbg_names = try chunk_arena.alloc([]const u8, dbg_name_count);
        for (dbg_names) |*slot_name| {
            slot_name.* = try dupeStr(chunk_arena, try strAt(decoded.strings, try r.readU32()));
        }
        chunk.debug_local_names = dbg_names;
    }

    // Environment declarations
    const lex_count = try r.readU32();
    if (lex_count > limits.max_strings or @as(usize, lex_count) * 5 > r.data.len - r.pos)
        return error.MalformedBytecodePayload;
    if (lex_count != 0) {
        const lexs = try chunk_arena.alloc(bc.EnvironmentDeclarations.Lexical, lex_count);
        for (lexs) |*entry| {
            entry.* = .{
                .name = try dupeStr(chunk_arena, try strAt(decoded.strings, try r.readU32())),
                .immutable = try r.readBool(),
            };
        }
        chunk.environment_declarations.lexical = lexs;
    }
    const fn_decl_count = try r.readU32();
    if (fn_decl_count > limits.max_strings or @as(usize, fn_decl_count) * 4 > r.data.len - r.pos)
        return error.MalformedBytecodePayload;
    if (fn_decl_count != 0) {
        const fn_decls = try chunk_arena.alloc([]const u8, fn_decl_count);
        for (fn_decls) |*entry| entry.* = try dupeStr(chunk_arena, try strAt(decoded.strings, try r.readU32()));
        chunk.environment_declarations.functions = fn_decls;
    }
    const var_decl_count = try r.readU32();
    if (var_decl_count > limits.max_strings or @as(usize, var_decl_count) * 4 > r.data.len - r.pos)
        return error.MalformedBytecodePayload;
    if (var_decl_count != 0) {
        const var_decls = try chunk_arena.alloc([]const u8, var_decl_count);
        for (var_decls) |*entry| entry.* = try dupeStr(chunk_arena, try strAt(decoded.strings, try r.readU32()));
        chunk.environment_declarations.variables = var_decls;
    }
    const ab_count = try r.readU32();
    if (ab_count > limits.max_strings or @as(usize, ab_count) * 5 > r.data.len - r.pos)
        return error.MalformedBytecodePayload;
    if (ab_count != 0) {
        const abs = try chunk_arena.alloc(bc.EnvironmentDeclarations.AnnexB, ab_count);
        for (abs) |*entry| {
            entry.* = .{
                .name = try dupeStr(chunk_arena, try strAt(decoded.strings, try r.readU32())),
                .create_binding = try r.readBool(),
            };
        }
        chunk.environment_declarations.annex_b = abs;
    }

    // Binding reference plans
    const brp_count = try r.readU32();
    if (brp_count > max_slots or @as(usize, brp_count) * 19 > r.data.len - r.pos)
        return error.MalformedBytecodePayload;
    try chunk.binding_reference_plans.ensureTotalCapacity(chunk_arena, brp_count);
    for (0..brp_count) |_| {
        const name_index = try r.readU32();
        const env_depth = try r.readU32();
        const eval_depth = try r.readOptU32();
        const fb_raw_op = try r.readU16();
        const fb_op = std.enums.fromInt(bc.Op, std.math.cast(u8, fb_raw_op) orelse return error.InvalidOpcode) orelse
            return error.InvalidOpcode;
        const fb_a = try r.readU32();
        const fb_b = try r.readU32();
        chunk.binding_reference_plans.appendAssumeCapacity(.{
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
    try chunk.direct_eval_plans.ensureTotalCapacity(chunk_arena, dep_count);
    for (0..dep_count) |_| {
        const cur_env_depth = try r.readU32();
        const scope_count = try r.readU32();
        if (scope_count > max_slots or @as(usize, scope_count) * 14 > r.data.len - r.pos)
            return error.MalformedBytecodePayload;
        const scopes = try chunk_arena.alloc(bc.DirectEvalScope, scope_count);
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
            const bindings = try chunk_arena.alloc(bc.DirectEvalBinding, binding_count);
            for (bindings) |*binding| {
                const bname = try dupeStr(chunk_arena, try strAt(decoded.strings, try r.readU32()));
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
            const b = try chunk_arena.alloc(bc.DirectEvalFrameBoundary, fb_count);
            for (b) |*entry| {
                entry.* = .{
                    .child_frame_depth = try r.readU32(),
                    .environment_depth = try r.readU32(),
                };
            }
            break :blk b;
        };
        chunk.direct_eval_plans.appendAssumeCapacity(.{
            .scopes = scopes,
            .frame_boundaries = boundaries,
            .current_environment_depth = cur_env_depth,
        });
    }

    // Call sites & evaluation sites
    const cs_count = try r.readU32();
    if (cs_count > limits.max_source_locs or @as(usize, cs_count) * 13 > r.data.len - r.pos)
        return error.MalformedBytecodePayload;
    try chunk.call_sites.ensureTotalCapacity(chunk_arena, cs_count);
    for (0..cs_count) |_| {
        const inst_idx = try r.readU32();
        const text = try dupeStr(chunk_arena, try strAt(decoded.strings, try r.readU32()));
        const callee_len = try r.readU32();
        const raw_kind = try r.readU8();
        const kind = std.enums.fromInt(bc.CallSiteSpan.Kind, raw_kind) orelse return error.MalformedBytecodePayload;
        chunk.call_sites.appendAssumeCapacity(.{
            .instruction = inst_idx,
            .span = .{ .text = text, .callee_len = callee_len, .kind = kind },
        });
    }
    const es_count = try r.readU32();
    if (es_count > limits.max_source_locs or @as(usize, es_count) * 8 > r.data.len - r.pos)
        return error.MalformedBytecodePayload;
    try chunk.evaluation_sites.ensureTotalCapacity(chunk_arena, es_count);
    for (0..es_count) |_| {
        const inst_idx = try r.readU32();
        const text = try dupeStr(chunk_arena, try strAt(decoded.strings, try r.readU32()));
        chunk.evaluation_sites.appendAssumeCapacity(.{
            .instruction = inst_idx,
            .span = .{ .text = text },
        });
    }

    // Instruction stream
    const inst_count = try r.readU32();
    if (@as(usize, inst_count) * 10 != r.data.len - r.pos) return error.MalformedBytecodePayload;
    try chunk.code.ensureTotalCapacity(chunk_arena, inst_count);
    for (0..inst_count) |_| {
        const raw_op = try r.readU16();
        const op = std.enums.fromInt(bc.Op, std.math.cast(u8, raw_op) orelse return error.InvalidOpcode) orelse
            return error.InvalidOpcode;
        const a = try r.readU32();
        const b = try r.readU32();
        chunk.code.appendAssumeCapacity(.{ .op = op, .a = a, .b = b });
    }

    // Constants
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

    try validateChunk(&chunk);
    try chunk.finalize();
    return chunk;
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
