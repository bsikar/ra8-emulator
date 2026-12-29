//! The session's plug hook for this board (RA8EMU-212): put a catalog part
//! on an endpoint mid-run, or take whatever is there off it.
//!
//! Unplugging leaves each line the way a missing part would. An I2C part
//! leaves its line's registry, so its address phase goes unacknowledged. An
//! SPI channel gets a stand-in that reads CIPO floating high (the
//! controller's own empty-channel read is left alone, which keeps recorded
//! runs identical). A UART channel goes silent. A GPIO pin goes back to its
//! pull state.
//!
//! It also keeps what sits where (RA8EMU-791): the run's `--attach` asks,
//! then each plug the session made and each unplug, so a client can list
//! the parts without reaching into a bus.
const std = @import("std");

const Board = @import("ra8_board").board.Board;
const catalog = @import("ra8_components").catalog;
const eink = @import("ra8_components").eink;
const endpoint = @import("ra8_components").endpoint;
const fault_lines = @import("ra8_components").fault.lines;
const parts = @import("ra8_components").parts;
const plug = @import("ra8_board").plug;
const riic_bus = @import("ra8_chip").periph.riic.bus;
const session_api = @import("../api.zig");
const spi = @import("ra8_chip").periph.spi;
const test_ra8_board = @import("ra8_board");
const test_ra8_chip = @import("ra8_chip");
const test_ra8_components = @import("ra8_components");

pub const Error = error{NothingFitted};

/// What an unplugged SPI select reads: nothing drives CIPO, so it floats.
pub const floating = struct {
    var unused: u8 = 0;

    fn exchange(_: *anyopaque, _: u8) u8 {
        return fault_lines.floating;
    }

    pub const device: spi.Device = .{ .context = &unused, .exchangeFn = exchange };

    pub fn holds(part: spi.Device) bool {
        return part.context == device.context;
    }
};

const max_instances = 256;
const max_fitted = max_instances + @typeInfo(@FieldType(plug.Asks, "asked")).array.len;

/// One endpoint and the catalog part on it, by name.
const Fitted = struct { at: endpoint.Endpoint, name: []const u8 };

