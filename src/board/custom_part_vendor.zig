//! Vendor-MCU (`ra4t1`, `hx6538`) routing helpers for `CustomPart` hosts (RA8EMU-1593).
const gpio = @import("ra8_chip").periph.gpio;
const hx6538 = @import("ra8_chip").vendor.himax.hx6538;
const media = @import("custom_part_media.zig");
const pin_irq = @import("ra8_chip").periph.icu.pin_irq;
const ra4t1 = @import("ra8_chip").vendor.renesas.ra4t1;
const sci = @import("ra8_chip").periph.sci;

pub const Error = error{
    InvalidChannel,
    UnavailablePeripheral,
};

pub fn drivePinInput(ra8_pins: ?*gpio.Gpio, ra4: ?*ra4t1.State, port: u8, pin: u4, high: bool) void {
    if (ra8_pins) |p| p.setInput(port, pin, high) else if (ra4) |r| r.port.setInput(port, pin, high);
}

pub fn drivePinWithIrq(
    ra8_pins: ?*gpio.Gpio,
    ra4: ?*ra4t1.State,
    edges: ?*pin_irq.Queue,
    port: u8,
    pin: u4,
    high: bool,
) void {
    if (ra8_pins) |p| {
        media.drivePinWithIrq(p, edges, port, pin, high);
    } else if (ra4) |r| {
        r.port.setInput(port, pin, high);
    }
}

pub fn injectUartRx(
    ra8_sci: ?*sci.Sci,
    ra4: ?*ra4t1.State,
    hx: ?*hx6538.Periph,
    channel: usize,
    bytes: []const u8,
) Error!void {
    if (ra8_sci) |bank| {
        if (channel >= bank.channels.len) return Error.InvalidChannel;
        bank.feed(channel, bytes);
        return;
    }
    if (hx) |periph| {
        if (channel >= periph.uarts.channels.len) return Error.InvalidChannel;
        for (bytes) |byte| {
            periph.uarts.channels[channel].pushRx(byte);
        }
        return;
    }
    if (ra4) |state| {
        const slot: u1 = switch (channel) {
            0 => 0,
            9 => 1,
            else => return Error.InvalidChannel,
        };
        for (bytes) |byte| {
            _ = state.sci.pushRx(slot, byte);
        }
        return;
    }
    return Error.UnavailablePeripheral;
}
