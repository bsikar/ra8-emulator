//! RA4T1 16-bit Enhanced General PWM Timers `GPT16E0..5` (`0x4016_9000`, stride `0x100`)
//! (R01UH0999EJ0140 Rev.1.40 Ch. 20; RA8EMU-A-71, RA8EMU-1600).
//!
//! Models up-counting saw-wave and up/down triangle/complementary PWM modes with
//! `GTCCRA`/`GTCCRB` compare-match (`TCFA`/`TCFB`), `GTDTCR`/`GTDVU`/`GTDVD` dead-time,
//! `GTADTRA`/`GTADTRB` ADC trigger events, buffer transfers (`GTPBR`/`GTCCRC`/`GTCCRD`),
//! software/ELC capture, and `POEG0..3` safe/Hi-Z output shutoff.
const std = @import("std");

const chip = @import("../../../root.zig");
const ra4_events = @import("events.zig");

const poeg = chip.periph.poeg;

pub const win_base: u32 = 0x4016_9000;
pub const channel_count: usize = 6;
pub const win_size: u32 = @intCast(channel_count * 0x100);

pub const ofs = struct {
    pub const gtwp: u32 = 0x00;
    pub const gtstr: u32 = 0x04;
    pub const gtstp: u32 = 0x08;
    pub const gtclr: u32 = 0x0C;
    pub const gtcr: u32 = 0x2C;
    pub const gtuddtyc: u32 = 0x30;
    pub const gtior: u32 = 0x34;
    pub const gtintad: u32 = 0x38;
    pub const gtst: u32 = 0x3C;
    pub const gtber: u32 = 0x40;
    pub const gtcnt: u32 = 0x48;
    pub const gtccra: u32 = 0x4C;
    pub const gtccrb: u32 = 0x50;
    pub const gtccrc: u32 = 0x54;
    pub const gtccrd: u32 = 0x58;
    pub const gtpr: u32 = 0x64;
    pub const gtpbr: u32 = 0x68;
    pub const gtadtra: u32 = 0x70;
    pub const gtadtrb: u32 = 0x7C;
    pub const gtdtcr: u32 = 0x88;
    pub const gtdvu: u32 = 0x8C;
    pub const gtdvd: u32 = 0x90;
    pub const gtsos: u32 = 0x9C;
    pub const gtsotr: u32 = 0xA0;
};

pub const gtst_bit = struct {
    pub const tcfa: u32 = 1 << 0;
    pub const tcfb: u32 = 1 << 1;
    pub const tcfpo: u32 = 1 << 6;
    pub const tcfpu: u32 = 1 << 7;
    pub const tucf: u32 = 1 << 15;
    pub const adtrauf: u32 = 1 << 16;
    pub const adtrbuf: u32 = 1 << 18;
    pub const odf: u32 = 1 << 24;
};

pub const PwmOutput = struct {
    gtioca: bool = false,
    gtiocb: bool = false,
    disabled_by_poeg: bool = false,
    dead_time_active: bool = false,
};

pub const TickResult = struct {
    overflow: bool = false,
    underflow: bool = false,
    match_a: bool = false,
    match_b: bool = false,
    adc_trig_a: bool = false,
    adc_trig_b: bool = false,
};

