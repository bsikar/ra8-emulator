//! BXNS (T1), the Secure side's branch back to Non-secure code, with a real
//! change of security state (RA8EMU-271).
//!
//! From Secure state, a target with bit 0 clear switches the core to
//! Non-secure through Banked.switchTo (each state's MSP, PSP, stack limits,
//! PRIMASK, BASEPRI, FAULTMASK and banked CONTROL bits trade places) and
//! branches there. A target with bit 0 set stays Secure and is an ordinary
//! BX, which is also what a Secure function entered through an SG with the
//! core already Secure ends in. In Non-secure state BXNS is UNDEFINED.
//!
//! Left unclaimed: Rm of SP or PC. FNC_RETURN targets arrive with
//! RA8EMU-32; until then they take the BX path.
const std = @import("std");

const Cpu = @import("../cpu.zig").Cpu;
const Instr = @import("../instr.zig").Instr;
const op = @import("../op.zig");
const regs = @import("../regs.zig");

const chip_root = @import("../../../root.zig");
const fixture = @import("../exception/test_ram.zig");

pub const encodings = struct {
    pub const mask: u16 = 0xFF87;
    pub const bxns: u16 = 0x4704;
};

pub const group: op.Group = .{ .name = "bxns", .decode = decode, .oracle = false };

fn register(hw1: u16) u4 {
    return @intCast((hw1 >> 3) & 0xF);
}

fn decode(instr: Instr) ?op.Exec {
    if (instr.size != 2 or instr.hw1 & encodings.mask != encodings.bxns) return null;
    const rm = register(instr.hw1);
    if (rm == 13 or rm == 15) return null;
    return branch;
}

fn branch(cpu: *Cpu, instr: Instr) op.Error!void {
    if (cpu.banked.current != .secure) return error.Undefined;
    const target = cpu.regs.get(register(instr.hw1));
    if (target & 1 != 0) return cpu.regs.bxWritePc(target);
    cpu.banked.switchTo(&cpu.regs, .non_secure);
    if (cpu.regs.handlerMode() and target >> 24 == 0xFF) {
        cpu.regs.exc_return = target;
        return;
    }
    if (target >> 24 == 0xFE) {
        cpu.regs.fnc_return = target;
        return;
    }
    cpu.regs.xpsr |= regs.xpsr_bits.thumb;
    cpu.regs.pc = target;
}

const test_bxns = @This();

const test_Instr = chip_root.core.cpu.instr.Instr;

const State = chip_root.core.banked.State;

fn claims(hw1: u16) bool {
    return test_bxns.group.decode(.{ .address = 0, .hw1 = hw1, .size = 2 }) != null;
}

fn at(hw1: u16) test_Instr {
    return .{ .address = fixture.code, .hw1 = hw1, .size = 2 };
}

test "BXNS claims every Rm but SP and PC, and leaves BX and BLXNS" {
    try std.testing.expect(claims(0x4704)); // bxns r0
    try std.testing.expect(claims(0x4774)); // bxns lr
    try std.testing.expect(!claims(0x476C)); // bxns sp
    try std.testing.expect(!claims(0x477C)); // bxns pc
    try std.testing.expect(!claims(0x4700)); // bx r0
    try std.testing.expect(!claims(0x4784)); // blxns r0
    try std.testing.expect(test_bxns.group.decode(.{ .address = 0, .hw1 = 0x4704, .hw2 = 0, .size = 4 }) == null);
}

test "BXNS to a target with bit 0 clear switches to Non-secure and banks the stack" {
    var ram: fixture.Ram = .{};
    var cpu = try fixture.boot(&ram);
    cpu.banked.other.msp = fixture.base + 0x280;
    cpu.regs.low[0] = fixture.handler;
    try test_bxns.group.decode(at(0x4704)).?(&cpu, at(0x4704));
    try std.testing.expectEqual(State.non_secure, cpu.banked.current);
    try std.testing.expectEqual(fixture.handler, cpu.regs.pc);
    try std.testing.expectEqual(fixture.base + 0x280, cpu.regs.sp());
    try std.testing.expectEqual(fixture.msp_top, cpu.banked.other.msp);
}

test "BXNS trades the masks and banked CONTROL bits with the Non-secure bank" {
    var ram: fixture.Ram = .{};
    var cpu = try fixture.boot(&ram);
    cpu.regs.primask = 1;
    cpu.regs.basepri = 0x40;
    cpu.regs.control = 1; // nPRIV, Secure
    cpu.banked.other.faultmask = 1;
    cpu.banked.other.control = 2; // SPSEL, Non-secure
    cpu.banked.other.psp = fixture.base + 0x2C0;
    cpu.regs.low[0] = fixture.handler;
    try test_bxns.group.decode(at(0x4704)).?(&cpu, at(0x4704));
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.primask);
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.basepri);
    try std.testing.expectEqual(@as(u32, 1), cpu.regs.faultmask);
    try std.testing.expectEqual(@as(u32, 2), cpu.regs.control & 3);
    try std.testing.expectEqual(fixture.base + 0x2C0, cpu.regs.sp()); // Thread mode on PSP_NS
    try std.testing.expectEqual(@as(u32, 1), cpu.banked.other.primask);
    try std.testing.expectEqual(@as(u32, 1), cpu.banked.other.control & 3);
}

test "BXNS to a target with bit 0 set stays Secure and branches like BX" {
    var ram: fixture.Ram = .{};
    var cpu = try fixture.boot(&ram);
    cpu.regs.lr = fixture.handler | 1;
    try test_bxns.group.decode(at(0x4774)).?(&cpu, at(0x4774));
    try std.testing.expectEqual(State.secure, cpu.banked.current);
    try std.testing.expectEqual(fixture.handler, cpu.regs.pc);
    try std.testing.expectEqual(fixture.msp_top, cpu.regs.sp());
}

test "BXNS in Non-secure state is UNDEFINED" {
    var ram: fixture.Ram = .{};
    var cpu = try fixture.boot(&ram);
    cpu.banked.switchTo(&cpu.regs, .non_secure);
    try std.testing.expectError(error.Undefined, test_bxns.group.decode(at(0x4704)).?(&cpu, at(0x4704)));
}

test "BXNS to FNC_RETURN or Handler EXC_RETURN with bit 0 clear arms the return" {
    var ram: fixture.Ram = .{};
    var cpu = try fixture.boot(&ram);
    cpu.regs.lr = 0xFEFF_FFFE; // FNC_RETURN after SG cleared bit 0
    try test_bxns.group.decode(at(0x4774)).?(&cpu, at(0x4774));
    try std.testing.expectEqual(State.non_secure, cpu.banked.current);
    try std.testing.expectEqual(@as(?u32, 0xFEFF_FFFE), cpu.regs.fnc_return);

    var cpu2 = try fixture.boot(&ram);
    cpu2.regs.xpsr |= 16; // Handler mode
    cpu2.regs.lr = 0xFFFF_FFB8; // Non-secure EXC_RETURN (ES=0)
    try test_bxns.group.decode(at(0x4774)).?(&cpu2, at(0x4774));
    try std.testing.expectEqual(State.non_secure, cpu2.banked.current);
    try std.testing.expectEqual(@as(?u32, 0xFFFF_FFB8), cpu2.regs.exc_return);
}
