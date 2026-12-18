//! Hardware anti-rollback counters in extra MRAM (HUM Ch 7.2.20-7.2.24
//! pp 295-297, Ch 59.5.20-59.5.21 pp 3565-3566, Ch 59.7.4.9-59.7.4.10
//! pp 3596-3598, Ch 59.8.5 pp 3606-3607).
//!
//! Each counter starts blank at 0x0 and advances strictly monotonically one
//! bit at a time via the MACI Increment Counter command (`0x35`, `0xD0`):
//! bit 0 becomes 1, shifting existing set bits left (`0 -> 1 -> 3 -> 7 -> ...`).
//! Counters cannot be decremented and saturate silently at all ones.
//! `ARCLS` (`0x02E1_7930`) permanently locks individual counters when cleared
//! to 0; `ARCCS` (`0x02E1_7932`) selects whether `ARC_NSEC` is 4 x 64 bits,
//! 1 x 256 bits, or disabled.
const std = @import("std");

const Guest = @import("../../core/cpu/memory/guest/guest.zig").Guest;

const chip_root = @import("../../root.zig");
const store_memory = @import("../test_store_memory.zig");

pub const window = struct {
    pub const base: u32 = 0x02F2_7000;
    pub const size: u32 = 0x1000;
    pub const sec_addr: u32 = 0x02F2_7E00;
    pub const nsec_addr: u32 = 0x02F2_7E08;
    pub const oembl_addr: u32 = 0x02F2_7E28;
    pub const bytes: usize = 48;
};

pub const arcls_addr: u32 = 0x02E1_7930;
pub const arccs_addr: u32 = 0x02E1_7932;

pub const sel_sec: u8 = 0b001;
pub const sel_oembl: u8 = 0b010;
const sel_nsec_base: u8 = 0b100;

pub const NsecMode = enum { disabled, four_64, one_256 };
pub const IncrementOutcome = enum { incremented, saturated, illegal };

pub fn modeOf(arccs: u16) NsecMode {
    return switch (arccs & 0x03) {
        0b00 => .four_64,
        0b01 => .one_256,
        else => .disabled,
    };
}

pub fn isLocked(cntsel: u8, arcls: u16, mode: NsecMode) bool {
    return switch (cntsel) {
        sel_sec => (arcls & 0x0001) == 0,
        sel_oembl => (arcls & 0x0020) == 0,
        sel_nsec_base...0b111 => nsecLocked(cntsel, arcls, mode),
        else => true,
    };
}

fn nsecLocked(cntsel: u8, arcls: u16, mode: NsecMode) bool {
    return switch (mode) {
        .disabled => true,
        .four_64 => blk: {
            const bit: u4 = @intCast(1 + (cntsel - sel_nsec_base));
            break :blk (arcls & (@as(u16, 1) << bit)) == 0;
        },
        .one_256 => (arcls & 0x001E) != 0x001E,
    };
}

