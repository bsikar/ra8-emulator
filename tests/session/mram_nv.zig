//! End-to-end harness tests for durable nonvolatile extra-MRAM persistence,
//! hardware anti-rollback counters across MCU reset and fresh restarts, and
//! separation from host-controlled debugger snapshots.
const std = @import("std");
const ra8 = @import("ra8");

const arc = ra8.chip.periph.mram.arc;
const file_ops = ra8.session.file_ops;
const harness = ra8.session.harness;
const maci = ra8.chip.periph.maci;
const mram = ra8.chip.periph.mram;
const otp = ra8.chip.periph.mram.otp;

const host_files = ra8.host.session_files.cwd(file_ops.Ops);
const image_path = "tests/fixtures/dfu/current/bootloader.elf";
const enter_pe: u32 = mram.field.key | mram.field.mentry;
const leave_pe: u32 = mram.field.key;

fn reg(offset: u32) u32 {
    return mram.regs.base + offset;
}

fn incrementArcSec(unit: *mram.Mram) void {
    unit.write(reg(mram.regs.off_mentryr), 4, enter_pe);
    unit.write(reg(mram.regs.off_mcntselr), 1, arc.sel_sec);
    unit.commandWrite(1, maci.opcode.increment_counter);
    unit.commandWrite(1, maci.opcode.final);
    unit.write(reg(mram.regs.off_mentryr), 4, leave_pe);
}

fn readArcSecViaMaci(unit: *mram.Mram) u64 {
    unit.write(reg(mram.regs.off_mentryr), 4, enter_pe);
    unit.write(reg(mram.regs.off_mcntselr), 1, arc.sel_sec);
    unit.commandWrite(1, maci.opcode.read_counter);
    unit.commandWrite(1, maci.opcode.final);
    const lo: u64 = unit.read(reg(mram.regs.off_mcntdtr0), 4);
    const hi: u64 = unit.read(reg(mram.regs.off_mcntdtr1), 4);
    unit.write(reg(mram.regs.off_mentryr), 4, leave_pe);
    return lo | (hi << 32);
}

fn programOtpWord(unit: *mram.Mram, target: u32, word: u32) void {
    unit.write(reg(mram.regs.off_mentryr), 4, enter_pe);
    unit.write(reg(mram.regs.off_msaddr), 4, target);
    unit.commandWrite(1, maci.opcode.program);
    unit.commandWrite(1, 8);
    unit.commandWrite(2, @truncate(word));
    unit.commandWrite(2, @truncate(word >> 16));
    var idx: usize = 2;
    while (idx < 8) : (idx += 1) {
        unit.commandWrite(2, 0xFFFF);
    }
    unit.commandWrite(1, maci.opcode.final);
    unit.write(reg(mram.regs.off_mentryr), 4, leave_pe);
}

test "hardware ARC upgrade survives MCU reset and fresh emulator restart" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir);

    {
        var opened = try harness.open(std.testing.allocator, std.testing.io, .{
            .elf_path = image_path,
            .state_dir = dir,
            .nv_mram_name = "mram.nv",
            .files = host_files,
        });
        defer opened.deinit();

        const unit = &opened.board().options;
        const guest = opened.guest();
        try std.testing.expectEqual(@as(u32, 0), try guest.readWord(arc.window.sec_addr));

        // Authentic v1 accepted -> floor 1; authentic v2 accepted -> floor 2.
        incrementArcSec(unit);
        try std.testing.expectEqual(@as(u32, 1), @popCount(try guest.readWord(arc.window.sec_addr)));
        incrementArcSec(unit);
        try std.testing.expectEqual(@as(u32, 2), @popCount(try guest.readWord(arc.window.sec_addr)));
        try std.testing.expectEqual(@as(u64, 0b11), readArcSecViaMaci(unit));

        // Leave controller in PE mode with non-zero MCNTSELR, then trigger MCU reset.
        unit.write(reg(mram.regs.off_mentryr), 4, enter_pe);
        unit.write(reg(mram.regs.off_mcntselr), 1, arc.sel_sec);
        opened.board().requestReset(.software);

        // Volatile registers reset; nonvolatile counter survives at version 2.
        try std.testing.expectEqual(@as(u32, 0), unit.read(reg(mram.regs.off_mentryr), 4));
        try std.testing.expectEqual(@as(u32, 0), unit.read(reg(mram.regs.off_mcntselr), 4));
        try std.testing.expectEqual(@as(u32, 0b11), try guest.readWord(arc.window.sec_addr));
        try std.testing.expectEqual(@as(u64, 0b11), readArcSecViaMaci(unit));
    }

    // Fresh emulator instance reopens persisted nonvolatile extra-MRAM state.
    var reopened = try harness.open(std.testing.allocator, std.testing.io, .{
        .elf_path = image_path,
        .state_dir = dir,
        .nv_mram_name = "mram.nv",
        .files = host_files,
    });
    defer reopened.deinit();

    const unit2 = &reopened.board().options;
    const guest2 = reopened.guest();
    try std.testing.expectEqual(@as(u32, 0b11), try guest2.readWord(arc.window.sec_addr));
    try std.testing.expectEqual(@as(u64, 0b11), readArcSecViaMaci(unit2));
    const stored_floor = @popCount(try guest2.readWord(arc.window.sec_addr));
    try std.testing.expect(1 < stored_floor);
    try std.testing.expect(2 >= stored_floor);
}

