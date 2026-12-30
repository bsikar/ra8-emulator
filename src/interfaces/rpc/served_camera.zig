//! A served session's camera (row 24): opening the host input a camera
//! source names, installing it on the board, and, whenever the session
//! keeps a history, putting the recorded port around it so the frames the
//! firmware captures are recorded and replayed. A pipe, a webcam and the
//! gradient all go through the same port. A change made while the cursor is
//! in the past forks through the session's fork router (`changeCamera`)
//! before it reaches `install`.
const std = @import("std");

const board_camera = @import("ra8_session").board.camera;
const camera = @import("session/camera.zig");
const handlers = @import("session/handlers.zig");
const ra8_chip = @import("ra8_chip");
const ra8_session = @import("ra8_session");
const recorded_camera = @import("ra8_session").board.recorded_camera;
const served_setup = @import("served_setup.zig");
const session_rpc = @import("session/rpc.zig");
const source_open = @import("ra8_host").camera.source_open;
const source_spec = @import("ra8_host").camera.source_spec;

fn recording(self: *served_setup.Served) bool {
    return self.history != null or self.ram_history != null;
}

/// Wraps the board's camera source in the recorded port when the session
/// keeps a history. Call once the history is bound.
pub fn attach(self: *served_setup.Served) !void {
    if (!recording(self)) return;
    try recorded_camera.attach(self.gpa, self.owner.session(), self.owner.board());
}

/// Opens the source `spec` names and makes it the board's camera source.
/// All or nothing: a source that will not open, or cannot be recorded,
/// changes nothing. While the session replays or stands in the past the
/// host is never touched: the recorded change installs a gradient behind
/// the recorded port, which serves every frame from the history, and the
/// port keeps the spec. The run's first live capture opens the source it
/// names (the user's pipe, webcam or file); a source that will not open
/// then is held in the port's `failed`, as a live change reports it, and
/// the gradient keeps serving.
pub fn install(self: *served_setup.Served, spec: source_spec.Spec) !void {
    return installWithPolicy(self, spec, self.context.camera_policy);
}

/// Installs an operator-configured CLI `--camera-source` (still enforces FIFO check and server webcam consent).
pub fn installCli(self: *served_setup.Served, spec: source_spec.Spec) !void {
    return installWithPolicy(self, spec, .{
        .root_dir = null,
        .allow_host_paths = true,
        .allow_stdin = true,
        .allow_webcam = spec.allow_webcam and self.context.camera_policy.allow_webcam,
    });
}

fn installWithPolicy(self: *served_setup.Served, spec: source_spec.Spec, policy: source_open.OpenPolicy) !void {
    const session = self.owner.session();
    const board = self.owner.board();
    const muted = session.outputMuted();
    const input = if (muted) null else try source_open.openWithPolicy(self.gpa, self.io, spec, policy);
    var next = try board_camera.source(board, self.gpa, input);
    errdefer next.close();
    if (recording(self)) {
        next = try recorded_camera.wrap(self.gpa, session, next, &board.wire.sensor.format);
        if (muted and spec.kind != .gradient) recorded_camera.from(next).?.later = try keep(self, spec);
    }
    board_camera.set(board, next);
}

/// A spec to open later, with its argument copied.
const Reopen = struct {
    served: *served_setup.Served,
    spec: source_spec.Spec,

    fn open(context: *anyopaque) anyerror!recorded_camera.FrameSource {
        const self: *Reopen = @ptrCast(@alignCast(context));
        const board = self.served.owner.board();
        const input = try source_open.openWithPolicy(
            self.served.gpa,
            self.served.io,
            self.spec,
            self.served.context.camera_policy,
        );
        const next = try board_camera.source(board, self.served.gpa, input);
        // The status line names the source now serving.
        if (recorded_camera.from(board.capture.source) != null) {
            board.capture.source.label = next.label;
            board.capture.source.detail = next.detail;
        }
        return next;
    }

    fn free(context: *anyopaque) void {
        const self: *Reopen = @ptrCast(@alignCast(context));
        const gpa = self.served.gpa;
        gpa.free(self.spec.arg);
        gpa.destroy(self);
    }
};

