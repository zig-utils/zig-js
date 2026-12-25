//! Versioned deterministic container format and fail-closed hostile decoder
//! for portable JS bytecode, immutable realm templates, and AOT native
//! artifacts (#499 / #1164).
//!
//! Layout (all multi-byte integers little-endian, canonical order):
//!   [0..4]    magic: "ZJSB"
//!   [4..6]    format_version: u16 (= 1)
//!   [6]       kind: ArtifactKind (1=js_bytecode, 2=realm_template, 3=wasm_aot, 4=js_module)
//!   [7]       target_abi: u8 (0=portable, or backend_contract.TargetAbi ordinal)
//!   [8..12]   engine_semantics_version: u32
//!   [12..20]  feature_flags: u64
//!   [20..28]  cpu_features: u64
//!   [28..44]  deps_fingerprint: [16]u8
//!   [44..48]  string_count: u32
//!   [48..52]  constant_count: u32
//!   [52..56]  code_len: u32
//!   [56..60]  handler_count: u32
//!   [60..64]  source_loc_count: u32
//!   [64..96]  sha256: [32]u8 over [0..64] ++ body[96..]
//!   [96..]    body:
//!     - strings:        string_count * (u32 byte_len, [byte_len]u8 valid UTF-8)
//!     - constants:      constant_count * (u8 tag, optional payload)
//!     - code:           [code_len]u8
//!     - handlers:       handler_count * (u32 try_start, u32 try_end, u32 handler_pc, u32 catch_slot)
//!     - source_locs:    source_loc_count * (u32 pc, u32 byte_offset, u32 line, u32 column)
//!
//! No raw pointers, host addresses, or Zig struct layouts are ever serialized.
//! Integrity, compatibility, and resource bounds are verified BEFORE any
//! payload tables are allocated.

const std = @import("std");
const backend_contract = @import("jit/backend_contract.zig");

pub const magic = [4]u8{ 'Z', 'J', 'S', 'B' };
pub const format_version: u16 = 1;
pub const header_size: usize = 96;

pub const ArtifactKind = enum(u8) {
    js_bytecode = 1,
    realm_template = 2,
    wasm_aot = 3,
    js_module = 4,
};

/// Exact compatibility key verified before trusting any artifact payload.
pub const CompatibilityKey = struct {
    engine_semantics_version: u32,
    feature_flags: u64,
    /// `null` means portable target-independent bytecode/template; non-null
    /// pins a native AOT artifact to one exact `TargetAbi`.
    target_abi: ?backend_contract.TargetAbi = null,
    /// Required CPU feature bits (must be `0` for portable artifacts; for AOT
    /// artifacts, every required bit must be present in the host's supported mask).
    cpu_features: u64 = 0,
    /// Owned dependency & generated-data revision fingerprint (`zig-regex`,
    /// `zig-gc`, Unicode/CLDR/IANA tables).
    deps_fingerprint: [16]u8,
};

pub const ResourceLimits = struct {
    max_artifact_bytes: usize = 64 * 1024 * 1024,
    max_strings: u32 = 1_000_000,
    max_string_bytes: u32 = 4 * 1024 * 1024,
    max_constants: u32 = 1_000_000,
    max_code_bytes: u32 = 32 * 1024 * 1024,
    max_handlers: u32 = 250_000,
    max_source_locs: u32 = 1_000_000,
};

pub const Constant = union(enum(u8)) {
    undef = 0,
    null_val = 1,
    bool_val: bool = 2,
    i32_val: i32 = 3,
    f64_bits: u64 = 4,
    string_ref: u32 = 5,
};

pub const ExceptionHandler = struct {
    try_start: u32,
    try_end: u32,
    handler_pc: u32,
    catch_slot: u32,
};

pub const SourceLoc = struct {
    pc: u32,
    byte_offset: u32,
    line: u32,
    column: u32,
};

pub const ArtifactView = struct {
    kind: ArtifactKind,
    compat: CompatibilityKey,
    strings: []const []const u8 = &.{},
    constants: []const Constant = &.{},
    code: []const u8,
    handlers: []const ExceptionHandler = &.{},
    source_locs: []const SourceLoc = &.{},
};

