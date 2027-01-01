//! Stress, concurrency, adversarial input, token-budget, and ring-wraparound
//! verification for `ShadowPool` and canonical RPC superpower routes
//! `0x01D0..0x01DF` (RFC 0001 section 4.1-4.2 & 6.4, RA8EMU-1506).
const std = @import("std");

const ra8 = @import("ra8");
const test_paths = @import("test_paths");

const bundle = ra8.snapshot.bundle;
const ext_console = ra8.rpc.session.ext_console;
const ext_wire = ra8.rpc.session.ext_wire;
const ext_wire_a = ra8.rpc.session.ext_wire_analysis;
const proto = ra8.rpc.session.rpc;
const rpc = ra8.rpc.session.server.rpc_lib;
const served = ra8.rpc.session.server;
const setup = ra8.rpc.served_setup;
const shadow_pool = ra8.rpc.shadow_pool;
const state_digest = ra8.session.history_state_digest;

const gpa = std.testing.allocator;
const io = std.testing.io;
const Env = served.Server.Env;

const Client = struct {
    loop: rpc.Loopback,
    pipes: [2][]u8,
    rx: [2][]u8,
    tx: []u8,
    client: proto.Client = undefined,
    host: *served.Host = undefined,

    fn init(context: *served.Context) !*Client {
        const self = try gpa.create(Client);
        errdefer gpa.destroy(self);
        const cap = 2 * Env.max_frame;
        self.pipes = .{ try gpa.alloc(u8, cap), try gpa.alloc(u8, cap) };
        errdefer {
            gpa.free(self.pipes[0]);
            gpa.free(self.pipes[1]);
        }
        self.rx = .{ try gpa.alloc(u8, cap), try gpa.alloc(u8, cap) };
        errdefer {
            gpa.free(self.rx[0]);
            gpa.free(self.rx[1]);
        }
        self.tx = try gpa.alloc(u8, Env.max_frame);
        errdefer gpa.free(self.tx);
        self.loop = rpc.Loopback.init(self.pipes[0], self.pipes[1]);
        self.client = try proto.Client.init(self.loop.a(), self.rx[0], proto.capabilities);
        self.host = try std.heap.page_allocator.create(served.Host);
        errdefer std.heap.page_allocator.destroy(self.host);
        self.host.initInPlace(self.loop.b(), self.rx[1], context);
        try self.client.greet(self.tx);
        try std.testing.expectEqual(rpc.Step.greeted, try self.host.poll(self.tx));
        _ = (try self.client.poll(self.tx)).?;
        return self;
    }

    fn deinit(self: *Client) void {
        self.host.deinit();
        std.heap.page_allocator.destroy(self.host);
        for (self.pipes ++ self.rx) |buf| {
            gpa.free(buf);
        }
        gpa.free(self.tx);
        gpa.destroy(self);
    }

    fn rawCall(self: *Client, comptime Args: type, method: proto.Method, args: Args) !Env.Result {
        _ = try self.client.call(Args, @backingInt(method), args, 0, self.tx);
        try std.testing.expectEqual(rpc.Step.answered, try self.host.poll(self.tx));
        var res: ?Env.Result = null;
        while (try self.client.poll(self.tx)) |incoming| {
            switch (incoming) {
                .response => |r| res = r.result,
                .event => {},
                .ready => return error.Unexpected,
            }
        }
        return res orelse error.NoResponse;
    }

    fn call(self: *Client, comptime Args: type, comptime Reply: type, method: proto.Method, args: Args) !Reply {
        return switch (try self.rawCall(Args, method, args)) {
            .ok => |bytes| try proto.decode(Reply, bytes),
            .err => error.Refused,
        };
    }
};

fn liveDigest(opened: *setup.Served) !state_digest.Digest {
    var out = std.Io.Writer.Allocating.init(gpa);
    defer out.deinit();
    try opened.owner.state.files.writeTo(&out.writer);
    return state_digest.digest(out.written(), .{ .a = null, .b = null });
}

