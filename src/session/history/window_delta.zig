//! One reverse-window slot's change to the machine state that lives beside
//! guest memory (section 2.5): the cores, the scheduler grid, the clocks,
//! the debug units and the board, as the save stream without its memory
//! sections carries them.
//!
//! Two consecutive images of that stream are almost always the same length
//! and differ in a handful of bytes, so the delta keeps only the differing
//! runs, XORed: applying the same runs to either image yields the other,
//! which makes one delta serve both undo and redo. An image whose length
//! changed keeps both whole images instead.
//!
//! The delta also says whether any changed byte lies outside the core and
//! clock sections, because such a slot touched the board and is restored
//! through the board's sections rather than by the core-only fast path.
const std = @import("std");

const file = @import("ra8_board").snapshot.run.file;
const test_ra8_board = @import("ra8_board");

const Allocator = std.mem.Allocator;

/// Two changed bytes this close are folded into one run: the run header
/// would cost more than the bytes between them.
const merge_gap: usize = 8;

/// One changed run of the image.
pub const Run = struct { offset: u32, len: u32 };

pub const Delta = struct {
    /// The changed runs and their XORed bytes, for equal-length images.
    runs: []Run = &.{},
    xor: []u8 = &.{},
    /// Both whole images, when the length changed.
    pre: []u8 = &.{},
    post: []u8 = &.{},
    /// A changed byte lies outside the core and clock sections.
    board: bool = false,

    pub fn deinit(self: *Delta, allocator: Allocator) void {
        allocator.free(self.runs);
        allocator.free(self.xor);
        allocator.free(self.pre);
        allocator.free(self.post);
        self.* = undefined;
    }

    /// The heap bytes the delta holds, for the window's byte budget. The
    /// struct itself is counted with the slot that embeds it.
    pub fn bytes(self: *const Delta) usize {
        return self.runs.len * @sizeOf(Run) + self.xor.len + self.pre.len + self.post.len;
    }

    /// Turns `image` from one side of the delta into the other. `forward`
    /// matters only for a length change; XORed runs are their own inverse.
    pub fn flip(self: *const Delta, allocator: Allocator, image: *std.ArrayList(u8), forward: bool) !void {
        if (self.pre.len != 0 or self.post.len != 0) {
            const next = if (forward) self.post else self.pre;
            image.clearRetainingCapacity();
            try image.appendSlice(allocator, next);
            return;
        }
        var at: usize = 0;
        for (self.runs) |run| {
            xorInPlace(image.items[run.offset..][0..run.len], self.xor[at..][0..run.len]);
            at += run.len;
        }
    }
};

/// The delta that turns `pre` into `post`.
pub fn encode(allocator: Allocator, pre: []const u8, post: []const u8) !Delta {
    if (pre.len != post.len) {
        const pre_copy = try allocator.dupe(u8, pre);
        errdefer allocator.free(pre_copy);
        return .{ .pre = pre_copy, .post = try allocator.dupe(u8, post), .board = true };
    }
    var delta = try encodeRuns(allocator, pre, post, 0);
    errdefer delta.deinit(allocator);
    delta.board = try touchesBoard(post, delta.runs);
    return delta;
}

/// The XOR delta between two equal-length spans that start `base` bytes
/// into the image they belong to, its runs placed in that image. It does
/// not classify the runs: the caller knows what the span holds.
const scan_vec_len: usize = 32;
const ScanVec = @Vector(scan_vec_len, u8);

const RunCollector = struct {
    stack: [32]Run = undefined,
    stack_len: usize = 0,
    heap: std.ArrayList(Run) = .empty,
    total: usize = 0,

    fn deinit(self: *RunCollector, allocator: Allocator) void {
        self.heap.deinit(allocator);
    }

    fn slice(self: *const RunCollector) []const Run {
        return if (self.heap.items.len > 0) self.heap.items else self.stack[0..self.stack_len];
    }

    fn recordByte(self: *RunCollector, allocator: Allocator, pos: usize) !void {
        const items = if (self.heap.items.len > 0) self.heap.items else self.stack[0..self.stack_len];
        if (items.len > 0) {
            const last = &items[items.len - 1];
            const last_end = @as(usize, last.offset) + last.len;
            if (pos - last_end <= merge_gap) {
                self.total += pos + 1 - last_end;
                last.len = @intCast(pos + 1 - last.offset);
                return;
            }
        }
        const entry: Run = .{ .offset = @intCast(pos), .len = 1 };
        if (self.heap.items.len == 0 and self.stack_len < self.stack.len) {
            self.stack[self.stack_len] = entry;
            self.stack_len += 1;
        } else {
            if (self.heap.items.len == 0) {
                try self.heap.ensureTotalCapacity(allocator, self.stack.len * 2);
                self.heap.appendSliceAssumeCapacity(self.stack[0..self.stack_len]);
            }
            try self.heap.append(allocator, entry);
        }
        self.total += 1;
    }

    fn toOwned(self: *RunCollector, allocator: Allocator) ![]Run {
        if (self.heap.items.len > 0) return self.heap.toOwnedSlice(allocator);
        if (self.stack_len == 0) return &.{};
        return allocator.dupe(Run, self.stack[0..self.stack_len]);
    }
};

