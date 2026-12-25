//! Where the Zig core asks which security state an address belongs to
//! (RA8EMU-357).
//!
//! The board builds one from src/chip/periph/sau/attribution.zig, which combines the SAU
//! with the IDAU. A core with no source treats every address as Secure, the
//! way it behaved before this seam existed, so nothing changes for a board
//! that does not set one.
//!
//! The source answers for a Non-secure fetch: an exempt address takes the
//! accessing state, so it should answer non_secure.
const std = @import("std");

const Instr = @import("instr.zig").Instr;
const sau_attr = @import("../../periph/sau/attribution.zig");
const sg = @import("ops/sg.zig");
const tt = @import("../tt.zig");

const chip_root = @import("../../root.zig");
const fixture = @import("exception/test_ram.zig");

pub const State = sau_attr.State;

pub const Attribution = struct {
    context: *anyopaque,
    stateFn: *const fn (context: *anyopaque, address: u32) State,
    /// The TT_RESP word for `target` (RA8EMU-352). A source without one
    /// answers every address as Secure, the way the core did before.
    respondFn: ?*const fn (context: *anyopaque, target: u32, secure: bool) u32 = null,

    pub fn of(self: Attribution, address: u32) State {
        return self.stateFn(self.context, address);
    }
};

/// The state `address` belongs to, or Secure when there is no source.
pub fn state(source: ?Attribution, address: u32) State {
    return if (source) |s| s.of(address) else .secure;
}

/// What TT answers for `target`. With no source every address is Secure;
/// the MPU half is the disabled-MPU answer, R and RW set, as in src/chip/core/tt.zig.
pub fn respond(source: ?Attribution, target: u32, secure: bool) u32 {
    if (source) |s| if (s.respondFn) |answer| return answer(s.context, target, secure);
    const word = tt.field.r | tt.field.rw;
    return if (secure) word | tt.field.s else word;
}

/// Whether Non-secure code may not run what it fetched (RA8EMU-359): Secure
/// memory refuses every instruction, Non-secure callable memory everything
/// but SG. The core takes SecureFault INVEP instead of running it.
pub fn refusesEntry(source: ?Attribution, instr: Instr) bool {
    const s = source orelse return false;
    const first = s.of(instr.address);
    const second = if (instr.size == 4) s.of(instr.address +% 2) else first;
    return switch (first) {
        .non_secure => second != .non_secure,
        .secure => true,
        .callable => !isSg(instr) or second != .callable,
    };
}

/// Whether Secure code may not run what it fetched (RA8EMU-473): a fetch
/// from Non-secure memory while the core is still Secure means a branch
/// reached it without BXNS, BLXNS or an exception return switching state,
/// so the core takes SecureFault INVTRAN instead (DDI0553A.k, SFSR.INVTRAN).
/// Exempt ranges take the accessing state, so they never count.
pub fn refusesTransition(source: ?Attribution, address: u32) bool {
    const s = source orelse return false;
    if (sau_attr.isExempt(address)) return false;
    return s.of(address) == .non_secure;
}

/// Same as `refusesTransition`, checking both halfwords of a 32-bit fetch.
pub fn refusesTransitionInstr(source: ?Attribution, instr: Instr) bool {
    if (refusesTransition(source, instr.address)) return true;
    return instr.size == 4 and refusesTransition(source, instr.address +% 2);
}

fn isSg(instr: Instr) bool {
    return instr.size == 4 and instr.hw1 == sg.encoding and instr.hw2 == sg.encoding;
}

const memmap = chip_root.core.memmap;

const attribution = @This();

const Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Instr = chip_root.core.cpu.instr.Instr;

const test_State = attribution.State;

const secure_handler: u32 = fixture.base + 0x1C0;

const securefaultena: u32 = 1 << 19;

const sfsr: u32 = 0xE000_EDE4;

const invep: u32 = 1 << 0;

const ns_sp: u32 = fixture.base + 0x280;

const test_sg: u16 = 0xE97F;

const nop: u16 = 0xBF00;

/// Answers one state for every address.
const Fixed = struct {
    state: test_State,

    fn of(context: *anyopaque, address: u32) test_State {
        _ = address;
        const self: *Fixed = @ptrCast(@alignCast(context));
        return self.state;
    }

    fn source(self: *Fixed) attribution.Attribution {
        return .{ .context = self, .stateFn = of };
    }
};

const wide_sg: test_Instr = .{ .address = 0, .hw1 = test_sg, .hw2 = test_sg, .size = 4 };

const narrow_nop: test_Instr = .{ .address = 0, .hw1 = nop, .size = 2 };

test "no source means every address is Secure and nothing is refused" {
    try std.testing.expectEqual(test_State.secure, attribution.state(null, 0x1000));
    try std.testing.expect(!attribution.refusesEntry(null, narrow_nop));
}

test "Secure memory refuses everything, NSC everything but SG, Non-secure nothing" {
    var fixed: Fixed = .{ .state = .secure };
    try std.testing.expect(attribution.refusesEntry(fixed.source(), wide_sg));
    try std.testing.expect(attribution.refusesEntry(fixed.source(), narrow_nop));
    fixed.state = .callable;
    try std.testing.expect(!attribution.refusesEntry(fixed.source(), wide_sg));
    try std.testing.expect(attribution.refusesEntry(fixed.source(), narrow_nop));
    fixed.state = .non_secure;
    try std.testing.expect(!attribution.refusesEntry(fixed.source(), narrow_nop));
}

