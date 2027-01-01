//! The Secure and Non-secure banks of the special registers, on top of the
//! Zig core's one-state register file (src/chip/core/cpu/regs.zig leaves the
//! banks to this lane).
//!
//! Armv8-M banks MSP, PSP, MSPLIM, PSPLIM, PRIMASK, BASEPRI, FAULTMASK and
//! CONTROL.nPRIV/SPSEL and PACBTI enables by Security state. R0-R12, LR, PC and xPSR are
//! shared, and so are CONTROL.FPCA/SFPA. `Regs`
//! always holds the running state's copy; this keeps the other state's copy
//! and both stack limits, and swaps the two on a change of state.
//!
//! Secure code reaches the Non-secure copy through MRS/MSR with the _NS
//! SYSm encodings, checked against arm-none-eabi-as 13.3 for cortex-m33:
//! MSP_NS 0x88, PSP_NS 0x89, MSPLIM_NS 0x8A, PSPLIM_NS 0x8B, PRIMASK_NS
//! 0x90, BASEPRI_NS 0x91, FAULTMASK_NS 0x93, CONTROL_NS 0x94, SP_NS 0x98.
//! Those encodings from Non-secure state, and any other SYSm, return null
//! here and stay the executor's call.
const std = @import("std");

const regs = @import("cpu/regs.zig");

const chip_root = @import("../root.zig");
const fixture = @import("cpu/exception/test_ram.zig");

pub const State = enum(u1) { secure, non_secure };

/// The CONTROL bits each state has its own copy of.
const control_banked: u32 = regs.control_bits.npriv | regs.control_bits.spsel |
    regs.control_bits.pac_en | regs.control_bits.bti_en |
    regs.control_bits.upac_en | regs.control_bits.ubti_en;

/// One state's banked registers.
pub const Bank = struct {
    msp: u32 = 0,
    psp: u32 = 0,
    msplim: u32 = 0,
    psplim: u32 = 0,
    primask: u32 = 0,
    basepri: u32 = 0,
    faultmask: u32 = 0,
    control: u32 = 0,
    low_msp: u32 = regs.never_low,
    low_psp: u32 = regs.never_low,

    fn setMsp(self: *Bank, value: u32) void {
        self.msp = value;
        self.low_msp = @min(self.low_msp, value);
    }

    fn setPsp(self: *Bank, value: u32) void {
        self.psp = value;
        self.low_psp = @min(self.low_psp, value);
    }
};

pub const sysm = struct {
    pub const msp_ns: u8 = 0x88;
    pub const psp_ns: u8 = 0x89;
    pub const msplim_ns: u8 = 0x8A;
    pub const psplim_ns: u8 = 0x8B;
    pub const primask_ns: u8 = 0x90;
    pub const basepri_ns: u8 = 0x91;
    pub const basepri_max_ns: u8 = 0x92;
    pub const faultmask_ns: u8 = 0x93;
    pub const control_ns: u8 = 0x94;
    pub const sp_ns: u8 = 0x98;
};

