//! Core inspection RPC superpower handlers:
//! - `0x01D0` `read_registers_batch`
//! - `0x01D1` `list_points`
//! - `0x01D5` `fault_report`
//! - `0x01D6` `symbols_query`
//! - `0x01D7` `memory_search`
const std = @import("std");

const chip = @import("ra8_chip");
const ext_wire = @import("ext_wire.zig");
const handlers = @import("handlers.zig");
const proto = @import("rpc.zig");
const rpc = @import("ra8_rpc_wire");
const session_lib = @import("ra8_session");

const memmap = chip.core.memmap;
const scb_dfsr: u32 = 0xE000_ED30;
const scb_sfsr: u32 = 0xE000_EDE4;
const scb_sfar: u32 = 0xE000_EDE8;

fn appErr(comptime T: type, code_u16: u16) rpc.Outcome(T) {
    return .{ .err = @fromBackingInt(@intCast(code_u16)) };
}

pub fn readWordOrZero(sess: *session_lib.api.Session, c: session_lib.api.Core, addr: u32) u32 {
    var buf: [4]u8 = undefined;
    sess.read(c, addr, &buf) catch return 0;
    return std.mem.readInt(u32, &buf, .little);
}

fn readRegOrZero(sess: *session_lib.api.Session, c: session_lib.api.Core, r: session_lib.api.Register) u32 {
    return sess.register(c, r) catch 0;
}

/// 0x01D0: Atomic single-RTT batch read of core, FPU, MVE, and fault/security registers.
pub fn readRegistersBatch(
    context: *handlers.Context,
    args: ext_wire.RegistersBatchAsk,
) rpc.Outcome(ext_wire.RegistersBatchReply) {
    const sess = context.session orelse return appErr(ext_wire.RegistersBatchReply, proto.app_codes.no_session);
    const c = handlers.core(args.core);
    if (!sess.hasCore(c)) return appErr(ext_wire.RegistersBatchReply, proto.app_codes.no_core);

    const gpr = [_]session_lib.api.Register{
        .r0, .r1, .r2, .r3, .r4, .r5, .r6, .r7, .r8, .r9, .r10, .r11, .r12,
    };
    if (context.scratch.len < 180) return appErr(ext_wire.RegistersBatchReply, proto.app_codes.too_long);
    const r_buf = context.scratch[0..52];
    const s_buf = context.scratch[52..180];
    @memset(r_buf, 0);
    @memset(s_buf, 0);
    var out: ext_wire.RegistersBatchReply = .{
        .core = args.core,
        .state_epoch = context.ext.state_epoch,
        .r_bytes = r_buf,
        .sp = readRegOrZero(sess, c, .sp),
        .lr = readRegOrZero(sess, c, .lr),
        .pc = readRegOrZero(sess, c, .pc),
        .xpsr = readRegOrZero(sess, c, .xpsr),
        .msp = readRegOrZero(sess, c, .msp),
        .psp = readRegOrZero(sess, c, .psp),
        .msplim = readRegOrZero(sess, c, .msplim),
        .psplim = readRegOrZero(sess, c, .psplim),
        .primask = readRegOrZero(sess, c, .primask),
        .basepri = readRegOrZero(sess, c, .basepri),
        .faultmask = readRegOrZero(sess, c, .faultmask),
        .control = readRegOrZero(sess, c, .control),
        .fpscr = 0,
        .vpr = 0,
        .has_fpu = 0,
        .has_mve = 0,
        .s_bytes = s_buf,
        .cfsr = readWordOrZero(sess, c, memmap.scb.cfsr),
        .hfsr = readWordOrZero(sess, c, memmap.scb.hfsr),
        .dfsr = readWordOrZero(sess, c, scb_dfsr),
        .mmfar = readWordOrZero(sess, c, memmap.scb.mmfar),
        .bfar = readWordOrZero(sess, c, memmap.scb.bfar),
        .afsr = readWordOrZero(sess, c, memmap.scb.afsr),
        .sfsr = readWordOrZero(sess, c, scb_sfsr),
        .sfar = readWordOrZero(sess, c, scb_sfar),
        .control_ns = 0,
        .msp_ns = 0,
        .psp_ns = 0,
    };
    for (gpr, 0..) |reg, i| {
        std.mem.writeInt(u32, r_buf[i * 4 ..][0..4], readRegOrZero(sess, c, reg), .little);
    }
    populateCpuExtras(context, args.core, s_buf, &out);
    return .{ .ok = out };
}

