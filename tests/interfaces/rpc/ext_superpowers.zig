//! End-to-end loopback RPC conformance and speculative CoW isolation property
//! tests for all 16 canonical superpower routes (`0x01D0..0x01DF`) plus
//! canonical `disasm` (`0x012F`) (RFC 0001 section 4.1-4.2, RA8EMU-1506).
const std = @import("std");

const ra8 = @import("ra8");
const test_paths = @import("test_paths");

const bundle = ra8.snapshot.bundle;
const disasm_wire = ra8.rpc.session.disasm_wire;
const ext_wire = ra8.rpc.session.ext_wire;
const ext_wire_a = ra8.rpc.session.ext_wire_analysis;
const proto = ra8.rpc.session.rpc;
const rpc = ra8.rpc.session.server.rpc_lib;
const served = ra8.rpc.session.server;
const setup = ra8.rpc.served_setup;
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

fn verifyValidPng(bytes: []const u8, exp_w: u32, exp_h: u32) !void {
    try std.testing.expect(bytes.len >= 33);
    try std.testing.expectEqualSlices(u8, "\x89PNG\r\n\x1a\n", bytes[0..8]);
    var at: usize = 8;
    var saw_ihdr = false;
    var saw_iend = false;
    while (at + 12 <= bytes.len) {
        const len = std.mem.readInt(u32, bytes[at..][0..4], .big);
        const tag = bytes[at + 4 ..][0..4];
        try std.testing.expect(at + 12 + len <= bytes.len);
        const data = bytes[at + 8 ..][0..len];
        const got_crc = std.mem.readInt(u32, bytes[at + 8 + len ..][0..4], .big);
        var hasher = std.hash.Crc32.init();
        hasher.update(tag);
        hasher.update(data);
        try std.testing.expectEqual(hasher.final(), got_crc);
        if (std.mem.eql(u8, tag, "IHDR")) {
            try std.testing.expectEqual(exp_w, std.mem.readInt(u32, data[0..4], .big));
            try std.testing.expectEqual(exp_h, std.mem.readInt(u32, data[4..8], .big));
            saw_ihdr = true;
        }
        if (std.mem.eql(u8, tag, "IEND")) saw_iend = true;
        at += 12 + len;
    }
    try std.testing.expect(saw_ihdr and saw_iend);
    try std.testing.expectEqual(bytes.len, at);
}

const FakeDisplay = struct {
    width: u32 = 16,
    height: u32 = 16,

    fn waitSettled(_: *anyopaque, _: u64) anyerror!void {}

    fn frame(ctx: *anyopaque, alloc: std.mem.Allocator) anyerror!ra8.session.api.Frame {
        const self: *FakeDisplay = @ptrCast(@alignCast(ctx));
        const pixels = try alloc.alloc(u8, self.width * self.height);
        for (pixels, 0..) |*p, i| {
            p.* = @truncate(i);
        }
        return .{ .width = self.width, .height = self.height, .pixels = pixels, .virtual_ns = 1234 };
    }
};

fn buildFailureBundle(opened: *setup.Served) ![]u8 {
    var snap = std.Io.Writer.Allocating.init(gpa);
    defer snap.deinit();
    try opened.owner.state.files.writeTo(&snap.writer);

    var archive = std.Io.Writer.Allocating.init(gpa);
    errdefer archive.deinit();
    const elf = opened.owner.state.bytes;
    const snap_bytes = snap.written();
    var snap_reader: std.Io.Reader = .fixed(snap_bytes);
    var bw = try bundle.writer.Writer.init(
        &archive.writer,
        .{
            .board = "ek-ra8d2",
            .elf0 = .{
                .name = "call_tree.elf",
                .identity = ra8.session.history_root.identity(elf),
                .size = elf.len,
            },
        },
        .{ .reader = &snap_reader, .size = snap_bytes.len },
        null,
    );
    try bw.finish();
    return archive.toOwnedSlice();
}