fn keep(self: *served_setup.Served, spec: source_spec.Spec) !recorded_camera.Later {
    const copy = try self.gpa.create(Reopen);
    errdefer self.gpa.destroy(copy);
    copy.* = .{ .served = self, .spec = spec };
    copy.spec.arg = try self.gpa.dupe(u8, spec.arg);
    return .{ .context = copy, .openFn = Reopen.open, .freeFn = Reopen.free };
}

threadlocal var live_allow_webcam: bool = false;

/// set_camera_source: with a history on, the change goes through the fork
/// router, which forks when the cursor is before the recorded end.
pub fn set(context: *anyopaque, spec: source_spec.Spec) anyerror!void {
    const self: *served_setup.Served = @ptrCast(@alignCast(context));
    if (self.owner.session().fork_router != null) {
        var buf: [256]u8 = undefined;
        const text = if (spec.arg.len == 0)
            @tagName(spec.kind)
        else
            try std.fmt.bufPrint(&buf, "{s}:{s}", .{ @tagName(spec.kind), spec.arg });
        live_allow_webcam = spec.allow_webcam;
        defer live_allow_webcam = false;
        try self.owner.session().changeCamera(.cpu0, text);
        return;
    }
    try install(self, spec);
}

/// The session's camera hook: the router applies a recorded or live change
/// here, replay included.
pub fn setDirect(context: *anyopaque, spec_text: []const u8) anyerror!void {
    const self: *served_setup.Served = @ptrCast(@alignCast(context));
    var parsed = try source_spec.parse(spec_text);
    parsed.allow_webcam = live_allow_webcam and self.context.camera_policy.allow_webcam;
    try install(self, parsed);
}

const setup = served_setup;
const ceu = ra8_chip.periph.ceu;
const frame_source = ra8_chip.periph.frame_source;
const feeder = ra8_session.history_replay_feeder;

const image = "tests/fixtures/dfu/dfu_bootloader.elf";
const frame_base: u32 = ra8_chip.core.memmap.sdram_end - 0x1000;
const width: u32 = 64;
const lines: u32 = 16;

/// A host source the replay must never call.
const Tripwire = struct {
    calls: u32 = 0,
    fn frameFn(context: *anyopaque, _: u64, _: frame_source.Shape) void {
        const self: *Tripwire = @ptrCast(@alignCast(context));
        self.calls += 1;
    }
    fn fillFn(context: *anyopaque, _: u32, _: u32, out: []u8) void {
        const self: *Tripwire = @ptrCast(@alignCast(context));
        self.calls += 1;
        @memset(out, 0xEE);
    }
    fn closeFn(context: *anyopaque) void {
        _ = context;
    }
    const vtable = frame_source.FrameSource.VTable{ .frame = frameFn, .fill = fillFn, .close = closeFn };
};

fn at(offset: u32) u32 {
    return ceu.win_base + offset;
}

fn capture(unit: *ceu.Ceu) void {
    unit.write(at(ceu.off.capwr), 4, width | lines << ceu.field.vertical_shift);
    unit.write(at(ceu.off.cdwdr), 4, width);
    unit.write(at(ceu.off.cdayr), 4, frame_base);
    unit.write(at(ceu.off.capsr), 4, ceu.field.capture_enable);
}

fn buffer(unit: *ceu.Ceu, out: []u8) !void {
    try unit.memory.?.read(frame_base, out);
}

test "a session without a history leaves the camera source bare" {
    var opened: setup.Served = undefined;
    try opened.open(std.testing.allocator, std.testing.io, image, null, null);
    defer opened.deinit();
    try std.testing.expect(recorded_camera.from(opened.owner.board().capture.source) == null);
}

