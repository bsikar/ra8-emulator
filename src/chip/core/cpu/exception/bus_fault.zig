//! Taking precise and instruction BusFaults on the Zig core (RA8EMU-219).
//!
//! An access the MPU refused is MemManage (mem_manage.zig). Any other recorded refusal
//! is a precise BusFault when the run records refused addresses on its bus
//! (`Bus.miss`): CFSR PRECISERR and BFARVALID, BFAR the address. The fault
//! routes against SHCSR.BUSFAULTENA, SHPR1.PRI_5 and the execution priority
//! (src/chip/periph/fault/route.zig); escalated, it owes HFSR.FORCED. The handler
//! is entered with the faulting instruction stacked as the return address,
//! and `Bus.tally` counts it. A run that records nothing, or a HardFault that
//! cannot preempt, stops instead.

const std = @import("std");

const active = @import("active.zig");
const afsr = @import("../../../periph/afsr.zig");
const Cpu = @import("../cpu.zig").Cpu;
const dispatch = @import("dispatch.zig");
const fault = @import("fault.zig");
const fault_route = @import("../../../periph/fault/route.zig");
const mem_manage = @import("mem_manage.zig");
const memmap = @import("../../memmap.zig");
const status = @import("../../../periph/fault/status.zig");
const Stop = @import("../cpu.zig").Stop;

const chip_root = @import("../../../root.zig");
const fixture = @import("test_ram.zig");

pub const Error = fault.Error || error{NotRecorded};

/// Take what the data access the instruction at `pc` made and the bus
/// refused owes: MemManage for an MPU refusal, else the precise BusFault.
pub fn refused(cpu: *Cpu, pc: u32) Error!void {
    if (cpu.mpu) |m| if (m.take()) |at| return mem_manage.data(cpu, pc, at);
    const miss = cpu.bus.miss orelse return error.NotRecorded;
    const escalated = try data(cpu, pc, miss.*);
    if (cpu.bus.tally) |t| {
        t.raised +%= 1;
        if (escalated) t.escalated +%= 1;
    }
}

/// A refused instruction fetch sets IBUSERR and leaves BFAR unchanged.
pub fn instruction(cpu: *Cpu, pc: u32) Error!bool {
    return raise(cpu, pc, status.Cause.ibuserr.bit(), null);
}

/// Raise the precise BusFault for a data access to `bfar` the instruction
/// at `pc` made; true when it escalated to HardFault.
pub fn data(cpu: *Cpu, pc: u32, bfar: u32) Error!bool {
    return raise(cpu, pc, status.Cause.preciserr.bit() | status.Cause.bfarvalid.bit(), bfar);
}

fn raise(cpu: *Cpu, pc: u32, bits: u32, bfar: ?u32) Error!bool {
    const r = &cpu.regs;
    const level = active.executionPriority(&cpu.active, r.primask, r.basepri, r.faultmask, dispatch.prigroup(cpu.bus));
    const route = fault_route.route(
        .bus_fault,
        cpu.bus.readWord(memmap.scb.shcsr) catch 0,
        fault.shpr1For(cpu),
        fault.running(level),
    );
    if (route.escalated and (level < 0 or fault.inHardFaultOrNmi(cpu))) return error.Lockup;
    try fault.orInto(cpu.bus, memmap.scb.cfsr, bits);
    if (bfar) |at| {
        var bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &bytes, at, .little);
        try cpu.bus.write(memmap.scb.bfar, &bytes);
        const aux = afsr.forData(at);
        if (aux != 0) try fault.orInto(cpu.bus, memmap.scb.afsr, aux);
    }
    if (route.escalated) try fault.orInto(cpu.bus, memmap.scb.hfsr, status.Hard.forced.bit());
    cpu.regs.pc = pc;
    try dispatch.enter(cpu, .{ .number = @intCast(route.number), .priority = route.priority }, pc);
    return route.escalated;
}

/// Raise the recorded fetch BusFault, or keep the legacy stop when unrecorded.
pub fn instructionOrStop(cpu: *Cpu, pc: u32) ?Stop {
    if (cpu.bus.miss == null) return .{ .bus_fault = pc };
    const escalated = instruction(cpu, pc) catch return .{ .bus_fault = pc };
    if (cpu.bus.tally) |t| {
        t.raised +%= 1;
        if (escalated) t.escalated +%= 1;
    }
    return null;
}

const test_memmap = chip_root.core.memmap;

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Stop = chip_root.core.cpu.cpu.Stop;

const Profile = chip_root.core.cpu.decode.profile.Profile;

const Tally = chip_root.periph.fault.status.bus.Tally;

const bus_handler: u32 = fixture.base + 0x1C0;

const hard_handler: u32 = fixture.base + 0x1E0;

const busfaultena: u32 = 1 << 17;

const test_preciserr: u32 = 1 << 9;

const test_bfarvalid: u32 = 1 << 15;

const test_forced: u32 = 1 << 30;

const hole: u32 = 0x6000_0010;

