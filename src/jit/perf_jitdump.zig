//! Opt-in Linux perf jitdump publication.
//!
//! The writer follows `tools/perf/Documentation/jitdump-specification.txt`:
//! it creates the executable file mapping perf uses for discovery, appends
//! debug records before their matching load records, and closes the stream
//! only after every Owner using its Publisher has retired.

const std = @import("std");
const builtin = @import("builtin");
const observability = @import("native_observability.zig");

const magic: u32 = 0x4a695444; // "JiTD" in the producer's native endian.
const version: u32 = 1;

const RecordKind = enum(u32) {
    code_load = 0,
    code_move = 1,
    code_debug_info = 2,
    code_close = 3,
    code_unwinding_info = 4,
};

const FileHeader = extern struct {
    magic: u32,
    version: u32,
    total_size: u32,
    elf_machine: u32,
    reserved: u32,
    pid: u32,
    timestamp: u64,
    flags: u64,
};

const RecordHeader = extern struct {
    kind: RecordKind,
    total_size: u32,
    timestamp: u64,
};

const CodeLoad = extern struct {
    header: RecordHeader,
    pid: u32,
    tid: u32,
    vma: u64,
    code_address: u64,
    code_size: u64,
    code_index: u64,
};

const DebugInfo = extern struct {
    header: RecordHeader,
    code_address: u64,
    entry_count: u64,
};

const DebugEntry = extern struct {
    code_address: u64,
    line: u32,
    discriminator: u32,
};

const CodeUnwindingInfo = extern struct {
    header: RecordHeader,
    unwinding_size: u64,
    eh_frame_hdr_size: u64,
    mapped_size: u64,
};

comptime {
    if (@sizeOf(FileHeader) != 40 or @sizeOf(RecordHeader) != 16 or
        @sizeOf(CodeLoad) != 56 or @sizeOf(DebugInfo) != 32 or
        @sizeOf(DebugEntry) != 16 or @sizeOf(CodeUnwindingInfo) != 40)
        @compileError("jitdump records do not match the perf ABI");
}

pub const Stats = struct {
    load_records: u64,
    debug_records: u64,
    unwind_records: u64,
    bytes_written: u64,
    closed: bool,
    failed: bool,
};

