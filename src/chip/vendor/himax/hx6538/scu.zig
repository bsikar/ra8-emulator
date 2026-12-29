//! Himax HX6538 System Control Units (`SCU_AON`, `SCU_SB`, `SCU_LSC`).
//!
//! Models documented reset/CPUWAIT/INITSVTOR/clock-enable/IDAU registers from
//! `WE2_device_addr.h`, `hx_drv_scu_export.h`, and `libdriver.a`:
//!   - `CM55S_STATE` (AON +0x210, reset 0 = RESET; 1 = NORMAL)
//!   - `CM55S_CPUWAIT` (AON +0xD08, reset 1 = held; 0 = released)
//!   - `CM55S_INITSVTOR` / `INITNSVTOR` (AON +0xD00 / +0xD04)
//!   - `CM55M_STATE` / `CPUWAIT` / `INITSVTOR` / `INITNSVTOR`
//!   - `CM55M_IDAU` / `CM55S_IDAU` (+0x800 / +0x804, reset 1)
//!   - `PDLSC_CLKEN` (+0x040/+0x044, reset 0xFFFF), `TIMER_CLK_EN_CTRL` (SB +0x13C)
const std = @import("std");

const lanes = @import("../../../periph/lanes.zig");
const registry = @import("../../../periph/registry.zig");

pub const aon_base: u32 = 0x5610_0000;
pub const sb_base: u32 = 0x5600_6000;
const lsc_base: u32 = 0x5200_1000;
pub const size: u32 = 0x1000;

pub const aon_regs = struct {
    const pdsb_clk: u32 = 0x004;
    const pdlsc_clken0: u32 = 0x040;
    const pdlsc_clken1: u32 = 0x044;
    pub const cm55s_state: u32 = 0x210;
    pub const u55_state: u32 = 0x214;
    const cm55m_state: u32 = 0x218;
    const cm55s_por_state: u32 = 0x220;
    const cm55m_por_state: u32 = 0x228;
    const cm55m_idau: u32 = 0x800;
    const cm55s_idau: u32 = 0x804;
    const cm55m_initsvtor: u32 = 0xC00;
    const cm55m_initnsvtor: u32 = 0xC04;
    const cm55m_cpuwait: u32 = 0xC08;
    pub const cm55s_initsvtor: u32 = 0xD00;
    const cm55s_initnsvtor: u32 = 0xD04;
    pub const cm55s_cpuwait: u32 = 0xD08;
};

pub const sb_regs = struct {
    pub const timer_clk_en_ctrl: u32 = 0x13C;
};

const lsc_regs = struct {
    const cm55s_reset_mask: u32 = 0x300;
};

