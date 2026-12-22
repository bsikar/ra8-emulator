//! A run on the Zig core: resets out of the loaded vector table, drives
//! boundaries and SCS models, and reports why execution stopped.
const itm_api = @import("../../periph/itm.zig");
const stop_report = @import("stop_report.zig");
const stretch_run = @import("stretches.zig");

const std = @import("std");

const Attribution = @import("attribution.zig").Attribution;
const BlockCache = @import("block/cache.zig").BlockCache;
const BoardBus = @import("board_bus.zig").BoardBus;
const Bus = @import("bus.zig").Bus;
const bus_fault = @import("../../periph/bus_fault.zig");
const Choice = @import("choice.zig").Choice;
const code_lines = @import("code_lines.zig");
const cpu_mod = @import("cpu.zig");
const DataGate = @import("data_gate.zig").Gate;
const DecodeCache = @import("decode/cache.zig").DecodeCache;
const exclusive_peer = @import("exclusive_peer.zig");
const fault_clear = @import("../../periph/fault/clear.zig");
const fault_status = @import("../../periph/fault/status.zig");
const Guest = @import("memory/guest/guest.zig").Guest;
const GuestBus = @import("memory/guest/bus.zig").GuestBus;
const mpu = @import("../../periph/mpu/mpu.zig");
const mpu_check = @import("mpu_check.zig");
const NvicSource = @import("exception/nvic_source.zig").NvicSource;
const profile = @import("profile.zig");
const QuietSource = @import("exception/quiet_source.zig").QuietSource;
const Reboot = @import("../reboot.zig").Reboot;
const registry = @import("../../periph/registry.zig");
const sau = @import("../../periph/sau/sau.zig");
const SauSource = @import("sau_source.zig").SauSource;
const scheduler = @import("../scheduler/scheduler.zig");
const scs_mod = @import("../machine/scs.zig");
const Source = @import("exception/source.zig").Source;
const Until = @import("../until.zig").Until;

/// The register file a `--cpu zig` run hands back when it ends.
pub const Regs = @import("regs.zig").Regs;

/// Where a `--cpu zig` run hands time back to the board. The core runs
/// `width` instructions, then `close` charges them: SysTick and DWT_CYCCNT
/// count, the blocks tick, and whatever they pend is taken by the core's
/// own NVIC poll before the next instruction. Without one nothing on the
/// board moves, and a ThreadX image idles forever waiting for its first tick.
pub const Boundary = struct {
    context: *anyopaque,
    widthFn: *const fn (context: *anyopaque) u32,
    closeFn: *const fn (context: *anyopaque, instructions: u32) anyerror!void,
    /// Discard boundary-local state when a SysTick rearm cuts a stretch.
    abortFn: ?*const fn (context: *anyopaque) void = null,
    /// Convert a cycle edge to the instruction width that reaches it. Null
    /// means the boundary charges one cycle per instruction.
    cyclesFn: ?*const fn (context: *anyopaque, cycles: u64) u64 = null,
    /// The reset a block asked for at this boundary (a watchdog underflow,
    /// AIRCR.SYSRESETREQ), performed before the next stretch.
    reboot: ?*Reboot = null,
    /// Asked after each closed stretch whether the run is over, which is
    /// how `--stop-sym` ends a Zig run on its counter.
    doneFn: ?*const fn (context: *anyopaque) bool = null,
    /// Handed the width a stretch would get while the core sleeps with
    /// nothing to wake it, and returns the width it gets (`--idle-skip`).
    /// Null keeps every stretch at `widthFn`.
    sleepFn: ?*const fn (context: *anyopaque, normal: u32) u32 = null,
    /// The open interval survives caller budgets and stops.
    saved: ?*scheduler.State = null,
};

/// A debugger listening to a `--cpu zig` run: handed the bus and the
/// exception source the core would use, it returns the ones the core uses
/// instead (src/session/rtos/zig.zig).
pub const Wrap = struct {
    context: *anyopaque,
    busFn: *const fn (context: *anyopaque, inner: Bus) Bus,
    sourceFn: *const fn (context: *anyopaque, inner: Source) Source,
    /// Lent the core's retired-instruction count for the run, so a listener
    /// can time what it sees per instruction.
    retiredFn: ?*const fn (context: *anyopaque, retired: *const u64) void = null,
    /// Lent the core's registers for the run, so a listener can name who
    /// made an access (`--watch`'s lr).
    regsFn: ?*const fn (context: *anyopaque, regs: *const Regs) void = null,
};

