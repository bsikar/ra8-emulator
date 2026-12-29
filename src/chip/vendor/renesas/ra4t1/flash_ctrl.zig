//! RA4T1 Flash Sequencer (`FACI` command area `0x407E_0000`, Flash I/O registers
//! `0x407F_E000`) and SRAM Control (`SRAM = 0x4000_2000`)
//! (R01UH0999EJ0140 Rev.1.40 Ch. 37 & Ch. 38; RA8EMU-A-71, RA8EMU-1600).
//!
//! Models real FACI HP Code/Data Flash program (`0xE8`), block erase (`0x20`),
//! blank check (`0x71`), status clear (`0x50`), and forced stop (`0xB3`) against
//! guest `Store` via `Guest.program`/`Guest.read`, plus SRAM0 SEC-DED ECC hook.
const std = @import("std");

const chip = @import("../../../root.zig");
const ra4_events = @import("events.zig");
const sram_ctrl = @import("sram_ctrl.zig");

const Guest = chip.core.cpu.memory.guest.Guest;
const registry = chip.periph.registry;
const sram_ecc_hook = chip.core.cpu.memory.sram_ecc;
const syndrome = chip.periph.sram.syndrome;

pub const faci_cmd_base: u32 = 0x407E_0000;
const faci_cmd_size: u32 = 0x4;
pub const faci_reg_base: u32 = 0x407F_E000;
const faci_reg_size: u32 = 0x200;
pub const sram_base: u32 = sram_ctrl.win_base;
pub const sram_size: u32 = sram_ctrl.win_size;
pub const sram_ofs = sram_ctrl.ofs;

const code_flash_base: u32 = 0x0000_0000;
const code_flash_size: u32 = 256 * 1024;
const data_flash_base: u32 = 0x0800_0000;
const data_flash_size: u32 = 4 * 1024;

pub const faci_ofs = struct {
    pub const fastat: u32 = 0x10;
    pub const faeint: u32 = 0x14;
    pub const frdyie: u32 = 0x18;
    pub const fsaddr: u32 = 0x30;
    pub const feaddr: u32 = 0x34;
    pub const fmeprot: u32 = 0x44;
    pub const fstatr: u32 = 0x80;
    pub const fentryr: u32 = 0x84;
    pub const fsuinitr: u32 = 0x8C;
    pub const fcmdr: u32 = 0xA0;
    pub const fbccnt: u32 = 0xD0;
    pub const fbcstat: u32 = 0xD4;
    pub const fpckar: u32 = 0xE4;
};

const CmdPhase = enum(u8) {
    idle,
    prog_count,
    prog_data,
    confirm_prog,
    confirm_erase,
    confirm_blank,
};

