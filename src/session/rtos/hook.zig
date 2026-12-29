//! `--trace-rtos` (RA8EMU-221): the tracer and its report.
//!
//! src/session/rtos/trace.zig turns stores to the RTOS (`_tx_*` ABI) current-thread
//! pointer into switch events. This file finds `_tx_thread_current_ptr` in
//! the image, holds the Tracer that stamps each store with the run's own
//! clock, and prints the trace once the run is over.
//!
//! Each switch is printed with the thread's name, read from its TX_THREAD
//! once the run is over (src/session/rtos/names.zig, RA8EMU-223). Exception
//! entry and return are traced with them (src/session/rtos/isr.zig,
//! RA8EMU-224).
//!
//! The Zig core feeds the tracer through src/session/rtos/zig.zig, and CPU1
//! through src/session/rtos/second.zig.
const std = @import("std");

const elf = @import("ra8_board").image.elf;
const Guest = @import("ra8_chip").core.cpu.memory.guest.Guest;
const rtos_trace = @import("trace.zig");
const symbols = @import("../symbols.zig");
const target_model = @import("ra8_target_model");
const test_ra8_board = @import("ra8_board");

/// The trace's event shape and observer, for an index fed from the run.
pub const trace_events = rtos_trace;
/// `--trace-rtos-out FILE`: the trace as a file, and its reader (RA8EMU-345).
pub const file = @import("file.zig");
pub const isr = @import("isr.zig");
pub const load = @import("load.zig");
pub const names = @import("names.zig");
pub const report = @import("report.zig");
pub const second = @import("second.zig");
pub const tcb = @import("tcb.zig");
pub const zig = @import("zig.zig");

/// The word the RTOS (`_tx_*` ABI) keeps the running thread's control block in.
pub const symbol = target_model.seam_symbols.tx_thread_current_ptr;

/// The pointer's address, the trace it feeds, and the clock it stamps from.
pub const Tracer = struct {
    address: u32,
    layout: tcb.Layout = tcb.defaults,
    track_threads: bool = true,
    trace: rtos_trace.Trace = .{},
    /// The run's period counter, borrowed so a stamp is read as the store
    /// lands. Null stamps zero, which is every unit test.
    now: ?*const u64 = null,
    core: u1 = 0,
    /// Exception entry and return, when a controller was handed over.
    exceptions: ?isr.Watcher = null,
    /// Instructions seen through `onInstruction`: the load clock when no
    /// `elapsed` is lent.
    steps: u64 = 0,
    /// The run's virtual-instruction count, which also moves through
    /// stretches the idle skip charges without executing (src/chip/core/idle.zig).
    /// Null keeps the load clock on `steps`.
    elapsed: ?*const u64 = null,
    /// `elapsed` when the current chunk began, and instructions hooked since.
    base: u64 = 0,
    offset: u64 = 0,
    /// The load clock lent to the trace: virtual time, per instruction.
    clock: u64 = 0,

    /// One store that touched the pointer's word. Only a full word written
    /// to the word itself names a thread; a narrower store is a partial
    /// update no scheduler makes, and is not taken for a switch.
    pub fn onStore(self: *Tracer, address: u32, width: u8, value: u32) void {
        if (!self.track_threads or address != self.address or width != 4) return;
        self.trace.store(self.core, self.stamp(), value);
    }

    /// Before each instruction: anything entered or returned from since.
    pub fn onInstruction(self: *Tracer) void {
        self.steps += 1;
        self.advanceClock();
        if (self.exceptions) |*watcher| watcher.observe(&self.trace, self.core, self.stamp());
    }

    /// A new chunk shows as `elapsed` moving: what it charged, executed or
    /// skipped, is already in it, so the clock restarts from there.
    fn advanceClock(self: *Tracer) void {
        const now = self.elapsed orelse {
            self.clock = self.steps;
            return;
        };
        if (now.* != self.base) {
            self.base = now.*;
            self.offset = 0;
        }
        self.offset += 1;
        self.clock = @max(self.clock, self.base + self.offset);
    }

    /// The load clock as the run ends: a last stretch the idle skip charged
    /// has no instruction after it to move the clock.
    pub fn loadClock(self: *const Tracer) u64 {
        const fine = self.trace.loadNow(self.stamp());
        const now = self.elapsed orelse return fine;
        return @max(fine, now.*);
    }

    /// The run's clock now, or zero with none borrowed.
    pub fn stamp(self: *const Tracer) u64 {
        return if (self.now) |clock| clock.* else 0;
    }
};

/// Builds an exception-only tracer decoupled from RTOS symbol presence.
pub fn exceptionsOnly(core: u1) Tracer {
    return .{ .address = 0, .track_threads = false, .core = core };
}

