//! BLXNS (T1), the Secure boot's one call into the Non-secure image. With
//! bit 0 of the target clear the core becomes Non-secure (Banked.switchTo,
//! as BXNS does), so Non-secure exceptions stack and return in their own
//! state; with bit 0 set it is a plain BLX and stays Secure (RA8EMU-32).
//! Per DDI0553, BLXNS preserves the banked Non-secure SP (MSP_NS/PSP_NS) and
//! does not reload it from VTOR_NS.
//!
//! A call into Non-secure code first pushes the return frame on the Secure
//! stack (RA8EMU-171): the address after the BLXNS with the Thumb bit, then
//! a partial RETPSR holding IPSR and CONTROL_S.SFPA at bit 20. LR becomes
//! FNC_RETURN, IPSR reads 1 in Handler mode so Non-secure code never sees
//! the Secure exception number, and SFPA clears. A frame below the stack
//! limit is a stack overflow and changes nothing.
//!
//! Left unclaimed: Rm of SP or PC, and the 32-bit space. BXNS is
//! src/chip/core/cpu/ops/bxns.zig.
const std = @import("std");

const Cpu = @import("../cpu.zig").Cpu;
const Instr = @import("../instr.zig").Instr;
const op = @import("../op.zig");
const regs = @import("../regs.zig");
const stack_pointers = @import("../stack_pointers.zig");
const tz = @import("../../tz.zig");

const chip_root = @import("../../../root.zig");
const fixture = @import("../exception/test_ram.zig");

const xpsr_bits = regs.xpsr_bits;
const control_bits = regs.control_bits;

pub const group: op.Group = .{ .name = "blxns", .decode = decode, .oracle = false };

fn decode(instr: Instr) ?op.Exec {
    if (instr.size != 2) return null;
    const rm = tz.decode(instr.hw1) orelse return null;
    if (rm == 13 or rm == 15) return null;
    return call;
}

/// What BLXNS leaves in LR for a call into Non-secure code.
pub const fnc_return: u32 = 0xFEFF_FFFF;
/// RETPSR.SFPA in the frame BLXNS pushes.
pub const retpsr_sfpa = @import("../exception/fnc_return.zig").retpsr_sfpa;

fn call(cpu: *Cpu, instr: Instr) op.Error!void {
    if (cpu.banked.current != .secure) return error.Undefined;
    const rm = tz.decode(instr.hw1).?;
    const target = cpu.regs.get(rm);
    const entry = tz.enter(target, null, instr.address +% tz.encoding.width);
    if (target & 1 != 0) {
        cpu.regs.lr = entry.lr;
        return cpu.regs.bxWritePc(entry.pc);
    }
    try pushReturn(cpu, entry.lr);
    cpu.banked.switchTo(&cpu.regs, .non_secure);
    cpu.regs.lr = fnc_return;
    cpu.regs.bxWritePc(entry.pc);
}

/// The frame FNC_RETURN pops later, on the Secure stack in use.
fn pushReturn(cpu: *Cpu, after: u32) op.Error!void {
    const ipsr = cpu.regs.xpsr & xpsr_bits.ipsr;
    const sfpa: u32 = if (cpu.regs.control & control_bits.sfpa != 0) retpsr_sfpa else 0;
    if (cpu.regs.spUnderflows(8) and !stack_pointers.limitIgnored(cpu, null)) return error.StackOverflow;
    const frame = cpu.regs.sp() -% 8;
    try putWord(cpu, frame, after);
    try putWord(cpu, frame +% 4, ipsr | sfpa);
    cpu.regs.setSp(frame);
    if (ipsr != 0) cpu.regs.xpsr = (cpu.regs.xpsr & ~xpsr_bits.ipsr) | 1;
    cpu.regs.control &= ~control_bits.sfpa;
}

fn putWord(cpu: *Cpu, address: u32, value: u32) op.Error!void {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, value, .little);
    try cpu.bus.write(address, &bytes);
}

const blxns = @This();

const test_sfpa: u32 = 1 << 3;