fn expectRefused(res: Env.Result) !void {
    switch (res) {
        .ok => return error.ExpectedRefusal,
        .err => {},
    }
}

fn makeManifestOnlyTar(alloc: std.mem.Allocator) ![]u8 {
    var out = std.Io.Writer.Allocating.init(alloc);
    errdefer out.deinit();
    var tar: std.tar.Writer = .{ .underlying_writer = &out.writer };
    var buf: [2048]u8 = undefined;
    const json = try bundle.manifest.encode(&buf, .{
        .board = "ek-ra8d2",
        .elf0 = .{ .name = "a.elf", .identity = @splat(0x11), .size = 64 },
    }, false);
    try tar.writeFileBytes("manifest.json", json, .{ .mode = 0o600 });
    try out.writer.splatByteAll(0, 1024);
    return out.toOwnedSlice();
}

fn makeCorruptSnapTar(alloc: std.mem.Allocator) ![]u8 {
    var out = std.Io.Writer.Allocating.init(alloc);
    errdefer out.deinit();
    var tar: std.tar.Writer = .{ .underlying_writer = &out.writer };
    var buf: [2048]u8 = undefined;
    const json = try bundle.manifest.encode(&buf, .{
        .board = "ek-ra8d2",
        .elf0 = .{ .name = "a.elf", .identity = @splat(0x22), .size = 64 },
    }, false);
    try tar.writeFileBytes("manifest.json", json, .{ .mode = 0o600 });
    try tar.writeFileBytes("state.ra8snap", "RA8SNAP_CORRUPT_PAYLOAD_0000", .{ .mode = 0o600 });
    try out.writer.splatByteAll(0, 1024);
    return out.toOwnedSlice();
}

test "ext_stress 16x concurrent and nested ShadowPool CoW forks keep byte-identical live state_digest" {
    var opened: setup.Served = undefined;
    try opened.open(gpa, io, test_paths.call_tree, null, null);
    defer opened.deinit();
    try opened.owner.session().setRunBudget(.cpu0, 200);
    _ = try opened.owner.session().run(.cpu0, .cont);

    const live_before = try liveDigest(&opened);
    var pool = shadow_pool.ShadowPool.init(gpa, io, .{
        .max_shadows_per_principal = 4,
        .max_shadows_global = 4,
        .max_shadow_ram = 256 * 1024 * 1024,
    });
    defer pool.deinit();

    // 4 rounds x (2 direct concurrent CoW forks + 2 nested forks) = 16 forks total,
    // staying within test_batch.sh's 3 GB virtual address cap while exercising quota refusal.
    var round: usize = 0;
    while (round < 4) : (round += 1) {
        var ids: [4]u64 = @splat(0);
        var created: usize = 0;
        defer for (ids[0..created]) |id| {
            _ = pool.destroy(id);
        };

        var slot: usize = 0;
        while (slot < 2) : (slot += 1) {
            const idx = round * 2 + slot;
            const now: u64 = @as(u64, idx) * 1000;
            const sid = try pool.forkFromHarness("stress", &opened.owner, null, null, now);
            ids[created] = sid;
            created += 1;
            const sh = pool.get(sid, now).?;
            try sh.sessionApi().setRegister(.cpu0, .r0, @as(u32, 0xA000_0000) + @as(u32, @intCast(idx)));
            try sh.sessionApi().write(.cpu0, 0x2200_0E00 + @as(u32, @intCast(idx * 4)), &.{ @intCast(idx + 1), 0x55, 0xAA, 0 });
            _ = try sh.runCooperative(.cpu0, .cont, 100, null);

            const nid = try pool.forkFromHarness("stress", &sh.harness, null, null, now + 500);
            ids[created] = nid;
            created += 1;
            const nsh = pool.get(nid, now + 500).?;
            try nsh.sessionApi().setRegister(.cpu0, .r1, @as(u32, 0xB000_0000) + @as(u32, @intCast(idx)));
            _ = try nsh.runCooperative(.cpu0, .cont, 100, null);
        }

        try std.testing.expectEqual(@as(usize, 4), pool.stats().active_shadows);
        try std.testing.expectError(
            shadow_pool.Error.GlobalShadowQuotaExceeded,
            pool.forkFromHarness("stress", &opened.owner, null, null, 99_000 + @as(u64, round)),
        );
    }

    try std.testing.expectEqual(@as(usize, 0), pool.stats().active_shadows);
    try std.testing.expectEqual(@as(u64, 16), pool.stats().total_created);
    try std.testing.expectEqual(@as(u64, 16), pool.stats().total_destroyed);
    try std.testing.expectEqualSlices(u8, &live_before, &(try liveDigest(&opened)));
}

