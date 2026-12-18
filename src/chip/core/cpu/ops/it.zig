//! IT (T1): opens an IT block by writing firstcond:mask into EPSR.IT. The
//! step loop then runs or skips each of the next instructions under it and
//! advances the state (src/chip/core/cpu/it_state.zig). Mask 0b0000 is a hint and
//! stays with the hint group. An IT inside a block (UNPREDICTABLE) simply
//! starts anew.
//!
//! firstcond 0b1111 is UNPREDICTABLE in the Arm ARM. The M85 model picks
//! UNDEFINED for it: the core takes a UsageFault with CFSR.UNDEFINSTR and
//! the IT stacked, the same as a UDF, rather than open a block whose
//! condition can never be read.
const std = @import("std");

const Cpu = @import("../cpu.zig").Cpu;
const Instr = @import("../instr.zig").Instr;
const it_state = @import("../it_state.zig");
const op = @import("../op.zig");

const chip_root = @import("../../../root.zig");
const fixture = @import("../exception/test_ram.zig");

pub const encodings = struct {
    pub const mask: u16 = 0xFF00;
    pub const it: u16 = 0xBF00;
};

pub const group: op.Group = .{ .name = "it", .decode = decode };

fn decode(instr: Instr) ?op.Exec {
    if (instr.size != 2 or instr.hw1 & encodings.mask != encodings.it) return null;
    if (instr.hw1 & 0xF == 0) return null; // the hints
    if ((instr.hw1 >> 4) & 0xF == 0xF) return refuse;
    return run;
}

fn refuse(_: *Cpu, _: Instr) op.Error!void {
    return error.Undefined;
}

fn run(cpu: *Cpu, instr: Instr) op.Error!void {
    cpu.regs.xpsr = it_state.put(cpu.regs.xpsr, @truncate(instr.hw1));
}

const bus = chip_root.core.cpu.bus;

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Instr = chip_root.core.cpu.instr.Instr;

const test_it = @This();

const test_it_state = chip_root.core.cpu.it_state;

const flags = chip_root.core.cpu.flags;

/// Code at address 0, read-only.
const Code = struct {
    bytes: []const u8,

    fn view(self: *Code) bus.Bus {
        return .{ .ctx = self, .vtable = &.{ .read = read, .write = write } };
    }

    fn read(ctx: *anyopaque, address: u32, into: []u8) bus.Error!void {
        const self: *Code = @ptrCast(@alignCast(ctx));
        if (address + into.len > self.bytes.len) return bus.Error.Unmapped;
        @memcpy(into, self.bytes[address..][0..into.len]);
    }

    fn write(ctx: *anyopaque, address: u32, from: []const u8) bus.Error!void {
        _ = .{ ctx, address, from };
        return bus.Error.Unmapped;
    }
};

fn at(hw1: u16) test_Instr {
    return .{ .address = 0, .hw1 = hw1, .size = 2 };
}

test "decode claims IT, firstcond 1111 included, and leaves the hints alone" {
    try std.testing.expect(test_it.group.decode(at(0xBF18)) != null); // it ne
    try std.testing.expect(test_it.group.decode(at(0xBF05)) != null); // ittet eq
    try std.testing.expect(test_it.group.decode(at(0xBFF8)) != null); // firstcond 1111
    for ([_]u16{ 0xBF00, 0xBF10, 0xBF20, 0xBFF0, 0xBA00 }) |hw1| {
        try std.testing.expect(test_it.group.decode(at(hw1)) == null);
    }
}

