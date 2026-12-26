//! Script code cache: the parsed tree of a script, stored in a file named by a
//! digest of the script's exact source and the identity of the engine's binary,
//! so a later evaluation of the same source (the next launch of an app
//! evaluating the same bundle) builds its tree from the file instead of lexing
//! and parsing the text again.
//!
//! An entry is reused only when every part of its identity matches:
//!   - the format version and a fingerprint of the tree's type layout, so an
//!     engine whose AST changed shape never reads an older layout;
//!   - the identity (path, size, mtime, inode) of the running executable, so
//!     any rebuilt binary, whose parser may produce different trees for the
//!     same text, starts from a cold cache. It is part of the file's name too:
//!     several binaries keep their entries side by side;
//!   - the source's length and its text, compared byte for byte (the file's
//!     name comes from a fast digest, which alone would prove nothing);
//!   - a checksum over the payload, against torn or corrupted files.
//! Decoding is bounds-checked throughout (offsets stay inside the source, tags
//! name real variants; the encoding has no references, so it cannot describe a
//! cycle or a shared node), and any mismatch is a miss: the entry is removed
//! and the script parses as if there were no cache. A miss after a successful
//! parse writes a fresh entry, atomically (temporary file, then rename), so a
//! concurrent reader sees either the old entry, the new one, or none.
//!
//! The cache directory must be private to the embedding application, as for
//! any code cache: an entry is trusted to describe a tree the parser produced.
//! An entry stays mapped while its tree lives, so a file must never be written
//! in place. This module only replaces and removes entries, which leaves an
//! existing mapping as it was.
//!
//! Function bodies are not decoded with the rest. A large script defines
//! thousands of functions and one process calls a few, so a body becomes an
//! `ast.UnreadBody`: its place in the entry, and the names the compiler asks a
//! nested body about. `ast.FunctionBody.node` builds the tree at its first use,
//! on whichever thread that is. The checksum has covered the whole payload by
//! then; should a body still not decode, the script is parsed again and its
//! payload rebuilt, which gives the same bytes for the same source.
//!
//! Only parse results are cached. The tree is serialized right after parsing,
//! before execution: evaluation may later bake one-time values into the tree.
//! A script whose entry was written runs from the entry, first run or not, and
//! the parser's whole tree is freed; when nothing was written it runs from that
//! tree (`Context.evaluateSource`).

const std = @import("std");
const builtin = @import("builtin");
const ast = @import("ast.zig");
const parser_mod = @import("parser.zig");
const stack_scan = @import("stack_scan.zig");

const Node = ast.Node;
const StatementLocation = parser_mod.StatementLocation;

/// Raise when the encoding changes without a change to the AST types.
pub const format_version: u32 = 3;

/// Scripts shorter than this parse faster than a cache file is opened.
pub const min_source_len: usize = 32 * 1024;

/// A body encoded in fewer bytes than this is decoded with its function: its
/// tree is no larger than the record that would stand in for it.
const min_deferred_body: usize = 48;

const magic = "ZJSAST\x00\x01".*;
const extension = ".zjsast";

/// What a parse produces that evaluation needs afterwards.
pub const Parsed = struct {
    program: *Node,
    /// For a tree from the cache: of the nodes decoded so far. The rest go to
    /// the script's `Sink`.
    statement_locations: []const StatementLocation,
    strict: bool,
    /// The cached script the tree came from; null after a parse.
    script: ?*Script = null,
};

/// A script read from the cache, shared by the unread bodies of its tree. Lives
/// in the tree's arena.
pub const Script = struct {
    arena: std.mem.Allocator,
    gpa: std.mem.Allocator,
    /// The script's text, inside the entry.
    source: []const u8,
    payload: []const u8,
    /// Held while a body is decoded. Bodies of one script are read by several
    /// threads when closures are shared between them.
    lock: std.atomic.Mutex = .unlocked,
    /// What is left of `CachePolicy.max_objects`.
    objects_left: usize,
    /// Every body left unread so far, newest first; some may have been read
    /// since.
    bodies: ?*Body = null,
    sink: ?Sink = null,
    /// The payload never left this process: nothing can have damaged it, and
    /// the tree may point into it.
    in_memory: bool = false,

    /// Where the statement locations of bodies read later go. Called with the
    /// script locked.
    pub const Sink = struct {
        owner: *anyopaque,
        register: *const fn (*anyopaque, []const StatementLocation) error{OutOfMemory}!void,
    };

    fn acquire(self: *Script) void {
        var spins: usize = 0;
        while (!self.lock.tryLock()) : (spins += 1) {
            if ((spins & 0x3f) == 0x3f) std.Thread.yield() catch {} else std.atomic.spinLoopHint();
        }
    }

    /// Set or clear the sink. After clearing it, nothing calls the old one.
    pub fn setSink(self: *Script, sink: ?Sink) void {
        self.acquire();
        defer self.lock.unlock();
        self.sink = sink;
    }

    /// Read every body, for a debugger that lists the script's statements.
    pub fn readAll(self: *Script) ast.FunctionBody.Error!void {
        while (true) {
            self.acquire();
            const body = self.bodies orelse {
                self.lock.unlock();
                return;
            };
            defer self.lock.unlock();
            if (body.unread.tree.load(.acquire) == null) _ = try body.readLocked();
            // Reading may have put nested bodies in front of this one.
            var link = &self.bodies;
            while (link.*.? != body) link = &link.*.?.next;
            link.* = body.next;
        }
    }

    /// The payload did not hold up after its checksum did. Build it again from
    /// the source: the encoding is a function of the source alone, so every
    /// place recorded in the tree still names the same body.
    fn rebuildPayload(self: *Script) DecodeError!void {
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        var diagnostic: ?parser_mod.SourceLocation = null;
        var parser = parser_mod.Parser.initForScript(scratch.allocator(), self.gpa, self.source, &diagnostic) catch |err| return reparseError(err);
        defer parser.deinit();
        const program = parser.parseProgram() catch |err| return reparseError(err);
        const payload = (try encodePayload(self.gpa, self.source, .{
            .program = program,
            .statement_locations = parser.statement_locations.items,
            .strict = parser.strict,
        }, 0, "")) orelse return error.TooDeep;
        defer self.gpa.free(payload);
        if (payload.len != self.payload.len) return error.Corrupt;
        self.payload = try self.arena.dupe(u8, payload);
    }

    fn reparseError(err: anyerror) DecodeError {
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.StackExhausted => error.TooDeep,
            else => error.Corrupt,
        };
    }
};

