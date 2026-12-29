//! The USB stick's mass-storage function: a Bulk-Only Transport target (USB
//! MSC BOT 1.0) answering the handful of SCSI commands a host needs to mount
//! a disk and read and write its sectors, over an image the board hands it.
//!
//! A command arrives as one 31-byte CBW on bulk OUT. What the device owes
//! comes back on bulk IN: the data stage, if any, then a 13-byte CSW. A
//! WRITE(10) takes its data stage on bulk OUT instead, before the CSW. A
//! command it does not implement fails in the CSW with ILLEGAL REQUEST, the
//! way a real stick answers, rather than stalling the pipe.
const std = @import("std");

pub const disk = @import("disk.zig");
const observer = @import("ra8_chip").core.cpu.memory.observer;
pub const snapshot = @import("snapshot.zig");
const usbhs_function = @import("ra8_chip").periph.usbhs.function;

pub const block_len: u32 = 512;
pub const cbw_len: usize = 31;
pub const csw_len: usize = 13;
pub const cbw_signature: u32 = 0x4342_5355;
pub const csw_signature: u32 = 0x5342_5355;

/// The SCSI operation codes the target implements.
pub const op = struct {
    pub const test_unit_ready: u8 = 0x00;
    pub const request_sense: u8 = 0x03;
    pub const inquiry: u8 = 0x12;
    pub const mode_sense6: u8 = 0x1A;
    pub const start_stop_unit: u8 = 0x1B;
    pub const prevent_allow: u8 = 0x1E;
    pub const read_format_capacities: u8 = 0x23;
    pub const read_capacity10: u8 = 0x25;
    pub const read10: u8 = 0x28;
    pub const write10: u8 = 0x2A;
    pub const synchronize_cache10: u8 = 0x35;
    pub const mode_sense10: u8 = 0x5A;
};

/// bCSWStatus.
pub const Status = enum(u8) { passed = 0, failed = 1 };

/// The fixed-format sense a REQUEST SENSE reports after a failure.
pub const Sense = struct {
    key: u8 = 0,
    asc: u8 = 0,
    ascq: u8 = 0,

    pub const none = Sense{};
    pub const no_medium = Sense{ .key = 0x02, .asc = 0x3A };
    pub const invalid_opcode = Sense{ .key = 0x05, .asc = 0x20 };
    pub const lba_out_of_range = Sense{ .key = 0x05, .asc = 0x21 };
};

/// Where the current command has got to.
pub const Phase = enum { command, data_in, data_out, status };

/// Standard INQUIRY data: a removable direct-access block device, SPC-2.
pub const inquiry_data = [_]u8{ 0x00, 0x80, 0x04, 0x02, 31, 0, 0, 0 } ++
    "RA8EMU  ".* ++ "EMULATED DISK   ".* ++ "1.00".*;

