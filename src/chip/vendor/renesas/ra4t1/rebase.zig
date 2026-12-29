//! Re-base helpers for mounting shared `src/chip/periph/` blocks at RA4T1
//! silicon base addresses, plus the 4-byte `TSN_CAL` factory calibration word.
const std = @import("std");

const chip = @import("../../../root.zig");

const registry = chip.periph.registry;

/// Build a `registry.Block` that translates accesses in `[ra4_base, ra4_base + size)`
/// onto `[src_base, src_base + size)` on an existing shared peripheral `unit`.
pub fn block(
    comptime T: type,
    comptime name: []const u8,
    comptime ra4_base: u32,
    comptime src_base: u32,
    comptime size: u32,
    unit: *T,
) registry.Block {
    const Adapter = struct {
        fn read(ctx: *anyopaque, address: u32, width: u3) u32 {
            if (width == 0 or address < ra4_base or address - ra4_base >= size) return 0;
            const self: *T = @ptrCast(@alignCast(ctx));
            return self.read(src_base + (address - ra4_base), width);
        }

        fn write(ctx: *anyopaque, address: u32, width: u3, value: u32) void {
            if (width == 0 or address < ra4_base or address - ra4_base >= size) return;
            const self: *T = @ptrCast(@alignCast(ctx));
            self.write(src_base + (address - ra4_base), width, value);
        }
    };
    return .{
        .name = name,
        .base = ra4_base,
        .size = size,
        .context = unit,
        .readFn = Adapter.read,
        .writeFn = Adapter.write,
        .peekFn = Adapter.read,
    };
}

/// RA4T1 TSN factory calibration register (`R_TSN_CAL_BASE = 0x407F_B17C`, `TSCDR`).
pub const TsnCal = struct {
    pub const win_base: u32 = 0x407F_B17C;
    pub const win_size: u32 = 0x04;

    tscdr: u32 = 2790,

    pub fn init() TsnCal {
        return .{};
    }

    pub fn block(self: *TsnCal) registry.Block {
        return .{
            .name = "RA4T1 TSN_CAL",
            .base = win_base,
            .size = win_size,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
            .peekFn = readThunk,
        };
    }

    fn readThunk(ctx: *anyopaque, address: u32, width: u3) u32 {
        const self: *const TsnCal = @ptrCast(@alignCast(ctx));
        if (width == 0 or address < win_base or address - win_base >= win_size) return 0;
        const shift: u5 = @intCast((address - win_base) * 8);
        const shifted = self.tscdr >> shift;
        return switch (width) {
            1 => shifted & 0xFF,
            2 => shifted & 0xFFFF,
            else => shifted,
        };
    }

    fn writeThunk(_: *anyopaque, _: u32, _: u3, _: u32) void {}
};

test "rebased block translates RA4T1 addresses cleanly onto shared CRC unit" {
    var crc = chip.periph.crc.Crc.init();
    const blk = block(chip.periph.crc.Crc, "RA4T1 CRC", 0x4010_8000, chip.periph.crc.win_base, 0x10, &crc);
    blk.writeFn(blk.context, 0x4010_8000, 1, 0x84); // CRC-32 + DORCLR
    blk.writeFn(blk.context, 0x4010_8008, 4, 0xFFFF_FFFF);
    blk.writeFn(blk.context, 0x4010_8004, 1, '1');
    const dor = blk.readFn(blk.context, 0x4010_8008, 4);
    try std.testing.expect(dor != 0xFFFF_FFFF);
    try std.testing.expectEqual(@as(u32, 0), blk.readFn(blk.context, 0x4010_8010, 4));
}

test "TsnCal serves read-only calibration word at 0x407F_B17C" {
    var cal = TsnCal.init();
    const blk = cal.block();
    try std.testing.expectEqual(@as(u32, 2790), blk.readFn(blk.context, TsnCal.win_base, 4));
    blk.writeFn(blk.context, TsnCal.win_base, 4, 0x1234);
    try std.testing.expectEqual(@as(u32, 2790), blk.readFn(blk.context, TsnCal.win_base, 4));
}
