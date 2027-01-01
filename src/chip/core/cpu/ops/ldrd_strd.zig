//! Load and store doubleword with an immediate offset (LDRD T1, STRD T1):
//! two words at [Rn +/- imm8*4], with P/U/W picking offset, pre-indexed and
//! post-indexed addressing. Rt goes to the lower address and Rt2 to the one
//! above it.
//!
//! Left unclaimed: P=0 W=0 (the exclusive and table-branch space), Rn = PC
//! (the literal LDRD, its own slice; a PC-based STRD is UNPREDICTABLE), SP or
//! PC as Rt or Rt2, LDRD with Rt = Rt2, and writeback with Rn equal to Rt or
//! Rt2. Every access goes through the bus.
const std = @import("std");

const alignment = @import("../alignment.zig");
const Cpu = @import("../cpu.zig").Cpu;
const Instr = @import("../instr.zig").Instr;
const op = @import("../op.zig");
const stack_pointers = @import("../stack_pointers.zig");

const chip_root = @import("../../../root.zig");
const fixture = @import("../exception/test_ram.zig");

pub const encodings = struct {
    /// hw1[15:9] = 0b1110100 with bit 6 set.
    pub const mask: u16 = 0xFE40;
    pub const space: u16 = 0xE840;
    pub const index: u16 = 1 << 8;
    pub const add: u16 = 1 << 7;
    pub const wback: u16 = 1 << 5;
    pub const load: u16 = 1 << 4;
};

pub const group: op.Group = .{ .name = "ldrd_strd", .decode = decode };

pub const Form = struct {
    rt: u4,
    rt2: u4,
    rn: u4,
    load: bool,
    index: bool,
    add: bool,
    wback: bool,
    offset: u32,

    pub fn of(instr: Instr) ?Form {
        if (instr.size != 4 or instr.hw1 & encodings.mask != encodings.space) return null;
        const index = instr.hw1 & encodings.index != 0;
        const wback = instr.hw1 & encodings.wback != 0;
        if (!index and !wback) return null;
        return .{
            .rt = @intCast(instr.hw2 >> 12),
            .rt2 = @intCast((instr.hw2 >> 8) & 0xF),
            .rn = @intCast(instr.hw1 & 0xF),
            .load = instr.hw1 & encodings.load != 0,
            .index = index,
            .add = instr.hw1 & encodings.add != 0,
            .wback = wback,
            .offset = @as(u32, instr.hw2 & 0xFF) << 2,
        };
    }

    /// Whether the register choices are architecturally defined.
    pub fn allowed(self: Form) bool {
        if (self.rn == 15) return false;
        if (spOrPc(self.rt) or spOrPc(self.rt2)) return false;
        if (self.load and self.rt == self.rt2) return false;
        if (self.wback and (self.rn == self.rt or self.rn == self.rt2)) return false;
        return true;
    }
};

fn spOrPc(n: u4) bool {
    return n == 13 or n == 15;
}

fn decode(instr: Instr) ?op.Exec {
    const form = Form.of(instr) orelse return null;
    if (!form.allowed()) return null;
    return if (form.load) ldrd else strd;
}

fn addresses(cpu: *const Cpu, form: Form) struct { access: u32, after: u32 } {
    const base = cpu.regs.get(form.rn);
    const after = if (form.add) base +% form.offset else base -% form.offset;
    return .{ .access = if (form.index) after else base, .after = after };
}

fn ldrd(cpu: *Cpu, instr: Instr) op.Error!void {
    const form = Form.of(instr).?;
    const at = addresses(cpu, form);
    try alignment.memA(at.access, 4);
    if (form.wback and form.rn == 13 and !form.add and cpu.regs.spUnderflows(form.offset) and
        !stack_pointers.limitIgnored(cpu, null))
    {
        return error.StackOverflow;
    }
    const low = try cpu.bus.readWord(at.access);
    const high = try cpu.bus.readWord(at.access +% 4);
    cpu.regs.set(form.rt, low);
    cpu.regs.set(form.rt2, high);
    if (form.wback) cpu.regs.set(form.rn, at.after);
}

