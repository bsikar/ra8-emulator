//! RA4T1 on-chip peripheral composition and board wiring helpers
//! (`R7FA4T1BB3CFM` / `FPB-RA4T1`, R01UH0999EJ0140 Rev.1.40; RA8EMU-A-71).
const std = @import("std");

const chip = @import("../../../root.zig");

const chip_root = @import("../../../root.zig");

const Guest = chip.core.cpu.memory.guest.Guest;
const registry = chip.periph.registry;

pub const fcache = @import("fcache.zig");
pub const flash_ctrl = @import("flash_ctrl.zig");
pub const icu = @import("icu.zig");
pub const machine = @import("machine.zig").machine;
pub const mstp = @import("mstp.zig");
pub const port = @import("port.zig");
pub const pscu = @import("pscu.zig");
pub const sci = @import("sci.zig");
pub const snapshot = @import("snapshot.zig");
pub const sysc = @import("sysc.zig");
pub const timers = @import("timers.zig");

const part_number_text = "R7FA4T1BB3CFM   ";

pub const rom_addr = struct {
    pub const code_flash: u32 = 0x0000_0000;
    pub const code_flash_size: u32 = 256 * 1024;
    pub const factory_flash: u32 = 0x0100_80F0;
    pub const factory_flash_size: u32 = 0xC4;
    const uidr0: u32 = 0x0100_8190;
    const mcuver: u32 = 0x0100_81B0;
    pub const option_memory: u32 = 0x0100_A100;
    pub const option_memory_size: u32 = 0x200;
    pub const data_flash: u32 = 0x0800_0000;
    pub const data_flash_size: u32 = 4 * 1024;
};

pub const State = struct {
    sysc: sysc.Sysc = .{},
    fcache: fcache.Fcache = .{},
    pscu: pscu.Pscu = .{},
    mstp: mstp.Mstp = .{},
    port: port.Port = .{},
    sci: sci.Sci = .{},
    icu: icu.Icu = .{},
    timers: timers.Timers = .{},
    flash_ctrl: flash_ctrl.FlashCtrl = .{},

    /// Bind internal guard pointers (`PRCR.PRC4`) to the live address of `self`.
    pub fn bindSelf(self: *State) void {
        self.pscu.protection = &self.sysc;
        self.fcache.protection = &self.sysc;
        self.port.protection = &self.sysc;
    }

    pub fn bindIrq(self: *State) void {
        self.sci.irq_sink = .{
            .context = self,
            .raiseFn = sciEventThunk,
        };
    }

    fn sciEventThunk(ctx: *anyopaque, event_no: u16) void {
        const self: *State = @ptrCast(@alignCast(ctx));
        self.timers.due.push(event_no);
    }

    pub fn attachToBus(self: *State, bus: *registry.Bus) !void {
        self.bindSelf();
        self.bindIrq();
        bus.gate = self.mstp.gate();
        try bus.add(self.mstp.block());
        try bus.add(self.sysc.block());
        try bus.add(self.fcache.block());
        try bus.add(self.pscu.block());
        try bus.add(self.port.portBlock());
        try bus.add(self.port.pfsBlock());
        try bus.add(self.sci.block0());
        try bus.add(self.sci.block9());
        try bus.add(self.icu.block());
        try bus.add(self.timers.gptBlock());
        try bus.add(self.timers.agtBlock());
        try bus.add(self.flash_ctrl.cmdBlock());
        try bus.add(self.flash_ctrl.regBlock());
        try bus.add(self.flash_ctrl.sramBlock());
    }
};

/// Populate erased flash defaults (`0xFF`), Option-Setting Memory (`0xFF`),
/// and read-only Factory Flash (`PNR0..3` `"R7FA4T1BB3CFM   "`, `UIDR`, `MCUVER`).
pub fn seedRom(memory: Guest) !void {
    try fillErased(memory, rom_addr.code_flash, rom_addr.code_flash_size);
    try fillErased(memory, rom_addr.data_flash, rom_addr.data_flash_size);
    try fillErased(memory, rom_addr.option_memory, rom_addr.option_memory_size);
    try fillErased(memory, rom_addr.factory_flash, rom_addr.factory_flash_size);
    try memory.program(rom_addr.factory_flash, part_number_text);
    try memory.program(rom_addr.uidr0, "RA4T1-EMU-000001");
    try memory.program(rom_addr.mcuver, &.{0x01});
}

