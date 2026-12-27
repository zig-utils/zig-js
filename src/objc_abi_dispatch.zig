//! Owned Objective-C native-call ABI lowering (#463).
//!
//! Objective-C supplies already-converted values and a scratch region. This
//! module classifies the pinned scalar/Foundation types according to Darwin
//! AArch64 or x86-64, packs register/stack state, and calls a tiny assembly
//! leaf. Unsupported descriptors fail before the target function is entered.

const std = @import("std");
const builtin = @import("builtin");

const Kind = enum(u32) {
    void,
    sint8,
    uint8,
    sint16,
    uint16,
    sint32,
    uint32,
    sint64,
    uint64,
    float,
    double,
    pointer,
    point,
    size,
    rect,
    range,
};

const Storage = extern union {
    raw: [32]u8,
    alignment: u64,
};

const Argument = extern struct {
    kind: u32,
    value: Storage,
};

const Call = extern struct {
    function: ?*const anyopaque,
    arguments: ?[*]const Argument,
    argument_count: usize,
    return_kind: u32,
    scratch: ?[*]u8,
    scratch_capacity: usize,
    result: ?*Storage,
};

fn parseKind(raw: u32) ?Kind {
    if (raw > @intFromEnum(Kind.range)) return null;
    return @enumFromInt(raw);
}

const Status = enum(i32) {
    ok = 0,
    invalid_descriptor = 1,
    unsupported_architecture = 2,
    insufficient_scratch = 3,
};

// Kept deliberately plain so both assembly files have one stable layout.
const NativeFrame = extern struct {
    function: usize, // 0
    stack: [*]u8, // 8
    stack_len: usize, // 16
    sret: usize, // 24
    gpr: [8]u64, // 32
    fpr: [8][2]u64, // 96
    ret_gpr: [2]u64, // 224
    ret_fpr: [4][2]u64, // 240
};

comptime {
    if (@sizeOf(Storage) != 32 or @alignOf(Storage) != 8) @compileError("Objective-C storage ABI drift");
    if (@offsetOf(Argument, "value") != 8 or @sizeOf(Argument) != 40) @compileError("Objective-C argument ABI drift");
    if (@offsetOf(Call, "arguments") != 8 or @offsetOf(Call, "argument_count") != 16 or
        @offsetOf(Call, "return_kind") != 24 or @offsetOf(Call, "scratch") != 32 or
        @offsetOf(Call, "scratch_capacity") != 40 or @offsetOf(Call, "result") != 48 or
        @sizeOf(Call) != 56) @compileError("Objective-C call descriptor ABI drift");
    if (@offsetOf(NativeFrame, "gpr") != 32 or @offsetOf(NativeFrame, "fpr") != 96 or
        @offsetOf(NativeFrame, "ret_gpr") != 224 or @offsetOf(NativeFrame, "ret_fpr") != 240 or
        @sizeOf(NativeFrame) != 304) @compileError("Objective-C assembly frame ABI drift");
}

extern fn ZJSObjCNativeInvokeAsm(frame: *NativeFrame) callconv(.c) void;

fn kindSize(kind: Kind) usize {
    return switch (kind) {
        .void => 0,
        .sint8, .uint8 => 1,
        .sint16, .uint16 => 2,
        .sint32, .uint32, .float => 4,
        .sint64, .uint64, .double, .pointer => 8,
        .point, .size, .range => 16,
        .rect => 32,
    };
}

fn isInteger(kind: Kind) bool {
    return switch (kind) {
        .sint8, .uint8, .sint16, .uint16, .sint32, .uint32, .sint64, .uint64, .pointer => true,
        else => false,
    };
}

fn storageBytes(storage: *const Storage) []const u8 {
    return @as([*]const u8, @ptrCast(storage))[0..@sizeOf(Storage)];
}

fn storageBytesMut(storage: *Storage) []u8 {
    return @as([*]u8, @ptrCast(storage))[0..@sizeOf(Storage)];
}

fn laneBytes(lane: *[2]u64) []u8 {
    return @as([*]u8, @ptrCast(lane))[0..16];
}

fn scalarBits(kind: Kind, storage: *const Storage) u64 {
    const bytes = storageBytes(storage);
    return switch (kind) {
        .sint8 => @bitCast(@as(i64, @as(i8, @bitCast(bytes[0])))),
        .uint8 => bytes[0],
        .sint16 => @bitCast(@as(i64, std.mem.readInt(i16, bytes[0..2], .little))),
        .uint16 => std.mem.readInt(u16, bytes[0..2], .little),
        .sint32 => @bitCast(@as(i64, std.mem.readInt(i32, bytes[0..4], .little))),
        .uint32 => std.mem.readInt(u32, bytes[0..4], .little),
        .sint64, .uint64, .pointer => std.mem.readInt(u64, bytes[0..8], .little),
        else => unreachable,
    };
}

