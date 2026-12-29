//! The live usbip bridge (RA8EMU-75 slice 4c): the socket side of a run,
//! advanced by `poll` at each board boundary so it never blocks the
//! firmware. It waits for the FS device to enumerate, binds 127.0.0.1,
//! accepts a host when one is knocking, and once a host has imported the
//! device it reads that host's URBs and pumps them through the pipes the
//! firmware opened. A host that hangs up leaves the listener open for
//! the next one. Nothing is printed here; the caller reports the events.
const builtin = @import("builtin");
const std = @import("std");

const board = @import("board.zig");
const exp = @import("exported.zig");
const listen = @import("listen.zig");
const ra8_chip = @import("ra8_chip");
const server = @import("server.zig");
const session = @import("session.zig");
const sock_ready = @import("ra8_host").sock.ready;
const traffic = @import("ra8_board").usb.traffic;
const usbfs = @import("ra8_chip").periph.usbfs;
const wire = @import("wire.zig");

/// Maximum operation or URB commands ingested per `poll` so a busy host
/// cannot starve firmware ticks.
pub const max_cmds_per_poll: usize = 16;
const default_op_timeout_ms: i64 = 5_000;
const default_write_timeout_ms: u32 = 50;

/// What one poll changed.
pub const Event = enum { none, listening, attached, hung_up, unusable };

const Phase = enum { op, urb };
const Step = enum { consumed, need_more, fatal };
const ReadOutcome = union(enum) { bytes: usize, would_block, eof, err };

/// Non-blocking accumulator for one accepted host, kept from the operation
/// phase into the URB phase so any pipelined bytes stay intact.
const Conn = struct {
    stream: std.Io.net.Stream,
    phase: Phase = .op,
    accepted_ms: i64,
    peer_eof: bool = false,
    in_len: usize = 0,
    discard_left: u32 = 0,
    discard_seq: ?u32 = null,
    in_buf: [buffer_len]u8 = undefined,
    wbuf: [buffer_len]u8 = undefined,

    /// Room for a header and the largest URB's data.
    const buffer_len = 2 * session.max_length;

    fn consume(self: *Conn, count: usize) void {
        const rest = self.in_len - count;
        if (rest > 0) std.mem.copyForwards(u8, self.in_buf[0..rest], self.in_buf[count..self.in_len]);
        self.in_len = rest;
    }

    fn drainDiscard(self: *Conn, writer: *std.Io.Writer) bool {
        const drop = @min(self.in_len, @as(usize, self.discard_left));
        if (drop > 0) {
            self.consume(drop);
            self.discard_left -= @intCast(drop);
        }
        if (self.discard_left != 0) return true;
        if (self.discard_seq) |seq| {
            var out: [wire.basic_len]u8 = undefined;
            wire.retSubmit(&out, seq, session.emsgsize, 0);
            writer.writeAll(&out) catch return false;
            self.discard_seq = null;
        }
        return true;
    }
};

/// Buffered writer over a host socket with a finite send deadline per flush.
const SocketWriter = struct {
    io: std.Io,
    handle: std.posix.socket_t,
    timeout_ms: u32,
    writer: std.Io.Writer,

    fn init(io: std.Io, handle: std.posix.socket_t, buffer: []u8, timeout_ms: u32) SocketWriter {
        return .{
            .io = io,
            .handle = handle,
            .timeout_ms = timeout_ms,
            .writer = .{ .buffer = buffer, .vtable = &.{ .drain = drain } },
        };
    }

    fn send(self: *const SocketWriter, bytes: []const u8) std.Io.Writer.Error!void {
        if (bytes.len == 0) return;
        sock_ready.sendAll(self.io, self.handle, bytes, self.timeout_ms) catch return error.WriteFailed;
    }

    fn drain(writer: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *SocketWriter = @fieldParentPtr("writer", writer);
        try self.send(writer.buffered());
        writer.end = 0;
        var written: usize = 0;
        for (data[0 .. data.len - 1]) |part| {
            try self.send(part);
            written += part.len;
        }
        const last = data[data.len - 1];
        for (0..splat) |_| {
            try self.send(last);
            written += last.len;
        }
        return written;
    }
};