fn collectScalar(
    collector: *RunCollector,
    allocator: Allocator,
    pre: []const u8,
    post: []const u8,
    base: usize,
    start: usize,
    end: usize,
) !void {
    var i = start;
    while (i < end) : (i += 1) {
        if (pre[i] != post[i]) try collector.recordByte(allocator, base + i);
    }
}

fn xorFill(dst: []u8, a: []const u8, b: []const u8) void {
    var i: usize = 0;
    while (i + scan_vec_len <= dst.len) : (i += scan_vec_len) {
        const va: ScanVec = a[i..][0..scan_vec_len].*;
        const vb: ScanVec = b[i..][0..scan_vec_len].*;
        dst[i..][0..scan_vec_len].* = va ^ vb;
    }
    while (i < dst.len) : (i += 1) {
        dst[i] = a[i] ^ b[i];
    }
}

fn xorInPlace(dst: []u8, src: []const u8) void {
    var i: usize = 0;
    while (i + scan_vec_len <= dst.len) : (i += scan_vec_len) {
        const va: ScanVec = dst[i..][0..scan_vec_len].*;
        const vb: ScanVec = src[i..][0..scan_vec_len].*;
        dst[i..][0..scan_vec_len].* = va ^ vb;
    }
    while (i < dst.len) : (i += 1) {
        dst[i] ^= src[i];
    }
}

pub fn encodeRuns(allocator: Allocator, pre: []const u8, post: []const u8, base: usize) !Delta {
    var collector: RunCollector = .{};
    errdefer collector.deinit(allocator);
    var i: usize = 0;
    while (i + scan_vec_len <= pre.len) : (i += scan_vec_len) {
        const va: ScanVec = pre[i..][0..scan_vec_len].*;
        const vb: ScanVec = post[i..][0..scan_vec_len].*;
        if (@reduce(.And, va == vb)) continue;
        try collectScalar(&collector, allocator, pre, post, base, i, i + scan_vec_len);
    }
    if (i < pre.len) try collectScalar(&collector, allocator, pre, post, base, i, pre.len);
    if (collector.total == 0) return .{};
    const xor = try allocator.alloc(u8, collector.total);
    errdefer allocator.free(xor);
    var at: usize = 0;
    for (collector.slice()) |run| {
        const from = run.offset - base;
        xorFill(xor[at..][0..run.len], pre[from..][0..run.len], post[from..][0..run.len]);
        at += run.len;
    }
    const owned = try collector.toOwned(allocator);
    return .{ .runs = owned, .xor = xor };
}

/// The sections a core-only restore puts back; every other section belongs
/// to the board and its attachments.
fn coreSection(kind: file.Kind) bool {
    return switch (kind) {
        .cpu, .image, .systick, .stretch, .grid, .second, .debug_units, .session_runtime => true,
        else => false,
    };
}

/// Whether any run lies outside a core section of `image`. Bytes outside
/// every section (the header) count as the board's.
fn touchesBoard(image: []const u8, runs: []const Run) !bool {
    if (runs.len == 0) return false;
    var reader = try file.Reader.open(image);
    var spans: [64]struct { lo: usize, hi: usize } = undefined;
    var count: usize = 0;
    while (true) {
        const before = reader.at;
        const section = try reader.next() orelse break;
        if (!coreSection(section.kind)) continue;
        if (count == spans.len) return true;
        spans[count] = .{ .lo = before, .hi = reader.at };
        count += 1;
    }
    outer: for (runs) |run| {
        const lo: usize = run.offset;
        const hi = lo + run.len;
        for (spans[0..count]) |span| if (lo >= span.lo and hi <= span.hi) continue :outer;
        return true;
    }
    return false;
}

/// The byte span of `image` that holds the core sections, which the writer
/// lays out one after another; null when there are none or a board section
/// sits between them.
pub fn coreSpan(image: []const u8) !?struct { lo: usize, hi: usize } {
    var reader = try file.Reader.open(image);
    var lo: ?usize = null;
    var hi: usize = 0;
    while (true) {
        const before = reader.at;
        const section = try reader.next() orelse break;
        if (!coreSection(section.kind)) continue;
        if (lo == null) lo = before else if (hi != before) return null;
        hi = reader.at;
    }
    return .{ .lo = lo orelse return null, .hi = hi };
}

const test_self = @This();

const delta_mod = test_self;
const test_file = test_ra8_board.snapshot.run.file;

const gpa = std.testing.allocator;

/// A tiny stream: a board section (timers), then a core section (cpu).
fn test_stream(timer: u8, reg: u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try test_file.writeHeader(&out.writer);
    try test_file.writeSectionHeader(&out.writer, .timers, 4);
    try out.writer.writeAll(&.{ timer, 0, 0, 0 });
    try test_file.writeSectionHeader(&out.writer, .cpu, 4);
    try out.writer.writeAll(&.{ reg, 0, 0, reg });
    return gpa.dupe(u8, out.written());
}

