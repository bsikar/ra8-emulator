//! Whether the board can go to its next queued event without a boundary in
//! between (RA8EMU-185, slice 3).
//!
//! A sleeping core with nothing pending may run straight to the next edge
//! the event queue knows about. The queue covers the timers (AGT, GPT, RTC,
//! the watchdogs). Some blocks still move once per boundary without a queued
//! event: the low-power timer counts boundaries, the microphone fills a
//! window each one, an armed DMA channel moves there, and the USB host,
//! Ethernet switch, NPU, ADC, CAN and IPC models step their work there. While any of them could be
//! working, a wider stretch would change what they do, so the width stays
//! where it was. The display's vsync is timed rather than stepped, so it is
//! an edge (`vsyncDue`) instead of a reason to stay narrow. So is the GPT:
//! it counts by virtual time, but a stretch over several of its wraps would
//! raise one overflow for all of them, so its next wrap, turn or compare
//! match is an edge too (`gptDue`).
//!
//! The answer is deliberately cautious. A block whose model only reports
//! whether firmware has ever used it counts as busy once it has, even when
//! nothing is in flight. That costs speed, never correctness. Narrower
//! per-block in-flight checks can widen it later. Level sources that raise
//! at every boundary (the console's TXI, USBFS_INT) are already pending when
//! the core is asked, so `sleep_pace.still` keeps the width for them.
const std = @import("std");

const Board = @import("board.zig").Board;
const dmac = @import("ra8_chip").periph.dmac;
const gpt = @import("ra8_chip").periph.gpt;
const gpt_sched = @import("ra8_chip").periph.gpt.sched;
const ulpt = @import("ra8_chip").periph.ulpt;

/// Every block that moves per boundary and is not on the event queue is
/// idle, so nothing but a queued event can happen before the next one.
fn customPartQuiet(board: *const Board) bool {
    const cp = if (board.custom_part) |*mounted| mounted else return true;
    if (cp.spec.vtable.nextDueNsFn == null) return false;
    const due = cp.nextDueNs(board.time.base.now()) orelse return true;
    return due > board.time.base.now();
}

pub fn quietUntilDue(board: *const Board) bool {
    if (!customPartQuiet(board)) return false;
    for (board.lowpower.channels) |channel| if (channel.running()) return false;
    for (&board.dma.channels) |*channel| if (channel.armed()) return false;
    if (!board.microphone.quiet()) return false;
    if (!board.usb.quiet()) return false;
    if (!board.rswitch.quiet() or !board.ptp.quiet()) return false;
    if (!board.npu.quiet() or !board.adc.quiet()) return false;
    if (!board.c6.quiet()) return false;
    return board.can.quiet() and board.mailbox.quiet();
}

/// Cycles until the display's next vsync: an edge of its own, kept on the
/// panel rather than the event queue. Zero when there is none.
pub fn vsyncDue(board: *const Board) u64 {
    const frame = board.display.output.vsync orelse return 0;
    return board.time.base.cyclesUntil(frame.next_ns);
}

/// Cycles until the earliest thing any running GPT channel does next: a
/// saw's wrap, a triangle's peak or trough, or a compare match. Zero when
/// every channel is stopped.
fn earlier(a: ?u64, b: ?u64) ?u64 {
    const vb = b orelse return a;
    return if (a) |va| @min(va, vb) else vb;
}

pub fn gptDue(board: *const Board) u64 {
    const now = board.time.base.now();
    var soonest: ?u64 = null;
    for (board.pwm.channels) |channel| {
        const times = [_]?u64{
            gpt_sched.dueAt(channel, now),
            gpt_sched.turnDueAt(channel, .trough, now),
            gpt_sched.compareDueAt(channel, .a, now),
            gpt_sched.compareDueAt(channel, .b, now),
        };
        for (times) |at| {
            soonest = earlier(soonest, at);
        }
    }
    const next = soonest orelse return 0;
    return @max(board.time.base.cyclesUntil(next), 1);
}

/// Cycles until a mounted `CustomPart`'s next scheduled deadline, or 0 when none.
pub fn customPartDue(board: *const Board) u64 {
    const cp = if (board.custom_part) |*mounted| mounted else return 0;
    const next = cp.nextDueNs(board.time.base.now()) orelse return 0;
    return @max(board.time.base.cyclesUntil(next), 1);
}

