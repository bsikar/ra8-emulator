//! Extended RA8D2/RA8P1 peripheral blocks attached on dual-core RA8 boards
//! (RA8EMU-1602): VIN0, CNECC0/1, VREG, WDT1, XSPI1, GPT_OPS, MMPU, and SPMON.
//!
//! Kept in a dedicated file so `board.zig` and `wiring.zig` remain concise and
//! well below the 400-line production cap while exposing every block on `Board.ext`.
//!
//! Notes on silicon vs `ra8_hal` address maps:
//! - `I3C1`: `ra8_hal/regs/i3c.zig` defines `ra8_i3c1_base_addr = 0x4035_F100`,
//!   which overlaps `I3C0` (`0x4035_F000..0x4035_F214`; HUM Ch 40.1.1 & RA8P1
//!   datasheet specify 1 I3C channel). `I3c.blockAt(name, base)` supports
//!   independent instances while RA8D2/RA8P1 `board.bus` stays single-channel `I3C0`.
//! - `MMPU` (`0x4000_0000`) & `SPMON` (`0x4000_0D00`): HUM Ch 16 places
//!   `MMPUENCEU` at `+0x0D00` (and RA8D2/RA8P1 relies on Armv8-M MSPLIM/PSPLIM),
//!   whereas `ra8_hal/regs/mpu.zig` declares `SPMON` at `0x4000_0D00`. `MMPU`
//!   attaches two non-overlapping windows (`0x4000_0000..0x4000_0D00` and
//!   `0x4000_0E00..0x4000_1030`) and `SPMON` attaches `0x4000_0D00..0x4000_0D20`.
const std = @import("std");

const cnecc = @import("ra8_chip").periph.cnecc;
const gpt = @import("ra8_chip").periph.gpt;
const Guest = @import("ra8_chip").core.cpu.memory.guest.Guest;
const mmpu = @import("ra8_chip").periph.mmpu;
const octaclk = @import("ra8_chip").periph.octaclk;
const periph = @import("ra8_chip").periph.registry;
const prcr = @import("ra8_chip").periph.prcr;
const spmon = @import("ra8_chip").periph.spmon;
const vin = @import("ra8_chip").periph.vin;
const vreg = @import("ra8_chip").periph.vreg;
const wdt = @import("ra8_chip").periph.wdt;
const xspi = @import("ra8_chip").periph.xspi;

pub const Ext = struct {
    vin: vin.Vin = vin.Vin.init(),
    cnecc: cnecc.Cnecc = cnecc.Cnecc.init(),
    /// Protection pointer wired in `attach()` once `Board.protection` is stable.
    vreg: vreg.Unit = .{},
    watchdog1: wdt.Wdt = wdt.Wdt.init(),
    flash1: xspi.Xspi = .{},
    pwm_ops: gpt.ops.Unit = gpt.ops.Unit.init(),
    mmpu: mmpu.Mmpu = mmpu.Mmpu.init(),
    spmon: spmon.Spmon = spmon.Spmon.init(),

    pub fn attach(
        self: *Ext,
        bus: *periph.Bus,
        protection: *const prcr.Prcr,
        octa: *const octaclk.Octa,
        nor_part: ?xspi.nor.Nor,
        memory: Guest,
        has_second: bool,
    ) !void {
        self.vin.memory = memory.asInitiator(.ceu);
        try bus.add(self.vin.block());
        try bus.add(self.cnecc.block(0));
        try bus.add(self.cnecc.block(1));

        self.vreg = vreg.Unit.init(protection);
        for (0..vreg.slots.len) |i| {
            try bus.add(self.vreg.block(i));
        }

        if (has_second) try bus.add(wdt.wdt1.block(&self.watchdog1));

        self.flash1.octa = octa;
        self.flash1.part = nor_part;
        try bus.add(xspi.xspi1.block(&self.flash1));
        try bus.add(self.pwm_ops.block());

        for (0..mmpu.windows.len) |i| {
            try bus.add(self.mmpu.block(i));
        }
        try bus.add(self.spmon.block());
    }

    pub fn quiet(self: *const Ext) bool {
        return self.vin.quiet() and self.cnecc.quiet() and self.vreg.quiet() and
            self.watchdog1.quiet() and self.flash1.quiet() and self.pwm_ops.quiet() and
            self.mmpu.quiet() and self.spmon.quiet();
    }
};

