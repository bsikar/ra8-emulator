//! Extended x86_64 SIB memory, extend/bswap, and SSE2 encoders (RA8EMU-1428,
//! RA8EMU-1431).
const std = @import("std");

const x86 = @import("x86_asm.zig");

const Buf = x86.Buf;
const Error = x86.Error;
const Reg = x86.Reg;

pub fn movRMSib(a: *Buf, w64: bool, dst: Reg, base: Reg, index: Reg, scale: u2, disp: i32) Error!void {
    try a.rex(w64, dst.hi(), index.hi(), base.hi());
    try a.emit1(0x8B);
    try a.emitMemSib(dst.lo(), base, index, scale, disp);
}

pub fn movMRSib(a: *Buf, w64: bool, base: Reg, index: Reg, scale: u2, disp: i32, src: Reg) Error!void {
    try a.rex(w64, src.hi(), index.hi(), base.hi());
    try a.emit1(0x89);
    try a.emitMemSib(src.lo(), base, index, scale, disp);
}

pub fn cmpRMSib(a: *Buf, dst: Reg, base: Reg, index: Reg, scale: u2, disp: i32) Error!void {
    try a.rex(false, dst.hi(), index.hi(), base.hi());
    try a.emit1(0x3B);
    try a.emitMemSib(dst.lo(), base, index, scale, disp);
}

pub fn movzxByteSib(a: *Buf, dst: Reg, base: Reg, index: Reg) Error!void {
    try a.rex(false, dst.hi(), index.hi(), base.hi());
    try a.emit1(0x0F);
    try a.emit1(0xB6);
    try a.emitMemSib(dst.lo(), base, index, 0, 0);
}

pub fn movsxByteSib(a: *Buf, dst: Reg, base: Reg, index: Reg) Error!void {
    try a.rex(false, dst.hi(), index.hi(), base.hi());
    try a.emit1(0x0F);
    try a.emit1(0xBE);
    try a.emitMemSib(dst.lo(), base, index, 0, 0);
}

pub fn movzxWordSib(a: *Buf, dst: Reg, base: Reg, index: Reg) Error!void {
    try a.rex(false, dst.hi(), index.hi(), base.hi());
    try a.emit1(0x0F);
    try a.emit1(0xB7);
    try a.emitMemSib(dst.lo(), base, index, 0, 0);
}

pub fn movsxWordSib(a: *Buf, dst: Reg, base: Reg, index: Reg) Error!void {
    try a.rex(false, dst.hi(), index.hi(), base.hi());
    try a.emit1(0x0F);
    try a.emit1(0xBF);
    try a.emitMemSib(dst.lo(), base, index, 0, 0);
}

pub fn movByteMRSib(a: *Buf, base: Reg, index: Reg, src: Reg) Error!void {
    if (src.hi() or base.hi() or index.hi() or @backingInt(src) >= 4) {
        try a.rexForce(false, src.hi(), index.hi(), base.hi());
    }
    try a.emit1(0x88);
    try a.emitMemSib(src.lo(), base, index, 0, 0);
}

pub fn movWordMRSib(a: *Buf, base: Reg, index: Reg, src: Reg) Error!void {
    try a.emit1(0x66);
    try a.rex(false, src.hi(), index.hi(), base.hi());
    try a.emit1(0x89);
    try a.emitMemSib(src.lo(), base, index, 0, 0);
}

pub fn movzx8To32(a: *Buf, dst: Reg, src: Reg) Error!void {
    if (dst.hi() or src.hi() or @backingInt(src) >= 4) {
        try a.rexForce(false, dst.hi(), false, src.hi());
    }
    try a.emit1(0x0F);
    try a.emit1(0xB6);
    try a.modrm(3, dst.lo(), src.lo());
}

pub fn movsx8To32(a: *Buf, dst: Reg, src: Reg) Error!void {
    if (dst.hi() or src.hi() or @backingInt(src) >= 4) {
        try a.rexForce(false, dst.hi(), false, src.hi());
    }
    try a.emit1(0x0F);
    try a.emit1(0xBE);
    try a.modrm(3, dst.lo(), src.lo());
}

pub fn movzx16To32(a: *Buf, dst: Reg, src: Reg) Error!void {
    try a.rex(false, dst.hi(), false, src.hi());
    try a.emit1(0x0F);
    try a.emit1(0xB7);
    try a.modrm(3, dst.lo(), src.lo());
}

pub fn movsx16To32(a: *Buf, dst: Reg, src: Reg) Error!void {
    try a.rex(false, dst.hi(), false, src.hi());
    try a.emit1(0x0F);
    try a.emit1(0xBF);
    try a.modrm(3, dst.lo(), src.lo());
}

pub fn bswap32(a: *Buf, dst: Reg) Error!void {
    try a.rex(false, false, false, dst.hi());
    try a.emit1(0x0F);
    try a.emit1(@as(u8, 0xC8) + dst.lo());
}

