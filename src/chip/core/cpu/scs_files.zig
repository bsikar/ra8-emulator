//! Mirror SCS writes into the guest-visible register files.
const bus = @import("bus.zig");
const cache = @import("../../periph/cache/cache.zig");
const fault_clear = @import("../../periph/fault/clear.zig");
const fp_scb = @import("fpu/scb.zig");
const fp_state = @import("fpu/state.zig");
const GuestBus = @import("memory/guest/bus.zig").GuestBus;
const id_regs = @import("../../periph/id_regs.zig");
const itm_port = @import("../../periph/itm.zig");
const memmap = @import("../memmap.zig");
const mpu = @import("../../periph/mpu/mpu.zig");
const mpu_ns = @import("../../periph/mpu/ns.zig");
const sau = @import("../../periph/sau/sau.zig");
const scs_mod = @import("../machine/scs.zig");
const scs_regs = @import("scs_regs.zig");
const std = @import("std");
const systick_cut = @import("systick_cut.zig");
const tcm_mod = @import("../../periph/tcm.zig");
const Until = @import("../until.zig").Until;

/// The models inside a core that a plain store into its PPB RAM must reach,
/// the store side of the models src/board/wiring.zig wires.
/// Each is optional: a bus without one leaves that window as plain RAM.
pub const Scs = struct {
    /// SAU RBAR/RLAR bank through RNR.
    partitions: ?*sau.Sau = null,
    /// MPU pairs bank through RNR.
    regions: ?*mpu.Mpu = null,
    /// The Non-secure MPU, programmed through its own copy at +0x20000.
    regions_ns: ?*mpu.Mpu = null,
    /// CFSR, HFSR and SFSR are write-one-to-clear.
    clears: ?*fault_clear.Clears = null,
    /// Cortex-M85 L1 cache geometry and MEMSYSCTL.MSCR mirror.
    caches: ?*cache.Cache = null,
    /// Cortex-M85 ITCMCR/DTCMCR control and backing mirror.
    tcm: ?*tcm_mod.Tcm = null,
    /// FPCCR, FPCAR and FPDSCR, read and written in the core's FP state.
    fp: ?*fp_state.State = null,
    /// The SysTick timers a store can arm, and the stretch cut it latches.
    cut: ?*systick_cut.Cut = null,
    /// The ITM a plain run keeps port 0's text in.
    itm: ?*itm_port.Itm = null,
    /// Optional `--until` line matcher fed by ITM stimulus port 0.
    itm_until: ?*Until = null,
    /// Per-core SCS configuration and timer/security geometry.
    config: scs_mod.ScsConfig = .{},
    systicks: u2 = 2,
    has_security: bool = true,
    has_fpu: bool = true,
    dwt_numcomp: ?u4 = null,
    fpb_wired: bool = false,
    id: ?id_regs.Bank = null,

    pub fn attachFp(self: *Scs, fp: *fp_state.State, present: bool) void {
        self.fp = if (present) fp else null;
        self.has_fpu = present;
    }

    pub fn policy(self: Scs) scs_regs.Policy {
        return .{
            .config = self.config,
            .systicks = self.systicks,
            .has_security = self.has_security,
            .has_fpu = self.has_fpu,
            .dwt_numcomp = self.dwt_numcomp,
            .fpb_wired = self.fpb_wired,
            .id = self.id,
        };
    }

    /// A word read of FPCCR, FPCAR or FPDSCR answered from the FP state;
    /// false leaves the read to RAM.
    pub fn load(self: Scs, address: u32, into: []u8) bool {
        if (!self.has_fpu) {
            if (into.len != 0 and scs_regs.isFpScbRange(address, into.len)) {
                @memset(into, 0);
                return true;
            }
            return false;
        }
        const state = self.fp orelse return false;
        if (into.len != fp_scb.width) return false;
        const value = fp_scb.read(state, address) orelse return false;
        std.mem.writeInt(u32, into[0..4], value, .little);
        return true;
    }

    /// A store outside the peripheral windows: RAM, then whichever of the
    /// core's own SCS models the address belongs to.
    pub fn store(self: Scs, guest_memory: GuestBus, address: u32, bytes: []const u8) bus.Error!void {
        if (!self.has_fpu and scs_regs.isFpScbRange(address, bytes.len)) return;
        var reach = guest_memory;
        const memory = reach.view();
        var shpr_buf: [4]u8 = undefined;
        const effective = scs_regs.applyShprMask(self.policy(), address, bytes, &shpr_buf) orelse bytes;
        const owed = if (self.clears) |unit| (if (unit.slot(address) != null) unit else null) else null;
        const standing = if (owed != null) try memory.readWord(address & ~@as(u32, 3)) else 0;
        if (self.cut) |edge| try edge.see(memory, address, effective);
        try memory.write(address, effective);
        if (owed) |unit| {
            const width = @min(effective.len, 4);
            var padded = @as([4]u8, @splat(0));
            @memcpy(padded[0..width], effective[0..width]);
            unit.record(address, @intCast(width), std.mem.readInt(u32, &padded, .little), standing);
            unit.apply(memory) catch return bus.Error.Unmapped;
        }
        try self.mirrorModels(guest_memory, memory, address, effective);
    }

    fn mirrorModels(self: Scs, guest_memory: GuestBus, memory: bus.Bus, address: u32, effective: []const u8) bus.Error!void {
        if (self.partitions) |unit| try bankPartition(memory, unit, address, effective);
        if (self.regions) |unit| try bankRegion(memory, unit, address, effective, 0);
        if (self.regions_ns) |unit| if (mpu_ns.normalOf(address)) |normal| {
            try bankRegion(memory, unit, normal, effective, mpu_ns.offset);
        };
        if (self.caches) |unit| try fileCache(memory, unit, address, effective);
        if (self.tcm) |unit| try fileTcm(guest_memory, memory, unit, address, effective);
        if (self.fp) |state| try fileFp(memory, state, address, effective);
        if (self.itm) |port| try fileItmWatched(memory, port, self.itm_until, address, effective);
    }
};

