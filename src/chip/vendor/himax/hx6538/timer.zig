//! Arm CMSDK APB Timer (`TIMER0..8`) for the Himax HX6538 (`DDI0479`).
//!
//! Register map (`WE2_device_addr.h`, `timer_disasm.txt`):
//!   +0x00 CTRL      [0]=EN [1]=EXTIN_EN [2]=EXTIN_CLK [3]=IRQ_EN
//!   +0x04 VALUE     current 32-bit down-counter
//!   +0x08 RELOAD    reload value copied after reaching 0
//!   +0x0C INTSTATUS / INTCLEAR (RO status bit 0, W1C clear bit 0)
const std = @import("std");

const lanes = @import("../../../periph/lanes.zig");
const registry = @import("../../../periph/registry.zig");

pub const channel_count: usize = 9;
const window_size: u32 = 0x1000;

pub const bases = [channel_count]u32{
    0x5500_A000,
    0x5500_B000,
    0x5500_C000,
    0x5500_D000,
    0x5500_E000,
    0x5500_F000,
    0x5600_9000,
    0x5600_A000,
    0x5600_B000,
};

pub const irqs = [channel_count]u16{ 34, 35, 36, 37, 38, 39, 47, 48, 49 };

pub const ctrl_bits = struct {
    pub const enable: u32 = 1 << 0;
    const irq_enable: u32 = 1 << 3;
    const write_mask: u32 = 0x0F;
};

pub const regs = struct {
    pub const ctrl: u32 = 0x00;
    pub const value: u32 = 0x04;
    pub const reload: u32 = 0x08;
    const int_status: u32 = 0x0C;
};

pub const Channel = struct {
    ctrl: u32 = 0,
    value: u32 = 0,
    reload: u32 = 0,
    int_pending: u32 = 0,

    pub fn block(self: *Channel, index: usize) registry.Block {
        return .{
            .name = "hx_timer",
            .base = bases[index],
            .size = window_size,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
            .peekFn = peekThunk,
        };
    }

    pub fn read(self: *const Channel, offset: u32) u32 {
        return switch (offset) {
            regs.ctrl => self.ctrl,
            regs.value => self.value,
            regs.reload => self.reload,
            regs.int_status => self.int_pending,
            else => 0,
        };
    }

    pub fn write(self: *Channel, offset: u32, val: u32) void {
        switch (offset) {
            regs.ctrl => self.ctrl = val & ctrl_bits.write_mask,
            regs.value => self.value = val,
            regs.reload => self.reload = val,
            regs.int_status => if (val & 1 != 0) {
                self.int_pending = 0;
            },
            else => {},
        }
    }

    fn tickCycles(self: *Channel, cycles_in: u64) bool {
        if (self.ctrl & ctrl_bits.enable == 0 or cycles_in == 0) return false;
        if (self.value == 0 and self.reload == 0) return false;
        var cycles = cycles_in;
        if (self.value == 0) {
            self.value = self.reload;
            cycles -= 1;
            if (cycles == 0) return false;
        }
        if (cycles <= self.value) {
            self.value -= @intCast(cycles);
            if (self.value == 0 and self.ctrl & ctrl_bits.irq_enable != 0) {
                self.int_pending = 1;
                return true;
            }
            return false;
        }
        return self.overflowTick(cycles);
    }

    fn overflowTick(self: *Channel, cycles: u64) bool {
        var after = cycles - self.value;
        var fired = false;
        if (self.ctrl & ctrl_bits.irq_enable != 0) {
            self.int_pending = 1;
            fired = true;
        }
        if (self.reload == 0) {
            self.value = 0;
        } else {
            const period = @as(u64, self.reload) + 1;
            after -= 1;
            self.value = @intCast(self.reload - (after % period));
        }
        return fired;
    }

    pub fn irqAsserted(self: *const Channel) bool {
        return self.int_pending != 0 and (self.ctrl & ctrl_bits.irq_enable != 0);
    }
};

pub const Bank = struct {
    channels: [channel_count]Channel = @splat(.{}),

    pub fn tick(self: *Bank, cycles: u64) void {
        self.tickMasked(cycles, 0x1FF);
    }

    pub fn tickMasked(self: *Bank, cycles: u64, clock_mask: u9) void {
        for (&self.channels, 0..) |*ch, idx| {
            if (((clock_mask >> @intCast(idx)) & 1) == 0) continue;
            _ = ch.tickCycles(cycles);
        }
    }
};

fn indexFor(address: u32) ?usize {
    for (bases, 0..) |base, idx| {
        if (address >= base and address < base + window_size) return idx;
    }
    return null;
}

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    if (width == 0) return 0;
    const ch: *const Channel = @ptrCast(@alignCast(context));
    const idx = indexFor(address) orelse return 0;
    const off = address - bases[idx];
    return lanes.part(ch.read(lanes.word(off)), lanes.lane(off), width);
}

