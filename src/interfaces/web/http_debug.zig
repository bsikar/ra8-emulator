//! Debugger, serial console, memory hex, MMIO peripheral browser, and GPIO
//! logic waveform HTTP route handlers for `ra8.web` (`RA8EMU-1731`,
//! `RA8EMU-1732`, `RA8EMU-1733`).
const std = @import("std");

const http = @import("http.zig");
const http_io = @import("http_io.zig");
const routes = @import("http_routes.zig");

pub const max_mem_read_len: u32 = 4096;
pub const max_mem_write_len: usize = 256;

fn parseCoreParam(gpa: std.mem.Allocator, query: []const u8) !http.ElfSlot {
    const raw = (try http.parseQueryParam(gpa, query, "core")) orelse return .cpu0;
    defer gpa.free(raw);
    return std.meta.stringToEnum(http.ElfSlot, raw) orelse error.InvalidCore;
}

fn parseCoreField(obj: std.json.ObjectMap) http.ElfSlot {
    const val = obj.get("core") orelse return .cpu0;
    if (val != .string) return .cpu0;
    return std.meta.stringToEnum(http.ElfSlot, val.string) orelse .cpu0;
}

fn parseU32Field(obj: std.json.ObjectMap, key: []const u8) ?u32 {
    const val = obj.get(key) orelse return null;
    return switch (val) {
        .integer => |n| if (n >= 0 and n <= std.math.maxInt(u32)) @intCast(n) else null,
        .string => |s| parseHexOrDecU32(s),
        else => null,
    };
}

fn parseHexOrDecU32(raw: []const u8) ?u32 {
    const s = std.mem.trim(u8, raw, " \t");
    if (s.len == 0) return null;
    if (std.mem.startsWith(u8, s, "0x") or std.mem.startsWith(u8, s, "0X")) {
        return std.fmt.parseInt(u32, s[2..], 16) catch null;
    }
    return std.fmt.parseInt(u32, s, 10) catch null;
}

pub fn serveDebugState(ctx: *const routes.ConnCtx) void {
    const core = parseCoreParam(ctx.gpa(), ctx.req.query) catch return ctx.fail400("invalid core");
    const body = ctx.server.session.debugStateJson(ctx.gpa(), core) catch |err| return ctx.failSession(err);
    defer ctx.gpa().free(body);
    http_io.sendJson(ctx.io(), ctx.stream, 200, "OK", "", body);
}

pub fn serveDebugDisasm(ctx: *const routes.ConnCtx) void {
    const core = parseCoreParam(ctx.gpa(), ctx.req.query) catch return ctx.fail400("invalid core");
    const addr_opt = http.parseOptionalU64Query(ctx.gpa(), ctx.req.query, "addr") catch {
        return ctx.fail400("invalid addr");
    };
    const count_u64 = (http.parseOptionalU64Query(ctx.gpa(), ctx.req.query, "count") catch {
        return ctx.fail400("invalid count");
    }) orelse 24;
    const addr: ?u32 = if (addr_opt) |a| blk: {
        if (a > std.math.maxInt(u32)) return ctx.fail400("addr out of range");
        break :blk @intCast(a);
    } else null;
    const count: u16 = @intCast(@min(@max(count_u64, 1), 64));
    const body = ctx.server.session.debugDisasmJson(ctx.gpa(), core, addr, count) catch |err| {
        return ctx.failSession(err);
    };
    defer ctx.gpa().free(body);
    http_io.sendJson(ctx.io(), ctx.stream, 200, "OK", "", body);
}

pub fn serveDebugStep(ctx: *routes.ConnCtx) void {
    if (!http.checkJsonContentType(ctx.req)) {
        return ctx.fail(415, "Unsupported Media Type", "expected application/json");
    }
    const raw = ctx.readBodyOrReply(routes.max_json_body_bytes, false) orelse return;
    defer ctx.gpa().free(raw);
    var core: http.ElfSlot = .cpu0;
    var count: u32 = 1;
    if (raw.len > 0) {
        var parsed = std.json.parseFromSlice(std.json.Value, ctx.gpa(), raw, .{}) catch {
            return ctx.fail400("invalid json");
        };
        defer parsed.deinit();
        if (parsed.value != .object) return ctx.fail400("expected json object");
        core = parseCoreField(parsed.value.object);
        if (parseU32Field(parsed.value.object, "count")) |n| count = @min(@max(n, 1), 1024);
    }
    const body = ctx.server.session.debugStepJson(ctx.gpa(), core, count) catch |err| return ctx.failSession(err);
    defer ctx.gpa().free(body);
    http_io.sendJson(ctx.io(), ctx.stream, 200, "OK", "", body);
}

