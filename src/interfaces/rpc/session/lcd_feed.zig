//! LCD dirty rectangles for subscribed clients (RA8EMU-789). The session
//! event stream carries one lcd_frame event per panel refresh, naming the
//! rectangle that changed. This drains its own queue, keeps the bounding
//! box of each core's rectangles, captures the panel once and sends each
//! box's grayscale pixels as lcd_dirty events, split by rows so no event
//! carries more than DirtyRect's pixel cap. The stream coalesces queued
//! frames per core, so after a drop the whole panel goes out instead. A
//! subscriber can ask for a frames-per-second rate (RA8EMU-822): between
//! sends its rectangles are merged into one bounding box of the latest
//! frame and the panel is not captured until the rate's next send falls
//! due, so a rate nobody meets costs no conversion. The server supplies the
//! host clock through its context; without one a rate sends every pass.
const std = @import("std");

const api = @import("ra8_session").api;
const Context = @import("handlers.zig").Context;
const proto = @import("rpc.zig");
const ra8_chip = @import("ra8_chip");
const ra8_session = @import("ra8_session");
const session_server = @import("server.zig");

/// Events read from the stream per pass.
const batch = 32;
/// The most pixel bytes one lcd_dirty event carries.
pub const max_pixels: usize = proto.DirtyRect.max_len.pixels;

const Rect = api.Event.Rect;
const Due = @import("handlers.zig").LcdDue;

fn collectDue(context: *Context, id: anytype, due: *[2]?Due) bool {
    var whole = false;
    var events: [batch]api.Event = undefined;
    while (context.session.?.pollEvents(id, &events)) |read| {
        whole = whole or read.dropped != 0;
        for (events[0..read.count]) |event| {
            whole = whole or event.kind == .rewound;
            note(context, due, event);
        }
        if (read.count < batch) break;
    }
    return whole;
}

fn applyRateLimits(context: *Context, due: *[2]?Due, whole: bool, now_ns: u64) void {
    for (due, 0..) |*pending, index| {
        const slot = &context.lcd_pending[index];
        if (pending.*) |f| slot.* = if (slot.*) |held|
            .{ .rect = merge(held.rect, f.rect), .virtual_ns = f.virtual_ns }
        else
            f;
        const held = slot.* orelse continue;
        const limited = context.host_clock != null and context.lcd_rate[index] != 0;
        if (whole or !limited or now_ns >= context.lcd_last_ns[index] + interval(context.lcd_rate[index])) {
            pending.* = held;
            slot.* = null;
        } else {
            context.lcd_holds += 1;
            pending.* = null;
        }
    }
}

/// Send the pixels of every panel change a subscribed core saw through `server`.
pub fn pump(context: *Context, server: anytype, tx: []u8) !void {
    const id = context.lcd_feed orelse return;
    var due: [2]?Due = .{ null, null };
    const whole = collectDue(context, id, &due);
    const now_ns = hostNow(context);
    applyRateLimits(context, &due, whole, now_ns);
    if (due[0] == null and due[1] == null) return;
    const gpa = context.gpa orelse return;
    var frame = context.session.?.frame(gpa) catch |err| return skip("capture", err);
    defer frame.deinit(gpa);
    if (frame.pixels.len != @as(usize, frame.width) * frame.height) return skip("capture", error.BadFrameShape);
    const owned = context.scratch.len < max_pixels;
    const chunk = if (owned)
        gpa.alloc(u8, max_pixels) catch |err| return skip("buffer", err)
    else
        context.scratch[0..max_pixels];
    defer if (owned) gpa.free(chunk);
    for (due, 0..) |pending, index| {
        const held = pending orelse continue;
        const rect = clip(if (whole) full(frame) else held.rect, frame);
        if (rect.width == 0 or rect.height == 0) continue;
        try send(server, @fromBackingInt(@intCast(index)), rect, held.virtual_ns, frame, chunk, tx);
        context.lcd_last_ns[index] = now_ns;
    }
}

/// The host clock in nanoseconds, through the context's clock hook (RA8EMU-822).
fn hostNow(context: *const Context) u64 {
    const clock = context.host_clock orelse return 0;
    return clock.nowFn(clock.context);
}

