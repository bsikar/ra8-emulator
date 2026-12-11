//! Unit tests for ScrubCache, @r seek targets, and NavFeed zero-replay
//! semantic auto-tagging across CPU0 and CPU1.
const std = @import("std");

const ra8 = @import("ra8");

const feed_mod = ra8.session.history_nav_feed;
const nav_mod = ra8.session.history_nav_index;
const scrub_mod = ra8.session.history_scrub_cache;
const seek_target = ra8.session.history_seek_target;

const gpa = std.testing.allocator;

test "ScrubCache retains LRU bases, +/-32 deltas, and warm spans within budget" {
    var cache = scrub_mod.ScrubCache.init(gpa, 2, 1024 * 1024);
    defer cache.deinit();

    const obj1: [16]u8 = @splat(0x11);
    const obj2: [16]u8 = @splat(0x22);
    const obj3: [16]u8 = @splat(0x33);

    _ = try cache.putBase(1, obj1, .{ .branch = 0, .r = 100 }, "base-1");
    _ = try cache.putBase(2, obj2, .{ .branch = 0, .r = 200 }, "base-2");
    try std.testing.expect(cache.isWarm(.{ .branch = 0, .r = 68 }));
    try std.testing.expect(cache.isWarm(.{ .branch = 0, .r = 132 }));
    try std.testing.expect(!cache.isWarm(.{ .branch = 0, .r = 133 }));

    try std.testing.expect(try cache.recordDelta(obj1, .{ .branch = 0, .r = 112 }, 0x5, "micro-delta"));
    try std.testing.expect(!(try cache.recordDelta(obj1, .{ .branch = 0, .r = 140 }, 0x5, "too-far")));
    const delta = cache.findDelta(obj1, .{ .branch = 0, .r = 112 }) orelse return error.ExpectedDelta;
    try std.testing.expectEqualStrings("micro-delta", delta.bytes);

    // Touch obj1 so obj2 becomes the LRU victim when obj3 is inserted.
    _ = cache.get(obj1);
    _ = try cache.putBase(3, obj3, .{ .branch = 0, .r = 300 }, "base-3");
    try std.testing.expectEqual(@as(usize, 2), cache.entryCount());
    try std.testing.expect(cache.peek(obj1) != null);
    try std.testing.expect(cache.peek(obj2) == null);
    try std.testing.expect(cache.peek(obj3) != null);

    var spans: [4]scrub_mod.WarmSpan = undefined;
    const count = cache.warmSpans(0, &spans);
    try std.testing.expectEqual(@as(usize, 2), count);
    try std.testing.expectEqual(@as(u16, 1), spans[0].delta_count);
}

test "seek_target parses @r and @N shorthand round targets" {
    const a = try seek_target.parse("@r128");
    try std.testing.expectEqual(@as(u64, 128), a.position.position.r);
    try std.testing.expect(!a.position.branch_named);

    const b = try seek_target.parse("@42");
    try std.testing.expectEqual(@as(u64, 42), b.position.position.r);

    try std.testing.expectError(seek_target.Error.BadValue, seek_target.parse("@"));
}

test "NavFeed records CPU0 and CPU1 ISRs and auto-tags main, boot_done, tz_jump_ns, and fault" {
    var grid: ra8.chip.core.scheduler.State = .{
        .at = .{ .branch = 0, .r = 5, .phase = .cpu0, .o = 0, .gap = .retired },
    };
    var slots0: u64 = 10;
    var slots1: u64 = 7;
    var session: ra8.session.api.Session = .{
        .live = .{ .core = undefined, .machine = undefined, .index = 0, .boundary = null, .budget = 1000 },
        .grid = &grid,
    };
    var nav = nav_mod.NavIndex.init(gpa);
    defer nav.deinit();

    var cpu0: ra8.chip.core.cpu.cpu.Cpu = .{ .bus = undefined };
    cpu0.regs.pc = 0x0200_1004;
    cpu0.banked.current = .secure;

    var feed: feed_mod.NavFeed = .{
        .nav = &nav,
        .session = &session,
        .saved = &grid,
        .slots = &slots0,
        .slots1 = &slots1,
        .cpu0 = &cpu0,
        .main_extent = .{ .address = 0x0200_1000, .size = 0x40 },
        .was_secure = true,
    };
    defer feed.deinit();

    feed_mod.NavFeed.onRound(&feed, grid.at);
    try std.testing.expect(nav.getBookmark("main_entered") != null);
    try std.testing.expect(nav.getBookmark("boot_done") != null);
    try std.testing.expect(nav.getBookmark("tz_jump_ns") == null);

    // Transition Secure -> Non-Secure triggers tz_jump_ns.
    grid.at.r = 9;
    cpu0.banked.current = .non_secure;
    feed_mod.NavFeed.onRound(&feed, grid.at);
    try std.testing.expectEqual(@as(u64, 9), nav.getBookmark("tz_jump_ns").?.r);

    // CPU1 IRQ + CPU0 HardFault are both recorded with core attribution and fault auto-tag.
    const obs = feed.observer();
    obs.eventFn(obs.context, .{ .when = 10, .core = 1, .kind = .enter, .exception = 16 });
    obs.eventFn(obs.context, .{ .when = 11, .core = 0, .kind = .enter, .exception = 3 });
    try std.testing.expectEqual(@as(usize, 2), nav.isrTransitionCount());
    try std.testing.expectEqual(@as(u1, 1), nav.isr_transitions.items[0].core);
    try std.testing.expectEqual(@as(u1, 0), nav.isr_transitions.items[1].core);
    try std.testing.expect(nav.getBookmark("fault") != null);
}
