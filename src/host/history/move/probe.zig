//! Per-operation fault/kill observation. Null in ordinary callers.
const std = @import("std");

const f = @import("../test_fixture.zig");

pub const Phase = enum {
    native_before,
    native_moved,
    source_marked,
    target_created,
    target_owned,
    target_marked,
    file_linked,
    file_unlinked,
    target_ready,
    target_unmarked,
    source_unmarked,
    source_deleted,
};
pub const Probe = struct {
    context: *anyopaque,
    force_fallback: bool = false,
    reached: *const fn (*anyopaque, Phase, std.Io.Dir, []const u8, std.Io.Dir, []const u8) anyerror!void,
};
pub fn reach(
    probe: ?Probe,
    phase: Phase,
    source: std.Io.Dir,
    from: []const u8,
    target: std.Io.Dir,
    to: []const u8,
) !void {
    if (probe) |hook| try hook.reached(hook.context, phase, source, from, target, to);
}

const self_mod = @This();

test "host move observation propagates an injected interruption to its caller" {
    var fixture = try f.Fixture.init();
    defer fixture.deinit();
    var observed = false;
    const callback = struct {
        fn reached(
            context: *anyopaque,
            phase: self_mod.Phase,
            _: std.Io.Dir,
            _: []const u8,
            _: std.Io.Dir,
            _: []const u8,
        ) !void {
            const seen: *bool = @ptrCast(@alignCast(context));
            seen.* = phase == .file_linked;
            return error.OwnedInterruption;
        }
    };
    try std.testing.expectError(
        error.OwnedInterruption,
        self_mod.reach(
            .{
                .context = &observed,
                .reached = callback.reached,
            },
            .file_linked,
            fixture.cache.dir,
            "source",
            fixture.kept.dir,
            "target",
        ),
    );
    try std.testing.expect(observed);
}
