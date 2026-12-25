//! 32.768 kHz sub-clock registers behind PRCR.PRC0: SOSCCR and SOMCR.
//!
//! SOSCCR resets to 1 (stopped, HUM Ch 9.2.14 p 339). SOMCR drive strength may
//! only be written while SOSCCR.SOSTP = 1 (HUM Ch 9.2.29 p 351); writes while
//! running are dropped. No stabilization time or OSCSF flag is modelled.
const std = @import("std");

const periph = @import("registry.zig");
const prcr = @import("prcr.zig");

const lanes = @import("lanes.zig");

const chip_root = @import("../root.zig");

/// LOCOCR, the low-speed oscillator's stop bit: lococr.zig.
pub const loco = @import("lococr.zig");

/// Window geometry: SYSC base 0x4001_E000, SOSCCR (+0xC00) and SOMCR (+0xC01).
pub const win_base: u32 = 0x4001_EC00;
pub const win_span: u32 = 2;

/// Register offsets from `win_base`.
pub const regs = struct {
    pub const sosccr: u32 = 0x00;
    pub const somcr: u32 = 0x01;
};

pub const field = struct {
    /// SOSCCR.SOSTP: 0 operates the crystal, 1 stops it.
    const sostp: u8 = 1 << 0;
    /// SOMCR.SODRV[1:0]: the drive-capability code.
    const sodrv: u8 = 0x03;
};

/// The four SODRV codes, from ra8_somcr_drv_t. Standard is the cold-reset
/// default and the one the EK-RA8D2 watch crystal wants.
const Drive = enum(u2) {
    standard,
    lp1,
    lp2,
    lp3,

    pub fn name(self: Drive) []const u8 {
        return switch (self) {
            .standard => "standard (12.5 pF)",
            .lp1 => "low power 1 (9 pF)",
            .lp2 => "low power 2 (7 pF)",
            .lp3 => "low power 3 (4 pF)",
        };
    }
};

/// The PRCR group both registers sit behind: PRC0, the clock generation
/// circuit.
pub const guard: u16 = prcr.group.cgc;

/// The two words, and what the run did to them.
pub const Unit = struct {
    /// The board's live protection model, not a copy of it.
    protection: *const prcr.Prcr,
    /// Reset value is SOSTP set: the crystal comes up stopped.
    sosccr: u8 = field.sostp,
    somcr: u8 = 0,
    /// Stores that landed, either register.
    stores: u32 = 0,
    /// Stores dropped because PRCR.PRC0 was locked.
    dropped_locked: u32 = 0,
    /// SOMCR stores refused because the crystal was already swinging.
    refused_running: u32 = 0,
    /// Times firmware cleared SOSTP and started the crystal.
    starts: u32 = 0,

    pub fn init(protection: *const prcr.Prcr) Unit {
        return .{ .protection = protection };
    }

    pub fn quiet(self: *const Unit) bool {
        return self.stores == 0 and self.dropped_locked == 0 and
            self.refused_running == 0;
    }

    /// Whether the crystal is swinging right now.
    pub fn running(self: *const Unit) bool {
        return self.sosccr & field.sostp == 0;
    }

    pub fn drive(self: *const Unit) Drive {
        return @fromBackingInt(@intCast(@as(u2, @truncate(self.somcr & field.sodrv))));
    }

    pub fn read(self: *const Unit, address: u32, width: u3) u32 {
        if (address < win_base or address >= win_base + win_span) return 0;
        const word: u32 = (@as(u32, self.somcr) << 8) | self.sosccr;
        return lanes.part(word, address - win_base, width);
    }

    pub fn write(self: *Unit, address: u32, width: u3, value: u32) void {
        if (address < win_base or address >= win_base + win_span) return;
        if (!self.protection.unlocked(guard)) {
            self.dropped_locked +%= 1;
            return;
        }
        const lane = address - win_base;
        // Two separate 8-bit registers, so each byte of the access is judged
        // on its own against the state standing BEFORE any of it lands.
        const was_running = self.running();
        var landed = false;
        if (lane + width > regs.somcr) {
            const shift: u5 = if (lane == regs.sosccr) 8 else 0;
            landed = self.storeMode(@truncate(value >> shift), was_running);
        }
        if (lane == regs.sosccr) {
            self.storeControl(@truncate(value), was_running);
            landed = true;
        }
        if (landed) self.stores +%= 1;
    }

    /// SOMCR takes the drive code only while the crystal is stopped. Returns
    /// whether the byte landed.
    fn storeMode(self: *Unit, value: u8, was_running: bool) bool {
        if (was_running) {
            self.refused_running +%= 1;
            return false;
        }
        self.somcr = value & field.sodrv;
        return true;
    }

    fn storeControl(self: *Unit, value: u8, was_running: bool) void {
        self.sosccr = value & field.sostp;
        if (!was_running and self.running()) self.starts +%= 1;
    }

    pub fn block(self: *Unit) periph.Block {
        return .{
            .name = "SOSC",
            .base = win_base,
            .size = win_span,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
        };
    }
};

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *Unit = @ptrCast(@alignCast(context));
    return self.read(address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Unit = @ptrCast(@alignCast(context));
    self.write(address, width, value);
}

