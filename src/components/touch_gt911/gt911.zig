//! The GoodIX GT911 touch controller on the carrier's I2C line, 7-bit
//! address 0x5D.
//!
//! The part is addressed with a 16-bit big-endian register pointer written
//! first, then read from wherever that pointer stands. A driver probes the
//! product id, then per frame reads the status byte (or a 9-byte burst of
//! status + point0) and writes a zero back to status to let the part latch
//! the next frame.
const std = @import("std");

const bus = @import("ra8_chip").periph.riic.bus;
const gpio = @import("ra8_chip").periph.gpio;
const user_switch = @import("../user_switch/user_switch.zig");

/// Live host touches for this panel: src/components/touch_gt911/touch_input.zig.
pub const host = @import("touch_input.zig");

pub const address: u7 = 0x5D;

/// The registers the driver names (GT911 programming guide Rev 0.1).
pub const reg = struct {
    pub const command: u16 = 0x8040;
    pub const product: u16 = 0x8140;
    pub const status: u16 = 0x814E;
    pub const point0: u16 = 0x814F;
};

/// The four ASCII bytes a probe reads back to know the part is there.
pub const product_id = [_]u8{ '9', '1', '1', 0 };

/// The status byte: buffer-ready in bit 7, the contact count in bits 3:0.
pub const status = struct {
    pub const ready: u8 = 0x80;
    pub const one_point: u8 = 0x01;
};

/// One eight-byte point record, and where each field sits in it.
pub const record = struct {
    pub const bytes: usize = 8;
    pub const track: usize = 0;
    pub const x_lsb: usize = 1;
    pub const x_msb: usize = 2;
    pub const y_lsb: usize = 3;
    pub const y_msb: usize = 4;
    pub const size_lsb: usize = 5;
    /// The size byte a contact reports.
    pub const pressure: u8 = 0x20;
};

/// The pointer is written high byte first.
pub const pointer_bytes: usize = 2;

/// Contacts a run may queue up front.
pub const queue_depth: usize = 8;

pub const Error = error{QueueFull};

pub const Contact = struct {
    x: u16 = 0,
    y: u16 = 0,
};

