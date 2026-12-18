//! The special registers MRS and MSR name with an 8-bit SYSm, read and written
//! the way the Armv8-M pseudocode does it for one Security state.
//!
//! Unprivileged code reads zero from the stack pointers and masks and its
//! writes to them are ignored; CONTROL reads back whatever the privilege. EPSR
//! always reads as zero. MSPLIM and PSPLIM hold bits 31:3. The Non-secure
//! aliases (SYSm 0x88 and up) are not modelled here yet, so `known` leaves
//! them out.
const std = @import("std");

const regs = @import("regs.zig");

const chip_root = @import("../../root.zig");

const Regs = regs.Regs;

pub const sysm = struct {
    pub const xpsr_last: u8 = 7;
    pub const reserved_psr: u8 = 4;
    pub const msp: u8 = 8;
    pub const psp: u8 = 9;
    pub const msplim: u8 = 10;
    pub const psplim: u8 = 11;
    pub const primask: u8 = 16;
    pub const basepri: u8 = 17;
    pub const basepri_max: u8 = 18;
    pub const faultmask: u8 = 19;
    pub const control: u8 = 20;
    pub const pac_key_p_0: u8 = 0x20;
    pub const pac_key_u_0: u8 = 0x24;
};

pub const psr_bits = struct {
    /// N, Z, C, V and Q.
    pub const nzcvq: u32 = 0xF800_0000;
    /// GE[3:0], from the DSP extension both RA8 cores carry.
    pub const ge: u32 = 0x000F_0000;
};

/// The bits MSPLIM and PSPLIM keep: the limit is 8-byte aligned.
pub const limit_bits: u32 = 0xFFFF_FFF8;

/// CONTROL bits MSR may change: nPRIV, SPSEL, FPCA and PACBTI enables.
pub const control_writable: u32 = 0xF7;

/// Whether SYSm names a privileged/unprivileged PAC key register (0x20..0x27).
pub fn isPacKey(n: u8) bool {
    return n >= 0x20 and n <= 0x27;
}

/// Whether SYSm names a register this file models.
pub fn known(n: u8) bool {
    return switch (n) {
        0...sysm.xpsr_last => n != sysm.reserved_psr,
        sysm.msp...sysm.psplim => true,
        sysm.primask...sysm.control => true,
        0x20...0x27 => true,
        else => false,
    };
}

pub fn privileged(r: *const Regs) bool {
    return r.handlerMode() or r.control & regs.control_bits.npriv == 0;
}

/// The value MRS returns. `n` must be `known`.
pub fn read(r: *const Regs, n: u8) u32 {
    if (n <= sysm.xpsr_last) return readPsr(r.xpsr, n);
    if (n == sysm.control) return r.control;
    if (!privileged(r)) return 0;
    return switch (n) {
        sysm.msp => r.msp,
        sysm.psp => r.psp,
        sysm.msplim => r.msplim,
        sysm.psplim => r.psplim,
        sysm.primask => r.primask,
        sysm.basepri, sysm.basepri_max => r.basepri,
        sysm.faultmask => r.faultmask,
        0x20...0x23 => r.pac_key_p[n - 0x20],
        0x24...0x27 => r.pac_key_u[n - 0x24],
        else => unreachable,
    };
}

/// SYSm[0] adds IPSR, SYSm[2] clear adds the APSR flags; EPSR reads zero.
fn readPsr(xpsr: u32, n: u8) u32 {
    var value: u32 = 0;
    if (n & 1 != 0) value |= xpsr & regs.xpsr_bits.ipsr;
    if (n & 4 == 0) value |= xpsr & (psr_bits.nzcvq | psr_bits.ge);
    return value;
}

/// MSR. `mask` is the two-bit field from the encoding (bit 1 the flags, bit 0
/// GE); it only matters for the xPSR forms. `n` must be `known`.
pub fn write(r: *Regs, n: u8, mask: u2, value: u32) void {
    if (n <= sysm.xpsr_last) return writePsr(r, n, mask, value);
    if (!privileged(r)) return;
    switch (n) {
        sysm.msp => r.write(.msp, value),
        sysm.psp => r.write(.psp, value),
        sysm.msplim => r.msplim = value & limit_bits,
        sysm.psplim => r.psplim = value & limit_bits,
        sysm.primask => r.write(.primask, value),
        sysm.basepri => r.write(.basepri, value),
        sysm.basepri_max => writeBasepriMax(r, value),
        sysm.faultmask => writeFaultmask(r, value),
        sysm.control => writeControl(r, value),
        0x20...0x23 => r.pac_key_p[n - 0x20] = value,
        0x24...0x27 => r.pac_key_u[n - 0x24] = value,
        else => unreachable,
    }
}