test "ext_stress 16x sequential speculate_probe RPC calls preserve live state_digest" {
    var opened: setup.Served = undefined;
    try opened.open(gpa, io, test_paths.call_tree, null, null);
    defer opened.deinit();
    var pool = shadow_pool.ShadowPool.init(gpa, io, .{
        .max_shadows_per_principal = 4,
        .max_shadows_global = 4,
        .max_shadow_ram = 128 * 1024 * 1024,
    });
    defer pool.deinit();
    opened.context.ext.shadow_pool = &pool;

    const cli = try Client.init(&opened.context);
    defer cli.deinit();

    const live_before = try liveDigest(&opened);
    var round: u32 = 0;
    while (round < 16) : (round += 1) {
        var iv_buf: [128]u8 = undefined;
        var iv_w: std.Io.Writer = .fixed(&iv_buf);
        try ext_wire_a.encodeIntervention(&iv_w, .{
            .write_register = .{ .core = .cpu0, .reg = .r0, .value = 0x5000_0000 + round },
        });
        const rep = try cli.call(
            ext_wire_a.SpeculateProbeAsk,
            ext_wire_a.SpeculateProbeReply,
            .speculate_probe,
            .{ .budget_steps = 150, .interventions = iv_w.buffered() },
        );
        try std.testing.expectEqual(@as(u8, 1), rep.state_changed);
        try std.testing.expectEqualSlices(u8, &live_before, rep.parent_digest);
    }
    try std.testing.expectEqual(@as(usize, 0), pool.stats().active_shadows);
    try std.testing.expectEqual(@as(u64, 16), pool.stats().total_destroyed);
    try std.testing.expectEqualSlices(u8, &live_before, &(try liveDigest(&opened)));
}

