//! Load-acquire and store-release without the monitor (RA8EMU-131): LDA,
//! LDAB, LDAH, STL, STLB and STLH (T1, hw1 = 1110 1000 110 L Rn, hw2 = Rt
//! 1111 10 sz 1111). The address is Rn with no offset.
//!
//! Acquire and release order this access against other observers. One core
//! stepping in program order already gives that, so the ordering is a no-op
//! here. Every form is MemA: an unaligned one is a UsageFault.UNALIGNED.
//! The exclusive forms (LDAEX, STLEX and their narrow variants) share the
//! monitor and live in exclusive.zig.
//!
//! Left unclaimed: SP or PC as Rt, and PC as Rn.
const std = @import("std");

const alignment = @import("../alignment.zig");
const Cpu = @import("../cpu.zig").Cpu;
const Instr = @import("../instr.zig").Instr;
const op = @import("../op.zig");

const chip_root = @import("../../../root.zig");
const fixture = @import("../exception/test_ram.zig");

pub const encodings = struct {
    pub const rn_mask: u16 = 0xFFF0;
    pub const load: u16 = 0xE8D0;
    pub const store: u16 = 0xE8C0;
    /// hw2 with Rt and sz ([5:4]) masked out: 1111 10 sz 1111.
    pub const hw2_mask: u16 = 0x0FCF;
    pub const hw2_match: u16 = 0x0F8F;
};

pub const group: op.Group = .{ .name = "acq_rel", .decode = decode };

pub const Access = struct {
    load: bool,
    /// Bytes moved: 1, 2 or 4.
    size: u3,
    rt: u4,
    rn: u4,
};

pub fn access(instr: Instr) ?Access {
    const e = encodings;
    if (instr.size != 4) return null;
    const kind = instr.hw1 & e.rn_mask;
    if (kind != e.load and kind != e.store) return null;
    if (instr.hw2 & e.hw2_mask != e.hw2_match) return null;
    const size: u3 = switch ((instr.hw2 >> 4) & 0x3) {
        0 => 1,
        1 => 2,
        2 => 4,
        else => return null,
    };
    const rn: u4 = @intCast(instr.hw1 & 0xF);
    const rt: u4 = @intCast(instr.hw2 >> 12);
    if (rn == 15 or rt == 13 or rt == 15) return null;
    return .{ .load = kind == e.load, .size = size, .rt = rt, .rn = rn };
}

fn decode(instr: Instr) ?op.Exec {
    const a = access(instr) orelse return null;
    return if (a.load) loadAcquire else storeRelease;
}

fn loadAcquire(cpu: *Cpu, instr: Instr) op.Error!void {
    const a = access(instr).?;
    const address = cpu.regs.get(a.rn);
    try alignment.memA(address, a.size);
    var bytes: [4]u8 = .{ 0, 0, 0, 0 };
    try cpu.bus.read(address, bytes[0..a.size]);
    cpu.regs.set(a.rt, std.mem.readInt(u32, &bytes, .little));
}

fn storeRelease(cpu: *Cpu, instr: Instr) op.Error!void {
    const a = access(instr).?;
    const address = cpu.regs.get(a.rn);
    try alignment.memA(address, a.size);
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, cpu.regs.get(a.rt), .little);
    try cpu.bus.write(address, bytes[0..a.size]);
}

const ar = @This();

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Instr = chip_root.core.cpu.instr.Instr;

const data: u32 = fixture.base + 0x200;

fn wide(hw1: u16, hw2: u16) test_Instr {
    return .{ .address = fixture.code, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

fn run(cpu: *test_Cpu, hw1: u16, hw2: u16) !void {
    const instr = wide(hw1, hw2);
    try ar.group.decode(instr).?(cpu, instr);
}

test "lda, ldab and ldah load from Rn zero-extended" {
    var ram: fixture.Ram = .{};
    ram.putWord(data, 0x8899_AABB);
    var cpu = try fixture.boot(&ram);
    cpu.regs.low[0] = data;
    try run(&cpu, 0xE8D0, 0x1FAF); // lda r1, [r0]
    try std.testing.expectEqual(@as(u32, 0x8899_AABB), cpu.regs.low[1]);
    try run(&cpu, 0xE8D0, 0x2F9F); // ldah r2, [r0]
    try std.testing.expectEqual(@as(u32, 0xAABB), cpu.regs.low[2]);
    try run(&cpu, 0xE8D0, 0x3F8F); // ldab r3, [r0]
    try std.testing.expectEqual(@as(u32, 0xBB), cpu.regs.low[3]);
}

test "stl, stlb and stlh store their width and leave the monitor alone" {
    var ram: fixture.Ram = .{};
    ram.putWord(data, 0xFFFF_FFFF);
    var cpu = try fixture.boot(&ram);
    cpu.regs.low[0] = data;
    cpu.regs.low[1] = 0x1234_5678;
    cpu.exclusive = data + 8;
    try run(&cpu, 0xE8C0, 0x1F8F); // stlb r1, [r0]
    try std.testing.expectEqual(@as(u32, 0xFFFF_FF78), try cpu.bus.readWord(data));
    try run(&cpu, 0xE8C0, 0x1F9F); // stlh r1, [r0]
    try std.testing.expectEqual(@as(u32, 0xFFFF_5678), try cpu.bus.readWord(data));
    try run(&cpu, 0xE8C0, 0x1FAF); // stl r1, [r0]
    try std.testing.expectEqual(@as(u32, 0x1234_5678), try cpu.bus.readWord(data));
    try std.testing.expectEqual(@as(?u32, data + 8), cpu.exclusive);
}

test "an unaligned lda, ldah or stl is a MemA fault" {
    var ram: fixture.Ram = .{};
    var cpu = try fixture.boot(&ram);
    cpu.regs.low[0] = data + 1;
    try std.testing.expectError(error.Unaligned, run(&cpu, 0xE8D0, 0x1FAF));
    try std.testing.expectError(error.Unaligned, run(&cpu, 0xE8D0, 0x1F9F));
    try std.testing.expectError(error.Unaligned, run(&cpu, 0xE8C0, 0x1FAF));
    try run(&cpu, 0xE8D0, 0x1F8F); // ldab at any address
}

test "SP or PC as Rt, PC as Rn, sz 11 and the other op3 values stay unclaimed" {
    const cases = [_][2]u16{
        .{ 0xE8D0, 0xDFAF }, // rt = sp
        .{ 0xE8D0, 0xFFAF }, // rt = pc
        .{ 0xE8DF, 0x1FAF }, // rn = pc
        .{ 0xE8D0, 0x1FBF }, // sz 11
        .{ 0xE8D0, 0x1FEF }, // ldaex, exclusive.zig's
        .{ 0xE8D0, 0x1F4F }, // ldrexb, exclusive.zig's
        .{ 0xE8D0, 0xF001 }, // tbb
        .{ 0xE8D0, 0x1FA0 }, // low nibble not 1111
    };
    for (cases) |c| {
        try std.testing.expect(ar.access(wide(c[0], c[1])) == null);
    }
}
