//! Wire codec for state diff RPC operations (Slice 23.5).
const std = @import("std");

const ra8_session = @import("ra8_session");
const session_rpc = @import("rpc.zig");

const history_position = ra8_session.history_position;

pub const Position = history_position.Position;
pub const Phase = history_position.Phase;
pub const Gap = history_position.Gap;

pub const LineOrder = enum(u8) {
    lt = 0,
    eq = 1,
    gt = 2,
    other_line = 3,

    pub fn fromMathOrder(ord: std.math.Order) LineOrder {
        return switch (ord) {
            .lt => .lt,
            .eq => .eq,
            .gt => .gt,
        };
    }
};

pub const RegItem = struct {
    core: u8,
    name: []const u8,
    val_a: u32,
    val_b: u32,
};

pub const PageItem = struct {
    space: u8,
    page_index: u32,
    address: u32,
    has_a: u8,
    obj_a: [16]u8 = @splat(0),
    has_b: u8,
    obj_b: [16]u8 = @splat(0),
};

pub const PeriphItem = struct {
    unit: []const u8,
    offset: u32,
    old_val: u32,
    new_val: u32,
    changed_bytes: u32,
};

pub const DiffWire = struct {
    bytes: []const u8,
    pub const max_len = .{ .bytes = 65536 };
};

pub const DiffArgs = struct {
    a: []const u8,
    b: []const u8,
    pub const max_len = .{ .a = 128, .b = 128 };
};

/// Where one side of a diff stands on its line.
pub const Side = struct {
    branch: u32 = 0,
    r: u64 = 0,
    phase: Phase = .cpu0,
    o: u32 = 0,
    gap: Gap = .retired,

    pub fn fromPosition(pos: Position) Side {
        return .{
            .branch = pos.branch,
            .r = pos.r,
            .phase = pos.phase,
            .o = pos.o,
            .gap = pos.gap,
        };
    }

    pub fn position(self: Side) Position {
        return .{
            .branch = self.branch,
            .r = self.r,
            .phase = self.phase,
            .o = self.o,
            .gap = self.gap,
        };
    }
};

pub const DecodedDiff = struct {
    a: Side = .{},
    b: Side = .{},
    /// Order of `a` relative to `b` on their line, or `other_line` across lines.
    order: LineOrder = .eq,
    /// Rewind-history frames the session held when it answered.
    frames: u16 = 0,
    regs: []RegItem = &.{},
    pages: []PageItem = &.{},
    periphs: []PeriphItem = &.{},

    pub fn deinit(self: *DecodedDiff, allocator: std.mem.Allocator) void {
        for (self.regs) |r| {
            allocator.free(r.name);
        }
        allocator.free(self.regs);
        allocator.free(self.pages);
        for (self.periphs) |p| {
            allocator.free(p.unit);
        }
        allocator.free(self.periphs);
        self.* = undefined;
    }
};

pub fn encode(
    writer: anytype,
    regs: []const RegItem,
    pages: []const PageItem,
    periphs: []const PeriphItem,
) !void {
    return encodeFrames(writer, 0, regs, pages, periphs);
}

/// `encode` with the two sides' positions.
fn encodeSides(
    writer: anytype,
    frames: u16,
    a: Side,
    b: Side,
    regs: []const RegItem,
    pages: []const PageItem,
    periphs: []const PeriphItem,
) !void {
    const order: LineOrder = if (history_position.compare(a.position(), b.position())) |ord|
        LineOrder.fromMathOrder(ord)
    else |_|
        .other_line;
    return encodeSidesOrdered(writer, frames, a, b, order, regs, pages, periphs);
}

/// `encode` with both sides' full positions and resolved line order.
pub fn encodeSidesOrdered(
    writer: anytype,
    frames: u16,
    a: Side,
    b: Side,
    order: LineOrder,
    regs: []const RegItem,
    pages: []const PageItem,
    periphs: []const PeriphItem,
) !void {
    try encodeHead(writer, frames, regs.len, pages.len, periphs.len);
    try history_position.encode(writer, a.position());
    try history_position.encode(writer, b.position());
    try writer.writeByte(@backingInt(order));
    try encodeBody(writer, regs, pages, periphs);
}

