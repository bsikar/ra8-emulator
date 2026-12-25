//! Atomic CoW speculative execution and declarative scenario verification:
//! - `0x01DA` `speculate_probe`
//! - `0x01DF` `verify_scenario`
const std = @import("std");

const chip = @import("ra8_chip");
const components = @import("ra8_components");
const ext_wire_a = @import("ext_wire_analysis.zig");
const handlers = @import("handlers.zig");
const png = @import("ra8_render").png;
const proto = @import("rpc.zig");
const rpc = @import("ra8_rpc_wire");
const session_lib = @import("ra8_session");
const shadow_pool = @import("../shadow_pool.zig");
const stopped_mod = @import("stopped.zig");

const memmap = chip.core.memmap;
const state_digest = session_lib.history_state_digest;
const max_speculate_budget: u64 = 10_000_000;

fn appErr(comptime T: type, code_u16: u16) rpc.Outcome(T) {
    return .{ .err = @fromBackingInt(@intCast(code_u16)) };
}

fn digestHarness(gpa: std.mem.Allocator, h: *session_lib.harness.Harness) !state_digest.Digest {
    var out = std.Io.Writer.Allocating.init(gpa);
    defer out.deinit();
    try h.state.files.writeTo(&out.writer);
    return state_digest.digest(out.written(), .{ .a = null, .b = null });
}

fn readWordOrZero(sess: *session_lib.api.Session, c: session_lib.api.Core, addr: u32) u32 {
    var buf: [4]u8 = undefined;
    sess.read(c, addr, &buf) catch return 0;
    return std.mem.readInt(u32, &buf, .little);
}

fn applyInterventions(shadow: *shadow_pool.Shadow, bytes: []const u8) !void {
    if (bytes.len == 0) return;
    const sess = shadow.sessionApi();
    var view: ext_wire_a.InterventionView = .{ .bytes = bytes };
    while (try view.next()) |op| {
        switch (op) {
            .write_register => |x| {
                const reg = std.meta.stringToEnum(session_lib.api.Register, @tagName(x.reg)) orelse
                    return error.BadIntervention;
                try sess.setRegister(handlers.core(x.core), reg, x.value);
            },
            .write_memory => |x| try sess.write(handlers.core(x.core), x.address, x.bytes),
            .set_fault => |x| {
                const wanted = try components.fault.spec.parse(x.spec);
                try sess.setFault(handlers.core(x.core), wanted.target.at, wanted.mode);
            },
            .clear_fault => |x| {
                const at = try components.endpoint.parse(x.endpoint);
                try sess.clearFault(handlers.core(x.core), at);
            },
            .plug => |x| {
                const req = try components.request.parse(x.spec);
                try sess.plug(handlers.core(x.core), req.at, req.name);
            },
            .unplug => |x| {
                const at = try components.endpoint.parse(x.endpoint);
                try sess.unplug(handlers.core(x.core), at);
            },
            .console_input => |x| shadow.harness.board().serial.feedConsole(x.bytes),
        }
    }
}

fn collectUart(sess: *session_lib.api.Session, sub_id: usize, out: []u8) usize {
    var written: usize = 0;
    var events: [64]session_lib.api.Event = undefined;
    while (written < out.len) {
        const read = sess.pollEvents(sub_id, &events) orelse break;
        for (events[0..read.count]) |ev| {
            if (ev.kind != .uart_byte or written >= out.len) continue;
            out[written] = ev.payload.uart.byte;
            written += 1;
        }
        if (read.count < events.len) break;
    }
    return written;
}

