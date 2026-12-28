//! CPSCU: the chip-level security attribution words for the bus initiators,
//! the bus-initiator MPUs and the second CPU, and the gate in front of them.
//!
//! The CPSCU window at 0x4000_8000 carries the attribution the Secure boot
//! writes before it hands anything to the Non-Secure world. Two of its words
//! already have a home: IPCSAR and IPCPAR live in ipc/attr.zig, because they
//! attribute the mailbox channels and the mailbox is what reports them. This
//! file is the rest of what the firmware in this tree touches: the three bus
//! controller words, the two bus-initiator MPU words, and the CPU attribution word.
//!
//! WHAT THE FIRMWARE DOES WITH THEM. cpu1_pingpong_ipc's trustzone_init.zig
//! writes all six in one protected scope, immediately before it releases the
//! second core, and says why in its own comment: "With these at cold-reset
//! defaults the M33's view of NS peripherals is gated by the chip's bus
//! arbiter; the CPU1 SAU init in cpu1_main.zig alone is not sufficient to reach
//! IPCSAR-attributed channels."
//!
//! WHY THEY ARE MODELLED RATHER THAN LEFT TO THE SPARSE BUS, which is the
//! same argument pscu.zig makes for PSARB..PSARE next door. An unmodelled
//! address is answered out of an unmodelled cell, and that cell alternates 0
//! and 0xFFFF_FFFF on repeated reads. For an attribution word those two
//! values are "everything Secure" and "everything given away", the two
//! opposite answers, and which one a driver gets is a function of how often
//! the address has been touched. No image in this tree reads one back yet,
//! so what the run gains today is the PRC4 gate below and a report that says
//! what the boot delegated; the determinism is for the image that does.
//!
//! EVERY WORD IS GATED BY PRCR_S.PRC4, the same gate ipc/attr.zig holds and
//! the reason this is a block rather than a shadow. A store issued with PRC4
//! shut is discarded by silicon with no fault and no status bit. The
//! firmware opens PRC4 and PRC1 together across the whole release sequence
//! for exactly that reason, so the happy path is unaffected and what the
//! gate catches is a firmware that forgot.
//!
//! THE RESERVED CHECK RUNS BEFORE THE GATE, the cut spi.zig already made
//! between a malformed access and a disabled channel: an offset that is not
//! a register is not a register whether or not PRC4 was open, so it is
//! counted as reserved and never as refused.
//!
//! RESET IS ZERO ON ALL SIX. The active-high convention across this window
//! is that a set bit is the permissive state, so all-zero is "everything
//! Secure", which is the cold-reset state ra8_hal/dual_core.zig names for the one
//! word it talks about ("CPUSAR.CPUSA1 defaults Secure") and the same reset
//! pscu.zig records for the peripheral attribution words.
//!
//! RECORDED, NOT ENFORCED, the line the SAU and IPC attribution models both
//! hold. Nothing here refuses an access because an initiator was left Secure:
//! this board has no bus arbiter and no bus-initiator MPU to refuse on behalf of,
//! and a refusal invented out of a register value would be a register file
//! pretending to be a decision.
const std = @import("std");

const lanes = @import("../lanes.zig");
const periph = @import("../registry.zig");
const prcr = @import("../prcr.zig");

const chip_root = @import("../../root.zig");

/// SRAMSAR, SRAMSABAR0..3 and SRAMESAR, in windows of their own.
pub const sram = @import("sram.zig");

/// The window, from the first register to one past the last.
pub const win_base: u32 = 0x4000_8100;
pub const win_span: u32 = 0x74;

/// Offsets from win_base (trustzone_init.zig, absolute addresses in the
/// source: 0x4000_8100, _8104, _8110, _8130, _8134, _8170).
pub const off = struct {
    pub const bussara: u32 = 0x00;
    pub const bussarb: u32 = 0x04;
    pub const bussarc: u32 = 0x10;
    pub const mmpusara: u32 = 0x30;
    pub const mmpusarb: u32 = 0x34;
    pub const cpusar: u32 = 0x70;
};

/// The six words, in the order the unit stores them.
pub const Register = enum(usize) {
    bussara = 0,
    bussarb,
    bussarc,
    mmpusara,
    mmpusarb,
    cpusar,
};

