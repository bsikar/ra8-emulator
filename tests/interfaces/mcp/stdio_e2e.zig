//! End-to-end stdio pipe test spawning `ra8_emulator mcp --no-sandbox` over
//! real OS pipes and asserting <10 ms median round-trip latency & stdout purity.
const std = @import("std");
const test_paths = @import("test_paths");

fn readLine(gpa: std.mem.Allocator, reader: *std.Io.Reader) ![]u8 {
    var line: std.ArrayList(u8) = .empty;
    errdefer line.deinit(gpa);
    while (true) {
        const b = try reader.takeByte();
        if (b == '\n') break;
        if (b != '\r') try line.append(gpa, b);
    }
    return try line.toOwnedSlice(gpa);
}

test "ra8_emulator mcp stdio pipe round-trip latency <10 ms and strict stdout purity" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var child = try std.process.spawn(io, .{
        .argv = &.{ test_paths.emulator, "mcp", "--no-sandbox" },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    const child_in = child.stdin.?;
    const child_out = child.stdout.?;

    var wbuf: [4096]u8 = undefined;
    var rbuf: [4096]u8 = undefined;
    var w = child_in.writerStreaming(io, &wbuf);
    var r = child_out.readerStreaming(io, &rbuf);

    const init_msg =
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{},\"clientInfo\":{\"name\":\"e2e\",\"version\":\"1.0\"}}}\n";
    try w.interface.writeAll(init_msg);
    try w.interface.flush();

    const init_line = try readLine(gpa, &r.interface);
    defer gpa.free(init_line);
    try std.testing.expect(std.mem.indexOf(u8, init_line, "\"2025-06-18\"") != null);

    try w.interface.writeAll("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}\n");
    try w.interface.flush();

    const rounds: usize = 15;
    var rtt_ns: [rounds]i96 = undefined;
    for (0..rounds) |i| {
        const req = try std.fmt.allocPrint(
            gpa,
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"tools/call\",\"params\":{{\"name\":\"ra8_session_info\",\"arguments\":{{}}}}}}\n",
            .{i + 2},
        );
        defer gpa.free(req);

        const t0 = std.Io.Timestamp.now(io, .awake);
        try w.interface.writeAll(req);
        try w.interface.flush();

        const resp = try readLine(gpa, &r.interface);
        const t1 = std.Io.Timestamp.now(io, .awake);
        defer gpa.free(resp);

        rtt_ns[i] = t0.durationTo(t1).nanoseconds;
        try std.testing.expect(std.mem.indexOf(u8, resp, "\"zero_host_hooks\":true") != null);
    }

    child_in.close(io);
    child.stdin = null;
    const term = try child.wait(io);
    switch (term) {
        .exited => |code| try std.testing.expectEqual(@as(u8, 0), code),
        else => return error.AbnormalExit,
    }

    std.mem.sort(i96, &rtt_ns, {}, std.sort.asc(i96));
    const median_ns = rtt_ns[rounds / 2];
    try std.testing.expect(median_ns < 10 * std.time.ns_per_ms);
}
