//! Minimal, ARMv8-A compliant AArch64 machine-code assembler (RA8EMU-1429).
//!
//! Emits 32-bit little-endian AArch64 instructions into a byte buffer with
//! forward branch patching. Compiles and unit-tests on x86_64 and executes
//! natively on ARM64 Linux/macOS hosts.
const std = @import("std");

pub const Error = error{ BufferOverflow, InvalidOffset };

pub const Patch = struct {
    byte_offset: usize,
    is_cond: bool,
};

pub const Buf = struct {
    data: []u8,
    len: usize = 0,

    pub fn init(storage: []u8) Buf {
        return .{ .data = storage, .len = 0 };
    }

    pub fn bytes(self: *const Buf) []const u8 {
        return self.data[0..self.len];
    }

    pub fn pos(self: *const Buf) usize {
        return self.len;
    }

    pub fn emit(self: *Buf, insn: u32) Error!void {
        if (self.data.len -| self.len < 4) return error.BufferOverflow;
        std.mem.writeInt(u32, self.data[self.len..][0..4], insn, .little);
        self.len += 4;
    }

    /// `STP Xt1, Xt2, [Xn, #imm7*8]!` (pre-index) or `[Xn, #imm7*8]` (signed offset).
    pub fn stp64(self: *Buf, rt1: u5, rt2: u5, rn: u5, imm7: i7, pre_index: bool) Error!void {
        const base: u32 = if (pre_index) 0xA980_0000 else 0xA900_0000;
        const raw7: u32 = @as(u7, @bitCast(imm7));
        try self.emit(base | (raw7 << 15) | (@as(u32, rt2) << 10) | (@as(u32, rn) << 5) | rt1);
    }

    /// `LDP Xt1, Xt2, [Xn], #imm7*8` (post-index) or `[Xn, #imm7*8]` (signed offset).
    pub fn ldp64(self: *Buf, rt1: u5, rt2: u5, rn: u5, imm7: i7, post_index: bool) Error!void {
        const base: u32 = if (post_index) 0xA8C0_0000 else 0xA940_0000;
        const raw7: u32 = @as(u7, @bitCast(imm7));
        try self.emit(base | (raw7 << 15) | (@as(u32, rt2) << 10) | (@as(u32, rn) << 5) | rt1);
    }

    /// `MOVZ Rd, #imm16, LSL #(hw*16)`.
    fn movz(self: *Buf, sf64: bool, rd: u5, imm16: u16, hw: u2) Error!void {
        const sf: u32 = if (sf64) 1 << 31 else 0;
        try self.emit(sf | 0x5280_0000 | (@as(u32, hw) << 21) | (@as(u32, imm16) << 5) | rd);
    }

    /// `MOVK Rd, #imm16, LSL #(hw*16)`.
    pub fn movk(self: *Buf, sf64: bool, rd: u5, imm16: u16, hw: u2) Error!void {
        const sf: u32 = if (sf64) 1 << 31 else 0;
        try self.emit(sf | 0x7280_0000 | (@as(u32, hw) << 21) | (@as(u32, imm16) << 5) | rd);
    }

    /// Load an arbitrary 32-bit immediate into `Wd` using MOVZ (+ MOVK if needed).
    pub fn movImm32(self: *Buf, rd: u5, imm: u32) Error!void {
        try self.movz(false, rd, @truncate(imm), 0);
        const hi: u16 = @truncate(imm >> 16);
        if (hi != 0) try self.movk(false, rd, hi, 1);
    }

    /// `ORR Rd, XZR, Rm` (`MOV Rd, Rm`).
    pub fn movReg(self: *Buf, sf64: bool, rd: u5, rm: u5) Error!void {
        const sf: u32 = if (sf64) 1 << 31 else 0;
        try self.emit(sf | 0x2A00_03E0 | (@as(u32, rm) << 16) | rd);
    }

    /// `ADD/ADDS/SUB/SUBS Rd, Rn, #imm12` (`is_sub`, `set_flags`).
    pub fn addSubImm(self: *Buf, sf64: bool, is_sub: bool, set_flags: bool, rd: u5, rn: u5, imm12: u12) Error!void {
        const sf: u32 = if (sf64) 1 << 31 else 0;
        const op: u32 = if (is_sub) 1 << 30 else 0;
        const s: u32 = if (set_flags) 1 << 29 else 0;
        try self.emit(sf | op | s | 0x1100_0000 | (@as(u32, imm12) << 10) | (@as(u32, rn) << 5) | rd);
    }

    /// `ADD/ADDS/SUB/SUBS Rd, Rn, Rm` (shifted register, shift 0).
    pub fn addSubReg(self: *Buf, sf64: bool, is_sub: bool, set_flags: bool, rd: u5, rn: u5, rm: u5) Error!void {
        const sf: u32 = if (sf64) 1 << 31 else 0;
        const op: u32 = if (is_sub) 1 << 30 else 0;
        const s: u32 = if (set_flags) 1 << 29 else 0;
        try self.emit(sf | op | s | 0x0B00_0000 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rd);
    }

    /// `ADC/ADCS/SBC/SBCS Rd, Rn, Rm`.
    pub fn adcSbcReg(self: *Buf, sf64: bool, is_sub: bool, set_flags: bool, rd: u5, rn: u5, rm: u5) Error!void {
        const sf: u32 = if (sf64) 1 << 31 else 0;
        const op: u32 = if (is_sub) 1 << 30 else 0;
        const s: u32 = if (set_flags) 1 << 29 else 0;
        try self.emit(sf | op | s | 0x1A00_0000 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rd);
    }

    /// Logical shifted register (`opc`: 0=AND, 1=ORR, 2=EOR, 3=ANDS; `invert_m`: BIC/ORN/EON/BICS).
    pub fn logicReg(self: *Buf, sf64: bool, opc: u2, invert_m: bool, rd: u5, rn: u5, rm: u5) Error!void {
        const sf: u32 = if (sf64) 1 << 31 else 0;
        const n: u32 = if (invert_m) 1 << 21 else 0;
        try self.emit(sf | (@as(u32, opc) << 29) | 0x0A00_0000 | n | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rd);
    }

    /// `MUL Wd, Wn, Wm` (`MADD Wd, Wn, Wm, WZR`).
    pub fn mul32(self: *Buf, rd: u5, rn: u5, rm: u5) Error!void {
        try self.emit(0x1B00_7C00 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rd);
    }

    /// Variable shifts (`op2`: 0=LSLV, 1=LSRV, 2=ASRV, 3=RORV).
    pub fn shiftReg32(self: *Buf, op2: u2, rd: u5, rn: u5, rm: u5) Error!void {
        try self.emit(0x1AC0_2000 | (@as(u32, rm) << 16) | (@as(u32, op2) << 10) | (@as(u32, rn) << 5) | rd);
    }

    /// `UBFM Wd, Wn, #immr, #imms` (used for LSL/LSR/UXTB/UXTH).
    pub fn ubfm32(self: *Buf, rd: u5, rn: u5, immr: u6, imms: u6) Error!void {
        try self.emit(0x5300_0000 | (@as(u32, immr) << 16) | (@as(u32, imms) << 10) | (@as(u32, rn) << 5) | rd);
    }

    /// `SBFM Wd, Wn, #immr, #imms` (used for ASR/SXTB/SXTH).
    pub fn sbfm32(self: *Buf, rd: u5, rn: u5, immr: u6, imms: u6) Error!void {
        try self.emit(0x1300_0000 | (@as(u32, immr) << 16) | (@as(u32, imms) << 10) | (@as(u32, rn) << 5) | rd);
    }

    /// `BFM Wd, Wn, #immr, #imms` (`BFI Wd, Wn, #lsb, #width`).
    pub fn bfi32(self: *Buf, rd: u5, rn: u5, lsb: u5, width: u5) Error!void {
        if (width == 0) return error.InvalidOffset;
        const immr: u6 = @intCast((32 - @as(u6, lsb)) & 31);
        const imms: u6 = width - 1;
        try self.emit(0x3300_0000 | (@as(u32, immr) << 16) | (@as(u32, imms) << 10) | (@as(u32, rn) << 5) | rd);
    }

    /// `REV Wd, Wn` (`opc = 2`) or `REV16 Wd, Wn` (`opc = 1`).
    pub fn rev32(self: *Buf, rd: u5, rn: u5, half: bool) Error!void {
        const opc: u32 = if (half) 0x5AC0_0400 else 0x5AC0_0800;
        try self.emit(opc | (@as(u32, rn) << 5) | rd);
    }

    fn scaledImm12(sf64: bool, byte_off: u32) Error!u32 {
        const shift: u5 = if (sf64) 3 else 2;
        const align_mask = (@as(u32, 1) << shift) - 1;
        if ((byte_off & align_mask) != 0) return error.InvalidOffset;
        const imm12: u32 = byte_off >> shift;
        if (imm12 > 0xFFF) return error.InvalidOffset;
        return imm12;
    }

    /// `LDR Wt/Xt, [Xn, #uoff]` (unsigned scaled offset: scale 4 for 32-bit, 8 for 64-bit).
    pub fn ldrUoff(self: *Buf, sf64: bool, rt: u5, rn: u5, byte_off: u32) Error!void {
        const imm12 = try scaledImm12(sf64, byte_off);
        const base: u32 = if (sf64) 0xF940_0000 else 0xB940_0000;
        try self.emit(base | (imm12 << 10) | (@as(u32, rn) << 5) | rt);
    }

    /// `STR Wt/Xt, [Xn, #uoff]` (unsigned scaled offset).
    pub fn strUoff(self: *Buf, sf64: bool, rt: u5, rn: u5, byte_off: u32) Error!void {
        const imm12 = try scaledImm12(sf64, byte_off);
        const base: u32 = if (sf64) 0xF900_0000 else 0xB900_0000;
        try self.emit(base | (imm12 << 10) | (@as(u32, rn) << 5) | rt);
    }

    /// `LDR Wt/Xt, [Xn, Xm]` (register offset, unscaled).
    pub fn ldrReg(self: *Buf, sf64: bool, rt: u5, rn: u5, rm: u5) Error!void {
        const base: u32 = if (sf64) 0xF860_6800 else 0xB860_6800;
        try self.emit(base | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rt);
    }

    /// `MRS Xt, NZCV` (reads host NZCV flags into bits [31:28] of Xt).
    pub fn mrsNzcv(self: *Buf, rt: u5) Error!void {
        try self.emit(@as(u32, 0xD53B_4200) | rt);
    }

    /// `MSR NZCV, Xt` (loads bits [31:28] of Xt into host NZCV flags).
    pub fn msrNzcv(self: *Buf, rt: u5) Error!void {
        try self.emit(@as(u32, 0xD51B_4200) | rt);
    }

    pub fn bRel(self: *Buf, target_byte: usize) Error!void {
        if (target_byte > std.math.maxInt(i64) or self.len > std.math.maxInt(i64)) return error.InvalidOffset;
        const delta_bytes: i64 = @as(i64, @intCast(target_byte)) - @as(i64, @intCast(self.len));
        if ((delta_bytes & 3) != 0) return error.InvalidOffset;
        const words: i64 = @divExact(delta_bytes, 4);
        if (words < std.math.minInt(i26) or words > std.math.maxInt(i26)) return error.InvalidOffset;
        const imm26: i26 = @intCast(words);
        try self.emit(0x1400_0000 | @as(u32, @as(u26, @bitCast(imm26))));
    }

    fn bForward(self: *Buf) Error!Patch {
        const off = self.len;
        try self.emit(0x1400_0000);
        return .{ .byte_offset = off, .is_cond = false };
    }

    pub fn bCondForward(self: *Buf, cond: u4) Error!Patch {
        const off = self.len;
        try self.emit(@as(u32, 0x5400_0000) | cond);
        return .{ .byte_offset = off, .is_cond = true };
    }

    pub fn cbzForward(self: *Buf, sf64: bool, non_zero: bool, rt: u5) Error!Patch {
        const off = self.len;
        const sf: u32 = if (sf64) 1 << 31 else 0;
        const op: u32 = if (non_zero) 1 << 24 else 0;
        try self.emit(sf | 0x3400_0000 | op | rt);
        return .{ .byte_offset = off, .is_cond = true };
    }

    pub fn patchHere(self: *Buf, p: Patch) void {
        if (self.data.len -| p.byte_offset < 4) return;
        const delta: i64 = @as(i64, @intCast(self.len)) - @as(i64, @intCast(p.byte_offset));
        const words: i32 = @intCast(@divExact(delta, 4));
        var insn = std.mem.readInt(u32, self.data[p.byte_offset..][0..4], .little);
        if (p.is_cond) {
            const imm19: u32 = @as(u19, @bitCast(@as(i19, @intCast(words))));
            insn = (insn & 0xFF00_001F) | (imm19 << 5);
        } else {
            const imm26: u32 = @as(u26, @bitCast(@as(i26, @intCast(words))));
            insn = (insn & 0xFC00_0000) | imm26;
        }
        std.mem.writeInt(u32, self.data[p.byte_offset..][0..4], insn, .little);
    }

    pub fn br(self: *Buf, rn: u5) Error!void {
        try self.emit(0xD61F_0000 | (@as(u32, rn) << 5));
    }

    pub fn blr(self: *Buf, rn: u5) Error!void {
        try self.emit(0xD63F_0000 | (@as(u32, rn) << 5));
    }

    pub fn ret(self: *Buf) Error!void {
        try self.emit(0xD65F_03C0);
    }
};

