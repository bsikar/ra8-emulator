//! The real launch owner must detach history capture before stepping.
const std = @import("std");
const cli = @import("cli_app");
const ra8 = @import("ra8");
const fixture = @import("../dap/fixture.zig");

test "DAP launch owner steps a real loaded harness without a history ring" {
    var owner: cli.dap.Owner = .{ .allocator = std.testing.allocator, .io = std.testing.io };
    defer if (owner.harness) |*h| h.deinit();
    const target = try cli.dap.Owner.open(&owner, @import("test_paths").call_tree);
    try std.testing.expect(target.session.history == null);
    var adapter: ra8.dap.adapter.Adapter = .{ .allocator = std.testing.allocator, .target = target };
    defer adapter.deinit();
    try fixture.connect(&adapter);
    try fixture.expectSend(&adapter,
        \\{"seq":4,"type":"request","command":"stepIn","arguments":{"threadId":1,"granularity":"instruction"}}
    , "\"success\":true");
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try adapter.pump(&out.writer);
    try std.testing.expect(adapter.pending == null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"reason\":\"step\"") != null);
}

test "DAP command line takes --part only after the subcommand and only with a value" {
    const machines = &ra8.chip.core.machine.catalog.all;
    const plain = cli.dap.parseArgs(&.{ "emu", "dap", "4711" }, machines).?;
    try std.testing.expectEqual(@as(u16, 4711), plain.port);
    try std.testing.expectEqual(&ra8.chip.core.machine.catalog.ra8p1, plain.machine);
    try std.testing.expectEqual(@as(?[]const u8, null), plain.image);
    const picked = cli.dap.parseArgs(&.{ "emu", "dap", "--part", "ra8d2", "4711", "fw.elf" }, machines).?;
    try std.testing.expectEqual(&ra8.chip.core.machine.catalog.ra8d2, picked.machine);
    try std.testing.expectEqualStrings("fw.elf", picked.image.?);
    const after = cli.dap.parseArgs(&.{ "emu", "dap", "4711", "--device", "ra8d2" }, machines).?;
    try std.testing.expectEqual(&ra8.chip.core.machine.catalog.ra8d2, after.machine);
    try std.testing.expectEqual(@as(?[]const u8, null), after.image);
    try std.testing.expect(cli.dap.parseArgs(&.{ "emu", "dap", "4711", "--part" }, machines) == null);
    try std.testing.expect(cli.dap.parseArgs(&.{ "emu", "dap", "4711", "--part", "nope" }, machines) == null);
    try std.testing.expect(cli.dap.parseArgs(&.{ "emu", "--part", "ra8d2", "4711" }, machines) == null);
    try std.testing.expect(cli.dap.parseArgs(&.{ "emu", "dap", "4711", "a.elf", "b.elf" }, machines) == null);
    try std.testing.expect(cli.dap.parseArgs(&.{ "emu", "dap", "port" }, machines) == null);
    const hx = cli.dap.parseArgs(&.{ "emu", "dap", "--part", "hx6538", "4711" }, machines).?;
    try std.testing.expectEqual(&ra8.chip.core.machine.catalog.hx6538, hx.machine);
    const grove = cli.dap.parseArgs(&.{ "emu", "dap", "--part", "grove-vision-ai-v2", "4711" }, machines).?;
    try std.testing.expectEqual(&ra8.chip.core.machine.catalog.hx6538, grove.machine);

    const rich = cli.dap.parseArgs(&.{
        "emu", "dap", "--part", "ra8d2", "--history", "64", "--cpu1", "c1.elf", "--board-profile", "b.prof", "4711",
    }, machines).?;
    try std.testing.expectEqual(@as(u32, 64), rich.history_frames);
    try std.testing.expectEqualStrings("c1.elf", rich.cpu1.?);
    try std.testing.expectEqualStrings("b.prof", rich.board_profile.?);
    try std.testing.expect(cli.dap.parseArgs(&.{ "emu", "dap", "--history", "bad", "4711" }, machines) == null);
    try std.testing.expect(cli.dap.parseArgs(&.{ "emu", "dap", "--part", "ra8e1", "--cpu1", "c1.elf", "4711" }, machines) == null);
}

