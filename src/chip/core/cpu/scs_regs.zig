//! Per-core architectural SCS register rules on `BoardBus`:
//!   - `NVIC_IABR` read-only, masked by implemented `irq_lines` and `ITNS`;
//!   - `NVIC_ITNS` masked by implemented `irq_lines` (RAZ/WI without Security);
//!   - `NVIC_IPR` masked by `irq_lines`, `prio_bits` and `ITNS` (byte/half/word);
//!   - `SCB_SHPR1..3` priority fields masked by `prio_bits`;
//!   - `SYST_CALIB` read-only and seeded from `syst_calib`;
//!   - `DWT_CTRL.NUMCOMP` and `FP_CTRL.NUM_CODE` read-only when armed.
const std = @import("std");

const alias = @import("../../periph/scs_alias.zig");
const bus = @import("bus.zig");
const dwt = @import("../../periph/dwt.zig");
const fp_scb = @import("fpu/scb.zig");
const fpb = @import("../../periph/fpb.zig");
const id_regs = @import("../../periph/id_regs.zig");
const memmap = @import("../memmap.zig");
const nvic = @import("../../periph/nvic/nvic.zig");
const scs_mod = @import("../machine/scs.zig");

const chip_root = @import("../../root.zig");

const iabr_span: u32 = 0x40;
const itns_span: u32 = 0x40;
const ipr_span: u32 = 0x1F0;
const shpr_span: u32 = 12;

pub const Policy = struct {
    config: scs_mod.ScsConfig = .{},
    systicks: u2 = 2,
    has_security: bool = true,
    has_fpu: bool = true,
    dwt_numcomp: ?u4 = null,
    fpb_wired: bool = false,
    id: ?id_regs.Bank = null,
};

/// Overlay per-core read rules onto `into` after a raw read, or answer directly.
pub fn read(policy: Policy, memory: bus.Bus, given: u32, secure: bool, into: []u8) bus.Error!bool {
    if (into.len == 0) return true;
    if (!policy.has_security and alias.scs_ns.covers(given)) {
        @memset(into, 0);
        return true;
    }
    const eff_secure = if (!policy.has_security) true else secure;
    const routed = alias.route(given, eff_secure);
    switch (routed) {
        .outside => return readDebugCaps(policy, memory, given, into),
        .res0 => {
            @memset(into, 0);
            return true;
        },
        .register => |target| return readScsRegister(policy, memory, target, into),
    }
}

fn readDebugCaps(policy: Policy, memory: bus.Bus, given: u32, into: []u8) bus.Error!bool {
    if (given == dwt.base and into.len == 4) if (policy.dwt_numcomp) |numcomp| {
        const raw = try memory.readWord(dwt.base);
        std.mem.writeInt(u32, into[0..4], dwt.ctrlWordFor(numcomp, raw), .little);
        return true;
    };
    if (policy.fpb_wired and given == fpb.base and into.len == 4) {
        const raw = try memory.readWord(fpb.base);
        const enabled = policy.config.fpb_code > 0 and (raw & fpb.ctrl_bits.enable != 0);
        std.mem.writeInt(u32, into[0..4], fpb.ctrlValue(enabled, policy.config.fpb_code), .little);
        return true;
    }
    return false;
}

fn readScsRegister(policy: Policy, memory: bus.Bus, target: alias.Target, into: []u8) bus.Error!bool {
    if (readIctr(policy, target.address, into)) return true;
    if (!policy.has_fpu and isFpScbRange(target.address, into.len)) {
        @memset(into, 0);
        return true;
    }
    if (policy.id) |bank| if (bank.read(target.address, into)) return true;
    if (target.address == memmap.syst.calib and into.len == 4) {
        return readSystCalib(policy, target, into);
    }
    if (intersects(target.address, into.len, memmap.nvic.iabr, iabr_span)) {
        try readIabrRange(policy, memory, target, into);
        return true;
    }
    if (intersects(target.address, into.len, nvic.itns.base, itns_span)) {
        try readItnsRange(policy, memory, target, into);
        return true;
    }
    if (intersects(target.address, into.len, memmap.nvic.ipr, ipr_span)) {
        try readIprRange(policy, memory, target, into);
        return true;
    }
    return false;
}