/// One explicitly selected Linux perf stream. The caller must keep this value
/// at a stable address and must retire every Owner using `publisher()` before
/// calling `deinit`. The dump file intentionally remains on disk for
/// `perf inject --jit`; perf owns its eventual cleanup policy.
pub const Writer = struct {
    io: std.Io,
    file: std.Io.File,
    lock: std.atomic.Mutex = .unlocked,
    pid: u32,
    next_code_index: u64 = 1,
    load_records: u64 = 0,
    debug_records: u64 = 0,
    unwind_records: u64 = 0,
    bytes_written: u64 = @sizeOf(FileHeader),
    closed: bool = false,
    failed: bool = false,
    /// Retained perf discovery mmap, unmapped on `deinit()` (#201).
    marker: ?[]align(std.heap.page_size_min) u8 = null,

    pub const InitError = std.Io.File.OpenError || std.Io.File.Writer.Error ||
        std.posix.MMapError || error{ UnsupportedTarget, UnsupportedArchitecture };

    var next_writer_seq: std.atomic.Value(u32) = .init(0);

    /// Create `jit-<pid>.dump` (or `jit-<pid>-<seq>.dump` on collision) with
    /// exclusive semantics in `directory`. Exclusive creation prevents following
    /// a pre-existing symlink while supporting multiple/recreated writers in one
    /// process (#243).
    pub fn init(directory: std.Io.Dir, io: std.Io) InitError!Writer {
        return initWithSuffix(directory, io, null);
    }

    pub fn initWithSuffix(directory: std.Io.Dir, io: std.Io, suffix: ?[]const u8) InitError!Writer {
        if (comptime builtin.os.tag != .linux) return error.UnsupportedTarget;
        const pid: u32 = @intCast(std.os.linux.getpid());
        var name_buffer: [96]u8 = undefined;
        var name: []const u8 = undefined;
        var file: std.Io.File = undefined;
        if (suffix) |sfx| {
            name = std.fmt.bufPrint(&name_buffer, "jit-{d}-{s}.dump", .{ pid, sfx }) catch
                return error.NameTooLong;
            file = try directory.createFile(io, name, .{
                .read = true,
                .truncate = false,
                .exclusive = true,
            });
        } else {
            var attempt: usize = 0;
            while (true) : (attempt += 1) {
                name = if (attempt == 0)
                    std.fmt.bufPrint(&name_buffer, "jit-{d}.dump", .{pid}) catch unreachable
                else blk: {
                    const seq = next_writer_seq.fetchAdd(1, .monotonic) + 1;
                    break :blk std.fmt.bufPrint(&name_buffer, "jit-{d}-{d}.dump", .{ pid, seq }) catch unreachable;
                };
                file = directory.createFile(io, name, .{
                    .read = true,
                    .truncate = false,
                    .exclusive = true,
                }) catch |err| {
                    if (err == error.PathAlreadyExists and attempt < 64) continue;
                    return err;
                };
                break;
            }
        }
        errdefer file.close(io);
        errdefer directory.deleteFile(io, name) catch {};

        const header: FileHeader = .{
            .magic = magic,
            .version = version,
            .total_size = @sizeOf(FileHeader),
            .elf_machine = try elfMachine(builtin.cpu.arch),
            .reserved = 0,
            .pid = pid,
            .timestamp = timestamp(io),
            .flags = 0,
        };
        try file.writeStreamingAll(io, std.mem.asBytes(&header));

        // perf discovers jitdump streams through this executable file mapping.
        // Retain it until `deinit()` so perf can correlate events over the writer's lifetime (#201).
        const marker = try std.posix.mmap(
            null,
            std.heap.page_size_min,
            .{ .READ = true, .EXEC = true },
            .{ .TYPE = .PRIVATE },
            file.handle,
            0,
        );

        return .{ .io = io, .file = file, .pid = pid, .marker = marker };
    }

    pub fn publisher(self: *Writer) observability.Publisher {
        return .{
            .context = self,
            .publish_fn = publish,
            .unpublish_fn = unpublish,
        };
    }

    pub fn snapshot(self: *Writer) Stats {
        self.acquire();
        defer self.lock.unlock();
        return .{
            .load_records = self.load_records,
            .debug_records = self.debug_records,
            .unwind_records = self.unwind_records,
            .bytes_written = self.bytes_written,
            .closed = self.closed,
            .failed = self.failed,
        };
    }

    /// Emit the optional close marker, flush it, and release the descriptor.
    /// No Publisher callback may run after this function begins.
    pub fn deinit(self: *Writer) (std.Io.File.Writer.Error || std.Io.File.SyncError)!void {
        self.acquire();
        defer self.lock.unlock();
        std.debug.assert(!self.closed);
        self.closed = true;
        defer {
            if (self.marker) |m| {
                std.posix.munmap(m);
                self.marker = null;
            }
        }
        if (!self.failed) {
            const close_record: RecordHeader = .{
                .kind = .code_close,
                .total_size = @sizeOf(RecordHeader),
                .timestamp = timestamp(self.io),
            };
            self.file.writeStreamingAll(self.io, std.mem.asBytes(&close_record)) catch |err| {
                self.failed = true;
                self.file.close(self.io);
                return err;
            };
            self.bytes_written += @sizeOf(RecordHeader);
        }
        self.file.sync(self.io) catch |err| {
            self.failed = true;
            self.file.close(self.io);
            return err;
        };
        self.file.close(self.io);
    }

    fn acquire(self: *Writer) void {
        while (!self.lock.tryLock()) std.atomic.spinLoopHint();
    }

    fn publish(
        context: ?*anyopaque,
        allocator: std.mem.Allocator,
        artifact: observability.Artifact,
    ) observability.PublishError!?*anyopaque {
        const self: *Writer = @ptrCast(@alignCast(context.?));
        if (artifact.code.len == 0 or artifact.pc_start != @intFromPtr(artifact.code.ptr))
            return error.NativeCodePublicationFailed;

        self.acquire();
        defer self.lock.unlock();
        if (self.closed or self.failed) return error.NativeCodePublicationFailed;

        var encoded: std.ArrayListUnmanaged(u8) = .empty;
        defer encoded.deinit(allocator);
        var next_index = self.next_code_index;
        const counts = try appendArtifactRecords(
            &encoded,
            allocator,
            artifact,
            self.pid,
            linuxTid(),
            &next_index,
            timestamp(self.io),
        );
        self.file.writeStreamingAll(self.io, encoded.items) catch {
            // Roll back any partially written record so the jitdump stream remains
            // structurally intact up to the last complete record boundary.
            if (comptime builtin.os.tag == .linux) {
                if (std.math.cast(i64, self.bytes_written)) |trunc_len| {
                    _ = std.os.linux.ftruncate(self.file.handle, trunc_len);
                }
            }
            self.failed = true;
            return error.NativeCodePublicationFailed;
        };
        self.next_code_index = next_index;
        self.load_records +|= counts.loads;
        self.debug_records +|= counts.debugs;
        self.unwind_records +|= counts.unwinds;
        self.bytes_written +|= encoded.items.len;

        // jitdump has no unload record. Later address reuse is disambiguated by
        // a newer timestamped LOAD/code_index; no artifact storage is retained.
        return self;
    }

    fn unpublish(_: ?*anyopaque, _: *anyopaque) void {}
};

