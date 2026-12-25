//! Compositor worker: drains tasks from the frame queue, runs pure composition
//! over private value copies, converts to grayscale, and produces compressed
//! keyframe and delta crop records for the frame sink (milestone M7).
//!
//! Operates strictly on value copies; never touches the guest or session.
const std = @import("std");

const glcdc_mod = @import("ra8_chip").periph.glcdc;
const pdctr = @import("ra8_chip").periph.pdctr;
const prcr = @import("ra8_chip").periph.prcr;

const frame_crop = @import("frame_crop.zig");
const frame_queue = @import("frame_queue.zig");
const frame_types = @import("frame_types.zig");
const Guest = @import("ra8_chip").core.cpu.memory.guest.Guest;
const Store = @import("ra8_chip").core.cpu.memory.store.Store;

pub const Task = frame_queue.Task;
pub const Queue = frame_queue.Queue;
pub const FrameRecord = frame_types.FrameRecord;
pub const FrameSink = frame_types.FrameSink;
pub const Rect = frame_types.Rect;

const PlaneReader = struct {
    planes: [2]PlaneMapping = undefined,
    count: usize = 0,

    const PlaneMapping = struct {
        base: u32,
        len: usize,
        data: []const u8,
    };

    fn read(ctx: *anyopaque, address: u32, into: []u8) error{Unmapped}!void {
        const self: *const PlaneReader = @ptrCast(@alignCast(ctx));
        for (self.planes[0..self.count]) |m| {
            if (address >= m.base and @as(u64, address) + into.len <= @as(u64, m.base) + m.len) {
                const off = address - m.base;
                @memcpy(into, m.data[off .. off + into.len]);
                return;
            }
        }
        return error.Unmapped;
    }
};

