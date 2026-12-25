//! Taking exceptions between instructions, and keeping the active stack in
//! step with entry and return.
//!
//! The core asks its source for the pending winner before each instruction
//! and takes it when it beats the execution priority. A return followed by
//! another pending exception is taken at the next boundary, which leaves the
//! same state tail-chaining would, with the frame popped and pushed again.
const std = @import("std");

const active = @import("active.zig");
const bus = @import("../bus.zig");
const Cpu = @import("../cpu.zig").Cpu;
const entry = @import("entry.zig");
const fault = @import("fault.zig");
const memmap = @import("../../memmap.zig");
const quiet_source = @import("quiet_source.zig");
const stack_fault = @import("stack_fault.zig");
const status = @import("../../../periph/fault/status.zig");

const chip_root = @import("../../../root.zig");
const Fake_mod = @import("test_fake_source.zig");
const fixture = @import("test_ram.zig");

/// Take the pending winner if it may preempt. True when one was taken.
pub const Error = fault.Error;

fn cycleNow(cpu: *const Cpu) u64 {
    return cpu.slots + cpu.idle_cycles;
}

fn hushedAt(cpu: *Cpu, now_cycle: u64) bool {
    const q = cpu.quiet orelse return false;
    q.updateCycle(now_cycle);
    return q.hushed and (q.clear or q.holds(key(cpu)));
}

fn recordSourceLatency(cpu: *Cpu, number: u9) void {
    const ext_stamp = if (cpu.quiet) |q| q.takePendingCycle(number) else null;
    _ = cpu.active.irq_latency.recordEntry(number, cycleNow(cpu), ext_stamp);
}

fn pollExternal(cpu: *Cpu, now_cycle: u64) Error!?active.Entry {
    const from = cpu.source orelse return null;
    const found = try from.winner(cpu.bus);
    if (found) |ext| cpu.active.irq_latency.notePending(ext.number, now_cycle);
    return found;
}

pub fn poll(cpu: *Cpu) Error!bool {
    const now_cycle = cycleNow(cpu);
    if (hushedAt(cpu, now_cycle)) return false;
    const now = key(cpu);
    const external = try pollExternal(cpu, now_cycle);
    const pending_fault = fault.pendingFor(cpu.bus, cpu.profile.prioMask());
    if (external == null and pending_fault == null) return hush(cpu, now, true);
    const split = prigroup(cpu.bus);
    const fault_first = if (pending_fault) |pending|
        external == null or fault.precedes(pending, external.?)
    else
        false;
    const winner = if (fault_first) pending_fault else external;
    const selected_fault = fault_first;
    const r = &cpu.regs;
    const candidate = winner orelse return false;
    if (active.effectivePriority(
        candidate,
        split,
    ) >= active.executionPriority(
        &cpu.active,
        r.primask,
        r.basepri,
        r.faultmask,
        split,
    )) return hush(
        cpu,
        now,
        false,
    );
    if (cpu.active.full()) return hush(cpu, now, false);
    // Invalid vector fetches and zero-vector entries latch HFSR.VECTTBL and
    // fault instead of silently returning and continuing execution.
    cpu.entering_non_secure = candidate.non_secure;
    defer cpu.entering_non_secure = false;
    const handler = entry.handlerOf(cpu, candidate.number) catch |err| {
        try latchVectorFault(cpu);
        return err;
    };
    if (handler == 0) {
        try latchVectorFault(cpu);
        return error.Unmapped;
    }
    try enterInternal(cpu, candidate, r.pc, if (selected_fault) .pending_fault else .source);
    return true;
}

/// The mask registers and active stack a poll's decision rests on.
fn key(cpu: *const Cpu) quiet_source.Key {
    const r = &cpu.regs;
    const running: u16 = if (cpu.active.running()) |top| top.number else 0xFFFF;
    return .{
        .primask = r.primask,
        .basepri = r.basepri,
        .faultmask = r.faultmask,
        .depth = cpu.active.depth,
        .running = running,
    };
}

/// Nothing can be taken now; let the quiet source skip the polls that
/// would find the same until something changes.
fn hush(cpu: *Cpu, now: quiet_source.Key, clear: bool) bool {
    if (cpu.quiet) |q| q.hush(now, clear);
    return false;
}

