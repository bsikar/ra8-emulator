const std = @import("std");

const ra8_host = @import("ra8_host");

pub const Request = struct { host: []const u8, port: u16, action: Action, address: u32 = 0, length: u16 = 0 };
pub const Action = enum { capabilities, registers, read, halt, step, cont };

pub fn parse(argv: []const []const u8) !Request {
    if (argv.len < 6 or
        !std.mem.eql(u8, argv[1], "ctl") or
        !std.mem.eql(u8, argv[2], "probe")) return error.BadArguments;
    const port = try std.fmt.parseInt(u16, argv[4], 10);
    const action = try parseAction(argv[5]);
    var request = Request{ .host = argv[3], .port = port, .action = action };
    if (action == .read) {
        if (argv.len != 8) return error.BadArguments;
        request.address = try std.fmt.parseInt(u32, argv[6], 0);
        request.length = try std.fmt.parseInt(u16, argv[7], 10);
        if (request.length == 0 or request.length > 256) return error.BadLength;
    } else if (argv.len != 6) return error.BadArguments;
    if (port == 0) return error.BadPort;
    return request;
}

fn parseAction(word: []const u8) !Action {
    const WireAction = enum { capabilities, registers, read, halt, @"resume", step };
    return switch (std.meta.stringToEnum(WireAction, word) orelse return error.UnknownAction) {
        .capabilities => .capabilities,
        .registers => .registers,
        .read => .read,
        .halt => .halt,
        .@"resume" => .cont,
        .step => .step,
    };
}

pub fn run(allocator: std.mem.Allocator, io: std.Io, argv: []const []const u8) !u8 {
    _ = allocator;
    const request = parse(argv) catch |err| {
        std.debug.print(
            "ctl probe: {s}\n" ++
                "usage: ra8_emulator ctl probe HOST PORT capabilities|registers|read ADDRESS " ++
                "LENGTH|halt|step|resume\n",
            .{@errorName(err)},
        );
        return 2;
    };
    var stdout = std.Io.File.stdout().writerStreaming(io, &.{});
    try execute(io, request, &stdout.interface);
    try stdout.interface.flush();
    return 0;
}

/// The inventory adapter uses the same real-board RSP transport as direct probe control.
pub fn execute(io: std.Io, request: Request, output: *std.Io.Writer) !void {
    if (request.action == .capabilities) return executeInner(io, request, output);
    const Result = union(enum) { done: anyerror!void, timeout: anyerror!void };
    var results: [2]Result = undefined;
    var select: std.Io.Select(Result) = .init(io, &results);
    defer _ = select.cancel();
    try select.concurrent(.done, executeInner, .{ io, request, output });
    try select.concurrent(.timeout, deadline, .{io});
    switch (try select.await()) {
        .done => |result| try result,
        .timeout => return error.Timeout,
    }
}

fn deadline(io: std.Io) anyerror!void {
    try io.sleep(.fromSeconds(5), .awake);
}

fn executeInner(io: std.Io, request: Request, output: *std.Io.Writer) anyerror!void {
    if (request.action == .capabilities) {
        try output.print(
            "{s}",
            .{
                "{\"registers\":true,\"memory_read\":true,\"halt\":true,\"resume\":true,\"step\":" ++
                    "true,\"speed_control\":false,\"idle_fast_forward\":false,\"fault_injection\":fal" ++
                    "se}\n",
            },
        );
        return;
    }
    const host = try std.Io.net.HostName.init(request.host);
    var stream = try host.connect(io, request.port, .{ .mode = .stream });
    defer stream.close(io);
    var send_buffer: [4096]u8 = undefined;
    var stream_writer = stream.writer(io, &send_buffer);
    const writer = &stream_writer.interface;
    if (request.action == .cont or request.action == .step) {
        try sendPacket(writer, if (request.action == .step) "s" else "c");
        try output.writeAll("{\"sent\":true}\n");
        return;
    }
    var receive_buffer: [4096]u8 = undefined;
    var stream_reader = stream.reader(io, &receive_buffer);
    const reader = &stream_reader.interface;
    var response: [4096]u8 = undefined;
    switch (request.action) {
        .registers => {
            const body = try exchange(reader, writer, "g", &response);
            try std.json.Stringify.value(.{ .registers_rsp = body }, .{}, output);
            try output.writeByte('\n');
        },
        .read => {
            var command: [32]u8 = undefined;
            const text = try std.fmt.bufPrint(&command, "m{X},{X}", .{ request.address, request.length });
            const body = try exchange(reader, writer, text, &response);
            try std.json.Stringify.value(
                .{ .address = request.address, .length = request.length, .memory_rsp = body },
                .{},
                output,
            );
            try output.writeByte('\n');
        },
        .halt => {
            try writer.writeByte(3);
            try writer.flush();
            const body = try receivePacket(reader, writer, &response);
            try std.json.Stringify.value(.{ .halted = true, .stop_rsp = body }, .{}, output);
            try output.writeByte('\n');
        },
        else => unreachable,
    }
    return;
}

fn exchange(reader: anytype, writer: anytype, command: []const u8, storage: []u8) ![]const u8 {
    try sendPacket(writer, command);
    return receivePacket(reader, writer, storage);
}

