//! The self-loop cable between the HS host jack and the board's own FS
//! device jack: what crossed it, and where the device's state got to. A
//! host with no cable in says nothing here; the echo device's lines
//! cover it.
const std = @import("std");

pub const Loop = @import("ra8_components").usb.loop_cable.Loop;
const ra8_chip = @import("ra8_chip");
const ra8_components = @import("ra8_components");
const usbfs = @import("ra8_chip").periph.usbfs;

pub fn section(plugged: ?*const Loop, out: anytype) !void {
    const cable = plugged orelse return;
    try out.print(
        "  cabled to the board's FS device, which is {s}: {d} SETUP(s), {d} control IN, " ++
            "{d} control OUT, {d} bulk OUT, {d} bulk IN\n",
        .{
            stateName(cable.deviceState()),
            cable.setups,
            cable.ins,
            cable.outs,
            cable.bulk_outs,
            cable.bulk_ins,
        },
    );
    if (cable.unopened != 0) {
        try out.print(
            "  {d} bulk token(s) for an endpoint the device driver opened no pipe for\n",
            .{cable.unopened},
        );
    }
}

/// INTSTS0.DVSQ, as the device driver would read it.
pub fn stateName(dvsq: u16) []const u8 {
    return switch (dvsq) {
        usbfs.intsts0.dvsq_powered => "powered",
        usbfs.intsts0.dvsq_default => "default",
        usbfs.intsts0.dvsq_address => "addressed",
        usbfs.intsts0.dvsq_configured => "configured",
        else => "suspended",
    };
}

/// The rendered section: up to 512 bytes, kept by value.
const Text = struct {
    buffer: [512]u8 = undefined,
    len: usize = 0,

    fn constSlice(self: *const Text) []const u8 {
        return self.buffer[0..self.len];
    }
};

fn render(cable: ?*const Loop) !Text {
    var text: Text = .{};
    var out: std.Io.Writer = .fixed(&text.buffer);
    try section(cable, &out);
    text.len = out.end;
    return text;
}

test "nothing while no cable is in" {
    const text = try render(null);
    try std.testing.expectEqual(@as(usize, 0), text.len);
}

test "a cable names the device's state and what crossed it" {
    var device = usbfs.Device{};
    var cable = Loop{ .device = &device, .setups = 3, .ins = 2, .bulk_outs = 1 };
    const text = try render(&cable);
    try std.testing.expectEqualStrings(
        "  cabled to the board's FS device, which is powered: 3 SETUP(s), " ++
            "2 control IN, 0 control OUT, 1 bulk OUT, 0 bulk IN\n",
        text.constSlice(),
    );
}

test "bulk tokens with no pipe open get their own line" {
    var device = usbfs.Device{};
    var cable = Loop{ .device = &device, .unopened = 4 };
    const text = try render(&cable);
    try std.testing.expect(std.mem.indexOf(u8, text.constSlice(), "4 bulk token(s) for an endpoint") != null);
}

test "DVSQ names" {
    try std.testing.expectEqualStrings("configured", stateName(usbfs.intsts0.dvsq_configured));
    try std.testing.expectEqualStrings("addressed", stateName(usbfs.intsts0.dvsq_address));
    try std.testing.expectEqualStrings("suspended", stateName(0x0040));
}
