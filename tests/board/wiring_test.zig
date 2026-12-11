//! Covers src/board/wiring.zig: every part's board fits the peripheral
//! registry. An RA8P1 board once tipped over the block limit and every
//! `--device ra8p1` run stopped at TooManyBlocks (RA8EMU-94), so this attaches
//! a whole board per part and checks the bus still has room.
const std = @import("std");
const ra8 = @import("ra8");

const Part = ra8.chip.core.part.Part;
const max_blocks = ra8.chip.periph.registry.max_blocks;
const Store = ra8.chip.core.cpu.memory.store.Store;

/// The blocks a board of this part puts on the bus, over the Zig core's
/// store with no engine open: how a `--cpu zig` run attaches them.
fn attachedBlocks(which: Part) !usize {
    var store = try Store.init(null);
    defer store.deinit();
    var board = ra8.board.board.Board.init(std.testing.allocator);
    defer board.deinit();
    board.part = which;
    try ra8.board.wiring.attachBlocks(&board, .{ .store = &store });
    return board.bus.count;
}

test "an RA8P1 board attaches under the registry limit" {
    const count = try attachedBlocks(.ra8p1);
    try std.testing.expect(count > 0);
    try std.testing.expect(count < max_blocks);
}

test "an RA8D2 board attaches under the registry limit" {
    const count = try attachedBlocks(.ra8d2);
    try std.testing.expect(count > 0);
    try std.testing.expect(count < max_blocks);
}

test "CPU0's PPB windows are seeded into a store with no engine open" {
    var store = try Store.init(null);
    defer store.deinit();
    const memory: ra8.chip.core.cpu.memory.guest.Guest = .{ .store = &store };
    var board = ra8.board.board.Board.init(std.testing.allocator);
    defer board.deinit();
    try ra8.board.wiring.primeWindows(&board, memory, .{
        .partitions = &board.partitions,
        .regions = &board.regions,
        .regions_ns = &board.regions_ns,
        .guard = &board.guard,
        .identity = ra8.chip.periph.cpuid.cpu0,
        .control = &board.control,
        .clears = &board.clears,
    });
    const memmap = ra8.chip.core.memmap;
    try std.testing.expectEqual(ra8.chip.periph.cpuid.cpu0, try memory.readWord(ra8.chip.periph.cpuid.address));
    try std.testing.expectEqual(ra8.chip.periph.mpu.geometry.type_value, try memory.readWord(memmap.mpu.type_));
    try std.testing.expectEqual(ra8.chip.periph.sau.geometry.type_value, try memory.readWord(memmap.sau.type_));
}

test "the run's panel_vsync config arms the clock after the display attaches" {
    var store = try Store.init(null);
    defer store.deinit();
    var board = ra8.board.board.Board.init(std.testing.allocator);
    defer board.deinit();
    board.panel_vsync = .{ .phase_ns = 4_000_000, .period_ns = 16_666_667 };
    try ra8.board.wiring.attachBlocks(&board, .{ .store = &store });
    if (board.display.output.vsync) |*clock| {
        try std.testing.expectEqual(@as(u64, 16_666_667), clock.period_ns);
        try std.testing.expectEqual(@as(u64, 4_000_000), clock.next_ns);
    } else return error.TestUnexpectedResult;
}

test "a board with no panel_vsync config leaves the clock unarmed" {
    var store = try Store.init(null);
    defer store.deinit();
    var board = ra8.board.board.Board.init(std.testing.allocator);
    defer board.deinit();
    try ra8.board.wiring.attachBlocks(&board, .{ .store = &store });
    try std.testing.expect(board.display.output.vsync == null);
}

