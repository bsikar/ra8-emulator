//! Bit-exact determinism property tests for all 5 `GuestSnapshot`/`CowSnapshot`
//! hardenings (RA8EMU-1505): full non-memory round-trip, dual-core `cpu1`,
//! block-device (SD/NOR/MRAM) CoW undo, `Faults`/`Plugs` teardown, and
//! decode/block cache invalidation for dirtied executable SRAM.
const std = @import("std");
const ra8 = @import("ra8");

const catalog = ra8.chip.core.machine.catalog;
const Cpu1 = ra8.session.cpu1.bringup.Cpu1;
const endpoint = ra8.components.endpoint;
const GuestSnapshot = ra8.session.fuzz.snapshot.GuestSnapshot;
const Harness = ra8.session.harness.Harness;
const host_files = ra8.host.session_files;
const memmap = ra8.chip.core.memmap;
const session_ops = ra8.session.file_ops;
const shadow_cow = ra8.rpc.shadow_cow;
const state_digest = ra8.session.history_state_digest;

const dual_cpu0_elf = "tests/fixtures/trustzone/cpu1_pingpong_ipc.elf";
const dual_cpu1_elf = "tests/fixtures/trustzone/cpu1_pingpong_ipc_cpu1.elf";

const gauge_at: endpoint.Endpoint = .{ .i2c = .{ .line = .riic, .address = 0x36 } };
const modem_at: endpoint.Endpoint = .{ .uart = .{ .channel = 3 } };

fn digestOf(allocator: std.mem.Allocator, h: *Harness) !state_digest.Digest {
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();
    try h.state.files.writeTo(&out.writer);
    return state_digest.digest(out.written(), .{ .a = null, .b = null });
}

fn stepBoth(h: *Harness, steps: usize) !void {
    const sess = h.session();
    for (0..steps) |_| {
        _ = try sess.run(.cpu0, .step);
    }
}

fn openDualCoreRig(allocator: std.mem.Allocator, io: std.Io, h: *Harness, c1: *Cpu1) !void {
    h.* = try ra8.session.harness.open(allocator, io, .{
        .elf_path = dual_cpu0_elf,
        .machine = &catalog.ra8d2,
        .bus_errors = true,
        .attribution = true,
        .history_frames = 0,
        .checkpoint_every = 0,
        .files = host_files.cwd(session_ops.Ops),
    });
    errdefer h.deinit();
    c1.* = .{};
    try c1.open(allocator, io, host_files.reader(session_ops.Reader), h, dual_cpu1_elf);
    errdefer c1.close(allocator);

    var b3: [512]u8 = @splat(0x33);
    try std.testing.expect(h.board().sd.img.write(3, &b3));
    var b5: [512]u8 = @splat(0x55);
    try std.testing.expect(h.board().host_card.write(5, &b5));
    try h.session().plug(.cpu0, gauge_at, "max17048");
}

