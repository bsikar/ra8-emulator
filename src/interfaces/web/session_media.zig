//! Board-neutral display, touch, audio, storage, LED/switch control, and idle
//! ELF helpers for `ra8.web.session` (RA8EMU-1607).
//!
//! Bridges BOTH built-in RA8 boards (GLCDC / IT8951 + GT911 + SW1/SW2 + LEDs +
//! SSIE + SDHI) AND any registered `BoardRegistry` `CustomPart` strictly
//! through the generic `CustomPart` vtable without downcasting.
const std = @import("std");

const Board = @import("ra8_board").board.Board;
const catalog = @import("ra8_chip").core.machine.catalog;
const cp = @import("ra8_board").custom_part;
const disk_card = @import("ra8_components").sd_card.disk_card;
const http = @import("http.zig");
const Machine = @import("ra8_chip").core.machine.Machine;
const png = @import("png.zig");
const switches = @import("ra8_board").switches;

pub const builtin_controls = [_]cp.ControlDescriptor{
    .{ .cmd = "sw1", .label = "SW1 Tap", .kind = .button, .group = "Switches", .default_arg = "press" },
    .{ .cmd = "sw2", .label = "SW2 Tap", .kind = .button, .group = "Switches", .default_arg = "press" },
    .{ .cmd = "sw1.hold", .label = "SW1 Hold", .kind = .toggle, .group = "Switches", .default_arg = "0" },
    .{ .cmd = "sw2.hold", .label = "SW2 Hold", .kind = .toggle, .group = "Switches", .default_arg = "0" },
};

pub const FrameSource = enum {
    custom_part,
    glcdc,
    it8951,
    blank,
};

pub const DisplayMeta = struct {
    source: FrameSource = .blank,
    width: u16 = 480,
    height: u16 = 272,
    kind: cp.PanelKind = .rgba8888,
    refresh_gen: u64 = 0,
    frontlight_cool: u16 = 0,
    frontlight_warm: u16 = 0,
    frontlight_enabled: bool = false,

    pub fn formatName(self: DisplayMeta) []const u8 {
        return @tagName(self.kind);
    }

    pub fn dims(self: DisplayMeta) http.PanelDims {
        return .{ .width = self.width, .height = self.height, .format = self.formatName() };
    }
};

pub fn inspectDisplay(board: *const Board) DisplayMeta {
    if (board.custom_part) |*mounted| {
        return inspectCustomDisplay(mounted);
    }
    const gw = board.display.panelWidth();
    const gh = board.display.panelHeight();
    if (gw > 0 and gh > 0) {
        return .{
            .source = .glcdc,
            .width = @intCast(@min(gw, std.math.maxInt(u16))),
            .height = @intCast(@min(gh, std.math.maxInt(u16))),
            .kind = .rgba8888,
            .refresh_gen = board.display.system.frames,
        };
    }
    const glass = board.panel.planes.glass;
    if (glass.width > 0 and glass.height > 0 and glass.pixels.len > 0) {
        return .{
            .source = .it8951,
            .width = glass.width,
            .height = glass.height,
            .kind = .epd_gray4,
            .refresh_gen = board.panel.refreshes,
        };
    }
    return .{};
}

fn inspectCustomDisplay(mounted: *const cp.Mounted) DisplayMeta {
    if (mounted.displaySnapshot()) |snap| {
        const gen = if (snap.refresh_gen != 0) snap.refresh_gen else @as(u64, snap.refreshes);
        const w = if (snap.width > 0) snap.width else if (mounted.spec.panel_dims) |d| d.width else 480;
        const h = if (snap.height > 0) snap.height else if (mounted.spec.panel_dims) |d| d.height else 272;
        return .{
            .source = .custom_part,
            .width = w,
            .height = h,
            .kind = snap.format,
            .refresh_gen = gen,
            .frontlight_cool = snap.frontlight.cool_level,
            .frontlight_warm = snap.frontlight.warm_level,
            .frontlight_enabled = snap.frontlight.enabled,
        };
    }
    if (mounted.spec.panel_dims) |d| {
        return .{
            .source = .custom_part,
            .width = d.width,
            .height = d.height,
            .kind = d.kind,
        };
    }
    return .{};
}

