//! Hints: NOP, YIELD, WFE, WFI and SEV, in both widths, and every other
//! hint number as a NOP. The Arm ARM has the reserved hints (narrow 5 to 15,
//! wide 5 to 255) execute as NOPs, and DBG (wide 0xF0-0xFF), ESB (0x10) and
//! CSDB (0x14) change no state the core models, so they complete the same
//! way (RA8EMU-125).
//!
//! Left unclaimed: the PACBTI hint numbers (PACBTI 0x0D, BTI 0x0F, PAC
//! 0x1D, AUT 0x2D), which the PACBTI instruction group decodes, and the
//! narrow encodings with a nonzero mask field, which are IT.
//!
//! SEV sets the core's event register and WFE consumes it when it is set
//! (RA8EMU-129). WFI, and WFE with the event clear, leave the core waiting
//! (exception/sleep.zig) when it has an exception source to wake it. With
//! none, as in a lockstep step, they complete at once, which the
//! architecture allows.
const std = @import("std");

const regs = @import("../regs.zig");

const Cpu = @import("../cpu.zig").Cpu;
const Instr = @import("../instr.zig").Instr;
const op = @import("../op.zig");

const chip_root = @import("../../../root.zig");
const test_fake_source = @import("../exception/test_fake_source.zig");
const test_ram = @import("../exception/test_ram.zig");

pub const encodings = struct {
    pub const nop_t1: u16 = 0xBF00;
    pub const nop_t2_hw1: u16 = 0xF3AF;
    pub const nop_t2_hw2: u16 = 0x8000;
    /// hint number 0 NOP, 1 YIELD, 2 WFE, 3 WFI, 4 SEV
    pub const wfe: u16 = 2;
    pub const wfi: u16 = 3;
    pub const sev: u16 = 4;
    /// Wide PACBTI, BTI, PAC and AUT: decoded by the PACBTI group, not here.
    /// The narrow encodings of those numbers are plain reserved hints.
    pub const pacbti_hints = [_]u16{ 0x0D, 0x0F, 0x1D, 0x2D };
};

pub const group: op.Group = .{ .name = "hint", .decode = decode };

/// The board/session wires this to every other core's event register.
/// It is host wiring, retained on reset and never checkpointed.
pub const EventSender = struct {
    context: *anyopaque,
    sendFn: *const fn (*anyopaque) void,

    pub fn send(self: EventSender) void {
        self.sendFn(self.context);
    }
};

fn decode(instr: Instr) ?op.Exec {
    const e = encodings;
    if (instr.size == 2) {
        // 1011 1111 hint 0000: the mask field zero is what makes it a hint
        // and not an IT.
        if (instr.hw1 & 0xFF0F != e.nop_t1) return null;
        return byNumber((instr.hw1 >> 4) & 0xF);
    }
    if (instr.hw1 != e.nop_t2_hw1) return null;
    if (instr.hw2 & 0xFF00 != e.nop_t2_hw2) return null;
    const number = instr.hw2 & 0xFF;
    if (number == 0x0F) return clearBti;
    for (e.pacbti_hints) |h| if (number == h) return null;
    return byNumber(number);
}

fn byNumber(number: u16) ?op.Exec {
    const e = encodings;
    return switch (number) {
        e.wfe => waitForEvent,
        e.wfi => waitForInterrupt,
        e.sev => sendEvent,
        else => complete,
    };
}

fn clearBti(cpu: *Cpu, instr: Instr) op.Error!void {
    _ = instr;
    // In the hint space, BTI is a NOP on a core without PACBTI (M33 and M55).
    if (!cpu.profile.pacbti) return;
    cpu.regs.xpsr &= ~regs.xpsr_bits.bti;
}

fn complete(cpu: *Cpu, instr: Instr) op.Error!void {
    _ = cpu;
    _ = instr;
}

