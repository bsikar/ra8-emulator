//! Option MRAM and the configured OSPI NOR contents in a snapshot
//! (RA8EMU-674), as one `storage` section.
//!
//! This file only keeps the order, which is the format: the option MRAM,
//! the xSPI controller, the NOR flash. The MRAM and the flash save their own
//! halves (chip/periph/mram/snapshot.zig,
//! components/nor_flash/snapshot.zig, RA8EMU-1104). The controller is
//! plain state apart from its wiring to the part and the OCTACLK watch.
const std = @import("std");

const Board = @import("../board.zig").Board;
const fields = @import("ra8_snapshot").fields;
const file = @import("ra8_snapshot").file;
const nor_half = @import("ra8_components").nor_flash.snapshot;
const options_half = @import("ra8_chip").periph.mram.snapshot;

pub const Error = file.Error || fields.Error || error{ Missing, OutOfMemory };
const controller_wiring = .{ "part", "part_cs1", "octa", "dotf" };

pub fn save(board: anytype, writer: anytype) !void {
    var counter: std.Io.Writer.Discarding = .init(&.{});
    try body(&counter.writer, board);
    try file.writeSectionHeader(writer, .storage, counter.fullCount());
    try body(writer, board);
}

fn body(writer: anytype, board: anytype) !void {
    try options_half.write(writer, &board.options);
    try fields.writeExcept(writer, board.flash, controller_wiring);
    try nor_half.write(writer, &board.nor);
}

/// All-or-nothing: parse and validate both sparse lists before replacing
/// either target, including the selected flash capacity.
pub fn load(board: anytype, bytes: []const u8) Error!void {
    const section = try file.Reader.find(bytes, .storage) orelse return Error.Missing;
    var cursor: fields.Cursor = .{ .bytes = section.payload };
    var options = try options_half.read(&cursor, &board.options);
    var controller = board.flash;
    try fields.readOver(&cursor, &controller, controller_wiring);
    const nor = try nor_half.read(&cursor);
    if (!cursor.done() or !options.fits() or !nor.fits(&board.nor)) return Error.BadValue;
    var cells = try options.build();
    errdefer cells.deinit();
    const flash = try nor.build(&board.nor);
    options.install(&board.options, cells);
    board.flash = controller;
    nor_half.install(&board.nor, flash);
}

const TestOptions = @FieldType(Board, "options");
const TestFlash = @FieldType(Board, "flash");
const TestNor = @FieldType(Board, "nor");

/// The Board's sparse memories, under the Board's names.
const TestStand = struct {
    options: TestOptions,
    flash: TestFlash,
    nor: TestNor,

    fn init() TestStand {
        const allocator = std.testing.allocator;
        return .{ .options = TestOptions.init(allocator), .flash = .{}, .nor = TestNor.init(allocator) };
    }

    fn deinit(self: *TestStand) void {
        self.options.deinit();
        self.nor.deinit();
    }
};

const test_cell = 0x02E0_7610;

fn testBusy() !TestStand {
    var board = TestStand.init();
    errdefer board.deinit();
    try board.options.otp.program(test_cell, &.{ 0x12, 0x34, 0x56, 0x78 });
    board.options.shadow[2] = 0xCAFE;
    board.options.stream.len = 4;
    board.options.locked = true;
    board.options.programs = 3;
    try board.nor.program(0x2000, 0x0F);
    try board.nor.program(0x10_0004, 0xA5);
    board.flash.shadow[1] = 0x55;
    board.flash.write_enabled = true;
    board.flash.erases = 2;
    return board;
}

fn testSaved(board: *const TestStand, list: *std.Io.Writer.Allocating) !void {
    try file.writeHeader(&list.writer);
    try save(board, &list.writer);
}

test "both memories round-trip with their contents" {
    var board = try testBusy();
    defer board.deinit();
    var list = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer list.deinit();
    try testSaved(&board, &list);
    var target = TestStand.init();
    defer target.deinit();
    try load(&target, list.written());
    var again = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer again.deinit();
    try testSaved(&target, &again);
    try std.testing.expectEqualSlices(u8, list.written(), again.written());
    try std.testing.expectEqual(@as(u8, 0x34), target.options.otp.byte(test_cell + 1));
    try std.testing.expectEqual(@as(u8, 0xA5), target.nor.byte(0x10_0004));
    try std.testing.expectEqual(@as(u32, 2), target.nor.live());
    try std.testing.expect(target.options.locked);
}

test "a different configured flash capacity is refused" {
    var board = try testBusy();
    defer board.deinit();
    var list = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer list.deinit();
    try testSaved(&board, &list);
    var target = TestStand.init();
    defer target.deinit();
    try target.nor.resize(32 * 1024 * 1024);
    try std.testing.expectError(error.BadValue, load(&target, list.written()));
    try std.testing.expectEqual(@as(u32, 0), target.nor.live());
}

test "a sector past the part is refused" {
    var board = try testBusy();
    defer board.deinit();
    var list = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer list.deinit();
    try testSaved(&board, &list);
    // The last sector entry's number sits 4 KiB + 4 bytes from the end.
    const at = list.written().len - 4 - 0x1000;
    std.mem.writeInt(u32, list.written()[at..][0..4], 0xFFFF, .little);
    var target = TestStand.init();
    defer target.deinit();
    try std.testing.expectError(error.BadValue, load(&target, list.written()));
    try std.testing.expectEqual(@as(u32, 0), target.nor.live());
    try std.testing.expect(!target.options.locked);
}

test "a missing or short section changes nothing" {
    var list = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer list.deinit();
    try file.writeHeader(&list.writer);
    var target = TestStand.init();
    defer target.deinit();
    try std.testing.expectError(error.Missing, load(&target, list.written()));
    list.clearRetainingCapacity();
    var board = try testBusy();
    defer board.deinit();
    try testSaved(&board, &list);
    const cut = list.written()[0 .. list.written().len - 1];
    try std.testing.expect(std.meta.isError(load(&target, cut)));
    try std.testing.expectEqual(@as(u32, 0), target.options.otp.live());
    try std.testing.expectEqual(@as(u32, 0), target.nor.live());
}
