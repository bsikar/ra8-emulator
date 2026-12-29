//! The board's USB side: which controller this board drives and what is on
//! the far end of it.
//!
//! The EK-RA8D2 has two USB jacks, and the self-loop apps cable them to each
//! other: this controller is the host half of that loop. Whether a device is
//! on the other end is a board fact, so it is set here. The device jack has
//! a scripted host on it, the way a PC would be, stepped once per boundary.

const std = @import("std");

const Bounded = @import("ra8_chip").core.bounded.Bounded;
const ChipEventTable = @import("ra8_chip").periph.elc.chip_events.ChipEventTable;
const periph = @import("ra8_chip").periph.registry;
pub const plug = @import("plug.zig");
pub const traffic = @import("traffic.zig");
const usb_echo = @import("ra8_components").usb.echo;
const usb_echo_far = @import("ra8_components").usb.echo.far;
const usb_loop_cable = @import("ra8_components").usb.loop_cable;
const usb_stick = @import("ra8_components").usb.stick;
const usbfs = @import("ra8_chip").periph.usbfs;
const usbhs = @import("ra8_chip").periph.usbhs;

pub const Due = Bounded(u16, 1);

pub const event = struct {
    /// ELC_EVENT_USBFS_INT (ra8_hal/regs/elc.zig ra8_elc_event_usbfs_int).
    pub const usbfs_int: u16 = 0x09A;
};

/// Something outside the board polled on the device jack each boundary.
pub const Hook = struct {
    context: *anyopaque,
    pollFn: *const fn (*anyopaque, *usbfs.Device, *const usbfs.host.Host) void,
    /// What the recorded port needs from a bridge (row 24); null for a
    /// hook that cannot be recorded.
    port: ?traffic.Port = null,
};

pub const Usb = struct {
    host: usbhs.Host = .{},
    /// The device half of the loop, with VBUS from the host jack.
    device: usbfs.Device = .{},
    /// The host on the device jack.
    script: usbfs.host.Host = .{},
    /// The cable between the two jacks, once `loopBack` laid it. With it in,
    /// the HS host talks to the firmware's own USBFS device, and the
    /// scripted host is unplugged: one jack carries one host.
    cable: ?usb_loop_cable.Loop = null,
    /// A usbip bridge (`--usbip`, RA8EMU-75), polled after the scripted
    /// host so it sees the device as the firmware has just left it.
    bridge: ?Hook = null,
    /// The device on the HS host jack while no cable is laid: it enumerates
    /// and echoes its bulk endpoint.
    echo: usb_echo.Device = .{},
    /// The USB stick, behind the echo device once a disk is plugged in
    /// (usb_plug.zig).
    stick: usb_stick.Target = .{},
    usbfs_int_event: u16 = event.usbfs_int,

    pub fn setEvents(self: *Usb, table: ChipEventTable) void {
        self.usbfs_int_event = table.usbfs_int;
    }

    /// The board has to be at its final address: the host keeps a pointer to
    /// the echo device.
    pub fn attach(self: *Usb, bus: *periph.Bus) periph.Error!void {
        self.host.xfer.far = usb_echo_far.far(&self.echo);
        self.host.attachDevice();
        try bus.add(self.host.block());
        self.device.connectVbus();
        try bus.add(self.device.block());
    }

    /// Attach only the full-speed controller (`USBFS` @ `0x4025_0000`) for
    /// parts without `USBHS`.
    pub fn attachFs(self: *Usb, bus: *periph.Bus) periph.Error!void {
        self.device.connectVbus();
        try bus.add(self.device.block());
    }

    /// Cable the HS host jack to the board's own FS device jack. The board
    /// has to be at its final address: both ends keep pointers into it.
    pub fn loopBack(self: *Usb) void {
        self.cable = .{ .device = &self.device };
        self.host.xfer.far = self.cable.?.far();
    }

    pub fn tick(self: *Usb) void {
        if (self.cable != null) return;
        self.script.tick(&self.device);
        if (self.bridge) |hook| hook.pollFn(hook.context, &self.device, &self.script);
    }

    /// USBFS_INT while the device's line is up, so a handler that returns
    /// with a cause still set is entered again, as on the level line.
    pub fn dueEvents(self: *const Usb) Due {
        var due = Due{};
        if (self.device.interruptLine()) due.appendAssumeCapacity(self.usbfs_int_event);
        return due;
    }

    pub fn quiet(self: *const Usb) bool {
        if (!self.host.quiet()) return false;
        if (!self.script.quiet(&self.device)) return false;
        // A bridge polls the device each boundary, so while the line is up
        // its rhythm is one poll per boundary and a wider stretch would
        // change it (RA8EMU-938). Nothing to poll below Powered.
        if (self.bridge != null and self.device.lineState() == usbhs.regs.port.lnst_j) return false;
        return true;
    }
};

test {
    std.testing.refAllDecls(@This());
}

fn testAt(offset: u32) u32 {
    return usbfs.window.base + offset;
}

