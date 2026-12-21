//! Himax HX6538 (WE2 / Grove Vision AI V2) silicon package.
const std = @import("std");

pub const idau = @import("idau.zig");
pub const machine = @import("machine.zig");
pub const mailbox = @import("mailbox.zig");
pub const scu = @import("scu.zig");
pub const timer = @import("timer.zig");
pub const uart = @import("uart.zig");

/// Canonical Secure MMIO base for the Ethos-U55-64 NPU (`0x4302_0000` NS alias).
pub const ethos_u55_base: u32 = 0x5302_0000;

pub const irqs = struct {
    pub const mailbox: u16 = 7;
    pub const timer_base_0: u16 = 34;
    pub const timer_base_6: u16 = 47;
    pub const uart0: u16 = 90;
    pub const uart1: u16 = 91;
    pub const uart2: u16 = 95;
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
    _ = timer;
    _ = uart;
}
