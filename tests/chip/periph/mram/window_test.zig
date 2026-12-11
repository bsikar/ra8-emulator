//! Covers src/chip/periph/mram/window.zig: Table 59.15 Extra-MRAM sub-windows
//! are mapped and read erased, intervening unmapped gaps fault on CPU bus
//! reads and writes, and ELF option segments load cleanly across both orders.
const std = @import("std");
const ra8 = @import("ra8");

const store_memory = @import("../store_memory.zig");
const BoardBus = ra8.chip.core.cpu.board_bus.BoardBus;
const bus_err = ra8.chip.core.cpu.bus.Error;
const guest_err = ra8.chip.core.cpu.memory.guest.Error;
const GuestBus = ra8.chip.core.cpu.memory.guest.bus.GuestBus;
const maci = ra8.chip.periph.maci;
const mram = ra8.chip.periph.mram;
const option_window = mram.option_window;
const registry = ra8.chip.periph.registry;

const enter_pe: u32 = mram.field.key | mram.field.mentry;

fn mramReg(offset: u32) u32 {
    return mram.regs.base + offset;
}

fn program16(unit: *mram.Mram, target: u32, first_word: u32) void {
    unit.write(mramReg(mram.regs.off_mentryr), 4, enter_pe);
    unit.write(mramReg(mram.regs.off_msaddr), 4, target);
    unit.commandWrite(1, maci.opcode.program);
    unit.commandWrite(1, 8);
    unit.commandWrite(2, @truncate(first_word));
    unit.commandWrite(2, @truncate(first_word >> 16));
    for (2..8) |_| unit.commandWrite(2, 0xFFFF);
    unit.commandWrite(1, maci.opcode.final);
}

test "the outer span is page aligned and covers all Table 59.15 sub-windows" {
    try std.testing.expectEqual(@as(u32, 0), option_window.span.base % option_window.page);
    try std.testing.expectEqual(@as(u32, 0), option_window.span.end % option_window.page);
    try std.testing.expect(option_window.span.base <= mram.window.lo);
    try std.testing.expect(option_window.span.end > mram.window.hi);
    for (option_window.subwindows) |sub| {
        try std.testing.expect(option_window.covers(sub.base, sub.size));
    }
}

test "mapped Table 59.15 sub-windows read erased and unmapped gaps fault" {
    const core = try store_memory.open();
    defer store_memory.close(core);

    try std.testing.expectEqual(@as(u32, option_window.subwindows.len), try option_window.map(core));

    const readable = [_]u32{
        0x02E0_7600, // FSBLCTRL0
        0x02E0_7610, // SAMR/SACC
        0x02E0_76A0, // General Purpose OTP start
        0x02E0_76FC, // General Purpose OTP end
        0x02E1_7700, // PBPS_SEC
        0x02E1_7780, // PBPS
        0x12E1_7780, // Non-Secure PBPS alias
        0x12E1_77FC, // Non-Secure PBPS alias end
        0x02E1_7900, // POFSPS
        0x02E1_7910, // REVOKE
        0x02E1_7920, // ZHUK
        0x02E1_7930, // ARCLS/ARCCS
        0x02E1_79F0, // Reserved OTP end
    };
    for (readable) |addr| {
        try std.testing.expectEqual(@as(u32, 0xFFFF_FFFF), try core.readWord(addr));
    }

    const unmapped = [_]u32{
        0x02E0_7000,
        0x02E0_75FC,
        0x02E0_7700,
        0x02E0_7840,
        0x02E0_9600,
        0x02E0_A400,
        0x02E1_7000,
        0x02E1_76FC,
        0x02E1_7800,
        0x02E1_78FC,
        0x02E1_7A00,
        0x12E1_7700,
        0x12E1_7800,
    };
    for (unmapped) |addr| {
        try std.testing.expectError(guest_err.Unmapped, core.readWord(addr));
        try std.testing.expectError(guest_err.Unmapped, core.writeWord(addr, 0x1234_5678));
    }
}

