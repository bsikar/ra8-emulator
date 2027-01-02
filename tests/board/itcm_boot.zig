//! End-to-end RA8D2 ITCM reset-enable, `.sram_text` copy/execution, `ITCMCR.EN`
//! runtime gating, and snapshot round-trip regression tests (RA8EMU-1771).
const std = @import("std");

const ra8 = @import("ra8");

const Board = ra8.board.board.Board;
const BoardBus = ra8.chip.core.cpu.board_bus.BoardBus;
const boot = ra8.chip.core.cpu.boot;
const bus_fault = ra8.chip.periph.bus_fault;
const Cpu = ra8.chip.core.cpu.cpu.Cpu;
const Cpu0 = ra8.board.cpu0_store.Cpu0;
const elf = ra8.board.image.elf;
const memmap = ra8.chip.core.memmap;
const snapshot = ra8.board.snapshot;
const Store = ra8.chip.core.cpu.memory.store.Store;
const tcm = ra8.chip.periph.tcm;
const wiring = ra8.board.wiring;

const test_page: usize = 0x1000;
const mram_base: u32 = memmap.mram_base;
const stack_top: u32 = memmap.sram_base + 0x1000;
const result_addr: u32 = memmap.sram_base + 0x100;

fn putU16(buf: []u8, offset: usize, value: u16) void {
    std.mem.writeInt(u16, buf[offset..][0..2], value, .little);
}

fn putU32(buf: []u8, offset: usize, value: u32) void {
    std.mem.writeInt(u32, buf[offset..][0..4], value, .little);
}

/// Minimal RA8D2 ELF whose `Reset_Handler` copies a Thumb routine from MRAM into
/// ITCM (`0x0000_0000`), calls it via `BLX`, stores the returned sentinel to SRAM,
/// and loops at `B .` without writing `ITCMCR`.
fn sramTextElf() [test_page * 2]u8 {
    var file: [test_page * 2]u8 align(@alignOf(elf.Header)) = @splat(0);
    const head: *elf.Header = @ptrCast(@alignCast(&file[0]));
    head.* = .{
        .magic = .{ 0x7f, 'E', 'L', 'F' },
        .class = 1,
        .data = 1,
        .version = 1,
        .osabi = 0,
        .abiversion = 0,
        .pad = @splat(0),
        .e_type = 2,
        .e_machine = elf.em_arm,
        .e_version = 1,
        .e_entry = mram_base + 0x41,
        .e_phoff = @sizeOf(elf.Header),
        .e_shoff = 0,
        .e_flags = 0,
        .e_ehsize = @sizeOf(elf.Header),
        .e_phentsize = @sizeOf(elf.ProgramHeader),
        .e_phnum = 1,
        .e_shentsize = 0,
        .e_shnum = 0,
        .e_shstrndx = 0,
    };
    const ph: *elf.ProgramHeader = @ptrCast(@alignCast(&file[@sizeOf(elf.Header)]));
    ph.* = .{
        .p_type = elf.pt_load,
        .p_offset = test_page,
        .p_vaddr = mram_base,
        .p_paddr = mram_base,
        .p_filesz = 0x100,
        .p_memsz = 0x100,
        .p_flags = 5,
        .p_align = 4,
    };

    const seg = file[test_page..];
    // Vector table: MSP, Reset_Handler, HardFault, BusFault.
    putU32(seg, 0x00, stack_top);
    putU32(seg, 0x04, mram_base + 0x41);
    putU32(seg, 0x0C, mram_base + 0x91);
    putU32(seg, 0x14, mram_base + 0x91);

    // Reset_Handler at +0x40: copy 8 bytes from MRAM +0x80 to ITCM 0x0000_0000, call it, store result.
    putU16(seg, 0x40, 0x4805); // ldr r0, [pc, #20] -> 0x58 (mram_base + 0x80)
    putU16(seg, 0x42, 0x2200); // movs r2, #0
    putU16(seg, 0x44, 0x6801); // ldr r1, [r0, #0]
    putU16(seg, 0x46, 0x6011); // str r1, [r2, #0]
    putU16(seg, 0x48, 0x6841); // ldr r1, [r0, #4]
    putU16(seg, 0x4A, 0x6051); // str r1, [r2, #4]
    putU16(seg, 0x4C, 0x2301); // movs r3, #1 (Thumb entry at ITCM 0x0000_0000)
    putU16(seg, 0x4E, 0x4798); // blx r3
    putU16(seg, 0x50, 0x4C02); // ldr r4, [pc, #8] -> 0x5C (result_addr)
    putU16(seg, 0x52, 0x6020); // str r0, [r4, #0]
    putU16(seg, 0x54, 0xE7FE); // b .
    putU16(seg, 0x56, 0xBF00); // nop
    putU32(seg, 0x58, mram_base + 0x80);
    putU32(seg, 0x5C, result_addr);

    // .sram_text payload at +0x80: returns 0x53 in r0.
    putU16(seg, 0x80, 0x2042); // movs r0, #0x42
    putU16(seg, 0x82, 0x3011); // adds r0, #0x11
    putU16(seg, 0x84, 0x4770); // bx lr
    putU16(seg, 0x86, 0xBF00); // nop

    // Fault trap at +0x90: bkpt #1.
    putU16(seg, 0x90, 0xBE01);
    return file;
}