pub const FlashCtrl = struct {
    fastat: u8 = 0x00,
    faeint: u8 = 0x88,
    frdyie: u8 = 0x00,
    fsaddr: u32 = 0,
    feaddr: u32 = 0,
    fmeprot: u16 = 0x0001,
    fstatr: u32 = 0x0000_8000, // FRDY = 1
    fentryr: u16 = 0,
    fsuinitr: u16 = 0,
    fcmdr: u16 = 0,
    fbccnt: u8 = 0,
    fbcstat: u8 = 0,
    fpckar: u16 = 0,
    phase: CmdPhase = .idle,
    prog_expected: u16 = 0,
    prog_filled: u16 = 0,
    prog_buf: [128]u8 = @splat(0xFF),
    commands: u32 = 0,
    programs: u32 = 0,
    erases: u32 = 0,
    parioad: u8 = 0,
    sramprcr: u8 = 0,
    sramwtsc: u8 = 0x01,
    sramprcr2: u8 = 0,
    eccmode: u8 = 0,
    ecc2sts: u8 = 0,
    ecc1stsen: u8 = 0,
    ecc1sts: u8 = 0,
    eccprcr: u8 = 0,
    eccprcr2: u8 = 0,
    eccetst: u8 = 0,
    eccoad: u8 = 0,
    ecc_active: bool = false,
    ecc_table: syndrome.Table = .{},
    due: ra4_events.Due = .{},
    memory: ?Guest = null,

    pub fn init() FlashCtrl {
        return .{};
    }

    pub fn takeEvents(self: *FlashCtrl) ra4_events.Due {
        return self.due.take();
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

    pub fn sramEccHook(self: *FlashCtrl) sram_ecc_hook.Hook {
        return sram_ctrl.hookFor(FlashCtrl, self);
    }

    fn readCmdThunk(_: *anyopaque, _: u32, _: u3) u32 {
        return 0;
    }

    fn writeCmdThunk(ctx: *anyopaque, _: u32, width: u3, value: u32) void {
        if (width == 0) return;
        const self: *FlashCtrl = @ptrCast(@alignCast(ctx));
        self.commands +|= 1;
        self.handleCmd(width, value);
    }

    fn handleCmd(self: *FlashCtrl, width: u3, value: u32) void {
        const byte: u8 = @truncate(value);
        if (self.phase == .idle) {
            self.startCmd(byte);
            return;
        }
        switch (self.phase) {
            .prog_count => self.setProgCount(byte),
            .prog_data => self.pushProgData(width, value),
            .confirm_prog => self.confirmOp(byte, .confirm_prog),
            .confirm_erase => self.confirmOp(byte, .confirm_erase),
            .confirm_blank => self.confirmOp(byte, .confirm_blank),
            .idle => {},
        }
    }

    fn startCmd(self: *FlashCtrl, cmd: u8) void {
        self.fcmdr = (@as(u16, cmd) << 8) | (self.fcmdr >> 8);
        if (cmd == 0x50 or cmd == 0xB3) {
            self.fastat &= ~@as(u8, 0xD8);
            self.fstatr &= ~@as(u32, 0x0000_7000);
            self.fstatr |= 0x0000_8000;
            self.phase = .idle;
            return;
        }
        if (self.fentryr == 0 or (self.fastat & 0x40) != 0) {
            self.lockError();
            return;
        }
        self.phase = switch (cmd) {
            0xE8 => .prog_count,
            0x20 => .confirm_erase,
            0x71 => .confirm_blank,
            else => {
                self.lockError();
                return;
            },
        };
        self.prog_filled = 0;
        self.prog_expected = 0;
    }

    fn setProgCount(self: *FlashCtrl, count_hw: u8) void {
        const bytes: u16 = @as(u16, count_hw) * 2;
        if (bytes == 0 or bytes > self.prog_buf.len) {
            self.lockError();
            return;
        }
        self.prog_expected = bytes;
        self.prog_filled = 0;
        self.phase = .prog_data;
    }

    fn pushProgData(self: *FlashCtrl, width: u3, value: u32) void {
        const n: u16 = if (width == 1) 1 else if (width == 2) 2 else 4;
        var i: u16 = 0;
        while (i < n and self.prog_filled < self.prog_expected) : (i += 1) {
            self.prog_buf[self.prog_filled] = @truncate(value >> @intCast(i * 8));
            self.prog_filled += 1;
        }
        if (self.prog_filled >= self.prog_expected) self.phase = .confirm_prog;
    }

    fn confirmOp(self: *FlashCtrl, cmd: u8, kind: CmdPhase) void {
        self.phase = .idle;
        if (cmd != 0xD0) {
            self.lockError();
            return;
        }
        const ok = switch (kind) {
            .confirm_prog => self.execProgram(),
            .confirm_erase => self.execErase(),
            .confirm_blank => self.execBlankCheck(),
            else => false,
        };
        if (!ok) {
            self.lockError();
            return;
        }
        self.fstatr |= 0x0000_8000;
        if ((self.frdyie & 0x01) != 0) self.due.push(ra4_events.id.fcu_frdyi);
    }

    fn validRange(self: *const FlashCtrl, addr: u32, len: u32) bool {
        if ((self.fentryr & 0x0001) != 0) {
            return addr >= code_flash_base and @as(u64, addr) + len <= code_flash_base + code_flash_size;
        }
        if ((self.fentryr & 0x0080) != 0) {
            return addr >= data_flash_base and @as(u64, addr) + len <= data_flash_base + data_flash_size;
        }
        return false;
    }

    fn execProgram(self: *FlashCtrl) bool {
        const mem = self.memory orelse return false;
        const len: u32 = self.prog_expected;
        if (len == 0 or !self.validRange(self.fsaddr, len)) return false;
        mem.program(self.fsaddr, self.prog_buf[0..len]) catch return false;
        self.programs +|= 1;
        return true;
    }

    fn execErase(self: *FlashCtrl) bool {
        const mem = self.memory orelse return false;
        const is_code = (self.fentryr & 0x0001) != 0;
        const blk_size: u32 = if (is_code) (if (self.fsaddr < 0x10000) 8 * 1024 else 32 * 1024) else 64;
        const base = self.fsaddr & ~(blk_size - 1);
        if (!self.validRange(base, blk_size)) return false;
        const ff: [64]u8 = @splat(0xFF);
        var off: u32 = 0;
        while (off < blk_size) : (off += ff.len) {
            mem.program(base + off, &ff) catch return false;
        }
        self.erases +|= 1;
        return true;
    }

    fn execBlankCheck(self: *FlashCtrl) bool {
        const mem = self.memory orelse return false;
        if (self.feaddr < self.fsaddr) return false;
        const len = self.feaddr - self.fsaddr + 1;
        if (!self.validRange(self.fsaddr, len)) return false;
        var buf: [64]u8 = undefined;
        var off: u32 = 0;
        var non_blank = false;
        while (off < len and !non_blank) {
            const chunk = @min(len - off, @as(u32, buf.len));
            mem.read(self.fsaddr + off, buf[0..chunk]) catch return false;
            for (buf[0..chunk]) |b| {
                if (b != 0xFF) non_blank = true;
            }
            off += chunk;
        }
        self.fbcstat = if (non_blank) 1 else 0;
        return true;
    }

    fn lockError(self: *FlashCtrl) void {
        self.phase = .idle;
        self.fastat |= 0x40; // CMDLK
        self.fstatr |= 0x0000_C000; // ILGLERR | FRDY
        if (self.faeint != 0) self.due.push(ra4_events.id.fcu_fiferr);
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
            faci_ofs.fmeprot => self.fmeprot,
            faci_ofs.fstatr => self.fstatr,
            faci_ofs.fentryr => self.fentryr,
            faci_ofs.fsuinitr => self.fsuinitr,
            faci_ofs.fcmdr => self.fcmdr,
            faci_ofs.fbccnt => self.fbccnt,
            faci_ofs.fbcstat => self.fbcstat,
            faci_ofs.fpckar => self.fpckar,
            else => 0,
        };
        return maskWidth(val, width);
    }

    fn writeRegThunk(ctx: *anyopaque, address: u32, width: u3, value: u32) void {
        if (width == 0) return;
        const self: *FlashCtrl = @ptrCast(@alignCast(ctx));
        if (address < faci_reg_base or address - faci_reg_base >= faci_reg_size) return;
        switch (address - faci_reg_base) {
            faci_ofs.fastat => self.fastat &= @truncate(value),
            faci_ofs.faeint => self.faeint = @truncate(value),
            faci_ofs.frdyie => self.frdyie = @truncate(value),
            faci_ofs.fsaddr => self.fsaddr = value,
            faci_ofs.feaddr => self.feaddr = value,
            faci_ofs.fmeprot => if ((value >> 8) == 0xD9) {
                self.fmeprot = @truncate(value & 0x0001);
            },
            faci_ofs.fentryr => if ((value >> 8) == 0xAA) {
                self.fentryr = @truncate(value & 0x0081);
                if (self.fentryr == 0) self.phase = .idle;
            },
            faci_ofs.fsuinitr => if ((value >> 8) == 0x2D) {
                self.fsuinitr = @truncate(value & 0x0001);
            },
            faci_ofs.fbccnt => self.fbccnt = @truncate(value & 0x01),
            faci_ofs.fpckar => if ((value >> 8) == 0x1E) {
                self.fpckar = @truncate(value & 0x00FF);
            },
            else => {},
        }
    }

    fn readSramThunk(ctx: *anyopaque, address: u32, width: u3) u32 {
        const self: *const FlashCtrl = @ptrCast(@alignCast(ctx));
        return sram_ctrl.readReg(self, address, width);
    }

    fn writeSramThunk(ctx: *anyopaque, address: u32, width: u3, value: u32) void {
        const self: *FlashCtrl = @ptrCast(@alignCast(ctx));
        sram_ctrl.writeReg(self, address, width, value);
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

test "FACI programs, blank-checks, and erases Data Flash and Code Flash against Store" {
    var store = try chip.core.cpu.memory.store.Store.initFor(null, chip.core.machine.catalog.ra4t1.memory);
    defer store.deinit();
    const guest = (Guest{ .store = &store }).asInitiator(.cpu0);
    const ff: [64]u8 = @splat(0xFF);
    try guest.program(0x0800_0000, &ff);

    var unit = fc.FlashCtrl.init();
    unit.memory = guest;
    const reg = unit.regBlock();
    const cmd = unit.cmdBlock();

    reg.writeFn(reg.context, fc.faci_reg_base + fc.faci_ofs.fentryr, 2, 0xAA80);
    reg.writeFn(reg.context, fc.faci_reg_base + fc.faci_ofs.frdyie, 1, 1);
    reg.writeFn(reg.context, fc.faci_reg_base + fc.faci_ofs.fsaddr, 4, 0x0800_0000);
    reg.writeFn(reg.context, fc.faci_reg_base + fc.faci_ofs.feaddr, 4, 0x0800_003F);
    cmd.writeFn(cmd.context, fc.faci_cmd_base, 1, 0x71);
    cmd.writeFn(cmd.context, fc.faci_cmd_base, 1, 0xD0);
    try std.testing.expectEqual(@as(u32, 0), reg.readFn(reg.context, fc.faci_reg_base + fc.faci_ofs.fbcstat, 1));
    try std.testing.expectEqualSlices(u16, &.{ra4_events.id.fcu_frdyi}, unit.takeEvents().slice());

    reg.writeFn(reg.context, fc.faci_reg_base + fc.faci_ofs.fsaddr, 4, 0x0800_0010);
    cmd.writeFn(cmd.context, fc.faci_cmd_base, 1, 0xE8);
    cmd.writeFn(cmd.context, fc.faci_cmd_base, 1, 0x02);
    cmd.writeFn(cmd.context, fc.faci_cmd_base, 2, 0xBEEF);
    cmd.writeFn(cmd.context, fc.faci_cmd_base, 2, 0xCAFE);
    cmd.writeFn(cmd.context, fc.faci_cmd_base, 1, 0xD0);
    try std.testing.expectEqual(@as(u32, 0xCAFE_BEEF), try guest.readWord(0x0800_0010));

    reg.writeFn(reg.context, fc.faci_reg_base + fc.faci_ofs.fsaddr, 4, 0x0800_0000);
    reg.writeFn(reg.context, fc.faci_reg_base + fc.faci_ofs.feaddr, 4, 0x0800_003F);
    cmd.writeFn(cmd.context, fc.faci_cmd_base, 1, 0x71);
    cmd.writeFn(cmd.context, fc.faci_cmd_base, 1, 0xD0);
    try std.testing.expectEqual(@as(u32, 1), reg.readFn(reg.context, fc.faci_reg_base + fc.faci_ofs.fbcstat, 1));

    cmd.writeFn(cmd.context, fc.faci_cmd_base, 1, 0x20);
    cmd.writeFn(cmd.context, fc.faci_cmd_base, 1, 0xD0);
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFFF), try guest.readWord(0x0800_0010));
}

