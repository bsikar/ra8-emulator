//! The PVD register fields, and the Vdet each PVDLVL encoding selects.
//!
//! Its own file so src/chip/periph/lvd/field_lock.zig can name the two fields it
//! guards without reaching back into the block that owns the state, the way
//! canfd/regs.zig sits under canfd.zig. lvd.zig re-exports every name here,
//! so callers still reach them through the block.

/// Which of the two PVD flavours a channel is. An m channel has a status
/// register, an interrupt path, and the RI/RN reset bits; an n channel is
/// reset-only and has none of them, which is what makes several of the
/// interlocks below m-only.
pub const Series = enum { monitor, reset_only };

/// ICU/ELC event numbers for PVD1 and PVD2 maskable interrupts.
pub const event = struct {
    pub const pvd1: u16 = 0x038;
    pub const pvd2: u16 = 0x039;
};

/// PVDmCMPCR (HUM Ch 8.2.2 p 303): PVDLVL[4:0] plus the PVDE enable.
pub const compare = struct {
    pub const level: u8 = 0x1F;
    pub const enable: u8 = 0x80;
    /// Power-on reset value of PVDmCMPCR / PVDnCMPCR (PVDLVL=0x0B, PVDE=0).
    pub const reset: u8 = 0x0B;
};

/// PVDmCR0 (HUM Ch 8.2.4 p 305) and PVDnCR0 (Ch 8.2.5 p 306). Bit 3 on an m
/// channel and bit 6 on an n channel are the reserved read-as-1 markers.
pub const control = struct {
    pub const rie: u8 = 0x01;
    pub const dfdis: u8 = 0x02;
    pub const cmpe: u8 = 0x04;
    pub const m_marker: u8 = 0x08;
    pub const fsamp: u8 = 0x30;
    pub const ri: u8 = 0x40;
    pub const n_marker: u8 = 0x40;
    pub const rn: u8 = 0x80;
};

/// PVDmCR1 (HUM Ch 8.2.6 p 307): the edge selector and the NMI/IRQ choice.
pub const irq = struct {
    pub const idtsel: u8 = 0x03;
    /// IRQSEL (b2): 0 = NMI, 1 = maskable ICU/ELC interrupt.
    pub const irqsel: u8 = 0x04;
    pub const writable: u8 = idtsel | irqsel;
};

/// PVDmSR (HUM Ch 8.2.7 p 307). DET is write-0-to-clear, MON is read-only.
pub const status = struct {
    pub const det: u8 = 0x01;
    pub const mon: u8 = 0x02;
};

/// PVDmFCR (HUM Ch 8.2.8 p 308): RHSEL is the only writable bit.
pub const hysteresis = struct {
    pub const rhsel: u8 = 0x01;
};

/// PVDLR (HUM Ch 8.2.10 p 309): LOCK resets to 1 and gates the n channels.
pub const lock = struct {
    pub const bit: u8 = 0x01;
};

/// PVDmCR1.IDTSEL: which crossing latches DET. 11b is prohibited.
pub const Edge = enum(u2) { rise = 0, fall = 1, both = 2, prohibited = 3 };

/// The PVDLVL encodings HUM Ch 8.2.2 Table 8.2 p 303 allows, and the nominal
/// Vdet each one selects. Anything outside 0x03..0x0F is reserved.
pub const level_min: u8 = 0x03;
pub const level_max: u8 = 0x0F;
const detect_millivolts = [_]u16{
    3860, 3140, 3100, 3080, 2850, 2830, 2800, 2620, 2330, 1900, 1860, 1740, 1710,
};

/// The threshold a PVDLVL encoding selects, or null when it is reserved.
pub fn detectVoltage(bits: u8) ?u16 {
    const level = bits & compare.level;
    if (level < level_min or level > level_max) return null;
    return detect_millivolts[level - level_min];
}

/// The three stretches of SYSC this block claims (HUM Ch 8.2).
pub const status_base: u32 = 0x4001_E0E0;
pub const status_span: u32 = 0x4;
pub const control_base: u32 = 0x4001_EA58;
pub const control_span: u32 = 0x2C;
pub const filter_base: u32 = 0x4001_EB20;
pub const filter_span: u32 = 0x18;

const cmpcr_offsets = [4]u32{ 0x00, 0x04, 0x0C, 0x10 };
const cr0_offsets = [4]u32{ 0x18, 0x1C, 0x24, 0x28 };
const fcr_offsets = [4]u32{ 0x00, 0x04, 0x0C, 0x10 };

