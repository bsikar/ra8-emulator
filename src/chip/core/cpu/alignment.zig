//! The alignment check the memory groups share (DDI0553 MemA and MemU).
//!
//! MemA accesses (LDM/STM, PUSH/POP, LDRD/STRD, the exclusives, and the FP
//! loads and stores) must be aligned to their size whatever CCR.UNALIGN_TRP
//! says. An unaligned one is an UNALIGNED UsageFault; until the core takes
//! UsageFault through the fault model (RA8EMU-39) it stops on it instead.
//! MemU accesses (LDR/STR/LDRH/STRH and their signed and wide forms) go
//! through unaligned unless the firmware set CCR.UNALIGN_TRP.
const std = @import("std");

const bus = @import("bus.zig");

const chip_root = @import("../../root.zig");
const fixture = @import("exception/test_ram.zig");

pub const Error = error{Unaligned};

pub const ccr: u32 = 0xE000_ED14;
const unalign_trp: u32 = 1 << 3;

/// A MemA access of `size` bytes (1, 2, 4 or 8; 8 checks word alignment, as
/// LDRD/STRD do) at `address`.
pub fn memA(address: u32, size: u32) Error!void {
    if (size < 2) return;
    const need: u32 = if (size >= 4) 4 else size;
    if (address & (need - 1) != 0) return error.Unaligned;
}

/// A MemU access of `size` bytes at `address`. CCR is read only when the
/// access is unaligned; a bus with no SCS behind it counts as UNALIGN_TRP
/// clear.
pub fn memU(on: bus.Bus, address: u32, size: u32) Error!void {
    if (size < 2 or address & (size - 1) == 0) return;
    const value = on.readWord(ccr) catch 0;
    if (value & unalign_trp != 0) return error.Unaligned;
}

const alignment = @This();

const Instr = chip_root.core.cpu.instr.Instr;

test "memA accepts aligned accesses of every size" {
    try alignment.memA(0x2000_0001, 1);
    try alignment.memA(0x2000_0002, 2);
    try alignment.memA(0x2000_0004, 4);
    try alignment.memA(0x2000_0004, 8);
}

test "memA rejects an access off its natural alignment" {
    try std.testing.expectError(error.Unaligned, alignment.memA(0x2000_0001, 2));
    try std.testing.expectError(error.Unaligned, alignment.memA(0x2000_0002, 4));
    try std.testing.expectError(error.Unaligned, alignment.memA(0x2000_0006, 8));
}

fn exec(cpu: *chip_root.core.cpu.cpu.Cpu, hw1: u16, hw2: u16, size: u3) !void {
    const instr: Instr = .{ .address = fixture.code, .hw1 = hw1, .hw2 = hw2, .size = size };
    try chip_root.core.cpu.decode.decode(instr).?.exec(cpu, instr);
}

test "an unaligned ldrex, ldrd and ldm are all refused" {
    var ram: fixture.Ram = .{};
    var cpu = try fixture.boot(&ram);
    cpu.regs.low[0] = fixture.base + 0x202;
    try std.testing.expectError(error.Unaligned, exec(&cpu, 0xE850, 0x1F00, 4)); // ldrex r1, [r0]
    try std.testing.expectError(error.Unaligned, exec(&cpu, 0xE9D0, 0x1200, 4)); // ldrd r1, r2, [r0]
    try std.testing.expectError(error.Unaligned, exec(&cpu, 0xC806, 0, 2)); // ldm r0!, {r1, r2}
}

test "an unaligned MemA access that locks up stops on it with the PC left there" {
    var ram: fixture.Ram = .{};
    ram.putWord(fixture.code, 0x0000_C806); // ldm r0!, {r1, r2}; movs r0, r0
    var cpu = try fixture.boot(&ram);
    cpu.regs.low[0] = fixture.base + 0x201;
    // FAULTMASK leaves the UsageFault nowhere to go (fault_test.zig covers taking it).
    cpu.regs.faultmask = 1;
    try std.testing.expectEqual(fixture.code, cpu.step().?.unaligned);
    try std.testing.expectEqual(fixture.code, cpu.regs.pc);
    try std.testing.expectEqual(fixture.base + 0x201, cpu.regs.low[0]);
}