const str_r1_r0: u16 = 0x6001;

const ldr_r1_r0: u16 = 0x6801;

const profiles = [_]Profile{ Profile.m85, Profile.m33 };

/// `instr` at the reset PC with r0 = `hole`, r1 = 0xCAFE_F00D, refusals
/// recorded into `miss` when it is set.
fn bootWith(ram: *fixture.Ram, profile: Profile, instr: u16, miss: ?*u32) !test_Cpu {
    ram.putWord(fixture.base + 3 * 4, hard_handler | 1);
    ram.putWord(fixture.base + 5 * 4, bus_handler | 1);
    ram.putHalf(fixture.code, instr);
    var cpu = try fixture.boot(ram);
    cpu.profile = profile;
    cpu.bus.miss = miss;
    cpu.regs.low[0] = hole;
    cpu.regs.low[1] = 0xCAFE_F00D;
    return cpu;
}

fn ipsr(cpu: *const test_Cpu) u32 {
    return cpu.regs.xpsr & 0x1FF;
}

/// One refused access on both cores, BusFault enabled or not.
fn expectTaken(instr: u16, enabled: bool) !void {
    for (profiles) |profile| {
        var ram: fixture.Ram = .{};
        if (enabled) ram.putWord(test_memmap.scb.shcsr, busfaultena);
        var miss: u32 = 0;
        var cpu = try bootWith(&ram, profile, instr, &miss);
        try std.testing.expectEqual(@as(?test_Stop, null), cpu.step());
        try std.testing.expectEqual(if (enabled) bus_handler else hard_handler, cpu.regs.pc);
        try std.testing.expectEqual(@as(u32, if (enabled) 5 else 3), ipsr(&cpu));
        try std.testing.expectEqual(test_preciserr | test_bfarvalid, ram.word(test_memmap.scb.cfsr));
        try std.testing.expectEqual(hole, ram.word(test_memmap.scb.bfar));
        try std.testing.expectEqual(@as(u32, 0), ram.word(test_memmap.scb.afsr));
        try std.testing.expectEqual(if (enabled) 0 else test_forced, ram.word(test_memmap.scb.hfsr));
        // The faulting instruction is the stacked return address.
        try std.testing.expectEqual(fixture.code, ram.word(fixture.msp_top - 8));
        try std.testing.expectEqual(@as(u32, 0xCAFE_F00D), cpu.regs.low[1]);
    }
}

test "a refused store is a precise BusFault with BFAR" {
    try expectTaken(str_r1_r0, true);
}

test "a refused load is a precise BusFault and leaves its destination" {
    try expectTaken(ldr_r1_r0, true);
}

test "a refused access escalates to HardFault FORCED when BusFault is off" {
    try expectTaken(str_r1_r0, false);
}

test "a run that records no refusals stops on the bus fault" {
    for (profiles) |profile| {
        var ram: fixture.Ram = .{};
        ram.putWord(test_memmap.scb.shcsr, busfaultena);
        var cpu = try bootWith(&ram, profile, str_r1_r0, null);
        try std.testing.expectEqual(@as(?test_Stop, .{ .bus_fault = fixture.code }), cpu.step());
        try std.testing.expectEqual(@as(u32, 0), ram.word(test_memmap.scb.cfsr));
    }
}

/// One refused store with `tally` counting; returns where the core went.
fn counted(profile: Profile, primask: bool, tally: *Tally) !u32 {
    var ram: fixture.Ram = .{};
    ram.putWord(test_memmap.scb.shcsr, busfaultena);
    var miss: u32 = 0;
    var cpu = try bootWith(&ram, profile, str_r1_r0, &miss);
    cpu.bus.tally = tally;
    cpu.regs.primask = @intFromBool(primask);
    try std.testing.expectEqual(@as(?test_Stop, null), cpu.step());
    return cpu.regs.pc;
}

test "a taken BusFault is counted on the bus tally" {
    for (profiles) |profile| {
        var tally: Tally = .{};
        try std.testing.expectEqual(bus_handler, try counted(profile, false, &tally));
        try std.testing.expectEqual(Tally{ .raised = 1, .escalated = 0 }, tally);
    }
}

test "a refused store under PRIMASK escalates and counts as escalated" {
    for (profiles) |profile| {
        var tally: Tally = .{};
        try std.testing.expectEqual(hard_handler, try counted(profile, true, &tally));
        try std.testing.expectEqual(Tally{ .raised = 1, .escalated = 1 }, tally);
    }
}

