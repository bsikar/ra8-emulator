//! The 32-bit literal loads: LDRB, LDRH, LDR, LDRSB and LDRSH with Rn = PC
//! (T1/T2 literal forms, hw1 = 1111100 S U size 1 1111). The address is
//! Align(PC, 4) +/- imm12, where PC reads as the instruction's address plus 4.
//!
//! LDR with Rt = PC branches with interworking, and LDR with Rt = SP loads SP
//! (RA8EMU-132). A byte or halfword form with Rt = PC is PLD or PLI, which
//! ops/preload.zig claims; one with Rt = SP is UNPREDICTABLE and unclaimed.
const std = @import("std");

const alignment = @import("../../../alignment.zig");
const bti = @import("../../../bti.zig");
const Cpu = @import("../../../cpu.zig").Cpu;
const Instr = @import("../../../instr.zig").Instr;
const op = @import("../../../op.zig");

const chip_root = @import("../../../../../root.zig");
const fixture = @import("../../../exception/test_ram.zig");

pub const encodings = struct {
    /// hw1 with S ([8]), U ([7]) and size ([6:5]) masked out: load, Rn = PC.
    pub const mask: u16 = 0xFE1F;
    pub const match: u16 = 0xF81F;
};

pub const group: op.Group = .{ .name = "ldr_literal_wide", .decode = decode };

pub const Form = struct {
    /// Bytes read: 1, 2 or 4.
    size: u3,
    signed: bool,
    rt: u4,
    address: u32,
};

pub fn form(instr: Instr) ?Form {
    if (instr.size != 4 or instr.hw1 & encodings.mask != encodings.match) return null;
    const signed = instr.hw1 & 0x0100 != 0;
    const size: u3 = switch ((instr.hw1 >> 5) & 0x3) {
        0 => 1,
        1 => 2,
        2 => 4,
        else => return null,
    };
    if (signed and size == 4) return null;
    const rt: u4 = @intCast(instr.hw2 >> 12);
    if (rt == 15 and size != 4) return null;
    if (rt == 13 and size != 4) return null;
    const base = (instr.address +% 4) & ~@as(u32, 3);
    const imm: u32 = instr.hw2 & 0x0FFF;
    const add = instr.hw1 & 0x0080 != 0;
    return .{ .size = size, .signed = signed, .rt = rt, .address = if (add) base +% imm else base -% imm };
}

fn decode(instr: Instr) ?op.Exec {
    return if (form(instr) == null) null else load;
}

fn load(cpu: *Cpu, instr: Instr) op.Error!void {
    const f = form(instr).?;
    try alignment.memU(cpu.bus, f.address, f.size);
    const value: u32 = switch (f.size) {
        1 => blk: {
            var b: [1]u8 = undefined;
            try cpu.bus.read(f.address, &b);
            break :blk if (f.signed) @bitCast(@as(i32, @as(i8, @bitCast(b[0])))) else b[0];
        },
        2 => blk: {
            const h = try cpu.bus.readHalf(f.address);
            break :blk if (f.signed) @bitCast(@as(i32, @as(i16, @bitCast(h)))) else h;
        },
        else => try cpu.bus.readWord(f.address),
    };
    if (f.rt == 15) {
        cpu.regs.bxWritePc(value);
        if (cpu.regs.exc_return == null and cpu.regs.fnc_return == null) {
            bti.setForAddress(&cpu.regs, cpu.profile.pacbti);
        }
    } else cpu.regs.set(f.rt, value);
}

const lit = @This();

const test_Instr = chip_root.core.cpu.instr.Instr;