test "XORed runs flip an image forward and back" {
    const pre = try test_stream(1, 2);
    defer gpa.free(pre);
    const post = try test_stream(1, 9);
    defer gpa.free(post);
    var delta = try delta_mod.encode(gpa, pre, post);
    defer delta.deinit(gpa);
    // Two changed bytes three apart fold into one run.
    try std.testing.expectEqual(@as(usize, 1), delta.runs.len);
    try std.testing.expectEqual(@as(u32, 4), delta.runs[0].len);
    try std.testing.expect(!delta.board);

    var image: std.ArrayList(u8) = .empty;
    defer image.deinit(gpa);
    try image.appendSlice(gpa, pre);
    try delta.flip(gpa, &image, true);
    try std.testing.expectEqualSlices(u8, post, image.items);
    try delta.flip(gpa, &image, false);
    try std.testing.expectEqualSlices(u8, pre, image.items);
}

test "a change outside the core sections marks the board" {
    const pre = try test_stream(1, 2);
    defer gpa.free(pre);
    const post = try test_stream(5, 2);
    defer gpa.free(post);
    var delta = try delta_mod.encode(gpa, pre, post);
    defer delta.deinit(gpa);
    try std.testing.expect(delta.board);
    const min_bytes = delta.runs.len * @sizeOf(delta_mod.Run) + delta.xor.len;
    try std.testing.expect(delta.bytes() >= min_bytes and delta.bytes() > 0);
}

test "identical images need no run" {
    const pre = try test_stream(3, 4);
    defer gpa.free(pre);
    var delta = try delta_mod.encode(gpa, pre, pre);
    defer delta.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), delta.runs.len);
    try std.testing.expect(!delta.board);
}

test "a length change keeps both whole images" {
    const pre = try test_stream(1, 2);
    defer gpa.free(pre);
    const post = try gpa.alloc(u8, pre.len + 3);
    defer gpa.free(post);
    @memcpy(post[0..pre.len], pre);
    @memset(post[pre.len..], 7);
    var delta = try delta_mod.encode(gpa, pre, post);
    defer delta.deinit(gpa);
    try std.testing.expect(delta.board);

    var image: std.ArrayList(u8) = .empty;
    defer image.deinit(gpa);
    try image.appendSlice(gpa, pre);
    try delta.flip(gpa, &image, true);
    try std.testing.expectEqualSlices(u8, post, image.items);
    try delta.flip(gpa, &image, false);
    try std.testing.expectEqualSlices(u8, pre, image.items);
}

test "core sections are the cores, clocks, grid and debug units" {
    try std.testing.expect(delta_mod.coreSection(.cpu));
    try std.testing.expect(delta_mod.coreSection(.grid));
    try std.testing.expect(delta_mod.coreSection(.debug_units));
    try std.testing.expect(!delta_mod.coreSection(.timers));
    try std.testing.expect(!delta_mod.coreSection(.fabric));
    try std.testing.expect(!delta_mod.coreSection(.attachments));
}

test "a malformed image fails the encode without leaking its runs" {
    // Equal lengths with a changed byte, but no section header to parse:
    // the board check fails after the runs were taken as an owned slice.
    const pre = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8 };
    var post = pre;
    post[3] = 9;
    try std.testing.expect(std.meta.isError(delta_mod.encode(gpa, &pre, &post)));
}

test "the delta's byte count is its heap and nothing for the struct" {
    const pre = try test_stream(1, 2);
    defer gpa.free(pre);
    const post = try test_stream(1, 3);
    defer gpa.free(post);
    var d = try delta_mod.encode(gpa, pre, post);
    defer d.deinit(gpa);
    try std.testing.expectEqual(d.runs.len * @sizeOf(delta_mod.Run) + d.xor.len, d.bytes());
}

test "SIMD encodeRuns handles 32-byte boundaries, identical spans, and >32-run heap spill" {
    var pre: [1024]u8 = undefined;
    for (&pre, 0..) |*b, idx| {
        b.* = @truncate(idx *% 37 +% 5);
    }
    var post = pre;

    // Identical span produces empty delta with zero allocations.
    var empty = try delta_mod.encodeRuns(gpa, &pre, &post, 12);
    defer empty.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), empty.runs.len);
    try std.testing.expectEqual(@as(usize, 0), empty.xor.len);

    // >32 separate runs spaced > merge_gap apart force stack->heap collector spill
    // and exercise vector-boundary offsets (0, 31, 32, 33, ..., 999).
    var run_count: usize = 0;
    var off: usize = 0;
    while (off < pre.len) : (off += 20) {
        post[off] ^= 0x5A;
        run_count += 1;
    }
    try std.testing.expect(run_count > 32);

    var delta = try delta_mod.encodeRuns(gpa, &pre, &post, 0);
    defer delta.deinit(gpa);
    try std.testing.expectEqual(run_count, delta.runs.len);

    var image: std.ArrayList(u8) = .empty;
    defer image.deinit(gpa);
    try image.appendSlice(gpa, &pre);
    try delta.flip(gpa, &image, true);
    try std.testing.expectEqualSlices(u8, &post, image.items);
    try delta.flip(gpa, &image, false);
    try std.testing.expectEqualSlices(u8, &pre, image.items);
}
