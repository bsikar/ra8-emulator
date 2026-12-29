//! Himax HX6538 Sensor Datapath (`INP` / `XDMA` / `SENSOR_CTRL`) reusing
//! `chip.periph.camera.frame_source.FrameSource`.
//!
//! Bases (`WE2_device_addr.h`):
//!   SensorDP (`BASE_ADDR_APB_INP_ALIAS`):         0x5500_4000 (INP +0x100, XDMA +0x700)
//!   SensorCtrl (`BASE_ADDR_APB_SENSOR_CTRL_ALIAS`): 0x5500_5000
//! IRQs (`WE2_ARMCM55.h`):
//!   VSYNC_OUT=138, WDMA1=152, WDMA2=154, WDMA3=156, RDMA=158
const std = @import("std");

const frame_source = @import("../../../periph/camera/frame_source.zig");
const gradient = @import("../../../periph/camera/gradient_source.zig");
const Guest = @import("../../../core/cpu/memory/guest/guest.zig").Guest;
const lanes = @import("../../../periph/lanes.zig");
const registry = @import("../../../periph/registry.zig");
const store_memory = @import("../../../periph/test_store_memory.zig");
const timebase = @import("../../../periph/time/timebase.zig");

pub const dp_base: u32 = 0x5500_4000;
pub const ctrl_base: u32 = 0x5500_5000;
pub const window_size: u32 = 0x1000;
const line_chunk: usize = 256;

pub const irqs = struct {
    pub const vsync_out: u16 = 138;
    pub const wdma1: u16 = 152;
    pub const wdma2: u16 = 154;
    pub const wdma3: u16 = 156;
    pub const rdma: u16 = 158;
};

pub const dp_regs = struct {
    pub const inp_enable: u32 = 0x100;
    pub const inp_size: u32 = 0x104;
    pub const wdma1_enable: u32 = 0x700;
    pub const wdma1_base: u32 = 0x704;
    pub const wdma1_size: u32 = 0x708;
    pub const wdma1_stride: u32 = 0x70C;
    pub const wdma2_enable: u32 = 0x710;
    pub const wdma2_base: u32 = 0x714;
    pub const wdma2_size: u32 = 0x718;
    pub const wdma2_stride: u32 = 0x71C;
    pub const wdma3_enable: u32 = 0x720;
    pub const wdma3_base: u32 = 0x724;
    pub const wdma3_size: u32 = 0x728;
    pub const wdma3_stride: u32 = 0x72C;
    pub const int_status: u32 = 0x730;
    pub const int_mask: u32 = 0x734;
    pub const int_clear: u32 = 0x738;
    pub const frame_count: u32 = 0x73C;
};

pub const ctrl_regs = struct {
    pub const ctrl: u32 = 0x00;
    pub const status: u32 = 0x04;
};

pub const bits = struct {
    pub const ctrl_stream: u32 = 1 << 0;
    pub const ctrl_trigger: u32 = 1 << 1;
    pub const int_wdma1_done: u32 = 1 << 0;
    pub const int_wdma1_err: u32 = 1 << 1;
    pub const int_wdma2_done: u32 = 1 << 4;
    pub const int_wdma2_err: u32 = 1 << 5;
    pub const int_wdma3_done: u32 = 1 << 8;
    pub const int_wdma3_err: u32 = 1 << 9;
    pub const int_vsync: u32 = 1 << 12;
};

pub const WdmaChannel = struct {
    enable: u32 = 0,
    base: u32 = 0,
    size: u32 = 0,
    stride: u32 = 0,
};

