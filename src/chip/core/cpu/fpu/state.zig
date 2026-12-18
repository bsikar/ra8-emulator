//! The floating-point state a core carries: the S/D register bank, FPSCR,
//! and the MVE predication register VPR, which Armv8.1-M keeps in the FP
//! context so it is stacked and lazily preserved with the rest. The FPU semantics stay pure functions over these
//! values; the
//! instruction groups read operands from here and write results back.
const std = @import("std");

const Bank = @import("bank.zig").Bank;
const Context = @import("context.zig").Context;
const Fpscr = @import("fpscr.zig").Fpscr;
const Vpr = @import("../mve/predicate.zig").Vpr;

const chip_root = @import("../../../root.zig");

pub const State = struct {
    bank: Bank = .{},
    fpscr: Fpscr = .{},
    vpr: Vpr = .{},
    /// FPCCR, FPCAR and FPDSCR.
    context: Context = .{},
    /// CPACR as software last wrote it (RA8EMU-353); only CP10 and CP11 are
    /// implemented. Reset leaves the FPU off. fpu/cpacr.zig decides access.
    cpacr: u32 = 0,
};

test "a fresh state has a zero bank and the reset FPSCR" {
    const s: State = .{};
    for (s.bank.s) |word| {
        try std.testing.expectEqual(@as(u32, 0), word);
    }
    const reset: chip_root.core.cpu.fpu.fpscr.Fpscr = .{};
    try std.testing.expectEqual(@as(u32, @bitCast(reset)), @as(u32, @bitCast(s.fpscr)));
}
