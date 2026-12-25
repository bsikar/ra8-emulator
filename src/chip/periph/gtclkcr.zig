//! GTCLKCR GPT clock-domain register (0x4032_3F10, 32b, HUM Ch 22.2.47/22.10.1).
//!
//! BPEN (b0) ties GTCLK to PCLKA. Writable only while MSTPCRE.MSTPE31 = 1
//! (module-stopped); writes after module release are rejected and counted.
//! Downstream write-drop consequences and PCLKA frequency are not modelled.
const std = @import("std");

const mstp = @import("mstp/mstp.zig");
const periph = @import("registry.zig");

const chip_root = @import("../root.zig");

pub const win_base: u32 = 0x4032_3F10;
pub const win_span: u32 = 4;

/// The GPT family's first channel, whose module-stop bit is MSTPCRE.MSTPE31,
/// the bit HUM Ch 22.2.47 names. The register is bank-wide, one instance.
const bank_base: u32 = 0x4032_2000;

pub const bit = struct {
    /// BPEN: PCLKA and GTCLK run synchronously.
    const bpen: u32 = 1 << 0;
};

pub const Unit = struct {
    /// The board's live module-stop model, not a copy of it.
    modules: *const mstp.Mstp,
    value: u32 = 0,
    /// Stores that landed.
    stores: u32 = 0,
    /// Stores prohibited because the GPT block was already released.
    prohibited_running: u32 = 0,

    pub fn init(modules: *const mstp.Mstp) Unit {
        return .{ .modules = modules };
    }

    pub fn quiet(self: *const Unit) bool {
        return self.stores == 0 and self.prohibited_running == 0;
    }

    /// Whether the bank's clock domain was ever tied, which is what a later
    /// slice needs to decide if a GPT channel should answer at all.
    pub fn programmed(self: *const Unit) bool {
        return self.value & bit.bpen != 0;
    }

    /// True while MSTPCRE.MSTPE31 still reads 1, which is the only window the
    /// register may be changed in.
    fn stopped(self: *const Unit) bool {
        return self.modules.stopped(bank_base);
    }

    pub fn read(self: *const Unit, address: u32, width: u3) u32 {
        if (width == 0 or address < win_base or address - win_base >= win_span) return 0;
        return self.value;
    }

    pub fn write(self: *Unit, address: u32, width: u3, value: u32) void {
        if (width == 0 or address < win_base or address - win_base >= win_span) return;
        if (!self.stopped()) {
            self.prohibited_running +|= 1;
            return;
        }
        self.value = value;
        self.stores +|= 1;
    }

    pub fn block(self: *Unit) periph.Block {
        return .{
            .name = "GTCLKCR",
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

const gtclkcr = @This();

const test_mstp = chip_root.periph.mstp;

const Fixture = struct {
    modules: test_mstp.Mstp,
    unit: gtclkcr.Unit,

    fn init(self: *Fixture) void {
        self.modules = .{};
        self.unit = gtclkcr.Unit.init(&self.modules);
    }

    /// Clear MSTPCRE.MSTPE31, the way ra8_mstp_enable releases the bank.
    fn release(self: *Fixture) void {
        const mstpcre = test_mstp.win_base + 0x10;
        const now = self.modules.readReg(mstpcre, 4);
        self.modules.applyWrite(mstpcre, 4, now & ~(@as(u32, 1) << 31));
    }

    fn store(self: *Fixture, value: u32) void {
        self.unit.write(gtclkcr.win_base, 4, value);
    }
};

test "nothing is said before firmware writes" {
    var fix: Fixture = undefined;
    fix.init();
    try std.testing.expect(fix.unit.quiet());
    try std.testing.expect(!fix.unit.programmed());
}

test "the bank comes up module-stopped, so the store lands" {
    var fix: Fixture = undefined;
    fix.init();
    try std.testing.expect(fix.modules.stopped(gtclkcr.bank_base));
    fix.store(gtclkcr.bit.bpen);
    try std.testing.expect(fix.unit.programmed());
    try std.testing.expectEqual(@as(u32, 1), fix.unit.stores);
    try std.testing.expectEqual(@as(u32, 0), fix.unit.prohibited_running);
}

test "a store after the module-stop release is prohibited" {
    var fix: Fixture = undefined;
    fix.init();
    fix.release();
    try std.testing.expect(!fix.modules.stopped(gtclkcr.bank_base));
    fix.store(gtclkcr.bit.bpen);
    try std.testing.expect(!fix.unit.programmed());
    try std.testing.expectEqual(@as(u32, 1), fix.unit.prohibited_running);
    try std.testing.expectEqual(@as(u32, 0), fix.unit.stores);
}

test "a prohibited store leaves what was there" {
    var fix: Fixture = undefined;
    fix.init();
    fix.store(gtclkcr.bit.bpen);
    fix.release();
    fix.store(0);
    try std.testing.expect(fix.unit.programmed());
    try std.testing.expectEqual(@as(u32, gtclkcr.bit.bpen), fix.unit.read(gtclkcr.win_base, 4));
}

test "the driver's own order works and the reverse does not" {
    var early: Fixture = undefined;
    early.init();
    early.store(gtclkcr.bit.bpen);
    early.release();
    try std.testing.expect(early.unit.programmed());

    var late: Fixture = undefined;
    late.init();
    late.release();
    late.store(gtclkcr.bit.bpen);
    try std.testing.expect(!late.unit.programmed());
}

test "a prohibited store alone breaks quiet" {
    var fix: Fixture = undefined;
    fix.init();
    fix.release();
    fix.store(gtclkcr.bit.bpen);
    try std.testing.expect(!fix.unit.quiet());
}

test "the register reads back what landed" {
    var fix: Fixture = undefined;
    fix.init();
    fix.store(gtclkcr.bit.bpen);
    try std.testing.expectEqual(@as(u32, 1), fix.unit.read(gtclkcr.win_base, 4));
}

test "gtclkcr guards width zero and out-of-window addresses without mutating state or quiet" {
    var fix: Fixture = undefined;
    fix.init();

    fix.unit.write(gtclkcr.win_base, 0, gtclkcr.bit.bpen);
    fix.unit.write(gtclkcr.win_base - 4, 4, gtclkcr.bit.bpen);
    fix.unit.write(gtclkcr.win_base + gtclkcr.win_span, 4, gtclkcr.bit.bpen);
    try std.testing.expect(fix.unit.quiet());
    try std.testing.expect(!fix.unit.programmed());

    fix.store(gtclkcr.bit.bpen);
    try std.testing.expectEqual(@as(u32, 0), fix.unit.read(gtclkcr.win_base, 0));
    try std.testing.expectEqual(@as(u32, 0), fix.unit.read(gtclkcr.win_base - 4, 4));
    try std.testing.expectEqual(@as(u32, 0), fix.unit.read(gtclkcr.win_base + gtclkcr.win_span, 4));
}

test "gtclkcr block exposes read, peek, and write thunks" {
    var fix: Fixture = undefined;
    fix.init();
    const blk = fix.unit.block();
    const peek = blk.peekFn orelse return error.MissingPeek;

    blk.writeFn(blk.context, gtclkcr.win_base, 4, gtclkcr.bit.bpen);
    try std.testing.expectEqual(@as(u32, gtclkcr.bit.bpen), peek(blk.context, gtclkcr.win_base, 4));
    try std.testing.expectEqual(@as(u32, gtclkcr.bit.bpen), blk.readFn(blk.context, gtclkcr.win_base, 4));
}

test "gtclkcr saturates stores and prohibited_running counters near maxInt" {
    var fix: Fixture = undefined;
    fix.init();
    fix.unit.stores = std.math.maxInt(u32);
    fix.store(gtclkcr.bit.bpen);
    try std.testing.expectEqual(std.math.maxInt(u32), fix.unit.stores);
    try std.testing.expect(!fix.unit.quiet());

    fix.release();
    fix.unit.prohibited_running = std.math.maxInt(u32);
    fix.store(0);
    try std.testing.expectEqual(std.math.maxInt(u32), fix.unit.prohibited_running);
    try std.testing.expect(!fix.unit.quiet());
}
