//! The responder half of the I3C channel: what happens when the firmware
//! claims its own address and waits to be addressed instead of driving the
//! bus itself.
//!
//! Nothing else on this board is a controller, so the model plays one. Each
//! synthetic cycle is a controller write the firmware drains through the
//! data buffer, then a controller read the firmware answers with its echo,
//! paced by the firmware's own polling rather than by a clock here.
//!
//! dev counted a cycle whenever the firmware pushed a byte, whether or not
//! it had taken one first, and compared that byte against a stimulus the
//! firmware had never seen. A responder that never read anything came out of
//! the run with a clean echo record.
const std = @import("std");

const bus = @import("../riic/bus.zig");
const flag = @import("flags.zig");

const chip_root = @import("../../root.zig");

/// The byte stream the synthetic controller writes. This model's own: the
/// value rotates per cycle so an echo is a round trip rather than a constant
/// the firmware could return by accident.
pub const stimulus = struct {
    pub const seed: u8 = 0xA5;
    pub const step: u8 = 0x11;
};

/// Where one synthetic cycle stands.
pub const Phase = enum {
    /// Nothing in flight; the next status poll starts a cycle.
    idle,
    /// The controller wrote a byte and the firmware has not taken it yet.
    written,
    /// The firmware took it and the controller is reading the echo.
    reading,
};

pub const Target = struct {
    armed: bool = false,
    own_address: u7 = 0,
    phase: Phase = .idle,
    /// The byte the synthetic controller wrote for this cycle.
    byte: u8 = 0,
    /// Write-then-read cycles the firmware completed.
    cycles: u32 = 0,
    /// An echo came back as something other than what was written.
    mismatched: bool = false,
    /// Echoes pushed with no read in flight. dev counted each one as a
    /// completed cycle and checked it against a byte nobody had read.
    unprompted: u32 = 0,
    /// Buffer reads with nothing written to take. dev handed over the last
    /// cycle's byte again.
    starved: u32 = 0,
    /// Own addresses I2C keeps for itself. A part may not answer at one.
    refused: u32 = 0,

    pub fn quiet(self: *const Target) bool {
        return self.cycles == 0 and self.unprompted == 0 and self.starved == 0 and
            self.refused == 0 and !self.mismatched;
    }

    /// The firmware programmed its own address. Zero is how it gives the
    /// address back up, which is the only way out of this role.
    pub fn open(self: *Target, msdvad: u32) void {
        const claimed = bus.wire.addressOf(@truncate(msdvad));
        if (claimed == 0) {
            self.armed = false;
            self.phase = .idle;
            return;
        }
        if (bus.reserved.holds(claimed)) {
            self.refused += 1;
            return;
        }
        self.own_address = claimed;
        self.armed = true;
        self.phase = .idle;
    }

    /// NTST while the firmware is the addressed part. An idle poll is where
    /// the next cycle begins.
    pub fn status(self: *Target) u32 {
        if (self.phase == .idle) {
            self.byte = stimulus.seed +% @as(u8, @truncate(self.cycles)) *% stimulus.step;
            self.phase = .written;
        }
        return switch (self.phase) {
            .written => flag.ntst.rdbff0,
            .reading, .idle => flag.ntst.tdbef0,
        };
    }

    /// The firmware drains the byte the controller wrote.
    pub fn receive(self: *Target) u32 {
        if (self.phase != .written) {
            self.starved += 1;
            return 0;
        }
        self.phase = .reading;
        return self.byte;
    }

    /// The firmware answers with its echo, which ends the cycle.
    pub fn transmit(self: *Target, echo: u8) void {
        if (self.phase != .reading) {
            self.unprompted += 1;
            return;
        }
        if (echo != self.byte) self.mismatched = true;
        self.cycles += 1;
        self.phase = .idle;
    }
};

const test_flag = chip_root.periph.i3c.flags;

const target = @This();

fn test_armed(address: u7) target.Target {
    var responder = target.Target{};
    responder.open(@as(u32, address) << 1);
    return responder;
}