/// Only the APSR forms (SYSm[2] clear) write anything; IPSR and EPSR ignore it.
fn writePsr(r: *Regs, n: u8, mask: u2, value: u32) void {
    if (n & 4 != 0) return;
    var keep: u32 = 0;
    if (mask & 2 != 0) keep |= psr_bits.nzcvq;
    if (mask & 1 != 0) keep |= psr_bits.ge;
    r.xpsr = (r.xpsr & ~keep) | (value & keep);
}

/// BASEPRI_MAX only ever raises the priority it masks at: a zero write is
/// ignored, as is one that would lower a non-zero BASEPRI.
fn writeBasepriMax(r: *Regs, value: u32) void {
    const v = value & 0xFF;
    if (v != 0 and (r.basepri == 0 or v < r.basepri)) r.write(.basepri, v);
}

/// Setting FAULTMASK needs an execution priority above -1, so NMI and
/// HardFault (IPSR 2 and 3) can only clear it.
fn writeFaultmask(r: *Regs, value: u32) void {
    const ipsr = r.xpsr & regs.xpsr_bits.ipsr;
    if (value & 1 != 0 and (ipsr == 2 or ipsr == 3)) return;
    r.write(.faultmask, value);
}

/// SPSEL is only written from Thread mode; Handler mode keeps the old one.
fn writeControl(r: *Regs, value: u32) void {
    var writable = control_writable;
    if (r.handlerMode()) writable &= ~regs.control_bits.spsel;
    r.control = (r.control & ~writable) | (value & writable);
}

const test_regs = chip_root.core.cpu.regs;

const sysreg = @This();

const test_Regs = test_regs.Regs;

test "known covers the PSR views, stack pointers, limits, masks, CONTROL and PAC keys" {
    try std.testing.expect(sysreg.known(0) and sysreg.known(3) and sysreg.known(7));
    try std.testing.expect(!sysreg.known(4));
    try std.testing.expect(sysreg.known(8) and sysreg.known(9));
    try std.testing.expect(sysreg.known(10) and sysreg.known(11)); // MSPLIM, PSPLIM
    try std.testing.expect(!sysreg.known(12) and !sysreg.known(15));
    try std.testing.expect(sysreg.known(16) and sysreg.known(20));
    try std.testing.expect(sysreg.known(0x20) and sysreg.known(0x27));
    try std.testing.expect(!sysreg.known(0x88)); // MSP_NS
}

test "xPSR views: IPSR with SYSm[0], flags unless SYSm[2], EPSR reads zero" {
    var r: test_Regs = .{ .xpsr = 0xF90F_0000 | test_regs.xpsr_bits.thumb | 0x0F };
    try std.testing.expectEqual(@as(u32, 0xF80F_0000), sysreg.read(&r, 0)); // APSR
    try std.testing.expectEqual(@as(u32, 0xF80F_000F), sysreg.read(&r, 3)); // XPSR
    try std.testing.expectEqual(@as(u32, 0x0F), sysreg.read(&r, 5)); // IPSR
    try std.testing.expectEqual(@as(u32, 0), sysreg.read(&r, 6)); // EPSR
}

test "unprivileged thread mode reads zero masks and stack pointers but sees CONTROL" {
    var r: test_Regs = .{ .control = test_regs.control_bits.npriv, .primask = 1, .msp = 0x2000_0000 };
    try std.testing.expectEqual(@as(u32, 0), sysreg.read(&r, sysreg.sysm.primask));
    try std.testing.expectEqual(@as(u32, 0), sysreg.read(&r, sysreg.sysm.msp));
    try std.testing.expectEqual(test_regs.control_bits.npriv, sysreg.read(&r, sysreg.sysm.control));
    sysreg.write(&r, sysreg.sysm.primask, 0b10, 0);
    try std.testing.expectEqual(@as(u32, 1), r.primask);
}

test "APSR writes honour the mask and leave IPSR and EPSR alone" {
    var r: test_Regs = .{ .xpsr = test_regs.xpsr_bits.thumb | 0x03 };
    sysreg.write(&r, 0, 0b10, 0xFFFF_FFFF);
    try std.testing.expectEqual(0xF800_0000 | test_regs.xpsr_bits.thumb | 0x03, r.xpsr);
    sysreg.write(&r, 0, 0b01, 0x000F_0000);
    try std.testing.expectEqual(@as(u32, 0x000F_0000), r.xpsr & 0x000F_0000);
    sysreg.write(&r, 5, 0b10, 0); // IPSR ignores it
    try std.testing.expectEqual(@as(u32, 0x03), r.xpsr & test_regs.xpsr_bits.ipsr);
}

