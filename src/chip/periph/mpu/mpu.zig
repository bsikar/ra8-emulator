//! MPU_TYPE: how many data regions the core says it has, and why a zero there
//! parks an image in `main`.
//!
//! The PPB is plain RAM in this model, so every MPU register a firmware writes
//! lands and reads back for free. TYPE is the one that does not work that way:
//! it is read-only and hardwired, and nothing writes it, so it read as zero.
//! `ra8_mpu_configure` opens by validating capacity, `if (cfg.region_count >
//! dregionCount()) return .invalid_arg`, and every RA8 image that programs the
//! MPU asks for at least one region. So the call was rejected before it touched
//! a single register, and `main` spun forever on the `wfi` beside its call site:
//!
//!     bl      ra8_mpu_configure
//!     cmp     r3, #0
//!     beq.n   main+0x22        ; the rest of main, never taken
//!     wfi                      ; ... and the branch back to it
//!
//! threadx_mpu_partition_demo never reached `_tx_initialize_kernel_enter` for
//! this reason: no SysTick armed, no interrupt taken, nothing to show for a
//! whole budget. Seeded for 8 data regions matching Cortex-M85 on RA8D2
//! says so at `k_mpu_type_seed` in emu_exc.h: 8 data regions, matching the
//! Cortex-M85 the RA8D2 carries. That count is taken from there, not guessed.
//!
//!   MPU_TYPE 0xE000_ED90 (DDI0553 D1.2.16)
//!     DREGION [15:8] read-only, hardwired: the number of data regions
//!     SEPARATE [0]   read-only, zero: one unified region set
//!
//! TWO THINGS THIS BLOCK DOES NOT DO, both measured with
//! fw/probe/mpuregions.c rather than assumed, and both left for later slices.
//!
//! RBAR/RLAR ARE BANKED THROUGH RNR, and that is the second thing this block
//! had to learn. On silicon RNR selects which of the eight region pairs the
//! one RBAR/RLAR address reaches. The PPB is plain RAM here and RBAR is one
//! word, so every region programmed landed on top of the last one, and the
//! table was read back at a poll rather than as it was written. That is not a
//! cosmetic gap: `ra8_mpu_configure` programs the table and then CLEARS THE
//! UNUSED TAIL, one `RNR = i; RLAR = 0` per unimplemented region, so the last
//! write any configuration leaves behind is a zeroed RLAR. Read back over RAM
//! that says the firmware enabled nothing, and threadx_mpu_partition_demo
//! reported "0 of 8 region(s) enabled" after programming four.
//!
//! So the writes are watched instead of the words: `observe` takes each store
//! into the window and files it under the region RNR names, and a store to RNR
//! puts that region's pair back into the RAM the firmware reads, which is what
//! makes a readback after an RNR change give the right region. The three alias
//! pairs reach the three regions after the selected one, which is how a driver
//! programs four regions without touching RNR again.
//!
//! THE TABLE IS WHAT ENFORCEMENT READS. A store into a read-only region is a
//! MemManage violation on silicon, and the Zig core refuses it through
//! src/chip/core/cpu/mpu_check.zig: src/chip/periph/mpu/fault.zig holds what it
//! catches, and this block is the table it reads. So a
//! region captured wrongly here is now a fault taken wrongly rather than a
//! line in the report, which is why `observe` says what each store meant
//! rather than leaving the caller to work it out from the address.
const std = @import("std");

const chip_root = @import("../../root.zig");

pub const fault = @import("fault.zig");
const memmap = @import("../../core/memmap.zig");

/// The register block's fixed shape: how many data regions this core reports,
/// and where DREGION sits in TYPE.
pub const geometry = struct {
    /// Data regions the modelled core implements by default. dev's emu_exc.h
    /// seeds MPU_TYPE with 0x0000_0800 ("8 data regions").
    pub const regions: u8 = 8;
    /// Maximum configurable data regions supported by the table.
    pub const max_regions: usize = 16;
    const dregion_shift: u5 = 8;
    /// What a read of TYPE gives back for the default 8-region count.
    pub const type_value: u32 = @as(u32, regions) << dregion_shift;

    /// TYPE word for an arbitrary configured region count.
    pub fn typeValueFor(count: u8) u32 {
        return @as(u32, @min(count, @as(u8, max_regions))) << dregion_shift;
    }

    /// The region a select value names, wrapped into the default 8-region set.
    pub fn selects(rnr: u32) u8 {
        return selectsIn(rnr, regions);
    }

    /// The region a select value names, wrapped into `count` regions.
    pub fn selectsIn(rnr: u32, count: u8) u8 {
        const active = @min(count, @as(u8, max_regions));
        if (active == 0) return 0;
        return @intCast(rnr % active);
    }
};

