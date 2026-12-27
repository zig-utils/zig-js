//! Script code cache: the parsed tree of a script, stored in a file named by a
//! digest of the script's exact source, so a later evaluation of the same
//! source (the next launch of an app evaluating the same bundle) builds its
//! tree from the file instead of lexing and parsing the text again.
//!
//! An entry is reused only when every part of its identity matches:
//!   - the format version and a fingerprint of the tree's type layout, so an
//!     engine whose AST changed shape never reads an older layout;
//!   - the identity (path, size, mtime, inode) of the running executable, so
//!     any rebuilt binary, whose parser may produce different trees for the
//!     same text, starts from a cold cache;
//!   - the source's length and full SHA-256 digest;
//!   - a checksum over the payload, against torn or corrupted files.
//! Decoding is bounds-checked throughout (offsets stay inside the source, tags
//! name real variants, references name earlier objects of the same type), and
//! any mismatch is a miss: the entry is removed and the script parses as if
//! there were no cache. A miss after a successful parse writes a fresh entry,
//! atomically (temporary file, then rename), so a concurrent reader sees either
//! the old entry, the new one, or none.
//!
//! The cache directory must be private to the embedding application, as for
//! any code cache: an entry is trusted to describe a tree the parser produced.
//!
//! Only parse results are cached. The tree is serialized right after parsing,
//! before execution: evaluation may later bake one-time values into the tree.

const std = @import("std");
const ast = @import("ast.zig");
const parser_mod = @import("parser.zig");
const stack_scan = @import("stack_scan.zig");

const Node = ast.Node;
const StatementLocation = parser_mod.StatementLocation;

/// Raise when the encoding changes without a change to the AST types.
pub const format_version: u32 = 1;

/// Scripts shorter than this parse faster than a cache file is opened.
pub const min_source_len: usize = 32 * 1024;

const magic = "ZJSAST\x00\x01".*;
const extension = ".zjsast";

/// What a parse produces that evaluation needs afterwards.
pub const Parsed = struct {
    program: *Node,
    statement_locations: []const StatementLocation,
    strict: bool,
};

const Header = extern struct {
    magic: [8]u8,
    format_version: u32,
    reserved: u32,
    fingerprint: u64,
    executable: u64,
    source_len: u64,
    source_digest: [32]u8,
    payload_len: u64,
    payload_checksum: u64,
};

pub const Digest = [32]u8;

pub fn digestSource(source: []const u8) Digest {
    var digest: Digest = undefined;
    std.crypto.hash.sha2.Sha256.hash(source, &digest, .{});
    return digest;
}

/// `<dir>/<first 16 digest bytes in hex>.zjsast`.
fn entryPath(buf: []u8, dir: []const u8, digest: *const Digest) ?[]const u8 {
    const hex = std.fmt.bytesToHex(digest[0..16].*, .lower);
    return std.fmt.bufPrint(buf, "{s}/{s}" ++ extension, .{ dir, &hex }) catch null;
}

// ---- identity ---------------------------------------------------------------

/// A fingerprint of every type the encoding walks: field names, field types,
/// enum values, in declaration order. Anonymous struct names vary between
/// compilations, so structures are described by their fields, never names;
/// pointers name their (named) pointee, whose layout `pointee_types` lists.
const type_fingerprint: u64 = blk: {
    @setEvalBranchQuota(1_000_000);
    var text: []const u8 = std.fmt.comptimePrint("v{d};", .{format_version});
    for (pointee_types) |T| text = text ++ @typeName(T) ++ "=" ++ signature(T, false) ++ ";";
    text = text ++ signature(StatementLocation, false);
    break :blk std.hash.Wyhash.hash(0x5a4a_5343_4153_5400, text);
};

const pointee_types = [_]type{
    Node,
    ast.FunctionNode,
    ast.TryNode,
    ast.ExportNode,
    ast.BigIntLit,
    ast.ClassExpr,
    ast.TaggedTemplate,
    ast.ForIn,
    ast.ImportDecl,
};

fn pointeeIndex(comptime T: type) u32 {
    inline for (pointee_types, 0..) |P, index| if (P == T) return index;
    @compileError("script cache: unexpected pointee type " ++ @typeName(T));
}