/// One function's body in its script's payload.
const Body = struct {
    unread: ast.UnreadBody,
    script: *Script,
    offset: usize,
    len: usize,
    next: ?*Body,

    fn read(unread: *ast.UnreadBody) ast.FunctionBody.Error!*Node {
        const self: *Body = @fieldParentPtr("unread", unread);
        self.script.acquire();
        defer self.script.lock.unlock();
        return unread.tree.load(.acquire) orelse self.readLocked();
    }

    fn readLocked(self: *Body) ast.FunctionBody.Error!*Node {
        const tree = self.decodeTree() catch |first| repaired: {
            if (first != error.Corrupt or self.script.in_memory) return callError(first);
            self.script.rebuildPayload() catch |err| return callError(err);
            break :repaired self.decodeTree() catch |err| return callError(err);
        };
        self.unread.tree.store(tree, .release);
        return tree;
    }

    /// A body that is damaged even after a fresh parse cannot be told apart
    /// from memory running out: the tree of a valid function is not available.
    fn callError(err: DecodeError) ast.FunctionBody.Error {
        return switch (err) {
            error.OutOfMemory, error.Corrupt => error.OutOfMemory,
            error.TooDeep => error.StackExhausted,
        };
    }

    fn decodeTree(self: *Body) DecodeError!*Node {
        const script = self.script;
        var decoder = Decoder{
            .bytes = script.payload[0 .. self.offset + self.len],
            .pos = self.offset,
            .script = script,
            .stack_floor = stack_scan.nestingStackFloor(),
        };
        defer decoder.locations.deinit(script.gpa);
        const tree = try decoder.pointer(*Node, Node);
        if (decoder.pos != decoder.bytes.len) return error.Corrupt;
        if (script.sink) |sink| try sink.register(sink.owner, decoder.locations.items);
        return tree;
    }
};

const Header = extern struct {
    magic: [8]u8,
    format_version: u32,
    reserved: u32,
    fingerprint: u64,
    executable: u64,
    source_len: u64,
    source_digest: Digest,
    /// The source's text follows the header, and the payload follows it.
    payload_len: u64,
    payload_checksum: u64,
    /// The path of the binary that wrote the entry comes last. Only `pruneDirectory`
    /// reads it, to tell whether that binary is still there; nothing covers it
    /// against damage, which at worst removes an entry early.
    path_len: u64,
};

/// Names an entry. Two scripts with one digest would take turns replacing each
/// other's entry; neither would be given the other's tree.
pub const Digest = [16]u8;

pub fn digestSource(source: []const u8) Digest {
    var digest: Digest = undefined;
    std.mem.writeInt(u64, digest[0..8], std.hash.Wyhash.hash(0x7a6a_7361_7374_0001, source), .little);
    std.mem.writeInt(u64, digest[8..16], std.hash.Wyhash.hash(0x7a6a_7361_7374_0002, source), .little);
    return digest;
}

const digest_digits = 2 * @sizeOf(Digest);
const identity_digits = 2 * @sizeOf(u64);

/// An entry's modification time is the time of its last use, to this many
/// nanoseconds: a start writes it at most once a day per entry.
const use_granularity_ns: i96 = std.time.ns_per_day;

/// The entries this process has read. A last use is only known to the day, and
/// a day's work can fill the cache, so pruning keeps these to the end: they
/// include the embedder's own scripts, which every process reads at its start.
/// When the list is full the first entries stay in it.
const UsedEntries = struct {
    /// The first eight bytes of their digests; zero is free.
    keys: [64]std.atomic.Value(u64) = @splat(.init(0)),

    fn keyOf(digest: *const Digest) u64 {
        return std.mem.readInt(u64, digest[0..8], .big);
    }

    fn add(self: *UsedEntries, key: u64) void {
        if (key == 0) return;
        for (&self.keys) |*slot| {
            const taken = slot.load(.monotonic);
            if (taken == key) return;
            if (taken != 0) continue;
            const winner = slot.cmpxchgStrong(0, key, .monotonic, .monotonic) orelse return;
            if (winner == key) return;
        }
    }

    fn has(self: *const UsedEntries, key: u64) bool {
        if (key == 0) return false;
        for (&self.keys) |*slot| if (slot.load(.monotonic) == key) return true;
        return false;
    }
};
var used_entries: UsedEntries = .{};

/// `<dir>/<digest>-<executable's identity>.zjsast`, both in hex. Without the
/// identity, two binaries running the same scripts would replace each other's
/// entries at every start.
fn entryPath(buf: []u8, dir: []const u8, digest: *const Digest, executable: u64) ?[]const u8 {
    if (executable == 0) return null;
    const hex = std.fmt.bytesToHex(digest.*, .lower);
    return std.fmt.bufPrint(buf, "{s}/{s}-{x:0>16}" ++ extension, .{ dir, &hex, executable }) catch null;
}

/// The identity in an entry's file name; null for a name of another form, as
/// engines before format 3 gave.
fn nameExecutable(name: []const u8) ?u64 {
    if (name.len != digest_digits + 1 + identity_digits + extension.len or name[digest_digits] != '-') return null;
    return std.fmt.parseInt(u64, name[digest_digits + 1 ..][0..identity_digits], 16) catch null;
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
    if (T == ast.FunctionBody) return "B";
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
    const identity = identityOf(io, path_buf[0..len]) catch return 0;
    executable_identity.store(identity, .release);
    return identity;
}

/// The identity of the binary at `path` now. `Gone` when there is none.
fn identityOf(io: std.Io, path: []const u8) error{ Gone, Unknown }!u64 {
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch |err| return switch (err) {
        error.FileNotFound, error.NotDir => error.Gone,
        else => error.Unknown,
    };
    var hasher = std.hash.Wyhash.init(0x6578_6563_7574_6162);
    hasher.update(path);
    hasher.update(std.mem.asBytes(&stat.size));
    const mtime: i128 = stat.mtime.nanoseconds;
    hasher.update(std.mem.asBytes(&mtime));
    const inode: u64 = @intCast(stat.inode);
    hasher.update(std.mem.asBytes(&inode));
    return hasher.final() | 1;
}

// ---- encoding ---------------------------------------------------------------

const EncodeError = error{
    OutOfMemory,
    TooDeep,
    /// Two pointers to one node. The parser makes trees; a script that breaks
    /// this is not cached.
    Shared,
};

/// The names of `ast.BodyNames`, gathered while a body is encoded.
const NameSet = struct {
    /// Whether an `identifier` node has the name.
    names: std.StringArrayHashMapUnmanaged(bool) = .empty,
    calls_eval: bool = false,
    has_debugger: bool = false,
    has_with: bool = false,

    fn add(self: *NameSet, gpa: std.mem.Allocator, name: []const u8, referenced: bool) error{OutOfMemory}!void {
        if (name.len == 0) return;
        const entry = try self.names.getOrPut(gpa, name);
        entry.value_ptr.* = referenced or (entry.found_existing and entry.value_ptr.*);
    }

    fn note(self: *NameSet, gpa: std.mem.Allocator, node: *const Node) error{OutOfMemory}!void {
        switch (node.*) {
            .identifier => |name| try self.add(gpa, name, true),
            .var_decl => |declaration| try self.add(gpa, declaration.name, false),
            .function, .func_decl => |function| try self.add(gpa, function.name, false),
            .class_expr => |class| try self.add(gpa, class.name, false),
            .call => |call| if (!call.optional and call.callee.* == .identifier and std.mem.eql(u8, call.callee.identifier, "eval")) {
                self.calls_eval = true;
            },
            .debugger_stmt => self.has_debugger = true,
            .with_stmt => self.has_with = true,
            else => {},
        }
    }

    fn addAll(self: *NameSet, gpa: std.mem.Allocator, inner: *const NameSet) error{OutOfMemory}!void {
        for (inner.names.keys(), inner.names.values()) |name, referenced| try self.add(gpa, name, referenced);
        self.calls_eval = self.calls_eval or inner.calls_eval;
        self.has_debugger = self.has_debugger or inner.has_debugger;
        self.has_with = self.has_with or inner.has_with;
    }
};

