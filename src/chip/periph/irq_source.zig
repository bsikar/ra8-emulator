//! Vendor-neutral external interrupt source contract between peripheral blocks
//! and a core's NVIC pending registers.
//!
//! Decouples core interrupt delivery from any specific routing table (such as
//! `IELSR0..95`): an implementation maps its own peripheral event or fixed line
//! numbers onto external interrupt lines `0..irq_lines - 1`, drives NVIC_ISPR
//! through `Sink`, re-pends level-asserted lines at chunk boundaries, and drops
//! latched status on reset.
const std = @import("std");

const memmap = @import("../core/memmap.zig");
const scs_mod = @import("../core/machine/scs.zig");

const chip_root = @import("../root.zig");

pub const SinkError = error{Unmapped};

/// Type-erased word reader/writer over a guest core's NVIC pending registers.
pub const Sink = struct {
    ctx: *anyopaque,
    readWordFn: *const fn (ctx: *anyopaque, address: u32) SinkError!u32,
    writeWordFn: *const fn (ctx: *anyopaque, address: u32, value: u32) SinkError!void,

    pub fn of(core_ptr: anytype) Sink {
        const Ptr = @TypeOf(core_ptr);
        const Adapter = struct {
            fn read(ctx: *anyopaque, address: u32) SinkError!u32 {
                const target: Ptr = @ptrCast(@alignCast(ctx));
                return target.readWord(address) catch return SinkError.Unmapped;
            }

            fn write(ctx: *anyopaque, address: u32, value: u32) SinkError!void {
                const target: Ptr = @ptrCast(@alignCast(ctx));
                target.writeWord(address, value) catch return SinkError.Unmapped;
            }
        };
        return .{
            .ctx = @ptrCast(@constCast(core_ptr)),
            .readWordFn = Adapter.read,
            .writeWordFn = Adapter.write,
        };
    }

    pub fn isPending(self: Sink, line: u16, irq_lines: u16) SinkError!bool {
        if (line >= @min(irq_lines, scs_mod.max_irq_lines)) return false;
        const word = try self.readWordFn(self.ctx, pendingWord(line));
        return word & pendingBit(line) != 0;
    }

    pub fn pend(self: Sink, line: u16, irq_lines: u16) SinkError!bool {
        if (line >= @min(irq_lines, scs_mod.max_irq_lines)) return false;
        const address = pendingWord(line);
        const current = try self.readWordFn(self.ctx, address);
        try self.writeWordFn(self.ctx, address, current | pendingBit(line));
        return true;
    }

    pub fn clearPending(self: Sink, line: u16, irq_lines: u16) SinkError!void {
        if (line >= @min(irq_lines, scs_mod.max_irq_lines)) return;
        const address = pendingWord(line);
        const current = try self.readWordFn(self.ctx, address);
        try self.writeWordFn(self.ctx, address, current & ~pendingBit(line));
    }
};

fn pendingWord(line: u16) u32 {
    return memmap.nvic.ispr + 4 * (@as(u32, line) / 32);
}

fn pendingBit(line: u16) u32 {
    return @as(u32, 1) << @intCast(line % 32);
}

/// Pluggable external interrupt controller / router interface.
pub const IrqSource = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        raise: *const fn (ctx: *anyopaque, sink: Sink, irq_lines: u16, source_id: u16) SinkError!void,
        repend: *const fn (ctx: *anyopaque, sink: Sink, irq_lines: u16) SinkError!void,
        asserted: *const fn (ctx: *anyopaque, line: u16) bool,
        acknowledge: *const fn (ctx: *anyopaque, line: u16) void,
        clearLatches: *const fn (ctx: *anyopaque) void,
    };

    pub fn raise(self: IrqSource, core_ptr: anytype, irq_lines: u16, source_id: u16) SinkError!void {
        return self.vtable.raise(self.ctx, Sink.of(core_ptr), irq_lines, source_id);
    }

    pub fn repend(self: IrqSource, core_ptr: anytype, irq_lines: u16) SinkError!void {
        return self.vtable.repend(self.ctx, Sink.of(core_ptr), irq_lines);
    }

    pub fn asserted(self: IrqSource, line: u16) bool {
        return self.vtable.asserted(self.ctx, line);
    }

    pub fn acknowledge(self: IrqSource, line: u16) void {
        self.vtable.acknowledge(self.ctx, line);
    }

    pub fn clearLatches(self: IrqSource) void {
        self.vtable.clearLatches(self.ctx);
    }
};

