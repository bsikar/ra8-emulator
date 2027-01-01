//! RA8EMU-1589: peripheral-triggered DMAC via ICU.DELSR0..7, DMAC1 on CPU1
//! (0x4000_B000 + issuer-banked 0x4000_A000 + snapshots), repeat mode, and
//! DMOFR signed offset addressing.
const std = @import("std");

const ra8 = @import("ra8");

const Board = ra8.board.board.Board;
const datapath = ra8.chip.snapshot.datapath;
const dma_bank = ra8.chip.periph.dma_bank;
const dmac = ra8.chip.periph.dmac;
const file = ra8.snapshot.file;
const gpt = ra8.chip.periph.gpt;
const Guest = ra8.chip.core.cpu.memory.guest.Guest;
const icu = ra8.chip.periph.icu;
const memmap = ra8.chip.core.memmap;
const sci = ra8.chip.periph.sci;
const signals = ra8.chip.snapshot.signals;
const Store = ra8.chip.core.cpu.memory.store.Store;
const wiring = ra8.board.wiring;

const elc_swevt0: u16 = 0x0CC;

const Rig = struct {
    store: Store,
    board: *Board,

    fn init() !Rig {
        var store = try Store.init(null);
        errdefer store.deinit();
        const b = try std.testing.allocator.create(Board);
        errdefer std.testing.allocator.destroy(b);
        b.* = Board.init(std.testing.allocator);
        errdefer b.deinit();
        try wiring.attachBlocks(b, .{ .store = &store });
        for (0..5) |i| {
            b.bus.write(0x4020_3000 + @as(u32, @intCast(i * 4)), 4, 0);
        }
        return .{ .store = store, .board = b };
    }

    fn deinit(self: *Rig) void {
        self.board.deinit();
        std.testing.allocator.destroy(self.board);
        self.store.deinit();
    }

    fn guest(self: *Rig) Guest {
        return .{ .store = &self.store };
    }
};

test "RA8EMU-1589: GPT1 and SCI2 events trigger armed DMAC0 channels via ICU.DELSR respecting DMAST/DTE" {
    var rig = try Rig.init();
    defer rig.deinit();

    const src: u32 = memmap.sram_base + 0x1000;
    const dst: u32 = memmap.sram_base + 0x1100;
    try rig.guest().writeWord(src, 0xDEAD_BEEF);
    try rig.guest().writeWord(dst, 0);

    const ch0 = dmac.channelAddress(0);
    rig.board.bus.write(ch0 + dmac.off.dmsar, 4, src);
    rig.board.bus.write(ch0 + dmac.off.dmdar, 4, dst);
    rig.board.bus.write(ch0 + dmac.off.dmcra, 4, 1);
    rig.board.bus.write(ch0 + dmac.off.dmtmd, 2, 0x0200);
    rig.board.bus.write(ch0 + dmac.off.dmamd, 2, 0x8080);
    rig.board.bus.write(ch0 + dmac.off.dmint, 1, dmac.field.dtie);
    rig.board.bus.write(ch0 + dmac.off.dmcnt, 1, dmac.field.dte);

    const gpt1_ovf = gpt.event.overflow(1);
    rig.board.bus.write(icu.delsr.slotAddress(0), 4, gpt1_ovf);
    rig.board.events.write(icu.slotAddress(0), 4, 0x0E0);

    // With DMAST.DMST == 0, raising GPT1_OVF must NOT move data.
    try rig.board.raise(rig.guest(), gpt1_ovf);
    try std.testing.expectEqual(@as(u32, 0), try rig.guest().readWord(dst));
    const ir_before = rig.board.bus.read(icu.delsr.slotAddress(0), 4) & icu.delsr.field.ir;
    try std.testing.expectEqual(@as(u32, 0), ir_before);

    // Enable DMAST and let GPT1 overflow at boundary.
    rig.board.bus.write(dma_bank.win_base, 1, dma_bank.field.dmst);
    const g1 = gpt.win_base + gpt.stride;
    rig.board.bus.write(g1 + gpt.off.gtpr, 4, 20);
    rig.board.bus.write(g1 + gpt.off.gtcr, 4, gpt.control.cst);
    try rig.board.tick(rig.guest(), 50_000);

    try std.testing.expectEqual(@as(u32, 0xDEAD_BEEF), try rig.guest().readWord(dst));
    try std.testing.expect(rig.board.bus.read(icu.delsr.slotAddress(0), 4) & icu.delsr.field.ir != 0);
    try std.testing.expect(rig.board.events.links[0] & icu.field.ir != 0);
    try std.testing.expect(!rig.board.dma.channels[0].armed());

    // Also verify SCI2_TXI triggering DMAC0 ch1 via DELSR1.
    const src1: u32 = memmap.sram_base + 0x1200;
    const dst1: u32 = memmap.sram_base + 0x1300;
    try rig.guest().writeWord(src1, 0xCAFE_BABE);
    try rig.guest().writeWord(dst1, 0);
    const ch1 = dmac.channelAddress(1);
    rig.board.bus.write(ch1 + dmac.off.dmsar, 4, src1);
    rig.board.bus.write(ch1 + dmac.off.dmdar, 4, dst1);
    rig.board.bus.write(ch1 + dmac.off.dmcra, 4, 1);
    rig.board.bus.write(ch1 + dmac.off.dmtmd, 2, 0x0200);
    rig.board.bus.write(ch1 + dmac.off.dmamd, 2, 0x8080);
    rig.board.bus.write(ch1 + dmac.off.dmcnt, 1, dmac.field.dte);
    const sci2_txi = sci.event.forChannel(2, sci.console_channel, sci.event.ra8d2_console).txi;
    rig.board.bus.write(icu.delsr.slotAddress(1), 4, sci2_txi);
    rig.board.bus.write(sci.win_base + 2 * sci.stride + sci.off_ccr0, 4, sci.ccr0.te | sci.ccr0.tie);
    try rig.board.tick(rig.guest(), 100);
    try std.testing.expectEqual(@as(u32, 0xCAFE_BABE), try rig.guest().readWord(dst1));
}

