//! Module Stop Control: the MSTPCRA..E window, and the gate it holds over the
//! rest of the peripheral bus.
//!
//! Every RA8D2 peripheral has a module-stop bit in one of MSTPCRA..MSTPCRE
//! (R_MSTP at 0x4020_3000, HUM Ch 11.2.6..11.2.10 p 443-450). While that bit
//! is set the peripheral is clock-gated off: it does not answer the bus, so
//! its registers read zero and writes vanish. Out of reset every peripheral
//! bit is 1, and firmware has to clear the bit before it may touch the block.
//!
//! Without this, a driver that forgot to cancel module-stop worked perfectly
//! in the emulator and did nothing on silicon, because the bus answered every
//! register whether or not the block was clocked. That is the masked pass this
//! file ends, and it is also what makes the mandated read-back after an
//! ungate settle: MSTPCRx is real state here, not a sparse cell that toggles.
//!
//! A module-stop bit follows its peripheral's security attribution. Once the
//! Secure side delegates a peripheral to the Non-secure world (R_PSCU, the
//! PSARB..PSARE words next door at 0x4020_4000), that MSTPCRx bit is owned by
//! the Non-secure alias and a Secure write to it is MASKED: the bit does not
//! change. `attribution` is that block, read live on every store rather than
//! copied, so a delegation made mid-run takes effect on the next write. A
//! board built without one delegates nothing and every bit stays writable,
//! which is also what the part does out of reset.
//!
//! The shadow and the address -> bit table are plain data and arithmetic, so
//! everything below is tested directly rather than only through a full run.
const std = @import("std");

const chip_root = @import("../../root.zig");

pub const drops = @import("drops.zig");
const octaclk = @import("../octaclk.zig");
const periph = @import("../registry.zig");
const pscu = @import("../pscu.zig");
pub const table = @import("table.zig");

/// R_MSTP geometry (HUM Ch 11.2.6..11.2.10). The Non-secure alias at
/// 0x5020_3000 is folded onto this base by the bus before it ever gets here.
pub const win_base: u32 = 0x4020_3000;
pub const win_span: u32 = 0x14;

/// MSTPCRA..MSTPCRE.
pub const reg_count: u32 = 5;

/// Reset values (HUM Ch 11.2.6 p 443). MSTPCRA keeps SRAM0..3 (bits 0..3)
/// running because the stack lives there; everything else resets stopped.
const reset_a: u32 = 0xFFFF_FFF0;
pub const reset_rest: u32 = 0xFFFF_FFFF;

pub const Family = table.Family;
pub const families = table.families;
const Owner = table.Owner;
const ownerOf = table.ownerOf;

