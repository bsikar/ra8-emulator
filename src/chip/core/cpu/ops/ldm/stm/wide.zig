//! Load and store multiple, 32-bit: STM (IA) T2, LDM (IA) T2, STMDB T1 and
//! LDMDB T1, with PUSH.W (STMDB SP!) and POP.W (LDMIA SP!) as their aliases.
//!
//! Registers go lowest-numbered at the lowest address. A load of the PC
//! writes it with BXWritePC, after the other registers. Left unclaimed as
//! UNPREDICTABLE: Rn = PC, fewer than two registers, SP in the list, the PC
//! in a store list, P and M both set on a load, and writeback with Rn in the
//! list. Every access goes through the bus.
const std = @import("std");

const alignment = @import("../../../alignment.zig");
const bti = @import("../../../bti.zig");
const Cpu = @import("../../../cpu.zig").Cpu;
const Instr = @import("../../../instr.zig").Instr;
const op = @import("../../../op.zig");
const stack_pointers = @import("../../../stack_pointers.zig");

const chip_root = @import("../../../../../root.zig");

pub const encodings = struct {
    /// hw1 with W and Rn masked out.
    pub const mask: u16 = 0xFFD0;
    const stm_ia: u16 = 0xE880;
    const ldm_ia: u16 = 0xE890;
    const stm_db: u16 = 0xE900;
    const ldm_db: u16 = 0xE910;
    pub const wback: u16 = 1 << 5;
};

pub const group: op.Group = .{ .name = "ldm_stm_wide", .decode = decode };

pub const Form = struct {
    rn: u4,
    list: u16,
    load: bool,
    /// Decrement before rather than increment after.
    before: bool,
    wback: bool,

    pub fn of(instr: Instr) ?Form {
        if (instr.size != 4) return null;
        const kind = instr.hw1 & encodings.mask;
        const load = kind == encodings.ldm_ia or kind == encodings.ldm_db;
        const before = kind == encodings.stm_db or kind == encodings.ldm_db;
        if (!load and !before and kind != encodings.stm_ia) return null;
        return .{
            .rn = @intCast(instr.hw1 & 0xF),
            .list = instr.hw2,
            .load = load,
            .before = before,
            .wback = instr.hw1 & encodings.wback != 0,
        };
    }

    /// Whether the register choices are architecturally defined.
    pub fn allowed(self: Form) bool {
        const sp: u16 = 1 << 13;
        const pc: u16 = 1 << 15;
        const lr: u16 = 1 << 14;
        if (self.rn == 15 or @popCount(self.list) < 2 or self.list & sp != 0) return false;
        if (!self.load and self.list & pc != 0) return false;
        if (self.load and self.list & (pc | lr) == pc | lr) return false;
        const rn_bit = @as(u16, 1) << self.rn;
        return !(self.wback and self.list & rn_bit != 0);
    }

    fn bytes(self: Form) u32 {
        return @as(u32, @popCount(self.list)) * 4;
    }
};

fn decode(instr: Instr) ?op.Exec {
    const form = Form.of(instr) orelse return null;
    if (!form.allowed()) return null;
    return if (form.load) ldm else stm;
}

/// The lowest address touched and the base after writeback.
fn span(cpu: *const Cpu, form: Form) struct { start: u32, after: u32 } {
    const base = cpu.regs.get(form.rn);
    if (form.before) {
        const start = base -% form.bytes();
        return .{ .start = start, .after = start };
    }
    return .{ .start = base, .after = base +% form.bytes() };
}

fn stm(cpu: *Cpu, instr: Instr) op.Error!void {
    const form = Form.of(instr).?;
    const at = span(cpu, form);
    try alignment.memA(at.start, 4);
    if (form.wback and form.before and form.rn == 13 and cpu.regs.spUnderflows(form.bytes()) and
        !stack_pointers.limitIgnored(cpu, null))
    {
        return error.StackOverflow;
    }
    var address = at.start;
    for (0..16) |i| {
        if (form.list & (@as(u16, 1) << @intCast(i)) == 0) continue;
        var bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &bytes, cpu.regs.get(@intCast(i)), .little);
        try cpu.bus.write(address, &bytes);
        address +%= 4;
    }
    if (form.wback) cpu.regs.set(form.rn, at.after);
}

fn ldm(cpu: *Cpu, instr: Instr) op.Error!void {
    const form = Form.of(instr).?;
    const at = span(cpu, form);
    try alignment.memA(at.start, 4);
    var values: [16]u32 = undefined;
    var address = at.start;
    for (0..16) |i| {
        if (form.list & (@as(u16, 1) << @intCast(i)) == 0) continue;
        values[i] = try cpu.bus.readWord(address);
        address +%= 4;
    }
    if (form.wback) cpu.regs.set(form.rn, at.after);
    for (0..15) |i| {
        if (form.list & (@as(u16, 1) << @intCast(i)) != 0) cpu.regs.set(@intCast(i), values[i]);
    }
    if (form.list & (1 << 15) != 0) {
        cpu.regs.bxWritePc(values[15]);
        if (form.rn != 13 and cpu.regs.exc_return == null and cpu.regs.fnc_return == null) {
            bti.setForAddress(&cpu.regs, cpu.profile.pacbti);
        }
    }
}