const RecordCounts = struct { loads: u64 = 0, debugs: u64 = 0, unwinds: u64 = 0 };

fn appendArtifactRecords(
    output: *std.ArrayListUnmanaged(u8),
    allocator: std.mem.Allocator,
    artifact: observability.Artifact,
    pid: u32,
    tid: u32,
    next_code_index: *u64,
    record_timestamp: u64,
) observability.PublishError!RecordCounts {
    return appendArtifactRecordsForArch(output, allocator, builtin.cpu.arch, artifact, pid, tid, next_code_index, record_timestamp);
}

fn appendArtifactRecordsForArch(
    output: *std.ArrayListUnmanaged(u8),
    allocator: std.mem.Allocator,
    arch: std.Target.Cpu.Arch,
    artifact: observability.Artifact,
    pid: u32,
    tid: u32,
    next_code_index: *u64,
    record_timestamp: u64,
) observability.PublishError!RecordCounts {
    if (std.mem.indexOfScalar(u8, artifact.symbol_name, 0) != null or
        std.mem.indexOfScalar(u8, artifact.source_url, 0) != null)
        return error.NativeCodePublicationFailed;
    var counts = RecordCounts{};

    // Emit JIT_CODE_UNWINDING_INFO ahead of JIT_CODE_LOAD per perf jitdump spec (#485 / #501 / #1174 / #201).
    // Prepend a 12-byte `.eh_frame_hdr` (version=1, eh_frame_ptr_enc=pcrel|sdata4,
    // fde_count_enc=udata4, table_enc=omit) before the zero-terminated `.eh_frame`,
    // and set `mapped_size = 0` because the unwind payload is serialized inline rather than mapped.
    if (try observability.buildEhFrameForArchWithEncoding(allocator, arch, artifact, .absptr)) |eh| {
        defer allocator.free(eh.bytes);
        var eh_frame_hdr: [12]u8 = .{
            1, // version
            0x1b, // DW_EH_PE_pcrel | DW_EH_PE_sdata4
            0x03, // DW_EH_PE_udata4
            0xff, // DW_EH_PE_omit (no binary search table)
            0, 0, 0, 0, // eh_frame_ptr relative to &eh_frame_hdr[4] (= +8)
            0, 0, 0, 0, // fde_count (= 1)
        };
        std.mem.writeInt(i32, eh_frame_hdr[4..8], 8, .little);
        std.mem.writeInt(u32, eh_frame_hdr[8..12], 1, .little);
        const unwinding_size = std.math.add(usize, eh_frame_hdr.len, eh.bytes.len) catch
            return error.NativeUnwindInfoTooLarge;
        const total_size = std.math.add(usize, @sizeOf(CodeUnwindingInfo), unwinding_size) catch
            return error.NativeUnwindInfoTooLarge;
        const unwind_rec: CodeUnwindingInfo = .{
            .header = .{
                .kind = .code_unwinding_info,
                .total_size = std.math.cast(u32, total_size) orelse return error.NativeUnwindInfoTooLarge,
                .timestamp = record_timestamp,
            },
            .unwinding_size = unwinding_size,
            .eh_frame_hdr_size = eh_frame_hdr.len,
            .mapped_size = 0,
        };
        try output.appendSlice(allocator, std.mem.asBytes(&unwind_rec));
        try output.appendSlice(allocator, &eh_frame_hdr);
        try output.appendSlice(allocator, eh.bytes);
        counts.unwinds = 1;
    }

    // Validate pc_locations ordering and count mapped source entries plus
    // closing sentinel entries for unmapped spans following a mapped span.
    var previous_offset: u32 = 0;
    var debug_entry_count: usize = 0;
    var sentinel_entry_count: usize = 0;
    var in_mapped_span = false;
    for (artifact.pc_locations, 0..) |location, index| {
        if (location.native_offset >= artifact.code.len or
            (index != 0 and location.native_offset <= previous_offset))
            return error.NativeCodePublicationFailed;
        previous_offset = location.native_offset;
        if (location.source) |source| {
            if (artifact.source_url.len != 0) {
                if (source.line == 0) return error.NativeCodePublicationFailed;
                debug_entry_count += 1;
                in_mapped_span = true;
            }
        } else if (in_mapped_span) {
            sentinel_entry_count += 1;
            in_mapped_span = false;
        }
    }

    // Per perf jitdump specification, emit ONE multi-entry JIT_CODE_DEBUG_INFO
    // record (when source mappings exist) followed by ONE full-function
    // JIT_CODE_LOAD record so JIT_CODE_UNWINDING_INFO applies to the entire
    // function rather than only the first sub-span.
    if (debug_entry_count != 0) {
        try appendDebugTable(output, allocator, artifact, record_timestamp, debug_entry_count, sentinel_entry_count);
        counts.debugs = 1;
    }
    try appendLoad(output, allocator, artifact, pid, tid, next_code_index, record_timestamp, 0, artifact.code.len);
    counts.loads = 1;
    return counts;
}

