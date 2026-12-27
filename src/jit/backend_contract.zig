//! Versioned backend-neutral native code-generation contract and fail-closed
//! pre-publication artifact verifier (#483 / #501 / #1160).
//!
//! Separates target-independent artifact descriptors (relocations, GC stack
//! maps, PC->source locations, unwind plans, mitigation policies, and
//! deterministic address-independent SHA-256 digests) from ISA-specific
//! encoders (`aarch64.zig`, `x86_64.zig`) and W^X publication
//! (`executable_memory.zig`). Any malformed relocation, map, unwind record,
//! or unsupported mitigation/target combination fails closed BEFORE any W^X
//! mapping is allocated or published.

const std = @import("std");
const builtin = @import("builtin");
const executable_memory = @import("executable_memory.zig");
const observability = @import("native_observability.zig");

pub const contract_version: u16 = 1;

pub const Isa = enum(u8) {
    aarch64 = 1,
    x86_64 = 2,
};

pub const TargetAbi = enum(u8) {
    darwin_aarch64 = 1,
    linux_aarch64 = 2,
    darwin_x86_64 = 3,
    linux_x86_64 = 4,
    windows_x86_64 = 5,
    windows_aarch64 = 6,

    pub fn isa(self: TargetAbi) Isa {
        return switch (self) {
            .darwin_aarch64, .linux_aarch64, .windows_aarch64 => .aarch64,
            .darwin_x86_64, .linux_x86_64, .windows_x86_64 => .x86_64,
        };
    }

    pub fn executableProfile(self: TargetAbi) ?executable_memory.Profile {
        return switch (self) {
            .darwin_aarch64 => executable_memory.profileFor(.macos, .aarch64),
            .linux_aarch64 => executable_memory.profileFor(.linux, .aarch64),
            .darwin_x86_64 => executable_memory.profileFor(.macos, .x86_64),
            .linux_x86_64 => executable_memory.profileFor(.linux, .x86_64),
            .windows_x86_64 => executable_memory.profileFor(.windows, .x86_64),
            .windows_aarch64 => executable_memory.profileFor(.windows, .aarch64),
        };
    }

    pub fn host() ?TargetAbi {
        return switch (builtin.os.tag) {
            .macos => switch (builtin.cpu.arch) {
                .aarch64 => .darwin_aarch64,
                .x86_64 => .darwin_x86_64,
                else => null,
            },
            .linux => switch (builtin.cpu.arch) {
                .aarch64 => .linux_aarch64,
                .x86_64 => .linux_x86_64,
                else => null,
            },
            .windows => switch (builtin.cpu.arch) {
                .x86_64 => .windows_x86_64,
                .aarch64 => .windows_aarch64,
                else => null,
            },
            else => null,
        };
    }
};

/// Control-flow and code-integrity mitigation requirements declared for an
/// artifact. Unsupported combinations fail closed rather than silently
/// stripping protection.
pub const MitigationPolicy = packed struct(u8) {
    aarch64_bti: bool = false,
    aarch64_pac: bool = false,
    x86_cet_ibt: bool = false,
    windows_cfg: bool = false,
    _reserved: u4 = 0,

    pub fn verify(self: MitigationPolicy, abi: TargetAbi) VerificationError!void {
        if (self._reserved != 0) return error.UnsupportedMitigation;
        switch (abi.isa()) {
            .aarch64 => {
                if (self.x86_cet_ibt) return error.UnsupportedMitigation;
                if (self.windows_cfg and abi != .windows_aarch64) return error.UnsupportedMitigation;
            },
            .x86_64 => {
                if (self.aarch64_bti or self.aarch64_pac) return error.UnsupportedMitigation;
                if (self.windows_cfg and abi != .windows_x86_64) return error.UnsupportedMitigation;
            },
        }
    }
};