const StackBuilder = struct {
    bytes: []u8,
    len: usize = 0,

    /// Darwin ARM64 packs non-variadic sub-8-byte stack arguments at their
    /// natural alignment without rounding each argument's end up to 8 bytes
    /// (Apple ARM64 ABI / #1256).
    fn pushPacked(self: *StackBuilder, source: []const u8, alignment: usize) bool {
        const start = std.mem.alignForward(usize, self.len, alignment);
        const end = std.math.add(usize, start, source.len) catch return false;
        if (end > self.bytes.len) return false;
        @memset(self.bytes[self.len..start], 0);
        @memcpy(self.bytes[start..end], source);
        self.len = end;
        return true;
    }

    /// System V AMD64 pads every spilled stack parameter to an 8-byte slot.
    fn pushSlot8(self: *StackBuilder, source: []const u8, alignment: usize) bool {
        const start = std.mem.alignForward(usize, self.len, alignment);
        const unaligned_end = std.math.add(usize, start, source.len) catch return false;
        const end = std.mem.alignForward(usize, unaligned_end, 8);
        if (end > self.bytes.len) return false;
        @memset(self.bytes[self.len..end], 0);
        @memcpy(self.bytes[start..unaligned_end], source);
        self.len = end;
        return true;
    }

    /// Pad total stacked-argument size to 16 bytes and zero trailing slack so
    /// the assembly 8-byte-chunk copy never reads uninitialized scratch bytes.
    fn finishAligned16(self: *StackBuilder) ?usize {
        const aligned = std.mem.alignForward(usize, self.len, 16);
        if (aligned > self.bytes.len) return null;
        @memset(self.bytes[self.len..aligned], 0);
        self.len = aligned;
        return aligned;
    }
};

fn putFpr(frame: *NativeFrame, index: usize, source: []const u8) void {
    @memset(laneBytes(&frame.fpr[index]), 0);
    @memcpy(laneBytes(&frame.fpr[index])[0..source.len], source);
}

fn lowerArm64(call: *const Call, frame: *NativeFrame, stack: *StackBuilder) Status {
    var gpr_index: usize = 0;
    var fpr_index: usize = 0;
    const args: []const Argument = if (call.argument_count == 0) &.{} else (call.arguments orelse return .invalid_descriptor)[0..call.argument_count];
    for (args) |*argument| {
        const kind = parseKind(argument.kind) orelse return .invalid_descriptor;
        const bytes = storageBytes(&argument.value);
        if (isInteger(kind)) {
            const size = kindSize(kind);
            if (gpr_index < 8) {
                frame.gpr[gpr_index] = scalarBits(kind, &argument.value);
                gpr_index += 1;
            } else if (!stack.pushPacked(bytes[0..size], size)) return .insufficient_scratch;
            continue;
        }
        switch (kind) {
            .float, .double => {
                const size = kindSize(kind);
                if (fpr_index < 8) {
                    putFpr(frame, fpr_index, bytes[0..size]);
                    fpr_index += 1;
                } else if (!stack.pushPacked(bytes[0..size], size)) return .insufficient_scratch;
            },
            .point, .size => {
                if (fpr_index + 2 <= 8) {
                    putFpr(frame, fpr_index, bytes[0..8]);
                    putFpr(frame, fpr_index + 1, bytes[8..16]);
                    fpr_index += 2;
                } else {
                    fpr_index = 8;
                    if (!stack.pushPacked(bytes[0..16], 8)) return .insufficient_scratch;
                }
            },
            .rect => {
                if (fpr_index + 4 <= 8) {
                    for (0..4) |lane| putFpr(frame, fpr_index + lane, bytes[lane * 8 .. lane * 8 + 8]);
                    fpr_index += 4;
                } else {
                    fpr_index = 8;
                    if (!stack.pushPacked(bytes[0..32], 8)) return .insufficient_scratch;
                }
            },
            .range => {
                if (gpr_index + 2 <= 8) {
                    frame.gpr[gpr_index] = std.mem.readInt(u64, bytes[0..8], .little);
                    frame.gpr[gpr_index + 1] = std.mem.readInt(u64, bytes[8..16], .little);
                    gpr_index += 2;
                } else {
                    // AAPCS64 rule C.12: a composite that cannot fit wholly in
                    // the remaining argument registers starts on the stack.
                    gpr_index = 8;
                    if (!stack.pushPacked(bytes[0..16], 8)) return .insufficient_scratch;
                }
            },
            .void => return .invalid_descriptor,
            else => unreachable,
        }
    }
    frame.stack_len = stack.finishAligned16() orelse return .insufficient_scratch;
    return .ok;
}

