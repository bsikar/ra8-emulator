//! PRCR: the SYSC write-protection register, so a locked write vanishes.
//!
//! The RA8D2 gates *writes* to whole families of SYSC-adjacent registers behind
//! one 16-bit register at 0x4001_E3FA (HUM Ch 13 "Register Write Protection
//! Function", Table 13.1 p 520-521). A write issued to a protected register
//! while its group bit is 0 is discarded by the hardware with no fault and no
//! status flag: the register simply keeps its old value. Reads are never gated.
//!
//! That silence is the whole reason to model it. The C tree's issue #131 was a
//! driver writing the entire VBATT backup file with PRCR locked: on silicon
//! every write vanished and the demo reported rw=BAD, while the emulator, which
//! modelled no protection at all, reported rw=ok. The emulator passed where the
//! bench failed. Ported from board_periph_prcr.c on dev.
//!
//!   PRCR (+0x00, 16b)  PRKEY[15:8] write key, PRC0/1/3/4/5 group bits
//!
//! This block owns its window rather than snooping it, which is the one place
//! it diverges from dev: dev leaves PRCR reads to the sparse register file, so
//! a read-back there returns the whole word the firmware wrote, key byte and
//! all. HUM Ch 13.2.1 p 522 makes PRKEY write-only, so a read here returns the
//! retained group bits with the key reading zero.
const std = @import("std");

const periph = @import("registry.zig");

const chip_root = @import("../root.zig");

/// PRCR geometry (HUM Ch 13.2.1 p 522): SYSC base 0x4001_E000 + 0x3FA.
pub const win_base: u32 = 0x4001_E3FA;
pub const win_span: u32 = 0x2;
/// Non-secure alias `PRCR_NS` (`0x5001_E3FE` -> canonical `0x4001_E3FE`).
const ns_win_base: u32 = 0x4001_E3FE;

/// PRKEY[7:0] lives in bits 15:8 and every write has to carry 0xA5.
pub const key = struct {
    pub const mask: u16 = 0xFF00;
    pub const value: u16 = 0xA500;
};

/// The group bits PRCR retains. Bit 2 and bits 7:6 are reserved and read zero.
pub const group = struct {
    /// PRC0: the clock generation circuit.
    pub const cgc: u16 = 0x0001;
    /// PRC1: low-power modes and the VBATT backup file.
    pub const lpm: u16 = 0x0002;
    /// PRC3: the power-voltage detector.
    const pvd: u16 = 0x0008;
    /// PRC4: security and privilege attribution.
    pub const sar: u16 = 0x0010;
    /// PRC5: reset control.
    pub const rst: u16 = 0x0020;
    pub const all: u16 = cgc | lpm | pvd | sar | rst;
};

/// The live unlock mask, plus the counters behind the end-of-run line.
pub const Prcr = struct {
    groups: u16 = 0,
    unlocks: u32 = 0,
    bad_key: u32 = 0,

    pub fn init() Prcr {
        return .{};
    }

    /// Untouched units stay out of the end-of-run report.
    pub fn quiet(self: *const Prcr) bool {
        return self.unlocks == 0 and self.bad_key == 0;
    }

    /// Whether every group in `mask` is write-enabled right now. This is the
    /// question a protected block asks before it accepts a store.
    pub fn unlocked(self: *const Prcr, mask: u16) bool {
        return self.groups & mask == mask;
    }

    pub fn read(self: *Prcr, address: u32, width: u3) u32 {
        const offset = address -% win_base;
        if (offset >= win_span) return 0;
        // PRKEY is write-only, so only the group byte answers.
        const word: u16 = self.groups;
        if (width >= 2 and offset == 0) return word;
        const shift: u4 = @intCast((offset & 1) * 8);
        return (@as(u32, word) >> shift) & 0xFF;
    }

    pub fn write(self: *Prcr, address: u32, width: u3, value: u32) void {
        const offset = address -% win_base;
        if (offset >= win_span) return;
        self.writeMask(offset, width, value, group.all);
    }

    fn writeMask(self: *Prcr, offset: u32, width: u3, value: u32, writable_mask: u16) void {
        // A byte store to the low half carries no key byte, so it can never
        // satisfy PRKEY and silicon drops it. Counting it as a bad key is the
        // honest answer: the firmware asked for an unlock it did not get.
        const word: u16 = if (width >= 2 and offset == 0)
            @truncate(value)
        else blk: {
            const shift: u4 = @intCast((offset & 1) * 8);
            break :blk @as(u16, @truncate(value & 0xFF)) << shift;
        };
        if (word & key.mask != key.value) {
            self.bad_key +%= 1;
            return;
        }
        const next_bits = word & writable_mask;
        self.groups = (self.groups & ~writable_mask) | next_bits;
        if (next_bits != 0) self.unlocks +%= 1;
    }

    pub fn block(self: *Prcr) periph.Block {
        return .{
            .name = "SYSC-PRCR",
            .base = win_base,
            .size = win_span,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
        };
    }

    /// Block covering canonicalized `PRCR_NS` (`0x5001_E3FE` -> `0x4001_E3FE`).
    pub fn nsBlock(self: *Prcr) periph.Block {
        return .{
            .name = "SYSC-PRCR-NS",
            .base = ns_win_base,
            .size = win_span,
            .context = self,
            .readFn = readNsThunk,
            .writeFn = writeNsThunk,
        };
    }
};

