//! `ctl events [--topic uart|stop|session]... [--until TEXT] [--timeout D]`
//! (RA8EMU-757): subscribe, run the core in budget chunks and print each
//! event as it arrives. Exit 0 once TEXT appears in the UART output (or at
//! the timeout when no TEXT was given), 1 on a timeout while waiting for
//! TEXT or on any stop that is not the end of a chunk. `--topic session`
//! prints session events, such as ThreadX module loads (RA8EMU-1139).
const std = @import("std");

const Client = @import("client.zig").Client;
const out = @import("print.zig");
const proto = @import("ra8_rpc").session.rpc;

/// Instructions per run call; small enough that the server's event queue
/// (128 events) holds a chunk's UART output.
pub const chunk = 100_000;
/// The longest TEXT, which bounds the carried-over UART window.
const max_until = 256;

pub const Options = struct {
    uart: bool = false,
    stop: bool = false,
    session: bool = false,
    until: ?[]const u8 = null,
    timeout_ms: i64 = 10_000,
};

pub fn parse(args: []const []const u8) !Options {
    var options: Options = .{};
    var index: usize = 0;
    while (index < args.len) : (index += 2) {
        if (index + 1 >= args.len) return error.BadArguments;
        try applyOption(&options, args[index], args[index + 1]);
    }
    if (!options.uart and !options.stop and !options.session) options.uart = true;
    if (options.until != null) options.uart = true;
    return options;
}

fn applyOption(options: *Options, name: []const u8, value: []const u8) !void {
    if (std.mem.eql(u8, name, "--topic")) {
        const topic = std.meta.stringToEnum(enum { uart, stop, session }, value) orelse return error.UnknownTopic;
        switch (topic) {
            .uart => options.uart = true,
            .stop => options.stop = true,
            .session => options.session = true,
        }
        return;
    }
    if (std.mem.eql(u8, name, "--until")) {
        if (value.len == 0 or value.len > max_until) return error.BadUntil;
        options.until = value;
        return;
    }
    if (std.mem.eql(u8, name, "--timeout")) {
        options.timeout_ms = try parseDuration(value);
        return;
    }
    return error.BadArguments;
}

/// `500ms`, `30s`, or a bare number of seconds.
pub fn parseDuration(word: []const u8) !i64 {
    const ms = std.mem.endsWith(u8, word, "ms");
    const digits = if (ms)
        word[0 .. word.len - 2]
    else if (std.mem.endsWith(u8, word, "s"))
        word[0 .. word.len - 1]
    else
        word;
    if (digits.len == 0) return error.BadDuration;
    for (digits) |byte| {
        if (!std.ascii.isDigit(byte)) return error.BadDuration;
    }
    const value = std.fmt.parseInt(i64, digits, 10) catch return error.BadDuration;
    const total_ms = if (ms) value else std.math.mul(i64, value, 1000) catch return error.BadDuration;
    if (total_ms <= 0 or total_ms > 86_400_000) return error.BadDuration;
    return total_ms;
}

/// The tail of the UART output, kept so TEXT split across events still matches.
const Window = struct {
    bytes: [2 * max_until]u8 = undefined,
    len: usize = 0,

    fn feed(self: *Window, until: []const u8, data: []const u8) bool {
        for (data) |byte| {
            if (self.len == self.bytes.len) {
                std.mem.copyForwards(u8, self.bytes[0..max_until], self.bytes[max_until..]);
                self.len = max_until;
            }
            self.bytes[self.len] = byte;
            self.len += 1;
            if (std.mem.endsWith(u8, self.bytes[0..self.len], until)) return true;
        }
        return false;
    }
};

/// Run `options` on `client` and return the exit code.
pub fn watch(client: *Client, w: anytype, json: bool, options: Options) !u8 {
    try subscribeTopics(client, options);
    const deadline = client.nowMs() +| options.timeout_ms;
    var window: Window = .{};
    while (client.nowMs() < deadline) {
        _ = try client.call(proto.Ack, proto.Run, .run, .{ .core = .cpu0, .mode = .cont, .budget = chunk });
        if (try pumpChunk(client, w, json, options, deadline, &window)) |code| return code;
    }
    return timedOut(w, json, options);
}

fn subscribeTopics(client: *Client, options: Options) !void {
    if (options.uart) _ = try client.call(
        proto.Ack,
        proto.Subscription,
        .subscribe,
        .{ .core = .cpu0, .topic = .uart },
    );
    if (options.session) _ = try client.call(
        proto.Ack,
        proto.Subscription,
        .subscribe,
        .{ .core = .cpu0, .topic = .session },
    );
    _ = try client.call(proto.Ack, proto.Subscription, .subscribe, .{ .core = .cpu0, .topic = .stop });
}

const EventAction = union(enum) { next, chunk_done, exit: u8 };

fn pumpChunk(client: *Client, w: anytype, json: bool, options: Options, deadline: i64, window: *Window) !?u8 {
    while (true) {
        const now = client.nowMs();
        if (now >= deadline) return try timedOut(w, json, options);
        const sent = try client.event(deadline - now) orelse return try timedOut(w, json, options);
        switch (try handleEvent(w, json, options, window, sent)) {
            .next => {},
            .chunk_done => return null,
            .exit => |code| return code,
        }
    }
}