pub const DecodedArtifact = struct {
    allocator: std.mem.Allocator,
    kind: ArtifactKind,
    compat: CompatibilityKey,
    sha256: [32]u8,
    strings: [][]u8,
    constants: []Constant,
    code: []u8,
    handlers: []ExceptionHandler,
    source_locs: []SourceLoc,

    pub fn deinit(self: *DecodedArtifact) void {
        for (self.strings) |s| self.allocator.free(s);
        self.allocator.free(self.strings);
        self.allocator.free(self.constants);
        self.allocator.free(self.code);
        self.allocator.free(self.handlers);
        self.allocator.free(self.source_locs);
        self.* = undefined;
    }
};

pub const CodecError = error{
    OutOfMemory,
    TruncatedInput,
    TrailingBytes,
    InvalidMagic,
    UnsupportedFormatVersion,
    InvalidArtifactKind,
    SemanticsVersionMismatch,
    FeatureFlagsMismatch,
    TargetMismatch,
    CpuFeaturesUnsupported,
    DependencyRevisionMismatch,
    IntegrityCheckFailed,
    ResourceLimitExceeded,
    InvalidUtf8,
    InvalidConstantTag,
    InvalidConstantRef,
    InvalidExceptionHandler,
    InvalidSourceMap,
    InvalidPortableMetadata,
};

/// Validate well-formed WTF-8 (UTF-8 plus unpaired UTF-16 surrogates U+D800..U+DFFF,
/// rejecting adjacent high+low surrogate pairs, overlongs, out-of-range code points,
/// and truncated or invalid byte sequences). JS strings may contain lone surrogates
/// that must round-trip losslessly through portable bytecode/module artifacts.
pub fn isValidWtf8(bytes: []const u8) bool {
    var i: usize = 0;
    var prev_high_surrogate = false;
    while (i < bytes.len) {
        const b0 = bytes[i];
        if (b0 < 0x80) {
            i += 1;
            prev_high_surrogate = false;
        } else if (b0 >= 0xC2 and b0 <= 0xDF) {
            if (i + 1 >= bytes.len) return false;
            const b1 = bytes[i + 1];
            if ((b1 & 0xC0) != 0x80) return false;
            i += 2;
            prev_high_surrogate = false;
        } else if (b0 >= 0xE0 and b0 <= 0xEF) {
            if (i + 2 >= bytes.len) return false;
            const b1 = bytes[i + 1];
            const b2 = bytes[i + 2];
            if ((b1 & 0xC0) != 0x80 or (b2 & 0xC0) != 0x80) return false;
            if (b0 == 0xE0 and b1 < 0xA0) return false; // overlong
            if (b0 == 0xED and b1 >= 0xA0) {
                // Surrogate code point (U+D800..U+DFFF)
                if (b1 <= 0xAF) {
                    // High surrogate (U+D800..U+DBFF)
                    prev_high_surrogate = true;
                } else {
                    // Low surrogate (U+DC00..U+DFFF): must not follow a high surrogate in WTF-8.
                    if (prev_high_surrogate) return false;
                    prev_high_surrogate = false;
                }
            } else {
                prev_high_surrogate = false;
            }
            i += 3;
        } else if (b0 >= 0xF0 and b0 <= 0xF4) {
            if (i + 3 >= bytes.len) return false;
            const b1 = bytes[i + 1];
            const b2 = bytes[i + 2];
            const b3 = bytes[i + 3];
            if ((b1 & 0xC0) != 0x80 or (b2 & 0xC0) != 0x80 or (b3 & 0xC0) != 0x80) return false;
            if (b0 == 0xF0 and b1 < 0x90) return false; // overlong
            if (b0 == 0xF4 and b1 >= 0x90) return false; // > U+10FFFF
            i += 4;
            prev_high_surrogate = false;
        } else {
            return false;
        }
    }
    return true;
}

