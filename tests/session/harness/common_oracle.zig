//! Independent COMMON whole-state qualification oracle (QTR-002 & QTR-003).
//! Inspects all 59 Cortex registers + hidden CPU state, all 12 backing spaces,
//! TrustZone & cross-core aliases, scheduler grid, CPU1 Second private units,
//! debug units (excluding only Units.count run-bookkeeping), board peripherals,
//! and attachment/fault graphs — with zero production snapshot codec calls.
const std = @import("std");
const ra8 = @import("ra8");
pub const hash = @import("common_hash.zig");
pub const spaces = @import("common_spaces.zig");
pub const board_oracle = @import("common_board_oracle.zig");
pub const attach_oracle = @import("common_attach_oracle.zig");

pub const Digest = hash.Digest;
pub const Position = hash.Position;
pub const Stream = hash.Stream;
const Hasher = hash.Hasher;

const Harness = ra8.session.harness.Harness;
const Cpu = ra8.chip.core.cpu.cpu.Cpu;
const Cortex = ra8.chip.core.cpu.cortex.Cortex;
const ZigCore = ra8.session.zig.core.ZigCore;
const Machine = ra8.session.stop_machine.Machine;
const Driver = ra8.session.step_hook.Driver;
const Pair = ra8.chip.core.second.core.zig.run.Driver;
const NvicSource = ra8.chip.core.cpu.exception.nvic_source.NvicSource;
const BoardBoundary = ra8.session.board.boundary.BoardBoundary;
const Ended = ra8.session.zig.drive.Ended;

const cpu_included = .{
    "regs",                "fp",            "retired", "slots",     "sync_entries",
    "vtor",                "raised",        "active",  "exclusive", "banked",
    "entering_non_secure", "secure_faults", "event",   "booted",    "waiting",
    "profile",
};

const cpu_excluded = .{
    .{ .name = "bus", .reason = "Host bus callback vtable wiring" },
    .{ .name = "idle_cycles", .reason = "Host run-report sleep telemetry counter" },
    .{ .name = "metrics_epoch", .reason = "Host device_metrics sampling epoch" },
    .{ .name = "retire_listener", .reason = "Debugger/profiler retire callback" },
    .{ .name = "fetch_guard", .reason = "Debugger/boundary fetch guard callback" },
    .{ .name = "source", .reason = "Exception source callback vtable" },
    .{ .name = "quiet", .reason = "Derived poll shortcut pointer" },
    .{ .name = "cut", .reason = "SysTick cut latch pointer" },
    .{ .name = "until", .reason = "Host console-until stop pointer" },
    .{ .name = "decoded", .reason = "Derived instruction decode cache pointer" },
    .{ .name = "blocks", .reason = "Derived basic-block cache pointer" },
    .{ .name = "attribution", .reason = "SAU/IDAU callback vtable wiring" },
    .{ .name = "mpu", .reason = "MPU check pointer wiring" },
    .{ .name = "event_sender", .reason = "Cross-core SEV callback wiring" },
    .{ .name = "trip", .reason = "Derived calm-loop acceleration watch" },
};

const machine_included = .{ "fpb", "dwt", "itm", "dcb", "unit_pending", "monitor_pending", "halting" };
const machine_excluded = .{
    .{ .name = "breaks", .reason = "Debugger breakpoint table outside guest state" },
    .{ .name = "watches", .reason = "Debugger watchpoint table outside guest state" },
    .{ .name = "next_id", .reason = "Debugger point ID allocator" },
    .{ .name = "mode", .reason = "Transient halted/running debugger control" },
    .{ .name = "resumed", .reason = "Transient resume flag" },
    .{ .name = "halt_pending", .reason = "Transient halt request flag" },
    .{ .name = "target", .reason = "Transient single-step target" },
    .{ .name = "hits", .reason = "Transient watchpoint hit buffer" },
    .{ .name = "hits_len", .reason = "Transient watchpoint hit count" },
    .{ .name = "hits_overflow", .reason = "Transient watchpoint overflow flag" },
    .{ .name = "unit_held", .reason = "Transient FPB/DWT hold mask" },
    .{ .name = "unit_taken", .reason = "Transient FPB/DWT taken flag" },
    .{ .name = "monitor_extra", .reason = "Transient debug monitor scratch" },
};