fn strd(cpu: *Cpu, instr: Instr) op.Error!void {
    const form = Form.of(instr).?;
    const at = addresses(cpu, form);
    try alignment.memA(at.access, 4);
    if (form.wback and form.rn == 13 and !form.add and cpu.regs.spUnderflows(form.offset) and
        !stack_pointers.limitIgnored(cpu, null))
    {
        return error.StackOverflow;
    }
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(u32, bytes[0..4], cpu.regs.get(form.rt), .little);
    std.mem.writeInt(u32, bytes[4..8], cpu.regs.get(form.rt2), .little);
    try cpu.bus.write(at.access, bytes[0..4]);
    try cpu.bus.write(at.access +% 4, bytes[4..8]);
    if (form.wback) cpu.regs.set(form.rn, at.after);
}

const test_bus = chip_root.core.cpu.bus;

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const ldrd_strd = @This();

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

fn run(cpu: *test_Cpu, hw1: u16, hw2: u16) !void {
    const instr: chip_root.core.cpu.instr.Instr = .{ .address = 0, .hw1 = hw1, .hw2 = hw2, .size = 4 };
    const exec = ldrd_strd.group.decode(instr) orelse return error.NotClaimed;
    try exec(cpu, instr);
}

fn claimed(hw1: u16, hw2: u16) bool {
    const instr: chip_root.core.cpu.instr.Instr = .{ .address = 0, .hw1 = hw1, .hw2 = hw2, .size = 4 };
    return ldrd_strd.group.decode(instr) != null;
}

fn word(ram: *Ram, offset: usize) u32 {
    return std.mem.readInt(u32, ram.bytes[offset..][0..4], .little);
}

test "strd r0, r1, [r4, #4] is the blink_hal encoding and keeps Rn" {
    var ram: Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.regs.low[4] = Ram.base + 8;
    cpu.regs.low[0] = 0x1111_1111;
    cpu.regs.low[1] = 0x2222_2222;
    try run(&cpu, 0xE9C4, 0x0101);
    try std.testing.expectEqual(@as(u32, 0x1111_1111), word(&ram, 12));
    try std.testing.expectEqual(@as(u32, 0x2222_2222), word(&ram, 16));
    try std.testing.expectEqual(Ram.base + 8, cpu.regs.low[4]);
}

test "ldrd r2, r3, [r5], #8 loads then writes the base back" {
    var ram: Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view() };
    std.mem.writeInt(u32, ram.bytes[0..4], 0xAAAA_0001, .little);
    std.mem.writeInt(u32, ram.bytes[4..8], 0xBBBB_0002, .little);
    cpu.regs.low[5] = Ram.base;
    try run(&cpu, 0xE8F5, 0x2302);
    try std.testing.expectEqual(@as(u32, 0xAAAA_0001), cpu.regs.low[2]);
    try std.testing.expectEqual(@as(u32, 0xBBBB_0002), cpu.regs.low[3]);
    try std.testing.expectEqual(Ram.base + 8, cpu.regs.low[5]);
}

test "strd r0, r1, [r6, #-8]! pre-indexes downward" {
    var ram: Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.regs.low[6] = Ram.base + 16;
    cpu.regs.low[0] = 7;
    cpu.regs.low[1] = 9;
    try run(&cpu, 0xE966, 0x0102);
    try std.testing.expectEqual(@as(u32, 7), word(&ram, 8));
    try std.testing.expectEqual(@as(u32, 9), word(&ram, 12));
    try std.testing.expectEqual(Ram.base + 8, cpu.regs.low[6]);
}

test "unpredictable and neighbouring encodings stay unclaimed" {
    try std.testing.expect(!claimed(0xE845, 0x0100)); // P=0 W=0: exclusive space
    try std.testing.expect(!claimed(0xE9DF, 0x0101)); // literal LDRD
    try std.testing.expect(!claimed(0xE9D4, 0x0001)); // LDRD Rt = Rt2
    try std.testing.expect(!claimed(0xE9C4, 0xD101)); // SP as Rt
    try std.testing.expect(!claimed(0xE9E4, 0x4101)); // writeback with Rn = Rt
}

