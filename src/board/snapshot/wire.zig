//! The board's I2C wire in a snapshot (RA8EMU-666): the RIIC channels, the
//! I3C touch line and the parts on both, as one `wire` section.
//!
//! Not saved, because it is wiring: the device registries (pointers to the
//! parts), each RIIC channel's rx clock (a pointer to the time base) and
//! `click` (which parts the board was built with). A registry's `held_low`
//! is the bus's own state, so it is.
const std = @import("std");

const fields = @import("ra8_snapshot").fields;
const file = @import("ra8_snapshot").file;
const i2c = @import("../i2c.zig");

pub const Error = file.Error || fields.Error || error{Missing};

pub fn save(board: anytype, writer: anytype) !void {
    var counter: std.Io.Writer.Discarding = .init(&.{});
    try body(&counter.writer, &board.wire);
    try file.writeSectionHeader(writer, .wire, counter.fullCount());
    try body(writer, &board.wire);
}

fn body(writer: anytype, wire: anytype) !void {
    for (wire.controller.channels) |channel| {
        try fields.writeExcept(writer, channel, .{"rx"});
        try fields.writeExcept(writer, channel.rx, .{"clock"});
    }
    try fields.write(writer, wire.controller.devices.held_low);
    for (wire.controller.channel_devices) |reg| {
        try fields.write(writer, reg.held_low);
    }
    try fields.writeExcept(writer, wire.touchline, .{"devices"});
    try fields.write(writer, wire.touchline.devices.held_low);
    try fields.write(writer, wire.expander);
    try fields.write(writer, wire.sensor);
    try fields.write(writer, wire.panel);
    try fields.write(writer, wire.imu);
    try fields.write(writer, wire.gauge);
}

/// All or nothing: the wire changes only once the whole section read
/// cleanly and every stage and queue index lands inside its buffer.
pub fn load(board: anytype, bytes: []const u8) Error!void {
    const section = try file.Reader.find(bytes, .wire) orelse return Error.Missing;
    var cursor: fields.Cursor = .{ .bytes = section.payload };
    var copy = board.wire;
    for (&copy.controller.channels) |*channel| {
        try fields.readOver(&cursor, channel, .{"rx"});
        try fields.readOver(&cursor, &channel.rx, .{"clock"});
    }
    copy.controller.devices.held_low = try fields.read(bool, &cursor);
    for (&copy.controller.channel_devices) |*reg| {
        reg.held_low = try fields.read(bool, &cursor);
    }
    try fields.readOver(&cursor, &copy.touchline, .{"devices"});
    copy.touchline.devices.held_low = try fields.read(bool, &cursor);
    copy.expander = try fields.read(@TypeOf(copy.expander), &cursor);
    copy.sensor = try fields.read(@TypeOf(copy.sensor), &cursor);
    copy.panel = try fields.read(@TypeOf(copy.panel), &cursor);
    copy.imu = try fields.read(@TypeOf(copy.imu), &cursor);
    copy.gauge = try fields.read(@TypeOf(copy.gauge), &cursor);
    if (!cursor.done() or !fits(&copy)) return Error.BadValue;
    board.wire = copy;
}

fn fits(wire: anytype) bool {
    for (wire.controller.channels) |channel| {
        if (channel.rx.staged_len > channel.rx.staged.len or channel.rx.served > channel.rx.staged_len) return false;
    }
    const line = wire.touchline;
    const panel = wire.panel;
    return wire.expander.pointer < wire.expander.registers.len and
        line.staged_len <= line.staged.len and
        line.served <= line.staged_len and
        panel.queued_len <= panel.queued.len and panel.queued_pos <= panel.queued_len;
}

const TestStand = struct { wire: i2c.Wire = .{} };

fn testBusy() TestStand {
    var board: TestStand = .{};
    board.wire.controller.channels[0].transfers = 5;
    board.wire.controller.channels[1].status = 0x40;
    board.wire.controller.devices.held_low = true;
    board.wire.controller.channel_devices[1].held_low = true;
    board.wire.controller.channel_devices[2].held_low = true;
    board.wire.touchline.transfers = 3;
    board.wire.touchline.staged_len = 2;
    board.wire.touchline.served = 1;
    board.wire.expander.writes = 2;
    board.wire.sensor.format = 0x30;
    board.wire.panel.queued_len = 1;
    board.wire.panel.reported = 4;
    board.wire.imu.reads = 6;
    board.wire.gauge.battery.soc_pct = 40;
    board.wire.gauge.high = 0x12;
    return board;
}