pub fn serveDebugBreakpoint(ctx: *routes.ConnCtx) void {
    if (!http.checkJsonContentType(ctx.req)) {
        return ctx.fail(415, "Unsupported Media Type", "expected application/json");
    }
    const raw = ctx.readBodyOrReply(routes.max_json_body_bytes, true) orelse return;
    defer ctx.gpa().free(raw);
    var parsed = std.json.parseFromSlice(std.json.Value, ctx.gpa(), raw, .{}) catch {
        return ctx.fail400("invalid json");
    };
    defer parsed.deinit();
    if (parsed.value != .object) return ctx.fail400("expected json object");
    const act_v = parsed.value.object.get("action") orelse return ctx.fail400("missing action");
    if (act_v != .string) return ctx.fail400("invalid action");
    const core = parseCoreField(parsed.value.object);
    const addr_or_id = parseU32Field(parsed.value.object, "address") orelse
        parseU32Field(parsed.value.object, "id") orelse return ctx.fail400("missing address or id");
    const body = ctx.server.session.debugBreakpointJson(ctx.gpa(), core, act_v.string, addr_or_id) catch |err| {
        return ctx.failSession(err);
    };
    defer ctx.gpa().free(body);
    http_io.sendJson(ctx.io(), ctx.stream, 200, "OK", "", body);
}

pub fn serveDebugRewind(ctx: *routes.ConnCtx) void {
    if (!http.checkJsonContentType(ctx.req)) {
        return ctx.fail(415, "Unsupported Media Type", "expected application/json");
    }
    const raw = ctx.readBodyOrReply(routes.max_json_body_bytes, true) orelse return;
    defer ctx.gpa().free(raw);
    var parsed = std.json.parseFromSlice(std.json.Value, ctx.gpa(), raw, .{}) catch {
        return ctx.fail400("invalid json");
    };
    defer parsed.deinit();
    if (parsed.value != .object) return ctx.fail400("expected json object");
    const act_v = parsed.value.object.get("action") orelse return ctx.fail400("missing action");
    if (act_v != .string) return ctx.fail400("invalid action");
    const back = parseU32Field(parsed.value.object, "back") orelse 0;
    const body = ctx.server.session.debugRewindJson(ctx.gpa(), act_v.string, back) catch |err| {
        return ctx.failSession(err);
    };
    defer ctx.gpa().free(body);
    http_io.sendJson(ctx.io(), ctx.stream, 200, "OK", "", body);
}

pub fn serveDebugMemory(ctx: *const routes.ConnCtx) void {
    const core = parseCoreParam(ctx.gpa(), ctx.req.query) catch return ctx.fail400("invalid core");
    const addr_u64 = (http.parseOptionalU64Query(ctx.gpa(), ctx.req.query, "addr") catch {
        return ctx.fail400("invalid addr");
    }) orelse 0x2200_0000;
    if (addr_u64 > std.math.maxInt(u32)) return ctx.fail400("addr out of range");
    const len_u64 = (http.parseOptionalU64Query(ctx.gpa(), ctx.req.query, "len") catch {
        return ctx.fail400("invalid len");
    }) orelse 256;
    const len: u32 = @intCast(@min(@max(len_u64, 1), max_mem_read_len));
    const body = ctx.server.session.debugMemoryReadJson(ctx.gpa(), core, @intCast(addr_u64), len) catch |err| {
        return ctx.failSession(err);
    };
    defer ctx.gpa().free(body);
    http_io.sendJson(ctx.io(), ctx.stream, 200, "OK", "", body);
}

pub fn serveDebugMemoryWrite(ctx: *routes.ConnCtx) void {
    if (!http.checkJsonContentType(ctx.req)) {
        return ctx.fail(415, "Unsupported Media Type", "expected application/json");
    }
    const raw = ctx.readBodyOrReply(routes.max_json_body_bytes, true) orelse return;
    defer ctx.gpa().free(raw);
    var parsed = std.json.parseFromSlice(std.json.Value, ctx.gpa(), raw, .{}) catch {
        return ctx.fail400("invalid json");
    };
    defer parsed.deinit();
    if (parsed.value != .object) return ctx.fail400("expected json object");
    const core = parseCoreField(parsed.value.object);
    const addr = parseU32Field(parsed.value.object, "addr") orelse return ctx.fail400("missing addr");
    const hex_v = parsed.value.object.get("hex") orelse return ctx.fail400("missing hex");
    if (hex_v != .string) return ctx.fail400("invalid hex");
    var decoded: [max_mem_write_len]u8 = undefined;
    const bytes = decodeHexBytes(hex_v.string, &decoded) catch return ctx.fail400("invalid hex bytes");
    if (bytes.len == 0) return ctx.fail400("empty write");
    ctx.server.session.debugMemoryWrite(core, addr, bytes) catch |err| return ctx.failSession(err);
    http_io.sendJson(ctx.io(), ctx.stream, 200, "OK", "", "{\"ok\":true}");
}

