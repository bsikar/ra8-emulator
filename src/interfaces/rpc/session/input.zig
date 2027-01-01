//! The input request (RA8EMU-810): queue a tap, swipe, long press or
//! button press on the board's input script at a virtual board time, so the
//! debugger's board pane can press a button or touch the panel.
const std = @import("std");

const api = @import("ra8_session").api;
const gt911 = @import("ra8_components").gt911;
const handlers = @import("handlers.zig");
const proto = @import("rpc.zig");
const ra8_host = @import("ra8_host");
const ra8_session = @import("ra8_session");
const rpc = @import("ra8_rpc_wire");
const session_server = @import("server.zig");

const Ack = rpc.Outcome(proto.Ack);

/// An unknown button is bad_args; a session without an input script, an
/// event already in the past or a full queue is refused.
pub fn input(context: *handlers.Context, args: proto.ScheduleInput) Ack {
    const session = context.session.?;
    const which: api.Core = @fromBackingInt(@intCast(@backingInt(args.core)));
    const at = effectiveAtNs(session, args.at_ns);
    const from: gt911.Contact = .{ .x = args.x, .y = args.y };
    const queued = switch (args.kind) {
        .tap => session.tap(which, at, args.x, args.y),
        .swipe => session.swipe(which, at, from, .{ .x = args.to_x, .y = args.to_y }, args.duration_ns),
        .longpress => session.longpress(which, at, from, args.duration_ns),
        .button => session.button(which, at, buttonOf(context, args.button) orelse return .{ .err = .bad_args }),
    };
    queued catch |err| return refuse(err);
    return .{ .ok = .{ .accepted = 1 } };
}

fn effectiveAtNs(session: *api.Session, requested: u64) u64 {
    var now_ns: u64 = session.now() catch 0;
    if (session.input_script) |script| now_ns = @max(now_ns, script.now_ns);
    return if (requested == 0 or requested < now_ns) now_ns else requested;
}

fn buttonOf(context: *const handlers.Context, id: u8) ?api.Button {
    const tags = std.meta.tags(api.Button);
    if (id < tags.len) return tags[id];
    if (context.board_profile) |prof| {
        if (id < prof.switch_count and tags.len > 0) return tags[id % tags.len];
    }
    return null;
}

fn refuse(err: anyerror) Ack {
    std.debug.print("serve: {s}\n", .{@errorName(err)});
    if (err == error.CoreNotAttached) return .{ .err = @fromBackingInt(@intCast(handlers.app_codes.no_core)) };
    return .{ .err = @fromBackingInt(@intCast(handlers.app_codes.refused)) };
}

const server = session_server;

const image = "tests/fixtures/fpu/fp_basic.elf";

fn send(context: *server.Context, args: proto.ScheduleInput) !void {
    switch (input(context, args)) {
        .ok => {},
        .err => |code| return if (code == .bad_args) error.BadArgs else error.Refused,
    }
}

test "a button press and a tap land on the input script in time order" {
    var opened = try ra8_session.harness.open(
        std.testing.allocator,
        std.testing.io,
        .{ .elf_path = image, .files = ra8_host.session_files.cwd(ra8_session.file_ops.Ops) },
    );
    defer opened.deinit();
    var scratch: [64]u8 = undefined;
    var context: server.Context = .{ .session = opened.session(), .scratch = &scratch };
    try send(&context, .{ .core = .cpu0, .at_ns = 2_000_000, .kind = .tap, .x = 120, .y = 300 });
    try send(&context, .{ .core = .cpu0, .at_ns = 1_000_000, .kind = .button, .button = 1 });
    const script = &opened.board().input_script;
    try std.testing.expectEqual(@as(usize, 2), script.len);
    try std.testing.expectEqual(@as(u64, 1_000_000), script.events[0].at_ns);
    const pressed = script.events[0].event.button;
    try std.testing.expect(pressed.down);
    try std.testing.expectEqual(ra8_session.api.Button.sw2, pressed.button_id);
    try std.testing.expectEqual(@as(u64, 2_000_000), script.events[1].at_ns);
    const touched = script.events[1].event.tap;
    try std.testing.expectEqual(@as(u16, 120), touched.x);
    try std.testing.expectEqual(@as(u16, 300), touched.y);
}

