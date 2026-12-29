//! Timed host input events, dispatched on the board's virtual clock.
const std = @import("std");

const gpio = @import("ra8_chip").periph.gpio;
const gt911 = @import("gt911.zig");
const host = @import("touch_input.zig");
const user_switch = @import("../user_switch/user_switch.zig");

pub const Event = union(enum) {
    tap: gt911.Contact,
    swipe: struct { from: gt911.Contact, to: gt911.Contact, duration_ns: u64 },
    longpress: struct { point: gt911.Contact, duration_ns: u64 },
    button: struct { down: bool, button_id: Button },
};
/// The event's own bytes for the history recorder (slice 16): one tag
/// byte, then the fields little-endian. The event's detail stays with the
/// subsystem that emitted it; the recorder just carries it.
pub const max_body_len: usize = 17;

pub fn encodeBody(writer: anytype, event: Event) !void {
    switch (event) {
        .tap => |contact| {
            try writer.writeByte(1);
            try writer.writeInt(u16, contact.x, .little);
            try writer.writeInt(u16, contact.y, .little);
        },
        .swipe => |move| {
            try writer.writeByte(2);
            try writer.writeInt(u16, move.from.x, .little);
            try writer.writeInt(u16, move.from.y, .little);
            try writer.writeInt(u16, move.to.x, .little);
            try writer.writeInt(u16, move.to.y, .little);
            try writer.writeInt(u64, move.duration_ns, .little);
        },
        .longpress => |hold| {
            try writer.writeByte(3);
            try writer.writeInt(u16, hold.point.x, .little);
            try writer.writeInt(u16, hold.point.y, .little);
            try writer.writeInt(u64, hold.duration_ns, .little);
        },
        .button => |press| {
            try writer.writeByte(4);
            try writer.writeByte(@intFromBool(press.down));
            try writer.writeByte(@backingInt(press.button_id));
        },
    }
}

pub fn decodeBody(body: []const u8) !Event {
    if (body.len == 0) return error.Truncated;
    switch (body[0]) {
        1 => {
            if (body.len < 5) return error.Truncated;
            const x = std.mem.readInt(u16, body[1..3], .little);
            const y = std.mem.readInt(u16, body[3..5], .little);
            return .{ .tap = .{ .x = x, .y = y } };
        },
        2 => {
            if (body.len < 17) return error.Truncated;
            const fx = std.mem.readInt(u16, body[1..3], .little);
            const fy = std.mem.readInt(u16, body[3..5], .little);
            const tx = std.mem.readInt(u16, body[5..7], .little);
            const ty = std.mem.readInt(u16, body[7..9], .little);
            const dur = std.mem.readInt(u64, body[9..17], .little);
            return .{ .swipe = .{ .from = .{ .x = fx, .y = fy }, .to = .{ .x = tx, .y = ty }, .duration_ns = dur } };
        },
        3 => {
            if (body.len < 13) return error.Truncated;
            const x = std.mem.readInt(u16, body[1..3], .little);
            const y = std.mem.readInt(u16, body[3..5], .little);
            const dur = std.mem.readInt(u64, body[5..13], .little);
            return .{ .longpress = .{ .point = .{ .x = x, .y = y }, .duration_ns = dur } };
        },
        4 => {
            if (body.len < 3) return error.Truncated;
            const down = body[1] != 0;
            const btn: Button = if (body[2] == 0) .sw1 else .sw2;
            return .{ .button = .{ .down = down, .button_id = btn } };
        },
        else => return error.BadValue,
    }
}