fn receivePacket(reader: anytype, writer: anytype, storage: []u8) ![]const u8 {
    while (true) {
        const byte = try reader.takeByte();
        if (byte != '$') continue;
        var length: usize = 0;
        while (true) {
            const next = try reader.takeByte();
            if (next == '#') break;
            if (length == storage.len) return error.ResponseTooLong;
            storage[length] = next;
            length += 1;
        }
        const high = try std.fmt.charToDigit(try reader.takeByte(), 16);
        const low = try std.fmt.charToDigit(try reader.takeByte(), 16);
        var checksum: u8 = 0;
        for (storage[0..length]) |value| {
            checksum +%= value;
        }
        if (checksum != high * 16 + low) return error.BadChecksum;
        try writer.writeAll("+");
        try writer.flush();
        return storage[0..length];
    }
}

fn sendPacket(writer: anytype, payload: []const u8) !void {
    var framed: [4096]u8 = undefined;
    if (payload.len + 4 > framed.len) return error.RequestTooLong;
    framed[0] = '$';
    @memcpy(framed[1 .. payload.len + 1], payload);
    framed[payload.len + 1] = '#';
    var checksum: u8 = 0;
    for (payload) |byte| {
        checksum +%= byte;
    }
    const chars = "0123456789abcdef";
    framed[payload.len + 2] = chars[checksum >> 4];
    framed[payload.len + 3] = chars[checksum & 0xf];
    try writer.writeAll(framed[0 .. payload.len + 4]);
    try writer.flush();
}

test "probe ctl parses capability and hardware actions" {
    const capabilities = [_][]const u8{ "ra8_emulator", "ctl", "probe", "star", "2331", "capabilities" };
    const registers = [_][]const u8{ "ra8_emulator", "ctl", "probe", "star", "2331", "registers" };
    const halt = [_][]const u8{ "ra8_emulator", "ctl", "probe", "star", "2331", "halt" };
    const resume_args = [_][]const u8{ "ra8_emulator", "ctl", "probe", "star", "2331", "resume" };
    const step_args = [_][]const u8{ "ra8_emulator", "ctl", "probe", "star", "2331", "step" };
    try std.testing.expectEqual(Action.capabilities, (try parse(&capabilities)).action);
    try std.testing.expectEqual(Action.registers, (try parse(&registers)).action);
    try std.testing.expectEqual(Action.halt, (try parse(&halt)).action);
    try std.testing.expectEqual(Action.cont, (try parse(&resume_args)).action);
    try std.testing.expectEqual(Action.step, (try parse(&step_args)).action);
}

test "probe ctl bounds memory reads" {
    const valid = [_][]const u8{ "ra8_emulator", "ctl", "probe", "star", "2331", "read", "0x02000000", "8" };
    const too_long = [_][]const u8{ "ra8_emulator", "ctl", "probe", "star", "2331", "read", "0x02000000", "257" };
    const request = try parse(&valid);
    try std.testing.expectEqual(@as(u32, 0x02000000), request.address);
    try std.testing.expectEqual(@as(u16, 8), request.length);
    try std.testing.expectError(error.BadLength, parse(&too_long));
}

fn answer(listener: *std.Io.net.Server, packet: []const u8) anyerror!void {
    const io = std.testing.io;
    var stream = try listener.accept(io);
    defer stream.close(io);
    var buffer: [32]u8 = undefined;
    var reader = stream.reader(io, &buffer);
    var request: [5]u8 = undefined;
    for (&request) |*byte| {
        byte.* = try reader.interface.takeByte();
    }
    try std.testing.expectEqualStrings("$g#67", &request);
    try ra8_host.sock.ready.sendAll(io, stream.socket.handle, packet, 1000);
    var ack: [1]u8 = undefined;
    _ = ra8_host.sock.ready.takeByte(io, stream.socket.handle, &ack, false);
}

test "probe control shared RSP adapter checks checksums and escapes response JSON" {
    const io = std.testing.io;
    var listener = try (std.Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer listener.deinit(io);
    var future = try io.concurrent(answer, .{ &listener, "$\"#22" });
    defer cancelAnswer(io, &future);
    var storage: [256]u8 = undefined;
    var out: std.Io.Writer = .fixed(&storage);
    try execute(io, .{ .host = "127.0.0.1", .port = listener.socket.address.getPort(), .action = .registers }, &out);
    try future.await(io);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, out.buffered(), .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("\"", parsed.value.object.get("registers_rsp").?.string);
}

fn cancelAnswer(io: std.Io, future: *std.Io.Future(anyerror!void)) void {
    future.cancel(io) catch |err| {
        std.log.err("probe_ctl: test answer cancel failed: {s}", .{@errorName(err)});
    };
}

test "probe control rejects corrupt RSP replies" {
    const io = std.testing.io;
    var listener = try (std.Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer listener.deinit(io);
    var future = try io.concurrent(answer, .{ &listener, "$00#00" });
    defer cancelAnswer(io, &future);
    var storage: [256]u8 = undefined;
    var out: std.Io.Writer = .fixed(&storage);
    try std.testing.expectError(
        error.BadChecksum,
        execute(io, .{ .host = "127.0.0.1", .port = listener.socket.address.getPort(), .action = .registers }, &out),
    );
}

test "probe control silent provider times out instead of retaining a target indefinitely" {
    const io = std.testing.io;
    var listener = try (std.Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer listener.deinit(io);
    var storage: [256]u8 = undefined;
    var out: std.Io.Writer = .fixed(&storage);
    try std.testing.expectError(
        error.Timeout,
        execute(io, .{ .host = "127.0.0.1", .port = listener.socket.address.getPort(), .action = .registers }, &out),
    );
}