const subclock = @This();

const test_prcr = chip_root.periph.prcr;

const Fixture = struct {
    protection: test_prcr.Prcr,
    unit: subclock.Unit,

    fn init(self: *Fixture) void {
        self.protection = test_prcr.Prcr.init();
        self.unit = subclock.Unit.init(&self.protection);
    }

    fn unlock(self: *Fixture) void {
        self.protection.write(test_prcr.win_base, 2, test_prcr.unlockWord(subclock.guard));
    }

    fn relock(self: *Fixture) void {
        self.protection.write(test_prcr.win_base, 2, test_prcr.unlockWord(0));
    }

    fn storeMode(self: *Fixture, value: u8) void {
        self.unit.write(subclock.win_base + subclock.regs.somcr, 1, value);
    }

    fn storeControl(self: *Fixture, value: u8) void {
        self.unit.write(subclock.win_base + subclock.regs.sosccr, 1, value);
    }

    /// Standard sub-clock start order: set drive strength while stopped, then clear SOSTP.
    fn startSubClock(self: *Fixture) void {
        self.storeMode(@backingInt(subclock.Drive.standard));
        self.storeControl(0);
    }
};

test "the crystal comes up stopped, which is the documented reset value" {
    var fix: Fixture = undefined;
    fix.init();
    try std.testing.expect(fix.unit.quiet());
    try std.testing.expect(!fix.unit.running());
    try std.testing.expectEqual(
        @as(u32, subclock.field.sostp),
        fix.unit.read(subclock.win_base, 1),
    );
}

test "the RTC bring-up order starts the crystal and keeps the drive" {
    var fix: Fixture = undefined;
    fix.init();
    fix.unlock();
    fix.startSubClock();
    try std.testing.expect(fix.unit.running());
    try std.testing.expectEqual(subclock.Drive.standard, fix.unit.drive());
    try std.testing.expectEqual(@as(u32, 1), fix.unit.starts);
    try std.testing.expectEqual(@as(u32, 0), fix.unit.refused_running);
}

test "a drive change while the crystal swings is refused and counted" {
    var fix: Fixture = undefined;
    fix.init();
    fix.unlock();
    fix.startSubClock();
    fix.storeMode(@backingInt(subclock.Drive.lp3));
    try std.testing.expectEqual(subclock.Drive.standard, fix.unit.drive());
    try std.testing.expectEqual(@as(u32, 1), fix.unit.refused_running);
}

test "stopping the crystal again reopens the drive register" {
    var fix: Fixture = undefined;
    fix.init();
    fix.unlock();
    fix.startSubClock();
    fix.storeMode(@backingInt(subclock.Drive.lp2));
    fix.storeControl(subclock.field.sostp);
    try std.testing.expect(!fix.unit.running());
    fix.storeMode(@backingInt(subclock.Drive.lp2));
    try std.testing.expectEqual(subclock.Drive.lp2, fix.unit.drive());
    try std.testing.expectEqual(@as(u32, 1), fix.unit.refused_running);
}

test "every drive code round-trips while the crystal is stopped" {
    var fix: Fixture = undefined;
    fix.init();
    fix.unlock();
    for ([_]subclock.Drive{ .standard, .lp1, .lp2, .lp3 }) |want| {
        fix.storeMode(@backingInt(want));
        try std.testing.expectEqual(want, fix.unit.drive());
    }
    try std.testing.expectEqual(@as(u32, 0), fix.unit.refused_running);
}

test "a store with PRC0 locked reaches neither register" {
    var fix: Fixture = undefined;
    fix.init();
    fix.startSubClock();
    try std.testing.expect(!fix.unit.running());
    try std.testing.expectEqual(@as(u32, 2), fix.unit.dropped_locked);
    try std.testing.expectEqual(@as(u32, 0), fix.unit.stores);
}

