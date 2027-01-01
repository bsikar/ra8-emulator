//! Dedicated single-producer execution worker thread for `ra8_emulator serve`
//! (RA8EMU-1238). The worker owns `plane.pump` while RPC/GDB turns bracket at
//! slice boundaries (`acquire`/`release`) so virtual-time emulation runs decoupled
//! from WebSocket frame serialization and browser frame pacing.
const board_mod = @import("ra8_board");
const served_setup = @import("served_setup.zig");
const session = @import("ra8_session");
const session_rpc = @import("session/rpc.zig");
const session_server = @import("session/server.zig");
const std = @import("std");

const Board = board_mod.board.Board;
const transport_mod = session.transport;

const worker_slice_ns: u64 = 2_000_000;

pub const Worker = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    plane: *transport_mod.Transport,
    wall: transport_mod.Wall,
    run_policy: session.run.policy.RunPolicy = .{},
    pace_clock: session.run.pacer.HostClock,
    board_speed: session.board.speed.BoardSpeed = undefined,
    mutex: std.Io.Mutex = .init,
    work_cond: std.Io.Condition = .init,
    rpc_cond: std.Io.Condition = .init,
    closing: bool = false,
    worker_busy: bool = false,
    rpc_waiting: u32 = 0,
    active_job: std.atomic.Value(bool) = .init(false),
    latched_finished: ?transport_mod.Finished = null,
    latched_error: ?anyerror = null,
    slices_pumped: u64 = 0,
    slice_hook: ?struct { context: *anyopaque, tickFn: *const fn (*anyopaque) void } = null,
    thread: ?std.Thread = null,

    pub fn open(
        gpa: std.mem.Allocator,
        io: std.Io,
        board: *Board,
        sess: *session.api.Session,
        plane: *transport_mod.Transport,
        wall: transport_mod.Wall,
    ) !*Worker {
        const self = try gpa.create(Worker);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .plane = plane,
            .wall = wall,
            .pace_clock = session.run.pacer.HostClock.init(io),
        };
        self.run_policy.attach(board);
        errdefer board.run_hook = null;
        self.board_speed = .{
            .time = &board.time,
            .paced = &self.run_policy.pacing,
            .clock = self.pace_clock.clock(),
        };
        sess.speed = self.board_speed.hook();
        errdefer sess.speed = null;
        self.active_job.store(plane.job != null, .release);
        self.thread = try std.Thread.spawn(.{}, workLoop, .{self});
        return self;
    }

    pub fn close(self: *Worker, board: *Board, sess: *session.api.Session) void {
        self.mutex.lockUncancelable(self.io);
        self.closing = true;
        self.work_cond.broadcast(self.io);
        self.rpc_cond.broadcast(self.io);
        self.mutex.unlock(self.io);
        if (self.thread) |thread| thread.join();
        sess.speed = null;
        board.run_hook = null;
        self.gpa.destroy(self);
    }

    /// Block at the next worker slice boundary; pairs with `release()`.
    pub fn acquire(self: *Worker) void {
        self.mutex.lockUncancelable(self.io);
        self.rpc_waiting += 1;
        while (self.worker_busy) {
            self.rpc_cond.waitUncancelable(self.io, &self.mutex);
        }
    }

    /// Resume the worker thread if a transport job is active.
    pub fn release(self: *Worker) void {
        self.rpc_waiting -= 1;
        const has_job = self.plane.job != null;
        self.active_job.store(has_job, .release);
        if (self.rpc_waiting == 0 and has_job and !self.closing) {
            self.work_cond.signal(self.io);
        }
        self.mutex.unlock(self.io);
    }

    pub fn isActive(self: *const Worker) bool {
        return self.active_job.load(.acquire);
    }

    pub fn slicesPumped(self: *Worker) u64 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.slices_pumped;
    }

    /// Return the current transport report plus any latched finish/error from the worker.
    /// Caller must hold `acquire()`.
    pub fn takePumped(self: *Worker) !transport_mod.Pumped {
        if (self.latched_error) |err| {
            self.latched_error = null;
            return err;
        }
        const fin = self.latched_finished;
        self.latched_finished = null;
        return .{ .report = self.plane.report(), .finished = fin, .drain = false };
    }

    fn workLoop(self: *Worker) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (!self.closing) {
            if (self.rpc_waiting > 0 or self.plane.job == null) {
                self.active_job.store(self.plane.job != null, .release);
                self.work_cond.waitUncancelable(self.io, &self.mutex);
                continue;
            }
            self.worker_busy = true;
            self.mutex.unlock(self.io);
            const now = self.wall.nowFn(self.wall.context);
            if (self.slice_hook) |h| h.tickFn(h.context);
            const outcome = self.plane.pump(self.wall, now + worker_slice_ns);
            if (self.slice_hook) |h| h.tickFn(h.context);
            self.mutex.lockUncancelable(self.io);
            self.worker_busy = false;
            self.recordOutcome(outcome);
            self.active_job.store(self.plane.job != null, .release);
            if (self.rpc_waiting > 0) self.rpc_cond.broadcast(self.io);
        }
    }

    fn recordOutcome(self: *Worker, outcome: anyerror!transport_mod.Pumped) void {
        if (outcome) |pumped| {
            self.slices_pumped += 1;
            if (pumped.finished) |fin| self.latched_finished = fin;
        } else |err| {
            self.latched_error = err;
            self.plane.cancel();
        }
    }
};