/// Save and restore for a `--cpu zig` run: `loadFn` runs right after the core
/// resets, before its first instruction; `saveFn` runs once the budget is spent.
pub const Snapshot = struct {
    context: *anyopaque,
    loadFn: ?*const fn (context: *anyopaque, core: *cpu_mod.Cpu) anyerror!u32 = null,
    saveFn: ?*const fn (context: *anyopaque, core: *const cpu_mod.Cpu, owed: u32) anyerror!void = null,
    /// `--snapshot-at`: asked after each closed stretch, where
    /// the run owes its clocks nothing, and `atFn` writes the run there.
    dueFn: ?*const fn (context: *anyopaque) bool = null,
    atFn: ?*const fn (context: *anyopaque, core: *const cpu_mod.Cpu) anyerror!void = null,
};

/// Instructions a stretch retired but has not charged to the clocks yet.
pub const Owed = struct { in: u32 = 0, hold: bool = false, out: u32 = 0 };

/// What the board hands a `--cpu zig` run besides its peripheral bus: the
/// boundary that moves time, the core-private SAU and MPU its stores bank
/// into, and the fault status words its stores clear.
pub const Wiring = struct {
    boundary: ?Boundary = null,
    /// A finished console line that ends the run at its next boundary.
    until: ?*Until = null,
    /// A listener put in front of the core's bus and exception source.
    wrap: ?Wrap = null,
    /// A listener called with the address of each retired instruction.
    retire_listener: ?cpu_mod.RetireListener = null,
    /// Asked before each instruction (`--stop-on-undefined`).
    fetch_guard: ?cpu_mod.FetchGuard = null,
    partitions: ?*sau.Sau = null,
    /// The part's IDAU map beside the SAU.
    idau: ?*const sau.idau.Map = null,
    regions: ?*mpu.Mpu = null,
    /// The Non-secure MPU, banked beside `regions`.
    regions_ns: ?*mpu.Mpu = null,
    clears: ?*fault_clear.Clears = null,
    /// The SysTick timers whose arming ends a stretch.
    cut: ?*cpu_mod.systick_cut.Cut = null,
    /// Direct MRAM/SRAM access is enabled only when the run has no memory
    /// watch or fault instrumentation that must observe each access.
    fast_memory: bool = false,
    /// `--blocks`: run from formed blocks.
    blocks: bool = false,
    /// Filled with the core's registers as the run left them, for the
    /// `--report json` register dump.
    final: ?*Regs = null,
    /// CPU1's core: each core's stores clear the other's exclusive monitor
    ///. Null on a single-core run.
    peer: ?*cpu_mod.Cpu = null,
    /// Filled with the core the run builds, before reset, and cleared when
    /// the run returns, for a retire listener that reads it.
    core: ?*?*cpu_mod.Cpu = null,
    /// Port 0 of the ITM, kept as text on a plain run.
    itm: ?*itm_api.Itm = null,
    /// `--bus-errors`: a refused data and fetch accesses raise BusFaults,
    /// counted here; null ends the run on them instead.
    bus_errors: ?*bus_fault.Tally = null,
    /// `--save-state` / `--load-state`.
    snapshot: ?Snapshot = null,
    /// Instruction groups and Security Extension for the primary core.
    profile: profile.Profile = profile.Profile.m85,
    security: bool = true,
    systicks: u2 = 2,
    scs: scs_mod.ScsConfig = .{},
    dwt_numcomp: ?u4 = null,
    fpb_wired: bool = false,
};

/// The hand-off from main to the CPU the run asked for.
/// `periph` is the board's peripheral bus; a `--cpu zig` run reaches the
/// peripherals through it.
/// `ran` is set to how many instructions a `--cpu zig` run retired.
pub fn start(
    out: anytype,
    choice: Choice,
    memory: Guest,
    periph: ?*registry.Bus,
    vector_base: u32,
    budget: u64,
    ran: *u64,
    wiring: Wiring,
) !u8 {
    return switch (choice) {
        .zig,
        => if (periph) |board|
            runOnBoard(out, memory, board, vector_base, budget, ran, wiring)
        else
            run(out, memory, vector_base, budget, wiring.retire_listener),
    };
}

/// Run the image already loaded into `memory` on the Zig core, print how it
/// ended, and return the exit status: 0 when the budget was spent, 1 when
/// the core stopped short of it.
pub fn run(out: anytype, memory: Guest, vector_base: u32, budget: u64, retire_listener: ?cpu_mod.RetireListener) !u8 {
    var reach = GuestBus.of(&memory, false);
    return runOn(
        out,
        reach.view(),
        vector_base,
        budget,
        null,
        null,
        null,
        .{ .retire = retire_listener },
        null,
        null,
        false,
        null,
        null,
    );
}