pub const CapturedFrame = struct {
    meta: DisplayMeta,
    bytes: []u8 = &.{},
    xrgb: []u32 = &.{},

    pub fn deinit(self: *CapturedFrame, allocator: std.mem.Allocator) void {
        if (self.bytes.len > 0) allocator.free(self.bytes);
        if (self.xrgb.len > 0) allocator.free(self.xrgb);
        self.* = .{ .meta = self.meta };
    }
};

pub fn captureRawFrame(allocator: std.mem.Allocator, board: *Board) !CapturedFrame {
    const meta = inspectDisplay(board);
    return switch (meta.source) {
        .custom_part => captureCustomPart(allocator, board, meta),
        .glcdc => captureGlcdc(allocator, board, meta),
        .it8951 => captureIt8951(allocator, board, meta),
        .blank => .{ .meta = meta },
    };
}

fn expectedRawBytes(meta: DisplayMeta) usize {
    const w: usize = meta.width;
    const h: usize = meta.height;
    return switch (meta.kind) {
        .epd_gray4 => png.gray4RowBytes(meta.width) * h,
        .rgb565 => w * h * 2,
        .rgba8888 => w * h * 4,
        .mono1, .custom => w * h,
    };
}

fn captureCustomPart(allocator: std.mem.Allocator, board: *Board, meta: DisplayMeta) !CapturedFrame {
    const need = expectedRawBytes(meta);
    const buf = try allocator.alloc(u8, need);
    errdefer allocator.free(buf);
    @memset(buf, 0xFF);
    if (board.custom_part) |*mounted| {
        _ = mounted.copyDisplayFrame(buf);
    }
    return .{ .meta = meta, .bytes = buf };
}

fn captureGlcdc(allocator: std.mem.Allocator, board: *Board, meta: DisplayMeta) !CapturedFrame {
    const count = @as(usize, meta.width) * @as(usize, meta.height);
    const pixels = try allocator.alloc(u32, count);
    errdefer allocator.free(pixels);
    @memset(pixels, 0);
    const prev = board.display.output.capture;
    board.display.output.capture = .{ .pixels = pixels, .width = meta.width, .height = meta.height };
    defer board.display.output.capture = prev;
    _ = board.display.scanOut();
    return .{ .meta = meta, .xrgb = pixels };
}

fn captureIt8951(allocator: std.mem.Allocator, board: *const Board, meta: DisplayMeta) !CapturedFrame {
    const glass = board.panel.planes.glass;
    const buf = try allocator.alloc(u8, glass.pixels.len);
    @memcpy(buf, glass.pixels);
    var adjusted = meta;
    adjusted.kind = .custom;
    return .{ .meta = adjusted, .bytes = buf };
}

pub fn encodeCapturedFrame(
    allocator: std.mem.Allocator,
    frame: *const CapturedFrame,
    compression: png.Compression,
) ![]u8 {
    if (frame.xrgb.len > 0) {
        return png.encodeXrgb8888PngAllocWithCompression(
            allocator,
            frame.meta.width,
            frame.meta.height,
            frame.xrgb,
            compression,
        );
    }
    if (frame.bytes.len == 0) {
        const blank = try allocator.alloc(u8, @as(usize, frame.meta.width) * @as(usize, frame.meta.height));
        defer allocator.free(blank);
        @memset(blank, 0x18);
        return png.encodeGray8PngAllocWithCompression(
            allocator,
            frame.meta.width,
            frame.meta.height,
            blank,
            compression,
        );
    }
    return switch (frame.meta.kind) {
        .epd_gray4 => png.encodeGray4PngAllocWithCompression(
            allocator,
            frame.meta.width,
            frame.meta.height,
            frame.bytes,
            compression,
        ),
        .rgb565 => png.encodeRgb565PngAllocWithCompression(
            allocator,
            frame.meta.width,
            frame.meta.height,
            frame.bytes,
            compression,
        ),
        .rgba8888 => png.encodeRgba8888PngAllocWithCompression(
            allocator,
            frame.meta.width,
            frame.meta.height,
            frame.bytes,
            compression,
        ),
        .mono1, .custom => png.encodeGray8PngAllocWithCompression(
            allocator,
            frame.meta.width,
            frame.meta.height,
            frame.bytes,
            compression,
        ),
    };
}

