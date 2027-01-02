//! The board's clock generation units in a snapshot (RA8EMU-670): PRCR,
//! the CKCR selects, the CKDIV dividers, the oscillators, sub-clock, LOCO,
//! the system clock tree, the PLLs, VSCR and its brown-out watch, LPM and
//! the deep-standby cancel bytes, GTCLKCR, OCTACLK and MSTP, as one
//! `clocks` section.
//!
//! Not saved, because it is wiring: each unit's pointers to its neighbours
//! (protection, oscillators, brown-out, voltage, selects, module stop,
//! attribution, bus, the OCTACLK watch), and MSTP's end-of-run report
//! (`last_gated` and the `dropped` log, which name peripherals by static
//! strings). A load keeps the target's.
const std = @import("std");

const fields = @import("ra8_snapshot").fields;
const file = @import("ra8_snapshot").file;

const chip_root = @import("../root.zig");
const ra8_snapshot = @import("ra8_snapshot");

pub const Error = file.Error || fields.Error || error{Missing};

/// One board field and the wiring it carries.
const Part = struct { name: []const u8, skip: []const []const u8 = &.{} };

/// Format order. Appending is a format change.
const parts = [_]Part{
    .{ .name = "protection" },
    .{ .name = "branches", .skip = &.{"protection"} },
    .{ .name = "ratios", .skip = &.{ "protection", "branches" } },
    .{ .name = "oscillators", .skip = &.{"protection"} },
    .{ .name = "subclk", .skip = &.{"protection"} },
    .{ .name = "loco", .skip = &.{"protection"} },
    .{ .name = "tree", .skip = &.{ "protection", "oscillators", "brownout" } },
    .{ .name = "plls", .skip = &.{ "protection", "oscillators" } },
    .{ .name = "voltage", .skip = &.{ "protection", "caches" } },
    .{ .name = "brownout", .skip = &.{"voltage"} },
    .{ .name = "low_power", .skip = &.{"protection"} },
    .{ .name = "standby_cancel" },
    .{ .name = "gpt_clock", .skip = &.{"modules"} },
    .{ .name = "octa", .skip = &.{"clocks"} },
    .{ .name = "modules", .skip = &.{ "attribution", "bus", "octa", "last_gated", "dropped", "ra8e1", "ra8p1" } },
};

pub fn save(board: anytype, writer: anytype) !void {
    var counter: std.Io.Writer.Discarding = .init(&.{});
    try body(&counter.writer, board);
    try file.writeSectionHeader(writer, .clocks, counter.fullCount());
    try body(writer, board);
}

fn body(writer: anytype, board: anytype) !void {
    inline for (parts) |part| {
        try fields.writeExcept(writer, @field(board, part.name), part.skip);
    }
}

/// All or nothing: every unit is read over a copy of itself, and the board
/// changes only once the whole section read cleanly.
pub fn load(board: anytype, bytes: []const u8) Error!void {
    const section = try file.Reader.find(bytes, .clocks) orelse return Error.Missing;
    var cursor: fields.Cursor = .{ .bytes = section.payload };
    var copies: Copies(@TypeOf(board.*)) = undefined;
    inline for (parts, 0..) |part, i| {
        copies[i] = @field(board.*, part.name);
        try fields.readOver(&cursor, &copies[i], part.skip);
    }
    if (!cursor.done()) return Error.BadValue;
    inline for (parts, 0..) |part, i| {
        @field(board.*, part.name) = copies[i];
    }
}

/// The types of `parts`' fields of `Board`, as a tuple.
fn Copies(comptime Board: type) type {
    var types: [parts.len]type = undefined;
    for (parts, 0..) |part, i| {
        types[i] = @FieldType(Board, part.name);
    }
    return @Tuple(&types);
}

const p = chip_root.periph;

const test_file = ra8_snapshot.file;

const test_clocks = @This();

/// What the units point at. Two sets, so a load can be seen to keep its own.
const Live = struct {
    protection: p.prcr.Prcr = .{},
    branches: p.ckcr.Ckcr = undefined,
    oscillators: p.oscsf.Oscillators = undefined,
    voltage: p.vscr.Unit = undefined,
    brownout: p.voltage_hazard.Watch = undefined,
    modules: p.mstp.Mstp = .{},

    fn wire(self: *Live) void {
        self.branches = p.ckcr.Ckcr.init(&self.protection);
        self.oscillators = p.oscsf.Oscillators.init(&self.protection);
        self.voltage = p.vscr.Unit.init(&self.protection);
        self.brownout = p.voltage_hazard.Watch.init(&self.voltage);
    }
};

var first: Live = .{};

