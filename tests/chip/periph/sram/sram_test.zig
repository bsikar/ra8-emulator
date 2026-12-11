//! Covers src/chip/periph/sram/sram.zig and syndrome.zig.
const std = @import("std");
const ra8 = @import("ra8");
const sram = ra8.chip.periph.sram;
const Store = ra8.chip.core.cpu.memory.store.Store;
const memmap = ra8.chip.core.memmap;

const esr = sram.win_base + sram.off_esr;
const esclr = sram.win_base + sram.off_esclr;

fn unit() sram.Sram {
    var block = sram.Sram.init();
    unlock(&block);
    return block;
}

fn unlock(block: *sram.Sram) void {
    block.write(sram.win_base + sram.protection.off.prcr_s, 2, sram.protection.key.unlock);
}

fn relock(block: *sram.Sram) void {
    block.write(sram.win_base + sram.protection.off.prcr_s, 2, sram.protection.key.lock);
}

fn runBypassSelfTest(block: *sram.Sram, store: *Store, bank: usize, bank_offset: u32, flip_mask: u8) !void {
    const bank_base: u32 = memmap.sram_base + @as(u32, @intCast(bank)) * 0x0008_0000;
    const addr: u32 = bank_base + bank_offset;
    const cr = sram.crAddress(bank);

    block.write(sram.eccrgnAddress(bank), 1, 1);
    block.write(cr, 1, sram.phase.write);
    var zeros: [8]u8 = @splat(0);
    try store.write(.cpu0, addr, zeros[0..4]);
    try store.write(.cpu0, addr + 4, zeros[4..8]);

    block.write(cr, 1, sram.phase.bypass);
    var syn_bytes: [4]u8 = @splat(0);
    try store.read(.cpu0, addr, &syn_bytes);
    const flipped: u32 = (@as(u32, syn_bytes[0]) ^ flip_mask) & 0xFF;
    var write_bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &write_bytes, flipped, .little);
    try store.write(.cpu0, addr, &write_bytes);

    block.write(cr, 1, sram.phase.verify);
    var verify_lo: [4]u8 = undefined;
    var verify_hi: [4]u8 = undefined;
    try store.read(.cpu0, addr, &verify_lo);
    try store.read(.cpu0, addr + 4, &verify_hi);
}

test "a fresh controller has no errors and nothing to report" {
    var block = sram.Sram.init();
    try std.testing.expectEqual(@as(u32, 0), block.read(esr, 2));
    try std.testing.expect(block.quiet());
    try std.testing.expect(!block.active_hook);
}

test "SRAMCRn 0x08 -> 0x80 -> 0x1C without bypass syndrome flip latches nothing" {
    var block = unit();
    const cr = sram.crAddress(1);
    block.write(sram.eccrgnAddress(1), 1, 1);
    block.write(cr, 1, sram.phase.write);
    block.write(cr, 1, sram.phase.bypass);
    block.write(cr, 1, sram.phase.verify);
    try std.testing.expectEqual(@as(u32, 0), block.read(esr, 2));
    try std.testing.expectEqual(@as(u32, 0), block.latches);
}

test "1-bit bypass syndrome flip latches only the corrected slot and exact fault offset" {
    var block = unit();
    var store = try Store.init(null);
    defer store.deinit();
    store.sram_ecc = block.memoryHook();

    try runBypassSelfTest(&block, &store, 2, 0x40, 0x01);
    try std.testing.expect(block.flagged(2, .corrected));
    try std.testing.expect(!block.flagged(2, .uncorrectable));
    try std.testing.expectEqual(@as(u32, 1), block.latches);
    try std.testing.expectEqual(@as(u32, sram.bit(2, .corrected)), block.read(esr, 2));
    try std.testing.expectEqual(@as(u32, 0x0010_0040), block.read(sram.earAddress(2, .corrected), 4));
    try std.testing.expectEqual(@as(u32, 0), block.read(sram.earAddress(2, .uncorrectable), 4));
}

test "2-bit bypass syndrome flip latches only the uncorrectable slot and exact fault offset" {
    var block = unit();
    var store = try Store.init(null);
    defer store.deinit();
    store.sram_ecc = block.memoryHook();

    try runBypassSelfTest(&block, &store, 2, 0x80, 0x03);
    try std.testing.expect(!block.flagged(2, .corrected));
    try std.testing.expect(block.flagged(2, .uncorrectable));
    try std.testing.expectEqual(@as(u32, 1), block.latches);
    try std.testing.expectEqual(@as(u32, sram.bit(2, .uncorrectable)), block.read(esr, 2));
    try std.testing.expectEqual(@as(u32, 0), block.read(sram.earAddress(2, .corrected), 4));
    try std.testing.expectEqual(@as(u32, 0x0010_0080), block.read(sram.earAddress(2, .uncorrectable), 4));
}

