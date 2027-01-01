//! Server-side host-to-target console TX flow-control queue (`RA8EMU-1720`).
//! Prevents large pastes (>511 B on RA8 SCI or >16 B on RA4T1) from overflowing
//! the hardware SCI RX ring and raising `CSR.ORER` with silent data loss.
const std = @import("std");

const sci_mod = @import("ra8_chip").periph.sci;

pub const capacity: usize = 16 * 1024;

pub const Queue = struct {
    buf: [capacity]u8 = undefined,
    head: usize = 0,
    len: usize = 0,

    pub fn pending(self: *const Queue) usize {
        return self.len;
    }

    pub fn freeSpace(self: *const Queue) usize {
        return capacity - self.len;
    }

    /// All-or-nothing enqueue; returns `error.Busy` for backpressure when full.
    pub fn enqueue(self: *Queue, bytes: []const u8) error{Busy}!void {
        if (bytes.len > self.freeSpace()) return error.Busy;
        for (bytes) |b| {
            const idx = (self.head + self.len) % capacity;
            self.buf[idx] = b;
            self.len += 1;
        }
    }

    /// Drain as many queued bytes as fit into `serial.console().rx` without overrun.
    pub fn pumpInto(self: *Queue, serial: *sci_mod.Sci) usize {
        if (self.len == 0) return 0;
        const room = rxFreeSpace(&serial.console().rx);
        if (room == 0) return 0;
        const to_send = @min(self.len, room);
        const first = @min(to_send, capacity - self.head);
        serial.feedConsole(self.buf[self.head .. self.head + first]);
        self.head = (self.head + first) % capacity;
        self.len -= first;
        const second = to_send - first;
        if (second > 0) {
            serial.feedConsole(self.buf[self.head .. self.head + second]);
            self.head = (self.head + second) % capacity;
            self.len -= second;
        }
        return to_send;
    }
};

fn rxFreeSpace(rx: *const sci_mod.ring.Ring) usize {
    const cap = sci_mod.ring.limits.rx_queue;
    const used = (rx.tail + cap - rx.head) % cap;
    return (cap - 1) - used;
}

test "RA8EMU-1720: ConsoleTx Queue paces 4096-byte paste into 511-byte SCI RX ring with zero drops" {
    var serial: sci_mod.Sci = .{};
    var queue: Queue = .{};

    var paste: [4096]u8 = undefined;
    for (&paste, 0..) |*b, i| {
        b.* = @truncate((i * 13 + 7) & 0xFF);
    }

    try queue.enqueue(&paste);
    try std.testing.expectEqual(@as(usize, 4096), queue.pending());

    var received: [4096]u8 = undefined;
    var got: usize = 0;
    while (got < paste.len) {
        _ = queue.pumpInto(&serial);
        while (serial.console().rx.pop()) |b| {
            received[got] = b;
            got += 1;
        }
    }
    try std.testing.expectEqual(@as(u32, 0), serial.console().rx.dropped);
    try std.testing.expectEqual(@as(usize, 0), queue.pending());
    try std.testing.expectEqualSlices(u8, &paste, &received);

    // Backpressure: exceeding 16 KiB queue returns error.Busy without corrupting state.
    var big: [capacity]u8 = @splat('x');
    try queue.enqueue(&big);
    try std.testing.expectError(error.Busy, queue.enqueue("overflow"));
}
