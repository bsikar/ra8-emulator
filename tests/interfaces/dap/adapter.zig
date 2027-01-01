const std = @import("std");
const ra8 = @import("ra8");
const fixture = @import("fixture.zig");

test "scripted initialize attach break step stack scopes variables continue pause disconnect" {
    var f: fixture.Fixture = .{};
    try f.init();
    defer f.deinit();
    try fixture.connect(&f.adapter);
    try fixture.expectSend(&f.adapter,
        \\{"seq":4,"type":"request","command":"threads"}
    , "\"name\":\"CPU0\"");
    try fixture.expectSend(&f.adapter,
        \\{"seq":5,"type":"request","command":"stepIn","arguments":{"threadId":1,"granularity":"instruction"}}
    , "\"success\":true");
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try f.adapter.pump(&out.writer);
    try std.testing.expectEqual(@as(u32, 10), f.cpu.regs.pc);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"reason\":\"step\"") != null);
    try fixture.expectSend(&f.adapter,
        \\{"seq":6,"type":"request","command":"stackTrace","arguments":{"threadId":1}}
    , "\"instructionPointerReference\":\"0x0000000A\"");
    try fixture.expectSend(&f.adapter,
        \\{"seq":7,"type":"request","command":"setInstructionBreakpoints","arguments":{"breakpoints":[{"instructionReference":"0x0c"}]}}
    , "\"verified\":true");
    try fixture.expectSend(&f.adapter,
        \\{"seq":8,"type":"request","command":"continue","arguments":{"threadId":1}}
    , "\"allThreadsContinued\":true");
    try f.adapter.pump(&out.writer);
    try std.testing.expectEqual(@as(u32, 12), f.cpu.regs.pc);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"reason\":\"instruction breakpoint\"") != null);
    try std.testing.expect(f.adapter.pending == null);
    try fixture.expectSend(&f.adapter,
        \\{"seq":9,"type":"request","command":"continue","arguments":{"threadId":1}}
    , "\"success\":true");
    try f.adapter.pump(&out.writer);
    // Resume grace runs the instruction stopped on, then the break can hit again.
    try fixture.expectSend(&f.adapter,
        \\{"seq":10,"type":"request","command":"pause","arguments":{"threadId":1}}
    , "\"reason\":\"pause\"");
    try fixture.expectSend(&f.adapter,
        \\{"seq":11,"type":"request","command":"disconnect"}
    , "\"event\":\"terminated\"");
    try std.testing.expect(f.adapter.closed);
}

test "running loop accepts pause and rejects stopped-only inspection" {
    var f: fixture.Fixture = .{};
    try f.init();
    defer f.deinit();
    try fixture.connect(&f.adapter);
    try fixture.expectSend(&f.adapter,
        \\{"seq":4,"type":"request","command":"continue","arguments":{"threadId":1}}
    , "\"success\":true");
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try f.adapter.pump(&out.writer);
    try std.testing.expect(f.adapter.pending != null);
    try fixture.expectSend(&f.adapter,
        \\{"seq":5,"type":"request","command":"stackTrace","arguments":{"threadId":1}}
    , "notStopped");
    try fixture.expectSend(&f.adapter,
        \\{"seq":6,"type":"request","command":"pause","arguments":{"threadId":1}}
    , "\"reason\":\"pause\"");
    try std.testing.expect(f.adapter.pending == null);
    try std.testing.expectEqual(ra8.session.stop_machine.Mode.halted, f.machine.mode);
}

test "invalid lifecycle unknown commands malformed JSON and invalid thread are explicit errors" {
    var f: fixture.Fixture = .{};
    try f.init();
    defer f.deinit();
    try fixture.expectSend(&f.adapter,
        \\{"seq":1,"type":"request","command":"threads"}
    , "InvalidState");
    try fixture.connect(&f.adapter);
    try fixture.expectSend(&f.adapter,
        \\{"seq":4,"type":"request","command":"bogusCommand"}
    , "UnsupportedRequest");
    try fixture.expectSend(&f.adapter,
        \\{"seq":5,"type":"request","command":"stepIn","arguments":{"threadId":3}}
    , "UnknownThread");
    var out: [100]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&out);
    try std.testing.expectError(error.UnexpectedEndOfInput, f.adapter.request("{", &writer));
}

test "launch invokes application loader and defers running until configurationDone" {
    var f: fixture.Fixture = .{};
    try f.init();
    defer f.deinit();
    const Loader = struct {
        fn open(ctx: *anyopaque, path: []const u8) !ra8.dap.adapter.Target {
            const target: *fixture.Fixture = @ptrCast(@alignCast(ctx));
            try std.testing.expectEqualStrings("firmware.elf", path);
            return .{ .session = &target.session };
        }
    };
    f.adapter.target = null;
    f.adapter.opener = .{ .context = &f, .openFn = Loader.open };
    try fixture.expectSend(&f.adapter,
        \\{"seq":1,"type":"request","command":"initialize"}
    , "\"success\":true");
    try fixture.expectSend(&f.adapter,
        \\{"seq":2,"type":"request","command":"launch","arguments":{"program":"firmware.elf","stopOnEntry":false}}
    , "\"event\":\"initialized\"");
    try std.testing.expect(f.adapter.pending == null);
    try fixture.expectSend(&f.adapter,
        \\{"seq":3,"type":"request","command":"configurationDone"}
    , "\"success\":true");
    try std.testing.expect(f.adapter.pending != null);
}