fn testPulledUp() Usb {
    const regs = usbhs.regs;
    var board = Usb{};
    board.device.connectVbus();
    board.device.write(testAt(regs.reg.syscfg), 2, regs.syscfg.usbe | regs.syscfg.dprpu);
    board.device.write(testAt(regs.reg.intsts0), 2, ~@as(u32, usbfs.intsts0.dvst | usbfs.intsts0.vbint));
    return board;
}

test "no event while nothing is enabled" {
    var board = testPulledUp();
    board.tick();
    board.tick();
    try std.testing.expectEqual(@as(usize, 0), board.dueEvents().len);
}

test "the host's first SETUP raises USBFS_INT once CTRE is enabled" {
    const regs = usbhs.regs;
    var board = testPulledUp();
    board.device.write(testAt(regs.reg.intenb0), 2, usbfs.intsts0.ctrt);
    board.tick();
    board.tick();
    try std.testing.expectEqual(usbfs.host.Step.device_descriptor, board.script.step);
    const due = board.dueEvents();
    try std.testing.expectEqual(@as(usize, 1), due.len);
    try std.testing.expectEqual(event.usbfs_int, due.get(0));
}

test "the line drops once the driver clears the cause" {
    const regs = usbhs.regs;
    var board = testPulledUp();
    board.device.write(testAt(regs.reg.intenb0), 2, usbfs.intsts0.ctrt);
    board.tick();
    board.tick();
    board.device.write(testAt(regs.reg.intsts0), 2, ~@as(u32, usbfs.intsts0.ctrt));
    try std.testing.expectEqual(@as(usize, 0), board.dueEvents().len);
}

test "a disabled status bit raises nothing" {
    const regs = usbhs.regs;
    var board = testPulledUp();
    board.device.write(testAt(regs.reg.intenb0), 2, usbfs.intsts0.vbint);
    board.tick();
    board.tick();
    try std.testing.expectEqual(@as(usize, 0), board.dueEvents().len);
}

test "loopBack cables the HS host to the board's own FS device" {
    var board = testPulledUp();
    try std.testing.expect(board.cable == null);
    board.loopBack();
    const far = board.host.xfer.far orelse return error.NoCable;
    try std.testing.expectEqual(&board.device, board.cable.?.device);
    try std.testing.expectEqual(@as(*anyopaque, &board.cable.?), far.context);
}

test "with the cable in, the scripted host stays off the device jack" {
    var cabled = testPulledUp();
    cabled.loopBack();
    var scripted = testPulledUp();
    var step: u32 = 0;
    while (step < 64) : (step += 1) {
        cabled.tick();
        scripted.tick();
    }
    try std.testing.expectEqualDeep(usbfs.host.Host{}, cabled.script);
    try std.testing.expect(!std.meta.eql(usbfs.host.Host{}, scripted.script));
}

fn testBridgeHook() Hook {
    const Watch = struct {
        fn poll(_: *anyopaque, _: *usbfs.Device, _: *const usbfs.host.Host) void {}
    };
    var seen: u8 = 0;
    return .{ .context = &seen, .pollFn = Watch.poll };
}

test "the device jack's enumeration holds the width" {
    // Waiting with nothing the line can offer: nothing could advance it.
    var idle = Usb{};
    idle.device.connectVbus();
    try std.testing.expect(idle.quiet());
    // The pull-up lands: the next boundary could advance the script.
    try std.testing.expect(!testPulledUp().quiet());
    // A step in flight moves one step per boundary.
    var in_flight = testPulledUp();
    in_flight.tick();
    try std.testing.expectEqual(usbfs.host.Step.device_descriptor, in_flight.script.step);
    try std.testing.expect(!in_flight.quiet());
}

test "the device jack's settled script is quiet" {
    var done = testPulledUp();
    done.script.step = .configured;
    try std.testing.expect(done.quiet());
    var refused = testPulledUp();
    refused.script.step = .failed;
    try std.testing.expect(refused.quiet());
}

test "the device jack's failed script is quiet" {
    var board = testPulledUp();
    board.script.patience = 1;
    var tick: u32 = 0;
    while (tick < 5 and board.script.step != .failed) : (tick += 1) {
        board.tick();
    }
    try std.testing.expectEqual(usbfs.host.Step.failed, board.script.step);
    try std.testing.expect(board.quiet());
}

test "the device jack's live bridge keeps the width" {
    var idle = Usb{};
    idle.device.connectVbus();
    idle.bridge = testBridgeHook();
    // Nothing attached: the bridge has nothing to poll.
    try std.testing.expect(idle.quiet());
    // The line comes up: the bridge polls it every boundary.
    var live = testPulledUp();
    live.bridge = testBridgeHook();
    try std.testing.expect(!live.quiet());
}

test "the device jack under the loop cable holds no width" {
    var cabled = testPulledUp();
    cabled.loopBack();
    // The scripted host is frozen in .waiting while the line reads Default.
    try std.testing.expect(!cabled.quiet());
    // Once the HS host has the device addressed, the waiting script is idle.
    cabled.device.setup(usbfs.host.requests.set_address);
    try std.testing.expect(cabled.quiet());
}

test {
    _ = traffic;
}
