//! Fault modes for a device on the I2C seam (RA8EMU-214, slice RA8EMU-522).
//!
//! A fault wraps a device's own seam rather than living in the part, so the
//! part stays about the part and any model can be made to misbehave the same
//! way. The wrapper hands the controller a riic_bus.Device of its own: it
//! decides whether an address phase is acknowledged, and it can rewrite what
//! a read hands back. Everything else goes straight through.
//!
//! Garbage is seeded, so a run with a fault on it repeats exactly.
const std = @import("std");

const gauge_mod = @import("../gauge_max17048/max17048.zig");
pub const lines = @import("lines.zig");
const riic_bus = @import("ra8_chip").periph.riic.bus;
pub const schedule = @import("schedule.zig");
pub const spec = @import("spec.zig");
const timebase = @import("ra8_chip").periph.timebase;

pub const Mode = union(enum) {
    /// Behave like the part.
    none,
    /// Gone from the bus: no address phase is acknowledged.
    disconnected,
    /// NACK every Nth address phase (1 is every one) and ACK the rest.
    nack_every: u32,
    /// Every byte read back is this value.
    stuck: u8,
    /// Every byte read back is noise from this seed.
    garbage: u32,
    /// Busy this many virtual ns after each write transaction ends, and
    /// NACK every address phase until then: the ACK polling a driver does
    /// on a slow part (RA8EMU-517). Needs the wrapper's clock.
    slow_ns: u64,
    /// Hold SCL low this many virtual ns before each byte read back: clock
    /// stretching (RA8EMU-532). The controller waits on the board clock.
    stretch_ns: u64,
};

pub const I2c = struct {
    inner: riic_bus.Device,
    mode: Mode = .none,
    /// Address phases seen, and how many of them were refused.
    phases: u32 = 0,
    refused: u32 = 0,
    noise: u32 = 0,
    /// The board's virtual time, for the slow mode. Without it a slow part
    /// is never busy, since there is no time to be busy for.
    clock: ?*const timebase.TimeBase = null,
    /// When a slow part answers again, and whether this transaction wrote.
    ready_at: u64 = 0,
    wrote: bool = false,

    pub fn wrap(inner: riic_bus.Device) I2c {
        return .{ .inner = inner };
    }

    pub fn timed(inner: riic_bus.Device, clock: *const timebase.TimeBase) I2c {
        return .{ .inner = inner, .clock = clock };
    }

    /// Put the device into `mode`. A garbage seed restarts its noise.
    pub fn set(self: *I2c, mode: Mode) void {
        self.mode = mode;
        if (mode == .garbage) self.noise = mode.garbage | 1;
    }

    pub fn device(self: *I2c) riic_bus.Device {
        return .{
            .address = self.inner.address,
            .context = self,
            .writeFn = write,
            .readFn = read,
            .stopFn = stop,
            .ackFn = ack,
            .stretchFn = stretch,
        };
    }

    fn stretch(context: *anyopaque) u64 {
        const self: *I2c = @ptrCast(@alignCast(context));
        return if (self.mode == .stretch_ns) self.mode.stretch_ns else 0;
    }

    fn ack(context: *anyopaque) bool {
        const self: *I2c = @ptrCast(@alignCast(context));
        self.phases +%= 1;
        const answers = switch (self.mode) {
            .disconnected => false,
            .nack_every => |every| every == 0 or self.phases % every != 0,
            .slow_ns => self.now() >= self.ready_at,
            else => true,
        } and self.inner.acks();
        if (!answers) self.refused +|= 1;
        return answers;
    }

    fn write(context: *anyopaque, byte: u8) void {
        const self: *I2c = @ptrCast(@alignCast(context));
        self.wrote = true;
        self.inner.write(byte);
    }

    fn read(context: *anyopaque, into: []u8) usize {
        const self: *I2c = @ptrCast(@alignCast(context));
        const given = self.inner.read(into);
        switch (self.mode) {
            .stuck => |value| @memset(into[0..given], value),
            .garbage => for (into[0..given]) |*byte| {
                byte.* = self.nextNoise();
            },
            else => {},
        }
        return given;
    }

    fn stop(context: *anyopaque) void {
        const self: *I2c = @ptrCast(@alignCast(context));
        if (self.mode == .slow_ns and self.wrote and self.clock != null) {
            self.ready_at = self.now() +| self.mode.slow_ns;
        }
        self.wrote = false;
        self.inner.stop();
    }

    fn now(self: *const I2c) u64 {
        const clock = self.clock orelse return 0;
        return clock.now();
    }

    fn nextNoise(self: *I2c) u8 {
        return noiseByte(&self.noise);
    }
};

/// xorshift32: cheap, and the same sequence for the same seed. Shared by
/// every wrapper so a seed means the same noise on any line.
pub fn noiseByte(state: *u32) u8 {
    var x = state.*;
    x ^= x << 13;
    x ^= x >> 17;
    x ^= x << 5;
    state.* = x;
    return @truncate(x);
}

const Rig = struct {
    gauge: gauge_mod.Gauge = .{},
    wrapper: I2c = undefined,
    registry: riic_bus.Registry = .{},

    fn init(self: *Rig) !void {
        self.wrapper = I2c.wrap(self.gauge.device());
        try self.registry.attach(self.wrapper.device());
    }

    /// Point at VERSION and read its two bytes, as a driver would.
    fn readVersion(self: *Rig) ?[2]u8 {
        const device = self.registry.answering(gauge_mod.address) orelse return null;
        device.write(gauge_mod.reg.version);
        device.stop();
        const again = self.registry.answering(gauge_mod.address) orelse return null;
        var word: [2]u8 = undefined;
        _ = again.read(&word);
        again.stop();
        return word;
    }
};

