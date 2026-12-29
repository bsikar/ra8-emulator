//! Heap-stable machine state and callbacks owned by a Harness.
const advance_mod = @import("advance.zig");
const Board = @import("ra8_board").board.Board;
const board_api = @import("ra8_board");
const board_boundary = @import("../board/boundary.zig");
const BoardBus = @import("ra8_chip").core.cpu.board_bus.BoardBus;
const bus_fault = @import("ra8_chip").periph.bus_fault;
const checkpoints = @import("checkpoints.zig");
const chunk_clock = @import("../chunk_clock.zig");
const Cpu0 = @import("ra8_board").cpu0_store.Cpu0;
const cpu_mod = @import("ra8_chip").core.cpu.cpu;
const decode = @import("ra8_chip").core.cpu.decode;
const device_metrics = @import("../device_metrics.zig");
const elf = @import("ra8_board").image.elf;
const files = @import("files.zig");
const history_trail = @import("../history/trail.zig");
const input_script = @import("ra8_components").input_script;
const LoaderState = @import("loader_state.zig").LoaderState;
const machine_mod = @import("ra8_chip").core.machine;
const metrics = @import("metrics.zig");
const mpu_check = @import("ra8_chip").core.cpu.board_bus.mpu_check;
const nv_mram = @import("nv_mram.zig");
const NvicSource = @import("ra8_chip").core.cpu.exception.nvic_source.NvicSource;
const Options = @import("options.zig").Options;
const profile = @import("ra8_board").profile;
const QuietSource = @import("ra8_chip").core.cpu.exception.quiet_source.QuietSource;
const Reboot = @import("ra8_chip").core.reboot.Reboot;
const SauSource = @import("ra8_chip").core.cpu.sau_source.SauSource;

const rtos_hook = step_hook.rtos.hook;
const rtos_publish = step_hook.rtos.publish;
const session_api = @import("../api.zig");
const session_display = @import("../board/display.zig");
const session_faults = @import("../board/faults/faults.zig");
const session_history = @import("../history.zig");
const session_plug = @import("../board/plug.zig");
const session_state = @import("../board/state.zig");
const std = @import("std");
const step_hook = @import("../step_hook.zig");
const stop_machine = @import("../stop_machine.zig");
const transport_mod = @import("../transport/transport.zig");
const txm_debug = @import("../rtos_modules/debug.zig");
const txm_publish = @import("../rtos_modules/publish.zig");
const watch_bus = @import("../watch/bus.zig");
const window_box = @import("window.zig");

pub const State = struct {
    allocator: std.mem.Allocator,
    bytes: []u8,
    image: elf.Image,
    board: Board,
    /// The board profile the run opened with, its labels pointing into the
    /// caller's text (RA8EMU-1152).
    profile: profile.Profile = undefined,
    cpu0: Cpu0,
    memory: BoardBus,
    /// CPU0's MPU check, armed as a plain run arms it (boot.zig).
    check: mpu_check.Check,
    sau: SauSource = undefined,
    bus_miss: u32 = 0,
    bus_tally: bus_fault.Tally = .{},
    machine: stop_machine.Machine,
    driver: step_hook.Driver,
    watching: watch_bus.WatchBus,
    cpu: cpu_mod.Cpu,
    /// CPU0's decoded instructions and formed blocks, as a plain run keeps them
    /// (boot.zig runOn), so a session runs at a plain run's pace (RA8EMU-1120).
    decoded: decode.cache.DecodeCache,
    formed: *decode.block_cache.BlockCache,
    pending: NvicSource,
    quiet: QuietSource,
    loading: LoaderState,
    session: session_api.Session,
    /// The control plane the front ends drive; rebuilt live, never saved.
    transport: transport_mod.Transport,
    plugs_arena: std.heap.ArenaAllocator,
    plugs: session_plug.Plugs,
    faults: session_faults.Faults,
    edge: board_boundary.BoardBoundary,
    chunk: chunk_clock.ChunkClock,
    files: session_state.Files,
    state_file: files.StateFile,
    nv_mram: nv_mram.Store = .{},
    history: session_history.History,
    /// The input landing adapter (slice 16) and its observer: board dispatches
    /// report through it, and the boundary's saved state carries its position.
    landing: session_history.Landing,
    landing_observer: input_script.Script.Landing,
    /// The undo trail while a run records, null until `record` starts it.
    recording: ?history_trail.Recording = null,
    /// The reverse window recording the live run, once `openWindow` built it.
    window: ?*window_box.Window = null,
    /// The armed checkpoint pair when the application bound a host history root.
    persistent: ?*checkpoints.Armed = null,
    reboot: Reboot,
    display: session_display.Host,
    metrics_tracking: [2]metrics.Track,
    tracer: ?rtos_hook.Tracer,
    listener: rtos_hook.zig.Listener,
    publisher: rtos_publish.Publisher,
    module_watch: txm_publish.Watcher,
    /// Set by watchModules and pairModules; the state is built without defaults.
    modules: txm_debug.Table,

    pub fn armRuntime(self: *State, machine: *const machine_mod.Machine, options: Options) void {
        self.bus_miss = 0;
        self.bus_tally = .{};
        if (machine.primary().security and (options.attribution or machine.peripheralsKind() == .hx6538)) {
            self.sau = .{ .unit = &self.board.partitions, .idau = &self.board.idau };
            self.cpu.attribution = self.sau.source();
        }
        if (options.bus_errors) {
            self.cpu.bus.miss = &self.bus_miss;
            self.cpu.bus.tally = &self.bus_tally;
        }
    }

    pub fn metricsRead(context: *anyopaque, core: u1) device_metrics.Snapshot {
        const self: *State = @ptrCast(@alignCast(context));
        return metrics.read(self, core);
    }

    pub fn advance(context: *anyopaque, max_ns: u64) anyerror!void {
        const self: *State = @ptrCast(@alignCast(context));
        try advance_mod.run(&self.session, &self.board, &self.edge, max_ns);
    }

    pub fn bindSnapshot(self: *State, allocator: std.mem.Allocator, io: std.Io, options: Options) void {
        self.files = .{
            .store = &self.cpu0.store.?,
            .cpu = &self.cpu,
            .board = &self.board,
            .edge = &self.edge,
            .session = &self.session,
            .image = self.bytes,
            .image_hash = board_api.snapshot.run.imageIdentity(self.bytes),
            .images = &self.loading.loaded,
            .hashes = &self.loading.hashes,
            .pending = &self.pending,
            .attachments = .{ .arena = &self.plugs_arena, .plugs = &self.plugs, .faults = &self.faults },
            .bus_miss = &self.bus_miss,
            .bus_tally = &self.bus_tally,
        };
        self.state_file = .{
            .allocator = allocator,
            .io = io,
            .files = &self.files,
            .dir = options.state_dir,
            .store = if (options.files) |ops| ops.state else null,
        };
        self.nv_mram = .init(allocator, io, options.state_dir, options.nv_mram_name, options.files);
        self.nv_mram.rollback_policy = options.nv_mram_rollback;
        self.files.nv_mram = self.nv_mram.hook();
    }
};
