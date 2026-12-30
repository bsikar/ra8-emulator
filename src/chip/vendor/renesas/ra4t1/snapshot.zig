//! Snapshot serialization for RA4T1 on-chip peripherals.
const std = @import("std");

const chip_root = @import("../../../root.zig");
const fields = @import("ra8_snapshot").fields;
const file = @import("ra8_snapshot").file;
const ra4t1 = @import("ra4t1.zig");

pub const Error = file.Error || fields.Error || error{Missing};

const guard_wiring = .{"protection"};
const sci_wiring = .{ "tx_sink", "irq_sink" };
const timers_wiring = .{"shutoff"};
const flash_wiring = .{"memory"};
const dmac_wiring = .{ "bank", "memory" };
const dtc_wiring = .{ "issuer", "twin" };
const wdt_wiring = .{"event_hook"};
const i3c_wiring = .{"devices"};
const spi_ch_wiring = .{"device"};
const canfd_wiring = .{"bus"};

pub fn save(board: anytype, writer: anytype) !void {
    if (board.desc().memory.resolvedPeripherals() != .ra4t1) return;
    var counter: std.Io.Writer.Discarding = .init(&.{});
    try body(&counter.writer, &board.ra4t1);
    try file.writeSectionHeader(writer, .ra4t1, counter.fullCount());
    try body(writer, &board.ra4t1);
}

fn body(writer: anytype, state: *const ra4t1.State) !void {
    try writeCore(writer, state);
    try writeExtended(writer, state);
}

fn writeCore(writer: anytype, state: *const ra4t1.State) !void {
    try fields.write(writer, state.sysc);
    try fields.writeExcept(writer, state.fcache, guard_wiring);
    try fields.writeExcept(writer, state.pscu, guard_wiring);
    try fields.write(writer, state.mstp);
    try fields.writeExcept(writer, state.port, guard_wiring);
    try fields.writeExcept(writer, state.sci, sci_wiring);
    try fields.write(writer, state.icu);
    try fields.writeExcept(writer, state.timers, timers_wiring);
    try fields.writeExcept(writer, state.flash_ctrl, flash_wiring);
}

fn writeExtended(writer: anytype, state: *const ra4t1.State) !void {
    try fields.write(writer, state.adc120);
    try fields.write(writer, state.dac12);
    for (state.spi.channels) |ch| {
        try fields.writeExcept(writer, ch, spi_ch_wiring);
    }
    try fields.write(writer, state.spi.due);
    try fields.write(writer, state.elc);
    try fields.write(writer, state.doc);
    try fields.write(writer, state.tfu);
    try fields.write(writer, state.poeg);
    try fields.write(writer, state.poeg_prev_disabled);
    try fields.writeExcept(writer, state.wdt, wdt_wiring);
    try fields.writeExcept(writer, state.iwdt, wdt_wiring);
    try fields.write(writer, state.wdt_prev_underflows);
    try fields.write(writer, state.iwdt_prev_underflows);
    try fields.write(writer, state.dma_bank);
    try fields.writeExcept(writer, state.dmac, dmac_wiring);
    try fields.writeExcept(writer, state.dtc, dtc_wiring);
    try fields.writeExcept(writer, state.i3c, i3c_wiring);
    try fields.writeExcept(writer, state.canfd, canfd_wiring);
    try fields.write(writer, state.acmphs);
    try fields.write(writer, state.crc);
    try fields.write(writer, state.cac);
    try fields.write(writer, state.tsn_ctrl);
    try fields.write(writer, state.tsn_cal);
}

pub fn load(board: anytype, bytes: []const u8) Error!void {
    if (board.desc().memory.resolvedPeripherals() != .ra4t1) return;
    const section = try file.Reader.find(bytes, .ra4t1) orelse return Error.Missing;
    var cursor: fields.Cursor = .{ .bytes = section.payload };
    var copy = board.ra4t1;
    try readCore(&cursor, &copy);
    try readExtended(&cursor, &copy);
    if (!cursor.done()) return Error.BadValue;
    board.ra4t1 = copy;
}

fn readCore(cursor: *fields.Cursor, copy: *ra4t1.State) Error!void {
    try fields.readOver(cursor, &copy.sysc, .{});
    try fields.readOver(cursor, &copy.fcache, guard_wiring);
    try fields.readOver(cursor, &copy.pscu, guard_wiring);
    try fields.readOver(cursor, &copy.mstp, .{});
    try fields.readOver(cursor, &copy.port, guard_wiring);
    try fields.readOver(cursor, &copy.sci, sci_wiring);
    try fields.readOver(cursor, &copy.icu, .{});
    try fields.readOver(cursor, &copy.timers, timers_wiring);
    try fields.readOver(cursor, &copy.flash_ctrl, flash_wiring);
}