pub const field = struct {
    /// CTRL[0] ENABLE, [1] HFNMIENA, [2] PRIVDEFENA.
    pub const ctrl_enable: u32 = 1 << 0;
    pub const ctrl_hfnmiena: u32 = 1 << 1;
    pub const ctrl_privdefena: u32 = 1 << 2;
    /// RBAR[0] XN, [2:1] AP. AP[1] (bit 1) allows unprivileged access at all;
    /// AP[2] (bit 2) makes the region read-only at both privilege levels.
    pub const rbar_xn: u32 = 1 << 0;
    pub const rbar_ap_unprivileged: u32 = 1 << 1;
    pub const rbar_ap_ro: u32 = 1 << 2;
    /// RLAR[0] EN, the region-enable bit.
    pub const rlar_enable: u32 = 1 << 0;
    /// RLAR[4] PXN, Armv8.1-M Privileged Execute-Never (DDI0553B.y D1.2.156).
    pub const rlar_pxn: u32 = 1 << 4;
    /// BASE and LIMIT hold [31:5]: regions are aligned and sized in 32 bytes.
    pub const address: u32 = 0xFFFF_FFE0;
    /// A LIMIT is inclusive, so the low five bits the field cannot hold read
    /// as ones rather than zeros.
    pub const limit_low: u32 = 0x1F;
};

pub const background = @import("background.zig");
pub const escalate = @import("escalate.zig");

/// One data region as the firmware left it: the inclusive span it covers, and
/// the three bits that decide which accesses into it are allowed.
/// The Non-secure MPU's copy on the Zig core's bus. src/chip/periph/mpu/ns.zig.
pub const ns = @import("ns.zig");

pub const Region = struct {
    base: u32 = 0,
    limit: u32 = 0,
    read_only: bool = false,
    executable: bool = true,
    /// RLAR.PXN (bit 4): privileged instruction fetches are refused.
    priv_exec_never: bool = false,
    /// RBAR.AP[1]: whether unprivileged code may touch the region at all. A
    /// region without it is privileged-only, and an unprivileged access to it
    /// is refused whichever direction it goes.
    unprivileged: bool = false,
    enabled: bool = false,
    /// The two words exactly as the firmware wrote them. Kept whole rather
    /// than rebuilt from the fields above, so putting a region back in front
    /// of the firmware after an RNR change returns what it programmed,
    /// including the attribute and shareability bits this model does not read.
    rbar: u32 = 0,
    rlar: u32 = 0,

    /// Read one region out of the RBAR/RLAR pair that programs it.
    pub fn fromPair(rbar: u32, rlar: u32) Region {
        return .{
            .base = rbar & field.address,
            .limit = (rlar & field.address) | field.limit_low,
            .read_only = rbar & field.rbar_ap_ro != 0,
            .executable = rbar & field.rbar_xn == 0,
            .priv_exec_never = rlar & field.rlar_pxn != 0,
            .unprivileged = rbar & field.rbar_ap_unprivileged != 0,
            .enabled = rlar & field.rlar_enable != 0,
            .rbar = rbar,
            .rlar = rlar,
        };
    }

    /// Whether an address falls inside this region, span only: an entry that
    /// is not enabled covers nothing.
    pub fn covers(self: Region, at: u32) bool {
        return self.enabled and at >= self.base and at <= self.limit;
    }

    pub fn bytes(self: Region) u64 {
        if (!self.enabled or self.limit < self.base) return 0;
        return @as(u64, self.limit - self.base) + 1;
    }

    /// Whether this region refuses one access, and on which of the two
    /// grounds. Privilege is checked first because it refuses a load as well,
    /// and because a privileged-only region says nothing about what
    /// privileged code may do there.
    pub const Refusal = enum { allowed, permission, privilege };

    pub fn refuses(self: Region, kind: fault.Kind, privileged: bool) Refusal {
        if (!privileged and !self.unprivileged) return .privilege;
        return switch (kind) {
            // No permission bit refuses a load: read-only is about stores and
            // execute-never is about fetches, so a privileged load is served
            // by every region this model knows how to program.
            .load => .allowed,
            .store => if (self.read_only) .permission else .allowed,
            .fetch => if (self.executable and !(privileged and self.priv_exec_never)) .allowed else .permission,
        };
    }

    /// Whether any access into this region could be refused, which is what
    /// decides if enforcement needs a trap over its span at all.
    pub fn guarded(self: Region) bool {
        return self.read_only or !self.executable or self.priv_exec_never or !self.unprivileged;
    }
};

