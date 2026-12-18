//! Classify faults raised by exception-frame stack accesses.
//!
//! Exception entry uses privileged stack stores; exception return uses the
//! privilege of the context being restored. An MPU refusal is a MemManage
//! stacking or unstacking error; any other failed bus access is the
//! corresponding BusFault. Neither fault makes MMFAR or BFAR valid.

const std = @import("std");

const regs = @import("../regs.zig");

const Cpu = @import("../cpu.zig").Cpu;
const status = @import("../../../periph/fault/status.zig");

const chip_root = @import("../../../root.zig");
const fake_source = @import("test_fake_source.zig");
const fixture = @import("test_ram.zig");

pub const Failure = enum { mem_manage, bus_fault };
pub const Phase = enum { stacking, unstacking };
pub const UnstackError = error{ MemManageUnstack, BusUnstack };

/// Exception entry's automatic frame stores are privileged. HardFault and
/// NMI disable the MPU unless HFNMIENA keeps it active.
pub fn beginEntry(cpu: *Cpu, number: u9) void {
    if (cpu.mpu) |check| check.arm(true, cpu.boosted() or number == 2 or number == 3);
}

/// Unstacking uses the privilege of the context being restored, not Handler
/// mode's privilege.
pub fn beginReturn(cpu: *Cpu, thread: bool) void {
    const outer = if (thread) null else cpu.active.returningTo();
    const boosted = cpu.regs.faultmask != 0 or if (outer) |entry| entry.number == 2 or entry.number == 3 else false;
    if (cpu.mpu) |check| check.arm(!thread or cpu.regs.control & regs.control_bits.npriv == 0, boosted);
}

pub fn end(cpu: *Cpu) void {
    if (cpu.mpu) |check| check.disarm();
}

/// A failed bus access was caused by the MPU exactly when its latch names the
/// refused address. Reading the latch also leaves it ready for the handler.
pub fn failure(cpu: *Cpu) Failure {
    if (cpu.mpu) |check| if (check.take() != null) return .mem_manage;
    return .bus_fault;
}

pub fn cause(failed: Failure, phase: Phase) status.Cause {
    return switch (phase) {
        .stacking => if (failed == .mem_manage) .mstkerr else .stkerr,
        .unstacking => if (failed == .mem_manage) .munstkerr else .unstkerr,
    };
}

pub fn unstackError(cpu: *Cpu) UnstackError {
    return if (failure(cpu) == .mem_manage) error.MemManageUnstack else error.BusUnstack;
}

const bus = chip_root.core.cpu.bus;

const memmap = chip_root.core.memmap;

const test_mpu = chip_root.periph.mpu;

const mpu_check = chip_root.core.cpu.board_bus.mpu_check;

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const Stop = chip_root.core.cpu.cpu.Stop;

const dispatch = chip_root.core.cpu.exception.dispatch;

const mem_handler: u32 = fixture.base + 0x180;

const bus_handler: u32 = fixture.base + 0x1C0;

const hard_handler: u32 = fixture.base + 0x1E0;

const memfaultena: u32 = 1 << 16;

const busfaultena: u32 = 1 << 17;

const test_mstkerr: u32 = 1 << 4;

const test_munstkerr: u32 = 1 << 3;

const test_stkerr: u32 = 1 << 12;

const test_unstkerr: u32 = 1 << 11;

const forced: u32 = 1 << 30;

const RoutedRam = struct {
    ram: *fixture.Ram,
    check: ?*mpu_check.Check = null,
    refuse_reads: bool = false,
    refuse_writes: bool = false,
    first: u32 = fixture.msp_top - 0x20,
    last: u32 = fixture.msp_top - 1,

    fn view(self: *RoutedRam) bus.Bus {
        return .{ .ctx = self, .vtable = &.{ .read = read, .write = write } };
    }

    fn within(self: *const RoutedRam, address: u32, len: usize) bool {
        const t_end = @as(u64, address) + len;
        return address <= self.last and t_end > self.first;
    }

    fn read(ctx: *anyopaque, address: u32, into: []u8) bus.Error!void {
        const self: *RoutedRam = @ptrCast(@alignCast(ctx));
        if (self.check) |check| if (!check.allows(address, .load)) return error.Unmapped;
        if (self.refuse_reads and self.within(address, into.len)) return error.Unmapped;
        return self.ram.view().read(address, into);
    }

    fn write(ctx: *anyopaque, address: u32, bytes: []const u8) bus.Error!void {
        const self: *RoutedRam = @ptrCast(@alignCast(ctx));
        if (self.check) |check| if (!check.allows(address, .store)) return error.Unmapped;
        if (self.refuse_writes and self.within(address, bytes.len)) return error.Unmapped;
        return self.ram.view().write(address, bytes);
    }
};

