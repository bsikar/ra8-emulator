//! The imported connection's URB traffic, with no socket of its own:
//! `receive` reads one CMD_SUBMIT or CMD_UNLINK off any reader, and `pump`
//! advances the oldest pending URB per endpoint one packet and writes
//! RET_SUBMIT for those that finished. Kernel drivers such as cdc-acm keep
//! many URBs open at once (sixteen bulk-IN reads, an interrupt-IN poll, and
//! concurrent bulk-OUT or control transfers), so each gets its own slot and
//! endpoints advance strictly in submission order.
const std = @import("std");

const control = @import("control.zig");
const pipe = @import("ra8_chip").periph.usbfs.pipe;
const ra8_board = @import("ra8_board");
const regs = @import("ra8_chip").periph.usbhs.regs;
const traffic = @import("ra8_board").usb.traffic;
const urb = @import("urb.zig");
const usbfs = @import("ra8_chip").periph.usbfs;
const wire = @import("wire.zig");

pub const slot_count = 64;
const buffer_count = 20;
/// The most data one URB moves here (16 KiB covers high-speed bulk and mass-storage URBs).
pub const max_length = 16 * 1024;
/// Hard cap on skipped oversized OUT payloads before dropping the link.
pub const max_discard_length: u32 = 64 * 1024;
pub const emsgsize: i32 = -90;

pub const Error = error{ Busy, Short } || wire.Error;

const Slot = struct {
    transfer: urb.Transfer,
    buf: ?u8 = null,
};

const Seen = struct {
    ep0: bool = false,
    in: u16 = 0,
    out: u16 = 0,

    fn claim(self: *Seen, req: wire.Submit) bool {
        if (req.ep == 0) {
            if (self.ep0) return false;
            self.ep0 = true;
            return true;
        }
        if (req.ep > 15) return true;
        const bit = @as(u16, 1) << @intCast(req.ep);
        const mask = if (req.direction == .in) &self.in else &self.out;
        if (mask.* & bit != 0) return false;
        mask.* |= bit;
        return true;
    }
};

