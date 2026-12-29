//! `--usbip PORT` (RA8EMU-75 slice 4d): the live bridge rides the board's
//! USB tick, so it is polled at every boundary on both backends while the
//! firmware runs. It binds once the FS device has enumerated, serves the
//! host that imports it, and keeps listening after that host leaves.
//! Its events go to stderr, beside the gdb listener's.
const std = @import("std");

const bridge = @import("bridge.zig");
const ra8_board = @import("ra8_board");
const replay = @import("replay.zig");
const usb = @import("ra8_board").usb;
const usbfs = @import("ra8_chip").periph.usbfs;

const traffic = usb.traffic;

pub const Live = struct {
    link: bridge.Bridge,
    stopped: bool = false,
    /// What stands in for the host while a recording replays.
    replayer: replay.Replayer = .{},

    /// What the recorded port can ask of this bridge.
    pub const port: traffic.Port = .{
        .tapFn = tap,
        .feedFn = feed,
        .pumpFn = settle,
        .restoreFn = restore,
        .dropFn = drop,
    };

    fn tap(context: *anyopaque, sink: ?traffic.Sink) void {
        const self: *Live = @ptrCast(@alignCast(context));
        self.link.tap(sink);
    }

    fn feed(context: *anyopaque, device: *usbfs.Device, event: traffic.Event) anyerror!void {
        const self: *Live = @ptrCast(@alignCast(context));
        try self.replayer.feed(device, event);
    }

    fn restore(context: *anyopaque, event: traffic.Event) anyerror!void {
        const self: *Live = @ptrCast(@alignCast(context));
        try self.replayer.restore(event);
    }

    fn settle(context: *anyopaque, device: *usbfs.Device) void {
        const self: *Live = @ptrCast(@alignCast(context));
        self.replayer.settle(device);
    }

    fn drop(context: *anyopaque) void {
        const self: *Live = @ptrCast(@alignCast(context));
        self.link.drop();
    }

    fn poll(context: *anyopaque, device: *usbfs.Device, script: *const usbfs.host.Host) void {
        const self: *Live = @ptrCast(@alignCast(context));
        if (self.stopped) return;
        var stderr = std.Io.File.stderr().writerStreaming(self.link.io, &.{});
        const out = &stderr.interface;
        const event = self.link.poll(device, script) catch |err| {
            self.stopped = true;
            out.print("usbip: the bridge stopped ({s})\n", .{@errorName(err)}) catch |write_err| {
                std.log.err("usbip: bridge stopped ({s}; write failed: {s})", .{
                    @errorName(err), @errorName(write_err),
                });
            };
            return;
        };
        report(out, event, &self.link) catch |err| {
            std.log.warn("usbip: report failed: {s}", .{@errorName(err)});
        };
    }
};

/// Put a bridge on the board's USB tick when `port` is set. The bridge
/// lives as long as `allocator`; the run's arena outlives the
pub fn install(target: *usb.Usb, allocator: std.mem.Allocator, io: std.Io, port: ?u16) !void {
    const wanted = port orelse return;
    const live = try allocator.create(Live);
    errdefer allocator.destroy(live);
    live.* = .{ .link = try bridge.Bridge.init(allocator, io, wanted) };
    target.bridge = .{ .context = live, .pollFn = Live.poll, .port = Live.port };
}

/// Release a live bridge after the recorded wrapper has been removed.
pub fn uninstall(target: *usb.Usb, allocator: std.mem.Allocator) void {
    const hook = target.bridge orelse return;
    if (hook.pollFn != &Live.poll) return;
    const live: *Live = @ptrCast(@alignCast(hook.context));
    live.link.deinit(allocator);
    allocator.destroy(live);
    target.bridge = null;
}

/// One line for each event that changed something a user would see.
pub fn report(out: anytype, event: bridge.Event, link: *const bridge.Bridge) !void {
    switch (event) {
        .none => {},
        .listening => {
            const item = link.exported().?;
            try out.print(
                "usbip: exporting {s} ({x:0>4}:{x:0>4}) on 127.0.0.1:{d}\n",
                .{ item.device.busid, item.device.vendor, item.device.product, link.port().? },
            );
        },
        .attached => try out.print("usbip: a host imported {s}\n", .{link.exported().?.device.busid}),
        .hung_up => try out.print("usbip: the host detached; still listening on 127.0.0.1:{d}\n", .{link.port().?}),
        .unusable => try out.print("usbip: the FS device's descriptors are unusable; nothing exported\n", .{}),
    }
}