fn putProgram(ram: *fixture.Ram) void {
    ram.putHalf(fixture.code, 0xDF00); // svc #0
    ram.putHalf(fixture.code + 2, 0xBF00); // nop
    ram.putHalf(mem_handler, 0x4770); // bx lr
    ram.putHalf(bus_handler, 0x4770);
    ram.putHalf(hard_handler, 0x4770);
    ram.putWord(fixture.base + 3 * 4, hard_handler | 1);
    ram.putWord(fixture.base + 4 * 4, mem_handler | 1);
    ram.putWord(fixture.base + 5 * 4, bus_handler | 1);
    ram.putWord(memmap.scb.shpr2, 0x8000_0000); // SVC priority 0x80
}

fn stackUnit() test_mpu.Mpu {
    var unit: test_mpu.Mpu = .{};
    unit.table[0] = test_mpu.Region.fromPair(
        fixture.base | test_mpu.field.rbar_ap_unprivileged,
        ((fixture.base + 0x3FF) & test_mpu.field.address) | test_mpu.field.rlar_enable,
    );
    unit.table[1] = test_mpu.Region.fromPair(
        (fixture.msp_top - 0x20) | test_mpu.field.rbar_ap_unprivileged | test_mpu.field.rbar_ap_ro,
        ((fixture.msp_top - 1) & test_mpu.field.address) | test_mpu.field.rlar_enable,
    );
    unit.ctrl = test_mpu.field.ctrl_enable;
    return unit;
}

fn boot(ram: *fixture.Ram, routed: *RoutedRam) !test_Cpu {
    putProgram(ram);
    var cpu = try fixture.boot(ram);
    cpu.bus = routed.view();
    return cpu;
}

fn ipsr(cpu: *const test_Cpu) u32 {
    return cpu.regs.xpsr & 0x1FF;
}

test "an MPU-refused exception push takes MemManage with MSTKERR" {
    var ram: fixture.Ram = .{};
    ram.putWord(memmap.scb.shcsr, memfaultena);
    var unit = stackUnit();
    var check: mpu_check.Check = .{ .unit = &unit };
    var routed: RoutedRam = .{ .ram = &ram, .check = &check };
    var cpu = try boot(&ram, &routed);
    cpu.mpu = &check;

    try std.testing.expectEqual(@as(?Stop, null), cpu.step());
    try std.testing.expectEqual(mem_handler, cpu.regs.pc);
    try std.testing.expectEqual(@as(u32, 4), ipsr(&cpu));
    try std.testing.expectEqual(test_mstkerr, ram.word(memmap.scb.cfsr));
    try std.testing.expectEqual(fixture.msp_top - 0x20, cpu.regs.msp);
}

test "a bus-refused exception push takes BusFault with STKERR" {
    var ram: fixture.Ram = .{};
    ram.putWord(memmap.scb.shcsr, busfaultena);
    var routed: RoutedRam = .{ .ram = &ram, .refuse_writes = true };
    var cpu = try boot(&ram, &routed);

    try std.testing.expectEqual(@as(?Stop, null), cpu.step());
    try std.testing.expectEqual(bus_handler, cpu.regs.pc);
    try std.testing.expectEqual(@as(u32, 5), ipsr(&cpu));
    try std.testing.expectEqual(test_stkerr, ram.word(memmap.scb.cfsr));
    try std.testing.expectEqual(fixture.msp_top - 0x20, cpu.regs.msp);
    try std.testing.expect(ram.word(memmap.scb.shcsr) & (1 << 15) != 0);
}