test "persisted OTP overlays blank ELF option segments on fresh restart" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir);

    {
        var opened = try harness.open(std.testing.allocator, std.testing.io, .{
            .elf_path = image_path,
            .state_dir = dir,
            .nv_mram_name = "otp.nv",
            .files = host_files,
        });
        defer opened.deinit();

        programOtpWord(&opened.board().options, otp.window.lo, 2);
        try std.testing.expectEqual(@as(u32, 2), try opened.guest().readWord(otp.window.lo));
    }

    // Reopening loads the same ELF (which contains blank 0xFFFFFFFF at 0x02E0_7600)
    // and hydrates persisted OTP over it.
    var reopened = try harness.open(std.testing.allocator, std.testing.io, .{
        .elf_path = image_path,
        .state_dir = dir,
        .nv_mram_name = "otp.nv",
        .files = host_files,
    });
    defer reopened.deinit();

    try std.testing.expectEqual(@as(u32, 2), try reopened.guest().readWord(otp.window.lo));
    try std.testing.expectEqual(@as(u8, 2), reopened.board().options.otp.byte(otp.window.lo));
}

test "corrupted nonvolatile MRAM file fails closed on harness open" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir);

    {
        var out = try tmp.dir.createFile(std.testing.io, "bad.nv", .{});
        defer out.close(std.testing.io);
        var buf: [64]u8 = undefined;
        var w = out.writer(std.testing.io, &buf);
        try w.interface.writeAll("corrupted-mram-bytes");
        try w.interface.flush();
    }

    const result = harness.open(std.testing.allocator, std.testing.io, .{
        .elf_path = image_path,
        .state_dir = dir,
        .nv_mram_name = "bad.nv",
        .files = host_files,
    });
    if (result) |opened_val| {
        var opened = opened_val;
        opened.deinit();
        return error.ExpectedCorruptedNvFailure;
    } else |err| {
        try std.testing.expectEqual(mram.persist.Error.Truncated, err);
    }
}

test "debugger snapshot restore does not overwrite persisted nonvolatile MRAM" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir);

    {
        var opened = try harness.open(std.testing.allocator, std.testing.io, .{
            .elf_path = image_path,
            .state_dir = dir,
            .nv_mram_name = "nv.bin",
            .files = host_files,
        });
        defer opened.deinit();

        incrementArcSec(&opened.board().options);
        try opened.stateFiles().save("before-upgrade.ra8snap");

        incrementArcSec(&opened.board().options);
        try std.testing.expectEqual(@as(u32, 2), opened.board().options.counters.secCount());

        // Host-controlled debugger snapshot restore rewinds live session state to 1.
        try opened.stateFiles().restore("before-upgrade.ra8snap");
        try std.testing.expectEqual(@as(u32, 1), opened.board().options.counters.secCount());
        try std.testing.expectEqual(@as(u32, 0b1), try opened.guest().readWord(arc.window.sec_addr));
    }

    // Reopening the nonvolatile backing still sees version 2, proving debugger
    // time-travel did not roll back the host nonvolatile store.
    var reopened = try harness.open(std.testing.allocator, std.testing.io, .{
        .elf_path = image_path,
        .state_dir = dir,
        .nv_mram_name = "nv.bin",
        .files = host_files,
    });
    defer reopened.deinit();
    try std.testing.expectEqual(@as(u32, 2), reopened.board().options.counters.secCount());
    try std.testing.expectEqual(@as(u32, 0b11), try reopened.guest().readWord(arc.window.sec_addr));
}

test "nv_mram_rollback = .rollback_host rewinds host nonvolatile MRAM on snapshot restore" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir);

    {
        var opened = try harness.open(std.testing.allocator, std.testing.io, .{
            .elf_path = image_path,
            .state_dir = dir,
            .nv_mram_name = "nv-rb.bin",
            .nv_mram_rollback = .rollback_host,
            .files = host_files,
        });
        defer opened.deinit();

        incrementArcSec(&opened.board().options);
        try opened.stateFiles().save("before-rb.ra8snap");
        incrementArcSec(&opened.board().options);
        try std.testing.expectEqual(@as(u32, 2), opened.board().options.counters.secCount());

        try opened.stateFiles().restore("before-rb.ra8snap");
        try std.testing.expectEqual(@as(u32, 1), opened.board().options.counters.secCount());
    }

    var reopened = try harness.open(std.testing.allocator, std.testing.io, .{
        .elf_path = image_path,
        .state_dir = dir,
        .nv_mram_name = "nv-rb.bin",
        .files = host_files,
    });
    defer reopened.deinit();
    try std.testing.expectEqual(@as(u32, 1), reopened.board().options.counters.secCount());
}

test "nv_mram_rollback = .preserve_live keeps live MRAM counters across snapshot restore" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir);

    var opened = try harness.open(std.testing.allocator, std.testing.io, .{
        .elf_path = image_path,
        .state_dir = dir,
        .nv_mram_name = "nv-live.bin",
        .nv_mram_rollback = .preserve_live,
        .files = host_files,
    });
    defer opened.deinit();

    incrementArcSec(&opened.board().options);
    try opened.stateFiles().save("before-live.ra8snap");
    incrementArcSec(&opened.board().options);
    try std.testing.expectEqual(@as(u32, 2), opened.board().options.counters.secCount());

    try opened.stateFiles().restore("before-live.ra8snap");
    try std.testing.expectEqual(@as(u32, 2), opened.board().options.counters.secCount());
}
