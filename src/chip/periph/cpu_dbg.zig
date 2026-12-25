//! CPU_DBG: CoreSight CPU debug status and authentication control (HUM Ch 2.9.5).
//!
//! Models DBGSTR (+0x000), DBGSTOPCR (+0x010), DBGAUTH0 (+0x020), and
//! ALCTRL (+0x100) at 0x4001_B000 (Non-secure alias folded by the bus).
//! Clearing DBGAUTH0 enable bits sets RO SWDBG [31] so software-initiated
//! debug lockdown reads back deterministically without real JTAG silicon.

const std = @import("std");

const lanes = @import("lanes.zig");
const periph = @import("registry.zig");

pub const win_base: u32 = 0x4001_B000;
pub const win_span: u32 = 0x104;

pub const regs = struct {
    const dbgstr: u32 = 0x000;
    const dbgstopcr: u32 = 0x010;
    pub const dbgauth0: u32 = 0x020;
    const alctrl: u32 = 0x100;
};

const dbgstr_bits = struct {
    const cdbgpwrupreq: u32 = 1 << 28;
    const cdbgpwrupack: u32 = 1 << 29;
};

pub const dbgauth0_bits = struct {
    const dbgen0: u32 = 1 << 0;
    const dbgen1: u32 = 1 << 1;
    const niden0: u32 = 1 << 4;
    const niden1: u32 = 1 << 5;
    const deviceen: u32 = 1 << 16;
    pub const swdbg: u32 = 1 << 31;
    const all_enables: u32 = dbgen0 | dbgen1 | niden0 | niden1 | deviceen;
};

const alctrl_bits = struct {
    const al_mask: u32 = 0x0000_00FF;
    const failcnt_mask: u32 = 0xC000_0000;
    const al0: u32 = 0x00;
    pub const al1: u32 = 0x05;
    const al2: u32 = 0xA5;
};

