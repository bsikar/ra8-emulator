//! MRMS code-MRAM frequency latches and prefetch buffer at 0x4013_C000 (HUM Ch 59.5).
//!
//!   MRCPFB  (+0x000)  prefetch buffer enable, bit 0
//!   MRCFREQ (+0x004)  MRICLK MHz, write key 0x1E in bits [31:24]
//!   MREFREQ (+0x008)  MRPCLK MHz, write key 0xE1 in bits [31:24]
//!
//! Frequency registers require their key byte on write; mismatches are dropped
//! and counted. Accepted writes strip the key and store bits [23:0].
//!
//! Ordering violations are counted (not refused): changing frequency with
//! MRCPFB enabled (HUM Ch 59.4.3), or enabling MRCPFB below 100 MHz. No memory
//! wait states or prefetch timing are modelled.
const std = @import("std");

const periph = @import("../registry.zig");

/// The ECC controls, error status and MRPSC on the same window: ecc.zig.
pub const ecc = @import("ecc.zig");

/// Window geometry: the R_MRMS base and the three registers on it.
pub const win_base: u32 = 0x4013_C000;
pub const win_span: u32 = 0x0C;

/// Register offsets from `win_base` (ra8_mrms_offset_t).
pub const regs = struct {
    const mrcpfb: u32 = 0x00;
    pub const mrcfreq: u32 = 0x04;
    pub const mrefreq: u32 = 0x08;
};

/// The keys the two frequency latches demand, already in place in the top
/// byte (ra8_mrms_key_t).
pub const key = struct {
    pub const mrcfreq: u32 = 0x1E00_0000;
    pub const mrefreq: u32 = 0xE100_0000;
    /// The byte the key occupies; everything below it is the frequency.
    pub const mask: u32 = 0xFF00_0000;
};

/// MRCPFB bit 0, the prefetch buffer enable (ra8_mrms_pfb_t).
pub const prefetch_on: u32 = 0x01;

/// The MRICLK floor the prefetch buffer may only be enabled above
/// (k_ra8_mrcpfb_threshold_mhz, FSP BSP_PRV_MRCPFB_LIMIT).
pub const threshold_mhz: u32 = 100;

/// One keyed frequency latch: what it holds and what it turned away.
pub const Latch = struct {
    /// The key a store has to carry for this latch to accept it.
    wants: u32,
    /// The megahertz the latch holds. The key is never part of this.
    mhz: u32 = 0,
    /// Stores that carried the right key and landed.
    latched: u32 = 0,
    /// Stores dropped because the key byte was wrong.
    refused: u32 = 0,

    /// A store lands only with the right key, and only the frequency is
    /// kept, which is what lets the driver's readback match what it asked
    /// for.
    pub fn store(self: *Latch, value: u32) void {
        if (value & key.mask != self.wants) {
            self.refused +%= 1;
            return;
        }
        self.mhz = value & ~key.mask;
        self.latched +%= 1;
    }
};

/// The three registers, and what the run did to them.
pub const Mrms = struct {
    code: Latch = .{ .wants = key.mrcfreq },
    extra: Latch = .{ .wants = key.mrefreq },
    /// MRCPFB, retained as written.
    pfb: u32 = 0,
    /// Frequency stores taken with the prefetch buffer still up.
    hot_changes: u32 = 0,
    /// Stores that left the buffer up while MRCFREQ is under the floor.
    early_enables: u32 = 0,

    /// An image that never brought the clocks up has nothing to narrate.
    pub fn quiet(self: *const Mrms) bool {
        return self.code.latched == 0 and self.code.refused == 0 and
            self.extra.latched == 0 and self.extra.refused == 0 and self.pfb == 0 and
            self.hot_changes == 0 and self.early_enables == 0;
    }

    /// Whether the prefetch buffer is switched on right now.
    pub fn prefetching(self: *const Mrms) bool {
        return self.pfb & prefetch_on != 0;
    }

    pub fn read(self: *Mrms, address: u32, width: u3) u32 {
        _ = width;
        return switch (address -% win_base) {
            regs.mrcpfb => self.pfb,
            regs.mrcfreq => self.code.mhz,
            regs.mrefreq => self.extra.mhz,
            else => 0,
        };
    }

    /// A frequency store the procedure wanted done with the buffer down.
    /// The store still lands; what the buffer then holds is code fetched at
    /// the old wait states, which is not a register state to model, so the
    /// run counts the store rather than turning it away.
    fn latch(self: *Mrms, which: *Latch, value: u32) void {
        if (value & key.mask == which.wants and self.prefetching()) self.hot_changes +%= 1;
        which.store(value);
    }

    /// MRCPFB is retained as written either way; a store that leaves the
    /// buffer up while MRCFREQ is under the floor is counted, because the
    /// driver reads MRCFREQ back for exactly this test and then declines.
    fn setPrefetch(self: *Mrms, value: u32) void {
        self.pfb = value;
        if (self.prefetching() and self.code.mhz < threshold_mhz) self.early_enables +%= 1;
    }

    pub fn write(self: *Mrms, address: u32, width: u3, value: u32) void {
        _ = width;
        switch (address -% win_base) {
            regs.mrcpfb => self.setPrefetch(value),
            regs.mrcfreq => self.latch(&self.code, value),
            regs.mrefreq => self.latch(&self.extra, value),
            else => {},
        }
    }

    pub fn block(self: *Mrms) periph.Block {
        return .{
            .name = "MRMS",
            .base = win_base,
            .size = win_span,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
        };
    }
};

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *Mrms = @ptrCast(@alignCast(context));
    return self.read(address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Mrms = @ptrCast(@alignCast(context));
    self.write(address, width, value);
}