/// Direct external interrupt line bank (0..479) for machines with fixed vector
/// wiring or level/pulse peripheral interrupt lines rather than an event-link table.
pub const DirectLines = struct {
    /// Bitmap of lines whose peripheral output is level-asserted until acknowledged.
    level_mask: [scs_mod.max_irq_words]u32 = @splat(0),
    /// Currently asserted level lines.
    latched: [scs_mod.max_irq_words]u32 = @splat(0),
    raised: u64 = 0,
    dropped: u64 = 0,
    pends: u64 = 0,
    repends: u64 = 0,

    pub fn setLevelTriggered(self: *DirectLines, line: u16, level: bool) void {
        if (line >= scs_mod.max_irq_lines) return;
        const word = line / 32;
        const bit = pendingBit(line);
        if (level) {
            self.level_mask[word] |= bit;
        } else {
            self.level_mask[word] &= ~bit;
            self.latched[word] &= ~bit;
        }
    }

    pub fn irqSource(self: *DirectLines) IrqSource {
        return .{
            .ctx = self,
            .vtable = &.{
                .raise = raiseThunk,
                .repend = rependThunk,
                .asserted = assertedThunk,
                .acknowledge = acknowledgeThunk,
                .clearLatches = clearLatchesThunk,
            },
        };
    }

    fn raiseThunk(ctx: *anyopaque, sink: Sink, irq_lines: u16, line: u16) SinkError!void {
        const self: *DirectLines = @ptrCast(@alignCast(ctx));
        const limit = @min(irq_lines, scs_mod.max_irq_lines);
        if (line >= limit) {
            self.dropped += 1;
            return;
        }
        self.raised += 1;
        const word = line / 32;
        const bit = pendingBit(line);
        const is_level = self.level_mask[word] & bit != 0;
        if (is_level and self.latched[word] & bit != 0) return;
        const pended = try sink.pend(line, limit);
        if (is_level) self.latched[word] |= bit;
        if (pended) self.pends += 1;
    }

    fn rependThunk(ctx: *anyopaque, sink: Sink, irq_lines: u16) SinkError!void {
        const self: *DirectLines = @ptrCast(@alignCast(ctx));
        const words = scs_mod.irqWordsOf(irq_lines);
        var word: u16 = 0;
        while (word < words) : (word += 1) {
            const active = self.latched[word] & scs_mod.wordIrqMaskOf(irq_lines, word);
            if (active != 0) try self.rependWord(sink, word, active, irq_lines);
        }
    }

    fn rependWord(self: *DirectLines, sink: Sink, word: u16, active: u32, irq_lines: u16) SinkError!void {
        var remaining = active;
        while (remaining != 0) {
            const bit: u5 = @intCast(@ctz(remaining));
            remaining &= remaining - 1;
            const line = word * 32 + bit;
            if (!(try sink.isPending(line, irq_lines))) {
                if (try sink.pend(line, irq_lines)) self.repends += 1;
            }
        }
    }

    fn assertedThunk(ctx: *anyopaque, line: u16) bool {
        const self: *const DirectLines = @ptrCast(@alignCast(ctx));
        if (line >= scs_mod.max_irq_lines) return false;
        return self.latched[line / 32] & pendingBit(line) != 0;
    }

    fn acknowledgeThunk(ctx: *anyopaque, line: u16) void {
        const self: *DirectLines = @ptrCast(@alignCast(ctx));
        if (line >= scs_mod.max_irq_lines) return;
        self.latched[line / 32] &= ~pendingBit(line);
    }

    fn clearLatchesThunk(ctx: *anyopaque) void {
        const self: *DirectLines = @ptrCast(@alignCast(ctx));
        self.latched = @splat(0);
    }
};

const irq_source = @This();

const test_memmap = chip_root.core.memmap;

const FakeNvic = struct {
    ispr: [16]u32 = @splat(0),

    pub fn readWord(self: *const FakeNvic, address: u32) !u32 {
        const idx = (address - test_memmap.nvic.ispr) / 4;
        return self.ispr[idx];
    }

    pub fn writeWord(self: *FakeNvic, address: u32, value: u32) !void {
        const idx = (address - test_memmap.nvic.ispr) / 4;
        self.ispr[idx] = value;
    }
};

test "DirectLines pends valid lines, drops out-of-range lines, and re-pends level sources" {
    var fake: FakeNvic = .{};
    var lines: irq_source.DirectLines = .{};
    lines.setLevelTriggered(36, true);
    const src = lines.irqSource();

    // Line 37 is outside a 37-line NVIC (0..36) and is dropped.
    try src.raise(&fake, 37, 37);
    try std.testing.expectEqual(@as(u64, 1), lines.dropped);
    try std.testing.expectEqual(@as(u32, 0), fake.ispr[1]);

    // Line 36 pends bit 4 of ISPR[1] and stays level-asserted until acknowledged.
    try src.raise(&fake, 37, 36);
    try std.testing.expect(src.asserted(36));
    try std.testing.expectEqual(@as(u32, 1 << 4), fake.ispr[1]);

    // Simulate NVIC entry clearing ISPR without acknowledging the peripheral latch.
    fake.ispr[1] = 0;
    try src.repend(&fake, 37);
    try std.testing.expectEqual(@as(u32, 1 << 4), fake.ispr[1]);
    try std.testing.expectEqual(@as(u64, 1), lines.repends);

    // Acknowledging clears the level latch so subsequent repend leaves ISPR clear.
    src.acknowledge(36);
    try std.testing.expect(!src.asserted(36));
    fake.ispr[1] = 0;
    try src.repend(&fake, 37);
    try std.testing.expectEqual(@as(u32, 0), fake.ispr[1]);

    // Reset clears any remaining latched lines.
    try src.raise(&fake, 37, 36);
    src.clearLatches();
    try std.testing.expect(!src.asserted(36));
}

