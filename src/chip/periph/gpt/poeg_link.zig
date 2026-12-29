//! GPT <-> POEG output-disable and ELC start/stop/clear helpers (RA8EMU-1588, RA8EMU-1590).
//!
//! Reads `GTIOR` (+0x34), `GTINTAD` (+0x38), and `GTSSR`/`GTPSR`/`GTCSR` (+0x10/+0x14/+0x18)
//! directly from each channel's shadow bytes so `window.zig`'s GTWP-protected set remains
//! untouched while POEG output disable and ELC links take effect immediately.
//!
//! Register layouts from RA8D2 HUM Ch 22:
//!   GTSSR (+0x10): bits 16..23 = SSELCA..SSELCH (ELC start)
//!   GTPSR (+0x14): bits 16..23 = PSELCA..PSELCH (ELC stop)
//!   GTCSR (+0x18): bits 16..23 = CSELCA..CSELCH (ELC clear)
//!   GTIOR (+0x34): OADF[10:9], OBDF[26:25] (0=none, 1=Hi-Z, 2=low, 3=high)
//!   GTINTAD (+0x38): GRP[25:24] selects POEG group 0..3 (A..D)
//!   GTST (+0x3C): ODF bit 24 reflects selected POEG group's shutoff status

const std = @import("std");

const ch = @import("channel.zig");

/// Channel-local register offsets read out of shadow storage.
pub const off = struct {
    pub const gtssr: u32 = 0x10;
    pub const gtpsr: u32 = 0x14;
    pub const gtcsr: u32 = 0x18;
    pub const gtior: u32 = 0x34;
    pub const gtintad: u32 = 0x38;
};

/// Bitfields for POEG output-disable and ELC trigger selection (HUM Ch 22.2.5-7, 22.2.14-16).
pub const field = struct {
    pub const oae: u32 = 0x0000_0100;
    pub const oadf_shift: u5 = 9;
    pub const obe: u32 = 0x0100_0000;
    pub const obdf_shift: u5 = 25;
    pub const grp_shift: u5 = 24;
    pub const gtst_odf: u32 = 0x0100_0000;
    pub const elc_shift: u5 = 16;
};

/// GTIOR.OADF / GTIOR.OBDF output-disable mode (HUM Ch 22.2.14).
pub const DisableMode = enum(u2) {
    none = 0,
    hi_z = 1,
    low = 2,
    high = 3,
};

/// Live POEG output-disable state evaluated for one GPT channel.
pub const OutputState = struct {
    poeg_group: u2 = 0,
    group_disabled: bool = false,
    disable_mode_a: DisableMode = .none,
    disable_mode_b: DisableMode = .none,

    pub fn pinADisabled(self: OutputState) bool {
        return self.group_disabled and self.disable_mode_a != .none;
    }

    pub fn pinBDisabled(self: OutputState) bool {
        return self.group_disabled and self.disable_mode_b != .none;
    }

    /// True whenever the channel's POEG group is actively asserting shutoff.
    pub fn outputDisabled(self: OutputState) bool {
        return self.group_disabled;
    }
};

pub fn shadowWord(shadow: *const [ch.stride]u8, offset: u32) u32 {
    if (offset + 4 > ch.stride) return 0;
    return std.mem.readInt(u32, shadow[offset..][0..4], .little);
}

pub fn groupOf(gtintad: u32) u2 {
    return @truncate((gtintad >> field.grp_shift) & 0x3);
}

pub fn modeA(gtior: u32) DisableMode {
    return @fromBackingInt(@intCast(@as(u2, @truncate((gtior >> field.oadf_shift) & 0x3))));
}

pub fn modeB(gtior: u32) DisableMode {
    return @fromBackingInt(@intCast(@as(u2, @truncate((gtior >> field.obdf_shift) & 0x3))));
}

/// Evaluate POEG shutoff state for one channel against `poeg_mask` (bits 0..3 = groups A..D).
pub fn evaluate(shadow: *const [ch.stride]u8, poeg_mask: u4) OutputState {
    const gtior = shadowWord(shadow, off.gtior);
    const gtintad = shadowWord(shadow, off.gtintad);
    const group = groupOf(gtintad);
    const active = (poeg_mask & (@as(u4, 1) << group)) != 0;
    return .{
        .poeg_group = group,
        .group_disabled = active,
        .disable_mode_a = if (active) modeA(gtior) else .none,
        .disable_mode_b = if (active) modeB(gtior) else .none,
    };
}

/// Apply one ELC GPT event (`0..7` = `ELC_GPTA..ELC_GPTH`) to `chan` per GTSSR/GTPSR/GTCSR.
/// Returns true if any start, stop, or clear action was performed.
pub fn applyElc(chan: *ch.Channel, elc_slot: u3) bool {
    const bit = @as(u32, 1) << (@as(u5, field.elc_shift) + elc_slot);
    var acted = false;
    if (shadowWord(&chan.shadow, off.gtssr) & bit != 0) {
        chan.cr |= ch.control.cst;
        acted = true;
    }
    if (shadowWord(&chan.shadow, off.gtpsr) & bit != 0) {
        chan.cr &= ~ch.control.cst;
        acted = true;
    }
    if (shadowWord(&chan.shadow, off.gtcsr) & bit != 0) {
        chan.cnt = 0;
        chan.rising = true;
        acted = true;
    }
    return acted;
}

test "evaluate maps GTINTAD.GRP and GTIOR.OADF/OBDF against active POEG groups" {
    var chan = ch.Channel{};
    const gtior: u32 = (@as(u32, 1) << field.oadf_shift) | (@as(u32, 2) << field.obdf_shift);
    const gtintad: u32 = @as(u32, 2) << field.grp_shift;
    std.mem.writeInt(u32, chan.shadow[off.gtior..][0..4], gtior, .little);
    std.mem.writeInt(u32, chan.shadow[off.gtintad..][0..4], gtintad, .little);

    const idle = evaluate(&chan.shadow, 0b0011);
    try std.testing.expectEqual(@as(u2, 2), idle.poeg_group);
    try std.testing.expect(!idle.outputDisabled());
    try std.testing.expectEqual(DisableMode.none, idle.disable_mode_a);

    const tripped = evaluate(&chan.shadow, 0b0100);
    try std.testing.expect(tripped.outputDisabled());
    try std.testing.expect(tripped.pinADisabled());
    try std.testing.expect(tripped.pinBDisabled());
    try std.testing.expectEqual(DisableMode.hi_z, tripped.disable_mode_a);
    try std.testing.expectEqual(DisableMode.low, tripped.disable_mode_b);
}

test "applyElc honours GTSSR, GTPSR, and GTCSR bits 16..23" {
    var chan = ch.Channel{};
    const bit_c = @as(u32, 1) << (field.elc_shift + 2);
    std.mem.writeInt(u32, chan.shadow[off.gtssr..][0..4], bit_c, .little);
    try std.testing.expect(!applyElc(&chan, 0));
    try std.testing.expect(!chan.running());

    try std.testing.expect(applyElc(&chan, 2));
    try std.testing.expect(chan.running());

    chan.cnt = 1234;
    std.mem.writeInt(u32, chan.shadow[off.gtssr..][0..4], 0, .little);
    std.mem.writeInt(u32, chan.shadow[off.gtcsr..][0..4], bit_c, .little);
    std.mem.writeInt(u32, chan.shadow[off.gtpsr..][0..4], bit_c, .little);
    try std.testing.expect(applyElc(&chan, 2));
    try std.testing.expect(!chan.running());
    try std.testing.expectEqual(@as(u32, 0), chan.cnt);
}
