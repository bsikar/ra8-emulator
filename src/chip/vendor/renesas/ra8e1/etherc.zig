//! RA8E1 Ethernet Controller (`EDMAC0` @ `0x4035_4000`, `ETHERC0` @ `0x4035_4100`).
//!
//! Register addresses match `R01UH1129EJ0110` Ch 30 and Renesas CMSIS `R7FA8E1AF.h`.
const std = @import("std");

const lanes = @import("../../../periph/lanes.zig");
const periph = @import("../../../periph/registry.zig");

pub const edmac_base: u32 = 0x4035_4000;
pub const etherc_base: u32 = 0x4035_4100;
pub const block_span: u32 = 0x100;

pub const edmac_off = struct {
    pub const edmr: u32 = 0x00;
    pub const edtrr: u32 = 0x08;
    pub const edrrr: u32 = 0x10;
    pub const tdlar: u32 = 0x18;
    pub const rdlar: u32 = 0x20;
    pub const eesr: u32 = 0x28;
};

pub const etherc_off = struct {
    pub const ecmr: u32 = 0x00;
    pub const rflr: u32 = 0x08;
    pub const ecsr: u32 = 0x10;
    pub const mahr: u32 = 0xC0;
    pub const malr: u32 = 0xC8;
};

pub const field = struct {
    pub const edmr_swr: u32 = 1 << 0;
    pub const edtrr_tr: u32 = 1 << 0;
};

pub const Etherc = struct {
    edmac_regs: [block_span / 4]u32 = @splat(0),
    etherc_regs: [block_span / 4]u32 = @splat(0),
    resets: u32 = 0,
    tx_kicks: u32 = 0,

    pub fn init() Etherc {
        return .{};
    }

    pub fn readEdmac(self: *const Etherc, address: u32, width: u3) u32 {
        const offset = address -% edmac_base;
        if (offset >= block_span) return 0;
        return lanes.part(self.edmac_regs[offset / 4], lanes.lane(offset), width);
    }

    pub fn writeEdmac(self: *Etherc, address: u32, width: u3, value: u32) void {
        const offset = address -% edmac_base;
        if (offset >= block_span) return;
        const word_off = offset & ~@as(u32, 3);
        const idx = word_off / 4;
        const merged = lanes.merge(self.edmac_regs[idx], lanes.lane(offset), width, value);
        if (word_off == edmac_off.edmr and (merged & field.edmr_swr) != 0) {
            self.edmac_regs = @splat(0);
            self.edmac_regs[0] = merged & ~field.edmr_swr;
            self.resets +%= 1;
            return;
        }
        if (word_off == edmac_off.edtrr and (merged & field.edtrr_tr) != 0) {
            self.edmac_regs[idx] = merged & ~field.edtrr_tr;
            self.tx_kicks +%= 1;
            return;
        }
        if (word_off == edmac_off.eesr) {
            self.edmac_regs[idx] &= ~lanes.merge(0, lanes.lane(offset), width, value);
            return;
        }
        self.edmac_regs[idx] = merged;
    }

    pub fn readEtherc(self: *const Etherc, address: u32, width: u3) u32 {
        const offset = address -% etherc_base;
        if (offset >= block_span) return 0;
        return lanes.part(self.etherc_regs[offset / 4], lanes.lane(offset), width);
    }

    pub fn writeEtherc(self: *Etherc, address: u32, width: u3, value: u32) void {
        const offset = address -% etherc_base;
        if (offset >= block_span) return;
        const word_off = offset & ~@as(u32, 3);
        const idx = word_off / 4;
        if (word_off == etherc_off.ecsr) {
            self.etherc_regs[idx] &= ~lanes.merge(0, lanes.lane(offset), width, value);
            return;
        }
        self.etherc_regs[idx] = lanes.merge(self.etherc_regs[idx], lanes.lane(offset), width, value);
    }

    pub fn edmacBlock(self: *Etherc) periph.Block {
        return .{
            .name = "RA8E1 EDMAC0",
            .base = edmac_base,
            .size = block_span,
            .context = self,
            .readFn = edmacReadThunk,
            .writeFn = edmacWriteThunk,
        };
    }

    pub fn ethercBlock(self: *Etherc) periph.Block {
        return .{
            .name = "RA8E1 ETHERC0",
            .base = etherc_base,
            .size = block_span,
            .context = self,
            .readFn = ethercReadThunk,
            .writeFn = ethercWriteThunk,
        };
    }
};

fn edmacReadThunk(ctx: *anyopaque, address: u32, width: u3) u32 {
    const self: *Etherc = @ptrCast(@alignCast(ctx));
    return self.readEdmac(address, width);
}

fn edmacWriteThunk(ctx: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Etherc = @ptrCast(@alignCast(ctx));
    self.writeEdmac(address, width, value);
}

fn ethercReadThunk(ctx: *anyopaque, address: u32, width: u3) u32 {
    const self: *Etherc = @ptrCast(@alignCast(ctx));
    return self.readEtherc(address, width);
}

fn ethercWriteThunk(ctx: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Etherc = @ptrCast(@alignCast(ctx));
    self.writeEtherc(address, width, value);
}

test "RA8E1 EDMAC0 auto-clears SWR/TR and ETHERC0 stores MAC address registers" {
    var eth = Etherc.init();
    eth.writeEdmac(edmac_base + edmac_off.edmr, 4, field.edmr_swr | 0x40);
    try std.testing.expectEqual(@as(u32, 0x40), eth.readEdmac(edmac_base + edmac_off.edmr, 4));
    try std.testing.expectEqual(@as(u32, 1), eth.resets);

    eth.writeEdmac(edmac_base + edmac_off.edtrr, 4, field.edtrr_tr);
    try std.testing.expectEqual(@as(u32, 0), eth.readEdmac(edmac_base + edmac_off.edtrr, 4));
    try std.testing.expectEqual(@as(u32, 1), eth.tx_kicks);

    eth.writeEtherc(etherc_base + etherc_off.mahr, 4, 0x7490_5000);
    eth.writeEtherc(etherc_base + etherc_off.malr, 4, 0x0000_1234);
    try std.testing.expectEqual(@as(u32, 0x7490_5000), eth.readEtherc(etherc_base + etherc_off.mahr, 4));
    try std.testing.expectEqual(@as(u32, 0x0000_1234), eth.readEtherc(etherc_base + etherc_off.malr, 4));
}
