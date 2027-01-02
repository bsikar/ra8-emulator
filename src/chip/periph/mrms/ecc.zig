//! MRMS: the MRAM ECC controls, their error status, and the program-speed
//! register, the registers on the R_MRMS window that mrms.zig does not claim.
//!
//! Offsets are ra8_hal/regs/flash.zig's ra8_mram_off_t, from the R_MRMS base
//! 0x4013_C000 (HUM Ch 59.5, pp 3554..3580):
//!
//!   MRCDECC   +0x0010  code ECC decoder control, 16 bits, key 0x8C, DECECEN bit 1
//!   MRCRAEINT +0x0014  code read-error IRQ enable, INTENBDC bit 0, INTENBTC bit 1
//!   MRCRAES   +0x0018  code read-error status, DECERRC bit 0, TEDERRC bit 1
//!   MRCRTEA   +0x001C  code TED error address
//!   MRCRDEA   +0x0020  code DEC error address
//!   MRERAINT  +0x0034  extra read-error IRQ enable
//!   MRERAES   +0x0038  extra read-error status
//!   MRERTEA   +0x003C  extra TED error address
//!   MRERDEA   +0x0040  extra DEC error address
//!   MRPSC     +0x2800  program speed control, MHSPEN bit 0
//!   MRCEECC   +0x3804  code ECC encoder control, 16 bits, key 0xC0, ECCEN bit 0
//!
//! ra8_hal/flash.zig writes all of these during init: the speed bit, both ECC
//! controls with their keys, and a zero to each error status. Before this
//! file they fell to the sparse register file and every flash-using image
//! reported five unmodelled registers (ra8_ftl_demo, ota_ab_orchestration).
//!
//! THE KEYED CONTROLS require a 16-bit or 32-bit store starting at byte 0 with
//! KEY[15:8] matching the register key, and keep only their enable bit. Narrow
//! or wrong-key writes are dropped and counted; the key is never read back.
//!
//! NO MRAM ECC ERROR IS EVER RAISED, because this model has no bit cells to
//! flip. So the status registers hold zero, a store can only clear bits
//! (writing 0 is how ra8_hal/flash.zig clears them), and the four error-address
//! registers read zero. Reset values are not taken from the HUM; every
//! register here starts at zero.
const std = @import("std");

const lanes = @import("../lanes.zig");
const periph = @import("../registry.zig");

const chip_root = @import("../../root.zig");

pub const base: u32 = 0x4013_C000;

/// The ECC page: MRCDECC through MRERDEA.
pub const page = struct {
    pub const lo: u32 = base + 0x10;
    pub const span: u32 = 0x34;
};

pub const off = struct {
    pub const mrcdecc: u32 = 0x10;
    pub const mrcraeint: u32 = 0x14;
    pub const mrcraes: u32 = 0x18;
    pub const mrcrtea: u32 = 0x1C;
    pub const mrcrdea: u32 = 0x20;
    pub const mreraint: u32 = 0x34;
    pub const mreraes: u32 = 0x38;
    pub const mrertea: u32 = 0x3C;
    pub const mrerdea: u32 = 0x40;
    pub const mrpsc: u32 = 0x2800;
    pub const mrceecc: u32 = 0x3804;
};

pub const field = struct {
    const dececen: u32 = 0x02;
    const eccen: u32 = 0x01;
    const mhspen: u32 = 0x01;
    /// INTENBDC | INTENBTC, and DECERRC | TEDERRC.
    pub const pair: u32 = 0x03;
};

/// One keyed 16-bit control: KEY[15:8] gates the store, `keep` is the bits
/// the register holds.
const Keyed = struct {
    key: u32,
    keep: u32,
    value: u32 = 0,
    latched: u32 = 0,
    refused: u32 = 0,
    narrow_writes: u32 = 0,

    pub fn store(self: *Keyed, byte: u32, width: u3, written: u32) void {
        if (byte >= 2) return;
        if (byte != 0 or width < 2) {
            self.narrow_writes +%= 1;
            self.refused +%= 1;
            return;
        }
        const half = written & 0xFFFF;
        if ((half >> 8) != self.key) {
            self.refused +%= 1;
            return;
        }
        self.value = half & self.keep;
        self.latched +%= 1;
    }
};