fn appendDebugTable(
    output: *std.ArrayListUnmanaged(u8),
    allocator: std.mem.Allocator,
    artifact: observability.Artifact,
    record_timestamp: u64,
    mapped_entry_count: usize,
    sentinel_entry_count: usize,
) observability.PublishError!void {
    const name_size = std.math.add(usize, artifact.source_url.len, 1) catch
        return error.NativeSymbolObjectTooLarge;
    const mapped_entry_size = std.math.add(usize, @sizeOf(DebugEntry), name_size) catch
        return error.NativeSymbolObjectTooLarge;
    const sentinel_entry_size = std.math.add(usize, @sizeOf(DebugEntry), 1) catch
        return error.NativeSymbolObjectTooLarge;
    const mapped_bytes = std.math.mul(usize, mapped_entry_size, mapped_entry_count) catch
        return error.NativeSymbolObjectTooLarge;
    const sentinel_bytes = std.math.mul(usize, sentinel_entry_size, sentinel_entry_count) catch
        return error.NativeSymbolObjectTooLarge;
    const entries_size = std.math.add(usize, mapped_bytes, sentinel_bytes) catch
        return error.NativeSymbolObjectTooLarge;
    const total_size = std.math.add(usize, @sizeOf(DebugInfo), entries_size) catch
        return error.NativeSymbolObjectTooLarge;
    const total_entries = std.math.add(usize, mapped_entry_count, sentinel_entry_count) catch
        return error.NativeSymbolObjectTooLarge;
    const record: DebugInfo = .{
        .header = .{
            .kind = .code_debug_info,
            .total_size = std.math.cast(u32, total_size) orelse return error.NativeSymbolObjectTooLarge,
            .timestamp = record_timestamp,
        },
        .code_address = artifact.pc_start,
        .entry_count = total_entries,
    };
    try output.appendSlice(allocator, std.mem.asBytes(&record));
    var in_mapped_span = false;
    for (artifact.pc_locations) |location| {
        const address = std.math.add(usize, artifact.pc_start, location.native_offset) catch
            return error.NativeCodePublicationFailed;
        if (location.source) |source| {
            const entry: DebugEntry = .{
                .code_address = address,
                .line = std.math.cast(u32, source.line) orelse return error.NativeSymbolObjectTooLarge,
                // perf's field is a discriminator, not a source column. Columns remain
                // available through the owned registry rather than being mislabeled.
                .discriminator = 0,
            };
            try output.appendSlice(allocator, std.mem.asBytes(&entry));
            try output.appendSlice(allocator, artifact.source_url);
            try output.append(allocator, 0);
            in_mapped_span = true;
        } else if (in_mapped_span) {
            // Closing sentinel entry stops perf from attributing trailing
            // unmapped epilogue/trampoline PCs to the last JS source line.
            const sentinel: DebugEntry = .{
                .code_address = address,
                .line = 0,
                .discriminator = 0,
            };
            try output.appendSlice(allocator, std.mem.asBytes(&sentinel));
            try output.append(allocator, 0);
            in_mapped_span = false;
        }
    }
}