test "RA8D2 copies .sram_text to ITCM 0x0000_0000 and executes it out of reset without writing ITCMCR" {
    var board = Board.init(std.testing.allocator);
    defer board.deinit();
    var file = sramTextElf();
    var cpu0: Cpu0 = .{};
    defer cpu0.close();
    _ = try cpu0.attachStore(&board, try elf.Image.init(&file));

    const mem = cpu0.own();
    try std.testing.expectEqual(@as(u32, 0x41), try mem.readWord(memmap.memsysctl.itcmcr));
    try std.testing.expectEqual(@as(u32, 0x41), try mem.readWord(memmap.memsysctl.dtcmcr));

    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    var tally: bus_fault.Tally = .{};
    var final: ra8.chip.core.cpu.regs.Regs = undefined;
    var ran: u64 = 0;

    const status = try boot.runOnBoard(
        &out.writer,
        .{ .store = &cpu0.store.? },
        &board.bus,
        mram_base,
        64,
        &ran,
        .{
            .caches = &board.caches,
            .tcm = &board.tcm,
            .bus_errors = &tally,
            .final = &final,
        },
    );
    try std.testing.expectEqual(@as(u8, 0), status);
    try std.testing.expectEqual(mram_base + 0x54, final.pc);
    try std.testing.expectEqual(@as(u32, 0), try mem.readWord(memmap.scb.cfsr));
    try std.testing.expectEqual(@as(u32, 0), try mem.readWord(memmap.scb.hfsr));
    try std.testing.expectEqual(@as(u32, 0), tally.raised);
    try std.testing.expectEqual(@as(u32, 0), tally.escalated);
    try std.testing.expectEqual(@as(u32, 0x53), final.low[0]);
    try std.testing.expectEqual(@as(u32, 0x53), try mem.readWord(result_addr));
    try std.testing.expectEqual(@as(u32, 0x3011_2042), try mem.readWord(memmap.itcm_base));
    try std.testing.expectEqual(@as(u32, 0xBF00_4770), try mem.readWord(memmap.itcm_base + 4));
}

