//! The `icu`, `pinfunc`, `options`, `part` and `backup` objects of
//! `--report json` (RA8EMU-373): the event links and external-IRQ pins, the
//! pin-function writes, the extra-MRAM option sequencer, the modelled part
//! and its geometry, and the battery-backed corner (PRCR, VBTBKRn, the VBATT
//! control file), the same facts report/icu.zig, pinfunc.zig, options.zig,
//! part.zig and backup.zig print. Every key is always present.
const std = @import("std");

const Board = @import("ra8_board").board.Board;
const json_options = @import("options.zig");
const json_run = @import("run.zig");
const machine_mod = @import("ra8_chip").core.machine;
const part = @import("ra8_chip").core.part;
const ra8_board = @import("ra8_board");
const test_board = @import("test_board.zig");

/// The five objects, keyed inside the document after `capture`.
pub fn section(j: anytype, board: *Board) !void {
    try icu(j, board);
    try pinfunc(j, board);
    try json_options.section(j, &board.options);
    try partInfo(j, board.desc());
    try backup(j, board);
}

fn icu(j: anytype, board: *Board) !void {
    const unit = &board.events;
    try j.open("icu", '{');
    try j.field("raised", unit.raised);
    try j.field("pended", unit.pends);
    try j.field("unrouted", unit.unlinked);
    try j.field("repended", unit.repends);
    try j.field("irq_pins_configured", unit.pins.configured());
    try j.field("irq_pin_rewrites_while_routed", unit.pins.rewrites_while_routed);
    try j.close('}');
}

fn pinfunc(j: anytype, board: *Board) !void {
    const unit = &board.pinfunc;
    try j.open("pinfunc", '{');
    try j.field("programmed", unit.programmed);
    try j.field("refused_unlocked", unit.guard.refused);
    try j.field("refused_direction", unit.direction_refused);
    try j.field("gpio_refused_direction", board.pins.direction_refused);
    try j.field("glitched", unit.ordering.glitched);
    try j.field("ignored_keys", unit.guard.ignored_keys);
    try j.close('}');
}

fn partInfo(j: anytype, which: *const machine_mod.Machine) !void {
    try j.open("part", '{');
    try j.field("name", which.label);
    if (which.memory != &machine_mod.memory.ra8) {
        const flash = which.memory.regionByRole(.flash);
        const sram = which.memory.regionByRole(.sram);
        try j.field("mram_base", if (flash) |f| f.base else 0);
        try j.field("mram_bytes", if (flash) |f| f.size else 0);
        try j.field("sram_base", if (sram) |s| s.base else 0);
        try j.field("sram_bytes", if (sram) |s| s.size else 0);
        try j.field("cpu0_tcm_bytes", customTcmBytes(which.memory));
        try j.field("cpu0_cache_bytes", @as(u32, 0));
        try j.field("source", which.source orelse "machine memory map");
        try j.close('}');
        return;
    }
    const geometry = part.map.of(which.part);
    try j.field("mram_base", geometry.mram_base);
    try j.field("mram_bytes", geometry.mram_bytes);
    try j.field("sram_base", geometry.sram_base);
    try j.field("sram_bytes", geometry.sram_bytes);
    try j.field("cpu0_tcm_bytes", geometry.cpu0TcmBytes());
    try j.field("cpu0_cache_bytes", 2 * geometry.cpu0_cache_bank_bytes);
    if (which.hasSecond()) {
        try j.field("cpu1_tcm_bytes", geometry.cpu1TcmBytes());
        try j.field("cpu1_cache_bytes", 2 * geometry.cpu1_cache_bank_bytes);
    }
    try j.field("source", geometry.source);
    try j.close('}');
}

fn customTcmBytes(map: *const machine_mod.MemoryMap) u32 {
    var total: u32 = 0;
    for (map.regions) |r| {
        if (std.mem.eql(u8, r.name, "ITCM") or std.mem.eql(u8, r.name, "DTCM")) total += r.size;
    }
    return total;
}

