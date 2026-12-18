//! Reset from the vector table: what the processor does before its first
//! instruction. Word 0 is the initial Main stack pointer and word 1 is the
//! reset handler, whose bit 0 becomes EPSR.T.
const std = @import("std");

const bus = @import("bus.zig");
const Cpu = @import("cpu.zig").Cpu;
const regs_mod = @import("regs.zig");

const chip_root = @import("../../root.zig");

const test_ram = @import("exception/test_ram.zig");

pub const scs = @import("exception/reset_scs.zig");

/// LR after reset. All ones is an illegal exception return, so a reset
/// handler that returns faults instead of running off into memory.
const lr_at_reset: u32 = 0xFFFF_FFFF;

fn fromVectorTable(regs: *regs_mod.Regs, from: bus.Bus, vtor: u32) bus.Error!void {
    const initial_sp = try from.readWord(vtor);
    const handler = try from.readWord(vtor +% 4);
    regs.* = .{};
    regs.setMsp(initial_sp & ~@as(u32, 3));
    regs.lr = lr_at_reset;
    regs.pc = handler & ~@as(u32, 1);
    if (handler & 1 != 0) regs.xpsr = regs_mod.xpsr_bits.thumb;
}

/// Warm and initial reset share architectural defaults, while cumulative
/// execution counters and embedding hooks retain their identity. The first
/// reset of a core is its power-on: the SCS words the board or a fixture
/// seeded before it are that boot's configuration and stay. Every later one
/// is a reboot, and clears what the guest left in both banks, however little
/// ran in between.
pub fn cpu(core: *Cpu, vtor: u32) bus.Error!void {
    var fresh: regs_mod.Regs = .{};
    try fromVectorTable(&fresh, core.bus, vtor);
    core.trip.drop(core);
    core.banked = .{};
    if (core.booted) {
        try scs.clearFor(core.bus, core.profile.irq_lines, core.profile.init_vtor);
    } else if (core.profile.init_vtor) |seed| {
        try scs.seedVtor(core.bus, seed);
    }
    core.booted = true;
    core.regs = fresh;
    core.fp = .{};
    core.exclusive = null;
    core.entering_non_secure = false;
    core.secure_faults = 0;
    core.vtor = vtor;
    core.raised = null;
    core.active = .{};
    core.event = false;
    core.waiting = null;
    core.trip = .{};
    if (core.quiet) |q| q.stirAll();
    if (core.cut) |edge| _ = edge.take();
    if (core.blocks) |cache| cache.clear();
}

const test_bus = chip_root.core.cpu.bus;

const test_regs = chip_root.core.cpu.regs;

const reset = @This();

const Table = struct {
    words: []const u32,

    fn view(self: *Table) test_bus.Bus {
        return .{ .ctx = self, .vtable = &.{ .read = read, .write = write } };
    }

    fn read(ctx: *anyopaque, address: u32, into: []u8) test_bus.Error!void {
        const self: *Table = @ptrCast(@alignCast(ctx));
        const at = address / 4;
        if (into.len != 4 or address % 4 != 0 or at >= self.words.len) return test_bus.Error.Unmapped;
        std.mem.writeInt(u32, into[0..4], self.words[at], .little);
    }

    fn write(ctx: *anyopaque, address: u32, from: []const u8) test_bus.Error!void {
        _ = .{ ctx, address, from };
        return test_bus.Error.Unmapped;
    }
};

test "reset loads MSP and the handler and sets T from bit 0" {
    var table: Table = .{ .words = &.{ 0x2200_0000, 0x0200_0401 } };
    var r: test_regs.Regs = .{ .psp = 0x1234, .control = 3 };
    try reset.fromVectorTable(&r, table.view(), 0);
    try std.testing.expectEqual(@as(u32, 0x2200_0000), r.msp);
    try std.testing.expectEqual(@as(u32, 0x0200_0400), r.pc);
    try std.testing.expectEqual(test_regs.xpsr_bits.thumb, r.xpsr);
    try std.testing.expectEqual(reset.lr_at_reset, r.lr);
    try std.testing.expectEqual(@as(u32, 0), r.control);
    try std.testing.expectEqual(@as(u32, 0), r.psp);
}

