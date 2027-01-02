//! Multi-MCU SEGGER RTT end-to-end board integration tests:
//! - Automatic control-block discovery from `Machine.memory` RAM windows across
//!   `RA8D2`, `RA8P1`, `RA8E1`, `RA4T1`, and `HX6538` (including `DTCM` and
//!   `HX6538` SRAM0..2 without scanning unmapped holes).
//! - Multi-channel up-buffers (`aUp[0..N]`) and down-buffers (`aDown[0..N]`).
//! - Web `SerialRing` multi-channel capture and CLI JSON/text RTT reports.
const std = @import("std");
const cli_app = @import("cli_app");
const ra8 = @import("ra8");

const Board = ra8.board.board.Board;
const catalog = ra8.chip.core.machine.catalog;
const cpu0_store = ra8.board.cpu0_store;
const Guest = ra8.chip.core.cpu.memory.guest.Guest;
const Machine = ra8.chip.core.machine.Machine;
const rtt_block = ra8.chip.periph.rtt.block;
const SerialRing = ra8.web.serial_tap.SerialRing;
const Store = ra8.chip.core.cpu.memory.store.Store;
const wiring = ra8.board.wiring;

const Rig = struct {
    cpu0: cpu0_store.Cpu0 = .{},
    board: *Board,

    fn create(machine: *const Machine) !*Rig {
        const rig = try std.testing.allocator.create(Rig);
        errdefer std.testing.allocator.destroy(rig);
        const board = try std.testing.allocator.create(Board);
        errdefer std.testing.allocator.destroy(board);
        board.* = Board.init(std.testing.allocator);
        errdefer board.deinit();
        board.machine = machine;
        rig.* = .{ .board = board };
        rig.cpu0.store = try Store.initFor(null, machine.memory);
        errdefer rig.cpu0.close();
        try wiring.attachBlocks(rig.board, rig.cpu0.own());
        try wiring.primeWindows(rig.board, rig.cpu0.own(), wiring.cpu0Windows(rig.board));
        return rig;
    }

    fn destroy(self: *Rig) void {
        self.board.deinit();
        std.testing.allocator.destroy(self.board);
        self.cpu0.close();
        std.testing.allocator.destroy(self);
    }

    fn guest(self: *Rig) Guest {
        return self.cpu0.own();
    }
};

fn writeHeader(guest: Guest, cb: u32, max_up: u32, max_down: u32) !void {
    try guest.write(cb, &rtt_block.id);
    try guest.write(cb + @as(u32, rtt_block.id.len), &@as([6]u8, @splat(0)));
    try guest.writeWord(cb + rtt_block.layout.max_up, max_up);
    try guest.writeWord(cb + rtt_block.layout.max_down, max_down);
}

fn writeUpDesc(guest: Guest, cb: u32, ch: u32, buf: u32, size: u32) !void {
    const desc = cb + rtt_block.layout.upOffset(ch);
    try guest.writeWord(desc + rtt_block.layout.desc_name, 0);
    try guest.writeWord(desc + rtt_block.layout.desc_buf, buf);
    try guest.writeWord(desc + rtt_block.layout.desc_size, size);
    try guest.writeWord(desc + rtt_block.layout.desc_write, 0);
    try guest.writeWord(desc + rtt_block.layout.desc_read, 0);
    try guest.writeWord(desc + rtt_block.layout.desc_flags, 0);
}

fn writeDownDesc(guest: Guest, cb: u32, max_up: u32, ch: u32, buf: u32, size: u32) !void {
    const desc = cb + rtt_block.layout.downOffset(max_up, ch);
    try guest.writeWord(desc + rtt_block.layout.desc_name, 0);
    try guest.writeWord(desc + rtt_block.layout.desc_buf, buf);
    try guest.writeWord(desc + rtt_block.layout.desc_size, size);
    try guest.writeWord(desc + rtt_block.layout.desc_write, 0);
    try guest.writeWord(desc + rtt_block.layout.desc_read, 0);
    try guest.writeWord(desc + rtt_block.layout.desc_flags, 0);
}

fn publishUp(guest: Guest, cb: u32, ch: u32, buf: u32, size: u32, text: []const u8) !void {
    const desc = cb + rtt_block.layout.upOffset(ch);
    const wr = try guest.readWord(desc + rtt_block.layout.desc_write);
    for (text, 0..) |b, idx| {
        const at = buf + @as(u32, @intCast((wr + idx) % size));
        try guest.write(at, &.{b});
    }
    try guest.writeWord(desc + rtt_block.layout.desc_write, @intCast((wr + text.len) % size));
}

