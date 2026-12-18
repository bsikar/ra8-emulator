//! A debugger script: lines of the command language, played into a session.
//!
//! A script is how a debugging session becomes reproducible. Each line is
//! parsed and applied in turn, and with `echo` on each command is printed
//! behind the prompt first, so the transcript reads the way the session
//! would have looked typed by hand and diffs cleanly against a checked-in
//! copy. A line that does not parse prints `error: <why>` and the script
//! carries on, the same as a command that parses but cannot be carried out.
const std = @import("std");

const commands = @import("commands.zig");
const session = @import("session.zig");

/// What the debugger prints before each command it reads or echoes.
pub const prompt = "(ra8) ";

/// Play every line of `text` into `target`, stopping early at `quit`.
pub fn play(target: anytype, text: []const u8, out: anytype, echo: bool) !session.Outcome {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (try one(target, line, out, echo) == .quit) return .quit;
    }
    return .more;
}

/// Parse and apply a single line. A blank or comment-only line does nothing
/// and is not echoed.
pub fn one(target: anytype, line: []const u8, out: anytype, echo: bool) !session.Outcome {
    const parsed = commands.parse(line) catch |err| {
        if (echo) try out.print("{s}{s}\n", .{ prompt, std.mem.trim(u8, line, " \t\r") });
        try out.print("error: {s}\n", .{@errorName(err)});
        return .more;
    };
    const command = parsed orelse return .more;
    if (echo) try out.print("{s}{s}\n", .{ prompt, std.mem.trim(u8, line, " \t\r") });
    return target.apply(command, out);
}

const test_self = @This();

const test_script = test_self;

/// Answers each command with its name, the way a session answers with
/// what happened; `quit` ends the script.
const Echo = struct {
    pub fn apply(_: *Echo, command: commands.Command, out: anytype) !session.Outcome {
        try out.print("did {s}\n", .{@tagName(command)});
        return if (command == .quit) .quit else .more;
    }
};

test "a script echoes each command, reports a bad line and stops at quit" {
    var target: Echo = .{};
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    const text =
        \\# walk the nops
        \\step
        \\
        \\  step   # the second
        \\jump 0
        \\quit
        \\step
    ;
    try std.testing.expectEqual(session.Outcome.quit, try test_script.play(&target, text, &out.writer, true));
    try std.testing.expectEqualStrings(
        \\(ra8) step
        \\did step
        \\(ra8) step   # the second
        \\did step
        \\(ra8) jump 0
        \\error: UnknownCommand
        \\(ra8) quit
        \\did quit
        \\
    , out.written());
}

test "without echo only the answers are printed, and a script may end without quit" {
    var target: Echo = .{};
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try std.testing.expectEqual(
        session.Outcome.more,
        try test_script.play(&target, "step\nstep\n", &out.writer, false),
    );
    try std.testing.expectEqualStrings("did step\ndid step\n", out.written());
}
