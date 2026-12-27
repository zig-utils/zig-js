//! Versioned immutable realm-bootstrap snapshot codec & isolated materializer (#499 / #479 / #1219).
//!
//! Connects `ZJSB` `.realm_template` (`src/artifact_format.zig`) to immutable
//! realm bootstrap state:
//! - Canonical UTF-8 atom table
//! - Topologically ordered immutable `Shape` transition DAG (`add` / `delete`
//!   edges with strict `parent_index < shape_index` acyclicity)
//! - Named portable builtin bytecode chunks encoded via `src/bytecode_artifact.zig`
//!
//! Per-realm globals, prototypes, registries, jobs, handles, GC state, shape
//! entropy secrets, and mutable inline caches are NEVER serialized; each
//! `materializeIntoRealm(...)` call constructs an independent per-realm arena
//! copy from one shared read-only `DecodedSnapshot`.

const std = @import("std");
const engine_options = @import("engine_options");
const artifact_format = @import("artifact_format.zig");
const bytecode_artifact = @import("bytecode_artifact.zig");
const bc = @import("bytecode.zig");
const shape_mod = @import("shape.zig");
const value = @import("value.zig");

const Shape = shape_mod.Shape;

pub const semantics_version: u32 = 1;
pub const payload_version: u16 = 1;

pub const RealmSnapshotError = bytecode_artifact.BytecodeArtifactError || error{
    MalformedSnapshotPayload,
    InvalidShapeParent,
    InvalidShapeOp,
    InvalidAtomIndex,
    DuplicateBuiltinName,
    InvalidDeleteTransition,
};

/// Stable bitmask capturing compile-time `engine_options` profile switches so a
/// snapshot built with Intl/Wasm/Temporal/legacy-encodings enabled or disabled
/// never loads into a differently configured engine build.
pub fn engineOptionFeatureBits() u64 {
    var mask: u64 = 0;
    if (engine_options.enable_intl) mask |= 1 << 0;
    if (engine_options.enable_wasm) mask |= 1 << 1;
    if (engine_options.enable_temporal) mask |= 1 << 2;
    if (engine_options.enable_legacy_encodings) mask |= 1 << 3;
    return mask;
}

/// Deterministic 16-byte dependency fingerprint combining the realm-snapshot
/// schema version with `bytecode_artifact.opcode_schema_fingerprint`.
pub const snapshot_schema_fingerprint: [16]u8 = blk: {
    @setEvalBranchQuota(100_000);
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update("zig-js:realm_snapshot:v1:");
    hasher.update(&bytecode_artifact.opcode_schema_fingerprint);
    const digest = hasher.finalResult();
    break :blk digest[0..16].*;
};

/// Construct a portable `CompatibilityKey` pinned to the current engine build
/// profile, bytecode ISA schema, and caller-supplied high feature bits (`<< 8`).
pub fn defaultCompatibilityKey(extra_feature_flags: u64) artifact_format.CompatibilityKey {
    return .{
        .engine_semantics_version = semantics_version,
        .feature_flags = engineOptionFeatureBits() | (extra_feature_flags << 8),
        .target_abi = null,
        .cpu_features = 0,
        .deps_fingerprint = snapshot_schema_fingerprint,
    };
}

pub const ShapeTransitionOp = enum(u8) {
    add = 0,
    delete = 1,
};

/// One transition node in the immutable shape template DAG.
/// Shape index `0` is the implicit empty root shape; node `i` (0-based in
/// `shapes`, corresponding to shape index `i + 1`) MUST satisfy
/// `parent_shape_index <= i` so the graph is guaranteed acyclic in O(N).
pub const ShapeTransitionTemplate = struct {
    parent_shape_index: u32,
    name: []const u8,
    op: ShapeTransitionOp = .add,
};

pub const BuiltinChunkTemplate = struct {
    name: []const u8,
    chunk: *const bc.Chunk,
};

pub const SnapshotView = struct {
    atoms: []const []const u8 = &.{},
    shapes: []const ShapeTransitionTemplate = &.{},
    builtins: []const BuiltinChunkTemplate = &.{},
};

pub const DecodedShapeTransition = struct {
    parent_shape_index: u32,
    name: []const u8,
    op: ShapeTransitionOp,
};

pub const DecodedBuiltinTemplate = struct {
    name: []const u8,
    zjsb_bytes: []const u8,
    /// Pre-decoded, pre-validated immutable chunk template owned by
    /// `DecodedSnapshot.template_arena`. `materializeIntoRealm()` clones from
    /// this template without re-running SHA-256 verification, ZJSB decoding,
    /// or bytecode validation (#479 / #499 / #1274).
    template_chunk: bc.Chunk,
};

/// Immutable, shareable, already-verified realm snapshot owned by `allocator`.
/// Safe to share read-only across repeated concurrent `materializeIntoRealm(...)`
/// calls.
pub const DecodedSnapshot = struct {
    allocator: std.mem.Allocator,
    compat: artifact_format.CompatibilityKey,
    sha256: [32]u8,
    atoms: [][]u8,
    shapes: []DecodedShapeTransition,
    builtins: []DecodedBuiltinTemplate,
    // Backing buffers owned by this snapshot (sliced by `shapes` and `builtins`).
    owned_strings: [][]u8,
    owned_builtin_blobs: [][]u8,
    // Heap-allocated arena owning all pre-decoded `template_chunk` tables so
    // moving `DecodedSnapshot` by value preserves internal slice pointers.
    template_arena: *std.heap.ArenaAllocator,
    estimated_bytes: usize,
    // Peak table counts/sizes across the outer snapshot and every embedded ZJSB
    // builtin so cache hits enforce every ResourceLimits field in O(1).
    peak_strings: usize = 0,
    peak_string_bytes: usize = 0,
    peak_constants: usize = 0,
    peak_code_bytes: usize = 0,
    peak_handlers: usize = 0,
    peak_source_locs: usize = 0,
    peak_builtin_artifact_bytes: usize = 0,

    pub fn deinit(self: *DecodedSnapshot) void {
        self.template_arena.deinit();
        self.allocator.destroy(self.template_arena);
        for (self.atoms) |s| self.allocator.free(s);
        self.allocator.free(self.atoms);
        self.allocator.free(self.shapes);
        self.allocator.free(self.builtins);
        for (self.owned_strings) |s| self.allocator.free(s);
        self.allocator.free(self.owned_strings);
        for (self.owned_builtin_blobs) |b| self.allocator.free(b);
        self.allocator.free(self.owned_builtin_blobs);
        self.* = undefined;
    }

    pub fn estimatedBytes(self: *const DecodedSnapshot) usize {
        return self.estimated_bytes;
    }
};

pub const MaterializedBuiltin = struct {
    name: []const u8,
    chunk: bc.Chunk,
};