test "BASEPRI_MAX only raises the masking priority" {
    var r: test_Regs = .{};
    sysreg.write(&r, sysreg.sysm.basepri_max, 0b10, 0x40);
    try std.testing.expectEqual(@as(u32, 0x40), r.basepri);
    sysreg.write(&r, sysreg.sysm.basepri_max, 0b10, 0x80);
    try std.testing.expectEqual(@as(u32, 0x40), r.basepri);
    sysreg.write(&r, sysreg.sysm.basepri_max, 0b10, 0);
    try std.testing.expectEqual(@as(u32, 0x40), r.basepri);
    sysreg.write(&r, sysreg.sysm.basepri_max, 0b10, 0x20);
    try std.testing.expectEqual(@as(u32, 0x20), r.basepri);
}

test "FAULTMASK cannot be set from HardFault but can be cleared" {
    var r: test_Regs = .{ .xpsr = 3, .faultmask = 1 };
    sysreg.write(&r, sysreg.sysm.faultmask, 0b10, 0);
    try std.testing.expectEqual(@as(u32, 0), r.faultmask);
    sysreg.write(&r, sysreg.sysm.faultmask, 0b10, 1);
    try std.testing.expectEqual(@as(u32, 0), r.faultmask);
}

test "CONTROL: SPSEL changes from thread mode only, and switches SP" {
    var r: test_Regs = .{ .msp = 0x2000_1000, .psp = 0x2000_2000 };
    sysreg.write(&r, sysreg.sysm.control, 0b10, 0xFFFF_FFF2);
    try std.testing.expectEqual(@as(u32, 0xF2), r.control);
    try std.testing.expectEqual(@as(u32, 0x2000_2000), r.sp());
    r.xpsr = 0x0F; // SysTick handler
    sysreg.write(&r, sysreg.sysm.control, 0b10, 0x5);
    try std.testing.expectEqual(@as(u32, 0x7), r.control);
}

test "CONTROL PACBTI enables are writable only by privileged code" {
    const pacbti = test_regs.control_bits.pac_en | test_regs.control_bits.bti_en |
        test_regs.control_bits.upac_en | test_regs.control_bits.ubti_en;
    var r: test_Regs = .{};
    sysreg.write(&r, sysreg.sysm.control, 0b10, pacbti);
    try std.testing.expectEqual(pacbti, sysreg.read(&r, sysreg.sysm.control));

    r.control |= test_regs.control_bits.npriv;
    sysreg.write(&r, sysreg.sysm.control, 0b10, 0);
    try std.testing.expectEqual(pacbti | test_regs.control_bits.npriv, r.control);
}

test "MSPLIM and PSPLIM keep bits 31:3 and are privileged only" {
    var r: test_Regs = .{};
    sysreg.write(&r, sysreg.sysm.msplim, 0b10, 0x2200_0107);
    sysreg.write(&r, sysreg.sysm.psplim, 0b10, 0x2210_000C);
    try std.testing.expectEqual(@as(u32, 0x2200_0100), sysreg.read(&r, sysreg.sysm.msplim));
    try std.testing.expectEqual(@as(u32, 0x2210_0008), sysreg.read(&r, sysreg.sysm.psplim));
    r.control = test_regs.control_bits.npriv;
    sysreg.write(&r, sysreg.sysm.psplim, 0b10, 0x2300_0000);
    try std.testing.expectEqual(@as(u32, 0x2210_0008), r.psplim);
    try std.testing.expectEqual(@as(u32, 0), sysreg.read(&r, sysreg.sysm.psplim));
}

test "the eight PAC key system registers are privileged read-write words" {
    var r: test_Regs = .{};
    sysreg.write(&r, 0x20, 0b10, 0x1122_3344);
    sysreg.write(&r, 0x23, 0b10, 0x5566_7788);
    sysreg.write(&r, 0x24, 0b10, 0xAABB_CCDD);
    try std.testing.expectEqual(@as(u32, 0x1122_3344), sysreg.read(&r, 0x20));
    try std.testing.expectEqual(@as(u32, 0x5566_7788), r.pac_key_p[3]);
    try std.testing.expectEqual(@as(u32, 0xAABB_CCDD), r.pac_key_u[0]);
    r.control = test_regs.control_bits.npriv;
    sysreg.write(&r, 0x20, 0b10, 0xFFFF_FFFF);
    try std.testing.expectEqual(@as(u32, 0x1122_3344), r.pac_key_p[0]);
    try std.testing.expectEqual(@as(u32, 0), sysreg.read(&r, 0x20));
}
