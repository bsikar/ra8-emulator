//! `--trace-rtos` on CPU1, as core 1 (RA8EMU-262).
//!
//! CPU1 runs its own image on its own Zig core and store, with its own
//! clock, so it gets its own tracer: the symbol is looked up in the CPU1
//! image, a listener sits in front of CPU1's bus and exception source, and
//! every event is tagged cpu1. CPU0's tracer is untouched.
//!
//! The run owns the tracer state (`Tracers`): a run has at most one CPU1
//! and so at most one of these, and it lives as long as the run's CPU1.
const std = @import("std");

const elf = @import("ra8_board").image.elf;
const file_ops = @import("../file_ops.zig");
const Guest = @import("ra8_chip").core.cpu.memory.guest.Guest;
const rtos_hook = @import("hook.zig");
const second_core = @import("ra8_chip").core.second.core;
const test_ra8_board = @import("ra8_board");
const test_ra8_chip = @import("ra8_chip");

/// CPU1's tracer state, owned by the run that armed it: a run has at most
/// one CPU1, so its tracer and listener live inside the run instead of
/// this module (RA8EMU-181's per-machine rule).
pub const Tracers = struct {
    /// The tracer `print` reports, once CPU1 was traced.
    tracer: ?*rtos_hook.Tracer = null,
    zig_tracer: rtos_hook.Tracer = undefined,
    zig_listener: rtos_hook.zig.Listener = undefined,
};

/// CPU1's trace and load, names read through CPU1's memory. Nothing when
/// there is no CPU1 or it was not traced.
pub fn print(
    out: anytype,
    io: std.Io,
    writer: ?file_ops.Writer,
    options: anytype,
    tracers: *const Tracers,
    second: ?Guest,
) !void {
    try printOn(out, io, writer, options, tracers, second orelse return);
}

/// `print` for a CPU1 whose memory is `memory`, engine or store (RA8EMU-588).
pub fn printOn(
    out: anytype,
    io: std.Io,
    writer: ?file_ops.Writer,
    options: anytype,
    tracers: *const Tracers,
    memory: Guest,
) !void {
    const tracer = tracers.tracer orelse return;
    try rtos_hook.report.all(out, io, writer, options, tracer, rtos_hook.Memory{ .guest = memory });
}

/// CPU1's tracer and the memory its names are read through, for
/// `--report json` (RA8EMU-266, RA8EMU-588). Null when CPU1 was not traced.
pub fn sideOn(tracers: *const Tracers, memory: Guest) ?rtos_hook.report.Side {
    const tracer = tracers.tracer orelse return null;
    return .{ .tracer = tracer, .memory = .{ .guest = memory } };
}

/// `--trace-rtos` on CPU1's Zig core under `--cpu zig --cpu1` (RA8EMU-341).
/// The listener sits in front of CPU1's bus and exception source, as
/// rtos_zig.zig does for CPU0; stamps come from CPU1's own SysTick count
/// and load from its retired count. `print` then reports it as cpu1.
pub fn armZig(
    pair: *second_core.zig.run.Driver,
    io: std.Io,
    reader: file_ops.Reader,
    wanted: ?rtos_hook.load.Window,
    path: ?[]const u8,
    tracers: *Tracers,
) void {
    const named = path orelse return;
    if (wanted == null) return;
    const bytes = reader.readAlloc(io, named, std.heap.page_allocator, second_core.limits.image_bytes) catch return;
    defer std.heap.page_allocator.free(bytes);
    const image = elf.Image.init(bytes) catch return;
    tracers.zig_tracer = rtos_hook.resolveOn(image, wanted, 1) orelse return;
    listenZig(pair, &tracers.zig_tracer, tracers);
}

/// Put `tracer` in front of CPU1's Zig core and make it the one `print` reports.
fn listenZig(pair: *second_core.zig.run.Driver, tracer: *rtos_hook.Tracer, tracers: *Tracers) void {
    tracer.now = &pair.second.state.timebase.ticks;
    tracer.trace.fine = &pair.core.cpu.retired;
    tracers.zig_listener = .{ .tracer = tracer };
    const cpu = &pair.core.cpu;
    cpu.bus = tracers.zig_listener.onBus(cpu.bus);
    if (cpu.source) |inner| cpu.source = tracers.zig_listener.onSource(inner);
    tracers.tracer = tracer;
}

const memmap = test_ra8_chip.core.memmap;

const pointer: u32 = memmap.sram_base + 0x1ABC;
const thread: u32 = memmap.sram_base + 0x10F0;
const code: u32 = memmap.sram_base + 0x40;
// str r1, [r0]   then   b .
const store_then_park = [_]u8{ 0x01, 0x60, 0xfe, 0xe7 };

const Board = test_ra8_board.board.Board;
const test_Driver = test_ra8_chip.core.second.core.zig.run.Driver;
const vectors: u32 = memmap.sram_base + 0x1000;
const zig_code: u32 = vectors + 0x200;

/// CPU1 on its Zig core, reset into STR r1, [r0] then B . from its own store.
fn bring(driver: *test_Driver, board: *Board) !void {
    driver.second = .{ .state = .{ .vector_base = vectors } };
    driver.wiring = null;
    driver.cycle_remainder = 0;
    driver.store = try test_ra8_chip.core.cpu.memory.store.Store.init(null);
    errdefer driver.close();
    const memory: test_ra8_chip.core.cpu.memory.guest.Guest = .{ .store = &driver.store.? };
    try memory.writeWord(vectors, vectors + 0x800);
    try memory.writeWord(vectors + 4, zig_code | 1);
    try memory.write(zig_code, &store_then_park);
    try driver.core.openOn(memory, test_ra8_chip.core.second.core.zig.Units.of(&driver.second), &board.bus);
    driver.core.cpu.regs.set(0, pointer);
    driver.core.cpu.regs.set(1, thread);
}

test "a core-1 tracer in front of CPU1's Zig core records its switch as cpu1" {
    var board = Board.init(std.testing.allocator);
    defer board.deinit();
    var driver: test_Driver = undefined;
    try bring(&driver, &board);
    defer driver.close();
    var tracer: rtos_hook.Tracer = .{ .address = pointer, .core = 1 };
    var tracers: rtos_hook.second.Tracers = .{};
    rtos_hook.second.listenZig(&driver, &tracer, &tracers);
    driver.round(3);
    const events = tracer.trace.list();
    try std.testing.expectEqual(@as(usize, 1), events.len);
    try std.testing.expectEqual(@as(u1, 1), events[0].core);
    try std.testing.expectEqual(thread, events[0].thread);
}
