//! Load and store with an immediate offset, 32-bit. The imm12 forms add a
//! positive offset with no writeback (STR T3, STRB T2, STRH T2, LDR T3,
//! LDRB T2, LDRH T2, LDRSB T1, LDRSH T1); the imm8 forms take P/U/W for the
//! offset, pre-indexed and post-indexed addressing (STR T4, STRB T3,
//! STRH T3, LDR T4, LDRB T3, LDRH T3, LDRSB T2, LDRSH T2).
//!
//! The imm8 encoding with P=1 U=1 W=0 is the unprivileged family LDRT,
//! LDRBT, LDRHT, LDRSBT, LDRSHT, STRT, STRBT and STRHT (RA8EMU-133): a
//! positive offset, no writeback, and `Form.unprivileged` set: the MPU
//! checks the access as unprivileged from any mode (RA8EMU-370).
//!
//! Left unclaimed for their own slices or as UNPREDICTABLE: Rn = PC (the
//! literal forms), the register-offset forms, byte and halfword loads to the
//! PC (PLD/PLI), a store of the PC, SP as a byte or halfword Rt, SP or PC as
//! an unprivileged Rt, and writeback with Rn = Rt.
//! An unaligned word or halfword goes through as bytes, the behaviour with
//! CCR.UNALIGN_TRP clear; with it set the core stops (RA8EMU-85).
const std = @import("std");

const alignment = @import("../../alignment.zig");
const bti = @import("../../bti.zig");
const Cpu = @import("../../cpu.zig").Cpu;
const Instr = @import("../../instr.zig").Instr;
const op = @import("../../op.zig");

const chip_root = @import("../../../../root.zig");

pub const encodings = struct {
    /// hw1[15:9] = 0b1111100 for the whole single-register load/store space.
    pub const mask: u16 = 0xFE00;
    pub const space: u16 = 0xF800;
    pub const signed: u16 = 1 << 8;
    pub const imm12: u16 = 1 << 7;
    pub const load: u16 = 1 << 4;
    /// hw2[11] set marks an imm8 form; clear is the register-offset space.
    pub const imm8: u16 = 1 << 11;
};

pub const group: op.Group = .{ .name = "ldst_wide", .decode = decode };

/// What one encoding moves and how it addresses memory.
pub const Form = struct {
    rt: u4,
    rn: u4,
    /// 1, 2 or 4 bytes.
    size: u3,
    load: bool,
    /// Sign-extend a byte or halfword load.
    signed: bool,
    offset: u32,
    add: bool,
    /// Address with the offset applied (P); false is post-indexed.
    index: bool,
    writeback: bool,
    /// LDRT/STRT family: the access is checked as unprivileged.
    unprivileged: bool = false,
};

/// The form of an encoding this group claims, or null.
pub fn form(instr: Instr) ?Form {
    if (instr.size != 4 or instr.hw1 & encodings.mask != encodings.space) return null;
    const hw1 = instr.hw1;
    const size: u3 = switch ((hw1 >> 5) & 3) {
        0 => 1,
        1 => 2,
        2 => 4,
        else => return null,
    };
    var f: Form = .{
        .rt = @intCast(instr.hw2 >> 12),
        .rn = @intCast(hw1 & 0xF),
        .size = size,
        .load = hw1 & encodings.load != 0,
        .signed = hw1 & encodings.signed != 0,
        .offset = instr.hw2 & 0xFFF,
        .add = true,
        .index = true,
        .writeback = false,
    };
    if (hw1 & encodings.imm12 == 0 and !addressing(&f, instr.hw2)) return null;
    return if (allowed(f)) f else null;
}

/// Fill in the imm8 P/U/W addressing; false when it is not one this group
/// runs (the register-offset space, or P=0 W=0). P=1 U=1 W=0 is LDRT/STRT.
fn addressing(f: *Form, hw2: u16) bool {
    if (hw2 & encodings.imm8 == 0) return false;
    const p = hw2 & (1 << 10) != 0;
    const u = hw2 & (1 << 9) != 0;
    const w = hw2 & (1 << 8) != 0;
    if (!p and !w) return false;
    f.offset = hw2 & 0xFF;
    f.add = u;
    f.index = p;
    f.writeback = w;
    f.unprivileged = p and u and !w;
    return true;
}

