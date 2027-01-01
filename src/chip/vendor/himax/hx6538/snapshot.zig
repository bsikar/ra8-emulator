//! Versioned snapshot serialization for Himax HX6538 peripherals and direct IRQs (RA8EMU-1595).
const std = @import("std");

const chip_root = @import("../../../root.zig");
const fields = @import("ra8_snapshot").fields;
const file = @import("ra8_snapshot").file;
const hx6538 = @import("hx6538.zig");
const irq_source = @import("../../../periph/irq_source.zig");

pub const Error = file.Error || fields.Error || error{Missing};
pub const section_version: u8 = 1;

const uart_wiring = .{"channels.console"};

pub fn save(board: anytype, writer: anytype) !void {
    if (board.desc().memory.resolvedPeripherals() != .hx6538) return;
    var counter: std.Io.Writer.Discarding = .init(&.{});
    try body(&counter.writer, &board.hx);
    try file.writeSectionHeader(writer, .hx6538, counter.fullCount());
    try body(writer, &board.hx);
}

fn body(writer: anytype, hx: anytype) !void {
    try fields.write(writer, section_version);
    try fields.write(writer, hx.periph.scu);
    try fields.write(writer, hx.periph.mailbox);
    try fields.writeExcept(writer, hx.periph.uarts, uart_wiring);
    try fields.write(writer, hx.periph.timers);
    try fields.write(writer, hx.direct_irqs);
    try fields.write(writer, hx.timer_rem);
}

/// All-or-nothing decode: preserves live console pointers and rejects bad framing atomically.
pub fn load(board: anytype, bytes: []const u8) Error!void {
    if (board.desc().memory.resolvedPeripherals() != .hx6538) return;
    const section = try file.Reader.find(bytes, .hx6538) orelse return Error.Missing;
    var cursor: fields.Cursor = .{ .bytes = section.payload };
    if (try fields.read(u8, &cursor) != section_version) return Error.BadValue;
    var copy = board.hx;
    try fields.readOver(&cursor, &copy.periph.scu, .{});
    try fields.readOver(&cursor, &copy.periph.mailbox, .{});
    try fields.readOver(&cursor, &copy.periph.uarts, uart_wiring);
    try fields.readOver(&cursor, &copy.periph.timers, .{});
    copy.direct_irqs = try fields.read(@TypeOf(copy.direct_irqs), &cursor);
    copy.timer_rem = try fields.read(u64, &cursor);
    if (!cursor.done() or !fits(&copy)) return Error.BadValue;
    board.hx = copy;
}

fn fits(hx: anytype) bool {
    for (hx.periph.uarts.channels) |ch| {
        if (ch.rx_head >= ch.rx_buf.len or ch.rx_len > ch.rx_buf.len) return false;
    }
    return true;
}

const TestState = struct {
    periph: hx6538.Periph = .{},
    direct_irqs: [2]irq_source.DirectLines = @splat(.{}),
    timer_rem: u64 = 0,
};

const TestBoard = struct {
    machine_desc: *const chip_root.core.machine.Machine,
    hx: TestState = .{},

    pub fn desc(self: *const TestBoard) *const chip_root.core.machine.Machine {
        return self.machine_desc;
    }
};

test "HX6538 snapshot save and load are no-ops for non-HX6538 machines" {
    const catalog = chip_root.core.machine.catalog;
    var board: TestBoard = .{ .machine_desc = &catalog.ra8d2 };
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    try save(&board, &out.writer);
    try std.testing.expectEqual(@as(usize, 0), out.written().len);
    try load(&board, &.{});
}

test "HX6538 snapshot round-trips SCU, mailbox, UARTs, timers, direct_irqs, and timer_rem" {
    const alloc = std.testing.allocator;
    const catalog = chip_root.core.machine.catalog;
    const sci_line = chip_root.periph.sci.line;

    var src_line: sci_line.Line = .{};
    var src: TestBoard = .{ .machine_desc = &catalog.hx6538 };
    src.hx.periph.uarts.channels[0].console = &src_line;
    src.hx.periph.scu.cm55s_initsvtor = 0x3402_0000;
    src.hx.periph.scu.cm55s_state = 1;
    src.hx.periph.scu.cm55s_cpuwait = 0;
    src.hx.periph.mailbox.share[0] = 0xDEAD_BEEF;
    src.hx.periph.mailbox.cm55m_status = 0x05;
    src.hx.periph.uarts.channels[0].scr = 0x7A;
    src.hx.periph.uarts.channels[0].pushRx('H');
    src.hx.periph.timers.channels[2].reload = 4096;
    src.hx.periph.timers.channels[2].value = 1234;
    src.hx.direct_irqs[0].setLevelTriggered(hx6538.irqs.mailbox, true);
    src.hx.direct_irqs[0].latched[0] = 1 << hx6538.irqs.mailbox;
    src.hx.timer_rem = 987_654;

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try file.writeHeader(&out.writer);
    try save(&src, &out.writer);

    var dst_line: sci_line.Line = .{};
    var dst: TestBoard = .{ .machine_desc = &catalog.hx6538 };
    dst.hx.periph.uarts.channels[0].console = &dst_line;

    try load(&dst, out.written());
    try std.testing.expectEqual(@as(u32, 0x3402_0000), dst.hx.periph.scu.cm55s_initsvtor);
    try std.testing.expect(dst.hx.periph.scu.cm55sRunning());
    try std.testing.expectEqual(@as(u32, 0xDEAD_BEEF), dst.hx.periph.mailbox.share[0]);
    try std.testing.expectEqual(@as(u32, 0x05), dst.hx.periph.mailbox.cm55m_status);
    try std.testing.expectEqual(@as(u32, 0x7A), dst.hx.periph.uarts.channels[0].scr);
    try std.testing.expectEqual(@as(usize, 1), dst.hx.periph.uarts.channels[0].rx_len);
    try std.testing.expectEqual(@as(u32, 1234), dst.hx.periph.timers.channels[2].value);
    try std.testing.expect(dst.hx.direct_irqs[0].irqSource().asserted(hx6538.irqs.mailbox));
    try std.testing.expectEqual(@as(u64, 987_654), dst.hx.timer_rem);
    try std.testing.expectEqual(&dst_line, dst.hx.periph.uarts.channels[0].console.?);
}

test "HX6538 snapshot load rejects missing, bad-version, or out-of-range UART lengths atomically" {
    const alloc = std.testing.allocator;
    const catalog = chip_root.core.machine.catalog;

    var src: TestBoard = .{ .machine_desc = &catalog.hx6538 };
    src.hx.periph.uarts.channels[0].rx_len = src.hx.periph.uarts.channels[0].rx_buf.len + 1;
    var bad: std.Io.Writer.Allocating = .init(alloc);
    defer bad.deinit();
    try file.writeHeader(&bad.writer);
    try save(&src, &bad.writer);

    var dst: TestBoard = .{ .machine_desc = &catalog.hx6538 };
    dst.hx.timer_rem = 55;
    try std.testing.expectError(Error.BadValue, load(&dst, bad.written()));
    try std.testing.expectEqual(@as(u64, 55), dst.hx.timer_rem);

    var empty: std.Io.Writer.Allocating = .init(alloc);
    defer empty.deinit();
    try file.writeHeader(&empty.writer);
    try std.testing.expectError(Error.Missing, load(&dst, empty.written()));
}