fn lowerX86_64(call: *const Call, return_kind: Kind, result_ptr: *Storage, frame: *NativeFrame, stack: *StackBuilder) Status {
    var gpr_index: usize = 0;
    var fpr_index: usize = 0;
    if (return_kind == .rect) {
        frame.sret = @intFromPtr(result_ptr);
        frame.gpr[0] = frame.sret;
        gpr_index = 1;
    }
    const args: []const Argument = if (call.argument_count == 0) &.{} else (call.arguments orelse return .invalid_descriptor)[0..call.argument_count];
    for (args) |*argument| {
        const kind = parseKind(argument.kind) orelse return .invalid_descriptor;
        const bytes = storageBytes(&argument.value);
        if (isInteger(kind)) {
            if (gpr_index < 6) {
                frame.gpr[gpr_index] = scalarBits(kind, &argument.value);
                gpr_index += 1;
            } else if (!stack.pushSlot8(bytes[0..kindSize(kind)], 8)) return .insufficient_scratch;
            continue;
        }
        switch (kind) {
            .float, .double => {
                if (fpr_index < 8) {
                    putFpr(frame, fpr_index, bytes[0..kindSize(kind)]);
                    fpr_index += 1;
                } else if (!stack.pushSlot8(bytes[0..kindSize(kind)], 8)) return .insufficient_scratch;
            },
            .point, .size => {
                if (fpr_index + 2 <= 8) {
                    putFpr(frame, fpr_index, bytes[0..8]);
                    putFpr(frame, fpr_index + 1, bytes[8..16]);
                    fpr_index += 2;
                } else if (!stack.pushSlot8(bytes[0..16], 8)) return .insufficient_scratch;
            },
            .range => {
                if (gpr_index + 2 <= 6) {
                    frame.gpr[gpr_index] = std.mem.readInt(u64, bytes[0..8], .little);
                    frame.gpr[gpr_index + 1] = std.mem.readInt(u64, bytes[8..16], .little);
                    gpr_index += 2;
                } else {
                    // System V AMD64 §3.2.3: when a multi-eightbyte aggregate
                    // cannot fit in remaining GPRs, the whole argument goes to
                    // the stack and register allocation reverts (do NOT burn r9!).
                    if (!stack.pushSlot8(bytes[0..16], 8)) return .insufficient_scratch;
                }
            },
            // Darwin x86-64 classifies aggregates larger than two eightbytes
            // as MEMORY, both for methods and block invoke functions.
            .rect => if (!stack.pushSlot8(bytes[0..32], 8)) return .insufficient_scratch,
            .void => return .invalid_descriptor,
            else => unreachable,
        }
    }
    frame.stack_len = stack.finishAligned16() orelse return .insufficient_scratch;
    return .ok;
}

fn copyReturns(return_kind: Kind, result_ptr: *Storage, frame: *const NativeFrame) void {
    const output = storageBytesMut(result_ptr);
    if (builtin.cpu.arch == .x86_64 and return_kind == .rect) return;
    switch (return_kind) {
        .void => {},
        .sint8, .uint8, .sint16, .uint16, .sint32, .uint32, .sint64, .uint64, .pointer => {
            @memcpy(output[0..8], std.mem.asBytes(&frame.ret_gpr[0]));
        },
        .float => @memcpy(output[0..4], @as([*]const u8, @ptrCast(&frame.ret_fpr[0]))[0..4]),
        .double => @memcpy(output[0..8], @as([*]const u8, @ptrCast(&frame.ret_fpr[0]))[0..8]),
        .point, .size => {
            @memcpy(output[0..8], @as([*]const u8, @ptrCast(&frame.ret_fpr[0]))[0..8]);
            @memcpy(output[8..16], @as([*]const u8, @ptrCast(&frame.ret_fpr[1]))[0..8]);
        },
        .rect => {
            for (0..4) |lane| @memcpy(output[lane * 8 .. lane * 8 + 8], @as([*]const u8, @ptrCast(&frame.ret_fpr[lane]))[0..8]);
        },
        .range => {
            @memcpy(output[0..8], std.mem.asBytes(&frame.ret_gpr[0]));
            @memcpy(output[8..16], std.mem.asBytes(&frame.ret_gpr[1]));
        },
    }
}

export fn ZJSObjCNativeCall(call: ?*Call) callconv(.c) Status {
    const c = call orelse return .invalid_descriptor;
    if (c.function == null) return .invalid_descriptor;
    const result_ptr = c.result orelse return .invalid_descriptor;
    const return_kind = parseKind(c.return_kind) orelse return .invalid_descriptor;
    if (c.argument_count > 0 and c.arguments == null) return .invalid_descriptor;
    if (c.scratch_capacity > 0 and c.scratch == null) return .invalid_descriptor;
    if (builtin.os.tag != .macos or (builtin.cpu.arch != .aarch64 and builtin.cpu.arch != .x86_64))
        return .unsupported_architecture;

    @memset(storageBytesMut(result_ptr), 0);
    var frame: NativeFrame = std.mem.zeroes(NativeFrame);
    frame.function = @intFromPtr(c.function.?);
    const scratch_slice: []u8 = if (c.scratch_capacity == 0) &.{} else c.scratch.?[0..c.scratch_capacity];
    frame.stack = if (c.scratch) |s| s else @ptrFromInt(16);
    var stack = StackBuilder{ .bytes = scratch_slice };
    const status = if (builtin.cpu.arch == .aarch64)
        lowerArm64(c, &frame, &stack)
    else
        lowerX86_64(c, return_kind, result_ptr, &frame, &stack);
    if (status != .ok) return status;
    ZJSObjCNativeInvokeAsm(&frame);
    copyReturns(return_kind, result_ptr, &frame);
    return .ok;
}

// ---- Unit Tests (architecture-independent ABI layout verification) ----------

fn makeArg(kind: Kind, raw_bytes: []const u8, poison: u8) Argument {
    var arg = Argument{
        .kind = @intFromEnum(kind),
        .value = .{ .raw = @splat(poison) },
    };
    @memcpy(arg.value.raw[0..raw_bytes.len], raw_bytes);
    return arg;
}