test "ext_stress reverse_watch_bisect keeps multi-breakpoint live cursor stable" {
    var opened: setup.Served = undefined;
    try opened.open(gpa, io, test_paths.call_tree, null, null);
    defer opened.deinit();
    const cli = try Client.init(&opened.context);
    defer cli.deinit();

    const base_pc = try opened.owner.session().register(.cpu0, .pc);
    _ = try cli.call(proto.Point, proto.U32, .set_breakpoint, .{ .core = .cpu0, .address = base_pc });
    _ = try cli.call(proto.Point, proto.U32, .set_breakpoint, .{ .core = .cpu0, .address = base_pc + 4 });
    _ = try cli.call(proto.Point, proto.U32, .set_breakpoint, .{ .core = .cpu0, .address = base_pc + 8 });

    const addr_a: u32 = 0x2200_0900;
    const addr_b: u32 = 0x2200_0910;
    const addr_c: u32 = 0x2200_0920;
    try opened.owner.session().write(.cpu0, addr_a, &.{ 1, 0, 0, 0 });
    try opened.owner.session().write(.cpu0, addr_b, &.{ 10, 0, 0, 0 });
    try opened.owner.session().write(.cpu0, addr_c, &.{ 77, 0, 0, 0 });
    try opened.owner.session().history.?.capture(base_pc, 0, 100);
    try opened.owner.session().write(.cpu0, addr_a, &.{ 2, 0, 0, 0 });
    try opened.owner.session().history.?.capture(base_pc, 0, 200);
    try opened.owner.session().write(.cpu0, addr_b, &.{ 20, 0, 0, 0 });
    try opened.owner.session().history.?.capture(base_pc, 0, 300);
    try opened.owner.session().write(.cpu0, addr_a, &.{ 3, 0, 0, 0 });

    const before_digest = try liveDigest(&opened);
    const ra = try cli.call(
        ext_wire_a.ReverseWatchBisectAsk,
        ext_wire_a.ReverseWatchBisectReply,
        .reverse_watch_bisect,
        .{ .address = addr_a, .length = 4, .max_steps = 16 },
    );
    const rb = try cli.call(
        ext_wire_a.ReverseWatchBisectAsk,
        ext_wire_a.ReverseWatchBisectReply,
        .reverse_watch_bisect,
        .{ .address = addr_b, .length = 4, .max_steps = 16 },
    );
    const rc = try cli.call(
        ext_wire_a.ReverseWatchBisectAsk,
        ext_wire_a.ReverseWatchBisectReply,
        .reverse_watch_bisect,
        .{ .address = addr_c, .length = 4, .max_steps = 16 },
    );
    try std.testing.expectEqual(@as(u8, 1), ra.found);
    try std.testing.expectEqual(@as(u32, 2), ra.old_value);
    try std.testing.expectEqual(@as(u32, 3), ra.new_value);
    try std.testing.expectEqual(@as(u8, 1), rb.found);
    try std.testing.expectEqual(@as(u32, 10), rb.old_value);
    try std.testing.expectEqual(@as(u32, 20), rb.new_value);
    try std.testing.expectEqual(@as(u8, 0), rc.found);

    const pts = try cli.call(ext_wire.ListPointsAsk, ext_wire.ListPointsReply, .list_points, .{});
    try std.testing.expectEqual(@as(u16, 3), pts.breakpoint_count);
    try std.testing.expectEqual(base_pc, try opened.owner.session().register(.cpu0, .pc));
    try std.testing.expectEqualSlices(u8, &before_digest, &(try liveDigest(&opened)));
}

test "ext_stress open_failure_capsule rejects malformed, truncated, and corrupt bundles cleanly" {
    var opened: setup.Served = undefined;
    try opened.open(gpa, io, test_paths.call_tree, null, null);
    defer opened.deinit();
    const cli = try Client.init(&opened.context);
    defer cli.deinit();

    const live_before = try liveDigest(&opened);
    var trunc_hdr: [512]u8 = @splat(0x41);
    const manifest_only = try makeManifestOnlyTar(gpa);
    defer gpa.free(manifest_only);
    const corrupt_snap = try makeCorruptSnapTar(gpa);
    defer gpa.free(corrupt_snap);

    const cases = [_][]const u8{ "", "not-a-tar-bundle", &trunc_hdr, manifest_only, corrupt_snap };
    for (cases) |bad| {
        const res = try cli.rawCall(
            ext_wire_a.OpenFailureCapsuleAsk,
            .open_failure_capsule,
            .{ .bundle_bytes = bad },
        );
        try expectRefused(res);
    }
    try std.testing.expectEqualSlices(u8, &live_before, &(try liveDigest(&opened)));
}

