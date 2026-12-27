const std = @import("std");
const builtin = @import("builtin");

pub const CodeKind = enum(u8) { baseline, optimizer, wasm_baseline, wasm_optimizer };

/// Process-wide storage and lifecycle accounting for the opt-in GDB JIT
/// adapter. Lifetime counters are monotonic; live fields return to their prior
/// values after every registered artifact is retired.
pub const GdbJitStats = struct {
    live_registrations: usize,
    live_symfile_bytes: usize,
    live_unwind_bytes: usize,
    registrations: u64,
    unregistrations: u64,
};

/// Exact machine-frame contract emitted with an artifact. The plan describes
/// codegen facts rather than asking a publication backend to recognize opcodes.
pub const UnwindPlan = union(enum(u8)) {
    none,
    aarch64_leaf,
    aarch64_frame_pointer: struct {
        /// Offset of the final `ldp x29, x30, [sp], #16`; the following
        /// instruction is the artifact's sole `ret`.
        epilogue_offset: u32,
        /// Consecutive callee-saved registers starting at x19, pushed in pairs
        /// immediately after the frame record.
        saved_gpr_count: u8 = 0,
        /// Consecutive callee-saved registers starting at d8, pushed in pairs
        /// after the integer pairs.
        saved_float_count: u8 = 0,
    },
    x86_64_frame_pointer: struct {
        /// Offset of the `pop rbp` immediately preceding `ret` (`code.len - epilogue_offset == 2`).
        epilogue_offset: u32,
        /// Count of SysV callee-saved GPRs (`rbx`, `r12..r15`) pushed after `push rbp; mov rbp, rsp`.
        saved_gpr_count: u8 = 0,
    },
};

/// Exact source position attached to one native-PC change row. Lines and
/// columns use the engine's one-based inspector convention.
pub const SourcePosition = struct {
    byte_offset: usize,
    line: usize,
    column: usize,
};

/// One sorted native-PC change row. A null bytecode offset deliberately means
/// that the machine range is artifact plumbing (for example a prologue or
/// epilogue), not that a publisher should infer the nearest JavaScript site.
/// When `inline_frame_index` is non-null, it indexes into `Artifact.inline_frames`
/// naming the innermost inlined logical frame active at this native offset.
pub const PcLocation = struct {
    native_offset: u32,
    bytecode_offset: ?u32 = null,
    source: ?SourcePosition = null,
    inline_frame_index: ?u32 = null,
};

/// One immutable logical frame in an artifact's inlining tree (#501).
/// `parent == null` means the caller is the artifact's root function; otherwise
/// `parent` MUST strictly precede this frame (`parent.? < self_index`) so the
/// chain from innermost to outermost is acyclic in O(depth).
pub const InlineFrame = struct {
    parent: ?u32 = null,
    function_name: []const u8,
    function_identity: usize,
    script_id: u64,
    source_url: []const u8,
    bytecode_offset: ?u32 = null,
    source: ?SourcePosition = null,
};

/// Immutable description of one generated artifact at the instant its native
/// mapping becomes reachable. Publishers must copy every slice they retain.
pub const Artifact = struct {
    kind: CodeKind,
    pc_start: usize,
    code: []const u8,
    symbol_name: []const u8,
    function_name: []const u8,
    function_identity: usize,
    script_id: u64,
    source_url: []const u8,
    source_byte_offset: usize,
    source_line: usize,
    source_column: usize,
    /// Sorted, artifact-relative PC rows. Publishers must copy this slice if
    /// they retain it after `publish_fn` returns.
    pc_locations: []const PcLocation = &.{},
    /// Optional acyclic inline-frame table referenced by `PcLocation.inline_frame_index`.
    inline_frames: []const InlineFrame = &.{},
    unwind: UnwindPlan = .none,
};

/// Caller-owned, non-overlapping storage for allocation-free native-PC lookup.
/// A successful lookup returns slices into these buffers; undersized storage
/// fails closed rather than truncating the identity a crash reporter persists.
pub const SignalSafeBuffers = struct {
    symbol_name: []u8,
    function_name: []u8,
    source_url: []u8,
};

/// Caller-owned snapshot of one inlined logical frame copied while an Owner
/// registry read lease protects the artifact metadata from retirement.
pub const SignalSafeInlineFrame = struct {
    function_name: []const u8,
    function_identity: usize,
    script_id: u64,
    source_url: []const u8,
    bytecode_offset: ?u32,
    source: ?SourcePosition,
};

/// Caller-owned fixed buffers for signal-safe lookup with inline-frame chain.
pub const SignalSafeInlineBuffers = struct {
    base: SignalSafeBuffers,
    frames: []SignalSafeInlineFrame,
    string_pool: []u8,
};

/// Exact root snapshot plus innermost-to-outermost inlined frames active at `pc`.
pub const SignalSafeStackSnapshot = struct {
    snapshot: SignalSafeSnapshot,
    inline_frames: []const SignalSafeInlineFrame,
};

/// Exact immutable artifact/source identity copied while an Owner registry read
/// lease protects the backing metadata from retirement.
pub const SignalSafeSnapshot = struct {
    artifact_id: u64,
    kind: CodeKind,
    pc_start: usize,
    pc_end: usize,
    native_offset: usize,
    retired: bool,
    symbol_name: []const u8,
    function_name: []const u8,
    function_identity: usize,
    script_id: u64,
    source_url: []const u8,
    source_byte_offset: usize,
    source_line: usize,
    source_column: usize,
    bytecode_offset: ?u32,
    source_is_exact: bool,
};

pub const SignalSafeLookupError = error{NativeIdentityBufferTooSmall};
pub const SignalSafeStackLookupError = SignalSafeLookupError || error{MalformedInlineFrameMetadata};

/// Embedded in the artifact-owned metadata allocation. Writers serialize list
/// links, while readers use only lock-free word atomics and immutable fields.
pub const SignalSafeRegistryNode = struct {
    next: std.atomic.Value(usize) = .init(0),
    retired: std.atomic.Value(bool) = .init(false),
    artifact_id: u64,
    artifact: Artifact,
};