pub fn injectTouch(board: *Board, action: cp.TouchAction, x: u16, y: u16, pressure: u8) bool {
    if (board.custom_part) |*mounted| {
        return mounted.injectTouch(.{ .id = 0, .action = action, .x = x, .y = y, .pressure = pressure });
    }
    if (action == .up or action == .cancel) return true;
    board.wire.panel.queue(.{ .x = x, .y = y }) catch return false;
    return true;
}

pub fn touchPending(board: *const Board) bool {
    if (board.custom_part) |*mounted| {
        return mounted.touchPending();
    }
    return board.wire.panel.armed != null or board.wire.panel.queued_pos < board.wire.panel.queued_len;
}

pub fn controlsFor(board: *const Board) []const cp.ControlDescriptor {
    if (board.custom_part) |*mounted| {
        return mounted.spec.controls;
    }
    return &builtin_controls;
}

pub fn dispatchControl(board: *Board, cmd: []const u8, arg: []const u8, out_buf: []u8) ![]const u8 {
    if (board.custom_part) |*mounted| {
        return mounted.control(cmd, arg, out_buf);
    }
    return dispatchBuiltinControl(board, cmd, arg, out_buf);
}

fn dispatchBuiltinControl(board: *Board, cmd: []const u8, arg: []const u8, out_buf: []u8) ![]const u8 {
    const sw_idx: usize = if (std.mem.startsWith(u8, cmd, "sw1"))
        0
    else if (std.mem.startsWith(u8, cmd, "sw2"))
        1
    else
        return error.UnsupportedControl;
    const sw = switches.user[sw_idx];
    const pressed = std.mem.eql(u8, arg, "1") or std.mem.eql(u8, arg, "true") or
        std.mem.eql(u8, arg, "press") or std.mem.eql(u8, arg, "down");
    // Switches are active-low with board pull-ups.
    board.pins.setInput(sw.port, sw.pin, !pressed);
    return std.fmt.bufPrint(out_buf, "{s}={s}", .{ sw.name, if (pressed) "pressed" else "released" }) catch "ok";
}

pub fn storageStatus(board: *const Board, disk_sd: ?*const disk_card.DiskCard) cp.StorageSnapshot {
    if (board.custom_part) |*mounted| {
        if (mounted.storageSnapshot()) |snap| return snap;
    }
    if (disk_sd) |dc| {
        return .{ .present = true, .mounted = true, .capacity_bytes = dc.capacityBytes() };
    }
    const cap = @as(u64, board.host_card.capacity()) * 512;
    return .{ .present = cap > 0, .mounted = cap > 0, .capacity_bytes = cap };
}

pub fn audioSnapshot(board: *const Board) cp.AudioSnapshot {
    if (board.custom_part) |*mounted| {
        if (mounted.audioSnapshot()) |snap| return snap;
    }
    return .{ .sample_rate_hz = 48_000, .bit_depth = 16, .muted = false, .route = "ssie" };
}

pub fn collectTelemetry(board: *const Board) cp.TelemetrySink {
    if (board.custom_part) |*mounted| {
        return mounted.collectTelemetry();
    }
    var sink: cp.TelemetrySink = .{};
    for (switches.user) |sw| {
        const high = board.pins.pinLevel(sw.port, sw.pin);
        sink.emit(.{ .subsystem = "switches", .key = sw.name, .value = .{ .boolean = !high } });
    }
    sink.emit(.{ .subsystem = "display", .key = "frames", .value = .{ .uint = board.display.system.frames } });
    const sdhi_reads = board.card[0].reads + board.card[1].reads;
    const sdhi_writes = board.card[0].writes + board.card[1].writes;
    sink.emit(.{ .subsystem = "sdhi", .key = "reads", .value = .{ .uint = sdhi_reads } });
    sink.emit(.{ .subsystem = "sdhi", .key = "writes", .value = .{ .uint = sdhi_writes } });
    return sink;
}

