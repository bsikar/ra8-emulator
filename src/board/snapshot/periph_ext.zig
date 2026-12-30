//! Snapshot serialization for `Board.ext` (RA8EMU-1602): VIN0, CNECC0/1,
//! VREG, WDT1, XSPI1, GPT_OPS, MMPU, and SPMON, saved as `.periph_ext`.
//!
//! Skips live board wiring pointers (`vin.memory`, `vreg.protection`,
//! `watchdog1.event_hook`, `flash1.part`, `flash1.octa`) so load preserves
//! the target board's wiring.
const std = @import("std");

const fields = @import("ra8_snapshot").fields;
const file = @import("ra8_snapshot").file;
const periph_ext = @import("../periph_ext.zig");

pub const Error = file.Error || fields.Error || error{Missing};

const Part = struct {
    sub: []const u8,
    skip: []const []const u8 = &.{},
};

/// Format order. Appending is a format change.
const parts = [_]Part{
    .{ .sub = "vin", .skip = &.{"memory"} },
    .{ .sub = "cnecc" },
    .{ .sub = "vreg", .skip = &.{"protection"} },
    .{ .sub = "watchdog1", .skip = &.{"event_hook"} },
    .{ .sub = "flash1", .skip = &.{ "part", "part_cs1", "octa", "dotf" } },
    .{ .sub = "pwm_ops" },
    .{ .sub = "mmpu" },
    .{ .sub = "spmon" },
};

pub fn save(board: anytype, writer: anytype) !void {
    var counter: std.Io.Writer.Discarding = .init(&.{});
    try body(&counter.writer, &board.ext);
    try file.writeSectionHeader(writer, .periph_ext, counter.fullCount());
    try body(writer, &board.ext);
}

fn body(writer: anytype, ext: anytype) !void {
    inline for (parts) |part| {
        try fields.writeExcept(writer, @field(ext, part.sub), part.skip);
    }
}

/// All or nothing: restores `board.ext` only when the whole section decodes cleanly.
pub fn load(board: anytype, bytes: []const u8) Error!void {
    const section = try file.Reader.find(bytes, .periph_ext) orelse return Error.Missing;
    var cursor: fields.Cursor = .{ .bytes = section.payload };
    var copy = board.ext;
    inline for (parts) |part| {
        try fields.readOver(&cursor, &@field(copy, part.sub), part.skip);
    }
    if (!cursor.done()) return Error.BadValue;
    board.ext = copy;
}

const prcr = @import("ra8_chip").periph.prcr;
const vreg = @import("ra8_chip").periph.vreg;

const TestStand = struct {
    ext: periph_ext.Ext = .{},
};

test "periph_ext snapshot round-trips all 8 blocks and preserves target wiring" {
    var guard_a = prcr.Prcr.init();
    var guard_b = prcr.Prcr.init();
    var src: TestStand = .{};
    src.ext.vreg = vreg.Unit.init(&guard_a);
    src.ext.vreg.dcdcctl = 0x13;
    src.ext.vreg.vccsel = 0x02;
    src.ext.vreg.lvocr = 0x01;
    src.ext.vin.frames = 7;
    src.ext.vin.lut_y[42] = 0xAB;
    src.ext.cnecc.channels[1].reg_ted = 0xCAFE_BABE;
    src.ext.watchdog1.refreshes = 9;
    src.ext.flash1.reads = 4;
    src.ext.pwm_ops.ctrl = 0x0001_0105;
    src.ext.mmpu.oad_reset = true;
    src.ext.mmpu.violations = 2;
    src.ext.spmon.banks[0].enabled = true;
    src.ext.spmon.banks[0].start = 0x2200_1000;

    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try file.writeHeader(&out.writer);
    try save(&src, &out.writer);

    var dst: TestStand = .{};
    dst.ext.vreg = vreg.Unit.init(&guard_b);
    try load(&dst, out.written());

    try std.testing.expect(dst.ext.vreg.protection.? == &guard_b);
    try std.testing.expectEqual(@as(u8, 0x13), dst.ext.vreg.dcdcctl);
    try std.testing.expectEqual(@as(u32, 7), dst.ext.vin.frames);
    try std.testing.expectEqual(@as(u8, 0xAB), dst.ext.vin.lut_y[42]);
    try std.testing.expectEqual(@as(u32, 0xCAFE_BABE), dst.ext.cnecc.channels[1].reg_ted);
    try std.testing.expectEqual(@as(u32, 9), dst.ext.watchdog1.refreshes);
    try std.testing.expectEqual(@as(u32, 4), dst.ext.flash1.reads);
    try std.testing.expectEqual(@as(u32, 0x0001_0105), dst.ext.pwm_ops.ctrl);
    try std.testing.expect(dst.ext.mmpu.oad_reset);
    try std.testing.expectEqual(@as(u32, 2), dst.ext.mmpu.violations);
    try std.testing.expect(dst.ext.spmon.banks[0].enabled);
    try std.testing.expectEqual(@as(u32, 0x2200_1000), dst.ext.spmon.banks[0].start);

    var again = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer again.deinit();
    try file.writeHeader(&again.writer);
    try save(&dst, &again.writer);
    try std.testing.expectEqualSlices(u8, out.written(), again.written());
}