/// AIRCR.PRIGROUP. A bus with no SCS behind it reads as 0, every bit but
/// bit 0 a group bit.
pub fn prigroup(on: bus.Bus) u3 {
    const aircr = on.readWord(memmap.scb.aircr) catch return 0;
    return @truncate(aircr >> 8);
}

/// Enter `which` with `return_address` stacked, and record it active.
pub fn enter(cpu: *Cpu, which: active.Entry, return_address: u32) Error!void {
    try enterInternal(cpu, which, return_address, .synchronous);
}

const Origin = enum { synchronous, source, pending_fault };

fn enterInternal(cpu: *Cpu, which: active.Entry, return_address: u32, origin: Origin) Error!void {
    const result = try entry.takeDetailed(cpu, which.number, return_address);
    const cause: ?fault.Cause = if (result.failed) |failed|
        stack_fault.cause(failed, .stacking)
    else if (result.overflow)
        .stkof
    else
        null;
    if (cause) |derived_cause| {
        const derived = try fault.derivedIn(cpu, derived_cause, result.from);
        if (derivedWins(derived, which, prigroup(cpu.bus))) {
            if (origin == .synchronous) try fault.pendException(cpu, which.number);
            try entry.retarget(cpu, derived.number, result.from);
            _ = cpu.active.push(derived);
            return;
        }
        if (origin == .pending_fault) try fault.clearPending(cpu.bus, which.number);
        try fault.pendIn(cpu, derived_cause, result.from);
    } else if (origin == .pending_fault) {
        try fault.clearPending(cpu.bus, which.number);
    }
    _ = cpu.active.push(which);
    if (origin == .source) recordSourceLatency(cpu, which.number);
    if (origin != .pending_fault) {
        if (cpu.source) |from| try from.taken(cpu.bus, which.number);
    }
}

fn latchVectorFault(cpu: *Cpu) bus.Error!void {
    var reg_bus = cpu.bus;
    reg_bus.miss = null;
    try fault.orInto(reg_bus, memmap.scb.hfsr, status.Hard.vecttbl.bit());
}

fn derivedWins(derived: active.Entry, original: active.Entry, split: u3) bool {
    if (derived.number == 3) return original.number != 2 and original.number != 3;
    return active.group(derived.priority, split) < active.group(original.priority, split);
}

/// Enter `which` as a tail chain: no frame, `lr` as the link value.
pub fn chain(cpu: *Cpu, which: active.Entry, lr: u32) Error!void {
    cpu.entering_non_secure = which.non_secure;
    defer cpu.entering_non_secure = false;
    try entry.chain(cpu, which.number, lr);
    _ = cpu.active.push(which);
    recordSourceLatency(cpu, which.number);
    if (cpu.source) |from| try from.taken(cpu.bus, which.number);
}

/// SVC, at the priority SHPR2 gives it.
pub fn supervisorCall(cpu: *Cpu, number: u9, return_address: u32) Error!void {
    const shpr2 = cpu.bus.readWord(memmap.scb.shpr2) catch 0;
    const raw: u8 = @truncate(shpr2 >> 24);
    try enter(cpu, .{ .number = number, .priority = raw & cpu.profile.prioMask() }, return_address);
}

/// After an exception return: the innermost handler is no longer active.
pub fn left(cpu: *Cpu) bus.Error!void {
    const done = cpu.active.pop() orelse return;
    if (cpu.source) |from| try from.returned(cpu.bus, done.number);
}

test "a pending exception is taken before the next instruction and returns to it" {
    var ram: fixture.Ram = .{};
    var fake: Fake = .{};
    var cpu = try setup(&ram, &fake);
    _ = cpu.run(2);
    fake.pending = .{ .number = pendsv, .priority = 0xFF };
    _ = cpu.run(1); // taken, then the handler's NOP
    try std.testing.expectEqual(fixture.handler + 2, cpu.regs.pc);
    try std.testing.expectEqual(@as(u32, pendsv), cpu.regs.xpsr & 0x1FF);
    try std.testing.expectEqual(@as(u32, 1), fake.taken);
    _ = cpu.run(1); // BX LR
    try std.testing.expectEqual(fixture.code + 4, cpu.regs.pc);
    try std.testing.expect(!cpu.regs.handlerMode());
    try std.testing.expectEqual(@as(?u9, pendsv), fake.last_returned);
    try std.testing.expectEqual(@as(usize, 0), cpu.active.depth);
}