test "64-bit two-beat STRD in bypass mode clobbers the flipped syndrome and catches nothing" {
    var block = unit();
    var store = try Store.init(null);
    defer store.deinit();
    store.sram_ecc = block.memoryHook();

    const addr: u32 = memmap.sram_base + 0x0010_0000;
    const cr = sram.crAddress(2);
    block.write(sram.eccrgnAddress(2), 1, 1);
    block.write(cr, 1, sram.phase.write);
    const z4 = [_]u8{ 0, 0, 0, 0 };
    try store.write(.cpu0, addr, &z4);
    try store.write(.cpu0, addr + 4, &z4);

    block.write(cr, 1, sram.phase.bypass);
    const flipped = [_]u8{ 0x01, 0, 0, 0 };
    // Beat 1 writes flipped syndrome; beat 2 (upper 32 bits = 0) clobbers it.
    try store.write(.cpu0, addr, &flipped);
    try store.write(.cpu0, addr + 4, &z4);

    block.write(cr, 1, sram.phase.verify);
    var out: [4]u8 = undefined;
    try store.read(.cpu0, addr, &out);
    try std.testing.expectEqual(@as(u32, 0), block.read(esr, 2));
}

test "bypass mode writes modify only the syndrome and preserve SRAM data" {
    var block = unit();
    var store = try Store.init(null);
    defer store.deinit();
    store.sram_ecc = block.memoryHook();

    const addr: u32 = memmap.sram_base + 0x0008_0010;
    const cr = sram.crAddress(1);
    block.write(sram.eccrgnAddress(1), 1, 1);
    block.write(cr, 1, sram.phase.write);
    const payload = [_]u8{ 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88 };
    try store.write(.cpu0, addr, payload[0..4]);
    try store.write(.cpu0, addr + 4, payload[4..8]);

    block.write(cr, 1, sram.phase.bypass);
    var syn: [4]u8 = undefined;
    try store.read(.cpu0, addr, &syn);
    const expected_syn = sram.syndrome.compute(&payload);
    try std.testing.expectEqual(@as(u8, expected_syn), syn[0]);
    const corrupt = [_]u8{ expected_syn ^ 0x01, 0, 0, 0 };
    try store.write(.cpu0, addr, &corrupt);

    block.write(cr, 1, sram.phase.verify);
    var back: [8]u8 = undefined;
    try store.read(.cpu0, addr, back[0..4]);
    try store.read(.cpu0, addr + 4, back[4..8]);
    try std.testing.expectEqualSlices(u8, &payload, &back);
    try std.testing.expect(block.flagged(1, .corrected));
    try std.testing.expect(!block.flagged(1, .uncorrectable));
}

test "E1STSEN clear suppresses 1-bit latch while 2-bit still latches" {
    var block = unit();
    var store = try Store.init(null);
    defer store.deinit();
    store.sram_ecc = block.memoryHook();

    const addr: u32 = memmap.sram_base + 0x0010_0000;
    const cr = sram.crAddress(2);
    block.write(sram.eccrgnAddress(2), 1, 1);
    block.write(cr, 1, sram.phase.write);
    const z4 = [_]u8{ 0, 0, 0, 0 };
    try store.write(.cpu0, addr, &z4);
    try store.write(.cpu0, addr + 4, &z4);

    block.write(cr, 1, sram.phase.bypass);
    const flip1 = [_]u8{ 0x01, 0, 0, 0 };
    try store.write(.cpu0, addr, &flip1);
    // ECCMOD=11 with E1STSEN=0 (0x0C).
    block.write(cr, 1, sram.cr.eccmod_with_chk);
    var out: [4]u8 = undefined;
    try store.read(.cpu0, addr, &out);
    try std.testing.expectEqual(@as(u32, 0), block.read(esr, 2));

    // Flip 2 bits -> latches even with E1STSEN=0.
    block.write(cr, 1, sram.phase.bypass);
    const flip2 = [_]u8{ 0x03, 0, 0, 0 };
    try store.write(.cpu0, addr, &flip2);
    block.write(cr, 1, sram.cr.eccmod_with_chk);
    try store.read(.cpu0, addr, &out);
    try std.testing.expect(block.flagged(2, .uncorrectable));
}

test "a store to SRAMESR raises nothing and is counted" {
    var block = unit();
    block.write(esr, 2, 0x0003);
    try std.testing.expectEqual(@as(u32, 0), block.read(esr, 2));
    try std.testing.expectEqual(@as(u32, 2), block.faked);
    try std.testing.expect(!block.quiet());
}