test "RA8EMU-1589: DMAC1 works at 0x4000_B000, CPU1-banked 0x4000_A000, CPU1 DELSR, and snapshots" {
    var rig = try Rig.init();
    defer rig.deinit();
    var store1 = try Store.init(null);
    defer store1.deinit();
    const cpu1_guest: Guest = .{ .store = &store1 };
    rig.board.cpu1 = cpu1_guest;

    const src: u32 = memmap.sram_base + 0x2000;
    const dst: u32 = memmap.sram_base + 0x2100;
    try cpu1_guest.writeWord(src, 0x1234_5678);
    try cpu1_guest.writeWord(dst, 0);

    rig.board.bus.issuer = .cpu1;
    const ch0 = dmac.channelAddress(0);
    rig.board.bus.write(ch0 + dmac.off.dmsar, 4, src);
    rig.board.bus.write(ch0 + dmac.off.dmdar, 4, dst);
    rig.board.bus.write(ch0 + dmac.off.dmcra, 4, 1);
    rig.board.bus.write(ch0 + dmac.off.dmtmd, 2, 0x0200);
    rig.board.bus.write(ch0 + dmac.off.dmamd, 2, 0x8080);
    rig.board.bus.write(ch0 + dmac.off.dmint, 1, dmac.field.dtie);
    rig.board.bus.write(ch0 + dmac.off.dmcnt, 1, dmac.field.dte);
    rig.board.bus.write(dma_bank.win_base, 1, dma_bank.field.dmst);
    rig.board.bus.write(icu.delsr.slotAddress(0), 4, elc_swevt0);
    rig.board.bus.write(icu.slotAddress(0), 4, dmac.dmac1_event_base);
    rig.board.bus.issuer = .cpu0;

    // Direct 0x4000_B000 / 0x4000_B800 window sees DMAC1 while DMAC0 is untouched.
    try std.testing.expectEqual(src, rig.board.bus.read(dmac.channel1Address(0) + dmac.off.dmsar, 4));
    try std.testing.expectEqual(@as(u32, 1), rig.board.bus.read(dma_bank.dmac1_win_base, 1));
    try std.testing.expectEqual(@as(u32, 0), rig.board.bus.read(dmac.channelAddress(0) + dmac.off.dmsar, 4));
    try std.testing.expectEqual(@as(u32, 0), rig.board.bus.read(dma_bank.win_base, 1));

    const intsel_addr = icu.intsel.base + 4 * (dmac.dmac1_event_base / 32);
    rig.board.events.select.write(intsel_addr, 4, @as(u32, 1) << (dmac.dmac1_event_base % 32));
    try rig.board.raise(rig.guest(), elc_swevt0);
    try rig.board.tick(rig.guest(), 100);

    try std.testing.expectEqual(@as(u32, 0x1234_5678), try cpu1_guest.readWord(dst));
    try std.testing.expect(rig.board.events.cpu1[0] & icu.field.ir != 0);
    const ispr1 = try cpu1_guest.readWord(memmap.nvic.ispr);
    try std.testing.expect(ispr1 & 1 != 0);

    var list = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer list.deinit();
    try file.writeHeader(&list.writer);
    try datapath.save(rig.board, &list.writer);
    try signals.save(rig.board, &list.writer);

    var restored = try Rig.init();
    defer restored.deinit();
    try datapath.load(restored.board, list.written());
    try signals.load(restored.board, list.written());
    try std.testing.expectEqual(rig.board.dma1.channels[0].dmsar, restored.board.dma1.channels[0].dmsar);
    try std.testing.expectEqual(rig.board.dma1_module.dmast, restored.board.dma1_module.dmast);
}

