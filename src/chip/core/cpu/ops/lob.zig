//! Armv8.1-M low-overhead loops (T1): DLS, WLS and LE.
//!
//! The encoding and the loop step live in src/chip/core/lob.zig, and this group
//! reuses both (RA8EMU-239). DLS loads LR and falls through; WLS does the
//! same or skips the body on a zero count; LE decrements LR and branches back
//! while it stays non-zero. None of the three writes flags.
//!
//! LE takes an INVSTATE UsageFault when the FP context is active and
//! FPSCR.LTPSIZE is not 4 (RA8EMU-332, the Arm ARM's LE pseudocode):
//! LTPSIZE() reads 4 whenever no FP context is active.
//!
//! Left unclaimed: SP or PC as the DLS/WLS source (UNPREDICTABLE), and the
//! tail-predicated DLSTP, WLSTP and LETP, which belong to the MVE
//! tail-predication work under RA8EMU-24 (lob.zig's decode refuses them).
const std = @import("std");

const control_bits = @import("../regs.zig").control_bits;
const Cpu = @import("../cpu.zig").Cpu;
const Instr = @import("../instr.zig").Instr;
const lob = @import("../../lob.zig");
const op = @import("../op.zig");
const tail = @import("../mve/all.zig").tail;

const chip_root = @import("../../../root.zig");

pub const encodings = struct {
    pub const sp: u4 = 13;
    pub const pc: u4 = 15;
};

pub const group: op.Group = .{ .name = "lob", .decode = decode };

/// The decoded loop instruction, or null when this group does not claim it.
pub fn fields(instr: Instr) ?lob.Instruction {
    if (instr.size != 4) return null;
    const f = lob.decode(instr.hw1, instr.hw2) orelse return null;
    if (f.kind != .le and (f.source == encodings.sp or f.source == encodings.pc)) return null;
    return f;
}

fn decode(instr: Instr) ?op.Exec {
    _ = fields(instr) orelse return null;
    return exec;
}

fn exec(cpu: *Cpu, instr: Instr) op.Error!void {
    const f = fields(instr).?;
    if (f.kind == .le and ltpsize(cpu) != tail.none) return error.InvalidState;
    const source = if (f.kind == .le) 0 else cpu.regs.get(f.source);
    const s = lob.step(f, instr.address, source, cpu.regs.lr);
    cpu.regs.pc = s.next_pc;
    if (s.lr) |value| cpu.regs.lr = value;
}

/// LTPSIZE() as LE reads it: FPSCR.LTPSIZE with an FP context active, else 4.
fn ltpsize(cpu: *const Cpu) u3 {
    if (cpu.regs.control & control_bits.fpca == 0) return tail.none;
    return cpu.fp.fpscr.ltpsize;
}

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_lob = @This();

const table = chip_root.core.cpu.ops.table;

const dls_r2 = [2]u16{ 0xF042, 0xE001 };

const le_back = [2]u16{ 0xF00F, 0xC007 };

const wls_r3 = [2]u16{ 0xF043, 0xC801 };

const flags: u32 = 0xF100_0000;

fn wide(at: u32, pair: [2]u16) chip_root.core.cpu.instr.Instr {
    return .{ .address = at, .hw1 = pair[0], .hw2 = pair[1], .size = 4 };
}

/// Runs one loop instruction at `at` the way the core does (PC already past
/// it) and checks the flags are untouched.
fn test_step(cpu: *test_Cpu, at: u32, pair: [2]u16) !void {
    const instr = wide(at, pair);
    const t_exec = test_lob.group.decode(instr) orelse return error.NotClaimed;
    cpu.regs.pc = at + 4;
    try t_exec(cpu, instr);
    try std.testing.expectEqual(flags, cpu.regs.xpsr);
}

fn fresh() test_Cpu {
    var cpu: test_Cpu = .{ .bus = undefined };
    cpu.regs.xpsr = flags;
    return cpu;
}

test "dls lr, r2 loads the counter and falls through" {
    var cpu = fresh();
    cpu.regs.low[2] = 9;
    try test_step(&cpu, 0x00, dls_r2);
    try std.testing.expectEqual(@as(u32, 9), cpu.regs.lr);
    try std.testing.expectEqual(@as(u32, 0x04), cpu.regs.pc);
    try std.testing.expectEqual(@as(u32, 9), cpu.regs.low[2]);
}

test "dls lr, r12 reads a high register" {
    var cpu = fresh();
    cpu.regs.set(12, 3);
    try test_step(&cpu, 0x1C, .{ 0xF04C, 0xE001 });
    try std.testing.expectEqual(@as(u32, 3), cpu.regs.lr);
}

