//! Which cores a machine carries, slot by slot (RA8EMU-1342).
//!
//! Slot 0 is the primary core: it always exists, comes out of reset first
//! and is the one a run starts on. Slot 1 is optional. A machine without a
//! second core has none: asking for one is refused with `error.AbsentCore`,
//! never answered with an idle placeholder.
const std = @import("std");

const Core = @import("core.zig").Core;

const chip_root = @import("../../root.zig");

pub const Slot = enum(u1) { cpu0, cpu1 };

pub const Error = error{AbsentCore};

pub const Topology = struct {
    primary: Core,
    second: ?Core = null,

    /// The core in `slot`, or null when the machine has none there.
    pub fn at(self: Topology, slot: Slot) ?Core {
        return switch (slot) {
            .cpu0 => self.primary,
            .cpu1 => self.second,
        };
    }

    /// The core in `slot`, refused when the machine has none there.
    pub fn require(self: Topology, slot: Slot) Error!Core {
        return self.at(slot) orelse Error.AbsentCore;
    }

    pub fn has(self: Topology, slot: Slot) bool {
        return self.at(slot) != null;
    }

    pub fn count(self: Topology) u2 {
        return if (self.second != null) 2 else 1;
    }
};

const core = chip_root.core.machine.core;

const topology = @This();

test "a single-core topology exposes slot 0 and refuses slot 1" {
    const m33 = core.cortexM33(.{ .security = false, .fpu = .single, .systicks = 1 });
    const single: topology.Topology = .{ .primary = m33 };
    try std.testing.expectEqual(@as(u2, 1), single.count());
    try std.testing.expect(single.has(.cpu0));
    try std.testing.expect(!single.has(.cpu1));
    try std.testing.expectEqual(m33.cpuid, (try single.require(.cpu0)).cpuid);
    try std.testing.expectEqual(@as(?core.Core, null), single.at(.cpu1));
    try std.testing.expectError(error.AbsentCore, single.require(.cpu1));
}

test "a dual-core topology answers both slots independently" {
    const m85 = core.cortexM85(.{ .security = true, .fpu = .double, .systicks = 2 });
    const m33 = core.cortexM33(.{ .security = true, .fpu = .single, .systicks = 2 });
    const dual: topology.Topology = .{ .primary = m85, .second = m33 };
    try std.testing.expectEqual(@as(u2, 2), dual.count());
    try std.testing.expect(dual.has(.cpu0));
    try std.testing.expect(dual.has(.cpu1));
    try std.testing.expectEqual(m85.cpuid, (try dual.require(.cpu0)).cpuid);
    try std.testing.expectEqual(m33.cpuid, (try dual.require(.cpu1)).cpuid);
}
