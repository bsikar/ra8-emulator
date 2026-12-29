//! XSPI1 manual-command engine bus adapter at 0x4026_8400 (HUM Ch 44,
//! ra8_hal/regs/ospi.zig). Reuses the `Xspi` command engine at XSPI1's base
//! address without changing `xspi.zig`'s state layout.
const std = @import("std");

const periph = @import("../registry.zig");
const xspi = @import("xspi.zig");

const chip_root = @import("../../root.zig");

pub const win_base: u32 = 0x4026_8400;
pub const win_span: u32 = xspi.win_span;

pub fn bufferAddress(index: u32) u32 {
    return win_base + (xspi.bufferAddress(index) - xspi.win_base);
}

pub fn read(unit: *xspi.Xspi, address: u32, width: u3) u32 {
    return unit.read(xspi.win_base +% (address -% win_base), width);
}

pub fn write(unit: *xspi.Xspi, address: u32, width: u3, value: u32) void {
    unit.write(xspi.win_base +% (address -% win_base), width, value);
}

pub fn block(unit: *xspi.Xspi) periph.Block {
    return .{
        .name = "XSPI1",
        .base = win_base,
        .size = win_span,
        .context = unit,
        .readFn = readThunk,
        .writeFn = writeThunk,
    };
}

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const unit: *xspi.Xspi = @ptrCast(@alignCast(context));
    return read(unit, address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const unit: *xspi.Xspi = @ptrCast(@alignCast(context));
    write(unit, address, width, value);
}

const TestBus = chip_root.periph.registry.Bus;

test "XSPI1 answers at 0x4026_8400 independently of XSPI0 at 0x4026_8000" {
    var bus = TestBus.init(std.testing.allocator);
    defer bus.deinit();
    var unit0: xspi.Xspi = .{};
    var unit1: xspi.Xspi = .{};
    try bus.add(unit0.block());
    try bus.add(block(&unit1));

    // Issue WREN (0x06) on XSPI1 and verify RDSR (0x05) reflects WEL=1 on XSPI1 only.
    const wren_cdt: u32 = (1 << 0) | (@as(u32, 0x06) << 24);
    bus.write(bufferAddress(xspi.slot.cdt), 4, wren_cdt);
    bus.write(win_base + xspi.off_cdctl0, 4, xspi.field.trreq);
    try std.testing.expectEqual(xspi.field.cmdcmp, bus.read(win_base + xspi.off_ints, 4));
    try std.testing.expectEqual(@as(u32, 0), bus.read(xspi.win_base + xspi.off_ints, 4));
    bus.write(win_base + xspi.off_intc, 4, xspi.field.cmdcmp);
    try std.testing.expectEqual(@as(u32, 0), bus.read(win_base + xspi.off_ints, 4));

    const rdsr_cdt: u32 = (1 << 0) | (1 << xspi.descriptor.pos_datasize) | (@as(u32, 0x05) << 24);
    bus.write(bufferAddress(xspi.slot.cdt), 4, rdsr_cdt);
    bus.write(win_base + xspi.off_cdctl0, 4, xspi.field.trreq);
    try std.testing.expectEqual(xspi.status.wel, bus.read(bufferAddress(xspi.slot.data0), 4));
    try std.testing.expect(!unit0.write_enabled);
    try std.testing.expect(unit1.write_enabled);
}