comptime {
    if (std.meta.tags(Cortex).len != 59) {
        @compileError("Expected all 59 Cortex architectural registers");
    }
    if (!hash.classified(Cpu, cpu_included, cpu_excluded)) {
        @compileError("Unclassified Cpu field in COMMON oracle");
    }
    if (!hash.classified(Machine, machine_included, machine_excluded)) {
        @compileError("Unclassified Machine field in COMMON oracle");
    }
    if (!hash.classified(Driver, .{"cycles"}, .{
        .{ .name = "machine", .reason = "Session Machine pointer" },
        .{ .name = "last", .reason = "Transient step state" },
        .{ .name = "latch", .reason = "Session latch pointer" },
        .{ .name = "unit_dirty", .reason = "Derived unit-dirty flag" },
    })) @compileError("Unclassified Driver field in COMMON oracle");
    if (!hash.classified(Pair, .{ "second", "core", "ns_timebase", "store", "cycle_remainder", "last_ran", "turn_state" }, .{
        .{ .name = "wiring", .reason = "Boundary wiring pointers" },
        .{ .name = "timebase_errors", .reason = "Diagnostic counter; not guest state" },
    })) @compileError("Unclassified Pair field in COMMON oracle");
    if (!hash.classified(BoardBoundary, .{ "timebase", "ns_timebase", "saved", "chunk" }, .{
        .{ .name = "board", .reason = "Board pointer" },
        .{ .name = "core", .reason = "CPU0 Guest handle" },
        .{ .name = "cpu", .reason = "CPU0 pointer" },
        .{ .name = "reboot", .reason = "Reboot pointer" },
        .{ .name = "selected", .reason = "Debugger selected core view" },
        .{ .name = "second", .reason = "Second pointer" },
        .{ .name = "second_memory", .reason = "CPU1 Guest handle" },
        .{ .name = "pair", .reason = "Pair pointer" },
        .{ .name = "cut", .reason = "Transient cut wiring; consumed state is in saved.cut" },
        .{ .name = "idle_skip", .reason = "Immutable root grid option" },
    })) @compileError("Unclassified BoardBoundary field in COMMON oracle");
}

pub const Capture = struct {
    position: Position,
    cores: [2]?Digest,
    stores: [2]?Digest,
    spaces: Digest,
    aliases: spaces.AliasState,
    fabric: Digest,
    scheduler: Digest,
    second_units: ?Digest,
    debug_units: Digest,
    peripherals: Digest,
    attachments: Digest,

    pub fn first(a: Capture, b: Capture) ?[]const u8 {
        inline for (.{
            "position", "cores",       "aliases",      "stores",
            "spaces",   "scheduler",   "second_units", "debug_units",
            "fabric",   "peripherals", "attachments",
        }) |domain| {
            if (!std.meta.eql(@field(a, domain), @field(b, domain))) return domain;
        }
        return null;
    }
};

/// Hashes all 59 Cortex architectural registers via ZigCore PLUS all raw
/// architectural, FPU/MVE, security/banked, exclusive, active, and lifecycle
/// fields on `Cpu`.
pub fn core(cpu: *const Cpu) Digest {
    var h: Hasher = .{};
    const view: ZigCore = .{ .cpu = @constCast(cpu) };
    inline for (std.meta.tags(Cortex)) |reg_tag| {
        h.auto(reg_tag);
        h.int(view.register(reg_tag));
    }
    inline for (.{
        "regs",                "fp",            "retired", "slots",     "sync_entries",
        "booted",              "vtor",          "raised",  "exclusive", "banked",
        "entering_non_secure", "secure_faults", "event",   "waiting",   "profile",
    }) |name| {
        h.auto(@field(cpu, name));
    }
    const depth = @min(cpu.active.depth, cpu.active.stack.len);
    h.int(cpu.active.depth);
    for (cpu.active.stack[0..depth]) |entry| h.auto(entry);
    return h.final();
}

fn hashNvicModel(h: *Hasher, src: *const NvicSource) void {
    var model = src.model;
    const depth = @min(model.depth, model.active.len);
    for (model.active[depth..]) |*entry| entry.* = std.mem.zeroes(@TypeOf(entry.*));
    h.auto(model);
    h.auto(src.last_non_secure);
}

