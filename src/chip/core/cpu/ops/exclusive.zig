//! The exclusive accesses and the local monitor: LDREX, LDREXB, LDREXH (T1),
//! STREX, STREXB, STREXH (T1), CLREX, and the acquire/release exclusives
//! LDAEX, LDAEXB, LDAEXH, STLEX, STLEXB and STLEXH (RA8EMU-131). The
//! acquire/release ordering is a no-op on one core, so those behave as their
//! plain forms with no offset.
//!
//! The monitor is one tagged address in `Cpu.exclusive`. A load-exclusive
//! sets it, CLREX and exception entry or return clear it, and a
//! store-exclusive writes only when it is set to the store's address, puts 0
//! (stored) or 1 (not stored) in Rd, and clears it either way.
//!
//! Left unclaimed: SP or PC as Rt or Rd, PC as Rn, and a store whose Rd
//! repeats Rt or Rn. Every form is MemA: an unaligned one stops (RA8EMU-85).
const std = @import("std");

const alignment = @import("../alignment.zig");
const Cpu = @import("../cpu.zig").Cpu;
const Instr = @import("../instr.zig").Instr;
const op = @import("../op.zig");

const chip_root = @import("../../../root.zig");
const fixture = @import("../exception/test_ram.zig");

pub const encodings = struct {
    pub const rn_mask: u16 = 0xFFF0;
    pub const ldrex: u16 = 0xE850;
    pub const strex: u16 = 0xE840;
    /// LDREXB/H, LDAEX/B/H and STREXB/H, STLEX/B/H, picked by hw2[7:4].
    pub const ldrex_narrow: u16 = 0xE8D0;
    pub const strex_narrow: u16 = 0xE8C0;
    pub const clrex_hw1: u16 = 0xF3BF;
    pub const clrex_hw2: u16 = 0x8F2F;
};

pub const group: op.Group = .{ .name = "exclusive", .decode = decode };

pub const Access = struct {
    load: bool,
    size: u3,
    rt: u4,
    rn: u4,
    /// Status register for a store; unused for a load.
    rd: u4 = 0,
    offset: u32 = 0,
};

fn bad(r: u4) bool {
    return r == 13 or r == 15;
}

/// op3 = hw2[7:4]: 0x4/0x5 are LDREXB/H and STREXB/H; 0xC/0xD/0xE are the
/// acquire/release byte, halfword and word forms.
fn narrowSize(op3: u16) ?u3 {
    return switch (op3) {
        0x4, 0xC => 1,
        0x5, 0xD => 2,
        0xE => 4,
        else => null,
    };
}

pub fn access(instr: Instr) ?Access {
    if (instr.size != 4) return null;
    const rn: u4 = @intCast(instr.hw1 & 0xF);
    const rt: u4 = @intCast(instr.hw2 >> 12);
    const nibble: u4 = @intCast((instr.hw2 >> 8) & 0xF);
    const a: Access = switch (instr.hw1 & encodings.rn_mask) {
        encodings.ldrex => if (nibble != 0xF) return null else .{
            .load = true,
            .size = 4,
            .rt = rt,
            .rn = rn,
            .offset = @as(u32, instr.hw2 & 0xFF) << 2,
        },
        encodings.strex => .{
            .load = false,
            .size = 4,
            .rt = rt,
            .rn = rn,
            .rd = nibble,
            .offset = @as(u32, instr.hw2 & 0xFF) << 2,
        },
        encodings.ldrex_narrow => blk: {
            if (nibble != 0xF or instr.hw2 & 0xF != 0xF) return null;
            break :blk .{
                .load = true,
                .size = narrowSize((instr.hw2 >> 4) & 0xF) orelse return null,
                .rt = rt,
                .rn = rn,
            };
        },
        encodings.strex_narrow => blk: {
            if (nibble != 0xF) return null;
            break :blk .{
                .load = false,
                .size = narrowSize((instr.hw2 >> 4) & 0xF) orelse return null,
                .rt = rt,
                .rn = rn,
                .rd = @intCast(instr.hw2 & 0xF),
            };
        },
        else => return null,
    };
    if (rn == 15 or bad(a.rt)) return null;
    if (!a.load and (bad(a.rd) or a.rd == a.rt or a.rd == a.rn)) return null;
    return a;
}