/// The MPU window: the hardwired count the firmware reads out of it, and the
/// region table it programmes into it.
pub const Mpu = struct {
    table: [geometry.max_regions]Region = @splat(.{}),
    /// Implemented region count advertised in MPU_TYPE.DREGION (0..max_regions).
    region_count: u8 = geometry.regions,
    /// RNR as the firmware last left it.
    selected: u8 = 0,
    /// CTRL as the firmware last left it, so the report can say which of the
    /// three configuration bits it asked for.
    ctrl: u32 = 0,
    /// Transitions of CTRL.ENABLE, so a run that turns the MPU on and off
    /// around a reprogramme is distinguishable from one that never used it.
    enables: u32 = 0,
    disables: u32 = 0,
    /// Stores to TYPE turned away, the read-only rule this block enforces.
    refused: u32 = 0,
    /// Stores into a banked RBAR or RLAR, so a run that programmed the table
    /// is distinguishable from one that only read TYPE and gave up.
    banked: u32 = 0,

    pub fn init() Mpu {
        return .{};
    }

    pub fn setRegions(self: *Mpu, count: u8) void {
        self.region_count = @min(count, @as(u8, geometry.max_regions));
        self.selected = geometry.selectsIn(self.selected, self.region_count);
        if (self.region_count == 0) self.ctrl = 0;
    }

    pub fn typeValue(self: *const Mpu) u32 {
        return geometry.typeValueFor(self.region_count);
    }

    /// Put the hardwired count in place, so the firmware's first read of TYPE
    /// is this core's region count rather than the zero the mapping starts at.
    pub fn prime(self: *Mpu, core: anytype) !void {
        try core.writeWord(memmap.mpu.type_, self.typeValue());
    }

    /// Read the window: keep TYPE read-only, and see which way CTRL.ENABLE
    /// has moved. A word store to CTRL has already been taken in `observe`,
    /// so the edge it counts here is the one that never reached it: a narrow
    /// store, which the window hook leaves to the RAM underneath.
    pub fn poll(self: *Mpu, core: anytype) !void {
        const expected = self.typeValue();
        if (try core.readWord(memmap.mpu.type_) != expected) {
            self.refused +%= 1;
            try core.writeWord(memmap.mpu.type_, expected);
        }
        if (self.region_count == 0) {
            self.ctrl = 0;
            return;
        }
        const ctrl = try core.readWord(memmap.mpu.ctrl);
        const was_on = self.ctrl & field.ctrl_enable != 0;
        const is_on = ctrl & field.ctrl_enable != 0;
        if (is_on and !was_on) self.enables +%= 1;
        if (was_on and !is_on) self.disables +%= 1;
        self.ctrl = ctrl;
    }

    /// Which region a store at this address programs, and which half of its
    /// pair. RNR names the first; each alias pair reaches the region after
    /// the one before it, which is how a driver programs four in a row
    /// without touching RNR again.
    const Target = struct { offset: u2, limit_half: bool };

    fn targetOf(address: u32) ?Target {
        return switch (address) {
            memmap.mpu.rbar => .{ .offset = 0, .limit_half = false },
            memmap.mpu.rlar => .{ .offset = 0, .limit_half = true },
            memmap.mpu.rbar_a1 => .{ .offset = 1, .limit_half = false },
            memmap.mpu.rlar_a1 => .{ .offset = 1, .limit_half = true },
            memmap.mpu.rbar_a2 => .{ .offset = 2, .limit_half = false },
            memmap.mpu.rlar_a2 => .{ .offset = 2, .limit_half = true },
            memmap.mpu.rbar_a3 => .{ .offset = 3, .limit_half = false },
            memmap.mpu.rlar_a3 => .{ .offset = 3, .limit_half = true },
            else => null,
        };
    }

    /// The region a pair at this offset from RNR programs.
    pub fn banks(self: *const Mpu, offset: u2) u8 {
        return geometry.selectsIn(@as(u32, self.selected) + offset, self.region_count);
    }

    /// What a store into the window asks of the engine above this block.
    pub const Cue = enum {
        /// Nothing beyond what the store already did to the table.
        none,
        /// RNR moved: put the newly selected pairs back in front of the
        /// firmware, so a read after the change gives the region it picked.
        rebank,
        /// CTRL was written: enforcement follows ENABLE, so the traps over
        /// the read-only regions are rebuilt or taken off.
        rearm,
    };

    /// File one store into the window under the region RNR names, and say
    /// what else it asks for.
    pub fn observe(self: *Mpu, address: u32, value: u32) Cue {
        if (self.region_count == 0) return .none;
        if (address == memmap.mpu.rnr) {
            self.selected = geometry.selectsIn(value, self.region_count);
            return .rebank;
        }
        if (address == memmap.mpu.ctrl) {
            const was_on = self.ctrl & field.ctrl_enable != 0;
            const is_on = value & field.ctrl_enable != 0;
            if (is_on and !was_on) self.enables +%= 1;
            if (was_on and !is_on) self.disables +%= 1;
            self.ctrl = value;
            return .rearm;
        }
        const target = targetOf(address) orelse return .none;
        const region = &self.table[self.banks(target.offset)];
        const pair = if (target.limit_half)
            [2]u32{ region.rbar, value }
        else
            [2]u32{ value, region.rlar };
        region.* = Region.fromPair(pair[0], pair[1]);
        self.banked +%= 1;
        return .none;
    }

    /// The RBAR and RLAR words the firmware should see at this offset from
    /// RNR, so a read after an RNR change gives back the region it selected
    /// rather than whatever the last store happened to leave in the word.
    pub fn pairFor(self: *const Mpu, offset: u2) [2]u32 {
        if (self.region_count == 0) return .{ 0, 0 };
        const region = self.table[self.banks(offset)];
        return .{ region.rbar, region.rlar };
    }

    pub fn on(self: *const Mpu) bool {
        return self.region_count > 0 and self.ctrl & field.ctrl_enable != 0;
    }

    pub fn privilegedDefault(self: *const Mpu) bool {
        return self.ctrl & field.ctrl_privdefena != 0;
    }

    /// How many regions the firmware left enabled.
    pub fn programmed(self: *const Mpu) u8 {
        var count: u8 = 0;
        for (self.table[0..@min(self.region_count, @as(u8, geometry.max_regions))]) |region| {
            if (region.enabled) count += 1;
        }
        return count;
    }

    /// How many of those are read-only, the ones enforcement will care about.
    pub fn readOnly(self: *const Mpu) u8 {
        var count: u8 = 0;
        for (self.table[0..@min(self.region_count, @as(u8, geometry.max_regions))]) |region| {
            if (region.enabled and region.read_only) count += 1;
        }
        return count;
    }

    /// The enabled region covering an address, highest-numbered first the way
    /// the architecture resolves an overlap, or null when none does.
    pub fn regionFor(self: *const Mpu, at: u32) ?Region {
        var i: usize = @min(self.region_count, @as(u8, geometry.max_regions));
        while (i > 0) {
            i -= 1;
            if (self.table[i].covers(at)) return self.table[i];
        }
        return null;
    }
};