const test_ckcr = @import("ra8_chip").periph.ckcr;
const TestStore = @import("ra8_chip").core.cpu.memory.store.Store;

test "Ext attaches VIN0, CNECC0/1, VREG, WDT1, XSPI1, GPT_OPS, MMPU, and SPMON without overlap" {
    var store = try TestStore.init(null);
    defer store.deinit();
    var bus = periph.Bus.init(std.testing.allocator);
    defer bus.deinit();
    var protection = prcr.Prcr.init();
    try bus.add(protection.block());
    var clocks = test_ckcr.Ckcr.init(&protection);
    var octa = octaclk.Octa.init(&clocks);
    var ext: Ext = .{};
    try ext.attach(&bus, &protection, &octa, null, .{ .store = &store }, true);

    try std.testing.expect(bus.blockFor(vin.win_base) != null);
    try std.testing.expect(bus.blockFor(cnecc.win_base_0) != null);
    try std.testing.expect(bus.blockFor(cnecc.win_base_1) != null);
    try std.testing.expect(bus.blockFor(vreg.addr.dcdcctl) != null);
    try std.testing.expect(bus.blockFor(vreg.addr.lvocr) != null);
    try std.testing.expect(bus.blockFor(wdt.wdt1.win_base) != null);
    try std.testing.expect(bus.blockFor(xspi.xspi1.win_base) != null);
    try std.testing.expect(bus.blockFor(gpt.ops.win_base) != null);
    try std.testing.expect(bus.blockFor(mmpu.win_base) != null);
    try std.testing.expect(bus.blockFor(mmpu.windows[1].base) != null);
    try std.testing.expect(bus.blockFor(spmon.win_base) != null);
    try std.testing.expect(ext.quiet());
}

const test_board = @import("board.zig");
const test_board_snap = @import("snapshot/board.zig");
const test_reboot = @import("ra8_chip").core.reboot;
const test_snap_file = @import("ra8_snapshot").file;
const test_wiring = @import("wiring.zig");

