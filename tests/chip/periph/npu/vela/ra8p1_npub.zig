//! End-to-end tests running NPU1 `.npub` blobs from external OSPI flash on
//! `--part ra8p1` through the Ethos-U55 MMIO registers, verifying bit-exact
//! outputs, NPU cycle accounting, JSON/text compute reports, and OSPI traffic.
const std = @import("std");
const ra8 = @import("ra8");
const cli_app = @import("cli_app");

const Board = ra8.board.board.Board;
const external = ra8.board.external.memory;
const backing = ra8.board.external.backing;
const wiring = ra8.board.wiring;
const catalog = ra8.chip.core.machine.catalog;
const memmap = ra8.chip.core.memmap;
const npu = ra8.chip.periph.npu;
const Store = ra8.chip.core.cpu.memory.store.Store;
const Guest = ra8.chip.core.cpu.memory.guest.Guest;

const ospi_base: u32 = external.Kind.ospi.base();
const sram_base: u32 = memmap.sram_base;
const npub_magic: u32 = 0x3155_504E;

const NpubHeader = struct {
    cmd_off: u32,
    cmd_bytes: u32,
    weight_off: u32,
    weight_size: u32,
    scratch_size: u32,
};

const RunMetrics = struct {
    cycles: u64,
    ops: u64,
    macs: u64,
    dma_moved: u64,
    ospi_bytes_read: u64,
    ospi_read_hwm: u64,
    ospi_ethos_stalls: u64,
};

fn parseNpub(blob: []const u8) !NpubHeader {
    if (blob.len < 64) return error.InvalidNpub;
    if (std.mem.readInt(u32, blob[0..4], .little) != npub_magic) return error.InvalidNpub;
    const rcount = std.mem.readInt(u32, blob[12..16], .little);
    if (rcount < 2 or blob.len < 32 + rcount * 16) return error.InvalidNpub;
    return .{
        .cmd_off = std.mem.readInt(u32, blob[16..20], .little),
        .cmd_bytes = std.mem.readInt(u32, blob[20..24], .little),
        .weight_size = std.mem.readInt(u32, blob[32 + 8 ..][0..4], .little),
        .weight_off = std.mem.readInt(u32, blob[32 + 12 ..][0..4], .little),
        .scratch_size = std.mem.readInt(u32, blob[32 + 16 + 8 ..][0..4], .little),
    };
}

fn poke(board: *Board, offset: u32, value: u32) void {
    board.npu.write(npu.win_base + offset, 4, value);
}

fn peek(board: *Board, offset: u32) u32 {
    return board.npu.read(npu.win_base + offset, 4);
}

fn verifyReport(gpa: std.mem.Allocator, board: *Board, guest: Guest, label: ?[]const u8) !void {
    var text_buf: std.Io.Writer.Allocating = .init(gpa);
    defer text_buf.deinit();
    try cli_app.report.compute.sections(board, &text_buf.writer);
    try std.testing.expect(std.mem.indexOf(u8, text_buf.written(), "Vela program(s) ran to STOP") != null);

    var json_buf: std.Io.Writer.Allocating = .init(gpa);
    defer json_buf.deinit();
    try cli_app.report.json.run.document(&json_buf.writer, board, .{
        .engine = "zig",
        .elapsed = @max(1, board.npu.vela.cycles),
        .elapsed_cycles = board.npu.vela.cycles,
        .external = guest,
    });
    const doc = try std.json.parseFromSlice(std.json.Value, gpa, json_buf.written(), .{});
    defer doc.deinit();
    const vela = doc.value.object.get("compute").?.object.get("vela").?.object;
    try std.testing.expectEqual(@as(i64, @intCast(board.npu.vela.cycles)), vela.get("cycles").?.integer);
    try std.testing.expectEqual(@as(i64, @intCast(board.npu.vela.ops)), vela.get("ops").?.integer);
    try std.testing.expectEqual(@as(i64, @intCast(board.npu.vela.macs)), vela.get("macs").?.integer);
    const ospi = doc.value.object.get("memory").?.object.get("external_regions").?.array.items[0].object;
    try std.testing.expect(ospi.get("bytes_read").?.integer > 0);
    if (label) |name| {
        if (try std.testing.environ.contains(gpa, "RA8_NPUB_DUMP_REPORT")) {
            std.debug.print(
                "[{s}] {s}[{s}] ospi_bytes_read={d} ospi_hwm={d} ethos_u55_stalls={d} avg_rd_bps={d}\n",
                .{
                    name,
                    text_buf.written(),
                    name,
                    ospi.get("bytes_read").?.integer,
                    ospi.get("read_high_water_bytes").?.integer,
                    ospi.get("stall_cycles").?.object.get("ethos_u55").?.integer,
                    ospi.get("average_read_bytes_per_second").?.integer,
                },
            );
        }
    }
}