/// A CDC ACM test_device: class 0xEF/2/1 (IAD), VID 0x045B PID 0x5310, bcd 1.00.
const test_device = [_]u8{ 18, 1, 0x00, 0x02, 0xEF, 0x02, 0x01, 64, 0x5B, 0x04, 0x10, 0x53, 0x00, 0x01, 1, 2, 3, 1 };

/// Configuration 1: an IAD, a CDC communication interface with one
/// functional descriptor and an interrupt endpoint, a data interface with
/// two bulk endpoints, and an alternate setting that must not be listed.
const test_config = [_]u8{
    9,  2,  75,   0,    2,    1, 0,    0x80, 50,
    8,  11, 0,    2,    2,    2, 1,    0,    9,
    4,  0,  0,    1,    2,    2, 1,    0,    5,
    36, 0,  0x10, 0x01, 7,    5, 0x83, 3,    16,
    0,  16, 9,    4,    1,    0, 2,    0x0A, 0,
    0,  0,  7,    5,    0x81, 2, 0,    2,    0,
    7,  5,  0x01, 2,    0,    2, 0,    9,    4,
    1,  1,  0,    0x0A, 0,    0, 0,
};

fn enumerated() usbfs.host.Host {
    var script = usbfs.host.Host{};
    script.device = test_device;
    @memcpy(script.config[0..test_config.len], &test_config);
    script.config_len = test_config.len;
    script.step = .configured;
    return script;
}

test "no port asked for leaves the USB tick alone" {
    var emu_board = ra8_board.usb.Usb{};
    try install(&emu_board, std.testing.allocator, std.testing.io, null);
    try std.testing.expect(emu_board.bridge == null);
}

test "a port puts a bridge on the tick that waits for enumeration" {
    var emu_board = ra8_board.usb.Usb{};
    try install(&emu_board, std.testing.allocator, std.testing.io, 0);
    const hook = emu_board.bridge.?;
    const live: *Live = @ptrCast(@alignCast(hook.context));
    defer {
        live.link.deinit(std.testing.allocator);
        std.testing.allocator.destroy(live);
    }
    emu_board.tick();
    try std.testing.expectEqual(@as(?u16, null), live.link.port());
    try std.testing.expect(!live.stopped);
}

test "the events read as plain lines" {
    var link = try bridge.Bridge.init(std.testing.allocator, std.testing.io, 0);
    defer link.deinit(std.testing.allocator);
    var emu_board = usbfs.Device{};
    const script = enumerated();
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try report(&out.writer, try link.poll(&emu_board, &script), &link);
    try std.testing.expect(std.mem.startsWith(u8, out.written(), "usbip: exporting 1-1 (045b:5310) on 127.0.0.1:"));
    out.clearRetainingCapacity();
    try report(&out.writer, .attached, &link);
    try std.testing.expectEqualStrings("usbip: a host imported 1-1\n", out.written());
    out.clearRetainingCapacity();
    try report(&out.writer, .none, &link);
    try std.testing.expectEqual(@as(usize, 0), out.written().len);
}

test "uninstall releases the listener so a replacement can bind its port" {
    var emu_board = ra8_board.usb.Usb{};
    try install(&emu_board, std.testing.allocator, std.testing.io, 0);
    const live: *Live = @ptrCast(@alignCast(emu_board.bridge.?.context));
    var device_state = usbfs.Device{};
    const script = enumerated();
    _ = try live.link.poll(&device_state, &script);
    const port = live.link.port().?;
    uninstall(&emu_board, std.testing.allocator);
    try std.testing.expect(emu_board.bridge == null);
    try install(&emu_board, std.testing.allocator, std.testing.io, port);
    defer uninstall(&emu_board, std.testing.allocator);
    const replacement: *Live = @ptrCast(@alignCast(emu_board.bridge.?.context));
    _ = try replacement.link.poll(&device_state, &script);
    try std.testing.expectEqual(port, replacement.link.port().?);
}

test "install destroys Live without leaking when Bridge.init fails on OOM" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 1 });
    var emu_board = ra8_board.usb.Usb{};
    try std.testing.expectError(
        error.OutOfMemory,
        install(&emu_board, failing.allocator(), std.testing.io, 0),
    );
    try std.testing.expect(emu_board.bridge == null);
}