/// Direct inspection of CPU1's Second private units, Pair turn/timebase state,
/// and CPU1 NVIC pending model without production snapshot codecs.
pub fn secondUnits(pair: *const Pair) Digest {
    var h: Hasher = .{};
    h.autoExcept(pair.second, .{ "state", "guard.unit" });
    var state = pair.second.state;
    const depth = @min(state.interrupts.depth, state.interrupts.active.len);
    for (state.interrupts.active[depth..]) |*entry| entry.* = std.mem.zeroes(@TypeOf(entry.*));
    h.autoExcept(state, .{ "wiring", "dividers", "timebase", "fault" });
    h.auto(if (state.dividers) |div| @as(?u16, div.*) else @as(?u16, null));
    h.boolean(state.fault != null);
    if (state.fault) |flt| {
        h.int(flt.pc);
        h.auto(flt.access);
    }
    h.autoExcept(state.timebase, .{ "per_chunk", "words" });
    h.autoExcept(pair.ns_timebase, .{ "per_chunk", "words" });
    h.int(pair.cycle_remainder);
    h.int(pair.last_ran);
    h.auto(pair.turn_state);
    hashNvicModel(&h, &pair.core.pending);
    return h.final();
}

pub fn scheduler(h_ptr: *Harness, ended: ?Ended) Digest {
    var h: Hasher = .{};
    h.auto(h_ptr.state.edge.saved);
    h.autoExcept(h_ptr.state.edge.timebase, .{ "per_chunk", "words" });
    h.autoExcept(h_ptr.state.edge.ns_timebase, .{ "per_chunk", "words" });
    h.auto(if (h_ptr.state.edge.chunk) |ch| @as(?u64, ch.mark) else @as(?u64, null));
    if (h_ptr.state.files.pair) |pair| {
        h.int(pair.second.state.ran);
        h.int(pair.cycle_remainder);
        h.int(pair.last_ran);
        h.auto(pair.turn_state);
    }
    h.auto(ended);
    return h.final();
}

/// Excludes ONLY `Units.count` (`session.live.clock` / `other.clock`) per-run
/// command bookkeeping so straight vs split vs random-budget runs match.
pub fn debugUnits(h_ptr: *Harness) !Digest {
    var h: Hasher = .{};
    const count: usize = if (h_ptr.state.files.pair != null) 2 else 1;
    h.int(@as(u8, @intCast(count)));
    for (0..count) |idx| {
        const machine = try h_ptr.session().machine(@fromBackingInt(@intCast(idx)));
        inline for (.{ "fpb", "dwt", "dcb", "unit_pending", "monitor_pending", "halting" }) |name| {
            h.auto(@field(machine, name));
        }
        var itm = machine.itm;
        const len = @min(itm.text.len, itm.text.buffer.len);
        @memset(itm.text.buffer[len..], 0);
        h.auto(itm);

        const sess = h_ptr.session();
        if (sess.live.index == idx) {
            h.boolean(sess.live.started);
            h.auto(if (sess.live.watch) |w| @as(?@TypeOf(w.driver.cycles), w.driver.cycles) else null);
        } else if (sess.live.other) |other| {
            h.boolean(other.started);
            h.auto(if (other.watch) |w| @as(?@TypeOf(w.driver.cycles), w.driver.cycles) else null);
        }
    }
    hashNvicModel(&h, &h_ptr.state.pending);
    h.auto(h_ptr.state.files.identity());
    return h.final();
}

pub fn capture(h_ptr: *Harness) !Capture {
    return captureWith(std.testing.allocator, h_ptr, null, null);
}

pub fn captureWith(
    allocator: std.mem.Allocator,
    h_ptr: *Harness,
    ended: ?Ended,
    accessor: ?ra8.session.history_incremental_restore.SpaceAccessor,
) !Capture {
    const cpu0_store = &h_ptr.state.cpu0.store.?;
    const pair = h_ptr.state.files.pair;
    const cpu1_store: ?*const ra8.chip.core.cpu.memory.store.Store = if (pair) |p| &p.store.? else null;
    return .{
        .position = h_ptr.grid().at,
        .cores = .{ core(h_ptr.primaryCpu()), if (pair) |p| core(&p.core.cpu) else null },
        .stores = .{ spaces.storeDigest(cpu0_store), if (cpu1_store) |s| spaces.storeDigest(s) else null },
        .spaces = try spaces.spacesDigest(allocator, cpu0_store, cpu1_store, h_ptr.board(), accessor),
        .aliases = spaces.aliases(cpu0_store, cpu1_store),
        .fabric = spaces.fabricDigest(cpu0_store),
        .scheduler = scheduler(h_ptr, ended),
        .second_units = if (pair) |p| secondUnits(p) else null,
        .debug_units = try debugUnits(h_ptr),
        .peripherals = try board_oracle.peripheralsDigest(allocator, h_ptr.board()),
        .attachments = attach_oracle.attachmentsDigest(h_ptr.board(), h_ptr.state.files.attachments),
    };
}