pub const register_count: usize = 6;

/// Offset per slot, parallel to Register.
pub const layout = [register_count]u32{
    off.bussara,
    off.bussarb,
    off.bussarc,
    off.mmpusara,
    off.mmpusarb,
    off.cpusar,
};

/// Reset: every initiator Secure.
pub const reset: u32 = 0;

/// The six words, and what the gate turned away.
pub const Unit = struct {
    words: [register_count]u32 = @splat(reset),
    /// Stores that landed on a register with PRC4 open.
    writes: u32 = 0,
    /// Stores silicon would have discarded, because PRC4 was shut.
    locked_writes: u32 = 0,
    /// Stores that named an offset in the window that is not a register.
    reserved_writes: u32 = 0,
    /// The protection model this board owns. Null until wired, and a block
    /// that was never wired accepts nothing, which is the safe direction.
    protection: ?*const prcr.Prcr = null,

    pub fn init(protection: *const prcr.Prcr) Unit {
        return .{ .protection = protection };
    }

    /// Untouched units stay out of the end-of-run report.
    pub fn quiet(self: *const Unit) bool {
        return self.writes == 0 and self.locked_writes == 0 and self.reserved_writes == 0;
    }

    /// Whether PRC4 is open right now. Asked once per store and never for a
    /// read: HUM Ch 13 gates writes only.
    fn open(self: *const Unit) bool {
        const gate = self.protection orelse return false;
        return gate.unlocked(prcr.group.sar);
    }

    pub fn wordOf(self: *const Unit, register: Register) u32 {
        return self.words[@backingInt(register)];
    }

    /// True once any initiator has been handed to the Non-Secure world.
    pub fn anyDelegated(self: *const Unit) bool {
        for (self.words) |word| {
            if (word != reset) return true;
        }
        return false;
    }

    /// Which register an offset lands in, or null for the gaps between them.
    fn slotOf(offset: u32) ?usize {
        const aligned = offset & ~@as(u32, 0x3);
        for (layout, 0..) |at, slot| {
            if (at == aligned) return slot;
        }
        return null;
    }

    pub fn read(self: *const Unit, address: u32, width: u3) u32 {
        if (width == 0 or address < win_base or address - win_base >= win_span) return 0;
        const offset = address - win_base;
        const slot = slotOf(offset) orelse return 0;
        return lanes.part(self.words[slot], offset & 0x3, width);
    }

    pub fn write(self: *Unit, address: u32, width: u3, value: u32) void {
        if (width == 0 or address < win_base or address - win_base >= win_span) return;
        const offset = address - win_base;
        const slot = slotOf(offset) orelse {
            self.reserved_writes +|= 1;
            return;
        };
        if (!self.open()) {
            self.locked_writes +|= 1;
            return;
        }
        const word = &self.words[slot];
        word.* = lanes.merge(word.*, offset & 0x3, width, value);
        self.writes +|= 1;
    }

    pub fn block(self: *Unit) periph.Block {
        return .{
            .name = "CPSCU-SAR",
            .base = win_base,
            .size = win_span,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
            .peekFn = readThunk,
        };
    }
};

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *const Unit = @ptrCast(@alignCast(context));
    return self.read(address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Unit = @ptrCast(@alignCast(context));
    self.write(address, width, value);
}

const cpscu = @This();

const test_prcr = chip_root.periph.prcr;

/// A gate with PRC4 open, and one with everything locked.
fn test_gate(open: bool) test_prcr.Prcr {
    var unit = test_prcr.Prcr.init();
    if (open) unit.write(test_prcr.win_base, 2, test_prcr.unlockWord(test_prcr.group.sar));
    return unit;
}

fn test_at(offset: u32) u32 {
    return cpscu.win_base + offset;
}

test "reset leaves every initiator Secure" {
    var lock = test_gate(false);
    const unit = cpscu.Unit.init(&lock);
    try std.testing.expect(unit.quiet());
    try std.testing.expect(!unit.anyDelegated());
    for (unit.words) |word| {
        try std.testing.expectEqual(cpscu.reset, word);
    }
}

test "an untouched unit stays out of the report" {
    var lock = test_gate(true);
    const unit = cpscu.Unit.init(&lock);
    try std.testing.expect(unit.quiet());
}

