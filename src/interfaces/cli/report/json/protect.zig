//! The `protection` object of `--report json` (RA8EMU-349): what the
//! firmware programmed into the MPU and SAU, what enforcement refused, and
//! what the Secure boot attributed to the Non-Secure world. The same facts
//! the MPU, SAU and attribution lines of report/cores.zig print, every key
//! always present so a quiet run reads as zeros rather than missing keys.
const std = @import("std");

const Board = @import("ra8_board").board.Board;
const json_run = @import("run.zig");
const mpu = @import("ra8_chip").periph.mpu;
const ra8_board = @import("ra8_board");
const sau = @import("ra8_chip").periph.sau;
const test_board = @import("test_board.zig");

/// The whole `protection` object, keyed inside the document.
pub fn section(j: anytype, board: *Board) !void {
    try j.open("protection", '{');
    try regions(j, board);
    try partitions(j, &board.partitions);
    try ipcAttribution(j, board);
    try chipAttribution(j, board);
    try j.close('}');
}

fn regions(j: anytype, board: *Board) !void {
    const unit = &board.regions;
    const latch = &board.guard.latch;
    try j.open("mpu", '{');
    try j.field("enabled", unit.on());
    try j.field("programmed_regions", unit.programmed());
    try j.field("regions", mpu.geometry.regions);
    try j.field("read_only_regions", unit.readOnly());
    try j.field("privileged_default", unit.privilegedDefault());
    try j.field("refused_stores", latch.violations -| (latch.fetches + latch.loads));
    try j.field("refused_loads", latch.loads);
    try j.field("refused_fetches", latch.fetches);
    try j.field("outside_every_region", latch.background);
    try j.field("unprivileged", latch.privilege);
    try j.field("memmanage", latch.faults);
    try j.field("escalated", latch.escalated);
    try j.field("unhandled", latch.unhandled);
    try j.field("stood_down", latch.stood_down);
    try j.close('}');
}

/// One core's SAU. Public so a second-core document can reuse it.
pub fn partitions(j: anytype, unit: *const sau.Sau) !void {
    try j.open("sau", '{');
    try j.field("enabled", unit.on());
    try j.field("programmed_regions", unit.programmed());
    try j.field("regions", sau.geometry.regions);
    try j.field("non_secure_callable", unit.callable());
    try j.field("outside_is_non_secure", unit.outsideIsNonSecure());
    try j.field("refused_type_stores", unit.refused);
    try j.close('}');
}

fn ipcAttribution(j: anytype, board: *Board) !void {
    const unit = &board.mailbox.attrib;
    try j.open("ipc_attribution", '{');
    try j.field("ipcsar", unit.sar);
    try j.field("ipcpar", unit.par);
    try j.field("non_secure_channels", unit.givenAway());
    try j.field("refused_stores", unit.locked_writes);
    try j.close('}');
}

fn chipAttribution(j: anytype, board: *Board) !void {
    const unit = &board.chip_attribution;
    try j.open("cpscu_attribution", '{');
    try j.field("bussara", unit.wordOf(.bussara));
    try j.field("bussarb", unit.wordOf(.bussarb));
    try j.field("bussarc", unit.wordOf(.bussarc));
    try j.field("mmpusara", unit.wordOf(.mmpusara));
    try j.field("mmpusarb", unit.wordOf(.mmpusarb));
    try j.field("cpusar", unit.wordOf(.cpusar));
    try j.field("refused_stores", unit.locked_writes);
    try j.field("reserved_stores", unit.reserved_writes);
    try j.close('}');
}

const Fixture = test_board.Fixture;
const Value = std.json.Value;

fn protection(board: *ra8_board.board.Board, buf: *std.Io.Writer.Allocating) !std.json.Parsed(Value) {
    try json_run.document(&buf.writer, board, .{ .engine = "zig", .elapsed = 1 });
    return std.json.parseFromSlice(Value, std.testing.allocator, buf.written(), .{});
}

fn int(object: Value, key: []const u8) !i64 {
    return switch (object.object.get(key) orelse return error.MissingKey) {
        .integer => |n| n,
        else => error.NotInteger,
    };
}

fn flag(object: Value, key: []const u8) !bool {
    return switch (object.object.get(key) orelse return error.MissingKey) {
        .bool => |b| b,
        else => error.NotBool,
    };
}

test "a quiet board has every protection key, all zero or false" {
    var fix: Fixture = undefined;
    try fix.open();
    defer fix.close();
    const board = &fix.board;
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    const doc = try protection(board, &buf);
    defer doc.deinit();
    const top = doc.value.object.get("protection").?;
    const mpu_obj = top.object.get("mpu").?;
    for ([_][]const u8{ "enabled", "privileged_default", "stood_down" }) |key| {
        try std.testing.expect(!try flag(mpu_obj, key));
    }
    for ([_][]const u8{
        "programmed_regions",
        "read_only_regions",
        "refused_stores",
        "refused_loads",
        "refused_fetches",
        "outside_every_region",
        "unprivileged",
        "memmanage",
        "escalated",
        "unhandled",
    }) |key| {
        try std.testing.expectEqual(@as(i64, 0), try int(mpu_obj, key));
    }
    try std.testing.expect(try int(mpu_obj, "regions") > 0);
    const sau_obj = top.object.get("sau").?;
    for ([_][]const u8{ "enabled", "outside_is_non_secure" }) |key| {
        _ = try flag(sau_obj, key);
    }
    for ([_][]const u8{ "programmed_regions", "regions", "non_secure_callable", "refused_type_stores" }) |key| {
        _ = try int(sau_obj, key);
    }
    const ipc = top.object.get("ipc_attribution").?;
    for ([_][]const u8{ "ipcsar", "ipcpar", "non_secure_channels", "refused_stores" }) |key| {
        _ = try int(ipc, key);
    }
    const chip = top.object.get("cpscu_attribution").?;
    for ([_][]const u8{
        "bussara",
        "bussarb",
        "bussarc",
        "mmpusara",
        "mmpusarb",
        "cpusar",
        "refused_stores",
        "reserved_stores",
    }) |key| {
        _ = try int(chip, key);
    }
}

test "MPU refusals split into stores, loads and fetches as the text does" {
    var fix: Fixture = undefined;
    try fix.open();
    defer fix.close();
    const board = &fix.board;
    board.guard.latch.violations = 7;
    board.guard.latch.loads = 2;
    board.guard.latch.fetches = 1;
    board.guard.latch.faults = 6;
    board.guard.latch.stood_down = true;
    board.mailbox.attrib.locked_writes = 3;
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    const doc = try protection(board, &buf);
    defer doc.deinit();
    const top = doc.value.object.get("protection").?;
    const mpu_obj = top.object.get("mpu").?;
    try std.testing.expectEqual(@as(i64, 4), try int(mpu_obj, "refused_stores"));
    try std.testing.expectEqual(@as(i64, 2), try int(mpu_obj, "refused_loads"));
    try std.testing.expectEqual(@as(i64, 1), try int(mpu_obj, "refused_fetches"));
    try std.testing.expectEqual(@as(i64, 6), try int(mpu_obj, "memmanage"));
    try std.testing.expect(try flag(mpu_obj, "stood_down"));
    try std.testing.expectEqual(@as(i64, 3), try int(top.object.get("ipc_attribution").?, "refused_stores"));
}