pub const Timed = struct { at_ns: u64, event: Event };
pub const max_events = 256;
pub const Button = enum { sw1, sw2 };
pub const button_count: usize = std.meta.tags(Button).len;
const ButtonRelease = struct { at_ns: u64, button_id: Button };
const Active = union(enum) {
    swipe: struct { from: gt911.Contact, to: gt911.Contact, start: u64, duration: u64, next: u64 },
    longpress: struct { point: gt911.Contact, start: u64, duration: u64, next: u64 },
};
pub const Script = struct {
    events: [max_events]Timed = undefined,
    len: usize = 0,
    cursor: usize = 0,
    previous_at: u64 = 0,
    active: ?Active = null,
    button_release: ?ButtonRelease = null,
    button_releases: [button_count]?u64 = @splat(null),
    now_ns: u64 = 0,
    pub fn parse(self: *Script, text: []const u8) !void {
        var lines = std.mem.tokenizeScalar(u8, text, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;
            if (self.len == max_events) self.compact();
            if (self.len == max_events) return error.TooManyEvents;
            const timed = try parseLine(line);
            if (self.len > 0 and timed.at_ns < self.previous_at) return error.OutOfOrder;
            self.previous_at = timed.at_ns;
            self.events[self.len] = timed;
            self.len += 1;
        }
    }
    /// Schedule one typed event on the same virtual-time queue as a script.
    /// Pending events stay ordered; equal-time events retain insertion order.
    pub fn schedule(self: *Script, timed: Timed) !void {
        if (timed.at_ns < self.now_ns) return error.InputInPast;
        if (self.len == max_events) self.compact();
        if (self.len == max_events) return error.TooManyEvents;
        var position = self.cursor;
        while (position < self.len and self.events[position].at_ns <= timed.at_ns) : (position += 1) {}
        var end = self.len;
        while (end > position) : (end -= 1) {
            self.events[end] = self.events[end - 1];
        }
        self.events[position] = timed;
        self.len += 1;
        self.previous_at = @max(self.previous_at, timed.at_ns);
    }

    /// The virtual time of the next thing `dispatch` would do: a queued
    /// event, a held button's release, or a gesture's next frame. Null when
    /// nothing is left, so a run may go as wide as its other edges allow
    /// (RA8EMU-1120).
    pub fn nextDue(self: *const Script) ?u64 {
        var due: ?u64 = null;
        if (self.cursor < self.len) due = self.events[self.cursor].at_ns;
        for (self.button_releases) |maybe_at| {
            if (maybe_at) |at_ns| due = earlier(due, at_ns);
        }
        if (self.active) |active| due = earlier(due, switch (active) {
            .swipe => |swipe| swipe.next,
            .longpress => |press| press.next,
        });
        return due;
    }

    /// The landing observer (slice 16): called once per queued event as it
    /// applies, with the event and its own scheduled time. Gesture frames
    /// the event generates later stay derived: the queued event replays them.
    pub const Landing = struct {
        context: *anyopaque,
        notify: *const fn (context: *anyopaque, event: Event, at_ns: u64) void,
    };

    pub fn dispatch(self: *Script, now_ns: u64, panel: *gt911.Panel, pins: *gpio.Gpio, input: *host.Input) void {
        return self.dispatchObserved(now_ns, panel, pins, input, null);
    }

    pub fn dispatchObserved(
        self: *Script,
        now_ns: u64,
        panel: *gt911.Panel,
        pins: *gpio.Gpio,
        input: *host.Input,
        observer: ?*const Landing,
    ) void {
        // Script times are absolute virtual board time, as the doc says:
        // "at 2s" is 2 s after reset, wherever the first boundary lands.
        const elapsed = now_ns;
        self.now_ns = @max(self.now_ns, elapsed);
        self.releaseDueButton(elapsed, panel, pins, input);
        while (self.cursor < self.len and self.events[self.cursor].at_ns <= elapsed) : (self.cursor += 1) {
            const timed = self.events[self.cursor];
            if (observer) |observed| observed.notify(observed.context, timed.event, timed.at_ns);
            self.applyEvent(timed, panel, pins, input);
        }
        self.stepActive(elapsed, panel, input);
    }

    fn compact(self: *Script) void {
        if (self.cursor == 0) return;
        const remaining = self.len - self.cursor;
        if (remaining > 0) {
            std.mem.copyForwards(Timed, self.events[0..remaining], self.events[self.cursor..self.len]);
        }
        self.len = remaining;
        self.cursor = 0;
        self.previous_at = if (self.len > 0) self.events[self.len - 1].at_ns else 0;
    }

    fn syncButtonRelease(self: *Script) void {
        var earliest: ?ButtonRelease = null;
        for (self.button_releases, 0..) |maybe_at, idx| {
            const at_ns = maybe_at orelse continue;
            if (earliest == null or at_ns < earliest.?.at_ns) {
                earliest = .{ .at_ns = at_ns, .button_id = @fromBackingInt(@as(u1, @intCast(idx))) };
            }
        }
        self.button_release = earliest;
    }

    fn releaseDueButton(self: *Script, elapsed: u64, panel: *gt911.Panel, pins: *gpio.Gpio, input: *host.Input) void {
        var changed = false;
        for (&self.button_releases, 0..) |*slot, idx| {
            const at_ns = slot.* orelse continue;
            if (elapsed < at_ns) continue;
            input.feedLine(panel, pins, switchLine(@fromBackingInt(@as(u1, @intCast(idx))), false));
            slot.* = null;
            changed = true;
        }
        if (changed) self.syncButtonRelease();
    }

    fn applyEvent(self: *Script, timed: Timed, panel: *gt911.Panel, pins: *gpio.Gpio, input: *host.Input) void {
        switch (timed.event) {
            .tap => |point| queuePoint(panel, input, point),
            .longpress => |press| {
                self.active = .{ .longpress = .{
                    .point = press.point,
                    .start = timed.at_ns,
                    .duration = press.duration_ns,
                    .next = timed.at_ns + frame_ns,
                } };
                queuePoint(panel, input, press.point);
            },
            .swipe => |swipe| {
                self.active = .{ .swipe = .{
                    .from = swipe.from,
                    .to = swipe.to,
                    .start = timed.at_ns,
                    .duration = swipe.duration_ns,
                    .next = timed.at_ns + frame_ns,
                } };
                queuePoint(panel, input, swipe.from);
            },
            .button => |button| {
                input.feedLine(panel, pins, switchLine(button.button_id, button.down));
                const slot = &self.button_releases[@backingInt(button.button_id)];
                slot.* = if (button.down) timed.at_ns + button_press_ns else null;
                self.syncButtonRelease();
            },
        }
    }

    fn stepActive(self: *Script, elapsed: u64, panel: *gt911.Panel, input: *host.Input) void {
        const active = &(self.active orelse return);
        switch (active.*) {
            .swipe => |*swipe| self.stepSwipe(elapsed, swipe, panel, input),
            .longpress => |*press| self.stepLongpress(elapsed, press, panel, input),
        }
    }

    fn stepSwipe(self: *Script, elapsed: u64, swipe: anytype, panel: *gt911.Panel, input: *host.Input) void {
        if (elapsed < swipe.next) return;
        const passed = @min(elapsed - swipe.start, swipe.duration);
        queuePoint(panel, input, interpolate(swipe.from, swipe.to, passed, swipe.duration));
        if (passed == swipe.duration) self.active = null else swipe.next += frame_ns;
    }

    fn stepLongpress(self: *Script, elapsed: u64, press: anytype, panel: *gt911.Panel, input: *host.Input) void {
        if (elapsed < press.next) return;
        if (elapsed - press.start >= press.duration) {
            self.active = null;
            return;
        }
        queuePoint(panel, input, press.point);
        press.next += frame_ns;
    }
};
fn queuePoint(panel: *gt911.Panel, input: *host.Input, point: gt911.Contact) void {
    panel.queue(point) catch {
        input.refused += 1;
    };
}

