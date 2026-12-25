//! Minimal x86_64 machine-code assembler core (RA8EMU-1428).
//!
//! Encodes register/immediate ALU, shifts, branches, calls, and memory
//! operands with forward label patching. Extended SIB, sign/zero-extend,
//! and SSE2 vector encoders live in `x86_asm_ext.zig`.
const std = @import("std");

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

    pub inline fn lo(self: Reg) u3 {
        return @truncate(@backingInt(self));
    }

    pub inline fn hi(self: Reg) bool {
        return (@backingInt(self) & 8) != 0;
    }
};

const Cc = enum(u4) {
    o = 0x0,
    no = 0x1,
    b = 0x2,
    ae = 0x3,
    e = 0x4,
    ne = 0x5,
    be = 0x6,
    a = 0x7,
    s = 0x8,
    ns = 0x9,
    l = 0xC,
    ge = 0xD,
    le = 0xE,
    g = 0xF,
};

pub const Patch = struct { disp_offset: usize };
pub const Error = error{BufferOverflow};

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

    pub fn emit1(self: *Buf, b: u8) Error!void {
        if (self.len >= self.data.len) return error.BufferOverflow;
        self.data[self.len] = b;
        self.len += 1;
    }

    fn emitU32(self: *Buf, v: u32) Error!void {
        if (self.data.len -| self.len < 4) return error.BufferOverflow;
        std.mem.writeInt(u32, self.data[self.len..][0..4], v, .little);
        self.len += 4;
    }

    fn emitI32(self: *Buf, v: i32) Error!void {
        try self.emitU32(@bitCast(v));
    }

    pub fn emitU64(self: *Buf, v: u64) Error!void {
        if (self.data.len -| self.len < 8) return error.BufferOverflow;
        std.mem.writeInt(u64, self.data[self.len..][0..8], v, .little);
        self.len += 8;
    }

    pub fn rex(self: *Buf, w: bool, r: bool, x: bool, b: bool) Error!void {
        const val: u8 = 0x40 |
            (@as(u8, @intFromBool(w)) << 3) |
            (@as(u8, @intFromBool(r)) << 2) |
            (@as(u8, @intFromBool(x)) << 1) |
            @as(u8, @intFromBool(b));
        if (val != 0x40) try self.emit1(val);
    }

    pub fn rexForce(self: *Buf, w: bool, r: bool, x: bool, b: bool) Error!void {
        const val: u8 = 0x40 |
            (@as(u8, @intFromBool(w)) << 3) |
            (@as(u8, @intFromBool(r)) << 2) |
            (@as(u8, @intFromBool(x)) << 1) |
            @as(u8, @intFromBool(b));
        try self.emit1(val);
    }

    pub fn modrm(self: *Buf, mod: u2, reg: u3, rm: u3) Error!void {
        try self.emit1((@as(u8, mod) << 6) | (@as(u8, reg) << 3) | rm);
    }

    pub fn emitMemDisp(self: *Buf, reg_field: u3, base: Reg, disp: i32) Error!void {
        const need_sib = base.lo() == 4;
        if (disp == 0 and base.lo() != 5) {
            try self.modrm(0, reg_field, base.lo());
            if (need_sib) try self.emit1(0x24);
        } else if (disp >= -128 and disp <= 127) {
            try self.modrm(1, reg_field, base.lo());
            if (need_sib) try self.emit1(0x24);
            try self.emit1(@bitCast(@as(i8, @intCast(disp))));
        } else {
            try self.modrm(2, reg_field, base.lo());
            if (need_sib) try self.emit1(0x24);
            try self.emitI32(disp);
        }
    }

    pub fn emitMemSib(self: *Buf, reg_field: u3, base: Reg, index: Reg, scale_log2: u2, disp: i32) Error!void {
        const sib: u8 = (@as(u8, scale_log2) << 6) | (@as(u8, index.lo()) << 3) | base.lo();
        if (disp == 0 and base.lo() != 5) {
            try self.modrm(0, reg_field, 4);
            try self.emit1(sib);
        } else if (disp >= -128 and disp <= 127) {
            try self.modrm(1, reg_field, 4);
            try self.emit1(sib);
            try self.emit1(@bitCast(@as(i8, @intCast(disp))));
        } else {
            try self.modrm(2, reg_field, 4);
            try self.emit1(sib);
            try self.emitI32(disp);
        }
    }

    pub fn pushReg(self: *Buf, r: Reg) Error!void {
        try self.rex(false, false, false, r.hi());
        try self.emit1(@as(u8, 0x50) + r.lo());
    }

    pub fn popReg(self: *Buf, r: Reg) Error!void {
        try self.rex(false, false, false, r.hi());
        try self.emit1(@as(u8, 0x58) + r.lo());
    }

    pub fn ret(self: *Buf) Error!void {
        try self.emit1(0xC3);
    }

    pub fn cmc(self: *Buf) Error!void {
        try self.emit1(0xF5);
    }

    pub fn movRR(self: *Buf, w64: bool, dst: Reg, src: Reg) Error!void {
        try self.rex(w64, src.hi(), false, dst.hi());
        try self.emit1(0x89);
        try self.modrm(3, src.lo(), dst.lo());
    }

    pub fn movRImm32(self: *Buf, dst: Reg, imm: u32) Error!void {
        try self.rex(false, false, false, dst.hi());
        try self.emit1(@as(u8, 0xB8) + dst.lo());
        try self.emitU32(imm);
    }

    pub fn movRM(self: *Buf, w64: bool, dst: Reg, base: Reg, disp: i32) Error!void {
        try self.rex(w64, dst.hi(), false, base.hi());
        try self.emit1(0x8B);
        try self.emitMemDisp(dst.lo(), base, disp);
    }

    pub fn movMR(self: *Buf, w64: bool, base: Reg, disp: i32, src: Reg) Error!void {
        try self.rex(w64, src.hi(), false, base.hi());
        try self.emit1(0x89);
        try self.emitMemDisp(src.lo(), base, disp);
    }

    pub fn movMImm32(self: *Buf, base: Reg, disp: i32, imm: u32) Error!void {
        try self.rex(false, false, false, base.hi());
        try self.emit1(0xC7);
        try self.emitMemDisp(0, base, disp);
        try self.emitU32(imm);
    }

    pub fn aluRR(self: *Buf, w64: bool, op_code: u8, dst: Reg, src: Reg) Error!void {
        try self.rex(w64, src.hi(), false, dst.hi());
        try self.emit1(op_code);
        try self.modrm(3, src.lo(), dst.lo());
    }

    pub fn aluRImm32(self: *Buf, w64: bool, ext: u3, dst: Reg, imm: i32) Error!void {
        try self.rex(w64, false, false, dst.hi());
        if (imm >= -128 and imm <= 127) {
            try self.emit1(0x83);
            try self.modrm(3, ext, dst.lo());
            try self.emit1(@bitCast(@as(i8, @intCast(imm))));
        } else {
            try self.emit1(0x81);
            try self.modrm(3, ext, dst.lo());
            try self.emitI32(imm);
        }
    }

    pub fn testRR(self: *Buf, w64: bool, a: Reg, b: Reg) Error!void {
        try self.rex(w64, b.hi(), false, a.hi());
        try self.emit1(0x85);
        try self.modrm(3, b.lo(), a.lo());
    }

    pub fn testRImm32(self: *Buf, dst: Reg, imm: u32) Error!void {
        try self.rex(false, false, false, dst.hi());
        try self.emit1(0xF7);
        try self.modrm(3, 0, dst.lo());
        try self.emitU32(imm);
    }

    pub fn notR32(self: *Buf, dst: Reg) Error!void {
        try self.rex(false, false, false, dst.hi());
        try self.emit1(0xF7);
        try self.modrm(3, 2, dst.lo());
    }

    pub fn imulRR32(self: *Buf, dst: Reg, src: Reg) Error!void {
        try self.rex(false, dst.hi(), false, src.hi());
        try self.emit1(0x0F);
        try self.emit1(0xAF);
        try self.modrm(3, dst.lo(), src.lo());
    }

    pub fn shiftRImm8(self: *Buf, w64: bool, ext: u3, dst: Reg, imm: u8) Error!void {
        try self.rex(w64, false, false, dst.hi());
        try self.emit1(0xC1);
        try self.modrm(3, ext, dst.lo());
        try self.emit1(imm);
    }

    pub fn shiftRCl(self: *Buf, ext: u3, dst: Reg) Error!void {
        try self.rex(false, false, false, dst.hi());
        try self.emit1(0xD3);
        try self.modrm(3, ext, dst.lo());
    }

    pub fn btRImm8(self: *Buf, src: Reg, bit: u8) Error!void {
        try self.rex(false, false, false, src.hi());
        try self.emit1(0x0F);
        try self.emit1(0xBA);
        try self.modrm(3, 4, src.lo());
        try self.emit1(bit);
    }

    pub fn setCc(self: *Buf, cc: Cc, dst: Reg) Error!void {
        if (dst.hi() or @backingInt(dst) >= 4) {
            try self.rexForce(false, false, false, dst.hi());
        }
        try self.emit1(0x0F);
        try self.emit1(0x90 + @as(u8, @backingInt(cc)));
        try self.modrm(3, 0, dst.lo());
    }

    pub fn cmovCc(self: *Buf, cc: Cc, dst: Reg, src: Reg) Error!void {
        try self.rex(false, dst.hi(), false, src.hi());
        try self.emit1(0x0F);
        try self.emit1(0x40 + @as(u8, @backingInt(cc)));
        try self.modrm(3, dst.lo(), src.lo());
    }

    pub fn cmpRM(self: *Buf, dst: Reg, base: Reg, disp: i32) Error!void {
        try self.rex(false, dst.hi(), false, base.hi());
        try self.emit1(0x3B);
        try self.emitMemDisp(dst.lo(), base, disp);
    }

    pub fn jmpRel32(self: *Buf, target: usize) Error!void {
        if (self.data.len -| self.len < 5) return error.BufferOverflow;
        if (target > std.math.maxInt(i64) or self.len + 5 > std.math.maxInt(i64)) return error.BufferOverflow;
        const rel: i64 = @as(i64, @intCast(target)) - @as(i64, @intCast(self.len + 5));
        if (rel < std.math.minInt(i32) or rel > std.math.maxInt(i32)) return error.BufferOverflow;
        try self.emit1(0xE9);
        try self.emitI32(@intCast(rel));
    }

    pub fn jmpForward(self: *Buf) Error!Patch {
        if (self.data.len -| self.len < 5) return error.BufferOverflow;
        try self.emit1(0xE9);
        const off = self.len;
        try self.emitI32(0);
        return .{ .disp_offset = off };
    }

    pub fn jccForward(self: *Buf, cc: Cc) Error!Patch {
        if (self.data.len -| self.len < 6) return error.BufferOverflow;
        try self.emit1(0x0F);
        try self.emit1(0x80 + @as(u8, @backingInt(cc)));
        const off = self.len;
        try self.emitI32(0);
        return .{ .disp_offset = off };
    }

    pub fn patchHere(self: *Buf, p: Patch) void {
        if (self.data.len -| p.disp_offset < 4) return;
        if (self.len > std.math.maxInt(i64) or p.disp_offset + 4 > std.math.maxInt(i64)) return;
        const rel: i64 = @as(i64, @intCast(self.len)) - @as(i64, @intCast(p.disp_offset + 4));
        if (rel < std.math.minInt(i32) or rel > std.math.maxInt(i32)) return;
        std.mem.writeInt(i32, self.data[p.disp_offset..][0..4], @intCast(rel), .little);
    }

    pub fn jmpReg(self: *Buf, r: Reg) Error!void {
        try self.rex(false, false, false, r.hi());
        try self.emit1(0xFF);
        try self.modrm(3, 4, r.lo());
    }

    pub fn callReg(self: *Buf, r: Reg) Error!void {
        try self.rex(false, false, false, r.hi());
        try self.emit1(0xFF);
        try self.modrm(3, 2, r.lo());
    }
};