test "ext_superpowers core inspection routes 0x01D0, 0x01D1, 0x01D3, 0x01D5, 0x01D6, 0x01D7 and 0x012F" {
    var opened: setup.Served = undefined;
    try opened.open(gpa, io, test_paths.call_tree, null, null);
    defer opened.deinit();
    try opened.owner.session().setRunBudget(.cpu0, 500);
    _ = try opened.owner.session().run(.cpu0, .cont);

    const cli = try Client.init(&opened.context);
    defer cli.deinit();

    // 0x01D0 read_registers_batch
    const regs = try cli.call(ext_wire.RegistersBatchAsk, ext_wire.RegistersBatchReply, .read_registers_batch, .{});
    const exp_pc = try opened.owner.session().register(.cpu0, .pc);
    try std.testing.expectEqual(exp_pc, regs.pc);
    try std.testing.expectEqual(@as(u8, 1), regs.has_fpu);
    try std.testing.expectEqual(@as(u8, 1), regs.has_mve);
    try std.testing.expectEqual(@as(usize, 52), regs.r_bytes.len);

    // 0x01D1 list_points after setting 1 breakpoint + 1 watchpoint
    const bp = try cli.call(proto.Point, proto.U32, .set_breakpoint, .{ .core = .cpu0, .address = exp_pc });
    const wp = try cli.call(
        proto.Watch,
        proto.U32,
        .set_watchpoint,
        .{ .core = .cpu0, .first = 0x2200_0100, .last = 0x2200_0103, .access = .write },
    );
    const pts = try cli.call(ext_wire.ListPointsAsk, ext_wire.ListPointsReply, .list_points, .{});
    try std.testing.expectEqual(@as(u16, 1), pts.breakpoint_count);
    try std.testing.expectEqual(@as(u16, 1), pts.watchpoint_count);
    var pv: ext_wire.PointsView = .{ .bytes = pts.entries };
    const row0 = pv.next().?;
    const row1 = pv.next().?;
    try std.testing.expectEqual(bp.value, row0.id);
    try std.testing.expectEqual(wp.value, row1.id);

    // 0x01D6 symbols_query (substring + by_address)
    const syms = try cli.call(
        ext_wire.SymbolsQueryAsk,
        ext_wire.SymbolsQueryReply,
        .symbols_query,
        .{ .query = "heavy", .max_results = 16 },
    );
    try std.testing.expect(syms.returned >= 1);
    var sv: ext_wire.SymbolsView = .{ .bytes = syms.entries };
    const heavy = sv.next().?;
    try std.testing.expect(std.mem.indexOf(u8, heavy.name, "heavy") != null);
    const by_addr = try cli.call(
        ext_wire.SymbolsQueryAsk,
        ext_wire.SymbolsQueryReply,
        .symbols_query,
        .{ .by_address = 1, .address = heavy.address },
    );
    try std.testing.expectEqual(@as(u16, 1), by_addr.returned);

    // 0x01D3 decomp_function + 0x012F canonical disasm
    const dec = try cli.call(
        ext_wire.DecompFunctionAsk,
        ext_wire.DecompFunctionReply,
        .decomp_function,
        .{ .address = heavy.address, .max_lines = 64 },
    );
    try std.testing.expect(dec.line_count > 0);
    try std.testing.expect(dec.block_count > 0);
    const dis = try cli.call(
        disasm_wire.DisasmAsk,
        disasm_wire.DisasmReply,
        .disasm,
        .{ .core = .cpu0, .address = heavy.address, .count = 4 },
    );
    try std.testing.expect(dis.count > 0);

    // 0x01D5 fault_report
    const fr = try cli.call(ext_wire.FaultReportAsk, ext_wire.FaultReportReply, .fault_report, .{});
    try std.testing.expect(fr.summary.len > 0);
    try std.testing.expectEqual(@as(u32, 0), fr.cfsr);

    // 0x01D7 memory_search
    const needle = "\xDE\xAD\xBE\xEF\xCA\xFE\xBA\xBE";
    const target_addr: u32 = 0x2200_0400;
    try opened.owner.session().write(.cpu0, target_addr, needle);
    const ms = try cli.call(
        ext_wire.MemorySearchAsk,
        ext_wire.MemorySearchReply,
        .memory_search,
        .{ .start = 0x2200_0000, .length = 0x2000, .pattern = needle, .max_hits = 8 },
    );
    try std.testing.expectEqual(@as(u16, 1), ms.hit_count);
    var hv: ext_wire.MemoryHitsView = .{ .bytes = ms.hits };
    try std.testing.expectEqual(target_addr, hv.next().?);
}

