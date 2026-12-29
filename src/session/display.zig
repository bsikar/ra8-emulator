//! Display operations exposed by a live session (RA8EMU-556).
const std = @import("std");

const ra8_board = @import("ra8_board");
const ra8_chip = @import("ra8_chip");
const ra8_components = @import("ra8_components");
const test_api = @import("api.zig");
const test_display = @import("board/display.zig");
const test_events = @import("board/events.zig");
const test_session = @import("zig/session.zig");
const test_stop_machine = @import("stop_machine.zig");

pub const Error = error{ NoDisplay, BadFrameShape };

/// An owned native-resolution grayscale panel frame and its virtual capture time.
pub const Frame = struct {
    width: u32,
    height: u32,
    pixels: []u8,
    virtual_ns: u64,

    pub fn deinit(self: *Frame, allocator: std.mem.Allocator) void {
        allocator.free(self.pixels);
    }

    /// Encode the grayscale plane as a lossless P6 PPM with equal RGB channels.
    pub fn ppm(self: Frame, allocator: std.mem.Allocator) ![]u8 {
        const count = std.math.mul(usize, self.width, self.height) catch return Error.BadFrameShape;
        if (self.width == 0 or self.height == 0 or self.pixels.len != count) return Error.BadFrameShape;
        const header = try std.fmt.allocPrint(allocator, "P6\n{d} {d}\n255\n", .{ self.width, self.height });
        defer allocator.free(header);
        const body_len = std.math.mul(usize, self.pixels.len, 3) catch return Error.BadFrameShape;
        const output = try allocator.alloc(u8, header.len + body_len);
        errdefer allocator.free(output);
        @memcpy(output[0..header.len], header);
        var at = header.len;
        for (self.pixels) |gray| {
            output[at] = gray;
            output[at + 1] = gray;
            output[at + 2] = gray;
            at += 3;
        }
        return output;
    }
};

/// An owned native-resolution RGBA8888 panel frame and its virtual capture time.
pub const RgbaFrame = struct {
    width: u32,
    height: u32,
    pixels: []u8,
    virtual_ns: u64,

    pub fn deinit(self: *RgbaFrame, allocator: std.mem.Allocator) void {
        allocator.free(self.pixels);
    }
};

/// The gray a panel pixel shows as: its ARGB word's luma, alpha ignored.
pub fn grayscale(argb: u32) u8 {
    const red = (argb >> 16) & 0xFF;
    const green = (argb >> 8) & 0xFF;
    const blue = argb & 0xFF;
    return @intCast((red * 299 + green * 587 + blue * 114 + 500) / 1000);
}

/// Convert ARGB8888 words into packed RGBA8888 bytes (`out.len == argb.len * 4`).
pub fn argbToRgba(argb: []const u32, out: []u8) void {
    for (argb, 0..) |word, i| {
        const at = out[i * 4 ..][0..4];
        at[0] = @truncate(word >> 16);
        at[1] = @truncate(word >> 8);
        at[2] = @truncate(word);
        at[3] = @truncate(word >> 24);
    }
}

/// Expand RGB565 pixels into packed opaque RGBA8888 bytes (`out.len == rgb565.len * 4`).
pub fn rgb565ToRgba(rgb565: []const u16, out: []u8) void {
    for (rgb565, 0..) |px, i| {
        const r5: u8 = @truncate(px >> 11);
        const g6: u8 = @truncate((px >> 5) & 0x3F);
        const b5: u8 = @truncate(px & 0x1F);
        const at = out[i * 4 ..][0..4];
        at[0] = (r5 << 3) | (r5 >> 2);
        at[1] = (g6 << 2) | (g6 >> 4);
        at[2] = (b5 << 3) | (b5 >> 2);
        at[3] = 0xFF;
    }
}

/// Expand an 8-bit grayscale plane into opaque RGBA8888 bytes.
pub fn grayToRgba(gray: []const u8, out: []u8) void {
    for (gray, 0..) |g, i| {
        const at = out[i * 4 ..][0..4];
        at[0] = g;
        at[1] = g;
        at[2] = g;
        at[3] = 0xFF;
    }
}

