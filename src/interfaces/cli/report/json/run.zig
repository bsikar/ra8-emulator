//! The `--report json` document: the run and cores sections (RA8EMU-347),
//! then protection (src/interfaces/cli/report/json/protect.zig, RA8EMU-349) and memory
//! (src/interfaces/cli/report/json/mem.zig, RA8EMU-350), then clocks (src/interfaces/cli/report/json/clock.zig,
//! RA8EMU-355) and timers (src/interfaces/cli/report/json/timers.zig, RA8EMU-356), then serial,
//! storage and riic (src/interfaces/cli/report/json/serial.zig, json_storage.zig and
//! json_riic.zig, RA8EMU-360), then network (src/interfaces/cli/report/json/net.zig and
//! json_i2c.zig, RA8EMU-362), ethernet and usb (src/interfaces/cli/report/json/ether.zig,
//! json_usb.zig and json_usbfs.zig, RA8EMU-364), graphics
//! (src/interfaces/cli/report/json/glcdc/glcdc.zig and src/interfaces/cli/report/json/glcdc/out.zig, RA8EMU-366;
//! json_drw.zig, RA8EMU-371),
//! audio, mipi_phy, capture (src/interfaces/cli/report/json/media.zig, RA8EMU-371), icu, pinfunc,
//! options, part, backup (src/interfaces/cli/report/json/system.zig, json_options.zig) and
//! analog (src/interfaces/cli/report/json/analog.zig, RA8EMU-373), compute
//! (src/interfaces/cli/report/json/compute.zig, RA8EMU-377), steps, hotspots, functions,
//! profile (src/interfaces/cli/report/json/where.zig, RA8EMU-378), timing (src/interfaces/cli/report/json/timing.zig,
//! RA8EMU-383), sites (src/interfaces/cli/report/json/sites.zig, RA8EMU-382),
//! dumps (src/interfaces/cli/report/json/dumps.zig, RA8EMU-381), cpu_load (src/interfaces/cli/report/json/load.zig,
//! RA8EMU-266).
//!
//! One line, one object, `"schema": "ra8-report/1"` first. Every key in a
//! section is always present, quiet or not, so an agent can index without
//! checking; lists (IPC channels, semaphores, doorbells) carry only the
//! units that saw traffic, each with its index. The other report sections
//! join this document under RA8EMU-198's later subtasks.
const std = @import("std");

const Board = @import("ra8_board").board.Board;
const bus_fault = @import("ra8_chip").periph.bus_fault;
const cpu_ctrl = @import("ra8_chip").periph.cpu_ctrl;
const eink_log = @import("../../eink_log.zig");
const Guest = @import("ra8_chip").core.cpu.memory.guest.Guest;
const ipc = @import("ra8_chip").periph.ipc;
const json = @import("json.zig");
const json_analog = @import("analog.zig");
const json_clock = @import("clock.zig");
const json_compute = @import("compute.zig");
pub const json_dumps = @import("dumps.zig");
const json_ether = @import("ether.zig");
const json_glcdc = @import("glcdc/glcdc.zig");
pub const json_load = @import("load.zig");
const json_media = @import("media.zig");
const json_mem = @import("mem.zig");
const json_net = @import("net.zig");
const json_protect = @import("protect.zig");
const json_riic = @import("riic.zig");
const json_serial = @import("serial.zig");
pub const json_sites = @import("sites.zig");
const json_storage = @import("storage.zig");
const json_system = @import("system.zig");
const json_timers = @import("timers.zig");
pub const json_timing = @import("timing.zig");
pub const json_txm = @import("txm.zig");
const json_usb = @import("usb.zig");
pub const json_where = @import("where.zig");
const ra8_board = @import("ra8_board");
const sync = @import("ra8_chip").periph.ipc.sync;
const test_board = @import("test_board.zig");
const txm_report = @import("ra8_session").txm.report;

const schema = "ra8-report/1";

/// What the run itself says: which part, which engine, how far it got.
pub const Run = struct {
    engine: []const u8,
    elapsed: u64,
    /// Shared external-memory wall-clock cycles and the backing store whose
    /// fabric owns the per-region counters.
    elapsed_cycles: u64 = 0,
    external: ?Guest = null,
    bus_errors: bus_fault.Tally = .{},
    /// The run's own tables (RA8EMU-378); each null when not collected.
    where: json_where.Where = .{},
    /// The run's timing hooks (RA8EMU-383); null on the Zig core.
    timing: ?*const json_timing.Timing = null,
    /// The addresses behind the counters (RA8EMU-382); null on the Zig core.
    sites: ?*const json_sites.Sites = null,
    /// The requested symbol, register and memory reads (RA8EMU-381).
    dumps: ?*const json_dumps.Dumps = null,
    /// The `--cpu-load` table per core (RA8EMU-266); null when not asked.
    load: ?*const json_load.Load = null,
    /// The loaded ThreadX modules (RA8EMU-1139); no key when none.
    modules: ?*const txm_report.Listed = null,
    eink_log: ?*const eink_log.Run = null,
};