/// Where the pointer is, when the flag asked for a trace. An image without
/// RTOS symbols is reported and traced as nothing.
pub fn resolve(image: elf.Image, wanted: ?load.Window) ?Tracer {
    return resolveOn(image, wanted, 0);
}

/// As `resolve`, for the image one core runs; CPU1's miss says whose it is.
/// `wanted` is the load window, null when no flag asked for a trace.
pub fn resolveOn(image: elf.Image, wanted: ?load.Window, core: u1) ?Tracer {
    const window = wanted orelse return null;
    const at = symbols.addressOf(image, symbol) orelse {
        const whose = if (core == 1) "cpu1 image has " else "";
        std.debug.print("--trace-rtos: {s}no symbol named {s}\n", .{ whose, symbol });
        return null;
    };
    var found: Tracer = .{ .address = at, .layout = tcb.fromImage(image), .core = core };
    found.trace.load.from = window.from;
    found.trace.load.to = window.to;
    return found;
}

/// Target memory read through the shared guest handle, for the thread names.
pub const Memory = struct {
    guest: Guest,

    pub fn read(self: Memory, address: u32, into: []u8) bool {
        self.guest.read(address, into) catch return false;
        return true;
    }
};

/// The switches the run made, oldest first, each thread named through
/// `memory` where its control block says. Nothing when no trace was asked
/// for; a header with a count of zero when the RTOS never switched, because
/// that is an answer too.
pub fn print(out: anytype, tracer: ?*const Tracer, memory: anytype) !void {
    const one = tracer orelse return;
    const events = one.trace.list();
    try out.print(
        "  {s}: {s} @0x{X:0>8}, {d} event(s)\n",
        .{
            if (one.core == 1) "rtos cpu1     " else "rtos trace    ",
            symbol,
            one.address,
            events.len + one.trace.dropped,
        },
    );
    for (events) |event| {
        try line(out, event, memory, one.layout.name);
    }
    if (one.trace.dropped > 0) {
        try out.print("                  and {d} more, not kept\n", .{one.trace.dropped});
    }
}

fn line(out: anytype, event: rtos_trace.Event, memory: anytype, name_offset: u32) !void {
    try out.print("                  tick {d} cpu{d} ", .{ event.when, event.core });
    switch (event.kind) {
        .idle => try out.print("idle\n", .{}),
        .enter, .leave => try exceptionLine(out, event),
        .switch_to => {
            try out.print("-> 0x{X:0>8}", .{event.thread});
            var buffer: [names.longest]u8 = undefined;
            if (names.nameAt(memory, event.thread, name_offset, &buffer)) |text| try out.print(" {s}", .{text});
            try out.print("\n", .{});
        },
    }
}

fn exceptionLine(out: anytype, event: rtos_trace.Event) !void {
    const verb = if (event.kind == .enter) "enter" else "leave";
    if (isr.label(event.exception)) |text| return out.print("{s} {s}\n", .{ verb, text });
    if (event.exception >= 16) return out.print("{s} IRQ{d}\n", .{ verb, event.exception - 16 });
    try out.print("{s} exception {d}\n", .{ verb, event.exception });
}

const test_self = @This();

const rtos_hook = test_self;

fn bareImage(buffer: *[@sizeOf(test_ra8_board.image.elf.Header)]u8) !test_ra8_board.image.elf.Image {
    @memset(buffer, 0);
    const head: *align(1) test_ra8_board.image.elf.Header = std.mem.bytesAsValue(
        test_ra8_board.image.elf.Header,
        buffer,
    );
    head.magic = .{ 0x7F, 'E', 'L', 'F' };
    head.class = 1;
    head.data = 1;
    head.e_machine = test_ra8_board.image.elf.em_arm;
    return test_ra8_board.image.elf.Image.init(buffer);
}

test "a full word to the pointer is a switch, anything else is not" {
    var tracer = rtos_hook.Tracer{ .address = 0x2200_1ABC };
    tracer.onStore(0x2200_1ABC, 4, 0x2200_10F0);
    tracer.onStore(0x2200_1ABE, 2, 0x1234);
    tracer.onStore(0x2200_1ABC, 1, 0);
    try std.testing.expectEqual(@as(usize, 1), tracer.trace.list().len);
    try std.testing.expectEqual(@as(u32, 0x2200_10F0), tracer.trace.list()[0].thread);
}

test "each switch is stamped from the run's clock as it lands" {
    var ticks: u64 = 3;
    var tracer = rtos_hook.Tracer{ .address = 0x2200_1ABC, .now = &ticks };
    tracer.onStore(0x2200_1ABC, 4, 0x2200_10F0);
    ticks = 9;
    tracer.onStore(0x2200_1ABC, 4, 0);
    try std.testing.expectEqual(@as(u64, 3), tracer.trace.list()[0].when);
    try std.testing.expectEqual(@as(u64, 9), tracer.trace.list()[1].when);
}