/// Board-specific code supplies virtual-time progress and panel capture.
pub const Display = struct {
    context: *anyopaque,
    waitSettledFn: *const fn (*anyopaque, timeout_ns: u64) anyerror!void,
    frameFn: *const fn (*anyopaque, allocator: std.mem.Allocator) anyerror!Frame,
    /// Optional native color RGBA8888 capture; null falls back to expanding `frameFn`.
    frameRgbaFn: ?*const fn (*anyopaque, allocator: std.mem.Allocator) anyerror!RgbaFrame = null,
    /// Starts or stops watching the panel for a viewer that wants every
    /// frame it shows. Null for a display with nothing to arm.
    watchFn: ?*const fn (*anyopaque, on: bool) void = null,

    pub fn waitSettled(self: Display, timeout_ns: u64) anyerror!void {
        return self.waitSettledFn(self.context, timeout_ns);
    }

    pub fn frame(self: Display, allocator: std.mem.Allocator) anyerror!Frame {
        return self.frameFn(self.context, allocator);
    }

    pub fn frameRgba(self: Display, allocator: std.mem.Allocator) anyerror!RgbaFrame {
        if (self.frameRgbaFn) |f| return f(self.context, allocator);
        var gray = try self.frame(allocator);
        defer gray.deinit(allocator);
        const rgba_len = std.math.mul(usize, gray.pixels.len, 4) catch return Error.BadFrameShape;
        const rgba = try allocator.alloc(u8, rgba_len);
        grayToRgba(gray.pixels, rgba);
        return .{
            .width = gray.width,
            .height = gray.height,
            .pixels = rgba,
            .virtual_ns = gray.virtual_ns,
        };
    }

    /// A viewer wants every frame the panel shows from now on (`on`), or
    /// one that did no longer does.
    pub fn watch(self: Display, on: bool) void {
        const set = self.watchFn orelse return;
        set(self.context, on);
    }
};

const api = test_api;
const Host = test_display.Host;
const Cpu = ra8_chip.core.cpu.cpu.Cpu;
const bus = ra8_chip.core.cpu.bus;
const Store = ra8_chip.core.cpu.memory.store.Store;
const Guest = ra8_chip.core.cpu.memory.guest.Guest;
const Machine = test_stop_machine.Machine;
const zig_session = test_session;
const gt911 = ra8_components.gt911;
const eink = ra8_components.eink;
const eink_wire = ra8_components.eink.wire;

const Ram = struct {
    bytes: [64]u8 = @splat(0),

    fn init() Ram {
        var ram: Ram = .{};
        const code = [_]u8{ 0x40, 0, 0, 0, 0x09, 0, 0, 0, 0x00, 0xBF, 0x00, 0xBF };
        @memcpy(ram.bytes[0..code.len], &code);
        return ram;
    }

    fn view(self: *Ram) bus.Bus {
        return .{ .ctx = self, .vtable = &.{ .read = read, .write = write } };
    }

    fn read(context: *anyopaque, address: u32, into: []u8) bus.Error!void {
        const self: *Ram = @ptrCast(@alignCast(context));
        if (address + into.len > self.bytes.len) return error.Unmapped;
        @memcpy(into, self.bytes[address..][0..into.len]);
    }

    fn write(context: *anyopaque, address: u32, bytes: []const u8) bus.Error!void {
        const self: *Ram = @ptrCast(@alignCast(context));
        if (address + bytes.len > self.bytes.len) return error.Unmapped;
        @memcpy(self.bytes[address..][0..bytes.len], bytes);
    }
};

/// A tiny host-side screen reacts only after the board delivered the tap to GT911.
const TapScreen = struct {
    session: *api.Session,
    board: *ra8_board.board.Board,
    contact: ?gt911.Contact = null,
    started: bool = false,

    fn advance(context: *anyopaque, max_ns: u64) anyerror!void {
        _ = max_ns;
        const self: *TapScreen = @ptrCast(@alignCast(context));
        const command: api.Run = if (self.started) .cont else .run;
        self.started = true;
        _ = try self.session.run(.cpu0, command);
        if (self.contact != null) return;
        const point = firmwareReport(&self.board.wire.panel) orelse return;
        self.contact = point;
        self.board.panel.planes.glass.pixels[0] = 0x81;
        self.board.panel.film.start();
        for (0..6) |_| {
            _ = self.board.panel.film.poll();
        }
    }
};

const Idle = struct {
    board: *ra8_board.board.Board,

    fn advance(context: *anyopaque, amount_ns: u64) anyerror!void {
        const self: *Idle = @ptrCast(@alignCast(context));
        self.board.time.base.advance(amount_ns);
    }
};

const Projected = struct {
    grid: *ra8_chip.core.scheduler.State,
    calls: usize = 0,
    requested: u64 = 0,
    stalled: bool = false,

    fn advance(context: *anyopaque, amount_ns: u64) anyerror!void {
        const self: *Projected = @ptrCast(@alignCast(context));
        self.calls += 1;
        self.requested = amount_ns;
        if (!self.stalled) self.grid.stretch.carry += @intCast(amount_ns);
    }
};

