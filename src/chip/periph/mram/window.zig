//! The extra-MRAM option-setting sub-windows as memory the firmware can read.
//!
//! HUM Ch 59.7.4.5 Table 59.15 pp 3592-3593 defines sparse Extra-MRAM
//! option-setting sub-windows inside 0x02E0_7600..0x02E1_79FF:
//! - 0x02E0_7600..0x02E0_76FF: FSBLCTRL0..2, SAMR/SACC, General Purpose OTP
//! - 0x02E1_7700..0x02E1_77FF: PBPS_SEC and PBPS (NS alias 0x12E1_7780..0x12E1_77FF)
//! - 0x02E1_7900..0x02E1_793F: POFSPS, REVOKE, ZHUK, ARCLS/ARCCS
//! - 0x02E1_7950..0x02E1_79FF: Reserved OTP
//!
//! Intervening holes (0x02E0_7700..0x02E1_76FF, 0x02E1_7800..0x02E1_78FF,
//! 0x02E1_7940..0x02E1_794F) and surrounding padding inside Extra-MRAM
//! (0x02E0_0000..0x02E1_FFFF) are unmapped on EK-RA8D2 silicon and raise a
//! precise BusFault (PRECISERR) on CPU access. Only the Table 59.15
//! sub-windows are mapped and filled with the erased value (0xFF).
//!
//! Images link option-setting segments into these sub-windows (0x02E0_7600 and
//! 0x02E1_7700..0x02E1_7924 in the firmware corpus), so attachment and loading
//! cooperate in either order: a sub-window already mapped is preserved, and the
//! loader claims option-window pages without mapping unmapped gaps.
const std = @import("std");

const cells = @import("otp.zig");
const Guest = @import("../../core/cpu/memory/guest/guest.zig");

const chip_root = @import("../../root.zig");
const store_memory = @import("../test_store_memory.zig");

pub const page: u32 = 0x1000;

pub const Subwindow = struct {
    base: u32,
    size: u32,

    pub fn end(self: Subwindow) u32 {
        return self.base + self.size;
    }

    pub fn contains(self: Subwindow, address: u32) bool {
        return address >= self.base and address < self.end();
    }

    pub fn overlaps(self: Subwindow, base: u32, size: u32) bool {
        if (size == 0) return false;
        return base < self.end() and self.base < @as(u64, base) + size;
    }
};

/// Mapped Extra-MRAM sub-windows per HUM Ch 59 Table 59.15.
pub const subwindows = [_]Subwindow{
    .{ .base = 0x02E0_7600, .size = 0x100 },
    .{ .base = 0x02E1_7700, .size = 0x100 },
    .{ .base = 0x02E1_7900, .size = 0x40 },
    .{ .base = 0x02E1_7950, .size = 0xB0 },
};

/// Full Extra-MRAM option-setting region (HUM Ch 5 Figure 5.2, 128 KiB).
pub const extra_mram = struct {
    pub const base: u32 = 0x02E0_0000;
    pub const size: u32 = 0x0002_0000;
    pub const end: u32 = base + size;
    pub const ns_base: u32 = base + cells.window.ns_offset;
    pub const ns_end: u32 = ns_base + size;
};

const max_subwindow_size: usize = 0x100;

/// The page-aligned outer span covering every Extra-MRAM sub-window and the
/// unmapped gaps between them.
pub const span = struct {
    pub const base: u32 = cells.window.lo & ~(page - 1);
    pub const end: u32 = (cells.window.hi + page) & ~(page - 1);
    pub const size: u32 = end - base;
};

/// Whether `address` (after folding the Non-Secure PBPS alias) falls inside
/// one of the mapped Extra-MRAM sub-windows.
pub fn isMapped(address: u32) bool {
    const target = cells.window.canonical(address);
    for (subwindows) |sub| {
        if (sub.contains(target)) return true;
    }
    return false;
}

/// Whether `[base, base + size)` overlaps any mapped Extra-MRAM sub-window.
pub fn overlapsMapped(base: u32, size: u32) bool {
    for (subwindows) |sub| {
        if (sub.overlaps(base, size)) return true;
    }
    return false;
}

/// Whether `[base, base + size)` overlaps the outer Extra-MRAM page span.
pub fn overlapsSpan(base: u32, size: usize) bool {
    if (size == 0) return false;
    return base < span.end and span.base < @as(u64, base) + size;
}

