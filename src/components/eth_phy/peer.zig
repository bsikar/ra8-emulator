//! The far end of the wire: what the firmware has sent, and what is waiting
//! to be delivered to it. A board part (RA8EMU-1042): the DMA reaches it
//! through the wire line in src/chip/periph/eth/line.zig.
//!
//! Provides the bounded frame queues the descriptor engine needs on the wire
//! boundary; higher-level protocol peers (ARP/ICMP/TCP) layer on top of it.
//! Unlike an unbounded sink, this queue is bounded and applies backpressure
//! when full rather than silently swallowing frames.
const std = @import("std");

const desc = @import("ra8_chip").periph.eth.desc;
const line = @import("ra8_chip").periph.eth.line;
const phy_mod = @import("phy.zig");

/// Frames held in one direction. Enough for a request and its reply with
/// room to spare, and it bounds what the board carries.
pub const depth: usize = 4;

pub const Frame = struct {
    bytes: [desc.limits.frame_max]u8 = undefined,
    len: u32 = 0,
};

/// A bounded queue of frames in one direction.
pub const Queue = struct {
    frames: [depth]Frame = @splat(.{}),
    head: usize = 0,
    count: usize = 0,
    /// Frames the queue had no room for. The sender still holds them.
    refused: u32 = 0,
    /// Frames that went in.
    taken: u32 = 0,

    pub fn full(self: *const Queue) bool {
        return self.count == depth;
    }

    pub fn push(self: *Queue, frame: []const u8) bool {
        if (frame.len == 0 or frame.len > desc.limits.frame_max) return false;
        if (self.full()) {
            self.refused +|= 1;
            return false;
        }
        const at = (self.head + self.count) % depth;
        @memcpy(self.frames[at].bytes[0..frame.len], frame);
        self.frames[at].len = @intCast(frame.len);
        self.count += 1;
        self.taken +|= 1;
        return true;
    }

    /// How long the frame at the front is, without taking it. The engine asks
    /// before it claims a slot, so a frame is never dequeued and dropped.
    pub fn waiting(self: *const Queue) ?u32 {
        if (self.count == 0) return null;
        return self.frames[self.head].len;
    }

    pub fn peek(self: *const Queue) ?[]const u8 {
        if (self.count == 0) return null;
        const front = &self.frames[self.head];
        return front.bytes[0..front.len];
    }

    pub fn drop(self: *Queue) void {
        if (self.count == 0) return;
        self.head = (self.head + 1) % depth;
        self.count -= 1;
    }
};

/// Both directions, named from the firmware's side of the wire.
pub const Link = struct {
    sent: Queue = .{},
    inbound: Queue = .{},
    /// Mirrors BMCR.PDOWN: drops outbound frames while powered down.
    powered_down: bool = false,
    /// Mirrors BMCR.LOOPBACK: routes outbound frames back to inbound.
    loopback: bool = false,

    pub fn syncFromPhy(self: *Link, attached: *const phy_mod.Phy) void {
        self.powered_down = attached.poweredDown();
        self.loopback = attached.loopbackEnabled();
    }

    /// The firmware's frame, on its way out. When powered down, drops the frame;
    /// when in loopback, routes the frame back to inbound.
    pub fn send(self: *Link, frame: []const u8) bool {
        if (self.powered_down) {
            self.sent.refused +|= 1;
            return false;
        }
        if (self.loopback) return self.inbound.push(frame);
        return self.sent.push(frame);
    }

    /// A frame from the far end, waiting for a reception slot.
    pub fn offer(self: *Link, frame: []const u8) bool {
        return self.inbound.push(frame);
    }

    pub fn quiet(self: *const Link) bool {
        return self.sent.taken == 0 and self.inbound.taken == 0 and
            self.sent.refused == 0 and self.inbound.refused == 0;
    }

    /// This link as the DMA's wire. The DMA keeps the pointer, so the link
    /// must not move afterwards.
    pub fn wire(self: *Link) line.Wire {
        return .{
            .context = self,
            .sendFn = sendOn,
            .waitingFn = waitingOn,
            .peekFn = peekOn,
            .dropFn = dropOn,
        };
    }

    fn of(context: *anyopaque) *Link {
        return @ptrCast(@alignCast(context));
    }

    fn sendOn(context: *anyopaque, frame: []const u8) bool {
        return of(context).send(frame);
    }

    fn waitingOn(context: *anyopaque) ?u32 {
        return of(context).inbound.waiting();
    }

    fn peekOn(context: *anyopaque) ?[]const u8 {
        return of(context).inbound.peek();
    }

    fn dropOn(context: *anyopaque) void {
        of(context).inbound.drop();
    }
};

