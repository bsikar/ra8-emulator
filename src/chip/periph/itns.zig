//! NVIC_ITNS, the Interrupt Target Non-secure registers.
//!
//! With the Security Extension, every external interrupt targets a security
//! state. ITNS holds one bit per line, thirty-two lines to a word: a one
//! sends the line to Non-secure state, a zero keeps it Secure, and reset
//! leaves every line Secure. Only Secure software can program it; from
//! Non-secure state the words read as zero and ignore writes.
//!
//!   NVIC_ITNS[0..15]  0xE000_E380 .. 0xE000_E3BC
//!   (Arm Armv8-M Exception Model User Guide, 107706, NVIC registers)
//!
//! This file answers which state a line targets, from the words as they
//! stand in the PPB. Taking an interrupt in that state (its vector table,
//! its banked stack and masks) and the Non-secure RAZ/WI view both need the
//! core's banked security state (RA8EMU-41).

const std = @import("std");

const nvic = @import("nvic/nvic.zig");

const chip_root = @import("../root.zig");
const fixture = @import("../core/cpu/exception/test_ram.zig");

pub const base: u32 = 0xE000_E380;
/// The last ITNS word the architecture defines.
pub const last: u32 = 0xE000_E3BC;

/// The words this part's lines reach.
pub const words: u32 = (nvic.irq_lines + 31) / 32;

pub const Target = enum { secure, non_secure };

pub const Error = error{NotAnIrq};

/// The ITNS word holding external interrupt `line`.
pub fn wordFor(line: u16) u32 {
    return base + 4 * (@as(u32, line) / 32);
}

/// The bit in that word for `line`.
pub fn bitFor(line: u16) u32 {
    return @as(u32, 1) << @as(u5, @intCast(line % 32));
}

/// The state external interrupt `line` targets on the default 96-line table.
pub fn target(core: anytype, line: u16) !Target {
    return targetWith(core, line, nvic.irq_lines);
}

/// The state external interrupt `line` targets on a core with `irq_lines` lines.
pub fn targetWith(core: anytype, line: u16, irq_lines: u16) !Target {
    if (line >= @min(irq_lines, nvic.max_irq_lines)) return Error.NotAnIrq;
    const word = try core.readWord(wordFor(line));
    return if (word & bitFor(line) != 0) .non_secure else .secure;
}

/// The state exception `number` targets, for an external interrupt.
pub fn targetOf(core: anytype, number: u16) !Target {
    return targetOfWith(core, number, nvic.irq_lines);
}

/// The state exception `number` targets on a core with `irq_lines` lines.
pub fn targetOfWith(core: anytype, number: u16, irq_lines: u16) !Target {
    if (number < nvic.first_irq) return Error.NotAnIrq;
    return targetWith(core, number - nvic.first_irq, irq_lines);
}

const itns = @This();

/// The ITNS words as plain memory.
const Words = struct {
    word: [16]u32 = @splat(0),

    pub fn readWord(self: *Words, address: u32) !u32 {
        return self.word[(address - itns.base) / 4];
    }
};

test "ITNS spans 0xE000_E380 to 0xE000_E3BC, sixteen words" {
    try std.testing.expectEqual(@as(u32, 0xE000_E380), itns.base);
    try std.testing.expectEqual(itns.base + 4 * 15, itns.last);
}

test "this part's 96 lines reach the first three words" {
    try std.testing.expectEqual(@as(u32, 3), itns.words);
    try std.testing.expectEqual(@as(u32, 0xE000_E388), itns.wordFor(95));
}

test "every line targets Secure out of reset" {
    var t_words = Words{};
    try std.testing.expectEqual(itns.Target.secure, try itns.target(&t_words, 0));
    try std.testing.expectEqual(itns.Target.secure, try itns.target(&t_words, 95));
}