fn runNpubOnRa8p1(
    gpa: std.mem.Allocator,
    label: ?[]const u8,
    blob: []const u8,
    input: []const u8,
    in_off: u32,
    out_off: u32,
    expected: []const u8,
) !RunMetrics {
    const hdr = try parseNpub(blob);
    var board = Board.init(gpa);
    defer board.deinit();
    board.machine = &catalog.ra8p1;
    const ospi_bytes: u32 = @max(4 * 1024 * 1024, @as(u32, @intCast((blob.len + 0xFFFF) & ~@as(usize, 0xFFFF))));
    try board.nor.resize(ospi_bytes);
    board.nor.rawWrite(0, blob);

    var cfg = external.Config{};
    cfg.ospi.size = ospi_bytes;
    board.external_memory = cfg;
    const layout = try external.Layout.init(cfg);
    var ext = try backing.Backing.init(layout, board.nor.window());
    defer ext.deinit();

    var store = try Store.initFor(null, catalog.ra8p1.memory);
    defer store.deinit();
    store.attachExternal(ext.port());
    const guest = Guest{ .store = &store };
    try wiring.attachBlocks(&board, guest);
    try wiring.primeWindows(&board, guest, wiring.cpu0Windows(&board));

    try guest.write(sram_base + in_off, input);
    poke(&board, npu.off.qbase, ospi_base + hdr.cmd_off);
    poke(&board, npu.off.qsize, hdr.cmd_bytes);
    poke(&board, npu.off.basep0, ospi_base + hdr.weight_off);
    poke(&board, npu.off.basep0 + npu.geometry.basep_stride, sram_base);
    poke(&board, npu.off.basep0 + 2 * npu.geometry.basep_stride, sram_base);
    poke(&board, npu.off.command, npu.field.cmd_run);

    const status = peek(&board, npu.off.status);
    try std.testing.expect(status & npu.field.status_cmd_end != 0);
    try std.testing.expect(status & npu.field.status_irq != 0);
    try std.testing.expectEqual(@as(u32, 1), board.npu.vela.jobs);
    try std.testing.expectEqual(@as(u32, 0), board.npu.vela.faults());

    const got = try gpa.alloc(u8, expected.len);
    defer gpa.free(got);
    try guest.read(sram_base + out_off, got);
    try std.testing.expectEqualSlices(u8, expected, got);
    try verifyReport(gpa, &board, guest, label);

    const ospi = ext.fabric.counters(.ospi, board.npu.vela.cycles);
    return .{
        .cycles = board.npu.vela.cycles,
        .ops = board.npu.vela.ops,
        .macs = board.npu.vela.macs,
        .dma_moved = board.npu.vela.moved,
        .ospi_bytes_read = ospi.bytes_read,
        .ospi_read_hwm = ospi.read_high_water_bytes,
        .ospi_ethos_stalls = ospi.ethos_u55_stall_cycles,
    };
}

test "ra8p1 runs an NPU1 blob from external OSPI flash with SHRAM LUT and tracks OSPI traffic" {
    const cmd_words = [_]u32{
        0x0000_0130, 0x0000_4030, 0x0000_0000,
        0x0103_0131, 0x0000_4031, 0x0000_B800,
        0x0000_4032, 0x0000_0100, 0x0000_0010,
        0x0000_0011, 0x0001_010F, 0x0000_4000,
        0x0000_0000, 0x0007_010A, 0x0000_010B,
        0x0000_010C, 0x0000_0104, 0x0000_4004,
        0x0000_0001, 0x0000_4005, 0x0000_0008,
        0x0000_4006, 0x0000_0001, 0x0001_0105,
        0x0000_0109, 0x0000_0107, 0x0001_011F,
        0x0000_4010, 0x0000_0040, 0x0007_011A,
        0x0000_011B, 0x0000_011C, 0x0007_0111,
        0x0000_0112, 0x0000_0113, 0x0000_4014,
        0x0000_0001, 0x0000_4015, 0x0000_0008,
        0x0000_4016, 0x0000_0001, 0x8101_0114,
        0x0000_0118, 0x0000_4024, 0x0000_0001,
        0x0000_0120, 0x0000_0121, 0x0000_0122,
        0x0010_0125, 0xFF80_0126, 0x007F_0127,
        0x0001_0005, 0xFFFF_0000,
    };
    const cmd_off: u32 = 32 + 2 * 16;
    const cmd_bytes: u32 = cmd_words.len * 4;
    const w_off: u32 = cmd_off + cmd_bytes;
    const total: u32 = w_off + 256;

    const blob = try std.testing.allocator.alloc(u8, total);
    defer std.testing.allocator.free(blob);
    @memset(blob, 0);
    std.mem.writeInt(u32, blob[0..4], npub_magic, .little);
    std.mem.writeInt(u32, blob[4..8], 1, .little);
    std.mem.writeInt(u32, blob[8..12], total, .little);
    std.mem.writeInt(u32, blob[12..16], 2, .little);
    std.mem.writeInt(u32, blob[16..20], cmd_off, .little);
    std.mem.writeInt(u32, blob[20..24], cmd_bytes, .little);
    std.mem.writeInt(u32, blob[24..28], 256, .little);
    std.mem.writeInt(u32, blob[32 + 4 ..][0..4], 1, .little);
    std.mem.writeInt(u32, blob[32 + 8 ..][0..4], 256, .little);
    std.mem.writeInt(u32, blob[32 + 12 ..][0..4], w_off, .little);
    std.mem.writeInt(u32, blob[48 + 8 ..][0..4], 256, .little);
    for (cmd_words, 0..) |w, i| std.mem.writeInt(u32, blob[cmd_off + i * 4 ..][0..4], w, .little);
    for (0..256) |i| {
        const x: i32 = @as(i32, @intCast(i)) - 128;
        blob[w_off + i] = @bitCast(@as(i8, @intCast(if (x < 0) 0 else x)));
    }

    const input = [_]i8{ -128, -42, -1, 0, 1, 17, 99, 127 };
    const want = [_]i8{ 0, 0, 0, 0, 1, 17, 99, 127 };
    const stats = try runNpubOnRa8p1(
        std.testing.allocator,
        null,
        blob,
        std.mem.sliceAsBytes(&input),
        0,
        0x40,
        std.mem.sliceAsBytes(&want),
    );
    try std.testing.expectEqual(@as(u64, 1), stats.ops);
    try std.testing.expectEqual(@as(u64, 256), stats.dma_moved);
    try std.testing.expect(stats.cycles >= 17);
    try std.testing.expect(stats.ospi_bytes_read >= cmd_bytes + 256);
    try std.testing.expect(stats.ospi_ethos_stalls > 0);
}