pub const Register = enum { cr1, sr, cmpcr, cr0, fcr };

pub const Slot = struct {
    index: u2,
    kind: Kind,
    pub const Kind = enum { cr1, sr, cmpcr, cr0, fcr, pvdlr };
};

pub fn at(index: u2, register: Register) u32 {
    const i: u32 = index;
    return switch (register) {
        .cr1 => status_base + 2 * i,
        .sr => status_base + 2 * i + 1,
        .cmpcr => control_base + cmpcr_offsets[index],
        .cr0 => control_base + cr0_offsets[index],
        .fcr => filter_base + fcr_offsets[index],
    };
}

pub const pvdlr_at: u32 = filter_base + 0x14;

pub fn decode(address: u32) ?Slot {
    if (address >= status_base and address < status_base + status_span) {
        const offset = address - status_base;
        const index: u2 = @intCast(offset / 2);
        return .{ .index = index, .kind = if (offset % 2 == 0) .cr1 else .sr };
    }
    if (address >= control_base and address < control_base + control_span) {
        return switch (address - control_base) {
            0x00 => .{ .index = 0, .kind = .cmpcr },
            0x04 => .{ .index = 1, .kind = .cmpcr },
            0x0C => .{ .index = 2, .kind = .cmpcr },
            0x10 => .{ .index = 3, .kind = .cmpcr },
            0x18 => .{ .index = 0, .kind = .cr0 },
            0x1C => .{ .index = 1, .kind = .cr0 },
            0x24 => .{ .index = 2, .kind = .cr0 },
            0x28 => .{ .index = 3, .kind = .cr0 },
            else => null,
        };
    }
    if (address >= filter_base and address < filter_base + filter_span) {
        const offset = address - filter_base;
        if (offset == 0x14) return .{ .index = 0, .kind = .pvdlr };
        return switch (offset) {
            0x00 => .{ .index = 0, .kind = .fcr },
            0x04 => .{ .index = 1, .kind = .fcr },
            0x0C => .{ .index = 2, .kind = .fcr },
            0x10 => .{ .index = 3, .kind = .fcr },
            else => null,
        };
    }
    return null;
}

test "lvd regs detectVoltage decodes table boundaries and masks enable bit" {
    try std.testing.expectEqual(@as(?u16, null), detectVoltage(0x00));
    try std.testing.expectEqual(@as(?u16, null), detectVoltage(0x02));
    try std.testing.expectEqual(@as(?u16, 3860), detectVoltage(0x03));
    try std.testing.expectEqual(@as(?u16, 2330), detectVoltage(compare.reset));
    try std.testing.expectEqual(@as(?u16, 2330), detectVoltage(compare.reset | compare.enable));
    try std.testing.expectEqual(@as(?u16, 1710), detectVoltage(0x0F));
    try std.testing.expectEqual(@as(?u16, null), detectVoltage(0x10));
    try std.testing.expectEqual(@as(?u16, null), detectVoltage(0xFF));
}

test "lvd regs at and decode round-trip all mapped channels and reject gaps" {
    for ([_]u2{ 0, 1 }) |idx| {
        try std.testing.expectEqual(@as(?Slot, .{ .index = idx, .kind = .cr1 }), decode(at(idx, .cr1)));
        try std.testing.expectEqual(@as(?Slot, .{ .index = idx, .kind = .sr }), decode(at(idx, .sr)));
    }
    for ([_]u2{ 0, 1, 2, 3 }) |idx| {
        try std.testing.expectEqual(@as(?Slot, .{ .index = idx, .kind = .cmpcr }), decode(at(idx, .cmpcr)));
        try std.testing.expectEqual(@as(?Slot, .{ .index = idx, .kind = .cr0 }), decode(at(idx, .cr0)));
        try std.testing.expectEqual(@as(?Slot, .{ .index = idx, .kind = .fcr }), decode(at(idx, .fcr)));
    }
    try std.testing.expectEqual(@as(?Slot, .{ .index = 0, .kind = .pvdlr }), decode(pvdlr_at));
    try std.testing.expectEqual(@as(?Slot, null), decode(status_base + status_span));
    try std.testing.expectEqual(@as(?Slot, null), decode(control_base + 0x08));
    try std.testing.expectEqual(@as(?Slot, null), decode(filter_base + 0x08));
    try std.testing.expectEqual(@as(?Slot, null), decode(0x4000_0000));
}

const std = @import("std");