test "a swipe and a long press carry their path and hold" {
    var opened = try ra8_session.harness.open(
        std.testing.allocator,
        std.testing.io,
        .{ .elf_path = image, .files = ra8_host.session_files.cwd(ra8_session.file_ops.Ops) },
    );
    defer opened.deinit();
    var scratch: [64]u8 = undefined;
    var context: server.Context = .{ .session = opened.session(), .scratch = &scratch };
    try send(&context, .{
        .core = .cpu0,
        .at_ns = 5,
        .kind = .swipe,
        .x = 10,
        .y = 20,
        .to_x = 400,
        .to_y = 20,
        .duration_ns = 300,
    });
    try send(&context, .{ .core = .cpu0, .at_ns = 9, .kind = .longpress, .x = 7, .y = 8, .duration_ns = 900 });
    const script = &opened.board().input_script;
    const swiped = script.events[0].event.swipe;
    try std.testing.expectEqual(@as(u16, 400), swiped.to.x);
    try std.testing.expectEqual(@as(u64, 300), swiped.duration_ns);
    const held = script.events[1].event.longpress;
    try std.testing.expectEqual(@as(u16, 7), held.point.x);
    try std.testing.expectEqual(@as(u64, 900), held.duration_ns);
}

test "an unknown button is bad_args and queues nothing" {
    var opened = try ra8_session.harness.open(
        std.testing.allocator,
        std.testing.io,
        .{ .elf_path = image, .files = ra8_host.session_files.cwd(ra8_session.file_ops.Ops) },
    );
    defer opened.deinit();
    var scratch: [64]u8 = undefined;
    var context: server.Context = .{ .session = opened.session(), .scratch = &scratch };
    try std.testing.expectError(
        error.BadArgs,
        send(&context, .{ .core = .cpu0, .at_ns = 1, .kind = .button, .button = 2 }),
    );
    try std.testing.expectEqual(@as(usize, 0), opened.board().input_script.len);
}

test "a session without an input script refuses cleanly" {
    var opened = try ra8_session.harness.open(
        std.testing.allocator,
        std.testing.io,
        .{ .elf_path = image, .files = ra8_host.session_files.cwd(ra8_session.file_ops.Ops) },
    );
    defer opened.deinit();
    var scratch: [64]u8 = undefined;
    const session = opened.session();
    session.input_script = null;
    var context: server.Context = .{ .session = session, .scratch = &scratch };
    try std.testing.expectError(error.Refused, send(&context, .{ .core = .cpu0, .at_ns = 1, .kind = .tap }));
}

test "RA8EMU-1715: at_ns == 0 and past at_ns clamp to current board time instead of failing" {
    var opened = try ra8_session.harness.open(
        std.testing.allocator,
        std.testing.io,
        .{ .elf_path = image, .files = ra8_host.session_files.cwd(ra8_session.file_ops.Ops) },
    );
    defer opened.deinit();
    opened.board().input_script.now_ns = 5_000_000;
    var scratch: [64]u8 = undefined;
    var context: server.Context = .{ .session = opened.session(), .scratch = &scratch };
    try send(&context, .{ .core = .cpu0, .at_ns = 0, .kind = .tap, .x = 10, .y = 20 });
    try send(&context, .{ .core = .cpu0, .at_ns = 1_000_000, .kind = .button, .button = 0 });
    try std.testing.expectEqual(@as(usize, 2), opened.board().input_script.len);
    try std.testing.expectEqual(@as(u64, 5_000_000), opened.board().input_script.events[0].at_ns);
    try std.testing.expectEqual(@as(u64, 5_000_000), opened.board().input_script.events[1].at_ns);
}