const test_mpu = @This();

const test_memmap = chip_root.core.memmap;

/// A stand-in for the core that holds the PPB words the block reads and writes.
const FakePpb = struct {
    words: std.AutoHashMap(u32, u32),

    fn init(allocator: std.mem.Allocator) FakePpb {
        return .{ .words = std.AutoHashMap(u32, u32).init(allocator) };
    }

    fn deinit(self: *FakePpb) void {
        self.words.deinit();
    }

    pub fn readWord(self: *FakePpb, address: u32) !u32 {
        return self.words.get(address) orelse 0;
    }

    pub fn writeWord(self: *FakePpb, address: u32, value: u32) !void {
        try self.words.put(address, value);
    }
};

test "TYPE reports the region count this core implements" {
    var ppb = FakePpb.init(std.testing.allocator);
    defer ppb.deinit();
    var unit = test_mpu.Mpu.init();

    try std.testing.expectEqual(@as(u32, 0), try ppb.readWord(test_memmap.mpu.type_));
    try unit.prime(&ppb);
    const value = try ppb.readWord(test_memmap.mpu.type_);
    try std.testing.expectEqual(test_mpu.geometry.type_value, value);
    try std.testing.expectEqual(
        @as(u32, test_mpu.geometry.regions),
        (value & 0x0000_FF00) >> test_mpu.geometry.dregion_shift,
    );
}