/// Per-realm isolated bootstrap state allocated entirely inside `realm_arena`.
/// Zero shared mutable state with the `DecodedSnapshot` or sibling realms.
pub const MaterializedRealm = struct {
    root_shape: *Shape,
    /// `shapes[0] == root_shape`; `shapes[i + 1]` is the result of applying
    /// `snapshot.shapes[i]`.
    shapes: []*Shape,
    atoms: [][]const u8,
    builtins: []MaterializedBuiltin,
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

const Reader = struct {
    data: []const u8,
    pos: usize = 0,

    fn readU8(self: *Reader) RealmSnapshotError!u8 {
        if (self.data.len - self.pos < 1) return error.MalformedSnapshotPayload;
        const v = self.data[self.pos];
        self.pos += 1;
        return v;
    }

    fn readU16(self: *Reader) RealmSnapshotError!u16 {
        if (self.data.len - self.pos < 2) return error.MalformedSnapshotPayload;
        const v = std.mem.readInt(u16, self.data[self.pos..][0..2], .little);
        self.pos += 2;
        return v;
    }

    fn readU32(self: *Reader) RealmSnapshotError!u32 {
        if (self.data.len - self.pos < 4) return error.MalformedSnapshotPayload;
        const v = std.mem.readInt(u32, self.data[self.pos..][0..4], .little);
        self.pos += 4;
        return v;
    }

    fn readBytes(self: *Reader, len: usize) RealmSnapshotError![]const u8 {
        if (self.data.len - self.pos < len) return error.MalformedSnapshotPayload;
        const slice = self.data[self.pos..][0..len];
        self.pos += len;
        return slice;
    }
};

const StringPoolBuilder = struct {
    allocator: std.mem.Allocator,
    list: std.ArrayListUnmanaged([]const u8) = .empty,
    index: std.StringHashMapUnmanaged(u32) = .empty,

    fn deinit(self: *StringPoolBuilder) void {
        self.list.deinit(self.allocator);
        self.index.deinit(self.allocator);
    }

    fn intern(self: *StringPoolBuilder, s: []const u8) RealmSnapshotError!u32 {
        if (!artifact_format.isValidWtf8(s)) return error.InvalidUtf8;
        if (self.index.get(s)) |existing| return existing;
        const idx = std.math.cast(u32, self.list.items.len) orelse return error.ResourceLimitExceeded;
        try self.list.append(self.allocator, s);
        try self.index.put(self.allocator, s, idx);
        return idx;
    }
};

/// Validate a topologically ordered shape transition tree in O(N) time via
/// iterative DFS with an ancestor active-key map (preventing O(N^2) DoS on
/// deep linear chains while enforcing duplicate-add and missing-delete rules).
fn validateShapeTransitions(
    comptime T: type,
    allocator: std.mem.Allocator,
    shapes: []const T,
) RealmSnapshotError!void {
    const n = shapes.len;
    if (n == 0) return;

    const none = std.math.maxInt(u32);
    const child_head = try allocator.alloc(u32, n + 1);
    defer allocator.free(child_head);
    @memset(child_head, none);

    const child_next = try allocator.alloc(u32, n);
    defer allocator.free(child_next);

    // Build reverse-linked child lists in reverse order so DFS visits children
    // in topological order.
    var rev = n;
    while (rev > 0) {
        rev -= 1;
        const parent = shapes[rev].parent_shape_index;
        if (parent > rev) return error.InvalidShapeParent;
        child_next[rev] = child_head[parent];
        child_head[parent] = @intCast(rev);
    }

    const Frame = struct {
        tr_idx: u32,
        next_child: u32,
        had_key: bool,
        prev_present: bool,
    };
    var stack: std.ArrayListUnmanaged(Frame) = .empty;
    defer stack.deinit(allocator);
    try stack.ensureTotalCapacity(allocator, @min(n + 1, 256));

    var present_keys = std.StringHashMapUnmanaged(bool).empty;
    defer present_keys.deinit(allocator);

    try stack.append(allocator, .{
        .tr_idx = none,
        .next_child = child_head[0],
        .had_key = false,
        .prev_present = false,
    });

    while (stack.items.len > 0) {
        const top = &stack.items[stack.items.len - 1];
        const child = top.next_child;
        if (child != none) {
            top.next_child = child_next[child];
            const tr = shapes[child];
            const gop = try present_keys.getOrPut(allocator, tr.name);
            const had_key = gop.found_existing;
            const prev_present = if (had_key) gop.value_ptr.* else false;
            if (tr.op == .delete and !prev_present) return error.InvalidDeleteTransition;
            if (tr.op == .add and prev_present) return error.MalformedSnapshotPayload;
            gop.value_ptr.* = (tr.op == .add);
            try stack.append(allocator, .{
                .tr_idx = child,
                .next_child = child_head[child + 1],
                .had_key = had_key,
                .prev_present = prev_present,
            });
        } else {
            const finished = stack.pop().?;
            if (finished.tr_idx != none) {
                const name = shapes[finished.tr_idx].name;
                if (finished.had_key) {
                    present_keys.putAssumeCapacity(name, finished.prev_present);
                } else {
                    _ = present_keys.remove(name);
                }
            }
        }
    }
}

/// Encode immutable realm bootstrap state into a deterministic, SHA-256-protected
/// `ZJSB` (`.realm_template`) byte slice owned by `allocator`.
pub fn encodeSnapshot(
    allocator: std.mem.Allocator,
    view: SnapshotView,
    compat: artifact_format.CompatibilityKey,
    limits: artifact_format.ResourceLimits,
) RealmSnapshotError![]u8 {
    if (compat.target_abi != null or compat.cpu_features != 0)
        return error.NonPortableCompatibilityKey;

    var pool = StringPoolBuilder{ .allocator = allocator };
    defer pool.deinit();

    var payload: std.ArrayListUnmanaged(u8) = .empty;
    defer payload.deinit(allocator);

    try writeU16(&payload, allocator, payload_version);
    try writeU16(&payload, allocator, 0); // reserved

    // 1. Canonical atoms
    try writeU32(&payload, allocator, std.math.cast(u32, view.atoms.len) orelse return error.ResourceLimitExceeded);
    for (view.atoms) |atom| {
        try writeU32(&payload, allocator, try pool.intern(atom));
    }

    // 2. Topologically ordered immutable shape transition DAG
    try validateShapeTransitions(std.meta.Elem(@TypeOf(view.shapes)), allocator, view.shapes);
    try writeU32(&payload, allocator, std.math.cast(u32, view.shapes.len) orelse return error.ResourceLimitExceeded);
    for (view.shapes) |tr| {
        try writeU32(&payload, allocator, tr.parent_shape_index);
        try writeU32(&payload, allocator, try pool.intern(tr.name));
        try writeU8(&payload, allocator, @intFromEnum(tr.op));
    }

    // 3. Named portable builtin bytecode chunks (each encoded as a verified ZJSB .js_bytecode blob)
    var seen_builtins = std.StringHashMapUnmanaged(void).empty;
    defer seen_builtins.deinit(allocator);
    const bc_compat = bytecode_artifact.defaultCompatibilityKey(compat.feature_flags);

    try writeU32(&payload, allocator, std.math.cast(u32, view.builtins.len) orelse return error.ResourceLimitExceeded);
    for (view.builtins) |builtin_tmpl| {
        const gop = try seen_builtins.getOrPut(allocator, builtin_tmpl.name);
        if (gop.found_existing) return error.DuplicateBuiltinName;
        const name_idx = try pool.intern(builtin_tmpl.name);
        const chunk_bytes = try bytecode_artifact.encodeChunk(allocator, builtin_tmpl.chunk, bc_compat, limits);
        defer allocator.free(chunk_bytes);
        try writeU32(&payload, allocator, name_idx);
        try writeU32(&payload, allocator, std.math.cast(u32, chunk_bytes.len) orelse return error.ResourceLimitExceeded);
        try payload.appendSlice(allocator, chunk_bytes);
    }

    return try artifact_format.encode(allocator, .{
        .kind = .realm_template,
        .compat = compat,
        .strings = pool.list.items,
        .code = payload.items,
    }, limits);
}

/// Fail-closed hostile decoder: verifies `ZJSB` container integrity,
/// `ArtifactKind == .realm_template`, `CompatibilityKey`, `ResourceLimits`,
/// shape DAG acyclicity, duplicate builtin names, and EVERY embedded builtin
/// bytecode chunk BEFORE returning a shareable immutable `DecodedSnapshot`.
pub fn decodeSnapshot(
    allocator: std.mem.Allocator,
    bytes: []const u8,
    expected_compat: artifact_format.CompatibilityKey,
    limits: artifact_format.ResourceLimits,
) RealmSnapshotError!DecodedSnapshot {
    if (expected_compat.target_abi != null or expected_compat.cpu_features != 0)
        return error.NonPortableCompatibilityKey;

    var decoded = try artifact_format.decodeVerified(allocator, bytes, expected_compat, limits);
    defer decoded.deinit();

    if (decoded.kind != .realm_template) return error.InvalidArtifactKind;
    if (decoded.constants.len != 0 or decoded.handlers.len != 0 or decoded.source_locs.len != 0)
        return error.MalformedSnapshotPayload;

    var r = Reader{ .data = decoded.code };
    const pver = try r.readU16();
    if (pver != payload_version) return error.UnsupportedFormatVersion;
    if ((try r.readU16()) != 0) return error.MalformedSnapshotPayload;

    // 1. Atoms
    const atom_count = try r.readU32();
    if (atom_count > limits.max_strings or @as(usize, atom_count) * 4 > r.data.len - r.pos)
        return error.MalformedSnapshotPayload;
    const atoms = try allocator.alloc([]u8, atom_count);
    var atoms_init: usize = 0;
    errdefer {
        for (atoms[0..atoms_init]) |s| allocator.free(s);
        allocator.free(atoms);
    }
    for (0..atom_count) |i| {
        const s_idx = try r.readU32();
        if (s_idx >= decoded.strings.len) return error.InvalidAtomIndex;
        atoms[i] = try allocator.dupe(u8, decoded.strings[s_idx]);
        atoms_init += 1;
    }

    // 2. Duplicate backing strings once so shapes & builtins slice stable memory
    const owned_strings = try allocator.alloc([]u8, decoded.strings.len);
    var owned_strings_init: usize = 0;
    errdefer {
        for (owned_strings[0..owned_strings_init]) |s| allocator.free(s);
        allocator.free(owned_strings);
    }
    for (decoded.strings, 0..) |s, i| {
        owned_strings[i] = try allocator.dupe(u8, s);
        owned_strings_init += 1;
    }

    // 3. Shape transitions (strict topological order: parent_shape_index <= i)
    const shape_count = try r.readU32();
    if (shape_count > limits.max_strings or @as(usize, shape_count) * 9 > r.data.len - r.pos)
        return error.MalformedSnapshotPayload;
    const shapes = try allocator.alloc(DecodedShapeTransition, shape_count);
    errdefer allocator.free(shapes);
    for (0..shape_count) |i| {
        const parent = try r.readU32();
        if (parent > i) return error.InvalidShapeParent;
        const name_idx = try r.readU32();
        if (name_idx >= owned_strings.len) return error.InvalidAtomIndex;
        const raw_op = try r.readU8();
        const op = std.enums.fromInt(ShapeTransitionOp, raw_op) orelse return error.InvalidShapeOp;
        shapes[i] = .{
            .parent_shape_index = parent,
            .name = owned_strings[name_idx],
            .op = op,
        };
    }
    try validateShapeTransitions(DecodedShapeTransition, allocator, shapes);

    // 4. Builtin bytecode chunks — validate every embedded ZJSB chunk eagerly!
    const builtin_count = try r.readU32();
    if (builtin_count > limits.max_strings or @as(usize, builtin_count) * 8 > r.data.len - r.pos)
        return error.MalformedSnapshotPayload;
    const builtins = try allocator.alloc(DecodedBuiltinTemplate, builtin_count);
    errdefer allocator.free(builtins);
    const owned_builtin_blobs = try allocator.alloc([]u8, builtin_count);
    var blobs_init: usize = 0;
    errdefer {
        for (owned_builtin_blobs[0..blobs_init]) |b| allocator.free(b);
        allocator.free(owned_builtin_blobs);
    }

    const template_arena = try allocator.create(std.heap.ArenaAllocator);
    template_arena.* = std.heap.ArenaAllocator.init(allocator);
    errdefer {
        template_arena.deinit();
        allocator.destroy(template_arena);
    }

    var seen_builtins = std.StringHashMapUnmanaged(void).empty;
    defer seen_builtins.deinit(allocator);
    const bc_compat = bytecode_artifact.defaultCompatibilityKey(expected_compat.feature_flags);

    var peak_strings: usize = @max(owned_strings.len, @max(atoms.len, @max(shapes.len, builtins.len)));
    var peak_string_bytes: usize = 0;
    for (owned_strings) |s| peak_string_bytes = @max(peak_string_bytes, s.len);
    var peak_constants: usize = 0;
    var peak_code_bytes: usize = decoded.code.len;
    var peak_handlers: usize = 0;
    var peak_source_locs: usize = 0;
    var peak_builtin_artifact_bytes: usize = 0;

    for (0..builtin_count) |i| {
        const name_idx = try r.readU32();
        if (name_idx >= owned_strings.len) return error.InvalidAtomIndex;
        const name = owned_strings[name_idx];
        const gop = try seen_builtins.getOrPut(allocator, name);
        if (gop.found_existing) return error.DuplicateBuiltinName;

        const blob_len = try r.readU32();
        const blob_slice = try r.readBytes(blob_len);

        // Validate and pre-decode every embedded bytecode chunk ONCE into
        // `template_arena` so hostile builtins fail closed at decodeSnapshot()
        // time and materializeIntoRealm() never re-runs SHA-256 or ZJSB decode.
        const template_chunk = try bytecode_artifact.decodeChunk(
            allocator,
            template_arena.allocator(),
            blob_slice,
            bc_compat,
            limits,
            null,
        );

        peak_builtin_artifact_bytes = @max(peak_builtin_artifact_bytes, blob_slice.len);
        if (blob_slice.len >= artifact_format.header_size) {
            const b_strings = std.mem.readInt(u32, blob_slice[44..48], .little);
            const b_constants = std.mem.readInt(u32, blob_slice[48..52], .little);
            const b_code = std.mem.readInt(u32, blob_slice[52..56], .little);
            const b_handlers = std.mem.readInt(u32, blob_slice[56..60], .little);
            const b_locs = std.mem.readInt(u32, blob_slice[60..64], .little);
            peak_strings = @max(peak_strings, b_strings);
            peak_constants = @max(peak_constants, b_constants);
            peak_code_bytes = @max(peak_code_bytes, b_code);
            peak_handlers = @max(peak_handlers, b_handlers);
            peak_source_locs = @max(peak_source_locs, b_locs);
            var pos: usize = artifact_format.header_size;
            var si: u32 = 0;
            while (si < b_strings and pos + 4 <= blob_slice.len) : (si += 1) {
                const slen = std.mem.readInt(u32, blob_slice[pos..][0..4], .little);
                pos += 4;
                if (slen > blob_slice.len - pos) break;
                peak_string_bytes = @max(peak_string_bytes, slen);
                pos += slen;
            }
        }

        owned_builtin_blobs[i] = try allocator.dupe(u8, blob_slice);
        blobs_init += 1;
        builtins[i] = .{
            .name = name,
            .zjsb_bytes = owned_builtin_blobs[i],
            .template_chunk = template_chunk,
        };
    }

    if (r.pos != r.data.len) return error.TrailingBytes;

    var est_bytes: usize = @sizeOf(DecodedSnapshot) + @sizeOf(std.heap.ArenaAllocator);
    est_bytes += atoms.len * @sizeOf([]u8);
    for (atoms) |s| est_bytes += s.len;
    est_bytes += shapes.len * @sizeOf(DecodedShapeTransition);
    est_bytes += builtins.len * @sizeOf(DecodedBuiltinTemplate);
    est_bytes += owned_strings.len * @sizeOf([]u8);
    for (owned_strings) |s| est_bytes += s.len;
    est_bytes += owned_builtin_blobs.len * @sizeOf([]u8);
    for (owned_builtin_blobs) |b| est_bytes += b.len;
    est_bytes += template_arena.queryCapacity();

    return .{
        .allocator = allocator,
        .compat = decoded.compat,
        .sha256 = decoded.sha256,
        .atoms = atoms,
        .shapes = shapes,
        .builtins = builtins,
        .owned_strings = owned_strings,
        .owned_builtin_blobs = owned_builtin_blobs,
        .template_arena = template_arena,
        .estimated_bytes = est_bytes,
        .peak_strings = peak_strings,
        .peak_string_bytes = peak_string_bytes,
        .peak_constants = peak_constants,
        .peak_code_bytes = peak_code_bytes,
        .peak_handlers = peak_handlers,
        .peak_source_locs = peak_source_locs,
        .peak_builtin_artifact_bytes = peak_builtin_artifact_bytes,
    };
}

fn dupeOptionalSlice(comptime T: type, arena: std.mem.Allocator, src: []const T) std.mem.Allocator.Error![]const T {
    if (src.len == 0) return &.{};
    return try arena.dupe(T, src);
}

fn dupeOptionalStr(arena: std.mem.Allocator, s: []const u8) std.mem.Allocator.Error![]const u8 {
    if (s.len == 0) return "";
    return try arena.dupe(u8, s);
}

/// Clone a pre-decoded, pre-validated immutable `bc.Chunk` template into a
/// fresh per-realm arena with ZERO scratch allocations, ZERO SHA-256 hashing,
/// ZERO ZJSB re-parsing, and fresh realm-isolated mutable inline caches,
/// binary profiles, constants, and tiering/profiling state.
fn cloneTemplateChunkIntoRealm(
    scratch_allocator: std.mem.Allocator,
    realm_arena: std.mem.Allocator,
    template: *const bc.Chunk,
    string_materializer: ?bytecode_artifact.StringMaterializer,
) std.mem.Allocator.Error!bc.Chunk {
    var chunk = bc.Chunk.init(realm_arena);
    chunk.inline_calls_safe = template.inline_calls_safe;
    chunk.is_derived_constructor = template.is_derived_constructor;
    chunk.has_non_simple_parameters = template.has_non_simple_parameters;
    chunk.program_repeats_environments = template.program_repeats_environments;

    chunk.param_count = template.param_count;
    chunk.local_count = template.local_count;
    chunk.scratch_count = template.scratch_count;
    chunk.rest_parameter_index = template.rest_parameter_index;
    chunk.arguments_slot = template.arguments_slot;
    chunk.parameter_direct_eval_plan = template.parameter_direct_eval_plan;

    chunk.parameter_slots = try dupeOptionalSlice(u32, realm_arena, template.parameter_slots);
    chunk.destructuring_parameter_indices = try dupeOptionalSlice(u32, realm_arena, template.destructuring_parameter_indices);
    chunk.default_parameter_indices = try dupeOptionalSlice(u32, realm_arena, template.default_parameter_indices);
    chunk.mapped_parameter_indices = try dupeOptionalSlice(u32, realm_arena, template.mapped_parameter_indices);
    chunk.lexical_slots = try dupeOptionalSlice(u32, realm_arena, template.lexical_slots);
    chunk.frame_capture_layout = .{
        .uncaptured_slots = try dupeOptionalSlice(u32, realm_arena, template.frame_capture_layout.uncaptured_slots),
    };

    if (template.names.items.len != 0) {
        try chunk.names.ensureTotalCapacity(realm_arena, template.names.items.len);
        for (template.names.items) |name| {
            chunk.names.appendAssumeCapacity(try dupeOptionalStr(realm_arena, name));
        }
    }

    if (template.debug_local_names.len != 0) {
        const dbg = try realm_arena.alloc([]const u8, template.debug_local_names.len);
        for (template.debug_local_names, 0..) |name, i| {
            dbg[i] = try dupeOptionalStr(realm_arena, name);
        }
        chunk.debug_local_names = dbg;
    }

    chunk.environment_declarations.is_script = template.environment_declarations.is_script;
    if (template.environment_declarations.lexical.len != 0) {
        const lexs = try realm_arena.alloc(bc.EnvironmentDeclarations.Lexical, template.environment_declarations.lexical.len);
        for (template.environment_declarations.lexical, 0..) |entry, i| {
            lexs[i] = .{
                .name = try dupeOptionalStr(realm_arena, entry.name),
                .immutable = entry.immutable,
            };
        }
        chunk.environment_declarations.lexical = lexs;
    }
    if (template.environment_declarations.functions.len != 0) {
        const fns = try realm_arena.alloc([]const u8, template.environment_declarations.functions.len);
        for (template.environment_declarations.functions, 0..) |name, i| {
            fns[i] = try dupeOptionalStr(realm_arena, name);
        }
        chunk.environment_declarations.functions = fns;
    }
    if (template.environment_declarations.variables.len != 0) {
        const vars = try realm_arena.alloc([]const u8, template.environment_declarations.variables.len);
        for (template.environment_declarations.variables, 0..) |name, i| {
            vars[i] = try dupeOptionalStr(realm_arena, name);
        }
        chunk.environment_declarations.variables = vars;
    }
    if (template.environment_declarations.annex_b.len != 0) {
        const abs = try realm_arena.alloc(bc.EnvironmentDeclarations.AnnexB, template.environment_declarations.annex_b.len);
        for (template.environment_declarations.annex_b, 0..) |entry, i| {
            abs[i] = .{
                .name = try dupeOptionalStr(realm_arena, entry.name),
                .create_binding = entry.create_binding,
            };
        }
        chunk.environment_declarations.annex_b = abs;
    }

    if (template.binding_reference_plans.items.len != 0) {
        try chunk.binding_reference_plans.ensureTotalCapacity(realm_arena, template.binding_reference_plans.items.len);
        chunk.binding_reference_plans.appendSliceAssumeCapacity(template.binding_reference_plans.items);
    }

    if (template.direct_eval_plans.items.len != 0) {
        try chunk.direct_eval_plans.ensureTotalCapacity(realm_arena, template.direct_eval_plans.items.len);
        for (template.direct_eval_plans.items) |plan| {
            const scopes = try realm_arena.alloc(bc.DirectEvalScope, plan.scopes.len);
            for (plan.scopes, 0..) |scope, si| {
                const bindings = try realm_arena.alloc(bc.DirectEvalBinding, scope.bindings.len);
                for (scope.bindings, 0..) |b, bi| {
                    bindings[bi] = .{
                        .name = try dupeOptionalStr(realm_arena, b.name),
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
            const boundaries = try dupeOptionalSlice(bc.DirectEvalFrameBoundary, realm_arena, plan.frame_boundaries);
            chunk.direct_eval_plans.appendAssumeCapacity(.{
                .scopes = scopes,
                .frame_boundaries = boundaries,
                .current_environment_depth = plan.current_environment_depth,
            });
        }
    }

    if (template.call_sites.items.len != 0) {
        try chunk.call_sites.ensureTotalCapacity(realm_arena, template.call_sites.items.len);
        for (template.call_sites.items) |entry| {
            chunk.call_sites.appendAssumeCapacity(.{
                .instruction = entry.instruction,
                .span = .{
                    .text = try dupeOptionalStr(realm_arena, entry.span.text),
                    .callee_len = entry.span.callee_len,
                    .kind = entry.span.kind,
                },
            });
        }
    }

    if (template.evaluation_sites.items.len != 0) {
        try chunk.evaluation_sites.ensureTotalCapacity(realm_arena, template.evaluation_sites.items.len);
        for (template.evaluation_sites.items) |entry| {
            chunk.evaluation_sites.appendAssumeCapacity(.{
                .instruction = entry.instruction,
                .span = .{
                    .text = try dupeOptionalStr(realm_arena, entry.span.text),
                },
            });
        }
    }

    if (template.code.items.len != 0) {
        try chunk.code.ensureTotalCapacity(realm_arena, template.code.items.len);
        chunk.code.appendSliceAssumeCapacity(template.code.items);
    }

    std.debug.assert(template.fns.items.len == 0);
    _ = scratch_allocator;
    if (template.consts.items.len != 0) {
        try chunk.consts.ensureTotalCapacity(realm_arena, template.consts.items.len);
        // Use a stack buffer (falling back to realm_arena only for very large
        // non-ASCII strings) so materializeIntoRealm allocates zero bytes from
        // `scratch_allocator`.
        var stack_buf: [2048]u8 = undefined;
        for (template.consts.items) |c| {
            if (c.isString()) {
                var fba = std.heap.FixedBufferAllocator.init(&stack_buf);
                const utf8 = c.asWtf8(fba.allocator()) catch try c.asWtf8(realm_arena);
                const mat_val = if (string_materializer) |mat|
                    try mat.materialize(mat.ctx, utf8)
                else
                    try value.Value.strAlloc(realm_arena, utf8);
                chunk.consts.appendAssumeCapacity(mat_val);
            } else {
                chunk.consts.appendAssumeCapacity(c);
            }
        }
    }

    // Per-realm mutable IC and binary-profile tables are freshly zeroed while
    // reusing the precomputed `ic_slots` PC-to-IC mapping (zero instruction scan).
    if (template.ics.len != 0) {
        chunk.ic_slots = try realm_arena.dupe(u32, template.ic_slots);
        chunk.ics = try realm_arena.alloc(bc.InlineCache, template.ics.len);
        @memset(chunk.ics, .{});
    } else {
        chunk.ic_slots = &.{};
        chunk.ics = &.{};
    }

    if (template.code.items.len != 0) {
        const BinaryProfile = std.meta.Elem(@TypeOf(template.optimizer_binary_profiles));
        chunk.optimizer_binary_profiles = try realm_arena.alloc(BinaryProfile, template.code.items.len);
        @memset(chunk.optimizer_binary_profiles, .{});
    } else {
        chunk.optimizer_binary_profiles = &.{};
    }

    return chunk;
}

fn checkSnapshotLimits(
    snapshot: *const DecodedSnapshot,
    limits: artifact_format.ResourceLimits,
) RealmSnapshotError!void {
    if (snapshot.atoms.len > limits.max_strings or
        snapshot.shapes.len > limits.max_strings or
        snapshot.builtins.len > limits.max_strings or
        snapshot.peak_strings > limits.max_strings or
        snapshot.peak_string_bytes > limits.max_string_bytes or
        snapshot.peak_constants > limits.max_constants or
        snapshot.peak_code_bytes > limits.max_code_bytes or
        snapshot.peak_handlers > limits.max_handlers or
        snapshot.peak_source_locs > limits.max_source_locs or
        snapshot.peak_builtin_artifact_bytes > limits.max_artifact_bytes)
        return error.ResourceLimitExceeded;
}

/// Materialize one fresh, completely isolated realm from a verified read-only
/// `DecodedSnapshot`. Every allocated `Shape`, `ShapeOwner`, atom string,
/// `bc.Chunk`, `InlineCache`, and `OptimizerBinaryProfile` lives exclusively
/// in `realm_arena` with ZERO `scratch_allocator` allocations and ZERO
/// ZJSB/SHA-256 re-verification.
pub fn materializeIntoRealm(
    scratch_allocator: std.mem.Allocator,
    realm_arena: std.mem.Allocator,
    snapshot: *const DecodedSnapshot,
    limits: artifact_format.ResourceLimits,
    string_materializer: ?bytecode_artifact.StringMaterializer,
) RealmSnapshotError!MaterializedRealm {

    try checkSnapshotLimits(snapshot, limits);
    for (snapshot.builtins) |b| {
        if (b.zjsb_bytes.len > limits.max_artifact_bytes)
            return error.ResourceLimitExceeded;
    }

    const root_shape = try Shape.createRoot(realm_arena);

    const shapes = try realm_arena.alloc(*Shape, snapshot.shapes.len + 1);
    shapes[0] = root_shape;
    for (snapshot.shapes, 0..) |tr, i| {
        const parent = shapes[tr.parent_shape_index];
        shapes[i + 1] = switch (tr.op) {
            .add => try parent.transition(tr.name),
            .delete => (try parent.deleteTransition(tr.name)) orelse return error.InvalidDeleteTransition,
        };
    }

    const atoms = try realm_arena.alloc([]const u8, snapshot.atoms.len);
    for (snapshot.atoms, 0..) |a, i| {
        atoms[i] = try realm_arena.dupe(u8, a);
    }

    const builtins = try realm_arena.alloc(MaterializedBuiltin, snapshot.builtins.len);
    for (snapshot.builtins, 0..) |*b, i| {
        const chunk = try cloneTemplateChunkIntoRealm(
            scratch_allocator,
            realm_arena,
            &b.template_chunk,
            string_materializer,
        );
        builtins[i] = .{
            .name = try realm_arena.dupe(u8, b.name),
            .chunk = chunk,
        };
    }

    return .{
        .root_shape = root_shape,
        .shapes = shapes,
        .atoms = atoms,
        .builtins = builtins,
    };
}

/// Configuration for the bounded process-shared `RealmSnapshotCache` (#479 / #480 / #499).
pub const CacheConfig = struct {
    max_entries: usize = 16,
    max_bytes: usize = 16 * 1024 * 1024,
};

/// Snapshot of cache hit/miss/eviction/footprint telemetry (#461 / #479 / #480).
pub const CacheStats = struct {
    hits: u64 = 0,
    misses: u64 = 0,
    evictions: u64 = 0,
    uncached_oversize: u64 = 0,
    current_entries: usize = 0,
    current_bytes: usize = 0,
    peak_bytes: usize = 0,
    materializations: u64 = 0,
};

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

const CacheEntry = struct {
    allocator: std.mem.Allocator,
    compat_digest: [32]u8,
    raw_sha256: [32]u8,
    payload_sha256: [32]u8,
    estimated_bytes: usize,
    snapshot: DecodedSnapshot,
    refcount: std.atomic.Value(usize),
    next_evicted: ?*CacheEntry = null,

    fn retain(self: *CacheEntry) void {
        const prev = self.refcount.fetchAdd(1, .acq_rel);
        std.debug.assert(prev > 0);
    }

    fn release(self: *CacheEntry) void {
        if (self.refcount.fetchSub(1, .acq_rel) == 1) {
            const alloc = self.allocator;
            self.snapshot.deinit();
            alloc.destroy(self);
        }
    }
};

/// Refcounted handle to an immutable `DecodedSnapshot`. Self-contained and safe
/// to hold, share, or materialize even after the originating `RealmSnapshotCache`
/// evicts the entry or calls `deinit()`.
pub const SnapshotHandle = struct {
    entry: *CacheEntry,

    pub fn snapshot(self: SnapshotHandle) *const DecodedSnapshot {
        return &self.entry.snapshot;
    }

    pub fn retain(self: SnapshotHandle) SnapshotHandle {
        self.entry.retain();
        return self;
    }

    pub fn release(self: SnapshotHandle) void {
        self.entry.release();
    }

    pub fn materialize(
        self: SnapshotHandle,
        realm_arena: std.mem.Allocator,
        limits: artifact_format.ResourceLimits,
        string_materializer: ?bytecode_artifact.StringMaterializer,
    ) RealmSnapshotError!MaterializedRealm {
        return materializeIntoRealm(
            self.entry.allocator,
            realm_arena,
            &self.entry.snapshot,
            limits,
            string_materializer,
        );
    }
};

/// Bounded, LRU-evicted, memory-byte-budgeted, thread-safe, refcounted cache
/// of verified `DecodedSnapshot`s (#479 / #480 / #499 / #1274).
///
/// Synchronization ruling (`docs/threads/bindings.md`):
/// - `entries`, `current_bytes`, `peak_bytes`, `hits`, `misses`, `evictions`,
///   and `uncached_oversize` are strictly protected by `mutex`.
/// - `decodeSnapshot(...)` and final entry destruction happen OUTSIDE `mutex`
///   so concurrent cold decodes never serialize and hostile inputs never hold
///   or pollute the cache.
/// - `CacheEntry.refcount` uses `.acq_rel` atomic fetchAdd/fetchSub so active
///   `SnapshotHandle`s safely outlive LRU eviction and `cache.deinit()`.
pub const RealmSnapshotCache = struct {
    allocator: std.mem.Allocator,
    config: CacheConfig,
    mutex: std.atomic.Mutex = .unlocked,
    /// Ordered MRU (index 0) to LRU (index `len - 1`).
    entries: std.ArrayListUnmanaged(*CacheEntry) = .empty,
    current_bytes: usize = 0,
    peak_bytes: usize = 0,
    hits: u64 = 0,
    misses: u64 = 0,
    evictions: u64 = 0,
    uncached_oversize: u64 = 0,
    materializations: std.atomic.Value(u64) = .init(0),

    pub fn init(allocator: std.mem.Allocator, config: CacheConfig) RealmSnapshotCache {
        return .{
            .allocator = allocator,
            .config = config,
        };
    }

    fn lock(self: *RealmSnapshotCache) void {
        while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
    }

    fn unlock(self: *RealmSnapshotCache) void {
        self.mutex.unlock();
    }

    fn promoteToMruLocked(self: *RealmSnapshotCache, idx: usize) void {
        if (idx == 0) return;
        const entry = self.entries.items[idx];
        var i = idx;
        while (i > 0) : (i -= 1) {
            self.entries.items[i] = self.entries.items[i - 1];
        }
        self.entries.items[0] = entry;
    }

    pub fn deinit(self: *RealmSnapshotCache) void {
        self.clear();
        self.lock();
        self.entries.deinit(self.allocator);
        self.unlock();
    }

    pub fn clear(self: *RealmSnapshotCache) void {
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

    pub fn stats(self: *RealmSnapshotCache) CacheStats {
        self.lock();
        defer self.unlock();
        return .{
            .hits = self.hits,
            .misses = self.misses,
            .evictions = self.evictions,
            .uncached_oversize = self.uncached_oversize,
            .current_entries = self.entries.items.len,
            .current_bytes = self.current_bytes,
            .peak_bytes = self.peak_bytes,
            .materializations = self.materializations.load(.monotonic),
        };
    }

    /// Look up an already-cached verified snapshot by its `(expected_compat,
    /// payload_sha256)` pair with ZERO SHA-256 hashing on hit.
    pub fn acquireByPayloadSha256(
        self: *RealmSnapshotCache,
        expected_compat: artifact_format.CompatibilityKey,
        payload_sha256: [32]u8,
    ) ?SnapshotHandle {
        if (expected_compat.target_abi != null or expected_compat.cpu_features != 0)
            return null;
        const compat_digest = computeCompatDigest(expected_compat);

        self.lock();
        defer self.unlock();
        for (self.entries.items, 0..) |entry, idx| {
            if (std.mem.eql(u8, &entry.compat_digest, &compat_digest) and
                std.mem.eql(u8, &entry.payload_sha256, &payload_sha256))
            {
                self.promoteToMruLocked(idx);
                entry.retain();
                self.hits += 1;
                return .{ .entry = entry };
            }
        }
        return null;
    }

    /// Acquire a verified `SnapshotHandle` for raw `.realm_template` bytes.
    ///
    /// Computes the cryptographic SHA-256 of `bytes` so a hostile caller
    /// cannot spoof a cached entry by reusing an earlier header hash. On miss,
    /// `decodeSnapshot` runs outside `mutex`; concurrent misses for the same
    /// key deduplicate cleanly; oversize entries bypass caching without
    /// evicting warm entries; LRU eviction respects both `max_entries` and
    /// `max_bytes`.
    pub fn getOrDecode(
        self: *RealmSnapshotCache,
        bytes: []const u8,
        expected_compat: artifact_format.CompatibilityKey,
        limits: artifact_format.ResourceLimits,
    ) RealmSnapshotError!SnapshotHandle {
        if (expected_compat.target_abi != null or expected_compat.cpu_features != 0)
            return error.NonPortableCompatibilityKey;
        if (bytes.len > limits.max_artifact_bytes)
            return error.ResourceLimitExceeded;

        const compat_digest = computeCompatDigest(expected_compat);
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
                    // Still honor tighter caller-supplied limits without re-decoding.
                    try checkSnapshotLimits(&entry.snapshot, limits);
                    self.promoteToMruLocked(idx);
                    entry.retain();
                    self.hits += 1;
                    return .{ .entry = entry };
                }
            }
        }

        // Slow path: decode & validate outside the cache lock.
        var decoded = try decodeSnapshot(self.allocator, bytes, expected_compat, limits);
        errdefer decoded.deinit();

        const new_entry = try self.allocator.create(CacheEntry);
        errdefer self.allocator.destroy(new_entry);
        const est_bytes = decoded.estimatedBytes();
        new_entry.* = .{
            .allocator = self.allocator,
            .compat_digest = compat_digest,
            .raw_sha256 = raw_sha256,
            .payload_sha256 = decoded.sha256,
            .estimated_bytes = est_bytes,
            .snapshot = decoded,
            .refcount = .init(1), // caller's handle
        };

        var evicted_head: ?*CacheEntry = null;
        var duplicate_to_drop: ?*CacheEntry = null;
        var result_entry: *CacheEntry = new_entry;

        {
            self.lock();
            defer self.unlock();
            self.misses += 1;

            // Deduplicate if another thread decoded and inserted the same key
            // while we were decoding outside the lock.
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
                result_entry = existing;
                duplicate_to_drop = new_entry;
            } else if (self.config.max_entries == 0 or est_bytes > self.config.max_bytes) {
                // Oversize / zero-capacity: return standalone handle without
                // evicting warm entries or exceeding the cache byte budget.
                self.uncached_oversize += 1;
            } else {
                // Ensure room in `entries` before mutating cache state so OOM
                // cannot leave `entries` half-evicted.
                if (self.entries.ensureTotalCapacity(self.allocator, @min(self.config.max_entries, self.entries.items.len + 1))) |_| {
                    while (self.entries.items.len > 0 and
                        (self.entries.items.len >= self.config.max_entries or
                            self.current_bytes > self.config.max_bytes - est_bytes))
                    {
                        const victim = self.entries.pop().?;
                        self.current_bytes -= victim.estimated_bytes;
                        self.evictions += 1;
                        victim.next_evicted = evicted_head;
                        evicted_head = victim;
                    }

                    // Shift right by 1 to insert at MRU index 0.
                    self.entries.appendAssumeCapacity(new_entry);
                    var i: usize = self.entries.items.len - 1;
                    while (i > 0) : (i -= 1) {
                        self.entries.items[i] = self.entries.items[i - 1];
                    }
                    self.entries.items[0] = new_entry;

                    // Cache holds 1 reference + caller holds 1 reference = 2.
                    new_entry.retain();
                    self.current_bytes += est_bytes;
                    if (self.current_bytes > self.peak_bytes) {
                        self.peak_bytes = self.current_bytes;
                    }
                } else |_| {
                    // OOM growing the index array: still return standalone handle.
                    self.uncached_oversize += 1;
                }
            }
        }

        // Release evicted and deduplicated entries outside the cache lock.
        if (duplicate_to_drop) |dup| dup.release();
        while (evicted_head) |victim| {
            evicted_head = victim.next_evicted;
            victim.next_evicted = null;
            victim.release();
        }

        return .{ .entry = result_entry };
    }

    /// Materialize a fresh isolated realm from a cached `SnapshotHandle` and
    /// record the materialization in cache telemetry.
    pub fn materializeHandle(
        self: *RealmSnapshotCache,
        handle: SnapshotHandle,
        realm_arena: std.mem.Allocator,
        limits: artifact_format.ResourceLimits,
        string_materializer: ?bytecode_artifact.StringMaterializer,
    ) RealmSnapshotError!MaterializedRealm {
        const realm = try handle.materialize(realm_arena, limits, string_materializer);
        _ = self.materializations.fetchAdd(1, .monotonic);
        return realm;
    }
};

test "realm_snapshot: deterministic ZJSB .realm_template encode, decode, and multi-realm mutable-state isolation (#499 / #1219)" {
    const alloc = std.testing.allocator;
    var build_arena = std.heap.ArenaAllocator.init(alloc);
    defer build_arena.deinit();
    const ba = build_arena.allocator();

    // Build two portable builtin chunks
    var chunk_add = bc.Chunk.init(ba);
    chunk_add.param_count = 2;
    chunk_add.local_count = 2;
    const n_val = try chunk_add.addName("value");
    _ = try chunk_add.emit(.load_local, 0);
    _ = try chunk_add.emit(.get_prop, n_val);
    _ = try chunk_add.emit(.load_local, 1);
    _ = try chunk_add.emit(.add, 0);
    _ = try chunk_add.emit(.ret, 0);
    try chunk_add.finalize();

    var chunk_const = bc.Chunk.init(ba);
    chunk_const.local_count = 0;
    const k_str = try chunk_const.addConst(try value.Value.strAlloc(ba, "ok"));
    _ = try chunk_const.emit(.load_const, k_str);
    _ = try chunk_const.emit(.ret, 0);
    try chunk_const.finalize();

    const view = SnapshotView{
        .atoms = &.{ "prototype", "constructor", "length", "value" },
        .shapes = &.{
            .{ .parent_shape_index = 0, .name = "x", .op = .add }, // shape 1: {x}
            .{ .parent_shape_index = 1, .name = "y", .op = .add }, // shape 2: {x, y}
            .{ .parent_shape_index = 2, .name = "x", .op = .delete }, // shape 3: {y} (x deleted)
            .{ .parent_shape_index = 0, .name = "value", .op = .add }, // shape 4: {value}
        },
        .builtins = &.{
            .{ .name = "addValue", .chunk = &chunk_add },
            .{ .name = "constOk", .chunk = &chunk_const },
        },
    };

    const compat = defaultCompatibilityKey(0x12);
    const bytes1 = try encodeSnapshot(alloc, view, compat, .{});
    defer alloc.free(bytes1);
    const bytes2 = try encodeSnapshot(alloc, view, compat, .{});
    defer alloc.free(bytes2);
    try std.testing.expectEqualSlices(u8, bytes1, bytes2);

    var snap = try decodeSnapshot(alloc, bytes1, compat, .{});
    defer snap.deinit();

    // Materialize two completely isolated realms from one shared immutable snapshot.
    var realm_a_arena = std.heap.ArenaAllocator.init(alloc);
    defer realm_a_arena.deinit();
    var realm_b_arena = std.heap.ArenaAllocator.init(alloc);
    defer realm_b_arena.deinit();

    const realm_a = try materializeIntoRealm(alloc, realm_a_arena.allocator(), &snap, .{}, null);
    const realm_b = try materializeIntoRealm(alloc, realm_b_arena.allocator(), &snap, .{}, null);

    // Shape fidelity & realm isolation
    try std.testing.expectEqual(@as(usize, 5), realm_a.shapes.len);
    try std.testing.expect(@intFromPtr(realm_a.root_shape) != @intFromPtr(realm_b.root_shape));
    try std.testing.expectEqual(@as(?u32, 0), realm_a.shapes[2].lookup("x"));
    try std.testing.expectEqual(@as(?u32, 1), realm_a.shapes[2].lookup("y"));
    try std.testing.expectEqual(@as(?u32, null), realm_a.shapes[3].lookup("x"));
    try std.testing.expectEqual(@as(?u32, 1), realm_a.shapes[3].lookup("y"));

    // Mutating realm A's shape tree or builtin IC never affects realm B.
    _ = try realm_a.root_shape.transition("only_in_realm_a");
    try std.testing.expectEqual(@as(usize, 3), realm_a.root_shape.transitionCount());
    try std.testing.expectEqual(@as(usize, 2), realm_b.root_shape.transitionCount());

    try std.testing.expectEqual(@as(usize, 2), realm_a.builtins.len);
    try std.testing.expectEqualStrings("addValue", realm_a.builtins[0].name);
    try std.testing.expectEqualStrings("ok", realm_a.builtins[1].chunk.consts.items[0].asStr());
    realm_a.builtins[0].chunk.ics[0].slot = 99;
    try std.testing.expectEqual(@as(u32, 0), realm_b.builtins[0].chunk.ics[0].slot);
}

test "realm_snapshot: hostile decoder rejects corruption, shape cycles, duplicate builtins, and feature mismatch (#499 / #1219)" {
    const alloc = std.testing.allocator;
    const compat = defaultCompatibilityKey(0);

    // 1. Refuse cyclic / forward-referencing shape DAG at encode time.
    try std.testing.expectError(error.InvalidShapeParent, encodeSnapshot(alloc, .{
        .shapes = &.{
            .{ .parent_shape_index = 1, .name = "cycle", .op = .add },
        },
    }, compat, .{}));

    // 2. Refuse duplicate builtin names.
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var c = bc.Chunk.init(arena.allocator());
    _ = try c.emit(.ret_undef, 0);
    try std.testing.expectError(error.DuplicateBuiltinName, encodeSnapshot(alloc, .{
        .builtins = &.{
            .{ .name = "dup", .chunk = &c },
            .{ .name = "dup", .chunk = &c },
        },
    }, compat, .{}));

    // 3. Valid snapshot -> verify corruption, feature mismatch, wrong ArtifactKind, and resource limit rejection.
    const bytes = try encodeSnapshot(alloc, .{
        .atoms = &.{"foo"},
        .shapes = &.{.{ .parent_shape_index = 0, .name = "foo", .op = .add }},
        .builtins = &.{.{ .name = "noop", .chunk = &c }},
    }, compat, .{});
    defer alloc.free(bytes);

    const flipped = try alloc.dupe(u8, bytes);
    defer alloc.free(flipped);
    flipped[flipped.len - 1] ^= 0x80;
    try std.testing.expectError(error.IntegrityCheckFailed, decodeSnapshot(alloc, flipped, compat, .{}));
    try std.testing.expectError(error.FeatureFlagsMismatch, decodeSnapshot(alloc, bytes, defaultCompatibilityKey(1), .{}));
    try std.testing.expectError(error.ResourceLimitExceeded, decodeSnapshot(alloc, bytes, compat, .{ .max_artifact_bytes = 64 }));

    // Feeding a .js_bytecode artifact to decodeSnapshot must fail closed on schema/kind mismatch.
    const bc_bytes = try bytecode_artifact.encodeChunk(alloc, &c, bytecode_artifact.defaultCompatibilityKey(compat.feature_flags), .{});
    defer alloc.free(bc_bytes);
    try std.testing.expectError(error.DependencyRevisionMismatch, decodeSnapshot(alloc, bc_bytes, compat, .{}));

    const wrong_kind = try artifact_format.encode(alloc, .{
        .kind = .js_bytecode,
        .compat = compat,
        .code = &.{},
    }, .{});
    defer alloc.free(wrong_kind);
    try std.testing.expectError(error.InvalidArtifactKind, decodeSnapshot(alloc, wrong_kind, compat, .{}));
}

test "realm_snapshot: pre-decoded template materialization uses zero scratch allocations and outlives snapshot.deinit (#479 / #499 / #1274)" {
    const alloc = std.testing.allocator;
    var build_arena = std.heap.ArenaAllocator.init(alloc);
    defer build_arena.deinit();
    const ba = build_arena.allocator();

    // Build a rich portable chunk exercising names, debug_local_names,
    // environment_declarations, direct_eval_plans, call_sites, evaluation_sites,
    // string + primitive constants, and inline caches.
    var chunk = bc.Chunk.init(ba);
    chunk.param_count = 1;
    chunk.local_count = 2;
    chunk.parameter_slots = &.{0};
    chunk.lexical_slots = &.{1};
    chunk.debug_local_names = &.{ "arg0", "tmp" };
    chunk.environment_declarations = .{
        .is_script = true,
        .lexical = &.{.{ .name = "lexConst", .immutable = true }},
        .functions = &.{"helperFn"},
        .variables = &.{"v0"},
        .annex_b = &.{.{ .name = "ab0", .create_binding = true }},
    };
    const n_prop = try chunk.addName("propName");
    const k_str = try chunk.addConst(try value.Value.strAlloc(ba, "hello-template"));
    const k_num = try chunk.addConst(value.Value.num(42.5));
    const pc_load = try chunk.emit(.load_local, 0);
    const pc_get = try chunk.emit(.get_prop, n_prop);
    _ = try chunk.emit(.load_const, k_str);
    _ = try chunk.emit(.load_const, k_num);
    _ = try chunk.emit(.add, 0);
    _ = try chunk.emit(.ret, 0);
    try chunk.recordCallSite(pc_load, .{ .text = "fn(x)", .callee_len = 2, .kind = .call });
    try chunk.recordEvaluationSite(pc_get, .{ .text = "arg0.propName" });
    try chunk.direct_eval_plans.append(ba, .{
        .scopes = &.{.{
            .bindings = &.{.{
                .name = "arg0",
                .slot = 0,
                .lexical = false,
                .immutable = false,
                .tdz_checked = false,
                .mapped_parameter = true,
            }},
            .kind = .variable,
            .declaration_target = true,
            .is_catch_param = false,
            .frame_depth = 0,
            .environment_depth = 0,
        }},
        .frame_boundaries = &.{.{ .child_frame_depth = 1, .environment_depth = 1 }},
        .current_environment_depth = 0,
    });
    try chunk.finalize();

    const compat = defaultCompatibilityKey(0x2A);
    const bytes = try encodeSnapshot(alloc, .{
        .atoms = &.{ "alpha", "beta" },
        .shapes = &.{
            .{ .parent_shape_index = 0, .name = "propName", .op = .add },
        },
        .builtins = &.{
            .{ .name = "richBuiltin", .chunk = &chunk },
        },
    }, compat, .{});
    defer alloc.free(bytes);

    var snap = try decodeSnapshot(alloc, bytes, compat, .{});
    try std.testing.expect(snap.estimatedBytes() > 0);

    // Custom StringMaterializer verifying per-realm string interning hook.
    const MatCtx = struct {
        arena: std.mem.Allocator,
        count: usize = 0,
        fn mat(raw_ctx: ?*anyopaque, utf8: []const u8) std.mem.Allocator.Error!value.Value {
            const self: *@This() = @ptrCast(@alignCast(raw_ctx.?));
            self.count += 1;
            return try value.Value.strAlloc(self.arena, utf8);
        }
    };

    var realm_arena = std.heap.ArenaAllocator.init(alloc);
    defer realm_arena.deinit();
    var mat_ctx = MatCtx{ .arena = realm_arena.allocator() };

    // Pass `std.testing.failing_allocator` as `scratch_allocator`: succeeds ONLY
    // if `materializeIntoRealm` performs ZERO scratch allocations!
    const realm = try materializeIntoRealm(
        std.testing.failing_allocator,
        realm_arena.allocator(),
        &snap,
        .{},
        .{ .ctx = &mat_ctx, .materialize = MatCtx.mat },
    );

    // Destroy the snapshot immediately BEFORE inspecting the materialized realm
    // to prove 100% lifetime independence.
    snap.deinit();

    try std.testing.expectEqual(@as(usize, 1), mat_ctx.count);
    try std.testing.expectEqual(@as(usize, 2), realm.atoms.len);
    try std.testing.expectEqualStrings("alpha", realm.atoms[0]);
    try std.testing.expectEqual(@as(?u32, 0), realm.shapes[1].lookup("propName"));
    try std.testing.expectEqual(@as(usize, 1), realm.builtins.len);

    const mc = &realm.builtins[0].chunk;
    try std.testing.expectEqual(@as(usize, 6), mc.code.items.len);
    try std.testing.expectEqualStrings("hello-template", mc.consts.items[0].asStr());
    try std.testing.expectEqual(@as(f64, 42.5), mc.consts.items[1].asNum());
    try std.testing.expectEqualStrings("arg0", mc.debug_local_names[0]);
    try std.testing.expectEqualStrings("lexConst", mc.environment_declarations.lexical[0].name);
    try std.testing.expectEqualStrings("helperFn", mc.environment_declarations.functions[0]);
    try std.testing.expectEqualStrings("v0", mc.environment_declarations.variables[0]);
    try std.testing.expectEqualStrings("ab0", mc.environment_declarations.annex_b[0].name);
    try std.testing.expectEqualStrings("fn(x)", mc.callSiteAt(@intCast(pc_load)).?.text);
    try std.testing.expectEqualStrings("arg0.propName", mc.evaluationSiteAt(@intCast(pc_get)).?.text);
    try std.testing.expectEqual(@as(usize, 1), mc.direct_eval_plans.items.len);
    try std.testing.expectEqualStrings("arg0", mc.direct_eval_plans.items[0].scopes[0].bindings[0].name);
    try std.testing.expectEqual(@as(usize, 1), mc.ics.len);
    try std.testing.expectEqual(@as(usize, 6), mc.optimizer_binary_profiles.len);
}

test "realm_snapshot: bounded RealmSnapshotCache LRU, byte-budget, oversize bypass, and detached handle survival (#479 / #480 / #1274)" {
    const alloc = std.testing.allocator;
    var build_arena = std.heap.ArenaAllocator.init(alloc);
    defer build_arena.deinit();
    const ba = build_arena.allocator();

    var c = bc.Chunk.init(ba);
    _ = try c.emit(.load_const, try c.addConst(value.Value.num(7)));
    _ = try c.emit(.ret, 0);
    try c.finalize();

    const compat = defaultCompatibilityKey(0x01);
    const bytes_a = try encodeSnapshot(alloc, .{
        .atoms = &.{"snap_a"},
        .builtins = &.{.{ .name = "fnA", .chunk = &c }},
    }, compat, .{});
    defer alloc.free(bytes_a);
    const bytes_b = try encodeSnapshot(alloc, .{
        .atoms = &.{"snap_b"},
        .builtins = &.{.{ .name = "fnB", .chunk = &c }},
    }, compat, .{});
    defer alloc.free(bytes_b);
    const bytes_c = try encodeSnapshot(alloc, .{
        .atoms = &.{"snap_c"},
        .builtins = &.{.{ .name = "fnC", .chunk = &c }},
    }, compat, .{});
    defer alloc.free(bytes_c);

    // 1. Entry-cap LRU eviction: max_entries = 2.
    var cache = RealmSnapshotCache.init(alloc, .{ .max_entries = 2, .max_bytes = 4 * 1024 * 1024 });
    var detached_handle: ?SnapshotHandle = null;
    defer if (detached_handle) |h| h.release();

    const h_a1 = try cache.getOrDecode(bytes_a, compat, .{});
    const sha_a = h_a1.snapshot().sha256;
    h_a1.release();

    const h_b1 = try cache.getOrDecode(bytes_b, compat, .{});
    const sha_b = h_b1.snapshot().sha256;
    h_b1.release();

    // Promote A via acquireByPayloadSha256 (zero-hash lookup) so B becomes LRU.
    const h_a_hit = cache.acquireByPayloadSha256(compat, sha_a) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(?SnapshotHandle, null), cache.acquireByPayloadSha256(defaultCompatibilityKey(0x99), sha_a));
    // Keep one live handle to A across cache.deinit() later.
    detached_handle = h_a_hit;

    // Hostile/corrupt bytes must fail closed without polluting or evicting cache.
    const bad = try alloc.dupe(u8, bytes_c);
    defer alloc.free(bad);
    bad[bad.len - 1] ^= 0xFF;
    try std.testing.expectError(error.IntegrityCheckFailed, cache.getOrDecode(bad, compat, .{}));

    // Insert C: must evict B (LRU), keeping A (MRU) and C.
    const h_c1 = try cache.getOrDecode(bytes_c, compat, .{});
    h_c1.release();

    try std.testing.expectEqual(@as(?SnapshotHandle, null), cache.acquireByPayloadSha256(compat, sha_b));
    const h_a_still = cache.acquireByPayloadSha256(compat, sha_a) orelse return error.TestUnexpectedResult;
    h_a_still.release();

    const st = cache.stats();
    try std.testing.expectEqual(@as(usize, 2), st.current_entries);
    try std.testing.expectEqual(@as(u64, 3), st.misses);
    try std.testing.expectEqual(@as(u64, 2), st.hits);
    try std.testing.expectEqual(@as(u64, 1), st.evictions);
    try std.testing.expect(st.current_bytes > 0 and st.peak_bytes >= st.current_bytes);

    // Destroy cache while `detached_handle` is still alive; materializing from
    // `detached_handle` afterward must remain completely valid and leak-free.
    cache.deinit();
    var post_deinit_arena = std.heap.ArenaAllocator.init(alloc);
    defer post_deinit_arena.deinit();
    const post_realm = try detached_handle.?.materialize(post_deinit_arena.allocator(), .{}, null);
    try std.testing.expectEqualStrings("snap_a", post_realm.atoms[0]);

    // 2. Oversize bypass: tiny max_bytes must return a valid standalone handle
    // without blowing the byte budget or evicting anything.
    var tiny_cache = RealmSnapshotCache.init(alloc, .{ .max_entries = 4, .max_bytes = 64 });
    defer tiny_cache.deinit();
    const h_over = try tiny_cache.getOrDecode(bytes_a, compat, .{});
    defer h_over.release();
    try std.testing.expectEqualStrings("snap_a", h_over.snapshot().atoms[0]);
    const tiny_st = tiny_cache.stats();
    try std.testing.expectEqual(@as(usize, 0), tiny_st.current_entries);
    try std.testing.expectEqual(@as(usize, 0), tiny_st.current_bytes);
    try std.testing.expectEqual(@as(u64, 1), tiny_st.uncached_oversize);
}