pub const Session = struct {
    slots: [slot_count]?Slot = @splat(null),
    order: [slot_count]u8 = @splat(0),
    active: usize = 0,
    buffers: [buffer_count][max_length]u8 = undefined,
    used_bufs: [buffer_count]bool = @splat(false),
    /// Reusable per-pump IN scratch buffer (kept on the heap-allocated Session).
    in_scratch: [max_length]u8 = undefined,
    /// Told of each command taken whole, for the recorded port.
    sink: ?traffic.Sink = null,

    /// Read one command. False on a clean hangup before its header.
    pub fn receive(self: *Session, reader: *std.Io.Reader, writer: *std.Io.Writer) !bool {
        var header: [wire.basic_len]u8 = undefined;
        const got = try reader.readSliceShort(&header);
        if (got == 0) return false;
        if (got < header.len) return error.Short;
        switch (try wire.command(&header)) {
            wire.cmd.submit => try self.submit(try wire.Submit.decode(&header), &header, reader, writer),
            wire.cmd.unlink => try self.unlink(try wire.Unlink.decode(&header), &header, writer),
            else => return error.BadCommand,
        }
        return true;
    }

    /// Advance the oldest pending URB on each endpoint; returns how many finished.
    pub fn pump(self: *Session, device: *usbfs.Device, writer: *std.Io.Writer) !usize {
        var finished: usize = 0;
        var seen: Seen = .{};
        var pos: usize = 0;
        while (pos < self.active) {
            const idx = self.order[pos];
            const slot = &(self.slots[idx].?);
            if (!seen.claim(slot.transfer.submit)) {
                pos += 1;
                continue;
            }
            if (try self.advanceSlot(pos, slot, device, writer)) {
                finished += 1;
            } else {
                pos += 1;
            }
        }
        return finished;
    }

    /// URBs still waiting on the firmware.
    pub fn pending(self: *const Session) usize {
        return self.active;
    }

    fn advanceSlot(
        self: *Session,
        pos: usize,
        slot: *Slot,
        device: *usbfs.Device,
        writer: *std.Io.Writer,
    ) !bool {
        const in = slot.transfer.submit.direction == .in;
        const length = @min(slot.transfer.submit.length, max_length);
        if (in and slot.buf == null and mayNeedInBuffer(slot.transfer, device, length) and !self.hasFreeBuffer()) {
            return false;
        }
        const out_data: []const u8 = if (in or length == 0) &.{} else self.buffers[slot.buf.?][0..length];
        const in_buf: []u8 = if (!in) &.{} else if (slot.buf) |b|
            self.buffers[b][0..length]
        else
            self.in_scratch[0..length];
        const before = slot.transfer;
        const reply = slot.transfer.advance(device, out_data, in_buf) orelse {
            if (in and slot.buf == null and slot.transfer.moved > 0) {
                const b = self.allocBuffer() orelse return error.Busy;
                @memcpy(self.buffers[b][0..slot.transfer.moved], self.in_scratch[0..slot.transfer.moved]);
                slot.buf = b;
            }
            self.journal(slot.transfer, before, false);
            return false;
        };
        self.journal(slot.transfer, before, true);
        defer self.releaseAt(pos);
        try answer(writer, slot.transfer.submit.seqnum, reply, if (in) in_buf[0..reply.actual] else &.{});
        return true;
    }

    fn submit(
        self: *Session,
        request: wire.Submit,
        head: []const u8,
        reader: *std.Io.Reader,
        writer: *std.Io.Writer,
    ) !void {
        const carried = request.outBytes();
        if (request.isIso()) {
            const iso_bytes = request.isoBytes() orelse return error.TooLong;
            const skip = std.math.add(u32, carried, iso_bytes) catch return error.TooLong;
            if (skip > max_discard_length) return error.TooLong;
            try reader.discardAll(skip);
            return answer(writer, request.seqnum, .{ .status = urb.enosys, .actual = 0 }, &.{});
        }
        if (request.length > max_length) {
            if (carried > max_discard_length) return error.TooLong;
            try reader.discardAll(carried);
            return answer(writer, request.seqnum, .{ .status = emsgsize, .actual = 0 }, &.{});
        }
        const idx = self.freeSlot() orelse return error.Busy;
        const buf: ?u8 = if (carried > 0) self.allocBuffer() orelse return error.Busy else null;
        errdefer if (buf) |b| {
            self.used_bufs[b] = false;
        };
        const data: []u8 = if (buf) |b| self.buffers[b][0..carried] else &.{};
        try reader.readSliceAll(data);
        self.slots[idx] = .{ .transfer = .{ .submit = request }, .buf = buf };
        self.order[self.active] = idx;
        self.active += 1;
        self.note(.submit, head, data);
    }

    fn unlink(self: *Session, request: wire.Unlink, head: []const u8, writer: *std.Io.Writer) !void {
        self.note(.unlink, head, &.{});
        var status: i32 = 0;
        var pos: usize = 0;
        while (pos < self.active) {
            const slot = self.slots[self.order[pos]].?;
            if (slot.transfer.submit.seqnum == request.victim) {
                self.releaseAt(pos);
                status = urb.econnreset;
            } else {
                pos += 1;
            }
        }
        var out: [wire.basic_len]u8 = undefined;
        wire.retUnlink(&out, request.seqnum, status);
        try writer.writeAll(&out);
    }

    /// Tells the sink where an URB stands when the pump moved it, so a
    /// restore can put the replayed copy of the slot back as it was.
    fn journal(self: *const Session, now: urb.Transfer, before: urb.Transfer, done: bool) void {
        if (!done and now.moved == before.moved and now.stage == before.stage) return;
        var head: [traffic.Progress.len]u8 = undefined;
        const progress: traffic.Progress = .{
            .seqnum = now.submit.seqnum,
            .moved = now.moved,
            .stage = @backingInt(now.stage),
            .done = done,
        };
        progress.encode(&head);
        self.note(.progress, &head, &.{});
    }

    /// Puts the slot of `progress.seqnum` back where the journal left it.
    pub fn restoreProgress(self: *Session, progress: traffic.Progress) !void {
        for (0..self.active) |pos| {
            const idx = self.order[pos];
            const slot = &(self.slots[idx].?);
            if (slot.transfer.submit.seqnum != progress.seqnum) continue;
            if (progress.done) {
                self.releaseAt(pos);
                return;
            }
            const cap = @min(slot.transfer.submit.length, max_length);
            if (progress.moved > cap) return error.BadValue;
            slot.transfer.moved = progress.moved;
            slot.transfer.stage = std.enums.fromInt(control.Stage, progress.stage) orelse return error.BadValue;
            return;
        }
    }

    fn note(self: *const Session, kind: traffic.Kind, head: []const u8, data: []const u8) void {
        const sink = self.sink orelse return;
        sink.noteFn(sink.context, .{ .kind = kind, .head = head, .data = data });
    }

    fn freeSlot(self: *const Session) ?u8 {
        for (self.slots, 0..) |entry, idx| {
            if (entry == null) return @intCast(idx);
        }
        return null;
    }

    fn hasFreeBuffer(self: *const Session) bool {
        for (self.used_bufs) |used| {
            if (!used) return true;
        }
        return false;
    }

    fn allocBuffer(self: *Session) ?u8 {
        for (&self.used_bufs, 0..) |*used, idx| {
            if (!used.*) {
                used.* = true;
                return @intCast(idx);
            }
        }
        return null;
    }

    fn releaseAt(self: *Session, pos: usize) void {
        const idx = self.order[pos];
        if (self.slots[idx]) |slot| {
            if (slot.buf) |b| self.used_bufs[b] = false;
        }
        self.slots[idx] = null;
        const tail = self.active - 1;
        if (pos < tail) {
            std.mem.copyForwards(u8, self.order[pos..tail], self.order[pos + 1 .. self.active]);
        }
        self.active = tail;
    }
};

