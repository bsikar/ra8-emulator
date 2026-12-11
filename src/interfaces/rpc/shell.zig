//! Opt-in PTY shell handlers and stream pump for a served connection.
const Ack = @import("session/rpc.zig").Ack;
const Context = @import("session/handlers.zig").Context;
const rpc = @import("ra8_rpc_wire");
const wire = @import("shell_wire.zig");

pub const routes = .{
    .{ @backingInt(wire.Method.open), open },
    .{ @backingInt(wire.Method.write), write },
    .{ @backingInt(wire.Method.resize), resize },
    .{ @backingInt(wire.Method.close), close },
};

pub fn open(context: *Context, args: wire.Open) rpc.Outcome(wire.Id) {
    const mgr = context.shell_manager orelse return refuse(wire.Id, error.Unavailable);
    const id = mgr.open(args.cols, args.rows, args.cwd) catch |err| return refuse(wire.Id, err);
    return .{ .ok = .{ .id = id } };
}

pub fn write(context: *Context, args: wire.Write) rpc.Outcome(Ack) {
    const mgr = context.shell_manager orelse return refuse(Ack, error.Unavailable);
    mgr.write(args.id, args.bytes) catch |err| return refuse(Ack, err);
    return .{ .ok = .{ .accepted = 1 } };
}

pub fn resize(context: *Context, args: wire.Resize) rpc.Outcome(Ack) {
    const mgr = context.shell_manager orelse return refuse(Ack, error.Unavailable);
    mgr.resize(args.id, args.cols, args.rows) catch |err| return refuse(Ack, err);
    return .{ .ok = .{ .accepted = 1 } };
}

pub fn close(context: *Context, args: wire.Id) rpc.Outcome(Ack) {
    const mgr = context.shell_manager orelse return refuse(Ack, error.Unavailable);
    mgr.close(args.id) catch |err| return refuse(Ack, err);
    return .{ .ok = .{ .accepted = 1 } };
}

pub fn forget(context: *Context) void {
    if (context.shell_manager) |mgr| mgr.closeAll();
}

pub fn pump(context: *Context, server: anytype, tx: []u8) !void {
    const mgr = context.shell_manager orelse return;
    var buf: [4096]u8 = undefined;
    for (0..8) |_| {
        const evt = mgr.pollNext(&buf) orelse return;
        switch (evt) {
            .data => |d| try server.emit(wire.Data, wire.data_topic, .{ .id = d.id, .bytes = buf[0..d.len] }, tx),
            .exit => |x| try server.emit(wire.Exit, wire.exit_topic, .{ .id = x.id, .exit_code = x.code }, tx),
        }
    }
}

fn refuse(comptime T: type, err: anyerror) rpc.Outcome(T) {
    const code: u16 = switch (err) {
        error.InvalidPath, error.NameTooLong => return .{ .err = .bad_args },
        error.TooManyShells => wire.codes.limit,
        error.UnknownShell => wire.codes.unknown,
        error.Unsupported => wire.codes.unsupported,
        error.Unavailable => wire.codes.unavailable,
        else => wire.codes.io,
    };
    return .{ .err = @fromBackingInt(code) };
}
