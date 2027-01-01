//! Himax HX6538 (WE2 / Grove Vision AI V2) silicon package.
const std = @import("std");

pub const idau = @import("idau.zig");
pub const machine = @import("machine.zig");
pub const mailbox = @import("mailbox.zig");
pub const scu = @import("scu.zig");
pub const snapshot = @import("snapshot.zig");
pub const timer = @import("timer.zig");
pub const uart = @import("uart.zig");

/// Canonical Secure MMIO base for the Ethos-U55-64 NPU (`0x4302_0000` NS alias).
pub const ethos_u55_base: u32 = 0x5302_0000;

pub const irqs = struct {
    pub const mailbox: u16 = 7;
    const timer_base_0: u16 = 34;
    const timer_base_6: u16 = 47;
    const uart0: u16 = 90;
    const uart1: u16 = 91;
    const uart2: u16 = 95;
    pub const ethos_u55: u16 = 192;
    pub const lines: u16 = 224;
};

pub const Periph = struct {
    scu: scu.Scu = .{},
    mailbox: mailbox.Mailbox = .{},
    uarts: uart.Bank = .{},
    timers: timer.Bank = .{},
};

const hx6538 = @This();

test "HX6538 peripheral bundle uses verified WE2 IRQ numbers and cold-boot state" {
    try std.testing.expectEqual(@as(u16, 7), hx6538.irqs.mailbox);
    try std.testing.expectEqual(@as(u16, 34), hx6538.irqs.timer_base_0);
    try std.testing.expectEqual(@as(u16, 47), hx6538.irqs.timer_base_6);
    try std.testing.expectEqual(@as(u16, 90), hx6538.irqs.uart0);
    try std.testing.expectEqual(@as(u16, 91), hx6538.irqs.uart1);
    try std.testing.expectEqual(@as(u16, 95), hx6538.irqs.uart2);
    try std.testing.expectEqual(@as(u16, 192), hx6538.irqs.ethos_u55);
    try std.testing.expectEqual(@as(u16, 224), hx6538.irqs.lines);
    const p: hx6538.Periph = .{};
    try std.testing.expect(!p.scu.cm55sRunning());
}

test {
    _ = idau;
    _ = machine;
    _ = mailbox;
    _ = scu;
    _ = snapshot;
    _ = timer;
    _ = uart;
}

test "HX6538 IRQ map has zero duplicates and every line fits inside NVIC irqs.lines" {
    var all_irqs: [1 + timer.channel_count + uart.channel_count + 1]u16 = undefined;
    var n: usize = 0;
    all_irqs[n] = hx6538.irqs.mailbox;
    n += 1;
    for (timer.irqs) |line| {
        all_irqs[n] = line;
        n += 1;
    }
    for (uart.irqs) |line| {
        all_irqs[n] = line;
        n += 1;
    }
    all_irqs[n] = hx6538.irqs.ethos_u55;
    n += 1;

    try std.testing.expectEqual(hx6538.irqs.mailbox, mailbox.irq_line);
    try std.testing.expectEqual(hx6538.irqs.timer_base_0, timer.irqs[0]);
    try std.testing.expectEqual(hx6538.irqs.timer_base_6, timer.irqs[6]);
    try std.testing.expectEqual(hx6538.irqs.uart0, uart.irqs[0]);
    try std.testing.expectEqual(hx6538.irqs.uart1, uart.irqs[1]);
    try std.testing.expectEqual(hx6538.irqs.uart2, uart.irqs[2]);
    for (all_irqs[0..n], 0..) |line, i| {
        try std.testing.expect(line < hx6538.irqs.lines);
        for (all_irqs[i + 1 .. n]) |other| {
            try std.testing.expect(line != other);
        }
    }
}

test "HX6538 peripheral MMIO blocks are page-aligned, non-overlapping, and inside machine MMIO" {
    var periph: hx6538.Periph = .{};
    const Span = struct { base: u32, size: u32 };
    var spans: [3 + 1 + uart.channel_count + timer.channel_count + 1]Span = undefined;
    var n: usize = 0;
    for ([_]@TypeOf(periph.scu.aonBlock()){ periph.scu.aonBlock(), periph.scu.sbBlock(), periph.scu.lscBlock() }) |b| {
        spans[n] = .{ .base = b.base, .size = b.size };
        n += 1;
    }
    const mb = periph.mailbox.block();
    spans[n] = .{ .base = mb.base, .size = mb.size };
    n += 1;
    for (&periph.uarts.channels, 0..) |*ch, idx| {
        const b = ch.block(idx);
        spans[n] = .{ .base = b.base, .size = b.size };
        n += 1;
    }
    for (&periph.timers.channels, 0..) |*ch, idx| {
        const b = ch.block(idx);
        spans[n] = .{ .base = b.base, .size = b.size };
        n += 1;
    }
    spans[n] = .{ .base = hx6538.ethos_u55_base, .size = 0x1000 };
    n += 1;

    for (spans[0..n], 0..) |s, i| {
        try std.testing.expect(s.size > 0);
        try std.testing.expectEqual(@as(u32, 0), s.base % 0x1000);
        try std.testing.expectEqual(@as(u32, 0), s.size % 0x1000);
        try std.testing.expect(hx6538.machine.memory_map.inMmio(s.base, s.size));
        const end_a = @as(u64, s.base) + s.size;
        for (spans[i + 1 .. n]) |o| {
            const end_b = @as(u64, o.base) + o.size;
            try std.testing.expect(!(s.base < end_b and o.base < end_a));
        }
    }
}