test "objc_abi_dispatch: Darwin ARM64 packs spilled sub-8-byte integers and floats at natural alignment and sign-extends dirty GPR padding (#463 / #1256)" {
    var args: [20]Argument = undefined;
    for (0..8) |i| {
        const v: u64 = @intCast(i + 1);
        args[i] = makeArg(.uint64, std.mem.asBytes(&v), 0xaa);
    }
    // Replace arg 0 with a negative sint8 in dirty 0xAA storage to verify sign-extension.
    const neg5: i8 = -5;
    args[0] = makeArg(.sint8, std.mem.asBytes(&neg5), 0xaa);

    // Spilled integers after 8 GPRs: int8(-5)@0, uint8(42)@1, int16(-1234)@2, int32(-99999)@4, uint64@8
    const s1: u8 = 42;
    const s2: i16 = -1234;
    const s3: i32 = -99999;
    const s4: u64 = 0x1122_3344_5566_7788;
    args[8] = makeArg(.sint8, std.mem.asBytes(&neg5), 0xaa);
    args[9] = makeArg(.uint8, std.mem.asBytes(&s1), 0xaa);
    args[10] = makeArg(.sint16, std.mem.asBytes(&s2), 0xaa);
    args[11] = makeArg(.sint32, std.mem.asBytes(&s3), 0xaa);
    args[12] = makeArg(.uint64, std.mem.asBytes(&s4), 0xaa);

    // 7 floats/doubles fill v0..v6, leaving v7 -> wait: fill v0..v7 (8 doubles) so float spills too!
    var args2: [24]Argument = undefined;
    @memcpy(args2[0..13], args[0..13]);
    for (0..8) |i| {
        const d: f64 = @floatFromInt(i);
        args2[13 + i] = makeArg(.double, std.mem.asBytes(&d), 0xaa);
    }
    const fs0: f32 = 1.5;
    const fs1: f32 = 2.25;
    const fs2: f64 = 9.75;
    args2[21] = makeArg(.float, std.mem.asBytes(&fs0), 0xaa);
    args2[22] = makeArg(.float, std.mem.asBytes(&fs1), 0xaa);
    args2[23] = makeArg(.double, std.mem.asBytes(&fs2), 0xaa);

    var scratch: [64]u8 = @splat(0xdd);
    var res: Storage = std.mem.zeroes(Storage);
    const call = Call{
        .function = @ptrFromInt(0x1000),
        .arguments = &args2,
        .argument_count = args2.len,
        .return_kind = @intFromEnum(Kind.uint64),
        .scratch = &scratch,
        .scratch_capacity = scratch.len,
        .result = &res,
    };
    var frame: NativeFrame = std.mem.zeroes(NativeFrame);
    var stack = StackBuilder{ .bytes = &scratch };
    try std.testing.expectEqual(Status.ok, lowerArm64(&call, &frame, &stack));

    // arg 0 sign-extended cleanly from dirty 0xAA union storage:
    try std.testing.expectEqual(@as(u64, @bitCast(@as(i64, -5))), frame.gpr[0]);
    // All 8 spilled arguments pack into exactly 32 bytes (matching clang -O1 -S):
    try std.testing.expectEqual(@as(usize, 32), frame.stack_len);
    try std.testing.expectEqual(@as(i8, -5), @as(i8, @bitCast(scratch[0])));
    try std.testing.expectEqual(@as(u8, 42), scratch[1]);
    try std.testing.expectEqual(@as(i16, -1234), std.mem.readInt(i16, scratch[2..4], .little));
    try std.testing.expectEqual(@as(i32, -99999), std.mem.readInt(i32, scratch[4..8], .little));
    try std.testing.expectEqual(@as(u64, 0x1122_3344_5566_7788), std.mem.readInt(u64, scratch[8..16], .little));
    try std.testing.expectEqual(@as(u32, @bitCast(@as(f32, 1.5))), std.mem.readInt(u32, scratch[16..20], .little));
    try std.testing.expectEqual(@as(u32, @bitCast(@as(f32, 2.25))), std.mem.readInt(u32, scratch[20..24], .little));
    try std.testing.expectEqual(@as(u64, @bitCast(@as(f64, 9.75))), std.mem.readInt(u64, scratch[24..32], .little));
}

test "objc_abi_dispatch: Darwin x86-64 reverts GPR allocation when NSRange spills so trailing integer still uses r9 (#463 / #1256)" {
    var args: [7]Argument = undefined;
    for (0..5) |i| {
        const v: u64 = @intCast(i + 1);
        args[i] = makeArg(.uint64, std.mem.asBytes(&v), 0xee);
    }
    var range_bytes: [16]u8 = undefined;
    std.mem.writeInt(u64, range_bytes[0..8], 100, .little);
    std.mem.writeInt(u64, range_bytes[8..16], 200, .little);
    args[5] = makeArg(.range, &range_bytes, 0xee);
    const tail: u64 = 999;
    args[6] = makeArg(.uint64, std.mem.asBytes(&tail), 0xee);

    var scratch: [64]u8 = @splat(0xcc);
    var res: Storage = std.mem.zeroes(Storage);
    const call = Call{
        .function = @ptrFromInt(0x1000),
        .arguments = &args,
        .argument_count = args.len,
        .return_kind = @intFromEnum(Kind.uint64),
        .scratch = &scratch,
        .scratch_capacity = scratch.len,
        .result = &res,
    };
    var frame: NativeFrame = std.mem.zeroes(NativeFrame);
    var stack = StackBuilder{ .bytes = &scratch };
    try std.testing.expectEqual(Status.ok, lowerX86_64(&call, .uint64, &res, &frame, &stack));

    // rdi..r8 hold 1..5, NSRange{100,200} is on stack[0..16], and tail=999 MUST occupy r9 (gpr[5])!
    try std.testing.expectEqual(@as(u64, 999), frame.gpr[5]);
    try std.testing.expectEqual(@as(usize, 16), frame.stack_len);
    try std.testing.expectEqual(@as(u64, 100), std.mem.readInt(u64, scratch[0..8], .little));
    try std.testing.expectEqual(@as(u64, 200), std.mem.readInt(u64, scratch[8..16], .little));
}

