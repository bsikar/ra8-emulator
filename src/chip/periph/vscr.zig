//! VSCR core voltage scaling register (0x4001_E014, 32b, PRCR.PRC0, HUM Ch 11.2.43).
//!
//! Fields: VSCM (b0), VSCMTSF (b4, read-only hardware transition status flag).
//!
//! A VSCM range transition raises VSCMTSF for `transition_window` polls (default 1)
//! before clearing to 0, matching firmware's `while ((VSCR & VSCMTSF) != 0) {}`
//! handshake. Software attempts to write VSCMTSF directly are ignored and counted.
//!
//! Per Renesas Technical Update TN-RA*-A0151B/E, the Cortex-M85 must not access or
//! look up L1 caches during a VSCR transition: both `CCR.{IC,DC}` and
//! `MEMSYSCTL.MSCR.{ICACTIVE,DCACTIVE}` must be clear before writing `VSCR.VSCM`.
//! When a `Cache` window is attached, any `VSCM` transition executed while either
//! `CCR.{IC,DC}` or `MSCR.{ICACTIVE,DCACTIVE}` is non-zero is flagged and counted
//! in `cache_hazards` (and raises a precise BusFault via `faultFn` when
//! `strict_cache_hazard` is enabled).
const std = @import("std");

const cache = @import("cache/cache.zig");
const lanes = @import("lanes.zig");
const periph = @import("registry.zig");
const prcr = @import("prcr.zig");

const chip_root = @import("../root.zig");

/// PRCR protection group guarding VSCR (group 0, CGC).
pub const guard: u16 = prcr.group.cgc;

pub const win_base: u32 = 0x4001_E014;
pub const win_span: u32 = 4;

pub const bit = struct {
    /// VSCM: 1 selects the not-high-voltage range.
    pub const vscm: u32 = 1 << 0;
    /// VSCMTSF: set by hardware while the transition is in flight.
    pub const vscmtsf: u32 = 1 << 4;
};

/// Which core voltage range VSCM selects.
pub const Range = enum {
    high_voltage,
    not_high_voltage,

    pub fn name(self: Range) []const u8 {
        return switch (self) {
            .high_voltage => "high voltage",
            .not_high_voltage => "not high voltage",
        };
    }
};