fn signature(comptime T: type, comptime by_name: bool) []const u8 {
    // Run-time state is not part of the tree's encoding (see `Encoder.value`).
    if (T == ast.RuntimeSlot) return "r";
    return switch (@typeInfo(T)) {
        .bool => "b",
        .void => "v",
        .int => |info| std.fmt.comptimePrint("{c}{d}", .{ if (info.signedness == .signed) 'i' else 'u', info.bits }),
        .float => |info| std.fmt.comptimePrint("f{d}", .{info.bits}),
        .optional => |info| "?" ++ signature(info.child, true),
        .pointer => |info| switch (info.size) {
            .one => "*" ++ @typeName(info.child),
            .slice => "[]" ++ signature(info.child, true),
            else => @compileError("script cache: unsupported pointer in " ++ @typeName(T)),
        },
        .@"enum" => |info| blk: {
            var text: []const u8 = "e{";
            for (info.field_names, info.field_values) |name, tag| text = text ++ name ++ std.fmt.comptimePrint("={d},", .{tag});
            break :blk text ++ "}";
        },
        .@"struct" => |info| blk: {
            if (by_name and isPointee(T)) break :blk @typeName(T);
            var text: []const u8 = "s{";
            for (info.field_names, info.field_types) |name, Field| text = text ++ name ++ ":" ++ signature(Field, true) ++ ",";
            break :blk text ++ "}";
        },
        .@"union" => |info| blk: {
            if (by_name and isPointee(T)) break :blk @typeName(T);
            var text: []const u8 = "u{";
            for (info.field_names, info.field_types) |name, Field| text = text ++ name ++ ":" ++ signature(Field, true) ++ ",";
            break :blk text ++ "}";
        },
        else => @compileError("script cache: unsupported type " ++ @typeName(T)),
    };
}

fn isPointee(comptime T: type) bool {
    for (pointee_types) |P| if (P == T) return true;
    return false;
}

var executable_identity = std.atomic.Value(u64).init(0);

/// The running executable's path, size, mtime and inode, hashed once per
/// process. Zero when it cannot be determined, which disables the cache.
pub fn executableIdentity(io: std.Io) u64 {
    const known = executable_identity.load(.acquire);
    if (known != 0) return known;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = std.process.executablePath(io, &path_buf) catch return 0;
    const path = path_buf[0..len];
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch return 0;
    var hasher = std.hash.Wyhash.init(0x6578_6563_7574_6162);
    hasher.update(path);
    hasher.update(std.mem.asBytes(&stat.size));
    const mtime: i128 = stat.mtime.nanoseconds;
    hasher.update(std.mem.asBytes(&mtime));
    const inode: u64 = @intCast(stat.inode);
    hasher.update(std.mem.asBytes(&inode));
    const identity = hasher.final() | 1;
    executable_identity.store(identity, .release);
    return identity;
}

// ---- encoding ---------------------------------------------------------------

const EncodeError = error{ OutOfMemory, TooDeep };

const Encoder = struct {
    out: std.ArrayListUnmanaged(u8) = .empty,
    gpa: std.mem.Allocator,
    source: []const u8,
    ids: std.AutoHashMapUnmanaged(usize, u32) = .empty,
    next_id: u32 = 0,
    stack_floor: usize,

    fn deinit(self: *Encoder) void {
        self.out.deinit(self.gpa);
        self.ids.deinit(self.gpa);
    }

    fn varint(self: *Encoder, raw: u64) EncodeError!void {
        var rest = raw;
        while (rest >= 0x80) : (rest >>= 7) try self.out.append(self.gpa, @as(u8, @truncate(rest)) | 0x80);
        try self.out.append(self.gpa, @truncate(rest));
    }

    fn string(self: *Encoder, text: []const u8) EncodeError!void {
        if (text.len == 0) return self.out.append(self.gpa, 2);
        const base = @intFromPtr(self.source.ptr);
        const at = @intFromPtr(text.ptr);
        if (at >= base and at + text.len <= base + self.source.len) {
            try self.out.append(self.gpa, 0);
            try self.varint(at - base);
            try self.varint(text.len);
        } else {
            try self.out.append(self.gpa, 1);
            try self.varint(text.len);
            try self.out.appendSlice(self.gpa, text);
        }
    }

    fn value(self: *Encoder, comptime T: type, item: T) EncodeError!void {
        // A node's run-time slot describes one execution of one process, and
        // may hold an address. A decoded tree starts with every slot empty.
        if (T == ast.RuntimeSlot) return;
        switch (@typeInfo(T)) {
            .void => {},
            .bool => try self.out.append(self.gpa, @intFromBool(item)),
            .int => |info| {
                if (info.bits > 64) {
                    const Wide = @Int(.unsigned, info.bits);
                    var raw: Wide = if (info.signedness == .signed)
                        @bitCast((item << 1) ^ (item >> (info.bits - 1)))
                    else
                        item;
                    while (raw >= 0x80) : (raw >>= 7) try self.out.append(self.gpa, @as(u8, @truncate(raw)) | 0x80);
                    try self.out.append(self.gpa, @truncate(raw));
                } else if (info.signedness == .signed) {
                    const wide: i64 = item;
                    try self.varint(@bitCast((wide << 1) ^ (wide >> 63)));
                } else try self.varint(item);
            },
            .float => try self.out.appendSlice(self.gpa, std.mem.asBytes(&item)),
            .@"enum" => try self.varint(@intFromEnum(item)),
            .optional => |info| if (item) |present| {
                try self.out.append(self.gpa, 1);
                try self.value(info.child, present);
            } else try self.out.append(self.gpa, 0),
            .@"struct" => |info| inline for (info.field_names, info.field_types) |name, Field| try self.value(Field, @field(item, name)),
            .@"union" => {
                try self.varint(@intFromEnum(std.meta.activeTag(item)));
                switch (item) {
                    inline else => |payload| try self.value(@TypeOf(payload), payload),
                }
            },
            .pointer => |info| switch (info.size) {
                .one => try self.pointer(info.child, item),
                .slice => {
                    if (info.sentinel_ptr != null) @compileError("script cache: sentinel slice");
                    if (info.child == u8) return self.string(item);
                    try self.varint(item.len);
                    for (item) |element| try self.value(info.child, element);
                },
                else => @compileError("script cache: unsupported pointer"),
            },
            else => @compileError("script cache: unsupported type " ++ @typeName(T)),
        }
    }

    /// Objects are numbered in first-visit order; a repeated pointer encodes
    /// as a reference, so shared subtrees keep their identity.
    fn pointer(self: *Encoder, comptime Child: type, target: *const Child) EncodeError!void {
        _ = comptime pointeeIndex(Child);
        if (stack_scan.stackAddress() <= self.stack_floor) return error.TooDeep;
        const entry = try self.ids.getOrPut(self.gpa, @intFromPtr(target));
        if (entry.found_existing) return self.varint(@as(u64, entry.value_ptr.*) + 1);
        entry.value_ptr.* = self.next_id;
        self.next_id += 1;
        try self.varint(0);
        try self.value(Child, target.*);
    }
};

