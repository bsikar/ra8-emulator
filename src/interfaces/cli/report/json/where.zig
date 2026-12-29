//! The `steps`, `hotspots`, `functions` and `profile` objects of
//! `--report json` (RA8EMU-378): what the CPU model could not decode and
//! this emulator stepped by hand, where the run spent itself by sampled pc
//! and by function, and the per-function instruction and cycle counts, the
//! same facts report/hotspots.zig and profile.zig print. These
//! read the run's own tables, not the board, so each is null when that run
//! did not collect it (the Zig core feeds no step or sample hooks, and the
//! profile exists only under --profile).
const std = @import("std");

const elf = @import("ra8_board").image.elf;
const hotspots = @import("ra8_session").hotspots;
const json_run = @import("run.zig");
const ra8_board = @import("ra8_board");
const symbols = @import("ra8_session").symbols;
const test_board = @import("test_board.zig");

/// The sampled-pc table type, so tests can build one.
const Pcs = hotspots.Table;
const functions = @import("ra8_session").functions;

const profile = functions.profile;
const csel = @import("ra8_chip").core.csel;
const lob = @import("ra8_chip").core.lob;
const tz = @import("ra8_chip").core.tz;

/// The hand-stepped counts.
pub const Steps = struct {
    loops: lob.Loops,
    selects: csel.Selects,
    worlds: tz.Worlds,
};

/// What the run collected, each null when it collected nothing of the kind.
pub const Where = struct {
    image: ?elf.Image = null,
    steps: ?Steps = null,
    pcs: ?*const hotspots.Table = null,
    fns: ?*const functions.Table = null,
    profile: ?*const profile.Table = null,
};

/// The four objects, keyed inside the document after `compute`.
pub fn section(j: anytype, of: Where) !void {
    try steps(j, of.steps);
    try sampled(j, "hotspots", of.image, if (of.pcs) |table| table.* else null, null);
    if (of.fns) |table| {
        try sampled(j, "functions", of.image, table.sites, table.unnamed);
    } else try j.field("functions", null);
    try profiled(j, of.image, of.profile);
}

fn steps(j: anytype, found: ?Steps) !void {
    const of = found orelse return j.field("steps", null);
    try j.open("steps", '{');
    try j.field("loops_stepped", of.loops.stepped);
    try j.field("selects_stepped", of.selects.stepped);
    try j.open("trustzone", '{');
    try j.field("armed_at", if (of.worlds.quiet()) null else of.worlds.armed_at);
    try j.field("entered", of.worlds.entered());
    try j.field("entered_at", if (of.worlds.entered()) of.worlds.entered_at else null);
    try j.field("stack", if (of.worlds.entered()) of.worlds.stack else null);
    try j.field("switches", of.worlds.switched);
    try j.close('}');
    try j.close('}');
}

/// A sampled table, every kept site ranked, each with its share and the
/// symbol around it. `unnamed` is the functions table's own count.
fn sampled(j: anytype, key: []const u8, image: ?elf.Image, found: ?hotspots.Table, unnamed: ?u64) !void {
    const table = found orelse return j.field(key, null);
    try j.open(key, '{');
    try j.field("samples", table.total);
    try j.field("displaced", table.displaced);
    if (unnamed) |count| try j.field("unnamed", count);
    try j.open("sites", '[');
    var into: [hotspots.limits.kept]hotspots.Site = undefined;
    for (table.ranked(&into)) |site| {
        try j.open(null, '{');
        try j.field("pc", site.address);
        try j.field("samples", site.samples);
        try j.field("share_percent", table.shareOf(site));
        try symbol(j, image, site.address);
        try j.close('}');
    }
    try j.close(']');
    try j.close('}');
}

fn profiled(j: anytype, image: ?elf.Image, found: ?*const profile.Table) !void {
    const table = found orelse return j.field("profile", null);
    try j.open("profile", '{');
    try j.field("missed", table.missed);
    try j.open("functions", '[');
    var rows: [profile.limits.functions]profile.Site = undefined;
    for (table.ranked(&rows)) |site| {
        try j.open(null, '{');
        try j.field("address", site.address);
        try j.field("cycles", site.cycles);
        try j.field("instructions", site.instructions);
        try symbol(j, image, site.address);
        try j.close('}');
    }
    try j.close(']');
    try hardwareCounters(j, table.counters);
    try j.close('}');
}