/// The register and opcode choices the Arm ARM leaves defined.
fn allowed(f: Form) bool {
    if (f.rn == 15) return false;
    if (f.unprivileged and (f.rt == 13 or f.rt == 15)) return false;
    if (f.signed and (!f.load or f.size == 4)) return false;
    const word_load = f.load and f.size == 4;
    if (f.rt == 15 and !word_load) return false;
    if (f.rt == 13 and f.size != 4) return false;
    if (f.writeback and f.rn == f.rt) return false;
    return true;
}

fn decode(instr: Instr) ?op.Exec {
    return if (form(instr) != null) run else null;
}

fn run(cpu: *Cpu, instr: Instr) op.Error!void {
    const f = form(instr).?;
    const base = cpu.regs.get(f.rn);
    const offset_address = if (f.add) base +% f.offset else base -% f.offset;
    const address = if (f.index) offset_address else base;
    const kept: ?bool = if (!f.unprivileged) null else if (cpu.mpu) |m| m.lower() else null;
    defer if (kept) |was| {
        cpu.mpu.?.privileged = was;
    };
    try alignment.memU(cpu.bus, address, f.size);
    if (f.writeback and f.rn == 13 and !f.add and cpu.regs.spUnderflows(f.offset)) {
        return error.StackOverflow;
    }
    if (!f.load) return storeValue(cpu, address, offset_address, f);
    const value = try loadValue(cpu, address, f);
    if (f.writeback) cpu.regs.set(f.rn, offset_address);
    if (f.rt == 15) {
        cpu.regs.bxWritePc(value);
        if ((f.rn != 13 or !f.writeback) and cpu.regs.exc_return == null and cpu.regs.fnc_return == null) {
            bti.setForAddress(&cpu.regs, cpu.profile.pacbti);
        }
    } else cpu.regs.set(f.rt, value);
}

fn storeValue(cpu: *Cpu, address: u32, offset_address: u32, f: Form) op.Error!void {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, cpu.regs.get(f.rt), .little);
    try cpu.bus.write(address, bytes[0..f.size]);
    if (f.writeback) cpu.regs.set(f.rn, offset_address);
}

fn loadValue(cpu: *Cpu, address: u32, f: Form) op.Error!u32 {
    var bytes = @as([4]u8, @splat(0));
    try cpu.bus.read(address, bytes[0..f.size]);
    const raw = std.mem.readInt(u32, &bytes, .little);
    if (!f.signed) return raw;
    return switch (f.size) {
        1 => @bitCast(@as(i32, @as(i8, @bitCast(@as(u8, @truncate(raw)))))),
        else => @bitCast(@as(i32, @as(i16, @bitCast(@as(u16, @truncate(raw)))))),
    };
}

const test_bus = chip_root.core.cpu.bus;

const test_regs = chip_root.core.cpu.regs;

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Instr = chip_root.core.cpu.instr.Instr;

const ldst_wide = @This();

/// 64 bytes of RAM at 0x2000_0000.
const Ram = struct {
    const base: u32 = 0x2000_0000;
    bytes: [64]u8 = @splat(0),

    fn view(self: *Ram) test_bus.Bus {
        return .{ .ctx = self, .vtable = &.{ .read = read, .write = write } };
    }

    fn slot(self: *Ram, address: u32, len: usize) test_bus.Error![]u8 {
        if (address < base or address - base + len > self.bytes.len) return test_bus.Error.Unmapped;
        return self.bytes[address - base ..][0..len];
    }

    fn read(ctx: *anyopaque, address: u32, into: []u8) test_bus.Error!void {
        const self: *Ram = @ptrCast(@alignCast(ctx));
        @memcpy(into, try self.slot(address, into.len));
    }

    fn write(ctx: *anyopaque, address: u32, from: []const u8) test_bus.Error!void {
        const self: *Ram = @ptrCast(@alignCast(ctx));
        @memcpy(try self.slot(address, from.len), from);
    }
};