fn wide(address: u32, hw1: u16, hw2: u16) test_Instr {
    return .{ .address = address, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

fn run(ram: *fixture.Ram, instr: test_Instr) !chip_root.core.cpu.cpu.Cpu {
    var cpu = try fixture.boot(ram);
    try lit.group.decode(instr).?(&cpu, instr);
    return cpu;
}

test "ldr.w r9, [pc, #48] at a halfword-aligned address, the ra8_io_swap_demo encoding" {
    var ram: fixture.Ram = .{};
    // At code+2, PC reads code+6, aligned down to code+4; +0x30.
    ram.putWord(fixture.code + 4 + 0x30, 0xDEAD_BEEF);
    const cpu = try run(&ram, wide(fixture.code + 2, 0xF8DF, 0x9030));
    try std.testing.expectEqual(@as(u32, 0xDEAD_BEEF), cpu.regs.get(9));
}

test "U clear subtracts the offset" {
    var ram: fixture.Ram = .{};
    ram.putWord(fixture.code + 4 - 8, 0x1234_5678);
    const cpu = try run(&ram, wide(fixture.code, 0xF85F, 0x1008)); // ldr.w r1, [pc, #-8]
    try std.testing.expectEqual(@as(u32, 0x1234_5678), cpu.regs.get(1));
}

test "byte and halfword forms zero- or sign-extend" {
    var ram: fixture.Ram = .{};
    ram.putHalf(fixture.code + 4 + 0x10, 0x80F0);
    var cpu = try run(&ram, wide(fixture.code, 0xF89F, 0x2010)); // ldrb.w r2
    try std.testing.expectEqual(@as(u32, 0xF0), cpu.regs.get(2));
    cpu = try run(&ram, wide(fixture.code, 0xF99F, 0x2010)); // ldrsb.w r2
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFF0), cpu.regs.get(2));
    cpu = try run(&ram, wide(fixture.code, 0xF8BF, 0x3010)); // ldrh.w r3
    try std.testing.expectEqual(@as(u32, 0x80F0), cpu.regs.get(3));
    cpu = try run(&ram, wide(fixture.code, 0xF9BF, 0x3010)); // ldrsh.w r3
    try std.testing.expectEqual(@as(u32, 0xFFFF_80F0), cpu.regs.get(3));
}

test "ldr.w pc, [pc, #imm] branches with interworking" {
    var ram: fixture.Ram = .{};
    ram.putWord(fixture.code + 4 + 0x20, fixture.handler | 1);
    const cpu = try run(&ram, wide(fixture.code, 0xF8DF, 0xF020));
    try std.testing.expectEqual(fixture.handler, cpu.regs.pc);
}

test "ldr.w sp, [pc, #imm] loads SP; the byte and halfword forms to SP stay unclaimed" {
    var ram: fixture.Ram = .{};
    ram.putWord(fixture.code + 4 + 0x10, 0x2000_1000);
    const cpu = try run(&ram, wide(fixture.code, 0xF8DF, 0xD010));
    try std.testing.expectEqual(@as(u32, 0x2000_1000), cpu.regs.get(13));
    try std.testing.expect(lit.form(wide(0, 0xF89F, 0xD010)) == null); // ldrb sp
    try std.testing.expect(lit.form(wide(0, 0xF8BF, 0xD010)) == null); // ldrh sp
}

test "PLD/PLI literal, other bases and stores stay unclaimed" {
    try std.testing.expect(lit.form(wide(0, 0xF89F, 0xF010)) == null); // pld
    try std.testing.expect(lit.form(wide(0, 0xF99F, 0xF010)) == null); // pli
    try std.testing.expect(lit.form(wide(0, 0xF8D0, 0x1010)) == null); // ldr.w r1, [r0]
    try std.testing.expect(lit.form(wide(0, 0xF8CF, 0x1010)) == null); // str, L clear
    try std.testing.expect(lit.form(wide(0, 0xF95F, 0x1010)) == null); // S with word size
    try std.testing.expect(lit.form(.{ .address = 0, .hw1 = 0xF8DF, .size = 2 }) == null);
}

test "unaligned wide literal loads fault when CCR.UNALIGN_TRP is set" {
    var ram: fixture.Ram = .{};
    ram.putWord(chip_root.core.memmap.scb.ccr, 1 << 3);
    var cpu = try fixture.boot(&ram);
    // ldr.w r0, [pc, #2] at 4-byte aligned fixture.code -> unaligned address.
    const word_unaligned = wide(fixture.code, 0xF8DF, 0x0002);
    try std.testing.expectError(error.Unaligned, lit.group.decode(word_unaligned).?(&cpu, word_unaligned));
    // ldrh.w r0, [pc, #1] -> unaligned halfword address.
    const half_unaligned = wide(fixture.code, 0xF8BF, 0x0001);
    try std.testing.expectError(error.Unaligned, lit.group.decode(half_unaligned).?(&cpu, half_unaligned));
}
