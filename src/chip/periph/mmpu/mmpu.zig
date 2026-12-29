//! Bus Initiator MPU (MMPU) at 0x4000_0000 (HUM Ch 16.3, ra8_hal/regs/mpu.zig).
//!
//! Models MMPUOAD/MMPUOADPT and per-initiator enable, enable-protect,
//! region-protect, and region access/start/end registers for DMAC0/1, EDMAC,
//! GLCDC, DRW, MIPI-DSI, CEU, and MIPI-CSI/VIN, plus region access checking.
//!
//! Attaches two non-overlapping bus windows (`0x4000_0000..0x4000_0D00` and
//! `0x4000_0E00..0x4000_1030`) so `spmon` can claim `0x4000_0D00..0x4000_0D20`
//! without bus collision (HUM Ch 16 places MMPUENCEU at +0x0D00 on RA8D2/P1,
//! while ra8_hal/regs/mpu.zig declares SPMON at 0x4000_0D00).
const std = @import("std");

const lanes = @import("../lanes.zig");
const periph = @import("../registry.zig");
pub const regs = @import("regs.zig");

const chip_root = @import("../../root.zig");

pub const win_base = regs.win_base;
pub const windows = regs.windows;
pub const Group = regs.Group;

pub const Region = struct {
    ac: u16 = 0,
    start: u32 = 0,
    end: u32 = 0,
};

pub const GroupState = struct {
    enabled: bool = false,
    en_protected: bool = false,
    reg_protected: bool = false,
    sec_reg_protected: bool = false,
    regions: [regs.max_regions]Region = @splat(.{}),
};