pub const Channel = struct {
    gtwp: u32 = 0,
    gtcr: u32 = 0,
    gtuddtyc: u32 = 1,
    gtior: u32 = 0,
    gtintad: u32 = 0,
    gtst: u32 = gtst_bit.tucf,
    gtber: u32 = 0,
    gtcnt: u16 = 0,
    gtccra: u16 = 0xFFFF,
    gtccrb: u16 = 0xFFFF,
    gtccrc: u16 = 0xFFFF,
    gtccrd: u16 = 0xFFFF,
    gtpr: u16 = 0xFFFF,
    gtpbr: u16 = 0xFFFF,
    gtadtra: u16 = 0xFFFF,
    gtadtrb: u16 = 0xFFFF,
    gtdtcr: u32 = 0,
    gtdvu: u16 = 0,
    gtdvd: u16 = 0,
    gtsos: u32 = 0,
    gtsotr: u32 = 0,
    counting_down: bool = false,
    wraps: u64 = 0,
    rem_ns: u64 = 0,

    pub fn running(self: *const Channel) bool {
        return (self.gtcr & 1) != 0;
    }

    pub fn writeProtected(self: *const Channel) bool {
        return (self.gtwp & 1) != 0;
    }

    pub fn isTriangleMode(self: *const Channel) bool {
        const md: u3 = @truncate(self.gtcr >> 16);
        return md >= 4;
    }

    pub fn poegGroup(self: *const Channel) usize {
        return @intCast((self.gtintad >> 24) & 0x03);
    }

    pub fn deadTimeEnabled(self: *const Channel) bool {
        return (self.gtdtcr & 1) != 0;
    }

    /// Evaluate live GTIOCA/GTIOCB PWM levels with dead-time and POEG output shutoff.
    pub fn pwmOutput(self: *const Channel, shutoff: ?*const poeg.Poeg) PwmOutput {
        if (shutoff) |unit| {
            if (unit.groups[self.poegGroup()].disabled()) {
                return .{ .disabled_by_poeg = true };
            }
        }
        const a_high = self.gtcnt < self.gtccra;
        if (!self.deadTimeEnabled()) {
            return .{ .gtioca = a_high, .gtiocb = self.gtcnt < self.gtccrb };
        }
        const dt = if (self.counting_down) self.gtdvd else self.gtdvu;
        const lo = self.gtccra -| dt;
        const hi = @min(self.gtpr, self.gtccra +| dt);
        const in_band = self.gtcnt >= lo and self.gtcnt < hi;
        if (in_band) return .{ .dead_time_active = true };
        return .{ .gtioca = self.gtcnt < lo, .gtiocb = self.gtcnt >= hi };
    }

    pub fn captureA(self: *Channel) void {
        self.gtccra = self.gtcnt;
        self.gtst |= gtst_bit.tcfa;
    }

    pub fn captureB(self: *Channel) void {
        self.gtccrb = self.gtcnt;
        self.gtst |= gtst_bit.tcfb;
    }

    fn prescaleShift(self: *const Channel) u5 {
        const tpcs: u3 = @truncate(self.gtcr >> 24);
        return switch (tpcs) {
            0 => 0,
            1 => 2,
            2 => 4,
            3 => 6,
            4 => 8,
            5 => 10,
            else => 0,
        };
    }

    pub fn tick(self: *Channel, elapsed_ns: u64, pclkd_hz: u32) TickResult {
        if (!self.running()) return .{};
        const hz = @max(@as(u64, 1), pclkd_hz) >> self.prescaleShift();
        const scaled: u128 = @as(u128, self.rem_ns) + @as(u128, elapsed_ns) * @as(u128, @max(@as(u64, 1), hz));
        const ticks = scaled / 1_000_000_000;
        self.rem_ns = @intCast(scaled % 1_000_000_000);
        if (ticks == 0) return .{};
        if (self.isTriangleMode()) return self.stepTriangle(ticks);
        return self.stepSaw(ticks);
    }

    fn stepSaw(self: *Channel, ticks: u128) TickResult {
        var res: TickResult = .{};
        const prev: u128 = self.gtcnt;
        const period: u128 = @as(u128, self.gtpr) + 1;
        const sum = prev + ticks;
        const wrapped = sum >= period;
        const next: u16 = @intCast(sum % period);
        res.match_a = crossedUp(prev, next, self.gtccra, wrapped, self.gtpr);
        res.match_b = crossedUp(prev, next, self.gtccrb, wrapped, self.gtpr);
        res.adc_trig_a = (self.gtintad & (1 << 16)) != 0 and
            crossedUp(prev, next, self.gtadtra, wrapped, self.gtpr);
        res.adc_trig_b = (self.gtintad & (1 << 17)) != 0 and
            crossedUp(prev, next, self.gtadtrb, wrapped, self.gtpr);
        if (wrapped) {
            self.wraps +%= @truncate(sum / period);
            res.overflow = true;
            self.applyBuffers();
        }
        self.gtcnt = next;
        self.applyFlags(res);
        return res;
    }

    fn stepTriangle(self: *Channel, ticks: u128) TickResult {
        var res: TickResult = .{};
        const peak: u128 = @max(@as(u128, 1), self.gtpr);
        const full_cycle = peak * 2;
        const pos: u128 = if (self.counting_down) full_cycle - self.gtcnt else self.gtcnt;
        const end_pos = pos + ticks;
        const crossed_crest = pos < peak and end_pos >= peak;
        const wrapped_trough = end_pos >= full_cycle;
        const rem = end_pos % full_cycle;
        const next_down = rem >= peak;
        const next: u16 = @intCast(if (next_down) full_cycle - rem else rem);
        if (crossed_crest or wrapped_trough) {
            res.overflow = crossed_crest or end_pos >= full_cycle + peak;
            res.underflow = wrapped_trough;
            if (wrapped_trough) {
                self.wraps +%= @truncate(end_pos / full_cycle);
                self.applyBuffers();
            }
        }
        res.match_a = crossedTriangle(self.gtcnt, next, self.gtccra, res.overflow or res.underflow);
        res.match_b = crossedTriangle(self.gtcnt, next, self.gtccrb, res.overflow or res.underflow);
        res.adc_trig_a = (self.gtintad & (1 << 16)) != 0 and
            crossedTriangle(self.gtcnt, next, self.gtadtra, res.overflow or res.underflow);
        self.gtcnt = next;
        self.counting_down = next_down;
        if (next_down) self.gtst &= ~gtst_bit.tucf else self.gtst |= gtst_bit.tucf;
        self.applyFlags(res);
        return res;
    }

    fn applyBuffers(self: *Channel) void {
        if ((self.gtber & (1 << 0)) == 0 and (self.gtber & 0x30) != 0) {
            self.gtccra = self.gtccrc;
        }
        if ((self.gtber & (1 << 0)) == 0 and (self.gtber & 0xC0) != 0) {
            self.gtccrb = self.gtccrd;
        }
        if ((self.gtber & (1 << 0)) == 0 and (self.gtber & 0x30000) != 0) {
            self.gtpr = self.gtpbr;
        }
    }

    fn applyFlags(self: *Channel, res: TickResult) void {
        if (res.match_a) self.gtst |= gtst_bit.tcfa;
        if (res.match_b) self.gtst |= gtst_bit.tcfb;
        if (res.overflow) self.gtst |= gtst_bit.tcfpo;
        if (res.underflow) self.gtst |= gtst_bit.tcfpu;
        if (res.adc_trig_a) self.gtst |= gtst_bit.adtrauf;
        if (res.adc_trig_b) self.gtst |= gtst_bit.adtrbuf;
    }
};

