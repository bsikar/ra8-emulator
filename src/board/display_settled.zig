//! Shared settled detection for GLCDC scans and e-ink LUT completion.
const std = @import("std");

const Panel = @import("ra8_components").eink.Panel;

pub const Detector = struct {
    allocator: std.mem.Allocator,
    window_ns: u64 = 50_000_000,
    previous: ?[]u32 = null,
    width: u32 = 0,
    height: u32 = 0,
    changed_at: ?u64 = null,
    emitted: bool = false,
    eink_settled: u32 = 0,

    pub fn deinit(self: *Detector) void {
        if (self.previous) |pixels| self.allocator.free(pixels);
    }

    /// The first unchanged scan after a change starts the virtual-time window.
    pub fn observeFrame(self: *Detector, width: u32, height: u32, pixels: []const u32, now: u64) !bool {
        const count = std.math.mul(usize, width, height) catch return error.BadShape;
        if (width == 0 or height == 0 or pixels.len != count) return error.BadShape;
        const same = self.previous != null and self.width == width and self.height == height and
            sameImage(self.previous.?, pixels);
        if (!same) {
            const copy = try self.allocator.dupe(u32, pixels);
            if (self.previous) |old| self.allocator.free(old);
            self.previous = copy;
            self.width = width;
            self.height = height;
            self.changed_at = now;
            self.emitted = false;
            return false;
        }
        const since = self.changed_at orelse now;
        if (!self.emitted and now -| since >= self.window_ns) {
            self.emitted = true;
            return true;
        }
        return false;
    }

    /// E-ink settles only after the LUT count advances and the film is idle.
    pub fn observeEink(self: *Detector, panel: *const Panel) bool {
        if (panel.film.settled == self.eink_settled) return false;
        self.eink_settled = panel.film.settled;
        return !panel.film.busy();
    }

    pub fn resetWait(_: *Detector) void {}
};

fn sameImage(previous: []const u32, current: []const u32) bool {
    if (previous.len != current.len) return false;
    for (previous, current) |before, after| {
        if (before & 0x00FF_FFFF != after & 0x00FF_FFFF) return false;
    }
    return true;
}

test "display_settled observeFrame validates shape, ignores alpha, and settles after window" {
    var det = Detector{ .allocator = std.testing.allocator, .window_ns = 100 };
    defer det.deinit();

    const frame_a = [_]u32{ 0x0011_2233, 0x0044_5566 };
    const frame_a_alpha = [_]u32{ 0xFF11_2233, 0xAA44_5566 };
    const frame_b = [_]u32{ 0x0011_2233, 0x0077_8899 };

    try std.testing.expectError(error.BadShape, det.observeFrame(0, 2, &frame_a, 0));
    try std.testing.expectError(error.BadShape, det.observeFrame(2, 2, &frame_a, 0));
    try std.testing.expectError(error.BadShape, det.observeFrame(std.math.maxInt(u32), std.math.maxInt(u32), &frame_a, 0));

    // Initial change does not settle.
    try std.testing.expect(!try det.observeFrame(2, 1, &frame_a, 10));
    // Unchanged RGB (different alpha) before window_ns does not settle.
    try std.testing.expect(!try det.observeFrame(2, 1, &frame_a_alpha, 109));
    // At window_ns -> settles once.
    try std.testing.expect(try det.observeFrame(2, 1, &frame_a_alpha, 110));
    // Already emitted -> stays false until frame changes.
    try std.testing.expect(!try det.observeFrame(2, 1, &frame_a_alpha, 250));
    // New frame resets emission window.
    try std.testing.expect(!try det.observeFrame(2, 1, &frame_b, 300));
    try std.testing.expect(try det.observeFrame(2, 1, &frame_b, 400));
}

test "display_settled observeFrame preserves prior frame without double-free on OOM" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 1 });
    var det = Detector{ .allocator = failing.allocator(), .window_ns = 50 };
    defer det.deinit();

    const frame_a = [_]u32{ 0x0011_2233, 0x0044_5566 };
    const frame_b = [_]u32{ 0x0099_AABB, 0x00CC_DDEE };

    try std.testing.expect(!try det.observeFrame(2, 1, &frame_a, 10));
    // Second allocation fails; prior frame must stay intact so deinit never double-frees.
    try std.testing.expectError(error.OutOfMemory, det.observeFrame(2, 1, &frame_b, 20));
    try std.testing.expectEqualSlices(u32, &frame_a, det.previous.?);
    try std.testing.expect(try det.observeFrame(2, 1, &frame_a, 60));
}