fn hardwareCounters(j: anytype, found: ?profile.HardwareCounters) !void {
    const hw = found orelse return j.field("hardware", null);
    try j.open("hardware", '{');
    try j.open("dma", '{');
    try j.field("dma_transfers", hw.dma.dma_transfers);
    try j.field("dma_stall_cycles", hw.dma.dma_stall_cycles);
    try j.field("bus_contention_cycles", hw.dma.bus_contention_cycles);
    try j.close('}');
    try j.open("irq_latency", '{');
    try j.field("irq_count", hw.irq_latency.irq_count);
    try j.field("irq_max_latency_cycles", hw.irq_latency.irq_max_latency_cycles);
    try j.open("buckets", '[');
    for (hw.irq_latency.buckets) |b| {
        try j.field(null, b);
    }
    try j.close(']');
    try j.close('}');
    try j.open("npu", '{');
    try j.field("npu_active_cycles", hw.npu.npu_active_cycles);
    try j.field("npu_stall_cycles", hw.npu.npu_stall_cycles);
    try j.close('}');
    try j.open("stack", '{');
    try j.field("msp_lowest_sp", hw.msp_lowest);
    try j.field("msp_max_used_bytes", hw.msp_max_used_bytes);
    try j.field("psp_lowest_sp", hw.psp_lowest);
    try j.field("psp_max_used_bytes", hw.psp_max_used_bytes);
    try j.close('}');
    try j.close('}');
}

/// The symbol around `address` and the offset into it, both null when none.
pub fn symbol(j: anytype, image: ?elf.Image, address: u32) !void {
    const found = if (image) |loaded| symbols.inside(loaded, address) else null;
    try j.field("symbol", if (found) |at| at.name else null);
    try j.field("offset", if (found) |at| at.offset else null);
}

const Fixture = test_board.Fixture;
const where = json_run.json_where;
const Value = std.json.Value;

fn render(board: *ra8_board.board.Board, of: where.Where, buf: *std.Io.Writer.Allocating) !std.json.Parsed(Value) {
    try json_run.document(&buf.writer, board, .{ .engine = "zig", .elapsed = 1, .where = of });
    return std.json.parseFromSlice(Value, std.testing.allocator, buf.written(), .{});
}

test "a run that collected nothing writes null for every table" {
    var fix: Fixture = undefined;
    try fix.open();
    defer fix.close();
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    const doc = try render(&fix.board, .{}, &buf);
    defer doc.deinit();
    for ([_][]const u8{ "steps", "hotspots", "functions", "profile" }) |key| {
        try std.testing.expect(doc.value.object.get(key).? == .null);
    }
}

test "steps and a sampled table carry their counts" {
    var fix: Fixture = undefined;
    try fix.open();
    defer fix.close();
    var pcs: where.Pcs = .{};
    pcs.sample(0x1000);
    pcs.sample(0x1000);
    pcs.sample(0x2000);
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    const doc = try render(&fix.board, .{
        .steps = .{ .loops = .{ .stepped = 3 }, .selects = .{}, .worlds = .{} },
        .pcs = &pcs,
    }, &buf);
    defer doc.deinit();
    const steps_obj = doc.value.object.get("steps").?;
    try std.testing.expectEqual(@as(i64, 3), steps_obj.object.get("loops_stepped").?.integer);
    const tz_obj = steps_obj.object.get("trustzone").?;
    try std.testing.expect(tz_obj.object.get("armed_at").? == .null);
    try std.testing.expect(!tz_obj.object.get("entered").?.bool);
    const hot = doc.value.object.get("hotspots").?;
    try std.testing.expectEqual(@as(i64, 3), hot.object.get("samples").?.integer);
    const sites = hot.object.get("sites").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), sites.len);
    try std.testing.expectEqual(@as(i64, 0x1000), sites[0].object.get("pc").?.integer);
    try std.testing.expectEqual(@as(i64, 66), sites[0].object.get("share_percent").?.integer);
    try std.testing.expect(sites[0].object.get("symbol").? == .null);
    try std.testing.expect(doc.value.object.get("functions").? == .null);
}