test "a sub-window already mapped is preserved when attach maps the rest" {
    const core = try store_memory.open();
    defer store_memory.close(core);

    try core.map(0x02E0_7600, 0x100);
    try core.writeWord(mram.window.lo, 0x1234_5678);
    try std.testing.expectEqual(@as(u32, option_window.subwindows.len - 1), try option_window.map(core));
    try std.testing.expectEqual(@as(u32, 0x1234_5678), try core.readWord(mram.window.lo));
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFFF), try core.readWord(0x02E1_7780));
    try std.testing.expectError(guest_err.Unmapped, core.readWord(0x02E0_7700));
}

test "image claim and segment programming work in both orders without mapping gaps" {
    // Order 1: attach maps first, then image claims and programs over it.
    {
        const core = try store_memory.open();
        defer store_memory.close(core);

        try std.testing.expectEqual(@as(u32, option_window.subwindows.len), try option_window.map(core));
        try std.testing.expect(option_window.claim(core, 0x02E0_7000, option_window.page));
        try std.testing.expect(option_window.claim(core, 0x02E1_7000, option_window.page));
        try std.testing.expect(!option_window.claim(core, 0x0200_0000, option_window.page));

        // Combined PBPS_SEC/PBPS/ZHUK segment with zero linker padding across 0x02E1_7800..0x02E1_78FF.
        var seg: [0x224]u8 = @splat(0);
        std.mem.writeInt(u32, seg[0x000..0x004], 0xAAAA_BBBB, .little); // 0x02E1_7700 PBPS_SEC
        std.mem.writeInt(u32, seg[0x080..0x084], 0xCCCC_DDDD, .little); // 0x02E1_7780 PBPS
        std.mem.writeInt(u32, seg[0x220..0x224], 0x1122_3344, .little); // 0x02E1_7920 ZHUK
        try option_window.programSegment(core, 0x02E1_7700, &seg);

        try std.testing.expectEqual(@as(u32, 0xAAAA_BBBB), try core.readWord(0x02E1_7700));
        try std.testing.expectEqual(@as(u32, 0xCCCC_DDDD), try core.readWord(0x02E1_7780));
        try std.testing.expectEqual(@as(u32, 0xCCCC_DDDD), try core.readWord(0x12E1_7780));
        try std.testing.expectEqual(@as(u32, 0x1122_3344), try core.readWord(0x02E1_7920));
        try std.testing.expectEqual(@as(u32, 0xFFFF_FFFF), try core.readWord(0x02E1_7930));
        try std.testing.expectError(guest_err.Unmapped, core.readWord(0x02E1_7800));
        try std.testing.expectError(guest_err.Unmapped, core.readWord(0x02E0_7840));
    }

    // Order 2: image claims before attach; attach maps only the remaining sub-windows.
    {
        const core = try store_memory.open();
        defer store_memory.close(core);

        try std.testing.expect(option_window.claim(core, 0x02E0_7000, option_window.page));
        try option_window.programSegment(core, 0x02E0_7600, &.{ 0x5A, 0xA5 });
        try std.testing.expectEqual(@as(u32, option_window.subwindows.len - 1), try option_window.map(core));
        try std.testing.expectEqual(@as(u32, 0xFFFF_A55A), try core.readWord(mram.window.lo));
        try std.testing.expectError(guest_err.Unmapped, core.readWord(0x02E0_7700));
        try std.testing.expectError(guest_err.Unmapped, core.readWord(0x02E0_A400));
    }
}

test "programSegment refuses non-zero bytes in unmapped Extra-MRAM gaps" {
    const core = try store_memory.open();
    defer store_memory.close(core);

    _ = try option_window.map(core);
    try std.testing.expectError(guest_err.Unmapped, option_window.programSegment(core, 0x02E0_7840, &.{ 0xDE, 0xAD }));

    var bad_gap: [0x224]u8 = @splat(0);
    bad_gap[0x100] = 0x01; // non-zero byte at 0x02E1_7800
    try std.testing.expectError(guest_err.Unmapped, option_window.programSegment(core, 0x02E1_7700, &bad_gap));
}

