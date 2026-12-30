//! RSTSR: why the part booted, so a firmware can read its own reset cause.
//!
//! The RA8D2 latches the cause of every reset in the RSTSRn registers inside
//! R_SYSTEM and keeps them across the reset itself: that is the whole point of
//! them, a firmware asks "why am I running" on the way up and takes a different
//! path after a watchdog reset than after a power-on.
//!
//! The registers sit in two separate stretches of SYSC rather than one window,
//! so this block claims both and leaves the rest of R_SYSTEM to the sparse
//! file and to the other SYSC models (PRCR, the backup file, the voltage
//! monitors):
//!
//!   RSTSR1 (32b) 0x4001_E0C0   IWDTRF, WDTRF, SWRF
//!   RSTSR0  (8b) 0x4001_EA40   PORF, LVD0/1/2/4/5RF, DPSRSTF, plus RSTSR2 (CWSF) +0x04, RSTSR3 +0x08
//!
//! Without a model the sparse file answers these, and a sparse read of an
//! address nothing wrote alternates zero and all-ones, so a driver asking for
//! the cause gets either "no flags at all" or "every cause at once", and both
//! readings are wrong.
const std = @import("std");

const periph = @import("registry.zig");
const prcr = @import("prcr.zig");
const syrstmsk = @import("syrstmsk.zig");

/// RSTSR1 geometry: one 32-bit register.
pub const rstsr1 = struct {
    pub const base: u32 = 0x4001_E0C0;
    pub const span: u32 = 0x4;
};

/// RSTSR0 geometry: the 8-bit RSTSR0 with RSTSR2 and RSTSR3 behind it.
pub const rstsr0 = struct {
    pub const base: u32 = 0x4001_EA40;
    pub const span: u32 = 0xC;
    const off_r0: u32 = 0x00;
    const off_r2: u32 = 0x04;
    const off_r3: u32 = 0x08;
};

/// The cause bits this model latches. RSTSR0 carries the power-on, voltage
/// monitor, and deep-standby flags; RSTSR1 carries the ones a running firmware
/// can cause itself.
pub const cause = struct {
    /// RSTSR0.PORF, bit 0: a power-on reset.
    pub const porf: u8 = 0x01;
    /// RSTSR0.LVD0RF, bit 1: voltage monitor 0 reset.
    pub const lvd0rf: u8 = 0x02;
    /// RSTSR0.LVD1RF, bit 2: voltage monitor 1 reset.
    pub const lvd1rf: u8 = 0x04;
    /// RSTSR0.LVD2RF, bit 3: voltage monitor 2 reset.
    pub const lvd2rf: u8 = 0x08;
    /// RSTSR0.LVD4RF, bit 5: voltage monitor 4 reset.
    pub const lvd4rf: u8 = 0x20;
    /// RSTSR0.LVD5RF, bit 6: voltage monitor 5 reset.
    pub const lvd5rf: u8 = 0x40;
    /// RSTSR0.DPSRSTF, bit 7: deep software standby cancel reset.
    pub const dpsrstf: u8 = 0x80;
    pub const rstsr0_all: u8 = porf | lvd0rf | lvd1rf | lvd2rf | lvd4rf | lvd5rf | dpsrstf;
    /// RSTSR1.IWDTRF, bit 0: an independent-watchdog reset.
    pub const iwdtrf: u32 = 0x0000_0001;
    /// RSTSR1.WDTRF, bit 1: a watchdog-0 reset.
    pub const wdtrf: u32 = 0x0000_0002;
    /// RSTSR1.SWRF, bit 2: a software reset (AIRCR.SYSRESETREQ).
    pub const swrf: u32 = 0x0000_0004;
    pub const rstsr1_all: u32 = iwdtrf | wdtrf | swrf;
};

/// What asked for the reboot: watchdog, software, voltage monitor, or deep standby wake.
pub const Source = enum { watchdog, iwdt, software, lvd1, lvd2, lvd4, lvd5, deep_standby };