pub const SignalSafeRegistry = struct {
    head: std.atomic.Value(usize) = .init(0),
    reader_epoch: std.atomic.Value(usize) = .init(0),
    readers: [2]std.atomic.Value(usize) = .{ .init(0), .init(0) },
    writer_lock: std.atomic.Mutex = .unlocked,

    pub fn register(self: *SignalSafeRegistry, node: *SignalSafeRegistryNode) void {
        while (!self.writer_lock.tryLock()) std.atomic.spinLoopHint();
        defer self.writer_lock.unlock();
        node.next.store(self.head.load(.monotonic), .monotonic);
        self.head.store(@intFromPtr(node), .seq_cst);
    }

    pub fn unregister(self: *SignalSafeRegistry, node: *SignalSafeRegistryNode) void {
        while (!self.writer_lock.tryLock()) std.atomic.spinLoopHint();
        defer self.writer_lock.unlock();
        var previous: ?*SignalSafeRegistryNode = null;
        var address = self.head.load(.monotonic);
        while (address != 0) {
            const current: *SignalSafeRegistryNode = @ptrFromInt(address);
            const next = current.next.load(.monotonic);
            if (current == node) {
                if (previous) |value|
                    value.next.store(next, .seq_cst)
                else
                    self.head.store(next, .seq_cst);
                break;
            }
            previous = current;
            address = next;
        }
        std.debug.assert(address != 0);

        // Flip reader generations after unlinking. Readers that may have seen
        // the removed link entered on `old_epoch` and must drain before the
        // node is retired. A speculative reader that loaded `new_epoch` prior
        // to the previous flip may transiently increment `readers[new_epoch]`
        // before observing the mismatch and backing out (or entering after our
        // unlink), so `readers[new_epoch]` is not asserted to be zero here.
        const old_epoch = self.reader_epoch.load(.seq_cst);
        const new_epoch = old_epoch ^ 1;
        self.reader_epoch.store(new_epoch, .seq_cst);
        while (self.readers[old_epoch].load(.seq_cst) != 0) std.atomic.spinLoopHint();
        node.next.store(0, .monotonic);
    }

    /// Resolve one generated PC without locks, allocation, I/O, or borrowed
    /// return storage. This is suitable for a POSIX signal/crash callback when
    /// the caller supplies preallocated buffers and does only signal-safe work.
    pub fn lookup(
        self: *SignalSafeRegistry,
        pc: usize,
        buffers: SignalSafeBuffers,
    ) SignalSafeLookupError!?SignalSafeSnapshot {
        var empty_frames: [0]SignalSafeInlineFrame = .{};
        var empty_pool: [0]u8 = .{};
        const stack = self.lookupInternal(pc, buffers, &empty_frames, &empty_pool, false) catch |err| switch (err) {
            error.NativeIdentityBufferTooSmall => return error.NativeIdentityBufferTooSmall,
            error.MalformedInlineFrameMetadata => unreachable,
        };
        return if (stack) |s| s.snapshot else null;
    }

    /// Resolve one generated PC together with its innermost-to-outermost inlined
    /// logical frame chain without locks, heap allocation, or borrowed pointers
    /// (#501). Fails closed with `NativeIdentityBufferTooSmall` if any caller
    /// buffer cannot hold the full chain, or `MalformedInlineFrameMetadata` if
    /// an inline-frame index is out of bounds or cyclic.
    pub fn lookupStack(
        self: *SignalSafeRegistry,
        pc: usize,
        buffers: SignalSafeInlineBuffers,
    ) SignalSafeStackLookupError!?SignalSafeStackSnapshot {
        return self.lookupInternal(pc, buffers.base, buffers.frames, buffers.string_pool, true);
    }

    fn lookupInternal(
        self: *SignalSafeRegistry,
        pc: usize,
        buffers: SignalSafeBuffers,
        out_frames: []SignalSafeInlineFrame,
        string_pool: []u8,
        resolve_inline: bool,
    ) SignalSafeStackLookupError!?SignalSafeStackSnapshot {
        var reader_epoch: usize = undefined;
        while (true) {
            const candidate = self.reader_epoch.load(.seq_cst);
            _ = self.readers[candidate].fetchAdd(1, .seq_cst);
            if (self.reader_epoch.load(.seq_cst) == candidate) {
                reader_epoch = candidate;
                break;
            }
            _ = self.readers[candidate].fetchSub(1, .seq_cst);
        }
        defer _ = self.readers[reader_epoch].fetchSub(1, .seq_cst);

        var address = self.head.load(.seq_cst);
        while (address != 0) {
            const node: *const SignalSafeRegistryNode = @ptrFromInt(address);
            const artifact = node.artifact;
            const pc_end = artifact.pc_start + artifact.code.len;
            if (pc >= artifact.pc_start and pc < pc_end) {
                if (buffers.symbol_name.len < artifact.symbol_name.len or
                    buffers.function_name.len < artifact.function_name.len or
                    buffers.source_url.len < artifact.source_url.len)
                    return error.NativeIdentityBufferTooSmall;
                @memcpy(buffers.symbol_name[0..artifact.symbol_name.len], artifact.symbol_name);
                @memcpy(buffers.function_name[0..artifact.function_name.len], artifact.function_name);
                @memcpy(buffers.source_url[0..artifact.source_url.len], artifact.source_url);

                const native_offset = pc - artifact.pc_start;
                var bytecode_offset: ?u32 = null;
                var source_is_exact = false;
                var source_byte_offset = artifact.source_byte_offset;
                var source_line = artifact.source_line;
                var source_column = artifact.source_column;
                var inline_head: ?u32 = null;
                var lo: usize = 0;
                var hi: usize = artifact.pc_locations.len;
                while (lo < hi) {
                    const mid = lo + (hi - lo) / 2;
                    if (artifact.pc_locations[mid].native_offset <= native_offset) {
                        lo = mid + 1;
                    } else {
                        hi = mid;
                    }
                }
                if (lo > 0) {
                    const location = artifact.pc_locations[lo - 1];
                    bytecode_offset = location.bytecode_offset;
                    source_is_exact = location.source != null;
                    inline_head = location.inline_frame_index;
                    if (location.source) |source| {
                        source_byte_offset = source.byte_offset;
                        source_line = source.line;
                        source_column = source.column;
                    }
                }

                var frame_count: usize = 0;
                if (resolve_inline and inline_head != null) {
                    var pool_used: usize = 0;
                    var cur_opt: ?u32 = inline_head;
                    var prev_idx: ?u32 = null;
                    while (cur_opt) |cur_idx| {
                        if (cur_idx >= artifact.inline_frames.len) return error.MalformedInlineFrameMetadata;
                        if (prev_idx) |prev| {
                            // Acyclic topological ordering: every parent must strictly precede its child.
                            if (cur_idx >= prev) return error.MalformedInlineFrameMetadata;
                        }
                        const frame = artifact.inline_frames[cur_idx];
                        if (frame_count >= out_frames.len) return error.NativeIdentityBufferTooSmall;
                        const needed = std.math.add(usize, frame.function_name.len, frame.source_url.len) catch
                            return error.NativeIdentityBufferTooSmall;
                        if (needed > string_pool.len - pool_used) return error.NativeIdentityBufferTooSmall;

                        const fn_dst = string_pool[pool_used .. pool_used + frame.function_name.len];
                        @memcpy(fn_dst, frame.function_name);
                        pool_used += frame.function_name.len;
                        const url_dst = string_pool[pool_used .. pool_used + frame.source_url.len];
                        @memcpy(url_dst, frame.source_url);
                        pool_used += frame.source_url.len;

                        out_frames[frame_count] = .{
                            .function_name = fn_dst,
                            .function_identity = frame.function_identity,
                            .script_id = frame.script_id,
                            .source_url = url_dst,
                            .bytecode_offset = frame.bytecode_offset,
                            .source = frame.source,
                        };
                        frame_count += 1;
                        prev_idx = cur_idx;
                        cur_opt = frame.parent;
                    }
                }

                return .{
                    .snapshot = .{
                        .artifact_id = node.artifact_id,
                        .kind = artifact.kind,
                        .pc_start = artifact.pc_start,
                        .pc_end = pc_end,
                        .native_offset = native_offset,
                        .retired = node.retired.load(.acquire),
                        .symbol_name = buffers.symbol_name[0..artifact.symbol_name.len],
                        .function_name = buffers.function_name[0..artifact.function_name.len],
                        .function_identity = artifact.function_identity,
                        .script_id = artifact.script_id,
                        .source_url = buffers.source_url[0..artifact.source_url.len],
                        .source_byte_offset = source_byte_offset,
                        .source_line = source_line,
                        .source_column = source_column,
                        .bytecode_offset = bytecode_offset,
                        .source_is_exact = source_is_exact,
                    },
                    .inline_frames = out_frames[0..frame_count],
                };
            }
            address = node.next.load(.seq_cst);
        }
        return null;
    }
};

pub const PublishError = std.mem.Allocator.Error || error{
    NativeSymbolObjectTooLarge,
    NativeUnwindInfoTooLarge,
    NativeCodePublicationFailed,
};

/// Embedder-selected external publication backend. Keeping this callback out
/// of the default engine link is important: the standard GDB JIT descriptor is
/// process-global, and an embeddable library must not collide with a host that
/// already owns it. The publisher and its context must outlive every Owner that
/// receives a copy. Callbacks run under the publishing Owner's lock, may run
/// concurrently for different Owners, and must not re-enter an Owner.
pub const Publisher = struct {
    context: ?*anyopaque = null,
    publish_fn: *const fn (
        context: ?*anyopaque,
        allocator: std.mem.Allocator,
        artifact: Artifact,
    ) PublishError!?*anyopaque,
    unpublish_fn: *const fn (context: ?*anyopaque, token: *anyopaque) void,

    pub fn publish(
        self: Publisher,
        allocator: std.mem.Allocator,
        artifact: Artifact,
    ) PublishError!?Publication {
        const token = try self.publish_fn(self.context, allocator, artifact) orelse return null;
        return .{ .publisher = self, .token = token };
    }
};

/// Artifact-owned external publication token. `deinit` is deliberately
/// infallible because executable teardown cannot safely leave a stale PC range
/// registered after the mapping is released.
pub const Publication = struct {
    publisher: Publisher,
    token: *anyopaque,

    pub fn deinit(self: *Publication) void {
        self.publisher.unpublish_fn(self.publisher.context, self.token);
        self.* = undefined;
    }
};

/// Owned 8-byte-aligned DWARF `.eh_frame` (CIE + FDE) buffer shared by both
/// `gdb_jit.zig` (Mach-O/ELF) and `perf_jitdump.zig` (`JIT_CODE_UNWINDING_INFO`).
pub const EhFrame = struct {
    bytes: []align(8) u8,
    fde_offset: usize,

    pub fn fde(self: EhFrame) *const anyopaque {
        return @ptrCast(&self.bytes[self.fde_offset]);
    }
};

fn reserveCfi(storage: []u8, cursor: usize, count: usize) PublishError!void {
    if (cursor > storage.len or count > storage.len - cursor) return error.NativeUnwindInfoTooLarge;
}

fn writeCfiByte(storage: []u8, cursor: *usize, value: u8) PublishError!void {
    try reserveCfi(storage, cursor.*, 1);
    storage[cursor.*] = value;
    cursor.* += 1;
}

fn writeCfiUleb(storage: []u8, cursor: *usize, input: u32) PublishError!void {
    var value = input;
    while (true) {
        var byte: u8 = @intCast(value & 0x7f);
        value >>= 7;
        if (value != 0) byte |= 0x80;
        try writeCfiByte(storage, cursor, byte);
        if (value == 0) return;
    }
}

fn writeCfiAdvance(storage: []u8, cursor: *usize, delta: u32) PublishError!void {
    if (delta <= 0x3f) {
        try writeCfiByte(storage, cursor, 0x40 | @as(u8, @intCast(delta)));
    } else if (delta <= std.math.maxInt(u8)) {
        try writeCfiByte(storage, cursor, 0x02); // DW_CFA_advance_loc1
        try writeCfiByte(storage, cursor, @intCast(delta));
    } else if (delta <= std.math.maxInt(u16)) {
        try writeCfiByte(storage, cursor, 0x03); // DW_CFA_advance_loc2
        try reserveCfi(storage, cursor.*, 2);
        std.mem.writeInt(u16, storage[cursor.*..][0..2], @intCast(delta), .little);
        cursor.* += 2;
    } else {
        try writeCfiByte(storage, cursor, 0x04); // DW_CFA_advance_loc4
        try reserveCfi(storage, cursor.*, 4);
        std.mem.writeInt(u32, storage[cursor.*..][0..4], delta, .little);
        cursor.* += 4;
    }
}

fn writeCfiOffset(storage: []u8, cursor: *usize, register: u8, factor: u8) PublishError!void {
    if (register <= 0x3f) {
        try writeCfiByte(storage, cursor, 0x80 | register); // DW_CFA_offset
    } else {
        try writeCfiByte(storage, cursor, 0x05); // DW_CFA_offset_extended
        try writeCfiUleb(storage, cursor, register);
    }
    try writeCfiUleb(storage, cursor, factor);
}

fn writeCfiSameValue(storage: []u8, cursor: *usize, register: u8) PublishError!void {
    try writeCfiByte(storage, cursor, 0x08); // DW_CFA_same_value
    try writeCfiUleb(storage, cursor, register);
}

fn addUnwindSize(a: usize, b: usize) PublishError!usize {
    return std.math.add(usize, a, b) catch error.NativeUnwindInfoTooLarge;
}

fn alignUnwindSize(value: usize, alignment: usize) PublishError!usize {
    const added = try addUnwindSize(value, alignment - 1);
    return added & ~(alignment - 1);
}

pub const EhFrameFdeEncoding = enum {
    /// `DW_EH_PE_pcrel | DW_EH_PE_absptr` (`0x10`) relative to the in-memory FDE address.
    pcrel,
    /// `DW_EH_PE_absptr` (`0x00`) storing absolute `artifact.pc_start` for file-serialized jitdump FDEs.
    absptr,
};

/// Build canonical DWARF `.eh_frame` CIE + FDE records for `arch` (`aarch64` or
/// `x86_64`) matching `artifact.unwind`. Returns `null` for `UnwindPlan.none`.
pub fn buildEhFrameForArch(
    allocator: std.mem.Allocator,
    arch: std.Target.Cpu.Arch,
    artifact: Artifact,
) PublishError!?EhFrame {
    return buildEhFrameForArchWithEncoding(allocator, arch, artifact, .pcrel);
}