/// File a word store into the SAU window and, when it moved RNR, put the
/// selected region's pair back in RAM so the next RBAR/RLAR read gives the
/// region RNR names rather than the last one programmed.
fn bankPartition(memory: bus.Bus, unit: *sau.Sau, address: u32, bytes: []const u8) bus.Error!void {
    if (bytes.len != 4 or address < memmap.sau.ctrl or address > memmap.sau.rlar) return;
    const word = std.mem.readInt(u32, bytes[0..4], .little);
    if (unit.observe(address, word) == .none) return;
    const pair = unit.bankedPair();
    try putWord(memory, memmap.sau.rbar, pair.rbar);
    try putWord(memory, memmap.sau.rlar, pair.rlar);
}

/// File a word store into the MPU window and, when it moved RNR, put the
/// four pairs RNR now selects back in RAM. A CTRL store is taken into the
/// table by `observe`.
/// `shift` is where the bank's copy sits above the normal window.
fn bankRegion(memory: bus.Bus, unit: *mpu.Mpu, address: u32, bytes: []const u8, shift: u32) bus.Error!void {
    if (bytes.len != 4 or address < memmap.mpu.type_ or address > memmap.mpu.mair1) return;
    const word = std.mem.readInt(u32, bytes[0..4], .little);
    if (unit.observe(address, word) != .rebank) return;
    const pairs = [_][2]u32{
        .{ memmap.mpu.rbar, memmap.mpu.rlar },
        .{ memmap.mpu.rbar_a1, memmap.mpu.rlar_a1 },
        .{ memmap.mpu.rbar_a2, memmap.mpu.rlar_a2 },
        .{ memmap.mpu.rbar_a3, memmap.mpu.rlar_a3 },
    };
    for (pairs, 0..) |where, offset| {
        const words = unit.pairFor(@intCast(offset));
        try putWord(memory, where[0] + shift, words[0]);
        try putWord(memory, where[1] + shift, words[1]);
    }
}

const BusWordCore = struct {
    memory: bus.Bus,
    pub fn writeWord(self: BusWordCore, address: u32, value: u32) bus.Error!void {
        return putWord(self.memory, address, value);
    }
};

fn fileCache(memory: bus.Bus, unit: *cache.Cache, address: u32, bytes: []const u8) bus.Error!void {
    if (bytes.len != 4) return;
    switch (address) {
        memmap.cache.ctr,
        memmap.cache.ccsidr,
        memmap.cache.csselr,
        memmap.scb.ccr,
        memmap.memsysctl.mscr,
        => {
            const word = std.mem.readInt(u32, bytes[0..4], .little);
            try unit.observeStore(BusWordCore{ .memory = memory }, address, word);
        },
        else => {},
    }
}

