//! One gdb connection, served: bytes in through the packet reader, each
//! packet answered by the dispatcher, each reply framed and sent, and a
//! reply gdb asks for again (`-`) sent again.
//!
//! The connection ends on `D` (detach, answered OK), `k` (kill, which gets
//! no reply) or the other end closing. Requests are answered one at a time.
//! An interrupt (0x03) sent while a resume runs is picked up between run
//! chunks by the session's poll (src/interfaces/gdb/rsp/poll.zig), not here.
//! What firmware printed through ITM port 0 during a resume goes out as
//! `O` packets just before its stop reply (src/interfaces/gdb/rsp/console.zig).
const std = @import("std");

const console = @import("console.zig");
const memmap = @import("ra8_chip").core.memmap;
const packet = @import("packet.zig");
const ra8_chip = @import("ra8_chip");
const ra8_session = @import("ra8_session");
const rsp_dispatch = @import("dispatch.zig");
const rsp_poll = @import("poll.zig");
const sock_ready = @import("ra8_host").sock.ready;
const test_ram = @import("test_ram.zig");

pub const limits = struct {
    /// One byte per read so a queued `0x03` interrupt stays in the socket for
    /// `rsp_poll.Socket` to detect while a resume runs.
    pub const chunk: usize = 1;
    /// A framed reply: every payload byte escaped, plus `$`, `#` and the sum.
    pub const framed: usize = rsp_dispatch.packet_size * 2 + 4;
};

/// How the connection ended.
pub const End = enum { detached, killed, closed };

const LiveConsole = struct {
    writer: *std.Io.Writer,
    live: *rsp_dispatch.zig_run.Target,
    sub_id: ?usize,
    framed: []u8,

    fn flush(ctx: *anyopaque) void {
        const self: *LiveConsole = @ptrCast(@alignCast(ctx));
        self.flushNow() catch |err| std.log.debug("gdb rsp: live console flush failed: {s}", .{@errorName(err)});
    }

    fn flushNow(self: *LiveConsole) !void {
        const port = self.live.session.itmPort(self.live.session.currentCore()) catch return;
        try console.send(self.writer, port, self.framed);
        if (self.sub_id) |id| try console.sendUart(self.writer, self.live.session, id, self.framed);
        try self.writer.flush();
    }
};

fn armLiveConsole(
    dispatch: rsp_dispatch.Dispatch,
    request: []const u8,
    detach: bool,
    writer: *std.Io.Writer,
    uart_sub: ?usize,
    framed: []u8,
    lc: *LiveConsole,
) bool {
    if (detach or !console.resumes(request)) return false;
    const live = dispatch.zig orelse return false;
    lc.* = .{ .writer = writer, .live = live, .sub_id = uart_sub, .framed = framed };
    live.live_out = .{ .context = lc, .flushFn = LiveConsole.flush };
    return true;
}

fn disarmLiveConsole(dispatch: rsp_dispatch.Dispatch, hooked: bool) void {
    if (!hooked) return;
    if (dispatch.zig) |live| live.live_out = null;
}

fn handlePacket(
    dispatch: rsp_dispatch.Dispatch,
    request: []const u8,
    payload: []u8,
    framed: []u8,
    last: *[]const u8,
    writer: *std.Io.Writer,
    uart_sub: ?usize,
) !?End {
    try writer.writeByte(packet.ack);
    try writer.flush();
    if (std.mem.eql(u8, request, "k")) return .killed;
    const detach = request.len > 0 and request[0] == 'D';
    var live_console: LiveConsole = undefined;
    const hooked = armLiveConsole(dispatch, request, detach, writer, uart_sub, framed, &live_console);
    defer disarmLiveConsole(dispatch, hooked);
    const reply = if (detach) "OK" else dispatch.answer(request, payload) catch |err| switch (err) {
        error.NoSpace => "E00",
    };
    if (hooked) try live_console.flushNow();
    if (request.len > 0 and request[0] == 'R' and reply.len == 0) return null;
    last.* = try packet.frame(framed, reply);
    try writer.writeAll(last.*);
    return if (detach) .detached else null;
}

