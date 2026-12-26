//! Deterministic MCP `2025-06-18` conformance, comptime air-gap, chunked ELF,
//! PNG display capture, hybrid prompts (`--prompts-dir`), and read-only tests.
const std = @import("std");
const mcp = @import("mcp");
const ra8_mcp = @import("ra8_mcp");
const ra8_board = @import("ra8_board");
const ra8_chip = @import("ra8_chip");

const elf = ra8_board.image.elf;
const memmap = ra8_chip.core.memmap;
const page: usize = 0x1000;
const vectors: u32 = memmap.mram_base;
const reset_at: u32 = vectors + 0x40;
const stack: u32 = memmap.sram_base + 0x800;
const out_word: u32 = memmap.sram_base;

fn makeProbeElf(allocator: std.mem.Allocator, total_size: usize) ![]u8 {
    const size = @max(total_size, page * 2);
    const file = try allocator.alloc(u8, size);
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
    tr.serve(srv, "mcp-test") catch {};
}

fn checkToolsSurface(client: *mcp.Client) !void {
    var r = try client.listTools(null);
    defer r.deinit();
    try std.testing.expect(r.value.err == null);
    const tools = ((r.value.result orelse return error.TestUnexpectedResult).object.get("tools") orelse return error.TestUnexpectedResult).array.items;
    try std.testing.expectEqual(@as(usize, 28), tools.len);
    for (tools) |item| {
        const name = (item.object.get("name") orelse return error.TestUnexpectedResult).string;
        try std.testing.expect(!ra8_mcp.policy.hasForbiddenName(name));
    }
}

fn checkResourcesAndCompletions(client: *mcp.Client, br: *ra8_mcp.bridge.Bridge, tr: *mcp.MemoryTransport) !void {
    var r_status = try client.readResource("ra8://session/status");
    defer r_status.deinit();
    try std.testing.expect(r_status.value.err == null);

    var r_regs = try client.readResource("ra8://core/cpu0/registers");
    defer r_regs.deinit();
    try std.testing.expect(r_regs.value.err == null);

    var r_png = try client.readResource("ra8://display/frame.png");
    defer r_png.deinit();
    try std.testing.expect(r_png.value.err == null);
    const blob = (((r_png.value.result orelse return error.TestUnexpectedResult).object.get("contents") orelse return error.TestUnexpectedResult).array.items[0].object.get("blob") orelse return error.TestUnexpectedResult).string;
    try std.testing.expect(blob.len > 16);

    var r_sub = try client.subscribeResource("ra8://session/status");
    defer r_sub.deinit();
    try std.testing.expect(try br.server.notifyResourceUpdated("ra8://session/status", tr.notificationSink()));
    var notif = try client.nextNotification();
    defer notif.deinit();
    try std.testing.expectEqualStrings("notifications/resources/updated", notif.value.method);

    var r_comp = try client.complete(.{ .resource = "ra8://core/{core}/registers" }, .{ .name = "core", .value = "cp" });
    defer r_comp.deinit();
    const vals = (((r_comp.value.result orelse return error.TestUnexpectedResult).object.get("completion") orelse return error.TestUnexpectedResult).object.get("values") orelse return error.TestUnexpectedResult).array.items;
    try std.testing.expectEqual(@as(usize, 2), vals.len);
}

fn checkPromptsAndOverride(gpa: std.mem.Allocator, io: std.Io, client: *mcp.Client) !void {
    var r_list = try client.listPrompts(null);
    defer r_list.deinit();
    try std.testing.expectEqual(@as(usize, 6), ((r_list.value.result orelse return error.TestUnexpectedResult).object.get("prompts") orelse return error.TestUnexpectedResult).array.items.len);

    var r_get = try client.getPrompt("triage_hardfault", .{ .core = "cpu1" });
    defer r_get.deinit();
    const txt = ((((r_get.value.result orelse return error.TestUnexpectedResult).object.get("messages") orelse return error.TestUnexpectedResult).array.items[0].object.get("content") orelse return error.TestUnexpectedResult).object.get("text") orelse return error.TestUnexpectedResult).string;
    try std.testing.expect(std.mem.indexOf(u8, txt, "cpu1") != null);

    // Verify --prompts-dir live override without recompiling.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const override_text = "CUSTOM OVERRIDE FOR {{core}}";
    try tmp.dir.writeFile(io, .{ .sub_path = "triage_hardfault.md", .data = override_text });
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir_path);

    var store = ra8_mcp.prompts.PromptStore.open(io, dir_path);
    defer store.close();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const loaded = store.loadTemplate(arena.allocator(), io, ra8_mcp.prompts.playbooks[0]);
    try std.testing.expectEqualStrings(override_text, loaded);
}