pub const Panel = struct {
    pointer: u16 = 0,
    /// Pointer bytes captured so far in this transfer.
    taken: usize = 0,
    /// The contact waiting to be read/acked, if there is one.
    armed: ?Contact = null,
    /// Whether the currently armed contact has already been counted in `reported`.
    armed_reported: bool = false,
    queued: [queue_depth]Contact = @splat(Contact{}),
    queued_len: usize = 0,
    queued_pos: usize = 0,
    /// Contacts the firmware actually drained.
    reported: u32 = 0,
    /// Frames the firmware acknowledged by writing a zero to status.
    acked: u32 = 0,
    /// Point reads with no contact armed.
    phantom: u32 = 0,
    /// Reads at a register this model does not carry.
    unknown: u32 = 0,

    pub fn quiet(self: *const Panel) bool {
        return self.reported == 0 and self.acked == 0 and self.phantom == 0 and
            self.unknown == 0;
    }

    /// Arm a contact directly, the way a single tap arrives.
    pub fn press(self: *Panel, contact: Contact) void {
        self.armed = contact;
        self.armed_reported = false;
    }

    /// Queue a contact for a later frame. The head is armed on the next
    /// status read, so a multi-tap flow drains one per frame.
    pub fn queue(self: *Panel, contact: Contact) Error!void {
        if (self.queued_pos == self.queued_len) {
            self.queued_pos = 0;
            self.queued_len = 0;
        } else if (self.queued_len >= queue_depth and self.queued_pos > 0) {
            const left = self.queued_len - self.queued_pos;
            std.mem.copyForwards(Contact, self.queued[0..left], self.queued[self.queued_pos..self.queued_len]);
            self.queued_pos = 0;
            self.queued_len = left;
        }
        if (self.queued_len >= queue_depth) return Error.QueueFull;
        self.queued[self.queued_len] = contact;
        self.queued_len += 1;
    }

    fn armNext(self: *Panel) void {
        if (self.armed != null) return;
        if (self.queued_pos >= self.queued_len) return;
        self.armed = self.queued[self.queued_pos];
        self.armed_reported = false;
        self.queued_pos += 1;
    }

    /// Pointer bytes first, high byte then low, then payload.
    pub fn write(self: *Panel, byte: u8) void {
        if (self.taken < pointer_bytes) {
            self.pointer = (self.pointer << 8) | byte;
            self.taken += 1;
            return;
        }
        if (self.pointer == reg.status and byte == 0) {
            self.armed = null;
            self.armed_reported = false;
            self.acked += 1;
        }
    }

    pub fn read(self: *Panel, into: []u8) usize {
        return switch (self.pointer) {
            reg.product => readId(into),
            reg.status => self.readStatus(into),
            reg.point0 => self.readPoint(into),
            else => blk: {
                self.unknown += 1;
                break :blk 0;
            },
        };
    }

    /// Read status (0x814E), optionally bursting straight into point0 (0x814F..0x8156)
    /// when the host asks for more than one byte (e.g. a 9-byte burst read).
    fn readStatus(self: *Panel, into: []u8) usize {
        self.armNext();
        if (into.len == 0) return 0;
        into[0] = if (self.armed != null) status.ready | status.one_point else 0;
        if (into.len == 1) return 1;
        const max_burst = 1 + record.bytes;
        const total = @min(into.len, max_burst);
        var rec: [record.bytes]u8 = @splat(0);
        if (self.armed) |contact| {
            fillPoint(contact, &rec);
            if (total == max_burst and !self.armed_reported) {
                self.reported += 1;
                self.armed_reported = true;
            }
        }
        @memcpy(into[1..total], rec[0 .. total - 1]);
        return total;
    }

    /// Read the 8-byte point0 record. The contact stays armed until firmware
    /// writes 0x00 to status (0x814E), matching real GT911 handshake semantics.
    fn readPoint(self: *Panel, into: []u8) usize {
        if (into.len < record.bytes) return 0;
        const contact = self.armed orelse {
            self.phantom += 1;
            return 0;
        };
        fillPoint(contact, into[0..record.bytes]);
        if (!self.armed_reported) {
            self.reported += 1;
            self.armed_reported = true;
        }
        return record.bytes;
    }

    /// A transfer ended, so the next one names its own register.
    pub fn stop(self: *Panel) void {
        self.taken = 0;
    }

    pub fn device(self: *Panel) bus.Device {
        return .{
            .address = address,
            .context = self,
            .writeFn = writeThunk,
            .readFn = readThunk,
            .stopFn = stopThunk,
        };
    }
};

fn fillPoint(contact: Contact, into: *[record.bytes]u8) void {
    @memset(into, 0);
    into[record.track] = 0;
    into[record.x_lsb] = @truncate(contact.x);
    into[record.x_msb] = @truncate(contact.x >> 8);
    into[record.y_lsb] = @truncate(contact.y);
    into[record.y_msb] = @truncate(contact.y >> 8);
    into[record.size_lsb] = record.pressure;
}

fn readId(into: []u8) usize {
    const served = @min(into.len, product_id.len);
    for (into[0..served], product_id[0..served]) |*slot, byte| {
        slot.* = byte;
    }
    return served;
}

fn writeThunk(context: *anyopaque, byte: u8) void {
    const self: *Panel = @ptrCast(@alignCast(context));
    self.write(byte);
}

fn readThunk(context: *anyopaque, into: []u8) usize {
    const self: *Panel = @ptrCast(@alignCast(context));
    return self.read(into);
}

fn stopThunk(context: *anyopaque) void {
    const self: *Panel = @ptrCast(@alignCast(context));
    self.stop();
}

const test_switches = [_]user_switch.Switch{
    .{ .name = "sw1", .port = 0, .pin = 9, .irq = 13 },
    .{ .name = "sw2", .port = 0, .pin = 8, .irq = 12 },
};

fn testPulledSwitches() gpio.Gpio {
    var pins = gpio.Gpio.init();
    for (test_switches) |one| {
        pins.pullUp(one.port, one.pin);
    }
    return pins;
}

fn point(panel: *Panel) [record.bytes]u8 {
    var buffer: [record.bytes]u8 = undefined;
    _ = panel.read(buffer[0..]);
    return buffer;
}