const mrms = @This();

fn unit() mrms.Mrms {
    return .{};
}

test "an image that touched nothing here stays out of the report" {
    var m = unit();
    try std.testing.expect(m.quiet());
}

test "a frequency store carrying the right key latches the megahertz" {
    var m = unit();
    m.write(mrms.win_base + mrms.regs.mrcfreq, 4, mrms.key.mrcfreq | 250);
    try std.testing.expectEqual(@as(u32, 250), m.code.mhz);
    try std.testing.expectEqual(@as(u32, 1), m.code.latched);
}

test "the key is not part of what reads back" {
    var m = unit();
    m.write(mrms.win_base + mrms.regs.mrcfreq, 4, mrms.key.mrcfreq | 250);
    try std.testing.expectEqual(@as(u32, 250), m.read(mrms.win_base + mrms.regs.mrcfreq, 4));
}

test "the driver's own wait loop terminates on the second read" {
    var m = unit();
    const at = mrms.win_base + mrms.regs.mrcfreq;
    try std.testing.expect(m.read(at, 4) != 250);
    m.write(at, 4, mrms.key.mrcfreq | 250);
    try std.testing.expectEqual(@as(u32, 250), m.read(at, 4));
}

test "a store with the wrong key is dropped and counted" {
    var m = unit();
    const at = mrms.win_base + mrms.regs.mrcfreq;
    m.write(at, 4, mrms.key.mrefreq | 250);
    try std.testing.expectEqual(@as(u32, 0), m.code.mhz);
    try std.testing.expectEqual(@as(u32, 1), m.code.refused);
    try std.testing.expectEqual(@as(u32, 0), m.code.latched);
}

test "a store with no key at all is dropped too" {
    var m = unit();
    m.write(mrms.win_base + mrms.regs.mrcfreq, 4, 250);
    try std.testing.expectEqual(@as(u32, 0), m.code.mhz);
    try std.testing.expectEqual(@as(u32, 1), m.code.refused);
}

test "a dropped store leaves the previous frequency standing" {
    var m = unit();
    const at = mrms.win_base + mrms.regs.mrcfreq;
    m.write(at, 4, mrms.key.mrcfreq | 250);
    m.write(at, 4, 125);
    try std.testing.expectEqual(@as(u32, 250), m.read(at, 4));
}

test "the two latches want different keys and do not accept each other's" {
    var m = unit();
    m.write(mrms.win_base + mrms.regs.mrefreq, 4, mrms.key.mrefreq | 125);
    try std.testing.expectEqual(@as(u32, 125), m.extra.mhz);
    m.write(mrms.win_base + mrms.regs.mrefreq, 4, mrms.key.mrcfreq | 125);
    try std.testing.expectEqual(@as(u32, 1), m.extra.refused);
}

test "the two latches are separate registers" {
    var m = unit();
    m.write(mrms.win_base + mrms.regs.mrcfreq, 4, mrms.key.mrcfreq | 250);
    m.write(mrms.win_base + mrms.regs.mrefreq, 4, mrms.key.mrefreq | 125);
    try std.testing.expectEqual(@as(u32, 250), m.read(mrms.win_base + mrms.regs.mrcfreq, 4));
    try std.testing.expectEqual(@as(u32, 125), m.read(mrms.win_base + mrms.regs.mrefreq, 4));
}

test "MRCPFB has no key and is retained as written" {
    var m = unit();
    const at = mrms.win_base + mrms.regs.mrcpfb;
    try std.testing.expect(!m.prefetching());
    m.write(at, 4, mrms.prefetch_on);
    try std.testing.expect(m.prefetching());
    try std.testing.expectEqual(@as(u32, 1), m.read(at, 4));
    m.write(at, 4, 0);
    try std.testing.expect(!m.prefetching());
}