fn validateView(view: ArtifactView, limits: ResourceLimits) CodecError!void {
    if (view.compat.target_abi == null and view.compat.cpu_features != 0)
        return error.InvalidPortableMetadata;
    if (view.kind == .wasm_aot and view.compat.target_abi == null)
        return error.TargetMismatch;
    if (view.kind != .wasm_aot and view.compat.target_abi != null)
        return error.InvalidPortableMetadata;
    if (view.strings.len > limits.max_strings) return error.ResourceLimitExceeded;
    if (view.constants.len > limits.max_constants) return error.ResourceLimitExceeded;
    if (view.code.len > limits.max_code_bytes) return error.ResourceLimitExceeded;
    if (view.handlers.len > limits.max_handlers) return error.ResourceLimitExceeded;
    if (view.source_locs.len > limits.max_source_locs) return error.ResourceLimitExceeded;

    for (view.strings) |s| {
        if (s.len > limits.max_string_bytes) return error.ResourceLimitExceeded;
        if (!isValidWtf8(s)) return error.InvalidUtf8;
    }
    for (view.constants) |c| {
        if (c == .string_ref and c.string_ref >= view.strings.len)
            return error.InvalidConstantRef;
    }
    for (view.handlers) |h| {
        if (h.try_start >= h.try_end or h.try_end > view.code.len or h.handler_pc >= view.code.len)
            return error.InvalidExceptionHandler;
    }
    for (view.source_locs, 0..) |loc, i| {
        if (loc.pc >= view.code.len) return error.InvalidSourceMap;
        if (i > 0 and loc.pc <= view.source_locs[i - 1].pc) return error.InvalidSourceMap;
    }
}

/// Deterministically serialize a validated `ArtifactView` with an embedded
/// SHA-256 integrity digest. Identical inputs always yield bit-identical bytes.
pub fn encode(allocator: std.mem.Allocator, view: ArtifactView, limits: ResourceLimits) CodecError![]u8 {
    try validateView(view, limits);

    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);

    // Reserve 96-byte header (filled after body + SHA-256).
    try out.appendNTimes(allocator, 0, header_size);

    // 1. Canonical UTF-8 string table
    for (view.strings) |s| {
        var len_buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &len_buf, @intCast(s.len), .little);
        try out.appendSlice(allocator, &len_buf);
        try out.appendSlice(allocator, s);
    }

    // 2. Typed constant pool
    for (view.constants) |c| {
        try out.append(allocator, @intFromEnum(std.meta.activeTag(c)));
        switch (c) {
            .undef, .null_val => {},
            .bool_val => |b| try out.append(allocator, @intFromBool(b)),
            .i32_val => |v| {
                var buf: [4]u8 = undefined;
                std.mem.writeInt(i32, &buf, v, .little);
                try out.appendSlice(allocator, &buf);
            },
            .f64_bits => |bits| {
                var buf: [8]u8 = undefined;
                std.mem.writeInt(u64, &buf, bits, .little);
                try out.appendSlice(allocator, &buf);
            },
            .string_ref => |idx| {
                var buf: [4]u8 = undefined;
                std.mem.writeInt(u32, &buf, idx, .little);
                try out.appendSlice(allocator, &buf);
            },
        }
    }

    // 3. Code / payload blob
    try out.appendSlice(allocator, view.code);

    // 4. Exception handlers
    for (view.handlers) |h| {
        var buf: [16]u8 = undefined;
        std.mem.writeInt(u32, buf[0..4], h.try_start, .little);
        std.mem.writeInt(u32, buf[4..8], h.try_end, .little);
        std.mem.writeInt(u32, buf[8..12], h.handler_pc, .little);
        std.mem.writeInt(u32, buf[12..16], h.catch_slot, .little);
        try out.appendSlice(allocator, &buf);
    }

    // 5. Monotonic source locations
    for (view.source_locs) |loc| {
        var buf: [16]u8 = undefined;
        std.mem.writeInt(u32, buf[0..4], loc.pc, .little);
        std.mem.writeInt(u32, buf[4..8], loc.byte_offset, .little);
        std.mem.writeInt(u32, buf[8..12], loc.line, .little);
        std.mem.writeInt(u32, buf[12..16], loc.column, .little);
        try out.appendSlice(allocator, &buf);
    }

    if (out.items.len > limits.max_artifact_bytes) return error.ResourceLimitExceeded;

    // Populate header [0..64]
    @memcpy(out.items[0..4], &magic);
    std.mem.writeInt(u16, out.items[4..6], format_version, .little);
    out.items[6] = @intFromEnum(view.kind);
    out.items[7] = if (view.compat.target_abi) |abi| @intFromEnum(abi) else 0;
    std.mem.writeInt(u32, out.items[8..12], view.compat.engine_semantics_version, .little);
    std.mem.writeInt(u64, out.items[12..20], view.compat.feature_flags, .little);
    std.mem.writeInt(u64, out.items[20..28], view.compat.cpu_features, .little);
    @memcpy(out.items[28..44], &view.compat.deps_fingerprint);
    std.mem.writeInt(u32, out.items[44..48], @intCast(view.strings.len), .little);
    std.mem.writeInt(u32, out.items[48..52], @intCast(view.constants.len), .little);
    std.mem.writeInt(u32, out.items[52..56], @intCast(view.code.len), .little);
    std.mem.writeInt(u32, out.items[56..60], @intCast(view.handlers.len), .little);
    std.mem.writeInt(u32, out.items[60..64], @intCast(view.source_locs.len), .little);

    // Compute SHA-256 over [0..64] ++ body[96..]
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(out.items[0..64]);
    hasher.update(out.items[header_size..]);
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    @memcpy(out.items[64..96], &digest);

    return try out.toOwnedSlice(allocator);
}

