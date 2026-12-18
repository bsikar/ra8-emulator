//! FPCCR, FPCAR and FPDSCR at 0xE000_EF34/38/3C (RA8EMU-328) and CPACR at
//! 0xE000_ED88 (RA8EMU-353): the SCB words that reach the FP state. CPACR
//! keeps only its CP10 and CP11 fields; the rest read as zero. A word read returns
//! the modelled register; a word write goes through the context's masks.
//! Anything else in the PPB is not this file's, and narrower accesses to
//! these three words are left to plain PPB RAM.
//!
//! Not modelled here: the Secure/Non-secure banking (RA8EMU-165), and the
//! privileged-only rule, since the Zig bus carries no privilege yet.
const std = @import("std");

const State = @import("state.zig").State;

const chip_root = @import("../../../root.zig");

pub const address = struct {
    pub const cpacr: u32 = 0xE000_ED88;
    pub const fpccr: u32 = 0xE000_EF34;
    pub const fpcar: u32 = 0xE000_EF38;
    pub const fpdscr: u32 = 0xE000_EF3C;
};

pub const width: usize = 4;

/// The CPACR bits that exist: CP10 and CP11.
pub const cpacr_mask: u32 = 0x00F0_0000;

pub fn isFpAddress(at: u32) bool {
    return at == address.cpacr or at == address.fpccr or at == address.fpcar or at == address.fpdscr;
}

/// The register at `at` as software reads it, or null when `at` is none
/// of the three.
pub fn read(state: *const State, at: u32) ?u32 {
    return switch (at) {
        address.fpccr => state.context.readFpccr(),
        address.fpcar => state.context.fpcar,
        address.fpdscr => state.context.fpdscr,
        address.cpacr => state.cpacr,
        else => null,
    };
}

/// Write `value` to the register at `at`; false when `at` is none of the
/// three.
pub fn write(state: *State, at: u32, value: u32) bool {
    switch (at) {
        address.fpccr => state.context.writeFpccr(value),
        address.fpcar => state.context.writeFpcar(value),
        address.fpdscr => state.context.writeFpdscr(value),
        address.cpacr => state.cpacr = value & cpacr_mask,
        else => return false,
    }
    return true;
}

const scb = @This();

const test_State = chip_root.core.cpu.fpu.state.State;

const control_bits = chip_root.core.cpu.regs.control_bits;

test "each word reads back what the context holds, through its mask" {
    var state: test_State = .{};
    try std.testing.expect(scb.write(&state, scb.address.fpccr, 0xFFFF_FFFF));
    try std.testing.expect(scb.write(&state, scb.address.fpcar, 0x2000_0107));
    try std.testing.expect(scb.write(&state, scb.address.fpdscr, 0x0340_0000));
    try std.testing.expectEqual(state.context.readFpccr(), scb.read(&state, scb.address.fpccr).?);
    try std.testing.expectEqual(@as(u32, 0x2000_0100), scb.read(&state, scb.address.fpcar).?);
    try std.testing.expectEqual(state.context.fpdscr, scb.read(&state, scb.address.fpdscr).?);
}

test "an FPDSCR write sets the FPSCR the next new context starts with" {
    var state: test_State = .{};
    _ = scb.write(&state, scb.address.fpdscr, 0x0340_0000);
    const control = state.context.touch(
        0,
        .secure,
        &state.fpscr,
        &state.vpr,
    );
    try std.testing.expect(control & control_bits.fpca != 0);
    try std.testing.expectEqual(state.context.fpdscr, state.fpscr.bits());
    try std.testing.expect(state.fpscr.bits() & 0x0340_0000 != 0);
}

test "other addresses are not this file's" {
    var state: test_State = .{};
    try std.testing.expect(scb.read(&state, 0xE000_EF30) == null);
    try std.testing.expect(!scb.write(&state, 0xE000_EF40, 1));
}

test "CPACR keeps CP10 and CP11 and starts with the FPU off" {
    var state: test_State = .{};
    try std.testing.expectEqual(@as(u32, 0), scb.read(&state, scb.address.cpacr).?);
    try std.testing.expect(scb.write(&state, scb.address.cpacr, 0xFFFF_FFFF));
    try std.testing.expectEqual(@as(u32, 0x00F0_0000), scb.read(&state, scb.address.cpacr).?);
    const cpacr = chip_root.core.cpu.fpu.cpacr;
    try std.testing.expectEqual(cpacr.Access.full, cpacr.access(state.cpacr));
}
