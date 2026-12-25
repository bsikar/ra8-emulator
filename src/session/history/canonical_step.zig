//! Stepi and reverse-stepi on a reverse window (section 4).
//!
//! The canonical stop C_S(k) of core S is the position before S's slot
//! k+1, after everything that sits between S's slot k and it: the other
//! core's turn and the board tick. Window slots are in execution order,
//! so stepping S forward redoes through S's next slot and on up to the
//! stop before the slot after it, and stepping S back undoes through S's
//! latest slot behind the cursor and stops at that slot's pre-state.
//! Between canonical stops the two are exact inverses, whichever core
//! the cursor last crossed.
//!
//! A step that needs a slot outside the window refuses with
//! `OutsideWindow`: the caller rebuilds the window, or past the end runs
//! live. Nothing moves in that case.

const std = @import("std");

const cpu_mod = @import("ra8_chip").core.cpu.cpu;
const engine = @import("window_engine.zig");
const store_mod = @import("ra8_chip").core.cpu.memory.store;
const trail_mod = @import("trail.zig");

const ReverseWindow = engine.ReverseWindow;
const Core = engine.Core;

pub const Error = error{OutsideWindow};

/// What one step crossed besides the stepping core's own slot.
const Landed = struct {
    /// Slots of the other core run on the way.
    other_core_slots: usize = 0,
    /// Slots that touched the board or a part (a tick, an MMIO write).
    complex_slots: usize = 0,
    /// A forward step stopped at the window end before the stop after
    /// its slot: the canonical stop lies past the window.
    at_window_end: bool = false,

    fn cross(self: *Landed, slot: *const engine.Slot, core: Core) void {
        if (slot.core != core) self.other_core_slots += 1;
        if (slot.kind == .complex) self.complex_slots += 1;
    }
};

pub fn retiresOn(slot: *const engine.Slot, core: Core) bool {
    return slot.core == core and slot.retired;
}

/// Stepi(S): lands at the next canonical stop of `core`.
pub fn stepForward(w: *ReverseWindow, core: Core) !Landed {
    var landed: Landed = .{};
    var next = w.cursor();
    while (next < w.count() and !retiresOn(w.slotAt(next), core)) {
        next += 1;
    }
    if (next == w.count()) return Error.OutsideWindow;
    var target = next + 1;
    while (target < w.count() and !retiresOn(w.slotAt(target), core)) {
        target += 1;
    }
    const from = w.cursor();
    try w.walkTo(target);
    for (from..target) |idx| {
        landed.cross(w.slotAt(idx), core);
    }
    landed.at_window_end = w.cursor() == w.count();
    return landed;
}

/// Reverse-stepi(S): lands at the previous canonical stop of `core`.
pub fn stepBack(w: *ReverseWindow, core: Core) !Landed {
    var landed: Landed = .{};
    if (w.cursor() > w.count()) return Error.OutsideWindow;
    var last = w.cursor();
    while (last > 0 and !retiresOn(w.slotAt(last - 1), core)) {
        last -= 1;
    }
    if (last == 0) return Error.OutsideWindow;
    const target = last - 1;
    var idx = w.cursor();
    while (idx > target) {
        idx -= 1;
        landed.cross(w.slotAt(idx), core);
    }
    try w.walkTo(target);
    return landed;
}

