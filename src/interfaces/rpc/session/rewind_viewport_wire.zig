//! Wire codec for the batched rewind viewport & warm-cache coverage RPC.
//! Always fits inside one bounded frame (<= 64 KiB).
const std = @import("std");

const ra8_session = @import("ra8_session");

const history_position = ra8_session.history_position;

pub const Position = history_position.Position;
pub const Phase = history_position.Phase;
pub const Gap = history_position.Gap;

pub const wire_version: u8 = 1;
pub const max_wire_bytes: usize = 65536;
pub const header_bytes: usize = 148;
pub const max_checkpoints: usize = 512;
pub const max_warm_spans: usize = 256;
pub const max_tags: usize = 128;
pub const max_tag_name_len: usize = 64;
pub const max_ticks: usize = 512;

pub const flag_has_history: u8 = 1 << 0;
pub const flag_has_window: u8 = 1 << 1;
pub const flag_truncated: u8 = 1 << 2;

pub const cp_flag_cached: u8 = 1 << 0;
pub const cp_flag_prefetched: u8 = 1 << 1;

pub const window_bound_start: u8 = 1 << 0;
pub const window_bound_end: u8 = 1 << 1;
pub const window_bound_at: u8 = 1 << 2;

pub const RewindViewportQueryArgs = struct {
    branch: u32 = 0,
    use_active_branch: u8 = 1,
    start_r: u64 = 0,
    end_r: u64 = 0,
    max_ticks: u16 = 256,
};

pub const RewindViewportWire = struct {
    bytes: []const u8,
    pub const max_len = .{ .bytes = max_wire_bytes };
};

pub const WarmSpanKind = enum(u8) { scrub_delta = 0, frame_hot = 1, frame_disk = 2, reverse_window = 3 };
pub const TagKind = enum(u8) { auto_tag = 0, bookmark = 1, marker = 2 };

pub const WindowStatusWire = struct {
    state: u8 = 0,
    has_bounds: u8 = 0,
    slots: u64 = 0,
    cursor: u64 = 0,
    used_bytes: u64 = 0,
    budget_bytes: u64 = 0,
    start: Position = .{},
    end: Position = .{},
    at: Position = .{},
};

pub const CheckpointItem = struct { id: u32, r: u64, flags: u8 = 0 };
pub const TagItem = struct { kind: TagKind, name: []const u8, position: Position };
pub const IsrTickItem = struct { r: u64, count: u32, exception: u16, core: u8, flags: u8 = 0 };
pub const HilTickItem = struct { r: u64, count: u32, what: u16, source: u8, flags: u8 = 0 };

pub const WarmSpanItem = struct {
    kind: WarmSpanKind,
    flags: u8 = 0,
    delta_count: u16 = 0,
    checkpoint_id: u32 = 0,
    start_r: u64,
    end_r: u64,
};

pub const ViewportPayload = struct {
    flags: u8 = 0,
    cursor: Position = .{},
    viewport_branch: u32 = 0,
    viewport_start_r: u64 = 0,
    viewport_end_r: u64 = 0,
    total_end_r: u64 = 0,
    window: WindowStatusWire = .{},
    checkpoints: []const CheckpointItem = &.{},
    warm_spans: []const WarmSpanItem = &.{},
    tags: []const TagItem = &.{},
    isr_ticks: []const IsrTickItem = &.{},
    hil_ticks: []const HilTickItem = &.{},
};

pub const DecodedViewport = struct {
    version: u8 = wire_version,
    flags: u8 = 0,
    cursor: Position = .{},
    viewport_branch: u32 = 0,
    viewport_start_r: u64 = 0,
    viewport_end_r: u64 = 0,
    total_end_r: u64 = 0,
    window: WindowStatusWire = .{},
    checkpoints: []CheckpointItem = &.{},
    warm_spans: []WarmSpanItem = &.{},
    tags: []TagItem = &.{},
    isr_ticks: []IsrTickItem = &.{},
    hil_ticks: []HilTickItem = &.{},

    pub fn deinit(self: *DecodedViewport, allocator: std.mem.Allocator) void {
        allocator.free(self.checkpoints);
        allocator.free(self.warm_spans);
        for (self.tags) |tag| {
            allocator.free(tag.name);
        }
        allocator.free(self.tags);
        allocator.free(self.isr_ticks);
        allocator.free(self.hil_ticks);
        self.* = undefined;
    }
};

pub fn encodedSize(payload: ViewportPayload) usize {
    var total: usize = header_bytes;
    total += payload.checkpoints.len * 13;
    total += payload.warm_spans.len * 24;
    for (payload.tags) |tag| {
        total += 2 + @min(tag.name.len, max_tag_name_len) + history_position.encoded_len;
    }
    total += payload.isr_ticks.len * 16;
    total += payload.hil_ticks.len * 16;
    return total;
}