fn crossedUp(prev: u128, next: u16, target: u16, wrapped: bool, gtpr: u16) bool {
    if (target > gtpr) return false;
    if (wrapped) return true;
    return target > prev and target <= next;
}

fn crossedTriangle(prev: u16, next: u16, target: u16, turned: bool) bool {
    if (turned) return true;
    const lo = @min(prev, next);
    const hi = @max(prev, next);
    return target > lo and target <= hi;
}

pub fn readReg(channels: *const [channel_count]Channel, shutoff: ?*const poeg.Poeg, idx: usize, reg: u32) u32 {
    const ch = &channels[idx];
    return switch (reg) {
        ofs.gtwp => ch.gtwp,
        ofs.gtstr => runningMask(channels),
        ofs.gtcr => ch.gtcr,
        ofs.gtuddtyc => ch.gtuddtyc,
        ofs.gtior => ch.gtior,
        ofs.gtintad => ch.gtintad,
        ofs.gtst => effectiveGtst(ch, shutoff),
        ofs.gtber => ch.gtber,
        ofs.gtcnt => ch.gtcnt,
        ofs.gtccra => ch.gtccra,
        ofs.gtccrb => ch.gtccrb,
        ofs.gtccrc => ch.gtccrc,
        ofs.gtccrd => ch.gtccrd,
        ofs.gtpr => ch.gtpr,
        ofs.gtpbr => ch.gtpbr,
        ofs.gtadtra => ch.gtadtra,
        ofs.gtadtrb => ch.gtadtrb,
        ofs.gtdtcr => ch.gtdtcr,
        ofs.gtdvu => ch.gtdvu,
        ofs.gtdvd => ch.gtdvd,
        ofs.gtsos => effectiveGtsos(ch, shutoff),
        ofs.gtsotr => ch.gtsotr,
        else => 0,
    };
}

fn effectiveGtst(ch: *const Channel, shutoff: ?*const poeg.Poeg) u32 {
    const odf: u32 = if (shutoff) |u| (if (u.groups[ch.poegGroup()].disabled()) gtst_bit.odf else 0) else 0;
    return ch.gtst | odf;
}

fn effectiveGtsos(ch: *const Channel, shutoff: ?*const poeg.Poeg) u32 {
    if (shutoff) |u| {
        if (u.groups[ch.poegGroup()].disabled()) return ch.gtsos | 0x01;
    }
    return ch.gtsos;
}

pub fn writeReg(channels: *[channel_count]Channel, idx: usize, reg: u32, value: u32) void {
    const ch = &channels[idx];
    if (reg == ofs.gtwp) {
        if ((value >> 8) == 0xA5) ch.gtwp = value & 0x01;
        return;
    }
    if (ch.writeProtected()) return;
    if (reg == ofs.gtstr or reg == ofs.gtstp or reg == ofs.gtclr) {
        writeGlobalCtrl(channels, reg, value);
        return;
    }
    writeChannelReg(ch, reg, value);
}

fn writeGlobalCtrl(channels: *[channel_count]Channel, reg: u32, mask: u32) void {
    for (channels, 0..) |*ch, i| {
        if ((mask & (@as(u32, 1) << @intCast(i))) == 0) continue;
        if (reg == ofs.gtstr) ch.gtcr |= 1;
        if (reg == ofs.gtstp) ch.gtcr &= ~@as(u32, 1);
        if (reg == ofs.gtclr) {
            ch.gtcnt = 0;
            ch.counting_down = false;
        }
    }
}

