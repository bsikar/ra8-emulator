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
const test_ram = @import("test_ram.zig");

pub const limits = struct {
    /// Bytes the connection's reader buffers per read.
    pub const chunk: usize = 512;
    /// A framed reply: every payload byte escaped, plus `$`, `#` and the sum.
    pub const framed: usize = rsp_dispatch.packet_size * 2 + 4;
};

/// How the connection ended.
pub const End = enum { detached, killed, closed };

fn handlePacket(
    dispatch: rsp_dispatch.Dispatch,
    request: []const u8,
    payload: []u8,
    framed: []u8,
    last: *[]const u8,
    writer: *std.Io.Writer,
) !?End {
    try writer.writeByte(packet.ack);
    try writer.flush();
    if (std.mem.eql(u8, request, "k")) return .killed;
    const detach = request.len > 0 and request[0] == 'D';
    const reply = if (detach) "OK" else dispatch.answer(request, payload) catch |err| switch (err) {
        error.NoSpace => "E00",
    };
    if (dispatch.zig) |live| {
        if (console.resumes(request)) {
            const port = try live.session.itmPort(live.session.currentCore());
            try console.send(writer, port, framed);
        }
    }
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
        .packet => |request| handlePacket(dispatch, request, payload, framed, last, writer),
    };
}

/// Serve one connection until it ends.
pub fn serve(dispatch: rsp_dispatch.Dispatch, reader: *std.Io.Reader, writer: *std.Io.Writer) !End {
    var incoming: [rsp_dispatch.packet_size]u8 = undefined;
    var wire = packet.Reader.init(&incoming);
    var payload: [rsp_dispatch.packet_size]u8 = undefined;
    var framed: [limits.framed]u8 = undefined;
    var last: []const u8 = &.{};
    defer writer.flush() catch |err| {
        std.log.warn("gdb rsp: final flush failed: {s}", .{@errorName(err)});
    };
    while (true) {
        try writer.flush();
        const got = reader.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => return .closed,
            else => |e| return e,
        };
        reader.toss(got.len);
        for (got) |byte| {
            const event = wire.push(byte) orelse continue;
            if (try handleEvent(dispatch, event, &payload, &framed, &last, writer)) |end| return end;
        }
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
