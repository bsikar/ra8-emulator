//! The host on the far end of the USBFS jack, scripted: it takes a device
//! the pull-up attached through standard enumeration, one step per chunk
//! boundary, the way a PC would.
//!
//! Each step sends its SETUP through Device.setup, collects any IN data the
//! driver commits on the DCP, and waits for the driver to end the status
//! stage with CCPL before moving on. SET_ADDRESS needs no wait: the SIE
//! answers it. A step that takes longer than `patience` boundaries ends the
//! script in `failed`, so a driver that never answers cannot hold it forever.
const std = @import("std");

const regs = @import("../usbhs/regs.zig");
const usbfs = @import("usbfs.zig");
const usbhs = @import("../usbhs/usbhs.zig");

const chip_root = @import("../../root.zig");

pub const Step = enum {
    waiting,
    device_descriptor,
    set_address,
    config_descriptor,
    full_config,
    set_configuration,
    get_configuration,
    get_status,
    string_languages,
    string_product,
    set_interface,
    set_halt,
    clear_halt,
    configured,
    failed,
};

/// How the device ended a no-data request: CCPL, or a STALL on the DCP.
pub const Answer = enum { none, ack, stall };

pub const requests = struct {
    pub const address: u8 = 1;
    pub const device_descriptor = [8]u8{ 0x80, 0x06, 0x00, 0x01, 0x00, 0x00, 0x12, 0x00 };
    pub const set_address = [8]u8{ 0x00, 0x05, address, 0x00, 0x00, 0x00, 0x00, 0x00 };
    pub const config_descriptor = [8]u8{ 0x80, 0x06, 0x00, 0x02, 0x00, 0x00, 0x09, 0x00 };
    /// GET_DESCRIPTOR(Configuration) for `length` bytes: the whole set once
    /// the first nine have said how long it is.
    fn configDescriptor(length: u16) [8]u8 {
        return .{ 0x80, 0x06, 0x00, 0x02, 0x00, 0x00, @truncate(length), @truncate(length >> 8) };
    }
    pub const set_configuration = [8]u8{ 0x00, 0x09, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00 };
    pub const get_configuration = [8]u8{ 0x80, 0x08, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00 };
    /// SET_INTERFACE(alternate 0, interface 0): every configured device
    /// has interface 0, and a device with no alternates may STALL it.
    pub const set_interface = [8]u8{ 0x01, 0x0B, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00 };
    /// SET_FEATURE or CLEAR_FEATURE(ENDPOINT_HALT) on `endpoint`.
    fn endpointHalt(set: bool, endpoint: u8) [8]u8 {
        return .{ 0x02, if (set) 0x03 else 0x01, 0x00, 0x00, endpoint, 0x00, 0x00, 0x00 };
    }
    pub const get_status = [8]u8{ 0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x02, 0x00 };
    /// GET_DESCRIPTOR(String) `index` in `language`, for up to 255 bytes; the
    /// device ends it early with a short packet. Index 0 is the language list.
    fn stringDescriptor(index: u8, language: u16) [8]u8 {
        return .{ 0x80, 0x06, index, 0x03, @truncate(language), @truncate(language >> 8), 0xFF, 0x00 };
    }
};

/// The control endpoint's packet size: a packet shorter than this ends a read.
pub const max_packet: usize = 64;

