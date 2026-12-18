//! Build ownership and live event delivery for a single served connection.
const builtin = @import("builtin");
const std = @import("std");

const Ack = @import("session/rpc.zig").Ack;
const Context = @import("session/handlers.zig").Context;
const ra8_host = @import("ra8_host");
const rpc = @import("ra8_rpc_wire");
const session_server = @import("session/server.zig");
const wire = @import("build_wire.zig");

pub const routes = .{
    .{ @backingInt(wire.Method.start), start },
    .{ @backingInt(wire.Method.status), status },
    .{ @backingInt(wire.Method.cancel), cancel },
};

pub fn start(context: *Context, args: wire.Start) rpc.Outcome(wire.Id) {
    if (context.project) |project| if (project.parsed != null) return .{ .err = .bad_args };
    const runner = context.build_runner orelse return refuse(wire.Id, error.Unavailable);
    const id = runner.start(
        .{
            .step = args.step,
            .options = args.options,
            .artifact = args.artifact,
            .timeout_ms = args.timeout_ms,
        },
    ) catch |err| return refuse(wire.Id, err);
    context.build_id = id;
    context.build_completion_sent = false;
    return .{ .ok = .{ .id = id } };
}

pub fn status(context: *Context, args: wire.Id) rpc.Outcome(wire.Status) {
    const runner = context.build_runner orelse return refuse(wire.Status, error.Unavailable);
    if (args.id != context.build_id) return refuse(wire.Status, error.UnknownBuild);
    const job = runner.get(args.id) catch |err| return refuse(wire.Status, err);
    const done = job.done.load(.acquire);
    return .{
        .ok = .{
            .id = args.id,
            .done = @intFromBool(done),
            .result = if (done) job.result[0..job.result_len] else "",
        },
    };
}

pub fn cancel(context: *Context, args: wire.Id) rpc.Outcome(Ack) {
    const runner = context.build_runner orelse return refuse(Ack, error.Unavailable);
    if (args.id != context.build_id) return refuse(Ack, error.UnknownBuild);
    runner.cancel(args.id) catch |err| return refuse(Ack, err);
    return .{ .ok = .{ .accepted = 1 } };
}

pub fn forget(context: *Context) void {
    if (context.build_runner) |runner| runner.release(context.build_id);
    context.build_id = 0;
    context.build_completion_sent = false;
}

pub fn pump(context: *Context, server: anytype, tx: []u8) !void {
    const runner = context.build_runner orelse return;
    if (context.build_id == 0) return;
    const job = runner.get(context.build_id) catch return;
    // Finite work per server pump, including when output floods the subscriber.
    for (0..8) |_| {
        // Acquire completion before checking the queue: its final push must precede
        // the empty observation, or completion could overtake the last chunk.
        const done = job.done.load(.acquire);
        const event = job.queue.pop(runner.io) orelse {
            if (done and !context.build_completion_sent) {
                try server.emit(
                    wire.Status,
                    wire.completed_topic,
                    .{ .id = job.id, .done = 1, .result = job.result[0..job.result_len] },
                    tx,
                );
                context.build_completion_sent = true;
            }
            return;
        };
        try server.emit(
            wire.Event,
            wire.event_topic,
            .{
                .id = job.id,
                .sequence = event.sequence,
                .kind = event.kind,
                .bytes = event.bytes[0..event.len],
            },
            tx,
        );
    }
}

fn refuse(comptime T: type, err: anyerror) rpc.Outcome(T) {
    const code: u16 = switch (err) {
        error.InvalidRecipe, error.InvalidPath, error.NameTooLong => return .{ .err = .bad_args },
        error.BuildBusy => wire.codes.busy,
        error.UnknownBuild => wire.codes.unknown_job,
        error.Unavailable => wire.codes.unavailable,
        else => wire.codes.io,
    };
    return .{ .err = @fromBackingInt(code) };
}

const io = std.testing.io;

const Sink = struct {
    chunks: usize = 0,
    completions: usize = 0,
    pub fn emit(self: *Sink, comptime T: type, topic: u16, value: T, _: []u8) !void {
        if (T == wire.Event) {
            try std.testing.expectEqual(wire.event_topic, topic);
            try std.testing.expectEqual(@as(usize, 0), self.completions);
            try std.testing.expectEqualStrings("tail", value.bytes);
            self.chunks += 1;
        } else {
            try std.testing.expectEqual(wire.completed_topic, topic);
            try std.testing.expectEqual(@as(usize, 1), self.chunks);
            try std.testing.expectEqual(@as(u8, 1), value.done);
            self.completions += 1;
        }
    }
};

test "build connection ownership refuses guessed IDs and emits all queued output before one completion" {
    if (!ra8_host.build.process.supported) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const compiler = if (builtin.os.tag == .windows)
        "C:/ra8-no-such-compiler/zig.exe"
    else
        "/ra8-no-such-compiler/zig";
    var runner = try ra8_host.build.Runner.init(io, tmp.dir, compiler);
    defer runner.clear();
    var owner: session_server.Context = .{ .session = undefined, .scratch = &.{}, .build_runner = &runner };
    var other: session_server.Context = .{ .session = undefined, .scratch = &.{}, .build_runner = &runner };
    const id = @This().start(&owner, .{ .step = "", .options = "[]", .artifact = "", .timeout_ms = 5000 }).ok.id;
    try std.testing.expectEqual(wire.codes.unknown_job, @backingInt(@This().cancel(&other, .{ .id = id }).err));
    @This().forget(&other);
    const job = try runner.get(id);
    const deadline = std.Io.Clock.awake.now(io).nanoseconds + 5_000_000_000;
    while (!job.done.load(.acquire)) {
        if (std.Io.Clock.awake.now(io).nanoseconds >= deadline) return error.BuildDidNotFinish;
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    const got_status = @This().status(&owner, .{ .id = id }).ok;
    const err_code = @This().start(
        &owner,
        .{ .step = "--help", .options = "[]", .artifact = "", .timeout_ms = 5000 },
    ).err;
    try std.testing.expectEqual(@as(u16, 2), @backingInt(err_code));
    try std.testing.expectEqual(id, (try runner.get(id)).id);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, got_status.result, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("failed", parsed.value.object.get("state").?.string);
    try std.testing.expectEqualStrings("not_started", parsed.value.object.get("cleanup").?.string);
    try std.testing.expectEqualStrings("", parsed.value.object.get("artifact").?.string);
    job.queue.push(io, .stdout, "tail");
    var sink: Sink = .{};
    try @This().pump(&owner, &sink, &.{});
    try @This().pump(&owner, &sink, &.{});
    try std.testing.expectEqual(@as(usize, 1), sink.completions);
    @This().forget(&owner);
    try std.testing.expect(runner.job == null);
    try std.testing.expectEqual(@as(u64, 0), owner.build_id);
}