fn mayNeedInBuffer(transfer: urb.Transfer, device: *usbfs.Device, length: u32) bool {
    if (transfer.submit.direction != .in or length == 0) return false;
    if (transfer.submit.ep == 0) return true;
    if (transfer.submit.ep > 15) return false;
    const n = device.pipes.find(@intCast(transfer.submit.ep), true) orelse return false;
    const max_pkt = device.pipes.get(n).?.max_packet;
    const size: u32 = if (max_pkt == 0) 64 else max_pkt;
    return length > size;
}

fn answer(writer: *std.Io.Writer, seqnum: u32, reply: urb.Reply, data: []const u8) !void {
    var out: [wire.basic_len]u8 = undefined;
    wire.retSubmit(&out, seqnum, reply.status, reply.actual);
    try writer.writeAll(&out);
    try writer.writeAll(data);
}

fn at(offset: u32) u32 {
    return usbfs.window.base + offset;
}

fn open(device: *usbfs.Device, n: u16, endpoint: u16, in: bool) void {
    const dir: u16 = if (in) pipe.cfg.dir_in else 0;
    device.write(at(regs.reg.pipesel), 2, n);
    device.write(at(regs.reg.pipecfg), 2, (1 << pipe.cfg.kind_shift) | dir | endpoint);
    device.write(at(regs.reg.pipemaxp), 2, 64);
    device.write(at(regs.reg.pipesel), 2, 0);
}

fn put(bytes: []u8, at_: usize, value: u32) void {
    std.mem.writeInt(u32, bytes[at_..][0..4], value, .big);
}