test "irq_source DirectLines edge-triggered lines do not latch and allow repeated raises" {
    var fake: FakeNvic = .{};
    var lines: irq_source.DirectLines = .{};
    const src = lines.irqSource();

    try src.raise(&fake, 64, 5);
    try std.testing.expect(!src.asserted(5));
    try std.testing.expectEqual(@as(u32, 1 << 5), fake.ispr[0]);
    try std.testing.expectEqual(@as(u64, 1), lines.pends);

    fake.ispr[0] = 0;
    try src.repend(&fake, 64);
    try std.testing.expectEqual(@as(u32, 0), fake.ispr[0]);

    try src.raise(&fake, 64, 5);
    try std.testing.expectEqual(@as(u32, 1 << 5), fake.ispr[0]);
    try std.testing.expectEqual(@as(u64, 2), lines.pends);
}

test "irq_source DirectLines setLevelTriggered false clears stale latch and stops repend" {
    var fake: FakeNvic = .{};
    var lines: irq_source.DirectLines = .{};
    lines.setLevelTriggered(12, true);
    const src = lines.irqSource();

    try src.raise(&fake, 64, 12);
    try std.testing.expect(src.asserted(12));

    // Reconfiguring to edge-triggered clears the stale latch so repend does not keep firing.
    lines.setLevelTriggered(12, false);
    try std.testing.expect(!src.asserted(12));
    fake.ispr[0] = 0;
    try src.repend(&fake, 64);
    try std.testing.expectEqual(@as(u32, 0), fake.ispr[0]);

    // Out-of-range lines are ignored safely by setLevelTriggered, asserted, and acknowledge.
    lines.setLevelTriggered(scs_mod.max_irq_lines, true);
    try std.testing.expect(!src.asserted(scs_mod.max_irq_lines));
    src.acknowledge(scs_mod.max_irq_lines);
}

test "irq_source DirectLines raise does not latch level line when sink pend fails" {
    var flaky: FaultingNvic = .{ .fail_write = true };
    var lines: irq_source.DirectLines = .{};
    lines.setLevelTriggered(9, true);
    const src = lines.irqSource();

    try std.testing.expectError(SinkError.Unmapped, src.raise(&flaky, 32, 9));
    try std.testing.expect(!src.asserted(9));
    try std.testing.expectEqual(@as(u64, 0), lines.pends);

    // Once the bus recovers, a retry pends and latches cleanly.
    flaky.fail_write = false;
    try src.raise(&flaky, 32, 9);
    try std.testing.expect(src.asserted(9));
    try std.testing.expectEqual(@as(u32, 1 << 9), flaky.ispr[0]);
    try std.testing.expectEqual(@as(u64, 1), lines.pends);
}

test "irq_source Sink isPending, pend, and clearPending guard out-of-range lines and propagate faults" {
    var flaky: FaultingNvic = .{};
    const sink = Sink.of(&flaky);

    try std.testing.expect(!(try sink.pend(32, 32)));
    try std.testing.expect(!(try sink.isPending(32, 32)));
    try sink.clearPending(32, 32);

    try std.testing.expect(try sink.pend(3, 32));
    try std.testing.expect(try sink.isPending(3, 32));
    try sink.clearPending(3, 32);
    try std.testing.expect(!(try sink.isPending(3, 32)));

    flaky.fail_read = true;
    try std.testing.expectError(SinkError.Unmapped, sink.isPending(3, 32));
    try std.testing.expectError(SinkError.Unmapped, sink.pend(3, 32));
}

const FaultingNvic = struct {
    ispr: [16]u32 = @splat(0),
    fail_read: bool = false,
    fail_write: bool = false,

    pub fn readWord(self: *const FaultingNvic, address: u32) !u32 {
        if (self.fail_read) return error.Unmapped;
        return self.ispr[(address - test_memmap.nvic.ispr) / 4];
    }

    pub fn writeWord(self: *FaultingNvic, address: u32, value: u32) !void {
        if (self.fail_write) return error.Unmapped;
        self.ispr[(address - test_memmap.nvic.ispr) / 4] = value;
    }
};