fn appendLoad(
    output: *std.ArrayListUnmanaged(u8),
    allocator: std.mem.Allocator,
    artifact: observability.Artifact,
    pid: u32,
    tid: u32,
    next_code_index: *u64,
    record_timestamp: u64,
    start: usize,
    end: usize,
) observability.PublishError!void {
    if (end <= start or end > artifact.code.len or next_code_index.* == 0)
        return error.NativeCodePublicationFailed;
    const code = artifact.code[start..end];
    const name_size = std.math.add(usize, artifact.symbol_name.len, 1) catch
        return error.NativeSymbolObjectTooLarge;
    const fixed_size = std.math.add(usize, @sizeOf(CodeLoad), name_size) catch
        return error.NativeSymbolObjectTooLarge;
    const total_size = std.math.add(usize, fixed_size, code.len) catch
        return error.NativeSymbolObjectTooLarge;
    const address = std.math.add(usize, artifact.pc_start, start) catch
        return error.NativeCodePublicationFailed;
    const record: CodeLoad = .{
        .header = .{
            .kind = .code_load,
            .total_size = std.math.cast(u32, total_size) orelse return error.NativeSymbolObjectTooLarge,
            .timestamp = record_timestamp,
        },
        .pid = pid,
        .tid = tid,
        .vma = address,
        .code_address = address,
        .code_size = code.len,
        .code_index = next_code_index.*,
    };
    next_code_index.* +%= 1;
    if (next_code_index.* == 0) return error.NativeCodePublicationFailed;
    try output.appendSlice(allocator, std.mem.asBytes(&record));
    try output.appendSlice(allocator, artifact.symbol_name);
    try output.append(allocator, 0);
    try output.appendSlice(allocator, code);
}

fn timestamp(io: std.Io) u64 {
    if (comptime builtin.os.tag == .linux) {
        // Match `perf record -k mono` (CLOCK_MONOTONIC) so jitdump timestamps
        // stay synchronized with perf samples across suspend/resume.
        var ts: std.os.linux.timespec = undefined;
        if (std.os.linux.clock_gettime(.MONOTONIC, &ts) == 0) {
            const total = @as(i128, ts.sec) * std.time.ns_per_s + @as(i128, ts.nsec);
            return @intCast(@max(total, 0));
        }
    }
    return @intCast(@max(std.Io.Timestamp.now(io, .awake).nanoseconds, 0));
}

fn linuxTid() u32 {
    if (comptime builtin.os.tag == .linux) return @intCast(std.os.linux.gettid());
    return 0;
}

fn elfMachine(arch: std.Target.Cpu.Arch) error{UnsupportedArchitecture}!u32 {
    return switch (arch) {
        .x86_64 => 62, // EM_X86_64
        .aarch64 => 183, // EM_AARCH64
        else => error.UnsupportedArchitecture,
    };
}

