//! SG (T1, 0xE97F 0xE97F), the Secure Gateway at a Non-secure callable entry
//! point (RA8EMU-357).
//!
//! Following the Armv8-M SG pseudocode and the fetch-time security check:
//!   * in Secure state SG is a NOP;
//!   * in Non-secure state, fetched from Non-secure memory, it is a NOP too;
//!   * in Non-secure state, fetched from Non-secure callable memory, the core
//!     becomes Secure: the banked registers swap through Banked.switchTo and
//!     LR bit 0 is cleared, so a BXNS LR at the end of the Secure function
//!     returns to Non-secure state;
//!   * in Non-secure state, fetched from Secure memory that is not callable,
//!     it is a SecureFault with SFSR.INVEP.
//!
//! The attribution comes from Cpu.attribution; with none set every address
//! is Secure, so the Non-secure cases only arise once a board supplies one.
const std = @import("std");

const attribution = @import("../attribution.zig");
const Cpu = @import("../cpu.zig").Cpu;
const Instr = @import("../instr.zig").Instr;
const op = @import("../op.zig");

const chip_root = @import("../../../root.zig");
const fixture = @import("../exception/test_ram.zig");

/// Both halfwords of SG.
pub const encoding: u16 = 0xE97F;

pub const group: op.Group = .{ .name = "sg", .decode = decode, .oracle = false };

fn decode(instr: Instr) ?op.Exec {
    if (instr.size != 4 or instr.hw1 != encoding or instr.hw2 != encoding) return null;
    return gateway;
}

fn gateway(cpu: *Cpu, instr: Instr) op.Error!void {
    if (cpu.banked.current == .secure) return;
    switch (attribution.state(cpu.attribution, instr.address)) {
        .non_secure => {},
        .callable => {
            cpu.banked.switchTo(&cpu.regs, .secure);
            cpu.regs.lr &= ~@as(u32, 1);
        },
        .secure => return error.InvalidEntry,
    }
}

const sg = @This();

const memmap = chip_root.core.memmap;

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Instr = chip_root.core.cpu.instr.Instr;

const Attribution = chip_root.core.cpu.cpu.attribution.Attribution;

const State = chip_root.core.cpu.cpu.attribution.State;

const secure_handler: u32 = fixture.base + 0x1C0;

const securefaultena: u32 = 1 << 19;

const sfsr: u32 = 0xE000_EDE4;

const invep: u32 = 1 << 0;

const ns_sp: u32 = fixture.base + 0x280;

/// Answers one state for every address.
const Fixed = struct {
    state: State,

    fn of(context: *anyopaque, address: u32) State {
        _ = address;
        const self: *Fixed = @ptrCast(@alignCast(context));
        return self.state;
    }

    fn source(self: *Fixed) Attribution {
        return .{ .context = self, .stateFn = of };
    }
};

fn at(address: u32) test_Instr {
    return .{ .address = address, .hw1 = sg.encoding, .hw2 = sg.encoding, .size = 4 };
}

/// A booted core in Non-secure state on its own stack, with `fixed` as the
/// attribution and an LR that has bit 0 set.
fn nonSecure(ram: *fixture.Ram, fixed: *Fixed) !test_Cpu {
    var cpu = try fixture.boot(ram);
    cpu.attribution = fixed.source();
    cpu.banked.switchTo(&cpu.regs, .non_secure);
    cpu.regs.setSp(ns_sp);
    cpu.regs.lr = fixture.handler | 1;
    return cpu;
}

fn run(cpu: *test_Cpu, instr: test_Instr) !void {
    try sg.group.decode(instr).?(cpu, instr);
}

test "SG claims only 0xE97F 0xE97F" {
    try std.testing.expect(sg.group.decode(at(0)) != null);
    try std.testing.expect(sg.group.decode(.{ .address = 0, .hw1 = 0xE97F, .hw2 = 0xE97E, .size = 4 }) == null);
    try std.testing.expect(sg.group.decode(.{ .address = 0, .hw1 = 0xE97F, .size = 2 }) == null);
}

