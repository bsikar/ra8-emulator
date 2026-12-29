//! Output from a completed Zig core run: JSON, inspection, traces, and captures.
const audio_out = @import("../audio_out.zig");
const Board = @import("ra8_board").board.Board;
const boot = @import("ra8_chip").core.cpu.boot;
const break_sym = @import("ra8_session").zig.break_sym;
const cli = @import("../cli.zig");
const device_metrics = @import("ra8_session").device_metrics;
const eink_log = @import("../eink_log.zig");
const elf = @import("ra8_board").image.elf;
const file_ops = @import("ra8_session").file_ops;
const frame_out = @import("../frame_out.zig");
const frames_out = @import("../report.zig").frames.out;
const Guest = @import("ra8_chip").core.cpu.memory.guest.Guest;
const json_run = @import("../report/json/run.zig");
const mem_dump = @import("ra8_session").mem_dump;
const profile = @import("ra8_session").profile;
const report_dumps = @import("../report/dumps.zig");
const report_profile = @import("../report/profile.zig");
const report_run = @import("../report/run.zig");
const report_timing = @import("../report/timing.zig");
const rtos_hook = @import("ra8_session").rtos.hook;
const rtos_modules = @import("ra8_session").rtos_modules.modules;
const rtos_modules_report = @import("ra8_session").rtos_modules.report;
const run_loop = @import("ra8_session").run.loop;
const second_core = @import("ra8_chip").core.second.core;
const std = @import("std");
const stop_sym = @import("ra8_session").zig.stop;
const symbols = @import("ra8_session").symbols;
const undefined_report = @import("../report/undefined.zig");
const undefined_sites = @import("ra8_session").zig.undefined_sites;
const watchpoint = @import("ra8_session").watchpoint;
const zig_watch = @import("ra8_session").zig.watch;

pub fn zig(
    out: *std.Io.Writer,
    io: std.Io,
    board: *Board,
    loop: *run_loop.Loop,
    image: elf.Image,
    options: cli.Options,
    profile_table: ?*profile.Table,
    ends: run_loop.Ends,
    writer: file_ops.Writer,
    second_tracers: *const rtos_hook.second.Tracers,
    watched: ?watchpoint.Watched,
    eink_recorder: *eink_log.Run,
    audio: *audio_out.Run,
) !void {
    const clock = &loop.clock;
    const final = &loop.final;
    const ran = &loop.ran;
    const tracer = &loop.tracer;
    var frames = try frames_out.Run.initForCli(std.heap.page_allocator, io, board, options.frames);
    defer frames.deinit(board);
    const modules = rtos_modules_report.list(
        symbols.addressOf(image, rtos_modules.list_symbol),
        rtos_hook.Memory{ .guest = clock.memory },
    );
    if (profile_table) |table| {
        const snap = clock.profile_metrics orelse fallbackProfileMetrics(board, clock, final, image);
        table.attachMetrics(snap);
    }
    if (options.report_json) {
        try writeJsonReport(
            out,
            io,
            board,
            loop,
            image,
            options,
            profile_table,
            ends,
            second_tracers,
            watched,
            eink_recorder,
            &modules,
        );
    } else {
        try report_run.zigCore(out, board, clock.policy, clock.timebase.*, ran.*, clock.bus_tally);
    }
    if (profile_table) |table| try profileOut(out, io, image, table.*, options);
    if (!options.report_json) if (ends.hits) |hits| try report_timing.pcHits(out, image, hits.*);
    try report_run.cpu1(out, if (clock.cpu1) |second| &second.second else null);
    // Globals a memory-probe verdict reads, out of the Zig core's memory.
    if (!options.report_json) try textDumps(out, io, board, clock.memory, final, image, options, watched);
    if (tracer.*) |*found| try rtos_hook.report.all(
        out,
        io,
        writer,
        options,
        found,
        rtos_hook.Memory{ .guest = clock.memory },
    );
    if (!options.report_json) try rtos_modules_report.write(out, &modules);
    if (clock.cpu1) |second| try rtos_hook.second.printOn(
        out,
        io,
        writer,
        options,
        second_tracers,
        second.guest(),
    );
    try finishFrames(out, io, board, options, &frames, audio);
}

fn writeJsonReport(
    out: *std.Io.Writer,
    io: std.Io,
    board: *Board,
    loop: *run_loop.Loop,
    image: elf.Image,
    options: cli.Options,
    profile_table: ?*profile.Table,
    ends: run_loop.Ends,
    second_tracers: *const rtos_hook.second.Tracers,
    watched: ?watchpoint.Watched,
    eink_recorder: *eink_log.Run,
    modules: *const rtos_modules_report.Listed,
) !void {
    const clock = &loop.clock;
    const tracer = &loop.tracer;
    var load = loadOf(clock.memory, if (tracer.*) |*found| found else null, clock.cpu1, second_tracers);
    load.has_second = board.desc().hasSecond();
    var sites: ?json_run.json_sites.Sites = null;
    if (ends.hits != null) sites = .{ .image = image, .hits = ends.hits };
    try json_run.document(
        out,
        board,
        .{
            .engine = "zig",
            .sites = if (sites) |*found| found else null,
            .elapsed = loop.ran,
            .elapsed_cycles = clock.wall_cycles,
            .external = clock.memory,
            .bus_errors = clock.bus_tally,
            .where = .{ .image = image, .profile = profile_table },
            .dumps = &.{
                .registers = .{ .zig = &loop.final },
                .memory = clock.memory,
                .image = image,
                .options = &options,
                .io = io,
                .watched = watched,
            },
            .load = if (options.cpu_load) &load else null,
            .modules = modules,
            .eink_log = if (options.frames.eink_log != null) eink_recorder else null,
        },
    );
}