test "perf jitdump encodes exact source and unmapped spans" {
    var code = [_]u8{ 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88 };
    const locations = [_]observability.PcLocation{
        .{ .native_offset = 0 },
        .{ .native_offset = 2, .bytecode_offset = 7, .source = .{ .byte_offset = 10, .line = 23, .column = 4 } },
        .{ .native_offset = 6 },
    };
    const artifact: observability.Artifact = .{
        .kind = .optimizer,
        .pc_start = @intFromPtr(&code),
        .code = &code,
        .symbol_name = "zig_js_optimizer_4_target",
        .function_name = "target",
        .function_identity = 9,
        .script_id = 3,
        .source_url = "target.js",
        .source_byte_offset = 0,
        .source_line = 20,
        .source_column = 1,
        .pc_locations = &locations,
    };
    var bytes: std.ArrayListUnmanaged(u8) = .empty;
    defer bytes.deinit(std.testing.allocator);
    var next_index: u64 = 1;
    const counts = try appendArtifactRecords(&bytes, std.testing.allocator, artifact, 41, 42, &next_index, 99);
    try std.testing.expectEqual(@as(u64, 1), counts.loads);
    try std.testing.expectEqual(@as(u64, 1), counts.debugs);
    try std.testing.expectEqual(@as(u64, 2), next_index);

    var cursor: usize = 0;
    const debug: *align(1) const DebugInfo = @ptrCast(&bytes.items[cursor]);
    try std.testing.expectEqual(RecordKind.code_debug_info, debug.header.kind);
    try std.testing.expectEqual(@as(u64, @intFromPtr(&code)), debug.code_address);
    // Entry 0 maps [2..6) to line 23; Entry 1 closes the span at offset 6 with line 0.
    try std.testing.expectEqual(@as(u64, 2), debug.entry_count);
    const entry: *align(1) const DebugEntry = @ptrCast(&bytes.items[cursor + @sizeOf(DebugInfo)]);
    try std.testing.expectEqual(@as(u64, @intFromPtr(&code) + 2), entry.code_address);
    try std.testing.expectEqual(@as(u32, 23), entry.line);
    try std.testing.expectEqual(@as(u32, 0), entry.discriminator);
    const sentinel_off = cursor + @sizeOf(DebugInfo) + @sizeOf(DebugEntry) + artifact.source_url.len + 1;
    const sentinel: *align(1) const DebugEntry = @ptrCast(&bytes.items[sentinel_off]);
    try std.testing.expectEqual(@as(u64, @intFromPtr(&code) + 6), sentinel.code_address);
    try std.testing.expectEqual(@as(u32, 0), sentinel.line);
    cursor += debug.header.total_size;

    const full_load: *align(1) const CodeLoad = @ptrCast(&bytes.items[cursor]);
    try std.testing.expectEqual(RecordKind.code_load, full_load.header.kind);
    try std.testing.expectEqual(@as(u64, code.len), full_load.code_size);
    try std.testing.expectEqual(@as(u64, @intFromPtr(&code)), full_load.code_address);
    cursor += full_load.header.total_size;
    try std.testing.expectEqual(bytes.items.len, cursor);
}

test "perf jitdump rejects unsorted or out of range PC maps" {
    var code = [_]u8{ 1, 2, 3, 4 };
    const locations = [_]observability.PcLocation{
        .{ .native_offset = 2 },
        .{ .native_offset = 2 },
    };
    const artifact: observability.Artifact = .{
        .kind = .baseline,
        .pc_start = @intFromPtr(&code),
        .code = &code,
        .symbol_name = "bad",
        .function_name = "bad",
        .function_identity = 1,
        .script_id = 1,
        .source_url = "bad.js",
        .source_byte_offset = 0,
        .source_line = 1,
        .source_column = 1,
        .pc_locations = &locations,
    };
    var bytes: std.ArrayListUnmanaged(u8) = .empty;
    defer bytes.deinit(std.testing.allocator);
    var next_index: u64 = 1;
    try std.testing.expectError(
        error.NativeCodePublicationFailed,
        appendArtifactRecords(&bytes, std.testing.allocator, artifact, 1, 1, &next_index, 1),
    );
}