pub const Unit = struct {
    dbgstr: u32 = 0,
    dbgstopcr: u32 = 0,
    dbgauth0: u32 = dbgauth0_bits.all_enables,
    alctrl: u32 = alctrl_bits.al2,
    lockdown_writes: u32 = 0,

    pub fn quiet(self: *const Unit) bool {
        return self.lockdown_writes == 0 and self.dbgstopcr == 0 and
            self.dbgauth0 == dbgauth0_bits.all_enables and self.alctrl == alctrl_bits.al2;
    }

    pub fn read(self: *const Unit, address: u32, width: u3) u32 {
        if (width == 0 or address < win_base or address - win_base >= win_span) return 0;
        const offset = address - win_base;
        const aligned = offset & ~@as(u32, 3);
        const word: u32 = switch (aligned) {
            regs.dbgstr => self.dbgstr,
            regs.dbgstopcr => self.dbgstopcr,
            regs.dbgauth0 => self.dbgauth0,
            regs.alctrl => self.alctrl,
            else => 0,
        };
        return lanes.part(word, @intCast(offset & 3), width);
    }

    pub fn write(self: *Unit, address: u32, width: u3, value: u32) void {
        if (width == 0 or address < win_base or address - win_base >= win_span) return;
        const offset = address - win_base;
        const aligned = offset & ~@as(u32, 3);
        const lane: u2 = @intCast(offset & 3);
        switch (aligned) {
            regs.dbgstopcr => self.dbgstopcr = lanes.merge(self.dbgstopcr, lane, width, value),
            regs.dbgauth0 => {
                const merged = lanes.merge(self.dbgauth0, lane, width, value);
                self.dbgauth0 = (merged & dbgauth0_bits.all_enables) | dbgauth0_bits.swdbg;
                self.lockdown_writes +|= 1;
            },
            regs.alctrl => {
                const merged = lanes.merge(self.alctrl, lane, width, value);
                self.alctrl = merged & (alctrl_bits.al_mask | alctrl_bits.failcnt_mask);
            },
            else => {},
        }
    }

    pub fn block(self: *Unit) periph.Block {
        return .{
            .name = "CPU_DBG",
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

const cpu_dbg = @This();

fn at(offset: u32) u32 {
    return cpu_dbg.win_base + offset;
}

test "CPU_DBG starts with debug ports open, AL2 auth, and quiet status" {
    const unit = cpu_dbg.Unit{};
    try std.testing.expect(unit.quiet());
    try std.testing.expectEqual(@as(u32, 0), unit.read(at(cpu_dbg.regs.dbgstr), 4));
    try std.testing.expectEqual(cpu_dbg.dbgauth0_bits.all_enables, unit.read(at(cpu_dbg.regs.dbgauth0), 4));
    try std.testing.expectEqual(cpu_dbg.alctrl_bits.al2, unit.read(at(cpu_dbg.regs.alctrl), 4));
}

test "clearing DBGAUTH0 locks debug enables and raises SWDBG bit 31" {
    var unit = cpu_dbg.Unit{};
    unit.write(at(cpu_dbg.regs.dbgauth0), 4, 0);
    const val = unit.read(at(cpu_dbg.regs.dbgauth0), 4);
    try std.testing.expectEqual(@as(u32, 0), val & cpu_dbg.dbgauth0_bits.all_enables);
    try std.testing.expect((val & cpu_dbg.dbgauth0_bits.swdbg) != 0);
    try std.testing.expectEqual(@as(u32, 1), unit.lockdown_writes);
    try std.testing.expect(!unit.quiet());
}

test "ALCTRL accepts authentication level and fail count bits while DBGSTR stays RO" {
    var unit = cpu_dbg.Unit{ .dbgstr = cpu_dbg.dbgstr_bits.cdbgpwrupreq | cpu_dbg.dbgstr_bits.cdbgpwrupack };
    unit.write(at(cpu_dbg.regs.dbgstr), 4, 0);
    try std.testing.expectEqual(
        cpu_dbg.dbgstr_bits.cdbgpwrupreq | cpu_dbg.dbgstr_bits.cdbgpwrupack,
        unit.read(at(cpu_dbg.regs.dbgstr), 4),
    );
    unit.write(at(cpu_dbg.regs.alctrl), 4, cpu_dbg.alctrl_bits.al0 | (2 << 30) | 0x00FF_0000);
    try std.testing.expectEqual(cpu_dbg.alctrl_bits.al0 | (2 << 30), unit.read(at(cpu_dbg.regs.alctrl), 4));
    unit.write(at(cpu_dbg.regs.dbgstopcr), 4, 0x0000_0003);
    try std.testing.expectEqual(@as(u32, 0x0000_0003), unit.read(at(cpu_dbg.regs.dbgstopcr), 4));
}

test "cpu_dbg guards zero-width and out-of-window accesses without altering state or quiet" {
    var unit: cpu_dbg.Unit = .{};
    try std.testing.expect(unit.quiet());

    // Zero-width read returns 0; zero-width write to DBGAUTH0 must not set SWDBG or flip quiet.
    try std.testing.expectEqual(@as(u32, 0), unit.read(at(cpu_dbg.regs.dbgauth0), 0));
    unit.write(at(cpu_dbg.regs.dbgauth0), 0, 0);
    unit.write(at(cpu_dbg.regs.alctrl), 0, 0);
    try std.testing.expect(unit.quiet());
    try std.testing.expectEqual(@as(u32, 0), unit.lockdown_writes);
    try std.testing.expectEqual(cpu_dbg.dbgauth0_bits.all_enables, unit.dbgauth0);

    // Out-of-window and unmapped internal offsets return 0 and ignore writes.
    try std.testing.expectEqual(@as(u32, 0), unit.read(cpu_dbg.win_base - 4, 4));
    try std.testing.expectEqual(@as(u32, 0), unit.read(cpu_dbg.win_base + cpu_dbg.win_span, 4));
    try std.testing.expectEqual(@as(u32, 0), unit.read(at(0x040), 4));
    unit.write(cpu_dbg.win_base - 4, 4, 0xFFFF_FFFF);
    unit.write(at(0x040), 4, 0xFFFF_FFFF);
    try std.testing.expect(unit.quiet());
}

test "cpu_dbg block exposes read, peek, and write thunks with narrow lane merging" {
    var unit: cpu_dbg.Unit = .{};
    const blk = unit.block();
    const peek = blk.peekFn orelse return error.MissingPeek;

    // Narrow byte write to DBGSTOPCR lane 1 and halfword write to ALCTRL.
    blk.writeFn(blk.context, at(cpu_dbg.regs.dbgstopcr) + 1, 1, 0x3C);
    try std.testing.expectEqual(@as(u32, 0x0000_3C00), peek(blk.context, at(cpu_dbg.regs.dbgstopcr), 4));
    try std.testing.expectEqual(@as(u32, 0x3C), blk.readFn(blk.context, at(cpu_dbg.regs.dbgstopcr) + 1, 1));

    // Narrow byte write to DBGAUTH0 lane 0 clears low enables while preserving DEVICEEN (bit 16) + setting SWDBG.
    blk.writeFn(blk.context, at(cpu_dbg.regs.dbgauth0), 1, 0x01);
    const auth = blk.readFn(blk.context, at(cpu_dbg.regs.dbgauth0), 4);
    try std.testing.expectEqual((@as(u32, 1 << 0) | (@as(u32, 1) << 16) | cpu_dbg.dbgauth0_bits.swdbg), auth);
}

test "cpu_dbg saturates lockdown_writes near maxInt and tracks quiet across DBGSTOPCR and ALCTRL" {
    var unit: cpu_dbg.Unit = .{};
    unit.write(at(cpu_dbg.regs.dbgstopcr), 4, 1);
    try std.testing.expect(!unit.quiet());
    unit.write(at(cpu_dbg.regs.dbgstopcr), 4, 0);
    try std.testing.expect(unit.quiet());

    unit.write(at(cpu_dbg.regs.alctrl), 4, cpu_dbg.alctrl_bits.al1);
    try std.testing.expect(!unit.quiet());
    unit.write(at(cpu_dbg.regs.alctrl), 4, 0xA5);
    try std.testing.expect(unit.quiet());

    unit.lockdown_writes = std.math.maxInt(u32);
    unit.write(at(cpu_dbg.regs.dbgauth0), 4, cpu_dbg.dbgauth0_bits.all_enables);
    try std.testing.expectEqual(std.math.maxInt(u32), unit.lockdown_writes);
    try std.testing.expect(!unit.quiet());
}

test "cpu_dbg preserves RO DBGSTR across narrow and full-width writes" {
    var unit: cpu_dbg.Unit = .{ .dbgstr = 0x3000_0000 };
    unit.write(at(cpu_dbg.regs.dbgstr), 4, 0xFFFF_FFFF);
    unit.write(at(cpu_dbg.regs.dbgstr) + 3, 1, 0x00);
    try std.testing.expectEqual(@as(u32, 0x3000_0000), unit.read(at(cpu_dbg.regs.dbgstr), 4));
    try std.testing.expectEqual(@as(u32, 0x30), unit.read(at(cpu_dbg.regs.dbgstr) + 3, 1));
}