/// The latched cause flags plus the pending reboot request.
///
/// The flags are sticky on purpose: they survive the reboot they describe, and
/// clear only when the firmware clears them or the process starts again. A
/// fresh Reset is a cold boot, so PORF is set from the start.
pub const Reset = struct {
    rstsr1: u32 = 0,
    rstsr0: u8 = cause.porf,
    rstsr2: u8 = 0,
    rstsr3: u8 = 0,
    /// A reboot a peripheral has asked for and nothing has performed yet.
    pending: ?Source = null,
    /// Reboots requested over the whole run.
    requests: u32 = 0,
    /// Acks that cleared nothing because they wrote a one at a set flag.
    bad_acks: u32 = 0,
    /// SYRSTMSK0/1/2: which of these causes the part is still allowed to act
    /// on. Same reset controller, its own file. Left undefined until the
    /// board calls watchWatchdogs(), because the mask cannot be built without
    /// this board's own protection model and its two watchdogs.
    masks: syrstmsk.Mask = undefined,

    pub fn init() Reset {
        return .{};
    }

    /// Wire up SYRSTMSK. The two watchdog mask bits freeze while their
    /// watchdog is running, so the mask reads the live armed flags rather
    /// than a copy taken at boot.
    pub fn watchWatchdogs(
        self: *Reset,
        protection: *const prcr.Prcr,
        watchdog_armed: *const bool,
        heartbeat_armed: *const bool,
    ) void {
        self.masks = syrstmsk.Mask.init(protection, watchdog_armed, heartbeat_armed);
    }

    /// The SYRSTMSK0/1/2 window. Only valid after watchWatchdogs().
    pub fn maskBlock(self: *Reset) periph.Block {
        return self.masks.block();
    }

    /// A run that never touched the block and never had a cause latched past
    /// the power-on one stays out of the end-of-run report.
    pub fn quiet(self: *const Reset) bool {
        return self.rstsr1 == 0 and (self.rstsr0 & ~cause.porf) == 0 and
            self.pending == null and self.requests == 0 and self.bad_acks == 0;
    }

    /// Whether the firmware would see `flag` in RSTSR1 right now.
    pub fn latched(self: *const Reset, flag: u32) bool {
        return self.rstsr1 & flag != 0;
    }

    /// Whether the firmware would see `flag` in RSTSR0 right now.
    pub fn latchedRstsr0(self: *const Reset, flag: u8) bool {
        return self.rstsr0 & flag != 0;
    }

    /// A peripheral asking for the part to be reset. Silicon reboots here; the
    /// cause is latched at once so it is readable either way, and the request
    /// is held for whoever performs the reboot.
    pub fn request(self: *Reset, source: Source) void {
        self.pending = source;
        self.requests +%= 1;
        self.setCause(source);
    }

    /// The reboot happened: PORF drops because this was not a power-on, and
    /// the cause flag stays latched for the firmware coming up.
    fn setCause(self: *Reset, source: Source) void {
        self.rstsr0 &= ~cause.porf;
        switch (source) {
            .watchdog => self.rstsr1 |= cause.wdtrf,
            .iwdt => self.rstsr1 |= cause.iwdtrf,
            .software => self.rstsr1 |= cause.swrf,
            .lvd1 => self.rstsr0 |= cause.lvd1rf,
            .lvd2 => self.rstsr0 |= cause.lvd2rf,
            .lvd4 => self.rstsr0 |= cause.lvd4rf,
            .lvd5 => self.rstsr0 |= cause.lvd5rf,
            .deep_standby => self.rstsr0 |= cause.dpsrstf,
        }
    }

    /// Hand the pending request to the caller that will perform it, once.
    fn takeRequest(self: *Reset) ?Source {
        defer self.pending = null;
        return self.pending;
    }

    pub fn read(self: *Reset, address: u32, width: u3) u32 {
        if (address >= rstsr1.base and address < rstsr1.base + rstsr1.span) {
            const lane_bits: u32 = switch (width) {
                1 => 0xFF,
                2 => 0xFFFF,
                else => 0xFFFF_FFFF,
            };
            const shift: u5 = if (width >= 4) 0 else @intCast((address - rstsr1.base) * 8);
            return (self.rstsr1 >> shift) & lane_bits;
        }
        return switch (address -% rstsr0.base) {
            rstsr0.off_r0 => self.rstsr0,
            rstsr0.off_r2 => self.rstsr2,
            rstsr0.off_r3 => self.rstsr3,
            else => 0,
        };
    }

    pub fn write(self: *Reset, address: u32, width: u3, value: u32) void {
        if (address >= rstsr1.base and address < rstsr1.base + rstsr1.span) {
            const lane_bits: u32 = switch (width) {
                1 => 0xFF,
                2 => 0xFFFF,
                else => 0xFFFF_FFFF,
            };
            const shift: u5 = if (width >= 4) 0 else @intCast((address - rstsr1.base) * 8);
            const lane_mask: u32 = lane_bits << shift;
            const held_lane = self.rstsr1 & lane_mask;
            const kept_lane = self.ack(u32, held_lane, (value & lane_bits) << shift);
            self.rstsr1 = (self.rstsr1 & ~lane_mask) | kept_lane;
            return;
        }
        switch (address -% rstsr0.base) {
            rstsr0.off_r0 => self.rstsr0 = self.ack(u8, self.rstsr0, value),
            // CWSF is not a cause flag: it is a plain bit the firmware sets to
            // tell its own next boot the cold-start path already ran.
            rstsr0.off_r2 => self.rstsr2 = @truncate(value),
            rstsr0.off_r3 => self.rstsr3 = @truncate(value),
            else => {},
        }
    }

    /// RSTSRn flags clear on a written zero: "read 1 then write 0". A written
    /// one keeps the bit standing, so a driver that acks the way it would ack
    /// a W1C flag elsewhere on this part clears nothing at all.
    fn ack(self: *Reset, comptime T: type, held: T, value: u32) T {
        const kept = held & @as(T, @truncate(value));
        if (kept != 0) self.bad_acks +%= 1;
        return kept;
    }

    /// The RSTSR1 window. Two blocks because the registers are not adjacent.
    pub fn statusBlock(self: *Reset) periph.Block {
        return .{
            .name = "SYSC-RSTSR1",
            .base = rstsr1.base,
            .size = rstsr1.span,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
        };
    }

    /// The RSTSR0 / RSTSR2 / RSTSR3 window.
    pub fn causeBlock(self: *Reset) periph.Block {
        return .{
            .name = "SYSC-RSTSR0",
            .base = rstsr0.base,
            .size = rstsr0.span,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
        };
    }
};

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *Reset = @ptrCast(@alignCast(context));
    return self.read(address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Reset = @ptrCast(@alignCast(context));
    self.write(address, width, value);
}