test "a frame comes back out the way it went in" {
    var link = Link{};
    try std.testing.expect(link.send(&[_]u8{ 1, 2, 3 }));
    try std.testing.expectEqualSlices(u8, &[_]u8{ 1, 2, 3 }, link.sent.peek().?);
}

test "frames leave in the order they arrived" {
    var queue = Queue{};
    _ = queue.push(&[_]u8{0xAA});
    _ = queue.push(&[_]u8{ 0xBB, 0xBB });
    try std.testing.expectEqual(@as(u32, 1), queue.waiting().?);
    queue.drop();
    try std.testing.expectEqual(@as(u32, 2), queue.waiting().?);
}

test "a full queue refuses and counts, and keeps what it holds" {
    var queue = Queue{};
    var n: usize = 0;
    while (n < depth) : (n += 1) {
        try std.testing.expect(queue.push(&[_]u8{1}));
    }
    try std.testing.expect(!queue.push(&[_]u8{2}));
    try std.testing.expectEqual(@as(u32, 1), queue.refused);
    try std.testing.expectEqual(depth, queue.count);
}

test "a queue drained below its depth takes frames again" {
    var queue = Queue{};
    var n: usize = 0;
    while (n < depth) : (n += 1) {
        _ = queue.push(&[_]u8{1});
    }
    queue.drop();
    try std.testing.expect(queue.push(&[_]u8{9}));
}

test "the ring wraps rather than running off its end" {
    var queue = Queue{};
    var n: usize = 0;
    while (n < depth * 3) : (n += 1) {
        try std.testing.expect(queue.push(&[_]u8{@intCast(n)}));
        try std.testing.expectEqual(@as(u32, 1), queue.waiting().?);
        queue.drop();
    }
    try std.testing.expectEqual(@as(usize, 0), queue.count);
}

test "an empty frame is not a frame" {
    var queue = Queue{};
    try std.testing.expect(!queue.push(&[_]u8{}));
    try std.testing.expectEqual(@as(u32, 0), queue.taken);
}

test "a frame longer than the marshal buffer is refused" {
    var queue = Queue{};
    const big = @as([desc.limits.frame_max + 1]u8, @splat(0));
    try std.testing.expect(!queue.push(&big));
}

test "dropping an empty queue is not an underflow" {
    var queue = Queue{};
    queue.drop();
    try std.testing.expectEqual(@as(usize, 0), queue.count);
    try std.testing.expect(queue.waiting() == null);
}

test "a link with nothing on it is quiet" {
    var link = Link{};
    try std.testing.expect(link.quiet());
    _ = link.offer(&[_]u8{7});
    try std.testing.expect(!link.quiet());
}

test "as the DMA's wire it sends out and hands inbound frames over in order" {
    var link = Link{};
    const wire = link.wire();
    try std.testing.expect(wire.send(&[_]u8{ 7, 8 }));
    try std.testing.expectEqualSlices(u8, &[_]u8{ 7, 8 }, link.sent.peek().?);
    try std.testing.expect(wire.waiting() == null);
    _ = link.offer(&[_]u8{ 1, 2, 3 });
    _ = link.offer(&[_]u8{4});
    try std.testing.expectEqual(@as(?u32, 3), wire.waiting());
    try std.testing.expectEqualSlices(u8, &[_]u8{ 1, 2, 3 }, wire.peek().?);
    wire.drop();
    try std.testing.expectEqualSlices(u8, &[_]u8{4}, wire.peek().?);
}

test "queue counters saturate instead of overflowing on long runs" {
    var queue = Queue{ .taken = std.math.maxInt(u32), .refused = std.math.maxInt(u32) };
    var n: usize = 0;
    while (n < depth) : (n += 1) {
        try std.testing.expect(queue.push(&[_]u8{1}));
    }
    try std.testing.expect(!queue.push(&[_]u8{2}));
    try std.testing.expectEqual(std.math.maxInt(u32), queue.taken);
    try std.testing.expectEqual(std.math.maxInt(u32), queue.refused);
}

test "link honors synced PHY PDOWN and BMCR.LOOPBACK" {
    var phy = phy_mod.Phy.init();
    var link = Link{};

    phy.store(phy_mod.reg.bmcr, phy_mod.seed.bmcr | phy_mod.bmcr.pdown);
    link.syncFromPhy(&phy);
    try std.testing.expect(!link.send(&[_]u8{ 1, 2, 3 }));
    try std.testing.expectEqual(@as(u32, 1), link.sent.refused);

    phy.store(phy_mod.reg.bmcr, phy_mod.seed.bmcr | phy_mod.bmcr.loopback);
    link.syncFromPhy(&phy);
    try std.testing.expect(link.send(&[_]u8{ 0xDE, 0xAD }));
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0xDE, 0xAD }, link.inbound.peek().?);
    try std.testing.expectEqual(@as(usize, 0), link.sent.count);
}
