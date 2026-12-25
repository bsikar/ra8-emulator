//! SP- and PC-relative address arithmetic, 16-bit: ADD and SUB SP, SP, #imm7
//! (T2/T1), ADD Rd, SP, #imm8 (T1) and ADR Rd, #imm8 (T1). None of them
//! touch the flags. Stack-limit checks run at the core's instruction boundary.
const std = @import("std");

const Cpu = @import("../cpu.zig").Cpu;
const Instr = @import("../instr.zig").Instr;
const op = @import("../op.zig");
const stack_pointers = @import("../stack_pointers.zig");

const chip_root = @import("../../../root.zig");

pub const encodings = struct {
    /// ADD/SUB SP, SP, #imm7: bits [15:8] 0xB0, bit 7 picks SUB.
    pub const sp_imm7_mask: u16 = 0xFF00;
    pub const sp_imm7: u16 = 0xB000;
    pub const sp_imm7_sub: u16 = 1 << 7;
    /// ADD Rd, SP and ADR: bits [15:11], Rd in [10:8], imm8 in [7:0].
    pub const rd_imm8_mask: u16 = 0xF800;
    pub const add_rd_sp: u16 = 0xA800;
    pub const adr: u16 = 0xA000;
};

pub const group: op.Group = .{ .name = "sp_arith", .decode = decode };

fn decode(instr: Instr) ?op.Exec {
    if (instr.size != 2) return null;
    if (instr.hw1 & encodings.sp_imm7_mask == encodings.sp_imm7) {
        return if (instr.hw1 & encodings.sp_imm7_sub != 0) subSp else addSp;
    }
    return switch (instr.hw1 & encodings.rd_imm8_mask) {
        encodings.add_rd_sp => addRdSp,
        encodings.adr => adr,
        else => null,
    };
}

fn imm7(hw1: u16) u32 {
    return @as(u32, hw1 & 0x7F) << 2;
}

fn imm8(hw1: u16) u32 {
    return @as(u32, hw1 & 0xFF) << 2;
}

fn rd(hw1: u16) u4 {
    return @intCast((hw1 >> 8) & 0x7);
}

fn addSp(cpu: *Cpu, instr: Instr) op.Error!void {
    cpu.regs.setSp(cpu.regs.sp() +% imm7(instr.hw1));
}

fn subSp(cpu: *Cpu, instr: Instr) op.Error!void {
    const amount = imm7(instr.hw1);
    if (cpu.regs.spUnderflows(amount) and !stack_pointers.limitIgnored(cpu, null)) return error.StackOverflow;
    cpu.regs.setSp(cpu.regs.sp() -% amount);
}

fn addRdSp(cpu: *Cpu, instr: Instr) op.Error!void {
    cpu.regs.set(rd(instr.hw1), cpu.regs.sp() +% imm8(instr.hw1));
}

/// Align(PC, 4) + imm, where PC reads as the instruction's address plus 4.
fn adr(cpu: *Cpu, instr: Instr) op.Error!void {
    const base = (instr.address +% 4) & ~@as(u32, 3);
    cpu.regs.set(rd(instr.hw1), base +% imm8(instr.hw1));
}

const bus = chip_root.core.cpu.bus;

const test_regs = chip_root.core.cpu.regs;

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const sp_arith = @This();

fn noBus() bus.Bus {
    return .{ .ctx = undefined, .vtable = &.{ .read = refuseRead, .write = refuseWrite } };
}

fn refuseRead(ctx: *anyopaque, address: u32, into: []u8) bus.Error!void {
    _ = .{ ctx, address, into };
    return bus.Error.Unmapped;
}

fn refuseWrite(ctx: *anyopaque, address: u32, from: []const u8) bus.Error!void {
    _ = .{ ctx, address, from };
    return bus.Error.Unmapped;
}

fn run(cpu: *test_Cpu, address: u32, hw1: u16) !void {
    const instr: chip_root.core.cpu.instr.Instr = .{ .address = address, .hw1 = hw1, .size = 2 };
    const exec = sp_arith.group.decode(instr) orelse return error.NotClaimed;
    try exec(cpu, instr);
}