const has_location: u8 = 1;
const body_inline: u8 = 0;
const body_deferred: u8 = 1;

const Encoder = struct {
    out: std.ArrayListUnmanaged(u8) = .empty,
    gpa: std.mem.Allocator,
    source: []const u8,
    visited: std.AutoHashMapUnmanaged(usize, void) = .empty,
    locations: std.AutoHashMapUnmanaged(usize, StatementLocation) = .empty,
    /// Of the innermost body being encoded.
    names: ?*NameSet = null,
    stack_floor: usize,

    fn deinit(self: *Encoder) void {
        self.out.deinit(self.gpa);
        self.visited.deinit(self.gpa);
        self.locations.deinit(self.gpa);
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
        if (T == ast.FunctionBody) return self.body(item);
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

    fn pointer(self: *Encoder, comptime Child: type, target: *const Child) EncodeError!void {
        _ = comptime pointeeIndex(Child);
        if (stack_scan.stackAddress() <= self.stack_floor) return error.TooDeep;
        if ((try self.visited.getOrPut(self.gpa, @intFromPtr(target))).found_existing) return error.Shared;
        if (Child == Node) {
            if (self.names) |names| try names.note(self.gpa, target);
            if (self.locations.get(@intFromPtr(target))) |entry| {
                try self.out.append(self.gpa, has_location);
                try self.value(parser_mod.SourceLocation, entry.location);
                try self.value(bool, entry.debugger_statement);
            } else try self.out.append(self.gpa, 0);
        }
        try self.value(Child, target.*);
    }

    /// `body_inline` and the tree, or `body_deferred`, the byte lengths of the
    /// tree and of its names, the tree, and its names (see `Decoder.body`).
    fn body(self: *Encoder, item: ast.FunctionBody) EncodeError!void {
        const outer = self.names;
        var names: NameSet = .{};
        defer names.names.deinit(self.gpa);
        self.names = &names;
        defer self.names = outer;
        const at = self.out.items.len;
        try self.out.appendNTimes(self.gpa, body_inline, 1 + 2 * @sizeOf(u32));
        const start = self.out.items.len;
        try self.pointer(Node, item.parsed());
        if (outer) |set| try set.addAll(self.gpa, &names);
        const tree_len = self.out.items.len - start;
        if (tree_len < min_deferred_body) {
            std.mem.copyForwards(u8, self.out.items[at + 1 ..][0..tree_len], self.out.items[start..]);
            self.out.shrinkRetainingCapacity(at + 1 + tree_len);
            return;
        }
        const names_start = self.out.items.len;
        const flags = @as(u8, @intFromBool(names.calls_eval)) | @as(u8, @intFromBool(names.has_debugger)) << 1 | @as(u8, @intFromBool(names.has_with)) << 2;
        try self.out.append(self.gpa, flags);
        var referenced: usize = 0;
        for (names.names.values()) |is_referenced| referenced += @intFromBool(is_referenced);
        try self.varint(referenced);
        try self.varint(names.names.count() - referenced);
        for ([_]bool{ true, false }) |wanted| {
            for (names.names.keys(), names.names.values()) |name, is_referenced|
                if (is_referenced == wanted) try self.bodyName(name);
        }
        self.out.items[at] = body_deferred;
        const tree_field = std.math.cast(u32, tree_len) orelse return error.TooDeep;
        const names_field = std.math.cast(u32, self.out.items.len - names_start) orelse return error.TooDeep;
        std.mem.writeInt(u32, self.out.items[at + 1 ..][0..4], tree_field, .little);
        std.mem.writeInt(u32, self.out.items[at + 5 ..][0..4], names_field, .little);
    }

    /// The form `ast.BodyNames.readName` reads.
    fn bodyName(self: *Encoder, name: []const u8) EncodeError!void {
        const base = @intFromPtr(self.source.ptr);
        const at = @intFromPtr(name.ptr);
        if (at >= base and at + name.len <= base + self.source.len) {
            try self.varint(name.len * 2);
            try self.varint(at - base);
        } else {
            try self.varint(name.len * 2 + 1);
            try self.out.appendSlice(self.gpa, name);
        }
    }
};

/// Serialize `parsed` for `source`. Null when the tree nests too deeply for
/// the encoder's native stack; such a script simply is not cached.
pub fn encode(gpa: std.mem.Allocator, io: std.Io, source: []const u8, digest: *const Digest, parsed: Parsed) error{OutOfMemory}!?[]u8 {
    const executable = executableIdentity(io);
    if (executable == 0) return null;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = path_buf[0 .. std.process.executablePath(io, &path_buf) catch return null];
    const prefix = @sizeOf(Header) + source.len;
    const entry = (try encodePayload(gpa, source, parsed, prefix, path)) orelse return null;
    const payload = entry[prefix .. entry.len - path.len];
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
        .path_len = path.len,
    };
    @memcpy(entry[0..@sizeOf(Header)], std.mem.asBytes(&header));
    @memcpy(entry[@sizeOf(Header)..][0..source.len], source);
    return entry;
}

/// The payload for `parsed`, after `prefix` bytes left to the caller and before
/// `tail`. The same source gives the same payload: `Script.rebuildPayload`
/// depends on it.
fn encodePayload(gpa: std.mem.Allocator, source: []const u8, parsed: Parsed, prefix: usize, tail: []const u8) error{OutOfMemory}!?[]u8 {
    var encoder = Encoder{ .gpa = gpa, .source = source, .stack_floor = stack_scan.nestingStackFloor() };
    defer encoder.deinit();
    encodeParts(&encoder, parsed, prefix, tail) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TooDeep, error.Shared => return null,
    };
    return try encoder.out.toOwnedSlice(gpa);
}

