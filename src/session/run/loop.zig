//! The run loop that drives both cores (ADR 0004 section 3, RA8EMU-1071).
//! It wires the board's time, the RTOS tracer, the watch, the stack profile
//! and the ITM console around boot.start, and leaves the result in a Loop
//! for the application to report. The CLI's adapter is
//! src/interfaces/cli/zig.run.zig.
const std = @import("std");

const Board = @import("ra8_board").board.Board;
const boot = @import("ra8_chip").core.cpu.boot;
const break_sym = @import("../zig/break_sym.zig");
const choice = @import("ra8_chip").core.cpu.choice;
const clocks = @import("ra8_chip").periph.clocks;
const cpu_mod = @import("ra8_chip").core.cpu.cpu;
const Deadline = @import("ra8_chip").core.deadline.Deadline;
const elf = @import("ra8_board").image.elf;
const fault_file = @import("../fault_file.zig");
const Guest = @import("ra8_chip").core.cpu.memory.guest.Guest;
const itm_console = @import("../itm_console.zig");
const pc_hits = @import("../pc_hits.zig");
const profile = @import("../profile.zig");
const rtos_hook = @import("../rtos/hook.zig");
const rtos_load = @import("../rtos/load.zig");
const run_clock = @import("clock.zig");
const RunPolicy = @import("policy.zig").RunPolicy;
const second_core = @import("ra8_chip").core.second.core;
const soak_symbols = @import("../soak_symbols.zig");
const stack_profile = @import("../stack/profile.zig");
const state_options = @import("../state_options.zig");
const Stop = @import("ra8_chip").core.stop.Stop;
const systick_cut = @import("ra8_chip").core.cpu.cpu.systick_cut;
const undefined_sites = @import("../zig/undefined_sites.zig");
const Until = @import("ra8_chip").core.until.Until;
const wall = @import("../zig/wall.zig");
const zig_snapshot = @import("../zig/snapshot.zig");
const zig_watch = @import("../zig/watch.zig");

pub const Clock = run_clock.Clock;

/// What ends a run before its budget: the `--stop-sym` counter and the
/// `--break-sym` arrival (RA8EMU-603).
pub const Ends = struct {
    stop: ?*Stop = null,
    point: ?*break_sym.Break = null,
    /// The `--count-pc` addresses a Zig run counts (RA8EMU-951).
    hits: ?*pc_hits.Hits = null,
    /// The `--ms` window, read against the clocks' SysTick periods.
    timed: ?*Deadline = null,
    /// The swept sites `--stop-on-undefined` ends the run on.
    undefined_sites: ?*undefined_sites.Found = null,
    /// The `--faults FILE` schedule, applied at its virtual times (RA8EMU-207).
    schedule: ?*fault_file.Applier = null,
    /// `--speed` and `--run-for`, attached to the board (RA8EMU-1047).
    policy: ?*RunPolicy = null,
};

/// What the loop reads from the application's options.
pub const Options = struct {
    cpu: choice.Choice = .zig,
    blocks: bool = true,
    rtos: ?rtos_load.Window = null,
    watch_place: ?[]const u8 = null,
    idle_skip: bool = true,
    state: state_options.Options = .{},
    console: bool = false,
    bus_errors: bool = true,
    budget: usize,
};