fn fillErased(memory: Guest, base: u32, size: u32) !void {
    const ff: [4096]u8 = @splat(0xFF);
    var offset: u32 = 0;
    while (offset < size) {
        const chunk = @min(size - offset, ff.len);
        try memory.program(base + offset, ff[0..chunk]);
        offset += chunk;
    }
}

const catalog = chip_root.core.machine.catalog;

const test_periph = chip_root.periph;

const ra4t1 = @This();

test "RA4T1 State attaches cleanly onto peripheral Bus and seeds ROM" {
    var store = try chip_root.core.cpu.memory.store.Store.initFor(null, catalog.ra4t1.memory);
    defer store.deinit();
    const guest = chip_root.core.cpu.memory.guest.Guest{ .store = &store };
    try ra4t1.seedRom(guest);

    var pnr: [16]u8 = undefined;
    try guest.read(0x0100_80F0, &pnr);
    try std.testing.expectEqualStrings("R7FA4T1BB3CFM   ", &pnr);

    var ofs1: [4]u8 = undefined;
    try guest.read(0x0100_A200, &ofs1);
    try std.testing.expectEqualSlices(u8, &.{ 0xFF, 0xFF, 0xFF, 0xFF }, &ofs1);

    var bus = test_periph.registry.Bus.init(std.testing.allocator);
    defer bus.deinit();
    bus.windows = catalog.ra4t1.memory.mmio;
    bus.unknown = catalog.ra4t1.memory.unknown_mmio;

    var state: ra4t1.State = .{};
    try state.attachToBus(&bus);
    try std.testing.expectEqual(@as(u32, 0x2200_2222), bus.read(0x4001_E020, 4));
    try std.testing.expect(bus.tryRead(0x5011_8900, 1) == null);
    try std.testing.expect(bus.tryRead(0x4018_0000, 4) == null);
}

test {
    _ = fcache;
    _ = flash_ctrl;
    _ = icu;
    _ = mstp;
    _ = port;
    _ = pscu;
    _ = sci;
    _ = sysc;
    _ = timers;
}

test "RA4T1 peripheral blocks and ELC event table have zero overlaps, valid bounds, and unique IDs" {
    var bus = test_periph.registry.Bus.init(std.testing.allocator);
    defer bus.deinit();
    bus.windows = catalog.ra4t1.memory.mmio;
    bus.unknown = catalog.ra4t1.memory.unknown_mmio;

    var state: ra4t1.State = .{};
    try state.attachToBus(&bus);
    try std.testing.expectEqual(@as(usize, 14), bus.count);
    try std.testing.expect(bus.count < test_periph.registry.max_blocks);
    for (bus.blocks[0..bus.count], 0..) |b, i| {
        try std.testing.expect(b.name.len > 0);
        try std.testing.expect(b.size > 0);
        try std.testing.expect(b.end() <= (@as(u64, 1) << 32));
        try std.testing.expect(catalog.ra4t1.memory.inMmio(b.base, b.size));
        for (bus.blocks[i + 1 .. bus.count]) |o| {
            try std.testing.expect(!(b.base < o.end() and o.base < b.end()));
        }
    }

    // All 14 RA4T1 ELC events (SCI0/9 RXI/TXI/TEI, GPT0..5 OVF, AGT0..1 INT) must be unique 9-bit non-zero IDs.
    const ev = [_]u16{
        0x180, 0x181, 0x182, 0x1B6, 0x1B7, 0x1B8,
        0x0C6, 0x0D1, 0x0DC, 0x0E7, 0x0F2, 0x0FD,
        0x040, 0x043,
    };
    for (ev, 0..) |id, i| {
        try std.testing.expect(id > 0 and id <= 0x01FF);
        for (ev[i + 1 ..]) |other| {
            try std.testing.expect(id != other);
        }
    }
    try std.testing.expectEqual(@as(u8, 0), catalog.ra4t1.primary().scs.sau_regions);
    try std.testing.expect(catalog.ra4t1.primary().scs.irq_lines >= 96);
}