pub const RelocationKind = enum(u8) {
    aarch64_b26 = 1,
    aarch64_cond19 = 2,
    aarch64_adrp_add = 3,
    x86_64_rel32 = 4,
    x86_64_abs64 = 5,
    data_ptr64 = 6,

    pub fn byteWidth(self: RelocationKind) u32 {
        return switch (self) {
            .aarch64_b26, .aarch64_cond19, .x86_64_rel32 => 4,
            .aarch64_adrp_add, .x86_64_abs64, .data_ptr64 => 8,
        };
    }

    pub fn alignment(self: RelocationKind) u32 {
        return switch (self) {
            .aarch64_b26, .aarch64_cond19, .aarch64_adrp_add => 4,
            .x86_64_rel32, .x86_64_abs64, .data_ptr64 => 1,
        };
    }

    pub fn matchesIsa(self: RelocationKind, isa: Isa) bool {
        return switch (self) {
            .aarch64_b26, .aarch64_cond19, .aarch64_adrp_add => isa == .aarch64,
            .x86_64_rel32, .x86_64_abs64 => isa == .x86_64,
            .data_ptr64 => true,
        };
    }
};

pub const Relocation = struct {
    offset: u32,
    kind: RelocationKind,
    target_id: u32,
    addend: i64 = 0,
};

/// Precise safepoint stack map emitted alongside native code.
pub const StackMap = struct {
    native_offset: u32,
    frame_slots: u16,
    ref_bitmap: u64,
    /// Callee-/caller-saved GPR mask holding live managed roots at this safepoint.
    managed_gpr_mask: u32 = 0,
    /// Number of additional managed spill roots at slot indices >= 64.
    overflow_root_count: u16 = 0,
};

pub const VerificationError = error{
    InvalidContractVersion,
    EmptyCode,
    MisalignedCode,
    UnsupportedMitigation,
    InvalidRelocation,
    OverlappingRelocation,
    InvalidStackMap,
    InvalidPcLocation,
    InvalidInlineFrame,
    InvalidUnwindPlan,
    ProfileMismatch,
};