const frame_ns: u64 = 50_000_000;
fn earlier(due: ?u64, at: u64) u64 {
    return if (due) |known| @min(known, at) else at;
}
fn switchLine(which: Button, down: bool) []const u8 {
    return switch (which) {
        .sw1 => if (down) "sw1 down" else "sw1 up",
        .sw2 => if (down) "sw2 down" else "sw2 up",
    };
}
const button_press_ns: u64 = 100_000_000;
fn interpolate(from: gt911.Contact, to: gt911.Contact, elapsed: u64, duration_ns: u64) gt911.Contact {
    if (duration_ns == 0) return to;
    const progress: i64 = @intCast(elapsed);
    const duration_ns_i64: i64 = @intCast(duration_ns);
    const x = @as(i64, from.x) + @divTrunc((@as(i64, to.x) - from.x) * progress, duration_ns_i64);
    const y = @as(i64, from.y) + @divTrunc((@as(i64, to.y) - from.y) * progress, duration_ns_i64);
    return .{ .x = @intCast(x), .y = @intCast(y) };
}
fn parseLine(line: []const u8) !Timed {
    var words = std.mem.tokenizeScalar(u8, line, ' ');
    if (!std.mem.eql(u8, words.next() orelse return error.InvalidScript, "at")) return error.InvalidScript;
    const at = try duration(words.next() orelse return error.InvalidScript);
    const verb = words.next() orelse return error.InvalidScript;
    var result: Event = undefined;
    if (std.mem.eql(u8, verb, "tap")) {
        result = .{ .tap = .{ .x = try number(words.next()), .y = try number(words.next()) } };
    } else if (std.mem.eql(u8, verb, "swipe")) {
        result = .{
            .swipe = .{
                .from = .{ .x = try number(words.next()), .y = try number(words.next()) },
                .to = .{ .x = try number(words.next()), .y = try number(words.next()) },
                .duration_ns = try duration(words.next() orelse return error.InvalidScript),
            },
        };
    } else if (std.mem.eql(u8, verb, "longpress")) {
        result = .{
            .longpress = .{
                .point = .{ .x = try number(words.next()), .y = try number(words.next()) },
                .duration_ns = try duration(words.next() orelse return error.InvalidScript),
            },
        };
    } else if (std.mem.eql(u8, verb, "button")) {
        const name = words.next() orelse return error.InvalidScript;
        if (std.mem.eql(u8, name, "power") or std.mem.eql(u8, name, "sw1")) {
            result = .{ .button = .{ .down = true, .button_id = .sw1 } };
        } else if (std.mem.eql(u8, name, "sw2")) {
            result = .{ .button = .{ .down = true, .button_id = .sw2 } };
        } else return error.InvalidScript;
    } else return error.InvalidScript;
    if (words.next() != null) return error.InvalidScript;
    return .{ .at_ns = at, .event = result };
}
fn number(token: ?[]const u8) !u16 {
    return std.fmt.parseInt(u16, token orelse return error.InvalidScript, 10);
}
fn duration(token: []const u8) !u64 {
    const ms = std.mem.endsWith(u8, token, "ms");
    const seconds = std.mem.endsWith(u8, token, "s") and !ms;
    if (!ms and !seconds) return error.InvalidScript;
    const digits = token[0 .. token.len - if (ms) @as(usize, 2) else 1];
    return std.math.mul(
        u64,
        try std.fmt.parseInt(u64, digits, 10),
        if (ms) 1_000_000 else 1_000_000_000,
    ) catch error.InvalidScript;
}