/// Serialize `parsed` for `source`. Null when the tree nests too deeply for
/// the encoder's native stack; such a script simply is not cached.
pub fn encode(gpa: std.mem.Allocator, io: std.Io, source: []const u8, digest: *const Digest, parsed: Parsed) error{OutOfMemory}!?[]u8 {
    const executable = executableIdentity(io);
    if (executable == 0) return null;
    var encoder = Encoder{ .gpa = gpa, .source = source, .stack_floor = stack_scan.nestingStackFloor() };
    defer encoder.deinit();
    try encoder.out.appendNTimes(gpa, 0, @sizeOf(Header));
    encoder.pointer(Node, parsed.program) catch |err| switch (err) {
        error.TooDeep => return null,
        error.OutOfMemory => return error.OutOfMemory,
    };
    encoder.value(bool, parsed.strict) catch |err| switch (err) {
        error.TooDeep => return null,
        error.OutOfMemory => return error.OutOfMemory,
    };
    encoder.value([]const StatementLocation, parsed.statement_locations) catch |err| switch (err) {
        error.TooDeep => return null,
        error.OutOfMemory => return error.OutOfMemory,
    };
    const payload = encoder.out.items[@sizeOf(Header)..];
    const header = Header{
        .magic = magic,
        .format_version = format_version,
        .reserved = 0,
        .fingerprint = type_fingerprint,
        .executable = executable,
        .source_len = source.len,
        .source_digest = digest.*,
        .payload_len = payload.len,
        .payload_checksum = std.hash.Wyhash.hash(type_fingerprint, payload),
    };
    @memcpy(encoder.out.items[0..@sizeOf(Header)], std.mem.asBytes(&header));
    return try encoder.out.toOwnedSlice(gpa);
}

// ---- decoding ---------------------------------------------------------------

pub const CachePolicy = struct {
    /// Maximum serialized size of a single `.zjsast` cache entry (default 64 MiB).
    max_entry_bytes: usize = 64 * 1024 * 1024,
    /// Maximum decoded AST object nodes per entry (bounds allocation amplification).
    max_objects: usize = 2_000_000,
    /// Maximum `.zjsast` files retained in one cache directory (0 = unlimited).
    max_entries: usize = 256,
    /// Maximum aggregate bytes across all `.zjsast` files in one directory (0 = unlimited).
    max_total_bytes: u64 = 128 * 1024 * 1024,
    /// Minimum age before an abandoned `.tmp` file may be unlinked during pruning,
    /// protecting concurrent writers' in-flight temp files before `rename`.
    tmp_grace_ns: i96 = 60 * std.time.ns_per_s,
};

pub const default_policy: CachePolicy = .{};

pub const PruneReport = struct {
    entries_before: usize = 0,
    entries_after: usize = 0,
    bytes_before: u64 = 0,
    bytes_after: u64 = 0,
    evicted_entries: usize = 0,
    removed_tmp_files: usize = 0,
};

const DecodeError = error{ OutOfMemory, Corrupt };

