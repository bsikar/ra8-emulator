//! ICU DELSR0..7: DMAC Event Link Setting Registers (HUM Ch 14.2.18, p 549).
//!
//!   DELSRm (+0x6280 + 4m, m = 0..7, 32-bit each)
//!     DELS[9:0]  event number triggering DMAC channel m (0 = disabled)
//!     IR  [16]   DMAC activation request status flag (write 0 to clear)
//!
//! ICU0 and ICU1 share the same address 0x4000_C280; each core accesses its
//! own eight-slot bank (CPU0 -> DMAC0, CPU1 -> DMAC1).
const std = @import("std");

const lanes = @import("../lanes.zig");
const periph = @import("../registry.zig");

pub const icu_base: u32 = 0x4000_6000;
pub const off_delsr: u32 = 0x6280;
pub const slots: usize = 8;
pub const win_base: u32 = icu_base + off_delsr;
pub const win_span: u32 = @intCast(slots * 4);

pub const field = struct {
    pub const dels: u32 = 0x0000_03FF;
    pub const ir: u32 = 0x0001_0000;
    pub const occupied: u32 = dels | ir;
};

pub const Delsr = struct {
    cpu0: [slots]u32 = @splat(0),
    cpu1: [slots]u32 = @splat(0),
    triggers: u64 = 0,

    pub fn tableFor(self: *Delsr, issuer: periph.Issuer) *[slots]u32 {
        return switch (issuer) {
            .cpu0 => &self.cpu0,
            .cpu1 => &self.cpu1,
        };
    }

    pub fn tableForConst(self: *const Delsr, issuer: periph.Issuer) *const [slots]u32 {
        return switch (issuer) {
            .cpu0 => &self.cpu0,
            .cpu1 => &self.cpu1,
        };
    }

    pub fn channelFor(self: *const Delsr, issuer: periph.Issuer, event: u16) ?usize {
        if (event == 0) return null;
        for (self.tableForConst(issuer), 0..) |entry, ch| {
            if (entry & field.dels == event) return ch;
        }
        return null;
    }

    pub fn noteTrigger(self: *Delsr, issuer: periph.Issuer, channel: usize) void {
        if (channel >= slots) return;
        self.tableFor(issuer)[channel] |= field.ir;
        self.triggers +%= 1;
    }

    pub fn clearIr(self: *Delsr, issuer: periph.Issuer, channel: usize) void {
        if (channel >= slots) return;
        self.tableFor(issuer)[channel] &= ~field.ir;
    }

    pub fn clearLatches(self: *Delsr) void {
        for (&self.cpu0) |*entry| {
            entry.* &= ~field.ir;
        }
        for (&self.cpu1) |*entry| {
            entry.* &= ~field.ir;
        }
    }

    pub fn readOn(self: *const Delsr, issuer: periph.Issuer, address: u32, width: u3) u32 {
        if (width == 0) return 0;
        const slot = slotAt(address) orelse return 0;
        const word = self.tableForConst(issuer)[slot] & field.occupied;
        return lanes.part(word, lanes.lane(address - win_base), width);
    }

    pub fn writeOn(self: *Delsr, issuer: periph.Issuer, address: u32, width: u3, value: u32) void {
        if (width == 0) return;
        const slot = slotAt(address) orelse return;
        const table = self.tableFor(issuer);
        const was = table[slot];
        const next = lanes.merge(was, lanes.lane(address - win_base), width, value) & field.occupied;
        const keep: u32 = if (next & field.ir != 0) was & field.ir else 0;
        table[slot] = (next & ~field.ir) | keep;
    }
};

pub fn slotAddress(channel: usize) u32 {
    return win_base + 4 * @as(u32, @intCast(channel));
}

fn slotAt(address: u32) ?usize {
    if (address < win_base or address >= win_base + win_span) return null;
    return (address - win_base) / 4;
}

test "DELSR maps 0x4000_C280..0x4000_C29F, banks CPU0/CPU1, and clears IR on write-0" {
    try std.testing.expectEqual(@as(u32, 0x4000_C280), slotAddress(0));
    try std.testing.expectEqual(@as(u32, 0x4000_C29C), slotAddress(7));

    var bank: Delsr = .{};
    bank.writeOn(.cpu0, slotAddress(2), 4, 0x123 | field.ir);
    bank.writeOn(.cpu1, slotAddress(5), 4, 0x0C1);
    try std.testing.expectEqual(@as(u32, 0x123), bank.readOn(.cpu0, slotAddress(2), 4));
    try std.testing.expectEqual(@as(u32, 0), bank.readOn(.cpu1, slotAddress(2), 4));
    try std.testing.expectEqual(@as(?usize, 2), bank.channelFor(.cpu0, 0x123));
    try std.testing.expectEqual(@as(?usize, null), bank.channelFor(.cpu0, 0));
    try std.testing.expectEqual(@as(?usize, 5), bank.channelFor(.cpu1, 0x0C1));

    bank.noteTrigger(.cpu0, 2);
    try std.testing.expect(bank.readOn(.cpu0, slotAddress(2), 4) & field.ir != 0);
    // Writing 1 to IR leaves it set; writing 0 clears it while preserving DELS.
    bank.writeOn(.cpu0, slotAddress(2) + 2, 1, 0x01);
    try std.testing.expect(bank.readOn(.cpu0, slotAddress(2), 4) & field.ir != 0);
    bank.writeOn(.cpu0, slotAddress(2) + 2, 1, 0x00);
    try std.testing.expectEqual(@as(u32, 0x123), bank.readOn(.cpu0, slotAddress(2), 4));
}
