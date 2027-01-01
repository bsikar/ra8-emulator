//! `ra8_emulator --web` CLI workbench subcommand (`cli_app.web`, RA8EMU-1607).
const std = @import("std");

const cli_diag = @import("cli_diag.zig");
const web = @import("ra8_web");

pub const usage_text =
    "Usage: ra8_emulator --web [options] [CPU0.elf]\n" ++
    "  --bind ADDR       Bind address (default 127.0.0.1)\n" ++
    "  --port PORT       TCP listening port (default 8080)\n" ++
    "  --board NAME      Built-in board/MCU name (default ra8d2; alias --part)\n" ++
    "  --token SECRET    Enable Bearer + HttpOnly cookie auth (or RA8_WEB_TOKEN)\n" ++
    "  --cpu0 ELF        Initial CPU0 ELF image\n" ++
    "  --cpu1 ELF        Optional CPU1 companion ELF image\n" ++
    "  --sd-image PATH   Mount a sparse host FAT32 microSD image via pread/pwrite\n" ++
    "  --sd-writable     Persist SD writes and allow multi-GB streaming uploads\n" ++
    "  --html PATH       Override the built-in schema-driven HTML UI\n" ++
    "  --paused          Start with simulation paused\n";

pub const ParsedArgs = struct {
    opts: web.ServeOptions = .{},
    html_path: ?[]const u8 = null,
    show_help: bool = false,
};

pub fn hasWebFlag(argv: []const []const u8) bool {
    if (argv.len >= 2 and std.mem.eql(u8, argv[1], "serve")) return false;
    if (argv.len >= 2 and std.mem.eql(u8, argv[1], "web")) return true;
    for (argv[1..]) |arg| {
        if (std.mem.eql(u8, arg, "--web")) return true;
    }
    return false;
}

pub fn parseArgs(argv: []const []const u8, env_token: ?[]const u8) !ParsedArgs {
    var out: ParsedArgs = .{};
    out.opts.auth_token = env_token;
    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (std.mem.eql(u8, arg, "--web") or (i == 1 and std.mem.eql(u8, arg, "web"))) continue;
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            out.show_help = true;
            return out;
        }
        try parseOneFlag(&out, argv, &i);
    }
    return out;
}

fn nextValue(argv: []const []const u8, i: *usize) ![]const u8 {
    if (i.* + 1 >= argv.len) return error.MissingFlagValue;
    i.* += 1;
    return argv[i.*];
}

fn parseOneFlag(out: *ParsedArgs, argv: []const []const u8, i: *usize) !void {
    const arg = argv[i.*];
    if (std.mem.eql(u8, arg, "--bind")) {
        out.opts.bind = try nextValue(argv, i);
    } else if (std.mem.eql(u8, arg, "--port")) {
        out.opts.port = try std.fmt.parseInt(u16, try nextValue(argv, i), 10);
    } else if (std.mem.eql(u8, arg, "--board") or std.mem.eql(u8, arg, "--part")) {
        out.opts.board_name = try nextValue(argv, i);
    } else if (std.mem.eql(u8, arg, "--token")) {
        out.opts.auth_token = try nextValue(argv, i);
    } else if (std.mem.eql(u8, arg, "--cpu0")) {
        out.opts.cpu0_elf_path = try nextValue(argv, i);
    } else if (std.mem.eql(u8, arg, "--cpu1")) {
        out.opts.cpu1_elf_path = try nextValue(argv, i);
    } else if (std.mem.eql(u8, arg, "--sd-image")) {
        out.opts.sd_image_path = try nextValue(argv, i);
    } else if (std.mem.eql(u8, arg, "--sd-writable")) {
        out.opts.sd_writable = true;
    } else if (std.mem.eql(u8, arg, "--paused")) {
        out.opts.paused = true;
    } else if (std.mem.eql(u8, arg, "--html")) {
        out.html_path = try nextValue(argv, i);
    } else if (arg.len > 0 and arg[0] != '-' and out.opts.cpu0_elf_path == null) {
        out.opts.cpu0_elf_path = arg;
    } else {
        return error.UnknownWebFlag;
    }
}

pub fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    argv: []const []const u8,
) !u8 {
    const env_tok = env.get("RA8_WEB_TOKEN");
    var parsed = parseArgs(argv, env_tok) catch |err| {
        std.debug.print("ra8_emulator --web: {s}\n{s}", .{ @errorName(err), usage_text });
        return 2;
    };
    if (parsed.show_help) {
        cli_diag.writeStdout(io, usage_text);
        return 0;
    }
    const bind_addr = std.Io.net.IpAddress.parse(parsed.opts.bind, parsed.opts.port) catch {
        std.debug.print("ra8_emulator --web: invalid --bind address '{s}'\n", .{parsed.opts.bind});
        return 2;
    };
    if (!web.http_security.isLoopbackAddress(bind_addr)) {
        const has_tok = if (parsed.opts.auth_token) |t| t.len > 0 else false;
        if (!has_tok) {
            std.debug.print("ra8_emulator --web: non-loopback --bind requires --token or RA8_WEB_TOKEN\n", .{});
            return 2;
        }
    }
    var custom_html: ?[]u8 = null;
    defer if (custom_html) |h| allocator.free(h);
    if (parsed.html_path) |path| {
        custom_html = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(2 * 1024 * 1024)) catch |err| {
            std.debug.print("ra8_emulator --web: cannot read --html '{s}': {s}\n", .{ path, @errorName(err) });
            return 1;
        };
        parsed.opts.html_override = custom_html;
    }
    web.serveBuiltIn(allocator, io, parsed.opts) catch |err| {
        std.debug.print("ra8_emulator --web failed: {s}\n", .{@errorName(err)});
        return 1;
    };
    return 0;
}

test "web CLI parser handles --web flags, positional ELF, and RA8_WEB_TOKEN fallback" {
    try std.testing.expect(hasWebFlag(&.{ "ra8_emulator", "--web", "--port", "9090" }));
    try std.testing.expect(hasWebFlag(&.{ "ra8_emulator", "app.elf", "--web" }));
    try std.testing.expect(!hasWebFlag(&.{ "ra8_emulator", "app.elf" }));
    try std.testing.expect(!hasWebFlag(&.{ "ra8_emulator", "serve", "--web" }));

    const parsed = try parseArgs(
        &.{ "ra8_emulator", "--web", "--bind", "0.0.0.0", "--port", "9090", "--part", "ra8p1", "--sd-image", "sd.img", "--sd-writable", "fw.elf" },
        "envtok",
    );
    try std.testing.expectEqualStrings("0.0.0.0", parsed.opts.bind);
    try std.testing.expectEqual(@as(u16, 9090), parsed.opts.port);
    try std.testing.expectEqualStrings("ra8p1", parsed.opts.board_name);
    try std.testing.expectEqualStrings("envtok", parsed.opts.auth_token.?);
    try std.testing.expectEqualStrings("sd.img", parsed.opts.sd_image_path.?);
    try std.testing.expect(parsed.opts.sd_writable);
    try std.testing.expectEqualStrings("fw.elf", parsed.opts.cpu0_elf_path.?);

    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    const rc = try run(
        std.testing.allocator,
        std.testing.io,
        &env,
        &.{ "ra8_emulator", "--web", "--bind", "0.0.0.0" },
    );
    try std.testing.expectEqual(@as(u8, 2), rc);
}