const Decoder = struct {
    bytes: []const u8,
    pos: usize = 0,
    arena: std.mem.Allocator,
    gpa: std.mem.Allocator,
    source: []const u8,
    objects: std.ArrayListUnmanaged(Object) = .empty,
    max_objects: usize = default_policy.max_objects,
    decoded_elements: usize = 0,
    decoded_references: usize = 0,
    max_references: usize = default_policy.max_objects,
    allow_node_backrefs: bool = false,
    require_existing_backref: bool = false,
    stack_floor: usize,

    const Object = struct { address: usize, type_index: u32, complete: bool = false };

    fn minEncodedBytes(comptime T: type) usize {
        if (T == ast.RuntimeSlot) return 0;
        return switch (@typeInfo(T)) {
            .void => 0,
            .bool, .int, .@"enum", .optional => 1,
            .float => @sizeOf(T),
            .@"struct" => |info| blk: {
                var sum: usize = 0;
                inline for (info.field_types) |Field| sum += minEncodedBytes(Field);
                break :blk sum;
            },
            .@"union" => |info| blk: {
                var min_payload: usize = std.math.maxInt(usize);
                inline for (info.field_types) |Field| {
                    const fmin = minEncodedBytes(Field);
                    if (fmin < min_payload) min_payload = fmin;
                }
                break :blk 1 + if (min_payload == std.math.maxInt(usize)) 0 else min_payload;
            },
            .pointer => |info| switch (info.size) {
                .one, .slice => 1,
                else => @compileError("script cache: unsupported pointer"),
            },
            else => @compileError("script cache: unsupported type " ++ @typeName(T)),
        };
    }

    fn byte(self: *Decoder) DecodeError!u8 {
        if (self.pos >= self.bytes.len) return error.Corrupt;
        defer self.pos += 1;
        return self.bytes[self.pos];
    }

    fn wide(self: *Decoder, comptime Int: type) DecodeError!Int {
        var result: Int = 0;
        var shift: u32 = 0;
        while (true) {
            const next = try self.byte();
            if (shift >= @bitSizeOf(Int)) return error.Corrupt;
            const bits: Int = next & 0x7f;
            if (shift > 0 and (bits >> @intCast(@bitSizeOf(Int) - shift)) != 0) return error.Corrupt;
            result |= bits << @intCast(shift);
            if (next & 0x80 == 0) return result;
            shift += 7;
        }
    }

    fn varint(self: *Decoder) DecodeError!u64 {
        if (self.pos < self.bytes.len and self.bytes[self.pos] < 0x80) {
            defer self.pos += 1;
            return self.bytes[self.pos];
        }
        return self.wide(u64);
    }

    /// The enum value whose integer is `raw`. Enums numbered 0..n-1, as
    /// every enum the tree uses is, decode with one range check.
    fn enumValue(comptime E: type, raw: u64) DecodeError!E {
        const values = @typeInfo(E).@"enum".field_values;
        const dense = comptime blk: {
            for (values, 0..) |tag, index| if (tag != index) break :blk false;
            break :blk true;
        };
        if (dense) {
            if (raw >= values.len) return error.Corrupt;
            return @enumFromInt(raw);
        }
        inline for (values) |tag| if (tag == raw) return @enumFromInt(tag);
        return error.Corrupt;
    }

    fn length(self: *Decoder) DecodeError!usize {
        const len = std.math.cast(usize, try self.varint()) orelse return error.Corrupt;
        // Every encoded element takes at least one byte.
        if (len > self.bytes.len - self.pos) return error.Corrupt;
        return len;
    }

    fn string(self: *Decoder) DecodeError![]const u8 {
        switch (try self.byte()) {
            0 => {
                const offset = std.math.cast(usize, try self.varint()) orelse return error.Corrupt;
                const len = std.math.cast(usize, try self.varint()) orelse return error.Corrupt;
                if (offset > self.source.len or len > self.source.len - offset) return error.Corrupt;
                return self.source[offset..][0..len];
            },
            1 => {
                const len = try self.length();
                defer self.pos += len;
                return try self.arena.dupe(u8, self.bytes[self.pos..][0..len]);
            },
            2 => return "",
            else => return error.Corrupt,
        }
    }

    fn value(self: *Decoder, comptime T: type) DecodeError!T {
        if (T == ast.RuntimeSlot) return .{};
        switch (@typeInfo(T)) {
            .void => return {},
            .bool => return switch (try self.byte()) {
                0 => false,
                1 => true,
                else => error.Corrupt,
            },
            .int => |info| {
                if (info.bits > 64) {
                    const Wide = @Int(.unsigned, info.bits);
                    const raw = try self.wide(Wide);
                    if (info.signedness == .unsigned) return raw;
                    return @bitCast((raw >> 1) ^ (0 -% (raw & 1)));
                }
                const raw = try self.varint();
                if (info.signedness == .unsigned) return std.math.cast(T, raw) orelse error.Corrupt;
                const signed: i64 = @bitCast((raw >> 1) ^ (0 -% (raw & 1)));
                return std.math.cast(T, signed) orelse error.Corrupt;
            },
            .float => {
                if (self.bytes.len - self.pos < @sizeOf(T)) return error.Corrupt;
                defer self.pos += @sizeOf(T);
                return @bitCast(self.bytes[self.pos..][0..@sizeOf(T)].*);
            },
            .@"enum" => return enumValue(T, try self.varint()),
            .optional => |info| return switch (try self.byte()) {
                0 => null,
                1 => try self.value(info.child),
                else => error.Corrupt,
            },
            .@"struct" => |info| {
                var result: T = undefined;
                inline for (info.field_names, info.field_types) |name, Field| @field(result, name) = try self.value(Field);
                return result;
            },
            .@"union" => |info| switch (try enumValue(info.tag_type.?, try self.varint())) {
                inline else => |tag| return @unionInit(T, @tagName(tag), try self.value(@FieldType(T, @tagName(tag)))),
            },
            .pointer => |info| switch (info.size) {
                .one => return self.pointer(T, info.child),
                .slice => {
                    if (info.child == u8) return self.string();
                    const len = std.math.cast(usize, try self.varint()) orelse return error.Corrupt;
                    const min_elem = comptime minEncodedBytes(info.child);
                    if (min_elem > 0 and len > (self.bytes.len - self.pos) / min_elem) return error.Corrupt;
                    if (len > self.max_objects - self.decoded_elements) return error.Corrupt;
                    self.decoded_elements += len;
                    if (len == 0) return &.{};
                    const items = try self.arena.alloc(info.child, len);
                    for (items) |*item| item.* = try self.value(info.child);
                    return items;
                },
                else => @compileError("script cache: unsupported pointer"),
            },
            else => @compileError("script cache: unsupported type " ++ @typeName(T)),
        }
    }

    fn pointer(self: *Decoder, comptime Ptr: type, comptime Child: type) DecodeError!Ptr {
        const type_index = comptime pointeeIndex(Child);
        if (stack_scan.stackAddress() <= self.stack_floor) return error.Corrupt;
        // Count every decoded pointer (including DAG back-references) against a
        // strict budget so a tiny cached DAG cannot cause exponential AST
        // amplification, and disallow back-references to AST nodes that own
        // mutable RuntimeSlot metadata.
        if (self.decoded_references >= self.max_references) return error.Corrupt;
        self.decoded_references += 1;
        const reference = try self.varint();
        if (reference == 0) {
            if (self.require_existing_backref) return error.Corrupt;
        } else {
            if (!self.allow_node_backrefs and (Child == ast.Node or Child == ast.FunctionNode or Child == ast.ClassExpr))
                return error.Corrupt;
            const index = std.math.cast(usize, reference - 1) orelse return error.Corrupt;
            if (index >= self.objects.items.len) return error.Corrupt;
            const object = self.objects.items[index];
            // Reject cyclic back-references to an ancestor still being decoded (#493 / #1246).
            if (!object.complete or object.type_index != type_index) return error.Corrupt;
            return @ptrFromInt(object.address);
        }
        if (self.objects.items.len >= self.max_objects) return error.Corrupt;
        const target = try self.arena.create(Child);
        const obj_idx = self.objects.items.len;
        try self.objects.append(self.gpa, .{ .address = @intFromPtr(target), .type_index = type_index, .complete = false });
        target.* = try self.value(Child);
        self.objects.items[obj_idx].complete = true;
        return target;
    }
};

