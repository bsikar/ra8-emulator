//! DAP `disassemble`, `readMemory`, and `writeMemory` handlers.
const std = @import("std");

const inspection = @import("inspection.zig");
const p = @import("protocol.zig");
const session = @import("ra8_session");

pub const max_memory_bytes: usize = 4096;

pub fn parseAddress(ref: []const u8) ?u32 {
    const trimmed = std.mem.trim(u8, ref, " \t");
    const hex = std.mem.startsWith(u8, trimmed, "0x") or std.mem.startsWith(u8, trimmed, "0X");
    const digits = if (hex) trimmed[2..] else trimmed;
    if (digits.len == 0) return null;
    for (digits) |ch| {
        if (hex and !std.ascii.isHex(ch)) return null;
        if (!hex and !std.ascii.isDigit(ch)) return null;
    }
    return std.fmt.parseInt(u32, digits, if (hex) 16 else 10) catch null;
}

fn optionalSigned(args: p.Value, key: []const u8) !i64 {
    const val = p.get(args, key);
    if (val == .null) return 0;
    if (val != .integer) return error.InvalidArguments;
    return val.integer;
}

fn resolveAddress(args: p.Value) !u32 {
    const ref = try p.text(p.get(args, "memoryReference"));
    const base = parseAddress(ref) orelse return error.InvalidArguments;
    const off = try optionalSigned(args, "offset");
    const sum = try std.math.add(i64, base, off);
    return std.math.cast(u32, sum) orelse error.InvalidArguments;
}

pub fn disassemble(
    target: inspection.Target,
    inspect: *inspection.Inspection,
    args: p.Value,
    out: *std.Io.Writer,
) !void {
    const base = try resolveAddress(args);
    const insn_off = try optionalSigned(args, "instructionOffset");
    const asked = try p.number(p.get(args, "instructionCount"));
    const count: usize = @min(asked, session.disasm.max_rows);
    const core = target.session.currentCore();
    const view = try target.session.view(core);
    const image = target.images[@backingInt(core)];
    var addr = base & ~@as(u32, 1);
    if (insn_off < 0) {
        const back: u64 = @min(@as(u64, @intCast(-insn_off)) * 2, addr);
        addr -= @intCast(back);
    } else if (insn_off > 0) {
        var skip: i64 = 0;
        while (skip < insn_off) : (skip += 1) {
            const r = session.disasm.read(view, image, addr);
            addr = addr +% r.size;
        }
    }
    try out.writeAll("{\"instructions\":[");
    for (0..count) |i| {
        if (i > 0) try out.writeByte(',');
        const row = session.disasm.read(view, image, addr);
        try writeInstruction(target.sources, image, inspect.lines_start_at_one, row, out);
        addr = addr +% row.size;
    }
    try out.writeAll("]}");
}

fn writeInstruction(
    sources: ?inspection.Sources,
    image: ?session.symbols.Image,
    lines_start_at_one: bool,
    row: session.disasm.Row,
    out: *std.Io.Writer,
) !void {
    var bytes_hex: [12]u8 = undefined;
    var hw: std.Io.Writer = .fixed(&bytes_hex);
    for (row.bytes[0..row.size], 0..) |b, idx| {
        if (idx > 0) try hw.writeByte(' ');
        try hw.print("{X:0>2}", .{b});
    }
    try out.print("{{\"address\":\"0x{X:0>8}\",\"instructionBytes\":\"{s}\",\"instruction\":", .{
        row.address,
        hw.buffered(),
    });
    try p.quote(out, row.text.slice());
    if (row.function.len > 0) {
        try out.writeAll(",\"symbol\":");
        try p.quote(out, row.function);
    }
    if (image) |loaded| {
        if (session.dwarf.line.lookup(session.source.of(loaded), row.address) catch null) |place| {
            const line = place.line -| @intFromBool(!lines_start_at_one);
            try out.print(",\"line\":{d}", .{line});
            try writeLocation(sources, place.file, out);
        }
    }
    try out.writeByte('}');
}

fn writeLocation(sources_opt: ?inspection.Sources, file: session.dwarf.line.File, out: *std.Io.Writer) !void {
    var path: [4096]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&path);
    try session.source.qualifiedPath(&writer, file);
    var mapped: [4096]u8 = undefined;
    const visible = if (sources_opt) |sources|
        sources.pathFn(sources.context, writer.buffered(), true, &mapped) catch writer.buffered()
    else
        writer.buffered();
    try out.writeAll(",\"location\":");
    try p.quote(out, .{ .name = std.fs.path.basename(file.name), .path = visible });
}

fn readBytes(target: inspection.Target, core: session.api.Core, addr: u32, buf: []u8) usize {
    if (buf.len == 0) return 0;
    const whole = blk: {
        target.session.read(core, addr, buf) catch break :blk false;
        break :blk true;
    };
    if (whole) return buf.len;
    var readable: usize = 0;
    while (readable < buf.len) : (readable += 1) {
        var one: [1]u8 = undefined;
        target.session.read(core, addr +% @as(u32, @intCast(readable)), &one) catch break;
        buf[readable] = one[0];
    }
    return readable;
}

pub fn readMemory(target: inspection.Target, args: p.Value, out: *std.Io.Writer) !void {
    const addr = try resolveAddress(args);
    const count_u32 = try p.number(p.get(args, "count"));
    const count: usize = @min(count_u32, max_memory_bytes);
    const core = target.session.currentCore();
    var buf: [max_memory_bytes]u8 = undefined;
    const readable = readBytes(target, core, addr, buf[0..count]);
    var b64_buf: [std.base64.standard.Encoder.calcSize(max_memory_bytes)]u8 = undefined;
    const encoded = std.base64.standard.Encoder.encode(&b64_buf, buf[0..readable]);
    try out.print("{{\"address\":\"0x{X:0>8}\",\"unreadableBytes\":{d},\"data\":\"{s}\"}}", .{
        addr,
        count - readable,
        encoded,
    });
}

pub fn writeMemory(target: inspection.Target, args: p.Value, out: *std.Io.Writer) !void {
    const addr = try resolveAddress(args);
    const data_b64 = try p.text(p.get(args, "data"));
    const decoded_len = std.base64.standard.Decoder.calcSizeForSlice(data_b64) catch return error.InvalidArguments;
    if (decoded_len > max_memory_bytes) return error.InvalidArguments;
    var buf: [max_memory_bytes]u8 = undefined;
    std.base64.standard.Decoder.decode(buf[0..decoded_len], data_b64) catch return error.InvalidArguments;
    const core = target.session.currentCore();
    try target.session.write(core, addr, buf[0..decoded_len]);
    try out.print("{{\"bytesWritten\":{d}}}", .{decoded_len});
}

test "parseAddress accepts hex and decimal and rejects malformed tokens" {
    try std.testing.expectEqual(@as(?u32, 0x2200_0000), parseAddress("0x22000000"));
    try std.testing.expectEqual(@as(?u32, 0x2200_0000), parseAddress("  0X22000000 "));
    try std.testing.expectEqual(@as(?u32, 128), parseAddress("128"));
    try std.testing.expectEqual(@as(?u32, null), parseAddress(""));
    try std.testing.expectEqual(@as(?u32, null), parseAddress("0xZZ"));
    try std.testing.expectEqual(@as(?u32, null), parseAddress("-4"));
}