const test_bus = chip_root.core.cpu.bus;

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const ldm_stm_wide = @This();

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

fn test_instr(hw1: u16, hw2: u16) chip_root.core.cpu.instr.Instr {
    return .{ .address = 0, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

fn run(cpu: *test_Cpu, hw1: u16, hw2: u16) !void {
    const exec = ldm_stm_wide.group.decode(test_instr(hw1, hw2)) orelse return error.NotClaimed;
    try exec(cpu, test_instr(hw1, hw2));
}

fn claimed(hw1: u16, hw2: u16) bool {
    return ldm_stm_wide.group.decode(test_instr(hw1, hw2)) != null;
}

fn word(ram: *Ram, offset: usize) u32 {
    return std.mem.readInt(u32, ram.bytes[offset..][0..4], .little);
}

test "push.w {r4-r9, lr} is the blink_hal encoding and stacks lowest first" {
    var ram: Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.regs.setSp(Ram.base + 64);
    for (4..10) |i| {
        cpu.regs.set(@intCast(i), @intCast(0x40 + i));
    }
    cpu.regs.set(14, 0x0800_1235);
    try run(&cpu, 0xE92D, 0x43F0);
    try std.testing.expectEqual(Ram.base + 64 - 28, cpu.regs.sp());
    try std.testing.expectEqual(@as(u32, 0x44), word(&ram, 36));
    try std.testing.expectEqual(@as(u32, 0x49), word(&ram, 56));
    try std.testing.expectEqual(@as(u32, 0x0800_1235), word(&ram, 60));
}

test "pop.w {r4, r5, pc} restores the registers and branches with BXWritePC" {
    var ram: Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view() };
    std.mem.writeInt(u32, ram.bytes[0..4], 0x1111, .little);
    std.mem.writeInt(u32, ram.bytes[4..8], 0x2222, .little);
    std.mem.writeInt(u32, ram.bytes[8..12], 0x0800_0101, .little);
    cpu.regs.setSp(Ram.base);
    try run(&cpu, 0xE8BD, 0x8030);
    try std.testing.expectEqual(@as(u32, 0x1111), cpu.regs.get(4));
    try std.testing.expectEqual(@as(u32, 0x2222), cpu.regs.get(5));
    try std.testing.expectEqual(@as(u32, 0x0800_0100), cpu.regs.pc);
    try std.testing.expectEqual(Ram.base + 12, cpu.regs.sp());
}

test "stmia.w without writeback and ldmdb.w with writeback" {
    var ram: Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.regs.set(0, Ram.base + 8);
    cpu.regs.set(1, 0xA);
    cpu.regs.set(2, 0xB);
    try run(&cpu, 0xE880, 0x0006); // stm.w r0, {r1, r2}
    try std.testing.expectEqual(@as(u32, 0xA), word(&ram, 8));
    try std.testing.expectEqual(@as(u32, 0xB), word(&ram, 12));
    try std.testing.expectEqual(Ram.base + 8, cpu.regs.get(0));
    cpu.regs.set(3, Ram.base + 16);
    try run(&cpu, 0xE933, 0x0060); // ldmdb r3!, {r5, r6}
    try std.testing.expectEqual(@as(u32, 0xA), cpu.regs.get(5));
    try std.testing.expectEqual(@as(u32, 0xB), cpu.regs.get(6));
    try std.testing.expectEqual(Ram.base + 8, cpu.regs.get(3));
}

test "unpredictable lists stay unclaimed" {
    try std.testing.expect(!claimed(0xE92D, 0x0010)); // one register
    try std.testing.expect(!claimed(0xE92D, 0x2010)); // SP in the list
    try std.testing.expect(!claimed(0xE92D, 0x8010)); // PC in a store list
    try std.testing.expect(!claimed(0xE8BD, 0xC010)); // P and M both set
    try std.testing.expect(!claimed(0xE8B1, 0x0006)); // writeback with Rn listed
    try std.testing.expect(!claimed(0xE89F, 0x0006)); // Rn = PC
}

test "push.w crossing MSPLIM raises StackOverflow before writing memory" {
    var ram: Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.regs.msp = Ram.base + 12;
    cpu.regs.msplim = Ram.base + 8;
    cpu.regs.set(4, 0x1111_1111);
    cpu.regs.set(5, 0x2222_2222);
    std.mem.writeInt(u32, ram.bytes[4..8], 0xDEAD_BEEF, .little);
    try std.testing.expectError(error.StackOverflow, run(&cpu, 0xE92D, 0x0030));
    try std.testing.expectEqual(@as(u32, 0xDEAD_BEEF), word(&ram, 4));
    try std.testing.expectEqual(Ram.base + 12, cpu.regs.msp);
}