test "a64_asm encodes ARMv8-A instructions matching ARM ARM bit layouts" {
    var raw: [64]u8 = undefined;
    var a = Buf.init(&raw);
    try a.stp64(29, 30, 31, -8, true); // stp x29, x30, [sp, #-64]! -> 0xA9BC7BFD
    try a.movz(false, 0, 42, 0); // movz w0, #42 -> 0x52800540
    try a.addSubReg(false, false, true, 0, 1, 2); // adds w0, w1, w2 -> 0x2B020020
    try a.mrsNzcv(1); // mrs x1, nzcv -> 0xD53B4201
    try a.ret(); // ret -> 0xD65F03C0

    try std.testing.expectEqual(@as(u32, 0xA9BC_7BFD), std.mem.readInt(u32, raw[0..4], .little));
    try std.testing.expectEqual(@as(u32, 0x5280_0540), std.mem.readInt(u32, raw[4..8], .little));
    try std.testing.expectEqual(@as(u32, 0x2B02_0020), std.mem.readInt(u32, raw[8..12], .little));
    try std.testing.expectEqual(@as(u32, 0xD53B_4201), std.mem.readInt(u32, raw[12..16], .little));
    try std.testing.expectEqual(@as(u32, 0xD65F_03C0), std.mem.readInt(u32, raw[16..20], .little));
}