pub const Host = struct {
    step: Step = .waiting,
    /// The step the script was on when it ended in failed, for the report.
    failed_on: Step = .waiting,
    /// Whether the current step's SETUP has gone out.
    sent: bool = false,
    /// Whether the current step's status-stage token has gone out.
    acked: bool = false,
    /// Boundaries spent on the current step, and how many it may take.
    waited: u32 = 0,
    patience: u32 = 20_000,
    /// What the device returned, for the run report.
    device: [18]u8 = @splat(0),
    /// The configuration descriptor set, as much of it as fits; config_len
    /// is how much of it the full read asked for, 0 until then.
    config: [255]u8 = @splat(0),
    config_len: u16 = 0,
    /// GET_CONFIGURATION's one byte and GET_STATUS's two, once configured.
    config_value: [1]u8 = .{0},
    status: [2]u8 = .{ 0, 0 },
    /// Set to stall when the device refused GET_CONFIGURATION or GET_STATUS.
    config_answer: Answer = .none,
    status_answer: Answer = .none,
    /// String descriptor 0 (the language IDs) and the iProduct string, as sent.
    languages: [255]u8 = @splat(0),
    product: [255]u8 = @splat(0),
    /// How the device answered SET_INTERFACE.
    interface: Answer = .none,
    /// How the device answered halting, then un-halting, its first endpoint.
    halt_set: Answer = .none,
    halt_clear: Answer = .none,
    got: u16 = 0,
    /// Whether the current read ended on a short packet.
    short: bool = false,

    /// Whether the script has nothing it could do at the next boundary
    /// (RA8EMU-938): settled in configured or failed, or waiting on a device
    /// the line cannot offer. A step in flight moves one step per boundary,
    /// so a wider stretch would skip one.
    pub fn quiet(self: *const Host, device: *const usbfs.Device) bool {
        switch (self.step) {
            .configured, .failed => return true,
            .waiting => return state(device) != usbfs.intsts0.dvsq_default,
            else => return false,
        }
    }

    pub fn quietHs(self: *const Host, hs: *const usbhs.Host) bool {
        switch (self.step) {
            .configured, .failed => return true,
            .waiting => {
                if (!hs.phy.powered() or !hs.isDeviceMode()) return true;
                return (hs.dev.interruptStatus() & regs.int0.dvsq_mask) != regs.int0.dvsq_default;
            },
            else => return false,
        }
    }

    pub fn tick(self: *Host, device: *usbfs.Device) void {
        if (device.isHostMode()) return;
        self.tickTarget(FsTarget{ .device = device });
    }

    pub fn tickHs(self: *Host, hs: *usbhs.Host) void {
        if (!hs.phy.powered() or !hs.isDeviceMode()) return;
        self.tickTarget(HsTarget{ .hs = hs });
    }

    fn tickTarget(self: *Host, target: anytype) void {
        switch (self.step) {
            .waiting => if (target.dvsq() == usbfs.intsts0.dvsq_default) self.advance(.device_descriptor),
            .device_descriptor => self.read(target, requests.device_descriptor, &self.device, .set_address),
            .set_address => {
                target.setup(requests.set_address);
                self.advance(.config_descriptor);
            },
            .config_descriptor => self.read(target, requests.config_descriptor, self.config[0..9], .full_config),
            .full_config => self.readAll(target),
            .set_configuration, .set_interface, .set_halt, .clear_halt => self.tickControlWrite(target),
            .get_configuration => self.read(target, requests.get_configuration, &self.config_value, .get_status),
            .get_status => self.read(target, requests.get_status, &self.status, .string_languages),
            .string_languages => self.readLanguages(target),
            .string_product => self.readProduct(target),
            .configured, .failed => {},
        }
    }

    fn tickControlWrite(self: *Host, target: anytype) void {
        switch (self.step) {
            .set_configuration => if (self.write(target, requests.set_configuration)) |answer| {
                self.advance(if (answer == .ack) .get_configuration else .failed);
            },
            .set_interface => if (self.write(target, requests.set_interface)) |answer| {
                self.interface = answer;
                self.advance(if (firstEndpoint(self.configuration()) != null) .set_halt else .configured);
            },
            .set_halt => if (self.write(target, requests.endpointHalt(true, self.endpoint()))) |answer| {
                self.halt_set = answer;
                self.advance(.clear_halt);
            },
            .clear_halt => if (self.write(target, requests.endpointHalt(false, self.endpoint()))) |answer| {
                self.halt_clear = answer;
                self.advance(.configured);
            },
            else => unreachable,
        }
    }

    /// The configuration descriptor bytes the host holds: the full set once
    /// it has been read, the first nine before that.
    pub fn configuration(self: *const Host) []const u8 {
        return self.config[0..if (self.config_len != 0) self.config_len else 9];
    }

    /// The second configuration read, for wTotalLength bytes (capped at the
    /// buffer). The length is taken once, from the header, before the read
    /// starts overwriting it. A set no longer than its header needs no
    /// second read.
    fn readAll(self: *Host, target: anytype) void {
        if (self.config_len == 0) {
            const declared = std.mem.readInt(u16, self.config[2..4], .little);
            self.config_len = @intCast(@min(declared, self.config.len));
        }
        const total = self.config_len;
        if (total <= 9) return self.advance(.set_configuration);
        self.read(target, requests.configDescriptor(self.config_len), self.config[0..total], .set_configuration);
    }

    /// String descriptor 0, only from a device that names a string. One
    /// whose iManufacturer, iProduct and iSerialNumber are all 0 has no
    /// strings at all (USB 2.0 9.6.7) and may stall the request.
    fn readLanguages(self: *Host, target: anytype) void {
        if (std.mem.allEqual(u8, self.device[14..17], 0)) return self.advance(.set_interface);
        self.read(target, requests.stringDescriptor(0, 0), &self.languages, .string_product);
    }

    /// The iProduct string in the device's first language; a device that
    /// names no product, or lists no language, has nothing to read.
    fn readProduct(self: *Host, target: anytype) void {
        const index = self.device[15];
        if (index == 0 or self.languages[0] < 4) return self.advance(.set_interface);
        const language = std.mem.readInt(u16, self.languages[2..4], .little);
        self.read(target, requests.stringDescriptor(index, language), &self.product, .set_interface);
    }

    /// The endpoint the halt requests aim at: the first one the set lists.
    fn endpoint(self: *const Host) u8 {
        return firstEndpoint(self.configuration()) orelse 0;
    }

    pub fn done(self: *const Host) bool {
        return self.step == .configured;
    }

    fn advance(self: *Host, next: Step) void {
        if (next == .failed) self.failed_on = self.step;
        self.step = next;
        self.sent = false;
        self.acked = false;
        self.waited = 0;
        self.got = 0;
        self.short = false;
    }

    fn patient(self: *Host) bool {
        self.waited += 1;
        if (self.waited <= self.patience) return true;
        self.failed_on = self.step;
        self.step = .failed;
        return false;
    }

    /// A control read: SETUP, IN packets until the requested length is in or
    /// a short packet ends it, the OUT status token on the next boundary,
    /// then the driver's CCPL.
    fn read(self: *Host, target: anytype, packet: [8]u8, into: []u8, next: Step) void {
        if (!self.send(target, packet)) return;
        if (!self.patient()) return;
        if (target.stalled()) return self.refused(next);
        var chunk: [max_packet]u8 = undefined;
        if (target.takeControlIn(&chunk)) |len| {
            const n = @min(len, into.len - self.got);
            @memcpy(into[self.got..][0..n], chunk[0..n]);
            self.got += n;
            if (len < max_packet) self.short = true;
        }
        if (self.got < into.len and !self.short) return;
        if (!self.acked) {
            target.statusStage();
            self.acked = true;
            return;
        }
        if (target.idle()) self.advance(next);
    }

    /// GET_CONFIGURATION, GET_STATUS and the string reads are probes: a
    /// device may STALL them, and the host notes it and moves on. A STALL
    /// on a descriptor read the host needs ends the script.
    fn refused(self: *Host, next: Step) void {
        switch (self.step) {
            .get_configuration => self.config_answer = .stall,
            .get_status => self.status_answer = .stall,
            .string_languages, .string_product => {},
            else => return self.advance(.failed),
        }
        self.advance(next);
    }

    /// A no-data request: SETUP, then the driver's CCPL or a STALL. Null
    /// while the driver has done neither; the caller picks the next step.
    fn write(self: *Host, target: anytype, packet: [8]u8) ?Answer {
        if (!self.send(target, packet)) return null;
        if (!self.patient()) return null;
        if (target.idle()) return .ack;
        if (target.stalled()) return .stall;
        return null;
    }

    /// True once the SETUP is out; the boundary that sends it does nothing else.
    fn send(self: *Host, target: anytype, packet: [8]u8) bool {
        if (self.sent) return true;
        target.setup(packet);
        self.sent = true;
        return false;
    }
};

