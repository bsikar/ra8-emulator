//! Cortex-M55 Helium (MVE) silicon parity tests captured on real Himax HX6538
//! hardware (CPUID=0x411FD221, MVFR0=0x10110221, MVFR1=0x12100211,
//! MVFR2=0x00000040). Each test executes the exact Thumb-2/MVE instruction
//! encodings emitted by arm-none-eabi-gcc -mcpu=cortex-m55 through the CPU
//! decoder and executor and verifies every scalar register, vector lane, and
//! FPSCR.QC saturation bit against the captured silicon output.
const std = @import("std");
const ra8 = @import("ra8");
const Cpu = ra8.chip.core.cpu.cpu.Cpu;
const Instr = ra8.chip.core.cpu.instr.Instr;
const decode = ra8.chip.core.cpu.decode;
const qreg = ra8.chip.core.cpu.mve.qreg;

fn wide(hw1: u16, hw2: u16) Instr {
    return .{ .address = 0, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

fn step(cpu: *Cpu, hw1: u16, hw2: u16) !void {
    const instr = wide(hw1, hw2);
    const hit = decode.decode(instr) orelse return error.NotClaimed;
    try hit.exec(cpu, instr);
}

fn newCpu() Cpu {
    var cpu: Cpu = .{ .bus = undefined };
    cpu.fp.cpacr = ra8.chip.core.cpu.fpu.cpacr.full_access;
    return cpu;
}

fn packBytes(bytes: [16]u8) u128 {
    return std.mem.readInt(u128, &bytes, .little);
}

fn packI8(vals: [16]i8) u128 {
    return packBytes(@bitCast(vals));
}

fn packI16(vals: [8]i16) u128 {
    return std.mem.readInt(u128, std.mem.asBytes(&vals), .little);
}

fn packU16(vals: [8]u16) u128 {
    return std.mem.readInt(u128, std.mem.asBytes(&vals), .little);
}

fn packU32(vals: [4]u32) u128 {
    return std.mem.readInt(u128, std.mem.asBytes(&vals), .little);
}

fn hexQ(comptime hex: []const u8) u128 {
    const bytes = comptime blk: {
        var out: [16]u8 = undefined;
        _ = std.fmt.hexToBytes(&out, hex) catch @compileError("invalid hex literal");
        break :blk out;
    };
    return packBytes(bytes);
}

const a8_dot = [16]i8{ -128, 127, -128, 127, -64, 63, -1, 1, 0, -128, 100, -100, 42, -42, 127, -127 };
const b8_dot = [16]i8{ -128, 127, 127, -128, 64, -64, 127, -128, 55, -128, -99, 99, 13, -17, -128, 127 };

test "HX6538 MVE silicon parity: vmladav/vmladava/vmladavx/vmlsdav int8 and uint8" {
    var cpu = newCpu();
    qreg.write(&cpu.fp.bank, 0, packI8(a8_dot));
    qreg.write(&cpu.fp.bank, 1, packI8(b8_dot));

    try step(&cpu, 0xEEF0, 0x4F02); // vmladav.s8 r4, q0, q1
    try std.testing.expectEqual(@as(u32, 0xFFFF5855), cpu.regs.get(4));

    cpu.regs.set(4, 0x70000000);
    try step(&cpu, 0xEEF0, 0x4F22); // vmladava.s8 r4, q0, q1
    try std.testing.expectEqual(@as(u32, 0x6FFF5855), cpu.regs.get(4));

    try step(&cpu, 0xEEF0, 0x5F02); // vmladavx.s8 r4, q0, q1
    try std.testing.expectEqual(@as(u32, 0x0000CC2D), cpu.regs.get(4));

    try step(&cpu, 0xFEF0, 0x4E03); // vmlsdav.s8 r4, q0, q1
    try std.testing.expectEqual(@as(u32, 0xFFFFBF99), cpu.regs.get(4));

    const au8 = [16]u8{ 255, 255, 200, 150, 128, 64, 32, 16, 8, 4, 2, 1, 0, 254, 127, 129 };
    const bu8 = [16]u8{ 255, 128, 255, 200, 128, 65, 33, 17, 9, 5, 3, 2, 255, 253, 129, 127 };
    qreg.write(&cpu.fp.bank, 0, packBytes(au8));
    qreg.write(&cpu.fp.bank, 1, packBytes(bu8));
    try step(&cpu, 0xFEF0, 0x4F02); // vmladav.u8 r4, q0, q1
    try std.testing.expectEqual(@as(u32, 0x00048AC1), cpu.regs.get(4));
}

test "HX6538 MVE silicon parity: predicated vctp.8 + vpst + vmladavat.s8" {
    const counts = [_]u32{ 0, 1, 5, 11, 15, 16, 17 };
    const want = [_]u32{ 0x12340000, 0x12344001, 0x1233F003, 0x1233F899, 0x1233975A, 0x1233585A, 0x1233585B };
    for (counts, want, 0..) |cnt, expected, i| {
        var cpu = newCpu();
        qreg.write(&cpu.fp.bank, 0, packI8(a8_dot));
        qreg.write(&cpu.fp.bank, 1, packI8(b8_dot));
        cpu.regs.set(1, cnt);
        cpu.regs.set(4, 0x12340000 + @as(u32, @intCast(i)));
        try step(&cpu, 0xF001, 0xE801); // vctp.8 r1
        try step(&cpu, 0xFE71, 0x0F4D); // vpst
        try step(&cpu, 0xEEF0, 0x4F22); // vmladavat.s8 r4, q0, q1
        try std.testing.expectEqual(expected, cpu.regs.get(4));
    }
}

test "HX6538 MVE silicon parity: vmlaldav/vmlaldava/vmlsldav s16 and s32" {
    const a16 = [8]i16{ -32768, 32767, -32768, 32767, -16384, 16383, -1, 1 };
    const b16 = [8]i16{ -32768, 32767, 32767, -32768, -16384, 16384, 32767, -32768 };
    const a32 = [4]u32{ 0x80000000, 0x7FFFFFFF, 0x80000000, @bitCast(@as(i32, -123456789)) };
    const b32 = [4]u32{ 0x80000000, 0x7FFFFFFF, 0x7FFFFFFF, 987654321 };

    var cpu = newCpu();
    qreg.write(&cpu.fp.bank, 0, packI16(a16));
    qreg.write(&cpu.fp.bank, 1, packI16(b16));

    try step(&cpu, 0xEEA0, 0x4E02); // vmlaldav.s16 r4, r5, q0, q1
    try std.testing.expectEqual(@as(u32, 0x1FFEC002), cpu.regs.get(4));
    try std.testing.expectEqual(@as(u32, 0x00000000), cpu.regs.get(5));

    cpu.regs.set(4, 0xFFFFF000);
    cpu.regs.set(5, 0x00000001);
    try step(&cpu, 0xEEA0, 0x4E22); // vmlaldava.s16 r4, r5, q0, q1
    try std.testing.expectEqual(@as(u32, 0x1FFEB002), cpu.regs.get(4));
    try std.testing.expectEqual(@as(u32, 0x00000002), cpu.regs.get(5));

    try step(&cpu, 0xEEA0, 0x4E03); // vmlsldav.s16 r4, r5, q0, q1
    try std.testing.expectEqual(@as(u32, 0x00014000), cpu.regs.get(4));
    try std.testing.expectEqual(@as(u32, 0x00000000), cpu.regs.get(5));

    cpu.regs.set(4, 0x10000000);
    cpu.regs.set(5, 0x00000002);
    cpu.regs.set(9, 3);
    try step(&cpu, 0xF019, 0xE801); // vctp.16 r9
    try step(&cpu, 0xFE71, 0x0F4D); // vpst
    try step(&cpu, 0xEEA0, 0x4E22); // vmlaldavat.s16 r4, r5, q0, q1
    try std.testing.expectEqual(@as(u32, 0x4FFF8001), cpu.regs.get(4));
    try std.testing.expectEqual(@as(u32, 0x00000002), cpu.regs.get(5));

    qreg.write(&cpu.fp.bank, 0, packU32(a32));
    qreg.write(&cpu.fp.bank, 1, packU32(b32));
    try step(&cpu, 0xEEA1, 0x4E02); // vmlaldav.s32 r4, r5, q0, q1
    try std.testing.expectEqual(@as(u32, 0x8400AC7C), cpu.regs.get(4));
    try std.testing.expectEqual(@as(u32, 0x3E4ECEEA), cpu.regs.get(5));
}

test "HX6538 MVE silicon parity: vqdmulh/vqrdmulh/vqrdmlah s32 vector, scalar, ties, predicated QC" {
    const a32 = [4]u32{ 0x80000000, 0x40000000, 0xC0000000, 0x7FFFFFFF };
    const b32 = [4]u32{ 0x80000000, 0x40000001, 0x40000001, 0x55555555 };

    // VQDMULH.S32 vector
    {
        var cpu = newCpu();
        qreg.write(&cpu.fp.bank, 0, packU32(a32));
        qreg.write(&cpu.fp.bank, 1, packU32(b32));
        try step(&cpu, 0xEF20, 0x4B42);
        try std.testing.expectEqual(@as(u1, 1), cpu.fp.fpscr.qc);
        try std.testing.expectEqual(packU32(.{ 0x7FFFFFFF, 0x20000000, 0xDFFFFFFF, 0x55555554 }), qreg.read(&cpu.fp.bank, 2));
    }
    // VQRDMULH.S32 vector
    {
        var cpu = newCpu();
        qreg.write(&cpu.fp.bank, 0, packU32(a32));
        qreg.write(&cpu.fp.bank, 1, packU32(b32));
        try step(&cpu, 0xFF20, 0x4B42);
        try std.testing.expectEqual(@as(u1, 1), cpu.fp.fpscr.qc);
        try std.testing.expectEqual(packU32(.{ 0x7FFFFFFF, 0x20000001, 0xE0000000, 0x55555554 }), qreg.read(&cpu.fp.bank, 2));
    }
    // VQRDMULH.S32 rounding ties
    {
        var cpu = newCpu();
        qreg.write(&cpu.fp.bank, 0, packU32(.{ 1, 0xFFFFFFFF, 3, 0xFFFFFFFD }));
        qreg.write(&cpu.fp.bank, 1, packU32(.{ 0x40000000, 0x40000000, 0x40000000, 0x40000000 }));
        try step(&cpu, 0xFF20, 0x4B42);
        try std.testing.expectEqual(@as(u1, 0), cpu.fp.fpscr.qc);
        try std.testing.expectEqual(packU32(.{ 1, 0, 2, 0xFFFFFFFF }), qreg.read(&cpu.fp.bank, 2));
    }
    // VQRDMULH.S32 scalar
    {
        var cpu = newCpu();
        qreg.write(&cpu.fp.bank, 0, packU32(a32));
        cpu.regs.set(4, 0x5D1745B7);
        try step(&cpu, 0xFE21, 0x4E64);
        try std.testing.expectEqual(@as(u1, 0), cpu.fp.fpscr.qc);
        try std.testing.expectEqual(packU32(.{ 0xA2E8BA49, 0x2E8BA2DC, 0xD1745D25, 0x5D1745B6 }), qreg.read(&cpu.fp.bank, 2));
    }
    // Predicated VQDMULHT.S32 scalar: inactive lane saturates, FPSCR.QC must stay 0
    {
        var cpu = newCpu();
        qreg.write(&cpu.fp.bank, 0, packU32(.{ 100, @bitCast(@as(i32, -200)), 300, 0x80000000 }));
        qreg.write(&cpu.fp.bank, 2, packU32(.{ 0xCAFEBABE, 0xCAFEBABE, 0xCAFEBABE, 0xCAFEBABE }));
        cpu.regs.set(3, 0x80000000);
        cpu.regs.set(9, 3);
        try step(&cpu, 0xF029, 0xE801); // vctp.32 r9
        try step(&cpu, 0xFE71, 0x0F4D); // vpst
        try step(&cpu, 0xEE21, 0x4E63); // vqdmulht.s32 q2, q0, r3
        try std.testing.expectEqual(@as(u1, 0), cpu.fp.fpscr.qc);
        try std.testing.expectEqual(packU32(.{ 0xFFFFFF9C, 0x000000C8, 0xFFFFFED4, 0xCAFEBABE }), qreg.read(&cpu.fp.bank, 2));
    }
    // VQRDMLAH.S32 scalar
    {
        var cpu = newCpu();
        qreg.write(&cpu.fp.bank, 0, packU32(a32));
        qreg.write(&cpu.fp.bank, 2, packU32(.{ 0x7FFFFFF0, 0x80000010, 1000, @bitCast(@as(i32, -1000)) }));
        cpu.regs.set(4, 0x5D1745B7);
        try step(&cpu, 0xEE20, 0x4E44);
        try std.testing.expectEqual(@as(u1, 0), cpu.fp.fpscr.qc);
        try std.testing.expectEqual(packU32(.{ 0x22E8BA39, 0xAE8BA2EC, 0xD174610D, 0x5D1741CE }), qreg.read(&cpu.fp.bank, 2));
    }
}

test "HX6538 MVE silicon parity: vqrdmulh s16/s8 and vrshl/vqrshl s32" {
    // VQRDMULH.S16
    {
        var cpu = newCpu();
        qreg.write(&cpu.fp.bank, 0, packI16(.{ -32768, 32767, -16384, 16384, 1, -1, 3, -3 }));
        qreg.write(&cpu.fp.bank, 1, packI16(.{ -32768, 32767, 16384, 16384, 16384, 16384, 16384, 16384 }));
        try step(&cpu, 0xFF10, 0x4B42);
        try std.testing.expectEqual(@as(u1, 1), cpu.fp.fpscr.qc);
        try std.testing.expectEqual(hexQ("ff7ffe7f00e00020010000000200ffff"), qreg.read(&cpu.fp.bank, 2));
    }
    // VQRDMULH.S8
    {
        var cpu = newCpu();
        qreg.write(&cpu.fp.bank, 0, packI8(.{ -128, 127, -64, 64, 1, -1, 3, -3, -128, 127, 63, -63, 42, -42, 0, -128 }));
        qreg.write(&cpu.fp.bank, 1, packI8(.{ -128, 127, 64, 64, 64, 64, 64, 64, 127, -128, 65, -65, 33, 33, -128, 1 }));
        try step(&cpu, 0xFF00, 0x4B42);
        try std.testing.expectEqual(@as(u1, 1), cpu.fp.fpscr.qc);
        try std.testing.expectEqual(hexQ("7f7ee020010002ff818120200bf500ff"), qreg.read(&cpu.fp.bank, 2));
    }
    // VRSHL.S32 negative shifts (rounding shift right)
    {
        var cpu = newCpu();
        qreg.write(&cpu.fp.bank, 0, packU32(.{ 5, @bitCast(@as(i32, -5)), 6, @bitCast(@as(i32, -6)) }));
        qreg.write(&cpu.fp.bank, 1, packU32(.{ 0xFFFFFFFF, 0xFFFFFFFF, 0xFFFFFFFE, 0xFFFFFFFE }));
        try step(&cpu, 0xEF22, 0x0540);
        try std.testing.expectEqual(packU32(.{ 3, 0xFFFFFFFE, 2, 0xFFFFFFFF }), qreg.read(&cpu.fp.bank, 0));
    }
    // VQRSHL.S32 scalar saturating shift left
    {
        var cpu = newCpu();
        qreg.write(&cpu.fp.bank, 0, packU32(.{ 0x40000001, @bitCast(@as(i32, -0x40000001)), 0x7FFFFFFF, 0x80000000 }));
        cpu.regs.set(3, 2);
        try step(&cpu, 0xEE3B, 0x1EE3);
        try std.testing.expectEqual(@as(u1, 1), cpu.fp.fpscr.qc);
        try std.testing.expectEqual(packU32(.{ 0x7FFFFFFF, 0x80000000, 0x7FFFFFFF, 0x80000000 }), qreg.read(&cpu.fp.bank, 0));
    }
}

test "HX6538 MVE silicon parity: T2 scalar shifts vshl/vrshl/vqshl/vqrshl + predicated QC" {
    // VSHL.S8 q0, r3 (-1)
    {
        var cpu = newCpu();
        qreg.write(&cpu.fp.bank, 0, packI8(.{ -128, -64, -5, -1, 0, 1, 5, 64, 127, -100, 100, -33, 33, -2, 2, -127 }));
        cpu.regs.set(3, 0xFFFFFFFF);
        try step(&cpu, 0xEE31, 0x1E63);
        try std.testing.expectEqual(hexQ("c0e0fdff000002203fce32ef10ff01c0"), qreg.read(&cpu.fp.bank, 0));
    }
    // VRSHL.U16 q0, r3 (-2)
    {
        var cpu = newCpu();
        qreg.write(&cpu.fp.bank, 0, packU16(.{ 0, 1, 3, 5, 100, 32768, 65534, 65535 }));
        cpu.regs.set(3, 0xFFFFFFFE);
        try step(&cpu, 0xFE37, 0x1E63);
        try std.testing.expectEqual(hexQ("00000000010001001900002000400040"), qreg.read(&cpu.fp.bank, 0));
    }
    // VQSHL.U32 q0, r3 (+2)
    {
        var cpu = newCpu();
        qreg.write(&cpu.fp.bank, 0, packU32(.{ 0, 0x3FFFFFFF, 0x40000001, 0xFFFFFFFF }));
        cpu.regs.set(3, 2);
        try step(&cpu, 0xFE39, 0x1EE3);
        try std.testing.expectEqual(@as(u1, 1), cpu.fp.fpscr.qc);
        try std.testing.expectEqual(packU32(.{ 0, 0xFFFFFFFC, 0xFFFFFFFF, 0xFFFFFFFF }), qreg.read(&cpu.fp.bank, 0));
    }
    // VQRSHL.S32 q0, r3 (-1)
    {
        var cpu = newCpu();
        qreg.write(&cpu.fp.bank, 0, packU32(.{ 5, @bitCast(@as(i32, -5)), 0x40000001, 0x80000000 }));
        cpu.regs.set(3, 0xFFFFFFFF);
        try step(&cpu, 0xEE3B, 0x1EE3);
        try std.testing.expectEqual(@as(u1, 0), cpu.fp.fpscr.qc);
        try std.testing.expectEqual(packU32(.{ 3, 0xFFFFFFFE, 0x20000001, 0xC0000000 }), qreg.read(&cpu.fp.bank, 0));
    }
    // Predicated VQRSHLT.S32 q0, r3 (+2, cnt=2): lanes 2 & 3 inactive -> untouched and QC=0
    {
        var cpu = newCpu();
        qreg.write(&cpu.fp.bank, 0, packU32(.{ 5, @bitCast(@as(i32, -5)), 0x40000001, 0x80000000 }));
        cpu.regs.set(3, 2);
        cpu.regs.set(9, 2);
        try step(&cpu, 0xF029, 0xE801); // vctp.32 r9
        try step(&cpu, 0xFE71, 0x0F4D); // vpst
        try step(&cpu, 0xEE3B, 0x1EE3); // vqrshlt.s32 q0, r3
        try std.testing.expectEqual(@as(u1, 0), cpu.fp.fpscr.qc);
        try std.testing.expectEqual(packU32(.{ 0x14, 0xFFFFFFEC, 0x40000001, 0x80000000 }), qreg.read(&cpu.fp.bank, 0));
    }
}

test "HX6538 MVE silicon parity: vpste int8 arith, saturating add/sub, minmax reductions" {
    var cpu = newCpu();
    const a8 = [16]i8{ -128, -100, -50, -1, 0, 1, 50, 100, 127, -128, 127, -64, 64, -33, 33, 120 };
    const b8 = [16]i8{ -10, -50, 60, -128, 127, 127, 90, 50, 10, -1, 1, -80, 80, 100, -100, 15 };
    qreg.write(&cpu.fp.bank, 0, packI8(a8));
    qreg.write(&cpu.fp.bank, 1, packI8(b8));
    cpu.regs.set(9, 9);
    try step(&cpu, 0xF009, 0xE801); // vctp.8 r9
    try step(&cpu, 0xFE71, 0x8F4D); // vpste
    try step(&cpu, 0xEF00, 0x4842); // vaddt.i8 q2, q0, q1
    try step(&cpu, 0xFF00, 0x4842); // vsube.i8 q2, q0, q1
    try std.testing.expectEqual(hexQ("766a0a7f7f808c9689817e10f07b8569"), qreg.read(&cpu.fp.bank, 2));

    try step(&cpu, 0xEF00, 0x6052); // vqadd.s8 q3, q0, q1
    try step(&cpu, 0xEF00, 0x8252); // vqsub.s8 q4, q0, q1
    try step(&cpu, 0xEF00, 0xA642); // vmax.s8 q5, q0, q1
    try step(&cpu, 0xEF00, 0xC652); // vmin.s8 q6, q0, q1
    try std.testing.expectEqual(@as(u1, 1), cpu.fp.fpscr.qc);
    try std.testing.expectEqual(hexQ("80800a807f7f7f7f7f807f807f43bd7f"), qreg.read(&cpu.fp.bank, 3));
    try std.testing.expectEqual(hexQ("8ace927f8182d83275817e10f0807f69"), qreg.read(&cpu.fp.bank, 4));
    try std.testing.expectEqual(hexQ("f6ce3cff7f7f5a647fff7fc050642178"), qreg.read(&cpu.fp.bank, 5));
    try std.testing.expectEqual(hexQ("809cce80000132320a8001b040df9c0f"), qreg.read(&cpu.fp.bank, 6));

    cpu.regs.set(12, 0xFFFFFF80);
    cpu.regs.set(14, 0x0000007F);
    cpu.regs.set(0, 0);
    try step(&cpu, 0xEEE2, 0xCF00); // vmaxv.s8 ip, q0
    try step(&cpu, 0xEEE2, 0xEF80); // vminv.s8 lr, q0
    try step(&cpu, 0xEEE0, 0x0F00); // vmaxav.s8 r0, q0
    try std.testing.expectEqual(@as(u32, 0x0000007F), cpu.regs.get(12));
    try std.testing.expectEqual(@as(u32, 0xFFFFFF80), cpu.regs.get(14));
    try std.testing.expectEqual(@as(u32, 0x00000080), cpu.regs.get(0));
}

test "HX6538 MVE silicon parity: fp16 vadd, vmul, vfma, vmaxnm, vminnm" {
    var cpu = newCpu();
    qreg.write(&cpu.fp.bank, 0, packU16(.{ 0x3E00, 0xC080, 0x0000, 0x8000, 0x0001, 0x7BFF, 0x7C00, 0x7E00 }));
    qreg.write(&cpu.fp.bank, 1, packU16(.{ 0x3C00, 0x3E00, 0x8000, 0x8000, 0x0001, 0x3C00, 0xFC00, 0x3C00 }));
    qreg.write(&cpu.fp.bank, 2, packU16(.{ 0x3800, 0x4000, 0x3C00, 0xBC00, 0x0002, 0x0000, 0x3C00, 0x0000 }));

    try step(&cpu, 0xEF10, 0x6D42); // vadd.f16 q3, q0, q1
    try step(&cpu, 0xFF10, 0x8D52); // vmul.f16 q4, q0, q1
    try step(&cpu, 0xEF10, 0x4C52); // vfma.f16 q2, q0, q1
    try step(&cpu, 0xFF10, 0xAF52); // vmaxnm.f16 q5, q0, q1
    try step(&cpu, 0xFF30, 0xCF52); // vminnm.f16 q6, q0, q1

    try std.testing.expectEqual(hexQ("004100ba000000800200ff7b007e007e"), qreg.read(&cpu.fp.bank, 3));
    try std.testing.expectEqual(hexQ("003ec0c2008000000000ff7b00fc007e"), qreg.read(&cpu.fp.bank, 4));
    try std.testing.expectEqual(hexQ("004080bd003c00bc0200ff7b00fc007e"), qreg.read(&cpu.fp.bank, 2));
    try std.testing.expectEqual(hexQ("003e003e000000800100ff7b007c003c"), qreg.read(&cpu.fp.bank, 5));
    try std.testing.expectEqual(hexQ("003c80c0008000800100003c00fc003c"), qreg.read(&cpu.fp.bank, 6));
}