test "ext_stress memory_search, symbols_query, timeline token cap, and uart_tail wraparound" {
    var opened: setup.Served = undefined;
    try opened.open(gpa, io, test_paths.call_tree, null, null);
    defer opened.deinit();
    const cli = try Client.init(&opened.context);
    defer cli.deinit();

    // memory_search boundary/budget limits + wraparound safety
    try expectRefused(try cli.rawCall(
        ext_wire.MemorySearchAsk,
        .memory_search,
        .{ .start = 0x2200_0000, .length = 64, .pattern = "" },
    ));
    try expectRefused(try cli.rawCall(
        ext_wire.MemorySearchAsk,
        .memory_search,
        .{ .start = 0x2200_0000, .length = 0, .pattern = "AB" },
    ));
    const wrap = try cli.call(
        ext_wire.MemorySearchAsk,
        ext_wire.MemorySearchReply,
        .memory_search,
        .{ .start = 0xFFFF_FFF0, .length = 0x100, .pattern = "XY" },
    );
    try std.testing.expectEqual(@as(u16, 0), wrap.hit_count);

    var off: u32 = 0;
    while (off < 5) : (off += 1) {
        try opened.owner.session().write(.cpu0, 0x2200_1000 + off * 16, "ZIG9");
    }
    const capped = try cli.call(
        ext_wire.MemorySearchAsk,
        ext_wire.MemorySearchReply,
        .memory_search,
        .{ .start = 0x2200_1000, .length = 0x100, .pattern = "ZIG9", .max_hits = 2 },
    );
    try std.testing.expectEqual(@as(u16, 2), capped.hit_count);
    try std.testing.expectEqual(@as(u8, 1), capped.truncated);

    // symbols_query max_results cap & missing lookup
    const slim = try cli.call(
        ext_wire.SymbolsQueryAsk,
        ext_wire.SymbolsQueryReply,
        .symbols_query,
        .{ .query = "", .max_results = 2 },
    );
    try std.testing.expectEqual(@as(u16, 2), slim.returned);
    try std.testing.expect(slim.total_matched > 2);
    const miss = try cli.call(
        ext_wire.SymbolsQueryAsk,
        ext_wire.SymbolsQueryReply,
        .symbols_query,
        .{ .query = "__no_such_symbol_xyz__", .max_results = 8 },
    );
    try std.testing.expectEqual(@as(u16, 0), miss.returned);

    // session_timeline_summary strict < 500 token cap
    const tl = try cli.call(
        ext_wire_a.TimelineSummaryAsk,
        ext_wire_a.TimelineSummaryReply,
        .session_timeline_summary,
        .{},
    );
    var ws_tokens: usize = 0;
    var it = std.mem.tokenizeAny(u8, tl.summary, " \t\n");
    while (it.next() != null) ws_tokens += 1;
    try std.testing.expect(ws_tokens > 0 and ws_tokens < 500);
    try std.testing.expect(tl.summary.len / 4 < 500);

    // uart_tail wraparound monotonicity (> 64 KiB pushed across multiple channels)
    const ring = opened.context.ext.console_ring.?;
    const extra: usize = 5000;
    const total = ext_console.capacity + extra;
    var k: usize = 0;
    while (k < total - 4) : (k += 1) {
        const ch: u8 = if (k % 16 == 0) ext_wire.channel_itm else 0;
        ring.push(ch, @intCast('A' + (k % 26)));
    }
    ring.pushSlice(0, "END!");

    const first = try cli.call(
        ext_wire.UartTailAsk,
        ext_wire.UartTailReply,
        .uart_tail,
        .{ .channel = ext_wire.channel_all, .since_seq = 0, .max_bytes = 256 },
    );
    try std.testing.expectEqual(@as(u64, extra), first.dropped);
    try std.testing.expectEqual(@as(u64, extra + 256), first.next_seq);
    try std.testing.expectEqual(@as(usize, 256), first.bytes.len);

    const tail = try cli.call(
        ext_wire.UartTailAsk,
        ext_wire.UartTailReply,
        .uart_tail,
        .{ .channel = ext_wire.channel_all, .since_seq = @as(u64, total - 4), .max_bytes = 32 },
    );
    try std.testing.expectEqual(@as(u64, 0), tail.dropped);
    try std.testing.expectEqual(@as(u64, total), tail.next_seq);
    try std.testing.expectEqualStrings("END!", tail.bytes);
}