fn peekThunk(context: *anyopaque, address: u32, width: u3) u32 {
    return readThunk(context, address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    if (width == 0) return;
    const ch: *Channel = @ptrCast(@alignCast(context));
    const idx = indexFor(address) orelse return;
    const off = address - bases[idx];
    const woff = lanes.word(off);
    const current = if (woff == regs.int_status) 0 else ch.read(woff);
    ch.write(woff, lanes.merge(current, lanes.lane(off), width, value));
}

const timer = @This();

test "CMSDK timer counts down, fires IRQ at zero, reloads RELOAD, and clears on W1C" {
    var bank: timer.Bank = .{};
    const ch = &bank.channels[0];
    ch.write(timer.regs.reload, 9);
    ch.write(timer.regs.value, 9);
    ch.write(timer.regs.ctrl, timer.ctrl_bits.enable | timer.ctrl_bits.irq_enable);

    try std.testing.expect(!ch.tickCycles(5));
    try std.testing.expectEqual(@as(u32, 4), ch.read(timer.regs.value));
    try std.testing.expect(!ch.irqAsserted());

    // Remaining 4 ticks reach zero and raise IRQ; next tick reloads RELOAD=9.
    try std.testing.expect(ch.tickCycles(4));
    try std.testing.expectEqual(@as(u32, 0), ch.read(timer.regs.value));
    try std.testing.expect(ch.irqAsserted());

    ch.write(timer.regs.int_status, 1);
    try std.testing.expect(!ch.irqAsserted());

    // 1 tick wraps 0 -> 9, 10 more ticks reach 0 (tick 10) and reload 9 (tick 11).
    try std.testing.expect(!ch.tickCycles(1));
    try std.testing.expectEqual(@as(u32, 9), ch.read(timer.regs.value));
    try std.testing.expect(ch.tickCycles(10));
    try std.testing.expectEqual(@as(u32, 9), ch.read(timer.regs.value));
    try std.testing.expect(ch.irqAsserted());

    ch.write(timer.regs.int_status, 1);
    try std.testing.expect(ch.tickCycles(9));
    try std.testing.expectEqual(@as(u32, 0), ch.read(timer.regs.value));
    ch.write(timer.regs.int_status, 1);
    try std.testing.expect(ch.tickCycles(11));
    try std.testing.expectEqual(@as(u32, 9), ch.read(timer.regs.value));
    try std.testing.expect(ch.irqAsserted());
}

test "hx6538 timer block enforces lane widths, zero-width guard, W1C byte lane, and out-of-window bounds" {
    var ch: timer.Channel = .{};
    const blk = ch.block(2);
    const base = timer.bases[2];
    try std.testing.expectEqual(base, blk.base);

    const peek = blk.peekFn orelse return error.MissingPeekFn;

    // Full word write + byte/halfword lane reads and writes via block thunks.
    blk.writeFn(blk.context, base + timer.regs.reload, 4, 0x1234_5678);
    try std.testing.expectEqual(@as(u32, 0x78), blk.readFn(blk.context, base + timer.regs.reload, 1));
    try std.testing.expectEqual(@as(u32, 0x34), peek(blk.context, base + timer.regs.reload + 2, 1));
    try std.testing.expectEqual(@as(u32, 0x1234), blk.readFn(blk.context, base + timer.regs.reload + 2, 2));

    // Zero-width read/write must be ignored without corrupting the register.
    try std.testing.expectEqual(@as(u32, 0), blk.readFn(blk.context, base + timer.regs.reload, 0));
    try std.testing.expectEqual(@as(u32, 0), peek(blk.context, base + timer.regs.reload, 0));
    blk.writeFn(blk.context, base + timer.regs.reload, 0, 0xFFFF_FFFF);
    try std.testing.expectEqual(@as(u32, 0x1234_5678), ch.read(timer.regs.reload));

    // Narrow byte merge updates only the addressed lane.
    blk.writeFn(blk.context, base + timer.regs.reload + 1, 1, 0xAB);
    try std.testing.expectEqual(@as(u32, 0x1234_AB78), ch.read(timer.regs.reload));

    // W1C INTSTATUS byte write to upper lane (+0x0D) does not clear bit 0; +0x0C does.
    ch.int_pending = 1;
    blk.writeFn(blk.context, base + 0x0D, 1, 0x01);
    try std.testing.expectEqual(@as(u32, 1), ch.read(0x0C));
    blk.writeFn(blk.context, base + 0x0C, 1, 0x01);
    try std.testing.expectEqual(@as(u32, 0), ch.read(0x0C));

    // Out-of-window address returns 0 and ignores writes.
    try std.testing.expectEqual(@as(u32, 0), blk.readFn(blk.context, 0x2000_0000, 4));
    blk.writeFn(blk.context, 0x2000_0000, 4, 0xDEAD_BEEF);
    try std.testing.expectEqual(@as(u32, 0x1234_AB78), ch.read(timer.regs.reload));
}

test "hx6538 timer tickCycles handles disabled, zero-cycle, one-shot, unmasked, and reload-on-zero edge cases" {
    var ch: timer.Channel = .{};
    ch.write(timer.regs.value, 5);
    ch.write(timer.regs.reload, 5);

    // Disabled channel does not decrement.
    try std.testing.expect(!ch.tickCycles(10));
    try std.testing.expectEqual(@as(u32, 5), ch.read(timer.regs.value));

    // Enabled with 0 cycles is a no-op.
    ch.write(timer.regs.ctrl, timer.ctrl_bits.enable);
    try std.testing.expect(!ch.tickCycles(0));
    try std.testing.expectEqual(@as(u32, 5), ch.read(timer.regs.value));

    // Counting to zero with IRQ disabled wraps without latching int_pending.
    try std.testing.expect(!ch.tickCycles(5));
    try std.testing.expectEqual(@as(u32, 0), ch.read(timer.regs.value));
    try std.testing.expectEqual(@as(u32, 0), ch.read(0x0C));
    try std.testing.expect(!ch.tickCycles(2));
    try std.testing.expectEqual(@as(u32, 4), ch.read(timer.regs.value));

    // One-shot mode (reload == 0): overflows to 0, fires IRQ once, then stops when value == 0.
    ch.write(timer.regs.reload, 0);
    ch.write(timer.regs.value, 3);
    ch.write(timer.regs.ctrl, timer.ctrl_bits.enable | timer.ctrl_bits.irq_enable);
    try std.testing.expect(ch.tickCycles(10));
    try std.testing.expectEqual(@as(u32, 0), ch.read(timer.regs.value));
    try std.testing.expect(ch.irqAsserted());
    ch.write(0x0C, 1);
    try std.testing.expect(!ch.tickCycles(10));
    try std.testing.expect(!ch.irqAsserted());
}

test "hx6538 timer overflowTick handles maxInt reload across large cycle skips and Bank.tick advances all channels" {
    var bank: timer.Bank = .{};
    const ch = &bank.channels[8];
    const max_u32 = std.math.maxInt(u32);
    ch.write(timer.regs.reload, max_u32);
    ch.write(timer.regs.value, 10);
    ch.write(timer.regs.ctrl, timer.ctrl_bits.enable | timer.ctrl_bits.irq_enable);

    // 10 cycles hit zero; remaining (1 << 32) + 5 wraps 1 full period + 5 cycles from reload.
    const skip: u64 = 10 + (@as(u64, 1) << 32) + 5;
    try std.testing.expect(ch.tickCycles(skip));
    try std.testing.expectEqual(@as(u32, max_u32 - 4), ch.read(timer.regs.value));
    try std.testing.expect(ch.irqAsserted());

    // Bank.tick advances every enabled channel independently.
    bank.channels[0].write(timer.regs.value, 7);
    bank.channels[0].write(timer.regs.ctrl, timer.ctrl_bits.enable);
    bank.channels[4].write(timer.regs.value, 12);
    bank.channels[4].write(timer.regs.ctrl, timer.ctrl_bits.enable);
    bank.tick(5);
    try std.testing.expectEqual(@as(u32, 2), bank.channels[0].read(timer.regs.value));
    try std.testing.expectEqual(@as(u32, 7), bank.channels[4].read(timer.regs.value));
    try std.testing.expectEqual(@as(usize, 9), timer.bases.len);
    try std.testing.expectEqual(@as(usize, 9), timer.irqs.len);
}

test "hx6538 timer masks CTRL writes, ignores unmapped offsets, preserves W1C on zero write, and gates irqAsserted" {
    var ch: timer.Channel = .{};
    ch.write(timer.regs.ctrl, 0xFFFF_FFFF);
    try std.testing.expectEqual(@as(u32, 0x0F), ch.read(timer.regs.ctrl));

    // Unmapped register offsets read 0 and ignore writes.
    ch.write(0x10, 0xCAFE_BABE);
    try std.testing.expectEqual(@as(u32, 0), ch.read(0x10));

    // Writing 0 to INTSTATUS does not clear pending; disabling IRQ_EN masks irqAsserted.
    ch.write(timer.regs.value, 1);
    try std.testing.expect(ch.tickCycles(1));
    try std.testing.expect(ch.irqAsserted());
    ch.write(0x0C, 0);
    try std.testing.expectEqual(@as(u32, 1), ch.read(0x0C));
    try std.testing.expect(ch.irqAsserted());

    ch.write(timer.regs.ctrl, timer.ctrl_bits.enable);
    try std.testing.expectEqual(@as(u32, 1), ch.read(0x0C));
    try std.testing.expect(!ch.irqAsserted());
}

test "HX6538 timer bank tickMasked skips channels whose SCU clock bit is cleared" {
    var bank: Bank = .{};
    bank.channels[0].write(regs.reload, 10);
    bank.channels[0].write(regs.value, 10);
    bank.channels[0].write(regs.ctrl, ctrl_bits.enable);
    bank.channels[1].write(regs.reload, 10);
    bank.channels[1].write(regs.value, 10);
    bank.channels[1].write(regs.ctrl, ctrl_bits.enable);

    bank.tickMasked(4, 0b000000001);
    try std.testing.expectEqual(@as(u32, 6), bank.channels[0].read(regs.value));
    try std.testing.expectEqual(@as(u32, 10), bank.channels[1].read(regs.value));
}
