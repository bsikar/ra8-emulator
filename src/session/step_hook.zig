//! The debugger's driver state and the Zig core's debug entry points.
//!
//! src/session/stop_machine.zig decides when a session stops. Driver holds
//! the machine a run is driven by and how the last run ended, and routes the
//! firmware's stores to the debug units (FPB, DWT, ITM, DCB). The Zig core
//! feeds it through watch.bus.zig and zig.drive.zig.
const std = @import("std");

const breakpoint = @import("breakpoint.zig");
pub const core_view = @import("core_view.zig");
pub const coverage = @import("coverage/root.zig");
const cpu_coverage = @import("ra8_chip").core.cpu.coverage;
const cpu_mod = @import("ra8_chip").core.cpu.cpu;
pub const cycle_count = @import("cycle_count.zig");
const dcb = @import("ra8_chip").periph.dcb;
pub const debug_read = @import("debug_read.zig");
const dwt = @import("ra8_chip").periph.dwt;
const fpb = @import("fpb.zig");
const itm = @import("ra8_chip").periph.itm;
pub const report = @import("report.zig");
pub const rtos = @import("rtos/rtos.zig");
pub const stack = @import("stack/stack.zig");
const stop_machine = @import("stop_machine.zig");
pub const watch = @import("watch/watch.zig");
pub const zig = @import("zig/zig.zig");

/// Optional structural coverage and MC/DC step hook wired beside `Driver`.
/// Zero overhead when both pointers are null or disabled.
const CoverageHook = struct {
    recorder: ?*cpu_coverage.Recorder = null,
    mcdc: ?*cpu_coverage.McdcTracker = null,

    /// Attach optional coverage and MC/DC trackers.
    pub fn attach(
        self: *CoverageHook,
        recorder: ?*cpu_coverage.Recorder,
        mcdc: ?*cpu_coverage.McdcTracker,
    ) void {
        self.recorder = recorder;
        self.mcdc = mcdc;
    }

    /// Detach coverage hooks, restoring the zero-overhead disabled path.
    pub fn detach(self: *CoverageHook) void {
        self.recorder = null;
        self.mcdc = null;
    }

    /// Record a basic-block / PC execution when a recorder is attached.
    pub inline fn recordBlock(self: *const CoverageHook, pc: u32) void {
        const rec = self.recorder orelse return;
        rec.recordBlock(pc);
    }

    /// Record a conditional branch edge when a recorder is attached.
    pub inline fn recordBranch(self: *const CoverageHook, pc: u32, taken: bool) void {
        const rec = self.recorder orelse return;
        rec.recordBranch(pc, taken);
    }

    /// Record an MC/DC decision evaluation when an MC/DC tracker is attached.
    pub inline fn recordConditionOutcome(
        self: *const CoverageHook,
        decision_id: u32,
        cond_count: u8,
        outcome_mask: u32,
        decision_result: bool,
    ) void {
        const tracker = self.mcdc orelse return;
        tracker.recordConditionOutcome(decision_id, cond_count, outcome_mask, decision_result);
    }

    /// Reset attached coverage and MC/DC tables.
    pub fn reset(self: *const CoverageHook) void {
        if (self.recorder) |rec| rec.reset();
        if (self.mcdc) |tracker| tracker.reset();
    }

    /// Return a `RetireListener` feeding `recorder`, or null when disabled.
    pub fn retireListener(self: *const CoverageHook) ?cpu_mod.RetireListener {
        const rec = self.recorder orelse return null;
        if (!rec.enabled) return null;
        return .{ .context = rec, .instructionFn = coverageRetireThunk };
    }
};

fn coverageRetireThunk(context: *anyopaque, address: u32) void {
    const rec: *cpu_coverage.Recorder = @ptrCast(@alignCast(context));
    rec.recordBlock(address);
}

