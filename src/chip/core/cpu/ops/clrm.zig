//! CLRM (T1), Armv8.1-M: zero every register in the list. hw2[12:0] name
//! R0 to R12, hw2[14] LR, and hw2[15] APSR, which clears N, Z, C, V, Q and
//! GE[3:0]. Nothing is read, so no flags but the cleared ones change.
//!
//! Left unclaimed (UNPREDICTABLE): an empty list and hw2[13] set (SP).
const std = @import("std");

const Cpu = @import("../cpu.zig").Cpu;
const Instr = @import("../instr.zig").Instr;
const op = @import("../op.zig");
const xpsr_bits = @import("../regs.zig").xpsr_bits;

const chip_root = @import("../../../root.zig");
const fixture = @import("../exception/test_ram.zig");

pub const encodings = struct {
    /// LDM with Rn = PC, the space Armv8.1-M gave to CLRM.
    pub const clrm: u16 = 0xE89F;
    pub const apsr: u16 = 1 << 15;
    pub const lr: u16 = 1 << 14;
    pub const sp: u16 = 1 << 13;
    pub const low: u16 = 0x1FFF;
    /// APSR.N, Z, C and V.
    pub const nzcv: u32 = 0xF << 28;
};

pub const group: op.Group = .{ .name = "clrm", .decode = decode };

fn decode(instr: Instr) ?op.Exec {
    if (instr.size != 4 or instr.hw1 != encodings.clrm) return null;
    if (instr.hw2 == 0 or instr.hw2 & encodings.sp != 0) return null;
    return exec;
}

fn exec(cpu: *Cpu, instr: Instr) op.Error!void {
    const list = instr.hw2;
    var n: u5 = 0;
    while (n < 13) : (n += 1) {
        if (list & (@as(u16, 1) << @intCast(n)) != 0) cpu.regs.set(@intCast(n), 0);
    }
    if (list & encodings.lr != 0) cpu.regs.set(14, 0);
    if (list & encodings.apsr != 0) {
        cpu.regs.xpsr &= ~(encodings.nzcv | xpsr_bits.q | xpsr_bits.ge);
    }
}

const test_clrm = @This();

const table = chip_root.core.cpu.ops.table;

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Instr = chip_root.core.cpu.instr.Instr;

fn wide(hw2: u16) test_Instr {
    return .{ .address = fixture.code, .hw1 = test_clrm.encodings.clrm, .hw2 = hw2, .size = 4 };
}

fn run(cpu: *test_Cpu, hw2: u16) !void {
    try test_clrm.group.decode(wide(hw2)).?(cpu, wide(hw2));
}

fn fill(cpu: *test_Cpu) void {
    var n: u4 = 0;
    while (n < 13) : (n += 1) {
        cpu.regs.set(n, 0x1111_0000 + @as(u32, n));
    }
    cpu.regs.set(14, 0xFFFF_FFF9);
}

test "clrm {r0} clears only r0" {
    var ram: fixture.Ram = .{};
    var cpu = try fixture.boot(&ram);
    fill(&cpu);
    const sp = cpu.regs.get(13);
    try run(&cpu, 0x0001);
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.get(0));
    try std.testing.expectEqual(@as(u32, 0x1111_0001), cpu.regs.get(1));
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFF9), cpu.regs.get(14));
    try std.testing.expectEqual(sp, cpu.regs.get(13));
}

test "clrm {r2, ip, lr} clears the high registers and LR, not APSR" {
    var ram: fixture.Ram = .{};
    var cpu = try fixture.boot(&ram);
    fill(&cpu);
    cpu.regs.xpsr |= 0xF800_0000;
    try run(&cpu, 0x5004);
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.get(2));
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.get(12));
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.get(14));
    try std.testing.expectEqual(@as(u32, 0x1111_000B), cpu.regs.get(11));
    try std.testing.expectEqual(@as(u32, 0xF800_0000), cpu.regs.xpsr & 0xF800_0000);
}

test "clrm {r0, r1, apsr} clears NZCVQ and GE, keeps T and IPSR" {
    var ram: fixture.Ram = .{};
    var cpu = try fixture.boot(&ram);
    fill(&cpu);
    const thumb: u32 = 1 << 24;
    cpu.regs.xpsr = 0xF80F_0000 | thumb | 0x0F;
    try run(&cpu, 0x8003);
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.get(0));
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.get(1));
    try std.testing.expectEqual(@as(u32, 0x1111_0002), cpu.regs.get(2));
    try std.testing.expectEqual(thumb | 0x0F, cpu.regs.xpsr);
}

test "clrm with every register and APSR leaves only SP and PC" {
    var ram: fixture.Ram = .{};
    var cpu = try fixture.boot(&ram);
    fill(&cpu);
    const sp = cpu.regs.get(13);
    cpu.regs.xpsr |= 0xF80F_0000;
    try run(&cpu, 0xDFFF);
    var n: u4 = 0;
    while (n < 13) : (n += 1) {
        try std.testing.expectEqual(@as(u32, 0), cpu.regs.get(n));
    }
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.get(14));
    try std.testing.expectEqual(sp, cpu.regs.get(13));
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.xpsr & 0xF80F_0000);
}

test "the table routes E89F to clrm and refuses the UNPREDICTABLE lists" {
    var claimed: usize = 0;
    for (table.groups) |g| {
        if (g.decode(wide(0x8003)) == null) continue;
        claimed += 1;
        try std.testing.expectEqualStrings("clrm", g.name);
    }
    try std.testing.expectEqual(@as(usize, 1), claimed);
    try std.testing.expect(test_clrm.group.decode(wide(0x0000)) == null); // empty
    try std.testing.expect(test_clrm.group.decode(wide(0x2001)) == null); // SP
    const ldm: test_Instr = .{ .address = fixture.code, .hw1 = 0xE891, .hw2 = 0x0003, .size = 4 };
    try std.testing.expect(test_clrm.group.decode(ldm) == null);
}
