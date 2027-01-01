//! Session events for subscribed clients. The session event
//! stream already publishes every load, pause, stop, write,
//! breakpoint, speed change, scheduled input, fault switch, plug and LED
//! change; this drains its own queue and sends each kind the wire names as a `session`
//! event. Kinds with their own topic (uart, lcd, trace) or no wire name are skipped.
const std = @import("std");

const api = @import("ra8_session").api;
const Context = @import("handlers.zig").Context;
const proto = @import("rpc.zig");
const ra8_session = @import("ra8_session");

/// Events read from the stream per pass.
const batch = 64;

/// Stream kinds the trace topic serves instead of the session topic.
const trace_kinds = [_][]const u8{ "rtos_switch", "rtos_idle", "isr_enter", "isr_leave" };

fn onTrace(name: []const u8) bool {
    for (trace_kinds) |trace| if (std.mem.eql(u8, name, trace)) return true;
    return false;
}

/// The wire kind of each stream kind, by the stream kind's value; built by
/// name, so a wire kind with no stream event fails the build. Trace kinds
/// have wire names but go out on Topic.trace, so they map null.
const wire_kinds = table: {
    for (@typeInfo(proto.EventKind).@"enum".field_names) |name| {
        if (!onTrace(name) and
            !@hasField(api.Event.Kind, name)) @compileError("no stream event for wire kind " ++
            name);
    }
    const names = @typeInfo(api.Event.Kind).@"enum".field_names;
    var kinds: [names.len]?proto.EventKind = undefined;
    for (names, 0..) |name, index| {
        kinds[index] = if (!onTrace(name) and @hasField(proto.EventKind, name)) @field(proto.EventKind, name) else null;
    }
    break :table kinds;
};

/// The wire kind a stream event goes out as, or null when the wire has none.
fn wireKind(kind: api.Event.Kind) ?proto.EventKind {
    return wire_kinds[@backingInt(kind)];
}

/// What a session event's address carries: the event's address, or for
/// led_changed the LED index in bits 0..7 and its level in bit 8.
pub fn addressOf(event: api.Event) u32 {
    return switch (event.payload) {
        .led => |led| @as(u32, led.index) | @as(u32, @intFromBool(led.level)) << 8,
        else => event.address orelse 0,
    };
}

/// Send every queued session event a subscribed core produced through `server`.
pub fn pump(context: *Context, server: anytype, tx: []u8) !void {
    try emitInitialLeds(context, server, tx);
    const id = context.session_feed orelse return;
    var events: [batch]api.Event = undefined;
    while (true) {
        const read = context.session.?.pollEvents(id, &events) orelse return;
        if (read.dropped != 0) std.debug.print(
            "serve: {d} session events dropped before a client read them\n",
            .{read.dropped},
        );
        for (events[0..read.count]) |event| {
            if (event.payload == .rtos) continue; // its own trace topic
            const kind = wireKind(event.kind) orelse continue;
            const of: proto.Core = @fromBackingInt(@intCast(@backingInt(event.core)));
            if (!context.wants(of, .session)) continue;
            const sent: proto.SessionEvent = .{ .core = of, .kind = kind, .address = addressOf(event) };
            try server.emit(proto.SessionEvent, @backingInt(proto.Topic.session), sent, tx);
        }
        if (read.count < batch) return;
    }
}

fn emitInitialLeds(context: *Context, server: anytype, tx: []u8) !void {
    const leds = context.led_levels orelse return;
    const cores = [_]proto.Core{ .cpu0, .cpu1 };
    for (cores, 0..) |core, idx| {
        if (!context.pending_led_sync[idx] or !context.wants(core, .session)) continue;
        context.pending_led_sync[idx] = false;
        const mask = leds.maskFn(leds.context);
        for (0..leds.count) |i| {
            const level: u32 = (mask >> @intCast(i)) & 1;
            const sent: proto.SessionEvent = .{
                .core = core,
                .kind = .led_changed,
                .address = @as(u32, @intCast(i)) | (level << 8),
            };
            try server.emit(proto.SessionEvent, @backingInt(proto.Topic.session), sent, tx);
        }
    }
}