/// The host interval between sends at `rate` frames per second; 0 sends every pass.
fn interval(rate: u16) u64 {
    if (rate == 0) return 0;
    return (@as(u64, std.time.ns_per_s) + rate - 1) / rate;
}

fn skip(what: []const u8, err: anyerror) void {
    std.debug.print("serve: lcd {s} failed: {s}\n", .{ what, @errorName(err) });
}

fn note(context: *const Context, due: *[2]?Due, event: api.Event) void {
    if (event.kind == .rewound) {
        const index = @backingInt(event.core);
        if (context.wants(@fromBackingInt(index), .lcd_dirty)) due[index] = .{
            .rect = .{ .x = 0, .y = 0, .width = std.math.maxInt(u16), .height = std.math.maxInt(u16) },
            .virtual_ns = event.virtual_ns,
        };
        return;
    }
    if (event.kind != .lcd_frame) return;
    const frame = switch (event.payload) {
        .frame => |refreshed| refreshed,
        else => return,
    };
    const of: proto.Core = @fromBackingInt(@intCast(@backingInt(event.core)));
    if (!context.wants(of, .lcd_dirty)) return;
    const slot = &due[@backingInt(of)];
    const rect = if (slot.*) |held| merge(held.rect, frame.dirty) else frame.dirty;
    slot.* = .{ .rect = rect, .virtual_ns = event.virtual_ns };
}

/// The smallest rectangle holding both.
pub fn merge(a: Rect, b: Rect) Rect {
    const left = @min(a.x, b.x);
    const top = @min(a.y, b.y);
    const right = @max(@as(u32, a.x) + a.width, @as(u32, b.x) + b.width);
    const bottom = @max(@as(u32, a.y) + a.height, @as(u32, b.y) + b.height);
    return .{ .x = left, .y = top, .width = narrow(right - left), .height = narrow(bottom - top) };
}

fn full(frame: api.Frame) Rect {
    return .{ .x = 0, .y = 0, .width = narrow(frame.width), .height = narrow(frame.height) };
}

/// `rect` cut to the panel; empty when it lies outside.
pub fn clip(rect: Rect, frame: api.Frame) Rect {
    const width = narrow(frame.width);
    const height = narrow(frame.height);
    const x = @min(rect.x, width);
    const y = @min(rect.y, height);
    return .{ .x = x, .y = y, .width = @min(rect.width, width - x), .height = @min(rect.height, height - y) };
}

fn narrow(value: u32) u16 {
    return @intCast(@min(value, std.math.maxInt(u16)));
}

pub fn send(
    server: anytype,
    of: proto.Core,
    rect: Rect,
    virtual_ns: u64,
    frame: api.Frame,
    chunk: []u8,
    tx: []u8,
) !void {
    const cap = @min(max_pixels, chunk.len);
    if (rect.width == 0 or rect.width > cap) return error.BadFrameShape;
    if (rect.height == 0) return;
    const rows_per: u16 = @intCast(@min(rect.height, cap / rect.width));
    if (rows_per == 0) return error.BadFrameShape;
    var row: u16 = 0;
    while (row < rect.height) {
        const rows = @min(rows_per, rect.height - row);
        for (0..rows) |r| {
            const from = (@as(usize, rect.y) + row + r) * frame.width + rect.x;
            @memcpy(chunk[r * rect.width ..][0..rect.width], frame.pixels[from..][0..rect.width]);
        }
        const event: proto.DirtyRect = .{
            .core = of,
            .x = rect.x,
            .y = rect.y + row,
            .width = rect.width,
            .height = rows,
            .virtual_ns = virtual_ns,
            .pixels = chunk[0 .. @as(usize, rows) * rect.width],
        };
        try server.emit(proto.DirtyRect, @backingInt(proto.Topic.lcd_dirty), event, tx);
        row += rows;
    }
}

const Bounded = ra8_chip.core.bounded.Bounded;
const rpc = served.rpc_lib;
const bus = ra8_chip.core.cpu.bus;
const Cpu = ra8_chip.core.cpu.cpu.Cpu;
const Machine = ra8_session.stop_machine.Machine;
const served = session_server;
const feed = @This();