fn fileTcm(guest_memory: GuestBus, memory: bus.Bus, unit: *tcm_mod.Tcm, address: u32, bytes: []const u8) bus.Error!void {
    if (bytes.len != 4) return;
    if (address != memmap.memsysctl.itcmcr and address != memmap.memsysctl.dtcmcr) return;
    const word = std.mem.readInt(u32, bytes[0..4], .little);
    if (unit.observeControlWrite(address, word)) |canonical| {
        try putWord(memory, address, canonical);
        switch (guest_memory) {
            .store => |s| unit.syncBacking(s.store) catch return bus.Error.Unmapped,
        }
    }
}

/// File a word store to FPCCR, FPCAR or FPDSCR in the FP state and put the
/// masked value back in RAM, so a plain RAM read agrees with the model.
fn fileFp(memory: bus.Bus, state: *fp_state.State, address: u32, bytes: []const u8) bus.Error!void {
    if (bytes.len != fp_scb.width) return;
    if (!fp_scb.write(state, address, std.mem.readInt(u32, bytes[0..4], .little))) return;
    try putWord(memory, address, fp_scb.read(state, address).?);
}

/// File a store into the ITM's registers and put back what a read of the
/// register sees, so a stimulus port polled after a character still reads
/// FIFOREADY rather than the character (RA8EMU-629).
pub fn fileItm(memory: bus.Bus, port: *itm_port.Itm, address: u32, bytes: []const u8) bus.Error!void {
    return fileItmWatched(memory, port, null, address, bytes);
}

fn fileItmWatched(
    memory: bus.Bus,
    port: *itm_port.Itm,
    until: ?*Until,
    address: u32,
    bytes: []const u8,
) bus.Error!void {
    if (address < itm_port.base or address - itm_port.base >= itm_port.limits.span) return;
    const offset = address - itm_port.base;
    const width = @min(bytes.len, 4);
    var padded = @as([4]u8, @splat(0));
    @memcpy(padded[0..width], bytes[0..width]);
    if (!port.writeWatched(offset, std.mem.readInt(u32, &padded, .little), @intCast(width), until)) return;
    if (port.peek(offset)) |word| try putWord(memory, address, word);
}

pub fn putWord(memory: bus.Bus, address: u32, value: u32) bus.Error!void {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, value, .little);
    try memory.write(address, &bytes);
}

test "scs_files attachFp and policy propagate FPU presence and SCS configuration" {
    var fp: fp_state.State = .{};
    var scs: Scs = .{ .systicks = 1, .has_security = false, .dwt_numcomp = 4, .fpb_wired = true };

    scs.attachFp(&fp, false);
    try std.testing.expect(scs.fp == null);
    try std.testing.expect(!scs.has_fpu);
    try std.testing.expect(!scs.policy().has_fpu);
    try std.testing.expectEqual(@as(u2, 1), scs.policy().systicks);
    try std.testing.expectEqual(@as(?u4, 4), scs.policy().dwt_numcomp);
    try std.testing.expect(scs.policy().fpb_wired);

    scs.attachFp(&fp, true);
    try std.testing.expect(scs.fp == &fp);
    try std.testing.expect(scs.has_fpu);
    try std.testing.expect(scs.policy().has_fpu);
}

test "scs_files load returns RAZ across FP SCB range when FPU absent and reads FP state when present" {
    var scs_no_fp: Scs = .{ .has_fpu = false };
    var half: [2]u8 = .{ 0xAA, 0xBB };
    try std.testing.expect(scs_no_fp.load(fp_scb.address.cpacr, &half));
    try std.testing.expectEqualSlices(u8, &.{ 0, 0 }, &half);

    var word: [4]u8 = @splat(0xFF);
    try std.testing.expect(scs_no_fp.load(fp_scb.address.fpccr, &word));
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, &word, .little));
    try std.testing.expect(!scs_no_fp.load(memmap.scb.vtor, &word));

    var fp: fp_state.State = .{ .context = .{ .fpcar = 0x2000_0100 } };
    const scs_fp: Scs = .{ .fp = &fp, .has_fpu = true };
    try std.testing.expect(scs_fp.load(fp_scb.address.fpcar, &word));
    try std.testing.expectEqual(@as(u32, 0x2000_0100), std.mem.readInt(u32, &word, .little));
    try std.testing.expect(!scs_fp.load(fp_scb.address.fpcar, &half));
}

