//! The imported connection's URB traffic, with no socket of its own:
//! `receive` reads one CMD_SUBMIT or CMD_UNLINK off any reader, and `pump`
//! advances the oldest pending URB per endpoint one packet and writes
//! RET_SUBMIT for those that finished. Kernel drivers such as cdc-acm keep
//! many URBs open at once (sixteen bulk-IN reads, an interrupt-IN poll, and
//! concurrent bulk-OUT or control transfers), so each gets its own slot and
//! endpoints advance strictly in submission order.
const std = @import("std");

const control = @import("control.zig");
const traffic = @import("ra8_board").usb.traffic;
const urb = @import("urb.zig");
const usbfs = @import("ra8_chip").periph.usbfs;
const wire = @import("wire.zig");

pub const slot_count = 64;
const buffer_count = 20;
/// The most data one URB moves here; cdc-acm asks for 1280 at most.
pub const max_length = 4096;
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
        var scratch: [max_length]u8 = undefined;
        const out_data: []const u8 = if (in or length == 0) &.{} else self.buffers[slot.buf.?][0..length];
        const in_buf: []u8 = if (!in) &.{} else if (slot.buf) |b| self.buffers[b][0..length] else scratch[0..length];
        const before = slot.transfer;
        const reply = slot.transfer.advance(device, out_data, in_buf) orelse {
            if (in and slot.buf == null and slot.transfer.moved > 0) {
                const b = self.allocBuffer() orelse return error.Busy;
                @memcpy(self.buffers[b][0..slot.transfer.moved], scratch[0..slot.transfer.moved]);
                slot.buf = b;
            }
            self.journal(slot.transfer, before, false);
            return false;
        };
        self.journal(slot.transfer, before, true);
        try answer(writer, slot.transfer.submit.seqnum, reply, if (in) in_buf[0..reply.actual] else &.{});
        self.releaseAt(pos);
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
        if (request.length > max_length) {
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

fn answer(writer: *std.Io.Writer, seqnum: u32, reply: urb.Reply, data: []const u8) !void {
    var out: [wire.basic_len]u8 = undefined;
    wire.retSubmit(&out, seqnum, reply.status, reply.actual);
    try writer.writeAll(&out);
    try writer.writeAll(data);
}
