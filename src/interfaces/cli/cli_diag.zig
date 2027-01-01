//! Shared CLI help/version, subcommand hints, and concise parse-error diagnostics
//! (RA8EMU-1722, RA8EMU-1723, RA8EMU-1726).
const std = @import("std");

pub const version_line = "ra8_emulator 0.1.0\n";

pub const Diag = struct {
    flag: ?[]const u8 = null,
    value: ?[]const u8 = null,
};

pub fn recordArg(diag: ?*Diag, argv: []const []const u8, start: usize, end: usize) void {
    if (diag) |d| d.* = .{ .flag = argv[start], .value = if (end > start and end < argv.len) argv[end] else null };
}

pub fn recordFlag(diag: ?*Diag, arg: []const u8) void {
    if (diag) |d| d.* = .{ .flag = arg };
}

pub fn isHelpFlag(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help");
}

pub fn isVersionFlag(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "-V") or std.mem.eql(u8, arg, "--version");
}

pub fn hasHelpFlag(args: []const []const u8) bool {
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--")) break;
        if (isHelpFlag(arg)) return true;
    }
    return false;
}

pub fn writeStdout(io: std.Io, text: []const u8) void {
    std.Io.File.stdout().writeStreamingAll(io, text) catch |err| {
        std.log.err("cli: failed to write stdout: {s}", .{@errorName(err)});
    };
}

/// Suggest the actual invocation when users guess common subcommand names.
pub fn suggestSubcommand(verb: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, verb, "run")) {
        return "ra8_emulator: 'run' is not a subcommand; pass the ELF directly: " ++
            "ra8_emulator <firmware.elf> [options]\n" ++
            "Run 'ra8_emulator --help' for usage.\n";
    }
    if (std.mem.eql(u8, verb, "gdb")) {
        return "ra8_emulator: 'gdb' is not a subcommand; did you mean " ++
            "'ra8_emulator <firmware.elf> --gdb <PORT>'?\n" ++
            "Run 'ra8_emulator --help' for usage.\n";
    }
    if (std.mem.eql(u8, verb, "replay")) {
        return "ra8_emulator: 'replay' is not a subcommand; did you mean " ++
            "'ra8_emulator history --root DIR replay-elf SESSION --elf PATH'?\n" ++
            "Run 'ra8_emulator --help' for usage.\n";
    }
    return null;
}

/// Format a concise single-line parse error plus `--help` hint (no 220-line usage wall).
pub fn formatParseError(buf: []u8, err: anyerror, diag: Diag) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    writeParseError(&w, err, diag) catch return buf[0..w.end];
    return buf[0..w.end];
}

pub fn printParseError(err: anyerror, diag: Diag) void {
    var buf: [512]u8 = undefined;
    const msg = formatParseError(&buf, err, diag);
    std.debug.print("{s}", .{msg});
}

fn writeParseError(w: *std.Io.Writer, err: anyerror, diag: Diag) !void {
    if (err == error.MissingImage) {
        try w.writeAll("ra8_emulator: missing firmware ELF path\n");
    } else if (err == error.UnknownFlag) {
        if (diag.flag) |f| {
            try w.print("ra8_emulator: unknown flag: {s}\n", .{f});
        } else {
            try w.writeAll("ra8_emulator: unknown flag\n");
        }
    } else if (err == error.MissingValue) {
        if (diag.flag) |f| {
            try w.print("ra8_emulator: missing value for {s}\n", .{f});
        } else {
            try w.writeAll("ra8_emulator: missing flag value\n");
        }
    } else if (err == error.UnknownPart) {
        if (diag.value) |v| {
            try w.print("ra8_emulator: unknown --part '{s}'\n", .{v});
        } else {
            try w.writeAll("ra8_emulator: unknown --part value\n");
        }
    } else if (diag.flag) |f| {
        if (diag.value) |v| {
            try w.print("ra8_emulator: invalid value '{s}' for {s} ({s})\n", .{ v, f, @errorName(err) });
        } else {
            try w.print("ra8_emulator: invalid {s} ({s})\n", .{ f, @errorName(err) });
        }
    } else {
        try w.print("ra8_emulator: invalid arguments ({s})\n", .{@errorName(err)});
    }
    try w.writeAll("Run 'ra8_emulator --help' for usage.\n");
}

test "cli_diag identifies help/version flags, suggests subcommands, and formats concise errors" {
    try std.testing.expect(isHelpFlag("-h"));
    try std.testing.expect(isHelpFlag("--help"));
    try std.testing.expect(!isHelpFlag("--version"));
    try std.testing.expect(isVersionFlag("-V"));
    try std.testing.expect(isVersionFlag("--version"));
    try std.testing.expect(hasHelpFlag(&.{ "--port", "8080", "--help" }));
    try std.testing.expect(!hasHelpFlag(&.{ "--", "--help" }));

    try std.testing.expect(std.mem.indexOf(u8, suggestSubcommand("run").?, "<firmware.elf>") != null);
    try std.testing.expect(std.mem.indexOf(u8, suggestSubcommand("gdb").?, "--gdb") != null);
    try std.testing.expect(std.mem.indexOf(u8, suggestSubcommand("replay").?, "replay-elf") != null);
    try std.testing.expectEqual(@as(?[]const u8, null), suggestSubcommand("serve"));

    var buf: [256]u8 = undefined;
    const unk = formatParseError(&buf, error.UnknownFlag, .{ .flag = "--bogus" });
    try std.testing.expect(std.mem.indexOf(u8, unk, "unknown flag: --bogus") != null);
    try std.testing.expect(std.mem.indexOf(u8, unk, "ra8_emulator --help") != null);

    const bad = formatParseError(&buf, error.BadValue, .{ .flag = "--ms", .value = "abc" });
    try std.testing.expect(std.mem.indexOf(u8, bad, "invalid value 'abc' for --ms") != null);
}