pub const Bridge = struct {
    io: std.Io,
    wanted: u16,
    live: *session.Session,
    exports: [1]exp.Export = undefined,
    listener: ?std.Io.net.Server = null,
    conn: ?Conn = null,
    given_up: bool = false,
    /// Deadline for a newly accepted host to finish OP_REQ_IMPORT.
    op_timeout_ms: i64 = default_op_timeout_ms,
    /// Bounded per-flush send timeout so a stalled reader cannot freeze ticks.
    write_timeout_ms: u32 = default_write_timeout_ms,
    sink: ?traffic.Sink = null,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, wanted: u16) !Bridge {
        const live = try allocator.create(session.Session);
        live.* = .{};
        return .{ .io = io, .wanted = wanted, .live = live };
    }

    pub fn deinit(self: *Bridge, allocator: std.mem.Allocator) void {
        if (self.conn) |*conn| conn.stream.close(self.io);
        if (self.listener) |*listener| listener.deinit(self.io);
        allocator.destroy(self.live);
    }

    pub fn port(self: *const Bridge) ?u16 {
        const listener = self.listener orelse return null;
        return listener.socket.address.getPort();
    }

    pub fn exported(self: *const Bridge) ?*const exp.Export {
        return if (self.listener == null) null else &self.exports[0];
    }

    pub fn tap(self: *Bridge, sink: ?traffic.Sink) void {
        self.sink = sink;
        self.live.sink = sink;
    }

    pub fn drop(self: *Bridge) void {
        const conn = &(self.conn orelse return);
        conn.stream.close(self.io);
        self.conn = null;
        self.live.* = .{ .sink = self.sink };
    }

    /// Advance whatever stage the bridge is in, without waiting.
    pub fn poll(self: *Bridge, device: *usbfs.Device, script: *const usbfs.host.Host) !Event {
        if (self.conn) |*conn| {
            return if (conn.phase == .op) self.advanceOp(conn) else self.serveHost(conn, device);
        }
        if (self.listener) |*listener| return self.accept(listener);
        if (self.given_up) return .none;
        return self.offer(script);
    }

    fn offer(self: *Bridge, script: *const usbfs.host.Host) !Event {
        const found = board.fsExport(script) catch {
            self.given_up = true;
            return .unusable;
        } orelse return .none;
        self.exports[0] = found;
        self.listener = try listen.open(self.io, self.wanted);
        return .listening;
    }

    fn accept(self: *Bridge, listener: *std.Io.net.Server) !Event {
        if (!readable(self.io, listener.socket.handle)) return .none;
        self.conn = .{ .stream = try listener.accept(self.io), .accepted_ms = nowMs(self.io) };
        return self.advanceOp(&self.conn.?);
    }

    fn advanceOp(self: *Bridge, conn: *Conn) Event {
        var sw = SocketWriter.init(self.io, conn.stream.socket.handle, &conn.wbuf, self.write_timeout_ms);
        var ops: usize = 0;
        while (ops < max_cmds_per_poll) {
            if (!self.fillConn(conn)) return self.dropOp(conn);
            if (conn.in_len < wire.op_header_len) break;
            const req = wire.OpHeader.decode(conn.in_buf[0..wire.op_header_len]) catch return self.dropOp(conn);
            const need: usize = switch (req.code) {
                wire.op.req_devlist => wire.op_header_len,
                wire.op.req_import => wire.op_header_len + wire.busid_len,
                else => return self.dropOp(conn),
            };
            if (conn.in_len < need) break;
            var fixed: std.Io.Reader = .fixed(conn.in_buf[0..need]);
            const served = server.answer(&fixed, &sw.writer, &self.exports) catch return self.dropOp(conn);
            conn.consume(need);
            ops += 1;
            if (served) |outcome| switch (outcome) {
                .imported => |item| {
                    conn.phase = .urb;
                    self.note(.{ .kind = .import, .head = item.device.busid });
                    return .attached;
                },
                .listed, .refused => {},
            };
        }
        if ((ops < max_cmds_per_poll and conn.peer_eof) or nowMs(self.io) - conn.accepted_ms >= self.op_timeout_ms) {
            return self.dropOp(conn);
        }
        return .none;
    }

    fn dropOp(self: *Bridge, conn: *Conn) Event {
        _ = self.hangUp(conn, null);
        return .none;
    }

    fn serveHost(self: *Bridge, conn: *Conn, device: *usbfs.Device) !Event {
        var sw = SocketWriter.init(self.io, conn.stream.socket.handle, &conn.wbuf, self.write_timeout_ms);
        const writer = &sw.writer;
        var cmds: usize = 0;
        while (cmds < max_cmds_per_poll) {
            if (!self.fillConn(conn)) return self.hangUp(conn, false);
            if (conn.discard_left > 0) {
                const before = conn.discard_left;
                if (!conn.drainDiscard(writer)) return self.hangUp(conn, false);
                if (conn.discard_left == 0) cmds += 1 else if (conn.discard_left == before) break;
                continue;
            }
            switch (self.stepUrb(conn, writer)) {
                .consumed => cmds += 1,
                .need_more => break,
                .fatal => return self.hangUp(conn, false),
            }
        }
        if (cmds < max_cmds_per_poll and conn.peer_eof) return self.hangUp(conn, false);
        writer.flush() catch return self.hangUp(conn, false);
        if (self.held()) return .none;
        _ = self.live.pump(device, writer) catch return self.hangUp(conn, true);
        writer.flush() catch return self.hangUp(conn, true);
        return .none;
    }

    fn stepUrb(self: *Bridge, conn: *Conn, writer: *std.Io.Writer) Step {
        if (conn.in_len < wire.basic_len) return .need_more;
        const head = conn.in_buf[0..wire.basic_len];
        const cmd = wire.command(head) catch return .fatal;
        const need: usize = switch (cmd) {
            wire.cmd.submit => blk: {
                const req = wire.Submit.decode(head) catch return .fatal;
                const carried = req.outBytes();
                if (req.length > session.max_length) {
                    if (carried > session.max_discard_length) return .fatal;
                    conn.consume(wire.basic_len);
                    conn.discard_left = carried;
                    conn.discard_seq = req.seqnum;
                    if (!conn.drainDiscard(writer)) return .fatal;
                    return if (conn.discard_left == 0) .consumed else .need_more;
                }
                break :blk wire.basic_len + @as(usize, carried);
            },
            wire.cmd.unlink => wire.basic_len,
            else => return .fatal,
        };
        if (conn.in_len < need) return .need_more;
        var fixed: std.Io.Reader = .fixed(conn.in_buf[0..need]);
        const ok = self.live.receive(&fixed, writer) catch return .fatal;
        conn.consume(need);
        return if (ok) .consumed else .fatal;
    }

    fn fillConn(self: *Bridge, conn: *Conn) bool {
        if (conn.peer_eof or conn.in_len >= conn.in_buf.len) return true;
        switch (readNonBlocking(self.io, conn.stream.socket.handle, conn.in_buf[conn.in_len..])) {
            .bytes => |n| conn.in_len += n,
            .would_block => {},
            .eof => conn.peer_eof = true,
            .err => return false,
        }
        return true;
    }

    fn held(self: *const Bridge) bool {
        const sink = self.sink orelse return false;
        return sink.holdFn(sink.context);
    }

    fn note(self: *const Bridge, event: traffic.Event) void {
        const sink = self.sink orelse return;
        sink.noteFn(sink.context, event);
    }

    fn hangUp(self: *Bridge, conn: *Conn, pumped: ?bool) Event {
        if (pumped) |after| self.note(.{ .kind = .disconnect, .pumped = after });
        conn.stream.close(self.io);
        self.conn = null;
        self.live.* = .{ .sink = self.sink };
        return .hung_up;
    }
};

