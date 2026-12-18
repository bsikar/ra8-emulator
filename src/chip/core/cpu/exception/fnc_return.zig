//! FunctionReturn() (RA8EMU-167): the way back from a Non-secure callee a
//! BLXNS called. A branch to FNC_RETURN pops the frame BLXNS left on the
//! Secure stack for the current mode (MSP_S in Handler mode, else the one
//! CONTROL_S.SPSEL picks): the return address, then a partial RETPSR with
//! IPSR and SFPA at bit 20.
//!
//! The frame must agree with the mode: Thread mode with RETPSR.Exception
//! zero, or Handler mode (IPSR 1, as BLXNS left it) with it nonzero.
//! Anything else is a UsageFault INVPC in the current state, as the Arm ARM
//! (DDI0553) pseudocode has it, and the frame stays. A good frame restores
//! IPSR and CONTROL_S.SFPA, moves the stack past it, makes the core Secure
//! and branches, bit 0 of the address becoming EPSR.T.
const std = @import("std");

const bus = @import("../bus.zig");
const Cpu = @import("../cpu.zig").Cpu;
const regs = @import("../regs.zig");

const chip_root = @import("../../../root.zig");
const fixture = @import("test_ram.zig");

const xpsr_bits = regs.xpsr_bits;
const control_bits = regs.control_bits;

/// RETPSR.SFPA in the frame BLXNS pushes.
pub const retpsr_sfpa: u32 = 1 << 20;

pub const Error = bus.Error || error{InconsistentFrame};

pub fn from(cpu: *Cpu) Error!void {
    const ipsr = cpu.regs.xpsr & xpsr_bits.ipsr;
    const secure = cpu.banked.bank(&cpu.regs, .secure);
    const process = ipsr == 0 and secure.control & control_bits.spsel != 0;
    const frame = if (process) secure.psp else secure.msp;
    const target = try cpu.bus.readWord(frame);
    const retpsr = try cpu.bus.readWord(frame +% 4);
    const exception = retpsr & xpsr_bits.ipsr;
    if (!consistent(ipsr, exception)) return error.InconsistentFrame;
    cpu.banked.switchTo(&cpu.regs, .secure);
    if (process) cpu.regs.setPsp(frame +% 8) else cpu.regs.setMsp(frame +% 8);
    cpu.regs.xpsr = (cpu.regs.xpsr & ~xpsr_bits.ipsr) | exception;
    if (retpsr & retpsr_sfpa != 0) {
        cpu.regs.control |= control_bits.sfpa;
    } else {
        cpu.regs.control &= ~control_bits.sfpa;
    }
    const thumb = xpsr_bits.thumb;
    cpu.regs.xpsr = if (target & 1 != 0) cpu.regs.xpsr | thumb else cpu.regs.xpsr & ~thumb;
    cpu.regs.pc = target & ~@as(u32, 1);
}

/// Whether a frame's RETPSR.Exception fits the mode the return runs in.
pub fn consistent(ipsr: u32, exception: u32) bool {
    return (ipsr == 0 and exception == 0) or (ipsr == 1 and exception != 0);
}

const fnc_return = @This();

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const State = chip_root.core.banked.State;

const blxns_r0: u16 = 0x4784;

const bx_lr: u16 = 0x4770;

const push_lr: u16 = 0xB500;

const pop_pc: u16 = 0xBD00;

const test_sfpa: u32 = 1 << 3;

const ns_sp: u32 = fixture.base + 0x280;

/// A Secure core at fixture.code about to BLXNS to the Non-secure function
/// at fixture.handler, whose body is `body`.
fn caller(ram: *fixture.Ram, body: []const u16) !test_Cpu {
    ram.putHalf(fixture.code, blxns_r0);
    ram.putHalf(fixture.code + 2, 0xBF00); // nop
    for (body, 0..) |half, i| {
        ram.putHalf(fixture.handler + 2 * @as(u32, @intCast(i)), half);
    }
    var cpu = try fixture.boot(ram);
    cpu.banked.other.msp = ns_sp;
    cpu.regs.low[0] = fixture.handler;
    return cpu;
}