test "objc_abi_dispatch: fail-closed validation rejects out-of-range Kind enums and null descriptors (#463 / #1256)" {
    var scratch: [64]u8 = @splat(0);
    var res: Storage = std.mem.zeroes(Storage);
    var bad_arg = [_]Argument{.{ .kind = 999, .value = std.mem.zeroes(Storage) }};
    const bad_call = Call{
        .function = @ptrFromInt(0x1000),
        .arguments = &bad_arg,
        .argument_count = 1,
        .return_kind = @intFromEnum(Kind.void),
        .scratch = &scratch,
        .scratch_capacity = scratch.len,
        .result = &res,
    };
    var frame: NativeFrame = std.mem.zeroes(NativeFrame);
    var stack = StackBuilder{ .bytes = &scratch };
    try std.testing.expectEqual(Status.invalid_descriptor, lowerArm64(&bad_call, &frame, &stack));
    try std.testing.expectEqual(Status.invalid_descriptor, lowerX86_64(&bad_call, .void, &res, &frame, &stack));
    try std.testing.expect(parseKind(999) == null);
    try std.testing.expect(parseKind(@intFromEnum(Kind.range)) == .range);
}

// ===========================================================================
// Owned Objective-C Type-Encoding Parser & Bounded 64-Slot Plan Cache (#1273)
// ===========================================================================

pub const max_signature_args: usize = 16;

pub const SignaturePlan = extern struct {
    return_kind: u32 = 0,
    return_type_char: u8 = 0,
    argument_count: u8 = 0,
    needs_retained_objects: u8 = 0,
    _reserved: u8 = 0,
    arg_kinds: [max_signature_args]u32 = @splat(0),
    arg_type_chars: [max_signature_args]u8 = @splat(0),
};

comptime {
    if (@offsetOf(SignaturePlan, "return_type_char") != 4 or
        @offsetOf(SignaturePlan, "argument_count") != 5 or
        @offsetOf(SignaturePlan, "needs_retained_objects") != 6 or
        @offsetOf(SignaturePlan, "arg_kinds") != 8 or
        @offsetOf(SignaturePlan, "arg_type_chars") != 72 or
        @sizeOf(SignaturePlan) != 88)
        @compileError("Objective-C SignaturePlan ABI drift");
}

fn isTypeQualifier(c: u8) bool {
    return switch (c) {
        'r', 'n', 'N', 'o', 'O', 'R', 'V', 'A' => true,
        else => false,
    };
}

fn skipQualifiers(s: []const u8, pos: *usize) void {
    while (pos.* < s.len and isTypeQualifier(s[pos.*])) : (pos.* += 1) {}
}

fn skipDigits(s: []const u8, pos: *usize) void {
    while (pos.* < s.len and s[pos.*] >= '0' and s[pos.*] <= '9') : (pos.* += 1) {}
}

fn skipQuoted(s: []const u8, pos: *usize) bool {
    if (pos.* >= s.len or s[pos.*] != '"') return false;
    pos.* += 1;
    while (pos.* < s.len) : (pos.* += 1) {
        if (s[pos.*] == '"') {
            pos.* += 1;
            return true;
        }
    }
    return false;
}

/// Skip a balanced `{...}` or `(...)` or `[...]` encoding cleanly.
fn skipBalanced(s: []const u8, pos: *usize, open: u8, close: u8, depth: u8) bool {
    if (depth > 8 or pos.* >= s.len or s[pos.*] != open) return false;
    var level: usize = 0;
    while (pos.* < s.len) {
        const c = s[pos.*];
        if (c == '"') {
            if (!skipQuoted(s, pos)) return false;
            continue;
        }
        pos.* += 1;
        if (c == open) {
            level += 1;
        } else if (c == close) {
            level -= 1;
            if (level == 0) return true;
        }
    }
    return false;
}

/// Skip any syntactically well-formed pointee type after `^` (bounded depth).
fn skipPointeeType(s: []const u8, pos: *usize, depth: u8) bool {
    if (depth > 8) return false;
    skipQualifiers(s, pos);
    if (pos.* >= s.len) return false;
    const c = s[pos.*];
    switch (c) {
        'v', 'c', 'C', 's', 'S', 'i', 'I', 'l', 'L', 'q', 'Q', 'f', 'd', 'B', '#', ':', '*', '?' => {
            pos.* += 1;
            return true;
        },
        '@' => {
            pos.* += 1;
            if (pos.* < s.len and s[pos.*] == '?') {
                pos.* += 1;
                // Skip Clang extended block type encodings `@?<...>` (#372).
                if (pos.* < s.len and s[pos.*] == '<') {
                    if (!skipBalanced(s, pos, '<', '>', depth + 1)) return false;
                }
            } else if (pos.* < s.len and s[pos.*] == '"') {
                if (!skipQuoted(s, pos)) return false;
            }
            return true;
        },
        '^' => {
            pos.* += 1;
            return skipPointeeType(s, pos, depth + 1);
        },
        '{' => return skipBalanced(s, pos, '{', '}', depth + 1),
        '(' => return skipBalanced(s, pos, '(', ')', depth + 1),
        '[' => return skipBalanced(s, pos, '[', ']', depth + 1),
        else => return false,
    }
}

