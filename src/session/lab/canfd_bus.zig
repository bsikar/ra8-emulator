//! Virtual CAN-FD multi-node bus with bitwise non-destructive arbitration
//! (RA8EMU-1457, ADR 0004 D20).
//!
//! Supports 11-bit standard and 29-bit extended identifiers, RTR/IDE/FDF/BRS/ESI
//! flags, up to 64-byte CAN-FD payloads, deterministic arbitration winner
//! selection with automatic loser re-queueing, acceptance filtering, impairment,
//! and PCAP-NG SocketCAN tapping (`LINKTYPE_CAN_SOCKETCAN`).
const std = @import("std");

const impairment = @import("impairment.zig");
const pcapng = @import("pcapng.zig");

pub const max_nodes: usize = 16;

pub const Frame = struct {
    can_id: u32,
    extended: bool = false,
    rtr: bool = false,
    fdf: bool = true,
    brs: bool = false,
    esi: bool = false,
    len: u8 = 0,
    data: [64]u8 = @splat(0),
    src_node: u16 = 0,
    timestamp_ns: u64 = 0,

    pub fn payload(self: *const Frame) []const u8 {
        return self.data[0..@min(self.len, 64)];
    }

    pub fn make(can_id: u32, extended: bool, fdf: bool, bytes: []const u8) Frame {
        var f: Frame = .{
            .can_id = if (extended) can_id & 0x1FFF_FFFF else can_id & 0x7FF,
            .extended = extended,
            .fdf = fdf,
            .len = @intCast(@min(bytes.len, 64)),
        };
        @memcpy(f.data[0..f.len], bytes[0..f.len]);
        return f;
    }
};

pub const RxCallback = struct {
    context: *anyopaque,
    onFrameFn: *const fn (*anyopaque, u16, *const Frame) anyerror!void,
};

pub const TapCallback = struct {
    context: *anyopaque,
    onSocketCanFn: *const fn (*anyopaque, u64, []const u8) anyerror!void,
};

pub const Filter = struct {
    id: u32 = 0,
    mask: u32 = 0, // 0 accepts all frames

    pub fn accepts(self: Filter, can_id: u32) bool {
        return (can_id & self.mask) == (self.id & self.mask);
    }
};

pub const Node = struct {
    id: u16,
    filter: Filter = .{},
    loopback: bool = false,
    rx: ?RxCallback = null,
    tx_count: u64 = 0,
    rx_count: u64 = 0,
    arbitration_losses: u64 = 0,
};

const PendingTx = struct {
    node_id: u16,
    submit_seq: u64,
    frame: Frame,
};

/// Exact CAN / CAN-FD non-destructive bitwise arbitration comparison.
/// Returns `.lt` if `a` wins arbitration over `b` (dominant 0 beats recessive 1).
fn compareArbitration(a: Frame, b: Frame) std.math.Order {
    const a_base: u32 = if (a.extended) (a.can_id >> 18) & 0x7FF else a.can_id & 0x7FF;
    const b_base: u32 = if (b.extended) (b.can_id >> 18) & 0x7FF else b.can_id & 0x7FF;
    if (a_base != b_base) return std.math.order(a_base, b_base);

    // Base IDs match: Standard (IDE=0) beats Extended (IDE=1); RTR=0 beats RTR=1.
    const a_srr: u1 = if (a.extended) 1 else @intFromBool(a.rtr);
    const b_srr: u1 = if (b.extended) 1 else @intFromBool(b.rtr);
    if (a_srr != b_srr) return std.math.order(a_srr, b_srr);

    const a_ide: u1 = @intFromBool(a.extended);
    const b_ide: u1 = @intFromBool(b.extended);
    if (a_ide != b_ide) return std.math.order(a_ide, b_ide);

    if (a.extended and b.extended) {
        const a_ext: u32 = a.can_id & 0x3FFFF;
        const b_ext: u32 = b.can_id & 0x3FFFF;
        if (a_ext != b_ext) return std.math.order(a_ext, b_ext);
        const a_rtr: u1 = @intFromBool(a.rtr);
        const b_rtr: u1 = @intFromBool(b.rtr);
        if (a_rtr != b_rtr) return std.math.order(a_rtr, b_rtr);
    }
    return .eq;
}

