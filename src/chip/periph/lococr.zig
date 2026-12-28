//! LOCOCR: the low-speed on-chip oscillator's stop bit (RA8EMU-311).
//!
//!   LOCOCR (0x4001_E400, 8b)  LCSTP b0  0 runs the LOCO, 1 stops it
//!
//! The offset is ra8_hal/regs/lpm.zig's ra8_lpm_lococr_off (0x400 on the SYSC
//! page, HUM Ch 9.2.15). ra8_lpm_set_clock_stop read-modify-writes bit 0
//! inside RA8_PROTECTED_WRITE(ra8_prcr_unlock_cgc), and the RTC driver
//! clears LCSTP the same way before it selects the LOCO, so lpm_periodic_idle
//! and lpm_ulpt_standby both stored here into nothing.
//!
//! RESET STATE: LCSTP clear, the LOCO running. The RTC driver's own comment
//! says the LOCO "is normally already running" when it clears the bit.
//!
//! PRCR.PRC0 GATES EVERY STORE, as it does for the other oscillator control
//! registers in oscsf.zig and subclock.zig: a store with PRC0 locked is
//! dropped and counted. Reads are never gated. Nothing here stabilises: no
//! OSCSF bit follows the LOCO in this model.
const std = @import("std");

const lanes = @import("lanes.zig");
const periph = @import("registry.zig");
const prcr = @import("prcr.zig");

const chip_root = @import("../root.zig");

pub const address: u32 = 0x4001_E400;
const lcstp: u8 = 1 << 0;
pub const guard: u16 = prcr.group.cgc;

pub const Unit = struct {
    /// The board's live protection model, not a copy of it.
    protection: *const prcr.Prcr,
    lococr: u8 = 0,
    /// Stores that landed.
    stores: u32 = 0,
    /// Stores dropped because PRCR.PRC0 was locked.
    dropped_locked: u32 = 0,
    /// Times firmware set LCSTP on a running LOCO.
    stops: u32 = 0,
    /// Times firmware cleared LCSTP on a stopped LOCO.
    starts: u32 = 0,

    pub fn init(protection: *const prcr.Prcr) Unit {
        return .{ .protection = protection };
    }

    pub fn quiet(self: *const Unit) bool {
        return self.stores == 0 and self.dropped_locked == 0;
    }

    pub fn running(self: *const Unit) bool {
        return self.lococr & lcstp == 0;
    }

    pub fn read(self: *const Unit, at: u32, width: u3) u32 {
        if (at != address) return 0;
        return lanes.part(self.lococr, 0, width);
    }

    pub fn write(self: *Unit, at: u32, width: u3, value: u32) void {
        _ = width;
        if (at != address) return;
        if (!self.protection.unlocked(guard)) {
            self.dropped_locked +%= 1;
            return;
        }
        const was_running = self.running();
        self.lococr = @as(u8, @truncate(value)) & lcstp;
        self.stores +%= 1;
        if (was_running and !self.running()) self.stops +%= 1;
        if (!was_running and self.running()) self.starts +%= 1;
    }

    pub fn block(self: *Unit) periph.Block {
        return .{
            .name = "LOCO",
            .base = address,
            .size = 1,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
        };
    }
};

fn readThunk(context: *anyopaque, at: u32, width: u3) u32 {
    const self: *Unit = @ptrCast(@alignCast(context));
    return self.read(at, width);
}

fn writeThunk(context: *anyopaque, at: u32, width: u3, value: u32) void {
    const self: *Unit = @ptrCast(@alignCast(context));
    self.write(at, width, value);
}

const loco = @This();

const test_prcr = chip_root.periph.prcr;

const Fixture = struct {
    protection: test_prcr.Prcr,
    unit: loco.Unit,

    fn init(self: *Fixture) void {
        self.protection = test_prcr.Prcr.init();
        self.unit = loco.Unit.init(&self.protection);
    }

    fn unlock(self: *Fixture) void {
        self.protection.write(test_prcr.win_base, 2, test_prcr.unlockWord(loco.guard));
    }

    fn lock(self: *Fixture) void {
        self.protection.write(test_prcr.win_base, 2, test_prcr.unlockWord(0));
    }
};

test "the LOCO comes up running and the block is quiet" {
    var fix: Fixture = undefined;
    fix.init();
    try std.testing.expect(fix.unit.running());
    try std.testing.expect(fix.unit.quiet());
    try std.testing.expectEqual(@as(u32, 0), fix.unit.read(loco.address, 1));
}

test "a locked store is dropped and counted" {
    var fix: Fixture = undefined;
    fix.init();
    fix.lock();
    fix.unit.write(loco.address, 1, loco.lcstp);
    try std.testing.expect(fix.unit.running());
    try std.testing.expectEqual(@as(u32, 1), fix.unit.dropped_locked);
    try std.testing.expect(!fix.unit.quiet());
}

test "setting LCSTP stops the LOCO and clearing it starts it again" {
    var fix: Fixture = undefined;
    fix.init();
    fix.unlock();
    fix.unit.write(loco.address, 1, loco.lcstp);
    try std.testing.expect(!fix.unit.running());
    try std.testing.expectEqual(@as(u32, 1), fix.unit.read(loco.address, 1));
    fix.unit.write(loco.address, 1, 0);
    try std.testing.expect(fix.unit.running());
    try std.testing.expectEqual(@as(u32, 1), fix.unit.stops);
    try std.testing.expectEqual(@as(u32, 1), fix.unit.starts);
    try std.testing.expectEqual(@as(u32, 2), fix.unit.stores);
}

test "the driver's read-modify-write of bit 0 round-trips" {
    var fix: Fixture = undefined;
    fix.init();
    fix.unlock();
    const now: u8 = @truncate(fix.unit.read(loco.address, 1));
    fix.unit.write(loco.address, 1, now | loco.lcstp);
    const back: u8 = @truncate(fix.unit.read(loco.address, 1));
    fix.unit.write(loco.address, 1, back & ~loco.lcstp);
    try std.testing.expectEqual(@as(u8, 0), fix.unit.lococr);
}

test "the block puts LOCOCR on the bus" {
    var bus = chip_root.periph.registry.Bus.init(std.testing.allocator);
    defer bus.deinit();
    var fix: Fixture = undefined;
    fix.init();
    fix.unlock();
    try bus.add(fix.unit.block());
    bus.write(0x4001_E400, 1, 1);
    try std.testing.expect(!fix.unit.running());
}

test "out-of-window reads return zero and reserved LOCOCR bits stay clear" {
    var fix: Fixture = undefined;
    fix.init();
    fix.unlock();
    try std.testing.expectEqual(@as(u32, 0), fix.unit.read(loco.address - 1, 1));
    try std.testing.expectEqual(@as(u32, 0), fix.unit.read(loco.address + 4, 1));
    fix.unit.write(loco.address, 1, 0xFF);
    try std.testing.expectEqual(@as(u32, loco.lcstp), fix.unit.read(loco.address, 1));
}