pub fn attach(served: *served_setup.Served) !void {
    if (served.worker != null) return;
    const plane = served.context.transport orelse return error.MissingTransport;
    const wall = served.context.wall orelse return error.MissingWall;
    const worker = try Worker.open(
        served.gpa,
        served.io,
        served.owner.board(),
        served.owner.session(),
        plane,
        wall,
    );
    worker.slice_hook = .{ .context = served, .tickFn = onWorkerSlice };
    served.worker = worker;
    served.context.worker = worker;
    served.context.transport_async = true;
}

pub fn detach(served: *served_setup.Served) void {
    const worker = served.worker orelse return;
    served.worker = null;
    served.context.worker = null;
    served.context.transport_async = false;
    worker.close(served.owner.board(), served.owner.session());
}

const proto = session_rpc;
const test_served = session_server;
const setup = served_setup;
const rpc = test_served.rpc_lib;

const Env = proto.Client.Env;
const caps = proto.capabilities | proto.transport_cap;
const spin_image = "tests/fixtures/profile/call_tree.elf";
const loop_image = "tests/fixtures/dfu/dfu_bootloader.elf";

const Wire = struct {
    gpa: std.mem.Allocator,
    pipes: [2][]u8,
    rx: [2][]u8,
    tx: []u8,
    loop: rpc.Loopback = undefined,
    client: proto.Client = undefined,
    host: test_served.Host = undefined,
    last_stop: ?proto.Stopped = null,
    stop_count: usize = 0,
    live_transport_count: usize = 0,
    session_stop_count: usize = 0,
    finished_transport: ?proto.TransportEvent = null,
    last_reached_ns: u64 = 0,

    fn init(gpa: std.mem.Allocator) !*Wire {
        const self = try gpa.create(Wire);
        self.* = .{
            .gpa = gpa,
            .pipes = undefined,
            .rx = undefined,
            .tx = try gpa.alloc(u8, Env.max_frame),
        };
        for (&self.pipes) |*pipe| {
            pipe.* = try gpa.alloc(u8, 4 * Env.max_frame);
        }
        for (&self.rx) |*rx| {
            rx.* = try gpa.alloc(u8, 4 * Env.max_frame);
        }
        self.loop = rpc.Loopback.init(self.pipes[0], self.pipes[1]);
        return self;
    }

    fn deinit(self: *Wire) void {
        for (self.pipes ++ self.rx) |buf| {
            self.gpa.free(buf);
        }
        self.gpa.free(self.tx);
        self.gpa.destroy(self);
    }

    fn open(self: *Wire, context: *test_served.Context) !void {
        self.client = try proto.Client.init(self.loop.a(), self.rx[0], caps);
        self.host = test_served.Host.init(self.loop.b(), self.rx[1], context);
        try self.client.greet(self.tx);
        try std.testing.expectEqual(rpc.Step.greeted, try self.host.poll(self.tx));
        const ready = (try self.client.poll(self.tx)).?;
        try std.testing.expectEqual(caps, ready.ready);
    }

    fn call(
        self: *Wire,
        comptime Args: type,
        comptime Reply: type,
        method: proto.Method,
        args: Args,
    ) !Reply {
        _ = try self.client.call(Args, @backingInt(method), args, 0, self.tx);
        return self.finish(Reply);
    }

    fn finish(self: *Wire, comptime Reply: type) !Reply {
        _ = try self.host.poll(self.tx);
        var reply_value: ?Reply = null;
        var refused = false;
        while (try self.client.poll(self.tx)) |incoming| {
            switch (incoming) {
                .response => |response| switch (response.result) {
                    .ok => |bytes| reply_value = try proto.decode(Reply, bytes),
                    .err => refused = true,
                },
                .event => |event| try self.record(event.topic, event.payload),
                .ready => return error.Unexpected,
            }
        }
        if (refused) return error.RpcRefused;
        return reply_value orelse error.NoResponse;
    }

    fn pumpEvents(self: *Wire) !void {
        _ = try self.host.poll(self.tx);
        while (try self.client.poll(self.tx)) |incoming| {
            switch (incoming) {
                .event => |event| try self.record(event.topic, event.payload),
                .response, .ready => return error.Unexpected,
            }
        }
    }

    fn record(self: *Wire, topic: u16, payload: []const u8) !void {
        const known: proto.Topic = @fromBackingInt(@intCast(topic));
        switch (known) {
            .stop => {
                self.last_stop = try proto.decode(proto.Stopped, payload);
                self.stop_count += 1;
            },
            .session => {
                const evt = try proto.decode(proto.SessionEvent, payload);
                if (evt.kind == .stopped) self.session_stop_count += 1;
            },
            .transport => {
                const evt = try proto.decode(proto.TransportEvent, payload);
                if (evt.reached_ns > self.last_reached_ns) self.last_reached_ns = evt.reached_ns;
                if (evt.finished != 0) {
                    self.finished_transport = evt;
                } else {
                    self.live_transport_count += 1;
                }
            },
            else => {},
        }
    }
};