fn matchFieldType(body: []const u8, pos: *usize, expected: u8) bool {
    if (pos.* < body.len and body[pos.*] == '"') {
        if (!skipQuoted(body, pos)) return false;
    }
    skipQualifiers(body, pos);
    if (pos.* >= body.len or body[pos.*] != expected) return false;
    pos.* += 1;
    return true;
}

fn matchTwoFieldStruct(body: []const u8, f0: u8, f1: u8) bool {
    var pos: usize = 0;
    if (!matchFieldType(body, &pos, f0)) return false;
    if (!matchFieldType(body, &pos, f1)) return false;
    return pos == body.len;
}

fn classifyStructEncoding(raw: []const u8) ?Kind {
    if (raw.len < 4 or raw[0] != '{' or raw[raw.len - 1] != '}') return null;
    const inner = raw[1 .. raw.len - 1];
    const eq_idx = std.mem.indexOfScalar(u8, inner, '=') orelse return null;
    const name = inner[0..eq_idx];
    const body = inner[eq_idx + 1 ..];

    if (std.mem.eql(u8, name, "CGPoint") or std.mem.eql(u8, name, "_CGPoint")) {
        return if (matchTwoFieldStruct(body, 'd', 'd')) .point else null;
    }
    if (std.mem.eql(u8, name, "CGSize") or std.mem.eql(u8, name, "_CGSize")) {
        return if (matchTwoFieldStruct(body, 'd', 'd')) .size else null;
    }
    if (std.mem.eql(u8, name, "_NSRange") or std.mem.eql(u8, name, "NSRange")) {
        return if (matchTwoFieldStruct(body, 'Q', 'Q')) .range else null;
    }
    if (std.mem.eql(u8, name, "CGRect") or std.mem.eql(u8, name, "_CGRect")) {
        // Expect two nested structs: CGPoint + CGSize (with optional field names).
        var pos: usize = 0;
        if (pos < body.len and body[pos] == '"') {
            if (!skipQuoted(body, &pos)) return null;
        }
        const s0_start = pos;
        if (!skipBalanced(body, &pos, '{', '}', 0)) return null;
        if (classifyStructEncoding(body[s0_start..pos]) != .point) return null;

        if (pos < body.len and body[pos] == '"') {
            if (!skipQuoted(body, &pos)) return null;
        }
        const s1_start = pos;
        if (!skipBalanced(body, &pos, '{', '}', 0)) return null;
        if (classifyStructEncoding(body[s1_start..pos]) != .size) return null;

        return if (pos == body.len) .rect else null;
    }
    return null;
}

const ParsedType = struct {
    kind: Kind,
    type_char: u8,
};

fn parseOneType(s: []const u8, pos: *usize, allow_void: bool) ?ParsedType {
    skipQualifiers(s, pos);
    if (pos.* >= s.len) return null;
    const c = s[pos.*];
    switch (c) {
        'v' => {
            if (!allow_void) return null;
            pos.* += 1;
            return .{ .kind = .void, .type_char = 'v' };
        },
        'c' => {
            pos.* += 1;
            return .{ .kind = .sint8, .type_char = 'c' };
        },
        'C' => {
            pos.* += 1;
            return .{ .kind = .uint8, .type_char = 'C' };
        },
        's' => {
            pos.* += 1;
            return .{ .kind = .sint16, .type_char = 's' };
        },
        'S' => {
            pos.* += 1;
            return .{ .kind = .uint16, .type_char = 'S' };
        },
        'i' => {
            pos.* += 1;
            return .{ .kind = .sint32, .type_char = 'i' };
        },
        'I' => {
            pos.* += 1;
            return .{ .kind = .uint32, .type_char = 'I' };
        },
        'l' => {
            pos.* += 1;
            return .{ .kind = .sint32, .type_char = 'l' };
        },
        'L' => {
            pos.* += 1;
            return .{ .kind = .uint32, .type_char = 'L' };
        },
        'q' => {
            pos.* += 1;
            return .{ .kind = .sint64, .type_char = 'q' };
        },
        'Q' => {
            pos.* += 1;
            return .{ .kind = .uint64, .type_char = 'Q' };
        },
        'f' => {
            pos.* += 1;
            return .{ .kind = .float, .type_char = 'f' };
        },
        'd' => {
            pos.* += 1;
            return .{ .kind = .double, .type_char = 'd' };
        },
        'B' => {
            pos.* += 1;
            return .{ .kind = .uint8, .type_char = 'B' };
        },
        '@' => {
            pos.* += 1;
            if (pos.* < s.len and s[pos.*] == '?') {
                pos.* += 1;
                // Skip Clang extended block type encodings `@?<...>` (#372).
                if (pos.* < s.len and s[pos.*] == '<') {
                    if (!skipBalanced(s, pos, '<', '>', 0)) return null;
                }
            } else if (pos.* < s.len and s[pos.*] == '"') {
                if (!skipQuoted(s, pos)) return null;
            }
            return .{ .kind = .pointer, .type_char = '@' };
        },
        '#' => {
            pos.* += 1;
            return .{ .kind = .pointer, .type_char = '#' };
        },
        ':' => {
            pos.* += 1;
            return .{ .kind = .pointer, .type_char = ':' };
        },
        '*' => {
            pos.* += 1;
            return .{ .kind = .pointer, .type_char = '*' };
        },
        '^' => {
            pos.* += 1;
            if (!skipPointeeType(s, pos, 0)) return null;
            return .{ .kind = .pointer, .type_char = '^' };
        },
        '{' => {
            const start = pos.*;
            if (!skipBalanced(s, pos, '{', '}', 0)) return null;
            const k = classifyStructEncoding(s[start..pos.*]) orelse return null;
            return .{ .kind = k, .type_char = '{' };
        },
        else => return null,
    }
}