/// One run, left for the application to read once `run` returns.
pub const Loop = struct {
    clock: Clock = undefined,
    tracer: ?rtos_hook.Tracer = null,
    watcher: zig_watch.Recorder = .{},
    retire: break_sym.Retire = .{},
    final: boot.Regs = .{},
    ran: u64 = 0,
    status: u8 = 0,

    /// Run `image` from `vector_base` until its budget or one of `ends`.
    /// `said` takes the boot lines and `out` the ITM console. `cpu1` is the
    /// second core the application brought up, or null.
    pub fn run(
        self: *Loop,
        said: anytype,
        out: *std.Io.Writer,
        io: std.Io,
        memory: Guest,
        board: *Board,
        timebase: *clocks.Clocks,
        image: elf.Image,
        options: Options,
        vector_base: u32,
        profile_table: ?*profile.Table,
        until: ?*Until,
        cpu1: ?*second_core.zig.run.Driver,
        cpu1_identity: ?[16]u8,
        ends: Ends,
    ) !void {
        self.clock = makeClock(io, memory, board, timebase, image, options, cpu1, cpu1_identity, ends);
        const clock = &self.clock;
        if (options.state.wanted()) _ = clock.snapshotBinding();
        const primary = board.desc().primary();
        var cut = armSystickCut(primary.systicks, timebase, &clock.ns_timebase);
        if (ends.policy) |asked| if (asked.soak.armed) soak_symbols.resolve(image, &asked.soak.threads);
        var listener: rtos_hook.zig.Listener = undefined;
        const wrap = self.armWrap(image, options, timebase, &listener);
        self.retire = .{ .table = profile_table, .point = ends.point, .hits = ends.hits };
        var stacks = stack_profile.Run.of(
            profile_table,
            image,
            options.budget,
            &clock.wall_cycles,
            if (self.tracer) |*found| &found.trace else null,
        );
        const wire_itm = wireItm(options, until);
        var itm_port = if (wire_itm) itm_console.opened() else @TypeOf(itm_console.opened()){};
        if (wire_itm) try itm_console.prime(clock.memory, &itm_port);
        var profile_cpu_slot: ?*cpu_mod.Cpu = null;
        const second_cpu = if (cpu1) |second| &second.core.cpu else null;
        const lent_cpu = stacks.lend(second_cpu) orelse if (profile_table != null) &profile_cpu_slot else null;
        if (profile_table != null) {
            clock.profile_cpu = lent_cpu;
            clock.profile_image = image;
        }
        var edge = try fault_file.boundary(ends.schedule, clock.boundary());
        edge.saved = &clock.saved;
        const initiator = clock.memory.asInitiator(.cpu0);
        self.status = try boot.start(
            said,
            options.cpu,
            initiator,
            &board.bus,
            vector_base,
            options.budget,
            &self.ran,
            self.buildWiring(board, options, until, cpu1, ends, wrap, &cut, &stacks, &itm_port, edge, lent_cpu),
        );
        try wall.finish(clock, self.ran);
        if (options.console) try itm_port.flush(out, true);
    }

    fn buildWiring(
        self: *Loop,
        board: *Board,
        options: Options,
        until: ?*Until,
        cpu1: ?*second_core.zig.run.Driver,
        ends: Ends,
        wrap: ?boot.Wrap,
        cut: *systick_cut.Cut,
        stacks: *stack_profile.Run,
        itm_port: anytype,
        edge: boot.Boundary,
        lent_cpu: ?*?*cpu_mod.Cpu,
    ) boot.Wiring {
        const primary = board.desc().primary();
        const second_cpu = if (cpu1) |second| &second.core.cpu else null;
        return .{
            .boundary = edge,
            .partitions = primarySau(board, primary.security),
            .idau = &board.idau,
            .regions = &board.regions,
            .regions_ns = primaryMpuNs(board, primary.security),
            .clears = &board.clears,
            .caches = if (board.desc().memory.resolvedPeripherals() != .ra4t1) &board.caches else null,
            .tcm = if (board.desc().memory.resolvedPeripherals() == .ra8_dual or board.desc().memory.resolvedPeripherals() == .ra8e1) &board.tcm else null,
            .cut = cut,
            .fast_memory = options.watch_place == null and wrap == null,
            .blocks = options.blocks,
            .wrap = wrap,
            .retire_listener = stacks.listener(self.watcher.listener(self.retire.listener())),
            .core = lent_cpu,
            .fetch_guard = if (ends.undefined_sites) |found| undefined_sites.guard(found) else null,
            .until = if (options.cpu == .zig) until else null,
            .final = &self.final,
            .itm = if (wireItm(options, until)) itm_port else null,
            .bus_errors = if (options.bus_errors) &self.clock.bus_tally else null,
            .snapshot = zig_snapshot.hook(&self.clock),
            .peer = second_cpu,
            .profile = primary.profile,
            .security = primary.security,
            .systicks = primary.systicks,
            .scs = primary.scs,
            .dwt_numcomp = primary.dwtComparators(),
            .fpb_wired = true,
        };
    }

    fn armWrap(
        self: *Loop,
        image: elf.Image,
        options: Options,
        timebase: *clocks.Clocks,
        listener: *rtos_hook.zig.Listener,
    ) ?boot.Wrap {
        self.tracer = if (options.cpu == .zig) rtos_hook.resolve(image, options.rtos) else null;
        if (self.tracer) |*found| {
            found.now = &timebase.ticks;
            listener.* = .{ .tracer = found };
        }
        return self.watcher.arm(
            image,
            options.watch_place,
            if (self.tracer != null) listener.wrap() else null,
            &timebase.ticks,
        );
    }
};

fn wireItm(options: Options, until: ?*Until) bool {
    return options.console or (options.cpu == .zig and until != null);
}

fn armSystickCut(systicks: u2, s: *clocks.Clocks, ns: *clocks.Clocks) systick_cut.Cut {
    s.words.present = systicks >= 1;
    ns.words.present = systicks >= 2;
    return .{ .clocks = .{
        if (systicks >= 1) s else null,
        if (systicks >= 2) ns else null,
    } };
}

fn primarySau(board: *Board, security: bool) ?*@FieldType(Board, "partitions") {
    return if (security) &board.partitions else null;
}

fn primaryMpuNs(board: *Board, security: bool) ?*@FieldType(Board, "regions_ns") {
    return if (security) &board.regions_ns else null;
}

fn makeClock(
    io: std.Io,
    memory: Guest,
    board: *Board,
    timebase: *clocks.Clocks,
    image: elf.Image,
    options: Options,
    cpu1: ?*second_core.zig.run.Driver,
    cpu1_identity: ?[16]u8,
    ends: Ends,
) Clock {
    return .{
        .io = io,
        .memory = memory,
        .board = board,
        .timebase = timebase,
        .policy = ends.policy,
        .stop = ends.stop,
        .point = ends.point,
        .timed = ends.timed,
        .undefined_sites = ends.undefined_sites,
        .idle_skip = options.idle_skip,
        .state = options.state,
        .cpu1 = cpu1,
        .image_identity = zig_snapshot.imageIdentity(image.bytes),
        .cpu1_image_identity = cpu1_identity,
    };
}