pub const ArtifactEnvelope = struct {
    version: u16 = contract_version,
    abi: TargetAbi,
    mitigations: MitigationPolicy = .{},
    kind: observability.CodeKind,
    code: []const u8,
    relocations: []const Relocation = &.{},
    stack_maps: []const StackMap = &.{},
    pc_locations: []const observability.PcLocation = &.{},
    inline_frames: []const observability.InlineFrame = &.{},
    unwind: observability.UnwindPlan = .none,

    /// Fail-closed pre-publication structural verifier.
    pub fn verify(self: *const ArtifactEnvelope) VerificationError!void {
        if (self.version != contract_version) return error.InvalidContractVersion;
        if (self.code.len == 0 or self.code.len > std.math.maxInt(u32)) return error.EmptyCode;
        const isa = self.abi.isa();
        if (isa == .aarch64 and (self.code.len % 4) != 0) return error.MisalignedCode;
        try self.mitigations.verify(self.abi);

        // Verify CET / BTI / PAC entry landing pads when required.
        if (self.mitigations.x86_cet_ibt) {
            if (self.code.len < 4 or !std.mem.eql(u8, self.code[0..4], &.{ 0xf3, 0x0f, 0x1e, 0xfa }))
                return error.UnsupportedMitigation;
        }
        if (self.mitigations.aarch64_bti) {
            if (self.code.len < 4) return error.UnsupportedMitigation;
            const insn0 = std.mem.readInt(u32, self.code[0..4], .little);
            // Valid ARMv8.5-BTI landing pads: `bti c`, `bti j`, `bti jc`, `paciasp`, `pacibsp`.
            const valid_bti = insn0 == 0xd503_245f or insn0 == 0xd503_249f or
                insn0 == 0xd503_24df or insn0 == 0xd503_233f or insn0 == 0xd503_237f;
            if (!valid_bti) return error.UnsupportedMitigation;
        }
        if (self.mitigations.aarch64_pac) {
            if (self.code.len < 4) return error.UnsupportedMitigation;
            const insn0 = std.mem.readInt(u32, self.code[0..4], .little);
            const valid_pac = insn0 == 0xd503_233f or insn0 == 0xd503_237f;
            if (!valid_pac) return error.UnsupportedMitigation;
        }

        // Verify relocations: ISA match, alignment, bounds, strictly ascending & non-overlapping.
        var prev_reloc_end: usize = 0;
        for (self.relocations, 0..) |rel, idx| {
            if (!rel.kind.matchesIsa(isa)) return error.InvalidRelocation;
            const align_req = rel.kind.alignment();
            if (align_req > 1 and (rel.offset % align_req) != 0) return error.InvalidRelocation;
            const start: usize = rel.offset;
            const end = std.math.add(usize, start, rel.kind.byteWidth()) catch return error.InvalidRelocation;
            if (end > self.code.len) return error.InvalidRelocation;
            if (idx > 0 and start < prev_reloc_end) return error.OverlappingRelocation;
            prev_reloc_end = end;
        }

        // Verify stack maps: strictly increasing native_offset, within code, ISA-aligned.
        for (self.stack_maps, 0..) |sm, idx| {
            if (sm.native_offset >= self.code.len) return error.InvalidStackMap;
            if (isa == .aarch64 and (sm.native_offset % 4) != 0) return error.InvalidStackMap;
            if (idx > 0 and sm.native_offset <= self.stack_maps[idx - 1].native_offset) return error.InvalidStackMap;
        }

        // Verify inline-frame table: acyclic topological parent order (`parent < idx`).
        for (self.inline_frames, 0..) |frame, idx| {
            if (frame.parent) |parent_idx| {
                if (parent_idx >= idx) return error.InvalidInlineFrame;
            }
        }

        // Verify PC locations: strictly increasing native_offset, within code, ISA-aligned,
        // and any referenced `inline_frame_index` within `self.inline_frames`.
        for (self.pc_locations, 0..) |loc, idx| {
            if (loc.native_offset >= self.code.len) return error.InvalidPcLocation;
            if (isa == .aarch64 and (loc.native_offset % 4) != 0) return error.InvalidPcLocation;
            if (idx > 0 and loc.native_offset <= self.pc_locations[idx - 1].native_offset) return error.InvalidPcLocation;
            if (loc.inline_frame_index) |inline_idx| {
                if (inline_idx >= self.inline_frames.len) return error.InvalidInlineFrame;
            }
        }

        // Verify unwind metadata matches ISA and code bounds.
        switch (self.unwind) {
            .none => {},
            .aarch64_leaf => {
                if (isa != .aarch64) return error.InvalidUnwindPlan;
            },
            .aarch64_frame_pointer => |f| {
                if (isa != .aarch64) return error.InvalidUnwindPlan;
                if (f.epilogue_offset < 8 or (f.epilogue_offset % 4) != 0) return error.InvalidUnwindPlan;
                if (f.epilogue_offset > self.code.len or self.code.len - f.epilogue_offset != 8) return error.InvalidUnwindPlan;
                if (f.saved_gpr_count > 10 or (f.saved_gpr_count % 2) != 0) return error.InvalidUnwindPlan;
                if (f.saved_float_count > 8 or (f.saved_float_count % 2) != 0) return error.InvalidUnwindPlan;
            },
            .x86_64_frame_pointer => |f| {
                if (isa != .x86_64) return error.InvalidUnwindPlan;
                const min_epilogue: u32 = 4 + (if (self.mitigations.x86_cet_ibt) @as(u32, 4) else 0) + @as(u32, f.saved_gpr_count);
                if (f.epilogue_offset < min_epilogue or f.epilogue_offset > self.code.len or self.code.len - f.epilogue_offset != 2)
                    return error.InvalidUnwindPlan;
                if (f.saved_gpr_count > 5) return error.InvalidUnwindPlan;
            },
        }
    }

    /// Deterministic address-independent SHA-256 digest over contract metadata,
    /// code bytes, relocations, stack maps, PC rows, and unwind plan.
    pub fn deterministicDigest(self: *const ArtifactEnvelope) VerificationError![32]u8 {
        try self.verify();
        var hasher = std.crypto.hash.sha2.Sha256.init(.{});
        var hdr: [6]u8 = undefined;
        std.mem.writeInt(u16, hdr[0..2], self.version, .little);
        hdr[2] = @intFromEnum(self.abi);
        hdr[3] = @bitCast(self.mitigations);
        hdr[4] = @intFromEnum(self.kind);
        hdr[5] = @intFromEnum(std.meta.activeTag(self.unwind));
        hasher.update(&hdr);

        var len_buf: [8]u8 = undefined;
        std.mem.writeInt(u64, &len_buf, self.code.len, .little);
        hasher.update(&len_buf);
        hasher.update(self.code);

        std.mem.writeInt(u64, &len_buf, self.relocations.len, .little);
        hasher.update(&len_buf);
        for (self.relocations) |rel| {
            var rbuf: [17]u8 = undefined;
            std.mem.writeInt(u32, rbuf[0..4], rel.offset, .little);
            rbuf[4] = @intFromEnum(rel.kind);
            std.mem.writeInt(u32, rbuf[5..9], rel.target_id, .little);
            std.mem.writeInt(i64, rbuf[9..17], rel.addend, .little);
            hasher.update(&rbuf);
        }

        std.mem.writeInt(u64, &len_buf, self.stack_maps.len, .little);
        hasher.update(&len_buf);
        for (self.stack_maps) |sm| {
            var sbuf: [14]u8 = undefined;
            std.mem.writeInt(u32, sbuf[0..4], sm.native_offset, .little);
            std.mem.writeInt(u16, sbuf[4..6], sm.frame_slots, .little);
            std.mem.writeInt(u64, sbuf[6..14], sm.ref_bitmap, .little);
            hasher.update(&sbuf);
        }

        std.mem.writeInt(u64, &len_buf, self.pc_locations.len, .little);
        hasher.update(&len_buf);
        for (self.pc_locations) |loc| {
            var lbuf: [9]u8 = undefined;
            std.mem.writeInt(u32, lbuf[0..4], loc.native_offset, .little);
            lbuf[4] = @intFromBool(loc.bytecode_offset != null);
            std.mem.writeInt(u32, lbuf[5..9], loc.bytecode_offset orelse 0, .little);
            hasher.update(&lbuf);
            var ibuf: [5]u8 = undefined;
            ibuf[0] = @intFromBool(loc.inline_frame_index != null);
            std.mem.writeInt(u32, ibuf[1..5], loc.inline_frame_index orelse 0, .little);
            hasher.update(&ibuf);
            var srcbuf: [25]u8 = undefined;
            if (loc.source) |src| {
                srcbuf[0] = 1;
                std.mem.writeInt(u64, srcbuf[1..9], @intCast(src.byte_offset), .little);
                std.mem.writeInt(u64, srcbuf[9..17], @intCast(src.line), .little);
                std.mem.writeInt(u64, srcbuf[17..25], @intCast(src.column), .little);
            } else {
                @memset(&srcbuf, 0);
            }
            hasher.update(&srcbuf);
        }

        std.mem.writeInt(u64, &len_buf, self.inline_frames.len, .little);
        hasher.update(&len_buf);
        for (self.inline_frames) |frame| {
            var fbuf: [51]u8 = undefined;
            fbuf[0] = @intFromBool(frame.parent != null);
            std.mem.writeInt(u32, fbuf[1..5], frame.parent orelse 0, .little);
            std.mem.writeInt(u64, fbuf[5..13], frame.script_id, .little);
            fbuf[13] = @intFromBool(frame.bytecode_offset != null);
            std.mem.writeInt(u32, fbuf[14..18], frame.bytecode_offset orelse 0, .little);
            std.mem.writeInt(u64, fbuf[18..26], @intCast(frame.function_identity), .little);
            if (frame.source) |src| {
                fbuf[26] = 1;
                std.mem.writeInt(u64, fbuf[27..35], @intCast(src.byte_offset), .little);
                std.mem.writeInt(u64, fbuf[35..43], @intCast(src.line), .little);
                std.mem.writeInt(u64, fbuf[43..51], @intCast(src.column), .little);
            } else {
                @memset(fbuf[26..51], 0);
            }
            hasher.update(&fbuf);
            std.mem.writeInt(u64, &len_buf, frame.function_name.len, .little);
            hasher.update(&len_buf);
            hasher.update(frame.function_name);
            std.mem.writeInt(u64, &len_buf, frame.source_url.len, .little);
            hasher.update(&len_buf);
            hasher.update(frame.source_url);
        }

        switch (self.unwind) {
            .none, .aarch64_leaf => {},
            .aarch64_frame_pointer => |f| {
                var ubuf: [6]u8 = undefined;
                std.mem.writeInt(u32, ubuf[0..4], f.epilogue_offset, .little);
                ubuf[4] = f.saved_gpr_count;
                ubuf[5] = f.saved_float_count;
                hasher.update(&ubuf);
            },
            .x86_64_frame_pointer => |f| {
                var ubuf: [5]u8 = undefined;
                std.mem.writeInt(u32, ubuf[0..4], f.epilogue_offset, .little);
                ubuf[4] = f.saved_gpr_count;
                hasher.update(&ubuf);
            },
        }

        var out: [32]u8 = undefined;
        hasher.final(&out);
        return out;
    }

    pub const PublishVerifiedError = VerificationError || executable_memory.Memory.InitError || executable_memory.Memory.PublishError;

    /// Verify envelope invariants and host W^X profile match before allocating
    /// and publishing immutable executable memory.
    pub fn publishVerified(self: *const ArtifactEnvelope) PublishVerifiedError!VerifiedArtifact {
        const digest = try self.deterministicDigest();
        const host_abi = TargetAbi.host() orelse return error.UnsupportedTarget;
        if (host_abi != self.abi) return error.ProfileMismatch;
        const expected_profile = self.abi.executableProfile() orelse return error.UnsupportedTarget;
        const host_profile = executable_memory.host_profile orelse return error.UnsupportedTarget;
        if (!std.meta.eql(expected_profile, host_profile)) return error.ProfileMismatch;

        const mem = if (self.abi == .windows_x86_64 and self.unwind == .x86_64_frame_pointer) blk: {
            var unwind_buf: [24]u8 = undefined;
            const ui = (observability.encodeWindowsX64UnwindInfoBuf(&unwind_buf, self.code, self.unwind) catch
                return error.InvalidUnwindPlan) orelse return error.InvalidUnwindPlan;
            break :blk try executable_memory.Memory.initFromBytesWithWindowsUnwind(self.code, unwind_buf[0..ui.len]);
        } else if (self.abi == .windows_aarch64 and (self.unwind == .aarch64_leaf or self.unwind == .aarch64_frame_pointer)) blk: {
            var unwind_buf: [52]u8 = undefined;
            const ui = (observability.encodeWindowsArm64UnwindInfoBuf(&unwind_buf, self.code, self.unwind) catch
                return error.InvalidUnwindPlan) orelse return error.InvalidUnwindPlan;
            break :blk try executable_memory.Memory.initFromBytesWithWindowsUnwind(self.code, unwind_buf[0..ui.len]);
        } else try executable_memory.Memory.initFromBytes(self.code);
        return .{
            .memory = mem,
            .digest = digest,
            .abi = self.abi,
            .kind = self.kind,
            .code_bytes = self.code.len,
            .mapping_bytes = mem.mapping.len,
        };
    }
};