test "with PRC4 open the six words land" {
    var lock = test_gate(true);
    var unit = cpscu.Unit.init(&lock);
    unit.write(test_at(cpscu.off.bussara), 4, 1);
    unit.write(test_at(cpscu.off.bussarb), 4, 1);
    unit.write(test_at(cpscu.off.bussarc), 4, 1);
    unit.write(test_at(cpscu.off.mmpusara), 4, 0xFFFF_FFFF);
    unit.write(test_at(cpscu.off.mmpusarb), 4, 0xFFFF_FFFF);
    unit.write(test_at(cpscu.off.cpusar), 4, 0);
    try std.testing.expectEqual(@as(u32, 6), unit.writes);
    try std.testing.expectEqual(@as(u32, 0), unit.locked_writes);
    try std.testing.expectEqual(@as(u32, 1), unit.wordOf(.bussara));
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFFF), unit.wordOf(.mmpusarb));
    try std.testing.expectEqual(@as(u32, 0), unit.wordOf(.cpusar));
    try std.testing.expect(unit.anyDelegated());
    try std.testing.expect(!unit.quiet());
}

test "with PRC4 shut the word never lands" {
    var lock = test_gate(false);
    var unit = cpscu.Unit.init(&lock);
    unit.write(test_at(cpscu.off.mmpusara), 4, 0xFFFF_FFFF);
    try std.testing.expectEqual(@as(u32, 0), unit.wordOf(.mmpusara));
    try std.testing.expectEqual(@as(u32, 1), unit.locked_writes);
    try std.testing.expectEqual(@as(u32, 0), unit.writes);
    try std.testing.expect(!unit.anyDelegated());
    try std.testing.expect(!unit.quiet());
}

test "relocking PRC4 stops the next store, and keeps what landed" {
    var lock = test_gate(true);
    var unit = cpscu.Unit.init(&lock);
    unit.write(test_at(cpscu.off.bussara), 4, 1);
    lock.write(test_prcr.win_base, 2, test_prcr.unlockWord(0));
    unit.write(test_at(cpscu.off.bussarb), 4, 1);
    try std.testing.expectEqual(@as(u32, 1), unit.wordOf(.bussara));
    try std.testing.expectEqual(@as(u32, 0), unit.wordOf(.bussarb));
    try std.testing.expectEqual(@as(u32, 1), unit.locked_writes);
}

test "another group open is not PRC4" {
    var open_other = test_prcr.Prcr.init();
    open_other.write(test_prcr.win_base, 2, test_prcr.unlockWord(test_prcr.group.lpm));
    var unit = cpscu.Unit.init(&open_other);
    unit.write(test_at(cpscu.off.cpusar), 4, 3);
    try std.testing.expectEqual(@as(u32, 0), unit.wordOf(.cpusar));
    try std.testing.expectEqual(@as(u32, 1), unit.locked_writes);
}

test "a read is never gated" {
    var lock = test_gate(true);
    var unit = cpscu.Unit.init(&lock);
    unit.write(test_at(cpscu.off.bussarc), 4, 0xA5A5_1234);
    lock.write(test_prcr.win_base, 2, test_prcr.unlockWord(0));
    try std.testing.expectEqual(@as(u32, 0xA5A5_1234), unit.read(test_at(cpscu.off.bussarc), 4));
}

test "a gap in the window is not a register" {
    var lock = test_gate(true);
    var unit = cpscu.Unit.init(&lock);
    unit.write(test_at(0x08), 4, 0xFFFF_FFFF);
    try std.testing.expectEqual(@as(u32, 1), unit.reserved_writes);
    try std.testing.expectEqual(@as(u32, 0), unit.writes);
    try std.testing.expectEqual(@as(u32, 0), unit.read(test_at(0x08), 4));
    try std.testing.expect(!unit.anyDelegated());
}

test "a reserved offset is reserved whether or not PRC4 is open" {
    var lock = test_gate(false);
    var unit = cpscu.Unit.init(&lock);
    unit.write(test_at(0x08), 4, 0xFFFF_FFFF);
    try std.testing.expectEqual(@as(u32, 1), unit.reserved_writes);
    try std.testing.expectEqual(@as(u32, 0), unit.locked_writes);
}