test "tap reaches GT911, settles e-ink, and returns a changed native grayscale frame" {
    var board = ra8_board.board.Board.init(std.testing.allocator);
    defer board.deinit();
    board.asks.attached_eink = &board.panel;
    board.panel.planes.resize(.{ .width = 1072, .height = 1448 });
    try std.testing.expect(board.panel.planes.ready());

    var ram = Ram.init();
    var cpu: Cpu = .{ .bus = ram.view() };
    try cpu.reset(0);
    var machine = Machine{};
    const live: zig_session.ZigSession = .{ .core = .{ .cpu = &cpu }, .machine = &machine, .budget = 1000 };
    var session: api.Session = .{ .live = live };
    test_events.attach(&board, &session);
    const event_id = try session.subscribe();

    var guest_store = try Store.init(null);
    defer guest_store.deinit();
    const guest: Guest = .{ .store = &guest_store };
    try ra8_board.wiring.attachBlocks(&board, guest);
    session.attachInputScript(&board.input_script);
    session.attachBoard(.cpu0, board.ticker(), guest);

    var screen: TapScreen = .{ .session = &session, .board = &board };
    var host = Host.init(std.testing.allocator, &board, .{
        .context = &screen,
        .advanceFn = TapScreen.advance,
    });
    defer host.deinit();
    session.attachDisplay(host.interface());
    refreshPanel(&board.panel, 0, 0, 1072, 1448);

    var before = try session.frame(std.testing.allocator);
    defer before.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u32, 1072), before.width);
    var frame_events: [4]api.Event = undefined;
    const queued = session.pollEvents(event_id, &frame_events).?;
    var frame_event: ?api.Event = null;
    for (frame_events[0..queued.count]) |event| {
        if (event.kind == .lcd_frame) frame_event = event;
    }
    try std.testing.expect(frame_event != null);
    try std.testing.expectEqual(@as(u32, 1072), frame_event.?.payload.frame.width);
    try std.testing.expectEqual(@as(u16, 1448), frame_event.?.payload.frame.dirty.height);
    try std.testing.expectEqual(@as(u32, 1448), before.height);
    try session.tap(.cpu0, board.time.base.now() + 1, 300, 400);

    try session.waitSettled(100_000_000);
    try std.testing.expectEqual(gt911.Contact{ .x = 300, .y = 400 }, screen.contact.?);
    var after = try session.frame(std.testing.allocator);
    defer after.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u64, board.time.base.now()), after.virtual_ns);
    try std.testing.expect(!std.mem.eql(u8, before.pixels, after.pixels));
    const ppm = try after.ppm(std.testing.allocator);
    defer std.testing.allocator.free(ppm);
    try std.testing.expect(std.mem.startsWith(u8, ppm, "P6\n1072 1448\n255\n"));
}

test "session display reports a timeout when no refresh settles" {
    var board = ra8_board.board.Board.init(std.testing.allocator);
    defer board.deinit();
    board.asks.attached_eink = &board.panel;
    board.panel.planes.resize(.{ .width = 1, .height = 1 });
    try std.testing.expect(board.panel.planes.ready());

    var idle: Idle = .{ .board = &board };
    var host = Host.init(std.testing.allocator, &board, .{
        .context = &idle,
        .advanceFn = Idle.advance,
    });
    defer host.deinit();
    var session: api.Session = .{ .live = undefined };
    session.attachDisplay(host.interface());
    try std.testing.expectError(error.Timeout, session.waitSettled(2_000_000));
}

test "session display uses projected partial time for exact deadline and real stall" {
    var board = ra8_board.board.Board.init(std.testing.allocator);
    defer board.deinit();
    board.asks.attached_eink = &board.panel;
    board.panel.planes.resize(.{ .width = 1, .height = 1 });
    var grid: ra8_chip.core.scheduler.State = .{ .stretch = .{ .full = 64, .carry = 13 } };
    var session: api.Session = .{ .live = undefined };
    session.attachTimeBase(&board.time.base);
    session.grid = &grid;
    var projected: Projected = .{ .grid = &grid };
    var host = Host.init(std.testing.allocator, &board, .{
        .context = &projected,
        .advanceFn = Projected.advance,
        .session = &session,
    });
    defer host.deinit();
    session.attachDisplay(host.interface());
    try std.testing.expectError(error.Timeout, session.waitSettled(2));
    try std.testing.expectEqual(@as(u64, 15), try session.now());
    try std.testing.expectEqual(@as(u64, 0), board.time.base.now());
    try std.testing.expectEqual(@as(u64, 2), projected.requested);
    try std.testing.expectEqual(@as(usize, 1), projected.calls);
    projected.stalled = true;
    try std.testing.expectError(error.NoVirtualProgress, session.waitSettled(1));
    try std.testing.expectEqual(@as(u64, 15), try session.now());
    try std.testing.expectEqual(@as(usize, 2), projected.calls);
}