test "primeWindows seeds custom MPU, SAU, DWT, FPB, VTOR and SYST_CALIB capabilities" {
    var store = try Store.init(null);
    defer store.deinit();
    const memory: ra8.chip.core.cpu.memory.guest.Guest = .{ .store = &store };
    var board = ra8.board.board.Board.init(std.testing.allocator);
    defer board.deinit();
    try ra8.board.wiring.primeWindows(&board, memory, .{
        .partitions = &board.partitions,
        .regions = &board.regions,
        .regions_ns = &board.regions_ns,
        .guard = &board.guard,
        .identity = ra8.chip.periph.cpuid.cpu1,
        .security = true,
        .systicks = 2,
        .scs = .{
            .sau_regions = 0,
            .mpu_regions_s = 12,
            .mpu_regions_ns = 4,
            .dwt_comparators = 2,
            .fpb_code = 6,
            .init_vtor = 0x0800_0000,
            .syst_calib = 0x4001_869F,
        },
        .control = &board.control,
        .clears = &board.clears,
    });
    const memmap = ra8.chip.core.memmap;
    try std.testing.expectEqual(@as(u32, 12 << 8), try memory.readWord(memmap.mpu.type_));
    try std.testing.expectEqual(@as(u32, 4 << 8), try memory.readWord(memmap.mpu.type_ + 0x20000));
    try std.testing.expectEqual(@as(u32, 0), try memory.readWord(memmap.sau.type_));
    try std.testing.expectEqual(@as(u32, 2 << 28), try memory.readWord(ra8.chip.periph.dwt.base));
    try std.testing.expectEqual(ra8.chip.periph.fpb.ctrlReset(6), try memory.readWord(ra8.chip.periph.fpb.base));
    try std.testing.expectEqual(@as(u32, 0x0800_0000), try memory.readWord(memmap.scb.vtor));
    try std.testing.expectEqual(@as(u32, 0x4001_869F), try memory.readWord(memmap.syst.calib));
    try std.testing.expectEqual(@as(u32, 0x4001_869F), try memory.readWord(memmap.syst.calib + 0x20000));
}

test "Board irq_override routes raise, tick repend, and reset latch clear on bare machine" {
    const machine_mod = ra8.chip.core.machine;
    const regions = [_]machine_mod.memory.Region{
        .{ .name = "FLASH", .base = 0x0000_0000, .size = 0x1_0000, .perms = .{ .write = false }, .role = .flash },
        .{ .name = "SRAM", .base = 0x2000_0000, .size = 0x1_0000, .role = .sram },
        .{ .name = "PPB", .base = 0xE000_0000, .size = 0x10_0000, .perms = .{ .exec = false }, .role = .ppb },
    };
    const bare_map: machine_mod.MemoryMap = .{ .regions = &regions, .attach_ra8_blocks = false };
    const bare_machine: machine_mod.Machine = .{
        .name = "bare-m33",
        .label = "Bare M33",
        .cores = .{ .primary = machine_mod.core.cortexM33(.{
            .security = false,
            .fpu = .single,
            .systicks = 1,
            .scs = .{ .irq_lines = 40, .prio_bits = 3 },
        }) },
        .memory = &bare_map,
        .part = .ra8d2,
    };
    var store = try Store.initFor(null, &bare_map);
    defer store.deinit();
    const guest: ra8.chip.core.cpu.memory.guest.Guest = .{ .store = &store };
    var board = ra8.board.board.Board.init(std.testing.allocator);
    defer board.deinit();
    board.machine = &bare_machine;
    try ra8.board.wiring.attachBlocks(&board, guest);

    var direct: ra8.chip.periph.irq_source.DirectLines = .{};
    direct.setLevelTriggered(12, true);
    board.irq_override[0] = direct.irqSource();
    var reboot: ra8.chip.core.reboot.Reboot = .{};
    board.reboot = &reboot;

    try board.raise(guest, 12);
    try std.testing.expect(board.irqSource(.cpu0).asserted(12));
    try std.testing.expectEqual(@as(u32, 1 << 12), try guest.readWord(ra8.chip.core.memmap.nvic.ispr));

    try guest.writeWord(ra8.chip.core.memmap.nvic.ispr, 0);
    try board.tick(guest, 10);
    try std.testing.expectEqual(@as(u64, 1), direct.repends);
    try std.testing.expectEqual(@as(u32, 1 << 12), try guest.readWord(ra8.chip.core.memmap.nvic.ispr));

    board.requestReset(.software);
    try std.testing.expect(!board.irqSource(.cpu0).asserted(12));
    try std.testing.expect(reboot.requested);
}

