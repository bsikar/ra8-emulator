//! Covers src/chip/periph/mram/arc.zig and the MACI anti-rollback counter
//! commands in src/chip/periph/mram/mram.zig.
const std = @import("std");
const ra8 = @import("ra8");

const arc = ra8.chip.periph.mram.arc;
const maci = ra8.chip.periph.maci;
const mram = ra8.chip.periph.mram;
const store_memory = @import("../store_memory.zig");

const enter_pe: u32 = mram.field.key | mram.field.mentry;
const leave_pe: u32 = mram.field.key;

fn reg(offset: u32) u32 {
    return mram.regs.base + offset;
}

fn programOtp(unit: *mram.Mram, target: u32, halfwords: []const u16) void {
    unit.write(reg(mram.regs.off_mentryr), 4, enter_pe);
    unit.write(reg(mram.regs.off_msaddr), 4, target);
    unit.commandWrite(1, maci.opcode.program);
    unit.commandWrite(1, @intCast(halfwords.len));
    for (halfwords) |word| {
        unit.commandWrite(2, word);
    }
    unit.commandWrite(1, maci.opcode.final);
}

fn arcCmd(unit: *mram.Mram, sel: u8, opcode: u8) void {
    unit.write(reg(mram.regs.off_mentryr), 4, enter_pe);
    unit.write(reg(mram.regs.off_mcntselr), 1, sel);
    unit.commandWrite(1, opcode);
    unit.commandWrite(1, maci.opcode.final);
}

test "ARC_SEC starts blank at zero and advances monotonically one bit per command" {
    const core = try store_memory.open();
    defer store_memory.close(core);
    var bus = ra8.chip.periph.registry.Bus.init(std.testing.allocator);
    defer bus.deinit();
    var unit = mram.Mram.init(std.testing.allocator);
    defer unit.deinit();
    try unit.attach(&bus, core);

    try std.testing.expectEqual(@as(u32, 0), try core.readWord(arc.window.sec_addr));
    try std.testing.expectEqual(@as(u32, 0), try core.readWord(arc.window.sec_addr + 4));

    arcCmd(&unit, arc.sel_sec, maci.opcode.increment_counter);
    try std.testing.expectEqual(@as(u64, 0b001), unit.counters.sec);
    try std.testing.expectEqual(@as(u32, 1), unit.counters.secCount());
    try std.testing.expectEqual(@as(u32, 1), try core.readWord(arc.window.sec_addr));

    arcCmd(&unit, arc.sel_sec, maci.opcode.increment_counter);
    try std.testing.expectEqual(@as(u64, 0b011), unit.counters.sec);
    try std.testing.expectEqual(@as(u32, 2), unit.counters.secCount());
    try std.testing.expectEqual(@as(u32, 3), try core.readWord(arc.window.sec_addr));

    arcCmd(&unit, arc.sel_sec, maci.opcode.read_counter);
    try std.testing.expectEqual(@as(u32, 3), unit.read(reg(mram.regs.off_mcntdtr0), 4));
    try std.testing.expectEqual(@as(u32, 0), unit.read(reg(mram.regs.off_mcntdtr1), 4));

    // MCNTDTR0/1 are read-only; firmware cannot forge counter readback.
    unit.write(reg(mram.regs.off_mcntdtr0), 4, 0);
    try std.testing.expectEqual(@as(u32, 1), unit.read_only);
    try std.testing.expectEqual(@as(u32, 3), unit.read(reg(mram.regs.off_mcntdtr0), 4));
}

test "ARC_SEC saturates at 64 bits without error" {
    var unit = mram.Mram.init(std.testing.allocator);
    defer unit.deinit();
    unit.counters.sec = std.math.maxInt(u64) >> 1;

    arcCmd(&unit, arc.sel_sec, maci.opcode.increment_counter);
    try std.testing.expectEqual(std.math.maxInt(u64), unit.counters.sec);
    try std.testing.expect(!unit.locked);

    arcCmd(&unit, arc.sel_sec, maci.opcode.increment_counter);
    try std.testing.expectEqual(std.math.maxInt(u64), unit.counters.sec);
    try std.testing.expect(!unit.locked);
    try std.testing.expectEqual(mram.field.mrdy, unit.read(reg(mram.regs.off_mstatr), 4));
}

test "ARCLS lock bits permanently block further increments with ILGCOMERR" {
    var unit = mram.Mram.init(std.testing.allocator);
    defer unit.deinit();

    // Clear ARCS_LK (bit 0 at 0x02E1_7930) while leaving ARCCS blank (0xFFFF).
    programOtp(&unit, arc.arcls_addr, &[_]u16{ 0xFFFE, 0xFFFF, 0xFFFF, 0xFFFF, 0xFFFF, 0xFFFF, 0xFFFF, 0xFFFF });
    try std.testing.expect(!unit.locked);

    arcCmd(&unit, arc.sel_sec, maci.opcode.increment_counter);
    try std.testing.expect(unit.locked);
    try std.testing.expectEqual(@as(u64, 0), unit.counters.sec);
    try std.testing.expect(unit.read(reg(mram.regs.off_mstatr), 4) & mram.field.ilgcomerr != 0);
    try std.testing.expect(unit.read(reg(mram.regs.off_mastat), 4) & mram.field.cmdlk != 0);
}

