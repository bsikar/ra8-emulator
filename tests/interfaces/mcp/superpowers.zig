//! Live MCP-to-RPC integration tests covering all RA8EMU-1597 wired opcodes:
//! `0x01D1`, `0x01D3`, `0x01D4`, `0x01D6`, `0x01D7`, `0x01D9`, `0x01DA`,
//! `0x01DB`, `0x01DC`, `0x01E0..0x01E3`, `.locals`/`.locals_at`, display
//! `fallback_placeholder`, and `ra8_lab_capture` (`logic`, `audio`, `coverage`).
const mcp = @import("mcp");
const ra8_board = @import("ra8_board");
const ra8_chip = @import("ra8_chip");
const ra8_mcp = @import("ra8_mcp");
const std = @import("std");

const elf = ra8_board.image.elf;
const memmap = ra8_chip.core.memmap;
const page: usize = 0x1000;
const vectors: u32 = memmap.mram_base;
const reset_at: u32 = vectors + 0x40;
const stack: u32 = memmap.sram_base + 0x800;
const out_word: u32 = memmap.sram_base;
const far_marker_addr: u32 = memmap.sram_base + 0x12000;

fn makeProbeElf(allocator: std.mem.Allocator) ![]u8 {
    const file = try allocator.alloc(u8, page * 2);
    @memset(file, 0);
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
        .e_entry = reset_at | 1,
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
        .p_offset = page,
        .p_vaddr = vectors,
        .p_paddr = vectors,
        .p_filesz = 0x100,
        .p_memsz = 0x100,
        .p_flags = 5,
        .p_align = 4,
    };
    std.mem.writeInt(u32, file[page..][0..4], stack, .little);
    std.mem.writeInt(u32, file[page + 4 ..][0..4], reset_at | 1, .little);
    // movs r0, #1; adds r0, #2; adds r0, #3; ldr r1, [pc, #8]; str r0, [r1]; b .
    const code = [_]u16{ 0x2001, 0x3002, 0x3003, 0x4902, 0x6008, 0xE7FE, 0xBF00, 0xBF00 };
    for (code, 0..) |hw, i| {
        std.mem.writeInt(u16, file[page + 0x40 + i * 2 ..][0..2], hw, .little);
    }
    std.mem.writeInt(u32, file[page + 0x50 ..][0..4], out_word, .little);
    return file;
}

fn serveMemory(tr: *mcp.MemoryTransport, srv: *mcp.Server) void {
    tr.serve(srv, "mcp-superpowers") catch {};
}

fn structuredObj(res: std.json.Value) !std.json.ObjectMap {
    const obj = res.object;
    if (obj.get("isError")) |ie| {
        if (ie == .bool and ie.bool) return error.UnexpectedToolError;
    }
    const sc = obj.get("structuredContent") orelse return error.MissingStructuredContent;
    return sc.object;
}

fn firstText(res: std.json.Value) ![]const u8 {
    const arr = (res.object.get("content") orelse return error.MissingContent).array.items;
    if (arr.len == 0) return error.MissingContent;
    return (arr[0].object.get("text") orelse return error.MissingText).string;
}