pub const Target = struct {
    disk: []u8 = &.{},
    /// The recording run's trail observer (H6), wired by the board that
    /// hands the stick its disk. Null when the stick is just a device.
    obs: ?observer.Observer = null,
    phase: Phase = .command,
    sense: Sense = .{},
    status: Status = .passed,
    tag: u32 = 0,
    /// dCBWDataTransferLength: what the host said it would take.
    expected: u32 = 0,
    sent: u32 = 0,
    data: []const u8 = &.{},
    /// What is left of the blocks a WRITE(10) is filling.
    sink: []u8 = &.{},
    scratch: [18]u8 = @splat(0),
    commands: u32 = 0,
    invalid: u32 = 0,
    failed: u32 = 0,
    reads: u32 = 0,
    writes: u32 = 0,

    pub fn blocks(self: *const Target) u32 {
        return @intCast(@min(self.disk.len / block_len, std.math.maxInt(u32)));
    }

    /// A packet from the host on bulk OUT: the next piece of a WRITE(10)'s
    /// data, or a CBW. False when it is not a CBW the target can take now: a
    /// short packet, a bad signature, or a command sent while the last one
    /// still owes its CSW.
    pub fn command(self: *Target, packet: []const u8) bool {
        if (self.phase == .data_out) return self.take(packet);
        if (self.phase != .command or packet.len != cbw_len or
            le32(packet[0..4]) != cbw_signature)
        {
            self.invalid +|= 1;
            return false;
        }
        self.tag = le32(packet[4..8]);
        self.expected = le32(packet[8..12]);
        self.sent = 0;
        self.commands +|= 1;
        self.execute(packet[15..31]);
        if (self.data.len > self.expected) self.data = self.data[0..self.expected];
        if (self.sink.len > self.expected) self.sink = self.sink[0..self.expected];
        self.phase = if (self.data.len > 0) .data_in else if (self.sink.len > 0) .data_out else .status;
        return true;
    }

    /// A data-out packet lands in the blocks being written. The CSW is owed
    /// once the last byte the CBW promised is in.
    fn take(self: *Target, packet: []const u8) bool {
        const n = @min(packet.len, self.sink.len);
        self.land(packet[0..n]);
        self.sent +|= @intCast(@min(n, std.math.maxInt(u32)));
        if (self.sink.len == 0) self.phase = .status;
        return true;
    }

    /// Copy a data-out packet into the blocks being written, recording the
    /// bytes each piece replaces (H6). Pieces stay at one block so the
    /// pre-image fits the scratch without allocating; an aborted transfer
    /// simply never lands, so only bytes that actually arrive can record.
    fn land(self: *Target, packet: []const u8) void {
        var rest = packet;
        while (rest.len > 0) {
            const n = @min(@min(rest.len, block_len), self.sink.len);
            var before: [block_len]u8 = undefined;
            @memcpy(before[0..n], self.sink[0..n]);
            // The host's packet may sit in the disk's own bytes, so the
            // landing copy tolerates overlap.
            std.mem.copyForwards(u8, self.sink[0..n], rest[0..n]);
            if (self.obs) |o| {
                if (!std.mem.eql(u8, before[0..n], rest[0..n])) {
                    const at: u64 = @intFromPtr(self.sink.ptr) - @intFromPtr(self.disk.ptr);
                    o.bytes(.{ .base = 0, .offset = at, .initiator = .none, .pre = before[0..n] });
                }
            }
            self.sink = self.sink[n..];
            rest = rest[n..];
        }
    }

    /// The next bulk IN packet, at most `buf.len` bytes: the data stage
    /// first, then the CSW. Zero when nothing is owed.
    pub fn reply(self: *Target, buf: []u8) usize {
        switch (self.phase) {
            .command, .data_out => return 0,
            .data_in => {
                const n = @min(buf.len, self.data.len);
                @memcpy(buf[0..n], self.data[0..n]);
                self.data = self.data[n..];
                self.sent +|= @intCast(@min(n, std.math.maxInt(u32)));
                if (self.data.len == 0) self.phase = .status;
                return n;
            },
            .status => {
                if (buf.len < csw_len) return 0;
                self.writeCsw(buf[0..csw_len]);
                self.phase = .command;
                return csw_len;
            },
        }
    }

    /// A bus reset: whatever command was in flight is gone with it.
    /// The contract the echo device (src/components/usb/echo) calls. The board plugs this
    /// in once the stick is at its final address.
    pub fn function(self: *Target) usbhs_function.Function {
        return .{ .context = self, .vtable = &vtable };
    }

    const vtable: usbhs_function.Function.VTable = .{
        .resetFn = resetFn,
        .commandFn = commandFn,
        .pendingFn = pendingFn,
        .replyFn = replyFn,
    };

    fn resetFn(context: *anyopaque) void {
        target(context).reset();
    }

    fn commandFn(context: *anyopaque, packet: []const u8) bool {
        return target(context).command(packet);
    }

    fn pendingFn(context: *const anyopaque) bool {
        const self: *const Target = @ptrCast(@alignCast(context));
        return self.phase != .command;
    }

    fn replyFn(context: *anyopaque, into: []u8) usize {
        return target(context).reply(into);
    }

    fn target(context: *anyopaque) *Target {
        return @ptrCast(@alignCast(context));
    }

    pub fn reset(self: *Target) void {
        self.phase = .command;
        self.data = &.{};
        self.sink = &.{};
    }

    fn writeCsw(self: *const Target, out: *[csw_len]u8) void {
        std.mem.writeInt(u32, out[0..4], csw_signature, .little);
        std.mem.writeInt(u32, out[4..8], self.tag, .little);
        std.mem.writeInt(u32, out[8..12], self.expected -| self.sent, .little);
        out[12] = @backingInt(self.status);
    }

    fn execute(self: *Target, cdb: []const u8) void {
        self.status = .passed;
        self.data = &.{};
        self.sink = &.{};
        switch (cdb[0]) {
            op.test_unit_ready => _ = self.requireMedium(),
            op.request_sense => self.requestSense(),
            op.inquiry => self.data = inquiry_data[0..@min(inquiry_data.len, cdb[4])],
            op.mode_sense6 => {
                self.scratch[0..4].* = .{ 3, 0, 0, 0 };
                self.data = self.scratch[0..4];
            },
            op.mode_sense10 => {
                self.scratch[0..8].* = .{ 0, 6, 0, 0, 0, 0, 0, 0 };
                self.data = self.scratch[0..8];
            },
            op.start_stop_unit => _ = self.requireMedium(),
            op.prevent_allow => {},
            op.read_format_capacities => self.readFormatCapacities(),
            op.read_capacity10 => self.readCapacity(),
            op.read10 => self.read(cdb),
            op.write10 => self.write(cdb),
            op.synchronize_cache10 => _ = self.requireMedium(),
            else => self.fail(Sense.invalid_opcode),
        }
    }

    fn requireMedium(self: *Target) bool {
        if (self.blocks() != 0) return true;
        self.fail(Sense.no_medium);
        return false;
    }

    fn fail(self: *Target, sense: Sense) void {
        self.status = .failed;
        self.sense = sense;
        self.data = &.{};
        self.failed +|= 1;
    }

    /// Fixed-format sense data, then the condition is reported and cleared.
    fn requestSense(self: *Target) void {
        @memset(&self.scratch, 0);
        self.scratch[0] = 0x70;
        self.scratch[2] = self.sense.key;
        self.scratch[7] = 10;
        self.scratch[12] = self.sense.asc;
        self.scratch[13] = self.sense.ascq;
        self.sense = Sense.none;
        self.data = self.scratch[0..18];
    }

    fn readCapacity(self: *Target) void {
        if (!self.requireMedium()) return;
        std.mem.writeInt(u32, self.scratch[0..4], self.blocks() - 1, .big);
        std.mem.writeInt(u32, self.scratch[4..8], block_len, .big);
        self.data = self.scratch[0..8];
    }

    fn readFormatCapacities(self: *Target) void {
        @memset(self.scratch[0..12], 0);
        self.scratch[3] = 8;
        std.mem.writeInt(u32, self.scratch[4..8], self.blocks(), .big);
        self.scratch[8] = if (self.blocks() > 0) 0x02 else 0x03;
        self.scratch[9] = @truncate(block_len >> 16);
        self.scratch[10] = @truncate(block_len >> 8);
        self.scratch[11] = @truncate(block_len);
        self.data = self.scratch[0..12];
    }

    fn read(self: *Target, cdb: []const u8) void {
        const span = self.blocksOf(cdb) orelse return;
        self.reads +|= 1;
        self.data = span;
    }

    fn write(self: *Target, cdb: []const u8) void {
        const span = self.blocksOf(cdb) orelse return;
        self.writes +|= 1;
        self.sink = span;
    }

    /// The disk bytes a READ(10) or WRITE(10) names, or null after failing
    /// the command when there is no medium or the range runs off the end.
    fn blocksOf(self: *Target, cdb: []const u8) ?[]u8 {
        if (!self.requireMedium()) return null;
        const lba: u64 = std.mem.readInt(u32, cdb[2..6], .big);
        const count: u64 = std.mem.readInt(u16, cdb[7..9], .big);
        if (lba + count > self.blocks()) {
            self.fail(Sense.lba_out_of_range);
            return null;
        }
        return self.disk[lba * block_len .. (lba + count) * block_len];
    }
};

