//! RA4T1 Flash Sequencer (`FACI` command area `0x407E_0000`, Flash I/O registers
//! `0x407F_E000`) and SRAM Control (`SRAM = 0x4000_2000`)
//! (R01UH0999EJ0140 Rev.1.40 Ch. 37 & Ch. 38; RA8EMU-A-71).
const std = @import("std");

const chip = @import("../../../root.zig");

const registry = chip.periph.registry;

const faci_cmd_base: u32 = 0x407E_0000;
const faci_cmd_size: u32 = 0x4;
const faci_reg_base: u32 = 0x407F_E000;
const faci_reg_size: u32 = 0x200;
pub const sram_base: u32 = 0x4000_2000;
pub const sram_size: u32 = 0x100;

const sram_ofs = struct {
    const parioad: u32 = 0x00;
    const sramprcr: u32 = 0x04;
    const sramwtsc: u32 = 0x08;
    const sramprcr2: u32 = 0x0C;
    const eccmode: u32 = 0xC0;
};

const faci_ofs = struct {
    const fastat: u32 = 0x10;
    const faeint: u32 = 0x14;
    const frdyie: u32 = 0x18;
    const fsaddr: u32 = 0x30;
    const feaddr: u32 = 0x34;
    const fstatr: u32 = 0x80;
    const fentryr: u32 = 0x84;
    pub const fsuinitr: u32 = 0x8C;
    pub const fcmdr: u32 = 0xA0;
    const fckmhz: u32 = 0xD0;
};

pub const FlashCtrl = struct {
    fastat: u8 = 0x00,
    faeint: u8 = 0x88,
    frdyie: u8 = 0x00,
    fsaddr: u32 = 0,
    feaddr: u32 = 0,
    fstatr: u32 = 0x0000_8000, // FRDY = 1
    fentryr: u16 = 0,
    fckmhz: u8 = 0x02,
    commands: u32 = 0,
    parioad: u8 = 0,
    sramprcr: u8 = 0,
    sramwtsc: u8 = 0x01,
    sramprcr2: u8 = 0,
    eccmode: u8 = 0,

    pub fn init() FlashCtrl {
        return .{};
    }

    pub fn cmdBlock(self: *FlashCtrl) registry.Block {
        return .{
            .name = "RA4T1 FACI CMD",
            .base = faci_cmd_base,
            .size = faci_cmd_size,
            .context = self,
            .readFn = readCmdThunk,
            .writeFn = writeCmdThunk,
            .peekFn = readCmdThunk,
        };
    }

    pub fn regBlock(self: *FlashCtrl) registry.Block {
        return .{
            .name = "RA4T1 FACI REGS",
            .base = faci_reg_base,
            .size = faci_reg_size,
            .context = self,
            .readFn = readRegThunk,
            .writeFn = writeRegThunk,
            .peekFn = readRegThunk,
        };
    }

    pub fn sramBlock(self: *FlashCtrl) registry.Block {
        return .{
            .name = "RA4T1 SRAM CTRL",
            .base = sram_base,
            .size = sram_size,
            .context = self,
            .readFn = readSramThunk,
            .writeFn = writeSramThunk,
            .peekFn = readSramThunk,
        };
    }

    fn readCmdThunk(_: *anyopaque, _: u32, _: u3) u32 {
        return 0;
    }

    fn writeCmdThunk(ctx: *anyopaque, _: u32, width: u3, _: u32) void {
        if (width == 0) return;
        const self: *FlashCtrl = @ptrCast(@alignCast(ctx));
        self.commands +|= 1;
        self.fastat |= 0x40; // CMDLK on unmodeled program/erase attempt outside ROM
        self.fstatr |= 0x0000_8000;
    }

    fn readRegThunk(ctx: *anyopaque, address: u32, width: u3) u32 {
        const self: *const FlashCtrl = @ptrCast(@alignCast(ctx));
        if (address < faci_reg_base or address - faci_reg_base >= faci_reg_size) return 0;
        const val: u32 = switch (address - faci_reg_base) {
            faci_ofs.fastat => self.fastat,
            faci_ofs.faeint => self.faeint,
            faci_ofs.frdyie => self.frdyie,
            faci_ofs.fsaddr => self.fsaddr,
            faci_ofs.feaddr => self.feaddr,
            faci_ofs.fstatr => self.fstatr,
            faci_ofs.fentryr => self.fentryr,
            faci_ofs.fckmhz => self.fckmhz,
            else => 0,
        };
        return maskWidth(val, width);
    }

    fn writeRegThunk(ctx: *anyopaque, address: u32, width: u3, value: u32) void {
        if (width == 0) return;
        const self: *FlashCtrl = @ptrCast(@alignCast(ctx));
        if (address < faci_reg_base or address - faci_reg_base >= faci_reg_size) return;
        switch (address - faci_reg_base) {
            faci_ofs.faeint => self.faeint = @truncate(value),
            faci_ofs.frdyie => self.frdyie = @truncate(value),
            faci_ofs.fsaddr => self.fsaddr = value,
            faci_ofs.feaddr => self.feaddr = value,
            faci_ofs.fentryr => {
                if ((value >> 8) == 0xAA) self.fentryr = @truncate(value & 0x0081);
            },
            faci_ofs.fckmhz => self.fckmhz = @truncate(value),
            else => {},
        }
    }

    fn readSramThunk(ctx: *anyopaque, address: u32, width: u3) u32 {
        const self: *const FlashCtrl = @ptrCast(@alignCast(ctx));
        if (address < sram_base or address - sram_base >= sram_size) return 0;
        const val: u32 = switch (address - sram_base) {
            sram_ofs.parioad => self.parioad,
            sram_ofs.sramprcr => self.sramprcr,
            sram_ofs.sramwtsc => self.sramwtsc,
            sram_ofs.sramprcr2 => self.sramprcr2,
            sram_ofs.eccmode => self.eccmode,
            else => 0,
        };
        return maskWidth(val, width);
    }

    fn writeSramThunk(ctx: *anyopaque, address: u32, width: u3, value: u32) void {
        if (width == 0) return;
        const self: *FlashCtrl = @ptrCast(@alignCast(ctx));
        if (address < sram_base or address - sram_base >= sram_size) return;
        const b: u8 = @truncate(value);
        switch (address - sram_base) {
            sram_ofs.sramprcr => if ((b >> 1) == 0x78) {
                self.sramprcr = b & 1;
            },
            sram_ofs.parioad => if ((self.sramprcr & 1) != 0) {
                self.parioad = b & 1;
            },
            sram_ofs.sramprcr2 => if ((b >> 1) == 0x78) {
                self.sramprcr2 = b & 1;
            },
            sram_ofs.sramwtsc => if ((self.sramprcr2 & 1) != 0) {
                self.sramwtsc = b & 1;
            },
            sram_ofs.eccmode => self.eccmode = b & 3,
            else => {},
        }
    }
};

