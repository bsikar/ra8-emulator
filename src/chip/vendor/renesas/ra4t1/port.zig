//! RA4T1 I/O Ports (`PORT0..5, 8 = 0x4008_0000 + 0x20*m`) and Pin Function Select
//! (`PFS = 0x4008_0800`, `PWPR = 0x4008_0D03`, `PWPRS = 0x4008_0D05`, `PmSAR = 0x4008_0D10`)
//! (R01UH0999EJ0140 Rev.1.40 Ch. 18, pp. 414–435; R20UT5524EG0100; RA8EMU-A-71).
//!
//! Reset `PmnPFS` values (`P000..P003 = 0x0000_8000`, `P108 = 0x0001_0410`,
//! `P201 = 0x0000_0010`, `P300 = 0x0001_0010`) and FPB-RA4T1 board pull-ups
//! (`P200`, `P201`, `P206`, `P208` high so `PORT2.PIDR == 0x01C3` when `P207 = 1`)
//! match physical bench capture on `R7FA4T1BB3CFM`.
const std = @import("std");

const chip = @import("../../../root.zig");
const sysc = @import("sysc.zig");

const registry = chip.periph.registry;

const port_base: u32 = 0x4008_0000;
const port_size: u32 = 0x120;
const pfs_base: u32 = 0x4008_0800;
const pfs_size: u32 = 0x540;

pub const slot_count: usize = 7; // PORT0..PORT5 and PORT8

const reg_ofs = struct {
    pub const pcntr1: u32 = 0x00;
    pub const pcntr2: u32 = 0x04;
    pub const pcntr3: u32 = 0x08;
    pub const pcntr4: u32 = 0x0C;
    pub const pwpr: u32 = 0x4008_0D03 - pfs_base;
    pub const pwprs: u32 = 0x4008_0D05 - pfs_base;
    const pmsar: u32 = 0x4008_0D10 - pfs_base;
};

const pfs_mask = struct {
    pub const podr: u32 = 1 << 0;
    pub const pidr: u32 = 1 << 1;
    pub const pdr: u32 = 1 << 2;
    const pcr: u32 = 1 << 4;
    pub const writemask: u32 = 0x1F01_CF55;
};

