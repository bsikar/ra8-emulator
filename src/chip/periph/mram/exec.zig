//! Command execution, transactional OTP/ARC commit, and error latching for
//! the extra-MRAM controller (`mram.zig`).
const arc = @import("arc.zig");
const otp = @import("otp.zig");
const persist = @import("persist.zig");
const regs = @import("regs.zig");

const field = regs.field;
const window = otp.window;

pub fn run(unit: anytype) void {
    if (!unit.entry.in_pe_mode) {
        unit.outside_mode +%= 1;
        return;
    }
    if (unit.stream.kind == .forced_stop) {
        clearLock(unit);
        return;
    }
    if (unit.stream.kind == .status_clear) {
        if (unit.entry.paused) {
            unit.paused_kicks +%= 1;
            return;
        }
        clearLock(unit);
        return;
    }
    runGuarded(unit);
}

pub fn clearLock(unit: anytype) void {
    unit.locked = false;
    unit.errors = 0;
    unit.access = 0;
    unit.cnt_data = .{ 0, 0 };
    unit.last_cmd_read_oembl = false;
}

fn runGuarded(unit: anytype) void {
    if (unit.locked) {
        unit.locked_out +%= 1;
        unit.errors |= field.ilglerr;
        return;
    }
    if (unit.entry.paused) {
        unit.paused_kicks +%= 1;
        return;
    }
    if (!unit.stream.complete()) {
        unit.malformed +%= 1;
        return;
    }
    switch (unit.stream.kind) {
        .increment_counter => runArcIncrement(unit),
        .read_counter => runArcRead(unit),
        .program, .config_set => runProgram(unit),
        .status_clear, .forced_stop => unreachable,
    }
}

fn runProgram(unit: anytype) void {
    unit.cnt_data = .{ 0, 0 };
    unit.last_cmd_read_oembl = false;
    const payload = unit.stream.bytes();
    const target = window.canonical(unit.msaddr);
    if (!window.holds(target, payload.len)) return reject(unit);
    if (unit.otp.rewrites(target, payload)) return rejectProgram(unit);
    commitProgram(unit, target, payload);
}

fn commitProgram(unit: anytype, target: u32, payload: []const u8) void {
    if (unit.memory) |memory| {
        var probe: [window.program_bytes]u8 = undefined;
        memory.read(target, probe[0..payload.len]) catch return faultProgram(unit);
    }
    var prev_val: [window.program_bytes]u8 = undefined;
    var prev_set: [window.program_bytes]bool = undefined;
    for (0..payload.len) |i| {
        const at = target + @as(u32, @intCast(i));
        prev_set[i] = unit.otp.written.contains(at);
        prev_val[i] = unit.otp.byte(at);
    }
    unit.otp.program(target, payload) catch {
        restoreOtp(unit, target, payload.len, &prev_set, &prev_val);
        return faultProgram(unit);
    };
    flushBacking(unit, &unit.otp, unit.counters) catch {
        restoreOtp(unit, target, payload.len, &prev_set, &prev_val);
        return faultProgram(unit);
    };
    if (unit.memory) |memory| {
        memory.write(target, payload) catch {
            restoreOtp(unit, target, payload.len, &prev_set, &prev_val);
            return faultProgram(unit);
        };
    }
    switch (unit.stream.kind) {
        .program => unit.programs +%= 1,
        .config_set => unit.config_sets +%= 1,
        else => {},
    }
}

fn restoreOtp(unit: anytype, target: u32, len: usize, had: *const [16]bool, vals: *const [16]u8) void {
    for (0..len) |i| {
        const at = target + @as(u32, @intCast(i));
        if (had[i]) {
            if (unit.otp.written.getPtr(at)) |slot| {
                slot.* = vals[i];
            }
        } else {
            _ = unit.otp.written.remove(at);
        }
    }
}

fn runArcIncrement(unit: anytype) void {
    unit.cnt_data = .{ 0, 0 };
    const arcls = unit.otp.readHalfword(arc.arcls_addr);
    const arccs = unit.otp.readHalfword(arc.arccs_addr);
    var next = unit.counters;
    const outcome = next.increment(unit.cntsel, arcls, arccs, unit.last_cmd_read_oembl);
    unit.last_cmd_read_oembl = false;
    if (outcome == .illegal) return rejectArc(unit);
    if (outcome == .incremented) {
        flushBacking(unit, &unit.otp, next) catch return faultProgram(unit);
        if (unit.memory) |memory| {
            next.syncToGuest(memory) catch return faultProgram(unit);
        }
        unit.counters = next;
    }
    unit.arc_increments +%= 1;
}