test "wls on a zero count skips the body and leaves LR alone" {
    var cpu = fresh();
    cpu.regs.lr = 0x1234;
    try test_step(&cpu, 0x0C, wls_r3);
    try std.testing.expectEqual(@as(u32, 0x12), cpu.regs.pc);
    try std.testing.expectEqual(@as(u32, 0x1234), cpu.regs.lr);
}

test "wls on a non-zero count loads LR and enters the body" {
    var cpu = fresh();
    cpu.regs.low[3] = 5;
    try test_step(&cpu, 0x0C, wls_r3);
    try std.testing.expectEqual(@as(u32, 0x10), cpu.regs.pc);
    try std.testing.expectEqual(@as(u32, 5), cpu.regs.lr);
}

test "le loops back while the counter stays non-zero, then falls out" {
    var cpu = fresh();
    cpu.regs.lr = 3;
    try test_step(&cpu, 0x08, le_back);
    try std.testing.expectEqual(@as(u32, 0x00), cpu.regs.pc);
    try std.testing.expectEqual(@as(u32, 2), cpu.regs.lr);
    cpu.regs.lr = 1;
    try test_step(&cpu, 0x08, le_back);
    try std.testing.expectEqual(@as(u32, 0x0C), cpu.regs.pc);
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.lr);
    try test_step(&cpu, 0x08, le_back);
    try std.testing.expectEqual(@as(u32, 0x0C), cpu.regs.pc);
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.lr);
}

test "dls lr, rn runs the body exactly rn times" {
    var cpu = fresh();
    cpu.regs.low[2] = 4;
    try test_step(&cpu, 0x00, dls_r2);
    var bodies: u32 = 0;
    while (true) {
        bodies += 1; // the two nops
        try test_step(&cpu, 0x08, le_back);
        if (cpu.regs.pc == 0x0C) break;
        try std.testing.expectEqual(@as(u32, 0x00), cpu.regs.pc);
    }
    try std.testing.expectEqual(@as(u32, 4), bodies);
}

test "sp and pc sources, the tail-predicated forms and narrow halfwords stay unclaimed" {
    const left = [_][2]u16{
        .{ 0xF04D, 0xE001 }, // dls lr, sp
        .{ 0xF04F, 0xE001 }, // dls lr, pc
        .{ 0xF04D, 0xC801 }, // wls lr, sp
        .{ 0xF022, 0xE001 }, // dlstp.32 lr, r2
        .{ 0xF01F, 0xC00F }, // letp lr
        .{ 0xF042, 0xE002 }, // not a dls
    };
    for (left) |pair| {
        try std.testing.expect(test_lob.group.decode(wide(0, pair)) == null);
    }
    try std.testing.expect(test_lob.group.decode(.{ .address = 0, .hw1 = 0xF042, .size = 2 }) == null);
}

test "no earlier group claims dls, wls or le" {
    for ([_][2]u16{ dls_r2, le_back, wls_r3 }) |pair| {
        for (table.groups) |g| {
            if (g.decode(wide(0, pair)) == null) continue;
            try std.testing.expectEqualStrings("lob", g.name);
            break;
        } else {
            return error.NotClaimed;
        }
    }
}

test "the group has a lockstep oracle" {
    try std.testing.expect(test_lob.group.oracle);
}

const test_fpca = chip_root.core.cpu.regs.control_bits.fpca;

/// LE at 0x08 with LR = 3, after an FP context opened or not.
fn leWith(fp_active: bool, t_ltpsize: u3) test_Cpu {
    var cpu = fresh();
    if (fp_active) cpu.regs.control |= test_fpca;
    cpu.fp.fpscr.ltpsize = t_ltpsize;
    cpu.regs.lr = 3;
    return cpu;
}

test "le with an FP context active and LTPSIZE not 4 is INVSTATE, state untouched" {
    var cpu = leWith(true, 2);
    try std.testing.expectError(error.InvalidState, test_step(&cpu, 0x08, le_back));
    try std.testing.expectEqual(@as(u32, 3), cpu.regs.lr);
    try std.testing.expectEqual(@as(u32, 0x0C), cpu.regs.pc);
}

test "le loops as before when LTPSIZE is 4 or no FP context is active" {
    for ([_]test_Cpu{ leWith(true, 4), leWith(false, 2) }) |start| {
        var cpu = start;
        try test_step(&cpu, 0x08, le_back);
        try std.testing.expectEqual(@as(u32, 2), cpu.regs.lr);
        try std.testing.expectEqual(@as(u32, 0x00), cpu.regs.pc);
    }
}