pub const CanFdBus = struct {
    nominal_bitrate: u32 = 500_000,
    data_bitrate: u32 = 2_000_000,
    nodes: [max_nodes]Node = undefined,
    node_count: usize = 0,
    pending: std.ArrayListUnmanaged(PendingTx) = .empty,
    next_seq: u64 = 1,
    bus_free_ns: u64 = 0,
    total_arbitrations: u64 = 0,
    total_frames: u64 = 0,
    tap: ?TapCallback = null,
    queue: impairment.Queue,

    pub fn init(profile: impairment.Profile) CanFdBus {
        return .{ .queue = impairment.Queue.init(profile) };
    }

    pub fn deinit(self: *CanFdBus, allocator: std.mem.Allocator) void {
        self.pending.deinit(allocator);
        self.queue.deinit(allocator);
    }

    pub fn addNode(self: *CanFdBus, rx: ?RxCallback, filter: Filter) error{TooManyNodes}!u16 {
        if (self.node_count >= max_nodes) return error.TooManyNodes;
        const id: u16 = @intCast(self.node_count);
        self.nodes[self.node_count] = .{ .id = id, .rx = rx, .filter = filter };
        self.node_count += 1;
        return id;
    }

    /// Queue a frame from `node_id` to contend for the next bus arbitration slot.
    pub fn submitTx(self: *CanFdBus, allocator: std.mem.Allocator, node_id: u16, frame: Frame) !void {
        if (node_id >= self.node_count) return error.InvalidNode;
        var copy = frame;
        copy.src_node = node_id;
        try self.pending.append(allocator, .{
            .node_id = node_id,
            .submit_seq = self.next_seq,
            .frame = copy,
        });
        self.next_seq += 1;
    }

    /// Estimate bus occupancy time in nanoseconds for `frame`.
    fn frameDurationNs(self: *const CanFdBus, frame: Frame) u64 {
        const nom_bits: u64 = if (frame.extended) 67 else 47;
        const data_bits: u64 = @as(u64, frame.len) * 8 + 21;
        const nom_rate = @max(@as(u64, self.nominal_bitrate), 1);
        const data_rate = if (frame.fdf and frame.brs) @max(@as(u64, self.data_bitrate), 1) else nom_rate;
        return ((nom_bits * std.time.ns_per_s) / nom_rate) +| ((data_bits * std.time.ns_per_s) / data_rate);
    }

    /// Run arbitration slots and deliver frames up to `now_ns`.
    pub fn pump(self: *CanFdBus, allocator: std.mem.Allocator, now_ns: u64) !usize {
        while (self.pending.items.len > 0 and self.bus_free_ns <= now_ns) {
            const slot_ns = @max(self.bus_free_ns, now_ns);
            const win_idx = self.pickWinner();
            const contenders = self.pending.items.len;
            if (contenders > 1) {
                self.recordArbitrationLosses(win_idx);
            }
            const winner = self.pending.orderedRemove(win_idx);
            var win_frame = winner.frame;
            win_frame.timestamp_ns = slot_ns;
            self.nodes[winner.node_id].tx_count += 1;
            self.total_frames += 1;
            self.bus_free_ns = slot_ns +| self.frameDurationNs(win_frame);

            var wire_buf: [72]u8 = undefined;
            const wire_len = pcapng.encodeCanFdSocketCan(.{
                .can_id = win_frame.can_id,
                .extended = win_frame.extended,
                .rtr = win_frame.rtr,
                .fdf = win_frame.fdf,
                .brs = win_frame.brs,
                .esi = win_frame.esi,
                .payload = win_frame.payload(),
            }, &wire_buf);

            if (self.tap) |tap| {
                try tap.onSocketCanFn(tap.context, slot_ns, wire_buf[0..wire_len]);
            }
            try self.enqueueBroadcast(allocator, winner.node_id, slot_ns, wire_buf[0..wire_len]);
        }
        return try self.queue.drainDue(now_ns, self, deliverOne);
    }

    fn pickWinner(self: *const CanFdBus) usize {
        var best: usize = 0;
        var idx: usize = 1;
        while (idx < self.pending.items.len) : (idx += 1) {
            const ord = compareArbitration(self.pending.items[idx].frame, self.pending.items[best].frame);
            const earlier = self.pending.items[idx].submit_seq < self.pending.items[best].submit_seq;
            if (ord == .lt or (ord == .eq and earlier)) {
                best = idx;
            }
        }
        return best;
    }

    fn recordArbitrationLosses(self: *CanFdBus, win_idx: usize) void {
        self.total_arbitrations += 1;
        for (self.pending.items, 0..) |item, idx| {
            if (idx != win_idx) {
                self.nodes[item.node_id].arbitration_losses += 1;
            }
        }
    }

    fn enqueueBroadcast(
        self: *CanFdBus,
        allocator: std.mem.Allocator,
        src_node: u16,
        slot_ns: u64,
        wire_bytes: []const u8,
    ) !void {
        var dst: u16 = 0;
        while (dst < self.node_count) : (dst += 1) {
            if (dst == src_node and !self.nodes[dst].loopback) continue;
            _ = try self.queue.submit(allocator, slot_ns, src_node, dst, 0, wire_bytes);
        }
    }

    fn deliverOne(self: *CanFdBus, pkt: *const impairment.QueuedPacket) !void {
        if (pkt.dst_id >= self.node_count or pkt.len < 16) return;
        const raw = pkt.payload();
        const wire_id = std.mem.readInt(u32, raw[0..4], .big);
        const extended = (wire_id & 0x8000_0000) != 0;
        const rtr = (wire_id & 0x4000_0000) != 0;
        const flags = raw[5];
        const fdf = (flags & 0x04) != 0;
        const can_id = if (extended) wire_id & 0x1FFF_FFFF else wire_id & 0x7FF;
        const node = &self.nodes[pkt.dst_id];
        if (!node.filter.accepts(can_id)) return;

        var frame: Frame = .{
            .can_id = can_id,
            .extended = extended,
            .rtr = rtr,
            .fdf = fdf,
            .brs = (flags & 0x01) != 0,
            .esi = (flags & 0x02) != 0,
            .len = @min(raw[4], 64),
            .src_node = pkt.src_id,
            .timestamp_ns = pkt.deliver_at_ns,
        };
        const avail = @min(@as(usize, frame.len), raw.len - 8);
        @memcpy(frame.data[0..avail], raw[8 .. 8 + avail]);
        node.rx_count += 1;
        if (node.rx) |cb| {
            try cb.onFrameFn(cb.context, pkt.dst_id, &frame);
        }
    }
};

