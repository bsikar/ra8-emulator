//! OSCSF oscillation stabilization flags and oscillator stop controls (PRCR.PRC0).
//!
//!   PLLCR  (+0x02A, 8b) PLLSTP   b0  (1 = stopped, 0 = running)
//!   MOSCCR (+0x032, 8b) MOSTP    b0  (1 = stopped, 0 = running)
//!   HOCOCR (+0x036, 8b) HCSTP    b0  (1 = stopped, 0 = running)
//!   OSCSF  (+0x03C, 8b) HOCOSF b0, MOSCSF b3, PLL1SF b5, PLL2SF b6 (RO, HUM Ch 9.2.21)
//!   PLL2CR (+0x04A, 8b) PLL2STP  b0  (1 = stopped, 0 = running)
//!
//! OSCSF flags track each stop bit immediately (no stabilization delay): HOCO
//! resets running; MOSC, PLL1, and PLL2 reset stopped. All four control
//! registers are gated by PRCR.PRC0 (HUM Ch 13.1 Table 13.1); locked writes are
//! silently dropped and counted. Reads are never gated.

const std = @import("std");

const periph = @import("registry.zig");
const prcr = @import("prcr.zig");

const chip_root = @import("../root.zig");

/// Window geometry: SYSC base 0x4001_E000, PLLCR (+0x02A) through PLL2CR
/// (+0x04A) inclusive.
pub const win_base: u32 = 0x4001_E02A;
pub const win_span: u32 = 0x21;

/// Register offsets from `win_base`.
pub const regs = struct {
    pub const pllcr: u32 = 0x00;
    pub const mosccr: u32 = 0x08;
    pub const hococr: u32 = 0x0C;
    pub const hococr2: u32 = 0x0D;
    pub const oscsf: u32 = 0x12;
    pub const pll2cr: u32 = 0x20;
};

/// Each control register carries its stop bit at bit 0.
pub const stop: u8 = 0x01;

/// The OSCSF bits, from the ra8_oscsf_bit_t enum.
pub const flag = struct {
    pub const hocosf: u8 = 1 << 0;
    pub const moscsf: u8 = 1 << 3;
    pub const pll1sf: u8 = 1 << 5;
    pub const pll2sf: u8 = 1 << 6;
};

/// One clock source: the control register that stops it and the flag it raises.
const Source = struct { control: u32, raises: u8 };

const sources = [_]Source{
    .{ .control = regs.hococr, .raises = flag.hocosf },
    .{ .control = regs.mosccr, .raises = flag.moscsf },
    .{ .control = regs.pllcr, .raises = flag.pll1sf },
    .{ .control = regs.pll2cr, .raises = flag.pll2sf },
};

/// The PRCR group that has to be open for a store to land: PRC0, the clock
/// generation circuit (ra8_prcr_grp0_cgc).
pub const guard: u16 = prcr.group.cgc;

