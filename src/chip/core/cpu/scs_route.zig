//! Which word of the PPB an SCS access from the Zig core lands on, by the
//! Security state of the core making it.
//!
//! The rules are src/chip/periph/scs_alias.zig (which bank the access names) and
//! src/chip/periph/scb/bank.zig (where that bank's copy lives). Secure code on
//! the normal window reaches the Secure copy and on the alias window the
//! Non-secure one; Non-secure code on the normal window reaches the
//! Non-secure copy, and on the alias window reads zero and writes nothing.
//!
//! A register banked bit by bit, or one the bank table does not list yet,
//! keeps the address it was given. `Split` says
//! where its two halves live: the normal word holds the shared bits and the
//! Secure copy of the banked ones, and the Non-secure copy of the banked
//! bits sits at the same word + scs_alias.offset, where wholly banked words
//! already keep theirs. `wired` hands the bus the split for
//! the registers wired so far.

const std = @import("std");

const alias = @import("../../periph/scs_alias.zig");
const banked = @import("../banked.zig");
const scb_bank = @import("../../periph/scb/bank.zig");
const systick_bank = @import("../systick_bank.zig");

const chip_root = @import("../../root.zig");

pub const Landing = union(enum) {
    /// The access goes to this address.
    at: u32,
    /// Non-secure code on the alias window: reads zero, writes are dropped.
    res0,
};

/// Where an access to `address` lands, assuming two SysTick timers and
/// the Security Extension.
pub fn land(state: ?*const banked.Banked, address: u32) Landing {
    return landWith(state, address, 2, true);
}

/// Where an access to `address` lands on a core with `systicks` timers (0..2)
/// and `has_security`.
pub fn landWith(state: ?*const banked.Banked, address: u32, systicks: u2, has_security: bool) Landing {
    if (!has_security and alias.scs_ns.covers(address)) return .res0;
    const secure = if (!has_security) true else if (state) |s| s.current == .secure else true;
    return switch (alias.route(address, secure)) {
        .outside => .{ .at = address },
        .res0 => .res0,
        .register => |target| copyWith(target, address, systicks),
    };
}

fn copyWith(target: alias.Target, address: u32, systicks: u2) Landing {
    if (systick_bank.window.normal.covers(target.address)) {
        if (systicks == 0) return .res0;
        if (target.view == .non_secure) {
            if (systicks < 2) return .res0;
            return .{ .at = target.address + alias.offset };
        }
        return .{ .at = target.address };
    }
    const word = target.address & ~@as(u32, 3);
    const within = target.address - word;
    return switch (scb_bank.backing(.{ .address = word, .view = target.view })) {
        .word => |at| .{ .at = at + within },
        .res0 => .res0,
        .bit_by_bit, .unknown => .{ .at = address },
    };
}

/// The two words a bit-by-bit SCB register is spread over, and which copy of
/// its banked bits an access names.
pub const Split = struct {
    /// Shared bits plus the Secure copy of the banked bits (0xE000_EDxx).
    shared: u32,
    /// The Non-secure copy of the banked bits (0xE002_EDxx).
    non_secure: u32,
    /// The banked bits, as src/chip/periph/scb/bank.zig bankedBits gives them.
    mask: u32,
    /// Secure-only bits: RAZ/WI from the Non-secure view (DDI0553).
    secure_only: u32 = 0,
    view: alias.View,
    /// Write-one-to-clear (CFSR): a write names the bits to clear.
    clears: bool = false,

    /// What a word read returns, given what the two words hold.
    pub fn read(self: Split, shared_word: u32, ns_word: u32) u32 {
        return switch (self.view) {
            .secure => shared_word,
            .non_secure => (shared_word & ~(self.mask | self.secure_only)) | (ns_word & self.mask),
        };
    }

    /// What each word holds after a word write of `value`.
    pub const Words = struct { shared: u32, non_secure: u32 };

    /// For a write-one-to-clear split, `shared` is the value to store
    /// through the clear model (its banked and Secure-only bits zero, so the
    /// Secure copy stays) and `non_secure` is the copy with the written bits cleared.
    pub fn write(self: Split, shared_word: u32, ns_word: u32, value: u32) Words {
        const protected = self.protectedBits(shared_word);
        if (self.clears and self.view == .non_secure) {
            return .{ .shared = value & ~protected, .non_secure = ns_word & ~(value & self.mask) };
        }
        return switch (self.view) {
            .secure => .{ .shared = value, .non_secure = ns_word },
            .non_secure => .{
                .shared = (shared_word & protected) | (value & ~protected),
                .non_secure = (ns_word & ~self.mask) | (value & self.mask),
            },
        };
    }

    fn protectedBits(self: Split, shared_word: u32) u32 {
        var protected = self.mask | self.secure_only;
        if (self.view == .non_secure and self.shared == aircr_word and shared_word & aircr_sysresetreqs != 0) {
            protected |= aircr_sysresetreq;
        }
        return protected;
    }
};