pub const Plugs = struct {
    board: *Board,
    arena: std.mem.Allocator,
    panels: [spi.channel_count]?*eink.Panel = @splat(null),

    instances: [max_instances]catalog.Instance = undefined,
    instance_count: usize = 0,
    instance_endpoints: [max_instances]endpoint.Endpoint = undefined,
    /// Typed startup/reachable ownership installed by snapshot commit.
    snapshot_owned: [512]catalog.Instance = undefined,
    snapshot_owned_count: usize = 0,
    snapshot_endpoints: [512]endpoint.Endpoint = undefined,
    fitted: [max_fitted]Fitted = undefined,
    fitted_count: usize = 0,

    pub fn init(board: *Board, arena: std.mem.Allocator) Plugs {
        var self: Plugs = .{ .board = board, .arena = arena };
        for (board.asks.asked[0..board.asks.count]) |asked| {
            if (asked.name.len != 0) self.note(asked.at, asked.name);
        }
        if (board.asks.attached_eink) |panel| {
            for (board.asks.asked[0..board.asks.count]) |asked| {
                if (!std.mem.eql(u8, asked.name, parts.panel_name) or asked.at != .spi) continue;
                self.panels[asked.at.spi.channel] = panel;
            }
        }
        return self;
    }

    pub fn deinit(self: *Plugs) void {
        while (self.snapshot_owned_count > 0) {
            self.snapshot_owned_count -= 1;
            catalog.Catalog.destroy(self.arena, self.snapshot_owned[self.snapshot_owned_count]);
        }
        while (self.instance_count > 0) {
            self.instance_count -= 1;
            catalog.Catalog.destroy(self.arena, self.instances[self.instance_count]);
        }
    }

    pub fn hook(self: *Plugs) session_api.PlugHook {
        return .{ .context = self, .plugFn = setErased };
    }

    /// Put a fresh `name` on `at`, or take what is there off it when null.
    pub fn set(self: *Plugs, at: endpoint.Endpoint, name: ?[]const u8) !void {
        const wanted = name orelse {
            try self.unplug(at);
            return self.forget(at);
        };
        if (self.instance_count == self.instances.len) return error.TooManyInstances;
        const made = try parts.all.make(self.arena, wanted, at);
        self.instances[self.instance_count] = made;
        self.instance_endpoints[self.instance_count] = at;
        self.instance_count += 1;
        errdefer {
            self.instance_count -= 1;
            catalog.Catalog.destroy(self.arena, made);
        }
        if (at == .spi) {
            const unit = &self.board.spi.channels[at.spi.channel];
            if (unit.device) |part| {
                if (floating.holds(part)) unit.device = null;
            }
            if (unit.devices[at.spi.select]) |part| {
                if (floating.holds(part)) unit.devices[at.spi.select] = null;
            }
        }
        try plug.one(self.board, made.device, at);
        self.note(at, made.model.name);
        if (std.mem.eql(u8, wanted, parts.panel_name)) {
            const panel: *eink.Panel = @ptrCast(@alignCast(made.state));
            panel.event_hook = self.board.panel.event_hook;
            self.panels[at.spi.channel] = panel;
            self.board.asks.attached_eink = panel;
        }
    }

    /// Each fitted part as `MODEL@ENDPOINT`, one per line, in the order
    /// they went on; `error.NoSpaceLeft` when `out` cannot hold them all.
    pub fn list(self: *const Plugs, out: []u8) ![]const u8 {
        var w: std.Io.Writer = .fixed(out);
        self.listTo(&w) catch return error.NoSpaceLeft;
        return w.buffered();
    }

    fn listTo(self: *const Plugs, w: *std.Io.Writer) std.Io.Writer.Error!void {
        for (self.fitted[0..self.fitted_count]) |part| {
            try w.print("{s}@", .{part.name});
            try part.at.write(w);
            try w.writeByte('\n');
        }
    }

    /// `name` is on `at` now, in place of whatever was.
    fn note(self: *Plugs, at: endpoint.Endpoint, name: []const u8) void {
        for (self.fitted[0..self.fitted_count]) |*part| {
            if (std.meta.eql(part.at, at)) {
                part.name = name;
                return;
            }
        }
        if (self.fitted_count == self.fitted.len) return;
        self.fitted[self.fitted_count] = .{ .at = at, .name = name };
        self.fitted_count += 1;
    }

    fn forget(self: *Plugs, at: endpoint.Endpoint) void {
        for (self.fitted[0..self.fitted_count], 0..) |part, index| {
            if (!std.meta.eql(part.at, at)) continue;
            std.mem.copyForwards(
                Fitted,
                self.fitted[index .. self.fitted_count - 1],
                self.fitted[index + 1 .. self.fitted_count],
            );
            self.fitted_count -= 1;
            return;
        }
    }

    fn setErased(context: *anyopaque, at: endpoint.Endpoint, name: ?[]const u8) anyerror!void {
        const self: *Plugs = @ptrCast(@alignCast(context));
        try self.set(at, name);
    }

    fn unplug(self: *Plugs, at: endpoint.Endpoint) Error!void {
        switch (at) {
            .i2c => |where| {
                _ = self.line(where.line).detach(where.address) orelse return Error.NothingFitted;
            },
            .spi => |where| try self.unplugSpi(where.channel, where.select),
            .uart => |where| {
                const unit = &self.board.serial.channels[where.channel];
                if (unit.device == null) return Error.NothingFitted;
                unit.device = null;
            },
            .gpio => |where| {
                if (!self.board.pins.wired.detach(where.port, where.pin)) return Error.NothingFitted;
                self.board.pins.release(where.port, where.pin);
            },
        }
    }

    fn unplugSpi(self: *Plugs, channel: usize, select: u2) Error!void {
        const unit = &self.board.spi.channels[channel];
        const part = unit.devices[select] orelse unit.device orelse return Error.NothingFitted;
        if (floating.holds(part)) return Error.NothingFitted;
        unit.devices[select] = null;
        if (unit.device != null and unit.device.?.context == part.context) unit.device = floating.device;
        const removed = self.panels[channel] orelse return;
        self.panels[channel] = null;
        if (self.board.asks.attached_eink != removed) return;
        self.board.asks.attached_eink = null;
        for (self.panels) |panel| {
            if (panel) |remaining| {
                self.board.asks.attached_eink = remaining;
                break;
            }
        }
    }

    fn line(self: *Plugs, which: endpoint.Line) *riic_bus.Registry {
        return switch (which) {
            .riic => &self.board.wire.controller.devices,
            .riic0 => &self.board.wire.controller.channel_devices[0],
            .riic1 => &self.board.wire.controller.channel_devices[1],
            .riic2 => &self.board.wire.controller.channel_devices[2],
            .touch => &self.board.wire.touchline.devices,
        };
    }
};