pub const VerifiedArtifact = struct {
    memory: executable_memory.Memory,
    digest: [32]u8,
    abi: TargetAbi,
    kind: observability.CodeKind,
    code_bytes: usize,
    mapping_bytes: usize,

    pub fn deinit(self: *VerifiedArtifact) void {
        self.memory.deinit();
        self.* = undefined;
    }

    pub fn executableBytes(self: *const VerifiedArtifact) []const u8 {
        return self.memory.executableBytes();
    }
};

// ===========================================================================
// Backend contract & fail-closed verifier fixtures (#483 / #1160)
// ===========================================================================

test "backend_contract: deterministic digests and fail-closed validation across AArch64 and x86-64" {
    const aarch64_code = [_]u8{
        0xfd, 0x7b, 0xbf, 0xa9, // stp x29, x30, [sp, #-16]!
        0xfd, 0x03, 0x00, 0x91, // mov x29, sp
        0x40, 0x05, 0x80, 0xd2, // mov x0, #42
        0xfd, 0x7b, 0xc1, 0xa8, // ldp x29, x30, [sp], #16
        0xc0, 0x03, 0x5f, 0xd6, // ret
    };
    const aarch64_env = ArtifactEnvelope{
        .abi = .darwin_aarch64,
        .kind = .wasm_optimizer,
        .code = &aarch64_code,
        .stack_maps = &.{.{ .native_offset = 8, .frame_slots = 4, .ref_bitmap = 0b101 }},
        .pc_locations = &.{.{ .native_offset = 8, .bytecode_offset = 0 }},
        .unwind = .{ .aarch64_frame_pointer = .{ .epilogue_offset = 12 } },
    };
    const d1 = try aarch64_env.deterministicDigest();
    const d2 = try aarch64_env.deterministicDigest();
    try std.testing.expectEqualSlices(u8, &d1, &d2);

    // Valid x86-64 CET artifact with endbr64 landing pad + rel32 relocation
    const x64_code = [_]u8{
        0xf3, 0x0f, 0x1e, 0xfa, // endbr64
        0x55, // push rbp
        0x48, 0x89, 0xe5, // mov rbp, rsp
        0xe8, 0x00, 0x00, 0x00, 0x00, // call rel32 (reloc at 9)
        0x5d, // pop rbp (epilogue at 13)
        0xc3, // ret
    };
    const x64_env = ArtifactEnvelope{
        .abi = .linux_x86_64,
        .mitigations = .{ .x86_cet_ibt = true },
        .kind = .optimizer,
        .code = &x64_code,
        .relocations = &.{.{ .offset = 9, .kind = .x86_64_rel32, .target_id = 7 }},
        .unwind = .{ .x86_64_frame_pointer = .{ .epilogue_offset = 13, .saved_gpr_count = 0 } },
    };
    const dx = try x64_env.deterministicDigest();
    try std.testing.expect(!std.mem.eql(u8, &d1, &dx));

    // Fail-closed: CET required without endbr64 landing pad
    var bad_cet = x64_env;
    bad_cet.code = x64_code[4..];
    bad_cet.relocations = &.{};
    bad_cet.unwind = .{ .x86_64_frame_pointer = .{ .epilogue_offset = 9 } };
    try std.testing.expectError(error.UnsupportedMitigation, bad_cet.verify());

    // Fail-closed: mismatched mitigation (CET on AArch64, BTI on x86-64, CFG on Linux)
    var bad_mit = aarch64_env;
    bad_mit.mitigations = .{ .x86_cet_ibt = true };
    try std.testing.expectError(error.UnsupportedMitigation, bad_mit.verify());
    var bad_cfg = x64_env;
    bad_cfg.mitigations = .{ .x86_cet_ibt = true, .windows_cfg = true };
    try std.testing.expectError(error.UnsupportedMitigation, bad_cfg.verify());

    // Fail-closed: misaligned AArch64 code
    var bad_align = aarch64_env;
    bad_align.code = aarch64_code[0..19];
    bad_align.unwind = .none;
    try std.testing.expectError(error.MisalignedCode, bad_align.verify());

    // Fail-closed: ISA-mismatched relocation, overlapping relocation, OOB relocation
    var bad_reloc_isa = aarch64_env;
    bad_reloc_isa.relocations = &.{.{ .offset = 8, .kind = .x86_64_rel32, .target_id = 1 }};
    try std.testing.expectError(error.InvalidRelocation, bad_reloc_isa.verify());

    var bad_reloc_overlap = x64_env;
    bad_reloc_overlap.relocations = &.{
        .{ .offset = 8, .kind = .x86_64_rel32, .target_id = 1 },
        .{ .offset = 10, .kind = .x86_64_rel32, .target_id = 2 },
    };
    try std.testing.expectError(error.OverlappingRelocation, bad_reloc_overlap.verify());

    // Fail-closed: unsorted stack maps
    var bad_sm = aarch64_env;
    bad_sm.stack_maps = &.{
        .{ .native_offset = 8, .frame_slots = 2, .ref_bitmap = 0 },
        .{ .native_offset = 4, .frame_slots = 2, .ref_bitmap = 0 },
    };
    try std.testing.expectError(error.InvalidStackMap, bad_sm.verify());

    // Fail-closed: invalid unwind epilogue offset
    var bad_unwind = aarch64_env;
    bad_unwind.unwind = .{ .aarch64_frame_pointer = .{ .epilogue_offset = 8 } };
    try std.testing.expectError(error.InvalidUnwindPlan, bad_unwind.verify());
}

