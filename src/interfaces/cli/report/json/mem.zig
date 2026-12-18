//! The `memory` object of `--report json` (RA8EMU-350): caches, SRAM ECC
//! and its protect register, the DMAC and CPU1's DTC, and the unmodelled
//! register worklist. The same facts report/memory.zig, dma.zig, dtc1.zig
//! and unmodelled.zig print; every key is always present, and per-unit
//! lists carry only the channels or operations that saw anything.
const std = @import("std");

const backing = @import("ra8_board").external.backing;
const Board = @import("ra8_board").board.Board;
const cache = @import("ra8_chip").periph.cache;
const dma = @import("../dma.zig");
const dmac = @import("ra8_chip").periph.dmac;
const dtc = @import("ra8_chip").periph.dtc;
const external = @import("ra8_board").external.memory;
const Guest = @import("ra8_chip").core.cpu.memory.guest.Guest;
const json_run = @import("run.zig");
const ra8_board = @import("ra8_board");
const test_board = @import("test_board.zig");
const unmodelled = @import("../unmodelled.zig");

/// The whole `memory` object, keyed inside the document.
pub fn section(j: anytype, board: *Board, memory: ?Guest, elapsed: u64) !void {
    try j.open("memory", '{');
    try caches(j, &board.caches);
    try sram(j, board);
    try transfers(j, &board.dma);
    if (board.desc().hasSecond()) try dtc1(j, &board.transfers1);
    try worklist(j, board);
    try externalRegions(j, board, memory, elapsed);
    try j.close('}');
}

fn caches(j: anytype, unit: *const cache.Cache) !void {
    try j.open("cache", '{');
    try j.field("line_bytes", unit.lineBytes());
    try j.field("ctr", unit.ctr);
    try j.field("icache_on", unit.icacheOn());
    try j.field("dcache_on", unit.dcacheOn());
    try j.field("set_way_walk_declined", unit.walkDeclined() and unit.setWayAsked() != 0);
    try j.field("refused_stores", unit.refused);
    try j.open("maintenance", '[');
    for (0..cache.op_count) |index| {
        const which: cache.Op = @fromBackingInt(@intCast(index));
        const count = unit.count(which);
        if (count == 0) continue;
        try j.open(null, '{');
        try j.field("op", which.name());
        try j.field("count", count);
        try j.close('}');
    }
    try j.close(']');
    try j.close('}');
}

fn sram(j: anytype, board: *Board) !void {
    const memory = &board.ecc;
    const lock = &memory.lock;
    try j.open("sram", '{');
    try j.field("ecc_latches", memory.latches);
    try j.field("sramesr", memory.esr);
    try j.field("refused_esr_stores", memory.faked);
    try j.field("prcr_unlocked", lock.open());
    try j.field("prcr_key_writes", lock.accepted);
    try j.field("prcr_guarded_stores", lock.allowed);
    try j.field("prcr_ignored_keys", lock.ignored);
    try j.field("prcr_refused_stores", lock.blocked);
    try j.close('}');
}

fn transfers(j: anytype, unit: *const dmac.Dmac) !void {
    const sum = dma.tally(unit);
    try j.open("dmac", '{');
    try j.field("requests", sum.requests);
    try j.field("units", sum.units);
    try j.field("bytes", sum.bytes);
    try j.field("finished", sum.completions);
    try j.field("cut_short", sum.faults);
    try j.field("still_armed", sum.armed);
    try j.field("started", unit.started());
    try j.field("refused", unit.refused);
    try j.field("last_refusal", if (unit.last_refusal) |why| dmac.refusalName(why) else null);
    try j.open("channels", '[');
    for (&unit.channels, 0..) |*one, index| {
        if (one.quiet()) continue;
        const shape = one.plan();
        try j.open(null, '{');
        try j.field("index", index);
        try j.field("mode", @tagName(shape.mode));
        try j.field("width", @tagName(shape.width));
        try j.field("requests", one.requests);
        try j.field("units", one.units);
        try j.field("bytes", one.bytes);
        try j.field("finished", one.completions);
        try j.field("dmsar", one.dmsar);
        try j.field("dmdar", one.dmdar);
        try j.field("cut_short", one.faults);
        try j.field("units_owed", one.pending);
        try j.close('}');
    }
    try j.close(']');
    try j.close('}');
}

fn dtc1(j: anytype, unit: *const dtc.Dtc) !void {
    try j.open("dtc1", '{');
    try j.field("activations", unit.activations);
    try j.field("units", unit.units);
    try j.field("bytes", unit.bytes);
    try j.field("finished", unit.completions);
    try j.field("dtcvbr", unit.dtcvbr);
    try j.field("interrupts_held", unit.suppressed);
    try j.field("refused", unit.refused);
    try j.field("last_refusal", if (unit.last_refusal) |why| dtc.refusalName(why) else null);
    try j.close('}');
}