test "a byte store names its own lane" {
    var lock = test_gate(true);
    var unit = cpscu.Unit.init(&lock);
    unit.write(test_at(cpscu.off.mmpusarb) + 2, 1, 0xAB);
    try std.testing.expectEqual(@as(u32, 0x00AB_0000), unit.wordOf(.mmpusarb));
    try std.testing.expectEqual(@as(u32, 0xAB), unit.read(test_at(cpscu.off.mmpusarb) + 2, 1));
}

test "a store does not bleed into the next register" {
    var lock = test_gate(true);
    var unit = cpscu.Unit.init(&lock);
    unit.write(test_at(cpscu.off.mmpusara), 4, 0xFFFF_FFFF);
    try std.testing.expectEqual(@as(u32, 0), unit.wordOf(.mmpusarb));
}

test "an unwired unit accepts nothing" {
    var unit = cpscu.Unit{};
    unit.write(test_at(cpscu.off.bussara), 4, 1);
    try std.testing.expectEqual(@as(u32, 0), unit.wordOf(.bussara));
    try std.testing.expectEqual(@as(u32, 1), unit.locked_writes);
}

test "the block covers every register and nothing past the last" {
    var lock = test_gate(true);
    var unit = cpscu.Unit.init(&lock);
    const window = unit.block();
    try std.testing.expectEqual(cpscu.win_base, window.base);
    try std.testing.expectEqual(cpscu.win_span, window.size);
    for (cpscu.layout) |offset| {
        try std.testing.expect(offset < window.size);
    }
    try std.testing.expectEqual(@as(usize, cpscu.register_count), cpscu.layout.len);
}

test {
    _ = sram;
}

test "cpscu guards width zero and out-of-window addresses without flipping quiet" {
    var lock = test_gate(true);
    var unit = cpscu.Unit.init(&lock);
    unit.write(test_at(cpscu.off.bussara), 0, 0xFFFF_FFFF);
    unit.write(cpscu.win_base - 4, 4, 0xFFFF_FFFF);
    unit.write(cpscu.win_base + cpscu.win_span, 4, 0xFFFF_FFFF);
    try std.testing.expect(unit.quiet());
    try std.testing.expectEqual(@as(u32, 0), unit.reserved_writes);

    unit.write(test_at(cpscu.off.bussara), 4, 0x1234_5678);
    try std.testing.expectEqual(@as(u32, 0), unit.read(test_at(cpscu.off.bussara), 0));
    try std.testing.expectEqual(@as(u32, 0), unit.read(cpscu.win_base - 4, 4));
}

test "cpscu block exposes read, peek, and write thunks" {
    var lock = test_gate(true);
    var unit = cpscu.Unit.init(&lock);
    const blk = unit.block();
    const peek = blk.peekFn orelse return error.MissingPeek;

    blk.writeFn(blk.context, test_at(cpscu.off.cpusar), 4, 0x0000_0003);
    try std.testing.expectEqual(@as(u32, 0x0000_0003), peek(blk.context, test_at(cpscu.off.cpusar), 4));
    try std.testing.expectEqual(@as(u32, 0x0000_0003), blk.readFn(blk.context, test_at(cpscu.off.cpusar), 4));
}

test "cpscu saturates writes, locked_writes, and reserved_writes near maxInt" {
    var lock = test_gate(true);
    var unit = cpscu.Unit.init(&lock);
    unit.writes = std.math.maxInt(u32);
    unit.reserved_writes = std.math.maxInt(u32);
    unit.write(test_at(cpscu.off.bussara), 4, 1);
    unit.write(test_at(0x08), 4, 1);
    try std.testing.expectEqual(std.math.maxInt(u32), unit.writes);
    try std.testing.expectEqual(std.math.maxInt(u32), unit.reserved_writes);

    var shut = test_gate(false);
    var locked_unit = cpscu.Unit.init(&shut);
    locked_unit.locked_writes = std.math.maxInt(u32);
    locked_unit.write(test_at(cpscu.off.bussara), 4, 1);
    try std.testing.expectEqual(std.math.maxInt(u32), locked_unit.locked_writes);
    try std.testing.expect(!locked_unit.quiet());
}
