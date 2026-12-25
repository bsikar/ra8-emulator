//! COMA's bring-up registers: RIPV (RIC), RRC, RCEC, and RCDC at the base of
//! the common agent, 0x403C_9000 (HUM Ch 31.3.1.1-31.3.1.4).
//!
//! RRC.RR resets the switch IP; rising edges are counted. RCEC enables the
//! switch clock (RCE, bit 16) and per-agent clocks (ACEi, bits 2:0, with
//! firmware also writing bits 6:0) via write-1-to-set semantics. RCDC clears
//! the corresponding RCEC bits when written with 1 and reads back as 0.
//!
//! Per HUM Ch 31.3.1.3, ETHA and GWCA have APB read access but no APB write
//! access while their agent clock is stopped (RCEC.RCE == 0 or RCEC.ACEi == 0).
const std = @import("std");

const lanes = @import("../lanes.zig");
const periph = @import("../registry.zig");
const regs = @import("regs.zig");

const chip_root = @import("../../root.zig");

pub const off = struct {
    pub const ric: u32 = 0x000;
    pub const rrc: u32 = 0x004;
    pub const rcec: u32 = 0x008;
    pub const rcdc: u32 = 0x00C;
    pub const span: u32 = 0x010;
};

pub const bit = struct {
    pub const rr: u32 = 1 << 0;
    pub const rce: u32 = 1 << 16;
    const ace_mask: u32 = 0x7F;
};

pub const Coma = struct {
    base: u32 = regs.cluster.coma,
    /// RIC, RRC and RCEC, in offset order.
    words: [3]u32 = .{ 0, 0, 0 },
    /// RRC.RR going from 0 to 1.
    resets: u32 = 0,
    writes: u32 = 0,

    pub fn quiet(self: *const Coma) bool {
        return self.writes == 0;
    }

    fn clockEnabled(self: *const Coma) bool {
        return self.words[2] & bit.rce != 0;
    }

    /// Whether agent `agent` (0 = ETHA0, 1 = ETHA1, 2 = GWCA0) is clocked.
    /// Both RCEC.RCE and RCEC.ACEi must be set (HUM Ch 31.3.1.3).
    pub fn agentClockEnabled(self: *const Coma, agent: u5) bool {
        return self.clockEnabled() and (self.words[2] & (@as(u32, 1) << agent) != 0);
    }

    pub fn read(self: *const Coma, address: u32, width: u3) u32 {
        if (width == 0 or address < self.base or address - self.base >= off.span) return 0;
        const offset = address - self.base;
        const word_off = lanes.word(offset);
        const whole: u32 = if (word_off == off.rcdc) 0 else self.words[word_off / 4];
        return lanes.part(whole, offset & 0x3, width);
    }

    pub fn write(self: *Coma, address: u32, width: u3, value: u32) void {
        if (width == 0 or address < self.base or address - self.base >= off.span) return;
        const offset = address - self.base;
        self.writes +|= 1;
        const word_off = lanes.word(offset);
        const lane = offset & 0x3;
        if (word_off == off.rcdc) {
            self.words[2] &= ~lanes.merge(0, lane, width, value);
            return;
        }
        if (word_off == off.rcec) {
            self.words[2] |= lanes.merge(0, lane, width, value) & (bit.rce | bit.ace_mask);
            return;
        }
        const slot = &self.words[word_off / 4];
        const next = lanes.merge(slot.*, lane, width, value);
        if (word_off == off.rrc and slot.* & bit.rr == 0 and next & bit.rr != 0) self.resets +|= 1;
        slot.* = next;
    }

    pub fn block(self: *Coma) periph.Block {
        return .{
            .name = "COMA",
            .base = self.base,
            .size = off.span,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
            .peekFn = readThunk,
        };
    }
};

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *const Coma = @ptrCast(@alignCast(context));
    return self.read(address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Coma = @ptrCast(@alignCast(context));
    self.write(address, width, value);
}

const test_coma = @This();

fn reg(unit: *const test_coma.Coma, offset: u32) u32 {
    return unit.base + offset;
}

test "a block nothing touched stays out of the report" {
    const unit: test_coma.Coma = .{};
    try std.testing.expect(unit.quiet());
    try std.testing.expectEqual(@as(u32, 0x403C_9000), unit.base);
}

test "the driver's RR pulse counts one reset and leaves RRC 0" {
    var unit: test_coma.Coma = .{};
    unit.write(reg(&unit, test_coma.off.rrc), 4, test_coma.bit.rr);
    unit.write(reg(&unit, test_coma.off.rrc), 4, 0);
    try std.testing.expectEqual(@as(u32, 1), unit.resets);
    try std.testing.expectEqual(@as(u32, 0), unit.read(reg(&unit, test_coma.off.rrc), 4));
    try std.testing.expect(!unit.quiet());
}

test "holding RR high is one reset, not one per store" {
    var unit: test_coma.Coma = .{};
    unit.write(reg(&unit, test_coma.off.rrc), 4, test_coma.bit.rr);
    unit.write(reg(&unit, test_coma.off.rrc), 4, test_coma.bit.rr);
    try std.testing.expectEqual(@as(u32, 1), unit.resets);
}