fn populateCpuExtras(ctx: *handlers.Context, which: proto.Core, s_buf: []u8, out: *ext_wire.RegistersBatchReply) void {
    const h = ctx.ext.owner_harness orelse return;
    const cpu_ptr: ?*const chip.core.cpu.cpu.Cpu = if (which == .cpu0)
        h.primaryCpu()
    else if (h.state.files.pair) |pair|
        &pair.core.cpu
    else
        null;
    const cpu = cpu_ptr orelse return;
    out.has_fpu = @intFromBool(cpu.profile.fpu != .none);
    out.has_mve = @intFromBool(cpu.profile.mve);
    out.fpscr = @bitCast(cpu.fp.fpscr);
    out.vpr = @bitCast(cpu.fp.vpr);
    for (cpu.fp.bank.s, 0..) |word, i| {
        std.mem.writeInt(u32, s_buf[i * 4 ..][0..4], word, .little);
    }
    if (cpu.banked.current == .secure) {
        out.control_ns = cpu.banked.other.control;
        out.msp_ns = cpu.banked.other.msp;
        out.psp_ns = cpu.banked.other.psp;
    } else {
        out.control_ns = cpu.regs.control;
        out.msp_ns = cpu.regs.msp;
        out.psp_ns = cpu.regs.psp;
    }
}

/// 0x01D1: List all active breakpoints, deferred named breakpoints, and watchpoints.
pub fn listPoints(context: *handlers.Context, args: ext_wire.ListPointsAsk) rpc.Outcome(ext_wire.ListPointsReply) {
    const sess = context.session orelse return appErr(ext_wire.ListPointsReply, proto.app_codes.no_session);
    const c = handlers.core(args.core);
    const machine = sess.machine(c) catch return appErr(ext_wire.ListPointsReply, proto.app_codes.no_core);

    const cap = @min(context.scratch.len, ext_wire.max_entries_blob);
    var w: std.Io.Writer = .fixed(context.scratch[0..cap]);
    var bp_count: u16 = 0;
    var wp_count: u16 = 0;

    for (machine.breaks.slots[0..machine.breaks.len]) |slot| {
        ext_wire.appendPointRow(&w, .{
            .kind = .breakpoint,
            .id = slot.id,
            .address = slot.point.address,
            .length = 2,
            .access = 0,
            .enabled = @intFromBool(slot.enabled),
            .hits = slot.point.seen,
            .name = "",
        }) catch break;
        bp_count += 1;
    }
    for (machine.watches.slots[0..machine.watches.len]) |slot| {
        const span_len: u32 = (slot.watch.last -| slot.watch.first) +| 1;
        ext_wire.appendPointRow(&w, .{
            .kind = .watchpoint,
            .id = slot.id,
            .address = slot.watch.first,
            .length = span_len,
            .access = @backingInt(slot.watch.kind),
            .enabled = @intFromBool(slot.enabled),
            .hits = slot.watch.seen,
            .name = "",
        }) catch break;
        wp_count += 1;
    }

    return .{ .ok = .{
        .core = args.core,
        .breakpoint_count = bp_count,
        .watchpoint_count = wp_count,
        .deferred_count = 0,
        .entries = w.buffered(),
    } };
}