const test_self = @This();

const test_Board = test_ra8_board.board.Board;
const test_model = test_ra8_components.model;
const test_api = session_api;
const session_plug = test_self;
const test_Endpoint = test_model.endpoint.Endpoint;

const gauge_at: test_Endpoint = .{ .i2c = .{ .line = .riic, .address = 0x36 } };
const panel_at: test_Endpoint = .{ .spi = .{ .channel = 1, .select = 0 } };
const modem_at: test_Endpoint = .{ .uart = .{ .channel = 3 } };

const Rig = struct {
    arena: std.heap.ArenaAllocator,
    board: test_Board,
    plugs: session_plug.Plugs = undefined,
    session: test_api.Session = .{ .live = undefined },
    subscription: usize = undefined,

    fn setUp(self: *Rig) !void {
        self.arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        self.board = test_Board.init(std.testing.allocator);
        self.plugs = session_plug.Plugs.init(&self.board, self.arena.allocator());
        self.session.attachPlugs(self.plugs.hook());
        self.subscription = try self.session.subscribe();
    }

    fn tearDown(self: *Rig) void {
        self.board.deinit();
        self.arena.deinit();
    }

    fn gaugeAnswers(self: *Rig) bool {
        return self.board.wire.controller.devices.answering(0x36) != null;
    }

    fn panelLine(self: *Rig) ?test_ra8_chip.periph.spi.Device {
        return self.board.spi.channels[1].device;
    }

    fn modemLine(self: *Rig) ?test_ra8_chip.periph.sci.device.Device {
        return self.board.serial.channels[3].device;
    }
};

test "an unplugged gauge stops acknowledging, and comes back when plugged" {
    var rig: Rig = .{ .arena = undefined, .board = undefined };
    try rig.setUp();
    defer rig.tearDown();
    try rig.session.plug(.cpu0, gauge_at, "max17048");
    try std.testing.expect(rig.gaugeAnswers());
    try rig.session.unplug(.cpu0, gauge_at);
    try std.testing.expect(!rig.gaugeAnswers());
    try rig.session.plug(.cpu0, gauge_at, "max17048");
    try std.testing.expect(rig.gaugeAnswers());
    var events: [3]test_api.Event = undefined;
    const got = rig.session.pollEvents(rig.subscription, &events).?;
    try std.testing.expectEqual(@as(usize, 3), got.count);
    try std.testing.expectEqual(test_api.Event.Kind.plugged, events[0].kind);
    try std.testing.expectEqual(test_api.Event.Kind.unplugged, events[1].kind);
    try std.testing.expectEqual(test_api.Event.Kind.plugged, events[2].kind);
}

test "an unplugged panel leaves CIPO floating, and a new panel replaces it" {
    var rig: Rig = .{ .arena = undefined, .board = undefined };
    try rig.setUp();
    defer rig.tearDown();
    try rig.session.plug(.cpu0, panel_at, "eink");
    const first = rig.panelLine().?.context;
    try rig.session.unplug(.cpu0, panel_at);
    const out = rig.panelLine().?;
    try std.testing.expect(session_plug.floating.holds(out));
    for (0..4) |_| {
        try std.testing.expectEqual(@as(u8, 0xFF), out.exchange(0x12));
    }
    try rig.session.plug(.cpu0, panel_at, "eink");
    const back = rig.panelLine().?;
    try std.testing.expect(!session_plug.floating.holds(back));
    try std.testing.expect(back.context != first);
}

