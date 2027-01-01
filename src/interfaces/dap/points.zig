//! Wire ownership of source/instruction breakpoints, CPU0/CPU1 lookup, and conditions (RA8EMU-1708).
const std = @import("std");

const eval = @import("point_eval.zig");
const inspection = @import("inspection.zig");
const p = @import("protocol.zig");
const session = @import("ra8_session");

pub const StopAction = union(enum) {
    stop,
    skip,
    log: []const u8,
};

pub const Points = struct {
    entries: std.ArrayList(Entry) = .empty,

    const Entry = struct {
        source: []u8,
        core: session.api.Core,
        id: session.api.BreakId,
        condition: ?[]u8 = null,
        hit_cond: ?eval.HitCond = null,
        hits: u32 = 0,
        log_message: ?[]u8 = null,

        fn freeOwned(self: Entry, allocator: std.mem.Allocator) void {
            allocator.free(self.source);
            if (self.condition) |c| allocator.free(c);
            if (self.log_message) |m| allocator.free(m);
        }
    };

    pub fn isInstruction(self: *const Points, core: session.api.Core, id: session.api.BreakId) bool {
        for (self.entries.items) |entry| {
            if (entry.core == core and entry.id == id) return entry.source.len == 0;
        }
        return false;
    }

    /// Evaluate hit count, condition, and logMessage when breakpoint `id` triggers.
    pub fn evaluateStop(
        self: *Points,
        live: *session.api.Session,
        core: session.api.Core,
        id: session.api.BreakId,
        log_buf: []u8,
    ) StopAction {
        for (self.entries.items) |*entry| {
            if (entry.core == core and entry.id == id) return evaluateEntry(entry, live, core, log_buf);
        }
        return .stop;
    }

    fn evaluateEntry(
        entry: *Entry,
        live: *session.api.Session,
        core: session.api.Core,
        log_buf: []u8,
    ) StopAction {
        entry.hits +|= 1;
        if (entry.hit_cond) |hc| {
            if (!hc.matches(entry.hits)) return .skip;
        }
        if (entry.condition) |cond| {
            if (!eval.evalCondition(live, core, cond)) return .skip;
        }
        if (entry.log_message) |tmpl| {
            return .{ .log = eval.formatLogMessage(live, core, tmpl, log_buf) };
        }
        return .stop;
    }

    pub fn deinit(self: *Points, allocator: std.mem.Allocator, live: ?*session.api.Session) void {
        for (self.entries.items) |entry| {
            if (live) |s| s.clearBreakpoint(entry.core, entry.id) catch |err| {
                std.log.warn("dap: clearBreakpoint failed: {s}", .{@errorName(err)});
            };
            entry.freeOwned(allocator);
        }
        self.entries.deinit(allocator);
    }

    pub fn clearAll(self: *Points, allocator: std.mem.Allocator, live: ?*session.api.Session) void {
        for (self.entries.items) |entry| {
            if (live) |s| s.clearBreakpoint(entry.core, entry.id) catch |err| {
                std.log.debug("dap: clearBreakpoint failed: {s}", .{@errorName(err)});
            };
            entry.freeOwned(allocator);
        }
        self.entries.clearRetainingCapacity();
    }

    pub fn replace(
        self: *Points,
        allocator: std.mem.Allocator,
        live: *session.api.Session,
        image: ?session.symbols.Image,
        args: p.Value,
        instructions: bool,
        out: *std.Io.Writer,
        lines_start_at_one: bool,
    ) !void {
        return self.replaceMapped(allocator, live, image, args, instructions, out, lines_start_at_one, null);
    }

    pub fn replaceMapped(
        self: *Points,
        allocator: std.mem.Allocator,
        live: *session.api.Session,
        image: ?session.symbols.Image,
        args: p.Value,
        instructions: bool,
        out: *std.Io.Writer,
        lines_start_at_one: bool,
        sources: ?inspection.Sources,
    ) !void {
        var images: [2]?session.symbols.Image = .{ null, null };
        images[@backingInt(live.currentCore())] = image;
        return self.replaceMappedImages(allocator, live, images, args, instructions, out, lines_start_at_one, sources);
    }

    pub fn replaceMappedImages(
        self: *Points,
        allocator: std.mem.Allocator,
        live: *session.api.Session,
        images: [2]?session.symbols.Image,
        args: p.Value,
        instructions: bool,
        out: *std.Io.Writer,
        lines_start_at_one: bool,
        sources: ?inspection.Sources,
    ) !void {
        const key = if (instructions) "" else try p.text(p.get(p.get(args, "source"), "path"));
        if (!instructions and key.len == 0) return error.InvalidArguments;
        const value = p.get(args, "breakpoints");
        const asked = if (value == .null) &.{} else try p.list(value);
        if (asked.len > session.breaks.table.limits.capacity) return error.TooManyBreakpoints;
        var path_buffer: [4096]u8 = undefined;
        const host_key = try resolveHostKey(key, instructions, asked.len != 0, sources, &path_buffer);
        try validateAsked(asked, instructions, lines_start_at_one);
        const core = live.currentCore();
        try self.clearMatching(allocator, live, core, key, !instructions);
        try out.writeAll("{\"breakpoints\":[");
        for (asked, 0..) |item, index| {
            if (index > 0) try out.writeByte(',');
            try self.installItem(
                allocator,
                live,
                images,
                core,
                key,
                host_key,
                item,
                instructions,
                lines_start_at_one,
                out,
            );
        }
        try out.writeAll("]}");
    }

    fn resolveHostKey(
        key: []const u8,
        instructions: bool,
        has_items: bool,
        sources: ?inspection.Sources,
        path_buffer: *[4096]u8,
    ) ![]const u8 {
        if (instructions or !has_items) return key;
        const access = sources orelse return key;
        const mapped = try access.pathFn(access.context, key, false, path_buffer);
        try access.check();
        return mapped;
    }

    fn validateAsked(asked: []const p.Value, instructions: bool, lines_start_at_one: bool) !void {
        for (asked) |item| {
            if (item != .object) return error.InvalidArguments;
            if (!instructions) {
                const line = try p.number(p.get(item, "line"));
                if (lines_start_at_one and line == 0) return error.InvalidArguments;
            }
        }
    }

    fn clearMatching(
        self: *Points,
        allocator: std.mem.Allocator,
        live: *session.api.Session,
        core: session.api.Core,
        key: []const u8,
        all_cores: bool,
    ) !void {
        var at: usize = 0;
        while (at < self.entries.items.len) {
            const entry = self.entries.items[at];
            const core_match = all_cores or entry.core == core;
            if (!core_match or !std.mem.eql(u8, entry.source, key)) {
                at += 1;
                continue;
            }
            live.clearBreakpoint(entry.core, entry.id) catch |err| if (err != error.NoSuchBreak) return err;
            entry.freeOwned(allocator);
            _ = self.entries.orderedRemove(at);
        }
    }

    fn installItem(
        self: *Points,
        allocator: std.mem.Allocator,
        live: *session.api.Session,
        images: [2]?session.symbols.Image,
        core: session.api.Core,
        key: []const u8,
        host_key: []const u8,
        item: p.Value,
        instructions: bool,
        lines_start_at_one: bool,
        out: *std.Io.Writer,
    ) !void {
        const meta = parseMeta(item) catch {
            return p.quote(out, .{ .verified = false, .message = "invalid breakpoint condition" });
        };
        const line = if (instructions) 0 else try p.number(p.get(item, "line"));
        const resolved = resolveLocation(live, images, core, host_key, item, instructions, line, lines_start_at_one);
        try self.install(allocator, live, resolved.core, key, resolved.address, line, meta, out);
    }

    const Meta = struct {
        condition: ?[]const u8 = null,
        hit_cond: ?eval.HitCond = null,
        log_message: ?[]const u8 = null,
    };

    fn parseMeta(item: p.Value) !Meta {
        var meta: Meta = .{};
        const cond_v = p.get(item, "condition");
        if (cond_v != .null) {
            const s = try p.text(cond_v);
            if (s.len > 0) {
                if (!eval.isValidCondition(s)) return error.InvalidArguments;
                meta.condition = s;
            }
        }
        const hit_v = p.get(item, "hitCondition");
        if (hit_v != .null) {
            const s = try p.text(hit_v);
            if (s.len > 0) meta.hit_cond = eval.HitCond.parse(s) orelse return error.InvalidArguments;
        }
        const log_v = p.get(item, "logMessage");
        if (log_v != .null) {
            const s = try p.text(log_v);
            if (s.len > 0) meta.log_message = s;
        }
        return meta;
    }

    fn resolveLocation(
        live: *session.api.Session,
        images: [2]?session.symbols.Image,
        core: session.api.Core,
        host_key: []const u8,
        item: p.Value,
        instructions: bool,
        line: u32,
        lines_start_at_one: bool,
    ) struct { core: session.api.Core, address: ?u32 } {
        if (instructions) return .{ .core = core, .address = instruction(item) catch null };
        const place: session.source.FileLine = .{ .file = host_key, .line = line +| @intFromBool(!lines_start_at_one) };
        if (session.source.breakAt(images[@backingInt(core)], place)) |at| {
            return .{ .core = core, .address = at };
        }
        const other: session.api.Core = if (core == .cpu0) .cpu1 else .cpu0;
        if (live.hasCore(other)) {
            if (session.source.breakAt(images[@backingInt(other)], place)) |at| {
                return .{ .core = other, .address = at };
            }
        }
        return .{ .core = core, .address = null };
    }

    fn install(
        self: *Points,
        allocator: std.mem.Allocator,
        live: *session.api.Session,
        core: session.api.Core,
        key: []const u8,
        address: ?u32,
        line: u32,
        meta: Meta,
        out: *std.Io.Writer,
    ) !void {
        const at = address orelse return p.quote(
            out,
            .{ .verified = false, .line = line, .message = "no code at this location" },
        );
        const owned = try allocator.dupe(u8, key);
        errdefer allocator.free(owned);
        const owned_cond = if (meta.condition) |c| try allocator.dupe(u8, c) else null;
        errdefer if (owned_cond) |c| allocator.free(c);
        const owned_log = if (meta.log_message) |m| try allocator.dupe(u8, m) else null;
        errdefer if (owned_log) |m| allocator.free(m);
        try self.entries.ensureUnusedCapacity(allocator, 1);
        const id = live.setBreakpoint(core, .{ .address = at }) catch |err| {
            allocator.free(owned);
            if (owned_cond) |c| allocator.free(c);
            if (owned_log) |m| allocator.free(m);
            return p.quote(out, .{ .verified = false, .line = line, .message = @errorName(err) });
        };
        self.entries.appendAssumeCapacity(.{
            .source = owned,
            .core = core,
            .id = id,
            .condition = owned_cond,
            .hit_cond = meta.hit_cond,
            .log_message = owned_log,
        });
        try p.quote(out, .{ .id = id, .verified = true, .line = line });
    }

    fn instruction(item: p.Value) !u32 {
        const ref = try p.text(p.get(item, "instructionReference"));
        const base = parseInstructionRef(ref) orelse return error.InvalidArguments;
        const offset = p.get(item, "offset");
        const delta: i64 = if (offset == .null)
            0
        else if (offset == .integer)
            offset.integer
        else
            return error.InvalidArguments;
        const at = try std.math.add(i64, base, delta);
        return std.math.cast(u32, at) orelse error.InvalidArguments;
    }
};