fn le32(bytes: *const [4]u8) u32 {
    return std.mem.readInt(u32, bytes, .little);
}

fn cbw(tag: u32, length: u32, cdb: []const u8) [cbw_len]u8 {
    var packet = @as([cbw_len]u8, @splat(0));
    std.mem.writeInt(u32, packet[0..4], cbw_signature, .little);
    std.mem.writeInt(u32, packet[4..8], tag, .little);
    std.mem.writeInt(u32, packet[8..12], length, .little);
    packet[12] = 0x80;
    packet[14] = @intCast(cdb.len);
    @memcpy(packet[15 .. 15 + cdb.len], cdb);
    return packet;
}

fn csw(target: *Target) [csw_len]u8 {
    var out = @as([csw_len]u8, @splat(0));
    std.testing.expectEqual(csw_len, target.reply(&out)) catch |err| @panic(@errorName(err));
    return out;
}

var disk_bytes = blk: {
    @setEvalBranchQuota(8 * block_len);
    var bytes = @as([4 * block_len]u8, @splat(0));
    for (&bytes, 0..) |*b, i| {
        b.* = @truncate(i / block_len + 0xA0);
    }
    break :blk bytes;
};

test "INQUIRY answers a direct-access device, then a passing CSW with the tag" {
    var target = Target{ .disk = &disk_bytes };
    try std.testing.expect(target.command(&cbw(7, 36, &.{ op.inquiry, 0, 0, 0, 36, 0 })));
    var buf: [512]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 36), target.reply(&buf));
    try std.testing.expectEqual(@as(u8, 0x00), buf[0]);
    try std.testing.expectEqualStrings("RA8EMU  ", buf[8..16]);
    const status = csw(&target);
    try std.testing.expectEqual(csw_signature, std.mem.readInt(u32, status[0..4], .little));
    try std.testing.expectEqual(@as(u32, 7), std.mem.readInt(u32, status[4..8], .little));
    try std.testing.expectEqual(@as(u8, 0), status[12]);
}