fn decode(instr: Instr) ?op.Exec {
    if (instr.size == 4 and instr.hw1 == encodings.clrex_hw1 and instr.hw2 == encodings.clrex_hw2) return clrex;
    const a = access(instr) orelse return null;
    return if (a.load) load else store;
}

fn clrex(cpu: *Cpu, _: Instr) op.Error!void {
    cpu.exclusive = null;
}

fn load(cpu: *Cpu, instr: Instr) op.Error!void {
    const a = access(instr).?;
    const address = cpu.regs.get(a.rn) +% a.offset;
    try alignment.memA(address, a.size);
    var bytes: [4]u8 = .{ 0, 0, 0, 0 };
    try cpu.bus.read(address, bytes[0..a.size]);
    cpu.regs.set(a.rt, std.mem.readInt(u32, &bytes, .little));
    cpu.exclusive = address;
}

fn store(cpu: *Cpu, instr: Instr) op.Error!void {
    const a = access(instr).?;
    const address = cpu.regs.get(a.rn) +% a.offset;
    try alignment.memA(address, a.size);
    const held = cpu.exclusive == address;
    cpu.exclusive = null;
    if (held) {
        var bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &bytes, cpu.regs.get(a.rt), .little);
        try cpu.bus.write(address, bytes[0..a.size]);
    }
    cpu.regs.set(a.rd, if (held) 0 else 1);
}

const ex = @This();

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Instr = chip_root.core.cpu.instr.Instr;

const data: u32 = fixture.base + 0x200;

fn wide(hw1: u16, hw2: u16) test_Instr {
    return .{ .address = fixture.code, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

fn run(cpu: *test_Cpu, hw1: u16, hw2: u16) !void {
    const instr = wide(hw1, hw2);
    try ex.group.decode(instr).?(cpu, instr);
}

test "ldrex then strex to the same address stores and reports 0" {
    var ram: fixture.Ram = .{};
    ram.putWord(data + 4, 0x1111_2222);
    var cpu = try fixture.boot(&ram);
    cpu.regs.low[0] = data;
    try run(&cpu, 0xE850, 0x1F01); // ldrex r1, [r0, #4]
    try std.testing.expectEqual(@as(u32, 0x1111_2222), cpu.regs.low[1]);
    try std.testing.expectEqual(@as(?u32, data + 4), cpu.exclusive);
    cpu.regs.low[3] = 0xAAAA_BBBB;
    try run(&cpu, 0xE840, 0x3201); // strex r2, r3, [r0, #4]
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.low[2]);
    try std.testing.expectEqual(@as(u32, 0xAAAA_BBBB), try cpu.bus.readWord(data + 4));
    try std.testing.expectEqual(@as(?u32, null), cpu.exclusive);
}

test "strex without the monitor, or after clrex, stores nothing and reports 1" {
    var ram: fixture.Ram = .{};
    ram.putWord(data, 0x5555_5555);
    var cpu = try fixture.boot(&ram);
    cpu.regs.low[0] = data;
    cpu.regs.low[3] = 0x77;
    try run(&cpu, 0xE840, 0x3200); // strex r2, r3, [r0]
    try std.testing.expectEqual(@as(u32, 1), cpu.regs.low[2]);
    try run(&cpu, 0xE850, 0x1F00); // ldrex r1, [r0]
    try run(&cpu, 0xF3BF, 0x8F2F); // clrex
    try run(&cpu, 0xE840, 0x3200);
    try std.testing.expectEqual(@as(u32, 1), cpu.regs.low[2]);
    try std.testing.expectEqual(@as(u32, 0x5555_5555), try cpu.bus.readWord(data));
}

test "strex to another address fails" {
    var ram: fixture.Ram = .{};
    var cpu = try fixture.boot(&ram);
    cpu.regs.low[0] = data;
    try run(&cpu, 0xE850, 0x1F00); // ldrex r1, [r0]
    try run(&cpu, 0xE840, 0x3201); // strex r2, r3, [r0, #4]
    try std.testing.expectEqual(@as(u32, 1), cpu.regs.low[2]);
}

test "byte and halfword forms load zero-extended and store their width" {
    var ram: fixture.Ram = .{};
    ram.putWord(data, 0xFFFF_FFFF);
    var cpu = try fixture.boot(&ram);
    cpu.regs.low[0] = data;
    try run(&cpu, 0xE8D0, 0x1F5F); // ldrexh r1, [r0]
    try std.testing.expectEqual(@as(u32, 0xFFFF), cpu.regs.low[1]);
    cpu.regs.low[3] = 0x1234_5678;
    try run(&cpu, 0xE8C0, 0x3F52); // strexh r2, r3, [r0]
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.low[2]);
    try run(&cpu, 0xE8D0, 0x1F4F); // ldrexb r1, [r0]
    try std.testing.expectEqual(@as(u32, 0x78), cpu.regs.low[1]);
    try std.testing.expectEqual(@as(u32, 0xFFFF_5678), try cpu.bus.readWord(data));
}