/// The whole document, ending in a newline.
pub fn document(out: anytype, board: *Board, of: Run) !void {
    var j = json.over(out);
    try j.open(null, '{');
    try j.field("schema", schema);
    try run(&j, board, of);
    try j.open("cores", '{');
    if (board.desc().hasSecond()) try cpu1(&j, &board.second_core);
    try mailbox(&j, &board.mailbox);
    try j.close('}');
    try json_protect.section(&j, board);
    try json_mem.section(&j, board, of.external, of.elapsed_cycles);
    try json_clock.section(&j, board);
    try json_timers.section(&j, board);
    try json_serial.section(&j, board);
    try json_storage.section(&j, board);
    try json_riic.section(&j, board);
    try json_net.section(&j, board);
    try json_ether.section(&j, board);
    try json_usb.section(&j, board);
    try json_glcdc.section(&j, board);
    try json_media.section(&j, board);
    try json_system.section(&j, board);
    try json_analog.section(&j, board);
    try json_compute.section(&j, board);
    try json_where.section(&j, of.where);
    try json_timing.section(&j, of.timing);
    try json_sites.section(&j, of.sites);
    try json_dumps.section(&j, board, of.dumps);
    try json_load.section(&j, of.load);
    try json_txm.section(&j, of.modules);
    try j.close('}');
    try out.writeByte('\n');
}

fn run(j: anytype, board: *Board, of: Run) !void {
    try j.open("run", '{');
    try j.field("part", board.desc().label);
    try j.field("engine", of.engine);
    try j.field("elapsed_instructions", of.elapsed);
    try j.field("elapsed_cycles", of.elapsed_cycles);
    try j.open("bus", '{');
    try j.field("reads", board.bus.counters.reads);
    try j.field("writes", board.bus.counters.writes);
    try j.field("unmodelled_registers", board.bus.unmodelledAddresses());
    try j.close('}');
    try j.open("bus_faults", '{');
    try j.field("raised", of.bus_errors.raised);
    try j.field("escalated", of.bus_errors.escalated);
    try j.close('}');
    if (of.eink_log) |log| try log.reportJson(j);
    try j.close('}');
}

/// CPU0's view of the second-core release handshake.
pub fn cpu1(j: anytype, unit: *const cpu_ctrl.CpuCtrl) !void {
    try j.open("cpu1", '{');
    try j.field("activated", unit.act);
    try j.field("running", unit.running());
    try j.field("mapped", unit.mapped);
    try j.field("vector_table", unit.initvtor);
    try j.field("actcsr", unit.status());
    try j.field("refused_stores", unit.refused);
    try j.close('}');
}

/// The IPC block: channels, events, and the semaphores and doorbells.
pub fn mailbox(j: anytype, unit: *const ipc.Ipc) !void {
    try j.open("ipc", '{');
    try j.field("wakes", unit.wakes);
    try j.field("undelivered", unit.undelivered);
    try j.open("channels", '[');
    for (&unit.channels, 0..) |*one, index| {
        if (one.quiet()) continue;
        try j.open(null, '{');
        try j.field("index", index);
        try j.field("sends", one.sends);
        try j.field("pushed", one.pushes);
        try j.field("taken", one.pops);
        try j.field("status", one.status());
        try j.field("lost", one.lost);
        try j.field("starved", one.starved);
        try j.field("narrow_reads", one.narrow_reads);
        try j.field("narrow_writes", one.narrow_writes);
        try j.close('}');
    }
    try j.close(']');
    try locks(j, &unit.locks);
    try j.close('}');
}

fn locks(j: anytype, unit: *const sync.Sync) !void {
    try j.open("semaphores", '[');
    for (&unit.semaphores, 0..) |*one, index| {
        if (one.quiet()) continue;
        try j.open(null, '{');
        try j.field("index", index);
        try j.field("taken", one.takes);
        try j.field("contended", one.contentions);
        try j.field("released", one.releases);
        try j.field("held", one.locked);
        try j.field("stray_releases", one.stray_releases);
        try j.field("unnamed_reads", one.unnamed_reads);
        try j.close('}');
    }
    try j.close(']');
    try j.open("doorbells", '[');
    for (&unit.doorbells, 0..) |*one, index| {
        if (one.quiet()) continue;
        try j.open(null, '{');
        try j.field("index", index);
        try j.field("sent", one.sends);
        try j.field("acknowledged", one.acks);
        try j.field("pending", one.pending);
        try j.field("coalesced", one.coalesced);
        try j.close('}');
    }
    try j.close(']');
}

const Fixture = test_board.Fixture;
const Value = std.json.Value;

