//! RA4T1 Trigonometric Function Unit (`TFU = 0x4002_1000`)
//! (R01UH0999EJ0140 Rev.1.40 Ch. 39 & FSP `bsp_tfu.h`; RA8EMU-1600).
//!
//! - Writing `SCDT1` (`+0x14`, f32 radians) computes `SCDT0 = cos(angle)` and `SCDT1 = sin(angle)`.
//! - Writing `ATDT0` (`+0x18`, f32 x) then `ATDT1` (`+0x1C`, f32 y) computes
//!   `ATDT0 = hypot(x, y) / 0.607252935` (CORDIC gain) and `ATDT1 = atan2(y, x)`.
const std = @import("std");

const chip = @import("../../../root.zig");

const registry = chip.periph.registry;

pub const win_base: u32 = 0x4002_1000;
pub const win_size: u32 = 0x20;

pub const ofs = struct {
    pub const trgsts: u32 = 0x08;
    pub const scdt0: u32 = 0x10;
    pub const scdt1: u32 = 0x14;
    pub const atdt0: u32 = 0x18;
    pub const atdt1: u32 = 0x1C;
};

/// Renesas FSP `R_TFU_HYPOT_SCALING_FACTOR` (CORDIC inverse gain K = 0.607252935).
pub const cordic_k: f32 = 0.607252935;

pub const Tfu = struct {
    trgsts: u8 = 0,
    scdt0: u32 = 0,
    scdt1: u32 = 0,
    atdt0: u32 = 0,
    atdt1: u32 = 0,
    ops: u64 = 0,

    pub fn init() Tfu {
        return .{};
    }

    pub fn block(self: *Tfu) registry.Block {
        return .{
            .name = "RA4T1 TFU",
            .base = win_base,
            .size = win_size,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
            .peekFn = readThunk,
        };
    }

    fn readThunk(ctx: *anyopaque, address: u32, width: u3) u32 {
        const self: *const Tfu = @ptrCast(@alignCast(ctx));
        return self.read(address, width);
    }

    fn writeThunk(ctx: *anyopaque, address: u32, width: u3, value: u32) void {
        const self: *Tfu = @ptrCast(@alignCast(ctx));
        self.write(address, width, value);
    }

    pub fn read(self: *const Tfu, address: u32, width: u3) u32 {
        if (width == 0 or address < win_base or address - win_base >= win_size) return 0;
        const val: u32 = switch (address - win_base) {
            ofs.trgsts => self.trgsts,
            ofs.scdt0 => self.scdt0,
            ofs.scdt1 => self.scdt1,
            ofs.atdt0 => self.atdt0,
            ofs.atdt1 => self.atdt1,
            else => 0,
        };
        return switch (width) {
            1 => val & 0xFF,
            2 => val & 0xFFFF,
            else => val,
        };
    }

    pub fn write(self: *Tfu, address: u32, width: u3, value: u32) void {
        if (width == 0 or address < win_base or address - win_base >= win_size) return;
        switch (address - win_base) {
            ofs.scdt0 => self.scdt0 = value,
            ofs.scdt1 => self.computeSinCos(value),
            ofs.atdt0 => self.atdt0 = value,
            ofs.atdt1 => self.computeAtanHypot(value),
            else => {},
        }
    }

    fn computeSinCos(self: *Tfu, raw_angle: u32) void {
        const angle: f32 = @bitCast(raw_angle);
        self.ops +|= 1;
        if (!std.math.isFinite(angle)) {
            self.trgsts = 0x02; // ERRF
            self.scdt0 = raw_angle;
            self.scdt1 = raw_angle;
            return;
        }
        self.trgsts = 0;
        self.scdt0 = @bitCast(@as(f32, @cos(angle)));
        self.scdt1 = @bitCast(@as(f32, @sin(angle)));
    }

    fn computeAtanHypot(self: *Tfu, raw_y: u32) void {
        const x: f32 = @bitCast(self.atdt0);
        const y: f32 = @bitCast(raw_y);
        self.ops +|= 1;
        if (!std.math.isFinite(x) or !std.math.isFinite(y)) {
            self.trgsts = 0x02; // ERRF
            self.atdt1 = raw_y;
            return;
        }
        self.trgsts = 0;
        const hyp: f32 = std.math.hypot(x, y) / cordic_k;
        const ang: f32 = std.math.atan2(y, x);
        self.atdt0 = @bitCast(hyp);
        self.atdt1 = @bitCast(ang);
    }
};

test "RA4T1 TFU computes sin/cos and CORDIC-scaled hypot/atan2 matching FSP bsp_tfu.h" {
    var tfu = Tfu.init();
    const angle: f32 = std.math.pi / 6.0;
    tfu.write(win_base + ofs.scdt1, 4, @bitCast(angle));
    const cos_val: f32 = @bitCast(tfu.read(win_base + ofs.scdt0, 4));
    const sin_val: f32 = @bitCast(tfu.read(win_base + ofs.scdt1, 4));
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), sin_val, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.8660254), cos_val, 1e-5);

    tfu.write(win_base + ofs.atdt0, 4, @bitCast(@as(f32, 3.0)));
    tfu.write(win_base + ofs.atdt1, 4, @bitCast(@as(f32, 4.0)));
    const scaled_hyp: f32 = @bitCast(tfu.read(win_base + ofs.atdt0, 4));
    const atan_val: f32 = @bitCast(tfu.read(win_base + ofs.atdt1, 4));
    try std.testing.expectApproxEqAbs(@as(f32, 5.0), scaled_hyp * cordic_k, 1e-4);
    try std.testing.expectApproxEqAbs(std.math.atan2(@as(f32, 4.0), @as(f32, 3.0)), atan_val, 1e-5);
    try std.testing.expectEqual(@as(u32, 0), tfu.read(win_base + ofs.trgsts, 1));
}