test "with no fault the gauge answers as itself" {
    var rig = Rig{};
    try rig.init();
    var plain = gauge_mod.Gauge{};
    var bare = riic_bus.Registry{};
    try bare.attach(plain.device());
    const direct = bare.find(gauge_mod.address).?;
    direct.write(gauge_mod.reg.version);
    direct.stop();
    var want: [2]u8 = undefined;
    _ = direct.read(&want);
    try std.testing.expectEqualSlices(u8, &want, &(rig.readVersion().?));
}

test "a disconnected gauge acknowledges nothing" {
    var rig = Rig{};
    try rig.init();
    rig.wrapper.set(.disconnected);
    try std.testing.expect(rig.readVersion() == null);
    try std.testing.expectEqual(@as(u32, 1), rig.wrapper.refused);
    rig.wrapper.set(.none);
    try std.testing.expect(rig.readVersion() != null);
}

test "NACK every third address phase refuses exactly those" {
    var rig = Rig{};
    try rig.init();
    rig.wrapper.set(.{ .nack_every = 3 });
    var answered: [6]bool = undefined;
    for (&answered) |*seen| {
        seen.* = rig.registry.answering(gauge_mod.address) != null;
    }
    try std.testing.expectEqualSlices(bool, &.{ true, true, false, true, true, false }, &answered);
    try std.testing.expectEqual(@as(u32, 2), rig.wrapper.refused);
}

test "a stuck gauge reads back one value" {
    var rig = Rig{};
    try rig.init();
    rig.wrapper.set(.{ .stuck = 0xA5 });
    try std.testing.expectEqualSlices(u8, &.{ 0xA5, 0xA5 }, &(rig.readVersion().?));
}

test "garbage is noise, and the same noise for the same seed" {
    var first = Rig{};
    try first.init();
    first.wrapper.set(.{ .garbage = 7 });
    var second = Rig{};
    try second.init();
    second.wrapper.set(.{ .garbage = 7 });
    const a = first.readVersion().?;
    try std.testing.expectEqualSlices(u8, &a, &(second.readVersion().?));
    var clean = Rig{};
    try clean.init();
    try std.testing.expect(!std.mem.eql(u8, &a, &(clean.readVersion().?)));
}

test "a disconnected gauge stays on the bus but answers no address phase" {
    var gauge = gauge_mod.Gauge{};
    var wrapper = I2c.wrap(gauge.device());
    wrapper.set(.disconnected);
    var registry = riic_bus.Registry{};
    try registry.attach(wrapper.device());
    try std.testing.expect(registry.find(gauge_mod.address) != null);
    try std.testing.expect(registry.answering(gauge_mod.address) == null);
}

test "a slow gauge NACKs after a write until its virtual deadline" {
    var clock = timebase.TimeBase{};
    var gauge = gauge_mod.Gauge{};
    var wrapper = I2c.timed(gauge.device(), &clock);
    wrapper.set(.{ .slow_ns = 5_000 });
    var registry = riic_bus.Registry{};
    try registry.attach(wrapper.device());
    const device = registry.answering(gauge_mod.address).?;
    device.write(gauge_mod.reg.version);
    device.stop();
    try std.testing.expect(registry.answering(gauge_mod.address) == null);
    clock.advance(4_999);
    try std.testing.expect(registry.answering(gauge_mod.address) == null);
    clock.advance(1);
    try std.testing.expect(registry.answering(gauge_mod.address) != null);
    try std.testing.expectEqual(@as(u32, 2), wrapper.refused);
}

test "a slow gauge stays ready across reads, and without a clock" {
    var clock = timebase.TimeBase{};
    var gauge = gauge_mod.Gauge{};
    var wrapper = I2c.timed(gauge.device(), &clock);
    wrapper.set(.{ .slow_ns = 5_000 });
    var registry = riic_bus.Registry{};
    try registry.attach(wrapper.device());
    const device = registry.answering(gauge_mod.address).?;
    var word: [2]u8 = undefined;
    _ = device.read(&word);
    device.stop();
    try std.testing.expect(registry.answering(gauge_mod.address) != null);
    var bare = I2c.wrap(gauge.device());
    bare.set(.{ .slow_ns = 5_000 });
    const loose = bare.device();
    loose.write(0);
    loose.stop();
    try std.testing.expect(loose.acks());
}

test "a stretching gauge reports its stretch, and other modes report none" {
    var gauge = gauge_mod.Gauge{};
    var wrapper = I2c.wrap(gauge.device());
    try std.testing.expectEqual(@as(u64, 0), wrapper.device().stretch());
    wrapper.set(.{ .stretch_ns = 750 });
    try std.testing.expectEqual(@as(u64, 750), wrapper.device().stretch());
    try std.testing.expect(wrapper.device().acks());
}

test {
    _ = lines;
    _ = schedule;
    _ = spec;
}

test "slow_ns saturates ready_at instead of overflowing u64 clock" {
    var gauge = gauge_mod.Gauge{};
    var clock = timebase.TimeBase{};
    clock.advance(10);
    var wrapper = I2c.timed(gauge.device(), &clock);
    wrapper.set(.{ .slow_ns = std.math.maxInt(u64) });
    const dev = wrapper.device();
    dev.write(gauge_mod.reg.version);
    dev.stop();
    try std.testing.expectEqual(std.math.maxInt(u64), wrapper.ready_at);
    try std.testing.expect(!dev.acks());
}