test "no flag traces nothing, and an image without ThreadX traces nothing" {
    var buffer: [@sizeOf(test_ra8_board.image.elf.Header)]u8 = undefined;
    const image = try bareImage(&buffer);
    try std.testing.expect(rtos_hook.resolve(image, null) == null);
    try std.testing.expect(rtos_hook.resolve(image, .{}) == null);
}

test "the report lists the opening switches of threadx_blink in order" {
    // The pointer values threadx_blink.elf writes in its first 3M
    // instructions: the scheduler idles, runs one thread, idles, runs the
    // other, idles.
    var tracer = rtos_hook.Tracer{ .address = 0x2200_1ABC };
    for ([_]u32{ 0, 0x2200_10F0, 0, 0x2200_11A0, 0 }) |value| {
        tracer.onStore(0x2200_1ABC, 4, value);
    }
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try rtos_hook.print(&out.writer, &tracer, rtos_hook.names.none);
    const want =
        \\  rtos trace    : _tx_thread_current_ptr @0x22001ABC, 5 event(s)
        \\                  tick 0 cpu0 idle
        \\                  tick 0 cpu0 -> 0x220010F0
        \\                  tick 0 cpu0 idle
        \\                  tick 0 cpu0 -> 0x220011A0
        \\                  tick 0 cpu0 idle
        \\
    ;
    try std.testing.expectEqualStrings(want, out.written());
}

/// threadx_blink's two TX_THREAD blocks, as far as their name pointers, and
/// the names those point at.
const Blink = struct {
    pub fn read(_: Blink, address: u32, into: []u8) bool {
        const word: ?u32 = switch (address) {
            0x2200_10F0 + 40 => 0x0200_1000,
            0x2200_11A0 + 40 => 0x0200_1008,
            else => null,
        };
        if (word) |value| {
            if (into.len != 4) return false;
            std.mem.writeInt(u32, into[0..4], value, .little);
            return true;
        }
        const text = "blink_a\x00blink_b\x00";
        if (address < 0x0200_1000 or address + into.len > 0x0200_1000 + text.len) return false;
        @memcpy(into, text[address - 0x0200_1000 ..][0..into.len]);
        return true;
    }
};

test "each switch carries the name its control block points at" {
    var tracer = rtos_hook.Tracer{ .address = 0x2200_1ABC };
    for ([_]u32{ 0, 0x2200_10F0, 0, 0x2200_11A0, 0x2200_1234 }) |value| {
        tracer.onStore(0x2200_1ABC, 4, value);
    }
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try rtos_hook.print(&out.writer, &tracer, Blink{});
    const want =
        \\  rtos trace    : _tx_thread_current_ptr @0x22001ABC, 5 event(s)
        \\                  tick 0 cpu0 idle
        \\                  tick 0 cpu0 -> 0x220010F0 blink_a
        \\                  tick 0 cpu0 idle
        \\                  tick 0 cpu0 -> 0x220011A0 blink_b
        \\                  tick 0 cpu0 -> 0x22001234
        \\
    ;
    try std.testing.expectEqualStrings(want, out.written());
}

test "exceptions print between the switches they bracket" {
    // The opening of threadx_blink.elf with --trace-rtos: SysTick, then the
    // PendSV that switches to the first thread.
    var tracer = rtos_hook.Tracer{ .address = 0x2200_1ABC };
    tracer.trace.exception(0, 1, .enter, 15);
    tracer.trace.exception(0, 1, .leave, 15);
    tracer.trace.exception(0, 1, .enter, 14);
    tracer.onStore(0x2200_1ABC, 4, 0x2200_10F0);
    tracer.trace.exception(0, 1, .leave, 14);
    tracer.trace.exception(0, 2, .enter, 16 + 7);
    tracer.trace.exception(0, 2, .leave, 9);
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try rtos_hook.print(&out.writer, &tracer, Blink{});
    const want =
        \\  rtos trace    : _tx_thread_current_ptr @0x22001ABC, 7 event(s)
        \\                  tick 1 cpu0 enter SysTick
        \\                  tick 1 cpu0 leave SysTick
        \\                  tick 1 cpu0 enter PendSV
        \\                  tick 0 cpu0 -> 0x220010F0 blink_a
        \\                  tick 1 cpu0 leave PendSV
        \\                  tick 2 cpu0 enter IRQ7
        \\                  tick 2 cpu0 leave exception 9
        \\
    ;
    try std.testing.expectEqualStrings(want, out.written());
}

