//! SPMON Hardware Stack Pointer Monitor at 0x4000_0D00 (ra8_hal/regs/mpu.zig).
//!
//! Note: RA8D2/RA8P1 silicon relies on Armv8-M MSPLIM/PSPLIM and maps
//! MMPUENCEU at 0x4000_0D00 (HUM Ch 16), while ra8_hal/regs/mpu.zig declares
//! `ra8_mpu_spmon_base_addr = 0x4000_0D00`. This block claims 0x4000_0D00..0x4000_0D20
//! cleanly between MMPU's two non-overlapping windows and models the MSP/PSP
//! stack monitor registers:
//!
//!   +0x00 MSPMPUOAD  (16b, KEY=0xA5, OAD b0: 0=NMI, 1=Reset)
//!   +0x04 MSPMPUCTL  (16b, ENABLE b0, ERROR b8 W0C)
//!   +0x06 MSPMPUPT   (16b, KEY=0xA5, PROTECT b0)
//!   +0x08 MSPMPUSA   (32b, stack start address, 8B aligned)
//!   +0x0C MSPMPUEA   (32b, stack end address, low 3 bits = 1)
//!   +0x10..+0x1F     PSPMPUOAD..PSPMPUEA (identical layout for PSP)
const std = @import("std");

const lanes = @import("lanes.zig");
const periph = @import("registry.zig");

const chip_root = @import("../root.zig");

pub const win_base: u32 = 0x4000_0D00;
pub const win_span: u32 = 0x20;

pub const key_mask: u16 = 0xFF00;
pub const key_value: u16 = 0xA500;

pub const off = struct {
    pub const msp_oad: u32 = 0x00;
    pub const msp_ctl: u32 = 0x04;
    pub const msp_pt: u32 = 0x06;
    pub const msp_sa: u32 = 0x08;
    pub const msp_ea: u32 = 0x0C;
    pub const psp_oad: u32 = 0x10;
    pub const psp_ctl: u32 = 0x14;
    pub const psp_pt: u32 = 0x16;
    pub const psp_sa: u32 = 0x18;
    pub const psp_ea: u32 = 0x1C;
};

pub const ctl = struct {
    pub const enable: u16 = 0x0001;
    pub const err: u16 = 0x0100;
};

pub const Stack = enum(u1) { msp = 0, psp = 1 };

pub const Bank = struct {
    /// OAD bit: false = NMI, true = reset on violation.
    oad_reset: bool = false,
    enabled: bool = false,
    err: bool = false,
    protected: bool = false,
    start: u32 = 0,
    end: u32 = 0x0000_0007,

    pub fn ctlWord(self: *const Bank) u16 {
        return @as(u16, @intFromBool(self.enabled)) | (if (self.err) ctl.err else 0);
    }
};

pub const Spmon = struct {
    banks: [2]Bank = .{ .{}, .{} },
    stores: u32 = 0,
    bad_keys: u32 = 0,
    dropped_protected: u32 = 0,
    violations: u32 = 0,
    last_fault_sp: u32 = 0,
    reset_requested: bool = false,

    pub fn init() Spmon {
        return .{};
    }

    pub fn quiet(self: *const Spmon) bool {
        return self.stores == 0 and self.bad_keys == 0 and
            self.dropped_protected == 0 and self.violations == 0;
    }

    /// Check `sp` against the enabled MSP or PSP stack bounds.
    pub fn checkSp(self: *Spmon, which: Stack, sp: u32) bool {
        const bank = &self.banks[@backingInt(which)];
        if (!bank.enabled) return true;
        if (sp >= bank.start and sp <= bank.end) return true;
        bank.err = true;
        self.violations +%= 1;
        self.last_fault_sp = sp;
        if (bank.oad_reset) self.reset_requested = true;
        return false;
    }

    pub fn read(self: *const Spmon, address: u32, width: u3) u32 {
        const offset = address -% win_base;
        if (width == 0 or offset >= win_span) return 0;
        const bank_idx: usize = @intCast(offset / 0x10);
        const rel = offset % 0x10;
        const word = readBankWord(&self.banks[bank_idx], lanes.word(rel));
        return lanes.part(word, lanes.lane(rel), width);
    }

    pub fn write(self: *Spmon, address: u32, width: u3, value: u32) void {
        const offset = address -% win_base;
        if (width == 0 or offset >= win_span) return;
        const bank_idx: usize = @intCast(offset / 0x10);
        const rel = offset % 0x10;
        self.writeBank(&self.banks[bank_idx], rel, width, value);
    }

    pub fn block(self: *Spmon) periph.Block {
        return .{
            .name = "SPMON",
            .base = win_base,
            .size = win_span,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
            .peekFn = readThunk,
        };
    }

    fn writeBank(self: *Spmon, bank: *Bank, rel: u32, width: u3, value: u32) void {
        switch (rel) {
            0x00 => self.writeOad(bank, width, @truncate(value)),
            0x04 => self.writeCtl(bank, width, @truncate(value)),
            0x06 => self.writePt(bank, width, @truncate(value)),
            0x08 => self.writeBound(&bank.start, bank.protected, rel, width, value, 0xFFFF_FFF8, 0),
            0x0C => self.writeBound(&bank.end, bank.protected, rel, width, value, 0xFFFF_FFFF, 0x0000_0007),
            else => {},
        }
    }

    fn writeOad(self: *Spmon, bank: *Bank, width: u3, value: u16) void {
        if (width < 2 or (value & key_mask) != key_value) {
            self.bad_keys +%= 1;
            return;
        }
        if (bank.protected) {
            self.dropped_protected +%= 1;
            return;
        }
        bank.oad_reset = (value & 1) != 0;
        self.stores +%= 1;
    }

    fn writeCtl(self: *Spmon, bank: *Bank, width: u3, value: u16) void {
        if (bank.protected) {
            self.dropped_protected +%= 1;
            return;
        }
        bank.enabled = (value & ctl.enable) != 0;
        // ERROR (bit 8) is write-0-to-clear when the high byte is written.
        if (width >= 2 and (value & ctl.err) == 0) bank.err = false;
        self.stores +%= 1;
    }

    fn writePt(self: *Spmon, bank: *Bank, width: u3, value: u16) void {
        if (width < 2 or (value & key_mask) != key_value) {
            self.bad_keys +%= 1;
            return;
        }
        bank.protected = (value & 1) != 0;
        self.stores +%= 1;
    }

    fn writeBound(
        self: *Spmon,
        target: *u32,
        protected: bool,
        rel: u32,
        width: u3,
        value: u32,
        and_mask: u32,
        or_mask: u32,
    ) void {
        if (protected) {
            self.dropped_protected +%= 1;
            return;
        }
        target.* = (lanes.merge(target.*, lanes.lane(rel), width, value) & and_mask) | or_mask;
        self.stores +%= 1;
    }
};

