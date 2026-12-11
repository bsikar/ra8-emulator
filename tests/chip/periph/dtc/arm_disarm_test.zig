//! Covers the armed vs disarmed DTC activation path: ELC software-event
//! dispatch on `ELSEGRn` writes (`DTCE=1` runs the DTC immediately before the
//! CPU proceeds; `DTCE=0` skips the DTC and pends the CPU interrupt instead),
//! plus `IELSRn.IR` clearing on suppressed non-final transfers.
const std = @import("std");
const ra8 = @import("ra8");

const Board = ra8.board.board.Board;
const dtc = ra8.chip.periph.dtc;
const elc = ra8.chip.periph.elc;
const Guest = ra8.chip.core.cpu.memory.guest.Guest;
const icu = ra8.chip.periph.icu;
const memmap = ra8.chip.core.memmap;
const Store = ra8.chip.core.cpu.memory.store.Store;
const wiring = ra8.board.wiring;
const xfer = ra8.chip.periph.dtc.xfer;

const vector_base: u32 = memmap.sram_base;
const ti_at: u32 = memmap.sram_base + 0x0400;
const src_at: u32 = memmap.sram_base + 0x0800;
const dst_at: u32 = memmap.sram_base + 0x0C00;
const event_swevt0: u16 = 0x0CC;
const slot: usize = 0;

/// Block mode (MD=10), word width (SZ=10), incrementing src & dst (SM=10, DM=10).
const word_block_mr: u32 = (@as(u32, 0b1010_1000) << 24) | (@as(u32, 0b0000_1000) << 16);

/// Normal mode (MD=00), byte width (SZ=00), incrementing src & dst, DISEL=0.
const byte_normal_mr: u32 = (@as(u32, 0b0000_1000) << 24) | (@as(u32, 0b0000_1000) << 16);

const Rig = struct {
    board: Board,
    store: Store,

    fn open(self: *Rig) !void {
        self.board = Board.init(std.testing.allocator);
        errdefer self.board.deinit();
        self.store = try Store.init(null);
        errdefer self.store.deinit();
        try wiring.attachBlocks(&self.board, .{ .store = &self.store });
    }

    fn close(self: *Rig) void {
        self.store.deinit();
        self.board.deinit();
    }

    fn memory(self: *Rig) Guest {
        return .{ .store = &self.store };
    }

    fn fireSoftwareEvent0(self: *Rig) void {
        const reg = elc.generatorAddress(0);
        self.board.bus.write(reg, 1, 0x00);
        self.board.bus.write(reg, 1, 0x40);
        self.board.bus.write(reg, 1, 0x41);
    }

    fn bindBlock(self: *Rig, words: u16, arm_dtce: bool) !void {
        const mem = self.memory();
        const size8: u16 = words & 0xFF;
        const cra: u16 = (size8 << 8) | size8;
        const crb: u16 = 1;
        try mem.writeWord(dtc.entryAddress(vector_base, slot), ti_at);
        try mem.writeWord(ti_at + xfer.off.mr, word_block_mr);
        try mem.writeWord(ti_at + xfer.off.sar, src_at);
        try mem.writeWord(ti_at + xfer.off.dar, dst_at);
        try mem.writeWord(ti_at + xfer.off.counts, @as(u32, crb) | (@as(u32, cra) << 16));
        const cur = self.board.bus.read(icu.slotAddress(slot), 4);
        const next = if (arm_dtce) cur | icu.field.dtce else cur & ~icu.field.dtce;
        self.board.bus.write(icu.slotAddress(slot), 4, next);
    }

    fn setupDtcAndElc(self: *Rig) void {
        self.board.bus.write(elc.win_base + elc.off.elcr, 1, elc.field.elcon);
        self.board.bus.write(icu.slotAddress(slot), 4, event_swevt0);
        self.board.bus.write(dtc.win_base + dtc.off.dtcvbr, 4, vector_base);
        self.board.bus.write(dtc.win_base + dtc.off.dtcst, 1, dtc.field.start);
    }
};

test "armed ELSEGR0 trigger executes DTC block copy immediately before any tick" {
    var rig: Rig = undefined;
    try rig.open();
    defer rig.close();
    rig.setupDtcAndElc();

    const mem = rig.memory();
    for (0..256) |i| {
        const w: u32 = @intCast(i ^ (i >> 8));
        try mem.writeWord(src_at + @as(u32, @intCast(i * 4)), w);
        try mem.writeWord(dst_at + @as(u32, @intCast(i * 4)), 0);
    }

    try rig.bindBlock(256, true);
    rig.fireSoftwareEvent0();

    // Destination must already hold the full 1 KB block without waiting for a chunk boundary.
    for (0..256) |i| {
        const expected: u32 = @intCast(i ^ (i >> 8));
        try std.testing.expectEqual(expected, try mem.readWord(dst_at + @as(u32, @intCast(i * 4))));
    }
    try std.testing.expectEqual(@as(u32, 1), rig.board.transfers.activations);
    try std.testing.expectEqual(@as(u32, 1), rig.board.transfers.completions);
    try std.testing.expectEqual(@as(u64, 1024), rig.board.transfers.bytes);
    // Final block clears DTCE and raises the completion interrupt.
    try std.testing.expectEqual(@as(u32, 0), rig.board.events.links[slot] & icu.field.dtce);
    try std.testing.expect(rig.board.events.latched(slot));
    try std.testing.expectEqual(@as(u32, 1), try mem.readWord(memmap.nvic.ispr));

    // A subsequent board tick must not double-fire the already-dispatched software event.
    try rig.board.tick(mem, 1024);
    try std.testing.expectEqual(@as(u32, 1), rig.board.transfers.activations);
    try std.testing.expectEqual(@as(u64, 1), rig.board.events.raised);
}