/// The `--profile` table after the report: its lines in a text run, and
/// the `--profile-folded` file in either mode (RA8EMU-1143). The engine
/// path printed these through report/after.zig until RA8EMU-606 removed it.
fn profileOut(out: *std.Io.Writer, io: std.Io, image: elf.Image, table: profile.Table, options: cli.Options) !void {
    if (!options.report_json) try report_profile.print(out, image, table);
    if (options.profile_folded) |path| try report_profile.writeFolded(io, image, table, path, options.profile_thread);
}

/// The flag-asked dumps of a text run, in the engine report's order
/// (RA8EMU-638): globals, the card block, registers, memory words, then
/// what landed in the `--watch` word (RA8EMU-639).
fn textDumps(
    out: *std.Io.Writer,
    io: std.Io,
    board: *Board,
    memory: Guest,
    final: *const boot.Regs,
    image: elf.Image,
    options: cli.Options,
    watched: ?watchpoint.Watched,
) !void {
    try report_dumps.dumpSymbols(out, io, memory, image, options);
    try report_dumps.dumpBlock(out, board, options);
    try report_dumps.dumpRegisters(out, .{ .zig = final }, memory, options);
    try mem_dump.printAll(out, memory, &board.bus, image, options.memDumps());
    try watchpoint.print(out, image, options.watch_place, watched);
}

fn finishFrames(
    out: *std.Io.Writer,
    io: std.Io,
    board: *Board,
    options: cli.Options,
    frames: *frames_out.Run,
    audio: *audio_out.Run,
) !void {
    try frames.finish(board);
    try audio.finish(out, io);
    try frame_out.report(out, io, board, options.frame_out, options.panel_only);
}

/// `ctl cpu-load` prints only the load object, then the run's status.
pub fn ctlLoad(out: *std.Io.Writer, load: json_run.json_load.Load, status: u8) !u8 {
    try json_run.json_load.document(out, &load);
    return status;
}

/// The traced cores `--cpu-load` reads under `--report json` (RA8EMU-266).
pub fn loadOf(
    memory: Guest,
    tracer: ?*const rtos_hook.Tracer,
    cpu1: ?*second_core.zig.run.Driver,
    second_tracers: *const rtos_hook.second.Tracers,
) json_run.json_load.Load {
    return .{
        .cpu0 = rtos_hook.report.sideOf(tracer, .{ .guest = memory }),
        .cpu1 = if (cpu1) |pair| rtos_hook.second.sideOn(second_tracers, pair.guest()) else null,
    };
}

const Clock = run_loop.Clock;
const Ends = run_loop.Ends;

pub fn afterRun(
    out: *std.Io.Writer,
    io: std.Io,
    board: *Board,
    image: elf.Image,
    options: cli.Options,
    profile_table: ?*profile.Table,
    ends: run_loop.Ends,
    budget: usize,
    loop: *run_loop.Loop,
    writer: file_ops.Writer,
    second_tracers: *const rtos_hook.second.Tracers,
    eink_recorder: *eink_log.Run,
    audio: *audio_out.Run,
) !u8 {
    const clock = &loop.clock;
    const final = &loop.final;
    const status = loop.status;
    const ran = &loop.ran;
    const tracer = &loop.tracer;
    const watched = try postBootReport(out, clock, &loop.watcher, final, image, options, ends, loop.retire.at, budget);
    if (options.cpu == .zig) {
        // The core lent its retired count; `ran` holds the final count.
        if (tracer.*) |*found| found.trace.fine = ran;
        if (options.ctl_cpu_load) {
            var load = loadOf(
                clock.memory,
                if (tracer.*) |*found| found else null,
                clock.cpu1,
                second_tracers,
            );
            load.has_second = board.desc().hasSecond();
            return ctlLoad(out, load, status);
        }
        try zig(
            out,
            io,
            board,
            loop,
            image,
            options,
            profile_table,
            ends,
            writer,
            second_tracers,
            watched,
            eink_recorder,
            audio,
        );
    } else if (options.ctl_cpu_load) {
        return ctlLoad(out, .{}, status);
    } else try captureFrames(board, io, options);
    try finishEinkLog(out, io, options, eink_recorder);
    return status;
}
pub const BootWriter = struct {
    output: *std.Io.Writer,
    quiet: bool,

    pub fn print(self: BootWriter, comptime format: []const u8, args: anytype) !void {
        if (!self.quiet) try self.output.print(format, args);
    }

    pub fn writeAll(self: BootWriter, bytes: []const u8) !void {
        if (!self.quiet) try self.output.writeAll(bytes);
    }
};