/// The MSTPCRA..E shadow, the gate it implies, and what the gate dropped.
pub const Mstp = struct {
    /// The security attribution words next door, or null on a board that
    /// has none, in which case nothing is delegated.
    attribution: ?*const pscu.Unit = null,
    /// The bus, read for which alias a store came through. Null treats
    /// every store as Secure, as a board without one always did.
    bus: ?*const periph.Bus = null,
    /// Secure stores whose bits the attribution mask refused to move.
    masked_writes: u32 = 0,
    /// The OCTACLK watch, or null on a board that has none. MSTPB16/B17 are
    /// the only bits in this window whose release has a precondition
    /// somewhere else (HUM Ch 11.2.7 Note 3).
    octa: ?*octaclk.Octa = null,
    regs: [reg_count]u32 = .{ reset_a, reset_rest, reset_rest, reset_rest, reset_rest },
    gated_reads: u32 = 0,
    gated_writes: u32 = 0,
    last_gated: []const u8 = "-",
    /// The same drops, split by peripheral, so the end of the run can ask the
    /// gate again and tell a probe from a driver that never ungated.
    dropped: drops.Log = .{},
    /// Selects RA8E1 per-channel GPT0..5 bits (MSTPE31..26).
    ra8e1: bool = false,

    pub fn reset(self: *Mstp) void {
        const attribution = self.attribution;
        const bus = self.bus;
        const octa = self.octa;
        self.* = .{
            .attribution = attribution,
            .bus = bus,
            .octa = octa,
        };
    }

    /// RA8E1 reset defaults (`R01UH1129EJ0110` §10.2.1): `MSTPCRA = 0xFFB7_7FFC`.
    pub fn resetRa8e1(self: *Mstp) void {
        self.reset();
        self.regs[0] = 0xFFB7_7FFC;
        self.ra8e1 = true;
    }

    fn packedId(self: *const Mstp, owner: Owner) ?u16 {
        return table.packedId(owner, self.ra8e1);
    }

    /// True while the peripheral owning `address` is unclocked. An address no
    /// family covers is never stopped, so an ungated or unported block answers
    /// exactly as it did before this slice.
    pub fn stopped(self: *const Mstp, address: u32) bool {
        const owner = ownerOf(address) orelse return false;
        const packed_id = self.packedId(owner) orelse return false;
        const register = packed_id >> 8;
        const bit: u5 = @intCast(packed_id & 0x1F);
        if (register >= reg_count) return false;
        return (self.regs[register] & (@as(u32, 1) << bit)) != 0;
    }

    /// Record an access the gate dropped, so the end of the run can say so.
    pub fn note(self: *Mstp, address: u32, access: periph.Access) void {
        const name = if (ownerOf(address)) |owner| owner.family.name else "-";
        self.last_gated = name;
        switch (access) {
            .read => {
                self.gated_reads += 1;
                self.dropped.noteRead(name, address);
            },
            .write => {
                self.gated_writes += 1;
                self.dropped.noteWrite(name, address);
            },
        }
    }

    pub fn clean(self: *const Mstp) bool {
        return self.gated_reads == 0 and self.gated_writes == 0;
    }

    /// The drops split by whether the peripheral is still stopped NOW. An
    /// image that pokes a dead window to prove it is dead, then clears the
    /// bit, drops exactly what a driver that never ungated drops; only the
    /// gate afterwards tells them apart, so it is asked here and not earlier.
    pub fn verdict(self: *const Mstp) drops.Verdict {
        return self.dropped.verdict(self, stillStopped);
    }

    /// Read the shadow, so the read-back the firmware is required to do after
    /// changing a bit (HUM Ch 11.2.6 Note 2 p 443) sees what it just wrote.
    pub fn readReg(self: *const Mstp, address: u32, width: u3) u32 {
        const offset = address -% win_base;
        if (offset >= win_span) return 0;
        var value: u32 = 0;
        var i: u32 = 0;
        while (i < width) : (i += 1) {
            const byte = offset + i;
            if (byte >= win_span) continue;
            const shift: u5 = @intCast((byte % 4) * 8);
            const taken = (self.regs[byte / 4] >> shift) & 0xFF;
            value |= taken << @as(u5, @intCast(i * 8));
        }
        return value;
    }

    /// Fold a write of any width into the shadow: clearing a bit ungates that
    /// peripheral, setting it gates the peripheral again.
    pub fn applyWrite(self: *Mstp, address: u32, width: u3, value: u32) void {
        const offset = address -% win_base;
        if (offset >= win_span) return;
        var i: u32 = 0;
        while (i < width) : (i += 1) {
            const byte = offset + i;
            if (byte >= win_span) break;
            const shift: u5 = @intCast((byte % 4) * 8);
            const incoming = (value >> @as(u5, @intCast(i * 8))) & 0xFF;
            const register = &self.regs[byte / 4];
            // A delegated bit is owned by the Non-secure alias: the store
            // names it, and it does not move.
            const writable = self.movable(byte / 4) & (@as(u32, 0xFF) << shift);
            if (writable == 0) {
                self.masked_writes +%= 1;
                continue;
            }
            const before = register.*;
            register.* = (before & ~writable) | ((incoming << shift) & writable);
            if ((@as(u32, 0xFF) << shift) != writable) self.masked_writes +%= 1;
            self.noteOspi(byte / 4, before, register.*);
        }
    }

    /// MSTPB16 and MSTPB17 uncover the OSPI, and HUM Ch 11.2.7 Note 3 says
    /// they must be written after OCTACLK is stable. Only the stopped ->
    /// running edge is the release; re-gating and a store that changes
    /// nothing are not.
    fn noteOspi(self: *Mstp, register: usize, before: u32, after: u32) void {
        if (register != octaclk.ospi_register) return;
        const unit = self.octa orelse return;
        const freed = before & ~after & octaclk.ospi_bits;
        if (freed == 0) return;
        unit.release();
    }

    /// The bits of one MSTPCR register the store being served may move. A
    /// Secure store moves what was not delegated. A store through the
    /// Non-secure alias moves the delegated bits too: they are its own. The
    /// silicon also ignores a Non-secure store to a Secure-owned bit; that
    /// is not modelled, so such a store still lands, as it always has.
    fn movable(self: *const Mstp, register: usize) u32 {
        const bus = self.bus orelse return ~self.delegated(register);
        return if (bus.nonsecure) 0xFFFF_FFFF else ~self.delegated(register);
    }

    /// The bits of one MSTPCR register that a Secure store cannot move.
    fn delegated(self: *const Mstp, register: usize) u32 {
        const words = self.attribution orelse return 0;
        return words.nonsecureMask(register);
    }

    fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
        const self: *Mstp = @ptrCast(@alignCast(context));
        return self.readReg(address, width);
    }

    fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
        const self: *Mstp = @ptrCast(@alignCast(context));
        self.applyWrite(address, width, value);
    }

    fn stillStopped(context: *const anyopaque, address: u32) bool {
        const self: *const Mstp = @ptrCast(@alignCast(context));
        return self.stopped(address);
    }

    fn stoppedThunk(context: *anyopaque, address: u32) bool {
        const self: *Mstp = @ptrCast(@alignCast(context));
        return self.stopped(address);
    }

    fn noteThunk(context: *anyopaque, address: u32, access: periph.Access) void {
        const self: *Mstp = @ptrCast(@alignCast(context));
        self.note(address, access);
    }

    /// The MSTPCRA..E window itself, as a bus block.
    pub fn block(self: *Mstp) periph.Block {
        return .{
            .name = "MSTP",
            .base = win_base,
            .size = win_span,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
        };
    }

    /// The gate the bus consults before it answers anything else.
    pub fn gate(self: *Mstp) periph.Gate {
        return .{ .context = self, .stoppedFn = stoppedThunk, .noteFn = noteThunk };
    }
};

