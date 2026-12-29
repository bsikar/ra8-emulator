//! Formatting helpers for DAP variables, registers, memory values, and threads.
const std = @import("std");

const p = @import("protocol.zig");
const session = @import("ra8_session");

pub fn formatMemoryValue(view: session.core_view.View, addr: u32, size: u32, buf: *[160]u8) []const u8 {
    if (size == 0) return "<unavailable>";
    if (size <= 4) return formatSmall(view, addr, size, buf);
    if (size == 8) return formatU64(view, addr, buf);
    return formatBlob(view, addr, size, buf);
}

fn formatSmall(view: session.core_view.View, addr: u32, size: u32, buf: *[160]u8) []const u8 {
    var raw: [4]u8 = @splat(0);
    view.read(addr, raw[0..size]) catch return "<unavailable>";
    const val = std.mem.readInt(u32, &raw, .little);
    return std.fmt.bufPrint(buf, "0x{X:0>8}", .{val}) catch "<unavailable>";
}

fn formatU64(view: session.core_view.View, addr: u32, buf: *[160]u8) []const u8 {
    var raw: [8]u8 = @splat(0);
    view.read(addr, &raw) catch return "<unavailable>";
    const val = std.mem.readInt(u64, &raw, .little);
    return std.fmt.bufPrint(buf, "0x{X:0>16}", .{val}) catch "<unavailable>";
}

fn formatBlob(view: session.core_view.View, addr: u32, size: u32, buf: *[160]u8) []const u8 {
    const show: usize = @min(size, 16);
    var raw: [16]u8 = undefined;
    view.read(addr, raw[0..show]) catch return "<unavailable>";
    var w: std.Io.Writer = .fixed(buf);
    w.print("[{d}B @ 0x{X:0>8}:", .{ size, addr }) catch return "<unavailable>";
    for (raw[0..show]) |b| {
        w.print(" {X:0>2}", .{b}) catch break;
    }
    if (size > show) w.writeAll(" ...") catch return w.buffered();
    w.writeByte(']') catch return w.buffered();
    return w.buffered();
}

pub fn writeRegVar(out: *std.Io.Writer, name: []const u8, value: u32) !void {
    var buf: [16]u8 = undefined;
    const shown = try std.fmt.bufPrint(&buf, "0x{X:0>8}", .{value});
    try p.quote(out, .{ .name = name, .type = "uint32", .value = shown, .variablesReference = @as(u32, 0) });
}

pub fn writeFormattedVar(
    out: *std.Io.Writer,
    name: []const u8,
    type_name: []const u8,
    shown: []const u8,
    addr: ?u32,
) !void {
    if (addr) |at| {
        var mem_buf: [16]u8 = undefined;
        const mem_ref = try std.fmt.bufPrint(&mem_buf, "0x{X:0>8}", .{at});
        return p.quote(out, .{
            .name = name,
            .type = type_name,
            .value = shown,
            .variablesReference = @as(u32, 0),
            .memoryReference = mem_ref,
        });
    }
    return p.quote(out, .{ .name = name, .type = type_name, .value = shown, .variablesReference = @as(u32, 0) });
}

pub fn writeThreads(live: *session.api.Session, out: *std.Io.Writer) !void {
    try out.writeAll("{\"threads\":[{\"id\":1,\"name\":");
    if (!live.machine_desc.hasSecond()) {
        const info = live.coreInfo(.cpu0) orelse return error.UnknownThread;
        var buf: [64]u8 = undefined;
        const name = try std.fmt.bufPrint(&buf, "CPU0 ({s})", .{info.name});
        try p.quote(out, name);
        return out.writeAll("}]}");
    }
    try p.quote(out, "CPU0");
    if (live.hasCore(.cpu1)) {
        try out.writeAll("},{\"id\":2,\"name\":\"CPU1\"}]}");
        return;
    }
    return out.writeAll("}]}");
}
