//! PUSH and POP, 16-bit (T1): a register list on the current stack.
//!
//! Registers go lowest-numbered at the lowest address. An empty list is
//! UNPREDICTABLE, so the group leaves it unclaimed. POP into the PC
//! interworks: bit 0 sets EPSR.T. An EXC_RETURN value popped in Handler mode
//! is an exception return, which the core performs once the POP retires
//! (src/chip/core/cpu/exception/ret.zig). The stack-limit check runs at the core's
//! instruction boundary; PUSH checks before it writes any words.
const std = @import("std");

const alignment = @import("../alignment.zig");
const Cpu = @import("../cpu.zig").Cpu;
const Instr = @import("../instr.zig").Instr;
const op = @import("../op.zig");
const stack_pointers = @import("../stack_pointers.zig");

const chip_root = @import("../../../root.zig");

pub const encodings = struct {
    /// Bits [15:9] of the first halfword.
    pub const mask: u16 = 0xFE00;
    pub const push_t1: u16 = 0xB400;
    const pop_t1: u16 = 0xBC00;
    /// Bit 8: LR for PUSH, PC for POP.
    pub const extra: u16 = 1 << 8;
};

pub const group: op.Group = .{ .name = "push_pop", .decode = decode };

fn decode(instr: Instr) ?op.Exec {
    if (instr.size != 2 or instr.hw1 & 0xFF == 0 and instr.hw1 & encodings.extra == 0) return null;
    return switch (instr.hw1 & encodings.mask) {
        encodings.push_t1 => push,
        encodings.pop_t1 => pop,
        else => null,
    };
}

/// The register list as a bitmap over r0..r15.
pub fn list(hw1: u16) u16 {
    const extra_reg: u4 = if (hw1 & encodings.mask == encodings.push_t1) 14 else 15;
    const low = hw1 & 0xFF;
    return if (hw1 & encodings.extra != 0) low | (@as(u16, 1) << extra_reg) else low;
}

fn push(cpu: *Cpu, instr: Instr) op.Error!void {
    const registers = list(instr.hw1);
    const start = cpu.regs.sp() -% 4 * @as(u32, @popCount(registers));
    var address = start;
    try alignment.memA(start, 4);
    const push_bytes = 4 * @as(u32, @popCount(registers));
    if (cpu.regs.spUnderflows(push_bytes) and !stack_pointers.limitIgnored(cpu, null)) return error.StackOverflow;
    for (0..16) |i| {
        if (registers & (@as(u16, 1) << @intCast(i)) == 0) continue;
        var bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &bytes, cpu.regs.get(@intCast(i)), .little);
        try cpu.bus.write(address, &bytes);
        address +%= 4;
    }
    cpu.regs.setSp(start);
}

fn pop(cpu: *Cpu, instr: Instr) op.Error!void {
    const registers = list(instr.hw1);
    var values: [16]u32 = undefined;
    var address = cpu.regs.sp();
    try alignment.memA(address, 4);
    for (0..16) |i| {
        if (registers & (@as(u16, 1) << @intCast(i)) == 0) continue;
        values[i] = try cpu.bus.readWord(address);
        address +%= 4;
    }
    cpu.regs.setSp(address);
    for (0..15) |i| {
        if (registers & (@as(u16, 1) << @intCast(i)) != 0) cpu.regs.set(@intCast(i), values[i]);
    }
    if (registers & (1 << 15) != 0) cpu.regs.bxWritePc(values[15]);
}

const test_bus = chip_root.core.cpu.bus;

const test_regs = chip_root.core.cpu.regs;

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const push_pop = @This();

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

    fn word(self: *Ram, address: u32) u32 {
        return std.mem.readInt(u32, (self.slot(address, 4) catch |err| @panic(@errorName(err)))[0..4], .little);
    }
};

fn run(cpu: *test_Cpu, hw1: u16) !void {
    const exec = push_pop.group.decode(.{ .address = 0, .hw1 = hw1, .size = 2 }) orelse return error.NotClaimed;
    try exec(cpu, .{ .address = 0, .hw1 = hw1, .size = 2 });
}

test "the register list adds LR for PUSH and PC for POP" {
    try std.testing.expectEqual(@as(u16, 0x4080), push_pop.list(0xB580)); // push {r7, lr}
    try std.testing.expectEqual(@as(u16, 0x8080), push_pop.list(0xBD80)); // pop {r7, pc}
    try std.testing.expectEqual(@as(u16, 0x0011), push_pop.list(0xBC11)); // pop {r0, r4}
}

