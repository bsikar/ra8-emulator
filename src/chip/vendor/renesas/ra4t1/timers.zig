//! RA4T1 Timers: `GPT16E0..5` (`0x4016_9000`, stride `0x100`) and
//! `AGT0..1` (`0x400E_8000`, stride `0x100`)
//! (R01UH0999EJ0140 Rev.1.40 Ch. 20 & Ch. 21; RA8EMU-A-71, RA8EMU-1600).
const std = @import("std");

const chip = @import("../../../root.zig");
pub const gpt = @import("gpt.zig");
const ra4_events = @import("events.zig");

const poeg = chip.periph.poeg;
const registry = chip.periph.registry;

const gpt_base = gpt.win_base;
const gpt_channels = gpt.channel_count;
const gpt_size = gpt.win_size;

pub const agt_base: u32 = 0x400E_8000;
const agt_channels: usize = 2;
const agt_size: u32 = @intCast(agt_channels * 0x100);

pub const Due = ra4_events.Due;
pub const GptChannel = gpt.Channel;
pub const gpt_ofs = gpt.ofs;

const agt_ofs = struct {
    pub const agt: u32 = 0x00;
    pub const agtcma: u32 = 0x02;
    pub const agtcmb: u32 = 0x04;
    pub const agtcr: u32 = 0x08;
    const agtmr1: u32 = 0x09;
    const agtmr2: u32 = 0x0A;
    const agtioc: u32 = 0x0B;
    pub const agtcmsr: u32 = 0x0C;
    const agtiosel: u32 = 0x0D;
};

pub const AgtTickResult = struct {
    underflow: bool = false,
    match_a: bool = false,
    match_b: bool = false,
};

pub const AgtChannel = struct {
    agt: u16 = 0xFFFF,
    reload: u16 = 0xFFFF,
    agtcma: u16 = 0xFFFF,
    agtcmb: u16 = 0xFFFF,
    agtcr: u8 = 0,
    agtmr1: u8 = 0,
    agtmr2: u8 = 0,
    agtioc: u8 = 0,
    agtcmsr: u8 = 0,
    agtiosel: u8 = 0,
    underflows: u64 = 0,
    rem_ns: u64 = 0,

    pub fn running(self: *const AgtChannel) bool {
        return (self.agtcr & 0x01) != 0;
    }

    pub fn tick(self: *AgtChannel, elapsed_ns: u64, pclkb_hz: u32) AgtTickResult {
        if (!self.running()) return .{};
        const src_hz = self.sourceHz(pclkb_hz);
        const scaled: u128 = @as(u128, self.rem_ns) + @as(u128, elapsed_ns) * @as(u128, src_hz);
        const ticks: u128 = scaled / 1_000_000_000;
        self.rem_ns = @intCast(scaled % 1_000_000_000);
        if (ticks == 0) return .{};
        return self.stepDown(ticks);
    }

    fn stepDown(self: *AgtChannel, ticks: u128) AgtTickResult {
        var res: AgtTickResult = .{};
        const prev = self.agt;
        const period: u128 = @as(u128, self.reload) + 1;
        const underflowed = ticks > prev;
        const next: u16 = if (!underflowed)
            prev - @as(u16, @intCast(ticks))
        else blk: {
            const past: u128 = ticks - @as(u128, prev) - 1;
            self.underflows +%= @truncate(1 + (past / period));
            break :blk @intCast(self.reload - @as(u16, @intCast(past % period)));
        };
        res.underflow = underflowed;
        res.match_a = (self.agtcmsr & 0x01) != 0 and crossedDown(prev, next, self.agtcma, underflowed, self.reload);
        res.match_b = (self.agtcmsr & 0x10) != 0 and crossedDown(prev, next, self.agtcmb, underflowed, self.reload);
        self.agt = next;
        if (res.underflow) self.agtcr |= 1 << 5; // TUNDF
        if (res.match_a) self.agtcr |= 1 << 6; // TCMAF
        if (res.match_b) self.agtcr |= 1 << 7; // TCMBF
        return res;
    }

    fn sourceHz(self: *const AgtChannel, pclkb_hz: u32) u64 {
        const tck: u3 = @truncate((self.agtmr1 >> 4) & 0x07);
        const base_hz: u64 = switch (tck) {
            0 => @max(@as(u64, 1), pclkb_hz),
            1 => @max(@as(u64, 1), pclkb_hz / 8),
            3 => @max(@as(u64, 1), pclkb_hz / 2),
            4, 6 => 32_768,
            else => @max(@as(u64, 1), pclkb_hz),
        };
        const cks: u3 = @truncate(self.agtmr2 & 0x07);
        return @max(@as(u64, 1), base_hz >> cks);
    }
};