const FsTarget = struct {
    device: *usbfs.Device,

    fn dvsq(self: FsTarget) u16 {
        return state(self.device);
    }

    fn setup(self: FsTarget, packet: [8]u8) void {
        self.device.setup(packet);
    }

    fn statusStage(self: FsTarget) void {
        self.device.statusStage();
    }

    fn takeControlIn(self: FsTarget, into: []u8) ?u16 {
        return self.device.control.hostTake(into);
    }

    fn stalled(self: FsTarget) bool {
        return self.device.read(usbfs.window.base + regs.reg.dcpctr, 2) & regs.dcpctr.pid_stall != 0;
    }

    fn idle(self: FsTarget) bool {
        return self.device.interruptStatus() & usbfs.intsts0.ctsq_mask == usbfs.intsts0.ctsq_idle;
    }
};

const HsTarget = struct {
    hs: *usbhs.Host,

    fn dvsq(self: HsTarget) u16 {
        return self.hs.dev.interruptStatus() & regs.int0.dvsq_mask;
    }

    fn setup(self: HsTarget, packet: [8]u8) void {
        self.hs.dev.setup(packet);
    }

    fn statusStage(self: HsTarget) void {
        self.hs.dev.statusStage();
    }

    fn takeControlIn(self: HsTarget, into: []u8) ?u16 {
        return self.hs.dev.hostTakeControlIn(into);
    }

    fn stalled(self: HsTarget) bool {
        return self.hs.dev.dcpStalled();
    }

    fn idle(self: HsTarget) bool {
        return self.hs.dev.interruptStatus() & regs.int0.ctsq_mask == regs.int0.ctsq_idle;
    }
};