test "ext_superpowers media, rtos, and console routes 0x01D2, 0x01D4, 0x01D8" {
    var opened: setup.Served = undefined;
    try opened.open(gpa, io, test_paths.call_tree, null, null);
    defer opened.deinit();

    var disp: FakeDisplay = .{};
    opened.owner.session().attachDisplay(.{
        .context = &disp,
        .waitSettledFn = FakeDisplay.waitSettled,
        .frameFn = FakeDisplay.frame,
    });

    const cli = try Client.init(&opened.context);
    defer cli.deinit();

    // 0x01D2 display_snapshot (PNG with full CRC32 verification + RGBA8888)
    const snap_png = try cli.call(
        ext_wire.DisplaySnapshotAsk,
        ext_wire.DisplaySnapshotReply,
        .display_snapshot,
        .{ .format = .png },
    );
    try std.testing.expectEqual(ext_wire.DisplayFormat.png, snap_png.format);
    try std.testing.expectEqual(@as(u16, 16), snap_png.width);
    try std.testing.expectEqual(@as(u16, 16), snap_png.height);
    try verifyValidPng(snap_png.bytes, 16, 16);

    const snap_raw = try cli.call(
        ext_wire.DisplaySnapshotAsk,
        ext_wire.DisplaySnapshotReply,
        .display_snapshot,
        .{ .format = .rgba8888 },
    );
    try std.testing.expectEqual(@as(usize, 16 * 16 * 4), snap_raw.bytes.len);

    // 0x01D4 rtos_snapshot (graceful on bare-metal image)
    const rtos = try cli.call(ext_wire.RtosSnapshotAsk, ext_wire.RtosSnapshotReply, .rtos_snapshot, .{});
    try std.testing.expectEqual(@as(u8, 0), rtos.rtos_detected);

    // 0x01D8 uart_tail (cursor progression + channel filtering)
    opened.context.ext.console_ring.?.pushSlice(0, "boot:");
    opened.context.ext.console_ring.?.pushSlice(ext_wire.channel_itm, "itm!");
    opened.context.ext.console_ring.?.pushSlice(0, "ok");
    const t0 = try cli.call(
        ext_wire.UartTailAsk,
        ext_wire.UartTailReply,
        .uart_tail,
        .{ .channel = 0, .since_seq = 0, .max_bytes = 64 },
    );
    try std.testing.expectEqualStrings("boot:ok", t0.bytes);
    const t1 = try cli.call(
        ext_wire.UartTailAsk,
        ext_wire.UartTailReply,
        .uart_tail,
        .{ .channel = ext_wire.channel_all, .since_seq = t0.next_seq, .max_bytes = 64 },
    );
    try std.testing.expectEqual(@as(usize, 0), t1.bytes.len);
    const titm = try cli.call(
        ext_wire.UartTailAsk,
        ext_wire.UartTailReply,
        .uart_tail,
        .{ .channel = ext_wire.channel_itm, .since_seq = 0, .max_bytes = 64 },
    );
    try std.testing.expectEqualStrings("itm!", titm.bytes);
}