const Env = proto.Client.Env;

/// Vector table (SP 0x40, reset 0x09) then nops, so a step has somewhere to go.
const Ram = struct {
    bytes: [64]u8 = @splat(0),

    fn view(self: *Ram) bus.Bus {
        const code = [_]u8{ 0x40, 0, 0, 0, 0x09, 0, 0, 0, 0x00, 0xBF, 0x00, 0xBF };
        @memcpy(self.bytes[0..code.len], &code);
        return .{ .ctx = self, .vtable = &.{ .read = read, .write = write } };
    }

    fn read(ctx: *anyopaque, address: u32, into: []u8) bus.Error!void {
        const self: *Ram = @ptrCast(@alignCast(ctx));
        if (address + into.len > self.bytes.len) return error.Unmapped;
        @memcpy(into, self.bytes[address..][0..into.len]);
    }

    fn write(ctx: *anyopaque, address: u32, bytes: []const u8) bus.Error!void {
        const self: *Ram = @ptrCast(@alignCast(ctx));
        if (address + bytes.len > self.bytes.len) return error.Unmapped;
        @memcpy(self.bytes[address..][0..bytes.len], bytes);
    }
};

/// A panel whose pixel at (x, y) is the low byte of y * width + x.
const Panel = struct {
    width: u32,
    height: u32,
    captures: usize = 0,
    /// Viewers the served connection has asked the display to watch for.
    watchers: i32 = 0,

    fn shade(self: Panel, x: usize, y: usize) u8 {
        return @truncate(y * self.width + x);
    }

    fn display(self: *Panel) api.Display {
        return .{ .context = self, .waitSettledFn = settled, .frameFn = frame, .watchFn = watch };
    }

    fn watch(context: *anyopaque, on: bool) void {
        const self: *Panel = @ptrCast(@alignCast(context));
        self.watchers += if (on) 1 else -1;
    }

    fn settled(context: *anyopaque, timeout_ns: u64) anyerror!void {
        _ = context;
        _ = timeout_ns;
    }

    fn frame(context: *anyopaque, allocator: std.mem.Allocator) anyerror!api.Frame {
        const self: *Panel = @ptrCast(@alignCast(context));
        self.captures += 1;
        const pixels = try allocator.alloc(u8, self.width * self.height);
        for (0..self.height) |y| for (0..self.width) |x| {
            pixels[y * self.width + x] = self.shade(x, y);
        };
        return .{ .width = self.width, .height = self.height, .pixels = pixels, .virtual_ns = 0 };
    }
};

/// One received lcd_dirty event, its pixels already checked against the panel.
const Got = struct { x: u16, y: u16, width: u16, height: u16, virtual_ns: u64 };