test "realm_snapshot: concurrent multi-threaded RealmSnapshotCache hits, evictions, and isolated materializations (#479 / #480 / #1274)" {
    const alloc = std.testing.allocator;
    var build_arena = std.heap.ArenaAllocator.init(alloc);
    defer build_arena.deinit();
    const ba = build_arena.allocator();

    var blobs: [4][]u8 = undefined;
    var built: usize = 0;
    defer for (blobs[0..built]) |b| alloc.free(b);

    const compat = defaultCompatibilityKey(0x07);
    const labels = [_][]const u8{ "w0", "w1", "w2", "w3" };
    for (labels, 0..) |lbl, i| {
        var c = bc.Chunk.init(ba);
        const n = try c.addName(lbl);
        _ = try c.emit(.load_const, try c.addConst(try value.Value.strAlloc(ba, lbl)));
        _ = try c.emit(.get_prop, n);
        _ = try c.emit(.ret, 0);
        try c.finalize();
        blobs[i] = try encodeSnapshot(alloc, .{
            .atoms = &.{lbl},
            .shapes = &.{.{ .parent_shape_index = 0, .name = lbl, .op = .add }},
            .builtins = &.{.{ .name = lbl, .chunk = &c }},
        }, compat, .{});
        built += 1;
    }

    // Tight entry cap (2 for 4 distinct snapshots) forces continuous concurrent
    // hits, misses, deduplication races, and LRU evictions under TSan.
    var cache = RealmSnapshotCache.init(alloc, .{ .max_entries = 2, .max_bytes = 4 * 1024 * 1024 });
    defer cache.deinit();

    const WorkerCtx = struct {
        cache: *RealmSnapshotCache,
        blobs: *const [4][]u8,
        compat: artifact_format.CompatibilityKey,
        tid: usize,
        failed: std.atomic.Value(bool) = .init(false),

        fn run(ctx: *@This()) void {
            const t_alloc = std.heap.page_allocator;
            for (0..24) |iter| {
                const idx = (ctx.tid + iter) % ctx.blobs.len;
                const handle = ctx.cache.getOrDecode(ctx.blobs[idx], ctx.compat, .{}) catch {
                    ctx.failed.store(true, .release);
                    return;
                };
                defer handle.release();

                // Exercise concurrent acquireByPayloadSha256 lookup too.
                if (ctx.cache.acquireByPayloadSha256(ctx.compat, handle.snapshot().sha256)) |h2| {
                    h2.release();
                }

                var realm_arena = std.heap.ArenaAllocator.init(t_alloc);
                defer realm_arena.deinit();
                const realm = ctx.cache.materializeHandle(handle, realm_arena.allocator(), .{}, null) catch {
                    ctx.failed.store(true, .release);
                    return;
                };
                // Mutate per-realm IC and shape to prove zero cross-thread mutable sharing.
                realm.builtins[0].chunk.ics[0].slot = @intCast(ctx.tid * 100 + iter);
                _ = realm.root_shape.transition("thread_local_prop") catch {
                    ctx.failed.store(true, .release);
                    return;
                };
                if (!std.mem.eql(u8, realm.atoms[0], labels[idx])) {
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
            .blobs = &blobs,
            .compat = compat,
            .tid = t,
        };
        threads[t] = try std.Thread.spawn(.{}, WorkerCtx.run, .{&ctxs[t]});
    }
    for (&threads) |t| t.join();
    for (&ctxs) |*c_item| try std.testing.expect(!c_item.failed.load(.acquire));

    const st = cache.stats();
    try std.testing.expectEqual(@as(u64, 4 * 24), st.materializations);
    try std.testing.expect(st.current_entries <= 2);
    try std.testing.expect(st.hits + st.misses >= 4 * 24);
}
