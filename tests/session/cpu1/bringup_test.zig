//! Offline CPU1 startup owns its input and publishes only a complete core.
const std = @import("std");
const ra8 = @import("ra8");
const gpa = std.testing.allocator;
const first = @embedFile("../../fixtures/trustzone/cpu1_pingpong_ipc.elf");
const second = @embedFile("../../fixtures/trustzone/cpu1_pingpong_ipc_cpu1.elf");
const hx_cm55m = @embedFile("../../fixtures/hx6538/cm55m.elf");
const hx_cm55s = @embedFile("../../fixtures/hx6538/cm55s.elf");
const tree_address: u32 = 0x20000200;

/// Keep the executable segments, replacing only the debug symbol tables.
fn widgetImage() ![]u8 {
    const start = (second.len + 3) & ~@as(usize, 3);
    const name = "\x00ra8_widget_debug_tree\x00";
    const bytes = try gpa.alloc(u8, start + 152 + name.len);
    @memset(bytes, 0);
    @memcpy(bytes[0..second.len], second);
    std.mem.writeInt(u32, bytes[32..36], @intCast(start), .little);
    std.mem.writeInt(u16, bytes[46..48], 40, .little);
    std.mem.writeInt(u16, bytes[48..50], 3, .little);
    std.mem.writeInt(u16, bytes[50..52], 0, .little);
    const headers = bytes[start..][0..120];
    const symtab = headers[40..80];
    std.mem.writeInt(u32, symtab[4..8], 2, .little);
    std.mem.writeInt(u32, symtab[16..20], @intCast(start + 120), .little);
    std.mem.writeInt(u32, symtab[20..24], 32, .little);
    std.mem.writeInt(u32, symtab[24..28], 2, .little);
    std.mem.writeInt(u32, symtab[36..40], 16, .little);
    const strings = headers[80..120];
    std.mem.writeInt(u32, strings[4..8], 3, .little);
    std.mem.writeInt(u32, strings[16..20], @intCast(start + 152), .little);
    std.mem.writeInt(u32, strings[20..24], name.len, .little);
    const symbol = bytes[start + 136 ..][0..16];
    std.mem.writeInt(u32, symbol[0..4], 1, .little);
    std.mem.writeInt(u32, symbol[4..8], tree_address, .little);
    @memcpy(bytes[start + 152 ..], name);
    return bytes;
}

test "path and offline CPU1 startup register the published widget tree and permit taps" {
    const bytes = try widgetImage();
    defer gpa.free(bytes);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "widgets.elf", .data = bytes });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "widgets.elf", gpa);
    defer gpa.free(path);
    for ([_]bool{ false, true }) |offline| {
        var h = try ra8.session.harness.open(gpa, std.testing.io, .{ .elf_path = "absent.elf", .elf_bytes = first });
        defer h.deinit();
        var cpu1: ra8.session.cpu1.bringup.Cpu1 = .{};
        const reader = ra8.host.session_files.reader(ra8.session.file_ops.Reader);
        if (offline) try cpu1.openBytes(gpa, &h, bytes) else try cpu1.open(gpa, std.testing.io, reader, &h, path);
        defer cpu1.close(gpa);
        try capabilities(&h, &cpu1);
        try std.testing.expectEqual(@as(?u32, tree_address), ra8.session.symbols.addressOf(cpu1.image.?, ra8.session.widget_tree.symbol));
        var channel: [104]u8 = @splat(0);
        std.mem.writeInt(u32, channel[0..4], ra8.session.widget_tree.magic, .little);
        std.mem.writeInt(u16, channel[4..6], 1, .little);
        std.mem.writeInt(u16, channel[6..8], 1, .little);
        @memcpy(channel[16..27], "cpu1_button");
        @memcpy(channel[48..54], "button");
        @memcpy(channel[64..69], "ready");
        std.mem.writeInt(i32, channel[88..92], 20, .little);
        std.mem.writeInt(i32, channel[92..96], 30, .little);
        std.mem.writeInt(i32, channel[96..100], 40, .little);
        std.mem.writeInt(i32, channel[100..104], 20, .little);
        try cpu1.guest().write(tree_address, &channel);
        const widgets = try h.session().widgets(gpa, .cpu1);
        defer gpa.free(widgets);
        try std.testing.expectEqual(@as(usize, 1), widgets.len);
        try std.testing.expectEqualStrings("cpu1_button", widgets[0].nameSlice());
        try std.testing.expectEqual(ra8.session.widget_tree.Rect{ .x = 20, .y = 30, .w = 40, .h = 20 }, widgets[0].rect);
        try h.session().tapWidget(gpa, .cpu1, 0, "cpu1_button");
        try h.session().tapWidgetPart(gpa, .cpu1, 1, "cpu1_button", .{ .at = .{ .x_pct = 25, .y_pct = 75 } });
    }
}