test "RA8EMU-1589: repeat-mode ring transfer wraps source and destination with RPTIE" {
    var rig = try Rig.init();
    defer rig.deinit();
    rig.board.bus.write(dma_bank.win_base, 1, dma_bank.field.dmst);

    const src: u32 = memmap.sram_base + 0x3000;
    const dst: u32 = memmap.sram_base + 0x3100;
    const pattern = [_]u32{ 0x1111_0001, 0x2222_0002, 0x3333_0003 };
    for (pattern, 0..) |w, i| {
        try rig.guest().writeWord(src + @as(u32, @intCast(i * 4)), w);
    }

    const ch2 = dmac.channelAddress(2);
    rig.board.bus.write(ch2 + dmac.off.dmsar, 4, src);
    rig.board.bus.write(ch2 + dmac.off.dmdar, 4, dst);
    rig.board.bus.write(ch2 + dmac.off.dmcra, 4, (3 << 16) | 3);
    rig.board.bus.write(ch2 + dmac.off.dmcrb, 2, 2);
    rig.board.bus.write(ch2 + dmac.off.dmtmd, 2, 0x5200);
    rig.board.bus.write(ch2 + dmac.off.dmamd, 2, 0x8080);
    rig.board.bus.write(ch2 + dmac.off.dmint, 1, dmac.field.rptie | dmac.field.dtie);
    rig.board.bus.write(ch2 + dmac.off.dmcnt, 1, dmac.field.dte);

    for (0..3) |_| {
        rig.board.dma.request(2, false);
    }
    try std.testing.expectEqual(src, rig.board.dma.channels[2].dmsar);
    try std.testing.expectEqual(@as(u32, 1), rig.board.dma.channels[2].dmcrb);
    try std.testing.expect(!rig.board.dma.channels[2].armed());
    const ev1 = rig.board.dma.dueEvents();
    try std.testing.expectEqual(@as(usize, 1), ev1.len);

    rig.board.dma.channels[2].dmcnt |= dmac.field.dte;
    for (0..3) |_| {
        rig.board.dma.request(2, false);
    }
    try std.testing.expectEqual(@as(u32, 0), rig.board.dma.channels[2].dmcrb);
    try std.testing.expect(rig.board.dma.channels[2].dmsts & dmac.field.dtif != 0);
    for (0..6) |i| {
        const got = try rig.guest().readWord(dst + @as(u32, @intCast(i * 4)));
        try std.testing.expectEqual(pattern[i % 3], got);
    }

    const dst2: u32 = memmap.sram_base + 0x3200;
    const ch5 = dmac.channelAddress(5);
    rig.board.bus.write(ch5 + dmac.off.dmsar, 4, dst);
    rig.board.bus.write(ch5 + dmac.off.dmdar, 4, dst2);
    rig.board.bus.write(ch5 + dmac.off.dmcra, 4, (2 << 16) | 2);
    rig.board.bus.write(ch5 + dmac.off.dmcrb, 2, 2);
    rig.board.bus.write(ch5 + dmac.off.dmtmd, 2, 0x4200);
    rig.board.bus.write(ch5 + dmac.off.dmamd, 2, 0x8080);
    rig.board.bus.write(ch5 + dmac.off.dmcnt, 1, dmac.field.dte);
    rig.board.dma.request(5, true);
    try std.testing.expectEqual(dst2, rig.board.dma.channels[5].dmdar);
    try std.testing.expectEqual(pattern[2], try rig.guest().readWord(dst2));
    try std.testing.expectEqual(pattern[0], try rig.guest().readWord(dst2 + 4));
}

