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
pub const sel_nsec_base: u8 = 0b100;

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