const test_periph = chip_root.periph.registry;

const mod = @This();

const test_Mstp = mod.Mstp;

const test_families = mod.families;

const test_reset_rest = mod.reset_rest;

const test_win_base = mod.win_base;

const test_win_span = mod.win_span;

const sci0 = 0x4035_8000;

const sci1 = 0x4035_8100;

const gpt7 = 0x4032_2700;

test "every peripheral but the SRAM bits starts stopped" {
    const modules = test_Mstp{};
    try std.testing.expect(modules.stopped(sci0));
    try std.testing.expect(modules.stopped(gpt7));
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFF0), modules.regs[0]);
}

test "clearing a bit ungates exactly one instance" {
    var modules = test_Mstp{};
    modules.applyWrite(test_win_base + 4, 4, test_reset_rest & ~(@as(u32, 1) << 31));
    try std.testing.expect(!modules.stopped(sci0));
    try std.testing.expect(modules.stopped(sci1));
}

test "setting the bit again gates the instance back off" {
    var modules = test_Mstp{};
    modules.applyWrite(test_win_base + 4, 4, 0);
    try std.testing.expect(!modules.stopped(sci0));
    modules.applyWrite(test_win_base + 4, 4, test_reset_rest);
    try std.testing.expect(modules.stopped(sci0));
}

test "the read-back after an ungate returns what was written" {
    var modules = test_Mstp{};
    try std.testing.expectEqual(test_reset_rest, modules.readReg(test_win_base + 4, 4));
    modules.applyWrite(test_win_base + 4, 4, 0x1234_5678);
    try std.testing.expectEqual(@as(u32, 0x1234_5678), modules.readReg(test_win_base + 4, 4));
}

test "byte and halfword accesses land on the right bytes" {
    var modules = test_Mstp{};
    modules.applyWrite(test_win_base + 4, 1, 0x12);
    try std.testing.expectEqual(@as(u32, 0xFFFF_FF12), modules.regs[1]);
    modules.applyWrite(test_win_base + 6, 2, 0xABCD);
    try std.testing.expectEqual(@as(u32, 0xABCD_FF12), modules.regs[1]);
    try std.testing.expectEqual(@as(u32, 0x12), modules.readReg(test_win_base + 4, 1));
    try std.testing.expectEqual(@as(u32, 0xABCD), modules.readReg(test_win_base + 6, 2));
}