const test_switches = [_]user_switch.Switch{
    .{ .name = "sw1", .port = 0, .pin = 9, .irq = 13 },
    .{ .name = "sw2", .port = 0, .pin = 8, .irq = 12 },
};

fn testPulledSwitches() gpio.Gpio {
    var pins = gpio.Gpio.init();
    for (test_switches) |one| {
        pins.pullUp(one.port, one.pin);
    }
    return pins;
}

test "timed tap dispatches when virtual time reaches it" {
    var events = Script{};
    try events.parse("at 2s tap 300 400\n");
    var panel = gt911.Panel{};
    var pins = gpio.Gpio.init();
    var input = host.Input{};
    events.dispatch(100, &panel, &pins, &input);
    try std.testing.expectEqual(@as(usize, 0), panel.queued_len);
    events.dispatch(2_000_000_100, &panel, &pins, &input);
    try std.testing.expectEqual(@as(usize, 1), panel.queued_len);
    try std.testing.expectEqual(gt911.Contact{ .x = 300, .y = 400 }, firmwareReport(&panel).?);
    try std.testing.expectEqual(@as(u32, 1), panel.reported);
}

test "swipe emits intermediate panel reports over its duration" {
    var events = Script{};
    try events.parse("at 0s swipe 900 700 100 700 250ms\n");
    var panel = gt911.Panel{};
    var pins = gpio.Gpio.init();
    var input = host.Input{};
    events.dispatch(0, &panel, &pins, &input);
    events.dispatch(50_000_000, &panel, &pins, &input);
    try std.testing.expectEqual(gt911.Contact{ .x = 740, .y = 700 }, panel.queued[1]);
    events.dispatch(100_000_000, &panel, &pins, &input);
    events.dispatch(150_000_000, &panel, &pins, &input);
    events.dispatch(200_000_000, &panel, &pins, &input);
    events.dispatch(250_000_000, &panel, &pins, &input);
    try std.testing.expectEqual(gt911.Contact{ .x = 100, .y = 700 }, panel.queued[5]);
    var last: ?gt911.Contact = null;
    while (firmwareReport(&panel)) |point| {
        last = point;
    }
    try std.testing.expectEqual(gt911.Contact{ .x = 100, .y = 700 }, last.?);
    try std.testing.expectEqual(@as(u32, 6), panel.reported);
}

