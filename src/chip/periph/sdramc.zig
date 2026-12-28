//! SDRAMC: the external SDRAM controller on R_BUS (RA8EMU-283), and the
//! SDCLK output control on R_SYSTEM.
//!
//! Offsets are ra8_hal/regs/sdramc.zig's ra8_sdramc_off_t from the R_BUS.SDRAM
//! base 0x4000_3C00 (HUM Ch 15.3.11..15.3.22): SDCCR +0x00, SDCMOD +0x01,
//! SDAMOD +0x02, SDSELF +0x10, SDRFCR +0x14, SDRFEN +0x16, SDICR +0x20,
//! SDIR +0x24, SDADR +0x40, SDTR +0x44, SDMOD +0x48 and SDSR +0x50. SDCKOCR
//! is the byte at 0x4001_E053. ra8_io_sdram_demo, sdram_benchmark and
//! camera_capture write all of them while bringing the part up; unmodelled,
//! the stores fell to the sparse bus and showed in the report.
//!
//! THE SDRAM WINDOW at 0x6800_0000 (and its 0x7800_0000 Non-secure alias) is
//! gated by SDCCR.EXENB (bit 0, HUM Ch 15.3.11) when the board wires `gate()`
//! onto the external port: while EXENB is 0, writes are dropped and reads
//! return 0, matching RA8D2 silicon before SDRAM initialization completes.
//!
//! SDSR ALWAYS READS 0. Its MRSST (bit 0), INIST (bit 3) and SRFST (bit 4)
//! say a mode-register set, the init sequence or a self-refresh transition is
//! still running. The model has no SDRAM timing, so each finishes the moment
//! it starts and the driver's poll loops see them clear on the first read.
//!
//! WRITABLE BITS ARE NOT READ FROM THE HUM. Every store lands at the width the
//! firmware used and reads back as written, so a bit the hardware keeps at 0
//! would read back 1 here. Recorded, not enforced.
const std = @import("std");

const external_port = @import("../core/cpu/memory/external_port.zig");
const lanes = @import("lanes.zig");
const periph = @import("registry.zig");

const chip_root = @import("../root.zig");

pub const base: u32 = 0x4000_3C00;
pub const span: u32 = 0x54;
const sdckocr_address: u32 = 0x4001_E053;
/// Bit 0 of SDCCR (HUM Ch 15.3.11): SDRAM Operation Enable.
const sdccr_exenb: u32 = 0x01;

pub const off = struct {
    pub const sdccr: u32 = 0x00;
    pub const sdcmod: u32 = 0x01;
    pub const sdamod: u32 = 0x02;
    pub const sdself: u32 = 0x10;
    pub const sdrfcr: u32 = 0x14;
    pub const sdrfen: u32 = 0x16;
    pub const sdicr: u32 = 0x20;
    pub const sdir: u32 = 0x24;
    pub const sdadr: u32 = 0x40;
    pub const sdtr: u32 = 0x44;
    pub const sdmod: u32 = 0x48;
    pub const sdsr: u32 = 0x50;
};

const word_count: usize = span / 4;

pub const Sdramc = struct {
    words: [word_count]u32 = @splat(0),
    sdckocr: u8 = 0,
    /// Stores that landed on either window.
    writes: u32 = 0,

    pub fn quiet(self: *const Sdramc) bool {
        return self.writes == 0;
    }

    /// Whether SDCCR.EXENB enables external SDRAM transactions.
    pub fn enabled(self: *const Sdramc) bool {
        return (self.words[0] & sdccr_exenb) != 0;
    }

    /// External-port gate backed by SDCCR.EXENB.
    pub fn gate(self: *const Sdramc) external_port.Gate {
        return .{ .context = self, .enabled = gateThunk };
    }

    pub fn read(self: *const Sdramc, address: u32, width: u3) u32 {
        if (width == 0) return 0;
        if (address == sdckocr_address) return self.sdckocr;
        if (address < base or address - base >= span) return 0;
        const offset = address - base;
        if (offset & ~@as(u32, 0x3) == off.sdsr) return 0;
        return lanes.part(self.words[offset / 4], offset & 0x3, width);
    }

    pub fn write(self: *Sdramc, address: u32, width: u3, value: u32) void {
        if (width == 0) return;
        if (address == sdckocr_address) {
            self.sdckocr = @truncate(value);
            self.writes +|= 1;
            return;
        }
        if (address < base or address - base >= span) return;
        const offset = address - base;
        if (offset & ~@as(u32, 0x3) == off.sdsr) return;
        const word = &self.words[offset / 4];
        word.* = lanes.merge(word.*, offset & 0x3, width, value);
        self.writes +|= 1;
    }

    /// The controller window and the SDCKOCR byte.
    pub fn attach(self: *Sdramc, bus: *periph.Bus) periph.Error!void {
        try bus.add(self.window("SDRAMC", base, span));
        try bus.add(self.window("SDCKOCR", sdckocr_address, 1));
    }

    fn window(self: *Sdramc, name: []const u8, at: u32, size: u32) periph.Block {
        return .{
            .name = name,
            .base = at,
            .size = size,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
            .peekFn = readThunk,
        };
    }
};