fn checkPointsAndSearch(client: *mcp.Client) !void {
    var r_bp = try client.callTool("ra8_breakpoint_manage", .{
        .core = "cpu0",
        .action = "set",
        .address = reset_at + 4,
    }, null);
    defer r_bp.deinit();
    try std.testing.expect(r_bp.value.err == null);

    var r_wp = try client.callTool("ra8_watchpoint_manage", .{
        .core = "cpu0",
        .action = "set",
        .first = out_word,
        .last = out_word + 3,
        .access = "write",
    }, null);
    defer r_wp.deinit();
    try std.testing.expect(r_wp.value.err == null);

    // 0x01D1 list_points returns real breakpoints + watchpoints (no RA8EMU-1506 stub).
    var r_pts = try client.callTool("ra8_points_list", .{ .core = "cpu0" }, null);
    defer r_pts.deinit();
    const pts_sc = try structuredObj(r_pts.value.result orelse return error.TestUnexpectedResult);
    try std.testing.expectEqual(@as(i64, 1), pts_sc.get("breakpoint_count").?.integer);
    try std.testing.expectEqual(@as(i64, 1), pts_sc.get("watchpoint_count").?.integer);
    try std.testing.expectEqual(@as(usize, 2), pts_sc.get("points").?.array.items.len);

    // Clear points before running.
    var r_cbp = try client.callTool("ra8_breakpoint_manage", .{
        .core = "cpu0",
        .action = "clear",
        .address = reset_at + 4,
    }, null);
    defer r_cbp.deinit();
    var r_cwp = try client.callTool("ra8_watchpoint_manage", .{
        .core = "cpu0",
        .action = "clear",
        .first = out_word,
        .last = out_word + 3,
        .access = "write",
    }, null);
    defer r_cwp.deinit();

    // Run 10 instructions so SRAM out_word is written and coverage records blocks.
    var r_run = try client.callTool("ra8_run", .{ .core = "cpu0", .mode = "run", .budget = 10 }, null);
    defer r_run.deinit();
    try std.testing.expect(r_run.value.err == null);

    // Write marker beyond 64 KiB and verify 0x01D7 server-side memory_search finds it.
    var r_wr = try client.callTool("ra8_write_state", .{
        .core = "cpu0",
        .kind = "memory",
        .address = far_marker_addr,
        .hex_bytes = "deadbeef",
    }, null);
    defer r_wr.deinit();
    try std.testing.expect(r_wr.value.err == null);

    var r_srch = try client.callTool("ra8_search_memory", .{
        .core = "cpu0",
        .pattern_hex = "deadbeef",
        .start = memmap.sram_base,
        .length = 128 * 1024,
        .max_hits = 8,
    }, null);
    defer r_srch.deinit();
    const srch_sc = try structuredObj(r_srch.value.result orelse return error.TestUnexpectedResult);
    try std.testing.expectEqual(@as(i64, 128 * 1024), srch_sc.get("scanned_bytes").?.integer);
    try std.testing.expectEqual(@as(i64, 1), srch_sc.get("hit_count").?.integer);
    try std.testing.expectEqual(@as(i64, far_marker_addr), srch_sc.get("matches").?.array.items[0].integer);
}