test "COMMON NC-01 and NC-02 all 59 Cortex registers FP security and Second units on both cores" {
    var h = try ra8.session.harness.open(t.allocator, t.io, .{ .files = ra8.host.session_files.cwd(ra8.session.file_ops.Ops), .elf_path = ipc_elf, .history_frames = 2 });
    defer h.deinit();
    var second: ra8.session.cpu1.bringup.Cpu1 = .{};
    try second.open(t.allocator, t.io, ra8.host.session_files.reader(ra8.session.file_ops.Reader), &h, ipc1_elf);
    defer second.close(t.allocator);

    // NC-01: CPU0 all 59 Cortex registers + hidden/FP/banked/active state
    try verifyAll59CortexAndHidden(h.primaryCpu());
    const before_cap = try oracle.capture(&h);
    h.primaryCpu().regs.low[0] ^= 1;
    try changed(before_cap, try oracle.capture(&h), "cores");
    h.primaryCpu().regs.low[0] ^= 1;

    // NC-02: CPU1 all 59 Cortex registers + hidden state + Second private units
    try verifyAll59CortexAndHidden(second.cpu());
    second.cpu().fp.bank.s[31] ^= 1;
    try changed(before_cap, try oracle.capture(&h), "cores");
    second.cpu().fp.bank.s[31] ^= 1;

    const base_sec = oracle.secondUnits(&second.pair);
    second.pair.second.regions.ctrl ^= 1;
    try t.expect(!std.meta.eql(base_sec, oracle.secondUnits(&second.pair)));
    second.pair.second.regions.ctrl ^= 1;

    second.pair.second.partitions.ctrl ^= 1;
    try t.expect(!std.meta.eql(base_sec, oracle.secondUnits(&second.pair)));
    second.pair.second.partitions.ctrl ^= 1;

    second.pair.second.state.timebase.ticks ^= 1;
    try t.expect(!std.meta.eql(base_sec, oracle.secondUnits(&second.pair)));
    second.pair.second.state.timebase.ticks ^= 1;

    second.pair.ns_timebase.ticks ^= 1;
    try t.expect(!std.meta.eql(base_sec, oracle.secondUnits(&second.pair)));
    second.pair.ns_timebase.ticks ^= 1;

    second.pair.core.pending.last_non_secure = 7;
    try changed(before_cap, try oracle.capture(&h), "second_units");
    second.pair.core.pending.last_non_secure = null;
    try same(before_cap, try oracle.capture(&h));
}