fn encodeParts(encoder: *Encoder, parsed: Parsed, prefix: usize, tail: []const u8) EncodeError!void {
    // A payload takes about a fifth more bytes than its text. Growing to that
    // step by step would hold two copies of a large one at every step.
    try encoder.out.ensureTotalCapacityPrecise(encoder.gpa, prefix +| tail.len +| encoder.source.len +| encoder.source.len / 4 +| 64);
    try encoder.out.appendNTimes(encoder.gpa, 0, prefix);
    // A location whose node the parser dropped names nothing that can run.
    try encoder.locations.ensureTotalCapacity(encoder.gpa, std.math.cast(u32, parsed.statement_locations.len) orelse return error.TooDeep);
    for (parsed.statement_locations) |entry| encoder.locations.putAssumeCapacity(@intFromPtr(entry.node), entry);
    try encoder.value(bool, parsed.strict);
    try encoder.pointer(Node, parsed.program);
    try encoder.out.appendSlice(encoder.gpa, tail);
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

const DecodeError = error{ OutOfMemory, Corrupt, TooDeep };

const Decoder = struct {
    bytes: []const u8,
    pos: usize = 0,
    /// Locked by the caller, unless no one else knows it yet.
    script: *Script,
    locations: std.ArrayListUnmanaged(StatementLocation) = .empty,
    stack_floor: usize,

    fn minEncodedBytes(comptime T: type) usize {
        if (T == ast.RuntimeSlot) return 0;
        if (T == ast.FunctionBody) return 1;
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
                const source = self.script.source;
                if (offset > source.len or len > source.len - offset) return error.Corrupt;
                return source[offset..][0..len];
            },
            1 => {
                const len = try self.length();
                defer self.pos += len;
                return try self.script.arena.dupe(u8, self.bytes[self.pos..][0..len]);
            },
            2 => return "",
            else => return error.Corrupt,
        }
    }

    fn value(self: *Decoder, comptime T: type) DecodeError!T {
        if (T == ast.RuntimeSlot) return .{};
        if (T == ast.FunctionBody) return self.body();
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
                    try self.count(len);
                    if (len == 0) return &.{};
                    const items = try self.script.arena.alloc(info.child, len);
                    for (items) |*item| item.* = try self.value(info.child);
                    return items;
                },
                else => @compileError("script cache: unsupported pointer"),
            },
            else => @compileError("script cache: unsupported type " ++ @typeName(T)),
        }
    }

    /// Bound what an entry can make the engine allocate.
    fn count(self: *Decoder, objects: usize) DecodeError!void {
        if (objects > self.script.objects_left) return error.Corrupt;
        self.script.objects_left -= objects;
    }

    fn pointer(self: *Decoder, comptime Ptr: type, comptime Child: type) DecodeError!Ptr {
        _ = comptime pointeeIndex(Child);
        if (stack_scan.stackAddress() <= self.stack_floor) return error.TooDeep;
        try self.count(1);
        const target = try self.script.arena.create(Child);
        if (Child == Node) switch (try self.byte()) {
            0 => {},
            has_location => try self.locations.append(self.script.gpa, .{
                .node = target,
                .location = try self.value(parser_mod.SourceLocation),
                .debugger_statement = try self.value(bool),
            }),
            else => return error.Corrupt,
        };
        target.* = try self.value(Child);
        return target;
    }

    fn body(self: *Decoder) DecodeError!ast.FunctionBody {
        switch (try self.byte()) {
            body_inline => return .of(try self.pointer(*Node, Node)),
            body_deferred => {},
            else => return error.Corrupt,
        }
        if (self.bytes.len - self.pos < 2 * @sizeOf(u32)) return error.Corrupt;
        const len: usize = std.mem.readInt(u32, self.bytes[self.pos..][0..4], .little);
        const names_len: usize = std.mem.readInt(u32, self.bytes[self.pos + 4 ..][0..4], .little);
        self.pos += 2 * @sizeOf(u32);
        const offset = self.pos;
        if (len > self.bytes.len - offset or names_len > self.bytes.len - offset - len) return error.Corrupt;
        self.pos = offset + len + names_len;
        const script = self.script;
        try self.count(1);
        const names = try bodyNames(script, self.bytes[offset + len ..][0..names_len]);
        const record = try script.arena.create(Body);
        record.* = .{
            .unread = .{ .read = Body.read, .names = names },
            .script = script,
            .offset = offset,
            .len = len,
            .next = script.bodies,
        };
        script.bodies = record;
        return .deferred(&record.unread);
    }

    /// Checked here once, and copied, so that asking for names cannot fail.
    fn bodyNames(script: *Script, bytes: []const u8) DecodeError!ast.BodyNames {
        if (bytes.len == 0 or bytes[0] >= 1 << 3) return error.Corrupt;
        var pos: usize = 1;
        const referenced = std.math.cast(u32, ast.BodyNames.readNumber(bytes, &pos) orelse return error.Corrupt) orelse return error.Corrupt;
        const declared = std.math.cast(u32, ast.BodyNames.readNumber(bytes, &pos) orelse return error.Corrupt) orelse return error.Corrupt;
        const start = pos;
        for (0..std.math.add(u32, referenced, declared) catch return error.Corrupt) |_|
            _ = ast.BodyNames.readName(script.source, bytes, &pos) orelse return error.Corrupt;
        if (pos != bytes.len) return error.Corrupt;
        return .{
            .source = script.source,
            .encoded = if (script.in_memory) bytes[start..] else try script.arena.dupe(u8, bytes[start..]),
            .referenced = referenced,
            .declared = declared,
            .calls_eval = bytes[0] & 1 != 0,
            .has_debugger = bytes[0] & 2 != 0,
            .has_with = bytes[0] & 4 != 0,
        };
    }
};

/// Rebuild the tree stored in `entry` for `source`, allocating it in `arena`.
/// Null when the entry does not match this source, engine and executable, or
/// fails any structural check. The tree refers to `entry`, for its bodies and
/// for the source's text, so the entry must outlive it; `source` need not.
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
        source.len > entry.len - @sizeOf(Header) or
        header.path_len > entry.len - @sizeOf(Header) - source.len or
        header.payload_len != entry.len - @sizeOf(Header) - source.len - header.path_len)
        return null;
    const text = entry[@sizeOf(Header)..][0..source.len];
    if (!std.mem.eql(u8, text, source)) return null;
    const payload = entry[@sizeOf(Header) + source.len ..][0..@intCast(header.payload_len)];
    if (std.hash.Wyhash.hash(type_fingerprint, payload) != header.payload_checksum) return null;
    const script = try arena.create(Script);
    script.* = .{ .arena = arena, .gpa = gpa, .source = text, .payload = payload, .objects_left = policy.max_objects };
    var decoder = Decoder{ .bytes = payload, .script = script, .stack_floor = stack_scan.nestingStackFloor() };
    defer decoder.locations.deinit(gpa);
    const parsed = decodeParts(&decoder) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Corrupt, error.TooDeep => return null,
    };
    if (decoder.pos != payload.len or parsed.program.* != .program) return null;
    return parsed;
}

fn decodeParts(decoder: *Decoder) DecodeError!Parsed {
    const strict = try decoder.value(bool);
    const program = try decoder.pointer(*Node, Node);
    const locations = try decoder.script.arena.dupe(StatementLocation, decoder.locations.items);
    return .{ .program = program, .statement_locations = locations, .strict = strict, .script = decoder.script };
}

// ---- in memory --------------------------------------------------------------

/// `source` and the encoded tree of `parsed`, in one allocation of `gpa`: a
/// form some twenty times smaller than the tree, for code that a process keeps
/// but mostly never calls. Null for a tree the encoding cannot describe.
pub fn condense(gpa: std.mem.Allocator, source: []const u8, parsed: Parsed) error{OutOfMemory}!?[]u8 {
    const entry = (try encodePayload(gpa, source, parsed, source.len, "")) orelse return null;
    @memcpy(entry[0..source.len], source);
    return entry;
}