fn worklist(j: anytype, board: *Board) !void {
    var buffer: [unmodelled.limit]unmodelled.Entry = undefined;
    const shown = unmodelled.lowest(&board.bus, &buffer);
    try j.open("unmodelled", '{');
    try j.field("total", board.bus.unmodelledAddresses());
    try j.open("lowest", '[');
    for (shown) |entry| {
        try j.open(null, '{');
        try j.field("address", entry.address);
        try j.field("written", entry.written);
        try j.close('}');
    }
    try j.close(']');
    try j.close('}');
}

fn externalRegions(j: anytype, board: *Board, memory: ?Guest, elapsed: u64) !void {
    try j.open("external_regions", '[');
    if (!board.desc().memory.has_external) {
        try j.close(']');
        return;
    }
    inline for (.{ external.Kind.ospi, external.Kind.sdram }) |kind| {
        const config = board.external_memory.region(kind);
        const counters = if (memory) |guest|
            if (backing.fabricOf(guest.store)) |fabric|
                fabric.counters(kind, elapsed)
            else
                external.Counters{}
        else
            external.Counters{};
        try j.open(null, '{');
        try j.field("name", kind.label());
        try j.field("base", kind.base());
        try j.field("size_bytes", config.size);
        try j.field("bus_width_bits", config.width);
        try j.field("clock_hz", config.clock_hz);
        try j.field("latency_cycles", config.latency_cycles);
        try j.field("burst", @tagName(config.burst));
        try j.field("memory_window_cycles", board.external_memory.window_cycles);
        try j.field("read_high_water_bytes", counters.read_high_water_bytes);
        try j.field("write_high_water_bytes", counters.write_high_water_bytes);
        try j.field("bytes_read", counters.bytes_read);
        try j.field("bytes_written", counters.bytes_written);
        try j.field("average_read_bytes_per_second", counters.average_read_bytes_per_second);
        try j.field("average_write_bytes_per_second", counters.average_write_bytes_per_second);
        try j.field("peak_read_bytes_per_second", counters.peak_read_bytes_per_second);
        try j.field("peak_write_bytes_per_second", counters.peak_write_bytes_per_second);
        try j.open("stall_cycles", '{');
        try j.field("cpu", counters.cpu_stall_cycles);
        try j.field("ethos_u55", counters.ethos_u55_stall_cycles);
        inline for (.{
            external.Initiator.dmac,
            external.Initiator.dtc0,
            external.Initiator.dtc1,
            external.Initiator.glcdc,
            external.Initiator.drw,
            external.Initiator.ceu,
            external.Initiator.eth,
        }) |one| {
            if (one != .dtc1 or board.desc().hasSecond()) {
                try j.field(@tagName(one), counters.stall_cycles_by_initiator[one.timedIndex().?]);
            }
        }
        try j.close('}');
        try j.close('}');
    }
    try j.close(']');
}

const Fixture = test_board.Fixture;
const Value = std.json.Value;

fn renderMemory(board: *ra8_board.board.Board, buf: *std.Io.Writer.Allocating) !std.json.Parsed(Value) {
    try json_run.document(&buf.writer, board, .{ .engine = "zig", .elapsed = 1 });
    return std.json.parseFromSlice(Value, std.testing.allocator, buf.written(), .{});
}

fn int(object: Value, key: []const u8) !i64 {
    return switch (object.object.get(key) orelse return error.MissingKey) {
        .integer => |n| n,
        else => error.NotInteger,
    };
}

fn tag(object: Value, key: []const u8) !std.meta.Tag(Value) {
    return std.meta.activeTag(object.object.get(key) orelse return error.MissingKey);
}