pub const Mmpu = struct {
    /// MMPUOAD.OAD: 0 = bus error IRQ, 1 = reset on violation.
    oad_reset: bool = false,
    /// MMPUOADPT.PROTECT: locks MMPUOAD.
    oad_protected: bool = false,
    groups: [regs.group_count]GroupState = @splat(.{}),

    stores: u32 = 0,
    bad_keys: u32 = 0,
    dropped_protected: u32 = 0,
    violations: u32 = 0,
    last_fault_addr: u32 = 0,
    reset_requested: bool = false,

    pub fn init() Mmpu {
        return .{};
    }

    pub fn quiet(self: *const Mmpu) bool {
        return self.stores == 0 and self.bad_keys == 0 and
            self.dropped_protected == 0 and self.violations == 0;
    }

    /// Check whether a bus initiator access is permitted by this group's regions.
    pub fn checkAccess(self: *Mmpu, which: Group, address: u32, is_write: bool, is_privileged: bool) bool {
        const idx = @backingInt(which);
        const state = &self.groups[idx];
        if (!state.enabled) return true;
        const spec = regs.specs[idx];
        const allowed = regionAllows(state, spec, address, is_write, is_privileged);
        if (!allowed) {
            self.violations +%= 1;
            self.last_fault_addr = address;
            if (self.oad_reset) self.reset_requested = true;
        }
        return allowed;
    }

    pub fn read(self: *const Mmpu, address: u32, width: u3) u32 {
        if (width == 0 or address < win_base) return 0;
        const offset = address - win_base;
        const aligned = lanes.word(offset);
        return lanes.part(self.readWord(aligned), lanes.lane(offset), width);
    }

    pub fn write(self: *Mmpu, address: u32, width: u3, value: u32) void {
        if (width == 0 or address < win_base) return;
        const offset = address - win_base;
        self.writeWord(lanes.word(offset), lanes.lane(offset), width, value);
    }

    pub fn block(self: *Mmpu, win_index: usize) periph.Block {
        const w = windows[win_index];
        return .{
            .name = w.name,
            .base = w.base,
            .size = w.size,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
            .peekFn = readThunk,
        };
    }

    fn readWord(self: *const Mmpu, aligned: u32) u32 {
        if (aligned == regs.off.oad) return @intFromBool(self.oad_reset);
        if (aligned == regs.off.oadpt) return @intFromBool(self.oad_protected);
        for (regs.specs, 0..) |spec, i| {
            if (readGroupCtrl(&self.groups[i], spec, aligned)) |val| return val;
            if (readGroupRegion(&self.groups[i], spec, aligned)) |val| return val;
        }
        return 0;
    }

    fn writeWord(self: *Mmpu, aligned: u32, lane: u32, width: u3, value: u32) void {
        if (aligned == regs.off.oad) return self.writeOad(width, @truncate(value));
        if (aligned == regs.off.oadpt) return self.writeOadPt(width, @truncate(value));
        for (regs.specs, 0..) |spec, i| {
            if (self.tryWriteGroupCtrl(&self.groups[i], spec, aligned, width, @truncate(value))) return;
            if (self.tryWriteGroupRegion(&self.groups[i], spec, aligned, lane, width, value)) return;
        }
    }

    fn writeOad(self: *Mmpu, width: u3, value: u16) void {
        if (width < 2 or !regs.keyed(value)) {
            self.bad_keys +%= 1;
            return;
        }
        if (self.oad_protected) {
            self.dropped_protected +%= 1;
            return;
        }
        self.oad_reset = (value & regs.bit_oad) != 0;
        self.stores +%= 1;
    }

    fn writeOadPt(self: *Mmpu, width: u3, value: u16) void {
        if (width < 2 or !regs.keyed(value)) {
            self.bad_keys +%= 1;
            return;
        }
        self.oad_protected = (value & regs.bit_protect) != 0;
        self.stores +%= 1;
    }

    fn tryWriteGroupCtrl(
        self: *Mmpu,
        state: *GroupState,
        spec: regs.GroupSpec,
        aligned: u32,
        width: u3,
        value: u16,
    ) bool {
        if (aligned < spec.ctrl_off or aligned > spec.ctrl_off + 0x0C) return false;
        const rel = aligned - spec.ctrl_off;
        if (rel == 0x0C and !spec.has_sec_rpt) return false;
        if (width < 2 or !regs.keyed(value)) {
            self.bad_keys +%= 1;
            return true;
        }
        const bit = (value & 1) != 0;
        switch (rel) {
            0x00 => {
                if (state.en_protected) {
                    self.dropped_protected +%= 1;
                    return true;
                }
                state.enabled = bit;
            },
            0x04 => state.en_protected = bit,
            0x08 => state.reg_protected = bit,
            0x0C => state.sec_reg_protected = bit,
            else => return false,
        }
        self.stores +%= 1;
        return true;
    }

    fn tryWriteGroupRegion(
        self: *Mmpu,
        state: *GroupState,
        spec: regs.GroupSpec,
        aligned: u32,
        lane: u32,
        width: u3,
        value: u32,
    ) bool {
        const span = @as(u32, spec.regions) * 0x10;
        if (aligned < spec.region_off or aligned >= spec.region_off + span) return false;
        const rel = aligned - spec.region_off;
        const slot = rel / 0x10;
        const field = rel % 0x10;
        if (field > 0x08) return false;
        if (state.reg_protected) {
            self.dropped_protected +%= 1;
            return true;
        }
        const align_mask = ~(spec.granularity - 1);
        const low_ones = spec.granularity - 1;
        const reg = &state.regions[slot];
        switch (field) {
            0x00 => {
                const mask: u16 = if (spec.has_pp) regs.ac.mask_dmac else regs.ac.mask_other;
                const merged: u16 = @truncate(lanes.merge(reg.ac, lane, width, value));
                reg.ac = merged & mask;
            },
            0x04 => reg.start = lanes.merge(reg.start, lane, width, value) & align_mask,
            0x08 => reg.end = lanes.merge(reg.end, lane, width, value) | low_ones,
            else => return false,
        }
        self.stores +%= 1;
        return true;
    }
};

fn readGroupCtrl(state: *const GroupState, spec: regs.GroupSpec, aligned: u32) ?u32 {
    if (aligned < spec.ctrl_off or aligned > spec.ctrl_off + 0x0C) return null;
    return switch (aligned - spec.ctrl_off) {
        0x00 => @intFromBool(state.enabled),
        0x04 => @intFromBool(state.en_protected),
        0x08 => @intFromBool(state.reg_protected),
        0x0C => if (spec.has_sec_rpt) @intFromBool(state.sec_reg_protected) else null,
        else => null,
    };
}

fn readGroupRegion(state: *const GroupState, spec: regs.GroupSpec, aligned: u32) ?u32 {
    const span = @as(u32, spec.regions) * 0x10;
    if (aligned < spec.region_off or aligned >= spec.region_off + span) return null;
    const rel = aligned - spec.region_off;
    const reg = state.regions[rel / 0x10];
    return switch (rel % 0x10) {
        0x00 => reg.ac,
        0x04 => reg.start,
        0x08 => reg.end,
        else => null,
    };
}