fn findLoopPc(s: *setup.Served) !u32 {
    const sess = s.owner.session();
    var seen: [300]u32 = undefined;
    for (&seen) |*slot| {
        _ = try sess.run(.cpu0, .step);
        slot.* = (try sess.register(.cpu0, .pc)) & ~@as(u32, 1);
    }
    for (seen[0 .. seen.len - 1], 0..) |pc, idx| {
        for (seen[idx + 1 ..]) |later| {
            if (later == pc) return pc;
        }
    }
    return error.NoLoopFound;
}

fn onWorkerSlice(ctx: *anyopaque) void {
    const served: *served_setup.Served = @ptrCast(@alignCast(ctx));
    _ = served.console_tx.pumpInto(&served.owner.board().serial);
    if (served.context.session) |sess| served.context.ext.drain(sess);
}

test "worker pumps continuous forward play without Host.poll and brackets pauses cleanly" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const root = try temp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var s: setup.Served = undefined;
    try s.open(gpa, io, spin_image, null, .{ .root = root });
    defer s.deinit();
    try s.startWorker();

    const wire = try Wire.init(gpa);
    defer wire.deinit();
    try wire.open(&s.context);

    _ = try wire.call(proto.Subscription, proto.Ack, .subscribe, .{ .core = .cpu0, .topic = .stop });
    _ = try wire.call(proto.Subscription, proto.Ack, .subscribe, .{ .core = .cpu0, .topic = .session });
    _ = try wire.call(proto.Subscription, proto.Ack, .subscribe, .{ .core = .cpu0, .topic = .transport });
    const ack = try wire.call(proto.PlayArgs, proto.Ack, .play, .{ .dir = .fwd, .speed_milli = 0 });
    try std.testing.expectEqual(@as(u8, 1), ack.accepted);

    const worker = s.worker.?;
    var tries: usize = 0;
    while (worker.slicesPumped() < 2 and tries < 200) : (tries += 1) {
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    try std.testing.expect(worker.slicesPumped() >= 2);
    try std.testing.expect(worker.isActive() or wire.finished_transport != null);

    // Wait >35ms so the next Host.poll also crosses the live progress throttle.
    try io.sleep(.fromMilliseconds(40), .awake);
    const now_ns = try wire.call(proto.Now, proto.U64, .now, .{ .core = .cpu0 });
    try std.testing.expect(now_ns.value > 0);
    try std.testing.expect(wire.last_reached_ns > 0);
    try std.testing.expectEqual(@as(usize, 0), wire.session_stop_count);

    _ = try wire.call(proto.CoreOnly, proto.Ack, .pause, .{ .core = .cpu0 });
    try std.testing.expect(!worker.isActive());
    const pc = try wire.call(proto.ReadRegister, proto.U32, .read_register, .{
        .core = .cpu0,
        .register = .pc,
    });
    try std.testing.expect(pc.value != 0);
}

test "worker halts on breakpoint during play and emits stop and transport events" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const root = try temp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var s: setup.Served = undefined;
    try s.open(gpa, io, loop_image, null, .{ .root = root });
    defer s.deinit();
    const loop_pc = try findLoopPc(&s);
    try s.startWorker();

    const wire = try Wire.init(gpa);
    defer wire.deinit();
    try wire.open(&s.context);

    _ = try wire.call(proto.Subscription, proto.Ack, .subscribe, .{ .core = .cpu0, .topic = .stop });
    _ = try wire.call(proto.Subscription, proto.Ack, .subscribe, .{ .core = .cpu0, .topic = .session });
    _ = try wire.call(proto.Subscription, proto.Ack, .subscribe, .{ .core = .cpu0, .topic = .transport });
    _ = try wire.call(proto.Point, proto.U32, .set_breakpoint, .{ .core = .cpu0, .address = loop_pc });

    const ack = try wire.call(proto.PlayArgs, proto.Ack, .play, .{ .dir = .fwd, .speed_milli = 0 });
    try std.testing.expectEqual(@as(u8, 1), ack.accepted);

    var tries: usize = 0;
    while ((wire.finished_transport == null or wire.last_stop == null) and tries < 400) : (tries += 1) {
        try wire.pumpEvents();
        if (wire.finished_transport != null and wire.last_stop != null) break;
        try io.sleep(.fromMilliseconds(2), .awake);
    }

    const fin = wire.finished_transport orelse return error.MissingFinishedEvent;
    try std.testing.expectEqual(@as(u8, 1), fin.finished);
    try std.testing.expectEqual(proto.StopReason.breakpoint, fin.reason);
    try std.testing.expectEqual(loop_pc, fin.address);

    const stop = wire.last_stop orelse return error.MissingStopEvent;
    try std.testing.expectEqual(proto.StopReason.breakpoint, stop.reason);
    try std.testing.expectEqual(loop_pc, stop.address);
    try std.testing.expect(wire.session_stop_count >= 1);
    try std.testing.expect(!s.worker.?.isActive());
}
