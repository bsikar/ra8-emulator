//! CNECC0/1 CANFD Message RAM ECC controllers at 0x4036_F200 / 0x4036_F300
//! (HUM Ch 42, ra8_hal/regs/cnecc.zig, ra8_hal/internal/cnecc.zig).
//!
//! Each instance exposes EC710CTL (+0x00), EC710TMC (+0x04), EC710TED (+0x0C),
//! and EC710EAD0 (+0x10). Writing EC710CTL.ECERVF requires EMCA=01b (0x4000);
//! writing EC710TMC.ECTMCE requires ETMA=10b (0x8000). Error status flags clear
//! via ECER1C/ECER2C or by disabling ECERVF.
const std = @import("std");

const lanes = @import("lanes.zig");
const periph = @import("registry.zig");

const chip_root = @import("../root.zig");

pub const win_base_0: u32 = 0x4036_F200;
pub const win_base_1: u32 = 0x4036_F300;
pub const stride: u32 = 0x100;
pub const win_span: u32 = 0x20;
pub const instance_count: usize = 2;

pub const off = struct {
    pub const ctl: u32 = 0x00;
    pub const tmc: u32 = 0x04;
    pub const ted: u32 = 0x0C;
    pub const ead0: u32 = 0x10;
};

pub const ctl = struct {
    pub const ecemf: u32 = 0x0000_0001;
    pub const ecer1f: u32 = 0x0000_0002;
    pub const ecer2f: u32 = 0x0000_0004;
    pub const ec1edic: u32 = 0x0000_0008;
    pub const ec2edic: u32 = 0x0000_0010;
    pub const ec1ecp: u32 = 0x0000_0020;
    pub const ecervf: u32 = 0x0000_0040;
    pub const ecer1c: u32 = 0x0000_0200;
    pub const ecer2c: u32 = 0x0000_0400;
    pub const ecovff: u32 = 0x0000_0800;
    pub const emca_mask: u32 = 0x0000_C000;
    pub const emca_unlock: u32 = 0x0000_4000;
    pub const ecsedf0: u32 = 0x0001_0000;
    pub const ecdedf0: u32 = 0x0002_0000;
    pub const clear_all: u32 = ecer1c | ecer2c;
    pub const config_bits: u32 = ec1edic | ec2edic | ec1ecp;
    pub const status_all: u32 = ecemf | ecer1f | ecer2f | ecovff | ecsedf0 | ecdedf0;
    /// Hardware reset value (HUM Ch 42.2.1): EC1ECP = 1.
    pub const reset_value: u32 = ec1ecp;
};

pub const tmc = struct {
    pub const ecdcs: u16 = 0x0002;
    pub const ectmce: u16 = 0x0080;
    pub const etma_mask: u16 = 0xC000;
    pub const etma_unlock: u16 = 0x8000;
};

pub const ead_mask: u32 = 0x0000_03FF;