test "perf jitdump keeps a leading unmapped span and rejects embedded NUL" {
    var code = [_]u8{ 1, 2, 3, 4 };
    const locations = [_]observability.PcLocation{
        .{ .native_offset = 2, .bytecode_offset = 1, .source = .{ .byte_offset = 1, .line = 2, .column = 1 } },
    };
    var artifact: observability.Artifact = .{
        .kind = .baseline,
        .pc_start = @intFromPtr(&code),
        .code = &code,
        .symbol_name = "leading",
        .function_name = "leading",
        .function_identity = 1,
        .script_id = 1,
        .source_url = "leading.js",
        .source_byte_offset = 0,
        .source_line = 1,
        .source_column = 1,
        .pc_locations = &locations,
    };
    var bytes: std.ArrayListUnmanaged(u8) = .empty;
    defer bytes.deinit(std.testing.allocator);
    var next_index: u64 = 1;
    const counts = try appendArtifactRecords(&bytes, std.testing.allocator, artifact, 1, 1, &next_index, 1);
    try std.testing.expectEqual(@as(u64, 1), counts.loads);
    try std.testing.expectEqual(@as(u64, 1), counts.debugs);
    const debug: *align(1) const DebugInfo = @ptrCast(&bytes.items[0]);
    try std.testing.expectEqual(RecordKind.code_debug_info, debug.header.kind);
    const load: *align(1) const CodeLoad = @ptrCast(&bytes.items[debug.header.total_size]);
    try std.testing.expectEqual(RecordKind.code_load, load.header.kind);
    try std.testing.expectEqual(@as(u64, code.len), load.code_size);
    try std.testing.expectEqual(@as(u64, @intFromPtr(&code)), load.code_address);

    bytes.clearRetainingCapacity();
    next_index = 1;
    artifact.symbol_name = "bad\x00symbol";
    try std.testing.expectError(
        error.NativeCodePublicationFailed,
        appendArtifactRecords(&bytes, std.testing.allocator, artifact, 1, 1, &next_index, 1),
    );
}

test "perf jitdump uses declared ELF machine values" {
    try std.testing.expectEqual(@as(u32, 62), try elfMachine(.x86_64));
    try std.testing.expectEqual(@as(u32, 183), try elfMachine(.aarch64));
    try std.testing.expectError(error.UnsupportedArchitecture, elfMachine(.wasm32));
}

test "perf jitdump Linux writer owns discovery and close lifecycle" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var writer = Writer.init(temporary.dir, std.testing.io) catch |err| switch (err) {
        // The adapter must report a noexec filesystem rather than silently
        // producing a dump that perf cannot discover.
        error.PermissionDenied => return error.SkipZigTest,
        else => return err,
    };
    var code = [_]u8{ 0xc3, 0x90 };
    const artifact: observability.Artifact = .{
        .kind = .baseline,
        .pc_start = @intFromPtr(&code),
        .code = &code,
        .symbol_name = "zig_js_baseline_1_linuxFixture",
        .function_name = "linuxFixture",
        .function_identity = 1,
        .script_id = 1,
        .source_url = "linux-fixture.js",
        .source_byte_offset = 0,
        .source_line = 1,
        .source_column = 1,
    };
    var publication = (try writer.publisher().publish(std.testing.allocator, artifact)) orelse
        return error.TestExpectedPublication;
    publication.deinit();
    const before_close = writer.snapshot();
    try std.testing.expectEqual(@as(u64, 1), before_close.load_records);
    try std.testing.expectEqual(@as(u64, 0), before_close.debug_records);
    try std.testing.expect(!before_close.closed and !before_close.failed);
    try writer.deinit();
    const after_close = writer.snapshot();
    try std.testing.expect(after_close.closed and !after_close.failed);
    try std.testing.expectEqual(before_close.bytes_written + @sizeOf(RecordHeader), after_close.bytes_written);
}