test "a refused fetch raises IBUSERR without changing BFAR" {
    for (profiles) |profile| {
        var ram: fixture.Ram = .{};
        ram.putWord(fixture.base + 5 * 4, bus_handler | 1);
        ram.putWord(test_memmap.scb.shcsr, busfaultena);
        ram.putWord(test_memmap.scb.bfar, 0x1234_5678);
        var cpu = try fixture.boot(&ram);
        cpu.profile = profile;
        cpu.regs.pc = hole;
        var miss: u32 = 0;
        var tally: Tally = .{};
        cpu.bus.miss = &miss;
        cpu.bus.tally = &tally;
        try std.testing.expectEqual(@as(?test_Stop, null), cpu.step());
        try std.testing.expectEqual(Tally{ .raised = 1, .escalated = 0 }, tally);
        try std.testing.expectEqual(bus_handler, cpu.regs.pc);
        try std.testing.expectEqual(@as(u32, 5), ipsr(&cpu));
        try std.testing.expectEqual(@as(u32, 1 << 8), ram.word(test_memmap.scb.cfsr));
        try std.testing.expectEqual(@as(u32, 0x1234_5678), ram.word(test_memmap.scb.bfar));
        try std.testing.expectEqual(hole, ram.word(fixture.msp_top - 8));
    }
}

test "an unrecorded refused fetch remains a bus fault stop" {
    var ram: fixture.Ram = .{};
    var cpu = try fixture.boot(&ram);
    cpu.regs.pc = hole;
    try std.testing.expectEqual(@as(?test_Stop, .{ .bus_fault = hole }), cpu.step());
    try std.testing.expectEqual(@as(u32, 0), ram.word(test_memmap.scb.cfsr));
}

test "a refused fetch escalates to forced HardFault when BusFault is disabled" {
    var ram: fixture.Ram = .{};
    ram.putWord(fixture.base + 3 * 4, hard_handler | 1);
    var cpu = try fixture.boot(&ram);
    cpu.regs.pc = hole;
    var miss: u32 = 0;
    cpu.bus.miss = &miss;
    try std.testing.expectEqual(@as(?test_Stop, null), cpu.step());
    try std.testing.expectEqual(hard_handler, cpu.regs.pc);
    try std.testing.expectEqual(@as(u32, 1 << 8), ram.word(test_memmap.scb.cfsr));
    try std.testing.expectEqual(test_forced, ram.word(test_memmap.scb.hfsr));
}

test "a refused load from the ITCM window also raises AFSR.PPOISON" {
    for (profiles) |profile| {
        var ram: fixture.Ram = .{};
        ram.putWord(test_memmap.scb.shcsr, busfaultena);
        var miss: u32 = 0;
        var cpu = try bootWith(&ram, profile, ldr_r1_r0, &miss);
        cpu.regs.low[0] = 0;
        try std.testing.expectEqual(@as(?test_Stop, null), cpu.step());
        try std.testing.expectEqual(bus_handler, cpu.regs.pc);
        try std.testing.expectEqual(test_preciserr | test_bfarvalid, ram.word(test_memmap.scb.cfsr));
        try std.testing.expectEqual(@as(u32, 0), ram.word(test_memmap.scb.bfar));
        try std.testing.expectEqual(@as(u32, 1 << 19), ram.word(test_memmap.scb.afsr));
    }
}

const DenyWord = struct {
    ram: *fixture.Ram,
    blocked: u32,

    fn view(self: *DenyWord) chip_root.core.cpu.bus.Bus {
        return .{ .ctx = self, .vtable = &.{ .read = read, .write = write } };
    }

    fn read(ctx: *anyopaque, address: u32, into: []u8) chip_root.core.cpu.bus.Error!void {
        const self: *DenyWord = @ptrCast(@alignCast(ctx));
        return self.ram.view().read(address, into);
    }

    fn write(ctx: *anyopaque, address: u32, bytes: []const u8) chip_root.core.cpu.bus.Error!void {
        const self: *DenyWord = @ptrCast(@alignCast(ctx));
        if (address == self.blocked) return error.Unmapped;
        return self.ram.view().write(address, bytes);
    }
};

test "a refused BFAR write propagates Unmapped instead of swallowing it" {
    var ram: fixture.Ram = .{};
    ram.putWord(test_memmap.scb.shcsr, busfaultena);
    var deny: DenyWord = .{ .ram = &ram, .blocked = test_memmap.scb.bfar };
    var cpu = try bootWith(&ram, Profile.m85, ldr_r1_r0, null);
    cpu.bus = deny.view();
    try std.testing.expectError(error.Unmapped, data(&cpu, fixture.code, 0x1000_0000));
}

test "SHPR1 unimplemented priority bits are masked to cpu.profile.prioMask()" {
    var ram: fixture.Ram = .{};
    ram.putWord(test_memmap.scb.shcsr, busfaultena);
    // Raw SHPR1 BusFault priority = 0x1F must mask to 0x10 under prioMask (0xF0).
    ram.putWord(test_memmap.scb.shpr1, 0x0000_1F00);
    var miss: u32 = 0;
    var cpu = try bootWith(&ram, Profile.m85, str_r1_r0, &miss);
    try std.testing.expectEqual(@as(?test_Stop, null), cpu.step());
    try std.testing.expectEqual(bus_handler, cpu.regs.pc);
    try std.testing.expectEqual(@as(u8, 0x10), cpu.active.running().?.priority);
}