fn claims(hw1: u16) bool {
    return blxns.group.decode(.{ .address = 0, .hw1 = hw1, .size = 2 }) != null;
}

test "BLXNS claims every low and high Rm but SP and PC, and leaves BXNS and BLX" {
    try std.testing.expect(claims(0x4784)); // blxns r0
    try std.testing.expect(claims(0x47E4)); // blxns r12
    try std.testing.expect(claims(0x47F4)); // blxns lr
    try std.testing.expect(!claims(0x47EC)); // blxns sp
    try std.testing.expect(!claims(0x47FC)); // blxns pc
    try std.testing.expect(!claims(0x4704)); // bxns r0
    try std.testing.expect(!claims(0x4780)); // blx r0
    try std.testing.expect(blxns.group.decode(.{ .address = 0, .hw1 = 0x4784, .hw2 = 0, .size = 4 }) == null);
}

fn callNs(cpu: *chip_root.core.cpu.cpu.Cpu) !void {
    cpu.regs.low[0] = fixture.handler; // bit 0 clear, as the firmware passes it
    const instr: chip_root.core.cpu.instr.Instr = .{ .address = fixture.code, .hw1 = 0x4784, .size = 2 };
    try blxns.group.decode(instr).?(cpu, instr);
}

test "BLXNS r0 pushes the return frame, becomes Non-secure and leaves FNC_RETURN in LR" {
    var ram: fixture.Ram = .{};
    var cpu = try fixture.boot(&ram);
    const sp = cpu.regs.sp();
    try callNs(&cpu);
    try std.testing.expectEqual(fixture.handler, cpu.regs.pc);
    try std.testing.expectEqual(blxns.fnc_return, cpu.regs.lr);
    try std.testing.expectEqual(chip_root.core.banked.State.non_secure, cpu.banked.current);
    try std.testing.expectEqual(sp - 8, cpu.banked.other.msp); // the frame stays on the Secure stack
    try std.testing.expectEqual(fixture.code + 2 | 1, ram.word(sp - 8));
    try std.testing.expectEqual(@as(u32, 0), ram.word(sp - 4)); // Thread mode, SFPA clear
}

test "from Handler mode the frame keeps IPSR and SFPA, IPSR reads 1 and SFPA clears" {
    var ram: fixture.Ram = .{};
    var cpu = try fixture.boot(&ram);
    const sp = cpu.regs.sp();
    cpu.regs.xpsr |= 11;
    cpu.regs.control |= test_sfpa;
    try callNs(&cpu);
    try std.testing.expectEqual(11 | blxns.retpsr_sfpa, ram.word(sp - 4));
    try std.testing.expectEqual(@as(u32, 1), cpu.regs.xpsr & 0x1FF);
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.control & test_sfpa);
}

test "a frame below MSPLIM is a stack overflow and changes nothing" {
    var ram: fixture.Ram = .{};
    var cpu = try fixture.boot(&ram);
    const sp = cpu.regs.sp();
    cpu.regs.msplim = sp - 4;
    cpu.regs.low[0] = fixture.handler;
    const instr: chip_root.core.cpu.instr.Instr = .{ .address = fixture.code, .hw1 = 0x4784, .size = 2 };
    try std.testing.expectError(error.StackOverflow, blxns.group.decode(instr).?(&cpu, instr));
    try std.testing.expectEqual(chip_root.core.banked.State.secure, cpu.banked.current);
    try std.testing.expectEqual(sp, cpu.regs.sp());
    try std.testing.expectEqual(@as(u32, 0), ram.word(sp - 8));
}

test "BLXNS to a target with bit 0 set is a BLX and stays Secure" {
    var ram: fixture.Ram = .{};
    var cpu = try fixture.boot(&ram);
    const sp = cpu.regs.sp();
    cpu.regs.low[0] = fixture.handler | 1;
    const instr: chip_root.core.cpu.instr.Instr = .{ .address = fixture.code, .hw1 = 0x4784, .size = 2 };
    try blxns.group.decode(instr).?(&cpu, instr);
    try std.testing.expectEqual(fixture.handler, cpu.regs.pc);
    try std.testing.expectEqual(chip_root.core.banked.State.secure, cpu.banked.current);
    try std.testing.expectEqual(sp, cpu.regs.sp()); // VTOR_NS unreadable here
}

