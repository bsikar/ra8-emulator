//! Arm PrimeCell PL081 / PL080 DMA Controllers (`DMAC0..3`) for the Himax HX6538.
//!
//! Bases & IRQs (`WE2_device_addr.h`, `WE2_ARMCM55.h`):
//!   DMAC0 (PL081, 2 ch): 0x5000_0000 (ERR=128, TC=129, INTR=130)
//!   DMAC1 (PL081, 2 ch): 0x5100_0000 (ERR=131, TC=132, INTR=133)
//!   DMAC2 (PL080, 8 ch): 0x5180_0000 (ERR=64,  TC=65,  INTR=66)
//!   DMAC3 (PL080, 8 ch): 0x5181_0000 (ERR=67,  TC=68,  INTR=69)
const std = @import("std");

const Guest = @import("../../../core/cpu/memory/guest/guest.zig").Guest;
const lanes = @import("../../../periph/lanes.zig");
const registry = @import("../../../periph/registry.zig");
const store_memory = @import("../../../periph/test_store_memory.zig");

pub const controller_count: usize = 4;
pub const max_channels: usize = 8;
pub const window_size: u32 = 0x1000;
const max_lli_links: usize = 64;

pub const bases = [controller_count]u32{ 0x5000_0000, 0x5100_0000, 0x5180_0000, 0x5181_0000 };
pub const channel_counts = [controller_count]usize{ 2, 2, 8, 8 };

pub const IrqTriplet = struct { err: u16, tc: u16, intr: u16 };
pub const irqs = [controller_count]IrqTriplet{
    .{ .err = 128, .tc = 129, .intr = 130 },
    .{ .err = 131, .tc = 132, .intr = 133 },
    .{ .err = 64, .tc = 65, .intr = 66 },
    .{ .err = 67, .tc = 68, .intr = 69 },
};

pub const regs = struct {
    pub const int_status: u32 = 0x000;
    pub const int_tc_status: u32 = 0x004;
    pub const int_tc_clear: u32 = 0x008;
    pub const int_err_status: u32 = 0x00C;
    pub const int_err_clear: u32 = 0x010;
    pub const raw_int_tc: u32 = 0x014;
    pub const raw_int_err: u32 = 0x018;
    pub const enbld_chns: u32 = 0x01C;
    pub const config: u32 = 0x030;
    pub const ch_base: u32 = 0x100;
    pub const ch_stride: u32 = 0x20;
};

pub const ch_off = struct {
    pub const src_addr: u32 = 0x00;
    pub const dst_addr: u32 = 0x04;
    pub const lli: u32 = 0x08;
    pub const control: u32 = 0x0C;
    pub const config: u32 = 0x10;
};

pub const bits = struct {
    pub const ctrl_si: u32 = 1 << 26;
    pub const ctrl_di: u32 = 1 << 27;
    pub const ctrl_i: u32 = 1 << 31;
    pub const cfg_enable: u32 = 1 << 0;
    pub const cfg_ie: u32 = 1 << 14;
    pub const cfg_itc: u32 = 1 << 15;
};

pub const Channel = struct {
    src_addr: u32 = 0,
    dst_addr: u32 = 0,
    lli: u32 = 0,
    control: u32 = 0,
    config: u32 = 0,
};