fn submit(seqnum: u32, in: bool, ep: u32, length: u32) [wire.basic_len]u8 {
    var bytes = @as([wire.basic_len]u8, @splat(0));
    put(&bytes, 0, wire.cmd.submit);
    put(&bytes, 4, seqnum);
    put(&bytes, 12, @intFromBool(in));
    put(&bytes, 16, ep);
    put(&bytes, 24, length);
    return bytes;
}

fn unlink(seqnum: u32, victim: u32) [wire.basic_len]u8 {
    var bytes = @as([wire.basic_len]u8, @splat(0));
    put(&bytes, 0, wire.cmd.unlink);
    put(&bytes, 4, seqnum);
    put(&bytes, 20, victim);
    return bytes;
}

fn word(bytes: []const u8, at_: usize) u32 {
    return std.mem.readInt(u32, bytes[at_..][0..4], .big);
}

fn commit(device: *usbfs.Device, n: u16) void {
    device.write(at(regs.reg.cfifosel), 2, n);
    device.write(at(regs.reg.cfifo), 2, 0x6968);
    device.write(at(regs.reg.cfifoctr), 2, regs.fifo.bval);
}

test "an OUT URB and its payload come off the stream and finish on the next pump" {
    const live = try std.testing.allocator.create(Session);
    defer std.testing.allocator.destroy(live);
    live.* = .{};
    var device = usbfs.Device{};
    open(&device, 1, 2, false);
    var input: [wire.basic_len + 3]u8 = undefined;
    input[0..wire.basic_len].* = submit(5, false, 2, 3);
    @memcpy(input[wire.basic_len..], "abc");
    var stream: std.Io.Reader = .fixed(&input);
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try std.testing.expect(try live.receive(&stream, &out.writer));
    try std.testing.expectEqual(@as(usize, 1), live.pending());
    try std.testing.expectEqual(@as(usize, 1), try live.pump(&device, &out.writer));
    try std.testing.expectEqual(@as(usize, wire.basic_len), out.written().len);
    try std.testing.expectEqual(wire.cmd.ret_submit, word(out.written(), 0));
    try std.testing.expectEqual(@as(u32, 5), word(out.written(), 4));
    try std.testing.expectEqual(@as(u32, 3), word(out.written(), 24));
    try std.testing.expect(!try live.receive(&stream, &out.writer));
}

test "an IN URB waits beside an OUT one until the driver commits its packet" {
    const live = try std.testing.allocator.create(Session);
    defer std.testing.allocator.destroy(live);
    live.* = .{};
    var device = usbfs.Device{};
    open(&device, 2, 1, true);
    var input = submit(9, true, 1, 64);
    var stream: std.Io.Reader = .fixed(&input);
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    _ = try live.receive(&stream, &out.writer);
    try std.testing.expectEqual(@as(usize, 0), try live.pump(&device, &out.writer));
    commit(&device, 2);
    try std.testing.expectEqual(@as(usize, 1), try live.pump(&device, &out.writer));
    try std.testing.expectEqual(@as(usize, wire.basic_len + 2), out.written().len);
    try std.testing.expectEqual(@as(u32, 2), word(out.written(), 24));
    try std.testing.expectEqualSlices(u8, "hi", out.written()[wire.basic_len..]);
    try std.testing.expectEqual(@as(usize, 0), live.pending());
}

test "an unlink drops the waiting URB, which then never answers" {
    const live = try std.testing.allocator.create(Session);
    defer std.testing.allocator.destroy(live);
    live.* = .{};
    var device = usbfs.Device{};
    open(&device, 2, 1, true);
    var input: [2 * wire.basic_len]u8 = undefined;
    input[0..wire.basic_len].* = submit(9, true, 1, 64);
    input[wire.basic_len..].* = unlink(10, 9);
    var stream: std.Io.Reader = .fixed(&input);
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    _ = try live.receive(&stream, &out.writer);
    _ = try live.receive(&stream, &out.writer);
    try std.testing.expectEqual(wire.cmd.ret_unlink, word(out.written(), 0));
    try std.testing.expectEqual(@as(u32, 10), word(out.written(), 4));
    try std.testing.expectEqual(@as(i32, -104), @as(i32, @bitCast(word(out.written(), 20))));
    commit(&device, 2);
    try std.testing.expectEqual(@as(usize, 0), try live.pump(&device, &out.writer));
    try std.testing.expectEqual(@as(usize, wire.basic_len), out.written().len);
}