/// `encode` with the count of rewind-history frames the session holds, the
/// range a client may step a frame index through.
fn encodeFrames(
    writer: anytype,
    frames: u16,
    regs: []const RegItem,
    pages: []const PageItem,
    periphs: []const PeriphItem,
) !void {
    return encodeSides(writer, frames, .{}, .{}, regs, pages, periphs);
}

fn encodeHead(writer: anytype, frames: u16, regs: usize, pages: usize, periphs: usize) !void {
    try writer.writeInt(u16, @intCast(regs), .little);
    try writer.writeInt(u16, @intCast(pages), .little);
    try writer.writeInt(u16, @intCast(periphs), .little);
    try writer.writeInt(u16, frames, .little);
}

fn encodeBody(writer: anytype, regs: []const RegItem, pages: []const PageItem, periphs: []const PeriphItem) !void {
    for (regs) |r| {
        try writer.writeByte(r.core);
        try writer.writeByte(@intCast(r.name.len));
        try writer.writeAll(r.name);
        try writer.writeInt(u32, r.val_a, .little);
        try writer.writeInt(u32, r.val_b, .little);
    }

    for (pages) |p| {
        try writer.writeByte(p.space);
        try writer.writeInt(u32, p.page_index, .little);
        try writer.writeInt(u32, p.address, .little);
        try writer.writeByte(p.has_a);
        try writer.writeAll(&p.obj_a);
        try writer.writeByte(p.has_b);
        try writer.writeAll(&p.obj_b);
    }

    for (periphs) |p| {
        try writer.writeByte(@intCast(p.unit.len));
        try writer.writeAll(p.unit);
        try writer.writeInt(u32, p.offset, .little);
        try writer.writeInt(u32, p.old_val, .little);
        try writer.writeInt(u32, p.new_val, .little);
        try writer.writeInt(u32, p.changed_bytes, .little);
    }
}

fn freeRegs(allocator: std.mem.Allocator, regs: []RegItem, filled: usize) void {
    for (regs[0..filled]) |r| {
        allocator.free(r.name);
    }
    allocator.free(regs);
}

fn freePeriphs(allocator: std.mem.Allocator, periphs: []PeriphItem, filled: usize) void {
    for (periphs[0..filled]) |p| {
        allocator.free(p.unit);
    }
    allocator.free(periphs);
}

fn decodeRegs(allocator: std.mem.Allocator, bytes: []const u8, at: *usize, count: usize) ![]RegItem {
    if (count * 10 > bytes.len - at.*) return error.Truncated;
    const regs = try allocator.alloc(RegItem, count);
    var filled: usize = 0;
    errdefer freeRegs(allocator, regs, filled);
    for (0..count) |i| {
        if (bytes.len - at.* < 2) return error.Truncated;
        const core = bytes[at.*];
        const nlen: usize = bytes[at.* + 1];
        at.* += 2;
        if (bytes.len - at.* < nlen + 8) return error.Truncated;
        const name = try allocator.dupe(u8, bytes[at.* .. at.* + nlen]);
        at.* += nlen;
        const val_a = std.mem.readInt(u32, bytes[at.*..][0..4], .little);
        const val_b = std.mem.readInt(u32, bytes[at.* + 4 ..][0..4], .little);
        at.* += 8;
        regs[i] = .{ .core = core, .name = name, .val_a = val_a, .val_b = val_b };
        filled += 1;
    }
    return regs;
}