/// The tree of a `condense`d script, with its function bodies unread. It refers
/// to `entry`, which must outlive it. `arena` must be safe to use from every
/// thread that may call the script's functions.
pub fn expand(arena: std.mem.Allocator, gpa: std.mem.Allocator, entry: []const u8, source_len: usize) error{OutOfMemory}!?Parsed {
    const script = try arena.create(Script);
    script.* = .{
        .arena = arena,
        .gpa = gpa,
        .source = entry[0..source_len],
        .payload = entry[source_len..],
        .objects_left = std.math.maxInt(usize),
        .in_memory = true,
    };
    var decoder = Decoder{ .bytes = script.payload, .script = script, .stack_floor = stack_scan.nestingStackFloor() };
    defer decoder.locations.deinit(gpa);
    return decodeParts(&decoder) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Corrupt, error.TooDeep => return null,
    };
}

// ---- files ------------------------------------------------------------------

/// A cached tree, and the entry it refers to.
pub const Loaded = struct {
    parsed: Parsed,
    entry: Entry,
};

/// An entry's bytes, mapped where the system can, so that processes running
/// the same script share them.
pub const Entry = struct {
    bytes: []align(std.heap.page_size_min) const u8,

    const maps = builtin.link_libc and switch (builtin.os.tag) {
        .windows, .wasi, .emscripten, .freestanding => false,
        else => true,
    };

    fn open(gpa: std.mem.Allocator, io: std.Io, path: []const u8, max_bytes: usize) error{OutOfMemory}!?Entry {
        if (!maps) {
            const bytes = std.Io.Dir.cwd().readFileAllocOptions(io, path, gpa, .limited(max_bytes), .fromByteUnits(std.heap.page_size_min), null) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return null,
            };
            return .{ .bytes = bytes };
        }
        const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return null;
        defer file.close(io);
        const stat = file.stat(io) catch return null;
        const size = std.math.cast(usize, stat.size) orelse return null;
        if (stat.kind != .file or size == 0 or size > max_bytes) return null;
        const bytes = std.posix.mmap(null, size, .{ .READ = true }, .{ .TYPE = .PRIVATE }, file.handle, 0) catch return null;
        noteUse(io, file, stat);
        return .{ .bytes = bytes };
    }

    /// Without the right to write, or with two processes here at once, the time
    /// is an old one or either's; both only affect what is evicted first. A time
    /// in the future is corrected, or its entry would outlive all others.
    fn noteUse(io: std.Io, file: std.Io.File, stat: std.Io.File.Stat) void {
        const age = std.Io.Timestamp.now(io, .real).nanoseconds -| stat.mtime.nanoseconds;
        if (age < use_granularity_ns and age > -use_granularity_ns) return;
        file.setTimestamps(io, .{ .modify_timestamp = .now }) catch {};
    }

    pub fn close(self: Entry, gpa: std.mem.Allocator) void {
        if (maps) std.posix.munmap(self.bytes) else gpa.free(self.bytes);
    }
};

/// The cached tree for `source` in `dir`, or null. An entry that exists but
/// does not match is deleted so the caller's fresh parse can replace it. The
/// caller closes the returned entry once nothing can reach the tree.
pub fn load(arena: std.mem.Allocator, gpa: std.mem.Allocator, io: std.Io, dir: []const u8, source: []const u8, digest: *const Digest) error{OutOfMemory}!?Loaded {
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
) error{OutOfMemory}!?Loaded {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = entryPath(&path_buf, dir, digest, executableIdentity(io)) orelse return null;
    const entry = (try Entry.open(gpa, io, path, policy.max_entry_bytes)) orelse return null;
    errdefer entry.close(gpa);
    if (try decodeWithPolicy(arena, gpa, io, source, digest, entry.bytes, policy)) |parsed| {
        used_entries.add(UsedEntries.keyOf(digest));
        return .{ .parsed = parsed, .entry = entry };
    }
    entry.close(gpa);
    std.Io.Dir.cwd().deleteFile(io, path) catch {};
    return null;
}

/// Whether the binary that wrote the entry `name` has been removed or replaced
/// since, so that nothing can use the entry again. False in doubt.
fn binaryIsGone(io: std.Io, handle: std.Io.Dir, name: []const u8, executable: u64) bool {
    const file = handle.openFile(io, name, .{}) catch return false;
    defer file.close(io);
    var header: Header = undefined;
    if ((file.readPositionalAll(io, std.mem.asBytes(&header), 0) catch return false) != @sizeOf(Header)) return false;
    if (!std.mem.eql(u8, &header.magic, &magic) or header.format_version != format_version) return false;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (header.executable != executable or header.path_len == 0 or header.path_len > path_buf.len) return false;
    const path = path_buf[0..@intCast(header.path_len)];
    const offset = @sizeOf(Header) +| header.source_len +| header.payload_len;
    const stat = file.stat(io) catch return false;
    if (stat.size != offset +| header.path_len) return false;
    if ((file.readPositionalAll(io, path, offset) catch return false) != path.len) return false;
    if (std.mem.indexOfScalar(u8, path, 0) != null) return false;
    const identity = identityOf(io, path) catch |err| return err == error.Gone;
    return identity != executable;
}

