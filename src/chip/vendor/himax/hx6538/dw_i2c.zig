//! Synopsys DesignWare APB I2C controllers (`I2C0` camera/SCCB, `I2C1` Grove)
//! for the Himax HX6538 (`WE2_device_addr.h`).
//!
//! Bases:
//!   I2C0: 0x5400_1000 (IRQ 93) - camera sensor SCCB bus
//!   I2C1: 0x5200_4000 (IRQ 96) - Grove external I2C bus
const std = @import("std");

const lanes = @import("../../../periph/lanes.zig");
const registry = @import("../../../periph/registry.zig");
const riic_bus = @import("../../../periph/riic/bus.zig");

pub const channel_count: usize = 2;
pub const window_size: u32 = 0x1000;
const rx_capacity: usize = 16;

pub const bases = [channel_count]u32{ 0x5400_1000, 0x5200_4000 };
pub const irqs = [channel_count]u16{ 93, 96 };

pub const regs = struct {
    pub const ic_con: u32 = 0x00;
    pub const ic_tar: u32 = 0x04;
    pub const ic_data_cmd: u32 = 0x10;
    pub const ic_ss_scl_hcnt: u32 = 0x14;
    pub const ic_ss_scl_lcnt: u32 = 0x18;
    pub const ic_fs_scl_hcnt: u32 = 0x1C;
    pub const ic_fs_scl_lcnt: u32 = 0x20;
    pub const ic_intr_stat: u32 = 0x2C;
    pub const ic_intr_mask: u32 = 0x30;
    pub const ic_raw_intr_stat: u32 = 0x34;
    pub const ic_rx_tl: u32 = 0x38;
    pub const ic_tx_tl: u32 = 0x3C;
    pub const ic_clr_intr: u32 = 0x40;
    pub const ic_clr_tx_abrt: u32 = 0x54;
    pub const ic_clr_stop_det: u32 = 0x60;
    pub const ic_enable: u32 = 0x6C;
    pub const ic_status: u32 = 0x70;
    pub const ic_txflr: u32 = 0x74;
    pub const ic_rxflr: u32 = 0x78;
    pub const ic_tx_abrt_source: u32 = 0x80;
    pub const ic_enable_status: u32 = 0x9C;
    pub const ic_comp_param_1: u32 = 0xF4;
    pub const ic_comp_version: u32 = 0xF8;
    pub const ic_comp_type: u32 = 0xFC;
};

pub const bits = struct {
    pub const data_cmd_read: u32 = 1 << 8;
    pub const data_cmd_stop: u32 = 1 << 9;
    pub const intr_rx_full: u32 = 1 << 2;
    pub const intr_tx_empty: u32 = 1 << 4;
    pub const intr_tx_abrt: u32 = 1 << 6;
    pub const intr_stop_det: u32 = 1 << 9;
    pub const status_tfnf: u32 = 1 << 1;
    pub const status_tfe: u32 = 1 << 2;
    pub const status_rfne: u32 = 1 << 3;
    pub const status_rff: u32 = 1 << 4;
    pub const abrt_7b_noack: u32 = 1 << 0;
    pub const comp_param_1: u32 = 0x0003_0F6E;
    pub const comp_version: u32 = 0x3230_302A;
    pub const comp_type: u32 = 0x4457_0140;
};

