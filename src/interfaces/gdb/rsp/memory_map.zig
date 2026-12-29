//! GDB `qXfer:memory-map:read::offset,length` responder built from `MemoryMap`.
const std = @import("std");

const machine_mod = @import("ra8_chip").core.machine;
const packet = @import("packet.zig");

const MemoryMap = machine_mod.memory.MemoryMap;
const Region = machine_mod.memory.Region;
pub const Error = packet.Error;
const copy = packet.copy;

const header = "<?xml version=\"1.0\"?>\n" ++
    "<!DOCTYPE memory-map PUBLIC \"+//IDN gnu.org//DTD GDB Memory Map V1.0//EN\" " ++
    "\"http://sourceware.org/gdb/gdb-memory-map.dtd\">\n" ++
    "<memory-map>\n";
const footer = "</memory-map>\n";

/// Answer `qXfer:memory-map:read:` (`args` is `:offset,length`).
pub fn read(map: *const MemoryMap, args: []const u8, out: []u8) Error![]const u8 {
    const window = parse(args) orelse return copy(out, "E00");
    if (out.len == 0) return error.NoSpace;
    var xml_buf: [4096]u8 = undefined;
    const doc = formatMap(map, &xml_buf) orelse return copy(out, "E00");
    return sliceWindow(doc, window, out);
}

fn formatMap(map: *const MemoryMap, buf: []u8) ?[]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    w.writeAll(header) catch return null;
    for (map.regions) |region| {
        writeRegion(&w, region) catch return null;
    }
    for (map.aliases) |alias| {
        writeAlias(&w, alias) catch return null;
    }
    for (map.mmio) |mmio| {
        writeMmio(&w, mmio) catch return null;
    }
    w.writeAll(footer) catch return null;
    return w.buffered();
}

fn writeRegion(w: *std.Io.Writer, region: Region) !void {
    if (region.size == 0) return;
    if (region.role == .flash) {
        return w.print(
            "<memory type=\"flash\" start=\"0x{x}\" length=\"0x{x}\">" ++
                "<property name=\"blocksize\">0x1000</property></memory>\n",
            .{ region.base, region.size },
        );
    }
    const kind = if (region.perms.write) "ram" else "rom";
    return w.print("<memory type=\"{s}\" start=\"0x{x}\" length=\"0x{x}\"/>\n", .{
        kind, region.base, region.size,
    });
}

fn writeAlias(w: *std.Io.Writer, alias: machine_mod.memory.Alias) !void {
    if (alias.size == 0) return;
    const kind = if (alias.perms.write) "ram" else "rom";
    return w.print("<memory type=\"{s}\" start=\"0x{x}\" length=\"0x{x}\"/>\n", .{
        kind, alias.view, alias.size,
    });
}

fn writeMmio(w: *std.Io.Writer, mmio: machine_mod.memory.MmioWindow) !void {
    if (mmio.size == 0) return;
    try w.print("<memory type=\"ram\" start=\"0x{x}\" length=\"0x{x}\"/>\n", .{
        mmio.base, mmio.size,
    });
    if (mmio.ns_alias) |ns| {
        try w.print("<memory type=\"ram\" start=\"0x{x}\" length=\"0x{x}\"/>\n", .{
            ns, mmio.size,
        });
    }
}

const Window = struct { offset: usize, length: usize };

fn parse(args: []const u8) ?Window {
    const colon = std.mem.indexOfScalar(u8, args, ':') orelse return null;
    if (colon != 0) return null;
    const numbers = args[1..];
    const comma = std.mem.indexOfScalar(u8, numbers, ',') orelse return null;
    const offset = std.fmt.parseInt(usize, numbers[0..comma], 16) catch return null;
    const length = std.fmt.parseInt(usize, numbers[comma + 1 ..], 16) catch return null;
    return .{ .offset = offset, .length = length };
}

fn sliceWindow(doc: []const u8, window: Window, out: []u8) Error![]const u8 {
    const from = @min(window.offset, doc.len);
    const max_chunk = @min(window.length, out.len - 1);
    const to = @min(doc.len, from +| max_chunk);
    out[0] = if (to < doc.len) 'm' else 'l';
    const chunk = doc[from..to];
    @memcpy(out[1 .. chunk.len + 1], chunk);
    return out[0 .. chunk.len + 1];
}

test "memory_map formats flash and ram regions and windows qXfer replies" {
    const map = machine_mod.catalog.ra8p1.memory;
    var out: [2048]u8 = undefined;
    const full = try read(map, ":0,800", &out);
    try std.testing.expectEqual(@as(u8, 'l'), full[0]);
    try std.testing.expect(std.mem.indexOf(u8, full, "<memory-map>") != null);
    try std.testing.expect(std.mem.indexOf(u8, full, "type=\"flash\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, full, "type=\"ram\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, full, "start=\"0x40000000\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, full, "start=\"0xe0000000\"") != null);

    var small: [33]u8 = undefined;
    const chunk = try read(map, ":0,20", &small);
    try std.testing.expectEqual(@as(u8, 'm'), chunk[0]);
    try std.testing.expectEqual(@as(usize, 33), chunk.len);
    try std.testing.expectEqualStrings("l", try read(map, ":ffff,20", &small));
    try std.testing.expectEqualStrings("E00", try read(map, "bad:0,20", &small));
}