fn aarch64PrologueLandingPad(code: []const u8) struct {
    pad_bytes: u32,
    has_bti: bool,
    has_pac: bool,
} {
    var offset: usize = 0;
    var has_bti = false;
    var has_pac = false;
    if (code.len >= 4) {
        const w0 = std.mem.readInt(u32, code[0..4], .little);
        if (w0 == 0xd503241f or w0 == 0xd503245f or w0 == 0xd503249f or w0 == 0xd50324df) {
            has_bti = true;
            offset += 4;
        }
    }
    if (code.len >= offset + 4) {
        const w = std.mem.readInt(u32, code[offset..][0..4], .little);
        if (w == 0xd503233f or w == 0xd503237f) { // paciasp / pacibsp
            has_pac = true;
            offset += 4;
        }
    }
    return .{
        .pad_bytes = @intCast(offset),
        .has_bti = has_bti,
        .has_pac = has_pac,
    };
}

fn aarch64EpilogueHasAut(code: []const u8, epilogue_offset: usize) bool {
    if (code.len < epilogue_offset + 12) return false;
    const w = std.mem.readInt(u32, code[epilogue_offset + 4 ..][0..4], .little);
    return w == 0xd50323bf or w == 0xd50323ff; // autiasp / autibsp
}

pub fn buildEhFrameForArchWithEncoding(
    allocator: std.mem.Allocator,
    arch: std.Target.Cpu.Arch,
    artifact: Artifact,
    encoding: EhFrameFdeEncoding,
) PublishError!?EhFrame {
    if (artifact.unwind == .none) return null;

    const enc_byte: u8 = switch (encoding) {
        .pcrel => 0x10,
        .absptr => 0x00,
    };
    const aarch64_cie = [_]u8{
        0x10, 0x00, 0x00, 0x00, // record length (16)
        0x00, 0x00, 0x00, 0x00, // CIE id
        0x01, 'z', 'R', 0x00, // version and augmentation
        0x01, 0x78, 0x1e, // code alignment 1, data alignment -8, LR (30)
        0x01, enc_byte, // augmentation length 1, FDE pointer encoding
        0x0c, 0x1f, 0x00, // DW_CFA_def_cfa WSP+0
    };
    const x86_64_cie = [_]u8{
        0x14, 0x00, 0x00, 0x00, // record length (20)
        0x00, 0x00, 0x00, 0x00, // CIE id
        0x01, 'z', 'R', 0x00, // version and augmentation
        0x01, 0x78, 0x10, // code alignment 1, data alignment -8, RIP (16)
        0x01, enc_byte, // augmentation length 1, FDE pointer encoding
        0x0c, 0x07, 0x08, // DW_CFA_def_cfa RSP+8
        0x90, 0x01, // DW_CFA_offset RIP(16) at CFA-8
        0x00, 0x00, // DW_CFA_nop padding to 8-byte alignment
    };

    const cie: []const u8 = switch (arch) {
        .aarch64 => &aarch64_cie,
        .x86_64 => &x86_64_cie,
        else => return error.NativeCodePublicationFailed,
    };

    var cfi_storage: [160]u8 = undefined;
    var cfi_len: usize = 0;
    switch (artifact.unwind) {
        .none => unreachable,
        .aarch64_leaf => {
            if (arch != .aarch64) return error.NativeCodePublicationFailed;
        },
        .aarch64_frame_pointer => |frame| {
            if (arch != .aarch64) return error.NativeCodePublicationFailed;
            const pad = aarch64PrologueLandingPad(artifact.code);
            const epilogue_offset: usize = frame.epilogue_offset;
            const has_aut_epilogue = pad.has_pac and aarch64EpilogueHasAut(artifact.code, epilogue_offset);
            const expected_tail: usize = if (has_aut_epilogue) 12 else 8;
            if (epilogue_offset < pad.pad_bytes + 8 or epilogue_offset > artifact.code.len or
                artifact.code.len - epilogue_offset != expected_tail or
                frame.saved_gpr_count > 10 or frame.saved_gpr_count % 2 != 0 or
                frame.saved_float_count > 8 or frame.saved_float_count % 2 != 0)
                return error.NativeCodePublicationFailed;
            if (pad.has_pac) {
                try writeCfiAdvance(&cfi_storage, &cfi_len, pad.pad_bytes);
                try writeCfiByte(&cfi_storage, &cfi_len, 0x2d); // DW_CFA_AARCH64_negate_ra_state
                try writeCfiAdvance(&cfi_storage, &cfi_len, 4);
            } else {
                try writeCfiAdvance(&cfi_storage, &cfi_len, pad.pad_bytes + 4);
            }
            try writeCfiByte(&cfi_storage, &cfi_len, 0x0e); // DW_CFA_def_cfa_offset
            try writeCfiUleb(&cfi_storage, &cfi_len, 16);
            try writeCfiOffset(&cfi_storage, &cfi_len, 29, 2); // x29 at CFA-16
            try writeCfiOffset(&cfi_storage, &cfi_len, 30, 1); // x30 at CFA-8
            try writeCfiAdvance(&cfi_storage, &cfi_len, 4); // mov x29, sp has completed
            try writeCfiByte(&cfi_storage, &cfi_len, 0x0d); // DW_CFA_def_cfa_register
            try writeCfiUleb(&cfi_storage, &cfi_len, 29); // x29
            var current_pc: u32 = pad.pad_bytes + 8;
            var pair_index: u8 = 0;
            while (pair_index < frame.saved_gpr_count / 2) : (pair_index += 1) {
                try writeCfiAdvance(&cfi_storage, &cfi_len, 4);
                current_pc += 4;
                const first_register = 19 + pair_index * 2;
                try writeCfiOffset(&cfi_storage, &cfi_len, first_register, 4 + pair_index * 2);
                try writeCfiOffset(&cfi_storage, &cfi_len, first_register + 1, 3 + pair_index * 2);
            }
            pair_index = 0;
            while (pair_index < frame.saved_float_count / 2) : (pair_index += 1) {
                try writeCfiAdvance(&cfi_storage, &cfi_len, 4);
                current_pc += 4;
                const first_register = 72 + pair_index * 2; // DWARF d8 starts at 64 + 8
                try writeCfiOffset(&cfi_storage, &cfi_len, first_register, frame.saved_gpr_count + 4 + pair_index * 2);
                try writeCfiOffset(&cfi_storage, &cfi_len, first_register + 1, frame.saved_gpr_count + 3 + pair_index * 2);
            }
            const return_offset = std.math.add(usize, epilogue_offset, 4) catch
                return error.NativeUnwindInfoTooLarge;
            if (return_offset < current_pc) return error.NativeCodePublicationFailed;
            const advance = std.math.cast(u32, return_offset - current_pc) orelse
                return error.NativeUnwindInfoTooLarge;
            try writeCfiAdvance(&cfi_storage, &cfi_len, advance);
            try writeCfiByte(&cfi_storage, &cfi_len, 0x0c); // DW_CFA_def_cfa
            try writeCfiUleb(&cfi_storage, &cfi_len, 31); // WSP
            try writeCfiUleb(&cfi_storage, &cfi_len, 0);
            try writeCfiSameValue(&cfi_storage, &cfi_len, 29);
            try writeCfiSameValue(&cfi_storage, &cfi_len, 30);
            for (0..frame.saved_gpr_count) |index|
                try writeCfiSameValue(&cfi_storage, &cfi_len, @intCast(19 + index));
            for (0..frame.saved_float_count) |index|
                try writeCfiSameValue(&cfi_storage, &cfi_len, @intCast(72 + index));
            if (has_aut_epilogue) {
                try writeCfiAdvance(&cfi_storage, &cfi_len, 4);
                try writeCfiByte(&cfi_storage, &cfi_len, 0x2d); // DW_CFA_AARCH64_negate_ra_state
            }
        },
        .x86_64_frame_pointer => |frame| {
            if (arch != .x86_64) return error.NativeCodePublicationFailed;
            const has_cet = artifact.code.len >= 4 and
                std.mem.eql(u8, artifact.code[0..4], &.{ 0xf3, 0x0f, 0x1e, 0xfa });
            const prologue_base: u32 = if (has_cet) 4 else 0;
            const epilogue_offset: usize = frame.epilogue_offset;
            if (epilogue_offset < prologue_base + 4 or epilogue_offset > artifact.code.len or
                artifact.code.len - epilogue_offset != 2 or frame.saved_gpr_count > 5)
                return error.NativeCodePublicationFailed;
            try writeCfiAdvance(&cfi_storage, &cfi_len, prologue_base + 1);
            try writeCfiByte(&cfi_storage, &cfi_len, 0x0e); // DW_CFA_def_cfa_offset
            try writeCfiUleb(&cfi_storage, &cfi_len, 16);
            try writeCfiOffset(&cfi_storage, &cfi_len, 6, 2); // RBP at CFA-16
            try writeCfiAdvance(&cfi_storage, &cfi_len, 3);
            try writeCfiByte(&cfi_storage, &cfi_len, 0x0d); // DW_CFA_def_cfa_register
            try writeCfiUleb(&cfi_storage, &cfi_len, 6); // RBP

            // Callee-saved GPR push order matching baseline_x86_64 (rbx, r12)
            // and optimize_x86_64 (rbx, r12, r13, r14, r15):
            // SysV AMD64 DWARF register numbers: rbx=3, r12=12, r13=13, r14=14, r15=15.
            const x86_64_saved_gprs = [_]struct { dwarf_reg: u8, push_len: u32 }{
                .{ .dwarf_reg = 3, .push_len = 1 }, // push rbx (0x53)
                .{ .dwarf_reg = 12, .push_len = 2 }, // push r12 (0x41 0x54)
                .{ .dwarf_reg = 13, .push_len = 2 }, // push r13 (0x41 0x55)
                .{ .dwarf_reg = 14, .push_len = 2 }, // push r14 (0x41 0x56)
                .{ .dwarf_reg = 15, .push_len = 2 }, // push r15 (0x41 0x57)
            };
            var current_pc: u32 = prologue_base + 4;
            for (0..frame.saved_gpr_count) |index| {
                const entry = x86_64_saved_gprs[index];
                try writeCfiAdvance(&cfi_storage, &cfi_len, entry.push_len);
                current_pc += entry.push_len;
                try writeCfiOffset(&cfi_storage, &cfi_len, entry.dwarf_reg, @intCast(3 + index));
            }

            const return_offset = std.math.add(usize, epilogue_offset, 1) catch
                return error.NativeUnwindInfoTooLarge;
            if (return_offset < current_pc) return error.NativeCodePublicationFailed;
            const advance = std.math.cast(u32, return_offset - current_pc) orelse
                return error.NativeUnwindInfoTooLarge;
            try writeCfiAdvance(&cfi_storage, &cfi_len, advance);
            try writeCfiByte(&cfi_storage, &cfi_len, 0x0c); // DW_CFA_def_cfa
            try writeCfiUleb(&cfi_storage, &cfi_len, 7); // RSP
            try writeCfiUleb(&cfi_storage, &cfi_len, 8);
            try writeCfiSameValue(&cfi_storage, &cfi_len, 6); // RBP
            for (0..frame.saved_gpr_count) |index| {
                try writeCfiSameValue(&cfi_storage, &cfi_len, x86_64_saved_gprs[index].dwarf_reg);
            }
        },
    }

    const fde_offset = cie.len;
    const fde_fixed_size = 4 + 4 + 8 + 8 + 1;
    const unaligned_size = try addUnwindSize(fde_offset, try addUnwindSize(fde_fixed_size, cfi_len));
    const total_size = try alignUnwindSize(unaligned_size, 8);
    // Append a 4-byte zero terminator (length=0) required by GNU libgcc_s `__register_frame`
    // and perf `.eh_frame` parsers to avoid OOB scanning past the FDE (#199 / #201).
    const alloc_size = try addUnwindSize(total_size, 4);
    const bytes = try allocator.alignedAlloc(u8, .@"8", alloc_size);
    errdefer allocator.free(bytes);
    @memset(bytes, 0); // trailing zero bytes provide DW_CFA_nop padding + 4B zero terminator
    @memcpy(bytes[0..cie.len], cie);

    const fde_length = total_size - fde_offset - 4;
    std.mem.writeInt(u32, bytes[fde_offset..][0..4], std.math.cast(u32, fde_length) orelse return error.NativeUnwindInfoTooLarge, .little);
    std.mem.writeInt(u32, bytes[fde_offset + 4 ..][0..4], std.math.cast(u32, fde_offset + 4) orelse return error.NativeUnwindInfoTooLarge, .little);
    const initial_location_offset = fde_offset + 8;
    switch (encoding) {
        .pcrel => {
            const initial_location_address = @intFromPtr(&bytes[initial_location_offset]);
            const pc_delta = @as(i128, @intCast(artifact.pc_start)) - @as(i128, @intCast(initial_location_address));
            const pc_relative = std.math.cast(i64, pc_delta) orelse return error.NativeUnwindInfoTooLarge;
            std.mem.writeInt(i64, bytes[initial_location_offset..][0..8], pc_relative, .little);
        },
        .absptr => {
            std.mem.writeInt(u64, bytes[initial_location_offset..][0..8], artifact.pc_start, .little);
        },
    }
    std.mem.writeInt(u64, bytes[fde_offset + 16 ..][0..8], artifact.code.len, .little);
    bytes[fde_offset + 24] = 0; // z augmentation payload length
    @memcpy(bytes[fde_offset + 25 ..][0..cfi_len], cfi_storage[0..cfi_len]);
    return .{ .bytes = bytes, .fde_offset = fde_offset };
}