test "longpress repeats contact reports until the release time" {
    var events = Script{};
    try events.parse("at 0s longpress 500 500 150ms\n");
    var panel = gt911.Panel{};
    var pins = gpio.Gpio.init();
    var input = host.Input{};
    events.dispatch(0, &panel, &pins, &input);
    events.dispatch(50_000_000, &panel, &pins, &input);
    events.dispatch(100_000_000, &panel, &pins, &input);
    try std.testing.expectEqual(@as(usize, 3), panel.queued_len);
    events.dispatch(150_000_000, &panel, &pins, &input);
    try std.testing.expectEqual(@as(usize, 3), panel.queued_len);
    while (firmwareReport(&panel)) |_| {}
    try std.testing.expectEqual(@as(u32, 3), panel.reported);
    try std.testing.expectEqual(@as(u32, 3), panel.acked);
}

test "power button maps to active-low SW1" {
    var events = Script{};
    try events.parse("at 0s button power\n");
    var panel = gt911.Panel{};
    var pins = testPulledSwitches();
    var input = host.Input{ .switches = &test_switches };
    events.dispatch(0, &panel, &pins, &input);
    try std.testing.expect(!pins.pinLevel(test_switches[0].port, test_switches[0].pin));
    events.dispatch(100_000_000, &panel, &pins, &input);
    try std.testing.expect(pins.pinLevel(test_switches[0].port, test_switches[0].pin));
}

test "script rejects out-of-order event times" {
    var events = Script{};
    try std.testing.expectError(error.OutOfOrder, events.parse("at 2s tap 3 4\nat 1s tap 5 6\n"));
}

fn firmwareReport(panel: *gt911.Panel) ?gt911.Contact {
    var status_byte: [1]u8 = undefined;
    panel.pointer = gt911.reg.status;
    _ = panel.read(&status_byte);
    if (status_byte[0] & gt911.status.ready == 0) return null;
    var record: [gt911.record.bytes]u8 = undefined;
    panel.pointer = gt911.reg.point0;
    _ = panel.read(&record);
    panel.pointer = gt911.reg.status;
    panel.taken = gt911.pointer_bytes;
    panel.write(0);
    return .{ .x = @as(u16, record[2]) << 8 | record[1], .y = @as(u16, record[4]) << 8 | record[3] };
}

test "event bodies encode to fixed little-endian bytes" {
    var buf: [max_body_len]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);

    try encodeBody(&writer, .{ .tap = .{ .x = 0x1234, .y = 0x5678 } });
    try std.testing.expectEqualSlices(u8, &.{ 1, 0x34, 0x12, 0x78, 0x56 }, writer.buffered());

    writer = .fixed(&buf);
    try encodeBody(&writer, .{ .button = .{ .down = true, .button_id = .sw2 } });
    try std.testing.expectEqualSlices(u8, &.{ 4, 1, 1 }, writer.buffered());

    writer = .fixed(&buf);
    const swipe: Event = .{ .swipe = .{
        .from = .{ .x = 1, .y = 2 },
        .to = .{ .x = 3, .y = 4 },
        .duration_ns = 0xAABBCCDD11223344,
    } };
    try encodeBody(&writer, swipe);
    try std.testing.expectEqualSlices(u8, &.{
        2,    1,    0x00, 2,    0x00, 3,    0x00, 4,    0x00,
        0x44, 0x33, 0x22, 0x11, 0xDD, 0xCC, 0xBB, 0xAA,
    }, writer.buffered());

    writer = .fixed(&buf);
    try encodeBody(&writer, .{ .longpress = .{ .point = .{ .x = 9, .y = 8 }, .duration_ns = 1 } });
    try std.testing.expectEqualSlices(u8, &.{ 3, 9, 0x00, 8, 0x00, 1, 0, 0, 0, 0, 0, 0, 0 }, writer.buffered());
}