fn handleEvent(
    dispatch: rsp_dispatch.Dispatch,
    event: packet.Event,
    payload: []u8,
    framed: []u8,
    last: *[]const u8,
    writer: *std.Io.Writer,
    uart_sub: ?usize,
) !?End {
    return switch (event) {
        .ack, .interrupt => null,
        .resend => {
            try writer.writeAll(last.*);
            return null;
        },
        .corrupt, .overflow => {
            try writer.writeByte(packet.resend);
            return null;
        },
        .packet => |request| handlePacket(dispatch, request, payload, framed, last, writer, uart_sub),
    };
}

/// Serve one connection until it ends.
pub fn serve(dispatch: rsp_dispatch.Dispatch, reader: *std.Io.Reader, writer: *std.Io.Writer) !End {
    var incoming: [rsp_dispatch.packet_size]u8 = undefined;
    var wire = packet.Reader.init(&incoming);
    var payload: [rsp_dispatch.packet_size]u8 = undefined;
    var framed: [limits.framed]u8 = undefined;
    var last: []const u8 = &.{};
    const uart_sub: ?usize = if (dispatch.zig) |live| live.session.subscribe() catch null else null;
    defer if (uart_sub) |id| {
        if (dispatch.zig) |live| live.session.unsubscribe(id);
    };
    defer writer.flush() catch |err| {
        std.log.warn("gdb rsp: final flush failed: {s}", .{@errorName(err)});
    };
    while (true) {
        try writer.flush();
        const byte = reader.takeByte() catch |err| switch (err) {
            error.EndOfStream => return .closed,
            else => |e| return e,
        };
        const event = wire.push(byte) orelse continue;
        if (try handleEvent(dispatch, event, &payload, &framed, &last, writer, uart_sub)) |end| return end;
    }
}

fn open(rig: *test_ram.Rig) !void {
    rig.wire();
    try rig.view().write(memmap.sram_base, &[_]u8{ 0xca, 0xfe });
}

/// `payloads` framed the way gdb sends them, with `extra` after.
fn testWire(buffer: []u8, payloads: []const []const u8, extra: []const u8) ![]const u8 {
    var at: usize = 0;
    for (payloads) |payload| {
        at += (try packet.frame(buffer[at..], payload)).len;
    }
    @memcpy(buffer[at..][0..extra.len], extra);
    return buffer[0 .. at + extra.len];
}

fn play(rig: *test_ram.Rig, input: []const u8, sent: *std.Io.Writer.Allocating) !End {
    var reader: std.Io.Reader = .fixed(input);
    return serve(.{ .view = rig.view() }, &reader, &sent.writer);
}

// Each packet is acknowledged and answered, and D ends the connection.
test "packets are acknowledged and answered until detach" {
    var rig: test_ram.Rig = .{};
    try open(&rig);
    var buffer: [128]u8 = undefined;
    const input = try testWire(&buffer, &.{ "m22000000,2", "D" }, "");
    var sent: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer sent.deinit();
    try std.testing.expectEqual(End.detached, try play(&rig, input, &sent));
    try std.testing.expectEqualStrings("+$cafe#8f+$OK#9a", sent.written());
}

// A `-` gets the last reply again; a bad checksum gets `-`; k ends silently.
test "resend, a corrupt packet, and kill" {
    var rig: test_ram.Rig = .{};
    try open(&rig);
    var buffer: [128]u8 = undefined;
    const input = try testWire(&buffer, &.{"qAttached"}, "-$m0,1#00$k#6b");
    var sent: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer sent.deinit();
    try std.testing.expectEqual(End.killed, try play(&rig, input, &sent));
    try std.testing.expectEqualStrings("+$1#31$1#31-+", sent.written());
}

// The stream running dry ends the connection as closed.
test "the other end closing" {
    var rig: test_ram.Rig = .{};
    try open(&rig);
    var sent: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer sent.deinit();
    try std.testing.expectEqual(End.closed, try play(&rig, "+", &sent));
    try std.testing.expectEqual(@as(usize, 0), sent.written().len);
}

const FlushProbe = struct {
    writer: std.Io.Writer,
    sent_ack: bool = false,
    observed_during_run: bool = false,

    fn drain(writer: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *FlushProbe = @fieldParentPtr("writer", writer);
        if (std.mem.indexOfScalar(u8, writer.buffered(), packet.ack) != null) self.sent_ack = true;
        writer.end = 0;
        var consumed = data[data.len - 1].len * splat;
        for (data[0 .. data.len - 1]) |part| {
            consumed += part.len;
        }
        return consumed;
    }
    fn check(context: *anyopaque) bool {
        const self: *FlushProbe = @ptrCast(@alignCast(context));
        self.observed_during_run = self.sent_ack;
        return true;
    }
    fn now(_: *anyopaque) u64 {
        return 0;
    }
};