fn maskWidth(value: u32, width: u3) u32 {
    return switch (width) {
        0 => 0,
        1 => value & 0xFF,
        2 => value & 0xFFFF,
        else => value,
    };
}

const fc = @This();

test "FACI reports ready and SRAMWTSC requires SRAMPRCR2 key 0x78" {
    var unit = fc.FlashCtrl.init();
    const regs = unit.regBlock();
    const cmd = unit.cmdBlock();
    const sram = unit.sramBlock();

    const got_fstatr = regs.readFn(regs.context, fc.faci_reg_base + fc.faci_ofs.fstatr, 4);
    try std.testing.expectEqual(@as(u32, 0x0000_8000), got_fstatr);
    cmd.writeFn(cmd.context, fc.faci_cmd_base, 1, 0xE8);
    try std.testing.expectEqual(@as(u32, 1), unit.commands);

    try std.testing.expectEqual(@as(u32, 1), sram.readFn(sram.context, fc.sram_base + fc.sram_ofs.sramwtsc, 1));
    sram.writeFn(sram.context, fc.sram_base + fc.sram_ofs.sramwtsc, 1, 0);
    try std.testing.expectEqual(@as(u32, 1), sram.readFn(sram.context, fc.sram_base + fc.sram_ofs.sramwtsc, 1));

    sram.writeFn(sram.context, fc.sram_base + fc.sram_ofs.sramprcr2, 1, (0x78 << 1) | 1);
    sram.writeFn(sram.context, fc.sram_base + fc.sram_ofs.sramwtsc, 1, 0);
    try std.testing.expectEqual(@as(u32, 0), sram.readFn(sram.context, fc.sram_base + fc.sram_ofs.sramwtsc, 1));
}

test "FACI registers round-trip FAEINT, FRDYIE, FSADDR, FEADDR, FCKMHZ and width masks" {
    var unit = fc.FlashCtrl.init();
    const regs = unit.regBlock();

    regs.writeFn(regs.context, fc.faci_reg_base + fc.faci_ofs.faeint, 1, 0xA5);
    regs.writeFn(regs.context, fc.faci_reg_base + fc.faci_ofs.frdyie, 1, 0x01);
    regs.writeFn(regs.context, fc.faci_reg_base + fc.faci_ofs.fsaddr, 4, 0x0001_2340);
    regs.writeFn(regs.context, fc.faci_reg_base + fc.faci_ofs.feaddr, 4, 0x0001_27FF);
    regs.writeFn(regs.context, fc.faci_reg_base + fc.faci_ofs.fckmhz, 1, 50);

    try std.testing.expectEqual(@as(u32, 0xA5), regs.readFn(regs.context, fc.faci_reg_base + fc.faci_ofs.faeint, 1));
    try std.testing.expectEqual(@as(u32, 0x01), regs.readFn(regs.context, fc.faci_reg_base + fc.faci_ofs.frdyie, 1));
    try std.testing.expectEqual(@as(u32, 0x0001_2340), regs.readFn(regs.context, fc.faci_reg_base + fc.faci_ofs.fsaddr, 4));
    try std.testing.expectEqual(@as(u32, 0x2340), regs.readFn(regs.context, fc.faci_reg_base + fc.faci_ofs.fsaddr, 2));
    try std.testing.expectEqual(@as(u32, 0x0001_27FF), regs.readFn(regs.context, fc.faci_reg_base + fc.faci_ofs.feaddr, 4));
    try std.testing.expectEqual(@as(u32, 50), regs.readFn(regs.context, fc.faci_reg_base + fc.faci_ofs.fckmhz, 1));
}