/// Remove `.zjsast` files from `dir` until their number and size fit `policy`
/// (#480 / #492 / #1246), and `.tmp` files left behind by a writer that died.
/// Entries of binaries that are gone go first, as each upgrade leaves some;
/// those this process uses go last; the order within each is that of last use.
pub fn pruneDirectory(gpa: std.mem.Allocator, io: std.Io, dir: []const u8, policy: CachePolicy) error{OutOfMemory}!PruneReport {
    var report = PruneReport{};
    var handle = std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch return report;
    defer handle.close(io);

    const File = struct {
        name: []u8,
        size: u64,
        mtime_ns: i128,
        gone: bool = false,
        used: bool = false,
    };
    var entries: std.ArrayListUnmanaged(File) = .empty;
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

    // One look per binary, and only now that something has to go.
    const own = executableIdentity(io);
    var binaries: std.AutoHashMapUnmanaged(u64, bool) = .empty;
    defer binaries.deinit(gpa);
    for (entries.items) |*entry| {
        const executable = nameExecutable(entry.name) orelse {
            entry.gone = true;
            continue;
        };
        if (executable == own) {
            const key = std.fmt.parseInt(u64, entry.name[0..16], 16) catch 0;
            entry.used = used_entries.has(key);
            continue;
        }
        const known = try binaries.getOrPut(gpa, executable);
        if (!known.found_existing) known.value_ptr.* = binaryIsGone(io, handle, entry.name, executable);
        entry.gone = known.value_ptr.*;
    }

    // Tie-broken by filename for determinism.
    const Sort = struct {
        fn lessThan(_: void, a: File, b: File) bool {
            if (a.gone != b.gone) return a.gone;
            if (a.used != b.used) return b.used;
            if (a.mtime_ns != b.mtime_ns) return a.mtime_ns < b.mtime_ns;
            return std.mem.order(u8, a.name, b.name) == .lt;
        }
    };
    std.mem.sort(File, entries.items, {}, Sort.lessThan);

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

/// Store the tree for `source` in `dir`, and tell whether that succeeded: a
/// failure of any kind leaves no entry behind.
pub fn store(gpa: std.mem.Allocator, io: std.Io, dir: []const u8, source: []const u8, digest: *const Digest, parsed: Parsed) bool {
    return storeWithPolicy(gpa, io, dir, source, digest, parsed, default_policy);
}

pub fn storeWithPolicy(
    gpa: std.mem.Allocator,
    io: std.Io,
    dir: []const u8,
    source: []const u8,
    digest: *const Digest,
    parsed: Parsed,
    policy: CachePolicy,
) bool {
    const encoded = (encode(gpa, io, source, digest, parsed) catch return false) orelse return false;
    defer gpa.free(encoded);
    if (encoded.len > policy.max_entry_bytes) return false;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = entryPath(&path_buf, dir, digest, executableIdentity(io)) orelse return false;
    var nonce: [8]u8 = undefined;
    io.random(&nonce);
    var temp_buf: [std.fs.max_path_bytes]u8 = undefined;
    const temp = std.fmt.bufPrint(&temp_buf, "{s}.{s}.tmp", .{ path, &std.fmt.bytesToHex(nonce, .lower) }) catch return false;
    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(io, dir) catch {};
    cwd.writeFile(io, .{ .sub_path = temp, .data = encoded }) catch {
        cwd.deleteFile(io, temp) catch {};
        return false;
    };
    cwd.rename(temp, cwd, path, io) catch {
        cwd.deleteFile(io, temp) catch {};
        return false;
    };
    if (policy.max_entries != 0 or policy.max_total_bytes != 0) {
        _ = pruneDirectory(gpa, io, dir, policy) catch {};
    }
    return true;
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
    // The two top-level statements; the body's own two come when it is read.
    try std.testing.expectEqual(4, parsed.statement_locations.len);
    try std.testing.expectEqual(2, decoded.statement_locations.len);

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
    @memcpy(std.mem.asBytes(&hdr), flipped[0..@sizeOf(Header)]);
    flipped[flipped.len - @as(usize, @intCast(hdr.path_len)) - 1] ^= 0x01;
    try std.testing.expect((try decode(dec_arena.allocator(), alloc, io, source, &digest, flipped)) == null);

    // Tight max_entry_bytes / max_objects policy fails closed!
    try std.testing.expect((try decodeWithPolicy(dec_arena.allocator(), alloc, io, source, &digest, bytes1, .{ .max_entry_bytes = 32 })) == null);
    try std.testing.expect((try decodeWithPolicy(dec_arena.allocator(), alloc, io, source, &digest, bytes1, .{ .max_objects = 1 })) == null);

    // An entry whose source text differs from the script's is not that
    // script's entry, whatever its digest says.
    const wrong_source = try alloc.dupe(u8, bytes1);
    defer alloc.free(wrong_source);
    wrong_source[@sizeOf(Header)] ^= 0x01;
    try std.testing.expect((try decode(dec_arena.allocator(), alloc, io, source, &digest, wrong_source)) == null);

    // Payloads with a valid checksum but no valid tree. The format has no
    // references, so none of them can name an object still being decoded.
    const bad_payloads = [_][]const u8{
        &.{}, // nothing
        &.{2}, // strict is neither true nor false
        &.{ 0, 2 }, // unknown node prefix
        &.{ 0, 0, 0xff }, // unfinished tag
        &.{ 0, has_location, 0xff, 0xff }, // unfinished location
        &.{ 0, 0, @intFromEnum(std.meta.Tag(Node).program), 0xff, 0xff, 0x03 }, // more statements than bytes
        &.{ 0, 0, @intFromEnum(std.meta.Tag(Node).program), 0, 0 }, // trailing byte
        &.{ 0, 0, @intFromEnum(std.meta.Tag(Node).debugger_stmt) }, // not a program
    };
    for (bad_payloads) |payload| {
        const entry = try testSignedEntry(alloc, io, source, &digest, payload);
        defer alloc.free(entry);
        try std.testing.expect((try decode(dec_arena.allocator(), alloc, io, source, &digest, entry)) == null);
    }
}

fn testSignedEntry(alloc: std.mem.Allocator, io: std.Io, source: []const u8, digest: *const Digest, payload: []const u8) ![]u8 {
    const header = Header{
        .magic = magic,
        .format_version = format_version,
        .reserved = 0,
        .fingerprint = type_fingerprint,
        .executable = executableIdentity(io),
        .source_len = source.len,
        .source_digest = digest.*,
        .payload_len = payload.len,
        .payload_checksum = std.hash.Wyhash.hash(type_fingerprint, payload),
        .path_len = 0,
    };
    return std.mem.concat(alloc, u8, &.{ std.mem.asBytes(&header), source, payload });
}

const TestEntry = struct {
    source: []const u8,
    digest: Digest,
    bytes: []u8,

    fn init(alloc: std.mem.Allocator, io: std.Io, source: []const u8) !TestEntry {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        var parser = try parser_mod.Parser.init(arena.allocator(), source);
        const program = try parser.parseProgram();
        const digest = digestSource(source);
        const bytes = (try encode(alloc, io, source, &digest, .{
            .program = program,
            .statement_locations = parser.statement_locations.items,
            .strict = parser.strict,
        })) orelse return error.TestUnexpectedResult;
        return .{ .source = source, .digest = digest, .bytes = bytes };
    }

    fn header(self: TestEntry) Header {
        var result: Header = undefined;
        @memcpy(std.mem.asBytes(&result), self.bytes[0..@sizeOf(Header)]);
        return result;
    }

    fn payload(self: TestEntry) []const u8 {
        return self.bytes[@sizeOf(Header) + self.source.len ..][0..@intCast(self.header().payload_len)];
    }
};

const test_nested_source =
    \\function outer(first, { second } = {}) {
    \\  var declaredOnly; let used = first + second;
    \\  function inner() { return used + "0123456789012345678901234567890123456789".length + String(first); }
    \\  class Inner { method() { return super.toString() + inner() + used + first + second; } }
    \\  return function named() { with (first) { eval("used"); } debugger; return new Inner().method(); };
    \\}
    \\function small() { return 1; }
    \\const plain = (value) => { const doubled = value * 2; return [doubled, value, `${doubled}`, small()].join(value); };
;

test "script_cache: a body stays unread until its first use and tells its names" {
    const alloc = std.testing.allocator;
    const io = @import("engine_io.zig").get();
    const entry = try TestEntry.init(alloc, io, test_nested_source);
    defer alloc.free(entry.bytes);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const parsed = (try decode(arena.allocator(), alloc, io, entry.source, &entry.digest, entry.bytes)) orelse return error.TestUnexpectedResult;
    const script = parsed.script.?;

    const outer = parsed.program.program[0].func_decl;
    const names = &outer.body.unread().?.names;
    for ([_][]const u8{ "first", "second", "used", "inner", "Inner", "named", "declaredOnly", "eval", "String" }) |name|
        try std.testing.expect(names.mentions(name));
    // (A method's function node carries the method's name, so "method" counts.)
    for ([_][]const u8{ "outer", "small", "plain", "length", "use", "" }) |name|
        try std.testing.expect(!names.mentions(name));
    var identifiers = names.identifiers();
    while (identifiers.next()) |name| try std.testing.expect(!std.mem.eql(u8, name, "declaredOnly"));
    try std.testing.expect(names.calls_eval and names.has_debugger and names.has_with);

    // A body shorter than its record is read with its function.
    try std.testing.expect(parsed.program.program[1].func_decl.body.unread() == null);
    const plain = parsed.program.program[2].var_decl.init.?.function;
    try std.testing.expect(!plain.body.unread().?.names.calls_eval);

    // Reading gives the parser's tree once, whoever asks, and reports the
    // statements of that body only.
    const Seen = struct {
        count: usize = 0,
        fn register(owner: *anyopaque, locations: []const StatementLocation) error{OutOfMemory}!void {
            const self: *@This() = @ptrCast(@alignCast(owner));
            self.count += locations.len;
        }
    };
    var seen: Seen = .{};
    script.setSink(.{ .owner = &seen, .register = Seen.register });
    const tree = try outer.body.node();
    try std.testing.expectEqual(tree, try outer.body.node());
    try std.testing.expect(outer.body.unread() == null);
    try std.testing.expectEqual(tree, outer.body.parsed());
    const after_outer = seen.count;
    try std.testing.expect(after_outer != 0);

    // Everything read, the statements add up to those of a parse.
    try script.readAll();
    try std.testing.expect(script.bodies == null);
    var fresh = try parser_mod.Parser.init(arena.allocator(), entry.source);
    _ = try fresh.parseProgram();
    try std.testing.expect(seen.count > after_outer);
    try std.testing.expectEqual(fresh.statement_locations.items.len, seen.count + parsed.statement_locations.len);
}

test "script_cache: a payload that stops decoding after its checksum is rebuilt from the source" {
    const alloc = std.testing.allocator;
    const io = @import("engine_io.zig").get();
    const entry = try TestEntry.init(alloc, io, test_nested_source);
    defer alloc.free(entry.bytes);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const parsed = (try decode(arena.allocator(), alloc, io, entry.source, &entry.digest, entry.bytes)) orelse return error.TestUnexpectedResult;
    const script = parsed.script.?;
    const damaged = try alloc.alloc(u8, script.payload.len);
    defer alloc.free(damaged);
    @memset(damaged, 0xff);
    script.payload = damaged;
    try script.readAll();
    try std.testing.expect(script.payload.ptr != damaged.ptr);
    try std.testing.expectEqualSlices(u8, entry.payload(), script.payload);
}

test "script_cache: no single damaged byte with a matching checksum escapes the structural checks" {
    const alloc = std.testing.allocator;
    const io = @import("engine_io.zig").get();
    const entry = try TestEntry.init(alloc, io, test_nested_source);
    defer alloc.free(entry.bytes);
    const payload = try alloc.dupe(u8, entry.payload());
    defer alloc.free(payload);
    for (payload) |*byte| {
        const original = byte.*;
        defer byte.* = original;
        for ([_]u8{ 0x01, 0x80, 0xff }) |flip| {
            byte.* = original ^ flip;
            const signed = try testSignedEntry(alloc, io, entry.source, &entry.digest, payload);
            defer alloc.free(signed);
            var arena = std.heap.ArenaAllocator.init(alloc);
            defer arena.deinit();
            // A miss, or a tree every part of which can be read: a body that
            // does not decode is rebuilt from the source.
            const parsed = (try decode(arena.allocator(), alloc, io, entry.source, &entry.digest, signed)) orelse continue;
            parsed.script.?.readAll() catch |err| try std.testing.expectEqual(error.OutOfMemory, err);
        }
    }
}

test "script_cache: bounded CachePolicy evicts the least recently used entries and removes orphan .tmp files (#480 / #492 / #1246)" {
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
        try std.testing.expect(storeWithPolicy(alloc, io, dir, src, &d, .{
            .program = prog,
            .statement_locations = p.statement_locations.items,
            .strict = p.strict,
        }, policy));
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

/// A cache directory of its own for one test.
const TestDirectory = struct {
    buffer: [128]u8 = undefined,
    len: usize = 0,

    fn create(self: *TestDirectory, io: std.Io) !void {
        var nonce: [8]u8 = undefined;
        io.random(&nonce);
        self.len = (try std.fmt.bufPrint(&self.buffer, "/tmp/zig_js_scache_{s}", .{&std.fmt.bytesToHex(nonce, .lower)})).len;
        try std.Io.Dir.cwd().createDirPath(io, self.path());
    }

    fn remove(self: *TestDirectory, io: std.Io) void {
        std.Io.Dir.cwd().deleteTree(io, self.path()) catch {};
    }

    fn path(self: *const TestDirectory) []const u8 {
        return self.buffer[0..self.len];
    }

    /// Write an entry for `source` as the binary at `binary` with identity
    /// `executable` would, last used `age_ns` ago.
    fn put(self: *const TestDirectory, alloc: std.mem.Allocator, io: std.Io, source: []const u8, binary: []const u8, executable: u64, age_ns: i96) !void {
        const entry = try TestEntry.init(alloc, io, source);
        defer alloc.free(entry.bytes);
        var header = entry.header();
        header.executable = executable;
        header.path_len = binary.len;
        const bytes = try std.mem.concat(alloc, u8, &.{ std.mem.asBytes(&header), source, entry.payload(), binary });
        defer alloc.free(bytes);
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const name = entryPath(&buf, self.path(), &entry.digest, executable).?;
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = name, .data = bytes });
        try self.age(io, source, executable, age_ns);
    }

    fn age(self: *const TestDirectory, io: std.Io, source: []const u8, executable: u64, age_ns: i96) !void {
        const digest = digestSource(source);
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const file = try std.Io.Dir.cwd().openFile(io, entryPath(&buf, self.path(), &digest, executable).?, .{ .mode = .read_write });
        defer file.close(io);
        const now = std.Io.Timestamp.now(io, .real).nanoseconds;
        try file.setTimestamps(io, .{
            .modify_timestamp = .{ .new = .{ .nanoseconds = now - age_ns } },
        });
    }

    /// How long ago the entry was last used, or null without one.
    fn ageOf(self: *const TestDirectory, io: std.Io, source: []const u8, executable: u64) ?i96 {
        const digest = digestSource(source);
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const stat = std.Io.Dir.cwd().statFile(io, entryPath(&buf, self.path(), &digest, executable).?, .{}) catch return null;
        return std.Io.Timestamp.now(io, .real).nanoseconds - stat.mtime.nanoseconds;
    }

    fn has(self: *const TestDirectory, io: std.Io, source: []const u8, executable: u64) bool {
        return self.ageOf(io, source, executable) != null;
    }
};