/// A booted core in Non-secure state at fixture.code, with `fixed` as the
/// attribution, SecureFault enabled and a NOP at the PC.
fn nonSecure(ram: *fixture.Ram, fixed: *Fixed) !Cpu {
    ram.putWord(memmap.scb.shcsr, securefaultena);
    ram.putWord(fixture.base + 7 * 4, secure_handler | 1);
    ram.putHalf(fixture.code, nop);
    var cpu = try fixture.boot(ram);
    cpu.attribution = fixed.source();
    cpu.banked.switchTo(&cpu.regs, .non_secure);
    cpu.regs.setSp(ns_sp);
    return cpu;
}

fn expectInvep(ram: *fixture.Ram, cpu: *Cpu) !void {
    try std.testing.expectEqual(@as(?chip_root.core.cpu.cpu.Stop, null), cpu.step());
    try std.testing.expectEqual(secure_handler, cpu.regs.pc);
    try std.testing.expectEqual(@as(u32, 7), cpu.regs.xpsr & 0x1FF);
    try std.testing.expectEqual(invep, ram.word(sfsr));
    // SecureFault is taken Secure (RA8EMU-168), so the frame holding the
    // refused instruction as its return address is on the Non-secure stack.
    try std.testing.expectEqual(.secure, cpu.banked.current);
    try std.testing.expectEqual(fixture.code, ram.word(cpu.banked.other.msp + 24));
    try std.testing.expectEqual(@as(u64, 0), cpu.retired);
}

test "a Non-secure branch into Secure code takes INVEP instead of running it" {
    var ram: fixture.Ram = .{};
    var fixed: Fixed = .{ .state = .secure };
    var cpu = try nonSecure(&ram, &fixed);
    try expectInvep(&ram, &cpu);
}

test "a Non-secure branch into NSC that lands on something other than SG takes INVEP" {
    var ram: fixture.Ram = .{};
    var fixed: Fixed = .{ .state = .callable };
    var cpu = try nonSecure(&ram, &fixed);
    try expectInvep(&ram, &cpu);
}

test "a Non-secure fetch from Non-secure memory runs as before" {
    var ram: fixture.Ram = .{};
    var fixed: Fixed = .{ .state = .non_secure };
    var cpu = try nonSecure(&ram, &fixed);
    try std.testing.expectEqual(@as(?chip_root.core.cpu.cpu.Stop, null), cpu.step());
    try std.testing.expectEqual(fixture.code + 2, cpu.regs.pc);
    try std.testing.expectEqual(@as(u64, 1), cpu.retired);
    try std.testing.expectEqual(@as(u32, 0), ram.word(sfsr));
}

test "a Secure core is never checked" {
    var ram: fixture.Ram = .{};
    var fixed: Fixed = .{ .state = .secure };
    var cpu = try nonSecure(&ram, &fixed);
    cpu.banked.switchTo(&cpu.regs, .secure);
    try std.testing.expectEqual(@as(?chip_root.core.cpu.cpu.Stop, null), cpu.step());
    try std.testing.expectEqual(fixture.code + 2, cpu.regs.pc);
}

const invtran: u32 = 1 << 4;

test "a Secure core fetching Non-secure memory takes INVTRAN instead of running it" {
    var ram: fixture.Ram = .{};
    var fixed: Fixed = .{ .state = .non_secure };
    var cpu = try nonSecure(&ram, &fixed);
    cpu.banked.switchTo(&cpu.regs, .secure);
    try std.testing.expectEqual(@as(?chip_root.core.cpu.cpu.Stop, null), cpu.step());
    try std.testing.expectEqual(secure_handler, cpu.regs.pc);
    try std.testing.expectEqual(@as(u32, 7), cpu.regs.xpsr & 0x1FF);
    try std.testing.expectEqual(invtran, ram.word(sfsr));
    try std.testing.expectEqual(@as(u64, 0), cpu.retired);
}

test "INVTRAN never fires without a source, on exempt ranges, or from NSC" {
    var fixed: Fixed = .{ .state = .non_secure };
    try std.testing.expect(!attribution.refusesTransition(null, fixture.code));
    try std.testing.expect(!attribution.refusesTransition(fixed.source(), 0xE000_E000));
    try std.testing.expect(attribution.refusesTransition(fixed.source(), fixture.code));
    fixed.state = .callable;
    try std.testing.expect(!attribution.refusesTransition(fixed.source(), fixture.code));
}

test "32-bit fetch straddling a security boundary faults INVEP and INVTRAN" {
    const Split = struct {
        low: test_State,
        high: test_State,
        split: u32,

        fn of(context: *anyopaque, address: u32) test_State {
            const self: *@This() = @ptrCast(@alignCast(context));
            return if (address < self.split) self.low else self.high;
        }

        fn source(self: *@This()) attribution.Attribution {
            return .{ .context = self, .stateFn = of };
        }
    };
    const wide_nop: test_Instr = .{ .address = 0x1000_00FE, .hw1 = 0xF3AF, .hw2 = 0x8000, .size = 4 };
    var ns_to_s: Split = .{ .low = .non_secure, .high = .secure, .split = 0x1000_0100 };
    try std.testing.expect(attribution.refusesEntry(ns_to_s.source(), wide_nop));

    const straddling_sg: test_Instr = .{ .address = 0x1000_00FE, .hw1 = test_sg, .hw2 = test_sg, .size = 4 };
    var nsc_to_s: Split = .{ .low = .callable, .high = .secure, .split = 0x1000_0100 };
    try std.testing.expect(attribution.refusesEntry(nsc_to_s.source(), straddling_sg));

    var s_to_ns: Split = .{ .low = .secure, .high = .non_secure, .split = 0x1000_0100 };
    try std.testing.expect(attribution.refusesTransitionInstr(s_to_ns.source(), wide_nop));
    const narrow_ok: test_Instr = .{ .address = 0x1000_00FE, .hw1 = nop, .size = 2 };
    try std.testing.expect(!attribution.refusesTransitionInstr(s_to_ns.source(), narrow_ok));
}