test "CAN-FD bus enforces bitwise arbitration order and retries losing nodes" {
    const alloc = std.testing.allocator;
    var bus = CanFdBus.init(.{});
    defer bus.deinit(alloc);

    var c0: CanCollector = .{};
    var c1: CanCollector = .{};
    var c2: CanCollector = .{};
    const n0 = try bus.addNode(c0.cb(), .{});
    const n1 = try bus.addNode(c1.cb(), .{});
    const n2 = try bus.addNode(c2.cb(), .{});

    // All three contend simultaneously:
    // n1: standard 0x100 (highest priority)
    // n2: extended 0x0400_0001 (base 11-bit = 0x100, IDE=1 loses to standard 0x100)
    // n0: standard 0x180 (lowest priority)
    try bus.submitTx(alloc, n0, Frame.make(0x180, false, true, "low-prio"));
    try bus.submitTx(alloc, n2, Frame.make((0x100 << 18) | 0x0001, true, true, "ext-mid"));
    try bus.submitTx(alloc, n1, Frame.make(0x100, false, true, "std-win"));

    _ = try bus.pump(alloc, 0);
    _ = try bus.pump(alloc, 1_000_000);
    _ = try bus.pump(alloc, 2_000_000);

    try std.testing.expectEqual(@as(u64, 3), bus.total_frames);
    try std.testing.expect(bus.nodes[n0].arbitration_losses >= 2);
    try std.testing.expectEqual(@as(u64, 1), bus.nodes[n2].arbitration_losses);
    try std.testing.expectEqual(@as(u64, 0), bus.nodes[n1].arbitration_losses);

    // n0 sees n1's 0x100 first, then n2's extended frame second.
    try std.testing.expectEqual(@as(usize, 2), c0.count);
    try std.testing.expectEqual(@as(u32, 0x100), c0.ids[0]);
    try std.testing.expectEqual(@as(u32, (0x100 << 18) | 0x0001), c0.ids[1]);
}

const CanCollector = struct {
    ids: [8]u32 = @splat(0),
    count: usize = 0,

    fn cb(self: *CanCollector) RxCallback {
        return .{ .context = self, .onFrameFn = onFrame };
    }

    fn onFrame(ctx: *anyopaque, _: u16, frame: *const Frame) !void {
        const self: *CanCollector = @ptrCast(@alignCast(ctx));
        if (self.count < self.ids.len) {
            self.ids[self.count] = frame.can_id;
            self.count += 1;
        }
    }
};

test "canfd pump saturates bus_free_ns near maxInt(u64)" {
    var bus = CanFdBus.init(.{});
    defer bus.deinit(std.testing.allocator);
    const n0 = try bus.addNode(null, .{});
    try bus.submitTx(std.testing.allocator, n0, Frame.make(0x100, false, true, "hi"));
    _ = try bus.pump(std.testing.allocator, std.math.maxInt(u64) - 10);
    try std.testing.expectEqual(std.math.maxInt(u64), bus.bus_free_ns);
}
