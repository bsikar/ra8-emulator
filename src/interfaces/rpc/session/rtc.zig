//! The rtc request (RA8EMU-809): the board's RTC calendar in one snapshot,
//! decoded, for the debugger's time bar.
const std = @import("std");

const handlers = @import("handlers.zig");
const proto = @import("rpc.zig");
const ra8_chip = @import("ra8_chip");
const ra8_host = @import("ra8_host");
const ra8_session = @import("ra8_session");
const rpc = @import("ra8_rpc_wire");
const session_rtc = @import("ra8_session").rtc;
const session_server = @import("server.zig");

const Outcome = rpc.Outcome(proto.RtcReport);

/// A server without a clock hook refuses; counters that hold no date come
/// back with `valid` 0 and every date field 0.
pub fn rtc(context: *handlers.Context, args: proto.CoreOnly) Outcome {
    _ = args;
    const clock = context.clock orelse return .{ .err = @fromBackingInt(@intCast(handlers.app_codes.refused)) };
    const raw = clock.counters();
    const found = session_rtc.decode(raw);
    const date = found orelse session_rtc.Calendar{
        .year = 0,
        .month = 0,
        .day = 0,
        .hour = 0,
        .minute = 0,
        .second = 0,
    };
    return .{ .ok = .{
        .running = @intFromBool(raw.running),
        .valid = @intFromBool(found != null),
        .year = date.year,
        .month = date.month,
        .day = date.day,
        .hour = date.hour,
        .minute = date.minute,
        .second = date.second,
    } };
}

const server = session_server;
const board_rtc = ra8_session.board.rtc;

const image = "tests/fixtures/fpu/fp_basic.elf";

fn ask(context: *server.Context) !proto.RtcReport {
    return switch (rtc(context, .{ .core = .cpu0 })) {
        .ok => |report| report,
        .err => error.Refused,
    };
}

test "a seeded clock reports its date and that it runs" {
    var opened = try ra8_session.harness.open(
        std.testing.allocator,
        std.testing.io,
        .{ .elf_path = image, .files = ra8_host.session_files.cwd(ra8_session.file_ops.Ops) },
    );
    defer opened.deinit();
    var scratch: [64]u8 = undefined;
    var context: server.Context = .{ .session = opened.session(), .scratch = &scratch };
    context.clock = board_rtc.clock(opened.board());
    opened.board().clock.seed(.{ .year = 26, .month = 10, .day = 8, .hour = 9, .minute = 47, .second = 5 });
    const report = try ask(&context);
    try std.testing.expectEqual(@as(u8, 1), report.valid);
    try std.testing.expectEqual(@as(u8, 1), report.running);
    try std.testing.expectEqual(@as(u16, 2026), report.year);
    try std.testing.expectEqual(@as(u8, 10), report.month);
    try std.testing.expectEqual(@as(u8, 8), report.day);
    try std.testing.expectEqual(@as(u8, 9), report.hour);
    try std.testing.expectEqual(@as(u8, 47), report.minute);
    try std.testing.expectEqual(@as(u8, 5), report.second);
}

test "a clock nobody started reports the reset date, stopped" {
    var opened = try ra8_session.harness.open(
        std.testing.allocator,
        std.testing.io,
        .{ .elf_path = image, .files = ra8_host.session_files.cwd(ra8_session.file_ops.Ops) },
    );
    defer opened.deinit();
    var scratch: [64]u8 = undefined;
    var context: server.Context = .{ .session = opened.session(), .scratch = &scratch };
    context.clock = board_rtc.clock(opened.board());
    const report = try ask(&context);
    try std.testing.expectEqual(@as(u8, 0), report.running);
    try std.testing.expectEqual(@as(u8, 1), report.valid);
    try std.testing.expectEqual(@as(u16, 2000), report.year);
    try std.testing.expectEqual(@as(u8, 1), report.month);
    try std.testing.expectEqual(@as(u8, 1), report.day);
}

test "counters firmware left invalid report no date" {
    var opened = try ra8_session.harness.open(
        std.testing.allocator,
        std.testing.io,
        .{ .elf_path = image, .files = ra8_host.session_files.cwd(ra8_session.file_ops.Ops) },
    );
    defer opened.deinit();
    var scratch: [64]u8 = undefined;
    var context: server.Context = .{ .session = opened.session(), .scratch = &scratch };
    context.clock = board_rtc.clock(opened.board());
    opened.board().clock.reg[ra8_chip.periph.rtc.off.moncnt] = 0x13;
    const report = try ask(&context);
    try std.testing.expectEqual(@as(u8, 0), report.valid);
    try std.testing.expectEqual(@as(u16, 0), report.year);
}

test "a server without a clock refuses rtc" {
    var opened = try ra8_session.harness.open(
        std.testing.allocator,
        std.testing.io,
        .{ .elf_path = image, .files = ra8_host.session_files.cwd(ra8_session.file_ops.Ops) },
    );
    defer opened.deinit();
    var scratch: [64]u8 = undefined;
    var context: server.Context = .{ .session = opened.session(), .scratch = &scratch };
    try std.testing.expectError(error.Refused, ask(&context));
}