test "COMMON NC-03 and NC-04 all 12 SpaceId backing spaces component storage and TrustZone aliases" {
    var h = try ra8.session.harness.open(t.allocator, t.io, .{ .files = ra8.host.session_files.cwd(ra8.session.file_ops.Ops), .elf_path = ipc_elf, .history_frames = 2 });
    defer h.deinit();
    var second: ra8.session.cpu1.bringup.Cpu1 = .{};
    try second.open(t.allocator, t.io, ra8.host.session_files.reader(ra8.session.file_ops.Reader), &h, ipc1_elf);
    defer second.close(t.allocator);

    const cpu0_store = &h.state.cpu0.store.?;
    const cpu1_store = &second.pair.store.?;
    try cpu0_store.extra.map(0x9000_0000, 0x1000);
    const board = h.board();
    const blk: ra8.components.sd_card.image.Block = @splat(0x5a);
    try t.expect(board.sd.img.write(7, &blk));
    try t.expect(board.host_card.img.write(19, &blk));
    board.panel.planes.resize(.{ .width = 16, .height = 8 });
    try t.expect(board.panel.planes.ready());
    try board.options.otp.written.put(0x0300_a100, 0x3c);
    var usb_disk = [_]u8{ 0x11, 0x22, 0x33, 0x44 };
    board.usb.stick.disk = &usb_disk;
    defer board.usb.stick.disk = &.{};
    const base_spaces = try oracle.spaces.spacesDigest(t.allocator, cpu0_store, cpu1_store, board, null);
    // NC-03: Flip last byte of every single one of the 12 SpaceId spaces directly in raw memory
    const raw_targets = [_][]u8{
        cpu0_store.mutRegion(memmap.mram_base).?,
        cpu0_store.mutRegion(memmap.dtcm_base).?,
        cpu0_store.mutRegion(memmap.sram_base).?,
        cpu0_store.port.?.sdram,
        cpu0_store.mutRegion(memmap.ppb_base).?,
        cpu1_store.mutRegion(memmap.mram_base).?,
        cpu1_store.mutRegion(memmap.dtcm_base).?,
        cpu1_store.mutRegion(memmap.ppb_base).?,
        cpu0_store.extra.windows[0].?.bytes,
        board.nor.inverted,
        board.sd.img.blocks.get(7).?,
        board.panel.planes.image.pixels,
        board.host_card.img.blocks.get(19).?,
        board.panel.planes.glass.pixels,
        &usb_disk,
    };
    for (raw_targets) |slice| {
        slice[slice.len - 1] ^= 1;
        try t.expect(!std.meta.eql(base_spaces, try oracle.spaces.spacesDigest(t.allocator, cpu0_store, cpu1_store, board, null)));
        slice[slice.len - 1] ^= 1;
    }
    try board.options.otp.written.put(0x0300_a100, 0x3d);
    try t.expect(!std.meta.eql(base_spaces, try oracle.spaces.spacesDigest(t.allocator, cpu0_store, cpu1_store, board, null)));
    try board.options.otp.written.put(0x0300_a100, 0x3c);
    try t.expectEqual(base_spaces, try oracle.spaces.spacesDigest(t.allocator, cpu0_store, cpu1_store, board, null));

    // NC-04: Break TrustZone NS_MRAM / NS_SRAM aliases and cross-core shared SRAM borrow
    const base_cap = try oracle.capture(&h);
    const ns_mram = &cpu0_store.alias_pages[cpu0_store.map_desc.aliasIndexOf(memmap.ns_mram_base).?];
    const ns_mram_orig = ns_mram.*;
    const detached_mram = try t.allocator.dupe(u8, ns_mram_orig.?);
    defer t.allocator.free(detached_mram);
    ns_mram.* = detached_mram;
    try changed(base_cap, try oracle.capture(&h), "aliases");
    ns_mram.* = ns_mram_orig;
    const sram_slot = &cpu1_store.pages[cpu1_store.map_desc.indexOf(memmap.sram_base).?];
    const ns_sram_slot = &cpu1_store.alias_pages[cpu1_store.map_desc.aliasIndexOf(memmap.ns_sram_base).?];
    const borrowed_sram = sram_slot.*;
    const detached_sram = try t.allocator.dupe(u8, borrowed_sram.?);
    defer t.allocator.free(detached_sram);
    for ([_]*?[]u8{ sram_slot, ns_sram_slot }) |s| s.* = detached_sram;
    try changed(base_cap, try oracle.capture(&h), "aliases");
    for ([_]*?[]u8{ sram_slot, ns_sram_slot }) |s| s.* = borrowed_sram;
    try same(base_cap, try oracle.capture(&h));
}