/// The document for `board`, parsed. The caller frees both.
fn parsed(board: *ra8_board.board.Board, buf: *std.Io.Writer.Allocating) !std.json.Parsed(Value) {
    try document(
        &buf.writer,
        board,
        .{ .engine = "zig", .elapsed = 42, .bus_errors = .{ .raised = 2, .escalated = 1 } },
    );
    try std.testing.expect(std.mem.endsWith(u8, buf.written(), "}\n"));
    try std.testing.expect(std.mem.count(u8, buf.written(), "\n") == 1);
    return std.json.parseFromSlice(Value, std.testing.allocator, buf.written(), .{});
}

fn int(object: Value, key: []const u8) !i64 {
    return switch (object.object.get(key) orelse return error.MissingKey) {
        .integer => |n| n,
        else => error.NotInteger,
    };
}

fn has(object: Value, key: []const u8, tag: std.meta.Tag(Value)) !void {
    const found = object.object.get(key) orelse return error.MissingKey;
    try std.testing.expectEqual(tag, std.meta.activeTag(found));
}

test "a quiet board has every run_obj and cores key, and empty unit lists" {
    var fix: Fixture = undefined;
    try fix.open();
    defer fix.close();
    const board = &fix.board;
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    const doc = try parsed(board, &buf);
    defer doc.deinit();
    try std.testing.expectEqualStrings("ra8-report/1", doc.value.object.get("schema").?.string);
    const run_obj = doc.value.object.get("run").?;
    try has(run_obj, "part", .string);
    try std.testing.expectEqualStrings("zig", run_obj.object.get("engine").?.string);
    try std.testing.expectEqual(@as(i64, 42), try int(run_obj, "elapsed_instructions"));
    try std.testing.expectEqual(@as(i64, 0), try int(run_obj, "elapsed_cycles"));
    for ([_][]const u8{ "reads", "writes", "unmodelled_registers" }) |key| {
        _ = try int(run_obj.object.get("bus").?, key);
    }
    try std.testing.expectEqual(@as(i64, 2), try int(run_obj.object.get("bus_faults").?, "raised"));
    try std.testing.expectEqual(@as(i64, 1), try int(run_obj.object.get("bus_faults").?, "escalated"));
    const cores = doc.value.object.get("cores").?;
    const cpu1_obj = cores.object.get("cpu1").?;
    for ([_][]const u8{ "activated", "running", "mapped" }) |key| {
        try has(cpu1_obj, key, .bool);
    }
    for ([_][]const u8{ "vector_table", "actcsr", "refused_stores" }) |key| {
        _ = try int(cpu1_obj, key);
    }
    const box = cores.object.get("ipc").?;
    _ = try int(box, "wakes");
    _ = try int(box, "undelivered");
    for ([_][]const u8{ "channels", "semaphores", "doorbells" }) |key| {
        try std.testing.expectEqual(@as(usize, 0), box.object.get(key).?.array.items.len);
    }
}

test "busy IPC units are listed with their index and counts" {
    var fix: Fixture = undefined;
    try fix.open();
    defer fix.close();
    const board = &fix.board;
    board.second_core.act = true;
    board.second_core.initvtor = 0x0200_0000;
    board.mailbox.channels[2].sends = 3;
    board.mailbox.channels[2].lost = 1;
    board.mailbox.locks.semaphores[5].takes = 4;
    board.mailbox.locks.semaphores[5].locked = true;
    board.mailbox.locks.doorbells[1].sends = 2;
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    const doc = try parsed(board, &buf);
    defer doc.deinit();
    const cores = doc.value.object.get("cores").?;
    try std.testing.expect(cores.object.get("cpu1").?.object.get("activated").?.bool);
    try std.testing.expectEqual(@as(i64, 0x0200_0000), try int(cores.object.get("cpu1").?, "vector_table"));
    const box = cores.object.get("ipc").?;
    const channel = box.object.get("channels").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), channel.len);
    try std.testing.expectEqual(@as(i64, 2), try int(channel[0], "index"));
    try std.testing.expectEqual(@as(i64, 3), try int(channel[0], "sends"));
    try std.testing.expectEqual(@as(i64, 1), try int(channel[0], "lost"));
    for ([_][]const u8{ "pushed", "taken", "status", "starved", "narrow_reads", "narrow_writes" }) |key| {
        _ = try int(channel[0], key);
    }
    const sem = box.object.get("semaphores").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), sem.len);
    try std.testing.expectEqual(@as(i64, 5), try int(sem[0], "index"));
    try std.testing.expect(sem[0].object.get("held").?.bool);
    const bell = box.object.get("doorbells").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), bell.len);
    try std.testing.expectEqual(@as(i64, 1), try int(bell[0], "index"));
    try std.testing.expectEqual(@as(i64, 2), try int(bell[0], "sent"));
}

test {
    _ = json_clock;
    _ = json_compute;
    _ = json_dumps;
    _ = json_ether;
    _ = json_glcdc;
    _ = json_load;
    _ = json_media;
    _ = json_mem;
    _ = json_net;
    _ = json_protect;
    _ = json_serial;
    _ = json_sites;
    _ = json_system;
    _ = json_timers;
    _ = json_timing;
    _ = json_txm;
    _ = json_where;
}
