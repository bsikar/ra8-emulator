//! DAC_B output gating and data placement: whether a code written to a
//! channel converts at all, and which twelve bits of DADR carry it.
//!
//! dac.zig read one bit of this block, DACR0.DACEN, and took every code as
//! right-justified in the low twelve bits of DADR. Both are half a rule. Its
//! own note said no header for the part was in this tree; ra8-firmware's
//! ra8_hal/regs/dac_b.zig on zig/dev is one. DACR0 carries DACEN at bit 0, DAE at
//! bit 15 and DAOUTDIS at bit 31 (mirrors of FSP `R_DAC_B0_DACR0_*_Msk`, HUM
//! Ch 54), and DACR1 carries DPSEL at bit 16.
//!
//! DAOUTDIS HAS A LIVE DRIVER. ra8_hal/dac_b.zig's `internal_apply_cfg` sets it on
//! every channel opened with `internal_output_enabled` false, and
//! `ra8_dac_b_deinit` writes DACR0 = DAOUTDIS to both channels outright, so
//! the block's shut-down state is DACEN clear and DAOUTDIS set. A channel
//! with its output disabled converts nothing whatever its enable reads, so a
//! code stored there is staged, not driven, and counting it as an output is
//! the same lie the DACEN count was added to catch.
//!
//! DPSEL HAS ONE TOO. The same function writes DACR1 = data_format << DPSEL,
//! and ra8_hal/dac_b.zig names the two encodings: 0 right-justified, 1
//! left-justified twelve bits in the sixteen-bit DADR field. Taking the low
//! twelve regardless turns a left-justified driver's full scale into fifteen
//! counts, and its readback into a value silicon never held.
//!
//! NOT MODELLED, AND NOT GUESSED: DAE, bit 15. The header names it "batch
//! conversion control" and nothing in either tree writes it or says what a
//! batch does, so it rides in the register and is never read. DACR2.OFSSEL
//! picks the VREFH range, which is a voltage a headless run cannot show.
const std = @import("std");

const chip_root = @import("../../root.zig");

/// The control register this file adds to the two dac.zig already names.
pub const off = struct {
    pub const dacr1: u32 = 0x08;
};

/// The bits ra8_hal/regs/dac_b.zig names (FSP `R_DAC_B0_DACR*_*_Msk`).
pub const mask = struct {
    pub const dacen: u32 = 0x0000_0001;
    const dae: u32 = 0x0000_8000;
    pub const daoutdis: u32 = 0x8000_0000;
    const dpsel: u32 = 0x0001_0000;
};

/// Where the twelve bits sit inside the sixteen-bit DADR field.
pub const Placement = enum {
    right,
    left,

    pub fn of(dacr1: u32) Placement {
        return if (dacr1 & mask.dpsel != 0) .left else .right;
    }

    /// The bits of DADR silicon has in this placement. The other four are
    /// not there, so they do not read back.
    pub fn held(self: Placement) u16 {
        return switch (self) {
            .right => 0x0FFF,
            .left => 0xFFF0,
        };
    }

    /// The code a DADR field carries.
    pub fn code(self: Placement, dadr: u16) u16 {
        return switch (self) {
            .right => dadr & self.held(),
            .left => dadr >> 4,
        };
    }

    pub fn name(self: Placement) []const u8 {
        return switch (self) {
            .right => "right-justified",
            .left => "left-justified",
        };
    }
};

/// A channel converts only when it is enabled and its output is not disabled.
pub fn driving(dacr0: u32) bool {
    return dacr0 & mask.dacen != 0 and dacr0 & mask.daoutdis == 0;
}

const dac = chip_root.periph.dac;

const output = @This();

const ch0 = dac.channelAddress(0);

fn unit() dac.Dac {
    return dac.Dac.init();
}

/// Turn a channel on the way a driver does: a read-modify-write of DACR0.
fn enable(block: *dac.Dac, base: u32) void {
    const current = block.read(base + dac.off_dacr0, 4);
    block.write(base + dac.off_dacr0, 4, current | dac.field.dacen);
}