test "a set bit sends only its own line to Non-secure" {
    var t_words = Words{};
    t_words.word[1] = itns.bitFor(37);
    try std.testing.expectEqual(itns.Target.non_secure, try itns.target(&t_words, 37));
    try std.testing.expectEqual(itns.Target.secure, try itns.target(&t_words, 36));
    try std.testing.expectEqual(itns.Target.secure, try itns.target(&t_words, 5));
}

test "an exception number maps through the first external line" {
    var t_words = Words{};
    t_words.word[0] = itns.bitFor(0);
    try std.testing.expectEqual(itns.Target.non_secure, try itns.targetOf(&t_words, 16));
    try std.testing.expectError(itns.Error.NotAnIrq, itns.targetOf(&t_words, 15));
}

test "a line past this part's lines is refused" {
    var t_words = Words{};
    try std.testing.expectError(itns.Error.NotAnIrq, itns.target(&t_words, 96));
}

const scs_route = chip_root.core.cpu.board_bus.scs_route;

const cpu_bus = chip_root.core.cpu.bus;

const Cpu = chip_root.core.cpu.cpu.Cpu;

const vtor_ns: u32 = 0xE002_ED08;

const ns_table: u32 = fixture.base + 0x200;

const ns_handler: u32 = fixture.base + 0x1C0;

const Routed = struct {
    ram: fixture.Ram = .{},
    state: ?*const chip_root.core.banked.Banked = null,

    fn view(self: *Routed) cpu_bus.Bus {
        return .{ .ctx = self, .vtable = &.{ .read = read, .write = write } };
    }

    fn read(ctx: *anyopaque, address: u32, into: []u8) cpu_bus.Error!void {
        const self: *Routed = @ptrCast(@alignCast(ctx));
        const ram = self.ram.view();
        switch (scs_route.land(self.state, address)) {
            .res0 => @memset(into, 0),
            .at => |at| try ram.vtable.read(ram.ctx, at, into),
        }
    }

    fn write(ctx: *anyopaque, address: u32, from: []const u8) cpu_bus.Error!void {
        const self: *Routed = @ptrCast(@alignCast(ctx));
        const ram = self.ram.view();
        switch (scs_route.land(self.state, address)) {
            .res0 => {},
            .at => |at| try ram.vtable.write(ram.ctx, at, from),
        }
    }
};

/// Both tables aim IRQ 0 at different handlers; ITNS0 bit 0 is `itns0`.
fn bootRouted(routed: *Routed, itns0: u32) !Cpu {
    const r = &routed.ram;
    r.putWord(fixture.base + 16 * 4, fixture.handler | 1);
    r.putWord(ns_table + 16 * 4, ns_handler | 1);
    r.putHalf(fixture.handler, 0x4770);
    r.putHalf(ns_handler, 0x4770);
    r.putWord(vtor_ns, ns_table);
    r.putWord(itns.base, itns0);
    var cpu = try fixture.boot(r);
    cpu.banked.other.msp = fixture.psp_top;
    return cpu;
}

test "an ITNS interrupt enters its handler from the Non-secure vector table" {
    var routed: Routed = .{};
    var cpu = try bootRouted(&routed, 1);
    routed.state = &cpu.banked;
    cpu.bus = routed.view();
    _ = try chip_root.core.cpu.exception.entry.take(&cpu, 16, fixture.code);
    try std.testing.expectEqual(.non_secure, cpu.banked.current);
    try std.testing.expectEqual(ns_handler, cpu.regs.pc);
    try std.testing.expectEqual(@as(u32, 16), cpu.regs.xpsr & 0x1FF);
}

test "a Secure interrupt still takes the Secure table with VTOR_NS set" {
    var routed: Routed = .{};
    var cpu = try bootRouted(&routed, 0);
    routed.state = &cpu.banked;
    cpu.bus = routed.view();
    _ = try chip_root.core.cpu.exception.entry.take(&cpu, 16, fixture.code);
    try std.testing.expectEqual(.secure, cpu.banked.current);
    try std.testing.expectEqual(fixture.handler, cpu.regs.pc);
    try std.testing.expectEqual(@as(u32, 16), cpu.regs.xpsr & 0x1FF);
}