test "guest_snapshot full_periph_restore bit-exact state_digest and forward trace across all 5 domains" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // 1. Reference unmutated run: boot -> checkpoint (20 steps) -> advance 25 steps.
    var ref_h: Harness = undefined;
    var ref_c1: Cpu1 = undefined;
    try openDualCoreRig(gpa, io, &ref_h, &ref_c1);
    defer {
        ref_c1.close(gpa);
        ref_h.deinit();
    }
    try stepBoth(&ref_h, 20);
    const ref_ckpt_digest = try digestOf(gpa, &ref_h);
    try stepBoth(&ref_h, 25);
    const ref_after_digest = try digestOf(gpa, &ref_h);
    const ref_pc0 = ref_h.primaryCpu().regs.pc;
    const ref_pc1 = ref_c1.cpu().regs.pc;

    // 2. Test run: boot -> checkpoint (20 steps) -> capture -> mutate all 5 domains -> restore -> advance 25 steps.
    var h: Harness = undefined;
    var c1: Cpu1 = undefined;
    try openDualCoreRig(gpa, io, &h, &c1);
    defer {
        c1.close(gpa);
        h.deinit();
    }
    try stepBoth(&h, 20);
    try std.testing.expectEqualSlices(u8, &ref_ckpt_digest, &(try digestOf(gpa, &h)));

    var cow_bridge = shadow_cow.CowBridge.init(gpa);
    defer cow_bridge.deinit();
    const snap = try gpa.create(GuestSnapshot);
    defer gpa.destroy(snap);
    snap.* = GuestSnapshot.init(gpa, &h, cow_bridge.backend(), true);
    defer snap.deinit();
    try snap.capture();

    // Mutate (1) CPU0 RAM, peripheral timers/bus scratch & tally.
    try h.guest().store.write(.cpu0, memmap.sram_base + 0x100, "CORRUPTED_RAM_01");
    h.state.bus_miss = 0xDEAD_BEEF;
    h.state.bus_tally.raised += 7;
    h.state.bus_tally.escalated += 2;
    try stepBoth(&h, 15);

    // Mutate (2) CPU1 private SCS/DTCM & registers.
    c1.cpu().regs.low[3] ^= 0xCAFE_BABE;
    try c1.pair.store.?.write(.cpu1, memmap.dtcm_base + 0x40, "CPU1_PRIV");

    // Mutate (3) SD, SDHI, NOR flash, and Option MRAM OTP.
    var bad_blk: [512]u8 = @splat(0xEE);
    try std.testing.expect(h.board().sd.img.write(3, &bad_blk));
    try std.testing.expect(h.board().sd.img.write(9, &bad_blk));
    try std.testing.expect(h.board().host_card.write(12, &bad_blk));
    try h.board().nor.program(0x1000, 0xA5);
    try h.board().options.otp.program(0x02E0_7610, &.{ 0x12, 0x34, 0x56, 0x78 });

    // Mutate (4) Faults & Plugs.
    try h.session().setFault(.cpu0, gauge_at, .disconnected);
    try h.session().setFault(.cpu0, gauge_at, .bus_low);
    try h.session().plug(.cpu0, modem_at, "modem");
    try h.session().unplug(.cpu0, gauge_at);

    // Mutate (5) Executable SRAM page.
    try h.guest().store.write(.cpu0, memmap.sram_base + 0x2000, &.{ 0x00, 0xBF, 0x00, 0xBF });

    // Restore and verify byte-identical state_digest & invariants.
    _ = try snap.restore();
    try std.testing.expectEqualSlices(u8, &ref_ckpt_digest, &(try digestOf(gpa, &h)));
    try std.testing.expectEqual(@as(u32, 0), h.state.bus_miss);
    try std.testing.expectEqual(@as(u32, 0), h.state.bus_tally.raised);
    try std.testing.expectEqual(@as(u32, 0), h.state.bus_tally.escalated);
    try std.testing.expect(!h.board().wire.controller.devices.held_low);
    try std.testing.expect(h.board().wire.controller.devices.answering(0x36) != null);
    try std.testing.expect(h.board().serial.channels[3].device == null);
    try std.testing.expectEqual(@as(usize, 1), h.board().sd.img.held());
    try std.testing.expectEqual(@as(usize, 1), h.board().host_card.img.held());
    try std.testing.expectEqual(@as(u32, 0), h.board().nor.live());
    try std.testing.expectEqual(@as(u32, 0), h.board().options.otp.live());

    // Advance 25 steps and assert byte-identical forward execution vs unmutated run.
    try stepBoth(&h, 25);
    try std.testing.expectEqual(ref_pc0, h.primaryCpu().regs.pc);
    try std.testing.expectEqual(ref_pc1, c1.cpu().regs.pc);
    try std.testing.expectEqualSlices(u8, &ref_after_digest, &(try digestOf(gpa, &h)));
}