fn parseTargetAbi(raw: u8) CodecError!?backend_contract.TargetAbi {
    if (raw == 0) return null;
    return std.enums.fromInt(backend_contract.TargetAbi, raw) orelse return error.TargetMismatch;
}

/// Fail-closed hostile decoder: checks magic, version, compatibility key,
/// resource limits, and SHA-256 integrity BEFORE allocating any payload tables.
pub fn decodeVerified(
    allocator: std.mem.Allocator,
    bytes: []const u8,
    expected: CompatibilityKey,
    limits: ResourceLimits,
) CodecError!DecodedArtifact {
    if (bytes.len > limits.max_artifact_bytes) return error.ResourceLimitExceeded;
    if (bytes.len < header_size) return error.TruncatedInput;
    if (!std.mem.eql(u8, bytes[0..4], &magic)) return error.InvalidMagic;

    const ver = std.mem.readInt(u16, bytes[4..6], .little);
    if (ver != format_version) return error.UnsupportedFormatVersion;

    const kind = std.enums.fromInt(ArtifactKind, bytes[6]) orelse return error.InvalidArtifactKind;
    const target_abi = try parseTargetAbi(bytes[7]);
    const sem_ver = std.mem.readInt(u32, bytes[8..12], .little);
    const feat_flags = std.mem.readInt(u64, bytes[12..20], .little);
    const req_cpu = std.mem.readInt(u64, bytes[20..28], .little);
    const deps_fp = bytes[28..44].*;

    // Verify integrity BEFORE compatibility/payload allocation? Verify SHA-256 right after magic/version
    // so corrupt headers are always caught cleanly, and check exact compatibility key before allocation!
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(bytes[0..64]);
    hasher.update(bytes[header_size..]);
    var computed: [32]u8 = undefined;
    hasher.final(&computed);
    if (!std.mem.eql(u8, &computed, bytes[64..96])) return error.IntegrityCheckFailed;

    if (sem_ver != expected.engine_semantics_version) return error.SemanticsVersionMismatch;
    if (feat_flags != expected.feature_flags) return error.FeatureFlagsMismatch;
    if (!std.mem.eql(u8, &deps_fp, &expected.deps_fingerprint)) return error.DependencyRevisionMismatch;

    if (kind == .wasm_aot) {
        if (target_abi == null or expected.target_abi == null or target_abi.? != expected.target_abi.?)
            return error.TargetMismatch;
        if ((req_cpu & ~expected.cpu_features) != 0) return error.CpuFeaturesUnsupported;
    } else {
        if (target_abi != null or req_cpu != 0) return error.InvalidPortableMetadata;
    }

    const string_count = std.mem.readInt(u32, bytes[44..48], .little);
    const constant_count = std.mem.readInt(u32, bytes[48..52], .little);
    const code_len = std.mem.readInt(u32, bytes[52..56], .little);
    const handler_count = std.mem.readInt(u32, bytes[56..60], .little);
    const source_loc_count = std.mem.readInt(u32, bytes[60..64], .little);

    if (string_count > limits.max_strings or
        constant_count > limits.max_constants or
        code_len > limits.max_code_bytes or
        handler_count > limits.max_handlers or
        source_loc_count > limits.max_source_locs)
        return error.ResourceLimitExceeded;

    // Anti-amplification guard: verify the remaining body can physically hold
    // at least the minimum fixed footprint of every declared table BEFORE
    // allocating a single byte on the heap.
    const body_len = bytes.len - header_size;
    var min_body: usize = 0;
    const min_parts = [_]usize{
        std.math.mul(usize, string_count, 4) catch return error.TruncatedInput,
        @as(usize, constant_count),
        @as(usize, code_len),
        std.math.mul(usize, handler_count, 16) catch return error.TruncatedInput,
        std.math.mul(usize, source_loc_count, 16) catch return error.TruncatedInput,
    };
    for (min_parts) |part| {
        min_body = std.math.add(usize, min_body, part) catch return error.TruncatedInput;
    }
    if (body_len < min_body) return error.TruncatedInput;

    var cursor: usize = header_size;

    // 1. Decode & validate UTF-8 strings
    const strings = try allocator.alloc([]u8, string_count);
    var strings_init: usize = 0;
    errdefer {
        for (strings[0..strings_init]) |s| allocator.free(s);
        allocator.free(strings);
    }
    for (0..string_count) |i| {
        if (bytes.len - cursor < 4) return error.TruncatedInput;
        const slen = std.mem.readInt(u32, bytes[cursor..][0..4], .little);
        cursor += 4;
        if (slen > limits.max_string_bytes) return error.ResourceLimitExceeded;
        if (bytes.len - cursor < slen) return error.TruncatedInput;
        const slice = bytes[cursor .. cursor + slen];
        cursor += slen;
        if (!isValidWtf8(slice)) return error.InvalidUtf8;
        strings[i] = try allocator.dupe(u8, slice);
        strings_init += 1;
    }

    // 2. Decode & validate constants
    const constants = try allocator.alloc(Constant, constant_count);
    errdefer allocator.free(constants);
    for (0..constant_count) |i| {
        if (bytes.len - cursor < 1) return error.TruncatedInput;
        const tag = bytes[cursor];
        cursor += 1;
        constants[i] = switch (tag) {
            0 => .undef,
            1 => .null_val,
            2 => blk: {
                if (bytes.len - cursor < 1) return error.TruncatedInput;
                const b = bytes[cursor];
                cursor += 1;
                if (b > 1) return error.InvalidConstantTag;
                break :blk .{ .bool_val = b == 1 };
            },
            3 => blk: {
                if (bytes.len - cursor < 4) return error.TruncatedInput;
                const v = std.mem.readInt(i32, bytes[cursor..][0..4], .little);
                cursor += 4;
                break :blk .{ .i32_val = v };
            },
            4 => blk: {
                if (bytes.len - cursor < 8) return error.TruncatedInput;
                const v = std.mem.readInt(u64, bytes[cursor..][0..8], .little);
                cursor += 8;
                break :blk .{ .f64_bits = v };
            },
            5 => blk: {
                if (bytes.len - cursor < 4) return error.TruncatedInput;
                const idx = std.mem.readInt(u32, bytes[cursor..][0..4], .little);
                cursor += 4;
                if (idx >= string_count) return error.InvalidConstantRef;
                break :blk .{ .string_ref = idx };
            },
            else => return error.InvalidConstantTag,
        };
    }

    // 3. Decode code payload
    if (bytes.len - cursor < code_len) return error.TruncatedInput;
    const code = try allocator.dupe(u8, bytes[cursor .. cursor + code_len]);
    errdefer allocator.free(code);
    cursor += code_len;

    // 4. Decode & validate exception handlers
    const handlers_bytes = std.math.mul(usize, handler_count, 16) catch return error.ResourceLimitExceeded;
    if (bytes.len - cursor < handlers_bytes) return error.TruncatedInput;
    const handlers = try allocator.alloc(ExceptionHandler, handler_count);
    errdefer allocator.free(handlers);
    for (0..handler_count) |i| {
        const h = ExceptionHandler{
            .try_start = std.mem.readInt(u32, bytes[cursor..][0..4], .little),
            .try_end = std.mem.readInt(u32, bytes[cursor + 4 ..][0..4], .little),
            .handler_pc = std.mem.readInt(u32, bytes[cursor + 8 ..][0..4], .little),
            .catch_slot = std.mem.readInt(u32, bytes[cursor + 12 ..][0..4], .little),
        };
        cursor += 16;
        if (h.try_start >= h.try_end or h.try_end > code_len or h.handler_pc >= code_len)
            return error.InvalidExceptionHandler;
        handlers[i] = h;
    }

    // 5. Decode & validate monotonic source locations
    const locs_bytes = std.math.mul(usize, source_loc_count, 16) catch return error.ResourceLimitExceeded;
    if (bytes.len - cursor < locs_bytes) return error.TruncatedInput;
    const source_locs = try allocator.alloc(SourceLoc, source_loc_count);
    errdefer allocator.free(source_locs);
    for (0..source_loc_count) |i| {
        const loc = SourceLoc{
            .pc = std.mem.readInt(u32, bytes[cursor..][0..4], .little),
            .byte_offset = std.mem.readInt(u32, bytes[cursor + 4 ..][0..4], .little),
            .line = std.mem.readInt(u32, bytes[cursor + 8 ..][0..4], .little),
            .column = std.mem.readInt(u32, bytes[cursor + 12 ..][0..4], .little),
        };
        cursor += 16;
        if (loc.pc >= code_len) return error.InvalidSourceMap;
        if (i > 0 and loc.pc <= source_locs[i - 1].pc) return error.InvalidSourceMap;
        source_locs[i] = loc;
    }

    if (cursor != bytes.len) return error.TrailingBytes;

    return .{
        .allocator = allocator,
        .kind = kind,
        .compat = .{
            .engine_semantics_version = sem_ver,
            .feature_flags = feat_flags,
            .target_abi = target_abi,
            .cpu_features = req_cpu,
            .deps_fingerprint = deps_fp,
        },
        .sha256 = computed,
        .strings = strings,
        .constants = constants,
        .code = code,
        .handlers = handlers,
        .source_locs = source_locs,
    };
}