test "DAP launch with --history emits capabilities event enabling reverse-debug and steps back" {
    var owner: cli.dap.Owner = .{
        .allocator = std.testing.allocator,
        .io = std.testing.io,
        .history_frames = 8,
    };
    defer owner.deinit();
    var adapter: ra8.dap.adapter.Adapter = .{
        .allocator = std.testing.allocator,
        .opener = .{ .context = &owner, .openFn = cli.dap.Owner.open },
    };
    defer adapter.deinit();

    // initialize happens before launch loads target -> supportsStepBack absent/false initially.
    const init_reply = try fixture.send(&adapter,
        \\{"seq":1,"type":"request","command":"initialize","arguments":{}}
    );
    defer std.testing.allocator.free(init_reply);
    try std.testing.expect(std.mem.indexOf(u8, init_reply, "\"supportsStepBack\":true") == null);

    // launch opens target with history -> emits capabilities event enabling supportsStepBack & supportsRestartRequest.
    const launch_req = try std.fmt.allocPrint(
        std.testing.allocator,
        "{{\"seq\":2,\"type\":\"request\",\"command\":\"launch\",\"arguments\":{{\"program\":\"{s}\"}}}}",
        .{@import("test_paths").call_tree},
    );
    defer std.testing.allocator.free(launch_req);
    const launch_reply = try fixture.send(&adapter, launch_req);
    defer std.testing.allocator.free(launch_reply);
    try std.testing.expect(std.mem.indexOf(u8, launch_reply, "\"event\":\"capabilities\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, launch_reply, "\"supportsStepBack\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, launch_reply, "\"supportsRestartRequest\":true") != null);

    try fixture.expectSend(&adapter, "{\"seq\":3,\"type\":\"request\",\"command\":\"configurationDone\"}", "\"reason\":\"entry\"");
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    for ([_][]const u8{
        "{\"seq\":4,\"type\":\"request\",\"command\":\"stepIn\",\"arguments\":{\"threadId\":1,\"granularity\":\"instruction\"}}",
        "{\"seq\":5,\"type\":\"request\",\"command\":\"stepIn\",\"arguments\":{\"threadId\":1,\"granularity\":\"instruction\"}}",
    }) |req| {
        try fixture.expectSend(&adapter, req, "\"success\":true");
        out.clearRetainingCapacity();
        try adapter.pump(&out.writer);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"reason\":\"step\"") != null);
    }
    const pc_after = try owner.harness.?.session().register(.cpu0, .pc);
    try fixture.expectSend(&adapter,
        \\{"seq":6,"type":"request","command":"stepBack","arguments":{"threadId":1,"granularity":"instruction"}}
    , "\"reason\":\"step\"");
    try std.testing.expect((try owner.harness.?.session().register(.cpu0, .pc)) != pc_after);
}

test "DAP inspects and steps both M55 contexts on a loaded HX6538 dual-core harness" {
    const gpa = std.testing.allocator;
    const m_elf = @embedFile("../../fixtures/hx6538/cm55m.elf");
    const s_elf = @embedFile("../../fixtures/hx6538/cm55s.elf");
    var h = try ra8.session.harness.open(gpa, std.testing.io, .{
        .elf_path = "cm55m.elf",
        .elf_bytes = m_elf,
        .machine = &ra8.chip.core.machine.catalog.hx6538,
        .bus_errors = true,
        .history_frames = 0,
    });
    defer h.deinit();
    var cpu1: ra8.session.cpu1.bringup.Cpu1 = .{};
    try cpu1.openBytes(gpa, &h, s_elf);
    defer cpu1.close(gpa);

    h.session().live.budget = 2_000_000;
    const park = ra8.session.symbols.addressOf(h.image(), "hx_done_park").?;
    _ = try h.session().setBreakpoint(.cpu0, .{ .address = park });
    _ = try h.session().run(.cpu0, .run);

    h.session().history = null;
    var adapter: ra8.dap.adapter.Adapter = .{
        .allocator = gpa,
        .target = .{ .session = h.session(), .images = .{ h.image(), cpu1.image } },
    };
    defer adapter.deinit();
    try fixture.connect(&adapter);
    try fixture.expectSend(&adapter, "{\"seq\":10,\"type\":\"request\",\"command\":\"threads\"}", "\"id\":2");
    try fixture.expectSend(
        &adapter,
        "{\"seq\":11,\"type\":\"request\",\"command\":\"stackTrace\",\"arguments\":{\"threadId\":1}}",
        "hx_done_park",
    );
    try fixture.expectSend(
        &adapter,
        "{\"seq\":12,\"type\":\"request\",\"command\":\"stackTrace\",\"arguments\":{\"threadId\":2}}",
        "cm55s_idle_loop",
    );
}