test "claiming an own address arms the responder" {
    var responder = test_armed(0x22);
    try std.testing.expect(responder.armed);
    try std.testing.expectEqual(@as(u7, 0x22), responder.own_address);
    try std.testing.expect(responder.quiet());
}

test "giving the address back up leaves the role" {
    var responder = test_armed(0x22);
    responder.open(0);
    try std.testing.expect(!responder.armed);
}

test "an own address I2C keeps for itself is refused" {
    var responder = target.Target{};
    responder.open(@as(u32, 0x7A) << 1);
    try std.testing.expect(!responder.armed);
    try std.testing.expectEqual(@as(u32, 1), responder.refused);
}

test "the first status poll starts a cycle with a byte to take" {
    var responder = test_armed(0x22);
    try std.testing.expectEqual(test_flag.ntst.rdbff0, responder.status());
    try std.testing.expectEqual(target.stimulus.seed, responder.byte);
}

test "taking the byte turns the buffer around" {
    var responder = test_armed(0x22);
    _ = responder.status();
    try std.testing.expectEqual(@as(u32, target.stimulus.seed), responder.receive());
    try std.testing.expectEqual(test_flag.ntst.tdbef0, responder.status());
}

test "the echo closes the cycle" {
    var responder = test_armed(0x22);
    _ = responder.status();
    const byte: u8 = @truncate(responder.receive());
    responder.transmit(byte);
    try std.testing.expectEqual(@as(u32, 1), responder.cycles);
    try std.testing.expect(!responder.mismatched);
    try std.testing.expect(!responder.quiet());
}

test "the written byte rotates per cycle" {
    var responder = test_armed(0x22);
    _ = responder.status();
    const first: u8 = @truncate(responder.receive());
    responder.transmit(first);
    _ = responder.status();
    const second: u8 = @truncate(responder.receive());
    try std.testing.expectEqual(target.stimulus.seed +% target.stimulus.step, second);
}

test "an echo that is not what was written is marked" {
    var responder = test_armed(0x22);
    _ = responder.status();
    _ = responder.receive();
    responder.transmit(0x00);
    try std.testing.expect(responder.mismatched);
    try std.testing.expectEqual(@as(u32, 1), responder.cycles);
}

test "an echo with nothing to echo is refused, not counted as a cycle" {
    var responder = test_armed(0x22);
    responder.transmit(0xAA);
    try std.testing.expectEqual(@as(u32, 0), responder.cycles);
    try std.testing.expectEqual(@as(u32, 1), responder.unprompted);
    // dev counted it and compared it against a byte nobody had read.
    try std.testing.expect(!responder.mismatched);
}

test "a drain with nothing written hands over nothing" {
    var responder = test_armed(0x22);
    try std.testing.expectEqual(@as(u32, 0), responder.receive());
    try std.testing.expectEqual(@as(u32, 1), responder.starved);
}

test "a second drain in the same cycle is not the same byte again" {
    var responder = test_armed(0x22);
    _ = responder.status();
    _ = responder.receive();
    try std.testing.expectEqual(@as(u32, 0), responder.receive());
    try std.testing.expectEqual(@as(u32, 1), responder.starved);
}

test "re-claiming the address restarts the cycle" {
    var responder = test_armed(0x22);
    _ = responder.status();
    responder.open(@as(u32, 0x30) << 1);
    try std.testing.expectEqual(target.Phase.idle, responder.phase);
    try std.testing.expectEqual(@as(u7, 0x30), responder.own_address);
}

test "ten cycles run end to end with every echo matching" {
    var responder = test_armed(0x22);
    for (0..10) |_| {
        _ = responder.status();
        const byte: u8 = @truncate(responder.receive());
        responder.transmit(byte);
    }
    try std.testing.expectEqual(@as(u32, 10), responder.cycles);
    try std.testing.expect(!responder.mismatched);
    try std.testing.expectEqual(@as(u32, 0), responder.unprompted);
}
