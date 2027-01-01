//! The board's security and system control units in a snapshot
//! (RA8EMU-671): PSCU, the DTC SAR, CPSCU and its SRAM words, SAMON, the
//! IDAU, CPU control, the reset causes and SYRSTMSK, SCB AIRCR, the fault
//! status clears, the cache unit, both MPUs, the MPU guard's fault latch
//! and the SAU, as one `security` section.
//!
//! Not saved, because it is wiring: the protection pointers, the IDAU's
//! SRAM unit and bank table (chosen by part), SYRSTMSK's protection and
//! armed-flag pointers, and the MPU guard's unit pointer. A load keeps the target's.
const std = @import("std");

const fields = @import("ra8_snapshot").fields;
const file = @import("ra8_snapshot").file;

const chip_root = @import("../root.zig");
const ra8_snapshot = @import("ra8_snapshot");

pub const Error = file.Error || fields.Error || error{Missing};

/// One board field (or one field of it) and the wiring it carries.
const Part = struct {
    name: []const u8,
    sub: ?[]const u8 = null,
    skip: []const []const u8 = &.{},
};

/// Format order. Appending is a format change. A `sub` part comes after
/// its parent, which skips it, so loading the parent cannot undo it.
const parts = [_]Part{
    .{ .name = "attribution" },
    .{ .name = "transfer_attribution", .skip = &.{"protection"} },
    .{ .name = "chip_attribution", .skip = &.{"protection"} },
    .{ .name = "sram_attribution" },
    .{ .name = "memory_monitors" },
    .{ .name = "idau", .skip = &.{ "custom", "sram", "banks" } },
    .{ .name = "second_core" },
    .{ .name = "causes", .skip = &.{"masks"} },
    .{ .name = "causes", .sub = "masks", .skip = &.{ "protection", "watchdog_armed", "heartbeat_armed" } },
    .{ .name = "control" },
    .{ .name = "clears" },
    .{ .name = "caches" },
    .{ .name = "fcache", .skip = &.{"protection"} },
    .{ .name = "regions" },
    .{ .name = "regions_ns" },
    .{ .name = "guard", .skip = &.{"unit"} },
    .{ .name = "partitions" },
    .{ .name = "debug_auth" },
};

pub fn save(board: anytype, writer: anytype) !void {
    var counter: std.Io.Writer.Discarding = .init(&.{});
    try body(&counter.writer, board);
    try file.writeSectionHeader(writer, .security, counter.fullCount());
    try body(writer, board);
}

fn body(writer: anytype, board: anytype) !void {
    inline for (parts) |part| {
        try fields.writeExcept(writer, target(board, part).*, part.skip);
    }
}

/// All or nothing: every part is read over a copy of itself, and the board
/// changes only once the whole section read cleanly and every region
/// select lands inside its table.
pub fn load(board: anytype, bytes: []const u8) Error!void {
    const section = try file.Reader.find(bytes, .security) orelse return Error.Missing;
    var cursor: fields.Cursor = .{ .bytes = section.payload };
    var copies: Copies(@TypeOf(board)) = undefined;
    inline for (parts, 0..) |part, i| {
        copies[i] = target(board, part).*;
        try fields.readOver(&cursor, &copies[i], part.skip);
    }
    if (!cursor.done() or !fits(&copies)) return Error.BadValue;
    inline for (parts, 0..) |part, i| {
        target(board, part).* = copies[i];
    }
}

fn fits(copies: anytype) bool {
    inline for (parts, 0..) |part, i| {
        const one = copies[i];
        if (comptime isTable(part.name)) {
            if (one.selected >= one.table.len) return false;
        }
    }
    return true;
}

fn isTable(comptime name: []const u8) bool {
    const tables = [_][]const u8{ "regions", "regions_ns", "partitions" };
    inline for (tables) |one| if (std.mem.eql(u8, name, one)) return true;
    return false;
}

fn Target(comptime Board: type, comptime part: Part) type {
    const Outer = @FieldType(@typeInfo(Board).pointer.child, part.name);
    return if (part.sub) |sub| @FieldType(Outer, sub) else Outer;
}

fn target(board: anytype, comptime part: Part) Pointer(@TypeOf(board), part) {
    const outer = &@field(board, part.name);
    return if (part.sub) |sub| &@field(outer, sub) else outer;
}

fn Pointer(comptime Board: type, comptime part: Part) type {
    const info = @typeInfo(Board).pointer;
    return if (info.attrs.@"const") *const Target(Board, part) else *Target(Board, part);
}

/// The types of `parts`' targets in `Board`, as a tuple.
fn Copies(comptime Board: type) type {
    var types: [parts.len]type = undefined;
    for (parts, 0..) |part, i| {
        types[i] = Target(Board, part);
    }
    return @Tuple(&types);
}

const p = chip_root.periph;

const fcache = chip_root.vendor.renesas.ra8e1.fcache;

const mpu_guard = chip_root.core.mpu_guard;

const test_file = ra8_snapshot.file;

const test_security = @This();

/// What the units point at. Two sets, so a load can be seen to keep its own.
const Live = struct {
    protection: p.prcr.Prcr = .{},
    sram: p.cpscu.sram.Unit = .{},
    watchdog: bool = false,
    heartbeat: bool = false,
};

var first: Live = .{};

var second: Live = .{};