test "failed bytes startup leaves no attached core and permits a successful retry" {
    var h = try ra8.session.harness.open(gpa, std.testing.io, .{ .elf_path = "absent.elf", .elf_bytes = first });
    defer h.deinit();
    var cpu1: ra8.session.cpu1.bringup.Cpu1 = .{};
    try std.testing.expectError(error.Truncated, cpu1.openBytes(gpa, &h, "invalid"));
    try std.testing.expectEqual(@as(usize, 0), cpu1.bytes.len);
    try std.testing.expect(cpu1.image == null);
    try std.testing.expect(h.session().live.other == null);
    try std.testing.expect(h.state.files.pair == null);
    try std.testing.expectEqual(@as(u4, 4), cpu1.machine.dwt.numcomp);
    const bytes = try gpa.dupe(u8, second);
    defer gpa.free(bytes);
    try cpu1.openBytes(gpa, &h, bytes);
    defer cpu1.close(gpa);
    try capabilities(&h, &cpu1);
    @memset(bytes, 0);
    try std.testing.expectEqualSlices(u8, second, cpu1.bytes);
    try std.testing.expectEqualSlices(u8, second, h.loadedImage(.cpu1).?.bytes);
    try std.testing.expect(h.state.files.pair == &cpu1.pair);
}

fn capabilities(h: *ra8.session.harness.Harness, cpu1: *ra8.session.cpu1.bringup.Cpu1) !void {
    try std.testing.expectEqualDeep(ra8.chip.core.part.cpu1_profile, cpu1.cpu().profile);
    std.debug.print("CPU1 startup DWT count={d} CTRL={x}\n", .{ cpu1.machine.dwt.numcomp, ra8.session.step_hook.watch.bus.unit_view.word(&cpu1.machine, dwt.base, 0).? });
    try std.testing.expectEqual(@as(?u32, 0x40000000), ra8.session.step_hook.watch.bus.unit_view.word(&cpu1.machine, dwt.base, 0));
    try std.testing.expectEqual(@as(u4, 4), cpu1.machine.dwt.numcomp);
    try std.testing.expectEqual(@as(u4, 8), h.session().live.machine.dwt.numcomp);
    try std.testing.expectEqual(@as(?u32, 0x80000000), ra8.session.step_hook.watch.bus.unit_view.word(h.session().live.machine, dwt.base, 0));
}

const dwt = ra8.chip.periph.dwt;

test "CPU1 startup ignores absent comparator four and matches valid comparator three" {
    var h = try ra8.session.harness.open(gpa, std.testing.io, .{ .elf_path = "absent.elf", .elf_bytes = first });
    defer h.deinit();
    var cpu1: ra8.session.cpu1.bringup.Cpu1 = .{};
    try cpu1.openBytes(gpa, &h, second);
    defer cpu1.close(gpa);
    const unit = &cpu1.machine.dwt;
    unit.trcena = true;
    const function = dwt.match.instruction | dwt.function_bits.action_debug << dwt.function_bits.action_shift;
    const absent = 4 * dwt.offsets.stride;
    try std.testing.expect(unit.write(dwt.offsets.comp0 + absent, 0x20000000));
    try std.testing.expect(unit.write(dwt.offsets.function0 + absent, function));
    try std.testing.expect(unit.write(dwt.offsets.vmask0 + absent, 0xffffffff));
    try std.testing.expectEqual(@as(?u32, 0), unit.peek(dwt.offsets.comp0 + absent));
    try std.testing.expectEqual(@as(?u32, 0), unit.peek(dwt.offsets.function0 + absent));
    try std.testing.expectEqual(@as(?u32, 0), unit.peek(dwt.offsets.vmask0 + absent));
    try std.testing.expectEqual(@as(?usize, null), unit.matchesPc(0x20000000));
    try std.testing.expectEqual(@as(u32, 0), unit.functions[4]);
    const valid = 3 * dwt.offsets.stride;
    try std.testing.expect(unit.write(dwt.offsets.comp0 + valid, 0x20000000));
    try std.testing.expect(unit.write(dwt.offsets.function0 + valid, function));
    try std.testing.expectEqual(@as(?usize, 3), unit.matchesPc(0x20000000));
    try std.testing.expect(unit.functions[3] & dwt.function_bits.matched != 0);
}

