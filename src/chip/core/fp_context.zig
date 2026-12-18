//! VLDR and VSTR of the floating-point system registers, decoded and applied
//! to a plain register pair (RA8EMU-342).
//!
//! The CMSE entry stub a compiler emits for a cmse_nonsecure_entry function
//! opens with `vstr FPCXTNS, [sp, #-4]!` and closes with
//! `vldr FPCXTNS, [sp], #4`. An Armv8.0-M model
//! raises an exception on both, which ends the run on the first call from the
//! Non-Secure world into the Secure one. The Zig core executes them; this
//! file knows the encoding and the effect, and nothing about the core, so
//! the semantics are tested on their own.
//!
//! Encoding T1 (DDI0553 VLDR/VSTR system register): hw1 = 1110 110 P U D W L
//! Rn, hw2 = reg[2:0] 0 1111 1 imm7. The register is D:reg, and P = 0 with
//! W = 0 is a different instruction. Decoded here: FPSCR (1), FPCXT_NS (14)
//! and FPCXT_S (15). FPSCR_nzcvqc, VPR and P0 are left to stop the run.
//!
//! The effects follow the Zig core's VMRS/VMSR of the same registers
//! (src/chip/core/cpu/ops/fp.system.zig). Two things are fixed: FPCCR.ASPEN is taken as its reset
//! value 1, so CONTROL.FPCA alone says whether a context is active, and
//! FPDSCR as its reset value 0, the FPSCR a fresh context starts with.

const std = @import("std");

pub const Register = enum(u4) { fpscr = 1, fpcxt_ns = 14, fpcxt_s = 15 };

pub const width: u32 = 4;
const control_fpca: u32 = 1 << 2;
const control_sfpa: u32 = 1 << 3;
const default_fpscr: u32 = 0;
const context_fpscr: u32 = 0x0FFF_FFFF;

pub const Transfer = struct {
    register: Register,
    load: bool,
    pre: bool,
    add: bool,
    writeback: bool,
    base: u4,
    offset: u32,

    /// The base register after the offset is applied.
    pub fn moved(self: Transfer, rn: u32) u32 {
        return if (self.add) rn +% self.offset else rn -% self.offset;
    }

    /// The word the transfer reads or writes.
    pub fn address(self: Transfer, rn: u32) u32 {
        return if (self.pre) self.moved(rn) else rn;
    }
};

pub fn decode(hw1: u16, hw2: u16) ?Transfer {
    if (hw1 & 0xFE00 != 0xEC00) return null;
    if (hw2 & 0x1F80 != 0x0F80) return null;
    const pre = hw1 & 0x0100 != 0;
    const writeback = hw1 & 0x0020 != 0;
    if (!pre and !writeback) return null;
    const base: u4 = @truncate(hw1);
    if (base == 15) return null;
    const index: u4 = @intCast(((hw1 >> 6) & 1) << 3 | hw2 >> 13);
    const register: Register = switch (index) {
        1 => .fpscr,
        14 => .fpcxt_ns,
        15 => .fpcxt_s,
        else => return null,
    };
    return .{
        .register = register,
        .load = hw1 & 0x0010 != 0,
        .pre = pre,
        .add = hw1 & 0x0080 != 0,
        .writeback = writeback,
        .base = base,
        .offset = @as(u32, hw2 & 0x7F) * 4,
    };
}

/// The two registers the transfers read and write.
pub const State = struct {
    fpscr: u32,
    control: u32,

    fn active(self: State) bool {
        return self.control & control_fpca != 0;
    }

    fn secureContext(self: State) bool {
        return self.control & control_sfpa != 0;
    }

    fn take(self: *State, word: u32) void {
        self.control = (self.control & ~control_sfpa) | ((word >> 31) << 3);
        self.fpscr = word & context_fpscr;
    }
};

pub fn payload(sfpa: bool, fpscr: u32) u32 {
    return (@as(u32, @intFromBool(sfpa)) << 31) | (fpscr & context_fpscr);
}

/// The word a VSTR writes, applying the store's side effects to `state`.
pub fn store(register: Register, state: *State) u32 {
    switch (register) {
        .fpscr => return state.fpscr,
        .fpcxt_ns => {
            if (!state.active()) return payload(false, default_fpscr);
            const secure = state.secureContext();
            const saved = payload(secure, state.fpscr);
            if (!secure) state.fpscr = default_fpscr;
            return saved;
        },
        .fpcxt_s => {
            const saved = payload(state.secureContext(), state.fpscr);
            state.fpscr = default_fpscr;
            state.control &= ~control_sfpa;
            return saved;
        },
    }
}

