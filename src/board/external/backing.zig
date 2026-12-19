//! The board's off-chip memory behind the chip's external port
//! (RA8EMU-1041): the SDRAM backing bytes and the fabric that meters every
//! SDRAM and OSPI access. CPU0's store attaches the port and CPU1's borrows
//! it, so both cores share one SDRAM and one timing model.
const builtin = @import("builtin");
const std = @import("std");

const Board = @import("../board.zig").Board;
const dma_bank = @import("ra8_chip").periph.dma_bank;
const dmac = @import("ra8_chip").periph.dmac;
const dtc = @import("ra8_chip").periph.dtc;
const external = @import("memory.zig");
const external_port = @import("ra8_chip").core.cpu.memory.external_port;
const Guest = @import("ra8_chip").core.cpu.memory.guest.Guest;
const icu = @import("ra8_chip").periph.icu;
const Initiator = @import("ra8_chip").core.cpu.memory.initiator.Initiator;
const mapped = @import("ra8_chip").core.cpu.mapped;
const memmap = @import("ra8_chip").core.memmap;
const Store = @import("ra8_chip").core.cpu.memory.store.Store;
const wiring = @import("../wiring.zig");
const xfer = @import("ra8_chip").periph.dtc.xfer;

pub const Error = error{OutOfMemory};

pub const Backing = struct {
    sdram: []u8,
    fabric: *external.Fabric,
    flash: mapped.Mapped,

    /// Size the OSPI device and allocate zeroed SDRAM for the layout.
    pub fn init(layout: external.Layout, flash: mapped.Mapped) Error!Backing {
        try flash.resize(layout.size(.ospi));
        const sdram_len = layout.size(.sdram);
        const sdram = mapPage(sdram_len) orelse return Error.OutOfMemory;
        errdefer unmapPage(sdram);
        const fabric = std.heap.page_allocator.create(external.Fabric) catch return Error.OutOfMemory;
        fabric.* = external.Fabric.init(layout);
        return .{ .sdram = sdram, .fabric = fabric, .flash = flash };
    }

    /// Free the backing. Every store that attached it must be gone first.
    pub fn deinit(self: *Backing) void {
        unmapPage(self.sdram);
        std.heap.page_allocator.destroy(self.fabric);
        self.* = undefined;
    }

    pub fn port(self: *const Backing) external_port.Port {
        return .{
            .geometry = self.fabric.layout.geometry(),
            .sdram = self.sdram,
            .flash = self.flash,
            .meter = .{ .context = self.fabric, .charge = charge },
            .demand_zero = true,
        };
    }
};

/// The fabric metering a store's external port, if a board backing is
/// attached to it.
pub fn fabricOf(store: *const Store) ?*external.Fabric {
    const attached = store.port orelse return null;
    if (attached.meter.charge != &charge) return null;
    return @ptrCast(@alignCast(attached.meter.context));
}

fn charge(
    context: *anyopaque,
    initiator: Initiator,
    hit: external.Hit,
    direction: external.Direction,
    len: usize,
) void {
    const fabric: *external.Fabric = @ptrCast(@alignCast(context));
    fabric.note(initiator, hit, direction, len);
}

fn mapPage(size: u32) ?[]u8 {
    if (builtin.os.tag == .freestanding) {
        const bytes = std.heap.page_allocator.alloc(u8, size) catch return null;
        @memset(bytes, 0);
        return bytes;
    }
    const ptr = std.heap.PageAllocator.map(size, .fromByteUnits(std.heap.page_size_min)) orelse return null;
    return ptr[0..size];
}

fn unmapPage(bytes: []u8) void {
    if (builtin.os.tag == .freestanding) return std.heap.page_allocator.free(bytes);
    std.heap.PageAllocator.unmap(@alignCast(bytes));
}

test "a borrowing store shares the backing's SDRAM and fabric" {
    var board = Board.init(std.testing.allocator);
    defer board.deinit();
    var config = external.Config{};
    config.ospi.size = 1024 * 1024;
    config.sdram.size = 1024 * 1024;
    var ext = try Backing.init(try external.Layout.init(config), board.nor.window());
    defer ext.deinit();
    var first = try Store.init(null);
    defer first.deinit();
    first.attachExternal(ext.port());
    var second = try Store.init(&first);
    defer second.deinit();
    try std.testing.expect(fabricOf(&first).? == ext.fabric);
    try std.testing.expect(fabricOf(&second).? == ext.fabric);
    try std.testing.expect(!second.owns_port);
    const cpu1 = Guest{ .store = &second, .initiator = .cpu1 };
    try cpu1.write(0x6800_0004, &.{0x5a});
    try std.testing.expectEqual(@as(u8, 0x5a), ext.sdram[4]);
    try std.testing.expectEqual(@as(u64, 1), ext.fabric.counters(.sdram, 0).bytes_written);
}

test "a store with no board backing reports no fabric" {
    var store = try Store.init(null);
    defer store.deinit();
    try std.testing.expect(fabricOf(&store) == null);
}

const test_source_at: u32 = memmap.sdram_base + 0x100;
/// A byte copy, both addresses incrementing, interrupt on the last transfer.
const test_byte_copy: u32 = (@as(u32, 0b0000_1000) << 24) | (@as(u32, 0b0000_1000) << 16);
const test_dest_at: u32 = memmap.sdram_base + 0x200;