fn gateThunk(context: *const anyopaque) bool {
    const self: *const Sdramc = @ptrCast(@alignCast(context));
    return self.enabled();
}

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *const Sdramc = @ptrCast(@alignCast(context));
    return self.read(address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Sdramc = @ptrCast(@alignCast(context));
    self.write(address, width, value);
}

const sdram = @This();

fn reg(offset: u32) u32 {
    return sdram.base + offset;
}

test "an image that touched nothing here stays out of the report" {
    var unit: sdram.Sdramc = .{};
    try std.testing.expect(unit.quiet());
}

test "the byte controls read back what the driver wrote" {
    var unit: sdram.Sdramc = .{};
    unit.write(reg(sdram.off.sdcmod), 1, 0x01);
    unit.write(reg(sdram.off.sdamod), 1, 0x01);
    unit.write(reg(sdram.off.sdccr), 1, 0x11);
    try std.testing.expectEqual(@as(u32, 0x11), unit.read(reg(sdram.off.sdccr), 1));
    try std.testing.expectEqual(@as(u32, 0x01), unit.read(reg(sdram.off.sdcmod), 1));
    try std.testing.expectEqual(@as(u32, 0x01), unit.read(reg(sdram.off.sdamod), 1));
    try std.testing.expect(!unit.quiet());
}

test "halfword and word registers keep their neighbours apart" {
    var unit: sdram.Sdramc = .{};
    unit.write(reg(sdram.off.sdrfcr), 2, 0x1234);
    unit.write(reg(sdram.off.sdrfen), 1, 0x01);
    unit.write(reg(sdram.off.sdtr), 4, 0x0002_0102);
    unit.write(reg(sdram.off.sdmod), 2, 0x0230);
    try std.testing.expectEqual(@as(u32, 0x1234), unit.read(reg(sdram.off.sdrfcr), 2));
    try std.testing.expectEqual(@as(u32, 0x01), unit.read(reg(sdram.off.sdrfen), 1));
    try std.testing.expectEqual(@as(u32, 0x0002_0102), unit.read(reg(sdram.off.sdtr), 4));
    try std.testing.expectEqual(@as(u32, 0x0230), unit.read(reg(sdram.off.sdmod), 2));
}

test "SDSR reads clear after init, mode set and self-refresh start" {
    var unit: sdram.Sdramc = .{};
    unit.write(reg(sdram.off.sdir), 2, 0x0123);
    unit.write(reg(sdram.off.sdicr), 1, 0x01);
    try std.testing.expectEqual(@as(u32, 0), unit.read(reg(sdram.off.sdsr), 1));
    unit.write(reg(sdram.off.sdmod), 2, 0x0030);
    unit.write(reg(sdram.off.sdself), 1, 0x01);
    try std.testing.expectEqual(@as(u32, 0), unit.read(reg(sdram.off.sdsr), 1));
}

test "SDSR is read-only" {
    var unit: sdram.Sdramc = .{};
    unit.write(reg(sdram.off.sdsr), 1, 0x19);
    try std.testing.expectEqual(@as(u32, 0), unit.read(reg(sdram.off.sdsr), 1));
    try std.testing.expect(unit.quiet());
}