test "PRIMASK holds a pending exception until it clears" {
    var ram: fixture.Ram = .{};
    var fake: Fake = .{ .pending = .{ .number = pendsv, .priority = 0 } };
    var cpu = try setup(&ram, &fake);
    cpu.regs.primask = 1;
    _ = cpu.run(3);
    try std.testing.expectEqual(@as(u32, 0), fake.taken);
    cpu.regs.primask = 0;
    _ = cpu.run(1);
    try std.testing.expectEqual(@as(u32, 1), fake.taken);
}

test "BASEPRI holds what is no more urgent than it" {
    var ram: fixture.Ram = .{};
    var fake: Fake = .{ .pending = .{ .number = systick, .priority = 0x40 } };
    var cpu = try setup(&ram, &fake);
    cpu.regs.basepri = 0x40;
    _ = cpu.run(2);
    try std.testing.expectEqual(@as(u32, 0), fake.taken);
    cpu.regs.basepri = 0x80;
    _ = cpu.run(1);
    try std.testing.expectEqual(@as(u32, 1), fake.taken);
}

test "a running handler is preempted only by something more urgent" {
    var ram: fixture.Ram = .{};
    var fake: Fake = .{ .pending = .{ .number = pendsv, .priority = 0x80 } };
    var cpu = try setup(&ram, &fake);
    _ = cpu.run(1);
    fake.pending = .{ .number = systick, .priority = 0x80 };
    cpu.regs.pc = fixture.handler; // stay on the handler's NOP
    _ = cpu.run(1);
    try std.testing.expectEqual(@as(usize, 1), cpu.active.depth);
    fake.pending = .{ .number = systick, .priority = 0x40 };
    cpu.regs.pc = fixture.handler;
    _ = cpu.run(1);
    try std.testing.expectEqual(@as(usize, 2), cpu.active.depth);
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFF1), cpu.regs.lr);
}

test "a pend with no vector latches HFSR.VECTTBL and faults" {
    var ram: fixture.Ram = .{};
    var fake: Fake = .{ .pending = .{ .number = 20, .priority = 0 } };
    var cpu = try setup(&ram, &fake);
    const stop = cpu.run(2);
    try std.testing.expectEqual(fixture.code, stop.bus_fault);
    try std.testing.expectEqual(@as(u32, 0), fake.taken);
    try std.testing.expectEqual(status.Hard.vecttbl.bit(), ram.word(memmap.scb.hfsr));
}

test "an unmapped vector fetch latches HFSR.VECTTBL and returns Unmapped" {
    var ram: fixture.Ram = .{};
    var fake: Fake = .{ .pending = .{ .number = pendsv, .priority = 0 } };
    var cpu = try setup(&ram, &fake);
    ram.putWord(memmap.scb.vtor, 0x1000_0000);
    var missed: u32 = 0;
    cpu.bus.miss = &missed;
    try std.testing.expectError(error.Unmapped, poll(&cpu));
    try std.testing.expectEqual(@as(u32, 0), fake.taken);
    try std.testing.expectEqual(@as(u32, 0x1000_0000) + @as(u32, pendsv) * 4, missed);
    try std.testing.expectEqual(status.Hard.vecttbl.bit(), ram.word(memmap.scb.hfsr));
}

test "SVC runs at the priority SHPR2 gives it and leaves the stack on return" {
    var ram: fixture.Ram = .{};
    var fake: Fake = .{};
    var cpu = try setup(&ram, &fake);
    ram.putWord(0xE000_ED1C, 0x6000_0000);
    ram.putHalf(fixture.code, 0xDF00);
    _ = cpu.run(1);
    try std.testing.expectEqual(@as(u8, 0x60), cpu.active.running().?.priority);
    _ = cpu.run(2);
    try std.testing.expectEqual(@as(usize, 0), cpu.active.depth);
    try std.testing.expectEqual(@as(?u9, 11), fake.last_returned);
}