test "clearing ITCMCR.EN faults reads at 0x0000_0000 with BFAR=0 and AFSR.PPOISON, and re-enabling restores ITCM" {
    var store = try Store.init(null);
    defer store.deinit();
    var board = Board.init(std.testing.allocator);
    defer board.deinit();
    const guest: ra8.chip.core.cpu.memory.guest.Guest = .{ .store = &store };
    try wiring.attachBlocks(&board, guest);
    try wiring.primeWindows(&board, guest, wiring.cpu0Windows(&board));

    // Seed vector table + test code in MRAM and a Thumb sentinel routine in ITCM.
    const bus_handler: u32 = mram_base + 0x90;
    try guest.writeWord(mram_base, stack_top);
    try guest.writeWord(mram_base + 4, mram_base + 0x41);
    try guest.writeWord(mram_base + 5 * 4, bus_handler | 1);
    try guest.writeWord(memmap.scb.shcsr, 1 << 17); // BUSFAULTENA
    try guest.writeWord(memmap.itcm_base, 0x4770_2077); // movs r0, #0x77; bx lr
    // Code at mram_base + 0x40: ldr r1, [r2, #0] (0x6811) with r2 = 0.
    try guest.writeWord(mram_base + 0x40, 0xBF00_6811);
    try guest.writeWord(bus_handler, 0xBF00_BE00);

    var cpu_bus: BoardBus = .{
        .memory = .{ .store = .{ .store = &store } },
        .periph = &board.bus,
        .scs = .{ .caches = &board.caches, .tcm = &board.tcm },
    };
    const bus_view = cpu_bus.view();

    // Disable ITCM via ITCMCR.EN = 0.
    try bus_view.writeWord(memmap.memsysctl.itcmcr, 0);
    try std.testing.expectEqual(@as(u32, 0x40), try bus_view.readWord(memmap.memsysctl.itcmcr));

    var cpu: Cpu = .{ .bus = bus_view };
    var miss: u32 = 0;
    cpu.bus.miss = &miss;
    try cpu.reset(mram_base);
    cpu.regs.low[2] = memmap.itcm_base;

    // Load from 0x0000_0000 faults into BusFault handler with BFAR=0 and AFSR.PPOISON.
    try std.testing.expectEqual(@as(?ra8.chip.core.cpu.cpu.Stop, null), cpu.step());
    try std.testing.expectEqual(bus_handler, cpu.regs.pc);
    try std.testing.expectEqual(@as(u32, 0x0000_8200), try bus_view.readWord(memmap.scb.cfsr));
    try std.testing.expectEqual(@as(u32, 0x0000_0000), try bus_view.readWord(memmap.scb.bfar));
    try std.testing.expectEqual(ra8.chip.periph.afsr.forData(memmap.itcm_base), try bus_view.readWord(memmap.scb.afsr));

    // Re-enabling ITCMCR.EN restores access to the preserved routine at 0x0000_0000.
    try bus_view.writeWord(memmap.memsysctl.itcmcr, tcm.cr.en);
    try std.testing.expectEqual(@as(u32, 0x41), try bus_view.readWord(memmap.memsysctl.itcmcr));
    try std.testing.expectEqual(@as(u32, 0x4770_2077), try bus_view.readWord(memmap.itcm_base));
}

test "run snapshot round-trip preserves disabled ITCMCR.EN gate and underlying ITCM contents" {
    var src_store = try Store.init(null);
    defer src_store.deinit();
    var src_board = Board.init(std.testing.allocator);
    defer src_board.deinit();
    const src_guest: ra8.chip.core.cpu.memory.guest.Guest = .{ .store = &src_store };
    try wiring.attachBlocks(&src_board, src_guest);
    try wiring.primeWindows(&src_board, src_guest, wiring.cpu0Windows(&src_board));

    try src_guest.writeWord(memmap.itcm_base + 0x10, 0xDEAD_BEEF);
    _ = src_board.tcm.observeControlWrite(memmap.memsysctl.itcmcr, 0);
    try src_board.tcm.syncBacking(&src_store);
    try std.testing.expect(!src_store.backed(memmap.itcm_base, 4));

    var src_bus: BoardBus = .{ .memory = .{ .store = .{ .store = &src_store } }, .periph = &src_board.bus };
    var src_cpu: Cpu = .{ .bus = src_bus.view() };
    var blob = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer blob.deinit();
    try snapshot.run.save(&blob.writer, &src_store, &.{&src_cpu}, &src_board);

    var dst_store = try Store.init(null);
    defer dst_store.deinit();
    var dst_board = Board.init(std.testing.allocator);
    defer dst_board.deinit();
    const dst_guest: ra8.chip.core.cpu.memory.guest.Guest = .{ .store = &dst_store };
    try wiring.attachBlocks(&dst_board, dst_guest);
    try wiring.primeWindows(&dst_board, dst_guest, wiring.cpu0Windows(&dst_board));
    var dst_bus: BoardBus = .{ .memory = .{ .store = .{ .store = &dst_store } }, .periph = &dst_board.bus };
    var dst_cpu: Cpu = .{ .bus = dst_bus.view() };

    var prepared = try snapshot.run.prepare(blob.written(), &.{&dst_store}, &.{&dst_cpu}, &dst_board, @splat(null));
    defer prepared.deinit();
    prepared.commit(&.{&dst_store}, &.{&dst_cpu}, &dst_board);

    try std.testing.expect(!dst_board.tcm.itcmEnabled());
    try std.testing.expect(!dst_store.backed(memmap.itcm_base, 4));

    _ = dst_board.tcm.observeControlWrite(memmap.memsysctl.itcmcr, tcm.cr.en);
    try dst_board.tcm.syncBacking(&dst_store);
    try std.testing.expect(dst_store.backed(memmap.itcm_base, 4));
    try std.testing.expectEqual(@as(u32, 0xDEAD_BEEF), try dst_guest.readWord(memmap.itcm_base + 0x10));
}
