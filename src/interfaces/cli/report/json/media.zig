//! The `audio`, `mipi_phy` and `capture` objects of `--report json`
//! (RA8EMU-371): SSIE out, PDM in, the MIPI D-PHY under DSI and CSI, and
//! the CEU camera capture, the same facts report/audio.zig, mipi.zig and
//! capture.zig print. Every key is always present; the channel lists hold
//! only the channels the firmware touched.
const std = @import("std");

const Board = @import("ra8_board").board.Board;
const json_run = @import("run.zig");
const ra8_board = @import("ra8_board");
const ssie = @import("ra8_chip").periph.ssie;
const status = @import("ra8_chip").periph.mipi.phy.status;
const test_board = @import("test_board.zig");

/// The three objects, keyed inside the document after `graphics`.
pub fn section(j: anytype, board: *Board) !void {
    try audio(j, board);
    try mipi(j, &board.link);
    try capture(j, &board.capture);
}

fn audio(j: anytype, board: *Board) !void {
    try j.open("audio", '{');
    try j.open("ssie", '[');
    for (&board.audio.channels, 0..) |*unit, index| {
        if (unit.quiet()) continue;
        try j.open(null, '{');
        try j.field("channel", index);
        try j.field("transmitting", unit.transmitting());
        try j.field("receiving", unit.ssicr & 1 != 0);
        try j.field("transmitted", unit.transmitted);
        try j.field("last", unit.last);
        try j.field("staged", unit.staged());
        try j.field("fifo_depth", ssie.tx_depth);
        try j.field("dropped", unit.dropped());
        try j.field("discarded", unit.discarded());
        try j.field("resets", unit.resetCount());
        try j.field("refused_narrow", unit.refused());
        try j.close('}');
    }
    try j.close(']');
    try j.open("pdm", '[');
    for (&board.microphone.channels, 0..) |*unit, index| {
        if (unit.quiet()) continue;
        try j.open(null, '{');
        try j.field("channel", index);
        try j.field("running", unit.running);
        try j.field("read_enable", unit.read_enable);
        try j.field("read", unit.read);
        try j.field("last", unit.last);
        try j.field("waiting", unit.filled);
        try j.field("starved", unit.starved);
        try j.field("overrun", unit.overrun);
        try j.close('}');
    }
    try j.close(']');
    try j.close('}');
}

fn mipi(j: anytype, phy: anytype) !void {
    try j.open("mipi_phy", '{');
    try j.field("touched", !phy.quiet());
    try j.field("mode", phy.mode().name());
    try j.field("status", status.describe(phy.sfr()));
    try j.field("refclk_mhz", phy.referenceMhz());
    try j.field("power_ups", phy.powerups);
    try j.field("pll_locks", phy.locks);
    try j.field("flag_polls", phy.polls);
    try j.field("dark_polls", phy.dark_polls);
    try j.field("lane_enables", phy.enables);
    try j.field("early_enables", phy.early_enables);
    try j.field("ignored_pll_stores", phy.pll.ignored);
    try j.field("refused_sfr_stores", phy.refused);
    try j.close('}');
}

fn capture(j: anytype, camera: anytype) !void {
    try j.open("capture", '{');
    try j.field("arms", camera.arms);
    try j.field("frames", camera.frames);
    try j.field("last_width", camera.last_width);
    try j.field("last_lines", camera.last_lines);
    try j.field("last_bytes", camera.last_bytes);
    try j.field("declined", camera.declined);
    try j.field("last_decline", if (camera.last_decline) |why| @tagName(why) else null);
    try j.field("short_frames", camera.short_frames);
    try j.field("short_lines", camera.short_lines);
    try j.field("short_bytes", camera.short_bytes);
    try j.field("refused_fake_end", camera.faked);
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

test "a quiet board has every drw, eink, audio_obj, mipi_phy and capture key" {
    var fix: Fixture = undefined;
    try fix.open();
    defer fix.close();
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    const doc = try render(&fix.board, &buf);
    defer doc.deinit();
    const gfx = doc.value.object.get("graphics").?;
    const drw = gfx.object.get("drw").?;
    try has(drw, &.{
        "renders",
        "last_width",
        "last_height",
        "pixels",
        "limited",
        "clipped",
        "hard_edges",
        "display_lists",
        "display_list_stops",
        "declined",
        "last_decline",
        "faults",
        "dropped_unpowered",
        "dark_reads",
        "texture",
        "cache",
    });
    try std.testing.expect(drw.object.get("last_decline").? == .null);
    try has(drw.object.get("texture").?, &.{ "texels", "keyed", "wrapped", "refused_off_ram", "faults" });
    try has(drw.object.get("cache").?, &.{
        "held",
        "written_back",
        "flushes",
        "evicted",
        "forwarded",
        "still_held",
        "disabled_dirty",
        "faults",
    });
    const eink = gfx.object.get("eink").?;
    try has(eink, &.{
        "commands",
        "pixels",
        "refreshes",
        "last_waveform",
        "vcom_mv",
        "awake",
        "refused_asleep",
        "refused_overrun",
        "load_width",
        "load_height",
        "overdrain",
        "stray",
        "read_only_writes",
        "spilled",
        "film",
    });
    try has(eink.object.get("film").?, &.{
        "started",
        "settled",
        "busy_polls",
        "idle_polls",
        "unsettled",
        "overlapped",
    });
    const audio_obj = doc.value.object.get("audio").?;
    try std.testing.expectEqual(@as(usize, 0), audio_obj.object.get("ssie").?.array.items.len);
    try std.testing.expectEqual(@as(usize, 0), audio_obj.object.get("pdm").?.array.items.len);
    const phy = doc.value.object.get("mipi_phy").?;
    try has(phy, &.{
        "touched",
        "mode",
        "status",
        "refclk_mhz",
        "power_ups",
        "pll_locks",
        "flag_polls",
        "dark_polls",
        "lane_enables",
        "early_enables",
        "ignored_pll_stores",
        "refused_sfr_stores",
    });
    try std.testing.expect(!phy.object.get("touched").?.bool);
    const cam = doc.value.object.get("capture").?;
    try has(cam, &.{
        "arms",
        "frames",
        "last_width",
        "last_lines",
        "last_bytes",
        "declined",
        "last_decline",
        "short_frames",
        "short_lines",
        "short_bytes",
        "refused_fake_end",
    });
}

test "a capture that armed reports its counts" {
    var fix: Fixture = undefined;
    try fix.open();
    defer fix.close();
    fix.board.capture.arms = 3;
    fix.board.raster.renders = 5;
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    const doc = try render(&fix.board, &buf);
    defer doc.deinit();
    try std.testing.expectEqual(@as(i64, 3), doc.value.object.get("capture").?.object.get("arms").?.integer);
    const drw = doc.value.object.get("graphics").?.object.get("drw").?;
    try std.testing.expectEqual(@as(i64, 5), drw.object.get("renders").?.integer);
}
