//! Regression and deterministic PRNG fuzz tests for board, session, and chip
//! loader/codec hardening across snapshot/wired, image/pages, dwarf/line,
//! history/{usbip_traffic,frame_types}, widget_tree, lab/sigrok, and npu/vela.
const std = @import("std");

const ra8 = @import("ra8");

const Board = ra8.board.board.Board;
const elf = ra8.board.image.elf;
const file = ra8.snapshot.file;
const frame_types = ra8.session.history_frame_types;
const fwapp = ra8.board.image.fwapp;
const history_c6 = ra8.session.history_c6_landing;
const history_format = ra8.session.history_format;
const history_root = ra8.session.history_root;
const label_codec = ra8.session.label_codec;
const line = ra8.session.dwarf.line;
const logic = ra8.session.lab.logic;
const mram_persist = ra8.chip.periph.mram.persist;
const pages = ra8.board.image.pages;
const profile = ra8.board.profile;
const sigrok = ra8.session.lab.sigrok;
const usbip = ra8.session.history_usbip_traffic;
const vela = ra8.chip.periph.npu.vela;
const widget_tree = ra8.session.widget_tree;
const wired = ra8.board.snapshot.wired;

const bus = ra8.chip.core.cpu.bus;
const Cpu = ra8.chip.core.cpu.cpu.Cpu;

const MockCoreMem = struct {
    header: [16]u8,

    fn view(self: *MockCoreMem) bus.Bus {
        return .{ .ctx = self, .vtable = &.{ .read = readFn, .write = writeFn } };
    }

    fn readFn(ctx: *anyopaque, addr: u32, out: []u8) bus.Error!void {
        const self: *const MockCoreMem = @ptrCast(@alignCast(ctx));
        if (addr == 0xFFFF_FFF0 and out.len == self.header.len) {
            @memcpy(out, &self.header);
            return;
        }
        return bus.Error.Unmapped;
    }

    fn writeFn(_: *anyopaque, _: u32, _: []const u8) bus.Error!void {
        return bus.Error.Unmapped;
    }
};

test "board_chip_fuzz wired snapshot rejects out-of-range modem.len and ipc FIFO indices" {
    const gpa = std.testing.allocator;
    var guard = @FieldType(Board, "protection").init();
    const Stand = struct {
        capture: @FieldType(Board, "capture"),
        mailbox: @FieldType(Board, "mailbox"),
        modem: @FieldType(Board, "modem"),
        trace: @FieldType(Board, "trace"),
        domains: @FieldType(Board, "domains"),

        fn initStand(p: *@TypeOf(guard)) @This() {
            var s: @This() = .{
                .capture = @FieldType(Board, "capture").init(),
                .mailbox = @FieldType(Board, "mailbox").init(),
                .modem = .{},
                .trace = .{},
                .domains = @FieldType(Board, "domains").init(p),
            };
            s.mailbox.attrib.protection = p;
            return s;
        }
    };

    // Out-of-range modem.len (> 64) must fail closed and leave destination untouched.
    var bad_modem = Stand.initStand(&guard);
    bad_modem.modem.len = 65;
    var buf: std.Io.Writer.Allocating = .init(gpa);
    defer buf.deinit();
    try file.writeHeader(&buf.writer);
    try wired.save(&bad_modem, &buf.writer);

    var dest = Stand.initStand(&guard);
    dest.modem.answered = 7;
    try std.testing.expectError(error.BadValue, wired.load(&dest, buf.written()));
    try std.testing.expectEqual(@as(u32, 7), dest.modem.answered);
    try std.testing.expectEqual(@as(usize, 0), dest.modem.len);

    // Out-of-range IPC channel rd (>= 4) and count (> 4) must fail closed.
    var bad_ipc = Stand.initStand(&guard);
    bad_ipc.mailbox.channels[0].rd = 4;
    buf.clearRetainingCapacity();
    try file.writeHeader(&buf.writer);
    try wired.save(&bad_ipc, &buf.writer);
    try std.testing.expectError(error.BadValue, wired.load(&dest, buf.written()));

    bad_ipc.mailbox.channels[0].rd = 0;
    bad_ipc.mailbox.channels[0].count = 5;
    buf.clearRetainingCapacity();
    try file.writeHeader(&buf.writer);
    try wired.save(&bad_ipc, &buf.writer);
    try std.testing.expectError(error.BadValue, wired.load(&dest, buf.written()));
}