fn checkInspectAndAnalysis(client: *mcp.Client) !void {
    // 0x01D3 decomp_function via ra8_disasm_or_decomp(mode=decomp).
    var r_dec = try client.callTool("ra8_disasm_or_decomp", .{
        .core = "cpu0",
        .mode = "decomp",
        .address = reset_at,
        .count = 32,
    }, null);
    defer r_dec.deinit();
    const dec_sc = try structuredObj(r_dec.value.result orelse return error.TestUnexpectedResult);
    try std.testing.expectEqualStrings("decomp", dec_sc.get("mode").?.string);
    try std.testing.expect(dec_sc.get("text").?.string.len > 0);

    // Backtrace + locals (.locals for frame 0, .locals_at for frame 1).
    var r_bt0 = try client.callTool("ra8_backtrace_and_locals", .{ .core = "cpu0" }, null);
    defer r_bt0.deinit();
    const bt0_sc = try structuredObj(r_bt0.value.result orelse return error.TestUnexpectedResult);
    try std.testing.expect(bt0_sc.get("locals") != null);
    var r_bt1 = try client.callTool("ra8_backtrace_and_locals", .{ .core = "cpu0", .frame = 1 }, null);
    defer r_bt1.deinit();
    const bt1_sc = try structuredObj(r_bt1.value.result orelse return error.TestUnexpectedResult);
    try std.testing.expectEqual(@as(i64, 1), bt1_sc.get("frame").?.integer);

    // 0x01D4 rtos_snapshot, 0x01D6 symbols_query, 0x01DC dual_core_sync_status.
    var r_rtos = try client.callTool("ra8_inspect_system", .{ .core = "cpu0", .kind = "rtos_snapshot" }, null);
    defer r_rtos.deinit();
    const rtos_sc = try structuredObj(r_rtos.value.result orelse return error.TestUnexpectedResult);
    try std.testing.expect(rtos_sc.get("rtos_detected") != null);

    var r_syms = try client.callTool("ra8_inspect_system", .{
        .core = "cpu0",
        .kind = "symbols_query",
        .query = "",
    }, null);
    defer r_syms.deinit();
    const syms_sc = try structuredObj(r_syms.value.result orelse return error.TestUnexpectedResult);
    try std.testing.expect(syms_sc.get("symbols") != null);

    var r_dc = try client.callTool("ra8_inspect_system", .{ .core = "cpu0", .kind = "dual_core_sync_status" }, null);
    defer r_dc.deinit();
    const dc_sc = try structuredObj(r_dc.value.result orelse return error.TestUnexpectedResult);
    try std.testing.expect(dc_sc.get("cpu0_retired").?.integer > 0);

    // 0x01DA speculate_probe (plain + fault_spec intervention wiring).
    var r_spec = try client.callTool("ra8_speculate_probe", .{ .core = "cpu0", .budget = 8 }, null);
    defer r_spec.deinit();
    const spec_sc = try structuredObj(r_spec.value.result orelse return error.TestUnexpectedResult);
    try std.testing.expect(spec_sc.get("steps_run").?.integer > 0);
    try std.testing.expectEqual(@as(usize, 32), spec_sc.get("parent_digest").?.string.len);

    var r_spec_fault = try client.callTool("ra8_speculate_probe", .{
        .core = "cpu0",
        .budget = 4,
        .fault_spec = "invalid-fault-spec",
    }, null);
    defer r_spec_fault.deinit();
    try std.testing.expectEqual(true, (r_spec_fault.value.result orelse return error.TestUnexpectedResult).object.get("isError").?.bool);

    // 0x01DB reverse_watch_bisect.
    var r_rwb = try client.callTool("ra8_reverse_watch_bisect", .{
        .core = "cpu0",
        .address = out_word,
        .size = 4,
        .max_steps = 256,
    }, null);
    defer r_rwb.deinit();
    const rwb_sc = try structuredObj(r_rwb.value.result orelse return error.TestUnexpectedResult);
    try std.testing.expect(rwb_sc.get("detail") != null);

    // 0x01D9 regression_compare against candidate ELF in --elf-root.
    var r_reg = try client.callTool("ra8_regression_compare", .{
        .core = "cpu0",
        .candidate_elf = "probe.elf",
        .budget_steps = 16,
    }, null);
    defer r_reg.deinit();
    const reg_sc = try structuredObj(r_reg.value.result orelse return error.TestUnexpectedResult);
    try std.testing.expect(reg_sc.get("verdict") != null);
}

