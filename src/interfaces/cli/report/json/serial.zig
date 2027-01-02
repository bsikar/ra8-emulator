//! The `serial` object of `--report json` (RA8EMU-360): the SCI channels,
//! the console line, the SPI channels and the SEGGER RTT ring, the same
//! facts report/serial.zig prints. Every key is always present; channel
//! lists hold only the channels that did anything. The USB host lines that
//! also live in serial.zig belong to the usb batch and are left out here.
const std = @import("std");

const Board = @import("ra8_board").board.Board;
const json_run = @import("run.zig");
const ra8_board = @import("ra8_board");
const test_board = @import("test_board.zig");

/// The whole `serial` object, keyed inside the document.
pub fn section(j: anytype, board: *Board) !void {
    try j.open("serial", '{');
    try sci(j, board);
    try j.open("console", '{');
    try j.field("lines", board.serial.line.lines);
    try j.field("last", if (board.serial.line.lines != 0) board.serial.line.slice() else null);
    try j.close('}');
    try spi(j, board);
    try rtt(j, board);
    try j.close('}');
}

fn sci(j: anytype, board: *Board) !void {
    try j.open("sci", '[');
    for (&board.serial.channels, 0..) |*channel, index| {
        if (channel.quiet()) continue;
        try j.open(null, '{');
        try j.field("index", index);
        try j.field("transmitted", channel.transmitted);
        try j.field("received", channel.received);
        try j.field("rx_dropped", channel.rx.dropped);
        try j.field("unsent_te_clear", channel.unsent);
        try j.field("refused_status_stores", channel.status_stores);
        try j.field("overruns", channel.errors.overruns);
        try j.field("overrun_standing", channel.errors.overrun);
        try j.field("refused_unnamed_reads", channel.unnamed_reads);
        try j.field("refused_unnamed_stores", channel.unnamed_stores);
        try j.field("idle_frames", channel.idle_frames);
        try j.open("lin", '{');
        try j.field("breaks", channel.lin.breaks);
        try j.field("break_length", channel.lin.length());
        try j.field("refused_unenabled", channel.lin.unenabled);
        try j.field("refused_status_stores", channel.lin.status_stores);
        try j.close('}');
        try j.close('}');
    }
    try j.close(']');
}

fn spi(j: anytype, board: *Board) !void {
    try j.open("spi", '[');
    for (&board.spi.channels, 0..) |*unit, index| {
        if (unit.quiet()) continue;
        try j.open(null, '{');
        try j.field("index", index);
        try j.field("enabled", unit.enabled());
        try j.field("frames", unit.frames);
        try j.field("last", unit.last);
        try j.field("loopback", unit.loopback());
        try j.field("width", unit.width);
        try j.field("lsb_first", unit.frameOf().lsb_first);
        try j.field("unnamed_width_frames", unit.unnamed);
        try j.field("refused_spe_clear", unit.refused);
        try j.field("starved_reads", unit.starved);
        try j.field("refused_narrow_writes", unit.narrow_writes);
        try j.field("ignored_running_spcr2", unit.locked.ignored);
        try j.field("refused_narrow_reads", unit.narrow_reads);
        try j.close('}');
    }
    try j.close(']');
}

fn rtt(j: anytype, board: *Board) !void {
    const probe = &board.trace;
    const pending = probe.line.pending();
    try j.open("rtt", '{');
    try j.field("control_block", probe.found);
    try j.field("drained", probe.drained);
    try j.field("down_written", probe.down_written);
    try j.field("up_channels", probe.activeUpChannels());
    try j.field("down_channels", probe.activeDownChannels());
    try j.field("lines", probe.line.lines);
    try j.field("last", if (probe.line.lines != 0) probe.line.slice() else null);
    try j.field("pending", if (pending.len != 0) pending else null);
    try j.field("cut_lines", probe.line.wrapped);
    try j.field("refused_off_ram", probe.off_ram);
    try j.field("forgotten", probe.forgotten);
    try j.open("channels", '[');
    for (0..probe.channel_drained.len) |idx| {
        const ch: u32 = @intCast(idx);
        const rline = probe.channelLine(ch) orelse continue;
        if (probe.channelDrained(ch) == 0 and rline.quiet()) continue;
        const ch_pend = rline.pending();
        try j.open(null, '{');
        try j.field("index", ch);
        try j.field("drained", probe.channelDrained(ch));
        try j.field("lines", rline.lines);
        try j.field("last", if (rline.lines != 0) rline.slice() else null);
        try j.field("pending", if (ch_pend.len != 0) ch_pend else null);
        try j.field("cut_lines", rline.wrapped);
        try j.close('}');
    }
    try j.close(']');
    try j.close('}');
}