fn readBankWord(bank: *const Bank, aligned: u32) u32 {
    return switch (aligned) {
        0x00 => @intFromBool(bank.oad_reset),
        0x04 => @as(u32, bank.ctlWord()) | (@as(u32, @intFromBool(bank.protected)) << 16),
        0x08 => bank.start,
        0x0C => bank.end,
        else => 0,
    };
}

pub fn keyedWord(bit: u16) u16 {
    return key_value | (bit & 1);
}

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *const Spmon = @ptrCast(@alignCast(context));
    return self.read(address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Spmon = @ptrCast(@alignCast(context));
    self.write(address, width, value);
}

const spmon = @This();
const TestBus = chip_root.periph.registry.Bus;

test "SPMON configures MSP/PSP bounds, enforces protect locks, and detects stack overflow" {
    var bus = TestBus.init(std.testing.allocator);
    defer bus.deinit();
    var unit = spmon.Spmon.init();
    try bus.add(unit.block());

    // Configure MSP stack range 0x2200_1000..0x2200_1FFF with reset on overflow.
    bus.write(win_base + off.msp_oad, 2, keyedWord(1));
    bus.write(win_base + off.msp_sa, 4, 0x2200_1004); // masked to 8B boundary
    bus.write(win_base + off.msp_ea, 4, 0x2200_1FF8); // low 3 bits set -> 0x2200_1FFF
    bus.write(win_base + off.msp_ctl, 2, ctl.enable);
    try std.testing.expectEqual(@as(u32, 0x2200_1000), bus.read(win_base + off.msp_sa, 4));
    try std.testing.expectEqual(@as(u32, 0x2200_1FFF), bus.read(win_base + off.msp_ea, 4));

    // Lock MSP registers with PROTECT=1.
    bus.write(win_base + off.msp_pt, 2, keyedWord(1));
    bus.write(win_base + off.msp_ctl, 2, 0);
    try std.testing.expectEqual(@as(u32, ctl.enable), bus.read(win_base + off.msp_ctl, 2));
    try std.testing.expectEqual(@as(u32, 1), unit.dropped_protected);

    try std.testing.expect(unit.checkSp(.msp, 0x2200_1800));
    try std.testing.expect(!unit.checkSp(.msp, 0x2200_0FF8));
    try std.testing.expectEqual(@as(u32, ctl.enable | ctl.err), bus.read(win_base + off.msp_ctl, 2));
    try std.testing.expect(unit.reset_requested);

    // Unlock and clear ERROR via W0C.
    bus.write(win_base + off.msp_pt, 2, keyedWord(0));
    bus.write(win_base + off.msp_ctl, 2, ctl.enable);
    try std.testing.expectEqual(@as(u32, ctl.enable), bus.read(win_base + off.msp_ctl, 2));
}
