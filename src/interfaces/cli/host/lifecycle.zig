//! The lifecycle peer: a tiny executable the lifecycle tests spawn as a
//! real second process. It holds a session's lease the way a real front
//! end does, so the tests can prove what the kernel does with the lock
//! across stop, kill and exit, which no in-process simulation can.
//!
//! Argv: `<cache-root> <scenario> <id-char> [kept-root]`. The peer prints
//! its session id, then the outcome of its close, one line each. `hold`
//! blocks until it is killed or stdin closes; `scratch` opens delete-on-close
//! scratch and frame files then holds; `clean` closes and exits; `hangup`
//! closes when the stop plumbing observes a stop request; `keep` marks the
//! session kept and closes into the optional kept root (`keep_stay` leaves a
//! pointer file without moving bytes).
const builtin = @import("builtin");
const std = @import("std");

const host = @import("ra8_host");

const history = host.history;

pub fn peer(init: std.process.Init) !u8 {
    switch (builtin.os.tag) {
        .linux, .windows => return runPeer(init),
        else => return error.OperationUnsupported,
    }
}

fn runPeer(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const argv = try init.minimal.args.toSlice(arena);
    if (argv.len < 4 or argv.len > 5) return error.BadArguments;
    const scenario = argv[2];
    const id: history.name.Id = @splat(argv[3][0]);
    try host.stops.install();
    defer host.stops.uninstall();
    const base = try history.base.Base.openConfigured(arena, init.io, argv[1], .cache, .{});
    var session = try history.session.Session.create(&base, .{ .id = id });
    return dispatch(init.io, arena, argv, scenario, &session);
}

fn dispatch(
    io: std.Io,
    arena: std.mem.Allocator,
    argv: []const []const u8,
    scenario: []const u8,
    session: *history.session.Session,
) !u8 {
    if (std.mem.eql(u8, scenario, "scratch")) {
        const scratch_file = try history.scratch.open(session, .scratch, "temp-0");
        defer scratch_file.close(io);
        try scratch_file.writePositionalAll(io, "ephemeral-scratch", 0);
        const frame_file = try history.scratch.open(session, .frames, "frame-0");
        defer frame_file.close(io);
        try frame_file.writePositionalAll(io, "ephemeral-frame", 0);
        try report(io, &session.id);
        waitStdin(io);
        return closed(io, session, null, .move);
    }
    try report(io, &session.id);
    if (std.mem.eql(u8, scenario, "hold")) {
        waitStdin(io);
        return closed(io, session, null, .move);
    }
    if (std.mem.eql(u8, scenario, "clean")) return closed(io, session, null, .move);
    if (std.mem.eql(u8, scenario, "hangup")) {
        while (!host.stops.requested()) io.sleep(.fromMilliseconds(10), .awake) catch break;
        const rc = try closed(io, session, null, .move);
        host.stops.finished();
        return rc;
    }
    if (std.mem.eql(u8, scenario, "keep") or std.mem.eql(u8, scenario, "keep_stay")) {
        if (argv.len != 5) return error.BadArguments;
        var kept = try history.base.Base.openConfigured(arena, io, argv[4], .kept, .{});
        try session.keep();
        const mode: history.session.Placement = if (std.mem.eql(u8, scenario, "keep_stay")) .stay else .move;
        return closed(io, session, &kept, mode);
    }
    return error.BadScenario;
}

fn waitStdin(io: std.Io) void {
    var buffer: [1]u8 = undefined;
    var slices = [_][]u8{&buffer};
    while (true) {
        const read = std.Io.File.stdin().readStreaming(io, &slices) catch break;
        if (read == 0) break;
    }
}

fn closed(
    io: std.Io,
    session: *history.session.Session,
    kept: ?*const history.base.Base,
    placement: history.session.Placement,
) !u8 {
    const outcome = try session.close(kept, placement);
    try reportOutcome(io, outcome);
    return 0;
}

fn report(io: std.Io, id: *const history.name.Id) !void {
    var line: [history.name.id_len + 1]u8 = undefined;
    @memcpy(line[0..history.name.id_len], id);
    line[history.name.id_len] = '\n';
    try writeAll(io, &line);
}

fn reportOutcome(io: std.Io, outcome: history.session.Outcome) !void {
    var line: [16]u8 = undefined;
    const tag = @tagName(outcome);
    @memcpy(line[0..tag.len], tag);
    line[tag.len] = '\n';
    try writeAll(io, line[0 .. tag.len + 1]);
}

fn writeAll(io: std.Io, line: []const u8) !void {
    try std.Io.File.stdout().writeStreamingAll(io, line);
}