test "board_chip_fuzz pages.Set.add and dwarf/line handle overflow and v5 empty-format DoS" {
    // 1. pages.Set.add with huge u64 span saturates cleanly instead of panicking.
    var set: pages.Set = .{};
    try set.add(0xFFFF_F000, std.math.maxInt(u64));
    try std.testing.expectEqual(@as(usize, 1), set.items().len);
    try std.testing.expectEqual(@as(u32, 0xFFFF_F000), set.items()[0].base);

    // 2. DWARF v5 .debug_line with directory_formats.count == 0 and directory_count == maxInt(u64)
    // must return error.Unsupported immediately instead of looping 2^64 times.
    var line_sec: [128]u8 = @splat(0);
    var p: usize = 4;
    std.mem.writeInt(u16, line_sec[p..][0..2], 5, .little); // version 5
    p += 2;
    line_sec[p] = 4; // address_size
    line_sec[p + 1] = 0; // segment_selector_size
    p += 2;
    const hdr_len_at = p;
    p += 4;
    const hdr_start = p;
    line_sec[p] = 1; // min_instruction_length
    line_sec[p + 1] = 1; // max_ops_per_instruction
    line_sec[p + 2] = 1; // default_is_stmt
    line_sec[p + 3] = 0; // line_base
    line_sec[p + 4] = 1; // line_range
    line_sec[p + 5] = 1; // opcode_base (0 standard opcodes)
    p += 6;
    line_sec[p] = 0; // directory_entry_format_count = 0
    p += 1;
    // directory_count = maxInt(u64) as 10-byte ULEB128
    for (0..9) |_| {
        line_sec[p] = 0xFF;
        p += 1;
    }
    line_sec[p] = 0x01;
    p += 1;
    const hdr_len: u32 = @intCast(p - hdr_start);
    std.mem.writeInt(u32, line_sec[hdr_len_at..][0..4], hdr_len, .little);
    // Program: emit row at 0x1000, then row at 0x1010 covering 0x1004 so fileV5 is invoked.
    line_sec[p] = 0x00;
    line_sec[p + 1] = 5;
    line_sec[p + 2] = 0x02; // DW_LNE_set_address = 0x1000
    std.mem.writeInt(u32, line_sec[p + 3 ..][0..4], 0x1000, .little);
    p += 7;
    line_sec[p] = 0x01; // special opcode -> emit row (addr=0x1000)
    line_sec[p + 1] = 0x00;
    line_sec[p + 2] = 5;
    line_sec[p + 3] = 0x02; // DW_LNE_set_address = 0x1010
    std.mem.writeInt(u32, line_sec[p + 4 ..][0..4], 0x1010, .little);
    p += 8;
    line_sec[p] = 0x01; // special opcode -> emit row (addr=0x1010)
    p += 1;
    std.mem.writeInt(u32, line_sec[0..4], @intCast(p - 4), .little);
    try std.testing.expectError(error.Unsupported, line.lookup(.{ .line = line_sec[0..p] }, 0x1004));
}

test "board_chip_fuzz usbip, frame_types, widget_tree, sigrok, and vela arithmetic guards" {
    const gpa = std.testing.allocator;

    // 1. usbip_traffic oversized u32 data_len -> Truncated without 32-bit wrap
    var usb_bad: [16]u8 = @splat(0);
    std.mem.writeInt(u32, usb_bad[4..8], std.math.maxInt(u32), .little);
    try std.testing.expectError(error.Truncated, usbip.decode(&usb_bad));

    // 2. FrameRecord oversized compressed_len -> Truncated without wrap
    var fr_buf: [frame_types.header_len]u8 = undefined;
    const hdr: frame_types.FrameHeader = .{
        .kind = .keyframe,
        .position = .{},
        .virtual_ns = 0,
        .width = 1,
        .height = 1,
        .rect = .{},
        .uncompressed_len = 1,
        .compressed_len = std.math.maxInt(u32),
        .crc32c = 0,
    };
    hdr.encode(&fr_buf);
    try std.testing.expectError(error.Truncated, frame_types.FrameRecord.decode(gpa, &fr_buf));

    // 3. widget_tree.read near maxInt(u32) -> InvalidWidgetTree without u32 overflow panic
    var mock = MockCoreMem{ .header = @splat(0) };
    std.mem.writeInt(u32, mock.header[0..4], widget_tree.magic, .little);
    std.mem.writeInt(u16, mock.header[4..6], 2, .little);
    std.mem.writeInt(u16, mock.header[6..8], 1, .little);
    var cpu: Cpu = .{ .bus = mock.view() };
    const view: ra8.session.core_view.View = .{ .zig = .{ .cpu = &cpu } };
    try std.testing.expectError(error.InvalidWidgetTree, widget_tree.read(view, 0xFFFF_FFF0, gpa));

    // 4. sigrok.write with last_ts_ns == maxInt(u64) & 1 GHz rate saturates without panic
    var rec: logic.LogicRecorder = .{};
    defer rec.deinit(gpa);
    _ = try rec.addChannel("P0", .spi, 1, 0);
    rec.last_ts_ns = std.math.maxInt(u64);
    var sr_out: std.Io.Writer.Allocating = .init(gpa);
    defer sr_out.deinit();
    try sigrok.write(&sr_out.writer, gpa, &rec, .{ .sample_rate_hz = 1_000_000_000, .max_samples = 4 });
    try std.testing.expect(sr_out.written().len > 22);

    // 6. Vela bias.at huge channel -> null (no usize mul overflow panic)
    const ten_bytes: [10]u8 = @splat(0);
    try std.testing.expect(vela.bias.at(&ten_bytes, std.math.maxInt(usize)) == null);

    // 7. Vela addr.address huge tiles/stride -> saturates cleanly to maxInt(u64)
    const fmt = vela.addr.Format{ .signed = true, .size = 4, .layout = .nhwc };
    const map = vela.fm.Map{ .width0_m1 = 7, .height0_m1 = 7, .height1_m1 = 7, .depth_m1 = 15 };
    const stride = vela.quant.Stride{ .x = std.math.maxInt(u32), .y = std.math.maxInt(u32), .c = 1 };
    const tiles = [4]u64{ std.math.maxInt(u64) - 4, 0, 0, 0 };
    try std.testing.expectEqual(std.math.maxInt(u64), vela.addr.address(tiles, map, stride, fmt, 2, 2, 2));

    // 8. Vela hook.Counters wraps cleanly at maxInt(u32)
    const cnt: vela.hook.Counters = .{
        .jobs = std.math.maxInt(u32),
        .unmodelled = std.math.maxInt(u32),
        .malformed = 2,
        .refused = 3,
    };
    try std.testing.expectEqual(@as(u32, 4), cnt.faults());
    try std.testing.expectEqual(@as(u32, 3), cnt.kicks());
}