test "sub sp, #24 and add sp, #24 move MSP and leave the flags" {
    var cpu: test_Cpu = .{ .bus = noBus() };
    cpu.regs.msp = 0x2000_1000;
    cpu.regs.xpsr = test_regs.xpsr_bits.thumb | 0xF000_0000;
    try run(&cpu, 0, 0xB086);
    try std.testing.expectEqual(@as(u32, 0x2000_0FE8), cpu.regs.msp);
    try run(&cpu, 0, 0xB006);
    try std.testing.expectEqual(@as(u32, 0x2000_1000), cpu.regs.msp);
    try std.testing.expectEqual(test_regs.xpsr_bits.thumb | 0xF000_0000, cpu.regs.xpsr);
}

test "the largest imm7 is 508" {
    var cpu: test_Cpu = .{ .bus = noBus() };
    cpu.regs.msp = 0x2000_1000;
    try run(&cpu, 0, 0xB0FF);
    try std.testing.expectEqual(@as(u32, 0x2000_1000 - 508), cpu.regs.msp);
}

test "the process stack moves in Thread mode with SPSEL set" {
    var cpu: test_Cpu = .{ .bus = noBus() };
    cpu.regs.control = test_regs.control_bits.spsel;
    cpu.regs.psp = 0x2000_0800;
    cpu.regs.msp = 0x2000_1000;
    try run(&cpu, 0, 0xB082);
    try std.testing.expectEqual(@as(u32, 0x2000_07F8), cpu.regs.psp);
    try std.testing.expectEqual(@as(u32, 0x2000_1000), cpu.regs.msp);
}

test "add r0, sp, #16 writes SP plus the scaled immediate" {
    var cpu: test_Cpu = .{ .bus = noBus() };
    cpu.regs.msp = 0x2000_0F00;
    try run(&cpu, 0, 0xA804);
    try std.testing.expectEqual(@as(u32, 0x2000_0F10), cpu.regs.low[0]);
    try std.testing.expectEqual(@as(u32, 0x2000_0F00), cpu.regs.msp);
}

test "adr aligns the PC down to a word before adding" {
    var cpu: test_Cpu = .{ .bus = noBus() };
    try run(&cpu, 0x0800_0102, 0xA301); // adr r3, #4 at a halfword-aligned address
    try std.testing.expectEqual(@as(u32, 0x0800_0108), cpu.regs.low[3]);
    try run(&cpu, 0x0800_0100, 0xA700); // adr r7, #0
    try std.testing.expectEqual(@as(u32, 0x0800_0104), cpu.regs.low[7]);
}

test "neighbouring encodings are not claimed" {
    // b580 push, b2c0 sxth-shaped, b100 cbz, a000 is adr so take 9800 ldr sp-rel and 4a13 ldr literal
    for ([_]u16{ 0xB580, 0xB240, 0xB100, 0x9800, 0x4A13, 0xB680 }) |hw1| {
        try std.testing.expect(sp_arith.group.decode(.{ .address = 0, .hw1 = hw1, .size = 2 }) == null);
    }
}

test "sub sp wrapping past zero raises StackOverflow when MSPLIM is set" {
    var cpu: test_Cpu = .{ .bus = noBus() };
    cpu.regs.msp = 4;
    cpu.regs.msplim = 0x10;
    try std.testing.expectError(error.StackOverflow, run(&cpu, 0, 0xB082)); // sub sp, #8
    try std.testing.expectEqual(@as(u32, 4), cpu.regs.msp);
}

test "CCR.STKOFHFNMIGN allows sub sp across MSPLIM under FAULTMASK" {
    const CcrBus = struct {
        ccr: u32 = stack_pointers.ccr_stkofhfnmign,

        fn view(self: *@This()) bus.Bus {
            return .{ .ctx = self, .vtable = &.{ .read = read, .write = refuseWrite } };
        }

        fn read(ctx: *anyopaque, address: u32, into: []u8) bus.Error!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (address == chip_root.core.memmap.scb.ccr and into.len == 4) {
                std.mem.writeInt(u32, into[0..4], self.ccr, .little);
                return;
            }
            return bus.Error.Unmapped;
        }
    };
    var ccr_bus: CcrBus = .{};
    var cpu: test_Cpu = .{ .bus = ccr_bus.view() };
    cpu.regs.msp = 0x2000_0100;
    cpu.regs.msplim = 0x2000_0100;
    cpu.regs.faultmask = 1;
    try run(&cpu, 0, 0xB082); // sub sp, #8
    try std.testing.expectEqual(@as(u32, 0x2000_00F8), cpu.regs.msp);
}
