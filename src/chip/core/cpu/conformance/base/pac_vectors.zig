//! Conformance vectors for the decode group `pac` (RA8EMU-278): PAC,
//! PACBTI, AUT, PACG, AUTG and BXAUT (Armv8.1-M PACBTI). Expected values
//! are worked from the Arm ARM (DDI0553): the PAC is the low word of QARMA5
//! over the zero-extended pointer and modifier, keyed by PAC_KEY_P when the
//! core is privileged and PAC_KEY_U when not; CONTROL.PAC_EN (privileged)
//! or CONTROL.UPAC_EN (unprivileged) turns signing on, and with it off a
//! sign leaves its destination alone and an authentication passes. PAC and
//! PACBTI sign LR with SP into R12, PACBTI also clearing EPSR.B; AUT checks
//! R12 against LR and SP; PACG and AUTG take Rn and Rm; BXAUT checks Ra
//! against Rn and Rm, then branches to Rn with interworking. A failed check
//! is an INVSTATE UsageFault with nothing changed. The PAC words below
//! come from src/chip/core/cpu/qarma.zig, which matches the published QARMA5
//! 64-bit known-answer vector (tests/chip/core/cpu/qarma_test.zig). SP or PC
//! where the Arm ARM refuses them, other hint numbers and the 16-bit
//! space are left unclaimed.
const std = @import("std");

const vector = @import("../vector.zig");

const chip_root = @import("../../../../root.zig");
const fixture = @import("../../exception/test_ram.zig");

const key_p: [4]u32 = .{ 0x0123_4567, 0x89AB_CDEF, 0xFEDC_BA98, 0x7654_3210 };
const key_u: [4]u32 = .{ 0x1111_1111, 0x2222_2222, 0x3333_3333, 0x4444_4444 };
const lr_in: u32 = 0x2000_0181;
const sp_in: u32 = 0x2000_0300;
pub const r0_in: u32 = 0xDEAD_0000;
const r1_in: u32 = 0x1234_5678;
const r2_in: u32 = 0x9ABC_DEF0;
const r3_in: u32 = 0x2000_0241;
pub const r12_in: u32 = 0xDEAD_BEEF;
const pc_in: u32 = 0x2000_0100;
/// CONTROL.PAC_EN and UPAC_EN, and nPRIV.
const both: u32 = 0xC0;
const unpriv_on: u32 = 0x81;
const unpriv_off: u32 = 0x41;

/// QARMA5 PACs: LR with SP under each key, R1 with R2 under each key, and
/// R3 with R2 under the privileged key.
const p_lr: u32 = 0x0E77_9E89;
const u_lr: u32 = 0xC59B_C99A;
const p_g: u32 = 0x50F3_3213;
const u_g: u32 = 0xB15F_03E8;
const p_b: u32 = 0x87BE_8711;

const In = struct {
    hw1: u16,
    hw2: u16,
    size: u8 = 4,
    control: u32 = both,
    r0: u32 = r0_in,
    r12: u32 = r12_in,
};

/// How the instruction ended.
const Fault = enum { none, invalid_state, other };

/// Whether the group claims the encoding, how it ended, R0, R12, PC, the
/// Thumb bit and EPSR.B after (B is set before every run).
const Out = struct {
    claimed: bool = true,
    fault: Fault = .none,
    r0: u32 = r0_in,
    r12: u32 = r12_in,
    pc: u32 = pc_in,
    thumb: bool = true,
    bti: bool = true,
};

const V = vector.Vector(In, Out);
const group = "pac";
const none: Out = .{ .claimed = false, .r0 = 0, .r12 = 0, .pc = 0, .thumb = false, .bti = false };

fn vec(name: []const u8, input: In, expect: Out) V {
    return .{ .encoding = group, .name = name, .input = input, .expect = expect };
}

fn bad(name: []const u8, hw1: u16, hw2: u16) V {
    return vec(name, .{ .hw1 = hw1, .hw2 = hw2 }, none);
}

const hint: u16 = 0xF3AF;
const failed: Fault = .invalid_state;