fn ack(panel: *Panel) void {
    panel.stop();
    panel.write(0x81);
    panel.write(0x4E);
    panel.write(0x00);
    panel.stop();
}

/// Read status then the point record the way a driver frame does, and ack.
fn frame(panel: *Panel) ?Contact {
    panel.stop();
    panel.write(0x81);
    panel.write(0x4E);
    var state: [1]u8 = undefined;
    _ = panel.read(state[0..]);
    panel.stop();
    if (state[0] & status.ready == 0) return null;
    panel.write(0x81);
    panel.write(0x4F);
    const rec = point(panel);
    ack(panel);
    return .{
        .x = @as(u16, rec[record.x_msb]) << 8 | rec[record.x_lsb],
        .y = @as(u16, rec[record.y_msb]) << 8 | rec[record.y_lsb],
    };
}

test "the pointer arrives high byte first" {
    var panel = Panel{};
    panel.write(0x81);
    panel.write(0x40);
    try std.testing.expectEqual(reg.product, panel.pointer);
}

test "the product id is what a probe reads back" {
    var panel = Panel{};
    panel.write(0x81);
    panel.write(0x40);
    var buffer: [4]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 4), panel.read(buffer[0..]));
    try std.testing.expectEqualSlices(u8, &product_id, buffer[0..]);
}

test "a short read of the product id serves what fits" {
    var panel = Panel{};
    panel.write(0x81);
    panel.write(0x40);
    var buffer: [2]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 2), panel.read(buffer[0..]));
    try std.testing.expectEqual(@as(u8, '9'), buffer[0]);
}

test "status reads not ready with nothing armed" {
    var panel = Panel{};
    panel.write(0x81);
    panel.write(0x4E);
    var buffer: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), panel.read(buffer[0..]));
    try std.testing.expectEqual(@as(u8, 0), buffer[0]);
}

test "status reads ready with one contact once a tap is armed" {
    var panel = Panel{};
    panel.press(.{ .x = 100, .y = 200 });
    panel.write(0x81);
    panel.write(0x4E);
    var buffer: [1]u8 = undefined;
    _ = panel.read(buffer[0..]);
    try std.testing.expectEqual(status.ready | status.one_point, buffer[0]);
}

test "the point record carries the coordinate little endian" {
    var panel = Panel{};
    panel.press(.{ .x = 0x0123, .y = 0x0456 });
    panel.write(0x81);
    panel.write(0x4F);
    const rec = point(&panel);
    try std.testing.expectEqual(@as(u8, 0x23), rec[record.x_lsb]);
    try std.testing.expectEqual(@as(u8, 0x01), rec[record.x_msb]);
    try std.testing.expectEqual(@as(u8, 0x56), rec[record.y_lsb]);
    try std.testing.expectEqual(@as(u8, 0x04), rec[record.y_msb]);
    try std.testing.expectEqual(record.pressure, rec[record.size_lsb]);
}

test "armed contact remains latched until status zero ack write" {
    var panel = Panel{};
    panel.press(.{ .x = 7, .y = 9 });
    panel.write(0x81);
    panel.write(0x4F);
    var buffer: [record.bytes]u8 = undefined;
    try std.testing.expectEqual(record.bytes, panel.read(buffer[0..]));
    try std.testing.expect(panel.armed != null);
    try std.testing.expectEqual(@as(u32, 1), panel.reported);

    // Reading status before ack still reports ready.
    panel.stop();
    panel.write(0x81);
    panel.write(0x4E);
    var st: [1]u8 = undefined;
    _ = panel.read(&st);
    try std.testing.expectEqual(status.ready | status.one_point, st[0]);

    // Writing 0x00 to status clears armed; subsequent point read is phantom.
    ack(&panel);
    try std.testing.expect(panel.armed == null);
    panel.write(0x81);
    panel.write(0x4F);
    try std.testing.expectEqual(@as(usize, 0), panel.read(buffer[0..]));
    try std.testing.expectEqual(@as(u32, 1), panel.phantom);
}

