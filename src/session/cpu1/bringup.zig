//! CPU1 brought up beside an opened harness (RA8EMU-1147), shared by the
//! debug front and the session server. CPU1 reads its own image, runs on
//! its own Zig core paired with CPU0 for exclusive access, and waits
//! parked in the session until it is given the session or run by core.
const chip = @import("ra8_chip");

const std = @import("std");

const board_wiring = @import("ra8_board").wiring;
const cpu1_image = @import("image.zig");
const cpu_mod = @import("ra8_chip").core.cpu.cpu;
const cpuid = @import("ra8_chip").periph.cpuid;
const dwt = @import("ra8_chip").periph.dwt;
const elf = @import("ra8_board").image.elf;
const exclusive_peer = @import("ra8_chip").core.cpu.exclusive_peer;
const file_ops = @import("../file_ops.zig");
const Guest = @import("ra8_chip").core.cpu.memory.guest.Guest;
const harness = @import("../harness/harness.zig");
const rtos_hook = @import("../rtos/hook.zig");
const rtos_publish = @import("../rtos/publish.zig");
const second_core = @import("ra8_chip").core.second.core;
const step_hook = @import("../step_hook.zig");
const stop_machine = @import("../stop_machine.zig");
const symbols = @import("../symbols.zig");
const watch_bus = @import("../watch/bus.zig");
const widget_tree = @import("../widget_tree.zig");

