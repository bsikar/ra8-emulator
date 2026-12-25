//! Stress and isolation tests for quota-bounded `ShadowPool` (RFC 0001 section 6.4,
//! RA8EMU-1505): live `served_worker` slice-boundary forking, 64 MiB
//! `BudgetAllocator` OOM rejection, 2/principal & 4/global slot caps, TTL
//! reaping, disconnect cleanup, and byte-identical live `state_digest`.
const std = @import("std");
const ra8 = @import("ra8");

const catalog = ra8.chip.core.machine.catalog;
const endpoint = ra8.components.endpoint;
const memmap = ra8.chip.core.memmap;
const served_setup = ra8.rpc.served_setup;
const shadow_pool = ra8.rpc.shadow_pool;
const state_digest = ra8.session.history_state_digest;

const spin_image = "tests/fixtures/profile/call_tree.elf";
const gauge_at: endpoint.Endpoint = .{ .i2c = .{ .line = .riic, .address = 0x36 } };

fn liveDigest(allocator: std.mem.Allocator, served: *served_setup.Served) !state_digest.Digest {
    if (served.worker) |w| w.acquire();
    defer if (served.worker) |w| w.release();
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();
    try served.owner.state.files.writeTo(&out.writer);
    return state_digest.digest(out.written(), .{ .a = null, .b = null });
}

test "shadow_pool forks from live served_worker with zero host hooks and invariant live state_digest" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const root = try temp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var served: served_setup.Served = undefined;
    try served.open(gpa, io, spin_image, null, .{ .root = root });
    defer served.deinit();
    try served.startWorker();

    // Advance a few steps to non-zero state, then capture live digest.
    {
        served.worker.?.acquire();
        defer served.worker.?.release();
        for (0..10) |_| _ = try served.owner.session().run(.cpu0, .step);
    }
    const before_digest = try liveDigest(gpa, &served);

    var pool = shadow_pool.ShadowPool.init(gpa, io, .{});
    defer pool.deinit();

    const t0: u64 = 10_000_000_000;
    const id = try pool.forkFromServed("mcp-analyst-1", &served, t0);
    const sh = pool.get(id, t0 + 1).?;
    try std.testing.expect(shadow_pool.hasZeroHostHooks(sh.context()));

    // Perform aggressive speculative mutations + cooperative execution + CoW reset inside shadow.
    try sh.harness.guest().store.write(.cpu0, memmap.sram_base + 0x200, "SPECULATIVE_MUTATION");
    var sd_blk: [512]u8 = @splat(0xFE);
    try std.testing.expect(sh.harness.board().sd.img.write(4, &sd_blk));
    try sh.sessionApi().plug(.cpu0, gauge_at, "max17048");
    try sh.sessionApi().setFault(.cpu0, gauge_at, .disconnected);
    _ = try sh.runCooperative(.cpu0, .step, 50, served.worker);
    _ = try sh.resetToBase();

    // Live session digest must remain byte-identical!
    const after_digest = try liveDigest(gpa, &served);
    try std.testing.expectEqualSlices(u8, &before_digest, &after_digest);

    // Immediate destroy on DELETE /mcp.
    try std.testing.expect(pool.destroy(id));
    try std.testing.expect(pool.get(id, t0 + 2) == null);
    try std.testing.expectEqual(@as(usize, 0), pool.stats().active_shadows);
}

test "shadow_pool stress: 64 MiB BudgetAllocator OOM, 2/principal, 4/global, TTL reap, churn" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const elf_bytes = try ra8.session.fuzz.smoke.buildElf(gpa);
    defer gpa.free(elf_bytes);

    var live = try ra8.session.harness.open(gpa, io, .{
        .elf_bytes = elf_bytes,
        .machine = &catalog.ra8d2,
        .history_frames = 0,
        .checkpoint_every = 0,
        .files = null,
    });
    defer live.deinit();

    var pool = shadow_pool.ShadowPool.init(gpa, io, .{
        .max_shadows_per_principal = 2,
        .max_shadows_global = 4,
        .max_shadow_ram = 64 * 1024 * 1024,
        .idle_ttl_ns = 5 * 60 * std.time.ns_per_s,
        .max_ttl_ns = 30 * 60 * std.time.ns_per_s,
    });
    defer pool.deinit();

    // Churn 3 rounds of full-capacity allocation, mutation, reset, and reaping.
    var now: u64 = 1_000_000_000;
    for (0..3) |round| {
        const a1 = try pool.forkFromHarness("principal-a", &live, null, null, now);
        const a2 = try pool.forkFromHarness("principal-a", &live, null, null, now);
        try std.testing.expectError(
            shadow_pool.Error.PrincipalShadowQuotaExceeded,
            pool.forkFromHarness("principal-a", &live, null, null, now),
        );

        const b1 = try pool.forkFromHarness("principal-b", &live, null, null, now);
        const b2 = try pool.forkFromHarness("principal-b", &live, null, null, now);
        try std.testing.expectError(
            shadow_pool.Error.GlobalShadowQuotaExceeded,
            pool.forkFromHarness("principal-c", &live, null, null, now),
        );

        // Keep a1 alive with touch while b1/b2/a2 expire at idle_ttl.
        const s_a1 = pool.get(a1, now + 60 * std.time.ns_per_s).?;
        try s_a1.harness.guest().store.write(.cpu0, memmap.sram_base + 0x1000 * @as(u32, @intCast(round + 1)), "CHURN");
        _ = try s_a1.resetToBase();
        _ = .{ a2, b1, b2 };

        now += 5 * 60 * std.time.ns_per_s;
        try std.testing.expectEqual(@as(usize, 3), pool.reapExpired(now));
        try std.testing.expectEqual(@as(usize, 1), pool.stats().active_shadows);

        // Exceed max_ttl even if touched.
        now += 30 * 60 * std.time.ns_per_s;
        try std.testing.expectEqual(@as(usize, 1), pool.reapExpired(now));
        try std.testing.expectEqual(@as(usize, 0), pool.stats().active_shadows);
    }

    // Verify 64 MiB BudgetAllocator OOM rejection leaves pool clean with 0 leaks.
    const filler = pool.budget.remaining() - 512;
    try pool.budget.reserve(filler);
    defer pool.budget.release(filler);
    try std.testing.expectError(error.OutOfMemory, pool.forkFromHarness("principal-oom", &live, null, null, now));
    try std.testing.expectEqual(@as(usize, 0), pool.stats().active_shadows);
    try std.testing.expect(pool.stats().oom_rejections >= 1);
}