test "a store to TYPE is turned away and the count put back" {
    var ppb = FakePpb.init(std.testing.allocator);
    defer ppb.deinit();
    var unit = test_mpu.Mpu.init();
    try unit.prime(&ppb);

    try ppb.writeWord(test_memmap.mpu.type_, 0);
    try unit.poll(&ppb);

    try std.testing.expectEqual(@as(u32, 1), unit.refused);
    try std.testing.expectEqual(test_mpu.geometry.type_value, try ppb.readWord(test_memmap.mpu.type_));
}

test "a region is captured out of the RBAR and RLAR pair that programs it" {
    var unit = test_mpu.Mpu.init();

    // Region 1 covers 0x2200_0000..0x2200_1FFF, read-only and not executable.
    _ = unit.observe(test_memmap.mpu.rnr, 1);
    _ = unit.observe(test_memmap.mpu.rbar, 0x2200_0000 | test_mpu.field.rbar_ap_ro | test_mpu.field.rbar_xn);
    _ = unit.observe(test_memmap.mpu.rlar, 0x2200_1FE0 | test_mpu.field.rlar_enable);

    const region = unit.table[1];
    try std.testing.expect(region.enabled);
    try std.testing.expect(region.read_only);
    try std.testing.expect(!region.executable);
    try std.testing.expectEqual(@as(u32, 0x2200_0000), region.base);
    try std.testing.expectEqual(@as(u32, 0x2200_1FFF), region.limit);
    try std.testing.expectEqual(@as(u64, 0x2000), region.bytes());
    try std.testing.expectEqual(@as(u8, 1), unit.programmed());
    try std.testing.expectEqual(@as(u8, 1), unit.readOnly());
}

test "the alias pairs reach the regions that follow the selected one" {
    var unit = test_mpu.Mpu.init();

    _ = unit.observe(test_memmap.mpu.rnr, 2);
    _ = unit.observe(test_memmap.mpu.rbar_a1, 0x0200_0000);
    _ = unit.observe(test_memmap.mpu.rlar_a1, 0x0200_0FE0 | test_mpu.field.rlar_enable);
    _ = unit.observe(test_memmap.mpu.rbar_a3, 0x4000_0000);
    _ = unit.observe(test_memmap.mpu.rlar_a3, 0x4000_0FE0 | test_mpu.field.rlar_enable);

    try std.testing.expectEqual(@as(u32, 0x0200_0000), unit.table[3].base);
    try std.testing.expect(unit.table[3].enabled);
    try std.testing.expectEqual(@as(u32, 0x4000_0000), unit.table[5].base);
    try std.testing.expect(unit.table[5].enabled);
    // Region 4 sat between them and nothing programmed it.
    try std.testing.expect(!unit.table[4].enabled);
}

test "a region with EN clear covers nothing" {
    var unit = test_mpu.Mpu.init();

    _ = unit.observe(test_memmap.mpu.rnr, 0);
    _ = unit.observe(test_memmap.mpu.rbar, 0x2200_0000);
    _ = unit.observe(test_memmap.mpu.rlar, 0x2200_1FE0);

    try std.testing.expect(!unit.table[0].enabled);
    try std.testing.expect(!unit.table[0].covers(0x2200_0010));
    try std.testing.expectEqual(@as(u64, 0), unit.table[0].bytes());
    const full = test_mpu.Region.fromPair(0x0000_0000, 0xFFFF_FFE1);
    try std.testing.expectEqual(@as(u64, 0x1_0000_0000), full.bytes());
    try std.testing.expectEqual(@as(u8, 0), unit.programmed());
    try std.testing.expectEqual(@as(?test_mpu.Region, null), unit.regionFor(0x2200_0010));
}