/// The Board's security fields, under the Board's names.
const Stand = struct {
    attribution: p.pscu.Unit,
    transfer_attribution: p.dtc.attribution.Unit,
    chip_attribution: p.cpscu.Unit,
    sram_attribution: p.cpscu.sram.Unit,
    memory_monitors: p.pscu.samon.Unit,
    idau: p.sau.idau.Map,
    second_core: p.cpu_ctrl.CpuCtrl,
    causes: p.reset.Reset,
    control: p.scb.Scb,
    clears: p.fault.status.clear.Clears,
    caches: p.cache.Cache,
    fcache: fcache.Fcache,
    regions: p.mpu.Mpu,
    regions_ns: p.mpu.Mpu,
    guard: mpu_guard.Guard,
    partitions: p.sau.Sau,
    debug_auth: p.cpu_dbg.Unit,
};

fn fresh(live: *Live, ra8p1: bool) Stand {
    var board: Stand = .{
        .attribution = .{},
        .transfer_attribution = p.dtc.attribution.Unit.init(&live.protection),
        .chip_attribution = p.cpscu.Unit.init(&live.protection),
        .sram_attribution = .{},
        .memory_monitors = .{},
        .idau = p.sau.idau.Map.forPart(&live.sram, ra8p1),
        .second_core = .{},
        .causes = p.reset.Reset.init(),
        .control = p.scb.Scb.init(),
        .clears = p.fault.status.clear.Clears.init(),
        .caches = p.cache.Cache.init(),
        .fcache = fcache.Fcache.init(&live.protection),
        .regions = p.mpu.Mpu.init(),
        .regions_ns = p.mpu.Mpu.init(),
        .guard = mpu_guard.Guard.init(),
        .partitions = p.sau.Sau.init(),
        .debug_auth = .{},
    };
    board.causes.watchWatchdogs(&live.protection, &live.watchdog, &live.heartbeat);
    return board;
}

fn busy() Stand {
    var board = fresh(&first, false);
    board.attribution.words[1] = 0x00F0_0F00;
    board.transfer_attribution.word = 0;
    board.chip_attribution.words[2] = 0x1234;
    board.sram_attribution.sabar[1] = 0x55;
    board.memory_monitors.cms = 0x1A3;
    board.idau.code_secure = 0x0010_0000;
    board.second_core.initvtor = 0x0200_0400;
    board.second_core.act = true;
    board.causes.pending = .software;
    board.causes.requests = 2;
    board.causes.masks.dropped_locked = 3;
    board.control.writes = 4;
    board.clears.hfsr.dirty = true;
    board.caches.selected = 1;
    board.caches.enables = 5;
    board.fcache.flwt = 2;
    board.fcache.fcachee = 1;
    board.fcache.stores = 3;
    board.regions.table[3] = .{
        .base = 0x2000_0000,
        .limit = 0x2000_FFFF,
        .enabled = true,
        .rbar = 0x2000_0001,
        .rlar = 0x2000_FFE1,
    };
    board.regions.selected = 3;
    board.regions_ns.ctrl = 5;
    board.guard.latch.pending = .{ .pc = 0x100, .address = 0x2000_0010 };
    board.guard.latch.violations = 7;
    board.partitions.table[1].callable = true;
    board.partitions.selected = 1;
    board.debug_auth.write(p.cpu_dbg.win_base + p.cpu_dbg.regs.dbgauth0, 4, 0);
    return board;
}

fn saved(board: *const Stand, list: *std.Io.Writer.Allocating) !void {
    try test_file.writeHeader(&list.writer);
    try test_security.save(board, &list.writer);
}

test "every security unit round-trips" {
    const board = busy();
    var list = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer list.deinit();
    try saved(&board, &list);
    var t_target = fresh(&first, false);
    try test_security.load(&t_target, list.written());
    try std.testing.expectEqualDeep(board, t_target);
}

test "a load keeps the target's wiring" {
    const board = busy();
    var list = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer list.deinit();
    try saved(&board, &list);
    var t_target = fresh(&second, true);
    const banks = t_target.idau.banks;
    try test_security.load(&t_target, list.written());
    try std.testing.expectEqual(&second.sram, t_target.idau.sram.?);
    try std.testing.expectEqual(banks, t_target.idau.banks);
    try std.testing.expectEqual(&second.protection, t_target.chip_attribution.protection.?);
    try std.testing.expectEqual(&second.protection, t_target.fcache.protection.?);
    try std.testing.expectEqual(&second.watchdog, t_target.causes.masks.watchdog_armed);
    try std.testing.expectEqual(@as(u32, 3), t_target.causes.masks.dropped_locked);
    try std.testing.expectEqual(@as(?u32, 0x0010_0000), t_target.idau.code_secure);
}

test "a region select past the table is refused" {
    var board = busy();
    board.partitions.selected = @intCast(board.partitions.table.len);
    var list = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer list.deinit();
    try saved(&board, &list);
    var t_target = fresh(&first, false);
    try std.testing.expectError(error.BadValue, test_security.load(&t_target, list.written()));
    try std.testing.expectEqual(@as(u8, 0), t_target.partitions.selected);
    try std.testing.expectEqual(@as(u32, 0), t_target.causes.requests);
}

test "a missing or short section changes nothing" {
    var list = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer list.deinit();
    try test_file.writeHeader(&list.writer);
    var t_target = fresh(&first, false);
    try std.testing.expectError(error.Missing, test_security.load(&t_target, list.written()));
    list.clearRetainingCapacity();
    const board = busy();
    try saved(&board, &list);
    try std.testing.expect(std.meta.isError(test_security.load(
        &t_target,
        list.written()[0 .. list.written().len - 1],
    )));
    try std.testing.expectEqual(@as(u32, 0), t_target.second_core.initvtor);
    try std.testing.expectEqual(@as(u64, 0), t_target.guard.latch.violations);
}