test "RA8EMU-1589: DMOFR signed offset addressing copies strided and reverse-strided buffers" {
    var rig = try Rig.init();
    defer rig.deinit();
    rig.board.bus.write(dma_bank.win_base, 1, dma_bank.field.dmst);

    const src: u32 = memmap.sram_base + 0x4000;
    const dst: u32 = memmap.sram_base + 0x4100;
    for (0..6) |i| {
        try rig.guest().writeWord(src + @as(u32, @intCast(i * 4)), @as(u32, 0xA000) + @as(u32, @intCast(i)));
    }

    const ch3 = dmac.channelAddress(3);
    rig.board.bus.write(ch3 + dmac.off.dmsar, 4, src);
    rig.board.bus.write(ch3 + dmac.off.dmdar, 4, dst);
    rig.board.bus.write(ch3 + dmac.off.dmcra, 4, 3);
    rig.board.bus.write(ch3 + dmac.off.dmofr, 4, 8);
    rig.board.bus.write(ch3 + dmac.off.dmtmd, 2, 0x0200);
    rig.board.bus.write(ch3 + dmac.off.dmamd, 2, 0x4080);
    rig.board.bus.write(ch3 + dmac.off.dmcnt, 1, dmac.field.dte);
    rig.board.dma.request(3, true);
    try std.testing.expectEqual(@as(u32, 0xA000), try rig.guest().readWord(dst));
    try std.testing.expectEqual(@as(u32, 0xA002), try rig.guest().readWord(dst + 4));
    try std.testing.expectEqual(@as(u32, 0xA004), try rig.guest().readWord(dst + 8));

    const dst2: u32 = memmap.sram_base + 0x4220;
    const ch4 = dmac.channelAddress(4);
    rig.board.bus.write(ch4 + dmac.off.dmsar, 4, dst);
    rig.board.bus.write(ch4 + dmac.off.dmdar, 4, dst2);
    rig.board.bus.write(ch4 + dmac.off.dmcra, 4, 3);
    rig.board.bus.write(ch4 + dmac.off.dmofr, 4, 0x01FF_FFF8);
    rig.board.bus.write(ch4 + dmac.off.dmtmd, 2, 0x0200);
    rig.board.bus.write(ch4 + dmac.off.dmamd, 2, 0x8040);
    rig.board.bus.write(ch4 + dmac.off.dmcnt, 1, dmac.field.dte);
    rig.board.dma.request(4, true);
    try std.testing.expectEqual(@as(u32, 0xA000), try rig.guest().readWord(dst2));
    try std.testing.expectEqual(@as(u32, 0xA002), try rig.guest().readWord(dst2 - 8));
    try std.testing.expectEqual(@as(u32, 0xA004), try rig.guest().readWord(dst2 - 16));
}