test "script_cache: binaries keep their entries apart, and those of a binary that is gone go first" {
    const alloc = std.testing.allocator;
    const io = @import("engine_io.zig").get();
    const day = std.time.ns_per_day;
    var dir: TestDirectory = .{};
    try dir.create(io);
    defer dir.remove(io);

    const own = executableIdentity(io);
    var own_buf: [std.fs.max_path_bytes]u8 = undefined;
    const own_path = own_buf[0..try std.process.executablePath(io, &own_buf)];
    var other_buf: [256]u8 = undefined;
    const other_path = try std.fmt.bufPrint(&other_buf, "{s}/other-binary", .{dir.path()});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = other_path, .data = "one build" });
    const other = try identityOf(io, other_path);
    const removed: u64 = 0x1234_5678_9abc_def1;

    const shared = "const shared = 1; shared;";
    const second = "const second = 2; second;";
    try dir.put(alloc, io, shared, own_path, own, 3 * day);
    try dir.put(alloc, io, shared, other_path, other, 2 * day);
    try dir.put(alloc, io, shared, "/nonexistent/zig-js/binary", removed, 1 * day);
    try dir.put(alloc, io, second, "/nonexistent/zig-js/binary", removed, 0);
    // What an engine before format 3 left.
    var old_buf: [256]u8 = undefined;
    const old_name = try std.fmt.bufPrint(&old_buf, "{s}/00112233445566778899aabbccddeeff" ++ extension, .{dir.path()});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = old_name, .data = "an entry of format 2" });

    // The entry of this binary is this binary's.
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const digest = digestSource(shared);
    const loaded = (try load(arena.allocator(), alloc, io, dir.path(), shared, &digest)) orelse return error.TestUnexpectedResult;
    loaded.entry.close(alloc);

    // Nothing goes while there is room, whoever wrote it.
    var report = try pruneDirectory(alloc, io, dir.path(), .{ .max_entries = 5 });
    try std.testing.expectEqual(@as(usize, 0), report.evicted_entries);
    // The newest entries are those of the removed binary, and they go first.
    report = try pruneDirectory(alloc, io, dir.path(), .{ .max_entries = 2 });
    try std.testing.expectEqual(@as(usize, 3), report.evicted_entries);
    try std.testing.expect(dir.has(io, shared, own) and dir.has(io, shared, other));
    try std.testing.expect(!dir.has(io, shared, removed) and !dir.has(io, second, removed));

    // A binary replaced by another build is gone too.
    try dir.age(io, shared, own, 3 * day);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = other_path, .data = "another build at the same place" });
    report = try pruneDirectory(alloc, io, dir.path(), .{ .max_entries = 1 });
    try std.testing.expect(dir.has(io, shared, own) and !dir.has(io, shared, other));
}