fn handleEvent(w: anytype, json: bool, options: Options, window: *Window, sent: anytype) !EventAction {
    if (sent.topic == @backingInt(proto.Topic.uart)) {
        const uart = try proto.decode(proto.Uart, sent.payload);
        try out.uart(w, json, uart);
        if (options.until) |until| {
            if (window.feed(until, uart.bytes)) return .{ .exit = 0 };
        }
        return .next;
    }
    if (sent.topic == @backingInt(proto.Topic.session)) {
        const event = try proto.decode(proto.SessionEvent, sent.payload);
        // Every chunk ends in a stop; the stop topic already covers those.
        if (event.kind != .stopped and event.kind != .paused) try out.session(w, json, event);
        return .next;
    }
    if (sent.topic != @backingInt(proto.Topic.stop)) return .next;
    const stop = try proto.decode(proto.Stopped, sent.payload);
    if (stop.reason == .count) {
        if (options.stop) try out.stopped(w, json, stop);
        return .chunk_done;
    }
    try out.stopped(w, json, stop);
    return .{ .exit = 1 };
}

fn timedOut(w: anytype, json: bool, options: Options) !u8 {
    const until = options.until orelse return 0;
    try out.timeout(w, json, until);
    return 1;
}

test "ctl events parse handles topics, until, timeout, and rejects bad syntax" {
    const defaults = try parse(&.{});
    try std.testing.expect(defaults.uart and !defaults.stop and !defaults.session);
    try std.testing.expectEqual(@as(i64, 10_000), defaults.timeout_ms);

    const custom = try parse(&.{ "--topic", "stop", "--topic", "session", "--until", "READY", "--timeout", "250ms" });
    try std.testing.expect(custom.uart and custom.stop and custom.session);
    try std.testing.expectEqualStrings("READY", custom.until.?);
    try std.testing.expectEqual(@as(i64, 250), custom.timeout_ms);

    try std.testing.expectError(error.BadArguments, parse(&.{"--topic"}));
    try std.testing.expectError(error.BadArguments, parse(&.{ "--bogus", "1" }));
    try std.testing.expectError(error.UnknownTopic, parse(&.{ "--topic", "audio" }));
    try std.testing.expectError(error.BadUntil, parse(&.{ "--until", "" }));
    const too_long: [max_until + 1]u8 = @splat('a');
    try std.testing.expectError(error.BadUntil, parse(&.{ "--until", &too_long }));
}

test "ctl events parseDuration enforces strict digits, single unit suffix, and 24h cap" {
    try std.testing.expectEqual(@as(i64, 500), try parseDuration("500ms"));
    try std.testing.expectEqual(@as(i64, 30_000), try parseDuration("30s"));
    try std.testing.expectEqual(@as(i64, 30_000), try parseDuration("30"));
    try std.testing.expectEqual(@as(i64, 86_400_000), try parseDuration("86400s"));
    for ([_][]const u8{ "", "0", "0ms", "-5s", "+5s", "5_0ms", "5sss", "ms", "s", "86401s", "86400001ms" }) |bad| {
        try std.testing.expectError(error.BadDuration, parseDuration(bad));
    }
}

test "ctl events Window matches across splits and compaction, and handleEvent classifies stops" {
    var win: Window = .{};
    const filler: [max_until]u8 = @splat('x');
    try std.testing.expect(!win.feed("OK!", &filler));
    try std.testing.expect(!win.feed("OK!", &filler));
    try std.testing.expect(!win.feed("OK!", "O"));
    try std.testing.expect(win.feed("OK!", "K!"));

    var out_buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out_buf.deinit();
    var uart_wire: [64]u8 = undefined;
    const uart_bytes = try proto.encode(proto.Uart, .{ .core = .cpu0, .channel = 0, .virtual_ns = 0, .bytes = "OK!" }, &uart_wire);
    var win2: Window = .{};
    const act = try handleEvent(
        &out_buf.writer,
        false,
        .{ .uart = true, .until = "OK!" },
        &win2,
        .{ .topic = @backingInt(proto.Topic.uart), .payload = uart_bytes },
    );
    try std.testing.expectEqual(EventAction{ .exit = 0 }, act);

    var stop_wire: [64]u8 = undefined;
    const cnt_bytes = try proto.encode(proto.Stopped, .{ .core = .cpu0, .reason = .count, .address = 0x100, .detail = 0 }, &stop_wire);
    try std.testing.expectEqual(
        EventAction.chunk_done,
        try handleEvent(
            &out_buf.writer,
            false,
            .{},
            &win2,
            .{ .topic = @backingInt(proto.Topic.stop), .payload = cnt_bytes },
        ),
    );
    const brk_bytes = try proto.encode(proto.Stopped, .{ .core = .cpu0, .reason = .breakpoint, .address = 0x100, .detail = 0 }, &stop_wire);
    try std.testing.expectEqual(
        EventAction{ .exit = 1 },
        try handleEvent(
            &out_buf.writer,
            false,
            .{},
            &win2,
            .{ .topic = @backingInt(proto.Topic.stop), .payload = brk_bytes },
        ),
    );
    try std.testing.expectEqual(@as(u8, 0), try timedOut(&out_buf.writer, false, .{}));
    try std.testing.expectEqual(@as(u8, 1), try timedOut(&out_buf.writer, false, .{ .until = "DONE" }));
}