/// WFE with the event register set clears it and completes; with it clear
/// the core waits for it.
fn waitForEvent(cpu: *Cpu, instr: Instr) op.Error!void {
    _ = instr;
    if (cpu.event) {
        cpu.event = false;
    } else if (cpu.source != null) {
        cpu.waiting = .event;
    }
}

fn waitForInterrupt(cpu: *Cpu, instr: Instr) op.Error!void {
    _ = instr;
    if (cpu.source != null) cpu.waiting = .interrupt;
}

fn sendEvent(cpu: *Cpu, instr: Instr) op.Error!void {
    _ = instr;
    cpu.event = true;
    if (cpu.event_sender) |sender| sender.send();
}

const hint = @This();

fn narrow(hw1: u16) ?chip_root.core.cpu.op.Exec {
    return hint.group.decode(.{ .address = 0, .hw1 = hw1, .size = 2 });
}

fn wide(hw2: u16) ?chip_root.core.cpu.op.Exec {
    return hint.group.decode(.{ .address = 0, .hw1 = 0xF3AF, .hw2 = hw2, .size = 4 });
}

test "both NOP widths decode" {
    const e = hint.encodings;
    try std.testing.expect(narrow(e.nop_t1) != null);
    try std.testing.expect(wide(e.nop_t2_hw2) != null);
}

test "yield, wfe, wfi and sev decode in both widths" {
    // bf10 yield, bf20 wfe, bf30 wfi, bf40 sev
    for ([_]u16{ 0xBF10, 0xBF20, 0xBF30, 0xBF40 }) |hw1| {
        try std.testing.expect(narrow(hw1) != null);
    }
    for ([_]u16{ 0x8001, 0x8002, 0x8003, 0x8004 }) |hw2| {
        try std.testing.expect(wide(hw2) != null);
    }
}

test "IT and non-BTI PAC instructions remain unclaimed" {
    // bf08 and bf18 are IT (nonzero mask)
    for ([_]u16{ 0xBF08, 0xBF18 }) |hw1| {
        try std.testing.expect(narrow(hw1) == null);
    }
    // f3af 800d pacbti, 800f bti, 801d pac, 802d aut (arm-none-eabi-as 13.3)
    try std.testing.expect(wide(0x800F) != null);
    for ([_]u16{ 0x800D, 0x801D, 0x802D }) |hw2| {
        try std.testing.expect(wide(hw2) == null);
    }
    // hw2[15:8] not 0x80 is not the hint space
    try std.testing.expect(wide(0x8105) == null);
}

/// Runs a wide hint and checks it changed nothing the hints can touch.
fn expectWideNop(hw2: u16) !void {
    var cpu: chip_root.core.cpu.cpu.Cpu = .{ .bus = undefined, .source = null };
    cpu.regs.pc = 0x100;
    cpu.regs.xpsr = 0x0100_0000;
    const exec = wide(hw2) orelse return error.NotClaimed;
    try exec(&cpu, .{ .address = 0xFC, .hw1 = 0xF3AF, .hw2 = hw2, .size = 4 });
    try std.testing.expectEqual(@as(u32, 0x100), cpu.regs.pc);
    try std.testing.expectEqual(@as(u32, 0x0100_0000), cpu.regs.xpsr);
    try std.testing.expect(!cpu.event);
}

test "dbg, esb, csdb and the reserved wide hints run as NOP" {
    // f3af 80f5 dbg #5, 8010 esb, 8014 csdb, 8005 and 80ef reserved
    for ([_]u16{ 0x80F5, 0x80F0, 0x80FF, 0x8010, 0x8014, 0x8005, 0x80EF }) |hw2| {
        try expectWideNop(hw2);
    }
}

test "the reserved narrow hints run as NOP" {
    // bf50 to bff0: hint numbers 5 to 15
    var n: u16 = 5;
    while (n <= 15) : (n += 1) {
        var cpu: chip_root.core.cpu.cpu.Cpu = .{ .bus = undefined };
        try runHint(&cpu, 0xBF00 | (n << 4));
        try std.testing.expect(!cpu.event);
    }
}