fn crossedDown(prev: u16, next: u16, target: u16, underflowed: bool, reload: u16) bool {
    if (target > reload) return false;
    if (underflowed) return true;
    return target < prev and target >= next;
}

pub const Timers = struct {
    gpt: [gpt_channels]GptChannel = @splat(.{}),
    agt: [agt_channels]AgtChannel = @splat(.{}),
    due: Due = .{},
    shutoff: ?*const poeg.Poeg = null,

    pub fn init() Timers {
        return .{};
    }

    pub fn gptBlock(self: *Timers) registry.Block {
        return .{
            .name = "RA4T1 GPT16E",
            .base = gpt_base,
            .size = gpt_size,
            .context = self,
            .readFn = readGptThunk,
            .writeFn = writeGptThunk,
            .peekFn = readGptThunk,
        };
    }

    pub fn agtBlock(self: *Timers) registry.Block {
        return .{
            .name = "RA4T1 AGT",
            .base = agt_base,
            .size = agt_size,
            .context = self,
            .readFn = readAgtThunk,
            .writeFn = writeAgtThunk,
            .peekFn = readAgtThunk,
        };
    }

    pub fn tick(self: *Timers, elapsed_ns: u64, pclkd_hz: u32, pclkb_hz: u32) void {
        for (&self.gpt, 0..) |*ch, idx| {
            const res = ch.tick(elapsed_ns, pclkd_hz);
            gpt.pushEvents(&self.due, idx, res);
        }
        for (&self.agt, 0..) |*ch, idx| {
            const res = ch.tick(elapsed_ns, pclkb_hz);
            if (res.underflow) self.due.push(ra4_events.agtEvent(idx, 0));
            if (res.match_a) self.due.push(ra4_events.agtEvent(idx, 1));
            if (res.match_b) self.due.push(ra4_events.agtEvent(idx, 2));
        }
    }

    pub fn takeEvents(self: *Timers) Due {
        return self.due.take();
    }

    fn readGptThunk(ctx: *anyopaque, address: u32, width: u3) u32 {
        const self: *const Timers = @ptrCast(@alignCast(ctx));
        return self.readGpt(address, width);
    }

    fn writeGptThunk(ctx: *anyopaque, address: u32, width: u3, value: u32) void {
        const self: *Timers = @ptrCast(@alignCast(ctx));
        self.writeGpt(address, width, value);
    }

    fn readGpt(self: *const Timers, address: u32, _: u3) u32 {
        if (address < gpt_base or address - gpt_base >= gpt_size) return 0;
        const off = address - gpt_base;
        const idx = off >> 8;
        if (idx >= gpt_channels) return 0;
        return gpt.readReg(&self.gpt, self.shutoff, idx, off & 0xFF);
    }

    fn writeGpt(self: *Timers, address: u32, _: u3, value: u32) void {
        if (address < gpt_base or address - gpt_base >= gpt_size) return;
        const off = address - gpt_base;
        const idx = off >> 8;
        if (idx >= gpt_channels) return;
        gpt.writeReg(&self.gpt, idx, off & 0xFF, value);
    }

    fn readAgtThunk(ctx: *anyopaque, address: u32, width: u3) u32 {
        const self: *const Timers = @ptrCast(@alignCast(ctx));
        return self.readAgt(address, width);
    }

    fn writeAgtThunk(ctx: *anyopaque, address: u32, width: u3, value: u32) void {
        const self: *Timers = @ptrCast(@alignCast(ctx));
        self.writeAgt(address, width, value);
    }

    fn readAgt(self: *const Timers, address: u32, width: u3) u32 {
        if (address < agt_base or address - agt_base >= agt_size) return 0;
        const off = address - agt_base;
        const idx = off >> 8;
        if (idx >= agt_channels) return 0;
        const ch = &self.agt[idx];
        const val: u32 = switch (off & 0xFF) {
            agt_ofs.agt => ch.agt,
            agt_ofs.agtcma => ch.agtcma,
            agt_ofs.agtcmb => ch.agtcmb,
            agt_ofs.agtcr => ch.agtcr,
            agt_ofs.agtmr1 => ch.agtmr1,
            agt_ofs.agtmr2 => ch.agtmr2,
            agt_ofs.agtioc => ch.agtioc,
            agt_ofs.agtcmsr => ch.agtcmsr,
            agt_ofs.agtiosel => ch.agtiosel,
            else => 0,
        };
        return if (width == 1) val & 0xFF else val & 0xFFFF;
    }

    fn writeAgt(self: *Timers, address: u32, _: u3, value: u32) void {
        if (address < agt_base or address - agt_base >= agt_size) return;
        const off = address - agt_base;
        const idx = off >> 8;
        if (idx >= agt_channels) return;
        const ch = &self.agt[idx];
        switch (off & 0xFF) {
            agt_ofs.agt => {
                ch.reload = @truncate(value);
                if (!ch.running()) ch.agt = ch.reload;
            },
            agt_ofs.agtcma => ch.agtcma = @truncate(value),
            agt_ofs.agtcmb => ch.agtcmb = @truncate(value),
            agt_ofs.agtcr => writeAgtCr(ch, @truncate(value)),
            agt_ofs.agtmr1 => ch.agtmr1 = @truncate(value),
            agt_ofs.agtmr2 => ch.agtmr2 = @truncate(value),
            agt_ofs.agtioc => ch.agtioc = @truncate(value),
            agt_ofs.agtcmsr => ch.agtcmsr = @truncate(value),
            agt_ofs.agtiosel => ch.agtiosel = @truncate(value),
            else => {},
        }
    }
};

