//! RA4T1 12-bit Digital-to-Analog Converter (`DAC12 = 0x4017_1000`)
//! (R01UH0999EJ0140 Rev.1.40 Ch. 35; RA8EMU-1600).
const std = @import("std");

const chip = @import("../../../root.zig");

const registry = chip.periph.registry;

pub const win_base: u32 = 0x4017_1000;
pub const win_size: u32 = 0x100;

pub const ofs = struct {
    pub const dadr0: u32 = 0x00;
    pub const dadr1: u32 = 0x02;
    pub const dacr: u32 = 0x04;
    pub const dadpr: u32 = 0x05;
    pub const daadscr: u32 = 0x06;
    pub const davrefcr: u32 = 0x07;
    pub const daampcr: u32 = 0x08;
    pub const dapc: u32 = 0x09;
    pub const daaswcr: u32 = 0x1C;
};

pub const Dac12 = struct {
    dadr: [2]u16 = .{ 0, 0 },
    dacr: u8 = 0x1F,
    dadpr: u8 = 0x00,
    daadscr: u8 = 0x00,
    davrefcr: u8 = 0x00,
    daampcr: u8 = 0x00,
    dapc: u8 = 0x00,
    daaswcr: u8 = 0x00,
    conversions: u64 = 0,

    pub fn init() Dac12 {
        return .{};
    }

    pub fn block(self: *Dac12) registry.Block {
        return .{
            .name = "RA4T1 DAC12",
            .base = win_base,
            .size = win_size,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
            .peekFn = readThunk,
        };
    }

    pub fn channelEnabled(self: *const Dac12, ch: u1) bool {
        const bit: u8 = if (ch == 0) (1 << 6) else (1 << 7);
        return (self.dacr & bit) != 0;
    }

    pub fn outputCode(self: *const Dac12, ch: u1) u12 {
        if (!self.channelEnabled(ch)) return 0;
        const raw = self.dadr[ch];
        return if ((self.dadpr & 0x80) != 0) @truncate(raw >> 4) else @truncate(raw & 0x0FFF);
    }

    pub fn outputMillivolts(self: *const Dac12, ch: u1, vref_mv: u32) u32 {
        return (@as(u32, self.outputCode(ch)) * vref_mv) / 4095;
    }

    pub fn triggerConversion(self: *Dac12) void {
        if (self.channelEnabled(0) or self.channelEnabled(1)) self.conversions +|= 1;
    }

    fn readThunk(ctx: *anyopaque, address: u32, width: u3) u32 {
        const self: *const Dac12 = @ptrCast(@alignCast(ctx));
        return self.read(address, width);
    }

    fn writeThunk(ctx: *anyopaque, address: u32, width: u3, value: u32) void {
        const self: *Dac12 = @ptrCast(@alignCast(ctx));
        self.write(address, width, value);
    }

    pub fn read(self: *const Dac12, address: u32, width: u3) u32 {
        if (width == 0 or address < win_base or address - win_base >= win_size) return 0;
        const off = address - win_base;
        const val: u32 = switch (off) {
            ofs.dadr0 => self.dadr[0],
            ofs.dadr0 + 1 => self.dadr[0] >> 8,
            ofs.dadr1 => self.dadr[1],
            ofs.dadr1 + 1 => self.dadr[1] >> 8,
            ofs.dacr => self.dacr,
            ofs.dadpr => self.dadpr,
            ofs.daadscr => self.daadscr,
            ofs.davrefcr => self.davrefcr,
            ofs.daampcr => self.daampcr,
            ofs.dapc => self.dapc,
            ofs.daaswcr => self.daaswcr,
            else => 0,
        };
        return if (width == 1) val & 0xFF else val & 0xFFFF;
    }

    pub fn write(self: *Dac12, address: u32, width: u3, value: u32) void {
        if (width == 0 or address < win_base or address - win_base >= win_size) return;
        const off = address - win_base;
        switch (off) {
            ofs.dadr0 => {
                self.dadr[0] = @truncate(value);
                if (self.channelEnabled(0)) self.conversions +|= 1;
            },
            ofs.dadr1 => {
                self.dadr[1] = @truncate(value);
                if (self.channelEnabled(1)) self.conversions +|= 1;
            },
            ofs.dacr => self.dacr = (@as(u8, @truncate(value)) & 0xE0) | 0x1F,
            ofs.dadpr => self.dadpr = @as(u8, @truncate(value)) & 0x80,
            ofs.daadscr => self.daadscr = @as(u8, @truncate(value)) & 0x80,
            ofs.davrefcr => self.davrefcr = @as(u8, @truncate(value)) & 0x07,
            ofs.daampcr => self.daampcr = @as(u8, @truncate(value)) & 0xC0,
            ofs.dapc => self.dapc = @as(u8, @truncate(value)) & 0x01,
            ofs.daaswcr => self.daaswcr = @as(u8, @truncate(value)) & 0xC0,
            else => {},
        }
    }
};

test "DAC12 supports right/left justification, DAOE0 gating, and millivolt output" {
    var dac = Dac12.init();
    dac.write(win_base + ofs.dadr0, 2, 2048);
    try std.testing.expectEqual(@as(u12, 0), dac.outputCode(0));

    dac.write(win_base + ofs.dacr, 1, 0x40); // DAOE0
    try std.testing.expectEqual(@as(u12, 2048), dac.outputCode(0));
    try std.testing.expectEqual(@as(u32, 1650), dac.outputMillivolts(0, 3300));

    dac.write(win_base + ofs.dadpr, 1, 0x80); // left-justified
    dac.write(win_base + ofs.dadr0, 2, 0x8000);
    try std.testing.expectEqual(@as(u12, 0x800), dac.outputCode(0));
}