/// Both ends of one served connection, with buffers off the stack.
const Wire = struct {
    gpa: std.mem.Allocator,
    pipes: [2][]u8,
    rx: [2][]u8,
    tx: []u8,
    loop: rpc.Loopback = undefined,
    client: proto.Client = undefined,
    host: served.Host = undefined,
    panel: *const Panel = undefined,
    got: Bounded(Got, 8) = .{},
    /// Every lcd_dirty event received, across pokes.
    sent: usize = 0,
    /// The newest lcd_dirty event received, across pokes.
    last: ?Got = null,

    fn init(gpa: std.mem.Allocator) !*Wire {
        const self = try gpa.create(Wire);
        self.* = .{ .gpa = gpa, .pipes = undefined, .rx = undefined, .tx = try gpa.alloc(u8, Env.max_frame) };
        for (&self.pipes) |*pipe| {
            pipe.* = try gpa.alloc(u8, 2 * Env.max_frame);
        }
        for (&self.rx) |*rx| {
            rx.* = try gpa.alloc(u8, 2 * Env.max_frame);
        }
        self.loop = rpc.Loopback.init(self.pipes[0], self.pipes[1]);
        return self;
    }

    fn deinit(self: *Wire) void {
        for (self.pipes ++ self.rx) |buffer| {
            self.gpa.free(buffer);
        }
        self.gpa.free(self.tx);
        self.gpa.destroy(self);
    }

    fn open(self: *Wire, context: *served.Context, panel: *const Panel) !void {
        self.panel = panel;
        self.client = try proto.Client.init(self.loop.a(), self.rx[0], proto.capabilities);
        self.host = served.Host.init(self.loop.b(), self.rx[1], context);
        try self.client.greet(self.tx);
        try std.testing.expectEqual(rpc.Step.greeted, try self.host.poll(self.tx));
        _ = (try self.client.poll(self.tx)).?;
    }

    fn call(self: *Wire, comptime Args: type, method: proto.Method, args: Args) !Env.Result {
        _ = try self.client.call(Args, @backingInt(method), args, 0, self.tx);
        try std.testing.expectEqual(rpc.Step.answered, try self.host.poll(self.tx));
        self.got.len = 0;
        var result: ?Env.Result = null;
        while (try self.client.poll(self.tx)) |incoming| {
            switch (incoming) {
                .response => |response| result = response.result,
                .event => |event| try self.record(event.topic, event.payload),
                .ready => return error.Unexpected,
            }
        }
        return result orelse error.NoResponse;
    }

    /// Read the program counter: any answered call pumps the feed.
    fn poke(self: *Wire) !void {
        _ = try self.call(proto.ReadRegister, .read_register, .{ .core = .cpu0, .register = .pc });
    }

    fn record(self: *Wire, topic: u16, payload: []const u8) !void {
        try std.testing.expectEqual(@backingInt(proto.Topic.lcd_dirty), topic);
        const sent = try proto.decode(proto.DirtyRect, payload);
        try std.testing.expectEqual(proto.Core.cpu0, sent.core);
        try std.testing.expectEqual(@as(usize, sent.width) * sent.height, sent.pixels.len);
        try std.testing.expect(sent.pixels.len <= feed.max_pixels);
        for (0..sent.height) |row| for (0..sent.width) |column| {
            const want = self.panel.shade(sent.x + column, sent.y + row);
            try std.testing.expectEqual(want, sent.pixels[row * sent.width + column]);
        };
        try self.got.append(.{
            .x = sent.x,
            .y = sent.y,
            .width = sent.width,
            .height = sent.height,
            .virtual_ns = sent.virtual_ns,
        });
        self.sent += 1;
        self.last = .{
            .x = sent.x,
            .y = sent.y,
            .width = sent.width,
            .height = sent.height,
            .virtual_ns = sent.virtual_ns,
        };
    }
};

/// A session on one bare core with `panel` attached as its display.
const Rig = struct {
    memory: Ram = .{},
    cpu: Cpu = undefined,
    machine: Machine = .{},
    session: api.Session = undefined,
    scratch: [8]u8 = undefined,
    context: served.Context = undefined,

    fn init(self: *Rig, panel: ?*Panel, gpa: ?std.mem.Allocator) !void {
        self.cpu = .{ .bus = self.memory.view() };
        try self.cpu.reset(0);
        self.session = .{ .live = .{ .core = .{ .cpu = &self.cpu }, .machine = &self.machine, .budget = 100 } };
        if (panel) |attached| self.session.attachDisplay(attached.display());
        self.context = .{ .session = &self.session, .scratch = &self.scratch, .gpa = gpa };
    }

    fn refresh(self: *Rig, at_ns: u64, dirty: api.Event.Rect) void {
        self.session.event_stream.publish(.{
            .core = .cpu0,
            .kind = .lcd_frame,
            .virtual_ns = at_ns,
            .payload = .{
                .frame = .{
                    .width = 0,
                    .height = 0,
                    .generation = at_ns,
                    .dirty = dirty,
                },
            },
        });
    }
};

fn accepted(result: Env.Result) !void {
    switch (result) {
        .ok => {},
        .err => return error.Refused,
    }
}

const subscribe: proto.Subscription = .{ .core = .cpu0, .topic = .lcd_dirty };

