//! Conformance vectors for the decode group `sg` (RA8EMU-278): SG (T1),
//! the Secure Gateway, 0xE97F 0xE97F. Expected values are worked from the
//! Armv8-M SG pseudocode in the Arm ARM (DDI0553): in Secure state SG is a
//! NOP wherever it was fetched; in Non-secure state, fetched from
//! Non-secure memory it is a NOP, fetched from Non-secure callable memory it
//! makes the core Secure (the banked SP comes back) and clears LR bit 0, and
//! fetched from Secure memory it is a SecureFault INVEP with nothing
//! changed. With no attribution source every address is Secure. Any other
//! halfword pair and the 16-bit space are left unclaimed.
//!
//! These vectors cover the instruction alone; the fetch-time checks
//! (INVEP for a non-SG fetch from callable memory, INVTRAN for a Secure
//! fetch from Non-secure memory) sit in Cpu.step and its own tests.
const std = @import("std");

const vector = @import("../vector.zig");

const chip_root = @import("../../../../root.zig");
const fixture = @import("../../exception/test_ram.zig");

/// The Secure and Non-secure stack pointers, and LR before every run.
const s_sp: u32 = 0x2000_0300;
const ns_sp: u32 = 0x2000_0280;
pub const lr_in: u32 = 0x2000_0181;

/// Which state the attribution source answers for the fetch address, or
/// no source at all.
pub const Attr = enum { none, secure, non_secure, callable };

const In = struct {
    hw1: u16 = 0xE97F,
    hw2: u16 = 0xE97F,
    size: u8 = 4,
    /// The core starts in Non-secure state.
    ns: bool = false,
    attr: Attr = .none,
    lr: u32 = lr_in,
};

/// How the instruction ended.
const Fault = enum { none, invalid_entry, other };

/// Whether the group claims the encoding, how it ended, whether the core
/// is Secure after, and LR and SP after.
const Out = struct {
    claimed: bool = true,
    fault: Fault = .none,
    secure: bool = true,
    lr: u32 = lr_in,
    sp: u32 = s_sp,
};

const V = vector.Vector(In, Out);
const group = "sg";
const none: Out = .{ .claimed = false, .secure = false, .lr = 0, .sp = 0 };

fn vec(name: []const u8, input: In, expect: Out) V {
    return .{ .encoding = group, .name = name, .input = input, .expect = expect };
}

fn bad(name: []const u8, hw1: u16, hw2: u16) V {
    return vec(name, .{ .hw1 = hw1, .hw2 = hw2 }, none);
}

/// A Non-secure core that SG leaves as it was.
const ns_kept: Out = .{ .secure = false, .sp = ns_sp };

const all = secure ++ non_secure ++ unclaimed;

const secure = [_]V{
    vec("sg in secure state with no attribution is a nop", .{}, .{}),
    vec("sg in secure state from secure memory is a nop", .{ .attr = .secure }, .{}),
    vec("sg in secure state from callable memory is a nop", .{ .attr = .callable }, .{}),
    vec("sg in secure state from non-secure memory is a nop", .{ .attr = .non_secure }, .{}),
    vec("sg in secure state keeps an even lr", .{ .attr = .callable, .lr = 0x2000_0180 }, .{ .lr = 0x2000_0180 }),
};

const non_secure = [_]V{
    vec("sg from callable memory enters secure state", .{ .ns = true, .attr = .callable }, .{ .lr = 0x2000_0180 }),
    vec(
        "sg from callable memory keeps an even lr even",
        .{ .ns = true, .attr = .callable, .lr = 0x2000_0180 },
        .{ .lr = 0x2000_0180 },
    ),
    vec(
        "sg from callable memory clears only lr bit 0",
        .{ .ns = true, .attr = .callable, .lr = 0xFFFF_FFFF },
        .{ .lr = 0xFFFF_FFFE },
    ),
    vec("sg from non-secure memory is a nop", .{ .ns = true, .attr = .non_secure }, ns_kept),
    vec(
        "sg from secure memory faults invep",
        .{ .ns = true, .attr = .secure },
        .{ .fault = .invalid_entry, .secure = false, .sp = ns_sp },
    ),
    vec(
        "sg with no attribution faults invep",
        .{ .ns = true },
        .{ .fault = .invalid_entry, .secure = false, .sp = ns_sp },
    ),
};

const unclaimed = [_]V{
    bad("hw2 0xE97E is unclaimed", 0xE97F, 0xE97E),
    bad("hw1 0xE97E is unclaimed", 0xE97E, 0xE97F),
    bad("hw2 0x0000 is unclaimed", 0xE97F, 0x0000),
    bad("hw1 0xE96F is unclaimed", 0xE96F, 0xE97F),
    bad("hw2 0xF97F is unclaimed", 0xE97F, 0xF97F),
    vec("the 16-bit space is unclaimed", .{ .size = 2 }, none),
};

pub const covered = vector.encodingsOf(In, Out, &all);

const test_vector = chip_root.core.cpu.conformance.vector;

const vectors = @This();

const cpu_ns = chip_root.core.cpu;

const Cpu = cpu_ns.cpu.Cpu;

const Attribution = cpu_ns.cpu.attribution.Attribution;

const State = cpu_ns.cpu.attribution.State;

/// Answers one state for every address.
const Fixed = struct {
    state: State,

    fn of(context: *anyopaque, address: u32) State {
        _ = address;
        const self: *Fixed = @ptrCast(@alignCast(context));
        return self.state;
    }

    fn source(self: *Fixed) Attribution {
        return .{ .context = self, .stateFn = of };
    }
};

fn faultOf(err: anyerror) vectors.Fault {
    return if (err == error.InvalidEntry) .invalid_entry else .other;
}

fn observe(cpu: *const Cpu, ended: vectors.Fault) vectors.Out {
    return .{
        .fault = ended,
        .secure = cpu.banked.current == .secure,
        .lr = cpu.regs.get(14),
        .sp = cpu.regs.sp(),
    };
}

fn run(in: vectors.In) vectors.Out {
    var ram: fixture.Ram = .{};
    var cpu: Cpu = .{ .bus = ram.view(), .regs = .{ .xpsr = cpu_ns.regs.xpsr_bits.thumb } };
    var fixed: Fixed = .{ .state = .secure };
    switch (in.attr) {
        .none => {},
        .secure => fixed.state = .secure,
        .non_secure => fixed.state = .non_secure,
        .callable => fixed.state = .callable,
    }
    if (in.attr != .none) cpu.attribution = fixed.source();
    cpu.regs.setSp(vectors.s_sp);
    if (in.ns) {
        cpu.banked.switchTo(&cpu.regs, .non_secure);
        cpu.regs.setSp(vectors.ns_sp);
    }
    cpu.regs.set(14, in.lr);
    const instr: cpu_ns.instr.Instr = .{
        .address = fixture.code,
        .hw1 = in.hw1,
        .hw2 = in.hw2,
        .size = @intCast(in.size),
    };
    const t_none: vectors.Out = .{ .claimed = false, .secure = false, .lr = 0, .sp = 0 };
    const exec = cpu_ns.ops.sg.group.decode(instr) orelse return t_none;
    exec(&cpu, instr) catch |err| return observe(&cpu, faultOf(err));
    return observe(&cpu, .none);
}

test "sg matches the Arm ARM" {
    try test_vector.expectAll(vectors.In, vectors.Out, run, &vectors.all);
}

test "every vector is counted in covered and names the group" {
    try std.testing.expectEqual(vectors.all.len, vectors.covered.len);
    for (vectors.covered) |name| {
        try std.testing.expectEqualStrings("sg", name);
    }
}