fn readNsThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *Prcr = @ptrCast(@alignCast(context));
    const offset = address -% ns_win_base;
    if (offset >= win_span) return 0;
    const word: u16 = self.groups & (group.all & ~group.rst);
    if (width >= 2 and offset == 0) return word;
    const shift: u4 = @intCast((offset & 1) * 8);
    return (@as(u32, word) >> shift) & 0xFF;
}

fn writeNsThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Prcr = @ptrCast(@alignCast(context));
    const offset = address -% ns_win_base;
    if (offset >= win_span) return;
    self.writeMask(offset, width, value, group.all & ~group.rst);
}

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *Prcr = @ptrCast(@alignCast(context));
    return self.read(address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Prcr = @ptrCast(@alignCast(context));
    self.write(address, width, value);
}

/// The word a firmware writes to unlock exactly `mask` and nothing else.
pub fn unlockWord(mask: u16) u16 {
    return key.value | (mask & group.all);
}

const prcr = @This();

test "a keyed write retains only the group bits" {
    var unit = prcr.Prcr.init();
    unit.write(prcr.win_base, 2, prcr.unlockWord(prcr.group.lpm));
    try std.testing.expect(unit.unlocked(prcr.group.lpm));
    try std.testing.expectEqual(@as(u16, prcr.group.lpm), unit.groups);
    try std.testing.expectEqual(@as(u32, 1), unit.unlocks);
}

test "a write without the 0xA5 key unlocks nothing and is counted" {
    var unit = prcr.Prcr.init();
    unit.write(prcr.win_base, 2, prcr.group.lpm);
    try std.testing.expect(!unit.unlocked(prcr.group.lpm));
    try std.testing.expectEqual(@as(u32, 1), unit.bad_key);
    try std.testing.expectEqual(@as(u32, 0), unit.unlocks);
}

test "a bad key leaves an earlier unlock standing" {
    var unit = prcr.Prcr.init();
    unit.write(prcr.win_base, 2, prcr.unlockWord(prcr.group.cgc | prcr.group.lpm));
    unit.write(prcr.win_base, 2, 0x1234);
    try std.testing.expect(unit.unlocked(prcr.group.cgc));
    try std.testing.expect(unit.unlocked(prcr.group.lpm));
    try std.testing.expectEqual(@as(u32, 1), unit.bad_key);
}

test "a keyed write with no group bits locks everything again" {
    var unit = prcr.Prcr.init();
    unit.write(prcr.win_base, 2, prcr.unlockWord(prcr.group.all));
    unit.write(prcr.win_base, 2, prcr.key.value);
    try std.testing.expect(!unit.unlocked(prcr.group.cgc));
    try std.testing.expectEqual(@as(u16, 0), unit.groups);
    // Only the first write enabled anything, so only it counts as an unlock.
    try std.testing.expectEqual(@as(u32, 1), unit.unlocks);
}

