//! SCI_B control and auxiliary register shadows across 0x00..0x78 (HUM Ch 38).
//!
//! Backs CCR1 (+0x0C), CCR2 (+0x10, including BRR/CKS/MDDR), CCR4 (+0x18),
//! FCR (+0x24), MCR (+0x2C), and DCR (+0x30) with lane-accurate read-modify-write,
//! plus read-only CESR (+0x1C, mirroring CCR0.RE/TE) and MSR (+0x58).
const std = @import("std");

const lanes = @import("../lanes.zig");

const chip_root = @import("../../root.zig");

pub const off = struct {
    pub const ccr1: u32 = 0x0C;
    pub const ccr2: u32 = 0x10;
    pub const ccr4: u32 = 0x18;
    pub const cesr: u32 = 0x1C;
    pub const fcr: u32 = 0x24;
    pub const mcr: u32 = 0x2C;
    pub const dcr: u32 = 0x30;
    pub const msr: u32 = 0x58;
    pub const mfclr: u32 = 0x74;
};

pub const cesr = struct {
    pub const rist: u32 = 0x0000_0001;
    pub const tist: u32 = 0x0000_0010;
};

pub const Shadow = struct {
    ccr1: u32 = 0,
    ccr2: u32 = 0,
    ccr4: u32 = 0,
    fcr: u32 = 0,
    mcr: u32 = 0,
    dcr: u32 = 0,

    pub fn owns(offset: u32) bool {
        return switch (offset) {
            off.ccr1, off.ccr2, off.ccr4, off.cesr, off.fcr, off.mcr, off.dcr, off.msr, off.mfclr => true,
            else => false,
        };
    }

    pub fn readOnly(offset: u32) bool {
        return offset == off.cesr or offset == off.msr;
    }

    pub fn read(self: *const Shadow, offset: u32, ccr0_val: u32) u32 {
        return switch (offset) {
            off.ccr1 => self.ccr1,
            off.ccr2 => self.ccr2,
            off.ccr4 => self.ccr4,
            off.cesr => ccr0_val & (cesr.rist | cesr.tist),
            off.fcr => self.fcr,
            off.mcr => self.mcr,
            off.dcr => self.dcr,
            off.msr, off.mfclr => 0,
            else => 0,
        };
    }

    pub fn write(self: *Shadow, offset: u32, lane: u32, width: u3, value: u32) void {
        const slot: ?*u32 = switch (offset) {
            off.ccr1 => &self.ccr1,
            off.ccr2 => &self.ccr2,
            off.ccr4 => &self.ccr4,
            off.fcr => &self.fcr,
            off.mcr => &self.mcr,
            off.dcr => &self.dcr,
            else => null,
        };
        if (slot) |reg| reg.* = lanes.merge(reg.*, lane, width, value);
    }
};

const test_regs = @This();

test "control registers round-trip full words and narrow MDDR byte writes" {
    var s: test_regs.Shadow = .{};
    s.write(test_regs.off.ccr1, 0, 4, 0x3011_0333);
    s.write(test_regs.off.ccr2, 0, 4, 0x8010_3450);
    s.write(test_regs.off.ccr2, 3, 1, 0xAB);
    s.write(test_regs.off.ccr4, 0, 4, 0x0001_0005);
    s.write(test_regs.off.fcr, 0, 4, 0x0010_0808);
    s.write(test_regs.off.mcr, 0, 4, 0x0000_0055);
    s.write(test_regs.off.dcr, 0, 4, 0x0000_0301);
    try std.testing.expectEqual(@as(u32, 0x3011_0333), s.read(test_regs.off.ccr1, 0));
    try std.testing.expectEqual(@as(u32, 0xAB10_3450), s.read(test_regs.off.ccr2, 0));
    try std.testing.expectEqual(@as(u32, 0x0001_0005), s.read(test_regs.off.ccr4, 0));
    try std.testing.expectEqual(@as(u32, 0x0010_0808), s.read(test_regs.off.fcr, 0));
    try std.testing.expectEqual(@as(u32, 0x0000_0055), s.read(test_regs.off.mcr, 0));
    try std.testing.expectEqual(@as(u32, 0x0000_0301), s.read(test_regs.off.dcr, 0));
}

test "CESR mirrors CCR0 RE and TE bits and is read-only" {
    const s: test_regs.Shadow = .{};
    try std.testing.expect(test_regs.Shadow.readOnly(test_regs.off.cesr));
    try std.testing.expect(test_regs.Shadow.readOnly(test_regs.off.msr));
    try std.testing.expectEqual(@as(u32, 0x11), s.read(test_regs.off.cesr, 0x0031_0011));
    try std.testing.expectEqual(@as(u32, 0x01), s.read(test_regs.off.cesr, 0x0001_0001));
    _ = chip_root;
}