test "COMMON NC-05 and NC-07 lossless PPM frame and continuous ITM UART stream negative controls" {
    var h = try ra8.session.harness.open(t.allocator, t.io, .{ .files = ra8.host.session_files.cwd(ra8.session.file_ops.Ops), .elf_path = dfu_elf, .history_frames = 2 });
    defer h.deinit();
    const board = h.board();
    board.asks.attached_eink = &board.panel;
    board.panel.planes.resize(.{ .width = 32, .height = 16 });
    try t.expect(board.panel.planes.ready());
    board.panel.planes.glass.pixels[0] = 0x70;
    const before = try oracle.capture(&h);
    var img = try h.session().frame(t.allocator);
    defer img.deinit(t.allocator);
    const at = h.grid().at;
    var expected_frames: oracle.Stream = .{};
    try expected_frames.frame(t.allocator, at, img);
    try same(before, try oracle.capture(&h));

    // NC-05: 1-bit pixel flip, virtual_ns shift, Position shift, missing frame, duplicate frame
    for (0..5) |kind| {
        var wrong: oracle.Stream = .{};
        var pos = at;
        if (kind == 0) img.pixels[img.pixels.len - 1] ^= 1;
        if (kind == 1) img.virtual_ns += 1;
        if (kind == 2) pos.o += 1;
        if (kind != 3) try wrong.frame(t.allocator, pos, img);
        if (kind == 4) try wrong.frame(t.allocator, pos, img);
        try t.expect(!std.meta.eql(expected_frames.digest(), wrong.digest()));
        if (kind == 0) img.pixels[img.pixels.len - 1] ^= 1;
        if (kind == 1) img.virtual_ns -= 1;
    }

    // NC-07: ITM & UART stream byte, channel, virtual_ns, Position, drop, and reorder controls
    var expected_out: oracle.Stream = .{};
    expected_out.append(0, at, 1000, "itm: boot\n");
    expected_out.append(1, at, 1005, "uart: ready\n");
    for (0..6) |kind| {
        var wrong: oracle.Stream = .{};
        var pos = at;
        if (kind == 3) pos.r += 1;
        if (kind == 5) {
            wrong.append(1, at, 1005, "uart: ready\n");
            wrong.append(0, at, 1000, "itm: boot\n");
        } else {
            if (kind != 4) wrong.append(
                if (kind == 1) 9 else 0,
                pos,
                if (kind == 2) 1001 else 1000,
                if (kind == 0) "itm: booT\n" else "itm: boot\n",
            );
            wrong.append(1, at, 1005, "uart: ready\n");
        }
        try t.expect(!std.meta.eql(expected_out.digest(), wrong.digest()));
    }
}

test "COMMON NC-06 passive capture scheduler carry peripheral and attachment fault controls" {
    var h = try ra8.session.harness.open(t.allocator, t.io, .{ .files = ra8.host.session_files.cwd(ra8.session.file_ops.Ops), .elf_path = ipc_elf, .history_frames = 2 });
    defer h.deinit();

    const gauge_ep: ra8.components.endpoint.Endpoint = .{ .i2c = .{ .line = .riic, .address = 0x36 } };
    try h.session().plug(.cpu0, gauge_ep, ra8.components.parts.gauge_name);
    try h.session().setFault(.cpu0, gauge_ep, .{ .nack_every = 3 });

    var snap_before = try savedSnapshot(&h);
    defer snap_before.deinit();
    const touched_before = h.state.cpu0.store.?.touched;
    const counters_before = h.board().bus.counters;
    const formed_before = h.primaryCpu().blocks.?.formed;

    const base = try oracle.capture(&h);
    try same(base, try oracle.capture(&h));

    var snap_after = try savedSnapshot(&h);
    defer snap_after.deinit();
    try t.expectEqualSlices(u8, snap_before.written(), snap_after.written());
    try t.expectEqualDeep(touched_before, h.state.cpu0.store.?.touched);
    try t.expectEqualDeep(counters_before, h.board().bus.counters);
    try t.expectEqual(formed_before, h.primaryCpu().blocks.?.formed);

    // NC-06: Scheduler carry, timebases, lengths, Position, and Ended
    h.state.edge.saved.stretch.carry ^= 1;
    try changed(base, try oracle.capture(&h), "scheduler");
    h.state.edge.saved.stretch.carry ^= 1;

    h.state.edge.timebase.ticks ^= 1;
    try changed(base, try oracle.capture(&h), "scheduler");
    h.state.edge.timebase.ticks ^= 1;

    h.state.edge.saved.lengths[0] ^= 1;
    try changed(base, try oracle.capture(&h), "scheduler");
    h.state.edge.saved.lengths[0] ^= 1;

    inline for (.{ "branch", "r", "o" }) |field| {
        @field(h.state.edge.saved.at, field) ^= 1;
        try changed(base, try oracle.capture(&h), "position");
        @field(h.state.edge.saved.at, field) ^= 1;
    }
    const ended_cap = try oracle.captureWith(t.allocator, &h, .count, null);
    try changed(base, ended_cap, "scheduler");

    // Fabric, Debug/ITM/NVIC, Peripherals (C6/GT911/MMIO), and Attachments/Fault wrapper
    const fab = ra8.board.external.backing.fabricOf(&h.state.cpu0.store.?).?;
    fab.pending[0] ^= 1;
    try changed(base, try oracle.capture(&h), "fabric");
    fab.pending[0] ^= 1;

    const m0 = try h.session().machine(.cpu0);
    try m0.itm.text.appendSlice("x");
    try changed(base, try oracle.capture(&h), "debug_units");
    m0.itm.text.len = 0;

    h.board().wire.panel.pointer ^= 1;
    try changed(base, try oracle.capture(&h), "peripherals");
    h.board().wire.panel.pointer ^= 1;

    h.board().c6.reply[0] ^= 1;
    try changed(base, try oracle.capture(&h), "peripherals");
    h.board().c6.reply[0] ^= 1;

    try h.session().setFault(.cpu0, gauge_ep, .{ .nack_every = 5 });
    try changed(base, try oracle.capture(&h), "attachments");
    try h.session().setFault(.cpu0, gauge_ep, .{ .nack_every = 3 });
    try same(base, try oracle.capture(&h));
}