pub const Port = struct {
    pdr: [slot_count]u16 = @splat(0),
    podr: [slot_count]u16 = @splat(0),
    eidr: [slot_count]u16 = @splat(0),
    /// Board-level default high inputs (pull-ups / strapped pins).
    /// `PORT2`: `P200` (NMI), `P201` (MD pull-up), `P206` (LED2 net), `P208` (Arduino RESET#).
    external_high: [slot_count]u16 = .{
        0x0000, // PORT0
        0x0100, // PORT1: P108 (SWDIO pull-up)
        0x0143, // PORT2: P200, P201, P206, P208 -> 0x01C3 when P207 = 1
        0x0001, // PORT3: P300 (SWCLK pull-up)
        0x0000, // PORT4
        0x0000, // PORT5
        0x0000, // PORT8
    },
    pfs: [slot_count][16]u32 = initPfs(),
    pmsar: [slot_count]u16 = @splat(0xFFFF),
    pwpr: u8 = 0x80,
    pwprs: u8 = 0x80,
    pfs_writes: u32 = 0,
    pfs_blocked: u32 = 0,
    protection: ?*const sysc.Sysc = null,

    pub fn init(protection: ?*const sysc.Sysc) Port {
        return .{ .protection = protection };
    }

    pub fn portBlock(self: *Port) registry.Block {
        return .{
            .name = "RA4T1 PORT",
            .base = port_base,
            .size = port_size,
            .context = self,
            .readFn = readPortThunk,
            .writeFn = writePortThunk,
            .peekFn = readPortThunk,
        };
    }

    pub fn pfsBlock(self: *Port) registry.Block {
        return .{
            .name = "RA4T1 PFS",
            .base = pfs_base,
            .size = pfs_size,
            .context = self,
            .readFn = readPfsThunk,
            .writeFn = writePfsThunk,
            .peekFn = readPfsThunk,
        };
    }

    pub fn pidrOf(self: *const Port, port_num: u8) u16 {
        const idx = slotOf(port_num) orelse return 0;
        const out_mask = self.pdr[idx];
        const pullup_mask = self.pullups(idx);
        const in_high = self.external_high[idx] | pullup_mask;
        return (self.podr[idx] & out_mask) | (in_high & ~out_mask);
    }

    pub fn setInput(self: *Port, port_num: u8, pin: u4, high: bool) void {
        const idx = slotOf(port_num) orelse return;
        const bit = @as(u16, 1) << pin;
        if (high) {
            self.external_high[idx] |= bit;
        } else {
            self.external_high[idx] &= ~bit;
        }
    }

    fn pullups(self: *const Port, idx: usize) u16 {
        var mask: u16 = 0;
        for (0..16) |pin| {
            if ((self.pfs[idx][pin] & pfs_mask.pcr) != 0) mask |= @as(u16, 1) << @intCast(pin);
        }
        return mask;
    }

    fn readPortThunk(ctx: *anyopaque, address: u32, width: u3) u32 {
        const self: *const Port = @ptrCast(@alignCast(ctx));
        return self.readPort(address, width);
    }

    fn writePortThunk(ctx: *anyopaque, address: u32, width: u3, value: u32) void {
        const self: *Port = @ptrCast(@alignCast(ctx));
        self.writePort(address, width, value);
    }

    fn readPort(self: *const Port, address: u32, width: u3) u32 {
        if (width == 0 or address < port_base or address - port_base >= port_size) return 0;
        const off = address - port_base;
        const port_num: u8 = @intCast(off / 0x20);
        const idx = slotOf(port_num) orelse return 0;
        const reg = off % 0x20;
        const aligned = reg & ~@as(u32, 3);
        const word: u32 = switch (aligned) {
            reg_ofs.pcntr1 => (@as(u32, self.podr[idx]) << 16) | self.pdr[idx],
            reg_ofs.pcntr2 => (@as(u32, self.eidr[idx]) << 16) | self.pidrOf(port_num),
            else => 0,
        };
        const shift: u5 = @intCast((reg & 3) * 8);
        return maskWidth(word >> shift, width);
    }

    fn writePort(self: *Port, address: u32, width: u3, value: u32) void {
        if (width == 0 or address < port_base or address - port_base >= port_size) return;
        const off = address - port_base;
        const port_num: u8 = @intCast(off / 0x20);
        const idx = slotOf(port_num) orelse return;
        const reg = off % 0x20;
        const aligned = reg & ~@as(u32, 3);
        const base = port_base + @as(u32, port_num) * 0x20;
        const word = widenWrite(self.readPort(base + aligned, 4), reg & 3, width, value);
        switch (aligned) {
            reg_ofs.pcntr1 => self.applyPcntr1(idx, word),
            reg_ofs.pcntr3 => self.applyPcntr3(idx, word),
            reg_ofs.pcntr4 => {
                if (port_num >= 1 and port_num <= 4) self.applyEosrEorr(idx, word);
            },
            else => {},
        }
    }

    fn applyPcntr1(self: *Port, idx: usize, word: u32) void {
        self.pdr[idx] = @truncate(word);
        self.podr[idx] = @truncate(word >> 16);
        self.syncPfsPins(idx);
    }

    fn applyPcntr3(self: *Port, idx: usize, word: u32) void {
        const set_mask: u16 = @truncate(word);
        const clr_mask: u16 = @truncate(word >> 16);
        self.podr[idx] = (self.podr[idx] | set_mask) & ~clr_mask;
        self.syncPfsPins(idx);
    }

    fn applyEosrEorr(self: *Port, idx: usize, word: u32) void {
        const set_mask: u16 = @truncate(word);
        const clr_mask: u16 = @truncate(word >> 16);
        self.eidr[idx] = (self.eidr[idx] | set_mask) & ~clr_mask;
    }

    fn syncPfsPins(self: *Port, idx: usize) void {
        for (0..16) |pin| {
            const bit = @as(u16, 1) << @intCast(pin);
            var val = self.pfs[idx][pin] & ~(pfs_mask.pdr | pfs_mask.podr);
            if ((self.pdr[idx] & bit) != 0) val |= pfs_mask.pdr;
            if ((self.podr[idx] & bit) != 0) val |= pfs_mask.podr;
            self.pfs[idx][pin] = val;
        }
    }

    fn readPfsThunk(ctx: *anyopaque, address: u32, width: u3) u32 {
        const self: *const Port = @ptrCast(@alignCast(ctx));
        return self.readPfs(address, width);
    }

    fn writePfsThunk(ctx: *anyopaque, address: u32, width: u3, value: u32) void {
        const self: *Port = @ptrCast(@alignCast(ctx));
        self.writePfs(address, width, value);
    }

    fn readPfs(self: *const Port, address: u32, width: u3) u32 {
        if (width == 0 or address < pfs_base or address - pfs_base >= pfs_size) return 0;
        const off = address - pfs_base;
        if (off < 0x500) return self.readPinPfs(off, width);
        if (off == reg_ofs.pwpr) return self.pwpr;
        if (off == reg_ofs.pwprs) return self.pwprs;
        if (off >= reg_ofs.pmsar and off < reg_ofs.pmsar + 0x14) {
            const port_num: u8 = @intCast((off - reg_ofs.pmsar) / 2);
            const idx = slotOf(port_num) orelse return 0xFFFF;
            return self.pmsar[idx];
        }
        return 0;
    }

    fn readPinPfs(self: *const Port, off: u32, width: u3) u32 {
        const port_num: u8 = @intCast(off / 0x40);
        const idx = slotOf(port_num) orelse return 0;
        const pin: usize = @intCast((off % 0x40) / 4);
        var val = self.pfs[idx][pin] & ~pfs_mask.pidr;
        if ((self.pidrOf(port_num) & (@as(u16, 1) << @intCast(pin))) != 0) {
            val |= pfs_mask.pidr;
        }
        const shift: u5 = @intCast((off & 3) * 8);
        return maskWidth(val >> shift, width);
    }

    fn writePfs(self: *Port, address: u32, width: u3, value: u32) void {
        if (width == 0 or address < pfs_base or address - pfs_base >= pfs_size) return;
        const off = address - pfs_base;
        if (off < 0x500) {
            self.writePinPfs(off, width, value);
            return;
        }
        if (off == reg_ofs.pwpr) {
            self.pwpr = updatePwpr(self.pwpr, @truncate(value));
            return;
        }
        if (off == reg_ofs.pwprs) {
            if (self.allowsSecurity()) self.pwprs = updatePwpr(self.pwprs, @truncate(value));
            return;
        }
        if (off >= reg_ofs.pmsar and off < reg_ofs.pmsar + 0x14) {
            if (!self.allowsSecurity()) return;
            const port_num: u8 = @intCast((off - reg_ofs.pmsar) / 2);
            const idx = slotOf(port_num) orelse return;
            self.pmsar[idx] = @truncate(value);
        }
    }

    fn writePinPfs(self: *Port, off: u32, width: u3, value: u32) void {
        const port_num: u8 = @intCast(off / 0x40);
        const idx = slotOf(port_num) orelse return;
        const pin: u4 = @intCast((off % 0x40) / 4);
        const is_nonsecure = (self.pmsar[idx] & (@as(u16, 1) << pin)) != 0;
        const unlocked = if (is_nonsecure) (self.pwpr & 0x40) != 0 else (self.pwprs & 0x40) != 0;
        if (!unlocked) {
            self.pfs_blocked +|= 1;
            return;
        }
        self.pfs_writes +|= 1;
        const current = self.pfs[idx][pin];
        const next = widenWrite(current, off & 3, width, value) & pfs_mask.writemask;
        self.pfs[idx][pin] = next & ~pfs_mask.pidr;
        const bit = @as(u16, 1) << pin;
        if ((next & pfs_mask.pdr) != 0) self.pdr[idx] |= bit else self.pdr[idx] &= ~bit;
        if ((next & pfs_mask.podr) != 0) self.podr[idx] |= bit else self.podr[idx] &= ~bit;
    }

    fn allowsSecurity(self: *const Port) bool {
        if (self.protection) |guard| return guard.allows(sysc.prc.security);
        return true;
    }
};