/// Microsoft x64 PE/COFF `RUNTIME_FUNCTION` entry (12 bytes) for dynamic SEH
/// stack unwinding via `RtlAddFunctionTable` / `RtlDeleteFunctionTable` (#500 / #501).
pub const WindowsX64RuntimeFunction = extern struct {
    begin_address: u32,
    end_address: u32,
    unwind_data: u32,
};

/// 4-byte-aligned Microsoft x64 `UNWIND_INFO` blob.
pub const WindowsX64UnwindInfo = struct {
    bytes: []align(4) u8,
    prolog_size: u8,
    code_count: u8,

    pub fn deinit(self: *WindowsX64UnwindInfo, allocator: std.mem.Allocator) void {
        allocator.free(self.bytes);
        self.bytes = &.{};
    }
};

/// Encode a byte-exact Windows x64 `UNWIND_INFO` structure (`Version=1`,
/// `UWOP_PUSH_NONVOL`, `UWOP_SET_FPREG`, and optional `UWOP_ALLOC_SMALL` for
pub const WindowsX64UnwindInfoBuf = struct {
    len: usize,
    prolog_size: u8,
    code_count: u8,
};

/// Stack-buffered Microsoft x64 `UNWIND_INFO` encoder (zero heap allocation).
/// Returns `null` for `UnwindPlan.none`.
pub fn encodeWindowsX64UnwindInfoBuf(
    out: *[24]u8,
    code: []const u8,
    unwind: UnwindPlan,
) PublishError!?WindowsX64UnwindInfoBuf {
    switch (unwind) {
        .none => return null,
        .aarch64_leaf, .aarch64_frame_pointer => return error.NativeCodePublicationFailed,
        .x86_64_frame_pointer => |frame| {
            const has_cet = code.len >= 4 and std.mem.eql(u8, code[0..4], &.{ 0xf3, 0x0f, 0x1e, 0xfa });
            const prologue_base: u32 = if (has_cet) 4 else 0;
            const epilogue_offset: usize = frame.epilogue_offset;
            if (epilogue_offset < prologue_base + 4 or epilogue_offset > code.len or
                code.len - epilogue_offset != 2 or frame.saved_gpr_count > 5)
                return error.NativeCodePublicationFailed;

            const UnwindOp = struct {
                code_offset: u8,
                op: u4,
                info: u4,
            };
            // Max ops: push rbp (1) + set fpreg (1) + 5 callee-saved pushes + sub rsp, imm8 (1) = 8.
            var ascending: [8]UnwindOp = undefined;
            var count: usize = 0;

            // 1. `push rbp` (1 byte): UWOP_PUSH_NONVOL (0), Win64 reg RBP = 5.
            // Use RSP-based unwinding (`FrameReg = 0`) because callee-saved pushes
            // and `sub rsp` occur AFTER `mov rbp, rsp`; setting `UWOP_SET_FPREG`
            // before pushes/alloc violates Win64 SEH unwinding (#200).
            ascending[count] = .{ .code_offset = @intCast(prologue_base + 1), .op = 0, .info = 5 };
            count += 1;

            // 2. Callee-saved GPR pushes in exact push order (Win64 reg IDs: rbx=3, r12..r15=12..15).
            const win64_saved_gprs = [_]struct { reg: u4, push_len: u32 }{
                .{ .reg = 3, .push_len = 1 },
                .{ .reg = 12, .push_len = 2 },
                .{ .reg = 13, .push_len = 2 },
                .{ .reg = 14, .push_len = 2 },
                .{ .reg = 15, .push_len = 2 },
            };
            var cursor: u32 = prologue_base + 4;
            for (0..frame.saved_gpr_count) |index| {
                const entry = win64_saved_gprs[index];
                cursor += entry.push_len;
                if (cursor > epilogue_offset) return error.NativeCodePublicationFailed;
                ascending[count] = .{ .code_offset = @intCast(cursor), .op = 0, .info = entry.reg };
                count += 1;
            }

            // 3. Optional stack allocation immediately after callee-saved pushes:
            //    - `sub rsp, imm8` (`48 83 ec <imm8>`): imm8 is signed, so valid positive
            //      8-byte-aligned stack allocations are 8..=120 (`0x80` = -128, #200).
            //    - `sub rsp, imm32` (`48 81 ec <imm32>`) -> UWOP_ALLOC_LARGE (2 or 3 slots)
            var large_alloc_bytes: u32 = 0;
            var large_alloc_offset: u8 = 0;
            if (cursor + 4 <= epilogue_offset and
                code[cursor] == 0x48 and code[cursor + 1] == 0x83 and code[cursor + 2] == 0xec)
            {
                const alloc_bytes = code[cursor + 3];
                if (alloc_bytes != 0 and (alloc_bytes % 8) == 0 and alloc_bytes <= 120) {
                    cursor += 4;
                    ascending[count] = .{
                        .code_offset = @intCast(cursor),
                        .op = 2, // UWOP_ALLOC_SMALL
                        .info = @intCast((alloc_bytes / 8) - 1),
                    };
                    count += 1;
                }
            } else if (cursor + 7 <= epilogue_offset and
                code[cursor] == 0x48 and code[cursor + 1] == 0x81 and code[cursor + 2] == 0xec)
            {
                const alloc_bytes = std.mem.readInt(u32, code[cursor + 3 ..][0..4], .little);
                if (alloc_bytes != 0 and (alloc_bytes % 8) == 0) {
                    cursor += 7;
                    large_alloc_bytes = alloc_bytes;
                    large_alloc_offset = std.math.cast(u8, cursor) orelse return error.NativeUnwindInfoTooLarge;
                }
            }

            const extra_slots: usize = if (large_alloc_bytes == 0)
                0
            else if (large_alloc_bytes <= 128)
                1
            else if (large_alloc_bytes <= 512 * 1024 - 8)
                2
            else
                3;
            const total_slots = count + extra_slots;
            const prolog_size: u8 = std.math.cast(u8, cursor) orelse return error.NativeUnwindInfoTooLarge;
            const padded_codes = (total_slots + 1) & ~@as(usize, 1);
            const total_bytes = 4 + padded_codes * 2;
            std.debug.assert(total_bytes <= out.len);
            @memset(out[0..total_bytes], 0);

            // Header: Version=1 (bits 0..2), Flags=0 (bits 3..7), FrameReg=0 (RSP-based, #200).
            out[0] = 0x01;
            out[1] = prolog_size;
            out[2] = @intCast(total_slots);
            out[3] = 0x00;

            // Microsoft x64 ABI requires UNWIND_CODE entries in descending CodeOffset order.
            var slot_idx: usize = 0;
            if (large_alloc_bytes != 0) {
                if (large_alloc_bytes <= 128) {
                    out[4 + slot_idx * 2] = large_alloc_offset;
                    out[4 + slot_idx * 2 + 1] = @as(u8, 2) | (@as(u8, @intCast((large_alloc_bytes / 8) - 1)) << 4);
                    slot_idx += 1;
                } else if (large_alloc_bytes <= 512 * 1024 - 8) {
                    out[4 + slot_idx * 2] = large_alloc_offset;
                    out[4 + slot_idx * 2 + 1] = @as(u8, 1) | (@as(u8, 0) << 4); // UWOP_ALLOC_LARGE, info=0
                    std.mem.writeInt(u16, out[4 + (slot_idx + 1) * 2 ..][0..2], @intCast(large_alloc_bytes / 8), .little);
                    slot_idx += 2;
                } else {
                    out[4 + slot_idx * 2] = large_alloc_offset;
                    out[4 + slot_idx * 2 + 1] = @as(u8, 1) | (@as(u8, 1) << 4); // UWOP_ALLOC_LARGE, info=1
                    std.mem.writeInt(u32, out[4 + (slot_idx + 1) * 2 ..][0..4], large_alloc_bytes, .little);
                    slot_idx += 3;
                }
            }
            for (0..count) |i| {
                const src = ascending[count - 1 - i];
                out[4 + slot_idx * 2] = src.code_offset;
                out[4 + slot_idx * 2 + 1] = @as(u8, src.op) | (@as(u8, src.info) << 4);
                slot_idx += 1;
            }

            return .{
                .len = total_bytes,
                .prolog_size = prolog_size,
                .code_count = @intCast(total_slots),
            };
        },
    }
}

