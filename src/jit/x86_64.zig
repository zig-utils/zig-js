//! Owned x86-64 machine-code assembler and encoder (#484 / #483 / #1159).
//!
//! Shared zero-dependency emitter for future x86-64 JS JIT and WebAssembly
//! native backends on macOS and Linux (SysV ABI). Supports fixed-buffer and
//! dynamically growing assembly buffers, automatic REX/ModRM/SIB emission,
//! scalar integer & SSE2/SSE4.1 floating-point/vector instructions, hardware
//! atomics, CET `endbr64` landing pads, and deterministic rel32 backpatching.

const std = @import("std");

pub const EmitError = error{ NoSpace, OutOfMemory };
pub const PatchError = error{ BranchOutOfRange, InvalidPatchSite };

/// General-purpose 64-bit / 32-bit x86-64 registers (low 3 bits = encoding,
/// bit 3 = REX extension bit).
pub const Reg = enum(u4) {
    rax = 0,
    rcx = 1,
    rdx = 2,
    rbx = 3,
    rsp = 4,
    rbp = 5,
    rsi = 6,
    rdi = 7,
    r8 = 8,
    r9 = 9,
    r10 = 10,
    r11 = 11,
    r12 = 12,
    r13 = 13,
    r14 = 14,
    r15 = 15,

    pub inline fn low(self: Reg) u3 {
        return @truncate(@intFromEnum(self));
    }

    pub inline fn isHigh(self: Reg) bool {
        return (@intFromEnum(self) & 8) != 0;
    }
};

/// 128-bit SSE/XMM registers (`xmm0..xmm15`).
pub const Xmm = enum(u4) {
    xmm0 = 0,
    xmm1 = 1,
    xmm2 = 2,
    xmm3 = 3,
    xmm4 = 4,
    xmm5 = 5,
    xmm6 = 6,
    xmm7 = 7,
    xmm8 = 8,
    xmm9 = 9,
    xmm10 = 10,
    xmm11 = 11,
    xmm12 = 12,
    xmm13 = 13,
    xmm14 = 14,
    xmm15 = 15,

    pub inline fn low(self: Xmm) u3 {
        return @truncate(@intFromEnum(self));
    }

    pub inline fn isHigh(self: Xmm) bool {
        return (@intFromEnum(self) & 8) != 0;
    }
};

/// All 16 x86-64 condition codes (`cc` field in `Jcc`, `SETcc`, `CMOVcc`).
pub const Condition = enum(u4) {
    o = 0x0, // overflow (OF=1)
    no = 0x1, // not overflow (OF=0)
    b = 0x2, // below / unsigned < (CF=1)
    ae = 0x3, // above or equal / unsigned >= (CF=0)
    e = 0x4, // equal / zero (ZF=1)
    ne = 0x5, // not equal / not zero (ZF=0)
    be = 0x6, // below or equal / unsigned <= (CF=1 or ZF=1)
    a = 0x7, // above / unsigned > (CF=0 and ZF=0)
    s = 0x8, // sign / negative (SF=1)
    ns = 0x9, // not sign (SF=0)
    p = 0xa, // parity / unordered float (PF=1)
    np = 0xb, // not parity / ordered float (PF=0)
    l = 0xc, // less / signed < (SF!=OF)
    ge = 0xd, // greater or equal / signed >= (SF==OF)
    le = 0xe, // less or equal / signed <= (ZF=1 or SF!=OF)
    g = 0xf, // greater / signed > (ZF=0 and SF==OF)

    pub inline fn inverted(self: Condition) Condition {
        return @enumFromInt(@intFromEnum(self) ^ 1);
    }
};

pub const Scale = enum(u2) {
    x1 = 0,
    x2 = 1,
    x4 = 2,
    x8 = 3,
};

/// Memory operand `[base + disp]` or `[base + index * scale + disp]`.
/// `index == .rsp` is forbidden by x86-64 SIB encoding (`index = 0b100` means none).
pub const Mem = struct {
    base: Reg,
    index: ?Reg = null,
    scale: Scale = .x1,
    disp: i32 = 0,

    pub fn baseDisp(base: Reg, disp: i32) Mem {
        return .{ .base = base, .disp = disp };
    }

    pub fn indexed(base: Reg, index: Reg, scale: Scale, disp: i32) Mem {
        std.debug.assert(index != .rsp);
        return .{ .base = base, .index = index, .scale = scale, .disp = disp };
    }
};

/// SSE4.1 `ROUNDSS`/`ROUNDSD` rounding mode immediates (with precision exception suppressed).
pub const RoundMode = enum(u8) {
    nearest = 0x08, // round to nearest even + suppress inexact
    floor = 0x09, // round toward -inf + suppress inexact
    ceil = 0x0a, // round toward +inf + suppress inexact
    trunc = 0x0b, // round toward zero + suppress inexact
};

