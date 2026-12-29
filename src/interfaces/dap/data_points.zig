//! DAP `dataBreakpointInfo` and `setDataBreakpoints` backed by Session watchpoints.
const std = @import("std");

const inspection = @import("inspection.zig");
const memory_ops = @import("memory_ops.zig");
const p = @import("protocol.zig");
const session = @import("ra8_session");

pub const DataPoints = struct {
    entries: std.ArrayList(Entry) = .empty,

    const Entry = struct {
        core: session.api.Core,
        id: session.api.WatchId,
    };

    pub fn deinit(self: *DataPoints, allocator: std.mem.Allocator, live: ?*session.api.Session) void {
        for (self.entries.items) |entry| {
            if (live) |s| s.clearWatchpoint(entry.core, entry.id) catch |err| {
                std.log.warn("dap: clearWatchpoint failed: {s}", .{@errorName(err)});
            };
        }
        self.entries.deinit(allocator);
    }

    pub fn info(
        target: inspection.Target,
        inspect: *inspection.Inspection,
        args: p.Value,
        out: *std.Io.Writer,
    ) !void {
        const name = std.mem.trim(u8, try p.text(p.get(args, "name")), " \t");
        if (name.len == 0) return writeUnavailable(out, "empty target");
        const resolved = resolveTarget(target, inspect, args, name) orelse
            return writeUnavailable(out, "target has no memory address");
        var id_buf: [32]u8 = undefined;
        const data_id = try std.fmt.bufPrint(&id_buf, "0x{X:0>8}:{d}", .{ resolved.addr, resolved.size });
        try out.writeAll("{\"dataId\":");
        try p.quote(out, data_id);
        try out.writeAll(",\"description\":");
        try p.quote(out, name);
        try out.writeAll(",\"accessTypes\":[\"read\",\"write\",\"readWrite\"],\"canPersist\":true}");
    }

    pub fn replace(
        self: *DataPoints,
        allocator: std.mem.Allocator,
        target: inspection.Target,
        args: p.Value,
        out: *std.Io.Writer,
    ) !void {
        const asked = try p.list(p.get(args, "breakpoints"));
        const live = target.session;
        for (self.entries.items) |entry| {
            live.clearWatchpoint(entry.core, entry.id) catch |err| {
                if (err != error.NoSuchWatch) return err;
            };
        }
        self.entries.clearRetainingCapacity();
        const core = live.currentCore();
        try out.writeAll("{\"breakpoints\":[");
        for (asked, 0..) |item, idx| {
            if (idx > 0) try out.writeByte(',');
            try self.installOne(allocator, live, core, item, out);
        }
        try out.writeAll("]}");
    }

    fn installOne(
        self: *DataPoints,
        allocator: std.mem.Allocator,
        live: *session.api.Session,
        core: session.api.Core,
        item: p.Value,
        out: *std.Io.Writer,
    ) !void {
        const data_id = p.text(p.get(item, "dataId")) catch {
            return p.quote(out, .{ .verified = false, .message = "missing dataId" });
        };
        const spec = parseDataId(data_id) orelse {
            return p.quote(out, .{ .verified = false, .message = "invalid dataId" });
        };
        const kind = parseAccess(p.get(item, "accessType")) orelse {
            return p.quote(out, .{ .verified = false, .message = "invalid accessType" });
        };
        const span = session.watch.table.Watch.span(spec.addr, spec.size, kind) catch {
            return p.quote(out, .{ .verified = false, .message = "invalid watch range" });
        };
        try self.entries.ensureUnusedCapacity(allocator, 1);
        const id = live.setWatchpoint(core, span) catch |err| {
            return p.quote(out, .{ .verified = false, .message = @errorName(err) });
        };
        self.entries.appendAssumeCapacity(.{ .core = core, .id = id });
        try p.quote(out, .{ .id = id, .verified = true });
    }
};

const Resolved = struct { addr: u32, size: u32 };

