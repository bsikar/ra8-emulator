//! Human-readable DAP error messages and Cortex-M SCB fault register diagnostics (RA8EMU-1709).
const std = @import("std");

const session = @import("ra8_session");

const scb_cfsr: u32 = 0xE000_ED28;
const scb_hfsr: u32 = 0xE000_ED2C;
const scb_mmfar: u32 = 0xE000_ED34;
const scb_bfar: u32 = 0xE000_ED38;

/// Map internal Zig errors to actionable DAP messages while retaining the error tag.
pub fn describe(err: anyerror) []const u8 {
    return switch (err) {
        error.notStopped => "Target is running; pause execution before inspecting state (notStopped)",
        error.InvalidState => "Debugger session is not in a valid state for this request (InvalidState)",
        error.NotAttached => "No target has been launched or attached yet (NotAttached)",
        error.NotConfigured => "Configuration not complete; send configurationDone first (NotConfigured)",
        error.UnsupportedRequest => "Unsupported DAP request (UnsupportedRequest)",
        error.UnsupportedGranularity => "Only 'instruction' stepping granularity is supported (UnsupportedGranularity)",
        error.UnsupportedPathFormat => "Only pathFormat='path' is supported (UnsupportedPathFormat)",
        error.UnsupportedExceptionFilter => "Exception breakpoint filters are not supported " ++
            "(UnsupportedExceptionFilter)",
        error.UnsupportedHistory => "Cannot resume forward while inspecting history (UnsupportedHistory)",
        error.UnknownThread => "Unknown thread/core identifier (UnknownThread)",
        error.InvalidReference => "Stale or invalid stack frame or variable reference (InvalidReference)",
        error.InvalidArguments => "Invalid or missing DAP request arguments (InvalidArguments)",
        error.NoTarget => "No firmware target is loaded (NoTarget)",
        error.NoLoader => "Launch loader is unavailable in attach-only mode (NoLoader)",
        error.TooManyBreakpoints => "Breakpoint table capacity exceeded (TooManyBreakpoints)",
        error.TargetAlreadyLoaded => "A firmware image is already loaded (TargetAlreadyLoaded)",
        else => @errorName(err),
    };
}

/// Read SCB fault registers (CFSR/HFSR/MMFAR/BFAR) and format diagnostics for exception stops.
pub fn formatFault(buf: []u8, view: session.core_view.View) ?[]const u8 {
    const cfsr = view.readWord(scb_cfsr) catch return null;
    const hfsr = view.readWord(scb_hfsr) catch return null;
    const mmfar = view.readWord(scb_mmfar) catch 0;
    const bfar = view.readWord(scb_bfar) catch 0;
    const xpsr = view.register(.xpsr) catch 0;
    const ipsr: u32 = xpsr & 0x1FF;
    const kind = faultKind(ipsr, cfsr, hfsr);

    var w: std.Io.Writer = .fixed(buf);
    w.print("{s}: CFSR=0x{X:0>8} HFSR=0x{X:0>8}", .{ kind, cfsr, hfsr }) catch return null;
    if ((cfsr & 0x0000_0080) != 0) {
        w.print(" MMFAR=0x{X:0>8}", .{mmfar}) catch return buf[0..w.end];
    }
    if ((cfsr & 0x0000_8000) != 0) {
        w.print(" BFAR=0x{X:0>8}", .{bfar}) catch return buf[0..w.end];
    }
    appendFlags(&w, cfsr, hfsr);
    return buf[0..w.end];
}

fn faultKind(ipsr: u32, cfsr: u32, hfsr: u32) []const u8 {
    return switch (ipsr) {
        3 => "HardFault",
        4 => "MemManage",
        5 => "BusFault",
        6 => "UsageFault",
        7 => "SecureFault",
        else => if (hfsr != 0)
            "HardFault"
        else if ((cfsr & 0xFFFF_0000) != 0)
            "UsageFault"
        else if ((cfsr & 0x0000_FF00) != 0)
            "BusFault"
        else if ((cfsr & 0x0000_00FF) != 0)
            "MemManage"
        else
            "Exception",
    };
}

fn appendFlags(w: *std.Io.Writer, cfsr: u32, hfsr: u32) void {
    const flags = [_]struct { mask: u32, src: u32, name: []const u8 }{
        .{ .mask = 0x4000_0000, .src = hfsr, .name = "FORCED" },
        .{ .mask = 0x0000_0002, .src = hfsr, .name = "VECTTBL" },
        .{ .mask = 0x0000_0001, .src = cfsr, .name = "IACCVIOL" },
        .{ .mask = 0x0000_0002, .src = cfsr, .name = "DACCVIOL" },
        .{ .mask = 0x0000_0200, .src = cfsr, .name = "PRECISERR" },
        .{ .mask = 0x0000_0400, .src = cfsr, .name = "IMPRECISERR" },
        .{ .mask = 0x0001_0000, .src = cfsr, .name = "UNDEFINSTR" },
        .{ .mask = 0x0002_0000, .src = cfsr, .name = "INVSTATE" },
        .{ .mask = 0x0100_0000, .src = cfsr, .name = "UNALIGNED" },
        .{ .mask = 0x0200_0000, .src = cfsr, .name = "DIVBYZERO" },
    };
    var any = false;
    for (flags) |f| {
        if ((f.src & f.mask) == 0) continue;
        w.writeAll(if (any) "," else " [") catch return;
        w.writeAll(f.name) catch return;
        any = true;
    }
    if (any) w.writeByte(']') catch return;
}

test "dap errors maps known tags to human-readable messages and decodes SCB faults" {
    try std.testing.expect(std.mem.indexOf(u8, describe(error.notStopped), "Target is running") != null);
    try std.testing.expect(std.mem.indexOf(u8, describe(error.notStopped), "notStopped") != null);
    try std.testing.expect(std.mem.indexOf(u8, describe(error.InvalidState), "InvalidState") != null);
    try std.testing.expect(std.mem.indexOf(u8, describe(error.UnknownThread), "UnknownThread") != null);
    try std.testing.expectEqualStrings("BusFault", faultKind(5, 0x8200, 0));
    try std.testing.expectEqualStrings("HardFault", faultKind(3, 0, 0x4000_0000));
    try std.testing.expectEqualStrings("UsageFault", faultKind(0, 0x0001_0000, 0));
}
