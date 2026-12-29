//! What `--trace-rtos` and `--cpu-load` print as a run ends (RA8EMU-267).
//!
//! Both read one tracer: the trace it kept, and the load its trace fed as
//! every event went by (src/session/rtos/load.zig). The load table gives each
//! owner its ticks and its share of the core's run in tenths of a percent,
//! split by largest remainder so a core's shares add up to exactly 100.0%.
//!
//! Load is counted in instructions retired on the core, in the
//! timebase's elapsed count, which moves a chunk at a time.
const std = @import("std");

const file_ops = @import("../file_ops.zig");
const isr = @import("isr.zig");
const names = @import("names.zig");
const rtos_file = @import("file.zig");
const rtos_hook = @import("hook.zig");
const rtos_load = @import("load.zig");

pub const limits = struct {
    /// A whole core's run, in the tenths of a percent shares are counted in.
    pub const whole: u64 = 1000;
    /// Rows a table can have: every kept owner, then `other`.
    pub const rows: usize = rtos_load.limits.slots + 1;
};

/// One traced core and the memory its threads' names are read through,
/// as `--report json` takes it (RA8EMU-266).
pub const Side = struct {
    tracer: *const rtos_hook.Tracer,
    memory: rtos_hook.Memory,
};

/// The side for `tracer`, or null when nothing was traced.
pub fn sideOf(tracer: ?*const rtos_hook.Tracer, memory: rtos_hook.Memory) ?Side {
    const one = tracer orelse return null;
    return .{ .tracer = one, .memory = memory };
}

/// The trace when `--trace-rtos` asked, then the load when `--cpu-load` did.
/// Under `--report json` the load is in the document, so its table is not
/// printed again.
pub fn all(
    out: anytype,
    io: std.Io,
    writer: ?file_ops.Writer,
    options: anytype,
    tracer: ?*const rtos_hook.Tracer,
    memory: anytype,
) !void {
    if (options.trace_rtos) try rtos_hook.print(out, tracer, memory);
    if (options.cpu_load and !asJson(options)) try load(out, tracer, memory);
    const one = tracer orelse return;
    if (outPath(options)) |path| {
        const w = writer orelse return error.NoFileOps;
        try rtos_file.save(io, w, path, one.core, &one.trace);
    }
}

/// `--trace-rtos-out`, when the options carry it and it was given.
fn outPath(options: anytype) ?[]const u8 {
    if (!@hasField(Fields(@TypeOf(options)), "trace_rtos_out")) return null;
    return options.trace_rtos_out;
}

/// `--report json`, when the options carry it.
fn asJson(options: anytype) bool {
    if (!@hasField(Fields(@TypeOf(options)), "report_json")) return false;
    return options.report_json;
}

fn Fields(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .pointer => |pointer| pointer.child,
        else => T,
    };
}

/// One core's load as the run ends: its owners, `other`, and each one's
/// share in tenths of a percent (`shares[len]` is `other`'s).
pub const Table = struct {
    core: u1,
    total: u64,
    other: u64,
    slots: [rtos_load.limits.slots]rtos_load.Slot = undefined,
    len: usize = 0,
    shares: [limits.rows]u64 = @splat(0),

    pub fn rows(self: *const Table) []const rtos_load.Slot {
        return self.slots[0..self.len];
    }
};

/// The tracer's core, charged up to its clock now.
pub fn table(one: *const rtos_hook.Tracer) Table {
    var copy = one.trace.load;
    copy.finish(one.loadClock());
    const slots = copy.rows(one.core);
    var made = Table{
        .core = one.core,
        .total = copy.total(one.core),
        .other = copy.cores[one.core].other,
        .len = slots.len,
    };
    @memcpy(made.slots[0..slots.len], slots);
    if (made.total == 0) return made;
    var ticks: [limits.rows]u64 = undefined;
    for (slots, 0..) |slot, index| {
        ticks[index] = slot.ticks;
    }
    ticks[slots.len] = made.other;
    split(ticks[0 .. slots.len + 1], made.total, &made.shares);
    return made;
}

/// What an owner is called: a thread's name from its control block, an
/// exception's label or IRQ number, or null for idle, `before` and a
/// thread whose name cannot be read.
pub fn ownerName(who: rtos_load.Owner, memory: anytype, buffer: *[names.longest]u8) ?[]const u8 {
    switch (who.kind) {
        .before, .idle => return null,
        .thread => return names.name(memory, who.id, buffer),
        .exception => {
            const number: u16 = @intCast(who.id);
            if (isr.label(number)) |text| return text;
            if (number < 16) return null;
            return std.fmt.bufPrint(buffer, "IRQ{d}", .{number - 16}) catch null;
        },
    }
}

/// One core's load table: the tracer's core, charged up to its clock now.
pub fn load(out: anytype, tracer: ?*const rtos_hook.Tracer, memory: anytype) !void {
    const one = tracer orelse return;
    const made = table(one);
    try out.print("  cpu load cpu{d} : {d} instruction(s)\n", .{ made.core, made.total });
    if (made.total == 0) return;
    for (made.rows(), 0..) |slot, index| {
        try share(out, made.shares[index], slot.ticks);
        try owner(out, slot.owner, memory, one.layout.name);
    }
    if (made.other > 0) {
        try share(out, made.shares[made.len], made.other);
        try out.print("other\n", .{});
    }
}

