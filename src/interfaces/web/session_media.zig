//! Board-neutral display, touch, audio, storage, LED/switch control helpers
//! for `ra8.web.session` (RA8EMU-1607, RA8EMU-1733, RA8EMU-1734, RA8EMU-1739,
//! RA8EMU-1740, RA8EMU-1741).
const std = @import("std");

const Board = @import("ra8_board").board.Board;
const catalog = @import("ra8_chip").core.machine.catalog;
const cp = @import("ra8_board").custom_part;
const disk_card = @import("ra8_components").sd_card.disk_card;
const gpio = @import("ra8_chip").periph.gpio;
const http = @import("http.zig");
const idle_elf = @import("session_idle_elf.zig");
const png = @import("png.zig");
const switches = @import("ra8_board").switches;

pub const buildIdleThumbElf = idle_elf.buildIdleThumbElf;

pub const builtin_controls = [_]cp.ControlDescriptor{
    .{ .cmd = "sw1", .label = "SW1 Tap", .kind = .button, .group = "Switches", .default_arg = "tap" },
    .{ .cmd = "sw2", .label = "SW2 Tap", .kind = .button, .group = "Switches", .default_arg = "tap" },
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
    raw_gray8: bool = false,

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

/// Captures the IT8951 glass plane (1 byte/pixel gray8) while preserving
/// `meta.kind = .epd_gray4` so `X-Frame-Format` stays accurate (`RA8EMU-1741`).
fn captureIt8951(allocator: std.mem.Allocator, board: *const Board, meta: DisplayMeta) !CapturedFrame {
    const glass = board.panel.planes.glass;
    const buf = try allocator.alloc(u8, glass.pixels.len);
    @memcpy(buf, glass.pixels);
    return .{ .meta = meta, .bytes = buf, .raw_gray8 = true };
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
    if (frame.raw_gray8) {
        return png.encodeGray8PngAllocWithCompression(
            allocator,
            frame.meta.width,
            frame.meta.height,
            frame.bytes,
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
    if (action == .up or action == .cancel) {
        board.wire.panel.armed = null;
        board.wire.panel.armed_reported = false;
        board.wire.panel.queued_pos = 0;
        board.wire.panel.queued_len = 0;
        return true;
    }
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

/// Returns live current control state for built-in controls (`RA8EMU-1740`).
pub fn builtinControlCurrentArg(board: *const Board, cmd: []const u8) ?[]const u8 {
    if (board.custom_part != null) return null;
    if (std.mem.eql(u8, cmd, "sw1.hold")) {
        const sw = switches.user[0];
        return if (!board.pins.pinLevel(sw.port, sw.pin)) "1" else "0";
    }
    if (std.mem.eql(u8, cmd, "sw2.hold")) {
        const sw = switches.user[1];
        return if (!board.pins.pinLevel(sw.port, sw.pin)) "1" else "0";
    }
    return null;
}

/// Returns switch index (`0` for `sw1`, `1` for `sw2`) when `cmd` is a
/// momentary tap command (not `.hold`) on a built-in board (`RA8EMU-1734`).
pub fn builtinTapSwitchIndex(board: *const Board, cmd: []const u8, arg: []const u8) ?usize {
    if (board.custom_part != null) return null;
    const is_tap_arg = arg.len == 0 or std.mem.eql(u8, arg, "tap") or
        std.mem.eql(u8, arg, "press") or std.mem.eql(u8, arg, "down") or
        std.mem.eql(u8, arg, "1") or std.mem.eql(u8, arg, "true");
    if (!is_tap_arg) return null;
    if (std.mem.eql(u8, cmd, "sw1")) return 0;
    if (std.mem.eql(u8, cmd, "sw2")) return 1;
    return null;
}

pub fn setBuiltinSwitch(board: *Board, sw_idx: usize, pressed: bool) void {
    const sw = switches.user[sw_idx];
    board.pins.setInput(sw.port, sw.pin, !pressed);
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
        std.mem.eql(u8, arg, "press") or std.mem.eql(u8, arg, "down") or
        std.mem.eql(u8, arg, "tap");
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
    const led_keys = [_][]const u8{ "led1_blue", "led2_green", "led3_red" };
    for (gpio.leds, 0..) |led, i| {
        const key = if (i < led_keys.len) led_keys[i] else "led";
        const on = board.pins.pinLevel(led.port, led.pin);
        sink.emit(.{ .subsystem = "leds", .key = key, .value = .{ .boolean = on } });
    }
    for (switches.user) |sw| {
        const high = board.pins.pinLevel(sw.port, sw.pin);
        sink.emit(.{ .subsystem = "switches", .key = sw.name, .value = .{ .boolean = !high } });
    }
    sink.emit(.{ .subsystem = "display", .key = "frames", .value = .{ .uint = board.display.system.frames } });
    sink.emit(.{ .subsystem = "sdhi", .key = "reads", .value = .{ .uint = board.card.reads } });
    sink.emit(.{ .subsystem = "sdhi", .key = "writes", .value = .{ .uint = board.card.writes } });
    return sink;
}

pub fn collectFaults(board: *const Board) cp.FaultSink {
    if (board.custom_part) |*mounted| {
        return mounted.collectFaults();
    }
    return .{};
}

test "buildIdleThumbElf, LED telemetry, built-in switch control, and touch release work cleanly" {
    const gpa = std.testing.allocator;
    const bytes = try buildIdleThumbElf(gpa, &catalog.ra8d2);
    defer gpa.free(bytes);
    try std.testing.expectEqualStrings("\x7fELF", bytes[0..4]);

    var brd = Board.init(gpa);
    defer brd.deinit();
    var out_buf: [64]u8 = undefined;
    const res = try dispatchControl(&brd, "sw1.hold", "1", &out_buf);
    try std.testing.expectEqualStrings("sw1=pressed", res);
    try std.testing.expectEqualStrings("1", builtinControlCurrentArg(&brd, "sw1.hold").?);
    const rel = try dispatchControl(&brd, "sw1.hold", "0", &out_buf);
    try std.testing.expectEqualStrings("sw1=released", rel);
    try std.testing.expectEqualStrings("0", builtinControlCurrentArg(&brd, "sw1.hold").?);

    brd.pins.setInput(6, 0, true);
    const tel = collectTelemetry(&brd);
    var saw_led1 = false;
    for (tel.items()) |item| {
        if (std.mem.eql(u8, item.subsystem, "leds") and std.mem.eql(u8, item.key, "led1_blue")) {
            saw_led1 = item.value.boolean;
        }
    }
    try std.testing.expect(saw_led1);

    try std.testing.expect(injectTouch(&brd, .down, 10, 20, 200));
    try std.testing.expect(touchPending(&brd));
    try std.testing.expect(injectTouch(&brd, .up, 10, 20, 0));
    try std.testing.expect(!touchPending(&brd));
}