fn nowMs(io: std.Io) i64 {
    return std.Io.Timestamp.now(io, .awake).toMilliseconds();
}

fn readable(io: std.Io, handle: std.posix.socket_t) bool {
    const ready = sock_ready.wait(io, handle, 0) catch return false;
    return ready.any();
}

fn readNonBlocking(io: std.Io, handle: std.posix.socket_t, dst: []u8) ReadOutcome {
    if (dst.len == 0) return .would_block;
    if (builtin.os.tag == .windows) {
        var total: usize = 0;
        while (total < dst.len) {
            const ready = sock_ready.wait(io, handle, 0) catch return if (total > 0) .{ .bytes = total } else .err;
            if (!ready.any()) return if (total > 0) .{ .bytes = total } else .would_block;
            var byte: [1]u8 = undefined;
            const got = sock_ready.takeByte(io, handle, &byte, false) orelse return if (total > 0) .{ .bytes = total } else .err;
            if (got == 0) return if (total > 0) .{ .bytes = total } else .eof;
            dst[total] = byte[0];
            total += 1;
        }
        return .{ .bytes = total };
    }
    const flags: c_int = @intCast(std.posix.MSG.DONTWAIT);
    while (true) {
        const got = std.c.recv(handle, dst.ptr, dst.len, flags);
        if (got > 0) return .{ .bytes = @intCast(got) };
        if (got == 0) return .eof;
        const err = std.c.errno(got);
        if (err == .INTR) continue;
        return if (err == .AGAIN) .would_block else .err;
    }
}