fn backup(j: anytype, board: *Board) !void {
    const prcr = &board.protection;
    const unit = &board.backup;
    try j.open("backup", '{');
    try j.open("prcr", '{');
    try j.field("unlocks", prcr.unlocks);
    try j.field("rejected_keys", prcr.bad_key);
    try j.field("groups", prcr.groups);
    try j.close('}');
    try j.field("vbtbkr_writes", unit.writes);
    try j.field("dropped_locked", unit.dropped_locked);
    try j.field("dropped_disabled", unit.dropped_disabled);
    try j.field("last_drop", @tagName(unit.lastDrop()));
    try j.open("control", '{');
    try j.field("writes", unit.control.writes);
    try j.field("flags_cleared", unit.control.cleared);
    try j.field("vbae", unit.control.vbaeSet());
    try j.field("refused", unit.control.refused);
    try j.field("dropped_locked", unit.control_locked);
    try j.close('}');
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

test "a quiet board has every icu, pinfunc, options, part_obj, backup_obj and analog key" {
    var fix: Fixture = undefined;
    try fix.open();
    defer fix.close();
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    const doc = try render(&fix.board, &buf);
    defer doc.deinit();
    const root = doc.value;
    try has(root.object.get("icu").?, &.{
        "raised",
        "pended",
        "unrouted",
        "repended",
        "irq_pins_configured",
        "irq_pin_rewrites_while_routed",
    });
    try has(root.object.get("pinfunc").?, &.{
        "programmed",
        "refused_unlocked",
        "glitched",
        "ignored_keys",
        "refused_direction",
        "gpio_refused_direction",
    });
    try has(root.object.get("options").?, &.{
        "programs",
        "config_sets",
        "live_cells",
        "rejected_outside_window",
        "refused_command_locked",
        "refused_paused",
        "refused_outside_mode",
        "refused_malformed",
        "refused_otp_rewrites",
        "refused_mentryr_keyless",
        "refused_mentryr_narrow",
        "setup_inits",
        "refused_msuinitr_keyless",
        "refused_msuinitr_narrow",
        "refused_status_stores",
        "refused_mrcps_stores",
        "lost_programs",
    });
    const part_obj = root.object.get("part").?;
    try has(part_obj, &.{
        "name",
        "mram_base",
        "mram_bytes",
        "sram_base",
        "sram_bytes",
        "cpu0_tcm_bytes",
        "cpu0_cache_bytes",
        "cpu1_tcm_bytes",
        "cpu1_cache_bytes",
        "source",
    });
    try std.testing.expect(part_obj.object.get("mram_bytes").?.integer > 0);
    const backup_obj = root.object.get("backup").?;
    try has(backup_obj, &.{ "prcr", "vbtbkr_writes", "dropped_locked", "dropped_disabled", "last_drop", "control" });
    try has(backup_obj.object.get("prcr").?, &.{ "unlocks", "rejected_keys", "groups" });
    try has(backup_obj.object.get("control").?, &.{ "writes", "flags_cleared", "vbae", "refused", "dropped_locked" });
    const analog = root.object.get("analog").?;
    try std.testing.expectEqual(@as(usize, 0), analog.object.get("dac").?.array.items.len);
    try std.testing.expectEqual(@as(usize, 0), analog.object.get("comparators").?.array.items.len);
    try has(analog.object.get("adc").?, &.{
        "scans",
        "converted",
        "last_code",
        "refused_disabled",
        "refused_fake_results",
        "empty_scans",
        "unbacked",
        "stops",
        "masked",
    });
}

test "event and pin counts carry through" {
    var fix: Fixture = undefined;
    try fix.open();
    defer fix.close();
    fix.board.events.raised = 4;
    fix.board.pinfunc.programmed = 9;
    fix.board.pinfunc.direction_refused = 2;
    fix.board.pins.direction_refused = 3;
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    const doc = try render(&fix.board, &buf);
    defer doc.deinit();
    try std.testing.expectEqual(@as(i64, 4), doc.value.object.get("icu").?.object.get("raised").?.integer);
    try std.testing.expectEqual(
        @as(i64, 2),
        doc.value.object.get("pinfunc").?.object.get("refused_direction").?.integer,
    );
    try std.testing.expectEqual(
        @as(i64, 3),
        doc.value.object.get("pinfunc").?.object.get("gpio_refused_direction").?.integer,
    );
    try std.testing.expectEqual(@as(i64, 9), doc.value.object.get("pinfunc").?.object.get("programmed").?.integer);
}