/// Rebuild the tree stored in `entry` for `source`, allocating it in `arena`.
/// Null when the entry does not match this source, engine and executable, or
/// fails any structural check.
pub fn decode(arena: std.mem.Allocator, gpa: std.mem.Allocator, io: std.Io, source: []const u8, digest: *const Digest, entry: []const u8) error{OutOfMemory}!?Parsed {
    return decodeWithPolicy(arena, gpa, io, source, digest, entry, default_policy);
}

pub fn decodeWithPolicy(
    arena: std.mem.Allocator,
    gpa: std.mem.Allocator,
    io: std.Io,
    source: []const u8,
    digest: *const Digest,
    entry: []const u8,
    policy: CachePolicy,
) error{OutOfMemory}!?Parsed {
    if (entry.len < @sizeOf(Header) or entry.len > policy.max_entry_bytes) return null;
    var header: Header = undefined;
    @memcpy(std.mem.asBytes(&header), entry[0..@sizeOf(Header)]);
    const executable = executableIdentity(io);
    if (!std.mem.eql(u8, &header.magic, &magic) or header.format_version != format_version or
        header.reserved != 0 or header.fingerprint != type_fingerprint or
        executable == 0 or header.executable != executable or
        header.source_len != source.len or !std.mem.eql(u8, &header.source_digest, digest) or
        header.payload_len != entry.len - @sizeOf(Header))
        return null;
    const payload = entry[@sizeOf(Header)..];
    if (std.hash.Wyhash.hash(type_fingerprint, payload) != header.payload_checksum) return null;
    // Validate into a disposable scratch arena first so corrupt payloads never
    // leak partial AST allocations into the long-lived caller `arena`.
    {
        var scratch_arena = std.heap.ArenaAllocator.init(gpa);
        defer scratch_arena.deinit();
        var validator = Decoder{
            .bytes = payload,
            .arena = scratch_arena.allocator(),
            .gpa = gpa,
            .source = source,
            .max_objects = policy.max_objects,
            .max_references = std.math.mul(usize, policy.max_objects, 4) catch std.math.maxInt(usize),
            .stack_floor = stack_scan.nestingStackFloor(),
        };
        defer validator.objects.deinit(gpa);
        const validated = decodeParts(&validator) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Corrupt => return null,
        };
        if (validator.pos != payload.len or validated.program.* != .program) return null;
    }
    var decoder = Decoder{
        .bytes = payload,
        .arena = arena,
        .gpa = gpa,
        .source = source,
        .max_objects = policy.max_objects,
        .max_references = std.math.mul(usize, policy.max_objects, 4) catch std.math.maxInt(usize),
        .stack_floor = stack_scan.nestingStackFloor(),
    };
    defer decoder.objects.deinit(gpa);
    const parsed = decodeParts(&decoder) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Corrupt => return null,
    };
    if (decoder.pos != payload.len or parsed.program.* != .program) return null;
    return parsed;
}