test "FACI outside P/E mode sets CMDLK and SRAM ECC hook detects syndrome corruption" {
    var store = try chip.core.cpu.memory.store.Store.initFor(null, chip.core.machine.catalog.ra4t1.memory);
    defer store.deinit();
    var unit = fc.FlashCtrl.init();
    unit.memory = Guest{ .store = &store };
    store.sram_ecc = unit.sramEccHook();

    const reg = unit.regBlock();
    const cmd = unit.cmdBlock();
    cmd.writeFn(cmd.context, fc.faci_cmd_base, 1, 0x20);
    try std.testing.expect((reg.readFn(reg.context, fc.faci_reg_base + fc.faci_ofs.fastat, 1) & 0x40) != 0);
    cmd.writeFn(cmd.context, fc.faci_cmd_base, 1, 0x50);
    try std.testing.expectEqual(@as(u32, 0), reg.readFn(reg.context, fc.faci_reg_base + fc.faci_ofs.fastat, 1) & 0x40);

    const sram = unit.sramBlock();
    sram.writeFn(sram.context, fc.sram_base + fc.sram_ofs.eccmode, 1, 3);
    sram.writeFn(sram.context, fc.sram_base + fc.sram_ofs.ecc1stsen, 1, 1);
    const guest = (Guest{ .store = &store }).asInitiator(.cpu0);
    try guest.writeWord(0x2000_0000, 0x1122_3344);
    try guest.writeWord(0x2000_0004, 0x5566_7788);
    sram.writeFn(sram.context, fc.sram_base + fc.sram_ofs.eccetst, 1, 1);
    var syn: [1]u8 = undefined;
    try guest.read(0x2000_0000, &syn);
    try guest.write(0x2000_0000, &.{syn[0] ^ 0x01});
    sram.writeFn(sram.context, fc.sram_base + fc.sram_ofs.eccetst, 1, 0);
    _ = try guest.readWord(0x2000_0000);
    try std.testing.expect((sram.readFn(sram.context, fc.sram_base + fc.sram_ofs.ecc1sts, 1) & 1) != 0);

    sram.writeFn(sram.context, fc.sram_base + fc.sram_ofs.eccetst, 1, 1);
    try guest.write(0x2000_0000, &.{syn[0] ^ 0x03});
    sram.writeFn(sram.context, fc.sram_base + fc.sram_ofs.eccetst, 1, 0);
    _ = try guest.readWord(0x2000_0000);
    try std.testing.expect((sram.readFn(sram.context, fc.sram_base + fc.sram_ofs.ecc2sts, 1) & 1) != 0);
}