fn panelWord(panel: *eink.Panel, value: u16) void {
    _ = panel.exchange(@intCast(value >> 8));
    _ = panel.exchange(@intCast(value & 0xFF));
}

fn panelData(panel: *eink.Panel, value: u16) void {
    panelWord(panel, eink_wire.preamble.write);
    panelWord(panel, value);
}

fn refreshPanel(panel: *eink.Panel, x: u16, y: u16, width: u16, height: u16) void {
    panelWord(panel, eink_wire.preamble.command);
    panelWord(panel, @backingInt(eink_wire.Command.display_area));
    for ([_]u16{ x, y, width, height, 2 }) |value| {
        panelData(panel, value);
    }
}

fn firmwareReport(panel: *gt911.Panel) ?gt911.Contact {
    var status: [1]u8 = undefined;
    panel.pointer = gt911.reg.status;
    _ = panel.read(&status);
    if (status[0] & gt911.status.ready == 0) return null;
    var record: [gt911.record.bytes]u8 = undefined;
    panel.pointer = gt911.reg.point0;
    _ = panel.read(&record);
    panel.pointer = gt911.reg.status;
    panel.taken = gt911.pointer_bytes;
    panel.write(0);
    return .{ .x = @as(u16, record[2]) << 8 | record[1], .y = @as(u16, record[4]) << 8 | record[3] };
}

test "argbToRgba and rgb565ToRgba preserve distinct RGB color channels" {
    const argb = [_]u32{ 0xFF_FF_00_00, 0xFF_00_FF_00, 0xFF_00_00_FF, 0x80_12_34_56 };
    var rgba: [argb.len * 4]u8 = undefined;
    argbToRgba(&argb, &rgba);
    try std.testing.expectEqualSlices(u8, &.{ 0xFF, 0x00, 0x00, 0xFF }, rgba[0..4]);
    try std.testing.expectEqualSlices(u8, &.{ 0x00, 0xFF, 0x00, 0xFF }, rgba[4..8]);
    try std.testing.expectEqualSlices(u8, &.{ 0x00, 0x00, 0xFF, 0xFF }, rgba[8..12]);
    try std.testing.expectEqualSlices(u8, &.{ 0x12, 0x34, 0x56, 0x80 }, rgba[12..16]);

    const rgb565 = [_]u16{ 0xF800, 0x07E0, 0x001F };
    var out565: [rgb565.len * 4]u8 = undefined;
    rgb565ToRgba(&rgb565, &out565);
    try std.testing.expectEqualSlices(u8, &.{ 0xFF, 0x00, 0x00, 0xFF }, out565[0..4]);
    try std.testing.expectEqualSlices(u8, &.{ 0x00, 0xFF, 0x00, 0xFF }, out565[4..8]);
    try std.testing.expectEqualSlices(u8, &.{ 0x00, 0x00, 0xFF, 0xFF }, out565[8..12]);
}

test "Display.frameRgba preserves RGB panel colors via frameRgbaFn without grayscale downsampling" {
    const ColorPanel = struct {
        fn wait(_: *anyopaque, _: u64) anyerror!void {}
        fn gray(_: *anyopaque, alloc: std.mem.Allocator) anyerror!Frame {
            const px = try alloc.alloc(u8, 2);
            px[0] = 76;
            px[1] = 29;
            return .{ .width = 2, .height = 1, .pixels = px, .virtual_ns = 123 };
        }
        fn color(_: *anyopaque, alloc: std.mem.Allocator) anyerror!RgbaFrame {
            const px = try alloc.alloc(u8, 8);
            @memcpy(px, &[_]u8{ 0xFF, 0x00, 0x00, 0xFF, 0x00, 0x00, 0xFF, 0xFF });
            return .{ .width = 2, .height = 1, .pixels = px, .virtual_ns = 123 };
        }
    };
    var dummy: u8 = 0;
    const disp: Display = .{
        .context = &dummy,
        .waitSettledFn = ColorPanel.wait,
        .frameFn = ColorPanel.gray,
        .frameRgbaFn = ColorPanel.color,
    };
    var frame = try disp.frameRgba(std.testing.allocator);
    defer frame.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u32, 2), frame.width);
    try std.testing.expectEqual(@as(u32, 1), frame.height);
    // Pure red and pure blue must remain distinct, never collapsed to R=G=B gray.
    try std.testing.expectEqualSlices(u8, &.{ 0xFF, 0x00, 0x00, 0xFF }, frame.pixels[0..4]);
    try std.testing.expectEqualSlices(u8, &.{ 0x00, 0x00, 0xFF, 0xFF }, frame.pixels[4..8]);
}