test "an even reset handler leaves T clear" {
    var table: Table = .{ .words = &.{ 0x2200_0000, 0x0200_0400 } };
    var r: test_regs.Regs = .{};
    try reset.fromVectorTable(&r, table.view(), 0);
    try std.testing.expectEqual(@as(u32, 0), r.xpsr & test_regs.xpsr_bits.thumb);
}

test "a vector table nothing answers for fails the reset" {
    var table: Table = .{ .words = &.{0x2200_0000} };
    var r: test_regs.Regs = .{};
    try std.testing.expectError(test_bus.Error.Unmapped, reset.fromVectorTable(&r, table.view(), 0));
}

test "reset re-arms both stack low-water marks" {
    var table: Table = .{ .words = &.{ 0x2200_2000, 0x0200_0401 } };
    var r: test_regs.Regs = .{ .low_msp = 0x2200_0100, .low_psp = 0x2200_0200 };
    try reset.fromVectorTable(&r, table.view(), 0);
    try std.testing.expectEqual(@as(u32, 0x2200_2000), r.low_msp);
    try std.testing.expectEqual(test_regs.never_low, r.low_psp);
}

test "CPU foundation warm reset clears security FP exclusives and keeps cumulative slots" {
    const fixture = test_ram;
    var ram = fixture.Ram{};
    ram.putHalf(fixture.code, 0xBF00);
    var t_cpu = try fixture.boot(&ram);
    try std.testing.expect(t_cpu.step() == null);
    t_cpu.banked.current = .non_secure;
    t_cpu.banked.other.msp = 0x2000_1000;
    t_cpu.banked.other.primask = 1;
    t_cpu.fp.context.fpccr.lspact = 1;
    t_cpu.fp.context.fpcar = fixture.base + 0x200;
    t_cpu.fp.bank.s[0] = 0xABCD;
    t_cpu.exclusive = fixture.base;
    t_cpu.entering_non_secure = true;
    t_cpu.waiting = .event;
    t_cpu.event = true;
    t_cpu.secure_faults = 7;
    t_cpu.raised = 11;
    try t_cpu.reset(fixture.base);
    try std.testing.expectEqual(chip_root.core.banked.State.secure, t_cpu.banked.current);
    try std.testing.expect(std.meta.eql(chip_root.core.banked.Banked{}, t_cpu.banked));
    try std.testing.expect(std.meta.eql(chip_root.core.cpu.fpu.state.State{}, t_cpu.fp));
    try std.testing.expect(t_cpu.exclusive == null);
    try std.testing.expect(t_cpu.waiting == null and !t_cpu.event);
    try std.testing.expect(t_cpu.raised == null and !t_cpu.entering_non_secure);
    try std.testing.expectEqual(@as(u32, 0), t_cpu.secure_faults);
    try std.testing.expectEqual(@as(u64, 1), t_cpu.retired);
    try std.testing.expectEqual(@as(u64, 1), t_cpu.slots);
    try std.testing.expectEqual(@as(u64, 0), t_cpu.sync_entries);
    try std.testing.expect(t_cpu.step() == null);
    try std.testing.expectEqual(@as(u64, 2), t_cpu.slots);
}

test "CPU foundation warm reset prevents stale IRQ and banked system pends before handler" {
    const fixture = test_ram;
    const memmap = chip_root.core.memmap;
    var ram = fixture.Ram{};
    ram.putHalf(fixture.code, 0xBF00);
    var t_cpu = try fixture.boot(&ram);
    var nvic = chip_root.core.cpu.exception.nvic_source.NvicSource{ .banked = &t_cpu.banked };
    t_cpu.source = nvic.source();
    ram.putWord(fixture.base + 16 * 4, fixture.handler | 1);
    ram.putWord(memmap.nvic.iser, 1);
    ram.putWord(memmap.nvic.ispr, 1);
    ram.putWord(memmap.scb.vtor, fixture.base);
    ram.putWord(memmap.scb.icsr + 0x20000, (1 << 26) | (1 << 28));
    ram.putWord(memmap.syst.csr, 7);
    ram.putWord(memmap.syst.csr + 0x20000, 7);
    t_cpu.banked.current = .non_secure;
    try t_cpu.reset(fixture.base);
    try std.testing.expectEqual(chip_root.core.cpu.cpu.Stop.count, t_cpu.run(1));
    try std.testing.expectEqual(fixture.code + 2, t_cpu.regs.pc);
    try std.testing.expectEqual(@as(usize, 0), t_cpu.active.depth);
    try std.testing.expectEqual(@as(u32, 0), ram.word(memmap.scb.vtor));
    try std.testing.expectEqual(@as(u32, 0), ram.word(memmap.scb.icsr + 0x20000));
    try std.testing.expectEqual(@as(u32, 0), ram.word(memmap.syst.csr));
    try std.testing.expectEqual(@as(u32, 0), ram.word(memmap.syst.csr + 0x20000));
}