fn slotOf(port_num: u8) ?usize {
    return switch (port_num) {
        0...5 => port_num,
        8 => 6,
        else => null,
    };
}

fn initPfs() [slot_count][16]u32 {
    var table: [slot_count][16]u32 = @splat(@splat(0));
    table[0][0] = 0x0000_8000;
    table[0][1] = 0x0000_8000;
    table[0][2] = 0x0000_8000;
    table[0][3] = 0x0000_8000;
    table[1][8] = 0x0001_0410;
    table[2][1] = 0x0000_0010;
    table[3][0] = 0x0001_0010;
    return table;
}

fn updatePwpr(current: u8, byte: u8) u8 {
    // B0WI must already be 0 (or cleared to 0 while PFSWE stays 0) before setting PFSWE.
    if ((byte & 0x80) != 0) return 0x80;
    if ((current & 0x80) != 0) return byte & 0x80;
    return byte & 0x40;
}

fn maskWidth(value: u32, width: u3) u32 {
    return switch (width) {
        1 => value & 0xFF,
        2 => value & 0xFFFF,
        else => value,
    };
}

fn widenWrite(current: u32, byte_off: u32, width: u3, value: u32) u32 {
    const shift: u5 = @intCast(byte_off * 8);
    const width_mask: u32 = switch (width) {
        1 => 0xFF,
        2 => 0xFFFF,
        else => return value,
    };
    const shifted_mask = width_mask << shift;
    return (current & ~shifted_mask) | ((value & width_mask) << shift);
}