/// Encode Microsoft x64 `UNWIND_INFO` bytes (`push rbp`, `mov rbp, rsp`,
/// `saved_gpr_count` callee-saved pushes in `rbx, r12..r15` order, and optional
/// stack-alignment `sub rsp, imm8`) for an `x86_64_frame_pointer` prologue.
/// Returns `null` for `UnwindPlan.none`.
pub fn encodeWindowsX64UnwindInfo(
    allocator: std.mem.Allocator,
    code: []const u8,
    unwind: UnwindPlan,
) PublishError!?WindowsX64UnwindInfo {
    var buf: [24]u8 = undefined;
    const meta = (try encodeWindowsX64UnwindInfoBuf(&buf, code, unwind)) orelse return null;
    const bytes = try allocator.alignedAlloc(u8, .@"4", meta.len);
    errdefer allocator.free(bytes);
    @memcpy(bytes, buf[0..meta.len]);
    return .{
        .bytes = bytes,
        .prolog_size = meta.prolog_size,
        .code_count = meta.code_count,
    };
}

/// Build a `WindowsX64RuntimeFunction` RVA record relative to `base_address`.
/// Validates that code and `UNWIND_INFO` offsets lie within `[base_address, base_address + 4 GiB)`.
pub fn buildWindowsX64RuntimeFunction(
    base_address: usize,
    code_start: usize,
    code_len: usize,
    unwind_info_address: usize,
) error{NativeUnwindInfoTooLarge}!WindowsX64RuntimeFunction {
    if (code_start < base_address or unwind_info_address < base_address or code_len == 0)
        return error.NativeUnwindInfoTooLarge;
    const begin_delta = code_start - base_address;
    const end_delta = std.math.add(usize, begin_delta, code_len) catch return error.NativeUnwindInfoTooLarge;
    const unwind_delta = unwind_info_address - base_address;
    return .{
        .begin_address = std.math.cast(u32, begin_delta) orelse return error.NativeUnwindInfoTooLarge,
        .end_address = std.math.cast(u32, end_delta) orelse return error.NativeUnwindInfoTooLarge,
        .unwind_data = std.math.cast(u32, unwind_delta) orelse return error.NativeUnwindInfoTooLarge,
    };
}

/// Dynamic Windows x64 SEH function-table registration handle (`RtlAddFunctionTable` /
/// `RtlDeleteFunctionTable`). On non-Windows or non-x86_64 hosts, `register` cleanly
/// returns `null` while `encodeWindowsX64UnwindInfo` and `buildWindowsX64RuntimeFunction`
/// remain testable everywhere.
pub const WindowsX64TableRegistration = struct {
    entry: *WindowsX64RuntimeFunction,

    const win_x64 = builtin.os.tag == .windows and builtin.cpu.arch == .x86_64;

    const WinApi = if (win_x64) struct {
        extern "kernel32" fn RtlAddFunctionTable(
            function_table: [*]WindowsX64RuntimeFunction,
            entry_count: u32,
            base_address: u64,
        ) callconv(.winapi) u8;
        extern "kernel32" fn RtlDeleteFunctionTable(
            function_table: [*]WindowsX64RuntimeFunction,
        ) callconv(.winapi) u8;
    } else struct {};

    pub fn register(
        allocator: std.mem.Allocator,
        base_address: usize,
        code_start: usize,
        code_len: usize,
        unwind_info_address: usize,
    ) (std.mem.Allocator.Error || error{ NativeUnwindInfoTooLarge, NativeCodePublicationFailed })!?WindowsX64TableRegistration {
        if (!win_x64) return null;
        const entry = try allocator.create(WindowsX64RuntimeFunction);
        errdefer allocator.destroy(entry);
        entry.* = try buildWindowsX64RuntimeFunction(base_address, code_start, code_len, unwind_info_address);
        if (WinApi.RtlAddFunctionTable(@ptrCast(entry), 1, @intCast(base_address)) == 0) {
            return error.NativeCodePublicationFailed;
        }
        return .{ .entry = entry };
    }

    pub fn deinit(self: *WindowsX64TableRegistration, allocator: std.mem.Allocator) void {
        if (win_x64) {
            _ = WinApi.RtlDeleteFunctionTable(@ptrCast(self.entry));
        }
        allocator.destroy(self.entry);
    }
};

/// Microsoft ARM64 PE/COFF `.pdata` entry (`IMAGE_ARM64_RUNTIME_FUNCTION_ENTRY`, 8 bytes)
/// for dynamic SEH unwinding via `RtlAddFunctionTable` / `RtlDeleteFunctionTable` (#500 / #501).
pub const WindowsArm64RuntimeFunction = extern struct {
    begin_address: u32,
    unwind_data: u32,
};

comptime {
    if (@sizeOf(WindowsArm64RuntimeFunction) != 8) @compileError("Windows ARM64 RUNTIME_FUNCTION ABI drift");
}

pub const WindowsArm64UnwindInfoBuf = struct {
    len: usize,
    code_words: u5,
    function_words: u18,
};

pub const WindowsArm64UnwindInfo = struct {
    bytes: []align(4) u8,
    code_words: u5,
    function_words: u18,

    pub fn deinit(self: *WindowsArm64UnwindInfo, allocator: std.mem.Allocator) void {
        allocator.free(self.bytes);
        self.bytes = &.{};
    }
};

/// Stack-buffered Microsoft ARM64 `.xdata` unwind record encoder (zero heap allocation).
/// For `.aarch64_leaf`, emits `E=1, EpilogStartIndex=0` with `[end]`.
/// For `.aarch64_frame_pointer`, emits `E=0, EpilogCount=1` with an explicit
/// epilogue scope whose unwind sequence omits `set_fp` (`0xE1`), matching the
/// actual AArch64 epilogue (`ldp` restores + `ldp x29, x30, [sp], #16` + `ret`).
/// Returns `null` for `UnwindPlan.none`.
pub fn encodeWindowsArm64UnwindInfoBuf(
    out: *[52]u8,
    code: []const u8,
    unwind: UnwindPlan,
) PublishError!?WindowsArm64UnwindInfoBuf {
    if (unwind == .none) return null;
    if (code.len == 0 or (code.len % 4) != 0) return error.NativeCodePublicationFailed;
    const func_words_usize = code.len / 4;
    const func_words: u18 = std.math.cast(u18, func_words_usize) orelse return error.NativeUnwindInfoTooLarge;

    // Max unwind code bytes: prologue (21B) + epilogue (20B) = 41B -> 11 words (44B) + 4B header + 4B epilogue scope = 52B.
    var codes: [44]u8 = @splat(0xe4); // pad trailing bytes with `end` (0xE4)
    var clen: usize = 0;
    var has_explicit_epilogue = false;
    var epilogue_scope_word: u32 = 0;

    switch (unwind) {
        .none => unreachable,
        .x86_64_frame_pointer => return error.NativeCodePublicationFailed,
        .aarch64_leaf => {
            codes[0] = 0xe4; // end (no prologue/epilogue stack adjustments)
            clen = 1;
        },
        .aarch64_frame_pointer => |frame| {
            const pad = aarch64PrologueLandingPad(code);
            const epilogue_offset: usize = frame.epilogue_offset;
            const has_aut_epilogue = pad.has_pac and aarch64EpilogueHasAut(code, epilogue_offset);
            const expected_tail: usize = if (has_aut_epilogue) 12 else 8;
            const restore_instrs: usize = frame.saved_float_count / 2 + frame.saved_gpr_count / 2;
            const restore_bytes: usize = restore_instrs * 4;
            if (epilogue_offset < pad.pad_bytes + 8 or epilogue_offset < restore_bytes or epilogue_offset > code.len or
                code.len - epilogue_offset != expected_tail or
                frame.saved_gpr_count > 10 or (frame.saved_gpr_count % 2) != 0 or
                frame.saved_float_count > 8 or (frame.saved_float_count % 2) != 0)
                return error.NativeCodePublicationFailed;

            // Prologue unwind codes (reverse prologue order):
            var fpair: usize = frame.saved_float_count / 2;
            while (fpair > 0) {
                fpair -= 1;
                const x: u8 = @intCast(fpair * 2);
                codes[clen] = 0xda | (x >> 2);
                codes[clen + 1] = ((x & 0x03) << 6) | 0x01;
                clen += 2;
            }
            var gpair: usize = frame.saved_gpr_count / 2;
            while (gpair > 0) {
                gpair -= 1;
                const x: u8 = @intCast(gpair * 2);
                codes[clen] = 0xcc | (x >> 2);
                codes[clen + 1] = ((x & 0x03) << 6) | 0x01;
                clen += 2;
            }
            codes[clen] = 0xe1; // set_fp
            clen += 1;
            codes[clen] = 0x81; // save_fplr_x (Z=1 => -16)
            clen += 1;
            if (pad.has_pac) {
                codes[clen] = 0xfc; // pac_sign_lr (paciasp/pacibsp)
                clen += 1;
            }
            if (pad.has_bti) {
                codes[clen] = 0xe3; // nop (bti landing pad)
                clen += 1;
            }
            codes[clen] = 0xe4; // prologue end
            clen += 1;

            // Epilogue unwind codes (omits `set_fp` since epilogue has no `mov sp, x29`).
            const epilogue_start_index: u10 = @intCast(clen);
            fpair = frame.saved_float_count / 2;
            while (fpair > 0) {
                fpair -= 1;
                const x: u8 = @intCast(fpair * 2);
                codes[clen] = 0xda | (x >> 2);
                codes[clen + 1] = ((x & 0x03) << 6) | 0x01;
                clen += 2;
            }
            gpair = frame.saved_gpr_count / 2;
            while (gpair > 0) {
                gpair -= 1;
                const x: u8 = @intCast(gpair * 2);
                codes[clen] = 0xcc | (x >> 2);
                codes[clen + 1] = ((x & 0x03) << 6) | 0x01;
                clen += 2;
            }
            codes[clen] = 0x81; // ldp x29, x30, [sp], #16
            clen += 1;
            if (has_aut_epilogue) {
                codes[clen] = 0xfc; // pac_sign_lr (autiasp/autibsp)
                clen += 1;
            }
            codes[clen] = 0xe4; // epilogue end
            clen += 1;

            const epilogue_start_words: u18 = @intCast((epilogue_offset - restore_bytes) / 4);
            epilogue_scope_word = @as(u32, epilogue_start_words) | (@as(u32, epilogue_start_index) << 22);
            has_explicit_epilogue = true;
        },
    }

    const code_words: u5 = @intCast((clen + 3) / 4);
    const header_and_scopes: usize = if (has_explicit_epilogue) 8 else 4;
    const total_bytes: usize = header_and_scopes + @as(usize, code_words) * 4;
    std.debug.assert(total_bytes <= out.len);

    const header: u32 = if (has_explicit_epilogue)
        @as(u32, func_words) | (@as(u32, 1) << 22) | (@as(u32, code_words) << 27)
    else
        @as(u32, func_words) | (@as(u32, 1) << 21) | (@as(u32, code_words) << 27);
    std.mem.writeInt(u32, out[0..4], header, .little);
    if (has_explicit_epilogue) {
        std.mem.writeInt(u32, out[4..8], epilogue_scope_word, .little);
    }
    @memcpy(out[header_and_scopes..total_bytes], codes[0 .. total_bytes - header_and_scopes]);

    return .{
        .len = total_bytes,
        .code_words = code_words,
        .function_words = func_words,
    };
}

