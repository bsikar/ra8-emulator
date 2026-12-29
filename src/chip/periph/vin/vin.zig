//! VIN0 Video Input Module at 0x4034_7400 (HUM Ch 67, ra8_hal/src/vin.zig).
//!
//! Receives CSI-2 video frames, applies pre-clipping, UDS scaling, 256-entry
//! Y/Cb/Cr LUT, and CSC conversion, and writes frames via internal AXI DMA
//! into 128-byte-aligned framebuffers MB1..MB3.
//!
//! Models the full register window (0x000..0x30C), MC.ST settle pulses, live
//! read-only MS and LC monitors, W1C INTS flags, immediate MTCSTOP AXI drain,
//! 256-entry LUT storage, and DMA frame delivery into guest memory.
const std = @import("std");

const Guest = @import("../../core/cpu/memory/guest/guest.zig").Guest;
const lanes = @import("../lanes.zig");
const periph = @import("../registry.zig");
pub const regs = @import("regs.zig");

const chip_root = @import("../../root.zig");

pub const win_base = regs.win_base;
pub const win_span = regs.win_span;
pub const off = regs.off;

pub const Vin = struct {
    /// Guest memory for AXI DMA framebuffer writes (wired by board; skipped in snapshot).
    memory: ?Guest = null,

    shadow: [regs.word_count]u32 = defaultShadow(),
    ints: u32 = 0,
    line_count: u16 = 0,
    active_fb: u2 = 0,
    latest_fb: u2 = 0,
    active_video: bool = false,
    even_field: bool = false,
    memory_active: bool = false,
    mtcstop_ack: bool = false,
    lut_y: [regs.lut.entries]u8 = @splat(0),
    lut_cb: [regs.lut.entries]u8 = @splat(0),
    lut_cr: [regs.lut.entries]u8 = @splat(0),

    frames: u32 = 0,
    arms: u32 = 0,
    disarms: u32 = 0,
    st_pulses: u32 = 0,
    lut_writes: u32 = 0,

    pub fn init() Vin {
        return .{};
    }

    pub fn quiet(self: *const Vin) bool {
        return self.frames == 0 and self.arms == 0 and self.disarms == 0 and
            self.st_pulses == 0 and self.lut_writes == 0 and self.ints == 0;
    }

    /// Pending enabled interrupt mask (`INTS & IE`).
    pub fn pendingInterrupts(self: *const Vin) u32 {
        return self.ints & self.shadow[regs.off.ie / 4];
    }

    /// True while VIN0 is enabled (`MC.ME == 1`).
    pub fn enabled(self: *const Vin) bool {
        return self.shadow[regs.off.mc / 4] & regs.mc.me != 0;
    }

    /// Composed read-only Module Status register (`MS`, +0x004).
    pub fn moduleStatus(self: *const Vin) u32 {
        var v: u32 = 0;
        if (self.enabled()) v |= regs.ms.ca;
        if (self.active_video) v |= regs.ms.av;
        if (self.even_field) v |= regs.ms.fs;
        v |= @as(u32, self.active_fb) << regs.ms.fbs_shift;
        if (self.memory_active) v |= regs.ms.ma;
        v |= @as(u32, self.latest_fb) << regs.ms.fms_shift;
        return v;
    }

    /// Deliver one captured frame into the active framebuffer (MB1..MB3),
    /// advance the buffer ring, and latch FME/EOF interrupt flags.
    pub fn deliverFrame(self: *Vin, pixels: []const u8, lines: u16) !bool {
        if (!self.enabled()) return false;
        const dst = self.fbAddress(self.active_fb);
        if (dst == 0) return false;
        if (self.memory) |mem| {
            try mem.write(dst, pixels);
        }
        self.latest_fb = self.active_fb;
        self.active_fb = self.nextFb(self.active_fb);
        self.line_count = lines & 0x0FFF;
        self.active_video = false;
        self.memory_active = false;
        self.ints |= regs.int.fme | regs.int.eof;
        if (self.line_count >= (self.shadow[regs.off.si / 4] & 0x0FFF)) {
            self.ints |= regs.int.scanline;
        }
        self.frames +%= 1;
        return true;
    }

    pub fn read(self: *const Vin, address: u32, width: u3) u32 {
        const offset = address -% win_base;
        if (width == 0 or offset >= win_span) return 0;
        const word = self.readWord(lanes.word(offset));
        return lanes.part(word, lanes.lane(offset), width);
    }

    pub fn write(self: *Vin, address: u32, width: u3, value: u32) void {
        const offset = address -% win_base;
        if (width == 0 or offset >= win_span) return;
        const aligned = lanes.word(offset);
        const idx = aligned / 4;
        const merged = lanes.merge(self.shadow[idx], lanes.lane(offset), width, value);
        self.writeWord(aligned, merged, lanes.merge(0, lanes.lane(offset), width, value));
    }

    pub fn block(self: *Vin) periph.Block {
        return .{
            .name = "VIN0",
            .base = win_base,
            .size = win_span,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
            .peekFn = readThunk,
        };
    }

    fn readWord(self: *const Vin, aligned: u32) u32 {
        return switch (aligned) {
            regs.off.ms => self.moduleStatus(),
            regs.off.lc => @as(u32, self.line_count & 0x0FFF),
            regs.off.ints => self.ints,
            regs.off.mtcstop => if (self.mtcstop_ack) regs.mtcstop.ack else 0,
            else => self.shadow[aligned / 4],
        };
    }

    fn writeWord(self: *Vin, aligned: u32, merged: u32, raw_lane: u32) void {
        switch (aligned) {
            regs.off.ms, regs.off.lc => {},
            regs.off.mc => self.writeMc(merged),
            regs.off.fc => self.writeFc(merged),
            regs.off.ints => self.ints &= ~(raw_lane & regs.int.all),
            regs.off.mtcstop => self.writeMtcstop(raw_lane),
            regs.off.mb1, regs.off.mb2, regs.off.mb3, regs.off.uvaof => {
                self.shadow[aligned / 4] = merged & regs.addr_mask;
            },
            regs.off.slprc, regs.off.elprc, regs.off.spprc, regs.off.epprc, regs.off.si => {
                self.shadow[aligned / 4] = merged & regs.preclip_mask;
            },
            regs.off.is => self.shadow[aligned / 4] = merged & regs.stride_mask,
            regs.off.lutd => self.writeLutd(merged),
            else => self.shadow[aligned / 4] = merged,
        }
    }

    fn writeMc(self: *Vin, merged: u32) void {
        const was_on = self.enabled();
        if (merged & regs.mc.st != 0) self.st_pulses +%= 1;
        const stored = merged & ~regs.mc.st;
        self.shadow[regs.off.mc / 4] = stored;
        const now_on = stored & regs.mc.me != 0;
        if (now_on and !was_on) {
            self.arms +%= 1;
            self.active_video = true;
            self.memory_active = true;
            self.mtcstop_ack = false;
        } else if (!now_on and was_on) {
            self.disarms +%= 1;
            self.active_video = false;
        }
    }

    fn writeFc(self: *Vin, merged: u32) void {
        self.shadow[regs.off.fc / 4] = merged & regs.fc.mask;
        if (self.enabled() and (merged & regs.fc.mask != 0)) {
            self.active_video = true;
            self.memory_active = true;
        }
    }

    fn writeMtcstop(self: *Vin, raw_lane: u32) void {
        if (raw_lane & regs.mtcstop.req != 0) {
            self.active_video = false;
            self.memory_active = false;
            self.mtcstop_ack = true;
        } else {
            self.mtcstop_ack = false;
        }
    }

    fn writeLutd(self: *Vin, merged: u32) void {
        self.shadow[regs.off.lutd / 4] = merged;
        const lutp = self.shadow[regs.off.lutp / 4];
        const y_idx: usize = @intCast((lutp >> regs.lut.y_shift) & 0xFF);
        const cb_idx: usize = @intCast((lutp >> regs.lut.cb_shift) & 0xFF);
        const cr_idx: usize = @intCast((lutp >> regs.lut.cr_shift) & 0xFF);
        self.lut_y[y_idx] = @truncate(merged >> regs.lut.data_y_shift);
        self.lut_cb[cb_idx] = @truncate(merged >> regs.lut.data_cb_shift);
        self.lut_cr[cr_idx] = @truncate(merged >> regs.lut.data_cr_shift);
        self.lut_writes +%= 1;
    }

    fn fbAddress(self: *const Vin, idx: u2) u32 {
        return switch (idx) {
            0 => self.shadow[regs.off.mb1 / 4],
            1 => self.shadow[regs.off.mb2 / 4],
            2 => self.shadow[regs.off.mb3 / 4],
            3 => 0,
        };
    }

    fn nextFb(self: *const Vin, cur: u2) u2 {
        var step: u2 = 1;
        while (step <= 3) : (step +%= 1) {
            const cand: u2 = @intCast((@as(u3, cur) + step) % 3);
            if (self.fbAddress(cand) != 0) return cand;
            if (step == 3) break;
        }
        return cur;
    }
};