/// The split for an access `target` names, or null when the register is not
/// banked bit by bit or its field split has not been read yet.
pub fn split(target: alias.Target, systicks: scb_bank.SysTicks) ?Split {
    const word = target.address & ~@as(u32, 3);
    return switch (scb_bank.backing(.{ .address = word, .view = target.view })) {
        .bit_by_bit => .{
            .shared = word,
            .non_secure = word + alias.offset,
            .mask = scb_bank.bankedBits(word, systicks) orelse return null,
            .secure_only = scb_bank.secureOnlyBits(word),
            .view = target.view,
        },
        .word, .res0, .unknown => null,
    };
}

/// AIRCR, SCR, CCR and SHPR1, ICSR and SHPR3, then
/// SHCSR, then CFSR: the bit-by-bit registers
/// wired through the split.
const wired_words = [_]u32{ 0xE000_ED0C, 0xE000_ED10, 0xE000_ED14, 0xE000_ED18, icsr, shpr3, shcsr, cfsr };

const icsr: u32 = 0xE000_ED04;
const aircr_word: u32 = 0xE000_ED0C;
const aircr_sysresetreq: u32 = 1 << 2;
const aircr_sysresetreqs: u32 = 1 << 3;
const shpr3: u32 = 0xE000_ED20;
const shcsr: u32 = 0xE000_ED24;
const cfsr: u32 = 0xE000_ED28;

/// The split an access by a core in `state` to `address` goes through, or
/// null when it takes the plain path: Secure code on the normal window, a
/// register not wired yet, or anything outside the SCB.
pub fn wired(state: ?*const banked.Banked, address: u32) ?Split {
    return wiredWith(state, address, 2, true);
}

pub fn wiredWith(state: ?*const banked.Banked, address: u32, systicks: u2, has_security: bool) ?Split {
    if (!has_security) return null;
    const secure = if (state) |s| s.current == .secure else true;
    const target = switch (alias.route(address, secure)) {
        .register => |t| t,
        .outside, .res0 => return null,
    };
    if (target.view == .secure) return null;
    const word = target.address & ~@as(u32, 3);
    for (wired_words) |candidate| {
        if (candidate != word) continue;
        var halves = split(target, scb_bank.SysTicks.of(systicks)) orelse return null;
        halves.clears = word == cfsr;
        return halves;
    }
    return null;
}

const scs_route = @This();

const test_Banked = chip_root.core.banked.Banked;

const registry = chip_root.periph.registry;

const BoardBus = chip_root.core.cpu.board_bus.BoardBus;

const Store = chip_root.core.cpu.memory.store.Store;

const vtor: u32 = 0xE000_ED08;

const vtor_alias: u32 = 0xE002_ED08;

const hfsr: u32 = 0xE000_ED2C;

const aircr: u32 = 0xE000_ED0C;

fn expectAt(expected: u32, landing: scs_route.Landing) !void {
    try std.testing.expectEqual(scs_route.Landing{ .at = expected }, landing);
}

test "Secure code reaches its own copy and the Non-secure one through the alias" {
    const secure: test_Banked = .{};
    try expectAt(vtor, scs_route.land(&secure, vtor));
    try expectAt(vtor_alias, scs_route.land(&secure, vtor_alias));
    try expectAt(vtor, scs_route.land(null, vtor));
}