/// Holds what CPU1 runs on; it stays put while the session has it.
pub const Cpu1 = struct {
    pair: second_core.zig.run.Driver = undefined,
    machine: stop_machine.Machine = .{ .dwt = .{ .numcomp = dwt.numcompOf(cpuid.cpu1) } },
    driver: step_hook.Driver = undefined,
    watching: watch_bus.WatchBus = undefined,
    bytes: []u8 = &.{},
    /// CPU1's image, for its names, frames and lines.
    image: ?elf.Image = null,
    paired: ?*cpu_mod.Cpu = null,
    opened: ?harness.Harness = null,
    /// CPU1's RTOS tracer, its bus listener and its publisher onto the
    /// session's event stream, once traceRtos arms them (RA8EMU-840).
    tracer: ?rtos_hook.Tracer = null,
    listener: rtos_hook.zig.Listener = undefined,
    publisher: rtos_publish.Publisher = undefined,

    /// Bring CPU1 up from the ELF at `path` read through `reader` beside
    /// `opened`, park it in the session and give the session back to CPU0.
    pub fn open(
        self: *Cpu1,
        allocator: std.mem.Allocator,
        io: std.Io,
        reader: file_ops.Reader,
        opened: *harness.Harness,
        path: []const u8,
    ) !void {
        if (opened.session().root != null) return error.HistoryAlreadyRooted;
        _ = try opened.board().desc().cores.require(.cpu1);
        const bytes = try reader.readAlloc(io, path, allocator, second_core.limits.image_bytes);
        defer allocator.free(bytes);
        try self.openBytes(allocator, opened, bytes);
    }

    /// Initial CPU1 creation from offline bytes. Must precede a frozen root;
    /// this loads initial state directly, without a reload intervention.
    pub fn openBytes(self: *Cpu1, allocator: std.mem.Allocator, opened: *harness.Harness, bytes: []const u8) !void {
        if (opened.session().root != null) return error.HistoryAlreadyRooted;
        if (opened.session().live.other != null) return error.SecondCoreAlreadyOpen;
        const desc = try opened.board().desc().cores.require(.cpu1);
        errdefer self.* = .{};
        self.machine = .{
            .dwt = .{ .numcomp = desc.dwtComparators() },
            .fpb = .{ .num_code = desc.scs.fpb_code },
        };
        self.bytes = try allocator.dupe(u8, bytes);
        errdefer allocator.free(self.bytes);
        _ = try cpu1_image.openBytesFor(
            &self.pair,
            board_wiring.cpu1(opened.board()),
            self.bytes,
            opened.guest(),
            opened.board().desc().memory,
        );
        errdefer self.pair.close();
        self.image = try elf.Image.init(self.bytes);
        // Allocate the loaded-image copy before publishing pointers into self.
        const loaded = try allocator.dupe(u8, self.bytes);
        opened.state.loading.loaded[1] = loaded;
        const cpu1 = &self.pair.core.cpu;
        self.driver = .{ .machine = &self.machine };
        self.watching = .{ .inner = cpu1.bus, .driver = &self.driver };
        cpu1.bus = self.watching.view();
        exclusive_peer.pair(opened.primaryCpu(), cpu1);
        chip.core.scheduler.pairEvents(opened.primaryCpu(), cpu1);
        self.paired = opened.primaryCpu();
        const live = opened.session();
        live.widget_tree_addresses[1] = symbols.addressOf(self.image.?, widget_tree.symbol) orelse
            symbols.addressOf(self.image.?, widget_tree.legacy_symbol);
        live.live.other = .{
            .core = .{ .cpu = cpu1 },
            .machine = &self.machine,
            .watch = &self.watching,
            .index = 1,
            .budget = live.live.budget,
        };
        opened.attachCore(.cpu1, cpu1, self.pair.guest());
        opened.bindSecondDriver(&self.pair);
        opened.state.edge.pair = &self.pair;
        if (live.live.boundary) |*edge| edge.pair = &self.pair;
        self.opened = opened.*;
    }

    pub fn cpu(self: *Cpu1) *cpu_mod.Cpu {
        return &self.pair.core.cpu;
    }

    /// Publish CPU1's ThreadX switches and exception entry and return on
    /// the session's event stream (RA8EMU-840), the way Harness.traceRtos
    /// does for CPU0. The tracer resolves from CPU1's own image; stamps
    /// come from the shared board clock, the timeline the model folds
    /// both cores onto, and load from CPU1's retired count.
    /// False when CPU1's image has no current-thread pointer to trace.
    pub fn traceRtos(self: *Cpu1, opened: *harness.Harness) bool {
        const image = self.image orelse return false;
        self.tracer = rtos_hook.resolveOn(image, .{}, 1) orelse return false;
        const tracer = &self.tracer.?;
        tracer.now = &opened.board().time.base.retired;
        tracer.trace.fine = &self.pair.core.cpu.retired;
        tracer.exceptions = rtos_hook.isr.Watcher.start(&self.pair.core.pending.model);
        self.listener = .{ .tracer = tracer };
        const cpu1 = &self.pair.core.cpu;
        cpu1.bus = self.listener.onBus(cpu1.bus);
        if (cpu1.source) |inner| cpu1.source = self.listener.onSource(inner);
        const live = opened.session();
        self.publisher = .{
            .trace = &tracer.trace,
            .stream = &live.event_stream,
            .inner = live.live.boundary,
            .time = &opened.board().time.base,
        };
        live.live.boundary = self.publisher.hook();
        return true;
    }

    /// Arm exception/ISR watching on CPU1 without requiring ThreadX symbols.
    pub fn traceExceptions(self: *Cpu1, opened: *harness.Harness) bool {
        if (self.tracer != null) return true;
        self.tracer = rtos_hook.exceptionsOnly(1);
        const tracer = &self.tracer.?;
        tracer.now = &opened.board().time.base.retired;
        tracer.trace.fine = &self.pair.core.cpu.retired;
        tracer.exceptions = rtos_hook.isr.Watcher.start(&self.pair.core.pending.model);
        self.listener = .{ .tracer = tracer };
        const cpu1 = &self.pair.core.cpu;
        if (cpu1.source) |inner| cpu1.source = self.listener.onSource(inner);
        const live = opened.session();
        self.publisher = .{
            .trace = &tracer.trace,
            .stream = &live.event_stream,
            .inner = live.live.boundary,
            .time = &opened.board().time.base,
        };
        live.live.boundary = self.publisher.hook();
        return true;
    }

    /// Hands every CPU1 switch and exception entry/return to `observer`.
    pub fn observeRtos(self: *Cpu1, observer: ?rtos_hook.trace_events.Observer) bool {
        const tracer = if (self.tracer) |*found| found else return false;
        tracer.trace.observer = observer;
        return true;
    }

    /// Turn CPU1's RTOS tracing on unless it already is; false when its
    /// image has no current-thread pointer to trace.
    pub fn traceIfRtos(self: *Cpu1, opened: *harness.Harness) bool {
        if (self.tracer) |*found| {
            if (found.track_threads) return true;
            const image = self.image orelse return false;
            const resolved = rtos_hook.resolveOn(image, .{}, 1) orelse return false;
            found.address = resolved.address;
            found.track_threads = true;
            const cpu1 = &self.pair.core.cpu;
            cpu1.bus = self.listener.onBus(cpu1.bus);
            return true;
        }
        return self.traceRtos(opened);
    }

    /// CPU1's guest memory, for the trace topic's thread names.
    pub fn guest(self: *Cpu1) Guest {
        return self.pair.guest();
    }

    pub fn close(self: *Cpu1, allocator: std.mem.Allocator) void {
        if (self.opened) |h| {
            const st = h.state;
            if (st.persistent) |held| held.recorder.force() catch |err| {
                std.log.warn("cpu1: checkpoint flush on close failed: {s}", .{@errorName(err)});
            };
            if (st.window) |held| held.detachSecond();
            st.edge.second = null;
            st.edge.second_memory = null;
            st.edge.pair = null;
            st.files.pair = null;
            st.loading.cpu[1] = null;
            st.loading.memory[1] = null;
            st.session.live.other = null;
            if (st.session.live.boundary) |*edge| edge.pair = null;
            self.opened = null;
        }
        if (self.paired) |cpu0| {
            exclusive_peer.unpair(cpu0, &self.pair.core.cpu);
            cpu0.event_sender = null;
        }
        if (self.image != null) self.pair.close();
        allocator.free(self.bytes);
        self.* = .{};
    }
};
