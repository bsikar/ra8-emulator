//! IEEE 1364-2001 Value Change Dump (VCD) exporter (RA8EMU-1454, ADR 0004 D20).
//!
//! Pure `*std.Io.Writer` formatter turning a `logic.LogicRecorder` capture into
//! a deterministic `.vcd` waveform file compatible with GTKWave and PulseView.
const std = @import("std");

const logic = @import("logic.zig");

pub const Options = struct {
    scope: []const u8 = "ra8_lab",
    version: []const u8 = "ra8-emulator virtual lab",
    timescale: []const u8 = "1ns",
};

/// Format a VCD printable identifier code (`!`..`~`, base-94) for `index`.
pub fn formatId(index: usize, buf: *[4]u8) []const u8 {
    var n = index;
    var tmp: [4]u8 = undefined;
    var len: usize = 0;
    while (true) {
        tmp[len] = @as(u8, '!') + @as(u8, @intCast(n % 94));
        len += 1;
        if (n < 94) break;
        n = (n / 94) - 1;
    }
    var i: usize = 0;
    while (i < len) : (i += 1) {
        buf[i] = tmp[len - 1 - i];
    }
    return buf[0..len];
}

/// Write a complete `.vcd` document for all channels and transitions in `rec`.
pub fn write(out: *std.Io.Writer, rec: *const logic.LogicRecorder, opts: Options) !void {
    try out.print("$version {s} $end\n", .{opts.version});
    try out.print("$timescale {s} $end\n", .{opts.timescale});
    try out.print("$scope module {s} $end\n", .{opts.scope});

    var id_buf: [4]u8 = undefined;
    for (rec.channelSlice()) |*ch| {
        const code = formatId(ch.id, &id_buf);
        try out.print("$var wire {d} {s} {s} $end\n", .{ ch.width, code, ch.name() });
    }
    try out.writeAll("$upscope $end\n$enddefinitions $end\n$dumpvars\n");
    for (rec.channelSlice()) |*ch| {
        try writeChange(out, ch.id, ch.width, ch.initial_value);
    }
    try out.writeAll("$end\n");

    var last_ts: ?u64 = null;
    for (rec.transitions.items) |ev| {
        if (last_ts == null or last_ts.? != ev.timestamp_ns) {
            try out.print("#{d}\n", .{ev.timestamp_ns});
            last_ts = ev.timestamp_ns;
        }
        const ch = &rec.channels[ev.channel_id];
        try writeChange(out, ev.channel_id, ch.width, ev.value);
    }
}

fn writeChange(out: *std.Io.Writer, channel_id: u16, width: u8, value: u32) !void {
    var id_buf: [4]u8 = undefined;
    const code = formatId(channel_id, &id_buf);
    if (width == 1) {
        const bit: u8 = if ((value & 1) != 0) '1' else '0';
        try out.print("{c}{s}\n", .{ bit, code });
        return;
    }
    try out.writeByte('b');
    var bit_pos: u8 = width;
    while (bit_pos > 0) {
        bit_pos -= 1;
        const shift: u5 = @intCast(bit_pos);
        const ch: u8 = if (((value >> shift) & 1) != 0) '1' else '0';
        try out.writeByte(ch);
    }
    try out.print(" {s}\n", .{code});
}

// --- tests ---

test "vcd writer emits valid IEEE 1364 header, dumpvars, scalar and vector changes" {
    const alloc = std.testing.allocator;
    var rec: logic.LogicRecorder = .{};
    defer rec.deinit(alloc);

    const clk = try rec.addChannel("CLK", .gpio, 1, 0);
    const bus = try rec.addChannel("DATA4", .gpio, 4, 0xA);
    try rec.recordPin(alloc, 10, clk, true);
    try rec.recordValue(alloc, 10, bus, 0x5);
    try rec.recordPin(alloc, 20, clk, false);

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try write(&out.writer, &rec, .{});
    const text = out.written();

    try std.testing.expect(std.mem.indexOf(u8, text, "$timescale 1ns $end\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "$var wire 1 ! CLK $end\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "$var wire 4 \" DATA4 $end\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "$dumpvars\n0!\nb1010 \"\n$end\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "#10\n1!\nb0101 \"\n#20\n0!\n") != null);
}

test "vcd formatId rolls over cleanly past 94 channels" {
    var buf: [4]u8 = undefined;
    try std.testing.expectEqualStrings("!", formatId(0, &buf));
    try std.testing.expectEqualStrings("~", formatId(93, &buf));
    try std.testing.expectEqualStrings("!!", formatId(94, &buf));
}