test "Non-secure code on the normal window reaches the Non-secure copy" {
    const ns: test_Banked = .{ .current = .non_secure };
    try expectAt(vtor_alias, scs_route.land(&ns, vtor));
    try expectAt(vtor_alias + 1, scs_route.land(&ns, vtor + 1));
}

test "Non-secure code on the alias window gets RES0" {
    const ns: test_Banked = .{ .current = .non_secure };
    try std.testing.expectEqual(scs_route.Landing.res0, scs_route.land(&ns, vtor_alias));
}

test "an unbanked register has one word from either state and either window" {
    const ns: test_Banked = .{ .current = .non_secure };
    const secure: test_Banked = .{};
    try expectAt(hfsr, scs_route.land(&ns, hfsr));
    try expectAt(hfsr, scs_route.land(&secure, hfsr + 0x2_0000));
}

test "a bit-by-bit register and anything outside the SCS keep their address" {
    const ns: test_Banked = .{ .current = .non_secure };
    try expectAt(aircr, scs_route.land(&ns, aircr));
    try std.testing.expect(scs_route.wired(&ns, aircr) != null);
    try std.testing.expect(scs_route.wired(null, aircr) == null);
    // With a SysTick per Security state, ICSR, SHPR3 and SHCSR bank its bits
    // too.
    try std.testing.expectEqual(@as(u32, 0x1E00_0000), scs_route.wired(&ns, test_icsr).?.mask);
    try std.testing.expectEqual(@as(u32, 0xFFFF_0000), scs_route.wired(&ns, 0xE000_ED20).?.mask);
    try std.testing.expectEqual(@as(u32, 0x0025_BC8D), scs_route.wired(&ns, 0xE000_ED24).?.mask);
    try expectAt(0x2000_0000, scs_route.land(&ns, 0x2000_0000));
}

fn put(bus: anytype, address: u32, value: u32) !void {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, value, .little);
    try bus.write(address, &bytes);
}

fn roundTrip(issuer: registry.Issuer) !void {
    var store = try Store.init(null);
    defer store.deinit();
    var periph = registry.Bus.init(std.testing.allocator);
    defer periph.deinit();
    var state: test_Banked = .{};
    var board: BoardBus = .{
        .memory = .{ .store = .{ .store = &store } },
        .periph = &periph,
        .issuer = issuer,
        .security = &state,
    };
    const bus = board.view();
    try put(bus, vtor, 0x0200_0000);
    try put(bus, vtor_alias, 0x0210_0000);
    state.current = .non_secure;
    try std.testing.expectEqual(@as(u32, 0x0210_0000), try bus.readWord(vtor));
    try put(bus, vtor, 0x0220_0000);
    try std.testing.expectEqual(@as(u32, 0), try bus.readWord(vtor_alias));
    try put(bus, vtor_alias, 0xDEAD_BEEF);
    state.current = .secure;
    try std.testing.expectEqual(@as(u32, 0x0200_0000), try bus.readWord(vtor));
    try std.testing.expectEqual(@as(u32, 0x0220_0000), try bus.readWord(vtor_alias));
}

test "VTOR round trip from each state and through the alias on CPU0" {
    try roundTrip(.cpu0);
}

test "VTOR round trip from each state and through the alias on CPU1" {
    try roundTrip(.cpu1);
}

const test_SysTicks = chip_root.periph.scb.bank.SysTicks;

const test_icsr: u32 = 0xE000_ED04;

const scr: u32 = 0xE000_ED10;

const ccr: u32 = 0xE000_ED14;

fn splitOf(address: u32, view: chip_root.periph.scs_alias.View, systicks: test_SysTicks) scs_route.Split {
    return scs_route.split(.{ .address = address, .view = view }, systicks).?;
}

