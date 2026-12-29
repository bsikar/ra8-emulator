//! RA4T1 ELC/ICU event IDs (`R01UH0999EJ0140` Table 12.4 / FSP `ra4t1/bsp_elc.h`)
//! and bounded event queue for RA4T1 peripherals.
const std = @import("std");

pub const max_due: usize = 64;

pub const Due = struct {
    items: [max_due]u16 = @splat(0),
    len: usize = 0,
    dropped: u32 = 0,

    pub fn push(self: *Due, event: u16) void {
        if (event == 0) return;
        if (self.len < self.items.len) {
            self.items[self.len] = event;
            self.len += 1;
            return;
        }
        self.dropped +|= 1;
    }

    pub fn slice(self: *const Due) []const u16 {
        return self.items[0..self.len];
    }

    pub fn take(self: *Due) Due {
        const out = self.*;
        self.len = 0;
        return out;
    }
};

pub const id = struct {
    pub const icu_irq0: u16 = 0x001;
    pub const dmac0_int: u16 = 0x020;
    pub const dtc_complete: u16 = 0x029;
    pub const dma_transerr: u16 = 0x02B;
    pub const fcu_fiferr: u16 = 0x030;
    pub const fcu_frdyi: u16 = 0x031;
    pub const lvd_lvd1: u16 = 0x038;
    pub const lvd_lvd2: u16 = 0x039;
    pub const agt0_int: u16 = 0x040;
    pub const agt0_compare_a: u16 = 0x041;
    pub const agt0_compare_b: u16 = 0x042;
    pub const agt1_int: u16 = 0x043;
    pub const agt1_compare_a: u16 = 0x044;
    pub const agt1_compare_b: u16 = 0x045;
    pub const iwdt_underflow: u16 = 0x052;
    pub const wdt_underflow: u16 = 0x053;
    pub const can_rxf: u16 = 0x059;
    pub const can_glerr: u16 = 0x05A;
    pub const can0_tx: u16 = 0x063;
    pub const acmphs0_int: u16 = 0x08E;
    pub const cac_freq_err: u16 = 0x09E;
    pub const cac_meas_end: u16 = 0x09F;
    pub const cac_overflow: u16 = 0x0A0;
    pub const ioport_event_1: u16 = 0x0B1;
    pub const elc_sw_event_0: u16 = 0x0B5;
    pub const elc_sw_event_1: u16 = 0x0B6;
    pub const poeg0_event: u16 = 0x0B7;
    pub const gpt0_cc_a: u16 = 0x0C0;
    pub const gpt0_cc_b: u16 = 0x0C1;
    pub const gpt0_ovf: u16 = 0x0C6;
    pub const gpt0_udf: u16 = 0x0C7;
    pub const gpt0_ad_trig_a: u16 = 0x0C9;
    pub const gpt0_ad_trig_b: u16 = 0x0CA;
    pub const adc0_scan_end: u16 = 0x160;
    pub const adc0_scan_end_b: u16 = 0x161;
    pub const adc0_window_a: u16 = 0x162;
    pub const adc0_window_b: u16 = 0x163;
    pub const adc0_compare_match: u16 = 0x164;
    pub const adc0_compare_mismatch: u16 = 0x165;
    pub const sci0_rxi: u16 = 0x180;
    pub const sci0_txi: u16 = 0x181;
    pub const sci0_tei: u16 = 0x182;
    pub const sci0_eri: u16 = 0x183;
    pub const sci9_rxi: u16 = 0x1B6;
    pub const sci9_txi: u16 = 0x1B7;
    pub const sci9_tei: u16 = 0x1B8;
    pub const sci9_eri: u16 = 0x1B9;
    pub const spi0_rxi: u16 = 0x1C4;
    pub const spi0_txi: u16 = 0x1C5;
    pub const spi0_idle: u16 = 0x1C6;
    pub const spi0_eri: u16 = 0x1C7;
    pub const spi0_tei: u16 = 0x1C8;
    pub const spi1_rxi: u16 = 0x1C9;
    pub const spi1_txi: u16 = 0x1CA;
    pub const spi1_idle: u16 = 0x1CB;
    pub const spi1_eri: u16 = 0x1CC;
    pub const spi1_tei: u16 = 0x1CD;
    pub const doc_int: u16 = 0x1DB;
    pub const i3c0_rx: u16 = 0x1DF;
    pub const i3c0_tx: u16 = 0x1E0;
    pub const i3c0_tend: u16 = 0x1E6;
};

pub fn gptEvent(channel: usize, offset: u16) u16 {
    return @intCast(id.gpt0_cc_a + channel * 11 + offset);
}

pub fn agtEvent(channel: usize, offset: u16) u16 {
    return @intCast(id.agt0_int + channel * 3 + offset);
}

/// Translate RA8 DMAC0 event IDs (`0x011..0x018` or `0x0E0..0x0E7`) to RA4T1 `0x020..0x027`.
pub fn translateDmac(ra8_event: u16) u16 {
    if (ra8_event >= 0x0E0 and ra8_event <= 0x0E7) return id.dmac0_int + (ra8_event - 0x0E0);
    if (ra8_event >= 0x011 and ra8_event <= 0x018) return id.dmac0_int + (ra8_event - 0x011);
    return id.dmac0_int;
}

test "Due queues up to 64 events, ignores zero, and tracks drops on overflow" {
    var q: Due = .{};
    q.push(0);
    try std.testing.expectEqual(@as(usize, 0), q.len);
    for (0..max_due) |i| {
        q.push(@intCast(i + 1));
    }
    try std.testing.expectEqual(max_due, q.len);
    try std.testing.expectEqual(@as(u32, 0), q.dropped);
    q.push(0x1B7);
    try std.testing.expectEqual(@as(u32, 1), q.dropped);
    const taken = q.take();
    try std.testing.expectEqual(max_due, taken.slice().len);
    try std.testing.expectEqual(@as(usize, 0), q.len);
}

test "GPT and AGT event helpers match RA4T1 bsp_elc.h table" {
    try std.testing.expectEqual(@as(u16, 0x0C6), gptEvent(0, 6));
    try std.testing.expectEqual(@as(u16, 0x0FD), gptEvent(5, 6));
    try std.testing.expectEqual(@as(u16, 0x0C0), gptEvent(0, 0));
    try std.testing.expectEqual(@as(u16, 0x0C1), gptEvent(0, 1));
    try std.testing.expectEqual(@as(u16, 0x040), agtEvent(0, 0));
    try std.testing.expectEqual(@as(u16, 0x041), agtEvent(0, 1));
    try std.testing.expectEqual(@as(u16, 0x045), agtEvent(1, 2));
}
