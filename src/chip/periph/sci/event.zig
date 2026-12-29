//! ELC event numbers for SCI_B channels (RA8D2 HUM Table 14.5 & RA8E1 Table 13.4).
//!
//! Console channel defaults preserve the existing corpus event numbers
//! (RA8D2 SCI8: 0x122..0x125; RA8E1 SCI9: 0x163..0x166). All other channels
//! emit their RA8D2 HUM Table 14.5 events (SCI0 = 0x2C4, stride 7).
const Bounded = @import("../../core/bounded.zig").Bounded;

pub const rxi: u16 = 0x122;
pub const txi: u16 = 0x123;
pub const tei: u16 = 0x124;
pub const eri: u16 = 0x125;

/// ELC console channel on FPB-RA8E1 (`R20UT5474EG0100` Table 2 p. 13).
pub const ra8e1_console_channel: usize = 9;

/// ICU event numbers for one SCI channel (`RXI`, `TXI`, `TEI`, `ERI`).
pub const ChannelEvents = struct { rxi: u16, txi: u16, tei: u16, eri: u16 };
pub const ConsoleEvents = struct { rxi: u16, txi: u16, tei: u16 };

/// RA8D2/RA8P1 `SCI8` default console events.
pub const ra8d2_console: ConsoleEvents = .{ .rxi = rxi, .txi = txi, .tei = tei };
/// RA8E1 `SCI9` event numbers (`R01UH1129EJ0110` Table 13.4).
pub const ra8e1_console: ConsoleEvents = .{ .rxi = 0x163, .txi = 0x164, .tei = 0x165 };

/// RA8D2 HUM Table 14.5 SCI0_RXI base (stride 7 per channel: RXI, TXI, TEI, ERI, AED, BFD, AM).
pub const hum_base: u16 = 0x2C4;
pub const hum_stride: u16 = 7;

pub fn forChannel(ch: usize, console_index: usize, console_ev: ConsoleEvents) ChannelEvents {
    if (ch == console_index) {
        return .{ .rxi = console_ev.rxi, .txi = console_ev.txi, .tei = console_ev.tei, .eri = console_ev.tei + 1 };
    }
    const base = hum_base + @as(u16, @intCast(ch)) * hum_stride;
    return .{ .rxi = base, .txi = base + 1, .tei = base + 2, .eri = base + 3 };
}

pub const Due = Bounded(u16, 40);

pub fn collect(sci: anytype, ccr0: anytype) Due {
    var due = Due{};
    for (&sci.channels, 0..) |*channel, idx| {
        collectChannel(&due, channel, forChannel(idx, sci.console_index, sci.console_events), ccr0);
    }
    return due;
}

fn collectChannel(due: *Due, channel: anytype, ev: ChannelEvents, ccr0: anytype) void {
    if (channel.enabled(ccr0.te)) {
        if (channel.enabled(ccr0.tie)) due.appendAssumeCapacity(ev.txi);
        if (channel.enabled(ccr0.teie)) due.appendAssumeCapacity(ev.tei);
    }
    if (channel.enabled(ccr0.rie)) {
        if (channel.readable()) due.appendAssumeCapacity(ev.rxi);
        if (channel.errors.flags() != 0) due.appendAssumeCapacity(ev.eri);
    }
}