test "a bit-by-bit register splits over the normal word and its alias copy" {
    const prigroup = splitOf(aircr + 1, .non_secure, .two);
    try std.testing.expectEqual(aircr, prigroup.shared);
    try std.testing.expectEqual(aircr + 0x2_0000, prigroup.non_secure);
    try std.testing.expectEqual(@as(u32, 0x0000_0700), prigroup.mask);
    try std.testing.expectEqual(@as(u32, 0x0007_041A), splitOf(ccr, .secure, .one).mask);
}

test "ICSR banks PENDSV always and PENDST only with two SysTicks" {
    try std.testing.expectEqual(@as(u32, 0x1800_0000), splitOf(test_icsr, .non_secure, .one).mask);
    try std.testing.expectEqual(@as(u32, 0x1E00_0000), splitOf(test_icsr, .non_secure, .two).mask);
}

test "unbanked and wholly banked registers have no split" {
    try std.testing.expect(scs_route.split(.{ .address = hfsr, .view = .non_secure }, .two) == null);
    try std.testing.expect(scs_route.split(.{ .address = vtor, .view = .non_secure }, .two) == null);
}

test "a Non-secure read takes the banked bits from the Non-secure copy" {
    const sleep = splitOf(scr, .non_secure, .two);
    try std.testing.expectEqual(@as(u32, 0x0000_0006), sleep.read(0x0000_0014, 0x0000_0002));
    try std.testing.expectEqual(@as(u32, 0x0000_0014), splitOf(scr, .secure, .two).read(0x0000_0014, 0x0000_0002));
}

test "a Non-secure write leaves the Secure banked bits alone" {
    const sleep = splitOf(scr, .non_secure, .two);
    const words = sleep.write(0x0000_0010, 0, 0x0000_0006);
    try std.testing.expectEqual(@as(u32, 0x0000_0014), words.shared);
    try std.testing.expectEqual(@as(u32, 0x0000_0002), words.non_secure);
    const secure = splitOf(scr, .secure, .two).write(0x0000_0010, 0x0000_0002, 0x0000_0004);
    try std.testing.expectEqual(@as(u32, 0x0000_0004), secure.shared);
    try std.testing.expectEqual(@as(u32, 0x0000_0002), secure.non_secure);
}

fn splitRoundTrip(issuer: registry.Issuer) !void {
    var store = try Store.init(null);
    defer store.deinit();
    var periph = registry.Bus.init(std.testing.allocator);
    defer periph.deinit();
    var state: test_Banked = .{};
    var board: BoardBus = .{
        .memory = .{ .store = .{ .store = &store } },
        .periph = &periph,
        .issuer = issuer,
        .security = &state,
    };
    const bus = board.view();
    // Secure: SLEEPONEXIT, SLEEPDEEP and SEVONPEND; UNALIGN_TRP; PRIGROUP 5.
    try put(bus, scr, 0x0000_0016);
    try put(bus, ccr, 0x0000_0008);
    try put(bus, aircr, 0x05FA_0500);
    state.current = .non_secure;
    try std.testing.expectEqual(@as(u32, 0x0000_0004), try bus.readWord(scr));
    try std.testing.expectEqual(@as(u32, 0), try bus.readWord(ccr) & 0x8);
    try std.testing.expectEqual(@as(u32, 0), try bus.readWord(aircr) & 0x700);
    try put(bus, scr, 0x0000_0006);
    try bus.write(ccr, &[_]u8{0x08});
    try put(bus, aircr, 0x05FA_0200);
    try std.testing.expectEqual(@as(u32, 0x0000_0006), try bus.readWord(scr));
    try std.testing.expectEqual(@as(u32, 0x8), try bus.readWord(ccr) & 0x8);
    try std.testing.expectEqual(@as(u32, 0x200), try bus.readWord(aircr) & 0x700);
    state.current = .secure;
    try std.testing.expectEqual(@as(u32, 0x0000_0016), try bus.readWord(scr));
    try std.testing.expectEqual(@as(u32, 0x0000_0006), try bus.readWord(scr + 0x2_0000));
    try std.testing.expectEqual(@as(u32, 0x500), try bus.readWord(aircr) & 0x700);
    try put(bus, ccr + 0x2_0000, 0);
    state.current = .non_secure;
    try std.testing.expectEqual(@as(u32, 0), try bus.readWord(ccr) & 0x8);
}

