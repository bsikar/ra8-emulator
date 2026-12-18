//! LDR Rt, [PC, #imm8] (T1): a word from the literal pool. The address is
//! Align(PC, 4) + imm8 * 4, where PC reads as the instruction's address
//! plus 4. Rt is r0-r7, so this encoding never loads the PC.
const std = @import("std");

const Cpu = @import("../../../cpu.zig").Cpu;
const Instr = @import("../../../instr.zig").Instr;
const op = @import("../../../op.zig");

const chip_root = @import("../../../../../root.zig");

pub const wide = @import("wide.zig");

pub const encodings = struct {
    pub const mask: u16 = 0xF800;
    pub const ldr_literal_t1: u16 = 0x4800;
};

pub const group: op.Group = .{ .name = "ldr_literal", .decode = decode };

fn decode(instr: Instr) ?op.Exec {
    if (instr.size != 2 or instr.hw1 & encodings.mask != encodings.ldr_literal_t1) return null;
    return load;
}

/// Where the literal sits.
pub fn address(instr: Instr) u32 {
    const base = (instr.address +% 4) & ~@as(u32, 3);
    return base +% (@as(u32, instr.hw1 & 0xFF) << 2);
}

fn load(cpu: *Cpu, instr: Instr) op.Error!void {
    const rt: u4 = @intCast((instr.hw1 >> 8) & 0x7);
    cpu.regs.set(rt, try cpu.bus.readWord(address(instr)));
}

const test_bus = chip_root.core.cpu.bus;

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Instr = chip_root.core.cpu.instr.Instr;

const ldr_literal = @This();

/// 64 bytes of flash at 0x0800_0000, read-only.
const Flash = struct {
    const base: u32 = 0x0800_0000;
    bytes: [64]u8 = @splat(0),

    fn view(self: *Flash) test_bus.Bus {
        return .{ .ctx = self, .vtable = &.{ .read = read, .write = write } };
    }

    fn read(ctx: *anyopaque, t_address: u32, into: []u8) test_bus.Error!void {
        const self: *Flash = @ptrCast(@alignCast(ctx));
        if (t_address < base or t_address - base + into.len > self.bytes.len) return test_bus.Error.Unmapped;
        @memcpy(into, self.bytes[t_address - base ..][0..into.len]);
    }

    fn write(ctx: *anyopaque, t_address: u32, from: []const u8) test_bus.Error!void {
        _ = .{ ctx, t_address, from };
        return test_bus.Error.Unmapped;
    }
};

fn run(cpu: *test_Cpu, instr: test_Instr) !void {
    const exec = ldr_literal.group.decode(instr) orelse return error.NotClaimed;
    try exec(cpu, instr);
}

test "the literal address aligns the PC down before adding" {
    try std.testing.expectEqual(
        @as(u32, 0x0800_0008),
        ldr_literal.address(.{ .address = 0x0800_0002, .hw1 = 0x4B01, .size = 2 }),
    );
    try std.testing.expectEqual(
        @as(u32, 0x0800_0008),
        ldr_literal.address(.{ .address = 0x0800_0000, .hw1 = 0x4B01, .size = 2 }),
    );
    try std.testing.expectEqual(
        @as(u32, 0x0800_0004 + 1020),
        ldr_literal.address(.{ .address = 0x0800_0000, .hw1 = 0x48FF, .size = 2 }),
    );
}

test "ldr r3, [pc, #4] loads the word from the pool" {
    var flash: Flash = .{};
    std.mem.writeInt(u32, flash.bytes[8..12], 0x4001_E000, .little);
    var cpu: test_Cpu = .{ .bus = flash.view() };
    try run(&cpu, .{ .address = 0x0800_0002, .hw1 = 0x4B01, .size = 2 });
    try std.testing.expectEqual(@as(u32, 0x4001_E000), cpu.regs.low[3]);
}

test "a pool beyond mapped memory faults and leaves Rt alone" {
    var flash: Flash = .{};
    var cpu: test_Cpu = .{ .bus = flash.view() };
    cpu.regs.low[0] = 7;
    try std.testing.expectError(
        test_bus.Error.Unmapped,
        run(&cpu, .{ .address = 0x0800_0000, .hw1 = 0x48FF, .size = 2 }),
    );
    try std.testing.expectEqual(@as(u32, 7), cpu.regs.low[0]);
}

test "neighbouring encodings are not claimed" {
    // 4700 bx r0, 5800 ldr reg, 9800 ldr sp-rel, 4000 ands
    for ([_]u16{ 0x4700, 0x5800, 0x9800, 0x4000 }) |hw1| {
        try std.testing.expect(ldr_literal.group.decode(.{ .address = 0, .hw1 = hw1, .size = 2 }) == null);
    }
}