pub const Counters = struct {
    sec: u64 = 0,
    nsec: [4]u64 = @splat(0),
    oembl: u64 = 0,

    pub fn blank(self: *const Counters) bool {
        return self.sec == 0 and self.oembl == 0 and
            self.nsec[0] == 0 and self.nsec[1] == 0 and
            self.nsec[2] == 0 and self.nsec[3] == 0;
    }

    pub fn secCount(self: *const Counters) u32 {
        return @popCount(self.sec);
    }

    pub fn oemblCount(self: *const Counters) u32 {
        return @popCount(self.oembl);
    }

    pub fn nsecCount(self: *const Counters, slot: u2, arccs: u16) u32 {
        return switch (modeOf(arccs)) {
            .disabled => 0,
            .four_64 => @popCount(self.nsec[slot]),
            .one_256 => @as(u32, @popCount(self.nsec[0])) +
                @as(u32, @popCount(self.nsec[1])) +
                @as(u32, @popCount(self.nsec[2])) +
                @as(u32, @popCount(self.nsec[3])),
        };
    }

    /// HUM Ch 59.7.4.10 pp 3597-3598: return the 64-bit counter slice for
    /// `MCNTSELR`, or null when the selector or `ARCCS` configuration is invalid.
    pub fn readSlice(self: *const Counters, cntsel: u8, arccs: u16) ?u64 {
        return switch (cntsel) {
            sel_sec => self.sec,
            sel_oembl => self.oembl,
            sel_nsec_base...0b111 => if (modeOf(arccs) == .disabled) null else self.nsec[cntsel - sel_nsec_base],
            else => null,
        };
    }

    /// HUM Ch 59.7.4.9 pp 3596-3597 and Ch 59.8.5 Figure 59.22 p 3607:
    /// advance the selected monotonic counter by one bit unless invalid or locked.
    pub fn increment(
        self: *Counters,
        cntsel: u8,
        arcls: u16,
        arccs: u16,
        read_oembl_prior: bool,
    ) IncrementOutcome {
        const mode = modeOf(arccs);
        if (cntsel == sel_oembl and !read_oembl_prior) return .illegal;
        if (isLocked(cntsel, arcls, mode)) return .illegal;
        return switch (cntsel) {
            sel_sec => advanceWord(&self.sec),
            sel_oembl => advanceWord(&self.oembl),
            sel_nsec_base...0b111 => self.advanceNsec(cntsel - sel_nsec_base, mode),
            else => .illegal,
        };
    }

    fn advanceNsec(self: *Counters, slot: u8, mode: NsecMode) IncrementOutcome {
        return switch (mode) {
            .disabled => .illegal,
            .four_64 => advanceWord(&self.nsec[slot]),
            .one_256 => advanceWide(&self.nsec),
        };
    }

    pub fn toBytes(self: *const Counters) [window.bytes]u8 {
        var out: [window.bytes]u8 = undefined;
        std.mem.writeInt(u64, out[0..8], self.sec, .little);
        for (self.nsec, 0..) |word, idx| {
            std.mem.writeInt(u64, out[8 + idx * 8 ..][0..8], word, .little);
        }
        std.mem.writeInt(u64, out[40..48], self.oembl, .little);
        return out;
    }

    pub fn syncToGuest(self: *const Counters, memory: Guest) !void {
        const bytes = self.toBytes();
        try memory.write(window.sec_addr, &bytes);
    }

    pub fn mapAndSync(self: *const Counters, memory: Guest) !void {
        memory.map(window.base, window.size) catch |err| switch (err) {
            error.Mapped => {},
            else => return err,
        };
        try self.syncToGuest(memory);
    }
};

fn advanceWord(word: *u64) IncrementOutcome {
    if (word.* == std.math.maxInt(u64)) return .saturated;
    word.* = (word.* << 1) | 1;
    return .incremented;
}

fn advanceWide(words: *[4]u64) IncrementOutcome {
    for (words) |*word| {
        if (word.* != std.math.maxInt(u64)) {
            word.* = (word.* << 1) | 1;
            return .incremented;
        }
    }
    return .saturated;
}

const arc = @This();

const maci = chip_root.periph.maci;

const mram = chip_root.periph.mram;

const enter_pe: u32 = mram.field.key | mram.field.mentry;

const leave_pe: u32 = mram.field.key;

fn reg(offset: u32) u32 {
    return mram.regs.base + offset;
}

fn programOtp(unit: *mram.Mram, target: u32, halfwords: []const u16) void {
    unit.write(reg(mram.regs.off_mentryr), 4, enter_pe);
    unit.write(reg(mram.regs.off_msaddr), 4, target);
    unit.commandWrite(1, maci.opcode.program);
    unit.commandWrite(1, @intCast(halfwords.len));
    for (halfwords) |word| {
        unit.commandWrite(2, word);
    }
    unit.commandWrite(1, maci.opcode.final);
}

fn arcCmd(unit: *mram.Mram, sel: u8, opcode: u8) void {
    unit.write(reg(mram.regs.off_mentryr), 4, enter_pe);
    unit.write(reg(mram.regs.off_mcntselr), 1, sel);
    unit.commandWrite(1, opcode);
    unit.commandWrite(1, maci.opcode.final);
}