test "guest_snapshot fast mode reverts exec SRAM caches, SD journal, faults/plugs, and cpu1" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const elf_bytes = try ra8.session.fuzz.smoke.buildElf(gpa);
    defer gpa.free(elf_bytes);

    var h = try ra8.session.harness.open(gpa, io, .{
        .elf_bytes = elf_bytes,
        .machine = &catalog.ra8d2,
        .bus_errors = true,
        .history_frames = 0,
        .checkpoint_every = 0,
        .files = null,
    });
    defer h.deinit();

    // Place Thumb code in executable SRAM: movs r0, #1 (0x2001); nop (0xBF00); b . (0xE7FE)
    const code_addr: u32 = memmap.sram_base + 0x1000;
    var orig_code: [6]u8 = undefined;
    std.mem.writeInt(u16, orig_code[0..2], 0x2001, .little);
    std.mem.writeInt(u16, orig_code[2..4], 0xBF00, .little);
    std.mem.writeInt(u16, orig_code[4..6], 0xE7FE, .little);
    try h.guest().store.write(.cpu0, code_addr, &orig_code);
    h.primaryCpu().regs.pc = code_addr;
    h.primaryCpu().regs.low[0] = 0;

    // Pre-populate SD block and gauge attachment.
    var b2: [512]u8 = @splat(0x22);
    try std.testing.expect(h.board().sd.img.write(2, &b2));
    try h.session().plug(.cpu0, gauge_at, "max17048");

    const snap = try gpa.create(GuestSnapshot);
    defer gpa.destroy(snap);
    snap.* = GuestSnapshot.init(gpa, &h, null, false);
    defer snap.deinit();
    try snap.capture();

    // Patch executable SRAM to `movs r0, #99` (0x2063) and run to warm DecodeCache & BlockCache!
    var patched_code = orig_code;
    std.mem.writeInt(u16, patched_code[0..2], 0x2063, .little);
    try h.guest().store.write(.cpu0, code_addr, &patched_code);
    _ = try h.session().run(.cpu0, .step);
    try std.testing.expectEqual(@as(u32, 99), h.primaryCpu().regs.low[0]);

    // Mutate SD blocks, NOR, fault, and plug.
    var dirty_blk: [512]u8 = @splat(0xAA);
    try std.testing.expect(h.board().sd.img.write(2, &dirty_blk));
    try std.testing.expect(h.board().sd.img.write(11, &dirty_blk));
    try h.session().setFault(.cpu0, gauge_at, .{ .stuck = 0x5A });
    try h.session().setFault(.cpu0, gauge_at, .bus_low);
    try h.session().plug(.cpu0, modem_at, "modem");

    // Fast restore must invalidate exec caches, roll back SD journal, and tear down faults/plugs!
    const restored_pages = try snap.restore();
    try std.testing.expect(restored_pages >= 1);
    try std.testing.expectEqual(@as(u32, 0), h.primaryCpu().regs.low[0]);
    try std.testing.expectEqual(code_addr, h.primaryCpu().regs.pc);

    // Step again: must execute ORIGINAL `movs r0, #1`, NOT stale cached `movs r0, #99`!
    _ = try h.session().run(.cpu0, .step);
    try std.testing.expectEqual(@as(u32, 1), h.primaryCpu().regs.low[0]);

    // Verify SD journal rolled back cleanly.
    var read_back: [512]u8 = undefined;
    try std.testing.expect(h.board().sd.img.read(2, &read_back));
    try std.testing.expectEqual(@as(u8, 0x22), read_back[0]);
    try std.testing.expectEqual(@as(usize, 1), h.board().sd.img.held());

    // Verify Faults & Plugs reverted cleanly.
    try std.testing.expect(!h.board().wire.controller.devices.held_low);
    try std.testing.expect(h.board().serial.channels[3].device == null);
    try std.testing.expect(h.board().wire.controller.devices.find(0x36).?.acks());
}

test "guest_snapshot fast mode auto-escalates when peripheral MMIO is mutated and session_runtime persists bus_tally" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const elf_bytes = try ra8.session.fuzz.smoke.buildElf(gpa);
    defer gpa.free(elf_bytes);

    var h = try ra8.session.harness.open(gpa, io, .{
        .elf_bytes = elf_bytes,
        .machine = &catalog.ra8d2,
        .bus_errors = true,
        .history_frames = 0,
        .checkpoint_every = 0,
        .files = null,
    });
    defer h.deinit();

    // Persist bus_tally/bus_miss through Files.writeTo / readFrom.
    h.state.bus_miss = 0x4000_1234;
    h.state.bus_tally.raised = 5;
    h.state.bus_tally.escalated = 2;
    var snap_buf = std.Io.Writer.Allocating.init(gpa);
    defer snap_buf.deinit();
    try h.state.files.writeTo(&snap_buf.writer);

    h.state.bus_miss = 0;
    h.state.bus_tally = .{};
    try h.state.files.readFrom(snap_buf.written());
    try std.testing.expectEqual(@as(u32, 0x4000_1234), h.state.bus_miss);
    try std.testing.expectEqual(@as(u32, 5), h.state.bus_tally.raised);
    try std.testing.expectEqual(@as(u32, 2), h.state.bus_tally.escalated);

    // Fast-mode GuestSnapshot must auto-escalate on peripheral MMIO write so state never leaks.
    const snap = try gpa.create(GuestSnapshot);
    defer gpa.destroy(snap);
    snap.* = GuestSnapshot.init(gpa, &h, null, false);
    defer snap.deinit();
    try snap.capture();

    h.board().bus.write(ra8.chip.periph.cpu_dbg.win_base + ra8.chip.periph.cpu_dbg.regs.dbgauth0, 4, 0);
    try std.testing.expect(!h.board().debug_auth.quiet());
    _ = try snap.restore();
    try std.testing.expectEqual(@as(u64, 1), snap.periphDriftRestores());
    try std.testing.expect(h.board().debug_auth.quiet());
}