test "relocking PRC0 shuts the window again" {
    var fix: Fixture = undefined;
    fix.init();
    fix.unlock();
    fix.startSubClock();
    fix.relock();
    fix.storeControl(subclock.field.sostp);
    try std.testing.expect(fix.unit.running());
    try std.testing.expectEqual(@as(u32, 1), fix.unit.dropped_locked);
}

test "PRC0 is judged before the ordering rule" {
    var fix: Fixture = undefined;
    fix.init();
    fix.unlock();
    fix.startSubClock();
    fix.relock();
    fix.storeMode(@backingInt(subclock.Drive.lp1));
    try std.testing.expectEqual(@as(u32, 1), fix.unit.dropped_locked);
    try std.testing.expectEqual(@as(u32, 0), fix.unit.refused_running);
}

test "restarting a running crystal is not counted as a fresh start" {
    var fix: Fixture = undefined;
    fix.init();
    fix.unlock();
    fix.startSubClock();
    fix.storeControl(0);
    try std.testing.expectEqual(@as(u32, 1), fix.unit.starts);
    fix.storeControl(subclock.field.sostp);
    fix.storeControl(0);
    try std.testing.expectEqual(@as(u32, 2), fix.unit.starts);
}

test "the two registers read back on their own lanes" {
    var fix: Fixture = undefined;
    fix.init();
    fix.unlock();
    fix.storeMode(@backingInt(subclock.Drive.lp3));
    try std.testing.expectEqual(
        @as(u32, subclock.field.sostp),
        fix.unit.read(subclock.win_base, 1),
    );
    try std.testing.expectEqual(@as(u32, 3), fix.unit.read(subclock.win_base + 1, 1));
    try std.testing.expectEqual(
        @as(u32, 0x0301),
        fix.unit.read(subclock.win_base, 2),
    );
}

test "a halfword store names both registers, and the drive rule still holds" {
    var fix: Fixture = undefined;
    fix.init();
    fix.unlock();
    // Stopped: both bytes land, drive lp1 and SOSTP cleared in one access.
    fix.unit.write(subclock.win_base, 2, 0x0100);
    try std.testing.expect(fix.unit.running());
    try std.testing.expectEqual(subclock.Drive.lp1, fix.unit.drive());
    // Running: the drive byte is refused, and the access carries nothing.
    fix.unit.write(subclock.win_base, 2, 0x0300);
    try std.testing.expectEqual(subclock.Drive.lp1, fix.unit.drive());
    try std.testing.expectEqual(@as(u32, 1), fix.unit.refused_running);
}

test "the window is the two bytes and nothing else" {
    var fix: Fixture = undefined;
    fix.init();
    const one = fix.unit.block();
    try std.testing.expectEqual(subclock.win_base, one.base);
    try std.testing.expectEqual(subclock.win_span, one.size);
    try std.testing.expectEqual(@as(u32, 0x4001_EC00), subclock.win_base);
}

test "the group these sit behind is PRC0, the same as the clock tree" {
    try std.testing.expectEqual(test_prcr.group.cgc, subclock.guard);
}

test "a refused drive store still breaks quiet" {
    var fix: Fixture = undefined;
    fix.init();
    fix.unlock();
    fix.storeControl(0);
    const before = fix.unit.stores;
    fix.storeMode(@backingInt(subclock.Drive.lp3));
    try std.testing.expect(!fix.unit.quiet());
    try std.testing.expectEqual(before, fix.unit.stores);
}

test {
    _ = loco;
}

test "out-of-window accesses are ignored and reserved SOSCCR/SOMCR bits stay clear" {
    var fix: Fixture = undefined;
    fix.init();
    fix.unit.write(subclock.win_base - 1, 1, 0x03);
    fix.unit.write(subclock.win_base + subclock.win_span, 1, 0x03);
    try std.testing.expectEqual(@as(u32, 0), fix.unit.read(subclock.win_base - 1, 1));
    try std.testing.expectEqual(@as(u32, 0), fix.unit.read(subclock.win_base + subclock.win_span, 1));
    try std.testing.expect(fix.unit.quiet());
    fix.unlock();
    fix.unit.write(subclock.win_base + subclock.win_span, 1, 0x03);
    try std.testing.expectEqual(subclock.Drive.standard, fix.unit.drive());
    try std.testing.expect(fix.unit.quiet());
    fix.storeMode(0xFF);
    fix.storeControl(0xFF);
    try std.testing.expectEqual(@as(u32, subclock.field.sodrv), fix.unit.read(subclock.win_base + 1, 1));
    try std.testing.expectEqual(@as(u32, subclock.field.sostp), fix.unit.read(subclock.win_base, 1));
}