test "SCR, CCR and AIRCR keep a Non-secure copy of their banked bits on CPU0" {
    try splitRoundTrip(.cpu0);
}

test "SCR, CCR and AIRCR keep a Non-secure copy of their banked bits on CPU1" {
    try splitRoundTrip(.cpu1);
}

fn shcsrRoundTrip(issuer: registry.Issuer) !void {
    const t_shcsr: u32 = 0xE000_ED24;
    var store = try Store.init(null);
    defer store.deinit();
    var periph = registry.Bus.init(std.testing.allocator);
    defer periph.deinit();
    var state: test_Banked = .{};
    var board: BoardBus = .{
        .memory = .{ .store = .{ .store = &store } },
        .periph = &periph,
        .issuer = issuer,
        .security = &state,
    };
    const bus = board.view();
    // Secure: MEMFAULTENA (banked) and BUSFAULTENA (shared).
    try put(bus, t_shcsr, 0x0003_0000);
    state.current = .non_secure;
    try std.testing.expectEqual(@as(u32, 0x0002_0000), try bus.readWord(t_shcsr));
    // Non-secure: USGFAULTENA and BUSFAULTENA, MEMFAULTENA left clear.
    try put(bus, t_shcsr, 0x0006_0000);
    try std.testing.expectEqual(@as(u32, 0x0006_0000), try bus.readWord(t_shcsr));
    state.current = .secure;
    try std.testing.expectEqual(@as(u32, 0x0003_0000), try bus.readWord(t_shcsr));
    // The alias is the Non-secure view: shared BUSFAULTENA plus its own copy.
    try std.testing.expectEqual(@as(u32, 0x0006_0000), try bus.readWord(t_shcsr + 0x2_0000));
}

test "SHCSR keeps a Non-secure copy of its enables on CPU0" {
    try shcsrRoundTrip(.cpu0);
}

test "SHCSR keeps a Non-secure copy of its enables on CPU1" {
    try shcsrRoundTrip(.cpu1);
}

test "a write-one-to-clear split clears the Non-secure copy and spares the Secure one" {
    var halves = splitOf(0xE000_ED28, .non_secure, .two);
    halves.clears = true;
    const words = halves.write(0x0002_0101, 0x0001_0002, 0x0001_0100);
    try std.testing.expectEqual(@as(u32, 0x0000_0100), words.shared);
    try std.testing.expectEqual(@as(u32, 0x0000_0002), words.non_secure);
}

fn cfsrRoundTrip(issuer: registry.Issuer) !void {
    const t_cfsr: u32 = 0xE000_ED28;
    var store = try Store.init(null);
    defer store.deinit();
    var periph = registry.Bus.init(std.testing.allocator);
    defer periph.deinit();
    var clears = chip_root.core.cpu.board_bus.fault_clear.Clears.init();
    var state: test_Banked = .{};
    var board: BoardBus = .{
        .memory = .{ .store = .{ .store = &store } },
        .periph = &periph,
        .issuer = issuer,
        .security = &state,
        .scs = .{ .clears = &clears },
    };
    const bus = board.view();
    // Secure: UNDEFINSTR (banked) and PRECISERR (shared) latched.
    try bus.latch(t_cfsr, 0x0001_0200);
    state.current = .non_secure;
    // Non-secure: INVSTATE and IACCVIOL go to its own copy.
    try bus.latch(t_cfsr, 0x0002_0001);
    try std.testing.expectEqual(@as(u32, 0x0002_0201), try bus.readWord(t_cfsr));
    try std.testing.expectEqual(@as(u32, 0x0003_0201), board.faults().cfsr);
    // A halfword store to UFSR acknowledges only the Non-secure INVSTATE.
    try bus.write(t_cfsr + 2, &[_]u8{ 0x02, 0x00 });
    try std.testing.expectEqual(@as(u32, 0x0000_0201), try bus.readWord(t_cfsr));
    // A word store of what it read clears the rest, BFSR included.
    try put(bus, t_cfsr, 0x0000_0201);
    try std.testing.expectEqual(@as(u32, 0), try bus.readWord(t_cfsr));
    state.current = .secure;
    try std.testing.expectEqual(@as(u32, 0x0001_0000), try bus.readWord(t_cfsr));
}