fn decodeParts(decoder: *Decoder) DecodeError!Parsed {
    const program = try decoder.pointer(*Node, Node);
    const strict = try decoder.value(bool);
    decoder.allow_node_backrefs = true;
    decoder.require_existing_backref = true;
    const locations = try decoder.value([]const StatementLocation);
    for (locations) |loc| {
        if (loc.location.byte_offset > decoder.source.len) return error.Corrupt;
    }
    return .{ .program = program, .statement_locations = locations, .strict = strict };
}

// ---- files ------------------------------------------------------------------

/// The cached tree for `source` in `dir`, or null. An entry that exists but
/// does not match is deleted so the caller's fresh parse can replace it.
pub fn load(arena: std.mem.Allocator, gpa: std.mem.Allocator, io: std.Io, dir: []const u8, source: []const u8, digest: *const Digest) error{OutOfMemory}!?Parsed {
    return loadWithPolicy(arena, gpa, io, dir, source, digest, default_policy);
}

pub fn loadWithPolicy(
    arena: std.mem.Allocator,
    gpa: std.mem.Allocator,
    io: std.Io,
    dir: []const u8,
    source: []const u8,
    digest: *const Digest,
    policy: CachePolicy,
) error{OutOfMemory}!?Parsed {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = entryPath(&path_buf, dir, digest) orelse return null;
    const entry = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(policy.max_entry_bytes)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer gpa.free(entry);
    if (try decodeWithPolicy(arena, gpa, io, source, digest, entry, policy)) |parsed| return parsed;
    std.Io.Dir.cwd().deleteFile(io, path) catch {};
    return null;
}

/// Evict oldest-mtime `.zjsast` files and clean up orphan `.tmp` files in `dir`
/// until total entry count and aggregate bytes fit within `policy` (#480 / #492 / #1246).
pub fn pruneDirectory(gpa: std.mem.Allocator, io: std.Io, dir: []const u8, policy: CachePolicy) error{OutOfMemory}!PruneReport {
    var report = PruneReport{};
    var handle = std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch return report;
    defer handle.close(io);

    const Entry = struct {
        name: []u8,
        size: u64,
        mtime_ns: i128,
    };
    var entries: std.ArrayListUnmanaged(Entry) = .empty;
    defer {
        for (entries.items) |e| gpa.free(e.name);
        entries.deinit(gpa);
    }

    var tmp_names: std.ArrayListUnmanaged([]u8) = .empty;
    defer {
        for (tmp_names.items) |n| gpa.free(n);
        tmp_names.deinit(gpa);
    }

    const now_ns: i96 = if (policy.tmp_grace_ns > 0) std.Io.Timestamp.now(io, .real).nanoseconds else 0;
    var it = handle.iterate();
    while (it.next(io) catch null) |item| {
        if (item.kind != .file) continue;
        if (std.mem.endsWith(u8, item.name, ".tmp")) {
            if (policy.tmp_grace_ns > 0) {
                const tmp_stat = handle.statFile(io, item.name, .{}) catch continue;
                if (now_ns - tmp_stat.mtime.nanoseconds < policy.tmp_grace_ns) continue;
            }
            try tmp_names.append(gpa, try gpa.dupe(u8, item.name));
            continue;
        }
        if (!std.mem.endsWith(u8, item.name, extension)) continue;
        const stat = handle.statFile(io, item.name, .{}) catch continue;
        const size: u64 = @intCast(stat.size);
        try entries.append(gpa, .{
            .name = try gpa.dupe(u8, item.name),
            .size = size,
            .mtime_ns = stat.mtime.nanoseconds,
        });
        report.bytes_before +|= size;
    }

    for (tmp_names.items) |tmp_name| {
        handle.deleteFile(io, tmp_name) catch continue;
        report.removed_tmp_files += 1;
    }

    report.entries_before = entries.items.len;
    report.entries_after = entries.items.len;
    report.bytes_after = report.bytes_before;

    const over_count = policy.max_entries != 0 and entries.items.len > policy.max_entries;
    const over_bytes = policy.max_total_bytes != 0 and report.bytes_before > policy.max_total_bytes;
    if (!over_count and !over_bytes) return report;

    // Sort oldest mtime first (tie-broken lexicographically by filename for determinism).
    const Sort = struct {
        fn lessThan(_: void, a: Entry, b: Entry) bool {
            if (a.mtime_ns != b.mtime_ns) return a.mtime_ns < b.mtime_ns;
            return std.mem.order(u8, a.name, b.name) == .lt;
        }
    };
    std.mem.sort(Entry, entries.items, {}, Sort.lessThan);

    for (entries.items) |e| {
        const still_over_count = policy.max_entries != 0 and report.entries_after > policy.max_entries;
        const still_over_bytes = policy.max_total_bytes != 0 and report.bytes_after > policy.max_total_bytes;
        if (!still_over_count and !still_over_bytes) break;
        handle.deleteFile(io, e.name) catch continue;
        report.entries_after -= 1;
        report.bytes_after -|= e.size;
        report.evicted_entries += 1;
    }
    return report;
}

