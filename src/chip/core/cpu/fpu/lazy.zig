//! PreserveFPState() (RA8EMU-163): the deferred half of lazy FP stacking.
//! With FPCCR.LSPEN set, exception entry reserves the FP part of the frame
//! and records its address in FPCAR with FPCCR.LSPACT set; the first FP
//! instruction that runs afterwards writes S0-S15, FPSCR and (Armv8.1-M
//! with MVE) VPR into that space and clears LSPACT. Offsets are from FPCAR,
//! per the Arm ARM (DDI0553) extended frame: S0 at 0, FPSCR at 0x40, VPR at
//! 0x44.
//!
//! The push is made in the Security state FPCCR.S recorded, not the running
//! one (RA8EMU-475): a Non-secure context (S clear) may only land in
//! Non-secure memory, and anything else is LSPERR, a SecureFault that
//! reports FPCAR in SFAR. A Secure context may land anywhere, so the data
//! gate, which judges by the running state, is held off for the push.
//!
//! Not modelled yet: the privilege and MPU checks PreserveFPState makes
//! with FPCCR.USER/THREAD, faults during lazy stacking (the *RDY bits),
//! SPLIMVIOL. A Secure context (FPCCR.S) with FPCCR.TS set also writes
//! S16-S31 from 0x48 (RA8EMU-165).
const std = @import("std");

const bus = @import("../bus.zig");
const State = @import("state.zig").State;

const chip_root = @import("../../../root.zig");
const fixture = @import("../exception/test_ram.zig");

pub const offset = struct {
    pub const s0: u32 = 0x00;
    pub const fpscr: u32 = 0x40;
    pub const vpr: u32 = 0x44;
    pub const s16: u32 = 0x48;
};

/// Lazy preservation is pending: entry reserved the space, nothing wrote it.
pub fn pending(state: *const State) bool {
    return state.context.fpccr.lspact == 1;
}

/// LazyPreserveError: a Non-secure context's push reached memory that is
/// not Non-secure; the core takes it as SecureFault LSPERR.
pub const Error = bus.Error || error{LazyPreserveError};

/// Write the FP context into the space FPCAR names and clear LSPACT. When
/// the entry that armed it hit the stack limit (FPCCR.SPLIMVIOL) nothing is
/// written: the space was never reserved (RA8EMU-621).
pub fn preserve(to: bus.Bus, state: *State) Error!void {
    if (state.context.fpccr.splimviol == 1) {
        state.context.fpccr.lspact = 0;
        return;
    }
    const gate = to.gate orelse return write(to, state);
    if (state.context.fpccr.s == 0 and !nonSecure(gate.source, state.context.fpcar)) {
        return error.LazyPreserveError;
    }
    const was = gate.armed;
    gate.armed = false;
    defer gate.armed = was;
    return write(to, state);
}

/// Whether the whole space at `at` is Non-secure. Regions are 32-byte
/// granular and the space is 0x48 bytes, so both ends and the middle cover it.
fn nonSecure(source: anytype, at: u32) bool {
    for ([_]u32{ at, at +% 0x20, at +% offset.vpr }) |word| {
        if (source.of(word) != .non_secure) return false;
    }
    return true;
}

fn write(to: bus.Bus, state: *State) bus.Error!void {
    const at = state.context.fpcar;
    for (0..16) |i| {
        const n: u5 = @intCast(i);
        try putWord(to, at +% offset.s0 +% @as(u32, n) * 4, state.bank.readS(n));
    }
    try putWord(to, at +% offset.fpscr, state.fpscr.bits());
    try putWord(to, at +% offset.vpr, @bitCast(state.vpr));
    if (state.context.fpccr.ts == 1 and state.context.fpccr.s == 1) {
        for (16..32) |i| {
            const n: u5 = @intCast(i);
            try putWord(to, at +% offset.s16 +% @as(u32, n - 16) * 4, state.bank.readS(n));
        }
    }
    state.context.fpccr.lspact = 0;
}

fn putWord(to: bus.Bus, address: u32, value: u32) bus.Error!void {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, value, .little);
    try to.write(address, &bytes);
}

const lazy = @This();

const test_State = chip_root.core.cpu.fpu.state.State;

fn sample() test_State {
    var s: test_State = .{};
    for (0..16) |i| {
        s.bank.writeS(@intCast(i), 0x3F80_0000 + @as(u32, @intCast(i)));
    }
    s.bank.writeS(16, 0xDEAD_BEEF);
    s.fpscr = @bitCast(@as(u32, 0x8004_0001));
    s.vpr = @bitCast(@as(u32, 0x0021_00FF));
    return s;
}

test "nothing is pending out of reset" {
    const s: test_State = .{};
    try std.testing.expect(!lazy.pending(&s));
}

test "preserve writes S0-S15, FPSCR and VPR at FPCAR and clears LSPACT" {
    var ram: fixture.Ram = .{};
    var s = sample();
    const at = fixture.msp_top - 0x48;
    s.context.writeFpcar(at);
    s.context.fpccr.lspact = 1;
    try std.testing.expect(lazy.pending(&s));
    try lazy.preserve(ram.view(), &s);
    try std.testing.expect(!lazy.pending(&s));
    try std.testing.expectEqual(@as(u32, 0x3F80_0000), ram.word(at));
    try std.testing.expectEqual(@as(u32, 0x3F80_000F), ram.word(at + 0x3C));
    try std.testing.expectEqual(@as(u32, 0x8004_0001), ram.word(at + 0x40));
    try std.testing.expectEqual(@as(u32, 0x0021_00FF), ram.word(at + 0x44));
}