pub const Unit = struct {
    protection: *const prcr.Prcr,
    /// Optional live Cortex-M85 cache window checked on VSCM transitions.
    caches: ?*const cache.Cache = null,
    vscm: bool = false,
    /// Number of reads of byte 0 for which VSCMTSF stays set after a VSCM transition.
    transition_window: u8 = 1,
    /// Remaining reads during which VSCMTSF reads 1.
    transition_remaining: u8 = 0,
    /// When true, a VSCM transition with active caches/MSCR gates faults on the bus.
    strict_cache_hazard: bool = false,
    /// Armed on an unsafe strict-mode VSCM transition; consumed by `faultFn`.
    fault_last_access: bool = false,
    /// Stores that landed.
    stores: u32 = 0,
    /// Stores dropped because PRCR.PRC0 was locked.
    dropped_locked: u32 = 0,
    /// Stores that named VSCMTSF, which hardware alone owns.
    flag_writes: u32 = 0,
    /// Range changes, so a run that scaled back and forth is visible.
    transitions: u32 = 0,
    /// VSCM transitions executed while CCR.{IC,DC} or MSCR.{ICACTIVE,DCACTIVE} != 0.
    cache_hazards: u32 = 0,
    /// CCR.{IC,DC} mask observed on the most recent cache-active hazard.
    last_hazard_ccr: u32 = 0,
    /// MSCR.{ICACTIVE,DCACTIVE} mask observed on the most recent cache-active hazard.
    last_hazard_mscr: u32 = 0,

    pub fn init(protection: *const prcr.Prcr) Unit {
        return .{ .protection = protection };
    }

    pub fn initWithCaches(protection: *const prcr.Prcr, caches: *const cache.Cache) Unit {
        return .{ .protection = protection, .caches = caches };
    }

    pub fn attachCaches(self: *Unit, caches: *const cache.Cache) void {
        self.caches = caches;
    }

    pub fn quiet(self: *const Unit) bool {
        return self.stores == 0 and self.dropped_locked == 0 and self.flag_writes == 0 and self.cache_hazards == 0;
    }

    pub fn range(self: *const Unit) Range {
        return if (self.vscm) .not_high_voltage else .high_voltage;
    }

    pub fn inTransition(self: *const Unit) bool {
        return self.transition_remaining != 0;
    }

    /// The word a load is served from: VSCM as written plus hardware VSCMTSF
    /// while a transition window is active.
    fn word(self: *const Unit) u32 {
        return (if (self.vscm) bit.vscm else 0) | (if (self.transition_remaining != 0) bit.vscmtsf else 0);
    }

    pub fn peek(self: *const Unit, address: u32, width: u3) u32 {
        if (address < win_base or address >= win_base + win_span) return 0;
        return lanes.part(self.word(), address - win_base, width);
    }

    pub fn read(self: *Unit, address: u32, width: u3) u32 {
        self.fault_last_access = false;
        if (address < win_base or address >= win_base + win_span) return 0;
        const val = lanes.part(self.word(), address - win_base, width);
        if (self.transition_remaining != 0 and address == win_base) {
            self.transition_remaining -= 1;
        }
        return val;
    }

    pub fn write(self: *Unit, address: u32, width: u3, value: u32) void {
        self.fault_last_access = false;
        if (address < win_base or address >= win_base + win_span) return;
        if (!self.protection.unlocked(guard)) {
            self.dropped_locked +%= 1;
            return;
        }
        const offset = address - win_base;
        const written_bits = lanes.merge(0, offset, width, value);
        if (written_bits & bit.vscmtsf != 0) self.flag_writes +%= 1;

        const base_word: u32 = if (self.vscm) bit.vscm else 0;
        const merged = lanes.merge(base_word, offset, width, value);
        const wanted = merged & bit.vscm != 0;
        if (wanted != self.vscm) {
            self.transitions +%= 1;
            self.transition_remaining = self.transition_window;
            if (self.caches) |c| {
                if (c.activeForVoltageScaling()) {
                    self.cache_hazards +%= 1;
                    self.last_hazard_ccr = c.enables & cache.geometry.ccr.both;
                    self.last_hazard_mscr = c.mscrActiveBits();
                    if (self.strict_cache_hazard) self.fault_last_access = true;
                }
            }
        }
        self.vscm = wanted;
        self.stores +%= 1;
    }

    pub fn block(self: *Unit) periph.Block {
        return .{
            .name = "VSCR",
            .base = win_base,
            .size = win_span,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
            .peekFn = peekThunk,
            .faultFn = faultThunk,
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

fn peekThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *const Unit = @ptrCast(@alignCast(context));
    return self.peek(address, width);
}

fn faultThunk(context: *anyopaque) bool {
    const self: *Unit = @ptrCast(@alignCast(context));
    const hit = self.fault_last_access;
    self.fault_last_access = false;
    return hit;
}

const vscr = @This();

const test_prcr = chip_root.periph.prcr;
const test_cache = chip_root.periph.cache;

const Fixture = struct {
    protection: test_prcr.Prcr,
    unit: vscr.Unit,

    fn init(self: *Fixture) void {
        self.protection = test_prcr.Prcr.init();
        self.unit = vscr.Unit.init(&self.protection);
    }

    fn unlock(self: *Fixture) void {
        self.protection.write(test_prcr.win_base, 2, test_prcr.unlockWord(vscr.guard));
    }

    fn relock(self: *Fixture) void {
        self.protection.write(test_prcr.win_base, 2, test_prcr.unlockWord(0));
    }
};

test "reset starts in high-voltage range with VSCM and VSCMTSF clear" {
    var fix: Fixture = undefined;
    fix.init();
    try std.testing.expect(fix.unit.quiet());
    try std.testing.expectEqual(vscr.Range.high_voltage, fix.unit.range());
    try std.testing.expectEqual(@as(u32, 0), fix.unit.read(vscr.win_base, 4));
}

test "a locked store is dropped and leaves high-voltage range in place" {
    var fix: Fixture = undefined;
    fix.init();
    fix.unit.write(vscr.win_base, 4, vscr.bit.vscm);
    try std.testing.expectEqual(@as(u32, 1), fix.unit.dropped_locked);
    try std.testing.expectEqual(@as(u32, 0), fix.unit.stores);
    try std.testing.expectEqual(vscr.Range.high_voltage, fix.unit.range());
}

test "unlocking PRC0 lets a VSCM transition raise VSCMTSF for the transition window then clear" {
    var fix: Fixture = undefined;
    fix.init();
    fix.unlock();
    fix.unit.write(vscr.win_base, 4, vscr.bit.vscm);
    try std.testing.expectEqual(vscr.Range.not_high_voltage, fix.unit.range());
    try std.testing.expect(fix.unit.inTransition());

    // First read observes VSCMTSF = 1 while transition is in flight.
    const first = fix.unit.read(vscr.win_base, 4);
    try std.testing.expectEqual(vscr.bit.vscm | vscr.bit.vscmtsf, first);
    try std.testing.expect(!fix.unit.inTransition());

    // Second read observes VSCMTSF = 0 once transition finishes.
    const second = fix.unit.read(vscr.win_base, 4);
    try std.testing.expectEqual(vscr.bit.vscm, second);
    try std.testing.expectEqual(@as(u32, 0), second & vscr.bit.vscmtsf);
}

test "software cannot raise VSCMTSF without a VSCM transition, and the attempt is counted" {
    var fix: Fixture = undefined;
    fix.init();
    fix.unlock();
    fix.unit.write(vscr.win_base, 4, vscr.bit.vscmtsf);
    try std.testing.expectEqual(@as(u32, 0), fix.unit.read(vscr.win_base, 4));
    try std.testing.expectEqual(@as(u32, 1), fix.unit.flag_writes);
    try std.testing.expectEqual(vscr.Range.high_voltage, fix.unit.range());
}

test "the wait loop observes VSCMTSF high then finishes cleanly" {
    var fix: Fixture = undefined;
    fix.init();
    fix.unlock();
    fix.unit.write(vscr.win_base, 4, vscr.bit.vscm | vscr.bit.vscmtsf);
    var spins: u32 = 0;
    while (fix.unit.read(vscr.win_base, 4) & vscr.bit.vscmtsf != 0) : (spins += 1) {
        if (spins > 8) break;
    }
    try std.testing.expectEqual(@as(u32, 1), spins);
    try std.testing.expectEqual(@as(u32, 1), fix.unit.flag_writes);
}

test "the bits above VSCM and VSCMTSF are not kept" {
    var fix: Fixture = undefined;
    fix.init();
    fix.unlock();
    fix.unit.write(vscr.win_base, 4, 0xFFFF_FFFF);
    try std.testing.expectEqual(vscr.bit.vscm | vscr.bit.vscmtsf, fix.unit.read(vscr.win_base, 4));
    try std.testing.expectEqual(vscr.bit.vscm, fix.unit.read(vscr.win_base, 4));
}

test "clearing VSCM again counts a second transition" {
    var fix: Fixture = undefined;
    fix.init();
    fix.unlock();
    fix.unit.write(vscr.win_base, 4, vscr.bit.vscm);
    fix.unit.write(vscr.win_base, 4, 0);
    try std.testing.expectEqual(vscr.Range.high_voltage, fix.unit.range());
    try std.testing.expectEqual(@as(u32, 2), fix.unit.transitions);
    try std.testing.expectEqual(@as(u32, 2), fix.unit.stores);
}

test "writing the same range twice is a store but not a transition" {
    var fix: Fixture = undefined;
    fix.init();
    fix.unlock();
    fix.unit.write(vscr.win_base, 4, vscr.bit.vscm);
    _ = fix.unit.read(vscr.win_base, 4);
    fix.unit.write(vscr.win_base, 4, vscr.bit.vscm);
    try std.testing.expectEqual(@as(u32, 1), fix.unit.transitions);
    try std.testing.expectEqual(@as(u32, 2), fix.unit.stores);
    try std.testing.expect(!fix.unit.inTransition());
}

test "a byte store merges into the word and a byte load cuts it" {
    var fix: Fixture = undefined;
    fix.init();
    fix.unlock();
    fix.unit.write(vscr.win_base, 1, vscr.bit.vscm);
    try std.testing.expectEqual(vscr.bit.vscm | vscr.bit.vscmtsf, fix.unit.read(vscr.win_base, 1));
    try std.testing.expectEqual(@as(u32, 1), fix.unit.read(vscr.win_base, 1));
    try std.testing.expectEqual(@as(u32, 0), fix.unit.read(vscr.win_base + 1, 1));
    try std.testing.expectEqual(vscr.Range.not_high_voltage, fix.unit.range());
}

test "relocking PRC0 freezes the range" {
    var fix: Fixture = undefined;
    fix.init();
    fix.unlock();
    fix.unit.write(vscr.win_base, 4, vscr.bit.vscm);
    fix.relock();
    fix.unit.write(vscr.win_base, 4, 0);
    try std.testing.expectEqual(vscr.Range.not_high_voltage, fix.unit.range());
    try std.testing.expectEqual(@as(u32, 1), fix.unit.dropped_locked);
}

test "the group is PRC0, not the low-power one" {
    try std.testing.expectEqual(test_prcr.group.cgc, vscr.guard);
    var fix: Fixture = undefined;
    fix.init();
    fix.protection.write(test_prcr.win_base, 2, test_prcr.unlockWord(test_prcr.group.lpm));
    fix.unit.write(vscr.win_base, 4, vscr.bit.vscm);
    try std.testing.expectEqual(@as(u32, 1), fix.unit.dropped_locked);
}

test "the range names read the way the report prints them" {
    try std.testing.expectEqualStrings("high voltage", vscr.Range.high_voltage.name());
    try std.testing.expectEqualStrings("not high voltage", vscr.Range.not_high_voltage.name());
}

test "one bus window, four bytes wide" {
    var fix: Fixture = undefined;
    fix.init();
    const one = fix.unit.block();
    try std.testing.expectEqual(vscr.win_base, one.base);
    try std.testing.expectEqual(@as(u32, 4), one.size);
}

test "out-of-window VSCR accesses return zero and leave state quiet" {
    var fix: Fixture = undefined;
    fix.init();
    try std.testing.expectEqual(@as(u32, 0), fix.unit.read(vscr.win_base - 1, 1));
    try std.testing.expectEqual(@as(u32, 0), fix.unit.read(vscr.win_base + vscr.win_span, 1));
    fix.unit.write(vscr.win_base - 1, 1, vscr.bit.vscm);
    fix.unit.write(vscr.win_base + vscr.win_span, 1, vscr.bit.vscm);
    try std.testing.expect(fix.unit.quiet());
}

test "VSCR flags cache-active hazard when MSCR or CCR is non-zero and faults in strict mode" {
    var bus = periph.Bus.init(std.testing.allocator);
    defer bus.deinit();
    var protection = test_prcr.Prcr.init();
    var caches = test_cache.Cache.init();
    var unit = vscr.Unit.initWithCaches(&protection, &caches);
    try bus.add(protection.block());
    try bus.add(unit.block());

    // Unlock PRC0.
    try std.testing.expect(bus.tryWrite(test_prcr.win_base, 2, test_prcr.unlockWord(vscr.guard)));

    // 1. Out of reset MSCR.{ICACTIVE,DCACTIVE} == 0x3000 even with CCR.{IC,DC} == 0.
    try std.testing.expect(bus.tryWrite(vscr.win_base, 4, vscr.bit.vscm));
    try std.testing.expectEqual(@as(u32, 1), unit.cache_hazards);
    try std.testing.expectEqual(@as(u32, 0), unit.last_hazard_ccr);
    try std.testing.expectEqual(test_cache.geometry.mscr.cache_active_mask, unit.last_hazard_mscr);

    // 2. Strict mode faults on an unsafe transition when CCR.DC is active.
    caches.observeCcr(test_cache.geometry.ccr.dcache);
    caches.observeMscr(0);
    unit.strict_cache_hazard = true;
    try std.testing.expect(!bus.tryWrite(vscr.win_base, 4, 0));
    try std.testing.expectEqual(@as(u32, 2), unit.cache_hazards);
    try std.testing.expectEqual(test_cache.geometry.ccr.dcache, unit.last_hazard_ccr);
    try std.testing.expectEqual(@as(u32, 0), unit.last_hazard_mscr);

    // 3. Quiescing both CCR and MSCR allows strict-mode VSCR transition cleanly.
    caches.observeCcr(0);
    caches.observeMscr(0);
    try std.testing.expect(bus.tryWrite(vscr.win_base, 4, vscr.bit.vscm));
    try std.testing.expectEqual(@as(u32, 2), unit.cache_hazards);
    try std.testing.expectEqual(vscr.bit.vscm | vscr.bit.vscmtsf, bus.tryRead(vscr.win_base, 4).?);
    try std.testing.expectEqual(vscr.bit.vscm, bus.tryRead(vscr.win_base, 4).?);
}