const port = @This();

test "PORT2 PIDR returns 0x01C3 when P207 is driven high" {
    var unit = port.Port.init(null);
    const port2 = port.port_base + 0x40;
    try std.testing.expectEqual(@as(u32, 0x0143), unit.readPort(port2 + port.reg_ofs.pcntr2, 4));

    unit.writePort(port2 + port.reg_ofs.pcntr1, 4, (@as(u32, 1 << 7) << 16) | (1 << 7));
    try std.testing.expectEqual(@as(u32, 0x01C3), unit.readPort(port2 + port.reg_ofs.pcntr2, 4) & 0xFFFF);

    unit.writePort(port2 + port.reg_ofs.pcntr3, 4, @as(u32, 1 << 7) << 16);
    try std.testing.expectEqual(@as(u32, 0x0143), unit.readPort(port2 + port.reg_ofs.pcntr2, 4) & 0xFFFF);
}

test "PmnPFS reset values and PWPR two-step unlock match RA4T1 HUM" {
    var unit = port.Port.init(null);
    try std.testing.expectEqual(@as(u32, 0x0000_8000), unit.readPfs(port.pfs_base, 4)); // P000
    // P108, P201, P300 have pull-ups enabled (PCR=1) so live PIDR bit 1 reads high.
    try std.testing.expectEqual(@as(u32, 0x0001_0412), unit.readPfs(port.pfs_base + 0x40 + 8 * 4, 4)); // P108
    try std.testing.expectEqual(@as(u32, 0x0000_0012), unit.readPfs(port.pfs_base + 0x80 + 1 * 4, 4)); // P201
    try std.testing.expectEqual(@as(u32, 0x0001_0012), unit.readPfs(port.pfs_base + 0xC0, 4)); // P300

    const p109 = port.pfs_base + 0x40 + 9 * 4;
    // Direct PFSWE write while B0WI=1 is refused.
    unit.writePfs(port.pfs_base + port.reg_ofs.pwpr, 1, 0x40);
    unit.writePfs(p109, 4, 0x0501_0405);
    try std.testing.expectEqual(@as(u32, 0), unit.readPfs(p109, 4));
    try std.testing.expectEqual(@as(u32, 1), unit.pfs_blocked);

    // Two-step unlock succeeds.
    unit.writePfs(port.pfs_base + port.reg_ofs.pwpr, 1, 0x00);
    unit.writePfs(port.pfs_base + port.reg_ofs.pwpr, 1, 0x40);
    unit.writePfs(p109, 4, 0x0501_0405);
    // Live PIDR (bit 1) reflects PODR=1 when PDR=1 -> 0x0501_0407.
    try std.testing.expectEqual(@as(u32, 0x0501_0407), unit.readPfs(p109, 4));
}