test "a URB longer than the session holds is refused after its payload is skipped" {
    const live = try std.testing.allocator.create(Session);
    defer std.testing.allocator.destroy(live);
    live.* = .{};
    const length = max_length + 1;
    const input = try std.testing.allocator.alloc(u8, wire.basic_len + length);
    defer std.testing.allocator.free(input);
    @memset(input, 0);
    input[0..wire.basic_len].* = submit(3, false, 2, length);
    var stream: std.Io.Reader = .fixed(input);
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    _ = try live.receive(&stream, &out.writer);
    try std.testing.expectEqual(@as(i32, emsgsize), @as(i32, @bitCast(word(out.written(), 20))));
    try std.testing.expectEqual(@as(usize, 0), live.pending());
    try std.testing.expect(!try live.receive(&stream, &out.writer));
}

const Journal = struct {
    var seen: [4]ra8_board.usb.traffic.Progress = undefined;
    var count: usize = 0;
    fn note(_: *anyopaque, event: ra8_board.usb.traffic.Event) void {
        if (event.kind != .progress) return;
        seen[count] = ra8_board.usb.traffic.Progress.decode(event.head) catch |err| @panic(@errorName(err));
        count += 1;
    }
};

test "a pump journals the URB that finished and a restore puts a slot back as it stood" {
    const live = try std.testing.allocator.create(Session);
    defer std.testing.allocator.destroy(live);
    var dummy: u8 = 0;
    live.* = .{ .sink = .{ .context = &dummy, .noteFn = Journal.note, .holdFn = undefined } };
    var device = usbfs.Device{};
    open(&device, 1, 2, false);
    var input: [wire.basic_len + 3]u8 = undefined;
    input[0..wire.basic_len].* = submit(5, false, 2, 3);
    @memcpy(input[wire.basic_len..], "abc");
    var stream: std.Io.Reader = .fixed(&input);
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    Journal.count = 0;
    try std.testing.expect(try live.receive(&stream, &out.writer));
    _ = try live.pump(&device, &out.writer);
    try std.testing.expectEqual(@as(usize, 1), Journal.count);
    try std.testing.expectEqual(@as(u32, 5), Journal.seen[0].seqnum);
    try std.testing.expect(Journal.seen[0].done);

    // A copy that saw only the submit has the slot open until the journal closes it.
    const copy = try std.testing.allocator.create(Session);
    defer std.testing.allocator.destroy(copy);
    copy.* = .{};
    var again: std.Io.Reader = .fixed(&input);
    try std.testing.expect(try copy.receive(&again, &out.writer));
    try std.testing.expectEqual(@as(usize, 1), copy.pending());
    try copy.restoreProgress(.{ .seqnum = 5, .moved = 3, .stage = 0, .done = false });
    try std.testing.expectEqual(@as(usize, 1), copy.pending());
    try copy.restoreProgress(Journal.seen[0]);
    try std.testing.expectEqual(@as(usize, 0), copy.pending());
}

fn commitBytes(device: *usbfs.Device, n: u16, bytes: []const u8) void {
    device.write(at(regs.reg.cfifosel), 2, n);
    var i: usize = 0;
    while (i + 1 < bytes.len) : (i += 2) {
        const pair: u16 = @as(u16, bytes[i]) | (@as(u16, bytes[i + 1]) << 8);
        device.write(at(regs.reg.cfifo), 2, pair);
    }
    if (i < bytes.len) device.write(at(regs.reg.cfifo), 1, bytes[i]);
    device.write(at(regs.reg.cfifoctr), 2, regs.fifo.bval);
}