test "a host that asks for more than INQUIRY has gets the residue in the CSW" {
    var target = Target{ .disk = &disk_bytes };
    _ = target.command(&cbw(1, 64, &.{ op.inquiry, 0, 0, 0, 64, 0 }));
    var buf: [512]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 36), target.reply(&buf));
    const status = csw(&target);
    try std.testing.expectEqual(@as(u32, 28), std.mem.readInt(u32, status[8..12], .little));
}

test "READ CAPACITY reports the last block and the block length" {
    var target = Target{ .disk = &disk_bytes };
    _ = target.command(&cbw(2, 8, &.{ op.read_capacity10, 0, 0, 0, 0, 0, 0, 0, 0, 0 }));
    var buf: [512]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 8), target.reply(&buf));
    try std.testing.expectEqual(@as(u32, 3), std.mem.readInt(u32, buf[0..4], .big));
    try std.testing.expectEqual(block_len, std.mem.readInt(u32, buf[4..8], .big));
}

test "READ(10) hands back the sector asked for, one packet at a time" {
    var target = Target{ .disk = &disk_bytes };
    _ = target.command(&cbw(3, 1024, &.{ op.read10, 0, 0, 0, 0, 2, 0, 0, 2, 0 }));
    var buf: [512]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 512), target.reply(&buf));
    try std.testing.expectEqual(@as(u8, 0xA2), buf[0]);
    try std.testing.expectEqual(@as(usize, 512), target.reply(&buf));
    try std.testing.expectEqual(@as(u8, 0xA3), buf[511]);
    const status = csw(&target);
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, status[8..12], .little));
    try std.testing.expectEqual(@as(u8, 0), status[12]);
    try std.testing.expectEqual(@as(u32, 1), target.reads);
}