/// 0x01D5: Structured hardware-truth fault report (SCB, MPU, SAU, ECC, WDT, POEG, stacked frame).
pub fn faultReport(context: *handlers.Context, args: ext_wire.FaultReportAsk) rpc.Outcome(ext_wire.FaultReportReply) {
    const sess = context.session orelse return appErr(ext_wire.FaultReportReply, proto.app_codes.no_session);
    const c = handlers.core(args.core);
    if (!sess.hasCore(c)) return appErr(ext_wire.FaultReportReply, proto.app_codes.no_core);

    var out: ext_wire.FaultReportReply = .{
        .core = args.core,
        .cfsr = readWordOrZero(sess, c, memmap.scb.cfsr),
        .hfsr = readWordOrZero(sess, c, memmap.scb.hfsr),
        .dfsr = readWordOrZero(sess, c, scb_dfsr),
        .mmfar = readWordOrZero(sess, c, memmap.scb.mmfar),
        .bfar = readWordOrZero(sess, c, memmap.scb.bfar),
        .afsr = readWordOrZero(sess, c, memmap.scb.afsr),
        .sfsr = readWordOrZero(sess, c, scb_sfsr),
        .sfar = readWordOrZero(sess, c, scb_sfar),
        .mpu_faults = 0,
        .mpu_addr = 0,
        .mpu_region = -1,
        .sau_domain = 0,
        .ecc_single = 0,
        .ecc_double = 0,
        .wdt_underflows = 0,
        .iwdt_underflows = 0,
        .poeg_trips = 0,
        .bus_raised = 0,
        .bus_escalated = 0,
        .stacked_valid = 0,
        .stacked_bytes = "",
        .summary = "",
    };

    populateBoardFaults(context, args.core, &out);
    const stack_off: usize = if (context.scratch.len >= 32) 32 else 0;
    if (stack_off == 32) readStackedFrame(sess, c, context.scratch[0..32], &out);

    const cap = @min(context.scratch.len - stack_off, 4096);
    var w: std.Io.Writer = .fixed(context.scratch[stack_off .. stack_off + cap]);
    const fmt = "CFSR=0x{x:0>8} HFSR=0x{x:0>8} MMFAR=0x{x:0>8} BFAR=0x{x:0>8} " ++
        "MPU={d} BUS={d}/{d} WDT={d}/{d} POEG={d} ECC={d}/{d}";
    w.print(fmt, .{
        out.cfsr,            out.hfsr,       out.mmfar,         out.bfar,
        out.mpu_faults,      out.bus_raised, out.bus_escalated, out.wdt_underflows,
        out.iwdt_underflows, out.poeg_trips, out.ecc_single,    out.ecc_double,
    }) catch |err| std.log.warn("fault_report summary truncated: {s}", .{@errorName(err)});
    out.summary = w.buffered();
    return .{ .ok = out };
}

fn populateBoardFaults(context: *handlers.Context, which: proto.Core, out: *ext_wire.FaultReportReply) void {
    const h = context.ext.owner_harness orelse return;
    const board = h.board();
    const latch = if (which == .cpu1)
        if (h.state.files.pair) |pair| pair.second.guard.latch else board.guard.latch
    else
        board.guard.latch;
    out.mpu_faults = @intCast(@min(latch.violations, std.math.maxInt(u32)));
    if (latch.pending) |v| out.mpu_addr = v.address;
    out.wdt_underflows = board.watchdog.underflows;
    out.iwdt_underflows = board.heartbeat.underflows;
    for (&board.shutoff.groups) |*g| {
        out.poeg_trips +|= g.asserts;
    }
    out.ecc_single = @popCount(board.ecc.esr & 0x5555);
    out.ecc_double = @popCount(board.ecc.esr & 0xAAAA);
    out.bus_raised = h.state.bus_tally.raised;
    out.bus_escalated = h.state.bus_tally.escalated;
}

fn readStackedFrame(
    sess: *session_lib.api.Session,
    c: session_lib.api.Core,
    dst: []u8,
    out: *ext_wire.FaultReportReply,
) void {
    const sp = readRegOrZero(sess, c, .sp);
    if (sp == 0 or dst.len < 32) return;
    sess.read(c, sp, dst[0..32]) catch return;
    out.stacked_valid = 1;
    out.stacked_bytes = dst[0..32];
}

/// 0x01D6: Query ELF symbols by prefix/substring or covering address.
pub fn symbolsQuery(
    context: *handlers.Context,
    args: ext_wire.SymbolsQueryAsk,
) rpc.Outcome(ext_wire.SymbolsQueryReply) {
    const mapping = context.mapping orelse return appErr(ext_wire.SymbolsQueryReply, proto.app_codes.refused);
    const img_fn = mapping.imageFn orelse return appErr(ext_wire.SymbolsQueryReply, proto.app_codes.refused);
    const img = img_fn(mapping.context, @backingInt(args.core)) orelse
        return appErr(ext_wire.SymbolsQueryReply, proto.app_codes.no_core);

    const cap = @min(context.scratch.len, ext_wire.max_entries_blob);
    var w: std.Io.Writer = .fixed(context.scratch[0..cap]);
    if (args.by_address != 0) return querySymbolByAddress(args, img, &w);

    const limit: u16 = @min(@max(args.max_results, 1), 256);
    var matched: u32 = 0;
    var returned: u16 = 0;
    var walk = session_lib.symbols.Walk.init(img);
    while (walk.next()) |sym| {
        if (sym.name.len == 0) continue;
        if (args.query.len != 0 and !containsIgnoreCase(sym.name, args.query)) continue;
        matched += 1;
        if (returned < limit) {
            ext_wire.appendSymbolRow(&w, .{
                .address = sym.value,
                .size = sym.size,
                .kind = sym.kind,
                .name = sym.name,
            }) catch break;
            returned += 1;
        }
    }
    return .{ .ok = .{
        .core = args.core,
        .total_matched = matched,
        .returned = returned,
        .entries = w.buffered(),
    } };
}