test "x86_asm encodes mov imm32 and ret" {
    var raw: [64]u8 = undefined;
    var a = Buf.init(&raw);
    try a.movRImm32(.rax, 42);
    try a.ret();
    try std.testing.expectEqualSlices(u8, &.{ 0xB8, 42, 0, 0, 0, 0xC3 }, a.bytes());
}

test "x86_asm emits disp0, disp8, disp32, and SIB forms for rsp, rbp, r12, and r13" {
    var raw: [64]u8 = undefined;
    var a = Buf.init(&raw);
    try a.movRM(true, .rax, .rsp, 0); // REX.W + 8B 04 24
    try a.movRM(false, .rax, .rbp, 0); // 8B 45 00 (rbp disp0 requires disp8=0)
    try a.movMR(false, .r12, 16, .r8); // REX.RB + 89 44 24 10
    try a.movMImm32(.r13, 0x1000, 0x1234_5678); // disp32
    try a.emitMemSib(0, .rbp, .rcx, 2, 0); // rbp base disp0 forces mod=1 disp8=0
    try a.emitMemSib(1, .rax, .rdx, 1, 0x200); // disp32 SIB

    try std.testing.expectEqualSlices(u8, &.{ 0x48, 0x8B, 0x04, 0x24 }, raw[0..4]);
    try std.testing.expectEqualSlices(u8, &.{ 0x8B, 0x45, 0x00 }, raw[4..7]);
    try std.testing.expectEqualSlices(u8, &.{ 0x45, 0x89, 0x44, 0x24, 0x10 }, raw[7..12]);
    try std.testing.expect(a.pos() > 20);
}

