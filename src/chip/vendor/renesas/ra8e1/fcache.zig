//! Flash Cache and wait-cycle control (`FCACHE` at `0x4001_C100`).
//!
//! `R01UH1129EJ0110` §49.4.1–49.4.4 (pp. 1828–1830):
//! - `FCACHEE`  `+0x000` (16b, reset `0x0000`): bit 0 `FCACHEEN`
//! - `FCACHEIV` `+0x004` (16b, reset `0x0000`): bit 0 `FCACHEIV` (self-clearing invalidate)
//! - `FLWT`     `+0x01C` ( 8b, reset `0x00`  ): bits `[2:0]` flash wait states
//! - `FSAR`     `+0x040` (16b, reset `0x0000`): bits `0,1,8,9,10` security attribution (`PRC4`)
const std = @import("std");

const bytelanes = @import("../../../periph/bytelanes.zig");
const periph = @import("../../../periph/registry.zig");
const prcr = @import("../../../periph/prcr.zig");

const chip_root = @import("../../../root.zig");

/// Base address and span (`FCACHE` `0x4001_C100`..`0x4001_C143`, NS `0x5001_C100`).
pub const win_base: u32 = 0x4001_C100;
pub const win_span: u32 = 0x44;

/// Byte offsets inside the `FCACHE` window.
pub const off = struct {
    pub const fcachee: u32 = 0x000;
    pub const fcacheiv: u32 = 0x004;
    pub const flwt: u32 = 0x01C;
    pub const fsar: u32 = 0x040;
};

/// Valid writable bit masks per register.
pub const mask = struct {
    pub const fcachee: u16 = 0x0001;
    pub const fcacheiv: u16 = 0x0001;
    pub const flwt: u8 = 0x07;
    pub const fsar: u16 = 0x0703;
};

/// Flash cache enable, invalidate, wait-state, and security-attribution block.
pub const Fcache = struct {
    protection: ?*const prcr.Prcr = null,
    fcachee: u16 = 0,
    flwt: u8 = 0,
    fsar: u16 = 0,
    invalidations: u32 = 0,
    stores: u32 = 0,
    dropped_locked: u32 = 0,

    pub fn init(protection: ?*const prcr.Prcr) Fcache {
        return .{ .protection = protection };
    }

    pub fn quiet(self: *const Fcache) bool {
        return self.stores == 0 and self.dropped_locked == 0 and self.invalidations == 0;
    }

    pub fn read(self: *const Fcache, address: u32, width: u3) u32 {
        const base = address -% win_base;
        if (base >= win_span) return 0;
        var answer: u32 = 0;
        var lane: u32 = 0;
        while (lane < bytelanes.span(width)) : (lane += 1) {
            answer = bytelanes.place(answer, self.readByte(base + lane), lane);
        }
        return answer;
    }

    pub fn write(self: *Fcache, address: u32, width: u3, value: u32) void {
        const base = address -% win_base;
        if (base >= win_span) return;
        const end = base + bytelanes.span(width);
        if (base < off.fsar + 2 and end > off.fsar and !self.sarUnlocked()) {
            self.dropped_locked +%= 1;
            return;
        }
        var wrote = false;
        var lane: u32 = 0;
        while (lane < bytelanes.span(width)) : (lane += 1) {
            if (self.writeByte(base + lane, bytelanes.byteAt(value, lane))) wrote = true;
        }
        if (wrote) self.stores +%= 1;
    }

    pub fn block(self: *Fcache) periph.Block {
        return .{
            .name = "FCACHE",
            .base = win_base,
            .size = win_span,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
        };
    }

    fn sarUnlocked(self: *const Fcache) bool {
        const prot = self.protection orelse return true;
        return prot.unlocked(prcr.group.sar);
    }

    fn readByte(self: *const Fcache, offset: u32) u8 {
        return switch (offset) {
            off.fcachee => @truncate(self.fcachee),
            off.flwt => self.flwt,
            off.fsar => @truncate(self.fsar),
            off.fsar + 1 => @truncate(self.fsar >> 8),
            else => 0,
        };
    }

    fn writeByte(self: *Fcache, offset: u32, byte: u8) bool {
        switch (offset) {
            off.fcachee => self.fcachee = byte & @as(u8, @truncate(mask.fcachee)),
            off.fcacheiv => if (byte & @as(u8, @truncate(mask.fcacheiv)) != 0) {
                self.invalidations +%= 1;
            },
            off.flwt => self.flwt = byte & mask.flwt,
            off.fsar => self.fsar = (self.fsar & 0xFF00) | (byte & 0x03),
            off.fsar + 1 => self.fsar = (self.fsar & 0x00FF) | (@as(u16, byte & 0x07) << 8),
            else => return false,
        }
        return true;
    }
};

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *Fcache = @ptrCast(@alignCast(context));
    return self.read(address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Fcache = @ptrCast(@alignCast(context));
    self.write(address, width, value);
}