fn querySymbolByAddress(
    args: ext_wire.SymbolsQueryAsk,
    img: session_lib.symbols.Image,
    w: *std.Io.Writer,
) rpc.Outcome(ext_wire.SymbolsQueryReply) {
    var matched: u32 = 0;
    var returned: u16 = 0;
    if (session_lib.symbols.inside(img, args.address)) |hit| {
        matched = 1;
        const base = args.address -% hit.offset;
        if (ext_wire.appendSymbolRow(w, .{ .address = base, .size = 0, .kind = 2, .name = hit.name })) {
            returned = 1;
        } else |err| {
            std.log.warn("symbols_query encode failed: {s}", .{@errorName(err)});
        }
    }
    return .{ .ok = .{
        .core = args.core,
        .total_matched = matched,
        .returned = returned,
        .entries = w.buffered(),
    } };
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

const ScanState = struct {
    hits_w: *std.Io.Writer,
    hit_count: u16 = 0,
    max_hits: u16,
    truncated: u8 = 0,
};

fn scanChunk(chunk: []const u8, step: u32, base_addr: u32, pattern: []const u8, st: *ScanState) ?u32 {
    if (chunk.len < pattern.len) return null;
    const end_pos: usize = @min(step, chunk.len - pattern.len + 1);
    var pos: usize = 0;
    while (pos < end_pos) : (pos += 1) {
        if (!std.mem.eql(u8, chunk[pos .. pos + pattern.len], pattern)) continue;
        if (st.hit_count >= st.max_hits) {
            st.truncated = 1;
            return @intCast(pos);
        }
        st.hits_w.writeInt(u32, base_addr +% @as(u32, @intCast(pos)), .little) catch {
            st.truncated = 1;
            return @intCast(pos);
        };
        st.hit_count += 1;
    }
    return null;
}

/// 0x01D7: Bounded server-side byte pattern search across guest memory.
pub fn memorySearch(
    context: *handlers.Context,
    args: ext_wire.MemorySearchAsk,
) rpc.Outcome(ext_wire.MemorySearchReply) {
    const sess = context.session orelse return appErr(ext_wire.MemorySearchReply, proto.app_codes.no_session);
    if (args.pattern.len == 0 or args.length == 0) return .{ .err = .bad_args };
    const c = handlers.core(args.core);
    if (!sess.hasCore(c)) return appErr(ext_wire.MemorySearchReply, proto.app_codes.no_core);

    const max_scan: u32 = 4 * 1024 * 1024;
    const scan_len: u32 = @min(args.length, max_scan);
    const hits_buf = context.scratch[0..@min(context.scratch.len, 256 * 4)];
    var hits_w: std.Io.Writer = .fixed(hits_buf);
    var st: ScanState = .{
        .hits_w = &hits_w,
        .max_hits = @min(@max(args.max_hits, 1), 256),
        .truncated = if (args.length > max_scan) 1 else 0,
    };

    var chunk: [4096 + 256]u8 = undefined;
    var offset: u32 = 0;
    while (offset < scan_len) {
        const rem = scan_len - offset;
        const step: u32 = @min(rem, 4096);
        const read_len: usize = @min(rem, step + args.pattern.len - 1);
        const addr = std.math.add(u32, args.start, offset) catch break;
        sess.read(c, addr, chunk[0..read_len]) catch {
            offset += step;
            continue;
        };
        if (scanChunk(chunk[0..read_len], step, addr, args.pattern, &st)) |stopped_at| {
            return .{ .ok = .{
                .core = args.core,
                .scanned_bytes = offset + stopped_at,
                .hit_count = st.hit_count,
                .truncated = st.truncated,
                .hits = hits_w.buffered(),
            } };
        }
        offset += step;
    }

    return .{ .ok = .{
        .core = args.core,
        .scanned_bytes = scan_len,
        .hit_count = st.hit_count,
        .truncated = st.truncated,
        .hits = hits_w.buffered(),
    } };
}
