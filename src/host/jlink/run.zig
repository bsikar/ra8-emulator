//! Runs one debug probe tool (`ra8_probe` or legacy J-Link) to completion
//! within a deadline or cancellation flag, capturing its combined output into
//! a caller buffer. The whole process tree is stopped when cancelled or past
//! the deadline, so a wedged probe never holds the caller.
const builtin = @import("builtin");
const std = @import("std");

const pipe = @import("../os_pipe.zig");
const Process = @import("../process.zig").Process;
const test_process = @import("../process.zig");

pub const Result = struct { code: i32, output: []const u8 };

pub fn run(io: std.Io, argv: []const []const u8, out: []u8, timeout_ms: u32) !Result {
    return runWithCancel(io, argv, out, timeout_ms, null);
}

pub fn runWithCancel(
    io: std.Io,
    argv: []const []const u8,
    out: []u8,
    timeout_ms: u32,
    cancel: ?*const std.atomic.Value(bool),
) !Result {
    const deadline = std.Io.Clock.awake.now(io).nanoseconds + @as(i96, timeout_ms) * std.time.ns_per_ms;
    var process = try Process.spawn(io, argv, std.Io.Dir.cwd());
    var used: usize = 0;
    const wait_result = waitBounded(&process, io, deadline, cancel, out, &used);
    const term = process.finish();
    try process.close();
    try wait_result;
    const done = try term;
    return .{ .code = switch (done) {
        .exited => |code| @intCast(code),
        else => -1,
    }, .output = out[0..used] };
}

fn waitBounded(
    process: *Process,
    io: std.Io,
    deadline: i96,
    cancel: ?*const std.atomic.Value(bool),
    out: []u8,
    used: *usize,
) !void {
    var eof = [2]bool{ false, false };
    while (true) {
        if (cancel) |flag| {
            if (flag.load(.acquire)) return error.Canceled;
        }
        if (std.Io.Clock.awake.now(io).nanoseconds >= deadline) return error.ProbeTimeout;
        const exited = try process.exited();
        used.* = try drain(process, &eof, out, used.*);
        if (exited and eof[0] and eof[1]) return;
        if (exited) try process.stopTree();
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
}

fn drain(process: *Process, eof: *[2]bool, out: []u8, start: usize) !usize {
    var used = start;
    for ([_]?std.Io.File{ process.child.stdout, process.child.stderr }, 0..) |maybe, index| {
        if (eof[index]) continue;
        const file = maybe orelse return error.MissingOutputPipe;
        var bytes: [4096]u8 = undefined;
        const count = try pipe.read(process.io, file, &bytes) orelse continue;
        if (count == 0) {
            eof[index] = true;
            continue;
        }
        if (count > out.len - used) return error.ProbeOutputLimit;
        @memcpy(out[used..][0..count], bytes[0..count]);
        used += count;
    }
    return used;
}

const self_mod = @This();

test "bounded probe runner captures output and enforces timeout" {
    if (!test_process.supported) return error.SkipZigTest;
    const on_windows = builtin.os.tag == .windows;
    const fast: []const []const u8 = if (on_windows)
        &.{ "cmd.exe", "/d", "/c", "echo probe-ok" }
    else
        &.{ "/bin/sh", "-c", "printf probe-ok" };
    var out: [256]u8 = undefined;
    const ran = try self_mod.run(std.testing.io, fast, &out, 5_000);
    try std.testing.expectEqual(@as(i32, 0), ran.code);
    try std.testing.expect(std.mem.indexOf(u8, ran.output, "probe-ok") != null);

    const slow: []const []const u8 = if (on_windows)
        &.{ "cmd.exe", "/d", "/c", "ping -n 30 127.0.0.1 >NUL" }
    else
        &.{ "/bin/sh", "-c", "sleep 30" };
    try std.testing.expectError(error.ProbeTimeout, self_mod.run(std.testing.io, slow, &out, 40));
}

fn triggerCancel(io: std.Io, flag: *std.atomic.Value(bool)) void {
    std.Io.sleep(io, .fromMilliseconds(40), .awake) catch return;
    flag.store(true, .release);
}

test "bounded probe runner terminates subprocess promptly when cancelled" {
    if (!test_process.supported) return error.SkipZigTest;
    const on_windows = builtin.os.tag == .windows;
    const slow: []const []const u8 = if (on_windows)
        &.{ "cmd.exe", "/d", "/c", "ping -n 30 127.0.0.1 >NUL" }
    else
        &.{ "/bin/sh", "-c", "sleep 30" };
    var cancel_flag: std.atomic.Value(bool) = .init(false);
    const thread = try std.Thread.spawn(.{}, triggerCancel, .{ std.testing.io, &cancel_flag });
    defer thread.join();
    var out: [256]u8 = undefined;
    try std.testing.expectError(
        error.Canceled,
        self_mod.runWithCancel(std.testing.io, slow, &out, 10_000, &cancel_flag),
    );
}