test "a disabled stacking BusFault escalates to HardFault" {
    var ram: fixture.Ram = .{};
    var routed: RoutedRam = .{ .ram = &ram, .refuse_writes = true };
    var cpu = try boot(&ram, &routed);

    try std.testing.expectEqual(@as(?Stop, null), cpu.step());
    try std.testing.expectEqual(hard_handler, cpu.regs.pc);
    try std.testing.expectEqual(test_stkerr, ram.word(memmap.scb.cfsr));
    try std.testing.expectEqual(forced, ram.word(memmap.scb.hfsr));
}

test "a higher-priority original exception leaves stacking BusFault pending" {
    var ram: fixture.Ram = .{};
    ram.putWord(memmap.scb.shcsr, busfaultena);
    var routed: RoutedRam = .{ .ram = &ram, .refuse_writes = true };
    var cpu = try boot(&ram, &routed);
    ram.putWord(memmap.scb.shpr1, 0x0000_FF00); // BusFault priority 0xFF
    ram.putWord(memmap.scb.shpr2, 0); // SVC priority 0

    try std.testing.expectEqual(@as(?Stop, null), cpu.step());
    try std.testing.expectEqual(fixture.handler, cpu.regs.pc);
    try std.testing.expectEqual(@as(u32, 11), ipsr(&cpu));
    try std.testing.expectEqual(test_stkerr, ram.word(memmap.scb.cfsr));
    try std.testing.expect(ram.word(memmap.scb.shcsr) & (1 << 14) != 0);
}

test "a polled IRQ stack failure retargets the fault and leaves the IRQ pending" {
    var ram: fixture.Ram = .{};
    ram.putWord(memmap.scb.shcsr, busfaultena);
    ram.putWord(fixture.base + 16 * 4, fixture.handler | 1);
    var routed: RoutedRam = .{ .ram = &ram, .refuse_writes = true };
    var cpu = try boot(&ram, &routed);
    ram.putHalf(bus_handler, 0xBF00); // nop
    var source: fake_source.Fake = .{ .pending = .{ .number = 16, .priority = 0x80 } };
    cpu.source = source.source();

    try std.testing.expectEqual(.count, std.meta.activeTag(cpu.run(1)));
    try std.testing.expectEqual(bus_handler + 2, cpu.regs.pc);
    try std.testing.expectEqual(test_stkerr, ram.word(memmap.scb.cfsr));
    try std.testing.expect(source.pending != null);
    try std.testing.expectEqual(@as(u32, 0), source.taken);
}

test "a disabled pending derived fault waits until re-enabled" {
    var ram: fixture.Ram = .{};
    ram.putWord(memmap.scb.shcsr, 1 << 14);
    var routed: RoutedRam = .{ .ram = &ram };
    var cpu = try boot(&ram, &routed);

    try std.testing.expect(!try dispatch.poll(&cpu));
    try std.testing.expect(ram.word(memmap.scb.shcsr) & (1 << 14) != 0);
    ram.putWord(memmap.scb.shcsr, busfaultena | (1 << 14));
    try std.testing.expect(try dispatch.poll(&cpu));
    try std.testing.expectEqual(bus_handler, cpu.regs.pc);
    try std.testing.expectEqual(@as(u32, 0), ram.word(memmap.scb.shcsr) & (1 << 14));
}

test "a pending fault wins equal preemption group by raw priority" {
    var ram: fixture.Ram = .{};
    ram.putWord(memmap.scb.shcsr, busfaultena | (1 << 14));
    ram.putWord(memmap.scb.shpr1, 0x0000_4000);
    ram.putWord(memmap.scb.aircr, 7 << 8);
    ram.putWord(fixture.base + 16 * 4, fixture.handler | 1);
    var routed: RoutedRam = .{ .ram = &ram };
    var cpu = try boot(&ram, &routed);
    var source: fake_source.Fake = .{ .pending = .{ .number = 16, .priority = 0x60 } };
    cpu.source = source.source();

    try std.testing.expect(try dispatch.poll(&cpu));
    try std.testing.expectEqual(bus_handler, cpu.regs.pc);
    try std.testing.expect(source.pending != null);
}