const test_device = [_]u8{ 18, 1, 0x00, 0x02, 0xEF, 0x02, 0x01, 64, 0x5B, 0x04, 0x10, 0x53, 0x00, 0x01, 1, 2, 3, 1 };
const test_config = [_]u8{
    9, 2, 75, 0, 2,    1, 0,    0x80, 50,   8, 11, 0, 2,  2, 2, 1, 0,    9, 4,    0, 0, 1, 2, 2, 1,
    0, 5, 36, 0, 0x10, 1, 7,    5,    0x83, 3, 16, 0, 16, 9, 4, 1, 0,    2, 0x0A, 0, 0, 0, 7, 5, 0x81,
    2, 0, 2,  0, 7,    5, 0x01, 2,    0,    2, 0,  9, 4,  1, 1, 0, 0x0A, 0, 0,    0,
};

const pipe = usbfs.pipe;
const regs = ra8_chip.periph.usbhs.regs;
const bridge = exp.bridge;

fn enumerated() usbfs.host.Host {
    var script = usbfs.host.Host{};
    script.device = test_device;
    @memcpy(script.config[0..test_config.len], &test_config);
    script.config_len = test_config.len;
    script.step = .configured;
    return script;
}

fn at(offset: u32) u32 {
    return usbfs.window.base + offset;
}

fn openIn(dev: *usbfs.Device) void {
    dev.write(at(regs.reg.pipesel), 2, 2);
    dev.write(at(regs.reg.pipecfg), 2, (1 << pipe.cfg.kind_shift) | pipe.cfg.dir_in | 1);
    dev.write(at(regs.reg.pipemaxp), 2, 64);
    dev.write(at(regs.reg.pipesel), 2, 0);
}

fn makeImportRequest() [wire.op_header_len + wire.busid_len]u8 {
    var req = @as([wire.op_header_len + wire.busid_len]u8, @splat(0));
    (wire.OpHeader{ .code = wire.op.req_import }).encode(req[0..wire.op_header_len]);
    @memcpy(req[wire.op_header_len..][0..3], "1-1");
    return req;
}

fn makeInSubmit(seq: u32) [wire.basic_len]u8 {
    var submit = @as([wire.basic_len]u8, @splat(0));
    std.mem.writeInt(u32, submit[0..4], wire.cmd.submit, .big);
    std.mem.writeInt(u32, submit[4..8], seq, .big);
    std.mem.writeInt(u32, submit[12..16], 1, .big);
    std.mem.writeInt(u32, submit[16..20], 1, .big);
    std.mem.writeInt(u32, submit[24..28], 64, .big);
    return submit;
}