test "ARC_SEC starts blank at zero and advances monotonically one bit per command" {
    const core = try store_memory.open();
    defer store_memory.close(core);
    var bus = chip_root.periph.registry.Bus.init(std.testing.allocator);
    defer bus.deinit();
    var unit = mram.Mram.init(std.testing.allocator);
    defer unit.deinit();
    try unit.attach(&bus, core);

    try std.testing.expectEqual(@as(u32, 0), try core.readWord(arc.window.sec_addr));
    try std.testing.expectEqual(@as(u32, 0), try core.readWord(arc.window.sec_addr + 4));

    arcCmd(&unit, arc.sel_sec, maci.opcode.increment_counter);
    try std.testing.expectEqual(@as(u64, 0b001), unit.counters.sec);
    try std.testing.expectEqual(@as(u32, 1), unit.counters.secCount());
    try std.testing.expectEqual(@as(u32, 1), try core.readWord(arc.window.sec_addr));

    arcCmd(&unit, arc.sel_sec, maci.opcode.increment_counter);
    try std.testing.expectEqual(@as(u64, 0b011), unit.counters.sec);
    try std.testing.expectEqual(@as(u32, 2), unit.counters.secCount());
    try std.testing.expectEqual(@as(u32, 3), try core.readWord(arc.window.sec_addr));

    arcCmd(&unit, arc.sel_sec, maci.opcode.read_counter);
    try std.testing.expectEqual(@as(u32, 3), unit.read(reg(mram.regs.off_mcntdtr0), 4));
    try std.testing.expectEqual(@as(u32, 0), unit.read(reg(mram.regs.off_mcntdtr1), 4));

    // MCNTDTR0/1 are read-only; firmware cannot forge counter readback.
    unit.write(reg(mram.regs.off_mcntdtr0), 4, 0);
    try std.testing.expectEqual(@as(u32, 1), unit.read_only);
    try std.testing.expectEqual(@as(u32, 3), unit.read(reg(mram.regs.off_mcntdtr0), 4));
}

test "ARC_SEC saturates at 64 bits without error" {
    var unit = mram.Mram.init(std.testing.allocator);
    defer unit.deinit();
    unit.counters.sec = std.math.maxInt(u64) >> 1;

    arcCmd(&unit, arc.sel_sec, maci.opcode.increment_counter);
    try std.testing.expectEqual(std.math.maxInt(u64), unit.counters.sec);
    try std.testing.expect(!unit.locked);

    arcCmd(&unit, arc.sel_sec, maci.opcode.increment_counter);
    try std.testing.expectEqual(std.math.maxInt(u64), unit.counters.sec);
    try std.testing.expect(!unit.locked);
    try std.testing.expectEqual(mram.field.mrdy, unit.read(reg(mram.regs.off_mstatr), 4));
}

test "ARCLS lock bits permanently block further increments with ILGCOMERR" {
    var unit = mram.Mram.init(std.testing.allocator);
    defer unit.deinit();

    // Clear ARCS_LK (bit 0 at 0x02E1_7930) while leaving ARCCS blank (0xFFFF).
    programOtp(&unit, arc.arcls_addr, &[_]u16{ 0xFFFE, 0xFFFF, 0xFFFF, 0xFFFF, 0xFFFF, 0xFFFF, 0xFFFF, 0xFFFF });
    try std.testing.expect(!unit.locked);

    arcCmd(&unit, arc.sel_sec, maci.opcode.increment_counter);
    try std.testing.expect(unit.locked);
    try std.testing.expectEqual(@as(u64, 0), unit.counters.sec);
    try std.testing.expect(unit.read(reg(mram.regs.off_mstatr), 4) & mram.field.ilgcomerr != 0);
    try std.testing.expect(unit.read(reg(mram.regs.off_mastat), 4) & mram.field.cmdlk != 0);
}