test "backend_contract: host W^X publishVerified round-trip and execution" {
    if (TargetAbi.host() != .darwin_aarch64 and TargetAbi.host() != .linux_aarch64) return;
    if (!executable_memory.supported) return;

    const code = [_]u8{
        0x40, 0x05, 0x80, 0xd2, // mov x0, #42
        0xc0, 0x03, 0x5f, 0xd6, // ret
    };
    const env = ArtifactEnvelope{
        .abi = TargetAbi.host().?,
        .kind = .wasm_baseline,
        .code = &code,
        .unwind = .aarch64_leaf,
    };
    var published = try env.publishVerified();
    defer published.deinit();

    try std.testing.expectEqual(@as(usize, 8), published.code_bytes);
    try std.testing.expect(published.mapping_bytes >= 8);
    const fn_ptr: *const fn () callconv(.c) u64 = @ptrCast(@alignCast(published.executableBytes().ptr));
    try std.testing.expectEqual(@as(u64, 42), fn_ptr());

    // Publishing an x86-64 artifact on an AArch64 host must fail closed with ProfileMismatch.
    const x64_env = ArtifactEnvelope{
        .abi = .linux_x86_64,
        .kind = .baseline,
        .code = &.{0xc3},
        .unwind = .none,
    };
    try std.testing.expectError(error.ProfileMismatch, x64_env.publishVerified());
}

