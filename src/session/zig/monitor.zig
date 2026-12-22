//! DebugMonitor pends on the Zig core's debug path (RA8EMU-673).
//!
//! With halting debug off, an FPB or DWT event does not stop the core: the
//! stop machine holds it (Machine.takeMonitor), and it becomes DEMCR.MON_PEND and a DFSR latch for the
//! interrupt controller to take at its next boundary
//! (src/chip/periph/debug_monitor.zig). zig.drive.zig does the same through
//! this, once per instruction, so firmware running a debug monitor sees
//! the same pend on either core. With MON_EN clear the event is dropped.
const std = @import("std");

const dcb = @import("ra8_chip").periph.dcb;
const stop_machine = @import("../stop_machine.zig");
const test_ra8_chip = @import("ra8_chip");
const zig_core = @import("core.zig");

/// Pend DebugMonitor for the event the last instruction raised, if any.
pub fn take(core: zig_core.ZigCore, machine: *stop_machine.Machine) void {
    while (machine.takeMonitor()) |cause| {
        pend(core, machine, cause) catch |err| {
            std.log.warn("monitor: failed to pend DebugMonitor ({s}): {s}", .{ @tagName(cause), @errorName(err) });
        };
    }
}

/// Set DEMCR.MON_PEND and latch DFSR for `cause` when DEMCR.MON_EN is set.
pub fn pend(core: zig_core.ZigCore, machine: *stop_machine.Machine, cause: stop_machine.Monitor) !void {
    const demcr = try core.readWord(dcb.demcr_address);
    if (demcr & dcb.demcr_bits.mon_en == 0) return;
    try store(core, dcb.demcr_address, demcr | dcb.demcr_bits.mon_pend);
    const bit: u32 = if (cause == .breakpoint) dcb.dfsr_bits.bkpt else dcb.dfsr_bits.dwttrap;
    try store(core, dcb.dfsr_address, machine.dcb.dfsr | bit);
    machine.dcb.latch(bit);
}

fn store(core: zig_core.ZigCore, address: u32, word: u32) !void {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, word, .little);
    try core.write(address, &bytes);
}

const test_self = @This();

const bus = test_ra8_chip.core.cpu.bus;
const Cpu = test_ra8_chip.core.cpu.cpu.Cpu;
const test_Machine = stop_machine.Machine;
const zig_monitor = test_self;
const test_ZigCore = zig_core.ZigCore;
const test_dcb = test_ra8_chip.periph.dcb;

/// Just the DEMCR and DFSR words.
const Rig = struct {
    demcr: u32 = 0,
    dfsr: u32 = 0,
    fail_write_address: ?u32 = null,
    cpu: Cpu = undefined,

    fn core(self: *Rig) test_ZigCore {
        self.cpu = .{ .bus = .{ .ctx = self, .vtable = &.{ .read = read, .write = write } } };
        return .{ .cpu = &self.cpu };
    }

    fn word(self: *Rig, address: u32) bus.Error!*u32 {
        if (address == test_dcb.demcr_address) return &self.demcr;
        if (address == test_dcb.dfsr_address) return &self.dfsr;
        return bus.Error.Unmapped;
    }

    fn read(ctx: *anyopaque, address: u32, into: []u8) bus.Error!void {
        const self: *Rig = @ptrCast(@alignCast(ctx));
        if (into.len != 4) return bus.Error.Unmapped;
        std.mem.writeInt(u32, into[0..4], (try self.word(address)).*, .little);
    }

    fn write(ctx: *anyopaque, address: u32, from: []const u8) bus.Error!void {
        const self: *Rig = @ptrCast(@alignCast(ctx));
        if (self.fail_write_address) |bad| if (address == bad) return bus.Error.Unmapped;
        if (from.len != 4) return bus.Error.Unmapped;
        (try self.word(address)).* = std.mem.readInt(u32, from[0..4], .little);
    }
};

test "a breakpoint event with MON_EN set pends DebugMonitor and latches DFSR.BKPT" {
    var rig: Rig = .{ .demcr = test_dcb.demcr_bits.mon_en };
    var machine: test_Machine = .{ .halting = false };
    try zig_monitor.pend(rig.core(), &machine, .breakpoint);
    try std.testing.expectEqual(test_dcb.demcr_bits.mon_en | test_dcb.demcr_bits.mon_pend, rig.demcr);
    try std.testing.expect(rig.dfsr & test_dcb.dfsr_bits.bkpt != 0);
    try std.testing.expectEqual(machine.dcb.dfsr, rig.dfsr);
}

test "a watchpoint event with MON_EN set latches DFSR.DWTTRAP" {
    var rig: Rig = .{ .demcr = test_dcb.demcr_bits.mon_en };
    var machine: test_Machine = .{ .halting = false };
    try zig_monitor.pend(rig.core(), &machine, .watchpoint);
    try std.testing.expect(rig.demcr & test_dcb.demcr_bits.mon_pend != 0);
    try std.testing.expect(rig.dfsr & test_dcb.dfsr_bits.dwttrap != 0);
    try std.testing.expect(rig.dfsr & test_dcb.dfsr_bits.bkpt == 0);
}

test "with MON_EN clear the event is dropped" {
    var rig: Rig = .{};
    var machine: test_Machine = .{ .halting = false };
    try zig_monitor.pend(rig.core(), &machine, .breakpoint);
    try std.testing.expectEqual(@as(u32, 0), rig.demcr);
    try std.testing.expectEqual(@as(u32, 0), rig.dfsr);
}

test "pend propagates DEMCR and DFSR write errors without desyncing local DFSR" {
    var rig: Rig = .{ .demcr = test_dcb.demcr_bits.mon_en, .fail_write_address = test_dcb.demcr_address };
    var machine: test_Machine = .{ .halting = false };
    try std.testing.expectError(bus.Error.Unmapped, zig_monitor.pend(rig.core(), &machine, .breakpoint));
    try std.testing.expectEqual(@as(u32, 0), machine.dcb.dfsr);
    try std.testing.expectEqual(@as(u32, 0), rig.dfsr);

    rig.fail_write_address = test_dcb.dfsr_address;
    try std.testing.expectError(bus.Error.Unmapped, zig_monitor.pend(rig.core(), &machine, .watchpoint));
    try std.testing.expect(rig.demcr & test_dcb.demcr_bits.mon_pend != 0);
    try std.testing.expectEqual(@as(u32, 0), machine.dcb.dfsr);
}

test "take pends only when the machine holds an event, and only once" {
    var rig: Rig = .{ .demcr = test_dcb.demcr_bits.mon_en };
    var machine: test_Machine = .{ .halting = false };
    zig_monitor.take(rig.core(), &machine);
    try std.testing.expectEqual(test_dcb.demcr_bits.mon_en, rig.demcr);
    machine.monitor_pending = .breakpoint;
    zig_monitor.take(rig.core(), &machine);
    try std.testing.expect(rig.demcr & test_dcb.demcr_bits.mon_pend != 0);
    try std.testing.expectEqual(@as(?stop_machine.Monitor, null), machine.monitor_pending);
}
