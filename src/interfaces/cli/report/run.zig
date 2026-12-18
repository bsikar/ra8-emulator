//! The order the sections of a run's report come out in.
//!
//! Every other file in src/board writes one block's account of itself.
//! This one decides the running order and nothing else, so main.zig can ask
//! for the report in a single call and the order lives somewhere a reader
//! can find it.
//!
//! The undefined block comes last on purpose. It is the one section that
//! can invalidate everything above it: a run that executed an instruction
//! the architecture does not define has computed every address, length and
//! sector number after that point out of a program counter. Printed last it
//! reads as a verdict on the report rather than as one more block's account
//! of itself.
const std = @import("std");

const Board = @import("ra8_board").board.Board;
const bus_fault = @import("ra8_chip").periph.bus_fault;
const clocks = @import("ra8_chip").periph.clocks;
const pacing = @import("ra8_session").run.pacing;
const ra8_board = @import("ra8_board");
const ra8_chip = @import("ra8_chip");
const report = @import("../report.zig");
const report_part = @import("part.zig");
const report_timing = @import("timing.zig");
const RunPolicy = @import("ra8_session").run.policy.RunPolicy;
const Writer = @import("../report.zig").Writer;

/// One line for the BusFaults a run raised, and nothing when it raised none.
fn busErrors(out: Writer, tally: bus_fault.Tally) !void {
    if (tally.raised == 0) return;
    try out.print("bus faults: {d} raised, {d} escalated to HardFault\n", .{ tally.raised, tally.escalated });
}

/// What a `--cpu zig` run can report: the part, the bus, its own timebase
/// and the blocks, with the instructions it retired as the elapsed time. The
/// pend/idle seam counts and the stepped-instruction counts have no source
/// on the Zig core, so a line says they are not
/// reported. The
/// BusFaults a `--bus-errors` run raised close it.
pub fn zigCore(
    out: Writer,
    board: *Board,
    policy: ?*const RunPolicy,
    timebase: clocks.Clocks,
    retired: u64,
    bus_errors: bus_fault.Tally,
) !void {
    try report_part.printMachine(out, board.desc());
    try report.bus(board, out);
    try report_timing.clock(out, timebase);
    if (policy) |asked| {
        try pacing.line(out, asked.pacing, board.time.base.now());
        try asked.soak.line(out);
    }
    try out.print("zig core: pend/idle seam counts and stepped-instruction counts are not reported\n", .{});
    try report.blocks(board, out, .{ .elapsed = retired });
    try busErrors(out, bus_errors);
}

/// What CPU1 did, printed under CPU0's own account of the run.
pub const cpu1 = @import("cores.zig").cpu1;

const Store = ra8_chip.core.cpu.memory.store.Store;

/// Run `zigCore` on a fresh board into a scratch file and return what it wrote.
fn zigReport(buf: []u8) ![]const u8 {
    return zigReportWith(buf, .{});
}

/// The same, with a timebase the caller has already charged.
fn zigReportWith(buf: []u8, timebase: ra8_chip.periph.clocks.Clocks) ![]const u8 {
    // Attaching wires the blocks to their power domains, which the report
    // reads; a zig run attaches them over CPU0's own store.
    var store = try Store.init(null);
    defer store.deinit();
    var board = ra8_board.board.Board.init(std.testing.allocator);
    defer board.deinit();
    try ra8_board.wiring.attachBlocks(&board, .{ .store = &store });
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const file = try dir.dir.createFile(std.testing.io, "report.txt", .{ .read = true });
    defer file.close(std.testing.io);
    var held: [512]u8 = undefined;
    var writer = file.writer(std.testing.io, &held);
    try zigCore(&writer.interface, &board, null, timebase, 42, .{});
    try writer.interface.flush();
    const len = try file.readPositionalAll(std.testing.io, buf, 0);
    return buf[0..len];
}

test "a zig run reports the bus and the blocks and says what it leaves out" {
    var buf: [4096]u8 = undefined;
    const text = try zigReport(&buf);
    try std.testing.expect(std.mem.startsWith(u8, text, "peripheral accesses: 0 read, 0 written"));
    try std.testing.expect(
        std.mem.indexOf(
            u8,
            text,
            "zig core: pend/idle seam counts and stepped-instruction counts are not reported\n",
        ) != null,
    );
    try std.testing.expect(std.mem.indexOf(u8, text, "GPIO LEDs: none driven\n") != null);
}

test "a quiet board prints no console line" {
    var buf: [4096]u8 = undefined;
    const text = try zigReport(&buf);
    try std.testing.expect(std.mem.indexOf(u8, text, "SCI console:") == null);
}

/// Run `busErrors` into a scratch file and return what it wrote.
fn busLine(buf: []u8, tally: ra8_chip.periph.fault.status.bus.Tally) ![]const u8 {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const file = try dir.dir.createFile(std.testing.io, "bus.txt", .{ .read = true });
    defer file.close(std.testing.io);
    var held: [256]u8 = undefined;
    var writer = file.writer(std.testing.io, &held);
    try busErrors(&writer.interface, tally);
    try writer.interface.flush();
    const len = try file.readPositionalAll(std.testing.io, buf, 0);
    return buf[0..len];
}

test "a run that raised no BusFault prints nothing for them" {
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("", try busLine(&buf, .{}));
}

test "a run that raised BusFaults says how many and how many escalated" {
    var buf: [256]u8 = undefined;
    const text = try busLine(&buf, .{ .raised = 3, .escalated = 1 });
    try std.testing.expectEqualStrings("bus faults: 3 raised, 1 escalated to HardFault\n", text);
}
test "a zig run reports its own timebase (RA8EMU-470)" {
    var buf: [4096]u8 = undefined;
    const text = try zigReportWith(&buf, .{ .elapsed = 1000, .cycles = 1000, .ticks = 3, .pends = 2 });
    try std.testing.expect(
        std.mem.indexOf(u8, text, "time: 1000 cycles elapsed, 3 SysTick periods, 2 pended\n") != null,
    );
    try std.testing.expect(std.mem.indexOf(u8, text, "NEVER TOLD") == null);
}

test "a zig run names the SysTick periods that raised nothing" {
    var buf: [4096]u8 = undefined;
    const text = try zigReportWith(&buf, .{ .elapsed = 500, .cycles = 500, .ticks = 5, .pends = 1, .collapsed = 4 });
    try std.testing.expect(
        std.mem.indexOf(
            u8,
            text,
            "time: 500 cycles elapsed, 5 SysTick periods, 1 pended, 4 PERIOD(S) THE FIRMWARE WAS NEVER TOLD ABOUT\n",
        ) != null,
    );
}