test "a rewind resends the complete panel even without a new LCD refresh" {
    var panel: Panel = .{ .width = 16, .height = 12 };
    var rig: Rig = .{};
    try rig.init(&panel, std.testing.allocator);
    const wire = try Wire.init(std.testing.allocator);
    defer wire.deinit();
    try wire.open(&rig.context, &panel);
    try accepted(try wire.call(proto.Subscription, .subscribe, subscribe));
    rig.session.event_stream.publish(.{ .core = .cpu0, .kind = .rewound, .virtual_ns = 17 });
    try wire.poke();
    try std.testing.expectEqualSlices(
        Got,
        &.{.{ .x = 0, .y = 0, .width = 16, .height = 12, .virtual_ns = 17 }},
        wire.got.slice(),
    );
    try std.testing.expectEqual(@as(usize, 1), panel.captures);
}

test "a subscribed client gets the dirty rectangle's pixels at the refresh's time, and nothing once it leaves" {
    var panel: Panel = .{ .width = 16, .height = 12 };
    var rig: Rig = .{};
    try rig.init(&panel, std.testing.allocator);
    const wire = try Wire.init(std.testing.allocator);
    defer wire.deinit();
    try wire.open(&rig.context, &panel);

    rig.refresh(5, .{ .x = 0, .y = 0, .width = 16, .height = 12 });
    try wire.poke();
    try std.testing.expectEqual(@as(usize, 0), wire.got.len);

    try accepted(try wire.call(proto.Subscription, .subscribe, subscribe));
    rig.refresh(40, .{ .x = 2, .y = 3, .width = 4, .height = 2 });
    try wire.poke();
    try std.testing.expectEqualSlices(
        Got,
        &.{.{ .x = 2, .y = 3, .width = 4, .height = 2, .virtual_ns = 40 }},
        wire.got.slice(),
    );

    try accepted(try wire.call(proto.Subscription, .unsubscribe, subscribe));
    try std.testing.expect(rig.context.lcd_feed == null);
    rig.refresh(60, .{ .x = 0, .y = 0, .width = 1, .height = 1 });
    try wire.poke();
    try std.testing.expectEqual(@as(usize, 0), wire.got.len);
}

test "refreshes the stream coalesced between polls go out once, as the whole panel, from one capture" {
    var panel: Panel = .{ .width = 16, .height = 12 };
    var rig: Rig = .{};
    try rig.init(&panel, std.testing.allocator);
    const wire = try Wire.init(std.testing.allocator);
    defer wire.deinit();
    try wire.open(&rig.context, &panel);
    try accepted(try wire.call(proto.Subscription, .subscribe, subscribe));

    // The queue keeps only the newest frame per core, so the first rectangle
    // is gone and the feed must send everything.
    rig.refresh(10, .{ .x = 1, .y = 1, .width = 2, .height = 2 });
    rig.refresh(20, .{ .x = 12, .y = 9, .width = 9, .height = 9 });
    const before = panel.captures;
    try wire.poke();
    try std.testing.expectEqual(before + 1, panel.captures);
    try std.testing.expectEqualSlices(
        Got,
        &.{.{ .x = 0, .y = 0, .width = 16, .height = 12, .virtual_ns = 20 }},
        wire.got.slice(),
    );
}

test "a rectangle bigger than one event's cap is split by rows" {
    var panel: Panel = .{ .width = 600, .height = 500 };
    var rig: Rig = .{};
    try rig.init(&panel, std.testing.allocator);
    const wire = try Wire.init(std.testing.allocator);
    defer wire.deinit();
    try wire.open(&rig.context, &panel);
    try accepted(try wire.call(proto.Subscription, .subscribe, subscribe));

    rig.refresh(7, .{ .x = 0, .y = 0, .width = 600, .height = 500 });
    try wire.poke();
    const rows: u16 = @intCast(feed.max_pixels / 600);
    try std.testing.expectEqualSlices(Got, &.{
        .{ .x = 0, .y = 0, .width = 600, .height = rows, .virtual_ns = 7 },
        .{ .x = 0, .y = rows, .width = 600, .height = 500 - rows, .virtual_ns = 7 },
    }, wire.got.slice());
}

