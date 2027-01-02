//! The board's USB side in a snapshot (RA8EMU-682): the HS host controller,
//! the FS device on the other jack and the scripted host on it, then the
//! MSC target, as one `usb` section.
//!
//! Not saved, because it is wiring: the cable between the jacks (laid by
//! `loopBack`; it holds a device pointer), the usbip bridge hook, the HS
//! transfer's far-end pointer and the echo device's pointer to the stick. A
//! load keeps the target's. The MSC target saves its own half
//! (components/usb/stick/snapshot.zig, RA8EMU-1104), after the rest.
const std = @import("std");

const Board = @import("../board.zig").Board;
const fields = @import("ra8_snapshot").fields;
const file = @import("ra8_snapshot").file;
const stick_half = @import("ra8_components").usb.stick.snapshot;

pub const Error = file.Error || fields.Error || error{Missing};

const skip: []const []const u8 = &.{ "host.xfer.far", "device.host_xfer.far", "echo.storage", "cable", "bridge", "stick" };

pub fn save(board: anytype, writer: anytype) !void {
    var counter: std.Io.Writer.Discarding = .init(&.{});
    try body(&counter.writer, board);
    try file.writeSectionHeader(writer, .usb, counter.fullCount());
    try body(writer, board);
}

fn body(writer: anytype, board: anytype) !void {
    try fields.writeExcept(writer, board.usb, skip);
    try stick_half.write(writer, &board.usb.stick);
}

/// All or nothing: the section is read over a copy, both cursors are
/// checked against the target's buffers, and only then does the board change.
pub fn load(board: anytype, bytes: []const u8) Error!void {
    const section = try file.Reader.find(bytes, .usb) orelse return Error.Missing;
    var cursor: fields.Cursor = .{ .bytes = section.payload };
    var usb = board.usb;
    try fields.readOver(&cursor, &usb, skip);
    const target = try stick_half.read(&cursor, &board.usb.stick);
    if (!cursor.done() or !target.fits()) return Error.BadValue;
    board.usb = usb;
    target.install(&board.usb.stick);
}

const TestUsb = @FieldType(Board, "usb");
const TestHook = @typeInfo(@FieldType(TestUsb, "bridge")).optional.child;
const TestDevice = @FieldType(TestUsb, "device");
const TestScript = @FieldType(TestUsb, "script");

var test_disk_a: [2048]u8 = @splat(0x5A);
var test_disk_b: [2048]u8 = @splat(0x5A);
var test_context: u8 = 0;

fn testPoll(ctx: *anyopaque, device: *TestDevice, host: *const TestScript) void {
    _ = ctx;
    _ = device;
    _ = host;
}

/// The Board's USB field, under the Board's name.
const TestStand = struct {
    usb: TestUsb = .{},

    fn on(disk: []u8) TestStand {
        var stand: TestStand = .{};
        stand.usb.stick.disk = disk;
        return stand;
    }
};

/// Fills `board` in place: the MSC cursor points into its own scratch, so
/// the stand must not move afterwards.
fn testFill(board: *TestStand) void {
    board.* = TestStand.on(&test_disk_a);
    board.usb.host.misaligned = 3;
    board.usb.host.xfer.setups = 5;
    board.usb.device.status = 0x12;
    board.usb.script.waited = 7;
    const storage = &board.usb.stick;
    storage.phase = .data_in;
    storage.tag = 0xCAFE;
    storage.commands = 4;
    for (&storage.scratch, 0..) |*byte, i| {
        byte.* = @intCast(i);
    }
    storage.data = storage.scratch[2..10];
    storage.sink = test_disk_a[512..1024];
}

fn testSaved(board: *const TestStand, list: *std.Io.Writer.Allocating) !void {
    try file.writeHeader(&list.writer);
    try save(board, &list.writer);
}

test "the USB side round-trips mid-command" {
    var board: TestStand = undefined;
    testFill(&board);
    var list = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer list.deinit();
    try testSaved(&board, &list);
    var target = TestStand.on(&test_disk_a);
    try load(&target, list.written());
    try std.testing.expectEqualDeep(board, target);
    const storage = &target.usb.stick;
    try std.testing.expect(storage.data.ptr == @as([*]const u8, &storage.scratch) + 2);
    try std.testing.expect(storage.sink.ptr == @as([*]u8, &test_disk_a) + 512);
}

test "a load keeps the target's wiring" {
    var board: TestStand = undefined;
    testFill(&board);
    var list = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer list.deinit();
    try testSaved(&board, &list);
    var target = TestStand.on(&test_disk_b);
    target.usb.bridge = TestHook{ .context = &test_context, .pollFn = testPoll };
    try load(&target, list.written());
    const storage = &target.usb.stick;
    try std.testing.expectEqual(@as(u32, 5), target.usb.host.xfer.setups);
    try std.testing.expect(storage.disk.ptr == @as([*]u8, &test_disk_b));
    try std.testing.expect(storage.sink.ptr == @as([*]u8, &test_disk_b) + 512);
    try std.testing.expect(target.usb.bridge.?.context == @as(*anyopaque, &test_context));
    try std.testing.expect(target.usb.cable == null);
}

test "a missing, short or unplaceable section changes nothing" {
    var list = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer list.deinit();
    try file.writeHeader(&list.writer);
    var target = TestStand.on(&test_disk_b);
    try std.testing.expectError(error.Missing, load(&target, list.written()));
    list.clearRetainingCapacity();
    var board: TestStand = undefined;
    testFill(&board);
    try testSaved(&board, &list);
    const cut = list.written()[0 .. list.written().len - 3];
    try std.testing.expect(std.meta.isError(load(&target, cut)));
    try std.testing.expectEqualDeep(TestStand.on(&test_disk_b), target);
    var diskless: TestStand = .{};
    try std.testing.expectError(error.BadValue, load(&diskless, list.written()));
    try std.testing.expectEqualDeep(TestStand{}, diskless);
}
