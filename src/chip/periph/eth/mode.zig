//! The R-Switch mode machine shared by ETHA and GWCA. Both agents reset
//! into DISABLE and follow the transition graphs in HUM chapters 32.4.1.1
//! and 34.4.1.1. This records accepted transitions immediately; timing and
//! transition prerequisites are handled by the peripherals that own them.
//!
//! OPERATION also steps straight back to CONFIG: ra8_eth_gwca_default_open
//! brings GWCA up to OPERATION and then asks for CONFIG without passing
//! DISABLE, and eth_open_probe passes that path on the EK-RA8D2 bench.
const std = @import("std");

const chip_root = @import("../../root.zig");

pub const Mode = enum(u2) {
    reset = 0,
    disable = 1,
    config = 2,
    operation = 3,
};

/// Whether the request follows the ETHA/GWCA transition graph in the manual.
fn reachable(from: Mode, to: Mode) bool {
    if (from == to) return true;
    return switch (from) {
        .reset => to == .disable,
        .disable => to == .reset or to == .config or to == .operation,
        .config => to == .disable or to == .operation,
        .operation => to == .disable or to == .config,
    };
}

/// One mode machine: what it was commanded, where it is, and the steps it
/// would not take.
pub const Machine = struct {
    mode: Mode = .disable,
    /// Mode commands the firmware wrote.
    commands: u32 = 0,
    /// Commands that moved the machine.
    changes: u32 = 0,
    /// Commands refused because the step does not exist.
    refused: u32 = 0,
    /// The mode the last refused command asked for.
    last_refused: ?Mode = null,

    pub fn command(self: *Machine, value: u32) void {
        self.commands +|= 1;
        const wanted: Mode = @fromBackingInt(@intCast(@as(u2, @truncate(value))));
        if (!reachable(self.mode, wanted)) {
            self.refused +|= 1;
            self.last_refused = wanted;
            return;
        }
        if (wanted != self.mode) self.changes +|= 1;
        self.mode = wanted;
    }

    /// What the status register reports: where the machine actually is, not
    /// what it was last asked for.
    pub fn status(self: *const Machine) u32 {
        return @backingInt(self.mode);
    }

    pub fn operational(self: *const Machine) bool {
        return self.mode == .operation;
    }

    pub fn quiet(self: *const Machine) bool {
        return self.commands == 0;
    }
};

const eth_mode = chip_root.periph.eth.mode;

test "the machine starts in the reset default disable mode" {
    const machine = eth_mode.Machine{};
    try std.testing.expectEqual(eth_mode.Mode.disable, machine.mode);
    try std.testing.expect(machine.quiet());
}

test "a reset-mode request returns the agent to disable" {
    var machine = eth_mode.Machine{};
    machine.command(@backingInt(eth_mode.Mode.reset));
    try std.testing.expectEqual(eth_mode.Mode.reset, machine.mode);
    machine.command(@backingInt(eth_mode.Mode.disable));
    try std.testing.expectEqual(eth_mode.Mode.disable, machine.mode);
    try std.testing.expectEqual(@as(u32, 0), machine.refused);
}

test "the firmware mode path reaches operation without refused commands" {
    var machine = eth_mode.Machine{};
    for ([_]eth_mode.Mode{ .operation, .disable, .config, .disable, .operation }) |mode| {
        machine.command(@backingInt(mode));
    }
    try std.testing.expectEqual(eth_mode.Mode.operation, machine.mode);
    try std.testing.expectEqual(@as(u32, 0), machine.refused);
}

test "the mode graph permits driver paths and rejects skipped states" {
    try std.testing.expect(eth_mode.reachable(.reset, .disable));
    try std.testing.expect(eth_mode.reachable(.disable, .reset));
    try std.testing.expect(eth_mode.reachable(.disable, .config));
    try std.testing.expect(eth_mode.reachable(.config, .disable));
    try std.testing.expect(eth_mode.reachable(.disable, .operation));
    try std.testing.expect(eth_mode.reachable(.operation, .disable));
    try std.testing.expect(!eth_mode.reachable(.reset, .config));
    try std.testing.expect(!eth_mode.reachable(.reset, .operation));
    try std.testing.expect(eth_mode.reachable(.config, .operation));
    try std.testing.expect(eth_mode.reachable(.operation, .config));
    try std.testing.expect(!eth_mode.reachable(.operation, .reset));
}

test "a refused request leaves status at the actual mode" {
    var machine = eth_mode.Machine{ .mode = .reset };
    machine.command(@backingInt(eth_mode.Mode.operation));
    try std.testing.expectEqual(eth_mode.Mode.operation, machine.last_refused.?);
    try std.testing.expectEqual(@as(u32, @backingInt(eth_mode.Mode.reset)), machine.status());
    try std.testing.expectEqual(@as(u32, 1), machine.refused);
}

test "commanding the current mode does not change or refuse it" {
    var machine = eth_mode.Machine{};
    machine.command(@backingInt(eth_mode.Mode.disable));
    machine.command(@backingInt(eth_mode.Mode.disable));
    try std.testing.expectEqual(@as(u32, 0), machine.changes);
    try std.testing.expectEqual(@as(u32, 2), machine.commands);
    try std.testing.expectEqual(@as(u32, 0), machine.refused);
}

test "operation is the mode in which the rings live" {
    var machine = eth_mode.Machine{};
    machine.command(@backingInt(eth_mode.Mode.operation));
    try std.testing.expect(machine.operational());
}

test "GWCA default open re-enters operation after configuring queues" {
    var machine = eth_mode.Machine{};
    for ([_]eth_mode.Mode{ .operation, .config, .operation }) |mode| {
        machine.command(@backingInt(mode));
    }
    try std.testing.expectEqual(@as(u32, 0), machine.refused);
    try std.testing.expectEqual(eth_mode.Mode.operation, machine.mode);
}

test "GWCA default open steps from operation back to config, as the bench does" {
    var machine: eth_mode.Machine = .{};
    for ([_]eth_mode.Mode{ .config, .disable, .operation, .config, .disable, .operation }) |mode| {
        machine.command(@backingInt(mode));
    }
    try std.testing.expectEqual(@as(u32, 0), machine.refused);
    try std.testing.expectEqual(eth_mode.Mode.operation, machine.mode);
}

test "command, change and refusal counters saturate without wrapping to quiet" {
    const max_u32 = std.math.maxInt(u32);
    var machine = eth_mode.Machine{
        .mode = .reset,
        .commands = max_u32,
        .changes = max_u32,
        .refused = max_u32,
    };
    machine.command(@backingInt(eth_mode.Mode.operation));
    machine.command(@backingInt(eth_mode.Mode.disable));
    try std.testing.expectEqual(max_u32, machine.commands);
    try std.testing.expectEqual(max_u32, machine.refused);
    try std.testing.expectEqual(max_u32, machine.changes);
    try std.testing.expect(!machine.quiet());
}