pub const CompositorWorker = struct {
    allocator: std.mem.Allocator,
    queue: *Queue,
    sink: ?FrameSink = null,
    current_epoch: u64 = 0,

    dummy_store: Store = .{},
    scratch_argb: std.ArrayListUnmanaged(u32) = .empty,
    scratch_gray: std.ArrayListUnmanaged(u8) = .empty,

    keyframe_gray: std.ArrayListUnmanaged(u8) = .empty,
    keyframe_width: u32 = 0,
    keyframe_height: u32 = 0,

    thread: ?std.Thread = null,
    running: std.atomic.Value(bool) = .init(false),
    errors: std.atomic.Value(u64) = .init(0),

    pub fn init(allocator: std.mem.Allocator, queue: *Queue, sink: ?FrameSink) CompositorWorker {
        return .{
            .allocator = allocator,
            .queue = queue,
            .sink = sink,
        };
    }

    pub fn deinit(self: *CompositorWorker) void {
        self.stop();
        self.scratch_argb.deinit(self.allocator);
        self.scratch_gray.deinit(self.allocator);
        self.keyframe_gray.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn start(self: *CompositorWorker) !void {
        if (self.running.load(.acquire)) return;
        self.running.store(true, .release);
        errdefer self.running.store(false, .release);
        self.thread = try std.Thread.spawn(.{}, threadEntry, .{self});
    }

    pub fn stop(self: *CompositorWorker) void {
        if (!self.running.swap(false, .acq_rel)) return;
        self.queue.close();
        if (self.thread) |th| {
            th.join();
            self.thread = null;
        }
    }

    pub fn errorCount(self: *const CompositorWorker) u64 {
        return self.errors.load(.acquire);
    }

    fn threadEntry(self: *CompositorWorker) void {
        while (self.queue.pop()) |task| {
            var t = task;
            defer t.deinit(self.allocator);
            self.processTask(&t) catch {
                _ = self.errors.fetchAdd(1, .monotonic);
            };
        }
    }

    /// Process one task if available without blocking. Returns true if a task was processed.
    pub fn step(self: *CompositorWorker) !bool {
        var task = self.queue.tryPop() orelse return false;
        defer task.deinit(self.allocator);
        try self.processTask(&task);
        return true;
    }

    /// Synchronously process all currently queued tasks until queue is empty.
    pub fn drain(self: *CompositorWorker) !usize {
        var count: usize = 0;
        while (try self.step()) {
            count += 1;
        }
        return count;
    }

    fn processTask(self: *CompositorWorker, task: *Task) !void {
        if (task.epoch < self.current_epoch) return;

        if (task.kind == .regenerate_by_replay) {
            try self.emitRegenerate(task);
            return;
        }

        try self.renderTask(task);
    }

    fn emitRegenerate(self: *CompositorWorker, task: *const Task) !void {
        self.keyframe_gray.clearRetainingCapacity();
        self.keyframe_width = 0;
        self.keyframe_height = 0;

        var record = FrameRecord{
            .header = .{
                .magic = frame_types.magic,
                .version = frame_types.version,
                .kind = .regenerate_by_replay,
                .position = task.position,
                .virtual_ns = task.virtual_ns,
                .width = @intCast(task.width),
                .height = @intCast(task.height),
                .rect = .{ .x = 0, .y = 0, .width = @intCast(task.width), .height = @intCast(task.height) },
                .uncompressed_len = 0,
                .compressed_len = 0,
                .crc32c = 0,
            },
            .payload = &.{},
        };
        defer record.deinit(self.allocator);

        if (self.sink) |s| try s.writeFrame(&record);
    }

    fn renderTask(self: *CompositorWorker, task: *const Task) !void {
        const pixel_count = @as(usize, task.width) * task.height;
        if (pixel_count == 0) return;

        try self.scratch_argb.resize(self.allocator, pixel_count);
        try self.scratch_gray.resize(self.allocator, pixel_count);

        var source = task.source;
        var reader = PlaneReader{};
        if (task.layer_bytes) |bytes| {
            var offset: usize = 0;
            const plane_count = @min(source.count, @min(source.planes.len, reader.planes.len));
            source.count = plane_count;
            for (source.planes[0..plane_count]) |plane| {
                const len = std.math.mul(usize, @as(usize, plane.shape.height), plane.shape.stride) catch break;
                if (len > bytes.len - offset) break;
                reader.planes[reader.count] = .{
                    .base = plane.shape.base,
                    .len = len,
                    .data = bytes[offset .. offset + len],
                };
                reader.count += 1;
                offset += len;
            }
            source.memory = Guest{
                .store = &self.dummy_store,
                .read_fn = PlaneReader.read,
                .read_ctx = &reader,
            };
        } else {
            source.memory = Guest{ .store = &self.dummy_store };
        }

        const res = glcdc_mod.pure.composite(&task.glcdc, source, task.powered, self.scratch_argb.items);
        switch (res) {
            .picture => {},
            .refused => return,
        }

        frame_crop.toGray(self.scratch_argb.items, self.scratch_gray.items);

        const is_key = (task.kind == .keyframe or
            self.keyframe_gray.items.len != pixel_count or
            self.keyframe_width != task.width or
            self.keyframe_height != task.height);

        if (is_key) {
            try self.emitKeyframe(task, pixel_count);
        } else {
            try self.emitDelta(task);
        }
    }

    fn emitKeyframe(self: *CompositorWorker, task: *const Task, pixel_count: usize) !void {
        try self.keyframe_gray.resize(self.allocator, pixel_count);
        @memcpy(self.keyframe_gray.items, self.scratch_gray.items);
        self.keyframe_width = task.width;
        self.keyframe_height = task.height;

        const compressed = try frame_crop.compress(self.allocator, self.scratch_gray.items);
        const uncompressed_u32 = std.math.cast(u32, pixel_count) orelse {
            self.allocator.free(compressed);
            return error.FrameTooLarge;
        };
        const compressed_u32 = std.math.cast(u32, compressed.len) orelse {
            self.allocator.free(compressed);
            return error.FrameTooLarge;
        };
        var record = FrameRecord{
            .header = .{
                .magic = frame_types.magic,
                .version = frame_types.version,
                .kind = .keyframe,
                .position = task.position,
                .virtual_ns = task.virtual_ns,
                .width = task.width,
                .height = task.height,
                .rect = .{ .x = 0, .y = 0, .width = task.width, .height = task.height },
                .uncompressed_len = uncompressed_u32,
                .compressed_len = compressed_u32,
                .crc32c = frame_types.FrameHeader.computeCrc(compressed),
            },
            .payload = compressed,
        };
        defer record.deinit(self.allocator);

        if (self.sink) |s| try s.writeFrame(&record);
    }

    fn emitDelta(self: *CompositorWorker, task: *const Task) !void {
        const maybe_diff = frame_crop.diffBox(self.keyframe_gray.items, self.scratch_gray.items, task.width);
        const rect = maybe_diff orelse Rect{ .x = 0, .y = 0, .width = 0, .height = 0 };

        var compressed: []const u8 = &.{};
        if (rect.width > 0 and rect.height > 0) {
            const crop_len = @as(usize, rect.width) * rect.height;
            const crop_buf = try self.allocator.alloc(u8, crop_len);
            defer self.allocator.free(crop_buf);
            frame_crop.extractCrop(self.scratch_gray.items, task.width, rect, crop_buf);
            compressed = try frame_crop.compress(self.allocator, crop_buf);
        }

        const compressed_u32 = std.math.cast(u32, compressed.len) orelse {
            if (compressed.len > 0) self.allocator.free(compressed);
            return error.FrameTooLarge;
        };
        var record = FrameRecord{
            .header = .{
                .magic = frame_types.magic,
                .version = frame_types.version,
                .kind = .delta,
                .position = task.position,
                .virtual_ns = task.virtual_ns,
                .width = task.width,
                .height = task.height,
                .rect = rect,
                .uncompressed_len = @as(u32, rect.width) * rect.height,
                .compressed_len = compressed_u32,
                .crc32c = if (compressed.len > 0) frame_types.FrameHeader.computeCrc(compressed) else 0,
            },
            .payload = compressed,
        };
        defer record.deinit(self.allocator);

        if (self.sink) |s| try s.writeFrame(&record);
    }
};

const TestSink = struct {
    kinds: [8]frame_types.FrameKind = undefined,
    rects: [8]Rect = undefined,
    payload_lens: [8]usize = undefined,
    crcs: [8]u32 = undefined,
    count: usize = 0,

    fn asSink(self: *TestSink) FrameSink {
        return .{ .ctx = self, .writeFrameFn = writeFn };
    }

    fn writeFn(ctx: *anyopaque, record: *const FrameRecord) anyerror!void {
        const self: *TestSink = @ptrCast(@alignCast(ctx));
        if (self.count < self.kinds.len) {
            self.kinds[self.count] = record.header.kind;
            self.rects[self.count] = record.header.rect;
            self.payload_lens[self.count] = record.payload.len;
            self.crcs[self.count] = record.header.crc32c;
            self.count += 1;
        }
    }
};

fn testBackdropGlcdc(domain: *const pdctr.Pdctr) glcdc_mod.Glcdc {
    var g = glcdc_mod.Glcdc.init(domain);
    g.registers[glcdc_mod.off.bg_en / 4] = glcdc_mod.field.bg_en;
    g.system.panel_clk = glcdc_mod.sys.clock.enable;
    return g;
}

test "PlaneReader serves in-bounds plane slices and rejects cross-boundary or unmapped reads" {
    const p0 = [_]u8{ 0x10, 0x20, 0x30, 0x40 };
    const p1 = [_]u8{ 0xAA, 0xBB };
    var reader: PlaneReader = .{
        .planes = .{
            .{ .base = 0x2000_0000, .len = p0.len, .data = &p0 },
            .{ .base = 0x2000_1000, .len = p1.len, .data = &p1 },
        },
        .count = 2,
    };
    var out: [2]u8 = undefined;
    try PlaneReader.read(&reader, 0x2000_0001, &out);
    try std.testing.expectEqualSlices(u8, &.{ 0x20, 0x30 }, &out);
    try PlaneReader.read(&reader, 0x2000_1000, &out);
    try std.testing.expectEqualSlices(u8, &.{ 0xAA, 0xBB }, &out);
    try std.testing.expectError(error.Unmapped, PlaneReader.read(&reader, 0x2000_0003, &out));
    try std.testing.expectError(error.Unmapped, PlaneReader.read(&reader, 0x3000_0000, &out));
}

test "CompositorWorker skips stale epochs, handles zero dims, and emits regenerate markers" {
    const alloc = std.testing.allocator;
    var queue = Queue.init(std.testing.io, alloc, 128 * 1024);
    defer queue.deinit();
    var sink: TestSink = .{};
    var worker = CompositorWorker.init(alloc, &queue, sink.asSink());
    defer worker.deinit();
    worker.current_epoch = 5;

    try std.testing.expect(!(try worker.step()));
    try std.testing.expectEqual(@as(usize, 0), try worker.drain());

    const pos: frame_types.Position = .{ .branch = 1, .r = 1, .phase = .cpu0, .o = 0, .gap = .retired };
    // Stale epoch is ignored.
    try queue.push(.{
        .kind = .regenerate_by_replay,
        .position = pos,
        .virtual_ns = 10,
        .width = 4,
        .height = 4,
        .epoch = 4,
    });
    // Zero-dimension render task is a no-op.
    try queue.push(.{
        .kind = .keyframe,
        .position = pos,
        .virtual_ns = 20,
        .width = 0,
        .height = 4,
        .epoch = 5,
    });
    // Current-epoch regenerate emits an empty-payload marker.
    try queue.push(.{
        .kind = .regenerate_by_replay,
        .position = pos,
        .virtual_ns = 30,
        .width = 8,
        .height = 6,
        .epoch = 5,
    });

    try std.testing.expectEqual(@as(usize, 3), try worker.drain());
    try std.testing.expectEqual(@as(usize, 1), sink.count);
    try std.testing.expectEqual(frame_types.FrameKind.regenerate_by_replay, sink.kinds[0]);
    try std.testing.expectEqual(@as(usize, 0), sink.payload_lens[0]);
    try std.testing.expectEqual(@as(u32, 0), sink.crcs[0]);
    try std.testing.expectEqual(@as(u16, 8), sink.rects[0].width);
    try std.testing.expectEqual(@as(u16, 6), sink.rects[0].height);
}

test "CompositorWorker emits keyframe, empty delta, dirty delta, and clamps malformed plane counts" {
    const alloc = std.testing.allocator;
    var queue = Queue.init(std.testing.io, alloc, 256 * 1024);
    defer queue.deinit();
    var sink: TestSink = .{};
    var worker = CompositorWorker.init(alloc, &queue, sink.asSink());
    defer worker.deinit();

    var guard: prcr.Prcr = .{};
    var domain = pdctr.Pdctr.init(&guard, .graphics);
    domain.held = 0;

    const pos: frame_types.Position = .{ .branch = 1, .r = 2, .phase = .cpu0, .o = 0, .gap = .retired };
    const glcdc = testBackdropGlcdc(&domain);
    const src_a: glcdc_mod.mix.Source = .{
        .memory = .{ .store = &worker.dummy_store },
        .width = 4,
        .height = 4,
        .background = 0x0010_2030,
        .count = 0,
    };
    const src_b: glcdc_mod.mix.Source = .{
        .memory = .{ .store = &worker.dummy_store },
        .width = 4,
        .height = 4,
        .background = 0x00F0_F0F0,
        .count = 0,
    };

    try queue.push(.{ .kind = .keyframe, .position = pos, .virtual_ns = 1, .width = 4, .height = 4, .glcdc = glcdc, .source = src_a, .powered = true });
    try queue.push(.{ .kind = .delta, .position = pos, .virtual_ns = 2, .width = 4, .height = 4, .glcdc = glcdc, .source = src_a, .powered = true });
    try queue.push(.{ .kind = .delta, .position = pos, .virtual_ns = 3, .width = 4, .height = 4, .glcdc = glcdc, .source = src_b, .powered = true });

    // Oversized source.count with truncated layer_bytes must not panic OOB.
    var bad_src = src_a;
    bad_src.count = 99;
    bad_src.planes[0].shape.base = 0x2000_0000;
    bad_src.planes[0].shape.height = 4;
    bad_src.planes[0].shape.stride = 16;
    bad_src.planes[1] = bad_src.planes[0];
    const tiny_buf = try alloc.alloc(u8, 4);
    try queue.push(.{
        .kind = .delta,
        .position = pos,
        .virtual_ns = 4,
        .width = 4,
        .height = 4,
        .glcdc = glcdc,
        .source = bad_src,
        .powered = false,
        .layer_bytes = tiny_buf,
    });

    try std.testing.expectEqual(@as(usize, 4), try worker.drain());
    try std.testing.expectEqual(@as(usize, 3), sink.count);
    try std.testing.expectEqual(frame_types.FrameKind.keyframe, sink.kinds[0]);
    try std.testing.expect(sink.payload_lens[0] > 0);
    try std.testing.expectEqual(frame_types.FrameKind.delta, sink.kinds[1]);
    try std.testing.expectEqual(@as(u16, 0), sink.rects[1].width);
    try std.testing.expectEqual(@as(usize, 0), sink.payload_lens[1]);
    try std.testing.expectEqual(frame_types.FrameKind.delta, sink.kinds[2]);
    try std.testing.expectEqual(@as(u16, 4), sink.rects[2].width);
    try std.testing.expect(sink.payload_lens[2] > 0);
    try std.testing.expect(sink.crcs[2] != 0);
}