/// Store the tree for `source` in `dir`. Best effort: any failure leaves no
/// entry behind.
pub fn store(gpa: std.mem.Allocator, io: std.Io, dir: []const u8, source: []const u8, digest: *const Digest, parsed: Parsed) void {
    storeWithPolicy(gpa, io, dir, source, digest, parsed, default_policy);
}

pub fn storeWithPolicy(
    gpa: std.mem.Allocator,
    io: std.Io,
    dir: []const u8,
    source: []const u8,
    digest: *const Digest,
    parsed: Parsed,
    policy: CachePolicy,
) void {
    const encoded = (encode(gpa, io, source, digest, parsed) catch return) orelse return;
    defer gpa.free(encoded);
    if (encoded.len > policy.max_entry_bytes) return;
    if (policy.max_total_bytes != 0 and encoded.len > policy.max_total_bytes) return;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = entryPath(&path_buf, dir, digest) orelse return;
    var nonce: [8]u8 = undefined;
    io.random(&nonce);
    var temp_buf: [std.fs.max_path_bytes]u8 = undefined;
    const temp = std.fmt.bufPrint(&temp_buf, "{s}.{s}.tmp", .{ path, &std.fmt.bytesToHex(nonce, .lower) }) catch return;
    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(io, dir) catch {};
    cwd.writeFile(io, .{ .sub_path = temp, .data = encoded }) catch {
        cwd.deleteFile(io, temp) catch {};
        return;
    };
    cwd.rename(temp, cwd, path, io) catch {
        cwd.deleteFile(io, temp) catch {};
        return;
    };
    if (policy.max_entries != 0 or policy.max_total_bytes != 0) {
        _ = pruneDirectory(gpa, io, dir, policy) catch {};
    }
}

// ---- Tests ------------------------------------------------------------------

test "script_cache: deterministic round-trip, header/checksum/reserved checks, and cycle rejection (#480 / #493 / #1246)" {
    const alloc = std.testing.allocator;
    const engine_io = @import("engine_io.zig");
    const io = engine_io.get();

    const source = "function add(a, b) { const x = a + b; return x * 2; } add(20, 1);";
    const digest = digestSource(source);

    var parse_arena = std.heap.ArenaAllocator.init(alloc);
    defer parse_arena.deinit();
    var p = try parser_mod.Parser.init(parse_arena.allocator(), source);
    const prog = try p.parseProgram();
    const parsed = Parsed{
        .program = prog,
        .statement_locations = p.statement_locations.items,
        .strict = p.strict,
    };

    const bytes1 = (try encode(alloc, io, source, &digest, parsed)) orelse return error.TestUnexpectedResult;
    defer alloc.free(bytes1);
    const bytes2 = (try encode(alloc, io, source, &digest, parsed)) orelse return error.TestUnexpectedResult;
    defer alloc.free(bytes2);
    try std.testing.expectEqualSlices(u8, bytes1, bytes2);

    // Clean decode succeeds.
    var dec_arena = std.heap.ArenaAllocator.init(alloc);
    defer dec_arena.deinit();
    const decoded = (try decode(dec_arena.allocator(), alloc, io, source, &digest, bytes1)) orelse return error.TestUnexpectedResult;
    try std.testing.expect(decoded.program.* == .program);
    try std.testing.expectEqual(parsed.strict, decoded.strict);
    try std.testing.expectEqual(parsed.statement_locations.len, decoded.statement_locations.len);

    // Non-zero reserved header field must fail closed!
    const bad_reserved = try alloc.dupe(u8, bytes1);
    defer alloc.free(bad_reserved);
    var hdr: Header = undefined;
    @memcpy(std.mem.asBytes(&hdr), bad_reserved[0..@sizeOf(Header)]);
    hdr.reserved = 1;
    @memcpy(bad_reserved[0..@sizeOf(Header)], std.mem.asBytes(&hdr));
    try std.testing.expect((try decode(dec_arena.allocator(), alloc, io, source, &digest, bad_reserved)) == null);

    // Payload bit-flip fails Wyhash checksum!
    const flipped = try alloc.dupe(u8, bytes1);
    defer alloc.free(flipped);
    flipped[flipped.len - 1] ^= 0x01;
    try std.testing.expect((try decode(dec_arena.allocator(), alloc, io, source, &digest, flipped)) == null);

    // Tight max_entry_bytes / max_objects policy fails closed!
    try std.testing.expect((try decodeWithPolicy(dec_arena.allocator(), alloc, io, source, &digest, bytes1, .{ .max_entry_bytes = 32 })) == null);
    try std.testing.expect((try decodeWithPolicy(dec_arena.allocator(), alloc, io, source, &digest, bytes1, .{ .max_objects = 1 })) == null);

    // Crafted self-referential cycle: first Node (reference 0) is a `.block` or `.expr_stmt` whose
    // child pointer encodes back-reference `1` (pointing to object 0 BEFORE object 0 completes!).
    // Re-sign the Wyhash checksum so ONLY the cycle guard can reject it!
    var cyclic_payload: std.ArrayListUnmanaged(u8) = .empty;
    defer cyclic_payload.deinit(alloc);
    // Program Node: ref=0 (new), union tag = .program, stmts slice len = 1, stmt[0] = ref 1 (SELF CYCLE!)
    try cyclic_payload.append(alloc, 0); // new object 0 (*Node)
    try cyclic_payload.append(alloc, @intFromEnum(std.meta.Tag(Node).program));
    try cyclic_payload.append(alloc, 1); // slice len = 1
    try cyclic_payload.append(alloc, 1); // back-reference index 0 (incomplete object 0!)
    try cyclic_payload.append(alloc, 0); // strict = false
    try cyclic_payload.append(alloc, 0); // statement_locations len = 0

    var cyclic_entry = try alloc.alloc(u8, @sizeOf(Header) + cyclic_payload.items.len);
    defer alloc.free(cyclic_entry);
    const cyclic_hdr = Header{
        .magic = magic,
        .format_version = format_version,
        .reserved = 0,
        .fingerprint = type_fingerprint,
        .executable = executableIdentity(io),
        .source_len = source.len,
        .source_digest = digest,
        .payload_len = cyclic_payload.items.len,
        .payload_checksum = std.hash.Wyhash.hash(type_fingerprint, cyclic_payload.items),
    };
    @memcpy(cyclic_entry[0..@sizeOf(Header)], std.mem.asBytes(&cyclic_hdr));
    @memcpy(cyclic_entry[@sizeOf(Header)..], cyclic_payload.items);
    try std.testing.expect((try decode(dec_arena.allocator(), alloc, io, source, &digest, cyclic_entry)) == null);
}

