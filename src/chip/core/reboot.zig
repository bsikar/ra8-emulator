//! The warm reboot: what performing a reset request does to the core.
//!
//! A block decides the part should reset (AIRCR.SYSRESETREQ, or a watchdog
//! underflow with RSTIRQS set); the core is the engine's, so the board asks here and
//! the run loop performs it at the next chunk boundary.
//!
//! Performing it is deliberately small. SP and PC come back out of the vector
//! table, interrupts are unmasked, and any handler frames the run was inside
//! are abandoned. It is NOT a reload of the image: RAM survives the reset the
//! way it does on silicon, where a boot counter or a warm-start marker the
//! firmware parked in noinit memory is exactly what it wants to read on the
//! way back up. dev re-streams every PT_LOAD segment instead and wipes it.
//!
//! What this does not do is reset the peripherals. A system reset takes most
//! of the part back to its reset values; here every block keeps its state, so
//! a firmware that assumes a peripheral came back cold passes here and fails
//! on the bench. The board takes the interrupt latches down on its way past,
//! because a line still pending would be entered before the firmware has put
//! its vector table back, and the rest is named in the end-of-run report.

const std = @import("std");

/// A pending reset: the board sets `requested`, the run loop performs it.
pub const Reboot = struct {
    /// Where the vector table is, so the part can come up out of it.
    vector_base: u32 = 0,
    requested: bool = false,
    /// Resets actually performed.
    performed: u32 = 0,

    /// Reset the core and report the address it comes up at. `interrupts` is
    /// the controller to abandon frames on, when the run has one.
    pub fn perform(self: *Reboot, core: anytype, interrupts: anytype) !u32 {
        self.requested = false;
        try core.resetFromVectorTable(self.vector_base);
        try core.setRegister(.primask, 0);
        if (interrupts) |controller| controller.depth = 0;
        self.performed +%= 1;
        return core.register(.pc);
    }
};

test "Reboot.perform resets core, unmasks primask, clears interrupt depth, and wraps counter" {
    const FakeCore = struct {
        vtor: u32 = 0,
        primask: u32 = 1,
        pc: u32 = 0x0200_0100,
        fail_reset: bool = false,
        fn resetFromVectorTable(self: *@This(), base: u32) !void {
            if (self.fail_reset) return error.ResetFailed;
            self.vtor = base;
            self.pc = base + 0x40;
        }
        fn setRegister(self: *@This(), which: enum { primask }, val: u32) !void {
            _ = which;
            self.primask = val;
        }
        fn register(self: *@This(), which: enum { pc }) !u32 {
            _ = which;
            return self.pc;
        }
    };
    const FakeIrq = struct { depth: u32 = 3 };
    var core: FakeCore = .{};
    var irq: FakeIrq = .{};
    const some_irq: ?*FakeIrq = &irq;
    var rb: Reboot = .{ .vector_base = 0x0200_0000, .requested = true, .performed = std.math.maxInt(u32) };
    try std.testing.expectEqual(@as(u32, 0x0200_0040), try rb.perform(&core, some_irq));
    try std.testing.expectEqual(@as(u32, 0x0200_0000), core.vtor);
    try std.testing.expectEqual(@as(u32, 0), core.primask);
    try std.testing.expectEqual(@as(u32, 0), irq.depth);
    try std.testing.expect(!rb.requested);
    try std.testing.expectEqual(@as(u32, 0), rb.performed);
    const no_irq: ?*FakeIrq = null;
    rb.requested = true;
    _ = try rb.perform(&core, no_irq);
    try std.testing.expectEqual(@as(u32, 1), rb.performed);
    core.fail_reset = true;
    rb.requested = true;
    try std.testing.expectError(error.ResetFailed, rb.perform(&core, some_irq));
    try std.testing.expect(!rb.requested);
    try std.testing.expectEqual(@as(u32, 1), rb.performed);
}