test "RCEC reads back and reports the switch clock" {
    var unit: test_coma.Coma = .{};
    try std.testing.expect(!unit.clockEnabled());
    unit.write(reg(&unit, test_coma.off.rcec), 4, test_coma.bit.rce | test_coma.bit.ace_mask);
    try std.testing.expect(unit.clockEnabled());
    try std.testing.expectEqual(@as(u32, 0x0001_007F), unit.read(reg(&unit, test_coma.off.rcec), 4));
}

test "RIC reads back what was written" {
    var unit: test_coma.Coma = .{};
    unit.write(reg(&unit, test_coma.off.ric), 4, 0x5);
    try std.testing.expectEqual(@as(u32, 0x5), unit.read(reg(&unit, test_coma.off.ric), 4));
}

test "the block puts RRC on the bus" {
    var bus = chip_root.periph.registry.Bus.init(std.testing.allocator);
    defer bus.deinit();
    var unit: test_coma.Coma = .{};
    try bus.add(unit.block());
    bus.write(0x403C_9004, 4, 1);
    try std.testing.expectEqual(@as(u32, 1), unit.resets);
}

test "RCEC sets bits monotonically and RCDC clears them" {
    var unit: test_coma.Coma = .{};
    const rcec_addr = reg(&unit, test_coma.off.rcec);
    const rcdc_addr = reg(&unit, test_coma.off.rcdc);

    // ACE0 without RCE keeps agent 0 internally disabled (HUM Ch 31.3.1.3).
    unit.write(rcec_addr, 4, 1 << 0);
    try std.testing.expect(!unit.clockEnabled());
    try std.testing.expect(!unit.agentClockEnabled(0));

    // Enabling RCE retains ACE0 and enables agent 0 without enabling agent 1.
    unit.write(rcec_addr, 4, test_coma.bit.rce);
    try std.testing.expect(unit.clockEnabled());
    try std.testing.expect(unit.agentClockEnabled(0));
    try std.testing.expect(!unit.agentClockEnabled(1));

    // Writing 0 to RCEC does not clear enabled clocks.
    unit.write(rcec_addr, 4, 0);
    try std.testing.expect(unit.agentClockEnabled(0));

    // RCDC clears individual agent clocks and reads back as 0.
    unit.write(rcdc_addr, 4, 1 << 0);
    try std.testing.expectEqual(@as(u32, 0), unit.read(rcdc_addr, 4));
    try std.testing.expect(unit.clockEnabled());
    try std.testing.expect(!unit.agentClockEnabled(0));

    // Re-enable ACE0 then clear RCE via RCDC.RCD; agent clock stops.
    unit.write(rcec_addr, 4, 1 << 0);
    try std.testing.expect(unit.agentClockEnabled(0));
    unit.write(rcdc_addr, 4, test_coma.bit.rce);
    try std.testing.expect(!unit.clockEnabled());
    try std.testing.expect(!unit.agentClockEnabled(0));
}

test "eth coma guards width zero and out-of-window addresses without resets, clock edits, or quiet flip" {
    var unit: test_coma.Coma = .{};
    unit.write(reg(&unit, test_coma.off.rrc), 0, test_coma.bit.rr);
    unit.write(reg(&unit, test_coma.off.rcec), 0, test_coma.bit.rce | 0x07);
    unit.write(unit.base - 4, 4, 0xFFFF_FFFF);
    unit.write(unit.base + test_coma.off.span, 4, 0xFFFF_FFFF);
    try std.testing.expect(unit.quiet());
    try std.testing.expectEqual(@as(u32, 0), unit.resets);
    try std.testing.expect(!unit.clockEnabled());

    unit.write(reg(&unit, test_coma.off.ric), 4, 0x1234_5678);
    try std.testing.expectEqual(@as(u32, 0), unit.read(reg(&unit, test_coma.off.ric), 0));
    try std.testing.expectEqual(@as(u32, 0), unit.read(unit.base - 4, 4));
}

test "eth coma block exposes peekFn and handles narrow byte writes on RCEC and RCDC" {
    var unit: test_coma.Coma = .{};
    const blk = unit.block();
    const peek = blk.peekFn orelse return error.MissingPeek;

    blk.writeFn(blk.context, reg(&unit, test_coma.off.rcec) + 2, 1, 0x01); // RCE (bit 16)
    blk.writeFn(blk.context, reg(&unit, test_coma.off.rcec), 1, 0x05); // ACE0 | ACE2
    try std.testing.expectEqual(@as(u32, 0x0001_0005), peek(blk.context, reg(&unit, test_coma.off.rcec), 4));
    try std.testing.expect(unit.agentClockEnabled(0));
    try std.testing.expect(unit.agentClockEnabled(2));

    blk.writeFn(blk.context, reg(&unit, test_coma.off.rcdc), 1, 0x01);
    try std.testing.expectEqual(@as(u32, 0x0001_0004), peek(blk.context, reg(&unit, test_coma.off.rcec), 4));
}

test "eth coma saturates resets and writes counters near maxInt without overflow panic" {
    var unit: test_coma.Coma = .{
        .resets = std.math.maxInt(u32),
        .writes = std.math.maxInt(u32),
    };
    unit.write(reg(&unit, test_coma.off.rrc), 4, test_coma.bit.rr);
    try std.testing.expectEqual(std.math.maxInt(u32), unit.resets);
    try std.testing.expectEqual(std.math.maxInt(u32), unit.writes);
    try std.testing.expect(!unit.quiet());
}