fn readSystCalib(policy: Policy, target: alias.Target, into: []u8) bool {
    if (policy.systicks == 0 or (target.view == .non_secure and policy.systicks < 2)) {
        @memset(into, 0);
        return true;
    }
    if (policy.config.syst_calib != 0) {
        std.mem.writeInt(u32, into[0..4], policy.config.syst_calib, .little);
        return true;
    }
    return false;
}

/// Intercept firmware writes to read-only or bit-masked SCS registers.
/// Returns true when `scs_regs` handled the store completely.
pub fn write(policy: Policy, memory: bus.Bus, given: u32, secure: bool, bytes: []const u8) bus.Error!bool {
    if (bytes.len == 0) return true;
    if (!policy.has_security and alias.scs_ns.covers(given)) return true;
    const eff_secure = if (!policy.has_security) true else secure;
    switch (alias.route(given, eff_secure)) {
        .outside => return writeDebugCaps(policy, memory, given, bytes),
        .res0 => return true,
        .register => |target| return writeScsRegister(policy, memory, target, bytes),
    }
}

fn writeDebugCaps(policy: Policy, memory: bus.Bus, given: u32, bytes: []const u8) bus.Error!bool {
    if (given == dwt.base and bytes.len == 4) if (policy.dwt_numcomp) |numcomp| {
        const val = std.mem.readInt(u32, bytes[0..4], .little);
        try memory.writeWord(dwt.base, dwt.ctrlWordFor(numcomp, val));
        return true;
    };
    if (policy.fpb_wired and given == fpb.base and bytes.len == 4) {
        const val = std.mem.readInt(u32, bytes[0..4], .little);
        const cur = try memory.readWord(fpb.base);
        const was_on = cur & fpb.ctrl_bits.enable != 0;
        const is_on = if (policy.config.fpb_code > 0 and val & fpb.ctrl_bits.key != 0)
            val & fpb.ctrl_bits.enable != 0
        else
            was_on;
        try memory.writeWord(fpb.base, fpb.ctrlValue(is_on, policy.config.fpb_code));
        return true;
    }
    return false;
}

fn writeScsRegister(policy: Policy, memory: bus.Bus, target: alias.Target, bytes: []const u8) bus.Error!bool {
    if (inSpan(target.address, memmap.nvic.ictr, 4)) return true;
    if (!policy.has_fpu and isFpScbRange(target.address, bytes.len)) return true;
    if (policy.id != null and id_regs.Bank.covers(target.address, bytes.len)) return true;
    if (target.address == memmap.syst.calib) return true;
    if (inSpan(target.address, memmap.nvic.iabr, iabr_span)) return true;
    if (inSpan(target.address, nvic.itns.base, itns_span)) {
        if (!policy.has_security or target.view == .non_secure) return true;
        if (bytes.len != 4 or target.address & 3 != 0) return error.Unmapped;
        const word = (target.address - nvic.itns.base) / 4;
        const val = std.mem.readInt(u32, bytes[0..4], .little) & policy.config.wordIrqMask(word);
        try memory.writeWord(target.address, val);
        return true;
    }
    if (inSpan(target.address, memmap.nvic.ipr, ipr_span)) {
        try writeIprBytes(policy, memory, target, bytes);
        return true;
    }
    return false;
}

/// Mask a word store or split-store landing on SHPR1, SHPR2 or SHPR3.
pub fn maskShprWord(policy: Policy, normal_word: u32, value: u32) u32 {
    const m: u32 = policy.config.prioMask();
    return switch (normal_word) {
        memmap.scb.shpr1 => blk: {
            const sec = if (policy.has_security) m << 24 else 0;
            break :blk value & (m | (m << 8) | (m << 16) | sec);
        },
        memmap.scb.shpr2 => value & (m << 24),
        memmap.scb.shpr3 => blk: {
            const st = if (policy.systicks == 0) 0 else m << 24;
            break :blk value & (m | (m << 16) | st);
        },
        else => value,
    };
}