pub const Scu = struct {
    pdsb_clk: u32 = 0,
    pdlsc_clken0: u32 = 0x0000_FFFF,
    pdlsc_clken1: u32 = 0x0000_FFFF,
    cm55s_state: u32 = 0,
    u55_state: u32 = 1,
    cm55m_state: u32 = 1,
    cm55s_por_state: u32 = 0,
    cm55m_por_state: u32 = 1,
    cm55m_idau: u32 = 1,
    cm55s_idau: u32 = 1,
    cm55m_initsvtor: u32 = 0x1000_0000,
    cm55m_initnsvtor: u32 = 0x0000_0000,
    cm55m_cpuwait: u32 = 0,
    cm55s_initsvtor: u32 = 0x1000_0000,
    cm55s_initnsvtor: u32 = 0x0000_0000,
    cm55s_cpuwait: u32 = 1,
    timer_clk_en_ctrl: u32 = 0x0000_01FF,
    cm55s_reset_mask: u32 = 0,

    pub fn aonBlock(self: *Scu) registry.Block {
        return .{
            .name = "hx_scu_aon",
            .base = aon_base,
            .size = size,
            .context = self,
            .readFn = aonReadThunk,
            .writeFn = aonWriteThunk,
            .peekFn = aonReadThunk,
        };
    }

    pub fn sbBlock(self: *Scu) registry.Block {
        return .{
            .name = "hx_scu_sb",
            .base = sb_base,
            .size = size,
            .context = self,
            .readFn = sbReadThunk,
            .writeFn = sbWriteThunk,
            .peekFn = sbReadThunk,
        };
    }

    pub fn lscBlock(self: *Scu) registry.Block {
        return .{
            .name = "hx_scu_lsc",
            .base = lsc_base,
            .size = size,
            .context = self,
            .readFn = lscReadThunk,
            .writeFn = lscWriteThunk,
            .peekFn = lscReadThunk,
        };
    }

    /// True once CM55M sets `CM55S_STATE == 1` and clears `CM55S_CPUWAIT == 0`.
    pub fn cm55sRunning(self: *const Scu) bool {
        return (self.cm55s_state & 1) == 1 and (self.cm55s_cpuwait & 1) == 0;
    }

    /// True when `SCU_AON.U55_STATE` bit 0 selects NORMAL (not held in reset).
    pub fn u55Running(self: *const Scu) bool {
        return (self.u55_state & 1) != 0;
    }

    /// Bitmask of enabled `TIMER0..8` clocks from `SCU_SB.TIMER_CLK_EN_CTRL[8:0]`.
    pub fn timerClockMask(self: *const Scu) u9 {
        return @truncate(self.timer_clk_en_ctrl);
    }

    /// True when `TIMER<index>` clock is enabled in `SCU_SB.TIMER_CLK_EN_CTRL`.
    pub fn timerClockEnabled(self: *const Scu, index: usize) bool {
        if (index >= 9) return false;
        return ((self.timer_clk_en_ctrl >> @intCast(index)) & 1) != 0;
    }

    fn readAon(self: *const Scu, offset: u32) u32 {
        return switch (offset) {
            aon_regs.pdsb_clk => self.pdsb_clk,
            aon_regs.pdlsc_clken0 => self.pdlsc_clken0,
            aon_regs.pdlsc_clken1 => self.pdlsc_clken1,
            aon_regs.cm55s_state => self.cm55s_state,
            aon_regs.u55_state => self.u55_state,
            aon_regs.cm55m_state => self.cm55m_state,
            aon_regs.cm55s_por_state => self.cm55s_por_state,
            aon_regs.cm55m_por_state => self.cm55m_por_state,
            aon_regs.cm55m_idau => self.cm55m_idau,
            aon_regs.cm55s_idau => self.cm55s_idau,
            aon_regs.cm55m_initsvtor => self.cm55m_initsvtor,
            aon_regs.cm55m_initnsvtor => self.cm55m_initnsvtor,
            aon_regs.cm55m_cpuwait => self.cm55m_cpuwait,
            aon_regs.cm55s_initsvtor => self.cm55s_initsvtor,
            aon_regs.cm55s_initnsvtor => self.cm55s_initnsvtor,
            aon_regs.cm55s_cpuwait => self.cm55s_cpuwait,
            else => 0,
        };
    }

    fn writeAon(self: *Scu, offset: u32, value: u32) void {
        switch (offset) {
            aon_regs.pdsb_clk => self.pdsb_clk = value,
            aon_regs.pdlsc_clken0 => self.pdlsc_clken0 = value,
            aon_regs.pdlsc_clken1 => self.pdlsc_clken1 = value,
            aon_regs.cm55s_state => self.cm55s_state = value & 1,
            aon_regs.u55_state => self.u55_state = value,
            aon_regs.cm55m_state => self.cm55m_state = value & 1,
            aon_regs.cm55s_por_state => self.cm55s_por_state = value & 1,
            aon_regs.cm55m_por_state => self.cm55m_por_state = value & 1,
            aon_regs.cm55m_idau => self.cm55m_idau = value,
            aon_regs.cm55s_idau => self.cm55s_idau = value,
            aon_regs.cm55m_initsvtor => self.cm55m_initsvtor = value,
            aon_regs.cm55m_initnsvtor => self.cm55m_initnsvtor = value,
            aon_regs.cm55m_cpuwait => self.cm55m_cpuwait = value & 1,
            aon_regs.cm55s_initsvtor => self.cm55s_initsvtor = value,
            aon_regs.cm55s_initnsvtor => self.cm55s_initnsvtor = value,
            aon_regs.cm55s_cpuwait => self.cm55s_cpuwait = value & 1,
            else => {},
        }
    }

    fn readSb(self: *const Scu, offset: u32) u32 {
        return if (offset == sb_regs.timer_clk_en_ctrl) self.timer_clk_en_ctrl else 0;
    }

    fn writeSb(self: *Scu, offset: u32, value: u32) void {
        if (offset == sb_regs.timer_clk_en_ctrl) self.timer_clk_en_ctrl = value;
    }

    fn readLsc(self: *const Scu, offset: u32) u32 {
        return if (offset == lsc_regs.cm55s_reset_mask) self.cm55s_reset_mask & 1 else 0;
    }

    fn writeLsc(self: *Scu, offset: u32, value: u32) void {
        if (offset == lsc_regs.cm55s_reset_mask) self.cm55s_reset_mask = value & 1;
    }
};

