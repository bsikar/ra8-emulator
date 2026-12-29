//! Thin DAP dispatcher. Only wire lifecycle, handles and breakpoint ownership live here.
const std = @import("std");

const DataPoints = @import("data_points.zig").DataPoints;
const eval_ops = @import("eval_ops.zig");
const format = @import("format.zig");
const inspection = @import("inspection.zig");
const memory_ops = @import("memory_ops.zig");
const Output = @import("output.zig").Output;
const p = @import("protocol.zig");
const Points = @import("points.zig").Points;
const reverse = @import("reverse.zig");
const session = @import("ra8_session");
const stepping = @import("stepping.zig");

pub const Target = inspection.Target;
pub const Open = struct {
    context: *anyopaque,
    openFn: *const fn (*anyopaque, []const u8) anyerror!Target,
};

pub const Pending = struct {
    core: session.api.Core,
    first: ?session.api.Run,
    statement: ?stepping.StatementJob = null,
};

pub const Adapter = struct {
    allocator: std.mem.Allocator,
    target: ?Target = null,
    opener: ?Open = null,
    seq: u32 = 0,
    initialized: bool = false,
    connected: bool = false,
    configured: bool = false,
    stop_on_entry: bool = true,
    closed: bool = false,
    inspect: inspection.Inspection = .{},
    points: Points = .{},
    data_points: DataPoints = .{},
    output: Output = .{},
    stopped_after: ?reverse.Stop = null,
    /// Pending wire operation, not a copy of the stop machine's mode or target.
    pending: ?Pending = null,

    pub fn deinit(self: *Adapter) void {
        const live = if (self.target) |t| t.session else null;
        self.output.detach(live);
        self.data_points.deinit(self.allocator, live);
        self.points.deinit(self.allocator, live);
    }

    /// Write one response for every valid request. Request failures are protocol errors.
    pub fn request(self: *Adapter, bytes: []const u8, out: *std.Io.Writer) !void {
        var arena: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena.deinit();
        const parsed = try std.json.parseFromSlice(
            p.Value,
            arena.allocator(),
            bytes,
            .{ .allocate = .alloc_always, .max_value_len = 64 * 1024 },
        );
        const req = parsed.value;
        if (!std.mem.eql(u8, try p.text(p.get(req, "type")), "request")) return error.InvalidRequest;
        if (try p.number(p.get(req, "seq")) == 0) return error.InvalidRequest;
        const command = try p.text(p.get(req, "command"));
        const args = p.get(req, "arguments");
        var body: std.Io.Writer.Allocating = .init(arena.allocator());
        defer body.deinit();
        self.dispatch(command, args, &body.writer) catch |err| {
            try p.response(arena.allocator(), out, try self.nextSeq(), req, "{}", @errorName(err));
            return;
        };
        try p.response(
            arena.allocator(),
            out,
            try self.nextSeq(),
            req,
            if (body.written().len == 0) "{}" else body.written(),
            null,
        );
        try self.afterResponse(command, out);
    }

    fn afterResponse(self: *Adapter, command: []const u8, out: *std.Io.Writer) !void {
        if (equal(command, "launch") or equal(command, "attach")) {
            const rev = reverse.supported(self.target);
            try self.event(out, "capabilities", .{
                .capabilities = .{ .supportsStepBack = rev, .supportsRestartRequest = rev },
            });
            try self.event(out, "initialized", @as(struct {}, .{}));
        }
        if (equal(command, "configurationDone")) {
            const core = self.target.?.session.currentCore();
            if (self.stop_on_entry) {
                try self.stopped(out, core, "entry");
            } else {
                try self.start(core, .cont, null);
            }
        }
        if (self.stopped_after) |stop| {
            self.stopped_after = null;
            try self.flushOutput(out);
            try self.stopped(out, stop.core, stop.reason);
        }
        if (equal(command, "disconnect")) try self.event(out, "terminated", @as(struct {}, .{}));
    }

    fn dispatch(self: *Adapter, command: []const u8, args: p.Value, out: *std.Io.Writer) !void {
        if (equal(command, "initialize")) return self.initialize(args, out);
        if (!self.initialized or self.closed) return error.InvalidState;
        if (equal(command, "launch") or equal(command, "attach")) return self.connect(args, equal(command, "launch"));
        if (equal(command, "disconnect")) return self.disconnect();
        if (!self.connected) return error.NotAttached;
        const target = self.target.?;
        if (equal(command, "pause")) {
            const core = try inspection.Inspection.thread(target, args);
            _ = try target.session.interrupt(core);
            self.pending = null;
            self.stopped_after = .{ .core = core, .reason = "pause" };
            return;
        }
        if (self.pending != null) return error.notStopped;
        if (equal(command, "configurationDone")) return self.configure();
        if (try self.queryOrBreak(target, command, args, out)) return;
        if (try self.inspectOrMem(target, command, args, out)) return;
        return self.execute(target, command, args, out);
    }

    fn queryOrBreak(self: *Adapter, target: Target, command: []const u8, args: p.Value, out: *std.Io.Writer) !bool {
        if (equal(command, "setExceptionBreakpoints")) {
            if ((try p.list(p.get(args, "filters"))).len != 0) return error.UnsupportedExceptionFilter;
            try out.writeAll("{\"breakpoints\":[]}");
            return true;
        }
        if (equal(command, "threads")) {
            try format.writeThreads(target.session, out);
            return true;
        }
        if (equal(command, "setBreakpoints") or equal(command, "setInstructionBreakpoints")) {
            try self.points.replaceMapped(
                self.allocator,
                target.session,
                target.images[@backingInt(target.session.currentCore())],
                args,
                equal(command, "setInstructionBreakpoints"),
                out,
                self.inspect.lines_start_at_one,
                target.sources,
            );
            return true;
        }
        if (equal(command, "dataBreakpointInfo")) {
            try DataPoints.info(target, &self.inspect, args, out);
            return true;
        }
        if (equal(command, "setDataBreakpoints")) {
            try self.data_points.replace(self.allocator, target, args, out);
            return true;
        }
        return false;
    }

    fn inspectOrMem(self: *Adapter, target: Target, command: []const u8, args: p.Value, out: *std.Io.Writer) !bool {
        if (equal(command, "stackTrace")) {
            try self.inspect.stackTrace(target, args, out);
            return true;
        }
        if (equal(command, "scopes")) {
            try self.inspect.scopes(target, args, out);
            return true;
        }
        if (equal(command, "variables")) {
            try self.inspect.variables(target, args, out);
            return true;
        }
        if (equal(command, "setVariable")) {
            try eval_ops.setVariable(target, &self.inspect, args, out);
            return true;
        }
        if (equal(command, "evaluate")) {
            try eval_ops.evaluate(target, &self.inspect, args, out);
            return true;
        }
        if (equal(command, "disassemble")) {
            try memory_ops.disassemble(target, &self.inspect, args, out);
            return true;
        }
        if (equal(command, "readMemory")) {
            try memory_ops.readMemory(target, args, out);
            return true;
        }
        if (equal(command, "writeMemory")) {
            try memory_ops.writeMemory(target, args, out);
            return true;
        }
        return false;
    }

    fn disconnect(self: *Adapter) !void {
        if (self.target) |t| {
            _ = try t.session.interrupt(t.session.currentCore());
            self.output.detach(t.session);
        }
        self.pending = null;
        self.closed = true;
    }

    fn configure(self: *Adapter) !void {
        if (self.configured) return error.InvalidState;
        self.configured = true;
    }

    fn execute(self: *Adapter, target: Target, command: []const u8, args: p.Value, out: *std.Io.Writer) !void {
        if (reverse.handles(command)) {
            self.stopped_after = try reverse.run(target, &self.inspect, &self.points, self.configured, command, args);
            return;
        }
        const run_cmd: session.api.Run = if (equal(command, "continue"))
            .cont
        else if (equal(command, "stepIn"))
            .step
        else if (equal(command, "next"))
            .next
        else if (equal(command, "stepOut"))
            .finish
        else
            return error.UnsupportedRequest;
        if (!self.configured) return error.NotConfigured;
        const core = try inspection.Inspection.thread(target, args);
        var stmt_job: ?stepping.StatementJob = null;
        if (run_cmd != .cont) {
            const gran = try stepping.Granularity.parse(args);
            if (gran == .statement and (run_cmd == .step or run_cmd == .next)) {
                const pc = try target.session.register(core, .pc);
                if (stepping.Origin.at(target.images[@backingInt(core)], pc)) |origin| {
                    stmt_job = .{ .cmd = run_cmd, .origin = origin };
                }
            }
        }
        try self.start(core, run_cmd, stmt_job);
        if (run_cmd == .cont) try out.writeAll("{\"allThreadsContinued\":true}");
    }

    fn initialize(self: *Adapter, args: p.Value, out: *std.Io.Writer) !void {
        if (self.initialized) return error.InvalidState;
        const path_format = p.get(args, "pathFormat");
        if (path_format != .null and !equal(try p.text(path_format), "path")) return error.UnsupportedPathFormat;
        self.inspect.lines_start_at_one = try boolean(args, "linesStartAt1", true);
        self.inspect.columns_start_at_one = try boolean(args, "columnsStartAt1", true);
        const rev = reverse.supported(self.target);
        try p.quote(out, .{
            .supportsConfigurationDoneRequest = true,
            .supportsInstructionBreakpoints = true,
            .supportsSteppingGranularity = true,
            .supportsDisassembleRequest = true,
            .supportsEvaluateForHovers = true,
            .supportsReadMemoryRequest = true,
            .supportsWriteMemoryRequest = true,
            .supportsDataBreakpoints = true,
            .supportsSetVariable = true,
            .supportsStepBack = if (rev) true else null,
            .supportsRestartRequest = if (rev) true else null,
            .exceptionBreakpointFilters = @as([]const struct {}, &.{}),
        });
        self.initialized = true;
    }

    fn connect(self: *Adapter, args: p.Value, launch: bool) !void {
        if (self.connected) return error.InvalidState;
        if (try boolean(args, "noDebug", false)) return error.UnsupportedRequest;
        const stop = try boolean(args, "stopOnEntry", true);
        const program = p.get(args, "program");
        if (launch and program != .null) {
            const opener = self.opener orelse return error.NoLoader;
            self.target = try opener.openFn(opener.context, try p.text(program));
        }
        const target = self.target orelse return error.NoTarget;
        self.stop_on_entry = stop;
        _ = try target.session.interrupt(target.session.currentCore());
        self.output.attach(target.session);
        try self.inspect.invalidate();
        self.connected = true;
    }

    fn start(self: *Adapter, core: session.api.Core, run: session.api.Run, stmt: ?stepping.StatementJob) !void {
        const live = self.target.?.session;
        if (live.window_driver != null) return error.UnsupportedHistory;
        try live.switchTo(core);
        try self.inspect.invalidate();
        self.pending = .{ .core = core, .first = run, .statement = stmt };
    }

    /// One bounded Session slice. The host checks input between calls, including partial frames.
    pub fn pump(self: *Adapter, out: *std.Io.Writer) !void {
        if (self.target) |_| try self.flushOutput(out);
        const job = self.pending orelse return;
        const live = self.target.?.session;
        try live.switchTo(job.core);
        const prior = live.live.budget;
        defer live.setRunBudget(job.core, prior) catch |err| {
            std.log.warn("dap: restore run budget failed: {s}", .{@errorName(err)});
        };
        errdefer self.pending = null;
        try live.setRunBudget(job.core, 20_000);
        const ended = try self.stepPending(live, job.core);
        try self.flushOutput(out);
        const stop_ended = ended orelse return;
        self.pending = null;
        try self.emitEnded(live, job.core, stop_ended, out);
    }

    fn stepPending(self: *Adapter, live: *session.api.Session, core: session.api.Core) !?session.api.Ended {
        var turns: u32 = 0;
        while (turns < stepping.StatementJob.per_pump) : (turns += 1) {
            const job = &(self.pending.?);
            const ended = if (job.first) |cmd| try live.run(core, cmd) else try live.continueRun(core);
            job.first = null;
            if (ended == .count or (ended == .core and ended.core == .count)) return null;
            if (ended != .stop or ended.stop != .stepped) return ended;
            const stmt = &(job.statement orelse return ended);
            stmt.steps += 1;
            const pc = try live.register(core, .pc);
            const image = self.target.?.images[@backingInt(core)];
            if (stmt.steps >= stmt.max_steps or !stmt.origin.sameStatement(image, pc)) return ended;
            job.first = stmt.cmd;
        }
        return null;
    }

    fn emitEnded(
        self: *Adapter,
        live: *session.api.Session,
        fallback_core: session.api.Core,
        ended: session.api.Ended,
        out: *std.Io.Writer,
    ) !void {
        const core: session.api.Core = switch (live.live.ended_index) {
            0 => .cpu0,
            1 => .cpu1,
            else => fallback_core,
        };
        const reason: []const u8 = switch (ended) {
            .stop => |stop| switch (stop) {
                .stepped => "step",
                .breakpoint => |id| if (self.points.isInstruction(core, id)) "instruction breakpoint" else "breakpoint",
                .unit_break => "breakpoint",
                .watchpoint, .unit_watch => "data breakpoint",
                .halt_requested => "pause",
                else => "exception",
            },
            else => "exception",
        };
        try self.stopped(out, core, reason);
    }

    fn flushOutput(self: *Adapter, out: *std.Io.Writer) !void {
        const target = self.target orelse return;
        try self.output.flush(self.allocator, target.session, &self.seq, out);
    }

    fn stopped(self: *Adapter, out: *std.Io.Writer, core: session.api.Core, reason: []const u8) !void {
        try self.event(
            out,
            "stopped",
            .{
                .reason = reason,
                .threadId = @as(u32, @backingInt(core)) + 1,
                .allThreadsStopped = true,
            },
        );
    }

    fn nextSeq(self: *Adapter) !u32 {
        self.seq = try std.math.add(u32, self.seq, 1);
        return self.seq;
    }

    fn event(self: *Adapter, out: *std.Io.Writer, name: []const u8, body: anytype) !void {
        try p.event(self.allocator, out, try self.nextSeq(), name, body);
    }
};

fn equal(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn boolean(args: p.Value, key: []const u8, fallback: bool) !bool {
    const value = p.get(args, key);
    return if (value == .null) fallback else if (value == .bool) value.bool else error.InvalidArguments;
}