pub const Ecc = struct {
    decoder: Keyed = .{ .key = 0x8C, .keep = field.dececen },
    encoder: Keyed = .{ .key = 0xC0, .keep = field.eccen },
    code_irq: u32 = 0,
    extra_irq: u32 = 0,
    code_status: u32 = 0,
    extra_status: u32 = 0,
    speed: u32 = 0,

    /// An image that never touched the MRAM controls.
    pub fn quiet(self: *const Ecc) bool {
        return self.decoder.latched == 0 and self.decoder.refused == 0 and
            self.encoder.latched == 0 and self.encoder.refused == 0 and
            self.speed == 0 and self.code_irq == 0 and self.extra_irq == 0;
    }

    pub fn read(self: *Ecc, address: u32, width: u3) u32 {
        const offset = address -% base;
        const word = lanes.word(offset);
        const byte = lanes.lane(offset);
        const raw: u32 = switch (word) {
            off.mrcdecc => self.decoder.value,
            off.mrcraeint => self.code_irq,
            off.mrcraes => self.code_status,
            off.mreraint => self.extra_irq,
            off.mreraes => self.extra_status,
            off.mrpsc => self.speed,
            off.mrceecc => self.encoder.value,
            else => 0,
        };
        return lanes.part(raw, byte, width);
    }

    pub fn write(self: *Ecc, address: u32, width: u3, value: u32) void {
        const offset = address -% base;
        const word = lanes.word(offset);
        const byte = lanes.lane(offset);
        switch (word) {
            off.mrcdecc => self.decoder.store(byte, width, value),
            off.mrcraeint => if (byte == 0) {
                self.code_irq = value & field.pair;
            },
            off.mrcraes => if (byte == 0) {
                self.code_status &= value;
            },
            off.mreraint => if (byte == 0) {
                self.extra_irq = value & field.pair;
            },
            off.mreraes => if (byte == 0) {
                self.extra_status &= value;
            },
            off.mrpsc => if (byte == 0) {
                self.speed = value & field.mhspen;
            },
            off.mrceecc => self.encoder.store(byte, width, value),
            else => {},
        }
    }

    /// The three windows: the ECC page, MRPSC and MRCEECC.
    pub fn attach(self: *Ecc, bus: *periph.Bus) periph.Error!void {
        try bus.add(self.window("MRMS-ECC", page.lo, page.span));
        try bus.add(self.window("MRPSC", base + off.mrpsc, 4));
        try bus.add(self.window("MRCEECC", base + off.mrceecc, 4));
    }

    fn window(self: *Ecc, name: []const u8, at: u32, size: u32) periph.Block {
        return .{
            .name = name,
            .base = at,
            .size = size,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
        };
    }
};

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *Ecc = @ptrCast(@alignCast(context));
    return self.read(address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Ecc = @ptrCast(@alignCast(context));
    self.write(address, width, value);
}

const ecc = @This();

const test_at = struct {
    fn reg(offset: u32) u32 {
        return ecc.base + offset;
    }
};

test "an image that touched nothing here stays out of the report" {
    var unit: ecc.Ecc = .{};
    try std.testing.expect(unit.quiet());
}

test "the keyed controls keep only their enable bit and never the key" {
    var unit: ecc.Ecc = .{};
    unit.write(test_at.reg(ecc.off.mrcdecc), 2, 0x8C00 | ecc.field.dececen);
    unit.write(test_at.reg(ecc.off.mrceecc), 2, 0xC000 | ecc.field.eccen);
    try std.testing.expectEqual(ecc.field.dececen, unit.read(test_at.reg(ecc.off.mrcdecc), 2));
    try std.testing.expectEqual(@as(u32, 0), unit.read(test_at.reg(ecc.off.mrcdecc) + 1, 1));
    try std.testing.expectEqual(ecc.field.eccen, unit.read(test_at.reg(ecc.off.mrceecc), 2));
    try std.testing.expectEqual(@as(u32, 0), unit.read(test_at.reg(ecc.off.mrceecc) + 1, 1));
    try std.testing.expect(!unit.quiet());
}

test "a store without the key is dropped and counted" {
    var unit: ecc.Ecc = .{};
    unit.write(test_at.reg(ecc.off.mrcdecc), 2, 0xC000 | ecc.field.dececen);
    unit.write(test_at.reg(ecc.off.mrceecc), 2, ecc.field.eccen);
    try std.testing.expectEqual(@as(u32, 0), unit.read(test_at.reg(ecc.off.mrcdecc), 2));
    try std.testing.expectEqual(@as(u32, 0), unit.read(test_at.reg(ecc.off.mrceecc), 2));
    try std.testing.expectEqual(@as(u32, 1), unit.decoder.refused);
    try std.testing.expectEqual(@as(u32, 1), unit.encoder.refused);
}