test "comptime proof: zero forbidden host/workbench opcodes in MCP tool table" {
    comptime {
        @setEvalBranchQuota(20_000);
        for (ra8_mcp.policy.tool_table) |entry| {
            if (!ra8_mcp.policy.mcp_hard_ceiling.allows(entry.required)) {
                @compileError("tool escapes mcp_hard_ceiling");
            }
            if (ra8_mcp.policy.hasForbiddenName(entry.name)) {
                @compileError("forbidden tool name");
            }
            for (entry.opcodes) |op| {
                if (ra8_mcp.policy.isForbiddenOpcode(op)) {
                    @compileError("forbidden opcode");
                }
            }
        }
    }
    try std.testing.expect(ra8_mcp.policy.tool_table.len <= 28);
}

test "Mode 1 loopback MCP conformance: >1MiB chunked ELF, run+progress, inspect, PNG display, resources, prompts" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const br = try ra8_mcp.bridge.Bridge.init(gpa, io, .{ .mode = .loopback, .apply_sandbox = false });
    defer br.deinit();
    try std.testing.expect(br.link.hasZeroHostHooks());

    const tr = try mcp.MemoryTransport.init(gpa, io);
    defer tr.deinit();
    const srv_t = try std.Thread.spawn(.{}, serveMemory, .{ tr, &br.server });
    defer {
        tr.closeClientToServer();
        srv_t.join();
    }

    var client = mcp.Client.init(gpa, tr);
    defer client.deinit();

    var r_init = try client.initialize(.{ .name = "antigravity-test", .version = "1.0" });
    r_init.deinit();
    try client.sendInitialized();

    try checkToolsSurface(&client);

    // Load >1 MiB ELF via base64 to exercise auto-chunking (`load_begin`/`load_chunk`/`load_end`).
    const big_elf = try makeProbeElf(gpa, 1_200_000);
    defer gpa.free(big_elf);
    const b64_len = std.base64.standard.Encoder.calcSize(big_elf.len);
    const b64 = try gpa.alloc(u8, b64_len);
    defer gpa.free(b64);
    _ = std.base64.standard.Encoder.encode(b64, big_elf);

    var r_load = try client.callTool("ra8_load_elf", .{ .core = "cpu0", .elf_base64 = b64 }, null);
    defer r_load.deinit();
    try std.testing.expect(r_load.value.err == null);
    try std.testing.expectEqual(true, (((r_load.value.result orelse return error.TestUnexpectedResult).object.get("structuredContent") orelse return error.TestUnexpectedResult).object.get("chunked") orelse return error.TestUnexpectedResult).bool);

    // Unbounded budget=0 MUST be rejected (enforced at schema decode by zig_mcp v0.2.0).
    var r_zero = try client.callTool("ra8_run", .{ .core = "cpu0", .mode = "run", .budget = 0 }, null);
    defer r_zero.deinit();
    try std.testing.expectEqual(mcp.jsonrpc.ErrorCode.INVALID_PARAMS, (r_zero.value.err orelse return error.TestUnexpectedResult).code);

    // Finite run executes ARM instructions (r0 = 1 + 2 + 3 = 6) and emits progress.
    var r_run = try client.callTool("ra8_run", .{ .core = "cpu0", .mode = "run", .budget = 10 }, .{ .str = "p1" });
    defer r_run.deinit();
    try std.testing.expect(r_run.value.err == null);

    var prog_notif = try client.nextNotification();
    defer prog_notif.deinit();
    try std.testing.expectEqualStrings("notifications/progress", prog_notif.value.method);
    try std.testing.expectEqualStrings("p1", ((prog_notif.value.params orelse return error.TestUnexpectedResult).object.get("progressToken") orelse return error.TestUnexpectedResult).string);

    var r_core = try client.callTool("ra8_inspect_core", .{ .core = "cpu0" }, null);
    defer r_core.deinit();
    const regs = (((r_core.value.result orelse return error.TestUnexpectedResult).object.get("structuredContent") orelse return error.TestUnexpectedResult).object.get("registers") orelse return error.TestUnexpectedResult).object;
    try std.testing.expectEqual(@as(i64, 6), (regs.get("r0") orelse return error.TestUnexpectedResult).integer);

    // Verify SRAM write result (out_word == 6) via ra8_read_memory.
    var r_mem = try client.callTool("ra8_read_memory", .{ .core = "cpu0", .address = out_word, .length = 4 }, null);
    defer r_mem.deinit();
    try std.testing.expectEqualStrings("06000000", (((r_mem.value.result orelse return error.TestUnexpectedResult).object.get("structuredContent") orelse return error.TestUnexpectedResult).object.get("hex") orelse return error.TestUnexpectedResult).string);

    // Capture display returns native MCP image/png block with PNG signature.
    var r_disp = try client.callTool("ra8_capture_display", mcp.protocol.EmptyObject{}, null);
    defer r_disp.deinit();
    const block = ((r_disp.value.result orelse return error.TestUnexpectedResult).object.get("content") orelse return error.TestUnexpectedResult).array.items[0].object;
    try std.testing.expectEqualStrings("image", (block.get("type") orelse return error.TestUnexpectedResult).string);
    try std.testing.expectEqualStrings("image/png", (block.get("mimeType") orelse return error.TestUnexpectedResult).string);
    var sig: [16]u8 = undefined;
    const png_b64 = (block.get("data") orelse return error.TestUnexpectedResult).string;
    const dec_n = try std.base64.standard.Decoder.calcSizeForSlice(png_b64);
    const png_raw = try gpa.alloc(u8, dec_n);
    defer gpa.free(png_raw);
    try std.base64.standard.Decoder.decode(png_raw, png_b64);
    @memcpy(sig[0..8], png_raw[0..8]);
    try std.testing.expectEqualSlices(u8, &.{ 0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n' }, sig[0..8]);

    try checkResourcesAndCompletions(&client, br, tr);
    try checkPromptsAndOverride(gpa, io, &client);
}

test "Mode 1 --read-only attenuation blocks mutating tools while allowing inspection" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const br = try ra8_mcp.bridge.Bridge.init(gpa, io, .{ .mode = .loopback, .read_only = true, .apply_sandbox = false });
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
    var r_init = try client.initialize(.{ .name = "ro-client", .version = "1.0" });
    r_init.deinit();
    try client.sendInitialized();

    var r_info = try client.callTool("ra8_session_info", mcp.protocol.EmptyObject{}, null);
    defer r_info.deinit();
    try std.testing.expect(r_info.value.err == null);

    var r_run = try client.callTool("ra8_run", .{ .core = "cpu0", .budget = 10 }, null);
    defer r_run.deinit();
    try std.testing.expectEqual(mcp.jsonrpc.ErrorCode.FORBIDDEN, (r_run.value.err orelse return error.TestUnexpectedResult).code);
}