fn offsetIn(address: u32, base: u32) ?u32 {
    if (address < base or address - base >= size) return null;
    return address - base;
}

fn aonReadThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *const Scu = @ptrCast(@alignCast(context));
    const off = offsetIn(address, aon_base) orelse return 0;
    return lanes.part(self.readAon(lanes.word(off)), lanes.lane(off), width);
}

fn aonWriteThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Scu = @ptrCast(@alignCast(context));
    const off = offsetIn(address, aon_base) orelse return;
    const woff = lanes.word(off);
    self.writeAon(woff, lanes.merge(self.readAon(woff), lanes.lane(off), width, value));
}

fn sbReadThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *const Scu = @ptrCast(@alignCast(context));
    const off = offsetIn(address, sb_base) orelse return 0;
    return lanes.part(self.readSb(lanes.word(off)), lanes.lane(off), width);
}

fn sbWriteThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Scu = @ptrCast(@alignCast(context));
    const off = offsetIn(address, sb_base) orelse return;
    const woff = lanes.word(off);
    self.writeSb(woff, lanes.merge(self.readSb(woff), lanes.lane(off), width, value));
}

fn lscReadThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *const Scu = @ptrCast(@alignCast(context));
    const off = offsetIn(address, lsc_base) orelse return 0;
    return lanes.part(self.readLsc(lanes.word(off)), lanes.lane(off), width);
}

fn lscWriteThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Scu = @ptrCast(@alignCast(context));
    const off = offsetIn(address, lsc_base) orelse return;
    const woff = lanes.word(off);
    self.writeLsc(woff, lanes.merge(self.readLsc(woff), lanes.lane(off), width, value));
}

const scu = @This();

test "SCU defaults keep CM55S held in reset/CPUWAIT until both gates release" {
    var unit: scu.Scu = .{};
    try std.testing.expectEqual(@as(u32, 0), unit.readAon(scu.aon_regs.cm55s_state));
    try std.testing.expectEqual(@as(u32, 1), unit.readAon(scu.aon_regs.cm55s_cpuwait));
    try std.testing.expectEqual(@as(u32, 1), unit.readAon(scu.aon_regs.cm55m_state));
    try std.testing.expectEqual(@as(u32, 0), unit.readAon(scu.aon_regs.cm55m_cpuwait));
    try std.testing.expect(!unit.cm55sRunning());

    unit.writeAon(scu.aon_regs.cm55s_initsvtor, 0x3401_0000);
    unit.writeAon(scu.aon_regs.cm55s_state, 1);
    try std.testing.expect(!unit.cm55sRunning()); // CPUWAIT still asserted
    unit.writeAon(scu.aon_regs.cm55s_cpuwait, 0);
    try std.testing.expect(unit.cm55sRunning());
    try std.testing.expectEqual(@as(u32, 0x3401_0000), unit.readAon(scu.aon_regs.cm55s_initsvtor));
}