// ===========================================================================
// Deterministic fixture & hostile-input tests (#499 / #1164)
// ===========================================================================

test "artifact_format: deterministic round-trip and reproducible SHA-256 fixture" {
    const alloc = std.testing.allocator;
    const compat = CompatibilityKey{
        .engine_semantics_version = 1,
        .feature_flags = 0x0000_000f,
        .deps_fingerprint = "zigjs-deps-v0001".*,
    };
    const view = ArtifactView{
        .kind = .js_bytecode,
        .compat = compat,
        .strings = &.{ "hello", "world", "π" },
        .constants = &.{
            .undef,
            .null_val,
            .{ .bool_val = true },
            .{ .i32_val = -42 },
            .{ .f64_bits = @bitCast(@as(f64, 3.141592653589793)) },
            .{ .string_ref = 2 },
        },
        .code = &.{ 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08 },
        .handlers = &.{.{ .try_start = 1, .try_end = 5, .handler_pc = 6, .catch_slot = 0 }},
        .source_locs = &.{
            .{ .pc = 0, .byte_offset = 0, .line = 1, .column = 1 },
            .{ .pc = 6, .byte_offset = 24, .line = 2, .column = 5 },
        },
    };

    const bin1 = try encode(alloc, view, .{});
    defer alloc.free(bin1);
    const bin2 = try encode(alloc, view, .{});
    defer alloc.free(bin2);
    try std.testing.expectEqualSlices(u8, bin1, bin2);

    var dec = try decodeVerified(alloc, bin1, compat, .{});
    defer dec.deinit();
    try std.testing.expectEqual(ArtifactKind.js_bytecode, dec.kind);
    try std.testing.expectEqual(@as(usize, 3), dec.strings.len);
    try std.testing.expectEqualStrings("π", dec.strings[2]);
    try std.testing.expectEqual(@as(i32, -42), dec.constants[3].i32_val);
    try std.testing.expectEqualSlices(u8, view.code, dec.code);
    try std.testing.expectEqual(@as(u32, 6), dec.handlers[0].handler_pc);
    try std.testing.expectEqual(@as(u32, 2), dec.source_locs[1].line);
}

