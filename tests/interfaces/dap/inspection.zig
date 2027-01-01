const std = @import("std");
const ra8 = @import("ra8");
const fixture = @import("fixture.zig");

test "stop handles read Session registers and expire on resume" {
    var f: fixture.Fixture = .{};
    try f.init();
    defer f.deinit();
    try fixture.connect(&f.adapter);
    try f.session.setRegister(.cpu0, .r0, 42);
    // Attach advanced the handle epoch to 2: frame 128, registers 256.
    try fixture.expectSend(&f.adapter,
        \\{"seq":4,"type":"request","command":"scopes","arguments":{"frameId":128}}
    , "\"variablesReference\":256");
    try fixture.expectSend(&f.adapter,
        \\{"seq":5,"type":"request","command":"variables","arguments":{"variablesReference":256}}
    , "0x0000002A");
    try fixture.expectSend(&f.adapter,
        \\{"seq":6,"type":"request","command":"stepIn","arguments":{"threadId":1,"granularity":"instruction"}}
    , "\"success\":true");
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try f.adapter.pump(&out.writer);
    try fixture.expectSend(&f.adapter,
        \\{"seq":7,"type":"request","command":"variables","arguments":{"variablesReference":256}}
    , "InvalidReference");
    try fixture.expectSend(&f.adapter,
        \\{"seq":8,"type":"request","command":"stackTrace","arguments":{"threadId":1,"startFrame":100}}
    , "\"stackFrames\":[]");
}

test "DAP resolves DW_OP_fbreg locals, >4B structs, caller frame scopes, and DWARF statement stepping" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var opened = try ra8.session.harness.open(gpa, io, .{
        .elf_path = "tests/fixtures/uart/uart_irq_echo.elf",
        .files = ra8.host.session_files.cwd(ra8.session.file_ops.Ops),
        .history_frames = 32,
    });
    defer opened.deinit();
    const sess = opened.session();
    const sci_init: u32 = 0x0200_1974;
    _ = try sess.setBreakpoint(.cpu0, .{ .address = sci_init });
    sess.live.budget = 200_000;
    _ = try sess.run(.cpu0, .cont);
    try std.testing.expectEqual(sci_init, try sess.register(.cpu0, .pc));

    var adapter: ra8.dap.adapter.Adapter = .{
        .allocator = gpa,
        .target = .{ .session = sess, .images = .{ opened.image(), null } },
    };
    defer adapter.deinit();
    try fixture.connect(&adapter);

    // Caller frame 1 (id 129 = epoch 2 * 64 + 1) exposes non-empty scopes & sci_cfg (>4B DW_OP_fbreg local).
    try fixture.expectSend(&adapter,
        \\{"seq":10,"type":"request","command":"scopes","arguments":{"frameId":129}}
    , "\"variablesReference\":259");
    const caller_regs = try fixture.send(&adapter,
        \\{"seq":11,"type":"request","command":"variables","arguments":{"variablesReference":258}}
    );
    defer gpa.free(caller_regs);
    try std.testing.expect(std.mem.indexOf(u8, caller_regs, "\"name\":\"sp\"") != null);
    const caller_locals = try fixture.send(&adapter,
        \\{"seq":12,"type":"request","command":"variables","arguments":{"variablesReference":259}}
    );
    defer gpa.free(caller_locals);
    const cfg_at = std.mem.indexOf(u8, caller_locals, "\"name\":\"sci_cfg\"") orelse return error.MissingSciCfg;
    const cfg_end = std.mem.indexOfScalarPos(u8, caller_locals, cfg_at, '}') orelse caller_locals.len;
    const cfg_obj = caller_locals[cfg_at..cfg_end];
    try std.testing.expect(std.mem.indexOf(u8, cfg_obj, "<unavailable>") == null);
    try std.testing.expect(std.mem.indexOf(u8, cfg_obj, "B @ 0x") != null);
    try std.testing.expect(std.mem.indexOf(u8, cfg_obj, "\"memoryReference\":\"0x") != null);

    // Statement-level stepIn (omitted granularity) advances to a different DWARF line, and stepBack returns.
    const start_pc = try sess.register(.cpu0, .pc);
    const sections = ra8.session.source.of(opened.image());
    const start_line = (try ra8.session.dwarf.line.lookup(sections, start_pc)).?.line;
    try fixture.expectSend(&adapter,
        \\{"seq":13,"type":"request","command":"stepIn","arguments":{"threadId":1}}
    , "\"success\":true");
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var pumps: usize = 0;
    while (adapter.pending != null and pumps < 8) : (pumps += 1) try adapter.pump(&out.writer);
    try std.testing.expect(adapter.pending == null);
    const after_pc = try sess.register(.cpu0, .pc);
    const after_line = (try ra8.session.dwarf.line.lookup(sections, after_pc)).?.line;
    try std.testing.expect(after_line != start_line);

    // Statement-level stepBack (omitted granularity) steps back off the new line.
    try fixture.expectSend(&adapter,
        \\{"seq":14,"type":"request","command":"stepBack","arguments":{"threadId":1}}
    , "\"reason\":\"step\"");
    const rewound_pc = try sess.register(.cpu0, .pc);
    try std.testing.expect(rewound_pc != after_pc);
}