test "ext_superpowers analysis, dual-core, timeline, and failure capsule 0x01D9, 0x01DB..0x01DE" {
    var opened: setup.Served = undefined;
    try opened.open(gpa, io, test_paths.call_tree, null, null);
    defer opened.deinit();

    const cli = try Client.init(&opened.context);
    defer cli.deinit();

    // 0x01D9 regression_compare (identical -> compatible)
    const reg_ok = try cli.call(
        ext_wire_a.RegressionCompareAsk,
        ext_wire_a.RegressionCompareReply,
        .regression_compare,
        .{ .candidate_elf = opened.owner.state.bytes, .budget_steps = 200 },
    );
    try std.testing.expectEqual(ext_wire_a.RegressionVerdict.compatible, reg_ok.verdict);

    // 0x01DB reverse_watch_bisect (read-only: live cursor & memory unmoved)
    const watch_addr: u32 = 0x2200_0800;
    try opened.owner.session().write(.cpu0, watch_addr, &.{ 1, 0, 0, 0 });
    try opened.owner.session().history.?.capture(try opened.owner.session().register(.cpu0, .pc), 0, 100);
    try opened.owner.session().write(.cpu0, watch_addr, &.{ 9, 0, 0, 0 });
    const pc_before = try opened.owner.session().register(.cpu0, .pc);
    const rev = try cli.call(
        ext_wire_a.ReverseWatchBisectAsk,
        ext_wire_a.ReverseWatchBisectReply,
        .reverse_watch_bisect,
        .{ .address = watch_addr, .length = 4, .max_steps = 16 },
    );
    try std.testing.expectEqual(@as(u8, 1), rev.found);
    try std.testing.expectEqual(@as(u32, 1), rev.old_value);
    try std.testing.expectEqual(@as(u32, 9), rev.new_value);
    try std.testing.expectEqual(pc_before, try opened.owner.session().register(.cpu0, .pc));

    // 0x01DD session_timeline_summary (<500 tokens)
    const tl = try cli.call(ext_wire_a.TimelineSummaryAsk, ext_wire_a.TimelineSummaryReply, .session_timeline_summary, .{});
    try std.testing.expect(tl.branch_count >= 1);
    try std.testing.expect(tl.summary.len > 0 and tl.summary.len < 2000);

    // 0x01DE open_failure_capsule (mount .ra8bundle, restore crash state, arm rewind)
    try opened.owner.session().setRegister(.cpu0, .r0, 0x1357_2468);
    const crash_pc = try opened.owner.session().register(.cpu0, .pc);
    const capsule = try buildFailureBundle(&opened);
    defer gpa.free(capsule);
    try opened.owner.session().setRegister(.cpu0, .r0, 0x9999_9999);

    const mounted = try cli.call(
        ext_wire_a.OpenFailureCapsuleAsk,
        ext_wire_a.OpenFailureCapsuleReply,
        .open_failure_capsule,
        .{ .bundle_bytes = capsule },
    );
    try std.testing.expectEqual(@as(u8, 1), mounted.accepted);
    try std.testing.expectEqual(crash_pc, mounted.pc);
    try std.testing.expectEqualStrings("ek-ra8d2", mounted.part);
    try std.testing.expectEqual(@as(u32, 0x1357_2468), try opened.owner.session().register(.cpu0, .r0));

    // 0x01DC dual_core_sync_status (attach CPU1 after single-core history checks)
    try opened.openSecond(test_paths.call_tree_cpu1);
    const dc = try cli.call(ext_wire_a.DualCoreSyncAsk, ext_wire_a.DualCoreSyncReply, .dual_core_sync_status, .{});
    try std.testing.expectEqual(@as(u8, 1), dc.has_cpu1);
    try std.testing.expect(dc.cpu0_pc != 0);
    try std.testing.expect(dc.detail.len > 0);
}