const feed = @This();

test "stream kinds the wire names map to the same wire kind" {
    try std.testing.expectEqual(proto.EventKind.breakpoint_set, feed.wireKind(.breakpoint_set).?);
    try std.testing.expectEqual(proto.EventKind.input_scheduled, feed.wireKind(.input_scheduled).?);
    try std.testing.expectEqual(proto.EventKind.unplugged, feed.wireKind(.unplugged).?);
    try std.testing.expectEqual(proto.EventKind.led_changed, feed.wireKind(.led_changed).?);
    try std.testing.expectEqual(proto.EventKind.rewound, feed.wireKind(.rewound).?);
}

test "stream kinds with their own topic or no wire name are skipped" {
    try std.testing.expect(feed.wireKind(.uart_byte) == null);
    try std.testing.expect(feed.wireKind(.lcd_frame) == null);
    // RTOS kinds carry the trace topic instead.
    try std.testing.expect(feed.wireKind(.rtos_switch) == null);
    try std.testing.expect(feed.wireKind(.rtos_idle) == null);
    try std.testing.expect(feed.wireKind(.isr_enter) == null);
    try std.testing.expect(feed.wireKind(.isr_leave) == null);
}

test "an LED change carries its index and level in the address" {
    const on: ra8_session.api.Event = .{
        .core = .cpu0,
        .kind = .led_changed,
        .payload = .{ .led = .{ .index = 2, .level = true } },
    };
    try std.testing.expectEqual(@as(u32, 0x102), feed.addressOf(on));
    const off: ra8_session.api.Event = .{
        .core = .cpu0,
        .kind = .led_changed,
        .payload = .{ .led = .{ .index = 0, .level = false } },
    };
    try std.testing.expectEqual(@as(u32, 0), feed.addressOf(off));
    const point: ra8_session.api.Event = .{ .core = .cpu0, .kind = .breakpoint_set, .address = 0x0200_0040 };
    try std.testing.expectEqual(@as(u32, 0x0200_0040), feed.addressOf(point));
}

test "module loads, unloads and faults go out under their own wire kinds" {
    try std.testing.expectEqual(proto.EventKind.module_loaded, feed.wireKind(.module_loaded).?);
    try std.testing.expectEqual(proto.EventKind.module_unloaded, feed.wireKind(.module_unloaded).?);
    try std.testing.expectEqual(proto.EventKind.module_faulted, feed.wireKind(.module_faulted).?);
}

test "RA8EMU-1715: initial LED states are emitted on Topic.session subscribe" {
    const Dummy = struct {
        mask: u32 = 0b101,
        fn read(ctx: *anyopaque) u32 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.mask;
        }
    };
    const Capture = struct {
        addrs: [8]u32 = @splat(0),
        count: usize = 0,
        fn emit(self: *@This(), comptime T: type, _: u16, value: T, _: []u8) !void {
            if (T == proto.SessionEvent and self.count < self.addrs.len) {
                self.addrs[self.count] = value.address;
                self.count += 1;
            }
        }
    };
    var dummy: Dummy = .{};
    var ctx: Context = .{
        .scratch = &.{},
        .topics = .{ 1 << (@backingInt(proto.Topic.session) - @backingInt(proto.Topic.stop)), 0 },
        .led_levels = .{ .context = &dummy, .maskFn = Dummy.read, .count = 3 },
        .pending_led_sync = .{ true, false },
    };
    var cap: Capture = .{};
    var tx: [64]u8 = undefined;
    try feed.pump(&ctx, &cap, &tx);
    try std.testing.expectEqual(@as(usize, 3), cap.count);
    try std.testing.expectEqual(@as(u32, 0x100), cap.addrs[0]);
    try std.testing.expectEqual(@as(u32, 0x001), cap.addrs[1]);
    try std.testing.expectEqual(@as(u32, 0x102), cap.addrs[2]);
    try std.testing.expect(!ctx.pending_led_sync[0]);
}