fn regionAllows(
    state: *const GroupState,
    spec: regs.GroupSpec,
    address: u32,
    is_write: bool,
    is_privileged: bool,
) bool {
    for (state.regions[0..spec.regions]) |reg| {
        if (reg.ac & regs.ac.enable == 0) continue;
        if (address < reg.start or address > reg.end) continue;
        if (spec.has_pp and (reg.ac & regs.ac.pp != 0) and !is_privileged) return false;
        if (is_write and (reg.ac & regs.ac.wp != 0)) return false;
        if (!is_write and (reg.ac & regs.ac.rp != 0)) return false;
        return true;
    }
    return false;
}

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *const Mmpu = @ptrCast(@alignCast(context));
    return self.read(address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Mmpu = @ptrCast(@alignCast(context));
    self.write(address, width, value);
}

const mmpu = @This();
const TestBus = chip_root.periph.registry.Bus;

test "MMPU enforces 0xA5 keys, protect locks, and evaluates DMAC0 region permissions" {
    var bus = TestBus.init(std.testing.allocator);
    defer bus.deinit();
    var unit = mmpu.Mmpu.init();
    for (0..windows.len) |i| {
        try bus.add(unit.block(i));
    }

    // Unkeyed write to MMPUOAD fails.
    bus.write(win_base + regs.off.oad, 2, 1);
    try std.testing.expectEqual(@as(u32, 0), bus.read(win_base + regs.off.oad, 2));
    try std.testing.expectEqual(@as(u32, 1), unit.bad_keys);

    // Keyed write sets OAD=1 (reset), then OADPT locks it.
    bus.write(win_base + regs.off.oad, 2, regs.keyedWord(1));
    bus.write(win_base + regs.off.oadpt, 2, regs.keyedWord(1));
    bus.write(win_base + regs.off.oad, 2, regs.keyedWord(0));
    try std.testing.expectEqual(@as(u32, 1), bus.read(win_base + regs.off.oad, 2));
    try std.testing.expectEqual(@as(u32, 1), unit.dropped_protected);

    // Program DMAC0 region 0: 0x2200_0000..0x2200_0FFF, read-only (WP=1, ENABLE=1).
    bus.write(win_base + 0x0204, 4, 0x2200_0010); // rounded down to 32B boundary
    bus.write(win_base + 0x0208, 4, 0x2200_0FE0); // low 5 bits become 1 -> 0x2200_0FFF
    bus.write(win_base + 0x0200, 2, regs.ac.enable | regs.ac.wp);
    try std.testing.expectEqual(@as(u32, 0x2200_0000), bus.read(win_base + 0x0204, 4));
    try std.testing.expectEqual(@as(u32, 0x2200_0FFF), bus.read(win_base + 0x0208, 4));

    // Lock DMAC0 regions and enable DMAC0 MMPU.
    bus.write(win_base + 0x0108, 2, regs.keyedWord(1));
    bus.write(win_base + 0x0200, 2, 0);
    try std.testing.expectEqual(@as(u32, regs.ac.enable | regs.ac.wp), bus.read(win_base + 0x0200, 2));
    bus.write(win_base + 0x0100, 2, regs.keyedWord(1));

    try std.testing.expect(unit.checkAccess(.dmac0, 0x2200_0100, false, true));
    try std.testing.expect(!unit.checkAccess(.dmac0, 0x2200_0100, true, true));
    try std.testing.expectEqual(@as(u32, 1), unit.violations);
    try std.testing.expect(unit.reset_requested);
}

test "MMPU window 1 serves MIPI-CSI/VIN registers without colliding with 0x4000_0D00" {
    var bus = TestBus.init(std.testing.allocator);
    defer bus.deinit();
    var unit = mmpu.Mmpu.init();
    for (0..windows.len) |i| {
        try bus.add(unit.block(i));
    }

    bus.write(win_base + 0x1004, 4, 0x6840_0000);
    bus.write(win_base + 0x1008, 4, 0x6840_F000);
    bus.write(win_base + 0x1000, 2, regs.ac.enable);
    bus.write(win_base + 0x0F00, 2, regs.keyedWord(1));

    try std.testing.expect(unit.checkAccess(.mipi_csi, 0x6840_1234, true, false));
    try std.testing.expect(!unit.checkAccess(.mipi_csi, 0x6850_0000, true, false));
}