test "RA8D2 Board wires, exercises, ticks WDT1, and snapshots all 8 extended peripherals" {
    var store = try TestStore.init(null);
    defer store.deinit();
    const guest: Guest = .{ .store = &store };
    var board = test_board.Board.init(std.testing.allocator);
    defer board.deinit();
    try test_wiring.attachBlocks(&board, guest);

    // 1. VIN0 frame delivery via bus + guest DMA.
    const fb: u32 = 0x2200_4000;
    board.bus.write(vin.win_base + vin.off.mb1, 4, fb);
    board.bus.write(vin.win_base + vin.off.mc, 4, vin.regs.mc.me);
    try std.testing.expect(try board.ext.vin.deliverFrame(&.{ 0xDE, 0xAD, 0xBE, 0xEF }, 8));
    try std.testing.expectEqual(@as(u32, 0xEFBE_ADDE), try guest.readWord(fb));

    // 2. CNECC0/1 enable and fault injection.
    board.bus.write(cnecc.win_base_0 + cnecc.off.ctl, 4, cnecc.ctl.emca_unlock | cnecc.ctl.ec1edic | cnecc.ctl.ecervf);
    try std.testing.expect(board.ext.cnecc.channels[0].injectError(false, 0x123));
    try std.testing.expectEqual(@as(u32, 0x123), board.bus.read(cnecc.win_base_0 + cnecc.off.ead0, 4));

    // 3. VREG PRC1-gated DCDCCTL/VCCSEL/LVOCR.
    board.bus.write(prcr.win_base, 2, prcr.unlockWord(prcr.group.lpm));
    board.bus.write(vreg.addr.dcdcctl, 1, 0x13);
    board.bus.write(vreg.addr.vccsel, 1, 0x02);
    board.bus.write(vreg.addr.lvocr, 1, 0x01);
    try std.testing.expectEqual(@as(u32, 0x13), board.bus.read(vreg.addr.dcdcctl, 1));
    try std.testing.expectEqual(@as(u32, 0x01), board.bus.read(vreg.addr.lvocr, 1));

    // 4. XSPI1 manual command engine (WREN -> WEL=1).
    board.bus.write(xspi.xspi1.bufferAddress(xspi.slot.cdt), 4, (1 << 0) | (@as(u32, 0x06) << 24));
    board.bus.write(xspi.xspi1.win_base + xspi.off_cdctl0, 4, xspi.field.trreq);
    try std.testing.expect(board.ext.flash1.write_enabled);

    // 5. GPT_OPS phase switching.
    board.bus.write(gpt.ops.win_base, 4, gpt.ops.bit.fb | gpt.ops.bit.uf | gpt.ops.bit.en);
    try std.testing.expect(board.bus.read(gpt.ops.win_base, 4) & gpt.ops.bit.u != 0);

    // 6. MMPU & SPMON non-overlapping windows.
    board.bus.write(mmpu.win_base + mmpu.regs.off.oad, 2, mmpu.regs.keyedWord(1));
    board.bus.write(spmon.win_base + spmon.off.msp_sa, 4, 0x2200_1000);
    board.bus.write(spmon.win_base + spmon.off.msp_ea, 4, 0x2200_1FF8);
    board.bus.write(spmon.win_base + spmon.off.msp_ctl, 2, spmon.ctl.enable);
    try std.testing.expect(!board.ext.spmon.checkSp(.msp, 0x2200_0F00));

    // 7. WDT1 armed, ticks to underflow in boundary.tick(), latches RSTSR1.WDT1RF.
    var pending: test_reboot.Reboot = .{};
    board.reboot = &pending;
    board.bus.write(wdt.wdt1.win_base + wdt.off.wdtcr, 2, wdt.controlWord(0, 1, 3, 3));
    board.bus.write(wdt.wdt1.win_base + wdt.off.wdtrcr, 1, wdt.reset_control.rstirqs);
    board.bus.write(wdt.wdt1.win_base + wdt.off.wdtrr, 1, wdt.refresh.first);
    board.bus.write(wdt.wdt1.win_base + wdt.off.wdtrr, 1, wdt.refresh.second);
    board.ext.watchdog1.counter = 0;
    board.ext.watchdog1.pace = wdt.clock.ticksPerCount(1) - 1;
    try board.tick(guest, 50_000);
    try std.testing.expect(pending.requested);
    try std.testing.expect(board.causes.rstsr1 & 0x0002_0000 != 0);
    try std.testing.expectEqual(@as(u32, 0), board.causes.rstsr1 & 0x0000_0002);
    try std.testing.expect(board.ext.flash1.part != null);

    // 8. Full Board snapshot round-trip preserves all extended peripherals.
    var snap = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer snap.deinit();
    try test_snap_file.writeHeader(&snap.writer);
    try test_board_snap.save(&board, &snap.writer);

    var fresh_pending: test_reboot.Reboot = .{};
    var fresh = test_board.Board.init(std.testing.allocator);
    defer fresh.deinit();
    fresh.reboot = &fresh_pending;
    try test_wiring.attachBlocks(&fresh, guest);
    try test_board_snap.load(&fresh, snap.written());
    try std.testing.expectEqual(@as(u32, 1), fresh.ext.vin.frames);
    try std.testing.expectEqual(@as(u16, 0x123), fresh.ext.cnecc.channels[0].reg_ead0);
    try std.testing.expectEqual(@as(u8, 0x13), fresh.ext.vreg.dcdcctl);
    try std.testing.expect(fresh.ext.flash1.write_enabled);
    try std.testing.expectEqual(board.ext.pwm_ops.ctrl, fresh.ext.pwm_ops.ctrl);
    try std.testing.expect(fresh.ext.mmpu.oad_reset);
    try std.testing.expectEqual(@as(u32, 1), fresh.ext.spmon.violations);
    try std.testing.expectEqual(@as(u32, 1), fresh.ext.watchdog1.underflows);
}