test "SCU_SB timer clock control and SCU_LSC CM55S reset mask retain written fields" {
    var unit: scu.Scu = .{};
    unit.writeSb(scu.sb_regs.timer_clk_en_ctrl, 0x0000_01FF);
    try std.testing.expectEqual(@as(u32, 0x0000_01FF), unit.readSb(scu.sb_regs.timer_clk_en_ctrl));
    unit.writeLsc(scu.lsc_regs.cm55s_reset_mask, 1);
    try std.testing.expectEqual(@as(u32, 1), unit.readLsc(scu.lsc_regs.cm55s_reset_mask));
}

test "SCU block thunks support subword RMW and ignore out-of-window addresses without underflow" {
    var unit: scu.Scu = .{};
    const aon = unit.aonBlock();
    const sb = unit.sbBlock();
    const lsc = unit.lscBlock();

    // Narrow halfword/byte writes merge into VTOR and SB/LSC registers.
    aon.writeFn(aon.context, scu.aon_base + scu.aon_regs.cm55s_initsvtor, 2, 0x3456);
    aon.writeFn(aon.context, scu.aon_base + scu.aon_regs.cm55s_initsvtor + 2, 2, 0x1200);
    try std.testing.expectEqual(@as(u32, 0x1200_3456), aon.peekFn.?(aon.context, scu.aon_base + scu.aon_regs.cm55s_initsvtor, 4));

    sb.writeFn(sb.context, scu.sb_base + scu.sb_regs.timer_clk_en_ctrl, 1, 0xAB);
    try std.testing.expectEqual(@as(u32, 0x01AB), sb.peekFn.?(sb.context, scu.sb_base + scu.sb_regs.timer_clk_en_ctrl, 4));
    lsc.writeFn(lsc.context, scu.lsc_base + scu.lsc_regs.cm55s_reset_mask, 1, 0xFF);
    try std.testing.expectEqual(@as(u32, 1), lsc.peekFn.?(lsc.context, scu.lsc_base + scu.lsc_regs.cm55s_reset_mask, 4));

    // Addresses below base or past base+size return 0 and never underflow panic.
    try std.testing.expectEqual(@as(u32, 0), aon.readFn(aon.context, 0, 4));
    try std.testing.expectEqual(@as(u32, 0), aon.readFn(aon.context, scu.aon_base + scu.size, 4));
    aon.writeFn(aon.context, scu.aon_base - 4, 4, 0xDEAD_BEEF);
    try std.testing.expectEqual(@as(u32, 0), sb.readFn(sb.context, scu.sb_base - 4, 4));
    sb.writeFn(sb.context, scu.sb_base + scu.size, 4, 0xFF);
    try std.testing.expectEqual(@as(u32, 0), lsc.readFn(lsc.context, scu.lsc_base - 4, 4));
    lsc.writeFn(lsc.context, scu.lsc_base + scu.size, 4, 0xFF);
}