/// The machine a run is driven by, and how the last run ended.
pub const Driver = struct {
    machine: *stop_machine.Machine,
    /// Why the last run stopped, or null when it spent its budget.
    last: ?stop_machine.Stop = null,
    /// Set as reached when the machine stops, so a run loop driving the
    /// core ends at the stop instead of starting its next stretch. Null on
    /// a bare run, where stopping the engine is enough.
    latch: ?*breakpoint.Break = null,
    /// The firmware wrote the FPB since its registers were last put back
    /// into memory. The PPB is plain memory, so the word just stored is
    /// what a read would see until the register file is written over it.
    unit_dirty: bool = false,
    /// DWT_CYCCNT counted per instruction while a cycle watch is live.
    cycles: cycle_count.Count = .{},

    /// Clear the previous verdict before a run is started.
    pub fn arm(self: *Driver) void {
        self.last = null;
    }

    /// A store the firmware made, handed to the FPB when it lands there.
    pub fn stored(self: *Driver, address: u32, value: u32, width: u8) void {
        if (inside(address, itm.base, itm.limits.span)) {
            _ = self.machine.itm.write(address - itm.base, value, width);
        } else if (inside(address, fpb.base, fpb.limits.max_span)) {
            if (self.machine.fpb.write(address - fpb.base, value)) self.unit_dirty = true;
        } else if (inside(address, dwt.base, dwt.limits.end)) {
            self.storedDwt(address, value, width);
        } else {
            self.storedDcb(address, value, width);
        }
    }

    fn storedDwt(self: *Driver, address: u32, value: u32, width: u8) void {
        if (address == dwt.base + dwt.offsets.cyccnt and width == 4) {
            if (self.machine.dwt.cycleWritten(value)) |index| self.machine.onUnitMatch(index);
            return;
        }
        // A DWT_CTRL store lands after this hook, so NUMCOMP is put
        // back over it before the next instruction reads it.
        if (!self.machine.dwt.write(address - dwt.base, value) and
            address - dwt.base < 4) self.machine.dwt.changed = true;
    }

    fn storedDcb(self: *Driver, address: u32, value: u32, width: u8) void {
        if (inside(address, dcb.demcr_address, 4)) {
            if (traceEnabled(address, value, width)) |on| self.machine.dwt.trcena = on;
        } else if (address == dcb.dfsr_address) {
            self.machine.dcb.clearStatus(value);
        } else if (inside(address, dcb.base, dcb.span)) {
            _ = self.machine.dcb.write(address - dcb.base, value);
            if (self.machine.dcb.takeHalt()) self.machine.requestHalt();
        }
    }

    /// A load the firmware made, which may clear a DWT MATCHED flag.
    pub fn loaded(self: *Driver, address: u32) void {
        if (inside(address, dwt.base, dwt.limits.end)) self.machine.dwt.loaded(address - dwt.base);
    }
};

/// DEMCR.TRCENA as a store of `width` bytes at `address` in DEMCR sets it,
/// or null when the store leaves that bit alone.
fn traceEnabled(address: u32, value: u32, width: u8) ?bool {
    const shift: u6 = @intCast((address - dcb.demcr_address) * 8);
    const span = (@as(u64, 1) << @intCast(@as(u32, width) * 8)) - 1;
    if ((span << shift) & dcb.demcr_bits.trcena == 0) return null;
    return (@as(u64, value) << shift) & dcb.demcr_bits.trcena != 0;
}

fn inside(address: u32, from: u32, span: u32) bool {
    return address >= from and address < from + span;
}

test {
    _ = coverage;
    _ = cycle_count;
    _ = debug_read;
}

test "CoverageHook is zero-overhead when detached and records when attached" {
    var hook: CoverageHook = .{};
    try std.testing.expectEqual(@as(?cpu_mod.RetireListener, null), hook.retireListener());
    hook.recordBlock(0x0200_0008);
    hook.recordBranch(0x0200_000C, true);
    hook.recordConditionOutcome(1, 2, 0b11, true);

    var rec: cpu_coverage.Recorder = .{};
    var mcdc: cpu_coverage.McdcTracker = .{};
    rec.enable();
    mcdc.enable();
    hook.attach(&rec, &mcdc);

    const listener = hook.retireListener() orelse return error.TestUnexpectedResult;
    listener.instruction(0x0200_0010);
    hook.recordBranch(0x0200_0014, false);
    hook.recordConditionOutcome(1, 2, 0b11, true);
    hook.recordConditionOutcome(1, 2, 0b10, false);
    hook.recordConditionOutcome(1, 2, 0b01, false);

    try std.testing.expectEqual(@as(u64, 1), rec.blockCount(0x0200_0010));
    try std.testing.expectEqual(@as(u64, 1), rec.branchCounts(0x0200_0014).?.not_taken);
    try std.testing.expect(mcdc.verifyDecision(1).?.mcdc_covered);

    hook.reset();
    try std.testing.expectEqual(@as(usize, 0), rec.blocks_used);
    try std.testing.expectEqual(@as(usize, 0), mcdc.decisions_used);

    hook.detach();
    try std.testing.expectEqual(@as(?cpu_mod.RetireListener, null), hook.retireListener());
}