fn state(device: *const usbfs.Device) u16 {
    if (device.isHostMode()) return usbfs.intsts0.dvsq_powered;
    return device.interruptStatus() & usbfs.intsts0.dvsq_mask;
}

/// The bEndpointAddress of the first endpoint descriptor in a configuration
/// set, walking descriptors by bLength; null when it lists none.
fn firstEndpoint(set: []const u8) ?u8 {
    var at: usize = 0;
    while (at + 2 < set.len) {
        const length = set[at];
        if (length < 2 or length > set.len - at) return null;
        if (set[at + 1] == 5 and length >= 3) return set[at + 2];
        at += length;
    }
    return null;
}

const test_usbfs = chip_root.periph.usbfs;

const test_regs = chip_root.periph.usbhs.regs;

const test_Host = test_usbfs.host.Host;

fn test_at(offset: u32) u32 {
    return test_usbfs.window.base + offset;
}

const test_device_descriptor = [18]u8{ 18, 1, 0x00, 0x02, 2, 0, 0, 64, 0x5B, 0x04, 0x01, 0x00, 0, 1, 1, 2, 3, 1 };

/// A whole configuration set: header, one interface, one bulk IN endpoint.
const test_config_descriptor = [25]u8{
    9, 2, 25,   0, 1,  1,    0, 0x80, 50,
    9, 4, 0,    0, 1,  0xFF, 0, 0,    0,
    7, 5, 0x81, 2, 64, 0,    0,
};

/// String descriptor 0 listing US English, and "RA8" as the iProduct string.
const test_languages = [4]u8{ 4, 3, 0x09, 0x04 };

const test_product = [8]u8{ 8, 3, 'R', 0, 'A', 0, '8', 0 };

fn attached() test_usbfs.Device {
    var device = test_usbfs.Device{};
    device.connectVbus();
    device.write(test_at(test_regs.reg.syscfg), 2, test_regs.syscfg.usbe | test_regs.syscfg.dprpu);
    return device;
}