fn checkContinuation(path: []const u8, second_path: ?[]const u8) !void {
    var sink: fakes.Sink = .{ .gpa = t.allocator };
    defer sink.deinit();
    var objects: fakes.Objects = .{ .gpa = t.allocator };
    defer objects.deinit();

    var live = try ra8.session.harness.open(t.allocator, t.io, .{
        .files = ra8.host.session_files.cwd(ra8.session.file_ops.Ops),
        .elf_path = path,
        .history_frames = 2,
        .history_storage = sink.storage(),
        .history_objects = objects.objects(),
    });
    defer live.deinit();
    var sec_live: ra8.session.cpu1.bringup.Cpu1 = .{};
    if (second_path) |p| try sec_live.open(t.allocator, t.io, ra8.host.session_files.reader(ra8.session.file_ops.Reader), &live, p);
    defer if (second_path != null) sec_live.close(t.allocator);

    var plain = try ra8.session.harness.open(t.allocator, t.io, .{ .files = ra8.host.session_files.cwd(ra8.session.file_ops.Ops), .elf_path = path, .history_frames = 2 });
    defer plain.deinit();
    var sec_plain: ra8.session.cpu1.bringup.Cpu1 = .{};
    if (second_path) |p| try sec_plain.open(t.allocator, t.io, ra8.host.session_files.reader(ra8.session.file_ops.Reader), &plain, p);
    defer if (second_path != null) sec_plain.close(t.allocator);

    const init_budget: usize = if (second_path != null) 100_000 else 30_000;
    const next_budget: usize = if (second_path != null) 20_000 else 10_000;
    try fixture.continued(&live, init_budget);
    try fixture.continued(&plain, init_budget);
    if (second_path != null) {
        try t.expect(sec_live.cpu().retired > 100);
        try t.expect(live.board().mailbox.channels[2].pushes > 0);
    } else {
        const sym = ra8.session.symbols.addressOf(live.image(), "_tx_thread_current_ptr") orelse return error.NoThreadX;
        try t.expect(try live.guest().readWord(sym) != 0);
    }
    try same(try oracle.capture(&plain), try oracle.capture(&live));
    try live.state.persistent.?.checkpoints.checkpointNow();
    try live.state.persistent.?.recorder.force();
    try t.expect(sink.bytes.items.len > 0);
    var ckpt = try savedSnapshot(&live);
    defer ckpt.deinit();
    try fixture.continued(&plain, next_budget);
    try live.state.files.readFrom(ckpt.written());
    try fixture.continued(&live, next_budget);
    try same(try oracle.capture(&plain), try oracle.capture(&live));
    var fresh = try ra8.session.harness.open(t.allocator, t.io, .{ .files = ra8.host.session_files.cwd(ra8.session.file_ops.Ops), .elf_path = path, .history_frames = 2 });
    defer fresh.deinit();
    var sec_fresh: ra8.session.cpu1.bringup.Cpu1 = .{};
    if (second_path) |p| try sec_fresh.open(t.allocator, t.io, ra8.host.session_files.reader(ra8.session.file_ops.Reader), &fresh, p);
    defer if (second_path != null) sec_fresh.close(t.allocator);
    try fresh.state.files.readFrom(ckpt.written());
    try fixture.continued(&fresh, next_budget);
    try same(try oracle.capture(&plain), try oracle.capture(&fresh));
}

