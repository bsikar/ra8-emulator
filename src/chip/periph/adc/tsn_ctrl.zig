//! TSN control register (HUM Ch 55.2.1 "TSCR", p 3498).
//!
//! The on-die temperature sensor control window sits at 0x4023_5000 behind
//! MSTPD22. Its single 8-bit register, TSCR, enables the sensor (TSEN, bit 7)
//! and routes its output to ADC_B channel 0x64 (TSOE, bit 4). Reserved bits
//! read as zero.
const periph = @import("../registry.zig");

/// R_TSN_CTRL window geometry.
pub const win_base: u32 = 0x4023_5000;
pub const win_span: u32 = 0x4;

pub const off = struct {
    pub const tscr: u32 = 0x00;
};

/// TSCR bit masks (HUM Ch 55.2.1 p 3498).
pub const field = struct {
    pub const tsoe: u8 = 1 << 4;
    pub const tsen: u8 = 1 << 7;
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

    pub fn read(self: *TsnCtrl, address: u32, width: u3) u32 {
        _ = width;
        const offset = address -% win_base;
        if (offset != off.tscr) return 0;
        return self.tscr;
    }

    pub fn write(self: *TsnCtrl, address: u32, width: u3, value: u32) void {
        _ = width;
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
        };
    }
};

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *TsnCtrl = @ptrCast(@alignCast(context));
    return self.read(address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *TsnCtrl = @ptrCast(@alignCast(context));
    self.write(address, width, value);
}
