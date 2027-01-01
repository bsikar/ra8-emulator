//! Per-frame HMAC-SHA256 authenticated JSON messages (`SEQ MAC JSON\n`)
//! exchanged over a `RA8PH2` probe-host session: inventory snapshots, claim
//! tokens, chunked ELF staging for remote flashing, streamed progress/UART
//! chunks, and finite operation replies.
const std = @import("std");

const auth = @import("auth.zig");
const sock_ready = @import("../sock/ready.zig");
const targets = @import("../targets.zig");

pub const max_line = 65536;
pub const max_chunks = 64;
pub const max_flash_elf: u32 = 4 * 1024 * 1024;
pub const raw_chunk_bytes: usize = 16384;

pub const Op = enum { list, claim, release, perform, flash_begin, flash_chunk, flash_commit };

pub const Request = struct {
    op: Op,
    probe_id: []const u8 = "",
    board_id: []const u8 = "",
    token: u64 = 0,
    lease_token: []const u8 = "",
    action: targets.Action = .registers,
    total_len: u32 = 0,
    offset: u32 = 0,
    sha256: []const u8 = "",
    hex: []const u8 = "",
};

pub const Snapshot = struct {
    probe_id: []const u8,
    board_id: []const u8,
    probe_serial: []const u8 = "",
    board_serial: []const u8 = "",
    vendor: []const u8 = "",
    model: []const u8 = "",
    cores: []const u8 = "",
    transport: []const u8,
    connected: bool,
    uart: []const u8 = "",
    disambiguation: []const u8 = "",
    identity_verified: bool = false,
    managed: bool = false,
    operations: []const targets.Action = &.{},
    capabilities: targets.Capabilities = .{},
};

pub const Reply = struct {
    ok: bool,
    chunk: bool = false,
    stream: []const u8 = "",
    err: []const u8 = "",
    token: u64 = 0,
    json: []const u8 = "",
    targets: []const Snapshot = &.{},
};

pub fn send(writer: *std.Io.Writer, session: *auth.Session, value: anytype) !void {
    var payload_buf: [max_line - 128]u8 = undefined;
    var payload_writer: std.Io.Writer = .fixed(&payload_buf);
    try std.json.Stringify.value(value, .{}, &payload_writer);
    const payload = payload_writer.buffered();
    const tag = session.sign(payload);
    try writer.print("{d} {x} {s}\n", .{ session.tx_seq, &tag, payload });
    try writer.flush();
}

pub fn receive(
    comptime T: type,
    allocator: std.mem.Allocator,
    reader: *std.Io.Reader,
    session: *auth.Session,
    scratch: []u8,
) !std.json.Parsed(T) {
    const line = try auth.takeLine(reader, scratch);
    return verifyAndParse(T, allocator, session, line);
}

pub fn receiveSocket(
    comptime T: type,
    allocator: std.mem.Allocator,
    io: std.Io,
    handle: sock_ready.Handle,
    session: *auth.Session,
    scratch: []u8,
    timeout_ms: u32,
) !std.json.Parsed(T) {
    const line = try auth.takeSocketLine(io, handle, scratch, timeout_ms);
    return verifyAndParse(T, allocator, session, line);
}

pub fn receivePipe(
    comptime T: type,
    allocator: std.mem.Allocator,
    io: std.Io,
    file: std.Io.File,
    session: *auth.Session,
    scratch: []u8,
    timeout_ms: u32,
) !std.json.Parsed(T) {
    const line = try auth.takePipeLine(io, file, scratch, timeout_ms);
    return verifyAndParse(T, allocator, session, line);
}

pub fn verifyAndParse(
    comptime T: type,
    allocator: std.mem.Allocator,
    session: *auth.Session,
    line: []const u8,
) !std.json.Parsed(T) {
    const sp1 = std.mem.indexOfScalar(u8, line, ' ') orelse return error.AuthenticationFailed;
    const seq_str = line[0..sp1];
    if (seq_str.len == 0) return error.AuthenticationFailed;
    for (seq_str) |b| {
        if (!std.ascii.isDigit(b)) return error.AuthenticationFailed;
    }
    const seq = std.fmt.parseInt(u64, seq_str, 10) catch return error.AuthenticationFailed;
    const rest = line[sp1 + 1 ..];
    const sp2 = std.mem.indexOfScalar(u8, rest, ' ') orelse return error.AuthenticationFailed;
    const tag = try auth.hex32(rest[0..sp2]);
    const payload = rest[sp2 + 1 ..];
    try session.verify(seq, tag, payload);
    return std.json.parseFromSlice(T, allocator, payload, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
    }) catch error.BadFrame;
}