/// One board whose CPU0 store carries the external fabric, with every
/// bus initiator wired through its own timed port.
const TestTransferRig = struct {
    board: Board,
    ext: Backing,
    store: Store,

    fn open(self: *TestTransferRig) !void {
        self.board = Board.init(std.testing.allocator);
        errdefer self.board.deinit();
        var config = external.Config{};
        config.ospi.size = 1024 * 1024;
        config.sdram.size = 1024 * 1024;
        self.ext = try Backing.init(try external.Layout.init(config), self.board.nor.window());
        errdefer self.ext.deinit();
        self.store = try Store.init(null);
        errdefer self.store.deinit();
        self.store.attachExternal(self.ext.port());
        // The board's blocks hold pointers into it, so this runs in place
        // and nothing copies the board after wiring.
        try wiring.attachBlocks(&self.board, .{ .store = &self.store });
    }

    fn memory(self: *TestTransferRig) Guest {
        return .{ .store = &self.store };
    }

    /// Release in the reverse of the order `open` built them.
    fn close(self: *TestTransferRig) void {
        self.store.deinit();
        self.ext.deinit();
        self.board.deinit();
    }

    fn byteAt(self: *TestTransferRig, address: u32) !u8 {
        var cell: [1]u8 = undefined;
        try self.memory().read(address, &cell);
        return cell[0];
    }
};

fn testDmacAt(offset: u32) u32 {
    return dmac.channelAddress(0) + offset;
}

test "a real DMAC copy meters the fabric on the dmac port, not the cpu's" {
    var rig: TestTransferRig = undefined;
    try rig.open();
    defer rig.close();
    try rig.memory().write(test_source_at, &.{ 0xA0, 0xA1, 0xA2, 0xA3 });
    rig.board.dma_module.write(dma_bank.win_base, 1, dma_bank.field.dmst);
    rig.board.dma.write(testDmacAt(dmac.off.dmsar), 4, test_source_at);
    rig.board.dma.write(testDmacAt(dmac.off.dmdar), 4, test_dest_at);
    rig.board.dma.write(testDmacAt(dmac.off.dmcra), 4, 4);
    rig.board.dma.write(testDmacAt(dmac.off.dmtmd), 2, 0);
    rig.board.dma.write(
        testDmacAt(dmac.off.dmamd),
        2,
        2 << dmac.xfer.field.sm_shift | 2 << dmac.xfer.field.dm_shift,
    );
    rig.board.dma.write(testDmacAt(dmac.off.dmcnt), 1, dmac.field.dte);
    for (0..4) |_| {
        rig.board.dma.write(testDmacAt(dmac.off.dmreq), 1, dmac.field.swreq);
    }
    try std.testing.expectEqual(@as(u8, 0xA3), try rig.byteAt(test_dest_at + 3));
    const fabric = fabricOf(&rig.store).?;
    const counters = fabric.counters(.sdram, 0);
    try std.testing.expectEqual(@as(u64, 4), counters.bytes_read);
    try std.testing.expectEqual(@as(u64, 4), counters.bytes_written);
    try std.testing.expect(counters.stall_cycles_by_initiator[Initiator.dmac.timedIndex().?] > 0);
    try std.testing.expect(fabric.takePending(.dmac) > 0);
    try std.testing.expectEqual(@as(u64, 0), counters.cpu_stall_cycles);
}

test "a DTC activation through the boundary meters the dtc0 port" {
    var rig: TestTransferRig = undefined;
    try rig.open();
    defer rig.close();
    const vector_base: u32 = memmap.sram_base;
    const ti_at: u32 = memmap.sram_base + 0x100;
    const event: u16 = 0x0CC;
    const slot: usize = 7;
    try rig.memory().write(test_source_at, &.{0x5A});
    rig.board.transfers.write(dtc.win_base + dtc.off.dtcvbr, 4, vector_base);
    rig.board.transfers.write(dtc.win_base + dtc.off.dtcst, 1, dtc.field.start);
    const entry = dtc.entryAddress(vector_base, slot);
    try rig.memory().writeWord(entry, ti_at);
    try rig.memory().writeWord(ti_at + xfer.off.mr, test_byte_copy);
    try rig.memory().writeWord(ti_at + xfer.off.sar, test_source_at);
    try rig.memory().writeWord(ti_at + xfer.off.dar, test_dest_at);
    try rig.memory().writeWord(ti_at + xfer.off.counts, @as(u32, 1) << 16);
    rig.board.events.write(icu.slotAddress(slot), 4, event | icu.field.dtce);
    try rig.board.raise(rig.memory(), event);
    try std.testing.expectEqual(@as(u8, 0x5A), try rig.byteAt(test_dest_at));
    const fabric = fabricOf(&rig.store).?;
    const counters = fabric.counters(.sdram, 0);
    try std.testing.expectEqual(@as(u64, 1), counters.bytes_read);
    try std.testing.expectEqual(@as(u64, 1), counters.bytes_written);
    try std.testing.expect(counters.stall_cycles_by_initiator[Initiator.dtc0.timedIndex().?] > 0);
    try std.testing.expect(fabric.takePending(.dtc0) > 0);
    try std.testing.expectEqual(@as(u64, 0), counters.cpu_stall_cycles);
}