test "CTRL.ENABLE moving each way is counted once" {
    var ppb = FakePpb.init(std.testing.allocator);
    defer ppb.deinit();
    var unit = test_mpu.Mpu.init();
    try unit.prime(&ppb);

    try unit.poll(&ppb);
    try std.testing.expect(!unit.on());
    try std.testing.expectEqual(@as(u32, 0), unit.enables);

    try ppb.writeWord(test_memmap.mpu.ctrl, test_mpu.field.ctrl_enable | test_mpu.field.ctrl_privdefena);
    try unit.poll(&ppb);
    try unit.poll(&ppb);
    try std.testing.expect(unit.on());
    try std.testing.expect(unit.privilegedDefault());
    try std.testing.expectEqual(@as(u32, 1), unit.enables);
    try std.testing.expectEqual(@as(u32, 0), unit.disables);

    // ra8_mpu_configure disables before it reprogrammes, then re-enables.
    try ppb.writeWord(test_memmap.mpu.ctrl, 0);
    try unit.poll(&ppb);
    try ppb.writeWord(test_memmap.mpu.ctrl, test_mpu.field.ctrl_enable);
    try unit.poll(&ppb);
    try std.testing.expectEqual(@as(u32, 2), unit.enables);
    try std.testing.expectEqual(@as(u32, 1), unit.disables);
}

test "an overlap resolves to the highest-numbered region covering the address" {
    var ppb = FakePpb.init(std.testing.allocator);
    defer ppb.deinit();
    var unit = test_mpu.Mpu.init();

    unit.table[1] = test_mpu.Region.fromPair(0x2200_0000, 0x2200_FFE0 | test_mpu.field.rlar_enable);
    unit.table[4] = test_mpu.Region.fromPair(
        0x2200_8000 | test_mpu.field.rbar_ap_ro,
        0x2200_8FE0 | test_mpu.field.rlar_enable,
    );

    const inner = unit.regionFor(0x2200_8100) orelse return error.NoRegion;
    try std.testing.expect(inner.read_only);
    const outer = unit.regionFor(0x2200_0100) orelse return error.NoRegion;
    try std.testing.expect(!outer.read_only);
    _ = &ppb;
}

test "a select value beyond the implemented set wraps into it" {
    try std.testing.expectEqual(@as(u8, 0), test_mpu.geometry.selects(0));
    try std.testing.expectEqual(@as(u8, 7), test_mpu.geometry.selects(7));
    try std.testing.expectEqual(@as(u8, 0), test_mpu.geometry.selects(8));
    try std.testing.expectEqual(@as(u8, 1), test_mpu.geometry.selects(9));
}

test "each region programmed through RNR keeps its own pair" {
    var unit = test_mpu.Mpu.init();

    // What ra8_mpu_configure's programRegion loop does: RNR, then the pair,
    // once per region. Over one RBAR word these all landed on each other.
    var region: u32 = 0;
    while (region < 4) : (region += 1) {
        _ = unit.observe(test_memmap.mpu.rnr, region);
        _ = unit.observe(test_memmap.mpu.rbar, 0x2200_0000 + region * 0x1000);
        _ = unit.observe(test_memmap.mpu.rlar, 0x2200_0FE0 + region * 0x1000 | test_mpu.field.rlar_enable);
    }

    try std.testing.expectEqual(@as(u8, 4), unit.programmed());
    try std.testing.expectEqual(@as(u32, 0x2200_0000), unit.table[0].base);
    try std.testing.expectEqual(@as(u32, 0x2200_3000), unit.table[3].base);
    try std.testing.expectEqual(@as(u32, 8), unit.banked);
}