fn test_send(device: *test_usbfs.Device, bytes: []const u8) void {
    device.write(test_at(test_regs.reg.cfifosel), 2, test_regs.fifo.isel);
    for (bytes) |byte| {
        device.write(test_at(test_regs.reg.cfifo), 1, byte);
    }
    device.write(test_at(test_regs.reg.cfifoctr), 2, test_regs.fifo.bval);
}

/// Answer a pending SETUP: descriptors for GET_DESCRIPTOR, nothing for the
/// rest, then CCPL to end the status stage.
fn test_answer(device: *test_usbfs.Device) void {
    const status = device.read(test_at(test_regs.reg.intsts0), 2);
    if (status & test_usbfs.intsts0.valid == 0) return;
    device.write(test_at(test_regs.reg.intsts0), 2, ~@as(u32, test_usbfs.intsts0.valid));
    const request = device.read(test_at(test_regs.reg.usbreq), 2);
    const value = device.read(test_at(test_regs.reg.usbval), 2);
    const length = device.read(test_at(test_regs.reg.usbleng), 2);
    if (request == 0x0680 and value == 0x0100) test_send(device, &test_device_descriptor);
    if (request == 0x0680 and value == 0x0200) test_send(
        device,
        test_config_descriptor[0..@min(length, test_config_descriptor.len)],
    );
    if (request == 0x0880) test_send(device, &.{1});
    if (request == 0x0680 and value == 0x0300) test_send(device, &test_languages);
    if (request == 0x0680 and value == 0x0302) test_send(device, &test_product);
    if (request == 0x0080) test_send(device, &.{ 1, 0 });
    device.write(test_at(test_regs.reg.dcpctr), 2, test_regs.dcpctr.ccpl | test_regs.dcpctr.pid_buf);
}

test "a device that answers is enumerated to Configured" {
    var device = attached();
    var host = test_Host{};
    var i: u32 = 0;
    while (i < 100 and !host.done()) : (i += 1) {
        host.tick(&device);
        test_answer(&device);
    }
    try std.testing.expect(host.done());
    try std.testing.expectEqualSlices(u8, &test_device_descriptor, &host.device);
    try std.testing.expectEqualSlices(u8, &test_config_descriptor, host.configuration());
    try std.testing.expectEqual(@as(u8, 1), host.config_value[0]);
    try std.testing.expectEqualSlices(u8, &.{ 1, 0 }, &host.status);
    try std.testing.expectEqualSlices(u8, &test_languages, host.languages[0..4]);
    try std.testing.expectEqualSlices(u8, &test_product, host.product[0..8]);
    try std.testing.expectEqual(test_usbfs.host.Answer.ack, host.interface);
    try std.testing.expectEqual(test_usbfs.host.Answer.ack, host.halt_set);
    try std.testing.expectEqual(test_usbfs.host.Answer.ack, host.halt_clear);
    const status = device.read(test_at(test_regs.reg.intsts0), 2);
    try std.testing.expectEqual(@as(u32, test_usbfs.intsts0.dvsq_configured), status & test_usbfs.intsts0.dvsq_mask);
    try std.testing.expectEqual(
        @as(u32, test_usbfs.host.requests.address),
        device.read(test_at(test_regs.reg.usbaddr), 2),
    );
}

test "the host waits while nothing pulls D+ up" {
    var device = test_usbfs.Device{};
    var host = test_Host{};
    host.tick(&device);
    host.tick(&device);
    try std.testing.expectEqual(test_usbfs.host.Step.waiting, host.step);
    try std.testing.expectEqual(@as(u32, 0), device.read(test_at(test_regs.reg.intsts0), 2) & test_usbfs.intsts0.valid);
}

test "a driver that never answers ends the script in failed" {
    var device = attached();
    var host = test_Host{ .patience = 5 };
    var i: u32 = 0;
    while (i < 20) : (i += 1) {
        host.tick(&device);
    }
    try std.testing.expectEqual(test_usbfs.host.Step.failed, host.step);
    try std.testing.expectEqual(test_usbfs.host.Step.device_descriptor, host.failed_on);
    try std.testing.expect(!host.done());
}