fn runArcRead(unit: anytype) void {
    const arccs = unit.otp.readHalfword(arc.arccs_addr);
    const slice = unit.counters.readSlice(unit.cntsel, arccs) orelse {
        unit.cnt_data = .{ 0, 0 };
        unit.last_cmd_read_oembl = false;
        return rejectArc(unit);
    };
    unit.cnt_data = .{ @truncate(slice), @truncate(slice >> 32) };
    unit.last_cmd_read_oembl = unit.cntsel == arc.sel_oembl;
    unit.arc_reads +%= 1;
}

fn flushBacking(unit: anytype, cells_ref: *const otp.Cells, counters: arc.Counters) anyerror!void {
    const backing = unit.backing orelse return;
    const encoded = try persist.encode(cells_ref.written.allocator, cells_ref, counters);
    defer cells_ref.written.allocator.free(encoded);
    try backing.commit(encoded);
}

fn reject(unit: anytype) void {
    unit.errors |= field.ilgcomerr | field.ilglerr;
    unit.access |= field.cmdlk | field.mreae;
    unit.locked = true;
    unit.illegal +%= 1;
}

fn rejectArc(unit: anytype) void {
    unit.errors |= field.ilgcomerr | field.ilglerr;
    unit.access |= field.cmdlk;
    unit.locked = true;
    unit.illegal +%= 1;
}

fn rejectProgram(unit: anytype) void {
    unit.errors |= field.prgerr;
    unit.access |= field.cmdlk;
    unit.locked = true;
    unit.rewrites +%= 1;
}

fn faultProgram(unit: anytype) void {
    unit.errors |= field.prgerr;
    unit.access |= field.cmdlk;
    unit.locked = true;
    unit.faulted +%= 1;
}

test "mram exec run gates PE mode, forced_stop, status_clear, and clearLock" {
    var u: FakeExecUnit = .{ .locked = true, .errors = field.ilglerr, .access = 0xAA, .cnt_data = .{ 1, 2 }, .last_cmd_read_oembl = true };
    run(&u);
    try std.testing.expectEqual(@as(u32, 1), u.outside_mode);
    try std.testing.expect(u.locked);
    u.entry.in_pe_mode = true;
    u.entry.paused = true;
    u.stream.kind = .status_clear;
    run(&u);
    try std.testing.expectEqual(@as(u32, 1), u.paused_kicks);
    try std.testing.expect(u.locked);
    u.stream.kind = .forced_stop;
    run(&u);
    try std.testing.expect(!u.locked);
    try std.testing.expectEqual(@as(u32, 0), u.errors);
    try std.testing.expectEqual(@as(u32, 0), u.access);
    try std.testing.expectEqual([2]u32{ 0, 0 }, u.cnt_data);
    try std.testing.expect(!u.last_cmd_read_oembl);
}

test "mram exec runGuarded counts locked, paused, and malformed commands" {
    var u: FakeExecUnit = .{ .entry = .{ .in_pe_mode = true }, .locked = true };
    u.stream.kind = .program;
    run(&u);
    try std.testing.expectEqual(@as(u32, 1), u.locked_out);
    try std.testing.expectEqual(field.ilglerr, u.errors);
    clearLock(&u);
    u.entry.paused = true;
    run(&u);
    try std.testing.expectEqual(@as(u32, 1), u.paused_kicks);
    u.entry.paused = false;
    u.stream.is_complete = false;
    run(&u);
    try std.testing.expectEqual(@as(u32, 1), u.malformed);
    u.locked = true;
    u.stream.kind = .status_clear;
    run(&u);
    try std.testing.expect(!u.locked);
}

const std = @import("std");

const FakeExecUnit = struct {
    entry: struct { in_pe_mode: bool = false, paused: bool = false } = .{},
    stream: struct {
        kind: enum { forced_stop, status_clear, increment_counter, read_counter, program, config_set } = .program,
        is_complete: bool = true,
        pub fn complete(self: @This()) bool {
            return self.is_complete;
        }
        pub fn bytes(_: @This()) []const u8 {
            return &.{};
        }
    } = .{},
    locked: bool = false,
    errors: u32 = 0,
    access: u32 = 0,
    cnt_data: [2]u32 = .{ 0, 0 },
    last_cmd_read_oembl: bool = false,
    outside_mode: u32 = 0,
    paused_kicks: u32 = 0,
    locked_out: u32 = 0,
    malformed: u32 = 0,
    msaddr: u32 = 0,
    cntsel: u8 = 0,
    otp: otp.Cells = undefined,
    counters: arc.Counters = .{},
    memory: ?TestGuest = null,
    backing: ?persist.Backing = null,
    programs: u32 = 0,
    config_sets: u32 = 0,
    arc_increments: u32 = 0,
    arc_reads: u32 = 0,
    illegal: u32 = 0,
    rewrites: u32 = 0,
    faulted: u32 = 0,
};

const TestGuest = @import("../../core/cpu/memory/guest/guest.zig").Guest;