/// Apply SHPR priority-bit masking to a 1-, 2-, or 4-byte store into `landed`.
pub fn applyShprMask(policy: Policy, landed: u32, bytes: []const u8, out: *[4]u8) ?[]const u8 {
    const normal = if (landed >= alias.scs_ns.first and landed <= alias.scs_ns.last)
        landed - alias.offset
    else
        landed;
    if (!inSpan(normal, memmap.scb.shpr1, shpr_span) or bytes.len > 4) return null;
    const word_base = normal & ~@as(u32, 3);
    const within = normal & 3;
    if (within + bytes.len > 4) return null;
    var word_bytes: [4]u8 = @splat(0);
    @memcpy(word_bytes[within..][0..bytes.len], bytes);
    const masked = maskShprWord(policy, word_base, std.mem.readInt(u32, &word_bytes, .little));
    std.mem.writeInt(u32, &word_bytes, masked, .little);
    @memcpy(out[0..bytes.len], word_bytes[within..][0..bytes.len]);
    return out[0..bytes.len];
}

fn readIabrRange(policy: Policy, memory: bus.Bus, target: alias.Target, into: []u8) bus.Error!void {
    try memory.read(target.address, into);
    for (into, 0..) |*byte, idx| {
        const addr = target.address + @as(u32, @intCast(idx));
        if (!inSpan(addr, memmap.nvic.iabr, iabr_span)) continue;
        const word = (addr - memmap.nvic.iabr) / 4;
        var allowed = policy.config.wordIrqMask(word);
        if (target.view == .non_secure and allowed != 0) {
            allowed &= try memory.readWord(nvic.itns.base + word * 4);
        }
        const shift: u5 = @intCast((addr & 3) * 8);
        byte.* &= @truncate(allowed >> shift);
    }
}

fn readItnsRange(policy: Policy, memory: bus.Bus, target: alias.Target, into: []u8) bus.Error!void {
    if (!policy.has_security or target.view == .non_secure) return @memset(into, 0);
    try memory.read(target.address, into);
    for (into, 0..) |*byte, idx| {
        const addr = target.address + @as(u32, @intCast(idx));
        if (!inSpan(addr, nvic.itns.base, itns_span)) continue;
        const word = (addr - nvic.itns.base) / 4;
        const allowed = policy.config.wordIrqMask(word);
        const shift: u5 = @intCast((addr & 3) * 8);
        byte.* &= @truncate(allowed >> shift);
    }
}

fn readIprRange(policy: Policy, memory: bus.Bus, target: alias.Target, into: []u8) bus.Error!void {
    try memory.read(target.address, into);
    const pmask = policy.config.prioMask();
    for (into, 0..) |*byte, idx| {
        const addr = target.address + @as(u32, @intCast(idx));
        if (!inSpan(addr, memmap.nvic.ipr, ipr_span)) continue;
        const line = addr - memmap.nvic.ipr;
        if (line >= policy.config.irq_lines) {
            byte.* = 0;
            continue;
        }
        if (target.view == .non_secure and !(try lineIsNs(memory, @intCast(line)))) {
            byte.* = 0;
            continue;
        }
        byte.* &= pmask;
    }
}

fn writeIprBytes(policy: Policy, memory: bus.Bus, target: alias.Target, bytes: []const u8) bus.Error!void {
    if ((bytes.len != 1 and bytes.len != 2 and bytes.len != 4) or (target.address & (bytes.len - 1)) != 0) {
        return error.Unmapped;
    }
    const pmask = policy.config.prioMask();
    for (bytes, 0..) |raw, idx| {
        const line = (target.address - memmap.nvic.ipr) + @as(u32, @intCast(idx));
        if (line >= policy.config.irq_lines) continue;
        if (target.view == .non_secure and !(try lineIsNs(memory, @intCast(line)))) continue;
        const out = [1]u8{raw & pmask};
        try memory.write(memmap.nvic.ipr + line, &out);
    }
}

