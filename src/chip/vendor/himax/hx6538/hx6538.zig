//! Himax HX6538 (WE2 / Grove Vision AI V2) silicon package.
const std = @import("std");

pub const dw_i2c = @import("dw_i2c.zig");
pub const dw_spi = @import("dw_spi.zig");
pub const gpio = @import("gpio.zig");
pub const idau = @import("idau.zig");
pub const machine = @import("machine.zig");
pub const mailbox = @import("mailbox.zig");
pub const rtc = @import("rtc.zig");
pub const scu = @import("scu.zig");
pub const sensor_dp = @import("sensor_dp.zig");
pub const timer = @import("timer.zig");
pub const uart = @import("uart.zig");
pub const udma = @import("udma.zig");
pub const wdt = @import("wdt.zig");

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
    gpio: gpio.Bank = .{},
    i2c: dw_i2c.Bank = .{},
    spi: dw_spi.Bank = .{},
    sensor: sensor_dp.SensorDp = .{},
    wdt: wdt.Bank = .{},
    rtc: rtc.Bank = .{},
    udma: udma.Bank = .{},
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
    try std.testing.expect(p.scu.u55Running());
}

test {
    _ = dw_i2c;
    _ = dw_spi;
    _ = gpio;
    _ = idau;
    _ = machine;
    _ = mailbox;
    _ = rtc;
    _ = scu;
    _ = sensor_dp;
    _ = timer;
    _ = uart;
    _ = udma;
    _ = wdt;
}

test "HX6538 IRQ map has zero duplicates and every line fits inside NVIC irqs.lines" {
    var all_irqs: [64]u16 = undefined;
    var n: usize = 0;
    const append = struct {
        fn one(buf: *[64]u16, count: *usize, line: u16) void {
            buf[count.*] = line;
            count.* += 1;
        }
    }.one;

    append(&all_irqs, &n, hx6538.irqs.mailbox);
    for (timer.irqs) |line| {
        append(&all_irqs, &n, line);
    }
    for (uart.irqs) |line| {
        append(&all_irqs, &n, line);
    }
    for (gpio.irqs) |line| {
        append(&all_irqs, &n, line);
    }
    for (dw_i2c.irqs) |line| {
        append(&all_irqs, &n, line);
    }
    for (dw_spi.irqs) |line| {
        append(&all_irqs, &n, line);
    }
    for (wdt.irqs) |line| {
        append(&all_irqs, &n, line);
    }
    for (rtc.irqs) |line| {
        append(&all_irqs, &n, line);
    }
    for (udma.irqs) |t| {
        append(&all_irqs, &n, t.err);
        append(&all_irqs, &n, t.tc);
        append(&all_irqs, &n, t.intr);
    }
    append(&all_irqs, &n, sensor_dp.irqs.vsync_out);
    append(&all_irqs, &n, sensor_dp.irqs.wdma1);
    append(&all_irqs, &n, sensor_dp.irqs.wdma2);
    append(&all_irqs, &n, sensor_dp.irqs.wdma3);
    append(&all_irqs, &n, sensor_dp.irqs.rdma);
    append(&all_irqs, &n, hx6538.irqs.ethos_u55);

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
    var spans: [64]Span = undefined;
    var n: usize = 0;
    const add = struct {
        fn one(buf: *[64]Span, count: *usize, base: u32, size: u32) void {
            buf[count.*] = .{ .base = base, .size = size };
            count.* += 1;
        }
    }.one;

    for ([_]@TypeOf(periph.scu.aonBlock()){ periph.scu.aonBlock(), periph.scu.sbBlock(), periph.scu.lscBlock() }) |b| {
        add(&spans, &n, b.base, b.size);
    }
    add(&spans, &n, periph.mailbox.block().base, periph.mailbox.block().size);
    for (&periph.uarts.channels, 0..) |*ch, idx| {
        add(&spans, &n, ch.block(idx).base, ch.block(idx).size);
    }
    for (&periph.timers.channels, 0..) |*ch, idx| {
        add(&spans, &n, ch.block(idx).base, ch.block(idx).size);
    }
    for (&periph.gpio.ports, 0..) |*p, idx| {
        add(&spans, &n, p.block(idx).base, p.block(idx).size);
    }
    for (&periph.i2c.channels, 0..) |*ch, idx| {
        add(&spans, &n, ch.block(idx).base, ch.block(idx).size);
    }
    for (&periph.spi.channels, 0..) |*ch, idx| {
        add(&spans, &n, ch.block(idx).base, ch.block(idx).size);
    }
    add(&spans, &n, periph.sensor.dpBlock().base, periph.sensor.dpBlock().size);
    add(&spans, &n, periph.sensor.ctrlBlock().base, periph.sensor.ctrlBlock().size);
    for (&periph.wdt.channels, 0..) |*ch, idx| {
        add(&spans, &n, ch.block(idx).base, ch.block(idx).size);
    }
    for (&periph.rtc.channels, 0..) |*ch, idx| {
        add(&spans, &n, ch.block(idx).base, ch.block(idx).size);
    }
    for (&periph.udma.controllers, 0..) |*c, idx| {
        add(&spans, &n, c.block(idx).base, c.block(idx).size);
    }
    add(&spans, &n, hx6538.ethos_u55_base, 0x1000);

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