fn resolveTarget(
    target: inspection.Target,
    inspect: *inspection.Inspection,
    args: p.Value,
    name: []const u8,
) ?Resolved {
    const raw = if (name[0] == '*') name[1..] else name;
    if (parseDataId(raw)) |parsed| return parsed;
    const frame = resolveOptionalFrame(target, inspect, args);
    const image = target.images[@backingInt(frame.core)] orelse return null;
    if (inspect.resolveLocal(target, frame.core, image, frame.index, name)) |found| {
        if (found.address) |addr| return .{ .addr = addr, .size = if (found.size > 0) found.size else 4 };
    }
    return resolveGlobalAddr(image, name);
}

fn findDwarfGlobal(image: session.symbols.Image, name: []const u8) ?Resolved {
    const sections = session.dwarf.locals.ofImage(image);
    if (!session.dwarf.vars.hasDebugInfo(sections)) return null;
    const g = (session.dwarf.vars.findGlobal(sections, name) catch null) orelse return null;
    if (g.location != .address) return null;
    return .{ .addr = g.location.address, .size = if (g.type_info.size > 0) g.type_info.size else 4 };
}

fn resolveGlobalAddr(image: session.symbols.Image, name: []const u8) ?Resolved {
    if (findDwarfGlobal(image, name)) |res| return res;
    const sym = session.symbols.symbolOf(image, name) orelse return null;
    return .{ .addr = sym.value, .size = if (sym.size > 0) sym.size else 4 };
}

fn resolveOptionalFrame(
    target: inspection.Target,
    inspect: *inspection.Inspection,
    args: p.Value,
) inspection.Inspection.Frame {
    if (decodeArgFrame(target, inspect, p.get(args, "variablesReference"), true)) |f| return f;
    if (decodeArgFrame(target, inspect, p.get(args, "frameId"), false)) |f| return f;
    return .{ .core = target.session.currentCore(), .index = 0 };
}

fn decodeArgFrame(
    target: inspection.Target,
    inspect: *inspection.Inspection,
    val: p.Value,
    halve: bool,
) ?inspection.Inspection.Frame {
    if (val == .null) return null;
    const num = p.number(val) catch return null;
    return inspect.decode(target, if (halve) num / 2 else num) catch null;
}

fn parseDataId(text: []const u8) ?Resolved {
    if (std.mem.indexOfScalar(u8, text, ':')) |colon| {
        const addr = memory_ops.parseAddress(text[0..colon]) orelse return null;
        const size = std.fmt.parseInt(u32, text[colon + 1 ..], 10) catch return null;
        if (size == 0) return null;
        return .{ .addr = addr, .size = size };
    }
    const addr = memory_ops.parseAddress(text) orelse return null;
    return .{ .addr = addr, .size = 4 };
}

fn parseAccess(value: p.Value) ?session.watch.table.Kind {
    if (value == .null) return .access;
    const text = p.text(value) catch return null;
    if (std.mem.eql(u8, text, "read")) return .read;
    if (std.mem.eql(u8, text, "write")) return .write;
    if (std.mem.eql(u8, text, "readWrite")) return .access;
    return null;
}

fn writeUnavailable(out: *std.Io.Writer, reason: []const u8) !void {
    try out.writeAll("{\"dataId\":null,\"description\":");
    try p.quote(out, reason);
    try out.writeByte('}');
}

test "parseDataId handles address and address:size forms" {
    try std.testing.expectEqual(@as(?Resolved, .{ .addr = 0x2200_0040, .size = 4 }), parseDataId("0x22000040"));
    try std.testing.expectEqual(@as(?Resolved, .{ .addr = 0x2200_0040, .size = 8 }), parseDataId("0x22000040:8"));
    try std.testing.expectEqual(@as(?Resolved, null), parseDataId("0x22000040:0"));
    try std.testing.expectEqual(@as(?Resolved, null), parseDataId("not_an_addr"));
}