fn lineIsNs(memory: bus.Bus, line: u16) bus.Error!bool {
    const word = try memory.readWord(nvic.itns.wordFor(line));
    return word & nvic.itns.bitFor(line) != 0;
}

fn readIctr(policy: Policy, address: u32, into: []u8) bool {
    if (!inSpan(address, memmap.nvic.ictr, 4)) return false;
    const offset = address & 3;
    if (offset + into.len > 4) return false;
    const words = policy.config.irqWords();
    const val: u32 = if (words == 0) 0 else words - 1;
    var raw: [4]u8 = undefined;
    std.mem.writeInt(u32, &raw, val, .little);
    @memcpy(into, raw[offset..][0..into.len]);
    return true;
}

pub fn isFpScbRange(address: u32, len: usize) bool {
    return intersects(address, len, fp_scb.address.cpacr, fp_scb.width) or
        intersects(address, len, fp_scb.address.fpccr, fp_scb.width * 3);
}

fn inSpan(address: u32, base: u32, span: u32) bool {
    return address >= base and address - base < span;
}

fn intersects(address: u32, len: usize, base: u32, span: u32) bool {
    const end = @as(u64, address) + len;
    return address < @as(u64, base) + span and end > base;
}

const chip_self = @This();

const banked = chip_root.core.banked;

const BoardBus = chip_root.core.cpu.board_bus.BoardBus;

const test_dwt = chip_root.periph.dwt;

const test_fpb = chip_root.periph.fpb;

const Guest = chip_root.core.cpu.memory.guest.Guest;

const GuestBus = chip_root.core.cpu.memory.guest.bus.GuestBus;

const test_memmap = chip_root.core.memmap;

const test_nvic = chip_root.periph.nvic;

const registry = chip_root.periph.registry;

const Store = chip_root.core.cpu.memory.store.Store;