/// Whether `[base, base + len)` overlaps the Secure or Non-Secure Extra-MRAM
/// region (`0x02E0_0000..0x02E1_FFFF` or `0x12E0_0000..0x12E1_FFFF`).
pub fn overlapsExtraMram(base: u32, len: usize) bool {
    if (len == 0) return false;
    const stop = @as(u64, base) + len;
    const touches_s = base < extra_mram.end and extra_mram.base < stop;
    const touches_ns = base < extra_mram.ns_end and extra_mram.ns_base < stop;
    return touches_s or touches_ns;
}

/// Whether `[address, address + len)` lies wholly inside one HUM Table 59.15
/// mapped Extra-MRAM sub-window (or the Non-Secure PBPS alias).
pub fn coversMapped(address: u32, len: usize) bool {
    if (len == 0) return false;
    const stop = @as(u64, address) + len;
    if (address >= cells.window.ns_pbps_lo and stop <= @as(u64, cells.window.ns_pbps_last) + 1) {
        return true;
    }
    for (subwindows) |sub| {
        if (address >= sub.base and stop <= sub.end()) return true;
    }
    return false;
}

/// Whether `[address, address + len)` touches an unpopulated Extra-MRAM hole
/// excluded by HUM Table 59.15.
pub fn isHoleAccess(address: u32, len: usize) bool {
    return overlapsExtraMram(address, len) and !coversMapped(address, len);
}

/// Whether a range lies wholly inside the outer Extra-MRAM page span.
pub fn covers(base: u32, size: u32) bool {
    if (base < span.base) return false;
    return @as(u64, base) + size <= span.end;
}

fn coversExtraMram(base: u32, size: u32) bool {
    if (base < extra_mram.base) return false;
    return @as(u64, base) + size <= extra_mram.end;
}

/// The image loader's half: a range inside Extra-MRAM (`0x02E0_0000..0x02E1_FFFF`)
/// is claimed here so unmapped hole pages are never mapped as RAM. Overlapping
/// Table 59.15 sub-windows are mapped and filled with the erased value if
/// attach has not mapped them yet. Returns false outside Extra-MRAM.
pub fn claim(machine: Guest.Guest, base: u32, size: u32) Guest.Error!bool {
    if (!coversExtraMram(base, size)) return false;
    for (subwindows) |sub| {
        if (!sub.overlaps(base, size)) continue;
        _ = try mapSubwindow(machine, sub);
    }
    return true;
}

/// Program an ELF load segment overlapping the Extra-MRAM span. Bytes inside
/// mapped sub-windows are written via `Guest.program`; zero-filled linker
/// padding across unmapped inter-subwindow gaps is skipped. Rejects segments
/// that touch no mapped sub-window or carry non-zero bytes in an unmapped gap.
pub fn programSegment(machine: Guest.Guest, paddr: u32, bytes: []const u8) Guest.Error!void {
    if (bytes.len == 0) return;
    const seg_start: u64 = paddr;
    const seg_end: u64 = seg_start + bytes.len;
    var cursor: u64 = seg_start;
    var mapped_any = false;

    for (subwindows) |sub| {
        const sub_start: u64 = sub.base;
        const sub_end: u64 = sub.end();
        if (sub_end <= cursor) continue;
        if (sub_start >= seg_end) break;

        if (cursor < sub_start) {
            const gap_lo: usize = @intCast(cursor - seg_start);
            const gap_hi: usize = @intCast(sub_start - seg_start);
            if (!std.mem.allEqual(u8, bytes[gap_lo..gap_hi], 0)) return Guest.Error.Unmapped;
            cursor = sub_start;
        }

        const chunk_end: u64 = @min(seg_end, sub_end);
        const lo: usize = @intCast(cursor - seg_start);
        const hi: usize = @intCast(chunk_end - seg_start);
        try machine.program(@intCast(cursor), bytes[lo..hi]);
        mapped_any = true;
        cursor = chunk_end;
    }

    if (cursor < seg_end) {
        const tail_lo: usize = @intCast(cursor - seg_start);
        if (!std.mem.allEqual(u8, bytes[tail_lo..], 0)) return Guest.Error.Unmapped;
    }
    if (!mapped_any) return Guest.Error.Unmapped;
}

/// Map each Table 59.15 sub-window that is not mapped yet and fill it with the
/// erased value. A sub-window something already mapped keeps its bytes.
/// Returns how many sub-windows were newly mapped.
pub fn map(machine: Guest.Guest) Guest.Error!u32 {
    var mapped: u32 = 0;
    for (subwindows) |sub| {
        if (try mapSubwindow(machine, sub)) mapped += 1;
    }
    return mapped;
}

