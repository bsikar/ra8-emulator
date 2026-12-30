//! The set_camera_source handler (RA8EMU-795): choose where the CEU's
//! pixels come from over the wire. The text is the `--camera-source`
//! syntax and parses with the same parser, so the two cannot drift. A spec
//! that does not parse is `bad_args`; one the session cannot open is
//! `refused` and the old source stays. A webcam opens only when the client
//! says its user already consented: under --stdio the session's terminal
//! is the wire, so it can never ask there.
const std = @import("std");

const handlers = @import("handlers.zig");
const proto = @import("rpc.zig");
const rpc = @import("ra8_rpc_wire");
const session_server = @import("server.zig");
const source_spec = @import("ra8_host").camera.source_spec;

const Ack = rpc.Outcome(proto.Ack);
const refused: Ack = .{ .err = @fromBackingInt(@intCast(handlers.app_codes.refused)) };

pub fn setCameraSource(context: *handlers.Context, args: proto.CameraSource) Ack {
    const camera = context.camera orelse return refused;
    var spec = source_spec.parse(args.text) catch return .{ .err = .bad_args };
    const policy = context.camera_policy;
    if (spec.kind == .webcam) {
        if (!policy.allow_webcam or args.allow_webcam == 0) return refused;
        spec.allow_webcam = true;
    } else if (spec.kind != .gradient and !policy.allow_host_paths) {
        return refused;
    } else {
        spec.allow_webcam = false;
    }
    camera.setFn(camera.context, spec) catch |err| {
        std.debug.print("serve: {s}\n", .{@errorName(err)});
        return refused;
    };
    return .{ .ok = .{ .accepted = 1 } };
}

const camera_mod = @This();

const Hook = struct {
    calls: u32 = 0,
    last: source_spec.Spec = .{},
    fail: bool = false,

    fn set(context: *anyopaque, spec: source_spec.Spec) anyerror!void {
        const self: *Hook = @ptrCast(@alignCast(context));
        if (self.fail) return error.FileNotFound;
        self.calls += 1;
        self.last = spec;
    }
};

fn contextWith(hook: ?*Hook) session_server.Context {
    var context: session_server.Context = .{ .session = undefined, .scratch = &.{} };
    if (hook) |h| context.camera = .{ .context = h, .setFn = Hook.set };
    return context;
}

fn refusedCode(outcome: anytype) ?u16 {
    return switch (outcome) {
        .ok => null,
        .err => |code| @backingInt(code),
    };
}

test "a parsed spec reaches the hook and is acknowledged" {
    var hook: Hook = .{};
    var context = contextWith(&hook);
    const outcome = camera_mod.setCameraSource(&context, .{ .text = "video:clip.y4m,loop" });
    try std.testing.expectEqual(@as(u8, 1), outcome.ok.accepted);
    try std.testing.expectEqual(@as(u32, 1), hook.calls);
    try std.testing.expectEqual(source_spec.Kind.video, hook.last.kind);
    try std.testing.expectEqualStrings("clip.y4m,loop", hook.last.arg);
    try std.testing.expect(!hook.last.allow_webcam);
}

test "bad text is bad_args; no hook or a failed open is refused" {
    var hook: Hook = .{};
    var context = contextWith(&hook);
    const bad = camera_mod.setCameraSource(&context, .{ .text = "projector" });
    try std.testing.expect(bad == .err and bad.err == .bad_args);
    try std.testing.expectEqual(@as(u32, 0), hook.calls);
    var bare = contextWith(null);
    try std.testing.expectEqual(
        @as(?u16, session_server.app_codes.refused),
        refusedCode(camera_mod.setCameraSource(&bare, .{ .text = "gradient" })),
    );
    hook.fail = true;
    try std.testing.expectEqual(
        @as(?u16, session_server.app_codes.refused),
        refusedCode(camera_mod.setCameraSource(&context, .{ .text = "gradient" })),
    );
}

test "a webcam needs both server --allow-webcam policy and client consent; host paths respect policy" {
    var hook: Hook = .{};
    var context = contextWith(&hook);
    // Wire allow_webcam=1 alone must not override server camera_policy.allow_webcam=false.
    try std.testing.expectEqual(
        @as(?u16, session_server.app_codes.refused),
        refusedCode(camera_mod.setCameraSource(&context, .{ .text = "webcam", .allow_webcam = 1 })),
    );
    try std.testing.expectEqual(@as(u32, 0), hook.calls);

    context.camera_policy.allow_webcam = true;
    try std.testing.expectEqual(
        @as(?u16, session_server.app_codes.refused),
        refusedCode(camera_mod.setCameraSource(&context, .{ .text = "webcam" })),
    );
    try std.testing.expectEqual(@as(u32, 0), hook.calls);
    const allowed = camera_mod.setCameraSource(&context, .{ .text = "webcam", .allow_webcam = 1 });
    try std.testing.expectEqual(@as(u8, 1), allowed.ok.accepted);
    try std.testing.expect(hook.last.allow_webcam);

    // Non-loopback host-path restriction blocks image/video/pipe while allowing gradient.
    context.camera_policy.allow_host_paths = false;
    try std.testing.expectEqual(
        @as(?u16, session_server.app_codes.refused),
        refusedCode(camera_mod.setCameraSource(&context, .{ .text = "image:still.ppm" })),
    );
    const grad = camera_mod.setCameraSource(&context, .{ .text = "gradient" });
    try std.testing.expectEqual(@as(u8, 1), grad.ok.accepted);
}

test "CameraSource round-trips through the codec" {
    var bytes: [600]u8 = undefined;
    const encoded = try proto.encode(
        proto.CameraSource,
        .{ .text = "pipe:-,320x240,rgb565", .allow_webcam = 1 },
        &bytes,
    );
    const back = try proto.decode(proto.CameraSource, encoded);
    try std.testing.expectEqualStrings("pipe:-,320x240,rgb565", back.text);
    try std.testing.expectEqual(@as(u8, 1), back.allow_webcam);
}