/// The cause flags in the words the end-of-run report uses, newest first.
pub fn name(source: Source) []const u8 {
    return switch (source) {
        .watchdog => "WDT",
        .iwdt => "IWDT",
        .software => "SW",
        .lvd1 => "LVD1",
        .lvd2 => "LVD2",
        .lvd4 => "LVD4",
        .lvd5 => "LVD5",
        .deep_standby => "DPS",
    };
}

const reset = @This();

const r0 = reset.rstsr0.base;

const r1 = reset.rstsr1.base;

test "a cold boot reads back a power-on reset and nothing else" {
    var unit = reset.Reset.init();
    try std.testing.expectEqual(@as(u32, reset.cause.porf), unit.read(r0, 1));
    try std.testing.expectEqual(@as(u32, 0), unit.read(r1, 4));
    try std.testing.expect(unit.quiet());
}

test "a watchdog reset clears PORF and latches WDTRF" {
    var unit = reset.Reset.init();
    unit.request(.watchdog);
    try std.testing.expectEqual(@as(u32, 0), unit.read(r0, 1));
    try std.testing.expectEqual(@as(u32, reset.cause.wdtrf), unit.read(r1, 4));
    try std.testing.expect(unit.latched(reset.cause.wdtrf));
    try std.testing.expect(!unit.latched(reset.cause.swrf));
}

