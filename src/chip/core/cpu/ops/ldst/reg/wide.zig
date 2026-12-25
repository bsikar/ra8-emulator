//! Load and store with a shifted register offset, 32-bit (T2): STR/STRH/STRB,
//! LDR/LDRH/LDRB and LDRSB/LDRSH [Rn, Rm, LSL #imm2]. No writeback. An
//! unaligned word or halfword goes through as bytes, the behaviour with
//! CCR.UNALIGN_TRP clear; with it set the core stops (RA8EMU-85).
//!
//! Left unclaimed: Rn = PC (the literal forms), Rm of SP or PC, a store of PC,
//! and Rt of SP or PC on a byte or halfword access (Rt = PC there is PLD, PLI
//! or an unallocated hint). LDR with Rt = PC branches through BXWritePC.
const std = @import("std");

const alignment = @import("../../../alignment.zig");
const bti = @import("../../../bti.zig");
const Cpu = @import("../../../cpu.zig").Cpu;
const Instr = @import("../../../instr.zig").Instr;
const op = @import("../../../op.zig");

const chip_root = @import("../../../../../root.zig");

pub const encodings = struct {
    /// hw1 with Rn ([3:0]) masked out.
    pub const mask: u16 = 0xFFF0;
    pub const strb: u16 = 0xF800;
    pub const ldrb: u16 = 0xF810;
    pub const strh: u16 = 0xF820;
    pub const ldrh: u16 = 0xF830;
    pub const str: u16 = 0xF840;
    pub const ldr: u16 = 0xF850;
    pub const ldrsb: u16 = 0xF910;
    pub const ldrsh: u16 = 0xF930;
    /// hw2[11:6] is zero in the register-offset forms.
    pub const hw2_zero: u16 = 0x0FC0;
};

pub const group: op.Group = .{ .name = "ldst_reg_wide", .decode = decode };

pub const Fields = struct {
    load: bool,
    /// 1, 2 or 4 bytes.
    size: u3,
    signed: bool,
    rn: u4,
    rt: u4,
    rm: u4,
    shift: u5,

    pub fn of(instr: Instr) ?Fields {
        if (instr.size != 4 or instr.hw2 & encodings.hw2_zero != 0) return null;
        const kind = instr.hw1 & encodings.mask;
        const size: u3 = switch (kind) {
            encodings.str, encodings.ldr => 4,
            encodings.strh, encodings.ldrh, encodings.ldrsh => 2,
            encodings.strb, encodings.ldrb, encodings.ldrsb => 1,
            else => return null,
        };
        return .{
            .load = kind & 0x10 != 0,
            .size = size,
            .signed = kind == encodings.ldrsb or kind == encodings.ldrsh,
            .rn = @intCast(instr.hw1 & 0xF),
            .rt = @intCast(instr.hw2 >> 12),
            .rm = @intCast(instr.hw2 & 0xF),
            .shift = @intCast((instr.hw2 >> 4) & 0x3),
        };
    }

    pub fn address(self: Fields, cpu: *const Cpu) u32 {
        return cpu.regs.get(self.rn) +% (cpu.regs.get(self.rm) << self.shift);
    }
};

fn decode(instr: Instr) ?op.Exec {
    const f = Fields.of(instr) orelse return null;
    if (f.rn == 15 or f.rm == 13 or f.rm == 15) return null;
    if (f.size == 4) {
        if (!f.load and f.rt == 15) return null;
    } else if (f.rt == 13 or f.rt == 15) return null;
    return if (f.load) load else store;
}

fn store(cpu: *Cpu, instr: Instr) op.Error!void {
    const f = Fields.of(instr).?;
    const address = f.address(cpu);
    try alignment.memU(cpu.bus, address, f.size);
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, cpu.regs.get(f.rt), .little);
    try cpu.bus.write(address, bytes[0..f.size]);
}

fn load(cpu: *Cpu, instr: Instr) op.Error!void {
    const f = Fields.of(instr).?;
    const address = f.address(cpu);
    try alignment.memU(cpu.bus, address, f.size);
    var bytes = @as([4]u8, @splat(0));
    try cpu.bus.read(address, bytes[0..f.size]);
    var value = std.mem.readInt(u32, &bytes, .little);
    if (f.signed) {
        const top: u5 = @intCast(@as(u6, f.size) * 8 - 1);
        if ((value >> top) & 1 != 0) value |= ~@as(u32, 0) << top;
    }
    if (f.rt == 15) {
        cpu.regs.bxWritePc(value);
        if (cpu.regs.exc_return == null and cpu.regs.fnc_return == null) {
            bti.setForAddress(&cpu.regs, cpu.profile.pacbti);
        }
        return;
    }
    cpu.regs.set(f.rt, value);
}