pub const Controller = struct {
    config: u32 = 0,
    raw_tc: u32 = 0,
    raw_err: u32 = 0,
    num_channels: u8 = 8,
    channels: [max_channels]Channel = @splat(.{}),
    transfers: u64 = 0,
    bytes_moved: u64 = 0,
    memory: ?Guest = null,

    pub fn block(self: *Controller, index: usize) registry.Block {
        self.num_channels = @intCast(channel_counts[index]);
        return .{
            .name = "hx_udma",
            .base = bases[index],
            .size = window_size,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
            .peekFn = readThunk,
        };
    }

    fn maskBits(self: *const Controller, flag: u32) u32 {
        var mask: u32 = 0;
        for (0..self.num_channels) |i| {
            if ((self.channels[i].config & flag) != 0) mask |= @as(u32, 1) << @intCast(i);
        }
        return mask;
    }

    pub fn tcStatus(self: *const Controller) u32 {
        return self.raw_tc & self.maskBits(bits.cfg_itc);
    }

    pub fn errStatus(self: *const Controller) u32 {
        return self.raw_err & self.maskBits(bits.cfg_ie);
    }

    pub fn tcIrqAsserted(self: *const Controller) bool {
        return self.tcStatus() != 0;
    }

    pub fn errIrqAsserted(self: *const Controller) bool {
        return self.errStatus() != 0;
    }

    pub fn intrIrqAsserted(self: *const Controller) bool {
        return (self.tcStatus() | self.errStatus()) != 0;
    }

    fn enabledMask(self: *const Controller) u32 {
        var mask: u32 = 0;
        for (0..self.num_channels) |i| {
            if ((self.channels[i].config & bits.cfg_enable) != 0) mask |= @as(u32, 1) << @intCast(i);
        }
        return mask;
    }

    pub fn read(self: *const Controller, offset: u32) u32 {
        if (offset >= regs.ch_base) return self.readChannel(offset);
        return switch (offset) {
            regs.int_status => self.tcStatus() | self.errStatus(),
            regs.int_tc_status => self.tcStatus(),
            regs.int_err_status => self.errStatus(),
            regs.raw_int_tc => self.raw_tc,
            regs.raw_int_err => self.raw_err,
            regs.enbld_chns => self.enabledMask(),
            regs.config => self.config,
            else => 0,
        };
    }

    fn readChannel(self: *const Controller, offset: u32) u32 {
        const rel = offset - regs.ch_base;
        const idx = rel / regs.ch_stride;
        if (idx >= self.num_channels) return 0;
        const ch = &self.channels[idx];
        return switch (rel % regs.ch_stride) {
            ch_off.src_addr => ch.src_addr,
            ch_off.dst_addr => ch.dst_addr,
            ch_off.lli => ch.lli,
            ch_off.control => ch.control,
            ch_off.config => ch.config,
            else => 0,
        };
    }

    pub fn write(self: *Controller, offset: u32, value: u32) void {
        if (offset >= regs.ch_base) return self.writeChannel(offset, value);
        switch (offset) {
            regs.int_tc_clear => self.raw_tc &= ~value,
            regs.int_err_clear => self.raw_err &= ~value,
            regs.config => {
                self.config = value & 0x7;
                if ((self.config & 1) != 0) self.runAllEnabled();
            },
            else => {},
        }
    }

    fn writeChannel(self: *Controller, offset: u32, value: u32) void {
        const rel = offset - regs.ch_base;
        const idx = rel / regs.ch_stride;
        if (idx >= self.num_channels) return;
        const ch = &self.channels[idx];
        switch (rel % regs.ch_stride) {
            ch_off.src_addr => ch.src_addr = value,
            ch_off.dst_addr => ch.dst_addr = value,
            ch_off.lli => ch.lli = value & ~@as(u32, 3),
            ch_off.control => ch.control = value,
            ch_off.config => {
                ch.config = value;
                if ((self.config & 1) != 0 and (ch.config & bits.cfg_enable) != 0) self.runChannel(idx);
            },
            else => {},
        }
    }

    fn runAllEnabled(self: *Controller) void {
        for (0..self.num_channels) |idx| {
            if ((self.channels[idx].config & bits.cfg_enable) != 0) self.runChannel(idx);
        }
    }

    fn runChannel(self: *Controller, idx: usize) void {
        const bit = @as(u32, 1) << @intCast(idx);
        const mem = self.memory orelse {
            self.raw_err |= bit;
            self.channels[idx].config &= ~bits.cfg_enable;
            return;
        };
        const ch = &self.channels[idx];
        var link: usize = 0;
        while (link < max_lli_links) : (link += 1) {
            if (!self.stepTransfer(mem, ch)) {
                self.raw_err |= bit;
                ch.config &= ~bits.cfg_enable;
                return;
            }
            if ((ch.control & bits.ctrl_i) != 0) self.raw_tc |= bit;
            if (ch.lli == 0) break;
            if (!loadNextLli(mem, ch)) {
                self.raw_err |= bit;
                ch.config &= ~bits.cfg_enable;
                return;
            }
        }
        ch.config &= ~bits.cfg_enable;
        self.transfers +%= 1;
    }

    fn stepTransfer(self: *Controller, mem: Guest, ch: *Channel) bool {
        const count: u32 = ch.control & 0xFFF;
        const swidth: u32 = widthBytes((ch.control >> 18) & 7) orelse return false;
        const dwidth: u32 = widthBytes((ch.control >> 21) & 7) orelse return false;
        const step: u32 = @min(swidth, dwidth);
        const total = @as(u64, count) * swidth;
        const si = (ch.control & bits.ctrl_si) != 0;
        const di = (ch.control & bits.ctrl_di) != 0;
        var buf: [4]u8 = undefined;
        var moved: u64 = 0;
        while (moved < total) : (moved += step) {
            mem.read(ch.src_addr, buf[0..step]) catch return false;
            mem.write(ch.dst_addr, buf[0..step]) catch return false;
            if (si) ch.src_addr +%= step;
            if (di) ch.dst_addr +%= step;
        }
        ch.control &= ~@as(u32, 0xFFF);
        self.bytes_moved +%= total;
        return true;
    }
};