test "ldrd and strd succeed at both 8-byte and 4-byte aligned addresses" {
    const ccr_values = [_]u32{ 0, 1 << 3 };
    const offsets = [_]u32{ 0x200, 0x204 };
    for (ccr_values) |ccr_val| {
        for (offsets) |off| {
            var ram: fixture.Ram = .{};
            ram.putWord(alignment.ccr, ccr_val);
            var cpu = try fixture.boot(&ram);
            const addr = fixture.base + off;
            cpu.regs.low[4] = addr;
            cpu.regs.low[0] = 0xDEAD_BEEF ^ off;
            cpu.regs.low[1] = 0xCAFE_BABE ^ ccr_val;
            try run(&cpu, 0xE9C4, 0x0100); // strd r0, r1, [r4, #0]
            try std.testing.expectEqual(cpu.regs.low[0], ram.word(addr));
            try std.testing.expectEqual(cpu.regs.low[1], ram.word(addr + 4));
            cpu.regs.low[2] = 0;
            cpu.regs.low[3] = 0;
            try run(&cpu, 0xE9D4, 0x2300); // ldrd r2, r3, [r4, #0]
            try std.testing.expectEqual(cpu.regs.low[0], cpu.regs.low[2]);
            try std.testing.expectEqual(cpu.regs.low[1], cpu.regs.low[3]);
        }
    }
}

test "ldrd and strd raise Unaligned on non-word addresses regardless of CCR.UNALIGN_TRP" {
    const ccr_values = [_]u32{ 0, 1 << 3 };
    const bad_offsets = [_]u32{ 1, 2, 3, 5, 6, 7 };
    for (ccr_values) |ccr_val| {
        var ram: fixture.Ram = .{};
        ram.putWord(alignment.ccr, ccr_val);
        var cpu = try fixture.boot(&ram);
        for (bad_offsets) |off| {
            cpu.regs.low[4] = fixture.base + 0x200 + off;
            try std.testing.expectError(error.Unaligned, run(&cpu, 0xE9D4, 0x2300));
            try std.testing.expectError(error.Unaligned, run(&cpu, 0xE9C4, 0x0100));
        }
    }
}

test "ldrd with SP decrement writeback faults StackOverflow across MSPLIM" {
    var ram: Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.regs.msp = Ram.base + 16;
    cpu.regs.msplim = Ram.base + 12;
    // ldrd r0, r1, [sp, #-8]! -> hw1 0xE97D, hw2 0x0102
    try std.testing.expectError(error.StackOverflow, run(&cpu, 0xE97D, 0x0102));
    try std.testing.expectEqual(Ram.base + 16, cpu.regs.msp);
}

test "CCR.STKOFHFNMIGN suppresses StackOverflow on ldrd/strd under FAULTMASK" {
    const CcrRam = struct {
        ram: Ram = .{},
        ccr: u32 = stack_pointers.ccr_stkofhfnmign,
        fn view(self: *@This()) test_bus.Bus {
            return .{ .ctx = self, .vtable = &.{ .read = read, .write = write } };
        }
        fn read(ctx: *anyopaque, address: u32, into: []u8) test_bus.Error!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (address == chip_root.core.memmap.scb.ccr and into.len == 4) {
                std.mem.writeInt(u32, into[0..4], self.ccr, .little);
                return;
            }
            return Ram.read(&self.ram, address, into);
        }
        fn write(ctx: *anyopaque, address: u32, bytes: []const u8) test_bus.Error!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return Ram.write(&self.ram, address, bytes);
        }
    };
    var mem: CcrRam = .{};
    var cpu: test_Cpu = .{ .bus = mem.view() };
    cpu.regs.msp = Ram.base + 16;
    cpu.regs.msplim = Ram.base + 12;
    cpu.regs.faultmask = 1;
    // strd r0, r1, [sp, #-8]! -> hw1 0xE96D, hw2 0x0102
    try run(&cpu, 0xE96D, 0x0102);
    try std.testing.expectEqual(Ram.base + 8, cpu.regs.msp);
    cpu.regs.msp = Ram.base + 16;
    // ldrd r0, r1, [sp, #-8]! -> hw1 0xE97D, hw2 0x0102
    try run(&cpu, 0xE97D, 0x0102);
    try std.testing.expectEqual(Ram.base + 8, cpu.regs.msp);
}