const TestPort = struct {
    side: [4]u8 = .{ 0, 0, 0, 0 },
    pos: engine.Position = .{ .branch = 0, .r = 0, .phase = .cpu0, .o = 0, .gap = .retired },
    cpu0: cpu_mod.Cpu = .{ .bus = undefined },
    cpu1: cpu_mod.Cpu = .{ .bus = undefined },

    const vt: engine.Port.VTable = .{
        .position = position,
        .line = lineFn,
        .cpu = cpuFn,
        .step = stepSlot,
        .saveFull = saveWhole,
        .restoreFull = loadWhole,
        .saveSide = saveSide,
        .loadSide = loadSide,
    };

    fn asPort(self: *TestPort) engine.Port {
        return .{ .context = self, .vtable = &vt };
    }

    fn position(ctx: *anyopaque) engine.Position {
        const self: *TestPort = @ptrCast(@alignCast(ctx));
        return self.pos;
    }

    fn lineFn(_: *anyopaque) u32 {
        return 0;
    }

    fn cpuFn(ctx: *anyopaque, core: Core) ?*cpu_mod.Cpu {
        const self: *TestPort = @ptrCast(@alignCast(ctx));
        return switch (core) {
            .cpu0 => &self.cpu0,
            .cpu1 => &self.cpu1,
        };
    }

    fn stepSlot(ctx: *anyopaque, core: Core) anyerror!void {
        const self: *TestPort = @ptrCast(@alignCast(ctx));
        self.pos.r += 1;
        switch (core) {
            .cpu0 => self.cpu0.slots += 1,
            .cpu1 => self.cpu1.slots += 1,
        }
    }

    fn saveWhole(_: *anyopaque, writer: *std.Io.Writer) anyerror!void {
        try writer.writeAll("WHOLE");
    }

    fn loadWhole(_: *anyopaque, _: []const u8) anyerror!void {}

    fn saveSide(ctx: *anyopaque, writer: *std.Io.Writer) anyerror!void {
        const self: *TestPort = @ptrCast(@alignCast(ctx));
        try writer.writeAll(&self.side);
    }

    fn loadSide(ctx: *anyopaque, bytes: []const u8, _: bool) anyerror!void {
        const self: *TestPort = @ptrCast(@alignCast(ctx));
        if (bytes.len >= 4) @memcpy(&self.side, bytes[0..4]);
    }
};

test "retiresOn checks both core identity and retired flag" {
    const slot: engine.Slot = .{
        .pre = .{ .branch = 0, .r = 0, .phase = .cpu0, .o = 0, .gap = .retired },
        .post = .{ .branch = 0, .r = 1, .phase = .cpu0, .o = 0, .gap = .retired },
        .core = .cpu0,
        .kind = .ram_cpu,
        .retired = true,
        .delta = .{},
    };
    try std.testing.expect(retiresOn(&slot, .cpu0));
    try std.testing.expect(!retiresOn(&slot, .cpu1));

    var unretired = slot;
    unretired.retired = false;
    try std.testing.expect(!retiresOn(&unretired, .cpu0));
}

test "stepForward and stepBack reject empty windows and act as exact inverses across cores" {
    const alloc = std.testing.allocator;
    var port_state: TestPort = .{};
    var store: store_mod.Store = .{};
    var slot_clocks: [2]u64 = .{ 0, 0 };
    var rec = trail_mod.Recording.init(alloc, .{ &slot_clocks[0], &slot_clocks[1] }, &store);
    defer rec.deinit();
    var win = ReverseWindow.init(alloc, port_state.asPort(), &rec, &store, 64 * 1024);
    defer win.deinit();

    try std.testing.expectError(Error.OutsideWindow, stepForward(&win, .cpu0));
    try std.testing.expectError(Error.OutsideWindow, stepBack(&win, .cpu0));

    rec.arm();
    try win.plant();
    // Layout: [0: cpu0 retired, 1: cpu1 retired, 2: cpu0 unretired, 3: cpu0 retired]
    try win.extend(.cpu0);
    try win.extend(.cpu1);
    try win.extend(.cpu0);
    try win.extend(.cpu0);
    win.slotAt(2).retired = false;

    // Walk back to start, then stepForward(.cpu0) twice and verify counts + exact inverse stepBack.
    try win.walkTo(0);
    const fwd1 = try stepForward(&win, .cpu0);
    try std.testing.expectEqual(@as(usize, 3), win.cursor());
    try std.testing.expectEqual(@as(usize, 1), fwd1.other_core_slots);
    try std.testing.expect(!fwd1.at_window_end);

    const fwd2 = try stepForward(&win, .cpu0);
    try std.testing.expectEqual(@as(usize, 4), win.cursor());
    try std.testing.expect(fwd2.at_window_end);
    try std.testing.expectError(Error.OutsideWindow, stepForward(&win, .cpu0));

    const back1 = try stepBack(&win, .cpu0);
    try std.testing.expectEqual(@as(usize, 3), win.cursor());
    try std.testing.expectEqual(@as(usize, 0), back1.other_core_slots);

    const back2 = try stepBack(&win, .cpu0);
    try std.testing.expectEqual(@as(usize, 0), win.cursor());
    try std.testing.expectEqual(@as(usize, 1), back2.other_core_slots);
    try std.testing.expectError(Error.OutsideWindow, stepBack(&win, .cpu0));
}