/// 0x01DA: Atomic CoW what-if sandbox via `ShadowPool`.
pub fn speculateProbe(
    context: *handlers.Context,
    args: ext_wire_a.SpeculateProbeAsk,
) rpc.Outcome(ext_wire_a.SpeculateProbeReply) {
    if (args.budget_steps == 0 or args.budget_steps > max_speculate_budget) return .{ .err = .bad_args };
    const h = context.ext.owner_harness orelse {
        return appErr(ext_wire_a.SpeculateProbeReply, proto.app_codes.no_session);
    };
    const gpa = context.gpa orelse return appErr(ext_wire_a.SpeculateProbeReply, proto.app_codes.refused);
    const io = context.ext.io orelse return appErr(ext_wire_a.SpeculateProbeReply, proto.app_codes.refused);

    const parent_digest = digestHarness(gpa, h) catch return .{ .err = .failed };

    var owned_pool: ?shadow_pool.ShadowPool = null;
    defer if (owned_pool) |*p| p.deinit();
    const pool: *shadow_pool.ShadowPool = context.ext.shadow_pool orelse blk: {
        owned_pool = shadow_pool.ShadowPool.init(gpa, io, .{});
        break :blk &owned_pool.?;
    };

    const now_ns: u64 = @intCast(@max(std.Io.Clock.awake.now(io).nanoseconds, 0));
    const shadow_id = pool.forkFromHarness("speculate_probe", h, null, null, now_ns) catch {
        return appErr(ext_wire_a.SpeculateProbeReply, proto.app_codes.refused);
    };
    defer _ = pool.destroy(shadow_id);

    const sh = pool.get(shadow_id, now_ns) orelse return .{ .err = .failed };
    const sub_id = sh.sessionApi().subscribe() catch return .{ .err = .failed };
    defer sh.sessionApi().unsubscribe(sub_id);

    applyInterventions(sh, args.interventions) catch return .{ .err = .bad_args };

    const c = handlers.core(args.core);
    const start_ns = sh.sessionApi().now() catch 0;
    const start_retired = sh.harness.primaryCpu().retired;
    const ended = sh.runCooperative(c, .cont, args.budget_steps, null) catch {
        return appErr(ext_wire_a.SpeculateProbeReply, proto.app_codes.refused);
    };
    const end_ns = sh.sessionApi().now() catch start_ns;
    const steps_run = sh.harness.primaryCpu().retired -| start_retired;

    const shadow_digest = digestHarness(gpa, &sh.harness) catch return .{ .err = .failed };
    if (context.scratch.len < 32) return appErr(ext_wire_a.SpeculateProbeReply, proto.app_codes.too_long);
    @memcpy(context.scratch[0..16], &parent_digest);
    @memcpy(context.scratch[16..32], &shadow_digest);
    const uart_cap = @min(context.scratch.len - 32, 16_384);
    const uart_len = collectUart(sh.sessionApi(), sub_id, context.scratch[32 .. 32 + uart_cap]);
    const png_slice = captureOptionalPng(gpa, sh, args.capture_display != 0, context.scratch[32 + uart_len ..]);

    return .{ .ok = .{
        .stop_reason = stopped_mod.reported(sh.sessionApi(), args.core, ended).reason,
        .pc = sh.sessionApi().register(c, .pc) catch 0,
        .steps_run = steps_run,
        .virtual_ns_delta = end_ns -| start_ns,
        .cfsr = readWordOrZero(sh.sessionApi(), c, memmap.scb.cfsr),
        .hfsr = readWordOrZero(sh.sessionApi(), c, memmap.scb.hfsr),
        .parent_digest = context.scratch[0..16],
        .shadow_digest = context.scratch[16..32],
        .state_changed = @intFromBool(!std.mem.eql(u8, &parent_digest, &shadow_digest)),
        .uart_delta = context.scratch[32 .. 32 + uart_len],
        .display_png = png_slice,
    } };
}

fn captureOptionalPng(gpa: std.mem.Allocator, sh: *shadow_pool.Shadow, want: bool, scratch: []u8) []const u8 {
    if (!want or scratch.len < 64) return "";
    var frame = sh.sessionApi().frame(gpa) catch return "";
    defer frame.deinit(gpa);
    const rgba_len = std.math.mul(usize, frame.width * frame.height, 4) catch return "";
    const rgba = gpa.alloc(u8, rgba_len) catch return "";
    defer gpa.free(rgba);
    for (frame.pixels, 0..) |gray, i| {
        rgba[i * 4 + 0] = gray;
        rgba[i * 4 + 1] = gray;
        rgba[i * 4 + 2] = gray;
        rgba[i * 4 + 3] = 0xFF;
    }
    var w: std.Io.Writer = .fixed(scratch[0..@min(scratch.len, 262_144)]);
    png.encode(gpa, &w, frame.width, frame.height, rgba) catch return "";
    return w.buffered();
}