fn decodeHexBytes(input: []const u8, out: []u8) error{InvalidHex}![]const u8 {
    var n: usize = 0;
    var hi: ?u4 = null;
    for (input) |c| {
        if (c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == ':' or c == '-') continue;
        const nib: u4 = switch (c) {
            '0'...'9' => @intCast(c - '0'),
            'a'...'f' => @intCast(c - 'a' + 10),
            'A'...'F' => @intCast(c - 'A' + 10),
            else => return error.InvalidHex,
        };
        if (hi) |h| {
            if (n >= out.len) return error.InvalidHex;
            out[n] = (@as(u8, h) << 4) | nib;
            n += 1;
            hi = null;
        } else {
            hi = nib;
        }
    }
    if (hi != null) return error.InvalidHex;
    return out[0..n];
}

pub fn serveDebugMmio(ctx: *const routes.ConnCtx) void {
    const block_opt = http.parseQueryParam(ctx.gpa(), ctx.req.query, "block") catch {
        return ctx.fail400("invalid block encoding");
    };
    defer if (block_opt) |b| ctx.gpa().free(b);
    const body = ctx.server.session.debugMmioJson(ctx.gpa(), block_opt orelse "") catch |err| {
        return ctx.failSession(err);
    };
    defer ctx.gpa().free(body);
    http_io.sendJson(ctx.io(), ctx.stream, 200, "OK", "", body);
}

pub fn serveDebugGpio(ctx: *const routes.ConnCtx) void {
    const since = (http.parseOptionalU64Query(ctx.gpa(), ctx.req.query, "since") catch {
        return ctx.fail400("invalid since");
    }) orelse 0;
    const body = ctx.server.session.debugGpioJson(ctx.gpa(), since) catch |err| return ctx.failSession(err);
    defer ctx.gpa().free(body);
    http_io.sendJson(ctx.io(), ctx.stream, 200, "OK", "", body);
}

pub fn serveSerial(ctx: *const routes.ConnCtx) void {
    const since = (http.parseOptionalU64Query(ctx.gpa(), ctx.req.query, "since") catch {
        return ctx.fail400("invalid since");
    }) orelse 0;
    const ch_opt = http.parseQueryParam(ctx.gpa(), ctx.req.query, "channel") catch {
        return ctx.fail400("invalid channel");
    };
    defer if (ch_opt) |c| ctx.gpa().free(c);
    const body = ctx.server.session.serialReadJson(ctx.gpa(), since, ch_opt orelse "all") catch |err| {
        return ctx.failSession(err);
    };
    defer ctx.gpa().free(body);
    http_io.sendJson(ctx.io(), ctx.stream, 200, "OK", "", body);
}

pub fn serveSerialTx(ctx: *routes.ConnCtx) void {
    if (!http.checkJsonContentType(ctx.req)) {
        return ctx.fail(415, "Unsupported Media Type", "expected application/json");
    }
    const raw = ctx.readBodyOrReply(routes.max_json_body_bytes, true) orelse return;
    defer ctx.gpa().free(raw);
    var parsed = std.json.parseFromSlice(std.json.Value, ctx.gpa(), raw, .{}) catch {
        return ctx.fail400("invalid json");
    };
    defer parsed.deinit();
    if (parsed.value != .object) return ctx.fail400("expected json object");
    const txt_v = parsed.value.object.get("text") orelse return ctx.fail400("missing text");
    if (txt_v != .string or txt_v.string.len > 4096) return ctx.fail400("invalid text");
    const is_rtt = blk: {
        const src_v = parsed.value.object.get("source") orelse parsed.value.object.get("target") orelse break :blk false;
        break :blk src_v == .string and std.mem.eql(u8, src_v.string, "rtt");
    };
    if (is_rtt) {
        const ch = parseU32Field(parsed.value.object, "channel") orelse 0;
        if (ch >= 16) return ctx.fail400("invalid rtt channel");
        ctx.server.session.rttTx(@intCast(ch), txt_v.string) catch |err| return ctx.failSession(err);
    } else {
        const ch = parseU32Field(parsed.value.object, "channel") orelse 8;
        if (ch > 9) return ctx.fail400("invalid sci channel");
        ctx.server.session.serialTx(@intCast(ch), txt_v.string) catch |err| return ctx.failSession(err);
    }
    http_io.sendJson(ctx.io(), ctx.stream, 200, "OK", "", "{\"ok\":true}");
}

test "decodeHexBytes decodes spaced hex strings cleanly" {
    var out: [8]u8 = undefined;
    const got = try decodeHexBytes("DE AD BE EF", &out);
    try std.testing.expectEqualSlices(u8, &.{ 0xDE, 0xAD, 0xBE, 0xEF }, got);
    try std.testing.expectError(error.InvalidHex, decodeHexBytes("ABC", &out));
}