test "BLXNS preserves live MSP_NS and PSP_NS even when VTOR_NS points to a different initial stack" {
    const test_memmap = chip_root.core.memmap;
    var ram: fixture.Ram = .{};
    const ns_table: u32 = fixture.base + 0x100;
    ram.putWord(test_memmap.scb.vtor_ns, ns_table);
    ram.putWord(ns_table, 0x2002_0000);

    var cpu = try fixture.boot(&ram);
    cpu.banked.other.msp = 0x2000_1800;
    try callNs(&cpu);
    try std.testing.expectEqual(chip_root.core.banked.State.non_secure, cpu.banked.current);
    try std.testing.expectEqual(@as(u32, 0x2000_1800), cpu.regs.msp);
    try std.testing.expectEqual(@as(u32, 0x2000_1800), cpu.regs.sp());

    var cpu2 = try fixture.boot(&ram);
    cpu2.banked.other.msp = 0x2000_1800;
    cpu2.banked.other.psp = 0x2000_1C00;
    cpu2.banked.other.control = regs.control_bits.spsel;
    try callNs(&cpu2);
    try std.testing.expectEqual(chip_root.core.banked.State.non_secure, cpu2.banked.current);
    try std.testing.expectEqual(@as(u32, 0x2000_1800), cpu2.regs.msp);
    try std.testing.expectEqual(@as(u32, 0x2000_1C00), cpu2.regs.psp);
    try std.testing.expectEqual(@as(u32, 0x2000_1C00), cpu2.regs.sp());
}

test "BLXNS has no lockstep oracle" {
    try std.testing.expect(!blxns.group.oracle);
}

// Ported from tests/chip/core/tz.zig (the old seam's decode), run
// against the core's group (RA8EMU-252). The seam decodes SP and PC too;
// the core leaves those UNPREDICTABLE forms unclaimed.

test "seam port: blxns r2, the one the RA8D2 secure boot issues, is claimed" {
    try std.testing.expect(claims(0x4794));
}

test "seam port: every Rm but SP and PC is claimed" {
    var rm: u16 = 0;
    while (rm < 15) : (rm += 1) {
        const hw1: u16 = 0x4780 | (rm << 3) | 0x04;
        try std.testing.expectEqual(rm != 13, claims(hw1));
    }
}

test "seam port: a plain BLX and unrelated halfwords are not BLXNS" {
    for ([_]u16{ 0x4790, 0xB580, 0x0000, 0xE002 }) |hw1| {
        try std.testing.expect(!claims(hw1));
    }
}

test "BLXNS in Non-secure state returns Undefined regardless of target bit 0" {
    var ram: fixture.Ram = .{};
    var cpu = try fixture.boot(&ram);
    cpu.banked.switchTo(&cpu.regs, .non_secure);
    const instr: chip_root.core.cpu.instr.Instr = .{ .address = fixture.code, .hw1 = 0x4784, .size = 2 };
    cpu.regs.low[0] = fixture.handler;
    try std.testing.expectError(error.Undefined, blxns.group.decode(instr).?(&cpu, instr));
    cpu.regs.low[0] = fixture.handler | 1;
    try std.testing.expectError(error.Undefined, blxns.group.decode(instr).?(&cpu, instr));
}

test "BLXNS detects stack wraparound below MSPLIM" {
    var ram: fixture.Ram = .{};
    var cpu = try fixture.boot(&ram);
    cpu.regs.msp = 4;
    cpu.regs.msplim = 0x10;
    cpu.regs.low[0] = fixture.handler;
    const instr: chip_root.core.cpu.instr.Instr = .{ .address = fixture.code, .hw1 = 0x4784, .size = 2 };
    try std.testing.expectError(error.StackOverflow, blxns.group.decode(instr).?(&cpu, instr));
}
