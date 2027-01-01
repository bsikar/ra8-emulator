//! Thin DAP dispatcher. Only wire lifecycle, handles and breakpoint ownership live here.
const std = @import("std");

const errors = @import("errors.zig");
const inspection = @import("inspection.zig");
const output = @import("output.zig");
const p = @import("protocol.zig");
const Points = @import("points.zig").Points;
const reverse = @import("reverse.zig");
const session = @import("ra8_session");
const source_map = @import("source_map.zig");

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
    no_debug: bool = false,
    closed: bool = false,
    keep_alive: bool = false,
    inspect: inspection.Inspection = .{},
    points: Points = .{},
    out_stream: output.Stream = .{},
    smap: source_map.SourceMap = .{},
    stopped_after: ?reverse.Stop = null,
    /// Pending wire operation, not a copy of the stop machine's mode or target.
    pending: ?struct { core: session.api.Core, first: ?session.api.Run } = null,

    pub fn deinit(self: *Adapter) void {
        const live = if (self.target) |t| t.session else null;
        self.out_stream.detach(live);
        self.points.deinit(self.allocator, live);
        self.smap.deinit(self.allocator);
    }

    /// Reset per-client protocol state while keeping a preloaded attach target alive (RA8EMU-1709).
    pub fn resetForReconnect(self: *Adapter) void {
        const live = if (self.target) |t| t.session else null;
        self.out_stream.detach(live);
        self.points.clearAll(self.allocator, live);
        self.smap.deinit(self.allocator);
        if (self.target) |*t| {
            if (t.sources != null and t.sources.?.context == @as(*anyopaque, @ptrCast(&self.smap))) {
                t.sources = null;
            }
        }
        self.seq = 0;
        self.initialized = false;
        self.connected = false;
        self.configured = false;
        self.stop_on_entry = true;
        self.no_debug = false;
        self.closed = false;
        self.keep_alive = false;
        self.stopped_after = null;
        self.pending = null;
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
            try p.response(arena.allocator(), out, try self.nextSeq(), req, "{}", errors.describe(err));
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
        try self.postResponseEvents(command, out);
    }

    fn postResponseEvents(self: *Adapter, command: []const u8, out: *std.Io.Writer) !void {
        if (equal(command, "launch") or equal(command, "attach")) {
            try self.event(out, "initialized", @as(struct {}, .{}));
        }
        if (equal(command, "configurationDone")) {
            if (self.stop_on_entry and !self.no_debug) {
                try self.stopped(out, self.target.?.session.currentCore(), "entry");
            } else {
                try self.start(self.target.?.session.currentCore(), .cont);
            }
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
        if (equal(command, "disconnect")) return self.disconnect(args);
        if (!self.connected) return error.NotAttached;
        const target = self.target.?;
        if (try self.dispatchWhileRunning(target, command, args, out)) return;
        if (self.pending != null) return error.notStopped;
        if (equal(command, "configurationDone")) return self.configure();
        if (try self.queryStopped(target, command, args, out)) return;
        return self.execute(target, command, args, out);
    }

    /// Requests safe to handle both while stopped and between pump slices while running (RA8EMU-1708).
    fn dispatchWhileRunning(
        self: *Adapter,
        target: Target,
        command: []const u8,
        args: p.Value,
        out: *std.Io.Writer,
    ) !bool {
        if (equal(command, "pause")) {
            const core = try inspection.Inspection.thread(target, args);
            _ = try target.session.interrupt(core);
            self.pending = null;
            self.stopped_after = .{ .core = core, .reason = "pause" };
            return true;
        }
        if (equal(command, "threads")) {
            try inspection.writeThreads(target, out);
            return true;
        }
        if (equal(command, "setBreakpoints") or equal(command, "setInstructionBreakpoints")) {
            if (self.no_debug) {
                try out.writeAll("{\"breakpoints\":[]}");
                return true;
            }
            try self.points.replaceMappedImages(
                self.allocator,
                target.session,
                target.images,
                args,
                equal(command, "setInstructionBreakpoints"),
                out,
                self.inspect.lines_start_at_one,
                target.sources,
            );
            return true;
        }
        if (equal(command, "setExceptionBreakpoints")) {
            if ((try p.list(p.get(args, "filters"))).len != 0) return error.UnsupportedExceptionFilter;
            try out.writeAll("{\"breakpoints\":[]}");
            return true;
        }
        return false;
    }

    fn queryStopped(self: *Adapter, target: Target, command: []const u8, args: p.Value, out: *std.Io.Writer) !bool {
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

    fn disconnect(self: *Adapter, args: p.Value) !void {
        const term = try boolean(args, "terminateDebuggee", true);
        self.keep_alive = !term;
        if (self.target) |t| {
            _ = try t.session.interrupt(t.session.currentCore());
            self.out_stream.detach(t.session);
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
            try p.quote(out, .{
                .supportsConfigurationDoneRequest = true,
                .supportsInstructionBreakpoints = true,
                .supportsSteppingGranularity = true,
                .supportsConditionalBreakpoints = true,
                .supportsHitConditionalBreakpoints = true,
                .supportsLogPoints = true,
                .supportsStepBack = true,
                .supportsRestartRequest = true,
                .exceptionBreakpointFilters = @as([]const struct {}, &.{}),
            });
        } else {
            try p.quote(out, .{
                .supportsConfigurationDoneRequest = true,
                .supportsInstructionBreakpoints = true,
                .supportsSteppingGranularity = true,
                .supportsConditionalBreakpoints = true,
                .supportsHitConditionalBreakpoints = true,
                .supportsLogPoints = true,
                .exceptionBreakpointFilters = @as([]const struct {}, &.{}),
            });
        }
        self.initialized = true;
    }

    fn connect(self: *Adapter, args: p.Value, launch: bool) !void {
        if (self.connected) return error.InvalidState;
        const no_debug = try boolean(args, "noDebug", false);
        const stop = if (no_debug) false else try boolean(args, "stopOnEntry", true);
        const program = p.get(args, "program");
        if (launch and program != .null) {
            const opener = self.opener orelse return error.NoLoader;
            self.target = try opener.openFn(opener.context, try p.text(program));
        }
        try self.smap.parse(self.allocator, p.get(args, "sourceMap"));
        if (self.target) |*t| {
            if (t.sources == null) t.sources = self.smap.sources();
        }
        const target = self.target orelse return error.NoTarget;
        self.no_debug = no_debug;
        self.stop_on_entry = stop;
        self.out_stream.attach(target.session);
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

    /// One bounded Session slice. Flushes live ITM/UART output events on every slice.
    pub fn pump(self: *Adapter, out: *std.Io.Writer) !void {
        const job = self.pending orelse {
            if (self.connected) try self.flushOutput(out);
            return;
        };
        const live = self.target.?.session;
        try live.switchTo(job.core);
        const prior = live.live.budget;
        defer live.setRunBudget(job.core, prior) catch |err| {
            std.log.warn("dap: restore run budget failed: {s}", .{@errorName(err)});
        };
        errdefer self.pending = null;
        try live.setRunBudget(job.core, 20_000);
        const ended = if (job.first) |cmd| try live.run(job.core, cmd) else try live.continueRun(job.core);
        try self.flushOutput(out);
        self.pending.?.first = null;
        if (ended == .count or (ended == .core and ended.core == .count)) return;
        const core: session.api.Core = switch (live.live.ended_index) {
            0 => .cpu0,
            1 => .cpu1,
            else => job.core,
        };
        if (ended == .stop and ended.stop == .breakpoint) {
            var log_buf: [256]u8 = undefined;
            switch (self.points.evaluateStop(live, core, ended.stop.breakpoint, &log_buf)) {
                .skip => {
                    self.pending = .{ .core = job.core, .first = .cont };
                    return;
                },
                .log => |msg| {
                    try output.emitOutput(self.allocator, &self.seq, out, "console", msg);
                    self.pending = .{ .core = job.core, .first = .cont };
                    return;
                },
                .stop => {},
            }
        }
        self.pending = null;
        const reason = stopReason(self, core, ended);
        try self.stopped(out, core, reason);
    }

    fn flushOutput(self: *Adapter, out: *std.Io.Writer) !void {
        const target = self.target orelse return;
        try self.out_stream.flush(self.allocator, target.session, &self.seq, out);
    }

    fn stopped(self: *Adapter, out: *std.Io.Writer, core: session.api.Core, reason: []const u8) !void {
        const tid = @as(u32, @backingInt(core)) + 1;
        var fault_buf: [256]u8 = undefined;
        if (self.faultDetail(core, reason, &fault_buf)) |detail| {
            return self.event(out, "stopped", .{
                .reason = reason,
                .description = "Hardware fault",
                .text = detail,
                .threadId = tid,
                .allThreadsStopped = true,
            });
        }
        try self.event(out, "stopped", .{
            .reason = reason,
            .threadId = tid,
            .allThreadsStopped = true,
        });
    }

    fn faultDetail(self: *const Adapter, core: session.api.Core, reason: []const u8, buf: []u8) ?[]const u8 {
        if (!equal(reason, "exception")) return null;
        const target = self.target orelse return null;
        const view = target.session.view(core) catch return null;
        return errors.formatFault(buf, view);
    }

    fn nextSeq(self: *Adapter) !u32 {
        self.seq = try std.math.add(u32, self.seq, 1);
        return self.seq;
    }

    fn event(self: *Adapter, out: *std.Io.Writer, name: []const u8, body: anytype) !void {
        try p.event(self.allocator, out, try self.nextSeq(), name, body);
    }
};

fn stopReason(self: *const Adapter, core: session.api.Core, ended: anytype) []const u8 {
    return switch (ended) {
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
}

fn equal(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
fn boolean(args: p.Value, key: []const u8, fallback: bool) !bool {
    const value = p.get(args, key);
    return if (value == .null) fallback else if (value == .bool) value.bool else error.InvalidArguments;
}