/// 0x01DF: Execute a declarative scenario (with optional fault schedule) in an isolated CoW shadow.
pub fn verifyScenario(
    context: *handlers.Context,
    args: ext_wire_a.VerifyScenarioAsk,
) rpc.Outcome(ext_wire_a.VerifyScenarioReply) {
    if (args.budget_steps == 0 or args.budget_steps > max_speculate_budget) return .{ .err = .bad_args };
    const h = context.ext.owner_harness orelse {
        return appErr(ext_wire_a.VerifyScenarioReply, proto.app_codes.no_session);
    };
    const gpa = context.gpa orelse return appErr(ext_wire_a.VerifyScenarioReply, proto.app_codes.refused);
    const io = context.ext.io orelse return appErr(ext_wire_a.VerifyScenarioReply, proto.app_codes.refused);

    var owned_pool: ?shadow_pool.ShadowPool = null;
    defer if (owned_pool) |*p| p.deinit();
    const pool: *shadow_pool.ShadowPool = context.ext.shadow_pool orelse blk: {
        owned_pool = shadow_pool.ShadowPool.init(gpa, io, .{});
        break :blk &owned_pool.?;
    };

    const now_ns: u64 = @intCast(@max(std.Io.Clock.awake.now(io).nanoseconds, 0));
    const shadow_id = pool.forkFromHarness("verify_scenario", h, null, null, now_ns) catch {
        return appErr(ext_wire_a.VerifyScenarioReply, proto.app_codes.refused);
    };
    defer _ = pool.destroy(shadow_id);

    const sh = pool.get(shadow_id, now_ns) orelse return .{ .err = .failed };
    return evaluateScenario(context, sh, args);
}

fn evaluateScenario(
    context: *handlers.Context,
    sh: *shadow_pool.Shadow,
    args: ext_wire_a.VerifyScenarioAsk,
) rpc.Outcome(ext_wire_a.VerifyScenarioReply) {
    const sub_id = sh.sessionApi().subscribe() catch return .{ .err = .failed };
    defer sh.sessionApi().unsubscribe(sub_id);

    applyInterventions(sh, args.interventions) catch return .{ .err = .bad_args };

    const start_retired = sh.harness.primaryCpu().retired;
    const ended = sh.runCooperative(.cpu0, .cont, args.budget_steps, null) catch {
        return appErr(ext_wire_a.VerifyScenarioReply, proto.app_codes.refused);
    };
    const steps_run = sh.harness.primaryCpu().retired -| start_retired;
    const vns = sh.sessionApi().now() catch 0;

    const uart_cap = @min(context.scratch.len, 16_384);
    const uart_len = collectUart(sh.sessionApi(), sub_id, context.scratch[0..uart_cap]);
    const uart_out = context.scratch[0..uart_len];

    const fault_count = countShadowFaults(sh);
    const expect_ok = args.expect_uart.len == 0 or std.mem.indexOf(u8, uart_out, args.expect_uart) != null;
    const forbid_ok = args.forbid_uart.len == 0 or std.mem.indexOf(u8, uart_out, args.forbid_uart) == null;
    const faults_ok = fault_count <= args.max_faults;
    const passed: u8 = @intFromBool(expect_ok and forbid_ok and faults_ok);

    const vcap = @min(context.scratch.len - uart_len, 2048);
    var vw: std.Io.Writer = .fixed(context.scratch[uart_len .. uart_len + vcap]);
    vw.print("{s}: expect={s} forbid={s} faults={d}/{d}", .{
        if (passed != 0) "PASS" else "FAIL",
        if (expect_ok) "ok" else "miss",
        if (forbid_ok) "ok" else "hit",
        fault_count,
        args.max_faults,
    }) catch |err| std.log.warn("verify_scenario verdict truncated: {s}", .{@errorName(err)});

    return .{ .ok = .{
        .passed = passed,
        .stop_reason = stopped_mod.reported(sh.sessionApi(), .cpu0, ended).reason,
        .fault_count = fault_count,
        .steps_run = steps_run,
        .virtual_ns = vns,
        .uart_out = uart_out,
        .verdict = vw.buffered(),
    } };
}

fn countShadowFaults(sh: *shadow_pool.Shadow) u32 {
    const board = sh.harness.board();
    var total: u32 = @intCast(@min(board.guard.latch.violations, std.math.maxInt(u32)));
    total +|= sh.harness.state.bus_tally.raised;
    total +|= board.watchdog.underflows;
    total +|= board.heartbeat.underflows;
    for (&board.shutoff.groups) |*g| {
        total +|= g.asserts;
    }
    if (readWordOrZero(sh.sessionApi(), .cpu0, memmap.scb.cfsr) != 0) total +|= 1;
    if (readWordOrZero(sh.sessionApi(), .cpu0, memmap.scb.hfsr) != 0) total +|= 1;
    return total;
}