test "narrow byte stores to MRCDECC and MRCEECC cannot carry the 16-bit key" {
    var unit: ecc.Ecc = .{};
    unit.write(test_at.reg(ecc.off.mrcdecc), 1, 0x8C02);
    unit.write(test_at.reg(ecc.off.mrcdecc) + 1, 1, 0x8C);
    unit.write(test_at.reg(ecc.off.mrceecc), 1, 0xC001);
    unit.write(test_at.reg(ecc.off.mrceecc) + 1, 1, 0xC0);
    try std.testing.expectEqual(@as(u32, 0), unit.read(test_at.reg(ecc.off.mrcdecc), 2));
    try std.testing.expectEqual(@as(u32, 0), unit.read(test_at.reg(ecc.off.mrceecc), 2));
    try std.testing.expectEqual(@as(u32, 2), unit.decoder.narrow_writes);
    try std.testing.expectEqual(@as(u32, 2), unit.decoder.refused);
    try std.testing.expectEqual(@as(u32, 2), unit.encoder.narrow_writes);
    try std.testing.expectEqual(@as(u32, 2), unit.encoder.refused);

    unit.write(test_at.reg(ecc.off.mrcdecc), 4, 0x8C00 | ecc.field.dececen);
    unit.write(test_at.reg(ecc.off.mrceecc), 4, 0xC000 | ecc.field.eccen);
    try std.testing.expectEqual(ecc.field.dececen, unit.read(test_at.reg(ecc.off.mrcdecc), 2));
    try std.testing.expectEqual(ecc.field.eccen, unit.read(test_at.reg(ecc.off.mrceecc), 2));
}

test "error status only clears, and no error address is ever latched" {
    var unit: ecc.Ecc = .{ .code_status = ecc.field.pair, .extra_status = ecc.field.pair };
    unit.write(test_at.reg(ecc.off.mrcraes), 1, 0);
    unit.write(test_at.reg(ecc.off.mreraes), 1, 0xFF);
    try std.testing.expectEqual(@as(u32, 0), unit.read(test_at.reg(ecc.off.mrcraes), 1));
    try std.testing.expectEqual(ecc.field.pair, unit.read(test_at.reg(ecc.off.mreraes), 1));
    for ([_]u32{ ecc.off.mrcrtea, ecc.off.mrcrdea, ecc.off.mrertea, ecc.off.mrerdea }) |offset| {
        unit.write(test_at.reg(offset), 4, 0xDEAD_BEEF);
        try std.testing.expectEqual(@as(u32, 0), unit.read(test_at.reg(offset), 4));
    }
}

test "the irq enables and MRPSC hold their own bits" {
    var unit: ecc.Ecc = .{};
    unit.write(test_at.reg(ecc.off.mrcraeint), 1, 0xFF);
    unit.write(test_at.reg(ecc.off.mreraint), 1, 0x01);
    unit.write(test_at.reg(ecc.off.mrpsc), 1, 0xFF);
    try std.testing.expectEqual(ecc.field.pair, unit.read(test_at.reg(ecc.off.mrcraeint), 1));
    try std.testing.expectEqual(@as(u32, 1), unit.read(test_at.reg(ecc.off.mreraint), 1));
    try std.testing.expectEqual(ecc.field.mhspen, unit.read(test_at.reg(ecc.off.mrpsc), 1));
}

test "attach claims the three windows the driver writes" {
    var bus = chip_root.periph.registry.Bus.init(std.testing.allocator);
    defer bus.deinit();
    var unit: ecc.Ecc = .{};
    try unit.attach(&bus);
    try std.testing.expectEqual(@as(usize, 3), bus.count);
}

test "enabling MRAM ECC read-error interrupts breaks quiet" {
    var unit: ecc.Ecc = .{};
    unit.write(test_at.reg(ecc.off.mrcraeint), 1, 1);
    try std.testing.expect(!unit.quiet());
    var other: ecc.Ecc = .{};
    other.write(test_at.reg(ecc.off.mreraint), 1, 2);
    try std.testing.expect(!other.quiet());
}