test "clearing the unused tail leaves the programmed regions standing" {
    var unit = test_mpu.Mpu.init();

    _ = unit.observe(test_memmap.mpu.rnr, 0);
    _ = unit.observe(test_memmap.mpu.rbar, 0x2200_0000);
    _ = unit.observe(test_memmap.mpu.rlar, 0x2200_0FE0 | test_mpu.field.rlar_enable);

    // ra8_mpu_configure then walks the rest of the implemented set clearing
    // RLAR. Over one word this is the store that wiped the whole table.
    var region: u32 = 1;
    while (region < test_mpu.geometry.regions) : (region += 1) {
        _ = unit.observe(test_memmap.mpu.rnr, region);
        _ = unit.observe(test_memmap.mpu.rlar, 0);
    }

    try std.testing.expectEqual(@as(u8, 1), unit.programmed());
    try std.testing.expect(unit.table[0].enabled);
    try std.testing.expectEqual(@as(u32, 0x2200_0000), unit.table[0].base);
}

test "a store to RNR is the one that asks for the pairs to be put back" {
    var unit = test_mpu.Mpu.init();

    try std.testing.expectEqual(test_mpu.Mpu.Cue.rebank, unit.observe(test_memmap.mpu.rnr, 3));
    try std.testing.expectEqual(@as(u8, 3), unit.selected);
    try std.testing.expectEqual(test_mpu.Mpu.Cue.none, unit.observe(test_memmap.mpu.rbar, 0x2200_0000));
    try std.testing.expectEqual(test_mpu.Mpu.Cue.none, unit.observe(test_memmap.mpu.rlar, 0x2200_0FE0));
    // Nothing else in the window is banked, so nothing else asks.
    try std.testing.expectEqual(test_mpu.Mpu.Cue.rearm, unit.observe(test_memmap.mpu.ctrl, test_mpu.field.ctrl_enable));
    try std.testing.expectEqual(test_mpu.Mpu.Cue.none, unit.observe(test_memmap.mpu.mair0, 0x44));
    try std.testing.expectEqual(@as(u32, 2), unit.banked);
}

test "the pair put back is the region RNR now names, whole" {
    var unit = test_mpu.Mpu.init();

    // Attribute and shareability bits this model does not read still have to
    // survive a trip through the table, or a readback loses them.
    const rbar: u32 = 0x2200_0000 | (0b01 << 3) | test_mpu.field.rbar_ap_ro;
    const rlar: u32 = 0x2200_0FE0 | (0b010 << 1) | test_mpu.field.rlar_enable;
    _ = unit.observe(test_memmap.mpu.rnr, 5);
    _ = unit.observe(test_memmap.mpu.rbar, rbar);
    _ = unit.observe(test_memmap.mpu.rlar, rlar);

    _ = unit.observe(test_memmap.mpu.rnr, 0);
    try std.testing.expectEqual([2]u32{ 0, 0 }, unit.pairFor(0));

    _ = unit.observe(test_memmap.mpu.rnr, 5);
    try std.testing.expectEqual([2]u32{ rbar, rlar }, unit.pairFor(0));
    // The aliases follow it, and wrap with it.
    try std.testing.expectEqual(@as(u8, 6), unit.banks(1));
    try std.testing.expectEqual(@as(u8, 0), unit.banks(3));
}

test "a select beyond the implemented set banks into the wrapped region" {
    var unit = test_mpu.Mpu.init();

    _ = unit.observe(test_memmap.mpu.rnr, test_mpu.geometry.regions + 2);
    _ = unit.observe(test_memmap.mpu.rbar, 0x0200_0000);
    _ = unit.observe(test_memmap.mpu.rlar, 0x0200_0FE0 | test_mpu.field.rlar_enable);

    try std.testing.expectEqual(@as(u8, 2), unit.selected);
    try std.testing.expect(unit.table[2].enabled);
}

test "RBAR.AP[1] is what lets unprivileged code touch a region" {
    const open = test_mpu.Region.fromPair(
        0x2200_0000 | test_mpu.field.rbar_ap_unprivileged,
        0x2200_0FE0 | test_mpu.field.rlar_enable,
    );
    try std.testing.expect(open.unprivileged);
    const closed = test_mpu.Region.fromPair(0x2200_0000, 0x2200_0FE0 | test_mpu.field.rlar_enable);
    try std.testing.expect(!closed.unprivileged);
}

