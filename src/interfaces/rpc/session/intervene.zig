//! Console keystrokes and Skip BKPT from a remote front end (time-travel
//! design section 11). Both go through the Session's intervention choke
//! point, so in the recorded past they fork like a write does: the first
//! fork of a session refuses until branch_confirm_fork confirms it.
const std = @import("std");

const api = @import("ra8_session").api;
const handlers = @import("handlers.zig");
const proto = @import("rpc.zig");
const rpc = @import("ra8_rpc_wire");

const AckOutcome = rpc.Outcome(proto.Ack);

/// Bytes typed into the board's console UART.
pub const ConsoleInput = struct {
    core: proto.Core,
    bytes: []const u8,
    pub const max_len = .{ .bytes = 4096 };
};

pub fn consoleInput(context: *handlers.Context, args: ConsoleInput) AckOutcome {
    const sess = context.session orelse return refuse(error.NoSession);
    sess.consoleInput(core(args.core), args.bytes) catch |err| return refuse(err);
    return .{ .ok = .{ .accepted = 1 } };
}

/// Steps the core's PC over the BKPT it is stopped on.
pub fn skipBkpt(context: *handlers.Context, args: proto.CoreOnly) AckOutcome {
    const sess = context.session orelse return refuse(error.NoSession);
    sess.skipBkpt(core(args.core)) catch |err| return refuse(err);
    return .{ .ok = .{ .accepted = 1 } };
}

/// Restores the whole machine to before the most recent debugger write.
pub fn undoWrite(context: *handlers.Context, args: proto.CoreOnly) AckOutcome {
    _ = args;
    const sess = context.session orelse return refuse(error.NoSession);
    if (context.transport) |plane| if (plane.job != null) return refuse(error.Busy);
    sess.undoWrite() catch |err| return refuse(err);
    context.pending = null;
    return .{ .ok = .{ .accepted = 1 } };
}

/// Restores the whole machine's clean image checkpoint.
pub fn resetImage(context: *handlers.Context, args: proto.CoreOnly) AckOutcome {
    _ = args;
    const sess = context.session orelse return refuse(error.NoSession);
    if (context.transport) |plane| if (plane.job != null) return refuse(error.Busy);
    sess.resetImage() catch |err| return refuse(err);
    context.pending = null;
    return .{ .ok = .{ .accepted = 1 } };
}

/// Rewinds one recorded stop on `args.core` and emits the stop event.
pub fn stepBack(context: *handlers.Context, args: proto.CoreOnly) AckOutcome {
    const sess = context.session orelse return refuse(error.NoSession);
    if (context.transport) |plane| if (plane.job != null) return refuse(error.Busy);
    sess.stepBack(core(args.core)) catch |err| return refuse(err);
    context.pending = handlers.reported(sess, args.core, .{ .stop = .stepped });
    return .{ .ok = .{ .accepted = 1 } };
}

fn core(of: proto.Core) api.Core {
    return @fromBackingInt(@intCast(@backingInt(of)));
}

fn refuse(err: anyerror) AckOutcome {
    const value = switch (err) {
        error.NoSession => proto.app_codes.no_session,
        error.CoreNotAttached => handlers.app_codes.no_core,
        error.NoHistory => handlers.app_codes.history,
        else => handlers.app_codes.refused,
    };
    return .{ .err = @fromBackingInt(@intCast(value)) };
}

test "intervention handlers return no_session instead of panicking when session is null" {
    var scratch: [64]u8 = undefined;
    var ctx: handlers.Context = .{ .session = null, .scratch = &scratch };
    const no_sess = proto.app_codes.no_session;
    try std.testing.expectEqual(no_sess, @backingInt(consoleInput(&ctx, .{ .core = .cpu0, .bytes = "a" }).err));
    try std.testing.expectEqual(no_sess, @backingInt(skipBkpt(&ctx, .{ .core = .cpu0 }).err));
    try std.testing.expectEqual(no_sess, @backingInt(undoWrite(&ctx, .{ .core = .cpu0 }).err));
    try std.testing.expectEqual(no_sess, @backingInt(resetImage(&ctx, .{ .core = .cpu0 }).err));
    try std.testing.expectEqual(no_sess, @backingInt(stepBack(&ctx, .{ .core = .cpu0 }).err));
}