test "CPU BoardBus and MACI agree on mapped OTP sub-windows and unmapped gap faults" {
    const core = try store_memory.open();
    defer store_memory.close(core);
    var pbus = registry.Bus.init(std.testing.allocator);
    defer pbus.deinit();
    var unit = mram.Mram.init(std.testing.allocator);
    defer unit.deinit();
    try unit.attach(&pbus, core);

    var board_bus: BoardBus = .{
        .memory = GuestBus.of(&core, false),
        .periph = &pbus,
    };
    const cpu_bus = board_bus.view();

    // Mapped sub-windows are readable through the CPU bus and programmable via MACI.
    program16(&unit, 0x02E0_7600, 0x0000_0007); // FSBLCTRL0
    program16(&unit, 0x02E0_76A0, 0xCAFE_BABE); // General Purpose OTP
    program16(&unit, 0x02E1_7700, 0xF0F0_F0F0); // PBPS_SEC
    program16(&unit, 0x12E1_7780, 0x1234_5678); // PBPS via Non-Secure alias
    program16(&unit, 0x02E1_7900, 0xDEAD_BEEF); // POFSPS
    program16(&unit, 0x02E1_7930, 0xFFFD_FFFF); // ARCLS/ARCCS
    try std.testing.expect(!unit.locked);
    try std.testing.expectEqual(@as(u32, 6), unit.programs);

    try std.testing.expectEqual(@as(u32, 0x0000_0007), try cpu_bus.readWord(0x02E0_7600));
    try std.testing.expectEqual(@as(u32, 0xCAFE_BABE), try cpu_bus.readWord(0x02E0_76A0));
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFFF), try cpu_bus.readWord(0x02E0_76FC));
    try std.testing.expectEqual(@as(u32, 0xF0F0_F0F0), try cpu_bus.readWord(0x02E1_7700));
    try std.testing.expectEqual(@as(u32, 0x1234_5678), try cpu_bus.readWord(0x02E1_7780));
    try std.testing.expectEqual(@as(u32, 0x1234_5678), try cpu_bus.readWord(0x12E1_7780));
    try std.testing.expectEqual(@as(u32, 0xDEAD_BEEF), try cpu_bus.readWord(0x02E1_7900));
    try std.testing.expectEqual(@as(u32, 0xFFFD_FFFF), try cpu_bus.readWord(0x02E1_7930));

    // ECC-protected GP-OTP accepts only one distinct 16-byte program.
    program16(&unit, 0x02E0_76A0, 0x0000_0000);
    try std.testing.expect(unit.locked);
    try std.testing.expect(unit.read(mramReg(mram.regs.off_mstatr), 4) & mram.field.prgerr != 0);
    try std.testing.expect(unit.read(mramReg(mram.regs.off_mastat), 4) & mram.field.cmdlk != 0);
    unit.commandWrite(1, maci.opcode.status_clear);
    try std.testing.expect(!unit.locked);

    // Unmapped gap addresses fault on CPU bus read/write and fail MACI Program with ILGLERR + CMDLK.
    for ([_]u32{ 0x02E0_7700, 0x02E0_7840, 0x02E1_76F0, 0x02E1_7800 }) |gap_addr| {
        try std.testing.expectError(bus_err.Unmapped, cpu_bus.readWord(gap_addr));
        try std.testing.expectError(bus_err.Unmapped, cpu_bus.writeWord(gap_addr, 0));

        program16(&unit, gap_addr, 0x1111_2222);
        try std.testing.expect(unit.locked);
        try std.testing.expect(unit.read(mramReg(mram.regs.off_mstatr), 4) & mram.field.ilglerr != 0);
        try std.testing.expect(unit.read(mramReg(mram.regs.off_mastat), 4) & mram.field.cmdlk != 0);
        unit.commandWrite(1, maci.opcode.status_clear);
        try std.testing.expect(!unit.locked);
    }
}
