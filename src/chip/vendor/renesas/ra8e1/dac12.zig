//! RA8E1 12-bit D/A Converter (`DAC12` @ `0x4033_3000`, `R01UH1129EJ0110` Ch 49).
const std = @import("std");

const lanes = @import("../../../periph/lanes.zig");
const periph = @import("../../../periph/registry.zig");

pub const win_base: u32 = 0x4033_3000;
pub const win_span: u32 = 0x100;

pub const off = struct {
    pub const dadr0: u32 = 0x00;
    pub const dacr: u32 = 0x04;
    pub const dadpr: u32 = 0x05;
};

pub const field = struct {
    pub const daoe0: u8 = 1 << 6;
    pub const dpsel: u8 = 1 << 7;
};

pub const Dac12 = struct {
    shadow: [win_span / 4]u32 = @splat(0),
    outputs: u32 = 0,
    dark: u32 = 0,
    last_code: u16 = 0,

    pub fn init() Dac12 {
        return .{};
    }

    pub fn enabled(self: *const Dac12) bool {
        const dacr: u8 = @truncate(self.shadow[off.dacr / 4]);
        return (dacr & field.daoe0) != 0;
    }

    pub fn code(self: *const Dac12) u16 {
        const raw: u16 = @truncate(self.shadow[0]);
        const dadpr: u8 = @truncate(self.shadow[off.dacr / 4] >> 8);
        return if ((dadpr & field.dpsel) != 0) raw >> 4 else raw & 0x0FFF;
    }

    pub fn read(self: *const Dac12, address: u32, width: u3) u32 {
        const offset = address -% win_base;
        if (offset >= win_span) return 0;
        return lanes.part(self.shadow[offset / 4], lanes.lane(offset), width);
    }

    pub fn write(self: *Dac12, address: u32, width: u3, value: u32) void {
        const offset = address -% win_base;
        if (offset >= win_span) return;
        const idx = offset / 4;
        self.shadow[idx] = lanes.merge(self.shadow[idx], lanes.lane(offset), width, value);
        if (offset < 2) {
            const dadpr: u8 = @truncate(self.shadow[off.dacr / 4] >> 8);
            const mask: u32 = if ((dadpr & field.dpsel) != 0) 0xFFF0 else 0x0FFF;
            self.shadow[0] = (self.shadow[0] & 0xFFFF_0000) | (self.shadow[0] & mask);
            if (self.enabled()) {
                self.last_code = self.code();
                self.outputs +%= 1;
            } else {
                self.dark +%= 1;
            }
        }
    }

    pub fn block(self: *Dac12) periph.Block {
        return .{
            .name = "RA8E1 DAC12",
            .base = win_base,
            .size = win_span,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
        };
    }
};

fn readThunk(ctx: *anyopaque, address: u32, width: u3) u32 {
    const self: *Dac12 = @ptrCast(@alignCast(ctx));
    return self.read(address, width);
}

fn writeThunk(ctx: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Dac12 = @ptrCast(@alignCast(ctx));
    self.write(address, width, value);
}

test "RA8E1 DAC12 masks 12-bit DADR0 and tracks dark vs enabled outputs" {
    var unit = Dac12.init();
    unit.write(win_base + off.dadr0, 2, 0xF123);
    try std.testing.expectEqual(@as(u32, 0x0123), unit.read(win_base + off.dadr0, 2));
    try std.testing.expectEqual(@as(u32, 1), unit.dark);
    try std.testing.expectEqual(@as(u32, 0), unit.outputs);

    unit.write(win_base + off.dacr, 1, field.daoe0);
    unit.write(win_base + off.dadr0, 2, 0x0ABC);
    try std.testing.expectEqual(@as(u32, 1), unit.outputs);
    try std.testing.expectEqual(@as(u16, 0x0ABC), unit.last_code);
}
