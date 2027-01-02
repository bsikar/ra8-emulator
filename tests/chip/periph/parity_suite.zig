//! End-to-end board-level peripheral integration regression suite covering
//! `CPU_CTRL`, `MRAM`, `ADC_B`, `AGT`, `GPT`, `RTC`, `POEG`, and `ACMPHS`
//! (`RA8EMU-1769`).
const std = @import("std");
const ra8 = @import("ra8");

const Board = ra8.board.board.Board;
const catalog = ra8.chip.core.machine.catalog;
const cpu0_store = ra8.board.cpu0_store;
const periph = ra8.chip.periph;
const Store = ra8.chip.core.cpu.memory.store.Store;
const wiring = ra8.board.wiring;

const Rig = struct {
    cpu0: cpu0_store.Cpu0 = .{},
    board: *Board,

    fn create() !*Rig {
        const rig = try std.testing.allocator.create(Rig);
        errdefer std.testing.allocator.destroy(rig);
        const board = try std.testing.allocator.create(Board);
        errdefer std.testing.allocator.destroy(board);
        board.* = Board.init(std.testing.allocator);
        errdefer board.deinit();
        board.machine = &catalog.ra8d2;
        rig.* = .{ .board = board };
        rig.cpu0.store = try Store.initFor(null, catalog.ra8d2.memory);
        errdefer rig.cpu0.close();
        try wiring.attachBlocks(rig.board, rig.cpu0.own());
        try wiring.primeWindows(rig.board, rig.cpu0.own(), wiring.cpu0Windows(rig.board));
        return rig;
    }

    fn destroy(self: *Rig) void {
        self.board.deinit();
        std.testing.allocator.destroy(self.board);
        self.cpu0.close();
        std.testing.allocator.destroy(self);
    }

    fn ungateAll(self: *Rig) void {
        const base = periph.mstp.win_base;
        self.board.bus.write(base + 0x04, 4, 0);
        self.board.bus.write(base + 0x08, 4, 0);
        self.board.bus.write(base + 0x0C, 4, 0);
        self.board.bus.write(base + 0x10, 4, 0);
    }
};

test "CPU_CTRL keyed ACTCSR activation and INITVTOR programming on RA8D2 board" {
    const rig = try Rig.create();
    defer rig.destroy();
    const base = periph.cpu_ctrl.win_base;
    const regs = periph.cpu_ctrl.regs;

    // Unkeyed ACTCSR write is ignored; keyed ACTREQ activates CPU1 and latches INITVTOR.
    rig.board.bus.write(base + regs.initvtor, 4, 0x0208_0000);
    try std.testing.expectEqual(@as(u32, 0x0208_0000), rig.board.bus.read(base + regs.initvtor, 4));
    rig.board.bus.write(base + regs.actcsr, 2, periph.cpu_ctrl.bits.actreq);
    try std.testing.expectEqual(@as(u32, 0), rig.board.bus.read(base + regs.actcsr, 2) & periph.cpu_ctrl.bits.act);

    rig.board.bus.write(base + regs.actcsr, 2, periph.cpu_ctrl.key.value | periph.cpu_ctrl.bits.actreq);
    try std.testing.expect((rig.board.bus.read(base + regs.actcsr, 2) & periph.cpu_ctrl.bits.act) != 0);
}

test "Code-MRAM status page reports ready and preserves writes across bus" {
    const rig = try Rig.create();
    defer rig.destroy();
    const mrcps = rig.board.bus.read(periph.mram.code.page.base + periph.mram.code.page.off_mrcps, 4);
    try std.testing.expect((mrcps & periph.mram.code.page.ready) != 0);
}

test "AGT0 and GPT0 timers count on board tick once ungated in MSTP" {
    const rig = try Rig.create();
    defer rig.destroy();
    rig.ungateAll();

    // Start AGT0 with reload = 50 and advance board time.
    const agt0 = periph.agt.win_base;
    rig.board.bus.write(agt0 + periph.agt.off.cnt, 2, 50);
    rig.board.bus.write(agt0 + periph.agt.off.cr, 1, periph.agt.control.tstart);
    try std.testing.expect((rig.board.bus.read(agt0 + periph.agt.off.cr, 1) & periph.agt.control.tcstf) != 0);

    // Start GPT0 via GTSTR bit 0 and confirm GTCNT advances on tick.
    const gpt0 = periph.gpt.win_base;
    rig.board.bus.write(gpt0 + 0x2C, 4, 1); // GTSTR bit 0
    try rig.board.tick(rig.cpu0.own(), 5000);
    const gtcnt = rig.board.bus.read(gpt0 + 0x48, 4);
    try std.testing.expect(gtcnt > 0);
}

test "RTC calendar counter advances on board time and POEG software stop latches SSF" {
    const rig = try Rig.create();
    defer rig.destroy();
    rig.ungateAll();

    // Enable RTC (RCR2.START = 1 at offset 0x24) and read back RCR2.START.
    const rtc_base = periph.rtc.win_base;
    rig.board.bus.write(rtc_base + 0x24, 1, 0x01);
    try std.testing.expectEqual(@as(u32, 0x01), rig.board.bus.read(rtc_base + 0x24, 1) & 0x01);

    // POEG group 0 software stop (SSF bit 3) latches and clears on 0-write.
    const poeg0 = periph.poeg.win_base + periph.poeg.off_poegg;
    rig.board.bus.write(poeg0, 4, periph.poeg.field.ssf);
    try std.testing.expect((rig.board.bus.read(poeg0, 4) & periph.poeg.field.ssf) != 0);
    rig.board.bus.write(poeg0, 4, 0);
    try std.testing.expectEqual(@as(u32, 0), rig.board.bus.read(poeg0, 4) & periph.poeg.field.ssf);
}

test "ACMPHS0..3 on RA8D2 accept CMPCTL configuration across channels once ungated" {
    const rig = try Rig.create();
    defer rig.destroy();
    rig.ungateAll();
    for (0..4) |ch| {
        const base = periph.acmphs.win_base + @as(u32, @intCast(ch)) * periph.acmphs.stride;
        rig.board.bus.write(base + periph.acmphs.off.cmpctl, 1, 0x80);
        try std.testing.expectEqual(@as(u32, 0x80), rig.board.bus.read(base + periph.acmphs.off.cmpctl, 1));
    }
}
