//! RA4T1 Event Link Controller (`ELC = 0x4008_2000`, R01UH0999EJ0140 Ch. 17; RA8EMU-1600).
//!
//! Layout (`R_ELC_Type`):
//! - `ELCR` (`+0x00`, 8b): `ELCON` bit 7 global enable.
//! - `ELSEGR0..1` (`+0x02`, stride 2, 8b): `WI` b7, `WE` b6, `SEG` b0 software event generators.
//! - `ELSR0..22` (`+0x10`, stride 4, 16b): 9-bit `ELS[8:0]` peripheral event link slots.
//! - `ELCSARA/B/C` (`+0x74/+0x78/+0x7C`, 16b): security attribution registers.
const std = @import("std");

const chip = @import("../../../root.zig");
const ra4_events = @import("events.zig");

const registry = chip.periph.registry;

pub const win_base: u32 = 0x4008_2000;
pub const win_size: u32 = 0x100;
pub const elsr_count: usize = 23;

pub const ofs = struct {
    pub const elcr: u32 = 0x00;
    pub const elsegr0: u32 = 0x02;
    pub const elsegr1: u32 = 0x04;
    pub const elsr0: u32 = 0x10;
    pub const elcsara: u32 = 0x74;
    pub const elcsarb: u32 = 0x78;
    pub const elcsarc: u32 = 0x7C;
};

/// RA4T1 ELC peripheral slot indices (HUM Table 17.3 / `R_ELC_ELSR_Type ELSR[23]`).
pub const slot = struct {
    pub const gpt_a: usize = 0;
    pub const gpt_b: usize = 1;
    pub const gpt_c: usize = 2;
    pub const gpt_d: usize = 3;
    pub const gpt_e: usize = 4;
    pub const gpt_f: usize = 5;
    pub const gpt_g: usize = 6;
    pub const gpt_h: usize = 7;
    pub const adc0_a: usize = 8;
    pub const adc0_b: usize = 9;
    pub const dac0: usize = 12;
    pub const ioport1: usize = 14;
    pub const ioport2: usize = 15;
    pub const ioport3: usize = 16;
    pub const ioport4: usize = 17;
    pub const poeg0: usize = 18;
    pub const poeg1: usize = 19;
    pub const poeg2: usize = 20;
    pub const poeg3: usize = 21;
};