test "SG in Secure state is a NOP" {
    var ram: fixture.Ram = .{};
    var cpu = try fixture.boot(&ram);
    const sp = cpu.regs.sp();
    cpu.regs.lr = fixture.handler | 1;
    try run(&cpu, at(fixture.code));
    try std.testing.expectEqual(chip_root.core.banked.State.secure, cpu.banked.current);
    try std.testing.expectEqual(fixture.handler | 1, cpu.regs.lr);
    try std.testing.expectEqual(sp, cpu.regs.sp());
}

test "SG at a callable address makes a Non-secure core Secure and banks the stack" {
    var ram: fixture.Ram = .{};
    var fixed: Fixed = .{ .state = .callable };
    var cpu = try nonSecure(&ram, &fixed);
    try run(&cpu, at(fixture.code));
    try std.testing.expectEqual(chip_root.core.banked.State.secure, cpu.banked.current);
    // LR bit 0 clear, so BXNS LR goes back to Non-secure state.
    try std.testing.expectEqual(fixture.handler, cpu.regs.lr);
    // The Secure stack is back; the Non-secure one is parked in the bank.
    try std.testing.expectEqual(fixture.msp_top, cpu.regs.sp());
    try std.testing.expectEqual(ns_sp, cpu.banked.other.msp);
}

test "SG fetched from Non-secure memory by a Non-secure core is a NOP" {
    var ram: fixture.Ram = .{};
    var fixed: Fixed = .{ .state = .non_secure };
    var cpu = try nonSecure(&ram, &fixed);
    try run(&cpu, at(fixture.code));
    try std.testing.expectEqual(chip_root.core.banked.State.non_secure, cpu.banked.current);
    try std.testing.expectEqual(fixture.handler | 1, cpu.regs.lr);
    try std.testing.expectEqual(ns_sp, cpu.regs.sp());
}

test "SG fetched from Secure memory by a Non-secure core is refused" {
    var ram: fixture.Ram = .{};
    var fixed: Fixed = .{ .state = .secure };
    var cpu = try nonSecure(&ram, &fixed);
    try std.testing.expectError(error.InvalidEntry, run(&cpu, at(fixture.code)));
    try std.testing.expectEqual(chip_root.core.banked.State.non_secure, cpu.banked.current);
}

test "stepping SG outside NSC takes SecureFault INVEP on the SG itself" {
    var ram: fixture.Ram = .{};
    ram.putWord(memmap.scb.shcsr, securefaultena);
    ram.putWord(fixture.base + 7 * 4, secure_handler | 1);
    ram.putHalf(fixture.code, sg.encoding);
    ram.putHalf(fixture.code + 2, sg.encoding);
    var fixed: Fixed = .{ .state = .secure };
    var cpu = try nonSecure(&ram, &fixed);
    try std.testing.expectEqual(@as(?chip_root.core.cpu.cpu.Stop, null), cpu.step());
    try std.testing.expectEqual(secure_handler, cpu.regs.pc);
    try std.testing.expectEqual(@as(u32, 7), cpu.regs.xpsr & 0x1FF);
    try std.testing.expectEqual(invep, ram.word(sfsr));
    // SecureFault is taken Secure (RA8EMU-168): the frame is on the
    // Non-secure stack, parked in the other bank.
    try std.testing.expectEqual(fixture.code, ram.word(cpu.banked.other.msp + 24));
}

test "SG leaves a Secure stack below its own limit alone (RA8EMU-395)" {
    var ram: fixture.Ram = .{};
    ram.putHalf(fixture.code, sg.encoding);
    ram.putHalf(fixture.code + 2, sg.encoding);
    var fixed: Fixed = .{ .state = .callable };
    var cpu = try nonSecure(&ram, &fixed);
    // A Secure PSP the gateway never touches, under a PSPLIM_S above it.
    cpu.banked.other.psp = fixture.base + 0x40;
    cpu.banked.other.psplim = fixture.base + 0x100;
    try std.testing.expectEqual(@as(?chip_root.core.cpu.cpu.Stop, null), cpu.step());
    try std.testing.expectEqual(chip_root.core.banked.State.secure, cpu.banked.current);
    try std.testing.expectEqual(fixture.code + 4, cpu.regs.pc);
    try std.testing.expectEqual(@as(u32, 0), ram.word(memmap.scb.cfsr));
    try std.testing.expectEqual(ns_sp, cpu.banked.other.msp);
}