pub fn encodeWindowsArm64UnwindInfo(
    allocator: std.mem.Allocator,
    code: []const u8,
    unwind: UnwindPlan,
) PublishError!?WindowsArm64UnwindInfo {
    var buf: [52]u8 = undefined;
    const meta = (try encodeWindowsArm64UnwindInfoBuf(&buf, code, unwind)) orelse return null;
    const bytes = try allocator.alignedAlloc(u8, .@"4", meta.len);
    errdefer allocator.free(bytes);
    @memcpy(bytes, buf[0..meta.len]);
    return .{
        .bytes = bytes,
        .code_words = meta.code_words,
        .function_words = meta.function_words,
    };
}

/// Build an ARM64 `.pdata` entry referencing a 4-byte-aligned `.xdata` record (`Flag=0`).
pub fn buildWindowsArm64RuntimeFunction(
    base_address: usize,
    code_start: usize,
    code_len: usize,
    unwind_info_address: usize,
) error{NativeUnwindInfoTooLarge}!WindowsArm64RuntimeFunction {
    if (code_start < base_address or unwind_info_address < base_address or
        code_len == 0 or (code_len % 4) != 0)
        return error.NativeUnwindInfoTooLarge;
    const begin_delta = code_start - base_address;
    _ = std.math.add(usize, begin_delta, code_len) catch return error.NativeUnwindInfoTooLarge;
    const unwind_delta = unwind_info_address - base_address;
    if ((unwind_delta & 0x3) != 0) return error.NativeUnwindInfoTooLarge;
    return .{
        .begin_address = std.math.cast(u32, begin_delta) orelse return error.NativeUnwindInfoTooLarge,
        .unwind_data = std.math.cast(u32, unwind_delta) orelse return error.NativeUnwindInfoTooLarge,
    };
}

/// Build a packed ARM64 `.pdata` entry (`Flag=1`, `CR=0`, `FrameSize=0`) for a
/// leaf function with no prologue/epilogue (`code_len <= 8188`, 4-byte aligned).
pub fn buildWindowsArm64PackedLeafFunction(
    base_address: usize,
    code_start: usize,
    code_len: usize,
) error{NativeUnwindInfoTooLarge}!WindowsArm64RuntimeFunction {
    if (code_start < base_address or code_len == 0 or (code_len % 4) != 0)
        return error.NativeUnwindInfoTooLarge;
    const words = code_len / 4;
    if (words > 0x7ff) return error.NativeUnwindInfoTooLarge;
    const begin_delta = code_start - base_address;
    const begin_rva = std.math.cast(u32, begin_delta) orelse return error.NativeUnwindInfoTooLarge;
    // Packed unwind data word: Flag=1 (bits 0..1), FunctionLength=words (bits 2..12), all other fields 0.
    const packed_word: u32 = 1 | (@as(u32, @intCast(words)) << 2);
    return .{ .begin_address = begin_rva, .unwind_data = packed_word };
}

/// Dynamic Windows ARM64 SEH function-table registration handle (`RtlAddFunctionTable` /
/// `RtlDeleteFunctionTable`). Returns `null` cleanly on non-Windows/non-ARM64 hosts.
pub const WindowsArm64TableRegistration = struct {
    entry: *WindowsArm64RuntimeFunction,

    const win_arm64 = builtin.os.tag == .windows and builtin.cpu.arch == .aarch64;

    const WinApi = if (win_arm64) struct {
        extern "kernel32" fn RtlAddFunctionTable(
            function_table: [*]WindowsArm64RuntimeFunction,
            entry_count: u32,
            base_address: u64,
        ) callconv(.winapi) u8;
        extern "kernel32" fn RtlDeleteFunctionTable(
            function_table: [*]WindowsArm64RuntimeFunction,
        ) callconv(.winapi) u8;
    } else struct {};

    pub fn register(
        allocator: std.mem.Allocator,
        base_address: usize,
        code_start: usize,
        code_len: usize,
        unwind_info_address: usize,
    ) (std.mem.Allocator.Error || error{ NativeUnwindInfoTooLarge, NativeCodePublicationFailed })!?WindowsArm64TableRegistration {
        if (!win_arm64) return null;
        const entry = try allocator.create(WindowsArm64RuntimeFunction);
        errdefer allocator.destroy(entry);
        entry.* = try buildWindowsArm64RuntimeFunction(base_address, code_start, code_len, unwind_info_address);
        if (WinApi.RtlAddFunctionTable(@ptrCast(entry), 1, @intCast(base_address)) == 0) {
            return error.NativeCodePublicationFailed;
        }
        return .{ .entry = entry };
    }

    pub fn deinit(self: *WindowsArm64TableRegistration, allocator: std.mem.Allocator) void {
        if (win_arm64) {
            _ = WinApi.RtlDeleteFunctionTable(@ptrCast(self.entry));
        }
        allocator.destroy(self.entry);
    }
};

test "signal-safe registry returns exact caller-owned identity" {
    var code: [16]u8 = @splat(0);
    const pc_start = @intFromPtr(&code);
    const locations = [_]PcLocation{
        .{ .native_offset = 0 },
        .{ .native_offset = 4, .bytecode_offset = 7, .source = .{ .byte_offset = 81, .line = 9, .column = 5 } },
        .{ .native_offset = 8 },
    };
    var registry = SignalSafeRegistry{};
    var node = SignalSafeRegistryNode{
        .artifact_id = 17,
        .artifact = .{
            .kind = .optimizer,
            .pc_start = pc_start,
            .code = &code,
            .symbol_name = "zig_js_optimizer_17_fixture",
            .function_name = "fixture",
            .function_identity = 0x501,
            .script_id = 23,
            .source_url = "fixture.js",
            .source_byte_offset = 3,
            .source_line = 2,
            .source_column = 1,
            .pc_locations = &locations,
        },
    };
    registry.register(&node);

    var symbol_buffer: [64]u8 = undefined;
    var function_buffer: [64]u8 = undefined;
    var source_buffer: [64]u8 = undefined;
    const exact = (try registry.lookup(pc_start + 4, .{
        .symbol_name = &symbol_buffer,
        .function_name = &function_buffer,
        .source_url = &source_buffer,
    })) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u64, 17), exact.artifact_id);
    try std.testing.expectEqual(CodeKind.optimizer, exact.kind);
    try std.testing.expectEqual(@as(usize, 4), exact.native_offset);
    try std.testing.expect(!exact.retired);
    try std.testing.expectEqualStrings("zig_js_optimizer_17_fixture", exact.symbol_name);
    try std.testing.expectEqualStrings("fixture", exact.function_name);
    try std.testing.expectEqualStrings("fixture.js", exact.source_url);
    try std.testing.expectEqual(@as(?u32, 7), exact.bytecode_offset);
    try std.testing.expect(exact.source_is_exact);
    try std.testing.expectEqual(@as(usize, 81), exact.source_byte_offset);
    try std.testing.expectEqual(@as(usize, 9), exact.source_line);
    try std.testing.expectEqual(@as(usize, 5), exact.source_column);

    var short_symbol: [1]u8 = undefined;
    try std.testing.expectError(error.NativeIdentityBufferTooSmall, registry.lookup(pc_start + 4, .{
        .symbol_name = &short_symbol,
        .function_name = &function_buffer,
        .source_url = &source_buffer,
    }));
    node.retired.store(true, .release);
    const retired = (try registry.lookup(pc_start + 8, .{
        .symbol_name = &symbol_buffer,
        .function_name = &function_buffer,
        .source_url = &source_buffer,
    })) orelse return error.TestUnexpectedResult;
    try std.testing.expect(retired.retired);
    try std.testing.expect(retired.bytecode_offset == null);
    try std.testing.expect(!retired.source_is_exact);
    try std.testing.expectEqual(@as(usize, 2), retired.source_line);

    registry.unregister(&node);
    try std.testing.expect((try registry.lookup(pc_start + 4, .{
        .symbol_name = &symbol_buffer,
        .function_name = &function_buffer,
        .source_url = &source_buffer,
    })) == null);
}