fn widthBytes(code: u32) ?u32 {
    return switch (code) {
        0 => 1,
        1 => 2,
        2 => 4,
        else => null,
    };
}

fn loadNextLli(mem: Guest, ch: *Channel) bool {
    const addr = ch.lli;
    ch.src_addr = mem.readWord(addr) catch return false;
    ch.dst_addr = mem.readWord(addr +% 4) catch return false;
    ch.lli = (mem.readWord(addr +% 8) catch return false) & ~@as(u32, 3);
    ch.control = mem.readWord(addr +% 12) catch return false;
    return true;
}

pub const Bank = struct {
    controllers: [controller_count]Controller = .{
        .{ .num_channels = 2 },
        .{ .num_channels = 2 },
        .{ .num_channels = 8 },
        .{ .num_channels = 8 },
    },

    pub fn bindMemory(self: *Bank, memory: Guest) void {
        for (&self.controllers) |*c| {
            c.memory = memory;
        }
    }
};

fn offsetOf(address: u32) ?u32 {
    for (bases) |base| {
        if (address >= base and address < base + window_size) return address - base;
    }
    return null;
}

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *const Controller = @ptrCast(@alignCast(context));
    const off = offsetOf(address) orelse return 0;
    return lanes.part(self.read(lanes.word(off)), lanes.lane(off), width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Controller = @ptrCast(@alignCast(context));
    const off = offsetOf(address) orelse return;
    const woff = lanes.word(off);
    self.write(woff, lanes.merge(self.read(woff), lanes.lane(off), width, value));
}

test "HX6538 uDMA executes M2M and LLI-chained transfers and signals TC/ERR IRQs" {
    const mem = try store_memory.open();
    defer store_memory.close(mem);

    var bank: Bank = .{};
    bank.bindMemory(mem);
    const d0 = &bank.controllers[0];

    const src0: u32 = 0x2200_1000;
    const dst0: u32 = 0x2200_1100;
    const src1: u32 = 0x2200_1200;
    const dst1: u32 = 0x2200_1300;
    const lli_at: u32 = 0x2200_1400;
    try mem.write(src0, "HX6538!!");
    try mem.write(src1, "CHAINED!");

    // LLI descriptor for second 8-byte word transfer.
    try mem.writeWord(lli_at + 0, src1);
    try mem.writeWord(lli_at + 4, dst1);
    try mem.writeWord(lli_at + 8, 0);
    try mem.writeWord(lli_at + 12, 2 | (2 << 18) | (2 << 21) | bits.ctrl_si | bits.ctrl_di | bits.ctrl_i);

    d0.write(regs.config, 1);
    d0.write(regs.ch_base + ch_off.src_addr, src0);
    d0.write(regs.ch_base + ch_off.dst_addr, dst0);
    d0.write(regs.ch_base + ch_off.lli, lli_at);
    d0.write(regs.ch_base + ch_off.control, 2 | (2 << 18) | (2 << 21) | bits.ctrl_si | bits.ctrl_di);
    d0.write(regs.ch_base + ch_off.config, bits.cfg_enable | bits.cfg_itc | bits.cfg_ie);

    var out0: [8]u8 = undefined;
    var out1: [8]u8 = undefined;
    try mem.read(dst0, &out0);
    try mem.read(dst1, &out1);
    try std.testing.expectEqualStrings("HX6538!!", &out0);
    try std.testing.expectEqualStrings("CHAINED!", &out1);
    try std.testing.expect(d0.tcIrqAsserted());
    try std.testing.expect(d0.intrIrqAsserted());
    try std.testing.expect(!d0.errIrqAsserted());

    d0.write(regs.int_tc_clear, 1);
    try std.testing.expect(!d0.tcIrqAsserted());

    // Unmapped destination triggers error IRQ.
    d0.write(regs.ch_base + ch_off.src_addr, src0);
    d0.write(regs.ch_base + ch_off.dst_addr, 0x7000_0000);
    d0.write(regs.ch_base + ch_off.lli, 0);
    d0.write(regs.ch_base + ch_off.control, 4 | bits.ctrl_si | bits.ctrl_di);
    d0.write(regs.ch_base + ch_off.config, bits.cfg_enable | bits.cfg_ie);
    try std.testing.expect(d0.errIrqAsserted());
    d0.write(regs.int_err_clear, 1);
    try std.testing.expect(!d0.errIrqAsserted());
}