fn writeAgtCr(ch: *AgtChannel, byte: u8) void {
    if ((byte & 0x04) != 0) {
        ch.agtcr &= ~@as(u8, 0x03);
        ch.agt = ch.reload;
        return;
    }
    const run_bits = if ((byte & 0x01) != 0) @as(u8, 0x03) else @as(u8, 0x00);
    const kept_flags = ch.agtcr & (byte & 0xE0);
    ch.agtcr = kept_flags | run_bits;
}

const timers = @This();

test "GPT16E0 wraps 16-bit counter and queues GPT0_OVF (0x0C6)" {
    var unit = timers.Timers.init();
    const ch0 = timers.gpt_base;
    try std.testing.expectEqual(@as(u32, 0xFFFF), unit.readGpt(ch0 + timers.gpt_ofs.gtpr, 4));

    unit.writeGpt(ch0 + timers.gpt_ofs.gtpr, 4, 99);
    unit.writeGpt(ch0 + timers.gpt_ofs.gtcr, 4, 1);
    unit.tick(10_000, 20_000_000, 20_000_000);
    try std.testing.expectEqual(@as(u64, 2), unit.gpt[0].wraps);
    const events = unit.takeEvents();
    try std.testing.expectEqualSlices(u16, &.{0x0C6}, events.slice());
}

test "AGT0 down-counts and emits compare-match A/B and underflow events" {
    var unit = timers.Timers.init();
    const ch0 = timers.agt_base;
    unit.writeAgt(ch0 + timers.agt_ofs.agt, 2, 100);
    unit.writeAgt(ch0 + timers.agt_ofs.agtcma, 2, 70);
    unit.writeAgt(ch0 + timers.agt_ofs.agtcmb, 2, 30);
    unit.writeAgt(ch0 + timers.agt_ofs.agtcmsr, 1, 0x11); // TCMEA | TCMEB
    unit.writeAgt(ch0 + timers.agt_ofs.agtcr, 1, 0x01);

    unit.tick(2_000, 20_000_000, 20_000_000); // 40 ticks -> 100 -> 60 (crosses A=70)
    const ev1 = unit.takeEvents();
    try std.testing.expectEqualSlices(u16, &.{0x041}, ev1.slice());
    try std.testing.expect((unit.readAgt(ch0 + timers.agt_ofs.agtcr, 1) & (1 << 6)) != 0);

    unit.tick(2_000, 20_000_000, 20_000_000); // 40 ticks -> 60 -> 20 (crosses B=30)
    const ev2 = unit.takeEvents();
    try std.testing.expectEqualSlices(u16, &.{0x042}, ev2.slice());
    try std.testing.expect((unit.readAgt(ch0 + timers.agt_ofs.agtcr, 1) & (1 << 7)) != 0);

    unit.tick(2_000, 20_000_000, 20_000_000); // 40 ticks -> underflows
    try std.testing.expectEqual(@as(u64, 1), unit.agt[0].underflows);
}

test "AgtChannel.tick handles maxInt(u64) elapsed_ns at maxInt(u32) Hz without overflow" {
    var ch: timers.AgtChannel = .{ .agt = 99, .reload = 99, .agtcr = 0x03 };
    const res = ch.tick(std.math.maxInt(u64), std.math.maxInt(u32));
    try std.testing.expect(res.underflow);
    try std.testing.expect(ch.agt <= ch.reload);
    try std.testing.expect((ch.agtcr & (1 << 5)) != 0);
}