test "a CPU1 tracer tags its events and its header cpu1" {
    var tracer = rtos_hook.Tracer{ .address = 0x2200_1ABC, .core = 1 };
    tracer.trace.exception(1, 4, .enter, 14);
    tracer.onStore(0x2200_1ABC, 4, 0x2200_10F0);
    tracer.trace.exception(1, 4, .leave, 14);
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try rtos_hook.print(&out.writer, &tracer, Blink{});
    const want =
        \\  rtos cpu1     : _tx_thread_current_ptr @0x22001ABC, 3 event(s)
        \\                  tick 4 cpu1 enter PendSV
        \\                  tick 0 cpu1 -> 0x220010F0 blink_a
        \\                  tick 4 cpu1 leave PendSV
        \\
    ;
    try std.testing.expectEqualStrings(want, out.written());
}

test "a CPU1 image without ThreadX traces nothing, and no flag traces nothing" {
    var buffer: [@sizeOf(test_ra8_board.image.elf.Header)]u8 = undefined;
    const image = try bareImage(&buffer);
    try std.testing.expect(rtos_hook.resolveOn(image, .{}, 1) == null);
    try std.testing.expect(rtos_hook.resolveOn(image, null, 1) == null);
}

test "no CPU1 prints nothing for CPU1" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var tracers: rtos_hook.second.Tracers = .{};
    try rtos_hook.second.print(
        &out.writer,
        std.testing.io,
        null,
        .{ .trace_rtos = true, .cpu_load = true },
        &tracers,
        null,
    );
    try std.testing.expectEqual(@as(usize, 0), out.written().len);
}

test "no trace asked for prints nothing" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try rtos_hook.print(&out.writer, null, rtos_hook.names.none);
    try std.testing.expectEqual(@as(usize, 0), out.written().len);
}

const test_rtos_hook_2 = test_self;

const test_pointer_2: u32 = 0x2200_1ABC;
const thread_a: u32 = 0x2200_10F0;
const thread_b: u32 = 0x2200_11A0;

fn test_steps_2(tracer: *test_rtos_hook_2.Tracer, count: u32) void {
    for (0..count) |_| {
        tracer.onInstruction();
    }
}

fn ticksOf(load_state: *const test_rtos_hook_2.load.Load, thread: u32) u64 {
    for (load_state.rows(0)) |slot| {
        if (slot.owner.kind == .thread and slot.owner.id == thread) return slot.ticks;
    }
    return 0;
}

test "a chunk cut short by the idle skip charges its full width to the owner" {
    var elapsed: u64 = 0;
    var tracer = test_rtos_hook_2.Tracer{ .address = test_pointer_2, .elapsed = &elapsed };
    tracer.trace.fine = &tracer.clock;
    test_steps_2(&tracer, 10);
    tracer.onStore(test_pointer_2, 4, thread_a);
    test_steps_2(&tracer, 10);
    // The chunk was 100 wide: 20 executed, 80 skipped and charged.
    elapsed = 100;
    test_steps_2(&tracer, 5);
    tracer.onStore(test_pointer_2, 4, thread_b);
    test_steps_2(&tracer, 5);
    elapsed = 150;
    var load_state = tracer.trace.load;
    load_state.finish(tracer.loadClock());
    try std.testing.expectEqual(@as(u64, 150), load_state.total(0));
    try std.testing.expectEqual(@as(u64, 105 - 10), ticksOf(&load_state, thread_a));
    try std.testing.expectEqual(@as(u64, 150 - 105), ticksOf(&load_state, thread_b));
}

test "a chunk that ran to its edge carries on without a gap or a repeat" {
    var elapsed: u64 = 0;
    var tracer = test_rtos_hook_2.Tracer{ .address = test_pointer_2, .elapsed = &elapsed };
    test_steps_2(&tracer, 50);
    try std.testing.expectEqual(@as(u64, 50), tracer.clock);
    elapsed = 50;
    test_steps_2(&tracer, 1);
    try std.testing.expectEqual(@as(u64, 51), tracer.clock);
}

test "the clock never runs backwards when a chunk hooks more than it charged" {
    var elapsed: u64 = 0;
    var tracer = test_rtos_hook_2.Tracer{ .address = test_pointer_2, .elapsed = &elapsed };
    test_steps_2(&tracer, 60);
    elapsed = 50;
    test_steps_2(&tracer, 1);
    try std.testing.expectEqual(@as(u64, 60), tracer.clock);
    test_steps_2(&tracer, 20);
    try std.testing.expectEqual(@as(u64, 71), tracer.clock);
}

test "with no elapsed count the clock is the hooked steps, as before" {
    var tracer = test_rtos_hook_2.Tracer{ .address = test_pointer_2 };
    test_steps_2(&tracer, 7);
    try std.testing.expectEqual(@as(u64, 7), tracer.clock);
    try std.testing.expectEqual(@as(u64, 0), tracer.loadClock());
}

test {
    _ = isr;
    _ = second;
}
