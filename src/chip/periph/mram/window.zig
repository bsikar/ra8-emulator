//! The extra-MRAM option-setting sub-windows as memory the firmware can read.
//!
//! HUM Ch 59.7.4.5 Table 59.15 pp 3592-3593 defines three sparse Extra-MRAM
//! option-setting sub-windows inside 0x02E0_7600..0x02E1_79FF:
//! - 0x02E0_7600..0x02E0_76FF: FSBLCTRL0..2, SAMR/SACC, General Purpose OTP
//! - 0x02E1_7700..0x02E1_77FF: PBPS_SEC and PBPS (NS alias 0x12E1_7780..0x12E1_77FF)
//! - 0x02E1_7900..0x02E1_79FF: POFSPS, REVOKE, ZHUK, ARCLS/ARCCS, Reserved OTP
//!
//! Intervening gaps (0x02E0_7700..0x02E1_76FF and 0x02E1_7800..0x02E1_78FF)
//! and surrounding padding are unmapped on EK-RA8D2 silicon and fault on CPU
//! access. Only the three Table 59.15 sub-windows are mapped and filled with
//! the erased value (0xFF).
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
    .{ .base = 0x02E1_7900, .size = 0x100 },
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

/// Whether a range lies wholly inside the outer Extra-MRAM page span.
pub fn covers(base: u32, size: u32) bool {
    if (base < span.base) return false;
    return @as(u64, base) + size <= span.end;
}

/// The image loader's half: a range inside the outer Extra-MRAM span is
/// claimed here so unmapped gap pages are never mapped as RAM. Overlapping
/// Table 59.15 sub-windows are mapped and filled with the erased value if
/// attach has not mapped them yet. Returns false outside the Extra-MRAM span.
pub fn claim(machine: Guest.Guest, base: u32, size: u32) Guest.Error!bool {
    if (!covers(base, size)) return false;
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