test "a write running off the end of the window stops at the end" {
    var modules = test_Mstp{};
    modules.applyWrite(test_win_base + test_win_span - 1, 4, 0xFFFF_FF00);
    try std.testing.expectEqual(@as(u32, 0x00FF_FFFF), modules.regs[4]);
    try std.testing.expectEqual(@as(u32, 0), modules.readReg(test_win_base + test_win_span, 4));
}

test "the six GPT channels that share MSTPE27 ungate together" {
    var modules = test_Mstp{};
    modules.applyWrite(test_win_base + 16, 4, test_reset_rest & ~(@as(u32, 1) << 27));
    var channel: u32 = 4;
    while (channel <= 9) : (channel += 1) {
        try std.testing.expect(!modules.stopped(0x4032_2000 + channel * 0x100));
    }
    try std.testing.expect(modules.stopped(0x4032_2300));
}

test "an address no family covers is never gated" {
    const modules = test_Mstp{};
    try std.testing.expect(!modules.stopped(0x4008_0000));
    try std.testing.expect(!modules.stopped(test_win_base));
    try std.testing.expect(!modules.stopped(0x4035_8000 - 4));
}

test "gated accesses are counted and named" {
    var modules = test_Mstp{};
    try std.testing.expect(modules.clean());
    modules.note(sci0, .read);
    modules.note(sci0 + 4, .write);
    modules.note(0x4031_0000, .read);
    try std.testing.expectEqual(@as(u32, 2), modules.gated_reads);
    try std.testing.expectEqual(@as(u32, 1), modules.gated_writes);
    try std.testing.expectEqualStrings("CRC", modules.last_gated);
    try std.testing.expect(!modules.clean());
}

test "reset returns every bit and every counter to power-on" {
    var modules = test_Mstp{};
    modules.applyWrite(test_win_base + 4, 4, 0);
    modules.note(sci0, .read);
    modules.reset();
    try std.testing.expect(modules.stopped(sci0));
    try std.testing.expect(modules.clean());
    try std.testing.expectEqualStrings("-", modules.last_gated);
}

test "no two families overlap" {
    for (&test_families, 0..) |*left, i| {
        for (test_families[i + 1 ..]) |right| {
            const left_end = left.base + left.span();
            const right_end = right.base + right.span();
            try std.testing.expect(left.base >= right_end or right.base >= left_end);
        }
    }
}

test "the bus gates a stopped peripheral and lets a running one through" {
    var bus = test_periph.Bus.init(std.testing.allocator);
    defer bus.deinit();
    var modules = test_Mstp{};
    try bus.add(modules.block());
    bus.gate = modules.gate();

    bus.write(sci0, 4, 0xA5);
    try std.testing.expectEqual(@as(u32, 0), bus.read(sci0, 4));
    try std.testing.expectEqual(@as(u32, 1), modules.gated_reads);
    try std.testing.expectEqual(@as(u32, 1), modules.gated_writes);

    bus.write(test_win_base + 4, 4, test_reset_rest & ~(@as(u32, 1) << 31));
    try std.testing.expectEqual(test_reset_rest & ~(@as(u32, 1) << 31), bus.read(test_win_base + 4, 4));

    bus.write(sci0, 4, 0xA5);
    try std.testing.expectEqual(@as(u32, 0xA5), bus.read(sci0, 4));
    try std.testing.expectEqual(@as(u32, 1), modules.gated_reads);
}

test "the gate follows the Non-secure alias too" {
    var bus = test_periph.Bus.init(std.testing.allocator);
    defer bus.deinit();
    var modules = test_Mstp{};
    try bus.add(modules.block());
    bus.gate = modules.gate();

    try std.testing.expectEqual(@as(u32, 0), bus.read(sci0 + test_periph.ns_offset, 4));
    try std.testing.expectEqual(@as(u32, 1), modules.gated_reads);
    try std.testing.expectEqual(test_reset_rest, bus.read(test_win_base + test_periph.ns_offset + 4, 4));
}