test "SCU AON enforces 1-bit masks on state/por/cpuwait and retains full 32-bit VTOR/IDAU/CLKEN" {
    var unit: scu.Scu = .{};
    unit.writeAon(scu.aon_regs.cm55s_state, 0xFFFF_FFFE);
    try std.testing.expectEqual(@as(u32, 0), unit.readAon(scu.aon_regs.cm55s_state));
    unit.writeAon(scu.aon_regs.cm55m_por_state, 0xFFFF_FFFD);
    try std.testing.expectEqual(@as(u32, 1), unit.readAon(scu.aon_regs.cm55m_por_state));
    unit.writeAon(scu.aon_regs.cm55m_cpuwait, 0xFFFF_FFFF);
    try std.testing.expectEqual(@as(u32, 1), unit.readAon(scu.aon_regs.cm55m_cpuwait));

    unit.writeAon(scu.aon_regs.pdsb_clk, 0x1122_3344);
    unit.writeAon(scu.aon_regs.pdlsc_clken0, 0x5566_7788);
    unit.writeAon(scu.aon_regs.pdlsc_clken1, 0x99AA_BBCC);
    unit.writeAon(scu.aon_regs.u55_state, 0x0000_0003);
    unit.writeAon(scu.aon_regs.cm55m_idau, 0);
    unit.writeAon(scu.aon_regs.cm55s_idau, 0);
    unit.writeAon(scu.aon_regs.cm55m_initnsvtor, 0x2000_0000);
    unit.writeAon(scu.aon_regs.cm55s_initnsvtor, 0x2400_0000);

    try std.testing.expectEqual(@as(u32, 0x1122_3344), unit.readAon(scu.aon_regs.pdsb_clk));
    try std.testing.expectEqual(@as(u32, 0x5566_7788), unit.readAon(scu.aon_regs.pdlsc_clken0));
    try std.testing.expectEqual(@as(u32, 0x99AA_BBCC), unit.readAon(scu.aon_regs.pdlsc_clken1));
    try std.testing.expectEqual(@as(u32, 0x0000_0003), unit.readAon(scu.aon_regs.u55_state));
    try std.testing.expectEqual(@as(u32, 0), unit.readAon(scu.aon_regs.cm55m_idau));
    try std.testing.expectEqual(@as(u32, 0x2000_0000), unit.readAon(scu.aon_regs.cm55m_initnsvtor));
    try std.testing.expectEqual(@as(u32, 0x2400_0000), unit.readAon(scu.aon_regs.cm55s_initnsvtor));
}

test "SCU cm55sRunning tracks release and re-gating transitions" {
    var unit: scu.Scu = .{};
    try std.testing.expect(!unit.cm55sRunning());
    unit.writeAon(scu.aon_regs.cm55s_cpuwait, 0);
    try std.testing.expect(!unit.cm55sRunning());
    unit.writeAon(scu.aon_regs.cm55s_state, 1);
    try std.testing.expect(unit.cm55sRunning());
    unit.writeAon(scu.aon_regs.cm55s_cpuwait, 1);
    try std.testing.expect(!unit.cm55sRunning());
    unit.writeAon(scu.aon_regs.cm55s_cpuwait, 0);
    unit.writeAon(scu.aon_regs.cm55s_state, 0);
    try std.testing.expect(!unit.cm55sRunning());
}

test "SCU unmapped offsets read zero across AON, SB, and LSC" {
    var unit: scu.Scu = .{};
    unit.writeAon(0xFFC, 0xDEAD_BEEF);
    unit.writeSb(0xFFC, 0xDEAD_BEEF);
    unit.writeLsc(0xFFC, 0xDEAD_BEEF);
    try std.testing.expectEqual(@as(u32, 0), unit.readAon(0xFFC));
    try std.testing.expectEqual(@as(u32, 0), unit.readSb(0xFFC));
    try std.testing.expectEqual(@as(u32, 0), unit.readLsc(0xFFC));
}

test "SCU exposes u55Running and timerClockMask gating queries" {
    var unit: scu.Scu = .{};
    try std.testing.expect(unit.u55Running());
    try std.testing.expectEqual(@as(u9, 0x1FF), unit.timerClockMask());
    try std.testing.expect(unit.timerClockEnabled(0));
    try std.testing.expect(unit.timerClockEnabled(8));
    try std.testing.expect(!unit.timerClockEnabled(9));

    unit.writeAon(scu.aon_regs.u55_state, 0);
    try std.testing.expect(!unit.u55Running());
    unit.writeAon(scu.aon_regs.u55_state, 1);
    try std.testing.expect(unit.u55Running());

    unit.writeSb(scu.sb_regs.timer_clk_en_ctrl, 0x0000_0005);
    try std.testing.expect(unit.timerClockEnabled(0));
    try std.testing.expect(!unit.timerClockEnabled(1));
    try std.testing.expect(unit.timerClockEnabled(2));
}