test "ARCCS controls ARC_NSEC disabled, 4x64, and 1x256 configurations" {
    var unit = mram.Mram.init(std.testing.allocator);
    defer unit.deinit();

    // Blank ARCCS (0xFFFF -> CNF_ARCNS=11b) disables ARC_NSEC.
    arcCmd(&unit, arc.sel_nsec_base, maci.opcode.increment_counter);
    try std.testing.expect(unit.locked);
    try std.testing.expectEqual(@as(u64, 0), unit.counters.nsec[0]);
    unit.commandWrite(1, maci.opcode.status_clear);

    // Configure 1x256 mode (CNF_ARCNS=01b -> 0xFFFD at 0x02E1_7932).
    programOtp(&unit, arc.arcls_addr, &[_]u16{ 0xFFFF, 0xFFFD, 0xFFFF, 0xFFFF, 0xFFFF, 0xFFFF, 0xFFFF, 0xFFFF });
    unit.counters.nsec[0] = std.math.maxInt(u64);
    arcCmd(&unit, arc.sel_nsec_base, maci.opcode.increment_counter);
    try std.testing.expect(!unit.locked);
    try std.testing.expectEqual(@as(u64, 1), unit.counters.nsec[1]);
    try std.testing.expectEqual(@as(u32, 65), unit.counters.nsecCount(0, 0xFFFD));

    // Read upper slice [127:64] via MCNTSELR = 101b (5).
    arcCmd(&unit, arc.sel_nsec_base + 1, maci.opcode.read_counter);
    try std.testing.expectEqual(@as(u32, 1), unit.read(reg(mram.regs.off_mcntdtr0), 4));
    try std.testing.expectEqual(@as(u32, 0), unit.read(reg(mram.regs.off_mcntdtr1), 4));
}

test "ARC_OEMBL increment requires an immediately preceding Read Counter" {
    var unit = mram.Mram.init(std.testing.allocator);
    defer unit.deinit();

    arcCmd(&unit, arc.sel_oembl, maci.opcode.increment_counter);
    try std.testing.expect(unit.locked);
    try std.testing.expectEqual(@as(u64, 0), unit.counters.oembl);
    unit.commandWrite(1, maci.opcode.status_clear);

    arcCmd(&unit, arc.sel_oembl, maci.opcode.read_counter);
    try std.testing.expect(!unit.locked);
    arcCmd(&unit, arc.sel_oembl, maci.opcode.increment_counter);
    try std.testing.expect(!unit.locked);
    try std.testing.expectEqual(@as(u64, 1), unit.counters.oembl);

    // A second increment without another preceding Read Counter is rejected.
    arcCmd(&unit, arc.sel_oembl, maci.opcode.increment_counter);
    try std.testing.expect(unit.locked);
    try std.testing.expectEqual(@as(u64, 1), unit.counters.oembl);
}

test "partial or interrupted counter updates leave counter consistent with silicon write granularity" {
    var unit = mram.Mram.init(std.testing.allocator);
    defer unit.deinit();

    // Advance once to version 1.
    arcCmd(&unit, arc.sel_sec, maci.opcode.increment_counter);
    try std.testing.expectEqual(@as(u32, 1), unit.counters.secCount());

    // Start an increment command (0x35) without 0xD0, then interrupt with Forced Stop (0xB3).
    unit.write(reg(mram.regs.off_mcntselr), 1, arc.sel_sec);
    unit.commandWrite(1, maci.opcode.increment_counter);
    unit.commandWrite(1, maci.opcode.forced_stop);
    try std.testing.expectEqual(@as(u32, 1), unit.counters.secCount());
    try std.testing.expect(!unit.locked);

    // Start an increment command and hit MCU reset before 0xD0 arrives: counter stays at 1.
    unit.write(reg(mram.regs.off_mcntselr), 1, arc.sel_sec);
    unit.commandWrite(1, maci.opcode.increment_counter);
    unit.resetController();
    try std.testing.expectEqual(@as(u32, 1), unit.counters.secCount());
    try std.testing.expectEqual(@as(u32, 0), unit.read(reg(mram.regs.off_mentryr), 4));

    // A multi-step advance (v1 -> v3) executes one hardware increment per bit; an
    // interruption after step 1 leaves an honest monotonic intermediate floor (2),
    // never retreating below 1 and never fabricating multi-command atomicity.
    arcCmd(&unit, arc.sel_sec, maci.opcode.increment_counter);
    unit.write(reg(mram.regs.off_mentryr), 4, leave_pe);
    unit.resetController();
    try std.testing.expectEqual(@as(u32, 2), unit.counters.secCount());
    try std.testing.expectEqual(@as(u64, 0b11), unit.counters.sec);
}