test "a resume ACK reaches the client before execution asks for an interrupt" {
    var rig: test_ram.Rig = .{};
    rig.wire();
    try rig.view().write(memmap.sram_base, &.{ 0xFE, 0xE7 });
    try rig.view().setRegister(.pc, memmap.sram_base);
    try rig.view().setRegister(.xpsr, ra8_chip.core.cpu.regs.xpsr_bits.thumb);
    var machine: ra8_session.stop_machine.Machine = .{};
    var live: ra8_session.api.Session = .{
        .live = .{
            .core = .{ .cpu = &rig.cpu },
            .machine = &machine,
            .budget = 8,
        },
    };
    var out: [256]u8 = undefined;
    var probe: FlushProbe = .{ .writer = .{ .buffer = &out, .vtable = &.{ .drain = FlushProbe.drain } } };
    var target: rsp_dispatch.zig_run.Target = .{
        .session = &live,
        .poll = .{ .context = &probe, .check = FlushProbe.check },
        .wall = .{ .context = &probe, .nowFn = FlushProbe.now },
    };
    var input: [64]u8 = undefined;
    var reader: std.Io.Reader = .fixed(try testWire(&input, &.{ "c", "D" }, ""));
    try std.testing.expectEqual(End.detached, try serve(.{ .zig = &target }, &reader, &probe.writer));
    try std.testing.expect(probe.observed_during_run);
}

test "oversized memory read returns E00 without dropping the GDB connection" {
    var rig: test_ram.Rig = .{};
    try open(&rig);
    var buffer: [128]u8 = undefined;
    const input = try testWire(&buffer, &.{ "m22000000,ffff", "qAttached", "D" }, "");
    var sent: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer sent.deinit();
    try std.testing.expectEqual(End.detached, try play(&rig, input, &sent));
    try std.testing.expectEqualStrings("+$E00#a5+$1#31+$OK#9a", sent.written());
}

test "queued 0x03 behind continue packet interrupts .cont cleanly on a live socket" {
    const io = std.testing.io;
    var rig: test_ram.Rig = .{};
    rig.wire();
    try rig.view().write(memmap.sram_base, &.{ 0xFE, 0xE7 });
    try rig.view().setRegister(.pc, memmap.sram_base);
    try rig.view().setRegister(.xpsr, ra8_chip.core.cpu.regs.xpsr_bits.thumb);
    var machine: ra8_session.stop_machine.Machine = .{};
    var live: ra8_session.api.Session = .{
        .live = .{
            .core = .{ .cpu = &rig.cpu },
            .machine = &machine,
            .budget = 8,
        },
    };
    var listener = try (std.Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer listener.deinit(io);
    const client = try listener.socket.address.connect(io, .{ .mode = .stream });
    defer client.close(io);
    const peer = try listener.accept(io);
    defer peer.close(io);
    var socket = rsp_poll.Socket{ .handle = peer.socket.handle, .io = io };
    var probe: FlushProbe = .{ .writer = .{ .buffer = &.{}, .vtable = &.{ .drain = FlushProbe.drain } } };
    var target: rsp_dispatch.zig_run.Target = .{
        .session = &live,
        .poll = socket.poll(),
        .wall = .{ .context = &probe, .nowFn = FlushProbe.now },
    };
    // Queue `$c#63`, Ctrl-C (`0x03`), and `$D#44` together in one write before serve starts.
    try sock_ready.sendAll(io, client.socket.handle, "$c#63\x03$D#44", 1000);
    var in: [limits.chunk]u8 = undefined;
    var out: [limits.framed]u8 = undefined;
    var reader = peer.reader(io, &in);
    var writer = peer.writer(io, &out);
    try std.testing.expectEqual(End.detached, try serve(.{ .zig = &target }, &reader.interface, &writer.interface));
    peer.shutdown(io, .send) catch {};
    var reply: [64]u8 = undefined;
    var client_in = client.reader(io, &reply);
    var got: [64]u8 = undefined;
    const n = try client_in.interface.readSliceShort(&got);
    try std.testing.expect(std.mem.indexOf(u8, got[0..n], "+$T02thread:1;#") != null);
    try std.testing.expect(std.mem.indexOf(u8, got[0..n], "+$OK#9a") != null);
}
