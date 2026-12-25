//! SAU/IDAU attribution on the Zig core's data accesses (RA8EMU-274).
//!
//! A load or store made while the core is Non-secure may only reach
//! Non-secure memory or an exempt range. Anything the attribution source
//! calls Secure or Non-secure-callable is refused before it lands, and
//! Cpu.step takes the SecureFault (SFSR.AUVIOL, SFAR = the refused address).
//!
//! The gate sits on the Bus (src/chip/core/cpu/bus.zig) so one check covers every
//! load, store and exclusive an instruction makes. It is armed only while an
//! instruction executes: the fetch has its own check (INVEP, RA8EMU-359 and
//! RA8EMU-273), and exception entry, vector reads and stacking run in the
//! state they target, which RA8EMU-168 still has to switch.
const std = @import("std");

const attribution = @import("attribution.zig");
const banked = @import("../banked.zig");

const chip_root = @import("../../root.zig");
const fixture = @import("exception/test_ram.zig");

pub const Gate = struct {
    source: attribution.Attribution,
    /// The core's running security state (Cpu.banked.current).
    current: *const banked.State,
    /// True while an instruction executes.
    armed: bool = false,
    /// The address of the access last refused, which SFAR reports: the
    /// access's own address even when only its far end is Secure.
    refused: u32 = 0,

    /// Whether an access of `len` bytes at `address` is refused now.
    pub inline fn refuses(self: *Gate, address: u32, len: usize) bool {
        if (!self.armed or self.current.* == .secure or len == 0) return false;
        return self.outside(address, len);
    }

    /// Regions are 32-byte granular: accesses up to 64 bytes that do not wrap
    /// past 4 GiB cross at most one boundary; larger accesses step every 32
    /// bytes so a Secure island in the middle cannot be bypassed.
    fn outside(self: *Gate, address: u32, len: usize) bool {
        const end = std.math.add(u64, address, len) catch return self.refuse(address);
        if (end > (@as(u64, 1) << 32)) return self.refuse(address);
        const last: u32 = @intCast(end - 1);
        if (self.source.of(address) != .non_secure) return self.refuse(address);
        if (len > 64) {
            var at: u64 = (@as(u64, address) & ~@as(u64, 31)) + 32;
            while (at < last) : (at += 32) {
                if (self.source.of(@intCast(at)) != .non_secure) return self.refuse(address);
            }
        }
        if (self.source.of(last) != .non_secure) return self.refuse(address);
        return false;
    }

    fn refuse(self: *Gate, address: u32) bool {
        self.refused = address;
        return true;
    }
};

const memmap = chip_root.core.memmap;

const cpu_mod = chip_root.core.cpu.cpu;

const test_attribution = cpu_mod.attribution;

const test_Gate = cpu_mod.data_gate.Gate;

const Cpu = cpu_mod.Cpu;

const Profile = chip_root.core.cpu.decode.profile.Profile;

const secure_handler: u32 = fixture.base + 0x1C0;

const securefaultena: u32 = 1 << 19;

const sfsr: u32 = 0xE000_EDE4;

const sfar: u32 = 0xE000_EDE8;

const auviol: u32 = 1 << 3;

const sfarvalid: u32 = 1 << 6;

const lsperr: u32 = 1 << 5;

const ns_sp: u32 = fixture.base + 0x280;

/// The one Secure window in the fixture; everything else is Non-secure.
const secure_word: u32 = fixture.base + 0x200;

const open_word: u32 = fixture.base + 0x240;

const ldr_r0_r1: u16 = 0x6808;

const str_r0_r1: u16 = 0x6008;

const Split = struct {
    fn of(context: *anyopaque, address: u32) test_attribution.State {
        _ = context;
        const inside = address >= secure_word and address < secure_word + 0x20;
        return if (inside) .secure else .non_secure;
    }

    fn source(self: *Split) test_attribution.Attribution {
        return .{ .context = self, .stateFn = of };
    }
};

/// A core in Non-secure state at fixture.code running `op` with r1 = `target`.
fn nonSecure(ram: *fixture.Ram, profile: Profile, op: u16, target: u32) !Cpu {
    ram.putWord(memmap.scb.shcsr, securefaultena);
    ram.putWord(fixture.base + 7 * 4, secure_handler | 1);
    ram.putHalf(fixture.code, op);
    var cpu = try fixture.boot(ram);
    cpu.profile = profile;
    cpu.banked.switchTo(&cpu.regs, .non_secure);
    cpu.regs.setSp(ns_sp);
    cpu.regs.set(1, target);
    cpu.regs.set(0, 0x1234_5678);
    return cpu;
}

fn expectAuviol(ram: *fixture.Ram, cpu: *Cpu) !void {
    try std.testing.expectEqual(@as(?cpu_mod.Stop, null), cpu.step());
    try std.testing.expectEqual(secure_handler, cpu.regs.pc);
    try std.testing.expectEqual(@as(u32, 7), cpu.regs.xpsr & 0x1FF);
    try std.testing.expectEqual(auviol | sfarvalid, ram.word(sfsr));
    try std.testing.expectEqual(secure_word, ram.word(sfar));
    // SecureFault is taken Secure (RA8EMU-168): the frame is on the
    // Non-secure stack, parked in the other bank.
    try std.testing.expectEqual(fixture.code, ram.word(cpu.banked.other.msp + 24));
    try std.testing.expect(!cpu.bus.gate.?.armed);
}