test "ITE NE runs the then-instruction and skips the else when Z is clear" {
    // ite ne ; movne r0, #1 ; moveq r0, #2 ; movs r1, #3
    var code: Code = .{ .bytes = &.{ 0x14, 0xBF, 0x01, 0x20, 0x02, 0x20, 0x03, 0x21 } };
    var cpu: test_Cpu = .{ .bus = code.view() };
    cpu.regs.xpsr = chip_root.core.cpu.regs.xpsr_bits.thumb;
    try std.testing.expect(cpu.run(1) == .count);
    try std.testing.expectEqual(@as(u8, 0x14), test_it_state.get(cpu.regs.xpsr));
    try std.testing.expect(cpu.run(2) == .count);
    try std.testing.expectEqual(@as(u32, 1), cpu.regs.low[0]);
    // Inside the block MOVS sets no flags; Z stays clear from reset.
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.xpsr & flags.bits.z);
    try std.testing.expect(!test_it_state.active(test_it_state.get(cpu.regs.xpsr)));
    try std.testing.expect(cpu.run(1) == .count);
    try std.testing.expectEqual(@as(u32, 3), cpu.regs.low[1]);
    try std.testing.expectEqual(@as(u32, 8), cpu.regs.pc);
    try std.testing.expectEqual(@as(u64, 4), cpu.retired);
}

test "ITE NE skips the then-instruction and runs the else when Z is set" {
    var code: Code = .{ .bytes = &.{ 0x14, 0xBF, 0x01, 0x20, 0x02, 0x20 } };
    var cpu: test_Cpu = .{ .bus = code.view() };
    cpu.regs.xpsr = chip_root.core.cpu.regs.xpsr_bits.thumb | flags.bits.z;
    try std.testing.expect(cpu.run(3) == .count);
    try std.testing.expectEqual(@as(u32, 2), cpu.regs.low[0]);
    try std.testing.expectEqual(flags.bits.z, cpu.regs.xpsr & flags.bits.z);
    try std.testing.expectEqual(@as(u8, 0), test_it_state.get(cpu.regs.xpsr));
}

test "an unknown encoding in a failed IT block is skipped, not stopped on" {
    // it eq ; 0xba80 (unallocated) ; movs r1, #3, with Z clear
    var code: Code = .{ .bytes = &.{ 0x08, 0xBF, 0x80, 0xBA, 0x03, 0x21 } };
    var cpu: test_Cpu = .{ .bus = code.view() };
    cpu.regs.xpsr = chip_root.core.cpu.regs.xpsr_bits.thumb;
    try std.testing.expect(cpu.run(3) == .count);
    try std.testing.expectEqual(@as(u32, 3), cpu.regs.low[1]);
    try std.testing.expectEqual(@as(u32, 6), cpu.regs.pc);
    try std.testing.expectEqual(@as(u64, 3), cpu.retired);
    try std.testing.expect(!test_it_state.active(test_it_state.get(cpu.regs.xpsr)));
}

test "an unknown encoding in a passing IT block still stops on it" {
    var code: Code = .{ .bytes = &.{ 0x18, 0xBF, 0x80, 0xBA } }; // it ne ; 0xba80
    var cpu: test_Cpu = .{ .bus = code.view() };
    cpu.regs.xpsr = chip_root.core.cpu.regs.xpsr_bits.thumb;
    try std.testing.expect(cpu.run(1) == .count);
    try std.testing.expectEqual(@as(u16, 0xBA80), cpu.run(1).unknown.hw1);
    try std.testing.expectEqual(@as(u32, 2), cpu.regs.pc);
}

test "IT with firstcond 1111 is taken as UsageFault UNDEFINSTR and opens no block" {
    var ram: fixture.Ram = .{};
    const usage_handler: u32 = fixture.base + 0x1C0;
    ram.putWord(fixture.base + 6 * 4, usage_handler | 1);
    ram.putWord(chip_root.core.memmap.scb.shcsr, 1 << 18);
    ram.putWord(fixture.code, 0x0000_BFF8);
    var cpu = try fixture.boot(&ram);
    try std.testing.expectEqual(@as(?chip_root.core.cpu.cpu.Stop, null), cpu.step());
    try std.testing.expectEqual(usage_handler, cpu.regs.pc);
    try std.testing.expectEqual(@as(u32, 1 << 16), ram.word(chip_root.core.memmap.scb.cfsr));
    try std.testing.expectEqual(fixture.code, ram.word(cpu.regs.sp() + 24));
    try std.testing.expectEqual(@as(u8, 0), test_it_state.get(cpu.regs.xpsr));
}