test "a privileged-only region refuses an unprivileged access either way" {
    const region = test_mpu.Region.fromPair(0x2200_0000, 0x2200_0FE0 | test_mpu.field.rlar_enable);
    try std.testing.expectEqual(test_mpu.Region.Refusal.privilege, region.refuses(.store, false));
    try std.testing.expectEqual(test_mpu.Region.Refusal.privilege, region.refuses(.fetch, false));
    try std.testing.expectEqual(test_mpu.Region.Refusal.allowed, region.refuses(.store, true));
}

test "privilege is checked before the region's own permissions" {
    const region = test_mpu.Region.fromPair(
        0x2200_0000 | test_mpu.field.rbar_ap_ro,
        0x2200_0FE0 | test_mpu.field.rlar_enable,
    );
    try std.testing.expectEqual(test_mpu.Region.Refusal.privilege, region.refuses(.store, false));
    try std.testing.expectEqual(test_mpu.Region.Refusal.permission, region.refuses(.store, true));
}

test "an open read-write region refuses nothing and needs no trap" {
    const region = test_mpu.Region.fromPair(
        0x2200_0000 | test_mpu.field.rbar_ap_unprivileged,
        0x2200_0FE0 | test_mpu.field.rlar_enable,
    );
    try std.testing.expectEqual(test_mpu.Region.Refusal.allowed, region.refuses(.store, false));
    try std.testing.expectEqual(test_mpu.Region.Refusal.allowed, region.refuses(.fetch, false));
    try std.testing.expect(!region.guarded());
}

test "any one of the three rules is enough to need a trap" {
    const enable = test_mpu.field.rlar_enable;
    const ro = test_mpu.Region.fromPair(
        test_mpu.field.rbar_ap_ro | test_mpu.field.rbar_ap_unprivileged,
        0xFE0 | enable,
    );
    const xn = test_mpu.Region.fromPair(test_mpu.field.rbar_xn | test_mpu.field.rbar_ap_unprivileged, 0xFE0 | enable);
    const priv = test_mpu.Region.fromPair(0, 0xFE0 | enable);
    try std.testing.expect(ro.guarded());
    try std.testing.expect(xn.guarded());
    try std.testing.expect(priv.guarded());
}

test "no permission bit refuses a privileged load" {
    const enable = test_mpu.field.rlar_enable;
    const unpriv = test_mpu.field.rbar_ap_unprivileged;
    const ro = test_mpu.Region.fromPair(test_mpu.field.rbar_ap_ro | unpriv, 0xFE0 | enable);
    const xn = test_mpu.Region.fromPair(test_mpu.field.rbar_xn | unpriv, 0xFE0 | enable);
    try std.testing.expectEqual(test_mpu.Region.Refusal.allowed, ro.refuses(.load, true));
    try std.testing.expectEqual(test_mpu.Region.Refusal.allowed, ro.refuses(.load, false));
    try std.testing.expectEqual(test_mpu.Region.Refusal.allowed, xn.refuses(.load, false));
}

test "a privileged-only region refuses a load as well" {
    const region = test_mpu.Region.fromPair(0x2200_0000, 0x2200_0FE0 | test_mpu.field.rlar_enable);
    try std.testing.expectEqual(test_mpu.Region.Refusal.privilege, region.refuses(.load, false));
    try std.testing.expectEqual(test_mpu.Region.Refusal.allowed, region.refuses(.load, true));
}

test "Armv8.1-M RLAR.PXN refuses privileged fetches while allowing unprivileged fetches" {
    const region = test_mpu.Region.fromPair(
        0x2200_0000 | test_mpu.field.rbar_ap_unprivileged,
        0x2200_0FE0 | test_mpu.field.rlar_pxn | test_mpu.field.rlar_enable,
    );
    try std.testing.expect(region.priv_exec_never);
    try std.testing.expect(region.guarded());
    try std.testing.expectEqual(test_mpu.Region.Refusal.permission, region.refuses(.fetch, true));
    try std.testing.expectEqual(test_mpu.Region.Refusal.allowed, region.refuses(.fetch, false));
    try std.testing.expectEqual(test_mpu.Region.Refusal.allowed, region.refuses(.load, true));
    try std.testing.expectEqual(test_mpu.Region.Refusal.allowed, region.refuses(.store, true));
}

test {
    _ = background;
    _ = escalate;
    _ = ns;
}