test "FACI FENTRYR enforces key 0xAA and masks to 0x0081" {
    var unit = fc.FlashCtrl.init();
    const regs = unit.regBlock();

    // Wrong key is ignored.
    regs.writeFn(regs.context, fc.faci_reg_base + fc.faci_ofs.fentryr, 2, 0x5581);
    try std.testing.expectEqual(@as(u32, 0), regs.readFn(regs.context, fc.faci_reg_base + fc.faci_ofs.fentryr, 2));

    // Correct key 0xAA updates bits 7 and 0 only.
    regs.writeFn(regs.context, fc.faci_reg_base + fc.faci_ofs.fentryr, 2, 0xAAFF);
    try std.testing.expectEqual(@as(u32, 0x0081), regs.readFn(regs.context, fc.faci_reg_base + fc.faci_ofs.fentryr, 2));
}

test "FACI SRAMPRCR gates PARIOAD with key 0x78 and ECCMODE masks to 2 bits" {
    var unit = fc.FlashCtrl.init();
    const sram = unit.sramBlock();

    // Locked PARIOAD ignores writes until SRAMPRCR unlocked with key 0x78.
    sram.writeFn(sram.context, fc.sram_base + fc.sram_ofs.parioad, 1, 1);
    try std.testing.expectEqual(@as(u32, 0), sram.readFn(sram.context, fc.sram_base + fc.sram_ofs.parioad, 1));

    sram.writeFn(sram.context, fc.sram_base + fc.sram_ofs.sramprcr, 1, (0x78 << 1) | 1);
    sram.writeFn(sram.context, fc.sram_base + fc.sram_ofs.parioad, 1, 0xFF);
    try std.testing.expectEqual(@as(u32, 1), sram.readFn(sram.context, fc.sram_base + fc.sram_ofs.parioad, 1));

    sram.writeFn(sram.context, fc.sram_base + fc.sram_ofs.eccmode, 1, 0xFF);
    try std.testing.expectEqual(@as(u32, 3), sram.readFn(sram.context, fc.sram_base + fc.sram_ofs.eccmode, 1));
}

test "FACI zero-width and out-of-window accesses are no-ops and commands saturate with CMDLK" {
    var unit = fc.FlashCtrl.init();
    const cmd = unit.cmdBlock();
    const regs = unit.regBlock();
    const sram = unit.sramBlock();

    regs.writeFn(regs.context, fc.faci_reg_base + fc.faci_ofs.fsaddr, 0, 0xDEAD_BEEF);
    sram.writeFn(sram.context, fc.sram_base + fc.sram_ofs.eccmode, 0, 3);
    cmd.writeFn(cmd.context, fc.faci_cmd_base, 0, 0xE8);
    try std.testing.expectEqual(@as(u32, 0), unit.fsaddr);
    try std.testing.expectEqual(@as(u8, 0), unit.eccmode);
    try std.testing.expectEqual(@as(u32, 0), unit.commands);
    try std.testing.expectEqual(@as(u32, 0), regs.readFn(regs.context, fc.faci_reg_base + fc.faci_ofs.fstatr, 0));
    try std.testing.expectEqual(@as(u32, 0), sram.readFn(sram.context, fc.sram_base + fc.sram_ofs.sramwtsc, 0));

    // Out-of-window accesses return 0 and do not mutate state.
    try std.testing.expectEqual(@as(u32, 0), regs.readFn(regs.context, fc.faci_reg_base - 4, 4));
    try std.testing.expectEqual(@as(u32, 0), sram.readFn(sram.context, fc.sram_base + fc.sram_size, 1));
    try std.testing.expectEqual(@as(u32, 0), cmd.readFn(cmd.context, fc.faci_cmd_base, 1));

    unit.commands = std.math.maxInt(u32);
    cmd.writeFn(cmd.context, fc.faci_cmd_base, 1, 0xE8);
    try std.testing.expectEqual(std.math.maxInt(u32), unit.commands);
    try std.testing.expectEqual(@as(u32, 0x40), regs.readFn(regs.context, fc.faci_reg_base + fc.faci_ofs.fastat, 1));
}