/// Shares of `total` in tenths of a percent, floored, with what flooring
/// lost handed one tenth at a time to the largest remainders, so they add
/// up to exactly `limits.whole`. `ticks` must add up to `total`.
pub fn split(ticks: []const u64, total: u64, into: []u64) void {
    var left: [limits.rows]u64 = undefined;
    var given: u64 = 0;
    for (ticks, 0..) |count, index| {
        const scaled = @as(u128, count) * limits.whole;
        into[index] = @intCast(scaled / total);
        left[index] = @intCast(scaled % total);
        given += into[index];
    }
    while (given < limits.whole) : (given += 1) {
        var best: usize = 0;
        for (ticks, 0..) |_, index| {
            if (left[index] > left[best]) best = index;
        }
        if (left[best] == 0) return;
        into[best] += 1;
        left[best] = 0;
    }
}

fn share(out: anytype, tenths: u64, ticks: u64) !void {
    try out.print("                  {d: >3}.{d}% {d: >10}  ", .{ tenths / 10, tenths % 10, ticks });
}

fn owner(out: anytype, who: rtos_load.Owner, memory: anytype, name_offset: u32) !void {
    switch (who.kind) {
        .before => try out.print("before the first switch\n", .{}),
        .idle => try out.print("idle\n", .{}),
        .thread => {
            try out.print("0x{X:0>8}", .{who.id});
            var buffer: [names.longest]u8 = undefined;
            if (names.nameAt(memory, who.id, name_offset, &buffer)) |text| try out.print(" {s}", .{text});
            try out.print("\n", .{});
        },
        .exception => {
            const number: u16 = @intCast(who.id);
            if (isr.label(number)) |text| return out.print("{s}\n", .{text});
            if (number >= 16) return out.print("IRQ{d}\n", .{number - 16});
            try out.print("exception {d}\n", .{number});
        },
    }
}

const test_report = rtos_hook.report;

const blink_a: u32 = 0x2200_10F0;
const blink_b: u32 = 0x2200_11A0;

/// Control blocks naming blink_a and blink_b, as threadx_blink lays them out.
const Blink = struct {
    pub fn read(_: Blink, address: u32, into: []u8) bool {
        const word: ?u32 = switch (address) {
            blink_a + 40 => 0x0200_1000,
            blink_b + 40 => 0x0200_1008,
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

const Flags = struct { trace_rtos: bool = false, cpu_load: bool = false };

fn test_run(clock: *u64) rtos_hook.Tracer {
    var tracer = rtos_hook.Tracer{ .address = 0x2200_1ABC, .now = clock };
    clock.* = 10;
    tracer.onStore(0x2200_1ABC, 4, blink_a);
    clock.* = 40;
    tracer.trace.exception(0, clock.*, .enter, 15);
    clock.* = 50;
    tracer.trace.exception(0, clock.*, .leave, 15);
    clock.* = 100;
    tracer.onStore(0x2200_1ABC, 4, blink_b);
    clock.* = 200;
    return tracer;
}

test "shares add up to exactly 100.0% by largest remainder" {
    var into: [3]u64 = undefined;
    test_report.split(&.{ 1, 1, 1 }, 3, &into);
    try std.testing.expectEqualSlices(u64, &.{ 334, 333, 333 }, &into);
    test_report.split(&.{ 2, 1, 0 }, 3, &into);
    try std.testing.expectEqualSlices(u64, &.{ 667, 333, 0 }, &into);
}

test "the load table charges a known run to its owners" {
    var clock: u64 = 0;
    const tracer = test_run(&clock);
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try test_report.all(&out.writer, std.testing.io, null, Flags{ .cpu_load = true }, &tracer, Blink{});
    const want =
        \\  cpu load cpu0 : 200 instruction(s)
        \\                    5.0%         10  before the first switch
        \\                   40.0%         80  0x220010F0 blink_a
        \\                    5.0%         10  SysTick
        \\                   50.0%        100  0x220011A0 blink_b
        \\
    ;
    try std.testing.expectEqualStrings(want, out.written());
}

test "neither flag prints nothing, and --trace-rtos alone prints no load" {
    var clock: u64 = 0;
    const tracer = test_run(&clock);
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try test_report.all(&out.writer, std.testing.io, null, Flags{}, &tracer, Blink{});
    try std.testing.expectEqual(@as(usize, 0), out.written().len);
    try test_report.all(&out.writer, std.testing.io, null, Flags{ .trace_rtos = true }, &tracer, Blink{});
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "cpu load") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "rtos trace") != null);
}

test "an attached tracer charges load in the instructions its hook saw" {
    var tracer = rtos_hook.Tracer{ .address = 0x2200_1ABC };
    tracer.trace.fine = &tracer.steps;
    for (0..30) |_| {
        tracer.onInstruction();
    }
    tracer.onStore(0x2200_1ABC, 4, blink_a);
    for (0..70) |_| {
        tracer.onInstruction();
    }
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try test_report.load(&out.writer, &tracer, Blink{});
    const want =
        \\  cpu load cpu0 : 100 instruction(s)
        \\                   30.0%         30  before the first switch
        \\                   70.0%         70  0x220010F0 blink_a
        \\
    ;
    try std.testing.expectEqualStrings(want, out.written());
}