fn mapSubwindow(machine: Guest.Guest, sub: Subwindow) Guest.Error!bool {
    const erased = @as([max_subwindow_size]u8, @splat(cells.window.erased));
    machine.map(sub.base, sub.size) catch return false;
    try machine.write(sub.base, erased[0..sub.size]);
    return true;
}

const BoardBus = chip_root.core.cpu.board_bus.BoardBus;
const Cpu = chip_root.core.cpu.cpu.Cpu;
const memmap = chip_root.core.memmap;

const bus_err = chip_root.core.cpu.bus.Error;

const guest_err = chip_root.core.cpu.memory.guest.Error;

const GuestBus = chip_root.core.cpu.memory.guest.bus.GuestBus;

const maci = chip_root.periph.maci;

const mram = chip_root.periph.mram;

const option_window = mram.option_window;

const registry = chip_root.periph.registry;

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
    for (2..8) |_| {
        unit.commandWrite(2, 0xFFFF);
    }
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
        0x02E1_7940,
        0x02E1_794C,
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
        try std.testing.expect(try option_window.claim(core, 0x02E0_7000, option_window.page));
        try std.testing.expect(try option_window.claim(core, 0x02E1_7000, option_window.page));
        try std.testing.expect(!try option_window.claim(core, 0x0200_0000, option_window.page));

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

        try std.testing.expect(try option_window.claim(core, 0x02E0_7000, option_window.page));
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
    for ([_]u32{ 0x02E0_7700, 0x02E0_7840, 0x02E1_76F0, 0x02E1_7800, 0x02E1_7940 }) |gap_addr| {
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

test "subwindows match otp.window.holdsByte across the full Extra-MRAM span" {
    var addr: u32 = option_window.span.base;
    while (addr < option_window.span.end) : (addr += 16) {
        const expected = mram.window.holdsByte(addr);
        try std.testing.expectEqual(expected, option_window.isMapped(addr));
        try std.testing.expectEqual(expected, option_window.coversMapped(addr, 4));
        try std.testing.expectEqual(!expected, option_window.isHoleAccess(addr, 4));

        const ns_addr = addr + mram.window.ns_offset;
        const expected_ns = mram.window.holdsByte(ns_addr);
        try std.testing.expectEqual(expected_ns, option_window.isMapped(ns_addr));
        try std.testing.expectEqual(expected_ns, option_window.coversMapped(ns_addr, 4));
        try std.testing.expectEqual(!expected_ns, option_window.isHoleAccess(ns_addr, 4));
    }
    // Cross-boundary read straddling valid 0x02E0_76FE into hole 0x02E0_7700 is a hole access.
    try std.testing.expect(option_window.isHoleAccess(0x02E0_76FE, 4));
    // Non-Extra-MRAM option regions (OFS_CFG, TSN cal, ARC) are never flagged as Extra-MRAM holes.
    try std.testing.expect(!option_window.isHoleAccess(0x02C9_F040, 4));
    try std.testing.expect(!option_window.isHoleAccess(0x02C1_EDA0, 4));
    try std.testing.expect(!option_window.isHoleAccess(0x02F2_7E00, 4));
}

fn runCpuExtraMramRead(
    core: Guest.Guest,
    pbus: *registry.Bus,
    target_addr: u32,
    enable_busfault: bool,
) !struct { pc: u32, ipsr: u32, r1: u32, cfsr: u32, bfar: u32, hfsr: u32 } {
    const code_base: u32 = memmap.sram_base + 0x100;
    const stack_top: u32 = memmap.sram_base + 0x1000;
    const hard_handler: u32 = code_base + 0x40;
    const bus_handler: u32 = code_base + 0x60;
    const ldr_r1_r0: u16 = 0x6801;

    try core.writeWord(memmap.sram_base + 0 * 4, stack_top);
    try core.writeWord(memmap.sram_base + 1 * 4, code_base | 1);
    try core.writeWord(memmap.sram_base + 3 * 4, hard_handler | 1);
    try core.writeWord(memmap.sram_base + 5 * 4, bus_handler | 1);
    try core.write(code_base, std.mem.asBytes(&ldr_r1_r0));
    try core.writeWord(memmap.scb.vtor, memmap.sram_base);
    try core.writeWord(memmap.scb.shcsr, if (enable_busfault) @as(u32, 1 << 17) else 0);
    try core.writeWord(memmap.scb.cfsr, 0);
    try core.writeWord(memmap.scb.bfar, 0);
    try core.writeWord(memmap.scb.hfsr, 0);

    var board_bus: BoardBus = .{ .memory = GuestBus.of(&core, false), .periph = pbus };
    var view = board_bus.view();
    var miss: u32 = 0;
    view.miss = &miss;
    var cpu: Cpu = .{ .bus = view };
    try cpu.reset(memmap.sram_base);
    cpu.regs.low[0] = target_addr;
    cpu.regs.low[1] = 0xDEAD_BEEF;
    try std.testing.expectEqual(@as(?chip_root.core.cpu.cpu.Stop, null), cpu.step());
    return .{
        .pc = cpu.regs.pc,
        .ipsr = cpu.regs.xpsr & 0x1FF,
        .r1 = cpu.regs.low[1],
        .cfsr = try core.readWord(memmap.scb.cfsr),
        .bfar = try core.readWord(memmap.scb.bfar),
        .hfsr = try core.readWord(memmap.scb.hfsr),
    };
}

test "CPU loads from valid Extra-MRAM and OFS_CFG succeed while Table 59.15 holes raise PRECISERR" {
    const core = try store_memory.open();
    defer store_memory.close(core);
    var pbus = registry.Bus.init(std.testing.allocator);
    defer pbus.deinit();
    var unit = mram.Mram.init(std.testing.allocator);
    defer unit.deinit();
    try unit.attach(&pbus, core);

    // Map OFS_CFG (OFS0/BPS/OSIS) as an extra page and program valid Extra-MRAM cells.
    try core.map(0x02C9_F000, 0x1000);
    try core.writeWord(0x02C9_F040, 0xA5A5_5A5A);
    program16(&unit, 0x02E0_7600, 0x0000_0007);
    program16(&unit, 0x12E1_7780, 0x1234_5678);

    const valid_cases = [_]struct { addr: u32, want: u32 }{
        .{ .addr = 0x02C9_F040, .want = 0xA5A5_5A5A },
        .{ .addr = 0x02E0_7600, .want = 0x0000_0007 },
        .{ .addr = 0x02E0_76FC, .want = 0xFFFF_FFFF },
        .{ .addr = 0x02E1_7700, .want = 0xFFFF_FFFF },
        .{ .addr = 0x12E1_7780, .want = 0x1234_5678 },
        .{ .addr = 0x02E1_7900, .want = 0xFFFF_FFFF },
        .{ .addr = 0x02E1_7930, .want = 0xFFFF_FFFF },
        .{ .addr = 0x02E1_7950, .want = 0xFFFF_FFFF },
        .{ .addr = 0x02E1_79FC, .want = 0xFFFF_FFFF },
    };
    for (valid_cases) |tc| {
        const res = try runCpuExtraMramRead(core, &pbus, tc.addr, true);
        try std.testing.expectEqual(tc.want, res.r1);
        try std.testing.expectEqual(@as(u32, 0), res.ipsr);
        try std.testing.expectEqual(@as(u32, 0), res.cfsr);
    }

    const preciserr_bfarvalid: u32 = (1 << 9) | (1 << 15);
    const forced: u32 = 1 << 30;
    const hole_addrs = [_]u32{
        0x02E0_75FC,
        0x02E0_7700, // Exact EK-RA8D2 silicon BusFault address hit by RA8FW-1891
        0x02E0_7840,
        0x02E0_9600,
        0x02E1_76F0,
        0x02E1_7800,
        0x02E1_7940,
        0x12E1_7700,
        0x12E1_7800,
    };
    for (hole_addrs) |hole| {
        const res = try runCpuExtraMramRead(core, &pbus, hole, true);
        try std.testing.expectEqual(@as(u32, 5), res.ipsr);
        try std.testing.expectEqual(preciserr_bfarvalid, res.cfsr);
        try std.testing.expectEqual(hole, res.bfar);
        try std.testing.expectEqual(@as(u32, 0), res.hfsr);
        try std.testing.expectEqual(@as(u32, 0xDEAD_BEEF), res.r1);
    }

    // With BusFault disabled (reset default), 0x02E0_7700 escalates to HardFault FORCED (RA8FW-1891).
    const esc = try runCpuExtraMramRead(core, &pbus, 0x02E0_7700, false);
    try std.testing.expectEqual(@as(u32, 3), esc.ipsr);
    try std.testing.expectEqual(preciserr_bfarvalid, esc.cfsr);
    try std.testing.expectEqual(@as(u32, 0x02E0_7700), esc.bfar);
    try std.testing.expectEqual(forced, esc.hfsr);
}