fn fuzzBoardAndChip(gpa: std.mem.Allocator, slice: []const u8, words: []const u32, rng: std.Random, rej: *usize) void {
    if (elf.Image.init(slice)) |img| {
        _ = img.vectorBase();
        _ = line.ofImage(img);
    } else |_| {
        rej.* += 1;
    }
    if (fwapp.parse(slice)) |_| {} else |_| {
        rej.* += 1;
    }
    if (profile.parse(slice)) |_| {} else |_| {
        rej.* += 1;
    }
    if (mram_persist.decode(gpa, slice)) |dec| {
        var owned = dec;
        owned.deinit();
    } else |_| {
        rej.* += 1;
    }
    if (vela.walk(words)) |_| {} else |_| {
        rej.* += 1;
    }
    if (vela.weights.decode(gpa, slice[0..@min(slice.len, 48)])) |w| {
        gpa.free(w);
    } else |_| {
        rej.* += 1;
    }
    _ = vela.bias.at(slice, rng.int(usize));
}

fn fuzzSessionCodecs(gpa: std.mem.Allocator, slice: []const u8, rng: std.Random, rej: *usize) void {
    if (line.lookup(.{ .line = slice }, rng.int(u32))) |_| {} else |_| {
        rej.* += 1;
    }
    if (usbip.decode(slice)) |_| {} else |_| {
        rej.* += 1;
    }
    if (frame_types.FrameRecord.decode(gpa, slice)) |rec| {
        var owned = rec;
        owned.deinit(gpa);
    } else |_| {
        rej.* += 1;
    }
    if (history_c6.decode(slice)) |_| {} else |_| {
        rej.* += 1;
    }
    if (history_format.decode(slice)) |_| {} else |_| {
        rej.* += 1;
    }
    if (history_root.decode(slice)) |_| {} else |_| {
        rej.* += 1;
    }
    if (label_codec.decode(slice)) |_| {} else |_| {
        rej.* += 1;
    }
}

test "board_chip_fuzz deterministic 256-case PRNG fuzz across board, session, and chip codecs" {
    const gpa = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0xB0AD_C41D_F022_5EED);
    const rng = prng.random();
    var buf: [192]u8 = undefined;
    var words: [48]u32 = undefined;
    var rejected: usize = 0;

    for (0..256) |_| {
        const len = rng.uintAtMost(usize, buf.len);
        rng.bytes(buf[0..len]);
        const slice = buf[0..len];
        const wcount = len / 4;
        for (0..wcount) |i| {
            words[i] = std.mem.readInt(u32, slice[i * 4 ..][0..4], .little);
        }
        fuzzBoardAndChip(gpa, slice, words[0..wcount], rng, &rejected);
        fuzzSessionCodecs(gpa, slice, rng, &rejected);
    }
    try std.testing.expect(rejected > 0);
}