fn postBootReport(
    out: *std.Io.Writer,
    clock: *Clock,
    watcher: *zig_watch.Recorder,
    final: *const boot.Regs,
    image: elf.Image,
    options: cli.Options,
    ends: Ends,
    retire_at: u32,
    budget: usize,
) !?watchpoint.Watched {
    clock.soakFaults();
    const watched = watcher.result(final.pc);
    if (clock.policy) |asked| asked.soak.place(
        final.pc,
        if (clock.board.clock.running()) clock.board.clock.now else null,
    );
    const said = BootWriter{ .output = out, .quiet = options.ctl_cpu_load };
    if (ends.point) |point| {
        try break_sym.verdict(said, options.break_place.?, point.*, retire_at, final.pc, budget);
    } else try stop_sym.verdict(
        said,
        options.stop_symbol,
        if (ends.stop) |watch| watch.* else null,
        if (ends.timed) |due| due.* else null,
        final.pc,
        budget,
    );
    if (ends.undefined_sites) |found| try undefined_report.print(said, image, found.*);
    return watched;
}

fn finishEinkLog(out: *std.Io.Writer, io: std.Io, options: cli.Options, recorder: *eink_log.Run) !void {
    const path = options.frames.eink_log orelse return;
    try recorder.write(io, path);
    if (!options.report_json) try recorder.printTotals(out);
}

fn fallbackProfileMetrics(
    board: *const Board,
    clock: *const Clock,
    final: *const boot.Regs,
    image: elf.Image,
) device_metrics.Snapshot {
    var snap = device_metrics.collectWithPeripherals(null, clock.memory.store, image, null, 0, &board.dma, &board.npu);
    snap.attached = true;
    snap.msp.pointer = final.msp;
    snap.msp.lowest = final.msp;
    snap.psp.pointer = final.psp;
    snap.psp.lowest = final.psp;
    return snap;
}

fn captureFrames(board: *Board, io: std.Io, options: cli.Options) !void {
    var frames = try frames_out.Run.initForCli(std.heap.page_allocator, io, board, options.frames);
    defer frames.deinit(board);
    try frames.finish(board);
}

test "run_report attaches hardware metrics snapshot to profile_table for text and JSON output" {
    const alloc = std.testing.allocator;
    const clocks = @import("ra8_chip").periph.clocks;
    const Store = @import("ra8_chip").core.cpu.memory.store.Store;

    var board = Board.init(alloc);
    defer board.deinit();
    board.dma.dma_transfers = 4;
    board.dma.dma_stall_cycles = 11;
    board.dma.bus_contention_cycles = 19;
    board.npu.npu_active_cycles = 250;
    board.npu.npu_stall_cycles = 15;

    var store = try Store.init(null);
    defer store.deinit();
    var timebase: clocks.Clocks = .{};
    var loop: run_loop.Loop = .{};
    loop.clock = .{
        .io = std.testing.io,
        .memory = .{ .store = &store },
        .board = &board,
        .timebase = &timebase,
    };
    loop.final.msp = 0x2200_1F00;
    loop.final.psp = 0x2200_2F00;

    var table: profile.Table = .{ .image = .{ .bytes = &.{} } };
    var eink_rec = eink_log.Run.init(alloc, &board);
    defer eink_rec.deinit();
    var audio: audio_out.Run = .{};
    defer audio.deinit();
    var tracers: rtos_hook.second.Tracers = .{};
    const nop_writer: file_ops.Writer = .{
        .context = undefined,
        .writeFn = struct {
            fn f(_: *anyopaque, _: std.Io, _: []const u8, _: []const u8) anyerror!void {}
        }.f,
        .writeStreamFn = struct {
            fn f(_: *anyopaque, _: std.Io, _: []const u8, _: *anyopaque, _: *const fn (*anyopaque, *std.Io.Writer) anyerror!void) anyerror!void {}
        }.f,
    };

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try zig(
        &out.writer,
        std.testing.io,
        &board,
        &loop,
        table.image,
        .{ .report_json = true, .profile = true },
        &table,
        .{},
        nop_writer,
        &tracers,
        null,
        &eink_rec,
        &audio,
    );
    const hw = table.counters orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u64, 4), hw.dma.dma_transfers);
    try std.testing.expectEqual(@as(u64, 250), hw.npu.npu_active_cycles);
    try std.testing.expectEqual(@as(u32, 0x2200_1F00), hw.msp_lowest);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, out.written(), .{});
    defer parsed.deinit();
    const prof_obj = parsed.value.object.get("profile").?.object;
    const hw_obj = prof_obj.get("hardware").?.object;
    try std.testing.expectEqual(@as(i64, 4), hw_obj.get("dma").?.object.get("dma_transfers").?.integer);
    try std.testing.expectEqual(@as(i64, 250), hw_obj.get("npu").?.object.get("npu_active_cycles").?.integer);
}