test "scs_files store suppresses FP SCB writes when FPU absent and mirrors masked FP state when present" {
    var store = try TestStore.init(null);
    defer store.deinit();
    const guest: TestGuest = .{ .store = &store };
    const gb = GuestBus.of(&guest, false);

    try guest.writeWord(fp_scb.address.fpcar, 0x1234_5678);
    const scs_no_fp: Scs = .{ .has_fpu = false };
    var payload: [4]u8 = undefined;
    std.mem.writeInt(u32, &payload, 0xDEAD_BEEF, .little);
    try scs_no_fp.store(gb, fp_scb.address.fpcar, &payload);
    try std.testing.expectEqual(@as(u32, 0x1234_5678), try guest.readWord(fp_scb.address.fpcar));

    var fp: fp_state.State = .{};
    const scs_fp: Scs = .{ .fp = &fp, .has_fpu = true };
    std.mem.writeInt(u32, &payload, 0x2000_0107, .little);
    try scs_fp.store(gb, fp_scb.address.fpcar, &payload);
    // FPCAR low 3 bits are RES0 and masked back into RAM.
    const mirrored = try guest.readWord(fp_scb.address.fpcar);
    try std.testing.expectEqual(fp.context.fpcar, mirrored);
    try std.testing.expectEqual(@as(u32, 0x2000_0100), mirrored);
}

test "scs_files store applies W1C CFSR clears and mirrors SAU and MPU RNR rebanking" {
    var store = try TestStore.init(null);
    defer store.deinit();
    const guest: TestGuest = .{ .store = &store };
    const gb = GuestBus.of(&guest, false);

    var clears = fault_clear.Clears.init();
    var part_sau = sau.Sau.init();
    var unit_mpu = mpu.Mpu.init();
    const scs: Scs = .{ .clears = &clears, .partitions = &part_sau, .regions = &unit_mpu };

    // Seed CFSR with two fault bits, then W1C one of them.
    try guest.writeWord(memmap.scb.cfsr, 0x0001_0002);
    var w: [4]u8 = undefined;
    std.mem.writeInt(u32, &w, 0x0000_0002, .little);
    try scs.store(gb, memmap.scb.cfsr, &w);
    try std.testing.expectEqual(@as(u32, 0x0001_0000), try guest.readWord(memmap.scb.cfsr));

    // Program SAU region 0, switch to region 1, then switch back to 0 and check RBAR/RLAR mirror.
    std.mem.writeInt(u32, &w, 0, .little);
    try scs.store(gb, memmap.sau.rnr, &w);
    std.mem.writeInt(u32, &w, 0x2000_0000, .little);
    try scs.store(gb, memmap.sau.rbar, &w);
    std.mem.writeInt(u32, &w, 0x2000_FFE1, .little);
    try scs.store(gb, memmap.sau.rlar, &w);
    std.mem.writeInt(u32, &w, 1, .little);
    try scs.store(gb, memmap.sau.rnr, &w);
    try std.testing.expectEqual(@as(u32, 0), try guest.readWord(memmap.sau.rbar));
    std.mem.writeInt(u32, &w, 0, .little);
    try scs.store(gb, memmap.sau.rnr, &w);
    try std.testing.expectEqual(@as(u32, 0x2000_0000), try guest.readWord(memmap.sau.rbar));
    try std.testing.expectEqual(@as(u32, 0x2000_FFE1), try guest.readWord(memmap.sau.rlar));

    // Program MPU region 0, switch RNR away and back, verify RBAR mirrored.
    std.mem.writeInt(u32, &w, 0, .little);
    try scs.store(gb, memmap.mpu.rnr, &w);
    std.mem.writeInt(u32, &w, 0x2000_0020, .little);
    try scs.store(gb, memmap.mpu.rbar, &w);
    std.mem.writeInt(u32, &w, 4, .little);
    try scs.store(gb, memmap.mpu.rnr, &w);
    try std.testing.expectEqual(@as(u32, 0), try guest.readWord(memmap.mpu.rbar));
    std.mem.writeInt(u32, &w, 0, .little);
    try scs.store(gb, memmap.mpu.rnr, &w);
    try std.testing.expectEqual(@as(u32, 0x2000_0020), try guest.readWord(memmap.mpu.rbar));
}

