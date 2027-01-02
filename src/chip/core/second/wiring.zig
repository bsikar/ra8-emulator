//! What CPU1 takes from the board it sits on (RA8EMU-1012). CPU1's
//! bring-up belongs to the chip; the board only hands over this wiring:
//! the bus CPU1's stores reach, the divider that sizes its turns, the
//! reboot latch and the CPU1 control page that release it, the slot the
//! board routes CPU1's events through, and two hooks back into the board.
const std = @import("std");

const CoreWindows = @import("../windows.zig").CoreWindows;
const cpu_ctrl = @import("../../periph/cpu_ctrl.zig");
const Guest = @import("../cpu/memory/guest/guest.zig").Guest;
const machine = @import("../machine/machine.zig");
const part = @import("../part/part.zig");
const rate = @import("../rate.zig");
const reboot = @import("../reboot.zig");
const registry = @import("../../periph/registry.zig");

/// Pluggable secondary-core hold/release control and initial VTOR provider.
pub const Release = struct {
    context: *const anyopaque,
    runningFn: *const fn (context: *const anyopaque) bool,
    initvtorFn: *const fn (context: *const anyopaque) u32,

    pub fn running(self: Release) bool {
        return self.runningFn(self.context);
    }

    pub fn initvtor(self: Release) u32 {
        return self.initvtorFn(self.context);
    }
};

pub const Wiring = struct {
    /// The shared peripheral bus CPU1's stores fall through to.
    bus: *registry.Bus,
    /// SCKDIVCR2, which sizes CPU1's turns against CPU0's.
    dividers: *const u16,
    /// Fixed core clock ratio (`cpu1_hz : cpu0_hz`), overriding `dividers` when set.
    clock_ratio: ?rate.Ratio = null,
    /// The board's reboot latch, read each time CPU1 asks whether it is
    /// held, since the run may attach it after CPU1 opens.
    reboot: *const ?*reboot.Reboot,
    /// The CPU1 control page (CPU1ACTCSR, CPU1INITVTOR) that releases it.
    release: *const cpu_ctrl.CpuCtrl,
    /// Optional machine-specific release/reset controller (overriding `release`).
    custom_release: ?Release = null,
    /// Hold CPU1 immediately at initial cold open when gated.
    initial_hold: bool = false,
    /// Re-hold CPU1 whenever the controller gates or asserts reset.
    hold_while_gated: bool = false,
    /// Where the board looks for CPU1's store, so INTSELR events reach
    /// CPU1's NVIC and DTC1.
    cpu1: *?Guest,
    /// The core in slot 1, or null when the machine has no second core.
    core: ?machine.Core = part.cores.cpu1,
    context: *anyopaque,
    /// Seeds a core's own PPB windows with their reset values.
    primeFn: *const fn (context: *anyopaque, memory: Guest, windows: CoreWindows) anyerror!void,
    /// Takes a SYSRESETREQ from CPU1, the part's one software reset.
    resetFn: *const fn (context: *anyopaque) void,

    pub fn prime(self: Wiring, memory: Guest, windows: CoreWindows) !void {
        return self.primeFn(self.context, memory, windows);
    }

    pub fn requestReset(self: Wiring) void {
        self.resetFn(self.context);
    }

    pub fn releaseRunning(self: Wiring) bool {
        if (self.custom_release) |rel| return rel.running();
        return self.release.running();
    }

    /// True while CPU1 is live-stalled via `CPU1WAITCR.CPUWAIT` (RA8D2/RA8P1).
    /// Separate from `releaseRunning` so asserting `CPUWAIT` after release
    /// pauses fetch/execution without resetting CPU1 from `INITVTOR`.
    pub fn releaseWaitStalled(self: Wiring) bool {
        if (self.custom_release != null) return false;
        return self.release.waitStalled();
    }

    pub fn releaseInitVtor(self: Wiring) u32 {
        if (self.custom_release) |rel| return rel.initvtor();
        return self.release.initvtor;
    }
};

test "Wiring dispatches cpu_ctrl fallback, custom Release override, prime, and reset hooks" {
    const Hooks = struct {
        primed: bool = false,
        resets: u32 = 0,
        running: bool = true,
        vtor: u32 = 0x2204_0000,
        fn onPrime(ctx: *anyopaque, _: Guest, _: CoreWindows) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.primed = true;
        }
        fn onReset(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.resets += 1;
        }
        fn isRunning(ctx: *const anyopaque) bool {
            const self: *const @This() = @ptrCast(@alignCast(ctx));
            return self.running;
        }
        fn getVtor(ctx: *const anyopaque) u32 {
            const self: *const @This() = @ptrCast(@alignCast(ctx));
            return self.vtor;
        }
    };
    var hooks: Hooks = .{};
    var bus = registry.Bus.init(std.testing.allocator);
    defer bus.deinit();
    const div: u16 = 0;
    const rb: ?*reboot.Reboot = null;
    var ctrl: cpu_ctrl.CpuCtrl = .{};
    var slot: ?Guest = null;
    var w: Wiring = .{
        .bus = &bus,
        .dividers = &div,
        .reboot = &rb,
        .release = &ctrl,
        .cpu1 = &slot,
        .context = &hooks,
        .primeFn = Hooks.onPrime,
        .resetFn = Hooks.onReset,
    };
    try std.testing.expectEqual(ctrl.running(), w.releaseRunning());
    try std.testing.expectEqual(ctrl.initvtor, w.releaseInitVtor());
    w.custom_release = .{ .context = &hooks, .runningFn = Hooks.isRunning, .initvtorFn = Hooks.getVtor };
    try std.testing.expect(w.releaseRunning());
    try std.testing.expectEqual(@as(u32, 0x2204_0000), w.releaseInitVtor());
    const dummy_windows: CoreWindows = undefined;
    try w.prime(.{ .store = undefined }, dummy_windows);
    w.requestReset();
    try std.testing.expect(hooks.primed);
    try std.testing.expectEqual(@as(u32, 1), hooks.resets);
}