test "CPU foundation the first reset keeps the seeded SCS and every later reset clears it" {
    const fixture = test_ram;
    const memmap = chip_root.core.memmap;
    const t_Cpu = chip_root.core.cpu.cpu.Cpu;
    const seeded = [_]u32{
        memmap.nvic.iser,           memmap.nvic.ipr,           memmap.scb.shcsr,
        memmap.scb.shpr3,           memmap.syst.rvr,           memmap.scb.shcsr + 0x20000,
        memmap.nvic.iser + 0x20000, memmap.syst.rvr + 0x20000,
    };
    var ram = fixture.Ram{};
    ram.putHalf(fixture.code, 0xBF00);
    for (seeded) |at| {
        ram.putWord(at, 0x0007_0001);
    }
    var t_t_cpu = try fixture.boot(&ram);
    // Power-on: the configuration seeded before the first reset is the boot's.
    try std.testing.expect(t_t_cpu.booted);
    for (seeded) |at| {
        try std.testing.expectEqual(@as(u32, 0x0007_0001), ram.word(at));
    }
    try std.testing.expectEqual(@as(u64, 0), t_t_cpu.slots);

    // A reboot before a single slot ran is still a reboot.
    try t_t_cpu.reset(fixture.base);
    for (seeded) |at| {
        try std.testing.expectEqual(@as(u32, 0), ram.word(at));
    }
    try std.testing.expectEqual(@as(u64, 0), t_t_cpu.slots);
    try std.testing.expectEqual(fixture.code, t_t_cpu.regs.pc);

    // And again with what a guest left behind after running.
    for (seeded) |at| {
        ram.putWord(at, 0x0007_0001);
    }
    try std.testing.expect(t_t_cpu.step() == null);
    try t_t_cpu.reset(fixture.base);
    for (seeded) |at| {
        try std.testing.expectEqual(@as(u32, 0), ram.word(at));
    }
    try std.testing.expectEqual(@as(u64, 1), t_t_cpu.slots);
    try std.testing.expectEqual(@as(u64, 1), t_t_cpu.retired);
    try std.testing.expectEqual(chip_root.core.cpu.cpu.Stop.count, t_t_cpu.run(1));
    try std.testing.expectEqual(fixture.code + 2, t_t_cpu.regs.pc);
    try std.testing.expectEqual(@as(u64, 2), t_t_cpu.slots);

    // Power-on belongs to the core, not the bus: another core's first reset
    // on the same memory keeps what was seeded for it.
    for (seeded) |at| {
        ram.putWord(at, 0x0007_0001);
    }
    var other: t_Cpu = .{ .bus = ram.view() };
    try std.testing.expect(!other.booted);
    try other.reset(fixture.base);
    for (seeded) |at| {
        try std.testing.expectEqual(@as(u32, 0x0007_0001), ram.word(at));
    }
}

test "CPU foundation a failed first reset leaves the core unbooted" {
    var table: Table = .{ .words = &.{0x2200_2000} };
    var t_cpu: chip_root.core.cpu.cpu.Cpu = .{ .bus = table.view() };
    try std.testing.expectError(test_bus.Error.Unmapped, t_cpu.reset(0));
    try std.testing.expect(!t_cpu.booted);
}

test {
    _ = scs;
}