fn steps(cpu: *test_Cpu, n: usize) !void {
    for (0..n) |_| {
        try std.testing.expectEqual(@as(?chip_root.core.cpu.cpu.Stop, null), cpu.step());
    }
}

test "BLXNS then BX LR comes back to Secure after the call with the frame popped" {
    var ram: fixture.Ram = .{};
    var cpu = try caller(&ram, &.{bx_lr});
    try steps(&cpu, 1);
    try std.testing.expectEqual(State.non_secure, cpu.banked.current);
    try std.testing.expectEqual(fixture.msp_top - 8, cpu.banked.other.msp);
    try steps(&cpu, 1);
    try std.testing.expectEqual(State.secure, cpu.banked.current);
    try std.testing.expectEqual(fixture.code + 2, cpu.regs.pc);
    try std.testing.expectEqual(fixture.msp_top, cpu.regs.msp);
    try std.testing.expectEqual(ns_sp, cpu.banked.other.msp);
    try std.testing.expect(cpu.regs.xpsr & chip_root.core.cpu.regs.xpsr_bits.thumb != 0);
    try std.testing.expectEqual(@as(?u32, null), cpu.regs.fnc_return);
    try steps(&cpu, 1); // the nop after the call runs Secure
    try std.testing.expectEqual(fixture.code + 4, cpu.regs.pc);
}

test "POP {PC} to FNC_RETURN returns the same way" {
    var ram: fixture.Ram = .{};
    var cpu = try caller(&ram, &.{ push_lr, pop_pc });
    try steps(&cpu, 3);
    try std.testing.expectEqual(State.secure, cpu.banked.current);
    try std.testing.expectEqual(fixture.code + 2, cpu.regs.pc);
    try std.testing.expectEqual(fixture.msp_top, cpu.regs.msp);
    try std.testing.expectEqual(ns_sp, cpu.banked.other.msp);
}

test "a call from Handler mode gets its IPSR and SFPA back" {
    var ram: fixture.Ram = .{};
    var cpu = try caller(&ram, &.{bx_lr});
    cpu.regs.xpsr |= 11;
    cpu.regs.control |= test_sfpa;
    try steps(&cpu, 1);
    try std.testing.expectEqual(@as(u32, 1), cpu.regs.xpsr & 0x1FF);
    try steps(&cpu, 1);
    try std.testing.expectEqual(State.secure, cpu.banked.current);
    try std.testing.expectEqual(@as(u32, 11), cpu.regs.xpsr & 0x1FF);
    try std.testing.expectEqual(test_sfpa, cpu.regs.control & test_sfpa);
    try std.testing.expectEqual(fixture.code + 2, cpu.regs.pc);
}

test "a frame that disagrees with the mode is refused and stays put" {
    var ram: fixture.Ram = .{};
    var cpu = try caller(&ram, &.{bx_lr});
    try steps(&cpu, 1);
    ram.putWord(fixture.msp_top - 4, 5); // RETPSR claims an exception in Thread mode
    try std.testing.expectError(error.InconsistentFrame, fnc_return.from(&cpu));
    try std.testing.expectEqual(State.non_secure, cpu.banked.current);
    try std.testing.expectEqual(fixture.msp_top - 8, cpu.banked.other.msp);
    try std.testing.expectEqual(fixture.handler, cpu.regs.pc);
}

test "consistency follows the Arm ARM: Thread with 0, or IPSR 1 with nonzero" {
    try std.testing.expect(fnc_return.consistent(0, 0));
    try std.testing.expect(fnc_return.consistent(1, 11));
    try std.testing.expect(!fnc_return.consistent(0, 11));
    try std.testing.expect(!fnc_return.consistent(1, 0));
    try std.testing.expect(!fnc_return.consistent(3, 3));
}

test "only bits 31:24 of 0xFE are FNC_RETURN, in Thread mode too" {
    var r: chip_root.core.cpu.regs.Regs = .{};
    r.bxWritePc(0xFEFF_FFFF);
    try std.testing.expectEqual(@as(?u32, 0xFEFF_FFFF), r.fnc_return);
    r.fnc_return = null;
    r.bxWritePc(0xFFFF_FFF9); // Thread mode: not an exception return either
    try std.testing.expectEqual(@as(?u32, null), r.fnc_return);
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFF8), r.pc);
}