test "an empty list and other encodings are not claimed" {
    for ([_]u16{ 0xB400, 0xBC00, 0xBF00, 0xB080, 0xB600 }) |hw1| {
        try std.testing.expect(push_pop.group.decode(.{ .address = 0, .hw1 = hw1, .size = 2 }) == null);
    }
}

test "push {r7, lr} stores lowest register lowest and lowers SP by eight" {
    var ram: Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.regs.msp = Ram.base + 64;
    cpu.regs.low[7] = 0x1111_7777;
    cpu.regs.lr = 0xFFFF_FFF9;
    try run(&cpu, 0xB580);
    try std.testing.expectEqual(Ram.base + 56, cpu.regs.msp);
    try std.testing.expectEqual(@as(u32, 0x1111_7777), ram.word(Ram.base + 56));
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFF9), ram.word(Ram.base + 60));
}

test "push then pop restores the registers and SP" {
    var ram: Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.regs.msp = Ram.base + 64;
    cpu.regs.low[0] = 10;
    cpu.regs.low[4] = 44;
    try run(&cpu, 0xB411); // push {r0, r4}
    cpu.regs.low[0] = 0;
    cpu.regs.low[4] = 0;
    try run(&cpu, 0xBC11); // pop {r0, r4}
    try std.testing.expectEqual(@as(u32, 10), cpu.regs.low[0]);
    try std.testing.expectEqual(@as(u32, 44), cpu.regs.low[4]);
    try std.testing.expectEqual(Ram.base + 64, cpu.regs.msp);
}

test "pop into the PC clears bit 0 into EPSR.T" {
    var ram: Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.regs.msp = Ram.base + 56;
    cpu.regs.xpsr = 0;
    std.mem.writeInt(u32, ram.bytes[56..60], 0x0000_0042, .little);
    std.mem.writeInt(u32, ram.bytes[60..64], 0x0800_1235, .little);
    try run(&cpu, 0xBD80); // pop {r7, pc}
    try std.testing.expectEqual(@as(u32, 0x42), cpu.regs.low[7]);
    try std.testing.expectEqual(@as(u32, 0x0800_1234), cpu.regs.pc);
    try std.testing.expect(cpu.regs.xpsr & test_regs.xpsr_bits.thumb != 0);
    try std.testing.expectEqual(Ram.base + 64, cpu.regs.msp);
}

test "a push that faults leaves SP alone" {
    var ram: Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.regs.msp = Ram.base + 4;
    try std.testing.expectError(test_bus.Error.Unmapped, run(&cpu, 0xB403)); // push {r0, r1}
    try std.testing.expectEqual(Ram.base + 4, cpu.regs.msp);
}

test "the process stack is used in Thread mode with SPSEL set" {
    var ram: Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.regs.control = test_regs.control_bits.spsel;
    cpu.regs.psp = Ram.base + 32;
    cpu.regs.msp = Ram.base + 64;
    cpu.regs.low[1] = 0xAB;
    try run(&cpu, 0xB402); // push {r1}
    try std.testing.expectEqual(Ram.base + 28, cpu.regs.psp);
    try std.testing.expectEqual(Ram.base + 64, cpu.regs.msp);
    try std.testing.expectEqual(@as(u32, 0xAB), ram.word(Ram.base + 28));
}

test "push wrapping SP past zero still raises StackOverflow when MSPLIM is set" {
    var ram: Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.regs.msp = 8;
    cpu.regs.msplim = 4;
    try std.testing.expectError(error.StackOverflow, run(&cpu, 0xB407)); // push {r0, r1, r2}
    try std.testing.expectEqual(@as(u32, 8), cpu.regs.msp);
}

test "CCR.STKOFHFNMIGN allows push across MSPLIM under FAULTMASK" {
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
            return self.ram.view().read(address, into);
        }

        fn write(ctx: *anyopaque, address: u32, from: []const u8) test_bus.Error!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.ram.view().write(address, from);
        }
    };
    var ccr_ram: CcrRam = .{};
    var cpu: test_Cpu = .{ .bus = ccr_ram.view() };
    cpu.regs.msp = Ram.base + 64;
    cpu.regs.msplim = Ram.base + 64;
    cpu.regs.faultmask = 1;
    cpu.regs.low[0] = 0x1234_5678;
    try run(&cpu, 0xB401); // push {r0}
    try std.testing.expectEqual(Ram.base + 60, cpu.regs.msp);
    try std.testing.expectEqual(@as(u32, 0x1234_5678), ccr_ram.ram.word(Ram.base + 60));
}