test "wfi falls straight through" {
    var cpu: chip_root.core.cpu.cpu.Cpu = .{ .bus = undefined };
    cpu.regs.pc = 0x100;
    const exec = narrow(0xBF30).?;
    try exec(&cpu, .{ .address = 0xFE, .hw1 = 0xBF30, .size = 2 });
    try std.testing.expectEqual(@as(u32, 0x100), cpu.regs.pc);
}

fn runHint(cpu: *chip_root.core.cpu.cpu.Cpu, hw1: u16) !void {
    const exec = narrow(hw1).?;
    try exec(cpu, .{ .address = 0xFE, .hw1 = hw1, .size = 2 });
}

test "sev sets the event register in both widths" {
    var cpu: chip_root.core.cpu.cpu.Cpu = .{ .bus = undefined };
    try runHint(&cpu, 0xBF40);
    try std.testing.expect(cpu.event);
    cpu.event = false;
    const exec = wide(0x8004).?;
    try exec(&cpu, .{ .address = 0xFC, .hw1 = 0xF3AF, .hw2 = 0x8004, .size = 4 });
    try std.testing.expect(cpu.event);
}

fn peerEvent(context: *anyopaque) void {
    const peer: *chip_root.core.cpu.cpu.Cpu = @ptrCast(@alignCast(context));
    peer.event = true;
}

test "CPU foundation SEV broadcasts both widths and wakes a peer without a peer slot" {
    const fixture = test_ram;
    const Fake = test_fake_source.Fake;
    for ([_]bool{ false, true }) |wide_sev| {
        var a_ram = fixture.Ram{};
        var b_ram = fixture.Ram{};
        var a = try fixture.boot(&a_ram);
        var b = try fixture.boot(&b_ram);
        var fake = Fake{};
        b.source = fake.source();
        b_ram.putHalf(fixture.code, 0xBF20); // WFE.
        b_ram.putHalf(fixture.code + 2, 0x3301);
        a.event_sender = .{ .context = &b, .sendFn = peerEvent };
        a_ram.putHalf(fixture.code, if (wide_sev) 0xF3AF else 0xBF40);
        if (wide_sev) a_ram.putHalf(fixture.code + 2, 0x8004);
        _ = b.run(100);
        try std.testing.expect(b.waiting != null);
        try std.testing.expectEqual(@as(u64, 1), b.slots);
        try std.testing.expect(a.step() == null);
        try std.testing.expect(a.event and b.event);
        _ = b.runToCount(100, 1);
        try std.testing.expect(b.waiting == null and !b.event);
        try std.testing.expectEqual(@as(u64, 1), b.slots);
        try std.testing.expectEqual(@as(u32, 0), b.regs.low[3]);
        try a.reset(fixture.base);
        try std.testing.expect(a.event_sender != null);
        try std.testing.expect(a.step() == null);
        try std.testing.expect(b.event);
    }
}

test "CPU foundation a condition-failed SEV does not broadcast" {
    const fixture = test_ram;
    var ram = fixture.Ram{};
    var a = try fixture.boot(&ram);
    var b = try fixture.boot(&ram);
    a.event_sender = .{ .context = &b, .sendFn = peerEvent };
    ram.putHalf(fixture.code, 0xBF40);
    a.regs.xpsr = chip_root.core.cpu.it_state.put(a.regs.xpsr, 0x08); // IT EQ, Z clear.
    try std.testing.expect(a.step() == null);
    try std.testing.expect(!a.event and !b.event);
    try std.testing.expectEqual(@as(u64, 1), a.slots);
}

test "wfe with the event set clears it and completes" {
    var cpu: chip_root.core.cpu.cpu.Cpu = .{ .bus = undefined, .event = true };
    cpu.regs.pc = 0x100;
    try runHint(&cpu, 0xBF20);
    try std.testing.expect(!cpu.event);
    try std.testing.expectEqual(@as(u32, 0x100), cpu.regs.pc);
}