fn allDigits(text: []const u8, hex: bool) bool {
    for (text) |byte| {
        if (hex) {
            if (!std.ascii.isHex(byte)) return false;
        } else {
            if (!std.ascii.isDigit(byte)) return false;
        }
    }
    return text.len != 0;
}

fn parseInstructionRef(ref: []const u8) ?u32 {
    const hex = std.mem.startsWith(u8, ref, "0x") or std.mem.startsWith(u8, ref, "0X");
    const digits = if (hex) ref[2..] else ref;
    if (!allDigits(digits, hex)) return null;
    return std.fmt.parseInt(u32, digits, if (hex) 16 else 10) catch null;
}

fn testSession(machine: *session.stop_machine.Machine) session.api.Session {
    return .{ .live = .{ .core = undefined, .machine = machine, .budget = 0 } };
}

test "dap instruction breakpoints validate hex/decimal refs, offsets, conditions, and logpoints" {
    var machine: session.stop_machine.Machine = .{};
    var live = testSession(&machine);
    var pts: Points = .{};
    defer pts.deinit(std.testing.allocator, &live);

    const body =
        \\{"breakpoints":[
        \\  {"instructionReference":"0x22000000","offset":4},
        \\  {"instructionReference":"570425356","offset":-4},
        \\  {"instructionReference":"0x0","offset":-1},
        \\  {"instructionReference":"+0x22000000"},
        \\  {"instructionReference":"0x2200_0000"},
        \\  {"instructionReference":"0b1010"},
        \\  {"instructionReference":"0x22000010","condition":"r0 == 1","hitCondition":"2"},
        \\  {"instructionReference":"0x22000014","logMessage":"hit pc"}
        \\]}
    ;
    var parsed = try std.json.parseFromSlice(p.Value, std.testing.allocator, body, .{});
    defer parsed.deinit();
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    try pts.replace(std.testing.allocator, &live, null, parsed.value, true, &out.writer, true);
    try std.testing.expectEqual(@as(usize, 4), pts.entries.items.len);
    try std.testing.expect(pts.isInstruction(.cpu0, pts.entries.items[0].id));
    try std.testing.expect(machine.breaks.find(0x2200_0004) != null);
    try std.testing.expect(machine.breaks.find(0x2200_0008) != null);
    try std.testing.expect(machine.breaks.find(0x2200_0010) != null);
    try std.testing.expect(machine.breaks.find(0x2200_0014) != null);
    try std.testing.expectEqualStrings("r0 == 1", pts.entries.items[2].condition.?);
    try std.testing.expectEqualStrings("hit pc", pts.entries.items[3].log_message.?);

    var log_buf: [64]u8 = undefined;
    const act = pts.evaluateStop(&live, .cpu0, pts.entries.items[3].id, &log_buf);
    try std.testing.expectEqualStrings("hit pc\n", act.log);

    var empty = try std.json.parseFromSlice(p.Value, std.testing.allocator, "{\"breakpoints\":[]}", .{});
    defer empty.deinit();
    out.clearRetainingCapacity();
    try pts.replace(std.testing.allocator, &live, null, empty.value, true, &out.writer, true);
    try std.testing.expectEqual(@as(usize, 0), pts.entries.items.len);
    try std.testing.expectEqual(@as(usize, 0), machine.breaks.entries().len);
}

