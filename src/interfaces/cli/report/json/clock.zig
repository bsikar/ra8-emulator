//! The `clocks` object of `--report json` (RA8EMU-355): the system clock
//! tree, both PLLs, the core voltage range, the low-power mode and the
//! voltage monitors, the same facts sysclk.zig, pll.zig, voltage.zig,
//! lowpower.zig and monitors.zig print. The clock-generation blocks from
//! modules.zig follow in json_modules.zig. Every key is always present.
const std = @import("std");

const Board = @import("ra8_board").board.Board;
const Config = @import("ra8_chip").periph.pll.config.Config;
const div = @import("ra8_chip").periph.sysclk.div;
const json_modules = @import("modules.zig");
const json_run = @import("run.zig");
const lvd = @import("ra8_chip").periph.lvd;
const ra8_board = @import("ra8_board");
const test_board = @import("test_board.zig");

/// The whole `clocks` object, keyed inside the document.
pub fn section(j: anytype, board: *Board) !void {
    try j.open("clocks", '{');
    try system(j, board);
    try plls(j, board);
    try voltage(j, board);
    try lowPower(j, board);
    try monitors(j, board);
    try json_modules.parts(j, board);
    try j.close('}');
}

fn system(j: anytype, board: *Board) !void {
    const unit = &board.tree;
    try j.open("system", '{');
    try j.field("source", unit.source().name());
    try j.field("programmed", unit.programmed);
    try j.field("dropped_locked", unit.dropped_locked);
    try j.field("unstable_selects", unit.unstable_selects);
    try j.field("reserved_selects", unit.reserved_selects);
    try j.open("domains", '[');
    for (div.domains) |domain| {
        try one(j, domain.name, unit.ratioOf(domain), div.codeAt(unit.divcr, domain.at));
    }
    for (div.domains2) |domain| {
        try one(j, domain.name, unit.ratioOf2(domain), div.codeAt(unit.divcr2, domain.at));
    }
    try j.close(']');
    try j.close('}');
}

fn one(j: anytype, name: []const u8, ratio: ?u32, code: u4) !void {
    try j.open(null, '{');
    try j.field("name", name);
    try j.field("ratio", ratio);
    try j.field("code", code);
    try j.close('}');
}

fn plls(j: anytype, board: *Board) !void {
    const unit = &board.plls;
    try j.open("pll", '{');
    try pll(j, "pll1", unit.pll1);
    try pll(j, "pll2", unit.pll2);
    try j.field("main_oscillator_wait_code", unit.moscwtcr);
    try j.field("dropped_locked", unit.dropped_locked);
    try j.close('}');
}

fn pll(j: anytype, key: []const u8, unit: Config) !void {
    const mul = unit.multiplier();
    const outputs = unit.outputRatios();
    try j.open(key, '{');
    try j.field("configured", unit.configured());
    try j.field("source", unit.source().name());
    try j.field("input_ratio", unit.inputRatio());
    try j.field("multiplier_whole", mul.whole());
    try j.field("multiplier_hundredths", mul.hundredths());
    try j.field("p_ratio", outputs[0]);
    try j.field("q_ratio", outputs[1]);
    try j.field("r_ratio", outputs[2]);
    try j.field("dropped_running", unit.dropped_running);
    try j.field("prohibited_divider", unit.prohibited_divider);
    try j.close('}');
}

fn voltage(j: anytype, board: *Board) !void {
    const unit = &board.voltage;
    const watch = &board.brownout;
    try j.open("voltage", '{');
    try j.field("stores", unit.stores);
    try j.field("range", unit.range().name());
    try j.field("transitions", unit.transitions);
    try j.field("dropped_locked", unit.dropped_locked);
    try j.field("flag_writes", unit.flag_writes);
    try j.field("cache_active_hazards", unit.cache_hazards);
    try j.field("pll_selects_hazard", watch.brownouts);
    try j.field("pll_selects_safe", watch.lifts);
    try j.close('}');
}

fn lowPower(j: anytype, board: *Board) !void {
    const unit = &board.low_power;
    try j.open("low_power", '{');
    try j.field("stores", unit.stores);
    try j.field("lpscr", unit.lpscr);
    try j.field("wfi_state", if (unit.state()) |selected| selected.name() else null);
    try j.field("bus_output_kept", unit.busOutputKept());
    try j.field("io_kept", unit.ioKept());
    try j.field("soft_start", unit.softStart().name());
    try j.field("dropped_locked", unit.dropped_locked);
    try j.field("standby_selects", unit.standby_selects);
    try j.field("undefined_modes", unit.undefined_modes);
    try j.field("prohibited_softstart", unit.prohibited_softstart);
    try j.close('}');
}