pub const Channel = struct {
    ic_con: u32 = 0x65,
    ic_tar: u32 = 0x55,
    ss_hcnt: u32 = 0x190,
    ss_lcnt: u32 = 0x1D6,
    fs_hcnt: u32 = 0x3C,
    fs_lcnt: u32 = 0x82,
    intr_mask: u32 = 0x08FF,
    rx_tl: u32 = 0,
    tx_tl: u32 = 0,
    enable: u32 = 0,
    raw_latched: u32 = 0,
    tx_abrt_source: u32 = 0,
    rx_buf: [rx_capacity]u8 = @splat(0),
    rx_head: usize = 0,
    rx_len: usize = 0,
    tx_bytes: u64 = 0,
    rx_bytes: u64 = 0,
    nacks: u64 = 0,
    devices: riic_bus.Registry = .{},

    pub fn block(self: *Channel, index: usize) registry.Block {
        return .{
            .name = "hx_i2c",
            .base = bases[index],
            .size = window_size,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
            .peekFn = peekThunk,
        };
    }

    pub fn attachDevice(self: *Channel, device: riic_bus.Device) riic_bus.Error!void {
        try self.devices.attach(device);
    }

    pub fn rawIntrStat(self: *const Channel) u32 {
        var raw = self.raw_latched;
        if (self.rx_len > self.rx_tl) raw |= bits.intr_rx_full;
        if ((self.enable & 1) != 0) raw |= bits.intr_tx_empty;
        return raw;
    }

    pub fn irqAsserted(self: *const Channel) bool {
        return (self.rawIntrStat() & self.intr_mask) != 0;
    }

    fn statusReg(self: *const Channel) u32 {
        var st: u32 = bits.status_tfnf | bits.status_tfe;
        if (self.rx_len > 0) st |= bits.status_rfne;
        if (self.rx_len >= rx_capacity) st |= bits.status_rff;
        return st;
    }

    fn pushRx(self: *Channel, byte: u8) void {
        if (self.rx_len >= rx_capacity) return;
        self.rx_buf[(self.rx_head + self.rx_len) % rx_capacity] = byte;
        self.rx_len += 1;
    }

    fn popRx(self: *Channel) u32 {
        if (self.rx_len == 0) return 0;
        const b = self.rx_buf[self.rx_head];
        self.rx_head = (self.rx_head + 1) % rx_capacity;
        self.rx_len -= 1;
        return b;
    }

    fn clearIntr(self: *Channel, offset: u32) u32 {
        if (offset == regs.ic_clr_intr) {
            self.raw_latched = 0;
            self.tx_abrt_source = 0;
        } else if (offset == regs.ic_clr_tx_abrt) {
            self.raw_latched &= ~bits.intr_tx_abrt;
            self.tx_abrt_source = 0;
        } else if (offset == regs.ic_clr_stop_det) {
            self.raw_latched &= ~bits.intr_stop_det;
        }
        return 0;
    }

    pub fn read(self: *Channel, offset: u32) u32 {
        return switch (offset) {
            regs.ic_data_cmd => self.popRx(),
            regs.ic_clr_intr, regs.ic_clr_tx_abrt, regs.ic_clr_stop_det => self.clearIntr(offset),
            else => self.peek(offset),
        };
    }

    pub fn peek(self: *const Channel, offset: u32) u32 {
        return switch (offset) {
            regs.ic_con => self.ic_con,
            regs.ic_tar => self.ic_tar,
            regs.ic_data_cmd => if (self.rx_len > 0) self.rx_buf[self.rx_head] else 0,
            regs.ic_ss_scl_hcnt => self.ss_hcnt,
            regs.ic_ss_scl_lcnt => self.ss_lcnt,
            regs.ic_fs_scl_hcnt => self.fs_hcnt,
            regs.ic_fs_scl_lcnt => self.fs_lcnt,
            regs.ic_intr_stat => self.rawIntrStat() & self.intr_mask,
            regs.ic_intr_mask => self.intr_mask,
            regs.ic_raw_intr_stat => self.rawIntrStat(),
            regs.ic_rx_tl => self.rx_tl,
            regs.ic_tx_tl => self.tx_tl,
            else => self.peekTail(offset),
        };
    }

    fn peekTail(self: *const Channel, offset: u32) u32 {
        return switch (offset) {
            regs.ic_enable => self.enable,
            regs.ic_status => self.statusReg(),
            regs.ic_txflr => 0,
            regs.ic_rxflr => @intCast(self.rx_len),
            regs.ic_tx_abrt_source => self.tx_abrt_source,
            regs.ic_enable_status => self.enable & 1,
            regs.ic_comp_param_1 => bits.comp_param_1,
            regs.ic_comp_version => bits.comp_version,
            regs.ic_comp_type => bits.comp_type,
            else => 0,
        };
    }

    pub fn write(self: *Channel, offset: u32, value: u32) void {
        switch (offset) {
            regs.ic_con => self.ic_con = value,
            regs.ic_tar => self.ic_tar = value & 0x3FF,
            regs.ic_data_cmd => self.writeDataCmd(value),
            regs.ic_ss_scl_hcnt => self.ss_hcnt = value & 0xFFFF,
            regs.ic_ss_scl_lcnt => self.ss_lcnt = value & 0xFFFF,
            regs.ic_fs_scl_hcnt => self.fs_hcnt = value & 0xFFFF,
            regs.ic_fs_scl_lcnt => self.fs_lcnt = value & 0xFFFF,
            regs.ic_intr_mask => self.intr_mask = value & 0x0FFF,
            regs.ic_rx_tl => self.rx_tl = value & 0xFF,
            regs.ic_tx_tl => self.tx_tl = value & 0xFF,
            regs.ic_enable => self.writeEnable(value),
            else => {},
        }
    }

    fn writeEnable(self: *Channel, value: u32) void {
        self.enable = value & 3;
        if ((self.enable & 1) == 0) {
            self.rx_head = 0;
            self.rx_len = 0;
            self.raw_latched = 0;
            self.tx_abrt_source = 0;
        }
    }

    fn writeDataCmd(self: *Channel, value: u32) void {
        if ((self.enable & 1) == 0) return;
        const target: u7 = @truncate(self.ic_tar & 0x7F);
        const dev = self.devices.answering(target) orelse {
            self.nacks +%= 1;
            self.raw_latched |= bits.intr_tx_abrt;
            self.tx_abrt_source |= bits.abrt_7b_noack;
            return;
        };
        if ((value & bits.data_cmd_read) != 0) {
            var buf: [1]u8 = .{0xFF};
            _ = dev.read(&buf);
            self.pushRx(buf[0]);
            self.rx_bytes +%= 1;
        } else {
            dev.write(@truncate(value));
            self.tx_bytes +%= 1;
        }
        if ((value & bits.data_cmd_stop) != 0) {
            dev.stop();
            self.raw_latched |= bits.intr_stop_det;
        }
    }
};