test "script_cache: a read keeps an entry's time of last use to the day" {
    if (!Entry.maps) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = @import("engine_io.zig").get();
    const day = std.time.ns_per_day;
    const hour = std.time.ns_per_hour;
    var dir: TestDirectory = .{};
    try dir.create(io);
    defer dir.remove(io);
    const own = executableIdentity(io);

    const source = "const used = 1; used;";
    const digest = digestSource(source);
    try dir.put(alloc, io, source, "", own, 0);
    const Case = struct { age: i96, least: i96, most: i96 };
    for ([_]Case{
        // Recent: not written again.
        .{ .age = 20 * hour, .least = 19 * hour, .most = 21 * hour },
        .{ .age = 25 * hour, .least = -hour, .most = hour },
        .{ .age = 300 * day, .least = -hour, .most = hour },
        // A clock that was ahead.
        .{ .age = -300 * day, .least = -hour, .most = hour },
    }) |case| {
        try dir.age(io, source, own, case.age);
        for (0..2) |_| {
            var arena = std.heap.ArenaAllocator.init(alloc);
            defer arena.deinit();
            const loaded = (try load(arena.allocator(), alloc, io, dir.path(), source, &digest)) orelse return error.TestUnexpectedResult;
            loaded.entry.close(alloc);
        }
        const age = dir.ageOf(io, source, own).?;
        try std.testing.expect(age >= case.least and age <= case.most);
    }

    // Nothing in a read-only folder keeps an old entry from being used.
    try dir.age(io, source, own, 300 * day);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = std.Io.Dir.cwd();
    try cwd.setFilePermissions(io, entryPath(&buf, dir.path(), &digest, own).?, .fromMode(0o444), .{});
    try cwd.setFilePermissions(io, dir.path(), .fromMode(0o555), .{});
    defer cwd.setFilePermissions(io, dir.path(), .fromMode(0o755), .{}) catch {};
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const loaded = (try load(arena.allocator(), alloc, io, dir.path(), source, &digest)) orelse return error.TestUnexpectedResult;
    loaded.entry.close(alloc);
}

test "script_cache: a runtime script's entry survives many other scripts" {
    const alloc = std.testing.allocator;
    const io = @import("engine_io.zig").get();
    const hour = std.time.ns_per_hour;
    var dir: TestDirectory = .{};
    try dir.create(io);
    defer dir.remove(io);
    const own = executableIdentity(io);
    // What other tests read must not take the places.
    used_entries = .{};
    defer used_entries = .{};
    const policy = CachePolicy{ .max_entries = 8 };

    const runtime = "const runtime = 'read at every start'; runtime;";
    const idle = "const idle = 'not read by this process'; idle;";
    const digest = digestSource(runtime);
    try dir.put(alloc, io, runtime, "", own, 20 * hour);
    try dir.put(alloc, io, idle, "", own, 10 * hour);

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    {
        const loaded = (try loadWithPolicy(arena.allocator(), alloc, io, dir.path(), runtime, &digest, policy)) orelse return error.TestUnexpectedResult;
        loaded.entry.close(alloc);
    }
    for (0..40) |index| {
        const source = try std.fmt.allocPrint(arena.allocator(), "const other = {d}; other;", .{index});
        var parser = try parser_mod.Parser.init(arena.allocator(), source);
        defer parser.deinit();
        const program = try parser.parseProgram();
        try std.testing.expect(storeWithPolicy(alloc, io, dir.path(), source, &digestSource(source), .{
            .program = program,
            .statement_locations = parser.statement_locations.items,
            .strict = parser.strict,
        }, policy));
    }
    try std.testing.expect(dir.has(io, runtime, own));
    try std.testing.expect(!dir.has(io, idle, own));
    const report = try pruneDirectory(alloc, io, dir.path(), policy);
    try std.testing.expectEqual(@as(usize, 8), report.entries_after);
    // The limits hold for it as well.
    _ = try pruneDirectory(alloc, io, dir.path(), .{ .max_total_bytes = 1 });
    try std.testing.expect(!dir.has(io, runtime, own));
}

test "script_cache: the list of used entries keeps the first ones" {
    var used: UsedEntries = .{};
    for (1..200) |key| {
        used.add(key);
        used.add(1);
    }
    try std.testing.expect(!used.has(0));
    for (1..200) |key| try std.testing.expectEqual(key <= used.keys.len, used.has(key));
}
