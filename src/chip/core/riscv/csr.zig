//! Machine-mode CSR register file and trap/interrupt helpers for RV32IMC
//! (RA8EMU-1466).
const std = @import("std");

/// Standard Machine-mode CSR addresses (RISC-V Privileged Spec).
pub const addr = struct {
    pub const mstatus: u12 = 0x300;
    const misa: u12 = 0x301;
    pub const mie: u12 = 0x304;
    pub const mtvec: u12 = 0x305;
    pub const mscratch: u12 = 0x340;
    pub const mepc: u12 = 0x341;
    pub const mcause: u12 = 0x342;
    pub const mtval: u12 = 0x343;
    pub const mip: u12 = 0x344;
    pub const mcycle: u12 = 0xB00;
    pub const minstret: u12 = 0xB02;
    const mcycleh: u12 = 0xB80;
    const minstreth: u12 = 0xB82;
    const mvendorid: u12 = 0xF11;
    const marchid: u12 = 0xF12;
    const mimpid: u12 = 0xF13;
    const mhartid: u12 = 0xF14;
};

/// MSTATUS bit masks.
pub const mstatus_bits = struct {
    pub const mie: u32 = 1 << 3;
    const mpie: u32 = 1 << 7;
    pub const mpp_shift: u5 = 11;
    pub const mpp_mask: u32 = 0b11 << 11;
    pub const mpp_machine: u32 = 0b11 << 11;
};

/// MIE / MIP bit masks (software, timer, external).
pub const irq_bits = struct {
    pub const msip: u32 = 1 << 3;
    pub const mtip: u32 = 1 << 7;
    pub const meip: u32 = 1 << 11;
    const valid_mask: u32 = msip | mtip | meip;
};

/// Exception and interrupt `mcause` codes.
pub const cause = struct {
    const interrupt_bit: u32 = 0x8000_0000;
    pub const insn_misaligned: u32 = 0;
    pub const insn_access_fault: u32 = 1;
    pub const illegal_insn: u32 = 2;
    pub const breakpoint: u32 = 3;
    pub const load_misaligned: u32 = 4;
    pub const load_access_fault: u32 = 5;
    pub const store_misaligned: u32 = 6;
    pub const store_access_fault: u32 = 7;
    pub const ecall_m: u32 = 11;
    const irq_software: u32 = interrupt_bit | 3;
    const irq_timer: u32 = interrupt_bit | 7;
    const irq_external: u32 = interrupt_bit | 11;
};

/// MISA value advertising XLEN=32 (MXL=1) + I (bit 8) + M (bit 12) + C (bit 2).
const misa_rv32imc: u32 = (1 << 30) | (1 << 12) | (1 << 8) | (1 << 2);

const CsrError = error{
    IllegalCsr,
    ReadOnly,
};