pub fn collectFaults(board: *const Board) cp.FaultSink {
    if (board.custom_part) |*mounted| {
        return mounted.collectFaults();
    }
    return .{};
}

/// Build a tiny self-contained Cortex-M Thumb idle loop ELF placed in `machine`'s
/// code region so `--web` boots cleanly even before a firmware ELF is uploaded.
pub fn buildIdleThumbElf(allocator: std.mem.Allocator, machine: *const Machine) ![]u8 {
    const out = try allocator.alloc(u8, 256);
    @memset(out, 0);
    const code_reg = machine.memory.regionByRole(.flash) orelse
        machine.memory.regionByRole(.sram) orelse
        return error.NoCodeRegion;
    const sram_reg = machine.memory.regionByRole(.sram) orelse code_reg;
    const vaddr = code_reg.base;
    const sp = sram_reg.base + @min(sram_reg.size, 0x10000);
    const entry = vaddr + 0x41;
    @memcpy(out[0..4], "\x7fELF");
    out[4] = 1;
    out[5] = 1;
    out[6] = 1;
    std.mem.writeInt(u16, out[16..18], 2, .little);
    std.mem.writeInt(u16, out[18..20], 40, .little);
    std.mem.writeInt(u32, out[20..24], 1, .little);
    std.mem.writeInt(u32, out[24..28], entry, .little);
    std.mem.writeInt(u32, out[28..32], 52, .little);
    std.mem.writeInt(u16, out[40..42], 52, .little);
    std.mem.writeInt(u16, out[42..44], 32, .little);
    std.mem.writeInt(u16, out[44..46], 1, .little);

    std.mem.writeInt(u32, out[52..56], 1, .little);
    std.mem.writeInt(u32, out[56..60], 0x80, .little);
    std.mem.writeInt(u32, out[60..64], vaddr, .little);
    std.mem.writeInt(u32, out[64..68], vaddr, .little);
    std.mem.writeInt(u32, out[68..72], 0x80, .little);
    std.mem.writeInt(u32, out[72..76], 0x80, .little);
    std.mem.writeInt(u32, out[76..80], 5, .little);

    std.mem.writeInt(u32, out[0x80..0x84], sp, .little);
    std.mem.writeInt(u32, out[0x84..0x88], entry, .little);
    // Thumb loop: `adds r0, #1` (0x3001), `b .-2` (0xE7FD)
    std.mem.writeInt(u16, out[0xC0..0xC2], 0x3001, .little);
    std.mem.writeInt(u16, out[0xC2..0xC4], 0xE7FD, .little);
    return out;
}

test "buildIdleThumbElf produces a valid loadable ELF and builtin switch control toggles SW1" {
    const gpa = std.testing.allocator;
    const bytes = try buildIdleThumbElf(gpa, &catalog.ra8d2);
    defer gpa.free(bytes);
    try std.testing.expectEqualStrings("\x7fELF", bytes[0..4]);

    var brd = Board.init(gpa);
    defer brd.deinit();
    var out_buf: [64]u8 = undefined;
    const res = try dispatchControl(&brd, "sw1", "press", &out_buf);
    try std.testing.expectEqualStrings("sw1=pressed", res);
    try std.testing.expect(!brd.pins.pinLevel(switches.user[0].port, switches.user[0].pin));
    const rel = try dispatchControl(&brd, "sw1", "0", &out_buf);
    try std.testing.expectEqualStrings("sw1=released", rel);
    try std.testing.expect(brd.pins.pinLevel(switches.user[0].port, switches.user[0].pin));
}