test "x86_asm emits ALU, shifts, setCc, cmovCc, bt, imul, not, push/pop, and indirect jmp/call" {
    var raw: [96]u8 = undefined;
    var a = Buf.init(&raw);
    try a.pushReg(.r15);
    try a.popReg(.rbx);
    try a.cmc();
    try a.movRR(true, .r9, .r10);
    try a.aluRR(false, 0x01, .rax, .rcx);
    try a.aluRImm32(true, 0, .rsp, 16);
    try a.aluRImm32(false, 5, .r8, 0x1000);
    try a.testRR(false, .rax, .rbx);
    try a.testRImm32(.rcx, 0x80);
    try a.notR32(.rdx);
    try a.imulRR32(.rax, .r11);
    try a.shiftRImm8(false, 4, .rax, 3);
    try a.shiftRCl(5, .rcx);
    try a.btRImm8(.rdx, 31);
    try a.setCc(.e, .rsi); // sil requires REX 0x40
    try a.cmovCc(.ne, .r8, .r9);
    try a.cmpRM(.rax, .rbx, 8);
    try a.jmpReg(.r11);
    try a.callReg(.rax);
    try a.emitU64(0x0102_0304_0506_0708);
    try std.testing.expect(a.bytes().len > 40);
}

test "x86_asm patches forward jmp/jcc and backward jmpRel32 accurately" {
    var raw: [32]u8 = undefined;
    var a = Buf.init(&raw);
    const head = a.pos();
    const p_jcc = try a.jccForward(.ne);
    try a.cmc();
    a.patchHere(p_jcc);
    const p_jmp = try a.jmpForward();
    try a.ret();
    a.patchHere(p_jmp);
    try a.jmpRel32(head);

    // jccForward at 0 (6 bytes) jumps over 1-byte cmc -> disp = +1.
    try std.testing.expectEqual(@as(i32, 1), std.mem.readInt(i32, raw[2..6], .little));
    // jmpForward at 7 (5 bytes) jumps over 1-byte ret -> disp = +1.
    try std.testing.expectEqual(@as(i32, 1), std.mem.readInt(i32, raw[8..12], .little));
    // jmpRel32 at 13 (5 bytes, next=18) jumps back to 0 -> disp = -18.
    try std.testing.expectEqual(@as(i32, -18), std.mem.readInt(i32, raw[14..18], .little));
}

test "x86_asm rejects BufferOverflow atomically without dangling bytes and guards OOB patchHere" {
    var tiny4: [4]u8 = @splat(0);
    var a = Buf.init(&tiny4);
    try std.testing.expectError(error.BufferOverflow, a.jmpRel32(0));
    try std.testing.expectEqual(@as(usize, 0), a.pos());
    try std.testing.expectError(error.BufferOverflow, a.jmpForward());
    try std.testing.expectEqual(@as(usize, 0), a.pos());

    var tiny5: [5]u8 = @splat(0);
    var b = Buf.init(&tiny5);
    try std.testing.expectError(error.BufferOverflow, b.jccForward(.e));
    try std.testing.expectEqual(@as(usize, 0), b.pos());
    try std.testing.expectError(error.BufferOverflow, b.emitU64(0));
    try std.testing.expectEqual(@as(usize, 0), b.pos());

    // OOB patchHere is ignored safely without panicking.
    try a.ret();
    a.patchHere(.{ .disp_offset = 2 });
    try std.testing.expectEqual(@as(u8, 0xC3), tiny4[0]);
}