test "an unplugged modem leaves the line silent until it is plugged again" {
    var rig: Rig = .{ .arena = undefined, .board = undefined };
    try rig.setUp();
    defer rig.tearDown();
    try rig.session.plug(.cpu0, modem_at, "modem");
    try std.testing.expect(rig.modemLine() != null);
    try rig.session.unplug(.cpu0, modem_at);
    try std.testing.expect(rig.modemLine() == null);
    try rig.session.plug(.cpu0, modem_at, "modem");
    try std.testing.expect(rig.modemLine() != null);
}

test "an unplugged button lets its pin fall back to its pull state" {
    var rig: Rig = .{ .arena = undefined, .board = undefined };
    try rig.setUp();
    defer rig.tearDown();
    const plain: test_Endpoint = .{ .gpio = .{ .port = 1, .pin = 6 } };
    try rig.session.plug(.cpu0, plain, "button");
    try std.testing.expect(rig.board.pins.pinLevel(1, 6));
    try rig.session.unplug(.cpu0, plain);
    try std.testing.expect(!rig.board.pins.pinLevel(1, 6));
    try std.testing.expectEqual(@as(usize, 0), rig.board.pins.wired.count);
    const sw1 = test_ra8_board.switches.user[0];
    const switch_pin: test_Endpoint = .{ .gpio = .{ .port = sw1.port, .pin = sw1.pin } };
    try rig.session.plug(.cpu0, switch_pin, "button");
    try rig.session.unplug(.cpu0, switch_pin);
    try std.testing.expect(rig.board.pins.pinLevel(sw1.port, sw1.pin));
    try rig.session.plug(.cpu0, plain, "button");
    try std.testing.expect(rig.board.pins.pinLevel(1, 6));
    try std.testing.expectEqual(@as(usize, 1), rig.board.pins.wired.count);
}

test "empty endpoints, taken endpoints, unknown parts and GPIO are refused" {
    var bare: test_api.Session = .{ .live = undefined };
    try std.testing.expectError(test_api.Error.NoPlugs, bare.unplug(.cpu0, gauge_at));
    var rig: Rig = .{ .arena = undefined, .board = undefined };
    try rig.setUp();
    defer rig.tearDown();
    const empty = session_plug.Error.NothingFitted;
    try std.testing.expectError(empty, rig.session.unplug(.cpu0, gauge_at));
    try std.testing.expectError(empty, rig.session.unplug(.cpu0, panel_at));
    try std.testing.expectError(empty, rig.session.unplug(.cpu0, modem_at));
    try rig.session.plug(.cpu0, panel_at, "eink");
    try rig.session.unplug(.cpu0, panel_at);
    try std.testing.expectError(empty, rig.session.unplug(.cpu0, panel_at));
    try rig.session.plug(.cpu0, modem_at, "modem");
    try std.testing.expectError(error.ChannelTaken, rig.session.plug(.cpu0, modem_at, "modem"));
    try std.testing.expectError(error.UnknownModel, rig.session.plug(.cpu0, gauge_at, "nope"));
    const pin: test_Endpoint = .{ .gpio = .{ .port = 1, .pin = 6 } };
    try std.testing.expectError(empty, rig.session.unplug(.cpu0, pin));
    try std.testing.expectError(error.WrongEndpoint, rig.session.plug(.cpu0, gauge_at, "led"));
    var events: [3]test_api.Event = undefined;
    try std.testing.expectEqual(@as(usize, 3), rig.session.pollEvents(rig.subscription, &events).?.count);
}

const test_Board_2 = test_ra8_board.board.Board;
const test_model_2 = test_ra8_components.model;
const test_api_2 = session_api;
const test_session_plug_2 = test_self;
const test_Endpoint_2 = test_model_2.endpoint.Endpoint;
const request = test_model_2.request;

const test_gauge_at_2: test_Endpoint_2 = .{ .i2c = .{ .line = .riic, .address = 0x36 } };
const test_modem_at_2: test_Endpoint_2 = .{ .uart = .{ .channel = 3 } };