test "reserved bits are not retained" {
    var unit = prcr.Prcr.init();
    unit.write(prcr.win_base, 2, prcr.key.value | 0x00C4);
    try std.testing.expectEqual(@as(u16, 0), unit.groups);
}

test "unlocked asks for every group in the mask, not any of them" {
    var unit = prcr.Prcr.init();
    unit.write(prcr.win_base, 2, prcr.unlockWord(prcr.group.cgc));
    try std.testing.expect(unit.unlocked(prcr.group.cgc));
    try std.testing.expect(!unit.unlocked(prcr.group.cgc | prcr.group.rst));
}

test "the key byte reads back as zero" {
    var unit = prcr.Prcr.init();
    unit.write(prcr.win_base, 2, prcr.unlockWord(prcr.group.rst));
    try std.testing.expectEqual(@as(u32, prcr.group.rst), unit.read(prcr.win_base, 2));
    try std.testing.expectEqual(@as(u32, prcr.group.rst), unit.read(prcr.win_base, 1));
    try std.testing.expectEqual(@as(u32, 0), unit.read(prcr.win_base + 1, 1));
}

test "a byte store can never carry the key, so it unlocks nothing" {
    var unit = prcr.Prcr.init();
    unit.write(prcr.win_base, 1, prcr.group.lpm);
    try std.testing.expect(!unit.unlocked(prcr.group.lpm));
    try std.testing.expectEqual(@as(u32, 1), unit.bad_key);
}

test "a byte store to the high half carries the key on its own" {
    var unit = prcr.Prcr.init();
    unit.write(prcr.win_base + 1, 1, 0xA5);
    try std.testing.expectEqual(@as(u32, 0), unit.bad_key);
    try std.testing.expectEqual(@as(u16, 0), unit.groups);
}

test "an untouched unit stays out of the report" {
    var unit = prcr.Prcr.init();
    try std.testing.expect(unit.quiet());
    unit.write(prcr.win_base, 2, 0);
    try std.testing.expect(!unit.quiet());
}

test "the block answers for its own window through the bus" {
    var bus = chip_root.periph.registry.Bus.init(std.testing.allocator);
    defer bus.deinit();
    var unit = prcr.Prcr.init();
    try bus.add(unit.block());
    bus.write(prcr.win_base, 2, prcr.unlockWord(prcr.group.pvd));
    try std.testing.expectEqual(@as(u32, prcr.group.pvd), bus.read(prcr.win_base, 2));
    try std.testing.expect(unit.unlocked(prcr.group.pvd));
}

test "PRCR_NS preserves Secure PRC5 and blocks Non-secure writes to PRC5" {
    var bus = chip_root.periph.registry.Bus.init(std.testing.allocator);
    defer bus.deinit();
    var unit = prcr.Prcr.init();
    try bus.add(unit.block());
    try bus.add(unit.nsBlock());

    try std.testing.expect(bus.tryWrite(prcr.win_base, 2, prcr.unlockWord(prcr.group.rst | prcr.group.cgc)));
    try std.testing.expect(bus.tryWrite(prcr.ns_win_base, 2, prcr.unlockWord(prcr.group.rst | prcr.group.lpm)));
    try std.testing.expectEqual(@as(?u32, prcr.group.lpm), bus.tryRead(prcr.ns_win_base, 2));
    try std.testing.expectEqual(@as(?u32, prcr.group.rst | prcr.group.lpm), bus.tryRead(prcr.win_base, 2));
    try std.testing.expect(unit.unlocked(prcr.group.rst | prcr.group.lpm));
}

test "out-of-window PRCR accesses return zero and do not alias or count bad keys" {
    var unit = prcr.Prcr.init();
    unit.write(prcr.win_base + prcr.win_span, 2, prcr.unlockWord(prcr.group.cgc));
    unit.write(prcr.win_base - 2, 2, 0x1234);
    try std.testing.expect(unit.quiet());
    try std.testing.expectEqual(@as(u32, 0), unit.read(prcr.win_base + prcr.win_span, 2));
}
