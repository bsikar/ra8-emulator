//! WFI and WFE waiting (RA8EMU-129).
//!
//! A core that waits stops executing until something would wake it. Nothing
//! it waits on changes until the peripherals move, and they move only at a
//! boundary, so `Cpu.run` ends the stretch when the core is still asleep and
//! the board's clock goes straight to its next edge.
const std = @import("std");

const active = @import("active.zig");
const bus = @import("../bus.zig");
const Cpu = @import("../cpu.zig").Cpu;
const dispatch = @import("dispatch.zig");

const chip_root = @import("../../../root.zig");
const Fake_mod = @import("test_fake_source.zig");
const fixture = @import("test_ram.zig");

/// What the core is waiting for.
pub const Wait = enum {
    /// WFI: a pending exception that would preempt if PRIMASK were clear.
    interrupt,
    /// WFE: the event register, which entry, return, SEV and SEVONPEND set.
    event,
};

/// SCR and its SEVONPEND bit: a pend then sets the event register.
pub const scr: u32 = 0xE000_ED10;
const sevonpend: u32 = 1 << 4;

/// Whether a core waiting for `why` wakes now. A WFE that wakes on the
/// event register consumes it.
pub fn wakes(cpu: *Cpu, why: Wait) bus.Error!bool {
    const from = cpu.source orelse return true;
    if (try from.winner(cpu.bus)) |winner| {
        const r = &cpu.regs;
        const split = dispatch.prigroup(cpu.bus);
        const bar = active.executionPriority(&cpu.active, 0, r.basepri, r.faultmask, split);
        if (active.effectivePriority(winner, split) < bar) return true;
        const control = cpu.bus.readWord(scr) catch 0;
        if (why == .event and control & sevonpend != 0) cpu.event = true;
    }
    if (why == .event and cpu.event) {
        cpu.event = false;
        return true;
    }
    return false;
}

const Fake = Fake_mod.Fake;

const sleep = @This();

const pendsv: u9 = 14;

const nop: u16 = 0xBF00;

const wfi: u16 = 0xBF30;

const wfe: u16 = 0xBF20;

const bx_lr: u16 = 0x4770;

/// Thread code is `first` and then NOPs; PendSV goes to a NOP and BX LR.
fn setup(ram: *fixture.Ram, fake: *Fake, first: u16) !chip_root.core.cpu.cpu.Cpu {
    var at = fixture.code + 2;
    while (at < fixture.code + 0x40) : (at += 2) {
        ram.putHalf(at, nop);
    }
    ram.putHalf(fixture.code, first);
    ram.putHalf(fixture.handler, nop);
    ram.putHalf(fixture.handler + 2, bx_lr);
    ram.putWord(fixture.base + 4 * @as(u32, pendsv), fixture.handler | 1);
    var cpu = try fixture.boot(ram);
    cpu.source = fake.source();
    return cpu;
}

test "wfi with nothing pending sleeps and the rest of the stretch goes by" {
    var ram: fixture.Ram = .{};
    var fake: Fake = .{};
    var cpu = try setup(&ram, &fake, wfi);
    try std.testing.expectEqual(chip_root.core.cpu.cpu.Stop.count, cpu.run(100));
    try std.testing.expectEqual(@as(u64, 1), cpu.retired);
    try std.testing.expectEqual(@as(?sleep.Wait, .interrupt), cpu.waiting);
    try std.testing.expectEqual(fixture.code + 2, cpu.regs.pc);
    _ = cpu.run(100);
    try std.testing.expectEqual(@as(u64, 1), cpu.retired);
}

test "an interrupt wakes wfi, runs its handler and resumes after the wfi" {
    var ram: fixture.Ram = .{};
    var fake: Fake = .{};
    var cpu = try setup(&ram, &fake, wfi);
    _ = cpu.run(10);
    fake.pending = .{ .number = pendsv, .priority = 0x80 };
    _ = cpu.run(1); // taken, then the handler's NOP
    try std.testing.expectEqual(@as(?sleep.Wait, null), cpu.waiting);
    try std.testing.expectEqual(fixture.handler + 2, cpu.regs.pc);
    _ = cpu.run(1); // BX LR
    try std.testing.expectEqual(fixture.code + 2, cpu.regs.pc);
}

test "PRIMASK holds the interrupt but still wakes wfi" {
    var ram: fixture.Ram = .{};
    var fake: Fake = .{};
    var cpu = try setup(&ram, &fake, wfi);
    cpu.regs.primask = 1;
    _ = cpu.run(10);
    fake.pending = .{ .number = pendsv, .priority = 0x80 };
    _ = cpu.run(1);
    try std.testing.expectEqual(@as(?sleep.Wait, null), cpu.waiting);
    try std.testing.expectEqual(fixture.code + 4, cpu.regs.pc);
    try std.testing.expectEqual(@as(u32, 0), fake.taken);
}

test "wfe with the event clear sleeps until an interrupt is taken" {
    var ram: fixture.Ram = .{};
    var fake: Fake = .{};
    var cpu = try setup(&ram, &fake, wfe);
    _ = cpu.run(10);
    try std.testing.expectEqual(@as(?sleep.Wait, .event), cpu.waiting);
    fake.pending = .{ .number = pendsv, .priority = 0x80 };
    _ = cpu.run(1);
    try std.testing.expectEqual(@as(?sleep.Wait, null), cpu.waiting);
    try std.testing.expectEqual(@as(u32, 1), fake.taken);
}

test "a pend that cannot preempt wakes wfe only under SEVONPEND" {
    var ram: fixture.Ram = .{};
    var fake: Fake = .{};
    var cpu = try setup(&ram, &fake, wfe);
    cpu.regs.basepri = 0x40;
    _ = cpu.run(10);
    fake.pending = .{ .number = pendsv, .priority = 0x80 };
    _ = cpu.run(5);
    try std.testing.expectEqual(@as(?sleep.Wait, .event), cpu.waiting);
    ram.putWord(sleep.scr, sleep.sevonpend);
    _ = cpu.run(1);
    try std.testing.expectEqual(@as(?sleep.Wait, null), cpu.waiting);
    try std.testing.expect(!cpu.event);
    try std.testing.expectEqual(fixture.code + 4, cpu.regs.pc);
}

test "wfe with the event already set does not sleep" {
    var ram: fixture.Ram = .{};
    var fake: Fake = .{};
    var cpu = try setup(&ram, &fake, wfe);
    cpu.event = true;
    _ = cpu.run(3);
    try std.testing.expectEqual(@as(?sleep.Wait, null), cpu.waiting);
    try std.testing.expectEqual(@as(u64, 3), cpu.retired);
}

test "with no exception source wfi completes at once" {
    var ram: fixture.Ram = .{};
    var fake: Fake = .{};
    var cpu = try setup(&ram, &fake, wfi);
    cpu.source = null;
    _ = cpu.run(3);
    try std.testing.expectEqual(@as(u64, 3), cpu.retired);
}

test "NMI wakes WFI even while FAULTMASK is set" {
    var ram: fixture.Ram = .{};
    var fake: Fake = .{};
    var cpu = try setup(&ram, &fake, wfi);
    ram.putWord(fixture.base + 2 * 4, fixture.handler | 1);
    cpu.regs.faultmask = 1;
    _ = cpu.run(4);
    try std.testing.expectEqual(@as(?sleep.Wait, .interrupt), cpu.waiting);
    fake.pending = .{ .number = 2, .priority = 0 };
    try std.testing.expect(try sleep.wakes(&cpu, .interrupt));
}