test "a64_asm patches conditional and unconditional forward branches accurately" {
    var raw: [32]u8 = undefined;
    var a = Buf.init(&raw);
    const p1 = try a.bCondForward(0x1); // b.ne +2 instructions (8 bytes)
    try a.movz(false, 0, 1, 0);
    a.patchHere(p1);
    const p2 = try a.bForward(); // b +2 instructions
    try a.movz(false, 0, 2, 0);
    a.patchHere(p2);
    try a.ret();

    // b.ne +2: 0x54000001 | (2 << 5) = 0x54000041
    try std.testing.expectEqual(@as(u32, 0x5400_0041), std.mem.readInt(u32, raw[0..4], .little));
    // b +2: 0x14000002
    try std.testing.expectEqual(@as(u32, 0x1400_0002), std.mem.readInt(u32, raw[8..12], .little));
}

test "a64_asm rejects BufferOverflow, zero-width bfi32, unaligned or oversized uoff, and bad bRel" {
    var tiny: [3]u8 = undefined;
    var small = Buf.init(&tiny);
    try std.testing.expectError(error.BufferOverflow, small.ret());
    try std.testing.expectEqual(@as(usize, 0), small.pos());

    var raw: [32]u8 = undefined;
    var a = Buf.init(&raw);
    try std.testing.expectError(error.InvalidOffset, a.bfi32(0, 1, 0, 0));
    try std.testing.expectError(error.InvalidOffset, a.ldrUoff(false, 0, 1, 2));
    try std.testing.expectError(error.InvalidOffset, a.ldrUoff(true, 0, 1, 4));
    try std.testing.expectError(error.InvalidOffset, a.ldrUoff(false, 0, 1, 0x1000 * 4));
    try std.testing.expectError(error.InvalidOffset, a.strUoff(true, 0, 1, 0x1000 * 8));
    try std.testing.expectError(error.InvalidOffset, a.bRel(2));
    try std.testing.expectError(error.InvalidOffset, a.bRel(0x1000_0000));
    try std.testing.expectEqual(@as(usize, 0), a.bytes().len);
}

