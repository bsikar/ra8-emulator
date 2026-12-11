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
const lanes = @import("../lanes.zig");
const periph = @import("../registry.zig");
const regs = @import("regs.zig");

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
    pub const ace_mask: u32 = 0x7F;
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

    pub fn clockEnabled(self: *const Coma) bool {
        return self.words[2] & bit.rce != 0;
    }

    /// Whether agent `agent` (0 = ETHA0, 1 = ETHA1, 2 = GWCA0) is clocked.
    /// Both RCEC.RCE and RCEC.ACEi must be set (HUM Ch 31.3.1.3).
    pub fn agentClockEnabled(self: *const Coma, agent: u5) bool {
        return self.clockEnabled() and (self.words[2] & (@as(u32, 1) << agent) != 0);
    }

    pub fn read(self: *Coma, address: u32, width: u3) u32 {
        const offset = address -% self.base;
        if (offset >= off.span) return 0;
        const word_off = lanes.word(offset);
        const whole: u32 = if (word_off == off.rcdc) 0 else self.words[word_off / 4];
        return lanes.part(whole, offset & 0x3, width);
    }

    pub fn write(self: *Coma, address: u32, width: u3, value: u32) void {
        const offset = address -% self.base;
        if (offset >= off.span) return;
        self.writes +%= 1;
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
        if (word_off == off.rrc and slot.* & bit.rr == 0 and next & bit.rr != 0) self.resets += 1;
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
        };
    }
};

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *Coma = @ptrCast(@alignCast(context));
    return self.read(address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Coma = @ptrCast(@alignCast(context));
    self.write(address, width, value);
}
