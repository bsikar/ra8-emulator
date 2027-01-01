//! Reverse execution and clean-image restart for DAP sessions with history.
const std = @import("std");

const inspection = @import("inspection.zig");
const p = @import("protocol.zig");
const Points = @import("points.zig").Points;
const session = @import("ra8_session");
const stepping = @import("stepping.zig");

pub const Stop = struct {
    core: session.api.Core,
    reason: []const u8,
};

pub fn supported(target: ?inspection.Target) bool {
    const t = target orelse return false;
    const h = t.session.history orelse return false;
    return t.session.window_driver == null and h.capacity > 0;
}

pub fn handles(command: []const u8) bool {
    return std.mem.eql(u8, command, "stepBack") or
        std.mem.eql(u8, command, "reverseContinue") or
        std.mem.eql(u8, command, "restart");
}

pub fn run(
    target: inspection.Target,
    inspect: *inspection.Inspection,
    points: *const Points,
    configured: bool,
    command: []const u8,
    args: p.Value,
) !Stop {
    if (!supported(target)) return error.UnsupportedRequest;
    if (!configured) return error.NotConfigured;
    if (std.mem.eql(u8, command, "restart")) {
        try target.session.resetImage();
        try inspect.invalidate();
        return .{ .core = target.session.currentCore(), .reason = "entry" };
    }
    const core = try inspection.Inspection.thread(target, args);
    if (std.mem.eql(u8, command, "stepBack")) return runStepBack(target, inspect, core, args);
    try target.session.reverseContinue(core);
    try inspect.invalidate();
    const machine = try target.session.machine(core);
    const pc = try target.session.register(core, .pc);
    const reason: []const u8 = if (machine.breaks.hit(pc)) |id|
        (if (points.isInstruction(core, id)) "instruction breakpoint" else "breakpoint")
    else
        "step";
    return .{ .core = core, .reason = reason };
}

fn runStepBack(
    target: inspection.Target,
    inspect: *inspection.Inspection,
    core: session.api.Core,
    args: p.Value,
) !Stop {
    const gran = try stepping.Granularity.parse(args);
    const image = target.images[@backingInt(core)];
    const start_pc = try target.session.register(core, .pc);
    const origin = if (gran == .statement) stepping.Origin.at(image, start_pc) else null;
    try target.session.stepBack(core);
    if (origin) |orig| {
        var steps: u32 = 1;
        while (steps < 512) : (steps += 1) {
            const pc = target.session.register(core, .pc) catch break;
            if (!orig.sameStatement(image, pc)) break;
            target.session.stepBack(core) catch break;
        }
    }
    try inspect.invalidate();
    return .{ .core = core, .reason = "step" };
}