test "the SDHI1 window is on the bus and reaches the card" {
    var store = try Store.init(null);
    defer store.deinit();
    var board = ra8.board.board.Board.init(std.testing.allocator);
    defer board.deinit();
    try ra8.board.wiring.attachBlocks(&board, .{ .store = &store });
    const mstp = ra8.chip.periph.mstp;
    const sdhi = ra8.chip.periph.sdhi;
    // Both SDHI windows sit behind MSTPCRC (MSTPC12 = SDHI0, MSTPC11 = SDHI1).
    const gate_bits = (@as(u32, 1) << 12) | (@as(u32, 1) << 11);
    board.bus.write(mstp.win_base + 8, 4, mstp.reset_rest & ~gate_bits);
    // Firmware moved its SDHI demos to instance 1 (RA8FW-337), so the bus
    // carries its window next to SDHI0's and the two expose one controller.
    const unit = board.bus.blockFor(sdhi.sdhi1_base).?;
    try std.testing.expectEqual(sdhi.sdhi1_base, unit.base);
    board.bus.write(sdhi.address1(sdhi.off.sd_option), 2, sdhi.option.width_8bit);
    try std.testing.expectEqual(sdhi.option.width_8bit, board.bus.read(sdhi.address(sdhi.off.sd_option), 4));
}

test "PSCU.DLMMON and CPU_DBG answer on the bus across Secure and NS views" {
    var store = try Store.init(null);
    defer store.deinit();
    var board = ra8.board.board.Board.init(std.testing.allocator);
    defer board.deinit();
    try ra8.board.wiring.attachBlocks(&board, .{ .store = &store });
    const samon = ra8.chip.periph.pscu.samon;
    const cpu_dbg = ra8.chip.periph.cpu_dbg;
    const ns = ra8.chip.periph.registry.ns_offset;

    try std.testing.expectEqual(@as(u32, 0x4), board.bus.read(samon.dlm_address, 4));
    try std.testing.expectEqual(@as(u32, 0x4), board.bus.read(samon.dlm_address + ns, 4));
    board.bus.write(cpu_dbg.win_base + cpu_dbg.regs.dbgauth0, 4, 0);
    try std.testing.expectEqual(cpu_dbg.dbgauth0_bits.swdbg, board.bus.read(cpu_dbg.win_base + cpu_dbg.regs.dbgauth0 + ns, 4));
}