test "x86-64 DWARF .eh_frame emits exact callee-saved GPR CFI and epilogue restores (#501 / #1198)" {
    const alloc = std.testing.allocator;

    // Synthetic optimize_x86_64 prologue with CET endbr64 + 5 saved GPRs (rbx, r12..r15) + sub rsp, 8 + epilogue:
    const cet_opt_code = [_]u8{
        0xf3, 0x0f, 0x1e, 0xfa, // endbr64 (0..4)
        0x55, // push rbp (4..5)
        0x48, 0x89, 0xe5, // mov rbp, rsp (5..8)
        0x53, // push rbx (8..9)
        0x41, 0x54, // push r12 (9..11)
        0x41, 0x55, // push r13 (11..13)
        0x41, 0x56, // push r14 (13..15)
        0x41, 0x57, // push r15 (15..17)
        0x48, 0x83, 0xec, 0x08, // sub rsp, 8 (17..21)
        0x90, // body nop (21..22)
        0x48, 0x83, 0xc4, 0x08, // add rsp, 8 (22..26)
        0x41, 0x5f, 0x41, 0x5e, 0x41, 0x5d, 0x41, 0x5c, 0x5b, // pop r15..rbx (26..35)
        0x5d, 0xc3, // pop rbp; ret (35..37)
    };
    const art = Artifact{
        .kind = .wasm_optimizer,
        .pc_start = @intFromPtr(&cet_opt_code),
        .code = &cet_opt_code,
        .symbol_name = "wasm_opt_x64_cet",
        .function_name = "opt_fn",
        .function_identity = 0x1198,
        .script_id = 1,
        .source_url = "opt.wasm",
        .source_byte_offset = 0,
        .source_line = 1,
        .source_column = 1,
        .unwind = .{ .x86_64_frame_pointer = .{ .epilogue_offset = 35, .saved_gpr_count = 5 } },
    };

    var eh = (try buildEhFrameForArch(alloc, .x86_64, art)) orelse return error.TestUnexpectedResult;
    defer alloc.free(eh.bytes);
    const cfi = eh.bytes[eh.fde_offset + 25 ..];

    // Prologue CFI must advance past endbr64+push rbp (5), mov rbp,rsp (3),
    // then record DW_CFA_offset for rbx(3)@CFA-24, r12(12)@CFA-32, r13(13)@CFA-40,
    // r14(14)@CFA-48, r15(15)@CFA-56:
    const expected_prologue = [_]u8{
        0x45, // advance_loc 5 (endbr64 + push rbp)
        0x0e, 0x10, // DW_CFA_def_cfa_offset 16
        0x86, 0x02, // DW_CFA_offset rbp(6), 2 (CFA-16)
        0x43, // advance_loc 3 (mov rbp, rsp)
        0x0d, 0x06, // DW_CFA_def_cfa_register rbp(6)
        0x41, 0x83, 0x03, // advance_loc 1; rbx(3) @ CFA-24
        0x42, 0x8c, 0x04, // advance_loc 2; r12(12) @ CFA-32
        0x42, 0x8d, 0x05, // advance_loc 2; r13(13) @ CFA-40
        0x42, 0x8e, 0x06, // advance_loc 2; r14(14) @ CFA-48
        0x42, 0x8f, 0x07, // advance_loc 2; r15(15) @ CFA-56
        // Epilogue advance: return_offset(36) - current_pc(17) = 19 (0x40 | 19 = 0x53)
        0x53,
        0x0c, 0x07, 0x08, // DW_CFA_def_cfa rsp(7), 8
        0x08, 0x06, // DW_CFA_same_value rbp(6)
        0x08, 0x03, // DW_CFA_same_value rbx(3)
        0x08, 0x0c, // DW_CFA_same_value r12(12)
        0x08, 0x0d, // DW_CFA_same_value r13(13)
        0x08, 0x0e, // DW_CFA_same_value r14(14)
        0x08, 0x0f, // DW_CFA_same_value r15(15)
    };
    try std.testing.expectEqualSlices(u8, &expected_prologue, cfi[0..expected_prologue.len]);
}

test "Windows x64 SEH UNWIND_INFO and RUNTIME_FUNCTION encoding for baseline & optimizer prologues (#500 / #501 / #1198)" {
    const alloc = std.testing.allocator;

    // 1. optimize_x86_64 Win64 prologue (5 saved GPRs + sub rsp, 8):
    const win_opt_code = [_]u8{
        0x55, // push rbp (0..1)
        0x48, 0x89, 0xe5, // mov rbp, rsp (1..4)
        0x53, // push rbx (4..5)
        0x41, 0x54, // push r12 (5..7)
        0x41, 0x55, // push r13 (7..9)
        0x41, 0x56, // push r14 (9..11)
        0x41, 0x57, // push r15 (11..13)
        0x48, 0x83, 0xec, 0x08, // sub rsp, 8 (13..17)
        0x48, 0x83, 0xc4, 0x08, // add rsp, 8
        0x41, 0x5f, 0x41, 0x5e, 0x41, 0x5d, 0x41, 0x5c, 0x5b,
        0x5d, 0xc3, // epilogue at 30..32
    };
    var opt_ui = (try encodeWindowsX64UnwindInfo(alloc, &win_opt_code, .{
        .x86_64_frame_pointer = .{ .epilogue_offset = 30, .saved_gpr_count = 5 },
    })) orelse return error.TestUnexpectedResult;
    defer opt_ui.deinit(alloc);

    try std.testing.expectEqual(@as(u8, 17), opt_ui.prolog_size);
    try std.testing.expectEqual(@as(u8, 7), opt_ui.code_count);
    const expected_opt = [_]u8{
        0x01, 17, 7, 0x00, // Version=1, SizeOfProlog=17, CountOfCodes=7, FrameReg=0 (RSP-based)
        17, 0x02, // offset 17: UWOP_ALLOC_SMALL(2), info=0 (8 bytes)
        13, 0xf0, // offset 13: UWOP_PUSH_NONVOL(0), R15(15)
        11, 0xe0, // offset 11: UWOP_PUSH_NONVOL(0), R14(14)
        9, 0xd0, // offset 9:  UWOP_PUSH_NONVOL(0), R13(13)
        7, 0xc0, // offset 7:  UWOP_PUSH_NONVOL(0), R12(12)
        5, 0x30, // offset 5:  UWOP_PUSH_NONVOL(0), RBX(3)
        1, 0x50, // offset 1:  UWOP_PUSH_NONVOL(0), RBP(5)
        0, 0x00, // padding to even UNWIND_CODE count
    };
    try std.testing.expectEqualSlices(u8, &expected_opt, opt_ui.bytes);

    // 2. baseline_x86_64 Win64 prologue (2 saved GPRs: rbx, r12; no sub rsp, 8):
    const win_base_code = [_]u8{
        0x55, // push rbp (0..1)
        0x48, 0x89, 0xe5, // mov rbp, rsp (1..4)
        0x53, // push rbx (4..5)
        0x41, 0x54, // push r12 (5..7)
        0x41, 0x5c, 0x5b, // pop r12; pop rbx
        0x5d, 0xc3, // epilogue at 10..12
    };
    var base_ui = (try encodeWindowsX64UnwindInfo(alloc, &win_base_code, .{
        .x86_64_frame_pointer = .{ .epilogue_offset = 10, .saved_gpr_count = 2 },
    })) orelse return error.TestUnexpectedResult;
    defer base_ui.deinit(alloc);

    try std.testing.expectEqual(@as(u8, 7), base_ui.prolog_size);
    try std.testing.expectEqual(@as(u8, 3), base_ui.code_count);
    const expected_base = [_]u8{
        0x01, 7, 3, 0x00,
        7, 0xc0, // R12
        5, 0x30, // RBX
        1, 0x50, // RBP
        0, 0x00, // padding
    };
    try std.testing.expectEqualSlices(u8, &expected_base, base_ui.bytes);

    // 3. RUNTIME_FUNCTION RVA calculation & fail-closed range validation:
    const rf = try buildWindowsX64RuntimeFunction(0x1000_0000, 0x1000_0040, win_opt_code.len, 0x1000_0100);
    try std.testing.expectEqual(@as(u32, 0x40), rf.begin_address);
    try std.testing.expectEqual(@as(u32, 0x40 + win_opt_code.len), rf.end_address);
    try std.testing.expectEqual(@as(u32, 0x100), rf.unwind_data);
    try std.testing.expectError(error.NativeUnwindInfoTooLarge, buildWindowsX64RuntimeFunction(0x2000, 0x1000, 16, 0x2100));
    try std.testing.expectError(error.NativeCodePublicationFailed, encodeWindowsX64UnwindInfo(alloc, &win_base_code, .aarch64_leaf));
}