test "a store of bits already set is not counted as faked" {
    var block = unit();
    block.inject(0, .corrected);
    block.write(esr, 2, block.esr);
    try std.testing.expectEqual(@as(u32, 0), block.faked);
}

test "SRAMESCLR clears only the slots its mask names, address included" {
    var block = unit();
    block.inject(1, .corrected);
    block.inject(1, .uncorrectable);
    block.write(esclr, 2, sram.bit(1, .corrected));
    try std.testing.expect(!block.flagged(1, .corrected));
    try std.testing.expect(block.flagged(1, .uncorrectable));
    try std.testing.expectEqual(@as(u32, 0), block.read(sram.earAddress(1, .corrected), 4));
    try std.testing.expectEqual(
        @as(u32, 0x0008_0000),
        block.read(sram.earAddress(1, .uncorrectable), 4),
    );
}

test "SRAMESCLR reads back zero: it is a clear, not a register" {
    var block = unit();
    block.write(esclr, 2, 0xFFFF);
    try std.testing.expectEqual(@as(u32, 0), block.read(esclr, 4));
}

test "a byte store to SRAMCR1 leaves the neighbouring bytes alone" {
    var block = unit();
    const cr1 = sram.crAddress(1);
    block.write(cr1, 4, 0x5A5A_5A00);
    block.write(cr1, 1, sram.phase.write);
    try std.testing.expectEqual(@as(u32, 0x5A5A_5A08), block.read(cr1, 4));
    try std.testing.expectEqual(@as(u32, sram.phase.write), block.read(cr1, 1));
}

test "the uninterpreted registers read back exactly what was written" {
    var block = unit();
    const prcr = sram.win_base;
    block.write(prcr, 4, 0x7800_0001);
    try std.testing.expectEqual(@as(u32, 0x7800_0001), block.read(prcr, 4));
    try std.testing.expectEqual(@as(u32, 0x0001), block.read(prcr, 2));
}

test "inject is the seam a real fault source comes in through" {
    var block = unit();
    block.inject(0, .uncorrectable);
    try std.testing.expect(block.flagged(0, .uncorrectable));
    try std.testing.expect(!block.flagged(0, .corrected));
    try std.testing.expectEqual(@as(u32, 1), block.latches);
}

test "an access past the window is ignored" {
    var block = sram.Sram.init();
    block.write(sram.win_base + sram.win_span, 4, 0xFFFF_FFFF);
    try std.testing.expectEqual(@as(u32, 0), block.read(sram.win_base + sram.win_span, 4));
    try std.testing.expect(block.quiet());
}

test "a locked controller refuses configuration writes" {
    var block = sram.Sram.init();
    const cr = sram.crAddress(1);
    block.write(cr, 1, sram.phase.write);
    block.write(cr, 1, sram.phase.bypass);
    block.write(cr, 1, sram.phase.verify);
    try std.testing.expectEqual(@as(u32, 0), block.latches);
    try std.testing.expectEqual(@as(u32, 3), block.lock.blocked);
    try std.testing.expectEqual(@as(u32, 0), block.read(cr, 1));
}

test "the driver unlock, write, re-lock gets a phase through" {
    var block = sram.Sram.init();
    const cr = sram.crAddress(0);
    unlock(&block);
    block.write(cr, 1, sram.phase.write);
    relock(&block);
    try std.testing.expectEqual(@as(u32, sram.phase.write), block.read(cr, 1));
    block.write(cr, 1, sram.phase.bypass);
    try std.testing.expectEqual(@as(u32, sram.phase.write), block.read(cr, 1));
    try std.testing.expectEqual(@as(u32, 1), block.lock.blocked);
}

test "a wrong key does not open the controller" {
    var block = sram.Sram.init();
    block.write(sram.win_base + sram.protection.off.prcr_s, 2, 0x0001);
    block.write(sram.crAddress(2), 1, sram.phase.write);
    try std.testing.expectEqual(@as(u32, 0), block.read(sram.crAddress(2), 1));
    try std.testing.expectEqual(@as(u32, 1), block.lock.ignored);
}

test "the error side of the block answers with the controller locked" {
    var block = sram.Sram.init();
    block.inject(1, .uncorrectable);
    try std.testing.expect(block.flagged(1, .uncorrectable));
    block.write(esclr, 2, sram.bit(1, .uncorrectable));
    try std.testing.expect(!block.flagged(1, .uncorrectable));
    try std.testing.expectEqual(@as(u32, 0), block.lock.blocked);
}