pub fn movdquLoad(a: *Buf, xmm: u3, base: Reg, disp: i32) Error!void {
    try a.emit1(0xF3);
    try a.rex(false, false, false, base.hi());
    try a.emit1(0x0F);
    try a.emit1(0x6F);
    try a.emitMemDisp(xmm, base, disp);
}

pub fn movdquStore(a: *Buf, base: Reg, disp: i32, xmm: u3) Error!void {
    try a.emit1(0xF3);
    try a.rex(false, false, false, base.hi());
    try a.emit1(0x0F);
    try a.emit1(0x7F);
    try a.emitMemDisp(xmm, base, disp);
}

pub fn movdquLoadSib(a: *Buf, xmm: u3, base: Reg, index: Reg) Error!void {
    try a.emit1(0xF3);
    try a.rex(false, false, index.hi(), base.hi());
    try a.emit1(0x0F);
    try a.emit1(0x6F);
    try a.emitMemSib(xmm, base, index, 0, 0);
}

pub fn movdquStoreSib(a: *Buf, base: Reg, index: Reg, xmm: u3) Error!void {
    try a.emit1(0xF3);
    try a.rex(false, false, index.hi(), base.hi());
    try a.emit1(0x0F);
    try a.emit1(0x7F);
    try a.emitMemSib(xmm, base, index, 0, 0);
}

pub fn paddd(a: *Buf, dst: u3, src: u3) Error!void {
    try a.emit1(0x66);
    try a.emit1(0x0F);
    try a.emit1(0xFE);
    try a.modrm(3, dst, src);
}

test "x86_asm_ext encodes SSE2 paddd and bswap32" {
    var raw: [32]u8 = undefined;
    var a = Buf.init(&raw);
    try paddd(&a, 0, 1);
    try bswap32(&a, .rax);
    try std.testing.expectEqualSlices(u8, &.{ 0x66, 0x0F, 0xFE, 0xC1, 0x0F, 0xC8 }, a.bytes());
}

test "x86_asm_ext encodes SIB loads, stores, and cmpRMSib across high registers" {
    var raw: [96]u8 = undefined;
    var a = Buf.init(&raw);
    try movRMSib(&a, true, .r8, .r9, .r10, 3, 0);
    try movMRSib(&a, false, .rbx, .rcx, 2, 16, .rax);
    try cmpRMSib(&a, .rdx, .rsi, .rdi, 1, 0);
    try movzxByteSib(&a, .rax, .rbx, .rcx);
    try movsxByteSib(&a, .r8, .rbx, .rcx);
    try movzxWordSib(&a, .rdx, .r9, .rcx);
    try movsxWordSib(&a, .rsi, .rbx, .r10);
    try movWordMRSib(&a, .rbx, .rcx, .r11);
    try std.testing.expect(a.bytes().len > 30);
}

test "x86_asm_ext forces REX on sil/dil/spl/bpl for byte store and byte extends" {
    var raw: [32]u8 = undefined;
    var a = Buf.init(&raw);
    try movByteMRSib(&a, .rax, .rcx, .rsi); // sil requires REX 0x40
    try std.testing.expectEqual(@as(u8, 0x40), raw[0]);
    try std.testing.expectEqual(@as(u8, 0x88), raw[1]);

    const p1 = a.pos();
    try movzx8To32(&a, .rax, .rdi); // dil requires REX 0x40
    try std.testing.expectEqualSlices(u8, &.{ 0x40, 0x0F, 0xB6, 0xC7 }, raw[p1 .. p1 + 4]);

    const p2 = a.pos();
    try movsx8To32(&a, .rcx, .rbp); // bpl requires REX 0x40
    try std.testing.expectEqualSlices(u8, &.{ 0x40, 0x0F, 0xBE, 0xCD }, raw[p2 .. p2 + 4]);
}

test "x86_asm_ext encodes 16-bit extends, high-reg bswap32, and SSE2 movdqu load/store" {
    var raw: [64]u8 = undefined;
    var a = Buf.init(&raw);
    try movzx16To32(&a, .rax, .rcx);
    try movsx16To32(&a, .r8, .r9);
    try bswap32(&a, .r12);
    try movdquLoad(&a, 0, .rbx, 0);
    try movdquStore(&a, .r13, 16, 2);
    try movdquLoadSib(&a, 1, .rax, .r8);
    try movdquStoreSib(&a, .r9, .rcx, 3);
    try std.testing.expect(a.bytes().len > 28);
}

test "x86_asm_ext propagates BufferOverflow on undersized storage" {
    var tiny: [2]u8 = undefined;
    var a = Buf.init(&tiny);
    try std.testing.expectError(error.BufferOverflow, paddd(&a, 0, 1));
    var tiny2: [2]u8 = undefined;
    var b = Buf.init(&tiny2);
    try std.testing.expectError(error.BufferOverflow, movdquLoad(&b, 0, .rax, 0));
}