pub const Channel = struct {
    /// Stored control + status bits (write-only key and clear bits never retained).
    reg_ctl: u32 = ctl.reset_value,
    /// Stored EC710TMC bits (ECTMCE and ECDCS; ETMA reads 0).
    reg_tmc: u16 = 0,
    /// Stored EC710TED substitute word (reads 0 while ECTMCE == 0).
    reg_ted: u32 = 0,
    /// Captured 10-bit error address in EC710EAD0.
    reg_ead0: u16 = 0,

    one_bit_errors: u32 = 0,
    two_bit_errors: u32 = 0,
    overflows: u32 = 0,
    clears: u32 = 0,
    rejected_keys: u32 = 0,

    pub fn quiet(self: *const Channel) bool {
        return self.reg_ctl == ctl.reset_value and self.reg_tmc == 0 and
            self.reg_ted == 0 and self.reg_ead0 == 0 and
            self.one_bit_errors == 0 and self.two_bit_errors == 0 and
            self.clears == 0 and self.rejected_keys == 0;
    }

    pub fn judgmentEnabled(self: *const Channel) bool {
        return self.reg_ctl & ctl.ecervf != 0;
    }

    pub fn testModeEnabled(self: *const Channel) bool {
        return self.reg_tmc & tmc.ectmce != 0;
    }

    /// Latch a 1-bit or 2-bit ECC error at `ram_addr` per HUM Ch 42.2.1 & 42.2.4.
    pub fn injectError(self: *Channel, is_2bit: bool, ram_addr: u16) bool {
        if (!self.judgmentEnabled()) return false;
        const addr: u16 = ram_addr & @as(u16, ead_mask);
        const already_1b = self.reg_ctl & ctl.ecsedf0 != 0;
        const already_2b = self.reg_ctl & ctl.ecdedf0 != 0;
        self.reg_ctl |= ctl.ecemf;
        if (is_2bit) {
            self.two_bit_errors +%= 1;
            self.reg_ctl |= ctl.ecer2f;
            self.capture2Bit(addr, already_1b, already_2b);
        } else {
            self.one_bit_errors +%= 1;
            self.reg_ctl |= ctl.ecer1f;
            self.capture1Bit(addr, already_1b, already_2b);
        }
        return true;
    }

    fn capture2Bit(self: *Channel, addr: u16, already_1b: bool, already_2b: bool) void {
        if (!already_1b and !already_2b) {
            self.reg_ead0 = addr;
            self.reg_ctl |= ctl.ecdedf0;
            return;
        }
        // HUM Ch 42.2.4: 2-bit overwrites a captured 1-bit address without setting ECDEDF0.
        if (already_1b and !already_2b) self.reg_ead0 = addr;
        self.reg_ctl |= ctl.ecovff;
        self.overflows +%= 1;
    }

    fn capture1Bit(self: *Channel, addr: u16, already_1b: bool, already_2b: bool) void {
        if (!already_1b and !already_2b) {
            self.reg_ead0 = addr;
            self.reg_ctl |= ctl.ecsedf0;
            return;
        }
        self.reg_ctl |= ctl.ecovff;
        self.overflows +%= 1;
    }

    /// True if an enabled 1-bit or 2-bit error interrupt is asserted.
    pub fn irqPending(self: *const Channel) bool {
        const hit1 = (self.reg_ctl & ctl.ecer1f != 0) and (self.reg_ctl & ctl.ec1edic != 0);
        const hit2 = (self.reg_ctl & ctl.ecer2f != 0) and (self.reg_ctl & ctl.ec2edic != 0);
        return hit1 or hit2;
    }

    pub fn read(self: *const Channel, offset: u32, width: u3) u32 {
        if (width == 0 or offset >= win_span) return 0;
        const word: u32 = switch (lanes.word(offset)) {
            off.ctl => self.reg_ctl,
            off.tmc => self.reg_tmc,
            off.ted => if (self.testModeEnabled()) self.reg_ted else 0,
            off.ead0 => self.reg_ead0,
            else => 0,
        };
        return lanes.part(word, lanes.lane(offset), width);
    }

    pub fn write(self: *Channel, offset: u32, width: u3, value: u32) void {
        if (width == 0 or offset >= win_span) return;
        const aligned = lanes.word(offset);
        const lane = lanes.lane(offset);
        switch (aligned) {
            off.ctl => self.writeCtl(lanes.merge(self.reg_ctl, lane, width, value), lanes.merge(0, lane, width, value)),
            off.tmc => self.writeTmc(@truncate(lanes.merge(self.reg_tmc, lane, width, value))),
            off.ted => self.reg_ted = lanes.merge(self.reg_ted, lane, width, value),
            else => {},
        }
    }

    fn writeCtl(self: *Channel, merged: u32, raw_lane: u32) void {
        const clear_bits = raw_lane & ctl.clear_all;
        if (clear_bits != 0) self.applyClear(clear_bits);
        const unlocked = (raw_lane & ctl.emca_mask) == ctl.emca_unlock;
        const pure_clear = clear_bits != 0 and (raw_lane & ~ctl.clear_all) == 0;
        if (!pure_clear) {
            self.reg_ctl = (self.reg_ctl & ~ctl.config_bits) | (merged & ctl.config_bits);
        }
        const want_ecervf = merged & ctl.ecervf;
        const cur_ecervf = self.reg_ctl & ctl.ecervf;
        if (unlocked) {
            self.reg_ctl = (self.reg_ctl & ~ctl.ecervf) | want_ecervf;
            if (want_ecervf == 0) self.clearAllFlags();
        } else if (!pure_clear and want_ecervf != cur_ecervf) {
            self.rejected_keys +%= 1;
        }
    }

    fn applyClear(self: *Channel, clear_bits: u32) void {
        self.clears +%= 1;
        if (clear_bits & ctl.ecer1c != 0) {
            self.reg_ctl &= ~(ctl.ecer1f | ctl.ecsedf0);
        }
        if (clear_bits & ctl.ecer2c != 0) {
            self.reg_ctl &= ~(ctl.ecer2f | ctl.ecdedf0);
        }
        if ((clear_bits & ctl.clear_all) == ctl.clear_all) {
            self.reg_ctl &= ~ctl.ecovff;
        }
        if (self.reg_ctl & (ctl.ecer1f | ctl.ecer2f) == 0) {
            self.reg_ctl &= ~(ctl.ecemf | ctl.ecovff);
            self.reg_ead0 = 0;
        }
    }

    fn clearAllFlags(self: *Channel) void {
        self.reg_ctl &= ~ctl.status_all;
        self.reg_ead0 = 0;
    }

    fn writeTmc(self: *Channel, val: u16) void {
        const unlocked = (val & tmc.etma_mask) == tmc.etma_unlock;
        if (unlocked) {
            const want_tmce = val & tmc.ectmce;
            self.reg_tmc = (self.reg_tmc & ~tmc.ectmce) | want_tmce;
            if (want_tmce == 0) self.reg_tmc &= ~tmc.ecdcs;
        } else if ((val & tmc.ectmce) != (self.reg_tmc & tmc.ectmce)) {
            self.rejected_keys +%= 1;
        }
        if (self.testModeEnabled()) {
            self.reg_tmc = (self.reg_tmc & ~tmc.ecdcs) | (val & tmc.ecdcs);
        }
    }
};