test "nothing is bound while the test_device has not enumerated" {
    var link = try bridge.Bridge.init(std.testing.allocator, std.testing.io, 0);
    defer link.deinit(std.testing.allocator);
    var dev = usbfs.Device{};
    const script = usbfs.host.Host{};
    try std.testing.expectEqual(bridge.Event.none, try link.poll(&dev, &script));
    try std.testing.expectEqual(@as(?u16, null), link.port());
}

test "a host imports, submits an IN URB and gets the firmware's packet" {
    var link = try bridge.Bridge.init(std.testing.allocator, std.testing.io, 0);
    defer link.deinit(std.testing.allocator);
    var dev = usbfs.Device{};
    openIn(&dev);
    const script = enumerated();
    try std.testing.expectEqual(bridge.Event.listening, try link.poll(&dev, &script));
    try std.testing.expectEqual(@as(u16, 0x5310), link.exported().?.device.product);
    for (0..16) |_| {
        try std.testing.expectEqual(bridge.Event.none, try link.poll(&dev, &script));
    }
    const Peer = struct {
        done: std.atomic.Value(bool) = .init(false),
        actual: u32 = 0,
        data: [2]u8 = undefined,

        fn run(port: u16, seen: *@This()) void {
            defer seen.done.store(true, .release);
            const io = std.testing.io;
            const address = std.Io.net.IpAddress.parseIp4("127.0.0.1", port) catch return;
            const stream = address.connect(io, .{ .mode = .stream }) catch return;
            defer stream.close(io);
            var out = stream.writer(io, &.{});
            var in_buffer: [256]u8 = undefined;
            var in = stream.reader(io, &in_buffer);
            const import_req = makeImportRequest();
            out.interface.writeAll(&import_req) catch return;
            var reply: [wire.op_header_len + wire.device_len]u8 = undefined;
            in.interface.readSliceAll(&reply) catch return;
            const submit = makeInSubmit(1);
            out.interface.writeAll(&submit) catch return;
            var ret: [wire.basic_len]u8 = undefined;
            in.interface.readSliceAll(&ret) catch return;
            seen.actual = std.mem.readInt(u32, ret[24..28], .big);
            in.interface.readSliceAll(seen.data[0..@min(seen.actual, 2)]) catch return;
        }
    };
    var seen = Peer{};
    const thread = try std.Thread.spawn(.{}, Peer.run, .{ link.port().?, &seen });
    var attached = false;
    const deadline = std.Io.Timestamp.now(std.testing.io, .awake).toMilliseconds() + 10_000;
    while (!seen.done.load(.acquire) and std.Io.Timestamp.now(std.testing.io, .awake).toMilliseconds() < deadline) {
        const event = try link.poll(&dev, &script);
        if (event == .attached) {
            attached = true;
            dev.write(at(regs.reg.cfifosel), 2, 2);
            dev.write(at(regs.reg.cfifo), 2, 0x6968);
            dev.write(at(regs.reg.cfifoctr), 2, regs.fifo.bval);
        }
        if (event == .none) try std.Thread.yield();
    }
    if (!seen.done.load(.acquire)) {
        if (link.conn) |*conn| conn.stream.shutdown(std.testing.io, .both) catch |err| switch (err) {
            else => {},
        };
    }
    thread.join();
    try std.testing.expect(seen.done.load(.acquire));
    try std.testing.expect(attached);
    try std.testing.expectEqual(@as(u32, 2), seen.actual);
    try std.testing.expectEqualSlices(u8, "hi", &seen.data);
}

