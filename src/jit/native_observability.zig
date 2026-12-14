const std = @import("std");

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
pub const PcLocation = struct {
    native_offset: u32,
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
        // the removed link drain from the old slot; later crash lookups use the
        // other slot and therefore cannot starve executable retirement.
        const old_epoch = self.reader_epoch.load(.seq_cst);
        const new_epoch = old_epoch ^ 1;
        std.debug.assert(self.readers[new_epoch].load(.seq_cst) == 0);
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
                    if (location.source) |source| {
                        source_byte_offset = source.byte_offset;
                        source_line = source.line;
                        source_column = source.column;
                    }
                }
                return .{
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

/// Build canonical DWARF `.eh_frame` CIE + FDE records for `arch` (`aarch64` or
/// `x86_64`) matching `artifact.unwind`. Returns `null` for `UnwindPlan.none`.
pub fn buildEhFrameForArch(
    allocator: std.mem.Allocator,
    arch: std.Target.Cpu.Arch,
    artifact: Artifact,
) PublishError!?EhFrame {
    if (artifact.unwind == .none) return null;

    const aarch64_cie = [_]u8{
        0x10, 0x00, 0x00, 0x00, // record length (16)
        0x00, 0x00, 0x00, 0x00, // CIE id
        0x01, 'z', 'R', 0x00, // version and augmentation
        0x01, 0x78, 0x1e, // code alignment 1, data alignment -8, LR (30)
        0x01, 0x10, // augmentation length 1, DW_EH_PE_pcrel|absptr
        0x0c, 0x1f, 0x00, // DW_CFA_def_cfa WSP+0
    };
    const x86_64_cie = [_]u8{
        0x14, 0x00, 0x00, 0x00, // record length (20)
        0x00, 0x00, 0x00, 0x00, // CIE id
        0x01, 'z', 'R', 0x00, // version and augmentation
        0x01, 0x78, 0x10, // code alignment 1, data alignment -8, RIP (16)
        0x01, 0x10, // augmentation length 1, DW_EH_PE_pcrel|absptr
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
            const epilogue_offset: usize = frame.epilogue_offset;
            if (epilogue_offset < 8 or epilogue_offset > artifact.code.len or
                artifact.code.len - epilogue_offset != 8 or
                frame.saved_gpr_count > 10 or frame.saved_gpr_count % 2 != 0 or
                frame.saved_float_count > 8 or frame.saved_float_count % 2 != 0)
                return error.NativeCodePublicationFailed;
            const prologue = [_]u8{
                0x44, // advance 4: stp x29/x30 has completed
                0x0e, 0x10, // CFA offset 16
                0x9d, 0x02, // x29 at CFA-16
                0x9e, 0x01, // x30 at CFA-8
                0x44, // advance 4: mov x29,sp has completed
                0x0d, 0x1d, // CFA register x29
            };
            @memcpy(cfi_storage[0..prologue.len], &prologue);
            cfi_len = prologue.len;
            var current_pc: u32 = 8;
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
            const current_pc: u32 = prologue_base + 4;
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
        },
    }

    const fde_offset = cie.len;
    const fde_fixed_size = 4 + 4 + 8 + 8 + 1;
    const unaligned_size = try addUnwindSize(fde_offset, try addUnwindSize(fde_fixed_size, cfi_len));
    const total_size = try alignUnwindSize(unaligned_size, 8);
    const bytes = try allocator.alignedAlloc(u8, .@"8", total_size);
    errdefer allocator.free(bytes);
    @memset(bytes, 0); // trailing zero bytes are DW_CFA_nop padding
    @memcpy(bytes[0..cie.len], cie);

    const fde_length = total_size - fde_offset - 4;
    std.mem.writeInt(u32, bytes[fde_offset..][0..4], std.math.cast(u32, fde_length) orelse return error.NativeUnwindInfoTooLarge, .little);
    std.mem.writeInt(u32, bytes[fde_offset + 4 ..][0..4], std.math.cast(u32, fde_offset + 4) orelse return error.NativeUnwindInfoTooLarge, .little);
    const initial_location_offset = fde_offset + 8;
    const initial_location_address = @intFromPtr(&bytes[initial_location_offset]);
    const pc_delta = @as(i128, @intCast(artifact.pc_start)) - @as(i128, @intCast(initial_location_address));
    const pc_relative = std.math.cast(i64, pc_delta) orelse return error.NativeUnwindInfoTooLarge;
    std.mem.writeInt(i64, bytes[initial_location_offset..][0..8], pc_relative, .little);
    std.mem.writeInt(u64, bytes[fde_offset + 16 ..][0..8], artifact.code.len, .little);
    bytes[fde_offset + 24] = 0; // z augmentation payload length
    @memcpy(bytes[fde_offset + 25 ..][0..cfi_len], cfi_storage[0..cfi_len]);
    return .{ .bytes = bytes, .fde_offset = fde_offset };
}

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