const all = lr_forms ++ general ++ unclaimed;

const lr_forms = [_]V{
    vec("pac signs lr with sp under the privileged key", .{ .hw1 = hint, .hw2 = 0x801D }, .{ .r12 = p_lr }),
    vec("pac with signing off leaves r12", .{ .hw1 = hint, .hw2 = 0x801D, .control = 0 }, .{}),
    vec(
        "pac unprivileged uses the unprivileged key",
        .{ .hw1 = hint, .hw2 = 0x801D, .control = unpriv_on },
        .{ .r12 = u_lr },
    ),
    vec("pac unprivileged with only pac_en leaves r12", .{ .hw1 = hint, .hw2 = 0x801D, .control = unpriv_off }, .{}),
    vec("pac privileged with only upac_en leaves r12", .{ .hw1 = hint, .hw2 = 0x801D, .control = 0x80 }, .{}),
    vec("pacbti signs and clears epsr.b", .{ .hw1 = hint, .hw2 = 0x800D }, .{ .r12 = p_lr, .bti = false }),
    vec(
        "pacbti with signing off still clears epsr.b",
        .{ .hw1 = hint, .hw2 = 0x800D, .control = 0 },
        .{ .bti = false },
    ),
    vec("aut passes with the right code", .{ .hw1 = hint, .hw2 = 0x802D, .r12 = p_lr }, .{ .r12 = p_lr }),
    vec("aut with a wrong code faults", .{ .hw1 = hint, .hw2 = 0x802D }, .{ .fault = failed }),
    vec(
        "aut unprivileged passes with the unprivileged code",
        .{ .hw1 = hint, .hw2 = 0x802D, .control = unpriv_on, .r12 = u_lr },
        .{ .r12 = u_lr },
    ),
    vec(
        "aut unprivileged refuses the privileged code",
        .{ .hw1 = hint, .hw2 = 0x802D, .control = unpriv_on, .r12 = p_lr },
        .{ .fault = failed, .r12 = p_lr },
    ),
    vec("aut with signing off passes any code", .{ .hw1 = hint, .hw2 = 0x802D, .control = 0 }, .{}),
};

const general = [_]V{
    vec("pacg r0, r1, r2", .{ .hw1 = 0xFB61, .hw2 = 0xF002 }, .{ .r0 = p_g }),
    vec("pacg r0, r1, r2 unprivileged", .{ .hw1 = 0xFB61, .hw2 = 0xF002, .control = unpriv_on }, .{ .r0 = u_g }),
    vec("pacg with signing off leaves r0", .{ .hw1 = 0xFB61, .hw2 = 0xF002, .control = 0 }, .{}),
    vec("pacg r12, r1, r2", .{ .hw1 = 0xFB61, .hw2 = 0xFC02 }, .{ .r12 = p_g }),
    vec("autg r0, r1, r2 passes with the right code", .{ .hw1 = 0xFB51, .hw2 = 0x0F02, .r0 = p_g }, .{ .r0 = p_g }),
    vec("autg with a wrong code faults", .{ .hw1 = 0xFB51, .hw2 = 0x0F02 }, .{ .fault = failed }),
    vec("autg with signing off passes any code", .{ .hw1 = 0xFB51, .hw2 = 0x0F02, .control = 0 }, .{}),
    vec(
        "bxaut r0, r3, r2 branches with interworking",
        .{ .hw1 = 0xFB53, .hw2 = 0x0F12, .r0 = p_b },
        .{ .r0 = p_b, .pc = 0x2000_0240 },
    ),
    vec("bxaut with a wrong code faults and stays", .{ .hw1 = 0xFB53, .hw2 = 0x0F12 }, .{ .fault = failed }),
    vec(
        "bxaut with signing off still branches",
        .{ .hw1 = 0xFB53, .hw2 = 0x0F12, .control = 0 },
        .{ .pc = 0x2000_0240 },
    ),
    vec(
        "bxaut ip, lr, sp returns",
        .{ .hw1 = 0xFB5E, .hw2 = 0xCF1D, .r12 = p_lr },
        .{ .r12 = p_lr, .pc = 0x2000_0180 },
    ),
};