test "NVIC ISER, ISPR, IABR, ITNS and IPR enforce non-multiple-of-32 tail masks and 480-line ceiling" {
    var store = try Store.init(null);
    defer store.deinit();
    var periph = registry.Bus.init(std.testing.allocator);
    defer periph.deinit();
    const guest: Guest = .{ .store = &store };
    var state: banked.Banked = .{};
    var bb: BoardBus = .{
        .memory = GuestBus.of(&guest, false),
        .periph = &periph,
        .security = &state,
        .scs = .{
            .config = .{ .irq_lines = 98, .prio_bits = 3, .fpb_code = 4, .syst_calib = 0x8000_1234 },
            .systicks = 1,
            .has_security = true,
            .dwt_numcomp = 2,
            .fpb_wired = true,
        },
    };
    const b = bb.view();

    // Word 3 (lines 96..127) allows only bits 0..1 (lines 96..97).
    try b.writeWord(test_memmap.nvic.iser + 12, 0xFFFF_FFFF);
    try std.testing.expectEqual(@as(u32, 0x0000_0003), try b.readWord(test_memmap.nvic.iser + 12));
    try b.writeWord(test_memmap.nvic.iser + 16, 0xFFFF_FFFF);
    try std.testing.expectEqual(@as(u32, 0), try b.readWord(test_memmap.nvic.iser + 16));

    // ITNS word 3 masks to 0x3; IABR is read-only to firmware and NS-masked by ITNS.
    try b.writeWord(test_nvic.itns.base + 12, 0xFFFF_FFFE);
    try std.testing.expectEqual(@as(u32, 0x0000_0002), try b.readWord(test_nvic.itns.base + 12));
    try b.registers().writeWord(test_memmap.nvic.iabr + 12, 0xFFFF_FFFF);
    try b.writeWord(test_memmap.nvic.iabr + 12, 0);
    try std.testing.expectEqual(@as(u32, 0x0000_0003), try b.readWord(test_memmap.nvic.iabr + 12));
    try std.testing.expectEqual(@as(u32, 0x0000_0002), try b.readWord(test_memmap.nvic.iabr + 12 + 0x20000));

    // IPR word for lines 96..99: lines 96..97 mask to 0xE0, lines 98..99 are RAZ/WI.
    try b.writeWord(test_memmap.nvic.ipr + 96, 0xFFFF_FFFF);
    try std.testing.expectEqual(@as(u32, 0x0000_E0E0), try b.readWord(test_memmap.nvic.ipr + 96));
    // NS view of IPR sees only line 97 (ITNS bit 1 == 1).
    try std.testing.expectEqual(@as(u32, 0x0000_E000), try b.readWord(test_memmap.nvic.ipr + 96 + 0x20000));

    // SHPR1..3 mask priority bytes to 0xE0; systicks == 1 leaves NS SYST RES0.
    try b.writeWord(test_memmap.scb.shpr1, 0xFFFF_FFFF);
    try std.testing.expectEqual(@as(u32, 0xE0E0_E0E0), try b.readWord(test_memmap.scb.shpr1));
    try b.writeWord(test_memmap.scb.shpr2, 0xFFFF_FFFF);
    try std.testing.expectEqual(@as(u32, 0xE000_0000), try b.readWord(test_memmap.scb.shpr2));
    try std.testing.expectEqual(@as(u32, 0x8000_1234), try b.readWord(test_memmap.syst.calib));
    try std.testing.expectEqual(@as(u32, 0), try b.readWord(test_memmap.syst.calib + 0x20000));

    // DWT_CTRL.NUMCOMP and FP_CTRL.NUM_CODE stay read-only across writes.
    try b.writeWord(test_dwt.base, 1);
    try std.testing.expectEqual(@as(u32, 0x2000_0001), try b.readWord(test_dwt.base));
    try b.writeWord(test_fpb.base, test_fpb.ctrl_bits.key | test_fpb.ctrl_bits.enable);
    try std.testing.expectEqual(test_fpb.ctrlValue(true, 4), try b.readWord(test_fpb.base));
}

test "480 external IRQs address word 14 and IPR byte 479 cleanly" {
    var store = try Store.init(null);
    defer store.deinit();
    var periph = registry.Bus.init(std.testing.allocator);
    defer periph.deinit();
    const guest: Guest = .{ .store = &store };
    var bb: BoardBus = .{
        .memory = GuestBus.of(&guest, false),
        .periph = &periph,
        .scs = .{ .config = .{ .irq_lines = 480, .prio_bits = 4 } },
    };
    const b = bb.view();
    try b.writeWord(test_memmap.nvic.iser + 14 * 4, 0x8000_0000);
    try std.testing.expectEqual(@as(u32, 0x8000_0000), try b.readWord(test_memmap.nvic.iser + 14 * 4));
    try b.writeWord(test_memmap.nvic.iser + 15 * 4, 0xFFFF_FFFF);
    try std.testing.expectEqual(@as(u32, 0), try b.readWord(test_memmap.nvic.iser + 15 * 4));
    const byte_in = [1]u8{0xAF};
    try b.write(test_memmap.nvic.ipr + 479, &byte_in);
    var byte_out: [1]u8 = undefined;
    try b.read(test_memmap.nvic.ipr + 479, &byte_out);
    try std.testing.expectEqual(@as(u8, 0xA0), byte_out[0]);
}