const Fixture = test_board.Fixture;
const Value = std.json.Value;

fn render(board: *ra8_board.board.Board, buf: *std.Io.Writer.Allocating) !std.json.Parsed(Value) {
    try json_run.document(&buf.writer, board, .{ .engine = "zig", .elapsed = 1 });
    return std.json.parseFromSlice(Value, std.testing.allocator, buf.written(), .{});
}

fn has(object: Value, keys: []const []const u8) !void {
    for (keys) |key| {
        if (object.object.get(key) == null) {
            std.debug.print("missing key {s}\n", .{key});
            return error.MissingKey;
        }
    }
}

test "a quiet board has every serial, storage and riic key" {
    var fix: Fixture = undefined;
    try fix.open();
    defer fix.close();
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    const doc = try render(&fix.board, &buf);
    defer doc.deinit();
    const serial = doc.value.object.get("serial").?;
    try has(serial, &.{ "sci", "console", "spi", "rtt" });
    try std.testing.expectEqual(@as(usize, 0), serial.object.get("sci").?.array.items.len);
    try std.testing.expectEqual(@as(usize, 0), serial.object.get("spi").?.array.items.len);
    try has(serial.object.get("console").?, &.{ "lines", "last" });
    try has(serial.object.get("rtt").?, &.{
        "control_block",
        "drained",
        "lines",
        "last",
        "pending",
        "cut_lines",
        "refused_off_ram",
        "forgotten",
    });
    const storage = doc.value.object.get("storage").?;
    try has(storage, &.{ "ospi_early_releases", "dotf", "xspi_flash", "sdhi", "sd_spi" });
    try std.testing.expectEqual(@as(usize, 0), storage.object.get("dotf").?.array.items.len);
    try has(storage.object.get("xspi_flash").?, &.{
        "reads",
        "programs",
        "erases",
        "sectors_held",
        "refused_unarmed",
        "refused_oversized",
        "refused_out_of_part",
        "wrapped_programs",
        "refused_ints_stores",
        "lost_programs",
        "stalled",
    });
    try has(storage.object.get("sdhi").?, &.{
        "reads",
        "writes",
        "blocks_held",
        "bus_width",
        "refused_unselected",
        "refused_in_reset",
        "refused_response_stores",
        "starved_buffer",
        "refused_narrow",
        "refused_past_end",
        "ended_on_refusal",
    });
    try has(storage.object.get("sd_spi").?, &.{
        "volume",
        "commands",
        "reads",
        "writes",
        "blocks_held",
        "refused_uninit",
        "refused_past_end",
        "refused_crc",
        "refused_erase_sequence",
        "erased",
    });
    try std.testing.expectEqual(@as(usize, 0), doc.value.object.get("riic").?.array.items.len);
}

test "a SCI channel that moved bytes is listed with its index" {
    var fix: Fixture = undefined;
    try fix.open();
    defer fix.close();
    fix.board.serial.channels[3].transmitted = 12;
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    const doc = try render(&fix.board, &buf);
    defer doc.deinit();
    const list = doc.value.object.get("serial").?.object.get("sci").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), list.len);
    try std.testing.expectEqual(@as(i64, 3), list[0].object.get("index").?.integer);
    try std.testing.expectEqual(@as(i64, 12), list[0].object.get("transmitted").?.integer);
    try has(list[0], &.{
        "received",
        "rx_dropped",
        "unsent_te_clear",
        "refused_status_stores",
        "overruns",
        "overrun_standing",
        "refused_unnamed_reads",
        "refused_unnamed_stores",
        "idle_frames",
        "lin",
    });
    try has(list[0].object.get("lin").?, &.{ "breaks", "break_length", "refused_unenabled", "refused_status_stores" });
}

test "a RIIC channel with transfers carries its target half" {
    var fix: Fixture = undefined;
    try fix.open();
    defer fix.close();
    fix.board.wire.controller.channels[1].transfers = 4;
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    const doc = try render(&fix.board, &buf);
    defer doc.deinit();
    const list = doc.value.object.get("riic").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), list.len);
    try std.testing.expectEqual(@as(i64, 1), list[0].object.get("index").?.integer);
    try std.testing.expectEqual(@as(i64, 4), list[0].object.get("transfers").?.integer);
    try has(list[0].object.get("target").?, &.{
        "own_address",
        "cycles",
        "mismatched",
        "nacked_reads",
        "refused_unaddressed",
    });
}