test "a read past the end fails and REQUEST SENSE says why, once" {
    var target = Target{ .disk = &disk_bytes };
    _ = target.command(&cbw(4, 512, &.{ op.read10, 0, 0, 0, 0, 4, 0, 0, 1, 0 }));
    try std.testing.expectEqual(@as(u8, 1), csw(&target)[12]);
    _ = target.command(&cbw(5, 18, &.{ op.request_sense, 0, 0, 0, 18, 0 }));
    var buf: [512]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 18), target.reply(&buf));
    try std.testing.expectEqual(@as(u8, 0x05), buf[2]);
    try std.testing.expectEqual(@as(u8, 0x21), buf[12]);
    _ = csw(&target);
    _ = target.command(&cbw(6, 18, &.{ op.request_sense, 0, 0, 0, 18, 0 }));
    _ = target.reply(&buf);
    try std.testing.expectEqual(@as(u8, 0), buf[2]);
}

test "a command it doesn't implement fails in the CSW, not on the pipe" {
    var target = Target{ .disk = &disk_bytes };
    try std.testing.expect(target.command(&cbw(8, 0, &.{ 0x04, 0, 0, 0, 0, 0 })));
    try std.testing.expectEqual(@as(u8, 1), csw(&target)[12]);
    try std.testing.expectEqual(Sense.invalid_opcode, target.sense);
}

test "no disk means TEST UNIT READY reports no medium" {
    var target = Target{};
    _ = target.command(&cbw(9, 0, &.{ op.test_unit_ready, 0, 0, 0, 0, 0 }));
    try std.testing.expectEqual(@as(u8, 1), csw(&target)[12]);
    try std.testing.expectEqual(Sense.no_medium, target.sense);
}

test "a packet that isn't a CBW is refused, and so is a second command before the CSW" {
    var target = Target{ .disk = &disk_bytes };
    var bad = cbw(1, 0, &.{op.test_unit_ready});
    bad[0] = 0;
    try std.testing.expect(!target.command(&bad));
    try std.testing.expect(!target.command(bad[0..12]));
    try std.testing.expect(target.command(&cbw(2, 0, &.{op.test_unit_ready})));
    try std.testing.expect(!target.command(&cbw(3, 0, &.{op.test_unit_ready})));
    try std.testing.expectEqual(@as(u32, 3), target.invalid);
}

test "a bus reset drops the command in flight" {
    var target = Target{ .disk = &disk_bytes };
    _ = target.command(&cbw(1, 512, &.{ op.read10, 0, 0, 0, 0, 0, 0, 0, 1, 0 }));
    target.reset();
    var buf: [512]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), target.reply(&buf));
    try std.testing.expect(target.command(&cbw(2, 0, &.{op.test_unit_ready})));
}

test "WRITE(10) takes its data on bulk OUT, then reads back what it wrote" {
    var target = Target{ .disk = &disk_bytes };
    const saved = disk_bytes[2 * block_len ..][0..block_len].*;
    defer disk_bytes[2 * block_len ..][0..block_len].* = saved;
    try std.testing.expect(target.command(&cbw(5, 512, &.{ op.write10, 0, 0, 0, 0, 2, 0, 0, 1, 0 })));
    try std.testing.expectEqual(Phase.data_out, target.phase);
    var buf: [512]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), target.reply(&buf));
    const half = @as([256]u8, @splat(0x11));
    try std.testing.expect(target.command(&half));
    try std.testing.expectEqual(Phase.data_out, target.phase);
    try std.testing.expect(target.command(&(@as([256]u8, @splat(0x22)))));
    const status = csw(&target);
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, status[8..12], .little));
    try std.testing.expectEqual(@as(u8, 0), status[12]);
    try std.testing.expectEqual(@as(u32, 1), target.writes);
    try std.testing.expect(target.command(&cbw(6, 512, &.{ op.read10, 0, 0, 0, 0, 2, 0, 0, 1, 0 })));
    try std.testing.expectEqual(@as(usize, 512), target.reply(&buf));
    try std.testing.expectEqual(@as(u8, 0x11), buf[0]);
    try std.testing.expectEqual(@as(u8, 0x22), buf[511]);
}