fn test_instr(hw1: u16, hw2: u16) test_Instr {
    return .{ .address = 0, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

fn test_run(cpu: *test_Cpu, hw1: u16, hw2: u16) !void {
    const exec = ldst_wide.group.decode(test_instr(hw1, hw2)) orelse return error.NotClaimed;
    try exec(cpu, test_instr(hw1, hw2));
}

fn word(ram: *Ram, offset: usize) u32 {
    return std.mem.readInt(u32, ram.bytes[offset..][0..4], .little);
}

test "str.w and ldr.w with imm12 add the offset and leave Rn alone" {
    var ram: Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.regs.low[7] = Ram.base;
    cpu.regs.low[3] = 0xCAFE_F00D;
    try test_run(&cpu, 0xF8C7, 0x300C); // str.w r3, [r7, #12]
    try std.testing.expectEqual(@as(u32, 0xCAFE_F00D), word(&ram, 12));
    try test_run(&cpu, 0xF8D7, 0x000C); // ldr.w r0, [r7, #12]
    try std.testing.expectEqual(@as(u32, 0xCAFE_F00D), cpu.regs.low[0]);
    try std.testing.expectEqual(Ram.base, cpu.regs.low[7]);
}

test "ldr r7, [sp], #4 loads from SP then moves it up, a wide pop" {
    var ram: Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.regs.msp = Ram.base + 16;
    std.mem.writeInt(u32, ram.bytes[16..20], 0x1234_5678, .little);
    try test_run(&cpu, 0xF85D, 0x7B04);
    try std.testing.expectEqual(@as(u32, 0x1234_5678), cpu.regs.low[7]);
    try std.testing.expectEqual(Ram.base + 20, cpu.regs.msp);
}

test "str r0, [sp, #-4]! moves SP down first, a wide push" {
    var ram: Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.regs.msp = Ram.base + 32;
    cpu.regs.low[0] = 0xA5A5_0001;
    try test_run(&cpu, 0xF84D, 0x0D04);
    try std.testing.expectEqual(Ram.base + 28, cpu.regs.msp);
    try std.testing.expectEqual(@as(u32, 0xA5A5_0001), word(&ram, 28));
}

test "a negative imm8 offset without writeback leaves Rn alone" {
    var ram: Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.regs.low[1] = Ram.base + 24;
    std.mem.writeInt(u32, ram.bytes[16..20], 0x0BAD_CAFE, .little);
    try test_run(&cpu, 0xF851, 0x0C08); // ldr r0, [r1, #-8]
    try std.testing.expectEqual(@as(u32, 0x0BAD_CAFE), cpu.regs.low[0]);
    try std.testing.expectEqual(Ram.base + 24, cpu.regs.low[1]);
}

test "byte and halfword stores write their width, signed loads extend" {
    var ram: Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.regs.low[1] = Ram.base;
    cpu.regs.low[2] = 0xFFFF_8081;
    try test_run(&cpu, 0xF881, 0x2003); // strb.w r2, [r1, #3]
    try test_run(&cpu, 0xF8A1, 0x2004); // strh.w r2, [r1, #4]
    try std.testing.expectEqualSlices(u8, &.{ 0x00, 0x81, 0x81, 0x80, 0x00 }, ram.bytes[2..7]);
    try test_run(&cpu, 0xF891, 0x3003); // ldrb.w r3, [r1, #3]
    try std.testing.expectEqual(@as(u32, 0x81), cpu.regs.low[3]);
    try test_run(&cpu, 0xF8B1, 0x3004); // ldrh.w r3, [r1, #4]
    try std.testing.expectEqual(@as(u32, 0x8081), cpu.regs.low[3]);
    try test_run(&cpu, 0xF991, 0x3003); // ldrsb.w r3, [r1, #3]
    try std.testing.expectEqual(@as(u32, 0xFFFF_FF81), cpu.regs.low[3]);
    try test_run(&cpu, 0xF9B1, 0x3004); // ldrsh.w r3, [r1, #4]
    try std.testing.expectEqual(@as(u32, 0xFFFF_8081), cpu.regs.low[3]);
}

test "ldr.w pc writes the PC the BX way" {
    var ram: Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.regs.low[1] = Ram.base;
    std.mem.writeInt(u32, ram.bytes[0..4], 0x0200_1235, .little);
    try test_run(&cpu, 0xF8D1, 0xF000);
    try std.testing.expectEqual(@as(u32, 0x0200_1234), cpu.regs.pc);
    try std.testing.expect(cpu.regs.xpsr & test_regs.xpsr_bits.thumb != 0);
}

test "an unmapped address is a bus error and writes nothing back" {
    var ram: Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.regs.low[1] = 0x1000_0000;
    try std.testing.expectError(test_bus.Error.Unmapped, test_run(&cpu, 0xF851, 0x0B04));
    try std.testing.expectEqual(@as(u32, 0x1000_0000), cpu.regs.low[1]);
}

test "the LDRT/STRT family: positive imm8, no writeback, marked unprivileged" {
    var ram: Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.regs.low[1] = Ram.base;
    cpu.regs.low[2] = 0x8899_F0E1;
    try test_run(&cpu, 0xF841, 0x2E08); // strt r2, [r1, #8]
    try std.testing.expectEqual(@as(u32, 0x8899_F0E1), word(&ram, 8));
    try test_run(&cpu, 0xF801, 0x2E10); // strbt r2, [r1, #16]
    try test_run(&cpu, 0xF821, 0x2E14); // strht r2, [r1, #20]
    try std.testing.expectEqual(@as(u32, 0xE1), word(&ram, 16));
    try std.testing.expectEqual(@as(u32, 0xF0E1), word(&ram, 20));
    const loads = [_][3]u32{
        .{ 0xF851, 0x0E08, 0x8899_F0E1 }, // ldrt r0, [r1, #8]
        .{ 0xF811, 0x0E08, 0xE1 }, // ldrbt
        .{ 0xF911, 0x0E08, 0xFFFF_FFE1 }, // ldrsbt
        .{ 0xF831, 0x0E08, 0xF0E1 }, // ldrht
        .{ 0xF931, 0x0E08, 0xFFFF_F0E1 }, // ldrsht
    };
    for (loads) |l| {
        try test_run(&cpu, @intCast(l[0]), @intCast(l[1]));
        try std.testing.expectEqual(l[2], cpu.regs.low[0]);
        const f = ldst_wide.form(test_instr(@intCast(l[0]), @intCast(l[1]))).?;
        try std.testing.expect(f.unprivileged and !f.writeback and f.index and f.add);
    }
    try std.testing.expectEqual(Ram.base, cpu.regs.low[1]);
    try std.testing.expect(!ldst_wide.form(test_instr(0xF851, 0x0C04)).?.unprivileged); // ldr r0, [r1, #-4]
}

test "leaves literal, register and UNPREDICTABLE forms alone" {
    const unclaimed = [_][2]u16{
        .{ 0xF8DF, 0x0004 }, // ldr.w r0, [pc, #4]
        .{ 0xF851, 0xDE04 }, // ldrt sp, [r1, #4]
        .{ 0xF851, 0xFE04 }, // ldrt pc, [r1, #4]
        .{ 0xF851, 0x0804 }, // P=0 W=0
        .{ 0xF851, 0x0002 }, // ldr.w r0, [r1, r2]
        .{ 0xF851, 0x1B04 }, // ldr r1, [r1], #4
        .{ 0xF891, 0xF001 }, // pld [r1, #1]
        .{ 0xF8C1, 0xF000 }, // str.w pc, [r1]
        .{ 0xF881, 0xD000 }, // strb.w sp, [r1]
        .{ 0xF8E1, 0x0000 }, // size 0b11
        .{ 0xF9D1, 0x0000 }, // signed word
        .{ 0xF981, 0x0000 }, // signed store
    };
    for (unclaimed) |e| {
        try std.testing.expect(ldst_wide.group.decode(test_instr(e[0], e[1])) == null);
    }
    const narrow: test_Instr = .{ .address = 0, .hw1 = 0x6808, .size = 2 };
    try std.testing.expect(ldst_wide.group.decode(narrow) == null);
}

test "ldr with SP decrement writeback faults StackOverflow across MSPLIM" {
    var ram: Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.regs.msp = Ram.base + 16;
    cpu.regs.msplim = Ram.base + 12;
    // ldr r0, [sp, #-8]! -> hw1 0xF85D, hw2 0x0D08
    try std.testing.expectError(error.StackOverflow, test_run(&cpu, 0xF85D, 0x0D08));
    try std.testing.expectEqual(Ram.base + 16, cpu.regs.msp);
}
