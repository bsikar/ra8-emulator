//! A core's breakpoints read back through the session (RA8EMU-765), for the
//! disassembly and source gutters. Each core keeps its own table, so the list
//! is per core and in the order the breaks were set.
const std = @import("std");

const api = @import("../api.zig");
const ra8_chip = @import("ra8_chip");
const test_session = @import("../zig/session.zig");
const test_stop_machine = @import("../stop_machine.zig");

/// One break as a gutter shows it.
pub const Entry = struct {
    address: u32,
    enabled: bool,
};

/// Fills `into` with `core`'s breaks in the order they were set and returns
/// the filled part. A table longer than `into` is cut at `into.len`.
pub fn list(session: *api.Session, core: api.Core, into: []Entry) anyerror![]Entry {
    const machine = try session.machine(core);
    const slots = machine.breaks.entries();
    const count = @min(slots.len, into.len);
    for (slots[0..count], into[0..count]) |slot, *entry| {
        entry.* = .{ .address = slot.point.address, .enabled = slot.enabled };
    }
    return into[0..count];
}

/// The addresses of `core`'s enabled breaks, in the order they were set: the
/// `breaks` slice the disassembly pane's draw takes.
pub fn addresses(session: *api.Session, core: api.Core, into: []u32) anyerror![]u32 {
    const machine = try session.machine(core);
    var count: usize = 0;
    for (machine.breaks.entries()) |slot| {
        if (!slot.enabled) continue;
        if (count == into.len) break;
        into[count] = slot.point.address;
        count += 1;
    }
    return into[0..count];
}

const test_self = @This();

const bus = ra8_chip.core.cpu.bus;
const Cpu = ra8_chip.core.cpu.cpu.Cpu;
const sb = test_self;
const Machine = test_stop_machine.Machine;
const zig_session = test_session;

/// A RAM image with a vector table and a few Thumb nops.
const Ram = struct {
    bytes: [256]u8 = @splat(0),

    fn init() Ram {
        var memory: Ram = .{};
        const code = [_]u8{ 0x40, 0, 0, 0, 0x09, 0, 0, 0, 0x00, 0xBF, 0x00, 0xBF, 0x00, 0xBF };
        @memcpy(memory.bytes[0..code.len], &code);
        return memory;
    }

    fn view(self: *Ram) bus.Bus {
        return .{ .ctx = self, .vtable = &.{ .read = read, .write = write } };
    }

    fn read(ctx: *anyopaque, address: u32, into: []u8) bus.Error!void {
        const self: *Ram = @ptrCast(@alignCast(ctx));
        if (address + into.len > self.bytes.len) return error.Unmapped;
        @memcpy(into, self.bytes[address..][0..into.len]);
    }

    fn write(ctx: *anyopaque, address: u32, bytes: []const u8) bus.Error!void {
        const self: *Ram = @ptrCast(@alignCast(ctx));
        if (address + bytes.len > self.bytes.len) return error.Unmapped;
        @memcpy(self.bytes[address..][0..bytes.len], bytes);
    }
};

const Pair = struct {
    memory: [2]Ram = .{ Ram.init(), Ram.init() },
    cpus: [2]Cpu = undefined,
    machines: [2]Machine = .{ .{}, .{} },
    session: api.Session = undefined,

    fn open(self: *Pair) !void {
        for (&self.cpus, &self.memory) |*cpu, *memory| {
            cpu.* = .{ .bus = memory.view() };
            try cpu.reset(0);
        }
        var live: zig_session.ZigSession = .{
            .core = .{ .cpu = &self.cpus[0] },
            .machine = &self.machines[0],
            .budget = 10,
        };
        live.other = .{ .core = .{ .cpu = &self.cpus[1] }, .machine = &self.machines[1], .budget = 10, .index = 1 };
        self.session = .{ .live = live };
    }
};

test "each core's breaks come back apart, in the order they were set" {
    var pair: Pair = .{};
    try pair.open();
    const session = &pair.session;
    _ = try session.setBreakpoint(.cpu0, .{ .address = 0x0C });
    _ = try session.setBreakpoint(.cpu1, .{ .address = 0x0A });
    _ = try session.setBreakpoint(.cpu0, .{ .address = 0x08 });
    _ = try session.setBreakpoint(.cpu1, .{ .address = 0x0C });
    _ = try session.setBreakpoint(.cpu0, .{ .address = 0x0A });

    var into: [8]sb.Entry = undefined;
    const cpu0 = try sb.list(session, .cpu0, &into);
    try std.testing.expectEqual(@as(usize, 3), cpu0.len);
    try std.testing.expectEqual(@as(u32, 0x0C), cpu0[0].address);
    try std.testing.expectEqual(@as(u32, 0x08), cpu0[1].address);
    try std.testing.expectEqual(@as(u32, 0x0A), cpu0[2].address);
    for (cpu0) |entry| {
        try std.testing.expect(entry.enabled);
    }

    const cpu1 = try sb.list(session, .cpu1, &into);
    try std.testing.expectEqual(@as(usize, 2), cpu1.len);
    try std.testing.expectEqual(@as(u32, 0x0A), cpu1[0].address);
    try std.testing.expectEqual(@as(u32, 0x0C), cpu1[1].address);
}

test "a cleared break leaves the list and the order of the rest holds" {
    var pair: Pair = .{};
    try pair.open();
    const session = &pair.session;
    _ = try session.setBreakpoint(.cpu1, .{ .address = 0x08 });
    const middle = try session.setBreakpoint(.cpu1, .{ .address = 0x0A });
    _ = try session.setBreakpoint(.cpu1, .{ .address = 0x0C });
    try session.clearBreakpoint(.cpu1, middle);

    var into: [8]sb.Entry = undefined;
    const cpu1 = try sb.list(session, .cpu1, &into);
    try std.testing.expectEqual(@as(usize, 2), cpu1.len);
    try std.testing.expectEqual(@as(u32, 0x08), cpu1[0].address);
    try std.testing.expectEqual(@as(u32, 0x0C), cpu1[1].address);
    try std.testing.expectEqual(@as(usize, 0), (try sb.list(session, .cpu0, &into)).len);
}

test "the gutter addresses skip disabled breaks and fit the pane's breaks slice" {
    var pair: Pair = .{};
    try pair.open();
    const session = &pair.session;
    _ = try session.setBreakpoint(.cpu0, .{ .address = 0x08 });
    const off = try session.setBreakpoint(.cpu0, .{ .address = 0x0A });
    _ = try session.setBreakpoint(.cpu0, .{ .address = 0x0C });
    const machine = try session.machine(.cpu0);
    try machine.breaks.setEnabled(off, false);

    var entries: [8]sb.Entry = undefined;
    const listed = try sb.list(session, .cpu0, &entries);
    try std.testing.expect(!listed[1].enabled);

    var into: [8]u32 = undefined;
    const breaks: []const u32 = try sb.addresses(session, .cpu0, &into);
    try std.testing.expectEqualSlices(u32, &.{ 0x08, 0x0C }, breaks);

    var short: [1]u32 = undefined;
    try std.testing.expectEqualSlices(u32, &.{0x08}, try sb.addresses(session, .cpu0, &short));
}