test "a preserved synchronous SVC is dispatched and cleared" {
    var ram: fixture.Ram = .{};
    ram.putWord(memmap.scb.shcsr, 1 << 15);
    var routed: RoutedRam = .{ .ram = &ram };
    var cpu = try boot(&ram, &routed);

    try std.testing.expect(try dispatch.poll(&cpu));
    try std.testing.expectEqual(fixture.handler, cpu.regs.pc);
    try std.testing.expectEqual(@as(u32, 0), ram.word(memmap.scb.shcsr) & (1 << 15));
}

test "a stacking fault under FAULTMASK locks up" {
    var ram: fixture.Ram = .{};
    ram.putWord(memmap.scb.shcsr, busfaultena);
    var routed: RoutedRam = .{ .ram = &ram, .refuse_writes = true };
    var cpu = try boot(&ram, &routed);
    cpu.regs.faultmask = 1;

    try std.testing.expectEqual(fixture.code, cpu.step().?.bus_fault);
}

test "HardFault stacking bypasses an MPU without HFNMIENA" {
    var ram: fixture.Ram = .{};
    var unit = stackUnit();
    var check: mpu_check.Check = .{ .unit = &unit };
    var routed: RoutedRam = .{ .ram = &ram, .check = &check };
    var cpu = try boot(&ram, &routed);
    cpu.mpu = &check;
    cpu.regs.xpsr = 0; // INVSTATE escalates because UsageFault is disabled.

    try std.testing.expectEqual(@as(?Stop, null), cpu.step());
    try std.testing.expectEqual(hard_handler, cpu.regs.pc);
    try std.testing.expectEqual(@as(u32, 3), ipsr(&cpu));
    try std.testing.expectEqual(@as(u32, 0), ram.word(memmap.scb.cfsr) & test_mstkerr);
}

test "HardFault wins its MPU stacking fault and leaves MemManage pending" {
    var ram: fixture.Ram = .{};
    ram.putWord(memmap.scb.shcsr, memfaultena);
    var unit = stackUnit();
    unit.ctrl |= test_mpu.field.ctrl_hfnmiena;
    var check: mpu_check.Check = .{ .unit = &unit };
    var routed: RoutedRam = .{ .ram = &ram, .check = &check };
    var cpu = try boot(&ram, &routed);
    cpu.mpu = &check;
    cpu.regs.xpsr = 0;

    try std.testing.expectEqual(@as(?Stop, null), cpu.step());
    try std.testing.expectEqual(hard_handler, cpu.regs.pc);
    try std.testing.expectEqual(test_mstkerr, ram.word(memmap.scb.cfsr) & test_mstkerr);
    try std.testing.expect(ram.word(memmap.scb.shcsr) & (1 << 13) != 0);
}

test "a HardFault return checks the restored context MPU privilege" {
    var ram: fixture.Ram = .{};
    ram.putWord(memmap.scb.shcsr, memfaultena);
    var unit = stackUnit();
    unit.table[1] = test_mpu.Region.fromPair(
        fixture.msp_top - 0x20,
        ((fixture.msp_top - 1) & test_mpu.field.address) | test_mpu.field.rlar_enable,
    );
    unit.ctrl = 0;
    var check: mpu_check.Check = .{ .unit = &unit };
    var routed: RoutedRam = .{ .ram = &ram, .check = &check };
    var cpu = try boot(&ram, &routed);
    cpu.mpu = &check;
    cpu.regs.control |= chip_root.core.cpu.regs.control_bits.npriv;
    cpu.regs.xpsr = 0;

    try std.testing.expectEqual(@as(?Stop, null), cpu.step());
    try std.testing.expectEqual(hard_handler, cpu.regs.pc);
    unit.ctrl = test_mpu.field.ctrl_enable;
    try std.testing.expectEqual(@as(?Stop, null), cpu.step());
    try std.testing.expectEqual(mem_handler, cpu.regs.pc);
    try std.testing.expectEqual(test_munstkerr, ram.word(memmap.scb.cfsr) & test_munstkerr);
}