test "ICTR reports INTLINESNUM, ignores writes, and exposes Secure vs NS alias" {
    var store = try Store.init(null);
    defer store.deinit();
    var periph = registry.Bus.init(std.testing.allocator);
    defer periph.deinit();
    const guest: Guest = .{ .store = &store };
    var state: banked.Banked = .{};
    const cases = [_]struct { lines: u16, expected: u32 }{
        .{ .lines = 0, .expected = 0 },
        .{ .lines = 96, .expected = 2 },
        .{ .lines = 98, .expected = 3 },
        .{ .lines = 480, .expected = 14 },
    };
    for (cases) |c| {
        var bb: BoardBus = .{
            .memory = GuestBus.of(&guest, false),
            .periph = &periph,
            .security = &state,
            .scs = .{ .config = .{ .irq_lines = c.lines }, .has_security = true },
        };
        const b = bb.view();
        state.current = .secure;
        try b.writeWord(test_memmap.nvic.ictr, 0xDEAD_BEEF);
        try std.testing.expectEqual(c.expected, try b.readWord(test_memmap.nvic.ictr));
        try std.testing.expectEqual(c.expected, try b.readWord(test_memmap.nvic.ictr + 0x20000));
        state.current = .non_secure;
        try std.testing.expectEqual(c.expected, try b.readWord(test_memmap.nvic.ictr));
        try std.testing.expectEqual(@as(u32, 0), try b.readWord(test_memmap.nvic.ictr + 0x20000));
    }
}

test "has_fpu = false gates CPACR and FPCCR..FPDSCR as RAZ/WI across both banks" {
    var store = try Store.init(null);
    defer store.deinit();
    var periph = registry.Bus.init(std.testing.allocator);
    defer periph.deinit();
    const guest: Guest = .{ .store = &store };
    var state: banked.Banked = .{};
    var bb: BoardBus = .{
        .memory = GuestBus.of(&guest, false),
        .periph = &periph,
        .security = &state,
        .scs = .{ .has_security = true, .has_fpu = false },
    };
    const b = bb.view();
    const fp_at = chip_root.core.cpu.fpu.scb.address;
    const regs = [_]u32{ fp_at.cpacr, fp_at.fpccr, fp_at.fpcar, fp_at.fpdscr };
    for ([_]banked.State{ .secure, .non_secure }) |sec| {
        state.current = sec;
        for (regs) |reg| {
            try b.writeWord(reg, 0xFFFF_FFFF);
            try b.writeWord(reg + 0x20000, 0xFFFF_FFFF);
            try std.testing.expectEqual(@as(u32, 0), try b.readWord(reg));
            try std.testing.expectEqual(@as(u32, 0), try b.readWord(reg + 0x20000));
        }
    }
}

test "Policy serves read-only M55 ID and MVFR registers through SCS and ignores writes" {
    const scs_regs = chip_self;
    const t_id_regs = chip_root.periph.id_regs;
    const Profile = chip_root.core.cpu.decode.profile.Profile;
    var store = try Store.init(null);
    defer store.deinit();
    const ram: Guest = .{ .store = &store };
    var backing = GuestBus.of(&ram, false);
    const view = backing.view();
    const policy: scs_regs.Policy = .{
        .has_security = true,
        .id = Profile.m55.idBank(true, 8),
    };

    const reads = [_]struct { addr: u32, expect: u32 }{
        .{ .addr = t_id_regs.addr.id_pfr0, .expect = 0x2000_0030 },
        .{ .addr = t_id_regs.addr.id_pfr1, .expect = 0x0000_0230 },
        .{ .addr = t_id_regs.addr.id_isar5, .expect = 0x0000_0000 },
        .{ .addr = t_id_regs.addr.mvfr0, .expect = 0x1011_0221 },
        .{ .addr = t_id_regs.addr.mvfr1, .expect = 0x1210_0211 },
    };
    for (reads) |case| {
        try std.testing.expect(try scs_regs.write(policy, view, case.addr, true, &.{ 0xFF, 0xFF, 0xFF, 0xFF }));
        var buf: [4]u8 = @splat(0);
        try std.testing.expect(try scs_regs.read(policy, view, case.addr, true, &buf));
        try std.testing.expectEqual(case.expect, std.mem.readInt(u32, &buf, .little));

        var ns_alias: [4]u8 = @splat(0xAA);
        try std.testing.expect(try scs_regs.read(policy, view, case.addr + 0x0002_0000, false, &ns_alias));
        try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, &ns_alias, .little));
    }
}