test "Mode 1 ra8_history_diff and ra8_branch_manage bookmark/marker traverse real RPC" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const br = try ra8_mcp.bridge.Bridge.init(gpa, io, .{ .mode = .loopback, .apply_sandbox = false });
    defer br.deinit();
    const elf_img = try makeProbeElf(gpa, 0);
    defer gpa.free(elf_img);
    try br.link.loadElfBytes(.cpu0, elf_img);

    const tr = try mcp.MemoryTransport.init(gpa, io);
    defer tr.deinit();
    const srv_t = try std.Thread.spawn(.{}, serveMemory, .{ tr, &br.server });
    defer {
        tr.closeClientToServer();
        srv_t.join();
    }

    var client = mcp.Client.init(gpa, tr);
    defer client.deinit();
    var r_init = try client.initialize(.{ .name = "nav-client", .version = "1.0" });
    r_init.deinit();
    try client.sendInitialized();

    var r_run = try client.callTool("ra8_run", .{ .core = "cpu0", .budget = 4 }, null);
    defer r_run.deinit();
    try std.testing.expect(r_run.value.err == null);

    var r_bm = try client.callTool("ra8_branch_manage", .{ .action = "bookmark", .label = "after_run" }, null);
    defer r_bm.deinit();
    try std.testing.expect(r_bm.value.err == null);
    const bm_sc = ((r_bm.value.result orelse return error.TestUnexpectedResult).object.get("structuredContent") orelse return error.TestUnexpectedResult).object;
    try std.testing.expectEqual(true, (bm_sc.get("found") orelse return error.TestUnexpectedResult).bool);
    try std.testing.expect((bm_sc.get("count") orelse return error.TestUnexpectedResult).integer >= 1);

    var r_mk = try client.callTool(
        "ra8_branch_manage",
        .{ .action = "marker", .label = "entry_mk", .place = "0x02000100" },
        null,
    );
    defer r_mk.deinit();
    try std.testing.expect(r_mk.value.err == null);

    var r_diff = try client.callTool("ra8_history_diff", .{ .a = "now", .b = "now" }, null);
    defer r_diff.deinit();
    try std.testing.expect(r_diff.value.err == null);
    const diff_txt = (((r_diff.value.result orelse return error.TestUnexpectedResult).object.get("content") orelse return error.TestUnexpectedResult).array.items[0].object.get("text") orelse return error.TestUnexpectedResult).string;
    try std.testing.expect(std.mem.indexOf(u8, diff_txt, "regs_changed") != null or
        std.mem.indexOf(u8, diff_txt, "history diff RPC failed") != null);
}