test "stalled and trickled OP handshake never blocks poll and times out cleanly" {
    const io = std.testing.io;
    var link = try bridge.Bridge.init(std.testing.allocator, io, 0);
    defer link.deinit(std.testing.allocator);
    link.op_timeout_ms = 40;
    var dev = usbfs.Device{};
    const script = enumerated();
    try std.testing.expectEqual(bridge.Event.listening, try link.poll(&dev, &script));
    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", link.port().?);

    // Silent client connects and sends nothing: poll returns immediately, then times out.
    const stalled = try addr.connect(io, .{ .mode = .stream });
    defer stalled.close(io);
    try std.testing.expect((try sock_ready.wait(io, link.listener.?.socket.handle, 1000)).any());
    const t0 = nowMs(io);
    try std.testing.expectEqual(bridge.Event.none, try link.poll(&dev, &script));
    try std.testing.expect(nowMs(io) - t0 < 500);
    try std.testing.expect(link.conn != null);

    // Wait past op_timeout_ms so poll drops the stalled peer without blocking.
    const drop_deadline = nowMs(io) + 1000;
    while (link.conn != null and nowMs(io) < drop_deadline) {
        try std.testing.expectEqual(bridge.Event.none, try link.poll(&dev, &script));
        try std.Thread.yield();
    }
    try std.testing.expect(link.conn == null);

    // A trickled OP_REQ_IMPORT arrives in two halves across separate polls and attaches cleanly.
    link.op_timeout_ms = 5_000;
    const trickled = try addr.connect(io, .{ .mode = .stream });
    defer trickled.close(io);
    try std.testing.expect((try sock_ready.wait(io, link.listener.?.socket.handle, 1000)).any());
    const import_req = makeImportRequest();
    try sock_ready.sendAll(io, trickled.socket.handle, import_req[0..5], 1000);
    try std.testing.expectEqual(bridge.Event.none, try link.poll(&dev, &script));
    try std.testing.expect(link.conn != null);
    try sock_ready.sendAll(io, trickled.socket.handle, import_req[5..], 1000);
    try std.testing.expect((try sock_ready.wait(io, link.conn.?.stream.socket.handle, 1000)).readable);
    try std.testing.expectEqual(bridge.Event.attached, try link.poll(&dev, &script));
}

test "partial URB header does not block poll and bursts are capped per tick" {
    const io = std.testing.io;
    var link = try bridge.Bridge.init(std.testing.allocator, io, 0);
    defer link.deinit(std.testing.allocator);
    var dev = usbfs.Device{};
    openIn(&dev);
    const script = enumerated();
    try std.testing.expectEqual(bridge.Event.listening, try link.poll(&dev, &script));
    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", link.port().?);
    const client = try addr.connect(io, .{ .mode = .stream });
    defer client.close(io);

    const import_req = makeImportRequest();
    try sock_ready.sendAll(io, client.socket.handle, &import_req, 1000);
    const attach_deadline = nowMs(io) + 1000;
    var attached = false;
    while (!attached and nowMs(io) < attach_deadline) {
        if (try link.poll(&dev, &script) == .attached) attached = true else try std.Thread.yield();
    }
    try std.testing.expect(attached);

    // Send only 12 bytes of a 48-byte CMD_SUBMIT: poll must return immediately without blocking.
    const first = makeInSubmit(1);
    try sock_ready.sendAll(io, client.socket.handle, first[0..12], 1000);
    try std.testing.expect((try sock_ready.wait(io, link.conn.?.stream.socket.handle, 1000)).readable);
    try std.testing.expectEqual(bridge.Event.none, try link.poll(&dev, &script));
    try std.testing.expectEqual(@as(usize, 0), link.live.pending());

    // Finish first URB plus 23 more (24 total): one poll ingests at most max_cmds_per_poll.
    try sock_ready.sendAll(io, client.socket.handle, first[12..], 1000);
    for (2..25) |seq| {
        const sub = makeInSubmit(@intCast(seq));
        try sock_ready.sendAll(io, client.socket.handle, &sub, 1000);
    }
    try std.testing.expect((try sock_ready.wait(io, link.conn.?.stream.socket.handle, 1000)).readable);
    try std.testing.expectEqual(bridge.Event.none, try link.poll(&dev, &script));
    try std.testing.expectEqual(bridge.max_cmds_per_poll, link.live.pending());

    // Second poll drains the remaining 8 queued URBs.
    try std.testing.expectEqual(bridge.Event.none, try link.poll(&dev, &script));
    try std.testing.expectEqual(@as(usize, 24), link.live.pending());
}