test "a channel drives only when it is enabled and its output is not disabled" {
    try std.testing.expect(!output.driving(0));
    try std.testing.expect(output.driving(output.mask.dacen));
    try std.testing.expect(!output.driving(output.mask.daoutdis));
    try std.testing.expect(!output.driving(output.mask.dacen | output.mask.daoutdis));
}

test "DAE rides along without changing whether the channel drives" {
    try std.testing.expect(output.driving(output.mask.dacen | output.mask.dae));
}

test "DPSEL picks where the twelve bits sit" {
    try std.testing.expectEqual(output.Placement.right, output.Placement.of(0));
    try std.testing.expectEqual(output.Placement.left, output.Placement.of(output.mask.dpsel));
    try std.testing.expectEqual(@as(u16, 0x0ABC), output.Placement.right.code(0x0ABC));
    try std.testing.expectEqual(@as(u16, 0x0ABC), output.Placement.left.code(0xABC0));
}

test "each placement holds only the bits silicon has" {
    try std.testing.expectEqual(@as(u16, 0x0FFF), output.Placement.right.held());
    try std.testing.expectEqual(@as(u16, 0xFFF0), output.Placement.left.held());
}

test "a code written with DAOUTDIS set latches but is not an output" {
    var block = unit();
    block.write(ch0 + dac.off_dacr0, 4, dac.field.dacen | dac.field.daoutdis);
    block.write(ch0 + dac.off_dadr, 2, 0x0ABC);
    try std.testing.expectEqual(@as(u32, 0x0ABC), block.read(ch0 + dac.off_dadr, 2));
    try std.testing.expectEqual(@as(u32, 0), block.channels[0].outputs);
    try std.testing.expectEqual(@as(u32, 1), block.channels[0].blocked);
    try std.testing.expectEqual(@as(u16, 0), block.channels[0].peak);
    try std.testing.expect(!block.quiet());
}

test "clearing DAOUTDIS lets the next code through" {
    var block = unit();
    block.write(ch0 + dac.off_dacr0, 4, dac.field.dacen | dac.field.daoutdis);
    block.write(ch0 + dac.off_dadr, 2, 0x0111);
    block.write(ch0 + dac.off_dacr0, 4, dac.field.dacen);
    block.write(ch0 + dac.off_dadr, 2, 0x0222);
    try std.testing.expectEqual(@as(u32, 1), block.channels[0].outputs);
    try std.testing.expectEqual(@as(u32, 1), block.channels[0].blocked);
    try std.testing.expectEqual(@as(u16, 0x0222), block.channels[0].peak);
}

test "a shut-down channel counts the code as dark, not blocked" {
    var block = unit();
    block.write(ch0 + dac.off_dacr0, 4, dac.field.daoutdis);
    block.write(ch0 + dac.off_dadr, 2, 0x0333);
    try std.testing.expectEqual(@as(u32, 1), block.channels[0].dark);
    try std.testing.expectEqual(@as(u32, 0), block.channels[0].blocked);
}

test "a left-justified channel reads its code from the top of DADR" {
    var block = unit();
    block.write(ch0 + dac.off_dacr1, 4, output.mask.dpsel);
    enable(&block, ch0);
    block.write(ch0 + dac.off_dadr, 2, 0xABCD);
    try std.testing.expectEqual(@as(u16, 0x0ABC), block.channels[0].code());
    try std.testing.expectEqual(@as(u16, 0x0ABC), block.channels[0].peak);
    try std.testing.expectEqual(@as(u32, 0xABC0), block.read(ch0 + dac.off_dadr, 2));
}

test "a right-justified channel keeps taking the low twelve" {
    var block = unit();
    enable(&block, ch0);
    block.write(ch0 + dac.off_dadr, 2, 0xABCD);
    try std.testing.expectEqual(@as(u16, 0x0BCD), block.channels[0].code());
    try std.testing.expectEqual(@as(u32, 0x0BCD), block.read(ch0 + dac.off_dadr, 2));
}

test "DACR1 reads back whole, DPSEL and all" {
    var block = unit();
    block.write(ch0 + dac.off_dacr1, 4, 0x0001_5A5A);
    try std.testing.expectEqual(@as(u32, 0x0001_5A5A), block.read(ch0 + dac.off_dacr1, 4));
    try std.testing.expectEqual(output.Placement.left, block.channels[0].placement());
}