/// As `run`, with the peripheral windows answered by the board's bus.
pub fn runOnBoard(
    out: anytype,
    memory: Guest,
    periph: *registry.Bus,
    vector_base: u32,
    budget: u64,
    ran: ?*u64,
    wiring: Wiring,
) !u8 {
    var board: BoardBus = .{
        .memory = GuestBus.of(&memory, wiring.fast_memory),
        .periph = periph,
        .scs = .{
            .partitions = if (wiring.security) wiring.partitions else null,
            .regions = wiring.regions,
            .regions_ns = if (wiring.security) wiring.regions_ns else null,
            .clears = wiring.clears,
            .cut = wiring.cut,
            .itm = wiring.itm,
            .itm_until = wiring.until,
            .config = wiring.scs,
            .systicks = wiring.systicks,
            .has_security = wiring.security,
            .dwt_numcomp = wiring.dwt_numcomp,
            .fpb_wired = wiring.fpb_wired,
            .id = wiring.profile.idBank(wiring.security, wiring.scs.fpb_code),
        },
    };
    var partitions: SauSource = undefined;
    const source: ?Attribution = if (wiring.security) if (wiring.partitions) |unit| blk: {
        partitions = .{ .unit = unit, .idau = wiring.idau };
        break :blk partitions.source();
    } else null else null;
    return runOn(
        out,
        board.view(),
        vector_base,
        budget,
        ran,
        wiring.boundary,
        wiring.wrap,
        .{
            .retire = wiring.retire_listener,
            .fetch = wiring.fetch_guard,
            .bus_errors = wiring.bus_errors,
            .snapshot = wiring.snapshot,
            .peer = wiring.peer,
            .core = wiring.core,
            .profile = wiring.profile,
            .security = wiring.security,
            .systicks = wiring.systicks,
            .scs = wiring.scs,
        },
        &board,
        source,
        wiring.blocks,
        wiring.until,
        wiring.final,
    );
}

/// What the core reports to, per instruction: after it retires and before
/// it is fetched.
const Watch = struct {
    retire: ?cpu_mod.RetireListener = null,
    fetch: ?cpu_mod.FetchGuard = null,
    bus_errors: ?*bus_fault.Tally = null,
    snapshot: ?Snapshot = null,
    peer: ?*cpu_mod.Cpu = null,
    core: ?*?*cpu_mod.Cpu = null,
    profile: profile.Profile = profile.Profile.m85,
    security: bool = true,
    systicks: u2 = 2,
    scs: scs_mod.ScsConfig = .{},
};

/// The run's decoded-block cache, joined to the machine's fanout; null when
/// the run asked for none.
fn formCache(fan: *code_lines.Fanout, blocks: bool) !?*BlockCache {
    if (!blocks) return null;
    const cache = try std.heap.page_allocator.create(BlockCache);
    errdefer std.heap.page_allocator.destroy(cache);
    cache.init();
    try fan.attach(&cache.lines);
    return cache;
}

fn runOn(
    out: anytype,
    memory: Bus,
    vector_base: u32,
    budget: u64,
    ran: ?*u64,
    boundary: ?Boundary,
    wrap: ?Wrap,
    watch: Watch,
    board: ?*BoardBus,
    source: ?Attribution,
    blocks: bool,
    until: ?*Until,
    final: ?*Regs,
) !u8 {
    var pending = initNvicSource(watch);
    // A wrapped run listens to every poll, so it keeps the plain one.
    var quiet: QuietSource = .{ .inner = pending.source(), .memory = memory };
    var cpu: cpu_mod.Cpu = if (wrap) |w|
        .{ .bus = w.busFn(w.context, memory), .source = w.sourceFn(w.context, pending.source()) }
    else
        .{ .bus = quiet.bus(), .source = quiet.source(), .quiet = &quiet };
    if (wrap == null) pending.clear_due = &quiet.clear_due;
    pending.banked = &cpu.banked;
    if (watch.peer) |other| {
        exclusive_peer.pair(&cpu, other);
        scheduler.pairEvents(&cpu, other);
    }
    defer if (watch.peer) |other| {
        exclusive_peer.unpair(&cpu, other);
        other.event_sender = null;
    };
    var decoded: DecodeCache = .{};
    cpu.decoded = &decoded;
    var local: code_lines.Fanout = .{};
    const fan: *code_lines.Fanout = memory.lines orelse &local;
    const formed = try formCache(fan, blocks);
    defer if (formed) |cache| fan.detach(&cache.lines);
    cpu.blocks = formed;
    if (watch.core) |slot| slot.* = &cpu;
    defer if (watch.core) |slot| {
        slot.* = null;
    };
    var miss: u32 = 0;
    var check: mpu_check.Check = undefined;
    var gate: DataGate = undefined;
    attachRunHooks(&cpu, watch, board, source, wrap, &check, &gate, &miss, until);
    defer BoardBus.detachRetired(board);
    cpu.reset(vector_base) catch {
        try out.print("zig core: no vector table at 0x{X:0>8}\n", .{vector_base});
        return 1;
    };
    var owed = try loadRunSnapshot(&cpu, watch, board);
    const stopped = try stretches(&cpu, budget, boundary, until, &owed, watch.snapshot);
    try closeSnapshot(&cpu, owed.out, boundary, watch.snapshot);
    return finishRunReport(out, cpu, stopped, ran, final, until, board);
}