test "9-byte burst read from 0x814E returns status and point0 together" {
    var panel = Panel{};
    var burst: [9]u8 = @splat(0xFF);
    panel.write(0x81);
    panel.write(0x4E);
    try std.testing.expectEqual(@as(usize, 9), panel.read(&burst));
    try std.testing.expectEqual(@as(u8, 0), burst[0]);
    try std.testing.expectEqual(@as(u32, 0), panel.reported);
    try std.testing.expectEqual(@as(u32, 0), panel.phantom);
    panel.stop();

    panel.press(.{ .x = 0x0123, .y = 0x0456 });
    panel.write(0x81);
    panel.write(0x4E);
    try std.testing.expectEqual(@as(usize, 9), panel.read(&burst));
    try std.testing.expectEqual(status.ready | status.one_point, burst[0]);
    try std.testing.expectEqual(@as(u8, 0x23), burst[1 + record.x_lsb]);
    try std.testing.expectEqual(@as(u8, 0x01), burst[1 + record.x_msb]);
    try std.testing.expectEqual(@as(u8, 0x56), burst[1 + record.y_lsb]);
    try std.testing.expectEqual(@as(u8, 0x04), burst[1 + record.y_msb]);
    try std.testing.expectEqual(record.pressure, burst[1 + record.size_lsb]);
    try std.testing.expectEqual(@as(u32, 1), panel.reported);
    try std.testing.expect(panel.armed != null);
    ack(&panel);
    try std.testing.expect(panel.armed == null);
}

test "a point read with nothing armed reports no touch at all" {
    var panel = Panel{};
    panel.write(0x81);
    panel.write(0x4F);
    var buffer: [record.bytes]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), panel.read(buffer[0..]));
    try std.testing.expectEqual(@as(u32, 0), panel.reported);
    try std.testing.expectEqual(@as(u32, 1), panel.phantom);
}

test "a point read into a buffer too short for the record serves nothing" {
    var panel = Panel{};
    panel.press(.{ .x = 1, .y = 2 });
    panel.write(0x81);
    panel.write(0x4F);
    var buffer: [4]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), panel.read(buffer[0..]));
    try std.testing.expectEqual(@as(u32, 0), panel.reported);
}

test "writing zero to status acks the frame and drops the contact" {
    var panel = Panel{};
    panel.press(.{ .x = 3, .y = 4 });
    panel.write(0x81);
    panel.write(0x4E);
    panel.write(0x00);
    try std.testing.expect(panel.armed == null);
    try std.testing.expectEqual(@as(u32, 1), panel.acked);
}

test "a command write is accepted and changes nothing else" {
    var panel = Panel{};
    panel.press(.{ .x = 5, .y = 6 });
    panel.write(0x80);
    panel.write(0x40);
    panel.write(0x02);
    try std.testing.expect(panel.armed != null);
    try std.testing.expectEqual(@as(u32, 0), panel.acked);
}

test "a read at a register this model does not carry answers nothing" {
    var panel = Panel{};
    panel.write(0x90);
    panel.write(0x00);
    var buffer: [4]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), panel.read(buffer[0..]));
    try std.testing.expectEqual(@as(u32, 1), panel.unknown);
}

test "stop ends the pointer capture so the next transfer names its own" {
    var panel = Panel{};
    panel.write(0x81);
    panel.write(0x40);
    panel.stop();
    panel.write(0x81);
    panel.write(0x4E);
    try std.testing.expectEqual(reg.status, panel.pointer);
}

test "a queued sequence arms one contact per status read after ack" {
    var panel = Panel{};
    try panel.queue(.{ .x = 11, .y = 12 });
    try panel.queue(.{ .x = 21, .y = 22 });
    panel.write(0x81);
    panel.write(0x4E);
    var st: [1]u8 = undefined;
    _ = panel.read(st[0..]);
    panel.stop();
    panel.write(0x81);
    panel.write(0x4F);
    const first = point(&panel);
    try std.testing.expectEqual(@as(u8, 11), first[record.x_lsb]);
    ack(&panel);
    panel.write(0x81);
    panel.write(0x4E);
    _ = panel.read(st[0..]);
    panel.stop();
    panel.write(0x81);
    panel.write(0x4F);
    const second = point(&panel);
    try std.testing.expectEqual(@as(u8, 21), second[record.x_lsb]);
    try std.testing.expectEqual(@as(u32, 2), panel.reported);
}