/// A bus with MSTPCRB bit 11 (USBHS) delegated to Non-secure, the way the
/// tz_nsc_cgc_usb secure boot leaves it (RA8EMU-354).
fn delegatedBus(bus: *test_periph.Bus, modules: *test_Mstp, unit: *chip_root.periph.pscu.Unit) !void {
    try bus.add(modules.block());
    modules.attribution = unit;
    modules.bus = bus;
    unit.words[1] = 1 << 11;
}

test "a Non-secure alias store moves a bit delegated to Non-secure" {
    var bus = test_periph.Bus.init(std.testing.allocator);
    defer bus.deinit();
    var modules = test_Mstp{};
    var unit = chip_root.periph.pscu.Unit{};
    try delegatedBus(&bus, &modules, &unit);

    bus.write(test_win_base + test_periph.ns_offset + 4, 4, test_reset_rest & ~@as(u32, 1 << 11));
    try std.testing.expectEqual(test_reset_rest & ~@as(u32, 1 << 11), bus.read(test_win_base + 4, 4));
    try std.testing.expectEqual(@as(u32, 0), modules.masked_writes);
}

test "a Secure store still cannot move a delegated bit" {
    var bus = test_periph.Bus.init(std.testing.allocator);
    defer bus.deinit();
    var modules = test_Mstp{};
    var unit = chip_root.periph.pscu.Unit{};
    try delegatedBus(&bus, &modules, &unit);

    bus.write(test_win_base + 4, 4, test_reset_rest & ~@as(u32, 1 << 11));
    try std.testing.expectEqual(test_reset_rest, bus.read(test_win_base + 4, 4));
    try std.testing.expectEqual(@as(u32, 1), modules.masked_writes);
}

test "a Non-secure alias store to an undelegated bit lands as before" {
    var bus = test_periph.Bus.init(std.testing.allocator);
    defer bus.deinit();
    var modules = test_Mstp{};
    var unit = chip_root.periph.pscu.Unit{};
    try delegatedBus(&bus, &modules, &unit);

    bus.write(test_win_base + test_periph.ns_offset + 4, 4, test_reset_rest & ~@as(u32, 1 << 31));
    try std.testing.expectEqual(test_reset_rest & ~@as(u32, 1 << 31), bus.read(test_win_base + 4, 4));
}

test "resetRa8e1 sets MSTPCRA defaults and maps GPT5 to MSTPE26 independently of GPT4" {
    var modules = test_Mstp{};
    modules.resetRa8e1();
    try std.testing.expectEqual(@as(u32, 0xFFB7_7FFC), modules.regs[0]);
    const gpt4 = 0x4032_2400;
    const gpt5 = 0x4032_2500;
    try std.testing.expect(modules.stopped(gpt4));
    try std.testing.expect(modules.stopped(gpt5));

    modules.applyWrite(test_win_base + 16, 4, test_reset_rest & ~(@as(u32, 1) << 27));
    try std.testing.expect(!modules.stopped(gpt4));
    try std.testing.expect(modules.stopped(gpt5));

    modules.applyWrite(test_win_base + 16, 4, test_reset_rest & ~(@as(u32, 1) << 26));
    try std.testing.expect(modules.stopped(gpt4));
    try std.testing.expect(!modules.stopped(gpt5));
}

test "SDHI0 and SDHI1 gate independently on MSTPC12 and MSTPC11" {
    var modules = test_Mstp{};
    const sdhi0 = 0x4025_2000;
    const sdhi1 = 0x4025_2400;
    try std.testing.expect(modules.stopped(sdhi0));
    try std.testing.expect(modules.stopped(sdhi1));

    modules.applyWrite(test_win_base + 8, 4, test_reset_rest & ~(@as(u32, 1) << 11));
    try std.testing.expect(modules.stopped(sdhi0));
    try std.testing.expect(!modules.stopped(sdhi1));

    modules.applyWrite(test_win_base + 8, 4, test_reset_rest & ~(@as(u32, 1) << 12));
    try std.testing.expect(!modules.stopped(sdhi0));
    try std.testing.expect(modules.stopped(sdhi1));
}