const fcache = @This();

const test_prcr = chip_root.periph.prcr;

const registry = chip_root.periph.registry;

test "reset defaults match R01UH1129EJ0110 section 49.4" {
    var prot = test_prcr.Prcr.init();
    var unit = fcache.Fcache.init(&prot);
    try std.testing.expect(unit.quiet());
    try std.testing.expectEqual(@as(u32, 0), unit.read(fcache.win_base + fcache.off.fcachee, 2));
    try std.testing.expectEqual(@as(u32, 0), unit.read(fcache.win_base + fcache.off.fcacheiv, 2));
    try std.testing.expectEqual(@as(u32, 0), unit.read(fcache.win_base + fcache.off.flwt, 1));
    try std.testing.expectEqual(@as(u32, 0), unit.read(fcache.win_base + fcache.off.fsar, 2));
}

test "FLWT retains wait cycles bits 2:0 and FCACHEE retains enable bit 0" {
    var unit = fcache.Fcache.init(null);
    unit.write(fcache.win_base + fcache.off.flwt, 1, 0xFC);
    try std.testing.expectEqual(@as(u32, 0x04), unit.read(fcache.win_base + fcache.off.flwt, 1));
    unit.write(fcache.win_base + fcache.off.flwt, 1, 0x00);
    try std.testing.expectEqual(@as(u32, 0x00), unit.read(fcache.win_base + fcache.off.flwt, 1));

    unit.write(fcache.win_base + fcache.off.fcachee, 2, 0xFFFF);
    try std.testing.expectEqual(@as(u32, 1), unit.read(fcache.win_base + fcache.off.fcachee, 2));
    unit.write(fcache.win_base + fcache.off.fcacheiv, 2, 0x0001);
    try std.testing.expectEqual(@as(u32, 0), unit.read(fcache.win_base + fcache.off.fcacheiv, 2));
    try std.testing.expectEqual(@as(u32, 1), unit.invalidations);
    try std.testing.expect(!unit.quiet());
}

test "FSAR requires PRCR.PRC4 unlock and masks valid bits" {
    var prot = test_prcr.Prcr.init();
    var unit = fcache.Fcache.init(&prot);
    unit.write(fcache.win_base + fcache.off.fsar, 2, 0xFFFF);
    try std.testing.expectEqual(@as(u32, 0), unit.read(fcache.win_base + fcache.off.fsar, 2));
    try std.testing.expectEqual(@as(u32, 1), unit.dropped_locked);

    prot.write(test_prcr.win_base, 2, test_prcr.unlockWord(test_prcr.group.sar));
    unit.write(fcache.win_base + fcache.off.fsar, 2, 0xFFFF);
    try std.testing.expectEqual(@as(u32, fcache.mask.fsar), unit.read(fcache.win_base + fcache.off.fsar, 2));
}

test "FCACHE answers via peripheral bus for secure and NS addresses" {
    var bus = registry.Bus.init(std.testing.allocator);
    defer bus.deinit();
    var unit = fcache.Fcache.init(null);
    try bus.add(unit.block());
    bus.write(0x5001_C11C, 1, 0x03);
    try std.testing.expectEqual(@as(u32, 0x03), bus.read(0x4001_C11C, 1));
    try std.testing.expectEqual(@as(u32, 0x03), bus.read(0x5001_C11C, 1));
}

test "overlapping wide write into FSAR cannot bypass PRCR.PRC4 lock and below-base access is safe" {
    const guard = test_prcr.Prcr.init();
    var unit = fcache.Fcache.init(&guard);
    unit.write(fcache.win_base + fcache.off.fsar - 2, 4, 0x0703_0000);
    try std.testing.expectEqual(@as(u16, 0), unit.fsar);
    try std.testing.expectEqual(@as(u32, 1), unit.dropped_locked);
    try std.testing.expectEqual(@as(u32, 0), unit.read(fcache.win_base - 1, 4));
    unit.write(fcache.win_base - 1, 4, 0xFFFF_FFFF);
}