pub const Elc = struct {
    elcr: u8 = 0,
    elsegr: [2]u8 = .{ 0x80, 0x80 },
    elsr: [elsr_count]u16 = @splat(0),
    elcsar: [3]u16 = .{ 0xFFFF, 0xFFFF, 0xFFFF },
    conducted: u64 = 0,
    sw_triggers: u64 = 0,
    due: ra4_events.Due = .{},

    pub fn init() Elc {
        return .{};
    }

    pub fn block(self: *Elc) registry.Block {
        return .{
            .name = "RA4T1 ELC",
            .base = win_base,
            .size = win_size,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
            .peekFn = readThunk,
        };
    }

    pub fn enabled(self: *const Elc) bool {
        return (self.elcr & 0x80) != 0;
    }

    pub fn takeEvents(self: *Elc) ra4_events.Due {
        return self.due.take();
    }

    /// Return a bitmask of `ELSR[0..22]` slots linked to `event_no` when `ELCR.ELCON == 1`.
    pub fn conduct(self: *Elc, event_no: u16) u32 {
        if (!self.enabled() or event_no == 0 or event_no > 0x1FF) return 0;
        var mask: u32 = 0;
        for (self.elsr, 0..) |entry, idx| {
            if ((entry & 0x01FF) == event_no) {
                mask |= @as(u32, 1) << @intCast(idx);
                self.conducted +|= 1;
            }
        }
        return mask;
    }

    fn readThunk(ctx: *anyopaque, address: u32, width: u3) u32 {
        const self: *const Elc = @ptrCast(@alignCast(ctx));
        return self.read(address, width);
    }

    fn writeThunk(ctx: *anyopaque, address: u32, width: u3, value: u32) void {
        const self: *Elc = @ptrCast(@alignCast(ctx));
        self.write(address, width, value);
    }

    pub fn read(self: *const Elc, address: u32, width: u3) u32 {
        if (width == 0 or address < win_base or address - win_base >= win_size) return 0;
        const off = address - win_base;
        if (off >= ofs.elsr0 and off < ofs.elsr0 + elsr_count * 4) {
            const idx = (off - ofs.elsr0) / 4;
            const lane = off & 3;
            if (lane >= 2) return 0;
            const val = self.elsr[idx] >> @intCast(lane * 8);
            return if (width == 1) val & 0xFF else val & 0xFFFF;
        }
        const val: u32 = switch (off) {
            ofs.elcr => self.elcr,
            ofs.elsegr0 => self.elsegr[0] | 0x80,
            ofs.elsegr1 => self.elsegr[1] | 0x80,
            ofs.elcsara => self.elcsar[0],
            ofs.elcsarb => self.elcsar[1],
            ofs.elcsarc => self.elcsar[2],
            else => 0,
        };
        return if (width == 1) val & 0xFF else val & 0xFFFF;
    }

    pub fn write(self: *Elc, address: u32, width: u3, value: u32) void {
        if (width == 0 or address < win_base or address - win_base >= win_size) return;
        const off = address - win_base;
        if (off >= ofs.elsr0 and off < ofs.elsr0 + elsr_count * 4) {
            self.writeElsr(off, width, value);
            return;
        }
        switch (off) {
            ofs.elcr => self.elcr = @as(u8, @truncate(value)) & 0x80,
            ofs.elsegr0 => self.writeElsegr(0, @truncate(value)),
            ofs.elsegr1 => self.writeElsegr(1, @truncate(value)),
            ofs.elcsara => self.elcsar[0] = @truncate(value),
            ofs.elcsarb => self.elcsar[1] = @truncate(value),
            ofs.elcsarc => self.elcsar[2] = @truncate(value),
            else => {},
        }
    }

    fn writeElsr(self: *Elc, off: u32, width: u3, value: u32) void {
        const idx = (off - ofs.elsr0) / 4;
        const lane = off & 3;
        if (lane >= 2) return;
        if (width == 1) {
            const shift: u4 = @intCast(lane * 8);
            const m: u16 = @as(u16, 0xFF) << shift;
            self.elsr[idx] = ((self.elsr[idx] & ~m) | (@as(u16, @truncate(value & 0xFF)) << shift)) & 0x01FF;
            return;
        }
        self.elsr[idx] = @truncate(value & 0x01FF);
    }

    fn writeElsegr(self: *Elc, idx: u1, byte: u8) void {
        // WI (bit 7) must be 0 to update WE (bit 6); SEG (bit 0) fires when WE was already 1.
        const prev_we = (self.elsegr[idx] & 0x40) != 0;
        if ((byte & 0x80) == 0) {
            self.elsegr[idx] = (byte & 0x40) | 0x80;
        }
        if (prev_we and (byte & 0x01) != 0) {
            self.sw_triggers +|= 1;
            const ev = if (idx == 0) ra4_events.id.elc_sw_event_0 else ra4_events.id.elc_sw_event_1;
            self.due.push(ev);
        }
    }
};

test "RA4T1 ELC ELSEGR0 three-step sequence raises software event and ELSR conducts when ELCON=1" {
    var elc = Elc.init();
    elc.write(win_base + ofs.elsr0 + slot.adc0_a * 4, 2, ra4_events.id.elc_sw_event_0);
    try std.testing.expectEqual(@as(u32, 0), elc.conduct(ra4_events.id.elc_sw_event_0));

    elc.write(win_base + ofs.elcr, 1, 0x80);
    elc.write(win_base + ofs.elsegr0, 1, 0x40); // WI=0, WE=1
    elc.write(win_base + ofs.elsegr0, 1, 0x41); // SEG=1
    const due = elc.takeEvents();
    try std.testing.expectEqualSlices(u16, &.{ra4_events.id.elc_sw_event_0}, due.slice());
    try std.testing.expectEqual(@as(u32, 1 << slot.adc0_a), elc.conduct(ra4_events.id.elc_sw_event_0));
}