pub const Banked = struct {
    /// The state `Regs` holds. A Security Extension core resets Secure.
    current: State = .secure,
    /// The other state's copy of everything banked.
    other: Bank = .{},

    fn capture(r: *const regs.Regs) Bank {
        return .{
            .msp = r.msp,
            .psp = r.psp,
            .msplim = r.msplim,
            .psplim = r.psplim,
            .primask = r.primask,
            .basepri = r.basepri,
            .faultmask = r.faultmask,
            .control = r.control & control_banked,
            .low_msp = r.low_msp,
            .low_psp = r.low_psp,
        };
    }

    fn restore(r: *regs.Regs, from: Bank) void {
        r.msp = from.msp;
        r.psp = from.psp;
        r.msplim = from.msplim;
        r.psplim = from.psplim;
        r.primask = from.primask;
        r.basepri = from.basepri;
        r.faultmask = from.faultmask;
        r.low_msp = from.low_msp;
        r.low_psp = from.low_psp;
        r.control = (r.control & ~control_banked) | (from.control & control_banked);
    }

    /// Make `state` the running one: park the running copy and bring the
    /// other in. The shared registers are left alone.
    pub fn switchTo(self: *Banked, r: *regs.Regs, state: State) void {
        if (state == self.current) return;
        const parked = capture(r);
        restore(r, self.other);
        self.other = parked;
        self.current = state;
    }

    /// One state's copy, wherever it lives right now.
    pub fn bank(self: *const Banked, r: *const regs.Regs, state: State) Bank {
        return if (state == self.current) capture(r) else self.other;
    }

    /// The Non-secure SP as Non-secure code would see it: Handler mode or
    /// a clear SPSEL picks MSP_NS.
    fn spNs(b: Bank, r: *const regs.Regs) u32 {
        const process = !r.handlerMode() and b.control & regs.control_bits.spsel != 0;
        return if (process) b.psp else b.msp;
    }

    /// MRS of a _NS register from Secure state; null for anything else.
    pub fn readNs(self: *const Banked, r: *const regs.Regs, code: u8) ?u32 {
        if (self.current != .secure) return null;
        const b = self.other;
        return switch (code) {
            sysm.msp_ns => b.msp,
            sysm.psp_ns => b.psp,
            sysm.msplim_ns => b.msplim,
            sysm.psplim_ns => b.psplim,
            sysm.primask_ns => b.primask,
            sysm.basepri_ns, sysm.basepri_max_ns => b.basepri,
            sysm.faultmask_ns => b.faultmask,
            sysm.control_ns => b.control,
            sysm.sp_ns => spNs(b, r),
            else => null,
        };
    }

    /// MSR of a _NS register from Secure state, keeping only the bits the
    /// architecture implements (SP and limits are 8-byte limits, 4-byte
    /// pointers). Returns false when `code` is not one this handles.
    pub fn writeNs(self: *Banked, r: *const regs.Regs, code: u8, value: u32) bool {
        if (self.current != .secure) return false;
        const b = &self.other;
        switch (code) {
            sysm.msp_ns => b.setMsp(value & ~@as(u32, 3)),
            sysm.psp_ns => b.setPsp(value & ~@as(u32, 3)),
            sysm.msplim_ns => b.msplim = value & ~@as(u32, 7),
            sysm.psplim_ns => b.psplim = value & ~@as(u32, 7),
            sysm.primask_ns => b.primask = value & 1,
            sysm.basepri_ns => b.basepri = value & 0xFF,
            sysm.basepri_max_ns => {
                const v = value & 0xFF;
                if (v != 0 and (b.basepri == 0 or v < b.basepri)) b.basepri = v;
            },
            sysm.faultmask_ns => b.faultmask = value & 1,
            sysm.control_ns => b.control = value & control_banked,
            sysm.sp_ns => {
                const process = !r.handlerMode() and b.control & regs.control_bits.spsel != 0;
                if (process) b.setPsp(value & ~@as(u32, 3)) else b.setMsp(value & ~@as(u32, 3));
            },
            else => return false,
        }
        return true;
    }
};

const banked = @This();

const test_regs = chip_root.core.cpu.regs;

const test_Regs = test_regs.Regs;

test "a state switch swaps the banked registers and keeps the shared ones" {
    const secure_control = test_regs.control_bits.spsel | test_regs.control_bits.fpca |
        test_regs.control_bits.pac_en | test_regs.control_bits.upac_en;
    const non_secure_control = test_regs.control_bits.npriv | test_regs.control_bits.bti_en |
        test_regs.control_bits.ubti_en;
    var r = test_Regs{
        .msp = 0x2000_1000,
        .psp = 0x2000_2000,
        .primask = 1,
        .basepri = 0x40,
        .control = secure_control,
        .lr = 0xFFFF_FFF9,
        .msplim = 0x2000_0800,
    };
    r.low[0] = 7;
    var b = banked.Banked{};
    b.other = .{ .msp = 0x3000_1000, .psp = 0x3000_2000, .msplim = 0x3000_0000, .control = non_secure_control };
    b.switchTo(&r, .non_secure);
    try std.testing.expectEqual(banked.State.non_secure, b.current);
    try std.testing.expectEqual(@as(u32, 0x3000_1000), r.msp);
    try std.testing.expectEqual(@as(u32, 0x3000_2000), r.psp);
    try std.testing.expectEqual(@as(u32, 0x3000_0000), r.msplim);
    try std.testing.expectEqual(@as(u32, 0), r.primask);
    // nPRIV/SPSEL and PACBTI enables are banked; FPCA/SFPA stay shared.
    try std.testing.expectEqual(non_secure_control | test_regs.control_bits.fpca, r.control);
    try std.testing.expectEqual(@as(u32, 7), r.low[0]);
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFF9), r.lr);
    try std.testing.expectEqual(
        banked.Bank{
            .msp = 0x2000_1000,
            .psp = 0x2000_2000,
            .msplim = 0x2000_0800,
            .primask = 1,
            .basepri = 0x40,
            .control = test_regs.control_bits.spsel | test_regs.control_bits.pac_en | test_regs.control_bits.upac_en,
        },
        b.other,
    );
    b.switchTo(&r, .secure);
    try std.testing.expectEqual(@as(u32, 0x2000_1000), r.msp);
    try std.testing.expectEqual(secure_control, r.control);
    try std.testing.expectEqual(@as(u32, 0x40), r.basepri);
}