/// The stop bits and the counters behind the end-of-run line.
pub const Oscillators = struct {
    /// The board's live protection model, not a copy of it.
    protection: *const prcr.Prcr,
    shadow: [win_span]u8,
    starts: u32 = 0,
    stops: u32 = 0,
    readonly_writes: u32 = 0,
    dropped_locked: u32 = 0,

    pub fn init(protection: *const prcr.Prcr) Oscillators {
        var self = Oscillators{
            .protection = protection,
            .shadow = @as([win_span]u8, @splat(0)),
        };
        // HOCO running, the other three stopped. See the header.
        self.shadow[regs.mosccr] = stop;
        self.shadow[regs.pllcr] = stop;
        self.shadow[regs.pll2cr] = stop;
        return self;
    }

    /// RA8E1 reset defaults (R01UH1129EJ0110 section 8.2): HOCO stopped with blank
    /// OFS1.HOCOFRQ0 selecting 48 MHz (`HOCOCR2 = 0x07`).
    pub fn resetRa8e1(self: *Oscillators) void {
        self.shadow[regs.hococr] = stop;
        self.shadow[regs.hococr2] = 0x07;
    }

    /// HOCO frequency decoded from `HOCOCR2[2:0]` (`R01UH1129EJ0110` section 8.2).
    pub fn hocoHz(self: *const Oscillators) ?u64 {
        return switch (self.shadow[regs.hococr2] & 0x07) {
            0 => 16_000_000,
            1 => 18_000_000,
            2 => 20_000_000,
            4 => 32_000_000,
            7 => 48_000_000,
            else => null,
        };
    }

    /// Untouched units stay out of the end-of-run report.
    pub fn quiet(self: *const Oscillators) bool {
        return self.starts == 0 and self.stops == 0 and
            self.readonly_writes == 0 and self.dropped_locked == 0;
    }

    /// OSCSF, computed from the stop bits rather than stored.
    pub fn flags(self: *const Oscillators) u8 {
        var out: u8 = 0;
        for (sources) |source| {
            if (self.shadow[source.control] & stop == 0) out |= source.raises;
        }
        return out;
    }

    /// Whether the source that `raises` this flag is running right now.
    pub fn running(self: *const Oscillators, raises: u8) bool {
        return self.flags() & raises != 0;
    }

    fn byteAt(self: *const Oscillators, offset: u32) u8 {
        if (offset == regs.oscsf) return self.flags();
        return if (offset < win_span) self.shadow[offset] else 0;
    }

    pub fn read(self: *Oscillators, address: u32, width: u3) u32 {
        const offset = address -% win_base;
        if (offset >= win_span) return 0;
        const span: u32 = @min(@as(u32, width), 4);
        var out: u32 = 0;
        var lane: u32 = 0;
        while (lane < span and offset + lane < win_span) : (lane += 1) {
            out |= @as(u32, self.byteAt(offset + lane)) << @intCast(lane * 8);
        }
        return out;
    }

    pub fn write(self: *Oscillators, address: u32, width: u3, value: u32) void {
        const offset = address -% win_base;
        if (offset >= win_span) return;
        // PRC0 shut means the hardware discards the store without a fault and
        // without a status bit. Counting it is the only way the run can say so.
        if (!self.protection.unlocked(guard)) {
            self.dropped_locked +%= 1;
            return;
        }
        const span: u32 = @min(@as(u32, width), 4);
        var lane: u32 = 0;
        while (lane < span and offset + lane < win_span) : (lane += 1) {
            const at = offset + lane;
            const byte: u8 = @truncate(value >> @intCast(lane * 8));
            // OSCSF is read-only: hardware owns every bit of it.
            if (at == regs.oscsf) {
                self.readonly_writes +%= 1;
                continue;
            }
            self.note(at, byte);
            self.shadow[at] = byte;
        }
    }

    /// Count a stop bit that actually moved, so the report can say how many
    /// sources this run started and stopped.
    fn note(self: *Oscillators, offset: u32, byte: u8) void {
        for (sources) |source| {
            if (source.control != offset) continue;
            const was_stopped = self.shadow[offset] & stop != 0;
            const now_stopped = byte & stop != 0;
            if (was_stopped and !now_stopped) self.starts +%= 1;
            if (!was_stopped and now_stopped) self.stops +%= 1;
        }
    }

    pub fn block(self: *Oscillators) periph.Block {
        return .{
            .name = "SYSC-OSC",
            .base = win_base,
            .size = win_span,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
        };
    }
};

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *Oscillators = @ptrCast(@alignCast(context));
    return self.read(address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Oscillators = @ptrCast(@alignCast(context));
    self.write(address, width, value);
}

const test_oscsf = @This();

const test_prcr = chip_root.periph.prcr;

const test_base = test_oscsf.win_base;

/// A protection model with PRC0 already open, the state a driver reaches
/// through RA8_PROTECTED_WRITE before it touches any of these.
fn test_unlocked() test_prcr.Prcr {
    var t_guard = test_prcr.Prcr.init();
    t_guard.write(test_prcr.win_base, 2, test_prcr.key.value | test_prcr.group.cgc);
    return t_guard;
}

test "HOCO comes up running and the other three come up stopped" {
    var t_guard = test_unlocked();
    var osc = test_oscsf.Oscillators.init(&t_guard);
    const flags = osc.flags();
    try std.testing.expect(flags & test_oscsf.flag.hocosf != 0);
    try std.testing.expect(flags & test_oscsf.flag.moscsf == 0);
    try std.testing.expect(flags & test_oscsf.flag.pll1sf == 0);
    try std.testing.expect(flags & test_oscsf.flag.pll2sf == 0);
}

test "clearing MOSTP raises MOSCSF and setting it drops the flag again" {
    var t_guard = test_unlocked();
    var osc = test_oscsf.Oscillators.init(&t_guard);
    osc.write(test_base + test_oscsf.regs.mosccr, 1, 0x00);
    try std.testing.expect(osc.running(test_oscsf.flag.moscsf));
    osc.write(test_base + test_oscsf.regs.mosccr, 1, 0x01);
    try std.testing.expect(!osc.running(test_oscsf.flag.moscsf));
}