fn decodePages(allocator: std.mem.Allocator, bytes: []const u8, at: *usize, count: usize) ![]PageItem {
    if (count * 43 > bytes.len - at.*) return error.Truncated;
    const pages = try allocator.alloc(PageItem, count);
    errdefer allocator.free(pages);
    for (0..count) |i| {
        const space = bytes[at.*];
        const p_idx = std.mem.readInt(u32, bytes[at.* + 1 ..][0..4], .little);
        const addr = std.mem.readInt(u32, bytes[at.* + 5 ..][0..4], .little);
        const has_a = bytes[at.* + 9];
        var obj_a: [16]u8 = undefined;
        @memcpy(&obj_a, bytes[at.* + 10 .. at.* + 26]);
        const has_b = bytes[at.* + 26];
        var obj_b: [16]u8 = undefined;
        @memcpy(&obj_b, bytes[at.* + 27 .. at.* + 43]);
        at.* += 43;
        pages[i] = .{
            .space = space,
            .page_index = p_idx,
            .address = addr,
            .has_a = has_a,
            .obj_a = obj_a,
            .has_b = has_b,
            .obj_b = obj_b,
        };
    }
    return pages;
}

fn decodePeriphs(allocator: std.mem.Allocator, bytes: []const u8, at: *usize, count: usize) ![]PeriphItem {
    if (count * 17 > bytes.len - at.*) return error.Truncated;
    const periphs = try allocator.alloc(PeriphItem, count);
    var filled: usize = 0;
    errdefer freePeriphs(allocator, periphs, filled);
    for (0..count) |i| {
        if (bytes.len - at.* < 1) return error.Truncated;
        const ulen: usize = bytes[at.*];
        at.* += 1;
        if (bytes.len - at.* < ulen + 16) return error.Truncated;
        const unit = try allocator.dupe(u8, bytes[at.* .. at.* + ulen]);
        at.* += ulen;
        const offset = std.mem.readInt(u32, bytes[at.*..][0..4], .little);
        const old_val = std.mem.readInt(u32, bytes[at.* + 4 ..][0..4], .little);
        const new_val = std.mem.readInt(u32, bytes[at.* + 8 ..][0..4], .little);
        const changed = std.mem.readInt(u32, bytes[at.* + 12 ..][0..4], .little);
        at.* += 16;
        periphs[i] = .{
            .unit = unit,
            .offset = offset,
            .old_val = old_val,
            .new_val = new_val,
            .changed_bytes = changed,
        };
        filled += 1;
    }
    return periphs;
}

pub fn decode(allocator: std.mem.Allocator, bytes: []const u8) !DecodedDiff {
    if (bytes.len < 8) return error.Truncated;
    var at: usize = 0;
    const reg_count = std.mem.readInt(u16, bytes[at..][0..2], .little);
    at += 2;
    const page_count = std.mem.readInt(u16, bytes[at..][0..2], .little);
    at += 2;
    const periph_count = std.mem.readInt(u16, bytes[at..][0..2], .little);
    at += 2;
    const frames = std.mem.readInt(u16, bytes[at..][0..2], .little);
    at += 2;
    if (bytes.len < at + 2 * history_position.encoded_len + 1) return error.Truncated;
    const pos_a = history_position.decode(bytes, &at) catch |err| switch (err) {
        error.Truncated => return error.Truncated,
        else => return error.BadValue,
    };
    const pos_b = history_position.decode(bytes, &at) catch |err| switch (err) {
        error.Truncated => return error.Truncated,
        else => return error.BadValue,
    };
    const order_byte = bytes[at];
    at += 1;
    if (order_byte > 3) return error.BadValue;
    const order: LineOrder = @fromBackingInt(@intCast(order_byte));

    const regs = try decodeRegs(allocator, bytes, &at, reg_count);
    errdefer freeRegs(allocator, regs, regs.len);
    const pages = try decodePages(allocator, bytes, &at, page_count);
    errdefer allocator.free(pages);
    const periphs = try decodePeriphs(allocator, bytes, &at, periph_count);
    errdefer freePeriphs(allocator, periphs, periphs.len);

    return .{
        .frames = frames,
        .a = Side.fromPosition(pos_a),
        .b = Side.fromPosition(pos_b),
        .order = order,
        .regs = regs,
        .pages = pages,
        .periphs = periphs,
    };
}

const diff_wire = session_rpc.diff_wire;