const ErrorPair = struct { name: []const u8, err: anyerror };

const mapped_errors = [_]ErrorPair{
    .{ .name = "TargetBusy", .err = error.TargetBusy },
    .{ .name = "StaleLease", .err = error.StaleLease },
    .{ .name = "StaleSelection", .err = error.StaleLease },
    .{ .name = "MalformedLeaseToken", .err = error.MalformedLeaseToken },
    .{ .name = "BadLeaseSignature", .err = error.BadLeaseSignature },
    .{ .name = "LeaseExpired", .err = error.LeaseExpired },
    .{ .name = "LeaseTargetMismatch", .err = error.LeaseTargetMismatch },
    .{ .name = "StaleLeaseGeneration", .err = error.StaleLeaseGeneration },
    .{ .name = "Disconnected", .err = error.Disconnected },
    .{ .name = "AmbiguousIdentity", .err = error.AmbiguousIdentity },
    .{ .name = "NotReserved", .err = error.NotReserved },
    .{ .name = "Unsupported", .err = error.Unsupported },
    .{ .name = "CustodianUnavailable", .err = error.CustodianUnavailable },
    .{ .name = "WrongCore", .err = error.WrongCore },
    .{ .name = "WrongProbe", .err = error.WrongProbe },
    .{ .name = "WrongPart", .err = error.WrongPart },
    .{ .name = "NoPartNumber", .err = error.NoPartNumber },
    .{ .name = "Canceled", .err = error.Canceled },
    .{ .name = "ProbeTimeout", .err = error.Timeout },
    .{ .name = "Timeout", .err = error.Timeout },
    .{ .name = "NotElf", .err = error.NotElf },
    .{ .name = "InvalidElf", .err = error.InvalidElf },
    .{ .name = "UnsupportedElfTarget", .err = error.UnsupportedElfTarget },
    .{ .name = "EmptyLoadImage", .err = error.EmptyLoadImage },
    .{ .name = "TooManySegments", .err = error.TooManySegments },
    .{ .name = "InvalidFlashWindow", .err = error.InvalidFlashWindow },
    .{ .name = "AddressOutOfRange", .err = error.AddressOutOfRange },
    .{ .name = "BadChecksum", .err = error.BadChecksum },
    .{ .name = "FlashFailed", .err = error.FlashFailed },
    .{ .name = "VerifyFailed", .err = error.VerifyFailed },
};

pub fn mapError(name: []const u8) anyerror {
    for (mapped_errors) |item| {
        if (std.mem.eql(u8, name, item.name)) return item.err;
    }
    return error.ProbeHostFailed;
}

const wire = @This();

test "signed probe-host frames authenticate sequence and payload and reject tampering" {
    var sender: auth.Session = .{ .tx_key = @splat(0x11), .rx_key = @splat(0x22) };
    var receiver: auth.Session = .{ .tx_key = @splat(0x22), .rx_key = @splat(0x11) };
    var bytes: [4096]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&bytes);
    try wire.send(&writer, &sender, wire.Request{
        .op = .perform,
        .probe_id = "jlink-a",
        .board_id = "fpb-ra8e1",
        .token = 7,
        .action = .uart,
    });
    var reader: std.Io.Reader = .fixed(writer.buffered());
    var scratch: [4096]u8 = undefined;
    const parsed = try wire.receive(wire.Request, std.testing.allocator, &reader, &receiver, &scratch);
    defer parsed.deinit();
    try std.testing.expectEqual(wire.Op.perform, parsed.value.op);
    try std.testing.expectEqual(@as(u64, 7), parsed.value.token);

    const zero_mac = "0000000000000000000000000000000000000000000000000000000000000000";
    var bad_reader: std.Io.Reader = .fixed("2 " ++ zero_mac ++ " {\"op\":\"list\"}\n");
    try std.testing.expectError(
        error.AuthenticationFailed,
        wire.receive(wire.Request, std.testing.allocator, &bad_reader, &receiver, &scratch),
    );
    var sign_reader: std.Io.Reader = .fixed("+2 " ++ zero_mac ++ " {\"op\":\"list\"}\n");
    try std.testing.expectError(
        error.AuthenticationFailed,
        wire.receive(wire.Request, std.testing.allocator, &sign_reader, &receiver, &scratch),
    );
    try std.testing.expectEqual(error.Canceled, wire.mapError("Canceled"));
    try std.testing.expectEqual(error.Timeout, wire.mapError("ProbeTimeout"));
    try std.testing.expectEqual(error.WrongPart, wire.mapError("WrongPart"));
    try std.testing.expectEqual(error.NoPartNumber, wire.mapError("NoPartNumber"));
}