fn testInitBoard(board: *Board) void {
    board.* = Board.init(std.testing.allocator);
    board.dma = dmac.Dmac.init(&board.dma_module);
}

test "a fresh board is quiet until its next queued event" {
    var board: Board = undefined;
    testInitBoard(&board);
    defer board.deinit();
    try std.testing.expect(quietUntilDue(&board));
}

test "a running low-power timer keeps the board busy" {
    var board: Board = undefined;
    testInitBoard(&board);
    defer board.deinit();
    board.lowpower.channels[1].cr |= ulpt.control.tstart;
    try std.testing.expect(!quietUntilDue(&board));
}

test "an armed transfer channel keeps the board busy" {
    var board: Board = undefined;
    testInitBoard(&board);
    defer board.deinit();
    board.dma.channels[3].dmcnt |= dmac.field.dte;
    try std.testing.expect(!quietUntilDue(&board));
}

fn testOnFrame(context: *anyopaque, when_ns: u64) void {
    _ = context;
    _ = when_ns;
}

test "the panel's next vsync is an edge ahead of now" {
    var board: Board = undefined;
    testInitBoard(&board);
    defer board.deinit();
    // Board.init leaves the display for attach(); the output stage with a
    // viewer on it is all vsyncDue reads.
    board.display.output = .{ .vsync = .{ .sink = .{ .context = &board, .frame = testOnFrame } } };
    try std.testing.expect(vsyncDue(&board) > 0);
}

test "a panel nobody watches gives no vsync edge" {
    var board: Board = undefined;
    testInitBoard(&board);
    defer board.deinit();
    board.display.output = .{};
    try std.testing.expectEqual(@as(u64, 0), vsyncDue(&board));
}

test "stopped GPT channels give no edge" {
    var board: Board = undefined;
    testInitBoard(&board);
    defer board.deinit();
    try std.testing.expectEqual(@as(u64, 0), gptDue(&board));
}

test "a running GPT channel's next wrap is an edge ahead of now" {
    var board: Board = undefined;
    testInitBoard(&board);
    defer board.deinit();
    board.pwm.channels[0].cr |= gpt.control.cst;
    try std.testing.expect(gptDue(&board) > 0);
}

const test_cp = @import("custom_part.zig");

test "a mounted CustomPart without nextDueNsFn disables quietUntilDue; with one it supplies an edge" {
    const cp = test_cp;
    const Probe = struct {
        due_ns: ?u64 = null,
        fn mount(ctx: ?*anyopaque, _: std.mem.Allocator, _: *cp.MountHost) anyerror!*anyopaque {
            return ctx.?;
        }
        fn nextDue(inst: *const anyopaque, _: u64) ?u64 {
            const self: *const @This() = @ptrCast(@alignCast(inst));
            return self.due_ns;
        }
    };
    var probe: Probe = .{};

    // Without nextDueNsFn: quietUntilDue must return false so WFI does not skip tickCustomPart.
    const no_due_vt: cp.VTable = .{ .mountFn = Probe.mount };
    const no_due_part: cp.CustomPart = .{
        .name = "quiet-no-due",
        .label = "Quiet No Due",
        .context = &probe,
        .vtable = &no_due_vt,
    };
    var board: Board = undefined;
    testInitBoard(&board);
    defer board.deinit();
    board.setCustomPart(std.testing.allocator, &no_due_part);
    try std.testing.expect(!quietUntilDue(&board));
    try std.testing.expectEqual(@as(u64, 0), customPartDue(&board));

    // With nextDueNsFn returning a future deadline: quietUntilDue allows stretching up to customPartDue.
    const with_due_vt: cp.VTable = .{ .mountFn = Probe.mount, .nextDueNsFn = Probe.nextDue };
    const with_due_part: cp.CustomPart = .{
        .name = "quiet-with-due",
        .label = "Quiet With Due",
        .context = &probe,
        .vtable = &with_due_vt,
    };
    board.setCustomPart(std.testing.allocator, &with_due_part);
    var host: cp.MountHost = .{};
    try board.custom_part.?.mount(&host);
    probe.due_ns = board.time.base.now() + 10_000;
    try std.testing.expect(quietUntilDue(&board));
    try std.testing.expect(customPartDue(&board) > 0);
    probe.due_ns = board.time.base.now();
    try std.testing.expect(!quietUntilDue(&board));
}