test "perf jitdump emits JIT_CODE_UNWINDING_INFO ahead of JIT_CODE_LOAD for AArch64 and x86-64 (#485 / #501 / #1174)" {
    const alloc = std.testing.allocator;

    // 1. AArch64 frame-pointer artifact
    var arm_code = [_]u8{
        0xfd, 0x7b, 0xbf, 0xa9,
        0xfd, 0x03, 0x00, 0x91,
        0x00, 0x00, 0x80, 0x52,
        0xfd, 0x7b, 0xc1, 0xa8,
        0xc0, 0x03, 0x5f, 0xd6,
    };
    const arm_art: observability.Artifact = .{
        .kind = .wasm_optimizer,
        .pc_start = @intFromPtr(&arm_code),
        .code = &arm_code,
        .symbol_name = "zig_js_wasm_opt_1_arm",
        .function_name = "arm",
        .function_identity = 1,
        .script_id = 1,
        .source_url = "wasm",
        .source_byte_offset = 0,
        .source_line = 1,
        .source_column = 1,
        .unwind = .{ .aarch64_frame_pointer = .{ .epilogue_offset = 12, .saved_gpr_count = 0 } },
    };
    var bytes: std.ArrayListUnmanaged(u8) = .empty;
    defer bytes.deinit(alloc);
    var next_idx: u64 = 1;
    const arm_counts = try appendArtifactRecordsForArch(&bytes, alloc, .aarch64, arm_art, 10, 11, &next_idx, 55);
    try std.testing.expectEqual(@as(u64, 1), arm_counts.unwinds);
    try std.testing.expectEqual(@as(u64, 1), arm_counts.loads);

    const uw1: *align(1) const CodeUnwindingInfo = @ptrCast(&bytes.items[0]);
    try std.testing.expectEqual(RecordKind.code_unwinding_info, uw1.header.kind);
    try std.testing.expect(uw1.unwinding_size > 24);
    try std.testing.expectEqual(@as(u32, @intCast(@sizeOf(CodeUnwindingInfo) + uw1.unwinding_size)), uw1.header.total_size);
    const ld1: *align(1) const CodeLoad = @ptrCast(&bytes.items[uw1.header.total_size]);
    try std.testing.expectEqual(RecordKind.code_load, ld1.header.kind);
    try std.testing.expectEqual(@as(u64, arm_code.len), ld1.code_size);
    try std.testing.expectEqual(bytes.items.len, uw1.header.total_size + ld1.header.total_size);

    // 2. x86-64 CET frame-pointer artifact
    var x64_code = [_]u8{
        0xf3, 0x0f, 0x1e, 0xfa, // endbr64
        0x55, // push rbp
        0x48, 0x89, 0xe5, // mov rbp, rsp
        0x31, 0xc0, // xor eax, eax
        0x5d, // pop rbp (epilogue_offset = 10)
        0xc3, // ret
    };
    const x64_art: observability.Artifact = .{
        .kind = .wasm_baseline,
        .pc_start = @intFromPtr(&x64_code),
        .code = &x64_code,
        .symbol_name = "zig_js_wasm_base_2_x64",
        .function_name = "x64",
        .function_identity = 2,
        .script_id = 1,
        .source_url = "wasm",
        .source_byte_offset = 0,
        .source_line = 1,
        .source_column = 1,
        .unwind = .{ .x86_64_frame_pointer = .{ .epilogue_offset = 10, .saved_gpr_count = 0 } },
    };
    bytes.clearRetainingCapacity();
    const x64_counts = try appendArtifactRecordsForArch(&bytes, alloc, .x86_64, x64_art, 10, 11, &next_idx, 56);
    try std.testing.expectEqual(@as(u64, 1), x64_counts.unwinds);
    try std.testing.expectEqual(@as(u64, 1), x64_counts.loads);
    const uw2: *align(1) const CodeUnwindingInfo = @ptrCast(&bytes.items[0]);
    try std.testing.expectEqual(RecordKind.code_unwinding_info, uw2.header.kind);
    try std.testing.expectEqual(@as(u64, 0), uw2.mapped_size);
    try std.testing.expectEqual(@as(u64, 12), uw2.eh_frame_hdr_size);
    try std.testing.expectEqual(@as(u8, 0x10), bytes.items[@sizeOf(CodeUnwindingInfo) + @as(usize, @intCast(uw2.eh_frame_hdr_size)) + 14]); // RIP column 16
    const ld2: *align(1) const CodeLoad = @ptrCast(&bytes.items[uw2.header.total_size]);
    try std.testing.expectEqual(RecordKind.code_load, ld2.header.kind);
    try std.testing.expectEqual(bytes.items.len, uw2.header.total_size + ld2.header.total_size);
}