fn readDown(guest: Guest, cb: u32, max_up: u32, ch: u32, into: []u8) !usize {
    const desc = cb + rtt_block.layout.downOffset(max_up, ch);
    const buf = try guest.readWord(desc + rtt_block.layout.desc_buf);
    const size = try guest.readWord(desc + rtt_block.layout.desc_size);
    const wr = try guest.readWord(desc + rtt_block.layout.desc_write);
    var rd = try guest.readWord(desc + rtt_block.layout.desc_read);
    var got: usize = 0;
    while (rd != wr and got < into.len) {
        var one: [1]u8 = undefined;
        try guest.read(buf + rd, &one);
        into[got] = one[0];
        got += 1;
        rd = (rd + 1) % size;
    }
    try guest.writeWord(desc + rtt_block.layout.desc_read, rd);
    return got;
}

test "RTT automatically discovers control blocks and exchanges up/down data across RA8D2, RA8P1, RA8E1, RA4T1, and HX6538" {
    const Case = struct {
        machine: *const Machine,
        cb: u32,
        up0: u32,
        up1: u32,
        down0: u32,
        banner: []const u8,
        aux: []const u8,
        cmd: []const u8,
    };
    const cases = [_]Case{
        .{
            .machine = &catalog.ra8d2,
            .cb = 0x2000_0200, // DTCM on RA8D2
            .up0 = 0x2200_1000,
            .up1 = 0x2200_1100,
            .down0 = 0x2000_0600,
            .banner = "ra8d2-dtcm",
            .aux = "d2-ch1",
            .cmd = "ping-d2\n",
        },
        .{
            .machine = &catalog.ra8p1,
            .cb = 0x2000_0300, // DTCM on RA8P1
            .up0 = 0x2200_2000,
            .up1 = 0x2200_2100,
            .down0 = 0x2200_2200,
            .banner = "ra8p1-dtcm",
            .aux = "p1-ch1",
            .cmd = "ping-p1\n",
        },
        .{
            .machine = &catalog.ra8e1,
            .cb = 0x2206_0400, // RA8E1 SRAM1 starts at 0x2206_0000
            .up0 = 0x2206_0800,
            .up1 = 0x2000_0400, // RA8E1 DTCM
            .down0 = 0x2206_0900,
            .banner = "ra8e1-sram1",
            .aux = "e1-dtcm",
            .cmd = "ping-e1\n",
        },
        .{
            .machine = &catalog.ra4t1,
            .cb = 0x2000_0400, // RA4T1 SRAM0 at 0x2000_0000
            .up0 = 0x2000_0600,
            .up1 = 0x2000_0700,
            .down0 = 0x2000_0800,
            .banner = "ra4t1-sram0",
            .aux = "t1-ch1",
            .cmd = "ping-t1\n",
        },
        .{
            .machine = &catalog.hx6538,
            .cb = 0x2410_0400, // HX6538 SRAM1
            .up0 = 0x2400_0800, // HX6538 SRAM0
            .up1 = 0x2600_0400, // HX6538 SRAM2
            .down0 = 0x2000_0800, // HX6538 DTCM
            .banner = "hx6538-sram1",
            .aux = "hx-sram2",
            .cmd = "ping-hx\n",
        },
    };

    for (cases) |c| {
        const rig = try Rig.create(c.machine);
        defer rig.destroy();
        const g = rig.guest();

        try writeHeader(g, c.cb, 2, 1);
        try writeUpDesc(g, c.cb, 0, c.up0, 64);
        try writeUpDesc(g, c.cb, 1, c.up1, 64);
        try writeDownDesc(g, c.cb, 2, 0, c.down0, 64);
        try publishUp(g, c.cb, 0, c.up0, 64, c.banner);
        try publishUp(g, c.cb, 0, c.up0, 64, "\n");
        try publishUp(g, c.cb, 1, c.up1, 64, c.aux);
        try publishUp(g, c.cb, 1, c.up1, 64, "\n");

        // Do NOT set rig.board.trace.found manually; board.tick must discover it.
        try rig.board.tick(g, 100);
        try std.testing.expectEqual(@as(?u32, c.cb), rig.board.trace.found);
        try std.testing.expectEqualStrings(c.banner, rig.board.trace.channelLine(0).?.slice());
        try std.testing.expectEqualStrings(c.aux, rig.board.trace.channelLine(1).?.slice());

        // Push host-to-target input via down-buffer 0 and verify target receives it.
        try std.testing.expectEqual(c.cmd.len, rig.board.trace.pushDown(0, c.cmd));
        var got: [32]u8 = undefined;
        const n = try readDown(g, c.cb, 2, 0, &got);
        try std.testing.expectEqualStrings(c.cmd, got[0..n]);
    }
}

