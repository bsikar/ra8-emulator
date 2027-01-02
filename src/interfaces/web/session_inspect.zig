//! Memory hex read/write, MMIO peripheral browser, GPIO logic waveform, and
//! UART/SWO/RTT serial console operations for `WebSession`
//! (`ra8.web.session_inspect`, RA8EMU-1732, RA8EMU-1733).
const std = @import("std");

const api = @import("ra8_session").api;
const Board = @import("ra8_board").board.Board;
const http = @import("http.zig");
const periph_list = @import("ra8_session").periph_list;
const serial_tap = @import("serial_tap.zig");
const session_json = @import("session_json.zig");
const session_mod = @import("session.zig");

pub const WebSession = session_mod.WebSession;

fn toCore(slot: http.ElfSlot) api.Core {
    return if (slot == .cpu0) .cpu0 else .cpu1;
}

pub fn debugMemoryReadJsonAlloc(
    self: *WebSession,
    allocator: std.mem.Allocator,
    slot: http.ElfSlot,
    addr: u32,
    len: u32,
) ![]u8 {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    const op = &(self.opened orelse return error.NotReady);
    const sess = op.session();
    const core = toCore(slot);
    if (!sess.hasCore(core)) return error.InvalidArgument;

    const clamped: usize = @min(@max(@as(usize, len), 1), 4096);
    const buf = try allocator.alloc(u8, clamped);
    defer allocator.free(buf);
    @memset(buf, 0);
    var readable: usize = clamped;
    sess.read(core, addr, buf) catch {
        readable = 0;
        for (0..clamped) |i| {
            sess.read(core, addr +% @as(u32, @intCast(i)), buf[i .. i + 1]) catch break;
            readable = i + 1;
        }
    };

    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const w = &out.writer;
    try w.print("{{\"core\":\"{s}\",\"addr\":{d},\"len\":{d},\"hex\":\"", .{ slot.label(), addr, readable });
    for (buf[0..readable]) |b| {
        try w.print("{x:0>2}", .{b});
    }
    try w.writeAll("\"}");
    return out.toOwnedSlice();
}

pub fn debugMemoryWrite(self: *WebSession, slot: http.ElfSlot, addr: u32, bytes: []const u8) !void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    const op = &(self.opened orelse return error.NotReady);
    const sess = op.session();
    const core = toCore(slot);
    if (!sess.hasCore(core)) return error.InvalidArgument;
    sess.write(core, addr, bytes) catch return error.InvalidArgument;
}

pub fn debugMmioJsonAlloc(self: *WebSession, allocator: std.mem.Allocator, block: []const u8) ![]u8 {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    const op = &(self.opened orelse return error.NotReady);
    const brd = op.board();
    const sess = op.session();

    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const w = &out.writer;
    if (block.len == 0) {
        var tmp: [32 * 1024]u8 = undefined;
        const blocks_json = periph_list.list(&brd.bus, 0, "", true, &tmp) catch return error.InternalError;
        try w.print("{{\"blocks\":{s}}}", .{blocks_json});
        return out.toOwnedSlice();
    }
    return writeMmioBlockJson(brd, sess, block, &out);
}

fn writeMmioBlockJson(
    brd: *const Board,
    sess: *api.Session,
    block_name: []const u8,
    out: *std.Io.Writer.Allocating,
) ![]u8 {
    var base: u32 = 0;
    var size: u32 = 0;
    var found = false;
    for (periph_list.blocks(&brd.bus)) |b| {
        if (std.ascii.eqlIgnoreCase(b.name, block_name)) {
            base = b.base;
            size = b.size;
            found = true;
            break;
        }
    }
    if (!found) return error.InvalidArgument;

    const w = &out.writer;
    try w.writeAll("{\"block\":");
    try session_json.writeJsonEscaped(w, block_name);
    try w.print(",\"base\":{d},\"size\":{d},\"registers\":[", .{ base, size });
    if (periph_list.registers(block_name)) |regs| {
        for (regs, 0..) |reg, idx| {
            if (idx > 0) try w.writeByte(',');
            const val = readMmioWord(sess, base +% reg.offset);
            try w.print("{{\"name\":\"{s}\",\"offset\":{d},\"width\":{d},\"value\":{d}}}", .{
                reg.name, reg.offset, reg.width, val,
            });
        }
    } else {
        const words: u32 = @min(size / 4, 32);
        for (0..words) |idx| {
            if (idx > 0) try w.writeByte(',');
            const off: u32 = @intCast(idx * 4);
            const val = readMmioWord(sess, base +% off);
            try w.print("{{\"name\":\"+0x{X:0>2}\",\"offset\":{d},\"width\":32,\"value\":{d}}}", .{ off, off, val });
        }
    }
    try w.writeAll("]}");
    return out.toOwnedSlice();
}

fn readMmioWord(sess: *api.Session, addr: u32) u32 {
    var raw: [4]u8 = @splat(0);
    sess.read(.cpu0, addr, &raw) catch return 0;
    return std.mem.readInt(u32, &raw, .little);
}

pub fn debugGpioJsonAlloc(self: *WebSession, allocator: std.mem.Allocator, since_seq: u64) ![]u8 {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    const op = &(self.opened orelse return error.NotReady);
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try self.gpio_tap.writeSnapshotJson(op.board(), since_seq, &out.writer);
    return out.toOwnedSlice();
}

pub fn serialReadJsonAlloc(
    self: *WebSession,
    allocator: std.mem.Allocator,
    since_seq: u64,
    channel: []const u8,
) ![]u8 {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    if (self.opened == null) return error.NotReady;
    self.syncSerialUnlocked();

    const filter: ?serial_tap.Source = if (channel.len == 0 or std.mem.eql(u8, channel, "all"))
        null
    else if (std.mem.eql(u8, channel, "uart"))
        .uart
    else if (std.mem.eql(u8, channel, "swo"))
        .swo
    else if (std.mem.eql(u8, channel, "rtt"))
        .rtt
    else
        return error.InvalidArgument;

    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try self.serial_tap.writeSinceJson(since_seq, filter, &out.writer);
    return out.toOwnedSlice();
}

pub fn serialTx(self: *WebSession, channel: u8, data: []const u8) !void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    const op = &(self.opened orelse return error.NotReady);
    const brd = op.board();
    if (channel > 9) return error.InvalidArgument;
    brd.serial.feed(channel, data);
}

pub fn rttTx(self: *WebSession, channel: u8, data: []const u8) !void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    const op = &(self.opened orelse return error.NotReady);
    const brd = op.board();
    if (channel >= 16) return error.InvalidArgument;
    _ = brd.trace.pushDown(channel, data);
}

test "session_inspect links cleanly" {
    try std.testing.expect(@sizeOf(WebSession) > 0);
}