test "PORT8 byte write does not overflow or corrupt PORT0" {
    var unit = port.Port.init(null);
    const port0 = port.port_base;
    const port8 = port.port_base + 8 * 0x20;
    unit.writePort(port0 + port.reg_ofs.pcntr1, 4, 0x0003_0003);
    unit.writePort(port8 + port.reg_ofs.pcntr1, 1, 0x01);
    try std.testing.expectEqual(@as(u32, 0x0003_0003), unit.readPort(port0 + port.reg_ofs.pcntr1, 4));
    try std.testing.expectEqual(@as(u32, 0x01), unit.readPort(port8 + port.reg_ofs.pcntr1, 1));
}

test "ra4t1 port guards zero-width accesses and out-of-window addresses via port and PFS blocks" {
    var unit = port.Port.init(null);
    const pb = unit.portBlock();
    const fb = unit.pfsBlock();
    const peek_p = pb.peekFn orelse return error.MissingPeek;
    const peek_f = fb.peekFn orelse return error.MissingPeek;

    // Zero-width reads return 0 and zero-width writes do not overwrite registers.
    pb.writeFn(pb.context, port.port_base, 4, 0x0005_0005);
    try std.testing.expectEqual(@as(u32, 0), pb.readFn(pb.context, port.port_base, 0));
    try std.testing.expectEqual(@as(u32, 0), peek_p(pb.context, port.port_base, 0));
    pb.writeFn(pb.context, port.port_base, 0, 0xFFFF_FFFF);
    try std.testing.expectEqual(@as(u32, 0x0005_0005), peek_p(pb.context, port.port_base, 4));

    try std.testing.expectEqual(@as(u32, 0), fb.readFn(fb.context, port.pfs_base, 0));
    try std.testing.expectEqual(@as(u32, 0), peek_f(fb.context, port.pfs_base, 0));
    fb.writeFn(fb.context, port.pfs_base + port.reg_ofs.pwpr, 0, 0x00);
    try std.testing.expectEqual(@as(u32, 0x80), fb.readFn(fb.context, port.pfs_base + port.reg_ofs.pwpr, 1));

    // Out-of-window and unimplemented port slot (PORT6) accesses return 0 / no-op.
    try std.testing.expectEqual(@as(u32, 0), pb.readFn(pb.context, port.port_base - 4, 4));
    try std.testing.expectEqual(@as(u32, 0), pb.readFn(pb.context, port.port_base + 6 * 0x20, 4));
    try std.testing.expectEqual(@as(u32, 0), fb.readFn(fb.context, port.pfs_base - 4, 4));
    try std.testing.expectEqual(@as(u32, 0xFFFF), fb.readFn(fb.context, port.pfs_base + port.reg_ofs.pmsar + 6 * 2, 2));
}