test "WRITE(10) past the end fails without a data stage" {
    var target = Target{ .disk = &disk_bytes };
    try std.testing.expect(target.command(&cbw(8, 512, &.{ op.write10, 0, 0, 0, 0, 4, 0, 0, 1, 0 })));
    try std.testing.expectEqual(Phase.status, target.phase);
    try std.testing.expectEqual(@as(u8, 1), csw(&target)[12]);
}

test "SYNCHRONIZE CACHE passes on a disk with medium" {
    var target = Target{ .disk = &disk_bytes };
    try std.testing.expect(target.command(&cbw(9, 0, &.{ op.synchronize_cache10, 0, 0, 0, 0, 0, 0, 0, 0, 0 })));
    try std.testing.expectEqual(@as(u8, 0), csw(&target)[12]);
}

test "a bus reset in the middle of a write drops the rest of it" {
    var target = Target{ .disk = &disk_bytes };
    _ = target.command(&cbw(3, 512, &.{ op.write10, 0, 0, 0, 0, 3, 0, 0, 1, 0 }));
    target.reset();
    try std.testing.expectEqual(Phase.command, target.phase);
    try std.testing.expect(!target.command(&(@as([8]u8, @splat(0)))));
}

/// A recording observer the tests attach to a stick target (H6).
const Hook = struct {
    writes: [4]W = undefined,
    write_count: usize = 0,

    const W = struct { offset: u64 = 0, pre: [512]u8 = undefined, len: usize = 0 };

    const vtable = observer.Observer.VTable{ .bytes = bytes, .barrier = barrier };

    fn bytes(ctx: *anyopaque, write: observer.Write) void {
        const self: *Hook = @ptrCast(@alignCast(ctx));
        const slot = &self.writes[self.write_count];
        slot.offset = write.offset;
        slot.len = write.pre.len;
        const len = @min(write.pre.len, slot.pre.len);
        @memcpy(slot.pre[0..len], write.pre[0..len]);
        self.write_count += 1;
    }

    fn barrier(ctx: *anyopaque, event: observer.Barrier) void {
        _ = ctx;
        _ = event;
    }

    fn obs(self: *Hook) observer.Observer {
        return .{ .ctx = self, .vtable = &vtable };
    }
};

test "a WRITE(10) records the bytes its packets replace" {
    var target = Target{ .disk = &disk_bytes };
    var hook = Hook{};
    target.obs = hook.obs();

    try std.testing.expect(target.command(&cbw(9, 512, &.{ op.write10, 0, 0, 0, 0, 1, 0, 0, 1, 0 })));
    var data: [512]u8 = @splat(0x5A);
    try std.testing.expect(target.command(&data));
    try std.testing.expectEqual(@as(usize, 1), hook.write_count);
    try std.testing.expectEqual(@as(u64, 512), hook.writes[0].offset);
    try std.testing.expectEqual(@as(usize, 512), hook.writes[0].len);
    // The pre-image is what the disk held there before the packet landed.
    try std.testing.expectEqual(@as(u8, 0xA1), hook.writes[0].pre[0]);
    try std.testing.expectEqual(@as(u8, 0x5A), target.disk[512]);
}