pub fn encode(writer: anytype, payload: ViewportPayload) !void {
    try writer.writeByte(wire_version);
    try writer.writeByte(payload.flags);
    try history_position.encode(writer, payload.cursor);
    try writer.writeInt(u32, payload.viewport_branch, .little);
    try writer.writeInt(u64, payload.viewport_start_r, .little);
    try writer.writeInt(u64, payload.viewport_end_r, .little);
    try writer.writeInt(u64, payload.total_end_r, .little);
    try encodeWindow(writer, payload.window);
    try writer.writeInt(u16, @intCast(payload.checkpoints.len), .little);
    try writer.writeInt(u16, @intCast(payload.warm_spans.len), .little);
    try writer.writeInt(u16, @intCast(payload.tags.len), .little);
    try writer.writeInt(u16, @intCast(payload.isr_ticks.len), .little);
    try writer.writeInt(u16, @intCast(payload.hil_ticks.len), .little);
    try writer.writeInt(u16, 0, .little);
    try encodeBody(writer, payload);
}

fn encodeWindow(writer: anytype, win: WindowStatusWire) !void {
    try writer.writeByte(win.state);
    try writer.writeByte(win.has_bounds);
    try writer.writeInt(u64, win.slots, .little);
    try writer.writeInt(u64, win.cursor, .little);
    try writer.writeInt(u64, win.used_bytes, .little);
    try writer.writeInt(u64, win.budget_bytes, .little);
    try history_position.encode(writer, win.start);
    try history_position.encode(writer, win.end);
    try history_position.encode(writer, win.at);
}

fn encodeBody(writer: anytype, payload: ViewportPayload) !void {
    for (payload.checkpoints) |cp| {
        try writer.writeInt(u32, cp.id, .little);
        try writer.writeInt(u64, cp.r, .little);
        try writer.writeByte(cp.flags);
    }
    for (payload.warm_spans) |span| {
        try writer.writeByte(@backingInt(span.kind));
        try writer.writeByte(span.flags);
        try writer.writeInt(u16, span.delta_count, .little);
        try writer.writeInt(u32, span.checkpoint_id, .little);
        try writer.writeInt(u64, span.start_r, .little);
        try writer.writeInt(u64, span.end_r, .little);
    }
    for (payload.tags) |tag| {
        const len = @min(tag.name.len, max_tag_name_len);
        try writer.writeByte(@backingInt(tag.kind));
        try writer.writeByte(@intCast(len));
        try writer.writeAll(tag.name[0..len]);
        try history_position.encode(writer, tag.position);
    }
    for (payload.isr_ticks) |t| {
        try writer.writeInt(u64, t.r, .little);
        try writer.writeInt(u32, t.count, .little);
        try writer.writeInt(u16, t.exception, .little);
        try writer.writeByte(t.core);
        try writer.writeByte(t.flags);
    }
    for (payload.hil_ticks) |t| {
        try writer.writeInt(u64, t.r, .little);
        try writer.writeInt(u32, t.count, .little);
        try writer.writeInt(u16, t.what, .little);
        try writer.writeByte(t.source);
        try writer.writeByte(t.flags);
    }
}

pub fn decode(allocator: std.mem.Allocator, bytes: []const u8) !DecodedViewport {
    if (bytes.len < header_bytes) return error.Truncated;
    var at: usize = 0;
    const version = bytes[at];
    const flags = bytes[at + 1];
    at += 2;
    if (version != wire_version) return error.BadVersion;
    const cursor = try decodePos(bytes, &at);
    const vp_branch = readInt(u32, bytes, &at);
    const vp_start = readInt(u64, bytes, &at);
    const vp_end = readInt(u64, bytes, &at);
    const total_end = readInt(u64, bytes, &at);
    const window = try decodeWindow(bytes, &at);
    const cp_count = readInt(u16, bytes, &at);
    const span_count = readInt(u16, bytes, &at);
    const tag_count = readInt(u16, bytes, &at);
    const isr_count = readInt(u16, bytes, &at);
    const hil_count = readInt(u16, bytes, &at);
    at += 2; // reserved

    const checkpoints = try decodeCheckpoints(allocator, bytes, &at, cp_count);
    errdefer allocator.free(checkpoints);
    const warm_spans = try decodeWarmSpans(allocator, bytes, &at, span_count);
    errdefer allocator.free(warm_spans);
    const tags = try decodeTags(allocator, bytes, &at, tag_count);
    errdefer freeTags(allocator, tags);
    const isr_ticks = try decodeIsrTicks(allocator, bytes, &at, isr_count);
    errdefer allocator.free(isr_ticks);
    const hil_ticks = try decodeHilTicks(allocator, bytes, &at, hil_count);
    return .{
        .version = version,
        .flags = flags,
        .cursor = cursor,
        .viewport_branch = vp_branch,
        .viewport_start_r = vp_start,
        .viewport_end_r = vp_end,
        .total_end_r = total_end,
        .window = window,
        .checkpoints = checkpoints,
        .warm_spans = warm_spans,
        .tags = tags,
        .isr_ticks = isr_ticks,
        .hil_ticks = hil_ticks,
    };
}