test "switching to the running state changes nothing" {
    var r = test_Regs{ .msp = 0x10 };
    var b = banked.Banked{};
    b.other.msp = 0x20;
    b.switchTo(&r, .secure);
    try std.testing.expectEqual(@as(u32, 0x10), r.msp);
    try std.testing.expectEqual(@as(u32, 0x20), b.other.msp);
}

test "bank reads either state's copy wherever it lives" {
    var r = test_Regs{ .msp = 0x10 };
    var b = banked.Banked{};
    b.other.msp = 0x20;
    try std.testing.expectEqual(@as(u32, 0x10), b.bank(&r, .secure).msp);
    try std.testing.expectEqual(@as(u32, 0x20), b.bank(&r, .non_secure).msp);
    b.switchTo(&r, .non_secure);
    try std.testing.expectEqual(@as(u32, 0x10), b.bank(&r, .secure).msp);
    try std.testing.expectEqual(@as(u32, 0x20), b.bank(&r, .non_secure).msp);
}

test "Secure code reaches the Non-secure copy through the _NS encodings" {
    const s = banked.sysm;
    var r = test_Regs{};
    var b = banked.Banked{};
    try std.testing.expect(b.writeNs(&r, s.msp_ns, 0x3000_1003));
    try std.testing.expect(b.writeNs(&r, s.psp_ns, 0x3000_2002));
    try std.testing.expect(b.writeNs(&r, s.msplim_ns, 0x3000_0007));
    try std.testing.expect(b.writeNs(&r, s.psplim_ns, 0x3000_0105));
    try std.testing.expect(b.writeNs(&r, s.primask_ns, 3));
    try std.testing.expect(b.writeNs(&r, s.basepri_ns, 0x1E0));
    try std.testing.expect(b.writeNs(&r, s.faultmask_ns, 2));
    const ns_enables = test_regs.control_bits.pac_en | test_regs.control_bits.bti_en |
        test_regs.control_bits.upac_en | test_regs.control_bits.ubti_en;
    try std.testing.expect(b.writeNs(&r, s.control_ns, 0xFF));
    try std.testing.expectEqual(@as(?u32, 0x3000_1000), b.readNs(&r, s.msp_ns));
    try std.testing.expectEqual(@as(?u32, 0x3000_2000), b.readNs(&r, s.psp_ns));
    try std.testing.expectEqual(@as(?u32, 0x3000_0000), b.readNs(&r, s.msplim_ns));
    try std.testing.expectEqual(@as(?u32, 0x3000_0100), b.readNs(&r, s.psplim_ns));
    try std.testing.expectEqual(@as(?u32, 1), b.readNs(&r, s.primask_ns));
    try std.testing.expectEqual(@as(?u32, 0xE0), b.readNs(&r, s.basepri_ns));
    try std.testing.expectEqual(@as(?u32, 0), b.readNs(&r, s.faultmask_ns));
    try std.testing.expectEqual(@as(?u32, 0b11 | ns_enables), b.readNs(&r, s.control_ns));
    // The running (Secure) copy is untouched.
    try std.testing.expectEqual(@as(u32, 0), r.msp);
    try std.testing.expectEqual(@as(u32, 0), r.control);
}

test "SP_NS follows the Non-secure SPSEL and the shared mode" {
    const s = banked.sysm;
    var r = test_Regs{};
    var b = banked.Banked{};
    b.other = .{ .msp = 0x100, .psp = 0x200, .control = banked.control_banked };
    try std.testing.expectEqual(@as(?u32, 0x200), b.readNs(&r, s.sp_ns));
    try std.testing.expect(b.writeNs(&r, s.sp_ns, 0x204));
    try std.testing.expectEqual(@as(u32, 0x204), b.other.psp);
    r.xpsr = 3; // Handler mode always uses the Main stack.
    try std.testing.expectEqual(@as(?u32, 0x100), b.readNs(&r, s.sp_ns));
}

test "the _NS encodings are not this file's from Non-secure state" {
    var r = test_Regs{};
    var b = banked.Banked{ .current = .non_secure };
    try std.testing.expectEqual(@as(?u32, null), b.readNs(&r, banked.sysm.msp_ns));
    try std.testing.expect(!b.writeNs(&r, banked.sysm.msp_ns, 4));
    var s = banked.Banked{};
    try std.testing.expectEqual(@as(?u32, null), s.readNs(&r, 0x08));
    try std.testing.expect(!s.writeNs(&r, 0x95, 0));
}

const Cpu = chip_root.core.cpu.cpu.Cpu;

const test_State = chip_root.core.cpu.cpu.attribution.State;

const usgfaultena: u32 = 1 << 18;