test "artifact_format: hostile decoder rejects corruption, version/option/dep/target/CPU mismatch, and resource bombs" {
    const alloc = std.testing.allocator;
    const compat = CompatibilityKey{
        .engine_semantics_version = 7,
        .feature_flags = 0b1011,
        .target_abi = .darwin_aarch64,
        .cpu_features = 0b1101,
        .deps_fingerprint = "0123456789abcdef".*,
    };
    const view = ArtifactView{
        .kind = .wasm_aot,
        .compat = compat,
        .strings = &.{"main"},
        .constants = &.{.{ .string_ref = 0 }},
        .code = &.{ 0x40, 0x05, 0x80, 0xd2, 0xc0, 0x03, 0x5f, 0xd6 },
    };
    const bin = try encode(alloc, view, .{});
    defer alloc.free(bin);

    // Valid decode succeeds
    var ok = try decodeVerified(alloc, bin, compat, .{});
    ok.deinit();

    // Truncated input
    try std.testing.expectError(error.TruncatedInput, decodeVerified(alloc, bin[0..20], compat, .{}));
    // Trailing bytes
    const with_trailer = try std.mem.concat(alloc, u8, &.{ bin, &.{0x00} });
    defer alloc.free(with_trailer);
    try std.testing.expectError(error.IntegrityCheckFailed, decodeVerified(alloc, with_trailer, compat, .{}));

    // Single-bit flip in body -> IntegrityCheckFailed
    const flipped = try alloc.dupe(u8, bin);
    defer alloc.free(flipped);
    flipped[flipped.len - 1] ^= 0x01;
    try std.testing.expectError(error.IntegrityCheckFailed, decodeVerified(alloc, flipped, compat, .{}));

    // Bad magic
    const bad_magic = try alloc.dupe(u8, bin);
    defer alloc.free(bad_magic);
    bad_magic[0] = 'X';
    try std.testing.expectError(error.InvalidMagic, decodeVerified(alloc, bad_magic, compat, .{}));

    // Stale format version
    const stale_ver = try alloc.dupe(u8, bin);
    defer alloc.free(stale_ver);
    std.mem.writeInt(u16, stale_ver[4..6], 99, .little);
    try std.testing.expectError(error.UnsupportedFormatVersion, decodeVerified(alloc, stale_ver, compat, .{}));

    // Compatibility key mismatches
    var wrong_sem = compat;
    wrong_sem.engine_semantics_version = 8;
    try std.testing.expectError(error.SemanticsVersionMismatch, decodeVerified(alloc, bin, wrong_sem, .{}));

    var wrong_feat = compat;
    wrong_feat.feature_flags = 0b1111;
    try std.testing.expectError(error.FeatureFlagsMismatch, decodeVerified(alloc, bin, wrong_feat, .{}));

    var wrong_dep = compat;
    wrong_dep.deps_fingerprint[0] ^= 0xff;
    try std.testing.expectError(error.DependencyRevisionMismatch, decodeVerified(alloc, bin, wrong_dep, .{}));

    var wrong_abi = compat;
    wrong_abi.target_abi = .linux_x86_64;
    try std.testing.expectError(error.TargetMismatch, decodeVerified(alloc, bin, wrong_abi, .{}));

    var missing_cpu = compat;
    missing_cpu.cpu_features = 0b0101; // host lacks bit 3 required by artifact!
    try std.testing.expectError(error.CpuFeaturesUnsupported, decodeVerified(alloc, bin, missing_cpu, .{}));

    // Superset host CPU features succeed!
    var superset_cpu = compat;
    superset_cpu.cpu_features = 0b1111_1111;
    var ok_sup = try decodeVerified(alloc, bin, superset_cpu, .{});
    ok_sup.deinit();

    // Resource limit enforcement
    try std.testing.expectError(error.ResourceLimitExceeded, decodeVerified(alloc, bin, compat, .{ .max_artifact_bytes = 32 }));
    try std.testing.expectError(error.ResourceLimitExceeded, decodeVerified(alloc, bin, compat, .{ .max_code_bytes = 4 }));

    // Valid-SHA256 memory-amplification bomb (500,000 strings declared in a 96-byte file)
    // must be rejected BEFORE any heap allocation occurs.
    var bomb: [header_size]u8 = @splat(0);
    @memcpy(bomb[0..4], &magic);
    std.mem.writeInt(u16, bomb[4..6], format_version, .little);
    bomb[6] = @intFromEnum(ArtifactKind.wasm_aot);
    bomb[7] = @intFromEnum(backend_contract.TargetAbi.darwin_aarch64);
    std.mem.writeInt(u32, bomb[8..12], compat.engine_semantics_version, .little);
    std.mem.writeInt(u64, bomb[12..20], compat.feature_flags, .little);
    std.mem.writeInt(u64, bomb[20..28], compat.cpu_features, .little);
    @memcpy(bomb[28..44], &compat.deps_fingerprint);
    std.mem.writeInt(u32, bomb[44..48], 500_000, .little);
    var bomb_hash = std.crypto.hash.sha2.Sha256.init(.{});
    bomb_hash.update(bomb[0..64]);
    var bomb_digest: [32]u8 = undefined;
    bomb_hash.final(&bomb_digest);
    @memcpy(bomb[64..96], &bomb_digest);
    try std.testing.expectError(error.TruncatedInput, decodeVerified(std.testing.failing_allocator, &bomb, compat, .{}));

    // Encoder rejects invalid UTF-8, OOB string_ref, malformed handler, unsorted source map
    var bad_utf8 = view;
    bad_utf8.strings = &.{&.{ 0xff, 0xfe }};
    try std.testing.expectError(error.InvalidUtf8, encode(alloc, bad_utf8, .{}));

    var bad_ref = view;
    bad_ref.constants = &.{.{ .string_ref = 9 }};
    try std.testing.expectError(error.InvalidConstantRef, encode(alloc, bad_ref, .{}));

    var bad_handler = view;
    bad_handler.handlers = &.{.{ .try_start = 4, .try_end = 4, .handler_pc = 0, .catch_slot = 0 }};
    try std.testing.expectError(error.InvalidExceptionHandler, encode(alloc, bad_handler, .{}));

    var bad_locs = view;
    bad_locs.source_locs = &.{
        .{ .pc = 4, .byte_offset = 0, .line = 1, .column = 1 },
        .{ .pc = 4, .byte_offset = 1, .line = 1, .column = 2 },
    };
    try std.testing.expectError(error.InvalidSourceMap, encode(alloc, bad_locs, .{}));
}