test "a step on its own never takes an asynchronous exception" {
    var ram: fixture.Ram = .{};
    var fake: Fake = .{ .pending = .{ .number = pendsv, .priority = 0 } };
    var cpu = try setup(&ram, &fake);
    _ = cpu.step();
    try std.testing.expectEqual(@as(u32, 0), fake.taken);
}

/// The fixture RAM with AIRCR answered on top, so PRIGROUP can be set.
const WithAircr = struct {
    ram: *fixture.Ram,
    aircr: u32,

    fn view(self: *WithAircr) chip_root.core.cpu.bus.Bus {
        return .{ .ctx = self, .vtable = &.{ .read = read, .write = write } };
    }

    fn read(ctx: *anyopaque, address: u32, into: []u8) chip_root.core.cpu.bus.Error!void {
        const self: *WithAircr = @ptrCast(@alignCast(ctx));
        if (address != chip_root.core.memmap.scb.aircr or into.len != 4) return self.ram.view().read(address, into);
        std.mem.writeInt(u32, into[0..4], self.aircr, .little);
    }

    fn write(ctx: *anyopaque, address: u32, bytes: []const u8) chip_root.core.cpu.bus.Error!void {
        const self: *WithAircr = @ptrCast(@alignCast(ctx));
        return self.ram.view().write(address, bytes);
    }
};

test "under PRIGROUP a more urgent subpriority in the same group does not preempt" {
    var ram: fixture.Ram = .{};
    var fake: Fake = .{ .pending = .{ .number = pendsv, .priority = 0x60 } };
    var cpu = try setup(&ram, &fake);
    var split: WithAircr = .{ .ram = &ram, .aircr = 5 << 8 }; // bits [5:0] subpriority
    cpu.bus = split.view();
    _ = cpu.run(1);
    try std.testing.expectEqual(@as(usize, 1), cpu.active.depth);
    fake.pending = .{ .number = systick, .priority = 0x40 }; // group 0x40, same as 0x60
    cpu.regs.pc = fixture.handler;
    _ = cpu.run(1);
    try std.testing.expectEqual(@as(usize, 1), cpu.active.depth);
    split.aircr = 0; // PRIGROUP 0: 0x40 beats 0x60
    cpu.regs.pc = fixture.handler;
    _ = cpu.run(1);
    try std.testing.expectEqual(@as(usize, 2), cpu.active.depth);
}

/// Runs `first`, then offers `second` from inside its handler under
/// `prigroup`, and gives the nesting depth that leaves.
fn depthAfter(t_prigroup: u3, first: u8, second: u8) !usize {
    var ram: fixture.Ram = .{};
    var fake: Fake = .{ .pending = .{ .number = pendsv, .priority = first } };
    var cpu = try setup(&ram, &fake);
    var split: WithAircr = .{ .ram = &ram, .aircr = @as(u32, t_prigroup) << 8 };
    cpu.bus = split.view();
    _ = cpu.run(1);
    try std.testing.expectEqual(@as(usize, 1), cpu.active.depth);
    fake.pending = .{ .number = systick, .priority = second };
    cpu.regs.pc = fixture.handler;
    _ = cpu.run(1);
    return cpu.active.depth;
}

test "a more urgent subpriority in the same group never preempts, at several PRIGROUP values" {
    const Case = struct { prigroup: u3, running: u8, offered: u8 };
    const cases = [_]Case{
        .{ .prigroup = 0, .running = 0x61, .offered = 0x60 }, // group [7:1]
        .{ .prigroup = 3, .running = 0x6C, .offered = 0x60 }, // group [7:4]
        .{ .prigroup = 5, .running = 0x60, .offered = 0x40 }, // group [7:6]
        .{ .prigroup = 7, .running = 0xE0, .offered = 0x00 }, // no group bits
    };
    for (cases) |case| {
        try std.testing.expectEqual(@as(usize, 1), try depthAfter(case.prigroup, case.running, case.offered));
    }
}