test "a served history records the gradient and a picture, and replays the capture offline" {
    const gpa = std.testing.allocator;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    try temp.dir.writeFile(
        std.testing.io,
        .{ .sub_path = "still.ppm", .data = "P6\n2 1\n255\n" ++ "\x10\x20\x30\x40\x50\x60" },
    );
    const root = try temp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(root);
    const spec = try std.fmt.allocPrint(gpa, "image:{s}/still.ppm", .{root});
    defer gpa.free(spec);

    var served: setup.Served = undefined;
    try served.open(gpa, std.testing.io, image, null, .{});
    defer served.deinit();
    const session = served.owner.session();
    const unit = &served.owner.board().capture;

    // The default gradient is wrapped, and so is a source set over the wire.
    try std.testing.expect(recorded_camera.from(unit.source) != null);
    const gradient_label = unit.source.label;
    const taken = camera.setCameraSource(&served.context, .{ .text = spec });
    try std.testing.expectEqual(@as(u8, 1), taken.ok.accepted);
    const port = recorded_camera.from(unit.source).?;
    try std.testing.expectEqualStrings("still image", unit.source.label);
    try std.testing.expect(!std.mem.eql(u8, gradient_label, unit.source.label));

    // Enable SDRAM (SDCCR.EXENB) so synthetic CEU captures to frame_base land.
    const sdramc = ra8_chip.periph.sdramc;
    served.owner.board().sdram.write(sdramc.base + sdramc.off.sdccr, 1, 0x11);

    // A capture at the head of the run is recorded.
    _ = try session.run(.cpu0, .run);
    capture(unit);
    try std.testing.expectEqual(@as(?anyerror, null), port.failed);
    try std.testing.expectEqual(@as(u32, 1), unit.frames);
    var live: [width * lines]u8 = undefined;
    try buffer(unit, &live);
    try std.testing.expect(!std.mem.allEqual(u8, &live, 0));

    // Replayed at the same position, the bytes come from the history and
    // the host source behind the port is never called.
    const bridge = served.owner.transport().history.?;
    try feeder.loadSessionInterventions(session, try bridge.logBytes.?(bridge.context), .at);
    defer feeder.release(session);
    try std.testing.expectEqual(@as(usize, 1), session.replay_feeder.?.frames.items.len);
    var tripwire: Tripwire = .{};
    port.inner.close();
    port.inner = .{ .context = &tripwire, .vtable = &Tripwire.vtable };
    const zeros: [width * lines]u8 = @splat(0);
    try unit.memory.?.write(frame_base, &zeros);
    session.setReplaying(true);
    defer session.setReplaying(false);
    capture(unit);
    var replayed: [width * lines]u8 = undefined;
    try buffer(unit, &replayed);
    try std.testing.expectEqual(@as(?anyerror, null), port.failed);
    try std.testing.expectEqual(@as(u64, 1), port.replayed);
    try std.testing.expectEqual(@as(u32, 0), tripwire.calls);
    try std.testing.expectEqualSlices(u8, &live, &replayed);
}

const FakeWall = struct {
    now_ns: u64 = 0,
    fn now(context: *anyopaque) u64 {
        const self: *FakeWall = @ptrCast(@alignCast(context));
        self.now_ns += 1_000_000;
        return self.now_ns;
    }
    fn wall(self: *FakeWall) ra8_session.transport.Wall {
        return .{ .context = self, .nowFn = now };
    }
};

test "a replayed capture with nothing recorded stops the run and the stop reaches the transport, RPC and report" {
    const gpa = std.testing.allocator;
    var served: setup.Served = undefined;
    try served.open(gpa, std.testing.io, image, null, .{});
    defer served.deinit();
    const session = served.owner.session();
    const unit = &served.owner.board().capture;
    const port = recorded_camera.from(unit.source).?;
    _ = try session.run(.cpu0, .run);

    // A replay of a capture the history has no frame for.
    session.setReplaying(true);
    defer session.setReplaying(false);
    capture(unit);
    try std.testing.expectEqual(@as(?anyerror, recorded_camera.Error.UnrecordedCapture), port.failed);

    // The transport's next step ends on the failure, not on a finished step.
    const plane = served.owner.transport();
    var wall: FakeWall = .{};
    const ticket = try plane.command(.{ .step = .{ .core = .cpu0, .count = 1, .dir = .fwd } });
    const ended = try plane.finish(ticket, wall.wall(), null);
    const failure = ended.stop.replay_failed;
    try std.testing.expectEqual(ra8_session.stop_machine.ReplaySource.camera, failure.source);
    try std.testing.expectEqual(@as(anyerror, recorded_camera.Error.UnrecordedCapture), failure.err);

    // RPC: its own stop reason, with the source as the detail.
    const wire = handlers.stopped(session, .cpu0, ended);
    try std.testing.expectEqual(session_rpc.StopReason.replay_failed, wire.reason);
    try std.testing.expectEqual(@as(u32, 1), wire.detail);

    // CLI: the stop line names the source and the error.
    var line: [128]u8 = undefined;
    var out: std.Io.Writer = .fixed(&line);
    try ra8_session.step_hook.report.prefix(&out, ended.stop, false);
    try std.testing.expectEqualStrings("Replay failed: camera source, UnrecordedCapture, ", out.buffered());

    // Reported once: the failure is not left to stop the next slice too.
    try std.testing.expect(session.replay_failure == null);
}