const committed_conv_npub = @embedFile("fixtures/conv3x3_relu.npub");
const committed_conv_in = @embedFile("fixtures/conv3x3_relu_in.i8");
const committed_conv_golden = @embedFile("fixtures/conv3x3_relu_golden.i8");

test "ra8p1 runs committed Conv2D 3x3 ReLU npub fixture from OSPI flash bit-exact" {
    const stats = try runNpubOnRa8p1(
        std.testing.allocator,
        "conv3x3_relu",
        committed_conv_npub,
        committed_conv_in,
        0xD0,
        0x0,
        committed_conv_golden,
    );
    try std.testing.expect(stats.ops > 0);
    try std.testing.expect(stats.cycles > 0);
    try std.testing.expect(stats.macs > 0);
    try std.testing.expect(stats.ospi_bytes_read > 0);
    try std.testing.expect(stats.ospi_ethos_stalls > 0);
}

fn readOptionalFile(gpa: std.mem.Allocator, dir_path: []const u8, name: []const u8) !?[]u8 {
    const full = try std.fs.path.join(gpa, &.{ dir_path, name });
    defer gpa.free(full);
    return std.Io.Dir.cwd().readFileAlloc(std.testing.io, full, gpa, .limited(16 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => err,
    };
}

test "ra8p1 runs optional staged detector and Korean recognizer npubs when RA8_NPUB_TEST_DIR is set" {
    var env_map = try std.testing.environ.createMap(std.testing.allocator);
    defer env_map.deinit();
    const dir = env_map.get("RA8_NPUB_TEST_DIR") orelse return;
    const cases = [_]struct {
        name: []const u8,
        npub: []const u8,
        input: []const u8,
        golden: []const u8,
        in_off: u32,
        out_off: u32,
    }{
        .{
            .name = "det",
            .npub = "ra8_translate_det.npub",
            .input = "det_in_256x256x3.i8",
            .golden = "det_tflm.i8",
            .in_off = 0,
            .out_off = 2736,
        },
        .{
            .name = "ko",
            .npub = "ra8_translate_ko.npub",
            .input = "ko_in_48x256x3.i8",
            .golden = "ko_tflm.i8",
            .in_off = 49504,
            .out_off = 3840,
        },
    };
    for (cases) |c| {
        const blob = (try readOptionalFile(std.testing.allocator, dir, c.npub)) orelse continue;
        defer std.testing.allocator.free(blob);
        const input = (try readOptionalFile(std.testing.allocator, dir, c.input)) orelse continue;
        defer std.testing.allocator.free(input);
        const golden = (try readOptionalFile(std.testing.allocator, dir, c.golden)) orelse continue;
        defer std.testing.allocator.free(golden);
        const stats = try runNpubOnRa8p1(std.testing.allocator, c.name, blob, input, c.in_off, c.out_off, golden);
        try std.testing.expect(stats.cycles > 0);
        try std.testing.expect(stats.macs > 0);
        try std.testing.expect(stats.ospi_bytes_read > 0);
        try std.testing.expect(stats.ospi_ethos_stalls > 0);
    }
}