test "a more urgent group still preempts, at several PRIGROUP values" {
    const Case = struct { prigroup: u3, running: u8, offered: u8 };
    const cases = [_]Case{
        .{ .prigroup = 0, .running = 0x62, .offered = 0x60 },
        .{ .prigroup = 3, .running = 0x70, .offered = 0x60 },
        .{ .prigroup = 5, .running = 0x80, .offered = 0x40 },
    };
    for (cases) |case| {
        try std.testing.expectEqual(@as(usize, 2), try depthAfter(case.prigroup, case.running, case.offered));
    }
}

test "taking an exception and returning from it both set the event register" {
    var ram: fixture.Ram = .{};
    var fake: Fake = .{};
    var cpu = try setup(&ram, &fake);
    try std.testing.expect(!cpu.event);
    fake.pending = .{ .number = pendsv, .priority = 0xFF };
    _ = cpu.run(1); // taken, then the handler's NOP
    try std.testing.expect(cpu.event);
    cpu.event = false;
    _ = cpu.run(1); // BX LR
    try std.testing.expect(!cpu.regs.handlerMode());
    try std.testing.expect(cpu.event);
}

test "dispatch records real IRQ entry latency histogram when masked IRQ becomes runnable" {
    var ram: fixture.Ram = .{};
    var fake: Fake = .{};
    var cpu = try setup(&ram, &fake);
    // Mask interrupts via PRIMASK=1 while PendSV is pended at cycle 10.
    cpu.regs.primask = 1;
    cpu.slots = 10;
    fake.pending = .{ .number = pendsv, .priority = 0x80 };
    try std.testing.expect(!try poll(&cpu));
    try std.testing.expectEqual(@as(u64, 0), cpu.active.irq_latency.irq_count);

    // 45 cycles elapse while masked, then interrupts are unmasked.
    cpu.slots = 55;
    cpu.regs.primask = 0;
    try std.testing.expect(try poll(&cpu));

    const snap = cpu.active.irq_latency.snapshot();
    try std.testing.expectEqual(@as(u64, 1), snap.irq_count);
    try std.testing.expectEqual(@as(u64, 45), snap.irq_max_latency_cycles);
    // 45 cycles falls in bucket 3 (32..63).
    try std.testing.expectEqual(@as(u64, 1), snap.buckets[3]);
}

test "NMI preempts PRIMASK, FAULTMASK, and active HardFault but never re-enters itself" {
    var ram: fixture.Ram = .{};
    var fake: Fake = .{};
    var cpu = try setup(&ram, &fake);
    ram.putWord(fixture.base + 2 * 4, fixture.handler | 1);
    fake.pending = .{ .number = 2, .priority = 0 };
    cpu.regs.primask = 1;
    cpu.regs.faultmask = 1;
    try std.testing.expect(cpu.active.push(.{ .number = 3, .priority = 0 }));
    try std.testing.expect(try poll(&cpu));
    try std.testing.expectEqual(@as(u9, 2), cpu.active.running().?.number);
    try std.testing.expectEqual(@as(u32, 1), fake.taken);
    // While NMI is already active, another pending NMI cannot re-enter.
    fake.pending = .{ .number = 2, .priority = 0 };
    try std.testing.expect(!try poll(&cpu));
}

const Fake = Fake_mod.Fake;

const pendsv: u9 = 14;

const systick: u9 = 15;

const nop: u16 = 0xBF00;

const bx_lr: u16 = 0x4770;

/// Thread code is a run of NOPs; PendSV and SysTick both go to a handler
/// that is a NOP and BX LR.
fn setup(ram: *fixture.Ram, fake: *Fake) !chip_root.core.cpu.cpu.Cpu {
    var at = fixture.code;
    while (at < fixture.code + 0x40) : (at += 2) {
        ram.putHalf(at, nop);
    }
    ram.putHalf(fixture.handler, nop);
    ram.putHalf(fixture.handler + 2, bx_lr);
    ram.putWord(fixture.base + 4 * @as(u32, pendsv), fixture.handler | 1);
    ram.putWord(fixture.base + 4 * @as(u32, systick), fixture.handler | 1);
    var cpu = try fixture.boot(ram);
    cpu.source = fake.source();
    return cpu;
}