test "a packet that changes no byte invents no record" {
    var target = Target{ .disk = &disk_bytes };
    var hook = Hook{};
    target.obs = hook.obs();

    // The block as the test fixture laid it down, back over itself.
    try std.testing.expect(target.command(&cbw(10, 512, &.{ op.write10, 0, 0, 0, 0, 2, 0, 0, 2, 0 })));
    try std.testing.expect(target.command(disk_bytes[1024..1536]));
    try std.testing.expectEqual(@as(usize, 0), hook.write_count);
}

test "a short payload records only the bytes that landed" {
    var target = Target{ .disk = &disk_bytes };
    var hook = Hook{};
    target.obs = hook.obs();

    try std.testing.expect(target.command(&cbw(11, 1024, &.{ op.write10, 0, 0, 0, 0, 1, 0, 0, 2, 0 })));
    var data: [100]u8 = @splat(0x7E);
    try std.testing.expect(target.command(&data));
    try std.testing.expectEqual(@as(usize, 1), hook.write_count);
    try std.testing.expectEqual(@as(u64, 512), hook.writes[0].offset);
    try std.testing.expectEqual(@as(usize, 100), hook.writes[0].len);
    try std.testing.expectEqual(@as(u32, 100), target.sent);
    // The rest of the transfer is still owed before the CSW.
    try std.testing.expectEqual(Phase.data_out, target.phase);
}

test {
    _ = disk;
    _ = snapshot;
}

test "usb stick counters and sent total saturate without overflow" {
    var media: [block_len]u8 = @splat(0x5A);
    var stick = Target{
        .disk = &media,
        .commands = std.math.maxInt(u32),
        .invalid = std.math.maxInt(u32),
        .failed = std.math.maxInt(u32),
        .reads = std.math.maxInt(u32),
        .writes = std.math.maxInt(u32),
    };
    try std.testing.expect(!stick.command("bad"));
    try std.testing.expectEqual(std.math.maxInt(u32), stick.invalid);

    var cdb: [10]u8 = @splat(0);
    cdb[0] = op.read10;
    cdb[8] = 1;
    try std.testing.expect(stick.command(&cbw(1, block_len, &cdb)));
    stick.sent = std.math.maxInt(u32) - 4;
    var out: [block_len]u8 = undefined;
    try std.testing.expectEqual(@as(usize, block_len), stick.reply(&out));
    try std.testing.expectEqual(std.math.maxInt(u32), stick.sent);
    try std.testing.expectEqual(std.math.maxInt(u32), stick.commands);
    try std.testing.expectEqual(std.math.maxInt(u32), stick.reads);
}

test "MODE_SENSE(10), READ_FORMAT_CAPACITIES, and START_STOP_UNIT succeed" {
    var target = Target{ .disk = &disk_bytes };
    var buf: [64]u8 = undefined;

    try std.testing.expect(target.command(&cbw(10, 8, &.{ op.mode_sense10, 0, 0, 0, 0, 0, 0, 0, 8, 0 })));
    try std.testing.expectEqual(@as(usize, 8), target.reply(&buf));
    try std.testing.expectEqual(@as(u8, 6), buf[1]);
    try std.testing.expectEqual(@as(u8, 0), csw(&target)[12]);

    try std.testing.expect(target.command(&cbw(11, 12, &.{ op.read_format_capacities, 0, 0, 0, 0, 0, 0, 0, 12, 0 })));
    try std.testing.expectEqual(@as(usize, 12), target.reply(&buf));
    try std.testing.expectEqual(@as(u8, 8), buf[3]);
    try std.testing.expectEqual(@as(u32, 4), std.mem.readInt(u32, buf[4..8], .big));
    try std.testing.expectEqual(@as(u8, 0x02), buf[8]);
    try std.testing.expectEqual(@as(u8, 0), csw(&target)[12]);

    try std.testing.expect(target.command(&cbw(12, 0, &.{ op.start_stop_unit, 0, 0, 0, 1, 0 })));
    try std.testing.expectEqual(@as(u8, 0), csw(&target)[12]);
}
