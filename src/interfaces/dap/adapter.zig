//! Thin DAP dispatcher. Only wire lifecycle, handles and breakpoint ownership live here.
const std = @import("std");

const inspection = @import("inspection.zig");
const p = @import("protocol.zig");
const Points = @import("points.zig").Points;
const reverse = @import("reverse.zig");
const session = @import("ra8_session");

pub const Target = inspection.Target;
pub const Open = struct {
    context: *anyopaque,
    openFn: *const fn (*anyopaque, []const u8) anyerror!Target,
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
    stopped_after: ?reverse.Stop = null,
    /// Pending wire operation, not a copy of the stop machine's mode or target.
    pending: ?struct { core: session.api.Core, first: ?session.api.Run } = null,

    pub fn deinit(self: *Adapter) void {
        self.points.deinit(self.allocator, if (self.target) |t| t.session else null);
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
        if (equal(command, "launch") or
            equal(command, "attach")) try self.event(out, "initialized", @as(struct {}, .{}));
        if (equal(command, "configurationDone")) {
            if (self.stop_on_entry) try self.stopped(
                out,
                self.target.?.session.currentCore(),
                "entry",
            ) else try self.start(self.target.?.session.currentCore(), .cont);
        }
        if (self.stopped_after) |stop| {
            self.stopped_after = null;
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
        return self.execute(target, command, args, out);
    }

    fn queryOrBreak(self: *Adapter, target: Target, command: []const u8, args: p.Value, out: *std.Io.Writer) !bool {
        if (equal(command, "setExceptionBreakpoints")) {
            if ((try p.list(p.get(args, "filters"))).len != 0) return error.UnsupportedExceptionFilter;
            try out.writeAll("{\"breakpoints\":[]}");
            return true;
        }
        if (equal(command, "threads")) {
            try writeThreads(target, out);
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
        return false;
    }

    fn disconnect(self: *Adapter) !void {
        if (self.target) |t| _ = try t.session.interrupt(t.session.currentCore());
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
        const run: session.api.Run = if (equal(command, "continue"))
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
        const granularity = p.get(args, "granularity");
        // Omission means statement stepping in DAP, which Session does not provide here.
        if (run != .cont and
            (granularity == .null or
                !equal(try p.text(granularity), "instruction"))) return error.UnsupportedGranularity;
        try self.start(core, run);
        if (run == .cont) try out.writeAll("{\"allThreadsContinued\":true}");
    }

    fn initialize(self: *Adapter, args: p.Value, out: *std.Io.Writer) !void {
        if (self.initialized) return error.InvalidState;
        const format = p.get(args, "pathFormat");
        if (format != .null and !equal(try p.text(format), "path")) return error.UnsupportedPathFormat;
        self.inspect.lines_start_at_one = try boolean(args, "linesStartAt1", true);
        self.inspect.columns_start_at_one = try boolean(args, "columnsStartAt1", true);
        if (reverse.supported(self.target)) {
            try p.quote(
                out,
                .{
                    .supportsConfigurationDoneRequest = true,
                    .supportsInstructionBreakpoints = true,
                    .supportsSteppingGranularity = true,
                    .supportsStepBack = true,
                    .supportsRestartRequest = true,
                    .exceptionBreakpointFilters = @as([]const struct {}, &.{}),
                },
            );
        } else {
            try p.quote(
                out,
                .{
                    .supportsConfigurationDoneRequest = true,
                    .supportsInstructionBreakpoints = true,
                    .supportsSteppingGranularity = true,
                    .exceptionBreakpointFilters = @as([]const struct {}, &.{}),
                },
            );
        }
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
        try self.inspect.invalidate();
        self.connected = true;
    }

    fn start(self: *Adapter, core: session.api.Core, run: session.api.Run) !void {
        const live = self.target.?.session;
        if (live.window_driver != null) return error.UnsupportedHistory;
        try live.switchTo(core);
        try self.inspect.invalidate();
        self.pending = .{ .core = core, .first = run };
    }

    /// One bounded Session slice. The host checks input between calls, including partial frames.
    pub fn pump(self: *Adapter, out: *std.Io.Writer) !void {
        const job = self.pending orelse return;
        const live = self.target.?.session;
        try live.switchTo(job.core);
        const prior = live.live.budget;
        defer live.setRunBudget(job.core, prior) catch |err| {
            std.log.warn("dap: restore run budget failed: {s}", .{@errorName(err)});
        };
        errdefer self.pending = null;
        try live.setRunBudget(job.core, 20_000);
        const ended = if (job.first) |cmd| try live.run(job.core, cmd) else try live.continueRun(job.core);
        self.pending.?.first = null;
        if (ended == .count or (ended == .core and ended.core == .count)) return;
        self.pending = null;
        const core: session.api.Core = switch (live.live.ended_index) {
            0 => .cpu0,
            1 => .cpu1,
            else => job.core,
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

fn writeThreads(target: Target, out: *std.Io.Writer) !void {
    try out.writeAll("{\"threads\":[{\"id\":1,\"name\":");
    if (!target.session.machine_desc.hasSecond()) {
        const info = target.session.coreInfo(.cpu0) orelse return error.UnknownThread;
        var buf: [64]u8 = undefined;
        const name = try std.fmt.bufPrint(&buf, "CPU0 ({s})", .{info.name});
        try p.quote(out, name);
        return out.writeAll("}]}");
    }
    try p.quote(out, "CPU0");
    if (target.session.hasCore(.cpu1)) {
        try out.writeAll("},{\"id\":2,\"name\":\"CPU1\"}]}");
        return;
    }
    return out.writeAll("}]}");
}

fn equal(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
fn boolean(args: p.Value, key: []const u8, fallback: bool) !bool {
    const value = p.get(args, key);
    return if (value == .null) fallback else if (value == .bool) value.bool else error.InvalidArguments;
}
