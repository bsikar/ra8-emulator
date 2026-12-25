//! The bridge's two dealings with the application's record of host frames
//! (hold.zig `Landing`): telling it the frames a call put on the queue, and,
//! while traffic is held, landing the frames it has recorded for the call.
const std = @import("std");

const frame = @import("frame.zig");
const hold = @import("hold.zig");
const queue_mod = @import("queue.zig");

const Queue = queue_mod.Queue;

/// A call of `site` began. Counts it for the record. Returns whether host
/// traffic is held; held, the recorded frames due for the call land on
/// `queue` instead of a host socket being touched.
pub fn enter(landing: ?hold.Landing, held_by: ?hold.Hold, queue: *Queue, site: hold.Site) bool {
    if (landing) |l| l.enterFn(l.context, site);
    const by = held_by orelse return false;
    if (!by.heldFn(by.context)) return false;
    const l = landing orelse return true;
    var bytes: [frame.max_payload]u8 = undefined;
    while (l.dueFn(l.context, site, &bytes)) |due| {
        if (due.len > bytes.len or !push(queue, bytes[0..due.len])) {
            l.failFn(l.context);
            break;
        }
    }
    return true;
}

/// Tells the record about the frames a call put on `queue` after its first
/// `before`, in order.
/// Returns the queue's length, the next call's `before`.
pub fn report(landing: ?hold.Landing, queue: *Queue, before: usize, site: hold.Site, kind: hold.Kind) usize {
    const l = landing orelse return queue.len;
    var index = before;
    while (index < queue.len) : (index += 1) {
        const parsed = frame.parse(&queue.slots[(queue.head + index) % queue.slots.len]) catch continue;
        l.landedFn(l.context, site, kind, parsed.payload);
    }
    return queue.len;
}

fn push(queue: *Queue, ethernet: []const u8) bool {
    var hosted: [frame.frame_size]u8 = undefined;
    frame.build(&hosted, .{ .interface = .sta, .if_num = 0 }, ethernet) catch return false;
    return queue.push(&hosted);
}

const Record = struct {
    entered: u32 = 0,
    told: u32 = 0,
    due: u32 = 2,
    failed: bool = false,
    is_held: bool = true,

    fn enter(context: *anyopaque, _: hold.Site) void {
        const self: *Record = @ptrCast(@alignCast(context));
        self.entered += 1;
    }
    fn landed(context: *anyopaque, _: hold.Site, _: hold.Kind, bytes: []const u8) void {
        const self: *Record = @ptrCast(@alignCast(context));
        self.told += @intCast(bytes.len);
    }
    fn next(context: *anyopaque, _: hold.Site, out: []u8) ?hold.Due {
        const self: *Record = @ptrCast(@alignCast(context));
        if (self.due == 0) return null;
        self.due -= 1;
        @memset(out[0..3], 0xAB);
        return .{ .kind = .bytes, .len = 3 };
    }
    fn fail(context: *anyopaque) void {
        const self: *Record = @ptrCast(@alignCast(context));
        self.failed = true;
    }
    fn heldNow(context: *anyopaque) bool {
        const self: *Record = @ptrCast(@alignCast(context));
        return self.is_held;
    }
    fn port(self: *Record) hold.Landing {
        return .{ .context = self, .enterFn = Record.enter, .landedFn = landed, .dueFn = next, .failFn = fail };
    }
    fn hold_(self: *Record) hold.Hold {
        return .{ .context = self, .heldFn = heldNow };
    }
};

test "held traffic lands the recorded frames on the queue and reports the call" {
    var record: Record = .{};
    var q: Queue = .{};
    try std.testing.expect(enter(record.port(), record.hold_(), &q, .poll));
    try std.testing.expectEqual(@as(u32, 1), record.entered);
    try std.testing.expectEqual(@as(usize, 2), q.len);
    var out: [frame.frame_size]u8 = undefined;
    try std.testing.expect(q.pop(&out));
    try std.testing.expectEqualSlices(u8, &.{ 0xAB, 0xAB, 0xAB }, (try frame.parse(&out)).payload);
}

test "traffic that is not held lands nothing and a missing record is the same as none" {
    var record: Record = .{ .is_held = false };
    var q: Queue = .{};
    try std.testing.expect(!enter(record.port(), record.hold_(), &q, .forward));
    try std.testing.expect(q.isEmpty());
    try std.testing.expect(!enter(null, null, &q, .forward));
    record.is_held = true;
    try std.testing.expect(enter(null, record.hold_(), &q, .forward));
    try std.testing.expect(q.isEmpty());
}

test "a frame the full queue cannot take is reported" {
    var record: Record = .{ .due = 10 };
    var q: Queue = .{};
    try std.testing.expect(enter(record.port(), record.hold_(), &q, .poll));
    try std.testing.expect(record.failed);
    try std.testing.expectEqual(@as(usize, queue_mod.capacity), q.len);
}

test "the frames a call put on the queue are told to the record from the mark" {
    var record: Record = .{ .is_held = false };
    var q: Queue = .{};
    var item: [frame.frame_size]u8 = undefined;
    try frame.build(&item, .{ .interface = .sta, .if_num = 0 }, "abcd");
    try std.testing.expect(q.push(&item));
    const mark = q.len;
    try frame.build(&item, .{ .interface = .sta, .if_num = 0 }, "xy");
    try std.testing.expect(q.push(&item));
    try std.testing.expectEqual(@as(usize, 2), report(record.port(), &q, mark, .poll, .answer));
    try std.testing.expectEqual(@as(u32, 2), record.told);
}

test "an oversize recorded frame length triggers failFn instead of slicing out of bounds" {
    const Oversize = struct {
        failed: bool = false,
        fn onEnter(_: *anyopaque, _: hold.Site) void {}
        fn onLanded(_: *anyopaque, _: hold.Site, _: hold.Kind, _: []const u8) void {}
        fn onDue(_: *anyopaque, _: hold.Site, _: []u8) ?hold.Due {
            return .{ .kind = .bytes, .len = frame.max_payload + 1 };
        }
        fn onFail(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.failed = true;
        }
        fn onHeld(_: *anyopaque) bool {
            return true;
        }
    };
    var ov: Oversize = .{};
    var q: Queue = .{};
    const l: hold.Landing = .{
        .context = &ov,
        .enterFn = Oversize.onEnter,
        .landedFn = Oversize.onLanded,
        .dueFn = Oversize.onDue,
        .failFn = Oversize.onFail,
    };
    const h: hold.Hold = .{ .context = &ov, .heldFn = Oversize.onHeld };
    try std.testing.expect(enter(l, h, &q, .poll));
    try std.testing.expect(ov.failed);
    try std.testing.expect(q.isEmpty());
}