test "the request is handed over once, so one underflow is one reboot" {
    var unit = reset.Reset.init();
    unit.request(.watchdog);
    try std.testing.expectEqual(reset.Source.watchdog, unit.takeRequest().?);
    try std.testing.expectEqual(@as(?reset.Source, null), unit.takeRequest());
    // The cause stays latched after the request is taken: that is the whole
    // point of it, the firmware coming back up reads it.
    try std.testing.expect(unit.latched(reset.cause.wdtrf));
    try std.testing.expectEqual(@as(u32, 1), unit.requests);
}

test "a software reset and a watchdog reset can both be latched" {
    var unit = reset.Reset.init();
    unit.setCause(.software);
    unit.setCause(.iwdt);
    try std.testing.expectEqual(
        @as(u32, reset.cause.swrf | reset.cause.iwdtrf),
        unit.read(r1, 4),
    );
}

test "a written zero clears the cause flag" {
    var unit = reset.Reset.init();
    unit.setCause(.watchdog);
    unit.write(r1, 4, 0);
    try std.testing.expectEqual(@as(u32, 0), unit.read(r1, 4));
    try std.testing.expectEqual(@as(u32, 0), unit.bad_acks);
}

test "a written one leaves the flag standing and counts as a bad ack" {
    var unit = reset.Reset.init();
    unit.setCause(.watchdog);
    // The polarity that catches drivers: elsewhere a status flag is cleared
    // by writing a one, and here that keeps the bit.
    unit.write(r1, 4, reset.cause.wdtrf);
    try std.testing.expectEqual(@as(u32, reset.cause.wdtrf), unit.read(r1, 4));
    try std.testing.expectEqual(@as(u32, 1), unit.bad_acks);
}

test "clearing one cause flag leaves the others alone" {
    var unit = reset.Reset.init();
    unit.setCause(.watchdog);
    unit.setCause(.software);
    unit.write(r1, 4, ~reset.cause.wdtrf);
    try std.testing.expect(!unit.latched(reset.cause.wdtrf));
    try std.testing.expect(unit.latched(reset.cause.swrf));
}

test "PORF clears on a written zero the same way" {
    var unit = reset.Reset.init();
    unit.write(r0, 1, 0);
    try std.testing.expectEqual(@as(u32, 0), unit.read(r0, 1));
}

test "a write of one at PORF keeps it and is counted" {
    var unit = reset.Reset.init();
    unit.write(r0, 1, reset.cause.porf);
    try std.testing.expectEqual(@as(u32, reset.cause.porf), unit.read(r0, 1));
    try std.testing.expectEqual(@as(u32, 1), unit.bad_acks);
}

test "a write at a flag that is already clear acks nothing" {
    var unit = reset.Reset.init();
    unit.write(r0, 1, 0);
    unit.write(r0, 1, reset.cause.porf);
    try std.testing.expectEqual(@as(u32, 0), unit.bad_acks);
}

test "CWSF is a plain bit, set by a written one and not a cause flag" {
    var unit = reset.Reset.init();
    unit.write(r0 + reset.rstsr0.off_r2, 1, 0x01);
    try std.testing.expectEqual(@as(u32, 0x01), unit.read(r0 + reset.rstsr0.off_r2, 1));
    unit.write(r0 + reset.rstsr0.off_r3, 1, 0x02);
    try std.testing.expectEqual(@as(u32, 0x02), unit.read(r0 + reset.rstsr0.off_r3, 1));
    try std.testing.expectEqual(@as(u32, 0), unit.bad_acks);
}

test "RSTSR1 answers a byte read at its own offset" {
    var unit = reset.Reset.init();
    unit.setCause(.watchdog);
    try std.testing.expectEqual(@as(u32, reset.cause.wdtrf), unit.read(r1, 1));
    try std.testing.expectEqual(@as(u32, 0), unit.read(r1 + 1, 1));
}