test "COMMON real dual-core IPC and ThreadX recording on off live and fresh continuation" {
    try checkContinuation(ipc_elf, ipc1_elf);
    try checkContinuation(threadx_elf, null);
}

const oracle = @This();
const t = std.testing;
const fixture = @import("../board/state_fixture.zig");
const fakes = @import("../history_fakes.zig");
const Store = ra8.chip.core.cpu.memory.store.Store;
const memmap = ra8.chip.core.memmap;
const ipc_elf = "tests/fixtures/trustzone/cpu1_pingpong_ipc.elf";
const ipc1_elf = "tests/fixtures/trustzone/cpu1_pingpong_ipc_cpu1.elf";
const threadx_elf = "tests/fixtures/rtos/threadx_stkof.elf";
const dfu_elf = "tests/fixtures/dfu/dfu_bootloader.elf";
fn same(a: oracle.Capture, b: oracle.Capture) !void {
    if (a.first(b)) |domain| {
        std.debug.print("COMMON mismatch in domain: {s}\n", .{domain});
        return error.GuestDivergence;
    }
}
fn changed(a: oracle.Capture, b: oracle.Capture, expected_domain: []const u8) !void {
    const actual = a.first(b) orelse return error.MissedDivergence;
    try t.expectEqualStrings(expected_domain, actual);
}
fn savedSnapshot(h: *Harness) !std.Io.Writer.Allocating {
    var out = std.Io.Writer.Allocating.init(t.allocator);
    errdefer out.deinit();
    try h.state.files.writeTo(&out.writer);
    return out;
}
fn verifyAll59CortexAndHidden(cpu: *Cpu) !void {
    const base = oracle.core(cpu);
    const saved_cpu = cpu.*;
    const view: ZigCore = .{ .cpu = cpu };
    var tested_regs: usize = 0;
    inline for (std.meta.tags(Cortex)) |tag| {
        const cur = view.register(tag);
        const mask: u32 = switch (tag) {
            .sp, .msp, .psp, .msplim, .psplim => 0x8,
            .fpscr => 0x8000_0000,
            else => 0x1,
        };
        view.setRegister(tag, cur ^ mask);
        try t.expect(!std.meta.eql(base, oracle.core(cpu)));
        cpu.* = saved_cpu;
        try t.expectEqual(base, oracle.core(cpu));
        tested_regs += 1;
    }
    try t.expectEqual(@as(usize, 59), tested_regs);
    inline for (@typeInfo(@TypeOf(cpu.banked.other)).@"struct".field_names) |name| {
        @field(cpu.banked.other, name) ^= 8;
        try t.expect(!std.meta.eql(base, oracle.core(cpu)));
        cpu.* = saved_cpu;
    }
    cpu.fp.context.fpcar ^= 8;
    try t.expect(!std.meta.eql(base, oracle.core(cpu)));
    cpu.* = saved_cpu;
    inline for (.{ "retired", "slots", "sync_entries", "vtor", "secure_faults" }) |name| {
        @field(cpu, name) ^= 1;
        try t.expect(!std.meta.eql(base, oracle.core(cpu)));
        cpu.* = saved_cpu;
    }
    cpu.banked.current = if (saved_cpu.banked.current == .secure) .non_secure else .secure;
    try t.expect(!std.meta.eql(base, oracle.core(cpu)));
    cpu.* = saved_cpu;
    cpu.entering_non_secure = !saved_cpu.entering_non_secure;
    try t.expect(!std.meta.eql(base, oracle.core(cpu)));
    cpu.* = saved_cpu;
    cpu.event = !saved_cpu.event;
    try t.expect(!std.meta.eql(base, oracle.core(cpu)));
    cpu.* = saved_cpu;
    cpu.booted = !saved_cpu.booted;
    try t.expect(!std.meta.eql(base, oracle.core(cpu)));
    cpu.* = saved_cpu;
    cpu.exclusive = if (saved_cpu.exclusive) |addr| addr ^ 4 else 0x2000_8000;
    try t.expect(!std.meta.eql(base, oracle.core(cpu)));
    cpu.* = saved_cpu;
    try t.expect(cpu.active.push(.{ .number = 19, .priority = 0x20 }));
    try t.expect(!std.meta.eql(base, oracle.core(cpu)));
    cpu.* = saved_cpu;
    try t.expectEqual(base, oracle.core(cpu));
}