fn decodeWindow(bytes: []const u8, at: *usize) !WindowStatusWire {
    const state = bytes[at.*];
    const has_bounds = bytes[at.* + 1];
    at.* += 2;
    return .{
        .state = state,
        .has_bounds = has_bounds,
        .slots = readInt(u64, bytes, at),
        .cursor = readInt(u64, bytes, at),
        .used_bytes = readInt(u64, bytes, at),
        .budget_bytes = readInt(u64, bytes, at),
        .start = try decodePos(bytes, at),
        .end = try decodePos(bytes, at),
        .at = try decodePos(bytes, at),
    };
}

fn decodeCheckpoints(allocator: std.mem.Allocator, bytes: []const u8, at: *usize, count: usize) ![]CheckpointItem {
    if (at.* + count * 13 > bytes.len) return error.Truncated;
    const out = try allocator.alloc(CheckpointItem, count);
    for (0..count) |i| {
        out[i] = .{
            .id = readInt(u32, bytes, at),
            .r = readInt(u64, bytes, at),
            .flags = readByte(bytes, at),
        };
    }
    return out;
}

fn decodeWarmSpans(allocator: std.mem.Allocator, bytes: []const u8, at: *usize, count: usize) ![]WarmSpanItem {
    if (at.* + count * 24 > bytes.len) return error.Truncated;
    const out = try allocator.alloc(WarmSpanItem, count);
    errdefer allocator.free(out);
    for (0..count) |i| {
        const kind_raw = readByte(bytes, at);
        if (kind_raw > @backingInt(WarmSpanKind.reverse_window)) return error.BadValue;
        out[i] = .{
            .kind = @fromBackingInt(@intCast(kind_raw)),
            .flags = readByte(bytes, at),
            .delta_count = readInt(u16, bytes, at),
            .checkpoint_id = readInt(u32, bytes, at),
            .start_r = readInt(u64, bytes, at),
            .end_r = readInt(u64, bytes, at),
        };
    }
    return out;
}

fn decodeTags(allocator: std.mem.Allocator, bytes: []const u8, at: *usize, count: usize) ![]TagItem {
    if (count * (2 + history_position.encoded_len) > bytes.len - at.*) return error.Truncated;
    const out = try allocator.alloc(TagItem, count);
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |t| {
            allocator.free(t.name);
        }
        allocator.free(out);
    }
    for (0..count) |i| {
        if (at.* + 2 > bytes.len) return error.Truncated;
        const kind_raw = readByte(bytes, at);
        if (kind_raw > @backingInt(TagKind.marker)) return error.BadValue;
        const nlen: usize = readByte(bytes, at);
        if (at.* + nlen + history_position.encoded_len > bytes.len) return error.Truncated;
        const name = try allocator.dupe(u8, bytes[at.* .. at.* + nlen]);
        errdefer allocator.free(name);
        at.* += nlen;
        out[i] = .{
            .kind = @fromBackingInt(@intCast(kind_raw)),
            .name = name,
            .position = try decodePos(bytes, at),
        };
        filled += 1;
    }
    return out;
}

fn freeTags(allocator: std.mem.Allocator, tags: []TagItem) void {
    for (tags) |t| {
        allocator.free(t.name);
    }
    allocator.free(tags);
}

fn decodeIsrTicks(allocator: std.mem.Allocator, bytes: []const u8, at: *usize, count: usize) ![]IsrTickItem {
    if (at.* + count * 16 > bytes.len) return error.Truncated;
    const out = try allocator.alloc(IsrTickItem, count);
    for (0..count) |i| {
        out[i] = .{
            .r = readInt(u64, bytes, at),
            .count = readInt(u32, bytes, at),
            .exception = readInt(u16, bytes, at),
            .core = readByte(bytes, at),
            .flags = readByte(bytes, at),
        };
    }
    return out;
}

fn decodeHilTicks(allocator: std.mem.Allocator, bytes: []const u8, at: *usize, count: usize) ![]HilTickItem {
    if (at.* + count * 16 > bytes.len) return error.Truncated;
    const out = try allocator.alloc(HilTickItem, count);
    for (0..count) |i| {
        out[i] = .{
            .r = readInt(u64, bytes, at),
            .count = readInt(u32, bytes, at),
            .what = readInt(u16, bytes, at),
            .source = readByte(bytes, at),
            .flags = readByte(bytes, at),
        };
    }
    return out;
}

fn decodePos(bytes: []const u8, at: *usize) !Position {
    return history_position.decode(bytes, at) catch |err| switch (err) {
        error.Truncated => return error.Truncated,
        else => return error.BadValue,
    };
}

fn readByte(bytes: []const u8, at: *usize) u8 {
    const val = bytes[at.*];
    at.* += 1;
    return val;
}

fn readInt(comptime T: type, bytes: []const u8, at: *usize) T {
    const n = @sizeOf(T);
    const val = std.mem.readInt(T, bytes[at.*..][0..n], .little);
    at.* += n;
    return val;
}