test "the queue is bounded and says so" {
    var panel = Panel{};
    for (0..queue_depth) |_| {
        try panel.queue(.{ .x = 1, .y = 1 });
    }
    try std.testing.expectError(Error.QueueFull, panel.queue(.{ .x = 2, .y = 2 }));
}

test "a panel nothing touched is quiet" {
    var panel = Panel{};
    try std.testing.expect(panel.quiet());
    panel.press(.{ .x = 1, .y = 1 });
    try std.testing.expect(panel.quiet());
    panel.write(0x81);
    panel.write(0x4F);
    var buffer: [record.bytes]u8 = undefined;
    _ = panel.read(buffer[0..]);
    try std.testing.expect(!panel.quiet());
}

test "host touch lines that are not a contact are refused and counted" {
    var input = host.Input{};
    var panel = Panel{};
    var pins = gpio.Gpio.init();
    input.feedLine(&panel, &pins, "tap");
    input.feedLine(&panel, &pins, "12,");
    input.feedLine(&panel, &pins, " 7 , 9 \r");
    try std.testing.expectEqual(@as(u32, 2), input.refused);
    try std.testing.expectEqual(Contact{ .x = 7, .y = 9 }, frame(&panel).?);
}

test "a drained queue starts over, so a live source never fills it" {
    var panel = Panel{};
    var n: u16 = 0;
    while (n < 3 * queue_depth) : (n += 1) {
        try panel.queue(.{ .x = n, .y = n });
        try std.testing.expectEqual(Contact{ .x = n, .y = n }, frame(&panel).?);
    }
}

test "host switch lines press and release SW1 and SW2 on their active-low pins" {
    var input = host.Input{ .switches = &test_switches };
    var panel = Panel{};
    var pins = testPulledSwitches();
    try std.testing.expect(pins.pinLevel(test_switches[0].port, test_switches[0].pin));
    input.feedLine(&panel, &pins, "sw1 down");
    try std.testing.expect(!pins.pinLevel(test_switches[0].port, test_switches[0].pin));
    try std.testing.expect(pins.pinLevel(test_switches[1].port, test_switches[1].pin));
    input.feedLine(&panel, &pins, "sw2 down");
    input.feedLine(&panel, &pins, "sw1 up");
    try std.testing.expect(pins.pinLevel(test_switches[0].port, test_switches[0].pin));
    try std.testing.expect(!pins.pinLevel(test_switches[1].port, test_switches[1].pin));
    input.feedLine(&panel, &pins, "sw2 sideways");
    try std.testing.expectEqual(@as(u32, 3), input.switched);
    try std.testing.expectEqual(@as(u32, 1), input.refused);
    try std.testing.expectEqual(@as(u32, 0), panel.queued_len);
}

test "a stream with no switches from the board refuses switch lines" {
    var input = host.Input{};
    var panel = Panel{};
    var pins = testPulledSwitches();
    input.feedLine(&panel, &pins, "sw1 down");
    try std.testing.expect(pins.pinLevel(test_switches[0].port, test_switches[0].pin));
    try std.testing.expectEqual(@as(u32, 0), input.switched);
    try std.testing.expectEqual(@as(u32, 1), input.refused);
}

test {
    _ = host;
}

test "queue compacts drained slots before reporting QueueFull" {
    var panel = Panel{};
    for (0..queue_depth) |i| {
        try panel.queue(.{ .x = @intCast(i), .y = 10 });
    }
    try std.testing.expectError(Error.QueueFull, panel.queue(.{ .x = 99, .y = 10 }));

    var status_buf: [1]u8 = undefined;
    panel.write(reg.status >> 8);
    panel.write(reg.status & 0xFF);
    _ = panel.read(&status_buf);
    panel.write(0);
    panel.stop();

    try panel.queue(.{ .x = 77, .y = 20 });
    try std.testing.expectEqual(@as(usize, queue_depth), panel.queued_len);
    try std.testing.expectEqual(@as(usize, 0), panel.queued_pos);
}
