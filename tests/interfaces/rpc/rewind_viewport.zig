//! Integration tests for incremental CoW restore, lightweight bookmark_set,
//! decoupled bare-metal exception watching, and batched rewind_viewport_query.
const std = @import("std");

const ra8 = @import("ra8");
const rig = @import("../../session/history/window_rig.zig");

const nav_handlers = ra8.rpc.session.nav_handlers;
const setup = ra8.rpc.served_setup;
const transport = ra8.session.transport;
const viewport = ra8.rpc.session.rewind_viewport;
const viewport_wire = ra8.rpc.session.rewind_viewport_wire;

const gpa = std.testing.allocator;

const FakeWall = struct {
    now_ns: u64 = 0,

    fn now(context: *anyopaque) u64 {
        const self: *FakeWall = @ptrCast(@alignCast(context));
        self.now_ns += 1_000_000;
        return self.now_ns;
    }

    fn wall(self: *FakeWall) transport.Wall {
        return .{ .context = self, .nowFn = now };
    }
};

test "rewind_viewport_wire round-trips and enforces <= 64 KiB frame cap" {
    const cps = [_]viewport_wire.CheckpointItem{
        .{ .id = 1, .r = 32, .flags = viewport_wire.cp_flag_cached | viewport_wire.cp_flag_prefetched },
    };
    const spans = [_]viewport_wire.WarmSpanItem{
        .{ .kind = .scrub_delta, .delta_count = 6, .checkpoint_id = 1, .start_r = 0, .end_r = 64 },
        .{ .kind = .frame_hot, .start_r = 10, .end_r = 40 },
    };
    const tags = [_]viewport_wire.TagItem{
        .{ .kind = .auto_tag, .name = "boot_done", .position = .{ .branch = 0, .r = 12, .phase = .cpu0, .o = 2 } },
    };
    const isrs = [_]viewport_wire.IsrTickItem{
        .{ .r = 20, .count = 4, .exception = 15, .core = 0, .flags = 0 },
    };
    const hils = [_]viewport_wire.HilTickItem{
        .{ .r = 24, .count = 1, .what = 7, .source = 0, .flags = 0 },
    };

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try viewport_wire.encode(&out.writer, .{
        .flags = viewport_wire.flag_has_history | viewport_wire.flag_has_window,
        .cursor = .{ .branch = 0, .r = 32, .phase = .cpu0, .o = 5, .gap = .retired },
        .viewport_branch = 0,
        .viewport_start_r = 0,
        .viewport_end_r = 64,
        .total_end_r = 64,
        .window = .{ .state = 2, .has_bounds = 7, .slots = 16, .cursor = 10, .used_bytes = 2048, .budget_bytes = 65536 },
        .checkpoints = &cps,
        .warm_spans = &spans,
        .tags = &tags,
        .isr_ticks = &isrs,
        .hil_ticks = &hils,
    });
    try std.testing.expect(out.written().len <= viewport_wire.max_wire_bytes);

    var decoded = try viewport_wire.decode(gpa, out.written());
    defer decoded.deinit(gpa);
    try std.testing.expectEqual(@as(u64, 32), decoded.cursor.r);
    try std.testing.expectEqual(@as(usize, 1), decoded.checkpoints.len);
    try std.testing.expectEqual(@as(usize, 2), decoded.warm_spans.len);
    try std.testing.expectEqualStrings("boot_done", decoded.tags[0].name);
    try std.testing.expectEqual(@as(u16, 15), decoded.isr_ticks[0].exception);
    try std.testing.expectEqual(@as(u16, 7), decoded.hil_ticks[0].what);
}

test "served session uses incremental CoW restore, bookmark_set, and rewind_viewport_query" {
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const root = try temp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(root);

    var served: setup.Served = undefined;
    try served.open(
        gpa,
        std.testing.io,
        "tests/fixtures/dfu/dfu_bootloader.elf",
        null,
        .{ .root = root, .checkpoint_every = 4 },
    );
    defer served.deinit();

    try std.testing.expect(served.owner.state.tracer != null);

    const session = served.owner.session();
    _ = try session.run(.cpu0, .run);

    // Lightweight bookmark_set records immediately without replaying history.
    const bm = nav_handlers.bookmarkSet(&served.context, .{ .name = "check_here" });
    try std.testing.expectEqual(@as(u8, 1), bm.ok.found);
    try std.testing.expect(served.nav.?.getBookmark("check_here") != null);

    // Restore two checkpoints via the bridge: first seeds resident manifest, second uses incremental CoW diff.
    const bridge = &served.bridge.?;
    const facts = try ra8.rpc.history_bridge.Bridge.facts(bridge);
    try std.testing.expect(facts.checkpoints.len >= 2);
    var first_name: [32]u8 = undefined;
    var second_name: [32]u8 = undefined;
    transport.objectName(facts.checkpoints[0].object, &first_name);
    transport.objectName(facts.checkpoints[1].object, &second_name);

    try ra8.rpc.history_bridge.Bridge.restore(bridge, &first_name);
    try std.testing.expectEqual(@as(u64, 1), bridge.restore_state.full_restores);
    try ra8.rpc.history_bridge.Bridge.restore(bridge, &second_name);
    try std.testing.expectEqual(@as(u64, 1), bridge.restore_state.incremental_restores);

    // Batched rewind_viewport_query answers in <= 64 KiB with cursor, window, checkpoints, warm spans, and tags.
    const vp_reply = viewport.query(&served.context, .{ .max_ticks = 64 });
    try std.testing.expect(vp_reply == .ok);
    try std.testing.expect(vp_reply.ok.bytes.len <= viewport_wire.max_wire_bytes);

    var decoded = try viewport_wire.decode(gpa, vp_reply.ok.bytes);
    defer decoded.deinit(gpa);
    try std.testing.expect((decoded.flags & viewport_wire.flag_has_history) != 0);
    try std.testing.expect(decoded.checkpoints.len >= 2);
    try std.testing.expect(decoded.warm_spans.len >= 1);
    try std.testing.expect(decoded.tags.len >= 2);

    // @r seek works through the transport plane.
    var wall = FakeWall{};
    const plane = served.owner.transport();
    const ticket = try plane.command(.{ .seek = .{ .target = "@r0" } });
    _ = try plane.finish(ticket, wall.wall(), null);
    try std.testing.expectEqual(@as(u64, 0), session.currentPosition().r);
}

test "bare-metal served session arms exception watcher without ThreadX symbols" {
    var served: setup.Served = undefined;
    try served.open(gpa, std.testing.io, rig.image_path, rig.profile, .{ .ram_budget = 256 * 1024 * 1024 });
    defer served.deinit();

    const tracer = served.owner.state.tracer orelse return error.ExpectedExceptionWatcher;
    try std.testing.expect(!tracer.track_threads);
    try std.testing.expect(tracer.exceptions != null);
    try std.testing.expect(tracer.trace.observer != null);
}