test "an address inside the window but past the three registers reads zero" {
    var unit = reset.Reset.init();
    try std.testing.expectEqual(@as(u32, 0), unit.read(r0 + 0x02, 1));
}

test "the block descriptors claim the two windows and nothing between them" {
    var unit = reset.Reset.init();
    const status = unit.statusBlock();
    const cause_block = unit.causeBlock();
    try std.testing.expect(status.covers(r1));
    try std.testing.expect(!status.covers(r0));
    try std.testing.expect(cause_block.covers(r0));
    try std.testing.expect(cause_block.covers(r0 + reset.rstsr0.off_r3));
    try std.testing.expect(!cause_block.covers(r0 + reset.rstsr0.span));
}

test "a run that only ever booted cold stays out of the report" {
    var unit = reset.Reset.init();
    try std.testing.expect(unit.quiet());
    unit.write(r0, 1, 0);
    try std.testing.expect(unit.quiet());
    unit.setCause(.watchdog);
    try std.testing.expect(!unit.quiet());
}

test "the cause names are the ones the report prints" {
    try std.testing.expectEqualStrings("WDT", reset.name(.watchdog));
    try std.testing.expectEqualStrings("IWDT", reset.name(.iwdt));
    try std.testing.expectEqualStrings("SW", reset.name(.software));
    try std.testing.expectEqualStrings("LVD1", reset.name(.lvd1));
    try std.testing.expectEqualStrings("LVD2", reset.name(.lvd2));
    try std.testing.expectEqualStrings("LVD4", reset.name(.lvd4));
    try std.testing.expectEqualStrings("LVD5", reset.name(.lvd5));
    try std.testing.expectEqualStrings("DPS", reset.name(.deep_standby));
}

test "LVD and deep-standby resets latch RSTSR0 cause bits and clear PORF" {
    var unit = reset.Reset.init();
    unit.request(.lvd1);
    try std.testing.expect(!unit.quiet());
    try std.testing.expect(!unit.latchedRstsr0(reset.cause.porf));
    try std.testing.expect(unit.latchedRstsr0(reset.cause.lvd1rf));
    unit.request(.lvd2);
    unit.request(.lvd4);
    unit.request(.lvd5);
    unit.request(.deep_standby);
    const all = reset.cause.lvd1rf | reset.cause.lvd2rf | reset.cause.lvd4rf |
        reset.cause.lvd5rf | reset.cause.dpsrstf;
    try std.testing.expectEqual(@as(u32, all), unit.read(r0, 1));
    unit.write(r0, 1, ~reset.cause.dpsrstf);
    try std.testing.expect(!unit.latchedRstsr0(reset.cause.dpsrstf));
    try std.testing.expect(unit.latchedRstsr0(reset.cause.lvd1rf));
}

test "narrow W0C write to RSTSR1 clears only the addressed byte lane" {
    var unit = reset.Reset.init();
    unit.rstsr1 = 0x0102_0304;
    unit.write(r1 + 1, 1, 0x00);
    try std.testing.expectEqual(@as(u32, 0x0102_0004), unit.read(r1, 4));
    try std.testing.expectEqual(@as(u32, 0), unit.bad_acks);
    unit.write(r1 + 2, 2, 0x0000);
    try std.testing.expectEqual(@as(u32, 0x0000_0004), unit.read(r1, 4));
    try std.testing.expectEqual(@as(u32, 0), unit.bad_acks);
}

test "narrow read of RSTSR1 masks to the requested access width" {
    var unit = reset.Reset.init();
    unit.rstsr1 = 0x1122_3344;
    try std.testing.expectEqual(@as(u32, 0x44), unit.read(r1, 1));
    try std.testing.expectEqual(@as(u32, 0x33), unit.read(r1 + 1, 1));
    try std.testing.expectEqual(@as(u32, 0x3344), unit.read(r1, 2));
    try std.testing.expectEqual(@as(u32, 0x1122), unit.read(r1 + 2, 2));
    try std.testing.expectEqual(@as(u32, 0x1122_3344), unit.read(r1, 4));
}