const unclaimed = [_]V{
    bad("hint 0x4D is unclaimed", hint, 0x804D),
    bad("hint 0x3D is unclaimed", hint, 0x803D),
    bad("nop is not pac", hint, 0x8000),
    bad("pacg into sp is unclaimed", 0xFB61, 0xFD02),
    bad("pacg into pc is unclaimed", 0xFB61, 0xFF02),
    bad("pacg rn = pc is unclaimed", 0xFB6F, 0xF002),
    bad("pacg rm = pc is unclaimed", 0xFB61, 0xF00F),
    bad("pacg hw2[7:4] not zero is unclaimed", 0xFB61, 0xF012),
    bad("autg form 0x0F20 is unclaimed", 0xFB51, 0x0F22),
    bad("autg ra = sp is unclaimed", 0xFB51, 0xDF02),
    bad("autg ra = pc is unclaimed", 0xFB51, 0xFF02),
    bad("autg rn = pc is unclaimed", 0xFB5F, 0x0F02),
    bad("autg rm = pc is unclaimed", 0xFB51, 0x0F0F),
    bad("bxaut rn = sp is unclaimed", 0xFB5D, 0x0F12),
    vec("the 16-bit space is unclaimed", .{ .hw1 = hint, .hw2 = 0x801D, .size = 2 }, none),
};

pub const covered = vector.encodingsOf(In, Out, &all);

const test_vector = chip_root.core.cpu.conformance.vector;

const vectors = @This();

const cpu_ns = chip_root.core.cpu;

const Cpu = cpu_ns.cpu.Cpu;

const xpsr_bits = cpu_ns.regs.xpsr_bits;

const test_bti: u32 = 1 << 21;

fn observe(cpu: *const Cpu, ended: vectors.Fault) vectors.Out {
    return .{
        .fault = ended,
        .r0 = cpu.regs.get(0),
        .r12 = cpu.regs.get(12),
        .pc = cpu.regs.pc,
        .thumb = cpu.regs.xpsr & xpsr_bits.thumb != 0,
        .bti = cpu.regs.xpsr & test_bti != 0,
    };
}

fn setUp(cpu: *Cpu, in: vectors.In) void {
    cpu.regs.pac_key_p = vectors.key_p;
    cpu.regs.pac_key_u = vectors.key_u;
    cpu.regs.setSp(vectors.sp_in);
    cpu.regs.control = in.control;
    cpu.regs.set(0, in.r0);
    cpu.regs.set(1, vectors.r1_in);
    cpu.regs.set(2, vectors.r2_in);
    cpu.regs.set(3, vectors.r3_in);
    cpu.regs.set(12, in.r12);
    cpu.regs.set(14, vectors.lr_in);
    cpu.regs.pc = vectors.pc_in;
}

fn run(in: vectors.In) vectors.Out {
    var ram: fixture.Ram = .{};
    var cpu: Cpu = .{ .bus = ram.view(), .regs = .{ .xpsr = xpsr_bits.thumb | test_bti } };
    setUp(&cpu, in);
    const instr: cpu_ns.instr.Instr = .{
        .address = vectors.pc_in,
        .hw1 = in.hw1,
        .hw2 = in.hw2,
        .size = @intCast(in.size),
    };
    const exec = cpu_ns.ops.pac.group.decode(instr) orelse return vectors.none;
    exec(&cpu, instr) catch |err| return observe(&cpu, if (err == error.InvalidState) .invalid_state else .other);
    return observe(&cpu, .none);
}

test "pac matches the Arm ARM" {
    try test_vector.expectAll(vectors.In, vectors.Out, run, &vectors.all);
}

test "every vector is counted in covered and names the group" {
    try std.testing.expectEqual(vectors.all.len, vectors.covered.len);
    for (vectors.covered) |name| {
        try std.testing.expectEqualStrings("pac", name);
    }
}