test "the host does not move on until the driver ends the status stage" {
    var device = attached();
    var host = test_Host{};
    host.tick(&device);
    host.tick(&device);
    test_send(&device, &test_device_descriptor);
    var i: u32 = 0;
    while (i < 5) : (i += 1) {
        host.tick(&device);
    }
    try std.testing.expectEqual(test_usbfs.host.Step.device_descriptor, host.step);
    device.write(test_at(test_regs.reg.dcpctr), 2, test_regs.dcpctr.ccpl);
    host.tick(&device);
    try std.testing.expectEqual(test_usbfs.host.Step.set_address, host.step);
}

test "once the data is in, the host sends the status token before waiting on CCPL" {
    var device = attached();
    var host = test_Host{};
    host.tick(&device);
    host.tick(&device);
    test_send(&device, &test_device_descriptor);
    host.tick(&device);
    host.tick(&device);
    const stage = device.interruptStatus() & test_usbfs.intsts0.ctsq_mask;
    try std.testing.expectEqual(test_usbfs.intsts0.ctsq_read_status, stage);
    try std.testing.expectEqual(test_usbfs.host.Step.device_descriptor, host.step);
}

test "the first read asks for the whole 18-byte device descriptor" {
    const packet = test_usbfs.host.requests.device_descriptor;
    try std.testing.expectEqualSlices(u8, &.{ 0x80, 0x06, 0x00, 0x01, 0, 0, 18, 0 }, &packet);
}

test "SET_ADDRESS moves the device to the host's one address" {
    const packet = test_usbfs.host.requests.set_address;
    try std.testing.expectEqualSlices(u8, &.{ 0x00, 0x05, 1, 0, 0, 0, 0, 0 }, &packet);
}

test "SET_CONFIGURATION picks configuration value 1" {
    const packet = test_usbfs.host.requests.set_configuration;
    try std.testing.expectEqualSlices(u8, &.{ 0x00, 0x09, 1, 0, 0, 0, 0, 0 }, &packet);
}

test "the second configuration read asks for wTotalLength bytes" {
    const packet = test_usbfs.host.requests.configDescriptor(75);
    try std.testing.expectEqualSlices(u8, &.{ 0x80, 0x06, 0x00, 0x02, 0x00, 0x00, 75, 0 }, &packet);
}

test "before the full read the host holds the nine-byte header" {
    var host = test_Host{};
    host.config[0] = 9;
    try std.testing.expectEqual(@as(usize, 9), host.configuration().len);
    host.config_len = 25;
    try std.testing.expectEqual(@as(usize, 25), host.configuration().len);
}

test "GET_CONFIGURATION asks for the one-byte configuration value" {
    const packet = test_usbfs.host.requests.get_configuration;
    try std.testing.expectEqualSlices(u8, &.{ 0x80, 0x08, 0, 0, 0, 0, 1, 0 }, &packet);
}

test "GET_STATUS asks the device for its two status bytes" {
    const packet = test_usbfs.host.requests.get_status;
    try std.testing.expectEqualSlices(u8, &.{ 0x80, 0x00, 0, 0, 0, 0, 2, 0 }, &packet);
}

test "after SET_CONFIGURATION the host reads the value back, then the status" {
    var device = attached();
    var host = test_Host{ .step = .set_configuration };
    var i: u32 = 0;
    while (i < 100 and host.step == .set_configuration) : (i += 1) {
        host.tick(&device);
        test_answer(&device);
    }
    try std.testing.expectEqual(test_usbfs.host.Step.get_configuration, host.step);
    while (i < 200 and host.step == .get_configuration) : (i += 1) {
        host.tick(&device);
        test_answer(&device);
    }
    try std.testing.expectEqual(test_usbfs.host.Step.get_status, host.step);
    try std.testing.expectEqual(@as(u8, 1), host.config_value[0]);
}