fn feedBytes(live: *Session, bytes: []const u8, out: *std.Io.Writer.Allocating) !void {
    var stream: std.Io.Reader = .fixed(bytes);
    try std.testing.expect(try live.receive(&stream, &out.writer));
}

test "concurrent CDC-ACM open burst queues 17 IN polls beside OUT writes and unlinks cleanly" {
    const live = try std.testing.allocator.create(Session);
    defer std.testing.allocator.destroy(live);
    live.* = .{};
    var device = usbfs.Device{};
    open(&device, 1, 2, false);
    open(&device, 2, 1, true);
    open(&device, 3, 3, true);
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    // One interrupt-IN poll plus sixteen bulk-IN reads, matching cdc-acm open.
    const intr = submit(1, true, 3, 8);
    try feedBytes(live, &intr, &out);
    for (2..18) |seq| {
        const bulk_in = submit(@intCast(seq), true, 1, 128);
        try feedBytes(live, &bulk_in, &out);
    }
    var bulk_out: [wire.basic_len + 4]u8 = undefined;
    bulk_out[0..wire.basic_len].* = submit(18, false, 2, 4);
    @memcpy(bulk_out[wire.basic_len..], "ping");
    try feedBytes(live, &bulk_out, &out);
    try std.testing.expectEqual(@as(usize, 18), live.pending());

    try std.testing.expectEqual(@as(usize, 1), try live.pump(&device, &out.writer));
    try std.testing.expectEqual(@as(u32, 18), word(out.written(), 4));
    try std.testing.expectEqual(@as(usize, 17), live.pending());

    out.clearRetainingCapacity();
    commit(&device, 2);
    try std.testing.expectEqual(@as(usize, 1), try live.pump(&device, &out.writer));
    try std.testing.expectEqual(@as(u32, 2), word(out.written(), 4));
    try std.testing.expectEqualSlices(u8, "hi", out.written()[wire.basic_len..]);
    try std.testing.expectEqual(@as(usize, 16), live.pending());

    // Unlink the remaining interrupt-IN and fifteen bulk-IN URBs.
    var next_seq: u32 = 100;
    const victims = [_]u32{ 1, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17 };
    for (victims) |victim| {
        out.clearRetainingCapacity();
        const req = unlink(next_seq, victim);
        try feedBytes(live, &req, &out);
        try std.testing.expectEqual(wire.cmd.ret_unlink, word(out.written(), 0));
        try std.testing.expectEqual(@as(i32, -104), @as(i32, @bitCast(word(out.written(), 20))));
        next_seq += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), live.pending());
}

test "multi-packet IN transfer keeps submission order after earlier slot reuse" {
    const live = try std.testing.allocator.create(Session);
    defer std.testing.allocator.destroy(live);
    live.* = .{};
    var device = usbfs.Device{};
    open(&device, 2, 1, true);
    open(&device, 3, 3, true);
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    const s1 = submit(1, true, 3, 8);
    const s2 = submit(2, true, 1, 128);
    const s3 = submit(3, true, 1, 128);
    try feedBytes(live, &s1, &out);
    try feedBytes(live, &s2, &out);
    try feedBytes(live, &s3, &out);

    // Free slot 0 and reuse it with a newer bulk-IN URB.
    const cancel = unlink(10, 1);
    try feedBytes(live, &cancel, &out);
    const s4 = submit(4, true, 1, 128);
    try feedBytes(live, &s4, &out);
    out.clearRetainingCapacity();

    const first_packet = @as([64]u8, @splat(0x41));
    commitBytes(&device, 2, &first_packet);
    try std.testing.expectEqual(@as(usize, 0), try live.pump(&device, &out.writer));

    commitBytes(&device, 2, "END");
    try std.testing.expectEqual(@as(usize, 1), try live.pump(&device, &out.writer));
    try std.testing.expectEqual(@as(u32, 2), word(out.written(), 4));
    try std.testing.expectEqual(@as(u32, 67), word(out.written(), 24));
    try std.testing.expectEqualSlices(u8, &first_packet, out.written()[wire.basic_len..][0..64]);
    try std.testing.expectEqualSlices(u8, "END", out.written()[wire.basic_len + 64 ..][0..3]);

    out.clearRetainingCapacity();
    commit(&device, 2);
    try std.testing.expectEqual(@as(usize, 1), try live.pump(&device, &out.writer));
    try std.testing.expectEqual(@as(u32, 3), word(out.written(), 4));
    try std.testing.expectEqual(@as(usize, 1), live.pending());
}