const test_bus = chip_root.core.cpu.bus;

const test_regs = chip_root.core.cpu.regs;

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const ldst_reg_wide = @This();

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

fn wide(hw1: u16, hw2: u16) chip_root.core.cpu.instr.Instr {
    return .{ .address = 0, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

fn run(cpu: *test_Cpu, hw1: u16, hw2: u16) !void {
    const exec = ldst_reg_wide.group.decode(wide(hw1, hw2)) orelse return error.NotClaimed;
    try exec(cpu, wide(hw1, hw2));
}

test "ldrh.w r0, [r1, r0, lsl #1] is the blink_hal and threadx_blink encoding" {
    var ram: Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view() };
    ram.bytes[6] = 0xCD;
    ram.bytes[7] = 0xAB;
    cpu.regs.low[1] = Ram.base;
    cpu.regs.low[0] = 3;
    try run(&cpu, 0xF831, 0x0010);
    try std.testing.expectEqual(@as(u32, 0xABCD), cpu.regs.low[0]);
}

test "str.w and ldr.w round-trip with lsl #2" {
    var ram: Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.regs.low[1] = Ram.base;
    cpu.regs.low[2] = 4;
    cpu.regs.low[3] = 0x1234_5678;
    try run(&cpu, 0xF841, 0x3022); // str.w r3, [r1, r2, lsl #2]
    try std.testing.expectEqual(@as(u8, 0x78), ram.bytes[16]);
    try run(&cpu, 0xF851, 0x4022); // ldr.w r4, [r1, r2, lsl #2]
    try std.testing.expectEqual(@as(u32, 0x1234_5678), cpu.regs.low[4]);
}

test "strb.w, strh.w and the sign-extending loads" {
    var ram: Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.regs.low[1] = Ram.base;
    cpu.regs.low[2] = 1;
    cpu.regs.low[3] = 0xFFFF_FF80;
    try run(&cpu, 0xF801, 0x3002); // strb.w r3, [r1, r2]
    try run(&cpu, 0xF911, 0x4002); // ldrsb.w r4, [r1, r2]
    try std.testing.expectEqual(@as(u32, 0xFFFF_FF80), cpu.regs.low[4]);
    cpu.regs.low[3] = 0x8001;
    try run(&cpu, 0xF821, 0x3012); // strh.w r3, [r1, r2, lsl #1]
    try run(&cpu, 0xF931, 0x5012); // ldrsh.w r5, [r1, r2, lsl #1]
    try std.testing.expectEqual(@as(u32, 0xFFFF_8001), cpu.regs.low[5]);
    try run(&cpu, 0xF811, 0x6012); // ldrb.w r6, [r1, r2, lsl #1]
    try std.testing.expectEqual(@as(u32, 0x01), cpu.regs.low[6]);
}

test "ldr.w pc branches through BXWritePC" {
    var ram: Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view(), .regs = .{ .xpsr = test_regs.xpsr_bits.thumb } };
    std.mem.writeInt(u32, ram.bytes[8..12], 0x0200_1235, .little);
    cpu.regs.low[1] = Ram.base;
    cpu.regs.low[2] = 2;
    try run(&cpu, 0xF851, 0xF022); // ldr.w pc, [r1, r2, lsl #2]
    try std.testing.expectEqual(@as(u32, 0x0200_1234), cpu.regs.pc);
}

test "literal, sp/pc offsets, a pc store, hints and the immediate forms stay unclaimed" {
    try std.testing.expect(ldst_reg_wide.group.decode(wide(0xF85F, 0x0002)) == null); // Rn = PC
    try std.testing.expect(ldst_reg_wide.group.decode(wide(0xF851, 0x000D)) == null); // Rm = SP
    try std.testing.expect(ldst_reg_wide.group.decode(wide(0xF841, 0xF002)) == null); // str pc
    try std.testing.expect(ldst_reg_wide.group.decode(wide(0xF811, 0xF002)) == null); // PLD
    try std.testing.expect(ldst_reg_wide.group.decode(wide(0xF831, 0xD002)) == null); // ldrh sp
    try std.testing.expect(ldst_reg_wide.group.decode(wide(0xF851, 0x0C04)) == null); // LDR imm8
}