test "scs_files fileItm captures stimulus text, trips Until matcher, and restores FIFOREADY" {
    var store = try TestStore.init(null);
    defer store.deinit();
    const guest: TestGuest = .{ .store = &store };
    var gb = GuestBus.of(&guest, false);

    var port: itm_port.Itm = .{};
    var wait: Until = .{ .needle = "OK" };
    const scs: Scs = .{ .itm = &port, .itm_until = &wait };

    // Enable ITM TCR and TER port 0 via scs.store.
    var w: [4]u8 = undefined;
    std.mem.writeInt(u32, &w, 1, .little);
    try scs.store(gb, itm_port.base + itm_port.offsets.tcr, &w);
    try scs.store(gb, itm_port.base + itm_port.offsets.ter, &w);

    for ("OK\n") |ch| {
        try scs.store(gb, itm_port.base, &.{ch});
    }
    try std.testing.expectEqualStrings("OK\n", port.output());
    try std.testing.expect(wait.seen);
    try std.testing.expectEqual(@as(u32, 1), try guest.readWord(itm_port.base));

    // Direct fileItm outside ITM span is a no-op.
    try fileItm(gb.view(), &port, memmap.scb.vtor, &w);
}

const TestGuest = @import("memory/guest/guest.zig").Guest;
const TestStore = @import("memory/store.zig").Store;

test "scs_files mirrors CSSELR->CCSIDR, MEMSYSCTL.MSCR, and ITCMCR dynamic backing" {
    var store = try TestStore.init(null);
    defer store.deinit();
    const guest: TestGuest = .{ .store = &store };
    const gb = GuestBus.of(&guest, false);

    var caches = cache.Cache.init();
    var tcm_unit = tcm_mod.Tcm.init();
    try caches.prime(guest);
    try tcm_unit.prime(guest);
    const scs: Scs = .{ .caches = &caches, .tcm = &tcm_unit };

    // Out of reset: L1 D-cache CCSIDR and MSCR.{ICACTIVE,DCACTIVE}.
    try std.testing.expectEqual(cache.geometry.ccsidr.dcache, try guest.readWord(memmap.cache.ccsidr));
    try std.testing.expectEqual(cache.geometry.mscr.reset, try guest.readWord(memmap.memsysctl.mscr));

    // Write CSSELR = 1 (L1 I-cache) -> CCSIDR immediately switches.
    var w: [4]u8 = undefined;
    std.mem.writeInt(u32, &w, cache.geometry.csselr.icache_l1, .little);
    try scs.store(gb, memmap.cache.csselr, &w);
    try std.testing.expectEqual(cache.geometry.ccsidr.icache, try guest.readWord(memmap.cache.ccsidr));

    // Attempted overwrite of read-only CCSIDR is refused and restored.
    std.mem.writeInt(u32, &w, 0xDEAD_BEEF, .little);
    try scs.store(gb, memmap.cache.ccsidr, &w);
    try std.testing.expectEqual(cache.geometry.ccsidr.icache, try guest.readWord(memmap.cache.ccsidr));
    try std.testing.expectEqual(@as(u32, 1), caches.refused);

    // Clear MSCR.{ICACTIVE,DCACTIVE} live.
    std.mem.writeInt(u32, &w, 0, .little);
    try scs.store(gb, memmap.memsysctl.mscr, &w);
    try std.testing.expect(!caches.activeForVoltageScaling());

    // ITCMCR starts enabled at 128 KiB (0x41); writing EN=1 backs 0x0000_0000..0x0002_0000,
    // clearing EN=0 hides it (SZ stays 0x8), and re-enabling restores visibility.
    try std.testing.expectEqual(@as(u32, 0x41), try guest.readWord(memmap.memsysctl.itcmcr));
    std.mem.writeInt(u32, &w, 0xFF01, .little);
    try scs.store(gb, memmap.memsysctl.itcmcr, &w);
    try std.testing.expectEqual(@as(u32, 0x41), try guest.readWord(memmap.memsysctl.itcmcr));
    try std.testing.expect(store.backed(memmap.itcm_base, 4));
    try std.testing.expect(store.backed(memmap.itcm_base + 128 * 1024 - 4, 4));
    std.mem.writeInt(u32, &w, 0xFF00, .little);
    try scs.store(gb, memmap.memsysctl.itcmcr, &w);
    try std.testing.expectEqual(@as(u32, 0x40), try guest.readWord(memmap.memsysctl.itcmcr));
    try std.testing.expect(!store.backed(memmap.itcm_base, 4));
    std.mem.writeInt(u32, &w, 0xFF01, .little);
    try scs.store(gb, memmap.memsysctl.itcmcr, &w);
    try std.testing.expectEqual(@as(u32, 0x41), try guest.readWord(memmap.memsysctl.itcmcr));
    try std.testing.expect(store.backed(memmap.itcm_base, 4));
}