pub const CsrFile = struct {
    mstatus: u32 = mstatus_bits.mpp_machine,
    mie: u32 = 0,
    mtvec: u32 = 0,
    mscratch: u32 = 0,
    mepc: u32 = 0,
    mcause: u32 = 0,
    mtval: u32 = 0,
    mip: u32 = 0,
    mcycle: u64 = 0,
    minstret: u64 = 0,
    mhartid: u32 = 0,

    pub fn read(self: CsrFile, csr_addr: u12) CsrError!u32 {
        return switch (csr_addr) {
            addr.mstatus => self.mstatus,
            addr.misa => misa_rv32imc,
            addr.mie => self.mie,
            addr.mtvec => self.mtvec,
            addr.mscratch => self.mscratch,
            addr.mepc => self.mepc,
            addr.mcause => self.mcause,
            addr.mtval => self.mtval,
            addr.mip => self.mip,
            addr.mcycle => @truncate(self.mcycle),
            addr.mcycleh => @truncate(self.mcycle >> 32),
            addr.minstret => @truncate(self.minstret),
            addr.minstreth => @truncate(self.minstret >> 32),
            addr.mvendorid => 0,
            addr.marchid => 0,
            addr.mimpid => 1,
            addr.mhartid => self.mhartid,
            else => error.IllegalCsr,
        };
    }

    pub fn write(self: *CsrFile, csr_addr: u12, value: u32) CsrError!void {
        if ((csr_addr >> 10) == 0b11) return error.ReadOnly;
        switch (csr_addr) {
            addr.mstatus => self.mstatus = (value & (mstatus_bits.mie | mstatus_bits.mpie)) |
                mstatus_bits.mpp_machine,
            addr.misa => {}, // WARL: RV32IMC capabilities are fixed.
            addr.mie => self.mie = value & irq_bits.valid_mask,
            addr.mtvec => self.mtvec = value & ~@as(u32, 0b10), // mode 0 (direct) or 1 (vectored)
            addr.mscratch => self.mscratch = value,
            addr.mepc => self.mepc = value & ~@as(u32, 1), // IALIGN=16 for RV32C
            addr.mcause => self.mcause = value,
            addr.mtval => self.mtval = value,
            addr.mip => self.mip = (self.mip & ~irq_bits.msip) | (value & irq_bits.msip),
            addr.mcycle => self.mcycle = (self.mcycle & 0xFFFF_FFFF_0000_0000) | value,
            addr.mcycleh => self.mcycle = (self.mcycle & 0x0000_0000_FFFF_FFFF) | (@as(u64, value) << 32),
            addr.minstret => self.minstret = (self.minstret & 0xFFFF_FFFF_0000_0000) | value,
            addr.minstreth => self.minstret = (self.minstret & 0x0000_0000_FFFF_FFFF) | (@as(u64, value) << 32),
            else => return error.IllegalCsr,
        }
    }

    /// Return the highest-priority enabled pending interrupt cause, or null.
    /// Priority per RISC-V spec: MEI > MSI > MTI.
    pub fn pendingInterrupt(self: CsrFile) ?u32 {
        if ((self.mstatus & mstatus_bits.mie) == 0) return null;
        return self.pendingUnmasked();
    }

    /// Pending interrupt ignoring global MSTATUS.MIE (used to wake WFI).
    pub fn pendingUnmasked(self: CsrFile) ?u32 {
        const active = self.mie & self.mip;
        if ((active & irq_bits.meip) != 0) return cause.irq_external;
        if ((active & irq_bits.msip) != 0) return cause.irq_software;
        if ((active & irq_bits.mtip) != 0) return cause.irq_timer;
        return null;
    }

    /// Enter M-mode trap saving `pc`, `trap_cause`, and `tval`; returns target PC.
    pub fn enterTrap(self: *CsrFile, pc: u32, trap_cause: u32, tval: u32) u32 {
        self.mepc = pc & ~@as(u32, 1);
        self.mcause = trap_cause;
        self.mtval = tval;
        const prev_mie = (self.mstatus & mstatus_bits.mie) != 0;
        self.mstatus &= ~(mstatus_bits.mie | mstatus_bits.mpie);
        if (prev_mie) self.mstatus |= mstatus_bits.mpie;
        self.mstatus |= mstatus_bits.mpp_machine;

        const base = self.mtvec & ~@as(u32, 0b11);
        const vectored = (self.mtvec & 0b11) == 1;
        const is_irq = (trap_cause & cause.interrupt_bit) != 0;
        if (vectored and is_irq) {
            const code = trap_cause & 0x7FFF_FFFF;
            return base +% (code *% 4);
        }
        return base;
    }

    /// Execute MRET restoring MIE from MPIE and returning `mepc`.
    pub fn mret(self: *CsrFile) u32 {
        const prev_mpie = (self.mstatus & mstatus_bits.mpie) != 0;
        self.mstatus &= ~mstatus_bits.mie;
        if (prev_mpie) self.mstatus |= mstatus_bits.mie;
        self.mstatus |= mstatus_bits.mpie;
        self.mstatus |= mstatus_bits.mpp_machine;
        return self.mepc;
    }
};

test "CSR file reports RV32IMC misa and rejects read-only writes" {
    var csrs: CsrFile = .{};
    try std.testing.expectEqual(misa_rv32imc, try csrs.read(addr.misa));
    try std.testing.expectError(error.ReadOnly, csrs.write(addr.mhartid, 5));
    try std.testing.expectError(error.IllegalCsr, csrs.read(0x999));
}

test "enterTrap and mret preserve MIE/MPIE and compute vectored IRQ address" {
    var csrs: CsrFile = .{};
    try csrs.write(addr.mtvec, 0x4080_0101); // vectored at 0x4080_0100
    try csrs.write(addr.mstatus, mstatus_bits.mie);
    try csrs.write(addr.mie, irq_bits.mtip);
    csrs.mip |= irq_bits.mtip;

    try std.testing.expectEqual(@as(?u32, cause.irq_timer), csrs.pendingInterrupt());
    const handler = csrs.enterTrap(0x4080_0042, cause.irq_timer, 0);
    try std.testing.expectEqual(@as(u32, 0x4080_0100 + 7 * 4), handler);
    try std.testing.expectEqual(@as(u32, 0), csrs.mstatus & mstatus_bits.mie);
    try std.testing.expect((csrs.mstatus & mstatus_bits.mpie) != 0);

    const ret_pc = csrs.mret();
    try std.testing.expectEqual(@as(u32, 0x4080_0042), ret_pc);
    try std.testing.expect((csrs.mstatus & mstatus_bits.mie) != 0);
}

test "writing mip preserves externally driven MTIP and MEIP bits" {
    var csrs: CsrFile = .{};
    csrs.mip = irq_bits.mtip | irq_bits.meip;
    try csrs.write(addr.mip, irq_bits.msip);
    try std.testing.expectEqual(irq_bits.msip | irq_bits.mtip | irq_bits.meip, csrs.mip);
    try csrs.write(addr.mip, 0);
    try std.testing.expectEqual(irq_bits.mtip | irq_bits.meip, csrs.mip);
}

test "enterTrap vectored IRQ wraps high cause codes without overflow" {
    var csrs: CsrFile = .{};
    try csrs.write(addr.mtvec, 0x4080_0101);
    const handler = csrs.enterTrap(0x4080_0000, 0xC000_0001, 0);
    try std.testing.expectEqual(@as(u32, 0x4080_0104), handler);
}