test "ext_superpowers speculate_probe 0x01DA preserves byte-identical live state_digest and verify_scenario 0x01DF" {
    var opened: setup.Served = undefined;
    try opened.open(gpa, io, test_paths.call_tree, null, null);
    defer opened.deinit();
    try opened.owner.session().setRunBudget(.cpu0, 200);
    _ = try opened.owner.session().run(.cpu0, .cont);

    const cli = try Client.init(&opened.context);
    defer cli.deinit();

    const sram_addr: u32 = 0x2200_0C00;
    try opened.owner.session().write(.cpu0, sram_addr, &.{ 0xAA, 0xBB, 0xCC, 0xDD });
    try opened.owner.session().setRegister(.cpu0, .r0, 0x1122_3344);
    const live_before = try liveDigest(&opened);

    // Pack multi-op interventions: register write + RAM write + console input
    var iv_buf: [256]u8 = undefined;
    var iv_w: std.Io.Writer = .fixed(&iv_buf);
    try ext_wire_a.encodeIntervention(&iv_w, .{ .write_register = .{ .core = .cpu0, .reg = .r0, .value = 0xCAFE_BABE } });
    try ext_wire_a.encodeIntervention(&iv_w, .{
        .write_memory = .{ .core = .cpu0, .address = sram_addr, .bytes = "\x11\x22\x33\x44" },
    });
    try ext_wire_a.encodeIntervention(&iv_w, .{ .console_input = .{ .bytes = "probe\n" } });

    const probe = try cli.call(
        ext_wire_a.SpeculateProbeAsk,
        ext_wire_a.SpeculateProbeReply,
        .speculate_probe,
        .{ .core = .cpu0, .budget_steps = 400, .interventions = iv_w.buffered() },
    );
    try std.testing.expectEqual(@as(u8, 1), probe.state_changed);
    try std.testing.expect(probe.steps_run > 0);
    try std.testing.expectEqualSlices(u8, &live_before, probe.parent_digest);
    try std.testing.expect(!std.mem.eql(u8, probe.parent_digest, probe.shadow_digest));

    // Property assertion: live session state_digest is 100% byte-identical!
    const live_after = try liveDigest(&opened);
    try std.testing.expectEqualSlices(u8, &live_before, &live_after);
    try std.testing.expectEqual(@as(u32, 0x1122_3344), try opened.owner.session().register(.cpu0, .r0));
    var check_mem: [4]u8 = undefined;
    try opened.owner.session().read(.cpu0, sram_addr, &check_mem);
    try std.testing.expectEqualSlices(u8, &.{ 0xAA, 0xBB, 0xCC, 0xDD }, &check_mem);

    // 0x01DF verify_scenario pass + fail cases
    const pass_res = try cli.call(
        ext_wire_a.VerifyScenarioAsk,
        ext_wire_a.VerifyScenarioReply,
        .verify_scenario,
        .{ .budget_steps = 200, .max_faults = 0 },
    );
    try std.testing.expectEqual(@as(u8, 1), pass_res.passed);
    try std.testing.expectEqual(@as(u32, 0), pass_res.fault_count);

    const fail_res = try cli.call(
        ext_wire_a.VerifyScenarioAsk,
        ext_wire_a.VerifyScenarioReply,
        .verify_scenario,
        .{ .budget_steps = 200, .expect_uart = "NEVER_PRINTED_SENTINEL" },
    );
    try std.testing.expectEqual(@as(u8, 0), fail_res.passed);

    const live_final = try liveDigest(&opened);
    try std.testing.expectEqualSlices(u8, &live_before, &live_final);
}

test "ext_superpowers observer read_only allows inspection and blocks open_failure_capsule" {
    var opened: setup.Served = undefined;
    try opened.open(gpa, io, test_paths.call_tree, null, null);
    defer opened.deinit();
    opened.context.read_only = true;

    const cli = try Client.init(&opened.context);
    defer cli.deinit();

    const regs = try cli.call(ext_wire.RegistersBatchAsk, ext_wire.RegistersBatchReply, .read_registers_batch, .{});
    try std.testing.expect(regs.pc != 0);

    const blocked = try cli.rawCall(
        ext_wire_a.OpenFailureCapsuleAsk,
        .open_failure_capsule,
        .{ .bundle_bytes = "dummy" },
    );
    switch (blocked) {
        .ok => return error.ShouldHaveBeenBlocked,
        .err => |code| try std.testing.expectEqual(proto.app_codes.err_read_only, @backingInt(code)),
    }
}