test "dap source breakpoints reject empty path without clobbering instruction points and enforce limits" {
    var machine: session.stop_machine.Machine = .{};
    var live = testSession(&machine);
    var pts: Points = .{};
    defer pts.deinit(std.testing.allocator, &live);

    var insn = try std.json.parseFromSlice(
        p.Value,
        std.testing.allocator,
        "{\"breakpoints\":[{\"instructionReference\":\"0x22000010\"}]}",
        .{},
    );
    defer insn.deinit();
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try pts.replace(std.testing.allocator, &live, null, insn.value, true, &out.writer, true);
    try std.testing.expectEqual(@as(usize, 1), pts.entries.items.len);

    var empty_src = try std.json.parseFromSlice(
        p.Value,
        std.testing.allocator,
        "{\"source\":{\"path\":\"\"},\"breakpoints\":[]}",
        .{},
    );
    defer empty_src.deinit();
    try std.testing.expectError(
        error.InvalidArguments,
        pts.replace(std.testing.allocator, &live, null, empty_src.value, false, &out.writer, true),
    );
    try std.testing.expectEqual(@as(usize, 1), pts.entries.items.len);
    try std.testing.expect(pts.isInstruction(.cpu0, pts.entries.items[0].id));

    var zero_line = try std.json.parseFromSlice(
        p.Value,
        std.testing.allocator,
        "{\"source\":{\"path\":\"main.zig\"},\"breakpoints\":[{\"line\":0}]}",
        .{},
    );
    defer zero_line.deinit();
    try std.testing.expectError(
        error.InvalidArguments,
        pts.replace(std.testing.allocator, &live, null, zero_line.value, false, &out.writer, true),
    );

    var over: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer over.deinit();
    try over.writer.writeAll("{\"source\":{\"path\":\"main.zig\"},\"breakpoints\":[");
    for (0..session.breaks.table.limits.capacity + 1) |i| {
        if (i > 0) try over.writer.writeByte(',');
        try over.writer.writeAll("{\"line\":1}");
    }
    try over.writer.writeAll("]}");
    var too_many = try std.json.parseFromSlice(p.Value, std.testing.allocator, over.written(), .{});
    defer too_many.deinit();
    try std.testing.expectError(
        error.TooManyBreakpoints,
        pts.replace(std.testing.allocator, &live, null, too_many.value, false, &out.writer, true),
    );
}