test "disarmed ELSEGR0 trigger skips DTC and pends CPU interrupt instead" {
    var rig: Rig = undefined;
    try rig.open();
    defer rig.close();
    rig.setupDtcAndElc();

    const mem = rig.memory();
    const sentinel: u32 = 0xA5A5_A5A5;
    for (0..16) |i| {
        try mem.writeWord(src_at + @as(u32, @intCast(i * 4)), @intCast(0x100 + i));
        try mem.writeWord(dst_at + @as(u32, @intCast(i * 4)), sentinel);
    }

    // Bind with DTCE=1, then explicitly disarm (DTCE=0) before triggering.
    try rig.bindBlock(16, true);
    const cur = rig.board.bus.read(icu.slotAddress(slot), 4);
    rig.board.bus.write(icu.slotAddress(slot), 4, cur & ~icu.field.dtce);
    rig.fireSoftwareEvent0();

    for (0..16) |i| {
        try std.testing.expectEqual(sentinel, try mem.readWord(dst_at + @as(u32, @intCast(i * 4))));
    }
    try std.testing.expectEqual(@as(u32, 0), rig.board.transfers.activations);
    try std.testing.expectEqual(@as(u32, 0), rig.board.transfers.refused);
    try std.testing.expect(rig.board.events.latched(slot));
    try std.testing.expectEqual(@as(u32, 1), try mem.readWord(memmap.nvic.ispr));
}

test "armed then disarmed triggers within the same chunk preserve both outcomes" {
    var rig: Rig = undefined;
    try rig.open();
    defer rig.close();
    rig.setupDtcAndElc();

    const mem = rig.memory();
    const sentinel: u32 = 0xA5A5_A5A5;
    for (0..64) |i| {
        try mem.writeWord(src_at + @as(u32, @intCast(i * 4)), @intCast(i + 1));
        try mem.writeWord(dst_at + @as(u32, @intCast(i * 4)), 0);
    }

    // Armed pass: DTCE=1 -> DTC copies immediately.
    try rig.bindBlock(64, true);
    rig.fireSoftwareEvent0();
    for (0..64) |i| {
        try std.testing.expectEqual(@as(u32, @intCast(i + 1)), try mem.readWord(dst_at + @as(u32, @intCast(i * 4))));
    }

    // Disarmed pass, still before any chunk boundary: refill dst, bind, disarm, trigger.
    for (0..64) |i| {
        try mem.writeWord(dst_at + @as(u32, @intCast(i * 4)), sentinel);
    }
    try rig.bindBlock(64, true);
    const armed_word = rig.board.bus.read(icu.slotAddress(slot), 4);
    rig.board.bus.write(icu.slotAddress(slot), 4, armed_word & ~icu.field.dtce);
    rig.fireSoftwareEvent0();

    for (0..64) |i| {
        try std.testing.expectEqual(sentinel, try mem.readWord(dst_at + @as(u32, @intCast(i * 4))));
    }
    try std.testing.expectEqual(@as(u32, 1), rig.board.transfers.activations);
    try std.testing.expectEqual(@as(u32, 0), rig.board.transfers.refused);
    try std.testing.expectEqual(@as(u32, 2), rig.board.links.generated);
    try std.testing.expectEqual(@as(u64, 2), rig.board.events.raised);
}

test "non-final DTC transfer with DISEL clear clears latched IELSR.IR" {
    var rig: Rig = undefined;
    try rig.open();
    defer rig.close();
    rig.setupDtcAndElc();

    const mem = rig.memory();
    try mem.write(src_at, &.{ 0x11, 0x22, 0x33 });
    try mem.writeWord(dtc.entryAddress(vector_base, slot), ti_at);
    try mem.writeWord(ti_at + xfer.off.mr, byte_normal_mr);
    try mem.writeWord(ti_at + xfer.off.sar, src_at);
    try mem.writeWord(ti_at + xfer.off.dar, dst_at);
    try mem.writeWord(ti_at + xfer.off.counts, @as(u32, 3) << 16);

    // Pre-latch IR on the slot, then arm DTCE and trigger a non-final transfer.
    rig.board.events.links[slot] = event_swevt0 | icu.field.ir | icu.field.dtce;
    rig.fireSoftwareEvent0();

    try std.testing.expectEqual(@as(u32, 1), rig.board.transfers.activations);
    try std.testing.expectEqual(@as(u32, 1), rig.board.transfers.suppressed);
    try std.testing.expect(!rig.board.events.latched(slot));
    try std.testing.expect(rig.board.events.links[slot] & icu.field.dtce != 0);
}