test "backend_contract: windows_aarch64 profile, CFG mitigation, and inline-frame verification (#500 / #501 / #1235)" {
    const win_arm_profile = TargetAbi.windows_aarch64.executableProfile().?;
    try win_arm_profile.verify();
    try std.testing.expectEqual(Isa.aarch64, TargetAbi.windows_aarch64.isa());

    const arm_code = [_]u8{
        0x5f, 0x24, 0x03, 0xd5, // bti c
        0xfd, 0x7b, 0xbf, 0xa9, // stp x29, x30, [sp, #-16]!
        0xfd, 0x03, 0x00, 0x91, // mov x29, sp
        0x40, 0x05, 0x80, 0xd2, // mov x0, #42
        0xfd, 0x7b, 0xc1, 0xa8, // ldp x29, x30, [sp], #16
        0xc0, 0x03, 0x5f, 0xd6, // ret
    };
    const frames = [_]observability.InlineFrame{
        .{ .parent = null, .function_name = "mid", .function_identity = 1, .script_id = 1, .source_url = "m.js", .bytecode_offset = 4 },
        .{ .parent = 0, .function_name = "leaf", .function_identity = 2, .script_id = 1, .source_url = "l.js", .bytecode_offset = 0 },
    };
    const env = ArtifactEnvelope{
        .abi = .windows_aarch64,
        .mitigations = .{ .windows_cfg = true, .aarch64_bti = true },
        .kind = .optimizer,
        .code = &arm_code,
        .pc_locations = &.{.{ .native_offset = 12, .bytecode_offset = 12, .inline_frame_index = 1 }},
        .inline_frames = &frames,
        .unwind = .{ .aarch64_frame_pointer = .{ .epilogue_offset = 16 } },
    };
    const d_with_inline = try env.deterministicDigest();

    // Digest must distinguish artifacts with vs without inline frames.
    var no_inline = env;
    no_inline.inline_frames = &.{};
    no_inline.pc_locations = &.{.{ .native_offset = 12, .bytecode_offset = 12 }};
    const d_no_inline = try no_inline.deterministicDigest();
    try std.testing.expect(!std.mem.eql(u8, &d_with_inline, &d_no_inline));

    // CFG must still be rejected on non-Windows AArch64.
    var darwin_cfg = env;
    darwin_cfg.abi = .darwin_aarch64;
    try std.testing.expectError(error.UnsupportedMitigation, darwin_cfg.verify());

    // Fail closed on OOB inline_frame_index or non-topological parent.
    var bad_ref = env;
    bad_ref.pc_locations = &.{.{ .native_offset = 12, .inline_frame_index = 2 }};
    try std.testing.expectError(error.InvalidInlineFrame, bad_ref.verify());

    const bad_frames = [_]observability.InlineFrame{
        .{ .parent = 0, .function_name = "self", .function_identity = 1, .script_id = 1, .source_url = "s.js" },
    };
    var bad_cycle = env;
    bad_cycle.inline_frames = &bad_frames;
    bad_cycle.pc_locations = &.{.{ .native_offset = 12, .inline_frame_index = 0 }};
    try std.testing.expectError(error.InvalidInlineFrame, bad_cycle.verify());
}