test "recorded camera change replays without host source and failing live open changes nothing" {
    const gpa = std.testing.allocator;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const root = try temp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(root);
    // The recorded picture is gone by the time the change is replayed.
    const spec = try std.fmt.allocPrint(gpa, "image:{s}/gone.ppm", .{root});
    defer gpa.free(spec);

    var served: setup.Served = undefined;
    try served.open(gpa, std.testing.io, image, null, .{});
    defer served.deinit();
    const session = served.owner.session();
    const unit = &served.owner.board().capture;
    const hook = session.camera_hook.?;
    const bare = unit.source.context;

    // Live, a source that will not open leaves the recorded one in place.
    try std.testing.expectError(error.FileNotFound, hook.changeFn(hook.context, spec));
    try std.testing.expect(unit.source.context == bare);

    // Replaying, the host is not asked: the recorded port stays, serving
    // only what the history holds.
    session.setReplaying(true);
    defer session.setReplaying(false);
    try hook.changeFn(hook.context, spec);
    try std.testing.expect(unit.source.context != bare);
    const port = recorded_camera.from(unit.source).?;
    try std.testing.expect(!std.mem.eql(u8, "still image", unit.source.label));
    capture(unit);
    try std.testing.expectEqual(@as(?anyerror, recorded_camera.Error.UnrecordedCapture), port.failed);
}

test "a camera change replayed to the recorded end opens the user's source then, once, and a failure to open is held" {
    const gpa = std.testing.allocator;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const root = try temp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(root);
    const spec = try std.fmt.allocPrint(gpa, "image:{s}/still.ppm", .{root});
    defer gpa.free(spec);

    var served: setup.Served = undefined;
    try served.open(gpa, std.testing.io, image, null, .{});
    defer served.deinit();
    const session = served.owner.session();
    const unit = &served.owner.board().capture;
    const hook = session.camera_hook.?;
    const gradient_label = unit.source.label;

    // Replaying the change: the file is not there, and nothing asks for it.
    session.setReplaying(true);
    try hook.changeFn(hook.context, spec);
    const port = recorded_camera.from(unit.source).?;
    try std.testing.expectEqualStrings(gradient_label, unit.source.label);
    try std.testing.expect(port.later != null);
    try std.testing.expect(!port.live_tried);

    // The file is back and the run is live: the first capture opens it, once.
    try temp.dir.writeFile(
        std.testing.io,
        .{ .sub_path = "still.ppm", .data = "P6\n2 1\n255\n" ++ "\x10\x20\x30\x40\x50\x60" },
    );
    session.setReplaying(false);
    capture(unit);
    try std.testing.expect(port.live_tried);
    try std.testing.expectEqual(@as(?anyerror, null), port.failed);
    try std.testing.expectEqualStrings("still image", unit.source.label);
    try std.testing.expectEqualStrings("still image", port.inner.label);
    capture(unit);
    try std.testing.expectEqual(@as(?anyerror, null), port.failed);

    // A source that is gone at the end is held, and the stand-in serves on.
    try temp.dir.deleteFile(std.testing.io, "still.ppm");
    session.setReplaying(true);
    try hook.changeFn(hook.context, spec);
    session.setReplaying(false);
    const again = recorded_camera.from(unit.source).?;
    capture(unit);
    try std.testing.expectEqual(@as(?anyerror, error.FileNotFound), again.failed);
    try std.testing.expect(!std.mem.eql(u8, "still image", again.inner.label));
}