test "memU lets an unaligned access through while CCR.UNALIGN_TRP is clear" {
    var ram: fixture.Ram = .{};
    try alignment.memU(ram.view(), 0x2000_0001, 4);
    try alignment.memU(ram.view(), 0x2000_0001, 2);
}

test "memU refuses an unaligned access once CCR.UNALIGN_TRP is set" {
    var ram: fixture.Ram = .{};
    ram.putWord(alignment.ccr, alignment.unalign_trp);
    try std.testing.expectError(error.Unaligned, alignment.memU(ram.view(), 0x2000_0002, 4));
    try std.testing.expectError(error.Unaligned, alignment.memU(ram.view(), 0x2000_0001, 2));
    try alignment.memU(ram.view(), 0x2000_0004, 4);
    try alignment.memU(ram.view(), 0x2000_0003, 1);
}

test "a narrow and a wide LDR stop on an unaligned word only under UNALIGN_TRP" {
    var ram: fixture.Ram = .{};
    var cpu = try fixture.boot(&ram);
    cpu.regs.low[0] = fixture.base + 0x202;
    try exec(&cpu, 0x6801, 0, 2); // ldr r1, [r0]
    try exec(&cpu, 0xF8D0, 0x1000, 4); // ldr.w r1, [r0]
    ram.putWord(alignment.ccr, alignment.unalign_trp);
    try std.testing.expectError(error.Unaligned, exec(&cpu, 0x6801, 0, 2));
    try std.testing.expectError(error.Unaligned, exec(&cpu, 0xF8D0, 0x1000, 4));
}

test "an unaligned vldr, vldm and vldr.16 are refused before touching Rn" {
    var ram: fixture.Ram = .{};
    var cpu = try fixture.boot(&ram);
    cpu.regs.low[0] = fixture.base + 0x202;
    try std.testing.expectError(error.Unaligned, exec(&cpu, 0xED90, 0x0A00, 4)); // vldr s0, [r0]
    try std.testing.expectError(error.Unaligned, exec(&cpu, 0xECB0, 0x0A02, 4)); // vldmia r0!, {s0-s1}
    try std.testing.expectEqual(fixture.base + 0x202, cpu.regs.low[0]);
    cpu.regs.low[0] = fixture.base + 0x201;
    try std.testing.expectError(error.Unaligned, exec(&cpu, 0xED90, 0x0900, 4)); // vldr.16 s0, [r0]
}

test "aligned vldr and vldr.16 still go through" {
    var ram: fixture.Ram = .{};
    ram.putWord(fixture.base + 0x204, 0x3F80_0000);
    var cpu = try fixture.boot(&ram);
    cpu.regs.low[0] = fixture.base + 0x204;
    try exec(&cpu, 0xED90, 0x0A00, 4); // vldr s0, [r0]
    try std.testing.expectEqual(@as(u32, 0x3F80_0000), cpu.fp.bank.readS(0));
    cpu.regs.low[0] = fixture.base + 0x206;
    try exec(&cpu, 0xED90, 0x0900, 4); // vldr.16 s0, [r0]
    try std.testing.expectEqual(@as(u32, 0x3F80), cpu.fp.bank.readS(0));
}

test "alignment memA handles size 0 and 1 without underflow and checks 2/4/8 boundaries" {
    try alignment.memA(0x2000_0001, 0);
    try alignment.memA(0x2000_0001, 1);
    try alignment.memA(0x2000_0002, 2);
    try std.testing.expectError(error.Unaligned, alignment.memA(0x2000_0001, 2));
    try alignment.memA(0x2000_0004, 8);
    try std.testing.expectError(error.Unaligned, alignment.memA(0x2000_0002, 4));
}
