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

pub const Cc = enum(u4) {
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

    pub fn emitU32(self: *Buf, v: u32) Error!void {
        if (self.len + 4 > self.data.len) return error.BufferOverflow;
        std.mem.writeInt(u32, self.data[self.len..][0..4], v, .little);
        self.len += 4;
    }

    pub fn emitI32(self: *Buf, v: i32) Error!void {
        try self.emitU32(@bitCast(v));
    }

    pub fn emitU64(self: *Buf, v: u64) Error!void {
        if (self.len + 8 > self.data.len) return error.BufferOverflow;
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
        try self.emit1(0xE9);
        const rel: i64 = @as(i64, @intCast(target)) - @as(i64, @intCast(self.len + 4));
        try self.emitI32(@intCast(rel));
    }

    pub fn jmpForward(self: *Buf) Error!Patch {
        try self.emit1(0xE9);
        const off = self.len;
        try self.emitI32(0);
        return .{ .disp_offset = off };
    }

    pub fn jccForward(self: *Buf, cc: Cc) Error!Patch {
        try self.emit1(0x0F);
        try self.emit1(0x80 + @as(u8, @backingInt(cc)));
        const off = self.len;
        try self.emitI32(0);
        return .{ .disp_offset = off };
    }

    pub fn patchHere(self: *Buf, p: Patch) void {
        const rel: i64 = @as(i64, @intCast(self.len)) - @as(i64, @intCast(p.disp_offset + 4));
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

// --- tests ---

test "x86_asm encodes mov imm32 and ret" {
    var raw: [64]u8 = undefined;
    var a = Buf.init(&raw);
    try a.movRImm32(.rax, 42);
    try a.ret();
    try std.testing.expectEqualSlices(u8, &.{ 0xB8, 42, 0, 0, 0, 0xC3 }, a.bytes());
}