test "ARCCS controls ARC_NSEC disabled, 4x64, and 1x256 configurations" {
    var unit = mram.Mram.init(std.testing.allocator);
    defer unit.deinit();

    // Blank ARCCS (0xFFFF -> CNF_ARCNS=11b) disables ARC_NSEC.
    arcCmd(&unit, arc.sel_nsec_base, maci.opcode.increment_counter);
    try std.testing.expect(unit.locked);
    try std.testing.expectEqual(@as(u64, 0), unit.counters.nsec[0]);
    unit.commandWrite(1, maci.opcode.status_clear);

    // Configure 1x256 mode (CNF_ARCNS=01b -> 0xFFFD at 0x02E1_7932).
    programOtp(&unit, arc.arcls_addr, &[_]u16{ 0xFFFF, 0xFFFD, 0xFFFF, 0xFFFF, 0xFFFF, 0xFFFF, 0xFFFF, 0xFFFF });
    unit.counters.nsec[0] = std.math.maxInt(u64);
    arcCmd(&unit, arc.sel_nsec_base, maci.opcode.increment_counter);
    try std.testing.expect(!unit.locked);
    try std.testing.expectEqual(@as(u64, 1), unit.counters.nsec[1]);
    try std.testing.expectEqual(@as(u32, 65), unit.counters.nsecCount(0, 0xFFFD));

    // Read upper slice [127:64] via MCNTSELR = 101b (5).
    arcCmd(&unit, arc.sel_nsec_base + 1, maci.opcode.read_counter);
    try std.testing.expectEqual(@as(u32, 1), unit.read(reg(mram.regs.off_mcntdtr0), 4));
    try std.testing.expectEqual(@as(u32, 0), unit.read(reg(mram.regs.off_mcntdtr1), 4));
}

test "ARC_OEMBL increment requires an immediately preceding Read Counter" {
    var unit = mram.Mram.init(std.testing.allocator);
    defer unit.deinit();

    arcCmd(&unit, arc.sel_oembl, maci.opcode.increment_counter);
    try std.testing.expect(unit.locked);
    try std.testing.expectEqual(@as(u64, 0), unit.counters.oembl);
    unit.commandWrite(1, maci.opcode.status_clear);

    arcCmd(&unit, arc.sel_oembl, maci.opcode.read_counter);
    try std.testing.expect(!unit.locked);
    arcCmd(&unit, arc.sel_oembl, maci.opcode.increment_counter);
    try std.testing.expect(!unit.locked);
    try std.testing.expectEqual(@as(u64, 1), unit.counters.oembl);

    // A second increment without another preceding Read Counter is rejected.
    arcCmd(&unit, arc.sel_oembl, maci.opcode.increment_counter);
    try std.testing.expect(unit.locked);
    try std.testing.expectEqual(@as(u64, 1), unit.counters.oembl);
}

test "partial or interrupted counter updates leave counter consistent with silicon write granularity" {
    var unit = mram.Mram.init(std.testing.allocator);
    defer unit.deinit();

    // Advance once to version 1.
    arcCmd(&unit, arc.sel_sec, maci.opcode.increment_counter);
    try std.testing.expectEqual(@as(u32, 1), unit.counters.secCount());

    // Start an increment command (0x35) without 0xD0, then interrupt with Forced Stop (0xB3).
    unit.write(reg(mram.regs.off_mcntselr), 1, arc.sel_sec);
    unit.commandWrite(1, maci.opcode.increment_counter);
    unit.commandWrite(1, maci.opcode.forced_stop);
    try std.testing.expectEqual(@as(u32, 1), unit.counters.secCount());
    try std.testing.expect(!unit.locked);

    // Start an increment command and hit MCU reset before 0xD0 arrives: counter stays at 1.
    unit.write(reg(mram.regs.off_mcntselr), 1, arc.sel_sec);
    unit.commandWrite(1, maci.opcode.increment_counter);
    unit.resetController();
    try std.testing.expectEqual(@as(u32, 1), unit.counters.secCount());
    try std.testing.expectEqual(@as(u32, 0), unit.read(reg(mram.regs.off_mentryr), 4));

    // A multi-step advance (v1 -> v3) executes one hardware increment per bit; an
    // interruption after step 1 leaves an honest monotonic intermediate floor (2),
    // never retreating below 1 and never fabricating multi-command atomicity.
    arcCmd(&unit, arc.sel_sec, maci.opcode.increment_counter);
    unit.write(reg(mram.regs.off_mentryr), 4, leave_pe);
    unit.resetController();
    try std.testing.expectEqual(@as(u32, 2), unit.counters.secCount());
    try std.testing.expectEqual(@as(u64, 0b11), unit.counters.sec);
}