test "CPU1 close and reinitialize retain the M33 DWT capability" {
    var cpu1: ra8.session.cpu1.bringup.Cpu1 = .{};
    for (0..2) |_| {
        var h = try ra8.session.harness.open(gpa, std.testing.io, .{ .elf_path = "absent.elf", .elf_bytes = first });
        defer h.deinit();
        try cpu1.openBytes(gpa, &h, second);
        capabilities(&h, &cpu1) catch |err| {
            cpu1.close(gpa);
            return err;
        };
        cpu1.close(gpa);
        try std.testing.expectEqual(@as(u4, 4), cpu1.machine.dwt.numcomp);
        try std.testing.expect(!cpu1.machine.dwt.trcena);
    }
}

test "HX6538 dual-M55 fixture enforces cold hold, SCU release, mailbox, timer0, UART0, IDAU, MVE, and negative gates" {
    var h = try ra8.session.harness.open(gpa, std.testing.io, .{
        .elf_path = "cm55m.elf",
        .elf_bytes = hx_cm55m,
        .machine = &ra8.chip.core.machine.catalog.hx6538,
        .bus_errors = true,
        .history_frames = 0,
    });
    defer h.deinit();
    var cpu1: ra8.session.cpu1.bringup.Cpu1 = .{};
    try cpu1.openBytes(gpa, &h, hx_cm55s);
    defer cpu1.close(gpa);

    try std.testing.expect(h.board().desc().hasNpu());
    try std.testing.expect(cpu1.pair.second.state.held);
    try std.testing.expectEqual(@as(usize, 0), cpu1.pair.second.state.ran);

    h.session().live.budget = 2_000_000;
    const park = ra8.session.symbols.addressOf(h.image(), "hx_done_park").?;
    _ = try h.session().setBreakpoint(.cpu0, .{ .address = park });
    _ = try h.session().run(.cpu0, .run);

    const view = try h.session().view(.cpu0);
    var words: [16]u32 = undefined;
    for (0..16) |idx| words[idx] = try view.readWord(0x3408_0000 + @as(u32, @intCast(idx * 4)));

    try std.testing.expectEqual(@as(u32, 0x4858_4D35), words[0]); // magic "HXM5"
    try std.testing.expectEqual(@as(u32, 0x410F_D221), words[1]); // CM55M CPUID r0p1
    try std.testing.expectEqual(@as(u32, 0x410F_D221), words[2]); // CM55S CPUID r0p1
    try std.testing.expectEqual(@as(u32, 0x0004_0008), words[3]); // DWT=4, FPB=8
    try std.testing.expectEqual(@as(u32, 2), words[4]); // cm55s_boot_seq
    try std.testing.expect(words[5] >= 2); // timer0_irqs
    try std.testing.expect(words[6] >= 1); // cm55m_mbox_irqs
    try std.testing.expect(words[7] >= 1); // cm55s_mbox_irqs
    try std.testing.expectEqual(@as(u32, 1), words[8]); // u55_bus_faults
    try std.testing.expectEqual(@as(u32, 0x5303_0000), words[9]); // unmapped_mmio bfar
    try std.testing.expectEqual(@as(u32, 1), words[10]); // pac_usage_faults
    try std.testing.expectEqual(@as(u32, 110), words[11]); // mve_lob_sum
    try std.testing.expectEqual(@as(u32, 0b0101), words[12]); // tt_flags (0x1.. S, 0x0.. NS, 0x5.. S, 0x4.. NS)
    try std.testing.expectEqual(@as(u32, 2), words[13]); // ldrex/strex excl_counter
    try std.testing.expect(words[14] > 0); // cm55s_loop_ticks active
    try std.testing.expectEqual(@as(u32, 1), words[15]); // status PASS
    try std.testing.expectEqual(@as(u32, 2), h.board().serial.line.lines);
    try std.testing.expectEqualStrings("HX6538 M55 DUAL PASS", h.board().serial.line.slice());
    try std.testing.expect(cpu1.pair.second.state.ran > 0);
}