fn defaultShadow() [regs.word_count]u32 {
    var s: [regs.word_count]u32 = @splat(0);
    s[regs.off.yccr3 / 4] = regs.defaults.yccr3;
    s[regs.off.csce1 / 4] = regs.defaults.csce1;
    s[regs.off.csce2 / 4] = regs.defaults.csce2;
    return s;
}

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *const Vin = @ptrCast(@alignCast(context));
    return self.read(address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Vin = @ptrCast(@alignCast(context));
    self.write(address, width, value);
}

const vin = @This();
const Store = chip_root.core.cpu.memory.store.Store;

test "VIN0 reset defaults match ra8_hal CSC init constants" {
    const unit = vin.Vin.init();
    try std.testing.expect(unit.quiet());
    try std.testing.expectEqual(regs.defaults.yccr3, unit.read(win_base + off.yccr3, 4));
    try std.testing.expectEqual(regs.defaults.csce1, unit.read(win_base + off.csce1, 4));
    try std.testing.expectEqual(regs.defaults.csce2, unit.read(win_base + off.csce2, 4));
}

test "VIN0 init, arm, frame delivery into MB1..MB2, W1C INTS, and MTCSTOP drain" {
    var store = try Store.init(null);
    defer store.deinit();
    var unit = vin.Vin.init();
    unit.memory = .{ .store = &store };

    const fb1: u32 = 0x2200_1000;
    const fb2: u32 = 0x2200_2000;
    unit.write(win_base + off.is, 4, 640);
    unit.write(win_base + off.mb1, 4, fb1);
    unit.write(win_base + off.mb2, 4, fb2);
    unit.write(win_base + off.ie, 4, regs.int.fme | regs.int.eof);
    unit.write(win_base + off.slprc, 4, 0);
    unit.write(win_base + off.elprc, 4, 15);
    unit.write(win_base + off.spprc, 4, 0);
    unit.write(win_base + off.epprc, 4, 15);

    unit.write(win_base + off.mc, 4, regs.mc.st | regs.mc.bps);
    try std.testing.expectEqual(@as(u32, 1), unit.st_pulses);
    try std.testing.expectEqual(@as(u32, 0), unit.read(win_base + off.mc, 4) & regs.mc.st);
    unit.write(win_base + off.mc, 4, regs.mc.bps | regs.mc.me);
    unit.write(win_base + off.fc, 4, regs.fc.cc);
    try std.testing.expect(unit.read(win_base + off.ms, 4) & regs.ms.ca != 0);

    const frame = [_]u8{ 0x11, 0x22, 0x33, 0x44 };
    try std.testing.expect(try unit.deliverFrame(&frame, 16));
    try std.testing.expectEqual(@as(u32, 0x4433_2211), try unit.memory.?.readWord(fb1));
    try std.testing.expectEqual(@as(u32, 16), unit.read(win_base + off.lc, 4));
    try std.testing.expect(unit.pendingInterrupts() & regs.int.fme != 0);
    try std.testing.expectEqual(@as(u32, 1), (unit.read(win_base + off.ms, 4) >> regs.ms.fbs_shift) & 3);

    unit.write(win_base + off.ints, 4, regs.int.fme | regs.int.eof | regs.int.scanline);
    try std.testing.expectEqual(@as(u32, 0), unit.read(win_base + off.ints, 4));

    unit.write(win_base + off.fc, 4, 0);
    unit.write(win_base + off.mc, 4, regs.mc.bps);
    unit.write(win_base + off.mtcstop, 4, regs.mtcstop.req);
    const stop_val = unit.read(win_base + off.mtcstop, 4);
    try std.testing.expectEqual(@as(u32, 0), stop_val & regs.mtcstop.outstand);
    try std.testing.expect(stop_val & regs.mtcstop.ack != 0);
}

test "VIN0 256-entry LUT programming matches ra8_hal lutProgram sequence" {
    var unit = vin.Vin.init();
    for (0..256) |i| {
        const idx: u32 = @intCast(i);
        unit.write(win_base + off.lutp, 4, (idx << 20) | (idx << 10) | idx);
        const y: u32 = idx;
        const cb: u32 = idx ^ 0xA5;
        const cr: u32 = idx ^ 0x5A;
        unit.write(win_base + off.lutd, 4, (y << 16) | (cb << 8) | cr);
    }
    try std.testing.expectEqual(@as(u32, 256), unit.lut_writes);
    try std.testing.expectEqual(@as(u8, 0xFF), unit.lut_y[255]);
    try std.testing.expectEqual(@as(u8, 0x5A), unit.lut_cb[255]);
    try std.testing.expectEqual(@as(u8, 0xA5), unit.lut_cr[255]);
    try std.testing.expectEqual((@as(u32, 0xFF) << 16) | (@as(u32, 0x5A) << 8) | 0xA5, unit.read(win_base + off.lutd, 4));
}