pub fn parseSignatureSlice(encoding: []const u8) ?SignaturePlan {
    if (encoding.len == 0) return null;
    var pos: usize = 0;
    const ret = parseOneType(encoding, &pos, true) orelse return null;
    skipDigits(encoding, &pos);

    var plan = SignaturePlan{
        .return_kind = @intFromEnum(ret.kind),
        .return_type_char = ret.type_char,
    };
    var count: usize = 0;
    var needs_retain: bool = false;
    while (pos < encoding.len) {
        if (count >= max_signature_args) return null;
        const arg = parseOneType(encoding, &pos, false) orelse return null;
        skipDigits(encoding, &pos);
        plan.arg_kinds[count] = @intFromEnum(arg.kind);
        plan.arg_type_chars[count] = arg.type_char;
        if (count >= 1 and (arg.type_char == '@' or arg.type_char == '#' or arg.type_char == '*')) {
            needs_retain = true;
        }
        count += 1;
    }
    if (count == 0) return null;
    plan.argument_count = @intCast(count);
    plan.needs_retained_objects = if (needs_retain) 1 else 0;
    return plan;
}

const signature_cache_slots: usize = 64;
const signature_cache_max_key_bytes: usize = 128;

const SignatureCacheSlot = struct {
    lock: std.atomic.Mutex align(std.atomic.cache_line) = .unlocked,
    valid: bool = false,
    key_len: u8 = 0,
    key_bytes: [signature_cache_max_key_bytes]u8 = @splat(0),
    plan: SignaturePlan = .{},
};

var signature_cache: [signature_cache_slots]SignatureCacheSlot = @splat(.{});

fn signatureCacheLookupOrParse(encoding: []const u8) ?SignaturePlan {
    if (encoding.len == 0) return null;
    if (encoding.len > signature_cache_max_key_bytes) return parseSignatureSlice(encoding);

    const h = std.hash.Wyhash.hash(0x4f42_4a43_5349_4700, encoding);
    const slot = &signature_cache[@intCast(h & (signature_cache_slots - 1))];
    var spins: usize = 0;
    while (!slot.lock.tryLock()) : (spins += 1) {
        if ((spins & 0x3f) == 0x3f) std.Thread.yield() catch {} else std.atomic.spinLoopHint();
    }
    defer slot.lock.unlock();

    if (slot.valid and slot.key_len == encoding.len and
        std.mem.eql(u8, slot.key_bytes[0..slot.key_len], encoding))
    {
        return slot.plan;
    }
    const parsed = parseSignatureSlice(encoding) orelse return null;
    @memcpy(slot.key_bytes[0..encoding.len], encoding);
    slot.key_len = @intCast(encoding.len);
    slot.plan = parsed;
    slot.valid = true;
    return parsed;
}

pub export fn ZJSObjCParseSignature(
    encoding_opt: ?[*:0]const u8,
    out_plan_opt: ?*SignaturePlan,
) callconv(.c) Status {
    const encoding_z = encoding_opt orelse return .invalid_descriptor;
    const out_plan = out_plan_opt orelse return .invalid_descriptor;
    const encoding = std.mem.span(encoding_z);
    const parsed = signatureCacheLookupOrParse(encoding) orelse return .invalid_descriptor;
    out_plan.* = parsed;
    return .ok;
}