test "ra4t1 port enforces PRCR security gating on PWPRS and PmSAR for secure pins" {
    var guard = sysc.Sysc.init();
    var unit = port.Port.init(&guard);
    const pmsar1 = port.pfs_base + port.reg_ofs.pmsar + 2; // PORT1
    const p109 = port.pfs_base + 0x40 + 9 * 4;

    // With PRCR.PRC4 locked, PWPRS and PmSAR writes are ignored.
    unit.writePfs(pmsar1, 2, 0x0000);
    unit.writePfs(port.pfs_base + port.reg_ofs.pwprs, 1, 0x00);
    try std.testing.expectEqual(@as(u32, 0xFFFF), unit.readPfs(pmsar1, 2));
    try std.testing.expectEqual(@as(u32, 0x80), unit.readPfs(port.pfs_base + port.reg_ofs.pwprs, 1));

    // Unlock PRCR.PRC4: mark PORT1 pin 9 secure (bit 9 = 0), so PWPR cannot unlock it, PWPRS can.
    guard.write(sysc.win_base + sysc.ofs.prcr, 2, 0xA500 | sysc.prc.security);
    unit.writePfs(pmsar1, 2, 0xFDFF);
    try std.testing.expectEqual(@as(u32, 0xFDFF), unit.readPfs(pmsar1, 2));

    unit.writePfs(port.pfs_base + port.reg_ofs.pwpr, 1, 0x00);
    unit.writePfs(port.pfs_base + port.reg_ofs.pwpr, 1, 0x40);
    unit.writePfs(p109, 4, 0x0000_0005);
    try std.testing.expectEqual(@as(u32, 1), unit.pfs_blocked);

    unit.writePfs(port.pfs_base + port.reg_ofs.pwprs, 1, 0x00);
    unit.writePfs(port.pfs_base + port.reg_ofs.pwprs, 1, 0x40);
    unit.writePfs(p109, 4, 0x0000_0005);
    try std.testing.expectEqual(@as(u32, 1), unit.pfs_writes);
    try std.testing.expectEqual(@as(u32, 0x0000_0007), unit.readPfs(p109, 4));
}

test "ra4t1 port handles PCNTR4 EOSR/EORR on PORT1..4 only and setInput overrides external inputs" {
    var unit = port.Port.init(null);
    const port1 = port.port_base + 0x20;
    const port0 = port.port_base;

    // PORT1 supports PCNTR4 (EOSR sets EIDR, EORR clears EIDR); PORT0 ignores PCNTR4.
    unit.writePort(port1 + port.reg_ofs.pcntr4, 4, 0x0000_000A);
    try std.testing.expectEqual(@as(u32, 0x000A), unit.readPort(port1 + port.reg_ofs.pcntr2, 4) >> 16);
    unit.writePort(port1 + port.reg_ofs.pcntr4, 4, 0x0002_0000);
    try std.testing.expectEqual(@as(u32, 0x0008), unit.readPort(port1 + port.reg_ofs.pcntr2, 4) >> 16);

    unit.writePort(port0 + port.reg_ofs.pcntr4, 4, 0x0000_000F);
    try std.testing.expectEqual(@as(u32, 0), unit.readPort(port0 + port.reg_ofs.pcntr2, 4) >> 16);

    // setInput toggles external input bit on valid port and ignores invalid port number.
    unit.setInput(0, 5, true);
    try std.testing.expectEqual(@as(u16, 1 << 5), unit.pidrOf(0));
    unit.setInput(0, 5, false);
    try std.testing.expectEqual(@as(u16, 0), unit.pidrOf(0));
    unit.setInput(6, 0, true);
    try std.testing.expectEqual(@as(u16, 0), unit.pidrOf(6));
}

test "ra4t1 port saturates pfs_blocked and pfs_writes counters near maxInt" {
    var unit = port.Port.init(null);
    const p000 = port.pfs_base;
    unit.pfs_blocked = std.math.maxInt(u32);
    unit.writePfs(p000, 4, 0x0000_0005);
    try std.testing.expectEqual(std.math.maxInt(u32), unit.pfs_blocked);

    unit.writePfs(port.pfs_base + port.reg_ofs.pwpr, 1, 0x00);
    unit.writePfs(port.pfs_base + port.reg_ofs.pwpr, 1, 0x40);
    unit.pfs_writes = std.math.maxInt(u32);
    unit.writePfs(p000, 4, 0x0000_0005);
    try std.testing.expectEqual(std.math.maxInt(u32), unit.pfs_writes);
}