test "implicit and explicit statement stepping advance and unknown granularity refuses" {
    var f: fixture.Fixture = .{};
    try f.init();
    defer f.deinit();
    try fixture.connect(&f.adapter);
    try fixture.expectSend(&f.adapter,
        \\{"seq":4,"type":"request","command":"stepIn","arguments":{"threadId":1,"granularity":"bogus"}}
    , "UnsupportedGranularity");
    try std.testing.expectEqual(@as(u32, 8), f.cpu.regs.pc);

    try fixture.expectSend(&f.adapter,
        \\{"seq":5,"type":"request","command":"stepIn","arguments":{"threadId":1}}
    , "\"success\":true");
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try f.adapter.pump(&out.writer);
    try std.testing.expectEqual(@as(u32, 10), f.cpu.regs.pc);

    try fixture.expectSend(&f.adapter,
        \\{"seq":6,"type":"request","command":"next","arguments":{"threadId":1,"granularity":"statement"}}
    , "\"success\":true");
    try f.adapter.pump(&out.writer);
    try std.testing.expectEqual(@as(u32, 12), f.cpu.regs.pc);
}

test "DAP disassemble, readMemory/writeMemory, evaluate, setVariable, data breakpoints, and output events" {
    var f: fixture.Fixture = .{};
    try f.init();
    defer f.deinit();
    // 0x08: movs r0, #0x42 (0x2042); movs r1, #0x40 (0x2140); str r0, [r1, #0] (0x6008); b . (0xE7FE)
    f.bytes[8..16].* = .{ 0x42, 0x20, 0x40, 0x21, 0x08, 0x60, 0xFE, 0xE7 };
    try fixture.connect(&f.adapter);

    try fixture.expectSend(&f.adapter,
        \\{"seq":10,"type":"request","command":"disassemble","arguments":{"memoryReference":"0x08","instructionCount":3}}
    , "\"instructionBytes\":\"42 20\"");

    // writeMemory (base64 of 0xDE, 0xAD, 0xBE, 0xEF -> "3q2+7w==") and readMemory back.
    try fixture.expectSend(&f.adapter,
        \\{"seq":11,"type":"request","command":"writeMemory","arguments":{"memoryReference":"0x40","data":"3q2+7w=="}}
    , "\"bytesWritten\":4");
    try fixture.expectSend(&f.adapter,
        \\{"seq":12,"type":"request","command":"readMemory","arguments":{"memoryReference":"0x40","count":4}}
    , "\"data\":\"3q2+7w==\"");

    // evaluate dereference and setVariable on register r2.
    try fixture.expectSend(&f.adapter,
        \\{"seq":13,"type":"request","command":"evaluate","arguments":{"expression":"*0x40"}}
    , "0xEFBEADDE");
    try fixture.expectSend(&f.adapter,
        \\{"seq":14,"type":"request","command":"setVariable","arguments":{"variablesReference":256,"name":"r2","value":"0x1234"}}
    , "0x00001234");
    try fixture.expectSend(&f.adapter,
        \\{"seq":15,"type":"request","command":"evaluate","arguments":{"expression":"$r2"}}
    , "0x00001234");

    // dataBreakpointInfo + setDataBreakpoints installs watchpoint in Session stop machine.
    try fixture.expectSend(&f.adapter,
        \\{"seq":16,"type":"request","command":"dataBreakpointInfo","arguments":{"name":"0x40"}}
    , "\"dataId\":\"0x00000040:4\"");
    try fixture.expectSend(&f.adapter,
        \\{"seq":17,"type":"request","command":"setDataBreakpoints","arguments":{"breakpoints":[{"dataId":"0x00000040:4","accessType":"write"}]}}
    , "\"verified\":true");
    try std.testing.expectEqual(@as(usize, 1), f.machine.watches.entries().len);
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    // UART byte event surfaces as DAP output event on pump.
    out.clearRetainingCapacity();
    f.session.publish(.{ .core = .cpu0, .kind = .uart_byte, .payload = .{ .uart = .{ .channel = 0, .byte = 'Z' } } });
    try f.adapter.pump(&out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"event\":\"output\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"output\":\"Z\"") != null);
}

test "next preserves the Session call target across multiple bounded slices" {
    var f: fixture.Fixture = .{};
    try f.init();
    defer f.deinit();
    // bl 0x10; b .; padding; subs r0,1; bne 0x10; bx lr.
    f.bytes[8..22].* = .{ 0, 0xf0, 2, 0xf8, 0xfe, 0xe7, 0, 0xbf, 1, 0x38, 0xfd, 0xd1, 0x70, 0x47 };
    try f.session.setRegister(.cpu0, .r0, 30_000);
    try fixture.connect(&f.adapter);
    try fixture.expectSend(&f.adapter,
        \\{"seq":4,"type":"request","command":"next","arguments":{"threadId":1,"granularity":"instruction"}}
    , "\"success\":true");
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try f.adapter.pump(&out.writer);
    try std.testing.expect(f.adapter.pending != null);
    for (0..10) |_| {
        if (f.adapter.pending == null) break;
        try f.adapter.pump(&out.writer);
    }
    try std.testing.expect(f.adapter.pending == null);
    try std.testing.expectEqual(@as(u32, 12), f.cpu.regs.pc);
    try std.testing.expectEqual(@as(u32, 0), try f.session.register(.cpu0, .r0));
    try std.testing.expectEqual(@as(u64, 100), f.session.live.budget);
}