pub const Cnecc = struct {
    channels: [instance_count]Channel = .{ .{}, .{} },

    pub fn init() Cnecc {
        return .{};
    }

    pub fn quiet(self: *const Cnecc) bool {
        return self.channels[0].quiet() and self.channels[1].quiet();
    }

    pub fn baseOf(which: u1) u32 {
        return if (which == 0) win_base_0 else win_base_1;
    }

    pub fn read(self: *const Cnecc, which: u1, address: u32, width: u3) u32 {
        return self.channels[which].read(address -% baseOf(which), width);
    }

    pub fn write(self: *Cnecc, which: u1, address: u32, width: u3, value: u32) void {
        self.channels[which].write(address -% baseOf(which), width, value);
    }

    pub fn block(self: *Cnecc, which: u1) periph.Block {
        return .{
            .name = if (which == 0) "CNECC0" else "CNECC1",
            .base = baseOf(which),
            .size = win_span,
            .context = self,
            .readFn = if (which == 0) read0Thunk else read1Thunk,
            .writeFn = if (which == 0) write0Thunk else write1Thunk,
            .peekFn = if (which == 0) read0Thunk else read1Thunk,
        };
    }
};

fn read0Thunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *const Cnecc = @ptrCast(@alignCast(context));
    return self.read(0, address, width);
}

fn write0Thunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Cnecc = @ptrCast(@alignCast(context));
    self.write(0, address, width, value);
}

fn read1Thunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *const Cnecc = @ptrCast(@alignCast(context));
    return self.read(1, address, width);
}

fn write1Thunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Cnecc = @ptrCast(@alignCast(context));
    self.write(1, address, width, value);
}

const cnecc = @This();
const TestBus = chip_root.periph.registry.Bus;

