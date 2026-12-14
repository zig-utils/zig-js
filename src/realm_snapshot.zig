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
};

/// Immutable, shareable, already-verified realm snapshot owned by `allocator`.
/// Safe to share read-only across repeated `materializeIntoRealm(...)` calls.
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

    pub fn deinit(self: *DecodedSnapshot) void {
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
        if (!std.unicode.utf8ValidateSlice(s)) return error.InvalidUtf8;
        if (self.index.get(s)) |existing| return existing;
        const idx = std.math.cast(u32, self.list.items.len) orelse return error.ResourceLimitExceeded;
        try self.list.append(self.allocator, s);
        try self.index.put(self.allocator, s, idx);
        return idx;
    }
};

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
    try writeU32(&payload, allocator, std.math.cast(u32, view.shapes.len) orelse return error.ResourceLimitExceeded);
    for (view.shapes, 0..) |tr, i| {
        if (tr.parent_shape_index > i) return error.InvalidShapeParent;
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

    var seen_builtins = std.StringHashMapUnmanaged(void).empty;
    defer seen_builtins.deinit(allocator);
    const bc_compat = bytecode_artifact.defaultCompatibilityKey(expected_compat.feature_flags);

    for (0..builtin_count) |i| {
        const name_idx = try r.readU32();
        if (name_idx >= owned_strings.len) return error.InvalidAtomIndex;
        const name = owned_strings[name_idx];
        const gop = try seen_builtins.getOrPut(allocator, name);
        if (gop.found_existing) return error.DuplicateBuiltinName;

        const blob_len = try r.readU32();
        const blob_slice = try r.readBytes(blob_len);

        // Validate every embedded bytecode chunk up front in a scratch arena so
        // corrupt/hostile builtins fail closed at decodeSnapshot() time.
        var verify_arena = std.heap.ArenaAllocator.init(allocator);
        defer verify_arena.deinit();
        _ = try bytecode_artifact.decodeChunk(
            allocator,
            verify_arena.allocator(),
            blob_slice,
            bc_compat,
            limits,
            null,
        );

        owned_builtin_blobs[i] = try allocator.dupe(u8, blob_slice);
        blobs_init += 1;
        builtins[i] = .{
            .name = name,
            .zjsb_bytes = owned_builtin_blobs[i],
        };
    }

    if (r.pos != r.data.len) return error.TrailingBytes;

    return .{
        .allocator = allocator,
        .compat = decoded.compat,
        .sha256 = decoded.sha256,
        .atoms = atoms,
        .shapes = shapes,
        .builtins = builtins,
        .owned_strings = owned_strings,
        .owned_builtin_blobs = owned_builtin_blobs,
    };
}

/// Materialize one fresh, completely isolated realm from a verified read-only
/// `DecodedSnapshot`. Every allocated `Shape`, `ShapeOwner`, atom string,
/// `bc.Chunk`, `InlineCache`, and `OptimizerBinaryProfile` lives exclusively
/// in `realm_arena`.
pub fn materializeIntoRealm(
    scratch_allocator: std.mem.Allocator,
    realm_arena: std.mem.Allocator,
    snapshot: *const DecodedSnapshot,
    limits: artifact_format.ResourceLimits,
    string_materializer: ?bytecode_artifact.StringMaterializer,
) RealmSnapshotError!MaterializedRealm {
    const root_shape = try Shape.createRoot(realm_arena);

    const shapes = try realm_arena.alloc(*Shape, snapshot.shapes.len + 1);
    shapes[0] = root_shape;
    for (snapshot.shapes, 0..) |tr, i| {
        const parent = shapes[tr.parent_shape_index];
        const owned_name = try realm_arena.dupe(u8, tr.name);
        shapes[i + 1] = switch (tr.op) {
            .add => try parent.transition(owned_name),
            .delete => (try parent.deleteTransition(owned_name)) orelse return error.InvalidDeleteTransition,
        };
    }

    const atoms = try realm_arena.alloc([]const u8, snapshot.atoms.len);
    for (snapshot.atoms, 0..) |a, i| {
        atoms[i] = try realm_arena.dupe(u8, a);
    }

    const bc_compat = bytecode_artifact.defaultCompatibilityKey(snapshot.compat.feature_flags);
    const builtins = try realm_arena.alloc(MaterializedBuiltin, snapshot.builtins.len);
    for (snapshot.builtins, 0..) |b, i| {
        const chunk = try bytecode_artifact.decodeChunk(
            scratch_allocator,
            realm_arena,
            b.zjsb_bytes,
            bc_compat,
            limits,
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
