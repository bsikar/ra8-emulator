//! On-demand per-core RTOS ownership for device metrics.
const board = @import("ra8_board");
const chip = @import("ra8_chip");
const symbols = @import("../symbols.zig");

const std = @import("std");

const elf = @import("ra8_board").image.elf;
const metrics = @import("../device_metrics.zig");
const rtos = @import("../rtos/hook.zig");

pub const Track = struct {
    tracer: rtos.Tracer = undefined,
    listener: rtos.zig.Listener = undefined,
    bound: bool = false,
    armed: bool = false,
    identity: ?[16]u8 = null,
    sampled_retired: u64 = 0,
    epoch: u64 = 0,
};

fn readExplicitPrimary(state: anytype, cpu: anytype, image: elf.Image) ?metrics.Snapshot {
    const tracer = if (state.tracer) |*t| t else return null;
    if (!tracer.track_threads) return null;
    const track = &state.metrics_tracking[0];
    if (cpu.metrics_epoch != track.epoch or
        cpu.retired < track.sampled_retired or
        cpu.retired < tracer.trace.load.cores[0].since)
    {
        seed(tracer, cpu, state.loading.memory[0], 0);
    }
    track.epoch = cpu.metrics_epoch;
    track.sampled_retired = cpu.retired;
    return metrics.collect(cpu, &state.cpu0.store.?, image, &tracer.trace.load, 0);
}

fn rearmTrack(state: anytype, track: *Track, cpu: anytype, image: elf.Image, core: u1) void {
    const address = symbols.addressOf(image, rtos.symbol) orelse {
        track.armed = false;
        // A previously installed listener remains a forwarding adapter.
        if (track.bound) track.tracer = .{ .address = std.math.maxInt(u32) };
        return;
    };
    track.tracer = .{ .address = address, .core = core };
    track.tracer.now = &state.board.time.base.retired;
    track.tracer.trace.fine = &cpu.retired;
    seed(&track.tracer, cpu, state.loading.memory[core], core);
    track.armed = true;
    if (!track.bound) {
        track.listener = .{ .tracer = &track.tracer };
        cpu.bus = track.listener.onBus(cpu.bus);
        if (cpu.source) |source| cpu.source = track.listener.onSource(source);
        track.bound = true;
    }
}

pub fn read(state: anytype, core: u1) metrics.Snapshot {
    const cpu = state.loading.cpu[core] orelse return .{};
    const bytes = state.loading.loaded[core] orelse if (core == 0) state.bytes else return metrics.collect(
        cpu,
        &state.cpu0.store.?,
        null,
        null,
        core,
    );
    const image = elf.Image.init(bytes) catch return .{};
    // Reuse an explicitly armed CPU0 trace rather than wrapping its bus twice.
    if (core == 0) {
        if (readExplicitPrimary(state, cpu, image)) |snap| return snap;
    }
    const track = &state.metrics_tracking[core];
    const identity = state.loading.hashes[core] orelse board.snapshot.run.imageIdentity(bytes);
    const changed = if (track.identity) |old| !std.mem.eql(u8, &old, &identity) else true;
    const rewound = track.armed and
        (cpu.metrics_epoch != track.epoch or
            cpu.retired < track.sampled_retired or
            cpu.retired < track.tracer.trace.load.cores[core].since);
    if (changed or rewound) {
        track.identity = identity;
        rearmTrack(state, track, cpu, image, core);
    }
    track.epoch = cpu.metrics_epoch;
    track.sampled_retired = cpu.retired;
    return metrics.collect(cpu, &state.cpu0.store.?, image, if (track.armed) &track.tracer.trace.load else null, core);
}

/// A new epoch starts with the actual running thread and active exception stack.
fn seed(tracer: *rtos.Tracer, cpu: anytype, memory: ?chip.core.cpu.memory.guest.Guest, core: u1) void {
    tracer.trace.load = .{ .from = cpu.retired };
    for (cpu.active.stack[0..cpu.active.depth]) |entry| {
        tracer.trace.load.feed(.{ .core = core, .when = cpu.retired, .kind = .enter, .exception = entry.number });
    }
    if (memory) |guest| {
        if (guest.readWord(tracer.address)) |thread| {
            tracer.trace.current[core] = thread;
            tracer.trace.load.feed(
                .{
                    .core = core,
                    .when = cpu.retired,
                    .kind = if (thread == 0) .idle else .switch_to,
                    .thread = thread,
                },
            );
        } else |_| {}
    }
}