fn checkLeaseDisplayAndLab(client: *mcp.Client) !void {
    // 0x01E0..0x01E3 daemon-backed ra8_lease_manage.
    var r_st0 = try client.callTool("ra8_lease_manage", .{ .action = "status" }, null);
    defer r_st0.deinit();
    const st0 = try structuredObj(r_st0.value.result orelse return error.TestUnexpectedResult);
    try std.testing.expectEqual(false, st0.get("active").?.bool);

    var r_acq = try client.callTool("ra8_lease_manage", .{ .action = "acquire", .ttl_seconds = 25 }, null);
    defer r_acq.deinit();
    const acq = try structuredObj(r_acq.value.result orelse return error.TestUnexpectedResult);
    try std.testing.expectEqual(true, acq.get("active").?.bool);
    try std.testing.expectEqual(true, acq.get("lease_held").?.bool);
    try std.testing.expect(acq.get("ttl_remaining_ms").?.integer > 0);
    try std.testing.expect(acq.get("ttl_remaining_ms").?.integer <= 25_000);

    var r_info = try client.callTool("ra8_session_info", mcp.protocol.EmptyObject{}, null);
    defer r_info.deinit();
    const info_sc = try structuredObj(r_info.value.result orelse return error.TestUnexpectedResult);
    try std.testing.expectEqual(true, info_sc.get("lease_held").?.bool);

    var r_ren = try client.callTool("ra8_lease_manage", .{ .action = "renew", .ttl_seconds = 45 }, null);
    defer r_ren.deinit();
    const ren = try structuredObj(r_ren.value.result orelse return error.TestUnexpectedResult);
    try std.testing.expectEqual(true, ren.get("lease_held").?.bool);
    try std.testing.expect(ren.get("ttl_remaining_ms").?.integer > 25_000);

    var r_rel = try client.callTool("ra8_lease_manage", .{ .action = "release" }, null);
    defer r_rel.deinit();
    const rel = try structuredObj(r_rel.value.result orelse return error.TestUnexpectedResult);
    try std.testing.expectEqual(false, rel.get("active").?.bool);
    try std.testing.expectEqual(false, rel.get("lease_held").?.bool);

    // ra8_capture_display respects fallback_placeholder=false.
    var r_nodisp = try client.callTool("ra8_capture_display", .{ .fallback_placeholder = false }, null);
    defer r_nodisp.deinit();
    try std.testing.expectEqual(true, (r_nodisp.value.result orelse return error.TestUnexpectedResult).object.get("isError").?.bool);

    var r_disp = try client.callTool("ra8_capture_display", .{ .fallback_placeholder = true }, null);
    defer r_disp.deinit();
    const block = (r_disp.value.result orelse return error.TestUnexpectedResult).object.get("content").?.array.items[0].object;
    try std.testing.expectEqualStrings("image/png", block.get("mimeType").?.string);

    // ra8_lab_capture: logic, audio (since_seq + PCM payload), coverage, uart_tail.
    var r_logic = try client.callTool("ra8_lab_capture", .{ .kind = "logic" }, null);
    defer r_logic.deinit();
    const logic_txt = try firstText(r_logic.value.result orelse return error.TestUnexpectedResult);
    try std.testing.expect(std.mem.indexOf(u8, logic_txt, "\"channels\"") != null);

    var r_audio = try client.callTool("ra8_lab_capture", .{ .kind = "audio", .since_seq = 0, .max_events = 64 }, null);
    defer r_audio.deinit();
    const audio_sc = try structuredObj(r_audio.value.result orelse return error.TestUnexpectedResult);
    try std.testing.expectEqual(@as(i64, 48000), audio_sc.get("sample_rate").?.integer);
    try std.testing.expectEqual(@as(i64, 16), audio_sc.get("bits_per_sample").?.integer);
    try std.testing.expect(audio_sc.get("pcm_le16_base64") != null);

    var r_cov = try client.callTool("ra8_lab_capture", .{ .kind = "coverage", .core = "cpu0" }, null);
    defer r_cov.deinit();
    const cov_txt = try firstText(r_cov.value.result orelse return error.TestUnexpectedResult);
    try std.testing.expect(std.mem.indexOf(u8, cov_txt, "\"summary\"") != null);

    var r_uart = try client.callTool("ra8_lab_capture", .{ .kind = "uart_tail", .since_seq = 0 }, null);
    defer r_uart.deinit();
    const uart_sc = try structuredObj(r_uart.value.result orelse return error.TestUnexpectedResult);
    try std.testing.expectEqualStrings("uart_tail", uart_sc.get("kind").?.string);
}

test "RA8EMU-1597 live MCP-to-RPC superpower tools, leases, display, and lab capture" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const probe = try makeProbeElf(gpa);
    defer gpa.free(probe);
    try tmp.dir.writeFile(io, .{ .sub_path = "probe.elf", .data = probe });

    const root_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root_path);

    const br = try ra8_mcp.bridge.Bridge.init(gpa, io, .{
        .mode = .loopback,
        .elf_root = root_path,
        .apply_sandbox = false,
    });
    defer br.deinit();

    const tr = try mcp.MemoryTransport.init(gpa, io);
    defer tr.deinit();
    const srv_t = try std.Thread.spawn(.{}, serveMemory, .{ tr, &br.server });
    defer {
        tr.closeClientToServer();
        srv_t.join();
    }

    var client = mcp.Client.init(gpa, tr);
    defer client.deinit();
    var r_init = try client.initialize(.{ .name = "superpowers-test", .version = "1.0" });
    r_init.deinit();
    try client.sendInitialized();

    var r_load = try client.callTool("ra8_load_elf", .{ .core = "cpu0", .path = "probe.elf" }, null);
    defer r_load.deinit();
    try std.testing.expect(r_load.value.err == null);

    try checkPointsAndSearch(&client);
    try checkInspectAndAnalysis(&client);
    try checkLeaseDisplayAndLab(&client);
}