test "CFSR keeps a Non-secure copy of UFSR and MMFSR on CPU0" {
    try cfsrRoundTrip(.cpu0);
}

test "CFSR keeps a Non-secure copy of UFSR and MMFSR on CPU1" {
    try cfsrRoundTrip(.cpu1);
}

test "Non-secure code on the normal SysTick window reaches its own timer" {
    const ns: test_Banked = .{ .current = .non_secure };
    const secure: test_Banked = .{};
    for ([_]u32{ 0xE000_E010, 0xE000_E014, 0xE000_E018, 0xE000_E01C }) |word| {
        try expectAt(word + 0x2_0000, scs_route.land(&ns, word));
        try expectAt(word, scs_route.land(&secure, word));
        try expectAt(word + 0x2_0000, scs_route.land(&secure, word + 0x2_0000));
    }
    try std.testing.expect(scs_route.land(&ns, 0xE002_E010) == .res0);
}

test "Non-secure SHCSR reads Secure-only bits as zero and cannot clear them" {
    const t_shcsr: u32 = 0xE000_ED24;
    var store = try Store.init(null);
    defer store.deinit();
    var periph = registry.Bus.init(std.testing.allocator);
    defer periph.deinit();
    var state: test_Banked = .{};
    var board: BoardBus = .{
        .memory = .{ .store = .{ .store = &store } },
        .periph = &periph,
        .security = &state,
    };
    const bus = board.view();
    // Secure sets SECUREFAULTPENDED (20), SECUREFAULTENA (19), SECUREFAULTACT (4), MEMFAULTENA (16), BUSFAULTENA (17).
    const sec_bits: u32 = (1 << 20) | (1 << 19) | (1 << 4);
    try put(bus, t_shcsr, sec_bits | (1 << 16) | (1 << 17));
    state.current = .non_secure;
    // NS sees BUSFAULTENA only; Secure-only and Secure banked bits read 0.
    try std.testing.expectEqual(@as(u32, 1 << 17), try bus.readWord(t_shcsr));
    // NS CMSIS-style read-modify-write sets USGFAULTENA (18) and writes 0 to Secure-only bits.
    try put(bus, t_shcsr, (1 << 18) | (1 << 17));
    try std.testing.expectEqual(@as(u32, (1 << 18) | (1 << 17)), try bus.readWord(t_shcsr));
    // NS trying to set Secure-only bits is ignored too.
    try put(bus, t_shcsr, 0xFFFF_FFFF);
    try std.testing.expectEqual(@as(u32, 0), try bus.readWord(t_shcsr) & sec_bits);
    state.current = .secure;
    try std.testing.expectEqual(sec_bits | (1 << 16), try bus.readWord(t_shcsr) & (sec_bits | (1 << 16)));
}