/// Attributes every address to one state, so the core runs where it is put.
const Everywhere = struct {
    state: test_State,

    fn of(context: *anyopaque, address: u32) test_State {
        _ = address;
        const self: *Everywhere = @ptrCast(@alignCast(context));
        return self.state;
    }
};

const Stack = enum { main, process };

/// One state's limit for `stack` at the top of that stack, the other's at 0.
const Limits = struct { secure: u32, non_secure: u32 };

/// Steps `push {r0}` in `run` on `stack`, with the limits set in their own
/// states before the switch, and reports whether it retired normally.
fn pushRetires(run: banked.State, stack: Stack, limits: Limits) !bool {
    var ram: fixture.Ram = .{};
    ram.putWord(fixture.base + 6 * 4, fixture.handler | 1);
    ram.putWord(chip_root.core.memmap.scb.shcsr, usgfaultena);
    ram.putHalf(fixture.code, 0xB401); // push {r0}
    var cpu: Cpu = try fixture.boot(&ram);
    var where: Everywhere = .{ .state = if (run == .secure) .secure else .non_secure };
    cpu.attribution = .{ .context = &where, .stateFn = Everywhere.of };
    switch (stack) {
        .main => {
            cpu.regs.msplim = limits.secure;
            cpu.banked.other.msplim = limits.non_secure;
        },
        .process => {
            cpu.regs.psplim = limits.secure;
            cpu.banked.other.psplim = limits.non_secure;
        },
    }
    cpu.banked.switchTo(&cpu.regs, run);
    const top = if (stack == .main) fixture.msp_top else fixture.psp_top;
    if (stack == .process) cpu.regs.control |= test_regs.control_bits.spsel;
    if (stack == .main) cpu.regs.msp = top else cpu.regs.psp = top;
    const stop = cpu.step();
    const retired = stop == null and cpu.regs.pc == fixture.code + 2;
    if (retired) try std.testing.expectEqual(top - 4, cpu.regs.sp());
    return retired;
}

test "MSPLIM_S and PSPLIM_S stop a Secure push and are not checked Non-secure" {
    for ([_]Stack{ .main, .process }) |stack| {
        const top = if (stack == .main) fixture.msp_top else fixture.psp_top;
        const limits: Limits = .{ .secure = top, .non_secure = 0 };
        try std.testing.expect(!try pushRetires(.secure, stack, limits));
        try std.testing.expect(try pushRetires(.non_secure, stack, limits));
    }
}

test "MSPLIM_NS and PSPLIM_NS stop a Non-secure push and are not checked Secure" {
    for ([_]Stack{ .main, .process }) |stack| {
        const top = if (stack == .main) fixture.msp_top else fixture.psp_top;
        const limits: Limits = .{ .secure = 0, .non_secure = top };
        try std.testing.expect(!try pushRetires(.non_secure, stack, limits));
        try std.testing.expect(try pushRetires(.secure, stack, limits));
    }
}

test "a state switch carries the running limits out and the parked ones in" {
    var r = test_Regs{ .msplim = 0x2000_0100, .psplim = 0x2000_0200 };
    var b = banked.Banked{};
    b.other.msplim = 0x3000_0100;
    b.other.psplim = 0x3000_0200;
    b.switchTo(&r, .non_secure);
    try std.testing.expectEqual(@as(u32, 0x3000_0100), r.msplim);
    try std.testing.expectEqual(@as(u32, 0x3000_0200), r.psplim);
    try std.testing.expectEqual(@as(u32, 0x2000_0100), b.other.msplim);
    try std.testing.expectEqual(@as(u32, 0x2000_0200), b.other.psplim);
}

test "each state keeps its own stack low-water marks across a switch" {
    var r: test_Regs = .{};
    var b = banked.Banked{};
    r.setMsp(0x3000_0800);
    b.switchTo(&r, .non_secure);
    try std.testing.expectEqual(test_regs.never_low, r.low_msp);
    r.setMsp(0x2000_0400);
    b.switchTo(&r, .secure);
    try std.testing.expectEqual(@as(u32, 0x3000_0800), r.low_msp);
    try std.testing.expectEqual(@as(u32, 0x2000_0400), b.other.low_msp);
}

test "MSR MSP_NS from Secure lowers the Non-secure mark only" {
    var r: test_Regs = .{};
    var b = banked.Banked{};
    r.setMsp(0x3000_0800);
    try std.testing.expect(b.writeNs(&r, banked.sysm.msp_ns, 0x2000_0400));
    try std.testing.expectEqual(@as(u32, 0x2000_0400), b.other.low_msp);
    try std.testing.expectEqual(@as(u32, 0x3000_0800), r.low_msp);
}

test {
    _ = regs;
}
