//! The DRW register map: where each register this model tracks sits in the
//! window, and the field layout read out of one of them.
//!
//! The map lives next to the block rather than inside it, the same way
//! `ulpt/regs.zig` and `eth/regs.zig` sit beside theirs: `drw.zig` carries
//! the meaning (what a write does, what a read answers), and the offsets are
//! a table anyone comparing against the HUM should be able to read on their
//! own.
//!
//! Every DRW register is 32 bits wide (HUM Ch 62.2), so an access narrower
//! than a word names lanes of ONE register, which is the `lanes.zig` shape,
//! not the `bytelanes.zig` shape the RIIC, DTC and ULPT windows need.

const std = @import("std");

const Bounded = @import("../../core/bounded.zig").Bounded;

/// DRW ICU event ID (HUM Table 14.5: DRW_INT).
pub const irq_event: u16 = 0x385;
pub const Due = Bounded(u16, 1);

/// The window: DRW sits at 0x4044_4000 (HUM Ch 62.1 p 3686).
pub const win_base: u32 = 0x4044_4000;
pub const win_span: u32 = 0x104;

/// Register byte offsets this model tracks (HUM Ch 62.2).
pub const off = struct {
    /// CONTROL on write, STATUS on read.
    pub const control: u32 = 0x000;
    /// CONTROL2 on write, HWREVISION on read.
    pub const control2: u32 = 0x004;
    pub const color1: u32 = 0x064;
    pub const color2: u32 = 0x068;
    pub const size: u32 = 0x078;
    pub const pitch: u32 = 0x07C;
    /// Writing ORIGIN anchors the box and starts the render.
    pub const origin: u32 = 0x080;
    pub const irqctl: u32 = 0x0C0;
    pub const cachectl: u32 = 0x0C4;
    /// Writing DLISTSTART kicks the display-list reader.
    pub const dliststart: u32 = 0x0C8;
};

/// SIZE holds the whole bounding box in one word: the width in the low half,
/// the height in the high one (HUM Ch 62.2.16 p 3700).
pub const field = struct {
    pub const size_mask: u32 = 0xFFFF;
    pub const height_shift: u5 = 16;
};

/// HWREVISION as read from an EK-RA8D2 over J-Link with the domain powered
/// (HUM Ch 62.2.6 p 3696). Reads 0 while the domain is gated, which is the
/// cheapest "is my engine alive" check a driver can make.
pub const hardware_revision: u32 = 0x0FBE_0107;

/// IRQCTL (+0x0C0) enable/clear bits and STATUS (+0x000) interrupt flags (HUM Ch 62.2).
pub const irq = struct {
    pub const enum_en: u32 = 1 << 0;
    pub const dlist_en: u32 = 1 << 1;
    pub const enum_clr: u32 = 1 << 2;
    pub const dlist_clr: u32 = 1 << 3;
    pub const bus_en: u32 = 1 << 4;
    pub const bus_clr: u32 = 1 << 5;
    pub const status_enum: u32 = 1 << 4;
    pub const status_dlist: u32 = 1 << 5;
    pub const status_bus: u32 = 1 << 6;
};

pub const Irq = struct {
    ctl: u32 = 0,
    status: u32 = 0,
    due: bool = false,

    pub fn writeCtl(self: *Irq, value: u32) void {
        self.ctl = value & (irq.enum_en | irq.dlist_en | irq.bus_en);
        if (value & irq.enum_clr != 0) self.status &= ~irq.status_enum;
        if (value & irq.dlist_clr != 0) self.status &= ~irq.status_dlist;
        if (value & irq.bus_clr != 0) self.status &= ~irq.status_bus;
    }

    pub fn raiseEnum(self: *Irq) void {
        if (self.ctl & irq.enum_en == 0) return;
        self.status |= irq.status_enum;
        self.due = true;
    }

    pub fn raiseDlist(self: *Irq) void {
        if (self.ctl & irq.dlist_en == 0) return;
        self.status |= irq.status_dlist;
        self.due = true;
    }

    pub fn takeDue(self: *Irq) Due {
        var out = Due{};
        if (self.due) {
            self.due = false;
            out.appendAssumeCapacity(irq_event);
        }
        return out;
    }
};

const regs = @This();

/// Every offset the map names, in HUM order.
const every = [_]u32{
    regs.off.control,
    regs.off.control2,
    regs.off.color1,
    regs.off.color2,
    regs.off.size,
    regs.off.pitch,
    regs.off.origin,
    regs.off.irqctl,
    regs.off.cachectl,
    regs.off.dliststart,
};

test "the window is the one DRW claims on the bus" {
    try std.testing.expectEqual(@as(u32, 0x4044_4000), regs.win_base);
    try std.testing.expectEqual(@as(u32, 0x104), regs.win_span);
}

test "every register is a whole word inside the window" {
    for (every) |offset| {
        try std.testing.expectEqual(@as(u32, 0), offset % 4);
        try std.testing.expect(offset < regs.win_span);
    }
}

test "no two names are the same register" {
    for (every, 0..) |offset, index| {
        for (every[index + 1 ..]) |other| {
            try std.testing.expect(offset != other);
        }
    }
}

test "SIZE carries the width and the height in one word" {
    const word = 480 | @as(u32, 272) << regs.field.height_shift;
    try std.testing.expectEqual(@as(u32, 480), word & regs.field.size_mask);
    try std.testing.expectEqual(@as(u32, 272), word >> regs.field.height_shift & regs.field.size_mask);
}

test "HWREVISION is the value the bench reads back" {
    try std.testing.expectEqual(@as(u32, 0x0FBE_0107), regs.hardware_revision);
}