test "signal-safe registry resolves inline-frame chains fail-closed and race-free (#501 / #1234)" {
    var code: [32]u8 = @splat(0);
    const pc_start = @intFromPtr(&code);
    const inline_frames = [_]InlineFrame{
        .{
            .parent = null,
            .function_name = "mid",
            .function_identity = 0x200,
            .script_id = 10,
            .source_url = "mid.js",
            .bytecode_offset = 12,
            .source = .{ .byte_offset = 120, .line = 8, .column = 4 },
        },
        .{
            .parent = 0,
            .function_name = "inner",
            .function_identity = 0x300,
            .script_id = 11,
            .source_url = "inner.js",
            .bytecode_offset = 4,
            .source = .{ .byte_offset = 42, .line = 3, .column = 9 },
        },
    };
    const locations = [_]PcLocation{
        .{ .native_offset = 0 },
        .{ .native_offset = 8, .bytecode_offset = 20, .source = .{ .byte_offset = 200, .line = 15, .column = 2 }, .inline_frame_index = 1 },
        .{ .native_offset = 16, .bytecode_offset = 24, .source = .{ .byte_offset = 210, .line = 16, .column = 2 }, .inline_frame_index = null },
    };

    var registry = SignalSafeRegistry{};
    var node = SignalSafeRegistryNode{
        .artifact_id = 99,
        .artifact = .{
            .kind = .optimizer,
            .pc_start = pc_start,
            .code = &code,
            .symbol_name = "zig_js_opt_99_outer",
            .function_name = "outer",
            .function_identity = 0x100,
            .script_id = 9,
            .source_url = "outer.js",
            .source_byte_offset = 0,
            .source_line = 1,
            .source_column = 1,
            .pc_locations = &locations,
            .inline_frames = &inline_frames,
        },
    };
    registry.register(&node);
    defer registry.unregister(&node);

    var sym_buf: [64]u8 = undefined;
    var fn_buf: [64]u8 = undefined;
    var url_buf: [64]u8 = undefined;
    var frames_buf: [4]SignalSafeInlineFrame = undefined;
    var pool_buf: [128]u8 = undefined;

    const hit = (try registry.lookupStack(pc_start + 8, .{
        .base = .{ .symbol_name = &sym_buf, .function_name = &fn_buf, .source_url = &url_buf },
        .frames = &frames_buf,
        .string_pool = &pool_buf,
    })) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("outer", hit.snapshot.function_name);
    try std.testing.expectEqual(@as(usize, 2), hit.inline_frames.len);
    // Innermost-to-outermost order: inner -> mid (root outer is in hit.snapshot).
    try std.testing.expectEqualStrings("inner", hit.inline_frames[0].function_name);
    try std.testing.expectEqualStrings("inner.js", hit.inline_frames[0].source_url);
    try std.testing.expectEqual(@as(?u32, 4), hit.inline_frames[0].bytecode_offset);
    try std.testing.expectEqualStrings("mid", hit.inline_frames[1].function_name);
    try std.testing.expectEqualStrings("mid.js", hit.inline_frames[1].source_url);
    try std.testing.expectEqual(@as(?u32, 12), hit.inline_frames[1].bytecode_offset);

    // Non-inlined PC returns empty inline_frames slice.
    const root_only = (try registry.lookupStack(pc_start + 16, .{
        .base = .{ .symbol_name = &sym_buf, .function_name = &fn_buf, .source_url = &url_buf },
        .frames = &frames_buf,
        .string_pool = &pool_buf,
    })) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 0), root_only.inline_frames.len);

    // Fail closed when frames slice or string pool is too small.
    try std.testing.expectError(error.NativeIdentityBufferTooSmall, registry.lookupStack(pc_start + 8, .{
        .base = .{ .symbol_name = &sym_buf, .function_name = &fn_buf, .source_url = &url_buf },
        .frames = frames_buf[0..1],
        .string_pool = &pool_buf,
    }));
    try std.testing.expectError(error.NativeIdentityBufferTooSmall, registry.lookupStack(pc_start + 8, .{
        .base = .{ .symbol_name = &sym_buf, .function_name = &fn_buf, .source_url = &url_buf },
        .frames = &frames_buf,
        .string_pool = pool_buf[0..8],
    }));

    // Fail closed on cyclic / non-topological inline metadata.
    const bad_frames = [_]InlineFrame{
        .{ .parent = 0, .function_name = "cycle", .function_identity = 1, .script_id = 1, .source_url = "c.js" },
    };
    const bad_locs = [_]PcLocation{.{ .native_offset = 0, .inline_frame_index = 0 }};
    var bad_code: [8]u8 = @splat(0);
    var bad_node = SignalSafeRegistryNode{
        .artifact_id = 100,
        .artifact = .{
            .kind = .optimizer,
            .pc_start = @intFromPtr(&bad_code),
            .code = &bad_code,
            .symbol_name = "bad",
            .function_name = "bad",
            .function_identity = 1,
            .script_id = 1,
            .source_url = "b.js",
            .source_byte_offset = 0,
            .source_line = 1,
            .source_column = 1,
            .pc_locations = &bad_locs,
            .inline_frames = &bad_frames,
        },
    };
    registry.register(&bad_node);
    defer registry.unregister(&bad_node);
    try std.testing.expectError(error.MalformedInlineFrameMetadata, registry.lookupStack(@intFromPtr(&bad_code), .{
        .base = .{ .symbol_name = &sym_buf, .function_name = &fn_buf, .source_url = &url_buf },
        .frames = &frames_buf,
        .string_pool = &pool_buf,
    }));

    // Concurrent multi-thread reader/writer stress (verified under TSan).
    var churn_code: [16]u8 = @splat(0);
    var churn_node = SignalSafeRegistryNode{
        .artifact_id = 101,
        .artifact = .{
            .kind = .optimizer,
            .pc_start = @intFromPtr(&churn_code),
            .code = &churn_code,
            .symbol_name = "zig_js_opt_101",
            .function_name = "churn",
            .function_identity = 0x101,
            .script_id = 1,
            .source_url = "churn.js",
            .source_byte_offset = 0,
            .source_line = 1,
            .source_column = 1,
            .pc_locations = &.{.{ .native_offset = 0, .inline_frame_index = 1 }},
            .inline_frames = &inline_frames,
        },
    };
    var done = std.atomic.Value(bool).init(false);
    const Reader = struct {
        fn run(reg: *SignalSafeRegistry, target_pc: usize, stop: *std.atomic.Value(bool)) void {
            var s: [64]u8 = undefined;
            var f: [64]u8 = undefined;
            var u: [64]u8 = undefined;
            var fr: [4]SignalSafeInlineFrame = undefined;
            var p: [128]u8 = undefined;
            while (!stop.load(.acquire)) {
                const res = reg.lookupStack(target_pc, .{
                    .base = .{ .symbol_name = &s, .function_name = &f, .source_url = &u },
                    .frames = &fr,
                    .string_pool = &p,
                }) catch unreachable;
                if (res) |snap| {
                    std.debug.assert(snap.inline_frames.len == 2);
                }
            }
        }
    };
    var readers: [3]std.Thread = undefined;
    for (&readers) |*t| t.* = try std.Thread.spawn(.{}, Reader.run, .{ &registry, @intFromPtr(&churn_code), &done });
    for (0..60) |_| {
        registry.register(&churn_node);
        std.atomic.spinLoopHint();
        registry.unregister(&churn_node);
    }
    done.store(true, .release);
    for (&readers) |*t| t.join();
}

test "Windows ARM64 SEH .pdata and .xdata unwind encoding (#500 / #501 / #1234)" {
    const alloc = std.testing.allocator;

    // 1. Leaf function: .xdata + packed .pdata entry.
    var leaf_code: [12]u8 = @splat(0);
    var leaf_ui = (try encodeWindowsArm64UnwindInfo(alloc, &leaf_code, .aarch64_leaf)) orelse
        return error.TestUnexpectedResult;
    defer leaf_ui.deinit(alloc);
    try std.testing.expectEqual(@as(u18, 3), leaf_ui.function_words);
    try std.testing.expectEqual(@as(u5, 1), leaf_ui.code_words);
    const expected_leaf_header: u32 = 3 | (1 << 21) | (1 << 27);
    try std.testing.expectEqual(expected_leaf_header, std.mem.readInt(u32, leaf_ui.bytes[0..4], .little));
    try std.testing.expectEqualSlices(u8, &.{ 0xe4, 0xe4, 0xe4, 0xe4 }, leaf_ui.bytes[4..8]);

    const packed_leaf = try buildWindowsArm64PackedLeafFunction(0x1000_0000, 0x1000_0080, leaf_code.len);
    try std.testing.expectEqual(@as(u32, 0x80), packed_leaf.begin_address);
    try std.testing.expectEqual(@as(u32, 1 | (3 << 2)), packed_leaf.unwind_data);

    // 2. Frame-pointer prologue with 4 saved GPRs (x19..x22) and 4 saved floats (d8..d11).
    var fp_code: [40]u8 = @splat(0); // 10 instructions, epilogue at byte 32 (8B left: ldp + ret), 4 restore instrs starting at word 4
    var fp_ui = (try encodeWindowsArm64UnwindInfo(alloc, &fp_code, .{
        .aarch64_frame_pointer = .{ .epilogue_offset = 32, .saved_gpr_count = 4, .saved_float_count = 4 },
    })) orelse return error.TestUnexpectedResult;
    defer fp_ui.deinit(alloc);
    try std.testing.expectEqual(@as(u18, 10), fp_ui.function_words);
    try std.testing.expectEqual(@as(u5, 6), fp_ui.code_words); // 11B prologue + 10B epilogue = 21B -> 6 words (24B) + 4B header + 4B epilogue scope = 32B
    const expected_fp_header: u32 = 10 | (1 << 22) | (6 << 27);
    try std.testing.expectEqual(expected_fp_header, std.mem.readInt(u32, fp_ui.bytes[0..4], .little));
    const expected_epilogue_scope: u32 = 4 | (11 << 22);
    try std.testing.expectEqual(expected_epilogue_scope, std.mem.readInt(u32, fp_ui.bytes[4..8], .little));
    const expected_fp_codes = [_]u8{
        0xda, 0x81, // save_fregp_x d10,d11 (X=2, Z=1)
        0xda, 0x01, // save_fregp_x d8,d9   (X=0, Z=1)
        0xcc, 0x81, // save_regp_x  x21,x22 (X=2, Z=1)
        0xcc, 0x01, // save_regp_x  x19,x20 (X=0, Z=1)
        0xe1, // set_fp
        0x81, // save_fplr_x (Z=1 => -16)
        0xe4, // prologue end
        // Epilogue (starts at index 11, omits set_fp):
        0xda, 0x81,
        0xda, 0x01,
        0xcc, 0x81,
        0xcc, 0x01,
        0x81,
        0xe4,
        0xe4, 0xe4, 0xe4, // pad
    };
    try std.testing.expectEqualSlices(u8, &expected_fp_codes, fp_ui.bytes[8..32]);

    // 3. .pdata RVA record & fail-closed validation.
    const rf = try buildWindowsArm64RuntimeFunction(0x2000_0000, 0x2000_0040, fp_code.len, 0x2000_0100);
    try std.testing.expectEqual(@as(u32, 0x40), rf.begin_address);
    try std.testing.expectEqual(@as(u32, 0x100), rf.unwind_data);
    try std.testing.expectError(error.NativeUnwindInfoTooLarge, buildWindowsArm64RuntimeFunction(0x2000_0000, 0x2000_0040, fp_code.len, 0x2000_0102));
    try std.testing.expectError(error.NativeCodePublicationFailed, encodeWindowsArm64UnwindInfo(alloc, &fp_code, .{
        .x86_64_frame_pointer = .{ .epilogue_offset = 38, .saved_gpr_count = 2 },
    }));
}
