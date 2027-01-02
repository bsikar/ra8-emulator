//! The board's USB side: which controller this board drives and what is on
//! the far end of it.
//!
//! The EK-RA8D2 has two USB jacks, and the self-loop apps cable them to each
//! other: this controller is the host half of that loop. Whether a device is
//! on the other end is a board fact, so it is set here. The device jack has
//! a scripted host on it, the way a PC would be, stepped once per boundary.

const std = @import("std");

const Bounded = @import("ra8_chip").core.bounded.Bounded;
const periph = @import("ra8_chip").periph.registry;
pub const plug = @import("plug.zig");
pub const traffic = @import("traffic.zig");
const usb_echo = @import("ra8_components").usb.echo;
const usb_echo_far = @import("ra8_components").usb.echo.far;
const usb_loop_cable = @import("ra8_components").usb.loop_cable;
const usb_stick = @import("ra8_components").usb.stick;
const usbfs = @import("ra8_chip").periph.usbfs;
const usbhs = @import("ra8_chip").periph.usbhs;

pub const Due = Bounded(u16, 6);

pub const event = struct {
    /// Dual-core RA8 (RA8D2 / RA8P1) ELC event numbers.
    pub const usbfs_fifo_0: u16 = 0x098;
    pub const usbfs_fifo_1: u16 = 0x099;
    /// ELC_EVENT_USBFS_INT (ra8_hal/regs/elc.zig ra8_elc_event_usbfs_int).
    pub const usbfs_int: u16 = 0x09A;
    pub const usbfs_resume: u16 = 0x09B;
    pub const usbhs_fifo_0: u16 = 0x2C1;
    pub const usbhs_fifo_1: u16 = 0x2C2;
    /// ELC_EVENT_USBHS_USB_INT_RESUME (ra8_hal/regs/elc.zig).
    pub const usbhs_int: u16 = 0x2C3;

    /// Single-core RA8E1 (FPB-RA8E1, R01UH1129EJ0110) ELC event numbers.
    pub const ra8e1 = struct {
        pub const usbfs_fifo_0: u16 = 0x058;
        pub const usbfs_fifo_1: u16 = 0x059;
        pub const usbfs_int: u16 = 0x05A;
        pub const usbfs_resume: u16 = 0x05B;
    };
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
    /// The scripted host on the USBFS jack when USBFS runs in Device role.
    script: usbfs.host.Host = .{},
    /// The scripted host on the USBHS jack when USBHS runs in Device role (`DCFM == 0`).
    script_hs: usbfs.host.Host = .{},
    /// True on single-controller FS-only parts (`FPB-RA8E1` via `attachFs`).
    fs_only: bool = false,
    /// The cable between the two jacks, once `loopBack` laid it. With it in,
    /// both directions are linked: `USBHS` Host <-> `USBFS` Device and
    /// `USBFS` Host <-> `USBHS` Device, and the scripted hosts are unplugged.
    cable: ?usb_loop_cable.Loop = null,
    /// A usbip bridge (`--usbip`, RA8EMU-75), polled after the scripted
    /// host so it sees the device as the firmware has just left it.
    bridge: ?Hook = null,
    /// The device on the host jack while no cable is laid: it enumerates
    /// and echoes its bulk endpoint.
    echo: usb_echo.Device = .{},
    /// The USB stick, behind the echo device once a disk is plugged in
    /// (usb_plug.zig).
    stick: usb_stick.Target = .{},

    /// The board has to be at its final address: both controllers keep pointers
    /// to the echo device when running in Host role.
    pub fn attach(self: *Usb, bus: *periph.Bus) periph.Error!void {
        self.fs_only = false;
        self.host.xfer.far = usb_echo_far.far(&self.echo);
        self.host.attachDevice();
        self.host.connectVbus();
        try bus.add(self.host.block());
        self.device.connectVbus();
        self.device.attachHostDevice(usb_echo_far.far(&self.echo));
        try bus.add(self.device.block());
    }

    /// Attach only the full-speed controller (`USBFS` @ `0x4025_0000`) for
    /// parts without `USBHS` (e.g. `FPB-RA8E1`). Supports both Device (`DCFM=0`)
    /// and Host (`DCFM=1`, backed by `echo` / plugged USB stick) roles.
    pub fn attachFs(self: *Usb, bus: *periph.Bus) periph.Error!void {
        self.fs_only = true;
        self.device.connectVbus();
        self.device.attachHostDevice(usb_echo_far.far(&self.echo));
        try bus.add(self.device.block());
    }

    /// Cable the HS and FS jacks together bidirectionally (`USBHS` Host <->
    /// `USBFS` Device and `USBFS` Host <-> `USBHS` Device). The board has to
    /// be at its final address: both ends keep pointers into it.
    pub fn loopBack(self: *Usb) void {
        self.cable = .{ .device = &self.device };
        self.host.xfer.far = self.cable.?.far();
        self.device.attachHostDevice(self.host.deviceFar());
    }

    pub fn tick(self: *Usb) void {
        if (self.cable != null) {
            if (!self.fs_only and !self.host.isDeviceMode()) self.host.pumpHost();
            if (self.device.isHostMode()) self.device.pumpHost();
            return;
        }
        if (self.device.isHostMode()) {
            self.device.pumpHost();
        } else {
            self.script.tick(&self.device);
            if (self.bridge) |hook| hook.pollFn(hook.context, &self.device, &self.script);
        }
        if (!self.fs_only) {
            if (self.host.isDeviceMode()) {
                self.script_hs.tickHs(&self.host);
            } else {
                self.host.pumpHost();
            }
        }
    }

    /// Active USB interrupt and D0FIFO/D1FIFO DMA request (`DREQE`) ELC events.
    pub fn dueEvents(self: *const Usb) Due {
        var due = Due{};
        const fs_int = if (self.fs_only) event.ra8e1.usbfs_int else event.usbfs_int;
        const fs_f0 = if (self.fs_only) event.ra8e1.usbfs_fifo_0 else event.usbfs_fifo_0;
        const fs_f1 = if (self.fs_only) event.ra8e1.usbfs_fifo_1 else event.usbfs_fifo_1;
        if (self.device.interruptLine()) due.appendAssumeCapacity(fs_int);
        if (self.device.dmaRequestActive(0)) due.appendAssumeCapacity(fs_f0);
        if (self.device.dmaRequestActive(1)) due.appendAssumeCapacity(fs_f1);
        if (!self.fs_only) {
            if (self.host.interruptLine()) due.appendAssumeCapacity(event.usbhs_int);
            if (self.host.dmaRequestActive(0)) due.appendAssumeCapacity(event.usbhs_fifo_0);
            if (self.host.dmaRequestActive(1)) due.appendAssumeCapacity(event.usbhs_fifo_1);
        }
        return due;
    }

    pub fn quiet(self: *const Usb) bool {
        if (!self.host.quiet()) return false;
        if (!self.device.quiet()) return false;
        if (!self.script.quiet(&self.device)) return false;
        if (!self.fs_only and !self.script_hs.quietHs(&self.host)) return false;
        if (self.host.dmaRequestActive(0) or self.host.dmaRequestActive(1)) return false;
        // A bridge polls the device each boundary, so while the line is up
        // its rhythm is one poll per boundary and a wider stretch would
        // change it (RA8EMU-938). Nothing to poll below Powered.
        if (self.bridge != null and !self.device.isHostMode() and self.device.lineState() == usbhs.regs.port.lnst_j) return false;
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

test "USBHS High-Speed Device enumerates to Configured via scripted host and raises USBHS_INT + DREQE FIFO events" {
    const regs = usbhs.regs;
    var bus = periph.Bus.init(std.testing.allocator);
    defer bus.deinit();
    var board = Usb{};
    try board.attach(&bus);

    // Bring up USBHS PHY and enable High-Speed Device mode (DCFM=0, HSE=1, CNEN=1, DPRPU=1, USBE=1)
    board.host.write(regs.window.base + regs.reg.physet, 2, regs.physet.clksel_24);
    board.host.write(regs.window.base + regs.reg.lpsts, 2, regs.lpsts.suspendm);
    board.host.write(
        regs.window.base + regs.reg.syscfg,
        2,
        regs.syscfg.usbe | regs.syscfg.hse | regs.syscfg.cnen | regs.syscfg.dprpu,
    );
    board.host.write(regs.window.base + regs.reg.intsts0, 2, ~@as(u32, regs.int0.dvst | regs.int0.vbint));
    board.host.write(regs.window.base + regs.reg.intenb0, 2, regs.int0.ctrt);
    try std.testing.expectEqual(@as(u32, regs.port.rhst_high), board.host.read(regs.window.base + regs.reg.dvstctr0, 2) & regs.port.rhst_mask);

    // Step scripted host through Device Descriptor + SET_ADDRESS + Config + SET_CONFIGURATION
    const dev_desc = [18]u8{ 18, 1, 0x00, 0x02, 0, 0, 0, 64, 0x5B, 0x04, 0x02, 0x00, 0, 1, 0, 0, 0, 1 };
    const cfg_desc = [18]u8{
        9, 2, 18, 0, 1, 1,    0, 0x80, 50,
        9, 4, 0,  0, 0, 0xFF, 0, 0,    0,
    };
    var saw_hs_irq = false;
    var step: u32 = 0;
    while (step < 120 and !board.script_hs.done()) : (step += 1) {
        board.tick();
        const due = board.dueEvents();
        for (due.constSlice()) |ev| {
            if (ev == event.usbhs_int) saw_hs_irq = true;
        }
        const sts = board.host.read(regs.window.base + regs.reg.intsts0, 2);
        if (sts & regs.int0.valid != 0) {
            board.host.write(regs.window.base + regs.reg.intsts0, 2, ~@as(u32, regs.int0.valid | regs.int0.ctrt));
            const req = board.host.read(regs.window.base + regs.reg.usbreq, 2);
            const val = board.host.read(regs.window.base + regs.reg.usbval, 2);
            const len = board.host.read(regs.window.base + regs.reg.usbleng, 2);
            if (req == 0x0680 and val == 0x0100) {
                board.host.write(regs.window.base + regs.reg.cfifosel, 2, regs.fifo.isel);
                for (dev_desc) |b| {
                    board.host.write(regs.window.base + regs.reg.cfifo, 1, b);
                }
                board.host.write(regs.window.base + regs.reg.cfifoctr, 2, regs.fifo.bval);
            } else if (req == 0x0680 and val == 0x0200) {
                board.host.write(regs.window.base + regs.reg.cfifosel, 2, regs.fifo.isel);
                for (cfg_desc[0..@min(len, cfg_desc.len)]) |b| {
                    board.host.write(regs.window.base + regs.reg.cfifo, 1, b);
                }
                board.host.write(regs.window.base + regs.reg.cfifoctr, 2, regs.fifo.bval);
            } else if (req == 0x0880) {
                board.host.write(regs.window.base + regs.reg.cfifosel, 2, regs.fifo.isel);
                board.host.write(regs.window.base + regs.reg.cfifo, 1, 1);
                board.host.write(regs.window.base + regs.reg.cfifoctr, 2, regs.fifo.bval);
            } else if (req == 0x0080) {
                board.host.write(regs.window.base + regs.reg.cfifosel, 2, regs.fifo.isel);
                board.host.write(regs.window.base + regs.reg.cfifo, 2, 0x0001);
                board.host.write(regs.window.base + regs.reg.cfifoctr, 2, regs.fifo.bval);
            }
            board.host.write(regs.window.base + regs.reg.dcpctr, 2, regs.dcpctr.ccpl | regs.dcpctr.pid_buf);
        }
    }
    try std.testing.expect(saw_hs_irq);
    try std.testing.expect(board.script_hs.done());
    try std.testing.expectEqualSlices(u8, &dev_desc, &board.script_hs.device);

    // Arm PIPE1 IN on D0FIFO with DREQE -> dueEvents emits usbhs_fifo_0
    board.host.write(regs.window.base + regs.reg.pipesel, 2, 1);
    board.host.write(regs.window.base + regs.reg.pipecfg, 2, regs.pipe.type_bulk | regs.pipe.dir_transmit | 1);
    board.host.write(regs.window.base + regs.reg.pipemaxp, 2, 64);
    board.host.write(regs.window.base + regs.reg.pipesel, 2, 0);
    board.host.write(regs.window.base + regs.reg.d0fifosel, 2, (regs.dfifo.mbw_16 << regs.dfifo.mbw_shift) | regs.dfifo.dreqe | 1);
    var saw_hs_f0 = false;
    for (board.dueEvents().constSlice()) |ev| {
        if (ev == event.usbhs_fifo_0) saw_hs_f0 = true;
    }
    try std.testing.expect(saw_hs_f0);
}

test "FPB-RA8E1 attachFs supports USBFS Full-Speed Host enumeration + bulk echo + RA8E1 FIFO DMA events" {
    const regs = usbhs.regs;
    var bus = periph.Bus.init(std.testing.allocator);
    defer bus.deinit();
    var board = Usb{};
    try board.attachFs(&bus);
    try std.testing.expect(board.fs_only);

    // Enable USBFS Host mode (DCFM=1) + VBUSEN + INTENB1.ATTCH
    board.device.write(testAt(regs.reg.syscfg), 2, regs.syscfg.scke | regs.syscfg.dcfm | regs.syscfg.drpd | regs.syscfg.usbe);
    board.device.write(testAt(regs.reg.intenb1), 2, regs.int1.attch | regs.int1.sack);
    board.device.write(testAt(regs.reg.dvstctr0), 2, regs.port.vbusen);
    try std.testing.expectEqual(@as(u32, regs.port.lnst_j), board.device.read(testAt(regs.reg.syssts0), 2));
    try std.testing.expect(board.device.read(testAt(regs.reg.intsts1), 2) & regs.int1.attch != 0);

    // RA8E1 USBFS_INT event number is 0x05A
    var saw_e1_int = false;
    for (board.dueEvents().constSlice()) |ev| {
        if (ev == event.ra8e1.usbfs_int) saw_e1_int = true;
    }
    try std.testing.expect(saw_e1_int);
    board.device.write(testAt(regs.reg.intsts1), 2, ~@as(u32, regs.int1.attch));

    // Port reset -> Full-Speed RHST, then GET_DESCRIPTOR(Device) + SET_ADDRESS + SET_CONFIGURATION against board.echo
    board.device.write(testAt(regs.reg.dvstctr0), 2, regs.port.vbusen | regs.port.usbrst);
    board.device.write(testAt(regs.reg.dvstctr0), 2, regs.port.vbusen | regs.port.uact_hw);
    try std.testing.expectEqual(@as(u32, regs.port.rhst_full), board.device.read(testAt(regs.reg.dvstctr0), 2) & regs.port.rhst_mask);

    board.device.write(testAt(regs.reg.usbreq), 2, 0x0680);
    board.device.write(testAt(regs.reg.usbval), 2, 0x0100);
    board.device.write(testAt(regs.reg.usbindx), 2, 0);
    board.device.write(testAt(regs.reg.usbleng), 2, 18);
    board.device.write(testAt(regs.reg.dcpctr), 2, regs.dcpctr.sureq);
    try std.testing.expect(board.device.read(testAt(regs.reg.intsts1), 2) & regs.int1.sack != 0);
    board.device.write(testAt(regs.reg.intsts1), 2, ~@as(u32, regs.int1.sack));
    try std.testing.expect(board.device.read(testAt(regs.reg.brdysts), 2) & regs.status.dcp != 0);
    board.device.write(testAt(regs.reg.cfifosel), 2, 0);
    try std.testing.expectEqual(@as(u32, 0x0200_0112), board.device.read(testAt(regs.reg.cfifo), 4));
    board.device.write(testAt(regs.reg.dcpctr), 2, regs.dcpctr.ccpl);

    // SET_ADDRESS(2) + SET_CONFIGURATION(1)
    board.device.write(testAt(regs.reg.usbreq), 2, 0x0500);
    board.device.write(testAt(regs.reg.usbval), 2, 2);
    board.device.write(testAt(regs.reg.usbleng), 2, 0);
    board.device.write(testAt(regs.reg.dcpctr), 2, regs.dcpctr.sureq);
    board.device.write(testAt(regs.reg.dcpctr), 2, regs.dcpctr.ccpl);
    board.device.write(testAt(regs.reg.usbreq), 2, 0x0900);
    board.device.write(testAt(regs.reg.usbval), 2, 1);
    board.device.write(testAt(regs.reg.usbleng), 2, 0);
    board.device.write(testAt(regs.reg.dcpctr), 2, regs.dcpctr.sureq);
    board.device.write(testAt(regs.reg.dcpctr), 2, regs.dcpctr.ccpl);

    // Bulk OUT on PIPE1 via D0FIFO (DREQE -> RA8E1 FIFO_0 = 0x058) and echo back on PIPE2 via D1FIFO (RA8E1 FIFO_1 = 0x059)
    board.device.write(testAt(regs.reg.pipesel), 2, 1);
    board.device.write(testAt(regs.reg.pipecfg), 2, regs.pipe.dir_transmit | 2);
    board.device.write(testAt(regs.reg.pipemaxp), 2, 4);
    board.device.write(testAt(regs.reg.pipectr), 2, regs.pipe.pid_buf);
    board.device.write(testAt(regs.reg.pipesel), 2, 2);
    board.device.write(testAt(regs.reg.pipecfg), 2, 1);
    board.device.write(testAt(regs.reg.pipemaxp), 2, 64);
    board.device.write(testAt(regs.reg.pipectr + 2), 2, regs.pipe.pid_buf);
    board.device.write(testAt(regs.reg.pipesel), 2, 0);

    board.device.write(testAt(regs.reg.d0fifosel), 2, (regs.dfifo.mbw_32 << regs.dfifo.mbw_shift) | regs.dfifo.dreqe | 1);
    var saw_f0 = false;
    for (board.dueEvents().constSlice()) |ev| {
        if (ev == event.ra8e1.usbfs_fifo_0) saw_f0 = true;
    }
    try std.testing.expect(saw_f0);
    board.device.write(testAt(regs.reg.d0fifo), 4, 0x3841_5221); // "!RA8"

    board.device.write(testAt(regs.reg.d1fifosel), 2, (regs.dfifo.mbw_32 << regs.dfifo.mbw_shift) | regs.dfifo.dreqe | regs.dfifo.dclrm | 2);
    board.tick();
    var saw_f1 = false;
    for (board.dueEvents().constSlice()) |ev| {
        if (ev == event.ra8e1.usbfs_fifo_1) saw_f1 = true;
    }
    try std.testing.expect(saw_f1);
    try std.testing.expectEqual(@as(u32, 0x3841_5221), board.device.read(testAt(regs.reg.d1fifo), 4));
}

test "bidirectional loopBack routes USBFS Host (DCFM=1) <-> USBHS Device (DCFM=0)" {
    const regs = usbhs.regs;
    var bus = periph.Bus.init(std.testing.allocator);
    defer bus.deinit();
    var board = Usb{};
    try board.attach(&bus);
    board.loopBack();

    // Configure USBHS as High-Speed Device (DCFM=0)
    board.host.write(regs.window.base + regs.reg.physet, 2, regs.physet.clksel_24);
    board.host.write(regs.window.base + regs.reg.lpsts, 2, regs.lpsts.suspendm);
    board.host.write(
        regs.window.base + regs.reg.syscfg,
        2,
        regs.syscfg.usbe | regs.syscfg.hse | regs.syscfg.cnen | regs.syscfg.dprpu,
    );

    // Configure USBFS as Full-Speed Host (DCFM=1)
    board.device.write(testAt(regs.reg.syscfg), 2, regs.syscfg.scke | regs.syscfg.dcfm | regs.syscfg.drpd | regs.syscfg.usbe);
    board.device.write(testAt(regs.reg.dvstctr0), 2, regs.port.vbusen | regs.port.usbrst);
    board.device.write(testAt(regs.reg.dvstctr0), 2, regs.port.vbusen | regs.port.uact_hw);
    try std.testing.expectEqual(@as(u32, 1), board.host.dev.resets);

    // USBFS Host sends SET_ADDRESS(4) and SET_CONFIGURATION(1) to USBHS Device
    board.device.write(testAt(regs.reg.usbreq), 2, 0x0500);
    board.device.write(testAt(regs.reg.usbval), 2, 4);
    board.device.write(testAt(regs.reg.usbleng), 2, 0);
    board.device.write(testAt(regs.reg.dcpctr), 2, regs.dcpctr.sureq);
    try std.testing.expectEqual(@as(u32, 4), board.host.read(regs.window.base + regs.reg.usbaddr, 2));
    board.device.write(testAt(regs.reg.dcpctr), 2, regs.dcpctr.ccpl);

    board.device.write(testAt(regs.reg.usbreq), 2, 0x0900);
    board.device.write(testAt(regs.reg.usbval), 2, 1);
    board.device.write(testAt(regs.reg.usbleng), 2, 0);
    board.device.write(testAt(regs.reg.dcpctr), 2, regs.dcpctr.sureq);
    try std.testing.expectEqual(
        @as(u32, regs.int0.dvsq_configured),
        board.host.read(regs.window.base + regs.reg.intsts0, 2) & regs.int0.dvsq_mask,
    );
    board.host.write(regs.window.base + regs.reg.dcpctr, 2, regs.dcpctr.ccpl | regs.dcpctr.pid_buf);
    board.device.write(testAt(regs.reg.dcpctr), 2, regs.dcpctr.ccpl);

    // Bulk OUT from USBFS Host PIPE1 -> USBHS Device PIPE2 (EP2 OUT)
    board.host.write(regs.window.base + regs.reg.pipesel, 2, 2);
    board.host.write(regs.window.base + regs.reg.pipecfg, 2, regs.pipe.type_bulk | 2);
    board.host.write(regs.window.base + regs.reg.pipemaxp, 2, 64);
    board.host.write(regs.window.base + regs.reg.pipesel, 2, 0);

    board.device.write(testAt(regs.reg.pipesel), 2, 1);
    board.device.write(testAt(regs.reg.pipecfg), 2, regs.pipe.dir_transmit | 2);
    board.device.write(testAt(regs.reg.pipemaxp), 2, 64);
    board.device.write(testAt(regs.reg.pipectr), 2, regs.pipe.pid_buf);
    board.device.write(testAt(regs.reg.cfifosel), 2, regs.fifo.isel | 1);
    board.device.write(testAt(regs.reg.cfifo), 4, 0x5453_4F48); // "HOST"
    board.device.write(testAt(regs.reg.cfifoctr), 2, regs.fifo.bval);

    try std.testing.expect(board.host.read(regs.window.base + regs.reg.brdysts, 2) & (1 << 2) != 0);
    board.host.write(regs.window.base + regs.reg.cfifosel, 2, 2);
    try std.testing.expectEqual(@as(u32, 0x5453_4F48), board.host.read(regs.window.base + regs.reg.cfifo, 4));
}

test "D0FIFO DREQE triggers DTC transfer across board boundary into guest SRAM" {
    const Board = @import("../board.zig").Board;
    const boundary = @import("../boundary.zig");
    const chip = @import("ra8_chip");
    const wiring = @import("../wiring.zig");
    const dtc = chip.periph.dtc;
    const icu = chip.periph.icu;
    const memmap = chip.core.memmap;
    const Store = chip.core.cpu.memory.store.Store;
    const regs = usbhs.regs;

    const board = try std.testing.allocator.create(Board);
    defer {
        board.deinit();
        std.testing.allocator.destroy(board);
    }
    board.* = Board.init(std.testing.allocator);
    var store = try Store.init(null);
    defer store.deinit();
    try wiring.attachBlocks(board, .{ .store = &store });
    const MmioReader = struct {
        board: *Board,
        store: *Store,
        fn read(ctx: *anyopaque, address: u32, into: []u8) chip.core.cpu.memory.guest.Error!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (address >= 0x4000_0000 and address < 0x6000_0000) {
                const width: u3 = @intCast(@min(into.len, 4));
                const word = self.board.bus.read(address, width);
                for (into, 0..) |*byte, i| {
                    byte.* = @truncate(word >> @intCast(8 * i));
                }
                return;
            }
            self.store.read(.dtc0, address, into) catch return error.Unmapped;
        }
    };
    var reader: MmioReader = .{ .board = board, .store = &store };
    const guest: chip.core.cpu.memory.guest.Guest = .{
        .store = &store,
        .read_fn = MmioReader.read,
        .read_ctx = &reader,
    };

    // Bring up USBHS in High-Speed Device mode (DCFM=0), open bulk OUT PIPE2, aim D0FIFO with DREQE + DCLRM
    board.usb.host.write(regs.window.base + regs.reg.physet, 2, regs.physet.clksel_24);
    board.usb.host.write(regs.window.base + regs.reg.lpsts, 2, regs.lpsts.suspendm);
    board.usb.host.write(
        regs.window.base + regs.reg.syscfg,
        2,
        regs.syscfg.usbe | regs.syscfg.hse | regs.syscfg.cnen | regs.syscfg.dprpu,
    );
    board.usb.host.write(regs.window.base + regs.reg.pipesel, 2, 2);
    board.usb.host.write(regs.window.base + regs.reg.pipecfg, 2, regs.pipe.type_bulk | 2);
    board.usb.host.write(regs.window.base + regs.reg.pipemaxp, 2, 64);
    board.usb.host.write(regs.window.base + regs.reg.pipesel, 2, 0);
    board.usb.host.write(
        regs.window.base + regs.reg.d0fifosel,
        2,
        (regs.dfifo.mbw_32 << regs.dfifo.mbw_shift) | regs.dfifo.dreqe | regs.dfifo.dclrm | 2,
    );

    // Configure DTC slot 5 on ELC_EVENT_USBHS_FIFO_0 (0x2C1): 32-bit fixed SAR=D0FIFO -> inc DAR=SRAM, 2 words (8 bytes)
    const vector_base: u32 = memmap.sram_base;
    const ti_at: u32 = memmap.sram_base + 0x100;
    const dst_at: u32 = memmap.sram_base + 0x200;
    const slot: usize = 5;
    // MRA: MD=00 (normal), SZ=10 (32-bit word), SM=00 (fixed) -> 0x20; MRB: DM=10 (increment) -> 0x08
    const mr_word_fixed_to_inc: u32 = (@as(u32, 0x20) << 24) | (@as(u32, 0x08) << 16);
    board.transfers.write(dtc.win_base + dtc.off.dtcvbr, 4, vector_base);
    board.transfers.write(dtc.win_base + dtc.off.dtcst, 1, dtc.field.start);
    try guest.writeWord(dtc.entryAddress(vector_base, slot), ti_at);
    try guest.writeWord(ti_at + dtc.xfer.off.mr, mr_word_fixed_to_inc);
    try guest.writeWord(ti_at + dtc.xfer.off.sar, regs.window.base + regs.reg.d0fifo);
    try guest.writeWord(ti_at + dtc.xfer.off.dar, dst_at);
    try guest.writeWord(ti_at + dtc.xfer.off.counts, @as(u32, 2) << 16);
    board.events.write(icu.slotAddress(slot), 4, event.usbhs_fifo_0 | icu.field.dtce);

    // Deliver an 8-byte bulk OUT packet from the host; two boundary ticks drain it via DTC into SRAM
    try std.testing.expect(board.usb.host.deviceFar().bulkOut(2, "DMA_XFER"));
    try boundary.tick(board, guest, 100);
    try boundary.tick(board, guest, 100);

    var out: [8]u8 = @splat(0);
    try guest.read(dst_at, &out);
    try std.testing.expectEqualSlices(u8, "DMA_XFER", &out);
    try std.testing.expect(!board.usb.host.dmaRequestActive(0));
}