test "SDCKOCR holds its byte" {
    var unit: sdram.Sdramc = .{};
    unit.write(sdram.sdckocr_address, 1, 0x01);
    try std.testing.expectEqual(@as(u32, 0x01), unit.read(sdram.sdckocr_address, 1));
}

test "attach claims both windows on the bus" {
    var bus = chip_root.periph.registry.Bus.init(std.testing.allocator);
    defer bus.deinit();
    var unit: sdram.Sdramc = .{};
    try unit.attach(&bus);
    bus.write(reg(sdram.off.sdccr), 1, 0x11);
    bus.write(sdram.sdckocr_address, 1, 0x01);
    try std.testing.expectEqual(@as(u32, 0x11), unit.read(reg(sdram.off.sdccr), 1));
    try std.testing.expectEqual(@as(u32, 0x01), unit.sdckocr);
}

test "SDCCR.EXENB controls enabled and the external SDRAM gate" {
    var unit: sdram.Sdramc = .{};
    const gate = unit.gate();
    try std.testing.expect(!unit.enabled());
    try std.testing.expect(!gate.open());

    // Bus-width configuration alone (BSIZE=32-bit, EXENB=0) keeps SDRAM closed.
    unit.write(reg(sdram.off.sdccr), 1, 0x10);
    try std.testing.expect(!unit.enabled());
    try std.testing.expect(!gate.open());

    // Setting EXENB opens the gate; clearing EXENB closes it again.
    unit.write(reg(sdram.off.sdccr), 1, 0x11);
    try std.testing.expect(unit.enabled());
    try std.testing.expect(gate.open());

    unit.write(reg(sdram.off.sdccr), 1, 0x00);
    try std.testing.expect(!unit.enabled());
    try std.testing.expect(!gate.open());
}

test {
    _ = external_port;
}

test "sdramc guards width zero and out-of-window addresses without opening gate or flipping quiet" {
    var unit: sdram.Sdramc = .{};
    unit.write(reg(sdram.off.sdccr), 0, 0x01);
    unit.write(sdram.sdckocr_address, 0, 0x01);
    unit.write(sdram.base - 4, 4, 0xFFFF_FFFF);
    unit.write(sdram.base + sdram.span, 4, 0xFFFF_FFFF);
    try std.testing.expect(unit.quiet());
    try std.testing.expect(!unit.enabled());
    try std.testing.expectEqual(@as(u8, 0), unit.sdckocr);

    unit.write(reg(sdram.off.sdccr), 1, 0x11);
    unit.write(sdram.sdckocr_address, 1, 0x01);
    try std.testing.expectEqual(@as(u32, 0), unit.read(reg(sdram.off.sdccr), 0));
    try std.testing.expectEqual(@as(u32, 0), unit.read(sdram.sdckocr_address, 0));
    try std.testing.expectEqual(@as(u32, 0), unit.read(sdram.base - 4, 4));
}

test "sdramc bus peek inspects both windows and narrow SDSR writes remain read-only" {
    var bus = chip_root.periph.registry.Bus.init(std.testing.allocator);
    defer bus.deinit();
    var unit: sdram.Sdramc = .{};
    try unit.attach(&bus);

    bus.write(reg(sdram.off.sdtr), 4, 0x0102_0304);
    bus.write(sdram.sdckocr_address, 1, 0x01);
    try std.testing.expectEqual(@as(u32, 0x0102_0304), bus.peek(reg(sdram.off.sdtr), 4));
    try std.testing.expectEqual(@as(u32, 0x01), bus.peek(sdram.sdckocr_address, 1));

    const before_writes = unit.writes;
    unit.write(reg(sdram.off.sdsr + 1), 1, 0xFF);
    try std.testing.expectEqual(before_writes, unit.writes);
    try std.testing.expectEqual(@as(u32, 0), unit.read(reg(sdram.off.sdsr + 1), 1));
}

test "sdramc saturates writes counter near maxInt across SDCKOCR and controller windows" {
    var unit: sdram.Sdramc = .{ .writes = std.math.maxInt(u32) };
    unit.write(sdram.sdckocr_address, 1, 0x01);
    unit.write(reg(sdram.off.sdccr), 1, 0x01);
    try std.testing.expectEqual(std.math.maxInt(u32), unit.writes);
    try std.testing.expect(!unit.quiet());
}