test "huge oversized OUT URB is rejected immediately and invalid restoreProgress moved is refused" {
    const live = try std.testing.allocator.create(Session);
    defer std.testing.allocator.destroy(live);
    live.* = .{};
    const huge = submit(77, false, 2, std.math.maxInt(u32));
    var stream: std.Io.Reader = .fixed(&huge);
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try std.testing.expectError(error.TooLong, live.receive(&stream, &out.writer));

    var valid: [wire.basic_len + 3]u8 = undefined;
    valid[0..wire.basic_len].* = submit(88, false, 2, 3);
    @memcpy(valid[wire.basic_len..], "abc");
    var ok_stream: std.Io.Reader = .fixed(&valid);
    try std.testing.expect(try live.receive(&ok_stream, &out.writer));
    try std.testing.expectError(
        error.BadValue,
        live.restoreProgress(.{ .seqnum = 88, .moved = 4, .stage = 0, .done = false }),
    );
}

test "multi-packet IN waits instead of dropping FIFO bytes when all buffers are busy" {
    const live = try std.testing.allocator.create(Session);
    defer std.testing.allocator.destroy(live);
    live.* = .{};
    var device = usbfs.Device{};
    open(&device, 1, 2, false);
    open(&device, 2, 1, true);
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    // Queue a multi-packet IN URB first, then occupy all 20 session buffers with OUT URBs.
    const bulk_in = submit(1, true, 1, 128);
    try feedBytes(live, &bulk_in, &out);
    for (0..buffer_count) |i| {
        var req: [wire.basic_len + 1]u8 = undefined;
        req[0..wire.basic_len].* = submit(@intCast(10 + i), false, 2, 1);
        req[wire.basic_len] = @intCast(i);
        try feedBytes(live, &req, &out);
    }
    try std.testing.expect(!live.hasFreeBuffer());

    const first_packet = @as([64]u8, @splat(0x5A));
    commitBytes(&device, 2, &first_packet);
    // First pump skips the multi-packet IN (preserving the FIFO) and completes one OUT URB.
    try std.testing.expectEqual(@as(usize, 1), try live.pump(&device, &out.writer));
    try std.testing.expect(live.hasFreeBuffer());
    try std.testing.expectEqual(@as(u32, 0), live.slots[0].?.transfer.moved);

    // Next pump now has a free buffer and pulls the preserved first packet from the FIFO.
    out.clearRetainingCapacity();
    try std.testing.expectEqual(@as(usize, 0), try live.pump(&device, &out.writer));
    try std.testing.expectEqual(@as(u32, 64), live.slots[0].?.transfer.moved);

    commitBytes(&device, 2, "OK");
    try std.testing.expectEqual(@as(usize, 1), try live.pump(&device, &out.writer));
    try std.testing.expectEqual(@as(u32, 1), word(out.written(), 4));
    try std.testing.expectEqual(@as(u32, 66), word(out.written(), 24));
    try std.testing.expectEqualSlices(u8, &first_packet, out.written()[wire.basic_len..][0..64]);
    try std.testing.expectEqualSlices(u8, "OK", out.written()[wire.basic_len + 64 ..][0..2]);
}

const FailingWriter = struct {
    writer: std.Io.Writer = .{ .buffer = &.{}, .vtable = &.{ .drain = drain } },

    fn drain(_: *std.Io.Writer, _: []const []const u8, _: usize) std.Io.Writer.Error!usize {
        return error.WriteFailed;
    }
};