test "the prefetch dummy reads after a clear read back the cleared word" {
    var m = unit();
    const at = mrms.win_base + mrms.regs.mrcpfb;
    m.write(at, 4, mrms.prefetch_on);
    m.write(at, 4, 0);
    for (0..3) |_| {
        try std.testing.expectEqual(@as(u32, 0), m.read(at, 4));
    }
}

test "a refused store is enough to put the unit in the report" {
    var m = unit();
    m.write(mrms.win_base + mrms.regs.mrcfreq, 4, 250);
    try std.testing.expect(!m.quiet());
}

test "the window covers the three registers the driver names" {
    try std.testing.expectEqual(@as(u32, 0x4013_C000), mrms.win_base);
    try std.testing.expectEqual(@as(u32, 0x0C), mrms.win_span);
}

test "a frequency store with the buffer still up is counted, not turned away" {
    var m = unit();
    m.write(mrms.win_base + mrms.regs.mrcpfb, 4, mrms.prefetch_on);
    m.write(mrms.win_base + mrms.regs.mrcfreq, 4, mrms.key.mrcfreq | 250);
    try std.testing.expectEqual(@as(u32, 250), m.code.mhz);
    try std.testing.expectEqual(@as(u32, 1), m.code.latched);
    try std.testing.expectEqual(@as(u32, 1), m.hot_changes);
}

test "the other latch answers to the same rule" {
    var m = unit();
    m.write(mrms.win_base + mrms.regs.mrcpfb, 4, mrms.prefetch_on);
    m.write(mrms.win_base + mrms.regs.mrefreq, 4, mrms.key.mrefreq | 200);
    try std.testing.expectEqual(@as(u32, 200), m.extra.mhz);
    try std.testing.expectEqual(@as(u32, 1), m.hot_changes);
}

test "the driver's own order counts nothing" {
    var m = unit();
    m.write(mrms.win_base + mrms.regs.mrcpfb, 4, 0);
    m.write(mrms.win_base + mrms.regs.mrcfreq, 4, mrms.key.mrcfreq | 250);
    m.write(mrms.win_base + mrms.regs.mrefreq, 4, mrms.key.mrefreq | 250);
    m.write(mrms.win_base + mrms.regs.mrcpfb, 4, mrms.prefetch_on);
    try std.testing.expectEqual(@as(u32, 0), m.hot_changes);
    try std.testing.expectEqual(@as(u32, 0), m.early_enables);
    try std.testing.expect(m.prefetching());
}

test "enabling the buffer under the floor is counted" {
    var m = unit();
    m.write(mrms.win_base + mrms.regs.mrcfreq, 4, mrms.key.mrcfreq | (mrms.threshold_mhz - 1));
    m.write(mrms.win_base + mrms.regs.mrcpfb, 4, mrms.prefetch_on);
    try std.testing.expectEqual(@as(u32, 1), m.early_enables);
    try std.testing.expect(m.prefetching());
}

test "the floor itself is high enough" {
    var m = unit();
    m.write(mrms.win_base + mrms.regs.mrcfreq, 4, mrms.key.mrcfreq | mrms.threshold_mhz);
    m.write(mrms.win_base + mrms.regs.mrcpfb, 4, mrms.prefetch_on);
    try std.testing.expectEqual(@as(u32, 0), m.early_enables);
}

test "a store that puts the buffer down counts nothing either way" {
    var m = unit();
    m.write(mrms.win_base + mrms.regs.mrcpfb, 4, 0);
    try std.testing.expectEqual(@as(u32, 0), m.early_enables);
    try std.testing.expect(!m.prefetching());
    try std.testing.expect(m.quiet());
}

test "either count alone is enough to be worth reporting" {
    var m = unit();
    m.write(mrms.win_base + mrms.regs.mrcpfb, 4, mrms.prefetch_on);
    m.write(mrms.win_base + mrms.regs.mrcpfb, 4, 0);
    try std.testing.expectEqual(@as(u32, 1), m.early_enables);
    try std.testing.expect(!m.quiet());
}

test "a wrong-key frequency store while prefetching is refused without counting a hot change" {
    var m = unit();
    m.write(mrms.win_base + mrms.regs.mrcfreq, 4, mrms.key.mrcfreq | 250);
    m.write(mrms.win_base + mrms.regs.mrcpfb, 4, mrms.prefetch_on);
    m.write(mrms.win_base + mrms.regs.mrcfreq, 4, 125);
    try std.testing.expectEqual(@as(u32, 1), m.code.refused);
    try std.testing.expectEqual(@as(u32, 250), m.code.mhz);
    try std.testing.expectEqual(@as(u32, 0), m.hot_changes);
}

test {
    _ = ecc;
}