fn testSaved(board: *const TestStand, list: *std.Io.Writer.Allocating) !void {
    try file.writeHeader(&list.writer);
    try save(board, &list.writer);
}

test "a busy wire round-trips and the fresh wire keeps its registries" {
    const board = testBusy();
    var list = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer list.deinit();
    try testSaved(&board, &list);
    var fresh: TestStand = .{};
    try fresh.wire.controller.attachDevice(fresh.wire.expander.device());
    try load(&fresh, list.written());
    try std.testing.expect(fresh.wire.controller.devices.devices[0] != null);
    try std.testing.expect(fresh.wire.controller.devices.held_low);
    try std.testing.expect(!fresh.wire.controller.channel_devices[0].held_low);
    try std.testing.expect(fresh.wire.controller.channel_devices[1].held_low);
    try std.testing.expect(fresh.wire.controller.channel_devices[2].held_low);
    var again = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer again.deinit();
    try testSaved(&fresh, &again);
    try std.testing.expectEqualSlices(u8, list.written(), again.written());
    try std.testing.expectEqual(@as(u8, 40), fresh.wire.gauge.battery.soc_pct);
}

test "a stage or queue index past its buffer is BadValue and nothing changes" {
    var board = testBusy();
    board.wire.touchline.staged_len = board.wire.touchline.staged.len + 1;
    var list = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer list.deinit();
    try testSaved(&board, &list);
    var fresh: TestStand = .{};
    try std.testing.expectError(error.BadValue, load(&fresh, list.written()));
    board = testBusy();
    board.wire.panel.queued_pos = board.wire.panel.queued_len + 1;
    list.clearRetainingCapacity();
    try testSaved(&board, &list);
    try std.testing.expectError(error.BadValue, load(&fresh, list.written()));
    try std.testing.expectEqual(@as(u32, 0), fresh.wire.touchline.transfers);
}

test "a missing section or a cut payload leaves the wire untouched" {
    var list = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer list.deinit();
    try file.writeHeader(&list.writer);
    var fresh: TestStand = .{};
    fresh.wire.imu.writes = 9;
    try std.testing.expectError(error.Missing, load(&fresh, list.written()));
    const board = testBusy();
    list.clearRetainingCapacity();
    try testSaved(&board, &list);
    try std.testing.expect(std.meta.isError(load(&fresh, list.written()[0 .. list.written().len - 1])));
    try std.testing.expectEqual(@as(u32, 9), fresh.wire.imu.writes);
}

test "full expander pointer outside register file preserves target wire and devices" {
    var source = testBusy();
    source.wire.expander.pointer = 255;
    source.wire.expander.pointed = true;
    var bytes = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer bytes.deinit();
    try testSaved(&source, &bytes);
    var target = testBusy();
    try target.wire.controller.attachDevice(target.wire.expander.device());
    const context = target.wire.controller.devices.devices[0].?.context;
    try std.testing.expectError(error.BadValue, load(&target, bytes.written()));
    try std.testing.expectEqual(@as(u8, 0), target.wire.expander.pointer);
    try std.testing.expectEqual(@as(u32, 2), target.wire.expander.writes);
    try std.testing.expect(target.wire.controller.devices.devices[0].?.context == context);
}

test "wire snapshot load refuses out-of-range RIIC channel rx staged_len or served" {
    var src = testBusy();
    src.wire.controller.channels[0].rx.staged_len = src.wire.controller.channels[0].rx.staged.len + 1;
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try testSaved(&src, &out);

    var dst: TestStand = .{};
    try std.testing.expectError(Error.BadValue, load(&dst, out.written()));

    src.wire.controller.channels[0].rx.staged_len = 2;
    src.wire.controller.channels[0].rx.served = 3;
    out.clearRetainingCapacity();
    try testSaved(&src, &out);
    try std.testing.expectError(Error.BadValue, load(&dst, out.written()));
}