fn enterThenRefuse(ram: *fixture.Ram, routed: *RoutedRam) !test_Cpu {
    var cpu = try boot(ram, routed);
    try std.testing.expectEqual(@as(?Stop, null), cpu.step());
    try std.testing.expectEqual(fixture.handler, cpu.regs.pc);
    ram.putHalf(fixture.handler, 0x4770); // bx lr
    return cpu;
}

test "a bus-refused exception pop tail-chains BusFault with UNSTKERR" {
    var ram: fixture.Ram = .{};
    ram.putWord(memmap.scb.shcsr, busfaultena);
    var routed: RoutedRam = .{ .ram = &ram };
    var cpu = try enterThenRefuse(&ram, &routed);
    routed.refuse_reads = true;

    try std.testing.expectEqual(@as(?Stop, null), cpu.step());
    try std.testing.expectEqual(bus_handler, cpu.regs.pc);
    try std.testing.expectEqual(@as(u32, 5), ipsr(&cpu));
    try std.testing.expectEqual(test_unstkerr, ram.word(memmap.scb.cfsr));
    try std.testing.expectEqual(fixture.msp_top - 0x20, cpu.regs.msp);
    try std.testing.expectEqual(@as(usize, 1), cpu.active.depth);
}

test "an MPU-refused exception pop tail-chains MemManage with MUNSTKERR" {
    var ram: fixture.Ram = .{};
    ram.putWord(memmap.scb.shcsr, memfaultena);
    var unit = stackUnit();
    unit.table[1] = test_mpu.Region.fromPair(
        fixture.msp_top - 0x20,
        ((fixture.msp_top - 1) & test_mpu.field.address) | test_mpu.field.rlar_enable,
    );
    unit.ctrl = 0;
    var check: mpu_check.Check = .{ .unit = &unit };
    var routed: RoutedRam = .{ .ram = &ram, .check = &check };
    var cpu = try boot(&ram, &routed);
    cpu.mpu = &check;
    cpu.regs.control |= chip_root.core.cpu.regs.control_bits.npriv;

    try std.testing.expectEqual(@as(?Stop, null), cpu.step());
    try std.testing.expectEqual(fixture.handler, cpu.regs.pc);
    ram.putHalf(fixture.handler, 0x4770);
    unit.ctrl = test_mpu.field.ctrl_enable;

    try std.testing.expectEqual(@as(?Stop, null), cpu.step());
    try std.testing.expectEqual(mem_handler, cpu.regs.pc);
    try std.testing.expectEqual(@as(u32, 4), ipsr(&cpu));
    try std.testing.expectEqual(test_munstkerr, ram.word(memmap.scb.cfsr));
    try std.testing.expectEqual(fixture.msp_top - 0x20, cpu.regs.msp);
}

test "a disabled unstacking BusFault tail-chains forced HardFault" {
    var ram: fixture.Ram = .{};
    var routed: RoutedRam = .{ .ram = &ram };
    var cpu = try enterThenRefuse(&ram, &routed);
    routed.refuse_reads = true;

    try std.testing.expectEqual(@as(?Stop, null), cpu.step());
    try std.testing.expectEqual(hard_handler, cpu.regs.pc);
    try std.testing.expectEqual(test_unstkerr, ram.word(memmap.scb.cfsr));
    try std.testing.expectEqual(forced, ram.word(memmap.scb.hfsr));
}

test "exception return clears FAULTMASK before routing an unstacking fault" {
    var ram: fixture.Ram = .{};
    ram.putWord(memmap.scb.shcsr, busfaultena);
    var routed: RoutedRam = .{ .ram = &ram };
    var cpu = try enterThenRefuse(&ram, &routed);
    routed.refuse_reads = true;
    cpu.regs.faultmask = 1;

    try std.testing.expectEqual(@as(?Stop, null), cpu.step());
    try std.testing.expectEqual(bus_handler, cpu.regs.pc);
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.faultmask);
}