fn refusedLoad(profile: Profile) !void {
    var ram: fixture.Ram = .{};
    ram.putWord(secure_word, 0xDEAD_BEEF);
    var split: Split = .{};
    var cpu = try nonSecure(&ram, profile, ldr_r0_r1, secure_word);
    var gate: test_Gate = .{ .source = split.source(), .current = &cpu.banked.current };
    cpu.bus.gate = &gate;
    try expectAuviol(&ram, &cpu);
    try std.testing.expectEqual(@as(u32, 0x1234_5678), cpu.regs.get(0));
}

fn refusedStore(profile: Profile) !void {
    var ram: fixture.Ram = .{};
    var split: Split = .{};
    var cpu = try nonSecure(&ram, profile, str_r0_r1, secure_word);
    var gate: test_Gate = .{ .source = split.source(), .current = &cpu.banked.current };
    cpu.bus.gate = &gate;
    try expectAuviol(&ram, &cpu);
    try std.testing.expectEqual(@as(u32, 0), ram.word(secure_word));
}

test "a Non-secure load from Secure memory takes AUVIOL with SFAR, on the M85 and the M33" {
    try refusedLoad(Profile.m85);
    try refusedLoad(Profile.m33);
}

test "a Non-secure store to Secure memory takes AUVIOL and never lands, on both cores" {
    try refusedStore(Profile.m85);
    try refusedStore(Profile.m33);
}

test "a Non-secure load from Non-secure memory goes through" {
    for ([_]Profile{ Profile.m85, Profile.m33 }) |profile| {
        var ram: fixture.Ram = .{};
        ram.putWord(open_word, 0xCAFE_F00D);
        var split: Split = .{};
        var cpu = try nonSecure(&ram, profile, ldr_r0_r1, open_word);
        var gate: test_Gate = .{ .source = split.source(), .current = &cpu.banked.current };
        cpu.bus.gate = &gate;
        try std.testing.expectEqual(@as(?cpu_mod.Stop, null), cpu.step());
        try std.testing.expectEqual(@as(u32, 0xCAFE_F00D), cpu.regs.get(0));
        try std.testing.expectEqual(fixture.code + 2, cpu.regs.pc);
        try std.testing.expectEqual(@as(u32, 0), ram.word(sfsr));
    }
}

test "a Secure core reaches Secure memory unchecked" {
    var ram: fixture.Ram = .{};
    ram.putWord(secure_word, 0xDEAD_BEEF);
    var split: Split = .{};
    var cpu = try nonSecure(&ram, Profile.m85, ldr_r0_r1, secure_word);
    cpu.banked.switchTo(&cpu.regs, .secure);
    var gate: test_Gate = .{ .source = split.source(), .current = &cpu.banked.current };
    cpu.bus.gate = &gate;
    try std.testing.expectEqual(@as(?cpu_mod.Stop, null), cpu.step());
    try std.testing.expectEqual(@as(u32, 0xDEAD_BEEF), cpu.regs.get(0));
}

test "the gate refuses nothing while disarmed and checks both ends of an access" {
    var split: Split = .{};
    var current: chip_root.core.banked.State = .non_secure;
    var gate: test_Gate = .{ .source = split.source(), .current = &current };
    try std.testing.expect(!gate.refuses(secure_word, 4));
    gate.armed = true;
    try std.testing.expect(gate.refuses(secure_word, 4));
    try std.testing.expectEqual(secure_word, gate.refused);
    try std.testing.expect(gate.refuses(secure_word - 2, 4));
    try std.testing.expectEqual(secure_word - 2, gate.refused);
    try std.testing.expect(!gate.refuses(secure_word - 4, 4));
    try std.testing.expect(!gate.refuses(secure_word, 0));
    current = .secure;
    try std.testing.expect(!gate.refuses(secure_word, 4));
}

test "a Non-secure FP op whose pending lazy push reaches Secure memory takes LSPERR with SFAR" {
    var ram: fixture.Ram = .{};
    var split: Split = .{};
    var cpu = try nonSecure(&ram, Profile.m85, 0, 0);
    ram.putHalf(fixture.code, 0xEE30); // vadd.f32 s0, s1, s2
    ram.putHalf(fixture.code + 2, 0x0A81);
    cpu.fp.context.writeFpcar(secure_word);
    cpu.fp.context.fpccr.lspact = 1;
    cpu.fp.context.fpccr.s = 0;
    var gate: test_Gate = .{ .source = split.source(), .current = &cpu.banked.current };
    cpu.bus.gate = &gate;
    try std.testing.expectEqual(@as(?cpu_mod.Stop, null), cpu.step());
    try std.testing.expectEqual(secure_handler, cpu.regs.pc);
    try std.testing.expectEqual(@as(u32, 7), cpu.regs.xpsr & 0x1FF);
    try std.testing.expectEqual(lsperr | sfarvalid, ram.word(sfsr));
    try std.testing.expectEqual(secure_word, ram.word(sfar));
    try std.testing.expectEqual(@as(u32, 0), ram.word(secure_word));
    try std.testing.expectEqual(@as(u32, 1), cpu.fp.context.fpccr.lspact);
}

test "data gate catches a 32-byte Secure island inside a >64-byte access and refuses 4 GiB wrap" {
    var state: banked.State = .non_secure;
    var split: Split = .{};
    var gate: test_Gate = .{ .source = split.source(), .current = &state, .armed = true };
    const before = secure_word - 32;
    try std.testing.expect(gate.refuses(before, 96));
    try std.testing.expectEqual(before, gate.refused);
    try std.testing.expect(gate.refuses(0xFFFF_FFFC, 8));
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFFC), gate.refused);
    try std.testing.expect(gate.refuses(open_word, std.math.maxInt(usize)));
    try std.testing.expect(!gate.refuses(open_word, 64));
}
