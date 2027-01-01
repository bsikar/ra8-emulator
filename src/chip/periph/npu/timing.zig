//! Ethos-U55 MAC throughput decoding, optional SCU power gating, and
//! cycle-timed async busy completion state.
const std = @import("std");

/// Decode peak 8x8 MACs/cycle from `NPU_CONFIG[3:0]` (`macs_per_cc` = log2(MACs/cc)).
/// Ethos-U55 supports 32 (5), 64 (6), 128 (7), and 256 (8) MACs/cc.
pub fn macsPerCycle(config: u32) u64 {
    const shift: u4 = @truncate(config & 0xF);
    if (shift < 5 or shift > 8) return 256;
    return @as(u64, 1) << shift;
}

/// Optional board/SCU power-or-reset gate consulted before executing NPU commands.
pub const PowerGate = struct {
    context: *const anyopaque,
    enabledFn: *const fn (*const anyopaque) bool,

    pub fn enabled(self: PowerGate) bool {
        return self.enabledFn(self.context);
    }
};

/// Result emitted when a cycle-timed async job finishes.
pub const Finished = struct {
    status: u32,
    irq: bool,
};

/// Optional cycle-timed busy completion tracker for `NPU_STATUS.state`.
pub const AsyncState = struct {
    enabled: bool = false,
    remaining_cycles: u64 = 0,
    pending_status: u32 = 0,
    pending_irq: bool = false,

    pub fn isBusy(self: *const AsyncState) bool {
        return self.remaining_cycles > 0;
    }

    pub fn arm(self: *AsyncState, cycles: u64, status: u32, irq: bool) bool {
        if (!self.enabled or cycles == 0) return false;
        self.remaining_cycles = cycles;
        self.pending_status = status;
        self.pending_irq = irq;
        return true;
    }

    pub fn advance(self: *AsyncState, cycles: u64) ?Finished {
        if (self.remaining_cycles == 0 or cycles == 0) return null;
        if (cycles < self.remaining_cycles) {
            self.remaining_cycles -= cycles;
            return null;
        }
        const done: Finished = .{
            .status = self.pending_status,
            .irq = self.pending_irq,
        };
        self.reset();
        return done;
    }

    pub fn reset(self: *AsyncState) void {
        self.remaining_cycles = 0;
        self.pending_status = 0;
        self.pending_irq = false;
    }
};

test "macsPerCycle decodes Ethos-U55-64 and Ethos-U55-256 with a 4x ratio" {
    try std.testing.expectEqual(@as(u64, 32), macsPerCycle(0x0000_0805));
    try std.testing.expectEqual(@as(u64, 64), macsPerCycle(0x0000_1006));
    try std.testing.expectEqual(@as(u64, 128), macsPerCycle(0x0000_2007));
    try std.testing.expectEqual(@as(u64, 256), macsPerCycle(0x0000_3008));
    try std.testing.expectEqual(@as(u64, 4), macsPerCycle(0x0000_3008) / macsPerCycle(0x0000_1006));
    try std.testing.expectEqual(@as(u64, 256), macsPerCycle(0));
}

test "AsyncState holds busy across partial ticks and completes on expiry" {
    var st: AsyncState = .{ .enabled = true };
    try std.testing.expect(!st.isBusy());
    try std.testing.expect(st.arm(100, 0x22, true));
    try std.testing.expect(st.isBusy());
    try std.testing.expectEqual(@as(?Finished, null), st.advance(40));
    try std.testing.expectEqual(@as(u64, 60), st.remaining_cycles);
    const done = st.advance(60).?;
    try std.testing.expectEqual(@as(u32, 0x22), done.status);
    try std.testing.expect(done.irq);
    try std.testing.expect(!st.isBusy());
}
