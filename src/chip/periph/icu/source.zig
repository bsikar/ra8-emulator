//! Adapter exposing an `Icu` event-link table through `irq_source.IrqSource`.
const std = @import("std");

const icu = @import("icu.zig");
const irq_source = @import("../irq_source.zig");
const periph = @import("../registry.zig");

const chip_root = @import("../../root.zig");

const cpu0_vtable = makeVTable(.cpu0);
const cpu1_vtable = makeVTable(.cpu1);

pub fn forIssuer(self: *icu.Icu, issuer: periph.Issuer) irq_source.IrqSource {
    return .{
        .ctx = self,
        .vtable = switch (issuer) {
            .cpu0 => &cpu0_vtable,
            .cpu1 => &cpu1_vtable,
        },
    };
}

fn makeVTable(comptime issuer: periph.Issuer) irq_source.IrqSource.VTable {
    const Impl = struct {
        fn raise(ctx: *anyopaque, sink: irq_source.Sink, irq_lines: u16, event: u16) irq_source.SinkError!void {
            const self: *icu.Icu = @ptrCast(@alignCast(ctx));
            const table = self.tableFor(issuer);
            const slot = icu.slotIn(table, event) orelse {
                self.unlinked +%= 1;
                return;
            };
            self.raised +%= 1;
            if (slot >= irq_lines or table[slot] & icu.field.ir != 0) return;
            table[slot] |= icu.field.ir;
            if (try sink.pend(@intCast(slot), irq_lines)) self.pends +%= 1;
        }

        fn repend(ctx: *anyopaque, sink: irq_source.Sink, irq_lines: u16) irq_source.SinkError!void {
            const self: *icu.Icu = @ptrCast(@alignCast(ctx));
            const limit: usize = @min(icu.slots, @as(usize, irq_lines));
            for (self.tableFor(issuer)[0..limit], 0..) |link, slot| {
                if (link & icu.field.ir == 0) continue;
                const line: u16 = @intCast(slot);
                if (try sink.isPending(line, irq_lines)) continue;
                if (try sink.pend(line, irq_lines)) self.repends +%= 1;
            }
        }

        fn asserted(ctx: *anyopaque, line: u16) bool {
            const self: *icu.Icu = @ptrCast(@alignCast(ctx));
            if (line >= icu.slots) return false;
            return self.tableFor(issuer)[line] & icu.field.ir != 0;
        }

        fn acknowledge(ctx: *anyopaque, line: u16) void {
            const self: *icu.Icu = @ptrCast(@alignCast(ctx));
            if (line >= icu.slots) return;
            self.tableFor(issuer)[line] &= ~icu.field.ir;
        }

        fn clearLatches(ctx: *anyopaque) void {
            const self: *icu.Icu = @ptrCast(@alignCast(ctx));
            self.clearLatches();
        }
    };
    return .{
        .raise = Impl.raise,
        .repend = Impl.repend,
        .asserted = Impl.asserted,
        .acknowledge = Impl.acknowledge,
        .clearLatches = Impl.clearLatches,
    };
}

const test_icu = chip_root.periph.icu;

const memmap = chip_root.core.memmap;

const FakeNvic = struct {
    ispr: [16]u32 = @splat(0),

    pub fn readWord(self: *const FakeNvic, address: u32) !u32 {
        return self.ispr[(address - memmap.nvic.ispr) / 4];
    }

    pub fn writeWord(self: *FakeNvic, address: u32, value: u32) !void {
        self.ispr[(address - memmap.nvic.ispr) / 4] = value;
    }
};

test "ICU IrqSource routes linked events, clamps to irq_lines, and re-pends latched slots" {
    var unit = test_icu.Icu.init();
    unit.links[5] = 0x2A;
    unit.links[40] = 0x2B;
    var fake: FakeNvic = .{};
    const src = unit.irqSource();

    // With irq_lines = 32, slot 40 is clamped while slot 5 pends and latches IR.
    try src.raise(&fake, 32, 0x2B);
    try std.testing.expectEqual(@as(u32, 0), fake.ispr[1]);
    try src.raise(&fake, 32, 0x2A);
    try std.testing.expect(src.asserted(5));
    try std.testing.expectEqual(@as(u32, 1 << 5), fake.ispr[0]);

    fake.ispr[0] = 0;
    try src.repend(&fake, 32);
    try std.testing.expectEqual(@as(u32, 1 << 5), fake.ispr[0]);

    src.acknowledge(5);
    try std.testing.expect(!src.asserted(5));
}

test "icu source counters wrap instead of panicking at maxInt(u64)" {
    var unit = test_icu.Icu.init();
    unit.unlinked = std.math.maxInt(u64);
    var nvic: FakeNvic = .{};
    const src = forIssuer(&unit, .cpu0);
    try src.raise(&nvic, 64, 0x055);
    try std.testing.expectEqual(@as(u64, 0), unit.unlinked);
}