fn monitors(j: anytype, board: *Board) !void {
    const unit = &board.monitors;
    try j.open("monitors", '{');
    try j.field("refused_filter_changes", unit.fields.filters);
    try j.field("refused_rise_bands", unit.bands.bands);
    try j.field("refused_negations", unit.bands.negations);
    try j.field("dropped_locked", unit.dropped);
    try j.open("channels", '[');
    for (&unit.channels, lvd.names, 0..) |*channel, label, index| {
        if (channel.quiet()) continue;
        try j.open(null, '{');
        try j.field("index", index);
        try j.field("name", label);
        try j.field("live", channel.live);
        try j.field("above", channel.above);
        try j.field("crossings", channel.crossings);
        try j.field("det", channel.det);
        try j.field("refused_clears", channel.refused_clears);
        try j.field("reserved_level", channel.reserved_level);
        try j.close('}');
    }
    try j.close(']');
    try j.close('}');
}

const Fixture = test_board.Fixture;
const Value = std.json.Value;

fn clocks(board: *ra8_board.board.Board, buf: *std.Io.Writer.Allocating) !std.json.Parsed(Value) {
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

test "a quiet board has every clocks key" {
    var fix: Fixture = undefined;
    try fix.open();
    defer fix.close();
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    const doc = try clocks(&fix.board, &buf);
    defer doc.deinit();
    const top = doc.value.object.get("clocks").?;
    try has(top, &.{
        "system",
        "pll",
        "voltage",
        "low_power",
        "monitors",
        "selects",
        "dividers",
        "oscillators",
        "sub_clock",
        "memory_rates",
        "module_stop",
    });
    const sys_obj = top.object.get("system").?;
    try has(sys_obj, &.{ "source", "programmed", "dropped_locked", "unstable_selects", "reserved_selects", "domains" });
    const domains = sys_obj.object.get("domains").?.array.items;
    try std.testing.expect(domains.len != 0);
    try has(domains[0], &.{ "name", "ratio", "code" });
    const pll_obj = top.object.get("pll").?;
    try has(pll_obj, &.{ "pll1", "pll2", "main_oscillator_wait_code", "dropped_locked" });
    try has(pll_obj.object.get("pll1").?, &.{
        "configured",
        "source",
        "input_ratio",
        "multiplier_whole",
        "multiplier_hundredths",
        "p_ratio",
        "q_ratio",
        "r_ratio",
        "dropped_running",
        "prohibited_divider",
    });
    try has(top.object.get("voltage").?, &.{
        "stores",
        "range",
        "transitions",
        "dropped_locked",
        "flag_writes",
        "cache_active_hazards",
        "pll_selects_hazard",
        "pll_selects_safe",
    });
    try has(top.object.get("low_power").?, &.{
        "stores",
        "lpscr",
        "wfi_state",
        "bus_output_kept",
        "io_kept",
        "soft_start",
        "dropped_locked",
        "standby_selects",
        "undefined_modes",
        "prohibited_softstart",
    });
    try has(top.object.get("monitors").?, &.{
        "refused_filter_changes",
        "refused_rise_bands",
        "refused_negations",
        "dropped_locked",
        "channels",
    });
    try has(top.object.get("selects").?, &.{ "dropped_locked", "branches" });
    try has(top.object.get("dividers").?, &.{ "dropped_locked", "branches" });
    try has(top.object.get("oscillators").?, &.{ "starts", "stops", "oscsf", "refused_flag_stores", "dropped_locked" });
    try has(top.object.get("sub_clock").?, &.{ "running", "drive", "starts", "refused_running", "dropped_locked" });
    try has(top.object.get("memory_rates").?, &.{
        "mriclk_mhz",
        "mrpclk_mhz",
        "prefetch_on",
        "refused_keys",
        "hot_changes",
        "early_enables",
    });
    const stop = top.object.get("module_stop").?;
    try has(stop, &.{
        "clean",
        "stopped_reads",
        "stopped_writes",
        "last_stopped",
        "probed_reads",
        "probed_writes",
        "last_probed",
    });
    try std.testing.expectEqual(@as(usize, 0), top.object.get("selects").?.object.get("branches").?.array.items.len);
}

test "a touched clock select is listed by name with its counts" {
    var fix: Fixture = undefined;
    try fix.open();
    defer fix.close();
    fix.board.branches.selects[0].requests = 3;
    fix.board.branches.selects[0].switches = 1;
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    const doc = try clocks(&fix.board, &buf);
    defer doc.deinit();
    const list = doc.value.object.get("clocks").?.object.get("selects").?.object.get("branches").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), list.len);
    try std.testing.expectEqual(@as(i64, 3), list[0].object.get("requests").?.integer);
    try std.testing.expectEqual(@as(i64, 1), list[0].object.get("switches").?.integer);
    try std.testing.expect(list[0].object.get("name").? == .string);
}