test "SPLIMVIOL: preserve writes nothing but still clears LSPACT" {
    var ram: fixture.Ram = .{};
    var s = sample();
    const at = fixture.msp_top - 0x48;
    s.context.writeFpcar(at);
    s.context.fpccr.lspact = 1;
    s.context.fpccr.splimviol = 1;
    try lazy.preserve(ram.view(), &s);
    try std.testing.expect(!lazy.pending(&s));
    try std.testing.expectEqual(@as(u32, 0), ram.word(at));
    try std.testing.expectEqual(@as(u32, 0), ram.word(at + 0x40));
}

test "S16 and up stay out of the non-Secure frame" {
    var ram: fixture.Ram = .{};
    var s = sample();
    const at = fixture.msp_top - 0x48;
    s.context.writeFpcar(at - 8);
    ram.putWord(at - 8 + 0x48, 0x1234_5678);
    s.context.fpccr.lspact = 1;
    try lazy.preserve(ram.view(), &s);
    try std.testing.expectEqual(@as(u32, 0x1234_5678), ram.word(at - 8 + 0x48));
}

test "an unmapped FPCAR is a bus error and LSPACT stays set" {
    var ram: fixture.Ram = .{};
    var s = sample();
    s.context.writeFpcar(0x1000_0000);
    s.context.fpccr.lspact = 1;
    try std.testing.expectError(error.Unmapped, lazy.preserve(ram.view(), &s));
    try std.testing.expect(lazy.pending(&s));
}

test "a Secure context with FPCCR.TS also writes S16-S31 from 0x48" {
    var ram: fixture.Ram = .{};
    var s = sample();
    for (16..32) |i| {
        s.bank.writeS(@intCast(i), 0x4000_0000 + @as(u32, @intCast(i)));
    }
    const at = fixture.msp_top - 0x88;
    s.context.writeFpcar(at);
    s.context.fpccr.lspact = 1;
    s.context.fpccr.s = 1;
    s.context.fpccr.ts = 1;
    try lazy.preserve(ram.view(), &s);
    try std.testing.expectEqual(@as(u32, 0x0021_00FF), ram.word(at + 0x44));
    try std.testing.expectEqual(@as(u32, 0x4000_0010), ram.word(at + 0x48));
    try std.testing.expectEqual(@as(u32, 0x4000_001F), ram.word(at + 0x84));
}

const cpu_mod = chip_root.core.cpu.cpu;

const Gate = cpu_mod.data_gate.Gate;

/// Everything from here up is Secure; below it is Non-secure.
const secure_from: u32 = fixture.base + 0x300;

const Split = struct {
    fn of(context: *anyopaque, address: u32) cpu_mod.attribution.State {
        _ = context;
        return if (address >= secure_from) .secure else .non_secure;
    }

    fn source(self: *Split) cpu_mod.attribution.Attribution {
        return .{ .context = self, .stateFn = of };
    }
};

/// A pending push at `at` for a context of security `s`, behind an armed
/// gate while Non-secure code runs.
fn behindGate(ram: *fixture.Ram, gate: *Gate, at: u32, s: u1) !void {
    var state = sample();
    state.context.writeFpcar(at);
    state.context.fpccr.lspact = 1;
    state.context.fpccr.s = s;
    var view = ram.view();
    view.gate = gate;
    gate.armed = true;
    const result = lazy.preserve(view, &state);
    try std.testing.expect(gate.armed);
    try std.testing.expectEqual(std.meta.isError(result), lazy.pending(&state));
    return result;
}

test "a Non-secure context's push into Secure memory is LSPERR and writes nothing" {
    var ram: fixture.Ram = .{};
    var split: Split = .{};
    var current: chip_root.core.banked.State = .non_secure;
    var gate: Gate = .{ .source = split.source(), .current = &current };
    try std.testing.expectError(error.LazyPreserveError, behindGate(&ram, &gate, secure_from, 0));
    try std.testing.expectEqual(@as(u32, 0), ram.word(secure_from));
    // Only its far end Secure is refused too.
    try std.testing.expectError(error.LazyPreserveError, behindGate(&ram, &gate, secure_from - 0x40, 0));
    // Secure code running does not change whose push it is.
    current = .secure;
    try std.testing.expectError(error.LazyPreserveError, behindGate(&ram, &gate, secure_from, 0));
}

test "a Non-secure context's push into Non-secure memory lands" {
    var ram: fixture.Ram = .{};
    var split: Split = .{};
    var current: chip_root.core.banked.State = .non_secure;
    var gate: Gate = .{ .source = split.source(), .current = &current };
    const at = secure_from - 0x48;
    try behindGate(&ram, &gate, at, 0);
    try std.testing.expectEqual(@as(u32, 0x3F80_0000), ram.word(at));
}

test "a Secure context's push lands in Secure memory while Non-secure code runs" {
    var ram: fixture.Ram = .{};
    var split: Split = .{};
    var current: chip_root.core.banked.State = .non_secure;
    var gate: Gate = .{ .source = split.source(), .current = &current };
    try behindGate(&ram, &gate, secure_from, 1);
    try std.testing.expectEqual(@as(u32, 0x3F80_0000), ram.word(secure_from));
    try std.testing.expectEqual(@as(u32, 0x0021_00FF), ram.word(secure_from + 0x44));
}