test "a device that never answers GET_STATUS leaves the host short of configured" {
    var device = attached();
    var host = test_Host{ .step = .get_status, .patience = 5 };
    var i: u32 = 0;
    while (i < 20) : (i += 1) {
        host.tick(&device);
    }
    try std.testing.expectEqual(test_usbfs.host.Step.failed, host.step);
}

test "a string read asks for up to 255 bytes of the index in that language" {
    const packet = test_usbfs.host.requests.stringDescriptor(2, 0x0409);
    try std.testing.expectEqualSlices(u8, &.{ 0x80, 0x06, 2, 3, 0x09, 0x04, 0xFF, 0 }, &packet);
}

test "a short packet ends a read before the requested length" {
    var device = attached();
    var host = test_Host{ .step = .string_languages };
    host.device[15] = 2;
    host.tick(&device);
    test_send(&device, &test_languages);
    host.tick(&device);
    host.tick(&device);
    try std.testing.expectEqual(
        test_usbfs.intsts0.ctsq_read_status,
        device.interruptStatus() & test_usbfs.intsts0.ctsq_mask,
    );
    try std.testing.expectEqualSlices(u8, &test_languages, host.languages[0..4]);
}

test "a device that names no product skips the product string" {
    var device = attached();
    var host = test_Host{ .step = .string_product };
    host.languages[0] = 4;
    host.tick(&device);
    try std.testing.expectEqual(test_usbfs.host.Step.set_interface, host.step);
}

test "the product string is asked for in the device's first language" {
    var device = attached();
    var host = test_Host{ .step = .string_product };
    host.device[15] = 2;
    @memcpy(host.languages[0..4], &test_languages);
    host.tick(&device);
    try std.testing.expectEqual(@as(u32, 0x0302), device.read(test_at(test_regs.reg.usbval), 2));
    try std.testing.expectEqual(@as(u32, 0x0409), device.read(test_at(test_regs.reg.usbindx), 2));
}

test "SET_INTERFACE asks for alternate 0 of interface 0" {
    const packet = test_usbfs.host.requests.set_interface;
    try std.testing.expectEqualSlices(u8, &.{ 0x01, 0x0B, 0, 0, 0, 0, 0, 0 }, &packet);
}

test "a STALL is a valid answer to SET_INTERFACE" {
    var device = attached();
    var host = test_Host{ .step = .set_interface };
    host.tick(&device);
    device.write(test_at(test_regs.reg.dcpctr), 2, test_regs.dcpctr.pid_stall);
    host.tick(&device);
    try std.testing.expectEqual(test_usbfs.host.Step.configured, host.step);
    try std.testing.expectEqual(test_usbfs.host.Answer.stall, host.interface);
}

test "a STALL on SET_CONFIGURATION ends the script in failed" {
    var device = attached();
    var host = test_Host{ .step = .set_configuration };
    host.tick(&device);
    device.write(test_at(test_regs.reg.dcpctr), 2, test_regs.dcpctr.pid_stall);
    host.tick(&device);
    try std.testing.expectEqual(test_usbfs.host.Step.failed, host.step);
    try std.testing.expectEqual(test_usbfs.host.Step.set_configuration, host.failed_on);
}

test "the halt requests name the feature and the endpoint" {
    try std.testing.expectEqualSlices(
        u8,
        &.{ 0x02, 0x03, 0, 0, 0x81, 0, 0, 0 },
        &test_usbfs.host.requests.endpointHalt(true, 0x81),
    );
    try std.testing.expectEqualSlices(
        u8,
        &.{ 0x02, 0x01, 0, 0, 0x81, 0, 0, 0 },
        &test_usbfs.host.requests.endpointHalt(false, 0x81),
    );
}