test "RSIP aperture is reserved RAZ/WI on RA8D2 and RA8P1 across Secure and NS views" {
    const rsip = ra8.chip.periph.rsip;
    const mstp = ra8.chip.periph.mstp;
    const ns = ra8.chip.periph.registry.ns_offset;
    const BoardBus = ra8.chip.core.cpu.board_bus.BoardBus;

    for ([_]Part{ .ra8d2, .ra8p1 }) |which| {
        var store = try Store.init(null);
        defer store.deinit();
        var board = ra8.board.board.Board.init(std.testing.allocator);
        defer board.deinit();
        board.part = which;
        try ra8.board.wiring.attachBlocks(&board, .{ .store = &store });

        // Clear MSTPCRC bit 31 (RSIP clock gate) to verify the aperture stays
        // reserved even when software attempts to ungate the peripheral.
        board.bus.write(mstp.win_base + 8, 4, mstp.reset_rest & ~(@as(u32, 1) << 31));

        const blk = board.bus.blockFor(rsip.win_base) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings("RSIP", blk.name);
        try std.testing.expectEqual(rsip.win_base, blk.base);
        try std.testing.expectEqual(rsip.win_span, blk.size);

        var cpu_bus: BoardBus = .{
            .memory = .{ .store = .{ .store = &store } },
            .periph = &board.bus,
        };
        const view = cpu_bus.view();

        for ([_]u32{ 0x000, 0x004, 0x010, 0x100, 0xFFC }) |offset| {
            const s_addr = rsip.win_base + offset;
            const ns_addr = s_addr + ns;
            try std.testing.expect(!view.allowsExec(s_addr, 2));
            try std.testing.expect(!view.allowsExec(ns_addr, 2));

            // Repeated reads never alternate to 0xFFFF_FFFF.
            try std.testing.expectEqual(@as(u32, 0), try view.readWord(s_addr));
            try std.testing.expectEqual(@as(u32, 0), try view.readWord(s_addr));
            try std.testing.expectEqual(@as(u32, 0), try view.readWord(ns_addr));
            try std.testing.expectEqual(@as(u32, 0), try view.readWord(ns_addr));

            // Writes through CPU load/store do not stick in either view.
            try view.writeWord(s_addr, 0xCAFE_BABE);
            try std.testing.expectEqual(@as(u32, 0), try view.readWord(s_addr));
            try std.testing.expectEqual(@as(u32, 0), try view.readWord(ns_addr));

            try view.writeWord(ns_addr, 0x1234_5678);
            try std.testing.expectEqual(@as(u32, 0), try view.readWord(s_addr));
            try std.testing.expectEqual(@as(u32, 0), try view.readWord(ns_addr));
        }

        // No synthetic shadow cells or fabricated state may appear on the bus.
        try std.testing.expectEqual(@as(usize, 0), board.bus.unmodelledAddresses());
    }
}

test "Cortex-M85 software crypto arithmetic remains decoupled from reserved RSIP aperture" {
    const Cpu = ra8.chip.core.cpu.cpu.Cpu;
    const BoardBus = ra8.chip.core.cpu.board_bus.BoardBus;
    const memmap = ra8.chip.core.memmap;
    const rsip = ra8.chip.periph.rsip;

    var store = try Store.init(null);
    defer store.deinit();
    var board = ra8.board.board.Board.init(std.testing.allocator);
    defer board.deinit();
    try ra8.board.wiring.attachBlocks(&board, .{ .store = &store });

    // Program in SRAM: write to RSIP 0x403B0000, read it back into r2 (must be 0),
    // then run a software SHA-256 Sigma0-style mixing step on r0 (r0 ^ ror(r0, 7) + r1):
    //   str r0, [r3, #0]        (0x6018)
    //   ldr r2, [r3, #0]        (0x681A)
    //   ror.w r4, r0, #7        (0xEA4F, 0x14F0)
    //   eors r0, r4             (0x4060)
    //   adds r0, r0, r1         (0x1840)
    //   adds r0, r0, r2         (0x1880)
    const code = [_]u16{ 0x6018, 0x681A, 0xEA4F, 0x14F0, 0x4060, 0x1840, 0x1880 };
    const code_base = memmap.sram_base + 0x100;
    for (code, 0..) |hw, i| {
        var bytes: [2]u8 = undefined;
        std.mem.writeInt(u16, &bytes, hw, .little);
        try store.write(.none, code_base + @as(u32, @intCast(i * 2)), &bytes);
    }

    var cpu_bus: BoardBus = .{
        .memory = .{ .store = .{ .store = &store } },
        .periph = &board.bus,
    };
    var cpu: Cpu = .{ .bus = cpu_bus.view() };
    cpu.regs.pc = code_base;
    cpu.regs.xpsr = 1 << 24;
    cpu.regs.low[0] = 0x6A09_E667;
    cpu.regs.low[1] = 0x428A_2F98;
    cpu.regs.low[3] = rsip.win_base;

    for (0..6) |_| try std.testing.expect(cpu.step() == null);

    const expected = (0x6A09_E667 ^ std.math.rotr(u32, 0x6A09_E667, 7)) +% 0x428A_2F98;
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.low[2]);
    try std.testing.expectEqual(expected, cpu.regs.low[0]);
    try std.testing.expectEqual(@as(usize, 0), board.bus.unmodelledAddresses());
}