test "stopping PLL1 drops PLL1SF, which is what the driver waits on" {
    var t_guard = test_unlocked();
    var osc = test_oscsf.Oscillators.init(&t_guard);
    osc.write(test_base + test_oscsf.regs.pllcr, 1, 0x00);
    try std.testing.expect(osc.running(test_oscsf.flag.pll1sf));
    // internal_stop_pll1 writes PLLCR = stop outright, then waits for clear.
    osc.write(test_base + test_oscsf.regs.pllcr, 1, 0x01);
    try std.testing.expectEqual(@as(u32, 0), osc.read(test_base + test_oscsf.regs.oscsf, 1) & test_oscsf.flag.pll1sf);
}

test "PLL2SF reads clear until PLL2 is actually started" {
    var t_guard = test_unlocked();
    var osc = test_oscsf.Oscillators.init(&t_guard);
    // ra8_hal/cgc_usb.zig line 271 tests this once to decide whether to start PLL2.
    try std.testing.expect(!osc.running(test_oscsf.flag.pll2sf));
    osc.write(test_base + test_oscsf.regs.pll2cr, 1, 0x00);
    try std.testing.expect(osc.running(test_oscsf.flag.pll2sf));
}

test "OSCSF reads the same value twice, unlike the alternating fallback" {
    var t_guard = test_unlocked();
    var osc = test_oscsf.Oscillators.init(&t_guard);
    osc.write(test_base + test_oscsf.regs.mosccr, 1, 0x00);
    const first = osc.read(test_base + test_oscsf.regs.oscsf, 1);
    const second = osc.read(test_base + test_oscsf.regs.oscsf, 1);
    try std.testing.expectEqual(first, second);
    try std.testing.expectEqual(@as(u32, test_oscsf.flag.hocosf | test_oscsf.flag.moscsf), first);
}

test "OSCSF is read-only and a store to it is counted, not kept" {
    var t_guard = test_unlocked();
    var osc = test_oscsf.Oscillators.init(&t_guard);
    const before = osc.read(test_base + test_oscsf.regs.oscsf, 1);
    osc.write(test_base + test_oscsf.regs.oscsf, 1, 0xFF);
    try std.testing.expectEqual(before, osc.read(test_base + test_oscsf.regs.oscsf, 1));
    try std.testing.expectEqual(@as(u32, 1), osc.readonly_writes);
}

test "a read-modify-write of HOCOCR keeps the bits above HCSTP" {
    var t_guard = test_unlocked();
    var osc = test_oscsf.Oscillators.init(&t_guard);
    osc.write(test_base + test_oscsf.regs.hococr, 1, 0xF1);
    try std.testing.expect(!osc.running(test_oscsf.flag.hocosf));
    // ra8_cgc_use_hoco clears HCSTP out of whatever it read back.
    const held = osc.read(test_base + test_oscsf.regs.hococr, 1);
    osc.write(test_base + test_oscsf.regs.hococr, 1, held & ~@as(u32, test_oscsf.stop));
    try std.testing.expect(osc.running(test_oscsf.flag.hocosf));
    try std.testing.expectEqual(@as(u32, 0xF0), osc.read(test_base + test_oscsf.regs.hococr, 1));
}

test "starts and stops count only a stop bit that moved" {
    var t_guard = test_unlocked();
    var osc = test_oscsf.Oscillators.init(&t_guard);
    osc.write(test_base + test_oscsf.regs.mosccr, 1, 0x00);
    osc.write(test_base + test_oscsf.regs.mosccr, 1, 0x00);
    try std.testing.expectEqual(@as(u32, 1), osc.starts);
    try std.testing.expectEqual(@as(u32, 0), osc.stops);
    osc.write(test_base + test_oscsf.regs.mosccr, 1, 0x01);
    try std.testing.expectEqual(@as(u32, 1), osc.stops);
}

test "an untouched unit stays out of the report" {
    var t_guard = test_unlocked();
    var osc = test_oscsf.Oscillators.init(&t_guard);
    try std.testing.expect(osc.quiet());
    _ = osc.read(test_base + test_oscsf.regs.oscsf, 1);
    try std.testing.expect(osc.quiet());
    osc.write(test_base + test_oscsf.regs.pllcr, 1, 0x00);
    try std.testing.expect(!osc.quiet());
}

