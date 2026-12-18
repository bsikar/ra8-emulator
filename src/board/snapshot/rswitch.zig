//! The board's Ethernet switch in a snapshot (RA8EMU-683): both ports, their
//! PHYs, the wire peer, their agents, the forwarding engine, the setup
//! words, COMA, the gateway and pool, and the descriptor queues with their
//! DMA state, as one `rswitch` section.
//!
//! Not saved, because it is wiring that `attach` lays into the board itself:
//! each port's ESWM power domain, the gateway's view of the forwarding
//! words, the queues' view of the gateway mode, the DMA's guest memory, and
//! the MDIO and wire lines to the PHYs and the peer (RA8EMU-1042), which are
//! saved as board parts in their own right.
//! A load keeps the target's.
const std = @import("std");

const Board = @import("../board.zig").Board;
const fields = @import("ra8_snapshot").fields;
const file = @import("ra8_snapshot").file;

pub const Error = file.Error || fields.Error || error{Missing};

const skip: []const []const u8 = &.{
    "ports.domain",
    "ports.coma",
    "ports.mdio",
    "gateway.fwpc",
    "queues.mode",
    "queues.rings.memory",
    "queues.rings.link",
};

pub fn save(board: anytype, writer: anytype) !void {
    var counter: std.Io.Writer.Discarding = .init(&.{});
    try fields.writeExcept(&counter.writer, board.rswitch, skip);
    try file.writeSectionHeader(writer, .rswitch, counter.fullCount());
    try fields.writeExcept(writer, board.rswitch, skip);
}

/// All or nothing: the section is read over a copy, and the board changes
/// only once the whole section read cleanly.
pub fn load(board: anytype, bytes: []const u8) Error!void {
    const section = try file.Reader.find(bytes, .rswitch) orelse return Error.Missing;
    var cursor: fields.Cursor = .{ .bytes = section.payload };
    var copy = board.rswitch;
    try fields.readOver(&cursor, &copy, skip);
    if (!cursor.done()) return Error.BadValue;
    board.rswitch = copy;
}

const TestRswitch = @FieldType(Board, "rswitch");
const TestMachine = @FieldType(@FieldType(TestRswitch, "gateway"), "mode");

var test_fwpc_a: [3]u32 = .{ 1, 2, 3 };
var test_fwpc_b: [3]u32 = .{ 4, 5, 6 };
var test_mode_b: TestMachine = .{};

/// The Board's switch field, under the Board's name.
const TestStand = struct {
    rswitch: TestRswitch = .{},
};

fn testBusy() TestStand {
    var board: TestStand = .{};
    board.rswitch.ports[0].mpsm = 0x11;
    board.rswitch.ports[1].dark_reads = 4;
    board.rswitch.forward.ports[1][0] = 5;
    board.rswitch.gateway.inits = 2;
    board.rswitch.gateway.mode.commands = 3;
    board.rswitch.gateway.fwpc = &test_fwpc_a;
    board.rswitch.pool.cabpirm = 7;
    board.rswitch.queues.config[1] = 0x33;
    board.rswitch.queues.rings.tx_frames = 9;
    return board;
}

fn testSaved(board: *const TestStand, list: *std.Io.Writer.Allocating) !void {
    try file.writeHeader(&list.writer);
    try save(board, &list.writer);
}

test "the Ethernet switch round-trips" {
    var board = testBusy();
    board.rswitch.gateway.fwpc = null;
    var list = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer list.deinit();
    try testSaved(&board, &list);
    var target: TestStand = .{};
    try load(&target, list.written());
    try std.testing.expectEqualDeep(board, target);
}

test "a load keeps the target's wiring" {
    const board = testBusy();
    var list = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer list.deinit();
    try testSaved(&board, &list);
    var target: TestStand = .{};
    target.rswitch.gateway.fwpc = &test_fwpc_b;
    target.rswitch.queues.mode = &test_mode_b;
    try load(&target, list.written());
    try std.testing.expectEqual(@as(u32, 9), target.rswitch.queues.rings.tx_frames);
    try std.testing.expectEqual(@as(u32, 3), target.rswitch.gateway.mode.commands);
    try std.testing.expect(target.rswitch.gateway.fwpc.? == &test_fwpc_b);
    try std.testing.expect(target.rswitch.queues.mode.? == &test_mode_b);
    try std.testing.expect(target.rswitch.ports[0].domain == null);
    try std.testing.expect(target.rswitch.ports[0].coma == null);
}

test "a missing or short section changes nothing" {
    var list = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer list.deinit();
    try file.writeHeader(&list.writer);
    var target: TestStand = .{};
    try std.testing.expectError(error.Missing, load(&target, list.written()));
    list.clearRetainingCapacity();
    const board = testBusy();
    try testSaved(&board, &list);
    const cut = list.written()[0 .. list.written().len - 3];
    try std.testing.expect(std.meta.isError(load(&target, cut)));
    try std.testing.expectEqualDeep(TestStand{}, target);
}