fn attachRunHooks(
    cpu: *cpu_mod.Cpu,
    watch: Watch,
    board: ?*BoardBus,
    source: ?Attribution,
    wrap: ?Wrap,
    check: *mpu_check.Check,
    gate: *DataGate,
    miss: *u32,
    until: ?*Until,
) void {
    armWatch(cpu, watch);
    if (watch.bus_errors) |tally| {
        cpu.bus.tally = tally;
        cpu.bus.miss = miss;
    }
    cpu.until = until;
    cpu.attribution = source;
    if (source) |from| {
        gate.* = .{ .source = from, .current = &cpu.banked.current };
        cpu.bus.gate = gate;
    }
    if (board) |b| armBoard(cpu, b, check, watch.security);
    if (wrap) |w| {
        if (w.retiredFn) |lend| lend(w.context, &cpu.retired);
        if (w.regsFn) |lend| lend(w.context, &cpu.regs);
    }
}

fn loadRunSnapshot(cpu: *cpu_mod.Cpu, watch: Watch, board: ?*BoardBus) !Owed {
    var owed: Owed = .{ .hold = if (watch.snapshot) |hook| hook.saveFn != null else false };
    if (watch.snapshot) |hook| {
        if (hook.loadFn) |load| {
            owed.in = try load(hook.context, cpu);
            BoardBus.syncBoundary(board);
        }
    }
    return owed;
}

fn finishRunReport(
    out: anytype,
    cpu: cpu_mod.Cpu,
    stopped: cpu_mod.Stop,
    ran: ?*u64,
    final: ?*Regs,
    until: ?*Until,
    board: ?*BoardBus,
) !u8 {
    if (ran) |count| count.* = cpu.retired;
    if (final) |into| into.* = cpu.regs;
    const code = try report(out, cpu, stopped);
    if (until) |wait| {
        if (wait.reached) {
            try out.print("stopped clean on the console line \"{s}\", pc 0x{X:0>8}\n", .{ wait.needle, cpu.regs.pc });
        }
    }
    if (board) |b| try fault_status.line(out, b.faults());
    return code;
}

pub const stretches = stretch_run.stretches;
pub const report = stop_report.report;

fn initNvicSource(watch: Watch) NvicSource {
    return .{ .model = .{
        .irq_lines = watch.scs.irq_lines,
        .prio_bits = watch.scs.prio_bits,
        .systicks = watch.systicks,
    } };
}

fn armWatch(cpu: *cpu_mod.Cpu, watch: Watch) void {
    cpu.profile = watch.profile;
    cpu.retire_listener = watch.retire;
    cpu.fetch_guard = watch.fetch;
}

fn armBoard(cpu: *cpu_mod.Cpu, b: *BoardBus, check: *mpu_check.Check, security: bool) void {
    b.periph.attachRetired(&cpu.retired);
    b.scs.attachFp(&cpu.fp, cpu.profile.fpu != .none or cpu.profile.mve);
    b.security = if (security) &cpu.banked else null;
    cpu.cut = b.scs.cut;
    if (b.scs.regions) |unit| {
        check.* = .{ .unit = unit, .unit_ns = b.scs.regions_ns, .state = &cpu.banked.current };
        b.armCheck(check);
        cpu.mpu = check;
    }
}

fn closeSnapshot(cpu: *cpu_mod.Cpu, carried: u32, boundary: ?Boundary, snapshot: ?Snapshot) !void {
    if (snapshot) |hook| if (hook.saveFn) |save| try save(hook.context, cpu, carried);
    if (carried != 0) if (boundary) |edge| {
        try edge.closeFn(edge.context, carried);
        if (edge.saved) |saved| saved.next();
    };
}

test {
    _ = profile;
}