test "ldaex then stlex, in word, halfword and byte, use the monitor with no offset" {
    var ram: fixture.Ram = .{};
    ram.putWord(data, 0xFFFF_FFFF);
    var cpu = try fixture.boot(&ram);
    cpu.regs.low[0] = data;
    cpu.regs.low[3] = 0x1234_5678;
    try run(&cpu, 0xE8D0, 0x1FEF); // ldaex r1, [r0]
    try std.testing.expectEqual(@as(?u32, data), cpu.exclusive);
    try run(&cpu, 0xE8C0, 0x3FE2); // stlex r2, r3, [r0]
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.low[2]);
    try std.testing.expectEqual(@as(u32, 0x1234_5678), try cpu.bus.readWord(data));
    try run(&cpu, 0xE8D0, 0x1FDF); // ldaexh r1, [r0]
    try std.testing.expectEqual(@as(u32, 0x5678), cpu.regs.low[1]);
    cpu.regs.low[3] = 0xAB;
    try run(&cpu, 0xE8C0, 0x3FC2); // stlexb r2, r3, [r0]: monitor tagged by ldaexh
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.low[2]);
    try std.testing.expectEqual(@as(u32, 0x1234_56AB), try cpu.bus.readWord(data));
    try run(&cpu, 0xE8C0, 0x3FD2); // stlexh with the monitor clear
    try std.testing.expectEqual(@as(u32, 1), cpu.regs.low[2]);
}

test "exception entry clears the monitor" {
    var ram: fixture.Ram = .{};
    var cpu = try fixture.boot(&ram);
    cpu.exclusive = data;
    _ = try chip_root.core.cpu.exception.entry.take(&cpu, 11, fixture.code);
    try std.testing.expectEqual(@as(?u32, null), cpu.exclusive);
}

test "unpredictable registers and TBB stay unclaimed" {
    try std.testing.expect(ex.access(wide(0xE85F, 0x1F00)) == null); // rn = pc
    try std.testing.expect(ex.access(wide(0xE850, 0xDF00)) == null); // rt = sp
    try std.testing.expect(ex.access(wide(0xE840, 0x3300)) == null); // rd = rt
    try std.testing.expect(ex.access(wide(0xE840, 0x3000)) == null); // rd = rn
    try std.testing.expect(ex.access(wide(0xE8D0, 0xF000)) == null); // tbb
    try std.testing.expect(ex.access(wide(0xE8D0, 0x1F6F)) == null); // op3 0110
    try std.testing.expect(ex.access(wide(0xE8D0, 0x1FAF)) == null); // lda, acq_rel.zig's
    try std.testing.expect(ex.access(wide(0xE8C0, 0x3FE3)) == null); // stlex rd = rt
    try std.testing.expect(ex.group.decode(wide(0xF3BF, 0x8F4F)) == null); // dsb, not clrex
}