fn readExtended(cursor: *fields.Cursor, copy: *ra4t1.State) Error!void {
    try fields.readOver(cursor, &copy.adc120, .{});
    try fields.readOver(cursor, &copy.dac12, .{});
    for (&copy.spi.channels) |*ch| {
        try fields.readOver(cursor, ch, spi_ch_wiring);
    }
    try fields.readOver(cursor, &copy.spi.due, .{});
    try fields.readOver(cursor, &copy.elc, .{});
    try fields.readOver(cursor, &copy.doc, .{});
    try fields.readOver(cursor, &copy.tfu, .{});
    try fields.readOver(cursor, &copy.poeg, .{});
    copy.poeg_prev_disabled = try fields.read([chip_root.periph.poeg.group_count]bool, cursor);
    try fields.readOver(cursor, &copy.wdt, wdt_wiring);
    try fields.readOver(cursor, &copy.iwdt, wdt_wiring);
    copy.wdt_prev_underflows = try fields.read(u32, cursor);
    copy.iwdt_prev_underflows = try fields.read(u32, cursor);
    try fields.readOver(cursor, &copy.dma_bank, .{});
    try fields.readOver(cursor, &copy.dmac, dmac_wiring);
    try fields.readOver(cursor, &copy.dtc, dtc_wiring);
    try fields.readOver(cursor, &copy.i3c, i3c_wiring);
    try fields.readOver(cursor, &copy.canfd, canfd_wiring);
    try fields.readOver(cursor, &copy.acmphs, .{});
    try fields.readOver(cursor, &copy.crc, .{});
    try fields.readOver(cursor, &copy.cac, .{});
    try fields.readOver(cursor, &copy.tsn_ctrl, .{});
    try fields.readOver(cursor, &copy.tsn_cal, .{});
}

const TestBoard = struct {
    machine_desc: *const chip_root.core.machine.Machine,
    ra4t1: ra4t1.State = .{},

    pub fn desc(self: *const TestBoard) *const chip_root.core.machine.Machine {
        return self.machine_desc;
    }
};

test "RA4T1 snapshot save and load are no-ops for non-RA4T1 machines" {
    const catalog = chip_root.core.machine.catalog;
    var board: TestBoard = .{ .machine_desc = &catalog.ra8d2 };
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    try save(&board, &out.writer);
    try std.testing.expectEqual(@as(usize, 0), out.written().len);
    try load(&board, &.{});
}

test "RA4T1 snapshot round-trips core and extended peripheral state while preserving live wiring" {
    const alloc = std.testing.allocator;
    const catalog = chip_root.core.machine.catalog;

    var src: TestBoard = .{ .machine_desc = &catalog.ra4t1 };
    src.ra4t1.bindSelf();
    src.ra4t1.bindIrq();
    src.ra4t1.sysc.write(ra4t1.sysc.win_base + ra4t1.sysc.ofs.prcr, 2, 0xA51F);
    src.ra4t1.sysc.write(ra4t1.sysc.win_base + ra4t1.sysc.ofs.sckdivcr, 4, 0x0100_0203);
    src.ra4t1.adc120.injectCode(0, 0x777);
    src.ra4t1.tfu.ops = 12;

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try file.writeHeader(&out.writer);
    try save(&src, &out.writer);

    var dst: TestBoard = .{ .machine_desc = &catalog.ra4t1 };
    dst.ra4t1.bindSelf();
    dst.ra4t1.bindIrq();
    const expected_prot = dst.ra4t1.pscu.protection;

    try load(&dst, out.written());
    try std.testing.expectEqual(@as(u32, 0x0100_0203), dst.ra4t1.sysc.sckdivcr);
    try std.testing.expectEqual(@as(u12, 0x777), dst.ra4t1.adc120.injected_code[0]);
    try std.testing.expectEqual(@as(u64, 12), dst.ra4t1.tfu.ops);
    try std.testing.expectEqual(expected_prot, dst.ra4t1.pscu.protection);
    try std.testing.expectEqual(expected_prot, dst.ra4t1.fcache.protection);
    try std.testing.expectEqual(expected_prot, dst.ra4t1.port.protection);
}