test "wfe with the event clear leaves it clear" {
    var cpu: chip_root.core.cpu.cpu.Cpu = .{ .bus = undefined };
    try runHint(&cpu, 0xBF20);
    try std.testing.expect(!cpu.event);
}

test "sev then wfe pairs off, and nop, yield and wfi leave the event alone" {
    var cpu: chip_root.core.cpu.cpu.Cpu = .{ .bus = undefined };
    try runHint(&cpu, 0xBF40);
    for ([_]u16{ 0xBF00, 0xBF10, 0xBF30 }) |hw1| {
        try runHint(&cpu, hw1);
    }
    try std.testing.expect(cpu.event);
    try runHint(&cpu, 0xBF20);
    try std.testing.expect(!cpu.event);
}

test "the complete narrow hint number table decodes and reserved values are NOPs" {
    var number: u16 = 0;
    while (number <= 15) : (number += 1) {
        const hw1 = 0xBF00 | (number << 4);
        const exec = narrow(hw1) orelse return error.UnclaimedHint;
        var cpu: chip_root.core.cpu.cpu.Cpu = .{ .bus = undefined };
        cpu.regs.pc = 0x100;
        cpu.regs.xpsr = 0x0100_0000;
        try exec(&cpu, .{ .address = 0xFE, .hw1 = hw1, .size = 2 });
        if (number == hint.encodings.wfe or number == hint.encodings.wfi) {
            try std.testing.expectEqual(@as(u32, 0x100), cpu.regs.pc);
        } else if (number == hint.encodings.sev) {
            try std.testing.expect(cpu.event);
        } else {
            try std.testing.expect(!cpu.event);
            try std.testing.expectEqual(@as(u32, 0x0100_0000), cpu.regs.xpsr);
        }
    }
}

test "the complete wide hint number table claims architectural hints only" {
    var number: u16 = 0;
    while (number <= 0xFF) : (number += 1) {
        const hw2 = 0x8000 | number;
        const exec = wide(hw2);
        const pacbti_number = number == 0x0D or number == 0x1D or number == 0x2D;
        try std.testing.expectEqual(!pacbti_number, exec != null);
        if (exec) |run| {
            var cpu: chip_root.core.cpu.cpu.Cpu = .{ .bus = undefined };
            cpu.regs.pc = 0x100;
            cpu.regs.xpsr = 0x0100_0000;
            run(&cpu, .{ .address = 0xFC, .hw1 = 0xF3AF, .hw2 = hw2, .size = 4 }) catch return error.ExecutionFailed;
            if (number == hint.encodings.sev) {
                try std.testing.expect(cpu.event);
            } else if (number == hint.encodings.wfe) {
                try std.testing.expectEqual(@as(u32, 0x100), cpu.regs.pc);
            } else if (number != 0x0F) {
                try std.testing.expect(!cpu.event);
                try std.testing.expectEqual(@as(u32, 0x0100_0000), cpu.regs.xpsr);
            }
        }
    }
}

test "BTI hint is a NOP on Cortex-M55 without PACBTI" {
    const t_regs = chip_root.core.cpu.regs;
    var cpu: chip_root.core.cpu.cpu.Cpu = .{
        .bus = undefined,
        .profile = chip_root.core.cpu.decode.profile.Profile.m55,
    };
    cpu.regs.xpsr = t_regs.xpsr_bits.thumb | t_regs.xpsr_bits.bti;
    const exec = wide(0x800F) orelse return error.NotClaimed;
    try exec(&cpu, .{ .address = 0, .hw1 = 0xF3AF, .hw2 = 0x800F, .size = 4 });
    try std.testing.expect(cpu.regs.xpsr & t_regs.xpsr_bits.bti != 0);
}
