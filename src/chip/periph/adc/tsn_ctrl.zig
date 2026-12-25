//! TSN control register (HUM Ch 55.2.1 "TSCR", p 3498).
//!
//! The on-die temperature sensor control window sits at 0x4023_5000 behind
//! MSTPD22. Its single 8-bit register, TSCR, enables the sensor (TSEN, bit 7)
//! and routes its output to ADC_B channel 0x64 (TSOE, bit 4). Reserved bits
//! read as zero.
const std = @import("std");

const periph = @import("../registry.zig");

const chip_root = @import("../../root.zig");

/// R_TSN_CTRL window geometry.
pub const win_base: u32 = 0x4023_5000;
pub const win_span: u32 = 0x4;

pub const off = struct {
    pub const tscr: u32 = 0x00;
};

/// TSCR bit masks (HUM Ch 55.2.1 p 3498).
pub const field = struct {
    const tsoe: u8 = 1 << 4;
    const tsen: u8 = 1 << 7;
    pub const all: u8 = tsen | tsoe;
};

/// Temperature sensor control state.
pub const TsnCtrl = struct {
    tscr: u8 = 0,

    pub fn init() TsnCtrl {
        return .{};
    }

    pub fn quiet(self: *const TsnCtrl) bool {
        return self.tscr == 0;
    }

    pub fn enabled(self: *const TsnCtrl) bool {
        return (self.tscr & field.tsen) != 0;
    }

    pub fn outputEnabled(self: *const TsnCtrl) bool {
        return (self.tscr & field.all) == field.all;
    }

    pub fn read(self: *const TsnCtrl, address: u32, width: u3) u32 {
        if (width == 0) return 0;
        const offset = address -% win_base;
        if (offset != off.tscr) return 0;
        return self.tscr;
    }

    pub fn write(self: *TsnCtrl, address: u32, width: u3, value: u32) void {
        if (width == 0) return;
        const offset = address -% win_base;
        if (offset != off.tscr) return;
        self.tscr = @as(u8, @truncate(value)) & field.all;
    }

    pub fn block(self: *TsnCtrl) periph.Block {
        return .{
            .name = "TSN",
            .base = win_base,
            .size = win_span,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
            .peekFn = readThunk,
        };
    }
};

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *const TsnCtrl = @ptrCast(@alignCast(context));
    return self.read(address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *TsnCtrl = @ptrCast(@alignCast(context));
    self.write(address, width, value);
}

const adc = chip_root.periph.adc;

const mstp = chip_root.periph.mstp;

const test_periph = chip_root.periph.registry;

const tsn_ctrl = adc.tsn_ctrl;

test "TSCR resets to zero and retains only TSEN and TSOE" {
    var ctrl = tsn_ctrl.TsnCtrl.init();
    try std.testing.expect(ctrl.quiet());
    try std.testing.expect(!ctrl.enabled());
    try std.testing.expect(!ctrl.outputEnabled());
    try std.testing.expectEqual(@as(u32, 0), ctrl.read(tsn_ctrl.win_base, 1));

    ctrl.write(tsn_ctrl.win_base, 1, tsn_ctrl.field.tsen);
    try std.testing.expect(ctrl.enabled());
    try std.testing.expect(!ctrl.outputEnabled());
    try std.testing.expectEqual(@as(u32, tsn_ctrl.field.tsen), ctrl.read(tsn_ctrl.win_base, 1));

    ctrl.write(tsn_ctrl.win_base, 1, 0xFF);
    try std.testing.expect(ctrl.outputEnabled());
    try std.testing.expectEqual(@as(u32, tsn_ctrl.field.all), ctrl.read(tsn_ctrl.win_base, 1));

    ctrl.write(tsn_ctrl.win_base, 1, 0);
    try std.testing.expect(ctrl.quiet());
}

test "TSN block attaches on the bus behind MSTPD22 with zero unmodelled registers" {
    var bus = test_periph.Bus.init(std.testing.allocator);
    defer bus.deinit();
    var modules = mstp.Mstp{};
    var unit = adc.Adc.init();
    try bus.add(modules.block());
    bus.gate = modules.gate();
    try bus.add(unit.tsnBlock());

    // Stopped under MSTPD22: writes drop and reads return zero.
    bus.write(tsn_ctrl.win_base, 1, tsn_ctrl.field.all);
    try std.testing.expectEqual(@as(u32, 0), bus.read(tsn_ctrl.win_base, 1));
    try std.testing.expectEqual(@as(u32, 1), modules.gated_writes);

    // Clear MSTPD22 (MSTPCRD bit 22) to ungate TSN.
    bus.write(mstp.win_base + 12, 4, mstp.reset_rest & ~(@as(u32, 1) << 22));
    bus.write(tsn_ctrl.win_base, 1, tsn_ctrl.field.tsen | tsn_ctrl.field.tsoe);
    try std.testing.expectEqual(@as(u32, tsn_ctrl.field.all), bus.read(tsn_ctrl.win_base, 1));
    try std.testing.expectEqual(@as(usize, 0), bus.unmodelledAddresses());
}

test "TSCR rejects zero-width reads and writes without mutating or leaking state" {
    var ctrl = tsn_ctrl.TsnCtrl.init();
    ctrl.write(tsn_ctrl.win_base, 0, tsn_ctrl.field.all);
    try std.testing.expect(ctrl.quiet());

    ctrl.write(tsn_ctrl.win_base, 1, tsn_ctrl.field.all);
    try std.testing.expectEqual(@as(u32, 0), ctrl.read(tsn_ctrl.win_base, 0));
    try std.testing.expectEqual(@as(u32, tsn_ctrl.field.all), ctrl.read(tsn_ctrl.win_base, 1));
}

test "TSCR ignores non-zero offsets and out-of-window addresses" {
    var ctrl = tsn_ctrl.TsnCtrl.init();
    ctrl.write(tsn_ctrl.win_base + 1, 1, tsn_ctrl.field.all);
    ctrl.write(tsn_ctrl.win_base + tsn_ctrl.win_span, 4, tsn_ctrl.field.all);
    ctrl.write(tsn_ctrl.win_base - 4, 4, tsn_ctrl.field.all);
    try std.testing.expect(ctrl.quiet());
    try std.testing.expectEqual(@as(u32, 0), ctrl.read(tsn_ctrl.win_base + 1, 1));
    try std.testing.expectEqual(@as(u32, 0), ctrl.read(tsn_ctrl.win_base - 4, 4));
}

test "TSCR TSOE alone does not enable sensor or output until TSEN is also set" {
    var ctrl = tsn_ctrl.TsnCtrl.init();
    ctrl.write(tsn_ctrl.win_base, 1, tsn_ctrl.field.tsoe);
    try std.testing.expect(!ctrl.quiet());
    try std.testing.expect(!ctrl.enabled());
    try std.testing.expect(!ctrl.outputEnabled());
}

test "TSN block exposes peekFn matching readFn without side effects" {
    var ctrl = tsn_ctrl.TsnCtrl.init();
    const blk = ctrl.block();
    blk.writeFn(blk.context, tsn_ctrl.win_base, 1, tsn_ctrl.field.all);
    try std.testing.expectEqual(@as(u32, tsn_ctrl.field.all), blk.peekFn.?(blk.context, tsn_ctrl.win_base, 1));
    try std.testing.expectEqual(@as(u32, 0), blk.peekFn.?(blk.context, tsn_ctrl.win_base + 2, 1));
}