test "answer write error still releases the completed slot and its buffer" {
    const live = try std.testing.allocator.create(Session);
    defer std.testing.allocator.destroy(live);
    live.* = .{};
    var device = usbfs.Device{};
    open(&device, 1, 2, false);
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    var bulk_out: [wire.basic_len + 3]u8 = undefined;
    bulk_out[0..wire.basic_len].* = submit(42, false, 2, 3);
    @memcpy(bulk_out[wire.basic_len..], "xyz");
    try feedBytes(live, &bulk_out, &out);
    try std.testing.expectEqual(@as(usize, 1), live.pending());
    try std.testing.expect(live.used_bufs[0]);

    var failing: FailingWriter = .{};
    try std.testing.expectError(error.WriteFailed, live.pump(&device, &failing.writer));
    try std.testing.expectEqual(@as(usize, 0), live.pending());
    try std.testing.expect(!live.used_bufs[0]);
}

test "a 0-byte bulk OUT URB reaches the firmware pipe as a ZLP and completes cleanly" {
    const live = try std.testing.allocator.create(Session);
    defer std.testing.allocator.destroy(live);
    live.* = .{};
    var device = usbfs.Device{};
    open(&device, 1, 2, false);
    const input = submit(11, false, 2, 0);
    var stream: std.Io.Reader = .fixed(&input);
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try std.testing.expect(try live.receive(&stream, &out.writer));
    try std.testing.expectEqual(@as(usize, 1), try live.pump(&device, &out.writer));
    try std.testing.expectEqual(@as(i32, 0), @as(i32, @bitCast(word(out.written(), 20))));
    try std.testing.expectEqual(@as(u32, 0), word(out.written(), 24));
    try std.testing.expect(device.endpoints.out[0].ready);
    try std.testing.expectEqual(@as(u16, 0), device.endpoints.out[0].len);
}

test "an isochronous URB is rejected with ENOSYS after discarding payload and ISO descriptors" {
    const live = try std.testing.allocator.create(Session);
    defer std.testing.allocator.destroy(live);
    live.* = .{};
    var iso_head = submit(12, false, 2, 8);
    put(&iso_head, 32, 2); // 2 ISO packets -> 2 * 16 = 32 descriptor bytes
    var input: [wire.basic_len + 8 + 2 * wire.iso_desc_len + wire.basic_len]u8 = @splat(0);
    input[0..wire.basic_len].* = iso_head;
    const next_off = wire.basic_len + 8 + 2 * wire.iso_desc_len;
    input[next_off..][0..wire.basic_len].* = submit(13, true, 1, 64);
    var stream: std.Io.Reader = .fixed(&input);
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try std.testing.expect(try live.receive(&stream, &out.writer));
    try std.testing.expectEqual(@as(i32, urb.enosys), @as(i32, @bitCast(word(out.written(), 20))));
    try std.testing.expectEqual(@as(usize, 0), live.pending());
    // Stream remains synchronized for the following bulk IN URB.
    try std.testing.expect(try live.receive(&stream, &out.writer));
    try std.testing.expectEqual(@as(usize, 1), live.pending());
}

test "URBs larger than 4096 B up to 16 KiB are accepted without EMSGSIZE" {
    const live = try std.testing.allocator.create(Session);
    defer std.testing.allocator.destroy(live);
    live.* = .{};
    const len: u32 = 8192;
    const input = try std.testing.allocator.alloc(u8, wire.basic_len + len);
    defer std.testing.allocator.free(input);
    @memset(input, 0x55);
    input[0..wire.basic_len].* = submit(14, false, 2, len);
    var stream: std.Io.Reader = .fixed(input);
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try std.testing.expect(try live.receive(&stream, &out.writer));
    try std.testing.expectEqual(@as(usize, 1), live.pending());
    try std.testing.expectEqual(@as(usize, 0), out.written().len);
}