test "all nine added peripheral gates enforce MSTPCRA/B/C/D bits" {
    const cases = [_]struct { addr: u32, reg: u32, bit: u5 }{
        .{ .addr = 0x4025_0000, .reg = 1, .bit = 11 }, // USBFS
        .{ .addr = 0x4035_1000, .reg = 1, .bit = 12 }, // USBHS
        .{ .addr = 0x4034_2000, .reg = 2, .bit = 4 }, // GLCDC
        .{ .addr = 0x4034_6000, .reg = 2, .bit = 10 }, // MIPI-DSI
        .{ .addr = 0x4034_7000, .reg = 2, .bit = 17 }, // MIPI-CSI
        .{ .addr = 0x4023_6000, .reg = 3, .bit = 28 }, // ACMPHS0
        .{ .addr = 0x4023_6300, .reg = 3, .bit = 25 }, // ACMPHS3
        .{ .addr = 0x403C_A000, .reg = 2, .bit = 30 }, // RSWITCH (ETHA0)
        .{ .addr = 0x403E_0000, .reg = 2, .bit = 30 }, // GPTP
        .{ .addr = 0x4014_0000, .reg = 0, .bit = 16 }, // NPU
        .{ .addr = 0x4026_8800, .reg = 1, .bit = 16 }, // DOTF0
        .{ .addr = 0x4026_8900, .reg = 1, .bit = 17 }, // DOTF1
    };
    for (cases) |c| {
        var modules = test_Mstp{};
        try std.testing.expect(modules.stopped(c.addr));
        const reset_word: u32 = if (c.reg == 0) 0xFFFF_FFF0 else test_reset_rest;
        modules.applyWrite(test_win_base + c.reg * 4, 4, reset_word & ~(@as(u32, 1) << c.bit));
        try std.testing.expect(!modules.stopped(c.addr));
    }
    // Shared MIPI D-PHY (0x4034_6C00) and ACMPHS4..5 (0x4023_6400+) remain ungated.
    const modules = test_Mstp{};
    try std.testing.expect(!modules.stopped(0x4034_6C00));
    try std.testing.expect(!modules.stopped(0x4023_6400));
}

test "resetRa8e1 leaves absent RA8D2-only blocks ungated while gating USBFS and ACMPHS0..1" {
    var modules = test_Mstp{};
    modules.resetRa8e1();
    try std.testing.expect(modules.stopped(0x4025_0000)); // USBFS present
    try std.testing.expect(modules.stopped(0x4023_6000)); // ACMPHS0 present
    try std.testing.expect(modules.stopped(0x4023_6100)); // ACMPHS1 present
    try std.testing.expect(!modules.stopped(0x4023_6200)); // ACMPHS2 absent on RA8E1
    try std.testing.expect(!modules.stopped(0x4035_1000)); // USBHS absent
    try std.testing.expect(!modules.stopped(0x4034_2000)); // GLCDC absent
    try std.testing.expect(!modules.stopped(0x4034_6000)); // MIPI-DSI absent
    try std.testing.expect(!modules.stopped(0x4034_7000)); // MIPI-CSI absent
    try std.testing.expect(!modules.stopped(0x403C_0000)); // RSWITCH absent
    try std.testing.expect(!modules.stopped(0x403E_0000)); // GPTP absent
    try std.testing.expect(!modules.stopped(0x4014_0000)); // NPU absent
    try std.testing.expect(!modules.stopped(0x4026_8800)); // DOTF absent
}

test {
    _ = drops;
    _ = table;
}

test "resetRa8e1 preserves attribution, bus, and octa wiring and out-of-range accesses do not overflow" {
    var attr = pscu.Unit{};
    var bus = periph.Bus.init(std.testing.allocator);
    defer bus.deinit();
    var unit = Mstp{};
    unit.attribution = &attr;
    unit.bus = &bus;

    unit.resetRa8e1();
    try std.testing.expectEqual(&attr, unit.attribution.?);
    try std.testing.expectEqual(&bus, unit.bus.?);
    try std.testing.expectEqual(@as(u32, 0), unit.readReg(win_base - 1, 4));
    unit.applyWrite(win_base - 1, 4, 0xFFFF_FFFF);
}