var second: Live = .{};

/// The Board's clock fields, under the Board's names.
const Stand = struct {
    protection: p.prcr.Prcr,
    branches: p.ckcr.Ckcr,
    ratios: p.ckdiv.Ckdiv,
    oscillators: p.oscsf.Oscillators,
    subclk: p.subclock.Unit,
    loco: p.subclock.loco.Unit,
    tree: p.sysclk.Tree,
    plls: p.pll.Unit,
    voltage: p.vscr.Unit,
    brownout: p.voltage_hazard.Watch,
    low_power: p.lpm.Unit,
    standby_cancel: p.lpm.dps.Dps,
    gpt_clock: p.gtclkcr.Unit,
    octa: p.octaclk.Octa,
    modules: p.mstp.Mstp,
};

fn fresh(live: *Live) Stand {
    live.wire();
    const prot = &live.protection;
    return .{
        .protection = .{},
        .branches = p.ckcr.Ckcr.init(prot),
        .ratios = p.ckdiv.Ckdiv.init(prot, &live.branches),
        .oscillators = p.oscsf.Oscillators.init(prot),
        .subclk = p.subclock.Unit.init(prot),
        .loco = p.subclock.loco.Unit.init(prot),
        .tree = p.sysclk.Tree.init(prot, &live.oscillators, &live.brownout),
        .plls = p.pll.Unit.init(prot, &live.oscillators),
        .voltage = p.vscr.Unit.init(prot),
        .brownout = p.voltage_hazard.Watch.init(&live.voltage),
        .low_power = p.lpm.Unit.init(prot),
        .standby_cancel = .{},
        .gpt_clock = p.gtclkcr.Unit.init(&live.modules),
        .octa = p.octaclk.Octa.init(&live.branches),
        .modules = .{},
    };
}

fn busy() Stand {
    var board = fresh(&first);
    board.protection.groups = 0x000B;
    board.protection.unlocks = 3;
    board.branches.selects[1].sel = 5;
    board.branches.selects[1].requested = true;
    board.ratios.dividers[2].code = 3;
    board.ratios.dropped_locked = 2;
    board.oscillators.shadow[0] = 0;
    board.oscillators.starts = 4;
    board.subclk.sosccr = 0;
    board.loco.lococr = 1;
    board.tree.divcr = 0x0102_0304;
    board.tree.cksel = 5;
    board.plls.pll1.ccr = 0x1F13;
    board.plls.moscwtcr = 9;
    board.voltage.vscm = true;
    board.brownout.lifts = 7;
    board.low_power.sbycr = 0x40;
    board.standby_cancel.bytes[3] = 0x81;
    board.gpt_clock.value = 1;
    board.octa.wedged = true;
    board.modules.regs[1] = 0x1234_5678;
    board.modules.masked_writes = 6;
    return board;
}

fn saved(board: *const Stand, list: *std.Io.Writer.Allocating) !void {
    try test_file.writeHeader(&list.writer);
    try test_clocks.save(board, &list.writer);
}

test "every clock unit round-trips" {
    const board = busy();
    var list = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer list.deinit();
    try saved(&board, &list);
    var target = fresh(&first);
    try test_clocks.load(&target, list.written());
    try std.testing.expectEqualDeep(board, target);
}

test "a load keeps the target's wiring" {
    const board = busy();
    var list = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer list.deinit();
    try saved(&board, &list);
    var target = fresh(&second);
    try test_clocks.load(&target, list.written());
    try std.testing.expectEqual(&second.protection, target.tree.protection);
    try std.testing.expectEqual(&second.brownout, target.tree.brownout);
    try std.testing.expectEqual(&second.voltage, target.brownout.voltage);
    try std.testing.expectEqual(&second.modules, target.gpt_clock.modules);
    try std.testing.expectEqual(&second.branches, target.octa.clocks);
    try std.testing.expectEqual(@as(u32, 0x0102_0304), target.tree.divcr);
    try std.testing.expect(target.octa.wedged);
}

test "a missing or short section changes nothing" {
    var list = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer list.deinit();
    try test_file.writeHeader(&list.writer);
    var target = fresh(&first);
    target.tree.divcr = 9;
    try std.testing.expectError(error.Missing, test_clocks.load(&target, list.written()));
    list.clearRetainingCapacity();
    const board = busy();
    try saved(&board, &list);
    const short = list.written()[0 .. list.written().len - 1];
    try std.testing.expect(std.meta.isError(test_clocks.load(&target, short)));
    try std.testing.expectEqual(@as(u32, 9), target.tree.divcr);
    try std.testing.expect(!target.octa.wedged);
}
