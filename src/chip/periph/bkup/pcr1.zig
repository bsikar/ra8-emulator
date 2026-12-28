//! VBTBPCR1: the VBATT battery power-supply switch stop (RA8EMU-314).
//!
//!   VBTBPCR1 (0x4001_EA88, 8b)  BPWSWSTP b0  0 switch enabled, 1 stopped
//!
//! The offset and bit are ra8_hal/regs/bkup.zig's ra8_bkup_off_vbtbpcr1 (0xA88 on
//! the SYSC page) and ra8_bkup_vbtbpcr1_mask_bpwswstp (HUM Ch 12.2.11 p
//! 507). It sits outside the 0x4001_EC40 VBATT window bkup.zig claims, which
//! is why ctrl.zig leaves it alone and why it gets a block of its own.
//!
//! ra8_hal/bkup.zig stores 0 to enable the switch and BPWSWSTP to stop it, always
//! inside RA8_PROTECTED_WRITE(ra8_prcr_unlock_lpm): like the rest of the
//! VBATT file it is a PRC1 register (HUM Ch 13.1 Table 13.1 p 521). A store
//! with PRC1 locked is dropped and counted; reads are never gated.
//!
//! RESET STATE: the tree does not state one. This model starts at 0, the
//! switch enabled, which is the value ra8_bkup_init writes on its default
//! path; nothing in the corpus reads the register before writing it.
const std = @import("std");

const lanes = @import("../lanes.zig");
const periph = @import("../registry.zig");
const prcr = @import("../prcr.zig");

const chip_root = @import("../../root.zig");

pub const address: u32 = 0x4001_EA88;
const bpwswstp: u8 = 1 << 0;
pub const guard: u16 = prcr.group.lpm;

pub const Pcr1 = struct {
    /// The board's live protection model, not a copy of it.
    protection: *const prcr.Prcr,
    value: u8 = 0,
    /// Stores that landed.
    stores: u32 = 0,
    /// Stores dropped because PRCR.PRC1 was locked.
    dropped_locked: u32 = 0,
    /// Times firmware stopped a running switch.
    stops: u32 = 0,
    /// Times firmware re-enabled a stopped switch.
    enables: u32 = 0,

    pub fn init(protection: *const prcr.Prcr) Pcr1 {
        return .{ .protection = protection };
    }

    pub fn quiet(self: *const Pcr1) bool {
        return self.stores == 0 and self.dropped_locked == 0;
    }

    /// Whether the battery power-supply switch is enabled.
    fn switchEnabled(self: *const Pcr1) bool {
        return self.value & bpwswstp == 0;
    }

    pub fn read(self: *const Pcr1, at: u32, width: u3) u32 {
        if (at != address) return 0;
        return lanes.part(self.value, 0, width);
    }

    pub fn write(self: *Pcr1, at: u32, width: u3, value: u32) void {
        _ = width;
        if (at != address) return;
        if (!self.protection.unlocked(guard)) {
            self.dropped_locked +%= 1;
            return;
        }
        const was_enabled = self.switchEnabled();
        self.value = @as(u8, @truncate(value)) & bpwswstp;
        self.stores +%= 1;
        if (was_enabled and !self.switchEnabled()) self.stops +%= 1;
        if (!was_enabled and self.switchEnabled()) self.enables +%= 1;
    }

    pub fn block(self: *Pcr1) periph.Block {
        return .{
            .name = "VBATT VBTBPCR1",
            .base = address,
            .size = 1,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
        };
    }
};

fn readThunk(context: *anyopaque, at: u32, width: u3) u32 {
    const self: *Pcr1 = @ptrCast(@alignCast(context));
    return self.read(at, width);
}

fn writeThunk(context: *anyopaque, at: u32, width: u3, value: u32) void {
    const self: *Pcr1 = @ptrCast(@alignCast(context));
    self.write(at, width, value);
}

const pcr1 = @This();

const test_prcr = chip_root.periph.prcr;

const Fixture = struct {
    protection: test_prcr.Prcr,
    unit: pcr1.Pcr1,

    fn init(self: *Fixture) void {
        self.protection = test_prcr.Prcr.init();
        self.unit = pcr1.Pcr1.init(&self.protection);
    }

    fn unlock(self: *Fixture) void {
        self.protection.write(test_prcr.win_base, 2, test_prcr.unlockWord(pcr1.guard));
    }
};

test "the switch comes up enabled and the block is quiet" {
    var fix: Fixture = undefined;
    fix.init();
    try std.testing.expect(fix.unit.switchEnabled());
    try std.testing.expect(fix.unit.quiet());
    try std.testing.expectEqual(@as(u32, 0), fix.unit.read(pcr1.address, 1));
}

test "a store with PRC1 locked is dropped and counted" {
    var fix: Fixture = undefined;
    fix.init();
    fix.unit.write(pcr1.address, 1, pcr1.bpwswstp);
    try std.testing.expect(fix.unit.switchEnabled());
    try std.testing.expectEqual(@as(u32, 1), fix.unit.dropped_locked);
}

test "PRC0 alone does not open the register" {
    var fix: Fixture = undefined;
    fix.init();
    fix.protection.write(test_prcr.win_base, 2, test_prcr.unlockWord(test_prcr.group.cgc));
    fix.unit.write(pcr1.address, 1, pcr1.bpwswstp);
    try std.testing.expect(fix.unit.switchEnabled());
}

test "BPWSWSTP stops the switch and clearing it enables it again" {
    var fix: Fixture = undefined;
    fix.init();
    fix.unlock();
    fix.unit.write(pcr1.address, 1, pcr1.bpwswstp);
    try std.testing.expect(!fix.unit.switchEnabled());
    try std.testing.expectEqual(@as(u32, 1), fix.unit.read(pcr1.address, 1));
    fix.unit.write(pcr1.address, 1, 0);
    try std.testing.expect(fix.unit.switchEnabled());
    try std.testing.expectEqual(@as(u32, 1), fix.unit.stops);
    try std.testing.expectEqual(@as(u32, 1), fix.unit.enables);
}

test "the block puts VBTBPCR1 on the bus" {
    var bus = chip_root.periph.registry.Bus.init(std.testing.allocator);
    defer bus.deinit();
    var fix: Fixture = undefined;
    fix.init();
    fix.unlock();
    try bus.add(fix.unit.block());
    bus.write(0x4001_EA88, 1, 1);
    try std.testing.expect(!fix.unit.switchEnabled());
}

test "out-of-range reads return zero and reserved bits above BPWSWSTP are masked" {
    var fix: Fixture = undefined;
    fix.init();
    fix.unlock();
    fix.unit.write(pcr1.address, 1, 0xFF);
    try std.testing.expectEqual(@as(u32, 1), fix.unit.read(pcr1.address, 1));
    try std.testing.expectEqual(@as(u32, 0), fix.unit.read(pcr1.address - 4, 1));
    try std.testing.expectEqual(@as(u32, 0), fix.unit.read(pcr1.address + 4, 1));
}