fn writeChannelReg(ch: *Channel, reg: u32, value: u32) void {
    switch (reg) {
        ofs.gtcr => ch.gtcr = value,
        ofs.gtuddtyc => ch.gtuddtyc = value,
        ofs.gtior => ch.gtior = value,
        ofs.gtintad => ch.gtintad = value,
        ofs.gtst => ch.gtst &= value,
        ofs.gtber => ch.gtber = value,
        ofs.gtcnt => ch.gtcnt = @truncate(value),
        ofs.gtccra => ch.gtccra = @truncate(value),
        ofs.gtccrb => ch.gtccrb = @truncate(value),
        ofs.gtccrc => ch.gtccrc = @truncate(value),
        ofs.gtccrd => ch.gtccrd = @truncate(value),
        ofs.gtpr => ch.gtpr = @truncate(value),
        ofs.gtpbr => ch.gtpbr = @truncate(value),
        ofs.gtadtra => ch.gtadtra = @truncate(value),
        ofs.gtadtrb => ch.gtadtrb = @truncate(value),
        ofs.gtdtcr => ch.gtdtcr = value,
        ofs.gtdvu => ch.gtdvu = @truncate(value),
        ofs.gtdvd => ch.gtdvd = @truncate(value),
        ofs.gtsotr => ch.gtsotr = value,
        else => {},
    }
}

fn runningMask(channels: *const [channel_count]Channel) u32 {
    var mask: u32 = 0;
    for (channels, 0..) |ch, i| {
        if (ch.running()) mask |= @as(u32, 1) << @intCast(i);
    }
    return mask;
}

pub fn pushEvents(due: *ra4_events.Due, idx: usize, res: TickResult) void {
    if (res.match_a) due.push(ra4_events.gptEvent(idx, 0));
    if (res.match_b) due.push(ra4_events.gptEvent(idx, 1));
    if (res.overflow) due.push(ra4_events.gptEvent(idx, 6));
    if (res.underflow) due.push(ra4_events.gptEvent(idx, 7));
    if (res.adc_trig_a) due.push(ra4_events.gptEvent(idx, 9));
    if (res.adc_trig_b) due.push(ra4_events.gptEvent(idx, 10));
}

test "GPT16E compare-match A/B, complementary PWM dead-time, and POEG shutoff" {
    var ch: Channel = .{
        .gtcr = 1,
        .gtpr = 100,
        .gtccra = 30,
        .gtccrb = 70,
        .gtdtcr = 1,
        .gtdvu = 5,
        .gtdvd = 5,
        .gtintad = (1 << 16) | (2 << 24), // ADTRAUEN + POEG group 2
        .gtadtra = 40,
    };
    const r1 = ch.tick(2_500, 20_000_000); // 50 ticks -> crosses A=30 and ADTRA=40
    try std.testing.expect(r1.match_a);
    try std.testing.expect(!r1.match_b);
    try std.testing.expect(r1.adc_trig_a);
    try std.testing.expect((ch.gtst & gtst_bit.tcfa) != 0);

    // Dead-time band [25..35): both outputs off when gtcnt=30.
    ch.gtcnt = 30;
    const dt_out = ch.pwmOutput(null);
    try std.testing.expect(dt_out.dead_time_active);
    try std.testing.expect(!dt_out.gtioca and !dt_out.gtiocb);

    // Below band (gtcnt=10): GTIOCA high, GTIOCB low.
    ch.gtcnt = 10;
    const normal_out = ch.pwmOutput(null);
    try std.testing.expect(normal_out.gtioca and !normal_out.gtiocb);

    // POEG group 2 SSF disables outputs and sets ODF in GTST.
    var p = poeg.Poeg.init();
    p.write(poeg.win_base + 2 * poeg.group_stride, 4, 0x08); // SSF
    const safe_out = ch.pwmOutput(&p);
    try std.testing.expect(safe_out.disabled_by_poeg);
    try std.testing.expect(!safe_out.gtioca and !safe_out.gtiocb);
}

test "GPT16E triangle mode counts up and down and emits overflow/underflow" {
    var ch: Channel = .{
        .gtcr = (4 << 16) | 1, // triangle-wave PWM mode 1 + CST
        .gtpr = 100,
        .gtccra = 50,
    };
    const r1 = ch.tick(7_500, 20_000_000); // 150 ticks -> crest at 100, down to 50
    try std.testing.expect(r1.overflow);
    try std.testing.expect(!r1.underflow);
    try std.testing.expect(ch.counting_down);
    try std.testing.expectEqual(@as(u16, 50), ch.gtcnt);

    const r2 = ch.tick(3_000, 20_000_000); // 60 ticks -> trough at 0, up to 10
    try std.testing.expect(r2.underflow);
    try std.testing.expect(!ch.counting_down);
    try std.testing.expectEqual(@as(u16, 10), ch.gtcnt);
}