test "Non-secure AIRCR treats PRIS, BFHFNMINS, SYSRESETREQS as RAZ/WI and gates SYSRESETREQ" {
    var store = try Store.init(null);
    defer store.deinit();
    var periph = registry.Bus.init(std.testing.allocator);
    defer periph.deinit();
    var state: test_Banked = .{};
    var board: BoardBus = .{
        .memory = .{ .store = .{ .store = &store } },
        .periph = &periph,
        .security = &state,
    };
    const bus = board.view();
    const scb_mod = chip_root.periph.scb;
    var scb_unit = scb_mod.Scb.init();
    const sec_only: u32 = scb_mod.field.pris | scb_mod.field.bfhfnmins | scb_mod.field.sysresetreqs;
    try scb_unit.prime(bus);
    // Secure enables PRIS, BFHFNMINS, SYSRESETREQS and PRIGROUP=5.
    try put(bus, aircr, 0x05FA_0500 | sec_only);
    try std.testing.expect(!try scb_unit.poll(bus));

    state.current = .non_secure;
    // NS sees VECTKEYSTAT and its own PRIGROUP (0), never PRIS/BFHFNMINS/SYSRESETREQS.
    try std.testing.expectEqual(@as(u32, 0), try bus.readWord(aircr) & sec_only);
    // NS attempts to clear Secure-only bits and request SYSRESETREQ while SYSRESETREQS == 1.
    try put(bus, aircr, 0x05FA_0200 | scb_mod.field.sysresetreq);
    try std.testing.expectEqual(@as(u32, 0x200), try bus.readWord(aircr) & 0x700);
    state.current = .secure;
    try std.testing.expect(!try scb_unit.poll(bus));
    try std.testing.expectEqual(@as(u32, 0), scb_unit.requests);
    try std.testing.expectEqual(sec_only | 0x500, try bus.readWord(aircr) & (sec_only | 0x700));

    // Once Secure clears SYSRESETREQS, NS SYSRESETREQ is honoured.
    try put(bus, aircr, 0x05FA_0500);
    try std.testing.expect(!try scb_unit.poll(bus));
    state.current = .non_secure;
    try put(bus, aircr, 0x05FA_0200 | scb_mod.field.sysresetreq);
    state.current = .secure;
    try std.testing.expect(try scb_unit.poll(bus));
    try std.testing.expectEqual(@as(u32, 1), scb_unit.requests);
}

test "Non-secure SHPR1 treats PRI_7 as RAZ/WI for word and byte accesses" {
    const shpr1: u32 = 0xE000_ED18;
    var store = try Store.init(null);
    defer store.deinit();
    var periph = registry.Bus.init(std.testing.allocator);
    defer periph.deinit();
    var state: test_Banked = .{};
    var board: BoardBus = .{
        .memory = .{ .store = .{ .store = &store } },
        .periph = &periph,
        .security = &state,
    };
    const bus = board.view();
    try put(bus, shpr1, 0x4030_2010);
    state.current = .non_secure;
    try std.testing.expectEqual(@as(u32, 0x0000_2000), try bus.readWord(shpr1));
    try put(bus, shpr1, 0xF0E0_D0C0);
    try bus.write(shpr1 + 3, &[_]u8{0xA0});
    try std.testing.expectEqual(@as(u32, 0x00E0_D0C0), try bus.readWord(shpr1));
    var pri7: [1]u8 = .{0xFF};
    try bus.read(shpr1 + 3, &pri7);
    try std.testing.expectEqual(@as(u8, 0), pri7[0]);
    state.current = .secure;
    try std.testing.expectEqual(@as(u32, 0x4030_D010), try bus.readWord(shpr1));
}

test "NSACR is R/W from Secure and RAZ/WI from Non-secure and the NS alias" {
    const nsacr: u32 = 0xE000_ED8C;
    var store = try Store.init(null);
    defer store.deinit();
    var periph = registry.Bus.init(std.testing.allocator);
    defer periph.deinit();
    var state: test_Banked = .{};
    var board: BoardBus = .{
        .memory = .{ .store = .{ .store = &store } },
        .periph = &periph,
        .security = &state,
    };
    const bus = board.view();
    try put(bus, nsacr, 0x0000_0C00);
    try std.testing.expectEqual(@as(u32, 0x0000_0C00), try bus.readWord(nsacr));
    // Secure reading/writing the NS alias of NSACR gets RAZ/WI.
    try std.testing.expectEqual(@as(u32, 0), try bus.readWord(nsacr + 0x2_0000));
    try put(bus, nsacr + 0x2_0000, 0xFFFF_FFFF);
    try std.testing.expectEqual(@as(u32, 0x0000_0C00), try bus.readWord(nsacr));
    // Non-secure reading/writing NSACR gets RAZ/WI.
    state.current = .non_secure;
    try std.testing.expectEqual(@as(u32, 0), try bus.readWord(nsacr));
    try put(bus, nsacr, 0xFFFF_FFFF);
    state.current = .secure;
    try std.testing.expectEqual(@as(u32, 0x0000_0C00), try bus.readWord(nsacr));
}