const LandingCapture = struct {
    var seen: [8]struct { tag: u8, at_ns: u64 } = undefined;
    var seen_len: usize = 0;
    fn notify(context: *anyopaque, event: Event, at_ns: u64) void {
        _ = context;
        const tag: u8 = switch (event) {
            .tap => 1,
            .swipe => 2,
            .longpress => 3,
            .button => 4,
        };
        seen[seen_len] = .{ .tag = tag, .at_ns = at_ns };
        seen_len += 1;
    }
};

test "dispatch reports each queued event to the landing observer" {
    var events = Script{};
    try events.parse("at 1s tap 3 4\nat 2s button sw2\n");
    var panel = gt911.Panel{};
    var pins = gpio.Gpio{};
    var input = host.Input{};
    const landing = Script.Landing{ .context = undefined, .notify = LandingCapture.notify };
    events.dispatchObserved(3_000_000_000, &panel, &pins, &input, &landing);
    try std.testing.expectEqual(@as(usize, 2), LandingCapture.seen_len);
    try std.testing.expectEqual(@as(u64, 1_000_000_000), LandingCapture.seen[0].at_ns);
    try std.testing.expectEqual(@as(u8, 1), LandingCapture.seen[0].tag);
    try std.testing.expectEqual(@as(u64, 2_000_000_000), LandingCapture.seen[1].at_ns);
    try std.testing.expectEqual(@as(u8, 4), LandingCapture.seen[1].tag);
}

test "overlapping sw1 and sw2 presses each release on their own schedule" {
    var events = Script{};
    try events.parse("at 0ms button sw1\nat 50ms button sw2\n");
    var panel = gt911.Panel{};
    var pins = testPulledSwitches();
    var input = host.Input{ .switches = &test_switches };

    events.dispatch(0, &panel, &pins, &input);
    try std.testing.expect(!pins.pinLevel(test_switches[0].port, test_switches[0].pin));
    try std.testing.expect(pins.pinLevel(test_switches[1].port, test_switches[1].pin));

    events.dispatch(50_000_000, &panel, &pins, &input);
    try std.testing.expect(!pins.pinLevel(test_switches[0].port, test_switches[0].pin));
    try std.testing.expect(!pins.pinLevel(test_switches[1].port, test_switches[1].pin));

    // At 100ms, sw1 releases while sw2 stays pressed until 150ms.
    events.dispatch(100_000_000, &panel, &pins, &input);
    try std.testing.expect(pins.pinLevel(test_switches[0].port, test_switches[0].pin));
    try std.testing.expect(!pins.pinLevel(test_switches[1].port, test_switches[1].pin));
    try std.testing.expectEqual(@as(?u64, 150_000_000), events.nextDue());

    events.dispatch(150_000_000, &panel, &pins, &input);
    try std.testing.expect(pins.pinLevel(test_switches[0].port, test_switches[0].pin));
    try std.testing.expect(pins.pinLevel(test_switches[1].port, test_switches[1].pin));
    try std.testing.expectEqual(@as(?u64, null), events.nextDue());
}

test "script compacts consumed events so more than max_events can be scheduled over a run" {
    var events = Script{};
    var panel = gt911.Panel{};
    var pins = gpio.Gpio.init();
    var input = host.Input{};
    var i: u64 = 0;
    while (i < max_events + 64) : (i += 1) {
        try events.schedule(.{ .at_ns = i * 1_000_000, .event = .{ .tap = .{ .x = @intCast(i), .y = 1 } } });
        events.dispatch(i * 1_000_000, &panel, &pins, &input);
        _ = firmwareReport(&panel);
    }
    try std.testing.expectEqual(@as(u32, max_events + 64), panel.reported);
}