/// Apply the word a VLDR read to `state`.
pub fn load(register: Register, state: *State, value: u32) void {
    switch (register) {
        .fpscr => state.fpscr = value,
        // With no FP context active the write is a NOP (DDI0553).
        .fpcxt_ns => if (state.active()) state.take(value),
        .fpcxt_s => state.take(value),
    }
}

const fp = @This();

const fpca = fp.control_fpca;

const test_sfpa = fp.control_sfpa;

test "decode reads the entry stub's save and restore" {
    const save = fp.decode(0xED6D, 0xCF81).?;
    try std.testing.expectEqual(fp.Register.fpcxt_ns, save.register);
    try std.testing.expect(!save.load and save.pre and !save.add and save.writeback);
    try std.testing.expectEqual(@as(u4, 13), save.base);
    try std.testing.expectEqual(@as(u32, 0x1FFC), save.address(0x2000));
    const restore = fp.decode(0xECFD, 0xCF81).?;
    try std.testing.expect(restore.load and !restore.pre and restore.add and restore.writeback);
    try std.testing.expectEqual(@as(u32, 0x2000), restore.address(0x2000));
    try std.testing.expectEqual(@as(u32, 0x2004), restore.moved(0x2000));
}

test "decode names FPSCR and FPCXT_S and refuses the rest" {
    try std.testing.expectEqual(fp.Register.fpscr, fp.decode(0xED2D, 0x2F81).?.register);
    try std.testing.expectEqual(fp.Register.fpcxt_s, fp.decode(0xED6D, 0xEF81).?.register);
    // VPR, P = 0 with W = 0, Rn = PC, and a plain VSTR of S0.
    try std.testing.expectEqual(@as(?fp.Transfer, null), fp.decode(0xED6D, 0x8F81));
    try std.testing.expectEqual(@as(?fp.Transfer, null), fp.decode(0xEC4D, 0xCF81));
    try std.testing.expectEqual(@as(?fp.Transfer, null), fp.decode(0xED6F, 0xCF81));
    try std.testing.expectEqual(@as(?fp.Transfer, null), fp.decode(0xED8D, 0x0A00));
}

test "FPCXT_NS store with a Secure context keeps FPSCR and carries SFPA" {
    var state = fp.State{ .fpscr = 0xF300_0001, .control = fpca | test_sfpa };
    try std.testing.expectEqual(@as(u32, 0x8300_0001), fp.store(.fpcxt_ns, &state));
    try std.testing.expectEqual(@as(u32, 0xF300_0001), state.fpscr);
}

test "FPCXT_NS store with a Non-Secure context resets FPSCR" {
    var state = fp.State{ .fpscr = 0x0300_0001, .control = fpca };
    try std.testing.expectEqual(@as(u32, 0x0300_0001), fp.store(.fpcxt_ns, &state));
    try std.testing.expectEqual(fp.default_fpscr, state.fpscr);
}

test "FPCXT_NS with no active context stores the default and ignores a load" {
    var state = fp.State{ .fpscr = 0x0300_0001, .control = test_sfpa };
    try std.testing.expectEqual(@as(u32, 0), fp.store(.fpcxt_ns, &state));
    fp.load(.fpcxt_ns, &state, 0x0000_0005);
    try std.testing.expectEqual(@as(u32, 0x0300_0001), state.fpscr);
    try std.testing.expectEqual(test_sfpa, state.control);
}

test "FPCXT_S store clears SFPA and a load puts bit 31 back" {
    var state = fp.State{ .fpscr = 0x0040_0000, .control = fpca | test_sfpa };
    const saved = fp.store(.fpcxt_s, &state);
    try std.testing.expectEqual(@as(u32, 0x8040_0000), saved);
    try std.testing.expectEqual(fpca, state.control);
    fp.load(.fpcxt_s, &state, saved);
    try std.testing.expectEqual(fpca | test_sfpa, state.control);
    try std.testing.expectEqual(@as(u32, 0x0040_0000), state.fpscr);
}

test "FPSCR moves whole" {
    var state = fp.State{ .fpscr = 0xF000_0010, .control = 0 };
    try std.testing.expectEqual(@as(u32, 0xF000_0010), fp.store(.fpscr, &state));
    fp.load(.fpscr, &state, 0x8000_0000);
    try std.testing.expectEqual(@as(u32, 0x8000_0000), state.fpscr);
}