test "a quiet board has every memory key and empty lists" {
    var fix: Fixture = undefined;
    try fix.open();
    defer fix.close();
    const board = &fix.board;
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    const doc = try renderMemory(board, &buf);
    defer doc.deinit();
    const top = doc.value.object.get("memory").?;
    const cache_obj = top.object.get("cache").?;
    for ([_][]const u8{ "line_bytes", "ctr", "refused_stores" }) |key| {
        _ = try int(cache_obj, key);
    }
    for ([_][]const u8{ "icache_on", "dcache_on", "set_way_walk_declined" }) |key| {
        try std.testing.expectEqual(.bool, try tag(cache_obj, key));
    }
    try std.testing.expectEqual(@as(usize, 0), cache_obj.object.get("maintenance").?.array.items.len);
    const sram_obj = top.object.get("sram").?;
    for ([_][]const u8{
        "ecc_latches",
        "sramesr",
        "refused_esr_stores",
        "prcr_key_writes",
        "prcr_guarded_stores",
        "prcr_ignored_keys",
        "prcr_refused_stores",
    }) |key| {
        _ = try int(sram_obj, key);
    }
    try std.testing.expectEqual(.bool, try tag(sram_obj, "prcr_unlocked"));
    const dmac_obj = top.object.get("dmac").?;
    for ([_][]const u8{ "requests", "units", "bytes", "finished", "cut_short", "still_armed", "refused" }) |key| {
        try std.testing.expectEqual(@as(i64, 0), try int(dmac_obj, key));
    }
    try std.testing.expectEqual(.null, try tag(dmac_obj, "last_refusal"));
    try std.testing.expectEqual(@as(usize, 0), dmac_obj.object.get("channels").?.array.items.len);
    const dtc1_obj = top.object.get("dtc1").?;
    for ([_][]const u8{ "activations", "units", "bytes", "finished", "dtcvbr", "interrupts_held", "refused" }) |key| {
        _ = try int(dtc1_obj, key);
    }
    try std.testing.expectEqual(.null, try tag(dtc1_obj, "last_refusal"));
    const work = top.object.get("unmodelled").?;
    try std.testing.expectEqual(@as(i64, 0), try int(work, "total"));
    try std.testing.expectEqual(@as(usize, 0), work.object.get("lowest").?.array.items.len);
    const regions = top.object.get("external_regions").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), regions.len);
    for (regions) |region| {
        for ([_][]const u8{
            "name",
            "base",
            "size_bytes",
            "bus_width_bits",
            "clock_hz",
            "latency_cycles",
            "burst",
            "memory_window_cycles",
            "read_high_water_bytes",
            "write_high_water_bytes",
            "bytes_read",
            "bytes_written",
            "average_read_bytes_per_second",
            "average_write_bytes_per_second",
            "peak_read_bytes_per_second",
            "peak_write_bytes_per_second",
            "stall_cycles",
        }) |key| {
            try std.testing.expect(region.object.get(key) != null);
        }
    }
}

test "external region report exposes timed access counters" {
    var fix: Fixture = undefined;
    try fix.open();
    defer fix.close();
    var config = ra8_board.external.memory.Config{};
    config.ospi.size = 1024 * 1024;
    config.sdram.size = 1024 * 1024;
    try fix.board.nor.resize(config.ospi.size);
    var ext_backing = try ra8_board.external.backing.Backing.init(
        try ra8_board.external.memory.Layout.init(config),
        fix.board.nor.window(),
    );
    defer ext_backing.deinit();
    fix.store.attachExternal(ext_backing.port());
    const cpu = fix.memory().asInitiator(.cpu0);
    var bytes: [4]u8 = undefined;
    try cpu.read(0x6800_0010, &bytes);
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    try json_run.document(&buf.writer, &fix.board, .{
        .engine = "zig",
        .elapsed = 1,
        .elapsed_cycles = 100,
        .external = cpu,
    });
    const doc = try std.json.parseFromSlice(Value, std.testing.allocator, buf.written(), .{});
    defer doc.deinit();
    const regions = doc.value.object.get("memory").?.object.get("external_regions").?.array.items;
    const sdram = regions[1];
    try std.testing.expectEqual(@as(i64, 4), try int(sdram, "bytes_read"));
    try std.testing.expectEqual(@as(i64, 0x14), try int(sdram, "read_high_water_bytes"));
    try std.testing.expect(try int(sdram.object.get("stall_cycles").?, "cpu") > 0);
    try std.testing.expectEqual(@as(i64, 0), try int(sdram.object.get("stall_cycles").?, "dmac"));
}

test "a busy DMAC channel is listed with its index, shape and counts" {
    var fix: Fixture = undefined;
    try fix.open();
    defer fix.close();
    const board = &fix.board;
    board.dma.channels[3].requests = 2;
    board.dma.channels[3].units = 8;
    board.dma.channels[3].bytes = 32;
    board.dma.channels[3].dmsar = 0x2200_0000;
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    const doc = try renderMemory(board, &buf);
    defer doc.deinit();
    const dmac_obj = doc.value.object.get("memory").?.object.get("dmac").?;
    try std.testing.expectEqual(@as(i64, 2), try int(dmac_obj, "requests"));
    try std.testing.expectEqual(@as(i64, 32), try int(dmac_obj, "bytes"));
    const list = dmac_obj.object.get("channels").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), list.len);
    try std.testing.expectEqual(@as(i64, 3), try int(list[0], "index"));
    try std.testing.expectEqual(@as(i64, 0x2200_0000), try int(list[0], "dmsar"));
    try std.testing.expectEqual(.string, try tag(list[0], "mode"));
    try std.testing.expectEqual(.string, try tag(list[0], "width"));
    for ([_][]const u8{ "units", "finished", "dmdar", "cut_short", "units_owed" }) |key| {
        _ = try int(list[0], key);
    }
}
