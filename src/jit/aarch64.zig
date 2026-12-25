//! Minimal AArch64 emitter used by the baseline JIT.

const std = @import("std");

/// Collect forward exits so a generated artifact owns one final ABI epilogue.
/// Besides reducing duplicated restore code, this gives unwind publication one
/// exact terminal row instead of inferred per-return opcode locations.
pub const ReturnBranches = struct {
    allocator: std.mem.Allocator,
    branches: std.ArrayListUnmanaged(usize) = .empty,

    pub fn init(allocator: std.mem.Allocator) ReturnBranches {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *ReturnBranches) void {
        self.branches.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn emit(self: *ReturnBranches, assembler: *Assembler) !void {
        try self.branches.ensureUnusedCapacity(self.allocator, 1);
        self.branches.appendAssumeCapacity(try assembler.branchPlaceholder());
    }

    pub fn patchAll(self: *const ReturnBranches, assembler: *Assembler, epilogue_offset: usize) !void {
        for (self.branches.items) |branch| try assembler.patchBranch(branch, epilogue_offset);
    }
};

pub const Condition = enum(u4) {
    eq = 0,
    ne = 1,
    hs = 2,
    lo = 3,
    mi = 4,
    pl = 5,
    vs = 6,
    vc = 7,
    hi = 8,
    ls = 9,
    ge = 10,
    lt = 11,
    gt = 12,
    le = 13,

    pub fn inverted(self: Condition) Condition {
        return @fromBackingInt(@intCast(@backingInt(self) ^ 1));
    }
};

pub const FloatOp = enum { add, sub, mul, div };

pub const EmitError = error{ NoSpace, OutOfMemory };

pub const Assembler = struct {
    buffer: []u8,
    offset: usize = 0,
    allocator: ?std.mem.Allocator = null,

    pub fn init(buffer: []u8) Assembler {
        return .{ .buffer = buffer };
    }

    pub fn initDynamic(allocator: std.mem.Allocator, initial_capacity: usize) error{OutOfMemory}!Assembler {
        const cap = @max(initial_capacity, 256);
        const buf = try allocator.alloc(u8, cap);
        return .{ .buffer = buf, .allocator = allocator };
    }

    pub fn deinit(self: *Assembler) void {
        if (self.allocator) |a| a.free(self.buffer);
        self.buffer = &.{};
        self.offset = 0;
        self.allocator = null;
    }

    pub fn bytes(self: *const Assembler) []const u8 {
        return self.buffer[0..self.offset];
    }

    pub fn position(self: *const Assembler) usize {
        return self.offset;
    }

    pub fn emit32(self: *Assembler, instruction: u32) EmitError!void {
        if (self.buffer.len - self.offset < 4) {
            const a = self.allocator orelse return error.NoSpace;
            const new_cap = @max(self.buffer.len * 2, self.offset + 4);
            self.buffer = try a.realloc(self.buffer, new_cap);
        }
        std.mem.writeInt(u32, self.buffer[self.offset..][0..4], instruction, .little);
        self.offset += 4;
    }

    pub fn movImmediate64(self: *Assembler, rd: u5, value: u64) EmitError!void {
        if (value == 0) {
            try self.emit32(@as(u32, 0xd280_0000) | rd);
            return;
        }
        // Check whether MOVN can materialize `value` in a single instruction
        // (i.e. at most one 16-bit halfword differs from 0xFFFF — notably the
        // 48-bit NaN-box payload mask 0x0000_FFFF_FFFF_FFFF).
        const inverted = ~value;
        var inv_nonzero: u3 = 0;
        var inv_hw: u2 = 0;
        var inv_part: u16 = 0;
        inline for (0..4) |hw| {
            const part: u16 = @truncate(inverted >> @intCast(hw * 16));
            if (part != 0) {
                inv_nonzero += 1;
                inv_hw = @intCast(hw);
                inv_part = part;
            }
        }
        if (inv_nonzero <= 1) {
            // MOVN Xd, #inv_part, LSL #(inv_hw * 16)
            try self.emit32(0x9280_0000 | (@as(u32, inv_hw) << 21) | (@as(u32, inv_part) << 5) | rd);
            return;
        }
        // Emit MOVZ for the first non-zero halfword and MOVK for the rest.
        var emitted_movz = false;
        inline for (0..4) |halfword| {
            const shift: u6 = @intCast(halfword * 16);
            const part: u16 = @truncate(value >> shift);
            if (part != 0) {
                if (!emitted_movz) {
                    try self.emit32(0xd280_0000 | (@as(u32, halfword) << 21) | (@as(u32, part) << 5) | rd);
                    emitted_movz = true;
                } else {
                    try self.emit32(0xf280_0000 | (@as(u32, halfword) << 21) | (@as(u32, part) << 5) | rd);
                }
            }
        }
    }

    /// `and xd, xn, #0x0000_ffff_ffff_ffff` (AArch64 logical immediate: N=1, immr=0, imms=47).
    pub fn andMask48(self: *Assembler, rd: u5, rn: u5) EmitError!void {
        try self.emit32(0x9240_bc00 | (@as(u32, rn) << 5) | rd);
    }

    pub fn movImmediate32(self: *Assembler, rd: u5, value: u16) EmitError!void {
        try self.emit32(0x5280_0000 | (@as(u32, value) << 5) | rd);
    }

    pub fn moveRegister64(self: *Assembler, rd: u5, rn: u5) EmitError!void {
        try self.emit32(0xaa00_03e0 | (@as(u32, rn) << 16) | rd);
    }

    pub fn addImmediate64(self: *Assembler, rd: u5, rn: u5, value: u12) EmitError!void {
        try self.emit32(0x9100_0000 | (@as(u32, value) << 10) | (@as(u32, rn) << 5) | rd);
    }

    pub fn addRegister64(self: *Assembler, rd: u5, rn: u5, rm: u5) EmitError!void {
        try self.emit32(0x8b00_0000 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rd);
    }

    pub fn addRegisterShiftedLeft64(self: *Assembler, rd: u5, rn: u5, rm: u5, shift: u6) EmitError!void {
        try self.emit32(0x8b00_0000 | (@as(u32, rm) << 16) | (@as(u32, shift) << 10) | (@as(u32, rn) << 5) | rd);
    }

    pub fn subtractRegister64(self: *Assembler, rd: u5, rn: u5, rm: u5) EmitError!void {
        try self.emit32(0xcb00_0000 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rd);
    }

    pub fn andRegister64(self: *Assembler, rd: u5, rn: u5, rm: u5) EmitError!void {
        try self.emit32(0x8a00_0000 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rd);
    }

    pub fn andRegister32(self: *Assembler, rd: u5, rn: u5, rm: u5) EmitError!void {
        try self.emit32(0x0a00_0000 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rd);
    }

    pub fn orRegister32(self: *Assembler, rd: u5, rn: u5, rm: u5) EmitError!void {
        try self.emit32(0x2a00_0000 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rd);
    }

    pub fn eorRegister32(self: *Assembler, rd: u5, rn: u5, rm: u5) EmitError!void {
        try self.emit32(0x4a00_0000 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rd);
    }

    pub fn mvnRegister32(self: *Assembler, rd: u5, rm: u5) EmitError!void {
        try self.emit32(0x2a20_03e0 | (@as(u32, rm) << 16) | rd);
    }

    pub fn lslRegister32(self: *Assembler, rd: u5, rn: u5, rm: u5) EmitError!void {
        try self.emit32(0x1ac0_2000 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rd);
    }

    pub fn asrRegister32(self: *Assembler, rd: u5, rn: u5, rm: u5) EmitError!void {
        try self.emit32(0x1ac0_2800 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rd);
    }

    pub fn lsrRegister32(self: *Assembler, rd: u5, rn: u5, rm: u5) EmitError!void {
        try self.emit32(0x1ac0_2400 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rd);
    }

    pub fn multiply64(self: *Assembler, rd: u5, rn: u5, rm: u5) EmitError!void {
        try self.emit32(0x9b00_7c00 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rd);
    }

    pub fn subtractImmediate64(self: *Assembler, rd: u5, rn: u5, value: u12) EmitError!void {
        try self.emit32(0xd100_0000 | (@as(u32, value) << 10) | (@as(u32, rn) << 5) | rd);
    }

    pub fn subtractImmediateSetFlags64(self: *Assembler, rd: u5, rn: u5, value: u12) EmitError!void {
        try self.emit32(0xf100_0000 | (@as(u32, value) << 10) | (@as(u32, rn) << 5) | rd);
    }

    pub fn subtractImmediate32(self: *Assembler, rd: u5, rn: u5, value: u12) EmitError!void {
        try self.emit32(0x5100_0000 | (@as(u32, value) << 10) | (@as(u32, rn) << 5) | rd);
    }

    pub fn compareRegister64(self: *Assembler, rn: u5, rm: u5) EmitError!void {
        try self.emit32(0xeb00_001f | (@as(u32, rm) << 16) | (@as(u32, rn) << 5));
    }

    pub fn compareImmediate64(self: *Assembler, rn: u5, value: u12) EmitError!void {
        try self.subtractImmediateSetFlags64(31, rn, value);
    }

    pub fn compareImmediate32(self: *Assembler, rn: u5, value: u12) EmitError!void {
        try self.emit32(0x7100_001f | (@as(u32, value) << 10) | (@as(u32, rn) << 5));
    }

    pub fn pushPair(self: *Assembler, first: u5, second: u5) EmitError!void {
        try self.emit32(0xa9bf_0000 | (@as(u32, second) << 10) | (31 << 5) | first);
    }

    /// Complete the canonical Darwin AArch64 frame record after saving x29/x30.
    /// `add x29, sp, #0` names SP (not XZR) in the immediate form, leaving a
    /// stable chain for asynchronous samplers across later stack spills.
    pub fn establishFramePointer(self: *Assembler) EmitError!void {
        try self.addImmediate64(29, 31, 0);
    }

    pub fn popPair(self: *Assembler, first: u5, second: u5) EmitError!void {
        try self.emit32(0xa8c1_0000 | (@as(u32, second) << 10) | (31 << 5) | first);
    }

    pub fn pushFloatPair64(self: *Assembler, first: u5, second: u5) EmitError!void {
        try self.emit32(0x6dbf_0000 | (@as(u32, second) << 10) | (31 << 5) | first);
    }

    pub fn popFloatPair64(self: *Assembler, first: u5, second: u5) EmitError!void {
        try self.emit32(0x6cc1_0000 | (@as(u32, second) << 10) | (31 << 5) | first);
    }

    /// `ldr xt, [xn, #byte_offset]`, using AArch64's unsigned scaled form.
    pub fn load64(self: *Assembler, xt: u5, xn: u5, byte_offset: u15) (EmitError || error{InvalidOffset})!void {
        if ((byte_offset & 7) != 0) return error.InvalidOffset;
        const scaled = byte_offset / 8;
        if (scaled > 0xfff) return error.InvalidOffset;
        try self.emit32(0xf940_0000 | (@as(u32, scaled) << 10) | (@as(u32, xn) << 5) | xt);
    }

    /// `ldr dt, [xn, #byte_offset]`, unsigned scaled 64-bit FP load.
    pub fn loadFloat64(self: *Assembler, dt: u5, xn: u5, byte_offset: u15) (EmitError || error{InvalidOffset})!void {
        if ((byte_offset & 7) != 0) return error.InvalidOffset;
        const scaled = byte_offset / 8;
        if (scaled > 0xfff) return error.InvalidOffset;
        try self.emit32(0xfd40_0000 | (@as(u32, scaled) << 10) | (@as(u32, xn) << 5) | dt);
    }

    /// `ldar xt, [xn]`, acquiring a 64-bit atomically-published value.
    pub fn loadAcquire64(self: *Assembler, xt: u5, xn: u5) EmitError!void {
        try self.emit32(0xc8df_fc00 | (@as(u32, xn) << 5) | xt);
    }

    /// `ldarb wt, [xn]`, acquiring an 8-bit atomically-published value.
    pub fn loadAcquire8(self: *Assembler, wt: u5, xn: u5) EmitError!void {
        try self.emit32(0x08df_fc00 | (@as(u32, xn) << 5) | wt);
    }

    /// `uxtb wd, wn` (alias of `ubfm wd, wn, #0, #7`), zero-extending bits 7..0
    /// of a C `bool` return value to all 64 bits.
    pub fn zeroExtend8(self: *Assembler, wd: u5, wn: u5) EmitError!void {
        try self.emit32(0x5300_1c00 | (@as(u32, wn) << 5) | wd);
    }

    /// `str xt, [xn, #byte_offset]`, using AArch64's unsigned scaled form.
    pub fn store64(self: *Assembler, xt: u5, xn: u5, byte_offset: u15) (EmitError || error{InvalidOffset})!void {
        if ((byte_offset & 7) != 0) return error.InvalidOffset;
        const scaled = byte_offset / 8;
        if (scaled > 0xfff) return error.InvalidOffset;
        try self.emit32(0xf900_0000 | (@as(u32, scaled) << 10) | (@as(u32, xn) << 5) | xt);
    }

    /// `str dt, [xn, #byte_offset]`, unsigned scaled 64-bit FP store.
    pub fn storeFloat64(self: *Assembler, dt: u5, xn: u5, byte_offset: u15) (EmitError || error{InvalidOffset})!void {
        if ((byte_offset & 7) != 0) return error.InvalidOffset;
        const scaled = byte_offset / 8;
        if (scaled > 0xfff) return error.InvalidOffset;
        try self.emit32(0xfd00_0000 | (@as(u32, scaled) << 10) | (@as(u32, xn) << 5) | dt);
    }

    /// `ldrb wt, [xn, #byte_offset]`.
    pub fn load8(self: *Assembler, wt: u5, xn: u5, byte_offset: u12) EmitError!void {
        try self.emit32(0x3940_0000 | (@as(u32, byte_offset) << 10) | (@as(u32, xn) << 5) | wt);
    }

    /// `ldrh wt, [xn, #byte_offset]`, using AArch64's unsigned scaled form.
    pub fn load16(self: *Assembler, wt: u5, xn: u5, byte_offset: u12) (EmitError || error{InvalidOffset})!void {
        if ((byte_offset & 1) != 0) return error.InvalidOffset;
        try self.emit32(0x7940_0000 | (@as(u32, byte_offset / 2) << 10) | (@as(u32, xn) << 5) | wt);
    }

    /// `stlr xt, [xn]`, publishing a 64-bit value with release ordering.
    pub fn storeRelease64(self: *Assembler, xt: u5, xn: u5) EmitError!void {
        try self.emit32(0xc89f_fc00 | (@as(u32, xn) << 5) | xt);
    }

    /// `stlrb wt, [xn]`, publishing one byte with release ordering.
    pub fn storeRelease8(self: *Assembler, wt: u5, xn: u5) EmitError!void {
        try self.emit32(0x089f_fc00 | (@as(u32, xn) << 5) | wt);
    }

    pub fn moveFloatFromRegister64(self: *Assembler, fd: u5, rn: u5) EmitError!void {
        try self.emit32(0x9e67_0000 | (@as(u32, rn) << 5) | fd);
    }

    pub fn moveFloat64(self: *Assembler, fd: u5, fn_: u5) EmitError!void {
        try self.emit32(0x1e60_4000 | (@as(u32, fn_) << 5) | fd);
    }

    pub fn floatNegate64(self: *Assembler, fd: u5, fn_: u5) EmitError!void {
        try self.emit32(0x1e61_4000 | (@as(u32, fn_) << 5) | fd);
    }

    pub fn moveRegisterFromFloat64(self: *Assembler, rd: u5, fn_: u5) EmitError!void {
        try self.emit32(0x9e66_0000 | (@as(u32, fn_) << 5) | rd);
    }

    pub fn floatBinary64(self: *Assembler, op: FloatOp, fd: u5, fn_: u5, fm: u5) EmitError!void {
        const base: u32 = switch (op) {
            .add => 0x1e60_2800,
            .sub => 0x1e60_3800,
            .mul => 0x1e60_0800,
            .div => 0x1e60_1800,
        };
        try self.emit32(base | (@as(u32, fm) << 16) | (@as(u32, fn_) << 5) | fd);
    }

    pub fn compareFloat64(self: *Assembler, fn_: u5, fm: u5) EmitError!void {
        try self.emit32(0x1e60_2000 | (@as(u32, fm) << 16) | (@as(u32, fn_) << 5));
    }

    pub fn convertFloat64ToUnsigned32(self: *Assembler, rd: u5, fn_: u5) EmitError!void {
        try self.emit32(0x1e79_0000 | (@as(u32, fn_) << 5) | rd);
    }

    pub fn convertFloat64ToSigned32(self: *Assembler, rd: u5, fn_: u5) EmitError!void {
        try self.emit32(0x1e78_0000 | (@as(u32, fn_) << 5) | rd);
    }

    pub fn convertUnsigned32ToFloat64(self: *Assembler, fd: u5, rn: u5) EmitError!void {
        try self.emit32(0x1e63_0000 | (@as(u32, rn) << 5) | fd);
    }

    pub fn convertSigned32ToFloat64(self: *Assembler, fd: u5, rn: u5) EmitError!void {
        try self.emit32(0x1e62_0000 | (@as(u32, rn) << 5) | fd);
    }

    pub fn convertFloat64ToUnsigned64(self: *Assembler, rd: u5, fn_: u5) EmitError!void {
        try self.emit32(0x9e79_0000 | (@as(u32, fn_) << 5) | rd);
    }

    pub fn convertUnsigned64ToFloat64(self: *Assembler, fd: u5, rn: u5) EmitError!void {
        try self.emit32(0x9e63_0000 | (@as(u32, rn) << 5) | fd);
    }

    pub fn divideUnsigned32(self: *Assembler, rd: u5, rn: u5, rm: u5) EmitError!void {
        try self.emit32(0x1ac0_0800 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rd);
    }

    pub fn divideUnsigned64(self: *Assembler, rd: u5, rn: u5, rm: u5) EmitError!void {
        try self.emit32(0x9ac0_0800 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rd);
    }

    pub fn multiplySubtract32(self: *Assembler, rd: u5, rn: u5, rm: u5, ra: u5) EmitError!void {
        try self.emit32(0x1b00_8000 | (@as(u32, rm) << 16) | (@as(u32, ra) << 10) | (@as(u32, rn) << 5) | rd);
    }

    pub fn multiplySubtract64(self: *Assembler, rd: u5, rn: u5, rm: u5, ra: u5) EmitError!void {
        try self.emit32(0x9b00_8000 | (@as(u32, rm) << 16) | (@as(u32, ra) << 10) | (@as(u32, rn) << 5) | rd);
    }

    pub fn conditionalSet32(self: *Assembler, rd: u5, condition: Condition) EmitError!void {
        try self.emit32(0x1a9f_07e0 | (@as(u32, @backingInt(condition.inverted())) << 12) | rd);
    }

    pub fn branchLinkRegister(self: *Assembler, rn: u5) EmitError!void {
        try self.emit32(0xd63f_0000 | (@as(u32, rn) << 5));
    }

    pub fn branchPlaceholder(self: *Assembler) EmitError!usize {
        const at = self.offset;
        try self.emit32(0x1400_0000);
        return at;
    }

    pub fn branchConditionPlaceholder(self: *Assembler, condition: Condition) EmitError!usize {
        const at = self.offset;
        try self.emit32(0x5400_0000 | @as(u32, @backingInt(condition)));
        return at;
    }

    pub fn branchNotZero32Placeholder(self: *Assembler, rt: u5) EmitError!usize {
        const at = self.offset;
        try self.emit32(0x3500_0000 | @as(u32, rt));
        return at;
    }

    pub fn branchZero32Placeholder(self: *Assembler, rt: u5) EmitError!usize {
        const at = self.offset;
        try self.emit32(0x3400_0000 | @as(u32, rt));
        return at;
    }

    pub fn branchNotZero64Placeholder(self: *Assembler, rt: u5) EmitError!usize {
        const at = self.offset;
        try self.emit32(0xb500_0000 | @as(u32, rt));
        return at;
    }

    pub fn branchZero64Placeholder(self: *Assembler, rt: u5) EmitError!usize {
        const at = self.offset;
        try self.emit32(0xb400_0000 | @as(u32, rt));
        return at;
    }

    pub fn testBitZeroPlaceholder(self: *Assembler, rt: u5, bit: u6) EmitError!usize {
        const at = self.offset;
        const b5: u32 = @as(u32, bit >> 5) << 31;
        const b40: u32 = @as(u32, bit & 0x1f) << 19;
        try self.emit32(0x3600_0000 | b5 | b40 | @as(u32, rt));
        return at;
    }

    pub fn testBitNotZeroPlaceholder(self: *Assembler, rt: u5, bit: u6) EmitError!usize {
        const at = self.offset;
        const b5: u32 = @as(u32, bit >> 5) << 31;
        const b40: u32 = @as(u32, bit & 0x1f) << 19;
        try self.emit32(0x3700_0000 | b5 | b40 | @as(u32, rt));
        return at;
    }

    pub fn patchBranch(self: *Assembler, at: usize, target: usize) error{ InvalidBranch, BranchOutOfRange }!void {
        const displacement = try branchDisplacement(at, target, 26);
        const current = readInstruction(self.buffer, at) catch return error.InvalidBranch;
        if ((current & 0xfc00_0000) != 0x1400_0000) return error.InvalidBranch;
        writeInstruction(self.buffer, at, (current & 0xfc00_0000) | (@as(u32, @bitCast(@as(i32, @intCast(displacement)))) & 0x03ff_ffff)) catch return error.InvalidBranch;
    }

    pub fn patchConditionBranch(self: *Assembler, at: usize, target: usize) error{ InvalidBranch, BranchOutOfRange }!void {
        const displacement = try branchDisplacement(at, target, 19);
        const current = readInstruction(self.buffer, at) catch return error.InvalidBranch;
        if ((current & 0xff00_0010) != 0x5400_0000) return error.InvalidBranch;
        const encoded = @as(u32, @bitCast(@as(i32, @intCast(displacement)))) & 0x7ffff;
        writeInstruction(self.buffer, at, (current & 0xff00_001f) | (encoded << 5)) catch return error.InvalidBranch;
    }

    pub fn patchCompareBranch(self: *Assembler, at: usize, target: usize) error{ InvalidBranch, BranchOutOfRange }!void {
        const displacement = try branchDisplacement(at, target, 19);
        const current = readInstruction(self.buffer, at) catch return error.InvalidBranch;
        const opcode = current & 0x7e00_0000;
        if (opcode != 0x3400_0000) return error.InvalidBranch;
        const encoded = @as(u32, @bitCast(@as(i32, @intCast(displacement)))) & 0x7ffff;
        writeInstruction(self.buffer, at, (current & 0xff00_001f) | (encoded << 5)) catch return error.InvalidBranch;
    }

    pub fn patchTestBranch(self: *Assembler, at: usize, target: usize) error{ InvalidBranch, BranchOutOfRange }!void {
        const displacement = try branchDisplacement(at, target, 14);
        const current = readInstruction(self.buffer, at) catch return error.InvalidBranch;
        if ((current & 0x7e00_0000) != 0x3600_0000) return error.InvalidBranch;
        const encoded = @as(u32, @bitCast(@as(i32, @intCast(displacement)))) & 0x3fff;
        writeInstruction(self.buffer, at, (current & 0xfff8_001f) | (encoded << 5)) catch return error.InvalidBranch;
    }

    pub fn ret(self: *Assembler) EmitError!void {
        try self.emit32(0xd65f_03c0);
    }
};

fn readInstruction(buffer: []const u8, at: usize) error{InvalidBranch}!u32 {
    if ((at & 3) != 0 or at + 4 > buffer.len) return error.InvalidBranch;
    return std.mem.readInt(u32, buffer[at..][0..4], .little);
}

fn writeInstruction(buffer: []u8, at: usize, instruction: u32) error{InvalidBranch}!void {
    if ((at & 3) != 0 or at + 4 > buffer.len) return error.InvalidBranch;
    std.mem.writeInt(u32, buffer[at..][0..4], instruction, .little);
}

fn branchDisplacement(at: usize, target: usize, comptime bits: u6) error{ InvalidBranch, BranchOutOfRange }!i64 {
    if ((at & 3) != 0 or (target & 3) != 0) return error.InvalidBranch;
    const delta = @as(i64, @intCast(target)) - @as(i64, @intCast(at));
    const words = @divExact(delta, 4);
    const min = -(@as(i64, 1) << (bits - 1));
    const max = (@as(i64, 1) << (bits - 1)) - 1;
    if (words < min or words > max) return error.BranchOutOfRange;
    return words;
}

test "AArch64 immediate and return encodings" {
    var storage: [24]u8 = undefined;
    var assembler = Assembler.init(&storage);
    try assembler.movImmediate64(1, 0x1122_3344_5566_7788);
    try assembler.movImmediate32(0, 3);
    try assembler.ret();

    const expected = [_]u32{
        0xd28e_f101,
        0xf2aa_acc1,
        0xf2c6_6881,
        0xf2e2_2441,
        0x5280_0060,
        0xd65f_03c0,
    };
    for (expected, 0..) |instruction, index| {
        try std.testing.expectEqual(instruction, std.mem.readInt(u32, assembler.bytes()[index * 4 ..][0..4], .little));
    }
}

test "AArch64 property guard encodings" {
    var storage: [12]u8 = undefined;
    var assembler = Assembler.init(&storage);
    try assembler.andRegister64(9, 10, 11);
    try assembler.load8(9, 10, 3);
    try assembler.load16(9, 10, 4);

    const expected = [_]u32{ 0x8a0b_0149, 0x3940_0d49, 0x7940_0949 };
    for (expected, 0..) |instruction, index|
        try std.testing.expectEqual(instruction, std.mem.readInt(u32, assembler.bytes()[index * 4 ..][0..4], .little));
}

test "AArch64 numeric tier instruction encodings" {
    var storage: [96]u8 = undefined;
    var assembler = Assembler.init(&storage);
    try assembler.pushPair(19, 20);
    try assembler.popPair(19, 20);
    try assembler.moveRegister64(21, 0);
    try assembler.load64(22, 21, 16);
    try assembler.store64(22, 21, 24);
    try assembler.addImmediate64(19, 19, 1);
    try assembler.addRegister64(9, 10, 11);
    try assembler.subtractImmediateSetFlags64(25, 25, 1);
    try assembler.compareRegister64(19, 23);
    try assembler.branchLinkRegister(16);
    try assembler.moveFloatFromRegister64(0, 9);
    try assembler.moveRegisterFromFloat64(9, 0);
    try assembler.floatBinary64(.add, 2, 0, 1);
    try assembler.floatBinary64(.sub, 2, 0, 1);
    try assembler.floatBinary64(.mul, 2, 0, 1);
    try assembler.floatBinary64(.div, 2, 0, 1);
    try assembler.compareFloat64(0, 1);
    try assembler.conditionalSet32(9, .lt);

    const cond = try assembler.branchConditionPlaceholder(.eq);
    const compare = try assembler.branchNotZero32Placeholder(0);
    const bit = try assembler.testBitZeroPlaceholder(9, 0);
    const direct = try assembler.branchPlaceholder();
    const target = assembler.position();
    try assembler.ret();
    try assembler.patchConditionBranch(cond, target);
    try assembler.patchCompareBranch(compare, target);
    try assembler.patchTestBranch(bit, target);
    try assembler.patchBranch(direct, target);

    const expected = [_]u32{
        0xa9bf_53f3, 0xa8c1_53f3, 0xaa00_03f5, 0xf940_0ab6,
        0xf900_0eb6, 0x9100_0673, 0x8b0b_0149, 0xf100_0739,
        0xeb17_027f, 0xd63f_0200, 0x9e67_0120, 0x9e66_0009,
        0x1e61_2802, 0x1e61_3802, 0x1e61_0802, 0x1e61_1802,
        0x1e61_2000, 0x1a9f_a7e9, 0x5400_0080, 0x3500_0060,
        0x3600_0049, 0x1400_0001, 0xd65f_03c0,
    };
    try std.testing.expectEqual(expected.len * 4, assembler.bytes().len);
    for (expected, 0..) |instruction, index| {
        try std.testing.expectEqual(instruction, std.mem.readInt(u32, assembler.bytes()[index * 4 ..][0..4], .little));
    }
}

test "AArch64 release-store encoding" {
    var storage: [12]u8 = undefined;
    var assembler = Assembler.init(&storage);
    try assembler.loadAcquire64(8, 15);
    try std.testing.expectEqual(@as(u32, 0xc8df_fde8), std.mem.readInt(u32, assembler.bytes()[0..4], .little));
    try assembler.storeRelease64(9, 17);
    try std.testing.expectEqual(@as(u32, 0xc89f_fe29), std.mem.readInt(u32, assembler.bytes()[4..8], .little));
    try assembler.storeRelease8(10, 16);
    try std.testing.expectEqual(@as(u32, 0x089f_fe0a), std.mem.readInt(u32, assembler.bytes()[8..12], .little));
}

test "AArch64 64-bit compare-and-branch encodings" {
    var storage: [12]u8 = undefined;
    var assembler = Assembler.init(&storage);
    const cbz64 = try assembler.branchZero64Placeholder(10);
    const cbnz64 = try assembler.branchNotZero64Placeholder(11);
    const target = assembler.position();
    try assembler.ret();
    try assembler.patchCompareBranch(cbz64, target);
    try assembler.patchCompareBranch(cbnz64, target);
    try std.testing.expectEqual(@as(u32, 0xb400_004a), std.mem.readInt(u32, assembler.bytes()[0..4], .little));
    try std.testing.expectEqual(@as(u32, 0xb500_002b), std.mem.readInt(u32, assembler.bytes()[4..8], .little));
    try std.testing.expectEqual(@as(u32, 0xd65f_03c0), std.mem.readInt(u32, assembler.bytes()[8..12], .little));
}

test "AArch64 compressed movImmediate64 and shifted add encodings" {
    var storage: [20]u8 = undefined;
    var assembler = Assembler.init(&storage);
    try assembler.movImmediate64(17, 8);
    try assembler.movImmediate64(10, 0xfff8_0000_0000_0000);
    try assembler.movImmediate64(12, 0x0000_ffff_ffff_ffff);
    try assembler.andMask48(13, 14);
    try assembler.addRegisterShiftedLeft64(11, 11, 0, 3);
    try std.testing.expectEqual(@as(usize, 20), assembler.bytes().len);
    // MOVZ X17, #8
    try std.testing.expectEqual(@as(u32, 0xd280_0111), std.mem.readInt(u32, assembler.bytes()[0..4], .little));
    // MOVZ X10, #0xfff8, LSL #48 (single instruction!)
    try std.testing.expectEqual(@as(u32, 0xd2ff_ff0a), std.mem.readInt(u32, assembler.bytes()[4..8], .little));
    // MOVN X12, #0xffff, LSL #48 (single instruction for 48-bit payload mask!)
    try std.testing.expectEqual(@as(u32, 0x92ff_ffec), std.mem.readInt(u32, assembler.bytes()[8..12], .little));
    // AND X13, X14, #0x0000_ffff_ffff_ffff
    try std.testing.expectEqual(@as(u32, 0x9240_bdcd), std.mem.readInt(u32, assembler.bytes()[12..16], .little));
    // ADD X11, X11, X0, LSL #3
    try std.testing.expectEqual(@as(u32, 0x8b00_0d6b), std.mem.readInt(u32, assembler.bytes()[16..20], .little));
}

test "AArch64 FP load/store, unary, bitwise, and tbnz encodings" {
    var storage: [48]u8 = undefined;
    var assembler = Assembler.init(&storage);
    try assembler.loadFloat64(0, 21, 16);
    try assembler.storeFloat64(1, 21, 24);
    try assembler.floatNegate64(2, 0);
    try assembler.convertFloat64ToSigned32(9, 0);
    try assembler.orRegister32(9, 10, 11);
    try assembler.eorRegister32(9, 10, 11);
    try assembler.mvnRegister32(9, 10);
    try assembler.lslRegister32(9, 10, 11);
    try assembler.asrRegister32(9, 10, 11);
    try assembler.lsrRegister32(9, 10, 11);
    const tbnz = try assembler.testBitNotZeroPlaceholder(9, 0);
    const target = assembler.position();
    try assembler.ret();
    try assembler.patchTestBranch(tbnz, target);
    const expected = [_]u32{
        0xfd40_0aa0, 0xfd00_0ea1, 0x1e61_4002, 0x1e78_0009,
        0x2a0b_0149, 0x4a0b_0149, 0x2a2a_03e9, 0x1acb_2149,
        0x1acb_2949, 0x1acb_2549, 0x3700_0029, 0xd65f_03c0,
    };
    for (expected, 0..) |instruction, index| {
        try std.testing.expectEqual(instruction, std.mem.readInt(u32, assembler.bytes()[index * 4 ..][0..4], .little));
    }
}

test "AArch64 guarded unsigned remainder encodings" {
    var storage: [56]u8 = undefined;
    var assembler = Assembler.init(&storage);
    try assembler.convertFloat64ToUnsigned32(9, 0);
    try assembler.convertUnsigned32ToFloat64(2, 9);
    try assembler.compareFloat64(0, 2);
    const lhs_fractional = try assembler.branchConditionPlaceholder(.ne);
    const lhs_zero = try assembler.branchZero32Placeholder(9);
    try assembler.convertFloat64ToUnsigned32(10, 1);
    try assembler.convertUnsigned32ToFloat64(2, 10);
    try assembler.compareFloat64(1, 2);
    const rhs_fractional = try assembler.branchConditionPlaceholder(.ne);
    const rhs_zero = try assembler.branchZero32Placeholder(10);
    try assembler.divideUnsigned32(11, 9, 10);
    try assembler.multiplySubtract32(9, 11, 10, 9);
    try assembler.convertUnsigned32ToFloat64(0, 9);
    const slow = assembler.position();
    try assembler.ret();
    try assembler.patchConditionBranch(lhs_fractional, slow);
    try assembler.patchCompareBranch(lhs_zero, slow);
    try assembler.patchConditionBranch(rhs_fractional, slow);
    try assembler.patchCompareBranch(rhs_zero, slow);

    const expected = [_]u32{
        0x1e79_0009, 0x1e63_0122, 0x1e62_2000, 0x5400_0141,
        0x3400_0129, 0x1e79_002a, 0x1e63_0142, 0x1e62_2020,
        0x5400_00a1, 0x3400_008a, 0x1aca_092b, 0x1b0a_a569,
        0x1e63_0120, 0xd65f_03c0,
    };
    for (expected, 0..) |instruction, index| {
        try std.testing.expectEqual(instruction, std.mem.readInt(u32, assembler.bytes()[index * 4 ..][0..4], .little));
    }
}

test "AArch64 guarded unsigned 64-bit arithmetic encodings" {
    var storage: [36]u8 = undefined;
    var assembler = Assembler.init(&storage);
    try assembler.subtractRegister64(9, 10, 11);
    try assembler.multiply64(12, 13, 14);
    try assembler.divideUnsigned64(15, 16, 17);
    try assembler.multiplySubtract64(18, 19, 20, 21);
    try assembler.convertUnsigned64ToFloat64(2, 22);
    try assembler.convertFloat64ToUnsigned64(23, 3);
    try assembler.andRegister32(9, 10, 11);
    try assembler.convertSigned32ToFloat64(2, 9);
    try assembler.ret();

    const expected = [_]u32{
        0xcb0b_0149,
        0x9b0e_7dac,
        0x9ad1_0a0f,
        0x9b14_d672,
        0x9e63_02c2,
        0x9e79_0077,
        0x0a0b_0149,
        0x1e62_0122,
        0xd65f_03c0,
    };
    for (expected, 0..) |instruction, index| {
        try std.testing.expectEqual(instruction, std.mem.readInt(u32, assembler.bytes()[index * 4 ..][0..4], .little));
    }
}

test "AArch64 preserves register-resident numeric stack" {
    var storage: [24]u8 = undefined;
    var assembler = Assembler.init(&storage);
    try assembler.pushFloatPair64(8, 9);
    try assembler.popFloatPair64(8, 9);
    try assembler.moveFloat64(0, 8);
    try assembler.compareImmediate64(25, 9);
    try assembler.subtractImmediate64(25, 25, 9);
    try assembler.ret();
    const expected = [_]u32{ 0x6dbf_27e8, 0x6cc1_27e8, 0x1e60_4100, 0xf100_273f, 0xd100_2739, 0xd65f_03c0 };
    for (expected, 0..) |instruction, index| {
        try std.testing.expectEqual(instruction, std.mem.readInt(u32, assembler.bytes()[index * 4 ..][0..4], .little));
    }
}

test "AArch64 emits a canonical frame-pointer record" {
    var storage: [12]u8 = undefined;
    var assembler = Assembler.init(&storage);
    try assembler.pushPair(29, 30);
    try assembler.establishFramePointer();
    try assembler.popPair(29, 30);
    const expected = [_]u32{ 0xa9bf_7bfd, 0x9100_03fd, 0xa8c1_7bfd };
    for (expected, 0..) |instruction, index| {
        try std.testing.expectEqual(instruction, std.mem.readInt(u32, assembler.bytes()[index * 4 ..][0..4], .little));
    }
}