test "objc_abi_dispatch: ZJSObjCParseSignature parses block/method encodings, structs, qualifiers, and rejects malformed inputs (#1273)" {
    // 1. Numeric double(double, double) block: "d24@?0d8d16"
    {
        var plan: SignaturePlan = .{};
        try std.testing.expectEqual(Status.ok, ZJSObjCParseSignature("d24@?0d8d16", &plan));
        try std.testing.expectEqual(@intFromEnum(Kind.double), plan.return_kind);
        try std.testing.expectEqual(@as(u8, 'd'), plan.return_type_char);
        try std.testing.expectEqual(@as(u8, 3), plan.argument_count);
        try std.testing.expectEqual(@as(u8, 0), plan.needs_retained_objects);
        try std.testing.expectEqual(@intFromEnum(Kind.pointer), plan.arg_kinds[0]);
        try std.testing.expectEqual(@intFromEnum(Kind.double), plan.arg_kinds[1]);
        try std.testing.expectEqual(@intFromEnum(Kind.double), plan.arg_kinds[2]);
    }

    // 2. Foundation structs with field names: CGRect(CGPoint, CGSize)
    {
        const sig = "{CGRect=\"origin\"{CGPoint=\"x\"d\"y\"d}\"size\"{CGSize=\"width\"d\"height\"d}}40@?0{CGPoint=dd}8{CGSize=dd}24";
        var plan: SignaturePlan = .{};
        try std.testing.expectEqual(Status.ok, ZJSObjCParseSignature(sig, &plan));
        try std.testing.expectEqual(@intFromEnum(Kind.rect), plan.return_kind);
        try std.testing.expectEqual(@as(u8, 3), plan.argument_count);
        try std.testing.expectEqual(@as(u8, 0), plan.needs_retained_objects);
        try std.testing.expectEqual(@intFromEnum(Kind.point), plan.arg_kinds[1]);
        try std.testing.expectEqual(@intFromEnum(Kind.size), plan.arg_kinds[2]);
    }

    // 3. NSRange + object/BOOL/const char*/SEL/pointer annotations
    {
        const sig = "@\"NSString\"48@?0{_NSRange=QQ}8@\"NSString\"24B32r*36:40^v48";
        var plan: SignaturePlan = .{};
        try std.testing.expectEqual(Status.ok, ZJSObjCParseSignature(sig, &plan));
        try std.testing.expectEqual(@intFromEnum(Kind.pointer), plan.return_kind);
        try std.testing.expectEqual(@as(u8, '@'), plan.return_type_char);
        try std.testing.expectEqual(@as(u8, 7), plan.argument_count);
        try std.testing.expectEqual(@as(u8, 1), plan.needs_retained_objects);
        try std.testing.expectEqual(@intFromEnum(Kind.range), plan.arg_kinds[1]);
        try std.testing.expectEqual(@as(u8, '@'), plan.arg_type_chars[2]);
        try std.testing.expectEqual(@as(u8, 'B'), plan.arg_type_chars[3]);
        try std.testing.expectEqual(@as(u8, '*'), plan.arg_type_chars[4]);
        try std.testing.expectEqual(@as(u8, ':'), plan.arg_type_chars[5]);
        try std.testing.expectEqual(@as(u8, '^'), plan.arg_type_chars[6]);
    }

    // 4. Fail-closed rejection: null, empty, void arg, unknown struct, unbalanced, >16 args.
    var bad: SignaturePlan = .{};
    try std.testing.expectEqual(Status.invalid_descriptor, ZJSObjCParseSignature(null, &bad));
    try std.testing.expectEqual(Status.invalid_descriptor, ZJSObjCParseSignature("v@?", null));
    try std.testing.expectEqual(Status.invalid_descriptor, ZJSObjCParseSignature("", &bad));
    try std.testing.expectEqual(Status.invalid_descriptor, ZJSObjCParseSignature("v", &bad)); // 0 args
    try std.testing.expectEqual(Status.invalid_descriptor, ZJSObjCParseSignature("v@?v", &bad)); // void arg
    try std.testing.expectEqual(Status.invalid_descriptor, ZJSObjCParseSignature("v@?{Unknown=dd}", &bad));
    try std.testing.expectEqual(Status.invalid_descriptor, ZJSObjCParseSignature("v@?{CGPoint=d}", &bad));
    try std.testing.expectEqual(Status.invalid_descriptor, ZJSObjCParseSignature("v@?@\"Unterminated", &bad));
    try std.testing.expectEqual(Status.invalid_descriptor, ZJSObjCParseSignature("v@?iiiiiiiiiiiiiiii", &bad)); // 17 args > 16
}

test "objc_abi_dispatch: bounded 64-slot signature cache is immune to stack-buffer aliasing and TSan-clean (#1273)" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const sigs = [_][:0]const u8{
        "d24@?0d8d16",
        "q24@?0q8q16",
        "v16@?0B8",
        "{_NSRange=QQ}32@?0{_NSRange=QQ}8q24",
    };

    // Stack-buffer reuse at identical address must NEVER return stale cached plan!
    var stack_buf: [64]u8 = @splat(0);
    @memcpy(stack_buf[0..sigs[0].len], sigs[0]);
    stack_buf[sigs[0].len] = 0;
    var p1: SignaturePlan = .{};
    try std.testing.expectEqual(Status.ok, ZJSObjCParseSignature(@ptrCast(&stack_buf), &p1));
    try std.testing.expectEqual(@intFromEnum(Kind.double), p1.return_kind);

    @memcpy(stack_buf[0..sigs[1].len], sigs[1]);
    stack_buf[sigs[1].len] = 0;
    var p2: SignaturePlan = .{};
    try std.testing.expectEqual(Status.ok, ZJSObjCParseSignature(@ptrCast(&stack_buf), &p2));
    try std.testing.expectEqual(@intFromEnum(Kind.sint64), p2.return_kind);

    // 4-thread concurrent cache contention under TSan.
    const Worker = struct {
        fn run(lane: usize) void {
            for (0..256) |i| {
                const idx = (lane + i) % sigs.len;
                var plan: SignaturePlan = .{};
                const st = ZJSObjCParseSignature(sigs[idx].ptr, &plan);
                std.debug.assert(st == .ok);
                std.debug.assert(plan.argument_count == 3 or plan.argument_count == 2);
            }
        }
    };
    var threads: [4]std.Thread = undefined;
    for (0..4) |lane| threads[lane] = try std.Thread.spawn(.{}, Worker.run, .{lane});
    for (&threads) |*th| th.join();
}