const test_Rig_2 = struct {
    arena: std.heap.ArenaAllocator,
    board: test_Board_2,
    plugs: test_session_plug_2.Plugs = undefined,
    session: test_api_2.Session = undefined,

    fn setUp(self: *test_Rig_2, asks: []const request.Request) void {
        self.arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        self.board = test_Board_2.init(std.testing.allocator);
        self.board.asks.keep(self.arena.allocator(), asks);
        self.plugs = test_session_plug_2.Plugs.init(&self.board, self.arena.allocator());
        self.session = .{ .live = undefined };
        self.session.attachEventClock(.{ .context = self, .nowFn = zero });
        self.session.attachPlugs(self.plugs.hook());
    }

    fn zero(_: *anyopaque) u64 {
        return 0;
    }

    fn tearDown(self: *test_Rig_2) void {
        self.board.deinit();
        self.arena.deinit();
    }

    fn expectList(self: *test_Rig_2, expected: []const u8) !void {
        var out: [256]u8 = undefined;
        try std.testing.expectEqualStrings(expected, try self.plugs.list(&out));
    }
};

test "the listing follows plugs and unplugs in the order parts went on" {
    var rig: test_Rig_2 = undefined;
    rig.setUp(&.{});
    defer rig.tearDown();
    try rig.expectList("");
    try rig.session.plug(.cpu0, test_gauge_at_2, "max17048");
    try rig.session.plug(.cpu0, test_modem_at_2, "modem");
    try rig.expectList("max17048@i2c:riic@0x36\nmodem@uart:sci3\n");
    try rig.session.unplug(.cpu0, test_gauge_at_2);
    try rig.expectList("modem@uart:sci3\n");
    try rig.session.plug(.cpu0, test_gauge_at_2, "max17048");
    try rig.expectList("modem@uart:sci3\nmax17048@i2c:riic@0x36\n");
}

test "the run's asks start the listing, and a plug on an ask's endpoint replaces it in place" {
    var rig: test_Rig_2 = undefined;
    rig.setUp(&.{ .{ .name = "max17048", .at = test_gauge_at_2 }, .{ .name = "modem", .at = test_modem_at_2 } });
    defer rig.tearDown();
    try rig.expectList("max17048@i2c:riic@0x36\nmodem@uart:sci3\n");
    try rig.session.plug(.cpu0, test_gauge_at_2, "max17048");
    try rig.session.unplug(.cpu0, test_gauge_at_2);
    try rig.expectList("modem@uart:sci3\n");
}

test "each listed line parses back with the --attach parser" {
    var rig: test_Rig_2 = undefined;
    rig.setUp(&.{});
    defer rig.tearDown();
    try rig.session.plug(.cpu0, test_gauge_at_2, "max17048");
    try rig.session.plug(.cpu0, test_modem_at_2, "modem");
    var out: [256]u8 = undefined;
    var lines = std.mem.tokenizeScalar(u8, try rig.plugs.list(&out), '\n');
    const first = try request.parse(lines.next().?);
    try std.testing.expectEqualStrings("max17048", first.name);
    try std.testing.expectEqual(test_gauge_at_2, first.at);
    const second = try request.parse(lines.next().?);
    try std.testing.expectEqual(test_modem_at_2, second.at);
    try std.testing.expect(lines.next() == null);
}

test "a buffer too small for the listing says so" {
    var rig: test_Rig_2 = undefined;
    rig.setUp(&.{});
    defer rig.tearDown();
    try rig.session.plug(.cpu0, test_gauge_at_2, "max17048");
    var out: [8]u8 = undefined;
    try std.testing.expectError(error.NoSpaceLeft, rig.plugs.list(&out));
}

test "an endpoint's text reads back as the same endpoint" {
    const all = [_]test_Endpoint_2{
        test_gauge_at_2,
        .{ .i2c = .{ .line = .touch, .address = 0x6B } },
        .{ .spi = .{ .channel = 1, .select = 0 } },
        test_modem_at_2,
        .{ .gpio = .{ .port = 0xB, .pin = 6 } },
    };
    for (all) |at| {
        var out: [32]u8 = undefined;
        var stream: std.Io.Writer = .fixed(&out);
        try at.write(&stream);
        try std.testing.expectEqual(at, try test_model_2.endpoint.parse(stream.buffered()));
    }
}