test "RA8E1 and RA4T1 reject RTT rings outside their active machine RAM bounds" {
    // RA8E1 must reject rings in unmapped 0x2200_0000..0x2205_FFFF.
    {
        const rig = try Rig.create(&catalog.ra8e1);
        defer rig.destroy();
        const g = rig.guest();
        try writeHeader(g, 0x2206_0400, 1, 0);
        try writeUpDesc(g, 0x2206_0400, 0, 0x2200_1000, 64);
        try rig.board.tick(g, 100);
        try std.testing.expectEqual(@as(?u32, null), rig.board.trace.found);
        try std.testing.expectEqual(@as(u32, 1), rig.board.trace.off_ram);
    }
    // RA4T1 must reject rings beyond its 40 KiB SRAM0 (0x2000_A000).
    {
        const rig = try Rig.create(&catalog.ra4t1);
        defer rig.destroy();
        const g = rig.guest();
        try writeHeader(g, 0x2000_0200, 1, 0);
        try writeUpDesc(g, 0x2000_0200, 0, 0x2000_A000, 64);
        try rig.board.tick(g, 100);
        try std.testing.expectEqual(@as(?u32, null), rig.board.trace.found);
        try std.testing.expectEqual(@as(u32, 1), rig.board.trace.off_ram);
    }
}

test "web SerialRing and CLI JSON/text reports surface multi-channel RTT up/down metrics" {
    const rig = try Rig.create(&catalog.ra4t1);
    defer rig.destroy();
    const g = rig.guest();

    const cb: u32 = 0x2000_0400;
    const up0: u32 = 0x2000_0600;
    const up2: u32 = 0x2000_0700;
    const down0: u32 = 0x2000_0800;
    try writeHeader(g, cb, 3, 1);
    try writeUpDesc(g, cb, 0, up0, 64);
    try writeUpDesc(g, cb, 1, 0, 0);
    try writeUpDesc(g, cb, 2, up2, 64);
    try writeDownDesc(g, cb, 3, 0, down0, 64);
    try publishUp(g, cb, 0, up0, 64, "console0\n");
    try publishUp(g, cb, 2, up2, 64, "telemetry2\n");

    try rig.board.tick(g, 100);
    _ = rig.board.trace.pushDown(0, "help\n");

    // Web SerialRing captures both channel 0 and channel 2 under source "rtt".
    var ring: SerialRing = .{};
    ring.syncBoard(rig.board, null);
    var web_json: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer web_json.deinit();
    try ring.writeSinceJson(0, .rtt, &web_json.writer);
    try std.testing.expect(std.mem.indexOf(u8, web_json.written(), "console0") != null);
    try std.testing.expect(std.mem.indexOf(u8, web_json.written(), "telemetry2") != null);
    try std.testing.expect(std.mem.indexOf(u8, web_json.written(), "\"sci\":2") != null);

    // CLI JSON report carries down_written, channel counts, and active channels array.
    var cli_json: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer cli_json.deinit();
    try cli_app.report.json.run.document(&cli_json.writer, rig.board, .{ .engine = "zig", .elapsed = 1 });
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, cli_json.written(), .{});
    defer parsed.deinit();
    const rtt_obj = parsed.value.object.get("serial").?.object.get("rtt").?.object;
    try std.testing.expectEqual(@as(i64, cb), rtt_obj.get("control_block").?.integer);
    try std.testing.expectEqual(@as(i64, 5), rtt_obj.get("down_written").?.integer);
    try std.testing.expectEqual(@as(i64, 3), rtt_obj.get("up_channels").?.integer);
    try std.testing.expectEqual(@as(i64, 1), rtt_obj.get("down_channels").?.integer);
    try std.testing.expectEqual(@as(usize, 2), rtt_obj.get("channels").?.array.items.len);

    // CLI text report prints both down-buffer traffic and channel 2 summary.
    var cli_txt: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer cli_txt.deinit();
    try cli_app.report.blocks(rig.board, &cli_txt.writer, .{});
    try std.testing.expect(std.mem.indexOf(u8, cli_txt.written(), "5 byte(s) written to down-buffer(s)") != null);
    try std.testing.expect(std.mem.indexOf(u8, cli_txt.written(), "SEGGER RTT ch2:") != null);
}