test "the first endpoint is found by walking the descriptors" {
    try std.testing.expectEqual(@as(?u8, 0x81), test_usbfs.host.firstEndpoint(&test_config_descriptor));
    try std.testing.expectEqual(@as(?u8, null), test_usbfs.host.firstEndpoint(test_config_descriptor[0..18]));
    try std.testing.expectEqual(@as(?u8, null), test_usbfs.host.firstEndpoint(&.{ 0, 2, 0 }));
}

test "the host halts the first endpoint, then clears it" {
    var device = attached();
    var host = test_Host{ .step = .set_halt };
    @memcpy(host.config[0..test_config_descriptor.len], &test_config_descriptor);
    host.config_len = test_config_descriptor.len;
    host.tick(&device);
    try std.testing.expectEqual(@as(u32, 0x0302), device.read(test_at(test_regs.reg.usbreq), 2));
    try std.testing.expectEqual(@as(u32, 0x81), device.read(test_at(test_regs.reg.usbindx), 2));
    device.write(test_at(test_regs.reg.dcpctr), 2, test_regs.dcpctr.ccpl);
    host.tick(&device);
    try std.testing.expectEqual(test_usbfs.host.Step.clear_halt, host.step);
    host.tick(&device);
    try std.testing.expectEqual(@as(u32, 0x0102), device.read(test_at(test_regs.reg.usbreq), 2));
    device.write(test_at(test_regs.reg.dcpctr), 2, test_regs.dcpctr.pid_stall);
    host.tick(&device);
    try std.testing.expectEqual(test_usbfs.host.Step.configured, host.step);
    try std.testing.expectEqual(test_usbfs.host.Answer.ack, host.halt_set);
    try std.testing.expectEqual(test_usbfs.host.Answer.stall, host.halt_clear);
}

test "a set with no endpoints skips the halt requests" {
    var device = attached();
    var host = test_Host{ .step = .set_interface };
    @memcpy(host.config[0..18], test_config_descriptor[0..18]);
    host.config_len = 18;
    host.tick(&device);
    device.write(test_at(test_regs.reg.dcpctr), 2, test_regs.dcpctr.ccpl);
    host.tick(&device);
    try std.testing.expectEqual(test_usbfs.host.Step.configured, host.step);
}

test "a device that names no strings skips string descriptor 0" {
    var device = attached();
    var host = test_Host{ .step = .string_languages };
    @memcpy(&host.device, &test_device_descriptor);
    @memset(host.device[14..17], 0);
    host.tick(&device);
    try std.testing.expectEqual(test_usbfs.host.Step.set_interface, host.step);
    try std.testing.expectEqual(@as(u32, 0), device.read(test_at(test_regs.reg.usbreq), 2));
}

test "a STALL on GET_CONFIGURATION is noted and the host moves on" {
    var device = attached();
    var host = test_Host{ .step = .get_configuration };
    host.tick(&device);
    device.write(test_at(test_regs.reg.dcpctr), 2, test_regs.dcpctr.pid_stall);
    host.tick(&device);
    try std.testing.expectEqual(test_usbfs.host.Step.get_status, host.step);
    try std.testing.expectEqual(test_usbfs.host.Answer.stall, host.config_answer);
}

test "a STALL on a descriptor read ends the script in failed" {
    var device = attached();
    var host = test_Host{ .step = .device_descriptor };
    host.tick(&device);
    device.write(test_at(test_regs.reg.dcpctr), 2, test_regs.dcpctr.pid_stall);
    host.tick(&device);
    try std.testing.expectEqual(test_usbfs.host.Step.failed, host.step);
    try std.testing.expectEqual(test_usbfs.host.Step.device_descriptor, host.failed_on);
}

test "firstEndpoint rejects a 2-byte endpoint descriptor and truncated trailing descriptors" {
    const short_ep = [_]u8{ 2, 5, 0x81, 0x02 };
    try std.testing.expectEqual(@as(?u8, null), test_usbfs.host.firstEndpoint(&short_ep));
    const truncated_ep = [_]u8{ 7, 5, 0x81, 0x02 };
    try std.testing.expectEqual(@as(?u8, null), test_usbfs.host.firstEndpoint(&truncated_ep));
}