test "diff wire round-trip encoding and decoding" {
    var buf: [1024]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);

    const regs = [_]diff_wire.RegItem{
        .{ .core = 0, .name = "r0", .val_a = 0x1111, .val_b = 0x2222 },
        .{ .core = 1, .name = "pc", .val_a = 0x08000100, .val_b = 0x08000104 },
    };

    const obj_a: [16]u8 = @splat(0xAA);
    const obj_b: [16]u8 = @splat(0xBB);
    const pages = [_]diff_wire.PageItem{
        .{ .space = 2, .page_index = 5, .address = 0x22005000, .has_a = 1, .obj_a = obj_a, .has_b = 1, .obj_b = obj_b },
    };

    const periphs = [_]diff_wire.PeriphItem{
        .{ .unit = "timers", .offset = 0x10, .old_val = 0x100, .new_val = 0x200, .changed_bytes = 4 },
    };

    try diff_wire.encode(&writer, &regs, &pages, &periphs);
    const encoded = writer.buffered();

    var decoded = try diff_wire.decode(std.testing.allocator, encoded);
    defer decoded.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 2), decoded.regs.len);
    try std.testing.expectEqual(@as(u8, 0), decoded.regs[0].core);
    try std.testing.expectEqualStrings("r0", decoded.regs[0].name);
    try std.testing.expectEqual(@as(u32, 0x1111), decoded.regs[0].val_a);
    try std.testing.expectEqual(@as(u32, 0x2222), decoded.regs[0].val_b);

    try std.testing.expectEqual(@as(usize, 1), decoded.pages.len);
    try std.testing.expectEqual(@as(u8, 2), decoded.pages[0].space);
    try std.testing.expectEqual(@as(u32, 5), decoded.pages[0].page_index);
    try std.testing.expectEqual(@as(u32, 0x22005000), decoded.pages[0].address);

    try std.testing.expectEqual(@as(usize, 1), decoded.periphs.len);
    try std.testing.expectEqualStrings("timers", decoded.periphs[0].unit);
    try std.testing.expectEqual(@as(u32, 0x10), decoded.periphs[0].offset);
    try std.testing.expectEqual(@as(u32, 0x100), decoded.periphs[0].old_val);
    try std.testing.expectEqual(@as(u32, 0x200), decoded.periphs[0].new_val);
}

test "diff wire rejects truncated buffer" {
    const short_buf = [_]u8{ 1, 0, 0, 0 };
    try std.testing.expectError(error.Truncated, diff_wire.decode(std.testing.allocator, &short_buf));
}

test "diff wire carries the frame count and each side's position" {
    var buf: [256]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try encodeSides(&writer, 7, .{ .branch = 1, .r = 40 }, .{ .branch = 2, .r = 90 }, &.{}, &.{}, &.{});
    var decoded = try diff_wire.decode(std.testing.allocator, writer.buffered());
    defer decoded.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u16, 7), decoded.frames);
    try std.testing.expectEqual(@as(u32, 1), decoded.a.branch);
    try std.testing.expectEqual(@as(u64, 90), decoded.b.r);
    try std.testing.expectEqual(diff_wire.LineOrder.other_line, decoded.order);
}

test "diff wire round-trips full Position phase, offset, gap and line order" {
    var buf: [256]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    const side_a: diff_wire.Side = .{ .branch = 3, .r = 12, .phase = .cpu0, .o = 5, .gap = .polled };
    const side_b: diff_wire.Side = .{ .branch = 3, .r = 12, .phase = .cpu0, .o = 5, .gap = .retired };
    try diff_wire.encodeSidesOrdered(&writer, 4, side_a, side_b, .lt, &.{}, &.{}, &.{});

    var decoded = try diff_wire.decode(std.testing.allocator, writer.buffered());
    defer decoded.deinit(std.testing.allocator);
    try std.testing.expectEqual(side_a.position(), decoded.a.position());
    try std.testing.expectEqual(side_b.position(), decoded.b.position());
    try std.testing.expectEqual(diff_wire.LineOrder.lt, decoded.order);
}