/// Collect forward exits so generated x86-64 artifacts share one terminal ABI epilogue.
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
        self.branches.appendAssumeCapacity(try assembler.jmpPlaceholder());
    }

    pub fn patchAll(self: *const ReturnBranches, assembler: *Assembler, epilogue_offset: usize) PatchError!void {
        for (self.branches.items) |site| try assembler.patchRel32(site, epilogue_offset);
    }
};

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

    fn reserve(self: *Assembler, n: usize) EmitError!void {
        if (self.buffer.len - self.offset >= n) return;
        const a = self.allocator orelse return error.NoSpace;
        const new_cap = @max(self.buffer.len * 2, self.offset + n);
        self.buffer = try a.realloc(self.buffer, new_cap);
    }

    pub fn emit8(self: *Assembler, b: u8) EmitError!void {
        try self.reserve(1);
        self.buffer[self.offset] = b;
        self.offset += 1;
    }

    pub fn emitBytes(self: *Assembler, slice: []const u8) EmitError!void {
        try self.reserve(slice.len);
        @memcpy(self.buffer[self.offset..][0..slice.len], slice);
        self.offset += slice.len;
    }

    pub fn emit16(self: *Assembler, v: u16) EmitError!void {
        try self.reserve(2);
        std.mem.writeInt(u16, self.buffer[self.offset..][0..2], v, .little);
        self.offset += 2;
    }

    pub fn emit32(self: *Assembler, v: u32) EmitError!void {
        try self.reserve(4);
        std.mem.writeInt(u32, self.buffer[self.offset..][0..4], v, .little);
        self.offset += 4;
    }

    pub fn emit64(self: *Assembler, v: u64) EmitError!void {
        try self.reserve(8);
        std.mem.writeInt(u64, self.buffer[self.offset..][0..8], v, .little);
        self.offset += 8;
    }

    // ---- Low-level REX / ModRM / SIB helpers ------------------------------

    inline fn emitRex(self: *Assembler, w: bool, r: bool, x: bool, b: bool) EmitError!void {
        if (!w and !r and !x and !b) return;
        const rex: u8 = 0x40 |
            (@as(u8, @intFromBool(w)) << 3) |
            (@as(u8, @intFromBool(r)) << 2) |
            (@as(u8, @intFromBool(x)) << 1) |
            @as(u8, @intFromBool(b));
        try self.emit8(rex);
    }

    /// Force a REX prefix even when W=R=X=B=0 (required for low byte registers `spl`/`bpl`/`sil`/`dil`).
    inline fn emitRexByte(self: *Assembler, r: bool, x: bool, b: bool, force_rex: bool) EmitError!void {
        if (!r and !x and !b and !force_rex) return;
        const rex: u8 = 0x40 |
            (@as(u8, @intFromBool(r)) << 2) |
            (@as(u8, @intFromBool(x)) << 1) |
            @as(u8, @intFromBool(b));
        try self.emit8(rex);
    }

    inline fn emitModRmReg(self: *Assembler, reg_field: u3, rm: u3) EmitError!void {
        try self.emit8(0xc0 | (@as(u8, reg_field) << 3) | rm);
    }

    fn emitModRmMem(self: *Assembler, reg_field: u3, mem: Mem) EmitError!void {
        const base_low = mem.base.low();
        const needs_sib = mem.index != null or base_low == 4; // rsp / r12 requires SIB
        const mod: u2 = if (mem.disp == 0 and base_low != 5) // rbp / r13 cannot use mod=00 disp0
            0b00
        else if (mem.disp >= -128 and mem.disp <= 127)
            0b01
        else
            0b10;

        const rm: u3 = if (needs_sib) 0b100 else base_low;
        try self.emit8((@as(u8, mod) << 6) | (@as(u8, reg_field) << 3) | rm);
        if (needs_sib) {
            const idx_bits: u3 = if (mem.index) |idx| blk: {
                std.debug.assert(idx != .rsp);
                break :blk idx.low();
            } else 0b100; // no index
            const scale_bits: u2 = if (mem.index != null) @intFromEnum(mem.scale) else 0;
            try self.emit8((@as(u8, scale_bits) << 6) | (@as(u8, idx_bits) << 3) | base_low);
        }
        switch (mod) {
            0b00 => {},
            0b01 => try self.emit8(@bitCast(@as(i8, @intCast(mem.disp)))),
            0b10 => try self.emit32(@bitCast(mem.disp)),
            0b11 => unreachable,
        }
    }

    inline fn emitRexForMem(self: *Assembler, w: bool, r_high: bool, mem: Mem) EmitError!void {
        const x_high = if (mem.index) |idx| idx.isHigh() else false;
        try self.emitRex(w, r_high, x_high, mem.base.isHigh());
    }

    // ---- Control flow, landing pads, stack --------------------------------

    pub fn nop(self: *Assembler) EmitError!void {
        try self.emit8(0x90);
    }

    pub fn ret(self: *Assembler) EmitError!void {
        try self.emit8(0xc3);
    }

    pub fn ud2(self: *Assembler) EmitError!void {
        try self.emitBytes(&.{ 0x0f, 0x0b });
    }

    pub fn int3(self: *Assembler) EmitError!void {
        try self.emit8(0xcc);
    }

    /// Intel CET indirect branch target landing pad (`endbr64`: F3 0F 1E FA).
    pub fn endbr64(self: *Assembler) EmitError!void {
        try self.emitBytes(&.{ 0xf3, 0x0f, 0x1e, 0xfa });
    }

    pub fn pause(self: *Assembler) EmitError!void {
        try self.emitBytes(&.{ 0xf3, 0x90 });
    }

    pub fn mfence(self: *Assembler) EmitError!void {
        try self.emitBytes(&.{ 0x0f, 0xae, 0xf0 });
    }

    pub fn pushReg(self: *Assembler, r: Reg) EmitError!void {
        try self.emitRex(false, false, false, r.isHigh());
        try self.emit8(0x50 + @as(u8, r.low()));
    }

    pub fn popReg(self: *Assembler, r: Reg) EmitError!void {
        try self.emitRex(false, false, false, r.isHigh());
        try self.emit8(0x58 + @as(u8, r.low()));
    }

    /// Emit `jmp rel32` placeholder and return the byte offset of the rel32 slot.
    pub fn jmpPlaceholder(self: *Assembler) EmitError!usize {
        try self.emit8(0xe9);
        const site = self.offset;
        try self.emit32(0);
        return site;
    }

    /// Emit `jcc rel32` placeholder and return the byte offset of the rel32 slot.
    pub fn jccPlaceholder(self: *Assembler, cond: Condition) EmitError!usize {
        try self.emit8(0x0f);
        try self.emit8(0x80 | @as(u8, @intFromEnum(cond)));
        const site = self.offset;
        try self.emit32(0);
        return site;
    }

    /// Emit `call rel32` placeholder and return the byte offset of the rel32 slot.
    pub fn callPlaceholder(self: *Assembler) EmitError!usize {
        try self.emit8(0xe8);
        const site = self.offset;
        try self.emit32(0);
        return site;
    }

    /// Patch a `jmp`/`jcc`/`call` rel32 displacement slot returned by `*Placeholder`.
    pub fn patchRel32(self: *Assembler, disp_site: usize, target_offset: usize) PatchError!void {
        if (disp_site + 4 > self.offset or target_offset > self.offset) return error.InvalidPatchSite;
        const next_rip: i64 = @intCast(disp_site + 4);
        const target: i64 = @intCast(target_offset);
        const rel = target - next_rip;
        if (rel < std.math.minInt(i32) or rel > std.math.maxInt(i32)) return error.BranchOutOfRange;
        std.mem.writeInt(i32, self.buffer[disp_site..][0..4], @intCast(rel), .little);
    }

    pub fn callReg(self: *Assembler, target: Reg) EmitError!void {
        try self.emitRex(false, false, false, target.isHigh());
        try self.emit8(0xff);
        try self.emitModRmReg(2, target.low());
    }

    pub fn jmpReg(self: *Assembler, target: Reg) EmitError!void {
        try self.emitRex(false, false, false, target.isHigh());
        try self.emit8(0xff);
        try self.emitModRmReg(4, target.low());
    }

    // ---- Data movement & memory -------------------------------------------

    pub fn movReg64(self: *Assembler, dst: Reg, src: Reg) EmitError!void {
        if (dst == src) return;
        try self.emitRex(true, src.isHigh(), false, dst.isHigh());
        try self.emit8(0x89);
        try self.emitModRmReg(src.low(), dst.low());
    }

    /// Always emits even when `dst == src` because 32-bit MOV zero-extends into 64 bits.
    pub fn movReg32(self: *Assembler, dst: Reg, src: Reg) EmitError!void {
        try self.emitRex(false, src.isHigh(), false, dst.isHigh());
        try self.emit8(0x89);
        try self.emitModRmReg(src.low(), dst.low());
    }

    pub fn movImm32(self: *Assembler, dst: Reg, imm: u32) EmitError!void {
        if (imm == 0) {
            // `xor r32, r32` (2-3 bytes, zero-extends to 64-bit, breaks dependency chain).
            try self.emitRex(false, dst.isHigh(), false, dst.isHigh());
            try self.emit8(0x31);
            try self.emitModRmReg(dst.low(), dst.low());
            return;
        }
        try self.emitRex(false, false, false, dst.isHigh());
        try self.emit8(0xb8 + @as(u8, dst.low()));
        try self.emit32(imm);
    }

    pub fn movImm64(self: *Assembler, dst: Reg, imm: u64) EmitError!void {
        if (imm <= std.math.maxInt(u32)) {
            try self.movImm32(dst, @truncate(imm));
            return;
        }
        const signed: i64 = @bitCast(imm);
        if (signed >= std.math.minInt(i32) and signed <= std.math.maxInt(i32)) {
            // `mov r/m64, sign_extended_imm32` (7 bytes vs 10 bytes for movabs).
            try self.emitRex(true, false, false, dst.isHigh());
            try self.emit8(0xc7);
            try self.emitModRmReg(0, dst.low());
            try self.emit32(@bitCast(@as(i32, @intCast(signed))));
            return;
        }
        // `movabs r64, imm64`
        try self.emitRex(true, false, false, dst.isHigh());
        try self.emit8(0xb8 + @as(u8, dst.low()));
        try self.emit64(imm);
    }

    pub fn lea64(self: *Assembler, dst: Reg, mem: Mem) EmitError!void {
        try self.emitRexForMem(true, dst.isHigh(), mem);
        try self.emit8(0x8d);
        try self.emitModRmMem(dst.low(), mem);
    }

    /// 32-bit `LEA r32, [mem]`: computes the 32-bit effective address and
    /// zero-extends into the full 64-bit destination GPR without modifying flags.
    pub fn lea32(self: *Assembler, dst: Reg, mem: Mem) EmitError!void {
        try self.emitRexForMem(false, dst.isHigh(), mem);
        try self.emit8(0x8d);
        try self.emitModRmMem(dst.low(), mem);
    }

    /// Emit `lea dst, [rip + disp32]` and return the offset of the rel32 slot
    /// for `patchRel32(site, target)`.
    pub fn leaRipRelPlaceholder(self: *Assembler, dst: Reg) EmitError!usize {
        try self.emitRex(true, dst.isHigh(), false, false);
        try self.emit8(0x8d);
        try self.emit8((@as(u8, dst.low()) << 3) | 5);
        const site = self.position();
        try self.emit32(0);
        return site;
    }

    pub fn load64(self: *Assembler, dst: Reg, mem: Mem) EmitError!void {
        try self.emitRexForMem(true, dst.isHigh(), mem);
        try self.emit8(0x8b);
        try self.emitModRmMem(dst.low(), mem);
    }

    pub fn load32(self: *Assembler, dst: Reg, mem: Mem) EmitError!void {
        try self.emitRexForMem(false, dst.isHigh(), mem);
        try self.emit8(0x8b);
        try self.emitModRmMem(dst.low(), mem);
    }

    pub fn load32SignExt64(self: *Assembler, dst: Reg, mem: Mem) EmitError!void {
        try self.emitRexForMem(true, dst.isHigh(), mem);
        try self.emit8(0x63); // MOVSXD r64, r/m32
        try self.emitModRmMem(dst.low(), mem);
    }

    pub fn load16ZeroExt(self: *Assembler, dst: Reg, mem: Mem) EmitError!void {
        try self.emitRexForMem(false, dst.isHigh(), mem);
        try self.emitBytes(&.{ 0x0f, 0xb7 }); // MOVZX r32, m16
        try self.emitModRmMem(dst.low(), mem);
    }

    pub fn load16SignExt64(self: *Assembler, dst: Reg, mem: Mem) EmitError!void {
        try self.emitRexForMem(true, dst.isHigh(), mem);
        try self.emitBytes(&.{ 0x0f, 0xbf }); // MOVSX r64, m16
        try self.emitModRmMem(dst.low(), mem);
    }

    /// Sign-extends m16 to r32 and zero-extends the upper 32 bits of the GPR.
    pub fn load16SignExt32(self: *Assembler, dst: Reg, mem: Mem) EmitError!void {
        try self.emitRexForMem(false, dst.isHigh(), mem);
        try self.emitBytes(&.{ 0x0f, 0xbf }); // MOVSX r32, m16
        try self.emitModRmMem(dst.low(), mem);
    }

    pub fn load8ZeroExt(self: *Assembler, dst: Reg, mem: Mem) EmitError!void {
        try self.emitRexForMem(false, dst.isHigh(), mem);
        try self.emitBytes(&.{ 0x0f, 0xb6 }); // MOVZX r32, m8
        try self.emitModRmMem(dst.low(), mem);
    }

    pub fn load8SignExt64(self: *Assembler, dst: Reg, mem: Mem) EmitError!void {
        try self.emitRexForMem(true, dst.isHigh(), mem);
        try self.emitBytes(&.{ 0x0f, 0xbe }); // MOVSX r64, m8
        try self.emitModRmMem(dst.low(), mem);
    }

    /// Sign-extends m8 to r32 and zero-extends the upper 32 bits of the GPR.
    pub fn load8SignExt32(self: *Assembler, dst: Reg, mem: Mem) EmitError!void {
        try self.emitRexForMem(false, dst.isHigh(), mem);
        try self.emitBytes(&.{ 0x0f, 0xbe }); // MOVSX r32, m8
        try self.emitModRmMem(dst.low(), mem);
    }

    pub fn store64(self: *Assembler, mem: Mem, src: Reg) EmitError!void {
        try self.emitRexForMem(true, src.isHigh(), mem);
        try self.emit8(0x89);
        try self.emitModRmMem(src.low(), mem);
    }

    pub fn store32(self: *Assembler, mem: Mem, src: Reg) EmitError!void {
        try self.emitRexForMem(false, src.isHigh(), mem);
        try self.emit8(0x89);
        try self.emitModRmMem(src.low(), mem);
    }

    pub fn store16(self: *Assembler, mem: Mem, src: Reg) EmitError!void {
        try self.emit8(0x66);
        try self.emitRexForMem(false, src.isHigh(), mem);
        try self.emit8(0x89);
        try self.emitModRmMem(src.low(), mem);
    }

    pub fn store8(self: *Assembler, mem: Mem, src: Reg) EmitError!void {
        const force_rex = @intFromEnum(src) >= 4 and @intFromEnum(src) <= 7;
        const x_high = if (mem.index) |idx| idx.isHigh() else false;
        try self.emitRexByte(src.isHigh(), x_high, mem.base.isHigh(), force_rex);
        try self.emit8(0x88);
        try self.emitModRmMem(src.low(), mem);
    }

    // ---- Integer ALU, shifts, multiply, divide, bitops --------------------

    pub const AluOp = enum(u3) {
        add = 0,
        or_ = 1,
        and_ = 4,
        sub = 5,
        xor_ = 6,
        cmp = 7,
    };

    pub fn aluReg64(self: *Assembler, op: AluOp, dst: Reg, src: Reg) EmitError!void {
        try self.emitRex(true, src.isHigh(), false, dst.isHigh());
        try self.emit8((@as(u8, @intFromEnum(op)) << 3) | 0x01);
        try self.emitModRmReg(src.low(), dst.low());
    }

    pub fn aluReg32(self: *Assembler, op: AluOp, dst: Reg, src: Reg) EmitError!void {
        try self.emitRex(false, src.isHigh(), false, dst.isHigh());
        try self.emit8((@as(u8, @intFromEnum(op)) << 3) | 0x01);
        try self.emitModRmReg(src.low(), dst.low());
    }

    pub fn aluImm64(self: *Assembler, op: AluOp, dst: Reg, imm: i32) EmitError!void {
        try self.emitRex(true, false, false, dst.isHigh());
        if (imm >= -128 and imm <= 127) {
            try self.emit8(0x83);
            try self.emitModRmReg(@intFromEnum(op), dst.low());
            try self.emit8(@bitCast(@as(i8, @intCast(imm))));
        } else {
            try self.emit8(0x81);
            try self.emitModRmReg(@intFromEnum(op), dst.low());
            try self.emit32(@bitCast(imm));
        }
    }

    pub fn aluImm32(self: *Assembler, op: AluOp, dst: Reg, imm: i32) EmitError!void {
        try self.emitRex(false, false, false, dst.isHigh());
        if (imm >= -128 and imm <= 127) {
            try self.emit8(0x83);
            try self.emitModRmReg(@intFromEnum(op), dst.low());
            try self.emit8(@bitCast(@as(i8, @intCast(imm))));
        } else {
            try self.emit8(0x81);
            try self.emitModRmReg(@intFromEnum(op), dst.low());
            try self.emit32(@bitCast(imm));
        }
    }

    pub fn testReg64(self: *Assembler, a: Reg, b: Reg) EmitError!void {
        try self.emitRex(true, b.isHigh(), false, a.isHigh());
        try self.emit8(0x85);
        try self.emitModRmReg(b.low(), a.low());
    }

    pub fn testReg32(self: *Assembler, a: Reg, b: Reg) EmitError!void {
        try self.emitRex(false, b.isHigh(), false, a.isHigh());
        try self.emit8(0x85);
        try self.emitModRmReg(b.low(), a.low());
    }

    pub fn testImm32(self: *Assembler, reg: Reg, imm: u32) EmitError!void {
        try self.emitRex(false, false, false, reg.isHigh());
        try self.emit8(0xf7);
        try self.emitModRmReg(0, reg.low());
        try self.emit32(imm);
    }

    pub fn neg64(self: *Assembler, dst: Reg) EmitError!void {
        try self.emitRex(true, false, false, dst.isHigh());
        try self.emit8(0xf7);
        try self.emitModRmReg(3, dst.low());
    }

    pub fn not64(self: *Assembler, dst: Reg) EmitError!void {
        try self.emitRex(true, false, false, dst.isHigh());
        try self.emit8(0xf7);
        try self.emitModRmReg(2, dst.low());
    }

    pub fn imulReg64(self: *Assembler, dst: Reg, src: Reg) EmitError!void {
        try self.emitRex(true, dst.isHigh(), false, src.isHigh());
        try self.emitBytes(&.{ 0x0f, 0xaf });
        try self.emitModRmReg(dst.low(), src.low());
    }

    pub fn imulReg32(self: *Assembler, dst: Reg, src: Reg) EmitError!void {
        try self.emitRex(false, dst.isHigh(), false, src.isHigh());
        try self.emitBytes(&.{ 0x0f, 0xaf });
        try self.emitModRmReg(dst.low(), src.low());
    }

    pub fn cdq(self: *Assembler) EmitError!void {
        try self.emit8(0x99);
    }

    pub fn cqo(self: *Assembler) EmitError!void {
        try self.emitBytes(&.{ 0x48, 0x99 });
    }

    pub fn mul64(self: *Assembler, src: Reg) EmitError!void {
        try self.emitRex(true, false, false, src.isHigh());
        try self.emit8(0xf7);
        try self.emitModRmReg(4, src.low());
    }

    pub fn imulWide64(self: *Assembler, src: Reg) EmitError!void {
        try self.emitRex(true, false, false, src.isHigh());
        try self.emit8(0xf7);
        try self.emitModRmReg(5, src.low());
    }

    /// 3-operand 32-bit immediate multiply: `imul dst32, src32, imm8/imm32`
    /// (zero-extends upper 32 bits of `dst`).
    pub fn imulImm32(self: *Assembler, dst: Reg, src: Reg, imm: i32) EmitError!void {
        try self.emitRex(false, dst.isHigh(), false, src.isHigh());
        if (imm >= -128 and imm <= 127) {
            try self.emit8(0x6b);
            try self.emitModRmReg(dst.low(), src.low());
            try self.emit8(@bitCast(@as(i8, @intCast(imm))));
        } else {
            try self.emit8(0x69);
            try self.emitModRmReg(dst.low(), src.low());
            try self.emit32(@bitCast(imm));
        }
    }

    /// 3-operand 64-bit immediate multiply: `imul dst64, src64, sign_extended_imm8/imm32`.
    pub fn imulImm64(self: *Assembler, dst: Reg, src: Reg, imm: i32) EmitError!void {
        try self.emitRex(true, dst.isHigh(), false, src.isHigh());
        if (imm >= -128 and imm <= 127) {
            try self.emit8(0x6b);
            try self.emitModRmReg(dst.low(), src.low());
            try self.emit8(@bitCast(@as(i8, @intCast(imm))));
        } else {
            try self.emit8(0x69);
            try self.emitModRmReg(dst.low(), src.low());
            try self.emit32(@bitCast(imm));
        }
    }

    pub fn idiv64(self: *Assembler, divisor: Reg) EmitError!void {
        try self.emitRex(true, false, false, divisor.isHigh());
        try self.emit8(0xf7);
        try self.emitModRmReg(7, divisor.low());
    }

    pub fn idiv32(self: *Assembler, divisor: Reg) EmitError!void {
        try self.emitRex(false, false, false, divisor.isHigh());
        try self.emit8(0xf7);
        try self.emitModRmReg(7, divisor.low());
    }

    pub fn div64(self: *Assembler, divisor: Reg) EmitError!void {
        try self.emitRex(true, false, false, divisor.isHigh());
        try self.emit8(0xf7);
        try self.emitModRmReg(6, divisor.low());
    }

    pub fn div32(self: *Assembler, divisor: Reg) EmitError!void {
        try self.emitRex(false, false, false, divisor.isHigh());
        try self.emit8(0xf7);
        try self.emitModRmReg(6, divisor.low());
    }

    pub const ShiftOp = enum(u3) {
        rol = 0,
        ror = 1,
        shl = 4,
        shr = 5,
        sar = 7,
    };

    pub fn shiftImm64(self: *Assembler, op: ShiftOp, dst: Reg, count: u6) EmitError!void {
        try self.emitRex(true, false, false, dst.isHigh());
        if (count == 1) {
            try self.emit8(0xd1);
            try self.emitModRmReg(@intFromEnum(op), dst.low());
        } else {
            try self.emit8(0xc1);
            try self.emitModRmReg(@intFromEnum(op), dst.low());
            try self.emit8(count);
        }
    }

    pub fn shiftImm32(self: *Assembler, op: ShiftOp, dst: Reg, count: u5) EmitError!void {
        try self.emitRex(false, false, false, dst.isHigh());
        if (count == 1) {
            try self.emit8(0xd1);
            try self.emitModRmReg(@intFromEnum(op), dst.low());
        } else {
            try self.emit8(0xc1);
            try self.emitModRmReg(@intFromEnum(op), dst.low());
            try self.emit8(count);
        }
    }

    pub fn shiftCl64(self: *Assembler, op: ShiftOp, dst: Reg) EmitError!void {
        try self.emitRex(true, false, false, dst.isHigh());
        try self.emit8(0xd3);
        try self.emitModRmReg(@intFromEnum(op), dst.low());
    }

    pub fn shiftCl32(self: *Assembler, op: ShiftOp, dst: Reg) EmitError!void {
        try self.emitRex(false, false, false, dst.isHigh());
        try self.emit8(0xd3);
        try self.emitModRmReg(@intFromEnum(op), dst.low());
    }

    pub fn setcc(self: *Assembler, cond: Condition, dst: Reg) EmitError!void {
        const force_rex = @intFromEnum(dst) >= 4 and @intFromEnum(dst) <= 7;
        try self.emitRexByte(false, false, dst.isHigh(), force_rex);
        try self.emit8(0x0f);
        try self.emit8(0x90 | @as(u8, @intFromEnum(cond)));
        try self.emitModRmReg(0, dst.low());
    }

    pub fn cmovcc64(self: *Assembler, cond: Condition, dst: Reg, src: Reg) EmitError!void {
        try self.emitRex(true, dst.isHigh(), false, src.isHigh());
        try self.emit8(0x0f);
        try self.emit8(0x40 | @as(u8, @intFromEnum(cond)));
        try self.emitModRmReg(dst.low(), src.low());
    }

    pub fn movzxByteTo32(self: *Assembler, dst: Reg, src: Reg) EmitError!void {
        const force_rex = @intFromEnum(src) >= 4 and @intFromEnum(src) <= 7;
        try self.emitRexByte(dst.isHigh(), false, src.isHigh(), force_rex);
        try self.emitBytes(&.{ 0x0f, 0xb6 });
        try self.emitModRmReg(dst.low(), src.low());
    }

    pub fn movsxd(self: *Assembler, dst: Reg, src: Reg) EmitError!void {
        try self.emitRex(true, dst.isHigh(), false, src.isHigh());
        try self.emit8(0x63);
        try self.emitModRmReg(dst.low(), src.low());
    }

    pub fn movsxByteTo64(self: *Assembler, dst: Reg, src: Reg) EmitError!void {
        try self.emitRex(true, dst.isHigh(), false, src.isHigh());
        try self.emitBytes(&.{ 0x0f, 0xbe });
        try self.emitModRmReg(dst.low(), src.low());
    }

    pub fn movsxWordTo64(self: *Assembler, dst: Reg, src: Reg) EmitError!void {
        try self.emitRex(true, dst.isHigh(), false, src.isHigh());
        try self.emitBytes(&.{ 0x0f, 0xbf });
        try self.emitModRmReg(dst.low(), src.low());
    }

    pub fn popcnt64(self: *Assembler, dst: Reg, src: Reg) EmitError!void {
        try self.emit8(0xf3);
        try self.emitRex(true, dst.isHigh(), false, src.isHigh());
        try self.emitBytes(&.{ 0x0f, 0xb8 });
        try self.emitModRmReg(dst.low(), src.low());
    }

    pub fn popcnt32(self: *Assembler, dst: Reg, src: Reg) EmitError!void {
        try self.emit8(0xf3);
        try self.emitRex(false, dst.isHigh(), false, src.isHigh());
        try self.emitBytes(&.{ 0x0f, 0xb8 });
        try self.emitModRmReg(dst.low(), src.low());
    }

    pub fn bsf32(self: *Assembler, dst: Reg, src: Reg) EmitError!void {
        try self.emitRex(false, dst.isHigh(), false, src.isHigh());
        try self.emitBytes(&.{ 0x0f, 0xbc });
        try self.emitModRmReg(dst.low(), src.low());
    }

    pub fn bsf64(self: *Assembler, dst: Reg, src: Reg) EmitError!void {
        try self.emitRex(true, dst.isHigh(), false, src.isHigh());
        try self.emitBytes(&.{ 0x0f, 0xbc });
        try self.emitModRmReg(dst.low(), src.low());
    }

    pub fn bsr32(self: *Assembler, dst: Reg, src: Reg) EmitError!void {
        try self.emitRex(false, dst.isHigh(), false, src.isHigh());
        try self.emitBytes(&.{ 0x0f, 0xbd });
        try self.emitModRmReg(dst.low(), src.low());
    }

    pub fn bsr64(self: *Assembler, dst: Reg, src: Reg) EmitError!void {
        try self.emitRex(true, dst.isHigh(), false, src.isHigh());
        try self.emitBytes(&.{ 0x0f, 0xbd });
        try self.emitModRmReg(dst.low(), src.low());
    }

    // ---- Hardware atomics (LOCK prefix) -----------------------------------

    pub fn lockXadd64(self: *Assembler, mem: Mem, reg: Reg) EmitError!void {
        try self.emit8(0xf0); // LOCK
        try self.emitRexForMem(true, reg.isHigh(), mem);
        try self.emitBytes(&.{ 0x0f, 0xc1 });
        try self.emitModRmMem(reg.low(), mem);
    }

    pub fn lockXadd32(self: *Assembler, mem: Mem, reg: Reg) EmitError!void {
        try self.emit8(0xf0);
        try self.emitRexForMem(false, reg.isHigh(), mem);
        try self.emitBytes(&.{ 0x0f, 0xc1 });
        try self.emitModRmMem(reg.low(), mem);
    }

    pub fn lockCmpxchg64(self: *Assembler, mem: Mem, replacement: Reg) EmitError!void {
        try self.emit8(0xf0);
        try self.emitRexForMem(true, replacement.isHigh(), mem);
        try self.emitBytes(&.{ 0x0f, 0xb1 });
        try self.emitModRmMem(replacement.low(), mem);
    }

    pub fn lockCmpxchg32(self: *Assembler, mem: Mem, replacement: Reg) EmitError!void {
        try self.emit8(0xf0);
        try self.emitRexForMem(false, replacement.isHigh(), mem);
        try self.emitBytes(&.{ 0x0f, 0xb1 });
        try self.emitModRmMem(replacement.low(), mem);
    }

    pub fn lockCmpxchg16(self: *Assembler, mem: Mem, replacement: Reg) EmitError!void {
        try self.emitBytes(&.{ 0x66, 0xf0 });
        try self.emitRexForMem(false, replacement.isHigh(), mem);
        try self.emitBytes(&.{ 0x0f, 0xb1 });
        try self.emitModRmMem(replacement.low(), mem);
    }

    pub fn lockCmpxchg8(self: *Assembler, mem: Mem, replacement: Reg) EmitError!void {
        try self.emit8(0xf0);
        const force_rex = @intFromEnum(replacement) >= 4 and @intFromEnum(replacement) <= 7;
        const x_high = if (mem.index) |idx| idx.isHigh() else false;
        try self.emitRexByte(replacement.isHigh(), x_high, mem.base.isHigh(), force_rex);
        try self.emitBytes(&.{ 0x0f, 0xb0 });
        try self.emitModRmMem(replacement.low(), mem);
    }

    pub fn xchgMem64(self: *Assembler, mem: Mem, reg: Reg) EmitError!void {
        // XCHG with memory operand implicitly asserts LOCK on x86-64.
        try self.emitRexForMem(true, reg.isHigh(), mem);
        try self.emit8(0x87);
        try self.emitModRmMem(reg.low(), mem);
    }

    pub fn xchgMem32(self: *Assembler, mem: Mem, reg: Reg) EmitError!void {
        try self.emitRexForMem(false, reg.isHigh(), mem);
        try self.emit8(0x87);
        try self.emitModRmMem(reg.low(), mem);
    }

    pub fn xchgMem16(self: *Assembler, mem: Mem, reg: Reg) EmitError!void {
        try self.emit8(0x66);
        try self.emitRexForMem(false, reg.isHigh(), mem);
        try self.emit8(0x87);
        try self.emitModRmMem(reg.low(), mem);
    }

    pub fn xchgMem8(self: *Assembler, mem: Mem, reg: Reg) EmitError!void {
        const force_rex = @intFromEnum(reg) >= 4 and @intFromEnum(reg) <= 7;
        const x_high = if (mem.index) |idx| idx.isHigh() else false;
        try self.emitRexByte(reg.isHigh(), x_high, mem.base.isHigh(), force_rex);
        try self.emit8(0x86);
        try self.emitModRmMem(reg.low(), mem);
    }

    // ---- SSE2 / SSE4.1 floating-point & 128-bit SIMD ----------------------

    fn emitSseRegReg(self: *Assembler, prefix: ?u8, opcode: u8, dst: Xmm, src: Xmm) EmitError!void {
        if (prefix) |p| try self.emit8(p);
        try self.emitRex(false, dst.isHigh(), false, src.isHigh());
        try self.emitBytes(&.{ 0x0f, opcode });
        try self.emitModRmReg(dst.low(), src.low());
    }

    pub fn movsdReg(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void {
        if (dst == src) return;
        try self.emitSseRegReg(0xf2, 0x10, dst, src);
    }

    pub fn loadSd(self: *Assembler, dst: Xmm, mem: Mem) EmitError!void {
        try self.emit8(0xf2);
        try self.emitRexForMem(false, dst.isHigh(), mem);
        try self.emitBytes(&.{ 0x0f, 0x10 });
        try self.emitModRmMem(dst.low(), mem);
    }

    pub fn storeSd(self: *Assembler, mem: Mem, src: Xmm) EmitError!void {
        try self.emit8(0xf2);
        try self.emitRexForMem(false, src.isHigh(), mem);
        try self.emitBytes(&.{ 0x0f, 0x11 });
        try self.emitModRmMem(src.low(), mem);
    }

    pub fn loadSs(self: *Assembler, dst: Xmm, mem: Mem) EmitError!void {
        try self.emit8(0xf3);
        try self.emitRexForMem(false, dst.isHigh(), mem);
        try self.emitBytes(&.{ 0x0f, 0x10 });
        try self.emitModRmMem(dst.low(), mem);
    }

    pub fn storeSs(self: *Assembler, mem: Mem, src: Xmm) EmitError!void {
        try self.emit8(0xf3);
        try self.emitRexForMem(false, src.isHigh(), mem);
        try self.emitBytes(&.{ 0x0f, 0x11 });
        try self.emitModRmMem(src.low(), mem);
    }

    pub fn movqFromGpr(self: *Assembler, dst: Xmm, src: Reg) EmitError!void {
        try self.emit8(0x66);
        try self.emitRex(true, dst.isHigh(), false, src.isHigh());
        try self.emitBytes(&.{ 0x0f, 0x6e });
        try self.emitModRmReg(dst.low(), src.low());
    }

    pub fn movqToGpr(self: *Assembler, dst: Reg, src: Xmm) EmitError!void {
        try self.emit8(0x66);
        try self.emitRex(true, src.isHigh(), false, dst.isHigh());
        try self.emitBytes(&.{ 0x0f, 0x7e });
        try self.emitModRmReg(src.low(), dst.low());
    }

    pub fn movdFromGpr(self: *Assembler, dst: Xmm, src: Reg) EmitError!void {
        try self.emit8(0x66);
        try self.emitRex(false, dst.isHigh(), false, src.isHigh());
        try self.emitBytes(&.{ 0x0f, 0x6e });
        try self.emitModRmReg(dst.low(), src.low());
    }

    pub fn movdToGpr(self: *Assembler, dst: Reg, src: Xmm) EmitError!void {
        try self.emit8(0x66);
        try self.emitRex(false, src.isHigh(), false, dst.isHigh());
        try self.emitBytes(&.{ 0x0f, 0x7e });
        try self.emitModRmReg(src.low(), dst.low());
    }

    pub fn addsd(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void {
        try self.emitSseRegReg(0xf2, 0x58, dst, src);
    }
    pub fn subsd(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void {
        try self.emitSseRegReg(0xf2, 0x5c, dst, src);
    }
    pub fn mulsd(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void {
        try self.emitSseRegReg(0xf2, 0x59, dst, src);
    }
    pub fn divsd(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void {
        try self.emitSseRegReg(0xf2, 0x5e, dst, src);
    }
    pub fn sqrtsd(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void {
        try self.emitSseRegReg(0xf2, 0x51, dst, src);
    }
    pub fn minsd(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void {
        try self.emitSseRegReg(0xf2, 0x5d, dst, src);
    }
    pub fn maxsd(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void {
        try self.emitSseRegReg(0xf2, 0x5f, dst, src);
    }

    pub fn addss(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void {
        try self.emitSseRegReg(0xf3, 0x58, dst, src);
    }
    pub fn subss(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void {
        try self.emitSseRegReg(0xf3, 0x5c, dst, src);
    }
    pub fn mulss(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void {
        try self.emitSseRegReg(0xf3, 0x59, dst, src);
    }
    pub fn divss(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void {
        try self.emitSseRegReg(0xf3, 0x5e, dst, src);
    }
    pub fn sqrtss(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void {
        try self.emitSseRegReg(0xf3, 0x51, dst, src);
    }
    pub fn minss(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void {
        try self.emitSseRegReg(0xf3, 0x5d, dst, src);
    }
    pub fn maxss(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void {
        try self.emitSseRegReg(0xf3, 0x5f, dst, src);
    }

    pub fn ucomisd(self: *Assembler, a: Xmm, b: Xmm) EmitError!void {
        try self.emitSseRegReg(0x66, 0x2e, a, b);
    }
    pub fn ucomiss(self: *Assembler, a: Xmm, b: Xmm) EmitError!void {
        try self.emitSseRegReg(null, 0x2e, a, b);
    }

    pub fn cvtsi2sd32(self: *Assembler, dst: Xmm, src: Reg) EmitError!void {
        try self.emit8(0xf2);
        try self.emitRex(false, dst.isHigh(), false, src.isHigh());
        try self.emitBytes(&.{ 0x0f, 0x2a });
        try self.emitModRmReg(dst.low(), src.low());
    }

    pub fn cvtsi2sd64(self: *Assembler, dst: Xmm, src: Reg) EmitError!void {
        try self.emit8(0xf2);
        try self.emitRex(true, dst.isHigh(), false, src.isHigh());
        try self.emitBytes(&.{ 0x0f, 0x2a });
        try self.emitModRmReg(dst.low(), src.low());
    }

    pub fn cvtsi2ss32(self: *Assembler, dst: Xmm, src: Reg) EmitError!void {
        try self.emit8(0xf3);
        try self.emitRex(false, dst.isHigh(), false, src.isHigh());
        try self.emitBytes(&.{ 0x0f, 0x2a });
        try self.emitModRmReg(dst.low(), src.low());
    }

    pub fn cvtsi2ss64(self: *Assembler, dst: Xmm, src: Reg) EmitError!void {
        try self.emit8(0xf3);
        try self.emitRex(true, dst.isHigh(), false, src.isHigh());
        try self.emitBytes(&.{ 0x0f, 0x2a });
        try self.emitModRmReg(dst.low(), src.low());
    }

    pub fn cvttsd2si32(self: *Assembler, dst: Reg, src: Xmm) EmitError!void {
        try self.emit8(0xf2);
        try self.emitRex(false, dst.isHigh(), false, src.isHigh());
        try self.emitBytes(&.{ 0x0f, 0x2c });
        try self.emitModRmReg(dst.low(), src.low());
    }

    pub fn cvttsd2si64(self: *Assembler, dst: Reg, src: Xmm) EmitError!void {
        try self.emit8(0xf2);
        try self.emitRex(true, dst.isHigh(), false, src.isHigh());
        try self.emitBytes(&.{ 0x0f, 0x2c });
        try self.emitModRmReg(dst.low(), src.low());
    }

    pub fn cvttss2si32(self: *Assembler, dst: Reg, src: Xmm) EmitError!void {
        try self.emit8(0xf3);
        try self.emitRex(false, dst.isHigh(), false, src.isHigh());
        try self.emitBytes(&.{ 0x0f, 0x2c });
        try self.emitModRmReg(dst.low(), src.low());
    }

    pub fn cvttss2si64(self: *Assembler, dst: Reg, src: Xmm) EmitError!void {
        try self.emit8(0xf3);
        try self.emitRex(true, dst.isHigh(), false, src.isHigh());
        try self.emitBytes(&.{ 0x0f, 0x2c });
        try self.emitModRmReg(dst.low(), src.low());
    }

    pub fn cvtsd2ss(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void {
        try self.emitSseRegReg(0xf2, 0x5a, dst, src);
    }

    pub fn cvtss2sd(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void {
        try self.emitSseRegReg(0xf3, 0x5a, dst, src);
    }

    /// SSE4.1 `ROUNDSS dst, src, mode`.
    pub fn roundss(self: *Assembler, dst: Xmm, src: Xmm, mode: RoundMode) EmitError!void {
        try self.emit8(0x66);
        try self.emitRex(false, dst.isHigh(), false, src.isHigh());
        try self.emitBytes(&.{ 0x0f, 0x3a, 0x0a });
        try self.emitModRmReg(dst.low(), src.low());
        try self.emit8(@intFromEnum(mode));
    }

    /// SSE4.1 `ROUNDSD dst, src, mode`.
    pub fn roundsd(self: *Assembler, dst: Xmm, src: Xmm, mode: RoundMode) EmitError!void {
        try self.emit8(0x66);
        try self.emitRex(false, dst.isHigh(), false, src.isHigh());
        try self.emitBytes(&.{ 0x0f, 0x3a, 0x0b });
        try self.emitModRmReg(dst.low(), src.low());
        try self.emit8(@intFromEnum(mode));
    }

    pub fn loadDqu(self: *Assembler, dst: Xmm, mem: Mem) EmitError!void {
        try self.emit8(0xf3);
        try self.emitRexForMem(false, dst.isHigh(), mem);
        try self.emitBytes(&.{ 0x0f, 0x6f });
        try self.emitModRmMem(dst.low(), mem);
    }

    pub fn storeDqu(self: *Assembler, mem: Mem, src: Xmm) EmitError!void {
        try self.emit8(0xf3);
        try self.emitRexForMem(false, src.isHigh(), mem);
        try self.emitBytes(&.{ 0x0f, 0x7f });
        try self.emitModRmMem(src.low(), mem);
    }

    pub fn paddd(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void {
        try self.emitSseRegReg(0x66, 0xfe, dst, src);
    }
    pub fn psubd(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void {
        try self.emitSseRegReg(0x66, 0xfa, dst, src);
    }
    pub fn pand(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void {
        try self.emitSseRegReg(0x66, 0xdb, dst, src);
    }
    pub fn pandn(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void {
        try self.emitSseRegReg(0x66, 0xdf, dst, src);
    }
    pub fn por(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void {
        try self.emitSseRegReg(0x66, 0xeb, dst, src);
    }
    pub fn pxor(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void {
        try self.emitSseRegReg(0x66, 0xef, dst, src);
    }
    pub fn movdqa(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void {
        if (dst == src) return;
        try self.emitSseRegReg(0x66, 0x6f, dst, src);
    }

    fn emitSse38RegReg(self: *Assembler, opcode: u8, dst: Xmm, src: Xmm) EmitError!void {
        try self.emit8(0x66);
        try self.emitRex(false, dst.isHigh(), false, src.isHigh());
        try self.emitBytes(&.{ 0x0f, 0x38, opcode });
        try self.emitModRmReg(dst.low(), src.low());
    }

    fn emitSseImm8(self: *Assembler, prefix: ?u8, opcode: u8, dst: Xmm, src: Xmm, imm: u8) EmitError!void {
        try self.emitSseRegReg(prefix, opcode, dst, src);
        try self.emit8(imm);
    }

    fn emitSseShiftImm(self: *Assembler, opcode: u8, ext: u3, dst: Xmm, imm: u8) EmitError!void {
        try self.emit8(0x66);
        try self.emitRex(false, false, false, dst.isHigh());
        try self.emitBytes(&.{ 0x0f, opcode });
        try self.emitModRmReg(ext, dst.low());
        try self.emit8(imm);
    }

    // Packed integer arithmetic, saturation, min/max, avg, abs, compare
    pub fn paddb(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSseRegReg(0x66, 0xfc, dst, src); }
    pub fn paddw(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSseRegReg(0x66, 0xfd, dst, src); }
    pub fn paddq(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSseRegReg(0x66, 0xd4, dst, src); }
    pub fn psubb(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSseRegReg(0x66, 0xf8, dst, src); }
    pub fn psubw(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSseRegReg(0x66, 0xf9, dst, src); }
    pub fn psubq(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSseRegReg(0x66, 0xfb, dst, src); }
    pub fn paddsb(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSseRegReg(0x66, 0xec, dst, src); }
    pub fn paddsw(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSseRegReg(0x66, 0xed, dst, src); }
    pub fn paddusb(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSseRegReg(0x66, 0xdc, dst, src); }
    pub fn paddusw(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSseRegReg(0x66, 0xdd, dst, src); }
    pub fn psubsb(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSseRegReg(0x66, 0xe8, dst, src); }
    pub fn psubsw(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSseRegReg(0x66, 0xe9, dst, src); }
    pub fn psubusb(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSseRegReg(0x66, 0xd8, dst, src); }
    pub fn psubusw(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSseRegReg(0x66, 0xd9, dst, src); }
    pub fn pmullw(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSseRegReg(0x66, 0xd5, dst, src); }
    pub fn pmulld(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSse38RegReg(0x40, dst, src); }
    pub fn pmuludq(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSseRegReg(0x66, 0xf4, dst, src); }
    pub fn pmuldq(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSse38RegReg(0x28, dst, src); }
    pub fn pmulhrsw(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSse38RegReg(0x0b, dst, src); }
    pub fn pmaddwd(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSseRegReg(0x66, 0xf5, dst, src); }
    pub fn pmaddubsw(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSse38RegReg(0x04, dst, src); }
    pub fn pminsb(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSse38RegReg(0x38, dst, src); }
    pub fn pminub(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSseRegReg(0x66, 0xda, dst, src); }
    pub fn pminsw(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSseRegReg(0x66, 0xea, dst, src); }
    pub fn pminuw(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSse38RegReg(0x3a, dst, src); }
    pub fn pminsd(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSse38RegReg(0x39, dst, src); }
    pub fn pminud(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSse38RegReg(0x3b, dst, src); }
    pub fn pmaxsb(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSse38RegReg(0x3c, dst, src); }
    pub fn pmaxub(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSseRegReg(0x66, 0xde, dst, src); }
    pub fn pmaxsw(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSseRegReg(0x66, 0xee, dst, src); }
    pub fn pmaxuw(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSse38RegReg(0x3e, dst, src); }
    pub fn pmaxsd(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSse38RegReg(0x3d, dst, src); }
    pub fn pmaxud(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSse38RegReg(0x3f, dst, src); }
    pub fn pavgb(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSseRegReg(0x66, 0xe0, dst, src); }
    pub fn pavgw(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSseRegReg(0x66, 0xe3, dst, src); }
    pub fn pabsb(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSse38RegReg(0x1c, dst, src); }
    pub fn pabsw(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSse38RegReg(0x1d, dst, src); }
    pub fn pabsd(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSse38RegReg(0x1e, dst, src); }
    pub fn pcmpeqb(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSseRegReg(0x66, 0x74, dst, src); }
    pub fn pcmpeqw(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSseRegReg(0x66, 0x75, dst, src); }
    pub fn pcmpeqd(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSseRegReg(0x66, 0x76, dst, src); }
    pub fn pcmpeqq(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSse38RegReg(0x29, dst, src); }
    pub fn pcmpgtb(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSseRegReg(0x66, 0x64, dst, src); }
    pub fn pcmpgtw(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSseRegReg(0x66, 0x65, dst, src); }
    pub fn pcmpgtd(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSseRegReg(0x66, 0x66, dst, src); }
    pub fn pcmpgtq(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSse38RegReg(0x37, dst, src); }

    // Packed shifts (reg count in xmm and immediate count)
    pub fn psllwReg(self: *Assembler, dst: Xmm, cnt: Xmm) EmitError!void { try self.emitSseRegReg(0x66, 0xf1, dst, cnt); }
    pub fn pslldReg(self: *Assembler, dst: Xmm, cnt: Xmm) EmitError!void { try self.emitSseRegReg(0x66, 0xf2, dst, cnt); }
    pub fn psllqReg(self: *Assembler, dst: Xmm, cnt: Xmm) EmitError!void { try self.emitSseRegReg(0x66, 0xf3, dst, cnt); }
    pub fn psrlwReg(self: *Assembler, dst: Xmm, cnt: Xmm) EmitError!void { try self.emitSseRegReg(0x66, 0xd1, dst, cnt); }
    pub fn psrldReg(self: *Assembler, dst: Xmm, cnt: Xmm) EmitError!void { try self.emitSseRegReg(0x66, 0xd2, dst, cnt); }
    pub fn psrlqReg(self: *Assembler, dst: Xmm, cnt: Xmm) EmitError!void { try self.emitSseRegReg(0x66, 0xd3, dst, cnt); }
    pub fn psrawReg(self: *Assembler, dst: Xmm, cnt: Xmm) EmitError!void { try self.emitSseRegReg(0x66, 0xe1, dst, cnt); }
    pub fn psradReg(self: *Assembler, dst: Xmm, cnt: Xmm) EmitError!void { try self.emitSseRegReg(0x66, 0xe2, dst, cnt); }
    pub fn psllwImm(self: *Assembler, dst: Xmm, imm: u8) EmitError!void { try self.emitSseShiftImm(0x71, 6, dst, imm); }
    pub fn psrlwImm(self: *Assembler, dst: Xmm, imm: u8) EmitError!void { try self.emitSseShiftImm(0x71, 2, dst, imm); }
    pub fn psrawImm(self: *Assembler, dst: Xmm, imm: u8) EmitError!void { try self.emitSseShiftImm(0x71, 4, dst, imm); }
    pub fn pslldImm(self: *Assembler, dst: Xmm, imm: u8) EmitError!void { try self.emitSseShiftImm(0x72, 6, dst, imm); }
    pub fn psrldImm(self: *Assembler, dst: Xmm, imm: u8) EmitError!void { try self.emitSseShiftImm(0x72, 2, dst, imm); }
    pub fn psradImm(self: *Assembler, dst: Xmm, imm: u8) EmitError!void { try self.emitSseShiftImm(0x72, 4, dst, imm); }
    pub fn psllqImm(self: *Assembler, dst: Xmm, imm: u8) EmitError!void { try self.emitSseShiftImm(0x73, 6, dst, imm); }
    pub fn psrlqImm(self: *Assembler, dst: Xmm, imm: u8) EmitError!void { try self.emitSseShiftImm(0x73, 2, dst, imm); }
    pub fn pslldqImm(self: *Assembler, dst: Xmm, imm: u8) EmitError!void { try self.emitSseShiftImm(0x73, 7, dst, imm); }
    pub fn psrldqImm(self: *Assembler, dst: Xmm, imm: u8) EmitError!void { try self.emitSseShiftImm(0x73, 3, dst, imm); }

    // Pack, unpack, extend, shuffle, blend, test, masks, insert/extract
    pub fn packsswb(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSseRegReg(0x66, 0x63, dst, src); }
    pub fn packuswb(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSseRegReg(0x66, 0x67, dst, src); }
    pub fn packssdw(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSseRegReg(0x66, 0x6b, dst, src); }
    pub fn packusdw(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSse38RegReg(0x2b, dst, src); }
    pub fn punpcklbw(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSseRegReg(0x66, 0x60, dst, src); }
    pub fn punpcklwd(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSseRegReg(0x66, 0x61, dst, src); }
    pub fn punpckldq(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSseRegReg(0x66, 0x62, dst, src); }
    pub fn punpcklqdq(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSseRegReg(0x66, 0x6c, dst, src); }
    pub fn punpckhbw(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSseRegReg(0x66, 0x68, dst, src); }
    pub fn punpckhwd(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSseRegReg(0x66, 0x69, dst, src); }
    pub fn punpckhdq(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSseRegReg(0x66, 0x6a, dst, src); }
    pub fn punpckhqdq(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSseRegReg(0x66, 0x6d, dst, src); }
    pub fn pmovsxbw(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSse38RegReg(0x20, dst, src); }
    pub fn pmovsxwd(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSse38RegReg(0x23, dst, src); }
    pub fn pmovsxdq(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSse38RegReg(0x25, dst, src); }
    pub fn pmovzxbw(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSse38RegReg(0x30, dst, src); }
    pub fn pmovzxwd(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSse38RegReg(0x33, dst, src); }
    pub fn pmovzxdq(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSse38RegReg(0x35, dst, src); }
    pub fn pshufb(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSse38RegReg(0x00, dst, src); }
    pub fn pblendvb(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSse38RegReg(0x10, dst, src); }
    pub fn ptest(self: *Assembler, a: Xmm, b: Xmm) EmitError!void { try self.emitSse38RegReg(0x17, a, b); }
    pub fn pshufd(self: *Assembler, dst: Xmm, src: Xmm, imm: u8) EmitError!void { try self.emitSseImm8(0x66, 0x70, dst, src, imm); }
    pub fn pshuflw(self: *Assembler, dst: Xmm, src: Xmm, imm: u8) EmitError!void { try self.emitSseImm8(0xf2, 0x70, dst, src, imm); }
    pub fn pshufhw(self: *Assembler, dst: Xmm, src: Xmm, imm: u8) EmitError!void { try self.emitSseImm8(0xf3, 0x70, dst, src, imm); }

    pub fn pmovmskb(self: *Assembler, dst: Reg, src: Xmm) EmitError!void {
        try self.emit8(0x66);
        try self.emitRex(false, dst.isHigh(), false, src.isHigh());
        try self.emitBytes(&.{ 0x0f, 0xd7 });
        try self.emitModRmReg(dst.low(), src.low());
    }

    pub fn movmskps(self: *Assembler, dst: Reg, src: Xmm) EmitError!void {
        try self.emitRex(false, dst.isHigh(), false, src.isHigh());
        try self.emitBytes(&.{ 0x0f, 0x50 });
        try self.emitModRmReg(dst.low(), src.low());
    }

    pub fn movmskpd(self: *Assembler, dst: Reg, src: Xmm) EmitError!void {
        try self.emit8(0x66);
        try self.emitRex(false, dst.isHigh(), false, src.isHigh());
        try self.emitBytes(&.{ 0x0f, 0x50 });
        try self.emitModRmReg(dst.low(), src.low());
    }

    pub fn pinsrb(self: *Assembler, dst: Xmm, src: Reg, lane: u8) EmitError!void {
        try self.emit8(0x66);
        try self.emitRex(false, dst.isHigh(), false, src.isHigh());
        try self.emitBytes(&.{ 0x0f, 0x3a, 0x20 });
        try self.emitModRmReg(dst.low(), src.low());
        try self.emit8(lane);
    }

    pub fn pinsrw(self: *Assembler, dst: Xmm, src: Reg, lane: u8) EmitError!void {
        try self.emit8(0x66);
        try self.emitRex(false, dst.isHigh(), false, src.isHigh());
        try self.emitBytes(&.{ 0x0f, 0xc4 });
        try self.emitModRmReg(dst.low(), src.low());
        try self.emit8(lane);
    }

    pub fn pinsrd(self: *Assembler, dst: Xmm, src: Reg, lane: u8) EmitError!void {
        try self.emit8(0x66);
        try self.emitRex(false, dst.isHigh(), false, src.isHigh());
        try self.emitBytes(&.{ 0x0f, 0x3a, 0x22 });
        try self.emitModRmReg(dst.low(), src.low());
        try self.emit8(lane);
    }

    pub fn pinsrq(self: *Assembler, dst: Xmm, src: Reg, lane: u8) EmitError!void {
        try self.emit8(0x66);
        try self.emitRex(true, dst.isHigh(), false, src.isHigh());
        try self.emitBytes(&.{ 0x0f, 0x3a, 0x22 });
        try self.emitModRmReg(dst.low(), src.low());
        try self.emit8(lane);
    }

    pub fn pextrb(self: *Assembler, dst: Reg, src: Xmm, lane: u8) EmitError!void {
        try self.emit8(0x66);
        try self.emitRex(false, src.isHigh(), false, dst.isHigh());
        try self.emitBytes(&.{ 0x0f, 0x3a, 0x14 });
        try self.emitModRmReg(src.low(), dst.low());
        try self.emit8(lane);
    }

    pub fn pextrw(self: *Assembler, dst: Reg, src: Xmm, lane: u8) EmitError!void {
        try self.emit8(0x66);
        try self.emitRex(false, dst.isHigh(), false, src.isHigh());
        try self.emitBytes(&.{ 0x0f, 0xc5 });
        try self.emitModRmReg(dst.low(), src.low());
        try self.emit8(lane);
    }

    pub fn pextrd(self: *Assembler, dst: Reg, src: Xmm, lane: u8) EmitError!void {
        try self.emit8(0x66);
        try self.emitRex(false, src.isHigh(), false, dst.isHigh());
        try self.emitBytes(&.{ 0x0f, 0x3a, 0x16 });
        try self.emitModRmReg(src.low(), dst.low());
        try self.emit8(lane);
    }

    pub fn pextrq(self: *Assembler, dst: Reg, src: Xmm, lane: u8) EmitError!void {
        try self.emit8(0x66);
        try self.emitRex(true, src.isHigh(), false, dst.isHigh());
        try self.emitBytes(&.{ 0x0f, 0x3a, 0x16 });
        try self.emitModRmReg(src.low(), dst.low());
        try self.emit8(lane);
    }

    // Packed floating-point arithmetic, comparisons, rounding, conversions
    pub fn addps(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSseRegReg(null, 0x58, dst, src); }
    pub fn subps(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSseRegReg(null, 0x5c, dst, src); }
    pub fn mulps(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSseRegReg(null, 0x59, dst, src); }
    pub fn divps(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSseRegReg(null, 0x5e, dst, src); }
    pub fn sqrtps(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSseRegReg(null, 0x51, dst, src); }
    pub fn minps(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSseRegReg(null, 0x5d, dst, src); }
    pub fn maxps(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSseRegReg(null, 0x5f, dst, src); }
    pub fn addpd(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSseRegReg(0x66, 0x58, dst, src); }
    pub fn subpd(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSseRegReg(0x66, 0x5c, dst, src); }
    pub fn mulpd(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSseRegReg(0x66, 0x59, dst, src); }
    pub fn divpd(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSseRegReg(0x66, 0x5e, dst, src); }
    pub fn sqrtpd(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSseRegReg(0x66, 0x51, dst, src); }
    pub fn minpd(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSseRegReg(0x66, 0x5d, dst, src); }
    pub fn maxpd(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSseRegReg(0x66, 0x5f, dst, src); }
    pub fn cmpps(self: *Assembler, dst: Xmm, src: Xmm, pred: u8) EmitError!void { try self.emitSseImm8(null, 0xc2, dst, src, pred); }
    pub fn cmppd(self: *Assembler, dst: Xmm, src: Xmm, pred: u8) EmitError!void { try self.emitSseImm8(0x66, 0xc2, dst, src, pred); }
    pub fn cvtdq2ps(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSseRegReg(null, 0x5b, dst, src); }
    pub fn cvttps2dq(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSseRegReg(0xf3, 0x5b, dst, src); }
    pub fn cvtdq2pd(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSseRegReg(0xf3, 0xe6, dst, src); }
    pub fn cvttpd2dq(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSseRegReg(0x66, 0xe6, dst, src); }
    pub fn cvtps2pd(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSseRegReg(null, 0x5a, dst, src); }
    pub fn cvtpd2ps(self: *Assembler, dst: Xmm, src: Xmm) EmitError!void { try self.emitSseRegReg(0x66, 0x5a, dst, src); }

    pub fn roundps(self: *Assembler, dst: Xmm, src: Xmm, mode: RoundMode) EmitError!void {
        try self.emit8(0x66);
        try self.emitRex(false, dst.isHigh(), false, src.isHigh());
        try self.emitBytes(&.{ 0x0f, 0x3a, 0x08 });
        try self.emitModRmReg(dst.low(), src.low());
        try self.emit8(@intFromEnum(mode));
    }

    pub fn roundpd(self: *Assembler, dst: Xmm, src: Xmm, mode: RoundMode) EmitError!void {
        try self.emit8(0x66);
        try self.emitRex(false, dst.isHigh(), false, src.isHigh());
        try self.emitBytes(&.{ 0x0f, 0x3a, 0x09 });
        try self.emitModRmReg(dst.low(), src.low());
        try self.emit8(@intFromEnum(mode));
    }
};

// ===========================================================================
// Intel SDM Vol. 2 byte-exact encoding & backpatching unit fixtures (#1159)
// ===========================================================================

test "x86-64: prologue/epilogue, GPR moves, immediates, and REX high regs" {
    var buf: [128]u8 = undefined;
    var a = Assembler.init(&buf);

    try a.endbr64(); // F3 0F 1E FA
    try a.pushReg(.rbp); // 55
    try a.movReg64(.rbp, .rsp); // 48 89 E5
    try a.pushReg(.r12); // 41 54
    try a.movImm64(.rax, 0); // 31 C0 (xor eax, eax)
    try a.movImm64(.r8, 0x12345678); // 41 B8 78 56 34 12
    try a.movImm64(.r9, @bitCast(@as(i64, -1))); // 49 C7 C1 FF FF FF FF
    try a.movImm64(.rcx, 0x0123_4567_89ab_cdef); // 48 B9 EF CD AB 89 67 45 23 01
    try a.popReg(.r12); // 41 5C
    try a.popReg(.rbp); // 5D
    try a.ret(); // C3

    try std.testing.expectEqualSlices(u8, &.{
        0xf3, 0x0f, 0x1e, 0xfa,
        0x55,
        0x48, 0x89, 0xe5,
        0x41, 0x54,
        0x31, 0xc0,
        0x41, 0xb8, 0x78, 0x56, 0x34, 0x12,
        0x49, 0xc7, 0xc1, 0xff, 0xff, 0xff, 0xff,
        0x48, 0xb9, 0xef, 0xcd, 0xab, 0x89, 0x67, 0x45, 0x23, 0x01,
        0x41, 0x5c,
        0x5d,
        0xc3,
    }, a.bytes());
}

test "x86-64: ModRM/SIB addressing edge cases (rsp, r12, rbp, r13, indexed scales)" {
    var buf: [128]u8 = undefined;
    var a = Assembler.init(&buf);

    // [rsp] requires mandatory SIB byte 0x24: 48 8B 04 24
    try a.load64(.rax, Mem.baseDisp(.rsp, 0));
    // [r12] requires REX.B + SIB byte 0x24: 49 8B 04 24
    try a.load64(.rax, Mem.baseDisp(.r12, 0));
    // [rbp] disp=0 MUST encode as mod=01 disp8=0: 48 8B 45 00
    try a.load64(.rax, Mem.baseDisp(.rbp, 0));
    // [r13] disp=0 MUST encode as REX.B + mod=01 disp8=0: 49 8B 45 00
    try a.load64(.rax, Mem.baseDisp(.r13, 0));
    // [rdi + rsi*8 + 16] -> r10: 4C 8B 54 F7 10
    try a.load64(.r10, Mem.indexed(.rdi, .rsi, .x8, 16));
    // [r8 + r9*4 + 0x1000] <- r11: 4F 89 9C 88 00 10 00 00
    try a.store64(Mem.indexed(.r8, .r9, .x4, 0x1000), .r11);
    // store8 low byte of sil (requires forced REX 0x40!): 40 88 37
    try a.store8(Mem.baseDisp(.rdi, 0), .rsi);

    try std.testing.expectEqualSlices(u8, &.{
        0x48, 0x8b, 0x04, 0x24,
        0x49, 0x8b, 0x04, 0x24,
        0x48, 0x8b, 0x45, 0x00,
        0x49, 0x8b, 0x45, 0x00,
        0x4c, 0x8b, 0x54, 0xf7, 0x10,
        0x4f, 0x89, 0x9c, 0x88, 0x00, 0x10, 0x00, 0x00,
        0x40, 0x88, 0x37,
    }, a.bytes());
}

test "x86-64: ALU, shifts, branches, forward/backward rel32 backpatching, and atomics" {
    var a = try Assembler.initDynamic(std.testing.allocator, 16);
    defer a.deinit();

    const loop_head = a.position();
    try a.aluReg64(.add, .rax, .rcx); // 48 01 C8
    try a.aluImm64(.sub, .rcx, 1); // 48 83 E9 01
    try a.aluImm64(.cmp, .rcx, 0); // 48 83 F9 00
    const back_br = try a.jccPlaceholder(.ne); // 0F 85 <rel32>
    try a.patchRel32(back_br, loop_head);
    const fwd_jmp = try a.jmpPlaceholder(); // E9 <rel32>
    try a.lockXadd64(Mem.baseDisp(.rdi, 0), .rax); // F0 48 0F C1 07
    try a.lockCmpxchg32(Mem.baseDisp(.r8, 4), .r9); // F0 45 0F B1 48 04
    try a.mfence(); // 0F AE F0
    const exit_pos = a.position();
    try a.patchRel32(fwd_jmp, exit_pos);
    try a.ret(); // C3

    // Verify exact backward displacement (-17 = 0xFFFFFFEF) and forward displacement (+14 = 0x0E)
    try std.testing.expectEqualSlices(u8, &.{
        0x48, 0x01, 0xc8,
        0x48, 0x83, 0xe9, 0x01,
        0x48, 0x83, 0xf9, 0x00,
        0x0f, 0x85, 0xef, 0xff, 0xff, 0xff,
        0xe9, 0x0e, 0x00, 0x00, 0x00,
        0xf0, 0x48, 0x0f, 0xc1, 0x07,
        0xf0, 0x45, 0x0f, 0xb1, 0x48, 0x04,
        0x0f, 0xae, 0xf0,
        0xc3,
    }, a.bytes());
}

test "x86-64: SSE2/SSE4.1 scalar FP and 128-bit SIMD encodings (including xmm8..xmm15)" {
    var buf: [128]u8 = undefined;
    var a = Assembler.init(&buf);

    try a.addsd(.xmm0, .xmm1); // F2 0F 58 C1
    try a.mulsd(.xmm8, .xmm15); // F2 45 0F 59 C7
    try a.ucomisd(.xmm2, .xmm9); // 66 41 0F 2E D1
    try a.cvtsi2sd64(.xmm3, .r10); // F2 49 0F 2A DA
    try a.cvttsd2si64(.r11, .xmm12); // F2 4D 0F 2C DC
    try a.roundsd(.xmm0, .xmm1, .floor); // 66 0F 3A 0B C1 09
    try a.loadDqu(.xmm8, Mem.baseDisp(.rdi, 16)); // F3 44 0F 6F 47 10
    try a.paddd(.xmm8, .xmm9); // 66 45 0F FE C1
    try a.storeDqu(Mem.baseDisp(.rsi, 0), .xmm8); // F3 44 0F 7F 06

    try std.testing.expectEqualSlices(u8, &.{
        0xf2, 0x0f, 0x58, 0xc1,
        0xf2, 0x45, 0x0f, 0x59, 0xc7,
        0x66, 0x41, 0x0f, 0x2e, 0xd1,
        0xf2, 0x49, 0x0f, 0x2a, 0xda,
        0xf2, 0x4d, 0x0f, 0x2c, 0xdc,
        0x66, 0x0f, 0x3a, 0x0b, 0xc1, 0x09,
        0xf3, 0x44, 0x0f, 0x6f, 0x47, 0x10,
        0x66, 0x45, 0x0f, 0xfe, 0xc1,
        0xf3, 0x44, 0x0f, 0x7f, 0x06,
    }, a.bytes());
}

test "x86-64: ReturnBranches and OOM/NoSpace fail-closed behavior" {
    var tiny: [3]u8 = undefined;
    var fixed = Assembler.init(&tiny);
    try std.testing.expectError(error.NoSpace, fixed.endbr64());

    var a = try Assembler.initDynamic(std.testing.allocator, 32);
    defer a.deinit();
    var rb = ReturnBranches.init(std.testing.allocator);
    defer rb.deinit();

    try rb.emit(&a);
    try a.nop();
    try rb.emit(&a);
    const ep = a.position();
    try a.ret();
    try rb.patchAll(&a, ep);

    try std.testing.expectEqualSlices(u8, &.{
        0xe9, 0x06, 0x00, 0x00, 0x00,
        0x90,
        0xe9, 0x00, 0x00, 0x00, 0x00,
        0xc3,
    }, a.bytes());
}

test "x86-64: Intel SDM Vol. 2 byte-exact SSSE3/SSE4.1/SSE4.2 SIMD128 encodings (#1185)" {
    var buf: [256]u8 = undefined;
    var a = Assembler.init(&buf);

    try a.pshufb(.xmm0, .xmm1); // 66 0F 38 00 C1
    try a.pblendvb(.xmm1, .xmm2); // 66 0F 38 10 CA
    try a.ptest(.xmm0, .xmm0); // 66 0F 38 17 C0
    try a.pmulld(.xmm2, .xmm3); // 66 0F 38 40 D3
    try a.pcmpeqq(.xmm0, .xmm1); // 66 0F 38 29 C1
    try a.pcmpgtq(.xmm0, .xmm1); // 66 0F 38 37 C1
    try a.pshufd(.xmm0, .xmm1, 0xe4); // 66 0F 70 C1 E4
    try a.pslldImm(.xmm0, 4); // 66 0F 72 F0 04
    try a.psrldqImm(.xmm1, 8); // 66 0F 73 D9 08
    try a.pmovmskb(.rax, .xmm1); // 66 0F D7 C1
    try a.pinsrb(.xmm0, .rax, 3); // 66 0F 3A 20 C0 03
    try a.pinsrq(.xmm1, .r9, 1); // 66 49 0F 3A 22 C9 01
    try a.pextrb(.rax, .xmm2, 5); // 66 0F 3A 14 D0 05
    try a.pextrq(.r8, .xmm1, 1); // 66 49 0F 3A 16 C8 01
    try a.cmpps(.xmm0, .xmm1, 1); // 0F C2 C1 01
    try a.roundps(.xmm0, .xmm1, .ceil); // 66 0F 3A 08 C1 0A
    try a.roundpd(.xmm2, .xmm3, .trunc); // 66 0F 3A 09 D3 0B
    try a.pmaddubsw(.xmm0, .xmm1); // 66 0F 38 04 C1
    try a.pmulhrsw(.xmm1, .xmm2); // 66 0F 38 0B CA
    try a.pmuldq(.xmm2, .xmm3); // 66 0F 38 28 D3
    const rip_site = try a.leaRipRelPlaceholder(.r11); // 4C 8D 1D 00 00 00 00
    try a.patchRel32(rip_site, a.position()); // disp32 = 0
    try a.mul64(.r11); // 49 F7 E3
    try a.imulWide64(.r11); // 49 F7 EB

    try std.testing.expectEqualSlices(u8, &.{
        0x66, 0x0f, 0x38, 0x00, 0xc1,
        0x66, 0x0f, 0x38, 0x10, 0xca,
        0x66, 0x0f, 0x38, 0x17, 0xc0,
        0x66, 0x0f, 0x38, 0x40, 0xd3,
        0x66, 0x0f, 0x38, 0x29, 0xc1,
        0x66, 0x0f, 0x38, 0x37, 0xc1,
        0x66, 0x0f, 0x70, 0xc1, 0xe4,
        0x66, 0x0f, 0x72, 0xf0, 0x04,
        0x66, 0x0f, 0x73, 0xd9, 0x08,
        0x66, 0x0f, 0xd7, 0xc1,
        0x66, 0x0f, 0x3a, 0x20, 0xc0, 0x03,
        0x66, 0x49, 0x0f, 0x3a, 0x22, 0xc9, 0x01,
        0x66, 0x0f, 0x3a, 0x14, 0xd0, 0x05,
        0x66, 0x49, 0x0f, 0x3a, 0x16, 0xc8, 0x01,
        0x0f, 0xc2, 0xc1, 0x01,
        0x66, 0x0f, 0x3a, 0x08, 0xc1, 0x0a,
        0x66, 0x0f, 0x3a, 0x09, 0xd3, 0x0b,
        0x66, 0x0f, 0x38, 0x04, 0xc1,
        0x66, 0x0f, 0x38, 0x0b, 0xca,
        0x66, 0x0f, 0x38, 0x28, 0xd3,
        0x4c, 0x8d, 0x1d, 0x00, 0x00, 0x00, 0x00,
        0x49, 0xf7, 0xe3,
        0x49, 0xf7, 0xeb,
    }, a.bytes());
}

test "x86-64 lea32 and 3-operand imulImm32/imulImm64 exact encodings (#1220)" {
    var buf: [64]u8 = undefined;
    var a = Assembler.init(&buf);
    try a.lea32(.rax, Mem.baseDisp(.rbx, 7)); // 8D 43 07
    try a.lea32(.r8, Mem.indexed(.rbx, .rbx, .x4, 0)); // 44 8D 04 9B
    try a.imulImm32(.rax, .rbx, 11); // 6B C3 0B
    try a.imulImm32(.r9, .r10, 1000); // 45 69 CA E8 03 00 00
    try a.imulImm64(.rcx, .rdx, -5); // 48 6B CA FB
    try a.imulImm64(.r8, .rbx, 0x123456); // 4C 69 C3 56 34 12 00

    try std.testing.expectEqualSlices(u8, &.{
        0x8d, 0x43, 0x07,
        0x44, 0x8d, 0x04, 0x9b,
        0x6b, 0xc3, 0x0b,
        0x45, 0x69, 0xca, 0xe8, 0x03, 0x00, 0x00,
        0x48, 0x6b, 0xca, 0xfb,
        0x4c, 0x69, 0xc3, 0x56, 0x34, 0x12, 0x00,
    }, a.bytes());
}