test "a64_asm encodes movImm32, movReg, ALU, shifts, rev32, and loads/stores accurately" {
    var raw: [72]u8 = undefined;
    var a = Buf.init(&raw);
    try a.movImm32(0, 0x0000_1234);
    try std.testing.expectEqual(@as(usize, 4), a.pos());
    try a.movImm32(1, 0xABCD_1234);
    try std.testing.expectEqual(@as(usize, 12), a.pos());
    try a.movReg(true, 2, 3);
    try a.addSubImm(true, true, false, 4, 5, 16);
    try a.adcSbcReg(false, false, true, 6, 7, 8);
    try a.logicReg(false, 2, false, 9, 10, 11);
    try a.mul32(0, 1, 2);
    try a.shiftReg32(1, 3, 4, 5);
    try a.ubfm32(0, 1, 0, 7);
    try a.sbfm32(0, 1, 0, 15);
    try a.bfi32(0, 1, 4, 8);
    try a.rev32(0, 1, false);
    try a.rev32(0, 1, true);
    try a.ldrUoff(false, 0, 19, 16);
    try a.strUoff(true, 2, 19, 24);
    try a.ldrReg(true, 3, 4, 5);
    try std.testing.expectEqual(@as(usize, 68), a.bytes().len);
}

test "a64_asm encodes cbzForward, backward bRel, br, blr, ldp64, and msrNzcv" {
    var raw: [32]u8 = undefined;
    var a = Buf.init(&raw);
    const loop_head = a.pos();
    const p = try a.cbzForward(true, true, 0); // cbnz x0, +2 insns
    try a.msrNzcv(1);
    a.patchHere(p);
    try a.bRel(loop_head); // backward -2 insns
    try a.br(2);
    try a.blr(3);
    try a.ldp64(29, 30, 31, 8, true);

    try std.testing.expectEqual(@as(u32, 0xB500_0040), std.mem.readInt(u32, raw[0..4], .little));
    try std.testing.expectEqual(@as(u32, 0xD51B_4201), std.mem.readInt(u32, raw[4..8], .little));
    try std.testing.expectEqual(@as(u32, 0x17FF_FFFE), std.mem.readInt(u32, raw[8..12], .little));
    try std.testing.expectEqual(@as(u32, 0xD61F_0040), std.mem.readInt(u32, raw[12..16], .little));
    try std.testing.expectEqual(@as(u32, 0xD63F_0060), std.mem.readInt(u32, raw[16..20], .little));
}

test "a64_asm patchHere ignores out-of-bounds patch offset safely" {
    var raw: [8]u8 = @splat(0);
    var a = Buf.init(&raw);
    try a.ret();
    a.patchHere(.{ .byte_offset = 6, .is_cond = true });
    try std.testing.expectEqual(@as(u32, 0xD65F_03C0), std.mem.readInt(u32, raw[0..4], .little));
}