test "CNECC0/1 enforce EMCA and ETMA keys and match ra8_hal apply/inject sequences" {
    var bus = TestBus.init(std.testing.allocator);
    defer bus.deinit();
    var unit = cnecc.Cnecc.init();
    try bus.add(unit.block(0));
    try bus.add(unit.block(1));

    try std.testing.expectEqual(ctl.reset_value, bus.read(win_base_0 + off.ctl, 4));

    bus.write(win_base_0 + off.ctl, 4, ctl.ecervf | ctl.ec1edic);
    try std.testing.expectEqual(@as(u32, 0), bus.read(win_base_0 + off.ctl, 4) & ctl.ecervf);
    try std.testing.expectEqual(@as(u32, 1), unit.channels[0].rejected_keys);

    bus.write(win_base_1 + off.ctl, 4, ctl.clear_all);
    bus.write(win_base_1 + off.ctl, 4, ctl.emca_unlock | ctl.ec2edic | ctl.ecervf);
    bus.write(win_base_1 + off.tmc, 2, tmc.etma_unlock);
    try std.testing.expectEqual(ctl.ec2edic | ctl.ecervf, bus.read(win_base_1 + off.ctl, 4));
    try std.testing.expect(unit.channels[1].judgmentEnabled());

    bus.write(win_base_1 + off.tmc, 2, tmc.etma_unlock);
    bus.write(win_base_1 + off.ted, 4, 0xDEAD_BEEF);
    try std.testing.expectEqual(@as(u32, 0), bus.read(win_base_1 + off.ted, 4));
    bus.write(win_base_1 + off.tmc, 2, tmc.etma_unlock | tmc.ectmce);
    bus.write(win_base_1 + off.tmc, 2, tmc.etma_unlock | tmc.ectmce | tmc.ecdcs);
    try std.testing.expectEqual(@as(u32, tmc.ectmce | tmc.ecdcs), bus.read(win_base_1 + off.tmc, 2));
    try std.testing.expectEqual(@as(u32, 0xDEAD_BEEF), bus.read(win_base_1 + off.ted, 4));

    bus.write(win_base_1 + off.tmc, 2, tmc.etma_unlock);
    try std.testing.expectEqual(@as(u32, 0), bus.read(win_base_1 + off.tmc, 2));
    try std.testing.expectEqual(@as(u32, 0), bus.read(win_base_1 + off.ted, 4));
}

test "CNECC error injection latches flags, address, overflow, and pure clear preserves IRQ enables" {
    var unit = cnecc.Cnecc.init();
    unit.write(0, win_base_0 + off.ctl, 4, ctl.emca_unlock | ctl.ec1edic | ctl.ec2edic | ctl.ecervf);
    try std.testing.expect(unit.channels[0].injectError(false, 0x2AB));
    try std.testing.expect(unit.channels[0].irqPending());
    const c1 = unit.read(0, win_base_0 + off.ctl, 4);
    try std.testing.expect(c1 & ctl.ecemf != 0 and c1 & ctl.ecer1f != 0 and c1 & ctl.ecsedf0 != 0);
    try std.testing.expectEqual(@as(u32, 0x2AB), unit.read(0, win_base_0 + off.ead0, 4));

    try std.testing.expect(unit.channels[0].injectError(true, 0x155));
    const c2 = unit.read(0, win_base_0 + off.ctl, 4);
    try std.testing.expect(c2 & ctl.ecer2f != 0 and c2 & ctl.ecovff != 0);
    try std.testing.expectEqual(@as(u32, 0x155), unit.read(0, win_base_0 + off.ead0, 4));

    unit.write(0, win_base_0 + off.ctl, 4, ctl.clear_all);
    try std.testing.expectEqual(ctl.ec1edic | ctl.ec2edic | ctl.ecervf, unit.read(0, win_base_0 + off.ctl, 4));
    try std.testing.expectEqual(@as(u32, 0), unit.read(0, win_base_0 + off.ead0, 4));
}