test "the neighbours in the window are retained as written" {
    var t_guard = test_unlocked();
    var osc = test_oscsf.Oscillators.init(&t_guard);
    // The multiplier and divider registers are stored, not interpreted.
    osc.write(test_base + 0x06, 1, 0x5A);
    try std.testing.expectEqual(@as(u32, 0x5A), osc.read(test_base + 0x06, 1));
    try std.testing.expectEqual(@as(u32, 0), osc.readonly_writes);
}

test "a word load spanning OSCSF still reports the computed flags" {
    var t_guard = test_unlocked();
    var osc = test_oscsf.Oscillators.init(&t_guard);
    osc.write(test_base + test_oscsf.regs.mosccr, 1, 0x00);
    const word = osc.read(test_base + test_oscsf.regs.oscsf, 4);
    try std.testing.expectEqual(
        @as(u32, test_oscsf.flag.hocosf | test_oscsf.flag.moscsf),
        word & 0xFF,
    );
}

test "a store with PRC0 locked is discarded, so the oscillator never starts" {
    var t_guard = test_prcr.Prcr.init();
    var osc = test_oscsf.Oscillators.init(&t_guard);
    osc.write(test_base + test_oscsf.regs.mosccr, 1, 0x00);
    try std.testing.expect(!osc.running(test_oscsf.flag.moscsf));
    try std.testing.expectEqual(@as(u32, 1), osc.dropped_locked);
    try std.testing.expectEqual(@as(u32, 0), osc.starts);
    try std.testing.expect(!osc.quiet());
}

test "PRC0 locked drops the HOCOCR store ra8_cgc_use_hoco leaves unwrapped" {
    var t_guard = test_prcr.Prcr.init();
    var osc = test_oscsf.Oscillators.init(&t_guard);
    // Clearing HCSTP without PRC0 unlocked must be dropped.
    osc.write(test_base + test_oscsf.regs.hococr, 1, 0x01);
    try std.testing.expect(osc.running(test_oscsf.flag.hocosf));
    try std.testing.expectEqual(@as(u32, 1), osc.dropped_locked);
}

test "reads are never gated, so a locked run can still poll OSCSF" {
    var t_guard = test_prcr.Prcr.init();
    var osc = test_oscsf.Oscillators.init(&t_guard);
    try std.testing.expectEqual(
        @as(u32, test_oscsf.flag.hocosf),
        osc.read(test_base + test_oscsf.regs.oscsf, 1),
    );
    try std.testing.expectEqual(@as(u32, 0), osc.dropped_locked);
}

test "opening PRC0 lets the same store through that was just dropped" {
    var t_guard = test_prcr.Prcr.init();
    var osc = test_oscsf.Oscillators.init(&t_guard);
    osc.write(test_base + test_oscsf.regs.pll2cr, 1, 0x00);
    try std.testing.expect(!osc.running(test_oscsf.flag.pll2sf));
    t_guard.write(test_prcr.win_base, 2, test_prcr.key.value | test_prcr.group.cgc);
    osc.write(test_base + test_oscsf.regs.pll2cr, 1, 0x00);
    try std.testing.expect(osc.running(test_oscsf.flag.pll2sf));
    try std.testing.expectEqual(@as(u32, 1), osc.dropped_locked);
}

test "RA8E1 reset stops HOCO at 48 MHz via HOCOCR2 and derives HOCO rate" {
    var t_guard = test_unlocked();
    var osc = test_oscsf.Oscillators.init(&t_guard);
    osc.resetRa8e1();
    try std.testing.expect(!osc.running(test_oscsf.flag.hocosf));
    try std.testing.expectEqual(@as(u32, 0x07), osc.read(test_base + test_oscsf.regs.hococr2, 1));
    try std.testing.expectEqual(@as(?u64, 48_000_000), osc.hocoHz());
    osc.write(test_base + test_oscsf.regs.hococr, 1, 0x00);
    try std.testing.expect(osc.running(test_oscsf.flag.hocosf));
}

test "out-of-window and oversized-width OSCSF accesses do not panic or count locked drops" {
    const locked = test_prcr.Prcr.init();
    var osc = test_oscsf.Oscillators.init(&locked);
    try std.testing.expectEqual(@as(u32, 0), osc.read(test_base - 1, 4));
    osc.write(test_base - 1, 4, 0);
    try std.testing.expect(osc.quiet());
    const open = test_unlocked();
    var osc_open = test_oscsf.Oscillators.init(&open);
    osc_open.write(test_base + test_oscsf.regs.mosccr, 7, 0);
    try std.testing.expectEqual(@as(u32, 0), osc_open.read(test_base + test_oscsf.regs.mosccr, 7) & 0xFF);
}
