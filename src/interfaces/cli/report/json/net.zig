//! The `network` object of `--report json` (RA8EMU-362): the CAN-FD
//! controllers, the gPTP timers, the AT modem on the MikroBUS UART and the
//! parts on the I2C/I3C bus, the same facts report/network.zig prints.
//! Every key is always present; lists hold only the units that did
//! anything. The R-Switch Ethernet lines (report/ether.zig) and the USB
//! host lines follow under their own subtask.
const std = @import("std");

const Board = @import("ra8_board").board.Board;
const json_i2c = @import("i2c.zig");
const json_run = @import("run.zig");
const modem_line = @import("ra8_components").modem_at;
const ra8_board = @import("ra8_board");
const test_board = @import("test_board.zig");

/// The whole `network` object, keyed inside the document.
pub fn section(j: anytype, board: *Board) !void {
    try j.open("network", '{');
    try can(j, board);
    try j.field("can_wakes", board.can.wakes);
    try ptp(j, board);
    try modem(j, board);
    try json_i2c.parts(j, board);
    try j.close('}');
}

fn can(j: anytype, board: *Board) !void {
    try j.open("can", '[');
    for (&board.can.units, 0..) |*unit, index| {
        if (unit.quiet()) continue;
        try j.open(null, '{');
        try j.field("index", index);
        try j.field("transmitted", unit.sent);
        try j.field("received", unit.received);
        try j.field("waiting", unit.queue.len());
        try j.field("refused_out_of_operation", unit.refused);
        try j.field("filtered", unit.filtered);
        try j.field("lost_no_stage", unit.lost);
        try j.field("overrun_standing", unit.rx_sts.lost_latched);
        try j.field("overrun_acks", unit.rx_sts.acknowledged);
        try j.field("refused_rfsts_stores", unit.rx_sts.invented);
        try j.field("dropped_fifo_off", unit.unarmed);
        try j.field("refused_rfe_stores", unit.rx.refused);
        try j.field("empty_pops", unit.starved);
        try j.field("dropped_tmtrf_standing", unit.tx.stalled);
        try j.field("ignored_mode_writes", unit.dozing.ignored());
        try j.field("refused_status_stores", unit.faked);
        try j.field("refused_erfl_stores", unit.faults.invented);
        try j.field("error_flags", unit.faults.flags);
        try j.close('}');
    }
    try j.close(']');
}

fn ptp(j: anytype, board: *Board) !void {
    const unit = &board.ptp;
    try j.open("gptp", '{');
    try j.open("timers", '[');
    for (&unit.units, 0..) |*timer, index| {
        if (!timer.ran()) continue;
        const now = timer.now();
        try j.open(null, '{');
        try j.field("index", index);
        try j.field("seconds", now.sec);
        try j.field("nanoseconds", now.nsec);
        try j.field("boundaries", timer.ticks);
        try j.field("running", timer.enabled);
        try j.close('}');
    }
    try j.close(']');
    try j.field("unknown_unit_bits", unit.unknown_unit);
    try j.field("denormal_offsets", unit.denormal);
    try j.field("refused_monitor_stores", unit.faked);
    try j.field("refused_ptpipv_stores", unit.read_only);
    try j.close('}');
}

fn modem(j: anytype, board: *Board) !void {
    const unit = &board.modem;
    const left = unit.pending();
    try j.open("modem", '{');
    try j.field("answered", unit.answered);
    try j.field("cme_errors", unit.errors);
    try j.field("refused_overlong", unit.overlong);
    try j.field("unterminated", if (left.len != 0) left else null);
    try j.field("sci_channel", modem_line.line_channel);
    try j.field("lost_reply_bytes", board.serial.channels[modem_line.line_channel].unheard);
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

test "a quiet board has every network key and empty lists" {
    var fix: Fixture = undefined;
    try fix.open();
    defer fix.close();
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    const doc = try render(&fix.board, &buf);
    defer doc.deinit();
    const net = doc.value.object.get("network").?;
    try has(net, &.{ "can", "can_wakes", "gptp", "modem", "i2c_parts" });
    try std.testing.expectEqual(@as(usize, 0), net.object.get("can").?.array.items.len);
    const gptp = net.object.get("gptp").?;
    try has(gptp, &.{
        "timers",
        "unknown_unit_bits",
        "denormal_offsets",
        "refused_monitor_stores",
        "refused_ptpipv_stores",
    });
    try std.testing.expectEqual(@as(usize, 0), gptp.object.get("timers").?.array.items.len);
    try has(net.object.get("modem").?, &.{
        "answered",
        "cme_errors",
        "refused_overlong",
        "unterminated",
        "sci_channel",
        "lost_reply_bytes",
    });
    const parts = net.object.get("i2c_parts").?;
    try has(parts, &.{ "click_fitted", "expander", "camera", "touch", "i3c", "imu", "gauge" });
    try has(parts.object.get("i3c").?.object.get("target").?, &.{
        "own_address",
        "cycles",
        "mismatched",
        "refused_unprompted",
        "starved_drains",
        "refused_reserved",
    });
    try has(parts.object.get("imu").?, &.{
        "bursts",
        "writes",
        "accel_running",
        "gyro_running",
        "refused_unstarted",
        "refused_read_only",
        "refused_bad_pointer",
        "past_end",
    });
    try has(parts.object.get("gauge").?, &.{
        "soc_pct",
        "charging",
        "reads",
        "writes",
        "refused_read_only",
        "refused_misaligned",
        "refused_unmapped",
        "torn_words",
        "resets",
    });
}

test "a CAN controller that sent frames is listed with its index" {
    var fix: Fixture = undefined;
    try fix.open();
    defer fix.close();
    fix.board.can.units[0].sent = 3;
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    const doc = try render(&fix.board, &buf);
    defer doc.deinit();
    const list = doc.value.object.get("network").?.object.get("can").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), list.len);
    try std.testing.expectEqual(@as(i64, 0), list[0].object.get("index").?.integer);
    try std.testing.expectEqual(@as(i64, 3), list[0].object.get("transmitted").?.integer);
    try has(list[0], &.{
        "received",
        "waiting",
        "refused_out_of_operation",
        "filtered",
        "lost_no_stage",
        "overrun_standing",
        "overrun_acks",
        "refused_rfsts_stores",
        "dropped_fifo_off",
        "refused_rfe_stores",
        "empty_pops",
        "dropped_tmtrf_standing",
        "ignored_mode_writes",
        "refused_status_stores",
        "refused_erfl_stores",
        "error_flags",
    });
}