test "a subscriber makes the display watch its panel, once, until the last topic or the connection goes" {
    var panel: Panel = .{ .width = 4, .height = 4 };
    var rig: Rig = .{};
    try rig.init(&panel, std.testing.allocator);
    const wire = try Wire.init(std.testing.allocator);
    defer wire.deinit();
    try wire.open(&rig.context, &panel);
    try std.testing.expectEqual(@as(i32, 0), panel.watchers);
    try accepted(try wire.call(proto.Subscription, .subscribe, subscribe));
    try accepted(try wire.call(proto.Subscription, .subscribe, subscribe));
    try std.testing.expectEqual(@as(i32, 1), panel.watchers);
    try accepted(try wire.call(proto.Subscription, .unsubscribe, subscribe));
    try accepted(try wire.call(proto.Subscription, .unsubscribe, subscribe));
    try std.testing.expectEqual(@as(i32, 0), panel.watchers);

    // A connection that goes without unsubscribing is cleaned up by the next.
    try accepted(try wire.call(proto.Subscription, .subscribe, subscribe));
    try std.testing.expectEqual(@as(i32, 1), panel.watchers);
    const again = try Wire.init(std.testing.allocator);
    defer again.deinit();
    try again.open(&rig.context, &panel);
    try std.testing.expectEqual(@as(i32, 0), panel.watchers);
}

test "lcd_dirty is refused without a display or an allocator" {
    var panel: Panel = .{ .width = 4, .height = 4 };
    var bare: Rig = .{};
    try bare.init(null, std.testing.allocator);
    var no_gpa: Rig = .{};
    try no_gpa.init(&panel, null);
    for ([_]*Rig{ &bare, &no_gpa }) |rig| {
        const wire = try Wire.init(std.testing.allocator);
        defer wire.deinit();
        try wire.open(&rig.context, &panel);
        try std.testing.expectError(error.Refused, accepted(try wire.call(proto.Subscription, .subscribe, subscribe)));
        try std.testing.expect(rig.context.lcd_feed == null);
    }
}

/// A host clock that advances one millisecond per read, from 1 s.
const FakeClock = struct {
    ns: u64 = std.time.ns_per_s,

    fn now(context: *anyopaque) u64 {
        const self: *FakeClock = @ptrCast(@alignCast(context));
        self.ns += std.time.ns_per_ms;
        return self.ns;
    }
};

test "a rate-limited subscriber holds frames between sends, and the counter counts the skips" {
    var panel: Panel = .{ .width = 16, .height = 12 };
    var clock: FakeClock = .{};
    var rig: Rig = .{};
    try rig.init(&panel, std.testing.allocator);
    rig.context.host_clock = .{ .context = &clock, .nowFn = FakeClock.now };
    const wire = try Wire.init(std.testing.allocator);
    defer wire.deinit();
    try wire.open(&rig.context, &panel);
    const fast: proto.Subscription = .{ .core = .cpu0, .topic = .lcd_dirty, .rate = 60 };
    try accepted(try wire.call(proto.Subscription, .subscribe, fast));

    // One 1x1 refresh per millisecond for 100 ms, walking the panel's
    // 16 columns: the 60 fps rate sends about every 17 ms, so 6 sends
    // carry the 100 frames' latest pixels.
    for (0..100) |at| {
        rig.refresh(@intCast(at), .{ .x = @intCast(at % 16), .y = 1, .width = 1, .height = 1 });
        try wire.poke();
    }
    try std.testing.expectEqual(@as(usize, 6), wire.sent);
    try std.testing.expectEqual(@as(u32, 94), rig.context.lcd_holds);
    try std.testing.expectEqual(@as(usize, 6), panel.captures);
    // The last send's bounding box covers every refresh since the one
    // before: the walk wraps the panel, so it is the full width.
    try std.testing.expectEqual(Got{ .x = 0, .y = 1, .width = 16, .height = 1, .virtual_ns = 85 }, wire.last.?);
}