pub const SensorDp = struct {
    inp_enable: u32 = 0,
    inp_size: u32 = (120 << 16) | 160,
    wdma: [3]WdmaChannel = @splat(.{}),
    int_status: u32 = 0,
    int_mask: u32 = 0,
    frame_count: u32 = 0,
    ctrl: u32 = 0,
    memory: ?Guest = null,
    clock: ?*const timebase.TimeBase = null,
    source_ptr: ?*const frame_source.FrameSource = null,
    fallback_source: frame_source.FrameSource = gradient.source(),

    pub fn dpBlock(self: *SensorDp) registry.Block {
        return .{
            .name = "hx_sensordp",
            .base = dp_base,
            .size = window_size,
            .context = self,
            .readFn = dpReadThunk,
            .writeFn = dpWriteThunk,
            .peekFn = dpReadThunk,
        };
    }

    pub fn ctrlBlock(self: *SensorDp) registry.Block {
        return .{
            .name = "hx_sensorctrl",
            .base = ctrl_base,
            .size = window_size,
            .context = self,
            .readFn = ctrlReadThunk,
            .writeFn = ctrlWriteThunk,
            .peekFn = ctrlReadThunk,
        };
    }

    fn activeSource(self: *const SensorDp) frame_source.FrameSource {
        return if (self.source_ptr) |ptr| ptr.* else self.fallback_source;
    }

    fn activeInt(self: *const SensorDp) u32 {
        return self.int_status & ~self.int_mask;
    }

    pub fn wdmaIrqAsserted(self: *const SensorDp, index: usize) bool {
        const shift: u5 = @intCast(index * 4);
        return (self.activeInt() & (@as(u32, 0x3) << shift)) != 0;
    }

    pub fn vsyncIrqAsserted(self: *const SensorDp) bool {
        return (self.activeInt() & bits.int_vsync) != 0;
    }

    pub fn readDp(self: *const SensorDp, offset: u32) u32 {
        if (offset >= dp_regs.wdma1_enable and offset <= dp_regs.wdma3_stride) {
            const idx = (offset - dp_regs.wdma1_enable) / 0x10;
            const field = (offset - dp_regs.wdma1_enable) % 0x10;
            return readWdma(&self.wdma[idx], field);
        }
        return switch (offset) {
            dp_regs.inp_enable => self.inp_enable,
            dp_regs.inp_size => self.inp_size,
            dp_regs.int_status => self.int_status,
            dp_regs.int_mask => self.int_mask,
            dp_regs.frame_count => self.frame_count,
            else => 0,
        };
    }

    pub fn writeDp(self: *SensorDp, offset: u32, value: u32) void {
        if (offset >= dp_regs.wdma1_enable and offset <= dp_regs.wdma3_stride) {
            const idx = (offset - dp_regs.wdma1_enable) / 0x10;
            const field = (offset - dp_regs.wdma1_enable) % 0x10;
            writeWdma(&self.wdma[idx], field, value);
            return;
        }
        switch (offset) {
            dp_regs.inp_enable => self.inp_enable = value & 1,
            dp_regs.inp_size => self.inp_size = value,
            dp_regs.int_mask => self.int_mask = value,
            dp_regs.int_clear => self.int_status &= ~value,
            else => {},
        }
    }

    pub fn readCtrl(self: *const SensorDp, offset: u32) u32 {
        const done_mask = bits.int_wdma1_done | bits.int_wdma2_done | bits.int_wdma3_done;
        const ready: u32 = if ((self.int_status & done_mask) != 0) 2 else 0;
        return switch (offset) {
            ctrl_regs.ctrl => self.ctrl,
            ctrl_regs.status => (self.ctrl & bits.ctrl_stream) | ready,
            else => 0,
        };
    }

    pub fn writeCtrl(self: *SensorDp, offset: u32, value: u32) void {
        if (offset != ctrl_regs.ctrl) return;
        self.ctrl = value & bits.ctrl_stream;
        if ((value & (bits.ctrl_trigger | bits.ctrl_stream)) != 0) {
            self.captureFrame();
        }
    }

    /// Pull one frame from the active FrameSource into every enabled WDMA channel.
    pub fn captureFrame(self: *SensorDp) void {
        const mem = self.memory orelse return;
        const width: u32 = @max(@as(u32, 1), self.inp_size & 0xFFFF);
        const lines: u32 = @max(@as(u32, 1), (self.inp_size >> 16) & 0xFFFF);
        const now = if (self.clock) |c| c.now() else 0;
        const src = self.activeSource();
        var any_done = false;
        for (self.wdma, 0..) |ch, idx| {
            if ((ch.enable & 1) == 0 or ch.base == 0) continue;
            const shift: u5 = @intCast(idx * 4);
            if (writeChannelFrame(mem, src, ch, width, lines, now)) {
                self.int_status |= @as(u32, 1) << shift;
                any_done = true;
            } else {
                self.int_status |= @as(u32, 2) << shift;
            }
        }
        if (any_done) {
            self.frame_count +%= 1;
            self.int_status |= bits.int_vsync;
        }
    }
};

fn readWdma(ch: *const WdmaChannel, field: u32) u32 {
    return switch (field) {
        0x0 => ch.enable,
        0x4 => ch.base,
        0x8 => ch.size,
        0xC => ch.stride,
        else => 0,
    };
}

fn writeWdma(ch: *WdmaChannel, field: u32, value: u32) void {
    switch (field) {
        0x0 => ch.enable = value & 1,
        0x4 => ch.base = value,
        0x8 => ch.size = value,
        0xC => ch.stride = value,
        else => {},
    }
}