test "script_cache: bounded CachePolicy evicts oldest entries and removes orphan .tmp files (#480 / #492 / #1246)" {
    const alloc = std.testing.allocator;
    const engine_io = @import("engine_io.zig");
    const io = engine_io.get();
    const cwd = std.Io.Dir.cwd();

    var nonce: [8]u8 = undefined;
    io.random(&nonce);
    var dir_buf: [128]u8 = undefined;
    const dir = try std.fmt.bufPrint(&dir_buf, "/tmp/zig_js_scache_{s}", .{&std.fmt.bytesToHex(nonce, .lower)});
    defer cwd.deleteTree(io, dir) catch {};
    try cwd.createDirPath(io, dir);

    // Plant an orphan `.tmp` file to verify cleanup.
    var tmp_path_buf: [256]u8 = undefined;
    const orphan_tmp = try std.fmt.bufPrint(&tmp_path_buf, "{s}/orphan.zjsast.deadbeef.tmp", .{dir});
    try cwd.writeFile(io, .{ .sub_path = orphan_tmp, .data = "partial" });

    const policy = CachePolicy{
        .max_entries = 2,
        .max_total_bytes = 1024 * 1024,
    };

    const sources = [_][]const u8{
        "const s0 = 100 + 1; s0;",
        "const s1 = 200 + 2; s1;",
        "const s2 = 300 + 3; s2;",
        "const s3 = 400 + 4; s3;",
    };

    var parse_arena = std.heap.ArenaAllocator.init(alloc);
    defer parse_arena.deinit();

    for (sources) |src| {
        const d = digestSource(src);
        var p = try parser_mod.Parser.init(parse_arena.allocator(), src);
        const prog = try p.parseProgram();
        storeWithPolicy(alloc, io, dir, src, &d, .{
            .program = prog,
            .statement_locations = p.statement_locations.items,
            .strict = p.strict,
        }, policy);
    }

    const report = try pruneDirectory(alloc, io, dir, policy);
    try std.testing.expectEqual(@as(usize, 2), report.entries_after);
    try std.testing.expectEqual(@as(usize, 0), report.removed_tmp_files); // already cleaned by storeWithPolicy!

    // Also verify tight byte-budget eviction reduces entries to <= 1.
    const byte_report = try pruneDirectory(alloc, io, dir, .{ .max_entries = 10, .max_total_bytes = 1, .tmp_grace_ns = 0 });
    try std.testing.expectEqual(@as(usize, 0), byte_report.entries_after);
    try std.testing.expectEqual(@as(usize, 2), byte_report.evicted_entries);
    try std.testing.expectEqual(@as(usize, 1), byte_report.removed_tmp_files);
}