test "a zero-rate subscriber gets every frame even with a clock set" {
    var panel: Panel = .{ .width = 4, .height = 4 };
    var clock: FakeClock = .{};
    var rig: Rig = .{};
    try rig.init(&panel, std.testing.allocator);
    rig.context.host_clock = .{ .context = &clock, .nowFn = FakeClock.now };
    const wire = try Wire.init(std.testing.allocator);
    defer wire.deinit();
    try wire.open(&rig.context, &panel);
    try accepted(try wire.call(proto.Subscription, .subscribe, subscribe));
    for (0..4) |at| {
        rig.refresh(@intCast(at), .{ .x = @intCast(at), .y = 0, .width = 1, .height = 1 });
        try wire.poke();
    }
    try std.testing.expectEqual(@as(usize, 4), wire.sent);
    try std.testing.expectEqual(@as(u32, 0), rig.context.lcd_holds);
}

test "merge and clip keep rectangles inside the panel" {
    const frame: api.Frame = .{ .width = 10, .height = 8, .pixels = &.{}, .virtual_ns = 0 };
    try std.testing.expectEqual(
        api.Event.Rect{ .x = 1, .y = 2, .width = 7, .height = 6 },
        feed.merge(.{ .x = 1, .y = 2, .width = 2, .height = 2 }, .{ .x = 5, .y = 4, .width = 3, .height = 4 }),
    );
    try std.testing.expectEqual(
        api.Event.Rect{ .x = 8, .y = 6, .width = 2, .height = 2 },
        feed.clip(.{ .x = 8, .y = 6, .width = 9, .height = 9 }, frame),
    );
    try std.testing.expectEqual(
        api.Event.Rect{ .x = 10, .y = 8, .width = 0, .height = 0 },
        feed.clip(.{ .x = 40, .y = 40, .width = 1, .height = 1 }, frame),
    );
}

const CountingAllocator = struct {
    child: std.mem.Allocator,
    allocs: usize = 0,

    fn allocator(self: *CountingAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const res = self.child.rawAlloc(len, alignment, ret_addr);
        if (res != null) self.allocs += 1;
        return res;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        return self.child.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        return self.child.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ret_addr);
    }
};

test "lcd_feed reuses persistent context.scratch without per-frame chunk allocation" {
    var panel: Panel = .{ .width = 16, .height = 12 };
    var counting: CountingAllocator = .{ .child = std.testing.allocator };
    const big_scratch = try std.testing.allocator.alloc(u8, feed.max_pixels);
    defer std.testing.allocator.free(big_scratch);

    var rig: Rig = .{};
    try rig.init(&panel, counting.allocator());
    rig.context.scratch = big_scratch;
    const wire = try Wire.init(std.testing.allocator);
    defer wire.deinit();
    try wire.open(&rig.context, &panel);
    try accepted(try wire.call(proto.Subscription, .subscribe, subscribe));

    counting.allocs = 0;
    rig.refresh(10, .{ .x = 0, .y = 0, .width = 8, .height = 6 });
    try wire.poke();
    rig.refresh(20, .{ .x = 4, .y = 4, .width = 8, .height = 6 });
    try wire.poke();

    try std.testing.expectEqual(@as(usize, 2), panel.captures);
    try std.testing.expectEqual(@as(usize, 2), counting.allocs);
    try std.testing.expectEqual(@as(usize, 2), wire.sent);
}

test "lcd_feed.send rejects zero width and rows_per == 0 instead of looping" {
    const DummyServer = struct {
        emitted: usize = 0,
        fn emit(self: *@This(), comptime T: type, topic: u16, value: T, tx: []u8) !void {
            _ = topic;
            _ = value;
            _ = tx;
            self.emitted += 1;
        }
    };
    var srv: DummyServer = .{};
    var pixels: [32]u8 = @splat(0);
    var tiny_chunk: [4]u8 = undefined;
    var tx: [64]u8 = undefined;
    const frame: api.Frame = .{ .width = 8, .height = 4, .pixels = &pixels, .virtual_ns = 0 };

    try std.testing.expectError(
        error.BadFrameShape,
        feed.send(&srv, .cpu0, .{ .x = 0, .y = 0, .width = 0, .height = 2 }, 1, frame, &tiny_chunk, &tx),
    );
    try std.testing.expectError(
        error.BadFrameShape,
        feed.send(&srv, .cpu0, .{ .x = 0, .y = 0, .width = 8, .height = 2 }, 1, frame, &tiny_chunk, &tx),
    );
    try std.testing.expectEqual(@as(usize, 0), srv.emitted);
}