fn writeChannelFrame(
    mem: Guest,
    src: frame_source.FrameSource,
    ch: WdmaChannel,
    width: u32,
    lines: u32,
    now: u64,
) bool {
    const stride: u32 = if (ch.stride >= width) ch.stride else width;
    const budget: u64 = if (ch.size > 0) ch.size else @as(u64, stride) * lines;
    src.frame(now, .{ .width = width, .lines = lines });
    var buf: [line_chunk]u8 = undefined;
    var row: u32 = 0;
    while (row < lines) : (row += 1) {
        const row_off = @as(u64, row) * stride;
        if (row_off >= budget) break;
        const row_cap: u32 = @intCast(@min(@as(u64, width), budget - row_off));
        const row_addr = std.math.add(u32, ch.base, @intCast(row_off)) catch return false;
        if (!writeRow(mem, src, row, row_addr, row_cap, &buf)) return false;
    }
    return true;
}

fn writeRow(
    mem: Guest,
    src: frame_source.FrameSource,
    row: u32,
    row_addr: u32,
    row_cap: u32,
    buf: *[line_chunk]u8,
) bool {
    var col: u32 = 0;
    while (col < row_cap) {
        const take: usize = @intCast(@min(row_cap - col, line_chunk));
        src.fill(row, col, buf[0..take]);
        const dst = std.math.add(u32, row_addr, col) catch return false;
        mem.write(dst, buf[0..take]) catch return false;
        col += @intCast(take);
    }
    return true;
}

fn dpReadThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *const SensorDp = @ptrCast(@alignCast(context));
    if (address < dp_base or address - dp_base >= window_size) return 0;
    const off = address - dp_base;
    return lanes.part(self.readDp(lanes.word(off)), lanes.lane(off), width);
}

fn dpWriteThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *SensorDp = @ptrCast(@alignCast(context));
    if (address < dp_base or address - dp_base >= window_size) return;
    const off = address - dp_base;
    const woff = lanes.word(off);
    self.writeDp(woff, lanes.merge(self.readDp(woff), lanes.lane(off), width, value));
}

fn ctrlReadThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *const SensorDp = @ptrCast(@alignCast(context));
    if (address < ctrl_base or address - ctrl_base >= window_size) return 0;
    const off = address - ctrl_base;
    return lanes.part(self.readCtrl(lanes.word(off)), lanes.lane(off), width);
}

fn ctrlWriteThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *SensorDp = @ptrCast(@alignCast(context));
    if (address < ctrl_base or address - ctrl_base >= window_size) return;
    const off = address - ctrl_base;
    const woff = lanes.word(off);
    self.writeCtrl(woff, lanes.merge(self.readCtrl(woff), lanes.lane(off), width, value));
}

test "HX6538 SensorDP captures a frame from FrameSource into guest memory and raises WDMA1/VSYNC IRQs" {
    const PatternSource = struct {
        frames: u32 = 0,
        fn frame(ctx: *anyopaque, _: u64, _: frame_source.Shape) void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            s.frames += 1;
        }
        fn fill(_: *anyopaque, row: u32, col: u32, out: []u8) void {
            for (out, 0..) |*b, i| {
                b.* = @truncate(row * 16 + col + i);
            }
        }
        fn close(_: *anyopaque) void {}
        const vtable: frame_source.FrameSource.VTable = .{ .frame = frame, .fill = fill, .close = close };
    };

    const mem = try store_memory.open();
    defer store_memory.close(mem);

    var pat: PatternSource = .{};
    const fs: frame_source.FrameSource = .{ .context = &pat, .vtable = &PatternSource.vtable };
    var dp: SensorDp = .{ .memory = mem, .source_ptr = &fs };

    const dst: u32 = 0x2200_1000;
    dp.writeDp(dp_regs.inp_enable, 1);
    dp.writeDp(dp_regs.inp_size, (2 << 16) | 4); // 4x2 frame
    dp.writeDp(dp_regs.wdma1_base, dst);
    dp.writeDp(dp_regs.wdma1_stride, 8);
    dp.writeDp(dp_regs.wdma1_enable, 1);
    dp.writeCtrl(ctrl_regs.ctrl, bits.ctrl_trigger);

    try std.testing.expectEqual(@as(u32, 1), pat.frames);
    try std.testing.expectEqual(@as(u32, 1), dp.readDp(dp_regs.frame_count));
    try std.testing.expect(dp.wdmaIrqAsserted(0));
    try std.testing.expect(dp.vsyncIrqAsserted());

    var row0: [4]u8 = undefined;
    var row1: [4]u8 = undefined;
    try mem.read(dst, &row0);
    try mem.read(dst + 8, &row1);
    try std.testing.expectEqualSlices(u8, &.{ 0, 1, 2, 3 }, &row0);
    try std.testing.expectEqualSlices(u8, &.{ 16, 17, 18, 19 }, &row1);

    dp.writeDp(dp_regs.int_clear, bits.int_wdma1_done | bits.int_vsync);
    try std.testing.expect(!dp.wdmaIrqAsserted(0));
    try std.testing.expect(!dp.vsyncIrqAsserted());
}