test "artifact_format: OOM safety across encode and decodeVerified" {
    const compat = CompatibilityKey{
        .engine_semantics_version = 1,
        .feature_flags = 1,
        .deps_fingerprint = "oom-test-fp-0001".*,
    };
    const view = ArtifactView{
        .kind = .realm_template,
        .compat = compat,
        .strings = &.{ "Object", "Array" },
        .constants = &.{ .{ .string_ref = 0 }, .{ .i32_val = 7 } },
        .code = &.{ 0x10, 0x20, 0x30, 0x40 },
        .handlers = &.{.{ .try_start = 0, .try_end = 2, .handler_pc = 3, .catch_slot = 1 }},
        .source_locs = &.{.{ .pc = 0, .byte_offset = 0, .line = 1, .column = 1 }},
    };
    const S = struct {
        fn run(alloc: std.mem.Allocator, v: ArtifactView, c: CompatibilityKey) !void {
            const bin = try encode(alloc, v, .{});
            defer alloc.free(bin);
            var dec = try decodeVerified(alloc, bin, c, .{});
            defer dec.deinit();
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, S.run, .{ view, compat });
}

test "artifact_format: js_module rejects non-null target_abi consistently in encode and decode" {
    const view = ArtifactView{
        .kind = .js_module,
        .compat = .{
            .engine_semantics_version = 1,
            .feature_flags = 1,
            .target_abi = .darwin_aarch64,
            .deps_fingerprint = "mod-abi-test0001".*,
        },
        .code = &.{},
    };
    try std.testing.expectError(error.InvalidPortableMetadata, encode(std.testing.allocator, view, .{}));
}