pub const Bank = struct {
    channels: [channel_count]Channel = @splat(.{}),
};

fn offsetOf(address: u32) ?u32 {
    for (bases) |base| {
        if (address >= base and address < base + window_size) return address - base;
    }
    return null;
}

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *Channel = @ptrCast(@alignCast(context));
    const off = offsetOf(address) orelse return 0;
    return lanes.part(self.read(lanes.word(off)), lanes.lane(off), width);
}

fn peekThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *const Channel = @ptrCast(@alignCast(context));
    const off = offsetOf(address) orelse return 0;
    return lanes.part(self.peek(lanes.word(off)), lanes.lane(off), width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Channel = @ptrCast(@alignCast(context));
    const off = offsetOf(address) orelse return;
    const woff = lanes.word(off);
    self.write(woff, lanes.merge(self.peek(woff), lanes.lane(off), width, value));
}

test "HX6538 DW-I2C talks to an attached target sensor and reports NACK for absent targets" {
    const FakeSensor = struct {
        reg: u16 = 0,
        bytes_seen: u8 = 0,
        stopped: u32 = 0,
        fn writeFn(ctx: *anyopaque, b: u8) void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            s.reg = (s.reg << 8) | b;
            s.bytes_seen += 1;
        }
        fn readFn(ctx: *anyopaque, into: []u8) usize {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            if (into.len == 0) return 0;
            into[0] = if (s.reg == 0x300A) 0x56 else 0x40;
            return 1;
        }
        fn stopFn(ctx: *anyopaque) void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            s.stopped += 1;
            s.bytes_seen = 0;
        }
    };

    var ch: Channel = .{};
    var sensor: FakeSensor = .{};
    try ch.attachDevice(.{
        .address = 0x3C,
        .context = &sensor,
        .writeFn = FakeSensor.writeFn,
        .readFn = FakeSensor.readFn,
        .stopFn = FakeSensor.stopFn,
    });

    try std.testing.expectEqual(bits.comp_type, ch.peek(regs.ic_comp_type));
    ch.write(regs.ic_tar, 0x3C);
    ch.write(regs.ic_enable, 1);
    ch.write(regs.ic_data_cmd, 0x30);
    ch.write(regs.ic_data_cmd, 0x0A);
    ch.write(regs.ic_data_cmd, bits.data_cmd_read | bits.data_cmd_stop);

    try std.testing.expectEqual(@as(u32, 1), ch.peek(regs.ic_rxflr));
    try std.testing.expectEqual(@as(u32, 0x56), ch.read(regs.ic_data_cmd));
    try std.testing.expectEqual(@as(u32, 1), sensor.stopped);
    try std.testing.expect((ch.peek(regs.ic_raw_intr_stat) & bits.intr_stop_det) != 0);
    _ = ch.read(regs.ic_clr_stop_det);
    try std.testing.expectEqual(@as(u32, 0), ch.peek(regs.ic_raw_intr_stat) & bits.intr_stop_det);

    // Absent address triggers TX_ABRT with ABRT_7B_ADDR_NOACK.
    ch.write(regs.ic_tar, 0x42);
    ch.write(regs.ic_data_cmd, 0x00);
    try std.testing.expectEqual(@as(u64, 1), ch.nacks);
    try std.testing.expectEqual(bits.abrt_7b_noack, ch.peek(regs.ic_tx_abrt_source));
    _ = ch.read(regs.ic_clr_tx_abrt);
    try std.testing.expectEqual(@as(u32, 0), ch.peek(regs.ic_tx_abrt_source));
}
